# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Full transcript parity between a V1 session and its imported V2 copy (GH#42718)."""

from __future__ import annotations

import json
from pathlib import Path
import sqlite3
from typing import Any

from opencode_v2_history_io import open_sqlite_ro, read_v1_session_messages, read_v1_sessions_meta
from opencode_v2_history_schema import build_import_payload


def _signature(msg: dict[str, Any]) -> tuple[Any, ...]:
    if msg.get("type") == "user":
        return ("user", msg.get("text") or "")
    content = msg.get("content") if isinstance(msg.get("content"), list) else []
    items = tuple(
        ("tool", c.get("name"), c.get("id"), json.dumps(c.get("state"), sort_keys=True))
        if c.get("type") == "tool"
        else (str(c.get("type")), c.get("text"))
        for c in content
        if isinstance(c, dict)
    )
    return ("assistant", items)


def _v2_messages(v2_db: Path, session_id: str) -> dict[str, dict[str, Any]]:
    with open_sqlite_ro(v2_db) as conn:
        rows = conn.execute(
            "SELECT id, data, time_created, type FROM session_message WHERE session_id = ?", (session_id,)
        ).fetchall()
    out: dict[str, dict[str, Any]] = {}
    for row in rows:
        try:
            data = json.loads(row[1])
        except (TypeError, ValueError):
            data = {}
        out[str(row[0])] = data if isinstance(data, dict) else {}
        out[str(row[0])]["_storage_created"] = row[2]
        out[str(row[0])]["_storage_type"] = row[3]
    return out


def verify_transcript_parity(v1_db: Path, v2_db: Path, session_id: str) -> tuple[bool, str]:
    """Return (ok, reason) after comparing every projected V1 message against V2."""
    rows = [r for r in read_v1_sessions_meta(v1_db) if r.get("id") == session_id]
    if not rows:
        return False, "v1-session-missing"
    try:
        with open_sqlite_ro(v1_db) as conn:
            payload = build_import_payload(rows[0], read_v1_session_messages(conn, session_id),
                                           require_full_content=True)
    except sqlite3.Error:
        return False, "v1-unreadable"
    if payload is None:
        return False, "invalid-schema-or-unsupported-content"
    try:
        v2 = _v2_messages(v2_db, session_id)
    except sqlite3.Error:
        return False, "v2-unreadable"
    return _compare_messages({m["id"]: m for m in payload["messages"]}, v2)


def _message_problem(want: dict[str, Any], got: dict[str, Any]) -> str:
    if (got.get("id") != want["id"] or got.get("_storage_type") != want["type"]
            or got.get("_storage_created") != want["time"]["created"]
            or not isinstance(got.get("time"), dict)
            or got["time"].get("created") != want["time"]["created"]):
        return "message-identity-or-chronology-mismatch"
    if got.get("type") != want["type"] or _signature(got) != _signature(want):
        return "message-content-mismatch"
    if want["type"] != "assistant":
        return ""
    time_obj = got.get("time")
    if not isinstance(time_obj, dict):
        return "assistant-time-missing"
    completed = time_obj.get("completed")
    if not isinstance(completed, int) or isinstance(completed, bool):
        return "assistant-incomplete"
    return "" if completed == want["time"]["completed"] else "assistant-completion-mismatch"


def _compare_messages(expected: dict[str, dict[str, Any]], v2: dict[str, dict[str, Any]]) -> tuple[bool, str]:
    if set(expected) != set(v2):
        return False, f"message-count-mismatch v1={len(expected)} v2={len(v2)}"
    for msg_id, want in expected.items():
        problem = _message_problem(want, v2[msg_id])
        if problem:
            return False, problem
    return True, "ok"
