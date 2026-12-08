#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Aggregate error statistics for session-miner (tool error rates, models, sessions)."""

from collections import defaultdict
from typing import Any, Optional

from collector_base import run_collector
from extract_errors import classify_error
from harness_schema import (
    STATUS_ERROR,
    NormalizedSession,
    NormalizedToolCall,
    ReadOptions,
    newer_than,
    session_in_scope,
)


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

    def _count_call(self, call: NormalizedToolCall) -> None:
        """Fold one tool call into the per-tool and per-category totals."""
        is_error = call.status == STATUS_ERROR
        if is_error:
            self._categories[classify_error(call.error_text or "")] += 1
        if call.tool:
            counts = self._tools.setdefault(call.tool, [0, 0])
            counts[0] += 1
            counts[1] += int(is_error)

    def _count_session(self, session: NormalizedSession) -> None:
        """Fold one session's window into the session count and time range."""
        created = session.time_created_ms
        self._session_count += 1
        self._earliest = created if self._earliest is None else min(self._earliest, created)
        self._latest = created if self._latest is None else max(self._latest, created)

    def feed(self, session: NormalizedSession) -> None:
        """Fold one session's tool calls, assistant models and times into the totals."""
        if not session_in_scope(session, self.repo_dir):
            return
        for message in session.messages:
            if message.role == "assistant" and message.model_id and newer_than(message.timestamp_ms, self.since_ms):
                self._models[message.model_id] += 1
            for call in message.tool_calls:
                if newer_than(call.timestamp_ms, self.since_ms):
                    self._count_call(call)
        if newer_than(session.time_updated_ms, self.since_ms):
            self._count_session(session)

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
    return run_collector(source, ErrorStatsCollector(repo_dir, since_ms), repo_dir, since_ms)
