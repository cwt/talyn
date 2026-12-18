"""BUG-375 regression tests.

SSL transport data-loss bugs in talyn/loop.py:

- ``_SSLTransportWrapper.write`` dropped application plaintext on
  ``SSLWantReadError`` / ``SSLWantWriteError`` (TLS 1.3
  post-handshake traffic) and ignored the partial-write return of
  ``_sslobj.write``.
- ``_flush_write_buffer`` (and the ``SP`` state machines in
  ``_create_ssl_connection``) wrote ciphertext straight into the
  socket with ``os.write()`` when the raw transport was paused: the
  tail was lost on ``BlockingIOError`` (truncated TLS records —
  peer-side ``BAD_RECORD_MAC``) and the raw syscalls interleaved with
  queued ``io_uring`` writes.
- ``resume_writing()`` did not drain the wrapper's stranded plaintext
  write buffer.
- a failed handshake raised out of ``await waiter`` (``ssl.SSLError``
  or cancellation) without closing the raw transport when
  ``ssl_handshake_timeout`` was configured — the error path only
  closed the transport when the timeout itself fired.
"""

import ssl
import time

import pytest

import talyn

talyn.install()

import asyncio

from talyn.loop import _SSLTransportWrapper

pytestmark = pytest.mark.filterwarnings("ignore::DeprecationWarning")


class _FakeSSLObj:
    """Scriptable stand-in for ssl.SSLSocket/MemoryBIO outputs."""

    def __init__(self, outcomes):
        self._outcomes = list(outcomes)
        self.consumed = []

    def write(self, data):
        self.consumed.append(bytes(data))
        if not self._outcomes:
            return len(data)
        outcome = self._outcomes.pop(0)
        if isinstance(outcome, BaseException):
            raise outcome
        return outcome


class _FakeSSP:
    def __init__(self, outcomes):
        self._ssl_writing_paused = False
        self._write_wants_read = False
        self._write_wants_write = False
        self._sslobj = _FakeSSLObj(outcomes)
        self.flushed = 0

    def _f(self):
        self.flushed += 1


class _PausedRawTransport:
    """Raw transport whose write() raises the paused error.

    ``get_extra_info`` raises so that any surviving os.write() bypass
    (the pre-fix fallback) fails loudly instead of silently losing the
    tail bytes.
    """

    def write(self, data):
        raise RuntimeError("Writing operations are paused")

    def get_extra_info(self, name, default=None):
        raise AttributeError("no sockets behind a paused fake transport")

    def close(self):
        pass


def test_bug375_write_buffers_plaintext_on_sslwant_read():
    ssp = _FakeSSP([ssl.SSLWantReadError()])
    wrapper = _SSLTransportWrapper(ssp, object(), ssl)

    wrapper.write(b"payload")

    assert ssp._sslobj.consumed == [b"payload"]
    # Pre-fix the want-path DROPPED the plaintext: the buffer stayed empty.
    assert wrapper._write_buffer == [memoryview(b"payload")]
    assert ssp.flushed == 1


def test_bug375_write_buffers_plaintext_on_sslwant_write():
    ssp = _FakeSSP([ssl.SSLWantWriteError()])
    wrapper = _SSLTransportWrapper(ssp, object(), ssl)

    wrapper.write(b"payload")

    assert ssp._sslobj.consumed == [b"payload"]
    assert wrapper._write_buffer == [memoryview(b"payload")]


def test_bug375_write_buffers_unconsumed_partial_plaintext():
    ssp = _FakeSSP([5])  # only 5 of 10 bytes consumed by _sslobj.write
    wrapper = _SSLTransportWrapper(ssp, object(), ssl)

    wrapper.write(b"0123456789")

    assert ssp._sslobj.consumed == [b"0123456789"]
    # Pre-fix the return value was ignored: nothing was buffered.
    assert len(wrapper._write_buffer) == 1
    assert bytes(wrapper._write_buffer[0]) == b"56789"


def test_bug375_flush_requeues_cipher_when_raw_paused():
    ssp = _FakeSSP([])
    outgoing = ssl.MemoryBIO()
    ssp._outgoing = outgoing
    wrapper = _SSLTransportWrapper(ssp, _PausedRawTransport(), ssl)

    outgoing.write(b"cipher-record")
    wrapper._flush_write_buffer()

    # Pre-fix this was an os.write() bypass: either the tail was lost on
    # EAGAIN or (with no socket behind the fake) everything vanished.
    assert outgoing.read() == b"cipher-record"


def test_bug375_flush_write_buffer_requeues_partial_remainder():
    # First call consumes 3 of 6 bytes; the immediate retry of the
    # remainder then blocks (want-write) and must stop the drain with
    # the remainder requeued.
    ssp = _FakeSSP([3, ssl.SSLWantWriteError()])
    wrapper = _SSLTransportWrapper(ssp, object(), ssl)

    wrapper._write_buffer.append(b"abcdef")
    wrapper._flush_write_buffer()

    assert ssp._sslobj.consumed == [b"abcdef", b"def"]
    assert len(wrapper._write_buffer) == 1
    assert bytes(wrapper._write_buffer[0]) == b"def"
    assert ssp._write_wants_write is True


class _BareClientProtocol(asyncio.BaseProtocol):
    def connection_made(self, transport):
        pass

    def connection_lost(self, exc):
        pass


