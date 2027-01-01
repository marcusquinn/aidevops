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
import stat
import subprocess  # nosec B404 -- exception types only; Git runs through worktree_archive_git.git

from worktree_archive_git import git

MAX_NESTING_DEPTH = 16
UNFINISHED_OPS = (
    "index.lock", "locked", "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD",
    "REBASE_HEAD", "rebase-merge", "rebase-apply", "sequencer", "BISECT_LOG",
    "SQUASH_MSG",
)


def _split_safe_path(raw_path):
    """Return validated relative path components or fail closed."""
    if not raw_path or b"\0" in raw_path:
        raise ValueError("git_admin:submodule_unsafe_path")
    parts = tuple(os.fsdecode(raw_path).split("/"))
    if (not parts or os.fsdecode(raw_path).startswith("/")
            or any(part in ("", ".", "..") or part.lower() == ".git" for part in parts)):
        raise ValueError("git_admin:submodule_unsafe_path")
    return parts


def _open_gitlink_dir(root, raw_path):
    """Open a gitlink path without following symlinks; None when absent on disk."""
    parts = _split_safe_path(raw_path)
    descriptor = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        for name in parts[:-1]:
            try:
                child = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=descriptor)
            except FileNotFoundError:
                return None
            except OSError:
                raise ValueError("git_admin:submodule_unsafe_path") from None
            os.close(descriptor)
            descriptor = child
        leaf = parts[-1]
        try:
            observed = os.stat(leaf, dir_fd=descriptor, follow_symlinks=False)
        except FileNotFoundError:
            return None
        if not stat.S_ISDIR(observed.st_mode):
            raise ValueError("git_admin:submodule_unsafe_path")
        leaf_fd = os.open(leaf, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=descriptor)
        try:
            entries = os.listdir(leaf_fd)
        finally:
            os.close(leaf_fd)
        return root.joinpath(*parts), entries
    except ValueError:
        raise
    except OSError:
        raise ValueError("git_admin:submodule_unreadable") from None
    finally:
        os.close(descriptor)


