const std = @import("std");
const python_c = @import("python_c");
const PyObject = *python_c.PyObject;
const utils = @import("utils");
const CallbackManager = @import("callback_manager");
const Loop = @import("../../loop/main.zig");
const DatagramTransport = @import("main.zig");

const SendToData = struct {
    alloc: std.mem.Allocator,
    transport: *DatagramTransport.DatagramTransportObject,
    buf: []u8,
    address: utils.Address,
    msg: std.posix.msghdr_const,
    iov: std.posix.iovec_const,
    python_payload: CallbackManager.PythonPayload = .{},

    comptime {
        python_c.verify_gc_coverage(@This(), &.{ "alloc", "buf", "python_payload" });
    }

    pub fn traverse(ptr: ?*anyopaque, visit_ptr: ?*anyopaque, arg: ?*anyopaque) c_int {
        const visit: python_c.visitproc = @ptrCast(@alignCast(visit_ptr));
        if (ptr) |p| {
            const self: *SendToData = @ptrCast(@alignCast(p));
            return visit.?(@ptrCast(self.transport), arg);
        }
        return 0;
    }
};

fn cleanup_sendto(ptr: ?*anyopaque) void {
    const sd: *SendToData = @ptrCast(@alignCast(ptr.?));
    sd.alloc.free(sd.buf);
    const transport = sd.transport;
    python_c.py_decref(@ptrCast(transport));
    sd.alloc.destroy(sd);
}

fn sendto_completed(data: *const CallbackManager.CallbackData) !void {
    const sd: *SendToData = @ptrCast(@alignCast(data.user_data.?));
    var success = false;
    defer if (success) cleanup_sendto(@ptrCast(@alignCast(sd)));

    const self = sd.transport;
    // BUG-408: every terminal outcome must release the bytes reserved by
    // buffer_watermark_check(), not only the success path.
    // BUG-430: release BEFORE the low-water comparison below — the old
    // scope-defer ran at function exit, so the just-completed datagram's
    // bytes were still counted when `buffer_size <= low_water_mark` was
    // evaluated and the resume_writing transition could be missed.
    self.buffer_size -= @min(self.buffer_size, sd.buf.len);

    if (data.cancelled() or self.closed) {
        success = true;
        return;
    }
    const io_uring_err = data.io_uring_err();
    if (io_uring_err != .SUCCESS) {
        if (self.protocol_error_received) |er| {
            const exc = python_c.PyObject_CallFunction(python_c.PyExc_OSError, "Ls\x00", @as(c_long, @intFromEnum(io_uring_err)), "Sendto error\x00") orelse return error.PythonError;
            defer python_c.py_decref(exc);
            const r = python_c.PyObject_CallOneArg(er, exc) orelse return error.PythonError;
            python_c.py_decref(r);
        }
        success = true;
        return;
    }

    if (!self.is_writing and self.buffer_size <= self.writing_low_water_mark) {
        self.is_writing = true;
        if (self.protocol) |proto| {
            const rw = python_c.PyObject_GetAttrString(proto, "resume_writing\x00") orelse return error.PythonError;
            defer python_c.py_decref(rw);
            const r = python_c.PyObject_CallNoArgs(rw) orelse return error.PythonError;
            python_c.py_decref(r);
        }
    }
    success = true;
}

fn buffer_watermark_check(self: *DatagramTransport.DatagramTransportObject, len: usize) !void {
    self.buffer_size += len;
    if (self.buffer_size > self.writing_high_water_mark and self.is_writing) {
        self.is_writing = false;
        if (self.protocol) |proto| {
            const pw = python_c.PyObject_GetAttrString(proto, "pause_writing\x00") orelse return error.PythonError;
            defer python_c.py_decref(pw);
            const r = python_c.PyObject_CallNoArgs(pw) orelse return error.PythonError;
            python_c.py_decref(r);
        }
    }
}