class _StallServerProtocol(asyncio.Protocol):
    """Plain server: accepts but never answers the TLS handshake."""

    def __init__(self):
        self.lost = False

    def connection_made(self, transport):
        self.transport = transport

    def connection_lost(self, exc):
        self.lost = True


class _EchoGarbageServerProtocol(asyncio.Protocol):
    """Plain server that mirrors the ClientHello back.

    The client's do_handshake() reads its own ClientHello as ServerHello
    and fails with an ssl.SSLError long before any handshake timeout.
    """

    def __init__(self):
        self.lost = False

    def connection_made(self, transport):
        self.transport = transport

    def data_received(self, data):
        self.transport.write(data)

    def connection_lost(self, exc):
        self.lost = True


def _make_bare_client():
    return _BareClientProtocol()


def _run_client_ssl_connect(server, host, port, handshake_timeout):
    client_ctx = ssl.create_default_context()
    client_ctx.check_hostname = False
    client_ctx.verify_mode = ssl.CERT_NONE
    return asyncio.get_running_loop().create_connection(
        _make_bare_client,
        host,
        port,
        ssl=client_ctx,
        ssl_handshake_timeout=handshake_timeout,
    )


async def _assert_raw_closed(served_protocols):
    # Post-fix the failed handshake closed the RAW client transport:
    # the server side must observe connection_lost. Pre-fix the raw
    # transport leaked and the socket stayed open forever.
    deadline = time.monotonic() + 2.0
    while time.monotonic() < deadline:
        if served_protocols and served_protocols[0].lost:
            return
        await asyncio.sleep(0.05)
    pytest.fail(
        "the server never saw the connection close: the failed "
        "handshake leaked the raw transport socket"
    )


@pytest.mark.asyncio
async def test_bug375_handshake_ssl_error_closes_raw_transport():
    served_protocols = []

    def make_echo_garbage():
        protocol = _EchoGarbageServerProtocol()
        served_protocols.append(protocol)
        return protocol

    loop = asyncio.get_running_loop()
    server = await loop.create_server(make_echo_garbage, "127.0.0.1", 0)
    host, port = server.sockets[0].getsockname()[:2]

    got = None
    try:
        # A long timeout so the branch is active but never fires: the
        # handshake fails fast on its own instead.
        await _run_client_ssl_connect(server, host, port, 5.0)
    except BaseException as exc:
        got = exc

    server.close()
    await asyncio.sleep(0)
    assert got is not None, "the mirrored-ClientHello handshake must fail"
    await _assert_raw_closed(served_protocols)


@pytest.mark.asyncio
async def test_bug375_handshake_cancel_closes_raw_transport():
    served_protocols = []

    def make_stall():
        protocol = _StallServerProtocol()
        served_protocols.append(protocol)
        return protocol

    loop = asyncio.get_running_loop()
    server = await loop.create_server(make_stall, "127.0.0.1", 0)
    host, port = server.sockets[0].getsockname()[:2]

    task = asyncio.ensure_future(_run_client_ssl_connect(server, host, port, 5.0))
    # Cancel mid-handshake (the server stalls, so the handshake is still
    # in progress).
    await asyncio.sleep(0.1)
    task.cancel()
    cancelled = False
    try:
        await task
    except asyncio.CancelledError:
        cancelled = True

    server.close()
    await asyncio.sleep(0)
    assert cancelled, "the cancelled handshake task must raise CancelledError"
    await _assert_raw_closed(served_protocols)


@pytest.mark.asyncio
async def test_bug467_tcp_peer_closes_before_tls_handshake_does_not_hang():
    """BUG-467: when a peer accepts TCP and immediately closes before TLS
    handshake completes, create_connection(..., ssl=ctx) with
    ssl_handshake_timeout=None must fail promptly and never call
    eof_received/connection_lost before connection_made."""

    class ImmediateCloseServer(asyncio.Protocol):
        def connection_made(self, transport):
            transport.close()

    events = []

    class RecordingClient(asyncio.Protocol):
        def connection_made(self, transport):
            events.append("connection_made")

        def eof_received(self):
            events.append("eof_received")
            return True

        def connection_lost(self, exc):
            events.append(("connection_lost", exc))

    loop = asyncio.get_running_loop()
    server = await loop.create_server(ImmediateCloseServer, "127.0.0.1", 0)
    host, port = server.sockets[0].getsockname()[:2]
    try:
        client_ctx = ssl.create_default_context()
        client_ctx.check_hostname = False
        client_ctx.verify_mode = ssl.CERT_NONE

        with pytest.raises(OSError):
            await asyncio.wait_for(
                loop.create_connection(
                    RecordingClient,
                    host,
                    port,
                    ssl=client_ctx,
                    ssl_handshake_timeout=None,
                ),
                timeout=2.0,
            )
        await asyncio.sleep(0.05)
        assert events == []
    finally:
        server.close()
        await server.wait_closed()


