# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""SQLite schema, migration, and persistence helpers for multi-harness cache."""

from __future__ import annotations

import contextlib
import fcntl
import json
import os
import sqlite3
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterator

from profile_harness_metrics.common import ParsedSource, UsageRow, is_regular_file
from profile_harness_metrics.opencode_v2 import V2SyncChunk

CACHE_SCHEMA_VERSION = "2"
CACHE_STATUS_COMPLETE = "complete"
CACHE_STATUS_LAGGING = "lagging"
CACHE_STATUS_INCOMPLETE = "incomplete"
CACHE_STATUS_ERROR = "error"

_PENDING_TABLE_DDL = """
CREATE TABLE IF NOT EXISTS harness_usage_pending (
    source_path TEXT NOT NULL,
    harness TEXT NOT NULL,
    hour TEXT NOT NULL,
    model_id TEXT NOT NULL,
    session_id TEXT NOT NULL,
    requests INTEGER NOT NULL,
    tokens_input INTEGER NOT NULL,
    tokens_output INTEGER NOT NULL,
    tokens_cache_read INTEGER NOT NULL,
    tokens_cache_write INTEGER NOT NULL,
    duration_ms REAL NOT NULL,
    duration_invalid INTEGER NOT NULL,
    PRIMARY KEY (source_path, harness, hour, model_id, session_id)
) WITHOUT ROWID;
"""

_CACHE_DDL = (
    """
CREATE TABLE IF NOT EXISTS cache_meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS source_files (
    source_path TEXT PRIMARY KEY,
    harness TEXT NOT NULL,
    size_bytes INTEGER NOT NULL,
    mtime_ns INTEGER NOT NULL,
    extra_json TEXT NOT NULL DEFAULT '{}'
);
CREATE TABLE IF NOT EXISTS harness_usage (
    source_path TEXT NOT NULL,
    harness TEXT NOT NULL,
    hour TEXT NOT NULL,
    model_id TEXT NOT NULL,
    session_id TEXT NOT NULL,
    requests INTEGER NOT NULL,
    tokens_input INTEGER NOT NULL,
    tokens_output INTEGER NOT NULL,
    tokens_cache_read INTEGER NOT NULL,
    tokens_cache_write INTEGER NOT NULL,
    duration_ms REAL NOT NULL,
    duration_invalid INTEGER NOT NULL,
    PRIMARY KEY (source_path, harness, hour, model_id, session_id)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS idx_harness_usage_hour ON harness_usage(hour);
CREATE INDEX IF NOT EXISTS idx_harness_usage_session ON harness_usage(session_id);
CREATE TABLE IF NOT EXISTS harness_sessions (
    source_path TEXT NOT NULL,
    session_id TEXT NOT NULL,
    harness TEXT NOT NULL,
    payload_json TEXT NOT NULL,
    PRIMARY KEY (source_path, session_id)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS harness_known_sessions (
    source_path TEXT NOT NULL,
    harness TEXT NOT NULL,
    session_id TEXT NOT NULL,
    PRIMARY KEY (source_path, harness, session_id)
) WITHOUT ROWID;
"""
    + _PENDING_TABLE_DDL
)


@dataclass(frozen=True)
class SourceRecord:
    key: str
    harness: str
    sig: tuple[int, int]
    parsed: ParsedSource
    known_sids: set[str]


@dataclass(frozen=True)
class ExistingEntry:
    sig: tuple[int, int]
    harness: str
    extra: dict[str, Any]


_INSERT_USAGE_SQL: dict[str, str] = {
    "harness_usage": (
        "INSERT OR REPLACE INTO harness_usage ("
        "source_path, harness, hour, model_id, session_id, requests, "
        "tokens_input, tokens_output, tokens_cache_read, tokens_cache_write, "
        "duration_ms, duration_invalid"
        ") VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
    ),
    "harness_usage_pending": (
        "INSERT OR REPLACE INTO harness_usage_pending ("
        "source_path, harness, hour, model_id, session_id, requests, "
        "tokens_input, tokens_output, tokens_cache_read, tokens_cache_write, "
        "duration_ms, duration_invalid"
        ") VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
    ),
}

