const std = @import("std");

const python_c = @import("python_c");
const PyObject = *python_c.PyObject;

const utils = @import("utils");

const Loop = @import("../../loop/main.zig");
const LoopObject = Loop.Python.LoopObject;

const Stream = @import("main.zig");
const StreamTransportObject = Stream.StreamTransportObject;

const extra_info = @import("extra_info.zig");

const Read = @import("read.zig");
const Write = @import("write.zig");
const Lifecyle = @import("lifecycle.zig");

const WriteTransport = @import("../write_transport.zig");
const ReadTransport = @import("../read_transport.zig");

inline fn check_protocol_compatibility(protocol: PyObject, protocol_type: *Stream.ProtocolType) bool {
    const compatible_protocols = .{ "asyncio_protocol", "asyncio_buffered_protocol" };
    const protocol_types = .{ Stream.ProtocolType.Legacy, Stream.ProtocolType.Buffered };
    inline for (compatible_protocols, protocol_types) |name, @"type"| {
        switch (python_c.PyObject_IsInstance(protocol, utils.PythonImports.get(name))) {
            1 => {
                protocol_type.* = @"type";
                return false;
            },
            0 => {},
            -1 => {
                std.log.err("PyObject_IsInstance failed for protocol {s}", .{name});
                return true;
            },
            else => {
                std.log.err("PyObject_IsInstance returned unexpected value for protocol {s}", .{name});
                return true;
            },
        }
    }

    python_c.raise_python_type_error("Invalid protocol\x00");
    return true;
}

pub fn set_protocol(self: *StreamTransportObject, protocol: PyObject) !Stream.ProtocolType {
    var protocol_type: Stream.ProtocolType = undefined;
    if (check_protocol_compatibility(protocol, &protocol_type)) {
        return error.PythonError;
    }

    const previous_protocol = self.protocol;
    const previous_protocol_type = self.protocol_type;
    const previous_protocol_get_buffer = self.protocol_get_buffer;
    const previous_protocol_buffer_updated = self.protocol_buffer_updated;
    const previous_protocol_data_received = self.protocol_data_received;
    const previous_protocol_eof_received = self.protocol_eof_received;
    const previous_protocol_connection_lost = self.protocol_connection_lost;
    const previous_protocol_pause_writing = self.protocol_pause_writing;
    const previous_protocol_resume_writing = self.protocol_resume_writing;

    errdefer {
        self.protocol = previous_protocol;
        self.protocol_type = previous_protocol_type;
        self.protocol_get_buffer = previous_protocol_get_buffer;
        self.protocol_buffer_updated = previous_protocol_buffer_updated;
        self.protocol_data_received = previous_protocol_data_received;
        self.protocol_eof_received = previous_protocol_eof_received;
        self.protocol_connection_lost = previous_protocol_connection_lost;
        self.protocol_pause_writing = previous_protocol_pause_writing;
        self.protocol_resume_writing = previous_protocol_resume_writing;
    }

    self.protocol_type = protocol_type;

    self.protocol = python_c.py_newref(protocol);
    errdefer python_c.py_decref_and_set_null(&self.protocol);

    switch (protocol_type) {
        .Buffered => {
            const get_buffer_func = python_c.PyObject_GetAttrString(protocol, "get_buffer\x00") orelse return error.PythonError;
            errdefer python_c.py_decref(get_buffer_func);

            const buffer_updated_func = python_c.PyObject_GetAttrString(protocol, "buffer_updated\x00") orelse return error.PythonError;
            errdefer python_c.py_decref(buffer_updated_func);

            self.protocol_buffer_updated = buffer_updated_func;
            self.protocol_get_buffer = get_buffer_func;
            self.protocol_data_received = null;
        },
        .Legacy => {
            const data_received_func = python_c.PyObject_GetAttrString(protocol, "data_received\x00") orelse return error.PythonError;

            self.protocol_data_received = data_received_func;
            self.protocol_buffer_updated = null;
            self.protocol_get_buffer = null;
        },
    }
    errdefer {
        python_c.py_xdecref(self.protocol_get_buffer);
        python_c.py_xdecref(self.protocol_buffer_updated);
        python_c.py_xdecref(self.protocol_data_received);
    }

    self.protocol_eof_received = python_c.PyObject_GetAttrString(protocol, "eof_received\x00");
    if (self.protocol_eof_received == null) {
        python_c.PyErr_Clear();
    }
    errdefer python_c.py_xdecref(self.protocol_eof_received);

    const connection_lost_func = python_c.PyObject_GetAttrString(protocol, "connection_lost\x00") orelse return error.PythonError;
    self.protocol_connection_lost = connection_lost_func;
    errdefer python_c.py_decref(connection_lost_func);

    self.protocol_pause_writing = python_c.PyObject_GetAttrString(protocol, "pause_writing\x00");
    if (self.protocol_pause_writing == null) {
        python_c.PyErr_Clear();
    }
    errdefer python_c.py_xdecref(self.protocol_pause_writing);

    self.protocol_resume_writing = python_c.PyObject_GetAttrString(protocol, "resume_writing\x00");
    if (self.protocol_resume_writing == null) {
        python_c.PyErr_Clear();
    }
    errdefer python_c.py_xdecref(self.protocol_resume_writing);

    python_c.py_xdecref(previous_protocol);
    python_c.py_xdecref(previous_protocol_get_buffer);
    python_c.py_xdecref(previous_protocol_buffer_updated);
    python_c.py_xdecref(previous_protocol_data_received);
    python_c.py_xdecref(previous_protocol_eof_received);
    python_c.py_xdecref(previous_protocol_connection_lost);
    python_c.py_xdecref(previous_protocol_pause_writing);
    python_c.py_xdecref(previous_protocol_resume_writing);

    return protocol_type;
}

