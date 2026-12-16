const std = @import("std");

const python_c = @import("python_c");
const PyObject = *python_c.PyObject;

const utils = @import("utils");

const CallbackManager = @import("callback_manager");

const Loop = @import("../../../../main.zig");

const Future = @import("../../../../../future/main.zig");

const types = @import("types.zig");
const transport_mod = @import("transport.zig");
const interleave_mod = @import("interleave.zig");
const TransportCreationData = types.TransportCreationData;
const SocketConnectionData = types.SocketConnectionData;
const MultiConnectState = types.MultiConnectState;
const set_future_exception = Future.Python.Result.set_future_exception;
const interleave_address_list = interleave_mod.interleave_address_list;
const SocketData = types.SocketData;
const z_create_transport_and_set_future_result = transport_mod.z_create_transport_and_set_future_result;

fn raise_os_error(errno_val: std.posix.E, msg: [:0]const u8) error{PythonError} {
    const exc = python_c.PyObject_CallFunction(
        python_c.PyExc_OSError,
        "is\x00",
        @as(c_int, @intCast(@intFromEnum(errno_val))),
        msg.ptr,
    ) orelse return error.PythonError;
    python_c.PyErr_SetRaisedException(exc);
    return error.PythonError;
}

fn resolve_local_addresses(
    allocator: std.mem.Allocator,
    py_local_addr: PyObject,
    requested_family: i32,
    ipv6_supported: bool,
) ![]utils.Address {
    if (python_c.PyTuple_Check(py_local_addr) <= 0) {
        python_c.raise_python_type_error("local_addr must be a (host, port) tuple\x00");
        return error.PythonError;
    }
    const tuple_len = python_c.PyTuple_Size(py_local_addr);
    if (tuple_len != 2 and tuple_len != 4) {
        python_c.raise_python_value_error("local_addr must be a 2-tuple or 4-tuple\x00");
        return error.PythonError;
    }
    const py_lhost = python_c.PyTuple_GetItem(py_local_addr, 0) orelse return error.PythonError;
    const py_lport = python_c.PyTuple_GetItem(py_local_addr, 1) orelse return error.PythonError;

    const port: u16 = blk: {
        if (python_c.is_none(py_lport)) break :blk 0;
        const port_val = python_c.PyLong_AsInt(py_lport);
        if (port_val == -1 and python_c.PyErr_Occurred() != null) return error.PythonError;
        if (port_val < 0 or port_val > 65535) {
            python_c.raise_python_value_error("port must be 0-65535\x00");
            return error.PythonError;
        }
        break :blk @intCast(port_val);
    };

    var list: std.ArrayList(utils.Address) = .empty;
    errdefer list.deinit(allocator);

    const is_wildcard = blk: {
        if (python_c.is_none(py_lhost)) break :blk true;
        if (!python_c.unicode_check(py_lhost)) {
            python_c.raise_python_type_error("local_addr host must be a string or None\x00");
            return error.PythonError;
        }
        var lhost_len: python_c.Py_ssize_t = 0;
        const lhost_ptr = python_c.PyUnicode_AsUTF8AndSize(py_lhost, &lhost_len) orelse return error.PythonError;
        const lhost = lhost_ptr[0..@intCast(lhost_len)];
        if (lhost.len == 0) break :blk true;
        if (std.ascii.eqlIgnoreCase(lhost, "localhost")) {
            if (requested_family == 0 or requested_family == std.posix.AF.INET) {
                try list.append(allocator, utils.Address.initIp4(.{ 127, 0, 0, 1 }, port));
            }
            if (requested_family == std.posix.AF.INET6 or (requested_family == 0 and ipv6_supported)) {
                try list.append(allocator, utils.Address.initIp6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, port, 0, 0));
            }
            return list.toOwnedSlice(allocator);
        }
        break :blk false;
    };

    if (is_wildcard) {
        if (requested_family == 0 or requested_family == std.posix.AF.INET) {
            try list.append(allocator, utils.Address.initIp4(.{ 0, 0, 0, 0 }, port));
        }
        if (requested_family == std.posix.AF.INET6 or (requested_family == 0 and ipv6_supported)) {
            try list.append(allocator, utils.Address.initIp6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, port, 0, 0));
        }
        return list.toOwnedSlice(allocator);
    }

    const fam_hint: ?i32 = if (requested_family != 0) requested_family else null;
    const addr = utils.Address.fromPyAddr(py_local_addr, fam_hint) catch |err| switch (err) {
        error.PythonError => return error.PythonError,
        else => return raise_os_error(.ADDRNOTAVAIL, "Invalid local_addr\x00"),
    };
    if (requested_family != 0 and addr.any.family != requested_family) {
        return raise_os_error(.AFNOSUPPORT, "local_addr family does not match requested family\x00");
    }
    try list.append(allocator, addr);
    return list.toOwnedSlice(allocator);
}

