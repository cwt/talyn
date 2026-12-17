const std = @import("std");
const builtin = @import("builtin");

const python_c = @import("python_c");
const PyObject = *python_c.PyObject;
const PyEval_SaveThread = python_c.PyEval_SaveThread;
const PyEval_RestoreThread = python_c.PyEval_RestoreThread;

const utils = @import("utils");
const lock = @import("../utils/lock.zig");

// user_data reserved for the bounded-wait watchdog timeout. Real blocking
// tasks are heap pointers and can never be 1.
const watchdog_user_data: u64 = 1;

const CallbackManager = @import("callback_manager");
const Loop = @import("main.zig");
const Future = @import("../future/main.zig");
const Completion = @import("completion.zig");
const ReadTransport = @import("../transports/read_transport.zig");
const Stream = @import("../transports/stream/main.zig");

fn slow_callback_warning_handler(duration: f64, module_ptr: ?*python_c.PyObject, data: ?*anyopaque) void {
    const loop_obj: *Loop.Python.LoopObject = @ptrCast(@alignCast(data.?));
    const loop_data = utils.get_data_ptr(Loop, loop_obj);

    const msg = std.fmt.allocPrint(loop_data.allocator, "Executing callback took {d:.6} seconds\x00", .{duration}) catch return;
    defer loop_data.allocator.free(msg);

    const context_dict = python_c.PyDict_New() orelse return;
    defer python_c.py_decref(context_dict);

    const py_msg = python_c.PyUnicode_FromString(msg.ptr) orelse return;
    defer python_c.py_decref(py_msg);
    _ = python_c.PyDict_SetItemString(context_dict, "message\x00", py_msg);

    if (module_ptr) |mod| {
        _ = python_c.PyDict_SetItemString(context_dict, "module\x00", mod);
    }

    const ret = python_c.PyObject_CallMethod(@ptrCast(loop_obj), "call_exception_handler\x00", "O\x00", context_dict) orelse {
        if (python_c.PyErr_Occurred()) |exc| {
            if (python_c.PyErr_GivenExceptionMatches(exc, python_c.PyExc_KeyboardInterrupt.?) != 0 or
                python_c.PyErr_GivenExceptionMatches(exc, python_c.PyExc_SystemExit.?) != 0)
            {
                return;
            }
        }
        python_c.PyErr_Clear();
        return;
    };
    python_c.py_decref(ret);
}

fn exception_handler(err: anyerror, data: ?*anyopaque, module_ptr: ?*python_c.PyObject, callback_ptr: ?PyObject) !void {
    const loop_obj: *Loop.Python.LoopObject = @ptrCast(@alignCast(data.?));

    const context_dict = python_c.PyDict_New() orelse return error.PythonError;
    defer python_c.py_decref(context_dict);

    const py_msg = python_c.PyUnicode_FromString("Exception in callback\x00") orelse return error.PythonError;
    defer python_c.py_decref(py_msg);
    _ = python_c.PyDict_SetItemString(context_dict, "message\x00", py_msg);

    if (module_ptr) |mod| {
        _ = python_c.PyDict_SetItemString(context_dict, "module\x00", mod);
    }
    if (callback_ptr) |cp| {
        _ = python_c.PyDict_SetItemString(context_dict, "callback\x00", cp);
    }

    var py_exc: ?PyObject = null;
    if (python_c.PyErr_Occurred() != null) {
        py_exc = python_c.PyErr_GetRaisedException();
    }
    defer {
        if (py_exc) |exc| python_c.py_decref(exc);
    }

    if (py_exc) |exc| {
        _ = python_c.PyDict_SetItemString(context_dict, "exception\x00", exc);
    } else {
        const py_err_name = @errorName(err);
        const py_err_obj = python_c.PyUnicode_FromString(py_err_name.ptr) orelse return error.PythonError;
        defer python_c.py_decref(py_err_obj);
        _ = python_c.PyDict_SetItemString(context_dict, "exception\x00", py_err_obj);
    }

    const ret = python_c.PyObject_CallMethod(@ptrCast(loop_obj), "call_exception_handler\x00", "O\x00", context_dict) orelse {
        if (python_c.PyErr_Occurred()) |exc| {
            if (python_c.PyErr_GivenExceptionMatches(exc, python_c.PyExc_KeyboardInterrupt.?) != 0 or
                python_c.PyErr_GivenExceptionMatches(exc, python_c.PyExc_SystemExit.?) != 0)
            {
                return error.PythonError;
            }
        }
        python_c.PyErr_Clear();
        return;
    };
    python_c.py_decref(ret);
}

