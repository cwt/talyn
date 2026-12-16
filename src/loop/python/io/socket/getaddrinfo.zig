const std = @import("std");

const python_c = @import("python_c");
const PyObject = *python_c.PyObject;

const utils = @import("utils");
const CallbackManager = @import("callback_manager");

const Loop = @import("../../../main.zig");
const LoopObject = Loop.Python.LoopObject;
const Future = @import("../../../../future/main.zig");
const FutureObject = Future.Python.FutureObject;
const Resolv = @import("../../../dns/resolv.zig");

// Linux getaddrinfo(3) flag values. Keep these explicit so the public API
// rejects flags that the resolver does not implement instead of ignoring them.
const AI_PASSIVE: i32 = 0x0001;
const AI_NUMERICHOST: i32 = 0x0004;
const AI_ADDRCONFIG: i32 = 0x0020;
const AI_NUMERICSERV: i32 = 0x0400;
const AI_SUPPORTED: i32 = AI_PASSIVE | AI_NUMERICHOST | AI_ADDRCONFIG | AI_NUMERICSERV;

const GetAddrInfoData = struct {
    future: *FutureObject,
    loop: *LoopObject,
    host: []u8,
    port: u16,
    family: i32,
    socket_type: i32,
    proto: i32,
    allocator: std.mem.Allocator,
    dns_timeout: ?Resolv.DnsTimeout = null,
    python_payload: CallbackManager.PythonPayload = .{},

    comptime {
        python_c.verify_gc_coverage(@This(), &.{ "allocator", "host", "python_payload" });
    }

    pub fn traverse(ptr: ?*anyopaque, visit_ptr: ?*anyopaque, arg: ?*anyopaque) c_int {
        const visit: python_c.visitproc = @ptrCast(@alignCast(visit_ptr));
        if (ptr) |p| {
            const self: *GetAddrInfoData = @ptrCast(@alignCast(p));
            var ret: c_int = 0;
            ret = visit.?(@ptrCast(self.future), arg);
            if (ret != 0) return ret;
            ret = visit.?(@ptrCast(self.loop), arg);
            if (ret != 0) return ret;
        }
        return 0;
    }
};

/// BUG-357: resolve a still-pending future with an exception. Used by the
/// getaddrinfo/getnameinfo completion callbacks, which previously returned
/// silently on cancellation or error paths, leaving the awaiting coroutine
/// hanging forever.
fn resolve_future_error(future: *FutureObject, msg: [:0]const u8) !void {
    const future_data = utils.get_data_ptr(Future, future);
    if (future_data.status != .pending) return;
    if (python_c.PyErr_Occurred() == null) {
        const exc = python_c.PyObject_CallFunction(python_c.PyExc_RuntimeError, "s\x00", msg.ptr) orelse return error.PythonError;
        defer python_c.py_decref(exc);
        try Future.Python.Result.future_fast_set_exception(future, future_data, exc);
        return;
    }
    // A Python exception is already pending: route it to the future.
    const pending = python_c.PyErr_GetRaisedException() orelse return;
    defer python_c.py_decref(pending);
    try Future.Python.Result.future_fast_set_exception(future, future_data, pending);
}

fn getaddrinfo_callback(data: *const CallbackManager.CallbackData) !void {
    const gaid: *GetAddrInfoData = @ptrCast(@alignCast(data.user_data.?));
    defer {
        python_c.py_decref(@ptrCast(gaid.future));
        python_c.py_decref(@ptrCast(gaid.loop));
        gaid.allocator.free(gaid.host);
        gaid.allocator.destroy(gaid);
    }
    const loop_data = utils.get_data_ptr(Loop, gaid.loop);

    if (data.cancelled()) {
        // BUG-357: the dispatch was cancelled (e.g. on_query_sent failed
        // on the last nameserver) — resolve the future instead of leaving
        // the awaiter hanging forever.
        try resolve_future_error(gaid.future, "DNS resolution cancelled\x00");
        return;
    }

    const address_list = loop_data.dns.lookup(gaid.host, null, gaid.dns_timeout) catch |err| {
        // BUG-357: resolve the future on lookup errors too.
        try resolve_future_error(gaid.future, "Failed to resolve host\x00");
        return err;
    } orelse {
        // This shouldn't happen if we are called back after Resolv.queue
        try resolve_future_error(gaid.future, "Failed to resolve host\x00");
        return;
    };

    const py_tuple = build_result_tuple(address_list, gaid.port, gaid.family, gaid.socket_type, gaid.proto) catch |err| {
        // BUG-357: resolve the future on result-construction errors.
        try resolve_future_error(gaid.future, "Failed to build addrinfo result\x00");
        return err;
    };
    defer python_c.py_decref(py_tuple);

    const future_data = utils.get_data_ptr(Future, gaid.future);
    try Future.Python.Result.future_fast_set_result(future_data, py_tuple);
}