fn create_socket_and_submit_connect_req(address: *const utils.Address, data: *SocketData, loop: *Loop) !usize {
    const flags = std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC;
    const mcs = data.multi_state;
    const socket_ret = std.os.linux.socket(address.any.family, flags, mcs.socket_proto);
    const socket_err = utils.getSyscallErrno(socket_ret);
    if (socket_err != .SUCCESS) {
        if (socket_err == .PROTONOSUPPORT or socket_err == .AFNOSUPPORT or socket_err == .PROTOTYPE or socket_err == .ACCES) {
            return raise_os_error(socket_err, "Socket creation failed\x00");
        }
        return utils.socketSyscallError(socket_err);
    }
    const socket_fd: std.posix.fd_t = @intCast(socket_ret);
    errdefer _ = std.os.linux.close(socket_fd);

    // BUG-479: Bind socket to matching local_addr candidate when specified.
    if (mcs.connection_data.local_addr_list) |local_addrs| {
        var bound = false;
        var last_bind_err: std.posix.E = .ADDRNOTAVAIL;
        for (local_addrs) |*laddr| {
            if (laddr.any.family != address.any.family) continue;
            const bind_ret = std.os.linux.bind(socket_fd, @ptrCast(&laddr.any), laddr.getOsSockLen());
            const bind_err = utils.getSyscallErrno(bind_ret);
            if (bind_err == .SUCCESS) {
                bound = true;
                break;
            }
            last_bind_err = bind_err;
        }
        if (!bound) {
            return raise_os_error(last_bind_err, "Cannot bind local_addr\x00");
        }
    }

    data.socket_fd = socket_fd;
    errdefer data.socket_fd = -1;

    const task_id = try Loop.Scheduling.IO.queue(&loop.io, .{
        .SocketConnect = .{
            .addr = &address.any,
            .len = address.getOsSockLen(),
            .socket_fd = socket_fd,
            .callback = .{
                .func = &socket_connected_callback,
                .cleanup = null,
                .data = CallbackManager.CallbackData.init_python(data, &data.python_payload),
            },
        },
    });

    return task_id;
}

fn submit_connect_for_address(mcs: *MultiConnectState, address: *const utils.Address, allocator: std.mem.Allocator, loop: *Loop) !void {
    const socket_data = try allocator.create(SocketData);
    // Single owner of socket_data on the error path. errdefer frees it exactly
    // once on any error return (including the later task_ids.append failure).
    // The success path transfers ownership to the io_uring callback chain, so
    // it must NOT be freed here.
    errdefer allocator.destroy(socket_data);
    socket_data.* = .{ .multi_state = mcs, .socket_fd = -1, .python_payload = .{
        .module_ptr = @ptrCast(mcs.connection_data.creation_data.loop.?),
        .callback_ptr = @ptrCast(mcs.connection_data.creation_data.future.?),
        .traverse = &SocketData.traverse,
    } };

    // BUG-412: reserve the bookkeeping slot BEFORE queueing the SQE. If this
    // fails, no kernel operation references socket_data yet, so the errdefer
    // can safely destroy it. appendAssumeCapacity below is infallible.
    try mcs.task_ids.ensureUnusedCapacity(allocator, 1);

    const task_id = create_socket_and_submit_connect_req(address, socket_data, loop) catch |err| {
        // Do NOT free socket_data here: the errdefer at the top of this
        // function already runs on every error return (including this one),
        // so freeing here would double-free. See BUG-04 class of defects.
        return err;
    };
    socket_data.task_id = task_id;
    mcs.task_ids.appendAssumeCapacity(task_id);
    mcs.pending += 1;
}

