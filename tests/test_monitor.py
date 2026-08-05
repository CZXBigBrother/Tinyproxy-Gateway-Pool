from __future__ import annotations

import asyncio

import pytest

from proxy_service.monitor import PoolMonitor
from proxy_service.pool import ProxyPool


@pytest.mark.asyncio
async def test_monitor_removes_unreachable_node() -> None:
    temporary = await asyncio.start_server(lambda _r, _w: None, "127.0.0.1", 0)
    assert temporary.sockets
    unused_port = int(temporary.sockets[0].getsockname()[1])
    temporary.close()
    await temporary.wait_closed()

    pool = ProxyPool()
    await pool.heartbeat("gone", "127.0.0.1", unused_port)
    monitor = PoolMonitor(pool, interval_seconds=5, timeout_seconds=1, heartbeat_ttl_seconds=130)
    await monitor.scan_once()

    assert await pool.snapshot() == []

