import asyncio

import pytest

import talyn
from talyn.loop import _subprocess_popens


class SubprocessProtocolStub(asyncio.SubprocessProtocol):
    def __init__(self) -> None:
        loop = asyncio.get_running_loop()
        self.connected = loop.create_future()
        self.exited = loop.create_future()
        self.closed = loop.create_future()
        self.exit_code: int | None = None

    def connection_made(self, transport: asyncio.BaseTransport) -> None:
        self.transport = transport
        self.connected.set_result(None)

    def pipe_data_received(self, fd: int, data: bytes) -> None:
        pass

    def process_exited(self) -> None:
        self.exit_code = self.transport.get_returncode()
        self.exited.set_result(None)

    def connection_lost(self, exc: BaseException | None) -> None:
        self.closed.set_result(None)


def test_subprocess_exec_basic() -> None:
    async def main() -> None:
        loop = asyncio.get_running_loop()
        transport, protocol = await loop.subprocess_exec(
            SubprocessProtocolStub, "/usr/bin/true"
        )
        assert transport.get_pid() > 0
        await protocol.exited
        assert protocol.exit_code == 0
        await protocol.closed

    talyn.run(main())


def test_subprocess_exec_sleep() -> None:
    async def main() -> None:
        loop = asyncio.get_running_loop()
        transport, protocol = await loop.subprocess_exec(
            SubprocessProtocolStub, "/usr/bin/sleep", "0.1"
        )
        await protocol.exited
        assert protocol.exit_code == 0
        transport.close()

    talyn.run(main())


def test_subprocess_get_pid() -> None:
    async def main() -> None:
        loop = asyncio.get_running_loop()
        transport, protocol = await loop.subprocess_exec(
            SubprocessProtocolStub, "/usr/bin/true"
        )
        pid = transport.get_pid()
        assert isinstance(pid, int)
        assert pid > 0
        transport.close()

    talyn.run(main())


def test_subprocess_kill() -> None:
    async def main() -> None:
        loop = asyncio.get_running_loop()
        transport, protocol = await loop.subprocess_exec(
            SubprocessProtocolStub, "/usr/bin/sleep", "10"
        )
        transport.kill()
        await protocol.exited
        assert protocol.exit_code is not None
        assert protocol.exit_code < 0  # negative = killed by signal
        transport.close()

    talyn.run(main())


def test_subprocess_terminate() -> None:
    async def main() -> None:
        loop = asyncio.get_running_loop()
        transport, protocol = await loop.subprocess_exec(
            SubprocessProtocolStub, "/usr/bin/sleep", "10"
        )
        transport.terminate()
        await protocol.exited
        assert protocol.exit_code is not None
        transport.close()

    talyn.run(main())


def test_subprocess_send_signal() -> None:
    async def main() -> None:
        loop = asyncio.get_running_loop()
        transport, protocol = await loop.subprocess_exec(
            SubprocessProtocolStub, "/usr/bin/sleep", "10"
        )
        import signal

        transport.send_signal(signal.SIGTERM)
        await protocol.exited
        assert protocol.exit_code is not None
        transport.close()

    talyn.run(main())


def test_subprocess_returncode_none_before_exit() -> None:
    async def main() -> None:
        loop = asyncio.get_running_loop()
        transport, protocol = await loop.subprocess_exec(
            SubprocessProtocolStub, "/usr/bin/sleep", "5"
        )
        assert transport.get_returncode() is None
        transport.kill()
        await protocol.exited
        transport.close()

    talyn.run(main())


def test_subprocess_missing_factory() -> None:
    async def main() -> None:
        loop = asyncio.get_running_loop()
        with pytest.raises((ValueError, TypeError)):
            await loop.subprocess_exec(None, "/usr/bin/true")

    talyn.run(main())


