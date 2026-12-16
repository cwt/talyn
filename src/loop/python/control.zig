const std = @import("std");
const python_c = @import("python_c");
const PyObject = *python_c.PyObject;

const utils = @import("utils");
const CallbackManager = @import("callback_manager");

const Loop = @import("../main.zig");
const LoopObject = Loop.Python.LoopObject;

const Hooks = @import("hooks.zig");

inline fn z_loop_run_forever(self: *LoopObject) !PyObject {
    if (Loop.Python.check_forked(self)) return error.PythonError;
    const loop_data = utils.get_data_ptr(Loop, self);

    try Hooks.setup_asyncgen_hooks(self);

    const set_running_loop = utils.PythonImports.get("set_running_loop");
    if (python_c.PyObject_CallOneArg(set_running_loop, @ptrCast(self))) |v| {
        python_c.py_decref(v);
    } else {
        const exc = python_c.PyErr_GetRaisedException();
        Hooks.cleanup_asyncgen_hooks(self);
        python_c.PyErr_SetRaisedException(exc);
        return error.PythonError;
    }

    var py_exception: ?PyObject = null;
    Loop.Runner.start(loop_data, self) catch |err| {
        utils.handle_zig_function_error(err, {});
        py_exception = python_c.PyErr_GetRaisedException() orelse return error.PythonError;
    };

    if (python_c.PyObject_CallOneArg(set_running_loop, python_c.get_py_none_without_incref())) |v| {
        python_c.py_decref(v);
    } else {
        const py_exc = python_c.PyErr_GetRaisedException() orelse return error.PythonError;
        if (py_exception) |v| {
            python_c.PyException_SetCause(py_exc, v);
        }

        py_exception = py_exc;
    }

    Hooks.cleanup_asyncgen_hooks(self);
    if (py_exception) |v| {
        python_c.PyErr_SetRaisedException(v);
        return error.PythonError;
    }

    return python_c.get_py_none();
}

pub fn loop_run_forever(self: ?*LoopObject, _: ?PyObject) callconv(.c) ?PyObject {
    return utils.execute_zig_function(z_loop_run_forever, .{self.?});
}

pub fn loop_stop(self: ?*LoopObject, _: ?PyObject) callconv(.c) ?PyObject {
    if (Loop.Python.check_forked(self.?)) return null;
    const loop_data = utils.get_data_ptr(Loop, self.?);

    const mutex = &loop_data.mutex;
    mutex.lock();
    defer mutex.unlock();

    loop_data.stopping = true;
    return python_c.get_py_none();
}

pub fn loop_is_running(self: ?*LoopObject, _: ?PyObject) callconv(.c) ?PyObject {
    if (Loop.Python.check_forked(self.?)) return null;
    const loop_data = utils.get_data_ptr(Loop, self.?);
    const mutex = &loop_data.mutex;
    mutex.lock();
    defer mutex.unlock();

    return python_c.PyBool_FromLong(@intCast(@intFromBool(loop_data.running)));
}

pub fn loop_is_closed(self: ?*LoopObject, _: ?PyObject) callconv(.c) ?PyObject {
    if (Loop.Python.check_forked(self.?)) return null;
    const loop_data = utils.get_data_ptr(Loop, self.?);

    const mutex = &loop_data.mutex;
    mutex.lock();
    defer mutex.unlock();

    return python_c.PyBool_FromLong(@intCast(@intFromBool(!loop_data.initialized)));
}

pub fn loop_get_debug(self: ?*LoopObject, _: ?PyObject) callconv(.c) ?PyObject {
    return python_c.PyBool_FromLong(@intCast(@intFromBool(self.?.debug)));
}

pub fn loop_set_debug(self: ?*LoopObject, enabled: ?PyObject) callconv(.c) ?PyObject {
    const o = enabled orelse {
        python_c.raise_python_type_error("enabled argument required\x00");
        return null;
    };
    const rc = python_c.PyObject_IsTrue(o);
    if (rc < 0) return null;
    self.?.debug = (rc == 1);
    return python_c.get_py_none();
}

pub fn loop_get_task_factory(self: ?*LoopObject, _: ?PyObject) callconv(.c) ?PyObject {
    if (self.?.task_factory) |tf| return python_c.py_newref(tf);
    return python_c.get_py_none();
}

