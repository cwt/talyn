const python_c = @import("python_c");
const PyObject = *python_c.PyObject;

/// Enter/leave a task in BOTH current-task registries: the default one
/// (`asyncio._enter_task`/`_leave_task` — C-accelerated when available) and
/// the pure-Python `_current_tasks` dict (`_py_enter_task`/`_py_leave_task`).
/// asyncio.current_task() reads one or the other depending on whether the
/// stdlib switched to the pure-Python fallbacks (e.g. the free-threading
/// tests), so talyn must keep both consistent — see BUG-268.
///
/// Registry shapes: 3.14/3.15 keep the C and pure dicts SEPARATE (both
/// need maintenance); 3.13 shares ONE dict between them — the C call
/// already updates it, and BUG-450's identity check skips the pure sync
/// there (running it raised "Cannot enter into task X while another task
/// X is being executed" on every task step).
fn enter_or_leave_task(loop: PyObject, task: PyObject, comptime entering: bool) ?PyObject {
    const args = [2]PyObject{ loop, task };
    const func = if (entering) utils.PythonImports.get("enter_task_func") else utils.PythonImports.get("leave_task_func");
    const py_func = if (entering) utils.PythonImports.get("py_enter_task_func") else utils.PythonImports.get("py_leave_task_func");

    const ret = python_c.PyObject_Vectorcall(func, &args, 2, null) orelse return null;
    python_c.py_decref(ret);

    pure_sync: {
        if (py_func == func) break :pure_sync;

        // P23 stage 3b: the pure impl's `_py_enter_task`/`_py_leave_task` are
        // one-line dict operations against `asyncio.tasks._current_tasks` —
        // calling them costs two full Python frames per task-step and was the
        // dominant interpreter-side churn of the v0.9.x regression era. With
        // the pure dict captured at init, both operations run natively with
        // identical semantics; the fast path replaces the plain dict
        // write/delete, and any contract mismatch (another task already
        // current on enter, a stale or foreign task on leave) falls back to
        // the real pure function so its RuntimeError propagates exactly as
        // the stdlib would raise it.
        // captured at import: the pure `asyncio.tasks._current_tasks` dict.
        const pure_dict = utils.PythonImports.get("py_current_tasks_dict");
        // PyDict_GetItemWithError borrows its result; absent keys return a
        // raw NULL without an exception (identity-hashed talyn Loop key).
        const existing_raw = python_c.PyDict_GetItemWithError(pure_dict, loop);
        if (python_c.PyErr_Occurred() != null) return null;
        const existing: ?PyObject = if (existing_raw == null) null else existing_raw.?;

        // BUG-450: on Python 3.13 the C accelerator and the pure
        // `_py_enter_task`/`_py_leave_task` share ONE `_current_tasks` dict,
        // so the C call above already made the change visible here — the
        // "already in sync" state is not a registry mismatch and the pure
        // call would raise "Cannot enter into task X while another task X
        // is being executed" on every task step (3.14/3.15 keep separate
        // dicts, where these states are handled by the fast path below).
        // Shape-independent check: skip when this dict already reflects the
        // operation the C call just performed.
        const already_synced = if (entering)
            (existing != null and existing.? == task) // the C enter already recorded us
        else
            (existing == null); // the C leave already removed the entry
        if (already_synced) return python_c.get_py_none();

        const fast_path = if (entering)
            existing == null // no other task is current: plain SetItem
        else
            (existing != null and existing.? == task); // exactly ours: DelItem

        if (fast_path) {
            if (entering) {
                if (python_c.PyDict_SetItem(pure_dict, loop, task) < 0) break :pure_sync;
            } else {
                if (python_c.PyDict_DelItem(pure_dict, loop) < 0) break :pure_sync;
            }
            return python_c.get_py_none();
        }
        // mismatch -> stdlib raises; fall through to the pure function call
        // so its RuntimeError (message included) propagates unchanged.
    }
    // v0.11.2 review finding: this fallback must be GUARDED — when the
    // accelerator is ABSENT (the BUG-398 pure-only configuration), the two
    // bindings are the SAME object: the default call above IS the pure
    // register/leave, and an UNguarded second call would double-enter and
    // double-leave (the second leave finds current None != task and raises
    // RuntimeError, failing every task-step's leave). Guarded, the
    // accel-absent mode runs exactly one enter/leave; accel-present keeps
    // the mismatch fallback (stdlib raises, BUG-268 sync semantics).
    if (py_func != func) {
        const py_ret = python_c.PyObject_Vectorcall(py_func, &args, 2, null) orelse {
            if (entering) {
                const rollback_leave = python_c.PyObject_Vectorcall(utils.PythonImports.get("leave_task_func"), &args, 2, null);
                if (rollback_leave) |rl| python_c.py_decref(rl);
            }
            return null;
        };
        python_c.py_decref(py_ret);
    }

    return python_c.get_py_none();
}

