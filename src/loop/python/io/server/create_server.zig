const std = @import("std");

const python_c = @import("python_c");
const PyObject = *python_c.PyObject;

const utils = @import("utils");

const CallbackManager = @import("callback_manager");

const Loop = @import("../../../main.zig");
const LoopObject = Loop.Python.LoopObject;

const Future = @import("../../../../future/main.zig");
const FutureObject = Future.Python.FutureObject;

const StreamServer = @import("../../../../transports/streamserver/main.zig");
const Resolv = @import("../../../dns/resolv.zig");

const AI_PASSIVE: i32 = 0x0001;
const AI_CANONNAME: i32 = 0x0002;
const AI_NUMERICHOST: i32 = 0x0004;
const AI_V4MAPPED: i32 = 0x0008;
const AI_ALL: i32 = 0x0010;
const AI_ADDRCONFIG: i32 = 0x0020;
const AI_NUMERICSERV: i32 = 0x0400;
const AI_SUPPORTED: i32 = AI_PASSIVE | AI_CANONNAME | AI_NUMERICHOST | AI_V4MAPPED | AI_ALL | AI_ADDRCONFIG | AI_NUMERICSERV;

const ServerCreationData = struct {
    py_host: ?PyObject = null,
    py_port: ?PyObject = null,
    py_family: ?PyObject = null,
    py_flags: ?PyObject = null,
    py_sock: ?PyObject = null,
    py_backlog: ?PyObject = null,
    py_reuse_address: ?PyObject = null,
    py_reuse_port: ?PyObject = null,
    py_start_serving: ?PyObject = null,
    py_dns_timeout: ?PyObject = null,
    protocol_factory: ?PyObject = null,
    future: ?*FutureObject = null,
    loop: ?*LoopObject = null,
    python_payload: CallbackManager.PythonPayload = .{},

    comptime {
        python_c.verify_gc_coverage(@This(), &.{"python_payload"});
    }

    pub fn traverse(ptr: ?*anyopaque, visit_ptr: ?*anyopaque, arg: ?*anyopaque) c_int {
        const visit: python_c.visitproc = @ptrCast(@alignCast(visit_ptr));
        if (ptr) |p| {
            const self: *ServerCreationData = @ptrCast(@alignCast(p));
            return python_c.py_visit(self, visit, arg);
        }
        return 0;
    }

    pub fn deinit(self: *ServerCreationData) void {
        const loop_data = utils.get_data_ptr(Loop, self.loop.?);
        const allocator = loop_data.allocator;

        python_c.deinitialize_object_fields(self, &.{"python_payload"});
        allocator.destroy(self);
    }
};

const ServerSocketData = struct {
    creation_data: *ServerCreationData,
    address_list: ?[]utils.Address = null,
    socket_fd: std.posix.fd_t = -1,
    dns_timeout: ?Resolv.DnsTimeout = null,
    python_payload: CallbackManager.PythonPayload = .{},

    comptime {
        python_c.verify_gc_coverage(@This(), &.{ "creation_data", "address_list", "python_payload" });
    }

    pub fn traverse(ptr: ?*anyopaque, visit_ptr: ?*anyopaque, arg: ?*anyopaque) c_int {
        if (ptr) |p| {
            const self: *ServerSocketData = @ptrCast(@alignCast(p));
            return ServerCreationData.traverse(self.creation_data, visit_ptr, arg);
        }
        return 0;
    }

    pub fn deinit(self: *ServerSocketData) void {
        const loop_data = utils.get_data_ptr(Loop, self.creation_data.loop.?);
        const allocator = loop_data.allocator;

        // BUG-476: Close any un-transferred dup'd fd if create_server_socket
        // was cancelled or failed before StreamServer took ownership.
        if (self.socket_fd >= 0) {
            _ = std.os.linux.close(self.socket_fd);
            self.socket_fd = -1;
        }
        if (self.address_list) |v| {
            allocator.free(v);
        }
        self.creation_data.deinit();
        allocator.destroy(self);
    }
};

const set_future_exception = Future.Python.Result.set_future_exception;

