#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""OpenCode 2 SQLite (session_v2 / session_message) helpers for session-miner."""

from __future__ import annotations

import json
import os
import sqlite3
from pathlib import Path
from typing import Any, Iterator, Optional

from extract_shared import extraction_scope_params, repo_scope_clause
from harness_schema import (
    CANONICAL_INPUT_KEYS,
    NormalizedMessage,
    NormalizedSession,
    NormalizedTextPart,
    NormalizedToolCall,
    ReadOptions,
)

_ERROR_TEXT_LIMIT = 50_000
_INPUT_VALUE_LIMIT = 1000
_SAFE_TABLES = frozenset({"session", "session_v2", "message", "session_message", "part"})


def v2_default_db() -> Path:
    """Return the isolated OpenCode 2 SQLite DB path."""
    explicit_data = os.environ.get("AIDEVOPS_OPENCODE_V2_DATA_HOME", "").strip()
    if explicit_data:
        return Path(explicit_data).expanduser() / "opencode" / "opencode.db"
    explicit_root = os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT", "").strip()
    if explicit_root:
        return Path(explicit_root).expanduser() / "data" / "opencode" / "opencode.db"
    return Path.home() / ".aidevops" / "runtimes" / "opencode-v2" / "data" / "opencode" / "opencode.db"


def table_columns_optional(conn: sqlite3.Connection, table: str) -> set[str]:
    """Return column names for a known table, or empty set when absent."""
    if table not in _SAFE_TABLES:
        return set()
    return {row[1] for row in conn.execute(f"PRAGMA table_info({table})")}  # nosec B608 - validated allowlist


def parse_json_dict(raw: Any) -> dict[str, Any]:
    if isinstance(raw, dict):
        return raw
    if not isinstance(raw, str) or not raw:
        return {}
    try:
        parsed = json.loads(raw)
    except (json.JSONDecodeError, TypeError, ValueError):
        return {}
    return parsed if isinstance(parsed, dict) else {}


def v2_message_texts(msg_type: str, data: dict[str, Any]) -> list[str]:
    if msg_type == "user":
        text = data.get("text")
        return [text] if isinstance(text, str) and text else []
    content = data.get("content") if msg_type == "assistant" else None
    if not isinstance(content, list):
        return []
    return [
        item["text"]
        for item in content
        if isinstance(item, dict) and item.get("type") == "text" and isinstance(item.get("text"), str) and item["text"]
    ]


def _v2_model_id(data: dict[str, Any]) -> str:
    model_obj = data.get("model")
    if isinstance(model_obj, dict):
        return str(model_obj.get("id") or model_obj.get("modelID") or "")
    return str(data.get("modelID") or "")


def _v2_error_text(error_value: Any) -> str:
    if isinstance(error_value, str):
        return error_value[:_ERROR_TEXT_LIMIT]
    if not isinstance(error_value, dict):
        return ""
    msg = error_value.get("message") or error_value.get("error") or error_value.get("name")
    text = msg if isinstance(msg, str) and msg else json.dumps(error_value, sort_keys=True)
    return text[:_ERROR_TEXT_LIMIT]


def _v2_projected_input(raw_input: Any) -> dict[str, str]:
    if not isinstance(raw_input, dict):
        return {}
    return {
        key: value[:_INPUT_VALUE_LIMIT]
        for key in CANONICAL_INPUT_KEYS
        for value in (raw_input.get(key),)
        if isinstance(value, str) and value
    }


def _v2_text_parts(msg_type: str, data: dict[str, Any], options: ReadOptions) -> list[NormalizedTextPart]:
    if not options.include_text:
        return []
    if msg_type in ("synthetic", "system"):
        text = data.get("text")
        return [NormalizedTextPart(text=text, synthetic=True)] if isinstance(text, str) and text else []
    if msg_type == "user":
        return [NormalizedTextPart(text=t, synthetic=False) for t in v2_message_texts(msg_type, data)]
    if msg_type == "assistant" and options.include_assistant_text:
        return [
            NormalizedTextPart(text=trimmed, synthetic=False)
            for t in v2_message_texts(msg_type, data)
            for trimmed in (t[: options.assistant_text_chars],)
            if trimmed
        ]
    return []