@pytest.mark.asyncio
async def test_bug467_unix_peer_closes_before_tls_handshake_does_not_hang(tmp_path):
    """BUG-467: same early peer-close behavior for create_unix_connection."""

    class ImmediateCloseServer(asyncio.Protocol):
        def connection_made(self, transport):
            transport.close()

    events = []

    class RecordingClient(asyncio.Protocol):
        def connection_made(self, transport):
            events.append("connection_made")

        def eof_received(self):
            events.append("eof_received")
            return True

        def connection_lost(self, exc):
            events.append(("connection_lost", exc))

    sock_path = str(tmp_path / "early_close.sock")
    loop = asyncio.get_running_loop()
    server = await loop.create_unix_server(ImmediateCloseServer, sock_path)
    try:
        client_ctx = ssl.create_default_context()
        client_ctx.check_hostname = False
        client_ctx.verify_mode = ssl.CERT_NONE

        with pytest.raises(OSError):
            await asyncio.wait_for(
                loop.create_unix_connection(
                    RecordingClient,
                    sock_path,
                    ssl=client_ctx,
                    ssl_handshake_timeout=None,
                ),
                timeout=2.0,
            )
        await asyncio.sleep(0.05)
        assert events == []
    finally:
        server.close()
        await server.wait_closed()


def test_bug468_write_preserves_fifo_order_with_pending_buffer():
    """BUG-468: subsequent write() calls when _write_buffer is non-empty (after
    WantRead, WantWrite, or partial write) must never bypass buffered plaintext."""
    # Case 1: WantRead queues FIRST; subsequent SECOND must not bypass FIRST.
    ssp = _FakeSSP([ssl.SSLWantReadError(), 5, 6])
    wrapper = _SSLTransportWrapper(ssp, object(), ssl)

    wrapper.write(b"FIRST")
    wrapper.write(b"SECOND")
    assert ssp._sslobj.consumed == [b"FIRST"]
    assert [bytes(c) for c in wrapper._write_buffer] == [b"FIRST", b"SECOND"]

    # When _write_wants_read clears and flush runs, FIRST is encrypted before SECOND.
    ssp._write_wants_read = False
    wrapper._flush_write_buffer()
    assert ssp._sslobj.consumed == [b"FIRST", b"FIRST", b"SECOND"]
    assert len(wrapper._write_buffer) == 0

    # Case 2: partial write leaves remainder "345"; next write("ABCDEF") must
    # drain "345" before "ABCDEF".
    ssp2 = _FakeSSP([2, 3, 6])
    wrapper2 = _SSLTransportWrapper(ssp2, object(), ssl)
    wrapper2.write(b"12345")
    assert [bytes(c) for c in wrapper2._write_buffer] == [b"345"]
    wrapper2.write(b"ABCDEF")
    assert ssp2._sslobj.consumed == [b"12345", b"345", b"ABCDEF"]
    assert len(wrapper2._write_buffer) == 0


def test_bug468_get_write_buffer_size_includes_plaintext_and_outgoing_bio():
    """BUG-468: get_write_buffer_size() must include _write_buffer and outgoing BIO."""

    class RawBuf:
        def __init__(self, size):
            self._size = size

        def get_write_buffer_size(self):
            return self._size

    ssp = _FakeSSP([ssl.SSLWantReadError()])
    outgoing = ssl.MemoryBIO()
    outgoing.write(b"cipher1234")  # 10 bytes
    ssp._outgoing = outgoing
    wrapper = _SSLTransportWrapper(ssp, RawBuf(7), ssl)
    wrapper.write(b"plain")  # 5 bytes buffered in _write_buffer

    assert wrapper.get_write_buffer_size() == 5 + 10 + 7


def test_bug506_ssl_handshake_timeout_default_and_exception_type():
    """BUG-506: _SSLProtocol defaults None handshake_timeout to 60s (used by
    all five TLS paths) and timeout failure raises ConnectionAbortedError."""
    from talyn.loop import _SSLProtocol

    default_proto = _SSLProtocol(
        None,
        ssl,
        sslobj=object(),
        incoming=None,
        outgoing=None,
        handshake_timeout=None,
    )
    assert default_proto._handshake_timeout == 60.0

    class DummyWaiter:
        def __init__(self):
            self.done_flag = False
            self.exc = None

        def done(self):
            return self.done_flag

        def set_exception(self, exc):
            self.exc = exc
            self.done_flag = True

    class DummyRaw:
        def __init__(self):
            self.closed = False

        def close(self):
            self.closed = True

    waiter = DummyWaiter()
    raw = DummyRaw()
    proto = _SSLProtocol(
        None,
        ssl,
        sslobj=object(),
        incoming=None,
        outgoing=None,
        waiter=waiter,
        handshake_timeout=0.1,
    )
    proto._raw_t = raw
    proto._on_handshake_timeout()
    assert isinstance(waiter.exc, ConnectionAbortedError)
    assert raw.closed is True