fn build_result_tuple(address_list: []const utils.Address, port: u16, family_filter: i32, socket_type: i32, proto: i32) !PyObject {
    var filtered_count: usize = 0;
    for (address_list) |addr| {
        if (family_filter != 0 and addr.any.family != family_filter) continue;
        filtered_count += 1;
    }

    const py_tuple = python_c.PyTuple_New(@intCast(filtered_count)) orelse return error.PythonError;
    errdefer python_c.py_decref(py_tuple);

    var idx: usize = 0;
    for (address_list) |addr| {
        if (family_filter != 0 and addr.any.family != family_filter) continue;

        const sockaddr = try utils.Address.toPyAddrWithPort(addr, port);
        defer python_c.py_decref(sockaddr);

        const py_family = python_c.PyLong_FromLong(addr.any.family) orelse return error.PythonError;
        defer python_c.py_decref(py_family);

        const py_type = python_c.PyLong_FromLong(if (socket_type != 0) socket_type else std.posix.SOCK.STREAM) orelse return error.PythonError;
        defer python_c.py_decref(py_type);

        const py_proto = python_c.PyLong_FromLong(proto) orelse return error.PythonError;
        defer python_c.py_decref(py_proto);

        const entry = python_c.PyTuple_Pack(
            5,
            py_family,
            py_type,
            py_proto,
            python_c.get_py_none_without_incref(),
            sockaddr,
        ) orelse return error.PythonError;

        if (python_c.PyTuple_SetItem(py_tuple, @intCast(idx), entry) != 0) {
            python_c.py_decref(entry);
            return error.PythonError;
        }
        idx += 1;
    }
    return py_tuple;
}

