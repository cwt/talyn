const std = @import("std");

const python_c = @import("python_c");
const PyObject = *python_c.PyObject;

const utils = @import("utils");
const CallbackManager = @import("callback_manager");

const Loop = @import("../../../main.zig");
const LoopObject = Loop.Python.LoopObject;
const Future = @import("../../../../future/main.zig");
const FutureObject = Future.Python.FutureObject;
const Stream = @import("../../../../transports/stream/main.zig");
const StreamServer = @import("../../../../transports/streamserver/main.zig");

const set_future_exception = Future.Python.Result.set_future_exception;

inline fn get_string_slice(py_obj: PyObject) ![]const u8 {
    var c_size: python_c.Py_ssize_t = 0;
    const ptr = python_c.PyUnicode_AsUTF8AndSize(py_obj, &c_size) orelse return error.PythonError;
    const size: usize = @intCast(c_size);
    return ptr[0..size];
}

// ============================================================
// create_unix_connection
// ============================================================

const UnixConnectData = struct {
    future: *FutureObject,
    loop: *LoopObject,
    protocol_factory: PyObject,
    allocator: std.mem.Allocator,
    addr: std.posix.sockaddr.un,
    socket_fd: std.posix.fd_t = -1,
    python_payload: CallbackManager.PythonPayload = .{},

    comptime {
        python_c.verify_gc_coverage(@This(), &.{ "allocator", "python_payload" });
    }

    pub fn traverse(ptr: ?*anyopaque, visit_ptr: ?*anyopaque, arg: ?*anyopaque) c_int {
        const visit: python_c.visitproc = @ptrCast(@alignCast(visit_ptr));
        if (ptr) |p| {
            const self: *UnixConnectData = @ptrCast(@alignCast(p));
            var ret = visit.?(@ptrCast(self.future), arg);
            if (ret != 0) return ret;
            ret = visit.?(@ptrCast(self.loop), arg);
            if (ret != 0) return ret;
            ret = visit.?(self.protocol_factory, arg);
            if (ret != 0) return ret;
        }
        return 0;
    }
};

fn unix_connect_callback(data: *const CallbackManager.CallbackData) !void {
    const ucd: *UnixConnectData = @ptrCast(@alignCast(data.user_data.?));
    const allocator = ucd.allocator;

    defer {
        if (ucd.socket_fd >= 0) {
            _ = std.os.linux.close(ucd.socket_fd);
        }
        python_c.py_decref(ucd.protocol_factory);
        python_c.py_decref(@ptrCast(ucd.future));
        python_c.py_decref(@ptrCast(ucd.loop));
        allocator.destroy(ucd);
    }

    if (data.cancelled()) {
        python_c.raise_python_runtime_error("Unix connection cancelled");
        return set_future_exception(error.PythonError, ucd.future);
    }

    const io_uring_res = data.io_uring_res();
    const io_uring_err = data.io_uring_err();

    if (io_uring_err != .SUCCESS or io_uring_res < 0) {
        const errno_val = if (io_uring_res < 0) -io_uring_res else @intFromEnum(io_uring_err);
        const exc = python_c.PyObject_CallFunction(python_c.PyExc_OSError, "is\x00", @as(c_int, @intCast(errno_val)), "Connect call failed\x00") orelse return set_future_exception(error.PythonError, ucd.future);
        defer python_c.py_decref(exc);

        const future_data = utils.get_data_ptr(Future, ucd.future);
        try Future.Python.Result.future_fast_set_exception(ucd.future, future_data, exc);
        return;
    }

    const fd = ucd.socket_fd;
    ucd.socket_fd = -1; // Ownership transferred to transport
    // BUG-284: on any failure below, the half-built transport never took
    // the fd - close it here or it leaks forever.
    var fd_consumed = false;
    defer {
        if (!fd_consumed) _ = std.os.linux.close(fd);
    }

    const protocol = python_c.PyObject_CallNoArgs(ucd.protocol_factory) orelse return set_future_exception(error.PythonError, ucd.future);
    defer python_c.py_decref(protocol);

    const transport = Stream.Constructors.new_stream_transport(protocol, @ptrCast(ucd.loop), fd, false) catch |err| {
        return set_future_exception(err, ucd.future);
    };
    fd_consumed = true;
    defer python_c.py_decref(@ptrCast(transport));

    const connection_made = python_c.PyObject_GetAttrString(protocol, "connection_made\x00") orelse return set_future_exception(error.PythonError, ucd.future);
    defer python_c.py_decref(connection_made);

    const ret = python_c.PyObject_CallOneArg(connection_made, @ptrCast(transport)) orelse return set_future_exception(error.PythonError, ucd.future);
    python_c.py_decref(ret);

    const result_tuple = python_c.PyTuple_Pack(2, @as(PyObject, @ptrCast(transport)), protocol) orelse return set_future_exception(error.PythonError, ucd.future);
    defer python_c.py_decref(result_tuple);

    const future_data = utils.get_data_ptr(Future, ucd.future);
    try Future.Python.Result.future_fast_set_result(future_data, result_tuple);
}