fn get_host_slice(data: *ServerCreationData) ![]const u8 {
    const py_host = data.py_host orelse {
        python_c.raise_python_value_error("Host is required\x00");
        return error.PythonError;
    };

    if (!python_c.unicode_check(py_host)) {
        python_c.raise_python_value_error("Host must be a valid string\x00");
        return error.PythonError;
    }

    var host_ptr_length: python_c.Py_ssize_t = undefined;
    const host_ptr = python_c.PyUnicode_AsUTF8AndSize(py_host, &host_ptr_length) orelse return error.PythonError;

    return host_ptr[0..@intCast(host_ptr_length)];
}

inline fn z_loop_create_server(self: *LoopObject, args: []?PyObject, knames: ?PyObject) !*FutureObject {
    if (Loop.Python.check_forked(self)) return error.PythonError;
    if (Loop.Python.check_thread(self)) return error.PythonError;
    if (args.len < 1) {
        python_c.raise_python_value_error("protocol_factory is required\x00");
        return error.PythonError;
    }

    const protocol_factory: PyObject = args[0].?;

    if (python_c.PyCallable_Check(protocol_factory) <= 0) {
        python_c.raise_python_type_error("protocol_factory must be callable\x00");
        return error.PythonError;
    }

    var creation_data = ServerCreationData{};
    errdefer python_c.deinitialize_object_fields(&creation_data, &.{"python_payload"});

    // Parse kwargs first to check for sock
    try python_c.parse_vector_call_kwargs(
        knames,
        args.ptr + args.len,
        &.{ "family\x00", "flags\x00", "sock\x00", "backlog\x00", "reuse_address\x00", "reuse_port\x00", "start_serving\x00", "dns_timeout\x00" },
        &.{ &creation_data.py_family, &creation_data.py_flags, &creation_data.py_sock, &creation_data.py_backlog, &creation_data.py_reuse_address, &creation_data.py_reuse_port, &creation_data.py_start_serving, &creation_data.py_dns_timeout },
    );

    // Only set host/port if sock is not provided
    if (creation_data.py_sock == null) {
        if (args.len < 2) {
            python_c.raise_python_value_error("host is required when sock is not provided\x00");
            return error.PythonError;
        }
        creation_data.py_host = python_c.py_newref(args[1].?);
        if (args.len > 2) creation_data.py_port = python_c.py_newref(args[2].?);
    }

    const loop_data = utils.get_data_ptr(Loop, self);
    const allocator = loop_data.allocator;

    const fut = try Future.Python.Constructors.fast_new_future(self);
    errdefer python_c.py_decref(@ptrCast(fut));

    creation_data.loop = python_c.py_newref(self);
    creation_data.future = python_c.py_newref(fut);
    creation_data.protocol_factory = python_c.py_newref(protocol_factory);

    const creation_data_ptr = try allocator.create(ServerCreationData);
    creation_data_ptr.* = creation_data;
    creation_data_ptr.python_payload = .{ .traverse = &ServerCreationData.traverse };
    errdefer creation_data_ptr.deinit();

    // BUG-327: the stack struct's errdefer (deinitialize_object_fields) and
    // the heap copy's deinit both decref the same owned references - any
    // error on the paths below double-released them (premature PyObject_GC_Del
    // abort), and the dispatched heap copy's own cleanup would have
    // double-released the kwargs references on success. Transfer ownership
    // to the heap copy; from here the stack struct holds nothing.
    creation_data = .{};

    if (creation_data_ptr.py_sock) |sock| {
        const fileno_func = python_c.PyObject_GetAttrString(sock, "fileno\x00") orelse return error.PythonError;
        defer python_c.py_decref(fileno_func);

        const py_fd = python_c.PyObject_CallNoArgs(fileno_func) orelse return error.PythonError;
        defer python_c.py_decref(py_fd);

        const fd = python_c.PyLong_AsLongLong(py_fd);
        if (fd < 0) {
            _ = python_c.PyErr_Occurred() orelse {
                python_c.raise_python_value_error("Invalid fd\x00");
            };
            return error.PythonError;
        }
        // BUG-361: PyLong_AsLongLong yields an i64 — narrowing to fd_t
        // (i32) panicked on out-of-range values; reject instead.
        if (fd > std.math.maxInt(std.posix.fd_t)) {
            python_c.raise_python_value_error("Invalid fd\x00");
            return error.PythonError;
        }

        const getsockname_func = python_c.PyObject_GetAttrString(sock, "getsockname\x00") orelse return error.PythonError;
        defer python_c.py_decref(getsockname_func);

        const py_addr = python_c.PyObject_CallNoArgs(getsockname_func) orelse return error.PythonError;
        defer python_c.py_decref(py_addr);

        const py_family_attr = python_c.PyObject_GetAttrString(sock, "family\x00") orelse return error.PythonError;
        defer python_c.py_decref(py_family_attr);

        const family = python_c.PyLong_AsLong(py_family_attr);
        if (family == -1 and python_c.PyErr_Occurred() != null) return error.PythonError;

        // BUG-361: sock.family is a Python attribute - unchecked i64 to
        // i32 narrowing panicked on out-of-range values.
        const family_i32: i32 = try utils.checkedNarrow(i32, family, "invalid address family\x00");
        const addr: utils.Address = switch (family_i32) {
            std.posix.AF.INET, std.posix.AF.INET6 => blk: {
                // BUG-497: Delegate to the canonical Address.fromPyAddr parser
                // instead of duplicating IPv4/IPv6 parsing (which accepted
                // leading zeros, truncated at embedded NULs, and ignored IPv6
                // flowinfo/scope_id). Reject non-tuple py_addr up front since
                // fromPyAddr interprets plain strings as AF_UNIX.
                if (python_c.PyTuple_Check(py_addr) == 0) return error.InvalidAddress;
                const parsed = utils.Address.fromPyAddr(py_addr, family_i32) catch |err| switch (err) {
                    error.InvalidIPAddressFormat, error.InvalidCharacter => return error.InvalidAddress,
                    else => return err,
                };
                if (parsed.any.family != family_i32) return error.InvalidAddress;
                break :blk parsed;
            },
            else => return error.UnsupportedAddressFamily,
        };

        const server_data = try allocator.create(ServerSocketData);
        errdefer allocator.destroy(server_data);
        server_data.* = .{
            .creation_data = creation_data_ptr,
            .address_list = try allocator.dupe(utils.Address, &.{addr}),
            // BUG-476: Keep socket_fd = -1 until dup() succeeds so deinit can
            // never close the caller's original socket fd.
            .socket_fd = -1,
            .python_payload = .{ .traverse = &ServerSocketData.traverse },
        };
        errdefer allocator.free(server_data.address_list.?);

        // Duplicate the fd so the StreamServer owns its own copy
        // The original fd is owned by the Python socket object which may be GC'd
        const dup_fd = std.os.linux.dup(@intCast(fd));
        if (utils.getSyscallErrno(dup_fd) != .SUCCESS) {
            return error.SystemResources;
        }
        server_data.socket_fd = @intCast(dup_fd);
        // BUG-53/BUG-476: If the dispatch below fails before ServerSocketData
        // ownership transfers to the queued callback, close the dup'd fd here.
        errdefer {
            if (server_data.socket_fd >= 0) {
                _ = std.os.linux.close(server_data.socket_fd);
                server_data.socket_fd = -1;
            }
        }

        const callback = CallbackManager.Callback{
            .func = &create_server_socket,
            .cleanup = null,
            .data = CallbackManager.CallbackData.init_python(server_data, &server_data.python_payload),
        };
        try Loop.Scheduling.Soon.dispatch(loop_data, &callback);

        python_c.deinitialize_object_fields(creation_data_ptr, &.{ "future", "protocol_factory", "loop", "py_start_serving", "python_payload" });
        return fut;
    }

    const callback = CallbackManager.Callback{
        .func = &try_resolve_server_host,
        .cleanup = null,
        .data = CallbackManager.CallbackData.init_python(creation_data_ptr, &creation_data_ptr.python_payload),
    };
    try Loop.Scheduling.Soon.dispatch(loop_data, &callback);

    return fut;
}

