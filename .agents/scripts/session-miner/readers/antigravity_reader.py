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
import re
import sqlite3
import sys
from pathlib import Path
from typing import Any, Iterator, Optional
from urllib.parse import unquote, urlparse

from harness_schema import (
    STATUS_COMPLETED,
    STATUS_ERROR,
    NormalizedMessage,
    NormalizedSession,
    NormalizedTextPart,
    NormalizedToolCall,
    ReadOptions,
    canonicalize_tool_call,
    directory_in_scope,
    parse_timestamp_ms,
)
from readers import (
    MTIME_PRUNE_SLACK_MS,
    PROBE_ABSENT,
    PROBE_CHANGED,
    PROBE_UNCHANGED,
    HarnessReader,
)

_USER_REQUEST_RE = re.compile(r"<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", re.DOTALL)
_STRIP_BLOCKS_RE = re.compile(
    r"<ADDITIONAL_METADATA>.*?</ADDITIONAL_METADATA>"
    r"|<USER_SETTINGS_CHANGE>.*?</USER_SETTINGS_CHANGE>"
    r"|<SYSTEM_MESSAGE>.*?</SYSTEM_MESSAGE>",
    re.DOTALL,
)
_TOOL_RESULT_TEXT_LIMIT = 2000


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


def clean_user_input(raw: Any) -> str:
    """Return the user's own request, dropping injected metadata blocks."""
    text = str(raw or "")
    match = _USER_REQUEST_RE.search(text)
    if match:
        return match.group(1).strip()
    return _STRIP_BLOCKS_RE.sub("", text).strip()


class _TranscriptState:
    """Accumulates one transcript's events into normalized messages."""

    def __init__(self, session_id: str, fallback_ms: int) -> None:
        self.session_id = session_id
        self.fallback_ms = fallback_ms
        self.messages: list[NormalizedMessage] = []
        self.pending: list[tuple[NormalizedMessage, str, dict[str, str]]] = []
        self.min_ts: Optional[int] = None
        self.max_ts = 0
        self.last_ts = 0
        self.last_model = ""
        self.first_user_snippet = ""

    def tick(self, event: dict[str, Any]) -> int:
        """Return a strictly increasing timestamp for *event* (same-second safe)."""
        ts = max(parse_timestamp_ms(event.get("created_at"), self.fallback_ms), self.last_ts + 1)
        self.last_ts = ts
        self.min_ts = ts if self.min_ts is None else min(self.min_ts, ts)
        self.max_ts = max(self.max_ts, ts)
        return ts

    def user_input(self, event: dict[str, Any], step_id: str, ts: int) -> None:
        self.pending.clear()
        text = clean_user_input(event.get("content"))
        if not text:
            return
        if not self.first_user_snippet:
            self.first_user_snippet = text.splitlines()[0][:80]
        self.messages.append(NormalizedMessage(
            message_id=f"{self.session_id}_m_{step_id}",
            role="user",
            timestamp_ms=ts,
            parts=[NormalizedTextPart(text=text, synthetic=False)],
        ))

    def planner_response(self, event: dict[str, Any], step_id: str, ts: int) -> None:
        self.pending.clear()
        self.last_model = str(event.get("model") or self.last_model or "antigravity")
        message = NormalizedMessage(
            message_id=f"{self.session_id}_m_{step_id}",
            role="assistant",
            timestamp_ms=ts,
            model_id=self.last_model,
        )
        response_text = str(event.get("content") or event.get("response") or "").strip()
        if response_text:
            message.parts.append(NormalizedTextPart(text=response_text))
        self.messages.append(message)
        raw_calls = event.get("tool_calls")
        if isinstance(raw_calls, list):
            for call in raw_calls:
                if isinstance(call, dict):
                    tool, tool_input = canonicalize_tool_call(call.get("name"), call.get("args"))
                    self.pending.append((message, tool, tool_input))

    def tool_result(self, event: dict[str, Any], step_id: str, ts: int) -> None:
        message, tool, tool_input = self.pending.pop(0)
        error_text = str(event.get("error") or "").strip()
        is_error = str(event.get("status") or "").upper() == "ERROR" or bool(error_text)
        message.tool_calls.append(NormalizedToolCall(
            tool=tool,
            tool_input=tool_input,
            status=STATUS_ERROR if is_error else STATUS_COMPLETED,
            error_text=(error_text or str(event.get("content") or "tool error"))[:_TOOL_RESULT_TEXT_LIMIT]
            if is_error else "",
            timestamp_ms=ts,
            message_id=message.message_id,
            call_id=f"{message.message_id}_t_{step_id}",
            model_id=message.model_id,
        ))

    def dispatch(self, event: dict[str, Any], index: int) -> None:
        event_type = str(event.get("type") or "")
        step_id = f"{event.get('step_index', index)}_{index}"
        ts = self.tick(event)
        if event_type == "USER_INPUT":
            self.user_input(event, step_id, ts)
        elif event_type == "PLANNER_RESPONSE":
            self.planner_response(event, step_id, ts)
        elif event_type == "GENERIC" and self.pending:
            self.tool_result(event, step_id, ts)


def parse_transcript(
    transcript_path: Path, surface: str, summary: Optional[dict[str, str]] = None,
) -> Optional[NormalizedSession]:
    """Parse one ``transcript.jsonl`` into a session (``None`` if it has no turns)."""
    summary = summary or {}
    conv_id = transcript_path.parents[2].name
    try:
        fallback_ms = int(transcript_path.stat().st_mtime * 1000)
        handle = transcript_path.open("r", encoding="utf-8", errors="replace")
    except OSError:
        return None
    state = _TranscriptState(f"agy_{surface}_{conv_id}", fallback_ms)
    with handle:
        for index, raw_line in enumerate(handle):
            if not raw_line.strip():
                continue
            try:
                event = json.loads(raw_line)
            except ValueError:
                continue  # corrupt lines are skipped, never fatal
            if isinstance(event, dict):
                state.dispatch(event, index)
    if not state.messages:
        return None
    return NormalizedSession(
        harness="antigravity",
        session_id=state.session_id,
        directory=summary.get("directory") or "",
        title=summary.get("title") or state.first_user_snippet or f"Antigravity {surface} {conv_id[:8]}",
        time_created_ms=state.min_ts if state.min_ts is not None else fallback_ms,
        time_updated_ms=state.max_ts if state.max_ts > 0 else fallback_ms,
        messages=state.messages,
    )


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
