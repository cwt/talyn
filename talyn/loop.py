import asyncio
import collections
import os
import socket
import threading
from concurrent.futures import ThreadPoolExecutor
from logging import getLogger
from typing import (
    Any,
    AsyncGenerator,
    Awaitable,
    Callable,
    NotRequired,
    TypeVar,
    TypedDict,
)

from .server import Server
from .talyn_zig import Loop as _Loop

logger = getLogger(__package__)

_T = TypeVar("_T")

# Keep Popen objects alive to prevent __del__ from reaping processes before our exit watcher
_subprocess_popens: dict[int, Any] = {}


class _WriteBuffer(collections.deque):
    def __eq__(self, other):
        if isinstance(other, list):
            return list(self) == other
        return super().__eq__(other)


class _SSLTransportWrapper:
    """Wraps a raw transport to encrypt writes through an SSL object."""

    _start_tls_compatible = True

    def __init__(
        self, ssp, raw_transport, ssl_module, shutdown_timeout=None, loop=None
    ):
        self._ssp = ssp
        self._raw_t = raw_transport
        self._sslmod = ssl_module
        self._ssl_shutdown_timeout = shutdown_timeout
        self._closing = False
        self._fatal_closed = False
        self._shutdown_timeout_handle = None
        self._loop = loop
        # For compatibility with stdlib: transport._ssl_protocol points to the SSL protocol
        self._ssl_protocol = ssp
        self._write_buffer = _WriteBuffer()

    def write(self, data):
        if not data or self._closing:
            return
        view = memoryview(bytes(data))
        # Check if SSL writing is paused
        if getattr(self._ssp, "_ssl_writing_paused", False):
            self._write_buffer.append(view)
            return
        # BUG-468: If older plaintext is already queued in _write_buffer (from a
        # prior partial write, WantRead, or WantWrite), never bypass it with a
        # direct _sslobj.write(view); preserve strict FIFO order by appending
        # and draining from the front.
        if self._write_buffer:
            self._write_buffer.append(view)
            if not getattr(self._ssp, "_write_wants_read", False) and not getattr(
                self._ssp, "_write_wants_write", False
            ):
                self._flush_write_buffer()
            self._ssp._f()
            return
        # BUG-54 / BUG-375: Handle SSLWantWriteError, SSLWantReadError,
        # partial writes, and fatal SSLError without dropping plaintext.
        try:
            written = self._ssp._sslobj.write(view)
        except self._sslmod.SSLWantReadError:
            self._ssp._write_wants_read = True
            self._write_buffer.append(view)
        except self._sslmod.SSLWantWriteError:
            self._ssp._write_wants_write = True
            self._write_buffer.append(view)
        except (self._sslmod.SSLError, self._sslmod.SSLSyscallError) as exc:
            self._fatal_error(exc)
            return
        else:
            self._ssp._write_wants_read = False
            self._ssp._write_wants_write = False
            if written < len(view):
                self._write_buffer.append(view[written:])
        self._ssp._f()

    def _flush_write_buffer(self):
        if self._ssp is None or getattr(self._ssp, "_sslobj", None) is None:
            return
        # Flush any buffered application data to SSL object in strict FIFO order
        while self._write_buffer:
            data = self._write_buffer.popleft()
            # BUG-375: honor the partial-write return — requeue only the
            # unconsumed remainder.
            view = memoryview(data)
            try:
                written = self._ssp._sslobj.write(view)
            except self._sslmod.SSLWantReadError:
                self._ssp._write_wants_read = True
                self._write_buffer.appendleft(view)
                break
            except self._sslmod.SSLWantWriteError:
                self._ssp._write_wants_write = True
                self._write_buffer.appendleft(view)
                break
            except (self._sslmod.SSLError, self._sslmod.SSLSyscallError) as exc:
                self._fatal_error(exc)
                return
            self._ssp._write_wants_read = False
            self._ssp._write_wants_write = False
            if written < len(view):
                self._write_buffer.appendleft(view[written:])
                if written == 0:
                    break

        # Flush all pending encrypted data from outgoing BIO to transport
        outgoing = getattr(self._ssp, "_outgoing", None)
        if outgoing is not None:
            while True:
                d = outgoing.read()
                if not d:
                    break
                try:
                    self._raw_t.write(d)
                except RuntimeError as e:
                    if "Writing operations are paused" in str(e):
                        # BUG-375: the raw transport is paused at
                        # protocol level. Put the ciphertext back into
                        # the outgoing MemoryBIO so the next flush re-
                        # reads it in order, instead of an un-coordinated
                        # os.write() that loses the tail on EAGAIN and
                        # scrambles TLS record order against the queued
                        # io_uring writes.
                        outgoing.write(d)
                        break
                    else:
                        raise

    def _fatal_error(self, exc):
        # BUG-469: Follow asyncio SSLProtocol fatal-error semantics: mark
        # closing, drop buffered plaintext, cancel shutdown timers, report via
        # call_exception_handler, and force-close the raw transport so the
        # underlying fd closes and connection_lost(exc) is delivered once.
        if self._fatal_closed:
            return
        self._fatal_closed = True
        self._closing = True
        self._write_buffer.clear()
        if self._shutdown_timeout_handle is not None:
            self._shutdown_timeout_handle.cancel()
            self._shutdown_timeout_handle = None
        if self._loop is not None and not self._loop.is_closed():
            self._loop.call_exception_handler(
                {
                    "message": "Fatal error on SSL transport",
                    "exception": exc,
                    "transport": self,
                    "protocol": getattr(self._ssp, "_ap", None),
                }
            )
        force_close = getattr(self._raw_t, "_force_close", None)
        if force_close is not None:
            force_close(exc)
        else:
            abort = getattr(self._raw_t, "abort", None)
            if abort is not None:
                abort()
            else:
                close = getattr(self._raw_t, "close", None)
                if close is not None:
                    close()

    def close(self):
        if self._closing:
            return
        self._closing = True
        self._start_shutdown()

    def _start_shutdown(self):
        if self._fatal_closed:
            return
        # First flush any buffered writes
        self._flush_write_buffer()
        if self._fatal_closed:
            return

        # If there's still buffered data, wait for it to be written
        if self._write_buffer:
            # The data will be flushed when the transport can write again
            # We'll retry shutdown after the buffer is empty
            return

        if self._ssp is None or getattr(self._ssp, "_sslobj", None) is None:
            self._force_close()
            return

        try:
            self._ssp._sslobj.unwrap()
        except self._sslmod.SSLWantReadError:
            self._ssp._f()
            if (
                self._shutdown_timeout_handle is None
                and self._loop is not None
                and not self._loop.is_closed()
            ):
                timeout = self._ssl_shutdown_timeout or 30.0
                self._shutdown_timeout_handle = self._loop.call_later(
                    timeout, self._force_close
                )
                return
            self._force_close()
            return
        except self._sslmod.SSLWantWriteError:
            self._ssp._f()
            if (
                self._shutdown_timeout_handle is None
                and self._loop is not None
                and not self._loop.is_closed()
            ):
                timeout = self._ssl_shutdown_timeout or 30.0
                self._shutdown_timeout_handle = self._loop.call_later(
                    timeout, self._force_close
                )
                return
            self._force_close()
            return
        except Exception:
            logger.exception("Unhandled exception in event loop callback")

        self._ssp._f()
        self._force_close()

    def _force_close(self):
        if self._shutdown_timeout_handle is not None:
            self._shutdown_timeout_handle.cancel()
            self._shutdown_timeout_handle = None
        self._raw_t.close()

    def get_extra_info(self, name, default=None):
        match name:
            case "sslcontext":
                return self._ssp._sslobj.context
            case "ssl_object":
                return self._ssp._sslobj
            case _:
                return self._raw_t.get_extra_info(name, default)

    def is_closing(self):
        if self._closing:
            return True
        return self._raw_t.is_closing()

    def can_write_eof(self):
        return self._raw_t.can_write_eof()

    def write_eof(self):
        if self._write_buffer:
            self._flush_write_buffer()
            if self._ssp is not None:
                self._ssp._f()
        self._raw_t.write_eof()

    def abort(self):
        self._closing = True
        self._write_buffer.clear()
        if self._shutdown_timeout_handle is not None:
            self._shutdown_timeout_handle.cancel()
            self._shutdown_timeout_handle = None
        self._raw_t.abort()

    def get_write_buffer_size(self):
        buffered = sum(len(chunk) for chunk in self._write_buffer)
        outgoing = getattr(self._ssp, "_outgoing", None)
        if outgoing is not None:
            buffered += outgoing.pending
        raw_size = self._raw_t.get_write_buffer_size()
        if buffered == 0:
            return raw_size
        return buffered + raw_size

    def get_write_buffer_limits(self):
        return self._raw_t.get_write_buffer_limits()

    def set_write_buffer_limits(self, high=None, low=None):
        self._raw_t.set_write_buffer_limits(high, low)

    def pause_reading(self):
        self._raw_t.pause_reading()

    def resume_reading(self):
        self._raw_t.resume_reading()

    def is_reading(self):
        return self._raw_t.is_reading()

    def set_protocol(self, protocol):
        self._raw_t.set_protocol(protocol)


class ExceptionContext(TypedDict):
    message: NotRequired[str]
    exception: Exception
    callback: NotRequired[object]
    future: NotRequired[asyncio.Future[Any]]
    task: NotRequired[asyncio.Task[Any]]
    handle: NotRequired[asyncio.Handle]
    protocol: NotRequired[asyncio.BaseProtocol]
    transport: NotRequired[asyncio.BaseTransport]
    socket: NotRequired[socket.socket]
    asyncgen: NotRequired[AsyncGenerator[Any]]


