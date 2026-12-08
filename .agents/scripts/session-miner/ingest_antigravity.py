#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Antigravity App and CLI transcript discovery and summary enrichment."""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import sqlite3
import sys
from typing import Any
from urllib.parse import unquote, urlparse

from ingest_antigravity_events import TranscriptAcc, dispatch_event


def default_antigravity_roots() -> list[tuple[str, Path]]:
    override = os.environ.get("SESSION_MINER_ANTIGRAVITY_ROOTS", "").strip()
    if override:
        roots: list[tuple[str, Path]] = []
        for idx, raw in enumerate(override.split(":")):
            cleaned = raw.strip()
            if cleaned:
                path = Path(cleaned).expanduser()
                surface = "cli" if "cli" in path.name.lower() else f"custom{idx}"
                roots.append((surface, path))
        return roots
    home = Path.home()
    return [
        ("app", home / ".gemini" / "antigravity"),
        ("cli", home / ".gemini" / "antigravity-cli"),
    ]


def _decode_workspace_uri(raw_uris: str) -> str:
    try:
        items = json.loads(raw_uris) if raw_uris else []
    except ValueError:
        return ""
    if not isinstance(items, list):
        return ""
    first = next((item for item in items if isinstance(item, str) and item.strip()), "")
    return unquote(urlparse(first).path) if first.startswith("file://") else first


def load_antigravity_summaries(root: Path) -> dict[str, dict[str, str]]:
    db_path = root / "conversation_summaries.db"
    if not db_path.is_file():
        return {}
    summaries: dict[str, dict[str, str]] = {}
    conn: sqlite3.Connection | None = None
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
                    "agent": str(row["agent_name"] or "").strip(),
                    "parent_id": str(row["parent_conversation_id"] or "").strip(),
                }
    except sqlite3.Error as exc:
        print(f"[ingest-external] Warning: could not read {db_path}: {exc}", file=sys.stderr)
    finally:
        if conn is not None:
            conn.close()
    return summaries


def _iter_transcript_events(transcript_path: Path) -> list[tuple[int, dict[str, Any]]] | None:
    try:
        lines = transcript_path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return None
    events: list[tuple[int, dict[str, Any]]] = []
    for idx, raw_line in enumerate(lines):
        if not raw_line.strip():
            continue
        try:
            event = json.loads(raw_line)
        except ValueError:
            continue
        if isinstance(event, dict):
            events.append((idx, event))
    return events


def _build_session_projection(
    acc: TranscriptAcc,
    summary: dict[str, str],
    transcript_path: Path,
    surface: str,
) -> dict[str, Any]:
    directory = summary.get("directory") or ""
    project_id = hashlib.sha256((directory or acc.session_id).encode("utf-8")).hexdigest()[:16]
    title = summary.get("title") or acc.first_user_snippet or f"Antigravity {surface} {acc.conv_id[:8]}"
    parent_conv = summary.get("parent_id") or ""
    parent_id = f"agy_{surface}_{parent_conv}" if parent_conv else None
    metadata = json.dumps(
        {
            "harness": "antigravity",
            "surface": surface,
            "conversation_id": acc.conv_id,
            "transcript_path": str(transcript_path),
        },
        ensure_ascii=False,
    )
    return {
        "session": (
            acc.session_id,
            project_id,
            parent_id,
            acc.conv_id[:12],
            directory,
            title,
            f"antigravity:{surface}",
            acc.min_ts if acc.min_ts is not None else acc.fallback_ms,
            acc.max_ts if acc.max_ts > 0 else acc.fallback_ms,
            summary.get("agent") or None,
            acc.last_model or None,
            acc.tokens_in,
            acc.tokens_out,
            0,
            acc.tokens_cache,
            metadata,
        ),
        "messages": acc.messages,
        "parts": acc.parts,
        "session_id": acc.session_id,
    }


def parse_antigravity_transcript(
    transcript_path: Path,
    surface: str,
    summary: dict[str, str],
) -> dict[str, Any] | None:
    events = _iter_transcript_events(transcript_path)
    if events is None:
        return None
    conv_id = transcript_path.parents[2].name
    acc = TranscriptAcc(
        session_id=f"agy_{surface}_{conv_id}",
        conv_id=conv_id,
        fallback_ms=int(transcript_path.stat().st_mtime * 1000),
    )
    for idx, event in events:
        dispatch_event(acc, event, idx)
    if not acc.messages:
        return None
    return _build_session_projection(acc, summary, transcript_path, surface)


def _discover_surface_transcripts(surface: str, root: Path) -> list[tuple[str, Path, dict[str, dict[str, str]]]]:
    brain_dir = root / "brain"
    if not brain_dir.is_dir():
        return []
    summaries = load_antigravity_summaries(root)
    try:
        conv_dirs = sorted(brain_dir.iterdir())
    except OSError:
        return []
    found: list[tuple[str, Path, dict[str, dict[str, str]]]] = []
    for conv_dir in conv_dirs:
        if not conv_dir.is_dir() or conv_dir.is_symlink():
            continue
        transcript = conv_dir / ".system_generated" / "logs" / "transcript.jsonl"
        if transcript.is_file() and not transcript.is_symlink():
            found.append((surface, transcript, summaries))
    return found


def discover_antigravity_sources(roots: list[tuple[str, Path]]) -> list[tuple[str, Path, dict[str, dict[str, str]]]]:
    discovered: list[tuple[str, Path, dict[str, dict[str, str]]]] = []
    for surface, root in roots:
        discovered.extend(_discover_surface_transcripts(surface, root))
    return discovered
