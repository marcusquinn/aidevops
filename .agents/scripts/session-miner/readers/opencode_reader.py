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

import sqlite3
import sys
from pathlib import Path
from typing import Iterator, Optional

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
from readers.opencode_v2_helpers import (
    dedupe_sources,
    iter_v2_sessions,
    parse_json_dict as _parse_json_dict,
    probe_v2_changed,
    table_columns_optional as _table_columns_optional,
    v2_default_db,
    v2_message_texts as _v2_message_texts,
)

DEFAULT_DB = Path.home() / ".local/share/opencode/opencode.db"
_ERROR_TEXT_LIMIT = 50_000
_INPUT_VALUE_LIMIT = 1000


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
        f" {column('parent_id')} AS parent_id,"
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


def _iter_v1_sessions(
    conn: sqlite3.Connection,
    repo_dir: Optional[str],
    since_ms: Optional[int],
    options: ReadOptions,
    seen_ids: set[str],
) -> Iterator[NormalizedSession]:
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
            is_child=bool(row["parent_id"]),
        )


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
        for session in iter_v2_sessions(conn, repo_dir, since_ms, options):
            seen_ids.add(session.session_id)
            yield session
    if has_v1:
        yield from _iter_v1_sessions(conn, repo_dir, since_ms, options, seen_ids)


class OpenCodeReader(HarnessReader):
    """Reader for ``opencode.db`` (V1 + V2) and per-project interactive stores."""

    name = "opencode"

    def default_sources(self) -> list[Path]:
        return dedupe_sources((DEFAULT_DB, v2_default_db()))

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
            changed = probe_v2_changed(conn, since_ms) if has_v2 else False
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