pub fn loop_set_task_factory(self: ?*LoopObject, factory: ?PyObject) callconv(.c) ?PyObject {
    if (factory) |f| {
        if (!python_c.is_none(f) and python_c.PyCallable_Check(f) == 0) {
            python_c.raise_python_type_error("task factory must be a callable or None\x00");
            return null;
        }
    }
    python_c.py_xdecref(self.?.task_factory);
    if (factory) |f| {
        if (python_c.is_none(f)) {
            self.?.task_factory = null;
        } else {
            self.?.task_factory = python_c.py_newref(f);
        }
    } else {
        self.?.task_factory = null;
    }
    return python_c.get_py_none();
}

const HookHandle = extern struct {
    ob_base: python_c.PyObject,
    loop: ?PyObject,
    loop_data: *Loop,
    hook_type: c_int,
    node: Loop.HooksList.Node,
    callback: ?PyObject,
    cancelled: bool,
    python_payload: CallbackManager.PythonPayload,
};

fn traverse_hook_handle(ptr: ?*anyopaque, visit_ptr: ?*anyopaque, arg: ?*anyopaque) c_int {
    const handle: *HookHandle = @ptrCast(@alignCast(ptr.?));
    const visit: python_c.visitproc = @ptrCast(@alignCast(visit_ptr.?));
    return visit.?(@ptrCast(handle), arg);
}

fn hook_handle_clear(self: ?*HookHandle) callconv(.c) c_int {
    const instance = self.?;
    python_c.py_decref_and_set_null(&instance.loop);
    python_c.py_decref_and_set_null(&instance.callback);
    instance.python_payload.callback_ptr = null;
    return 0;
}

fn hook_handle_dealloc(self: ?*HookHandle) callconv(.c) void {
    const instance = self.?;
    python_c.PyObject_GC_UnTrack(instance);
    _ = hook_handle_clear(instance);
    const @"type" = python_c.get_type(@ptrCast(instance)) orelse return;
    @"type".tp_free.?(@ptrCast(instance));
}

fn hook_handle_traverse(self: ?*HookHandle, visit: python_c.visitproc, arg: ?*anyopaque) callconv(.c) c_int {
    const instance = self.?;
    if (instance.loop) |l| {
        const vret = visit.?(l, arg);
        if (vret != 0) return vret;
    }
    if (instance.callback) |cb| {
        const vret = visit.?(cb, arg);
        if (vret != 0) return vret;
    }
    return 0;
}

fn hook_handle_cancel(self: ?*HookHandle, _: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    if (instance.cancelled or instance.loop == null or !instance.loop_data.initialized) {
        instance.cancelled = true;
        return python_c.get_py_none();
    }
    instance.cancelled = true;
    const hook_type = std.enums.fromInt(Loop.HookType, @as(@typeInfo(Loop.HookType).@"enum".tag_type, @intCast(instance.hook_type))) orelse {
        python_c.py_decref(@ptrCast(instance));
        return python_c.get_py_none();
    };
    instance.loop_data.remove_hook(hook_type, instance.node);
    python_c.py_decref(@ptrCast(instance));
    return python_c.get_py_none();
}

const HookHandleMethods = [_]python_c.PyMethodDef{
    .{ .ml_name = "cancel\x00", .ml_meth = @ptrCast(&hook_handle_cancel), .ml_flags = python_c.METH_NOARGS, .ml_doc = "Cancel the hook\x00" },
    .{ .ml_name = null, .ml_meth = null, .ml_flags = 0, .ml_doc = null },
};

var HookHandleType = python_c.PyTypeObject{
    .tp_name = "talyn._HookHandle\x00",
    .tp_basicsize = @sizeOf(HookHandle),
    .tp_flags = python_c.Py_TPFLAGS_DEFAULT | python_c.Py_TPFLAGS_HAVE_GC,
    .tp_dealloc = @ptrCast(&hook_handle_dealloc),
    .tp_traverse = @ptrCast(&hook_handle_traverse),
    .tp_clear = @ptrCast(&hook_handle_clear),
    .tp_methods = @constCast(&HookHandleMethods),
};

fn cleanup_hook_handle(ptr: ?*anyopaque) void {
    const handle: *HookHandle = @ptrCast(@alignCast(ptr.?));
    handle.cancelled = true;
    python_c.py_decref(@ptrCast(handle));
}

