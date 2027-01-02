# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Incremental SQLite cache orchestration for multi-harness profile metrics."""

from __future__ import annotations

import sqlite3
import time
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
from profile_harness_metrics.cache_store import (
    CACHE_SCHEMA_VERSION,
    CACHE_STATUS_COMPLETE,
    CACHE_STATUS_ERROR,
    CACHE_STATUS_INCOMPLETE,
    CACHE_STATUS_LAGGING,
    ExistingEntry,
    SourceRecord,
    apply_v2_chunk,
    cache_write_lock,
    default_cache_db,
    is_cache_bootstrapped,
    load_existing_sources,
    open_cache,
    prune_stale_sources,
    source_signature,
    store_source,
    v2_is_current,
)
from profile_harness_metrics.common import ParsedSource

_SQLITE_HARNESSES = frozenset({"opencode-v2", "hermes"})
_ANTIGRAVITY_HARNESSES = frozenset({"antigravity", "agy", "antigravity-ide"})
_COMMIT_BATCH_FILES = 25
_COMMIT_INTERVAL_S = 5.0
_open_cache = open_cache
_source_signature = source_signature

_SIMPLE_PARSERS = {
    "claude-code": claude.parse_claude_source,
    "codex": codex.parse_codex_source,
    "amp": amp.parse_amp_source,
    "pi": pi.parse_pi_source,
    "hermes": hermes.parse_hermes_source,
    "gemini-cli": gemini_cli.parse_gemini_cli_source,
}

__all__ = [
    "CACHE_SCHEMA_VERSION",
    "CACHE_STATUS_COMPLETE",
    "CACHE_STATUS_ERROR",
    "CACHE_STATUS_INCOMPLETE",
    "CACHE_STATUS_LAGGING",
    "default_cache_db",
    "refresh_cache",
    "refresh_cache_with_status",
]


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


def _collect_changed_file_sources(
    sources: list[tuple[str, Path, dict[str, Any]]],
    existing: dict[str, ExistingEntry],
) -> tuple[set[str], list[tuple[str, Path, dict[str, Any], tuple[int, int]]]]:
    live_keys: set[str] = set()
    changed: list[tuple[str, Path, dict[str, Any], tuple[int, int]]] = []
    for harness, path, meta in sources:
        sig = meta.get("_sig") or source_signature(path, is_sqlite=(harness in _SQLITE_HARNESSES))
        if sig is None:
            continue
        key = str(path)
        live_keys.add(key)
        prev = existing.get(key)
        if prev is None or prev.sig != sig:
            changed.append((harness, path, meta, sig))
    return live_keys, changed


def _persist_changed_file_sources(
    conn: sqlite3.Connection,
    changed: list[tuple[str, Path, dict[str, Any], tuple[int, int]]],
    deadline: float | None,
) -> bool:
    pending = 0
    last_commit = time.monotonic()
    for harness, path, meta, sig in changed:
        if deadline is not None and time.monotonic() >= deadline:
            if pending:
                conn.commit()
            return False
        parsed, known_sids = _parse_one_file_source(harness, path, meta)
        store_source(conn, SourceRecord(str(path), harness, sig, parsed, known_sids))
        pending += 1
        now_t = time.monotonic()
        if pending >= _COMMIT_BATCH_FILES or (now_t - last_commit) >= _COMMIT_INTERVAL_S:
            conn.commit()
            pending = 0
            last_commit = now_t
    if pending:
        conn.commit()
    return True


def _sync_file_sources(
    conn: sqlite3.Connection,
    sources: list[tuple[str, Path, dict[str, Any]]],
    existing: dict[str, ExistingEntry],
    deadline: float | None,
) -> tuple[set[str], bool]:
    live_keys, changed = _collect_changed_file_sources(sources, existing)
    if not changed:
        return live_keys, True
    antigravity.enrich_changed_meta(changed)
    return live_keys, _persist_changed_file_sources(conn, changed, deadline)


def _sync_opencode_v2_sources(
    conn: sqlite3.Connection,
    v2_dbs: list[Path],
    existing: dict[str, ExistingEntry],
    deadline: float | None,
) -> tuple[set[str], bool]:
    live_keys: set[str] = set()
    all_done = True
    options = opencode_v2.V2SyncOptions(deadline=deadline)
    for db_path in v2_dbs:
        sig = source_signature(db_path, is_sqlite=True)
        if sig is None:
            continue
        key = str(db_path)
        live_keys.add(key)
        prev = existing.get(key)
        if v2_is_current(prev, sig):
            continue
        if deadline is not None and time.monotonic() >= deadline:
            all_done = False
            continue
        state = prev.extra if prev is not None else {}
        done = opencode_v2.sync_opencode_v2_db(
            db_path,
            state,
            lambda chunk, k=key, s=sig: apply_v2_chunk(conn, k, s, chunk),
            options=options,
        )
        all_done = all_done and done
    return live_keys, all_done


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
    required_v2 = {str(p) for p in v2_dbs} if include_opencode_v2 else None
    with cache_write_lock(cache_db, deadline) as locked:
        try:
            conn = open_cache(cache_db)
        except (OSError, sqlite3.Error):
            return None, CACHE_STATUS_ERROR
        if not locked:
            status = (
                CACHE_STATUS_LAGGING
                if is_cache_bootstrapped(conn, required_v2_keys=required_v2)
                else CACHE_STATUS_INCOMPLETE
            )
            return conn, status
        existing = load_existing_sources(conn)
        live_keys, files_done = _sync_file_sources(conn, file_sources, existing, deadline)
        v2_keys, v2_done = _sync_opencode_v2_sources(conn, v2_dbs, existing, deadline)
        live_keys.update(v2_keys)
        if files_done and v2_done:
            prune_stale_sources(conn, existing, live_keys, include_opencode_v2=include_opencode_v2)
            conn.execute("INSERT OR REPLACE INTO cache_meta (key, value) VALUES ('bootstrapped', '1')")
            conn.commit()
            return conn, CACHE_STATUS_COMPLETE
        status = (
            CACHE_STATUS_LAGGING
            if is_cache_bootstrapped(conn, required_v2_keys=required_v2)
            else CACHE_STATUS_INCOMPLETE
        )
        return conn, status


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
