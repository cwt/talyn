pub const _c = @import("c_python");

pub const PyObject = _c.PyObject;
pub const PyTypeObject = _c.PyTypeObject;
pub const PyMethodDef = _c.PyMethodDef;
pub const PyMemberDef = _c.PyMemberDef;
pub const PyGetSetDef = _c.PyGetSetDef;
pub const PyModuleDef = _c.PyModuleDef;
pub const PyModuleDef_Slot = _c.PyModuleDef_Slot;
pub const PyType_Spec = _c.PyType_Spec;
pub const PyType_Slot = _c.PyType_Slot;
pub const PyAsyncMethods = _c.PyAsyncMethods;
pub const Py_buffer = _c.Py_buffer;
pub const Py_ssize_t = _c.Py_ssize_t;
pub const PySendResult = _c.PySendResult;
pub const visitproc = _c.visitproc;

pub const Py_TPFLAGS_DEFAULT = _c.Py_TPFLAGS_DEFAULT;
pub const Py_TPFLAGS_BASETYPE = _c.Py_TPFLAGS_BASETYPE;
pub const Py_TPFLAGS_HAVE_GC = _c.Py_TPFLAGS_HAVE_GC;
pub const Py_TPFLAGS_LONG_SUBCLASS = _c.Py_TPFLAGS_LONG_SUBCLASS;
pub const Py_TPFLAGS_UNICODE_SUBCLASS = _c.Py_TPFLAGS_UNICODE_SUBCLASS;
pub const Py_TPFLAGS_BASE_EXC_SUBCLASS = _c.Py_TPFLAGS_BASE_EXC_SUBCLASS;
pub const Py_TPFLAGS_MANAGED_DICT = 16;

pub const Py_READONLY = _c.Py_READONLY;
pub const Py_T_BOOL = _c.Py_T_BOOL;
pub const Py_T_OBJECT_EX = _c.Py_T_OBJECT_EX;
pub const Py_T_PYSSIZET = _c.Py_T_PYSSIZET;
pub const _Py_T_OBJECT = _c._Py_T_OBJECT;
pub const Py_tp_new = _c.Py_tp_new;
pub const Py_tp_init = _c.Py_tp_init;
pub const Py_tp_dealloc = _c.Py_tp_dealloc;
pub const Py_tp_clear = _c.Py_tp_clear;
pub const Py_tp_traverse = _c.Py_tp_traverse;
pub const Py_tp_methods = _c.Py_tp_methods;
pub const Py_tp_members = _c.Py_tp_members;
pub const Py_tp_doc = _c.Py_tp_doc;

pub const METH_NOARGS = _c.METH_NOARGS;
pub const METH_VARARGS = _c.METH_VARARGS;
pub const METH_KEYWORDS = _c.METH_KEYWORDS;
pub const METH_O = _c.METH_O;
pub const METH_FASTCALL = _c.METH_FASTCALL;

pub const PYGEN_ERROR = _c.PYGEN_ERROR;
pub const PYGEN_NEXT = _c.PYGEN_NEXT;
pub const PYGEN_RETURN = _c.PYGEN_RETURN;

pub const Py_MOD_GIL_NOT_USED = _c.Py_MOD_GIL_NOT_USED;

pub const PyBUF_WRITABLE = _c.PyBUF_WRITABLE;
pub const PyBUF_SIMPLE = _c.PyBUF_SIMPLE;

pub const Py_IsTrue = _c.Py_IsTrue;
pub const Py_TYPE = _c.Py_TYPE;

pub const PyType_GenericNew = _c.PyType_GenericNew;
pub const PyType_Ready = _c.PyType_Ready;
pub const PyType_FromSpecWithBases = _c.PyType_FromSpecWithBases;

pub const PyErr_SetString = _c.PyErr_SetString;
pub const PyErr_SetNone = _c.PyErr_SetNone;
pub const PyErr_SetObject = _c.PyErr_SetObject;
pub const PyErr_Occurred = _c.PyErr_Occurred;
pub const PyErr_Clear = _c.PyErr_Clear;
pub const PyErr_GetRaisedException = _c.PyErr_GetRaisedException;
pub const PyErr_SetRaisedException = _c.PyErr_SetRaisedException;
pub const PyErr_GivenExceptionMatches = _c.PyErr_GivenExceptionMatches;
pub const PyErr_ExceptionMatches = _c.PyErr_ExceptionMatches;
pub const PyErr_CheckSignals = _c.PyErr_CheckSignals;