fn talyn_task_step_trampoline(
    enter_task_func: PyObject,
    leave_task_func: PyObject,
    loop: PyObject,
    task: PyObject,
    coro: PyObject,
    context: PyObject,
    send_val: PyObject,
    send_result_out: *c_int,
    coro_ret_out: *?PyObject,
) ?PyObject {
    _ = enter_task_func;
    _ = leave_task_func;

    // 1. Enter task (both current-task registries)
    const enter_ret = enter_or_leave_task(loop, task, true) orelse return null;
    python_c.py_decref(enter_ret);

    // 2 & 3 & 4. Scope context entry, send operation, and context exit
    var coro_ret: ?PyObject = null;
    var gen_ret: python_c.PySendResult = python_c.PYGEN_ERROR;
    if (python_c.PyContext_Enter(context) == 0) {
        defer _ = python_c.PyContext_Exit(context);
        gen_ret = python_c.PyIter_Send(coro, send_val, &coro_ret);
    }

    // Save active exception to avoid SystemError during _leave_task call
    const exc = python_c.PyErr_GetRaisedException();

    // 5. Leave task (both current-task registries)
    const leave_ret = enter_or_leave_task(loop, task, false);

    if (leave_ret) |ret| {
        // BUG-293: restore only on successful leave. The previous
        // unconditional restore clobbered _leave_task's own failure
        // exception - and cleared the indicator entirely when nothing was
        // saved - sending callers into error paths with no pending
        // exception.
        python_c.PyErr_SetRaisedException(exc);
        python_c.py_decref(ret);
    } else {
        python_c.py_xdecref(coro_ret);
        if (exc) |e| {
            // The coroutine's own failure wins over the leave-task error.
            python_c.PyErr_SetRaisedException(e);
        }
        // else: surface _leave_task's pending exception untouched.
        return null;
    }

    send_result_out.* = @intCast(gen_ret);
    coro_ret_out.* = coro_ret;

    return python_c.get_py_none();
}

fn talyn_task_throw_trampoline(
    enter_task_func: PyObject,
    leave_task_func: PyObject,
    loop: PyObject,
    task: PyObject,
    coro: PyObject,
    context: PyObject,
    exception_value: ?PyObject,
    send_result_out: *c_int,
    coro_ret_out: *?PyObject,
) ?PyObject {
    _ = enter_task_func;
    _ = leave_task_func;

    // 1. Enter task (both current-task registries)
    const enter_ret = enter_or_leave_task(loop, task, true) orelse return null;
    python_c.py_decref(enter_ret);

    var coro_ret: ?PyObject = null;
    var gen_ret: python_c.PySendResult = python_c.PYGEN_ERROR;
    if (python_c.PyContext_Enter(context) == 0) {
        defer _ = python_c.PyContext_Exit(context);

        const coro_throw: ?PyObject = python_c.PyObject_GetAttrString(coro, "throw\x00");
        if (coro_throw) |ct| {
            defer python_c.py_decref(ct);
            const call_ret = if (exception_value) |ev|
                python_c.PyObject_CallOneArg(ct, ev)
            else
                python_c.PyObject_CallNoArgs(ct);
            if (call_ret) |v| {
                coro_ret = v;
                gen_ret = python_c.PYGEN_NEXT;
            }
        }
    }

    // Save active exception to avoid SystemError during _leave_task call
    const exc = python_c.PyErr_GetRaisedException();

    // 5. Leave task (both current-task registries)
    const leave_ret = enter_or_leave_task(loop, task, false);

    if (leave_ret) |ret| {
        // BUG-293: see talyn_task_step_trampoline.
        python_c.PyErr_SetRaisedException(exc);
        python_c.py_decref(ret);
    } else {
        python_c.py_xdecref(coro_ret);
        if (exc) |e| {
            python_c.PyErr_SetRaisedException(e);
        }
        return null;
    }

    send_result_out.* = @intCast(gen_ret);
    coro_ret_out.* = coro_ret;

    return python_c.get_py_none();
}

const utils = @import("utils");

const CallbackManager = @import("callback_manager");

const Task = @import("main.zig");
const Future = @import("../future/main.zig");
const Loop = @import("../loop/main.zig");

const std = @import("std");

pub const Data = struct { task: *Task.PythonTaskObject, exc_value: ?PyObject = null };

pub const TalynPyTaskWakeupMethod = python_c.PyMethodDef{ .ml_name = "wake_up_task\x00", .ml_meth = @ptrCast(&py_wake_up), .ml_doc = "Wakeup the task.\x00", .ml_flags = python_c.METH_O };

inline fn set_fut_waiter(task: *Task.PythonTaskObject, future: PyObject) !void {
    if (task.fut_waiter) |_| {
        python_c.raise_python_runtime_error("Task is already awaiting another future\x00");
        return error.PythonError;
    } else {
        task.fut_waiter = python_c.py_newref(future);
    }
}

