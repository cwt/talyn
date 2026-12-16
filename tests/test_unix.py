import asyncio
import os

import pytest

import talyn


def _unix_path() -> str:
    return f"/tmp/talyn_test_{os.getpid()}.sock"


class EchoProtocol(asyncio.Protocol):
    def connection_made(self, transport: asyncio.Transport) -> None:
        self.transport = transport

    def data_received(self, data: bytes) -> None:
        self.transport.write(data)

    def connection_lost(self, exc: BaseException | None) -> None:
        pass


class ClientProtocol(asyncio.Protocol):
    def __init__(self) -> None:
        self.received = asyncio.get_running_loop().create_future()

    def connection_made(self, transport: asyncio.Transport) -> None:
        self.transport = transport

    def data_received(self, data: bytes) -> None:
        self.received.set_result(data)

    def connection_lost(self, exc: BaseException | None) -> None:
        pass


# --- create_unix_connection ---


def test_create_unix_connection() -> None:
    path = _unix_path()
    try:

        async def main() -> None:
            loop = asyncio.get_running_loop()
            # Start a server first
            server = await loop.create_unix_server(EchoProtocol, path)
            transport, protocol = await loop.create_unix_connection(
                ClientProtocol, path
            )
            transport.write(b"hello")
            data = await protocol.received
            assert data == b"hello"
            transport.close()
            server.close()

        talyn.run(main())
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass


def test_create_unix_server() -> None:
    path = _unix_path()
    try:

        async def main() -> None:
            loop = asyncio.get_running_loop()
            server = await loop.create_unix_server(EchoProtocol, path)
            assert server.is_serving()
            server.close()
            await server.wait_closed()

        talyn.run(main())
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass


def test_create_unix_server_sockets() -> None:
    path = _unix_path()
    try:

        async def main() -> None:
            loop = asyncio.get_running_loop()
            server = await loop.create_unix_server(EchoProtocol, path)
            sockets = server.sockets
            assert len(sockets) >= 1
            server.close()

        talyn.run(main())
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass


def test_create_unix_connection_invalid_path() -> None:
    async def main() -> None:
        loop = asyncio.get_running_loop()
        with pytest.raises(OSError):
            await loop.create_unix_connection(
                EchoProtocol, "/tmp/nonexistent_path_xyz.sock"
            )

    talyn.run(main())


def test_create_unix_server_missing_args() -> None:
    async def main() -> None:
        loop = asyncio.get_running_loop()
        with pytest.raises((ValueError, TypeError)):
            await loop.create_unix_server(EchoProtocol)

    talyn.run(main())


def test_create_unix_connection_multiple() -> None:
    path = _unix_path()
    try:

        async def main() -> None:
            loop = asyncio.get_running_loop()
            server = await loop.create_unix_server(EchoProtocol, path)
            for i in range(3):
                t, p = await loop.create_unix_connection(ClientProtocol, path)
                msg = f"msg{i}".encode()
                t.write(msg)
                data = await p.received
                assert data == msg
                t.close()
            server.close()

        talyn.run(main())
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass


def test_abstract_unix_socket_peername():
    """BUG-287: abstract-namespace sockets (leading NUL, length via
    addrlen) must report their full name instead of an empty string, and
    fully-filled paths must not read past the buffer."""
    import asyncio
    import socket

    async def main():
        loop = asyncio.get_running_loop()

        name = "\0talyn_bug287_probe"
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv.bind(name)
        srv.listen(1)

        class Proto(asyncio.Protocol):
            pass

        reader_proto = asyncio.Protocol
        t, p = await loop.create_unix_connection(Proto, path=name)
        try:
            sockname = t.get_extra_info("peername")
            assert isinstance(sockname, str)
            assert sockname.startswith("\x00"), f"abstract name lost: {sockname!r}"
            assert "talyn_bug287_probe" in sockname
        finally:
            t.close()
            srv.close()

    talyn.run(main())


def test_create_unix_connection_protocol_refcount() -> None:
    """BUG-342: unix_connect_callback must not double-decref the protocol
    instance returned by protocol_factory."""
    import gc
    import sys

    path = _unix_path()
    proto = asyncio.Protocol()
    initial_refcnt = sys.getrefcount(proto)

    def make_proto() -> asyncio.Protocol:
        return proto

    try:

        async def main() -> None:
            loop = asyncio.get_running_loop()
            server = await loop.create_unix_server(EchoProtocol, path)
            transport, returned_proto = await loop.create_unix_connection(
                make_proto, path
            )
            assert returned_proto is proto
            assert sys.getrefcount(proto) > initial_refcnt
            transport.close()
            server.close()
            await server.wait_closed()
            await asyncio.sleep(0)

        talyn.run(main())
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass

    gc.collect()
    assert sys.getrefcount(proto) == initial_refcnt


def test_create_unix_server_error_cleans_up_fd_once() -> None:
    """BUG-343: create_unix_server error paths must close the temporary
    socket fd once without leaking file descriptors or corrupting state."""
    path = "/nonexistent_dir_bug343_probe/talyn_test.sock"

    async def main() -> None:
        loop = asyncio.get_running_loop()
        probe_r, probe_w = os.pipe()
        try:
            os.close(probe_r)
            for _ in range(5):
                with pytest.raises(OSError):
                    await loop.create_unix_server(EchoProtocol, path)
            new_r, new_w = os.pipe()
            try:
                assert new_r == probe_r
            finally:
                os.close(new_r)
                os.close(new_w)
        finally:
            os.close(probe_w)

    talyn.run(main())


def test_bug491_create_unix_server_no_double_decref_on_secondary_error(tmp_path) -> None:
    """BUG-491: If start_serving fails AND set_future_exception also fails
    (e.g. reentrant backlog.__index__ attaches a done callback to the pending
    future and closes the loop), server must be decref'd exactly once."""
    import gc
    from talyn import talyn_zig

    path = str(tmp_path / "bug491.sock")
    loop = talyn.Loop()
    existing_futs = {
        id(o) for o in gc.get_objects() if isinstance(o, talyn_zig.Future)
    }

    def noop(_f) -> None:
        pass

    class ReentrantBacklog:
        def __index__(self) -> int:
            for obj in gc.get_objects():
                if isinstance(obj, talyn_zig.Future) and id(obj) not in existing_futs:
                    if obj.get_loop() is loop:
                        obj.add_done_callback(noop)
            loop.close()
            return 16

    try:
        with pytest.raises(RuntimeError, match="Event loop is closed"):
            talyn_zig.Loop.create_unix_server(
                loop, EchoProtocol, path, backlog=ReentrantBacklog()
            )
    finally:
        if not loop.is_closed():
            loop.close()
        if os.path.exists(path):
            os.unlink(path)

