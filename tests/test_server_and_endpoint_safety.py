import asyncio
import gc
import socket
import tempfile
import weakref

import pytest

import talyn


class SimpleEchoProtocol(asyncio.Protocol):
    def connection_made(self, transport: asyncio.Transport) -> None:
        self.transport = transport

    def data_received(self, data: bytes) -> None:
        self.transport.write(data)

    def connection_lost(self, exc: BaseException) -> None:
        pass


class SimpleDatagramProtocol(asyncio.DatagramProtocol):
    def connection_made(self, transport: asyncio.DatagramTransport) -> None:
        self.transport = transport

    def datagram_received(self, data: bytes, addr: tuple) -> None:
        self.transport.sendto(data, addr)

    def error_received(self, exc: BaseException) -> None:
        pass

    def connection_lost(self, exc: BaseException) -> None:
        pass


def test_create_server_with_sock_kwarg_only() -> None:
    async def main() -> None:
        loop = asyncio.get_running_loop()
        server_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        server_sock.bind(("127.0.0.1", 0))
        server = await loop.create_server(SimpleEchoProtocol, sock=server_sock)
        try:
            assert server.is_serving()
            sockets = server.sockets
            assert len(sockets) == 1
        finally:
            server.close()
            await server.wait_closed()
            server_sock.close()

    talyn.run(main())


def test_create_datagram_endpoint_with_sock_kwarg() -> None:
    async def main() -> None:
        loop = asyncio.get_running_loop()
        dgram_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        dgram_sock.bind(("127.0.0.1", 0))
        transport, protocol = await loop.create_datagram_endpoint(
            SimpleDatagramProtocol,
            sock=dgram_sock,
        )
        try:
            assert transport is not None
            assert protocol is not None
        finally:
            transport.close()
            dgram_sock.close()

    talyn.run(main())


def test_unix_server_abstract_namespace_cleanup() -> None:
    async def main() -> None:
        loop = asyncio.get_running_loop()
        abstract_path = "\0talyn_test_abstract_socket_12345"
        server = await loop.create_unix_server(
            SimpleEchoProtocol,
            path=abstract_path,
        )
        try:
            assert server.is_serving()
        finally:
            server.close()
            await server.wait_closed()

    talyn.run(main())


def test_task_factory_two_args_fallback() -> None:
    calls = []

    def legacy_factory(target_loop, coro):
        calls.append((target_loop, coro))
        return asyncio.Task(coro, loop=target_loop)

    async def main() -> None:
        loop = asyncio.get_running_loop()
        loop.set_task_factory(legacy_factory)
        try:
            async def sample_coro() -> int:
                return 42

            task = loop.create_task(sample_coro())
            result = await task
            assert result == 42
            assert len(calls) == 1
        finally:
            loop.set_task_factory(None)

    talyn.run(main())


def test_set_exception_handler_validation() -> None:
    loop = talyn.Loop()
    try:
        with pytest.raises(TypeError):
            loop.set_exception_handler("not_callable_handler")

        with pytest.raises(TypeError):
            loop.set_exception_handler(12345)

        def dummy_handler(target_loop, context):
            pass

        loop.set_exception_handler(dummy_handler)
        loop.set_exception_handler(None)
    finally:
        loop.close()


def test_add_hook_validation() -> None:
    loop = talyn.Loop()
    try:
        with pytest.raises(TypeError):
            loop._add_hook(0, "not_callable")

        with pytest.raises(TypeError):
            loop._add_hook(0, 12345)
    finally:
        loop.close()


def test_loop_weakref_cleanup() -> None:
    loop = talyn.Loop()
    weak_loop = weakref.ref(loop)
    assert weak_loop() is loop
    loop.close()
    del loop
    gc.collect()
    assert weak_loop() is None


