const std = @import("std");
const builtin = @import("builtin");

const python_c = @import("python_c");
const PyObject = *python_c.PyObject;

const utils = @import("utils");

pub const ExceptionHandler = *const fn (anyerror, ?*anyopaque, ?*python_c.PyObject, ?PyObject) anyerror!void;

pub inline fn nanoTime() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub const DebugState = struct {
    slow_callback_duration: f64,
};

pub const WarningHandler = *const fn (duration: f64, ?*python_c.PyObject, ?*anyopaque) void;

pub const PythonPayload = extern struct {
    module_ptr: ?*python_c.PyObject = null,
    callback_ptr: ?PyObject = null,
    traverse: ?*const fn (ptr: ?*anyopaque, visit: ?*anyopaque, arg: ?*anyopaque) c_int = null,
};

pub const CallbackData = struct {
    user_data: ?*anyopaque,
    payload: usize = 0,

    pub inline fn io_uring_res(self: CallbackData) i32 {
        if ((self.payload & 1) == 0) return 0;
        const val = (self.payload >> 3) & 0xFFFFFFFF;
        return @bitCast(@as(u32, @intCast(val)));
    }

    pub inline fn io_uring_err(self: CallbackData) std.os.linux.E {
        if ((self.payload & 1) == 0) return .SUCCESS;
        const val = (self.payload >> 35) & 0xFFFF;
        // Avoid panic on unknown errno values.
        return std.enums.fromInt(std.os.linux.E, @as(@typeInfo(std.os.linux.E).@"enum".tag_type, @intCast(val))) orelse .INVAL;
    }

    pub inline fn module_ptr(self: CallbackData) ?*python_c.PyObject {
        if ((self.payload & 1) != 0) return null;
        const ptr_val = self.payload & ~@as(usize, 7);
        if (ptr_val == 0) return null;
        const py: *PythonPayload = @ptrFromInt(ptr_val);
        return py.module_ptr;
    }

    pub inline fn callback_ptr(self: CallbackData) ?PyObject {
        if ((self.payload & 1) != 0) return null;
        const ptr_val = self.payload & ~@as(usize, 7);
        if (ptr_val == 0) return null;
        const py: *PythonPayload = @ptrFromInt(ptr_val);
        return py.callback_ptr;
    }

    pub inline fn traverse(self: CallbackData) ?*const fn (ptr: ?*anyopaque, visit: ?*anyopaque, arg: ?*anyopaque) c_int {
        if ((self.payload & 1) != 0) return null;
        const ptr_val = self.payload & ~@as(usize, 7);
        if (ptr_val == 0) return null;
        const py: *PythonPayload = @ptrFromInt(ptr_val);
        return py.traverse;
    }

    pub inline fn cancelled(self: CallbackData) bool {
        return (self.payload & 2) != 0;
    }

    pub inline fn batch_dispatched(self: CallbackData) bool {
        return (self.payload & 4) != 0;
    }

    pub inline fn set_cancelled(self: *CallbackData, value: bool) void {
        if (value) {
            self.payload |= 2;
        } else {
            self.payload &= ~@as(usize, 2);
        }
    }

    pub inline fn set_batch_dispatched(self: *CallbackData, value: bool) void {
        if (value) {
            self.payload |= 4;
        } else {
            self.payload &= ~@as(usize, 4);
        }
    }

    pub inline fn set_io(self: *CallbackData, res: i32, err: std.os.linux.E) void {
        const flags = self.payload & 6; // preserve cancelled and batch_dispatched
        const res_u: usize = @as(u32, @bitCast(res));
        const err_u: usize = @intFromEnum(err);
        self.payload = 1 | flags | (res_u << 3) | (err_u << 35);
    }

    pub inline fn set_python(self: *CallbackData, py: ?*PythonPayload) void {
        const flags = self.payload & 6; // preserve cancelled and batch_dispatched
        if (py) |p| {
            const ptr_val = @intFromPtr(p);
            std.debug.assert((ptr_val & 7) == 0); // Must be 8-byte aligned
            self.payload = ptr_val | flags; // tag is 0
        } else {
            self.payload = flags; // tag is 0, payload is null
        }
    }

    pub inline fn init_python(user_data: ?*anyopaque, py: ?*PythonPayload) CallbackData {
        var data = CallbackData{ .user_data = user_data, .payload = 0 };
        data.set_python(py);
        return data;
    }

    pub inline fn init_io(user_data: ?*anyopaque, res: i32, err: std.os.linux.E) CallbackData {
        var data = CallbackData{ .user_data = user_data, .payload = 1 };
        data.set_io(res, err);
        return data;
    }
};