pub inline fn call_once(ready_queue: *CallbackManager.DynamicRingBuffer, _: usize, loop_obj: *Loop.Python.LoopObject) !usize {
    const debug_state = CallbackManager.DebugState{ .slow_callback_duration = loop_obj.slow_callback_duration };

    const callbacks_executed = if (loop_obj.debug)
        try CallbackManager.execute_dynamic_ring_buffer(ready_queue, if (builtin.is_test) null else &exception_handler, loop_obj, true, &slow_callback_warning_handler, &debug_state)
    else
        try CallbackManager.execute_dynamic_ring_buffer(ready_queue, if (builtin.is_test) null else &exception_handler, loop_obj, false, null, null);
    if (callbacks_executed == 0) {
        ready_queue.reset();
    }

    return callbacks_executed;
}

/// BUG-363: routes an exception raised by a transport protocol callback
/// (data_received / buffer_updated) during completion-batch dispatch.
///
/// The exception is fetched IMMEDIATELY so the remaining records of the
/// batch run with a clean thread state (calling C-API with a live
/// exception violates CPython's contract and dropped earlier
/// exceptions), then it is reported via loop.call_exception_handler —
/// a protocol callback exception must not abort run_forever (asyncio
/// semantics). SystemExit/KeyboardInterrupt propagate (stopping the
/// loop), matching BaseEventLoop.handle_exception and the ready-queue
/// `exception_handler` in this file; all other handler failures are
/// swallowed so the batch continues.
fn dispatch_protocol_callback_exception(
    loop_obj: *Loop.Python.LoopObject,
    message: [:0]const u8,
) !void {
    // Fetch first: clears the thread state for the rest of the batch.
    const py_exc = python_c.PyErr_GetRaisedException();
    defer {
        if (py_exc) |exc| python_c.py_decref(exc);
    }

    if (py_exc) |exc| {
        if (python_c.PyErr_GivenExceptionMatches(exc, python_c.PyExc_KeyboardInterrupt.?) != 0 or
            python_c.PyErr_GivenExceptionMatches(exc, python_c.PyExc_SystemExit.?) != 0)
        {
            python_c.PyErr_SetRaisedException(python_c.py_newref(exc));
            return error.PythonError;
        }
    }

    const context_dict = python_c.PyDict_New() orelse {
        python_c.PyErr_Clear();
        return;
    };
    defer python_c.py_decref(context_dict);

    const py_msg = python_c.PyUnicode_FromString(message.ptr) orelse {
        python_c.PyErr_Clear();
        return;
    };
    defer python_c.py_decref(py_msg);
    _ = python_c.PyDict_SetItemString(context_dict, "message\x00", py_msg);
    if (py_exc) |exc| {
        _ = python_c.PyDict_SetItemString(context_dict, "exception\x00", exc);
    }

    const ret = python_c.PyObject_CallMethod(@ptrCast(loop_obj), "call_exception_handler\x00", "O\x00", context_dict) orelse {
        if (python_c.PyErr_Occurred()) |inner_exc| {
            if (python_c.PyErr_GivenExceptionMatches(inner_exc, python_c.PyExc_KeyboardInterrupt.?) != 0 or
                python_c.PyErr_GivenExceptionMatches(inner_exc, python_c.PyExc_SystemExit.?) != 0)
            {
                return error.PythonError;
            }
        }
        python_c.PyErr_Clear();
        return;
    };
    python_c.py_decref(ret);
}

