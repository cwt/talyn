const std = @import("std");

const python_c = @import("python_c");
const PyObject = *python_c.PyObject;
const utils = @import("utils");
const CallbackManager = @import("callback_manager");

const Loop = @import("../../loop/main.zig");
const LoopObject = Loop.Python.LoopObject;

pub const ProtocolType = enum { Datagram };

pub const DatagramTransportObject = extern struct {
    ob_base: python_c.PyObject,

    loop: ?PyObject,
    fd: std.posix.fd_t,

    protocol: ?PyObject,
    protocol_datagram_received: ?PyObject,
    protocol_error_received: ?PyObject,
    protocol_connection_lost: ?PyObject,

    buffer_size: usize,
    writing_high_water_mark: usize,
    writing_low_water_mark: usize,
    is_writing: bool,
    closed: bool,
    read_task_id: usize = 0,
    fixed_file_index: u16 = 0,
    fixed_buffer_index: i32 = -1,
    buffer_ptr: ?[*]u8 = null,
    buffer_len: usize = 0,
};

pub const WriteTransport = @import("write.zig");
pub const ReadTransport = @import("read.zig");

pub const Constructors = @import("constructors.zig");
const ExtraInfo = @import("extra_info.zig");

pub fn cleanup_resources(instance: *DatagramTransportObject) void {
    if (instance.fixed_file_index != 0) {
        if (instance.loop) |loop| {
            const loop_obj: *LoopObject = @ptrCast(@alignCast(loop));
            const loop_data = utils.get_data_ptr(Loop, loop_obj);
            if (loop_data.initialized) {
                loop_data.io.unregister_fixed_file(instance.fixed_file_index);
            }
        }
        instance.fixed_file_index = 0;
    }
    if (instance.fixed_buffer_index != -1) {
        if (instance.loop) |loop| {
            const loop_obj: *LoopObject = @ptrCast(@alignCast(loop));
            const loop_data = utils.get_data_ptr(Loop, loop_obj);
            if (loop_data.initialized) {
                loop_data.io.release_buffer(@intCast(instance.fixed_buffer_index));
            }
        }
        instance.fixed_buffer_index = -1;
        instance.buffer_ptr = null;
        instance.buffer_len = 0;
    } else if (instance.buffer_len > 0) {
        // BUG-475: Always free heap-allocated receive buffers even when
        // loop_data.initialized is false (e.g. during or after loop.close()).
        // Only io_uring fixed-file/registered-buffer unregistrations above
        // depend on an active ring; loop_data.allocator remains valid for the
        // lifetime of the LoopObject (which `instance.loop` holds a strong
        // reference to).
        if (instance.buffer_ptr) |ptr| {
            const len = instance.buffer_len;
            instance.buffer_ptr = null;
            instance.buffer_len = 0;
            if (instance.loop) |loop| {
                const loop_obj: *LoopObject = @ptrCast(@alignCast(loop));
                const loop_data = utils.get_data_ptr(Loop, loop_obj);
                loop_data.allocator.free(ptr[0..len]);
            }
        } else {
            instance.buffer_len = 0;
        }
    }
}

fn datagram_dealloc(self: ?*DatagramTransportObject) callconv(.c) void {
    const instance = self.?;
    python_c.PyObject_GC_UnTrack(instance);
    cleanup_resources(instance);
    if (!instance.closed and instance.fd >= 0) {
        if (instance.loop) |loop| {
            const loop_obj: *LoopObject = @ptrCast(@alignCast(loop));
            if (loop_obj.debug) {
                const msg = python_c.PyUnicode_FromFormat("unclosed transport <DatagramTransport fd=%d>\x00", instance.fd);
                if (msg) |m| {
                    defer python_c.py_decref(m);
                    python_c.py_warn(python_c.PyExc_ResourceWarning.?, m, 1);
                }
            }
        }
    }
    if (instance.fd >= 0) {
        _ = std.os.linux.close(instance.fd);
        instance.fd = -1;
    }
    instance.closed = true;
    python_c.py_xdecref(instance.loop);
    python_c.py_xdecref(instance.protocol);
    python_c.py_xdecref(instance.protocol_datagram_received);
    python_c.py_xdecref(instance.protocol_error_received);
    python_c.py_xdecref(instance.protocol_connection_lost);

    const @"type" = python_c.get_type(@ptrCast(instance)) orelse return;
    @"type".tp_free.?(@ptrCast(instance));
}

