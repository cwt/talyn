const std = @import("std");
const python_c = @import("python_c");
const PyObject = *python_c.PyObject;
const utils = @import("utils");
const CallbackManager = @import("callback_manager");
const Loop = @import("../../loop/main.zig");
const LoopObject = Loop.Python.LoopObject;

pub const SubprocessTransportObject = extern struct {
    ob_base: python_c.PyObject,

    loop: ?PyObject,
    protocol: ?PyObject,
    popen: ?PyObject,
    pid: std.posix.pid_t,
    returncode: ?PyObject,

    pidfd_task_id: usize,
    pidfd: std.posix.fd_t,
    closed: bool,
    connection_lost_notified: bool,
};

/// BUG-366: closes the transport's pidfd if it is still open and clears
/// the field. Safe to call from every exit path (cancelled callback,
/// watcher cleanup, dealloc): the >= 0 guard makes double-close
/// impossible, and the watcher holds a transport reference throughout
/// its execution, so a concurrent dealloc cannot interleave.
inline fn close_pidfd(transport: *SubprocessTransportObject) void {
    if (transport.pidfd >= 0) {
        _ = std.os.linux.close(transport.pidfd);
        transport.pidfd = -1;
    }
}

fn subprocess_new(@"type": ?*python_c.PyTypeObject, _: ?PyObject, _: ?PyObject) callconv(.c) ?PyObject {
    const instance: *SubprocessTransportObject = @ptrCast(@"type".?.tp_alloc.?(@"type".?, 0) orelse return null);
    // BUG-455: tp_alloc zero-fills the struct, which would leave pidfd = 0
    // (stdin), pid = 0 (process group), and closed = false. Initialize safe
    // sentinels immediately.
    instance.loop = null;
    instance.protocol = null;
    instance.popen = null;
    instance.pid = -1;
    instance.returncode = null;
    instance.pidfd_task_id = 0;
    instance.pidfd = -1;
    instance.closed = true;
    instance.connection_lost_notified = true;
    return @ptrCast(instance);
}

fn subprocess_dealloc(self: ?*SubprocessTransportObject) callconv(.c) void {
    const instance = self.?;
    python_c.PyObject_GC_UnTrack(@ptrCast(instance));
    if (!instance.closed) {
        if (instance.loop) |loop| {
            const loop_obj: *LoopObject = @ptrCast(@alignCast(loop));
            if (loop_obj.debug) {
                const msg = python_c.PyUnicode_FromFormat("unclosed transport <SubprocessTransport pid=%d>\x00", instance.pid);
                if (msg) |m| {
                    defer python_c.py_decref(m);
                    python_c.py_warn(python_c.PyExc_ResourceWarning.?, m, 1);
                }
            }
        }
    }
    // BUG-366: final safety net - any watcher exit path that missed the
    // close (cancelled callback, cleanup) must not leak the descriptor
    // into process death.
    close_pidfd(instance);
    python_c.py_xdecref(instance.loop);
    python_c.py_xdecref(instance.protocol);
    python_c.py_xdecref(instance.popen);
    python_c.py_xdecref(instance.returncode);
    const @"type" = python_c.get_type(@ptrCast(instance)) orelse return;
    @"type".tp_free.?(@ptrCast(instance));
}

fn subprocess_traverse(self: ?*SubprocessTransportObject, visit: python_c.visitproc, arg: ?*anyopaque) callconv(.c) c_int {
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

    var vret: c_int = 0;
    if (instance.loop) |obj| {
        vret = visit.?(@ptrCast(obj), arg);
        if (vret != 0) return vret;
    }
    if (instance.protocol) |obj| {
        vret = visit.?(@ptrCast(obj), arg);
        if (vret != 0) return vret;
    }
    if (instance.popen) |obj| {
        vret = visit.?(@ptrCast(obj), arg);
        if (vret != 0) return vret;
    }
    if (instance.returncode) |obj| {
        vret = visit.?(@ptrCast(obj), arg);
        if (vret != 0) return vret;
    }
    return 0;
}

