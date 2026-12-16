"""BUG-378 regression tests.

StreamTransport lifecycle state machine:

- ``close_transports`` did not set ``is_closing``, so an EOF/I/O-error
  close left ``transport.is_closing()`` False and a later
  ``transport.close()`` ran the machinery a second time.
- ``close()`` followed by ``abort()`` invoked
  ``protocol.connection_lost`` twice (close_transports scheduled one
  via ``call_soon`` and ``abort()`` fired one synchronously).
- ``close()`` cancelled the in-flight write and notified
  ``connection_lost`` on the next tick while buffered writes were still
  pending — violating the asyncio contract that ``close()`` flushes
  buffered data before ``connection_lost``; the cancelled write left
  the buffered remainder permanently undrained.
"""

import pytest

import talyn

talyn.install()

import asyncio

PAYLOAD = b"x" * (16 * 1024 * 1024)


class CountingLostProtocol(asyncio.Protocol):
    def __init__(self):
        self.lost_count = 0
        self.connected = asyncio.get_running_loop().create_future()

    def connection_made(self, transport):
        self.transport = transport
        if not self.connected.done():
            self.connected.set_result(None)

    def data_received(self, data):
        pass

    def connection_lost(self, exc):
        self.lost_count += 1


@pytest.mark.asyncio
async def test_bug378_connection_lost_called_exactly_once_close_then_abort():
    loop = asyncio.get_running_loop()
    server = await loop.create_server(CountingLostProtocol, "127.0.0.1", 0)
    addr = server.sockets[0].getsockname()

    transport, protocol = await loop.create_connection(
        CountingLostProtocol, addr[0], addr[1]
    )
    await protocol.connected
    transport.write(b"ping")
    transport.close()
    transport.abort()  # immediately after close(): must not double-notify

    deadline = loop.time() + 2.0
    while protocol.lost_count < 1 and loop.time() < deadline:
        await asyncio.sleep(0.02)
    await asyncio.sleep(0.1)  # let any stray second notification fire
    assert protocol.lost_count == 1, (
        f"protocol.connection_lost called {protocol.lost_count} times "
        "(close()+abort() double notification)"
    )

    await asyncio.sleep(0.05)
    transport.close()  # repeated close afterwards stays a no-op
    await asyncio.sleep(0.02)
    assert protocol.lost_count == 1
    server.close()


class ByteCounterProtocol(asyncio.Protocol):
    def __init__(self):
        self.received = bytearray()
        self.lost_at = None

    def connection_made(self, transport):
        self.transport = transport

    def data_received(self, data):
        self.received.extend(data)

    def connection_lost(self, exc):
        self.lost_at = len(self.received)


@pytest.mark.asyncio
async def test_bug378_close_flushes_buffered_writes_before_connection_lost():
    loop = asyncio.get_running_loop()
    counter = ByteCounterProtocol()

    def make_counter():
        return counter

    server = await loop.create_server(make_counter, "127.0.0.1", 0)
    addr = server.sockets[0].getsockname()

    transport, protocol = await loop.create_connection(
        CountingLostProtocol, addr[0], addr[1]
    )
    transport.write(PAYLOAD)  # large: one SQE in flight + buffered tail
    transport.close()  # immediately after the write

    deadline = loop.time() + 10.0
    while counter.lost_at is None and loop.time() < deadline:
        await asyncio.sleep(0.05)

    server.close()
    assert counter.received == PAYLOAD, (
        f"peer received {len(counter.received)}/{len(PAYLOAD)} bytes: "
        "close() cancelled the in-flight write and dropped buffered data"
    )
    assert protocol.lost_count == 1