fn stream_init_configuration(self: *StreamTransportObject, protocol: PyObject, loop: *LoopObject, fd: std.posix.fd_t, zero_copying: bool) !void {
    self.loop = @ptrCast(python_c.py_newref(loop));
    errdefer python_c.py_decref_and_set_null(&self.loop);

    self.protocol_max_read_constant = python_c.PyLong_FromUnsignedLongLong(ReadTransport.MAX_READ) orelse return error.PythonError;
    errdefer python_c.py_decref_and_set_null(&self.protocol_max_read_constant);

    const loop_data = utils.get_data_ptr(Loop, loop);

    const exception_handler = loop.exception_handler orelse {
        std.log.err("loop.exception_handler is unexpectedly null in stream_init_configuration", .{});
        return error.PythonError;
    };

    const write_transport_data = utils.get_data_ptr2(WriteTransport, "write_transport", self);
    try write_transport_data.init(loop_data, fd, &Write.write_operation_completed, @ptrCast(self), exception_handler, &Lifecyle.connection_lost_callback, zero_copying);
    errdefer write_transport_data.deinit();

    const read_transport_data = utils.get_data_ptr2(ReadTransport, "read_transport", self);
    // BUG-444 (2): no zero_copying argument — io_uring has no zero-copy
    // receive; the read-side flag was forwarded and silently ignored.
    try read_transport_data.init(loop_data, fd, &Read.read_operation_completed, @ptrCast(self), exception_handler, &Lifecyle.connection_lost_callback);
    errdefer read_transport_data.deinit();

    const protocol_type = try set_protocol(self, protocol);
    errdefer {
        python_c.py_decref_and_set_null(&self.protocol);
        python_c.py_decref_and_set_null(&self.protocol_get_buffer);
        python_c.py_decref_and_set_null(&self.protocol_buffer_updated);
        python_c.py_decref_and_set_null(&self.protocol_data_received);
        python_c.py_decref_and_set_null(&self.protocol_eof_received);
        python_c.py_decref_and_set_null(&self.protocol_connection_lost);
        python_c.py_decref_and_set_null(&self.protocol_pause_writing);
        python_c.py_decref_and_set_null(&self.protocol_resume_writing);
    }

    self.writing_low_water_mark = 32 * 1024;
    self.writing_high_water_mark = 64 * 1024;

    self.is_writing = true;
    self.is_reading = true;
    self.is_closing = false;
    self.closed = false;
    self.fd = fd;
    // BUG-32: Initialize generation counter explicitly. Default value in struct
    // definition is only applied by struct literals, not by field-by-field
    // assignment. Without this, the counter would be uninitialized (0xaa in Debug).
    self.dispatch_generation = 0;
    self.fixed_file_index = 0;

    var family: i32 = undefined;
    var optlen: std.posix.socklen_t = @sizeOf(i32);
    _ = std.os.linux.getsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.DOMAIN, @as([*]u8, @ptrCast(&family)), &optlen);
    self.family = family;

    // Register the socket fd as a fixed file for IOSQE_FIXED_FILE optimization.
    // This eliminates fget/fput per IO — significantly reduces dTLB pressure.
    // Gracefully skip if fixed files are disabled or no slots available.
    const fixed_file_index = loop_data.io.register_fixed_file(fd) catch null;
    if (fixed_file_index) |ffi| {
        self.fixed_file_index = ffi;
        read_transport_data.fixed_file_index = ffi;
        write_transport_data.fixed_file_index = ffi;
    }

    // BUG-284: roll back the fixed-file registration if arming the first
    // read fails - this half-built transport never reaches dealloc, and
    // bare tp_free used to strand the bounded table slot (and leave the
    // fd to whoever owns it).
    Read.queue_read_operation(self, read_transport_data, protocol_type) catch |err| {
        unregister_fixed_file(self, loop_data);
        return err;
    };
}