_DELETE_SOURCE_SQL: tuple[str, ...] = (
    "DELETE FROM harness_usage WHERE source_path = ?",
    "DELETE FROM harness_usage_pending WHERE source_path = ?",
    "DELETE FROM harness_sessions WHERE source_path = ?",
    "DELETE FROM harness_known_sessions WHERE source_path = ?",
)


def _wal_signature_update(path: Path, size: int, mtime_ns: int) -> tuple[int, int]:
    wal = Path(f"{path}-wal")
    if not is_regular_file(wal):
        return size, mtime_ns
    try:
        wst = wal.stat()
    except OSError:
        return size, mtime_ns
    return size + wst.st_size, max(mtime_ns, wst.st_mtime_ns)


def source_signature(path: Path, *, is_sqlite: bool = False) -> tuple[int, int] | None:
    try:
        st = path.stat()
    except OSError:
        return None
    if not is_sqlite:
        return st.st_size, st.st_mtime_ns
    return _wal_signature_update(path, st.st_size, st.st_mtime_ns)


def v2_is_current(prev: ExistingEntry | None, sig: tuple[int, int]) -> bool:
    if prev is None or prev.sig != sig:
        return False
    return prev.extra.get("v2_inc") == 1 and prev.extra.get("v2_complete") is True


def _acquire_flock(fd: int, deadline: float | None) -> bool:
    if deadline is None:
        fcntl.flock(fd, fcntl.LOCK_EX)
        return True
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except BlockingIOError:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return False
            time.sleep(min(0.05, remaining))


@contextlib.contextmanager
def cache_write_lock(cache_db: Path, deadline: float | None) -> Iterator[bool]:
    """Serialize multi-process writes to ``cache_db`` via a sidecar flock."""
    lock_path = Path(f"{cache_db}.lock")
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    locked = False
    try:
        locked = _acquire_flock(fd, deadline)
        yield locked
    finally:
        if locked:
            with contextlib.suppress(OSError):
                fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)


def default_cache_db(home: Path, obs_db: Path | None = None) -> Path:
    override = os.environ.get("PROFILE_HARNESS_ROLLUP_DB_FILE", "").strip()
    if override:
        return Path(override).expanduser()
    if obs_db is not None:
        return obs_db.parent / "profile-harness-rollup.db"
    return home / ".aidevops" / ".agent-workspace" / "observability" / "profile-harness-rollup.db"


def _read_schema_version(conn: sqlite3.Connection) -> str:
    try:
        row = conn.execute("SELECT value FROM cache_meta WHERE key = 'schema_version'").fetchone()
        return str(row[0]) if row else ""
    except sqlite3.Error:
        return ""


def _upgrade_v1_to_v2(conn: sqlite3.Connection) -> None:
    conn.executescript(_PENDING_TABLE_DDL)
    has_rows = conn.execute("SELECT EXISTS(SELECT 1 FROM source_files LIMIT 1)").fetchone()[0]
    conn.execute(
        "INSERT OR REPLACE INTO cache_meta (key, value) VALUES ('schema_version', ?)",
        (CACHE_SCHEMA_VERSION,),
    )
    conn.execute(
        "INSERT OR IGNORE INTO cache_meta (key, value) VALUES ('bootstrapped', ?)",
        ("1" if has_rows else "0",),
    )
    conn.commit()


def open_cache(cache_db: Path) -> sqlite3.Connection:
    cache_db.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(str(cache_db), timeout=10.0)
    conn.execute("PRAGMA journal_mode=WAL")
    version = _read_schema_version(conn)
    if version == CACHE_SCHEMA_VERSION:
        return conn
    if version == "1":
        _upgrade_v1_to_v2(conn)
        return conn
    conn.executescript(
        "DROP TABLE IF EXISTS harness_usage; DROP TABLE IF EXISTS harness_usage_pending;"
        "DROP TABLE IF EXISTS harness_sessions; DROP TABLE IF EXISTS harness_known_sessions;"
        "DROP TABLE IF EXISTS source_files; DROP TABLE IF EXISTS cache_meta;"
    )
    conn.executescript(_CACHE_DDL)
    conn.execute(
        "INSERT OR REPLACE INTO cache_meta (key, value) VALUES ('schema_version', ?)",
        (CACHE_SCHEMA_VERSION,),
    )
    conn.execute("INSERT OR REPLACE INTO cache_meta (key, value) VALUES ('bootstrapped', '0')")
    conn.commit()
    return conn