pub const GenericCallback = *const fn (data: *const CallbackData) anyerror!void;
pub const GenericCleanUpCallback = *const fn (user_data: ?*anyopaque) void;

pub const Callback = struct {
    func: GenericCallback,
    cleanup: ?GenericCleanUpCallback,
    data: CallbackData,
};

fn ceilPowerOfTwo(val: usize) !usize {
    if (val <= 1) return 1;
    // The next power of two above the largest representable power of two
    // overflows. Reject it instead of wrapping to 0 (BUG-404).
    if (val > (@as(usize, 1) << (@bitSizeOf(usize) - 1))) return error.OutOfMemory;
    var x = val - 1;
    x |= x >> 1;
    x |= x >> 2;
    x |= x >> 4;
    x |= x >> 8;
    x |= x >> 16;
    if (@sizeOf(usize) == 8) {
        x |= x >> 32;
    }
    return x + 1;
}

pub const DynamicRingBuffer = struct {
    const Self = @This();

    callbacks: []Callback = &.{},
    executed: []std.atomic.Value(bool) = &.{},
    capacity: usize = 0,
    read_idx: usize = 0,
    write_idx: usize = 0,
    allocator: std.mem.Allocator = undefined,

    pub fn init(self: *Self, allocator: std.mem.Allocator, capacity: usize) !void {
        const actual_capacity = try ceilPowerOfTwo(capacity);
        self.callbacks = try allocator.alloc(Callback, actual_capacity);
        errdefer allocator.free(self.callbacks);
        self.executed = try allocator.alloc(std.atomic.Value(bool), actual_capacity);
        for (self.executed) |*e| {
            e.* = std.atomic.Value(bool).init(false);
        }
        self.capacity = actual_capacity;
        self.read_idx = 0;
        self.write_idx = 0;
        self.allocator = allocator;
    }

    pub fn deinit(self: *Self) void {
        self.allocator.free(self.callbacks);
        self.allocator.free(self.executed);
        self.* = undefined;
    }

    pub inline fn is_full(self: *const Self) bool {
        return (@atomicLoad(usize, &self.write_idx, .acquire) - @atomicLoad(usize, &self.read_idx, .acquire)) == self.capacity;
    }

    pub inline fn is_empty(self: *const Self) bool {
        return @atomicLoad(usize, &self.read_idx, .acquire) == @atomicLoad(usize, &self.write_idx, .acquire);
    }

    pub inline fn count(self: *const Self) usize {
        return @atomicLoad(usize, &self.write_idx, .acquire) - @atomicLoad(usize, &self.read_idx, .acquire);
    }

    fn grow(self: *Self) !void {
        const old_cap = self.capacity;
        if (old_cap > std.math.maxInt(usize) / 2) return error.OutOfMemory;
        const new_cap = old_cap * 2;
        const n = self.count();

        const new_callbacks = try self.allocator.alloc(Callback, new_cap);
        errdefer self.allocator.free(new_callbacks);
        const new_executed = try self.allocator.alloc(std.atomic.Value(bool), new_cap);
        errdefer self.allocator.free(new_executed);

        var i: usize = 0;
        var idx = self.read_idx;
        const mask = old_cap - 1;
        while (i < n) : ({
            i += 1;
            idx += 1;
        }) {
            const old_idx = idx & mask;
            new_callbacks[i] = self.callbacks[old_idx];
            new_executed[i] = std.atomic.Value(bool).init(self.executed[old_idx].load(.acquire));
        }
        for (new_executed[n..new_cap]) |*e| {
            e.* = std.atomic.Value(bool).init(false);
        }

        self.allocator.free(self.callbacks);
        self.allocator.free(self.executed);

        self.callbacks = new_callbacks;
        self.executed = new_executed;
        self.capacity = new_cap;
        self.read_idx = 0;
        self.write_idx = n;
    }

    pub fn try_push(self: *Self, callback: Callback) bool {
        const w_idx = @atomicLoad(usize, &self.write_idx, .acquire);
        const r_idx = @atomicLoad(usize, &self.read_idx, .acquire);
        if ((w_idx - r_idx) == self.capacity) return false;

        const idx = w_idx & (self.capacity - 1);
        self.callbacks[idx] = callback;
        self.executed[idx].store(false, .release);

        @atomicStore(usize, &self.write_idx, w_idx + 1, .release);
        return true;
    }

    pub fn push(self: *Self, callback: Callback) !void {
        if (!self.try_push(callback)) {
            return error.RingBufferOverflow;
        }
    }

    pub fn push_or_grow(self: *Self, callback: Callback) !void {
        if (!self.try_push(callback)) {
            try self.grow();
            if (!self.try_push(callback)) {
                return error.RingBufferOverflow;
            }
        }
    }

    pub fn next(self: *Self) ?*Callback {
        const r_idx = @atomicLoad(usize, &self.read_idx, .acquire);
        const w_idx = @atomicLoad(usize, &self.write_idx, .acquire);
        if (r_idx == w_idx) return null;

        const idx = r_idx & (self.capacity - 1);
        return &self.callbacks[idx];
    }

    pub inline fn consume(self: *Self) void {
        const r_idx = @atomicLoad(usize, &self.read_idx, .acquire);
        const idx = r_idx & (self.capacity - 1);
        self.executed[idx].store(true, .release);
        @atomicStore(usize, &self.read_idx, r_idx + 1, .release);
    }

    pub fn reset(self: *Self) void {
        // BUG-418: O(1) reset. The old implementation swept the executed
        // flags across the WHOLE capacity (~524288 slots by default,
        // ~100µs of atomic stores per call) and ran on every idle tick —
        // the dominant cost of the executor-completion wake path. The
        // flags are only ever read for the live span [read_idx,
        // write_idx) (traverse/grow), which is empty after the index
        // reset, and every push re-initializes its own slot's flag, so
        // the sweep was pure waste.
        @atomicStore(usize, &self.read_idx, 0, .release);
        @atomicStore(usize, &self.write_idx, 0, .release);
    }

    pub fn traverse(self: *const Self, visit: python_c.visitproc, arg: ?*anyopaque) c_int {
        const r_idx = @atomicLoad(usize, &self.read_idx, .acquire);
        const w_idx = @atomicLoad(usize, &self.write_idx, .acquire);

        const mask = self.capacity - 1;
        var i = r_idx;
        while (i < w_idx) : (i += 1) {
            const idx = i & mask;
            if (self.executed[idx].load(.acquire)) continue;

            const callback = &self.callbacks[idx];
            // BUG-457: Traverse only via callback.data.traverse(), which visits
            // owned Python references. module_ptr and callback_ptr are borrowed
            // debug/error-context aliases; visiting them over-decrements gc_refs
            // and can cause cyclic GC to tp_clear a live Loop.
            if (callback.data.traverse()) |t| {
                const vret = t(callback.data.user_data, @ptrCast(@constCast(visit)), arg);
                if (vret != 0) return vret;
            }
        }
        return 0;
    }
};