fn schedule_remaining_connects_callback(data: *const CallbackManager.CallbackData) !void {
    const mcs: *MultiConnectState = @ptrCast(@alignCast(data.user_data.?));
    // When a happy-eyeballs timer is scheduled, this callback owns `mcs`
    // teardown (BUG-120). The connect callbacks defer to us while
    // `timer_scheduled and !timer_fired`, because cancelling the timer still
    // enqueues this callback (it runs on fire OR on cancel). Freeing `mcs`
    // here — while it is still alive — avoids the use-after-free where the
    // success path freed `mcs` (when the first connect won) and this callback
    // then ran on the freed `mcs`.
    // BUG-336: the timer slot is freed before we run, so drop its id first.
    // A later factory-scheduled timer may already reuse that slot; leaving
    // the stale id behind would cancel the new occupant (deinit) or match
    // it spuriously.
    mcs.happy_timer_id = null;
    if (data.cancelled() or mcs.succeeded) {
        if (mcs.pending == 0) mcs.deinit();
        return;
    }

    mcs.timer_fired = true;
    // S4a: liveness is happy_timer_id != null (cleared above); retire the
    // historical scheduled flag with it so later `timer_scheduled and
    // !timer_fired` checks cannot desync. All evaluate identically.
    mcs.timer_scheduled = false;

    const connection_data = mcs.connection_data;
    const creation_data = connection_data.creation_data;
    const loop = creation_data.loop.?;
    const loop_data = utils.get_data_ptr(Loop, loop);
    const allocator = loop_data.allocator;

    const address_list = connection_data.address_list.?;
    for (address_list[1..]) |*addr| {
        submit_connect_for_address(mcs, addr, allocator, loop_data) catch |err| {
            // S4c: fail fast, then abort the round. The first connect is
            // still in flight and owns mcs until it completes — deinit here
            // would leave its SocketData dangling (UAF in removeTaskId).
            // Mark aborted (completions only close + count down, never
            // touch the resolved future) and cancel the pending connects;
            // the last completion tears mcs down.
            set_future_exception(err, creation_data.future.?) catch |e| {
                std.log.warn("abort set_future_exception failed: {s}", .{@errorName(e)});
            };
            mcs.aborted = true;
            for (mcs.task_ids.items) |task_id| {
                _ = Loop.Scheduling.IO.queue(&loop_data.io, .{ .CancelIO = task_id }) catch |e| std.log.warn("queue cancel failed: {s}", .{@errorName(e)});
            }
            if (mcs.pending == 0) mcs.deinit();
            return;
        };
    }
}

