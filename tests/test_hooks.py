import asyncio

import talyn


def test_loop_hooks():
    async def main():
        loop = asyncio.get_running_loop()

        results = []

        def prepare_cb():
            results.append("prepare")

        def check_cb():
            results.append("check")

        def idle_cb():
            results.append("idle")

        h_prepare = loop._add_hook(0, prepare_cb)
        h_check = loop._add_hook(1, check_cb)
        h_idle = loop._add_hook(2, idle_cb)

        # Initial run
        await asyncio.sleep(0)

        # We expect:
        # call_once (main continues)
        # idle_hooks
        # prepare_hooks
        # poll_blocking_events (sleep timer)
        # check_hooks

        assert "idle" in results
        assert "prepare" in results
        assert "check" in results

        results.clear()
        h_idle.cancel()

        await asyncio.sleep(0)
        assert "idle" not in results
        assert "prepare" in results

        h_prepare.cancel()
        h_check.cancel()

    talyn.run(main())


def test_idle_prevents_blocking():
    async def main():
        loop = asyncio.get_running_loop()

        count = 0

        def idle_cb():
            nonlocal count
            count += 1

        h_idle = loop._add_hook(2, idle_cb)

        # Even without timers or I/O, loop should iterate because of idle hook
        for _ in range(5):
            await asyncio.sleep(0)

        assert count >= 5
        h_idle.cancel()

    talyn.run(main())


def test_hook_multiple_cancel_no_crash():
    async def main():
        loop = asyncio.get_running_loop()

        def dummy():
            pass

        h = loop._add_hook(0, dummy)
        h.cancel()
        h.cancel()
        h.cancel()

    talyn.run(main())


def test_hook_temporary_handle_no_uaf():
    executed = []

    def dummy():
        executed.append(1)

    async def main():
        loop = asyncio.get_running_loop()
        # Add hook without storing the return handle
        loop._add_hook(0, dummy)
        await asyncio.sleep(0)
        assert len(executed) > 0

    talyn.run(main())


def test_hook_gc_cycle_collection():
    import gc
    import weakref

    loop = talyn.Loop()

    class Holder:
        def __init__(self, l):
            self.loop = l
            self.handle = None

        def on_prepare(self):
            pass

    holder = Holder(loop)
    handle = loop._add_hook(0, holder.on_prepare)
    holder.handle = handle

    loop_ref = weakref.ref(loop)
    holder_ref = weakref.ref(holder)

    del loop
    del holder
    del handle

    gc.collect()

    assert loop_ref() is None
    assert holder_ref() is None


def test_hook_cancel_after_loop_close():
    loop = talyn.Loop()

    def dummy():
        pass

    h = loop._add_hook(0, dummy)
    loop.close()
    # Calling cancel on hook handle after loop.close() must not crash or double-free (BUG-347)
    h.cancel()
    h.cancel()







def test_bug361_add_hook_bounds():
    """BUG-361: _add_hook narrowed the hook type with unchecked @intCast —
    out-of-range values panicked (Debug/ReleaseSafe) or silently truncated
    to another (valid!) hook type (ReleaseFast). Must raise ValueError."""
    import pytest

    async def main():
        loop = asyncio.get_running_loop()

        def hook_cb():
            raise AssertionError("hook must never be registered")

        with pytest.raises(ValueError):
            loop._add_hook(2**40, hook_cb)
        with pytest.raises(ValueError):
            loop._add_hook(-7, hook_cb)

    talyn.run(main())


def test_bug454_hook_cancels_later_hook_and_self_no_uaf():
    """BUG-454: a hook cancelling a later hook (and freeing its HookHandle via GC)
    must not UAF execute_hooks' traversal."""
    import gc

    async def main():
        loop = asyncio.get_running_loop()
        events = []
        handles = {}

        def hook1():
            events.append("h1")
            h2 = handles.pop("h2", None)
            if h2 is not None:
                h2.cancel()
                del h2
                gc.collect()
            h1 = handles.pop("h1", None)
            if h1 is not None:
                h1.cancel()

        def hook2():
            events.append("h2")

        def hook3():
            events.append("h3")
            h3 = handles.pop("h3", None)
            if h3 is not None:
                h3.cancel()

        handles["h1"] = loop._add_hook(0, hook1)
        handles["h2"] = loop._add_hook(0, hook2)
        handles["h3"] = loop._add_hook(0, hook3)

        await asyncio.sleep(0)
        await asyncio.sleep(0)

        assert events == ["h1", "h3"]

    talyn.run(main())