fn hook_callback(data: *const CallbackManager.CallbackData) !void {
    if (data.cancelled()) {
        return;
    }
    const handle: *HookHandle = @ptrCast(@alignCast(data.user_data.?));
    if (handle.cancelled) {
        return;
    }
    if (handle.callback) |cb| {
        const ret = python_c.PyObject_CallNoArgs(cb) orelse return error.PythonError;
        python_c.py_decref(ret);
    }
}

pub fn loop_add_hook(self: ?*LoopObject, args: ?[*]const ?PyObject, nargs: python_c.Py_ssize_t) callconv(.c) ?PyObject {
    return utils.execute_zig_function(z_loop_add_hook, .{ self.?, args.?[0..@as(usize, @intCast(nargs))] });
}

fn z_loop_add_hook(self: *LoopObject, args: []const ?PyObject) !PyObject {
    if (Loop.Python.check_forked(self)) return error.PythonError;
    if (Loop.Python.check_thread(self)) return error.PythonError;
    if (args.len < 2) {
        python_c.raise_python_type_error("add_hook requires hook_type and callback arguments\x00");
        return error.PythonError;
    }
    const hook_type_val = python_c.PyLong_AsLong(args[0].?);
    if (python_c.PyErr_Occurred() != null) return error.PythonError;
    // BUG-361: unchecked narrowing panicked on out-of-range hook types.
    const hook_type_int: c_int = try utils.checkedNarrow(c_int, hook_type_val, "invalid hook type\x00");
    const py_callback = args[1].?;
    if (python_c.PyCallable_Check(py_callback) == 0) {
        python_c.raise_python_type_error("callback must be callable\x00");
        return error.PythonError;
    }

    const hook_type: Loop.HookType = switch (hook_type_int) {
        0 => .prepare,
        1 => .check,
        2 => .idle,
        else => {
            python_c.raise_python_value_error("invalid hook type\x00");
            return error.PythonError;
        },
    };

    if (python_c.PyType_Ready(&HookHandleType) < 0) return error.PythonError;
    const handle: *HookHandle = @ptrCast(HookHandleType.tp_alloc.?(&HookHandleType, 0) orelse return error.PythonError);
    handle.loop = python_c.py_newref(@as(PyObject, @ptrCast(self)));
    handle.loop_data = utils.get_data_ptr(Loop, self);
    handle.hook_type = hook_type_int;
    handle.callback = python_c.py_newref(py_callback);
    handle.cancelled = false;
    handle.python_payload = .{
        .module_ptr = null,
        .callback_ptr = null,
        .traverse = &traverse_hook_handle,
    };
    errdefer python_c.py_decref(@ptrCast(handle));

    python_c.py_incref(@ptrCast(handle));
    errdefer python_c.py_decref(@ptrCast(handle));

    handle.node = try handle.loop_data.add_hook(hook_type, .{
        .func = &hook_callback,
        .cleanup = &cleanup_hook_handle,
        .data = CallbackManager.CallbackData.init_python(handle, &handle.python_payload),
    });

    return @ptrCast(handle);
}

const PathWatcherHandle = extern struct {
    ob_base: python_c.PyObject,
    loop: ?PyObject,
    loop_data: *Loop,
    wd: i32,
    callback: ?PyObject,
};

fn path_watcher_handle_clear(self: ?*PathWatcherHandle) callconv(.c) c_int {
    const instance = self.?;
    python_c.py_decref_and_set_null(&instance.loop);
    python_c.py_decref_and_set_null(&instance.callback);
    return 0;
}

fn path_watcher_handle_dealloc(self: ?*PathWatcherHandle) callconv(.c) void {
    const instance = self.?;
    python_c.PyObject_GC_UnTrack(instance);
    _ = path_watcher_handle_clear(instance);
    const @"type" = python_c.get_type(@ptrCast(instance)) orelse return;
    @"type".tp_free.?(@ptrCast(instance));
}

fn path_watcher_handle_traverse(self: ?*PathWatcherHandle, visit: python_c.visitproc, arg: ?*anyopaque) callconv(.c) c_int {
    const instance = self.?;
    return python_c.py_visit(instance, visit, arg);
}

fn path_watcher_handle_cancel(self: ?*PathWatcherHandle, _: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    if (instance.loop != null and instance.loop_data.initialized) {
        if (instance.callback) |cb| {
            instance.loop_data.fs_watcher.remove_watch(instance.wd, cb);
        }
    }
    python_c.py_decref_and_set_null(&instance.callback);
    return python_c.get_py_none();
}