pub fn unregister_fixed_file(self: *StreamTransportObject, loop_data: *Loop) void {
    const index = self.fixed_file_index;
    if (index != 0) {
        loop_data.io.unregister_fixed_file(index);
        self.fixed_file_index = 0;
    }
}

pub fn new_stream_transport(protocol: PyObject, loop: *LoopObject, fd: std.posix.fd_t, zero_copying: bool) !*StreamTransportObject {
    const instance: *StreamTransportObject = @ptrCast(Stream.StreamType.tp_alloc.?(Stream.StreamType, 0) orelse return error.PythonError);
    // BUG-426: PyType_GenericAlloc GC-tracks the instance (the type has
    // Py_TPFLAGS_HAVE_GC); on an init failure the errdefer freed a
    // still-tracked object the GC could visit. Untrack first, mirroring
    // stream_dealloc and the datagram constructor (BUG-283).
    errdefer {
        python_c.PyObject_GC_UnTrack(instance);
        Stream.StreamType.tp_free.?(instance);
    }

    python_c.initialize_object_fields(instance, &.{ "ob_base", "fd", "family", "protocol_type", "is_closing", "closed" });
    instance.owns_fd = true;

    try stream_init_configuration(instance, protocol, loop, fd, zero_copying);

    return instance;
}

pub fn new_stream_transport_with_owns_fd(protocol: PyObject, loop: *LoopObject, fd: std.posix.fd_t, zero_copying: bool, owns_fd: bool) !*StreamTransportObject {
    const instance = try new_stream_transport(protocol, loop, fd, zero_copying);
    instance.owns_fd = owns_fd;
    return instance;
}

inline fn z_stream_new(@"type": *python_c.PyTypeObject) !*StreamTransportObject {
    const instance: *StreamTransportObject = @ptrCast(@"type".tp_alloc.?(@"type", 0) orelse return error.PythonError);
    // BUG-426: untrack before the errdefer tp_free (see new_stream_transport).
    errdefer {
        python_c.PyObject_GC_UnTrack(instance);
        @"type".tp_free.?(instance);
    }

    python_c.initialize_object_fields(instance, &.{ "ob_base", "fd", "family", "protocol_type", "is_closing", "closed" });

    // Explicit null for all Python object fields (free-threading safety)
    instance.protocol = null;
    instance.protocol_data_received = null;
    instance.protocol_eof_received = null;
    instance.protocol_connection_lost = null;
    instance.protocol_pause_writing = null;
    instance.protocol_resume_writing = null;
    instance.protocol_get_buffer = null;
    instance.protocol_buffer_updated = null;
    instance.protocol_max_read_constant = null;
    instance.loop = null;
    instance.socket = null;
    instance.server_ref = null;
    instance.pending_lost_exc = null;
    instance.connection_lost_notified = false;
    instance.peername = null;
    instance.sockname = null;

    instance.fd = -1;
    instance.protocol_type = undefined;
    instance.closed = true;
    instance.owns_fd = true;
    // BUG-32: Initialize generation counter (struct-literal default not applied
    // to tp_alloc memory).
    instance.dispatch_generation = 0;
    // BUG-238: Initialize fixed_file_index (same issue as dispatch_generation).
    instance.fixed_file_index = 0;

    return instance;
}

