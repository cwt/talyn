---
type: index
title: "Bug Tracker — talyn"
description: "Individual bug entries for talyn, one file per bug. 509 bugs (numbered 1–510) discovered across audit passes."
timestamp: "2026-12-18T00:26:26+07:00"
---

# Bugs — talyn

Sorted by bug number. See individual bug files for details.

[⬅️ Back to Main Index](../../index.md)

## Summary by Severity

| Severity | Count |
|---|---:|
| Critical | 69 |
| High | 169 |
| Medium-High | 39 |
| Medium | 101 |
| Medium-Mid | 11 |
| Medium-Low | 22 |
| Low | 98 |
| **Total** | **509** |

## Summary by Status

| Status | Count |
|---|---:|
| Fixed | 492 |
| Open | 2 |
| False Positive | 15 |
| **Total** | **509** |

## All Bugs

| # | Title | Severity | Status |
|---|---|---|---|
| [1](001.md) | BTree `split_nodes` hardcodes `nkeys=1` after non-root split | Critical | Fixed |
| [2](002.md) | SQE use-after-free on `link_timeout` failure | Critical | Fixed |
| [3](003.md) | `get_extra_info(` transport reference leak | Critical | Fixed |
| [4](004.md) | Double-free of `data_buf` in datagram `sendto` error path | Critical | Fixed |
| [5](005.md) | Context leak on callback execution error | Critical | Fixed |
| [6](006.md) | DNS transaction IDs are predictable (not random) | High | Fixed |
| [7](007.md) | DNS response transaction ID is never validated | High | Fixed |
| [8](008.md) | Multiple DNS queries packed into single UDP datagram | High | Fixed |
| [9](009.md) | `parse_name` out-of-bounds read on compression pointer | High | Fixed |
| [10](010.md) | Evicting a pending DNS record causes use-after-free | High | Fixed |
| [11](011.md) | `get()` removes expired pending DNS records without cancellation | High | Fixed |
| [12](012.md) | Double incref in `set_exception` — reference leak | High | Fixed |
| [13](013.md) | Wrong Future data passed when cancelling awaited future | High | Fixed |
| [14](014.md) | Context leak in `_execute_task_throw` when `throw` lookup fails | High | Fixed |
| [15](015.md) | Partial write with error silently ignored | High | Fixed |
| [16](016.md) | `connection_lost` may never be called | High | Fixed |
| [17](017.md) | `RegisteredBufferPool.release()` has no overflow guard | High | Fixed |
| [18](018.md) | `dispatch_completion_batch` drops remaining records on Python error | High | Fixed |
| [19](019.md) | `_create_ssl_connection` drops all kwargs | High | Fixed |
| [20](020.md) | Datagram close doesn't cancel pending io_uring operations | High | Fixed |
| [21](021.md) | Reference leak in `get_result` when exception is set | High | Fixed |
| [22](022.md) | Reference leak in `future.cancel(msg=...)` on success path | High | Fixed |
| [23](023.md) | Reference leak in `task.set_name()` — old name not freed | High | Fixed |
| [24](024.md) | Resource leak on KeyboardInterrupt/SystemExit in `execute_ring_buffer` | High | Fixed |
| [25](025.md) | Reference leak in `cancel_future_waiter` for Future path | High | Fixed |
| [26](026.md) | Fixed file slot leak on `register_files_update` failure | Medium-Mid | Fixed |
| [27](027.md) | `unregister_fixed_file` silently drops slot on OOM | Medium-Low | Fixed |
| [28](028.md) | `get_blocking_tasks_set()` errdefer resets wrong set on OOM | Medium-Mid | Fixed |
| [29](029.md) | FDWatcher cleanup happens after `io.deinit()` — watchers can't cancel pending IO | Medium-High | Fixed |
| [30](030.md) | `perform_with_iovecs` stores caller's iovec pointer — lifetime not enforced | Medium-High | Fixed |
| [31](031.md) | `Handle.cancel()` TOCTOU race with thread_safe handles | Medium-High | Fixed |
| [32](032.md) | CompletionRecord stale pointers if dispatch ordering changes | Medium-High | Fixed |
| [33](033.md) | Accept loop continues on fatal errors | Medium-High | Fixed |
| [34](034.md) | Datagram `sendto` silently drops data when writing is paused | Medium-Mid | Fixed |
| [35](035.md) | fd 0 (stdin) rejected as invalid | Medium-Low | Fixed |
| [36](036.md) | Debug print left in production code | Medium-Mid | Fixed |
| [37](037.md) | Signal handler panics if callback removed concurrently | Medium-High | Fixed |
| [38](038.md) | `on_child_exit` re-arms on non-EINTR errors from `waitid` | Medium-Low | Fixed |
| [39](039.md) | Double-unlink corrupts linked list | Medium-Mid | Fixed |
| [40](040.md) | LRU `put()` with existing key leaks old value | Medium-Low | Fixed |
| [41](041.md) | Double-decref of type objects during module cleanup | Medium-High | Fixed |
| [42](042.md) | Static ring buffer consume ordering — GC can see stale entries | Medium-Mid | Fixed |
| [43](043.md) | Ring buffer traverse race in free-threading mode | Medium-Mid | Fixed |
| [44](044.md) | DNS response question section not validated | Medium-Mid | Fixed |
| [45](045.md) | UDP truncation (TC bit) not handled | Medium-Mid | Fixed |
| [46](046.md) | DNS response flags (QR, RCODE) not checked | Medium-Mid | Fixed |
| [47](047.md) | `parseIp6` accepts incomplete addresses without `::` | Medium-High | Fixed |
| [48](048.md) | `resolve_address` returns pointer to global mutable state | Medium-Low | Fixed |
| [49](049.md) | Write transport silent data loss on index overflow | Medium-High | Fixed |
| [50](050.md) | Recursive `submit_next_chunk` potential stack overflow | Medium-High | Fixed |
| [51](051.md) | Happy eyeballs delay sentinel comparison bug | Medium-Low | Fixed |
| [52](052.md) | Datagram close doesn't clean up fixed file/buffer resources | Medium-Mid | Fixed |
| [53](053.md) | Server socket fd leak when pre-existing socket provided | Medium-Low | Fixed |
| [54](054.md) | `_SSLTransportWrapper.write` doesn't handle SSL errors | Medium-Low | Fixed |
| [55](055.md) | `shutdown_default_executor` leaks daemon thread on timeout | Medium-Low | Fixed |
| [56](056.md) | `start_tls` doesn't handle pre-existing read buffer data | Medium-Low | Fixed |
| [57](057.md) | `unlink` for SIGINT doesn't restore default signal disposition | Medium-Low | Fixed |
| [58](058.md) | Missing null checks on `PyLong_FromLong` return values | Medium-High | Fixed |
| [59](059.md) | DNS `reverse_lookup` doesn't deduplicate pending queries | Medium-Low | Fixed |
| [60](060.md) | Debug print statements in hot blocking path | Low | Fixed |
| [61](061.md) | `BlockingTasksSet.pop()` assumes LIFO discard order | Low | Fixed |
| [62](062.md) | Hook list `clear()` doesn't invoke callback cleanup | Low | Fixed |
| [63](063.md) | `dispatch_completion_batch` ignores most CompletionOp variants | Low | Fixed |
| [64](064.md) | Cancel SQEs have no error feedback | Low | Fixed |
| [65](065.md) | `task_get_name` includes null terminator in string length | Low | Fixed |
| [66](066.md) | Missing cleanup on partial module init failure | Low | Fixed |
| [67](067.md) | `py_incref`/`py_decref` sentinel check is a fragile heuristic | Low | Fixed |
| [68](068.md) | `parse_resolv_configuration` doesn't handle tabs | Low | Fixed |
| [69](069.md) | `parseIp4` accepts leading zeros in octets | Low | Fixed |
| [70](070.md) | `parseIp6` doesn't reject addresses with too many groups when `::` is present | Low | Fixed |
| [71](071.md) | Hardcoded EADDRNOTAVAIL errno value | Low | Fixed |
| [72](072.md) | Address interleave reverses order within families | Low | Fixed |
| [73](073.md) | Missing error checks on `PyLong_AsLong` in socket ops | Low | Fixed |
| [74](074.md) | `_create_ssl_unix_connection` ignores `ssl_shutdown_timeout` | Low | Fixed |
| [75](075.md) | Exception swallowing in SSL protocol callbacks | Low | Fixed |
| [76](076.md) | Dead code in signal `unlink` | Low | Fixed |
| [77](077.md) | `on_child_exit` accesses handler after potential concurrent removal | Low | Fixed |
| [78](078.md) | LRU capacity 0 allows one entry before eviction | Low | Fixed |
| [79](079.md) | `zero_copy` hardcoded to false in write transport | Low | Fixed |
| [80](080.md) | `get_result` null pointer panic on exception | Low | Fixed |
| [81](081.md) | `test_eager_task_factory` timeout/hang | Low | Fixed |
| [82](082.md) | `test_subprocess` timeout/hang | Low | Fixed |
| [83](083.md) | `test_ssl` timeout/hang | Low | Fixed |
| [84](084.md) | `task.coro` use-after-free in exception handler | Low | Fixed |
| [85](085.md) | Use-after-free and memory corruption of context variables in generic python callbacks | Low | Fixed |
| [86](086.md) | `const` type specs cause LLVM const-folding in ReleaseFast | Critical | Fixed |
| [87](087.md) | `allocator.create` + field-by-field initialization leaves new fields uninitialized | High | Fixed |
| [88](088.md) | Hardcoded 5s DNS timeout — not configurable from Python API | Medium-Low | Fixed |
| [89](089.md) | `fixed_buffer_index: u16 = 0xffff` sentinel should be `?u16` | Low | Fixed |
| [90](090.md) | Missing `PyErr_Occurred` checks after `PyLong_As*` across 21 files (all variants) | Medium-High | Fixed |
| [91](091.md) | Context leak in `execute_python_callback` when callback returns null | Critical | Fixed |
| [92](092.md) | `allocator.create` + field-by-field in `create_new_node` — `prev`/`next` uninitialized | Critical | Fixed |
| [93](093.md) | `allocator.create` + field-by-field in BTree `create_node` — `keys`/`values` arrays uninitialized | Critical | Fixed |
| [94](094.md) | `allocator.create` + field-by-field leaves `SocketConnectionData.method` (tagged union) uninitialized | High | Fixed |
| [95](095.md) | Silent `return null` in `z_datagram_get_extra_info` swallows allocation failures | High | Fixed |
| [96](096.md) | 17 bare `else => {}` branches silently discard unhandled switch variants | High | Fixed |
| [98](098.md) | `args[n].?` unwrap without length guards in vectorcall methods | Medium | False Positive |
| [99](099.md) | 14 `except Exception: pass` silent exception swallows in production Python code | Medium | Fixed |
| [100](100.md) | `.?` on optional protocol callbacks and fields that could be null | Medium | Fixed |
| [101](101.md) | Debug print in io_uring error path | Low | Fixed |
| [102](102.md) | 5 `except Exception` silent swallows not covered by BUG-99 fix | Medium | Fixed |
| [103](103.md) | `else => return` without logging in eventfd write failure | Medium | Fixed |
| [104](104.md) | `PyObject_IsInstance` error silently returned as `true` | Medium | Fixed |
| [105](105.md) | `std.debug.panic` in future callback hot path | Low | Fixed |
| [106](106.md) | Module-level mutable state under free-threading | Low | Fixed |
| [107](107.md) | Field-by-field init after `allocator.create` in DNS test | Low | Fixed |
| [108](108.md) | Double-Free / Double-Decref in Callback Handlers | Critical | Fixed |
| [109](109.md) | Refcount Underflow in `WriteTransport` | High | Fixed |
| [110](110.md) | Ghost Reference Cycle in `StreamTransportObject` | Critical | Fixed |
| [111](111.md) | Broken `parseIp6` Logic | High | Fixed |
| [112](112.md) | Missing io_uring Cancellation in `StreamTransport` | High | Fixed |
| [113](113.md) | Pointer Alignment Risk in `tp_traverse` | Medium | Fixed |
| [114](114.md) | `WriteTransport` parent transport reference leak on successful write completion | High | Fixed |
| [115](115.md) | `StreamServerObject` potential use-after-free during in-flight accepts | Critical | Fixed |
| [116](116.md) | Unconditional `CancelByFd` overhead on socket teardown | High | Fixed |
| [117](117.md) | Swallowed error + premature `buffer_pool` teardown when io_uring buffer registration fails under memory pressure | Critical | Fixed |
| [118](118.md) | Double-free of `socket_data` in `submit_connect_for_address` error path | Critical | Fixed |
| [119](119.md) | Double-free of `connection_data` in `create_socket_connection` / `z_create_socket_connection` error path | Critical | Fixed |
| [120](120.md) | Use-after-free of `MultiConnectState` (`mcs`) in happy-eyeballs timer callback | Critical | Fixed |
| [121](121.md) | Loop init fails with `error.InvalidConfiguration` when `/etc/resolv.conf` contains `search .` | High | Fixed |
| [122](122.md) | 34 `catch {}` silent error suppressions across the codebase | Critical | Fixed |
| [123](123.md) | `@cImport` used in `src/loop/unix_signals.zig` | High | Fixed |
| [124](124.md) | Wrong format specifiers `{}` for errors and enums in log messages | High | Fixed |
| [125](125.md) | `std.Thread.yield()` usage in spinlock | High | Fixed |
| [126](126.md) | `std.AutoHashMap` (managed) instead of `std.AutoHashMapUnmanaged` in `child_watcher.zig` | High | Fixed |
| [127](127.md) | `appendAssumeCapacity` used in loop init path | Medium | Fixed |
| [128](128.md) | Unit tests fail to link — libpython symbols unresolved | Medium | Fixed |
| [129](129.md) | `py_xdecref` still has the `0xFFFF` heuristic (partial BUG-67 regression) | Medium | Fixed |
| [130](130.md) | `@constCast` on visit-proc pointer in GC traverse paths | Low | Fixed |
| [131](131.md) | DNS cache stores empty/failed lookup results with infinite TTL (cache poisoning) | High | Fixed |
| [132](132.md) | `py_warn` parameter type mismatch passes `PyObject*` instead of `const char*` | Critical | Fixed |
| [133](133.md) | Inverted `errdefer` in `Future.add_done_callback` pops empty exceptions queue | High | Fixed |
| [134](134.md) | NULL pointer passed to `PyObject_CallOneArg` in `cancel_future_waiter` | Critical | Fixed |
| [135](135.md) | Task cancellation request count skipped when task is awaiting a future | Medium-High | Fixed |
| [136](136.md) | `WriteTransport.queue_eof` silently drops EOF request when write buffer is non-empty | High | False Positive |
| [137](137.md) | Stream write raises `RuntimeError` on paused transport instead of buffering | Medium-High | Fixed |
| [138](138.md) | DNS `validate_hostname` erroneously rejects consecutive hyphens (IDN/Punycode rejection) | High | Fixed |
| [139](139.md) | Argument order mismatch in `create_unix_server` constructor call (`backlog` passed as `family`) | Medium-High | Fixed |
| [140](140.md) | Inverted condition in `Server._detach` causes `Server.wait_closed()` to hang indefinitely | High | Fixed |
| [141](141.md) | PEP 695 generic syntax in `task.py` and `runner.py` incompatible with Python 3.8–3.11 | Medium | Fixed |
| [142](142.md) | Double-add of `Loop` type object in `src/lib.zig` causes reference count underflow | Critical | Fixed |
| [143](143.md) | Parent transport reference leak on I/O read error in `ReadTransport` | High | Fixed |
| [144](144.md) | Reference leak of coroutine, context, and name in `create_task` with custom `task_factory` | High | Fixed |
| [145](145.md) | Double decref and use-after-free of `loop` in `create_server` with custom socket | Critical | Fixed |
| [146](146.md) | `OSError` reference leak on single connection failure in `create_connection` | Medium-High | Fixed |
| [147](147.md) | `FDWatcher` struct and `handle` PyObject leak on Loop release with active watchers | Medium-High | False Positive |
| [148](148.md) | Memory leak in `LRUCache.put` on `map.put` allocation failure | Medium-Low | Fixed |
| [149](149.md) | `PyObject` reference leak via `get_py_none()` default in task stack keyword argument parsing | Low | Fixed |
| [150](150.md) | Leaked `PyUnicode` strings in child watcher and FS watcher exception dictionaries | Low | Fixed |
| [151](151.md) | Broken / uncalled dead code `write_completed` in datagram transport | Low | Fixed |
| [152](152.md) | Unreachable dead code in `UnixSignals.unlink` | Low | Fixed |
| [153](153.md) | `Py_IncRef` called on native `*Loop` pointer in `signal_handler` on default SIGINT disposition | Critical | Fixed |
| [154](154.md) | Uninitialized atomic module pointer storage in `release_python_imports` triggers invalid pointer decref | Critical | Fixed |
| [155](155.md) | `TimerHandle` missing GC payload initialization and `Py_TPFLAGS_HAVE_GC` flag | High | Fixed |
| [156](156.md) | Use-after-free and double-free in `HookHandle.cancel()` | High | Fixed |
| [157](157.md) | `ChildWatcher.on_child_exit` leaks `pidfd`, heap handler, and Python callback on callback exception | High | Fixed |
| [158](158.md) | `BTree.get_min_value_ptr` returns `?Value` instead of `?*Value` | Medium | Fixed |
| [159](159.md) | `pseudosocket_dup` checks `new_fd == -1` instead of `< 0`, missing Linux negative errno syscall failures | Medium | Fixed |
| [160](160.md) | Tautological unsigned comparison and missing error check in `pseudosocket_setsockopt` | Low | Fixed |
| [161](161.md) | Prohibited `lambda` function in `talyn/loop.py` `_TransportWrapper.get_extra_info` | Low | Fixed |
| [162](162.md) | PyObject reference leak on every batch protocol read in `dispatch_completion_batch` | Critical | Fixed |
| [163](163.md) | Use-After-Free and refcount leak on OOM in `ChildWatcher.add_child_handler` | Critical | Fixed |
| [164](164.md) | Tautological `ret >= 0` comparison on unsigned `usize` in `IO.wakeup_eventfd` | High | Fixed |
| [165](165.md) | Unsafe `@as(i32, @intCast(syscall_ret)) < 0` errno check pattern in syscall return handling | High | Fixed |
| [166](166.md) | Heap memory leak on synchronous DNS lookups in `DNS.lookup` | High | Fixed |
| [167](167.md) | Socket file descriptor leak on Python object allocation failure in `sock_accept_callback` | High | Fixed |
| [168](168.md) | File descriptor leak on `tp_alloc` failure in `pseudosocket_dup` | High | Fixed |
| [169](169.md) | Leaked `parent_transport` Python reference on error in `write_operation_completed` | High | Fixed |
| [170](170.md) | Memory and Python handle leak on unhandled exception in `loop_watcher_python_wrapper_callback` | High | Fixed |
| [171](171.md) | Missing port bounds check causing integer overflow panic in `Address.fromPyAddr` | Medium | Fixed |
| [172](172.md) | Memory and reference leaks on failure paths in `z_loop_add_hook` and `z_loop_add_path_watcher` | Medium | Fixed |
| [173](173.md) | Nested GC traversal bug skipping `callback_ptr` when `module_ptr` is null in `UnixSignals` | Medium | Fixed |
| [174](174.md) | Leaked task Python reference on error in `py_wake_up` | Medium | Fixed |
| [175](175.md) | Missing `.cleanup` function pointer on IO queues leading to leaks during loop shutdown | Medium | Fixed |
| [176](176.md) | Infinite DNS TTL when `ttl == maxInt(u32)` in cache violating TTL capping mandate | Medium | Fixed |
| [177](177.md) | Systemic double-free and double-decref on error in DynamicRingBuffer completion callbacks | Critical | Fixed |
| [178](178.md) | Allocator mismatch / invalid free in ServerQueryData.release | Critical | Fixed |
| [179](179.md) | Truncated IPv6 reverse DNS return slice in build_reverse_name | High | Fixed |
| [180](180.md) | CancelledError(None) vs standard CancelledError() argument mismatch on future cancellation | High | Fixed |
| [181](181.md) | Uninitialized stack memory read in DNS answer parsing yielding corrupt resolved addresses | High | Fixed |
| [182](182.md) | Use-after-free in ChildWatcher.on_child_exit on cancelled CQE dereferencing destroyed handler | Critical | Fixed |
| [183](183.md) | Use-after-free and dangling pointer in loop.add_hook due to missing refcount hold | Critical | Fixed |
| [184](184.md) | Premature decref / refcount underflow on positional arguments in set_write_buffer_limits | Critical | Fixed |
| [185](185.md) | Kernel -EINVAL from unnormalized nanoseconds in loop.call_later | High | Fixed |
| [186](186.md) | Double-close of socket file descriptors on connection_made exception in StreamServer, create_connection, and create_endpoint | High | Fixed |
| [187](187.md) | Hanging futures on error in create_datagram_endpoint and subprocess_exec | High | Fixed |
| [188](188.md) | Unbounded hostname slice length panic in DNS IO path violating Mandate 1 | High | Fixed |
| [189](189.md) | Systemic keyword argument reference leaks across multiple loop APIs | Medium | Fixed |
| [190](190.md) | Unchecked syscall return value in pseudosocket_getsockname yielding garbage memory | Medium | Fixed |
| [191](191.md) | Use-after-free / double-release hazard in LRUCache.pop_tail with eviction callback | Medium | Fixed |
| [192](192.md) | Nested GC traversal bug in DNS resolver ControlData.traverse skipping callback_ptr | Medium | Fixed |
| [193](193.md) | Missing tp_clear on GC heap types HookHandleType and PathWatcherHandleType | Medium | Fixed |
| [194](194.md) | Unsafe @enumFromInt on unchecked signal integers causing enum cast panics | Medium | Fixed |
| [195](195.md) | `remove_done_callback` recounts already-cancelled or executed callbacks on repeat calls | High | Fixed |
| [196](196.md) | `SubprocessTransport` protocol callback failure leaks pidfd descriptor and PyObject reference | High | Fixed |
| [197](197.md) | Coroutine throw error paths bypass `_leave_task` leaving corrupted `asyncio.current_task` state | High | Fixed |
| [198](198.md) | `execute_task_send` leaks `PythonTaskObject` reference if `future_fast_set_exception` errors | Medium | Fixed |
| [199](199.md) | Unchecked `getsockname` syscall return in `DatagramTransport.z_datagram_sendto` reads uninitialized memory | Medium | Fixed |
| [200](200.md) | Managed HashMap in LRUCache violates Zig 0.16.0 unmanaged containers mandate | Medium | Fixed |
| [201](201.md) | `@panic` in RingBuffer push methods violates Architectural Mandate 1 | High | Fixed |
| [202](202.md) | Python `OSError` reference leak on failed unix socket connection in `unix_connect_callback` | Medium | Fixed |
| [203](203.md) | Leaked Python `FutureObject` and pre-init resource leaks in `z_loop_create_unix_connection` and `z_loop_create_unix_server` | Medium | Fixed |
| [204](204.md) | Uninitialized `popen` struct field in `SubprocessTransport.new_with_pid` | Medium | Fixed |
| [205](205.md) | Unhandled `dns_timeout` keyword argument and `PyObject` reference leak in `DatagramCreationData` | Low | Fixed |
| [206](206.md) | `deinitialize_object_fields` refcount leak on `ob_base` structs (`?*FutureObject`, `?*LoopObject`) | High | Fixed |
| [207](207.md) | PyObject reference and struct leak on error path in `z_loop_create_server` | High | Fixed |
| [208](208.md) | Leaked heap structs, buffers, and PyObjects on error path in `src/loop/python/io/socket/ops.zig` | High | False Positive |
| [209](209.md) | Leaked `PythonHandleObject` on callback exception in `callback_for_python_generic_callbacks` | Medium | False Positive |
| [210](210.md) | Missing null sentinels on CPython string APIs in `src/transports/datagram/write.zig` | Medium | Fixed |
| [211](211.md) | Datagram `ReadData` and transport reference leak on task cancellation | Medium | Fixed |
| [212](212.md) | Out-of-bounds uninitialized read and dropped addresses in `interleave_address_list` | High | Fixed |
| [213](213.md) | Panic risk from unchecked `.?` unwrapping on nullable callbacks in `dispatch_completion_batch` | Medium | Fixed |
| [214](214.md) | Invalid pointer comparison and redundant UTF-8 decode in `z_loop_add_path_watcher` | Medium | Fixed |
| [215](215.md) | Context argument dropped in `Runner.run` | Low | Fixed |
| [216](216.md) | Premature `continue` in `fetch_completed_tasks` on null stream protocol causes permanent `reserved_slots` desync and `blocking_task` allocation leak | Critical | Fixed |
| [217](217.md) | Refcount leak of `mod` and `cb` on callback error in debug mode in `CallbackManager` | Medium | Fixed |
| [218](218.md) | Nested GC traversal bug skipping `callback_ptr` when `module_ptr` is null in `traverse_hooks` | Medium | Fixed |
| [219](219.md) | Nested GC traversal bug skipping `callback_ptr` when `module_ptr` is null in `BlockingTasksSet.traverse` | Medium | Fixed |
| [220](220.md) | Resource and reference count leak on synchronous cache return error in `z_loop_getaddrinfo` | Medium | Fixed |
| [221](221.md) | Leaked `future` and `loop` Python references on `reverse_lookup` error in `z_loop_getnameinfo` | Medium | Fixed |
| [222](222.md) | Missing error-path release in `initialize_python_imports` leaking acquired references on partial import failure | Medium | Fixed |
| [223](223.md) | Reference count leak on io_uring re-arm failure in `SubprocessTransport.pidfd_exit_callback` | High | Fixed |
| [224](224.md) | Unused legacy `SockRecvIntoData` and `sock_recv_into_callback` dead code in socket operations | Low | Fixed |
| [225](225.md) | Abandoned skeleton transport modules and empty utility files | Low | Fixed |
| [226](226.md) | Unchecked `u64` to `usize` integer cast on `ready_tasks_queue_capacity` risking overflow on 32-bit platforms | Low | Fixed |
| [227](227.md) | ReadTransport `cleanup_resources_callback` double-decref risk on completion path | High | False Positive |
| [228](228.md) | WriteTransport parent_transport refcount imbalance across completion paths | Medium-High | False Positive |
| [229](229.md) | `interleave_address_list` else-branch missing bounds check on `ipv4_index` | Medium-High | Fixed |
| [230](230.md) | `ControlData.traverse` skips GC-visible `record` and `queries_data` PyObject fields | Medium | False Positive |
| [231](231.md) | `timeout_from_secs` produces wrapped-around values for negative input | Medium | Fixed |
| [232](232.md) | `pidfd_exit_callback` accesses uninitialized `siginfo_t` on non-EINTR `waitid` error | Medium-High | Fixed |
| [233](233.md) | Datagram `close()` and `dealloc` duplicate resource cleanup and fd close | Medium-Low | False Positive |
| [234](234.md) | Dead code: trivially true unit test in `streamserver/main.zig` | Low | Fixed |
| [235](235.md) | `dispatch_completion_batch` silently drops remaining records on Python error | Medium-High | False Positive |
| [236](236.md) | `set_future_exception` leaves dangling Python exception on OOM path | Medium | False Positive |
| [237](237.md) | Uninitialized `last_err` before loop in `z_create_server_socket` is fragile | Medium-Low | False Positive |
| [238](238.md) | `StreamTransportObject.fixed_file_index` not initialized in `z_stream_new` | Low | Fixed |
| [239](239.md) | `ServerQueryData.release` lacks atomic guard against concurrent cancel+release | Medium | False Positive |
| [240](240.md) | `reserved_slots` underflow in DNS `ControlData.release` and `mark_resolved_and_execute_user_callbacks` | High | Fixed |
| [241](241.md) | `PyFloat_AsDouble` NaN/Inf silently accepted in happy eyeballs delay parsing | Medium-High | Fixed |
| [242](242.md) | `PyFloat_AsDouble` NaN/Inf silently accepted in DNS timeout parsing (7 call sites) | Medium | Fixed |
| [243](243.md) | `loop.reserved_slots` counter permanent leak on DNS query registration and callback attachment | High | Fixed |
| [244](244.md) | `PyErr_Occurred` check stripped in `create_endpoint` and `create_server` DNS timeout parsing causing Python `SystemError` | High | Fixed |
| [245](245.md) | Float cast safety violation on `float("nan")` and `float("inf")` in `timeout_from_secs` and `create_connection` | Medium-High | Fixed |
| [246](246.md) | Broken unit test in `streamserver/main.zig` crashes with optional null unwrap panic | Low | Fixed |
| [247](247.md) | Documentation link formatting and severity summary math desync in bug tracker | Low | Fixed |
| [248](248.md) | `SocketCreationData.dns_timeout` is never populated in hostname connect path of `create_connection` | High | Fixed |
| [249](249.md) | Struct literal `dns_timeout` evaluation in `getaddrinfo.zig` leaks references and memory on error | Medium | Fixed |
| [250](250.md) | Double-decref on `exception_handler` during failed `loop_init` in `constructors.zig` | High | Fixed |
| [251](251.md) | Zig float cast panics on NaN, Inf, and large floats in `scheduling.zig`, `timer_handle.zig`, and `timeout_from_secs` | High | Fixed |
| [252](252.md) | Uninitialized node access and GPA node leak in DNS `ControlData.release()` | Medium | Fixed |
| [253](253.md) | `fixed_file_index` uninitialized in `stream_init_configuration` for internal `new_stream_transport` callers | Low | Fixed |
| [254](254.md) | `execute_task_throw` passes borrowed `task.exception` → use-after-free / double-free | Critical | Fixed |
| [255](255.md) | `failed_execution` leaks the owned exception reference on the generic path | High | Fixed |
| [256](256.md) | Datagram `close()` frees in-flight recv buffer (use-after-free / buffer-pool corruption) | Critical | Fixed |
| [257](257.md) | `parseIp4` octet accumulated into `u16` without in-loop range check (Debug panic / ReleaseFast wrong-address) | Medium-High | Fixed |
| [258](258.md) | DNS cache TTL cap only triggers on exact `maxInt(u32)` sentinel; near-max TTLs uncapped | Medium | Fixed |
| [259](259.md) | Loop hook GC traversal gap — `HookHandle.callback` PyObject* never visited | Medium | Fixed |
| [260](260.md) | Talyn clamps RLIMIT_NOFILE to TotalTasksItems+64, exhausting fds under proxy load | High | Fixed |
| [261](261.md) | DNS queue errdefer leaks UDP socket fds for unsent server queries | Medium-High | Fixed |
| [262](262.md) | Duplicated Address.toPyAddr logic and pseudosocket getsockname/getpeername | Low | Fixed |
| [263](263.md) | PyFloat_AsDouble -1.0 sentinel ambiguity in DNS timeout parsing | Low | Fixed |
| [264](264.md) | pseudosocket getsockopt leaves pending exception on invalid buflen type | Medium-Low | Fixed |
| [265](265.md) | Duplicate set_future_exception helpers across 5 files | Low | Fixed |
| [266](266.md) | Empty DNS hostnames_array yields out-of-bounds `queries[0]` in `resolv.zig` `queue` | Medium-High | Fixed |
| [267](267.md) | run_forever from a non-creator thread fails: io_uring ring thread-affinity (EEXIST → error.InvalidThread) | High | Fixed |
| [268](268.md) | Default-factory tasks invisible to asyncio.all_tasks() — talyn.Task never registers with the task registry | Medium-High | Fixed |
| [269](269.md) | DNS `prepare_data` dual errdefer double-frees `ControlData` on every error path | Critical | Fixed |
| [270](270.md) | Datagram sendto errdefers stay armed after `io.queue` ownership transfer — UAF + double-free | Critical | Fixed |
| [271](271.md) | `failed_execution` double-decrefs raised SystemExit/KeyboardInterrupt — UAF in thread state | Critical | Fixed |
| [272](272.md) | `perform_with_iovecs` reversed errdefer ordering double-frees iovec copy on SQ-full/link-timeout failure | Critical | Fixed |
| [273](273.md) | `execute_task_send`/`_execute_task_throw` over-release dispatch-owned task reference on error paths | Critical | Fixed |
| [274](274.md) | `Loop.release()` runs cancelled watcher completions against deinitialized reader/writer B-trees | High | Fixed |
| [275](275.md) | WriteTransport resurrects cancelled writes after `force_close` using stale fd/fixed-file slot | High | Fixed |
| [276](276.md) | `WriteTransport.init` add_hook failure double-destroys pending buffer lists | High | Fixed |
| [277](277.md) | `add_child_handler` duplicate pid silently orphans previous handler (fd + ref + struct leak) | High | Fixed |
| [278](278.md) | FS watcher iterates stale `watchers` slice across Python re-entry (add/remove during callback) | High | Fixed |
| [279](279.md) | Tasks completing by exception or cancellation never removed from `asyncio_tasks_set` | High | Fixed |
| [280](280.md) | `remove_child_handler` while `on_child_exit` already queued executes callback on freed memory | High | Fixed |
| [281](281.md) | `submit_next_chunk` queues SQE before fallible flush — flush failure duplicates submission / UAFs buffers | Medium-High | Fixed |
| [282](282.md) | `fetch_completed_tasks` Overflow drops remaining CQEs, leaks slot, skews `reserved_slots` | Medium-High | Fixed |
| [283](283.md) | `new_datagram_transport` error path bypasses dealloc cleanup (loop ref + fixed-file slot + buffer leak) | Medium | Fixed |
| [284](284.md) | `new_stream_transport` error path leaks socket fd and fixed-file slot (worst via pipe/unix ownership transfer) | Medium | Fixed |
| [285](285.md) | `start_exit_watcher` queue failure leaves stale closed pidfd and leaks transport reference | Medium | Fixed |
| [286](286.md) | `dispatch_guaranteed_nonthreadsafe` silently loses the guaranteed callback on allocation failure | Low | Fixed |
| [287](287.md) | AF_UNIX sockaddr conversion spans non-NUL-terminated path (abstract sockets broken, OOB read) | Medium | Fixed |
| [288](288.md) | `parseIp6` accepts >8 groups without `::` — silently truncates input, returns different address | Medium | Fixed |
| [289](289.md) | Static `RingBuffer.try_push` publishes `write_idx` before clearing `executed` flag (GC traverse race) | Medium | Fixed |
| [290](290.md) | `Cancel.perform` dereferences possibly-stale/reused task id to read operation type | Medium-Low | Fixed |
| [291](291.md) | `PseudoSocket.close()` not idempotent — second close hits reassigned fd | Medium-Low | Fixed |
| [292](292.md) | `failed_execution` StopIteration/CancelledError arms leak owned exception on internal errors | Low | Fixed |
| [293](293.md) | Task trampolines clobber `_leave_task` exception, enabling null-exception error paths | Low | Fixed |
| [294](294.md) | Unchecked `PyObject_IsTrue` error (-1) treated as transport closed | Low | Fixed |
| [295](295.md) | `z_task_init` decrefs borrowed None reference when `name=None` | Low | Fixed |
| [296](296.md) | `future.cancel(positional, msg=kwarg)` leaks positional message reference | Low | Fixed |
| [297](297.md) | `add_done_callback` OOM errdefer pops entry discarding owned callback/context refs | Low | Fixed |
| [298](298.md) | `writelines` treats iterator error as exhaustion — silent truncation + pending exception | Low | Fixed |
| [299](299.md) | `IO.init` misses errdefer for `fixed_file_free` ArrayList | Low | Fixed |
| [300](300.md) | Loop shutdown `cancel_all` leaks `write_iovs_copy` for in-flight vectored writes | Low | Fixed |
| [301](301.md) | `process_dns_response` duplicates lifetime-critical response-accounting block five times | Low | Fixed |
| [302](302.md) | Dead store of computed Loop data pointer in `accept_callback` | Low | Fixed |
| [303](303.md) | `create_task` on a closed loop segfaults instead of raising RuntimeError | High | Fixed |
| [304](304.md) | `fast_new_task` failure paths double-free coro/context/name (consume-on-success ownership) | Critical | Fixed |
| [305](305.md) | Free-threaded module cleanup skips `release_python_imports` — all cached module references leak | Medium-Low | Fixed |
| [306](306.md) | `UnixSignals.link()` installs the dummy signal handler before blocking the signal — arriving signals in the window are silently lost | Medium-Low | Fixed |
| [307](307.md) | Child watcher replacement use-after-free and double-free on cancelled CQE | Critical | Fixed |
| [308](308.md) | `StreamServer` socket double-close on startup failure | Critical | Fixed |
| [309](309.md) | Premature decref and use-after-free on custom socket `create_connection` | Critical | Fixed |
| [310](310.md) | Systemic PyObject reference leaks in all socket operations on `io.queue` failure | High | Fixed |
| [311](311.md) | Task context reference leak on `task_schedule_coro` failure in `fast_new_task` | High | Fixed |
| [312](312.md) | Leaked future reference on `create_connection` dispatch failure | High | Fixed |
| [313](313.md) | Child watcher map inconsistency and handler orphan on duplicate registration | High | Fixed |
| [314](314.md) | Child watcher unhandled non-transient `waitid` error descriptor leak | High | Fixed |
| [315](315.md) | File watcher leak on `Soon.dispatch` exhaustion in `loop_watchers_callback` | High | Fixed |
| [316](316.md) | DNS resolution double-dispatch and cache invalidation race | Medium | Fixed |
| [317](317.md) | Multi-nameserver redundancy broken by premature abort in `process_dns_response` | Medium | Fixed |
| [318](318.md) | Uninitialized stack memory read in IPv4 address parser | Medium | Fixed |
| [319](319.md) | Inotify event buffer over-read & permanent watcher disarm on callback error | Medium | Fixed |
| [320](320.md) | Transport `get_extra_info` signature and family incompatibilities | Medium | Fixed |
| [321](321.md) | Exception swallowing and traceback destruction in Python loop protocol callbacks | Medium | Fixed |
| [322](322.md) | Architectural Mandate 1 violation (`unreachable` in IO error path of `z_loop_add_watcher`) | Low | Fixed |
| [323](323.md) | Dead & broken completion dispatch methods in Python event loop | Low | Fixed |
| [324](324.md) | Unchecked 64-bit integer narrowing panics across socket and transport APIs | Low | Fixed |
| [325](325.md) | Duplicated documentation comments in `task/callbacks.zig` | Low | Fixed |
| [326](326.md) | libc-style errno decoder mis-reads raw syscall returns across 5 call sites | High | Fixed |
| [327](327.md) | `create_server` sock-path error unwind double-decrefs shared references | High | Fixed |
| [328](328.md) | `create_connection(sock=)` never closes the caller's socket - wedged peers, accept-queue exhaustion, SYN-SENT hangs | High | Fixed |
| [329](329.md) | WriteTransport double-releases consumed Py_buffers in deinit; write_in_flight stuck on cancellation | High | Fixed |
| [330](330.md) | glibc tcache UAF corrupts WriteTransport ArrayList header | High | Fixed |
| [331](331.md) | `METH_FASTCALL`-only registrations reject keyword arguments (missing `METH_KEYWORDS`) | Medium-High | Fixed |
| [332](332.md) | Cancelled `getnameinfo` future aborts the process at loop close (double-dispatched DNS callback UAF) | High | Fixed |
| [333](333.md) | `IOSQE_ASYNC` on `IORING_OP_TIMEOUT` causes `timeout_remove` failure, handle leaks, and quadratic latency degradation | High | Fixed |
| [334](334.md) | `link_timeout` stores a pointer to a dead stack frame, so deferred submission arms the timeout from reclaimed memory | High | Fixed |
| [335](335.md) | `Read.perform` zero-copy branch staged a kernel-dereferenced pointer at the caller's iovec array (latent BUG-30/BUG-334 class); rejected, TALYN-015 added | Medium | Fixed |
| [336](336.md) | `call_later` timers scheduled inside a `create_connection` protocol factory fire immediately instead of after the delay | High | Fixed |
| [337](337.md) | `Cancel.perform_by_fd` passes `fd = -1` to `IORING_ASYNC_CANCEL_FD`, causing every `CancelByFd` SQE to fail with `-EBADF` | Critical | Fixed |
| [338](338.md) | Synchronous error in `Resolv.prepare_data` or `Resolv.queue` schedules `user_callback` on `Soon` queue while also returning error to caller (UAF & double-free) | Critical | Fixed |
| [339](339.md) | Self-assignment `py_xdecref` before `py_newref` on `cancel_msg_py_object` causes use-after-free on Task/Future cancellation | Critical | Fixed |
| [340](340.md) | Dispatching `Future` done callbacks after `loop.close()` dereferences freed `ready_tasks_queues` (use-after-free) | Critical | Fixed |
| [341](341.md) | GC `future_traverse` visits freed `PyObject` pointers after `run_python_future_set_callbacks` error (UAF) and `Future.release` leaks `exceptions_queue` items | Critical | Fixed |
| [342](342.md) | Unconditional double-decref of `protocol` and conditional leak or double-decref of `transport` in `unix_connect_callback` | Critical | Fixed |
| [343](343.md) | Double-close and triple-close of socket `fd` on error paths in `z_loop_create_unix_server` | Critical | Fixed |
| [344](344.md) | Double-decref of `LoopObject` (`self`) on `Soon.dispatch` failure in `z_loop_create_connection` (`sock=` path) | Critical | Fixed |
| [345](345.md) | `callback_for_python_generic_callbacks` sets `handle.cancelled = true` on normal execution, breaking `Handle.cancelled()` and causing `loop.add_signal_handler` callbacks to fire only once | Critical | Fixed |
| [346](346.md) | `FDWatcher` (`add_reader`/`add_writer`) leaks `handle` references on cancel/error and leaves raised Python exceptions pending on thread state | Critical | Fixed |
| [347](347.md) | Use-after-free and double-free in `HookHandle.cancel` and `PathWatcherHandle.cancel` after `loop.close()`, plus GC list corruption in `z_loop_add_hook` | Critical | Fixed |
| [348](348.md) | `loop_close` unlocks `loop_data.mutex` before calling `loop_data.release()` and lacks `loop_data.initialized` guard | Critical | Fixed |
| [349](349.md) | `parse_vector_call_kwargs` casts `kwargs_len` to `usize` before checking `if (kwargs_len < 0)` (Mandate #1 panic) | Critical | Fixed |
| [350](350.md) | Uninitialized `fixed_buffer_index` (`0`) on `DatagramTransportObject` corrupts `RegisteredBufferPool` when `DatagramTransport` allocation fails | Critical | Fixed |
| [351](351.md) | Stale `ReadTransport.blocking_task_id` during P15 batch dispatch cancels reused `BlockingTask` slots on `pause_reading()`/`close()`/`abort()`, and `ReadTransport.close()` omits `!self.cancelling` guard | Critical | Fixed |
| [352](352.md) | 100% reference leak of all keyword arguments in `z_loop_create_datagram_endpoint` due to double `py_newref` | High | Fixed |
| [353](353.md) | 100% reference leak of return values in `sock_sendto_callback`, `sock_recv_into_callback_with_buf`, `sock_connect_callback`, and `sock_sendall_callback` | High | Fixed |
| [354](354.md) | Memory and `PyObject` reference leak of `SocketCreationData`, `SocketConnectionData`, `ServerCreationData`, and `ServerSocketData` on DNS failure or cancellation | High | Fixed |
| [355](355.md) | Memory/reference leaks, missing Python exception before `set_future_exception`, and unresolved `Future` (infinite hang) in `create_endpoint.zig` DNS resolution callbacks | High | Fixed |
| [356](356.md) | Leaked callback structs/buffers on `orelse return set_future_exception` and unresolved futures (infinite hang) on `try` / `cancelled()` across all 7 socket operations in `ops.zig` | High | Fixed |
| [357](357.md) | Unresolved futures (infinite hang) when DNS `on_query_sent` fails on the last nameserver or `getaddrinfo_callback` / `getnameinfo_callback` error or cancel | High | Fixed |
| [358](358.md) | `Resolv.build_queries` clobbers `server_data.dns_timeout` back to `null` via struct-literal assignment | High | Fixed |
| [359](359.md) | Socket `fd` leak, `MultiConnectState` memory/reference leak, and unresolved future on error paths in `socket_connected_callback` | High | Fixed |
| [360](360.md) | Uninitialized `sockaddr.storage` read in `sock_accept_callback` and `sock_recvfrom_callback` (`AF_UNIX`), plus null `pbuf.buf` pointer cast panic in `sock_sendall`, `sock_sendto`, and `sock_recv_into` | High | Fixed |
| [361](361.md) | Unchecked `@intCast` and `@intFromFloat` panics on untrusted Python integer/float arguments across Loop, Socket, DNS, and PseudoSocket entry points (Mandate #1 violations) | High | Fixed |
| [362](362.md) | `ChildWatcher` reads uninitialized `siginfo_t` when `waitid(WNOHANG)` returns `0` with no exited child and leaks `pidfd`, callback reference, and `ChildHandler` on `on_child_exit` error/shutdown paths | High | Fixed |
| [363](363.md) | `dispatch_completion_batch` calls CPython APIs with a live exception set and aborts `Runner.start` before releasing buffers or re-arming reads | High | Fixed |
| [364](364.md) | `BlockingTasksSet.free()` ignores `self.free_count`, permanently leaking ~80 KB `BlockingTasksSet` nodes into `busy_sets` every 1024 operations (plus `reserved_slots` leak on `Overflow`) | High | Fixed |
| [365](365.md) | Allocator mismatch in `DNS.lookup` (freed via `DNS.arena` in `Cache.evict_record`) and unbounded `DNS.arena` memory growth across cache evictions and `ControlData` lifecycles | High | Fixed |
| [366](366.md) | `SubprocessTransport` leaks `pidfd` when exit watcher is cancelled during `loop.close()` or `SubprocessTransport` deallocation | High | Fixed |
| [367](367.md) | `DatagramTransport.close()` never calls `protocol.connection_lost(None)` and delays fixed-file unregistration until GC deallocation | High | Fixed |
| [368](368.md) | `BTree` child pointer shifting leaves duplicate/dangling pointer at `childs[nkeys + 1]` causing use-after-free in `change_parent`, and `split_nodes` leaks `new_node1` on OOM | High | Fixed |
| [369](369.md) | Re-entrant finalizer or GC access during `Future.release` and `future_clear` causes double-free/double-decref and null-unwrap panic in `future_result` | High | Fixed |
| [370](370.md) | `Future.remove_done_callback` compares pointer identity (`@intFromPtr`) instead of Python equality (`Py_EQ`) and leaks removed callback/context references until `Future` deallocation | High | Fixed |
| [371](371.md) | `Task.cancel()`, `Task.uncancel()`, and `Task.cancelling()` state machine bugs breaking Python 3.11+ `asyncio.TaskGroup` and `asyncio.timeout` | High | Fixed |
| [372](372.md) | `KeyboardInterrupt` and `SystemExit` raised inside a `Task` are swallowed and double-set on `task.fut.exception` (plus `exc` reference leak in `wakeup_task`) | High | Fixed |
| [373](373.md) | `Py_None` reference leaked on every coroutine step (`talyn_task_step_trampoline` / `talyn_task_throw_trampoline`) and every task registration (`register_asyncio_task`) | High | Fixed |
| [374](374.md) | Reference leaks (`_asyncio_future_blocking`, `Py_False`) and unbroken `wake_up_task_callback` reference cycle in `handle_legacy_future_object` | High | Fixed |
| [375](375.md) | `talyn/loop.py` SSL transport bugs: plaintext dropped on `SSLWantReadError`/`SSLWantWriteError`, ciphertext dropped via `os.write` on `BlockingIOError`, unflushed `_write_buffer` on `resume_writing`, and unclosed socket on handshake timeout error | High | Fixed |
| [376](376.md) | `create_server` and `_create_ssl_server` never wire `srv.server_ref = server`, breaking `Server.wait_closed()` active connection tracking | High | Fixed |
| [377](377.md) | `transport_write_lines` does not check `PyErr_Occurred()` after `PyIter_Next` returns `null`, returning `Py_None` with a live exception set (unfixed `BUG-298`) | High | Fixed |
| [378](378.md) | `StreamTransport` lifecycle bugs: `close_transports` omits `transport.is_closing = true` and schedules `connection_lost` before write buffer drains, while `close()` + `abort()` invokes `protocol.connection_lost` twice | High | Fixed |
| [379](379.md) | `WriteTransport` flow-control and `write_eof` bugs: `writing_low_water_mark` ignored until buffer hits 0, `write_eof()` silently dropped when `buffer_size > 0`, and `set_write_buffer_limits` rejects `None` and leaks positional refs | High | Fixed |
| [380](380.md) | `Record.append_callback` unconditionally accesses `self.state.pending`, panicking when a second DNS lookup hits an existing `.ptr`, `.resolved`, or `.none` cache record | Medium-High | Fixed |
| [381](381.md) | `CallbackManager` bugs: `release_dynamic_ring_buffer` calls `consume()` after `func()` and skips `cleanup` on error; `execute_*` passes un-incref'd `mod`/`cb` when `debug == false`; `DynamicRingBuffer.executed` is non-atomic | Medium-High | Fixed |
| [382](382.md) | `UnixSignals` bugs: `unlink`/`deinit` install no-op `default_signal_handler` instead of `SIG_DFL` (breaking `SIGINT`/Ctrl+C after `loop.close()`), `@as(u6, @intCast(sig))` panics on `sig == 64` or short read, `Soon.dispatch` failure leaks `handle` ref, and `deinit` skips `CancelIO` | Medium-High | Fixed |
| [383](383.md) | Missing `ring.fd >= 0` guards in `IO.deinit()`, `flush_pending_sqes()`, and `ensure_ring_for_current_thread()` (Mandate #6), lost fixed files on thread handoff, and early `self.index` release-store in `BlockingTasksSet.push()` (Mandate #5) | Medium-High | Fixed |
| [384](384.md) | Multi-server DNS premature failure on negative responses (`SERVFAIL`/`NXDOMAIN`/`NODATA`), dual-stack `A`+`AAAA` first-packet race, and missing bare hostname in `get_hostname_array` for dotless names | Medium-High | Fixed |
| [385](385.md) | `ControlData.traverse` omits `v.data.traverse()` on pending DNS user callbacks, and multiple IO callback state structs lack GC `traverse` wiring | Medium-High | Fixed |
| [386](386.md) | Unchecked `.?` on `contextvars` and `py_callback` in `Handle` after `handle_clear` (Mandate #4), repeated `__init__` memory/ref leaks in `Loop`/`Future`/`Task`/`Handle`/`TimerHandle`, and stale `blocking_task_id` reuse window in `TimerHandle` | Medium-High | Fixed |
| [387](387.md) | `FSWatcher` leaks `callback` reference and `wd` on `add_watch` error, disarms permanently on `on_inotify_event` error, and performs per-event `dupe` + $O(W^2)$ scan | Medium | Fixed |
| [388](388.md) | `StreamTransport.get_extra_info` ignores positional `default` argument (`transport.get_extra_info('unknown', 'fallback')` returns `None`) | Medium | Fixed |
| [389](389.md) | Python C-API error handling bugs: `PyObject_IsTrue(...) != 0` treating `-1` as `true`, returning `null` without setting Python exception, `setup_asyncgen_hooks` partial failure leak, and `z_loop_create_task` passing `name` to custom `task_factory` | Medium | Fixed |
| [390](390.md) | Server and endpoint creation bugs: `create_server(factory, sock=s)` fails without positional `host` and leaks earlier `StreamServer`s on partial multi-bind failure; `create_datagram_endpoint` ignores `sock=`; `create_unix_server` creates blocking socket and unlinks abstract socket paths | Medium | Fixed |
| [391](391.md) | `LoopObject.weakref_list` decref'd instead of `PyObject_ClearWeakRefs`, free-threaded `LoopType` reference leak in `loop_dealloc`, and module init error leaks in `src/lib.zig` | Medium | Fixed |
| [392](392.md) | `LRUCache.put` dangling key slice on key overwrite, `Address.parseIp6` accepting `":::1"`, `execute_task_send` running coroutine on cancelled loop shutdown, `enter_or_leave_task` partial failure corrupting `_current_tasks`, and `talyn.install()` globally disabling Python GC on 3.13t/3.14t | Medium | Fixed |
| [393](393.md) | `talyn/loop.py` & `talyn/runner.py` API compliance bugs: ignored `start_serving=False`, ignored `subprocess_exec` `**kwargs`, premature `_subprocess_popens.pop`, and incomplete `Runner.close()` | Medium | Fixed |
| [394](394.md) | Build & AST linter bugs: missing `build_options` import on `utils_unit_tests` in `build.zig`, untested `sqe_pointer_lifetime` rule in `test_rules.zig`, and whole-file substring false negatives in linter rules | Medium | Fixed |
| [395](395.md) | Dead code across the codebase: dead `RingBuffer(N)` in `callback_manager.zig`, dead `write_buf`/`read_buf` in `DatagramTransport`, dead `PseudoSocket` in `talyn/loop.py`, empty placeholder Zig files, and unused fields/helpers | Low | Fixed |
| [396](396.md) | Duplicate code and unoptimized algorithms across the codebase: 5 copy-pasted SSL protocol classes & $O(N^2)$ buffer pops in `talyn/loop.py`, pre-cache heap allocations on DNS hits, per-hostname `getrandom` syscalls in `build_queries`, and duplicated linked-timeout SQE prep | Low | Fixed |
| [397](397.md) | Duplicate `PySet_Discard` of task from `asyncio_tasks_set` in `set_result()` — `discard_from_asyncio_tasks_set` already does it | Low | Fixed |
| [398](398.md) | `register_asyncio_task()` never invokes pure-Python task registry when C accelerator is absent | Medium | Fixed |
| [399](399.md) | Ctrl-C / SIGINT hangs the event loop indefinitely because `io_uring_enter` blocks forever without signal interruption | High | Fixed |
| [400](400.md) | `loop_clear` holds the loop mutex across `Loop.release()` — deadlock with FS/child watcher teardown under free-threading | Critical | Fixed |
| [401](401.md) | `Future.__init__` re-initialization double-decrefs the loop reference, stealing a caller reference | Critical | Fixed |
| [402](402.md) | `close_transports` stashes `pending_lost_exc` after `close()` can already fire `connection_lost(None)` on read errors | High | Fixed |
| [403](403.md) | `FSWatcher` permanently disarms after the last watch is removed and a new watch is added | High | Fixed |
| [404](404.md) | `ready_tasks_queue_capacity` overflow in `ceilPowerOfTwo`: ReleaseFast SIGSEGV, ReleaseSafe integer-overflow panic | Critical | Fixed |
| [405](405.md) | Dotless hostnames are never resolved when `resolv.conf` has no search domains | High | Fixed |
| [406](406.md) | `getaddrinfo`/`getnameinfo` flags are parsed and silently ignored; `host=None` with `AI_PASSIVE` rejects valid input | Medium | Fixed |
| [407](407.md) | `create_datagram_endpoint` accepts an arbitrary `fileno()`: ReleaseFast truncates to a real fd, ReleaseSafe panics | High | Fixed |
| [408](408.md) | `DatagramTransport` `buffer_size` is never released on cancelled/closed/error send completions | Medium | Fixed |
| [409](409.md) | Custom task factory is invoked twice when it raises `TypeError`, discarding the original failure | Medium | Fixed |
| [410](410.md) | Unconditional 10 ms `nanosleep` in the idle poll path adds ~10 ms to every I/O/timer completion | High | Fixed |
| [411](411.md) | `create_connection` leaks the Future and `protocol_factory` references on post-setup errors | Medium | Fixed |
| [412](412.md) | Connect callback state is destroyed while its io_uring SQE is still queued when `task_ids.append` fails | Critical | Fixed |
| [413](413.md) | `UnixSignals.link` leaves a freed callback in the BTree when dispatching the replaced callback fails | Critical | Fixed |
| [414](414.md) | Task-churn steady-state native footprint ≈3× the asyncio baseline (bounded warm-up high-water, arena retention; era-uniform, fix targeted at v0.11.1) | Medium-Low | Open |
| [415](415.md) | The BUG-399/BUG-410 watchdog's own cancellation CQE unblocks every later wait, spinning an idle runner at ~3.2k iterations/s and starving foreign GIL threads (wormhole ad-block update freeze; the `reserved_slots == 0` downgrade co-produces the same spin in true idling) | High | Fixed |
| [416](416.md) | `Loop.get_exception_handler` missing - prompt_toolkit et al. crash at boot with `NotImplementedError` (three sibling exception-handler APIs implemented, the getter fell through to the abstract stub) | High | Fixed |
| [417](417.md) | `add_reader` wake-up quantization ~100 us under sporadic single-byte reads (min 3.2 us exists; most wakes land on a tick - reader completion wait path) | Low | Open |
| [418](418.md) | Chained `run_in_executor` hand-off slower than stdloop (77 us vs 32 us on the audit host; locally confirmed 3x) - executor-completion wake integration | Low | Fixed |
| [419](419.md) | `execute_task_throw` cancelled arm double-decrefs the `Task` (errdefer + manager `cleanup_task`) | Critical | Fixed |
| [420](420.md) | `task_clear` decrefs `result` before nulling (re-entrant finalizer UAF) | High | Fixed |
| [421](421.md) | DNS resolv.conf short `read()` parses uninitialized bytes | High | Fixed |
| [422](422.md) | BTree split OOM leaves an overfull node (next insert out-of-bounds) | High | Fixed |
| [423](423.md) | `interleave_address_list` integer underflow (panic / mis-order) | High | Fixed |
| [424](424.md) | `stream_clear` frees the loop reference before unregistering the fixed file | High | Fixed |
| [425](425.md) | `transport_force_close` never settles `connection_lost` directly (latent hardening gap) | High | Fixed |
| [426](426.md) | Stream transport init error paths miss `PyObject_GC_UnTrack` | High | Fixed |
| [427](427.md) | Pseudo-socket aliases the transport fd without `dup` | High | Fixed |
| [428](428.md) | `IO.deinit` frees the task pool/registered buffers before closing the ring | High | Fixed |
| [429](429.md) | `queue_eof` deferred `SocketShutdown` races the fd close | Medium | Fixed |
| [430](430.md) | Datagram `sendto` low-water check runs before the `buffer_size` decrement | Medium | Fixed |
| [431](431.md) | `datagram_close` does not release the receive buffer | Medium | Fixed |
| [432](432.md) | `CancelByFd` queued then immediate `close(fd)` race | Medium | False Positive |
| [433](433.md) | DNS response-count modulo can resolve early and drop AAAA records | Medium | Fixed |
| [434](434.md) | `InlineQueue.append` promotion never clears `inline_len` | Medium | Fixed |
| [435](435.md) | `cancel_all` skips `.none` tasks, leaking their reserved slot | Medium | Fixed |
| [436](436.md) | Parser strictness gaps: `parseIp4` trailing dot; `parse_name` empty name | Low | Fixed |
| [437](437.md) | `pseudosocket.getsockopt` int-vs-bytes keyed off the wrong condition | Low | Fixed |
| [438](438.md) | `accept_callback` uses a stale `should_reenqueue` after `connection_made` may close the server | Low | Fixed |
| [439](439.md) | Cancelled read completions do not release `protocol_buffer` | Low | Fixed |
| [440](440.md) | `Future.get_loop()` returns NULL without an exception on a `tp_new`-only Future | Low | Fixed |
| [441](441.md) | `future.cancel(positional, msg=...)` leaks the positional message reference | Low | Fixed |
| [442](442.md) | `add_done_callback` no-op leaks caller-transferred references | Low | Fixed |
| [443](443.md) | `MultiConnectState.init` leaks the struct on `PyList_New` failure | Low | Fixed |
| [444](444.md) | io/scheduling dead code and micro-issues | Low | Fixed |
| [445](445.md) | Dead `Record.hostname` field (written but never read in production) | Low | Fixed |
| [446](446.md) | `handle_talyn_future_object` unwraps `future.py_loop.?` with no released/null guard (BUG-440 sibling) | Medium | Fixed |
| [447](447.md) | Pseudo-socket `close()` never invalidates the transport — teardown closes a possibly-reused fd (mirror of BUG-427) | High | Fixed |
| [448](448.md) | BTree `replace()` shares BUG-422's swallow (`insert_in_node(...) catch return null`) | Medium | Fixed |
| [449](449.md) | `import talyn` fails outright on Python 3.13/3.13t (`_py_all_tasks` is 3.14+) | High | Fixed |
| [450](450.md) | `enter_or_leave_task` double-syncs the shared 3.13 current-task registry | High | Fixed |
| [451](451.md) | `talyn_module_exec` leaks heap type references when `PyModule_AddObject` fails | Medium | Fixed |
| [452](452.md) | Stale `.orig` source copies inside `src/` mislead audits and recursive tooling | Low | False Positive |
| [453](453.md) | `PyException_SetCause` steals exception ref and receives `PyTypeObject*` from `PyErr_Occurred` | Critical | Fixed |
| [454](454.md) | `execute_hooks` use-after-free when a hook cancels a later hook | Critical | Fixed |
| [455](455.md) | Generic `tp_new` leaves fd sentinel 0 in StreamServer and SubprocessTransport | Critical | Fixed |
| [456](456.md) | `create_socket_connection` uses future after creation-data deinit | Critical | Fixed |
| [457](457.md) | Handle GC traversal visits stale `python_payload` pointers after clear | Critical | Fixed |
| [458](458.md) | Pre-park CQE drain overwrites full completion batches | High | Fixed |
| [459](459.md) | Hook callback exceptions leave live Python exception on thread state | High | Fixed |
| [460](460.md) | Task cleanup skipped on outer error completion paths | High | Fixed |
| [461](461.md) | Fatal exceptions from future done callbacks wrapped in `BaseExceptionGroup` | High | Fixed |
| [462](462.md) | `release_dynamic_ring_buffer` leaves pending Python exception | High | Fixed |
| [463](463.md) | PseudoSocket `getpeername`/`setsockopt` hit unreachable on closed fd | High | Fixed |
| [464](464.md) | Residual BUG-385 GC traversal gaps in async IO callback state structs | Medium-High | Fixed |
| [465](465.md) | `z_create_socket_connection` leaks creation data on pre-errdefer errors | High | Fixed |
| [466](466.md) | Stream BufferedProtocol empty `get_buffer` panics on null buf unwrap | High | Fixed |
| [467](467.md) | TLS client handshake waiter hangs when peer closes before handshake | High | Fixed |
| [468](468.md) | `_SSLTransportWrapper.write` bypasses pending plaintext write buffer | High | Fixed |
| [469](469.md) | Fatal SSL write errors never close transport or notify protocol | High | Fixed |
| [470](470.md) | `connect_accepted_socket` with ssl performs client-side TLS handshake | High | Fixed |
| [471](471.md) | `subprocess_exec` swallows protocol-factory errors and returns wrapper | High | Fixed |
| [472](472.md) | `SubprocessTransport` missing `is_closing` and close without `connection_lost` | High | Fixed |
| [473](473.md) | Subprocess stream protocol duplicates pipe transports and leaks caches | Medium | Fixed |
| [474](474.md) | `pidfd_exit_callback` reads uninitialized `siginfo_t` on WNOHANG no-state-change | High | Fixed |
| [475](475.md) | Datagram heap receive buffer leaks if cleanup runs after loop close | Medium | Fixed |
| [476](476.md) | `create_server` `sock=` dup fd leaks before StreamServer ownership | Medium | Fixed |
| [477](477.md) | DNS lookup OOM returns `null` without callback or exception | Medium | Fixed |
| [478](478.md) | Cancelled `create_transport_and_set_future_result` leaves future pending | Low | Fixed |
| [479](479.md) | `create_connection` kwargs family/proto/local_addr/flags never applied | Medium | Fixed |
| [480](480.md) | `parse_vector_call_kwargs` overwrites prefilled slots without releasing | Medium | Fixed |
| [481](481.md) | `ensure_fd_limit` lowers inherited soft RLIMIT_NOFILE to 8256 | Medium | Fixed |
| [482](482.md) | Subprocess pipe transports lifecycle/flow-control defects | High | Fixed |
| [483](483.md) | `start_serving=False` ignored and `Server.serve_forever`/close lifecycle hangs | Medium | Fixed |
| [484](484.md) | `talyn_module_exec` errdefers dead in `c_int` function | Medium | Fixed |
| [485](485.md) | `py_decref_and_set_null` decrefs before clearing pointer | Medium | Fixed |
| [486](486.md) | Future done callback slice invalidated by reentrant `Future.__init__` | Critical | Fixed |
| [487](487.md) | `Future.add_done_callback` OOM leaks context/callback references | Low | Fixed |
| [488](488.md) | `z_task_init` still decrefs borrowed `None` when `name=None` (BUG-295 live) | Low | Fixed |
| [489](489.md) | TimerHandle re-initialization leaves cancelled state and old timer armed | Low | Fixed |
| [490](490.md) | `Handle.cancelled()` inconsistent between threadsafe and non-threadsafe handles on `loop.close()` | Low | Fixed |
| [491](491.md) | `create_unix_server` double-decrefs server if `set_future_exception` fails | Low | Fixed |
| [492](492.md) | Datagram `get_extra_info` ignores caller default on closed/failed fd and takes unneeded owned None | Low | Fixed |
| [493](493.md) | Missing loop thread/fork guards in several Loop entry points | Low | Fixed |
| [494](494.md) | `IO.init` leaks `fixed_file_free` storage on `register_files_update` failure | Low | Fixed |
| [495](495.md) | Five duplicated SSL protocol state machines have diverged fixes | Medium | Fixed |
| [496](496.md) | Test-only Python pipe bridge, dispatch helpers, and legacy PseudoSocket | Low | Fixed |
| [497](497.md) | `create_server` manual IP parser duplicates Address.fromPyAddr and accepts leading zeros | Low | Fixed |
| [498](498.md) | Dead/ignored config fields in server and connection creation data | Low | Fixed |
| [499](499.md) | DNS response parser swallows PTR errors and accepts partial malformed answers | Low | Fixed |
| [500](500.md) | Subprocess stdin flush clears in-flight chunk before blocking write, racing drain() and write_eof() | High | Fixed |
| [501](501.md) | Runner signal check discards already-harvested CQEs before fetch_completed_tasks | High | Fixed |
| [502](502.md) | pidfd exit OOM strands subprocess transport without exit/connection_lost and risks killing a reused PID | Medium-High | Fixed |
| [503](503.md) | Subprocess pidfd cancellation drops connection_lost and close fallback fabricates returncode -1 without reaping | Medium | Fixed |
| [504](504.md) | Remaining PyArg_ParseTuple/PyArg_ParseTupleAndKeywords sites test < 0 instead of == 0 | High | Fixed |
| [505](505.md) | _SSLTransportWrapper.write_eof sends raw EOF while TLS plaintext or ciphertext remains buffered | High | Fixed |
| [506](506.md) | SSL handshake timeout defaults inconsistent across five paths; TimeoutError to ConnectionAbortedError change undocumented | Medium | Fixed |
| [507](507.md) | subprocess_exec still classifies stream protocol with hasattr(protocol, "stdin") | Low | Fixed |
| [508](508.md) | connect_accepted_socket leaks sock on SSL timeout/context validation and protocol_factory failures | Medium | Fixed |
| [509](509.md) | Parked-runner regression gate lacks active user IO/timer shape | Low | Fixed |
| [510](510.md) | DNS response-processing OOM escapes callback and can leave lookup unsettled | High | Fixed |
