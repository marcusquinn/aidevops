#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Native Git resolution and canonical-repository probes."""

from __future__ import annotations

import math
import os
import subprocess
from pathlib import Path

from native_git import real_git
from canonical_git_scratch import is_plain_scratch

from canonical_git_management import (
    is_managed_root,
    is_registered_common_dir,
    linked_worktree_root,
)


# Probe results for ONE classification only (this process, cleared per argv).
# Never persisted: no files, env vars or cross-process sharing.
_PROBE_MEMO: dict[tuple[str, str, tuple[str, ...]], str] = {}

# GH#41305: one fixed 5 s attempt turned transient host load into a hard block
# of every non-read-only Git call. Retry once with a longer bounded budget; a
# second timeout still fails closed.
_PROBE_TIMEOUT_ENV = "AIDEVOPS_CANONICAL_GIT_PROBE_TIMEOUT"
_PROBE_TIMEOUT_DEFAULT = 5.0
_PROBE_TIMEOUT_MIN = 0.5
_PROBE_TIMEOUT_MAX = 30.0
_PROBE_RETRY_FACTOR = 4.0
# Global options whose value is the next argv element (diagnostics only).
_VALUED_GLOBAL_OPTIONS = frozenset({"-C", "-c", "--git-dir", "--work-tree", "--namespace"})


def reset_probe_memo() -> None:
    _PROBE_MEMO.clear()


def git_output(real_git_path: str, cwd: str, *args: str) -> str:
    key = (real_git_path, cwd, args)
    if key not in _PROBE_MEMO:
        _PROBE_MEMO[key] = _git_output_uncached(real_git_path, cwd, *args)
    return _PROBE_MEMO[key]


def _probe_timeouts() -> tuple[float, float]:
    """Return (first, retry) probe budgets in seconds."""
    #aidevops:trust-boundary: the override only resizes a bounded wait. Every
    # timeout still raises and blocks, so it can never turn a probe into an allow.
    raw = os.environ.get(_PROBE_TIMEOUT_ENV, "").strip()
    try:
        first = float(raw) if raw else _PROBE_TIMEOUT_DEFAULT
    except ValueError:
        first = _PROBE_TIMEOUT_DEFAULT
    if not math.isfinite(first):
        first = _PROBE_TIMEOUT_DEFAULT
    first = min(max(first, _PROBE_TIMEOUT_MIN), _PROBE_TIMEOUT_MAX)
    return first, first * _PROBE_RETRY_FACTOR


def _probe_label(cwd: str, args: tuple[str, ...]) -> str:
    """Name the probe subcommand and target directory for diagnostics."""
    target = cwd
    subcommand = "?"
    index = 0
    while index < len(args):
        value = args[index]
        if value in _VALUED_GLOBAL_OPTIONS:
            if value == "-C" and index + 1 < len(args):
                target = os.path.join(target, args[index + 1])
            index += 2
            continue
        if not value.startswith("-"):
            subcommand = value
            break
        index += 1
    return f"git {subcommand} in {target}"


def _run_probe(
    real_git_path: str, cwd: str, args: tuple[str, ...], timeout: float
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [real_git_path, *args],
        cwd=cwd,
        text=True,
        capture_output=True,
        timeout=timeout,
        check=False,
    )


def _git_output_uncached(real_git_path: str, cwd: str, *args: str) -> str:
    if not os.path.isdir(cwd):
        # Deleted/missing cwd: probe from "/" so absolute `git -C <path>` still
        # resolves; without -C, git finds no repository there (not canonical).
        cwd = "/"
    first, retry = _probe_timeouts()
    try:
        try:
            result = _run_probe(real_git_path, cwd, args, first)
        except subprocess.TimeoutExpired:
            result = _run_probe(real_git_path, cwd, args, retry)
    except subprocess.TimeoutExpired as error:
        # Keep the stable prefix: tests and log scans match on it.
        raise RuntimeError(
            "native Git repository probe timed out "
            f"({_probe_label(cwd, args)}; waited {first:g}s, then {retry:g}s)"
        ) from error
    except OSError as error:
        raise RuntimeError("native Git repository probe failed to start") from error
    return result.stdout.strip() if result.returncode == 0 else ""


def _has_worktree_override(git_prefix: list[str]) -> bool:
    return bool(
        os.environ.get("GIT_WORK_TREE")
        or "--work-tree" in git_prefix
        or any(value.startswith("--work-tree=") for value in git_prefix)
    )


def _probe_repository_paths(
    real_git_path: str, cwd: str, git_prefix: list[str]
) -> tuple[str, str, str]:
    """Return (git_dir, common_dir, toplevel); one spawn, individual fallback."""
    combined = git_output(
        real_git_path,
        cwd,
        *git_prefix,
        "rev-parse",
        "--path-format=absolute",
        "--git-dir",
        "--git-common-dir",
        "--show-toplevel",
    )
    lines = combined.split("\n") if combined else []
    if len(lines) == 3 and all(lines):
        return lines[0], lines[1], lines[2]
    # Bare repo, outside a work tree, or non-repository: keep per-flag results.
    values = [
        git_output(
            real_git_path,
            cwd,
            *git_prefix,
            "rev-parse",
            "--path-format=absolute",
            flag,
        )
        for flag in ("--git-dir", "--git-common-dir", "--show-toplevel")
    ]
    return values[0], values[1], values[2]


def is_canonical(real_git_path: str, cwd: str, git_prefix: list[str]) -> bool:
    if is_plain_scratch(cwd, git_prefix):
        return False
    git_dir, common_dir, repo_root = _probe_repository_paths(
        real_git_path, cwd, git_prefix
    )
    canonical_common_dir = os.path.realpath(common_dir) if common_dir else ""
    canonical_git_dir = os.path.realpath(git_dir) if git_dir else ""
    configured_worktree = git_output(
        real_git_path,
        cwd,
        *git_prefix,
        "config",
        "--path",
        "--get",
        "core.worktree",
    )
    if _has_worktree_override(git_prefix):
        pass
    elif configured_worktree:
        worktree_path = Path(configured_worktree).expanduser()
        if not worktree_path.is_absolute():
            worktree_path = Path(canonical_common_dir) / worktree_path
        repo_root = str(worktree_path.resolve())
    elif (
        canonical_git_dir == canonical_common_dir
        and os.path.basename(canonical_common_dir) == ".git"
    ):
        repo_root = os.path.dirname(canonical_common_dir)
    if not git_dir or not common_dir or not repo_root:
        return False
    if canonical_git_dir == canonical_common_dir:
        return is_managed_root(repo_root) or is_registered_common_dir(
            canonical_common_dir
        )
    linked_root = linked_worktree_root(canonical_git_dir)
    if linked_root and linked_root == Path(repo_root).resolve():
        return False
    return is_managed_root(repo_root)
