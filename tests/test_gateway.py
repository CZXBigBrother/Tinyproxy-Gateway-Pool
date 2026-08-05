from __future__ import annotations

import asyncio
import base64

import pytest

from proxy_service.gateway import ProxyGateway
from proxy_service.pool import ProxyPool


def basic(username: str, password: str) -> str:
    token = base64.b64encode(f"{username}:{password}".encode()).decode()
    return f"Basic {token}"


async def server_port(server: asyncio.Server) -> int:
    sockets = server.sockets
    assert sockets
    return int(sockets[0].getsockname()[1])


@pytest.mark.asyncio
async def test_gateway_rejects_bad_credentials() -> None:
    pool = ProxyPool()
    gateway = ProxyGateway(
        pool,
        host="127.0.0.1",
        port=0,
        username="client",
        password="secret",
        upstream_username="",
        upstream_password="",
        header_timeout_seconds=2,
    )
    await gateway.start()
    assert gateway._server is not None
    port = await server_port(gateway._server)
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    writer.write(b"GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n")
    await writer.drain()
    response = await reader.read()
    writer.close()
    await writer.wait_closed()
    await gateway.close()

    assert response.startswith(b"HTTP/1.1 407")
    assert b"Proxy-Authenticate: Basic" in response


@pytest.mark.asyncio
async def test_gateway_routes_http_and_rewrites_upstream_auth() -> None:
    received: list[bytes] = []

    async def fake_tinyproxy(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        received.append(await reader.readuntil(b"\r\n\r\n"))
        writer.write(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK")
        await writer.drain()
        writer.close()
        await writer.wait_closed()

    upstream_server = await asyncio.start_server(fake_tinyproxy, "127.0.0.1", 0)
    upstream_port = await server_port(upstream_server)
    pool = ProxyPool()
    await pool.heartbeat("node-a", "127.0.0.1", upstream_port)
    gateway = ProxyGateway(
        pool,
        host="127.0.0.1",
        port=0,
        username="client",
        password="secret",
        upstream_username="upstream",
        upstream_password="node-secret",
        header_timeout_seconds=2,
    )
    await gateway.start()
    assert gateway._server is not None
    gateway_port = await server_port(gateway._server)

    reader, writer = await asyncio.open_connection("127.0.0.1", gateway_port)
    request = (
        "GET http://example.com/path HTTP/1.1\r\n"
        "Host: example.com\r\n"
        f"Proxy-Authorization: {basic('client', 'secret')}\r\n"
        "Connection: keep-alive\r\n\r\n"
    )
    writer.write(request.encode())
    await writer.drain()
    response = await reader.read()
    writer.close()
    await writer.wait_closed()

    await gateway.close()
    upstream_server.close()
    await upstream_server.wait_closed()

    assert response.endswith(b"OK")
    assert len(received) == 1
    assert f"Proxy-Authorization: {basic('upstream', 'node-secret')}".encode() in received[0]
    assert basic("client", "secret").encode() not in received[0]
    assert b"Connection: close" in received[0]


@pytest.mark.asyncio
async def test_gateway_connect_tunnel() -> None:
    async def fake_tinyproxy(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        await reader.readuntil(b"\r\n\r\n")
        writer.write(b"HTTP/1.1 200 Connection established\r\n\r\n")
        await writer.drain()
        payload = await reader.readexactly(4)
        writer.write(payload.upper())
        await writer.drain()
        writer.close()
        await writer.wait_closed()

    upstream_server = await asyncio.start_server(fake_tinyproxy, "127.0.0.1", 0)
    upstream_port = await server_port(upstream_server)
    pool = ProxyPool()
    await pool.heartbeat("node-a", "127.0.0.1", upstream_port)
    gateway = ProxyGateway(
        pool,
        host="127.0.0.1",
        port=0,
        username="client",
        password="secret",
        upstream_username="",
        upstream_password="",
        header_timeout_seconds=2,
    )
    await gateway.start()
    assert gateway._server is not None
    gateway_port = await server_port(gateway._server)

    reader, writer = await asyncio.open_connection("127.0.0.1", gateway_port)
    writer.write(
        (
            "CONNECT example.com:443 HTTP/1.1\r\n"
            "Host: example.com:443\r\n"
            f"Proxy-Authorization: {basic('client', 'secret')}\r\n\r\n"
        ).encode()
    )
    await writer.drain()
    response_header = await reader.readuntil(b"\r\n\r\n")
    writer.write(b"ping")
    await writer.drain()
    tunneled = await reader.readexactly(4)
    writer.close()
    await writer.wait_closed()

    await gateway.close()
    upstream_server.close()
    await upstream_server.wait_closed()

    assert response_header.startswith(b"HTTP/1.1 200")
    assert tunneled == b"PING"

