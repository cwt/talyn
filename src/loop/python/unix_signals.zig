const std = @import("std");
const python_c = @import("python_c");
const PyObject = *python_c.PyObject;

const utils = @import("utils");

const CallbackManager = @import("callback_manager");
const Handle = @import("../../handle.zig");
const Loop = @import("../main.zig");
const LoopObject = Loop.Python.LoopObject;

const Scheduling = @import("scheduling.zig");

inline fn z_loop_add_signal_handler(self: *LoopObject, args: []?PyObject, knames: ?PyObject) !PyObject {
    if (Loop.Python.check_forked(self)) return error.PythonError;
    if (Loop.Python.check_thread(self)) return error.PythonError;
    var merged: [2]?PyObject = undefined;
    try python_c.merge_vector_call_args(args, knames, &.{ "sig", "callback" }, &merged);
    if (merged[0] == null or merged[1] == null) {
        python_c.raise_python_value_error("Invalid number of arguments\x00");
        return error.PythonError;
    }
    const loop_data = utils.get_data_ptr(Loop, self);

    const py_sig: PyObject = merged[0].?;
    if (!python_c.long_check(py_sig)) {
        python_c.raise_python_runtime_error("Invalid signal\x00");
        return error.PythonError;
    }

    const sig = python_c.PyLong_AsLong(py_sig);
    if (python_c.PyErr_Occurred() != null) return error.PythonError;
    if (sig <= 0 or sig > 64) {
        python_c.raise_python_value_error("Invalid signal\x00");
        return error.PythonError;
    }

    var context: PyObject = undefined;
    var py_callback: PyObject = undefined;
    var py_handle: *Handle.PythonHandleObject = undefined;
    {
        context = python_c.PyContext_CopyCurrent() orelse return error.PythonError;
        errdefer python_c.py_decref(context);

        const allocator = loop_data.allocator;
        const callback_info = try Scheduling.get_callback_info(allocator, args[@min(args.len, 2)..]);
        errdefer {
            if (callback_info) |_args| {
                for (_args) |arg| {
                    python_c.py_decref(@ptrCast(arg));
                }
                allocator.free(_args);
            }
        }

        py_callback = python_c.py_newref(merged[1].?);
        errdefer python_c.py_decref(py_callback);

        if (python_c.PyCallable_Check(py_callback) <= 0) {
            python_c.raise_python_runtime_error("Invalid callback\x00");
            return error.PythonError;
        }
        py_handle = try Handle.fast_new_handle(context, loop_data, py_callback, callback_info, false);
    }
    errdefer python_c.py_decref(@ptrCast(py_handle));

    const mutex = &loop_data.mutex;
    mutex.lock();
    defer mutex.unlock();
    if (!loop_data.initialized) {
        python_c.raise_python_runtime_error("Loop is closed\x00");
        return error.PythonError;
    }

    const sig_enum = std.enums.fromInt(std.os.linux.SIG, @as(@typeInfo(std.os.linux.SIG).@"enum".tag_type, @intCast(sig))) orelse {
        python_c.raise_python_value_error("Invalid signal\x00");
        return error.PythonError;
    };
    try loop_data.unix_signals.link(sig_enum, CallbackManager.Callback{
        .func = &Handle.callback_for_python_generic_callbacks,
        .cleanup = &Handle.release_python_generic_callback,
        .data = CallbackManager.CallbackData.init_python(py_handle, &py_handle.python_payload),
    });

    return python_c.get_py_none();
}

pub fn loop_add_signal_handler(self: ?*LoopObject, args: ?[*]?PyObject, nargs: isize, knames: ?PyObject) callconv(.c) ?PyObject {
    return utils.execute_zig_function(z_loop_add_signal_handler, .{ self.?, args.?[0..@as(usize, @intCast(nargs))], knames });
}

pub fn loop_remove_signal_handler(self: ?*LoopObject, py_sig: ?PyObject) callconv(.c) ?PyObject {
    if (Loop.Python.check_forked(self.?)) return null;
    if (Loop.Python.check_thread(self.?)) return null;
    if (!python_c.long_check(py_sig.?)) {
        python_c.raise_python_type_error("Invalid signal\x00");
        return null;
    }

    const sig = python_c.PyLong_AsLong(py_sig.?);
    if (python_c.PyErr_Occurred() != null) return null;
    if (sig <= 0 or sig > 64) {
        python_c.raise_python_value_error("Invalid signal\x00");
        return null;
    }

    const loop_data = utils.get_data_ptr(Loop, self.?);
    const mutex = &loop_data.mutex;
    mutex.lock();
    defer mutex.unlock();
    if (!loop_data.initialized) {
        return python_c.get_py_false();
    }

    const sig_enum2 = std.enums.fromInt(std.os.linux.SIG, @as(@typeInfo(std.os.linux.SIG).@"enum".tag_type, @intCast(sig))) orelse {
        python_c.raise_python_value_error("Invalid signal\x00");
        return null;
    };
    loop_data.unix_signals.unlink(sig_enum2) catch |err| {
        if (err == error.KeyNotFound) {
            return python_c.get_py_false();
        }
        return utils.handle_zig_function_error(err, null);
    };

    return python_c.get_py_true();
}
