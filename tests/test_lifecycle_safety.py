"""Regression tests for core lifecycle safety: callback dispatch, signal handling, thread handoff, and constructor re-init."""

import asyncio
import gc
import os
import signal
import socket
import sys
import threading
import pytest

from talyn import Loop


def dummy_callback() -> None:
    pass


def failing_callback() -> None:
    raise ValueError("intentional callback failure")


async def dummy_coro() -> str:
    return "completed"


def test_callback_exception_handling_debug_false() -> None:
    """Verify callback exception handling works without double-decref or UAF when debug=False (BUG-381)."""
    loop = Loop()
    try:
        loop.set_debug(False)
        handled_exceptions = []

        def custom_handler(target_loop, context):
            handled_exceptions.append(context)

        loop.set_exception_handler(custom_handler)

        loop.call_soon(failing_callback)
        loop.call_soon(loop.stop)
        loop.run_forever()

        assert len(handled_exceptions) == 1
        assert "exception" in handled_exceptions[0]
        assert isinstance(handled_exceptions[0]["exception"], ValueError)
    finally:
        loop.close()


def test_callback_exception_handling_debug_true() -> None:
    """Verify callback exception handling works cleanly when debug=True (BUG-381)."""
    loop = Loop()
    try:
        loop.set_debug(True)
        handled_exceptions = []

        def custom_handler(target_loop, context):
            handled_exceptions.append(context)

        loop.set_exception_handler(custom_handler)

        loop.call_soon(failing_callback)
        loop.call_soon(loop.stop)
        loop.run_forever()

        assert len(handled_exceptions) == 1
        assert "exception" in handled_exceptions[0]
        assert isinstance(handled_exceptions[0]["exception"], ValueError)
    finally:
        loop.close()


def test_signal_restoration_after_remove_and_close() -> None:
    """Verify that removing a signal handler restores the previous handler instead of no-op (BUG-382)."""
    loop = Loop()
    initial_sigint = signal.getsignal(signal.SIGINT)
    try:
        def on_sigint():
            pass

        loop.add_signal_handler(signal.SIGINT, on_sigint)
        assert loop.remove_signal_handler(signal.SIGINT) is True

        current_sigint = signal.getsignal(signal.SIGINT)
        # Should match initial handler (e.g. Python default_int_handler or SIG_DFL)
        assert current_sigint == initial_sigint
    finally:
        loop.close()

    # After loop.close(), SIGINT should still be restored
    final_sigint = signal.getsignal(signal.SIGINT)
    assert final_sigint == initial_sigint


def test_signal_rtmax_support() -> None:
    """Verify that real-time signal 64 (SIGRTMAX) does not panic @intCast (BUG-382)."""
    rtmax = signal.SIGRTMAX
    if rtmax < 34:
        pytest.skip("SIGRTMAX not available or < 34")

    loop = Loop()
    try:
        def on_rtmax():
            pass

        loop.add_signal_handler(rtmax, on_rtmax)
        assert loop.remove_signal_handler(rtmax) is True
    finally:
        loop.close()


def test_thread_handoff_with_fixed_files() -> None:
    """Verify thread handoff preserves fixed file table so connections work on the new thread (BUG-383)."""
    loop = Loop()
    server_sock, client_sock = socket.socketpair()

    thread_errors = []

    def run_in_thread():
        try:
            # Running loop on another thread triggers ensure_ring_for_current_thread
            async def run_test():
                transport, protocol = await loop.create_connection(
                    asyncio.Protocol, sock=client_sock
                )
                transport.write(b"ping")
                await asyncio.sleep(0.05)
                transport.close()

            loop.run_until_complete(run_test())
        except Exception as exc:
            thread_errors.append(exc)
        finally:
            loop.close()

    t = threading.Thread(target=run_in_thread)
    t.start()
    t.join(timeout=5.0)

    server_sock.close()
    assert not t.is_alive(), "Worker thread hung"
    assert len(thread_errors) == 0, f"Thread failed with errors: {thread_errors}"