// -----------------------------------------------------------------
// STEP 1: Resolve host

fn z_try_resolve_server_host(creation_data: *ServerCreationData) !void {
    const hostname = try get_host_slice(creation_data);

    // BUG-498: Validate and apply creation_data.py_flags instead of silently
    // ignoring the flags keyword argument (mirroring create_connection/resolve.zig).
    const ai_flags: i32 = if (creation_data.py_flags) |py_f| blk: {
        if (python_c.is_none(py_f)) break :blk 0;
        const v = python_c.PyLong_AsLong(py_f);
        if (v == -1 and python_c.PyErr_Occurred() != null) return error.PythonError;
        break :blk try utils.checkedNarrow(i32, v, "invalid flags\x00");
    } else 0;
    if ((ai_flags & ~AI_SUPPORTED) != 0) {
        python_c.raise_python_value_error("unsupported create_server flags\x00");
        return error.PythonError;
    }

    const loop_data = utils.get_data_ptr(Loop, creation_data.loop.?);
    const allocator = loop_data.allocator;

    const server_data = try allocator.create(ServerSocketData);
    errdefer allocator.destroy(server_data);
    server_data.* = .{
        .creation_data = creation_data,
        .address_list = null,
        .socket_fd = -1,
        .python_payload = .{ .traverse = &ServerSocketData.traverse },
    };

    if (hostname.len == 0) {
        const allow_ipv6 = loop_data.dns.ipv6_supported;
        var list: std.ArrayList(utils.Address) = .empty;
        errdefer list.deinit(allocator);
        try list.append(allocator, utils.Address.initIp4(.{ 0, 0, 0, 0 }, 0));
        if (allow_ipv6) {
            try list.append(allocator, utils.Address.initIp6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, 0, 0, 0));
        }
        server_data.address_list = try list.toOwnedSlice(allocator);
        errdefer allocator.free(server_data.address_list.?);
        const callback = CallbackManager.Callback{
            .func = &create_server_socket,
            .cleanup = null,
            .data = CallbackManager.CallbackData.init_python(server_data, &server_data.python_payload),
        };
        try Loop.Scheduling.Soon.dispatch(loop_data, &callback);
        return;
    }

    if ((ai_flags & AI_NUMERICHOST) != 0) {
        const numeric_addr = utils.Address.parseIp4(hostname, 0) catch
            (utils.Address.parseIp6(hostname, 0) catch {
                python_c.raise_python_value_error("AI_NUMERICHOST requires a numeric host\x00");
                return error.PythonError;
            });
        server_data.address_list = try allocator.dupe(utils.Address, &.{numeric_addr});
        errdefer allocator.free(server_data.address_list.?);

        const callback = CallbackManager.Callback{
            .func = &create_server_socket,
            .cleanup = null,
            .data = CallbackManager.CallbackData.init_python(server_data, &server_data.python_payload),
        };
        try Loop.Scheduling.Soon.dispatch(loop_data, &callback);
        return;
    }

    const resolver_callback = CallbackManager.Callback{
        .func = &server_host_resolved_callback,
        .cleanup = null,
        .data = CallbackManager.CallbackData.init_python(server_data, &server_data.python_payload),
    };
    const dns_timeout_val = if (creation_data.py_dns_timeout) |py_dns_timeout|
        try Resolv.parse_dns_timeout(py_dns_timeout)
    else
        null;
    server_data.dns_timeout = dns_timeout_val;
    const address_list = try loop_data.dns.lookup(hostname, &resolver_callback, server_data.dns_timeout) orelse return;

    server_data.address_list = try allocator.dupe(utils.Address, address_list);
    errdefer allocator.free(server_data.address_list.?);

    const callback = CallbackManager.Callback{
        .func = &create_server_socket,
        .cleanup = null,
        .data = CallbackManager.CallbackData.init_python(server_data, &server_data.python_payload),
    };
    try Loop.Scheduling.Soon.dispatch(loop_data, &callback);
}

