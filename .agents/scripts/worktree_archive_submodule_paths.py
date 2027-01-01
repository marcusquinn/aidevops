#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""No-follow path and `.git` gitdir resolution for Git submodules (GH#43957)."""

import os
from pathlib import Path
import stat
import subprocess  # nosec B404 -- exception types only; Git runs through worktree_archive_git.git

from worktree_archive_git import git

UNREADABLE = "git_admin:submodule_unreadable"
UNSAFE_PATH = "git_admin:submodule_unsafe_path"


def split_safe_path(raw_path):
    """Return validated relative path components or fail closed."""
    if not raw_path or b"\0" in raw_path:
        raise ValueError(UNSAFE_PATH)
    decoded = os.fsdecode(raw_path)
    parts = tuple(decoded.split("/"))
    if decoded.startswith("/") or any(part in ("", ".", "..") or part.lower() == ".git" for part in parts):
        raise ValueError(UNSAFE_PATH)
    return parts


def _open_parent_dir(root, parent_parts):
    """Walk parent components without following symlinks; None if absent."""
    descriptor = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        for name in parent_parts:
            try:
                child = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=descriptor)
            except FileNotFoundError:
                os.close(descriptor)
                return None
            except OSError:
                os.close(descriptor)
                raise ValueError(UNSAFE_PATH) from None
            os.close(descriptor)
            descriptor = child
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise


def open_gitlink_dir(root, raw_path):
    """Open a gitlink path without following symlinks; None when absent on disk."""
    parts = split_safe_path(raw_path)
    descriptor = _open_parent_dir(root, parts[:-1])
    if descriptor is None:
        return None
    try:
        try:
            observed = os.stat(parts[-1], dir_fd=descriptor, follow_symlinks=False)
        except FileNotFoundError:
            return None
        if not stat.S_ISDIR(observed.st_mode):
            raise ValueError(UNSAFE_PATH)
        leaf_fd = os.open(parts[-1], os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=descriptor)
        try:
            entries = os.listdir(leaf_fd)
        finally:
            os.close(leaf_fd)
        return root.joinpath(*parts), entries
    except ValueError:
        raise
    except OSError:
        raise ValueError(UNREADABLE) from None
    finally:
        os.close(descriptor)


def read_gitdir_pointer(sub_path, dot_git):
    """Parse a submodule `.git` file and return its resolved gitdir Path."""
    try:
        fd = os.open(dot_git, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as stream:
            data = stream.read(65537)
    except OSError:
        raise ValueError(UNREADABLE) from None
    if len(data) > 65536 or not data.startswith(b"gitdir:"):
        raise ValueError(UNREADABLE)
    first, _, rest = data.partition(b"\n")
    target = first[len(b"gitdir:"):].strip()
    if rest.strip() or not target or b"\0" in target:
        raise ValueError(UNREADABLE)
    raw_target = Path(os.fsdecode(target))
    candidate = raw_target if raw_target.is_absolute() else (sub_path / raw_target)
    try:
        return candidate.resolve(strict=True)
    except OSError:
        raise ValueError(UNREADABLE) from None


def resolve_submodule_gitdir(sub_path, allowed_roots):
    """Resolve and verify a submodule's Git dir without trusting symlink escapes."""
    dot_git = sub_path / ".git"
    try:
        info = dot_git.lstat()
    except OSError:
        raise ValueError(UNREADABLE) from None
    if stat.S_ISDIR(info.st_mode):
        candidate = dot_git.resolve(strict=True)
    elif stat.S_ISREG(info.st_mode):
        candidate = read_gitdir_pointer(sub_path, dot_git)
        if not candidate.is_dir() or not any(candidate.is_relative_to(base) for base in allowed_roots):
            raise ValueError(UNREADABLE)
    else:
        raise ValueError(UNSAFE_PATH)
    _verify_git_toplevel(sub_path, candidate)
    return candidate


def _verify_git_toplevel(sub_path, candidate):
    """Confirm Git's own gitdir and toplevel match the no-follow resolved paths."""
    try:
        lines = git(sub_path, "rev-parse", "--absolute-git-dir", "--show-toplevel").rstrip(b"\n").split(b"\n")
    except subprocess.CalledProcessError:
        raise ValueError(UNREADABLE) from None
    if len(lines) != 2:
        raise ValueError(UNREADABLE)
    resolved_git = Path(os.fsdecode(lines[0])).resolve(strict=True)
    resolved_top = Path(os.fsdecode(lines[1])).resolve(strict=True)
    if resolved_git != candidate or resolved_top != sub_path.resolve(strict=True):
        raise ValueError(UNREADABLE)


def module_roots(*dirs):
    """Return existing resolved `modules/` directories for allowed gitdir checks."""
    return [
        (Path(base) / "modules").resolve(strict=True)
        for base in dirs
        if os.path.lexists(Path(base) / "modules")
        and not (Path(base) / "modules").is_symlink()
        and (Path(base) / "modules").is_dir()
    ]
