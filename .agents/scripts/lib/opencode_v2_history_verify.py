# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Post-import transcript verification: V1 payload vs V2 stored messages (GH#42719)."""

from __future__ import annotations

from pathlib import Path
from typing import Any

from opencode_v2_history_io import (
    open_sqlite_ro,
    read_v1_session_messages,
    read_v2_session_messages,
)
from opencode_v2_history_schema import build_import_payload


def expected_transcript(payload: dict[str, Any]) -> list[dict[str, Any]]:
    """Summarise payload messages (id, type, content size) in V2 read order."""
    ordered = sorted(payload.get("messages", []), key=lambda m: (m["time"]["created"], m["id"]))
    out: list[dict[str, Any]] = []
    for msg in ordered:
        entry: dict[str, Any] = {"id": msg["id"], "type": msg["type"]}
        if msg["type"] == "user":
            entry["text"] = msg.get("text", "")
        else:
            entry["content"] = list(msg.get("content", []))
        out.append(entry)
    return out


def _content_mismatch(exp: dict[str, Any], data: Any) -> bool:
    """True when stored data is missing/unreadable or differs from expected content."""
    if not isinstance(data, dict):
        return True
    if exp["type"] == "user":
        return "text" not in data or data["text"] != exp["text"]
    content = data.get("content")
    return not isinstance(content, list) or content != exp["content"]


def compare_transcript(expected: list[dict[str, Any]], actual: list[dict[str, Any]]) -> str:
    """Return '' when V2 *actual* matches *expected* in IDs, roles, sequence, content."""
    exp_ids = [e["id"] for e in expected]
    act_ids = [a["id"] for a in actual]
    if exp_ids != act_ids:
        missing = len(set(exp_ids) - set(act_ids))
        return f"message-mismatch: expected {len(exp_ids)} got {len(act_ids)} ({missing} missing)"
    for exp, act in zip(expected, actual):
        if exp["type"] != act["type"]:
            return f"role-mismatch: {exp['id']}"
        if _content_mismatch(exp, act.get("data")):
            return f"content-mismatch: {exp['id']}"
    return ""


def verify_session(v2_db: Path | None, sid: str, payload: dict[str, Any]) -> str:
    """Return '' when V2 holds the exact V1 transcript; else a reason string."""
    actual = read_v2_session_messages(v2_db, sid)
    if actual is None:
        return "verification-unavailable"
    return compare_transcript(expected_transcript(payload), actual)


def find_partial_imports(
    db_path: Path,
    rows: list[dict[str, Any]],
    known_v2: set[str],
    v2_db: Path | None,
    verified_ok: set[str] | None = None,
) -> dict[str, str]:
    """Sessions already in V2 whose transcript differs from V1 (surfaced, never mutated).

    Session IDs whose current verification succeeds are added to *verified_ok* when given.
    """
    present = [r for r in rows if str(r.get("id") or "") in known_v2]
    partial: dict[str, str] = {}
    if v2_db is None or not present:
        return partial
    with open_sqlite_ro(db_path) as conn:
        for row in present:
            sid = str(row["id"])
            payload = build_import_payload(row, read_v1_session_messages(conn, sid))
            reason = verify_session(v2_db, sid, payload) if payload else ""
            if reason and reason != "verification-unavailable":
                partial[sid] = reason
            elif not reason and payload and verified_ok is not None:
                verified_ok.add(sid)
    return partial