pub fn stream_new(@"type": ?*python_c.PyTypeObject, _: ?PyObject, _: ?PyObject) callconv(.c) ?*StreamTransportObject {
    return utils.execute_zig_function(z_stream_new, .{@"type".?});
}

pub fn stream_traverse(self: ?*StreamTransportObject, visit: python_c.visitproc, arg: ?*anyopaque) callconv(.c) c_int {
    const instance = self.?;

    // Visit type object (required for heap types)
    if (python_c.Py_TYPE(@ptrCast(instance))) |t| {
        const vret_t = visit.?(@ptrCast(t), arg);
        if (vret_t != 0) return vret_t;
    }

    // Visit managed dictionary (for dynamically added attributes)
    if (python_c.has_managed_dict(@ptrCast(instance))) {
        const vret_dict = python_c.PyObject_VisitManagedDict(@ptrCast(instance), visit, arg);
        if (vret_dict != 0) return vret_dict;
    }

    // BUG-330: Only visit Python objects that are genuinely owned by the transports.
    // parent_transport is a borrowed backpointer to `instance` itself (visiting it
    // makes Python GC miscalculate reference counts and prematurely collect live
    // transports), and exception_handler is borrowed from loop.exception_handler.
    const write_transport_data = utils.get_data_ptr2(WriteTransport, "write_transport", instance);
    if (write_transport_data.initialized) {
        for (write_transport_data.pending_py_buffers.items) |pb| {
            if (pb.obj) |obj| {
                const vret_pb = visit.?(@ptrCast(obj), arg);
                if (vret_pb != 0) return vret_pb;
            }
        }
    }

    return python_c.py_visit(instance, visit, arg);
}

pub fn stream_clear(self: ?*StreamTransportObject) callconv(.c) c_int {
    const py_transport = self.?;

    Lifecyle.detach_server(py_transport);

    const write_transport_data = utils.get_data_ptr2(WriteTransport, "write_transport", py_transport);
    if (write_transport_data.initialized) {
        write_transport_data.deinit();
    }

    const read_transport_data = utils.get_data_ptr2(ReadTransport, "read_transport", py_transport);
    if (read_transport_data.initialized) {
        read_transport_data.deinit();
    }

    // BUG-439: PyBuffer_Release clears view.obj but leaves view.buf intact;
    // take-and-zero before releasing so GC tp_clear -> tp_dealloc or re-entrant
    // buffer release callbacks cannot double-release the stale Py_buffer.
    var protocol_buffer = py_transport.protocol_buffer;
    py_transport.protocol_buffer = comptime std.mem.zeroes(python_c.Py_buffer);
    if (protocol_buffer.buf != null) {
        python_c.PyBuffer_Release(&protocol_buffer);
    }

    // BUG-424: run the fd/fixed-file cleanup BEFORE
    // deinitialize_object_fields — that call decrefs and nulls every
    // ?PyObject field including `loop`, so the cleanup used to see
    // loop == null, skipped unregister_fixed_file, and still zeroed
    // fixed_file_index: the bounded-table slot and its kernel fget
    // leaked permanently on every transport that reached stream_clear
    // without a prior cancel_and_close_fd.
    //
    // The unregister must still be gated on the loop's IO being alive:
    // after Loop.release() the fixed-file table and its free list are
    // freed, and writing into them from a GC'd transport corrupted the
    // heap. (The slot itself is meaningless in that state — the whole
    // table is gone with the loop.)
    const fd = py_transport.fd;
    if (fd >= 0) {
        // BUG-427/447: the cached pseudo-socket owns a dup of this fd —
        // close it and mark it closed (the GC path for transports that
        // never went through cancel_and_close_fd).
        extra_info.invalidate_socket(py_transport);
        if (py_transport.fixed_file_index != 0) {
            if (py_transport.loop) |loop_obj| {
                const loop_data = utils.get_data_ptr(Loop, @as(*LoopObject, @ptrCast(loop_obj)));
                if (loop_data.initialized) {
                    loop_data.io.unregister_fixed_file(py_transport.fixed_file_index);
                }
            }
            py_transport.fixed_file_index = 0;
        }
        if (py_transport.owns_fd) {
            _ = std.os.linux.close(fd);
        }
        py_transport.fd = -1;
    }

    python_c.deinitialize_object_fields(py_transport, &.{"protocol_buffer"});
    if (python_c.has_managed_dict(@ptrCast(py_transport))) {
        python_c.PyObject_ClearManagedDict(@ptrCast(py_transport));
    }
    py_transport.protocol_type = undefined;

    return 0;
}