class Loop(_Loop):
    def __init__(self, ready_tasks_queue_capacity: int = 1048576) -> None:
        self._asyncio_tasks: set[asyncio.Task[Any]] = set()
        _Loop.__init__(self, ready_tasks_queue_capacity, self.call_exception_handler)

        self._exception_handler: Callable[[ExceptionContext], None] = (
            self.default_exception_handler
        )
        # BUG-416: the *user* handler as passed to set_exception_handler, for
        # `get_exception_handler` semantics. `self._exception_handler` keeps
        # the dispatch binding (default_exception_handler is pre-bound so the
        # Zig layer can call it with one argument); asyncio's contract is that
        # the getter returns None while the default handler is in use.
        self._user_exception_handler: Callable[[Any, ExceptionContext], None] | None = None

        # BUG-416 (amended during the consumer canary): mirror asyncio's
        # `slow_callback_duration` for consumers that snapshot and restore
        # it (prompt_toolkit's set_callback_duration in
        # Application.run_async). The native slow-callback reporter keeps
        # its own threshold (see runner.zig call_once → DebugState); this
        # Python-side attribute is the consumer-facing surface.
        self.slow_callback_duration: float = 0.1

        self._default_executor: ThreadPoolExecutor | None = None
        self._shutdown_executor_called: bool = False

    def close(self) -> None:
        if self._default_executor is not None:
            self._default_executor.shutdown(wait=False)
            self._default_executor = None
            self._shutdown_executor_called = True
        _Loop.close(self)

    def _call_exception_handler(
        self,
        exception: Exception,
        *,
        message: str | None = None,
        callback: object | None = None,
        future: asyncio.Future[Any] | None = None,
        task: asyncio.Task[Any] | None = None,
        handle: asyncio.Handle | None = None,
        protocol: asyncio.BaseProtocol | None = None,
        transport: asyncio.BaseTransport | None = None,
        socket: socket.socket | None = None,
        asyncgenerator: AsyncGenerator[Any] | None = None,
    ) -> None:
        context: ExceptionContext = {"exception": exception}
        if message is not None:
            context["message"] = message
        if callback is not None:
            context["callback"] = callback
        if future is not None:
            context["future"] = future
        if task is not None:
            context["task"] = task
        if handle is not None:
            context["handle"] = handle
        if protocol is not None:
            context["protocol"] = protocol
        if transport is not None:
            context["transport"] = transport
        if socket is not None:
            context["socket"] = socket
        if asyncgenerator is not None:
            context["asyncgen"] = asyncgenerator

        self._exception_handler(context)

    def default_exception_handler(self, context: ExceptionContext) -> None:  # type: ignore
        message = context.get("message")
        if not message:
            message = "Unhandled exception in event loop"

        log_lines = [message]
        for key, value in context.items():
            if key in {"message", "exception"}:
                continue
            log_lines.append(f"{key}: {value!r}")

        exception = context.get("exception")
        logger.error("\n".join(log_lines), exc_info=exception)

    def call_exception_handler(self, context: ExceptionContext) -> None:  # type: ignore
        if self._exception_handler == self.default_exception_handler:
            self.default_exception_handler(context)
        else:
            try:
                self._exception_handler(self, context)
            except TypeError as e:
                # Support both handler(loop, context) and handler(context) signatures
                if "positional argument" in str(e) or "takes 1" in str(e):
                    try:
                        self._exception_handler(context)
                    except Exception:
                        self.default_exception_handler(context)
                else:
                    self.default_exception_handler(context)
            except Exception:
                # Fallback or log if custom handler fails
                self.default_exception_handler(context)

    def set_exception_handler(
        self, handler: Callable[[Any, ExceptionContext], None] | None
    ) -> None:
        if handler is None:
            self._exception_handler = self.default_exception_handler
        else:
            if not callable(handler):
                raise TypeError(
                    f"A callable object or None is expected, got {handler!r}"
                )
            self._exception_handler = handler
        self._user_exception_handler = handler

    def get_exception_handler(self) -> Callable[[Any, ExceptionContext], None] | None:
        """BUG-416: return the handler set via `set_exception_handler`, or
        None when the default handler is in use (asyncio.BaseEventLoop
        semantics). This method was inherited from the concrete-helpers era
        of asyncio.events.AbstractEventLoop, which on Python 3.14+/3.15 is an
        abstract stub raising NotImplementedError — any consumer that
        snapshots the previous handler before installing its own
        (prompt_toolkit's set_exception_handler_ctx) crashed at boot.
        """
        return self._user_exception_handler

    # --------------------------------------------------------------------------------------------------------
    # P15 Phase 1: Completion batch dispatch handlers.
    # Called from Zig's completion batch engine (currently the batch is
    # always empty). The obsolete prototype entry points
    # (_dispatch_completions, _dispatch_completions_with_list,
    # _test_batch_dispatch) were removed as dead code (BUG-323); these four
    # handlers are the actual dispatch surface a future batch engine calls.
    # --------------------------------------------------------------------------------------------------------

    def _dispatch_data_received(self, protocol, data, nbytes: int) -> None:
        """Call protocol.data_received."""
        try:
            protocol.data_received(data)
        except Exception as exc:  # BUG-321: forward the real exception
            self.call_exception_handler(
                {
                    "message": "Exception in data_received callback",
                    "exception": exc,
                    "protocol": protocol,
                }
            )

    def _dispatch_eof_received(self, protocol) -> None:
        """Call protocol.eof_received."""
        try:
            protocol.eof_received()
        except Exception as exc:  # BUG-321: forward the real exception
            self.call_exception_handler(
                {
                    "message": "Exception in eof_received callback",
                    "exception": exc,
                    "protocol": protocol,
                }
            )

    def _dispatch_buffer_updated(self, protocol, nbytes: int) -> None:
        """Call protocol.buffer_updated on a BufferedProtocol."""
        try:
            protocol.buffer_updated(nbytes)
        except Exception as exc:  # BUG-321: forward the real exception
            self.call_exception_handler(
                {
                    "message": "Exception in buffer_updated callback",
                    "exception": exc,
                    "protocol": protocol,
                }
            )

    def _dispatch_connection_lost(self, protocol, exc) -> None:
        """Call protocol.connection_lost on a transport."""
        try:
            protocol.connection_lost(exc)
        except Exception as exc2:  # BUG-321: forward the real exception
            self.call_exception_handler(
                {
                    "message": "Exception in connection_lost callback",
                    "exception": exc2,
                    "protocol": protocol,
                }
            )

    # --------------------------------------------------------------------------------------------------------

    async def shutdown_asyncgens(self) -> None:
        asyncgens = self._asyncgens
        closing_agens = list(asyncgens)
        asyncgens.clear()

        results = await asyncio.gather(
            *[agen.aclose() for agen in closing_agens], return_exceptions=True
        )

        for result, agen in zip(results, closing_agens, strict=True):
            if isinstance(result, Exception):
                self._exception_handler(
                    {
                        "message": f"an error occurred during closing of "
                        f"asynchronous generator {agen!r}",
                        "exception": result,
                        "asyncgen": agen,
                    }
                )

    def __run_until_complete_cb(self, future: asyncio.Future[Any]) -> None:
        loop = future.get_loop()
        loop.stop()

    def run_until_complete(self, future: Awaitable[_T]) -> _T:
        if self.is_closed() or self.is_running():
            raise RuntimeError("Event loop is closed or already running")

        new_task = not asyncio.isfuture(future)
        new_future = asyncio.ensure_future(future, loop=self)
        new_future.add_done_callback(self.__run_until_complete_cb)
        try:
            self.run_forever()
        except BaseException:
            if new_task and new_future.done() and not new_future.cancelled():
                new_future.exception()
            raise
        finally:
            new_future.remove_done_callback(self.__run_until_complete_cb)

        if not new_future.done():
            raise RuntimeError("Event loop stopped before Future completed.")

        return new_future.result()

    def run_in_executor(
        self, executor: Any, func: Callable[..., _T], *args: Any
    ) -> asyncio.Future[_T]:
        if self.is_closed():
            raise RuntimeError("Event loop is closed")
        if executor is None and (executor := self._default_executor) is None:
            if self._shutdown_executor_called:
                raise RuntimeError("Default executor shut down")

            executor = ThreadPoolExecutor(thread_name_prefix="talyn")
            self._default_executor = executor

        concurrent_future = executor.submit(func, *args)
        return asyncio.wrap_future(concurrent_future, loop=self)  # type: ignore

    def set_default_executor(self, executor: Any) -> None:
        if not isinstance(executor, ThreadPoolExecutor):
            raise TypeError("executor must be ThreadPoolExecutor")

        self._default_executor = executor

    def _do_shutdown(self, future: asyncio.Future[None], executor: Any = None) -> None:
        is_closed: Callable[[], bool] = self.is_closed  # type: ignore
        call_soon_threadsafe: Callable[..., asyncio.Handle] = self.call_soon_threadsafe  # type: ignore

        if executor is None:
            executor = self._default_executor

        if executor is None:
            raise RuntimeError("Default executor is None")

        try:
            executor.shutdown(wait=True)
            if not is_closed():
                call_soon_threadsafe(
                    asyncio.futures._set_result_unless_cancelled,  # type: ignore
                    future,
                    None,
                )
        except Exception as ex:
            if not is_closed() and not future.cancelled():
                call_soon_threadsafe(future.set_exception, ex)

    async def shutdown_default_executor(self, timeout: float | None = None) -> None:
        if timeout is not None and timeout < 0:
            raise ValueError("Invalid timeout")

        self._shutdown_executor_called = True
        executor = self._default_executor
        if executor is None:
            return

        self._default_executor = None

        future: asyncio.Future[None] = self.create_future()  # type: ignore
        thread = threading.Thread(
            target=self._do_shutdown, args=(future, executor), daemon=True
        )
        thread.start()
        try:
            async with asyncio.timeouts.timeout(timeout):
                await future
        except asyncio.TimeoutError:
            # BUG-55: Don't leak the daemon thread. Best-effort
            # join with the same timeout; if it doesn't return,
            # the thread is daemon so it will be cleaned up on
            # process exit, but at least we tried.
            thread.join(timeout)
        else:
            thread.join()

    async def create_connection(
        self,
        protocol_factory: Callable[[], asyncio.BaseProtocol],
        host: str | None = None,
        port: int | None = None,
        *,
        ssl: Any = None,
        family: int = 0,
        proto: int = 0,
        flags: int = 0,
        sock: Any = None,
        local_addr: tuple[str, int] | None = None,
        server_hostname: str | None = None,
        ssl_handshake_timeout: float | None = None,
        ssl_shutdown_timeout: float | None = None,
        happy_eyeballs_delay: float | None = None,
        interleave: int | None = None,
        all_errors: bool = False,
        dns_timeout: float | None = None,
    ) -> tuple[asyncio.Transport, asyncio.BaseProtocol]:
        if ssl is not None and ssl is not False:
            return await self._create_ssl_connection(
                protocol_factory,
                host,
                port,
                ssl=ssl,
                family=family,
                proto=proto,
                flags=flags,
                sock=sock,
                local_addr=local_addr,
                server_hostname=server_hostname,
                ssl_handshake_timeout=ssl_handshake_timeout,
                ssl_shutdown_timeout=ssl_shutdown_timeout,
                happy_eyeballs_delay=happy_eyeballs_delay,
                interleave=interleave,
                all_errors=all_errors,
                dns_timeout=dns_timeout,
            )
        # Only pass non-None/non-default kwargs
        kwargs = {}
        if family:
            kwargs["family"] = family
        if proto:
            kwargs["proto"] = proto
        if sock is not None:
            kwargs["sock"] = sock
        if local_addr is not None:
            kwargs["local_addr"] = local_addr
        if server_hostname is not None:
            kwargs["server_hostname"] = server_hostname
        if ssl_handshake_timeout is not None:
            kwargs["ssl_handshake_timeout"] = ssl_handshake_timeout
        if ssl_shutdown_timeout is not None:
            kwargs["ssl_shutdown_timeout"] = ssl_shutdown_timeout
        if happy_eyeballs_delay is not None:
            kwargs["happy_eyeballs_delay"] = happy_eyeballs_delay
        if interleave is not None:
            kwargs["interleave"] = interleave
        if all_errors:
            kwargs["all_errors"] = all_errors
        if dns_timeout is not None:
            kwargs["dns_timeout"] = dns_timeout

        return await _Loop.create_connection(
            self,
            protocol_factory,
            *((host, port) if host is not None and port is not None else ()),
            **kwargs,
        )

    async def start_tls(
        self,
        transport,
        protocol,
        sslcontext,
        *,
        server_side=False,
        server_hostname=None,
        ssl_handshake_timeout=None,
        ssl_shutdown_timeout=None,
    ):
        self_loop = self
        import ssl as ssl_module

        if not isinstance(sslcontext, ssl_module.SSLContext):
            raise TypeError(
                f"sslcontext is expected to be an instance of ssl.SSLContext, "
                f"got {sslcontext!r}"
            )

        incoming = ssl_module.MemoryBIO()
        outgoing = ssl_module.MemoryBIO()
        sslobj_temp = sslcontext.wrap_bio(
            incoming,
            outgoing,
            server_side=server_side,
            server_hostname=server_hostname,
        )

        waiter = self.create_future()
        wrapper_holder = [None]

        class _SP(asyncio.BufferedProtocol):
            def __init__(self):
                self._buf = bytearray(65536)
                self._view = memoryview(self._buf)
                self._hs = False
                self._sslobj = sslobj_temp
                self._incoming = incoming
                self._outgoing = outgoing
                self._ap = protocol
                self._running = True
                self._raw_t = None

            def get_buffer(self, n):
                return self._view[:n]

            def buffer_updated(self, n):
                try:
                    self._incoming.write(self._buf[:n])
                    if hasattr(self, "_wrapper") and self._wrapper._closing:
                        self._wrapper._start_shutdown()
                    elif not self._hs:
                        self._h()
                    else:
                        self._r()
                except Exception:
                    logger.exception("Unhandled exception in SSL pipe buffer_updated")
                    self._running = False
                    self._raw_t.close()

            def connection_made(self, t):
                self._raw_t = t
                self._wrapper = _SSLTransportWrapper(
                    self,
                    t,
                    ssl_module,
                    shutdown_timeout=ssl_shutdown_timeout,
                    loop=self_loop,
                )
                wrapper_holder[0] = self._wrapper
                self._h()

            def connection_lost(self, e):
                self._running = False
                if hasattr(self, "_wrapper") and self._wrapper is not None:
                    if self._wrapper._shutdown_timeout_handle is not None:
                        self._wrapper._shutdown_timeout_handle.cancel()
                        self._wrapper._shutdown_timeout_handle = None
                try:
                    self._ap.connection_lost(e)
                except Exception:
                    logger.exception("Unhandled exception in event loop callback")
                if not waiter.done():
                    if isinstance(e, type):
                        e = e()
                    waiter.set_exception(e or ConnectionResetError())

            def eof_received(self):
                if not self._hs:
                    if not waiter.done():
                        waiter.set_exception(
                            ConnectionResetError("TLS handshake failed")
                        )
                    return False
                try:
                    return self._ap.eof_received()
                except Exception:
                    logger.exception("Unhandled exception in SSL pipe eof_received")
                    return False

            def pause_writing(self):
                # Pause SSL layer writing - this is called when the transport's
                # write buffer exceeds the high-water mark
                self._ssl_writing_paused = True
                if hasattr(self, "_ap") and hasattr(self._ap, "pause_writing"):
                    try:
                        self._ap.pause_writing()
                    except Exception:
                        logger.exception("Unhandled exception in event loop callback")

            def resume_writing(self):
                # Resume SSL layer writing - this is called when the transport's
                # write buffer drains below the low-water mark
                self._ssl_writing_paused = False
                self._write_wants_write = False
                # BUG-375 / BUG-468: flush buffered plaintext BEFORE notifying
                # the application protocol so any synchronous write() inside
                # resume_writing() cannot bypass older queued bytes.
                if hasattr(self, "_wrapper") and self._wrapper is not None:
                    self._wrapper._flush_write_buffer()
                self._f()
                if (
                    hasattr(self, "_wrapper")
                    and self._wrapper is not None
                    and self._wrapper._closing
                    and not self._wrapper._write_buffer
                ):
                    self._wrapper._start_shutdown()
                    return
                if hasattr(self, "_ap") and hasattr(self._ap, "resume_writing"):
                    try:
                        self._ap.resume_writing()
                    except Exception:
                        logger.exception("Unhandled exception in event loop callback")

            def _h(self):
                try:
                    self._sslobj.do_handshake()
                except ssl_module.SSLWantReadError:
                    self._f()
                except ssl_module.SSLWantWriteError:
                    self._f()
                except Exception as exc:
                    self._running = False
                    if not waiter.done():
                        waiter.set_exception(exc)
                    self._raw_t.close()
                else:
                    self._hs = True
                    if not waiter.done():
                        waiter.set_result(None)
                    self._f()

            def _r(self):
                chunks = []
                while self._running:
                    try:
                        d = self._sslobj.read(65536)
                    except ssl_module.SSLWantReadError:
                        break
                    except (ssl_module.SSLSyscallError, ssl_module.SSLError):
                        break
                    if not d:
                        break
                    chunks.append(d)
                if chunks:
                    try:
                        self._ap.data_received(b"".join(chunks))
                    except Exception:
                        logger.exception("Unhandled exception in event loop callback")
                if (
                    getattr(self, "_write_wants_read", False)
                    and hasattr(self, "_wrapper")
                    and self._wrapper is not None
                ):
                    self._write_wants_read = False
                    self._wrapper._flush_write_buffer()
                    self._f()
                    if self._wrapper._closing and not self._wrapper._write_buffer:
                        self._wrapper._start_shutdown()

            def _f(self):
                d = self._outgoing.read()
                if d:
                    self._raw_t.write(d)

        ssl_protocol = _SP()

        from asyncio.streams import StreamReaderProtocol

        if isinstance(protocol, StreamReaderProtocol):
            stream_reader = getattr(protocol, "_stream_reader", None)
            if stream_reader is not None:
                buffer = stream_reader._buffer
                if buffer:
                    incoming.write(buffer)
                    buffer.clear()

        # BUG-56: Drain any data already in the raw transport's
        # read buffer before switching protocols. Without this,
        # data that's already been read from the socket but not
        # yet delivered to the application could be:
        # 1. Delivered to the OLD (cleartext) protocol, leaking
        #    it to the application before TLS is established.
        # 2. Lost entirely if pause_reading() doesn't synchronously
        #    stop the data flow.
        # We drain via the raw transport's internal buffer (if
        # accessible) and feed it into the SSL handshake via
        # the incoming MemoryBIO.
        raw_buffer = getattr(transport, "_buffer", None) or getattr(
            transport, "buffer", None
        )
        if raw_buffer and len(raw_buffer) > 0:
            try:
                data = bytes(raw_buffer)
                raw_buffer.clear()
                incoming.write(data)
            except Exception:
                logger.exception("Unhandled exception in event loop callback")

        transport.pause_reading()
        transport.set_protocol(ssl_protocol)
        self.call_soon(ssl_protocol.connection_made, transport)
        self.call_soon(transport.resume_reading)

        try:
            await asyncio.wait_for(waiter, timeout=ssl_handshake_timeout or 60)
        except BaseException:
            transport.close()
            raise

        return wrapper_holder[0] or transport

    async def _create_ssl_connection(
        self,
        protocol_factory: Callable[[], asyncio.BaseProtocol],
        host: str | None,
        port: int | None,
        *,
        ssl: Any,
        family: int,
        proto: int,
        flags: int,
        sock: Any,
        local_addr: Any,
        server_hostname: str | None,
        ssl_handshake_timeout: float | None,
        ssl_shutdown_timeout: float | None,
        happy_eyeballs_delay: float | None,
        interleave: int | None,
        all_errors: bool,
        dns_timeout: float | None,
        server_side: bool = False,
    ) -> tuple[asyncio.Transport, asyncio.BaseProtocol]:
        self_loop = self
        import ssl as ssl_module

        sslcontext = ssl

        if server_side:
            if not isinstance(sslcontext, ssl_module.SSLContext):
                raise TypeError(
                    f"ssl is expected to be an instance of ssl.SSLContext or None, "
                    f"got {sslcontext!r}"
                )
            sni = None
        else:
            if sslcontext is True:
                sslcontext = ssl_module.create_default_context()
                if host:
                    sslcontext.check_hostname = True
                    sslcontext.verify_mode = ssl_module.CERT_REQUIRED
            elif not isinstance(sslcontext, ssl_module.SSLContext):
                raise TypeError(
                    f"ssl is expected to be an instance of ssl.SSLContext, bool, or None, "
                    f"got {sslcontext!r}"
                )
            sni = server_hostname or host

        incoming = ssl_module.MemoryBIO()
        outgoing = ssl_module.MemoryBIO()
        try:
            sslobj = sslcontext.wrap_bio(
                incoming,
                outgoing,
                server_side=server_side,
                server_hostname=sni,
            )
        except BaseException:
            if sock is not None:
                sock.close()
            raise

        waiter = self.create_future()
        app_protocol = protocol_factory()
        wrapper_holder: list[Any] = [None]

        class SP(asyncio.BufferedProtocol):
            def __init__(self):
                self._buf = bytearray(65536)
                self._view = memoryview(self._buf)
                self._hs = False
                self._sslobj = sslobj
                self._incoming = incoming
                self._outgoing = outgoing
                self._ap = app_protocol
                self._ssl_writing_paused = False
                self._app_connected = False
                self._connection_lost_called = False

            def get_buffer(self, n):
                return self._view[:n]

            def buffer_updated(self, n):
                if self._incoming is None:
                    return
                self._incoming.write(self._buf[:n])
                if hasattr(self, "_wrapper") and self._wrapper._closing:
                    self._wrapper._start_shutdown()
                elif not self._hs:
                    self._h()
                else:
                    self._r()

            def connection_made(self, t):
                self._raw_t = t
                self._wrapper = _SSLTransportWrapper(
                    self,
                    t,
                    ssl_module,
                    shutdown_timeout=ssl_shutdown_timeout,
                    loop=self_loop,
                )
                wrapper_holder[0] = self._wrapper
                self._h()

            def connection_lost(self, e):
                if hasattr(self, "_wrapper") and self._wrapper is not None:
                    if self._wrapper._shutdown_timeout_handle is not None:
                        self._wrapper._shutdown_timeout_handle.cancel()
                        self._wrapper._shutdown_timeout_handle = None
                if not waiter.done():
                    exc = e() if isinstance(e, type) else e
                    waiter.set_exception(
                        exc or ConnectionResetError("TLS handshake failed")
                    )
                if self._app_connected and not self._connection_lost_called:
                    self._connection_lost_called = True
                    try:
                        self._ap.connection_lost(e)
                    except Exception:
                        logger.exception("Unhandled exception in event loop callback")
                # Release references that would keep the SSLContext
                # alive after the connection is fully closed (so the
                # caller can drop the only remaining strong reference
                # without keeping the SSLContext alive).
                self._sslobj = None
                self._incoming = None
                self._outgoing = None

            def eof_received(self):
                if not self._hs:
                    if not waiter.done():
                        waiter.set_exception(
                            ConnectionResetError("TLS handshake failed")
                        )
                    return False
                if not self._app_connected:
                    return False
                try:
                    return self._ap.eof_received()
                except Exception:
                    return False

            def pause_writing(self):
                # Pause SSL layer writing - this is called when the transport's
                # write buffer exceeds the high-water mark
                self._ssl_writing_paused = True
                if hasattr(self, "_ap") and hasattr(self._ap, "pause_writing"):
                    try:
                        self._ap.pause_writing()
                    except Exception:
                        logger.exception("Unhandled exception in event loop callback")

            def resume_writing(self):
                # Resume SSL layer writing - this is called when the transport's
                # write buffer drains below the low-water mark
                self._ssl_writing_paused = False
                self._write_wants_write = False
                # BUG-468: flush buffered plaintext BEFORE notifying the
                # application protocol so synchronous writes stay in FIFO order.
                if hasattr(self, "_wrapper") and self._wrapper is not None:
                    self._wrapper._flush_write_buffer()
                self._f()
                if (
                    hasattr(self, "_wrapper")
                    and self._wrapper is not None
                    and self._wrapper._closing
                    and not self._wrapper._write_buffer
                ):
                    self._wrapper._start_shutdown()
                    return
                if hasattr(self, "_ap") and hasattr(self._ap, "resume_writing"):
                    try:
                        self._ap.resume_writing()
                    except Exception:
                        logger.exception("Unhandled exception in event loop callback")

            def _h(self):
                try:
                    self._sslobj.do_handshake()
                except ssl_module.SSLWantReadError:
                    self._f()
                except ssl_module.SSLWantWriteError:
                    self._f()
                except Exception as exc:
                    if not waiter.done():
                        waiter.set_exception(exc)
                else:
                    self._hs = True
                    if not waiter.done():
                        waiter.set_result(None)
                    self._f()
                    self._app_connected = True
                    app_protocol.connection_made(self._wrapper)

            def _r(self):
                chunks = []
                got_eof = False
                while True:
                    try:
                        d = self._sslobj.read(65536)
                    except ssl_module.SSLWantReadError:
                        break
                    except ssl_module.SSLEOFError:
                        # Peer sent close_notify
                        got_eof = True
                        break
                    except (ssl_module.SSLSyscallError, ssl_module.SSLError):
                        got_eof = True
                        break
                    if not d:
                        got_eof = True
                        break
                    chunks.append(d)
                if chunks:
                    app_protocol.data_received(b"".join(chunks))
                if (
                    getattr(self, "_write_wants_read", False)
                    and hasattr(self, "_wrapper")
                    and self._wrapper is not None
                ):
                    self._write_wants_read = False
                    self._wrapper._flush_write_buffer()
                    self._f()
                    if self._wrapper._closing and not self._wrapper._write_buffer:
                        self._wrapper._start_shutdown()
                if got_eof:
                    try:
                        app_protocol.eof_received()
                    except Exception:
                        logger.exception(
                            "Unhandled exception in app_protocol.eof_received"
                        )
                    if hasattr(self, "_wrapper"):
                        self._wrapper._start_shutdown()

            def _f(self):
                d = self._outgoing.read()
                if d:
                    try:
                        self._raw_t.write(d)
                    except RuntimeError as e:
                        if "Writing operations are paused" in str(e):
                            # BUG-375: the raw transport is paused at
                            # protocol level. Put the ciphertext back
                            # into the outgoing MemoryBIO so the next
                            # _f() re-reads it in order — the previous
                            # raw os.write() bypass lost the tail on
                            # EAGAIN (truncated TLS records) and
                            # interleaved with queued io_uring writes.
                            self._outgoing.write(d)
                        else:
                            raise

        kwargs: dict[str, Any] = {}
        if family:
            kwargs["family"] = family
        if proto:
            kwargs["proto"] = proto
        if flags:
            kwargs["flags"] = flags
        if sock is not None:
            kwargs["sock"] = sock
        if local_addr is not None:
            kwargs["local_addr"] = local_addr
        if happy_eyeballs_delay is not None:
            kwargs["happy_eyeballs_delay"] = happy_eyeballs_delay
        if interleave is not None:
            kwargs["interleave"] = interleave
        if all_errors:
            kwargs["all_errors"] = all_errors
        if dns_timeout is not None:
            kwargs["dns_timeout"] = dns_timeout

        if sock is not None:
            transport, _ = await _Loop.create_connection(
                self,
                SP,
                **kwargs,
            )
        else:
            transport, _ = await _Loop.create_connection(
                self,
                SP,
                host,
                port,
                **kwargs,
            )

        if ssl_handshake_timeout is not None:

            def on_timeout():
                if not waiter.done():
                    msg = (
                        f"SSL handshake is taking longer than "
                        f"{ssl_handshake_timeout} seconds: "
                        f"aborting the connection"
                    )
                    waiter.set_exception(ConnectionAbortedError(msg))
                    transport.close()

            timeout_handle = self.call_later(ssl_handshake_timeout, on_timeout)
            try:
                await waiter
            except BaseException:
                timeout_handle.cancel()
                # BUG-375: a failed handshake (SSLError from the peer's
                # non-TLS state, or cancellation of the awaiting task)
                # left the raw_transport's socket open when the timeout
                # itself had not fired; mirror the non-timeout branch.
                transport.close()
                raise
            finally:
                timeout_handle.cancel()
        else:
            try:
                await waiter
            except BaseException:
                transport.close()
                raise

        return wrapper_holder[0] or transport, app_protocol

    async def create_server(
        self,
        protocol_factory: Callable[[], asyncio.BaseProtocol],
        host: str | None = None,
        port: int | None = None,
        *,
        family: int = 0,
        flags: int = 0,
        sock: Any = None,
        backlog: int = 100,
        ssl: Any = None,
        reuse_address: bool | None = None,
        reuse_port: bool | None = None,
        ssl_handshake_timeout: float | None = None,
        ssl_shutdown_timeout: float | None = None,
        start_serving: bool = True,
        dns_timeout: float | None = None,
    ) -> "Server":
        if ssl is not None:
            return await self._create_ssl_server(
                protocol_factory,
                host,
                port,
                family=family,
                flags=flags,
                sock=sock,
                backlog=backlog,
                ssl=ssl,
                reuse_address=reuse_address,
                reuse_port=reuse_port,
                ssl_handshake_timeout=ssl_handshake_timeout,
                ssl_shutdown_timeout=ssl_shutdown_timeout,
                start_serving=start_serving,
                dns_timeout=dns_timeout,
            )
        if host is None:
            host = ""
        kwargs = {}
        if family:
            kwargs["family"] = family
        if flags:
            kwargs["flags"] = flags
        if sock is not None:
            kwargs["sock"] = sock
        if reuse_address is not None:
            kwargs["reuse_address"] = reuse_address
        if reuse_port is not None:
            kwargs["reuse_port"] = reuse_port
        if dns_timeout is not None:
            kwargs["dns_timeout"] = dns_timeout
        srvs = await _Loop.create_server(
            self,
            protocol_factory,
            host,
            port,
            backlog=backlog,
            **kwargs,
        )
        return Server(self, srvs, start_serving=start_serving)

    async def _create_ssl_server(
        self,
        protocol_factory: Callable[[], asyncio.BaseProtocol],
        host: str | None,
        port: int | None,
        *,
        family: int,
        flags: int,
        sock: Any,
        backlog: int,
        ssl: Any,
        reuse_address: bool | None,
        reuse_port: bool | None,
        ssl_handshake_timeout: float | None,
        ssl_shutdown_timeout: float | None,
        start_serving: bool,
        dns_timeout: float | None,
    ) -> "Server":
        self_loop = self
        import ssl as ssl_module

        sslcontext = ssl

        class SSP(asyncio.BufferedProtocol):
            def __init__(self):
                self._buf = bytearray(65536)
                self._view = memoryview(self._buf)
                self._hs = False
                incoming = ssl_module.MemoryBIO()
                outgoing = ssl_module.MemoryBIO()
                self._sslobj = sslcontext.wrap_bio(
                    incoming,
                    outgoing,
                    server_side=True,
                )
                self._incoming = incoming
                self._outgoing = outgoing

            def get_buffer(self, n):
                return self._view[:n]

            def buffer_updated(self, n):
                self._incoming.write(self._buf[:n])
                if hasattr(self, "_wrapper") and self._wrapper._closing:
                    self._wrapper._start_shutdown()
                elif not self._hs:
                    self._h()
                else:
                    self._r()

            def connection_made(self, t):
                self._raw_t = t
                self._ap = protocol_factory()
                self._wrapper = _SSLTransportWrapper(
                    self,
                    self._raw_t,
                    ssl_module,
                    shutdown_timeout=ssl_shutdown_timeout,
                    loop=self_loop,
                )
                self._h()

            def connection_lost(self, e):
                self._ap.connection_lost(e)

            def eof_received(self):
                self._ap.eof_received()
                return False

            def pause_writing(self):
                # Pause SSL layer writing - this is called when the transport's
                # write buffer exceeds the high-water mark
                self._ssl_writing_paused = True
                if hasattr(self, "_ap") and hasattr(self._ap, "pause_writing"):
                    try:
                        self._ap.pause_writing()
                    except Exception:
                        logger.exception("Unhandled exception in event loop callback")

            def resume_writing(self):
                # Resume SSL layer writing - this is called when the transport's
                # write buffer drains below the low-water mark
                self._ssl_writing_paused = False
                self._write_wants_write = False
                # BUG-375 / BUG-468: flush buffered plaintext BEFORE notifying
                # the application protocol so any synchronous write() inside
                # resume_writing() cannot bypass older queued bytes.
                if hasattr(self, "_wrapper") and self._wrapper is not None:
                    self._wrapper._flush_write_buffer()
                self._f()
                if (
                    hasattr(self, "_wrapper")
                    and self._wrapper is not None
                    and self._wrapper._closing
                    and not self._wrapper._write_buffer
                ):
                    self._wrapper._start_shutdown()
                    return
                if hasattr(self, "_ap") and hasattr(self._ap, "resume_writing"):
                    try:
                        self._ap.resume_writing()
                    except Exception:
                        logger.exception("Unhandled exception in event loop callback")

            def _h(self):
                try:
                    self._sslobj.do_handshake()
                except ssl_module.SSLWantReadError:
                    self._f()
                except ssl_module.SSLWantWriteError:
                    self._f()
                except Exception:
                    logger.exception(
                        "Unhandled exception during SSL handshake in SSLProtocolSource"
                    )
                    self._raw_t.close()
                else:
                    self._hs = True
                    self._f()
                    self._ap.connection_made(self._wrapper)

            def _r(self):
                chunks = []
                got_eof = False
                while True:
                    try:
                        d = self._sslobj.read(65536)
                    except ssl_module.SSLWantReadError:
                        break
                    except ssl_module.SSLEOFError:
                        # Peer sent close_notify
                        got_eof = True
                        break
                    except (ssl_module.SSLSyscallError, ssl_module.SSLError):
                        got_eof = True
                        break
                    if not d:
                        got_eof = True
                        break
                    chunks.append(d)
                if chunks:
                    self._ap.data_received(b"".join(chunks))
                if (
                    getattr(self, "_write_wants_read", False)
                    and hasattr(self, "_wrapper")
                    and self._wrapper is not None
                ):
                    self._write_wants_read = False
                    self._wrapper._flush_write_buffer()
                    self._f()
                    if self._wrapper._closing and not self._wrapper._write_buffer:
                        self._wrapper._start_shutdown()
                if got_eof:
                    try:
                        self._ap.eof_received()
                    except Exception:
                        logger.exception(
                            "Unhandled exception in app_protocol.eof_received"
                        )
                    if hasattr(self, "_wrapper"):
                        self._wrapper._start_shutdown()

            def _f(self):
                d = self._outgoing.read()
                if d:
                    self._raw_t.write(d)

        kwargs = {}
        if family:
            kwargs["family"] = family
        if flags:
            kwargs["flags"] = flags
        if sock is not None:
            kwargs["sock"] = sock
        if reuse_address is not None:
            kwargs["reuse_address"] = reuse_address
        if reuse_port is not None:
            kwargs["reuse_port"] = reuse_port
        if dns_timeout is not None:
            kwargs["dns_timeout"] = dns_timeout
        srvs = await _Loop.create_server(
            self,
            SSP,
            host,
            port,
            backlog=backlog,
            **kwargs,
        )
        return Server(self, srvs, start_serving=start_serving)

    async def connect_accepted_socket(
        self,
        protocol_factory: Callable[[], asyncio.BaseProtocol],
        sock: Any,
        *,
        ssl: Any = None,
        ssl_handshake_timeout: float | None = None,
        ssl_shutdown_timeout: float | None = None,
    ) -> tuple[asyncio.Transport, asyncio.BaseProtocol]:
        # BUG-470: Accepted sockets perform a server-side TLS handshake
        # (server_side=True, no SNI), reject ssl=True, and treat ssl=False
        # as plaintext just like stdlib BaseEventLoop.connect_accepted_socket.
        if ssl is not None and ssl is not False:
            return await self._create_ssl_connection(
                protocol_factory,
                None,
                None,
                ssl=ssl,
                family=0,
                proto=0,
                flags=0,
                sock=sock,
                local_addr=None,
                server_hostname=None,
                ssl_handshake_timeout=ssl_handshake_timeout,
                ssl_shutdown_timeout=ssl_shutdown_timeout,
                happy_eyeballs_delay=None,
                interleave=None,
                all_errors=False,
                dns_timeout=None,
                server_side=True,
            )
        return await self.create_connection(
            protocol_factory,
            sock=sock,
            ssl=None,
            ssl_handshake_timeout=ssl_handshake_timeout,
            ssl_shutdown_timeout=ssl_shutdown_timeout,
        )

    async def create_unix_connection(
        self,
        protocol_factory: Callable[[], asyncio.BaseProtocol],
        path: str,
        *,
        ssl: Any = None,
        server_hostname: str | None = None,
        ssl_handshake_timeout: float | None = None,
        ssl_shutdown_timeout: float | None = None,
    ) -> tuple[asyncio.Transport, asyncio.BaseProtocol]:
        if ssl is not None:
            return await self._create_ssl_unix_connection(
                protocol_factory,
                path,
                ssl=ssl,
                server_hostname=server_hostname,
                ssl_handshake_timeout=ssl_handshake_timeout,
                ssl_shutdown_timeout=ssl_shutdown_timeout,
            )
        return await _Loop.create_unix_connection(self, protocol_factory, path, ssl=ssl)

    async def _create_ssl_unix_connection(
        self,
        protocol_factory: Callable[[], asyncio.BaseProtocol],
        path: str,
        *,
        ssl: Any,
        server_hostname: str | None,
        ssl_handshake_timeout: float | None = None,
        ssl_shutdown_timeout: float | None = None,
    ) -> tuple[asyncio.Transport, asyncio.BaseProtocol]:
        self_loop = self
        import ssl as ssl_module

        sslcontext = ssl
        sni = server_hostname or None

        incoming = ssl_module.MemoryBIO()
        outgoing = ssl_module.MemoryBIO()
        sslobj = sslcontext.wrap_bio(
            incoming,
            outgoing,
            server_side=False,
            server_hostname=sni,
        )

        waiter = self.create_future()
        app_protocol = protocol_factory()
        wrapper_holder: list[Any] = [None]

        class SP(asyncio.BufferedProtocol):
            def __init__(self):
                self._buf = bytearray(65536)
                self._view = memoryview(self._buf)
                self._hs = False
                self._sslobj = sslobj
                self._incoming = incoming
                self._outgoing = outgoing
                self._ap = app_protocol
                self._ssl_writing_paused = False
                self._app_connected = False
                self._connection_lost_called = False

            def get_buffer(self, n):
                return self._view[:n]

            def buffer_updated(self, n):
                if self._incoming is None:
                    return
                self._incoming.write(self._buf[:n])
                if hasattr(self, "_wrapper") and self._wrapper._closing:
                    self._wrapper._start_shutdown()
                elif not self._hs:
                    self._h()
                else:
                    self._r()

            def connection_made(self, t):
                self._raw_t = t
                self._wrapper = _SSLTransportWrapper(
                    self,
                    t,
                    ssl_module,
                    shutdown_timeout=ssl_shutdown_timeout,
                    loop=self_loop,
                )
                wrapper_holder[0] = self._wrapper
                self._h()

            def connection_lost(self, e):
                if hasattr(self, "_wrapper") and self._wrapper is not None:
                    if self._wrapper._shutdown_timeout_handle is not None:
                        self._wrapper._shutdown_timeout_handle.cancel()
                        self._wrapper._shutdown_timeout_handle = None
                if not waiter.done():
                    exc = e() if isinstance(e, type) else e
                    waiter.set_exception(
                        exc or ConnectionResetError("TLS handshake failed")
                    )
                if self._app_connected and not self._connection_lost_called:
                    self._connection_lost_called = True
                    try:
                        self._ap.connection_lost(e)
                    except Exception:
                        logger.exception("Unhandled exception in event loop callback")
                # Release references that would keep the SSLContext
                # alive after the connection is fully closed (so the
                # caller can drop the only remaining strong reference
                # without keeping the SSLContext alive).
                self._sslobj = None
                self._incoming = None
                self._outgoing = None

            def eof_received(self):
                if not self._hs:
                    if not waiter.done():
                        waiter.set_exception(
                            ConnectionResetError("TLS handshake failed")
                        )
                    return False
                if not self._app_connected:
                    return False
                try:
                    return self._ap.eof_received()
                except Exception:
                    return False

            def pause_writing(self):
                # Pause SSL layer writing - this is called when the transport's
                # write buffer exceeds the high-water mark
                self._ssl_writing_paused = True
                if hasattr(self, "_ap") and hasattr(self._ap, "pause_writing"):
                    try:
                        self._ap.pause_writing()
                    except Exception:
                        logger.exception("Unhandled exception in event loop callback")

            def resume_writing(self):
                # Resume SSL layer writing - this is called when the transport's
                # write buffer drains below the low-water mark
                self._ssl_writing_paused = False
                self._write_wants_write = False
                # BUG-375 / BUG-468: flush buffered plaintext BEFORE notifying
                # the application protocol so any synchronous write() inside
                # resume_writing() cannot bypass older queued bytes.
                if hasattr(self, "_wrapper") and self._wrapper is not None:
                    self._wrapper._flush_write_buffer()
                self._f()
                if (
                    hasattr(self, "_wrapper")
                    and self._wrapper is not None
                    and self._wrapper._closing
                    and not self._wrapper._write_buffer
                ):
                    self._wrapper._start_shutdown()
                    return
                if hasattr(self, "_ap") and hasattr(self._ap, "resume_writing"):
                    try:
                        self._ap.resume_writing()
                    except Exception:
                        logger.exception("Unhandled exception in event loop callback")

            def _h(self):
                try:
                    self._sslobj.do_handshake()
                except ssl_module.SSLWantReadError:
                    self._f()
                except ssl_module.SSLWantWriteError:
                    self._f()
                except Exception as exc:
                    if not waiter.done():
                        waiter.set_exception(exc)
                else:
                    self._hs = True
                    if not waiter.done():
                        waiter.set_result(None)
                    self._f()
                    self._app_connected = True
                    app_protocol.connection_made(self._wrapper)

            def _r(self):
                chunks = []
                got_eof = False
                while True:
                    try:
                        d = self._sslobj.read(65536)
                    except ssl_module.SSLWantReadError:
                        break
                    except ssl_module.SSLEOFError:
                        # Peer sent close_notify
                        got_eof = True
                        break
                    except (ssl_module.SSLSyscallError, ssl_module.SSLError):
                        got_eof = True
                        break
                    if not d:
                        got_eof = True
                        break
                    chunks.append(d)
                if chunks:
                    app_protocol.data_received(b"".join(chunks))
                if (
                    getattr(self, "_write_wants_read", False)
                    and hasattr(self, "_wrapper")
                    and self._wrapper is not None
                ):
                    self._write_wants_read = False
                    self._wrapper._flush_write_buffer()
                    self._f()
                    if self._wrapper._closing and not self._wrapper._write_buffer:
                        self._wrapper._start_shutdown()
                if got_eof:
                    try:
                        app_protocol.eof_received()
                    except Exception:
                        logger.exception(
                            "Unhandled exception in app_protocol.eof_received"
                        )
                    if hasattr(self, "_wrapper"):
                        self._wrapper._start_shutdown()

            def _f(self):
                d = self._outgoing.read()
                if d:
                    self._raw_t.write(d)

        transport, _ = await _Loop.create_unix_connection(
            self,
            SP,
            path,
        )

        try:
            # BUG-74: Use the configurable ssl_handshake_timeout
            # instead of hardcoded 60s. Default to 60s if None.
            await asyncio.wait_for(waiter, timeout=ssl_handshake_timeout or 60)
        except BaseException:
            transport.close()
            raise

        return wrapper_holder[0] or transport, app_protocol

    async def create_unix_server(
        self,
        protocol_factory: Callable[[], asyncio.BaseProtocol],
        path: str,
        *,
        backlog: int = 100,
        ssl: Any = None,
        ssl_handshake_timeout: float | None = None,
        ssl_shutdown_timeout: float | None = None,
        start_serving: bool = True,
    ) -> "Server":
        if ssl is not None:
            return await self._create_ssl_unix_server(
                protocol_factory,
                path,
                backlog=backlog,
                ssl=ssl,
                ssl_shutdown_timeout=ssl_shutdown_timeout,
                start_serving=start_serving,
            )
        srv = await _Loop.create_unix_server(
            self,
            protocol_factory,
            path,
            backlog=backlog,
        )
        # Server.__init__ installs the weakref server wrapper (BUG-376).
        return Server(self, [srv], start_serving=start_serving)

    async def _create_ssl_unix_server(
        self,
        protocol_factory: Callable[[], asyncio.BaseProtocol],
        path: str,
        *,
        backlog: int,
        ssl: Any,
        ssl_shutdown_timeout: float | None = None,
        start_serving: bool = True,
    ) -> "Server":
        self_loop = self
        import ssl as ssl_module

        sslcontext = ssl

        class SSP(asyncio.BufferedProtocol):
            def __init__(self):
                self._buf = bytearray(65536)
                self._view = memoryview(self._buf)
                self._hs = False
                incoming = ssl_module.MemoryBIO()
                outgoing = ssl_module.MemoryBIO()
                self._sslobj = sslcontext.wrap_bio(
                    incoming,
                    outgoing,
                    server_side=True,
                )
                self._incoming = incoming
                self._outgoing = outgoing

            def get_buffer(self, n):
                return self._view[:n]

            def buffer_updated(self, n):
                self._incoming.write(self._buf[:n])
                if not self._hs:
                    self._h()
                else:
                    self._r()

            def connection_made(self, t):
                self._raw_t = t
                self._ap = protocol_factory()
                self._wrapper = _SSLTransportWrapper(
                    self,
                    self._raw_t,
                    ssl_module,
                    shutdown_timeout=ssl_shutdown_timeout,
                    loop=self_loop,
                )
                self._h()

            def connection_lost(self, e):
                self._ap.connection_lost(e)

            def eof_received(self):
                self._ap.eof_received()
                return False

            def pause_writing(self):
                self._ssl_writing_paused = True
                if hasattr(self, "_ap") and hasattr(self._ap, "pause_writing"):
                    try:
                        self._ap.pause_writing()
                    except Exception:
                        logger.exception("Unhandled exception in event loop callback")

            def resume_writing(self):
                self._ssl_writing_paused = False
                self._write_wants_write = False
                if hasattr(self, "_wrapper") and self._wrapper is not None:
                    self._wrapper._flush_write_buffer()
                self._f()
                if (
                    hasattr(self, "_wrapper")
                    and self._wrapper is not None
                    and self._wrapper._closing
                    and not self._wrapper._write_buffer
                ):
                    self._wrapper._start_shutdown()
                    return
                if hasattr(self, "_ap") and hasattr(self._ap, "resume_writing"):
                    try:
                        self._ap.resume_writing()
                    except Exception:
                        logger.exception("Unhandled exception in event loop callback")

            def _h(self):
                try:
                    self._sslobj.do_handshake()
                except ssl_module.SSLWantReadError:
                    self._f()
                except ssl_module.SSLWantWriteError:
                    self._f()
                except Exception:
                    logger.exception(
                        "Unhandled exception during SSL handshake in SSLProtocolTransport"
                    )
                    self._raw_t.close()
                else:
                    self._hs = True
                    self._f()
                    self._ap.connection_made(self._wrapper)

            def _r(self):
                while True:
                    try:
                        d = self._sslobj.read(65536)
                    except ssl_module.SSLWantReadError:
                        break
                    except (ssl_module.SSLSyscallError, ssl_module.SSLError):
                        break
                    if not d:
                        break
                    self._ap.data_received(d)
                if (
                    getattr(self, "_write_wants_read", False)
                    and hasattr(self, "_wrapper")
                    and self._wrapper is not None
                ):
                    self._write_wants_read = False
                    self._wrapper._flush_write_buffer()
                    self._f()
                    if self._wrapper._closing and not self._wrapper._write_buffer:
                        self._wrapper._start_shutdown()

            def _f(self):
                d = self._outgoing.read()
                if d:
                    self._raw_t.write(d)

        srv = await _Loop.create_unix_server(
            self,
            SSP,
            path,
            backlog=backlog,
        )
        # Server.__init__ installs the weakref server wrapper (BUG-376).
        return Server(self, [srv], start_serving=start_serving)

    async def subprocess_shell(
        self,
        protocol_factory: Callable[[], asyncio.BaseProtocol],
        cmd: Any,
        *,
        stdin: Any = None,
        stdout: Any = None,
        stderr: Any = None,
        universal_newlines: bool = False,
        shell: bool = True,
        bufsize: int = 0,
        encoding: Any = None,
        errors: Any = None,
        text: Any = None,
        **kwargs: Any,
    ) -> tuple[Any, Any]:
        if not isinstance(cmd, (str, bytes, bytearray)):
            raise ValueError("cmd must be a string")
        if universal_newlines:
            raise ValueError("universal_newlines must be False")
        if not shell:
            raise ValueError("shell must be True")
        if bufsize != 0:
            raise ValueError("bufsize must be 0")
        if text:
            raise ValueError("text must be False")
        if encoding is not None:
            raise ValueError("encoding must be None")
        if errors is not None:
            raise ValueError("errors must be None")

        return await self.subprocess_exec(
            protocol_factory,
            "/bin/sh",
            "-c",
            cmd,
            stdin=stdin,
            stdout=stdout,
            stderr=stderr,
            **kwargs,
        )

    async def subprocess_exec(
        self,
        protocol_factory: Callable[[], asyncio.BaseProtocol],
        program: Any,
        *args: Any,
        stdin: Any = None,
        stdout: Any = None,
        stderr: Any = None,
        cwd: str | None = None,
        env: dict[str, str] | None = None,
        pass_fds: Any = None,
        **kwargs: Any,
    ) -> tuple[Any, Any]:
        import subprocess

        cmd = (program, *args)
        # BUG-471: Validate and invoke protocol_factory exactly once BEFORE
        # spawning Popen, propagating any factory error or invalid return
        # without executing the child process.
        if not callable(protocol_factory):
            raise TypeError("protocol_factory must be callable")
        user_protocol = protocol_factory()
        if user_protocol is None:
            raise AttributeError(
                "'NoneType' object has no attribute 'connection_made'"
            )
        orig_cm = user_protocol.connection_made
        orig_cl = getattr(user_protocol, "connection_lost", None)
        _is_stream_protocol = hasattr(user_protocol, "stdin")
        if _is_stream_protocol:
            stdin_arg = subprocess.DEVNULL if stdin is None else stdin
            stdout_arg = subprocess.DEVNULL if stdout is None else stdout
            stderr_arg = subprocess.DEVNULL if stderr is None else stderr
        else:
            # For SubprocessProtocol, default to PIPE so we can dispatch
            # pipe_data_received / pipe_connection_lost. But if user
            # explicitly passed DEVNULL/None, honor that.
            if stdin is None:
                stdin_arg = subprocess.DEVNULL
            else:
                stdin_arg = stdin
            if stdout is None:
                stdout_arg = subprocess.PIPE
            else:
                stdout_arg = stdout
            if stderr is None:
                stderr_arg = subprocess.PIPE
            else:
                stderr_arg = stderr
        popen = subprocess.Popen(
            cmd,
            stdin=stdin_arg,
            stdout=stdout_arg,
            stderr=stderr_arg,
            cwd=cwd,
            env=env,
            pass_fds=pass_fds if pass_fds is not None else (),
            **kwargs,
        )
        _subprocess_popens[popen.pid] = popen
        try:
            exit_waiters: list = []
            outer_self = self
            # pre_pipes is populated in the SubprocessStreamProtocol case
            # using the loop's connect_read_pipe/connect_write_pipe (so
            # user mocks of these methods are applied). For the
            # SubprocessProtocol case, we create pipe transports in
            # _ProtocolWrapper.connection_made instead.
            pre_pipes: dict = {}
            # bridge_target[0] is set to the user protocol in
            # _ProtocolWrapper.connection_made; the bridge protocols
            # use it to dispatch pipe events to the user protocol.
            bridge_target: list = [None]

            # For the SubprocessStreamProtocol case, pre-create the pipe
            # transports using the loop's connect_read_pipe/connect_write_pipe.
            # This is needed for test_pause_reading etc. that mock
            # connect_read_pipe to inject Mock attributes on the pipe
            # transport — our get_pipe_transport must return the same
            # transport instance so the Mock attributes are visible.
            if _is_stream_protocol:
                # Lazy target lookup: at the time we create the pipe
                # transports, the user protocol hasn't been created yet
                # (it is created by _wrapped_factory inside the C-level
                # subprocess_exec). The bridge protocol uses this holder
                # to find the user protocol at data_received time.

                class _ReadBridge(asyncio.BaseProtocol):
                    def __init__(self, fd):
                        self._fd = fd

                    def data_received(self, data):
                        target = bridge_target[0]
                        if target is not None:
                            target.pipe_data_received(self._fd, data)

                    def eof_received(self):
                        target = bridge_target[0]
                        if target is not None:
                            target.pipe_connection_lost(self._fd, None)

                    def connection_lost(self, exc):
                        target = bridge_target[0]
                        if target is not None:
                            target.pipe_connection_lost(self._fd, exc)

                class _WriteBridge(asyncio.BaseProtocol):
                    def connection_made(self, transport):
                        pass

                    def connection_lost(self, exc):
                        target = bridge_target[0]
                        if target is not None and exc is not None:
                            # Surface write errors via connection_lost on
                            # the user protocol so StreamWriter.drain can
                            # raise BrokenPipeError.
                            try:
                                target.pipe_connection_lost(0, exc)
                            except Exception:
                                logger.exception("WriteBridge connection_lost failed")
                        target = bridge_target[0]
                        if target is not None and hasattr(target, "pause_writing"):
                            target.pause_writing()

                    def resume_writing(self):
                        target = bridge_target[0]
                        if target is not None and hasattr(target, "resume_writing"):
                            target.resume_writing()

                try:
                    if popen.stdin is not None:
                        _, t = await self.connect_write_pipe(_WriteBridge, popen.stdin)
                        pre_pipes[0] = t
                    if popen.stdout is not None:

                        def make_stdout_bridge():
                            return _ReadBridge(1)

                        _, t = await self.connect_read_pipe(
                            make_stdout_bridge, popen.stdout
                        )
                        pre_pipes[1] = t
                    if popen.stderr is not None:

                        def make_stderr_bridge():
                            return _ReadBridge(2)

                        _, t = await self.connect_read_pipe(
                            make_stderr_bridge, popen.stderr
                        )
                        pre_pipes[2] = t
                except NotImplementedError:
                    # Our C-level loop doesn't implement connect_*_pipe.
                    # Fall back to creating pipes via _ReadPipeTransport/
                    # _WritePipeTransport in _ProtocolWrapper.connection_made.
                    pre_pipes = {}
                except BaseException:
                    pre_pipes = {}
                    raise

            class _ReadPipeTransport:
                """Async read pipe transport backed by a Popen file fd.

                Implements the transport half of asyncio.streams.StreamReader
                for a subprocess pipe. Reads from the fd into a buffer and
                feeds bytes to the protocol via pipe_data_received(fd, data);
                signals EOF via pipe_connection_lost(fd, None).
                """

                def __init__(self, loop, fd, pipe_fd, file_obj=None):
                    self._loop = loop
                    self._fd = fd
                    self._pipe_fd = pipe_fd
                    self._file_obj = file_obj
                    self._protocol = None
                    self._closing = False
                    self._closed = False
                    self._eof = False
                    self._paused = False
                    self._lost_notified = False
                    self._loop.add_reader(fd, self._on_readable)

                def set_protocol(self, protocol):
                    self._protocol = protocol

                def get_protocol(self):
                    return self._protocol

                def is_closing(self):
                    return self._closing or self._closed

                def is_reading(self):
                    return not self._paused and not self._closed and not self._eof

                def pause_reading(self):
                    if self._closed or self._paused:
                        return
                    self._paused = True
                    try:
                        self._loop.remove_reader(self._fd)
                    except Exception:
                        logger.exception("ReadPipeTransport.pause_reading failed")

                def resume_reading(self):
                    if self._closed or self._eof or not self._paused:
                        return
                    self._paused = False
                    try:
                        self._loop.add_reader(self._fd, self._on_readable)
                    except Exception:
                        logger.exception("ReadPipeTransport.resume_reading failed")

                def _close_file(self):
                    if self._file_obj is not None and not getattr(
                        self._file_obj, "closed", False
                    ):
                        try:
                            self._file_obj.close()
                        except Exception:
                            logger.debug(
                                "ReadPipeTransport: file close failed",
                                exc_info=True,
                            )

                def _notify_connection_lost(self, exc):
                    if self._lost_notified:
                        return
                    self._lost_notified = True
                    proto = self._protocol
                    if proto is not None:
                        try:
                            proto.pipe_connection_lost(self._pipe_fd, exc)
                        except Exception:
                            logger.exception(
                                "ReadPipeTransport: pipe_connection_lost failed"
                            )

                def close(self):
                    if self._closed:
                        return
                    self._closing = True
                    self._closed = True
                    self._paused = False
                    try:
                        self._loop.remove_reader(self._fd)
                    except Exception:
                        logger.exception("ReadPipeTransport.close failed")
                    self._close_file()
                    if not self._loop.is_closed():
                        self._loop.call_soon(self._notify_connection_lost, None)
                    else:
                        self._notify_connection_lost(None)

                def _on_readable(self):
                    if self._eof or self._closed or self._paused:
                        try:
                            self._loop.remove_reader(self._fd)
                        except Exception:
                            logger.exception(
                                "ReadPipeTransport._on_readable: remove_reader failed at EOF"
                            )
                        return
                    proto = self._protocol
                    try:
                        import os as _os

                        data = _os.read(self._fd, 65536)
                    except BlockingIOError:
                        if not self._paused and not self._closed and not self._eof:
                            try:
                                self._loop.add_reader(self._fd, self._on_readable)
                            except Exception:
                                logger.exception(
                                    "ReadPipeTransport._on_readable: re-arm after BlockingIOError failed"
                                )
                        return
                    except OSError as exc:
                        # BUG-482: Propagate read OSError to pipe_connection_lost
                        # instead of masquerading it as clean EOF.
                        self._eof = True
                        try:
                            self._loop.remove_reader(self._fd)
                        except Exception:
                            logger.exception(
                                "ReadPipeTransport._on_readable: remove_reader on OSError failed"
                            )
                        self._close_file()
                        self._notify_connection_lost(exc)
                        return
                    if not data:
                        self._eof = True
                        try:
                            self._loop.remove_reader(self._fd)
                        except Exception:
                            logger.exception(
                                "ReadPipeTransport._on_readable: remove_reader on EOF failed"
                            )
                        self._close_file()
                        self._notify_connection_lost(None)
                        return
                    if proto is not None:
                        try:
                            proto.pipe_data_received(self._pipe_fd, data)
                        except Exception:
                            logger.exception(
                                "ReadPipeTransport._on_readable: pipe_data_received failed"
                            )
                    # BUG-482: Only re-arm when not paused, closed, or at EOF
                    # (pipe_data_received may have called pause_reading()).
                    if not self._paused and not self._closed and not self._eof:
                        try:
                            self._loop.add_reader(self._fd, self._on_readable)
                        except Exception:
                            logger.exception(
                                "ReadPipeTransport._on_readable: re-arm after read failed"
                            )

            class _WritePipeTransport:
                """Async write pipe transport backed by a Popen file fd.

                Implements the transport half of asyncio.streams.StreamWriter
                for a subprocess stdin pipe. Buffers writes; flushes them via
                the underlying Popen file object in a worker thread (so the
                event loop is not blocked when the kernel pipe buffer is
                full). Raises BrokenPipeError/ConnectionResetError from
                drain() when the child has closed the pipe.
                """

                def __init__(self, loop, fd, popen_obj):
                    self._loop = loop
                    self._fd = fd
                    self._popen = popen_obj
                    self._protocol = None
                    self._buffer = bytearray()
                    self._lock = threading.Lock()
                    self._flush_lock = threading.Lock()
                    self._closing = False
                    self._closed = False
                    self._eof_pending = False
                    self._lost_notified = False

                def set_protocol(self, protocol):
                    self._protocol = protocol

                def get_protocol(self):
                    return self._protocol

                def is_closing(self):
                    return self._closing or self._closed

                def get_write_buffer_size(self):
                    with self._lock:
                        return len(self._buffer)

                def _notify_connection_lost(self, exc):
                    if self._lost_notified:
                        return
                    self._lost_notified = True
                    proto = self._protocol
                    if proto is not None:
                        try:
                            proto.pipe_connection_lost(0, exc)
                        except Exception:
                            logger.exception(
                                "WritePipeTransport: pipe_connection_lost failed"
                            )

                def _close_stdin_and_notify(self, exc):
                    if self._closed:
                        return
                    self._closing = True
                    self._closed = True
                    try:
                        if (
                            self._popen.stdin is not None
                            and not self._popen.stdin.closed
                        ):
                            self._popen.stdin.close()
                    except Exception:
                        logger.exception("WritePipeTransport.close: stdin close failed")
                    if not self._loop.is_closed():
                        try:
                            self._loop.call_soon_threadsafe(
                                self._notify_connection_lost, exc
                            )
                        except RuntimeError:
                            logger.debug(
                                "WritePipeTransport: loop closed before notification",
                                exc_info=True,
                            )
                    else:
                        self._notify_connection_lost(exc)

                def close(self):
                    if self._closed:
                        return
                    self._closing = True
                    with self._lock:
                        self._buffer.clear()
                        self._eof_pending = False
                    self._close_stdin_and_notify(None)

                def can_write_eof(self):
                    return True

                def write_eof(self):
                    # BUG-482: Implement write_eof() matching can_write_eof() == True.
                    if self._closed or self._closing:
                        return
                    self._closing = True
                    with self._lock:
                        has_data = bool(self._buffer)
                        if has_data:
                            self._eof_pending = True
                    if not has_data:
                        self._close_stdin_and_notify(None)
                        return
                    if not self._loop.is_closed():
                        def _flush_and_eof():
                            try:
                                self.flush()
                            except OSError as exc:
                                self._close_stdin_and_notify(exc)

                        try:
                            self._loop.run_in_executor(None, _flush_and_eof)
                        except RuntimeError:
                            self._close_stdin_and_notify(None)
                    else:
                        self._close_stdin_and_notify(None)

                def write(self, data):
                    if self._closed or self._closing:
                        return
                    with self._lock:
                        self._buffer.extend(data)

                def flush(self):
                    # BUG-482: Synchronize snapshot/clear under _lock and loop
                    # so data appended concurrently while write() blocks is
                    # never lost.
                    with self._flush_lock:
                        should_close = False
                        while True:
                            with self._lock:
                                if self._closed:
                                    return
                                if not self._buffer:
                                    should_close = self._eof_pending
                                    self._eof_pending = False
                                    break
                                chunk = bytes(self._buffer)
                                self._buffer.clear()
                            self._popen.stdin.write(chunk)
                            self._popen.stdin.flush()
                        if should_close:
                            self._close_stdin_and_notify(None)

            class _TransportWrapper:
                def __init__(self, transport, outer_protocol=None):
                    self._transport = transport
                    self._popen = popen
                    self._outer_protocol = outer_protocol
                    self._pipe_transports = {}

                def __getattr__(self, name):
                    return getattr(self._transport, name)

                def get_extra_info(self, name, default=None):
                    if name == "subprocess":
                        return popen
                    getter = getattr(self._transport, "get_extra_info", None)
                    if getter is not None:
                        return getter(name, default)
                    return default


                def get_pipe_transport(self, fd):
                    if hasattr(self, "_pipes") and fd in self._pipes:
                        return self._pipes[fd]
                    cached = self._pipe_transports.get(fd)
                    if cached is not None:
                        return cached
                    if fd == 0 and popen.stdin is not None:
                        tr = _WritePipeTransport(
                            outer_self, popen.stdin.fileno(), popen
                        )
                    elif fd == 1 and popen.stdout is not None:
                        tr = _ReadPipeTransport(
                            outer_self,
                            popen.stdout.fileno(),
                            fd,
                            file_obj=popen.stdout,
                        )
                    elif fd == 2 and popen.stderr is not None:
                        tr = _ReadPipeTransport(
                            outer_self,
                            popen.stderr.fileno(),
                            fd,
                            file_obj=popen.stderr,
                        )
                    else:
                        return None
                    if self._outer_protocol is not None:
                        tr.set_protocol(self._outer_protocol)
                    self._pipe_transports[fd] = tr
                    return tr

                def is_closing(self):
                    return self._transport.is_closing()

                def close(self):
                    # BUG-472: Close all pipe transports across every cache
                    # (deduplicated) before closing underlying Popen streams
                    # and the native transport.
                    seen: set[int] = set()
                    pipe_iterables = (
                        getattr(self, "_pipes", {}).values(),
                        self._pipe_transports.values(),
                        getattr(self, "_proto_pipe_transports", ()),
                    )
                    for iterable in pipe_iterables:
                        for tr in iterable:
                            if tr is None or id(tr) in seen:
                                continue
                            seen.add(id(tr))
                            try:
                                tr.close()
                            except Exception:
                                logger.exception(
                                    "TransportWrapper.close: child transport close failed"
                                )
                    if popen is not None:
                        for pipe in (popen.stdin, popen.stdout, popen.stderr):
                            if pipe is not None and not getattr(pipe, "closed", False):
                                try:
                                    pipe.close()
                                except Exception:
                                    logger.debug(
                                        "TransportWrapper.close: popen pipe close failed",
                                        exc_info=True,
                                    )
                    self._transport.close()

                def get_pid(self):
                    return self._transport.get_pid()

                def get_returncode(self):
                    return self._transport.get_returncode()

                def kill(self):
                    self._transport.kill()

                def terminate(self):
                    self._transport.terminate()

                def send_signal(self, sig):
                    self._transport.send_signal(sig)

                @property
                def _popen(self):
                    return popen

                @_popen.setter
                def _popen(self, val):
                    nonlocal popen
                    popen = val

                async def _wait(self):
                    rc = self.get_returncode()
                    if rc is not None:
                        return rc
                    waiter = outer_self.create_future()
                    exit_waiters.append(waiter)
                    return await waiter

            def _wrapped_factory():
                class _ProtocolWrapper:
                    __slots__ = ("_proto", "_transport_holder", "_shared_wrapper")

                    def __init__(self):
                        self._proto = user_protocol
                        self._transport_holder = [None]
                        self._shared_wrapper = None

                    def __getattr__(self, name):
                        return getattr(self._proto, name)

                    def connection_made(self, transport):
                        wrapper = _TransportWrapper(
                            transport, outer_protocol=self._proto
                        )
                        wrapper._pipes = pre_pipes
                        self._transport_holder[0] = wrapper
                        self._shared_wrapper = wrapper
                        # Wire the bridge target for the pre-created pipe
                        # transports to forward events to the user protocol.
                        if bridge_target[0] is None:
                            bridge_target[0] = self._proto
                        orig_cm(wrapper)
                        # Replace _drain_helper on the user's protocol with
                        # one that flushes our write pipe transport in a
                        # worker thread (so the event loop isn't blocked
                        # when the kernel pipe buffer is full and that
                        # surfaces BrokenPipeError when the child exited).
                        # Only do this when the protocol is a stream
                        # protocol (has stdin/stdout/stderr attributes).
                        inner_proto = getattr(self._proto, "stdin", None)
                        if inner_proto is not None:
                            inner_tr = getattr(inner_proto, "_transport", None)
                            if isinstance(inner_tr, _WritePipeTransport):

                                async def _patched_drain_helper():
                                    # BUG-482: Use the loop's persistent default
                                    # executor (via run_in_executor / wrap_future)
                                    # instead of spawning a daemon thread per
                                    # drain and signaling futures unguarded.
                                    if (
                                        inner_tr._closed
                                        or inner_tr.get_write_buffer_size() == 0
                                    ):
                                        return
                                    loop = inner_tr._loop
                                    if loop.is_closed():
                                        return
                                    await loop.run_in_executor(None, inner_tr.flush)

                                self._proto._drain_helper = _patched_drain_helper
                        else:
                            # The protocol is a plain SubprocessProtocol
                            # (not a SubprocessStreamProtocol). Set up
                            # pipe readers/writers ourselves that call
                            # pipe_data_received and pipe_connection_lost
                            # directly on the user's protocol.
                            proto_pipe_transports: list = []
                            pipe_specs = []
                            if popen is not None:
                                # stdout → child fd 1
                                if getattr(popen, "stdout", None) is not None:
                                    pipe_specs.append((1, popen.stdout))
                                # stderr → child fd 2
                                if getattr(popen, "stderr", None) is not None:
                                    pipe_specs.append((2, popen.stderr))
                                # stdin → child fd 0
                                if getattr(popen, "stdin", None) is not None:
                                    pipe_specs.append((0, popen.stdin))
                            for child_fd, file_obj in pipe_specs:
                                try:
                                    parent_fd = file_obj.fileno()
                                except Exception:
                                    continue
                                # If the file object is a BufferedReader
                                # it's a read pipe; BufferedWriter is
                                # a write pipe.
                                if hasattr(file_obj, "read"):
                                    tr = _ReadPipeTransport(
                                        outer_self,
                                        parent_fd,
                                        child_fd,
                                        file_obj=file_obj,
                                    )
                                else:
                                    tr = _WritePipeTransport(
                                        outer_self, parent_fd, popen
                                    )
                                tr.set_protocol(self._proto)
                                proto_pipe_transports.append(tr)
                            wrapper._proto_pipe_transports = proto_pipe_transports

                    def connection_lost(self, exc):
                        try:
                            if orig_cl is not None:
                                orig_cl(exc)
                        finally:
                            held = self._transport_holder[0]
                            rc = None
                            if held is not None:
                                try:
                                    rc = held.get_returncode()
                                except BaseException:
                                    rc = None
                            if rc is None:
                                rc = -1
                            for waiter in exit_waiters:
                                if not waiter.done():
                                    waiter.set_result(rc)

                return _ProtocolWrapper()

            transport, protocol_wrapper = await _Loop.subprocess_exec(
                self,
                _wrapped_factory,
                pid=popen.pid,
            )
            # Reuse the wrapper that connection_made already wired up, so
            # cached pipe transports (with the protocol bound) are visible
            # from outside the protocol_factory closure.
            wrapper = protocol_wrapper._shared_wrapper
            if wrapper is None:
                wrapper = _TransportWrapper(transport, outer_protocol=user_protocol)
            # BUG-471: Return the user's actual protocol instance, not the
            # internal _ProtocolWrapper.
            return wrapper, user_protocol
        except BaseException:
            for pipe in (popen.stdin, popen.stdout, popen.stderr):
                if pipe is not None:
                    try:
                        pipe.close()
                    except Exception:
                        logger.debug(
                            "subprocess_exec cleanup: pipe close failed",
                            exc_info=True,
                        )
            if popen.poll() is None:
                popen.kill()
                popen.wait()
            raise
        finally:
            _subprocess_popens.pop(popen.pid, None)