def test_bug505_write_eof_waits_for_buffered_plaintext_and_outgoing_ciphertext():
    """BUG-505: write_eof() must not send raw EOF while plaintext or ciphertext
    is still buffered; defer until flush/outgoing are empty."""

    class RecordingRaw:
        def __init__(self):
            self.paused = False
            self.writes = []
            self.eof_calls = 0

        def write(self, data):
            if self.paused:
                raise RuntimeError("Writing operations are paused")
            self.writes.append(bytes(data))

        def write_eof(self):
            self.eof_calls += 1

    # 1. Plaintext still buffered due to SSLWantRead: raw EOF must be deferred.
    ssp = _FakeSSP([ssl.SSLWantReadError(), ssl.SSLWantReadError()])
    raw = RecordingRaw()
    wrapper = _SSLTransportWrapper(ssp, raw, ssl)
    wrapper.write(b"payload")
    wrapper.write_eof()
    assert raw.eof_calls == 0
    assert [bytes(c) for c in wrapper._write_buffer] == [b"payload"]
    with pytest.raises(RuntimeError, match="after write_eof"):
        wrapper.write(b"late")

    # Once the read-side want clears and the buffer flushes, EOF is sent.
    ssp._write_wants_read = False
    wrapper._flush_write_buffer()
    wrapper._maybe_finish_write_eof()
    assert raw.eof_calls == 1
    assert [bytes(c) for c in wrapper._write_buffer] == []

    # 2. Ciphertext requeued in outgoing BIO while raw transport is paused:
    # raw EOF must wait until _f() drains the outgoing BIO.
    class OutgoingSSP(_FakeSSP):
        def __init__(self, raw_transport):
            super().__init__([])
            self._outgoing = ssl.MemoryBIO()
            self._raw = raw_transport

        def _f(self):
            self.flushed += 1
            data = self._outgoing.read()
            if not data:
                return
            try:
                self._raw.write(data)
            except RuntimeError as exc:
                if "Writing operations are paused" in str(exc):
                    self._outgoing.write(data)
                else:
                    raise

    raw2 = RecordingRaw()
    raw2.paused = True
    ssp2 = OutgoingSSP(raw2)
    wrapper2 = _SSLTransportWrapper(ssp2, raw2, ssl)
    ssp2._outgoing.write(b"cipher-record")
    wrapper2.write_eof()
    assert raw2.eof_calls == 0
    assert raw2.writes == []
    assert ssp2._outgoing.pending == len(b"cipher-record")

    raw2.paused = False
    wrapper2._maybe_finish_write_eof()
    assert raw2.writes == [b"cipher-record"]
    assert raw2.eof_calls == 1


def test_bug505_write_eof_protocol_retry_wiring_and_fatal_flush():
    """BUG-505 follow-up: write() after write_eof() is rejected, deferred EOF
    retries through _SSLProtocol.resume_writing()/_r(), and a fatal SSLError
    during the deferred flush is handled without raising RuntimeError out of
    resume_writing()."""
    from talyn.loop import _SSLProtocol

    class RecordingRaw:
        def __init__(self):
            self.writes = []
            self.eof_calls = 0
            self.closed = False

        def write(self, data):
            self.writes.append(bytes(data))

        def write_eof(self):
            self.eof_calls += 1

        def close(self):
            self.closed = True

    class AppProtocol:
        def __init__(self):
            self.resume_calls = 0

        def resume_writing(self):
            self.resume_calls += 1

    def make_proto(outcomes, raw):
        proto = _SSLProtocol(
            None,
            ssl,
            sslobj=_FakeSSLObj(outcomes),
            incoming=None,
            outgoing=None,
            handshake_timeout=0.1,
        )
        wrapper = _SSLTransportWrapper(proto, raw, ssl)
        proto._wrapper = wrapper
        proto._raw_t = raw
        proto._running = True
        proto._hs = True
        proto._app_connected = True
        proto._ap = AppProtocol()
        return proto, wrapper

    # 1. resume_writing() is the retry trigger that completes a deferred EOF.
    raw = RecordingRaw()
    proto, wrapper = make_proto(
        [ssl.SSLWantReadError(), ssl.SSLWantReadError(), 7], raw
    )
    wrapper.write(b"payload")
    wrapper.write_eof()
    assert raw.eof_calls == 0
    with pytest.raises(RuntimeError, match="after write_eof"):
        wrapper.write(b"late")

    proto.resume_writing()
    assert raw.eof_calls == 1
    assert proto._ap.resume_calls == 1

    # 2. _r() retry wiring also completes a deferred EOF.
    class ReadWantSSLObj(_FakeSSLObj):
        def read(self, _n):
            raise ssl.SSLWantReadError()

    raw_read = RecordingRaw()
    proto_read = _SSLProtocol(
        None,
        ssl,
        sslobj=ReadWantSSLObj([ssl.SSLWantReadError(), ssl.SSLWantReadError(), 7]),
        incoming=None,
        outgoing=None,
        handshake_timeout=0.1,
    )
    wrapper_read = _SSLTransportWrapper(proto_read, raw_read, ssl)
    proto_read._wrapper = wrapper_read
    proto_read._raw_t = raw_read
    proto_read._running = True
    proto_read._hs = True
    wrapper_read.write(b"payload")
    wrapper_read.write_eof()
    assert raw_read.eof_calls == 0
    proto_read._r()
    assert raw_read.eof_calls == 1

    # 3. A fatal SSLError during the deferred flush must tear down cleanly
    #    without raising RuntimeError out of resume_writing() or notifying the
    #    app protocol afterward.
    raw_fatal = RecordingRaw()
    proto_fatal, wrapper_fatal = make_proto(
        [ssl.SSLWantReadError(), ssl.SSLWantReadError(), ssl.SSLError("boom")],
        raw_fatal,
    )
    wrapper_fatal.write(b"payload")
    wrapper_fatal.write_eof()
    assert raw_fatal.eof_calls == 0
    proto_fatal.resume_writing()
    assert wrapper_fatal._fatal_closed is True
    assert raw_fatal.eof_calls == 0
    assert raw_fatal.closed is True
    assert proto_fatal._ap.resume_calls == 0