fn try_resolve_server_host(data: *const CallbackManager.CallbackData) !void {
    const creation_data: *ServerCreationData = @ptrCast(@alignCast(data.user_data.?));

    // BUG-354: capture the future up front — the cleanup below frees the
    // creation data (dropping its own future reference), and
    // `set_future_exception` returns void so no `errdefer` runs.
    const future = creation_data.future.?;

    if (data.cancelled()) {
        python_c.raise_python_runtime_error("Event for server host resolution cancelled\x00");
        python_c.py_incref(@ptrCast(future));
        defer python_c.py_decref(@ptrCast(future));
        creation_data.deinit();
        return set_future_exception(error.PythonError, future);
    }

    z_try_resolve_server_host(creation_data) catch |err| {
        python_c.py_incref(@ptrCast(future));
        defer python_c.py_decref(@ptrCast(future));
        creation_data.deinit();
        return set_future_exception(err, future);
    };
}

// -----------------------------------------------------------------
// STEP 2: Host resolved

fn z_server_host_resolved_callback(server_data: *ServerSocketData) !void {
    const creation_data = server_data.creation_data;
    const loop_data = utils.get_data_ptr(Loop, creation_data.loop.?);
    const allocator = loop_data.allocator;

    const host = try get_host_slice(creation_data);
    const address_list = try loop_data.dns.lookup(host, null, server_data.dns_timeout) orelse {
        // BUG-354: report failure via error — the caller owns the server
        // data and performs the cleanup before setting the future
        // exception.
        return error.DnsResolutionFailed;
    };

    if (address_list.len == 0) {
        return error.NoAddressesToBind;
    }

    server_data.address_list = try allocator.dupe(utils.Address, address_list);
    errdefer allocator.free(server_data.address_list.?);

    const callback = CallbackManager.Callback{
        .func = &create_server_socket,
        .cleanup = null,
        .data = CallbackManager.CallbackData.init_python(server_data, &server_data.python_payload),
    };
    try Loop.Scheduling.Soon.dispatch(loop_data, &callback);
}