def _v2_tool_call(item: dict[str, Any], idx: int, message: NormalizedMessage) -> NormalizedToolCall:
    state = item.get("state") if isinstance(item.get("state"), dict) else {}
    item_time = item.get("time") if isinstance(item.get("time"), dict) else {}
    created = item_time.get("created")
    call_ts = created if isinstance(created, int) else message.timestamp_ms
    return NormalizedToolCall(
        tool=str(item.get("name") or item.get("tool") or ""),
        tool_input=_v2_projected_input(state.get("input")),
        status=str(state.get("status") or ""),
        error_text=_v2_error_text(state.get("error")),
        timestamp_ms=int(call_ts or 0),
        message_id=message.message_id,
        call_id=str(item.get("id") or f"{message.message_id}:tool:{idx}"),
        model_id=message.model_id,
    )


def _load_v2_messages(
    conn: sqlite3.Connection, session_id: str, options: ReadOptions,
) -> list[NormalizedMessage]:
    rows = conn.execute(
        """SELECT id, type, time_created, data
           FROM session_message
           WHERE session_id = ?
             AND type IN ('user', 'assistant', 'synthetic', 'system')
           ORDER BY time_created ASC, seq ASC, id ASC""",
        (session_id,),
    ).fetchall()
    messages: list[NormalizedMessage] = []
    for row in rows:
        msg_type = str(row["type"] or "")
        data = parse_json_dict(row["data"])
        message = NormalizedMessage(
            message_id=str(row["id"]),
            role="assistant" if msg_type == "assistant" else "user",
            timestamp_ms=int(row["time_created"] or 0),
            model_id=_v2_model_id(data),
        )
        message.parts.extend(_v2_text_parts(msg_type, data, options))
        content = data.get("content") if (options.include_tools and msg_type == "assistant") else None
        if isinstance(content, list):
            message.tool_calls.extend(
                _v2_tool_call(item, idx, message)
                for idx, item in enumerate(content)
                if isinstance(item, dict) and item.get("type") == "tool"
            )
        messages.append(message)
    return messages


def _v2_session_rows(
    conn: sqlite3.Connection, repo_dir: Optional[str], since_ms: Optional[int],
) -> sqlite3.Cursor:
    columns = table_columns_optional(conn, "session_v2")
    col = lambda name: f"s.{name}" if name in columns else "NULL"
    order = "s.time_created ASC, s.id ASC" if "time_created" in columns else "s.rowid ASC"
    since_clause = (
        " AND s.id IN (SELECT id FROM session_v2 WHERE time_updated >= :since_ms"
        " UNION SELECT session_id FROM session_message WHERE time_created > :since_ms)"
        if since_ms is not None else ""
    )
    query = (
        f"SELECT s.id AS id, {col('title')} AS title, {col('directory')} AS directory,"  # nosec B608
        f" {col('parent_id')} AS parent_id,"
        f" {col('time_created')} AS time_created, {col('time_updated')} AS time_updated"
        " FROM session_v2 s WHERE 1 = 1"
        + repo_scope_clause(repo_dir)
        + since_clause
        + f" ORDER BY {order}"
    )
    return conn.execute(query, extraction_scope_params(repo_dir, since_ms))


def dedupe_sources(candidates: tuple[Path, ...]) -> list[Path]:
    """Return existing non-symlink DB paths without duplicate files."""
    existing = [p for p in candidates if not p.is_symlink() and p.is_file()]
    unique: list[Path] = []
    for path in existing:
        if not any(os.path.samefile(path, prev) for prev in unique):
            unique.append(path)
    return unique


def probe_v2_changed(conn: sqlite3.Connection, since_ms: int) -> bool:
    """Return True if V2 tables contain rows newer than *since_ms*."""
    return bool(conn.execute(
        """SELECT EXISTS(SELECT 1 FROM session_v2 WHERE time_updated > :since)
               OR EXISTS(SELECT 1 FROM session_message WHERE time_created > :since)""",
        {"since": since_ms},
    ).fetchone()[0])


def iter_v2_sessions(
    conn: sqlite3.Connection,
    repo_dir: Optional[str],
    since_ms: Optional[int],
    options: ReadOptions,
) -> Iterator[NormalizedSession]:
    """Yield normalized V2 sessions from *conn*, oldest first."""
    for row in _v2_session_rows(conn, repo_dir, since_ms):
        sid = str(row["id"])
        yield NormalizedSession(
            harness="opencode",
            session_id=sid,
            directory=row["directory"] or "",
            title=row["title"] or "",
            time_created_ms=int(row["time_created"] or 0),
            time_updated_ms=int(row["time_updated"] or 0),
            messages=_load_v2_messages(conn, sid, options),
            is_child=bool(row["parent_id"]),
        )