fn datagram_traverse(self: ?*DatagramTransportObject, visit: python_c.visitproc, arg: ?*anyopaque) callconv(.c) c_int {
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

    return python_c.py_visit(instance, visit, arg);
}

fn datagram_clear(self: ?*DatagramTransportObject) callconv(.c) c_int {
    const instance = self.?;
    cleanup_resources(instance);
    if (instance.fd >= 0) {
        _ = std.os.linux.close(instance.fd);
        instance.fd = -1;
    }
    instance.closed = true;

    python_c.deinitialize_object_fields(instance, &.{});
    if (python_c.has_managed_dict(@ptrCast(instance))) {
        python_c.PyObject_ClearManagedDict(@ptrCast(instance));
    }
    return 0;
}

fn datagram_init(self: ?*DatagramTransportObject, args: ?PyObject, kwargs: ?PyObject) callconv(.c) c_int {
    return utils.execute_zig_function(Constructors.z_datagram_init, .{ self.?, args, kwargs });
}

fn datagram_sendto(self: ?*DatagramTransportObject, args: ?[*]?PyObject, nargs: isize, knames: ?PyObject) callconv(.c) ?PyObject {
    return WriteTransport.z_datagram_sendto(self.?, args.?[0..@as(usize, @intCast(nargs))], knames) catch |err| {
        return utils.handle_zig_function_error(err, null);
    };
}

fn datagram_close(self: ?*DatagramTransportObject, _: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    if (!instance.closed) {
        instance.closed = true;
        var loop_obj_ptr: ?*LoopObject = null;
        if (instance.loop) |loop| {
            const loop_obj: *LoopObject = @ptrCast(@alignCast(loop));
            loop_obj_ptr = loop_obj;
            const loop_data = utils.get_data_ptr(Loop, loop_obj);
            if (loop_data.initialized) {
                if (instance.read_task_id != 0) {
                    _ = loop_data.io.queue(.{ .CancelIO = instance.read_task_id }) catch |err| std.log.warn("queue cancel failed: {s}", .{@errorName(err)});
                }
                if (instance.fd >= 0) {
                    _ = loop_data.io.queue(.{ .CancelByFd = @intCast(instance.fd) }) catch |err| std.log.warn("queue cancel failed: {s}", .{@errorName(err)});
                }
                // BUG-367: unregister the fixed file BEFORE closing the fd —
                // the fixed table holds a kernel fget reference on the
                // struct file, so closing the userspace fd alone kept the
                // kernel socket alive (and the UDP port bound) until
                // dealloc's cleanup_resources ran, making an immediate
                // re-bind of the same port fail with EADDRINUSE.
                if (instance.fixed_file_index != 0) {
                    loop_data.io.unregister_fixed_file(instance.fixed_file_index);
                    instance.fixed_file_index = 0;
                }
            }
        }
        if (instance.fd >= 0) {
            _ = std.os.linux.close(instance.fd);
            instance.fd = -1;
        }
        // BUG-367: asyncio DatagramTransport contract — close() must
        // schedule protocol.connection_lost(None). The callback was cached
        // by set_protocol but never dispatched anywhere.
        if (loop_obj_ptr) |loop_obj| {
            schedule_datagram_connection_lost(instance, loop_obj);
        }
    }
    return python_c.get_py_none();
}

