"""Size-scaled time limits for lifecycle helper calls (GH#41452).

A fixed 120 s helper limit refused large trees under host load. Limits now grow
with a tree's tracked index entries, read from the index header without
spawning Git. These values only bound waiting; they never authorize an action,
so an unreadable or hostile index falls back to the base limit, and caps bound
any inflated count.
"""

from __future__ import annotations

import os
from pathlib import Path
import stat
import struct

HELPER_BASE = 120
HELPER_CAP = 900
REMOVAL_BASE = 300
REMOVAL_CAP = 1800
# Measured on a loaded host: the git-only snapshot of a 72,534-entry tree took
# 30 s wall (user 1.6 s, sys 7.3 s). Concurrent retirements multiply that, so
# allow several times the measured rate. Removal also unlinks ignored payloads
# such as node_modules that the index does not count: one ~383k-file tree with
# ~72k tracked entries took 336 s alone (~4.6 ms per tracked entry), and six ran
# concurrently, so removal gets roughly twice that rate on top of its base.
_HELPER_MS_PER_ENTRY = 2
_REMOVAL_MS_PER_ENTRY = 8
_OVERRIDE_MIN = 60
_OVERRIDE_MAX = 3600
_LINK_LIMIT = 4096


def _read_prefix(path: Path, size: int) -> bytes | None:
    """Read up to `size` bytes of a regular file without following links or blocking."""
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return None
    try:
        if not stat.S_ISREG(os.fstat(descriptor).st_mode):
            return None
        return os.read(descriptor, size)
    except OSError:
        return None
    finally:
        os.close(descriptor)


def tracked_entries(path: Path | str | None) -> int | None:
    """Return a linked worktree's index entry count, or None when unreadable."""
    if path is None:
        return None
    root = Path(path)
    link = _read_prefix(root / ".git", _LINK_LIMIT)
    if link is None or not link.startswith(b"gitdir: "):
        return None
    admin = Path(os.fsdecode(link[len(b"gitdir: "):].strip()))
    if not admin.is_absolute():
        admin = root / admin
    header = _read_prefix(admin / "index", 12)
    if header is None or len(header) != 12 or header[:4] != b"DIRC":
        return None
    version, entries = struct.unpack(">II", header[4:])
    return entries if version in (2, 3, 4) else None


def _override(name: str) -> int | None:
    try:
        value = int(os.environ.get(name, ""))
    except ValueError:
        return None
    return max(_OVERRIDE_MIN, min(value, _OVERRIDE_MAX))


def helper_timeout(entries: int | None) -> int:
    """Limit for one snapshot/archive helper call on a tree of `entries` paths.

    `AIDEVOPS_LIFECYCLE_HELPER_TIMEOUT` (seconds, 60-3600) replaces the scaled value.
    """
    override = _override("AIDEVOPS_LIFECYCLE_HELPER_TIMEOUT")
    if override is not None:
        return override
    return min(HELPER_CAP, HELPER_BASE + max(entries or 0, 0) * _HELPER_MS_PER_ENTRY // 1000)


def removal_timeout(entries: int | None) -> int:
    """Limit for native `git worktree remove` of a tree of `entries` tracked paths.

    `AIDEVOPS_LIFECYCLE_REMOVAL_TIMEOUT` (seconds, 60-3600) replaces the scaled value.
    An interrupted removal still resumes through its deletion-only journal.
    """
    override = _override("AIDEVOPS_LIFECYCLE_REMOVAL_TIMEOUT")
    if override is not None:
        return override
    return min(REMOVAL_CAP, REMOVAL_BASE + max(entries or 0, 0) * _REMOVAL_MS_PER_ENTRY // 1000)