pub extern var PyExc_ValueError: ?*PyObject;
pub extern var PyExc_TypeError: ?*PyObject;
pub extern var PyExc_RuntimeError: ?*PyObject;
pub extern var PyExc_MemoryError: ?*PyObject;
pub extern var PyExc_OSError: ?*PyObject;
pub extern var PyExc_StopIteration: ?*PyObject;
pub extern var PyExc_KeyboardInterrupt: ?*PyObject;
pub extern var PyExc_SystemExit: ?*PyObject;
pub extern var PyExc_NotImplementedError: ?*PyObject;
pub extern var PyExc_SyntaxError: ?*PyObject;
pub extern var PyExc_RuntimeWarning: ?*PyObject;
pub extern var PyExc_BaseExceptionGroup: ?*PyObject;
pub extern var PyExc_ResourceWarning: ?*PyObject;

pub inline fn py_warn(category: *Python.PyObject, message: *Python.PyObject, stack_level: isize) void {
    if (_c.PyUnicode_AsUTF8(message)) |utf8| {
        _ = _c.PyErr_WarnEx(category, utf8, stack_level);
    }
}

pub const PyBool_FromLong = _c.PyBool_FromLong;
pub extern var PyBool_Type: PyTypeObject;
pub const PyBytes_FromStringAndSize = _c.PyBytes_FromStringAndSize;
pub const PyLong_FromLong = _c.PyLong_FromLong;
pub const PyLong_FromUnsignedLong = _c.PyLong_FromUnsignedLong;
pub const PyLong_FromUnsignedLongLong = _c.PyLong_FromUnsignedLongLong;
pub const PyLong_AsInt = _c.PyLong_AsInt;
pub const PyLong_AsLong = _c.PyLong_AsLong;
pub const PyLong_AsLongLong = _c.PyLong_AsLongLong;
pub const PyLong_AsSsize_t = _c.PyLong_AsSsize_t;
pub const PyLong_AsUnsignedLong = _c.PyLong_AsUnsignedLong;
pub const PyLong_AsUnsignedLongLong = _c.PyLong_AsUnsignedLongLong;
pub const PyFloat_AsDouble = _c.PyFloat_AsDouble;
pub const PyFloat_FromDouble = _c.PyFloat_FromDouble;

pub const PyTuple_New = _c.PyTuple_New;
pub const PyTuple_SetItem = _c.PyTuple_SetItem;
pub const PyTuple_GetItem = _c.PyTuple_GetItem;
pub const PyTuple_Size = _c.PyTuple_Size;
pub const PyTuple_Pack = _c.PyTuple_Pack;
pub const PyTuple_Check = _c.PyTuple_Check;

pub const PyList_New = _c.PyList_New;
pub const PyList_Append = _c.PyList_Append;
pub const PyList_GetItem = _c.PyList_GetItem;
pub const PyList_Size = _c.PyList_Size;
pub const PyList_Check = _c.PyList_Check;

pub const PyUnicode_FromString = _c.PyUnicode_FromString;
pub const PyUnicode_FromStringAndSize = _c.PyUnicode_FromStringAndSize;
pub const PyUnicode_FromFormat = _c.PyUnicode_FromFormat;
pub const PyUnicode_AsUTF8 = _c.PyUnicode_AsUTF8;
pub const PyUnicode_AsUTF8AndSize = _c.PyUnicode_AsUTF8AndSize;
pub const PyUnicode_CompareWithASCIIString = _c.PyUnicode_CompareWithASCIIString;

// --- Type check helpers (inline functions in CPython) ---
pub const PyLong_Check = _c.PyLong_Check;
pub const PyBytes_Check = _c.PyBytes_Check;
pub const PyByteArray_Check = _c.PyByteArray_Check;
pub const PyUnicode_Check = _c.PyUnicode_Check;

// --- Bytes / bytearray buffer accessors ---
pub const PyBytes_AsString = _c.PyBytes_AsString;
pub const PyBytes_Size = _c.PyBytes_Size;
pub const PyBytes_GET_SIZE = _c.PyBytes_GET_SIZE;
pub const PyByteArray_AsString = _c.PyByteArray_AsString;
pub const PyByteArray_Size = _c.PyByteArray_Size;

// --- Buffer protocol (PyBuffer_Release is declared later in the file) ---
pub const PyMemoryView_FromObject = _c.PyMemoryView_FromObject;

pub const PyCapsule_New = _c.PyCapsule_New;
pub const PyCapsule_GetPointer = _c.PyCapsule_GetPointer;

pub const PyCFunction_New = _c.PyCFunction_New;

pub const PyCallable_Check = _c.PyCallable_Check;