/// BUG-367: delivers protocol.connection_lost(None) for a closing
/// datagram transport. Mirrors the stream transport's
/// lifecycle.close_transports: dispatch synchronously when the loop is
/// already closed, otherwise via loop.call_soon. Callback failures are
/// routed to the loop's exception handler and never propagate into
/// close().
fn schedule_datagram_connection_lost(
    instance: *DatagramTransportObject,
    loop_obj: *LoopObject,
) void {
    const connection_lost = instance.protocol_connection_lost orelse return;

    const is_closed_attr = python_c.PyObject_GetAttrString(@ptrCast(loop_obj), "is_closed\x00") orelse {
        python_c.PyErr_Clear();
        return;
    };
    defer python_c.py_decref(is_closed_attr);
    const is_closed_py = python_c.PyObject_CallNoArgs(is_closed_attr) orelse {
        python_c.PyErr_Clear();
        return;
    };
    defer python_c.py_decref(is_closed_py);

    const none = python_c.get_py_none();
    defer python_c.py_decref(none);
    const rc = python_c.PyObject_IsTrue(is_closed_py);
    if (rc < 0) {
        python_c.PyErr_Clear();
        return;
    }
    if (rc == 1) {
        const ret = python_c.PyObject_CallOneArg(connection_lost, none);
        if (ret) |v| {
            python_c.py_decref(v);
        } else {
            const exc = python_c.PyErr_GetRaisedException();
            if (exc) |e| {
                defer python_c.py_decref(e);
                const ctx = python_c.PyDict_New();
                if (ctx) |c| {
                    defer python_c.py_decref(c);
                    const msg = python_c.PyUnicode_FromString("Exception in datagram connection_lost callback\x00");
                    if (msg) |m| {
                        defer python_c.py_decref(m);
                        _ = python_c.PyDict_SetItemString(c, "message\x00", m);
                    }
                    _ = python_c.PyDict_SetItemString(c, "exception\x00", e);
                    const ret2 = python_c.PyObject_CallMethod(@ptrCast(loop_obj), "call_exception_handler\x00", "O\x00", c);
                    if (ret2) |r2| python_c.py_decref(r2) else python_c.PyErr_Clear();
                }
            }
        }
        return;
    }

    const call_soon = python_c.PyObject_GetAttrString(@ptrCast(loop_obj), "call_soon\x00") orelse {
        python_c.PyErr_Clear();
        return;
    };
    defer python_c.py_decref(call_soon);
    const ret = python_c.PyObject_CallFunctionObjArgs(call_soon, connection_lost, none, @as(?*python_c.PyObject, null));
    if (ret) |v| python_c.py_decref(v) else python_c.PyErr_Clear();
}

fn datagram_abort(self: ?*DatagramTransportObject, _: ?PyObject) callconv(.c) ?PyObject {
    return datagram_close(self, null);
}

fn datagram_is_closing(self: ?*DatagramTransportObject, _: ?PyObject) callconv(.c) ?PyObject {
    return python_c.PyBool_FromLong(@intFromBool(self.?.closed));
}

fn datagram_get_extra_info(self: ?*DatagramTransportObject, args: ?[*]?PyObject, nargs: isize, knames: ?PyObject) callconv(.c) ?PyObject {
    // BUG-320: METH_O only accepted one positional argument, so the standard
    // asyncio call get_extra_info(name, default) raised TypeError. Parse
    // (name, default=None) with keyword support instead.
    return ExtraInfo.z_datagram_get_extra_info(self.?, args.?[0..@as(usize, @intCast(nargs))], knames) catch |err| {
        return utils.handle_zig_function_error(err, null);
    };
}

fn datagram_set_write_buffer_limits(self: ?*DatagramTransportObject, args: ?[*]?PyObject, nargs: isize, knames: ?PyObject) callconv(.c) ?PyObject {
    _ = WriteTransport.z_datagram_set_write_buffer_limits(self.?, args.?[0..@as(usize, @intCast(nargs))], knames) catch |err| {
        return utils.handle_zig_function_error(err, null);
    };
    return python_c.get_py_none();
}

fn datagram_get_write_buffer_size(self: ?*DatagramTransportObject, _: ?PyObject) callconv(.c) ?PyObject {
    return python_c.PyLong_FromUnsignedLongLong(@intCast(self.?.buffer_size));
}

fn datagram_get_write_buffer_limits(self: ?*DatagramTransportObject, _: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    const low = python_c.PyLong_FromUnsignedLongLong(@intCast(instance.writing_low_water_mark)) orelse return null;
    defer python_c.py_decref(low);
    const high = python_c.PyLong_FromUnsignedLongLong(@intCast(instance.writing_high_water_mark)) orelse return null;
    defer python_c.py_decref(high);

    return python_c.PyTuple_Pack(2, low, high);
}

