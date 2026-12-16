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
