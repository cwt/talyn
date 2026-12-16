const std = @import("std");
const python_c = @import("python_c");
const PyObject = *python_c.PyObject;
const address_mod = @import("address.zig");
const Address = address_mod.Address;
const utils = @import("main.zig");

pub const PseudoSocketObject = extern struct {
    ob_base: python_c.PyObject,
    fd: std.posix.fd_t,
    family: i32,
    type: i32,
    proto: i32,

    /// BUG-291: close() must be idempotent like the stdlib socket - a
    /// second close used to close whatever fd number now occupies the
    /// slot.
    closed: bool = false,
};

fn pseudosocket_fileno(self: ?*PseudoSocketObject, _: ?PyObject) callconv(.c) ?PyObject {
    return python_c.PyLong_FromLong(self.?.fd);
}

/// Convert a `getsockname`/`getpeername` result into the Python object
/// asyncio expects: a str for AF_UNIX paths, a tuple for INET/INET6.
fn sockaddr_to_py_object(addr: *const std.posix.sockaddr.storage, addrlen: std.posix.socklen_t) ?PyObject {
    if (addr.family == std.posix.AF.UNIX) {
        const path_off = @offsetOf(std.posix.sockaddr.un, "path");
        if (addrlen <= path_off) {
            return python_c.PyUnicode_FromStringAndSize("", 0);
        }
        const un: *const std.posix.sockaddr.un = @ptrCast(addr);
        // BUG-287: sun_path is NOT guaranteed NUL-terminated (a fully
        // filled 108-byte path has no terminator), and Linux abstract
        // namespace sockets begin with a NUL byte and carry their length
        // solely via addrlen. Bound every read by addrlen.
        const avail: usize = @min(addrlen - path_off, un.path.len);
        const raw = un.path[0..avail];
        if (raw.len > 0 and raw[0] == 0) {
            // Abstract namespace: report the exact bytes incl. leading NUL.
            return python_c.PyUnicode_FromStringAndSize(raw.ptr, @intCast(raw.len));
        }
        const zlen = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
        return python_c.PyUnicode_FromStringAndSize(raw.ptr, @intCast(zlen));
    }

    return Address.toPyAddr(Address.initPosix(@ptrCast(addr))) catch {
        python_c.raise_python_runtime_error("Failed to convert address\x00");
        return null;
    };
}

fn raise_os_error(err_code: std.os.linux.E, msg: [:0]const u8) void {
    const exc = python_c.PyObject_CallFunction(
        python_c.PyExc_OSError,
        "is\x00",
        @as(c_int, @intCast(@intFromEnum(err_code))),
        msg.ptr,
    ) orelse return;
    python_c.PyErr_SetRaisedException(exc);
}

fn pseudosocket_getsockname(self: ?*PseudoSocketObject, _: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    if (instance.closed or instance.fd < 0) {
        raise_os_error(.BADF, "Bad file descriptor\x00");
        return null;
    }
    var addr: std.posix.sockaddr.storage = undefined;
    var addrlen: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);

    const rc = std.os.linux.getsockname(instance.fd, @ptrCast(&addr), &addrlen);
    // BUG-326: std.posix.errno is the libc-style decoder (rc == -1 plus the
    // C errno TLS) and mis-decodes raw syscall returns - any error other
    // than -1 read as SUCCESS and this returned a garbage address. Use the
    // raw-syscall decoder instead.
    const err = utils.getSyscallErrno(rc);
    if (err != .SUCCESS) {
        raise_os_error(err, "getsockname failed\x00");
        return null;
    }

    return sockaddr_to_py_object(&addr, addrlen);
}

