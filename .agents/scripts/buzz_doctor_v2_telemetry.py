# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only shared OpenCode V2 SQLite telemetry for Buzz doctor (GH#42864)."""

from __future__ import annotations

import os
from pathlib import Path
import sqlite3
import time
from typing import Any

from buzz_doctor_v2_cold_start import empty_v2_cold_start_summary
from buzz_doctor_v2_findings import (
    HIGH_ERROR_MIN_CALLS,  # noqa: F401
    HIGH_ERROR_RATE_THRESHOLD,  # noqa: F401
    HIGH_POLICY_BLOCK_THRESHOLD,  # noqa: F401
    POLICY_BLOCK_RE,  # noqa: F401
    classify_tool_status,
    finalize_v2_findings,
    is_anomalous_tool_counts,  # noqa: F401
    load_expected_v2_defaults,
    load_member_model_pins,
)
from opencode_db_compat import extract_v2_tool_calls, parse_json_dict, table_columns

NON_PRIMARY_AGENTS = frozenset({"compaction", "title", "summary"})
INSTRUCTIONS_UPDATED_MARKER = "Instructions updated"
_SQL_IN_BATCH_SIZE = 500
_REQUIRED_MESSAGE_COLS = frozenset({"id", "session_id", "type", "time_created", "data"})


def empty_v2_summary() -> dict[str, Any]:
    return {
        "v2_db_scanned": False,
        "v2_sessions_scanned": 0,
        "v2_assistant_turns": 0,
        "v2_instruction_reloads": 0,
        "v2_input_tokens": 0,
        "tool_calls": 0,
        "tool_errors": 0,
        "policy_blocks": 0,
        "v2_members": {},
        "v2_cold_start": empty_v2_cold_start_summary(),
    }


def _extract_provider_model(data: dict[str, Any]) -> str:
    model_obj = data.get("model")
    if isinstance(model_obj, dict):
        provider = str(model_obj.get("providerID") or model_obj.get("provider") or "").strip()
        model_id = str(model_obj.get("id") or model_obj.get("modelID") or model_obj.get("model") or "").strip()
        if provider and model_id:
            return f"{provider}/{model_id}"
    provider = str(data.get("providerID") or "").strip()
    model_id = str(data.get("modelID") or "").strip()
    return f"{provider}/{model_id}" if provider and model_id else ""


def _positive_int(value: Any) -> int:
    return value if isinstance(value, int) and not isinstance(value, bool) and value > 0 else 0


def _extract_input_tokens(data: dict[str, Any]) -> int:
    tokens = data.get("tokens")
    if not isinstance(tokens, dict):
        return 0
    cache = tokens.get("cache")
    cache_total = (_positive_int(cache.get("read")) + _positive_int(cache.get("write"))) if isinstance(cache, dict) else 0
    return _positive_int(tokens.get("input")) + cache_total


def _is_instruction_reload(msg_type: str, data: dict[str, Any]) -> bool:
    if msg_type not in {"system", "synthetic"}:
        return False
    meta = data.get("metadata")
    if isinstance(meta, dict) and meta.get("notice") == "instructions":
        return True
    desc = data.get("description")
    if isinstance(desc, str) and desc.startswith(INSTRUCTIONS_UPDATED_MARKER):
        return True
    text = data.get("text")
    return isinstance(text, str) and INSTRUCTIONS_UPDATED_MARKER in text


def _canonical_path(raw: str) -> str:
    try:
        return os.path.realpath(raw)
    except OSError:
        return raw


def _build_worktree_matcher(
    worktrees: list[str], member_by_worktree: dict[str, str] | None
) -> list[tuple[str, str]]:
    mapping = member_by_worktree or {}
    entries = {
        _canonical_path(wt): mapping.get(_canonical_path(wt)) or mapping.get(wt) or Path(wt).name
        for wt in worktrees
        if wt
    }
    return sorted(entries.items(), key=lambda item: len(item[0]), reverse=True)


def _match_member(directory: str, matchers: list[tuple[str, str]]) -> str | None:
    if not directory:
        return None
    real_dir = _canonical_path(directory)
    for real_wt, member in matchers:
        if real_dir == real_wt or real_dir.startswith(real_wt + os.sep):
            return member
    return None


def _new_member_bucket(expected_agent: str, expected_model: str) -> dict[str, Any]:
    return {
        "sessions": 0,
        "root_sessions": 0,
        "assistant_turns": 0,
        "tool_calls": 0,
        "tool_errors": 0,
        "policy_blocks": 0,
        "instruction_reloads": 0,
        "input_tokens": 0,
        "_session_tokens": 0,
        "_observed_models": set(),
        "_observed_agents": set(),
        "expected_agent": expected_agent,
        "expected_model": expected_model,
    }


def _collect_v2_sessions(
    conn: sqlite3.Connection, matchers: list[tuple[str, str]]
) -> dict[str, tuple[str, bool, int]]:
    cols = table_columns(conn, "session_v2")
    if "id" not in cols or "directory" not in cols:
        return {}
    parent_expr = "parent_id" if "parent_id" in cols else "NULL"
    tokens_expr = "COALESCE(tokens_input, 0)" if "tokens_input" in cols else "0"
    rows = conn.execute(
        f"SELECT id, directory, {parent_expr}, {tokens_expr} FROM session_v2"  # nosec B608 - validated constant column expressions
    )
    matched: dict[str, tuple[str, bool, int]] = {}
    for session_id, directory, parent_id, tokens_input in rows:
        member = _match_member(str(directory or ""), matchers)
        if member is not None:
            matched[str(session_id)] = (member, not str(parent_id or "").strip(), _positive_int(tokens_input))
    return matched


