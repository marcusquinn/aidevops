# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only V1 SQLite reading, online V2 backup, state, and loopback import I/O (GH#42527)."""

from __future__ import annotations

from datetime import datetime
import json
import os
from pathlib import Path
import sqlite3
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.parse import quote
from urllib.request import Request, urlopen

from opencode_db_discovery import (
    V1_SESSION_TABLE,
    V2_SESSION_TABLE,
    has_v1_sessions,
    table_columns,
)
from opencode_v2_mcp_audit import (
    atomic_write_json_private as save_json_private,
    describe_loopback_service_error,
    load_loopback_service,
    read_regular_json,
)

__all__ = [
    "backup_v2_db",
    "describe_loopback_service_error",
    "existing_v2_session_ids",
    "load_json_file",
    "load_loopback_service",
    "open_sqlite_ro",
    "patch_session_archived",
    "post_session_import",
    "read_v1_session_messages",
    "read_v1_sessions_meta",
    "read_v2_session_messages",
    "save_json_private",
]

_SESSION_WANTED_COLS = (
    "id project_id parent_id directory title time_created time_updated agent model "
    "cost tokens_input tokens_output tokens_reasoning tokens_cache_read tokens_cache_write metadata"
).split()


def open_sqlite_ro(db_path: Path) -> sqlite3.Connection:
    """Open *db_path* strictly read-only without creating WAL/SHM side effects."""
    uri = f"file:{quote(str(db_path), safe='/')}?mode=ro"
    conn = sqlite3.connect(uri, uri=True, timeout=15.0)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA query_only = 1")
    return conn


def read_v1_sessions_meta(db_path: Path) -> list[dict[str, Any]]:
    """Read all V1 session rows from *db_path* strictly read-only."""
    if db_path.is_symlink() or not db_path.is_file():
        return []
    try:
        conn = open_sqlite_ro(db_path)
    except sqlite3.Error:
        return []
    with conn:
        if not has_v1_sessions(conn):
            return []
        cols = table_columns(conn, V1_SESSION_TABLE)
        selected = [col for col in _SESSION_WANTED_COLS if col in cols]
        if "id" not in selected:
            return []
        col_sql = ", ".join(selected)
        rows = conn.execute(
            f"SELECT {col_sql} FROM session"  # nosec B608 - columns filtered against _SESSION_WANTED_COLS
        ).fetchall()
        return [dict(row) for row in rows]


def read_v1_session_messages(
    conn: sqlite3.Connection, session_id: str
) -> list[tuple[dict[str, Any], list[dict[str, Any]]]]:
    """Read ordered (message_row, parts_list) for one V1 session."""
    msg_rows = conn.execute(
        "SELECT id, session_id, time_created, time_updated, data FROM message "
        "WHERE session_id = ? ORDER BY time_created ASC, id ASC",
        (session_id,),
    ).fetchall()
    parts_by_msg: dict[str, list[dict[str, Any]]] = {}
    if table_columns(conn, "part"):
        part_rows = conn.execute(
            "SELECT id, message_id, time_created, data FROM part "
            "WHERE session_id = ? ORDER BY time_created ASC, id ASC",
            (session_id,),
        ).fetchall()
        for prow in part_rows:
            pdict = dict(prow)
            parts_by_msg.setdefault(str(pdict["message_id"]), []).append(pdict)
    return [(dict(mrow), parts_by_msg.get(str(mrow["id"]), [])) for mrow in msg_rows]


def existing_v2_session_ids(v2_db: Path | None) -> set[str]:
    """Return session IDs already stored in isolated V2 session_v2 table."""
    if v2_db is None or v2_db.is_symlink() or not v2_db.is_file():
        return set()
    try:
        conn = open_sqlite_ro(v2_db)
    except sqlite3.Error:
        return set()
    with conn:
        if not table_columns(conn, V2_SESSION_TABLE):
            return set()
        return {str(row[0]) for row in conn.execute("SELECT id FROM session_v2")}


def read_v2_session_messages(v2_db: Path | None, session_id: str) -> list[dict[str, Any]] | None:
    """Read ordered V2 messages (id, type, parsed data) for one session; None if unreadable."""
    if v2_db is None or v2_db.is_symlink() or not v2_db.is_file():
        return None
    try:
        conn = open_sqlite_ro(v2_db)
    except sqlite3.Error:
        return None
    with conn:
        try:
            if not table_columns(conn, "session_message"):
                return None
            rows = conn.execute(
                "SELECT id, type, data FROM session_message WHERE session_id = ? "
                "ORDER BY time_created ASC, id ASC",
                (session_id,),
            ).fetchall()
        except sqlite3.Error:
            return None
    out: list[dict[str, Any]] = []
    for row in rows:
        try:
            data = json.loads(row["data"]) if row["data"] else None
        except (TypeError, ValueError):
            data = None
        out.append({"id": str(row["id"]), "type": str(row["type"]), "data": data})
    return out


def backup_v2_db(v2_db: Path) -> Path:
    """Create a hot-safe, quick_check-verified 0600 backup of the V2 SQLite DB."""
    if v2_db.is_symlink() or not v2_db.is_file():
        raise FileNotFoundError(f"V2 DB missing or symlink: {v2_db}")
    backup_dir = v2_db.parent / "aidevops-maintenance" / "backups"
    backup_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(str(backup_dir), 0o700)
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    dest = backup_dir / f"opencode.db.v1-history-backup-{stamp}-{os.getpid()}"
    src_conn = open_sqlite_ro(v2_db)
    dst_conn = sqlite3.connect(str(dest))
    try:
        src_conn.backup(dst_conn)
        check = dst_conn.execute("PRAGMA quick_check").fetchone()
        if not check or str(check[0]).lower() != "ok":
            raise RuntimeError(f"Backup quick_check failed: {check}")
    finally:
        dst_conn.close()
        src_conn.close()
    os.chmod(str(dest), 0o600)
    return dest


def load_json_file(path: Path) -> dict[str, Any]:
    """Read a non-symlink JSON dict file; return empty dict on absence or error."""
    return read_regular_json(path) or {}


def post_session_import(
    base_url: str, headers: dict[str, str], payload: dict[str, Any]
) -> tuple[str, str]:
    """POST one session to /api/experimental/session/import; return (status, detail)."""
    req = Request(
        f"{base_url}/api/experimental/session/import",
        data=json.dumps(payload).encode("utf-8"),
        headers={**headers, "Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urlopen(req, timeout=30) as resp:  # nosec B310 - loopback verified
            code = getattr(resp, "status", 200)
            return ("imported", "") if 200 <= code < 300 else ("error", f"HTTP {code}")
    except HTTPError as exc:
        if exc.code == 409:
            return ("already_present", "")
        return ("error", f"HTTP {exc.code}")
    except (URLError, OSError):
        return ("unreachable", "service-unreachable")


def patch_session_archived(
    base_url: str, headers: dict[str, str], session_id: str, archived: bool = True
) -> tuple[bool, str]:
    """PATCH /api/session/{id} with archived state; return (ok, detail)."""
    req = Request(
        f"{base_url}/api/session/{quote(session_id, safe='')}",
        data=json.dumps({"archived": archived}).encode("utf-8"),
        headers={**headers, "Content-Type": "application/json"},
        method="PATCH",
    )
    try:
        with urlopen(req, timeout=15) as resp:  # nosec B310 - loopback verified
            code = getattr(resp, "status", 200)
            return (True, "") if 200 <= code < 300 else (False, f"HTTP {code}")
    except HTTPError as exc:
        return (False, f"HTTP {exc.code}")
    except (URLError, OSError):
        return (False, "service-unreachable")
