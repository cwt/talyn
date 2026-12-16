"""BUG-372 regression tests.

A task raising ``KeyboardInterrupt`` / ``SystemExit`` must stop the
event loop and propagate out of the runner (CPython behavior). Pre-fix
the task-step catch blocks defused ``failed_execution``'s deliberate
fatal-propagation: ``PyErr_GetRaisedException`` cleared the re-installed
fatal from the thread state, a second
``future_fast_set_exception`` overwrote the future's payload (leaking
the first reference and re-arming the done-callback machinery), and the
catches returned success — so ``run_forever()`` never stopped and
``sys.exit(2)`` inside a task was silently swallowed.
"""

import sys

import pytest

import talyn


def test_bug372_system_exit_in_task_stops_loop():
    async def main():
        import asyncio

        async def exits():
            sys.exit(2)

        task = asyncio.create_task(exits())
        # The loop must abort on the tick that processes the task's
        # SystemExit — run() never returns normally.
        await asyncio.sleep(5)

    # Before the fix, the fatal was cleared and the loop kept running:
    # run() completed/raised some other state without SystemExit.
    with pytest.raises(SystemExit):
        talyn.run(main())


def test_bug372_keyboard_interrupt_in_task_stops_loop():
    async def main():
        import asyncio

        async def interrupted_msg():
            raise KeyboardInterrupt

        task = asyncio.create_task(interrupted_msg())
        await asyncio.sleep(5)

    with pytest.raises(KeyboardInterrupt):
        talyn.run(main())


def _run_bug453_closed_loop_failure(exc_to_raise):
    import asyncio
    import gc

    loop = talyn.Loop()
    captured = []

    class FakeLegacyFuture:
        _asyncio_future_blocking = True

        def get_loop(self):
            return loop

        def add_done_callback(self, cb):
            captured.append(cb)

        def result(self):
            return None

        def __await__(self):
            yield self
            return self.result()

    fake_fut = FakeLegacyFuture()

    async def coro():
        await fake_fut
        raise exc_to_raise

    def noop_done(_fut):
        return None

    task = loop.create_task(coro())
    task.add_done_callback(noop_done)

    async def step_once():
        await asyncio.sleep(0)

    loop.run_until_complete(step_once())
    assert len(captured) == 1
    loop.close()

    asyncio.events._set_running_loop(loop)
    try:
        with pytest.raises(RuntimeError, match="Event loop is closed") as exc_info:
            captured[0](fake_fut)
    finally:
        asyncio.events._set_running_loop(None)

    cause = exc_info.value.__cause__
    assert cause is exc_to_raise
    del exc_info
    gc.collect()
    # Cause must remain intact (no double-decref / UAF) and RuntimeError type
    # must remain uncorrupted.
    assert cause is exc_to_raise
    assert isinstance(RuntimeError("ok"), RuntimeError)


def test_bug453_stop_iteration_cause_ownership_and_instance():
    import asyncio
    import gc

    loop = talyn.Loop()
    captured = []

    class FakeLegacyFuture:
        _asyncio_future_blocking = True

        def get_loop(self):
            return loop

        def add_done_callback(self, cb):
            captured.append(cb)

        def result(self):
            raise ValueError("wake-with-throw")

        def __await__(self):
            yield self
            return self.result()

    fake_fut = FakeLegacyFuture()
    sentinel = object()

    async def coro():
        try:
            await fake_fut
        except ValueError:
            # Returning during coro.throw() raises StopIteration(sentinel)
            # directly into failed_execution's StopIteration arm.
            return sentinel

    def noop_done(_fut):
        return None

    task = loop.create_task(coro())
    task.add_done_callback(noop_done)

    async def step_once():
        await asyncio.sleep(0)

    loop.run_until_complete(step_once())
    assert len(captured) == 1
    loop.close()

    asyncio.events._set_running_loop(loop)
    try:
        with pytest.raises(RuntimeError, match="Event loop is closed") as exc_info:
            captured[0](fake_fut)
    finally:
        asyncio.events._set_running_loop(None)

    cause = exc_info.value.__cause__
    assert isinstance(cause, StopIteration)
    assert cause.value is sentinel
    del exc_info
    gc.collect()
    assert cause.value is sentinel
    assert isinstance(RuntimeError("ok"), RuntimeError)


def test_bug453_cancelled_error_cause_ownership_and_instance():
    import asyncio

    sentinel = asyncio.CancelledError("bug453-cancel-sentinel")
    _run_bug453_closed_loop_failure(sentinel)
    assert sentinel.args == ("bug453-cancel-sentinel",)


class _BadYieldAwaitable:
    def __await__(self):
        yield object()


class _FalseBlockingAwaitable:
    _asyncio_future_blocking = False

    def __await__(self):
        yield self


def test_bug460_outer_error_paths_release_task_and_context():
    """BUG-460: tasks failing via outer error handlers in execute_task_send,
    execute_task_throw, and wakeup_task (both send and throw) must be discarded
    from _asyncio_tasks and release their context/waiter/wakeup-callback refs."""
    import asyncio
    import gc
    import weakref

    loop = talyn.Loop()
    try:
        # 1. execute_task_send outer catch (initial step yields bad awaitable)
        async def bad_send():
            await _BadYieldAwaitable()

        t1 = loop.create_task(bad_send())
        ref1 = weakref.ref(t1)
        with pytest.raises(AttributeError):
            loop.run_until_complete(t1)
        del t1
        gc.collect()
        assert ref1() is None

        # 2. execute_task_throw outer catch (RuntimeError thrown in, caught, then bad yield)
        async def bad_throw():
            try:
                await _FalseBlockingAwaitable()
            except RuntimeError:
                await _BadYieldAwaitable()

        t2 = loop.create_task(bad_throw())
        ref2 = weakref.ref(t2)
        with pytest.raises(AttributeError):
            loop.run_until_complete(t2)
        del t2
        gc.collect()
        assert ref2() is None

        # 3. wakeup_task -> _execute_task_send outer catch
        fut3 = loop.create_future()

        async def bad_wakeup_send():
            await fut3
            await _BadYieldAwaitable()

        t3 = loop.create_task(bad_wakeup_send())
        ref3 = weakref.ref(t3)
        loop.call_soon(fut3.set_result, None)
        with pytest.raises(AttributeError):
            loop.run_until_complete(t3)
        del t3, fut3
        gc.collect()
        assert ref3() is None

        # 4. wakeup_task -> _execute_task_throw outer catch
        fut4 = loop.create_future()

        async def bad_wakeup_throw():
            try:
                await fut4
            except ValueError:
                await _BadYieldAwaitable()

        t4 = loop.create_task(bad_wakeup_throw())
        ref4 = weakref.ref(t4)
        loop.call_soon(fut4.set_exception, ValueError("trigger throw"))
        with pytest.raises(AttributeError):
            loop.run_until_complete(t4)
        del t4, fut4
        gc.collect()
        assert ref4() is None

        assert len(asyncio.all_tasks(loop)) == 0
    finally:
        loop.close()


def test_bug460_cancelled_ready_task_on_loop_close_released():
    """BUG-460: tasks cancelled during loop.close() ready-queue drain must be
    removed from _asyncio_tasks so they are reclaimable while loop stays alive."""
    import gc
    import weakref

    loop = talyn.Loop()

    async def never_started():
        return 1

    task = loop.create_task(never_started())
    task_ref = weakref.ref(task)
    loop.close()

    del task
    gc.collect()
    assert task_ref() is None