fn dispatch_completion_batch(
    self: *Loop,
    loop_obj: *Loop.Python.LoopObject,
) !void {
    const batch = &self.completion_batch;
    if (batch.is_empty()) return;

    const records = batch.records[0..batch.ready_count];
    defer batch.reset();

    for (records) |*record| {
        const transport: *Stream.StreamTransportObject = @ptrCast(@alignCast(record.stream_transport orelse continue));

        // BUG-32: Verify the transport hasn't been closed between push and dispatch.
        // If `dispatch_generation` was bumped (e.g., `transport_close` or
        // `transport_force_close` ran via a hook, ready queue, or future code path),
        // the captured record is stale and must be skipped to prevent use-after-free.
        const live_generation = @atomicLoad(u64, &transport.dispatch_generation, .acquire);
        if (live_generation != record.transport_generation) continue;

        switch (record.op) {
            .DataReceived => {
                const cb = transport.protocol_data_received orelse continue;
                const ptr: [*]u8 = @ptrCast(record.buffer_ptr orelse continue);
                const py_bytes = python_c.PyBytes_FromStringAndSize(ptr, @intCast(record.nbytes)) orelse {
                    try dispatch_protocol_callback_exception(loop_obj, "Fatal read error on stream transport: out of memory building the data_received payload\x00");
                    continue;
                };
                defer python_c.py_decref(py_bytes);
                const ret = python_c.PyObject_CallOneArg(cb, py_bytes);
                if (ret) |r| {
                    python_c.py_decref(r);
                } else {
                    // BUG-363: report through the loop's exception
                    // handler — routing failures stop run_forever;
                    // everything else is swallowed so the batch and the
                    // loop continue with a clean thread state.
                    try dispatch_protocol_callback_exception(loop_obj, "Fatal read error on stream transport: protocol.data_received() raised\x00");
                    continue;
                }
            },
            .BufferUpdated => {
                const cb = transport.protocol_buffer_updated orelse continue;
                const nbytes_obj = python_c.PyLong_FromUnsignedLongLong(@intCast(record.nbytes)) orelse {
                    try dispatch_protocol_callback_exception(loop_obj, "Fatal read error on stream transport: out of memory building the buffer_updated payload\x00");
                    continue;
                };
                defer python_c.py_decref(nbytes_obj);
                const ret = python_c.PyObject_CallOneArg(cb, nbytes_obj);
                if (ret) |r| {
                    python_c.py_decref(r);
                } else {
                    try dispatch_protocol_callback_exception(loop_obj, "Fatal read error on stream transport: protocol.buffer_updated() raised\x00");
                    continue;
                }
            },
            // BUG-63: These op variants aren't currently used by
            // stream transport (the transport struct doesn't have
            // matching protocol_* callbacks for them). Previously
            // they were silently dropped via `else => {}`. Now we
            // log a warning so the operator can see that something
            // is being dropped. If a future transport type needs
            // these, add the dispatch here.
            .EofReceived,
            .ConnectionMade,
            .ConnectionLost,
            .ResumeWriting,
            .DatagramReceived,
            .ErrorReceived,
            => {
                std.log.warn("dispatch_completion_batch: dropping unhandled op {s}", .{@tagName(record.op)});
            },
        }
    }
}

