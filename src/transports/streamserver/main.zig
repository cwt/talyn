const std = @import("std");

const python_c = @import("python_c");
const PyObject = *python_c.PyObject;

const utils = @import("utils");

const CallbackManager = @import("callback_manager");

const Loop = @import("../../loop/main.zig");
const LoopObject = Loop.Python.LoopObject;

const Stream = @import("../stream/main.zig");

pub const StreamServerObject = extern struct {
    ob_base: python_c.PyObject,

    loop: ?PyObject,
    protocol_factory: ?PyObject,
    server_fd: std.posix.fd_t,
    family: c_int,
    backlog: c_int,
    blocking_task_id: usize,
    closed: bool,
    // BUG-483: Explicit serving state so StreamServer created with
    // start_serving=False reports is_serving() == False until start_serving()
    // arms the accept loop.
    serving: bool = false,
    // BUG-33: When the kernel returns EMFILE/ENFILE ("too many open files")
    // from accept4, the accept callback must NOT re-enqueue immediately or the
    // server will spin at 100% CPU. The flag is set to true on the fatal error
    // path; the defer block skips re-enqueueing while it is set. The server can
    // resume accepting via `start_serving` (e.g., from a timer or external
    // signal) which clears the flag and re-enqueues.
    accept_paused: bool = false,
    server_ref: ?PyObject,

    pub fn deinit(self: *StreamServerObject) void {
        self.closed = true;
        self.serving = false;
        python_c.py_xdecref(self.loop);
        self.loop = null;
        python_c.py_xdecref(self.protocol_factory);
        self.protocol_factory = null;
        python_c.py_xdecref(self.server_ref);
        self.server_ref = null;
        if (self.server_fd >= 0) {
            _ = std.os.linux.close(self.server_fd);
            self.server_fd = -1;
        }
    }
};

fn streamserver_dealloc(self: ?*StreamServerObject) callconv(.c) void {
    const instance = self.?;
    python_c.PyObject_GC_UnTrack(instance);
    if (!instance.closed and instance.server_fd >= 0) {
        if (instance.loop) |loop| {
            const loop_obj: *Loop.Python.LoopObject = @ptrCast(@alignCast(loop));
            if (loop_obj.debug) {
                const msg = python_c.PyUnicode_FromFormat("unclosed server <StreamServerObject fd=%d>\x00", instance.server_fd);
                if (msg) |m| {
                    defer python_c.py_decref(m);
                    python_c.py_warn(python_c.PyExc_ResourceWarning.?, m, 1);
                }
            }
        }
    }
    instance.deinit();
    const @"type" = python_c.get_type(@ptrCast(instance)) orelse return;
    @"type".tp_free.?(@ptrCast(instance));
}