fn server_host_resolved_callback(data: *const CallbackManager.CallbackData) !void {
    const server_data: *ServerSocketData = @ptrCast(@alignCast(data.user_data.?));

    if (data.cancelled()) {
        python_c.raise_python_runtime_error("Server host resolution cancelled\x00");
        // BUG-354: `set_future_exception` returns void, so the old
        // `errdefer server_data.deinit()` never ran on this path, leaking
        // the heap structs and every owned PyObject reference. Clean up
        // explicitly, keeping the future alive across deinit.
        const future = server_data.creation_data.future.?;
        python_c.py_incref(@ptrCast(future));
        defer python_c.py_decref(@ptrCast(future));
        server_data.deinit();
        return set_future_exception(error.PythonError, future);
    }

    z_server_host_resolved_callback(server_data) catch |err| {
        const future = server_data.creation_data.future.?;
        python_c.py_incref(@ptrCast(future));
        defer python_c.py_decref(@ptrCast(future));
        server_data.deinit();
        switch (err) {
            error.DnsResolutionFailed => python_c.raise_python_runtime_error("Failed to resolve host\x00"),
            error.NoAddressesToBind => python_c.raise_python_runtime_error("No addresses to bind to\x00"),
            // error.PythonError already left an exception set; anything
            // else is mapped by handle_zig_function_error (and again,
            // idempotently, by set_future_exception below).
            else => utils.handle_zig_function_error(err, {}),
        }
        return set_future_exception(err, future);
    };
}

// -----------------------------------------------------------------
// STEP 3: Create socket, bind, listen, start serving

