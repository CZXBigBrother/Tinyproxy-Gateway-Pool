from __future__ import annotations

from datetime import datetime
from typing import Optional

from pydantic import BaseModel, Field, field_validator


class NodeHeartbeat(BaseModel):
    node_id: str = Field(min_length=1, max_length=128, pattern=r"^[A-Za-z0-9._:-]+$")
    host: Optional[str] = Field(default=None, max_length=255)
    port: int = Field(default=8888, ge=1, le=65535)

    @field_validator("host")
    @classmethod
    def normalize_host(cls, value: Optional[str]) -> Optional[str]:
        if value is None:
            return None
        value = value.strip()
        return value or None


class NodeView(BaseModel):
    node_id: str
    host: str
    port: int
    last_seen: datetime


class HeartbeatResponse(BaseModel):
    accepted: bool = True
    node: NodeView
