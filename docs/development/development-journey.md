---
type: article
title: Talyn Development Journey
description: The complete historical narrative and timeline of developing Talyn, sorted chronologically from the latest release back to the project's inception.
tags: [history, documentation, journey, roadmap]
timestamp: 2026-12-18T00:00:00Z
---

# Talyn Development Journey

Talyn is a production-grade, crash-resistant, and realistically fast `asyncio` event loop drop-in replacement for Python, powered by **Zig** and **io_uring**.

This document chronicles the engineering narrative and technical milestones of Talyn in **reverse chronological order**—starting with our latest release and architectural breakthroughs, and stepping back through performance optimizations, cross-platform builds, and deep audits to the project's original genesis.

---

## Dual Zig 0.16.0 & 0.17.0 Toolchain Compatibility (2026-10-07)

Talyn achieved dual-toolchain compatibility, enabling building, linting, and running full test suites identically on both **Zig 0.16.0** (system default) and **Zig 0.17.0** from a single source tree without version branches leaking into domain logic.

### The Zig 0.17 Migration Challenge

Zig 0.17 introduced major breaking changes across the compiler and standard library:
1. **Removal of `@cImport`**: Zig 0.17 completely removed the `@cImport` builtin. All C headers must be translated via `b.addTranslateC` in `build.zig`.
2. **`@bitCast` Constraints**: `@bitCast` between non-packed structs (such as `std.posix.timespec` and `std.os.linux.kernel_timespec`) is forbidden in 0.17.
3. **Std API Removals & Renames**: `std.fmt.bufPrintZ` was removed in favor of `std.fmt.bufPrintSentinel(..., 0)`; `std.meta.Int` was replaced by the `@Int` builtin; `.{v} ** N` array repetition was replaced by `@splat(v)`; `std.meta.fields` return types and `std.meta.declarations` shapes diverged.
4. **AST Parser Changes**: `std.zig.Ast.parse` changed signature and token tags (`asterisk_asterisk` was removed from `Token.Tag`).

### Architectural Solution: Portable Common Subset

Rather than maintaining separate version forks, Talyn adopted a portable common-subset strategy:
- **Build-Level C Translation**: Defined `src/c_python.h` containing all necessary C definitions and configured `build.zig` to translate it using `b.addTranslateC` for both compilers, maintaining strict adherence to TALYN-001.
- **Strictly Confined Version Branching**: All compiler-specific branching is confined to `build.zig` (for `OptimizeMode` casing) and `tools/linter/` (for AST parsing options). Zero version checks leak into core domain code.
- **Validation**: All 66 Zig unit tests, AST linter rules, and the complete 4-interpreter test matrix (`./scripts/test_all.sh --starburst --verbose`) pass with zero regressions on both Zig 0.16.0 and Zig 0.17.0.

---

## v0.11.7 — Review Follow-Up Hardening (BUG-500..510)

**v0.11.7** is a focused hardening patch covering the 16 follow-up commits after `v0.11.6` (`revs 1354–1369` plus version bump): it resolves **11 tracked issues** (`BUG-500..510`) and closes the edge caveats found in two subsequent reviews, bringing the tracker to **492 Fixed / 15 False Positive / 2 Open** (`BUG-414` and `BUG-417`) across **509** tracked issues (`1–510`, skipping `97`):

- **Subprocess & pipe hardening (`BUG-500`, `BUG-502`, `BUG-503`, `BUG-507`)**: Tracked `_WritePipeTransport` in-flight chunks across blocking `flush()`/`drain()`/`write_eof()`/`close()`; completed pidfd returncode-OOM teardown without hanging or stale-PID `SIGKILL`; removed fabricated `-1` native exits, delivered `connection_lost` on cancelled watchers, and killed/reaped still-running children on cancellation/close fallback; unified protocol detection on `isinstance(SubprocessStreamProtocol)`.
- **Runner & signal path (`BUG-501`, `BUG-509`)**: Fetched already-harvested CQEs before propagating pending Python signal errors so caught `KeyboardInterrupt` cannot strand completions; added an active user-IO/timer parked-loop foreign-thread yield test with bounded timeout.
- **SSL/TLS (`BUG-505`, `BUG-506`, `BUG-508`)**: Fixed `write_eof()` FIN ordering and write-after-EOF rejection, guarded deferred-flush fatal SSLError on retry paths, unified the 60s handshake timeout default, documented the `ConnectionAbortedError` compatibility change, and closed accepted sockets on all setup/validation/`protocol_factory` failures.
- **Python C-API & DNS (`BUG-504`, `BUG-510`)**: Changed all remaining `PyArg_ParseTuple`/`PyArg_ParseTupleAndKeywords` checks to `== 0`; explicitly settled DNS response/query callbacks on OOM with a `FailingAllocator` regression test.
- **Version bump & docs refresh**: Bumped version to **`0.11.7`** in [pyproject.toml](../../pyproject.toml), [build.zig.zon](../../build.zig.zon), and [tools/linter/main.zig](../../tools/linter/main.zig) (`v0.11.7-dev`); refreshed [README.md](../../README.md), [bugs/index.md](bugs/index.md), and [log.md](log.md).
- **Validation**: `./scripts/test_all.sh --python=3.13,3.13t,3.14,3.14t,3.15,3.15t --starburst --zig16=/usr/bin/zig --zig17=/opt/zig/0.17.1/zig --verbose` green (`14 passed, 0 failed`, 8m 25s; `577 passed, 1 xfailed` on non-free-threaded Pythons and `576 passed, 1 skipped, 1 xfailed` on free-threaded Pythons, all stdlib `asyncio` suites green, `168/168` Zig unit tests on both compilers, lint 0 violations).

---

## v0.11.6 — Deep Audit Sweep (BUG-451, BUG-453..499) & SSL State-Machine Unification

**v0.11.6** is a comprehensive memory-safety, GC, SSL/TLS, subprocess, and CPython conformance release covering 55 commits since `v0.11.5` (`rev 1295` → `rev 1350`), fixing **48 tracked issues** (`BUG-451` and `BUG-453..499`; `BUG-452` confirmed False Positive) and bringing the tracker to **481 Fixed / 15 False Positive / 2 Open** (`BUG-414` and `BUG-417`) across **498** tracked issues (`1–499`, skipping `97`):

- **Critical Memory, GC & C-API Safety (`BUG-453..457`, `BUG-486`)**: Fixed `PyException_SetCause` reference stealing and `PyErr_Occurred` type misuse (`BUG-453`); deferred hook node removal during `execute_hooks` traversal (`BUG-454`); added explicit `tp_new` fd sentinels (`-1`) to `StreamServer` and `SubprocessTransport` (`BUG-455`); pinned future reference across creation-data deinit in `create_socket_connection` (`BUG-456`); restricted `Handle` GC traversal to owned fields instead of borrowed `PythonPayload` pointers (`BUG-457`); and detached `callbacks_queue` / `exceptions_array` before callback dispatch to survive reentrant `Future.__init__` (`BUG-486`).
- **Event Loop, Tasks, Futures & Handles (`BUG-458..462`, `BUG-484`, `BUG-485`, `BUG-487..490`, `BUG-493`, `BUG-494`)**: Removed the pre-park CQE overwrite loop dropping full batches (`BUG-458`); routed hook callback Python exceptions and cleared live exceptions in `release_dynamic_ring_buffer` (`BUG-459`, `BUG-462`); finalized task resources on all outer error/cancelled paths (`BUG-460`); propagated `KeyboardInterrupt`/`SystemExit` out of future done callbacks (`BUG-461`); moved `talyn_module_exec` cleanup into a `!void` helper (`BUG-451`, `BUG-484`); detached pointers before decref in `py_decref_and_set_null` (`BUG-485`); fixed `add_done_callback` OOM reference leaks (`BUG-487`), borrowed `None` decref in `z_task_init` (`BUG-488`), `TimerHandle` re-init rejection (`BUG-489`), `Handle.cancelled()` stdlib parity + atomic state access (`BUG-490`), missing loop thread/fork guards + stack-local DNS hostname buffer (`BUG-493`), and `IO.init` `fixed_file_free` errdefer (`BUG-494`).
- **SSL/TLS Correctness & Consolidation (`BUG-467..470`, `BUG-495`)**: Resolved client handshake waiters on early peer EOF/close (`BUG-467`); preserved FIFO plaintext write ordering and buffer accounting in `_SSLTransportWrapper.write` (`BUG-468`); forced transport close and protocol notification on fatal SSL write errors (`BUG-469`); switched `connect_accepted_socket(..., ssl=...)` to perform a server-side TLS handshake (`BUG-470`); and consolidated all five duplicated Python SSL protocol state machines into a single `_SSLProtocol(asyncio.BufferedProtocol)` in `talyn/loop.py` (`BUG-495`).
- **Subprocess & Pipe Transport Lifecycle (`BUG-471..474`, `BUG-482`, `BUG-496`)**: Propagated protocol factory errors before spawning and returned the user protocol directly (`BUG-471`); added `SubprocessTransport.is_closing()` and complete close/teardown lifecycle (`BUG-472`); unified pipe transport caching and stream protocol detection (`BUG-473`); zero-initialized `siginfo_t` and checked `io_uring_err`/`PyLong_FromLong` in `pidfd_exit_callback` (`BUG-474`); fixed subprocess pipe lifecycle, flow control, drain safety, and `_ReadBridge`/`_WriteBridge` callback defects (`BUG-482`, `BUG-496`).
- **Transports, Sockets, Servers, GC & DNS (`BUG-463..466`, `BUG-475..481`, `BUG-483`, `BUG-491`, `BUG-492`, `BUG-497..499`)**: Replaced `std.posix` panicking calls in `PseudoSocket` with raw syscalls (`BUG-463`); wired GC traversal across all async IO callback state structs (`BUG-464`); fixed `create_connection`/`create_server`/`create_unix_server` cleanup, `sock=` dup fd ownership, kwargs enforcement (`family`, `proto`, `local_addr`, `flags`), `start_serving=False`, `Server.serve_forever`/close lifecycle, canonical `Address.fromPyAddr` parsing, and dead native SSL kwargs removal (`BUG-465`, `BUG-476`, `BUG-478..480`, `BUG-483`, `BUG-491`, `BUG-497`, `BUG-498`); guarded empty `BufferedProtocol.get_buffer()` (`BUG-466`); fixed datagram heap buffer release after loop close and `get_extra_info` default handling (`BUG-475`, `BUG-492`); preserved inherited soft `RLIMIT_NOFILE` in `ensure_fd_limit` (`BUG-481`); and hardened DNS OOM propagation, `A`/`AAAA` `r_data_len` checks, `PTR` error propagation, `build_query` bounds validation, and per-packet atomic answer staging (`BUG-477`, `BUG-499`).
- **Verification**: Full six-interpreter `./scripts/test_all.sh --starburst` matrix (`3.13`, `3.13t`, `3.14`, `3.14t`, `3.15`, `3.15t`) + dual Zig toolchains (`0.16.0` & `0.17.1`) green at `rev 1350` (`14 passed, 0 failed` in `8m 31s`; `567 passed, 1 xfailed` on `3.13`/`3.13t`/`3.14`/`3.15` and `566 passed, 1 skipped, 1 xfailed` on `3.14t`/`3.15t` plus all stdlib `asyncio` suites; `166/166` Zig unit tests on both `0.16.0` and `0.17.1`; `0` AST linter violations across `126` Zig and `6` Python files).
- **Compatibility note — SSL handshake timeouts (`BUG-495` / `BUG-506`)**: All five TLS paths now default `ssl_handshake_timeout=None` to 60 seconds (matching CPython `sslproto`), and handshake timeout failures raise `ConnectionAbortedError` consistently. Callers that previously caught `TimeoutError` from `start_tls()` or Unix SSL client handshakes should catch `ConnectionAbortedError` (or `OSError`).

