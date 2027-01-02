# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""External harness session loader and session-time engine bridge helpers."""

from __future__ import annotations

import json
import os
import sqlite3
from pathlib import Path
from typing import Any, Callable

from profile_harness_metrics.cache import (
    CACHE_STATUS_COMPLETE,
    default_cache_db,
    refresh_cache_with_status,
)


def _decode_session_payload(payload_json: str) -> dict[str, Any] | None:
    try:
        item = json.loads(payload_json)
    except ValueError:
        return None
    return item if isinstance(item, dict) and item.get("session_id") else None


def collect_external_sessions_with_status(
    home: Path, cache_db: Path | None = None, *, budget_s: float | None = None,
) -> tuple[list[dict[str, Any]], bool]:
    """Return ``(sessions, complete)`` for non-OpenCode local harnesses."""
    conn, status = refresh_cache_with_status(
        home,
        cache_db or default_cache_db(home),
        include_opencode_v2=False,
        budget_s=budget_s,
    )
    complete = status == CACHE_STATUS_COMPLETE
    if conn is None:
        return [], complete
    sessions: dict[str, dict[str, Any]] = {}
    try:
        for (payload_json,) in conn.execute("SELECT payload_json FROM harness_sessions"):
            item = _decode_session_payload(payload_json)
            if item is None:
                continue
            sid = str(item["session_id"])
            prev = sessions.get(sid)
            if prev is None or int(item.get("last") or 0) > int(prev.get("last") or 0):
                sessions[sid] = item
    except sqlite3.Error:
        return [], False
    finally:
        conn.close()
    return list(sessions.values()), complete


def collect_external_sessions(
    home: Path, cache_db: Path | None = None, *, budget_s: float | None = None,
) -> list[dict[str, Any]]:
    """Return cached session-timing dicts for all non-OpenCode local harnesses."""
    sessions, _ = collect_external_sessions_with_status(home, cache_db=cache_db, budget_s=budget_s)
    return sessions


def _external_cache_db(state_file: str) -> Path | None:
    env_cache = os.environ.get("PROFILE_HARNESS_ROLLUP_DB_FILE", "").strip()
    if env_cache:
        return Path(env_cache).expanduser()
    return Path(state_file).parent / "profile-harness-rollup.db" if state_file else None


def _place_row_by_root(
    row: dict[str, Any],
    roots: list[str],
    sessions: dict[str, list[dict[str, Any]]],
    seen: dict[str, set[str]],
    matcher: Callable[[str, str], bool],
) -> bool:
    directory = str(row.get("directory") or "")
    sid = str(row["session_id"])
    matched = False
    for root in roots:
        if matcher(directory, root):
            matched = True
            if sid not in seen[root]:
                sessions[root].append(row)
                seen[root].add(sid)
    return matched


def append_external_sessions(
    home: Path,
    roots: list[str],
    since: int,
    target: tuple[dict[str, list[dict[str, Any]]], dict[str, set[str]]],
    matcher: Callable[[str, str], bool],
) -> bool:
    """Append matching non-OpenCode harness sessions into ``(sessions, seen)`` buckets."""
    if os.environ.get("PROFILE_HARNESS_USAGE_DISABLED") == "1":
        return False
    sessions, seen = target
    found_any = False
    for row in collect_external_sessions(home):
        if int(row.get("last") or 0) >= since:
            found_any = _place_row_by_root(row, roots, sessions, seen, matcher) or found_any
    return found_any


def _external_sessions_budget_s() -> float:
    raw = os.environ.get("PROFILE_HARNESS_SESSIONS_BUDGET_S", "").strip()
    if raw:
        try:
            parsed = float(raw)
            if parsed > 0:
                return parsed
        except ValueError:
            pass
    return 60.0


def merge_external_incremental_with_status(
    home: Path, db_path: str, state_file: str, rows: list[dict[str, Any]], since: int,
) -> tuple[bool, bool]:
    """Merge non-OpenCode harness sessions and return ``(found, complete)``."""
    if db_path or os.environ.get("PROFILE_HARNESS_USAGE_DISABLED") == "1":
        return False, True
    seen = {str(row["session_id"]) for row in rows}
    found = False
    items, ext_complete = collect_external_sessions_with_status(
        home, cache_db=_external_cache_db(state_file), budget_s=_external_sessions_budget_s(),
    )
    for item in items:
        if int(item.get("last") or 0) >= since:
            found = True
            sid = str(item["session_id"])
            if sid not in seen:
                rows.append(item)
                seen.add(sid)
    return found, ext_complete


def merge_external_incremental(
    home: Path, db_path: str, state_file: str, rows: list[dict[str, Any]], since: int,
) -> bool:
    """Merge non-OpenCode harness sessions into incremental all-dir rows."""
    found, _ = merge_external_incremental_with_status(home, db_path, state_file, rows, since)
    return found