/// BUG-279: asyncio_tasks_set holds a STRONG reference added at scheduling
/// time. Only completion-by-result discarded it, so every task finishing
/// by exception or cancellation stayed pinned for the loop's lifetime.
inline fn discard_from_asyncio_tasks_set(task: *Task.PythonTaskObject) void {
    if (task.fut.py_loop) |py_loop| {
        const loop_obj: *Loop.Python.LoopObject = @ptrCast(@alignCast(py_loop));
        if (loop_obj.asyncio_tasks_set) |tasks_set| {
            _ = python_c.PySet_Discard(tasks_set, @ptrCast(task));
        }
    }
}

/// BUG-374: wake_up_task_callback is a PyCFunction with m_self = task;
/// keeping the cached field alive after the task finished forms a
/// permanent task -> callback -> task cycle (ref-count unreachable —
/// and leaked forever on free-threaded builds where gc is disabled).
/// Break it wherever the task completes.
inline fn release_wake_up_task_callback(task: *Task.PythonTaskObject) void {
    if (task.wake_up_task_callback) |cb| {
        task.wake_up_task_callback = null;
        python_c.py_decref(cb);
    }
}

/// BUG-460: Idempotent terminal task cleanup. Drops the strong reference from
/// `loop._asyncio_tasks`, breaks the `task -> wake_up_task_callback -> task`
/// cycle, and clears `py_context` and `fut_waiter` (nulling pointers before
/// decref so reentrant destructors or GC never observe stale pointers).
inline fn finalize_task_resources(task: *Task.PythonTaskObject) void {
    discard_from_asyncio_tasks_set(task);
    release_wake_up_task_callback(task);
    if (task.py_context) |ctx| {
        task.py_context = null;
        python_c.py_decref(ctx);
    }
    if (task.fut_waiter) |w| {
        task.fut_waiter = null;
        python_c.py_decref(w);
    }
}

/// Same as `finalize_task_resources`, preserving any active Python exception
/// on the thread state so C-API calls inside cleanup never execute with a
/// pending exception set.
inline fn finalize_task_resources_preserving_exc(task: *Task.PythonTaskObject) void {
    const saved_exc = python_c.PyErr_GetRaisedException();
    finalize_task_resources(task);
    if (saved_exc) |exc| {
        python_c.PyErr_SetRaisedException(exc);
    }
}

inline fn set_result(task: *Task.PythonTaskObject, future_data: *Future, result: PyObject) !void {
    if (task.must_cancel) {
        _ = try Future.Python.Cancel.future_fast_cancel(&task.fut, future_data, task.fut.cancel_msg_py_object);
    } else {
        try Future.Python.Result.future_fast_set_result(future_data, result);
    }
    finalize_task_resources(task);
}

fn create_new_py_exception_and_add_event(loop: *Loop, allocator: std.mem.Allocator, comptime fmt: []const u8, task: *Task.PythonTaskObject, result: PyObject) !void {
    const task_repr: PyObject = python_c.PyObject_Repr(@ptrCast(task)) orelse return error.PythonError;
    defer python_c.py_decref(task_repr);

    const result_repr: PyObject = python_c.PyObject_Repr(result) orelse return error.PythonError;
    defer python_c.py_decref(result_repr);

    const task_repr_unicode: [*c]const u8 = python_c.PyUnicode_AsUTF8(task_repr) orelse return error.PythonError;
    const result_repr_unicode: [*c]const u8 = python_c.PyUnicode_AsUTF8(result_repr) orelse return error.PythonError;

    const task_repr_unicode_len = std.mem.len(task_repr_unicode);
    const result_repr_unicode_len = std.mem.len(result_repr_unicode);

    const message = try std.fmt.allocPrint(allocator, fmt, .{ task_repr_unicode[0..task_repr_unicode_len], result_repr_unicode[0..result_repr_unicode_len] });
    defer allocator.free(message);

    const py_message: PyObject = python_c.PyUnicode_FromString(message.ptr) orelse return error.PythonError;
    defer python_c.py_decref(py_message);

    const exception = python_c.PyObject_CallOneArg(python_c.PyExc_RuntimeError, py_message) orelse return error.PythonError;

    python_c.py_xdecref(task.exception);
    task.exception = exception;

    const future_data = utils.get_data_ptr(Future, &task.fut);
    future_data.python_payload = .{
        .module_ptr = null,
        .callback_ptr = task.coro.?,
        .traverse = &python_c.traverse_pyobject_callback,
    };

    const callback: CallbackManager.Callback = .{
        .func = &execute_task_throw,
        .cleanup = &cleanup_task,
        .data = CallbackManager.CallbackData.init_python(task, &future_data.python_payload),
    };

    try Loop.Scheduling.Soon.dispatch(loop, &callback);
    python_c.py_incref(@ptrCast(task));
}