def test_bug468_resume_writing_flushes_buffer_before_app_callback():
    """BUG-468: SSL protocol resume_writing() must flush _write_buffer BEFORE
    invoking app_protocol.resume_writing() so synchronous writes inside the
    callback cannot overtake older queued bytes."""
    import os
    import subprocess
    import tempfile

    keyf = tempfile.NamedTemporaryFile(suffix=".key", delete=False)
    certf = tempfile.NamedTemporaryFile(suffix=".crt", delete=False)
    keyf.close()
    certf.close()
    try:
        subprocess.run(
            [
                "openssl",
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-keyout",
                keyf.name,
                "-out",
                certf.name,
                "-days",
                "1",
                "-nodes",
                "-subj",
                "/CN=localhost",
            ],
            capture_output=True,
            check=True,
        )
        server_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        server_ctx.load_cert_chain(certfile=certf.name, keyfile=keyf.name)
        client_ctx = ssl.create_default_context()
        client_ctx.check_hostname = False
        client_ctx.verify_mode = ssl.CERT_NONE

        async def run():
            loop = asyncio.get_running_loop()
            received = bytearray()
            done_fut = loop.create_future()

            class ServerProto(asyncio.Protocol):
                def data_received(self, data):
                    received.extend(data)
                    if len(received) >= len(b"OLDER_DATA_NEW_DATA"):
                        if not done_fut.done():
                            done_fut.set_result(bytes(received))

            class ClientProto(asyncio.Protocol):
                def __init__(self):
                    self.transport = None

                def connection_made(self, transport):
                    self.transport = transport

                def resume_writing(self):
                    self.transport.write(b"NEW_DATA")

            server = await loop.create_server(
                ServerProto, "127.0.0.1", 0, ssl=server_ctx
            )
            host, port = server.sockets[0].getsockname()[:2]
            try:
                transport, _proto = await loop.create_connection(
                    ClientProto, host, port, ssl=client_ctx
                )
                ssl_proto = transport._ssl_protocol
                # Simulate backpressure pause, queue OLDER_DATA_, then resume.
                ssl_proto.pause_writing()
                transport.write(b"OLDER_DATA_")
                assert transport.get_write_buffer_size() >= len(b"OLDER_DATA_")
                ssl_proto.resume_writing()
                got = await asyncio.wait_for(done_fut, timeout=3.0)
                assert got == b"OLDER_DATA_NEW_DATA"
                transport.close()
            finally:
                server.close()
                await server.wait_closed()

        talyn.run(run())
    finally:
        os.unlink(keyf.name)
        os.unlink(certf.name)


def test_bug469_fatal_ssl_write_error_closes_and_cleans_up():
    """BUG-469: fatal SSLError during write() or _flush_write_buffer() must
    mark closing, clear buffered data, cancel shutdown timers, report via
    call_exception_handler, and force-close the raw transport with exc."""
    for via_flush in (False, True):
        loop = talyn.Loop()
        try:
            handled = []

            def exc_handler(_loop, context):
                handled.append(context)

            loop.set_exception_handler(exc_handler)

            class FakeRaw:
                def __init__(self):
                    self.force_closed_with = []

                def _force_close(self, exc):
                    self.force_closed_with.append(exc)

                def is_closing(self):
                    return bool(self.force_closed_with)

            err = ssl.SSLError("fatal write error")
            ssp = _FakeSSP([err])
            raw = FakeRaw()
            wrapper = _SSLTransportWrapper(ssp, raw, ssl, loop=loop)

            def noop():
                pass

            timer = loop.call_later(60.0, noop)
            wrapper._shutdown_timeout_handle = timer

            if via_flush:
                wrapper._write_buffer.append(b"pending1")
                wrapper._write_buffer.append(b"pending2")
                wrapper._flush_write_buffer()
            else:
                wrapper.write(b"trigger")

            assert wrapper.is_closing() is True
            assert len(wrapper._write_buffer) == 0
            assert timer.cancelled() is True
            assert wrapper._shutdown_timeout_handle is None
            assert raw.force_closed_with == [err]
            assert ssp.flushed == 0
            assert len(handled) == 1
            assert handled[0]["exception"] is err
        finally:
            loop.close()