def test_subprocess_popen_cleaned_on_success() -> None:
    async def main() -> None:
        loop = asyncio.get_running_loop()
        transport, protocol = await loop.subprocess_exec(
            SubprocessProtocolStub, "/usr/bin/true"
        )
        pid = transport.get_pid()
        # Must be cleaned from global dict immediately
        assert pid not in _subprocess_popens, (
            f"Popen for pid {pid} leaked in _subprocess_popens"
        )
        # Must be kept alive on the transport so Popen.__del__ doesn't
        # reap the child before the transport does
        assert hasattr(transport, "_popen"), "Popen not attached to transport"
        assert transport._popen.pid == pid, "Wrong Popen attached to transport"
        await protocol.exited
        assert protocol.exit_code == 0
        transport.close()

    talyn.run(main())


def test_subprocess_get_extra_info_default() -> None:
    """BUG-320: get_extra_info must return the caller-provided default
    (keyword or second positional) for unknown keys instead of an
    unconditional None, and still serve the known keys."""

    async def main() -> None:
        loop = asyncio.get_running_loop()
        transport, protocol = await loop.subprocess_exec(
            SubprocessProtocolStub, "/usr/bin/true"
        )
        try:
            assert transport.get_extra_info("unknown-key") is None
            assert transport.get_extra_info("unknown-key", 42) == 42
            assert transport.get_extra_info("unknown-key", default=42) == 42
            assert transport.get_extra_info("pid", default=0) == transport.get_pid()
        finally:
            transport.close()

    talyn.run(main())


def test_subprocess_exec_pid_out_of_range_raises() -> None:
    """BUG-324: an out-of-range or non-positive pid must raise ValueError
    instead of panicking (Debug/ReleaseSafe) or silently truncating
    (ReleaseFast). Exercised against the native method directly - the
    Python wrapper always passes a real popen.pid."""
    from talyn.loop import _Loop

    async def main() -> None:
        loop = asyncio.get_running_loop()
        with pytest.raises(ValueError, match="out of range"):
            await _Loop.subprocess_exec(
                loop, SubprocessProtocolStub, "/bin/true", pid=2**40
            )
        with pytest.raises(ValueError, match="positive"):
            await _Loop.subprocess_exec(
                loop, SubprocessProtocolStub, "/bin/true", pid=-1
            )

    talyn.run(main())


def test_bug366_pidfd_closed_on_loop_close() -> None:
    """BUG-366: spawning a subprocess and letting the loop close before
    the child exits must not leak the exit watcher's pidfd.

    The teardown cancels the pending WatchReadable op; pre-fix,
    ``pidfd_exit_callback`` took the cancelled branch and returned
    without closing the pidfd, ``cleanup_pidfd`` only decref'd the
    transport, and ``subprocess_dealloc`` never closed it either — six
    spawns left six stray descriptors in the process table.

    The count is taken over ``anon_inode:[pidfd]`` descriptors directly
    (a plain fd count would also pick up the abandoned transport's
    child pipes, which are outside this bug's scope).
    """
    import os

    def pidfd_count() -> int:
        count = 0
        with os.scandir("/proc/self/fd") as entries:
            for entry in entries:
                try:
                    if "pidfd" in os.readlink(entry.path):
                        count += 1
                except OSError:
                    pass
        return count

    for _ in range(6):
        async def main() -> SubprocessProtocolStub:
            loop = asyncio.get_running_loop()
            transport, protocol = await loop.subprocess_exec(
                SubprocessProtocolStub, "/usr/bin/sleep", "5"
            )
            # Abandon the transport: the child never exits inside the
            # run, so the exit watcher is torn down with the loop.
            _ = protocol
            return transport

        talyn.run(main())

    leaked = pidfd_count()
    assert leaked == 0, (
        f"subprocess pidfds leaked on loop close: {leaked} stray descriptors"
    )


def test_bug471_factory_error_propagates_without_spawning(tmp_path) -> None:
    """BUG-471: a failing protocol_factory or one returning None must fail
    after a single invocation without spawning the child process."""
    import sys

    marker = tmp_path / "should_not_exist"

    async def main() -> None:
        loop = asyncio.get_running_loop()

        calls = [0]

        def failing_factory():
            calls[0] += 1
            raise ValueError("factory boom")

        with pytest.raises(ValueError, match="factory boom"):
            await loop.subprocess_exec(
                failing_factory,
                sys.executable,
                "-c",
                f"open({str(marker)!r}, 'w').write('spawned')",
            )
        assert calls == [1]
        assert not marker.exists()

        none_calls = [0]

        def none_factory():
            none_calls[0] += 1
            return None

        with pytest.raises(AttributeError):
            await loop.subprocess_exec(
                none_factory,
                sys.executable,
                "-c",
                f"open({str(marker)!r}, 'w').write('spawned')",
            )
        assert none_calls == [1]
        assert not marker.exists()

    talyn.run(main())