fn subprocess_clear(self: ?*SubprocessTransportObject) callconv(.c) c_int {
    const instance = self.?;
    close_pidfd(instance);
    python_c.py_decref_and_set_null(&instance.loop);
    python_c.py_decref_and_set_null(&instance.protocol);
    python_c.py_decref_and_set_null(&instance.popen);
    python_c.py_decref_and_set_null(&instance.returncode);

    if (python_c.has_managed_dict(@ptrCast(instance))) {
        python_c.PyObject_ClearManagedDict(@ptrCast(instance));
    }
    return 0;
}

fn subprocess_get_pid(self: ?*SubprocessTransportObject, _: ?PyObject) callconv(.c) ?PyObject {
    return python_c.PyLong_FromLong(@intCast(self.?.pid));
}

fn subprocess_get_returncode(self: ?*SubprocessTransportObject, _: ?PyObject) callconv(.c) ?PyObject {
    if (self.?.returncode) |rc| return python_c.py_newref(rc);
    return python_c.get_py_none();
}

fn subprocess_kill(self: ?*SubprocessTransportObject, _: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    if (instance.pid <= 0) {
        return utils.handle_zig_function_error(error.ProcessNotFound, null);
    }
    std.posix.kill(instance.pid, std.posix.SIG.KILL) catch |err| {
        return utils.handle_zig_function_error(err, null);
    };
    return python_c.get_py_none();
}

fn subprocess_terminate(self: ?*SubprocessTransportObject, _: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    if (instance.pid <= 0) {
        return utils.handle_zig_function_error(error.ProcessNotFound, null);
    }
    std.posix.kill(instance.pid, std.posix.SIG.TERM) catch |err| {
        return utils.handle_zig_function_error(err, null);
    };
    return python_c.get_py_none();
}

fn subprocess_send_signal(self: ?*SubprocessTransportObject, arg: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    const sig_val = python_c.PyLong_AsInt(arg.?);
    if (sig_val == -1 and python_c.PyErr_Occurred() != null) return null;
    if (sig_val <= 0 or sig_val > 64) {
        python_c.raise_python_value_error("Invalid signal\x00");
        return null;
    }
    if (instance.pid <= 0) {
        return utils.handle_zig_function_error(error.ProcessNotFound, null);
    }
    const sig = sig_val;
    const sig_enum = std.enums.fromInt(std.os.linux.SIG, @as(@typeInfo(std.os.linux.SIG).@"enum".tag_type, @intCast(sig))) orelse {
        python_c.raise_python_value_error("Invalid signal\x00");
        return null;
    };
    std.posix.kill(instance.pid, sig_enum) catch |err| {
        return utils.handle_zig_function_error(err, null);
    };
    return python_c.get_py_none();
}

fn subprocess_get_pipe_transport(self: ?*SubprocessTransportObject, arg: ?PyObject) callconv(.c) ?PyObject {
    _ = self;
    _ = arg;
    return python_c.get_py_none();
}

fn subprocess_get_extra_info(self: ?*SubprocessTransportObject, args: ?PyObject, kwargs: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    const name_obj = python_c.PyTuple_GetItem(args, 0) orelse return null;
    const name_c = python_c.PyUnicode_AsUTF8(name_obj) orelse return null;

    // BUG-320: resolve the caller-provided default (default= keyword or a
    // second positional argument); unknown keys must return it instead of
    // an unconditional Py_None.
    var default_obj: ?PyObject = null;
    if (kwargs) |kw| {
        if (python_c.PyDict_GetItemString(kw, "default\x00")) |d| default_obj = d; // borrowed
    }
    if (default_obj == null and python_c.PyTuple_Size(args) >= 2) {
        default_obj = python_c.PyTuple_GetItem(args, 1); // borrowed
    }

    if (std.mem.eql(u8, std.mem.span(name_c), "subprocess")) {
        if (instance.popen) |p| return python_c.py_newref(p);
        if (default_obj) |d| return python_c.py_newref(d);
        return python_c.get_py_none();
    }
    if (std.mem.eql(u8, std.mem.span(name_c), "pid")) {
        return python_c.PyLong_FromLong(@intCast(instance.pid));
    }
    if (default_obj) |d| return python_c.py_newref(d);
    return python_c.get_py_none();
}

