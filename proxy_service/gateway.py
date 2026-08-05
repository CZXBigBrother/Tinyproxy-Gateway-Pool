from __future__ import annotations

import asyncio
import base64
import hmac
import logging
from contextlib import suppress

from .pool import ProxyNode, ProxyPool

logger = logging.getLogger(__name__)

MAX_HEADER_BYTES = 64 * 1024


def _basic_value(username: str, password: str) -> str:
    raw = f"{username}:{password}".encode("utf-8")
    return "Basic " + base64.b64encode(raw).decode("ascii")


def _split_header(data: bytes) -> tuple[bytes, list[tuple[bytes, bytes]]]:
    lines = data[:-4].split(b"\r\n")
    if not lines or len(lines[0].split(b" ", 2)) != 3:
        raise ValueError("invalid HTTP request line")
    headers: list[tuple[bytes, bytes]] = []
    for line in lines[1:]:
        name, separator, value = line.partition(b":")
        if not separator or not name:
            raise ValueError("invalid HTTP header")
        headers.append((name.strip(), value.strip()))
    return lines[0], headers


def _header_value(headers: list[tuple[bytes, bytes]], wanted: bytes) -> bytes | None:
    wanted = wanted.lower()
    for name, value in headers:
        if name.lower() == wanted:
            return value
    return None


def _rewrite_request(
    request_line: bytes,
    headers: list[tuple[bytes, bytes]],
    *,
    upstream_authorization: str | None,
    close_http_connection: bool,
) -> bytes:
    excluded = {b"proxy-authorization"}
    if close_http_connection:
        excluded.update({b"connection", b"proxy-connection"})
    output = [request_line]
    output.extend(name + b": " + value for name, value in headers if name.lower() not in excluded)
    if upstream_authorization:
        output.append(b"Proxy-Authorization: " + upstream_authorization.encode("ascii"))
    if close_http_connection:
        output.extend((b"Connection: close", b"Proxy-Connection: close"))
    return b"\r\n".join(output) + b"\r\n\r\n"


async def _write_response(writer: asyncio.StreamWriter, status: int, reason: str, headers: list[str] | None = None) -> None:
    lines = [f"HTTP/1.1 {status} {reason}", "Connection: close", "Content-Length: 0"]
    if headers:
        lines.extend(headers)
    writer.write(("\r\n".join(lines) + "\r\n\r\n").encode("ascii"))
    await writer.drain()


async def _copy(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    try:
        while data := await reader.read(64 * 1024):
            writer.write(data)
            await writer.drain()
    except (ConnectionError, OSError):
        pass
    finally:
        with suppress(Exception):
            writer.write_eof()


async def _relay(
    client_reader: asyncio.StreamReader,
    client_writer: asyncio.StreamWriter,
    upstream_reader: asyncio.StreamReader,
    upstream_writer: asyncio.StreamWriter,
) -> None:
    tasks = {
        asyncio.create_task(_copy(client_reader, upstream_writer)),
        asyncio.create_task(_copy(upstream_reader, client_writer)),
    }
    done, pending = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
    for task in pending:
        task.cancel()
    await asyncio.gather(*done, *pending, return_exceptions=True)


class ProxyGateway:
    def __init__(
        self,
        pool: ProxyPool,
        *,
        host: str,
        port: int,
        username: str,
        password: str,
        upstream_username: str,
        upstream_password: str,
        header_timeout_seconds: int,
    ) -> None:
        self.pool = pool
        self.host = host
        self.port = port
        self.expected_authorization = _basic_value(username, password).encode("ascii")
        self.upstream_authorization = (
            _basic_value(upstream_username, upstream_password) if upstream_username else None
        )
        self.header_timeout_seconds = header_timeout_seconds
        self._server: asyncio.Server | None = None

    async def start(self) -> None:
        self._server = await asyncio.start_server(
            self._handle_client,
            self.host,
            self.port,
            limit=MAX_HEADER_BYTES,
        )
        logger.info("proxy gateway listening on %s:%s", self.host, self.port)

    async def close(self) -> None:
        if self._server is None:
            return
        self._server.close()
        await self._server.wait_closed()
        self._server = None

    async def _connect_upstream(self) -> tuple[ProxyNode, asyncio.StreamReader, asyncio.StreamWriter] | None:
        for node in await self.pool.candidates():
            try:
                reader, writer = await asyncio.wait_for(
                    asyncio.open_connection(node.host, node.port),
                    timeout=5,
                )
                return node, reader, writer
            except (OSError, asyncio.TimeoutError):
                await self.pool.remove_if_unchanged(node)
                logger.warning("gateway removed failed node %s", node.node_id)
        return None

    async def _handle_client(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        peer = writer.get_extra_info("peername")
        upstream_writer: asyncio.StreamWriter | None = None
        try:
            try:
                raw_header = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), self.header_timeout_seconds)
            except (asyncio.IncompleteReadError, asyncio.LimitOverrunError, asyncio.TimeoutError):
                await _write_response(writer, 400, "Bad Request")
                return
            if len(raw_header) > MAX_HEADER_BYTES:
                await _write_response(writer, 431, "Request Header Fields Too Large")
                return

            try:
                request_line, headers = _split_header(raw_header)
            except ValueError:
                await _write_response(writer, 400, "Bad Request")
                return

            authorization = _header_value(headers, b"proxy-authorization")
            if authorization is None or not hmac.compare_digest(authorization, self.expected_authorization):
                await _write_response(
                    writer,
                    407,
                    "Proxy Authentication Required",
                    ['Proxy-Authenticate: Basic realm="proxy-pool"'],
                )
                return

            upstream = await self._connect_upstream()
            if upstream is None:
                await _write_response(writer, 503, "No Proxy Node Available")
                return
            node, upstream_reader, upstream_writer = upstream

            method = request_line.split(b" ", 1)[0].upper()
            rewritten = _rewrite_request(
                request_line,
                headers,
                upstream_authorization=self.upstream_authorization,
                close_http_connection=method != b"CONNECT",
            )
            upstream_writer.write(rewritten)
            await upstream_writer.drain()
            logger.info("proxy request from %s routed through %s", peer, node.node_id)
            await _relay(reader, writer, upstream_reader, upstream_writer)
        except (ConnectionError, OSError):
            logger.debug("proxy client connection ended", exc_info=True)
        except Exception:
            logger.exception("unexpected proxy gateway error")
            with suppress(Exception):
                await _write_response(writer, 502, "Bad Gateway")
        finally:
            if upstream_writer is not None:
                upstream_writer.close()
                with suppress(Exception):
                    await upstream_writer.wait_closed()
            writer.close()
            with suppress(Exception):
                await writer.wait_closed()

