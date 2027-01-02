# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""O(1) SQLite rowid cursor and boundary-identity helpers for OpenCode 2."""

from __future__ import annotations

import sqlite3
from dataclasses import dataclass
from typing import Any

_MAX_ROWID_SQL: dict[str, str] = {
    "session_message": "SELECT COALESCE(MAX(rowid), 0) FROM session_message",
    "session_v2": "SELECT COALESCE(MAX(rowid), 0) FROM session_v2",
}

_ROW_ANCHOR_SQL: dict[str, str] = {
    "session_message": "SELECT rowid, id FROM session_message WHERE rowid <= ? ORDER BY rowid DESC LIMIT 1",
    "session_v2": "SELECT rowid, id FROM session_v2 WHERE rowid <= ? ORDER BY rowid DESC LIMIT 1",
}

_ROW_ID_AT_SQL: dict[str, str] = {
    "session_message": "SELECT id FROM session_message WHERE rowid = ?",
    "session_v2": "SELECT id FROM session_v2 WHERE rowid = ?",
}


@dataclass(frozen=True)
class V2Cursors:
    """Validated incremental scan cursors for one OpenCode 2 SQLite DB."""

    prev_msg: int
    prev_sess: int
    max_msg: int
    max_sess: int
    min_msg: int
    need_reset: bool


def max_rowid(conn: sqlite3.Connection, tables: set[str], table: str) -> int:
    """Return ``MAX(rowid)`` for ``table`` (0 if absent or empty)."""
    if table not in tables:
        return 0
    row = conn.execute(_MAX_ROWID_SQL[table]).fetchone()
    return int(row[0] or 0) if row else 0


def min_msg_rowid(conn: sqlite3.Connection, tables: set[str]) -> int:
    """Return ``MIN(rowid)`` for ``session_message`` (0 if absent or empty)."""
    if "session_message" not in tables:
        return 0
    row = conn.execute("SELECT COALESCE(MIN(rowid), 0) FROM session_message").fetchone()
    return int(row[0] or 0) if row else 0


def row_anchor(conn: sqlite3.Connection, tables: set[str], table: str, rowid: int) -> tuple[int, str]:
    """Return ``(actual_rowid, id)`` at or before ``rowid`` for boundary validation."""
    if table not in tables or rowid <= 0:
        return 0, ""
    row = conn.execute(_ROW_ANCHOR_SQL[table], (rowid,)).fetchone()
    return (int(row[0]), str(row[1] or "")) if row else (0, "")


def _anchor_matches(
    conn: sqlite3.Connection, tables: set[str], table: str, rowid: int, saved_id: str,
) -> bool:
    if rowid <= 0:
        return True
    if table not in tables or not saved_id:
        return False
    row = conn.execute(_ROW_ID_AT_SQL[table], (rowid,)).fetchone()
    return row is not None and str(row[0] or "") == saved_id


def initial_v2_cursors(
    conn: sqlite3.Connection, tables: set[str], state: dict[str, Any],
) -> V2Cursors:
    """Validate saved rowid boundary identities and return starting scan cursors."""
    max_msg = max_rowid(conn, tables, "session_message")
    max_sess = max_rowid(conn, tables, "session_v2")
    min_msg = min_msg_rowid(conn, tables)
    prev_msg = int(state.get("msg_rowid") or 0)
    prev_sess = int(state.get("sess_rowid") or 0)
    saved_min = int(state.get("msg_min_rowid") or 0)
    anchor_rowid = int(state.get("msg_anchor_rowid") or prev_msg)
    msg_ok = prev_msg == 0 or (
        saved_min == min_msg
        and _anchor_matches(conn, tables, "session_message", anchor_rowid, str(state.get("msg_anchor_id") or ""))
    )
    sess_ok = _anchor_matches(conn, tables, "session_v2", prev_sess, str(state.get("sess_anchor_id") or ""))
    need_reset = any(
        (
            not state.get("v2_inc"),
            max_msg < prev_msg,
            max_sess < prev_sess,
            not msg_ok,
            not sess_ok,
        )
    )
    if need_reset:
        return V2Cursors(0, 0, max_msg, max_sess, min_msg, True)
    return V2Cursors(prev_msg, prev_sess, max_msg, max_sess, min_msg, False)