fn subprocess_is_closing(self: ?*SubprocessTransportObject, _: ?PyObject) callconv(.c) ?PyObject {
    return python_c.PyBool_FromLong(@intCast(@intFromBool(self.?.closed)));
}

fn subprocess_close(self: ?*SubprocessTransportObject, _: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    if (!instance.closed) {
        instance.closed = true;

        // BUG-472: Follow CPython BaseSubprocessTransport.close() semantics.
        // If the child is still running, send SIGKILL and keep the pidfd
        // watcher armed while the loop is open so pidfd_exit_callback reaps
        // the child, populates returncode, closes pidfd, and delivers
        // process_exited + connection_lost(None) once (unblocking proc.wait()).
        if (instance.returncode == null and instance.pid > 0) {
            _ = std.os.linux.kill(instance.pid, std.os.linux.SIG.KILL);
        }

        const loop_alive = blk: {
            if (instance.loop) |py_loop| {
                const loop_obj: *LoopObject = @ptrCast(py_loop);
                const loop_data = utils.get_data_ptr(Loop, loop_obj);
                break :blk loop_data.initialized;
            }
            break :blk false;
        };

        if (!loop_alive or instance.pidfd_task_id == 0) {
            if (instance.pidfd_task_id > 0) {
                instance.pidfd_task_id = 0;
            }
            if (instance.returncode == null) {
                if (reap_child_sync(instance.pid, instance.pidfd)) |rc| {
                    finish_pidfd_exit(instance, rc);
                    return python_c.get_py_none();
                }
            }
            close_pidfd(instance);
            dispatch_subprocess_connection_lost_once(instance, null);
        }
    }
    return python_c.get_py_none();
}

fn subprocess_get_popen(self: ?*SubprocessTransportObject, _: ?*anyopaque) callconv(.c) ?PyObject {
    if (self.?.popen) |p| return python_c.py_newref(p);
    return python_c.get_py_none();
}

fn subprocess_set_popen(self: ?*SubprocessTransportObject, value: ?PyObject, _: ?*anyopaque) callconv(.c) c_int {
    const instance = self.?;
    python_c.py_xdecref(instance.popen);
    instance.popen = if (value) |v| python_c.py_newref(v) else null;
    return 0;
}

const SubprocessGetSet: []const python_c.PyGetSetDef = &[_]python_c.PyGetSetDef{
    .{ .name = "_popen", .get = @ptrCast(&subprocess_get_popen), .set = @ptrCast(&subprocess_set_popen), .doc = "Popen object", .closure = null },
    .{ .name = null, .get = null, .set = null, .doc = null, .closure = null },
};

const SubprocessMethods: []const python_c.PyMethodDef = &[_]python_c.PyMethodDef{
    .{ .ml_name = "get_pid", .ml_meth = @ptrCast(&subprocess_get_pid), .ml_doc = "Get PID.", .ml_flags = python_c.METH_NOARGS },
    .{ .ml_name = "get_returncode", .ml_meth = @ptrCast(&subprocess_get_returncode), .ml_doc = "Get returncode.", .ml_flags = python_c.METH_NOARGS },
    .{ .ml_name = "kill", .ml_meth = @ptrCast(&subprocess_kill), .ml_doc = "SIGKILL.", .ml_flags = python_c.METH_NOARGS },
    .{ .ml_name = "terminate", .ml_meth = @ptrCast(&subprocess_terminate), .ml_doc = "SIGTERM.", .ml_flags = python_c.METH_NOARGS },
    .{ .ml_name = "send_signal", .ml_meth = @ptrCast(&subprocess_send_signal), .ml_doc = "Send signal.", .ml_flags = python_c.METH_O },
    .{ .ml_name = "get_pipe_transport", .ml_meth = @ptrCast(&subprocess_get_pipe_transport), .ml_doc = "Get pipe transport for fd.", .ml_flags = python_c.METH_O },
    .{ .ml_name = "get_extra_info", .ml_meth = @ptrCast(&subprocess_get_extra_info), .ml_doc = "Get extra info.", .ml_flags = python_c.METH_VARARGS | python_c.METH_KEYWORDS },
    .{ .ml_name = "is_closing", .ml_meth = @ptrCast(&subprocess_is_closing), .ml_doc = "Return True if the transport is closing or closed.", .ml_flags = python_c.METH_NOARGS },
    .{ .ml_name = "close", .ml_meth = @ptrCast(&subprocess_close), .ml_doc = "Close.", .ml_flags = python_c.METH_NOARGS },
    .{ .ml_name = null, .ml_meth = null, .ml_doc = null, .ml_flags = 0 },
};