pub fn z_datagram_sendto(self: *DatagramTransport.DatagramTransportObject, args: []?PyObject, knames: ?PyObject) !?PyObject {
    var merged: [2]?PyObject = undefined;
    try python_c.merge_vector_call_args(args, knames, &.{ "data", "addr" }, &merged);
    if (merged[0] == null) {
        python_c.raise_python_value_error("data argument is required\x00");
        return error.PythonError;
    }
    const data = merged[0].?;
    if (self.closed) {
        python_c.raise_python_runtime_error("Transport is closed\x00");
        return error.PythonError;
    }
    // BUG-34: Previously, if is_writing was false (paused by flow
    // control), the function returned silently, dropping the data on
    // the floor. Unlike the stream transport which buffers writes
    // (and so dropping is just "delay the write"), the datagram
    // transport had no buffer — the data was lost permanently. UDP is
    // fire-and-forget; there's no kernel backpressure that would
    // justify dropping. The is_writing flag still controls
    // pause_writing/resume_writing callbacks (for application-level
    // backpressure), but it must not drop user data.

    var pbuffer: python_c.Py_buffer = undefined;
    if (python_c.PyObject_GetBuffer(data, &pbuffer, 0) < 0) return error.PythonError;
    defer python_c.PyBuffer_Release(&pbuffer);

    const len: usize = @intCast(pbuffer.len);
    if (len == 0) return python_c.get_py_none();

    const loop_data = utils.get_data_ptr(Loop, @as(*Loop.Python.LoopObject, @ptrCast(self.loop.?)));

    // Allocate storage on heap for both data and SendToData struct.
    // BUG-270: once io.queue() accepts the operation, ownership of sd /
    // data_buf transfers to the pending io_uring op (freed by
    // cleanup_sendto on every completion path). The local errdefers must
    // stand down at that point - previously they stayed armed and freed
    // the buffers while the SQE was still outstanding whenever
    // buffer_watermark_check failed afterwards.
    var ownership_transferred = false;
    const data_buf = try loop_data.allocator.alloc(u8, len);
    errdefer if (!ownership_transferred) loop_data.allocator.free(data_buf);
    @memcpy(data_buf, @as([*]const u8, @ptrCast(pbuffer.buf))[0..len]);

    const sd = try loop_data.allocator.create(SendToData);
    errdefer if (!ownership_transferred) loop_data.allocator.destroy(sd);
    sd.* = .{
        .alloc = loop_data.allocator,
        .transport = self,
        .buf = data_buf,
        .address = undefined, // Only used if unconnected
        .msg = undefined,
        .iov = undefined,
        .python_payload = .{ .traverse = &SendToData.traverse },
    };

    sd.iov = .{ .base = data_buf.ptr, .len = data_buf.len };
    sd.msg = .{
        .name = null,
        .namelen = 0,
        .iov = @ptrCast(&sd.iov),
        .iovlen = 1,
        .control = null,
        .controllen = 0,
        .flags = 0,
    };

    // Check if addr argument is provided (sendto with explicit destination)
    const py_addr: ?PyObject = if (merged[1]) |addr| (if (python_c.is_none(addr)) null else addr) else null;
    if (py_addr) |addr| {

        // Determine socket family for address parsing
        var family: ?i32 = null;
        if (self.fd >= 0) {
            var storage: std.posix.sockaddr.storage = undefined;
            var addrlen: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
            const rc = std.os.linux.getsockname(self.fd, @ptrCast(&storage), &addrlen);
            // BUG-326: raw-syscall errno decoding; std.posix.errno mis-decoded
            // failures as SUCCESS and this read the uninitialized storage.
            if (utils.getSyscallErrno(rc) == .SUCCESS) {
                family = storage.family;
            }
        }

        sd.address = try utils.Address.fromPyAddr(addr, family);
        sd.msg.name = &sd.address.any;
        sd.msg.namelen = sd.address.getOsSockLen();
    }

    _ = try loop_data.io.queue(.{
        .PerformSendMsg = .{
            .fd = self.fd,
            .msg = &sd.msg,
            .callback = .{
                .func = &sendto_completed,
                .cleanup = &cleanup_sendto,
                .data = CallbackManager.CallbackData.init_python(sd, &sd.python_payload),
            },
            .flags = 0,
        },
    });
    python_c.py_incref(@ptrCast(self));
    ownership_transferred = true;

    try buffer_watermark_check(self, len);
    return python_c.get_py_none();
}

pub fn z_datagram_set_write_buffer_limits(self: *DatagramTransport.DatagramTransportObject, args: []?PyObject, knames: ?PyObject) !?PyObject {
    var merged: [2]?PyObject = undefined;
    try python_c.merge_vector_call_args(args, knames, &.{ "high", "low" }, &merged);
    if (merged[0] == null) {
        python_c.raise_python_value_error("high argument is required\x00");
        return error.PythonError;
    }
    const py_high = merged[0].?;
    const py_low: ?PyObject = if (merged[1]) |l| (if (python_c.is_none(l)) null else l) else null;

    const high_val = python_c.PyLong_AsUnsignedLongLong(py_high);
    if (python_c.PyErr_Occurred() != null) return error.PythonError;
    const high = @as(usize, @intCast(high_val));
    const low: usize = if (py_low) |l| blk: {
        const l_val = python_c.PyLong_AsUnsignedLongLong(l);
        if (python_c.PyErr_Occurred() != null) return error.PythonError;
        break :blk @as(usize, @intCast(l_val));
    } else high / 4;
    self.writing_high_water_mark = high;
    self.writing_low_water_mark = @min(low, high);
    return python_c.get_py_none();
}