---

## v0.11.5 — Open-Bug Fix Sweep (BUG-416, BUG-418..450) & Python 3.13 Matrix Recovery

**v0.11.5** is a broad stability, conformance, and memory-safety release covering 54 commits since `v0.11.4` (`rev 1240` → `rev 1294`), driving the tracker to **433 Fixed / 14 False Positive / 2 Open** (`BUG-414` and `BUG-417`) across **449** tracked issues (`1–450`, skipping `97`):

- **Consumer Compatibility (`BUG-416`)**: Implemented `Loop.get_exception_handler()` (returning `_user_exception_handler`, `None` while the default handler is active) and `Loop.slow_callback_duration = 0.1` in `talyn/loop.py`, resolving `prompt_toolkit` / `pyvim` boot crashes (`NotImplementedError` / `AttributeError`) with regression coverage in `tests/test_exception_handler_api.py`.
- **Executor Hand-Off Latency (`BUG-418`)**: Changed `DynamicRingBuffer.reset()` in `src/callback_manager.zig` from sweeping `executed` across all `524,288` slots on idle ticks to an $O(1)$ index reset, dropping chained `run_in_executor` hand-off cost from `0.077–0.11 ms/hop` to `0.016–0.020 ms/hop` (`stdloop` parity / faster).
- **Audit Revalidation & Fix Sweep (`BUG-419..448`, `BUG-432` confirmed False Positive)**:
  - *Task & Future*: Removed double-decref on the cancelled arm of `execute_task_throw` (`BUG-419`); detached `result` before decref in `task_clear` (`BUG-420`); enforced `InlineQueue.heap.capacity > 0` as the authoritative heap-mode invariant (`BUG-434`); guarded null `py_loop`, null vectorcall `args`, duplicate `msg`, and released futures across `Future.get_loop()`, `Task.get_name()`, `handle_talyn_future_object`, `future_cancel`, and `add_done_callback` (`BUG-440`, `BUG-441`, `BUG-442`, `BUG-446`).
  - *Transports, Sockets, Server & `io_uring`*: Fixed `stream_clear` fixed-file cleanup ordering (`BUG-424`), `transport_force_close` `connection_lost` settlement (`BUG-425`), stream init `PyObject_GC_UnTrack` (`BUG-426`), `PseudoSocket` `dup()` ownership + `tp_dealloc` + closed `get_extra_info` fallback (`BUG-427`, `BUG-447`), `IO.deinit()` closing `ring` before freeing `BlockingTasksSet`/registered buffers (`BUG-428`), `queue_eof` SQE flush (`BUG-429`), datagram low-water and receive-buffer release ordering (`BUG-430`, `BUG-431`), `BlockingTask.live` accounting in `cancel_all` (`BUG-435`), `pseudosocket.getsockopt` CPython `0 <= buflen <= 1024` bounds (`BUG-437`), `accept_callback` runtime re-arm check (`BUG-438`), `protocol_buffer` take-and-zero before `PyBuffer_Release` (`BUG-439`), and six `io`/scheduling fixes (`BUG-444`).
  - *DNS, Network & Containers*: Added short-read accumulation for `resolv.conf` (`BUG-421`), preallocated `BTree` split cascade + rollback for `insert()`/`replace()` (`BUG-422`, `BUG-448`), `interleave_address_list` underflow guard (`BUG-423`), per-candidate `responses_per_hostname` + `QuerySlot.answered` dedup + `.{}` initialization + multi-server gating (`BUG-433`), `parseIp4` trailing-dot & `parse_name` root-terminator/reserved-label/pointer checks (`BUG-436`), `MultiConnectState.init` `errdefer` (`BUG-443`), and removal of dead `Record.hostname` (`BUG-445`).
- **Python 3.13 / 3.13t Compatibility (`BUG-449`, `BUG-450`)**: Tolerated missing `asyncio.tasks._py_all_tasks` on Python `≤ 3.13` and added a pure-sync guard for the shared `_current_tasks` dict on Python `3.13`.
- **Verification**: Full six-interpreter `./scripts/test_all.sh --starburst` matrix green at `rev 1294` (`14 passed, 0 failed`); post-bump verification green for `zig fmt --check`, `zig build`, `zig build lint` (`0` violations), `zig build test` (`0.16.0` `153/153`, `0.17.0`, `0.17.1`), and Python `3.15` Starburst (`4 passed, 0 failed`: `zig-0.16`, `zig-0.17`, `512 passed, 1 xfailed` pytest + stdlib asyncio).

---

## v0.11.4 — BUG-415: Runner Parking Integrity (the Wormhole Freeze)

**v0.11.4** closes **BUG-415**, the user-reported wormhole frost: `--update-ad-block-db` hanging forever at the final ~150k-row aiosqlite write. The chase started from a plausible-but-wrong hypothesis (an idle non-blocking spin holding the GIL) and ended machine-confirmed on a different, sharper truth: the **BUG-399/BUG-410 watchdog rewrite made the blocking wait self-unblocking** — each entry cancels its own timeout, the cancellation's CQE lands in the ring, and every later `copy_cqes(, 1)` returns instantly — so `run_forever` cycled at ~3.2k iterations/s with one GIL save/restore per cycle while the aiosqlite worker thread starved for GIL windows (the DB write crawled at ~16 KB per 30 s). Era-wheel bisect pinned the introducer **after v0.10.0/rev 1173** (v0.10.0 completes the same flow in ~2 s), exactly matching the user's upgrade report. The fix is structural, not a workaround: **drain completed CQEs before parking; cancel the watchdog only after the wait; drop the `reserved_slots == 0` downgrade** — restoring plain-asyncio parking semantics (idle = `epoll_wait`-shaped, GIL *released*, bounded by the 100 ms watchdog, woken cross-thread by the persistent eventfd read). Rejected-on-the-way: removal of the downgrade alone (A/B: still froze — wormhole's idle carries 5 in-flight ops), and any P23 re-attribution (the 1.28×/1.30× bench plateau and era-deltas +0.0% say otherwise). Shipped with a 3-test offline regression gate (`tests/test_foreign_thread_yield.py`: parked-loop GIL yield to foreign threads, eventfd wake latency, sequential worker dispatch shape), dual-toolchain 84/84, lint 0, and the BUG-415 trail in [docs/development/bugs/415.md](bugs/415.md). Tracker: 400 Fixed / 13 FP / 1 Open (BUG-414) across 414 bugs.

---

## v0.11.3 — Review Hardening: Pure-Only Path Fix, Restore-on-Release & the Regression Matrix

**v0.11.3** is the review-hardening release over the v0.11.2-tagged code. The external review found two real path defects: (1) the stage-3b pure-registry fallback was **unguarded**, so the accelerator-absent (BUG-398 pure-only) configuration double-entered/left per task-step, failing every step's leave via the stdlib RuntimeError — fixed with the `py_func != func` guard and **dynamically validated** on a pure-binding exclusion wheel (4 passed / 11 FAILED pre-fix → green post-fix); (2) the BUG-414-stage-2 InlineQueue "stale span" report was **measured as a false positive** (the exception-delivery errdefer pop-drain *consumes* the stale span mid-function — `Future.release`/traverse observe an empty span; span-discipline unit tests added and wired into the talyn test root, which rev 1219's omission had left out of `zig build test`). Hardening extras: the `_py_all_tasks` rebind is **restore-on-release** (no process-globals mutation after talyn unloads) with a loud `std.log.err` degrade; the ring_blocked release/acquire demotion was re-audited and accepted; BUG-414's "fully CPython-side" characterization was tightened to *inference by negative evidence*; the leak gate documents its 24 s warm-up-peak window; and the README documents the **CPython 3.13+ source-build floor**.

The release also carries **BUG-415, found after the review fixes**: the user-reported wormhole ad-block-update freeze (`--update-ad-block-db` hangs indefinitely at the final ~150k-row aiosqlite write). gdb + strace + a diagnostic wheel isolated the real mechanism: the BUG-399/BUG-410 watchdog rewrite made the blocking wait self-unblock on the watchdog's own cancellation CQE — from the second entry onward the "blocking" branch never parked, the runner cycled the GIL at ~3.2k iterations/s, and foreign Python threads (the aiosqlite worker releasing/re-acquiring the GIL per row step) were starved; combined with the old `reserved_slots == 0` downgrade that also spun true idles. The fix drains CQEs before parking, cancels the watchdog only *after* the wait, and drops the downgrade — era-wheel A/B (v0.10.0 completes in ~2 s; the v0.11.x content freezes; post-fix completes in ~1-2 s), Task Spawn retained (1.28× / 1.30×, era-delta +0.0%), 84/84 dual-toolchain tests, lint 0, and a new 3-test regression gate `tests/test_foreign_thread_yield.py`. Trail: [docs/development/bugs/415.md](bugs/415.md). **Timing note:** the fix commit (rev 1238) landed immediately *after* the v0.11.3 tag was cut (rev 1237), so the freeze fix ships with the next patch release (v0.11.4).

---

## v0.11.2 — Task Spawn Speed Recovery (P23): 1.34× / 1.31×, Zero Fixes Reverted