pub const ReadyTasksQueueCapacity = 524288;

inline fn get_adaptive_yield_threshold(initial_count: usize) usize {
    if (initial_count <= 64) {
        return 64;
    } else if (initial_count <= 256) {
        return 128;
    } else if (initial_count <= 1024) {
        return 256;
    } else {
        return 512;
    }
}

pub fn execute_dynamic_ring_buffer(ring: *DynamicRingBuffer, comptime exception_handler: ?ExceptionHandler, exception_handler_data: ?*anyopaque, comptime debug: bool, warning_handler: ?WarningHandler, debug_state: ?*const DebugState) !usize {
    if (ring.is_empty()) return 0;

    var callbacks_executed: usize = 0;
    var yield_counter: usize = 0;
    const yield_threshold = get_adaptive_yield_threshold(ring.count());

    while (ring.next()) |cb_ptr| {
        const callback = cb_ptr.*;
        const mod = callback.data.module_ptr();
        const cb = callback.data.callback_ptr();

        if (debug) {
            if (mod) |m| {
                python_c.py_incref(m);
                if (cb) |c| python_c.py_incref(c);
            }
        }

        const start_time = if (debug) nanoTime() else 0;

        // Consume BEFORE calling callback: if the callback frees user_data
        // and triggers GC, the ring buffer slot is already marked consumed
        // so GC traversal won't access dangling pointers.
        ring.consume();

        callback.func(&callback.data) catch |err| {
            defer {
                if (debug) {
                    if (mod) |m| {
                        python_c.py_decref(m);
                        if (cb) |c| python_c.py_decref(c);
                    }
                }
                if (callback.cleanup) |cleanup| {
                    cleanup(callback.data.user_data);
                }
            }

            if (err == error.PythonError) {
                if (python_c.PyErr_Occurred()) |exc| {
                    if (python_c.PyErr_GivenExceptionMatches(exc, python_c.PyExc_KeyboardInterrupt.?) != 0 or
                        python_c.PyErr_GivenExceptionMatches(exc, python_c.PyExc_SystemExit.?) != 0)
                    {
                        return err;
                    }
                }
            }

            defer {
                callbacks_executed += 1;
            }

            const handler = exception_handler orelse return err;
            handler(err, exception_handler_data, if (debug) mod else null, if (debug) cb else null) catch |err2| {
                return err2;
            };
            continue;
        };

        if (debug) {
            const end_time = nanoTime();
            const duration = @as(f64, @floatFromInt(end_time - start_time)) / 1e9;
            const ds = debug_state.?;
            if (duration >= ds.slow_callback_duration) {
                if (warning_handler) |wh| {
                    wh(duration, mod, exception_handler_data);
                }
            }
            if (mod) |m| {
                python_c.py_decref(m);
                if (cb) |c| python_c.py_decref(c);
            }
        }

        callbacks_executed += 1;

        yield_counter += 1;
        if (!builtin.is_test and yield_counter >= yield_threshold) {
            yield_counter = 0;
            const ts = python_c.PyEval_SaveThread();
            _ = python_c.PyEval_RestoreThread(ts);
        }
    }

    return callbacks_executed;
}