pub const PyObject_GetAttrString = _c.PyObject_GetAttrString;
pub const PyObject_SetAttrString = _c.PyObject_SetAttrString;
pub const PyObject_CallNoArgs = _c.PyObject_CallNoArgs;
pub const PyObject_CallOneArg = _c.PyObject_CallOneArg;
pub const PyObject_CallMethod = _c.PyObject_CallMethod;
pub const PyObject_CallObject = _c.PyObject_CallObject;
pub const PyObject_CallFunction = _c.PyObject_CallFunction;
pub const PyObject_CallFunctionObjArgs = _c.PyObject_CallFunctionObjArgs;
pub const PyObject_Vectorcall = _c.PyObject_Vectorcall;
pub const PyObject_GetIter = _c.PyObject_GetIter;
pub const PyObject_GetBuffer = _c.PyObject_GetBuffer;
pub const PyObject_CheckBuffer = _c.PyObject_CheckBuffer;
pub const PyObject_IsInstance = _c.PyObject_IsInstance;
pub const PyObject_IsTrue = _c.PyObject_IsTrue;
pub const PyObject_Repr = _c.PyObject_Repr;
pub const PyObject_Str = _c.PyObject_Str;
pub const PyObject_ClearWeakRefs = _c.PyObject_ClearWeakRefs;
pub const PyObject_GC_UnTrack = _c.PyObject_GC_UnTrack;
pub const PyObject_GC_Track = _c.PyObject_GC_Track;

pub const PyDict_New = _c.PyDict_New;
pub const PyDict_SetItemString = _c.PyDict_SetItemString;
pub const PyDict_GetItemString = _c.PyDict_GetItemString;
pub const PyObject_Call = _c.PyObject_Call;

pub const PyOS_BeforeFork = _c.PyOS_BeforeFork;
pub const PyOS_AfterFork_Parent = _c.PyOS_AfterFork_Parent;
pub const PyOS_AfterFork_Child = _c.PyOS_AfterFork_Child;

pub const PyBuffer_Release = _c.PyBuffer_Release;

pub const PyImport_ImportModule = _c.PyImport_ImportModule;

pub const PyModule_Create = _c.PyModule_Create;
pub const PyModule_AddObject = _c.PyModule_AddObject;
pub const PyModule_AddObjectRef = _c.PyModule_AddObjectRef;
pub const PyModuleDef_Init = _c.PyModuleDef_Init;
pub const Py_mod_exec = _c.Py_mod_exec;
pub const Py_mod_gil = _c.Py_mod_gil;

pub const PyUnstable_Module_SetGIL = if (@hasDecl(_c, "PyUnstable_Module_SetGIL")) _c.PyUnstable_Module_SetGIL else struct {};

pub const PyIter_Next = _c.PyIter_Next;
pub const PyIter_Send = _c.PyIter_Send;

pub const PyArg_ParseTuple = _c.PyArg_ParseTuple;
pub const PyArg_ParseTupleAndKeywords = _c.PyArg_ParseTupleAndKeywords;

pub const PyType_IsSubtype = _c.PyType_IsSubtype;

pub const PyException_SetCause = _c.PyException_SetCause;

pub const PyContext_CopyCurrent = _c.PyContext_CopyCurrent;
pub const PyContext_Enter = _c.PyContext_Enter;
pub const PyContext_Exit = _c.PyContext_Exit;
pub extern var PyContext_Type: PyTypeObject;

pub const PyStopIterationObject = _c.PyStopIterationObject;

pub extern var _Py_TrueStruct: PyObject;
pub extern var _Py_FalseStruct: PyObject;
pub extern var _Py_NoneStruct: PyObject;
pub const _Py_MergeZeroLocalRefcount = _c._Py_MergeZeroLocalRefcount;
pub const _Py_DecRefShared = _c._Py_DecRefShared;

pub const E = _c.E;
pub const EINTR = _c.EINTR;
pub const EAGAIN = _c.EAGAIN;
pub const ESHUTDOWN = _c.ESHUTDOWN;
pub const ETIME = _c.ETIME;
pub const ECANCELED = _c.ECANCELED;
pub const ENOBUFS = _c.ENOBUFS;
pub const EBADF = _c.EBADF;
pub const ENOTSOCK = _c.ENOTSOCK;
pub const EOPNOTSUPP = _c.EOPNOTSUPP;
pub const ECONNREFUSED = _c.ECONNREFUSED;

pub const sockaddr = _c.sockaddr;
pub const sockaddr_in = _c.sockaddr_in;
pub const sockaddr_in6 = _c.sockaddr_in6;
pub const sockaddr_un = _c.sockaddr_un;
pub const socklen_t = _c.socklen_t;

pub const AF_INET = _c.AF_INET;
pub const AF_INET6 = _c.AF_INET6;
pub const AF_UNIX = _c.AF_UNIX;

pub const SOCK_STREAM = _c.SOCK_STREAM;
pub const SOCK_DGRAM = _c.SOCK_DGRAM;
pub const SOCK_NONBLOCK = _c.SOCK_NONBLOCK;
pub const SOCK_CLOEXEC = _c.SOCK_CLOEXEC;

pub const SO_REUSEADDR = _c.SO_REUSEADDR;
pub const SO_REUSEPORT = _c.SO_REUSEPORT;
pub const SOL_SOCKET = _c.SOL_SOCKET;