def test_bug469_fatal_ssl_write_error_real_connection_notifies_protocol():
    """BUG-469: fatal SSLError on a real TLS connection must force-close the
    raw StreamTransport (closing peer) and deliver connection_lost(exc) once."""
    import os
    import subprocess
    import tempfile

    keyf = tempfile.NamedTemporaryFile(suffix=".key", delete=False)
    certf = tempfile.NamedTemporaryFile(suffix=".crt", delete=False)
    keyf.close()
    certf.close()
    try:
        subprocess.run(
            [
                "openssl",
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-keyout",
                keyf.name,
                "-out",
                certf.name,
                "-days",
                "1",
                "-nodes",
                "-subj",
                "/CN=localhost",
            ],
            capture_output=True,
            check=True,
        )
        server_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        server_ctx.load_cert_chain(certfile=certf.name, keyfile=keyf.name)
        client_ctx = ssl.create_default_context()
        client_ctx.check_hostname = False
        client_ctx.verify_mode = ssl.CERT_NONE

        async def run():
            loop = asyncio.get_running_loop()
            server_lost = loop.create_future()
            client_lost_events = []
            client_lost = loop.create_future()
            handled = []

            def exc_handler(_loop, ctx):
                handled.append(ctx)

            loop.set_exception_handler(exc_handler)

            class ServerProto(asyncio.Protocol):
                def connection_lost(self, exc):
                    if not server_lost.done():
                        server_lost.set_result(exc)

            class ClientProto(asyncio.Protocol):
                def connection_lost(self, exc):
                    client_lost_events.append(exc)
                    if not client_lost.done():
                        client_lost.set_result(exc)

            server = await loop.create_server(
                ServerProto, "127.0.0.1", 0, ssl=server_ctx
            )
            host, port = server.sockets[0].getsockname()[:2]
            try:
                transport, _proto = await loop.create_connection(
                    ClientProto, host, port, ssl=client_ctx
                )
                fatal_err = ssl.SSLError("simulated fatal SSL write error")

                class FailingSSLObj:
                    def __init__(self, real):
                        self._real = real

                    def write(self, data):
                        raise fatal_err

                    def __getattr__(self, name):
                        return getattr(self._real, name)

                transport._ssl_protocol._sslobj = FailingSSLObj(
                    transport._ssl_protocol._sslobj
                )
                transport.write(b"boom")

                assert transport.is_closing() is True
                got_exc = await asyncio.wait_for(client_lost, timeout=2.0)
                await asyncio.wait_for(server_lost, timeout=2.0)
                await asyncio.sleep(0.05)

                assert got_exc is fatal_err
                assert client_lost_events == [fatal_err]
                assert any(c.get("exception") is fatal_err for c in handled)
            finally:
                server.close()
                await server.wait_closed()

        talyn.run(run())
    finally:
        os.unlink(keyf.name)
        os.unlink(certf.name)


def test_bug470_connect_accepted_socket_server_side_tls():
    """BUG-470: connect_accepted_socket(..., ssl=server_ctx) must perform a
    server-side TLS handshake, reject ssl=True with TypeError, handle ssl=False
    as plaintext, and close sock if wrap_bio rejects a client-only context."""
    import os
    import socket
    import subprocess
    import tempfile

    keyf = tempfile.NamedTemporaryFile(suffix=".key", delete=False)
    certf = tempfile.NamedTemporaryFile(suffix=".crt", delete=False)
    keyf.close()
    certf.close()
    try:
        subprocess.run(
            [
                "openssl",
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-keyout",
                keyf.name,
                "-out",
                certf.name,
                "-days",
                "1",
                "-nodes",
                "-subj",
                "/CN=localhost",
            ],
            capture_output=True,
            check=True,
        )
        server_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        server_ctx.load_cert_chain(certfile=certf.name, keyfile=keyf.name)
        client_ctx = ssl.create_default_context()
        client_ctx.check_hostname = False
        client_ctx.verify_mode = ssl.CERT_NONE

        async def run():
            loop = asyncio.get_running_loop()

            # 1. Server-side TLS handshake with PROTOCOL_TLS_SERVER succeeds
            #    and exchanges encrypted data bidirectionally.
            listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            listener.bind(("127.0.0.1", 0))
            listener.listen(4)
            listener.setblocking(False)
            host, port = listener.getsockname()[:2]
            try:
                server_got = loop.create_future()
                client_got = loop.create_future()

                class EchoServerProto(asyncio.Protocol):
                    def __init__(self):
                        self.transport = None

                    def connection_made(self, transport):
                        self.transport = transport

                    def data_received(self, data):
                        if not server_got.done():
                            server_got.set_result(data)
                        self.transport.write(b"ACK:" + data)

                class ClientProto(asyncio.Protocol):
                    def data_received(self, data):
                        if not client_got.done():
                            client_got.set_result(data)

                async def accept_and_tls():
                    conn, _ = await loop.sock_accept(listener)
                    return await loop.connect_accepted_socket(
                        EchoServerProto, conn, ssl=server_ctx
                    )

                accept_task = asyncio.create_task(accept_and_tls())
                client_tr, _ = await loop.create_connection(
                    ClientProto, host, port, ssl=client_ctx
                )
                server_tr, _ = await asyncio.wait_for(accept_task, timeout=3.0)
                try:
                    client_tr.write(b"hello-tls")
                    assert await asyncio.wait_for(server_got, timeout=2.0) == b"hello-tls"
                    assert await asyncio.wait_for(client_got, timeout=2.0) == b"ACK:hello-tls"
                finally:
                    client_tr.close()
                    server_tr.close()

                # 2. ssl=False is plaintext (no AttributeError)
                s1, s2 = socket.socketpair()
                s1.setblocking(False)
                s2.setblocking(False)
                try:
                    tr_plain, _ = await loop.connect_accepted_socket(
                        asyncio.Protocol, s1, ssl=False
                    )
                    tr_plain.close()
                finally:
                    s2.close()

                # 3. ssl=True is rejected with TypeError on server side
                s3, s4 = socket.socketpair()
                s3.setblocking(False)
                s4.setblocking(False)
                try:
                    with pytest.raises(TypeError):
                        await loop.connect_accepted_socket(
                            asyncio.Protocol, s3, ssl=True
                        )
                finally:
                    s3.close()
                    s4.close()

                # 4. Client-only SSLContext fails with SSLError and closes sock
                s5, s6 = socket.socketpair()
                s5.setblocking(False)
                s6.setblocking(False)
                try:
                    with pytest.raises(ssl.SSLError):
                        await loop.connect_accepted_socket(
                            asyncio.Protocol, s5, ssl=client_ctx
                        )
                    assert s5.fileno() == -1
                finally:
                    s5.close()
                    s6.close()
            finally:
                listener.close()

        talyn.run(run())
    finally:
        os.unlink(keyf.name)
        os.unlink(certf.name)