def test_bug471_subprocess_exec_returns_user_protocol_not_wrapper() -> None:
    """BUG-471: subprocess_exec must invoke protocol_factory once and return
    the actual user protocol instance, not the internal _ProtocolWrapper."""

    async def main() -> None:
        loop = asyncio.get_running_loop()
        calls = [0]
        created = []

        def factory():
            calls[0] += 1
            proto = SubprocessProtocolStub()
            created.append(proto)
            return proto

        transport, protocol = await loop.subprocess_exec(factory, "/usr/bin/true")
        assert calls == [1]
        assert protocol is created[0]
        assert type(protocol) is SubprocessProtocolStub
        await protocol.exited
        assert protocol.exit_code == 0
        await protocol.closed
        transport.close()

    talyn.run(main())


def test_bug472_subprocess_transport_is_closing_and_close_notifies_waiters() -> None:
    """BUG-472: SubprocessTransport must implement is_closing(), and close()
    must close all pipe transports, terminate/reap a running child, deliver
    connection_lost(None) once, and unblock proc.wait() and stdin.wait_closed()."""
    import sys

    async def main() -> None:
        loop = asyncio.get_running_loop()

        # 1. Low-level subprocess_exec: is_closing() works and close() on a
        #    running child kills, reaps, and delivers connection_lost once.
        transport, protocol = await loop.subprocess_exec(
            SubprocessProtocolStub, "/usr/bin/sleep", "30"
        )
        assert transport.is_closing() is False
        transport.close()
        assert transport.is_closing() is True
        await asyncio.wait_for(protocol.closed, timeout=3.0)
        assert transport.get_returncode() is not None
        assert transport.get_returncode() < 0
        # Idempotent second close must not re-fire connection_lost.
        transport.close()

        # 2. High-level create_subprocess_exec: close() unblocks both
        #    proc.wait() and proc.stdin.wait_closed().
        proc = await asyncio.create_subprocess_exec(
            sys.executable,
            "-c",
            "import time; time.sleep(30)",
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        assert proc._transport.is_closing() is False
        proc._transport.close()
        assert proc._transport.is_closing() is True
        rc = await asyncio.wait_for(proc.wait(), timeout=3.0)
        assert rc < 0
        await asyncio.wait_for(proc.stdin.wait_closed(), timeout=3.0)

    talyn.run(main())


def test_bug503_cancelled_pidfd_callback_notifies_connection_lost() -> None:
    """BUG-503: a cancelled pidfd watcher (loop close while child still runs)
    must still deliver connection_lost once instead of silently closing the
    pidfd."""
    import os
    import signal
    from talyn import Loop

    loop = Loop()
    transport = None
    pid = None
    try:
        transport, protocol = loop.run_until_complete(
            loop.subprocess_exec(SubprocessProtocolStub, "/usr/bin/sleep", "5")
        )
        pid = transport.get_pid()
        assert not protocol.closed.done()
        loop.close()
        assert protocol.closed.done()
        assert protocol.closed.result() is None
        # BUG-503 follow-up: cancellation must kill/reap the running child and
        # deliver its real exit status, not orphan it or fabricate -1.
        assert protocol.exit_code == -9
        with pytest.raises(ProcessLookupError):
            os.kill(pid, 0)
    finally:
        if not loop.is_closed():
            loop.close()
        if transport is not None and pid is not None:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            try:
                transport._popen.wait(timeout=2.0)
            except Exception:
                pass


def test_bug482_read_pipe_pause_reading_close_and_oserror() -> None:
    """BUG-482: _ReadPipeTransport must stay paused across reads, close its
    underlying Popen file on close(), and propagate OSError (not None) to
    pipe_connection_lost."""
    import os
    import sys

    async def main() -> None:
        loop = asyncio.get_running_loop()

        # 1. pause_reading() during pipe_data_received must stop re-arming;
        #    resume_reading() restarts delivery; close() closes popen.stdout.
        chunks = []
        first_chunk = loop.create_future()
        eof_exc = loop.create_future()

        class PausingProto(asyncio.SubprocessProtocol):
            def __init__(self):
                self.transport = None
                self.paused_once = False

            def connection_made(self, transport):
                self.transport = transport

            def pipe_data_received(self, fd, data):
                if fd == 1:
                    chunks.append(data)
                    if not self.paused_once:
                        self.paused_once = True
                        stdout_tr = self.transport.get_pipe_transport(1)
                        stdout_tr.pause_reading()
                        if not first_chunk.done():
                            first_chunk.set_result(stdout_tr)

            def pipe_connection_lost(self, fd, exc):
                if fd == 1 and not eof_exc.done():
                    eof_exc.set_result(exc)

        transport, proto = await loop.subprocess_exec(
            PausingProto,
            sys.executable,
            "-c",
            "import sys, time\n"
            "for i in range(5):\n"
            "    sys.stdout.buffer.write(f'chunk{i}\\n'.encode())\n"
            "    sys.stdout.buffer.flush()\n"
            "    time.sleep(0.03)\n",
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL,
        )
        # Wait for first chunk (which pauses reading via get_pipe_transport(1)).
        stdout_tr = await asyncio.wait_for(first_chunk, timeout=3.0)
        assert stdout_tr is transport.get_pipe_transport(1)
        assert stdout_tr.is_reading() is False
        count_while_paused = len(chunks)
        await asyncio.sleep(0.15)
        assert len(chunks) == count_while_paused

        stdout_tr.resume_reading()
        assert stdout_tr.is_reading() is True
        got_exc = await asyncio.wait_for(eof_exc, timeout=3.0)
        assert got_exc is None
        assert b"chunk4" in b"".join(chunks)
        assert transport._popen.stdout.closed is True
        transport.close()

        # 2. OSError on os.read must deliver OSError (not None) to
        #    pipe_connection_lost.
        err_fut = loop.create_future()

        class ErrProto(asyncio.SubprocessProtocol):
            def pipe_connection_lost(self, fd, exc):
                if fd == 1 and not err_fut.done():
                    err_fut.set_result(exc)

        tr2, _p2 = await loop.subprocess_exec(
            ErrProto,
            sys.executable,
            "-c",
            "import time; time.sleep(5)",
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL,
        )
        try:
            read_tr = tr2.get_pipe_transport(1)
            assert read_tr is not None
            # Close raw fd behind its back and trigger _on_readable -> EBADF OSError
            os.close(read_tr._fd)
            read_tr._on_readable()
            exc = await asyncio.wait_for(err_fut, timeout=2.0)
            assert isinstance(exc, OSError)
        finally:
            tr2.close()

    talyn.run(main())


def test_bug482_write_pipe_write_eof_concurrent_flush_and_drain() -> None:
    """BUG-482: _WritePipeTransport must support write_eof(), preserve
    concurrent writes appended while flush() is executing, and drain cleanly
    via run_in_executor without spawning unbounded threads."""
    import sys
    import threading

    async def main() -> None:
        loop = asyncio.get_running_loop()

        # 1. write_eof() flushes buffered bytes, closes stdin, and notifies
        #    wait_closed() without AttributeError.
        proc = await asyncio.create_subprocess_exec(
            sys.executable,
            "-c",
            "import sys; data = sys.stdin.buffer.read(); sys.stdout.buffer.write(data); sys.stdout.buffer.flush()",
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
        )
        assert proc.stdin.can_write_eof() is True
        proc.stdin.write(b"hello-via-write-eof")
        proc.stdin.write_eof()
        await asyncio.wait_for(proc.stdin.wait_closed(), timeout=3.0)
        out = await asyncio.wait_for(proc.stdout.read(), timeout=3.0)
        assert out == b"hello-via-write-eof"
        assert await asyncio.wait_for(proc.wait(), timeout=3.0) == 0

        # 2. Concurrent write() during blocking flush() must not lose bytes.
        proc2 = await asyncio.create_subprocess_exec(
            sys.executable,
            "-c",
            "import sys; data = sys.stdin.buffer.read(); sys.stdout.buffer.write(data); sys.stdout.buffer.flush()",
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
        )
        write_tr = proc2.stdin._transport
        orig_stdin = write_tr._popen.stdin
        entered_write = threading.Event()
        allow_finish = threading.Event()

        class SlowStdinProxy:
            def __init__(self, real):
                self._real = real
                self._first = True

            def write(self, data):
                if self._first:
                    self._first = False
                    entered_write.set()
                    allow_finish.wait(timeout=2.0)
                return self._real.write(data)

            def flush(self):
                return self._real.flush()

            def close(self):
                return self._real.close()

            @property
            def closed(self):
                return self._real.closed

        write_tr._popen.stdin = SlowStdinProxy(orig_stdin)
        write_tr.write(b"PART1_")
        drain_task = asyncio.create_task(proc2.stdin.drain())
        # Wait until worker thread is inside SlowStdinProxy.write(b"PART1_")
        while not entered_write.is_set():
            await asyncio.sleep(0.005)
        # Append PART2_ concurrently while flush() is mid-write!
        write_tr.write(b"PART2_")
        allow_finish.set()
        await asyncio.wait_for(drain_task, timeout=3.0)

        proc2.stdin.write_eof()
        await asyncio.wait_for(proc2.stdin.wait_closed(), timeout=3.0)
        out2 = await asyncio.wait_for(proc2.stdout.read(), timeout=3.0)
        assert out2 == b"PART1_PART2_"
        assert await asyncio.wait_for(proc2.wait(), timeout=3.0) == 0

    talyn.run(main())


def test_bug500_inflight_flush_blocks_drain_and_defers_write_eof() -> None:
    """BUG-500: while flush() is blocked in stdin.write(), the in-flight chunk
    must remain visible to get_write_buffer_size()/drain(), and write_eof()
    must defer closing stdin until the worker finishes writing."""
    import sys
    import threading

    async def main() -> None:
        loop = asyncio.get_running_loop()
        proc = await asyncio.create_subprocess_exec(
            sys.executable,
            "-c",
            "import sys; data = sys.stdin.buffer.read(); sys.stdout.buffer.write(data); sys.stdout.buffer.flush()",
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
        )
        write_tr = proc.stdin._transport
        orig_stdin = write_tr._popen.stdin
        entered_write = threading.Event()
        allow_finish = threading.Event()

        class SlowStdinProxy:
            def __init__(self, real):
                self._real = real
                self._first = True

            def write(self, data):
                if self._first:
                    self._first = False
                    entered_write.set()
                    allow_finish.wait(timeout=3.0)
                return self._real.write(data)

            def flush(self):
                return self._real.flush()

            def close(self):
                return self._real.close()

            @property
            def closed(self):
                return self._real.closed

        write_tr._popen.stdin = SlowStdinProxy(orig_stdin)
        try:
            write_tr.write(b"CHUNK")
            drain1 = asyncio.create_task(proc.stdin.drain())
            while not entered_write.is_set():
                await asyncio.sleep(0.005)
            assert write_tr.get_write_buffer_size() == len(b"CHUNK")

            # A second drain must not observe an empty buffer while the first
            # flush's chunk is still blocked in write().
            drain2 = asyncio.create_task(proc.stdin.drain())
            await asyncio.sleep(0.02)
            assert not drain2.done(), (
                "drain() returned while the in-flight chunk was still unwritten"
            )

            # write_eof() must not close stdin under the blocked writer.
            write_tr.write_eof()
            assert write_tr._popen.stdin.closed is False
            assert not drain2.done()

            allow_finish.set()
            await asyncio.wait_for(asyncio.gather(drain1, drain2), timeout=3.0)
            await asyncio.wait_for(proc.stdin.wait_closed(), timeout=3.0)
            out = await asyncio.wait_for(proc.stdout.read(), timeout=3.0)
            assert out == b"CHUNK"
            assert await asyncio.wait_for(proc.wait(), timeout=3.0) == 0
        finally:
            allow_finish.set()
            if proc.returncode is None:
                proc.kill()
                await proc.wait()

    talyn.run(main())


def test_bug473_stream_protocol_no_duplicate_pipe_transports_and_unified_cache() -> None:
    """BUG-473: SubprocessStreamProtocol with stdin=None must not create
    duplicate pipe transports, and plain SubprocessProtocol must share one
    unified pipe cache between get_pipe_transport() and close()."""
    import sys

    async def main() -> None:
        loop = asyncio.get_running_loop()

        # 1. SubprocessStreamProtocol with stdin=None, stdout=PIPE, stderr=PIPE:
        #    Must not fall through into duplicate pipe transport creation.
        def make_stream_proto():
            return asyncio.subprocess.SubprocessStreamProtocol(limit=65536, loop=loop)

        tr, proto = await loop.subprocess_exec(
            make_stream_proto,
            sys.executable,
            "-c",
            "import sys, time\n"
            "for i in range(4):\n"
            "    sys.stdout.buffer.write(f'o{i}\\n'.encode())\n"
            "    sys.stdout.buffer.flush()\n"
            "    sys.stderr.buffer.write(f'e{i}\\n'.encode())\n"
            "    sys.stderr.buffer.flush()\n"
            "    time.sleep(0.02)\n",
            stdin=None,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        assert not hasattr(tr, "_proto_pipe_transports")
        assert not hasattr(tr, "_pipe_transports")
        assert tr.get_pipe_transport(0) is None
        stdout_tr = tr.get_pipe_transport(1)
        stderr_tr = tr.get_pipe_transport(2)
        assert stdout_tr is not None
        assert stderr_tr is not None
        assert stdout_tr is proto.stdout._transport
        assert stderr_tr is proto.stderr._transport
        assert list(sorted(tr._pipes.keys())) == [1, 2]

        # Pausing stdout_tr (the single transport) actually pauses reading.
        line0 = await asyncio.wait_for(proto.stdout.readline(), timeout=3.0)
        assert line0 == b"o0\n"
        stdout_tr.pause_reading()
        assert stdout_tr.is_reading() is False
        stdout_tr.resume_reading()
        assert stdout_tr.is_reading() is True

        rest_out = await asyncio.wait_for(proto.stdout.read(), timeout=3.0)
        rest_err = await asyncio.wait_for(proto.stderr.read(), timeout=3.0)
        assert rest_out == b"o1\no2\no3\n"
        assert rest_err == b"e0\ne1\ne2\ne3\n"
        tr.close()
        assert stdout_tr.is_closing() is True
        assert stderr_tr.is_closing() is True

        # 2. Plain SubprocessProtocol: get_pipe_transport returns the exact
        #    same cached transport driving pipe_data_received, and close()
        #    closes all cached transports.
        got_chunks: list[bytes] = []
        done_fut = loop.create_future()

        class PlainProto(asyncio.SubprocessProtocol):
            def pipe_data_received(self, fd, data):
                if fd == 1:
                    got_chunks.append(data)

            def pipe_connection_lost(self, fd, exc):
                if fd == 1 and not done_fut.done():
                    done_fut.set_result(exc)

        tr2, _proto2 = await loop.subprocess_exec(
            PlainProto,
            sys.executable,
            "-c",
            "import sys; sys.stdout.buffer.write(b'ok'); sys.stdout.buffer.flush()",
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL,
        )
        assert not hasattr(tr2, "_proto_pipe_transports")
        p0 = tr2.get_pipe_transport(0)
        p1 = tr2.get_pipe_transport(1)
        assert p0 is not None and p1 is not None
        assert tr2.get_pipe_transport(0) is p0
        assert tr2.get_pipe_transport(1) is p1
        await asyncio.wait_for(done_fut, timeout=3.0)
        assert b"".join(got_chunks) == b"ok"
        tr2.close()
        assert p0.is_closing() is True
        assert p1.is_closing() is True

    talyn.run(main())


def test_bug507_plain_subprocess_protocol_with_stdin_attr_gets_pipe_defaults() -> None:
    """BUG-507: stream-protocol classification must use the same type check in
    defaults selection and connection_made; a plain SubprocessProtocol with a
    stdin attribute still gets PIPE defaults for stdout/stderr."""
    import sys

    class PlainWithStdinAttr(SubprocessProtocolStub):
        def __init__(self) -> None:
            super().__init__()
            self.stdin = "application metadata"

    async def main() -> None:
        loop = asyncio.get_running_loop()
        transport, protocol = await loop.subprocess_exec(
            PlainWithStdinAttr,
            sys.executable,
            "-c",
            "import sys; sys.stdout.write('out'); sys.stdout.flush(); "
            "sys.stderr.write('err'); sys.stderr.flush()",
        )
        try:
            assert transport.get_pipe_transport(1) is not None
            assert transport.get_pipe_transport(2) is not None
            await asyncio.wait_for(protocol.exited, timeout=3.0)
            await asyncio.wait_for(protocol.closed, timeout=3.0)
        finally:
            transport.close()

    talyn.run(main())


def test_bug496_pipe_bridges_single_connection_lost_and_pause_writing() -> None:
    """BUG-496: When connect_read_pipe/connect_write_pipe are mocked or
    implemented, _ReadBridge must not double-deliver pipe_connection_lost on
    eof_received + connection_lost, and _WriteBridge must expose a proper
    pause_writing() method instead of calling pause_writing() inside
    connection_lost()."""
    import sys
    from unittest.mock import MagicMock

    async def main() -> None:
        loop = asyncio.get_running_loop()
        captured_read: list[asyncio.BaseProtocol] = []
        captured_write: list[asyncio.BaseProtocol] = []
        events: list[tuple] = []

        class FakeStreamProto(asyncio.subprocess.SubprocessStreamProtocol):
            def __init__(self) -> None:
                self.stdin = object()

            def connection_made(self, transport):
                self._transport = transport

            def pipe_data_received(self, fd, data):
                events.append(("data", fd, data))

            def pipe_connection_lost(self, fd, exc):
                events.append(("lost", fd, exc))

            def pause_writing(self):
                events.append(("pause_writing",))

            def resume_writing(self):
                events.append(("resume_writing",))

        async def fake_connect_write_pipe(protocol_factory, pipe):
            p = protocol_factory()
            tr = MagicMock()
            p.connection_made(tr)
            captured_write.append(p)
            return tr, p

        async def fake_connect_read_pipe(protocol_factory, pipe):
            p = protocol_factory()
            tr = MagicMock()
            captured_read.append(p)
            return tr, p

        orig_write = loop.connect_write_pipe
        orig_read = loop.connect_read_pipe
        loop.connect_write_pipe = fake_connect_write_pipe  # type: ignore[method-assign]
        loop.connect_read_pipe = fake_connect_read_pipe  # type: ignore[method-assign]
        try:
            tr, _proto = await loop.subprocess_exec(
                FakeStreamProto,
                sys.executable,
                "-c",
                "pass",
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.DEVNULL,
            )
            try:
                assert len(captured_write) == 1
                assert len(captured_read) == 1
                wb = captured_write[0]
                rb = captured_read[0]

                # _ReadBridge: eof_received returns False and does not call
                # pipe_connection_lost; connection_lost delivers once.
                rb.data_received(b"hi")
                assert rb.eof_received() is False
                rb.connection_lost(None)
                rb.connection_lost(None)

                # _WriteBridge: pause_writing / resume_writing are distinct
                # flow-control callbacks; connection_lost must NOT call
                # pause_writing().
                wb.pause_writing()
                wb.resume_writing()
                wb.connection_lost(None)
                wb.connection_lost(None)

                assert events == [
                    ("data", 1, b"hi"),
                    ("lost", 1, None),
                    ("pause_writing",),
                    ("resume_writing",),
                    ("lost", 0, None),
                ]
            finally:
                tr.close()
        finally:
            loop.connect_write_pipe = orig_write  # type: ignore[method-assign]
            loop.connect_read_pipe = orig_read  # type: ignore[method-assign]

    talyn.run(main())