def parse_extra_json(raw: Any) -> dict[str, Any]:
    if not raw:
        return {}
    try:
        parsed = json.loads(str(raw))
    except ValueError:
        return {}
    return parsed if isinstance(parsed, dict) else {}


def load_existing_sources(conn: sqlite3.Connection) -> dict[str, ExistingEntry]:
    rows = conn.execute(
        "SELECT source_path, harness, size_bytes, mtime_ns, extra_json FROM source_files"
    ).fetchall()
    return {
        str(key): ExistingEntry((int(size), int(mtime)), str(harness), parse_extra_json(extra))
        for key, harness, size, mtime, extra in rows
    }


def _usage_tuple(key: str, row: UsageRow) -> tuple[Any, ...]:
    return (
        key, row.harness, row.hour, row.model, row.session_id, row.requests,
        row.input_tokens, row.output_tokens, row.cache_read_tokens,
        row.cache_write_tokens, row.duration_ms, row.duration_invalid,
    )


def _insert_usage_rows(conn: sqlite3.Connection, table: str, key: str, rows: list[UsageRow]) -> None:
    if not rows:
        return
    conn.executemany(_INSERT_USAGE_SQL[table], [_usage_tuple(key, r) for r in rows])


def _accumulate_usage_rows(conn: sqlite3.Connection, key: str, rows: list[UsageRow]) -> None:
    if not rows:
        return
    conn.executemany(
        """INSERT INTO harness_usage (
            source_path, harness, hour, model_id, session_id, requests,
            tokens_input, tokens_output, tokens_cache_read, tokens_cache_write,
            duration_ms, duration_invalid
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT (source_path, harness, hour, model_id, session_id) DO UPDATE SET
            requests = requests + excluded.requests,
            tokens_input = tokens_input + excluded.tokens_input,
            tokens_output = tokens_output + excluded.tokens_output,
            tokens_cache_read = tokens_cache_read + excluded.tokens_cache_read,
            tokens_cache_write = tokens_cache_write + excluded.tokens_cache_write,
            duration_ms = duration_ms + excluded.duration_ms,
            duration_invalid = duration_invalid + excluded.duration_invalid""",
        [_usage_tuple(key, r) for r in rows],
    )


def _clear_source_rows(conn: sqlite3.Connection, key: str) -> None:
    for sql in _DELETE_SOURCE_SQL:
        conn.execute(sql, (key,))


def store_source(conn: sqlite3.Connection, rec: SourceRecord) -> None:
    _clear_source_rows(conn, rec.key)
    _insert_usage_rows(conn, "harness_usage", rec.key, rec.parsed.usage)
    if rec.parsed.sessions:
        conn.executemany(
            "INSERT OR REPLACE INTO harness_sessions (source_path, session_id, harness, payload_json) VALUES (?, ?, ?, ?)",
            [(rec.key, s.session_id, s.harness, json.dumps(s.to_dict(), separators=(",", ":"))) for s in rec.parsed.sessions],
        )
    if rec.known_sids:
        conn.executemany(
            "INSERT OR REPLACE INTO harness_known_sessions (source_path, harness, session_id) VALUES (?, ?, ?)",
            [(rec.key, rec.harness, sid) for sid in rec.known_sids],
        )
    conn.execute(
        "INSERT OR REPLACE INTO source_files (source_path, harness, size_bytes, mtime_ns, extra_json) "
        "VALUES (?, ?, ?, ?, '{}')",
        (rec.key, rec.harness, rec.sig[0], rec.sig[1]),
    )


