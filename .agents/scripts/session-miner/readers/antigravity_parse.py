#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Antigravity ``transcript.jsonl`` parsing into a ``NormalizedSession`` (GH#42118)."""

from __future__ import annotations

import json
import re
from pathlib import Path
from typing import Any, Optional

from harness_schema import (
    STATUS_COMPLETED,
    STATUS_ERROR,
    EventClock,
    NormalizedMessage,
    NormalizedSession,
    NormalizedTextPart,
    NormalizedToolCall,
    canonicalize_tool_call,
)

_USER_REQUEST_RE = re.compile(r"<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", re.DOTALL)
_STRIP_BLOCKS_RE = re.compile(
    r"<ADDITIONAL_METADATA>.*?</ADDITIONAL_METADATA>"
    r"|<USER_SETTINGS_CHANGE>.*?</USER_SETTINGS_CHANGE>"
    r"|<SYSTEM_MESSAGE>.*?</SYSTEM_MESSAGE>",
    re.DOTALL,
)
_TOOL_RESULT_TEXT_LIMIT = 2000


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
        self.clock = EventClock(fallback_ms)
        self.messages: list[NormalizedMessage] = []
        self.pending: list[tuple[NormalizedMessage, str, dict[str, str]]] = []
        self.last_model = ""
        self.first_user_snippet = ""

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
        for call in raw_calls if isinstance(raw_calls, list) else []:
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
        ts = self.clock.tick(event.get("created_at"))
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
        time_created_ms=state.clock.created_ms,
        time_updated_ms=state.clock.updated_ms,
        messages=state.messages,
    )