inline fn cancel_future_object(task: *Task.PythonTaskObject, future: anytype) !void {
    if (@TypeOf(future) == *Future.Python.FutureObject) {
        // Pass cancel_msg as a borrowed reference. future_fast_cancel creates
        // its own reference internally (via py_newref / PyObject_Str), so we
        // must NOT pre-incref here — doing so leaks one reference per cancel
        // (the BUG-25 pattern). Residual from the BUG-13 fix.
        const cancel_msg = task.fut.cancel_msg_py_object;
        _ = try Future.Python.Cancel.future_fast_cancel(future, utils.get_data_ptr(Future, future), cancel_msg);
    } else {
        const cancel_function: PyObject = python_c.PyObject_GetAttrString(future, "cancel\x00") orelse return error.PythonError;
        defer python_c.py_decref(cancel_function);

        const ret: PyObject = blk: {
            if (task.fut.cancel_msg_py_object) |msg| {
                break :blk python_c.PyObject_CallOneArg(cancel_function, msg) orelse {
                    return error.PythonError;
                };
            } else {
                break :blk python_c.PyObject_CallNoArgs(cancel_function) orelse {
                    return error.PythonError;
                };
            }
        };
        python_c.py_decref(ret);
    }
}

fn create_wake_up_task_callback(task: *Task.PythonTaskObject) !PyObject {
    const wrapper = python_c.PyCFunction_New(@constCast(&TalynPyTaskWakeupMethod), @ptrCast(task)) orelse return error.PythonError;

    task.wake_up_task_callback = wrapper;
    return wrapper;
}

inline fn handle_legacy_future_object(task: *Task.PythonTaskObject, future: PyObject) !void {
    const py_loop: *Loop.Python.LoopObject = @ptrCast(task.fut.py_loop.?);
    const loop_data = utils.get_data_ptr(Loop, py_loop);
    const allocator = loop_data.allocator;

    const asyncio_future_blocking: PyObject = python_c.PyObject_GetAttrString(future, "_asyncio_future_blocking\x00") orelse return error.PythonError;
    // BUG-374: GetAttrString returns a new reference — without this
    // defer every legacy await leaked it (success, bad-type and
    // SetAttrString-error paths alike).
    defer python_c.py_decref(asyncio_future_blocking);

    if (!python_c.type_check(asyncio_future_blocking, &python_c.PyBool_Type)) {
        try create_new_py_exception_and_add_event(loop_data, allocator, "Task {s} got bad yield: {s}\x00", task, asyncio_future_blocking);

        return;
    }

    if (python_c.Py_IsTrue(asyncio_future_blocking) != 0) {
        const add_done_callback_func: PyObject = python_c.PyObject_GetAttrString(future, "add_done_callback\x00") orelse return error.PythonError;
        defer python_c.py_decref(add_done_callback_func);

        const wrapper = task.wake_up_task_callback orelse try create_wake_up_task_callback(task);

        const ret: PyObject = python_c.PyObject_CallOneArg(add_done_callback_func, wrapper) orelse return error.PythonError;
        python_c.py_decref(ret);
        python_c.py_incref(@ptrCast(task));

        // BUG-374: SetAttrString does not steal the value reference;
        // the incref-ing get_py_false() leaked Py_False per legacy
        // await, so pass the borrowed variant.
        if (python_c.PyObject_SetAttrString(future, "_asyncio_future_blocking", python_c.get_py_false_without_incref()) < 0) {
            return error.PythonError;
        }

        try set_fut_waiter(task, future);
        if (task.must_cancel) {
            return cancel_future_object(task, future);
        }

        return;
    }

    try create_new_py_exception_and_add_event(loop_data, allocator, "Yield was used instead of yield from in Task {s} with Future {s}\x00", task, future);

    return;
}

inline fn handle_talyn_future_object(task: *Task.PythonTaskObject, future: *Future.Python.FutureObject, loop_data: *Loop) !void {
    const allocator = loop_data.allocator;
    const future_data = utils.get_data_ptr(Future, future);

    // BUG-446: a tp_new-only (or tp_cleared) Future has py_loop == null;
    // the unchecked .? unwrap panicked (Debug/ReleaseSafe) or read garbage
    // (ReleaseFast) inside the task-stepping path instead of raising.
    // Route it through the same error-event machinery the cross-loop case
    // uses below.
    const py_loop_raw = future.py_loop orelse {
        try create_new_py_exception_and_add_event(loop_data, allocator, "Task {s} got a Future {s} that is not attached to a loop\x00", task, @as(PyObject, @ptrCast(future)));
        return;
    };
    const py_loop: *Loop.Python.LoopObject = @ptrCast(py_loop_raw);
    if (loop_data != utils.get_data_ptr(Loop, py_loop)) {
        try create_new_py_exception_and_add_event(loop_data, allocator, "Task {s} and Future {s} are not in the same loop\x00", task, @as(PyObject, @ptrCast(future)));
        return;
    }

    if (future.blocking > 0) {
        if (@intFromPtr(future) == @intFromPtr(task)) {
            try create_new_py_exception_and_add_event(loop_data, allocator, "Task {s} and Future {s} are the same object. Task cannot await on itself\x00", task, @as(PyObject, @ptrCast(future)));
            return;
        }

        // BUG-442: only take the wakeup-task reference when the callback
        // entry was actually stored — a released future makes the call a
        // no-op and the incref would leak the task reference.
        if (try Future.Callback.add_done_callback(future_data, .{ .ZigGeneric = .{ .callback = &wakeup_task, .ptr = task } })) {
            python_c.py_incref(@ptrCast(task));
        }

        try set_fut_waiter(task, @ptrCast(future));
        future.blocking = 0;

        if (task.must_cancel) {
            try cancel_future_object(task, future);
        }

        return;
    }

    try create_new_py_exception_and_add_event(loop_data, allocator, "Yield was used instead of yield from in Task {s} with Future {s}\x00", task, @as(PyObject, @ptrCast(future)));
}