const PathWatcherHandleMethods = [_]python_c.PyMethodDef{ .{ .ml_name = "cancel\x00", .ml_meth = @ptrCast(&path_watcher_handle_cancel), .ml_flags = python_c.METH_NOARGS, .ml_doc = "Cancel the path watcher\x00" }, .{ .ml_name = null, .ml_meth = null, .ml_flags = 0, .ml_doc = null } };

var PathWatcherHandleType = python_c.PyTypeObject{
    .tp_name = "talyn._PathWatcherHandle\x00",
    .tp_basicsize = @sizeOf(PathWatcherHandle),
    .tp_flags = python_c.Py_TPFLAGS_DEFAULT | python_c.Py_TPFLAGS_HAVE_GC,
    .tp_dealloc = @ptrCast(&path_watcher_handle_dealloc),
    .tp_traverse = @ptrCast(&path_watcher_handle_traverse),
    .tp_clear = @ptrCast(&path_watcher_handle_clear),
    .tp_methods = @constCast(&PathWatcherHandleMethods),
};

pub fn loop_add_path_watcher(self: ?*LoopObject, args: ?[*]const ?PyObject, nargs: python_c.Py_ssize_t) callconv(.c) ?PyObject {
    return utils.execute_zig_function(z_loop_add_path_watcher, .{ self.?, args.?[0..@as(usize, @intCast(nargs))] });
}

fn z_loop_add_path_watcher(self: *LoopObject, args: []const ?PyObject) !PyObject {
    if (Loop.Python.check_forked(self)) return error.PythonError;
    if (Loop.Python.check_thread(self)) return error.PythonError;
    if (args.len < 3) {
        python_c.raise_python_type_error("add_path_watcher requires path, mask, and callback arguments\x00");
        return error.PythonError;
    }
    const py_path = args[0].?;
    const py_mask = args[1].?;
    const py_callback = args[2].?;
    if (python_c.PyCallable_Check(py_callback) == 0) {
        python_c.raise_python_type_error("callback must be callable\x00");
        return error.PythonError;
    }

    const mask_val = python_c.PyLong_AsUnsignedLong(py_mask);
    if (python_c.PyErr_Occurred() != null) return error.PythonError;
    // BUG-361: unchecked narrowing panicked on out-of-range masks.
    const mask: u32 = try utils.checkedNarrow(u32, mask_val, "invalid watcher mask\x00");

    var path_buf: [4096]u8 = undefined;
    var path_len: python_c.Py_ssize_t = 0;
    const path_str = python_c.PyUnicode_AsUTF8AndSize(py_path, &path_len) orelse return error.PythonError;

    const path_z = try std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path_str[0..@intCast(path_len)]}, 0);

    const loop_data = utils.get_data_ptr(Loop, self);
    const wd = try loop_data.fs_watcher.add_watch(path_z, mask, py_callback);
    errdefer loop_data.fs_watcher.remove_watch(wd, py_callback);

    if (python_c.PyType_Ready(&PathWatcherHandleType) < 0) return error.PythonError;
    const handle: *PathWatcherHandle = @ptrCast(PathWatcherHandleType.tp_alloc.?(&PathWatcherHandleType, 0) orelse return error.PythonError);
    handle.loop = python_c.py_newref(@as(PyObject, @ptrCast(self)));
    handle.loop_data = loop_data;
    handle.wd = wd;
    handle.callback = python_c.py_newref(py_callback);

    return @ptrCast(handle);
}

pub fn loop_add_child_handler(self: ?*LoopObject, args: ?[*]const ?PyObject, nargs: python_c.Py_ssize_t, knames: ?PyObject) callconv(.c) ?PyObject {
    return utils.execute_zig_function(z_loop_add_child_handler, .{ self.?, args.?[0..@as(usize, @intCast(nargs))], knames });
}

