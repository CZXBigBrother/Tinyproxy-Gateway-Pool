from __future__ import annotations

import importlib

from fastapi.testclient import TestClient


def test_heartbeat_list_and_unregister(monkeypatch) -> None:
    monkeypatch.setenv("GATEWAY_USERNAME", "client")
    monkeypatch.setenv("GATEWAY_PASSWORD", "secret")
    monkeypatch.setenv("HEARTBEAT_TOKEN", "heartbeat-secret")
    main = importlib.import_module("proxy_service.main")
    settings = main.Settings(
        gateway_host="127.0.0.1",
        gateway_port=0,
        gateway_username="client",
        gateway_password="secret",
        heartbeat_token="heartbeat-secret",
        upstream_username="",
        upstream_password="",
        heartbeat_ttl_seconds=130,
        scan_interval_seconds=5,
        health_timeout_seconds=1,
        header_timeout_seconds=2,
    )
    app = main.create_app(settings)
    authorization = {"Authorization": "Bearer heartbeat-secret"}

    with TestClient(app) as client:
        assert client.get("/api/v1/nodes").status_code == 401
        heartbeat = client.post(
            "/api/v1/nodes/heartbeat",
            headers=authorization,
            json={"node_id": "node-1", "host": "127.0.0.1", "port": 8888},
        )
        assert heartbeat.status_code == 200
        assert heartbeat.json()["node"]["node_id"] == "node-1"

        nodes = client.get("/api/v1/nodes", headers=authorization)
        assert nodes.status_code == 200
        assert len(nodes.json()) == 1

        removed = client.delete("/api/v1/nodes/node-1", headers=authorization)
        assert removed.json() == {"removed": True, "node_id": "node-1"}
        assert client.get("/health").json() == {"status": "ok", "available_nodes": 0}