@pytest.mark.asyncio
async def test_bug378_is_closing_true_after_peer_eof():
    loop = asyncio.get_running_loop()
    served = []

    def make_server_protocol():
        protocol = CountingLostProtocol()
        served.append(protocol)
        return protocol

    server = await loop.create_server(make_server_protocol, "127.0.0.1", 0)
    addr = server.sockets[0].getsockname()

    transport, protocol = await loop.create_connection(
        CountingLostProtocol, addr[0], addr[1]
    )
    await protocol.connected

    service = served[0] if served else None
    if service is not None:
        service.transport.abort()  # server side hangs up -> client sees EOF

    deadline = loop.time() + 5.0
    while loop.time() < deadline and not transport.is_closing():
        await asyncio.sleep(0.05)

    assert transport.is_closing(), (
        "transport.is_closing() stayed False after the peer closed the "
        "connection (EOF close path)"
    )
    server.close()


@pytest.mark.asyncio
async def test_bug378_eof_with_pending_writes_still_settles():
    # Peer EOF while a large write is still in flight/pending: pre-fix
    # close() cancelled the in-flight SQE and the cancelled completion
    # never resubmitted, so the write side stayed identified as open
    # forever (is_closing() False, connection_lost never reaching a
    # settled closed state). Post-fix close() lets the drain continue.
    loop = asyncio.get_running_loop()
    served = []

    def make_server_protocol():
        protocol = CountingLostProtocol()
        served.append(protocol)
        return protocol

    server = await loop.create_server(make_server_protocol, "127.0.0.1", 0)
    addr = server.sockets[0].getsockname()

    transport, protocol = await loop.create_connection(
        CountingLostProtocol, addr[0], addr[1]
    )
    await protocol.connected

    transport.write(PAYLOAD)
    await asyncio.sleep(0.01)  # let a write SQE enter flight

    service = served[0] if served else None
    if service is not None:
        service.transport.abort()  # the peer goes away mid-write

    deadline = loop.time() + 5.0
    while loop.time() < deadline and not transport.is_closing():
        await asyncio.sleep(0.05)

    assert transport.is_closing(), (
        "transport never settled after peer EOF with pending writes "
        "(cancelled in-flight write stranded the drain)"
    )
    server.close()


def test_bug439_gc_cycle_buffered_protocol_releases_buffer_once():
    import gc
    import socket
    import weakref

    release_events = []

    class TrackedBuffer:
        def __init__(self, size):
            self._data = bytearray(size)
            self.cycle = None

        def __buffer__(self, flags):
            return memoryview(self._data)

        def __release_buffer__(self, view):
            release_events.append(1)

    class CycleBufferedProtocol(asyncio.BufferedProtocol):
        def __init__(self, loop, ready_fut):
            self.loop = loop
            self.ready_fut = ready_fut
            self.transport = None

        def connection_made(self, transport):
            self.transport = transport

        def get_buffer(self, sizehint):
            buf = TrackedBuffer(max(sizehint, 64))
            buf.cycle = self
            if not self.ready_fut.done():
                self.loop.call_soon(self.ready_fut.set_result, buf)
            return buf

        def buffer_updated(self, nbytes):
            pass

        def connection_lost(self, exc):
            pass

    def run_and_drop():
        loop = talyn.Loop()
        ready = loop.create_future()
        s1, s2 = socket.socketpair()
        try:
            s1.setblocking(False)
            s2.setblocking(False)
            proto = CycleBufferedProtocol(loop, ready)

            def make_proto():
                return proto

            async def setup():
                transport, _ = await loop.create_connection(make_proto, sock=s1)
                buf = await ready
                return transport, buf

            transport, buf = loop.run_until_complete(setup())
            p_ref = weakref.ref(proto)
            b_ref = weakref.ref(buf)
            # Break external strong refs while the read SQE / protocol_buffer
            # is still populated; only the reference cycle keeps them alive.
            del transport, buf, proto, ready, setup
            return loop, p_ref, b_ref
        finally:
            s2.close()

    loop, p_ref, b_ref = run_and_drop()
    loop.close()
    del loop

    gc.collect()
    gc.collect()

    assert release_events == [1], (
        f"expected protocol_buffer to be released exactly once, got {release_events}"
    )
    assert p_ref() is None
    assert b_ref() is None