**v0.11.2** recovers the task-spawn throughput lost in the v0.9.x hardening band — the era bisect pinned the cliff to **revs 992..1002** (the BUG-268..BUG-304 band), and the recovery shipped as four contract-preserving stages (revs 1224/1226/1228/1229): accelerator-only registration with the *pure-registry view rebinding* (`asyncio.tasks._py_all_tasks` → the accel `all_tasks`, satisfying BUG-268's dual-registry test with zero per-task Python work), the removal of the always-stale `_py_current_task` probe, native `_current_tasks` dict sync (captured pure dict, stdlib-parity RuntimeError fallbacks), and the `ring_blocked` ordering demotion (release/acquire under the runner mutex pair). Task Spawn lands at **1.34× py3.14 (0.0957 s) / 1.31× py3.15** against the v0.9.0-era 1.74× — the remaining floor is the documented registry semantics cost plus **BUG-414's CPython-side per-task churn high-water** (whose gate, `tests/test_longrun_leak_gate.py`, tracks it as Open). The chronicle records two honest lessons: a naive `hg backout` exclusion measured a false negative (later re-plumbing — always grep the post-backout source), and a loop-carried registry cache measured below bench resolution and was reverted. Verification per stage: dual-toolchain 82/82, lint 0, clean-venv pytest suites green.

---

## v0.11.1 — BUG-414 Footprint Stages 1+2 & the Measurement Infrastructure

**v0.11.1** is a maintenance release born of the v0.11.0-era deep-dive: the task lifecycle's memory behavior got measured honestly, and two verified remediation stages shipped for **BUG-414** (lazy `exceptions_queue` growth + `InlineQueue` small-buffer Optimization for the per-Future callbacks/exceptions containers). The release's true outcome is *scientific*: a 3-minute task-churn soak (plateau ~61 MB vs the asyncio control's ~22 MB, stable across era wheels) proved the remaining high-water is **CPython-side per-task object churn** — a *shared* lever with the task-spawn-speed recovery, since the ~75%-attributed registry bookkeeping (BUG-268/279) and the interpreter churn sit on the same per-task path. The era bisect machinery (same-host 12-repeat anchored bench, tagged-clone builds) plus the falsified-hypotheses catalog ([BUG-414](bugs/414.md)) and a `hg backout` false-negative process lesson are all recorded. The `tests/test_longrun_leak_gate.py` comparative footprint gate ships in `xfail(strict=True)` state, becoming mandatory once BUG-414's plateau meets its control. BUG-414 stays Open by evidence; the fix lever lands with **P23** as **v0.11.2**. Verification: dual-toolchain 82/82, lint 0, clean-venv pytest green (the `test_future.py` refcount flake was pinned as a system-site-packages-only artifact).

---

## v0.11.0 — Python 3.15 Support, the 2026-11-01 Audit Sweep (BUG-400..413), and Verified-Refactor Discipline

**v0.11.0** is the first release on the main line to carry full **Python 3.15** and free-threaded **3.15t** support: `scripts/test_all.sh` runs the whole suite across six interpreters (`3.13`, `3.14`, `3.15`, `3.13t`, `3.14t`, `3.15t`), and the pre-release verification passes 489 pytest tests on 3.15/3.15t. (The point releases v0.10.1–v0.10.4 tagged on the `pre-py315` branch predate 3.15 support and never emitted 3.15 wheels; main bypasses them to land at 0.11.0.)

The centerpiece is the **2026-11-01 container audit** (14 confirmed findings, BUG-400..BUG-413) with all fixes resolved and regression-tested (`tests/test_review_regressions.py`, 10 tests; updated `getaddrinfo` host=None expectations):

- **Loop teardown (BUG-400)**: `Loop.release()` now claims the teardown under the mutex and runs `release_claimed()` without it — the old hold-across-release deadlocked against FS/child-watcher teardown under free-threading.
- **Future/Task correctness**: no double-decref of `py_loop` on Future re-init (BUG-401); `pending_lost_exc` is stashed before read/write `close()` can fire `connection_lost(None)` (BUG-402); custom task factories are retried only for the unexpected-kwarg `TypeError`, preserving the original exception (BUG-409).
- **FSWatcher (BUG-403)**: `ensure_inotify` re-arms the read when a watch is re-added after the list drained.
- **Overflow & validation (BUG-404/407/412)**: `ceilPowerOfTwo`/`grow` reject overflow as `MemoryError` (2⁶³+1 wrapped to 0 and SIGSEGV'd); `fileno()` values are narrowed and range-checked before `dup()`; connect SQEs reserve their `task_ids` slot *before* submission.
- **DNS & socket API conformance (BUG-405/406)**: dotless hostnames resolve with no search domains; `getaddrinfo`/`getnameinfo` implement `AI_PASSIVE`, `AI_NUMERICHOST`, `NI_NUMERICHOST`, `NI_NOFQDN`, `host=None` semantics and reject unsupported flags.
- **I/O & signals (BUG-408/410/413)**: datagram `buffer_size` is released on every terminal send outcome; the idle path's fixed 10 ms `nanosleep` became a bounded blocking wait with a 100 ms watchdog (1 ms timer median ≈1.4 ms); `UnixSignals.link` restores the replaced callback when dispatch fails.
- **create_connection (BUG-411)**: futures and `protocol_factory` references are fully deinitialized on post-setup errors.

Structurally, four self-contained files were split into focused submodules (`resolv/`, `socket/ops/`, `create_connection/`, `scheduling/io/types.zig`), each verified by a declaration-level audit as a *verbatim move* (61/61, 43/43, 38/38 + one dead-alias prune, 42/42) with an identical 82-test roster on Zig 0.16.0 and 0.17.0; the one broken intermediate followed by `pub`/dedup/dead-import repairs is captured as **Lessons 114/115** (self-contained bisectable changesets; `zig build test` + lint do not compile the lib graph — run the default `zig build` too). The milestone closes with tracker totals of **412 bugs: 399 Fixed, 13 False Positive, 0 Open**, 0 linter violations, and the build-runner's cosmetic `failed command:` noise tamed behind `--error-style minimal` in `scripts/test_all.sh`.

---

## v0.10.0 — Zero Open Bugs & Dual-Toolchain Stability (BUG-337..BUG-396)

**v0.10.0** is the stability milestone release: a deep audit pass (BUG-337 through BUG-396) drove the bug tracker to **zero open bugs** (395 total, 382 Fixed, 13 False Positive), on top of the dual-toolchain (Zig 0.16.0 + 0.17.0) support landed earlier in the cycle. The release resolves 60 new findings across I/O and io_uring cancellation, DNS resolution and caching, Future/Task state machines, socket and transport lifecycles, GC traversal, Python API compliance, and dead-code removal, with regression coverage added in `tests/test_server_and_endpoint_safety.py` and `tests/test_api_compliance_and_cleanup.py`. All 82 Zig unit tests pass on both toolchains (0 linter violations), and the Python suite passes (478 passed, 1 skipped).

---

## v0.9.12 — BUG-336-Class Sweep: Linter Rules + Ten Teardown Fixes

**v0.9.12** extrapolates the BUG-336 stale-cancel pattern — cancelling an already-completed task hits a freed `BlockingTask` slot (raw pointer IDs, no generation) that synchronous Python may already have reused, killing the new occupant — across the codebase. The pattern is now encoded as three AST linter rules (**TALYN-016** `STALE_CANCEL_BULK`, **TALYN-017** `CLEAR_BEFORE_PYTHON`, **TALYN-018** `TIMER_IO_MIXING`), and every flagged site plus four deeper residuals from the same audit is fixed with the BUG-336 template (release-before-Python, cancel-only-if-live): streamserver accept, subprocess pidfd wait, datagram read arm, inotify wait, signalfd read, and the child watcher (which needed a `completed` flag so teardown neither cancels stale nor destroys the executing handler), followed by Handle/TimerHandle invalidation, one-CancelIO-per-generation in read/write close paths, `MultiConnectState` abort/empty-list/`timer_scheduled` residuals, and DNS cancel-flush-before-dispatch against the fd-number variant. Along the way the ReleaseFast suite caught a double-free the Debug build hid (framework `cleanup_read()` runs on error returns), confirming the project verifies on ReleaseFast only.

- **Validation**: full suite green via `scripts/test_all.sh --starburst --verbose` (4 passed, 0 failed: 373 passed, 1 skipped per interpreter × 4, all stdlib asyncio suites, 66/66 Zig tests, 0 linter violations).

---

## v0.9.11 — Factory-Scheduled Timer Misfire Fix (BUG-336)

**v0.9.11** resolves the silent wrong-time execution defect where `call_later`/`call_at` timers scheduled inside a `create_connection` protocol factory fired immediately instead of after their delay ([BUG-336](bugs/336.md)), bringing the bug tracker to **335 bugs total (322 Fixed, 0 Open, 13 False Positive)**. Any asyncio program scheduling delayed callbacks from a connection factory — notably `asyncssh`, whose login watchdog (`call_later(login_timeout)`) runs inside `SSHClientConnection.__init__` — aborted healthy operations instantly under Talyn while behaving normally on uvloop and stdlib asyncio.

### Stray CancelIO on Completed Connects (BUG-336)

The reported suspect (`z_loop_delayed_call` in `src/loop/python/scheduling.zig`) was innocent: the `TimerHandle.when` deadline was always computed correctly (+15s), and the fault lay on the firing side. The `create_connection` success path queued `CancelIO` for every id in `MultiConnectState.task_ids` — including the just-completed connect whose `BlockingTask` slot `fetch_completed_tasks` had already freed. Task ids are raw slot pointers with no generation counter, and the protocol factory runs synchronously inside transport creation, so a factory-scheduled timer reused that exact freed slot; `mcs.deinit()` then queued `CancelIO` for the stale id a second time. The kernel cancelled the new timer, and because `handle.cancelled` was never set, its Python callback ran in the same tick with `loop.time()` frozen. The isolation signature was decisive: the `sock=` path (no connect tasks) was clean, deferring `call_later` via `call_soon` was clean, and of two factory timers only the first (slot-reusing) misfired.

- **Fix**: each `SocketData` records its `task_id` and is removed from `task_ids` on completion (all paths); the happy-eyeballs timer moved out of `task_ids` into `MultiConnectState.happy_timer_id`, cleared when it fires or is cancelled; the success path cancels pending connects plus the still-armed timer explicitly; `deinit` cancels pending connects plus the still-armed timer. Cancel rounds now only target live tasks (Lesson 105: condition teardown cancellation on active state).
- **Validation**: bug reproducer passes; short-delay factory timers fire on time; `test_create_connection_factory_call_later_not_fired_early` and `test_create_connection_factory_call_at_not_fired_early` added; full suite green via `scripts/test_all.sh --starburst --verbose` (373 passed, 1 skipped per interpreter × 4, all stdlib asyncio suites, 66/66 Zig tests, 0 linter violations).

---

## v0.9.10 — link_timeout Dead-Stack Fix & SQE-Pointer Lifetime Audit (BUG-334, BUG-335)

**v0.9.10** resolves the dead-stack pointer defect in every io_uring `link_timeout` site ([BUG-334](bugs/334.md)) and eliminates one more latent instance of the same class found by a full `ring.*` SQE-prep audit ([BUG-335](bugs/335.md)), bringing the bug tracker to **334 bugs total (321 Fixed, 0 Open, 13 False Positive)**.

### Dead-Stack `link_timeout` Timeouts (BUG-334)

All five `ring.link_timeout()` call sites (`Read.wait_ready`/`Read.perform` in `read.zig`, `Write.wait_ready`/`Write.perform`/`Write.perform_with_iovecs` in `write.zig`) passed a `kernel_timespec` pointer into the callee's by-value `data` parameter. The prep helper stores that pointer raw in `sqe.addr`, and the kernel dereferences it at **submit** time — not at queue time — while Talyn defers submission (`IO.queue_unlocked` batches SQEs until a cancel or a near-full queue). By then the queuing frame was dead, so the timeout armed from whatever bytes happened to occupy the reclaimed stack: a garbage `tv_sec` of realistic magnitude made the timeout a silent no-op (the DNS operation and its `BlockingTask` slot, registered-buffer lease and transport references never complete — one leaked query per attempt), while garbage `<= 0` cancelled the operation instantly (spurious `-ETIME` against healthy resolvers).

- **Fix**: Copy the timespec into `BlockingTask.timer_storage` (heap-resident inside `task_data_pool`) before building the SQE, at all five sites — the same treatment `Timer.wait` already applied to `IORING_OP_TIMEOUT`. No new ownership paths: the existing `sqe_tail` rollback and `errdefer discard()` (BUG-02) keep the slot alive until the CQE arrives.
- **Blast radius**: DNS name resolution — `getaddrinfo`/`getnameinfo` queries timed with `dns_timeout`; observed as resolution hangs or resolution failures against perfectly healthy resolvers.

### SQE-Pointer Lifetime Audit & Static Guard (BUG-335, TALYN-015)

Auditing every `ring.*` SQE-prep call site for the Lesson 60/61 class surfaced one more latent hazard: `Read.perform`'s zero-copy `.iovecs` branch pointed `msg_storage.iov` at the caller's — possibly stack-allocated — iovec array. It was also semantically dead (`MSG.ZEROCOPY` is transmit-only; no caller ever passed `.iovecs`), so both non-`.buffer` selectors now return `error.NotImplemented` instead of staging unsound kernel pointers, with a structural tripwire test locking `msg_storage` out of the read path. Every remaining reachable SQE pointer was verified to resolve to `BlockingTask`-owned, transport-owned, or loop-resident storage.

The durable protection is the new **`TALYN-015/SQE_POINTER_LIFETIME`** AST-linter rule: it flags pointer-position arguments to SQE-prep calls that are addresses of — or captures rooted in — stack-frame storage, and validated positively against the historical BUG-334 pattern while staying silent for `BlockingTask`-owned (`&data_ptr.timer_storage`), loop-resident (`&set.loop...`), and pointer-parameter targets. Lesson 62 records the meta-lesson: when a bug class recurs three times (BUG-30 iovecs, BUG-334 timespecs, BUG-335 latent staging), encode the invariant mechanically instead of auditing by hand.

- **Validation**: `zig build test` — 107/107 pass, including the BUG-334 regression test executing for the first time against a real Linux io_uring ring (asserts the last SQE is `LINK_TIMEOUT`, its `sqe.addr` lies inside `task_data_pool` and equals `&task.timer_storage`, and the timespec readback survives) and the BUG-335 tripwire. `zig build lint` — 0 violations in 131ms. `zig build` clean; `zig fmt` clean.

---

## v0.9.9 — Kernel Timer Cancellation & io_uring Timeout Bloat Fix (BUG-333)

**v0.9.9** resolves the timer cancellation defect ([BUG-333](bugs/333.md)) that caused long-running proxy services like `wormhole` to experience progressive slowdown over time, bringing the bug tracker to **333 bugs total (320 Fixed, 0 Open, 13 False Positive)**.

### Kernel Timer Cancellation & io_uring Timeout Bloat (BUG-333)

In workloads making heavy use of `asyncio.wait_for` (e.g. idle connection timeouts, request header deadlines) or throttlers, every cancelled timer failed to be removed from the kernel's `ctx->timeout_list` due to an erroneous `IOSQE_ASYNC` flag on `IORING_OP_TIMEOUT` and `IORING_OP_LINK_TIMEOUT`. Setting `IOSQE_ASYNC` offloaded timer arming to an `io-wq` worker thread, racing with synchronous `timeout_remove` and causing it to return `-ENOENT`. As a consequence, uncancelled timers accumulated in the kernel's timeout list, turning subsequent cancellations into expensive linear scans ($O(N)$ per cancel, $O(N^2)$ cumulative) spending >94% CPU time in `io_uring_enter`. Additionally, completion CQEs for cancelled timers were never posted to user space during the connection lifetime, leaking 100% of cancelled `talyn.Handle` objects and their contextvars.

- **Flag Removal**: Removed `IOSQE_ASYNC` from `Timer.wait` (`src/loop/scheduling/io/timer.zig`) and from `link_timeout` operations in `read.zig` and `write.zig`.
- **O(1) Cancellation**: Restored synchronous timer arming and immediate kernel cancellation, eliminating kernel `timeout_list` bloat.
- **Zero Leaks**: All cancelled timer CQEs return `-ECANCELED` promptly to user space, decreffing the Python handle and recycling `BlockingTasksSet` slots.
- **Performance Verification**: Latency across 5,000 cancellations stays perfectly flat at ~5ms per batch (over 400x faster than the bloated state) with 0 leaked handles.

---

## v0.9.8 — Keyword-Argument Compatibility & DNS Teardown UAF (BUG-331, BUG-332)

**v0.9.8** resolves the two bugs filed after the v0.9.7 release ([BUG-331](bugs/331.md), [BUG-332](bugs/332.md)), bringing the bug tracker to **332 bugs total (319 Fixed, 0 Open, 13 False Positive)**. It restores CPython `asyncio` drop-in keyword-argument compatibility across the loop and transport API surface and eliminates a loop-teardown use-after-free in the DNS resolver.

### 1. Keyword-Argument Dispatch Compatibility (BUG-331)

The new `TALYN-014/FASTCALL_MISSING_KEYWORDS` offline linter rule scans every `PyMethodDef` table and found 17 methods registered `METH_FASTCALL` without `METH_KEYWORDS`, whose 3-argument `(self, args, nargs)` entry points rejected every keyword call with `TypeError: takes no keyword arguments`. CPython asyncio and uvloop declare these parameters positional-or-keyword, and `python-socks` (the engine behind `aiohttp-socks`) calls `loop.sock_connect(sock=..., address=...)`, so SOCKS connections failed on talyn (Wormhole `--tor`: `CONNECT 502`).

- **15 parity sites fixed**: `getnameinfo`, all seven `sock_*` coroutines, `add_child_handler`, `remove_child_handler`, `add_signal_handler`, `add_reader`, `add_writer`, `DatagramTransport.sendto`, and `set_write_buffer_limits` now register `METH_FASTCALL | METH_KEYWORDS` and accept `knames` through the 4-argument entry point.
- **CPython-exact merging**: the new `python_c.merge_vector_call_args` follows the `FASTCALL|KEYWORDS` vectorcall layout and raises `TypeError` for unknown keywords and positional/keyword duplicates; variadic callback arguments (`add_reader`/`add_writer`/`add_signal_handler`) stay positional-only.
- **Two internal APIs exempted**: `_add_hook` and `_add_path_watcher` carry explicit `// TALYN-014-EXEMPT` markers (no CPython counterpart).
- **Detector + regression tests**: TALYN-014 ships with five unit tests, plus keyword-call coverage in `test_socket_ops.py` and the new `test_kwargs_dispatch.py`.

### 2. DNS Teardown Use-After-Free (BUG-332)

Cancelling a `getnameinfo` future and awaiting it aborted the host process (SIGABRT, core dumped) during `loop.close()`: `dns.deinit()` released the query's `ControlData` (and its arena-owned `ServerQueryData`) while the query's io_uring ops were still queued, and the `io.deinit()` cancel completions then re-entered `ControlData.release()` on freed memory, re-dispatching the already-consumed user callback whose `GetNameInfoData` had been freed.

- **Single-shot release**: `ControlData.released` makes `release()` idempotent, so user callbacks can only be dispatched once.
- **Deferred destruction**: teardown parks released control data on an intrusive `DNS.deferred_release_head` list; `Loop.release()` destroys it only after the post-`io.deinit()` callback drain.
- **No redundant cancels**: `ServerQueryData.cancel()` skips the `CancelByFd` queue once the ring is gone, eliminating the `queue cancel failed: LoopDeinitialized` warning.
- **Regression test**: `tests/test_dns_cancel_teardown.py` runs the cancel + close sequence in a subprocess and asserts a clean exit.

---

## v0.9.7 — Transport Memory Safety, Multi-Subsystem Production Hardening & Zero Open Bugs (BUG-305..330)

**v0.9.7** resolves 26 tracked bugs ([BUG-305](bugs/305.md) through [BUG-330](bugs/330.md)) across the transport, DNS, signal, child watcher, server, and task subsystems, bringing the bug tracker to **330 bugs total (317 Fixed, 0 Open, 13 False Positive)**. This release permanently eliminates use-after-free and memory corruption defects under heavy `io_uring` submission queue (SQ) pressure, adopts caller sockets cleanly in `create_connection`, fixes raw Linux syscall return decoding, and upgrades the entire documentation suite to the Open Knowledge Format (OKF v0.2).

### 1. Transport Memory Safety: Inlined List Headers & UAF Elimination (BUG-329, BUG-330)

Under high `io_uring` write submission pressure and concurrent transport lifecycle churn, stream transports exhibited intermittent segmentation faults:
- **glibc tcache UAF overwrite** ([BUG-330](bugs/330.md)): What initially presented as an iovec-shaped overwrite under SQ pressure was conclusively root-caused to glibc 2.32+ `tcache_entry` reuse. `WriteTransport.pending_buffers` and `pending_py_buffers` were separately heap-allocated 24-byte `ArrayList` structures freed during GC collection (exacerbated by `stream_traverse` visiting borrowed references `parent_transport` and `exception_handler`). Glibc's per-thread `tcache_key` cookie at offset 8 became `items.len` (`0x6f785a0ba2a8dbfe`), while the safe-linking pointer at offset 0 became `items.ptr`, triggering OOM or crashes on subsequent writes. Both `ArrayList` structures are now inlined directly into `WriteTransport`, eliminating heap allocations completely, and borrowed references have been stripped from `stream_traverse`.
- **Buffer double-release on teardown** ([BUG-329](bugs/329.md)): `WriteTransport.deinit` previously released every entry in `pending_py_buffers`, including the consumed prefix `[0..pending_buffer_index)` already released upon completion. Each chunk's `Py_buffer` was released twice, causing refcount underflow and premature freeing of exported bytes objects. In addition, cancelled writes now unconditionally clear `write_in_flight` at the top of completion handling to avoid wedging the write drain.

### 2. Socket Adoption & Peer EOF Delivery (BUG-328)

In rapid connect/close workloads with `create_connection(sock=...)`, client transports previously left connections established after `transport.close()` because `owns_fd=false` skipped closing the socket descriptor. As a result, peer readers never observed EOF and accept queues overflowed, hanging subsequent connections. Talyn now mirrors CPython's selector transport behavior: the caller's descriptor is adopted via `dup()` and the caller's Python socket object is closed at adoption, ensuring immediate EOF delivery upon transport closure while preventing file descriptor reuse hazards (`EBADF`).

### 3. Syscall Decoding, Watchers & Subsystems (BUG-305..307, BUG-313..315, BUG-326)

- **Raw Syscall Return Decoding** ([BUG-326](bugs/326.md)): Five call sites using `std.posix.errno` were corrected to use `utils.getSyscallErrno`. `std.posix.errno` assumes libc-style return `-1` with thread-local `errno`, misreading negative kernel returns (`-errno`) as valid file descriptors or byte lengths (such as `pidfd_open` returning `-3` on already-reaped child processes).
- **Child & FD Watcher Lifecycle** ([BUG-307](bugs/307.md), [BUG-313](bugs/313.md), [BUG-314](bugs/314.md), [BUG-315](bugs/315.md), [BUG-322](bugs/322.md)): Added deferred teardown for replaced child handlers to prevent UAF races with pending CQEs; maintained child watcher map consistency on duplicate registration; ensured handler teardown on non-transient `waitid` errors; cleaned up file watchers when `Soon.dispatch` fails; and replaced an `unreachable` in `z_loop_add_watcher` with best-effort rollback (Mandate 1 compliance).
- **Teardown & Signal Safety** ([BUG-305](bugs/305.md), [BUG-306](bugs/306.md)): Free-threaded module cleanup unconditionally reclaims cached Python imports via atomic swaps (`release_python_imports`); signal registration in `link()` blocks signals prior to dummy handler installation, and `unlink()` disarms the signalfd mask before unblocking, closing signal loss race windows.
- **DNS Resolver Redundancy & Idempotency** ([BUG-316](bugs/316.md), [BUG-317](bugs/317.md)): Preserved multi-nameserver query failover when an individual server fails; separated DNS record setup from callback dispatching so mid-dispatch failures maintain `resolved = true` and prevent duplicate callback execution.

### 4. Open Knowledge Format (OKF v0.2) Upgrade

Upgraded the entire documentation architecture to Google OKF v0.2, including standardized trust signals, semantic routing frontmatter, verified cross-concept relative links, and `.markdownlint.json` configuration.

### Validation

- `./scripts/test_all.sh --starburst --verbose`: Green on **python3.13, python3.14, python3.13t, python3.14t** (363 pytest cases + stdlib asyncio suites + 64 Zig unit tests).
- AST linter: `zig build lint` passes with **0 violations** across all Zig and Python source files.

---

## v0.9.6 — Linter Self-Defense: TALYN-012/013 Rules & Residual Forced-Unwrap Hardening

**v0.9.6** closes the feedback loop that v0.9.4 and v0.9.5 exposed: both crash releases were caused by code that is 100% syntactically valid to the Zig compiler yet fatal at runtime under concurrent teardown — exactly the class the native AST linter was built to eradicate. This release teaches the linter those two crash patterns permanently, repairs a Zig 0.16 AST incompatibility inside the linter itself, and fixes the residual forced unwraps the new rules immediately flushed out.

### 1. New Lint Rules Mirroring BUG-290 & BUG-293

The post-mortem question after v0.9.5 was simple: *why couldn't our own linter have caught these?* Answer: the rules for those shapes didn't exist yet. Now they do:

- **`TALYN-012/no_forced_optional_pyobject_unwrap`** ([BUG-293](bugs/293.md)): flags every forced `.?` unwrap applied directly to a nullable protocol/callback field (`protocol_factory`, `protocol_eof_received`, `protocol_connection_lost`, ...) inside IO execution paths (`src/transports/`, `src/loop/`, `src/task/`, `src/future/`). A transport torn down before its CQE arrives turns such an unwrap into `PyObject_Call*(NULL)` — the exact SIGSEGV mechanism of BUG-293.
- **`TALYN-013/no_ptr_from_int_task_id`** ([BUG-290](bugs/290.md)): flags `@ptrFromInt(task_id)` casts that convert opaque task-slot integers back into pointers — an integer-to-pointer use-after-free whenever the slot has already returned to the free pool, as in BUG-290.

Both rules are wired into the `zig build lint` scan loops with regression tests; `tools/linter/test_rules.zig` now covers **13 rules**, all passing.

### 2. Eating Our Own Dog Food — Three Residual Findings

Running the new TALYN-012 rule against the codebase immediately flagged three residual unwraps of the same BUG-293 shape (2 likely-safe-by-construction, 1 provably safe), all fixed rather than suppressed:

- **`create_connection.socket_connected_callback`**: the connect success path now captures `future` and `protocol_factory` with `orelse` guards instead of `.?`; if the multi-connect state was torn down before completion, the future fails cleanly instead of dereferencing null fields.
- **`create_server`**: `creation_data.protocol_factory` is guarded with `orelse return error.PythonError` when building the `StreamServer`.
- **`stream constructors.set_protocol`**: the `connection_lost` attribute is bound to a local const so the `errdefer` no longer re-reads the nullable field — closing the check-to-use TOCTOU window that free-threading GC can exploit.

### 3. The Linter Fixes Itself — Zig 0.16 AST Layout Drift

While validating, we discovered the existing `TALYN-006/syscall_safety` rule panicked with `access of union field`: Zig 0.16 changed the node layouts behind `.assign` and `.assign_destructure`, and the rule read stale `node_and_node` data from destructure nodes. It now reads `.assign` via `nodeData().node_and_node` and `.assign_destructure` via the structured `ast.assignDestructure()` accessor, restoring `zig build lint` and one previously-failing rule test.

### Validation

- `./scripts/test_all.sh --starburst --verbose`: green on **python3.13, python3.14, python3.13t, python3.14t** (338 pytest cases each + full stdlib asyncio subset, including `test_free_threading`).
- `zig build test`: **101/101** unit tests across four suites, including **13/13** linter-rule tests.
- Self-scan: **0 violations** across 104 Zig files (~78,000 AST nodes) and 6 Python files.

---

## v0.9.5 — Stream Transport NULL-Safety & Protocol Teardown Hardening (BUG-293)

**v0.9.5** is a targeted crash-fix release that eliminates the remaining class of segmentation faults triggered when an `io_uring` read completion CQE fires *after* a stream transport has already been torn down during fast-path connection rejection (e.g., 403 ad-block responses in `wormhole`).

### 1. Root Cause: In-Flight CQE Races Protocol Teardown

When the proxy immediately writes a 403 response and closes a connection, `stream_clear` / `close_transports` runs before the kernel delivers the corresponding read EOF CQE. At that point every `protocol_*` field on `StreamTransportObject` is already `null`. The previous code used forced `.?` unwraps throughout `read_operation_completed`, so CPython's `PyObject_CallNoArgs(NULL)` dereferenced a null pointer and raised `SIGSEGV` at `libpython3.14.so+0x216d4d`.

### 2. Fixes Applied

- **`src/transports/stream/read.zig` — `read_operation_completed`**: The early-return guard now also fires when `transport.closed`, `transport.is_closing`, or `transport.protocol == null`. All three `protocol_eof_received`, `protocol_data_received`, and `protocol_buffer_updated` call sites use safe `|func|` capture; when `protocol_eof_received` is null, `eof_received` is treated as returning `False` and both transports are closed cleanly.
- **`src/transports/stream/constructors.zig` — `set_protocol`**: `eof_received`, `pause_writing`, and `resume_writing` are now genuinely optional — `PyErr_Clear()` is called when `PyObject_GetAttrString` returns null, and `null` is stored. Protocols that omit these methods (including `BaseProtocol` subclasses) no longer fail `set_protocol`.
- **`src/transports/streamserver/main.zig` — `accept_callback`**: `server.protocol_factory` is guarded with `orelse return` to survive a race between server close and an in-flight accept CQE delivering after `StreamServerObject.close()` clears the factory.
- **`src/task/callbacks.zig` — `talyn_task_throw_trampoline`**: When `exception_value` is `null`, `coro.throw` is called via `PyObject_CallNoArgs` instead of passing `NULL` to `PyObject_CallOneArg`. Also, a null `StopIteration.value` now safely falls back to `Py_None` instead of returning `error.PythonError`.

### 3. Validation

- Built clean with `zig build` and `zig build test`; all Zig unit tests passed.
- Load-tested against the `wormhole` proxy: 300 rapid ad-blocked CONNECT requests from 5 concurrent threads (domains: taboola, doubleclick, taboola c2, clarity, google-analytics, googletagmanager) — zero crashes, proxy healthy after 7-second timer wait.

---

## v0.9.4 — Asynchronous Cancellation Safety (BUG-290 Split Fix) & Proxy Stability

**v0.9.4** is a targeted stability release that resolves an asynchronous use-after-free and type confusion bug in `io_uring` cancellation dispatch ([BUG-290](bugs/290.md)), identified under high-throughput HTTP/HTTPS proxy traffic in the `wormhole` forward proxy.

### 1. Asynchronous Cancellation Pointer Dereference Elimination

During continuous proxy workloads with active logging throttlers and connection timeouts (`LogThrottler`), timers were rapidly scheduled and cancelled. When a timer completed, `fetch_completed_tasks` immediately returned the `BlockingTask` slot to the free pool. When Python subsequently cancelled the associated `TimerHandle`, `Cancel.perform` previously cast the integer task ID back to a `*BlockingTask` and read `task.operation` to decide between `ring.timeout_remove` and `ring.cancel`. This dereferenced uninitialized/reused slot memory, causing segmentation faults or spurious cancellations of active socket reads/writes.

To eliminate this vulnerability:
- `BlockingOperation` and `BlockingOperationData` now separate cancellation into distinct `.CancelTimer` and `.CancelIO` variants.
- `TimerHandle.cancel()` explicitly queues `.CancelTimer` (which invokes `ring.timeout_remove(0, task_id, 0)`).
- Transports, signals, and watchers explicitly queue `.CancelIO` (which invokes `ring.cancel(0, task_id, 0)`).
- `Cancel.perform` no longer casts or dereferences `task_id` under any condition, passing it strictly as an opaque identifier to the kernel.

### 2. Validation & Stability

- Added regression stress test `test_rapid_call_later_cancel_and_interleaved_io` in `tests/loop/test_loop_scheduling.py`.
- Verified 100% pass rate across the full 337-test suite and tested against `wormhole` proxy workloads with zero crashes.

---

## v0.9.3 — Full-Codebase Audit (BUG-269..302), Task Constructor Contract Rewrite & Zero Open Bugs

**v0.9.3** is the "drive it to zero" release: a fresh full-codebase audit produced 34 new findings (BUG-269 through BUG-302), every one of them fixed and regression-tested one commit at a time, plus two more bugs (**BUG-303**, **BUG-304**) discovered *by* those fixes while running CPython's `test_base_events` directly. The tracker now stands at **303 bugs (290 Fixed, 0 Open, 13 False Positive)**, with the full suite green on all four runtime targets (3.13, 3.14, 3.13t, 3.14t) and benchmarks confirming no performance regressions.

### 1. Eliminating Deterministic Heap Corruption

The audit's critical findings were all ownership-lifecycle defects, and they fell to a consistent toolkit:

- **Dual-errdefer double-free in DNS `prepare_data`** ([BUG-269](bugs/269.md)): an early `errdefer allocator.destroy(control_data)` stayed armed alongside a later `errdefer control_data.release()` whose final statement destroys the struct — any error path freed `ControlData` twice, deterministically reachable via hostnames whose search candidates exceed the 255-byte DNS wire limit. Fixed with single-owner cleanup.
- **Ownership-transfer vs. armed errdefers**: datagram `sendto` ([BUG-270](bugs/270.md)) and `perform_with_iovecs` ([BUG-272](bugs/272.md)) both transferred buffer ownership into pending io_uring operations while local `errdefer free(...)` calls stayed armed — a failing `pause_writing` callback or SQ-full submission then freed buffers the kernel was still reading, and `BlockingTask.discard()` freed them again. Both now use an explicit ownership-transfer flag so errdefers stand down exactly when ownership moves.
- **Fatal-signal exception freed under the interpreter** ([BUG-271](bugs/271.md)): `failed_execution`'s SystemExit/KeyboardInterrupt branch decref'd the raised exception twice (manual + errdefer), freeing it while installed as the thread state's current exception — Ctrl+C in any task hit this. Replaced scattered manual releases with one unconditional scope-exit defer, which also closed the arm-level leaks ([BUG-292](bugs/292.md)).
- **Task executor contract violations** ([BUG-273](bugs/273.md), [BUG-293](bugs/293.md)): the send/throw wrappers released their dispatch-owned task reference on error exits even though the executor's cleanup already does — and the trampolines' unconditional exception-restore could clear the error indicator entirely, steering execution into exactly those paths.
- **WriteTransport resurrecting cancelled writes** ([BUG-275](bugs/275.md)): per-op `.CANCELED` completions fall through to resubmission because the CallbackData `cancelled()` bit is only set by shutdown; after `force_close` that meant writing via a stale fd or a recycled fixed-file slot. Also fixed the flush-ordering duplicate-write window ([BUG-281](bugs/281.md)).

### 2. The `test_base_events` Breakthrough — BUG-303 & BUG-304

Running CPython's excluded `test_base_events` module directly surfaced a hard segfault: `create_task` on a **closed loop** pushed its start callback into a deinitialized ready ring ([BUG-303](bugs/303.md)). Adding the missing `loop_data.initialized` guard then exposed something bigger — **BUG-304**, an implicit "consume-on-success" ownership contract in `fast_new_task`: `task_init_configuration` stores coro/context/name as borrowed pointers while instance dealloc decrefs every PyObject field, so *any* failure after the store made callers' errdefers and the dealloc double-free all three. The fix establishes explicit borrow semantics (internal increfs + caller-side success releases) across `fast_new_task`, `z_loop_create_task`, and the asyncgen hook path — eliminating an entire class of latent constructor double-frees.

### 3. Lifecycle, Registry & Protocol Correctness

- **Loop teardown ordering**: cancelled watcher completions dispatched after B-tree deinit no longer traverse freed trees ([BUG-274](bugs/274.md)); the ready ring now grows instead of dropping whole completion batches with skewed accounting ([BUG-282](bugs/282.md)).
- **Watcher safety under re-entry**: inotify dispatch snapshots and re-validates watchers around arbitrary Python callbacks that may add/remove watches mid-batch ([BUG-278](bugs/278.md)); static ring-buffer publish order now matches the dynamic variant so concurrent GC cannot skip live callbacks ([BUG-289](bugs/289.md)); `Cancel.perform` reads poisoned (not undefined) operation fields for stale ids ([BUG-290](bugs/290.md)).
- **Child watcher lifecycle**: duplicate-pid registration fully tears down the replaced handler ([BUG-277](bugs/277.md)) and removal defers destruction to the handler's own queued invocation instead of freeing it out from under it ([BUG-280](bugs/280.md)).
- **Registry hygiene**: tasks completing by exception or cancellation are now discarded from `_asyncio_tasks` like result-completed ones — ending a strong-ref accumulation on long-running servers ([BUG-279](bugs/279.md)) — which incidentally un-confounded exact refcount assertions elsewhere.
- **Protocol strictness**: IPv6 literals with more than eight groups (or a swallowed trailing colon) are rejected instead of silently parsing as a different address ([BUG-288](bugs/288.md)), matching `inet_pton`.
- **Constructor resource leaks** closed across datagram ([BUG-283](bugs/283.md)), stream ([BUG-284](bugs/284.md)), and subprocess ([BUG-285](bugs/285.md))) transports, plus an idempotent `PseudoSocket.close()` ([BUG-291](bugs/291.md)).

### 4. Abstract UNIX Sockets, End to End

[BUG-287](bugs/287.md) turned out to be three defects in one subsystem: AF_UNIX conversions spanned `sun_path` as a NUL-terminated C string (out-of-bounds on fully-filled paths, empty string for abstract sockets); `Address.toPyAddr` lacked bounds entirely; and — fatally for abstract namespaces — `getOsSockLen()` returned `sizeof(sockaddr_un)`, so connect appended trailing NULs where the kernel compares exactly `addrlen` bytes. With CPython-compatible length computation wired through the unix connect SQE, abstract-namespace sockets (`"\0name"`) now work end-to-end, verified by a new round-trip test.

### 5. Validation

Every fix landed with its own regression test (Zig unit tests or Python crash-guard subprocesses, per failure mode) behind the full gate: `./scripts/test_all.sh --starburst --verbose` passes on **python3.13, python3.14, python3.13t, and python3.14t** (337 pytest cases each + stdlib asyncio subset + 61 Zig unit tests). Post-fix benchmarks show no regressions — Talyn still leads uvloop on TCP Echo (up to 2.74x), Unix Echo (3.08x), UDP Ping-Pong (3.72x), and Socket Ops (3.33x) versus stock asyncio, with Chat scaling to 1.44x at high load.

## v0.9.2 — BUG-261..268 Fixes & CPython 3.14.7 free-threading Compatibility

**v0.9.2** fixes all six renumbered real bugs from the BUG-261..272 validation pass and restores full compatibility with the CPython 3.14.7 stdlib test suite. The highlight is deep work on **threading semantics**: a fresh io_uring ring can now be handed to a different thread, so `loop.run_forever()` in a background thread — a documented asyncio pattern newly exercised by the gh-152020 stdlib test — works instead of failing with `EEXIST → error.InvalidThread` and hanging `run_coroutine_threadsafe().result()` callers (BUG-267). Talyn tasks are also now visible to `asyncio.all_tasks()`/`current_task()` by registering in both the C and pure-Python task registries and keeping both current-task registries in sync across Python 3.13's shared-dict and 3.14's separate-registry designs (BUG-268).

This release also closes the fd leak in the DNS `queue` error path (BUG-261), the negative `dns_timeout` sentinel ambiguity (BUG-263), the `getsockopt` stale-exception leak (BUG-264), and the `queries[0]` out-of-bounds panic on over-long hostnames (BUG-266), plus two maintainability cleanups (BUG-262, BUG-265). The tracker stands at **267 bugs (250 Fixed, 4 Open, 13 False Positive)** with the full suite passing on all four Python runtime targets (3.13, 3.14, 3.13t, 3.14t), including `test.test_asyncio.test_free_threading`.

## v0.9.0 — Native Offline AST Linter, Audit Passes 15–19 (BUG-200..259) & Complete Production Hardening

With the release of **v0.9.0**, Talyn introduces an advanced, zero-dependency **Native Offline AST Linter & Bug Hunter** directly integrated into the build pipeline, along with resolving 60 bugs across audit passes 15 through 19 (BUG-200 through BUG-259). This milestone brings the total tracked bug count to **258 bugs (245 Fixed, 13 False Positive, 0 Open)** with 100% test suite passing across all four Python runtime targets (3.13, 3.14, 3.13t, 3.14t).

### 1. Native Offline AST Linter & Bug Hunter (`zig build lint`)

After analyzing hundreds of bugs fixed throughout the project's evolution, we recognized that domain-specific bugs—such as uninitialized `?PyObject` fields after `tp_alloc`, missing `errdefer py_decref` handlers on error paths, panics in the I/O event loop, discarded syscall return values, and unhandled switch variants—are **100% syntactically valid code** to standard Zig and C compilers.

To permanently eradicate these classes of bugs without relying on runtime crashes or expensive AI review loops, we created a custom, native static analysis tool:
- **Direct AST Hooking**: Operates directly on the native Zig AST via **`std.zig.Ast`** and Python's standard **`ast`** module (`tools/linter/`).
- **Blazing Performance**: Scans over 100 Zig files (76,000+ AST nodes) and Python files in **under 15 milliseconds** with zero external dependencies.
- **Enforced Invariant Rules**:
  - **Zig AST Rules (`TALYN-001`–`TALYN-011`)**: Prohibits `@cImport` ([BUG-123](bugs/123.md)), bans `@panic` in I/O loop paths ([BUG-105](bugs/105.md), [BUG-188](bugs/188.md)), forbids empty `catch {}` blocks ([BUG-122](bugs/122.md)), enforces unmanaged container conventions ([BUG-126](bugs/126.md)), catches bare `else => {}` in switch statements ([BUG-096](bugs/096.md)), guards against discarded syscall return values ([BUG-190](bugs/190.md)), verifies `tp_clear` on all GC types ([BUG-155](bugs/155.md)), requires explicit `errdefer py_decref` after `fast_new_future` ([BUG-187](bugs/187.md), [BUG-203](bugs/203.md)), mandates explicit field initialization on struct allocation ([BUG-204](bugs/204.md), [BUG-253](bugs/253.md)), and validates complete keyword argument parsing ([BUG-189](bugs/189.md), [BUG-205](bugs/205.md)).
  - **Python AST Rules (`TALYN-PY01`–`TALYN-PY02`)**: Enforces explicit named `def` functions over `lambda` expressions for clean stack traces and prevents silent bare `except: pass` blocks.
- **Continuous Integration Guard**: Hooked automatically into `./scripts/test_all.sh` and `zig build lint` as a mandatory pre-commit check.

For the full catalog of rules and architecture, see [docs/development/ast-linter.md](ast-linter.md).

### 2. Audit Passes 15–19 & Hardening Fixes (BUG-200..259)

A comprehensive series of five deep audit passes scrutinized the codebase for subtle memory management, lifecycle, and network safety edge cases:

1. **PyObject Lifecycle & Reference Counting Hardening**:
   - Guaranteed owned references when throwing into generator tasks via `_execute_task_throw` ([BUG-254](bugs/254.md)) and decref'd owned exception references on generic failure paths in `failed_execution` ([BUG-255](bugs/255.md)).
   - Fixed missing `errdefer py_decref` on future creation failure branches ([BUG-203](bugs/203.md), [BUG-209](bugs/209.md)) and ensured all `?PyObject` fields are explicitly initialized after `tp_alloc` ([BUG-204](bugs/204.md), [BUG-253](bugs/253.md)).
2. **Garbage Collection Correctness & Cycle Elimination**:
   - Resolved the loop hook GC traversal gap by attaching `python_payload` to `HookHandle` and registering hooks via `CallbackData.init_python`, ensuring hook callbacks participate in GC traversal and cycle collection ([BUG-259](bugs/259.md)).
   - Implemented proper `tp_clear` and GC un-tracking sequences across handle types ([BUG-208](bugs/208.md)).
3. **Transport & Buffer Pool Safety**:
   - Deferred datagram receive buffer cleanup to object deallocation (`datagram_dealloc`/`datagram_clear`), preventing use-after-free and buffer pool corruption while `io_uring` read completions are in-flight ([BUG-256](bugs/256.md)).
   - Fixed unparsed keyword arguments in stream server constructors ([BUG-205](bugs/205.md)) and write transport buffer lifecycle transitions.
4. **Syscall & Network Protocol Correctness**:
   - Added in-loop octet range checks in `parseIp4` to prevent `u16` accumulator overflow and enforce rejection of octets > 255 across all build modes ([BUG-257](bugs/257.md)).
   - Capped DNS cache TTL to `MAX_DNS_TTL` (7 days) for near-max and overflowing TTL records ([BUG-258](bugs/258.md)).

---

## v0.8.9 — Codebase Hardening, Audit Passes 9–14 & Comprehensive Stability Fixes

With the release of **v0.8.9**, a comprehensive series of deep codebase audits across passes 9 through 14 surfaced and resolved 68 bugs (BUG-132 through BUG-199). This milestone brought the total tracked bug count to **198 bugs (195 Fixed, 3 False Positive, 0 Open)** with 100% test suite passing.

Key hardening and stability accomplishments include:

1. **Complete PyObject & Memory Leak Elimination**:
   - Fixed PyObject reference leaks during batch protocol reads ([BUG-162](bugs/162.md)), task waking and cancellations ([BUG-144](bugs/144.md), [BUG-174](bugs/174.md), [BUG-198](bugs/198.md)), write/read transport error paths ([BUG-143](bugs/143.md), [BUG-169](bugs/169.md)), and loop keyword argument parsing ([BUG-189](bugs/189.md)).
   - Fixed memory leaks in synchronous DNS lookups ([BUG-166](bugs/166.md)) and LRU cache insertion errors ([BUG-148](bugs/148.md)).

2. **Subprocess, File Descriptor & IO Safety**:
   - Guaranteed `pidfd` descriptor closure and transport decref on protocol callback failures ([BUG-196](bugs/196.md)).
   - Prevented socket double-close hazards on `connection_made` exceptions across stream and datagram transports ([BUG-186](bugs/186.md)).
   - Connected missing `.cleanup` function pointers on IO queues to guarantee resource drainage during loop shutdown ([BUG-175](bugs/175.md)).

3. **Task & Future Concurrency Hardening**:
   - Implemented task throw trampolines guaranteeing `leave_task_func` is always executed whenever `enter_task_func` succeeds, preserving `asyncio.current_task(loop)` invariants even on throw errors ([BUG-197](bugs/197.md)).
   - Prevented `remove_done_callback` from recounting already-cancelled or executed callbacks ([BUG-195](bugs/195.md)).
   - Normalized nanoseconds in `call_later` to eliminate kernel `-EINVAL` timer submission errors ([BUG-185](bugs/185.md)).

4. **Linux Syscall & Defensive Hardening**:
   - Verified `std.posix.errno` on `getsockname` syscall returns across datagram transports and pseudo-sockets to prevent reading uninitialized stack memory ([BUG-190](bugs/190.md), [BUG-199](bugs/199.md)).
   - Implemented `tp_clear` for `HookHandleType` and `PathWatcherHandleType` ([BUG-193](bugs/193.md)) and fixed nested GC traversals in Unix signals and DNS resolver ([BUG-173](bugs/173.md), [BUG-192](bugs/192.md)).

---

## v0.8.7 — Zig 0.16.0 Compliance Audit Fixes & Cross-Compile Fix

With the release of **v0.8.7**, a full Zig 0.16.0 compliance audit surfaced 9 bugs (BUG-122 through BUG-130) that were all fixed in this patch release. The audit focused on Rule 6 (no silent `catch {}`), Rule 7 (no `@cImport`), Rule 9 (proper format specifiers), and Rule 4 (unmanaged containers). Additionally, the entire documentation was restructured under the Open Knowledge Format (OKF v0.1) as `docs/development/`, with all 129 bugs split into individual well-formed files.

This release also fixed a cross-compilation breakage introduced during the BUG-128 fix: the hardcoded default `orelse "/usr/lib64/libpython3.14.so"` for the `-Dpython-lib` option caused `ld.lld` to reject the x86_64-only library when cross-compiling for aarch64/riscv64 ("incompatible with aarch64linux"). The fix removed the default so `python_lib` is `null` on cross-compiles, where Linux CPython extensions resolve the C API at runtime without linking libpython.

1. **BUG-122 — 34 silent `catch {}` replaced with logging** (Critical): The two most dangerous were in `release_ring_buffer` and `release_dynamic_ring_buffer` where callback errors were swallowed. The remaining 32 were in teardown paths where at minimum `std.log.warn` makes them visible at runtime.
2. **BUG-123 — `@cImport` removed from unix_signals.zig** (High): `signal()` and `siginterrupt()` are now declared as inline `extern "c"` with `SIG_DFL`/`SigHandler` constants — no separate c_imports/ module needed.
3. **BUG-124 — 5 wrong format specifiers fixed** (High): `{}` → `{t}` for errors/enums, `{}` → `{s}` for `@tagName()` strings across 4 files.
4. **BUG-125 — `std.Thread.yield()` error handled** (High): spinlock now logs yield failures instead of silently swallowing them.
5. **BUG-126 — `AutoHashMap` → `AutoHashMapUnmanaged`** (High): `child_watcher.zig` now uses the 0.16 unmanaged container style (`.empty` + explicit gpa).
6. **BUG-127 — `appendAssumeCapacity` → `try append`** (Medium): `fixed_file_free` init loop now matches unmanaged container conventions.
7. **BUG-128 — test linking fixed** (Medium): `build.zig` now defaults `-Dpython-lib` so `zig build test` links libpython without explicit options. The architecture-specific `orelse` default was later removed to fix a cross-compile breakage.
8. **BUG-129 — `py_xdecref` heuristic removed** (Medium): singleton objects (`None`/`True`/`False`) no longer leak refcounts through the optional decref path.
9. **BUG-130 — `@constCast` removed from GC traverse paths** (Low): 4 traverse methods now use plain `@ptrCast` to avoid false const-correctness under `ReleaseFast`.
10. **OKF documentation restructure**: 129 individual bug files under `docs/development/bugs/`, lessons and priorities organized as OKF bundles with `index.md` + symlinks.

---

## v0.8.5 — Native Multi-Arch Builds, Foreign-Arch VM Testing & A Portability Fix

With the release of **v0.8.5**, we removed the last dependency on Apple Silicon for publishing and expanded verified platform coverage to three CPU architectures, all from the x86_64 development PC:

1. **Native Multi-Architecture Wheel Building (Zig Cross-Compiler)**:
   Previously, building `aarch64` (and emulated `x86_64`) wheels required Podman on a Mac. Because Talyn's native extension is built by Zig — a native cross-compiler — v0.8.5 builds **x86_64, aarch64 and riscv64** wheels directly on the Intel PC at full host speed, with no QEMU involved (`scripts/linux/build_all_wheels.sh`, 12 wheels: 4 Python variants × 3 architectures). This required:
   - `setup.py` cross-build detection: when the Zig target differs from the running host, the host's `libpython` (wrong ELF architecture) is not linked — Linux CPython extension modules resolve the C API at import time — and the extension SOABI suffix is rewritten to the *guest* architecture so the wheel imports on the target machine.
   - `build.zig`: define `__riscv_float_abi_double` for riscv64, working around a Zig 0.16 translate-c omission that otherwise breaks glibc's riscv `bits/setjmp.h` (`unsupported FLEN`). riscv64 wheels are pinned to the `rv64gc` baseline (`generic_rv64+m+a+f+d+c` = RV64IMAFDC), the de facto minimum for RISC-V Linux userspace.
2. **Foreign-Architecture VM Testing (Full-System QEMU)**:
   QEMU **user-mode** emulation (e.g. `podman run --platform linux/arm64`) cannot run Talyn: `io_uring_setup` returns `ENOSYS` under user-mode emulation and Talyn requires `io_uring` with no fallback. So v0.8.5 boots real **full-system Fedora 44 VMs** per architecture, whose guest kernel passes `io_uring` through to the host. `scripts/linux/run_tests.sh` runs the full pytest suite against each wheel; `scripts/linux/run_test_all.sh` cross-compiles the extension natively and runs the entire `test_all.sh` suite with `--no-build` (about **2.4x faster** than compiling in the VM). The full `--starburst` suite passes on all three architectures.
3. **Portability Bug Fix (BUG-121)**:
   Foreign-arch VM validation surfaced a latent bug: a `/etc/resolv.conf` containing a lone `search .` (the systemd-resolved stub output when no search domains are configured) crashed loop init with `error.InvalidConfiguration`. The DNS parser now treats `.` as the root domain (no search suffix) instead of rejecting it.
4. **Test Infrastructure Hardening**:
   `test_all.sh` per-test timeouts are now overridable (`TALYN_TEST_TIMEOUT`, `TALYN_STDLIB_TIMEOUT`) for slow emulated environments, and a failing Zig build no longer silently aborts the whole suite under `set -e`.

---

## v0.8.0 — Security Hardening & 100% Pure Zig (C Elimination)

With the release of **v0.8.0**, we transitioned the runtime into a production-grade, hardened environment, while achieving a major codebase milestone: **eliminating all C source code** to make Talyn a 100% pure Zig project.

1. **Security Hardening Mitigations (HARD Plan)**:
   Operating directly on `io_uring` kernel queues requires strict defense-in-depth parameters. We implemented several critical security mitigations:
   - **Kernel Version Guard (HARD-01)**: Enforced runtime checks on startup requiring Linux Kernel `>= 5.11`, blocking execution on older, vulnerable kernels.
   - **Buffer Pool Overflow Protection (HARD-04)**: Integrated buffer boundary sentinel validation to detect and prevent kernel-to-user memory corruption.
   - **Fixed File Descriptor Boundary Checks (HARD-05)**: Added strict validation boundaries to ensure user-space requests never exceed allocated descriptor limits.
   - **Automated CVE Monitoring (HARD-06)**: Integrated automated tracking for kernel-level `io_uring` CVE reports.
2. **100% Pure Zig Architecture (C Code Elimination)**:
   Historically, the codebase linked external C helper objects (`pyatomic_stubs.c` and `trampoline.c`) to satisfy atomic definitions and coordinate the scheduler context. In v0.8.0, we rewrote these helpers in pure Zig:
   - Atomic stubs were replaced by native Zig `@atomicLoad` wrappers utilizing the `.monotonic` C-ABI standard calling convention.
   - The fused trampoline sequence was implemented natively in [`callbacks.zig`](../../src/task/callbacks.zig), employing block-level `defer` for context exit safety and safe optional capture syntax (`if (optional) |x|`) to completely eliminate the risk of panics in the hot path.
   - Removing the C files decoupled the compilation pipeline from C source dependencies, enabling clean native compilation and inlining optimizations across modules.
3. **Critical Stability & Leak Fixes**:
   Additionally, we resolved major resource leaks and correctness bugs: plugging descriptor leaks in `signalfd`/`pidfd`, correcting DNS queue and memory allocations, and fixing poll storms in level-triggered watchers.

---

## v0.7.0 — macOS Apple Silicon Dev Suite, AARCH64 Alignment & Link-Time Optimization (LTO)

With the release of **v0.7.0**, we focused on broadening developer access, making the codebase cross-platform compile-friendly, and adopting advanced link-time optimizations:

1. **macOS Apple Silicon & Podman Dev Suite**:
   Because Talyn relies on Linux-specific `io_uring` kernel primitives, it cannot run directly on the macOS/XNU kernel or BSD-based stack. To support developers on Apple Silicon, we reorganized containerized tooling into `scripts/macos/`. This suite leverages Podman/Podman-machine and Apple's Hypervisor.framework to run a full Linux kernel (Fedora 44) virtualized on macOS.
2. **Multi-Architecture Wheel Compilation**:
   We added `build_all_wheels.sh` (macOS), which compiled both native `aarch64` and emulated `x86_64` wheels in a single command on Apple Silicon using Podman.
3. **Strict AARCH64 Alignment & Compiler Fixes**:
   Compiling for `aarch64` Linux exposed strict memory alignment constraints that do not exist on `x86_64`. We resolved compiler faults by introducing `@alignCast` to pointer casts across all core Zig modules and pinned `aarch64` targets to a `generic` CPU configuration.
4. **Link-Time Optimization (ThinLTO)**:
   To squeeze out extra performance, we configured ThinLTO (`lib.lto = .thin`) and section garbage collection (`lib.link_gc_sections = true`) for all release builds.

These improvements yielded impressive outcomes across three targeted hardware profiles:
- **Intel Core Ultra 7 265**: Socket Ops reached a peak speedup of **3.47x** over standard `asyncio`, outpacing `uvloop` (**3.05x**). Free-threaded (Python 3.14t) task spawning also saw a clean **2.10x** improvement.
- **Macbook Neo (ARM64)**: Socket Ops ran **2.57x** faster than asyncio under the GIL, and **2.66x** faster in free-threaded mode.
- **Intel Celeron N6000**: Edge scaling remained solid, delivering a **2.62x** Socket Ops speedup and dropping coroutine execution times by up to 55%.

For the complete breakdown of results, see [BENCHMARKS-v0.7.0.md](../benchmarks/BENCHMARKS-v0.7.0.md).

---

## v0.6.4 — Deep Audit, Model Swarms & The Socket Ops Leap

After the release of **v0.6.3**, we instructed our coding agents to conduct a deep, comprehensive audit of the entire codebase to identify and fix any patterns that violated our accumulated [lessons/index.md](lessons/index.md).

During this phase, we established a highly effective multi-model workflow:
1. **Bug Hunting**: We deployed expensive, high-reasoning models (with large thinking quotas) to scrutinize the code, identify subtle bugs, and document their findings in meticulous detail in the bug tracker.
2. **Bug Fixing**: We then passed these detailed specifications to cheaper, faster models to execute the fixes quickly and precisely.

This audit successfully resolved several critical reference-counting issues, double-frees, ghost reference cycles, and potential use-after-free bugs (including BUG-108 through BUG-115).

However, this rigorous application of defensive programming introduced a severe regression on the **Socket Ops** benchmark. We traced the slowdown to a defensive cancellation mechanism (BUG-116)—unconditional `CancelByFd` calls and queue flushes executing on every socket close. By optimizing the teardown sequence to bypass `CancelByFd` when no reads or writes are pending, we removed the system call overhead entirely.

The result was a stunning breakthrough: Socket Ops performance didn't just recover—it leaped to its highest benchmark scores yet, proving that correctness and extreme performance can go hand-in-hand. Detailed benchmark logs: [Intel Core Ultra 7 265 (Python 3.14 Starburst)](../benchmarks/core-ultra-7-265/benchmarks-v0.6.4-3.14-starburst.txt).

---

## v0.6.1 — Starburst Mode for Binary Packages

With the release of **v0.6.1**, we decided, based on our benchmark outcomes and comprehensive testing (including passing 100% of the standard `asyncio` test suite across four distinct Python interpreters), that it was safe to publish official binary packages (wheels) with **Starburst mode** (Zig code built with `ReleaseFast`) enabled by default.

Through meticulous optimization of struct layouts and memory boundaries, we resolved the alignment and race-condition concerns that previously made aggressive compile-time optimizations unstable. We could now deliver maximum throughput safely to all end-users.

---

## v0.6.0 — Performance & Stability: Unlocking ReleaseFast

With **v0.5.0** fully stable in `ReleaseSafe` mode, we turned our attention to the final barrier: **`ReleaseFast`** optimizations. For a long time, the project suffered from regressions when compiled with `ReleaseFast`—specifically failing standard Python AsyncIO test suites (`test_streams`).

Through rigorous investigation, we uncovered three core compiler and optimization-related issues that only surfaced under the aggressive code reordering of `ReleaseFast`:
1. **Strict C-Struct Memory Alignment**: The LLVM optimizer vectorized memory operations aggressively. Structs matching Python C-mappings (such as `FutureObject.data`) lacked explicit alignment declarations, causing memory faults during vectorized operations.
2. **Aggressive Const-Folding**: Essential type descriptors (like `loop_spec`) were folded away as compile-time constants by the optimizer, losing runtime type check guarantees.
3. **Shutdown Re-Arming Races**: By removing asynchronous queuing (`IOSQE_ASYNC`) to maximize speed, active event watchers (like test readers) registered synchronously and re-armed themselves instantly, creating an infinite loop during stopping iterations.

By correcting alignments, declaring type specs as mutable `var` instances to prevent folding, and adhering to strict Python AsyncIO stop semantics (exiting at the end of the iteration), we fully resolved all `ReleaseFast` stability bugs.

Consequently, we updated **Starburst mode (`--starburst`) to point to `ReleaseFast` by default** and added a `--safe` flag for `ReleaseSafe`. The results spoke for themselves, delivering massive performance gains—such as doubling throughput on **TCP Echo** and turning a **Socket Ops** deficit into a victory over standard `asyncio`—all while maintaining 100% test suite passing.

Benchmark logs:
- **Intel Core Ultra 7 265**: Python 3.14 [Debug](../benchmarks/core-ultra-7-265/benchmarks-v0.6.0-3.14-debug.txt) | [Safe](../benchmarks/core-ultra-7-265/benchmarks-v0.6.0-3.14-safe.txt) | [Starburst (ReleaseFast)](../benchmarks/core-ultra-7-265/benchmarks-v0.6.0-3.14-starburst.txt)
- **Intel N6000**: Python 3.14 [Debug](../benchmarks/n6000/benchmarks-v0.6.0-3.14-debug.txt) | [Safe](../benchmarks/n6000/benchmarks-v0.6.0-3.14-safe.txt) | [Starburst (ReleaseFast)](../benchmarks/n6000/benchmarks-v0.6.0-3.14-starburst.txt)

---

## v0.5.0 — The N6000 Stress Testing Breakthrough & ReleaseSafe Hardening

As of changeset 566, our preliminary benchmark results on Python [3.14](../benchmarks/core-ultra-7-265/benchmarks-566-3.14.txt) and [3.14t](../benchmarks/core-ultra-7-265/benchmarks-566-3.14t.txt) were promising. But there was a massive catch: those benchmarks were run on a **Debug** build!

When compiling a **ReleaseSafe** build, everything broke. The optimized build exposed severe, hidden concurrency bugs, especially under free-threading. We tried to isolate the bugs by compiling only the `io` module in `Debug` mode while keeping the rest of the modules in `ReleaseSafe`. While this hybrid approach worked for a time, it was not 100% stable under high stress.

At that point, we suspected that our primary development machine (an Intel Core Ultra 7 265) was simply too fast—its quick core switching effectively masked real, subtle race conditions and timing-dependent deadlocks.

To flush these bugs out, we switched development to a mini PC powered by a much slower Intel N6000 CPU. The resource-constrained processor immediately exposed the race conditions, deadlocks, and scheduling issues. Days of debugging and iterating on this mini PC resolved every single crash, hang, and deadlock, finally delivering a rock-solid **v0.5.0**.

Key benchmark findings for v0.5.0 ([Python 3.14](../benchmarks/n6000/benchmarks-v0.5.0-3.14.txt) | [Python 3.14t](../benchmarks/n6000/benchmarks-v0.5.0-3.14t.txt)):
- Talyn performed very close to standard `asyncio` across real-world workloads (Chat, Food Delivery, Subprocess).
- Exceptional scaling and stability on free-threaded Python (3.14t) under high concurrency.
- Maintained solid ground behind `uvloop` while providing a viable, stable alternative for free-threading.

---

## Genesis & Origins — From Leviathan Fork to Production Reality

I have been obsessed with Python's AsyncIO for many years, building projects like [ananta](https://github.com/cwt/ananta), [aiosyslogd](https://github.com/cwt/aiosyslogd), and [wormhole](https://github.com/cwt/wormhole).

One day, I asked Gemini to research AsyncIO equivalents in other languages. The report highlighted how promising Zig + `io_uring` could be. When I asked why no one had built an event loop using Zig and `io_uring` similar to `uvloop`, Gemini pointed me to the [original Leviathan project](https://github.com/kython28/leviathan).

Leviathan was incomplete and had been inactive for about a year. That’s when the idea formed: *“We’re in the AI coding era — why don’t I try to complete it myself?”*

And so the fork began:
1. **The Feature Mapping Phase**: We cloned the [uvloop repository](https://github.com/MagicStack/uvloop) and had AI agents analyze missing features to build the initial TODO list.
2. **The Golden Rule**: To prevent hallucinations and enforce quality, we established `scripts/test_all.sh` targeting 4 Python interpreters (3.13, 3.14, 3.13t, 3.14t) with a strict mandate: **zero errors and zero warnings**.
3. **The Brutal Reality of the Standard Test Suite**: When we hooked up the official Python AsyncIO test suite, everything broke. We spent weeks debugging deep edge cases, creating the foundation of [docs/development/lessons/index.md](lessons/index.md).
4. **The TLS/SSL Perma-Bug Breakthrough**: We hit a stubborn bug in `test_streams` ([Priority 20](priorities/20-tls-ssl-completion-2026-05.md)) that caused repeated crashes and hangs for weeks. Refusing to skip tests, we switched to `antigravity-cli` with Gemini 3.5 flash (max thinking quota) running overnight. The breakthrough finally arrived, and all tests passed.
5. **The Philosophy Shift**: Early benchmarks revealed that chasing artificial micro-benchmark records at the cost of stability was a dead end. Talyn pivoted to become a **realistic fast and stable** alternative—prioritizing correctness, memory safety, and production readiness above all else.

---

This project has been a long, humbling, and incredibly rewarding journey. From an inactive, crash-prone prototype to a stable, fully test-suite-passing event loop backed by native AST static analysis and a swarm of AI agents.

And that’s how Talyn came to life.