def test_bug454_hook_readds_itself_no_infinite_loop():
    """A hook that cancels and re-adds itself must not spin infinitely in one tick."""
    async def main():
        loop = asyncio.get_running_loop()
        runs = 0
        holder = [None]

        def self_rescheduling():
            nonlocal runs
            runs += 1
            if holder[0] is not None:
                holder[0].cancel()
                holder[0] = None
            if runs < 3:
                holder[0] = loop._add_hook(0, self_rescheduling)

        holder[0] = loop._add_hook(0, self_rescheduling)
        for _ in range(5):
            await asyncio.sleep(0)
        if holder[0] is not None:
            holder[0].cancel()
        assert runs == 3

    talyn.run(main())


def test_bug459_hook_exception_routed_and_next_hook_runs():
    """BUG-459: a hook raising a normal Python exception must clear the thread
    state, route via call_exception_handler, and let subsequent hooks run cleanly."""
    for hook_type in (0, 1, 2):
        loop = talyn.Loop()
        try:
            errors = []
            events = []
            handles = {}

            def exc_handler(l, context):
                errors.append(context)

            loop.set_exception_handler(exc_handler)

            def failing_hook():
                events.append("h1")
                h1 = handles.pop("h1", None)
                if h1 is not None:
                    h1.cancel()
                raise ValueError(f"hook failure {hook_type}")

            def following_hook():
                events.append("h2")
                h2 = handles.pop("h2", None)
                if h2 is not None:
                    h2.cancel()
                loop.call_soon(loop.stop)

            handles["h1"] = loop._add_hook(hook_type, failing_hook)
            handles["h2"] = loop._add_hook(hook_type, following_hook)

            # Ensure at least one poll cycle runs for check hooks too.
            loop.call_later(0.005, lambda_free_noop)
            loop.run_forever()

            assert events == ["h1", "h2"]
            assert len(errors) == 1
            assert isinstance(errors[0].get("exception"), ValueError)
            assert f"hook failure {hook_type}" in str(errors[0]["exception"])
        finally:
            loop.close()


def lambda_free_noop():
    pass


def test_bug459_lone_prepare_hook_exception_does_not_abort_or_stall():
    """BUG-459: a lone prepare hook raising ValueError right before poll must
    route to call_exception_handler rather than stalling and aborting run_forever."""
    loop = talyn.Loop()
    try:
        errors = []
        holder = [None]

        def exc_handler(l, context):
            errors.append(context)

        loop.set_exception_handler(exc_handler)

        def prepare_boom():
            if holder[0] is not None:
                holder[0].cancel()
                holder[0] = None
            raise ValueError("lone prepare boom")

        holder[0] = loop._add_hook(0, prepare_boom)
        loop.call_later(0.01, loop.stop)
        loop.run_forever()

        assert len(errors) == 1
        assert isinstance(errors[0].get("exception"), ValueError)
    finally:
        loop.close()


def test_bug459_hook_fatal_exceptions_propagate():
    """BUG-459: KeyboardInterrupt and SystemExit raised by a hook must propagate
    out of run_forever even when another hook follows."""
    import pytest

    for exc_cls in (KeyboardInterrupt, SystemExit):
        loop = talyn.Loop()
        try:
            after_called = []

            def fatal_hook():
                raise exc_cls("stop now")

            def after_hook():
                after_called.append(True)

            h1 = loop._add_hook(0, fatal_hook)
            h2 = loop._add_hook(0, after_hook)
            try:
                with pytest.raises(exc_cls):
                    loop.run_forever()
            finally:
                h1.cancel()
                h2.cancel()
            assert after_called == []
        finally:
            loop.close()
