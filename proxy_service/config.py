from __future__ import annotations

import os
from dataclasses import dataclass


def _env_int(name: str, default: int, minimum: int, maximum: int) -> int:
    raw = os.getenv(name, str(default))
    try:
        value = int(raw)
    except ValueError as exc:
        raise RuntimeError(f"{name} must be an integer") from exc
    if not minimum <= value <= maximum:
        raise RuntimeError(f"{name} must be between {minimum} and {maximum}")
    return value


def _required(name: str, *, insecure_default: str | None = None) -> str:
    value = os.getenv(name, insecure_default or "").strip()
    if not value:
        raise RuntimeError(f"environment variable {name} is required")
    return value


@dataclass(frozen=True)
class Settings:
    gateway_host: str
    gateway_port: int
    gateway_username: str
    gateway_password: str
    heartbeat_token: str
    upstream_username: str
    upstream_password: str
    heartbeat_ttl_seconds: int
    scan_interval_seconds: int
    health_timeout_seconds: int
    header_timeout_seconds: int

    @classmethod
    def from_env(cls) -> "Settings":
        return cls(
            gateway_host=os.getenv("GATEWAY_HOST", "0.0.0.0"),
            gateway_port=_env_int("GATEWAY_PORT", 9988, 1, 65535),
            gateway_username=_required("GATEWAY_USERNAME"),
            gateway_password=_required("GATEWAY_PASSWORD"),
            heartbeat_token=_required("HEARTBEAT_TOKEN"),
            upstream_username=os.getenv("UPSTREAM_PROXY_USERNAME", "").strip(),
            upstream_password=os.getenv("UPSTREAM_PROXY_PASSWORD", ""),
            heartbeat_ttl_seconds=_env_int("HEARTBEAT_TTL_SECONDS", 130, 10, 3600),
            scan_interval_seconds=_env_int("SCAN_INTERVAL_SECONDS", 5, 1, 300),
            health_timeout_seconds=_env_int("HEALTH_TIMEOUT_SECONDS", 3, 1, 60),
            header_timeout_seconds=_env_int("HEADER_TIMEOUT_SECONDS", 15, 1, 300),
        )