fn pseudosocket_getpeername(self: ?*PseudoSocketObject, _: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    if (instance.closed or instance.fd < 0) {
        raise_os_error(.BADF, "Bad file descriptor\x00");
        return null;
    }
    var addr: std.posix.sockaddr.storage = undefined;
    var addrlen: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);

    // BUG-463: std.posix.getpeername maps EBADF/EFAULT/EINVAL to unreachable.
    // Use raw syscall + utils.getSyscallErrno to guarantee panic-free IO errors.
    const rc = std.os.linux.getpeername(instance.fd, @ptrCast(&addr), &addrlen);
    const err = utils.getSyscallErrno(rc);
    if (err != .SUCCESS) {
        raise_os_error(err, "getpeername failed\x00");
        return null;
    }

    return sockaddr_to_py_object(&addr, addrlen);
}

fn pseudosocket_setblocking(self: ?*PseudoSocketObject, _: ?PyObject) callconv(.c) ?PyObject {
    _ = self;
    return python_c.get_py_none();
}

/// BUG-427/447: transport-owned teardown for a pseudo-socket that owns a
/// dup of the transport fd — close the dup'd descriptor and mark the object
/// closed so a later app close() is a no-op and can never target a reused
/// descriptor number. Shared by pseudosocket_close (app side) and the
/// transport teardown paths.
pub fn invalidate_and_close(self: *PseudoSocketObject) void {
    if (!self.closed) {
        self.closed = true;
        if (self.fd >= 0) {
            _ = std.os.linux.close(self.fd);
            self.fd = -1;
        }
    }
}

fn pseudosocket_close(self: ?*PseudoSocketObject, _: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    // BUG-291: idempotent; mirror stdlib socket semantics.
    invalidate_and_close(instance);
    return python_c.get_py_none();
}

/// Apply a socket option by operating on the raw file descriptor. Libraries
/// such as aiohttp call sock.setsockopt(IPPROTO_TCP, TCP_NODELAY, ...) during
/// connection setup, which the previous no-op-free PseudoSocket did not
/// support. The option value may be an int or a bytes/bytearray buffer.
fn pseudosocket_setsockopt(self: ?*PseudoSocketObject, args: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    if (args == null) {
        python_c.raise_python_type_error("setsockopt() missing required arguments\x00");
        return null;
    }
    // Parse (level, optname, value) where value is int or buffer.
    const arg_tuple: *python_c.PyObject = @ptrCast(@constCast(args));
    if (python_c.PyTuple_Size(arg_tuple) < 3) {
        python_c.raise_python_type_error("setsockopt() requires (level, optname, value)\x00");
        return null;
    }
    const raw_level = python_c.PyLong_AsLong(python_c.PyTuple_GetItem(arg_tuple, 0));
    if (python_c.PyErr_Occurred() != null) return null;
    const raw_optname = python_c.PyLong_AsLong(python_c.PyTuple_GetItem(arg_tuple, 1));
    if (python_c.PyErr_Occurred() != null) return null;
    if (raw_level < 0 or raw_optname < 0) {
        python_c.raise_python_value_error("setsockopt() invalid level/optname\x00");
        return null;
    }
    // BUG-324: unchecked @intCast panicked (Debug/ReleaseSafe) or silently
    // truncated (ReleaseFast) for out-of-range values; raise ValueError
    // instead.
    const level: i32 = std.math.cast(i32, raw_level) orelse {
        python_c.raise_python_value_error("setsockopt() level out of range\x00");
        return null;
    };
    const optname: u32 = std.math.cast(u32, raw_optname) orelse {
        python_c.raise_python_value_error("setsockopt() optname out of range\x00");
        return null;
    };
    const value_obj = python_c.PyTuple_GetItem(arg_tuple, 2);
    // Value may be an int or a bytes/bytearray buffer. Try int first;
    // if it is not a convertible integer, fall back to a bytes buffer.
    const long_val = python_c.PyLong_AsLong(value_obj);
    if (python_c.PyErr_Occurred() == null) {
        // BUG-324: unchecked narrowing (see above).
        const value: c_int = std.math.cast(c_int, long_val) orelse {
            python_c.raise_python_value_error("setsockopt() value out of range\x00");
            return null;
        };
        if (instance.closed or instance.fd < 0) {
            raise_os_error(.BADF, "Bad file descriptor\x00");
            return null;
        }
        // BUG-463: std.posix.setsockopt maps EBADF/ENOTSOCK/EINVAL/EFAULT to
        // unreachable. Use raw syscall + utils.getSyscallErrno instead.
        const val_bytes = std.mem.asBytes(&value);
        const rc = std.os.linux.setsockopt(instance.fd, level, optname, val_bytes.ptr, @intCast(val_bytes.len));
        const err = utils.getSyscallErrno(rc);
        if (err != .SUCCESS) {
            raise_os_error(err, "setsockopt() failed\x00");
            return null;
        }
        return python_c.get_py_none();
    }
    _ = python_c.PyErr_Clear();
    if (python_c.PyBytes_Check(value_obj) != 0) {
        if (instance.closed or instance.fd < 0) {
            raise_os_error(.BADF, "Bad file descriptor\x00");
            return null;
        }
        const buf_ptr: [*]const u8 = @ptrCast(python_c.PyBytes_AsString(value_obj));
        const buf_len_signed = python_c.PyBytes_Size(value_obj);
        if (buf_len_signed < 0) return null;
        const buf_len: std.posix.socklen_t = std.math.cast(std.posix.socklen_t, buf_len_signed) orelse {
            python_c.raise_python_value_error("setsockopt() buffer too large\x00");
            return null;
        };
        const rc = std.os.linux.setsockopt(instance.fd, level, optname, buf_ptr, buf_len);
        const err = utils.getSyscallErrno(rc);
        if (err != .SUCCESS) {
            raise_os_error(err, "setsockopt() failed\x00");
            return null;
        }
        return python_c.get_py_none();
    }
    python_c.raise_python_type_error("setsockopt() value must be int or bytes\x00");
    return null;
}

