from __future__ import annotations

import asyncio
from dataclasses import dataclass
from datetime import datetime, timezone
from time import monotonic

from .models import NodeView


@dataclass(frozen=True)
class ProxyNode:
    node_id: str
    host: str
    port: int
    last_seen_monotonic: float
    last_seen: datetime

    def public(self) -> NodeView:
        return NodeView(
            node_id=self.node_id,
            host=self.host,
            port=self.port,
            last_seen=self.last_seen,
        )


class ProxyPool:
    def __init__(self) -> None:
        self._nodes: dict[str, ProxyNode] = {}
        self._lock = asyncio.Lock()
        self._round_robin_index = 0

    async def heartbeat(self, node_id: str, host: str, port: int) -> ProxyNode:
        node = ProxyNode(
            node_id=node_id,
            host=host,
            port=port,
            last_seen_monotonic=monotonic(),
            last_seen=datetime.now(timezone.utc),
        )
        async with self._lock:
            self._nodes[node_id] = node
        return node

    async def remove(self, node_id: str) -> bool:
        async with self._lock:
            return self._nodes.pop(node_id, None) is not None

    async def remove_if_unchanged(self, node: ProxyNode) -> bool:
        """Remove a failed probe only if no newer heartbeat replaced the node."""
        async with self._lock:
            current = self._nodes.get(node.node_id)
            if current != node:
                return False
            del self._nodes[node.node_id]
            return True

    async def candidates(self) -> list[ProxyNode]:
        async with self._lock:
            nodes = list(self._nodes.values())
            if not nodes:
                return []
            offset = self._round_robin_index % len(nodes)
            self._round_robin_index = (self._round_robin_index + 1) % len(nodes)
            return nodes[offset:] + nodes[:offset]

    async def snapshot(self) -> list[ProxyNode]:
        async with self._lock:
            return list(self._nodes.values())

    async def public_snapshot(self) -> list[NodeView]:
        nodes = await self.snapshot()
        return [node.public() for node in nodes]

    async def remove_stale(self, ttl_seconds: int) -> list[ProxyNode]:
        cutoff = monotonic() - ttl_seconds
        async with self._lock:
            stale = [node for node in self._nodes.values() if node.last_seen_monotonic < cutoff]
            for node in stale:
                self._nodes.pop(node.node_id, None)
            return stale

    async def __len_async__(self) -> int:
        async with self._lock:
            return len(self._nodes)