const Py_tp_getset: c_int = 73;

const SubprocessSlots: []const python_c.PyType_Slot = &[_]python_c.PyType_Slot{
    .{ .slot = python_c.Py_tp_new, .pfunc = @ptrCast(@constCast(&subprocess_new)) },
    .{ .slot = python_c.Py_tp_dealloc, .pfunc = @ptrCast(@constCast(&subprocess_dealloc)) },
    .{ .slot = python_c.Py_tp_traverse, .pfunc = @ptrCast(@constCast(&subprocess_traverse)) },
    .{ .slot = python_c.Py_tp_clear, .pfunc = @ptrCast(@constCast(&subprocess_clear)) },
    .{ .slot = python_c.Py_tp_methods, .pfunc = @ptrCast(@constCast(SubprocessMethods.ptr)) },
    .{ .slot = Py_tp_getset, .pfunc = @ptrCast(@constCast(SubprocessGetSet.ptr)) },
    .{ .slot = python_c.Py_tp_doc, .pfunc = @constCast("Talyn SubprocessTransport.") },
    .{ .slot = 0, .pfunc = null },
};

var subprocess_spec = python_c.PyType_Spec{
    .name = "talyn.SubprocessTransport",
    .basicsize = @sizeOf(SubprocessTransportObject),
    .itemsize = 0,
    .flags = python_c.Py_TPFLAGS_DEFAULT | python_c.Py_TPFLAGS_BASETYPE | python_c.Py_TPFLAGS_HAVE_GC,
    .slots = @constCast(SubprocessSlots.ptr),
};

pub var SubprocessType: ?*python_c.PyTypeObject = null;

pub fn create_type() !void {
    const st = python_c.PyType_FromSpecWithBases(@constCast(&subprocess_spec), null) orelse return error.PythonError;
    if (python_c.PyType_Ready(@ptrCast(st)) < 0) {
        python_c.py_decref(st);
        return error.PythonError;
    }
    SubprocessType = @ptrCast(st);
}

fn cleanup_pidfd(ptr: ?*anyopaque) void {
    const transport: *SubprocessTransportObject = @ptrCast(@alignCast(ptr.?));
    // BUG-366: the watcher is being destroyed without executing (teardown
    // drain) — the pidfd must be closed here or it leaks until dealloc
    // (which only closes it as a BUG-366 safety net now, but this buffer
    // frees the descriptor as early as possible).
    close_pidfd(transport);
    python_c.py_decref(@ptrCast(transport));
}

fn dispatch_subprocess_connection_lost_once(transport: *SubprocessTransportObject, exception: ?PyObject) void {
    if (transport.connection_lost_notified) return;
    transport.connection_lost_notified = true;
    if (transport.protocol) |proto| {
        const cl = python_c.PyObject_GetAttrString(proto, "connection_lost\x00");
        if (cl) |v| {
            defer python_c.py_decref(v);
            const arg: PyObject = exception orelse python_c.get_py_none_without_incref();
            const r2 = python_c.PyObject_CallOneArg(v, arg);
            if (r2) |rv| {
                python_c.py_decref(rv);
            } else {
                if (python_c.PyErr_GetRaisedException()) |e| {
                    defer python_c.py_decref(e);
                    const ctx = python_c.PyDict_New();
                    if (ctx) |c| {
                        defer python_c.py_decref(c);
                        const msg = python_c.PyUnicode_FromString("Exception in subprocess connection_lost callback\x00");
                        if (msg) |m| {
                            _ = python_c.PyDict_SetItemString(c, "message\x00", m);
                            python_c.py_decref(m);
                        }
                        _ = python_c.PyDict_SetItemString(c, "exception\x00", e);
                        if (transport.loop) |loop_obj| {
                            const ret = python_c.PyObject_CallMethod(loop_obj, "call_exception_handler\x00", "O\x00", c);
                            if (ret) |r| python_c.py_decref(r) else python_c.PyErr_Clear();
                        }
                    }
                }
            }
        } else {
            python_c.PyErr_Clear();
        }
    }
}