fn z_create_socket_connection(data: *SocketConnectionData) !void {
    // BUG-465: Register ownership cleanup at function entry before ANY fallible
    // operation (missing address_list, invalid interleave, interleave OOM,
    // all_errors conversion). Once `mcs` is created below, ownership transfers
    // to `MultiConnectState` and this errdefer disarms, preventing both leaks
    // on early failures and double-frees on post-handoff failures.
    var mcs_owns_connection_data = false;
    errdefer {
        if (!mcs_owns_connection_data) {
            data.deinit();
        }
    }

    const creation_data = data.creation_data;
    const raw_address_list = data.address_list orelse {
        python_c.raise_python_runtime_error("No addresses to connect to");
        return error.PythonError;
    };

    const loop = creation_data.loop.?;
    const loop_data = utils.get_data_ptr(Loop, loop);
    const allocator = loop_data.allocator;

    // BUG-479: Parse and apply family, proto, and local_addr options.
    const requested_family: i32 = blk: {
        const py_fam = creation_data.py_family orelse break :blk 0;
        if (python_c.is_none(py_fam)) break :blk 0;
        const val = python_c.PyLong_AsLong(py_fam);
        if (val == -1 and python_c.PyErr_Occurred() != null) return error.PythonError;
        const fam = try utils.checkedNarrow(i32, val, "invalid address family\x00");
        if (fam != 0 and fam != std.posix.AF.INET and fam != std.posix.AF.INET6) {
            return raise_os_error(.AFNOSUPPORT, "Address family not supported\x00");
        }
        break :blk fam;
    };

    const socket_proto: u32 = blk: {
        const py_p = creation_data.py_proto orelse break :blk std.os.linux.IPPROTO.TCP;
        if (python_c.is_none(py_p)) break :blk std.os.linux.IPPROTO.TCP;
        const val = python_c.PyLong_AsLong(py_p);
        if (val == -1 and python_c.PyErr_Occurred() != null) return error.PythonError;
        if (val < 0) {
            python_c.raise_python_value_error("invalid protocol\x00");
            return error.PythonError;
        }
        if (val == 0) break :blk std.os.linux.IPPROTO.TCP;
        break :blk try utils.checkedNarrow(u32, val, "invalid protocol\x00");
    };

    if (creation_data.py_local_addr) |py_la| {
        if (!python_c.is_none(py_la)) {
            const local_addrs = try resolve_local_addresses(
                allocator,
                py_la,
                requested_family,
                loop_data.dns.ipv6_supported,
            );
            if (local_addrs.len == 0) {
                allocator.free(local_addrs);
                return raise_os_error(.ADDRNOTAVAIL, "No matching local_addr candidates\x00");
            }
            if (data.local_addr_list) |old_la| allocator.free(old_la);
            data.local_addr_list = local_addrs;
        }
    }

    // Filter target addresses by requested_family and (if present) local_addr families.
    var address_list = raw_address_list;
    if (requested_family != 0 or data.local_addr_list != null) {
        var filtered: std.ArrayList(utils.Address) = .empty;
        errdefer filtered.deinit(allocator);
        for (raw_address_list) |addr| {
            if (requested_family != 0 and addr.any.family != requested_family) continue;
            if (data.local_addr_list) |local_addrs| {
                var family_match = false;
                for (local_addrs) |laddr| {
                    if (laddr.any.family == addr.any.family) {
                        family_match = true;
                        break;
                    }
                }
                if (!family_match) continue;
            }
            try filtered.append(allocator, addr);
        }
        const filtered_slice = try filtered.toOwnedSlice(allocator);
        allocator.free(raw_address_list);
        data.address_list = filtered_slice;
        address_list = filtered_slice;
        if (address_list.len == 0) {
            return raise_os_error(.AFNOSUPPORT, "No matching addresses for requested family or local_addr\x00");
        }
    }

    const interleave: usize = blk: {
        const py_interleave = creation_data.py_interleave orelse break :blk 0;
        const value = python_c.PyLong_AsUnsignedLongLong(py_interleave);
        if (@as(c_longlong, @bitCast(value)) == -1) {
            if (python_c.PyErr_Occurred()) |_| {
                return error.PythonError;
            }
        }
        break :blk @intCast(value);
    };

    if (interleave > 0) {
        try interleave_address_list(allocator, address_list, interleave);
    }

    const all_errors: bool = blk: {
        const py_all_errors = creation_data.py_all_errors orelse break :blk false;
        const rc = python_c.PyObject_IsTrue(py_all_errors);
        if (rc < 0) return error.PythonError;
        break :blk rc == 1;
    };

    const mcs = try MultiConnectState.init(allocator, data, all_errors);
    mcs.socket_proto = socket_proto;
    errdefer {
        if (mcs.pending == 0) {
            mcs.deinit();
        } else {
            // S4d: connects are in flight — their SocketData borrows mcs,
            // so deinit here would UAF in removeTaskId. Abort instead: the
            // caller fails the future on this error path, completions only
            // close + count down (see aborted), and the last one tears
            // mcs down. Cancel the pending connects; they are live.
            mcs.aborted = true;
            for (mcs.task_ids.items) |task_id| {
                _ = Loop.Scheduling.IO.queue(&loop_data.io, .{ .CancelIO = task_id }) catch |e| std.log.warn("queue cancel failed: {s}", .{@errorName(e)});
            }
        }
    }
    mcs_owns_connection_data = true;

    var delay: f64 = 0.25;
    if (creation_data.py_happy_eyeballs_delay) |py_delay| {
        if (interleave == 0) {
            try interleave_address_list(allocator, address_list, 1);
        }
        delay = python_c.PyFloat_AsDouble(py_delay);
        if (python_c.PyErr_Occurred() != null) return error.PythonError;
        if (!std.math.isFinite(delay) or delay < 0.0) {
            delay = 0;
        } else {
            const eps = comptime std.math.floatEps(f64);
            // BUG-51: Use `@abs(delay + 1.0) < eps` (symmetric)
            // instead of `(delay + 1.0) < eps` (asymmetric). The
            // previous check only caught values where delay+1.0 was
            // very slightly above 0; values like -0.9999 (delay+1.0
            // = 0.0001, > eps) would not be caught.
            if (@abs(delay + 1.0) < eps) {
                delay = 0;
            }
        }
    }

    if (address_list.len == 0) {
        // S4b: nothing was ever submitted (pending == 0), so resolve the
        // future first — exactly like the all-connects-failed path below —
        // and then tear mcs down explicitly. A bare return would skip the
        // errdefer (success path) and leak mcs + connection_data.
        python_c.raise_python_runtime_error("No addresses resolved");
        try set_future_exception(error.PythonError, creation_data.future.?);
        mcs.deinit();
        return;
    }

    const port: u16 = blk: {
        const py_port = creation_data.py_port orelse break :blk 0;
        const value = python_c.PyLong_AsInt(py_port);
        if (value == -1) {
            if (python_c.PyErr_Occurred()) |_| return error.PythonError;
        }
        // BUG-361: negative/huge ports panicked the u16 narrowing.
        if (value < 0 or value > 65535) {
            python_c.raise_python_value_error("port must be 0-65535\x00");
            return error.PythonError;
        }
        break :blk @intCast(value);
    };
    for (address_list) |*addr| {
        addr.setPort(port);
    }

    // Submit first address immediately
    try submit_connect_for_address(mcs, &address_list[0], allocator, loop_data);

    // Schedule remaining addresses after happy eyeballs delay
    if (address_list.len > 1 and delay > 0) {
        const callback = CallbackManager.Callback{
            .func = &schedule_remaining_connects_callback,
            .cleanup = null,
            .data = CallbackManager.CallbackData.init_python(mcs, &mcs.python_payload),
        };
        const max_delay_secs: f64 = @floatFromInt(std.math.maxInt(std.posix.time_t) - 1_000_000_000);
        const safe_delay = @min(delay, max_delay_secs);
        const sec_f = @floor(safe_delay);
        const seconds: u64 = @intFromFloat(sec_f);
        const frac = @max(0.0, safe_delay - sec_f);
        const nanoseconds: u64 = @intFromFloat(@min(999_999_999.0, frac * 1e9));
        const duration: std.os.linux.timespec = .{
            .sec = @intCast(seconds),
            .nsec = @intCast(nanoseconds),
        };
        const timer_task_id = try Loop.Scheduling.IO.queue(&loop_data.io, .{
            .WaitTimer = .{
                .duration = duration,
                .delay_type = .Relative,
                .callback = callback,
            },
        });
        // BUG-336: tracked separately from task_ids (see happy_timer_id).
        mcs.happy_timer_id = timer_task_id;
        mcs.timer_scheduled = true;
    } else {
        // Submit all remaining immediately (no delay)
        for (address_list[1..]) |*addr| {
            try submit_connect_for_address(mcs, addr, allocator, loop_data);
        }
    }
}

