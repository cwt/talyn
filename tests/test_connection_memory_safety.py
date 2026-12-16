"""Memory-safety regression tests for ``loop.create_connection``.

These cover the connection-creation heap-corruption regressions found while
debugging the ``wormhole`` proxy crash under load:

* BUG-118 / BUG-119 — double-free of ``socket_data`` / ``connection_data`` in
  ``submit_connect_for_address`` / ``create_socket_connection`` error path when
  a connect submit fails (fd / io_uring SQ-ring exhaustion).
* BUG-120 — use-after-free of ``MultiConnectState`` (``mcs``) in the happy
  eyebrows timer callback (``schedule_remaining_connects_callback``) when a
  connect wins before the happy-eyeballs timer fires and the success path
  frees ``mcs`` while the pending timer callback still references it.

Each test drives the failure mode in a *subprocess* and asserts a clean exit
(no SIGSEGV / SIGABRT). A crash would abort the subprocess (non-zero exit),
failing the test — this is the primary, build-agnostic regression guard.
For an even stronger guard, build talyn with ``-Ddebug-alloc`` (DebugAllocator,
catches double-free) or ``-Dasan`` (UBSan) and run ``scripts/memcheck.sh``.
"""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import textwrap
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent


def _run_repro_in_subprocess(
    script: str, timeout: int = 0
) -> subprocess.CompletedProcess[str]:
    """Write ``script`` to a temp file and run it under the current interpreter.

    The subprocess inherits ``PYTHONPATH=.`` so the in-tree ``talyn`` package
    (and its freshly built extension) is importable. Returns the CompletedProcess.

    The default 120s timeout can be raised for slow environments (e.g. aarch64
    full-system emulation) via ``TALYN_REPRO_TIMEOUT``.
    """
    if timeout <= 0:
        timeout = int(os.environ.get("TALYN_REPRO_TIMEOUT", "120"))
    with tempfile.NamedTemporaryFile("w", suffix=".py", delete=False) as f:
        f.write(script)
        script_path = f.name
    try:
        env = dict(os.environ)
        existing = env.get("PYTHONPATH", "")
        env["PYTHONPATH"] = (
            f"{REPO_ROOT}{os.pathsep}{existing}" if existing else str(REPO_ROOT)
        )
        return subprocess.run(
            [sys.executable, script_path],
            cwd=str(REPO_ROOT),
            env=env,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
    finally:
        os.unlink(script_path)


def _assert_clean(result: subprocess.CompletedProcess[str], label: str) -> None:
    if result.returncode != 0:
        # A crash (SIGSEGV=139, SIGABRT=134) or any non-zero exit means the
        # regression is present. Surface the tail of the output for debugging.
        tail = "\n".join((result.stdout + result.stderr).splitlines()[-25:])
        pytest.fail(f"{label} crashed (returncode={result.returncode}).\n{tail}")
    assert "DONE" in result.stdout, f"{label}: repro did not complete cleanly"


_SUBMIT_FAILURE_SCRIPT = textwrap.dedent(
    """\
    import asyncio, resource, socket, threading, talyn

    # Force submit_connect_for_address failures (fd exhaustion) under load so the
    # BUG-118/119 double-free error path is exercised.
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    resource.setrlimit(resource.RLIMIT_NOFILE, (256, hard))

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(256)
    port = srv.getsockname()[1]

    def serve():
        while True:
            try:
                c, _ = srv.accept()
            except OSError:
                break
            try:
                while True:
                    c.settimeout(0.2)
                    d = c.recv(1024)
                    if not d:
                        break
                    c.sendall(d)
            except Exception:
                pass
            finally:
                c.close()

    threading.Thread(target=serve, daemon=True).start()

    async def main():
        loop = asyncio.get_running_loop()
        tasks = [
            loop.create_connection(asyncio.Protocol, "127.0.0.1", port)
            for _ in range(2000)
        ]
        await asyncio.gather(*tasks, return_exceptions=True)

    talyn.run(main())
    print("DONE")
    """
)


def test_submit_failure_double_free_regression() -> None:
    """BUG-118/119: fd-exhaustion submit failures must not double-free.

    Lowers RLIMIT_NOFILE so many concurrent connects fail at submit time,
    driving ``submit_connect_for_address`` errors through the error path that
    used to free ``connection_data`` twice.
    """
    result = _run_repro_in_subprocess(_SUBMIT_FAILURE_SCRIPT)
    _assert_clean(result, "submit-failure double-free regression")


_HAPPY_EYEBALLS_SCRIPT = textwrap.dedent(
    """\
    import asyncio, socket, threading, talyn

    # Dual-stack server so "localhost" resolves to multiple addresses (::1 and
    # 127.0.0.1) and the happy-eyeballs timer is scheduled. The first connect
    # wins well before the 250ms timer fires; with the BUG-120 UAF, the success
    # path frees mcs while the pending timer callback still references it.
    try:
        srv = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
        srv.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        srv.bind(("::", 0))
        srv.listen(256)
    except OSError:
        # No IPv6 loopback available; fall back to an IPv4 server and connect
        # to "localhost" anyway (resolves to 127.0.0.1; timer may not fire, but
        # the cancellation path below still stresses the lifecycle).
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("127.0.0.1", 0))
        srv.listen(256)
    port = srv.getsockname()[1]

    def serve():
        while True:
            try:
                c, _ = srv.accept()
            except OSError:
                break
            try:
                while True:
                    c.settimeout(0.2)
                    d = c.recv(1024)
                    if not d:
                        break
                    c.sendall(d)
            except Exception:
                pass
            finally:
                c.close()

    threading.Thread(target=serve, daemon=True).start()

    async def main():
        loop = asyncio.get_running_loop()
        for _ in range(60):
            tasks = []
            for i in range(80):
                # happy_eyeballs_delay schedules the timer; interleave reorders
                # so an address is attempted immediately. Wrap in a task so we
                # can cancel ~half right away to stress mid-flight cancellation
                # of in-flight connects.
                t = asyncio.ensure_future(
                    loop.create_connection(
                        asyncio.Protocol, "localhost", port,
                        happy_eyeballs_delay=0.25, interleave=1,
                    )
                )
                if i % 2 == 0:
                    loop.call_soon(t.cancel)
                tasks.append(t)
            await asyncio.gather(*tasks, return_exceptions=True)

    talyn.run(main())
    print("DONE")
    """
)


def test_midflight_cancel_happy_eyeballs_uaf_regression() -> None:
    """BUG-120: happy-eyeballs timer callback must not use a freed ``mcs``.

    Many concurrent connects to a multi-address target with the timer active
    and immediate cancellation; the first connect wins before the timer fires,
    exercising the freed-``mcs`` use-after-free that used to crash.
    """
    result = _run_repro_in_subprocess(_HAPPY_EYEBALLS_SCRIPT)
    _assert_clean(result, "happy-eyeballs mid-flight cancel UAF regression")


_WRITEV_SQ_PRESSURE_SCRIPT = textwrap.dedent(
    """\
    import asyncio, socket, threading, talyn

    # A peer that accepts but never reads builds kernel-side and SQ-side
    # backpressure while many vectored writes (writelines -> WriteV ->
    # perform_with_iovecs) are submitted. With the BUG-272 double free,
    # any sendmsg/link-timeout failure inside perform_with_iovecs freed
    # the heap iovec copy twice (local errdefer + BlockingTask.discard).
    srv = socket.socket()
    srv.bind(("127.0.0.1", 0))
    srv.listen(256)
    port = srv.getsockname()[1]

    def serve():
        # Accept everything; deliberately never read.
        while True:
            try:
                c, _ = srv.accept()
            except OSError:
                break

    threading.Thread(target=serve, daemon=True).start()

    async def main():
        loop = asyncio.get_running_loop()

        class Sink(asyncio.Protocol):
            def connection_made(self, transport):
                self.transport = transport

        conns = []
        for _ in range(300):
            t, p = await loop.create_connection(Sink, "127.0.0.1", port)
            conns.append(t)

        chunk = bytes(4096)
        for round in range(20):
            for t in conns:
                t.writelines([chunk] * 8)

        for t in conns:
            t.close()


    talyn.run(main())
    print("DONE")
    """
)


def test_writev_sq_pressure_no_double_free() -> None:
    """BUG-272: vectored-write submission under SQ pressure must not
    double-free the BlockingTask-owned iovec copy."""
    result = _run_repro_in_subprocess(_WRITEV_SQ_PRESSURE_SCRIPT)
    _assert_clean(result, "writev sq-pressure iovec-copy double-free regression")


_ABORT_WITH_PENDING_WRITES_SCRIPT = textwrap.dedent(
    """\
    import asyncio, socket, threading, talyn

    # transport.abort() (force_close) while vectored/plain writes are in
    # flight and buffered data remains. With BUG-275 the ECANCELED
    # completion resurrected a write on the already-closed fd / recycled
    # fixed-file slot.
    srv = socket.socket()
    srv.bind(("127.0.0.1", 0))
    srv.listen(64)
    port = srv.getsockname()[1]

    def serve():
        conns = []
        while True:
            try:
                c, _ = srv.accept()
            except OSError:
                break
            conns.append(c)

    threading.Thread(target=serve, daemon=True).start()

    async def main():
        loop = asyncio.get_running_loop()

        class Sink(asyncio.Protocol):
            def connection_made(self, transport):
                self.transport = transport

        for _ in range(100):
            t, _p = await loop.create_connection(Sink, "127.0.0.1", port)
            chunk = bytes(8192)
            for _ in range(32):
                t.write(chunk)          # large backlog, definitely in flight
            t.abort()                    # force_close mid-flight
        await asyncio.sleep(0.2)

    talyn.run(main())
    print("DONE")
    """
)


def test_abort_with_pending_writes_no_stale_fd_write() -> None:
    """BUG-275: cancelled writes must not be resurrected after force_close."""
    result = _run_repro_in_subprocess(_ABORT_WITH_PENDING_WRITES_SCRIPT)
    _assert_clean(result, "abort-with-pending-writes stale-fd regression")


_DISCARDED_FUTURE_CREATE_CONN_UAF_SCRIPT = textwrap.dedent(
    """\
    import asyncio, gc, socket, threading, talyn
    from talyn import talyn_zig

    def quiet_handler(_loop, _ctx):
        return None

    # 1. Cancelled create_socket_connection with sole future ref owned by creation_data.
    for _ in range(50):
        loop = talyn.Loop()
        loop.set_exception_handler(quiet_handler)
        fut = talyn_zig.Loop.create_connection(loop, asyncio.Protocol, "127.0.0.1", 80)
        del fut
        gc.collect()
        loop.close()

    # 2. z_create_socket_connection error path (invalid port) with discarded future.
    loop = talyn.Loop()
    loop.set_exception_handler(quiet_handler)
    for _ in range(100):
        fut = talyn_zig.Loop.create_connection(loop, asyncio.Protocol, "127.0.0.1", 70000)
        del fut
    gc.collect()
    loop.call_later(0.05, loop.stop)
    loop.run_forever()
    loop.close()

    # 3. socket_connected_callback error path (raising protocol_factory) with discarded future.
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(64)
    port = srv.getsockname()[1]

    def accept_loop():
        while True:
            try:
                c, _ = srv.accept()
            except OSError:
                break
            c.close()

    t = threading.Thread(target=accept_loop, daemon=True)
    t.start()

    def failing_factory():
        raise RuntimeError("boom")

    loop = talyn.Loop()
    loop.set_exception_handler(quiet_handler)
    for _ in range(100):
        fut = talyn_zig.Loop.create_connection(loop, failing_factory, "127.0.0.1", port)
        del fut
    gc.collect()
    loop.call_later(0.1, loop.stop)
    loop.run_forever()
    loop.close()
    srv.close()

    print("DONE")
    """
)


def test_bug456_discarded_future_create_connection_no_uaf() -> None:
    """BUG-456: create_socket_connection and socket_connected_callback must hold
    an owned reference to fut across deinit() before calling set_future_exception."""
    result = _run_repro_in_subprocess(_DISCARDED_FUTURE_CREATE_CONN_UAF_SCRIPT)
    _assert_clean(result, "BUG-456 discarded-future create_connection UAF regression")


def test_bug465_create_connection_pre_errdefer_errors_release_refs() -> None:
    """BUG-465: errors before MultiConnectState.init in z_create_socket_connection
    (invalid interleave, failing all_errors.__bool__) must deinit SocketConnectionData
    and release protocol_factory/kwarg/future/loop references instead of leaking."""
    import asyncio
    import gc
    import weakref

    import talyn
    from talyn import talyn_zig

    class TrackedFactory:
        def __call__(self):
            return asyncio.Protocol()

    class BadBool:
        def __bool__(self):
            raise RuntimeError("bad-bool")

    loop = talyn.Loop()
    try:
        # 1. Invalid interleave=-1 via public loop.create_connection
        f1 = TrackedFactory()
        ref_f1 = weakref.ref(f1)

        async def run_bad_interleave():
            await loop.create_connection(f1, "127.0.0.1", 80, interleave=-1)

        with pytest.raises(OverflowError):
            loop.run_until_complete(run_bad_interleave())
        del f1
        gc.collect()
        assert ref_f1() is None

        # 2. Failing all_errors.__bool__ via native talyn_zig.Loop.create_connection
        f2 = TrackedFactory()
        bad_bool = BadBool()
        ref_f2 = weakref.ref(f2)
        ref_bb = weakref.ref(bad_bool)

        fut = talyn_zig.Loop.create_connection(
            loop, f2, "127.0.0.1", 80, all_errors=bad_bool
        )
        with pytest.raises(RuntimeError, match="bad-bool"):
            loop.run_until_complete(fut)
        del f2, bad_bool, fut
        gc.collect()
        assert ref_f2() is None
        assert ref_bb() is None

        # 3. Discarded future on invalid interleave (BUG-456 + BUG-465 together)
        def quiet(_l, _c):
            return None

        loop.set_exception_handler(quiet)
        f3 = TrackedFactory()
        ref_f3 = weakref.ref(f3)
        fut3 = talyn_zig.Loop.create_connection(
            loop, f3, "127.0.0.1", 80, interleave=-1
        )
        del fut3, f3
        loop.call_later(0.05, loop.stop)
        loop.run_forever()
        gc.collect()
        assert ref_f3() is None
    finally:
        loop.close()