inline fn successfully_execution(task: *Task.PythonTaskObject, loop_data: *Loop, result: PyObject) !void {
    if (python_c.type_check(result, &Future.Python.FutureType)) {
        try handle_talyn_future_object(task, @ptrCast(result), loop_data);
        return;
    } else if (python_c.is_none(result)) {
        const future_data = utils.get_data_ptr(Future, &task.fut);
        future_data.python_payload = .{
            .module_ptr = null,
            .callback_ptr = task.coro.?,
            .traverse = &python_c.traverse_pyobject_callback,
        };

        const callback = CallbackManager.Callback{
            .func = &execute_task_send,
            .cleanup = &cleanup_task,
            .data = CallbackManager.CallbackData.init_python(task, &future_data.python_payload),
        };

        try Loop.Scheduling.Soon.dispatch(loop_data, &callback);
        python_c.py_incref(@ptrCast(task));
        return;
    }

    try handle_legacy_future_object(task, result);
}

fn failed_execution(task: *Task.PythonTaskObject) !void {
    const exc_match = python_c.PyErr_GivenExceptionMatches;

    const fut: *Future.Python.FutureObject = &task.fut;
    const future_data = utils.get_data_ptr(Future, fut);
    const exception: PyObject = python_c.PyErr_GetRaisedException() orelse return error.PythonError;
    // BUG-271/BUG-292: this function owns exactly one reference to
    // `exception` from the moment it is fetched until scope exit. A single
    // unconditional defer releases it on EVERY path - previously the
    // StopIteration/CancelledError arms leaked it on their internal error
    // returns, and the fatal-signal branch decref'd it twice (manual +
    // BUG-255 errdefer), freeing the object while it was installed as the
    // thread state's raised exception.
    defer python_c.py_decref(exception);

    if (exc_match(exception, python_c.PyExc_StopIteration) > 0) {
        const stop_iteration: *python_c.PyStopIterationObject = @ptrCast(exception);
        const stop_val = stop_iteration.value orelse python_c.get_py_none();
        set_result(task, future_data, stop_val) catch |err| {
            utils.handle_zig_function_error(err, {});

            // BUG-453: PyErr_Occurred() returns the exception *type*
            // (PyTypeObject*), not the instance, and PyException_SetCause
            // steals its cause reference (which our scope defer also drops).
            const exc = python_c.PyErr_GetRaisedException() orelse return error.PythonError;
            python_c.PyException_SetCause(exc, python_c.py_newref(exception));
            python_c.PyErr_SetRaisedException(exc);

            return error.PythonError;
        };

        return;
    }

    const cancelled_error = utils.PythonImports.get("cancelled_error_exc");
    if (exc_match(exception, cancelled_error) > 0) {
        const new_exc = python_c.py_newref(exception);
        python_c.py_xdecref(fut.cancelled_exc);
        fut.cancelled_exc = new_exc;
        _ = Future.Python.Cancel.future_fast_cancel(fut, future_data, null) catch |err| {
            utils.handle_zig_function_error(err, {});

            // BUG-453: fetch the raised exception instance and pass an owned
            // reference to PyException_SetCause (see StopIteration arm above).
            const exc = python_c.PyErr_GetRaisedException() orelse return error.PythonError;
            python_c.PyException_SetCause(exc, python_c.py_newref(exception));
            python_c.PyErr_SetRaisedException(exc);

            return error.PythonError;
        };
        finalize_task_resources(task);
        return;
    }

    try Future.Python.Result.future_fast_set_exception(fut, future_data, exception);
    finalize_task_resources(task);

    if (exc_match(exception, python_c.PyExc_SystemExit) > 0 or
        exc_match(exception, python_c.PyExc_KeyboardInterrupt) > 0)
    {
        // Re-install as the thread state's fatal exception. The newref is
        // transferred to the thread state; the scope-exit defer releases
        // our own fetch reference. Exactly one reference survives, owned
        // by the thread state (BUG-271).
        python_c.PyErr_SetRaisedException(python_c.py_newref(exception));
        return error.PythonError;
    }
}