pub const SIGINT = _c.SIGINT;
pub const SIGTERM = _c.SIGTERM;
pub const SIGKILL = _c.SIGKILL;
pub const SIGCHLD = _c.SIGCHLD;
pub const SIGCONT = _c.SIGCONT;
pub const SIGHUP = _c.SIGHUP;
pub const SIGPIPE = _c.SIGPIPE;
pub const SIG_DFL = _c.SIG_DFL;

pub const sigset_t = _c.sigset_t;
pub const sigaction = _c.sigaction;
pub const sigemptyset = _c.sigemptyset;
pub const sigaddset = _c.sigaddset;
pub const sigdelset = _c.sigdelset;
pub const sigaction_fn = _c.sigaction_fn;
pub const SA_SIGINFO = _c.SA_SIGINFO;
pub const SA_RESTART = _c.SA_RESTART;

pub const clockid_t = _c.clockid_t;
pub const timespec = _c.timespec;
pub const clock_gettime = _c.clock_gettime;
pub const CLOCK_MONOTONIC = _c.CLOCK_MONOTONIC;

pub const O_CLOEXEC = _c.O_CLOEXEC;
pub const O_NONBLOCK = _c.O_NONBLOCK;

pub const STDIN_FILENO = _c.STDIN_FILENO;
pub const STDOUT_FILENO = _c.STDOUT_FILENO;
pub const STDERR_FILENO = _c.STDERR_FILENO;

pub const pid_t = _c.pid_t;

const builtin = @import("builtin");
const std = @import("std");

pub inline fn get_type(obj: *Python.PyObject) ?*Python.PyTypeObject {
    return obj.ob_type;
}

pub inline fn is_type(obj: *Python.PyObject, @"type": *Python.PyTypeObject) bool {
    const t = get_type(obj) orelse return false;
    return t == @"type";
}

pub inline fn type_check(obj: *Python.PyObject, @"type": *Python.PyTypeObject) bool {
    const t = get_type(obj) orelse return false;
    return t == @"type" or Python.PyType_IsSubtype(t, @"type") != 0;
}

// -------------------------------------------------
// Problems when compiling with Python3.13.1t
inline fn type_hasfeature(arg_type: *Python.PyTypeObject, arg_feature: c_ulong) bool {
    const flags: c_ulong = blk: {
        if (builtin.single_threaded) {
            break :blk arg_type.tp_flags;
        } else {
            break :blk @atomicLoad(c_ulong, &arg_type.tp_flags, .unordered);
        }
    };
    return (flags & arg_feature) != 0;
}

pub inline fn long_check(obj: *Python.PyObject) bool {
    const t = get_type(obj) orelse return false;
    return type_hasfeature(t, Python.Py_TPFLAGS_LONG_SUBCLASS);
}

pub inline fn unicode_check(obj: *Python.PyObject) bool {
    const t = get_type(obj) orelse return false;
    return type_hasfeature(t, Python.Py_TPFLAGS_UNICODE_SUBCLASS);
}

pub inline fn exception_check(obj: *Python.PyObject) bool {
    const t = get_type(obj) orelse return false;
    return type_hasfeature(t, Python.Py_TPFLAGS_BASE_EXC_SUBCLASS);
}

pub inline fn has_managed_dict(obj: *Python.PyObject) bool {
    const t = get_type(obj) orelse return false;
    return type_hasfeature(t, Py_TPFLAGS_MANAGED_DICT);
}
// -------------------------------------------------

pub inline fn get_py_true() *Python.PyObject {
    const py_true_struct: *Python.PyObject = @ptrCast(&Python._Py_TrueStruct);
    Python.py_incref(py_true_struct);
    return py_true_struct;
}

pub inline fn get_py_false() *Python.PyObject {
    const py_false_struct: *Python.PyObject = @ptrCast(&Python._Py_FalseStruct);
    Python.py_incref(py_false_struct);
    return py_false_struct;
}

pub inline fn get_py_false_without_incref() *Python.PyObject {
    return @ptrCast(&Python._Py_FalseStruct);
}

pub inline fn get_py_none() *Python.PyObject {
    const py_none_struct: *Python.PyObject = @ptrCast(&Python._Py_NoneStruct);
    Python.py_incref(py_none_struct);
    return py_none_struct;
}

pub inline fn get_py_none_without_incref() *Python.PyObject {
    return @ptrCast(&Python._Py_NoneStruct);
}

pub inline fn is_none(obj: *Python.PyObject) bool {
    const py_none_struct: *Python.PyObject = @ptrCast(&Python._Py_NoneStruct);
    return obj == py_none_struct;
}

inline fn get_refcnt_ptr(obj: *Python.PyObject) *Python.Py_ssize_t {
    return @ptrCast(obj);
}

inline fn get_refcnt_split(obj: *Python.PyObject) *[2]u32 {
    return @ptrCast(obj);
}