pub fn stream_dealloc(self: ?*StreamTransportObject) callconv(.c) void {
    const instance = self.?;

    if (!instance.closed and instance.fd >= 0) {
        if (instance.loop) |loop| {
            const loop_obj: *Loop.Python.LoopObject = @ptrCast(@alignCast(loop));
            if (loop_obj.debug) {
                const msg = python_c.PyUnicode_FromFormat("unclosed transport <StreamTransport fd=%d>\x00", instance.fd);
                if (msg) |m| {
                    defer python_c.py_decref(m);
                    python_c.py_warn(python_c.PyExc_ResourceWarning.?, m, 1);
                }
            }
        }
    }

    python_c.PyObject_GC_UnTrack(instance);
    _ = stream_clear(instance);

    const @"type" = python_c.get_type(@ptrCast(instance)) orelse return;
    @"type".tp_free.?(@ptrCast(instance));
}

inline fn z_stream_init(self: *StreamTransportObject, args: ?PyObject, kwargs: ?PyObject) !c_int {
    var kwlist: [4][*c]u8 = undefined;
    kwlist[0] = @constCast("fd\x00");
    kwlist[1] = @constCast("protocol\x00");
    kwlist[2] = @constCast("loop\x00");
    kwlist[3] = null;

    var fd: i64 = -1;
    var py_protocol: ?PyObject = null;
    var loop: ?PyObject = null;

    if (python_c.PyArg_ParseTupleAndKeywords(args, kwargs, "LOO\x00", @ptrCast(&kwlist), &fd, &py_protocol, &loop) == 0) {
        return error.PythonError;
    }

    if (fd < 0 or fd > std.math.maxInt(std.posix.fd_t)) {
        python_c.raise_python_value_error("Invalid fd\x00");
        return error.PythonError;
    }

    if (!python_c.type_check(loop.?, Loop.Python.LoopType)) {
        python_c.raise_python_type_error("Invalid event loop. Only Talyn's loops are allow\x00");
        return error.PythonError;
    }

    const talyn_loop: *LoopObject = @ptrCast(loop.?);

    // Incref borrowed reference — free-threading GC can free it concurrently
    const protocol_ref = python_c.py_newref(py_protocol.?);
    defer python_c.py_decref(protocol_ref);

    try stream_init_configuration(self, protocol_ref, talyn_loop, @intCast(fd), false);

    return 0;
}

pub fn stream_init(self: ?*StreamTransportObject, args: ?PyObject, kwargs: ?PyObject) callconv(.c) c_int {
    return utils.execute_zig_function(z_stream_init, .{ self.?, args, kwargs });
}

pub fn stream_set_protocol(self: ?*StreamTransportObject, protocol: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    _ = set_protocol(instance, protocol.?) catch |err| {
        return utils.handle_zig_function_error(err, @as(?PyObject, null));
    };
    return python_c.get_py_none();
}
