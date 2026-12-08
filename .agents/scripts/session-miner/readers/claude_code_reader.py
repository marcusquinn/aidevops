#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Claude Code reader: JSONL transcripts under ``~/.claude/projects``.

One ``<projects>/<encoded-project-dir>/<session-id>.jsonl`` file per session. User
and assistant records carry ``message.content`` blocks; ``tool_use`` blocks in an
assistant record are paired with the ``tool_result`` block of a later user record
by id (the same pairing ``session_output_transcript.py`` uses). Files are only
ever opened read-only and unparseable lines are skipped.
"""

from __future__ import annotations

import os
from pathlib import Path
from typing import Iterator, Optional

from harness_schema import NormalizedSession, ReadOptions, directory_in_scope
from readers import (
    MTIME_PRUNE_SLACK_MS,
    PROBE_ABSENT,
    PROBE_CHANGED,
    PROBE_UNCHANGED,
    HarnessReader,
)
from readers.claude_code_parse import parse_session_file as parse_session_file


def default_root() -> Path:
    """Return the Claude Code projects root, honouring ``SESSION_MINER_CLAUDE_ROOT``."""
    override = os.environ.get("SESSION_MINER_CLAUDE_ROOT", "").strip()
    return Path(override).expanduser() if override else Path.home() / ".claude" / "projects"


def discover_session_files(root: Path) -> list[Path]:
    """Return ``<root>/<project>/<session>.jsonl`` files (symlinks are skipped)."""
    files: list[Path] = []
    try:
        with os.scandir(root) as scan:
            project_dirs = sorted(
                (entry.path for entry in scan if entry.is_dir(follow_symlinks=False)),
            )
    except OSError:
        return files
    for project in project_dirs:
        try:
            with os.scandir(project) as scan:
                names = sorted(
                    entry.path for entry in scan
                    if entry.name.endswith(".jsonl") and entry.is_file(follow_symlinks=False)
                )
        except OSError:
            continue
        files.extend(Path(name) for name in names)
    return files


class ClaudeCodeReader(HarnessReader):
    """Reader for the Claude Code projects directory (a *source* is that directory)."""

    name = "claude-code"

    def default_sources(self) -> list[Path]:
        root = default_root()
        return [root] if root.is_dir() else []

    def probe(self, source: Path, since_ms: Optional[int]) -> str:
        if not source.is_dir():
            return PROBE_ABSENT
        if since_ms is None:
            return PROBE_CHANGED
        for session in self.iter_sessions(source, since_ms=since_ms):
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
        for path in discover_session_files(source):
            try:
                mtime_ms = int(path.stat().st_mtime * 1000)
            except OSError:
                continue
            if since_ms is not None and mtime_ms < since_ms - MTIME_PRUNE_SLACK_MS:
                continue
            session = parse_session_file(path)
            if session is not None and directory_in_scope(session.directory, repo_dir):
                yield session
