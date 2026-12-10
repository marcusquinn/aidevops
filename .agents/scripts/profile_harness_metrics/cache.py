# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Incremental SQLite cache and combined aggregator for multi-harness profile stats."""

from __future__ import annotations

import datetime as dt
import json
import os
import sqlite3
from pathlib import Path
from typing import Any

from profile_harness_metrics import antigravity, claude_codex, opencode_v2, other_harnesses
from profile_harness_metrics.common import (
    HARNESS_LABELS,
    UTC,
    ParsedSource,
    UsageRow,
    is_regular_file,
    is_synthetic_model,
    normalize_model,
    readonly_sqlite,
)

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
    size = st.st_size
    mtime_ns = st.st_mtime_ns
    # Include WAL file stat for SQLite sources so live WAL writes invalidate cache.
    wal = Path(str(path) + "-wal")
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
    version = ""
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
    sources.extend(claude_codex.discover_claude_sources(home))
    sources.extend(claude_codex.discover_codex_sources(home))
    sources.extend(other_harnesses.discover_amp_sources(home))
    sources.extend(other_harnesses.discover_pi_sources(home))
    sources.extend(other_harnesses.discover_hermes_sources(home))
    sources.extend(other_harnesses.discover_gemini_cli_sources(home))
    for db_path in opencode_v2.discover_opencode_v2_dbs(home):
        sources.append(("opencode-v2", db_path, {}))
    return sources


_SIMPLE_PARSERS = {
    "claude-code": claude_codex.parse_claude_source,
    "codex": claude_codex.parse_codex_source,
    "amp": other_harnesses.parse_amp_source,
    "pi": other_harnesses.parse_pi_source,
    "hermes": other_harnesses.parse_hermes_source,
    "gemini-cli": other_harnesses.parse_gemini_cli_source,
}


def _parse_one_source(
    harness: str, path: Path, meta: dict[str, Any],
) -> tuple[ParsedSource, set[str]]:
    if harness in ("antigravity", "agy", "antigravity-ide"):
        return antigravity.parse_source(harness, path, meta), set()
    if harness == "opencode-v2":
        rows, known_sids = opencode_v2.parse_opencode_v2_db(path)
        return ParsedSource(usage=rows), known_sids
    parser = _SIMPLE_PARSERS.get(harness)
    return (parser(path), set()) if parser is not None else (ParsedSource(), set())


