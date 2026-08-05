from __future__ import annotations

import pytest

from proxy_service.pool import ProxyPool


@pytest.mark.asyncio
async def test_round_robin_and_remove() -> None:
    pool = ProxyPool()
    first = await pool.heartbeat("node-a", "127.0.0.1", 8001)
    second = await pool.heartbeat("node-b", "127.0.0.1", 8002)

    assert [node.node_id for node in await pool.candidates()] == ["node-a", "node-b"]
    assert [node.node_id for node in await pool.candidates()] == ["node-b", "node-a"]
    assert await pool.remove_if_unchanged(first) is True
    assert await pool.remove_if_unchanged(first) is False
    assert [node.node_id for node in await pool.snapshot()] == [second.node_id]


@pytest.mark.asyncio
async def test_new_heartbeat_is_not_removed_by_old_failed_probe() -> None:
    pool = ProxyPool()
    old = await pool.heartbeat("node-a", "127.0.0.1", 8001)
    current = await pool.heartbeat("node-a", "127.0.0.1", 8002)

    assert await pool.remove_if_unchanged(old) is False
    assert await pool.snapshot() == [current]

