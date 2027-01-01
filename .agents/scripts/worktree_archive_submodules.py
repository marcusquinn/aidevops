#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Validate Git submodule (160000 gitlink) entries for Git-only archives (GH#43957).

A gitlink whose submodule holds nothing a Git-only archive or WIP ref would lose
is representable: the gitlink OID itself is recorded in the index and in
`--submodule=short` diffs. A gitlink is accepted only after proving it is either:
  1. uninitialized on disk (absent, or an empty non-symlink directory), or
  2. initialized at the exact commit recorded in the index, with a clean tree
     (no modified, staged, or untracked files), no unfinished operations/locks,
     no stashes, and every local commit/branch/tag reachable from a remote.

Any other state, stray files inside an uninitialized submodule directory,
nested dirty submodules, or orphaned `<admin>/modules` directories fail closed
with a namespaced `git_admin:submodule_*` code.
"""

import os
from pathlib import Path
import subprocess  # nosec B404 -- exception types only; Git runs through worktree_archive_git.git

from worktree_archive_git import git
from worktree_archive_submodule_paths import (
    UNREADABLE, module_roots, open_gitlink_dir, resolve_submodule_gitdir,
)

MAX_NESTING_DEPTH = 16
ORPHAN_MODULE = "git_admin:submodule_orphan_module"
UNPUBLISHED = "git_admin:submodule_unpublished_commits"
UNFINISHED_OPS = (
    "index.lock", "locked", "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD",
    "REBASE_HEAD", "rebase-merge", "rebase-apply", "sequencer", "BISECT_LOG",
    "SQUASH_MSG",
)


def _git_checked(sub_path, *args):
    """Run Git in `sub_path` and map command failures to `UNREADABLE`."""
    try:
        return git(sub_path, *args)
    except subprocess.CalledProcessError:
        raise ValueError(UNREADABLE) from None


def _check_submodule_operations(sub_gitdir):
    """Refuse locks, unfinished operations, or nested linked worktrees in a submodule."""
    worktrees = sub_gitdir / "worktrees"
    has_worktree = os.path.lexists(worktrees) and (
        worktrees.is_symlink() or not worktrees.is_dir() or any(worktrees.iterdir())
    )
    if has_worktree or any(os.path.lexists(sub_gitdir / name) for name in UNFINISHED_OPS):
        raise ValueError("git_admin:submodule_unfinished_operation")


def _check_submodule_head(sub_path, expected_oid):
    """Require the checked-out submodule HEAD to match the recorded gitlink OID."""
    if _git_checked(sub_path, "rev-parse", "--verify", "HEAD").strip() != expected_oid:
        raise ValueError("git_admin:submodule_commit_mismatch")


def _check_submodule_state(sub_path):
    """Require clean working tree, no stashes, and published local history."""
    status_raw = _git_checked(
        sub_path, "status", "--porcelain", "-z",
        "--untracked-files=all", "--ignore-submodules=none",
    )
    if status_raw:
        entries = [entry for entry in status_raw.split(b"\0") if entry]
        if all(entry.startswith(b"?? ") for entry in entries):
            raise ValueError("git_admin:submodule_untracked")
        raise ValueError("git_admin:submodule_dirty")
    has_stash = bool(_git_checked(sub_path, "for-each-ref", "--count=1", "refs/stash").strip())
    has_remote = bool(_git_checked(sub_path, "for-each-ref", "--count=1", "refs/remotes/").strip())
    unpushed = _git_checked(
        sub_path, "rev-list", "--count", "--branches", "--tags", "HEAD", "--not", "--remotes",
    ).strip()
    if has_stash or not has_remote or unpushed != b"0":
        raise ValueError(UNPUBLISHED)


def _nested_gitlinks(sub_path):
    """Return nested `(path_bytes, oid_bytes)` gitlink entries inside a submodule."""
    rows = [
        (metadata.split(), path)
        for entry in _git_checked(sub_path, "ls-files", "--stage", "-z").split(b"\0")
        if entry
        for metadata, path in (entry.split(b"\t", 1),)
    ]
    if any(stage != b"0" for (_, _, stage), _ in rows):
        raise ValueError("git_admin:submodule_dirty")
    return [(path, oid) for (mode, oid, _), path in rows if mode == b"160000"]


def _validate_one(root, raw_path, expected_oid, context):
    """Validate one gitlink and recurse into any nested submodules."""
    allowed_roots, validated_gitdirs, depth = context
    if depth > MAX_NESTING_DEPTH:
        raise ValueError(UNREADABLE)
    opened = open_gitlink_dir(root, raw_path)
    if opened is None:
        return
    sub_path, entries = opened
    if ".git" not in entries:
        if entries:
            raise ValueError("git_admin:submodule_uninitialized_nonempty")
        return
    sub_gitdir = resolve_submodule_gitdir(sub_path, allowed_roots)
    _check_submodule_operations(sub_gitdir)
    _check_submodule_head(sub_path, expected_oid)
    validated_gitdirs.add(sub_gitdir)
    child_context = (module_roots(sub_gitdir), validated_gitdirs, depth + 1)
    for nested_path, nested_oid in _nested_gitlinks(sub_path):
        _validate_one(sub_path, nested_path, nested_oid, child_context)
    _check_submodule_state(sub_path)


def _module_ancestors(modules_root, validated_gitdirs):
    """Return parent directories between `modules_root` and validated gitdirs."""
    ancestors = set()
    for gitdir in validated_gitdirs:
        if not gitdir.is_relative_to(modules_root):
            continue
        current = gitdir.parent
        while current != modules_root and current.is_relative_to(modules_root):
            ancestors.add(current)
            current = current.parent
    return ancestors


def _check_modules_entry(entry, ancestors, validated_gitdirs):
    """Verify one entry inside a `modules/` directory."""
    if entry.is_symlink() or not entry.is_dir():
        raise ValueError(ORPHAN_MODULE)
    resolved = entry.resolve(strict=True)
    if resolved in validated_gitdirs:
        nested_modules = entry / "modules"
        if not os.path.lexists(nested_modules):
            return
        if nested_modules.is_symlink() or not nested_modules.is_dir():
            raise ValueError(ORPHAN_MODULE)
        _walk_modules_tree(nested_modules.resolve(strict=True), validated_gitdirs)
        return
    if resolved not in ancestors:
        raise ValueError(ORPHAN_MODULE)
    for child in sorted(entry.iterdir()):
        _check_modules_entry(child, ancestors, validated_gitdirs)


def _walk_modules_tree(modules_root, validated_gitdirs):
    """Ensure every entry under `modules_root` belongs to a validated clean submodule."""
    ancestors = _module_ancestors(modules_root, validated_gitdirs)
    for entry in sorted(modules_root.iterdir()):
        _check_modules_entry(entry, ancestors, validated_gitdirs)


def validate_submodules(root, admin, common, gitlinks):
    """Validate every `160000` gitlink and account for linked `<admin>/modules`.

    Returns True only when `<admin>/modules` exists as a real directory and
    every gitdir beneath it was accounted for by a validated clean submodule.
    """
    validated_gitdirs = set()
    context = (module_roots(admin, common), validated_gitdirs, 0)
    for raw_path, expected_oid in gitlinks:
        _validate_one(root, raw_path, expected_oid, context)
    modules_dir = Path(admin) / "modules"
    if not os.path.lexists(modules_dir) or modules_dir.is_symlink() or not modules_dir.is_dir():
        return False
    _walk_modules_tree(modules_dir.resolve(strict=True), validated_gitdirs)
    return True
