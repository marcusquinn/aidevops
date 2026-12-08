#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Incrementally mirror external harness transcripts into an OpenCode-schema SQLite DB.

Option B (t19628/GH#42117): projects Antigravity App and CLI transcripts into a
separate aidevops-owned mirror (`external-sessions.db`) with the minimal
`session`/`message`/`part` tables queried by `extract.py`, without ever
touching OpenCode's live `opencode.db`. Structured with a per-harness adapter
registry so additional harnesses can be added cleanly.
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import sys
import time
from typing import Any
from urllib.parse import unquote, urlparse

DEFAULT_EXTERNAL_DB = Path.home() / ".aidevops" / ".agent-workspace" / "session-miner" / "external-sessions.db"

_USER_REQUEST_RE = re.compile(r"<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", re.DOTALL)
_METADATA_BLOCK_RE = re.compile(r"<ADDITIONAL_METADATA>.*?</ADDITIONAL_METADATA>", re.DOTALL)
_SETTINGS_BLOCK_RE = re.compile(r"<USER_SETTINGS_CHANGE>.*?</USER_SETTINGS_CHANGE>", re.DOTALL)
_SYSTEM_MSG_BLOCK_RE = re.compile(r"<SYSTEM_MESSAGE>.*?</SYSTEM_MESSAGE>", re.DOTALL)

_TOOL_NAME_MAP: dict[str, str] = {
    "run_command": "bash",
    "read_file": "read",
    "view_file": "read",
    "edit_file": "edit",
    "replace_file_content": "edit",
    "multi_replace_file_content": "edit",
    "write_file": "write",
    "write_to_file": "write",
    "search_web": "webfetch",
    "find_by_name": "glob",
    "grep_search": "grep",
}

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


def default_external_db() -> Path:
    override = os.environ.get("SESSION_MINER_EXTERNAL_DB", "").strip()
    if override:
        return Path(override).expanduser()
    return DEFAULT_EXTERNAL_DB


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


def _parse_iso_ms(value: Any, fallback_ms: int) -> int:
    if isinstance(value, (int, float)) and value > 0:
        return int(value * 1000) if value < 10_000_000_000 else int(value)
    if not isinstance(value, str) or not value.strip():
        return fallback_ms
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        parsed = datetime.fromisoformat(text)
    except ValueError:
        return fallback_ms
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return int(parsed.timestamp() * 1000)


def _decode_workspace_uri(raw_uris: str) -> str:
    if not raw_uris:
        return ""
    try:
        items = json.loads(raw_uris)
    except ValueError:
        return ""
    if not isinstance(items, list):
        return ""
    for item in items:
        if not isinstance(item, str) or not item.strip():
            continue
        if item.startswith("file://"):
            return unquote(urlparse(item).path)
        return item
    return ""


def _load_antigravity_summaries(root: Path) -> dict[str, dict[str, str]]:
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
            if not conv_id:
                continue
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


def _unwrap_json_scalar(value: Any) -> Any:
    if isinstance(value, str) and len(value) >= 2 and value[0] in ('"', "{", "["):
        try:
            return json.loads(value)
        except ValueError:
            return value
    return value


def _canonicalize_tool_call(raw_name: str, raw_args: Any) -> tuple[str, dict[str, Any]]:
    lower_name = str(raw_name or "unknown").strip().lower()
    tool_name = _TOOL_NAME_MAP.get(lower_name, lower_name or "unknown")
    args_in = raw_args if isinstance(raw_args, dict) else {}
    unwrapped = {str(k): _unwrap_json_scalar(v) for k, v in args_in.items()}
    canonical: dict[str, Any] = dict(unwrapped)
    if tool_name == "bash":
        cmd = unwrapped.get("CommandLine") or unwrapped.get("command") or ""
        if cmd:
            canonical["command"] = str(cmd)
    elif tool_name in ("read", "edit", "write"):
        path = (
            unwrapped.get("Path")
            or unwrapped.get("TargetFile")
            or unwrapped.get("filePath")
            or unwrapped.get("path")
            or ""
        )
        if path:
            canonical["filePath"] = str(path)
    elif tool_name in ("glob", "grep"):
        pattern = unwrapped.get("Pattern") or unwrapped.get("Query") or unwrapped.get("pattern") or ""
        if pattern:
            canonical["pattern"] = str(pattern)
    elif tool_name == "webfetch":
        url = unwrapped.get("url") or unwrapped.get("query") or ""
        if url:
            canonical["url"] = str(url)
    return tool_name, canonical


def _clean_user_input(raw: Any) -> str:
    text = str(raw or "")
    match = _USER_REQUEST_RE.search(text)
    if match:
        return match.group(1).strip()
    cleaned = _METADATA_BLOCK_RE.sub("", text)
    cleaned = _SETTINGS_BLOCK_RE.sub("", cleaned)
    cleaned = _SYSTEM_MSG_BLOCK_RE.sub("", cleaned)
    return cleaned.strip()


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


def _append_user_input(
    event: dict[str, Any],
    *,
    session_id: str,
    step_idx: Any,
    idx: int,
    ts: int,
    messages: list[tuple[str, str, int, int, str]],
    parts: list[tuple[str, str, str, int, int, str]],
) -> str:
    user_text = _clean_user_input(event.get("content"))
    if not user_text:
        return ""
    msg_id = f"{session_id}_m_{step_idx}_{idx}"
    part_id = f"{msg_id}_p_text"
    msg_data = json.dumps({"role": "user", "time": {"created": ts}}, ensure_ascii=False)
    part_data = json.dumps({"type": "text", "text": user_text, "synthetic": False}, ensure_ascii=False)
    messages.append((msg_id, session_id, ts, ts, msg_data))
    parts.append((part_id, msg_id, session_id, ts, ts, part_data))
    return user_text.splitlines()[0][:80]


def _append_planner_response(
    event: dict[str, Any],
    *,
    session_id: str,
    step_idx: Any,
    idx: int,
    ts: int,
    last_model: str,
    messages: list[tuple[str, str, int, int, str]],
    parts: list[tuple[str, str, str, int, int, str]],
    pending_calls: list[tuple[str, str, dict[str, Any]]],
) -> tuple[str, str, int, int, int]:
    model_id = str(event.get("model") or last_model or "antigravity")
    in_tok = int(event.get("input_tokens") or 0)
    out_tok = int(event.get("output_tokens") or 0)
    cache_tok = int(event.get("cache_read_tokens") or 0)

    msg_id = f"{session_id}_m_{step_idx}_{idx}"
    msg_data = json.dumps(
        {
            "role": "assistant",
            "modelID": model_id,
            "providerID": "antigravity",
            "tokens": {"input": in_tok, "output": out_tok, "cache": {"read": cache_tok}},
            "time": {"created": ts},
        },
        ensure_ascii=False,
    )
    messages.append((msg_id, session_id, ts, ts, msg_data))

    response_text = str(event.get("content") or event.get("response") or "").strip()
    if response_text:
        parts.append((
            f"{msg_id}_p_text",
            msg_id,
            session_id,
            ts,
            ts,
            json.dumps({"type": "text", "text": response_text}, ensure_ascii=False),
        ))

    raw_calls = event.get("tool_calls")
    if isinstance(raw_calls, list):
        for call in raw_calls:
            if isinstance(call, dict):
                c_name, c_input = _canonicalize_tool_call(str(call.get("name") or ""), call.get("args"))
                pending_calls.append((msg_id, c_name, c_input))

    return msg_id, model_id, in_tok, out_tok, cache_tok


def _append_generic_tool_result(
    event: dict[str, Any],
    *,
    session_id: str,
    step_idx: Any,
    idx: int,
    ts: int,
    pending_calls: list[tuple[str, str, dict[str, Any]]],
    current_assistant_msg_id: str,
    parts: list[tuple[str, str, str, int, int, str]],
) -> None:
    parent_msg_id, tool_name, tool_input = pending_calls.pop(0)
    msg_id = parent_msg_id or current_assistant_msg_id
    if not msg_id:
        return
    status_raw = str(event.get("status") or "").upper()
    error_text = str(event.get("error") or "").strip()
    is_error = status_raw == "ERROR" or bool(error_text)
    state: dict[str, Any] = {
        "status": "error" if is_error else "completed",
        "input": tool_input,
    }
    if is_error:
        state["error"] = (error_text or str(event.get("content") or "tool error"))[:2000]
    else:
        state["output"] = str(event.get("content") or "")[:2000]
    parts.append((
        f"{msg_id}_p_tool_{step_idx}_{idx}",
        msg_id,
        session_id,
        ts,
        ts,
        json.dumps({"type": "tool", "tool": tool_name, "state": state}, ensure_ascii=False),
    ))


def _parse_antigravity_transcript(
    transcript_path: Path,
    *,
    surface: str,
    summary: dict[str, str],
) -> dict[str, Any] | None:
    events = _iter_transcript_events(transcript_path)
    if events is None:
        return None

    conv_id = transcript_path.parents[2].name
    session_id = f"agy_{surface}_{conv_id}"
    fallback_ms = int(transcript_path.stat().st_mtime * 1000)

    messages: list[tuple[str, str, int, int, str]] = []
    parts: list[tuple[str, str, str, int, int, str]] = []
    pending_calls: list[tuple[str, str, dict[str, Any]]] = []

    min_ts: int | None = None
    max_ts = 0
    last_ts = 0
    last_model = ""
    tokens_in = 0
    tokens_out = 0
    tokens_cache = 0
    first_user_snippet = ""
    current_assistant_msg_id = ""

    for idx, event in events:
        ev_type = str(event.get("type") or "")
        step_idx = event.get("step_index", idx)
        ts = max(_parse_iso_ms(event.get("created_at"), fallback_ms), last_ts + 1)
        last_ts = ts
        min_ts = ts if min_ts is None else min(min_ts, ts)
        max_ts = max(max_ts, ts)

        if ev_type == "USER_INPUT":
            pending_calls.clear()
            snippet = _append_user_input(
                event, session_id=session_id, step_idx=step_idx, idx=idx, ts=ts, messages=messages, parts=parts,
            )
            if snippet and not first_user_snippet:
                first_user_snippet = snippet
        elif ev_type == "PLANNER_RESPONSE":
            pending_calls.clear()
            current_assistant_msg_id, last_model, in_tok, out_tok, cache_tok = _append_planner_response(
                event,
                session_id=session_id,
                step_idx=step_idx,
                idx=idx,
                ts=ts,
                last_model=last_model,
                messages=messages,
                parts=parts,
                pending_calls=pending_calls,
            )
            tokens_in += in_tok
            tokens_out += out_tok
            tokens_cache += cache_tok
        elif ev_type == "GENERIC" and pending_calls:
            _append_generic_tool_result(
                event,
                session_id=session_id,
                step_idx=step_idx,
                idx=idx,
                ts=ts,
                pending_calls=pending_calls,
                current_assistant_msg_id=current_assistant_msg_id,
                parts=parts,
            )

    if not messages:
        return None

    directory = summary.get("directory") or ""
    project_id = hashlib.sha256((directory or session_id).encode("utf-8")).hexdigest()[:16]
    title = summary.get("title") or first_user_snippet or f"Antigravity {surface} {conv_id[:8]}"
    parent_conv = summary.get("parent_id") or ""
    parent_id = f"agy_{surface}_{parent_conv}" if parent_conv else None
    metadata = json.dumps(
        {
            "harness": "antigravity",
            "surface": surface,
            "conversation_id": conv_id,
            "transcript_path": str(transcript_path),
        },
        ensure_ascii=False,
    )

    return {
        "session": (
            session_id,
            project_id,
            parent_id,
            conv_id[:12],
            directory,
            title,
            f"antigravity:{surface}",
            min_ts if min_ts is not None else fallback_ms,
            max_ts if max_ts > 0 else fallback_ms,
            summary.get("agent") or None,
            last_model or None,
            tokens_in,
            tokens_out,
            0,
            tokens_cache,
            metadata,
        ),
        "messages": messages,
        "parts": parts,
        "session_id": session_id,
    }


def _discover_antigravity_sources(roots: list[tuple[str, Path]]) -> list[tuple[str, Path, dict[str, dict[str, str]]]]:
    discovered: list[tuple[str, Path, dict[str, dict[str, str]]]] = []
    for surface, root in roots:
        brain_dir = root / "brain"
        if not brain_dir.is_dir():
            continue
        summaries = _load_antigravity_summaries(root)
        try:
            conv_dirs = sorted(brain_dir.iterdir())
        except OSError:
            continue
        for conv_dir in conv_dirs:
            if not conv_dir.is_dir() or conv_dir.is_symlink():
                continue
            transcript = conv_dir / ".system_generated" / "logs" / "transcript.jsonl"
            if transcript.is_file() and not transcript.is_symlink():
                discovered.append((surface, transcript, summaries))
    return discovered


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
    *,
    source_path: str,
    harness: str,
    mtime_ns: int,
    size_bytes: int,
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
            (source_path, harness, session_id, mtime_ns, size_bytes, now_ms),
        )
        conn.execute("COMMIT")
    except Exception:
        conn.execute("ROLLBACK")
        raise


