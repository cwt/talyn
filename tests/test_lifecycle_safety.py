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