fn pseudosocket_getsockopt(self: ?*PseudoSocketObject, args: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    const arg_tuple: *python_c.PyObject = @ptrCast(@constCast(args));
    const argc = if (args != null) python_c.PyTuple_Size(arg_tuple) else 0;
    if (argc < 2 or argc > 3) {
        python_c.raise_python_type_error("getsockopt() requires (level, optname[, buflen])\x00");
        return null;
    }
    const raw_level = python_c.PyLong_AsLong(python_c.PyTuple_GetItem(arg_tuple, 0));
    if (python_c.PyErr_Occurred() != null) return null;
    const raw_optname = python_c.PyLong_AsLong(python_c.PyTuple_GetItem(arg_tuple, 1));
    if (python_c.PyErr_Occurred() != null) return null;
    if (raw_level < 0 or raw_optname < 0) {
        python_c.raise_python_value_error("getsockopt() invalid level/optname\x00");
        return null;
    }
    // BUG-361: unchecked narrowing panicked (Debug/ReleaseSafe) or
    // silently truncated (ReleaseFast) for out-of-range values; raise
    // ValueError instead (mirrors the setsockopt fix above).
    const level: i32 = std.math.cast(i32, raw_level) orelse {
        python_c.raise_python_value_error("getsockopt() level out of range\x00");
        return null;
    };
    const optname: u32 = std.math.cast(u32, raw_optname) orelse {
        python_c.raise_python_value_error("getsockopt() optname out of range\x00");
        return null;
    };
    var buf: [1024]u8 = undefined;
    var buflen: std.c.socklen_t = 256;
    // BUG-437: CPython contract — `getsockopt(level, optname)` (or explicit
    // `buflen == 0`) returns an int; `getsockopt(level, optname, buflen)` with
    // `0 < buflen <= 1024` returns a bytes object; out-of-range `buflen`
    // raises OSError("getsockopt buflen out of range") instead of silently
    // clamping back to 256.
    var return_bytes = false;
    if (argc >= 3) {
        const bl = python_c.PyLong_AsLong(python_c.PyTuple_GetItem(arg_tuple, 2));
        if (python_c.PyErr_Occurred() != null) return null;
        if (bl < 0 or bl > @as(c_long, @intCast(buf.len))) {
            python_c.raise_python_error(python_c.PyExc_OSError.?, "getsockopt buflen out of range\x00");
            return null;
        }
        if (bl > 0) {
            buflen = @intCast(bl);
            return_bytes = true;
        }
    }
    if (instance.closed or instance.fd < 0) {
        raise_os_error(.BADF, "Bad file descriptor\x00");
        return null;
    }
    const rc = std.os.linux.getsockopt(instance.fd, level, optname, &buf, &buflen);
    const err = utils.getSyscallErrno(rc);
    if (err != .SUCCESS) {
        raise_os_error(err, "getsockopt() failed\x00");
        return null;
    }
    // If no non-zero buflen argument was supplied and the option fits in a
    // single integer (typical for flags like TCP_NODELAY), return it as an
    // int; otherwise return the raw bytes.
    if (!return_bytes and buflen == 4) {
        const int_val: i32 = @bitCast(buf[0..4].*);
        return python_c.PyLong_FromLong(@intCast(int_val));
    }
    return python_c.PyBytes_FromStringAndSize(@ptrCast(&buf), @intCast(buflen));
}

