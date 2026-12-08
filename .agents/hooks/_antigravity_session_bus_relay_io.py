#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Heartbeat, trust-boundary, and inbox-peek helpers for the Antigravity wake relay."""

from __future__ import annotations

import os
from pathlib import Path
import re
import time
from typing import Any

from _antigravity_session_bus_io import (
    BUS_VERSION,
    MAX_WAKE_HOPS,
    MSG_FILE_RE,
    SAFE_ID_RE,
    process_start_token,
    read_json,
    write_json_atomic,
)

RELAY_NAME = "antigravity-app"
HEARTBEAT_TTL_SECONDS = 90
WAKES_PER_HOUR = 6
WAKE_RETRY_SECONDS = 30
WAKE_RETRY_MAX_SECONDS = 900
WAKE_TYPES = frozenset({"ask", "reply", "idle-notice"})

_CHAT_ORIGIN_RE = re.compile(r"^chat:([a-z0-9-]{1,32}):([A-Za-z0-9._:@!#+=-]{1,128})$")


def relays_dir(root: Path) -> Path:
    return root / "relays"


def relay_heartbeat_path(root: Path, name: str = RELAY_NAME) -> Path:
    return relays_dir(root) / f"{name}.json"


def write_heartbeat(root: Path, agentapi_path: str, name: str = RELAY_NAME, now: float | None = None) -> Path:
    """Publish atomic 0600 liveness heartbeat for the Antigravity wake relay."""
    pid = os.getpid()
    payload = {
        "v": BUS_VERSION,
        "relay": name,
        "pid": pid,
        "start_token": process_start_token(pid),
        "agentapi": agentapi_path,
        "updated_epoch": int(time.time() if now is None else now),
    }
    path = relay_heartbeat_path(root, name)
    write_json_atomic(path, payload)
    return path


def remove_heartbeat(root: Path, name: str = RELAY_NAME) -> None:
    try:
        relay_heartbeat_path(root, name).unlink(missing_ok=True)
    except OSError:
        pass


def pid_alive(pid: int, expected_token: str = "") -> bool:
    """Return True if *pid* exists and matches *expected_token* when ps provides one."""
    if not isinstance(pid, int) or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except PermissionError:
        pass
    except OSError:
        return False
    if not expected_token:
        return True
    actual = process_start_token(pid)
    return not actual or actual == expected_token


def chat_wake_enabled(root: Path, session_id: str) -> bool:
    if not SAFE_ID_RE.fullmatch(session_id):
        return False
    setting = read_json(root / "chat-wake" / f"{session_id}.json")
    return bool(isinstance(setting, dict) and setting.get("enabled") is True)


def is_wake_eligible(root: Path, session_id: str, message: dict[str, Any]) -> bool:
    """Apply shared #aidevops:trust-boundary wake eligibility rules."""
    if not isinstance(message, dict) or message.get("v") != BUS_VERSION:
        return False
    if message.get("to") != session_id:
        return False
    hops = message.get("hops")
    if isinstance(hops, int) and hops >= MAX_WAKE_HOPS:
        return False
    sender = message.get("from") if isinstance(message.get("from"), dict) else {}
    origin = str(sender.get("origin") or "")
    # #aidevops:trust-boundary — external chat origins wake only with explicit opt-in and verified owner trust.
    if _CHAT_ORIGIN_RE.match(origin):
        trust = sender.get("trust") if isinstance(sender.get("trust"), dict) else {}
        return (
            chat_wake_enabled(root, session_id)
            and message.get("type") == "ask"
            and trust.get("verified") is True
            and trust.get("owner") is True
        )
    return message.get("type") in WAKE_TYPES


def peek_wakeable_messages(root: Path, session_id: str) -> list[dict[str, Any]]:
    """Read pending wake-eligible inbox messages without claiming them."""
    inbox_dir = root / "inbox" / session_id
    try:
        names = sorted(name for name in os.listdir(inbox_dir) if MSG_FILE_RE.fullmatch(name))
    except OSError:
        return []
    eligible: list[dict[str, Any]] = []
    for name in names:
        msg = read_json(inbox_dir / name)
        if msg and is_wake_eligible(root, session_id, msg):
            eligible.append(msg)
    return eligible