fn dispatch_subprocess_exit_callbacks(transport: *SubprocessTransportObject, exception: ?PyObject) void {
    if (transport.protocol) |proto| {
        const pe = python_c.PyObject_GetAttrString(proto, "process_exited\x00");
        if (pe) |v| {
            defer python_c.py_decref(v);
            const r1 = python_c.PyObject_CallNoArgs(v);
            if (r1) |rv| {
                python_c.py_decref(rv);
            } else {
                if (python_c.PyErr_GetRaisedException()) |e| {
                    defer python_c.py_decref(e);
                    const ctx = python_c.PyDict_New();
                    if (ctx) |c| {
                        defer python_c.py_decref(c);
                        const msg = python_c.PyUnicode_FromString("Exception in subprocess process_exited callback\x00");
                        if (msg) |m| {
                            _ = python_c.PyDict_SetItemString(c, "message\x00", m);
                            python_c.py_decref(m);
                        }
                        _ = python_c.PyDict_SetItemString(c, "exception\x00", e);
                        if (transport.loop) |loop_obj| {
                            const ret = python_c.PyObject_CallMethod(loop_obj, "call_exception_handler\x00", "O\x00", c);
                            if (ret) |r| python_c.py_decref(r) else python_c.PyErr_Clear();
                        }
                    }
                }
            }
        } else {
            python_c.PyErr_Clear();
        }
    }
    dispatch_subprocess_connection_lost_once(transport, exception);
}

/// BUG-474: Interpret a waitid(P_PIDFD, ..., WEXITED|WNOHANG) siginfo_t.
/// Returns `null` when the kernel reports no state change (si_signo == 0 —
/// the child is still running and siginfo_t was left unwritten/zeroed).
pub fn classify_subprocess_siginfo(siginfo: *const std.os.linux.siginfo_t) ?i32 {
    if (@intFromEnum(siginfo.signo) == 0) {
        return null;
    }
    const CLD_EXITED = 1;
    const CLD_KILLED = 2;
    const CLD_DUMPED = 3;
    return switch (siginfo.code) {
        CLD_EXITED => siginfo.fields.common.second.sigchld.status,
        CLD_KILLED, CLD_DUMPED => -siginfo.fields.common.second.sigchld.status,
        else => 0,
    };
}

fn rearm_pidfd_watcher(transport: *SubprocessTransportObject) !void {
    if (transport.pidfd < 0) return error.InvalidFd;
    const py_loop = transport.loop orelse return error.LoopClosed;
    const loop_obj: *LoopObject = @ptrCast(py_loop);
    const loop_data = utils.get_data_ptr(Loop, loop_obj);
    if (!loop_data.initialized) return error.LoopClosed;

    python_c.py_incref(@ptrCast(transport));
    errdefer python_c.py_decref(@ptrCast(transport));

    transport.pidfd_task_id = try loop_data.io.queue(.{
        .WaitReadable = .{
            .fd = transport.pidfd,
            .callback = .{
                .func = &pidfd_exit_callback,
                .cleanup = &cleanup_pidfd,
                .data = .{
                    .user_data = transport,
                },
            },
        },
    });
}

fn reap_child_sync(pid: std.posix.pid_t, pidfd: std.posix.fd_t) ?i32 {
    var siginfo = std.mem.zeroes(std.os.linux.siginfo_t);
    while (true) {
        const r = if (pidfd >= 0)
            std.os.linux.waitid(.PIDFD, pidfd, &siginfo, std.os.linux.W.EXITED, null)
        else if (pid > 0)
            std.os.linux.waitid(.PID, pid, &siginfo, std.os.linux.W.EXITED, null)
        else
            return null;
        if (r == 0) return classify_subprocess_siginfo(&siginfo);
        const errno: u32 = @truncate(~r + 1);
        if (errno == @intFromEnum(std.os.linux.E.INTR)) continue;
        return null;
    }
}