def test_handle_clear_null_safety() -> None:
    """Verify handle_clear does not crash with null unwrap panics under GC (BUG-386)."""
    loop = Loop()
    try:
        h = loop.call_soon(dummy_callback)
        # Cancel and clear
        h.cancel()
        assert h.cancelled() is True

        # Call get_context on handle
        ctx = h.get_context()
        assert ctx is not None
    finally:
        loop.close()


def test_timer_handle_cancellation_clears_task_id() -> None:
    """Verify cancelled timer handles drop blocking_task_id so cancel() is idempotent and safe (BUG-386)."""
    loop = Loop()
    try:
        th = loop.call_later(10.0, dummy_callback)
        assert th.cancelled() is False
        th.cancel()
        assert th.cancelled() is True

        # Repeated cancel on cancelled timer should be a safe no-op
        th.cancel()
        assert th.cancelled() is True
    finally:
        loop.close()


def test_repeated_loop_init_raises_runtime_error() -> None:
    """Verify repeated loop.__init__ raises RuntimeError without memory corruption (BUG-386)."""
    loop = Loop()
    try:
        with pytest.raises(RuntimeError, match="already initialized"):
            loop.__init__()
    finally:
        loop.close()


def test_repeated_future_init_resets_safely() -> None:
    """Verify repeated future.__init__ does not leak references or panic (BUG-386)."""
    loop = Loop()
    try:
        fut = loop.create_future()
        fut.__init__(loop=loop)
        assert not fut.done()
        fut.set_result(42)
        assert fut.result() == 42
    finally:
        loop.close()


def test_repeated_task_init_raises_runtime_error() -> None:
    """Verify repeated task.__init__ raises RuntimeError to protect active coroutine state (BUG-386)."""
    loop = Loop()
    try:
        coro = dummy_coro()
        task = loop.create_task(coro)
        extra_coro = dummy_coro()
        try:
            with pytest.raises(RuntimeError, match="already initialized"):
                task.__init__(extra_coro, loop=loop)
        finally:
            extra_coro.close()
        loop.run_until_complete(task)
        assert task.result() == "completed"
    finally:
        loop.close()


def test_repeated_handle_init_resets_safely() -> None:
    """Verify repeated handle.__init__ does not leak context references (BUG-386)."""
    loop = Loop()
    try:
        h = loop.call_soon(dummy_callback)
        ctx = h.get_context()
        h.__init__(context=ctx)
        assert h.get_context() is not None
    finally:
        loop.close()