def sync_external_sessions(
    *,
    out_db: Path | None = None,
    antigravity_roots: list[tuple[str, Path]] | None = None,
    full_rebuild: bool = False,
) -> dict[str, Any]:
    """Incrementally sync external harness transcripts into `external-sessions.db`."""
    db_path = out_db or default_external_db()
    roots = default_antigravity_roots() if antigravity_roots is None else antigravity_roots
    if full_rebuild and db_path.exists():
        db_path.unlink(missing_ok=True)

    sources = _discover_antigravity_sources(roots)
    if not sources and not db_path.exists():
        return {
            "db": str(db_path),
            "synced": 0,
            "skipped": 0,
            "empty": 0,
            "failed": 0,
            "total_sessions": 0,
        }

    conn = _init_mirror_db(db_path)
    synced = 0
    skipped = 0
    empty = 0
    failed = 0
    try:
        existing_state = {
            row[0]: (row[1], row[2])
            for row in conn.execute("SELECT source_path, mtime_ns, size_bytes FROM ingest_state").fetchall()
        }
        for surface, transcript_path, summaries in sources:
            src_key = str(transcript_path)
            try:
                st = transcript_path.stat()
            except OSError:
                failed += 1
                continue
            prev = existing_state.get(src_key)
            if not full_rebuild and prev == (st.st_mtime_ns, st.st_size):
                skipped += 1
                continue
            conv_id = transcript_path.parents[2].name
            try:
                projection = _parse_antigravity_transcript(
                    transcript_path,
                    surface=surface,
                    summary=summaries.get(conv_id) or {},
                )
                if projection is None:
                    empty += 1
                    continue
                _upsert_session_projection(
                    conn,
                    projection,
                    source_path=src_key,
                    harness=f"antigravity:{surface}",
                    mtime_ns=st.st_mtime_ns,
                    size_bytes=st.st_size,
                )
                synced += 1
            except (sqlite3.Error, OSError, ValueError) as exc:
                failed += 1
                print(f"[ingest-external] Warning: failed to ingest {transcript_path}: {exc}", file=sys.stderr)

        total_sessions = int(conn.execute("SELECT COUNT(*) FROM session").fetchone()[0])
    finally:
        conn.close()

    return {
        "db": str(db_path),
        "synced": synced,
        "skipped": skipped,
        "empty": empty,
        "failed": failed,
        "total_sessions": total_sessions,
    }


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