fn pseudosocket_settimeout(self: ?*PseudoSocketObject, args: ?PyObject) callconv(.c) ?PyObject {
    // Talyn manages timeouts at the loop level; accept the call for API
    // compatibility and return None.
    _ = self;
    _ = args;
    return python_c.get_py_none();
}

fn pseudosocket_gettimeout(self: ?*PseudoSocketObject, _: ?PyObject) callconv(.c) ?PyObject {
    _ = self;
    return python_c.get_py_none();
}

fn pseudosocket_getblocking(self: ?*PseudoSocketObject, _: ?PyObject) callconv(.c) ?PyObject {
    _ = self;
    return python_c.PyBool_FromLong(1);
}

fn pseudosocket_dup(self: ?*PseudoSocketObject, _: ?PyObject) callconv(.c) ?PyObject {
    const instance = self.?;
    if (instance.closed or instance.fd < 0) {
        raise_os_error(.BADF, "Bad file descriptor\x00");
        return null;
    }
    const new_fd = std.os.linux.dup(instance.fd);
    const err = utils.getSyscallErrno(new_fd);
    if (err != .SUCCESS) {
        raise_os_error(err, "dup() failed\x00");
        return null;
    }
    const fd: std.posix.fd_t = @intCast(new_fd);
    return @ptrCast(fast_new_pseudosocket(fd, instance.family, instance.type, instance.proto) catch {
        _ = std.os.linux.close(fd);
        python_c.raise_python_value_error("dup() failed\x00");
        return null;
    });
}

fn pseudosocket_set_inheritable(self: ?*PseudoSocketObject, args: ?PyObject) callconv(.c) ?PyObject {
    _ = self;
    _ = args;
    return python_c.get_py_none();
}

fn pseudosocket_get_family(self: ?*PseudoSocketObject, _: ?*anyopaque) callconv(.c) ?PyObject {
    return python_c.PyLong_FromLong(self.?.family);
}

fn pseudosocket_get_type(self: ?*PseudoSocketObject, _: ?*anyopaque) callconv(.c) ?PyObject {
    return python_c.PyLong_FromLong(self.?.type);
}

fn pseudosocket_get_proto(self: ?*PseudoSocketObject, _: ?*anyopaque) callconv(.c) ?PyObject {
    return python_c.PyLong_FromLong(self.?.proto);
}