fn poll_child_status(transport: *SubprocessTransportObject) ?i32 {
    var siginfo = std.mem.zeroes(std.os.linux.siginfo_t);
    if (transport.pidfd >= 0) {
        const r = std.os.linux.waitid(.PIDFD, transport.pidfd, &siginfo, std.os.linux.W.EXITED | std.os.linux.W.NOHANG, null);
        if (r == 0) return classify_subprocess_siginfo(&siginfo);
        return null;
    }
    if (transport.pid > 0) {
        const r = std.os.linux.waitid(.PID, transport.pid, &siginfo, std.os.linux.W.EXITED | std.os.linux.W.NOHANG, null);
        if (r == 0) return classify_subprocess_siginfo(&siginfo);
    }
    return null;
}

fn finish_failed_pidfd(transport: *SubprocessTransportObject, kill_child: bool) void {
    // BUG-503: Watcher failure/cancellation must not orphan a still-running
    // child or fabricate a returncode of -1. Prefer a real reaped status; if
    // none can be collected, settle the transport without a returncode so
    // Python waiters fail explicitly instead of receiving fake data.
    if (transport.returncode == null) {
        if (poll_child_status(transport)) |rc| {
            finish_pidfd_exit(transport, rc);
            return;
        }
        if (kill_child and transport.pid > 0) {
            _ = std.os.linux.kill(transport.pid, std.os.linux.SIG.KILL);
            if (reap_child_sync(transport.pid, transport.pidfd)) |rc| {
                finish_pidfd_exit(transport, rc);
                return;
            }
        }
    }
    transport.closed = true;
    transport.pid = -1;
    dispatch_subprocess_connection_lost_once(transport, null);
    close_pidfd(transport);
    const old_popen = transport.popen;
    transport.popen = null;
    python_c.py_xdecref(old_popen);
}

fn finish_cancelled_pidfd(transport: *SubprocessTransportObject) void {
    // BUG-503: Kill and reap a still-running child when its watcher is
    // cancelled, then deliver real exit status/connection_lost.
    finish_failed_pidfd(transport, true);
}

fn finish_pidfd_exit(transport: *SubprocessTransportObject, rc: i32) void {
    // BUG-474 / BUG-502: Check PyLong_FromLong allocation failure BEFORE
    // dispatching any Python callbacks so we never enter callbacks with
    // MemoryError pending. On OOM, still complete teardown/notification with
    // the captured exception and mark the transport closed so a later close()
    // cannot act on the already-reaped PID.
    const py_rc = python_c.PyLong_FromLong(rc) orelse {
        const py_exc = python_c.PyErr_GetRaisedException();
        defer python_c.py_xdecref(py_exc);
        std.log.warn("finish_pidfd_exit: failed to allocate returncode; completing teardown with exception", .{});
        transport.closed = true;
        transport.pid = -1;
        dispatch_subprocess_exit_callbacks(transport, py_exc);
        close_pidfd(transport);
        const old_popen = transport.popen;
        transport.popen = null;
        python_c.py_xdecref(old_popen);
        return;
    };
    const old_rc = transport.returncode;
    transport.returncode = py_rc;
    python_c.py_xdecref(old_rc);

    dispatch_subprocess_exit_callbacks(transport, null);
    close_pidfd(transport);
    const old_popen = transport.popen;
    transport.popen = null;
    python_c.py_xdecref(old_popen);
}