inline fn z_loop_getaddrinfo(self: *LoopObject, args: []const ?PyObject, knames: ?PyObject) !*FutureObject {
    if (Loop.Python.check_forked(self)) return error.PythonError;
    if (Loop.Python.check_thread(self)) return error.PythonError;
    if (args.len < 1) {
        python_c.raise_python_value_error("host argument is required\x00");
        return error.PythonError;
    }
    const py_host = args[0].?;
    var py_port: ?PyObject = null;
    if (args.len > 1) py_port = args[1].?;

    var py_family: ?PyObject = null;
    var py_type: ?PyObject = null;
    var py_proto: ?PyObject = null;
    var py_flags: ?PyObject = null;
    var py_dns_timeout: ?PyObject = null;
    try python_c.parse_vector_call_kwargs(
        knames,
        @constCast(args.ptr + args.len),
        &.{ "family", "type", "proto", "flags", "dns_timeout" },
        &.{ &py_family, &py_type, &py_proto, &py_flags, &py_dns_timeout },
    );
    defer {
        python_c.py_xdecref(py_family);
        python_c.py_xdecref(py_type);
        python_c.py_xdecref(py_proto);
        python_c.py_xdecref(py_flags);
        python_c.py_xdecref(py_dns_timeout);
    }

    const port: u16 = blk: {
        if (py_port) |p| {
            if (python_c.is_none(p)) break :blk 0;
            const v = python_c.PyLong_AsInt(p);
            if (v == -1 and python_c.PyErr_Occurred() != null) return error.PythonError;
            // BUG-361: negative/huge ports panicked the u16 narrowing.
            if (v < 0 or v > 65535) {
                python_c.raise_python_value_error("port must be 0-65535\x00");
                return error.PythonError;
            }
            break :blk @intCast(v);
        }
        break :blk 0;
    };

    const family: i32 = if (py_family) |f| blk: {
        const v = python_c.PyLong_AsLong(f);
        if (python_c.PyErr_Occurred() != null) return error.PythonError;
        // BUG-361: unchecked i64 to i32 narrowing panicked.
        break :blk try utils.checkedNarrow(i32, v, "invalid family\x00");
    } else 0;
    const socket_type: i32 = if (py_type) |t| blk: {
        const v = python_c.PyLong_AsLong(t);
        if (python_c.PyErr_Occurred() != null) return error.PythonError;
        // BUG-361: unchecked i64 to i32 narrowing panicked.
        break :blk try utils.checkedNarrow(i32, v, "invalid socket_type\x00");
    } else 0;
    const proto: i32 = if (py_proto) |pr| blk: {
        const v = python_c.PyLong_AsLong(pr);
        if (python_c.PyErr_Occurred() != null) return error.PythonError;
        // BUG-361: unchecked i64 to i32 narrowing panicked.
        break :blk try utils.checkedNarrow(i32, v, "invalid proto\x00");
    } else 0;

    const flags: i32 = if (py_flags) |f| blk: {
        const v = python_c.PyLong_AsLong(f);
        if (python_c.PyErr_Occurred() != null) return error.PythonError;
        break :blk try utils.checkedNarrow(i32, v, "invalid flags\x00");
    } else 0;
    if (flags & ~AI_SUPPORTED != 0) {
        python_c.raise_python_value_error("unsupported getaddrinfo flags\x00");
        return error.PythonError;
    }

    var dns_timeout: ?Resolv.DnsTimeout = null;
    if (py_dns_timeout) |pt| {
        dns_timeout = try Resolv.parse_dns_timeout(pt);
    }

    const loop_data = utils.get_data_ptr(Loop, self);
    const alloc = loop_data.allocator;
    const fut = try Future.Python.Constructors.fast_new_future(self);
    errdefer python_c.py_decref(@ptrCast(fut));

    const future_data = utils.get_data_ptr(Future, fut);

    // BUG-406: support host=None. AI_PASSIVE selects the wildcard address;
    // without it, use the loopback address. This avoids decoding Py_None as a
    // string (which used to raise TypeError).
    if (python_c.is_none(py_host)) {
        var addresses: [2]utils.Address = undefined;
        var count: usize = 0;
        const passive = (flags & AI_PASSIVE) != 0;

        if (family == 0 or family == std.posix.AF.INET) {
            addresses[count] = utils.Address.initIp4(
                if (passive) .{ 0, 0, 0, 0 } else .{ 127, 0, 0, 1 },
                port,
            );
            count += 1;
        }
        if ((family == 0 and loop_data.dns.ipv6_supported) or family == std.posix.AF.INET6) {
            var ip6: [16]u8 = @splat(0);
            if (!passive) ip6[15] = 1;
            addresses[count] = utils.Address.initIp6(ip6, port, 0, 0);
            count += 1;
        }
        if (count == 0) {
            python_c.raise_python_value_error("unsupported address family\x00");
            return error.PythonError;
        }

        const py_res = try build_result_tuple(addresses[0..count], port, family, socket_type, proto);
        defer python_c.py_decref(py_res);
        try Future.Python.Result.future_fast_set_result(future_data, py_res);
        return fut;
    }

    var c_size: python_c.Py_ssize_t = 0;
    const ptr = python_c.PyUnicode_AsUTF8AndSize(py_host, &c_size) orelse return error.PythonError;
    const host_slice = ptr[0..@intCast(c_size)];

    // BUG-406: AI_NUMERICHOST must never reach DNS.
    if (flags & AI_NUMERICHOST != 0) {
        var addresses: [2]utils.Address = undefined;
        var count: usize = 0;
        if (family == 0 or family == std.posix.AF.INET) {
            if (utils.Address.resolveIp(host_slice, port)) |addr| {
                addresses[count] = addr;
                count += 1;
            } else |_| {}
        }
        if ((family == 0 or family == std.posix.AF.INET6) and count == 0) {
            if (utils.Address.resolveIp6(host_slice, port)) |addr| {
                addresses[count] = addr;
                count += 1;
            } else |_| {}
        }
        if (count == 0) {
            python_c.raise_python_value_error("AI_NUMERICHOST requires a numeric host\x00");
            return error.PythonError;
        }

        const py_res = try build_result_tuple(addresses[0..count], port, family, socket_type, proto);
        defer python_c.py_decref(py_res);
        try Future.Python.Result.future_fast_set_result(future_data, py_res);
        return fut;
    }

    const host_str = try alloc.dupe(u8, host_slice);
    errdefer alloc.free(host_str);

    const gaid = try alloc.create(GetAddrInfoData);
    errdefer alloc.destroy(gaid);
    gaid.* = .{
        .future = @ptrCast(python_c.py_newref(@as(*python_c.PyObject, @ptrCast(fut)))),
        .loop = python_c.py_newref(self),
        .host = host_str,
        .port = port,
        .family = family,
        .socket_type = socket_type,
        .proto = proto,
        .allocator = alloc,
        .dns_timeout = dns_timeout,
    };
    errdefer {
        python_c.py_decref(@ptrCast(gaid.future));
        python_c.py_decref(@ptrCast(gaid.loop));
    }

    gaid.python_payload = .{
        .traverse = &GetAddrInfoData.traverse,
    };
    const callback = CallbackManager.Callback{
        .func = &getaddrinfo_callback,
        .cleanup = null,
        .data = CallbackManager.CallbackData.init_python(gaid, &gaid.python_payload),
    };

    const address_list = try loop_data.dns.lookup(host_str, &callback, gaid.dns_timeout);
    if (address_list) |al| {
        // Result was in cache
        const py_res = try build_result_tuple(al, port, family, socket_type, proto);
        defer python_c.py_decref(py_res);
        const cached_future_data = utils.get_data_ptr(Future, fut);
        try Future.Python.Result.future_fast_set_result(cached_future_data, py_res);

        // Cleanup gaid and host_str since callback won't be called
        python_c.py_decref(@ptrCast(gaid.future));
        python_c.py_decref(@ptrCast(gaid.loop));
        alloc.free(host_str);
        alloc.destroy(gaid);
    }

    return fut;
}

pub fn loop_getaddrinfo(self: ?*LoopObject, args: ?[*]const ?PyObject, nargs: python_c.Py_ssize_t, knames: ?PyObject) callconv(.c) ?*FutureObject {
    return utils.execute_zig_function(
        z_loop_getaddrinfo,
        .{ self.?, args.?[0..@as(usize, @intCast(nargs))], knames },
    );
}
