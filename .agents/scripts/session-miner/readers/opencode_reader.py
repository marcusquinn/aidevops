#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""OpenCode SQLite reader: the only module that knows OpenCode's storage schema.

Reads ``opencode.db`` and per-project interactive stores strictly read-only. The
queries stay within the ``session``/``message``/``part`` tables and use
``json_extract`` for payload fields, and missing optional columns degrade to NULL
so additive schema changes (OpenCode V2) do not break extraction.
"""

from __future__ import annotations

import json
import os
import sqlite3
import sys
from pathlib import Path
from typing import Any, Iterator, Optional

from extract_shared import (
    extraction_scope_params,
    repo_scope_clause,
    session_scope_clause,
)
from harness_schema import (
    CANONICAL_INPUT_KEYS,
    NormalizedMessage,
    NormalizedSession,
    NormalizedTextPart,
    NormalizedToolCall,
    ReadOptions,
)
from readers import (
    PROBE_ABSENT,
    PROBE_CHANGED,
    PROBE_UNCHANGED,
    HarnessReader,
    VaultDenied,
    vault_gate,
)

DEFAULT_DB = Path.home() / ".local/share/opencode/opencode.db"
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


def _table_columns_optional(conn: sqlite3.Connection, table: str) -> set[str]:
    """Return column names for a known table, or empty set when absent."""
    if table not in _SAFE_TABLES:
        return set()
    return {row[1] for row in conn.execute(f"PRAGMA table_info({table})")}  # nosec B608 - validated allowlist


def connect_db(db_path: Path) -> sqlite3.Connection:
    """Connect to a session database read-only."""
    if not db_path.exists():
        print(f"Error: Database not found at {db_path}", file=sys.stderr)
        sys.exit(1)

    conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    conn.row_factory = sqlite3.Row
    return conn


def resolve_managed_history_db(db_path: Path) -> Path:
    """Return the Vault-gated OpenCode DB path when managed history is enabled."""
    try:
        managed = vault_gate("opencode")
    except VaultDenied as denied:
        print(denied.message, file=sys.stderr)
        sys.exit(denied.returncode)
    return managed if managed is not None else db_path


def _columns(conn: sqlite3.Connection, table: str) -> set[str]:
    """Return the column names of *table*, raising if the table is missing."""
    names = {row[1] for row in conn.execute(f"PRAGMA table_info({table})")}  # nosec B608 - fixed names
    if not names:
        raise sqlite3.OperationalError(f"no such table: {table}")
    return names


def fetch_text_parts(conn: sqlite3.Connection, message_id: str) -> list[str]:
    """Return non-synthetic text-part strings for a given message (V1 or V2)."""
    if _table_columns_optional(conn, "part"):
        rows = conn.execute(
            """SELECT json_extract(data, '$.text') as text
               FROM part
               WHERE message_id = ?
                 AND json_extract(data, '$.type') = 'text'
                 AND COALESCE(json_extract(data, '$.synthetic'), 0) NOT IN (1, 'true')""",
            (message_id,),
        ).fetchall()
        found = [row["text"] for row in rows if row["text"]]
        if found:
            return found
    if _table_columns_optional(conn, "session_message"):
        row = conn.execute(
            "SELECT type, data FROM session_message WHERE id = ? LIMIT 1",
            (message_id,),
        ).fetchone()
        if row is not None:
            return _v2_message_texts(row["type"], _parse_json_dict(row["data"]))
    return []


def _parse_json_dict(raw: Any) -> dict[str, Any]:
    if isinstance(raw, dict):
        return raw
    if not isinstance(raw, str) or not raw:
        return {}
    try:
        parsed = json.loads(raw)
    except (json.JSONDecodeError, TypeError, ValueError):
        return {}
    return parsed if isinstance(parsed, dict) else {}


def _v2_message_texts(msg_type: str, data: dict[str, Any]) -> list[str]:
    if msg_type == "user":
        text = data.get("text")
        return [text] if isinstance(text, str) and text else []
    if msg_type == "assistant":
        content = data.get("content")
        if not isinstance(content, list):
            return []
        return [
            item["text"]
            for item in content
            if isinstance(item, dict)
            and item.get("type") == "text"
            and isinstance(item.get("text"), str)
            and item["text"]
        ]
    return []


def _v2_model_id(data: dict[str, Any]) -> str:
    model_obj = data.get("model")
    if isinstance(model_obj, dict):
        return str(model_obj.get("id") or model_obj.get("modelID") or "")
    return str(data.get("modelID") or "")


def _v2_error_text(error_value: Any) -> str:
    if isinstance(error_value, str):
        return error_value[:_ERROR_TEXT_LIMIT]
    if isinstance(error_value, dict):
        msg = error_value.get("message") or error_value.get("error") or error_value.get("name")
        if isinstance(msg, str) and msg:
            return msg[:_ERROR_TEXT_LIMIT]
        return json.dumps(error_value, sort_keys=True)[:_ERROR_TEXT_LIMIT]
    return ""


def _v2_projected_input(raw_input: Any) -> dict[str, str]:
    if not isinstance(raw_input, dict):
        return {}
    projected: dict[str, str] = {}
    for key in CANONICAL_INPUT_KEYS:
        value = raw_input.get(key)
        if isinstance(value, str) and value:
            projected[key] = value[:_INPUT_VALUE_LIMIT]
    return projected


def _v2_session_rows(
    conn: sqlite3.Connection, repo_dir: Optional[str], since_ms: Optional[int],
) -> sqlite3.Cursor:
    """Select in-scope V2 sessions, oldest first."""
    columns = _table_columns_optional(conn, "session_v2")

    def column(name: str) -> str:
        return f"s.{name}" if name in columns else "NULL"

    order = "s.time_created ASC, s.id ASC" if "time_created" in columns else "s.rowid ASC"
    since_clause = ""
    if since_ms is not None:
        since_clause = (
            " AND s.id IN (SELECT id FROM session_v2 WHERE time_updated >= :since_ms"
            " UNION SELECT session_id FROM session_message WHERE time_created > :since_ms)"
        )
    query = (
        f"SELECT s.id AS id, {column('title')} AS title, {column('directory')} AS directory,"  # nosec B608
        f" {column('time_created')} AS time_created, {column('time_updated')} AS time_updated"
        " FROM session_v2 s WHERE 1 = 1"
        + repo_scope_clause(repo_dir)
        + since_clause
        + f" ORDER BY {order}"
    )
    return conn.execute(query, extraction_scope_params(repo_dir, since_ms))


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
        msg_id = str(row["id"])
        msg_ts = int(row["time_created"] or 0)
        data = _parse_json_dict(row["data"])
        role = "assistant" if msg_type == "assistant" else "user"
        message = NormalizedMessage(
            message_id=msg_id,
            role=role,
            timestamp_ms=msg_ts,
            model_id=_v2_model_id(data),
        )
        if options.include_text:
            if msg_type in ("synthetic", "system"):
                text = data.get("text")
                if isinstance(text, str) and text:
                    message.parts.append(NormalizedTextPart(text=text, synthetic=True))
            elif msg_type == "user":
                for text in _v2_message_texts(msg_type, data):
                    message.parts.append(NormalizedTextPart(text=text, synthetic=False))
            elif msg_type == "assistant" and options.include_assistant_text:
                for text in _v2_message_texts(msg_type, data):
                    trimmed = text[: options.assistant_text_chars]
                    if trimmed:
                        message.parts.append(NormalizedTextPart(text=trimmed, synthetic=False))
        if options.include_tools and msg_type == "assistant":
            content = data.get("content")
            if isinstance(content, list):
                for idx, item in enumerate(content):
                    if not isinstance(item, dict) or item.get("type") != "tool":
                        continue
                    state = item.get("state") if isinstance(item.get("state"), dict) else {}
                    item_time = item.get("time") if isinstance(item.get("time"), dict) else {}
                    call_ts = item_time.get("created") if isinstance(item_time.get("created"), int) else msg_ts
                    message.tool_calls.append(NormalizedToolCall(
                        tool=str(item.get("name") or item.get("tool") or ""),
                        tool_input=_v2_projected_input(state.get("input")),
                        status=str(state.get("status") or ""),
                        error_text=_v2_error_text(state.get("error")),
                        timestamp_ms=int(call_ts or 0),
                        message_id=msg_id,
                        call_id=str(item.get("id") or f"{msg_id}:tool:{idx}"),
                        model_id=message.model_id,
                    ))
        messages.append(message)
    return messages


def _session_rows(
    conn: sqlite3.Connection, repo_dir: Optional[str], since_ms: Optional[int],
) -> sqlite3.Cursor:
    """Select in-scope sessions, oldest first, pruning inactive sessions."""
    columns = _columns(conn, "session")

    def column(name: str) -> str:
        return f"s.{name}" if name in columns else "NULL"

    order = "s.time_created ASC, s.id ASC" if "time_created" in columns else "s.rowid ASC"
    # Only fixed identifiers are interpolated; scope values are bound parameters.
    query = (
        f"SELECT s.id AS id, {column('title')} AS title, {column('directory')} AS directory,"  # nosec B608
        f" {column('time_created')} AS time_created, {column('time_updated')} AS time_updated"
        " FROM session s WHERE 1 = 1"
        + repo_scope_clause(repo_dir)
        + session_scope_clause(since_ms)
        + f" ORDER BY {order}"
    )
    return conn.execute(query, extraction_scope_params(repo_dir, since_ms))


def _load_messages(conn: sqlite3.Connection, session_id: str) -> list[NormalizedMessage]:
    rows = conn.execute(
        """SELECT m.id AS id, m.time_created AS ts,
                  json_extract(m.data, '$.role') AS role,
                  json_extract(m.data, '$.modelID') AS model
           FROM message m
           WHERE m.session_id = ?
           ORDER BY m.time_created ASC, m.id ASC""",
        (session_id,),
    ).fetchall()
    return [
        NormalizedMessage(
            message_id=row["id"],
            role=row["role"] or "",
            timestamp_ms=int(row["ts"] or 0),
            model_id=row["model"] or "",
        )
        for row in rows
    ]


def _attach_text_parts(
    conn: sqlite3.Connection, session_id: str, by_id: dict[str, NormalizedMessage],
    options: ReadOptions,
) -> None:
    roles = ("user", "assistant") if options.include_assistant_text else ("user",)
    placeholders = ",".join("?" for _ in roles)
    rows = conn.execute(
        f"""SELECT p.message_id AS message_id,
                  CASE WHEN json_extract(m.data, '$.role') = 'user'
                       THEN json_extract(p.data, '$.text')
                       ELSE substr(json_extract(p.data, '$.text'), 1, ?) END AS text,
                  COALESCE(json_extract(p.data, '$.synthetic'), 0) IN (1, 'true') AS synthetic
           FROM part p JOIN message m ON p.message_id = m.id
           WHERE m.session_id = ?
             AND json_extract(m.data, '$.role') IN ({placeholders})
             AND json_extract(p.data, '$.type') = 'text'
           ORDER BY p.message_id, p.id""",  # nosec B608 - placeholders only
        (options.assistant_text_chars, session_id, *roles),
    )
    for row in rows:
        message = by_id.get(row["message_id"])
        if message is not None and row["text"]:
            message.parts.append(NormalizedTextPart(text=row["text"], synthetic=bool(row["synthetic"])))


def _projected_input(row: sqlite3.Row) -> dict[str, str]:
    """Return the canonical input keys of a tool part (extracted, never bulk)."""
    projected: dict[str, str] = {}
    for key in CANONICAL_INPUT_KEYS:
        value = row[f"in_{key}"]
        if isinstance(value, str) and value:
            projected[key] = value
    return projected


def _attach_tool_calls(
    conn: sqlite3.Connection, session_id: str, by_id: dict[str, NormalizedMessage],
) -> None:
    input_columns = ", ".join(
        f"substr(json_extract(p.data, '$.state.input.{key}'), 1, {_INPUT_VALUE_LIMIT}) AS in_{key}"
        for key in CANONICAL_INPUT_KEYS
    )
    rows = conn.execute(
        f"""SELECT p.id AS id, p.message_id AS message_id, p.time_created AS ts,
                  json_extract(p.data, '$.tool') AS tool,
                  json_extract(p.data, '$.state.status') AS status,
                  substr(json_extract(p.data, '$.state.error'), 1, {_ERROR_TEXT_LIMIT}) AS error_text,
                  {input_columns}
           FROM part p JOIN message m ON p.message_id = m.id
           WHERE m.session_id = ?
             AND json_extract(p.data, '$.type') = 'tool'
           ORDER BY p.time_created ASC, p.id ASC""",  # nosec B608 - fixed identifiers only
        (session_id,),
    )
    for row in rows:
        message = by_id.get(row["message_id"])
        if message is None:
            continue
        message.tool_calls.append(NormalizedToolCall(
            tool=row["tool"] or "",
            tool_input=_projected_input(row),
            # completed/error pass through; in-flight states (running, pending)
            # keep their raw name so they never count as a successful recovery.
            status=row["status"] or "",
            error_text=row["error_text"] or "",
            timestamp_ms=int(row["ts"] or 0),
            message_id=message.message_id,
            call_id=row["id"],
            model_id=message.model_id,
        ))


def iter_sessions_from_conn(
    conn: sqlite3.Connection,
    repo_dir: Optional[str] = None,
    since_ms: Optional[int] = None,
    options: Optional[ReadOptions] = None,
) -> Iterator[NormalizedSession]:
    """Yield normalized sessions from an open OpenCode V1, V2, or hybrid connection.

    One session is materialised at a time, so memory stays bounded by the
    largest in-scope session rather than the whole database.
    """
    options = options or ReadOptions(include_text=True, include_assistant_text=True, include_tools=True)
    has_v2 = bool(_table_columns_optional(conn, "session_v2") and _table_columns_optional(conn, "session_message"))
    has_v1 = bool(
        _table_columns_optional(conn, "session")
        and _table_columns_optional(conn, "message")
        and _table_columns_optional(conn, "part")
    )
    if not has_v2 and not has_v1:
        raise sqlite3.OperationalError("no such table: session")

    seen_ids: set[str] = set()
    if has_v2:
        for row in _v2_session_rows(conn, repo_dir, since_ms):
            sid = str(row["id"])
            seen_ids.add(sid)
            yield NormalizedSession(
                harness="opencode",
                session_id=sid,
                directory=row["directory"] or "",
                title=row["title"] or "",
                time_created_ms=int(row["time_created"] or 0),
                time_updated_ms=int(row["time_updated"] or 0),
                messages=_load_v2_messages(conn, sid, options),
            )

    if has_v1:
        for row in _session_rows(conn, repo_dir, since_ms):
            sid = str(row["id"])
            if sid in seen_ids:
                continue
            messages = _load_messages(conn, sid)
            by_id = {message.message_id: message for message in messages}
            if options.include_text:
                _attach_text_parts(conn, sid, by_id, options)
            if options.include_tools:
                _attach_tool_calls(conn, sid, by_id)
            yield NormalizedSession(
                harness="opencode",
                session_id=sid,
                directory=row["directory"] or "",
                title=row["title"] or "",
                time_created_ms=int(row["time_created"] or 0),
                time_updated_ms=int(row["time_updated"] or 0),
                messages=messages,
            )


class OpenCodeReader(HarnessReader):
    """Reader for ``opencode.db`` (V1 + V2) and per-project interactive stores."""

    name = "opencode"

    def default_sources(self) -> list[Path]:
        sources: list[Path] = []
        seen_inodes: set[tuple[int, int]] = set()
        for candidate in (DEFAULT_DB, v2_default_db()):
            if not candidate.is_file() or candidate.is_symlink():
                continue
            try:
                st = candidate.stat()
            except OSError:
                continue
            key = (st.st_dev, st.st_ino)
            if key not in seen_inodes:
                seen_inodes.add(key)
                sources.append(candidate)
        return sources

    def probe(self, source: Path, since_ms: Optional[int]) -> str:
        if not source.is_file():
            return PROBE_ABSENT
        if since_ms is None:
            return PROBE_CHANGED
        conn = sqlite3.connect(f"file:{source}?mode=ro", uri=True, timeout=2.0)
        try:
            has_v2 = bool(_table_columns_optional(conn, "session_v2") and _table_columns_optional(conn, "session_message"))
            has_v1 = bool(
                _table_columns_optional(conn, "session")
                and _table_columns_optional(conn, "message")
                and _table_columns_optional(conn, "part")
            )
            if not has_v2 and not has_v1:
                return PROBE_CHANGED
            changed = False
            if has_v2:
                changed = bool(conn.execute(
                    """SELECT EXISTS(SELECT 1 FROM session_v2 WHERE time_updated > :since)
                           OR EXISTS(SELECT 1 FROM session_message WHERE time_created > :since)""",
                    {"since": since_ms},
                ).fetchone()[0])
            if not changed and has_v1:
                changed = bool(conn.execute(
                    """SELECT EXISTS(SELECT 1 FROM session WHERE time_updated > :since)
                           OR EXISTS(SELECT 1 FROM message WHERE time_created > :since)
                           OR EXISTS(SELECT 1 FROM (SELECT time_created FROM part ORDER BY rowid DESC LIMIT 1000)
                                     WHERE time_created > :since)""",
                    {"since": since_ms},
                ).fetchone()[0])
        except sqlite3.Error:
            return PROBE_CHANGED
        finally:
            conn.close()
        return PROBE_CHANGED if changed else PROBE_UNCHANGED

    def iter_sessions(
        self,
        source: Path,
        repo_dir: Optional[str] = None,
        since_ms: Optional[int] = None,
        options: Optional[ReadOptions] = None,
    ) -> Iterator[NormalizedSession]:
        conn = connect_db(source)
        try:
            yield from iter_sessions_from_conn(conn, repo_dir, since_ms, options)
        finally:
            conn.close()
