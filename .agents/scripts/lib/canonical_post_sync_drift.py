#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Symlink-safe lockfile drift detection for canonical-post-sync.py."""

import os
from pathlib import Path
import stat


def safe_regular_bytes(root, relative_parts):
    """Read a regular file under root, refusing symlinks at every segment."""
    current = root
    for part in relative_parts:
        current = current / part
        try:
            if current.is_symlink():
                return None
        except OSError:
            return None
    try:
        fd = os.open(current, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return None
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode):
            return None
        return stream.read()


def pnpm_lockfile_drifted(repo, path):
    """Detect a pnpm-lock.yaml whose installed node_modules/.pnpm/lock.yaml drifted."""
    relative = Path(path)
    if relative.name != "pnpm-lock.yaml":
        return False
    lock_bytes = safe_regular_bytes(repo, relative.parts)
    if lock_bytes is None:
        return False
    modules_dir = repo / relative.parent / "node_modules"
    try:
        if modules_dir.is_symlink():
            return False
    except OSError:
        return False
    installed_parts = relative.parent.parts + ("node_modules", ".pnpm", "lock.yaml")
    return safe_regular_bytes(repo, installed_parts) != lock_bytes