inline fn z_loop_create_unix_connection(self: *LoopObject, args: []?PyObject, knames: ?PyObject) !*FutureObject {
    if (Loop.Python.check_forked(self)) return error.PythonError;
    if (Loop.Python.check_thread(self)) return error.PythonError;
    if (args.len < 2) {
        python_c.raise_python_value_error("protocol_factory and path are required");
        return error.PythonError;
    }

    const protocol_factory: PyObject = args[0].?;
    const py_path = args[1].?;
    var py_ssl: ?PyObject = null;
    try python_c.parse_vector_call_kwargs(knames, args.ptr + args.len, &.{"ssl"}, &.{&py_ssl});
    defer python_c.py_xdecref(py_ssl);

    if (python_c.PyCallable_Check(protocol_factory) <= 0) {
        python_c.raise_python_type_error("protocol_factory must be callable");
        return error.PythonError;
    }

    const loop_data = utils.get_data_ptr(Loop, self);
    const fut = try Future.Python.Constructors.fast_new_future(self);
    errdefer python_c.py_decref(@ptrCast(fut));

    const ucd = try loop_data.allocator.create(UnixConnectData);
    errdefer loop_data.allocator.destroy(ucd);
    const addr = try utils.Address.fromPyAddr(py_path, std.posix.AF.UNIX);
    ucd.* = .{
        .future = @ptrCast(python_c.py_newref(@as(PyObject, @ptrCast(fut)))),
        .loop = python_c.py_newref(self),
        .protocol_factory = python_c.py_newref(protocol_factory),
        .allocator = loop_data.allocator,
        .addr = addr.un,
        .python_payload = .{ .traverse = &UnixConnectData.traverse },
    };
    errdefer {
        python_c.py_decref(@as(PyObject, @ptrCast(ucd.future)));
        python_c.py_decref(@as(PyObject, @ptrCast(ucd.loop)));
        python_c.py_decref(ucd.protocol_factory);
    }

    const fd_ret = std.os.linux.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0);
    if (utils.getSyscallErrno(fd_ret) != .SUCCESS) return error.SystemResources;
    const fd: std.posix.fd_t = @intCast(fd_ret);
    ucd.socket_fd = fd;
    errdefer _ = std.os.linux.close(fd);

    _ = try Loop.Scheduling.IO.queue(&loop_data.io, .{
        .SocketConnect = .{
            .addr = @ptrCast(&ucd.addr),
            // BUG-287: exact length - abstract names must not gain
            // trailing NULs, pathname names need their terminator.
            .len = addr.getOsSockLen(),
            .socket_fd = fd,
            .callback = .{
                .func = &unix_connect_callback,
                .cleanup = null,
                .data = CallbackManager.CallbackData.init_python(ucd, &ucd.python_payload),
            },
        },
    });

    return fut;
}

pub fn loop_create_unix_connection(self: ?*LoopObject, args: ?[*]?PyObject, nargs: isize, knames: ?PyObject) callconv(.c) ?*FutureObject {
    return utils.execute_zig_function(
        z_loop_create_unix_connection,
        .{ self.?, args.?[0..@as(usize, @intCast(nargs))], knames },
    );
}

// ============================================================
// create_unix_server
// ============================================================