def test_bug508_connect_accepted_socket_closes_sock_on_setup_failures():
    """BUG-508: accepted sock must be closed on timeout/context validation
    and protocol_factory failures, not only when wrap_bio raises."""
    import socket

    async def run():
        loop = asyncio.get_running_loop()
        server_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)

        class Proto(asyncio.Protocol):
            pass

        # 1. Timeout validation failure.
        s1, s2 = socket.socketpair()
        s1.setblocking(False)
        s2.setblocking(False)
        try:
            with pytest.raises(ValueError):
                await loop.connect_accepted_socket(
                    Proto, s1, ssl=server_ctx, ssl_handshake_timeout=0
                )
            assert s1.fileno() == -1
        finally:
            s1.close()
            s2.close()

        # 2. Invalid SSLContext (ssl=True) validation failure.
        s3, s4 = socket.socketpair()
        s3.setblocking(False)
        s4.setblocking(False)
        try:
            with pytest.raises(TypeError):
                await loop.connect_accepted_socket(Proto, s3, ssl=True)
            assert s3.fileno() == -1
        finally:
            s3.close()
            s4.close()

        # 3. protocol_factory failure after wrap_bio succeeded.
        s5, s6 = socket.socketpair()
        s5.setblocking(False)
        s6.setblocking(False)

        def raising_factory():
            raise RuntimeError("factory boom")

        try:
            with pytest.raises(RuntimeError, match="factory boom"):
                await loop.connect_accepted_socket(
                    raising_factory, s5, ssl=server_ctx
                )
            assert s5.fileno() == -1
        finally:
            s5.close()
            s6.close()

    talyn.run(run())


