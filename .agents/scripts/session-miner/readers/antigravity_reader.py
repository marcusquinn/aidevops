#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Antigravity App and ``agy`` CLI reader (direct transcript.jsonl, no mirror DB).

Layout per root (``~/.gemini/antigravity`` for the App, ``~/.gemini/antigravity-cli``
for the CLI)::

    <root>/brain/<conversation>/.system_generated/logs/transcript.jsonl
    <root>/conversation_summaries.db   (optional title/workspace/agent metadata)

Transcripts and the summaries DB are only ever opened read-only.
"""

from __future__ import annotations

import json
import os
import sqlite3
import sys
from pathlib import Path
from typing import Iterator, Optional
from urllib.parse import unquote, urlparse

from harness_schema import NormalizedSession, ReadOptions, directory_in_scope
from readers import (
    MTIME_PRUNE_SLACK_MS,
    PROBE_ABSENT,
    PROBE_CHANGED,
    PROBE_UNCHANGED,
    HarnessReader,
)
from readers.antigravity_parse import clean_user_input as clean_user_input
from readers.antigravity_parse import parse_transcript as parse_transcript


def default_roots() -> list[tuple[str, Path]]:
    """Return ``(surface, root)`` pairs, honouring ``SESSION_MINER_ANTIGRAVITY_ROOTS``."""
    override = os.environ.get("SESSION_MINER_ANTIGRAVITY_ROOTS", "").strip()
    if override:
        return [
            (surface_for(Path(raw.strip()).expanduser()), Path(raw.strip()).expanduser())
            for raw in override.split(":") if raw.strip()
        ]
    home = Path.home()
    return [("app", home / ".gemini" / "antigravity"), ("cli", home / ".gemini" / "antigravity-cli")]


def surface_for(root: Path) -> str:
    """Return ``cli`` for an ``agy`` CLI root, otherwise ``app``."""
    return "cli" if "cli" in root.name.lower() else "app"


def _decode_workspace_uri(raw_uris: str) -> str:
    try:
        items = json.loads(raw_uris) if raw_uris else []
    except ValueError:
        return ""
    if not isinstance(items, list):
        return ""
    first = next((item for item in items if isinstance(item, str) and item.strip()), "")
    return unquote(urlparse(first).path) if first.startswith("file://") else first


def load_summaries(root: Path) -> dict[str, dict[str, str]]:
    """Read conversation metadata from ``conversation_summaries.db`` (read-only)."""
    db_path = root / "conversation_summaries.db"
    if not db_path.is_file():
        return {}
    summaries: dict[str, dict[str, str]] = {}
    conn: Optional[sqlite3.Connection] = None
    try:
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=2.0)
        conn.row_factory = sqlite3.Row
        rows = conn.execute(
            "SELECT conversation_id, title, workspace_uris, agent_name, parent_conversation_id "
            "FROM conversation_summaries"
        ).fetchall()
        for row in rows:
            conv_id = str(row["conversation_id"] or "").strip()
            if conv_id:
                summaries[conv_id] = {
                    "title": str(row["title"] or "").strip(),
                    "directory": _decode_workspace_uri(str(row["workspace_uris"] or "")),
                }
    except sqlite3.Error as exc:
        print(f"[antigravity-reader] Warning: could not read {db_path}: {exc}", file=sys.stderr)
    finally:
        if conn is not None:
            conn.close()
    return summaries


def discover_transcripts(root: Path) -> list[Path]:
    """Return transcript paths under ``<root>/brain`` (symlinks are never followed)."""
    brain_dir = root / "brain"
    if not brain_dir.is_dir():
        return []
    try:
        conv_dirs = sorted(brain_dir.iterdir())
    except OSError:
        return []
    found: list[Path] = []
    for conv_dir in conv_dirs:
        if not conv_dir.is_dir() or conv_dir.is_symlink():
            continue
        transcript = conv_dir / ".system_generated" / "logs" / "transcript.jsonl"
        if transcript.is_file() and not transcript.is_symlink():
            found.append(transcript)
    return found



class AntigravityReader(HarnessReader):
    """Reader for Antigravity App and CLI roots (a *source* is one root directory)."""

    name = "antigravity"

    def default_sources(self) -> list[Path]:
        return [root for _surface, root in default_roots() if (root / "brain").is_dir()]

    def probe(self, source: Path, since_ms: Optional[int]) -> str:
        if not (source / "brain").is_dir():
            return PROBE_ABSENT
        if since_ms is None:
            return PROBE_CHANGED
        for session in self.iter_sessions(source, since_ms=since_ms, options=ReadOptions(include_text=False)):
            if session.time_updated_ms > since_ms:
                return PROBE_CHANGED
        return PROBE_UNCHANGED

    def iter_sessions(
        self,
        source: Path,
        repo_dir: Optional[str] = None,
        since_ms: Optional[int] = None,
        options: Optional[ReadOptions] = None,
    ) -> Iterator[NormalizedSession]:
        surface = surface_for(source)
        summaries = load_summaries(source)
        for transcript in discover_transcripts(source):
            try:
                mtime_ms = int(transcript.stat().st_mtime * 1000)
            except OSError:
                continue
            if since_ms is not None and mtime_ms < since_ms - MTIME_PRUNE_SLACK_MS:
                continue
            session = parse_transcript(transcript, surface, summaries.get(transcript.parents[2].name))
            if session is not None and directory_in_scope(session.directory, repo_dir):
                yield session