fn streamserver_traverse(self: ?*StreamServerObject, visit: python_c.visitproc, arg: ?*anyopaque) callconv(.c) c_int {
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

fn streamserver_clear(self: ?*StreamServerObject) callconv(.c) c_int {
    const instance = self.?;
    instance.deinit();

    python_c.deinitialize_object_fields(instance, &.{});
    if (python_c.has_managed_dict(@ptrCast(instance))) {
        python_c.PyObject_ClearManagedDict(@ptrCast(instance));
    }
    return 0;
}

fn streamserver_new(@"type": ?*python_c.PyTypeObject, _: ?PyObject, _: ?PyObject) callconv(.c) ?PyObject {
    const instance: *StreamServerObject = @ptrCast(@"type".?.tp_alloc.?(@"type".?, 0) orelse return null);
    // BUG-455: tp_alloc zero-fills the struct, which would leave server_fd = 0
    // (stdin) and closed = false before __init__ runs. Initialize safe
    // sentinels immediately so bare/failed construction never closes fd 0.
    instance.loop = null;
    instance.protocol_factory = null;
    instance.server_fd = -1;
    instance.family = 0;
    instance.backlog = 0;
    instance.blocking_task_id = 0;
    instance.closed = true;
    instance.serving = false;
    instance.accept_paused = false;
    instance.server_ref = null;
    return @ptrCast(instance);
}

fn z_streamserver_init(self: *StreamServerObject, py_loop: ?PyObject, py_protocol_factory: ?PyObject, py_server_fd: ?PyObject, py_family: ?PyObject, py_backlog: ?PyObject) !c_int {
    if (self.loop != null or self.server_fd >= 0) {
        python_c.raise_python_runtime_error("StreamServer is already initialized\x00");
        return error.PythonError;
    }
    if (python_c.PyCallable_Check(py_protocol_factory.?) <= 0) {
        python_c.raise_python_type_error("protocol_factory must be callable\x00");
        return error.PythonError;
    }

    const fd = python_c.PyLong_AsLongLong(py_server_fd.?);
    if (python_c.PyErr_Occurred() != null) return error.PythonError;
    if (fd < 0 or fd > std.math.maxInt(std.posix.fd_t)) {
        python_c.raise_python_value_error("Invalid fd\x00");
        return error.PythonError;
    }

    const family = if (py_family) |f| blk: {
        const f_val = python_c.PyLong_AsLong(f);
        if (python_c.PyErr_Occurred() != null) return error.PythonError;
        break :blk try utils.checkedNarrow(c_int, f_val, "invalid address family\x00");
    } else std.posix.AF.INET;

    const backlog: c_int = if (py_backlog) |b| blk: {
        const b_val = python_c.PyLong_AsInt(b);
        if (b_val == -1 and python_c.PyErr_Occurred() != null) return error.PythonError;
        break :blk @intCast(b_val);
    } else 100;

    self.loop = python_c.py_newref(py_loop.?);
    self.protocol_factory = python_c.py_newref(py_protocol_factory.?);
    self.server_fd = @intCast(fd);
    self.family = family;
    self.backlog = backlog;
    self.blocking_task_id = 0;
    self.closed = false;
    self.serving = false;
    // BUG-33: Initialize pause flag explicitly. Default in struct definition is
    // only applied by struct literals, not by field-by-field assignment.
    self.accept_paused = false;
    self.server_ref = null;

    return 0;
}

fn streamserver_init(self: ?*StreamServerObject, args: ?PyObject, kwargs: ?PyObject) callconv(.c) c_int {
    var py_loop: ?PyObject = null;
    var py_protocol_factory: ?PyObject = null;
    var py_server_fd: ?PyObject = null;
    var py_family: ?PyObject = null;
    var py_backlog: ?PyObject = null;

    var kwlist: [6][*c]u8 = undefined;
    kwlist[0] = @constCast("loop\x00");
    kwlist[1] = @constCast("protocol_factory\x00");
    kwlist[2] = @constCast("server_fd\x00");
    kwlist[3] = @constCast("family\x00");
    kwlist[4] = @constCast("backlog\x00");
    kwlist[5] = null;

    if (python_c.PyArg_ParseTupleAndKeywords(args, kwargs, "OOOO|O\x00", @ptrCast(&kwlist), &py_loop, &py_protocol_factory, &py_server_fd, &py_family, &py_backlog) == 0) {
        return -1;
    }

    return utils.execute_zig_function(z_streamserver_init, .{
        self.?, py_loop, py_protocol_factory, py_server_fd, py_family, py_backlog,
    });
}

fn accept_callback(data: *const CallbackManager.CallbackData) !void {
    const server: *StreamServerObject = @ptrCast(@alignCast(data.user_data.?));

    defer python_c.py_decref(@ptrCast(server));

    // BUG-336: this accept arm is complete — its BlockingTask slot is freed
    // and may be synchronously reused by Python below (protocol_factory /
    // connection_made can schedule call_later timers). Drop the stale ID
    // before any Python runs so a later close() cannot CancelIO the new
    // occupant; the deferred re-arm installs the next arm's ID.
    server.blocking_task_id = 0;

    if (data.cancelled() or server.closed) return;

    // BUG-33: Skip re-enqueueing when a fatal error (EMFILE/ENFILE) pauses
    // the accept loop, otherwise the server spins at 100% CPU.
    defer {
        // BUG-438 (extending BUG-33): re-evaluate at defer time —
        // protocol_factory() / connection_made() may have closed the server
        // (server_fd -> -1, closed = true); the pre-computed flag then
        // queued a WaitReadable on fd -1 (bad SQE) and burned a retry.
        if (!server.closed and server.server_fd >= 0 and server.loop != null and !server.accept_paused) {
            // A re-arm failure here (e.g. transient SQ-ring or blocking-task
            // pool exhaustion) must NOT be silently dropped — otherwise the
            // listening socket loses its watcher permanently and the proxy
            // stops accepting new connections. Schedule a retry instead.
            enqueue_accept(server) catch schedule_accept_retry(server);
        }
    }

    const io_uring_err = data.io_uring_err();
    if (io_uring_err != .SUCCESS) {
        const exception = python_c.PyObject_CallFunction(python_c.PyExc_OSError, "Ls\x00", @as(c_long, @intFromEnum(io_uring_err)), "Accept error\x00") orelse return error.PythonError;
        python_c.PyErr_SetRaisedException(exception);
        return error.PythonError;
    }

    const client_fd_ret = std.os.linux.accept4(server.server_fd, null, null, @as(u32, @intCast(std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC)));
    const client_fd_signed = @as(isize, @bitCast(client_fd_ret));
    if (client_fd_signed < 0) {
        // accept4 failed
        const errno_val = -client_fd_signed;
        const eagain = @intFromEnum(std.os.linux.E.AGAIN);
        const eintr = @intFromEnum(std.os.linux.E.INTR);
        if (errno_val == eagain or errno_val == eintr) {
            return;
        }
        // BUG-33: EMFILE/ENFILE mean we've hit the per-process or system-wide
        // file-descriptor limit. Re-enqueueing immediately would spin at 100%
        // CPU because the kernel keeps completing accept with the same error.
        // Pause the accept loop, but schedule a retry so it automatically
        // resumes once file descriptors become available again. Without this
        // retry the listener is lost permanently (the proxy stops accepting).
        const emfile = @intFromEnum(std.os.linux.E.MFILE);
        const enfile = @intFromEnum(std.os.linux.E.NFILE);
        if (errno_val == emfile or errno_val == enfile) {
            server.accept_paused = true;
            // BUG-438: no local re-enqueue flag anymore — the defer
            // re-checks accept_paused at run time.
            // Schedule a retry instead of propagating an error: the listener
            // must not be lost, and surfacing this as a callback exception
            // would spam the log (and, in the stock loop, terminate it).
            schedule_accept_retry(server);
            return;
        }
        return error.SystemResources;
    }
    const client_fd: std.posix.fd_t = @intCast(client_fd_ret);
    var owns_fd = true;
    defer {
        if (owns_fd) _ = std.os.linux.close(client_fd);
    }

    const loop = server.loop.?;
    _ = utils.get_data_ptr(Loop, @as(*Loop.Python.LoopObject, @ptrCast(loop)));

    const protocol_factory = server.protocol_factory orelse return;
    const protocol = python_c.PyObject_CallNoArgs(protocol_factory) orelse return error.PythonError;
    defer python_c.py_decref(protocol);

    const transport = try Stream.Constructors.new_stream_transport(
        protocol,
        @ptrCast(loop),
        client_fd,
        false,
    );
    owns_fd = false;
    defer python_c.py_decref(@ptrCast(transport));
    errdefer _ = Stream.Lifecyle.transport_force_close(transport, null);

    // BUG-376: resolve the weakref to the Python Server wrapper installed
    // by Server.__init__ (it may already be gone — a dead weakref calls
    // back as Py_None, then tracking is a no-op) so the accepted
    // transport reports back. The transport keeps the only extra strong
    // ref to the Server (bound to be released by the detach-once block),
    // so the weakref avoids pinning the wrapper.
    if (server.server_ref) |wref| {
        var resolved: ?PyObject = null;
        if (python_c.PyObject_CallNoArgs(wref)) |resolved_obj| {
            if (python_c.is_none(resolved_obj)) {
                // The Server wrapper is gone; nothing to report to.
                python_c.py_decref(resolved_obj);
            } else {
                resolved = resolved_obj;
            }
        } else {
            python_c.PyErr_Clear();
        }
        if (resolved) |srv| {
            defer python_c.py_decref(srv);

            const attach = python_c.PyObject_GetAttrString(srv, "_attach\x00") orelse return error.PythonError;
            defer python_c.py_decref(attach);
            const r = python_c.PyObject_CallOneArg(attach, @ptrCast(transport)) orelse return error.PythonError;
            python_c.py_decref(r);
            transport.server_ref = python_c.py_newref(srv);
        }
    }

    const connection_made = python_c.PyObject_GetAttrString(protocol, "connection_made\x00") orelse return error.PythonError;
    defer python_c.py_decref(connection_made);

    const ret = python_c.PyObject_CallOneArg(connection_made, @ptrCast(transport)) orelse return error.PythonError;
    python_c.py_decref(ret);
}

fn enqueue_accept(server: *StreamServerObject) !void {
    const loop_data = utils.get_data_ptr(Loop, @as(*Loop.Python.LoopObject, @ptrCast(server.loop.?)));
    const fd = server.server_fd;

    server.blocking_task_id = try loop_data.io.queue(.{
        .WaitReadable = .{
            .fd = fd,
            .callback = .{
                .func = &accept_callback,
                .cleanup = null,
                .data = .{
                    .user_data = server,
                },
            },
        },
    });
    python_c.py_incref(@ptrCast(server));
}

/// Re-arm the accept watcher after a fatal (EMFILE/ENFILE) or transient
/// re-arm failure. The callback is scheduled on the loop's timer so we do not
/// busy-spin while descriptors are still exhausted; once `enqueue_accept`
/// succeeds (descriptors freed) the listener resumes. If it still fails, we
/// pause again and schedule another retry, guaranteeing eventual recovery.
fn schedule_accept_retry(server: *StreamServerObject) void {
    const loop_obj = @as(*Loop.Python.LoopObject, @ptrCast(server.loop.?));
    const loop_data = utils.get_data_ptr(Loop, loop_obj);

    const cb = CallbackManager.Callback{
        .func = &accept_retry_callback,
        .cleanup = null,
        .data = .{ .user_data = server },
    };

    // Hold a reference for the lifetime of the pending timer callback.
    python_c.py_incref(@ptrCast(server));
    if (Loop.Scheduling.IO.queue(&loop_data.io, .{
        .WaitTimer = .{
            .callback = cb,
            // Retry shortly; bounded rate, no spin.
            .duration = .{ .sec = 0, .nsec = 250_000_000 },
            .delay_type = .Relative,
        },
    })) |_| {
        // Timer scheduled; reference is owned by the pending callback now.
    } else |_| {
        // Timer could not be queued; drop the held reference and leave the
        // listener paused. This path is extremely unlikely (timers need no
        // fds), but if it happens the listener stays paused.
        python_c.py_decref(@ptrCast(server));
    }
}

fn accept_retry_callback(data: *const CallbackManager.CallbackData) !void {
    const server: *StreamServerObject = @ptrCast(@alignCast(data.user_data.?));
    defer python_c.py_decref(@ptrCast(server));

    if (data.cancelled() or server.closed or server.loop == null) return;

    server.accept_paused = false;
    enqueue_accept(server) catch {
        // Still cannot accept (descriptors still exhausted, or ring busy).
        // Re-pause and schedule another retry so we recover once resources
        // become available.
        schedule_accept_retry(server);
    };
}

pub fn z_close_server(self: *StreamServerObject) !void {
    if (self.closed) return;
    self.closed = true;
    self.serving = false;

    const blocking_task_id = self.blocking_task_id;
    if (blocking_task_id > 0) {
        if (self.loop) |py_loop| {
            const loop_data = utils.get_data_ptr(Loop, @as(*Loop.Python.LoopObject, @ptrCast(py_loop)));
            _ = try loop_data.io.queue(.{ .CancelIO = blocking_task_id });
        }
        self.blocking_task_id = 0;
    }
    if (self.server_fd >= 0) {
        _ = std.os.linux.close(self.server_fd);
        self.server_fd = -1;
    }
}

fn streamserver_close(self: ?*StreamServerObject, _: ?PyObject) callconv(.c) ?PyObject {
    z_close_server(self.?) catch |err| {
        return utils.handle_zig_function_error(err, null);
    };
    return python_c.get_py_none();
}

fn streamserver_is_serving(self: ?*StreamServerObject, _: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    return python_c.PyBool_FromLong(@intFromBool(instance.serving and !instance.closed and !instance.accept_paused and instance.server_fd >= 0));
}

fn streamserver_start_serving(self: ?*StreamServerObject, _: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    if (instance.closed or instance.server_fd < 0) {
        return python_c.get_py_none();
    }
    if (instance.serving and !instance.accept_paused and instance.blocking_task_id > 0) {
        return python_c.get_py_none();
    }
    start_serving(instance) catch |err| {
        return utils.handle_zig_function_error(err, null);
    };
    return python_c.get_py_none();
}

fn streamserver_get_loop(self: ?*StreamServerObject, _: ?PyObject) callconv(.c) ?PyObject {
    if (self.?.loop) |loop| {
        return python_c.py_newref(loop);
    }
    return python_c.get_py_none();
}

/// BUG-376: attach the wrapper Python Server object (talyn.server.Server)
/// so accepted connections bump its _active_count (via _attach at accept
/// and _detach at connection_lost). The wrapper has no __dict__, so this
/// METH_O setter is the only way Python can install the reference.
fn streamserver_set_server_ref(self: ?*StreamServerObject, srv: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    const new_ref = srv.?;
    python_c.py_incref(new_ref);
    const old = instance.server_ref;
    instance.server_ref = new_ref;
    if (old) |o| python_c.py_decref(o);
    return python_c.get_py_none();
}

fn streamserver_get_socket(self: ?*StreamServerObject, _: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    if (instance.server_fd < 0) {
        python_c.raise_python_runtime_error("Server socket is closed\x00");
        return null;
    }

    const socket_module = utils.PythonImports.get("socket_module");
    const fromfd = python_c.PyObject_GetAttrString(socket_module, "fromfd\x00") orelse return null;
    defer python_c.py_decref(fromfd);

    const py_fd = python_c.PyLong_FromLong(@intCast(instance.server_fd)) orelse return null;
    defer python_c.py_decref(py_fd);
    const family_obj = python_c.PyLong_FromLong(instance.family) orelse return null;
    defer python_c.py_decref(family_obj);
    const type_obj = python_c.PyLong_FromLong(std.posix.SOCK.STREAM) orelse return null;
    defer python_c.py_decref(type_obj);

    const args = python_c.PyTuple_Pack(3, py_fd, family_obj, type_obj) orelse return null;
    defer python_c.py_decref(args);

    return python_c.PyObject_CallObject(fromfd, args);
}

const PythonStreamServerMethods: []const python_c.PyMethodDef = &[_]python_c.PyMethodDef{
    python_c.PyMethodDef{
        .ml_name = "close\x00",
        .ml_meth = @ptrCast(&streamserver_close),
        .ml_doc = "Close the server.\x00",
        .ml_flags = python_c.METH_NOARGS,
    },
    python_c.PyMethodDef{
        .ml_name = "is_serving\x00",
        .ml_meth = @ptrCast(&streamserver_is_serving),
        .ml_doc = "Return True if the server is accepting connections.\x00",
        .ml_flags = python_c.METH_NOARGS,
    },
    python_c.PyMethodDef{
        .ml_name = "start_serving\x00",
        .ml_meth = @ptrCast(&streamserver_start_serving),
        .ml_doc = "Start accepting connections.\x00",
        .ml_flags = python_c.METH_NOARGS,
    },
    python_c.PyMethodDef{
        .ml_name = "get_loop\x00",
        .ml_meth = @ptrCast(&streamserver_get_loop),
        .ml_doc = "Return the event loop.\x00",
        .ml_flags = python_c.METH_NOARGS,
    },
    python_c.PyMethodDef{
        .ml_name = "set_server_ref\x00",
        .ml_meth = @ptrCast(&streamserver_set_server_ref),
        .ml_doc = "BUG-376: install the Python Server wrapper this server reports connections to.\x00",
        .ml_flags = python_c.METH_O,
    },
    python_c.PyMethodDef{
        .ml_name = "_get_socket\x00",
        .ml_meth = @ptrCast(&streamserver_get_socket),
        .ml_doc = "Return the server socket.\x00",
        .ml_flags = python_c.METH_NOARGS,
    },
    python_c.PyMethodDef{ .ml_name = null, .ml_meth = null, .ml_doc = null, .ml_flags = 0 },
};

const PythonStreamServerSlots: []const python_c.PyType_Slot = &[_]python_c.PyType_Slot{
    python_c.PyType_Slot{ .slot = python_c.Py_tp_dealloc, .pfunc = @ptrCast(@constCast(&streamserver_dealloc)) },
    python_c.PyType_Slot{ .slot = python_c.Py_tp_traverse, .pfunc = @ptrCast(@constCast(&streamserver_traverse)) },
    python_c.PyType_Slot{ .slot = python_c.Py_tp_clear, .pfunc = @ptrCast(@constCast(&streamserver_clear)) },
    python_c.PyType_Slot{ .slot = python_c.Py_tp_init, .pfunc = @ptrCast(@constCast(&streamserver_init)) },
    python_c.PyType_Slot{ .slot = python_c.Py_tp_new, .pfunc = @ptrCast(@constCast(&streamserver_new)) },
    python_c.PyType_Slot{ .slot = python_c.Py_tp_methods, .pfunc = @constCast(PythonStreamServerMethods.ptr) },
    python_c.PyType_Slot{ .slot = python_c.Py_tp_doc, .pfunc = @constCast("Talyn stream server.\x00") },
    python_c.PyType_Slot{ .slot = 0, .pfunc = null },
};

var server_spec = python_c.PyType_Spec{
    .name = "talyn.StreamServer\x00",
    .basicsize = @sizeOf(StreamServerObject),
    .itemsize = 0,
    .flags = python_c.Py_TPFLAGS_DEFAULT | python_c.Py_TPFLAGS_BASETYPE | python_c.Py_TPFLAGS_HAVE_GC,
    .slots = @constCast(PythonStreamServerSlots.ptr),
};

pub var StreamServerType: ?*python_c.PyTypeObject = null;

pub fn create_type() !void {
    const ss = python_c.PyType_FromSpecWithBases(&server_spec, null) orelse return error.PythonError;
    if (python_c.PyType_Ready(@ptrCast(ss)) < 0) {
        python_c.py_decref(ss);
        return error.PythonError;
    }
    StreamServerType = @ptrCast(ss);
}

pub fn start_serving(server: *StreamServerObject) !void {
    // BUG-33: Clear the pause flag when (re)starting serving so a previously
    // paused server (e.g., from EMFILE/ENFILE) can resume accepting.
    // BUG-483: Arm accept idempotently and mark serving=true only once armed.
    server.accept_paused = false;
    if (server.loop != null and !server.closed and server.server_fd >= 0) {
        if (server.blocking_task_id == 0) {
            try enqueue_accept(server);
        }
        server.serving = true;
    }
}

const testing = std.testing;

// BUG-33: start_serving must clear the accept_paused flag.
test "BUG-33: start_serving clears accept_paused" {
    var server: StreamServerObject = .{
        .ob_base = undefined,
        .loop = null,
        .protocol_factory = null,
        .server_fd = -1,
        .family = 0,
        .backlog = 0,
        .blocking_task_id = 0,
        .closed = false,
        .accept_paused = true, // Simulate paused state from EMFILE/ENFILE
        .server_ref = null,
    };
    // start_serving clears the pause flag and re-arms the accept watcher.
    try start_serving(&server);
    try testing.expect(!server.accept_paused);
    try testing.expect(!server.closed);
}
