const python_c = @import("python_c");
const PyObject = *python_c.PyObject;

const utils = @import("utils");
const result = @import("result.zig");

const Future = @import("../main.zig");
const Loop = @import("../../loop/main.zig");

const LoopObject = Loop.Python.LoopObject;
const PythonFutureObject = Future.Python.FutureObject;

pub inline fn future_set_initial_values(self: *PythonFutureObject) void {
    python_c.initialize_object_fields(self, &.{ "ob_base", "log_destroy_pending", "cancel_msg_py_object" });

    self.cancel_msg_py_object = python_c.get_py_none();

    const future_data = utils.get_data_ptr(Future, self);
    future_data.released = true;

    self.log_destroy_pending = 1;
}

pub inline fn future_init_configuration(self: *PythonFutureObject, talyn_loop: *LoopObject) !void {
    const loop_data = utils.get_data_ptr(Loop, talyn_loop);
    const future_data = utils.get_data_ptr(Future, self);
    try future_data.init(loop_data);
    self.py_loop = @ptrCast(python_c.py_newref(talyn_loop));
}

pub inline fn fast_new_future(talyn_loop: *LoopObject) !*PythonFutureObject {
    const instance: *PythonFutureObject = @ptrCast(Future.Python.FutureType.tp_alloc.?(&Future.Python.FutureType, 0) orelse return error.PythonError);
    errdefer future_dealloc(instance);

    future_set_initial_values(instance);
    try future_init_configuration(instance, talyn_loop);
    return instance;
}

inline fn z_future_new(@"type": *python_c.PyTypeObject, _: ?PyObject, _: ?PyObject) !*PythonFutureObject {
    const instance: *PythonFutureObject = @ptrCast(@"type".tp_alloc.?(@"type", 0) orelse return error.PythonError);
    future_set_initial_values(instance);
    return instance;
}

pub fn future_new(@"type": ?*python_c.PyTypeObject, args: ?PyObject, kwargs: ?PyObject) callconv(.c) ?PyObject {
    const self = utils.execute_zig_function(z_future_new, .{ @"type".?, args, kwargs });
    return @ptrCast(self);
}

pub fn future_clear(self: ?*PythonFutureObject) callconv(.c) c_int {
    const py_future = self.?;
    const future_data = utils.get_data_ptr(Future, py_future);
    if (!future_data.released) {
        const _result = future_data.result;
        // BUG-369: detach BEFORE decref — the decref can synchronously
        // run the result object's finalizer, which may re-enter this
        // Future (result()/clear paths) while `result` still pointed
        // at the dying object (use-after-free through get_result's
        // unwrap).
        future_data.result = null;
        if (_result) |res| {
            python_c.py_decref(@ptrCast(@alignCast(res)));
        }
        future_data.release();
    }

    python_c.deinitialize_object_fields(py_future, &.{});

    return 0;
}

pub fn future_traverse(self: ?*PythonFutureObject, visit: python_c.visitproc, arg: ?*anyopaque) callconv(.c) c_int {
    const instance = self.?;
    const future_data = utils.get_data_ptr(Future, instance);

    if (future_data.result) |res| {
        const vret = visit.?(@ptrCast(@alignCast(res)), arg);
        if (vret != 0) {
            return vret;
        }
    }

    if (!future_data.released) {
        const vret_q = Future.Callback.traverse_callbacks_queue(&future_data.callbacks_queue, visit, arg);
        if (vret_q != 0) return vret_q;

        // Visit exceptions_queue (used for ExceptionGroup in happy-eyeballs)
        for (future_data.exceptions_queue.items()) |exc| {
            if (exc) |e| {
                const vret = visit.?(@ptrCast(e), arg);
                if (vret != 0) return vret;
            }
        }
    }

    return python_c.py_visit(instance, visit, arg);
}

pub fn future_dealloc(self: ?*PythonFutureObject) callconv(.c) void {
    const instance = self.?;

    python_c.PyObject_GC_UnTrack(instance);
    _ = future_clear(instance);

    const @"type": *python_c.PyTypeObject = @ptrCast(python_c.Py_TYPE(@ptrCast(instance)) orelse unreachable);
    @"type".tp_free.?(@ptrCast(instance));
}

inline fn z_future_init(self: *PythonFutureObject, args: ?PyObject, kwargs: ?PyObject) !c_int {
    var kwlist: [2][*c]u8 = undefined;
    kwlist[0] = @constCast("loop\x00");
    kwlist[1] = null;

    var py_loop: ?PyObject = null;

    if (python_c.PyArg_ParseTupleAndKeywords(args, kwargs, "O\x00", @ptrCast(&kwlist), &py_loop) == 0) {
        return error.PythonError;
    }

    const talyn_loop: *LoopObject = @ptrCast(py_loop.?);
    if (!python_c.type_check(@ptrCast(talyn_loop), Loop.Python.LoopType)) {
        python_c.raise_python_type_error("Invalid asyncio event loop. Only Talyn's event loops are allowed\x00");
        return error.PythonError;
    }

    if (self.py_loop) |_| {
        _ = future_clear(self);
        self.py_loop = null;
    }

    try future_init_configuration(self, talyn_loop);
    return 0;
}

pub fn future_init(self: ?*PythonFutureObject, args: ?PyObject, kwargs: ?PyObject) callconv(.c) c_int {
    return utils.execute_zig_function(z_future_init, .{ self.?, args, kwargs });
}

pub fn future_get_loop(self: ?*PythonFutureObject) callconv(.c) ?PyObject {
    // BUG-440: a `tp_new`-only Future (no __init__) has py_loop == null.
    // py_newref(NULL) is documented NULL-safe in CPython, so the method
    // returned NULL without an exception set -> Python raised SystemError.
    // Raise a proper error instead: a bare Future carries no loop until
    // init binds one.
    if (self.?.py_loop) |py_loop| {
        return python_c.py_newref(py_loop);
    }
    python_c.raise_python_runtime_error("Future object is not initialized\x00");
    return null;
}

pub fn future_iter(self: ?*PythonFutureObject) callconv(.c) ?PyObject {
    return @ptrCast(python_c.py_newref(self.?));
}

pub fn future_iternext(self: ?*PythonFutureObject) callconv(.c) ?PyObject {
    const instance = self.?;

    const future_data = utils.get_data_ptr(Future, instance);

    if (future_data.status != .pending) {
        const res = result.get_result(instance);
        if (res) |py_res| {
            const exc = python_c.PyObject_CallOneArg(python_c.PyExc_StopIteration, py_res) orelse return null;
            python_c.PyErr_SetRaisedException(exc);
            return null;
        }
        return null;
    }

    instance.blocking = 1;
    python_c.py_incref(@ptrCast(instance));
    return @ptrCast(instance);
}
