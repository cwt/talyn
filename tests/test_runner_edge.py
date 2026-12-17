import os
import signal
import threading
import time

import pytest

from talyn import Loop, Runner


def test_runner_context_manager() -> None:
    async def coro():
        return "ok"

    with Runner() as runner:
        result = runner.run(coro())
        assert result == "ok"


def test_runner_double_close() -> None:
    runner = Runner()
    runner.close()
    runner.close()


def test_runner_with_loop_factory() -> None:
    class CustomLoop(Loop):
        pass

    runner = Runner(loop_factory=CustomLoop)
    try:
        assert isinstance(runner._loop, CustomLoop)
    finally:
        runner.close()


def test_runner_run_returns_result() -> None:
    async def coro():
        return 42

    runner = Runner()
    try:
        result = runner.run(coro())
        assert result == 42
    finally:
        runner.close()


def test_runner_close_closed_loop() -> None:
    import warnings

    runner = Runner()
    runner._loop.close()
    with warnings.catch_warnings():
        warnings.simplefilter("ignore", RuntimeWarning)
        runner.close()


def test_runner_run_with_context() -> None:
    import contextvars

    var = contextvars.ContextVar("var", default="default")

    async def coro():
        return var.get()

    ctx = contextvars.copy_context()
    ctx.run(var.set, "custom_value")

    with Runner() as runner:
        result = runner.run(coro(), context=ctx)
        assert result == "custom_value"


def test_bug458_over_1024_ready_cqes_none_dropped() -> None:
    """BUG-458: >1024 simultaneously ready io_uring CQEs entering the pre-park
    drain must all be delivered (no batch overwrite)."""
    import asyncio
    import time

    total = 1400

    async def main():
        loop = asyncio.get_running_loop()
        done = loop.create_future()
        fired = 0

        def on_timer():
            nonlocal fired
            fired += 1
            if fired == total and not done.done():
                done.set_result(fired)

        for _ in range(total):
            loop.call_later(0.02, on_timer)

        # Let SQEs flush into the kernel, then block the loop thread long
        # enough that all 1400 timer CQEs are ready in the ring before the next
        # blocking poll_blocking_events entry.
        await asyncio.sleep(0)
        time.sleep(0.1)

        count = await asyncio.wait_for(done, timeout=5.0)
        assert count == total

    with Runner() as runner:
        runner.run(main())


def test_bug501_pending_signal_preserves_harvested_cqes() -> None:
    """BUG-501: PyErr_CheckSignals() < 0 must not drop CQEs already copied from
    the ring before fetch_completed_tasks runs; catching KeyboardInterrupt and
    re-entering the loop must still deliver the harvested completion."""
    loop = Loop()
    rfd, wfd = os.pipe()
    os.set_blocking(rfd, False)
    delivered: list[bytes] = []

    def on_readable() -> None:
        data = os.read(rfd, 128)
        delivered.append(data)
        loop.remove_reader(rfd)
        loop.stop()

    def raising_handler(_signum, _frame):
        raise KeyboardInterrupt

    old_handler = signal.signal(signal.SIGUSR1, raising_handler)
    main_tid = threading.get_ident()
    try:
        loop.add_reader(rfd, on_readable)

        def worker() -> None:
            # Let the loop park on the armed pipe watcher, then interrupt the
            # main thread with a Python-visible signal before making the pipe
            # readable so the CQE is harvested while the signal is pending.
            time.sleep(0.25)
            signal.pthread_kill(main_tid, signal.SIGUSR1)
            time.sleep(0.05)
            os.write(wfd, b"x")

        thread = threading.Thread(target=worker, daemon=True)
        thread.start()
        try:
            with pytest.raises(KeyboardInterrupt):
                loop.run_forever()

            # Re-enter after catching KeyboardInterrupt. If the harvested CQE
            # was dropped, on_readable never runs; the timer bounds the test.
            loop.call_later(0.5, loop.stop)
            loop.run_forever()
            assert delivered == [b"x"]
        finally:
            thread.join(timeout=2.0)
    finally:
        signal.signal(signal.SIGUSR1, old_handler)
        loop.close()
        os.close(rfd)
        os.close(wfd)
