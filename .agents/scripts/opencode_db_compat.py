#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Shared OpenCode V1 + V2 SQLite discovery and schema compatibility helpers.

OpenCode 1 stores sessions in ``session`` / ``message`` / ``part`` under
``~/.local/share/opencode`` (plus per-project launcher shards). OpenCode 2
stores sessions in ``session_v2`` / ``session_message`` under
``~/.aidevops/runtimes/opencode-v2/data/opencode`` (or in-place for global V2
installs, which may also retain migrated V1 tables in the same SQLite file).

Every DB interrogation script uses this module so historical V1 transcripts and
new V2 transcripts are both discovered and read cleanly without duplicates.
"""

from __future__ import annotations

import glob
import json
import os
import sqlite3
from pathlib import Path
from typing import Any

V1_SESSION_TABLE = "session"
V2_SESSION_TABLE = "session_v2"
V1_MESSAGE_TABLE = "message"
V2_MESSAGE_TABLE = "session_message"
_SAFE_TABLES = frozenset({
    "session",
    "session_v2",
    "message",
    "session_message",
    "part",
    "event",
    "project",
})


def v2_data_dir(home: Path | None = None) -> Path | None:
    """Return the isolated OpenCode 2 data directory (containing opencode/opencode.db)."""
    explicit_data = os.environ.get("AIDEVOPS_OPENCODE_V2_DATA_HOME", "").strip()
    if explicit_data:
        return Path(explicit_data).expanduser()
    explicit_root = os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT", "").strip()
    if explicit_root:
        return Path(explicit_root).expanduser() / "data"
    base_home = home if home is not None else Path.home()
    return base_home / ".aidevops" / "runtimes" / "opencode-v2" / "data"


def v2_db_path(home: Path | None = None) -> Path | None:
    """Return the isolated OpenCode 2 SQLite DB path when it exists safely."""
    data_root = v2_data_dir(home)
    if data_root is None or data_root.is_symlink():
        return None
    opencode_dir = data_root / "opencode"
    db_file = opencode_dir / "opencode.db"
    if opencode_dir.is_symlink() or db_file.is_symlink() or not db_file.is_file():
        return None
    return db_file


def archive_segments(directory: Path) -> list[Path]:
    """Return legacy archive DB plus monthly segments beside *directory*."""
    pattern = str(directory / "opencode-archive-[0-9][0-9][0-9][0-9]-[0-1][0-9].db")
    found = [directory / "opencode-archive.db"]
    found.extend(Path(item) for item in sorted(glob.glob(pattern)))
    return [item for item in found if item.is_file() and not item.is_symlink()]


def _dedupe_append(paths: list[Path], seen: set[tuple[int, int]], candidate: Path) -> None:
    if not candidate.is_file() or candidate.is_symlink():
        return
    try:
        st = candidate.stat()
    except OSError:
        return
    key = (st.st_dev, st.st_ino)
    if key in seen:
        return
    seen.add(key)
    paths.append(candidate)


def discover_opencode_dbs(
    home: Path | None = None,
    *,
    include_archives: bool = False,
    include_v2: bool = True,
    explicit: Path | str | None = None,
    interactive_root: Path | str | None = None,
) -> list[Path]:
    """Discover OpenCode V1 and V2 SQLite databases, deduplicated by inode."""
    if explicit:
        path = Path(explicit).expanduser()
        return [path] if path.is_file() else []

    base_home = home if home is not None else Path.home()
    paths: list[Path] = []
    seen: set[tuple[int, int]] = set()

    def add_dir(data_dir: Path) -> None:
        if data_dir.is_symlink():
            return
        _dedupe_append(paths, seen, data_dir / "opencode.db")
        if include_archives:
            for seg in archive_segments(data_dir):
                _dedupe_append(paths, seen, seg)

    xdg_data = os.environ.get("XDG_DATA_HOME", "").strip()
    if xdg_data:
        add_dir(Path(xdg_data).expanduser() / "opencode")
    add_dir(base_home / ".local" / "share" / "opencode")

    work = Path(os.environ.get("AIDEVOPS_WORK_DIR", str(base_home / ".aidevops" / ".agent-workspace" / "work")))
    if interactive_root is not None:
        roots = [Path(interactive_root).expanduser()]
    else:
        roots = [work / name for name in ("opencode-interactive", "opencode-desktop", "opencode-server")]
    for root in roots:
        if not root.is_dir() or root.is_symlink():
            continue
        for shard in sorted(root.iterdir()):
            if shard.is_symlink() or not shard.is_dir():
                continue
            add_dir(shard / "opencode")

    if include_v2:
        v2_db = v2_db_path(base_home)
        if v2_db is not None:
            add_dir(v2_db.parent)

    return paths


def table_columns(conn: sqlite3.Connection, table: str) -> set[str]:
    """Return column names for a known OpenCode table, or empty set when absent."""
    if table not in _SAFE_TABLES:
        return set()
    rows = conn.execute("SELECT name FROM pragma_table_info(?)", (table,)).fetchall()
    return {str(row[0]) for row in rows}


def has_v2_sessions(conn: sqlite3.Connection) -> bool:
    """Return True when OpenCode 2 session_v2 + session_message tables exist."""
    return bool(table_columns(conn, V2_SESSION_TABLE) and table_columns(conn, V2_MESSAGE_TABLE))


def has_v1_sessions(conn: sqlite3.Connection) -> bool:
    """Return True when OpenCode 1 session + message tables exist."""
    return bool(table_columns(conn, V1_SESSION_TABLE) and table_columns(conn, V1_MESSAGE_TABLE))


def detect_session_tables(conn: sqlite3.Connection) -> tuple[str, ...]:
    """Return present session table names in V2-first precedence order."""
    tables: list[str] = []
    if table_columns(conn, V2_SESSION_TABLE):
        tables.append(V2_SESSION_TABLE)
    if table_columns(conn, V1_SESSION_TABLE):
        tables.append(V1_SESSION_TABLE)
    return tuple(tables)


def session_exists(conn: sqlite3.Connection, session_id: str) -> bool:
    """Return True if *session_id* exists in session_v2 or session."""
    for table in detect_session_tables(conn):
        row = conn.execute(
            f"SELECT 1 FROM {table} WHERE id = ? LIMIT 1",  # nosec B608 - validated constant table name
            (session_id,),
        ).fetchone()
        if row is not None:
            return True
    return False


def parse_json_dict(raw: Any) -> dict[str, Any] | None:
    """Parse a JSON string into a dict, returning None on invalid or non-dict values."""
    if isinstance(raw, dict):
        return raw
    if not isinstance(raw, str) or not raw:
        return None
    try:
        parsed = json.loads(raw)
    except (json.JSONDecodeError, TypeError, ValueError):
        return None
    return parsed if isinstance(parsed, dict) else None


def extract_model_str(data: dict[str, Any]) -> str:
    """Extract normalized provider/model[/variant] from V1 or V2 message data."""
    model_obj = data.get("model")
    if isinstance(model_obj, dict):
        provider = str(model_obj.get("providerID") or model_obj.get("provider") or "")
        model_id = str(model_obj.get("id") or model_obj.get("modelID") or model_obj.get("model") or "")
        variant = str(model_obj.get("variant") or "")
        parts = [part for part in (provider, model_id, variant) if part]
        if parts:
            return "/".join(parts)
    provider = str(data.get("providerID") or "")
    model_id = str(data.get("modelID") or "")
    variant = str(data.get("variant") or "")
    parts = [part for part in (provider, model_id, variant) if part]
    return "/".join(parts)


def extract_v2_text_parts(
    msg_type: str, data: dict[str, Any], *, include_synthetic: bool = False
) -> list[str]:
    """Return non-empty text strings from a V2 session_message row."""
    if msg_type == "user":
        text = data.get("text")
        return [text] if isinstance(text, str) and text else []
    if msg_type == "assistant":
        content = data.get("content")
        if not isinstance(content, list):
            return []
        texts: list[str] = []
        for part in content:
            if isinstance(part, dict) and part.get("type") == "text":
                text = part.get("text")
                if isinstance(text, str) and text:
                    texts.append(text)
        return texts
    if include_synthetic and msg_type in ("synthetic", "system"):
        text = data.get("text")
        return [text] if isinstance(text, str) and text else []
    return []


def format_v2_error(error_value: Any) -> str:
    """Normalize a V2 tool error (dict or string) to a single readable string."""
    if isinstance(error_value, str):
        return error_value
    if isinstance(error_value, dict):
        message = error_value.get("message") or error_value.get("error") or error_value.get("name")
        if isinstance(message, str) and message:
            return message
        return json.dumps(error_value, sort_keys=True)
    return ""


def _v2_tool_output_text(state: dict[str, Any]) -> str:
    output = state.get("output")
    if isinstance(output, str):
        return output
    content = state.get("content")
    if isinstance(content, list):
        chunks = [
            part["text"]
            for part in content
            if isinstance(part, dict) and isinstance(part.get("text"), str)
        ]
        if chunks:
            return "\n".join(chunks)
    return ""


def extract_v2_tool_calls(
    data: dict[str, Any], msg_id: str, msg_ts: int
) -> list[dict[str, Any]]:
    """Extract normalized tool-call dicts from a V2 assistant session_message."""
    content = data.get("content")
    if not isinstance(content, list):
        return []
    calls: list[dict[str, Any]] = []
    for index, part in enumerate(content):
        if not isinstance(part, dict) or part.get("type") != "tool":
            continue
        state = part.get("state")
        if not isinstance(state, dict):
            state = {}
        part_time = part.get("time")
        ts = msg_ts
        if isinstance(part_time, dict) and isinstance(part_time.get("created"), int):
            ts = part_time["created"]
        raw_input = state.get("input")
        calls.append({
            "id": str(part.get("id") or f"{msg_id}:tool:{index}"),
            "tool": str(part.get("name") or part.get("tool") or ""),
            "status": str(state.get("status") or ""),
            "input": raw_input if isinstance(raw_input, dict) else {},
            "output": _v2_tool_output_text(state),
            "error": format_v2_error(state.get("error")),
            "metadata": state.get("metadata") if isinstance(state.get("metadata"), dict) else {},
            "time_created": ts,
        })
    return calls


def extract_v2_user_files(data: dict[str, Any]) -> list[dict[str, Any]]:
    """Extract normalized attachment dicts from a V2 user session_message."""
    files = data.get("files")
    if not isinstance(files, list):
        return []
    out: list[dict[str, Any]] = []
    for item in files:
        if not isinstance(item, dict):
            continue
        mime = str(item.get("mime") or item.get("mediaType") or item.get("mimeType") or "")
        url = str(item.get("url") or item.get("path") or "")
        raw_data = item.get("data")
        if not url and isinstance(raw_data, str) and raw_data:
            url = f"data:{mime or 'application/octet-stream'};base64,{raw_data}"
        elif url and url.startswith("/"):
            url = f"file://{url}"
        out.append({
            "mime": mime,
            "url": url,
            "filename": str(item.get("filename") or item.get("name") or ""),
        })
    return out
