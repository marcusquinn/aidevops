# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""O(1) retirement for verified worktrees: same-filesystem trash plus a reaper.

Deleting a large worktree unlinks every entry; a dependency-heavy tree holds
about 424k of them and took about 90 s per removal, so a reclaim pass retired
only a few trees per budget (GH#41612). A tree that passed the removal-time
re-check is instead renamed into ``<worktree-base>/.reclaim-trash/`` (one
rename in the same directory, so the same filesystem) and deregistered from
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
"""

from __future__ import annotations

import argparse
from collections.abc import Callable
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
# Restore window counted from the move into the trash (GH#42504).
GRACE_ENVIRONMENT = "AIDEVOPS_WORKTREE_TRASH_GRACE_SECONDS"
DEFAULT_GRACE_SECONDS = 172800
PENDING_PREFIX = ".retirement-pending-"
# Under capacity pressure the grace shrinks to this restorability floor and
# grace-held entries are reaped oldest first until headroom returns (GH#42975).
PRESSURE_GRACE_ENVIRONMENT = "AIDEVOPS_WORKTREE_TRASH_PRESSURE_GRACE_SECONDS"
DEFAULT_PRESSURE_GRACE_SECONDS = 10800
# Exit code of the fixed probe while pressure holds; 0 means headroom restored.
PROBE_PRESSURE_EXIT = 10


def pending_retirement(entry: Path) -> Path:
    """Sidecar published before rename and removed only after durable retirement."""
    return entry.with_name(PENDING_PREFIX + entry.name)


def trash_root(base: Path) -> Path:
    """Return the trash directory for worktrees directly under ``base``."""
    return base / TRASH_NAME


def trash_entry(path: Path, generation_id: str) -> Path:
    """The deterministic trash entry a generation's tree is renamed to."""
    return trash_root(path.parent) / f"{path.name}.{generation_id}"


def is_trash(path: Path) -> bool:
    """True for the trash directory or anything inside it."""
    return TRASH_NAME in path.parts


def _real_directory(path: Path) -> bool:
    return path.is_dir() and not path.is_symlink()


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
    refused = (path.is_symlink() or not path.is_dir() or is_trash(path)
               or (generation_id is not None and not _valid_generation(generation_id)))
    if refused:
        return None
    if generation_id is not None:
        return trash_entry(path, generation_id)
    return trash_root(path.parent) / f"{path.name}.{secrets.token_hex(6)}"


def _rename_into(path: Path, target: Path) -> bool:
    """Rename ``path`` to ``target`` inside a real, private trash directory."""
    try:
        target.parent.mkdir(mode=0o700, exist_ok=True)
        if not _real_directory(target.parent) or os.path.lexists(target):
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


def pressure_grace_from_environment() -> int:
    """The pressure floor; an invalid value keeps the default (a few hours)."""
    try:
        value = int(os.environ.get(PRESSURE_GRACE_ENVIRONMENT, ""))
    except ValueError:
        return DEFAULT_PRESSURE_GRACE_SECONDS
    return value if value >= 0 else DEFAULT_PRESSURE_GRACE_SECONDS


_PROBE_SCRIPT = (
    'source "$1" || exit 2; aidevops_worktree_reclaim_idle_mode "$2"; '
    'printf "%s available_kb=%s\\n" "$AIDEVOPS_DISK_RECLAIM_PRESSURE_REASON" '
    '"${AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB:-unknown}"; '
    '[[ "$AIDEVOPS_DISK_RECLAIM_IDLE_MODE" == pressure ]] && exit 10; '
    '[[ "$AIDEVOPS_DISK_RECLAIM_IDLE_MODE" == normal ]] && exit 0; exit 2')


def capacity_probe(library: Path, base: Path) -> Callable[[], tuple[bool | None, str]]:
    """Probe for ``reap``: (True, detail) while pressure holds, (False, detail)
    once cleared, (None, detail) when capacity is unmeasurable (never pressure)."""
    bash = shutil.which("bash") or "/bin/bash"

    def probe() -> tuple[bool | None, str]:
        argv = [bash, "-c", _PROBE_SCRIPT, "probe", str(library), str(base)]
        try:
            done = subprocess.run(argv, check=False, capture_output=True,  # nosec B603
                                  text=True, timeout=60)
        except (OSError, subprocess.SubprocessError):
            return None, "probe-failed"
        detail = done.stdout.strip() or "no-output"
        if done.returncode == PROBE_PRESSURE_EXIT:
            return True, detail
        return (False if done.returncode == 0 else None), detail

    return probe


def _age_key(entry: Path) -> float:
    try:
        info = entry.lstat()
    except OSError:
        return float("inf")
    return max(info.st_mtime, info.st_ctime)


def _reap_under_pressure(held: list[Path], floor_seconds: int,
                         probe: Callable[[], tuple[bool | None, str]],
                         counts: dict[str, int], deadline: float | None) -> None:
    """Reap grace-held entries oldest first while ``probe`` reports pressure.

    Entries younger than ``floor_seconds`` and pending-retirement entries stay.
    """
    for entry in sorted(held, key=_age_key):
        if deadline is not None and time.monotonic() >= deadline:
            return
        pressured, detail = probe()
        if pressured is not True:
            return
        if (os.path.lexists(pending_retirement(entry))
                or _within_grace(entry, floor_seconds, time.time())):
            continue
        counts["deferred_grace"] -= 1
        if _delete(entry):
            counts["reaped"] += 1
            print(f"[trash-reaper] pressure reap {entry.name}: {detail}", file=sys.stderr)
        else:
            counts["failed"] += 1


_OUTCOMES = ("reaped", "failed", "deferred_retirement", "deferred_grace")


def _reap_entry(entry: Path, grace_seconds: int, now: float) -> str:
    """Delete one entry unless a retirement guard or the grace period keeps it."""
    if os.path.lexists(pending_retirement(entry)):
        return "deferred_retirement"
    if _within_grace(entry, grace_seconds, now):
        return "deferred_grace"
    return "reaped" if _delete(entry) else "failed"


def _reap_entries(entries: list[Path], deadline: float | None, grace_seconds: int,
                  held: list[Path] | None = None) -> tuple[dict[str, int], int]:
    """Outcome counts and the number of entries the budget left unreached.

    Entries kept by the grace period are appended to ``held`` when given.
    """
    counts = dict.fromkeys(_OUTCOMES, 0)
    now = time.time()
    for index, entry in enumerate(entries):
        if deadline is not None and time.monotonic() >= deadline:
            return counts, len(entries) - index
        outcome = _reap_entry(entry, grace_seconds, now)
        counts[outcome] += 1
        if outcome == "deferred_grace" and held is not None:
            held.append(entry)
    return counts, 0


def reap(base: Path, *, budget_seconds: int = 0,
         grace_seconds: int = DEFAULT_GRACE_SECONDS,
         pressure_grace_seconds: int = DEFAULT_PRESSURE_GRACE_SECONDS,
         pressure_probe: Callable[[], tuple[bool | None, str]] | None = None) -> dict:
    """Delete trash entries under ``base`` past the grace period; one reaper at a time.

    ``budget_seconds`` of 0 means no limit; otherwise no new entry starts after
    it. Entries moved in less than ``grace_seconds`` ago (the later of mtime and
    ctime) stay and are counted as ``deferred_grace``; 0 reaps everything except
    entries guarded by a pending retirement (``deferred_retirement``).
    The lock is an advisory ``flock`` on the trash directory itself, so
    concurrent launches collapse and a killed reaper releases it automatically.
    ``freed_bytes`` is the filesystem free-space gain over the run: cheap and
    approximate, because other writers share the volume.

    ``pressure_probe`` (GH#42975) returns ``(pressured, detail)``. While it
    reports pressure, entries kept by the grace period are reaped oldest first,
    re-probing after each, until headroom returns or only entries younger than
    ``pressure_grace_seconds`` remain. Guards stay honoured and an unmeasurable
    probe never reaps. Without a probe the grace is unchanged.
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
                "pressure_grace_seconds": pressure_grace_seconds,
                "freed_bytes": freed, "budget_exhausted": unreached > 0}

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
        # Sidecars are recovery guards, never trash. A killed producer leaves
        # both the guard and its tree until journal completion is retried.
        entries = sorted((entry for entry in root.iterdir()
                          if not entry.name.startswith(PENDING_PREFIX)),
                         key=lambda entry: entry.name)
        held: list[Path] = []
        reached, unreached = _reap_entries(entries, deadline, grace_seconds, held)
        counts.update(reached)
        if pressure_probe is not None and held and unreached == 0:
            _reap_under_pressure(held, pressure_grace_seconds, pressure_probe,
                                 counts, deadline)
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
    parser.add_argument("--grace-seconds", type=int, default=None,
                        help=f"keep entries moved in more recently than this "
                             f"(default ${GRACE_ENVIRONMENT} or "
                             f"{DEFAULT_GRACE_SECONDS}; 0 reaps everything)")
    parser.add_argument("--pressure-probe-lib", type=Path, default=None,
                        help="disk-capacity-lib.sh path; enables pressure-aware "
                             "oldest-first reaping of grace-held entries")
    parser.add_argument("--pressure-grace-seconds", type=int, default=None,
                        help=f"minimum entry age under pressure (default "
                             f"${PRESSURE_GRACE_ENVIRONMENT} or "
                             f"{DEFAULT_PRESSURE_GRACE_SECONDS})")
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
    grace = arguments.grace_seconds
    if grace is None:
        grace = grace_from_environment()
    if grace < 0:
        parser.error("--grace-seconds must be 0 or more")
    try:
        os.nice(REAPER_NICENESS)
    except OSError:
        pass
    pressure_grace = arguments.pressure_grace_seconds
    if pressure_grace is None:
        pressure_grace = pressure_grace_from_environment()
    if pressure_grace < 0:
        parser.error("--pressure-grace-seconds must be 0 or more")
    base = arguments.base_dir.absolute()
    library = arguments.pressure_probe_lib
    probe = None
    if library is not None and library.is_file():
        probe = capacity_probe(library.absolute(), base)
    receipt = reap(base, budget_seconds=max(arguments.budget_seconds, 0),
                   grace_seconds=grace, pressure_grace_seconds=min(pressure_grace, grace),
                   pressure_probe=probe)
    print(json.dumps(receipt))
    return 0


if __name__ == "__main__":
    sys.exit(main())