pub inline fn py_incref(op: *Python.PyObject) void {
    // BUG-67: Removed the `@intFromPtr(op) <= 0xFFFF` heuristic
    // check. That was a fragile sentinel check that didn't match
    // CPython's actual interned-object handling. CPython's
    // Py_IncRef/Py_DecRef are safe to call on None, True, False,
    // and other small-integer singletons. Always call the real
    // function to ensure correct refcount behavior.
    _c.Py_IncRef(op);
}

pub inline fn py_xincref(op: ?*Python.PyObject) void {
    if (op) |o| {
        _c.Py_IncRef(o);
    }
}

pub fn py_decref(op: *Python.PyObject) void {
    // BUG-67: Removed the `@intFromPtr(op) <= 0xFFFF` heuristic
    // check. Always call Py_DecRef to ensure correct refcount
    // behavior, even for None/True/False.
    _c.Py_DecRef(op);
}

pub inline fn py_xdecref(op: ?*Python.PyObject) void {
    if (op) |o| {
        _c.Py_DecRef(o);
    }
}

pub inline fn py_decref_and_set_null(op: *?*Python.PyObject) void {
    // BUG-485: Detach before decref (Py_CLEAR semantics) so a re-entrant
    // finalizer (__del__) or GC traversal never observes a dying/freed pointer.
    if (op.*) |o| {
        op.* = null;
        py_decref(o);
    }
}

pub inline fn py_newref(op: anytype) @TypeOf(op) {
    Python.py_incref(@ptrCast(op));
    return op;
}

pub fn py_visit(object: anytype, visit: Python.visitproc, arg: ?*anyopaque) c_int {
    const visit_ptr = visit.?;
    const Child = @typeInfo(@TypeOf(object)).pointer.child;
    loop: inline for (comptime std.meta.fieldNames(Child)) |field_name| {
        // Skip standard header
        if (comptime std.mem.eql(u8, field_name, "ob_base")) continue;

        const FieldType = @TypeOf(@field(@as(Child, undefined), field_name));
        const value: ?*Python.PyObject = switch (@typeInfo(FieldType)) {
            .optional => |data| blk: {
                switch (@typeInfo(data.child)) {
                    .pointer => |data2| {
                        if (data2.child == Python.PyObject) {
                            break :blk @field(object, field_name);
                        } else if (@typeInfo(data2.child) == .@"struct" and @hasField(data2.child, "ob_base")) {
                            break :blk @ptrCast(@field(object, field_name));
                        }
                        continue :loop;
                    },
                    else => continue :loop,
                }
            },
            .pointer => |data| blk: {
                if (data.child == Python.PyObject) {
                    break :blk @field(object, field_name);
                } else if (@typeInfo(data.child) == .@"struct" and @hasField(data.child, "ob_base")) {
                    break :blk @ptrCast(@field(object, field_name));
                }
                continue :loop;
            },
            .@"struct" => {
                const vret = py_visit(&@field(object, field_name), visit, arg);
                if (vret != 0) {
                    return vret;
                }

                continue :loop;
            },
            else => continue :loop,
        };

        if (value) |v| {
            const vret = visit_ptr(v, arg);
            if (vret != 0) {
                return vret;
            }
        }
    }

    return 0;
}

pub fn traverse_pyobject_callback(ptr: ?*anyopaque, visit_ptr: ?*anyopaque, arg: ?*anyopaque) c_int {
    if (ptr) |p| {
        const obj: *PyObject = @ptrCast(@alignCast(p));
        const visit: visitproc = @ptrCast(@alignCast(visit_ptr.?));
        return visit.?(obj, arg);
    }
    return 0;
}

pub fn verify_gc_coverage(comptime T: type, comptime excluded: []const []const u8) void {
    const info = @typeInfo(T);
    const Child = if (info == .pointer) info.pointer.child else T;

    inline for (comptime std.meta.fieldNames(Child)) |field_name| {
        if (comptime std.mem.eql(u8, field_name, "ob_base")) continue;

        var is_excluded = false;
        inline for (excluded) |ex| {
            if (comptime std.mem.eql(u8, field_name, ex)) {
                is_excluded = true;
            }
        }
        if (is_excluded) continue;

        const FieldType = @TypeOf(@field(@as(Child, undefined), field_name));
        switch (@typeInfo(FieldType)) {
            .pointer => |p_info| {
                const p_child = p_info.child;
                if (p_child == Python.PyObject) continue;
                if (@typeInfo(p_child) == .@"struct" and @hasField(p_child, "ob_base")) continue;

                @compileError("Field '" ++ field_name ++ "' in " ++ @typeName(T) ++ " is a pointer but not identified as PyObject-compatible. Add to excluded list if it doesn't hold Python references.");
            },
            .optional => |o_info| {
                const o_child = o_info.child;
                if (@typeInfo(o_child) == .pointer) {
                    const p_child = @typeInfo(o_child).pointer.child;
                    if (p_child == Python.PyObject) continue;
                    if (@typeInfo(p_child) == .@"struct" and @hasField(p_child, "ob_base")) continue;

                    @compileError("Field '" ++ field_name ++ "' in " ++ @typeName(T) ++ " is an optional pointer but not identified as PyObject-compatible. Add to excluded list if it doesn't hold Python references.");
                }
            },
            else => {
                // not a PyObject-compatible type, nothing to check
            },
        }
    }
}

