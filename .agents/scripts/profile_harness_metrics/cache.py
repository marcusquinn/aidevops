# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Incremental SQLite cache for multi-harness profile usage and session timing."""

from __future__ import annotations

import json
import os
import sqlite3
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from profile_harness_metrics import (
    amp,
    antigravity,
    claude,
    codex,
    gemini_cli,
    hermes,
    opencode_v2,
    pi,
)
from profile_harness_metrics.common import ParsedSource, is_regular_file

CACHE_SCHEMA_VERSION = "1"

_CACHE_DDL = """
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


def default_cache_db(home: Path, obs_db: Path | None = None) -> Path:
    override = os.environ.get("PROFILE_HARNESS_ROLLUP_DB_FILE", "").strip()
    if override:
        return Path(override).expanduser()
    if obs_db is not None:
        return obs_db.parent / "profile-harness-rollup.db"
    return home / ".aidevops" / ".agent-workspace" / "observability" / "profile-harness-rollup.db"


def _source_signature(path: Path) -> tuple[int, int] | None:
    try:
        st = path.stat()
    except OSError:
        return None
    size, mtime_ns = st.st_size, st.st_mtime_ns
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
    if version != CACHE_SCHEMA_VERSION:
        conn.executescript(
            "DROP TABLE IF EXISTS harness_usage; DROP TABLE IF EXISTS harness_sessions;"
            "DROP TABLE IF EXISTS harness_known_sessions; DROP TABLE IF EXISTS source_files;"
            "DROP TABLE IF EXISTS cache_meta;"
        )
        conn.executescript(_CACHE_DDL)
        conn.execute(
            "INSERT OR REPLACE INTO cache_meta (key, value) VALUES ('schema_version', ?)",
            (CACHE_SCHEMA_VERSION,),
        )
        conn.commit()
    return conn


def _discover_all_sources(home: Path) -> list[tuple[str, Path, dict[str, Any]]]:
    sources: list[tuple[str, Path, dict[str, Any]]] = []
    sources.extend(antigravity.discover_sources(home))
    sources.extend(claude.discover_claude_sources(home))
    sources.extend(codex.discover_codex_sources(home))
    sources.extend(amp.discover_amp_sources(home))
    sources.extend(pi.discover_pi_sources(home))
    sources.extend(hermes.discover_hermes_sources(home))
    sources.extend(gemini_cli.discover_gemini_cli_sources(home))
    for db_path in opencode_v2.discover_opencode_v2_dbs(home):
        sources.append(("opencode-v2", db_path, {}))
    return sources


def _parse_one_source(harness: str, path: Path, meta: dict[str, Any]) -> tuple[ParsedSource, set[str]]:
    if harness in ("antigravity", "agy", "antigravity-ide"):
        return antigravity.parse_source(harness, path, meta), set()
    if harness == "opencode-v2":
        rows, known_sids = opencode_v2.parse_opencode_v2_db(path)
        return ParsedSource(usage=rows), known_sids
    parser = _SIMPLE_PARSERS.get(harness)
    return (parser(path), set()) if parser is not None else (ParsedSource(), set())


def _store_source(conn: sqlite3.Connection, rec: _SourceRecord) -> None:
    conn.execute("DELETE FROM harness_usage WHERE source_path = ?", (rec.key,))
    conn.execute("DELETE FROM harness_sessions WHERE source_path = ?", (rec.key,))
    conn.execute("DELETE FROM harness_known_sessions WHERE source_path = ?", (rec.key,))
    if rec.parsed.usage:
        conn.executemany(
            """INSERT OR REPLACE INTO harness_usage (
                source_path, harness, hour, model_id, session_id, requests,
                tokens_input, tokens_output, tokens_cache_read, tokens_cache_write,
                duration_ms, duration_invalid
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            [
                (
                    rec.key, r.harness, r.hour, r.model, r.session_id, r.requests,
                    r.input_tokens, r.output_tokens, r.cache_read_tokens,
                    r.cache_write_tokens, r.duration_ms, r.duration_invalid,
                )
                for r in rec.parsed.usage
            ],
        )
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
        "INSERT OR REPLACE INTO source_files (source_path, harness, size_bytes, mtime_ns) VALUES (?, ?, ?, ?)",
        (rec.key, rec.harness, rec.sig[0], rec.sig[1]),
    )


def _prune_stale_sources(conn: sqlite3.Connection, stale: set[str]) -> bool:
    for key in stale:
        conn.execute("DELETE FROM harness_usage WHERE source_path = ?", (key,))
        conn.execute("DELETE FROM harness_sessions WHERE source_path = ?", (key,))
        conn.execute("DELETE FROM harness_known_sessions WHERE source_path = ?", (key,))
        conn.execute("DELETE FROM source_files WHERE source_path = ?", (key,))
    return bool(stale)


def _sync_sources(
    conn: sqlite3.Connection,
    sources: list[tuple[str, Path, dict[str, Any]]],
    existing: dict[str, tuple[int, int]],
) -> tuple[set[str], bool]:
    live_keys: set[str] = set()
    dirty = False
    for harness, path, meta in sources:
        sig = _source_signature(path)
        if sig is None:
            continue
        key = str(path)
        live_keys.add(key)
        if existing.get(key) != sig:
            parsed, known_sids = _parse_one_source(harness, path, meta)
            _store_source(conn, _SourceRecord(key=key, harness=harness, sig=sig, parsed=parsed, known_sids=known_sids))
            dirty = True
    return live_keys, dirty


def refresh_cache(home: Path, cache_db: Path) -> sqlite3.Connection | None:
    """Incrementally refresh ``cache_db`` for all local harnesses and return an open connection."""
    sources = _discover_all_sources(home)
    if not sources and not cache_db.is_file():
        return None
    try:
        conn = _open_cache(cache_db)
    except (OSError, sqlite3.Error):
        return None
    existing = {
        row[0]: (int(row[1]), int(row[2]))
        for row in conn.execute("SELECT source_path, size_bytes, mtime_ns FROM source_files").fetchall()
    }
    live_keys, dirty = _sync_sources(conn, sources, existing)
    if _prune_stale_sources(conn, set(existing) - live_keys) or dirty:
        conn.commit()
    return conn