const DatagramMethods: []const python_c.PyMethodDef = &[_]python_c.PyMethodDef{
    .{ .ml_name = "sendto\x00", .ml_meth = @ptrCast(&datagram_sendto), .ml_doc = "Send a datagram.\x00", .ml_flags = python_c.METH_FASTCALL | python_c.METH_KEYWORDS },
    .{ .ml_name = "close\x00", .ml_meth = @ptrCast(&datagram_close), .ml_doc = "Close the transport.\x00", .ml_flags = python_c.METH_NOARGS },
    .{ .ml_name = "abort\x00", .ml_meth = @ptrCast(&datagram_abort), .ml_doc = "Abort the transport.\x00", .ml_flags = python_c.METH_NOARGS },
    .{ .ml_name = "is_closing\x00", .ml_meth = @ptrCast(&datagram_is_closing), .ml_doc = "Return True if the transport is closing.\x00", .ml_flags = python_c.METH_NOARGS },
    .{ .ml_name = "get_extra_info\x00", .ml_meth = @ptrCast(&datagram_get_extra_info), .ml_doc = "Get extra transport info.\x00", .ml_flags = python_c.METH_FASTCALL | python_c.METH_KEYWORDS },
    .{ .ml_name = "set_write_buffer_limits\x00", .ml_meth = @ptrCast(&datagram_set_write_buffer_limits), .ml_doc = "Set write buffer limits.\x00", .ml_flags = python_c.METH_FASTCALL | python_c.METH_KEYWORDS },
    .{ .ml_name = "get_write_buffer_size\x00", .ml_meth = @ptrCast(&datagram_get_write_buffer_size), .ml_doc = "Get write buffer size.\x00", .ml_flags = python_c.METH_NOARGS },
    .{ .ml_name = "get_write_buffer_limits\x00", .ml_meth = @ptrCast(&datagram_get_write_buffer_limits), .ml_doc = "Get write buffer limits.\x00", .ml_flags = python_c.METH_NOARGS },
    .{ .ml_name = null, .ml_meth = null, .ml_doc = null, .ml_flags = 0 },
};

const DatagramSlots: []const python_c.PyType_Slot = &[_]python_c.PyType_Slot{
    .{ .slot = python_c.Py_tp_new, .pfunc = @constCast(&Constructors.datagram_new) },
    .{ .slot = python_c.Py_tp_init, .pfunc = @constCast(&datagram_init) },
    .{ .slot = python_c.Py_tp_dealloc, .pfunc = @constCast(&datagram_dealloc) },
    .{ .slot = python_c.Py_tp_traverse, .pfunc = @constCast(&datagram_traverse) },
    .{ .slot = python_c.Py_tp_clear, .pfunc = @constCast(&datagram_clear) },
    .{ .slot = python_c.Py_tp_methods, .pfunc = @constCast(DatagramMethods.ptr) },
    .{ .slot = python_c.Py_tp_doc, .pfunc = @constCast("Talyn DatagramTransport.\x00") },
    .{ .slot = 0, .pfunc = null },
};

// const PythonDatagramMembers: []const python_c.PyMemberDef = &[_]python_c.PyMemberDef{

var datagram_spec = python_c.PyType_Spec{
    .name = "talyn.DatagramTransport\x00",
    .basicsize = @sizeOf(DatagramTransportObject),
    .itemsize = 0,
    .flags = python_c.Py_TPFLAGS_DEFAULT | python_c.Py_TPFLAGS_BASETYPE | python_c.Py_TPFLAGS_HAVE_GC,
    .slots = @constCast(DatagramSlots.ptr),
};

pub var DatagramTransportType: ?*python_c.PyTypeObject = null;

pub fn create_type() !void {
    const dt = python_c.PyType_FromSpecWithBases(@constCast(&datagram_spec), utils.PythonImports.get("asyncio_datagram_transport")) orelse return error.PythonError;
    if (python_c.PyType_Ready(@ptrCast(dt)) < 0) {
        python_c.py_decref(dt);
        return error.PythonError;
    }
    DatagramTransportType = @ptrCast(dt);
}

