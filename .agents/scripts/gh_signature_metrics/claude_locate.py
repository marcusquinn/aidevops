# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Claude Code session file discovery."""

from __future__ import annotations

import os
import re
from pathlib import Path

from gh_signature_metrics.common import (
    RECENT_WINDOW_SECONDS,
    file_mtime_ms,
    is_regular_file,
    is_safe_id,
    strip_prefix,
)


def _projects_root() -> Path | None:
    override = os.environ.get("SESSION_MINER_CLAUDE_ROOT", "").strip()
    if override:
        root = Path(override).expanduser()
    else:
        cfg = os.environ.get("CLAUDE_CONFIG_DIR", "").strip()
        root = (Path(cfg).expanduser() if cfg else Path.home() / ".claude") / "projects"
    return root if root.is_dir() and not root.is_symlink() else None


def encode_claude_project_dir(path_str: str) -> str:
    return re.sub(r"[^A-Za-z0-9-]", "-", path_str)


def _iter_project_files(project_dir: Path, include_agents: bool = False) -> list[Path]:
    if not project_dir.is_dir() or project_dir.is_symlink():
        return []
    found: list[Path] = []
    try:
        with os.scandir(project_dir) as scan:
            for entry in scan:
                is_jsonl = entry.name.endswith(".jsonl") and entry.is_file(follow_symlinks=False)
                if is_jsonl and (include_agents or not entry.name.startswith("agent-")):
                    found.append(Path(entry.path))
    except OSError:
        return found
    return found


def _iter_project_dirs(root: Path) -> list[Path]:
    dirs: list[Path] = []
    try:
        with os.scandir(root) as scan:
            for entry in scan:
                if entry.is_dir(follow_symlinks=False):
                    dirs.append(Path(entry.path))
    except OSError:
        return dirs
    return dirs


def _locate_by_id(root: Path, sid: str) -> Path | None:
    if not is_safe_id(sid):
        return None
    target_name = f"{sid}.jsonl"
    for proj in _iter_project_dirs(root):
        for cand in (proj / target_name, proj / "subagents" / target_name):
            if is_regular_file(cand):
                return cand
    return None


def _newest_file(paths: list[Path], cutoff_ms: int = 0) -> Path | None:
    dated = [(file_mtime_ms(p), p) for p in paths]
    eligible = [pair for pair in dated if pair[0] >= cutoff_ms]
    return max(eligible, key=lambda pair: pair[0])[1] if eligible else None


def locate_claude(explicit_id: str, target_dirs: list[str], now_ms: int) -> Path | None:
    root = _projects_root()
    if root is None:
        return None
    raw_id = explicit_id or os.environ.get("CLAUDE_SESSION_ID", "")
    sid = strip_prefix(raw_id.strip(), ("claude_",))
    by_id = _locate_by_id(root, sid) if sid else None
    if by_id is not None:
        return by_id

    dir_files = [
        p for d in target_dirs for p in _iter_project_files(root / encode_claude_project_dir(d))
    ]
    by_dir = _newest_file(dir_files)
    if by_dir is not None:
        return by_dir

    cutoff_ms = now_ms - (RECENT_WINDOW_SECONDS * 1000)
    recent_files = [p for proj in _iter_project_dirs(root) for p in _iter_project_files(proj)]
    return _newest_file(recent_files, cutoff_ms=cutoff_ms)