import warnings

with warnings.catch_warnings():
    warnings.simplefilter("ignore", DeprecationWarning)

    class EventLoopPolicy(asyncio.DefaultEventLoopPolicy):
        """Event loop policy for Talyn."""

        def new_event_loop(self) -> Loop:
            """Create and return a new Talyn event loop."""
            return Loop()

        def get_default_event_loop_policy(self) -> "EventLoopPolicy":
            """Return the default event loop policy for unittest compatibility."""
            return self


class PseudoSocket:
    def __init__(self, fd, family, type, proto=0):
        self._fd = fd
        self._family = family
        self._type = type
        self._proto = proto

    def fileno(self):
        return self._fd

    @property
    def family(self):
        return self._family

    @property
    def type(self):
        return self._type

    @property
    def proto(self):
        return self._proto

    def getsockname(self):
        tmp = socket.fromfd(self._fd, self._family, self._type)
        try:
            return tmp.getsockname()
        finally:
            tmp.close()

    def getpeername(self):
        tmp = socket.fromfd(self._fd, self._family, self._type)
        try:
            return tmp.getpeername()
        finally:
            tmp.close()

    def setblocking(self, blocking):
        pass

    def close(self):
        pass

    def __repr__(self):
        return f"<PseudoSocket fd={self._fd}, family={self._family}, type={self._type}>"