pub inline fn parse_vector_call_kwargs(knames: ?*Python.PyObject, args_ptr: [*]?*Python.PyObject, comptime names: []const []const u8, py_objects: []const *?*Python.PyObject) !void {
    const len = names.len;
    if (len != py_objects.len) {
        return error.InvalidLength;
    }

    var _py_objects: [len]?*Python.PyObject = @splat(null);

    if (knames) |kwargs| {
        const kwargs_len = Python.PyTuple_Size(kwargs);
        // BUG-349: `PyTuple_Size` returns -1 on error. The negative check
        // must run BEFORE the `@intCast` to `usize` — casting -1 panics in
        // Debug/ReleaseSafe and slices out-of-bounds memory in ReleaseFast
        // (Architectural Mandate #1: no panics in the IO path).
        if (kwargs_len < 0) {
            return error.PythonError;
        }
        const args = args_ptr[0..@as(usize, @intCast(kwargs_len))];
        if (kwargs_len <= len) {
            loop: for (args, 0..) |arg, i| {
                const key = Python.PyTuple_GetItem(kwargs, @intCast(i)) orelse return error.PythonError;
                inline for (names, &_py_objects, 0..) |name, *obj, slot_idx| {
                    if (Python.PyUnicode_CompareWithASCIIString(key, @ptrCast(name)) == 0) {
                        // BUG-480: Reject duplicate keyword or positional+keyword
                        // collisions instead of silently overwriting a prefilled
                        // owned reference without releasing it.
                        if (obj.* != null or py_objects[slot_idx].* != null) {
                            raise_keyword_type_error("got multiple values for argument '{s}'", key);
                            return error.PythonError;
                        }
                        obj.* = arg.?;
                        continue :loop;
                    }
                }

                Python.raise_python_value_error("Invalid keyword argument\x00");
                return error.PythonError;
            }
        } else if (kwargs_len > len) {
            Python.raise_python_value_error("Too many keyword arguments\x00");
            return error.PythonError;
        }
    }

    for (py_objects, &_py_objects) |py_obj, py_obj2| {
        if (py_obj2) |v| {
            py_obj.* = py_newref(v);
        }
    }
}

/// Merge positional arguments and keyword values into a fixed slot array.
///
/// CPython's `METH_FASTCALL | METH_KEYWORDS` vectorcall layout stores the
/// keyword values immediately after the positional arguments, with `knames`
/// holding the matching names tuple. Slots are filled positionally first,
/// then by keyword; unknown keywords and arguments passed both positionally
/// and by keyword raise `TypeError` exactly like CPython. Values stay
/// borrowed references, matching the positional path.
pub inline fn merge_vector_call_args(
    args: []const ?*Python.PyObject,
    knames: ?*Python.PyObject,
    comptime names: []const []const u8,
    out: *[names.len]?*Python.PyObject,
) !void {
    out.* = @splat(null);

    const positional_len = @min(args.len, names.len);
    for (args[0..positional_len], 0..) |arg, i| {
        out[i] = arg;
    }

    if (knames) |kwargs| {
        const kwargs_len = Python.PyTuple_Size(kwargs);
        if (kwargs_len < 0) return error.PythonError;

        const values = args.ptr[args.len..][0..@as(usize, @intCast(kwargs_len))];
        loop: for (values, 0..) |value, i| {
            const key = Python.PyTuple_GetItem(kwargs, @intCast(i)) orelse return error.PythonError;
            inline for (names, out) |name, *slot| {
                if (Python.PyUnicode_CompareWithASCIIString(key, @ptrCast(name)) == 0) {
                    if (slot.* != null) {
                        raise_keyword_type_error("got multiple values for argument '{s}'", key);
                        return error.PythonError;
                    }
                    slot.* = value;
                    continue :loop;
                }
            }

            raise_keyword_type_error("unexpected keyword argument '{s}'", key);
            return error.PythonError;
        }
    }
}

fn raise_keyword_type_error(comptime format: []const u8, key: *Python.PyObject) void {
    var buf: [256]u8 = undefined;
    var name_len: Python.Py_ssize_t = 0;
    const name_ptr = Python.PyUnicode_AsUTF8AndSize(key, &name_len) orelse {
        raise_python_type_error("invalid keyword argument");
        return;
    };
    const message = std.fmt.bufPrintSentinel(&buf, format, .{name_ptr[0..@intCast(name_len)]}, 0) catch {
        raise_python_type_error("invalid keyword argument");
        return;
    };
    raise_python_type_error(message);
}

