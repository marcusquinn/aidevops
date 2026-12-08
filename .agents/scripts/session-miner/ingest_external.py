#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Incrementally mirror external harness transcripts into an OpenCode-schema SQLite DB.

Option B (t19628/GH#42117): projects Antigravity App and CLI transcripts into a
separate aidevops-owned mirror (`external-sessions.db`) with the minimal
`session`/`message`/`part` tables queried by `extract.py`, without ever
touching OpenCode's live `opencode.db`. Structured with per-harness adapter
modules (`ingest_antigravity.py`) so additional harnesses can be added cleanly.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
import os
from pathlib import Path
import sqlite3
import sys
import time
from typing import Any

from ingest_antigravity import (
    default_antigravity_roots,
    discover_antigravity_sources,
    parse_antigravity_transcript,
)

DEFAULT_EXTERNAL_DB = Path.home() / ".aidevops" / ".agent-workspace" / "session-miner" / "external-sessions.db"

_SCHEMA_DDL = """
CREATE TABLE IF NOT EXISTS session (
    id TEXT PRIMARY KEY,
    project_id TEXT NOT NULL,
    parent_id TEXT,
    slug TEXT NOT NULL,
    directory TEXT NOT NULL,
    title TEXT NOT NULL,
    version TEXT NOT NULL,
    time_created INTEGER NOT NULL,
    time_updated INTEGER NOT NULL,
    agent TEXT,
    model TEXT,
    tokens_input INTEGER DEFAULT 0 NOT NULL,
    tokens_output INTEGER DEFAULT 0 NOT NULL,
    tokens_reasoning INTEGER DEFAULT 0 NOT NULL,
    tokens_cache_read INTEGER DEFAULT 0 NOT NULL,
    metadata TEXT
);
CREATE INDEX IF NOT EXISTS session_time_updated_idx ON session (time_updated);

CREATE TABLE IF NOT EXISTS message (
    id TEXT PRIMARY KEY,
    session_id TEXT NOT NULL,
    time_created INTEGER NOT NULL,
    time_updated INTEGER NOT NULL,
    data TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS message_session_time_created_id_idx
    ON message (session_id, time_created, id);

CREATE TABLE IF NOT EXISTS part (
    id TEXT PRIMARY KEY,
    message_id TEXT NOT NULL,
    session_id TEXT NOT NULL,
    time_created INTEGER NOT NULL,
    time_updated INTEGER NOT NULL,
    data TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS part_session_idx ON part (session_id);
CREATE INDEX IF NOT EXISTS part_message_id_id_idx ON part (message_id, id);

CREATE TABLE IF NOT EXISTS ingest_state (
    source_path TEXT PRIMARY KEY,
    harness TEXT NOT NULL,
    session_id TEXT NOT NULL,
    mtime_ns INTEGER NOT NULL,
    size_bytes INTEGER NOT NULL,
    ingested_at_ms INTEGER NOT NULL
);
"""


@dataclass(frozen=True)
class _SourceMeta:
    source_path: str
    harness: str
    mtime_ns: int
    size_bytes: int


def default_external_db() -> Path:
    override = os.environ.get("SESSION_MINER_EXTERNAL_DB", "").strip()
    if override:
        return Path(override).expanduser()
    return DEFAULT_EXTERNAL_DB


def _init_mirror_db(db_path: Path) -> sqlite3.Connection:
    db_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    conn = sqlite3.connect(str(db_path), timeout=10.0)
    try:
        os.chmod(db_path, 0o600)
    except OSError:
        pass
    conn.execute("PRAGMA journal_mode=WAL")
    conn.executescript(_SCHEMA_DDL)
    return conn


def _upsert_session_projection(
    conn: sqlite3.Connection,
    projection: dict[str, Any],
    meta: _SourceMeta,
) -> None:
    session_id = projection["session_id"]
    now_ms = int(time.time() * 1000)
    conn.execute("BEGIN IMMEDIATE")
    try:
        conn.execute("DELETE FROM part WHERE session_id = ?", (session_id,))
        conn.execute("DELETE FROM message WHERE session_id = ?", (session_id,))
        conn.execute(
            """INSERT OR REPLACE INTO session (
                id, project_id, parent_id, slug, directory, title, version,
                time_created, time_updated, agent, model,
                tokens_input, tokens_output, tokens_reasoning, tokens_cache_read, metadata
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            projection["session"],
        )
        conn.executemany(
            "INSERT INTO message (id, session_id, time_created, time_updated, data) VALUES (?, ?, ?, ?, ?)",
            projection["messages"],
        )
        conn.executemany(
            "INSERT INTO part (id, message_id, session_id, time_created, time_updated, data) VALUES (?, ?, ?, ?, ?, ?)",
            projection["parts"],
        )
        conn.execute(
            """INSERT OR REPLACE INTO ingest_state (
                source_path, harness, session_id, mtime_ns, size_bytes, ingested_at_ms
            ) VALUES (?, ?, ?, ?, ?, ?)""",
            (meta.source_path, meta.harness, session_id, meta.mtime_ns, meta.size_bytes, now_ms),
        )
        conn.execute("COMMIT")
    except Exception:
        conn.execute("ROLLBACK")
        raise


def _sync_single_source(
    conn: sqlite3.Connection,
    source: tuple[str, Path, dict[str, dict[str, str]]],
    existing_state: dict[str, tuple[int, int]],
    full_rebuild: bool,
) -> str:
    surface, transcript_path, summaries = source
    src_key = str(transcript_path)
    try:
        st = transcript_path.stat()
    except OSError:
        return "failed"
    if not full_rebuild and existing_state.get(src_key) == (st.st_mtime_ns, st.st_size):
        return "skipped"
    conv_id = transcript_path.parents[2].name
    try:
        projection = parse_antigravity_transcript(transcript_path, surface, summaries.get(conv_id) or {})
        if projection is None:
            return "empty"
        meta = _SourceMeta(src_key, f"antigravity:{surface}", st.st_mtime_ns, st.st_size)
        _upsert_session_projection(conn, projection, meta)
        return "synced"
    except (sqlite3.Error, OSError, ValueError) as exc:
        print(f"[ingest-external] Warning: failed to ingest {transcript_path}: {exc}", file=sys.stderr)
        return "failed"


def sync_external_sessions(
    out_db: Path | None = None,
    antigravity_roots: list[tuple[str, Path]] | None = None,
    full_rebuild: bool = False,
) -> dict[str, Any]:
    """Incrementally sync external harness transcripts into `external-sessions.db`."""
    db_path = out_db or default_external_db()
    roots = default_antigravity_roots() if antigravity_roots is None else antigravity_roots
    if full_rebuild and db_path.exists():
        db_path.unlink(missing_ok=True)

    sources = discover_antigravity_sources(roots)
    counts = {"synced": 0, "skipped": 0, "empty": 0, "failed": 0}
    if not sources and not db_path.exists():
        return {"db": str(db_path), **counts, "total_sessions": 0}

    conn = _init_mirror_db(db_path)
    try:
        existing_state = {
            row[0]: (row[1], row[2])
            for row in conn.execute("SELECT source_path, mtime_ns, size_bytes FROM ingest_state").fetchall()
        }
        for source in sources:
            outcome = _sync_single_source(conn, source, existing_state, full_rebuild)
            counts[outcome] += 1
        total_sessions = int(conn.execute("SELECT COUNT(*) FROM session").fetchone()[0])
    finally:
        conn.close()

    return {"db": str(db_path), **counts, "total_sessions": total_sessions}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out-db", type=Path, default=None, help="Output mirror SQLite DB path")
    parser.add_argument(
        "--antigravity-root",
        action="append",
        default=[],
        help="Explicit Antigravity data root (repeatable; overrides defaults)",
    )
    parser.add_argument("--full-rebuild", action="store_true", help="Drop and rebuild mirror DB from scratch")
    args = parser.parse_args(argv)

    roots: list[tuple[str, Path]] | None = None
    if args.antigravity_root:
        roots = [
            ("cli" if "cli" in Path(raw).name.lower() else f"root{idx}", Path(raw).expanduser())
            for idx, raw in enumerate(args.antigravity_root)
        ]

    summary = sync_external_sessions(
        out_db=args.out_db,
        antigravity_roots=roots,
        full_rebuild=args.full_rebuild,
    )
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