pub fn execute_hooks(self: *Loop, hook_type: Loop.HookType, loop_obj: ?*Loop.Python.LoopObject) !void {
    const idx = @intFromEnum(hook_type);
    const hooks = self.get_hooks_list(hook_type);

    self.mutex.lock();
    if (hooks.len == 0) {
        self.mutex.unlock();
        return;
    }
    self.hooks_iterating[idx] += 1;
    var node = hooks.first;
    // Bound iteration to the snapshot tail so a hook that re-adds itself
    // cannot spin indefinitely within the same tick.
    const end_node = hooks.last;
    self.mutex.unlock();

    defer {
        self.mutex.lock();
        self.hooks_iterating[idx] -= 1;
        if (self.hooks_iterating[idx] == 0 and self.hooks_dirty[idx]) {
            self.hooks_dirty[idx] = false;
            var cur = hooks.first;
            while (cur) |n| {
                const next = n.next;
                if (n.data.data.cancelled()) {
                    hooks.unlink_node(n) catch |err| std.log.warn("unlink_node failed: {s}", .{@errorName(err)});
                    hooks.release_node(n);
                }
                cur = next;
            }
        }
        self.mutex.unlock();
    }

    while (node) |n| {
        self.mutex.lock();
        const cancelled = n.data.data.cancelled();
        const cb = n.data;
        self.mutex.unlock();

        if (!cancelled) {
            cb.func(&cb.data) catch |err| {
                // BUG-459: Consume Python exceptions immediately so subsequent
                // hooks and C-API calls run with a clean thread state. Route
                // non-fatal exceptions to loop.call_exception_handler and let
                // KeyboardInterrupt/SystemExit abort run_forever. Native Zig
                // errors from internal hooks (e.g. WriteTransport flush) leave
                // no Python exception set and are skipped so remaining hooks run.
                if (!builtin.is_test and (err == error.PythonError or python_c.PyErr_Occurred() != null)) {
                    if (loop_obj) |lo| {
                        try dispatch_protocol_callback_exception(lo, "Exception in event loop hook callback\x00");
                    } else {
                        python_c.PyErr_Clear();
                    }
                }
            };
        }

        if (n == end_node) break;

        self.mutex.lock();
        node = n.next;
        self.mutex.unlock();
    }
}

fn fetch_completed_tasks(self: *Loop, blocking_ready_tasks: []std.os.linux.io_uring_cqe, ready_queue: *CallbackManager.DynamicRingBuffer) !void {
    for (blocking_ready_tasks) |cqe| {
        const user_data = cqe.user_data;
        if (user_data == 0 or user_data == watchdog_user_data) continue; // Timeout/cancel/watchdog operations

        const err: std.os.linux.E = @call(.always_inline, std.os.linux.io_uring_cqe.err, .{cqe});
        const blocking_task: *Loop.Scheduling.IO.BlockingTask = @ptrFromInt(user_data);

        switch (blocking_task.data) {
            .callback => |*v| {
                v.data.set_io(cqe.res, err);

                // P15 Phase 2: Batch read transport completions
                // Uses raw Zig pointers (no PyObject*), so GC never touches the batch.
                // Dispatch creates PyBytes on the fly from the raw buffer pointer.
                if (v.func == &ReadTransport.read_operation_completed and err == .SUCCESS and cqe.res > 0) {
                    const read_transport: *ReadTransport = @ptrCast(@alignCast(v.data.user_data.?));
                    const bytes_read: usize = @intCast(cqe.res);

                    const stream_transport: *Stream.StreamTransportObject = @ptrCast(read_transport.parent_transport);
                    if (stream_transport.protocol != null) {
                        const record: Completion.CompletionRecord = .{
                            .op = switch (stream_transport.protocol_type) {
                                .Buffered => .BufferUpdated,
                                .Legacy => .DataReceived,
                            },
                            .stream_transport = @ptrCast(stream_transport),
                            .buffer_ptr = switch (stream_transport.protocol_type) {
                                .Buffered => null,
                                .Legacy => @ptrCast(read_transport.buffer_to_read.ptr),
                            },
                            .nbytes = @as(i64, @intCast(bytes_read)),
                            .transport_generation = @atomicLoad(u64, &stream_transport.dispatch_generation, .acquire),
                        };

                        if (self.completion_batch.push(record)) {
                            v.data.set_batch_dispatched(true);
                            read_transport.batch_dispatched = true;
                            // BUG-351: the BlockingTask slot is freed below
                            // (deinit) while dispatch_completion_batch runs
                            // protocol.data_received()/buffer_updated() long
                            // before read_operation_completed resets the id
                            // in call_once. A pause_reading()/close()/abort()
                            // inside the protocol callback would queue
                            // CancelIO on the freed — and possibly already
                            // reused — slot (BUG-336 class). Clear at harvest
                            // so the transport is idle for the whole dispatch
                            // window.
                            read_transport.blocking_task_id = 0;
                            read_transport.cancelling = false;
                        }
                    }
                    // Push failure or null protocol = fall through to normal callback.
                    // No cleanup needed: no PyObject refs were created.
                }

                blocking_task.check_result(err);
                // BUG-282: a full ready ring must not abort the whole
                // completion batch - copy_cqes already consumed every CQE
                // from the ring, so an early return dropped all remaining
                // completions forever and skipped this task's
                // reserved_slots/deinit accounting. Grow the ring instead;
                // only a genuine allocation failure unwinds (now with the
                // slot and counter released first).
                if (!ready_queue.try_push(v.*)) {
                    ready_queue.push_or_grow(v.*) catch |grow_err| {
                        self.reserved_slots -= 1;
                        blocking_task.deinit();
                        return grow_err;
                    };
                }
            },
            .none => {},
        }

        self.reserved_slots -= 1;
        blocking_task.deinit();
    }
}