fn z_create_server_socket(server_data: *ServerSocketData) !void {
    const creation_data = server_data.creation_data;
    const address_list = server_data.address_list orelse {
        python_c.raise_python_runtime_error("No addresses to bind to\x00");
        return set_future_exception(error.PythonError, creation_data.future.?);
    };

    const port: u16 = blk: {
        if (creation_data.py_port) |p| {
            const val = python_c.PyLong_AsInt(p);
            if (val == -1 and python_c.PyErr_Occurred() != null) return error.PythonError;
            // BUG-361: negative/huge ports panicked the u16 narrowing.
            if (val < 0 or val > 65535) {
                python_c.raise_python_value_error("port must be 0-65535\x00");
                return error.PythonError;
            }
            break :blk @intCast(val);
        }
        break :blk 0;
    };

    const requested_family: ?i32 = if (creation_data.py_family) |f| blk: {
        const val = python_c.PyLong_AsLong(f);
        if (val == -1 and python_c.PyErr_Occurred() != null) return error.PythonError;
        // BUG-361: unchecked i64 to i32 narrowing panicked.
        break :blk try utils.checkedNarrow(i32, val, "invalid address family\x00");
    } else null;

    const backlog: c_int = blk: {
        if (creation_data.py_backlog) |b| {
            const b_val = python_c.PyLong_AsInt(b);
            if (b_val == -1 and python_c.PyErr_Occurred() != null) return error.PythonError;
            // BUG-361: a negative backlog panicked the u32 narrowing at
            // the listen() call below.
            if (b_val < 0) {
                python_c.raise_python_value_error("backlog must be non-negative\x00");
                return error.PythonError;
            }
            break :blk @intCast(b_val);
        }
        break :blk 100;
    };

    const reuse_address: bool = if (creation_data.py_reuse_address) |r| blk: {
        const rc = python_c.PyObject_IsTrue(r);
        if (rc < 0) return error.PythonError;
        break :blk (rc == 1);
    } else true;

    const reuse_port: bool = if (creation_data.py_reuse_port) |r| blk: {
        const rc = python_c.PyObject_IsTrue(r);
        if (rc < 0) return error.PythonError;
        break :blk (rc == 1);
    } else false;

    const do_start_serving: bool = if (creation_data.py_start_serving) |ss| blk: {
        const rc = python_c.PyObject_IsTrue(ss);
        if (rc < 0) return error.PythonError;
        break :blk (rc == 1);
    } else true;

    const servers_list = python_c.PyList_New(0) orelse return error.PythonError;
    errdefer {
        const size = python_c.PyList_Size(servers_list);
        var i: python_c.Py_ssize_t = 0;
        while (i < size) : (i += 1) {
            if (python_c.PyList_GetItem(servers_list, i)) |item| {
                const s: *StreamServer.StreamServerObject = @ptrCast(item);
                StreamServer.z_close_server(s) catch |err| std.log.warn("create_server cleanup close failed: {any}", .{err});
            }
        }
        python_c.py_decref(servers_list);
    }

    var last_err: ?anyerror = null;

    for (address_list) |addr| {
        if (requested_family) |rf| {
            if (addr.any.family != rf) continue;
        }

        var addr_with_port = addr;
        addr_with_port.setPort(port);

        const from_dup = server_data.socket_fd >= 0;
        const fd: std.posix.fd_t = if (from_dup)
            server_data.socket_fd
        else blk: {
            const flags: u32 = std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC;
            const fd_ret = std.os.linux.socket(addr_with_port.any.family, flags, std.os.linux.IPPROTO.TCP);
            if (utils.getSyscallErrno(fd_ret) != .SUCCESS) {
                last_err = error.SystemResources;
                continue;
            }
            break :blk @intCast(fd_ret);
        };

        var success = false;
        defer if (!success and !from_dup) {
            _ = std.os.linux.close(fd);
        };

        if (!from_dup) {
            if (reuse_address) {
                const val: c_int = 1;
                _ = std.os.linux.setsockopt(fd, std.os.linux.SOL.SOCKET, std.os.linux.SO.REUSEADDR, @as([*]const u8, @ptrCast(std.mem.asBytes(&val))), @sizeOf(c_int));
            }
            if (reuse_port) {
                const val: c_int = 1;
                _ = std.os.linux.setsockopt(fd, std.os.linux.SOL.SOCKET, std.os.linux.SO.REUSEPORT, @as([*]const u8, @ptrCast(std.mem.asBytes(&val))), @sizeOf(c_int));
            }

            const bind_rc = std.os.linux.bind(fd, @ptrCast(&addr_with_port.any), addr_with_port.getOsSockLen());
            // BUG-36: Removed a std.debug.print that leaked internal
            // fd numbers and error codes to stderr on every server
            // bind. The actual error handling is below.
            if (utils.getSyscallErrno(bind_rc) != .SUCCESS) {
                if (utils.getSyscallErrno(bind_rc) == .ADDRNOTAVAIL) {
                    last_err = error.AddressNotAvailable;
                } else {
                    last_err = error.SystemResources;
                }
                continue;
            }

            const listen_rc = std.os.linux.listen(fd, @intCast(backlog));
            if (utils.getSyscallErrno(listen_rc) != .SUCCESS) {
                last_err = error.SystemResources;
                continue;
            }
        }

        const py_fd = python_c.PyLong_FromLong(@intCast(fd)) orelse return error.PythonError;
        defer python_c.py_decref(py_fd);

        const py_family_obj = python_c.PyLong_FromLong(@intCast(addr_with_port.any.family)) orelse return error.PythonError;
        defer python_c.py_decref(py_family_obj);

        const py_backlog_obj = python_c.PyLong_FromLong(@intCast(backlog)) orelse return error.PythonError;
        defer python_c.py_decref(py_backlog_obj);

        const protocol_factory = creation_data.protocol_factory orelse return error.PythonError;
        const loop_obj = creation_data.loop.?;

        const server = python_c.PyObject_CallFunction(@as(*python_c.PyObject, @ptrCast(StreamServer.StreamServerType.?)), "OOOOO\x00", @as(*python_c.PyObject, @ptrCast(loop_obj)), protocol_factory, py_fd, py_family_obj, py_backlog_obj) orelse return error.PythonError;
        errdefer python_c.py_decref(server);

        // BUG-308: the StreamServer constructor (tp_init) takes ownership of
        // `fd` (self.server_fd = fd) and its dealloc closes it on every error
        // path from here on (start_serving failure, list append failure).
        // Flip `success` now: the local close(fd) defer below is guarded by
        // `server_data.socket_fd < 0`, which is still -1 on the fresh-socket
        // path, so leaving success=false used to fire a SECOND close(fd)
        // right after the server's dealloc had already closed it. Before the
        // constructor, success must stay false so a construction failure
        // still closes the not-yet-owned fd.
        success = true;
        // BUG-476: Ownership of the dup'd fd has transferred to StreamServer;
        // clear server_data.socket_fd so ServerSocketData.deinit() does not
        // double-close it.
        if (from_dup) {
            server_data.socket_fd = -1;
        }

        const server_ptr: *StreamServer.StreamServerObject = @ptrCast(server);

        if (do_start_serving) {
            StreamServer.start_serving(server_ptr) catch |err| {
                python_c.py_decref(server);
                last_err = err;
                continue;
            };
        }

        if (python_c.PyList_Append(servers_list, server) != 0) return error.PythonError;
        python_c.py_decref(server);
    }

    if (python_c.PyList_Size(servers_list) == 0) {
        if (last_err) |err| {
            if (err == error.AddressNotAvailable) {
                const exception = python_c.PyObject_CallFunction(python_c.PyExc_OSError, "is\x00",
                    // BUG-71: Use std.os.linux.E.ADDRNOTAVAIL
                    // instead of the hardcoded value 99. The
                    // previous hardcoded value was correct for
                    // Linux but would be wrong on any other
                    // platform with a different errno numbering.
                    @as(c_int, @intFromEnum(std.os.linux.E.ADDRNOTAVAIL)), "Cannot assign requested address\x00") orelse return error.PythonError;
                python_c.PyErr_SetRaisedException(exception);
                return error.PythonError;
            }
            return err;
        }
        python_c.raise_python_runtime_error("Failed to bind to any address\x00");
        return error.PythonError;
    }
    const future_data = utils.get_data_ptr(Future, server_data.creation_data.future.?);
    try Future.Python.Result.future_fast_set_result(future_data, servers_list);
    python_c.py_decref(servers_list);
}

fn create_server_socket(data: *const CallbackManager.CallbackData) !void {
    const server_data: *ServerSocketData = @ptrCast(@alignCast(data.user_data.?));
    defer server_data.deinit();

    if (data.cancelled()) {
        python_c.raise_python_runtime_error("Server socket creation cancelled\x00");
        return set_future_exception(error.PythonError, server_data.creation_data.future.?);
    }

    z_create_server_socket(server_data) catch |err| {
        return set_future_exception(err, server_data.creation_data.future.?);
    };
}

// -----------------------------------------------------------------

pub fn loop_create_server(self: ?*LoopObject, args: ?[*]?PyObject, nargs: isize, knames: ?PyObject) callconv(.c) ?*FutureObject {
    return utils.execute_zig_function(
        z_loop_create_server,
        .{ self.?, args.?[0..@as(usize, @intCast(nargs))], knames },
    );
}