pub inline fn raise_python_error(exception: *Python.PyObject, message: ?[:0]const u8) void {
    if (message) |msg| {
        Python.PyErr_SetString(exception, @ptrCast(msg));
    } else {
        Python.PyErr_SetNone(exception);
    }
}

pub inline fn raise_python_value_error(message: ?[:0]const u8) void {
    raise_python_error(Python.PyExc_ValueError.?, message);
}

pub inline fn raise_python_type_error(message: ?[:0]const u8) void {
    raise_python_error(Python.PyExc_TypeError.?, message);
}

pub inline fn raise_python_runtime_error(message: ?[:0]const u8) void {
    raise_python_error(Python.PyExc_RuntimeError.?, message);
}

pub inline fn initialize_object_fields(object: anytype, comptime exclude_fields: []const []const u8) void {
    const Child = @typeInfo(@TypeOf(object)).pointer.child;
    loop: inline for (comptime std.meta.fieldNames(Child)) |field_name| {
        inline for (exclude_fields) |exclude_field| {
            if (comptime std.mem.eql(u8, field_name, exclude_field)) {
                continue :loop;
            }
        }

        const FieldType = @TypeOf(@field(@as(Child, undefined), field_name));
        @field(object, field_name) = comptime std.mem.zeroes(FieldType);
    }
}

pub fn deinitialize_object_fields(object: anytype, comptime exclude_fields: []const []const u8) void {
    const Child = @typeInfo(@TypeOf(object)).pointer.child;
    loop: inline for (comptime std.meta.fieldNames(Child)) |field_name| {
        if (comptime std.mem.eql(u8, field_name, "ob_base")) {
            continue;
        }

        inline for (exclude_fields) |exclude_field| {
            if (comptime std.mem.eql(u8, field_name, exclude_field)) {
                continue :loop;
            }
        }

        const FieldType = @TypeOf(@field(@as(Child, undefined), field_name));
        switch (@typeInfo(FieldType)) {
            .optional => |data| {
                switch (@typeInfo(data.child)) {
                    .pointer => |data2| {
                        if (data2.child == Python.PyObject) {
                            py_decref_and_set_null(&@field(object, field_name));
                        } else if (@typeInfo(data2.child) == .@"struct") {
                            if (@hasField(data2.child, "ob_base")) {
                                if (@field(object, field_name)) |ptr| {
                                    @field(object, field_name) = null;
                                    py_decref(@ptrCast(ptr));
                                }
                            } else {
                                if (@field(object, field_name)) |ptr| {
                                    deinitialize_object_fields(ptr, exclude_fields);
                                }
                            }
                        }
                    },
                    else => {
                        // non-pointer optional child type, nothing to deinitialize
                    },
                }
            },
            .pointer => |data| {
                if (data.child == Python.PyObject) {
                    const obj = @field(object, field_name);
                    @field(object, field_name) = undefined;
                    py_decref(obj);
                } else if (@typeInfo(data.child) == .@"struct") {
                    if (@hasField(data.child, "ob_base")) {
                        py_decref(@ptrCast(@field(object, field_name)));
                        continue :loop;
                    }
                    deinitialize_object_fields(@field(object, field_name), exclude_fields);
                }
            },
            .@"struct" => {
                deinitialize_object_fields(&@field(object, field_name), exclude_fields);
            },
            else => {
                // non-pointer/non-struct field type, nothing to deinitialize
            },
        }
    }
}

pub const PyThreadState = opaque {};
pub extern fn PyEval_SaveThread() ?*PyThreadState;
pub extern fn PyEval_RestoreThread(?*PyThreadState) void;

pub extern fn PySet_Add(set: ?*PyObject, key: ?*PyObject) c_int;
pub extern fn PySet_Discard(set: ?*PyObject, key: ?*PyObject) c_int;

pub extern fn PyDict_SetItem(dict: ?*PyObject, key: ?*PyObject, val: ?*PyObject) c_int;
pub extern fn PyDict_GetItemWithError(dict: ?*PyObject, key: ?*PyObject) ?*PyObject;
pub extern fn PyDict_DelItem(dict: ?*PyObject, key: ?*PyObject) c_int;

pub extern fn PyObject_VisitManagedDict(obj: ?*PyObject, visit: visitproc, arg: ?*anyopaque) c_int;
pub extern fn PyObject_ClearManagedDict(obj: ?*PyObject) void;

pub export fn _Py_atomic_load_uint64_relaxed(obj: *const u64) callconv(.c) u64 {
    return @atomicLoad(u64, obj, .monotonic);
}

pub export fn _Py_atomic_load_uint32_relaxed(obj: *const u32) callconv(.c) u32 {
    return @atomicLoad(u32, obj, .monotonic);
}

