# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""O(1) retirement for verified worktrees: same-filesystem trash plus a reaper.

Deleting a large worktree unlinks every entry; a dependency-heavy tree holds
about 424k of them and took about 90 s per removal, so a reclaim pass retired
only a few trees per budget (GH#41612). A tree that passed the removal-time
re-check is instead renamed into ``<worktree-base>/.reclaim-trash/`` (one
rename in the same directory, so the same filesystem) and deregistered from
Git. The reaper deletes trash entries later, outside the cleanup lock and pass
budget, at low priority. Nothing in the trash is ever restored: entering it is
the point of no return, exactly like the removal it replaces.
"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess  # nosec B404 -- fixed rm invocation only.
import sys
import time

TRASH_NAME = ".reclaim-trash"
# The orphan quarantine (pulse-cleanup-worktree-state.sh, GH#41708) parks
# unregistered leftovers under the same base; its expiry feeds this trash.
ORPHAN_QUARANTINE_NAME = "_orphan"
# Framework-owned directories directly under the base, never worktrees.
RESERVED_NAMES = frozenset({TRASH_NAME, ORPHAN_QUARANTINE_NAME})
SCHEMA = "aidevops.worktree-trash-reap/v1"
# Reaper CPU niceness; deletion must never compete with live work.
REAPER_NICENESS = 19


def trash_root(base: Path) -> Path:
    """Return the trash directory for worktrees directly under ``base``."""
    return base / TRASH_NAME


def is_trash(path: Path) -> bool:
    """True for the trash directory or anything inside it."""
    return TRASH_NAME in path.parts


def _real_directory(path: Path) -> bool:
    return path.is_dir() and not path.is_symlink()


def move_to_trash(
    path: Path, *, base: Path | None = None, name: str | None = None,
) -> Path | None:
    """Rename one verified tree into its base's trash; None when it cannot.

    Refuses symlinks and the trash itself. A cross-device or any other rename
    failure leaves the tree in place, so the caller can fall back to removal.
    """
    if path.is_symlink() or not path.is_dir() or is_trash(path):
        return None
    root = trash_root(path.parent if base is None else base)
    label = path.name if name is None else name
    if not label or "/" in label or "\\" in label or label in (".", ".."):
        return None
    try:
        root.mkdir(mode=0o700, exist_ok=True)
        if not _real_directory(root):
            return None
        target = root / f"{label}.{secrets.token_hex(6)}"
        if os.path.lexists(target):
            return None
        os.rename(path, target)
    except OSError:
        return None
    return target


def _free_bytes(path: Path) -> int | None:
    try:
        stats = os.statvfs(path)
    except OSError:
        return None
    return stats.f_bavail * stats.f_frsize


def _delete(entry: Path) -> bool:
    """Delete one trash entry without following symlinks out of the trash."""
    if entry.is_symlink() or not entry.is_dir():
        try:
            entry.unlink()
        except FileNotFoundError:
            pass
        except OSError:
            return False
        return True
    rm = shutil.which("rm") or "/bin/rm"
    try:
        # rm -rf removes symlinks themselves and never descends through them.
        subprocess.run([rm, "-rf", "--", str(entry)],  # nosec B603 -- argv, no shell.
                       check=False, capture_output=True)
    except OSError:
        return False
    return not os.path.lexists(entry)


def reap(base: Path, *, budget_seconds: int = 0) -> dict:
    """Delete every trash entry under ``base``; one reaper at a time.

    ``budget_seconds`` of 0 means no limit; otherwise no new entry starts after
    it. The lock is an advisory ``flock`` on the trash directory itself, so
    concurrent launches collapse and a killed reaper releases it automatically.
    ``freed_bytes`` is the filesystem free-space gain over the run: cheap and
    approximate, because other writers share the volume.
    """
    root = trash_root(base)
    reaped = failed = remaining = freed = 0
    exhausted = False

    def receipt(lock: str) -> dict:
        return {"schema": SCHEMA, "trash": str(root), "lock": lock,
                "reaped": reaped, "failed": failed, "remaining": remaining,
                "freed_bytes": freed, "budget_exhausted": exhausted}

    if not base.is_absolute() or not _real_directory(root):
        return receipt("no-trash")
    deadline = time.monotonic() + budget_seconds if budget_seconds > 0 else None
    try:
        descriptor = os.open(root, os.O_RDONLY)
    except OSError:
        return receipt("no-trash")
    try:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return receipt("held-elsewhere")
        before = _free_bytes(root)
        entries = sorted(root.iterdir(), key=lambda entry: entry.name)
        for index, entry in enumerate(entries):
            if deadline is not None and time.monotonic() >= deadline:
                exhausted = True
                remaining += len(entries) - index
                break
            if _delete(entry):
                reaped += 1
            else:
                failed += 1
                remaining += 1
        after = _free_bytes(root)
        if before is not None and after is not None:
            freed = max(after - before, 0)
    finally:
        os.close(descriptor)
    return receipt("held")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Delete reclaim trash entries.")
    default_base = Path(os.environ.get("AIDEVOPS_WORKTREE_BASE_DIR",
                                       Path.home() / "Git" / "_worktrees"))
    parser.add_argument("--base-dir", type=Path, default=default_base)
    parser.add_argument("--budget-seconds", type=int, default=0,
                        help="0 means no limit")
    parser.add_argument("--retire", type=Path, default=None,
                        help="rename one verified worktree into the trash and "
                             "drop its Git registration (a failed drop is "
                             "completed by the caller's metadata prune); "
                             "exit 0 retired, 3 not retired")
    arguments = parser.parse_args(argv)
    if arguments.retire is not None:
        from worker_lifecycle.reclaim.host import retire_verified
        retired, reason = retire_verified(arguments.retire.absolute())
        print(json.dumps({"schema": SCHEMA, "retired": retired, "reason": reason}))
        return 0 if retired else 3
    try:
        os.nice(REAPER_NICENESS)
    except OSError:
        pass
    receipt = reap(arguments.base_dir.absolute(),
                   budget_seconds=max(arguments.budget_seconds, 0))
    print(json.dumps(receipt))
    return 0


if __name__ == "__main__":
    sys.exit(main())