def _record_root_route(bucket: dict[str, Any], data: dict[str, Any]) -> None:
    agent = str(data.get("agent") or "").strip()
    if agent in NON_PRIMARY_AGENTS:
        return
    if agent:
        bucket["_observed_agents"].add(agent)
    model = _extract_provider_model(data)
    if model:
        bucket["_observed_models"].add(model)


def _record_v2_message(
    bucket: dict[str, Any], is_root: bool, row: tuple[str, str, int, dict[str, Any]]
) -> None:
    msg_id, msg_type, msg_ts, data = row
    if _is_instruction_reload(msg_type, data):
        bucket["instruction_reloads"] += 1
        return
    if msg_type != "assistant":
        return
    bucket["assistant_turns"] += 1
    bucket["input_tokens"] += _extract_input_tokens(data)
    for call in extract_v2_tool_calls(data, msg_id, msg_ts):
        t_inc, f_inc, b_inc = classify_tool_status(call["status"], call["error"])
        bucket["tool_calls"] += t_inc
        bucket["tool_errors"] += f_inc
        bucket["policy_blocks"] += b_inc
    if is_root:
        _record_root_route(bucket, data)


def _ingest_v2_row(
    row: tuple[Any, Any, Any, Any, Any],
    matched_sessions: dict[str, tuple[str, bool, int]],
    route_defaults: tuple[str, str, dict[str, str]],
    state: tuple[dict[str, dict[str, Any]], set[str]],
) -> None:
    msg_id, session_id, msg_type, msg_ts, raw_data = row
    data = parse_json_dict(raw_data)
    if data is None:
        return
    expected_agent, expected_model, pins = route_defaults
    buckets, active_sessions = state
    sid = str(session_id)
    member, is_root, sess_tokens = matched_sessions[sid]
    bucket = buckets.get(member)
    if bucket is None:
        bucket = _new_member_bucket(expected_agent, pins.get(member.lower(), expected_model))
        buckets[member] = bucket
    if sid not in active_sessions:
        active_sessions.add(sid)
        bucket["sessions"] += 1
        bucket["root_sessions"] += 1 if is_root else 0
        bucket["_session_tokens"] += sess_tokens
    _record_v2_message(bucket, is_root, (str(msg_id), str(msg_type), int(msg_ts or 0), data))


def _scan_v2_message_batches(
    conn: sqlite3.Connection,
    cutoff_ms: int,
    matched_sessions: dict[str, tuple[str, bool, int]],
    route_defaults: tuple[str, str, dict[str, str]],
) -> tuple[dict[str, dict[str, Any]], set[str]]:
    buckets: dict[str, dict[str, Any]] = {}
    active_sessions: set[str] = set()
    session_ids = list(matched_sessions.keys())
    for start in range(0, len(session_ids), _SQL_IN_BATCH_SIZE):
        batch = session_ids[start : start + _SQL_IN_BATCH_SIZE]
        placeholders = ",".join("?" for _ in batch)
        query = (
            "SELECT id, session_id, type, time_created, data FROM session_message "
            "WHERE time_created >= ? AND type IN ('assistant', 'system', 'synthetic') "
            f"AND session_id IN ({placeholders})"  # nosec B608 - parameterized placeholder list
        )
        for row in conn.execute(query, [cutoff_ms, *batch]):
            _ingest_v2_row(row, matched_sessions, route_defaults, (buckets, active_sessions))
    return buckets, active_sessions


def _open_ro_db(db_path: Path) -> sqlite3.Connection:
    conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.5)
    conn.execute("PRAGMA busy_timeout = 500")
    conn.execute("PRAGMA query_only = ON")
    return conn


def scan_v2_shared_db(
    home: Path,
    db_path: Path,
    window_hours: int,
    worktrees: list[str],
    member_by_worktree: dict[str, str] | None,
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    summary = empty_v2_summary()
    matchers = _build_worktree_matcher(worktrees, member_by_worktree)
    if not matchers:
        return [], summary
    cutoff_ms = int((time.time() - window_hours * 3600) * 1000)
    route_defaults = (*load_expected_v2_defaults(home), load_member_model_pins(home))
    conn: sqlite3.Connection | None = None
    try:
        conn = _open_ro_db(db_path)
        if not _REQUIRED_MESSAGE_COLS.issubset(table_columns(conn, "session_message")):
            return [], summary
        summary["v2_db_scanned"] = True
        matched = _collect_v2_sessions(conn, matchers)
        if not matched:
            return [], summary
        buckets, active = _scan_v2_message_batches(conn, cutoff_ms, matched, route_defaults)
    except sqlite3.Error:
        return [], summary
    finally:
        if conn is not None:
            conn.close()

    findings, members = finalize_v2_findings(buckets, window_hours)
    summary.update(
        {
            "v2_sessions_scanned": len(active),
            "v2_assistant_turns": sum(m["assistant_turns"] for m in members.values()),
            "v2_instruction_reloads": sum(m["instruction_reloads"] for m in members.values()),
            "v2_input_tokens": sum(m["input_tokens"] for m in members.values()),
            "tool_calls": sum(m["tool_calls"] for m in members.values()),
            "tool_errors": sum(m["tool_errors"] for m in members.values()),
            "policy_blocks": sum(m["policy_blocks"] for m in members.values()),
            "v2_members": members,
        }
    )
    return findings, summary