pub fn cleanup_task(ptr: ?*anyopaque) void {
    const task: *Task.PythonTaskObject = @ptrCast(@alignCast(ptr.?));
    python_c.py_decref(@ptrCast(task));
}

inline fn check_gen_ret(
    gen_ret: python_c.PySendResult,
    task: *Task.PythonTaskObject,
    future_data: *Future,
    loop_data: *Loop,
    coro_ret: ?PyObject,
) !void {
    switch (gen_ret) {
        python_c.PYGEN_RETURN => try set_result(task, future_data, coro_ret.?),
        python_c.PYGEN_ERROR => try failed_execution(task),
        else => {
            if (coro_ret) |result| {
                try successfully_execution(task, loop_data, result);
            } else {
                try failed_execution(task);
            }
        },
    }
}

fn _execute_task_throw(task: *Task.PythonTaskObject, task_exception: ?PyObject) !void {
    var exception_value: ?PyObject = task_exception;
    if (task.must_cancel) {
        task.must_cancel = false;
        if (exception_value == null or
            python_c.PyErr_GivenExceptionMatches(exception_value, utils.PythonImports.get("cancelled_error_exc")) <= 0)
        {
            python_c.py_xdecref(exception_value);
            if (task.fut.cancel_msg_py_object) |value| {
                if (!python_c.is_none(value)) {
                    exception_value = python_c.PyObject_CallOneArg(utils.PythonImports.get("cancelled_error_exc"), value) orelse return error.PythonError;
                } else {
                    exception_value = python_c.PyObject_CallNoArgs(utils.PythonImports.get("cancelled_error_exc")) orelse return error.PythonError;
                }
            } else {
                exception_value = python_c.PyObject_CallNoArgs(utils.PythonImports.get("cancelled_error_exc")) orelse return error.PythonError;
            }
        }
    }
    defer if (exception_value) |ev| python_c.py_decref(ev);

    const py_fut = &task.fut;
    const py_loop: *Loop.Python.LoopObject = @ptrCast(py_fut.py_loop.?);

    const loop_data = utils.get_data_ptr(Loop, py_loop);
    const future_data = utils.get_data_ptr(Future, py_fut);

    if (future_data.status != .pending) {
        python_c.raise_python_runtime_error("Task already finished");
        try failed_execution(task);
        python_c.py_decref(@ptrCast(task));
        return;
    }

    var send_result: c_int = 0;
    var coro_ret: ?PyObject = null;
    defer python_c.py_xdecref(coro_ret);

    const trampoline_ret = talyn_task_throw_trampoline(
        utils.PythonImports.get("enter_task_func"),
        utils.PythonImports.get("leave_task_func"),
        @ptrCast(py_loop),
        @ptrCast(task),
        task.coro.?,
        task.py_context.?,
        exception_value,
        &send_result,
        &coro_ret,
    );

    if (trampoline_ret == null) {
        return error.PythonError;
    }
    // BUG-373: the trampoline returns get_py_none() — an owned
    // reference — which was discarded, leaking one per coroutine throw
    // step.
    python_c.py_decref(trampoline_ret.?);

    var exception: ?PyObject = null;
    const gen_ret: python_c.PySendResult = @intCast(send_result);
    check_gen_ret(gen_ret, task, future_data, loop_data, coro_ret) catch |err| {
        utils.handle_zig_function_error(err, {});

        exception = python_c.PyErr_GetRaisedException() orelse return error.PythonError;
    };

    if (exception) |exc| {
        python_c.PyErr_SetRaisedException(exc);
        return error.PythonError;
    }

    python_c.py_decref(@ptrCast(task));
}

