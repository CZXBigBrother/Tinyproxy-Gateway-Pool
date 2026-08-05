#!/usr/bin/env python3
"""Tinyproxy node heartbeat agent. Uses only the Python standard library."""

from __future__ import annotations

import json
import os
import signal
import socket
import sys
import time
import urllib.error
import urllib.request


def required(name: str) -> str:
    value = os.environ.get(name, "").strip()
    if not value:
        raise RuntimeError(f"missing required environment variable: {name}")
    return value


CONTROL_URL = required("CONTROL_URL").rstrip("/")
HEARTBEAT_TOKEN = required("HEARTBEAT_TOKEN")
NODE_ID = required("NODE_ID")
ADVERTISE_HOST = os.environ.get("ADVERTISE_HOST", "").strip()
TINYPROXY_PORT = int(os.environ.get("TINYPROXY_PORT", "8888"))
INTERVAL_SECONDS = int(os.environ.get("HEARTBEAT_INTERVAL_SECONDS", "60"))
REQUEST_TIMEOUT_SECONDS = int(os.environ.get("REQUEST_TIMEOUT_SECONDS", "10"))

stopping = False


def log(message: str) -> None:
    print(message, flush=True)


def tinyproxy_is_available() -> bool:
    try:
        with socket.create_connection(("127.0.0.1", TINYPROXY_PORT), timeout=3):
            return True
    except OSError:
        return False


def api_request(method: str, path: str, payload: dict[str, object] | None = None) -> bool:
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    request = urllib.request.Request(
        f"{CONTROL_URL}{path}",
        data=data,
        method=method,
        headers={
            "Authorization": f"Bearer {HEARTBEAT_TOKEN}",
            "Content-Type": "application/json",
            "User-Agent": "tinyproxy-pool-agent/1.0",
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=REQUEST_TIMEOUT_SECONDS) as response:
            return 200 <= response.status < 300
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        log(f"control API request failed: {exc}")
        return False


def heartbeat() -> bool:
    payload: dict[str, object] = {"node_id": NODE_ID, "port": TINYPROXY_PORT}
    if ADVERTISE_HOST:
        payload["host"] = ADVERTISE_HOST
    accepted = api_request("POST", "/api/v1/nodes/heartbeat", payload)
    if accepted:
        log(f"heartbeat accepted for {NODE_ID}")
    return accepted


def unregister() -> bool:
    removed = api_request("DELETE", f"/api/v1/nodes/{NODE_ID}")
    if removed:
        log(f"node {NODE_ID} unregistered")
    return removed


def handle_stop(signum: int, _frame: object) -> None:
    global stopping
    log(f"received signal {signum}; stopping")
    stopping = True


def main() -> int:
    if not 1 <= TINYPROXY_PORT <= 65535:
        raise RuntimeError("TINYPROXY_PORT must be between 1 and 65535")
    if INTERVAL_SECONDS < 5:
        raise RuntimeError("HEARTBEAT_INTERVAL_SECONDS must be at least 5")

    signal.signal(signal.SIGTERM, handle_stop)
    signal.signal(signal.SIGINT, handle_stop)

    registered = False
    while not stopping:
        if tinyproxy_is_available():
            registered = heartbeat()
        else:
            log("tinyproxy is unavailable")
            if registered:
                unregister()
                registered = False

        deadline = time.monotonic() + INTERVAL_SECONDS
        while not stopping and time.monotonic() < deadline:
            time.sleep(min(1, max(0, deadline - time.monotonic())))

    # Best effort. If the machine loses power, the central 5-second scan removes it.
    unregister()
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as exc:
        print(f"fatal: {exc}", file=sys.stderr, flush=True)
        raise SystemExit(1)