inline fn z_loop_create_unix_server(self: *LoopObject, args: []?PyObject, knames: ?PyObject) !*FutureObject {
    if (Loop.Python.check_forked(self)) return error.PythonError;
    if (Loop.Python.check_thread(self)) return error.PythonError;
    if (args.len < 2) {
        python_c.raise_python_value_error("protocol_factory and path are required");
        return error.PythonError;
    }

    const protocol_factory: PyObject = args[0].?;
    const py_path = args[1].?;
    var py_backlog: ?PyObject = null;
    var py_ssl: ?PyObject = null;
    var py_start_serving: ?PyObject = null;
    try python_c.parse_vector_call_kwargs(
        knames,
        args.ptr + args.len,
        &.{ "backlog", "ssl", "start_serving" },
        &.{ &py_backlog, &py_ssl, &py_start_serving },
    );
    defer {
        python_c.py_xdecref(py_backlog);
        python_c.py_xdecref(py_ssl);
        python_c.py_xdecref(py_start_serving);
    }

    const do_start_serving: bool = if (py_start_serving) |ss| blk: {
        const rc = python_c.PyObject_IsTrue(ss);
        if (rc < 0) return error.PythonError;
        break :blk (rc == 1);
    } else true;

    if (python_c.PyCallable_Check(protocol_factory) <= 0) {
        python_c.raise_python_type_error("protocol_factory must be callable");
        return error.PythonError;
    }
    const fut = try Future.Python.Constructors.fast_new_future(self);
    errdefer python_c.py_decref(@ptrCast(fut));

    const backlog: c_int = if (py_backlog) |b| blk: {
        const b_val = python_c.PyLong_AsInt(b);
        if (b_val == -1 and python_c.PyErr_Occurred() != null) return error.PythonError;
        // BUG-361: a negative backlog panicked the u32 narrowing at the
        // listen() call below.
        if (b_val < 0) {
            python_c.raise_python_value_error("backlog must be non-negative\x00");
            return error.PythonError;
        }
        break :blk @intCast(b_val);
    } else 100;

    const fd_ret = std.os.linux.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0);
    if (utils.getSyscallErrno(fd_ret) != .SUCCESS) return error.SystemResources;
    const fd: std.posix.fd_t = @intCast(fd_ret);
    var owns_fd = true;
    errdefer if (owns_fd) {
        _ = std.os.linux.close(fd);
    };

    const addr = try utils.Address.fromPyAddr(py_path, std.posix.AF.UNIX);

    // Unlink existing socket file before bind (only for filesystem paths, not abstract sockets)
    if (addr.un.path[0] != 0) {
        _ = std.os.linux.unlink(std.mem.span(@as([*:0]const u8, @ptrCast(&addr.un.path))));
    }

    const bind_rc = std.os.linux.bind(fd, @ptrCast(&addr.any), addr.getOsSockLen());
    if (utils.getSyscallErrno(bind_rc) != .SUCCESS) return error.SystemResources;

    const listen_rc = std.os.linux.listen(fd, @as(u32, @intCast(backlog)));
    if (utils.getSyscallErrno(listen_rc) != .SUCCESS) return error.SystemResources;

    // Create server transport
    const py_fd = python_c.PyLong_FromLong(@intCast(fd)) orelse return error.PythonError;
    defer python_c.py_decref(py_fd);
    const py_family_obj = python_c.PyLong_FromLong(std.posix.AF.UNIX) orelse return error.PythonError;
    defer python_c.py_decref(py_family_obj);
    const py_backlog_obj = python_c.PyLong_FromLong(@intCast(backlog)) orelse return error.PythonError;
    defer python_c.py_decref(py_backlog_obj);

    const server = python_c.PyObject_CallFunction(
        @as(*python_c.PyObject, @ptrCast(StreamServer.StreamServerType.?)),
        "OOOOO\x00",
        @as(*python_c.PyObject, @ptrCast(self)),
        protocol_factory,
        py_fd,
        py_family_obj,
        py_backlog_obj,
    ) orelse return error.PythonError;
    owns_fd = false;
    // BUG-491: Release our local reference to `server` via a single `defer`
    // so every exit path (normal return, start_serving error, and secondary
    // set_future_exception / future_fast_set_result errors) decrefs once.
    defer python_c.py_decref(server);

    if (do_start_serving) {
        StreamServer.start_serving(@ptrCast(server)) catch |err| {
            try set_future_exception(err, fut);
            return fut;
        };
    }

    const future_data = utils.get_data_ptr(Future, fut);
    try Future.Python.Result.future_fast_set_result(future_data, server);
    return fut;
}

pub fn loop_create_unix_server(self: ?*LoopObject, args: ?[*]?PyObject, nargs: isize, knames: ?PyObject) callconv(.c) ?*FutureObject {
    return utils.execute_zig_function(
        z_loop_create_unix_server,
        .{ self.?, args.?[0..@as(usize, @intCast(nargs))], knames },
    );
}
