# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""O(1) retirement for verified worktrees: same-filesystem trash plus a reaper.

Deleting a large worktree unlinks every entry; a dependency-heavy tree holds
about 424k of them and took about 90 s per removal, so a reclaim pass retired
only a few trees per budget (GH#41612). A tree that passed the removal-time
re-check is instead renamed into ``<worktree-base>/.reclaim-trash/`` (one
same-filesystem rename, including for nested trees) and deregistered from
Git. The reaper deletes trash entries later, outside the cleanup lock and pass
budget, at low priority.

Shared by the reclaim pass and registry retirement (GH#42504). Registry
retirement names its entry ``<name>.<generation_id>`` so a crash between the
rename and the journal finishes deterministically from that entry. Every move
stamps the entry's mtime, and the reaper keeps entries younger than the grace
period (default 48 h), counted from the later of mtime and ctime: the rename
itself sets ctime, so an entry is never reapable before its stamp. Within the
grace period one ``rename`` back recovers the files; the dropped Git
administration is re-created with ``git worktree add``.

For an idle linked outer tree held by pre-GH#43004 trash, run
``worktree-trash-reap.py --base-dir BASE --recover-nested
BASE/OUTER/.reclaim-trash/ENTRY --recovery-dir PRIVATE`` once per entry.
Use an existing, owner-only directory outside BASE on the same filesystem.
This only relocates an untracked, unguarded tree with a stale same-repository
Git link. Keep the printed recovery path; it is NOT automatically reaped.
Retry normal retirement afterwards. Leave ambiguous entries for inspection.
"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import stat
import subprocess  # nosec B404 -- fixed Git probes and rm invocation.
import sys
import tempfile
import time

from worker_lifecycle.trash_pressure import (
    PressurePolicy, add_arguments, build_policy, reap_oldest_first)

TRASH_NAME = ".reclaim-trash"
# The orphan quarantine (pulse-cleanup-worktree-state.sh, GH#41708) parks
# unregistered leftovers under the same base; its expiry feeds this trash.
ORPHAN_QUARANTINE_NAME = "_orphan"
# Framework-owned directories directly under the base, never worktrees.
RESERVED_NAMES = frozenset({TRASH_NAME, ORPHAN_QUARANTINE_NAME})
SCHEMA = "aidevops.worktree-trash-reap/v1"
# Reaper CPU niceness; deletion must never compete with live work.
REAPER_NICENESS = 19
# Restore window counted from the move into the trash (GH#42504).
GRACE_ENVIRONMENT = "AIDEVOPS_WORKTREE_TRASH_GRACE_SECONDS"
DEFAULT_GRACE_SECONDS = 172800
PENDING_PREFIX = ".retirement-pending-"


def pending_retirement(entry: Path) -> Path:
    """Sidecar published before rename and removed only after durable retirement."""
    return entry.with_name(PENDING_PREFIX + entry.name)


def trash_root(base: Path) -> Path:
    """Return the trash directory for worktrees directly under ``base``."""
    return base / TRASH_NAME


def _configured_base() -> Path:
    return Path(os.environ.get("AIDEVOPS_WORKTREE_BASE_DIR") or
                Path.home() / "Git" / "_worktrees").expanduser()


def trash_entry(path: Path, generation_id: str) -> Path:
    """Derive the same name even after the source has been renamed away."""
    base = _configured_base()
    if not path.parent.is_relative_to(base):
        base = path.parent  # Standalone trees outside the managed base.
    return trash_root(base) / f"{path.name}.{generation_id}"


def _present(path: Path) -> bool:
    """Unlike lexists, propagate permission and IO errors to the refusal path."""
    try:
        path.lstat()
    except FileNotFoundError:
        return False
    return True


def _require_plain_base(base: Path) -> None:
    """Refuse a worktree at any depth, including linked (.git file) trees."""
    if not base.is_absolute() or is_trash(base) or base.resolve(strict=True) != base:
        raise ValueError("unsafe-trash-base")
    if any(_present(parent / ".git") for parent in (base, *base.parents)):
        raise ValueError("trash-base-inside-worktree")


def _safe_root(root: Path) -> bool:
    return (_real_directory(root) and not _present(root / ".git")
            and root.stat().st_dev == root.parent.stat().st_dev)


def require_trash_destination(path: Path, target: Path) -> None:
    """Check before creating either the pending guard or the trash directory."""
    root = target.parent
    base = root.parent
    _require_plain_base(base)
    if path.parent.resolve(strict=True) != path.parent or is_trash(path):
        raise ValueError("unsafe-trash-source")
    source = path.lstat()
    if not stat.S_ISDIR(source.st_mode) or source.st_dev != base.stat().st_dev:
        raise ValueError("invalid-trash-source-or-device")
    if _present(root) and not _safe_root(root):
        raise ValueError("unsafe-trash-root")


def is_trash(path: Path) -> bool:
    """True for the trash directory or anything inside it."""
    return TRASH_NAME in path.parts


def _real_directory(path: Path) -> bool:
    return not path.is_symlink() and path.is_dir()


def _valid_generation(generation_id: str) -> bool:
    return bool(generation_id) and "/" not in generation_id and generation_id not in (".", "..")


def _stamp(path: Path, target: Path) -> bool:
    """Start the grace clock now; on failure put the tree back and report it.

    ``rename`` keeps the source's old mtime, so an unstamped entry could be
    reaped by the next reaper run. Failing closed restores the source path.
    """
    try:
        os.utime(target, follow_symlinks=False)
        return True
    except OSError:
        pass
    try:
        os.rename(target, path)
    except OSError:
        pass
    return False


def _trash_target(path: Path, generation_id: str | None) -> Path | None:
    """The entry ``path`` would become, or None for a refused source/name."""
    suffix = secrets.token_hex(6) if generation_id is None else generation_id
    if not _valid_generation(suffix):
        return None
    target = trash_entry(path, suffix)
    try:
        require_trash_destination(path, target)
    except (OSError, ValueError):
        return None
    return target


def _rename_into(path: Path, target: Path) -> bool:
    """Rename ``path`` to ``target`` inside a real, private trash directory."""
    try:
        target.parent.mkdir(mode=0o700, exist_ok=True)
        if not _safe_root(target.parent) or _present(target):
            return False
        os.rename(path, target)
    except OSError:
        return False
    return True


def move_to_trash(path: Path, generation_id: str | None = None) -> Path | None:
    """Rename one verified tree into its base's trash; None when it cannot.

    Refuses symlinks, the trash itself and an occupied target. A cross-device
    or any other rename failure leaves the tree in place and returns None; the
    caller decides what follows and must never fall back to recursive deletion
    inside a cleanup pass. ``generation_id`` names the entry deterministically
    (``<name>.<generation_id>``); otherwise a random suffix is used.
    """
    target = _trash_target(path, generation_id)
    if target is None or not _rename_into(path, target):
        return None
    return target if _stamp(path, target) else None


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


def _within_grace(entry: Path, grace_seconds: int, now: float) -> bool:
    """True while an entry is inside its restore window; unreadable counts as inside.

    The window starts at the later of mtime and ctime. ``rename`` keeps the
    source's mtime but sets ctime, so an entry a crash or a concurrent reaper
    catches before ``_stamp`` still counts as freshly moved.
    """
    if grace_seconds <= 0:
        return False
    try:
        info = entry.lstat()
    except FileNotFoundError:
        return False
    except OSError:
        return True
    return now - max(info.st_mtime, info.st_ctime) < grace_seconds


def grace_from_environment() -> int:
    """The configured grace period; an invalid value keeps the 48 h default."""
    raw = os.environ.get(GRACE_ENVIRONMENT, "")
    try:
        value = int(raw)
    except ValueError:
        return DEFAULT_GRACE_SECONDS
    return value if value >= 0 else DEFAULT_GRACE_SECONDS


_OUTCOMES = ("reaped", "failed", "deferred_retirement", "deferred_grace")


def _reap_entry(entry: Path, grace_seconds: int, now: float) -> str:
    """Delete one entry unless a retirement guard or the grace period keeps it."""
    if os.path.lexists(pending_retirement(entry)):
        return "deferred_retirement"
    if _within_grace(entry, grace_seconds, now):
        return "deferred_grace"
    return "reaped" if _delete(entry) else "failed"


def _reap_entries(entries: list[Path], deadline: float | None,
                  grace_seconds: int) -> tuple[dict[str, int], int]:
    """Outcome counts and the number of entries the budget left unreached."""
    counts = dict.fromkeys(_OUTCOMES, 0)
    now = time.time()
    for index, entry in enumerate(entries):
        if deadline is not None and time.monotonic() >= deadline:
            return counts, len(entries) - index
        counts[_reap_entry(entry, grace_seconds, now)] += 1
    return counts, 0


def reap(base: Path, *, budget_seconds: int = 0,
         grace_seconds: int = DEFAULT_GRACE_SECONDS,
         pressure: PressurePolicy | None = None) -> dict:
    """Delete trash entries under ``base`` past the grace period; one reaper at a time.

    ``budget_seconds`` of 0 means no limit; otherwise no new entry starts after
    it. Entries moved in less than ``grace_seconds`` ago (the later of mtime and
    ctime) stay and are counted as ``deferred_grace``; 0 reaps everything except
    entries guarded by a pending retirement (``deferred_retirement``).
    The lock is an advisory ``flock`` on the trash directory itself, so
    concurrent launches collapse and a killed reaper releases it automatically.
    ``freed_bytes`` is the filesystem free-space gain over the run: cheap and
    approximate, because other writers share the volume.

    ``pressure`` (GH#42975): while its probe reports pressure, entries kept by
    the grace period are reaped oldest first, re-probing after each, until
    headroom returns or only entries younger than its floor remain. Guards stay
    honoured and an unmeasurable probe never reaps. Without it the grace is
    unchanged.
    """
    root = trash_root(base)
    counts = dict.fromkeys(_OUTCOMES, 0)
    unreached = freed = 0

    def receipt(lock: str) -> dict:
        kept = counts["failed"] + counts["deferred_grace"] + counts["deferred_retirement"]
        return {"schema": SCHEMA, "trash": str(root), "lock": lock,
                "reaped": counts["reaped"], "failed": counts["failed"],
                "remaining": kept + unreached,
                "deferred_retirement": counts["deferred_retirement"],
                "deferred_grace": counts["deferred_grace"], "grace_seconds": grace_seconds,
                "freed_bytes": freed, "budget_exhausted": unreached > 0}

    deadline = time.monotonic() + budget_seconds if budget_seconds > 0 else None
    try:
        _require_plain_base(base)
        if not _safe_root(root):
            return receipt("no-trash")
        descriptor = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except (OSError, ValueError):
        return receipt("no-trash")
    try:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return receipt("held-elsewhere")
        before = _free_bytes(root)
        # Sidecars are recovery guards, never trash. A killed producer leaves
        # both the guard and its tree until journal completion is retried.
        entries = sorted((entry for entry in root.iterdir()
                          if not entry.name.startswith(PENDING_PREFIX)),
                         key=lambda entry: entry.name)
        reached, unreached = _reap_entries(entries, deadline, grace_seconds)
        counts.update(reached)
        if pressure is not None and unreached == 0:
            held = [entry for entry in entries
                    if _within_grace(entry, grace_seconds, time.time())]
            for outcome, number in reap_oldest_first(held, pressure, deadline,
                                                     _reap_entry).items():
                counts[outcome] += number
                counts["deferred_grace"] -= number
        after = _free_bytes(root)
        if before is not None and after is not None:
            freed = max(after - before, 0)
    finally:
        os.close(descriptor)
    return receipt("held")


def _untracked_outer(outer: Path) -> Path:
    """Require a linked outer tree and no tracked trash in HEAD or the index."""
    from .enrollment import _git_directory, native_git

    admin = _git_directory(outer)
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    git = native_git(env)
    if not git:
        raise ValueError("git-unavailable")
    for probe in (["ls-files"], ["ls-tree", "HEAD"]):
        result = subprocess.run(  # nosec B603 -- native Git, fixed read-only probes.
            [git, "-C", str(outer), *probe, "--", TRASH_NAME],
            env=env, check=True, capture_output=True, timeout=10)
        if result.stdout:
            raise ValueError("tracked-nested-trash")
    return admin.parent


def _require_stale_link(entry: Path, admins: Path) -> None:
    """Recognize only Git's absolute linked-tree file, never probe an arbitrary path."""
    link = entry / ".git"
    if not stat.S_ISREG(link.lstat().st_mode):
        raise ValueError("invalid-nested-git-link")
    with os.fdopen(os.open(link, os.O_RDONLY | os.O_NOFOLLOW), "rb") as stream:
        raw = stream.read(4097)
    prefix = b"gitdir: " + os.fsencode(admins) + b"/"
    name = raw.removeprefix(prefix).removesuffix(b"\n")
    if (len(raw) > 4096 or raw != prefix + name + b"\n"
            or not re.fullmatch(rb"[^/\n]+", name) or _present(admins / os.fsdecode(name))):
        raise ValueError("nested-git-link-not-stale")


def _require_private(path: Path, device: int) -> None:
    info = path.lstat()
    if (not stat.S_ISDIR(info.st_mode) or info.st_dev != device
            or info.st_uid != os.getuid() or info.st_mode & 0o077):
        raise ValueError("private-same-device-directory-required")


def _recovery_outer(base: Path, entry: Path, recovery: Path) -> Path:
    """Only direct children of an actual managed outer tree are eligible."""
    _require_plain_base(base)
    _require_plain_base(recovery)
    root, outer = entry.parent, entry.parent.parent
    if (root != trash_root(outer) or outer.parent != base or recovery.is_relative_to(base)
            or not _real_directory(outer) or outer.name in RESERVED_NAMES or outer.name == ".."):
        raise ValueError("invalid-nested-trash-path")
    device = base.stat().st_dev
    _require_private(root, device)
    _require_private(recovery, device)
    return outer


def recover_nested(base: Path, entry: Path, recovery: Path) -> Path:
    """Quarantine one explicit legacy entry without ever making it reapable."""
    from .directory_handle import DirectoryHandle

    outer = _recovery_outer(base, entry, recovery)
    suffix = r"(?:[a-f0-9]{12}|[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})"
    if (not re.fullmatch(r".+\." + suffix, entry.name) or not _real_directory(entry)
            or entry.lstat().st_dev != base.stat().st_dev or _present(pending_retirement(entry))):
        raise ValueError("invalid-or-guarded-nested-entry")
    with DirectoryHandle(entry) as source, DirectoryHandle(recovery) as destination:
        _require_stale_link(entry, _untracked_outer(outer))
        if not source.matches_path() or not destination.matches_path() or _present(pending_retirement(entry)):
            raise ValueError("nested-recovery-evidence-changed")
        # A fresh private container avoids overwriting an earlier recovery.
        target = Path(tempfile.mkdtemp(dir=recovery, prefix="nested-")) / entry.name
        os.rename(entry, target)
    return target


def _recovery_command(arguments: argparse.Namespace) -> int:
    try:
        saved = recover_nested(arguments.base_dir, arguments.recover_nested,
                               arguments.recovery_dir)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(json.dumps({"schema": SCHEMA, "recovered": False, "reason": str(error)}))
        return 3
    print(json.dumps({"schema": SCHEMA, "recovered": True, "saved": str(saved)}))
    return 0


def _arguments(argv: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base-dir", type=Path, default=_configured_base())
    parser.add_argument("--budget-seconds", type=int, default=0,
                        help="0 means no limit")
    parser.add_argument("--grace-seconds", type=int, default=None,
                        help=f"keep entries moved in more recently than this "
                             f"(default ${GRACE_ENVIRONMENT} or "
                             f"{DEFAULT_GRACE_SECONDS}; 0 reaps everything)")
    add_arguments(parser)
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--recover-nested", type=Path, metavar="ENTRY",
                        help="move one stale nested entry to private storage, never delete")
    parser.add_argument("--recovery-dir", type=Path, help="private directory outside the base")
    action.add_argument("--retire", type=Path, default=None,
                        help="rename one verified worktree into the trash and "
                             "drop its Git registration (a failed drop is "
                             "completed by the caller's metadata prune); "
                             "exit 0 retired, 3 not retired")
    arguments = parser.parse_args(argv)
    if bool(arguments.recover_nested) != bool(arguments.recovery_dir):
        parser.error("--recover-nested and --recovery-dir must be used together")
    if arguments.grace_seconds is not None and arguments.grace_seconds < 0:
        parser.error("--grace-seconds must be 0 or more")
    return arguments


def main(argv: list[str] | None = None) -> int:
    arguments = _arguments(argv)
    if arguments.recover_nested:
        return _recovery_command(arguments)
    if arguments.retire is not None:
        from worker_lifecycle.reclaim.host import retire_verified
        retired, reason = retire_verified(arguments.retire.absolute())
        print(json.dumps({"schema": SCHEMA, "retired": retired, "reason": reason}))
        return 0 if retired else 3
    grace = arguments.grace_seconds
    if grace is None:
        grace = grace_from_environment()
    try:
        os.nice(REAPER_NICENESS)
    except OSError:
        pass
    base = arguments.base_dir.absolute()
    policy = build_policy(arguments.pressure_probe_lib, base,
                          arguments.pressure_grace_seconds, grace)
    receipt = reap(base, budget_seconds=max(arguments.budget_seconds, 0),
                   grace_seconds=grace, pressure=policy)
    print(json.dumps(receipt))
    return 0


if __name__ == "__main__":
    sys.exit(main())