def test_bug476_create_server_sock_cancelled_or_failed_does_not_leak_dup_fd() -> None:
    """BUG-476: create_server(sock=...) must close its duplicated fd when
    loop.close() cancels create_server_socket or when pre-StreamServer setup
    fails (e.g. invalid backlog), without closing the caller's socket."""
    import os
    import talyn
    from talyn import talyn_zig

    def make_proto():
        return asyncio.Protocol()

    gc.collect()
    baseline_fds = len(os.listdir("/proc/self/fd"))

    # 1. Cancelled path: queue create_server(sock=s) then close loop immediately.
    for _ in range(20):
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            s.bind(("127.0.0.1", 0))
            s.listen(4)
            s.setblocking(False)
            loop = talyn.Loop()
            _fut = talyn_zig.Loop.create_server(loop, make_proto, sock=s)
            loop.close()
            # Caller's original socket must remain untouched and open.
            assert s.getsockname()[1] > 0
        finally:
            s.close()

    # 2. Normal sock= ownership-transfer path: verify StreamServer takes
    #    ownership of the dup'd fd cleanly without leaking or double-closing.
    for _ in range(20):
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            s.bind(("127.0.0.1", 0))
            s.listen(4)
            s.setblocking(False)
            loop = talyn.Loop()
            fut = talyn_zig.Loop.create_server(loop, make_proto, sock=s)
            servers = loop.run_until_complete(fut)
            for srv in servers:
                srv.close()
            loop.close()
            assert s.getsockname()[1] > 0
        finally:
            s.close()

    gc.collect()
    after_fds = len(os.listdir("/proc/self/fd"))
    # Allow tiny noise (<= 2) from runtime/pytest, but 40 leaked fds would clearly fail.
    assert after_fds - baseline_fds <= 2, (
        f"Leaked fds from create_server(sock=...): baseline={baseline_fds}, after={after_fds}"
    )


def test_bug497_create_server_sock_uses_strict_address_parser() -> None:
    """BUG-497: create_server(..., sock=...) must use canonical Address.fromPyAddr
    so leading zeros, +/_ tokens, embedded NULs, non-tuple addresses, and family
    mismatches are rejected consistently."""
    import socket

    class FakeSock:
        def __init__(self, fd: int, family: int, addr) -> None:
            self._fd = fd
            self.family = family
            self._addr = addr

        def fileno(self) -> int:
            return self._fd

        def getsockname(self):
            return self._addr

    def make_proto() -> asyncio.Protocol:
        return asyncio.Protocol()

    real = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    real.bind(("127.0.0.1", 0))
    real.listen(4)
    real.setblocking(False)
    fd = real.fileno()
    loop = talyn.Loop()
    try:
        bad_cases = [
            (socket.AF_INET, ("010.0.0.1", 8080)),
            (socket.AF_INET, ("+10.0.0.1", 8080)),
            (socket.AF_INET, ("1_0.0.0.1", 8080)),
            (socket.AF_INET, ("127.0.0.1\x00junk", 8080)),
            (socket.AF_INET, "/tmp/not_a_tuple"),
            (socket.AF_INET, ("::1", 8080)),
            (socket.AF_INET6, ("::1\x00junk", 8080, 0, 0)),
        ]
        for fam, bad_addr in bad_cases:
            fake = FakeSock(fd, fam, bad_addr)
            with pytest.raises((ValueError, OSError, RuntimeError)):
                loop.run_until_complete(loop.create_server(make_proto, sock=fake))
    finally:
        loop.close()
        real.close()


def test_bug498_create_server_flags_and_native_create_connection_kwargs() -> None:
    """BUG-498: create_server must validate/apply flags (AI_NUMERICHOST and
    unsupported bits), and native talyn_zig.Loop.create_connection must no
    longer accept dead Python-only SSL kwargs."""
    import socket
    from talyn import talyn_zig

    def make_proto() -> asyncio.Protocol:
        return asyncio.Protocol()

    async def main() -> None:
        loop = asyncio.get_running_loop()

        # Supported flags (AI_ADDRCONFIG | AI_NUMERICHOST) work for numeric host.
        srv = await loop.create_server(
            make_proto,
            "127.0.0.1",
            0,
            flags=socket.AI_ADDRCONFIG | socket.AI_NUMERICHOST,
        )
        try:
            assert len(srv.sockets) >= 1
        finally:
            srv.close()
            await srv.wait_closed()

        # AI_NUMERICHOST with non-numeric hostname must raise ValueError.
        with pytest.raises(ValueError, match="AI_NUMERICHOST"):
            await loop.create_server(
                make_proto,
                "localhost",
                0,
                flags=socket.AI_NUMERICHOST,
            )

        # Unsupported flag bits must raise ValueError.
        with pytest.raises(ValueError, match="unsupported create_server flags"):
            await loop.create_server(
                make_proto,
                "127.0.0.1",
                0,
                flags=1 << 20,
            )

        # Native create_connection no longer stores/accepts dead SSL kwargs.
        for dead_kw in (
            {"ssl": True},
            {"server_hostname": "example.com"},
            {"ssl_handshake_timeout": 5.0},
            {"ssl_shutdown_timeout": 5.0},
        ):
            with pytest.raises((TypeError, ValueError)):
                talyn_zig.Loop.create_connection(
                    loop, make_proto, "127.0.0.1", 80, **dead_kw
                )

    talyn.run(main())
