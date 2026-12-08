#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Loopback state, bearer auth, session-bus presence, and wake helpers for `agy-serve`."""

from __future__ import annotations

import hmac
import os
from pathlib import Path
import secrets
import sys
import time
from typing import Any

HOOKS_DIR = Path(__file__).resolve().parents[1] / "hooks"
if str(HOOKS_DIR) not in sys.path:
    sys.path.insert(0, str(HOOKS_DIR))

from _antigravity_session_bus_inbox import (  # noqa: E402
    claim_pending,
    frame_message,
    notify_idle_subscribers,
)
from _antigravity_session_bus_io import (  # noqa: E402
    BUS_VERSION,
    SAFE_ID_RE,
    bus_root,
    derive_handle,
    git_facts,
    parse_refs,
    process_start_token,
    read_json,
    write_json_atomic,
)
from _antigravity_session_bus_relay_io import (  # noqa: E402
    WAKES_PER_HOUR,
    peek_wakeable_messages,
    pid_alive,
)

STATE_VERSION = 1


def state_dir() -> Path:
    override = os.environ.get("AIDEVOPS_AGY_SERVE_DIR", "").strip()
    if override:
        return Path(override).expanduser()
    return Path.home() / ".aidevops" / ".agent-workspace" / "state" / "agy-serve"


def state_file(session_id: str) -> Path:
    return state_dir() / f"{session_id}.json"


def generate_token() -> str:
    return secrets.token_urlsafe(32)


def generate_session_id(conversation_id: str = "") -> str:
    raw = conversation_id.strip()
    if raw and SAFE_ID_RE.fullmatch(raw):
        return raw if raw.startswith("agy_") else f"agy_{raw}"
    return f"agy_srv_{secrets.token_hex(8)}"


def verify_bearer(auth_header: str, expected_token: str) -> bool:
    """Constant-time bearer-token verification (#aidevops:trust-boundary)."""
    if not expected_token or not auth_header.startswith("Bearer "):
        return False
    provided = auth_header[7:].strip()
    return bool(provided) and hmac.compare_digest(provided, expected_token)


def write_server_state(payload: dict[str, Any]) -> Path:
    sid = str(payload.get("session_id") or "")
    if not SAFE_ID_RE.fullmatch(sid):
        raise ValueError(f"invalid agy-serve session_id: {sid!r}")
    path = state_file(sid)
    write_json_atomic(path, {**payload, "v": STATE_VERSION, "updated_epoch": int(time.time())})
    return path


def remove_server_state(session_id: str) -> None:
    if SAFE_ID_RE.fullmatch(session_id):
        try:
            state_file(session_id).unlink(missing_ok=True)
        except OSError:
            pass


def list_live_servers(sweep: bool = True) -> list[dict[str, Any]]:
    directory = state_dir()
    if not directory.is_dir():
        return []
    live: list[dict[str, Any]] = []
    for path in sorted(directory.glob("agy_*.json")):
        rec = read_json(path)
        if not rec or rec.get("v") != STATE_VERSION or not pid_alive(rec.get("pid"), str(rec.get("start_token") or "")):
            if sweep:
                path.unlink(missing_ok=True)
            continue
        live.append(rec)
    return live


def build_presence(
    session_id: str,
    cwd: str,
    title: str,
    server_url: str,
) -> dict[str, Any]:
    repo, branch, worktree = git_facts(cwd)
    pid = os.getpid()
    now_epoch = int(time.time())
    final_title = (title.strip() or f"agy-serve {session_id[-6:]}")[:200]
    issue, pr = parse_refs(f"{final_title} {branch}")
    handle = derive_handle(repo, worktree or cwd, session_id, issue, pr)
    return {
        "v": BUS_VERSION,
        "session_id": session_id,
        "title": final_title,
        "pid": pid,
        "start_token": process_start_token(pid),
        "kind": "agy-serve",
        "runtime": "agy-serve",
        "messageable": True,
        "server_url": server_url,
        "repo": repo,
        "worktree": worktree,
        "branch": branch,
        "directory": cwd,
        "issue": issue,
        "pr": pr,
        "status": "idle",
        "current_task": "",
        "last_activity_epoch": now_epoch,
        "handle": handle,
        "updated_epoch": now_epoch,
    }


def publish_presence(record: dict[str, Any], status: str, task: str = "") -> dict[str, Any]:
    now_epoch = int(time.time())
    updated = {
        **record,
        "status": status,
        "current_task": task[:120],
        "last_activity_epoch": now_epoch,
        "updated_epoch": now_epoch,
    }
    write_json_atomic(bus_root() / "presence" / f"{updated['session_id']}.json", updated)
    return updated


def remove_presence(session_id: str) -> None:
    if SAFE_ID_RE.fullmatch(session_id):
        try:
            (bus_root() / "presence" / f"{session_id}.json").unlink(missing_ok=True)
        except OSError:
            pass


def claim_wake_batch(session_id: str) -> tuple[list[dict[str, Any]], str]:
    """Claim pending inbox messages when at least one wake-eligible message exists."""
    root = bus_root()
    if not peek_wakeable_messages(root, session_id):
        return [], ""
    claimed = claim_pending(root, session_id)
    if not claimed:
        return [], ""
    return claimed, "\n\n".join(frame_message(msg) for msg in claimed)


def fire_idle_notices(record: dict[str, Any]) -> int:
    return notify_idle_subscribers(bus_root(), record)


__all__ = [
    "WAKES_PER_HOUR",
    "build_presence",
    "claim_wake_batch",
    "fire_idle_notices",
    "generate_session_id",
    "generate_token",
    "list_live_servers",
    "publish_presence",
    "remove_presence",
    "remove_server_state",
    "state_dir",
    "state_file",
    "verify_bearer",
    "write_server_state",
]