def _store_source(
    conn: sqlite3.Connection,
    key: str,
    harness: str,
    sig: tuple[int, int],
    parsed: ParsedSource,
    known_sids: set[str],
) -> None:
    conn.execute("DELETE FROM harness_usage WHERE source_path = ?", (key,))
    conn.execute("DELETE FROM harness_sessions WHERE source_path = ?", (key,))
    conn.execute("DELETE FROM harness_known_sessions WHERE source_path = ?", (key,))
    if parsed.usage:
        conn.executemany(
            """INSERT OR REPLACE INTO harness_usage (
                source_path, harness, hour, model_id, session_id, requests,
                tokens_input, tokens_output, tokens_cache_read, tokens_cache_write,
                duration_ms, duration_invalid
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            [
                (
                    key, row.harness, row.hour, row.model, row.session_id, row.requests,
                    row.input_tokens, row.output_tokens, row.cache_read_tokens,
                    row.cache_write_tokens, row.duration_ms, row.duration_invalid,
                )
                for row in parsed.usage
            ],
        )
    if parsed.sessions:
        conn.executemany(
            "INSERT OR REPLACE INTO harness_sessions (source_path, session_id, harness, payload_json) VALUES (?, ?, ?, ?)",
            [(key, sess.session_id, sess.harness, json.dumps(sess.to_dict(), separators=(",", ":"))) for sess in parsed.sessions],
        )
    if known_sids:
        conn.executemany(
            "INSERT OR REPLACE INTO harness_known_sessions (source_path, harness, session_id) VALUES (?, ?, ?)",
            [(key, harness, sid) for sid in known_sids],
        )
    conn.execute(
        "INSERT OR REPLACE INTO source_files (source_path, harness, size_bytes, mtime_ns) VALUES (?, ?, ?, ?)",
        (key, harness, sig[0], sig[1]),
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
            _store_source(conn, key, harness, sig, parsed, known_sids)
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


def _empty_bucket() -> dict[str, Any]:
    return {
        "requests": 0,
        "input_tokens": 0,
        "output_tokens": 0,
        "cache_read_tokens": 0,
        "cache_write_tokens": 0,
        "duration_ms": 0.0,
        "duration_invalid": 0,
        "sessions": set(),
    }


def _add_to_bucket(bucket: dict[str, Any], row: UsageRow) -> None:
    bucket["requests"] += row.requests
    bucket["input_tokens"] += row.input_tokens
    bucket["output_tokens"] += row.output_tokens
    bucket["cache_read_tokens"] += row.cache_read_tokens
    bucket["cache_write_tokens"] += row.cache_write_tokens
    bucket["duration_ms"] += row.duration_ms
    bucket["duration_invalid"] += row.duration_invalid
    if row.session_id:
        bucket["sessions"].add(row.session_id)


def _finalize_model_rows(buckets: dict[str, dict[str, Any]]) -> list[dict[str, Any]]:
    all_sessions: set[str] = set()
    for b in buckets.values():
        all_sessions.update(b["sessions"])
    total_sessions = len(all_sessions)
    result: list[dict[str, Any]] = []
    for model, b in buckets.items():
        if b["requests"] <= 0:
            continue
        session_hours = round(b["duration_ms"] / 3600000.0, 3) if b["duration_invalid"] == 0 else None
        result.append({
            "model": model,
            "requests": b["requests"],
            "input_tokens": b["input_tokens"],
            "output_tokens": b["output_tokens"],
            "cache_read_tokens": b["cache_read_tokens"],
            "cache_write_tokens": b["cache_write_tokens"],
            "session_count": len(b["sessions"]),
            "total_session_count": total_sessions,
            "session_hours": session_hours,
            "cost_total": 0.0,
        })
    result.sort(key=lambda item: (-item["requests"], item["model"]))
    return result


def _finalize_harness_rows(
    recent_by_h: dict[str, dict[str, Any]], all_by_h: dict[str, dict[str, Any]],
) -> list[dict[str, Any]]:
    rows: list[dict[str, Any]] = []
    for harness, all_b in all_by_h.items():
        if all_b["requests"] <= 0:
            continue
        rec_b = recent_by_h.get(harness) or _empty_bucket()
        rec_tokens = rec_b["input_tokens"] + rec_b["output_tokens"] + rec_b["cache_read_tokens"] + rec_b["cache_write_tokens"]
        all_tokens = all_b["input_tokens"] + all_b["output_tokens"] + all_b["cache_read_tokens"] + all_b["cache_write_tokens"]
        rows.append({
            "harness": harness,
            "label": HARNESS_LABELS.get(harness, harness),
            "requests_30d": rec_b["requests"],
            "tokens_30d": rec_tokens,
            "sessions_30d": len(rec_b["sessions"]),
            "requests_all": all_b["requests"],
            "tokens_all": all_tokens,
            "sessions_all": len(all_b["sessions"]),
        })
    rows.sort(key=lambda item: (-item["requests_all"], item["harness"]))
    return rows


def _usage_row_from_db_tuple(
    harness: str, hour: Any, model: str, sid: str, metrics: tuple[Any, ...],
) -> UsageRow:
    return UsageRow(
        harness=harness,
        hour=str(hour or ""),
        model=model,
        session_id=sid,
        requests=int(metrics[0] or 0),
        input_tokens=int(metrics[1] or 0),
        output_tokens=int(metrics[2] or 0),
        cache_read_tokens=int(metrics[3] or 0),
        cache_write_tokens=int(metrics[4] or 0),
        duration_ms=float(metrics[5] or 0.0),
        duration_invalid=int(metrics[6] or 0),
    )


def _read_obs_rollup_rows(
    obs_rollup_db: Path | None, v2_sids: set[str],
) -> tuple[list[UsageRow], set[str]]:
    conn = readonly_sqlite(obs_rollup_db, timeout=3.0) if obs_rollup_db is not None else None
    if conn is None:
        return [], set()
    rows: list[UsageRow] = []
    obs_sids: set[str] = set()
    query = (
        "SELECT hour, model_id, session_id, requests, tokens_input, tokens_output, "
        "tokens_cache_read, tokens_cache_write, duration_ms, duration_invalid "
        "FROM usage_rollup WHERE requests > 0"
    )
    try:
        for rec in conn.execute(query):
            model = normalize_model(str(rec[1] or ""), "opencode")
            if is_synthetic_model(model):
                continue
            sid = str(rec[2] or "")
            if sid:
                obs_sids.add(sid)
            harness = "opencode-v2" if sid in v2_sids else "opencode"
            rows.append(_usage_row_from_db_tuple(harness, rec[0], model, sid, rec[3:10]))
    except sqlite3.Error:
        return [], set()
    finally:
        conn.close()
    return rows, obs_sids


def _known_v2_session_ids(conn: sqlite3.Connection | None) -> set[str]:
    if conn is None:
        return set()
    return {
        str(row[0])
        for row in conn.execute(
            "SELECT DISTINCT session_id FROM harness_known_sessions WHERE harness = 'opencode-v2'"
        ).fetchall()
    }


def _read_cache_usage_rows(
    conn: sqlite3.Connection | None, obs_sids: set[str], exclude_opencode_v2: bool = False,
) -> list[UsageRow]:
    if conn is None:
        return []
    rows: list[UsageRow] = []
    query = (
        "SELECT harness, hour, model_id, session_id, requests, tokens_input, tokens_output, "
        "tokens_cache_read, tokens_cache_write, duration_ms, duration_invalid FROM harness_usage"
    )
    for rec in conn.execute(query):
        harness, sid = str(rec[0] or ""), str(rec[3] or "")
        # Deduplicate OpenCode V2 sessions already logged in llm-requests.db or opencode.db fallback.
        if harness == "opencode-v2" and (exclude_opencode_v2 or sid in obs_sids):
            continue
        model = normalize_model(str(rec[2] or ""), harness)
        if not is_synthetic_model(model):
            rows.append(_usage_row_from_db_tuple(harness, rec[1], model, sid, rec[4:11]))
    return rows


def collect_combined_usage(
    home: Path,
    obs_rollup_db: Path | None = None,
    cache_db: Path | None = None,
    now_utc: dt.datetime | None = None,
    exclude_opencode_v2: bool = False,
) -> dict[str, Any]:
    """Return merged ``{recent, all, harnesses}`` across observability rollup and all local harnesses."""
    resolved_cache = cache_db or default_cache_db(home, obs_rollup_db)
    conn = refresh_cache(home, resolved_cache)
    try:
        v2_sids = _known_v2_session_ids(conn)
        obs_rows, obs_sids = _read_obs_rollup_rows(obs_rollup_db, v2_sids)
        harness_rows = _read_cache_usage_rows(conn, obs_sids, exclude_opencode_v2=exclude_opencode_v2)
    finally:
        if conn is not None:
            conn.close()

    cutoff_hour = ((now_utc or dt.datetime.now(UTC)) - dt.timedelta(days=30)).strftime("%Y-%m-%dT%H")
    models_30d: dict[str, dict[str, Any]] = {}
    models_all: dict[str, dict[str, Any]] = {}
    harnesses_30d: dict[str, dict[str, Any]] = {}
    harnesses_all: dict[str, dict[str, Any]] = {}

    for row in obs_rows + harness_rows:
        _add_to_bucket(models_all.setdefault(row.model, _empty_bucket()), row)
        _add_to_bucket(harnesses_all.setdefault(row.harness, _empty_bucket()), row)
        if row.hour and row.hour >= cutoff_hour:
            _add_to_bucket(models_30d.setdefault(row.model, _empty_bucket()), row)
            _add_to_bucket(harnesses_30d.setdefault(row.harness, _empty_bucket()), row)

    return {
        "recent": _finalize_model_rows(models_30d),
        "all": _finalize_model_rows(models_all),
        "harnesses": _finalize_harness_rows(harnesses_30d, harnesses_all),
    }


def _decode_session_payload(payload_json: str) -> dict[str, Any] | None:
    try:
        item = json.loads(payload_json)
    except ValueError:
        return None
    return item if isinstance(item, dict) and item.get("session_id") else None


def collect_external_sessions(home: Path, cache_db: Path | None = None) -> list[dict[str, Any]]:
    """Return cached session-timing dicts for all non-OpenCode local harnesses."""
    conn = refresh_cache(home, cache_db or default_cache_db(home))
    if conn is None:
        return []
    sessions: dict[str, dict[str, Any]] = {}
    try:
        for (payload_json,) in conn.execute("SELECT payload_json FROM harness_sessions"):
            item = _decode_session_payload(payload_json)
            if item is None:
                continue
            sid = str(item["session_id"])
            prev = sessions.get(sid)
            if prev is None or int(item.get("last") or 0) > int(prev.get("last") or 0):
                sessions[sid] = item
    except sqlite3.Error:
        return []
    finally:
        conn.close()
    return list(sessions.values())