fn poll_blocking_events(self: *Loop, mutex: *lock.Mutex, wait: bool, ready_queue: *CallbackManager.DynamicRingBuffer) !void {
    const blocking_ready_tasks = self.io.blocking_ready_tasks;

    // BUG-415: the blocking branch must ACTUALLY PARK.
    //
    // Two failures fed one freeze in the BUG-399/BUG-410 watchdog rewrite:
    //
    //   1. The blocking wait entered copy_cqes(, 1) without first draining
    //      stale completions. Each blocking entry arms a 100 ms watchdog and
    //      cancels it after the wait; the CANCELLATION itself yields a CQE,
    //      so from the second entry onward the ring always held one
    //      self-generated CQE and copy_cqes(, 1) returned instantly — the
    //      "blocking" branch degenerated into a full-speed spin (~3.2k
    //      iterations/s) that save/restored the GIL every cycle and starved
    //      every foreign Python thread. wormhole's 150k-row aiosqlite
    //      executemany advanced ~16 KB in 30 s (v0.10.0, which still used
    //      submit_and_wait(1), completed the same flow in ~2 s).
    //
    //   2. The reserved_slots == 0 downgrade turned true idling (no native
    //      IO in flight, no callbacks, no hooks) into the same full-speed
    //      spin, with no GIL release at all between iterations.
    //
    // The fix: drain first, park only on an empty CQE ring, keep the
    // bounded-wait watchdog (submit its cancellation AFTER the wait, so it
    // can never unblock its own park), and drop the downgrade — with zero
    // reserved slots the park is bounded by the watchdog anyway, and every
    // audited Python-side push site (Soon.dispatch / dispatch_guaranteed /
    // IO.queue / handle_cancel / call_soon_threadsafe — all lock the loop
    // mutex first) wakes the parked ring through the persistent eventfd
    // read (io.wakeup_eventfd). Timers are ring timeouts (WaitTimer SQEs)
    // that hold reserved slots, so deadline wakes keep their real-CQE path.

    const should_wait = wait;

    var nevents: u32 = undefined;
    var signal_pending = false;
    while (true) {
        if (should_wait and ready_queue.is_empty()) {
            @atomicStore(u8, &self.io.ring_blocked, 1, .release);
            mutex.unlock();
            defer {
                mutex.lock();
                @atomicStore(u8, &self.io.ring_blocked, 0, .release);
            }

            const py_thread_state = PyEval_SaveThread();
            var park_err: ?anyerror = null;
            var watchdog_armed = false;

            // BUG-415: drain completed CQEs BEFORE parking. The old flow
            // entered copy_cqes(, 1) directly while stale completions from
            // previous iterations (producer: the watchdog's own
            // timeout_cancel CQE) still sat in the CQE ring, so the "blocking"
            // wait returned instantly and the loop degenerated into a
            // full-speed spin (~3.2k iterations/s at wormhole's idle shape)
            // that save/restored the GIL every cycle and starved any foreign
            // Python thread (its 150k-row aiosqlite executemany advanced
            // ~16 KB in 30 s). Drain first; park only when the ring is truly
            // empty. Python may NOT be called inside this window (the GIL is
            // dropped): SignalInterrupt retries here; delivery happens in the
            // post-Restore PyErr_CheckSignals.
            // BUG-458: Do NOT loop copy_cqes here when nevents ==
            // blocking_ready_tasks.len (1024): copying a second batch into the
            // same buffer before fetch_completed_tasks runs overwrites and
            // permanently drops the first 1024 CQEs. nevents > 0 already skips
            // parking below, and the post-restore while (nevents > 0) loop
            // drains all subsequent full batches after consuming each one.
            nevents = 0;
            while (true) {
                const n = self.io.ring.copy_cqes(blocking_ready_tasks, 0) catch |err| {
                    if (err == error.SignalInterrupt) continue;
                    park_err = err;
                    break;
                };
                nevents = n;
                break;
            }

            if (nevents == 0 and park_err == null) {
                // Ring is truly empty: arm the BUG-410 watchdog (bounded
                // 100 ms wait) and block until a REAL CQE arrives (io
                // completion, eventfd wake-up read) or the watchdog timers
                // out. The watchdog's completion uses the reserved user_data
                // that fetch_completed_tasks() skips.
                const watchdog_ts = std.os.linux.kernel_timespec{ .sec = 0, .nsec = 100_000_000 };
                const watchdog = self.io.ring.timeout(watchdog_user_data, &watchdog_ts, 0, 0) catch null;

                var submit_ok = true;
                _ = self.io.ring.submit() catch |err| {
                    std.log.warn("submit failed: {s}", .{@errorName(err)});
                    submit_ok = false;
                };
                self.io.ring_has_submitted = true;

                if (watchdog != null and submit_ok) {
                    watchdog_armed = true;
                    while (true) {
                        nevents = self.io.ring.copy_cqes(blocking_ready_tasks, 1) catch |err| {
                            if (err == error.SignalInterrupt) continue; // bounded by the 100 ms watchdog
                            park_err = err;
                            nevents = 0;
                            break;
                        };
                        break;
                    }
                } else {
                    // Watchdog or submission failed; fall back to the bounded
                    // sleep + non-blocking poll so the loop cannot hang.
                    const sleep_ts = std.os.linux.timespec{ .sec = 0, .nsec = 10_000_000 };
                    _ = std.os.linux.nanosleep(&sleep_ts, null);
                    while (true) {
                        const n = self.io.ring.copy_cqes(blocking_ready_tasks, 0) catch |err| {
                            if (err == error.SignalInterrupt) continue;
                            park_err = err;
                            nevents = 0;
                            break;
                        };
                        nevents = n;
                        break;
                    }
                }
            }

            PyEval_RestoreThread(py_thread_state);

            // Cancel the watchdog if a real completion won the race. The
            // removal is submitted AFTER the wait, so its own CQE can never
            // unblock a parked wait (the BUG-415 self-referential loop).
            if (watchdog_armed) {
                _ = self.io.ring.timeout_remove(0, watchdog_user_data, 0) catch |err| std.log.debug("timeout_remove failed: {s}", .{@errorName(err)});
                _ = self.io.ring.submit() catch |err| std.log.debug("submit failed: {s}", .{@errorName(err)});
            }

            // Check for pending Python signals (e.g., KeyboardInterrupt
            // from Ctrl-C). BUG-501: do not return before consuming CQEs that
            // copy_cqes already harvested from the ring; fetch the current
            // batch below and propagate the signal error only after the batch
            // is accounted for.
            signal_pending = python_c.PyErr_CheckSignals() < 0;
            if (!signal_pending) {
                signal_pending = python_c.PyErr_Occurred() != null;
            }
            if (signal_pending and nevents == 0) return error.PythonError;

            if (park_err) |err| return err;
        } else {
            // Non-blocking: flush pending SQEs, then peek at CQEs.
            _ = try self.io.flush_pending_sqes();
            nevents = try copy_cqes_eintr_safe(&self.io.ring, blocking_ready_tasks);
        }
        break;
    }

    while (nevents > 0) {
        try fetch_completed_tasks(self, blocking_ready_tasks[0..nevents], ready_queue);

        // If a Python signal is pending, consume only the already-harvested
        // batch without copying further CQEs while the exception is set; any
        // remaining completions stay safely in the kernel CQ ring.
        if (signal_pending) break;

        if (nevents == blocking_ready_tasks.len) {
            nevents = try copy_cqes_eintr_safe(&self.io.ring, blocking_ready_tasks);
        } else {
            break;
        }
    }

    if (signal_pending) return error.PythonError;
}

