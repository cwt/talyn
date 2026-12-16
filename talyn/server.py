import asyncio
import logging
import weakref
from typing import Any

logger = logging.getLogger(__name__)


class Server:
    """An asyncio.Server-compatible wrapper for talyn stream servers."""

    def __init__(
        self,
        loop: asyncio.AbstractEventLoop,
        servers: list[Any],
        start_serving: bool = True,
    ) -> None:
        self._loop = loop
        self._servers = servers
        self._serving = start_serving
        self._serving_forever_fut: asyncio.Future[None] | None = None
        self._active_count = 0
        self._clients: set[Any] = set()
        self._waiters: list[asyncio.Future[None]] = []
        # BUG-376: every underlying StreamServer must know its Python-level
        # wrapper (through a weakref — a strong ref here would form a
        # Server -> _servers -> server_ref -> Server cycle) so accepted
        # connections call _attach() and _detach() on us. Without this,
        # _active_count stayed 0 for every TCP and SSL server and
        # Server.wait_closed() resolved immediately while client
        # connections were still active.
        for srv in servers or []:
            srv.set_server_ref(weakref.ref(self))

    def _attach(self, transport: Any = None) -> None:
        self._active_count += 1
        if transport is not None:
            self._clients.add(transport)

    def _detach(self, transport: Any = None) -> None:
        self._active_count -= 1
        if transport is not None:
            self._clients.discard(transport)
        # BUG-483: Only wake wait_closed() waiters once close() has actually
        # closed the server (_servers is None), not merely because a
        # start_serving=False server is not yet serving.
        if self._active_count <= 0 and self._servers is None:
            self._wakeup()

    def close_clients(self) -> None:
        for transport in list(self._clients):
            try:
                transport.close()
            except Exception:
                logger.debug("exception in close_clients", exc_info=True)

    def abort_clients(self) -> None:
        for transport in list(self._clients):
            try:
                transport.abort()
            except Exception:
                logger.debug("exception in abort_clients", exc_info=True)

    def _wakeup(self) -> None:
        for waiter in self._waiters:
            if not waiter.done():
                waiter.set_result(None)
        self._waiters.clear()

    def close(self) -> None:
        if self._servers is None:
            return
        self._serving = False
        servers = self._servers
        self._servers = None
        for srv in servers:
            srv.close()
        # BUG-483: Cancel an in-flight serve_forever() waiter so close()
        # unblocks serve_forever() instead of hanging indefinitely.
        if (
            self._serving_forever_fut is not None
            and not self._serving_forever_fut.done()
        ):
            self._serving_forever_fut.cancel()
            self._serving_forever_fut = None
        if self._active_count <= 0:
            self._wakeup()

    def is_serving(self) -> bool:
        return self._serving and self._servers is not None and len(self._servers) > 0

    async def wait_closed(self) -> None:
        if self._servers is None and self._active_count <= 0:
            return
        waiter: asyncio.Future[None] = self._loop.create_future()
        self._waiters.append(waiter)
        try:
            await waiter
        finally:
            if waiter.cancelled() and waiter in self._waiters:
                self._waiters.remove(waiter)

    def _start_serving(self) -> None:
        if self._serving or self._servers is None:
            return
        self._serving = True
        for srv in self._servers:
            if hasattr(srv, "start_serving"):
                srv.start_serving()

    async def start_serving(self) -> None:
        self._start_serving()
        await asyncio.sleep(0)

    async def serve_forever(self) -> None:
        if self._serving_forever_fut is not None:
            raise RuntimeError(
                f"server {self!r} is already being awaited on serve_forever()"
            )
        if self._servers is None:
            raise RuntimeError(f"server {self!r} is closed")
        self._start_serving()
        self._serving_forever_fut = self._loop.create_future()
        try:
            await self._serving_forever_fut
        except asyncio.CancelledError:
            try:
                self.close()
                self.close_clients()
                await self.wait_closed()
            finally:
                raise
        finally:
            self._serving_forever_fut = None

    def get_loop(self) -> asyncio.AbstractEventLoop:
        return self._loop

    @property
    def sockets(self) -> list[Any]:
        if self._servers is None:
            return []
        result = []
        for srv in self._servers:
            result.append(srv._get_socket())
        return result

    async def __aenter__(self) -> "Server":
        return self

    async def __aexit__(self, *args: Any, **kwargs: Any) -> None:
        self.close()
        await self.wait_closed()