fn pidfd_exit_callback(data: *const CallbackManager.CallbackData) !void {
    const transport: *SubprocessTransportObject = @ptrCast(@alignCast(data.user_data.?));
    var success = false;
    defer if (success) python_c.py_decref(@ptrCast(transport));

    // BUG-336: this pidfd wait is complete — its BlockingTask slot is freed
    // and may be synchronously reused by Python below (process_exited can
    // schedule call_later timers and close the transport). Drop the stale ID
    // before any Python runs so close() cannot CancelIO the new occupant.
    transport.pidfd_task_id = 0;

    if (data.cancelled()) {
        // BUG-366 / BUG-503: close the pidfd before dropping the transport
        // reference and settle the protocol via connection_lost once.
        finish_cancelled_pidfd(transport);
        success = true;
        return;
    }

    // BUG-474: Inspect the io_uring CQE error before calling waitid().
    const io_uring_err = data.io_uring_err();
    if (io_uring_err != .SUCCESS) {
        if (io_uring_err == .CANCELED) {
            finish_cancelled_pidfd(transport);
            success = true;
            return;
        }
        if (io_uring_err == .INTR or io_uring_err == .AGAIN) {
            if (rearm_pidfd_watcher(transport)) |_| {
                success = true;
                return;
            } else |rearm_err| {
                std.log.warn("pidfd_exit_callback: re-arm after {s} failed: {s}", .{ @tagName(io_uring_err), @errorName(rearm_err) });
            }
        } else {
            std.log.warn("pidfd_exit_callback: poll failed with {s}", .{@tagName(io_uring_err)});
        }
        finish_failed_pidfd(transport, true);
        success = true;
        return;
    }

    if (transport.pidfd < 0) {
        finish_failed_pidfd(transport, true);
        success = true;
        return;
    }

    // BUG-474: Zero-initialize siginfo so WNOHANG no-state-change leaves
    // si_signo == 0 instead of uninitialized stack garbage (mirrors BUG-362).
    var siginfo = std.mem.zeroes(std.os.linux.siginfo_t);
    const res = res: {
        while (true) {
            const r = std.os.linux.waitid(.PIDFD, transport.pidfd, &siginfo, std.os.linux.W.EXITED | std.os.linux.W.NOHANG, null);
            if (r != 0) {
                const errno: u32 = @truncate(~r + 1);
                if (errno == @intFromEnum(std.os.linux.E.INTR)) continue;
            }
            break :res r;
        }
    };

    if (res != 0) {
        const errno: u32 = @truncate(~res + 1);
        const err: std.os.linux.E = std.enums.fromInt(std.os.linux.E, @as(@typeInfo(std.os.linux.E).@"enum".tag_type, @intCast(errno))) orelse .INVAL;
        if (err == .AGAIN) {
            if (rearm_pidfd_watcher(transport)) |_| {
                success = true;
                return;
            } else |rearm_err| {
                std.log.warn("pidfd_exit_callback: re-arm after EAGAIN failed: {s}", .{@errorName(rearm_err)});
            }
        } else if (err != .CHILD) {
            // BUG-232: For any waitid error other than ECHILD, do not fall
            // through to read siginfo.code. EINTR is already handled above.
            std.log.warn("pidfd_exit_callback: waitid failed with {s}", .{@tagName(err)});
        }
        finish_failed_pidfd(transport, err != .CHILD);
        success = true;
        return;
    }

    const rc = classify_subprocess_siginfo(&siginfo) orelse {
        // WNOHANG succeeded with no state change (si_signo == 0): child is
        // still running. Re-arm the pidfd watcher instead of dispatching a
        // fabricated exit status.
        if (rearm_pidfd_watcher(transport)) |_| {
            success = true;
            return;
        } else |rearm_err| {
            std.log.warn("pidfd_exit_callback: re-arm after WNOHANG no-state-change failed: {s}", .{@errorName(rearm_err)});
            finish_failed_pidfd(transport, true);
            success = true;
            return;
        }
    };

    finish_pidfd_exit(transport, rc);
    success = true;
}

