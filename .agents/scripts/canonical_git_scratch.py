#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""GH#41415: classify plain scratch repositories by path, without spawning git."""

from __future__ import annotations

import os
import tempfile
from pathlib import Path

from canonical_git_management import _registered_roots

_REDIRECT_ENV = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_CONFIG_COUNT",
    "GIT_CONFIG_PARAMETERS",
    "GIT_CONFIG_GLOBAL",
    "GIT_CONFIG_SYSTEM",
)
_REDIRECT_CONFIG_KEYS = ("worktree", "include", "commondir")


def _scratch_target(cwd: str, git_prefix: list[str]) -> Path | None:
    """Resolve the target dir when the prefix has only `-C <path>` options."""
    target = cwd
    pairs = list(zip(git_prefix[0::2], git_prefix[1::2]))
    if len(git_prefix) % 2 or any(flag != "-C" for flag, _ in pairs):
        return None
    for _, value in pairs:
        target = os.path.join(target, value)
    try:
        resolved = Path(target).expanduser().resolve()
    except (OSError, RuntimeError, ValueError):
        return None
    return resolved if resolved.is_dir() else None


def _temp_roots() -> list[Path]:
    names = (
        tempfile.gettempdir(),
        os.environ.get("TMPDIR", ""),
        os.environ.get("AIDEVOPS_TEMP_DIR", ""),
    )
    roots: list[Path] = []
    for name in filter(None, names):
        try:
            roots.append(Path(name).expanduser().resolve())
        except (OSError, RuntimeError, ValueError):
            continue
    return roots


def _self_contained_git_dir(dot_git: Path) -> bool:
    """A real `.git` directory whose config redirects nothing."""
    if dot_git.is_symlink() or not dot_git.is_dir():
        return False  # a gitdir file may point at a canonical repo
    try:
        config = (dot_git / "config").read_text(encoding="utf-8").lower()
    except (OSError, ValueError):
        return False
    return not any(key in config for key in _REDIRECT_CONFIG_KEYS)


def _plain_scratch_repo(target: Path, temp_root: Path) -> bool:
    """Whether target sits in a self-contained `.git` dir below temp_root."""
    for directory in (target, *target.parents):
        if directory == temp_root or not directory.is_relative_to(temp_root):
            return False
        dot_git = directory / ".git"
        if dot_git.is_symlink() or dot_git.exists():
            return _self_contained_git_dir(dot_git)
    return False


def is_plain_scratch(cwd: str, git_prefix: list[str]) -> bool:
    """Whether the Git target is a plain scratch repo that is not canonical.

    #aidevops:trust-boundary: only a plain `.git` directory below an isolated
    temp root, outside every registered root, with no redirecting env or config.
    Anything else falls through to the native probe, which still fails closed.
    """
    target = None if any(os.environ.get(n) for n in _REDIRECT_ENV) else _scratch_target(cwd, git_prefix)
    if target is None:
        return False
    overlaps_registered = any(
        target == root or target.is_relative_to(root) or root.is_relative_to(target)
        for root in _registered_roots()
    )
    return not overlaps_registered and any(
        _plain_scratch_repo(target, root) for root in _temp_roots()
    )
