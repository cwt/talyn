"""BUG-370 regression tests.

``Future.remove_done_callback`` compared callbacks by pointer identity
(``@intFromPtr``). Every bound-method attribute access wraps a NEW
``PyMethodObject``, so ``fut.remove_done_callback(obj.method)`` never
matched and always returned 0 — Talyn's own
``Loop.run_until_complete`` relies on removing
``add_done_callback(self.__run_until_complete_cb)`` in its finally
block, so the stale callback fired on later completions and stopped
the loop prematurely. Additionally the removed entry kept strong
references to the callback (and its context) until the Future was
torn down, so long-lived futures with add/remove churn grew without
bound.
"""

import gc
import weakref

import talyn


def test_bug370_remove_bound_method_returns_count():
    async def main():
        import asyncio

        loop = asyncio.get_running_loop()
        fut = loop.create_future()

        class Handler:
            def on_done(self, f):
                pass

        handler = Handler()
        fut.add_done_callback(handler.on_done)

        # The second attribute lookup creates a DIFFERENT PyMethodObject:
        # identity comparison returned 0, equality must return 1.
        return fut.remove_done_callback(handler.on_done)

    assert talyn.run(main()) == 1


def test_bug370_removed_callback_does_not_fire():
    fired = []

    async def main():
        import asyncio

        loop = asyncio.get_running_loop()
        fut = loop.create_future()

        class Handler:
            def on_done(self, f):
                fired.append(True)

        handler = Handler()
        fut.add_done_callback(handler.on_done)
        assert fut.remove_done_callback(handler.on_done) == 1

        fut.set_result(None)
        # Tick: a removed callback must not fire on resolution.
        await asyncio.sleep(0)
        return fired

    fired_after = talyn.run(main())
    assert fired_after == []


def test_bug370_removed_callback_refs_released():
    async def main():
        import asyncio

        loop = asyncio.get_running_loop()
        fut = loop.create_future()

        class Handler:
            def on_done(self, f):
                pass

        handler = Handler()
        ref = weakref.ref(handler)
        fut.add_done_callback(handler.on_done)
        assert fut.remove_done_callback(handler.on_done) == 1

        # Only the (removed) queue entry still held the bound method via
        # its self reference: with the removed references released at
        # removal time, the handler dies immediately. Pre-fix the entry
        # kept the callback + context strong until Future teardown.
        del handler
        return ref()

    assert talyn.run(main()) is None, (
        "removed done-callback still referenced by the Future "
        "(cyan weakref alive): removal did not release its references"
    )


def test_bug486_reentrant_future_init_heap_queue_no_uaf():
    """BUG-486: reentrant fut.__init__(loop=loop) inside a done callback with
    >=3 (heap-promoted) callbacks must not UAF or fire newly registered pending
    callbacks prematurely."""
    async def main():
        import asyncio

        loop = asyncio.get_running_loop()
        fut = loop.create_future()
        order = []
        new_fired = []

        def new_cb(_f):
            new_fired.append("new")

        def cb0(f):
            order.append("cb0")
            f.__init__(loop=loop)
            # Allocate some churn and register a fresh callback on the pending fut
            _churn = [bytearray(256) for _ in range(32)]
            del _churn
            f.add_done_callback(new_cb)

        def cb1(_f):
            order.append("cb1")

        def cb2(_f):
            order.append("cb2")

        fut.add_done_callback(cb0)
        fut.add_done_callback(cb1)
        fut.add_done_callback(cb2)
        fut.set_result(123)
        await asyncio.sleep(0)

        assert order == ["cb0", "cb1", "cb2"]
        assert not fut.done()
        assert new_fired == []

        fut.set_result(456)
        await asyncio.sleep(0)
        assert new_fired == ["new"]

    talyn.run(main())


def test_bug486_reentrant_future_init_inline_queue_and_exceptions():
    """BUG-486: inline (2-callback) queue re-init must neither trigger UB nor
    wipe exceptions collected from earlier callbacks."""
    loop = talyn.Loop()
    handled = []
    new_fired = []

    def handler(_loop, context):
        handled.append(context.get("exception"))

    loop.set_exception_handler(handler)

    try:
        fut = loop.create_future()

        def new_cb(_f):
            new_fired.append("new")

        def cb0(_f):
            raise ValueError("bug486-preserved")

        def cb1(f):
            f.__init__(loop=loop)
            f.add_done_callback(new_cb)
            f.add_done_callback(new_cb)

        fut.add_done_callback(cb0)
        fut.add_done_callback(cb1)
        fut.set_result(1)

        loop.call_soon(loop.stop)
        loop.run_forever()

        assert not fut.done()
        assert new_fired == []
        assert len(handled) == 1
        exc = handled[0]
        assert isinstance(exc, BaseExceptionGroup)
        assert len(exc.exceptions) == 1
        assert isinstance(exc.exceptions[0], ValueError)
    finally:
        loop.close()


def test_bug461_done_callback_fatal_exceptions_propagate():
    """BUG-461: KeyboardInterrupt and SystemExit raised in future done callbacks
    must propagate out of run_forever instead of being wrapped in BaseExceptionGroup."""
    import pytest

    for exc_cls, arg in ((KeyboardInterrupt, "ki"), (SystemExit, 7)):
        loop = talyn.Loop()
        handled = []
        after_ran = []

        def handler(_loop, context):
            handled.append(context)

        loop.set_exception_handler(handler)

        try:
            fut = loop.create_future()

            def cb0(_f):
                raise ValueError("prior non-fatal")

            def cb1(_f):
                raise exc_cls(arg)

            def cb2(_f):
                after_ran.append(True)

            fut.add_done_callback(cb0)
            fut.add_done_callback(cb1)
            fut.add_done_callback(cb2)
            fut.set_result(1)
            loop.call_later(0.05, loop.stop)

            with pytest.raises(exc_cls) as exc_info:
                loop.run_forever()
            assert exc_info.value.args == (arg,)
            assert after_ran == []
            assert handled == []
        finally:
            loop.close()


def test_bug461_awaited_future_task_fatal_exceptions_propagate():
    """BUG-461: a task waking from a Talyn Future via ZigGeneric wakeup_task
    that raises KeyboardInterrupt or SystemExit (or receives it via set_exception)
    must abort the loop rather than being wrapped in BaseExceptionGroup."""
    import asyncio
    import sys

    import pytest

    # Case 1: task resumes from fut.set_result and calls sys.exit(3)
    async def main_post_await_exit():
        loop = asyncio.get_running_loop()
        fut = loop.create_future()

        async def worker():
            await fut
            sys.exit(3)

        _t = asyncio.create_task(worker())
        await asyncio.sleep(0)
        fut.set_result(None)
        await asyncio.sleep(5)

    with pytest.raises(SystemExit) as exc_info:
        talyn.run(main_post_await_exit())
    assert exc_info.value.code == 3

    # Case 2: future receives KeyboardInterrupt via set_exception while awaited
    async def main_set_exc_ki():
        loop = asyncio.get_running_loop()
        fut = loop.create_future()

        async def worker():
            await fut

        _t = asyncio.create_task(worker())
        await asyncio.sleep(0)
        fut.set_exception(KeyboardInterrupt("boom"))
        await asyncio.sleep(5)

    with pytest.raises(KeyboardInterrupt, match="boom"):
        talyn.run(main_set_exc_ki())