pub fn execute_task_throw(data: *const CallbackManager.CallbackData) !void {
    const task: *Task.PythonTaskObject = @ptrCast(@alignCast(data.user_data.?));
    if (data.cancelled()) {
        // Loop is shutting down. Set the future's exception directly from
        // the task's stored exception without trying to throw into the
        // coroutine (the loop infrastructure may already be deinitialized).
        const exception = task.exception orelse {
            finalize_task_resources(task);
            python_c.py_decref(@ptrCast(task));
            return;
        };
        const fut = utils.get_data_ptr(Future, &task.fut);
        // BUG-419: no errdefer here — the executor contract is
        // self-release on success only; on error the manager's cleanup_task
        // owns the single decref (exactly what BUG-273 established for the
        // non-cancelled arm below). The old errdefer double-freed the
        // PythonTaskObject whenever future_fast_set_exception failed during
        // the loop-shutdown drain (call_done_callbacks refuses once
        // !loop.initialized, or the future is already resolved).
        Future.Python.Result.future_fast_set_exception(&task.fut, fut, exception) catch |err| {
            finalize_task_resources_preserving_exc(task);
            return err;
        };
        finalize_task_resources(task);
        python_c.py_decref(@ptrCast(task));
        return;
    }
    @call(.always_inline, _execute_task_throw, .{ task, python_c.py_newref(task.exception.?) }) catch |err| {
        utils.handle_zig_function_error(err, {});

        // BUG-372: failed_execution re-installs SystemExit /
        // KeyboardInterrupt on the thread state and returns
        // error.PythonError so the runner aborts the tick. Fetching the
        // exception here CLEARED the fatal and returned success — the
        // loop never stopped. Propagate instead.
        if (python_c.PyErr_Occurred()) |t| {
            if (python_c.PyErr_GivenExceptionMatches(t, python_c.PyExc_KeyboardInterrupt) > 0 or
                python_c.PyErr_GivenExceptionMatches(t, python_c.PyExc_SystemExit) > 0)
            {
                finalize_task_resources_preserving_exc(task);
                return error.PythonError;
            }
        }

        // BUG-273: on the error exits below the executor's cleanup_task
        // already releases the dispatch-owned reference - a local decref
        // here double-freed the task. Only the set_exception-success
        // fall-through (which returns success, so no cleanup runs) keeps
        // its self-release.
        const exc = python_c.PyErr_GetRaisedException() orelse {
            finalize_task_resources(task);
            return error.PythonError;
        };
        defer python_c.py_decref(exc);

        const fut = utils.get_data_ptr(Future, &task.fut);
        Future.Python.Result.future_fast_set_exception(&task.fut, fut, exc) catch |set_err| {
            finalize_task_resources_preserving_exc(task);
            return set_err;
        };
        finalize_task_resources(task);
        python_c.py_decref(@ptrCast(task));
    };
}

fn _execute_task_send(task: *Task.PythonTaskObject) !void {
    if (task.must_cancel) {
        return try _execute_task_throw(task, null);
    }

    const py_fut = &task.fut;
    const py_loop: *Loop.Python.LoopObject = @ptrCast(py_fut.py_loop.?);

    const loop_data = utils.get_data_ptr(Loop, py_loop);
    const future_data = utils.get_data_ptr(Future, py_fut);

    if (future_data.status != .pending) {
        python_c.raise_python_runtime_error("Task already finished");
        try failed_execution(task);
        python_c.py_decref(@ptrCast(task));
        return;
    }

    const py_none = python_c.get_py_none_without_incref();
    var send_result: c_int = 0;
    var coro_ret: ?PyObject = null;
    defer python_c.py_xdecref(coro_ret);

    const trampoline_ret = talyn_task_step_trampoline(utils.PythonImports.get("enter_task_func"), utils.PythonImports.get("leave_task_func"), @ptrCast(py_loop), @ptrCast(task), task.coro.?, task.py_context.?, py_none, &send_result, &coro_ret);

    if (trampoline_ret == null) {
        return error.PythonError;
    }
    // BUG-373: the trampoline returns get_py_none() — an owned
    // reference — which was discarded, leaking one per coroutine send
    // step.
    python_c.py_decref(trampoline_ret.?);

    var exception: ?PyObject = null;
    const gen_ret: python_c.PySendResult = @intCast(send_result);
    check_gen_ret(gen_ret, task, future_data, loop_data, coro_ret) catch |err| {
        utils.handle_zig_function_error(err, {});

        exception = python_c.PyErr_GetRaisedException() orelse return error.PythonError;
    };

    if (exception) |exc| {
        python_c.PyErr_SetRaisedException(exc);
        return error.PythonError;
    }

    python_c.py_decref(@ptrCast(task));
}

pub fn execute_task_send(data: *const CallbackManager.CallbackData) !void {
    const task: *Task.PythonTaskObject = @ptrCast(@alignCast(data.user_data.?));
    if (data.cancelled()) {
        // The loop is shutting down (release_ring_buffer). Close the coroutine
        // to prevent CPython's "coroutine was never awaited" RuntimeWarning
        // without stepping into the coroutine body.
        if (task.coro) |coro| {
            if (python_c.PyObject_CallMethod(coro, "close\x00", null)) |ret| {
                python_c.py_decref(ret);
            }
            python_c.PyErr_Clear();
        }
        const future_data = utils.get_data_ptr(Future, &task.fut);
        if (future_data.status == .pending) {
            future_data.status = .canceled;
        }
        finalize_task_resources(task);
        python_c.py_decref(@ptrCast(task));
        return;
    }
    @call(.always_inline, _execute_task_send, .{task}) catch |err| {
        utils.handle_zig_function_error(err, {});

        // BUG-372: fatal-propagation gate (see execute_task_throw).
        if (python_c.PyErr_Occurred()) |t| {
            if (python_c.PyErr_GivenExceptionMatches(t, python_c.PyExc_KeyboardInterrupt) > 0 or
                python_c.PyErr_GivenExceptionMatches(t, python_c.PyExc_SystemExit) > 0)
            {
                finalize_task_resources_preserving_exc(task);
                return error.PythonError;
            }
        }

        // BUG-273: mirror of execute_task_throw - error exits must rely on
        // the executor's cleanup_task for the dispatch-owned reference;
        // only the success fall-through self-releases.
        const exc = python_c.PyErr_GetRaisedException() orelse {
            finalize_task_resources(task);
            return error.PythonError;
        };
        defer python_c.py_decref(exc);

        const fut = utils.get_data_ptr(Future, &task.fut);
        Future.Python.Result.future_fast_set_exception(&task.fut, fut, exc) catch |set_err| {
            finalize_task_resources_preserving_exc(task);
            return set_err;
        };
        finalize_task_resources(task);
        python_c.py_decref(@ptrCast(task));
    };
}

