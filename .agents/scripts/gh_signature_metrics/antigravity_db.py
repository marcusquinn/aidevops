# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only SQLite helpers for Antigravity conversation_summaries.db."""

from __future__ import annotations

from contextlib import closing
import json
import sqlite3
from pathlib import Path
from typing import Any
from urllib.parse import unquote, urlparse

from gh_signature_metrics.common import is_regular_file, norm_dir


def decode_workspace_uris(raw_uris: str) -> list[str]:
    try:
        items = json.loads(raw_uris) if raw_uris else []
    except ValueError:
        return []
    if not isinstance(items, list):
        return []
    dirs: list[str] = []
    for item in items:
        if isinstance(item, str) and item.strip():
            decoded = unquote(urlparse(item).path) if item.startswith("file://") else item
            norm = norm_dir(decoded).rstrip("/")
            if norm:
                dirs.append(norm)
    return dirs


def query_summary_rows(db_path: Path) -> list[tuple[Any, Any, Any]]:
    if not is_regular_file(db_path):
        return []
    try:
        with closing(sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=1.0)) as conn:
            return conn.execute(
                "SELECT conversation_id, workspace_uris, last_modified_time "
                "FROM conversation_summaries ORDER BY last_modified_time DESC LIMIT 50"
            ).fetchall()
    except sqlite3.Error:
        return []


def query_child_ids(root: Path, parent_conv_id: str) -> list[str]:
    db_path = root / "conversation_summaries.db"
    if not is_regular_file(db_path):
        return []
    try:
        with closing(sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=1.0)) as conn:
            rows = conn.execute(
                "SELECT conversation_id FROM conversation_parents WHERE parent_id = ?",
                (parent_conv_id,),
            ).fetchall()
        return [str(r[0]).strip() for r in rows if r and r[0]]
    except sqlite3.Error:
        return []