test "BUG-350: tp_alloc-zeroed datagram transport must not release buffer slot 0" {
    // CPython's PyType_GenericAlloc zero-initializes the object, so the Zig
    // field defaults (`fixed_buffer_index = -1`, `fd = -1`) never apply.
    // Pre-fix, datagram_new left fixed_buffer_index == 0 — a VALID
    // RegisteredBufferPool slot — and any error-path cleanup with a live
    // `loop` released slot 0 while another transport was using it.
    if (python_c._c.Py_IsInitialized() == 0) {
        _ = python_c._c.Py_Initialize();
    }

    // Minimal PyTypeObject for tp_alloc (what PyType_GenericAlloc needs).
    var fake_type: python_c.PyTypeObject = std.mem.zeroes(python_c.PyTypeObject);
    fake_type.tp_basicsize = @sizeOf(DatagramTransportObject);
    fake_type.tp_flags = python_c.Py_TPFLAGS_DEFAULT | python_c.Py_TPFLAGS_HAVE_GC;
    fake_type.tp_alloc = @ptrCast(&python_c._c.PyType_GenericAlloc);

    const instance: *DatagramTransportObject = @ptrCast(@alignCast(Constructors.datagram_new(@ptrCast(&fake_type), null, null) orelse return error.PythonError));

    // BUG-350 constructor sentinels:
    try std.testing.expectEqual(@as(std.posix.fd_t, -1), instance.fd);
    try std.testing.expectEqual(@as(i32, -1), instance.fixed_buffer_index);

    // Live loop data on a fabricated LoopObject: init_configuration sets
    // `self.loop` before any fallible step, so a pre-lease failure leaves
    // the object with a non-null loop exactly like this.
    var loop_obj: Loop.Python.LoopObject = undefined;
    @memset(std.mem.asBytes(&loop_obj), 0);
    const loop_data = utils.get_data_ptr(Loop, &loop_obj);
    try loop_data.init(std.testing.allocator, 64);
    defer loop_data.release();
    instance.loop = @ptrCast(&loop_obj);

    // Hold one pool slot, as an unrelated live transport would.
    const held = loop_data.io.buffer_pool.lease() orelse return error.NoBufferSlots;

    // Error-path cleanup on the never-initialized transport must be a
    // pool no-op.
    cleanup_resources(instance);
    try std.testing.expectEqual(@as(i32, -1), instance.fixed_buffer_index);

    // The pool must still hand out every remaining slot exactly once.
    var seen: [Loop.Scheduling.IO.RegisteredBufferPool.SlotCount]bool = @splat(false);
    seen[held.index] = true;
    var leases: [Loop.Scheduling.IO.RegisteredBufferPool.SlotCount]u16 = undefined;
    var n: usize = 0;
    while (n < Loop.Scheduling.IO.RegisteredBufferPool.SlotCount) : (n += 1) {
        const leased = loop_data.io.buffer_pool.lease() orelse break;
        try std.testing.expect(!seen[leased.index]); // no slot handed out twice
        seen[leased.index] = true;
        leases[n] = leased.index;
    }
    // SlotCount - 1 remaining slots after the held lease; a spurious
    // release(0) pre-fix would yield SlotCount leases with index 0 twice.
    try std.testing.expectEqual(Loop.Scheduling.IO.RegisteredBufferPool.SlotCount - 1, n);
    try std.testing.expect(seen[0]); // slot 0 was still available exactly once

    // Restore the pool state (release everything but keep the held slot;
    // the loop release below tears the pool down anyway).
    for (leases[0..n]) |index| loop_data.io.buffer_pool.release(index);
}

test "BUG-475: cleanup_resources frees heap receive buffer even after loop.close()" {
    var loop_obj: Loop.Python.LoopObject = undefined;
    @memset(std.mem.asBytes(&loop_obj), 0);
    const loop_data = utils.get_data_ptr(Loop, &loop_obj);
    try loop_data.init(std.testing.allocator, 64);

    // Simulate a heap-backed DatagramTransport (registered buffer pool
    // exhausted or unavailable).
    const heap_buf = try loop_data.allocator.alloc(u8, 65536);
    var transport = std.mem.zeroes(DatagramTransportObject);
    transport.fd = -1;
    transport.fixed_buffer_index = -1;
    transport.loop = @ptrCast(&loop_obj);
    transport.buffer_ptr = heap_buf.ptr;
    transport.buffer_len = heap_buf.len;

    // Close the loop first (sets loop_data.initialized = false).
    loop_data.release();
    try std.testing.expect(!loop_data.initialized);

    // cleanup_resources must still free the 64 KiB heap buffer using
    // loop_data.allocator (std.testing.allocator fails the test on any leak).
    cleanup_resources(&transport);
    try std.testing.expect(transport.buffer_ptr == null);
    try std.testing.expectEqual(@as(usize, 0), transport.buffer_len);

    // Idempotent second call must be a safe no-op.
    cleanup_resources(&transport);
}
