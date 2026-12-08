#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Shared base for session-miner collectors that consume normalized sessions (GH#42118)."""

from __future__ import annotations

import sys
from typing import Any, Optional

from harness_schema import NormalizedSession, ReadOptions
from readers import as_session_stream


class Collector:
    """Base collector: ``feed`` each session, then ``finish`` for the records.

    Subclasses set ``needs`` (what a reader must load), ``label`` (used in the
    progress line) and ``newest_first`` (record ordering), and implement ``feed``.
    """

    needs = ReadOptions()
    label = "records"
    banner = "Extracting records..."
    newest_first = False

    @classmethod
    def extract(
        cls, source: Any, limit: Optional[int] = None, repo_dir: Optional[str] = None,
        since_ms: Optional[int] = None,
    ) -> list[dict]:
        """Stream *source* (sessions or an OpenCode connection) through a new collector."""
        print(cls.banner, file=sys.stderr)
        return run_collector(source, cls(limit, repo_dir, since_ms), repo_dir, since_ms)

    def __init__(
        self, limit: Optional[int] = None, repo_dir: Optional[str] = None,
        since_ms: Optional[int] = None,
    ) -> None:
        self.limit = limit
        self.repo_dir = repo_dir
        self.since_ms = since_ms
        self.records: list[dict] = []

    def feed(self, session: NormalizedSession) -> None:
        """Fold one normalized session into the collector."""
        raise NotImplementedError

    def finish(self) -> list[dict]:
        """Return the records in time order, honouring the per-category limit."""
        records = sorted(
            self.records, key=lambda record: record["timestamp"] or 0, reverse=self.newest_first,
        )
        if self.limit:
            records = records[: self.limit]
        print(f"  Found {len(records)} {self.label}", file=sys.stderr)
        return records


def run_collector(
    source: Any, collector: Any, repo_dir: Optional[str] = None, since_ms: Optional[int] = None,
) -> Any:
    """Stream *source* (sessions or an OpenCode connection) through *collector*."""
    for session in as_session_stream(source, repo_dir, since_ms, collector.needs):
        collector.feed(session)
    return collector.finish()
