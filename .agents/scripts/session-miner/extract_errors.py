#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Error extraction helpers for session-miner."""

import re
import sys
from bisect import bisect_right
from collections import defaultdict
from typing import Any, Optional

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
from readers import as_session_stream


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


class ErrorCollector:
    """Accumulates tool-error sequences over a stream of normalized sessions."""

    needs = ReadOptions(include_text=True, include_tools=True)

    def __init__(
        self, limit: Optional[int] = None, repo_dir: Optional[str] = None,
        since_ms: Optional[int] = None,
    ) -> None:
        self.limit = limit
        self.repo_dir = repo_dir
        self.since_ms = since_ms
        self.records: list[dict] = []

    def feed(self, session: NormalizedSession) -> None:
        """Collect error records (with recovery and user response) from one session."""
        if not session_in_scope(session, self.repo_dir):
            return
        calls = session.tool_calls()
        user_index = None
        for position, call in enumerate(calls):
            if call.status != STATUS_ERROR or not newer_than(call.timestamp_ms, self.since_ms):
                continue
            if user_index is None:
                user_index = _user_response_index(session)
            error_text = call.error_text or ""
            tool_name = call.tool or "unknown"
            self.records.append({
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
            })

    def finish(self) -> list[dict]:
        """Return records newest first, honouring the per-category limit."""
        records = sorted(self.records, key=lambda record: record["timestamp"] or 0, reverse=True)
        if self.limit:
            records = records[: self.limit]
        print(f"  Found {len(records)} error sequences", file=sys.stderr)
        return records


def extract_errors(
    source: Any, limit: Optional[int] = None, repo_dir: Optional[str] = None,
    since_ms: Optional[int] = None,
) -> list[dict]:
    """Extract tool error sequences with surrounding context."""
    print("Extracting error sequences...", file=sys.stderr)
    collector = ErrorCollector(limit=limit, repo_dir=repo_dir, since_ms=since_ms)
    for session in as_session_stream(source, repo_dir, since_ms, collector.needs):
        collector.feed(session)
    return collector.finish()


class ErrorStatsCollector:
    """Accumulates aggregate error statistics over normalized sessions."""

    needs = ReadOptions(include_text=False, include_tools=True)

    def __init__(self, repo_dir: Optional[str] = None, since_ms: Optional[int] = None) -> None:
        self.repo_dir = repo_dir
        self.since_ms = since_ms
        self._tools: dict[str, list[int]] = {}
        self._categories: dict[str, int] = defaultdict(int)
        self._models: dict[str, int] = defaultdict(int)
        self._session_count = 0
        self._earliest: Optional[int] = None
        self._latest: Optional[int] = None

    def feed(self, session: NormalizedSession) -> None:
        """Fold one session's tool calls, assistant models and times into the totals."""
        if not session_in_scope(session, self.repo_dir):
            return
        for message in session.messages:
            if message.role == "assistant" and message.model_id and newer_than(message.timestamp_ms, self.since_ms):
                self._models[message.model_id] += 1
            for call in message.tool_calls:
                if not newer_than(call.timestamp_ms, self.since_ms):
                    continue
                is_error = call.status == STATUS_ERROR
                if is_error:
                    self._categories[classify_error(call.error_text or "")] += 1
                if call.tool:
                    counts = self._tools.setdefault(call.tool, [0, 0])
                    counts[0] += 1
                    counts[1] += 1 if is_error else 0
        if newer_than(session.time_updated_ms, self.since_ms):
            self._session_count += 1
            created = session.time_created_ms
            self._earliest = created if self._earliest is None else min(self._earliest, created)
            self._latest = created if self._latest is None else max(self._latest, created)

    def finish(self) -> dict:
        """Return the aggregate statistics dict consumed by chunking."""
        tool_items = sorted(self._tools.items(), key=lambda item: -item[1][0])
        models = sorted(self._models.items(), key=lambda item: -item[1])[:10]
        return {
            "tool_error_rates": {
                tool: {
                    "total": total,
                    "errors": errors,
                    "rate": round(errors / max(total, 1), 4),
                }
                for tool, (total, errors) in tool_items
            },
            "error_categories": dict(sorted(self._categories.items(), key=lambda item: -item[1])),
            "model_usage": dict(models),
            "sessions": {
                "total": self._session_count,
                "earliest": self._earliest,
                "latest": self._latest,
            },
        }


def extract_error_stats(
    source: Any, repo_dir: Optional[str] = None, since_ms: Optional[int] = None,
) -> dict:
    """Extract aggregate error statistics for the summary."""
    collector = ErrorStatsCollector(repo_dir=repo_dir, since_ms=since_ms)
    for session in as_session_stream(source, repo_dir, since_ms, collector.needs):
        collector.feed(session)
    return collector.finish()