pub fn create_socket_connection(data: *const CallbackManager.CallbackData) !void {
    const socket_creation_data: *SocketConnectionData = @ptrCast(@alignCast(data.user_data.?));
    // Capture the future handle up front: any failure path below may free
    // `connection_data` (and the `creation_data` it embeds), so we must not read
    // `socket_creation_data.creation_data.future` after such a free.
    const fut = socket_creation_data.creation_data.future.?;
    // BUG-456: Keep our own strong reference to `fut` across deinit() and
    // z_create_socket_connection() (which may deinit `socket_creation_data` /
    // `mcs` on error), so `set_future_exception(..., fut)` never UAFs when the
    // caller dropped its reference to the future.
    python_c.py_incref(@ptrCast(fut));
    defer python_c.py_decref(@ptrCast(fut));

    // `connection_data` is owned by this callback until `z_create_socket_connection`
    // succeeds in creating the `MultiConnectState` (which then owns it and frees it in
    // `MultiConnectState.deinit`). On cancellation before that handoff we still own it
    // and must free it here; any failure *inside* `z_create_socket_connection` is owned
    // there (it frees `connection_data` directly, or lets `mcs.deinit` do so). We must
    // NOT free `connection_data` on the error path, or it would be freed twice.
    if (data.cancelled()) {
        python_c.raise_python_runtime_error("Event for socket creation cancelled");
        socket_creation_data.deinit();
        return set_future_exception(error.PythonError, fut);
    }

    z_create_socket_connection(socket_creation_data) catch |err| {
        return set_future_exception(err, fut);
    };
}