fn z_loop_add_child_handler(self: *LoopObject, args: []const ?PyObject, knames: ?PyObject) !PyObject {
    if (Loop.Python.check_forked(self)) return error.PythonError;
    if (Loop.Python.check_thread(self)) return error.PythonError;
    var merged: [2]?PyObject = undefined;
    try python_c.merge_vector_call_args(args, knames, &.{ "pid", "callback" }, &merged);
    if (merged[0] == null or merged[1] == null) {
        python_c.raise_python_value_error("pid and callback are required\x00");
        return error.PythonError;
    }
    const pid_val = python_c.PyLong_AsLong(merged[0].?);
    if (python_c.PyErr_Occurred() != null) return error.PythonError;
    // BUG-361: unchecked narrowing panicked on out-of-range pids.
    const pid: i32 = try utils.checkedNarrow(i32, pid_val, "invalid pid\x00");
    const py_callback = merged[1].?;

    const loop_data = utils.get_data_ptr(Loop, self);
    try loop_data.child_watcher.add_child_handler(pid, py_callback);

    return python_c.get_py_none();
}

pub fn loop_remove_child_handler(self: ?*LoopObject, args: ?[*]const ?PyObject, nargs: python_c.Py_ssize_t, knames: ?PyObject) callconv(.c) ?PyObject {
    return utils.execute_zig_function(z_loop_remove_child_handler, .{ self.?, args.?[0..@as(usize, @intCast(nargs))], knames });
}

fn z_loop_remove_child_handler(self: *LoopObject, args: []const ?PyObject, knames: ?PyObject) !PyObject {
    if (Loop.Python.check_forked(self)) return error.PythonError;
    if (Loop.Python.check_thread(self)) return error.PythonError;
    var merged: [1]?PyObject = undefined;
    try python_c.merge_vector_call_args(args, knames, &.{"pid"}, &merged);
    if (merged[0] == null) {
        python_c.raise_python_value_error("pid is required\x00");
        return error.PythonError;
    }
    const pid_val = python_c.PyLong_AsLong(merged[0].?);
    if (python_c.PyErr_Occurred() != null) return error.PythonError;
    // BUG-361: unchecked narrowing panicked on out-of-range pids.
    const pid: i32 = try utils.checkedNarrow(i32, pid_val, "invalid pid\x00");

    const loop_data = utils.get_data_ptr(Loop, self);
    const removed = loop_data.child_watcher.remove_child_handler(pid);

    return python_c.PyBool_FromLong(@intCast(@intFromBool(removed)));
}

pub fn loop_test_lru(self: ?*LoopObject, _: ?PyObject) callconv(.c) ?PyObject {
    const loop_obj = self.?;
    const loop_data = utils.get_data_ptr(Loop, loop_obj);

    var cache = utils.LRUCache(u32, u32).init(loop_data.allocator, 2);
    defer cache.deinit();

    cache.put(1, 100) catch return null;
    cache.put(2, 200) catch return null;
    if (cache.get(1) != 100) return null;
    cache.put(3, 300) catch return null;
    if (cache.get(2) != null) return null;
    if (cache.get(3) != 300) return null;

    return python_c.get_py_none();
}

pub fn loop_close(self: ?*LoopObject, _: ?PyObject) callconv(.c) ?PyObject {
    if (Loop.Python.check_forked(self.?)) return null;
    const instance = self.?;

    const loop_data = utils.get_data_ptr(Loop, instance);

    {
        const mutex = &loop_data.mutex;
        mutex.lock();
        defer mutex.unlock();

        // BUG-348: `Loop.__new__` without `__init__` (or a second
        // `close()`) leaves `loop_data` uninitialized or already released
        // — locking its mutex and running `release()` on it is undefined.
        // Mirror the `initialized` guard in `loop_clear`.
        if (!loop_data.initialized) {
            return python_c.get_py_none();
        }

        if (loop_data.running) {
            python_c.raise_python_runtime_error("Loop is running\x00");
            return null;
        }

        // BUG-348: claim the teardown atomically. Every mutator of the
        // shared state (`call_soon_threadsafe`, `loop_traverse`,
        // `add_hook`) validates `loop_data.initialized` while holding
        // this same mutex, so clearing it here — under the lock — closes
        // the race window that previously let a concurrent dispatch
        // append to `ready_tasks_queues` while `release()` was draining
        // and freeing it.
        //
        // The mutex is deliberately NOT held across the teardown body:
        // draining the ready queues can decref stream transports whose
        // dealloc re-locks it (`io.release_buffer` /
        // `unregister_fixed_file`), deadlocking the non-recursive
        // spinlock. Release the claim first, then tear down unlocked.
        loop_data.initialized = false;
    }

    loop_data.release_claimed();
    return python_c.get_py_none();
}