pub fn release_dynamic_ring_buffer(
    ring: *DynamicRingBuffer,
) void {
    while (ring.next()) |cb_ptr| {
        var callback = cb_ptr.*;
        ring.consume();
        callback.data.set_cancelled(true);
        callback.func(&callback.data) catch |err| {
            std.log.err("callback error in release: {s}", .{@errorName(err)});
            // BUG-462: Clear any Python exception left on the thread state
            // before running cleanup (whose py_decref can invoke Python
            // destructors) and before loop.close() returns to Python.
            if (!builtin.is_test and (err == error.PythonError or python_c.PyErr_Occurred() != null)) {
                python_c.PyErr_Clear();
            }
            if (callback.cleanup) |cleanup| {
                cleanup(callback.data.user_data);
            }
        };
    }
}

// ---- Tests ----

fn test_callback(data: *const CallbackData) !void {
    if (data.cancelled()) return;

    const executed_ptr: *usize = @ptrCast(@alignCast(data.user_data.?));
    executed_ptr.* += 1;
    return;
}

fn test_callback2(_: *const CallbackData) !void {
    return error.Test;
}

fn test_exception_handler(err: anyerror, data: ?*anyopaque, _: ?*python_c.PyObject, _: ?PyObject) !void {
    try std.testing.expectEqual(error.Test, err);

    const executed_ptr: *usize = @ptrCast(@alignCast(data.?));
    executed_ptr.* += 1;
}

