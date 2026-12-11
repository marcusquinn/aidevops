# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Codex CLI rollout file discovery."""

from __future__ import annotations

import os
from pathlib import Path

from gh_signature_metrics.common import (
    RECENT_WINDOW_SECONDS,
    file_mtime_ms,
    is_regular_file,
    iter_jsonl,
    norm_dir,
    strip_prefix,
)


def _sessions_root() -> Path | None:
    codex_home = os.environ.get("CODEX_HOME", "").strip()
    root = (Path(codex_home).expanduser() if codex_home else Path.home() / ".codex") / "sessions"
    return root if root.is_dir() and not root.is_symlink() else None


def _iter_rollouts(root: Path) -> list[Path]:
    found: list[Path] = []
    for dirpath, _dirnames, filenames in os.walk(root, followlinks=False):
        for name in filenames:
            if name.endswith(".jsonl"):
                p = Path(dirpath) / name
                if is_regular_file(p):
                    found.append(p)
    found.sort(key=file_mtime_ms, reverse=True)
    return found


def _meta_cwd(path: Path) -> str:
    for idx, record in enumerate(iter_jsonl(path)):
        if idx > 12:
            break
        pl = record.get("payload")
        if isinstance(pl, dict) and pl.get("cwd"):
            return norm_dir(str(pl["cwd"])).rstrip("/")
    return ""


def _find_rollout(rollouts: list[Path], tid: str, target_dirs: list[str], now_ms: int) -> Path | None:
    if tid:
        matched = next((p for p in rollouts if tid in p.name), None)
        if matched is not None:
            return matched
    target_set = set(target_dirs)
    if target_set:
        by_cwd = next((p for p in rollouts[:40] if _meta_cwd(p) in target_set), None)
        if by_cwd is not None:
            return by_cwd
    cutoff_ms = now_ms - (RECENT_WINDOW_SECONDS * 1000)
    return rollouts[0] if file_mtime_ms(rollouts[0]) >= cutoff_ms else None


def locate_codex(explicit_id: str, target_dirs: list[str], now_ms: int) -> Path | None:
    root = _sessions_root()
    rollouts = _iter_rollouts(root) if root is not None else []
    if not rollouts:
        return None
    raw_id = explicit_id or os.environ.get("CODEX_THREAD_ID", "")
    tid = strip_prefix(raw_id.strip(), ("codex_",))
    return _find_rollout(rollouts, tid, target_dirs, now_ms)