fn wakeup_task(fut: ?*Future.Python.FutureObject, ptr: ?*anyopaque) !void {
    const task: *Task.PythonTaskObject = @ptrCast(@alignCast(ptr.?));
    python_c.py_decref_and_set_null(&task.fut_waiter);

    const talyn_fut = fut orelse {
        python_c.py_decref(@ptrCast(task));
        return;
    };
    errdefer python_c.py_decref(@ptrCast(task));

    if (talyn_fut.exception) |exception| {
        _execute_task_throw(task, python_c.py_newref(exception)) catch |err| {
            utils.handle_zig_function_error(err, {});

            // BUG-372: fatal-propagation gate (see execute_task_throw).
            if (python_c.PyErr_Occurred()) |t| {
                if (python_c.PyErr_GivenExceptionMatches(t, python_c.PyExc_KeyboardInterrupt) > 0 or
                    python_c.PyErr_GivenExceptionMatches(t, python_c.PyExc_SystemExit) > 0)
                {
                    finalize_task_resources_preserving_exc(task);
                    return error.PythonError;
                }
            }

            const exc = python_c.PyErr_GetRaisedException() orelse {
                finalize_task_resources(task);
                return error.PythonError;
            };
            // BUG-372: both wakeup_task catch blocks lacked the release
            // of the fetch reference (the two executor hooks own one via
            // defer).
            defer python_c.py_decref(exc);

            const future_data = utils.get_data_ptr(Future, &task.fut);
            Future.Python.Result.future_fast_set_exception(&task.fut, future_data, exc) catch |set_err| {
                finalize_task_resources_preserving_exc(task);
                return set_err;
            };
            finalize_task_resources(task);
            python_c.py_decref(@ptrCast(task));
        };
        return;
    }

    _execute_task_send(task) catch |err| {
        utils.handle_zig_function_error(err, {});

        // BUG-372: fatal-propagation gate (see execute_task_throw).
        if (python_c.PyErr_Occurred()) |t| {
            if (python_c.PyErr_GivenExceptionMatches(t, python_c.PyExc_KeyboardInterrupt) > 0 or
                python_c.PyErr_GivenExceptionMatches(t, python_c.PyExc_SystemExit) > 0)
            {
                finalize_task_resources_preserving_exc(task);
                return error.PythonError;
            }
        }

        const exc = python_c.PyErr_GetRaisedException() orelse {
            finalize_task_resources(task);
            return error.PythonError;
        };
        // BUG-372: both wakeup_task catch blocks lacked the release of
        // the fetch reference (the two executor hooks own one via
        // defer).
        defer python_c.py_decref(exc);

        const future_data = utils.get_data_ptr(Future, &task.fut);
        Future.Python.Result.future_fast_set_exception(&task.fut, future_data, exc) catch |set_err| {
            finalize_task_resources_preserving_exc(task);
            return set_err;
        };
        finalize_task_resources(task);
        python_c.py_decref(@ptrCast(task));
    };
}

fn py_wake_up(self: ?*Task.PythonTaskObject, fut: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    const py_future = fut.?;

    python_c.py_decref_and_set_null(&instance.fut_waiter);

    const get_result_func: PyObject = python_c.PyObject_GetAttrString(py_future, "result\x00") orelse {
        python_c.py_decref(@ptrCast(instance));
        return null;
    };
    defer python_c.py_decref(get_result_func);

    const ret: ?PyObject = python_c.PyObject_CallNoArgs(get_result_func);
    if (ret) |result| {
        python_c.py_decref(result);

        _execute_task_send(instance) catch |err| {
            python_c.py_decref(@ptrCast(instance));
            return utils.handle_zig_function_error(err, null);
        };
    } else {
        const exc_value = python_c.PyErr_GetRaisedException() orelse {
            python_c.py_decref(@ptrCast(instance));
            return null;
        };
        _execute_task_throw(instance, exc_value) catch |err| {
            python_c.py_decref(@ptrCast(instance));
            return utils.handle_zig_function_error(err, null);
        };
    }

    return python_c.get_py_none();
}