def test_bug495_unified_ssl_protocol_server_unix_and_start_tls(tmp_path):
    """BUG-495: all five SSL paths share _SSLProtocol — verify Unix SSL server
    graceful shutdown & flow control & post-close reference cleanup, TCP and
    Unix server ssl_handshake_timeout enforcement without spurious
    connection_lost, paused ciphertext requeue in _f(), and start_tls
    close_notify + cleanup."""
    import os
    import subprocess
    import tempfile

    keyf = tempfile.NamedTemporaryFile(suffix=".key", delete=False)
    certf = tempfile.NamedTemporaryFile(suffix=".crt", delete=False)
    keyf.close()
    certf.close()
    try:
        subprocess.run(
            [
                "openssl",
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-keyout",
                keyf.name,
                "-out",
                certf.name,
                "-days",
                "1",
                "-nodes",
                "-subj",
                "/CN=localhost",
            ],
            capture_output=True,
            check=True,
        )
        server_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        server_ctx.load_cert_chain(certfile=certf.name, keyfile=keyf.name)
        client_ctx = ssl.create_default_context()
        client_ctx.check_hostname = False
        client_ctx.verify_mode = ssl.CERT_NONE

        async def run():
            loop = asyncio.get_running_loop()

            # 1. Unix SSL server: graceful shutdown (close_notify) does not
            #    stall for 30s, flow control flushes buffer in FIFO order, and
            #    connection_lost releases _sslobj/_incoming/_outgoing.
            unix_sock = str(tmp_path / "bug495_unix_ssl.sock")
            server_ssl_protos = []
            server_lost = loop.create_future()
            client_received = bytearray()
            client_got_all = loop.create_future()

            class UnixServerProto(asyncio.Protocol):
                def __init__(self):
                    self.transport = None
                    self.eof_seen = False

                def connection_made(self, transport):
                    self.transport = transport
                    server_ssl_protos.append(transport._ssl_protocol)

                def data_received(self, data):
                    # Simulate backpressure pause on server SSL protocol.
                    sp = self.transport._ssl_protocol
                    sp.pause_writing()
                    self.transport.write(b"FIRST_")
                    sp.resume_writing()

                def resume_writing(self):
                    self.transport.write(b"SECOND")

                def eof_received(self):
                    self.eof_seen = True
                    return True

                def connection_lost(self, exc):
                    if not server_lost.done():
                        server_lost.set_result(exc)

            class UnixClientProto(asyncio.Protocol):
                def __init__(self):
                    self.transport = None
                    self.lost = loop.create_future()

                def connection_made(self, transport):
                    self.transport = transport

                def data_received(self, data):
                    client_received.extend(data)
                    if len(client_received) >= len(b"FIRST_SECOND"):
                        if not client_got_all.done():
                            client_got_all.set_result(bytes(client_received))

                def connection_lost(self, exc):
                    if not self.lost.done():
                        self.lost.set_result(exc)

            unix_srv = await loop.create_unix_server(
                UnixServerProto,
                unix_sock,
                ssl=server_ctx,
                ssl_handshake_timeout=2.0,
                ssl_shutdown_timeout=10.0,
            )
            try:
                client_tr, client_proto = await loop.create_unix_connection(
                    UnixClientProto,
                    unix_sock,
                    ssl=client_ctx,
                    ssl_handshake_timeout=2.0,
                    ssl_shutdown_timeout=10.0,
                )
                client_ssl_proto = client_tr._ssl_protocol
                # Verify _f() requeues ciphertext when raw transport is paused.
                orig_raw = client_ssl_proto._raw_t
                client_ssl_proto._raw_t = _PausedRawTransport()
                client_ssl_proto._outgoing.write(b"queued-cipher")
                client_ssl_proto._f()
                assert client_ssl_proto._outgoing.read() == b"queued-cipher"
                client_ssl_proto._raw_t = orig_raw

                client_tr.write(b"go")
                assert await asyncio.wait_for(client_got_all, timeout=2.0) == b"FIRST_SECOND"

                # Initiate graceful TLS shutdown from client; Unix server must
                # continue shutdown on close_notify promptly (<< 10s timeout).
                client_tr.close()
                await asyncio.wait_for(server_lost, timeout=2.0)
                await asyncio.wait_for(client_proto.lost, timeout=2.0)

                assert len(server_ssl_protos) == 1
                assert server_ssl_protos[0]._sslobj is None
                assert server_ssl_protos[0]._incoming is None
                assert server_ssl_protos[0]._outgoing is None
                assert client_ssl_proto._sslobj is None
                assert client_tr.get_extra_info("sslcontext", "gone") == "gone"
            finally:
                unix_srv.close()
                await unix_srv.wait_closed()

            # 2. TCP & Unix SSL servers enforce ssl_handshake_timeout and do not
            #    invoke app_protocol.connection_lost if handshake never finished.
            for use_unix in (False, True):
                spurious_events = []
                handled_timeouts = []

                def exc_handler(_loop, ctx):
                    handled_timeouts.append(ctx)

                prev_handler = loop.get_exception_handler()
                loop.set_exception_handler(exc_handler)

                class NeverConnectedServerProto(asyncio.Protocol):
                    def connection_made(self, transport):
                        spurious_events.append("connection_made")

                    def connection_lost(self, exc):
                        spurious_events.append("connection_lost")

                peer_closed = loop.create_future()

                class StallingPlainClient(asyncio.Protocol):
                    def connection_lost(self, exc):
                        if not peer_closed.done():
                            peer_closed.set_result(exc)

                try:
                    if use_unix:
                        stall_path = str(tmp_path / "bug495_stall_unix.sock")
                        srv = await loop.create_unix_server(
                            NeverConnectedServerProto,
                            stall_path,
                            ssl=server_ctx,
                            ssl_handshake_timeout=0.1,
                        )
                        raw_tr, _ = await loop.create_unix_connection(
                            StallingPlainClient, stall_path
                        )
                    else:
                        srv = await loop.create_server(
                            NeverConnectedServerProto,
                            "127.0.0.1",
                            0,
                            ssl=server_ctx,
                            ssl_handshake_timeout=0.1,
                        )
                        h, p = srv.sockets[0].getsockname()[:2]
                        raw_tr, _ = await loop.create_connection(
                            StallingPlainClient, h, p
                        )
                    try:
                        await asyncio.wait_for(peer_closed, timeout=2.0)
                        await asyncio.sleep(0.05)
                        assert spurious_events == []
                        assert any(
                            isinstance(c.get("exception"), ConnectionAbortedError)
                            for c in handled_timeouts
                        )
                    finally:
                        raw_tr.close()
                        srv.close()
                        await srv.wait_closed()
                finally:
                    loop.set_exception_handler(prev_handler)

            # 3. start_tls handles peer close_notify promptly and releases refs.
            start_tls_eof = loop.create_future()
            start_tls_lost = loop.create_future()
            start_tls_ssl_protos = []

            class StartTlsClientProto(asyncio.Protocol):
                def __init__(self):
                    self.transport = None

                def connection_made(self, transport):
                    self.transport = transport

                def eof_received(self):
                    if not start_tls_eof.done():
                        start_tls_eof.set_result(True)
                    return False

                def connection_lost(self, exc):
                    if not start_tls_lost.done():
                        start_tls_lost.set_result(exc)

            async def handle_start_tls_server(reader, writer):
                await reader._wait_for_data("bug495_start_tls")
                await writer.start_tls(server_ctx)
                writer.close()
                await writer.wait_closed()

            st_srv = await asyncio.start_server(handle_start_tls_server, "127.0.0.1", 0)
            st_host, st_port = st_srv.sockets[0].getsockname()[:2]
            try:
                raw_tr, cproto = await loop.create_connection(
                    StartTlsClientProto, st_host, st_port
                )
                tls_tr = await loop.start_tls(
                    raw_tr, cproto, client_ctx, ssl_handshake_timeout=2.0
                )
                start_tls_ssl_protos.append(tls_tr._ssl_protocol)
                await asyncio.wait_for(start_tls_eof, timeout=2.0)
                await asyncio.wait_for(start_tls_lost, timeout=2.0)
                assert start_tls_ssl_protos[0]._sslobj is None
                assert start_tls_ssl_protos[0]._incoming is None
                assert start_tls_ssl_protos[0]._outgoing is None
            finally:
                st_srv.close()
                await st_srv.wait_closed()

        talyn.run(run())
    finally:
        os.unlink(keyf.name)
        os.unlink(certf.name)
