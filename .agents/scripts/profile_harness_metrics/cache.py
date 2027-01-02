# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Incremental SQLite cache for multi-harness profile usage and session timing."""

from __future__ import annotations

import json
import os
import sqlite3
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from profile_harness_metrics import (
    amp,
    antigravity,
    antigravity_discover,
    claude,
    codex,
    gemini_cli,
    hermes,
    opencode_v2,
    pi,
)
from profile_harness_metrics.common import ParsedSource, UsageRow, is_regular_file

CACHE_SCHEMA_VERSION = "2"
CACHE_STATUS_COMPLETE = "complete"
CACHE_STATUS_LAGGING = "lagging"
CACHE_STATUS_INCOMPLETE = "incomplete"
CACHE_STATUS_ERROR = "error"

_SQLITE_HARNESSES = frozenset({"opencode-v2", "hermes"})
_ANTIGRAVITY_HARNESSES = frozenset({"antigravity", "agy", "antigravity-ide"})
_COMMIT_BATCH_FILES = 25
_COMMIT_INTERVAL_S = 5.0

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

_SIMPLE_PARSERS = {
    "claude-code": claude.parse_claude_source,
    "codex": codex.parse_codex_source,
    "amp": amp.parse_amp_source,
    "pi": pi.parse_pi_source,
    "hermes": hermes.parse_hermes_source,
    "gemini-cli": gemini_cli.parse_gemini_cli_source,
}


@dataclass(frozen=True)
class _SourceRecord:
    key: str
    harness: str
    sig: tuple[int, int]
    parsed: ParsedSource
    known_sids: set[str]


@dataclass(frozen=True)
class _ExistingEntry:
    sig: tuple[int, int]
    harness: str
    extra: dict[str, Any]


def default_cache_db(home: Path, obs_db: Path | None = None) -> Path:
    override = os.environ.get("PROFILE_HARNESS_ROLLUP_DB_FILE", "").strip()
    if override:
        return Path(override).expanduser()
    if obs_db is not None:
        return obs_db.parent / "profile-harness-rollup.db"
    return home / ".aidevops" / ".agent-workspace" / "observability" / "profile-harness-rollup.db"


def _source_signature(path: Path, *, is_sqlite: bool = False) -> tuple[int, int] | None:
    try:
        st = path.stat()
    except OSError:
        return None
    size, mtime_ns = st.st_size, st.st_mtime_ns
    if is_sqlite:
        # Include WAL file stat for SQLite sources so live WAL writes invalidate cache.
        wal = Path(f"{path}-wal")
        if is_regular_file(wal):
            try:
                wst = wal.stat()
                size += wst.st_size
                mtime_ns = max(mtime_ns, wst.st_mtime_ns)
            except OSError:
                pass
    return size, mtime_ns


def _open_cache(cache_db: Path) -> sqlite3.Connection:
    cache_db.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(str(cache_db), timeout=10.0)
    conn.execute("PRAGMA journal_mode=WAL")
    try:
        row = conn.execute("SELECT value FROM cache_meta WHERE key = 'schema_version'").fetchone()
        version = str(row[0]) if row else ""
    except sqlite3.Error:
        version = ""
    if version == CACHE_SCHEMA_VERSION:
        return conn
    if version == "1":
        # Upgrade v1 -> v2 in place so already-cached transcripts stay intact.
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


def _parse_extra_json(raw: Any) -> dict[str, Any]:
    if not raw:
        return {}
    try:
        parsed = json.loads(str(raw))
    except ValueError:
        return {}
    return parsed if isinstance(parsed, dict) else {}


def _load_existing_sources(conn: sqlite3.Connection) -> dict[str, _ExistingEntry]:
    existing: dict[str, _ExistingEntry] = {}
    for key, harness, size_bytes, mtime_ns, extra_json in conn.execute(
        "SELECT source_path, harness, size_bytes, mtime_ns, extra_json FROM source_files"
    ).fetchall():
        existing[str(key)] = _ExistingEntry(
            sig=(int(size_bytes), int(mtime_ns)),
            harness=str(harness),
            extra=_parse_extra_json(extra_json),
        )
    return existing


def _discover_sources(
    home: Path, *, include_opencode_v2: bool = True,
) -> tuple[list[tuple[str, Path, dict[str, Any]]], list[Path]]:
    file_sources: list[tuple[str, Path, dict[str, Any]]] = []
    file_sources.extend(antigravity.discover_sources(home))
    file_sources.extend(claude.discover_claude_sources(home))
    file_sources.extend(codex.discover_codex_sources(home))
    file_sources.extend(amp.discover_amp_sources(home))
    file_sources.extend(pi.discover_pi_sources(home))
    file_sources.extend(hermes.discover_hermes_sources(home))
    file_sources.extend(gemini_cli.discover_gemini_cli_sources(home))
    v2_dbs = opencode_v2.discover_opencode_v2_dbs(home) if include_opencode_v2 else []
    return file_sources, v2_dbs