def test_bug455_bare_streamserver_and_subprocess_transport_preserve_stdin() -> None:
    """BUG-455: bare or failed construction of StreamServer / SubprocessTransport
    must initialize fd/pid sentinels to -1 and never close stdin (fd 0) or signal pid 0."""
    import subprocess

    script = (
        "import gc, os, signal\n"
        "from talyn import talyn_zig\n"
        "st_before = os.fstat(0)\n"
        "try:\n"
        "    talyn_zig.StreamServer()\n"
        "except TypeError:\n"
        "    pass\n"
        "s = talyn_zig.StreamServer.__new__(talyn_zig.StreamServer)\n"
        "assert s.is_serving() is False\n"
        "s.close()\n"
        "del s\n"
        "t = talyn_zig.SubprocessTransport()\n"
        "assert t.get_pid() == -1\n"
        "t.close()\n"
        "for fn in (t.kill, t.terminate):\n"
        "    try:\n"
        "        fn()\n"
        "        raise AssertionError('expected error on bare SubprocessTransport')\n"
        "    except RuntimeError:\n"
        "        pass\n"
        "try:\n"
        "    t.send_signal(signal.SIGTERM)\n"
        "    raise AssertionError('expected error on bare SubprocessTransport')\n"
        "except RuntimeError:\n"
        "    pass\n"
        "del t\n"
        "gc.collect()\n"
        "st_after = os.fstat(0)\n"
        "assert (st_before.st_dev, st_before.st_ino) == (st_after.st_dev, st_after.st_ino)\n"
    )
    proc = subprocess.run(
        [sys.executable, "-c", script],
        stdin=subprocess.PIPE,
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 0, f"stdout={proc.stdout!r} stderr={proc.stderr!r}"


def test_bug457_handle_gc_traverse_no_stale_or_borrowed_payload_refs() -> None:
    """BUG-457: Handle/TimerHandle tp_traverse must visit only owned fields
    (never borrowed python_payload pointers) and handle_clear must null payload
    pointers before freeing the callback."""
    import contextvars
    import weakref

    class CallableObj:
        def __call__(self):
            return None

    loop = Loop()
    loop.set_debug(True)
    cb1 = CallableObj()
    cb2 = CallableObj()
    cb1_ref = weakref.ref(cb1)
    loop_ref = weakref.ref(loop)

    h = loop.call_soon(cb1)
    th = loop.call_later(10.0, cb2)

    h_refs = gc.get_referents(h)
    th_refs = gc.get_referents(th)
    assert loop not in h_refs
    assert loop not in th_refs
    assert h_refs.count(cb1) == 1
    assert th_refs.count(cb2) == 1

    # Re-init clears cb1 while h is still queued in ready_tasks_queues (debug=True).
    ctx = contextvars.copy_context()
    h.__init__(context=ctx)
    del cb1, h_refs
    gc.collect()
    assert cb1_ref() is None
    assert gc.get_referents(h) == [ctx]

    # Running the loop in debug=True must not read freed callback_ptr.
    loop.call_soon(loop.stop)
    loop.run_forever()

    th.cancel()
    loop.close()
    del th_refs, cb2, loop
    gc.collect()
    assert loop_ref() is None

    # Surviving Handle and TimerHandle must traverse cleanly after loop destruction.
    gc.collect()
    assert gc.get_referents(h) == [ctx]
    assert len(gc.get_referents(th)) >= 1


def test_bug462_loop_close_clears_pending_exception_from_ring_release() -> None:
    """BUG-462: a queued execute_task_throw failing during loop.close() ready-queue
    drain (because call_done_callbacks rejects !loop.initialized) must clear the
    Python exception before cleanup and return cleanly without SystemError."""

    class FalseBlockingAwaitable:
        _asyncio_future_blocking = False

        def __await__(self):
            yield self

    loop = Loop()

    async def coro():
        await FalseBlockingAwaitable()

    def on_done(_fut):
        return None

    task = loop.create_task(coro())
    task.add_done_callback(on_done)
    # Stop in the same tick right after coro's first step queues execute_task_throw
    # onto the next ready queue.
    loop.call_soon(loop.stop)
    loop.run_forever()

    # Must not raise SystemError ("returned a result with an exception set").
    loop.close()
    assert task.done()
    assert isinstance(task.exception(), RuntimeError)


def test_bug464_socket_ops_gc_traverse_and_cycle_collection() -> None:
    """BUG-464: All 7 socket-op callback state structs expose their owned
    references (including Py_buffer.obj in sock_recv_into) via tp_traverse
    and allow cyclic GC to collect unreachable loop/future cycles."""
    import weakref

    loop = Loop()
    s1, s2 = socket.socketpair()
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    cli = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    udp1 = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    udp2 = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        for sock in (s1, s2, srv, cli, udp1, udp2):
            sock.setblocking(False)
        srv.bind(("127.0.0.1", 0))
        srv.listen(4)
        srv_addr = srv.getsockname()
        udp1.bind(("127.0.0.1", 0))
        udp2.bind(("127.0.0.1", 0))
        udp2_addr = udp2.getsockname()

        recv_buf = bytearray(32)
        f_accept = loop.sock_accept(srv)
        f_connect = loop.sock_connect(cli, srv_addr)
        f_recv = loop.sock_recv(s1, 32)
        f_recv_into = loop.sock_recv_into(s2, recv_buf)
        f_recvfrom = loop.sock_recvfrom(udp1, 64)
        f_sendall = loop.sock_sendall(s1, b"hello")
        f_sendto = loop.sock_sendto(udp1, b"ping", udp2_addr)

        referents = gc.get_referents(loop)
        for fut in (
            f_accept,
            f_connect,
            f_recv,
            f_recv_into,
            f_recvfrom,
            f_sendall,
            f_sendto,
        ):
            assert fut in referents
        # SockRecvIntoDataWithBuf must also traverse its owned Py_buffer.obj.
        assert recv_buf in referents

        del referents
        loop.close()
    finally:
        for sock in (s1, s2, srv, cli, udp1, udp2):
            sock.close()

    # Verify an unreachable Loop + pending socket-op Future cycle is actually
    # reclaimed by cyclic GC without calling loop.close().
    pair_a, pair_b = socket.socketpair()
    try:
        pair_a.setblocking(False)
        pair_b.setblocking(False)
        cycle_loop = Loop()
        buf = bytearray(16)
        fut_recv = cycle_loop.sock_recv(pair_a, 16)
        fut_into = cycle_loop.sock_recv_into(pair_b, buf)
        # Attach a done callback closing over the loop to strengthen the cycle.
        def on_done(_f):
            return cycle_loop

        fut_recv.add_done_callback(on_done)
        fut_into.add_done_callback(on_done)

        loop_ref = weakref.ref(cycle_loop)
        cb_ref = weakref.ref(on_done)
        del cycle_loop, fut_recv, fut_into, on_done, buf
        gc.collect()
        assert loop_ref() is None
        assert cb_ref() is None
    finally:
        pair_a.close()
        pair_b.close()


def test_bug464_endpoint_unix_server_connection_and_datagram_gc_traverse(tmp_path) -> None:
    """BUG-464: DatagramCreationData, UnixConnectData, ServerCreationData,
    ServerSocketData, SocketCreationData, MultiConnectState, and DatagramTransport
    ReadData/SendToData all participate in GC traversal and cycle collection."""
    import weakref
    from talyn import talyn_zig

    class DummyDatagramProtocol(asyncio.DatagramProtocol):
        def __init__(self) -> None:
            self.transport = None

        def connection_made(self, transport) -> None:
            self.transport = transport

    class DummyStreamProtocol(asyncio.Protocol):
        def __init__(self) -> None:
            self.transport = None

        def connection_made(self, transport) -> None:
            self.transport = transport

    def make_dgram_proto():
        return DummyDatagramProtocol()

    def make_stream_proto():
        return DummyStreamProtocol()

    # 1. DatagramCreationData + ServerCreationData + ServerSocketData +
    #    UnixConnectData + SocketCreationData (primary callback) referents.
    unix_path = str(tmp_path / "bug464.sock")
    unix_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    tcp_srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        unix_srv.bind(unix_path)
        unix_srv.listen(4)
        tcp_srv.bind(("127.0.0.1", 0))
        tcp_srv.listen(4)
        tcp_srv.setblocking(False)
        tcp_port = tcp_srv.getsockname()[1]

        loop = Loop()
        marker_local_addr = ("127.0.0.1", 0)

        f_dgram = talyn_zig.Loop.create_datagram_endpoint(
            loop, make_dgram_proto, local_addr=("127.0.0.1", 0)
        )
        f_unix = talyn_zig.Loop.create_unix_connection(loop, make_stream_proto, unix_path)
        f_srv_host = talyn_zig.Loop.create_server(loop, make_stream_proto, "127.0.0.1", 0)
        f_srv_sock = talyn_zig.Loop.create_server(loop, make_stream_proto, sock=tcp_srv)
        f_conn = talyn_zig.Loop.create_connection(
            loop,
            make_stream_proto,
            "127.0.0.1",
            tcp_port,
            local_addr=marker_local_addr,
        )

        referents = gc.get_referents(loop)
        for fut in (f_dgram, f_unix, f_srv_host, f_srv_sock, f_conn):
            assert fut in referents
        assert make_dgram_proto in referents
        assert make_stream_proto in referents
        assert marker_local_addr in referents

        del referents
        loop.close()
    finally:
        unix_srv.close()
        tcp_srv.close()

    # 2. MultiConnectState.traverse_raw visits full SocketCreationData kwargs
    #    (not just future/loop/protocol_factory) while connects are in flight,
    #    and does not over-visit when multiple addresses + happy eyeballs run.
    blackhole_srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        blackhole_srv.bind(("127.0.0.1", 0))
        blackhole_srv.listen(4)
        port = blackhole_srv.getsockname()[1]

        loop = Loop()
        marker_local_addr = ("127.0.0.1", 0)
        marker_delay = 0.2125
        seen_in_mcs = False

        async def check_mcs():
            nonlocal seen_in_mcs
            fut = talyn_zig.Loop.create_connection(
                loop,
                make_stream_proto,
                "localhost",
                port,
                local_addr=marker_local_addr,
                happy_eyeballs_delay=marker_delay,
                all_errors=True,
            )
            # Step once so try_resolv_host -> host_resolved -> create_socket_connection
            # runs; verify traversal at every step without crashing or over-visiting.
            for _ in range(5):
                refs = gc.get_referents(loop)
                if marker_local_addr in refs and marker_delay in refs:
                    seen_in_mcs = True
                gc.collect()
                if fut.done():
                    break
                await asyncio.sleep(0)
            tr, _proto = await fut
            tr.close()

        loop.run_until_complete(check_mcs())
        loop.close()
        assert seen_in_mcs
    finally:
        blackhole_srv.close()

    # 3. DatagramTransport ReadData & SendToData expose transport via tp_traverse
    #    and allow unreachable Loop <-> DatagramTransport cycles to be collected.
    peer = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        peer.bind(("127.0.0.1", 0))
        peer_addr = peer.getsockname()

        dgram_loop = Loop()
        dgram_loop.set_debug(False)
        tr, proto = dgram_loop.run_until_complete(
            dgram_loop.create_datagram_endpoint(
                make_dgram_proto, local_addr=("127.0.0.1", 0)
            )
        )
        # Active ReadData must expose transport in loop's GC referents.
        assert tr in gc.get_referents(dgram_loop)
        # Queue a SendToData too; both ReadData and SendToData visit transport.
        tr.sendto(b"bug464", peer_addr)
        assert gc.get_referents(dgram_loop).count(tr) >= 2

        loop_ref = weakref.ref(dgram_loop)
        proto_ref = weakref.ref(proto)
        del dgram_loop, tr, proto
        gc.collect()
        assert loop_ref() is None
        assert proto_ref() is None
    finally:
        peer.close()


def test_bug481_import_talyn_never_lowers_rlimit_nofile() -> None:
    """BUG-481: Importing talyn must never lower an inherited soft
    RLIMIT_NOFILE above 8256, must still raise a low soft limit up to
    min(8256, hard), and must not emit a warning when hard < 8256."""
    import subprocess

    # Case 1: High inherited soft limit must not be shrunk to 8256.
    script_high = (
        "import resource\n"
        "soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)\n"
        "if hard >= 16384:\n"
        "    resource.setrlimit(resource.RLIMIT_NOFILE, (16384, hard))\n"
        "    import talyn  # noqa: F401\n"
        "    new_soft, new_hard = resource.getrlimit(resource.RLIMIT_NOFILE)\n"
        "    assert new_soft >= 16384, f'soft limit lowered: {new_soft}'\n"
        "    assert new_hard == hard\n"
    )
    proc_high = subprocess.run(
        [sys.executable, "-c", script_high],
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc_high.returncode == 0, f"stderr={proc_high.stderr!r}"
    assert proc_high.stderr == "", f"unexpected stderr={proc_high.stderr!r}"

    # Case 2: Low inherited soft limit (1024) with hard >= 8256 raises to >= 8256.
    script_low = (
        "import resource\n"
        "soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)\n"
        "if hard >= 8256:\n"
        "    resource.setrlimit(resource.RLIMIT_NOFILE, (1024, hard))\n"
        "    import talyn  # noqa: F401\n"
        "    new_soft, _ = resource.getrlimit(resource.RLIMIT_NOFILE)\n"
        "    assert new_soft >= 8256, f'soft limit not raised: {new_soft}'\n"
    )
    proc_low = subprocess.run(
        [sys.executable, "-c", script_low],
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc_low.returncode == 0, f"stderr={proc_low.stderr!r}"
    assert proc_low.stderr == "", f"unexpected stderr={proc_low.stderr!r}"

    # Case 3: Hard limit below 8256 clamps cleanly to hard with no warning.
    script_clamped = (
        "import resource\n"
        "soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)\n"
        "if hard >= 4096:\n"
        "    resource.setrlimit(resource.RLIMIT_NOFILE, (1024, 4096))\n"
        "    import talyn  # noqa: F401\n"
        "    new_soft, new_hard = resource.getrlimit(resource.RLIMIT_NOFILE)\n"
        "    assert (new_soft, new_hard) == (4096, 4096), f'got {(new_soft, new_hard)}'\n"
    )
    proc_clamped = subprocess.run(
        [sys.executable, "-c", script_clamped],
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc_clamped.returncode == 0, f"stderr={proc_clamped.stderr!r}"
    assert proc_clamped.stderr == "", f"unexpected stderr={proc_clamped.stderr!r}"


def test_bug485_reentrant_finalizer_sees_detached_pointer_on_decref() -> None:
    """BUG-485: py_decref_and_set_null must null the field BEFORE invoking
    Py_DecRef (Py_CLEAR semantics) so a re-entrant __del__ finalizer or GC
    traversal never observes a dying/freed pointer or triggers double-decref."""
    import contextvars

    observed_self_in_referents: list[bool] = []
    del_ran: list[bool] = []
    handle_box: list = []

    class ReentrantCallback:
        def __call__(self) -> None:
            pass

        def __del__(self) -> None:
            del_ran.append(True)
            h = handle_box[0]
            # Must already be detached from Handle before __del__ executes.
            refs = gc.get_referents(h)
            observed_self_in_referents.append(self in refs)
            # Re-entering handle.__init__() while __del__ is running must not
            # observe a stale py_callback pointer or double-decref `self`.
            h.__init__(context=contextvars.copy_context())

    loop = Loop()
    try:
        cb = ReentrantCallback()
        h = loop.call_soon(cb)
        handle_box.append(h)
        # Drop our local reference so Handle holds the sole strong reference.
        del cb
        # Re-initializing Handle calls handle_clear -> py_decref_and_set_null,
        # synchronously triggering ReentrantCallback.__del__.
        h.__init__(context=contextvars.copy_context())
        assert del_ran == [True]
        assert observed_self_in_referents == [False]
    finally:
        handle_box.clear()
        loop.close()


def test_bug488_task_init_name_none_and_invalid_args() -> None:
    """BUG-488 / BUG-295: Task(..., name=None) must clear borrowed None without
    decref and lazily generate a Talyn.Task_* name; invalid Task() arguments
    must raise TypeError instead of crashing on PyArg_ParseTupleAndKeywords."""
    import talyn
    from talyn import talyn_zig

    loop = Loop()
    try:

        async def noop() -> int:
            return 42

        task = talyn.Task(noop(), loop=loop, name=None)
        assert task.get_name().startswith("Talyn.Task_")
        assert loop.run_until_complete(task) == 42

        with pytest.raises(TypeError):
            talyn_zig.Task()
    finally:
        loop.close()


def test_bug504_parse_sites_invalid_args_raise_typeerror() -> None:
    """BUG-504: all remaining PyArg_ParseTuple/PyArg_ParseTupleAndKeywords
    sites must detect parse failure (return 0) and raise TypeError instead of
    proceeding with null/partial outputs."""
    import talyn
    from talyn import talyn_zig
    from talyn.loop import _Loop

    loop = Loop()
    try:
        with pytest.raises(TypeError):
            talyn_zig.Future()
        with pytest.raises(TypeError):
            _Loop()
        with pytest.raises(TypeError):
            talyn_zig.StreamTransport()
        with pytest.raises(TypeError):
            talyn_zig.DatagramTransport()

        async def wait_gate(gate):
            await gate
            return 42

        gate = loop.create_future()
        task = talyn.Task(wait_gate(gate), loop=loop)
        with pytest.raises(TypeError):
            task.cancel("msg", "extra")
        with pytest.raises(TypeError):
            task.set_name()
        with pytest.raises(TypeError):
            task.get_stack(1, 2)
        with pytest.raises(TypeError):
            task.print_stack(1, 2, 3)
        gate.set_result(None)
        assert loop.run_until_complete(task) == 42
    finally:
        loop.close()


def test_bug489_timer_handle_reinit_rejected_keeps_timer_cancellable() -> None:
    """BUG-489: Re-initializing an already initialized or armed TimerHandle must
    raise RuntimeError without clobbering state/when or leaving the underlying
    timer uncancellable."""
    import contextvars
    from talyn import talyn_zig

    ctx = contextvars.copy_context()

    # 1. Standalone TimerHandle rejects re-init and stays uncancelled.
    standalone = talyn_zig.TimerHandle(1.5, ctx)
    assert standalone.cancelled() is False
    assert standalone.when() == pytest.approx(1.5)
    with pytest.raises(RuntimeError, match="already initialized"):
        standalone.__init__(2.5, ctx)
    assert standalone.cancelled() is False
    assert standalone.when() == pytest.approx(1.5)

    # 2. Armed call_later TimerHandle rejects re-init and remains cancellable.
    loop = Loop()
    fired: list[bool] = []

    def cb() -> None:
        fired.append(True)

    try:
        h = loop.call_later(0.05, cb)
        orig_when = h.when()
        with pytest.raises(RuntimeError, match="already initialized"):
            h.__init__(5.0, ctx)
        assert h.cancelled() is False
        assert h.when() == orig_when
        # cancel() must still disarm the kernel WaitTimer so cb never runs.
        h.cancel()
        assert h.cancelled() is True
        loop.run_until_complete(asyncio.sleep(0.1))
        assert fired == []
    finally:
        loop.close()


def test_bug493_loop_thread_guards_and_closed_remove_signal(tmp_path) -> None:
    """BUG-493: getaddrinfo, create_unix_connection/server, hook/watcher/child
    handler, and signal handler entry points must enforce check_thread in debug
    mode, and remove_signal_handler on a closed loop must safely return False."""
    import signal
    import threading

    loop = Loop()
    loop.set_debug(True)
    unix_path = str(tmp_path / "bug493.sock")
    errors: list[tuple[str, BaseException]] = []

    def noop(*_args) -> None:
        pass

    def worker() -> None:
        calls = [
            ("getaddrinfo", loop.getaddrinfo, ("127.0.0.1", 80)),
            ("create_unix_connection", loop.create_unix_connection, (asyncio.Protocol, unix_path)),
            ("create_unix_server", loop.create_unix_server, (asyncio.Protocol, unix_path)),
            ("_add_hook", loop._add_hook, (0, noop)),
            ("_add_path_watcher", loop._add_path_watcher, (str(tmp_path), 1, noop)),
            ("add_child_handler", loop.add_child_handler, (999999, noop)),
            ("remove_child_handler", loop.remove_child_handler, (999999,)),
            ("add_signal_handler", loop.add_signal_handler, (signal.SIGUSR1, noop)),
            ("remove_signal_handler", loop.remove_signal_handler, (signal.SIGUSR1,)),
        ]
        for name, fn, fn_args in calls:
            try:
                res = fn(*fn_args)
                if asyncio.iscoroutine(res):
                    try:
                        res.send(None)
                    finally:
                        res.close()
            except RuntimeError as exc:
                if "different thread" not in str(exc):
                    errors.append((name, exc))
            except BaseException as exc:
                errors.append((name, exc))
            else:
                errors.append((name, AssertionError(f"{name} did not raise RuntimeError")))

    try:
        t = threading.Thread(target=worker)
        t.start()
        t.join(timeout=5.0)
        assert not t.is_alive()
        assert errors == []
    finally:
        loop.close()

    # After close, remove_signal_handler must safely return False (not touch
    # torn-down unix_signals state).
    assert loop.remove_signal_handler(signal.SIGUSR1) is False
