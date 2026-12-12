#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Filesystem evidence: Git owns tracked state, tar owns untracked files."""

from contextlib import suppress
import hashlib
import os
from pathlib import Path
import stat

from worktree_archive_xattrs import list_xattrs, supported_metadata


def unreadable_directory(error):
    raise error


def supported_directories(root):
    for directory, directories, files in os.walk(root, followlinks=False, onerror=unreadable_directory):
        current = Path(directory)
        supported_metadata(current.lstat(), list_xattrs(current), private_root=current == root)
        if current == root:
            directories[:] = [name for name in directories if name != ".git"]
        elif ".git" in directories or ".git" in files:
            raise ValueError("nested repository requires separate preservation")
        if current != root and not directories and not files:
            raise ValueError("empty directories are not represented in this archive format")


def regular_fingerprint(path, parent, tar_metadata=False, git_metadata=False):
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    with os.fdopen(descriptor, "rb") as source:
        before = os.fstat(source.fileno())
        if not stat.S_ISREG(before.st_mode):
            raise ValueError("unsupported filesystem object")
        if not git_metadata:
            supported_metadata(before, list_xattrs(source.fileno()), tar_metadata)
        digest = hashlib.sha256()
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
        after = os.fstat(source.fileno())
        if (before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (after.st_size, after.st_mtime_ns, after.st_ctime_ns):
            raise ValueError("source changed while fingerprinting")
    mode = (0o755 if before.st_mode & stat.S_IXUSR else 0o644) if git_metadata else stat.S_IMODE(before.st_mode)
    return ["file", mode, before.st_size, digest.hexdigest()]


def open_parent(root, parts, *, create=False):
    descriptor = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        for name in parts:
            if create:
                # The no-follow open below still checks the entry type.
                with suppress(FileExistsError):
                    os.mkdir(name, dir_fd=descriptor)
            child = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=descriptor)
            os.close(descriptor)
            descriptor = child
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise


def fingerprint(root, raw, tar_metadata=False, git_metadata=False):
    relative = Path(os.fsdecode(raw))
    if relative.is_absolute() or ".." in relative.parts or ".git" in relative.parts:
        raise ValueError("unsafe recovery path")
    try:
        parent = open_parent(root, relative.parts[:-1])
    except FileNotFoundError:
        return ["missing"]
    try:
        try:
            observed = os.stat(relative.name, dir_fd=parent, follow_symlinks=False)
        except FileNotFoundError:
            return ["missing"]
        if stat.S_ISLNK(observed.st_mode):
            supported_metadata(observed, list_xattrs(root / relative), tar_metadata)
            link = os.readlink(relative.name, dir_fd=parent)
            if tar_metadata:
                return ["symlink", stat.S_IMODE(observed.st_mode), link]
            return ["symlink", link]
        if not stat.S_ISREG(observed.st_mode):
            raise ValueError("unsupported recovery file type")
        return regular_fingerprint(relative.name, parent, tar_metadata, git_metadata)
    finally:
        os.close(parent)


def _descend_directory_stack(root_fd, stack, parent_parts):
    """Align ``stack`` of ``(part, dir_fd)`` to ``parent_parts``; return ``(fd, missing)``."""
    common = 0
    limit = min(len(stack), len(parent_parts))
    while common < limit and stack[common][0] == parent_parts[common]:
        common += 1
    while len(stack) > common:
        os.close(stack.pop()[1])
    current_fd = stack[-1][1] if stack else root_fd
    for index in range(common, len(parent_parts)):
        name = parent_parts[index]
        try:
            child = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                            dir_fd=current_fd)
        except FileNotFoundError:
            return None, parent_parts[:index + 1]
        stack.append((name, child))
        current_fd = child
    return current_fd, None


def _validate_tracked_entry(parent_fd, filename):
    try:
        observed = os.stat(filename, dir_fd=parent_fd, follow_symlinks=False)
    except FileNotFoundError:
        return
    if not (stat.S_ISREG(observed.st_mode) or stat.S_ISLNK(observed.st_mode)):
        raise ValueError('unsupported tracked filesystem object')


_MAX_CACHED_DIRS = 16


def _validate_deep_entry(root, parent_parts, filename):
    try:
        parent = open_parent(root, parent_parts)
    except FileNotFoundError:
        return
    try:
        _validate_tracked_entry(parent, filename)
    finally:
        os.close(parent)


def supported_git_metadata(root, paths):
    """Tracked files follow Git's type/executable model, not full Unix metadata."""
    root_fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    stack = []
    missing_prefix = None
    try:
        for raw in paths:
            parts = tuple(os.fsdecode(raw).split('/'))
            if not parts or not parts[-1]:
                continue
            parent_parts, filename = parts[:-1], parts[-1]
            if missing_prefix is not None and parent_parts[:len(missing_prefix)] == missing_prefix:
                continue
            if len(parent_parts) > _MAX_CACHED_DIRS:
                _validate_deep_entry(root, parent_parts, filename)
                continue
            current_fd, missing_prefix = _descend_directory_stack(root_fd, stack, parent_parts)
            if current_fd is not None:
                _validate_tracked_entry(current_fd, filename)
    finally:
        for _, fd in reversed(stack):
            os.close(fd)
        os.close(root_fd)