pub fn start_exit_watcher(transport: *SubprocessTransportObject, loop: *LoopObject) !void {
    const loop_data = utils.get_data_ptr(Loop, loop);

    const rc = std.os.linux.syscall2(.pidfd_open, @as(usize, @intCast(transport.pid)), 0);
    // BUG-326: raw-syscall errno decoding (see child_watcher.zig); the
    // libc-style std.posix.errno mis-decoded failures as SUCCESS and left a
    // truncated -errno value to be used as the pidfd.
    if (utils.getSyscallErrno(rc) != .SUCCESS) return error.SystemResources;
    const pidfd: std.posix.fd_t = @intCast(rc);
    _ = std.os.linux.fcntl(pidfd, std.posix.F.SETFD, @intCast(std.posix.FD_CLOEXEC));
    transport.pidfd = pidfd;
    errdefer {
        // BUG-285: don't leave a CLOSED descriptor number in the field -
        // subprocess_close() would later close whatever reused it.
        transport.pidfd = -1;
        _ = std.os.linux.close(pidfd);
    }

    python_c.py_incref(@ptrCast(transport));
    // BUG-285: if io.queue fails below, no exit callback will ever run to
    // release this reference - drop it here instead of leaking the whole
    // transport object.
    errdefer python_c.py_decref(@ptrCast(transport));

    transport.pidfd_task_id = try loop_data.io.queue(.{
        .WaitReadable = .{
            .fd = pidfd,
            .callback = .{
                .func = &pidfd_exit_callback,
                .cleanup = &cleanup_pidfd,
                .data = .{
                    .user_data = transport,
                },
            },
        },
    });
}

pub fn new_with_pid(protocol: PyObject, loop: *LoopObject, pid: std.posix.pid_t) !*SubprocessTransportObject {
    const self: *SubprocessTransportObject = @ptrCast(SubprocessType.?.tp_alloc.?(SubprocessType.?, 0) orelse return error.PythonError);
    self.loop = python_c.py_newref(@as(*python_c.PyObject, @ptrCast(loop)));
    self.protocol = python_c.py_newref(protocol);
    self.popen = null;
    self.pid = pid;
    self.returncode = null;
    self.pidfd_task_id = 0;
    self.pidfd = -1;
    self.closed = false;
    self.connection_lost_notified = false;

    return self;
}

test "BUG-503 reap_child_sync reaps a killed child and returns real signal status" {
    const fork_rc = std.os.linux.fork();
    if (utils.getSyscallErrno(fork_rc) != .SUCCESS) return error.SkipZigTest;
    if (fork_rc == 0) {
        var ts = std.os.linux.timespec{ .sec = 30, .nsec = 0 };
        _ = std.os.linux.nanosleep(&ts, null);
        std.os.linux.exit(0);
    }
    const child_pid: std.posix.pid_t = @intCast(fork_rc);
    defer {
        _ = std.os.linux.kill(child_pid, std.os.linux.SIG.KILL);
        var reap_siginfo = std.mem.zeroes(std.os.linux.siginfo_t);
        _ = std.os.linux.waitid(.PID, child_pid, &reap_siginfo, std.os.linux.W.EXITED, null);
    }

    _ = std.os.linux.kill(child_pid, std.os.linux.SIG.KILL);
    const rc = reap_child_sync(child_pid, -1);
    try std.testing.expectEqual(@as(?i32, -9), rc);
}

test "BUG-474 classify_subprocess_siginfo handles WNOHANG no-state-change and exit codes" {
    const empty = std.mem.zeroes(std.os.linux.siginfo_t);
    try std.testing.expectEqual(@as(?i32, null), classify_subprocess_siginfo(&empty));

    var exited = std.mem.zeroes(std.os.linux.siginfo_t);
    exited.signo = std.os.linux.SIG.CHLD;
    exited.code = 1; // CLD_EXITED
    exited.fields.common.second.sigchld.status = 42;
    try std.testing.expectEqual(@as(?i32, 42), classify_subprocess_siginfo(&exited));

    var killed = std.mem.zeroes(std.os.linux.siginfo_t);
    killed.signo = std.os.linux.SIG.CHLD;
    killed.code = 2; // CLD_KILLED
    killed.fields.common.second.sigchld.status = 9;
    try std.testing.expectEqual(@as(?i32, -9), classify_subprocess_siginfo(&killed));

    var dumped = std.mem.zeroes(std.os.linux.siginfo_t);
    dumped.signo = std.os.linux.SIG.CHLD;
    dumped.code = 3; // CLD_DUMPED
    dumped.fields.common.second.sigchld.status = 11;
    try std.testing.expectEqual(@as(?i32, -11), classify_subprocess_siginfo(&dumped));
}