test "BUG-206: deinitialize_object_fields handles optional pointers to structs with ob_base" {
    const DummyPyStruct = extern struct {
        ob_base: Python.PyObject,
        val: i32,
    };
    const TestHolder = struct {
        dummy: ?*DummyPyStruct = null,
    };
    var holder: TestHolder = .{ .dummy = null };
    deinitialize_object_fields(&holder, &.{});
    try std.testing.expect(holder.dummy == null);
}

test "BUG-349: parse_vector_call_kwargs checks PyTuple_Size error before usize cast" {
    // Initialize the CPython runtime so real PyObjects can be created.
    if (Python._c.Py_IsInitialized() == 0) {
        _ = Python._c.Py_Initialize();
    }

    // A non-tuple object makes `PyTuple_Size` return -1 (with SystemError
    // set). Pre-fix, `parse_vector_call_kwargs` executed
    // `@intCast(-1)` to `usize` before the `< 0` check — a panic in
    // Debug/ReleaseSafe and an out-of-bounds slice in ReleaseFast.
    const not_a_tuple = Python.PyLong_FromLong(7) orelse return error.PythonError;
    defer Python.py_decref(not_a_tuple);
    Python.PyErr_Clear();

    var slot_a: ?*Python.PyObject = null;
    var slot_b: ?*Python.PyObject = null;
    var args: [1]?*Python.PyObject = .{null};

    const result = parse_vector_call_kwargs(
        not_a_tuple,
        &args,
        &.{ "a", "b" },
        &.{ &slot_a, &slot_b },
    );

    try std.testing.expectError(error.PythonError, result);
    // The error path must not have populated any slots.
    try std.testing.expect(slot_a == null);
    try std.testing.expect(slot_b == null);
    Python.PyErr_Clear();
}

test "BUG-349: parse_vector_call_kwargs still parses valid keyword tuples" {
    // Guard the reordered logic against regressions: a valid single-keyword
    // tuple must still be matched into the right slot. Note the convention:
    // `knames` carries the key names and values sit at `args_ptr[0..n]`.
    if (Python._c.Py_IsInitialized() == 0) {
        _ = Python._c.Py_Initialize();
    }

    const value = Python.PyUnicode_FromString("kw-value\x00") orelse return error.PythonError;
    defer Python.py_decref(value);
    const key_name = Python.PyUnicode_FromString("b\x00") orelse return error.PythonError;
    defer Python.py_decref(key_name);
    const knames = Python._c.PyTuple_Pack(1, key_name) orelse return error.PythonError;
    defer Python.py_decref(knames);

    var slot_a: ?*Python.PyObject = null;
    var slot_b: ?*Python.PyObject = null;
    var args: [2]?*Python.PyObject = .{ value, null };

    try parse_vector_call_kwargs(
        knames,
        &args,
        &.{ "a", "b" },
        &.{ &slot_a, &slot_b },
    );

    try std.testing.expect(slot_a == null);
    try std.testing.expect(slot_b == value);
    Python.py_decref(slot_b.?);
    Python.PyErr_Clear();
}

test "BUG-480: parse_vector_call_kwargs rejects prefilled slot collision without leaking" {
    if (Python._c.Py_IsInitialized() == 0) {
        _ = Python._c.Py_Initialize();
    }

    const pos_val = Python.PyUnicode_FromString("pos-host\x00") orelse return error.PythonError;
    defer Python.py_decref(pos_val);
    const kw_val = Python.PyUnicode_FromString("kw-host\x00") orelse return error.PythonError;
    defer Python.py_decref(kw_val);
    const key_name = Python.PyUnicode_FromString("host\x00") orelse return error.PythonError;
    defer Python.py_decref(key_name);
    const knames = Python._c.PyTuple_Pack(1, key_name) orelse return error.PythonError;
    defer Python.py_decref(knames);

    var slot_host: ?*Python.PyObject = Python.py_newref(pos_val);
    defer Python.py_xdecref(slot_host);
    var slot_port: ?*Python.PyObject = null;
    var args: [2]?*Python.PyObject = .{ kw_val, null };

    const result = parse_vector_call_kwargs(
        knames,
        &args,
        &.{ "host\x00", "port\x00" },
        &.{ &slot_host, &slot_port },
    );

    try std.testing.expectError(error.PythonError, result);
    // Must raise TypeError and leave the prefilled slot untouched so caller's
    // errdefer/defer releases the exact original owned reference.
    try std.testing.expect(Python.PyErr_Occurred() != null);
    try std.testing.expect(Python._c.PyErr_ExceptionMatches(Python.PyExc_TypeError) != 0);
    try std.testing.expect(slot_host == pos_val);
    try std.testing.expect(slot_port == null);
    Python.PyErr_Clear();
}

const Python = @This();