const PseudoSocketMethods = [_]python_c.PyMethodDef{ .{ .ml_name = "fileno\x00", .ml_meth = @ptrCast(&pseudosocket_fileno), .ml_flags = python_c.METH_NOARGS, .ml_doc = "Return the file descriptor\x00" }, .{ .ml_name = "getsockname\x00", .ml_meth = @ptrCast(&pseudosocket_getsockname), .ml_flags = python_c.METH_NOARGS, .ml_doc = "Return the socket name\x00" }, .{ .ml_name = "getpeername\x00", .ml_meth = @ptrCast(&pseudosocket_getpeername), .ml_flags = python_c.METH_NOARGS, .ml_doc = "Return the peer name\x00" }, .{ .ml_name = "setblocking\x00", .ml_meth = @ptrCast(&pseudosocket_setblocking), .ml_flags = python_c.METH_O, .ml_doc = "Set blocking mode (no-op)\x00" }, .{ .ml_name = "close\x00", .ml_meth = @ptrCast(&pseudosocket_close), .ml_flags = python_c.METH_NOARGS, .ml_doc = "Close the socket\x00" }, .{ .ml_name = "setsockopt\x00", .ml_meth = @ptrCast(&pseudosocket_setsockopt), .ml_flags = python_c.METH_VARARGS, .ml_doc = "Set a socket option\x00" }, .{ .ml_name = "getsockopt\x00", .ml_meth = @ptrCast(&pseudosocket_getsockopt), .ml_flags = python_c.METH_VARARGS, .ml_doc = "Get a socket option\x00" }, .{ .ml_name = "settimeout\x00", .ml_meth = @ptrCast(&pseudosocket_settimeout), .ml_flags = python_c.METH_O, .ml_doc = "Set timeout (no-op)\x00" }, .{ .ml_name = "gettimeout\x00", .ml_meth = @ptrCast(&pseudosocket_gettimeout), .ml_flags = python_c.METH_NOARGS, .ml_doc = "Return timeout (None)\x00" }, .{ .ml_name = "getblocking\x00", .ml_meth = @ptrCast(&pseudosocket_getblocking), .ml_flags = python_c.METH_NOARGS, .ml_doc = "Return blocking mode\x00" }, .{ .ml_name = "dup\x00", .ml_meth = @ptrCast(&pseudosocket_dup), .ml_flags = python_c.METH_NOARGS, .ml_doc = "Duplicate the socket\x00" }, .{ .ml_name = "set_inheritable\x00", .ml_meth = @ptrCast(&pseudosocket_set_inheritable), .ml_flags = python_c.METH_O, .ml_doc = "Set inheritable flag (no-op)\x00" }, .{ .ml_name = null, .ml_meth = null, .ml_flags = 0, .ml_doc = null } };

const PseudoSocketGetSet = [_]python_c.PyGetSetDef{ .{ .name = "family\x00", .get = @ptrCast(&pseudosocket_get_family), .set = null, .doc = "Socket family\x00", .closure = null }, .{ .name = "type\x00", .get = @ptrCast(&pseudosocket_get_type), .set = null, .doc = "Socket type\x00", .closure = null }, .{ .name = "proto\x00", .get = @ptrCast(&pseudosocket_get_proto), .set = null, .doc = "Socket protocol\x00", .closure = null }, .{ .name = null, .get = null, .set = null, .doc = null, .closure = null } };

fn pseudosocket_dealloc(self: ?*PseudoSocketObject) callconv(.c) void {
    const instance = self.?;
    invalidate_and_close(instance);
    const @"type" = python_c.get_type(@ptrCast(instance)) orelse return;
    @"type".tp_free.?(@ptrCast(instance));
}

pub var PseudoSocketType = python_c.PyTypeObject{
    .tp_name = "talyn.PseudoSocket\x00",
    .tp_basicsize = @sizeOf(PseudoSocketObject),
    .tp_flags = python_c.Py_TPFLAGS_DEFAULT,
    .tp_dealloc = @ptrCast(&pseudosocket_dealloc),
    .tp_methods = @constCast(&PseudoSocketMethods),
    .tp_getset = @constCast(&PseudoSocketGetSet),
};

pub fn fast_new_pseudosocket(fd: std.posix.fd_t, family: i32, socket_type: i32, proto: i32) !*PseudoSocketObject {
    if (python_c.PyType_Ready(&PseudoSocketType) < 0) return error.PythonError;
    const instance: *PseudoSocketObject = @ptrCast(PseudoSocketType.tp_alloc.?(&PseudoSocketType, 0) orelse return error.PythonError);
    instance.fd = fd;
    instance.family = family;
    instance.type = socket_type;
    instance.proto = proto;
    instance.closed = false;
    return instance;
}