test "Callback and CallbackData compact sizes" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(CallbackData));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(Callback));
}

test "DynamicRingBuffer basic properties" {
    var rb: DynamicRingBuffer = undefined;
    try rb.init(std.testing.allocator, 8);
    defer rb.deinit();

    try std.testing.expect(rb.is_empty());
    try std.testing.expect(!rb.is_full());
    try std.testing.expectEqual(@as(usize, 0), rb.count());

    @atomicStore(usize, &rb.write_idx, 4, .release);
    try std.testing.expect(!rb.is_empty());
    try std.testing.expect(!rb.is_full());
    try std.testing.expectEqual(@as(usize, 4), rb.count());

    @atomicStore(usize, &rb.write_idx, 8, .release);
    try std.testing.expect(rb.is_full());
    try std.testing.expectEqual(@as(usize, 8), rb.count());

    @atomicStore(usize, &rb.read_idx, 4, .release);
    try std.testing.expect(!rb.is_full());
    try std.testing.expectEqual(@as(usize, 4), rb.count());

    @atomicStore(usize, &rb.read_idx, 8, .release);
    try std.testing.expect(rb.is_empty());
    try std.testing.expectEqual(@as(usize, 0), rb.count());
}

test "DynamicRingBuffer push and execute" {
    var rb: DynamicRingBuffer = undefined;
    try rb.init(std.testing.allocator, 4);
    defer rb.deinit();

    var executed: usize = 0;
    const callback = Callback{ .func = &test_callback, .cleanup = null, .data = .{ .user_data = &executed } };

    try std.testing.expect(rb.try_push(callback));
    try std.testing.expectEqual(@as(usize, 1), rb.count());
    try std.testing.expect(!rb.executed[0].load(.acquire));

    try std.testing.expect(rb.try_push(callback));
    try std.testing.expect(rb.try_push(callback));
    try std.testing.expect(rb.try_push(callback));
    try std.testing.expect(!rb.try_push(callback)); // full

    try std.testing.expectEqual(@as(usize, 4), rb.count());

    const executed_count = try execute_dynamic_ring_buffer(&rb, null, null, false, null, null);
    try std.testing.expectEqual(@as(usize, 4), executed_count);
    try std.testing.expectEqual(@as(usize, 4), executed);
    try std.testing.expect(rb.is_empty());

    rb.reset();
    try std.testing.expectEqual(@as(usize, 0), rb.read_idx);
    try std.testing.expectEqual(@as(usize, 0), rb.write_idx);
    // BUG-418: reset() is O(1) — only the indices reset. The stale
    // `executed` flags outside the (now empty) live span are never read:
    // traverse() visits only [read_idx, write_idx) and every push
    // re-initializes its own slot's flag. Verify traverse observes
    // nothing after the reset.
    var visit_count: usize = 0;
    const vret = rb.traverse(mock_visit, @ptrCast(&visit_count));
    try std.testing.expectEqual(@as(c_int, 0), vret);
    try std.testing.expectEqual(@as(usize, 0), visit_count);
}

