from __future__ import annotations

import asyncio
import logging

from .pool import ProxyNode, ProxyPool

logger = logging.getLogger(__name__)


class PoolMonitor:
    def __init__(
        self,
        pool: ProxyPool,
        *,
        interval_seconds: int,
        timeout_seconds: int,
        heartbeat_ttl_seconds: int,
    ) -> None:
        self.pool = pool
        self.interval_seconds = interval_seconds
        self.timeout_seconds = timeout_seconds
        self.heartbeat_ttl_seconds = heartbeat_ttl_seconds

    async def _probe(self, node: ProxyNode) -> None:
        try:
            reader, writer = await asyncio.wait_for(
                asyncio.open_connection(node.host, node.port),
                timeout=self.timeout_seconds,
            )
            del reader
            writer.close()
            await writer.wait_closed()
        except (OSError, asyncio.TimeoutError):
            if await self.pool.remove_if_unchanged(node):
                logger.warning("removed unreachable proxy node %s (%s:%s)", node.node_id, node.host, node.port)

    async def scan_once(self) -> None:
        stale = await self.pool.remove_stale(self.heartbeat_ttl_seconds)
        for node in stale:
            logger.warning("removed stale proxy node %s", node.node_id)

        nodes = await self.pool.snapshot()
        if nodes:
            await asyncio.gather(*(self._probe(node) for node in nodes))

    async def run(self) -> None:
        while True:
            await asyncio.sleep(self.interval_seconds)
            try:
                await self.scan_once()
            except asyncio.CancelledError:
                raise
            except Exception:
                logger.exception("unexpected pool monitor failure")

