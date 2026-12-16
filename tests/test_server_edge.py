import asyncio

import pytest

from talyn import Loop
from talyn.server import Server


def test_server_attach_detach() -> None:
    loop = Loop()
    try:
        server = Server(loop, [])
        assert server._active_count == 0

        server._attach()
        assert server._active_count == 1

        server._detach()
        assert server._active_count == 0
    finally:
        loop.close()


def test_server_is_serving_no_servers() -> None:
    loop = Loop()
    try:
        server = Server(loop, None)
        assert not server.is_serving()
        assert server.sockets == []
    finally:
        loop.close()


def test_server_sockets_empty() -> None:
    loop = Loop()
    try:
        server = Server(loop, [])
        assert server.sockets == []
    finally:
        loop.close()


def test_server_close_idempotent() -> None:
    loop = Loop()
    try:
        server = Server(loop, [])
        server.close()
        server.close()
    finally:
        loop.close()


def test_server_wait_closed_already_closed() -> None:
    loop = Loop()
    try:
        server = Server(loop, None)
        loop.run_until_complete(server.wait_closed())
    finally:
        loop.close()


def test_server_serve_forever_cancelled() -> None:
    loop = Loop()
    try:
        server = Server(loop, [])

        async def test():
            task = asyncio.ensure_future(server.serve_forever())
            await asyncio.sleep(0.05)
            task.cancel()
            with pytest.raises(asyncio.CancelledError):
                await task
            assert server._servers is None

        loop.run_until_complete(test())
    finally:
        loop.close()


@pytest.mark.asyncio
async def test_server_async_context_manager() -> None:
    loop = Loop()
    try:
        server = Server(loop, [])
        async with server as s:
            assert s is server
        assert server._servers is None
    finally:
        loop.close()


def test_server_start_serving() -> None:
    loop = Loop()
    try:
        server = Server(loop, [])
        loop.run_until_complete(server.start_serving())
    finally:
        loop.close()


def test_server_get_loop() -> None:
    loop = Loop()
    try:
        server = Server(loop, [])
        assert server.get_loop() is loop
    finally:
        loop.close()


def test_server_wakeup() -> None:
    loop = Loop()
    try:
        server = Server(loop, [])
        waiter = loop.create_future()
        server._waiters.append(waiter)
        server._wakeup()
        assert waiter.done()
        assert waiter.result() is None
    finally:
        loop.close()


# BUG-33 regression test: when accept4 returns EMFILE/ENFILE, the server must
# pause the accept loop rather than re-enqueueing immediately (which would spin
# at 100% CPU). See the Zig unit test in src/transports/streamserver/main.zig
# for the focused test of the pause flag and start_serving reset logic.


def test_server_wait_closed_with_active() -> None:
    loop = Loop()
    try:
        server = Server(loop, [])
        server._active_count = 1
        server.close()

        async def test():
            loop.call_soon(server._detach)
            await server.wait_closed()

        loop.run_until_complete(test())
    finally:
        loop.close()


def test_bug483_start_serving_false_and_serve_forever_close(tmp_path) -> None:
    """BUG-483: start_serving=False must defer accept arming on TCP and Unix
    servers until start_serving()/serve_forever(), close() must unblock
    serve_forever(), and _detach() must not wake wait_closed() while open."""
    import socket

    async def main() -> None:
        loop = asyncio.get_running_loop()

        # 1. TCP server with start_serving=False: must NOT accept until started.
        accepted_tcp: list[asyncio.BaseTransport] = []

        class TcpProto(asyncio.Protocol):
            def connection_made(self, transport) -> None:
                accepted_tcp.append(transport)

        server = await loop.create_server(
            TcpProto, "127.0.0.1", 0, start_serving=False
        )
        assert server.is_serving() is False
        assert all(not srv.is_serving() for srv in server._servers)
        port = server.sockets[0].getsockname()[1]

        # Open server with start_serving=False must NOT wake wait_closed on _detach.
        wc_task = asyncio.create_task(server.wait_closed())
        await asyncio.sleep(0)
        server._attach()
        server._detach()
        await asyncio.sleep(0)
        assert not wc_task.done()
        wc_task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await wc_task
        assert len(server._waiters) == 0

        # Client connects while start_serving=False: protocol must NOT fire yet.
        cli = socket.create_connection(("127.0.0.1", port), timeout=2.0)
        try:
            await asyncio.sleep(0.05)
            assert len(accepted_tcp) == 0

            # Now start_serving() arms accept and accepts the queued client.
            await server.start_serving()
            assert server.is_serving() is True
            assert all(srv.is_serving() for srv in server._servers)
            for _ in range(40):
                if accepted_tcp:
                    break
                await asyncio.sleep(0.01)
            assert len(accepted_tcp) == 1
        finally:
            cli.close()
            for tr in accepted_tcp:
                tr.close()

        # 2. serve_forever() unblocks when server.close() is called.
        sf_task = asyncio.create_task(server.serve_forever())
        await asyncio.sleep(0.02)
        with pytest.raises(RuntimeError, match="already being awaited"):
            await server.serve_forever()
        server.close()
        with pytest.raises(asyncio.CancelledError):
            await asyncio.wait_for(sf_task, timeout=2.0)
        await asyncio.wait_for(server.wait_closed(), timeout=2.0)
        with pytest.raises(RuntimeError, match="closed"):
            await server.serve_forever()

        # 3. Unix server with start_serving=False + serve_forever() starts serving.
        unix_path = str(tmp_path / "bug483.sock")
        accepted_unix: list[asyncio.BaseTransport] = []

        class UnixProto(asyncio.Protocol):
            def connection_made(self, transport) -> None:
                accepted_unix.append(transport)

        userv = await loop.create_unix_server(
            UnixProto, unix_path, start_serving=False
        )
        assert userv.is_serving() is False
        assert all(not srv.is_serving() for srv in userv._servers)

        ucli = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            ucli.connect(unix_path)
            await asyncio.sleep(0.05)
            assert len(accepted_unix) == 0

            usf_task = asyncio.create_task(userv.serve_forever())
            for _ in range(40):
                if accepted_unix:
                    break
                await asyncio.sleep(0.01)
            assert userv.is_serving() is True
            assert len(accepted_unix) == 1
        finally:
            ucli.close()
            for tr in accepted_unix:
                tr.close()
            userv.close()
            with pytest.raises(asyncio.CancelledError):
                await asyncio.wait_for(usf_task, timeout=2.0)
            await asyncio.wait_for(userv.wait_closed(), timeout=2.0)

    loop = Loop()
    try:
        loop.run_until_complete(main())
    finally:
        loop.close()