test "BUG-418: ready-queue reset is O(1), not a capacity sweep" {
    // The ready-tasks queues default to ReadyTasksQueueCapacity (524288)
    // slots. The old reset() swept every `executed` flag across the whole
    // capacity on every idle tick (~100µs per call) — the dominant cost of
    // the executor-completion wake path. 1000 resets must stay in the
    // millisecond range.
    var dummy_count: usize = 0;
    var rb: DynamicRingBuffer = undefined;
    try rb.init(std.testing.allocator, 256);
    defer rb.deinit();
    while (rb.capacity < ReadyTasksQueueCapacity) try rb.grow();

    const callback = Callback{ .func = &test_callback, .cleanup = null, .data = .{ .user_data = @ptrCast(@alignCast(&dummy_count)) } };
    try rb.push(callback);
    _ = try execute_dynamic_ring_buffer(&rb, null, null, false, null, null);

    var ts0: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts0);
    const t0_ns: i64 = @as(i64, @intCast(ts0.sec)) * 1_000_000_000 + @as(i64, @intCast(ts0.nsec));
    for (0..1000) |_| {
        rb.reset();
    }
    var ts1: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts1);
    const t1_ns: i64 = @as(i64, @intCast(ts1.sec)) * 1_000_000_000 + @as(i64, @intCast(ts1.nsec));

    // Pre-fix: 1000 x ~120µs ≈ 120ms. Post-fix: microseconds.
    try std.testing.expect((t1_ns - t0_ns) < 50_000_000);
}

test "DynamicRingBuffer handle exceptions" {
    var rb: DynamicRingBuffer = undefined;
    try rb.init(std.testing.allocator, 4);
    defer rb.deinit();

    var executed: usize = 0;
    var exceptions: usize = 0;

    const cb1 = Callback{ .func = &test_callback, .cleanup = null, .data = .{ .user_data = &executed } };
    const cb2 = Callback{ .func = &test_callback2, .cleanup = null, .data = .{ .user_data = null } };

    try rb.push(cb1);
    try rb.push(cb2);
    try rb.push(cb1);

    const executed_count = try execute_dynamic_ring_buffer(&rb, test_exception_handler, &exceptions, false, null, null);
    try std.testing.expectEqual(@as(usize, 3), executed_count);
    try std.testing.expectEqual(@as(usize, 2), executed);
    try std.testing.expectEqual(@as(usize, 1), exceptions);
}

fn mock_visit(obj: ?*python_c.PyObject, arg: ?*anyopaque) callconv(.c) c_int {
    _ = obj;
    const count_ptr: *usize = @ptrCast(@alignCast(arg));
    count_ptr.* += 1;
    return 0;
}

fn mock_traverse(ptr: ?*anyopaque, visit_ptr: ?*anyopaque, arg: ?*anyopaque) c_int {
    const visit: python_c.visitproc = @ptrCast(@alignCast(visit_ptr.?));
    return visit.?(@ptrCast(@alignCast(ptr.?)), arg);
}

test "DynamicRingBuffer traverse" {
    var rb: DynamicRingBuffer = undefined;
    try rb.init(std.testing.allocator, 4);
    defer rb.deinit();

    var visit_count: usize = 0;
    var dummy_obj: usize = 0xDEADBEEF;

    var payload = PythonPayload{
        .module_ptr = @ptrCast(&dummy_obj),
        .callback_ptr = null,
        .traverse = &mock_traverse,
    };

    const callback = Callback{
        .func = &test_callback,
        .cleanup = null,
        .data = CallbackData.init_python(&dummy_obj, &payload),
    };

    try rb.push(callback);
    try rb.push(callback);

    _ = rb.traverse(mock_visit, &visit_count);
    try std.testing.expectEqual(@as(usize, 2), visit_count);

    // Consume one
    _ = rb.next();
    rb.consume();

    visit_count = 0;
    _ = rb.traverse(mock_visit, &visit_count);
    try std.testing.expectEqual(@as(usize, 1), visit_count);
}
