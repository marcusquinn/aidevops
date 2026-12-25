#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Pre-restart session snapshot capture and cleanup for OpenCode V2 (GH#43709)."""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timezone
import json
from pathlib import Path
import secrets
import time
from typing import Any

try:
    from .opencode_v2_restart_io import (
        SNAPSHOT_FILENAME,
        as_safe_id,
        sanitize_reason,
        write_text_atomic,
    )
    from .opencode_v2_restart_loopback import collect_loopback_candidates
    from .opencode_v2_service_io import read_regular_json
except ImportError:
    from opencode_v2_restart_io import (
        SNAPSHOT_FILENAME,
        as_safe_id,
        sanitize_reason,
        write_text_atomic,
    )
    from opencode_v2_restart_loopback import collect_loopback_candidates
    from opencode_v2_service_io import read_regular_json


@dataclass(frozen=True)
class CaptureRequest:
    state_home: Path
    old_pid: int
    reason: str
    bus_dir: Path
    old_start_token: str = ""


@dataclass(frozen=True)
class SessionObservation:
    session_id: str
    source: str
    handle: str = ""
    title: str = ""
    directory: str = ""
    status: str = "busy"
    background_jobs: int = 0
    was_permission: bool = False


def _merge_session(sessions: dict[str, dict[str, Any]], obs: SessionObservation) -> None:
    existing = sessions.get(obs.session_id)
    if existing is None:
        sessions[obs.session_id] = {
            "session_id": obs.session_id,
            "handle": obs.handle[:80],
            "title": obs.title[:200],
            "directory": obs.directory[:512],
            "status": obs.status,
            "background_jobs": max(0, obs.background_jobs),
            "was_permission": obs.was_permission,
            "sources": [obs.source],
        }
        return
    if obs.source not in existing["sources"]:
        existing["sources"].append(obs.source)
    for field, limit in (("handle", 80), ("title", 200), ("directory", 512)):
        val = getattr(obs, field)
        if val and not existing[field]:
            existing[field] = val[:limit]
    existing["background_jobs"] = max(existing["background_jobs"], max(0, obs.background_jobs))
    if obs.was_permission:
        existing["was_permission"] = True
    if obs.status == "busy":
        existing["status"] = "busy"


def _is_active_keepalive(keepalive_dir: Path, session_id: str, now_ms: int) -> bool:
    ka_data = read_regular_json(keepalive_dir / f"{session_id}.json")
    if not ka_data or ka_data.get("on") is not True:
        return False
    exp = ka_data.get("expires_at")
    return isinstance(exp, (int, float)) and exp > now_ms


def _record_presence_entry(
    record: dict[str, Any],
    old_pid: int,
    sessions: dict[str, dict[str, Any]],
    excluded: set[str],
) -> str | None:
    sid = as_safe_id(record.get("session_id"))
    if sid is None:
        return None
    if str(record.get("kind") or "") != "serve" or bool(record.get("interface")):
        excluded.add(sid)
        return None
    if record.get("pid") != old_pid:
        return None
    status = str(record.get("status") or "").lower()
    bg_raw = record.get("background_jobs")
    bg_jobs = int(bg_raw) if isinstance(bg_raw, int) and bg_raw > 0 else 0
    if status in ("busy", "permission") or bg_jobs > 0:
        _merge_session(
            sessions,
            SessionObservation(
                session_id=sid,
                source="presence",
                handle=str(record.get("handle") or ""),
                title=str(record.get("title") or ""),
                directory=str(record.get("directory") or ""),
                status="permission" if status == "permission" else "busy",
                background_jobs=bg_jobs,
                was_permission=(status == "permission"),
            ),
        )
    return sid


def _extract_start_token(record: dict[str, Any]) -> str:
    raw = record.get("start_token")
    return raw.strip() if isinstance(raw, str) else ""


def _collect_presence_candidates(
    bus_dir: Path,
    old_pid: int,
    now_ms: int,
) -> tuple[dict[str, dict[str, Any]], set[str], set[str], str]:
    sessions: dict[str, dict[str, Any]] = {}
    excluded: set[str] = set()
    keepalive_ids: set[str] = set()
    observed_token = ""
    presence_dir = bus_dir / "presence"
    keepalive_dir = bus_dir / "keepalive"
    if presence_dir.is_symlink() or not presence_dir.is_dir():
        return sessions, excluded, keepalive_ids, observed_token
    for entry in sorted(presence_dir.iterdir()):
        if entry.suffix != ".json":
            continue
        record = read_regular_json(entry)
        if not record:
            continue
        sid = _record_presence_entry(record, old_pid, sessions, excluded)
        if not sid:
            continue
        observed_token = observed_token or _extract_start_token(record)
        if _is_active_keepalive(keepalive_dir, sid, now_ms):
            keepalive_ids.add(sid)
    return sessions, excluded, keepalive_ids, observed_token


def capture_snapshot(request: CaptureRequest) -> str:
    """Capture pre-restart interrupted and keepalive V2 sessions into restart-recovery.json."""
    now_epoch = int(time.time())
    restart_id = f"rst_{now_epoch}_{request.old_pid}_{secrets.token_hex(4)}"
    service_file = request.state_home / "opencode" / "service.json"
    sessions, excluded, keepalive_ids, observed_token = _collect_presence_candidates(
        request.bus_dir, request.old_pid, now_epoch * 1000
    )
    if service_file.is_file() and not service_file.is_symlink():
        collect_loopback_candidates(
            service_file,
            request.old_pid,
            excluded,
            lambda sid, src, bg: _merge_session(sessions, SessionObservation(session_id=sid, source=src, background_jobs=bg)),
        )

    snapshot = {
        "version": 1,
        "restart_id": restart_id,
        "reason": sanitize_reason(request.reason),
        "old_pid": request.old_pid,
        "old_start_token": (request.old_start_token or observed_token)[:128],
        "restarted_at": datetime.fromtimestamp(now_epoch, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "restarted_epoch": now_epoch,
        "interrupted_sessions": [sessions[sid] for sid in sorted(sessions)],
        "keepalive_sessions": sorted(keepalive_ids),
        "consumed_by": None,
    }
    target = request.state_home / "opencode" / SNAPSHOT_FILENAME
    return restart_id if write_text_atomic(target, json.dumps(snapshot, indent=2) + "\n") else ""


def clear_snapshot(state_home: Path, restart_id: str) -> None:
    """Remove an unconsumed snapshot matching restart_id (e.g. when service stop failed)."""
    target = state_home / "opencode" / SNAPSHOT_FILENAME
    # #aidevops:trust-boundary: never follow or delete symlinked recovery files.
    data = read_regular_json(target)
    if data and data.get("restart_id") == restart_id and data.get("consumed_by") is None:
        target.unlink(missing_ok=True)