def prune_stale_sources(
    conn: sqlite3.Connection,
    existing: dict[str, ExistingEntry],
    live_keys: set[str],
    *,
    include_opencode_v2: bool,
) -> bool:
    stale = [
        key
        for key, entry in existing.items()
        if key not in live_keys and (include_opencode_v2 or entry.harness != "opencode-v2")
    ]
    for key in stale:
        _clear_source_rows(conn, key)
        conn.execute("DELETE FROM source_files WHERE source_path = ?", (key,))
    return bool(stale)


def _load_source_extra(conn: sqlite3.Connection, key: str) -> dict[str, Any]:
    row = conn.execute("SELECT extra_json FROM source_files WHERE source_path = ?", (key,)).fetchone()
    return parse_extra_json(row[0]) if row else {}


def _has_pending_rows(conn: sqlite3.Connection, key: str) -> bool:
    row = conn.execute(
        "SELECT EXISTS(SELECT 1 FROM harness_usage_pending WHERE source_path = ? LIMIT 1)", (key,),
    ).fetchone()
    return bool(row and row[0])


def apply_v2_chunk(
    conn: sqlite3.Connection,
    key: str,
    sig: tuple[int, int],
    chunk: V2SyncChunk,
) -> None:
    prev_extra = {} if chunk.reset else _load_source_extra(conn, key)
    prev_bootstrapped = bool(prev_extra.get("v2_bootstrapped"))
    prev_pending_dirty = bool(prev_extra.get("v2_pending_dirty"))
    if chunk.reset:
        _clear_source_rows(conn, key)
    _accumulate_usage_rows(conn, key, chunk.settled_usage)
    if chunk.known_sids:
        conn.executemany(
            "INSERT OR IGNORE INTO harness_known_sessions (source_path, harness, session_id) VALUES (?, 'opencode-v2', ?)",
            [(key, sid) for sid in chunk.known_sids],
        )
    if chunk.reached_head:
        conn.execute("DELETE FROM harness_usage_pending WHERE source_path = ?", (key,))
        _insert_usage_rows(conn, "harness_usage_pending", key, chunk.pending_usage or [])
        pending_dirty = False
    else:
        pending_dirty = prev_pending_dirty or (bool(chunk.settled_usage) and _has_pending_rows(conn, key))
    extra = json.dumps(
        {
            "v2_inc": 1,
            "msg_rowid": chunk.msg_rowid,
            "msg_anchor_rowid": chunk.msg_anchor_rowid,
            "msg_anchor_id": chunk.msg_anchor_id,
            "msg_min_rowid": chunk.msg_min_rowid,
            "sess_rowid": chunk.sess_rowid,
            "sess_anchor_id": chunk.sess_anchor_id,
            "v2_complete": chunk.reached_head,
            "v2_bootstrapped": chunk.reached_head or prev_bootstrapped,
            "v2_pending_dirty": pending_dirty,
        },
        separators=(",", ":"),
    )
    stored_sig = sig if chunk.reached_head else (0, 0)
    conn.execute(
        "INSERT OR REPLACE INTO source_files (source_path, harness, size_bytes, mtime_ns, extra_json) "
        "VALUES (?, 'opencode-v2', ?, ?, ?)",
        (key, stored_sig[0], stored_sig[1], extra),
    )
    conn.commit()


def _v2_entry_usable(extra: dict[str, Any]) -> bool:
    if extra.get("v2_inc") != 1:
        return True
    return bool(extra.get("v2_bootstrapped")) and not bool(extra.get("v2_pending_dirty"))


def is_cache_bootstrapped(
    conn: sqlite3.Connection, *, required_v2_keys: set[str] | None = None,
) -> bool:
    row = conn.execute("SELECT value FROM cache_meta WHERE key = 'bootstrapped'").fetchone()
    if not row or str(row[0]) != "1":
        return False
    if required_v2_keys is None:
        return True
    v2_rows = {
        str(path): parse_extra_json(extra_json)
        for path, extra_json in conn.execute(
            "SELECT source_path, extra_json FROM source_files WHERE harness = 'opencode-v2'"
        ).fetchall()
    }
    return all(key in v2_rows and _v2_entry_usable(v2_rows[key]) for key in required_v2_keys)
