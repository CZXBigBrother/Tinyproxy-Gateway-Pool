from __future__ import annotations

import asyncio
import hmac
import logging
from contextlib import asynccontextmanager, suppress
from typing import Optional

from fastapi import Depends, FastAPI, Header, HTTPException, Request, status

from .config import Settings
from .gateway import ProxyGateway
from .models import HeartbeatResponse, NodeHeartbeat, NodeView
from .monitor import PoolMonitor
from .pool import ProxyPool

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
logger = logging.getLogger(__name__)


def create_app(settings: Settings | None = None) -> FastAPI:
    settings = settings or Settings.from_env()
    pool = ProxyPool()

    @asynccontextmanager
    async def lifespan(app: FastAPI):
        gateway = ProxyGateway(
            pool,
            host=settings.gateway_host,
            port=settings.gateway_port,
            username=settings.gateway_username,
            password=settings.gateway_password,
            upstream_username=settings.upstream_username,
            upstream_password=settings.upstream_password,
            header_timeout_seconds=settings.header_timeout_seconds,
        )
        monitor = PoolMonitor(
            pool,
            interval_seconds=settings.scan_interval_seconds,
            timeout_seconds=settings.health_timeout_seconds,
            heartbeat_ttl_seconds=settings.heartbeat_ttl_seconds,
        )
        await gateway.start()
        monitor_task = asyncio.create_task(monitor.run(), name="proxy-pool-monitor")
        app.state.pool = pool
        try:
            yield
        finally:
            monitor_task.cancel()
            with suppress(asyncio.CancelledError):
                await monitor_task
            await gateway.close()

    app = FastAPI(title="Tinyproxy Pool", version="1.0.0", lifespan=lifespan)
    app.state.pool = pool
    app.state.settings = settings

    async def require_token(authorization: Optional[str] = Header(default=None)) -> None:
        prefix = "Bearer "
        if (
            authorization is None
            or not authorization.startswith(prefix)
            or not hmac.compare_digest(authorization[len(prefix) :], settings.heartbeat_token)
        ):
            raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="invalid bearer token")

    @app.get("/health")
    async def health() -> dict[str, object]:
        nodes = await pool.snapshot()
        return {"status": "ok", "available_nodes": len(nodes)}

    @app.post(
        "/api/v1/nodes/heartbeat",
        response_model=HeartbeatResponse,
        dependencies=[Depends(require_token)],
    )
    async def heartbeat(payload: NodeHeartbeat, request: Request) -> HeartbeatResponse:
        remote_host = request.client.host if request.client else None
        host = payload.host or remote_host
        if not host:
            raise HTTPException(status_code=422, detail="host is required when client address is unavailable")
        node = await pool.heartbeat(payload.node_id, host, payload.port)
        logger.info("accepted heartbeat from node %s at %s:%s", node.node_id, node.host, node.port)
        return HeartbeatResponse(node=node.public())

    @app.delete(
        "/api/v1/nodes/{node_id}",
        dependencies=[Depends(require_token)],
    )
    async def unregister(node_id: str) -> dict[str, object]:
        removed = await pool.remove(node_id)
        return {"removed": removed, "node_id": node_id}

    @app.get(
        "/api/v1/nodes",
        response_model=list[NodeView],
        dependencies=[Depends(require_token)],
    )
    async def list_nodes() -> list[NodeView]:
        return await pool.public_snapshot()

    return app


app = create_app()
