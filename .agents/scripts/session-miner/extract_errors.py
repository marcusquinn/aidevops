#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Error extraction helpers for session-miner."""

import re
import sys
from bisect import bisect_right
from typing import Any, Optional

from collector_base import Collector, run_collector
from extract_shared import sanitize_path, summarize_tool_input
from harness_schema import (
    STATUS_COMPLETED,
    STATUS_ERROR,
    NormalizedSession,
    NormalizedToolCall,
    ReadOptions,
    newer_than,
    session_in_scope,
)


ERROR_CATEGORIES = {
    "command_policy": re.compile(r"BLOCKED\s+by\s+shared\s+command\s+policy", re.IGNORECASE),
    "workdir_not_found": re.compile(r"NotFound:\s*FileSystem\.access\s*\(", re.IGNORECASE),
    "file_not_found": re.compile(r"(file not found|no such file|ENOENT)", re.IGNORECASE),
    "edit_stale_read": re.compile(r"modified since.*(last read|was read)", re.IGNORECASE),
    "edit_mismatch": re.compile(r"(oldString|could not find).*in (the )?file", re.IGNORECASE),
    "edit_multiple": re.compile(r"(multiple matches|found multiple)", re.IGNORECASE),
    "permission": re.compile(r"permission denied", re.IGNORECASE),
    "timeout": re.compile(r"(timeout|timed out)", re.IGNORECASE),
    "exit_code": re.compile(r"(exit code|exited with|ShellError)", re.IGNORECASE),
    "not_read_first": re.compile(r"must.*read.*before|without.*prior.*read", re.IGNORECASE),
}

_RECOVERY_WINDOW = 3


def classify_error(error_text: str) -> str:
    """Classify a tool error into a category."""
    if not error_text:
        return "unknown"

    for category, pattern in ERROR_CATEGORIES.items():
        if pattern.search(error_text):
            return category

    return "other"


def _find_recovery(calls: list[NormalizedToolCall], index: int) -> Optional[dict]:
    """Look at the next 3 tool calls; return recovery info if the same tool succeeded."""
    failed = calls[index]
    inspected = 0
    for next_call in calls[index + 1:]:
        if next_call.timestamp_ms <= failed.timestamp_ms:
            continue
        inspected += 1
        if next_call.tool == failed.tool and next_call.status == STATUS_COMPLETED:
            return {
                "tool": next_call.tool,
                "approach": summarize_tool_input(next_call.tool, next_call.tool_input),
            }
        if inspected >= _RECOVERY_WINDOW:
            break
    return None


def _user_response_index(session: NormalizedSession) -> tuple[list[int], list[str]]:
    """Return parallel (timestamps, first-text) lists for user messages with text."""
    timestamps: list[int] = []
    texts: list[str] = []
    for message in session.messages:
        if message.role != "user":
            continue
        parts = message.text_parts(include_synthetic=True)
        if parts:
            timestamps.append(message.timestamp_ms)
            texts.append(parts[0])
    return timestamps, texts


def _user_response_after(index: tuple[list[int], list[str]], after_ms: int) -> Optional[str]:
    """Return the first user text message after *after_ms*, or ``None``."""
    timestamps, texts = index
    position = bisect_right(timestamps, after_ms)
    if position >= len(texts):
        return None
    return texts[position][:500]


def _error_record(
    session: NormalizedSession, calls: list[NormalizedToolCall], position: int,
    user_index: tuple[list[int], list[str]],
) -> dict:
    """Build the error record for the failed call at *position* in *calls*."""
    call = calls[position]
    error_text = call.error_text or ""
    tool_name = call.tool or "unknown"
    return {
        "type": "error",
        "session_title": session.title or "",
        "session_dir": sanitize_path(session.directory or ""),
        "timestamp": call.timestamp_ms,
        "model": call.model_id or "unknown",
        "tool": tool_name,
        "error_category": classify_error(error_text),
        "error_text": error_text[:500],
        "tool_input_summary": summarize_tool_input(tool_name, call.tool_input),
        "recovery": _find_recovery(calls, position),
        "user_response": _user_response_after(user_index, call.timestamp_ms),
    }


class ErrorCollector(Collector):
    """Accumulates tool-error sequences over a stream of normalized sessions."""

    needs = ReadOptions(include_text=True, include_tools=True)
    label = "error sequences"
    newest_first = True

    def feed(self, session: NormalizedSession) -> None:
        """Collect error records (with recovery and user response) from one session."""
        if not session_in_scope(session, self.repo_dir):
            return
        calls = session.tool_calls()
        failed = [
            position for position, call in enumerate(calls)
            if call.status == STATUS_ERROR and newer_than(call.timestamp_ms, self.since_ms)
        ]
        if failed:
            user_index = _user_response_index(session)
            self.records.extend(_error_record(session, calls, position, user_index) for position in failed)


def extract_errors(
    source: Any, limit: Optional[int] = None, repo_dir: Optional[str] = None,
    since_ms: Optional[int] = None,
) -> list[dict]:
    """Extract tool error sequences with surrounding context."""
    print("Extracting error sequences...", file=sys.stderr)
    return run_collector(source, ErrorCollector(limit, repo_dir, since_ms), repo_dir, since_ms)