def test_bug466_buffered_protocol_empty_get_buffer_raises_runtime_error():
    """BUG-466: BufferedProtocol.get_buffer() returning an empty buffer — both
    non-null empty (bytearray()) and NULL-backed empty
    ((ctypes.c_ubyte * 0).from_address(0)) — must raise RuntimeError instead of
    panicking on buf.? or triggering a spurious 0-byte EOF."""
    import ctypes
    import socket

    import pytest

    def make_empty_bytearray():
        return bytearray()

    def make_null_backed_empty():
        return (ctypes.c_ubyte * 0).from_address(0)

    for make_empty in (make_empty_bytearray, make_null_backed_empty):
        # 1. Empty buffer on initial read fails create_connection cleanly.
        async def test_initial():
            loop = asyncio.get_running_loop()
            s1, s2 = socket.socketpair()
            try:
                s1.setblocking(False)
                s2.setblocking(False)

                class InitialEmptyProto(asyncio.BufferedProtocol):
                    def get_buffer(self, sizehint):
                        return make_empty()

                    def buffer_updated(self, nbytes):
                        pass

                with pytest.raises(
                    RuntimeError, match=r"get_buffer\(\) returned an empty buffer"
                ):
                    await loop.create_connection(InitialEmptyProto, sock=s1)
            finally:
                s1.close()
                s2.close()

        talyn.run(test_initial())

        # 2. Empty buffer on second get_buffer (after data) must NOT fire
        # eof_received; it must fail with RuntimeError to connection_lost and
        # call_exception_handler.
        async def test_rearm():
            loop = asyncio.get_running_loop()
            s1, s2 = socket.socketpair()
            errors = []
            lost_fut = loop.create_future()
            eof_called = []
            received = []

            def exc_handler(_loop, ctx):
                errors.append(ctx.get("exception"))

            loop.set_exception_handler(exc_handler)

            try:
                s1.setblocking(False)
                s2.setblocking(False)

                class SecondEmptyProto(asyncio.BufferedProtocol):
                    def __init__(self):
                        self.calls = 0
                        self.buf = bytearray(64)

                    def get_buffer(self, sizehint):
                        self.calls += 1
                        if self.calls == 1:
                            return self.buf
                        return make_empty()

                    def buffer_updated(self, nbytes):
                        received.append(bytes(self.buf[:nbytes]))

                    def eof_received(self):
                        eof_called.append(True)
                        return False

                    def connection_lost(self, exc):
                        if not lost_fut.done():
                            lost_fut.set_result(exc)

                transport, _ = await loop.create_connection(SecondEmptyProto, sock=s1)
                s2.sendall(b"hello")
                lost_exc = await asyncio.wait_for(lost_fut, timeout=2.0)

                assert received == [b"hello"]
                assert eof_called == []
                assert isinstance(lost_exc, RuntimeError)
                assert "get_buffer() returned an empty buffer" in str(lost_exc)
                assert any(
                    isinstance(e, RuntimeError)
                    and "get_buffer() returned an empty buffer" in str(e)
                    for e in errors
                )
                transport.close()
            finally:
                s2.close()

        talyn.run(test_rearm())

        # 3. Empty buffer during resume_reading() raises RuntimeError and
        # leaves is_reading() == False.
        async def test_resume():
            loop = asyncio.get_running_loop()
            s1, s2 = socket.socketpair()
            try:
                s1.setblocking(False)
                s2.setblocking(False)

                class ResumeEmptyProto(asyncio.BufferedProtocol):
                    def __init__(self):
                        self.return_empty = False
                        self.buf = bytearray(64)

                    def get_buffer(self, sizehint):
                        if self.return_empty:
                            return make_empty()
                        return self.buf

                    def buffer_updated(self, nbytes):
                        pass

                proto = ResumeEmptyProto()

                def factory():
                    return proto

                transport, _ = await loop.create_connection(factory, sock=s1)
                transport.pause_reading()
                # Let the cancel CQE clear blocking_task_id
                await asyncio.sleep(0.02)
                proto.return_empty = True
                with pytest.raises(
                    RuntimeError, match=r"get_buffer\(\) returned an empty buffer"
                ):
                    transport.resume_reading()
                assert transport.is_reading() is False
                transport.close()
            finally:
                s2.close()

        talyn.run(test_resume())