def _parse_one_file_source(harness: str, path: Path, meta: dict[str, Any]) -> tuple[ParsedSource, set[str]]:
    if harness in _ANTIGRAVITY_HARNESSES:
        return antigravity.parse_source(harness, path, meta), set()
    parser = _SIMPLE_PARSERS.get(harness)
    return (parser(path), set()) if parser is not None else (ParsedSource(), set())


def _usage_tuple(key: str, row: UsageRow) -> tuple[Any, ...]:
    return (
        key, row.harness, row.hour, row.model, row.session_id, row.requests,
        row.input_tokens, row.output_tokens, row.cache_read_tokens,
        row.cache_write_tokens, row.duration_ms, row.duration_invalid,
    )


def _insert_usage_rows(conn: sqlite3.Connection, table: str, key: str, rows: list[UsageRow]) -> None:
    if not rows:
        return
    conn.executemany(
        f"""INSERT OR REPLACE INTO {table} (
            source_path, harness, hour, model_id, session_id, requests,
            tokens_input, tokens_output, tokens_cache_read, tokens_cache_write,
            duration_ms, duration_invalid
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",  # nosec B608
        [_usage_tuple(key, r) for r in rows],
    )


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


def _store_source(conn: sqlite3.Connection, rec: _SourceRecord) -> None:
    conn.execute("DELETE FROM harness_usage WHERE source_path = ?", (rec.key,))
    conn.execute("DELETE FROM harness_usage_pending WHERE source_path = ?", (rec.key,))
    conn.execute("DELETE FROM harness_sessions WHERE source_path = ?", (rec.key,))
    conn.execute("DELETE FROM harness_known_sessions WHERE source_path = ?", (rec.key,))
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


def _prune_stale_sources(
    conn: sqlite3.Connection,
    existing: dict[str, _ExistingEntry],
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
        conn.execute("DELETE FROM harness_usage WHERE source_path = ?", (key,))
        conn.execute("DELETE FROM harness_usage_pending WHERE source_path = ?", (key,))
        conn.execute("DELETE FROM harness_sessions WHERE source_path = ?", (key,))
        conn.execute("DELETE FROM harness_known_sessions WHERE source_path = ?", (key,))
        conn.execute("DELETE FROM source_files WHERE source_path = ?", (key,))
    return bool(stale)


def _enrich_changed_antigravity_meta(
    changed: list[tuple[str, Path, dict[str, Any], tuple[int, int]]],
) -> None:
    by_root: dict[str, list[tuple[str, dict[str, Any]]]] = {}
    for harness, _, meta, _ in changed:
        if harness not in _ANTIGRAVITY_HARNESSES:
            continue
        root_str = str(meta.get("root") or "")
        conv_id = str(meta.get("conv_id") or "")
        if root_str and conv_id:
            by_root.setdefault(root_str, []).append((conv_id, meta))
    for root_str, entries in by_root.items():
        summaries = antigravity_discover.load_summaries_for_ids(
            Path(root_str), [cid for cid, _ in entries],
        )
        for cid, meta in entries:
            summary = summaries.get(cid)
            if summary:
                meta.update(summary)


def _sync_file_sources(
    conn: sqlite3.Connection,
    sources: list[tuple[str, Path, dict[str, Any]]],
    existing: dict[str, _ExistingEntry],
    deadline: float | None,
) -> tuple[set[str], bool]:
    live_keys: set[str] = set()
    changed: list[tuple[str, Path, dict[str, Any], tuple[int, int]]] = []
    for harness, path, meta in sources:
        sig = meta.get("_sig")
        if sig is None:
            sig = _source_signature(path, is_sqlite=(harness in _SQLITE_HARNESSES))
        if sig is None:
            continue
        key = str(path)
        live_keys.add(key)
        prev = existing.get(key)
        if prev is None or prev.sig != sig:
            changed.append((harness, path, meta, sig))
    if not changed:
        return live_keys, True
    _enrich_changed_antigravity_meta(changed)
    pending_commits = 0
    last_commit = time.monotonic()
    for harness, path, meta, sig in changed:
        if deadline is not None and time.monotonic() >= deadline:
            if pending_commits > 0:
                conn.commit()
            return live_keys, False
        parsed, known_sids = _parse_one_file_source(harness, path, meta)
        _store_source(conn, _SourceRecord(str(path), harness, sig, parsed, known_sids))
        pending_commits += 1
        now_t = time.monotonic()
        if pending_commits >= _COMMIT_BATCH_FILES or (now_t - last_commit) >= _COMMIT_INTERVAL_S:
            conn.commit()
            pending_commits = 0
            last_commit = now_t
    if pending_commits > 0:
        conn.commit()
    return live_keys, True


def _apply_v2_chunk(
    conn: sqlite3.Connection,
    key: str,
    sig: tuple[int, int],
    chunk: opencode_v2.V2SyncChunk,
    was_bootstrapped: bool,
) -> None:
    if chunk.reset:
        conn.execute("DELETE FROM harness_usage WHERE source_path = ?", (key,))
        conn.execute("DELETE FROM harness_usage_pending WHERE source_path = ?", (key,))
        conn.execute("DELETE FROM harness_known_sessions WHERE source_path = ?", (key,))
    _accumulate_usage_rows(conn, key, chunk.settled_usage)
    if chunk.known_sids:
        conn.executemany(
            "INSERT OR IGNORE INTO harness_known_sessions (source_path, harness, session_id) VALUES (?, 'opencode-v2', ?)",
            [(key, sid) for sid in chunk.known_sids],
        )
    if chunk.reached_head:
        conn.execute("DELETE FROM harness_usage_pending WHERE source_path = ?", (key,))
        _insert_usage_rows(conn, "harness_usage_pending", key, chunk.pending_usage or [])
    v2_bootstrapped = chunk.reached_head or (was_bootstrapped and not chunk.reset)
    extra = json.dumps(
        {
            "v2_inc": 1,
            "msg_rowid": chunk.msg_rowid,
            "sess_rowid": chunk.sess_rowid,
            "v2_complete": chunk.reached_head,
            "v2_bootstrapped": v2_bootstrapped,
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


def _sync_opencode_v2_sources(
    conn: sqlite3.Connection,
    v2_dbs: list[Path],
    existing: dict[str, _ExistingEntry],
    deadline: float | None,
) -> tuple[set[str], bool]:
    live_keys: set[str] = set()
    all_done = True
    for db_path in v2_dbs:
        sig = _source_signature(db_path, is_sqlite=True)
        if sig is None:
            continue
        key = str(db_path)
        live_keys.add(key)
        prev = existing.get(key)
        state = prev.extra if prev is not None else {}
        if prev is not None and prev.sig == sig and state.get("v2_inc") == 1 and state.get("v2_complete") is True:
            continue
        if deadline is not None and time.monotonic() >= deadline:
            all_done = False
            continue
        was_bootstrapped = bool(state.get("v2_bootstrapped"))
        done = opencode_v2.sync_opencode_v2_db(
            db_path,
            state,
            lambda chunk, k=key, s=sig, b=was_bootstrapped: _apply_v2_chunk(conn, k, s, chunk, b),
            deadline=deadline,
        )
        if not done:
            all_done = False
    return live_keys, all_done


def _is_cache_bootstrapped(conn: sqlite3.Connection, *, check_v2: bool) -> bool:
    row = conn.execute("SELECT value FROM cache_meta WHERE key = 'bootstrapped'").fetchone()
    if not row or str(row[0]) != "1":
        return False
    if not check_v2:
        return True
    for (extra_json,) in conn.execute(
        "SELECT extra_json FROM source_files WHERE harness = 'opencode-v2'"
    ).fetchall():
        extra = _parse_extra_json(extra_json)
        if extra.get("v2_inc") == 1 and not extra.get("v2_bootstrapped"):
            return False
    return True


def refresh_cache_with_status(
    home: Path,
    cache_db: Path,
    *,
    include_opencode_v2: bool = True,
    budget_s: float | None = None,
) -> tuple[sqlite3.Connection | None, str]:
    """Incrementally refresh ``cache_db`` within ``budget_s`` and return ``(conn, status)``."""
    deadline = (time.monotonic() + budget_s) if (budget_s is not None and budget_s > 0) else None
    file_sources, v2_dbs = _discover_sources(home, include_opencode_v2=include_opencode_v2)
    if not file_sources and not v2_dbs and not cache_db.is_file():
        return None, CACHE_STATUS_COMPLETE
    try:
        conn = _open_cache(cache_db)
    except (OSError, sqlite3.Error):
        return None, CACHE_STATUS_ERROR
    existing = _load_existing_sources(conn)
    live_keys, files_done = _sync_file_sources(conn, file_sources, existing, deadline)
    v2_keys, v2_done = (
        _sync_opencode_v2_sources(conn, v2_dbs, existing, deadline)
        if include_opencode_v2
        else (set(), True)
    )
    live_keys.update(v2_keys)
    completed_all = files_done and v2_done
    if completed_all:
        dirty = _prune_stale_sources(conn, existing, live_keys, include_opencode_v2=include_opencode_v2)
        if include_opencode_v2 or not v2_dbs:
            conn.execute("INSERT OR REPLACE INTO cache_meta (key, value) VALUES ('bootstrapped', '1')")
            dirty = True
        if dirty:
            conn.commit()
        return conn, CACHE_STATUS_COMPLETE
    if _is_cache_bootstrapped(conn, check_v2=include_opencode_v2):
        return conn, CACHE_STATUS_LAGGING
    return conn, CACHE_STATUS_INCOMPLETE


def refresh_cache(
    home: Path,
    cache_db: Path,
    *,
    include_opencode_v2: bool = True,
    budget_s: float | None = None,
) -> sqlite3.Connection | None:
    """Incrementally refresh ``cache_db`` for local harnesses and return an open connection."""
    conn, _ = refresh_cache_with_status(
        home, cache_db, include_opencode_v2=include_opencode_v2, budget_s=budget_s,
    )
    return conn