// -----------------------------------------------------------------
// STEP#4: Socket connected (or failed to connect)

/// Remove a completed task from the pending list (swap-remove). Completed
/// tasks must never be cancelled: their slot is already freed and may be
/// reused by unrelated later work (BUG-336).
fn removeTaskId(mcs: *MultiConnectState, task_id: usize) void {
    for (mcs.task_ids.items, 0..) |id, idx| {
        if (id == task_id) {
            _ = mcs.task_ids.swapRemove(idx);
            return;
        }
    }
}

fn socket_connected_callback(data: *const CallbackManager.CallbackData) !void {
    const socket_data: *SocketData = @ptrCast(@alignCast(data.user_data.?));
    const mcs = socket_data.multi_state;
    const fd = socket_data.socket_fd;
    // BUG-336: this request is complete — drop its id so the success-path
    // and deinit CancelIO rounds only hit still-pending connects. The freed
    // slot can be reused (e.g. by a factory-scheduled call_later timer)
    // before those cancels execute; cancelling the stale id would kill the
    // new occupant and fire its callback immediately.
    const completed_id = socket_data.task_id;
    removeTaskId(mcs, completed_id);

    const creation_data = mcs.connection_data.creation_data;
    const loop = creation_data.loop.?;
    const loop_data = utils.get_data_ptr(Loop, loop);
    const allocator = loop_data.allocator;
    allocator.destroy(socket_data);

    mcs.pending -= 1;

    // S4c/S4d: the round was aborted — the future is already resolved and
    // mcs is owed to this last completion. Never touch the future or
    // create a transport; just drop the fd and count down to teardown.
    if (mcs.aborted) {
        if (fd >= 0) _ = std.os.linux.close(fd);
        if (!(mcs.timer_scheduled and !mcs.timer_fired) and mcs.pending == 0) mcs.deinit();
        return;
    }

    if (mcs.succeeded or data.cancelled()) {
        if (fd >= 0) _ = std.os.linux.close(fd);
        if (!(mcs.timer_scheduled and !mcs.timer_fired) and mcs.pending == 0) mcs.deinit();
        return;
    }

    const io_uring_res = data.io_uring_res();
    const io_uring_err = data.io_uring_err();

    if (io_uring_err != .SUCCESS or io_uring_res < 0) {
        // BUG-359: close the failed socket immediately — the fallible
        // exception bookkeeping below must not be able to skip the close
        // (cleanup_socket_connected_callback only destroys the struct; it
        // does not close the fd).
        if (fd >= 0) _ = std.os.linux.close(fd);
        // BUG-359: when this is the final pending connect (and no
        // happy-eyeballs timer is waiting to fire), mcs must be torn down
        // on every exit path, including if the all_errors bookkeeping
        // below fails.
        defer if (mcs.pending == 0 and !(mcs.timer_scheduled and !mcs.timer_fired)) {
            mcs.deinit();
        };

        if (mcs.all_errors) {
            const errno_val = if (io_uring_res < 0) -io_uring_res else @intFromEnum(io_uring_err);
            const exc = python_c.PyObject_CallFunction(python_c.PyExc_OSError, "is\x00", @as(c_int, @intCast(errno_val)), "Connect call failed\x00") orelse return error.PythonError;
            defer python_c.py_decref(exc);
            if (python_c.PyList_Append(mcs.exceptions.?, exc) != 0) return error.PythonError;
        }

        mcs.failed_count += 1;

        if (mcs.pending == 0) {
            if (mcs.timer_scheduled and !mcs.timer_fired) {
                // The happy-eyeballs timer callback owns the final
                // teardown in this state.
                return;
            }

            const future = creation_data.future.?;
            const future_data = utils.get_data_ptr(Future, future);

            if (mcs.all_errors) {
                const builtins = python_c.PyImport_ImportModule("builtins\x00") orelse return error.PythonError;
                defer python_c.py_decref(builtins);
                const exc_group_cls = python_c.PyObject_GetAttrString(builtins, "ExceptionGroup\x00") orelse return error.PythonError;
                defer python_c.py_decref(exc_group_cls);

                const msg = python_c.PyUnicode_FromString("Multiple connection failures\x00") orelse return error.PythonError;
                defer python_c.py_decref(msg);

                const exc_group = python_c.PyObject_CallFunctionObjArgs(exc_group_cls, msg, mcs.exceptions.?, @as(?*python_c.PyObject, null)) orelse return error.PythonError;
                defer python_c.py_decref(exc_group);

                // BUG-359: a cancelled/finished future raised
                // InvalidStateError here and skipped mcs.deinit().
                if (future_data.status == .pending) {
                    try Future.Python.Result.future_fast_set_exception(@ptrCast(future), future_data, exc_group);
                }
            } else {
                const errno_val = if (io_uring_res < 0) -io_uring_res else @intFromEnum(io_uring_err);
                const exc = python_c.PyObject_CallFunction(
                    python_c.PyExc_OSError,
                    "is\x00",
                    @as(c_int, @intCast(errno_val)),
                    "Connect call failed\x00",
                ) orelse {
                    const exc = python_c.PyErr_GetRaisedException() orelse return error.PythonError;
                    defer python_c.py_decref(exc);
                    if (future_data.status == .pending) {
                        try Future.Python.Result.future_fast_set_exception(
                            @ptrCast(future),
                            future_data,
                            exc,
                        );
                    }
                    return error.PythonError;
                };
                defer python_c.py_decref(exc);
                // BUG-359: see the all_errors branch — never leak mcs on a
                // non-pending future.
                if (future_data.status == .pending) {
                    try Future.Python.Result.future_fast_set_exception(@ptrCast(future), future_data, exc);
                }
            }
        }
        return;
    }

    // Success — mark and create transport (synchronous)
    mcs.succeeded = true;

    // task_ids holds only still-pending connects (the winner removed
    // itself above). Cancel the still-armed happy-eyeballs timer as well
    // so its callback runs the BUG-120 teardown path.
    for (mcs.task_ids.items) |task_id| {
        _ = loop_data.io.queue(.{ .CancelIO = task_id }) catch |err| std.log.warn("queue cancel failed: {s}", .{@errorName(err)});
    }
    if (mcs.timer_scheduled and !mcs.timer_fired) {
        if (mcs.happy_timer_id) |timer_id| {
            _ = loop_data.io.queue(.{ .CancelIO = timer_id }) catch |err| std.log.warn("queue cancel failed: {s}", .{@errorName(err)});
        }
    }

    const fut = creation_data.future orelse {
        if (!(mcs.timer_scheduled and !mcs.timer_fired) and mcs.pending == 0) mcs.deinit();
        return error.PythonError;
    };
    // BUG-456: Hold our own strong reference to `fut` across `mcs.deinit()` so
    // `set_future_exception(..., fut)` never UAFs when `mcs` held the last ref.
    python_c.py_incref(@ptrCast(fut));
    defer python_c.py_decref(@ptrCast(fut));
    const protocol_factory = creation_data.protocol_factory orelse {
        if (!(mcs.timer_scheduled and !mcs.timer_fired) and mcs.pending == 0) mcs.deinit();
        return set_future_exception(error.PythonError, fut);
    };

    var transport_creation_data = TransportCreationData{
        .protocol_factory = protocol_factory,
        .future = fut,
        .loop = loop,
        .socket_fd = fd,
        .zero_copying = false,
        .fd_created = true,
    };
    defer {
        if (transport_creation_data.fd_created) {
            _ = std.os.linux.close(@intCast(transport_creation_data.socket_fd));
        }
    }

    z_create_transport_and_set_future_result(&transport_creation_data) catch |err| {
        if (!(mcs.timer_scheduled and !mcs.timer_fired) and mcs.pending == 0) mcs.deinit();
        return set_future_exception(err, fut);
    };
    transport_creation_data.fd_created = false;
    if (!(mcs.timer_scheduled and !mcs.timer_fired) and mcs.pending == 0) mcs.deinit();
    return;
}

// -----------------------------------------------------------------
// STEP#5: Create transport and set future result
