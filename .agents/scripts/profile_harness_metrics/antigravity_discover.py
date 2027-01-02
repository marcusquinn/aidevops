# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Discovery and summary-DB metadata loading for Antigravity App, CLI (agy), and IDE."""

from __future__ import annotations

import json
import os
import sqlite3
import stat
from pathlib import Path
from typing import Any, Iterator
from urllib.parse import unquote, urlparse

from profile_harness_metrics.common import (
    is_safe_dir,
    readonly_sqlite,
    scoped_env_dir,
)

_SUMMARY_COLUMNS: tuple[str, ...] = (
    "conversation_id",
    "title",
    "workspace_uris",
    "parent_conversation_id",
    "agent_name",
    "source",
)
_SUMMARY_QUERY_CHUNK = 500


def _decode_first_workspace(raw_uris: str) -> str:
    try:
        items = json.loads(raw_uris) if raw_uris else []
    except ValueError:
        return ""
    if not isinstance(items, list):
        return ""
    for item in items:
        if isinstance(item, str) and item.strip():
            return unquote(urlparse(item).path) if item.startswith("file://") else item.strip()
    return ""


def _harness_for_root(root: Path) -> str:
    lower = root.name.lower()
    if "cli" in lower:
        return "agy"
    return "antigravity-ide" if "ide" in lower else "antigravity"


def _explicit_roots(raw_value: str) -> list[tuple[str, Path]]:
    roots: list[tuple[str, Path]] = []
    for raw in raw_value.split(":"):
        cand = Path(raw.strip()).expanduser() if raw.strip() else None
        if cand is not None and is_safe_dir(cand):
            roots.append((_harness_for_root(cand), cand))
    return roots


def _dedupe_roots(candidates: list[tuple[str, Path]]) -> list[tuple[str, Path]]:
    roots: list[tuple[str, Path]] = []
    seen: set[Path] = set()
    for harness, path in candidates:
        if not is_safe_dir(path):
            continue
        try:
            resolved = path.resolve()
        except OSError:
            continue
        if resolved not in seen:
            seen.add(resolved)
            roots.append((harness, path))
    return roots


def _root_candidates(home: Path) -> list[tuple[str, Path]]:
    explicit = os.environ.get("PROFILE_HARNESS_ANTIGRAVITY_ROOTS", "").strip()
    if explicit:
        return _explicit_roots(explicit)
    defaults = [
        ("antigravity", home / ".gemini" / "antigravity"),
        ("agy", home / ".gemini" / "antigravity-cli"),
        ("antigravity-ide", home / ".gemini" / "antigravity-ide"),
    ]
    cli_env_dir = scoped_env_dir("ANTIGRAVITY_CLI_DATA_DIR", home)
    if cli_env_dir is not None:
        defaults.insert(0, ("agy", cli_env_dir))
    env_dir = scoped_env_dir("ANTIGRAVITY_APP_DATA_DIR", home)
    if env_dir is not None:
        defaults.insert(0, (_harness_for_root(env_dir), env_dir))
    return _dedupe_roots(defaults)


def _summary_entry(row: sqlite3.Row, cols: set[str]) -> tuple[str, dict[str, Any]] | None:
    def field(name: str) -> str:
        return str(row[name] or "").strip() if name in cols else ""

    cid = field("conversation_id")
    if not cid:
        return None
    return cid, {
        "title": field("title"),
        "directory": _decode_first_workspace(field("workspace_uris")),
        "parent_id": field("parent_conversation_id"),
        "agent_name": field("agent_name"),
        "source": field("source"),
    }


def _iter_summary_rows(
    conn: sqlite3.Connection, col_sql: str, conv_ids: list[str] | None,
) -> Iterator[sqlite3.Row]:
    if conv_ids is None:
        yield from conn.execute(f"SELECT {col_sql} FROM conversation_summaries")  # nosec B608
        return
    unique_ids = sorted(set(conv_ids))
    for start in range(0, len(unique_ids), _SUMMARY_QUERY_CHUNK):
        chunk = unique_ids[start : start + _SUMMARY_QUERY_CHUNK]
        placeholders = ",".join("?" for _ in chunk)
        query = f"SELECT {col_sql} FROM conversation_summaries WHERE conversation_id IN ({placeholders})"  # nosec B608
        yield from conn.execute(query, chunk)


def load_summaries_for_ids(root: Path, conv_ids: list[str] | None) -> dict[str, dict[str, Any]]:
    """Load only needed metadata columns for ``conv_ids`` (or all rows if ``None``)."""
    if conv_ids is not None and not conv_ids:
        return {}
    conn = readonly_sqlite(root / "conversation_summaries.db", timeout=2.0)
    if conn is None:
        return {}
    conn.row_factory = sqlite3.Row
    try:
        available = {row[0] for row in conn.execute("SELECT name FROM pragma_table_info('conversation_summaries')")}
        if "conversation_id" not in available:
            return {}
        selected = [col for col in _SUMMARY_COLUMNS if col in available]
        cols = set(selected)
        return {
            entry[0]: entry[1]
            for row in _iter_summary_rows(conn, ", ".join(selected), conv_ids)
            if (entry := _summary_entry(row, cols)) is not None
        }
    except sqlite3.Error:
        return {}
    finally:
        conn.close()


def _load_summaries(root: Path) -> dict[str, dict[str, Any]]:
    return load_summaries_for_ids(root, None)


def _transcript_entry(
    harness: str, entry: os.DirEntry[str], root_str: str,
) -> tuple[str, Path, dict[str, Any]] | None:
    try:
        if not entry.is_dir(follow_symlinks=False):
            return None
        tr = Path(entry.path) / ".system_generated" / "logs" / "transcript.jsonl"
        st = os.lstat(tr)
    except OSError:
        return None
    if not stat.S_ISREG(st.st_mode):
        return None
    return harness, tr, {"conv_id": entry.name, "root": root_str, "_sig": (st.st_size, st.st_mtime_ns)}


def _discover_root_transcripts(harness: str, root: Path) -> list[tuple[str, Path, dict[str, Any]]]:
    brain = root / "brain"
    if not is_safe_dir(brain):
        return []
    try:
        with os.scandir(brain) as it:
            entries = sorted(it, key=lambda item: item.name)
    except OSError:
        return []
    root_str = str(root)
    return [
        item
        for entry in entries
        if (item := _transcript_entry(harness, entry, root_str)) is not None
    ]


def discover_sources(home: Path) -> list[tuple[str, Path, dict[str, Any]]]:
    """Return ``(harness, transcript_path, metadata)`` entries across Antigravity roots."""
    sources: list[tuple[str, Path, dict[str, Any]]] = []
    for harness, root in _root_candidates(home):
        sources.extend(_discover_root_transcripts(harness, root))
    return sources