def _read_gitdir_pointer(sub_path, dot_git):
    """Parse a submodule `.git` file and return its resolved gitdir Path."""
    try:
        fd = os.open(dot_git, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as stream:
            data = stream.read(65537)
    except OSError:
        raise ValueError("git_admin:submodule_unreadable") from None
    if len(data) > 65536 or not data.startswith(b"gitdir:"):
        raise ValueError("git_admin:submodule_unreadable")
    first, _, rest = data.partition(b"\n")
    if rest.strip():
        raise ValueError("git_admin:submodule_unreadable")
    target = first[len(b"gitdir:"):].strip()
    if not target or b"\0" in target:
        raise ValueError("git_admin:submodule_unreadable")
    raw_target = Path(os.fsdecode(target))
    candidate = raw_target if raw_target.is_absolute() else (sub_path / raw_target)
    try:
        return candidate.resolve(strict=True)
    except OSError:
        raise ValueError("git_admin:submodule_unreadable") from None


def _resolve_submodule_gitdir(sub_path, allowed_roots):
    """Resolve and verify a submodule's Git dir without trusting symlink escapes."""
    dot_git = sub_path / ".git"
    try:
        info = dot_git.lstat()
    except OSError:
        raise ValueError("git_admin:submodule_unreadable") from None
    if stat.S_ISLNK(info.st_mode):
        raise ValueError("git_admin:submodule_unsafe_path")
    if stat.S_ISDIR(info.st_mode):
        candidate = dot_git.resolve(strict=True)
    elif stat.S_ISREG(info.st_mode):
        candidate = _read_gitdir_pointer(sub_path, dot_git)
        if not candidate.is_dir() or not any(candidate.is_relative_to(base) for base in allowed_roots):
            raise ValueError("git_admin:submodule_unreadable")
    else:
        raise ValueError("git_admin:submodule_unsafe_path")
    try:
        lines = git(sub_path, "rev-parse", "--absolute-git-dir", "--show-toplevel").rstrip(b"\n").split(b"\n")
    except subprocess.CalledProcessError:
        raise ValueError("git_admin:submodule_unreadable") from None
    if len(lines) != 2:
        raise ValueError("git_admin:submodule_unreadable")
    resolved_git = Path(os.fsdecode(lines[0])).resolve(strict=True)
    resolved_top = Path(os.fsdecode(lines[1])).resolve(strict=True)
    if resolved_git != candidate or resolved_top != sub_path.resolve(strict=True):
        raise ValueError("git_admin:submodule_unreadable")
    return candidate


def _check_submodule_operations(sub_gitdir):
    """Refuse locks, unfinished operations, or nested linked worktrees in a submodule."""
    if any(os.path.lexists(sub_gitdir / name) for name in UNFINISHED_OPS):
        raise ValueError("git_admin:submodule_unfinished_operation")
    worktrees = sub_gitdir / "worktrees"
    if os.path.lexists(worktrees):
        if worktrees.is_symlink() or not worktrees.is_dir() or any(worktrees.iterdir()):
            raise ValueError("git_admin:submodule_unfinished_operation")


def _classify_status_dirt(status_raw):
    """Distinguish untracked-only submodule dirt from tracked/staged/nested dirt."""
    entries = [entry for entry in status_raw.split(b"\0") if entry]
    if entries and all(entry.startswith(b"?? ") for entry in entries):
        raise ValueError("git_admin:submodule_untracked")
    raise ValueError("git_admin:submodule_dirty")


def _check_submodule_head(sub_path, expected_oid):
    """Require the checked-out submodule HEAD to match the recorded gitlink OID."""
    try:
        head = git(sub_path, "rev-parse", "--verify", "HEAD").strip()
    except subprocess.CalledProcessError:
        raise ValueError("git_admin:submodule_unreadable") from None
    if head != expected_oid:
        raise ValueError("git_admin:submodule_commit_mismatch")


def _check_submodule_state(sub_path):
    """Require clean working tree, no stashes, and published local history."""
    try:
        status_raw = git(
            sub_path, "status", "--porcelain", "-z",
            "--untracked-files=all", "--ignore-submodules=none",
        )
    except subprocess.CalledProcessError:
        raise ValueError("git_admin:submodule_unreadable") from None
    if status_raw:
        _classify_status_dirt(status_raw)
    try:
        if git(sub_path, "for-each-ref", "--count=1", "refs/stash").strip():
            raise ValueError("git_admin:submodule_unpublished_commits")
        if not git(sub_path, "for-each-ref", "--count=1", "refs/remotes/").strip():
            raise ValueError("git_admin:submodule_unpublished_commits")
        unpushed = git(
            sub_path, "rev-list", "--count", "--branches", "--tags", "HEAD", "--not", "--remotes",
        ).strip()
    except subprocess.CalledProcessError:
        raise ValueError("git_admin:submodule_unreadable") from None
    if unpushed != b"0":
        raise ValueError("git_admin:submodule_unpublished_commits")


def _nested_gitlinks(sub_path):
    """Return nested `(path_bytes, oid_bytes)` gitlink entries inside a submodule."""
    try:
        listing = git(sub_path, "ls-files", "--stage", "-z")
    except subprocess.CalledProcessError:
        raise ValueError("git_admin:submodule_unreadable") from None
    found = []
    for entry in listing.split(b"\0"):
        if not entry:
            continue
        metadata, path = entry.split(b"\t", 1)
        mode, oid, stage = metadata.split()
        if stage != b"0":
            raise ValueError("git_admin:submodule_dirty")
        if mode == b"160000":
            found.append((path, oid))
    return found


def _module_roots(*dirs):
    """Return existing resolved `modules/` directories for allowed gitdir checks."""
    roots = []
    for base in dirs:
        modules = Path(base) / "modules"
        if os.path.lexists(modules) and not modules.is_symlink() and modules.is_dir():
            roots.append(modules.resolve(strict=True))
    return roots


def _validate_one(root, raw_path, expected_oid, context):
    """Validate one gitlink and recurse into any nested submodules."""
    allowed_roots, validated_gitdirs, depth = context
    if depth > MAX_NESTING_DEPTH:
        raise ValueError("git_admin:submodule_unreadable")
    opened = _open_gitlink_dir(root, raw_path)
    if opened is None:
        return
    sub_path, entries = opened
    if ".git" not in entries:
        if entries:
            raise ValueError("git_admin:submodule_uninitialized_nonempty")
        return
    sub_gitdir = _resolve_submodule_gitdir(sub_path, allowed_roots)
    _check_submodule_operations(sub_gitdir)
    _check_submodule_head(sub_path, expected_oid)
    validated_gitdirs.add(sub_gitdir)
    nested = _nested_gitlinks(sub_path)
    if nested:
        child_roots = _module_roots(sub_gitdir)
        child_context = (child_roots, validated_gitdirs, depth + 1)
        for nested_path, nested_oid in nested:
            _validate_one(sub_path, nested_path, nested_oid, child_context)
    _check_submodule_state(sub_path)


def _walk_modules_tree(modules_root, validated_gitdirs):
    """Ensure every entry under `modules_root` belongs to a validated clean submodule."""
    ancestors = set()
    for gitdir in validated_gitdirs:
        if gitdir.is_relative_to(modules_root):
            current = gitdir.parent
            while current != modules_root and current.is_relative_to(modules_root):
                ancestors.add(current)
                current = current.parent

    def check_dir(directory):
        for entry in sorted(directory.iterdir()):
            if entry.is_symlink() or not entry.is_dir():
                raise ValueError("git_admin:submodule_orphan_module")
            resolved = entry.resolve(strict=True)
            if resolved in validated_gitdirs:
                nested_modules = entry / "modules"
                if os.path.lexists(nested_modules):
                    if nested_modules.is_symlink() or not nested_modules.is_dir():
                        raise ValueError("git_admin:submodule_orphan_module")
                    _walk_modules_tree(nested_modules.resolve(strict=True), validated_gitdirs)
            elif resolved in ancestors:
                check_dir(entry)
            else:
                raise ValueError("git_admin:submodule_orphan_module")

    check_dir(modules_root)


def validate_submodules(root, admin, common, gitlinks):
    """Validate every `160000` gitlink and account for linked `<admin>/modules`.

    Returns True only when `<admin>/modules` exists as a real directory and
    every gitdir beneath it was accounted for by a validated clean submodule.
    """
    allowed_roots = _module_roots(admin, common)
    validated_gitdirs = set()
    context = (allowed_roots, validated_gitdirs, 0)
    for raw_path, expected_oid in gitlinks:
        _validate_one(root, raw_path, expected_oid, context)
    modules_dir = Path(admin) / "modules"
    if not os.path.lexists(modules_dir) or modules_dir.is_symlink() or not modules_dir.is_dir():
        return False
    _walk_modules_tree(modules_dir.resolve(strict=True), validated_gitdirs)
    return True
