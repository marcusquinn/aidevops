#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""OpenCode V1 + V2 SQLite database discovery and schema detection helpers."""

from __future__ import annotations

import glob
import os
import sqlite3
from pathlib import Path
from typing import Iterable

V1_SESSION_TABLE = "session"
V2_SESSION_TABLE = "session_v2"
V1_MESSAGE_TABLE = "message"
V2_MESSAGE_TABLE = "session_message"
_SAFE_TABLES = frozenset({
    "session",
    "session_v2",
    "message",
    "session_message",
    "part",
    "event",
    "project",
})


def v2_data_dir(home: Path | None = None) -> Path | None:
    """Return the isolated OpenCode 2 data directory (containing opencode/opencode.db)."""
    explicit_data = os.environ.get("AIDEVOPS_OPENCODE_V2_DATA_HOME", "").strip()
    if explicit_data:
        return Path(explicit_data).expanduser()
    explicit_root = os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT", "").strip()
    if explicit_root:
        return Path(explicit_root).expanduser() / "data"
    base_home = home if home is not None else Path.home()
    return base_home / ".aidevops" / "runtimes" / "opencode-v2" / "data"


def v2_db_path(home: Path | None = None) -> Path | None:
    """Return the isolated OpenCode 2 SQLite DB path when it exists safely."""
    data_root = v2_data_dir(home)
    if data_root is None or data_root.is_symlink():
        return None
    opencode_dir = data_root / "opencode"
    db_file = opencode_dir / "opencode.db"
    if opencode_dir.is_symlink() or db_file.is_symlink() or not db_file.is_file():
        return None
    return db_file


def archive_segments(directory: Path) -> list[Path]:
    """Return legacy archive DB plus monthly segments beside *directory*."""
    pattern = str(directory / "opencode-archive-[0-9][0-9][0-9][0-9]-[0-1][0-9].db")
    found = [directory / "opencode-archive.db"]
    found.extend(Path(item) for item in sorted(glob.glob(pattern)))
    return [item for item in found if item.is_file() and not item.is_symlink()]


def dedupe_existing_files(candidates: Iterable[Path]) -> list[Path]:
    """Return existing non-symlink files deduplicated by (st_dev, st_ino)."""
    deduped: list[Path] = []
    seen: set[tuple[int, int]] = set()
    for item in candidates:
        if item.is_symlink() or not item.is_file():
            continue
        try:
            st = item.stat()
        except OSError:
            continue
        key = (st.st_dev, st.st_ino)
        if key not in seen:
            seen.add(key)
            deduped.append(item)
    return deduped


def _same_inode(path_a: Path, path_b: Path | None) -> bool:
    if path_b is None:
        return False
    try:
        st_a, st_b = path_a.stat(), path_b.stat()
    except OSError:
        return False
    return (st_a.st_dev, st_a.st_ino) == (st_b.st_dev, st_b.st_ino)


def _v1_db_dirs(home: Path | None = None, work_dir: Path | None = None) -> list[Path]:
    base_home = home if home is not None else Path.home()
    env_work = os.environ.get("AIDEVOPS_WORK_DIR", "").strip()
    base_work = (
        work_dir
        if work_dir is not None
        else (Path(env_work).expanduser() if env_work else base_home / ".aidevops" / ".agent-workspace" / "work")
    )
    dirs = [base_home / ".local" / "share" / "opencode"]
    for prefix in ("opencode-interactive", "opencode-server"):
        pattern = str(base_work / prefix / "*" / "opencode")
        dirs.extend(Path(item) for item in sorted(glob.glob(pattern)))
    return dirs


def discover_v1_databases(
    home: Path | None = None, work_dir: Path | None = None
) -> list[Path]:
    """Discover active non-symlink OpenCode V1 SQLite DBs excluding isolated V2."""
    v2_db = v2_db_path(home)
    candidates = [folder / "opencode.db" for folder in _v1_db_dirs(home, work_dir)]
    return [db for db in dedupe_existing_files(candidates) if not _same_inode(db, v2_db)]


def discover_v1_archive_segments(
    home: Path | None = None, work_dir: Path | None = None
) -> list[Path]:
    """Discover sealed V1 opencode-archive*.db segments (read-only by default)."""
    found: list[Path] = []
    for folder in _v1_db_dirs(home, work_dir):
        if folder.is_dir() and not folder.is_symlink():
            found.extend(archive_segments(folder))
    return dedupe_existing_files(found)


def table_columns(conn: sqlite3.Connection, table: str) -> set[str]:
    """Return column names for a known OpenCode table, or empty set when absent."""
    if table not in _SAFE_TABLES:
        return set()
    rows = conn.execute("SELECT name FROM pragma_table_info(?)", (table,)).fetchall()
    return {str(row[0]) for row in rows}


def has_v2_sessions(conn: sqlite3.Connection) -> bool:
    """Return True when OpenCode 2 session_v2 + session_message tables exist."""
    return bool(table_columns(conn, V2_SESSION_TABLE) and table_columns(conn, V2_MESSAGE_TABLE))


def has_v1_sessions(conn: sqlite3.Connection) -> bool:
    """Return True when OpenCode 1 session + message tables exist."""
    return bool(table_columns(conn, V1_SESSION_TABLE) and table_columns(conn, V1_MESSAGE_TABLE))


def detect_session_tables(conn: sqlite3.Connection) -> tuple[str, ...]:
    """Return present session table names in V2-first precedence order."""
    return tuple(
        table for table in (V2_SESSION_TABLE, V1_SESSION_TABLE) if table_columns(conn, table)
    )


def session_exists(conn: sqlite3.Connection, session_id: str) -> bool:
    """Return True if *session_id* exists in session_v2 or session."""
    for table in detect_session_tables(conn):
        row = conn.execute(
            f"SELECT 1 FROM {table} WHERE id = ? LIMIT 1",  # nosec B608 - validated constant table name
            (session_id,),
        ).fetchone()
        if row is not None:
            return True
    return False
