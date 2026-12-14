#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Validate tracked filesystem entry types using a prefix directory-FD stack."""

import errno
import os
import stat


def _close_stack(stack):
    while stack:
        os.close(stack.pop()[1])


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


_MAX_CACHED_DIRS = 16


def _validate_tracked_entry(parent_fd, filename):
    try:
        observed = os.stat(filename, dir_fd=parent_fd, follow_symlinks=False)
    except FileNotFoundError:
        return
    if not (stat.S_ISREG(observed.st_mode) or stat.S_ISLNK(observed.st_mode)):
        raise ValueError('unsupported tracked filesystem object')


def _validate_deep_entry(root_fd, parent_parts, filename):
    descriptor = None
    current = root_fd
    try:
        for name in parent_parts:
            child = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                            dir_fd=current)
            if descriptor is not None:
                os.close(descriptor)
            descriptor = child
            current = child
        _validate_tracked_entry(current, filename)
    except FileNotFoundError:
        return
    finally:
        if descriptor is not None:
            os.close(descriptor)


def _validate_path(root_fd, stack, parent_parts, filename):
    if len(parent_parts) > _MAX_CACHED_DIRS:
        _close_stack(stack)
        _validate_deep_entry(root_fd, parent_parts, filename)
        return None
    try:
        current_fd, missing_prefix = _descend_directory_stack(root_fd, stack, parent_parts)
    except OSError as error:
        if error.errno not in (errno.EMFILE, errno.ENFILE):
            raise
        _close_stack(stack)
        _validate_deep_entry(root_fd, parent_parts, filename)
        return None
    if current_fd is not None:
        _validate_tracked_entry(current_fd, filename)
    return missing_prefix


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
            missing_prefix = _validate_path(root_fd, stack, parent_parts, filename)
    finally:
        _close_stack(stack)
        os.close(root_fd)