fn copy_cqes_eintr_safe(ring: *std.os.linux.IoUring, cqes: []std.os.linux.io_uring_cqe) !u32 {
    while (true) {
        return ring.copy_cqes(cqes, 0) catch |err| {
            if (err == error.SignalInterrupt) {
                if (python_c.PyErr_CheckSignals() < 0) return error.PythonError;
                if (python_c.PyErr_Occurred() != null) return error.PythonError;
                continue;
            }
            return err;
        };
    }
}

pub fn start(self: *Loop, loop_obj: *Loop.Python.LoopObject) !void {
    const mutex = &self.mutex;
    mutex.lock();
    defer mutex.unlock();

    if (!self.initialized) {
        python_c.raise_python_runtime_error("Loop is closed\x00");
        return error.PythonError;
    }

    if (self.stopping) {
        python_c.raise_python_runtime_error("Loop is stopping\x00");
        return error.PythonError;
    }

    if (self.running) {
        python_c.raise_python_runtime_error("Loop is already running\x00");
        return error.PythonError;
    }

    // The io_uring ring is bound to the thread that created it. If this loop
    // is being run from a different thread (asyncio's "loop in a background
    // thread" pattern), hand the ring over to this thread — safe only while
    // no operation was ever submitted; otherwise fail with a clear error.
    try self.io.ensure_ring_for_current_thread();

    self.running = true;
    defer {
        self.running = false;
        self.stopping = false;
    }

    const ready_tasks_queue_max_capacity = self.ready_tasks_queue_max_capacity;

    var ready_tasks_queue_index = self.ready_tasks_queue_index;
    var wait_for_blocking_events: bool = false;
    while (!self.stopping) {
        if (loop_obj.owner_pid != std.os.linux.getpid()) break;

        const old_index = ready_tasks_queue_index;
        const ready_tasks_queue = &self.ready_tasks_queues[old_index];

        try poll_blocking_events(self, mutex, wait_for_blocking_events, ready_tasks_queue);

        ready_tasks_queue_index = 1 - ready_tasks_queue_index;
        self.ready_tasks_queue_index = ready_tasks_queue_index;

        mutex.unlock();
        defer mutex.lock();

        // P15 Phase 2: Dispatch IO completion batch after releasing mutex.
        // Protocol methods may call loop.call_soon() which needs the mutex.
        try dispatch_completion_batch(self, loop_obj);

        if (self.check_hooks.len != 0) try execute_hooks(self, .check, loop_obj);

        const callbacks_executed = try call_once(ready_tasks_queue, ready_tasks_queue_max_capacity, loop_obj);

        if (self.idle_hooks.len != 0) try execute_hooks(self, .idle, loop_obj);
        if (self.prepare_hooks.len != 0) try execute_hooks(self, .prepare, loop_obj);
        wait_for_blocking_events = (callbacks_executed == 0 and self.idle_hooks.len == 0);
    }
}
