# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Capacity-pressure policy for the reclaim-trash reaper (GH#42975).

Retained trash can exhaust a per-user quota while the fixed grace period keeps
every entry. Under pressure the reaper reclaims grace-held entries oldest first,
re-probing after each, but never below a short restorability floor.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import os
from pathlib import Path
import shutil
import subprocess  # nosec B404 -- fixed bash probe invocation only.
import sys
import time
from typing import Callable

PRESSURE_GRACE_ENVIRONMENT = "AIDEVOPS_WORKTREE_TRASH_PRESSURE_GRACE_SECONDS"
DEFAULT_PRESSURE_GRACE_SECONDS = 10800
# GH#43165: while admission itself is blocked, the floor drops to this value.
CRITICAL_FLOOR_ENVIRONMENT = "AIDEVOPS_WORKTREE_TRASH_CRITICAL_FLOOR_SECONDS"
DEFAULT_CRITICAL_FLOOR_SECONDS = 1800
# Exit code of the fixed probe while pressure holds; 0 means headroom restored.
PROBE_PRESSURE_EXIT = 10

# Probe result: (True pressured | False clear | None unmeasured, detail).
Probe = Callable[[], tuple["bool | None", str]]

_PROBE_SCRIPT = (
    'source "$1" || exit 2; aidevops_worktree_reclaim_idle_mode "$2"; '
    'r="$AIDEVOPS_DISK_RECLAIM_PRESSURE_REASON"; b=0; '
    '[[ "$AIDEVOPS_DISK_RECLAIM_IDLE_MODE" == pressure && "$r" != headroom-low '
    '&& "$r" != "${_AIDEVOPS_DISK_REASON_SOFT_EXCEEDED:-quota-soft-exceeded}" ]] && b=1; '
    'printf "%s available_kb=%s admission_blocked=%s\\n" "$r" '
    '"${AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB:-unknown}" "$b"; '
    '[[ "$AIDEVOPS_DISK_RECLAIM_IDLE_MODE" == pressure ]] && exit 10; '
    '[[ "$AIDEVOPS_DISK_RECLAIM_IDLE_MODE" == normal ]] && exit 0; exit 2')


@dataclass(frozen=True)
class PressurePolicy:
    """The probe and the minimum entry age kept even under pressure."""

    probe: Probe
    floor_seconds: int
    # GH#43165: lower floor applied only while the probe reports admission blocked.
    critical_floor_seconds: int | None = None


def grace_from_environment() -> int:
    """The pressure floor; an invalid value keeps the default (a few hours)."""
    try:
        value = int(os.environ.get(PRESSURE_GRACE_ENVIRONMENT, ""))
    except ValueError:
        return DEFAULT_PRESSURE_GRACE_SECONDS
    return value if value >= 0 else DEFAULT_PRESSURE_GRACE_SECONDS


def critical_floor_from_environment() -> int:
    """The admission-blocked floor; an invalid value keeps the default."""
    try:
        value = int(os.environ.get(CRITICAL_FLOOR_ENVIRONMENT, ""))
    except ValueError:
        return DEFAULT_CRITICAL_FLOOR_SECONDS
    return value if value >= 0 else DEFAULT_CRITICAL_FLOOR_SECONDS


def capacity_probe(library: Path, base: Path) -> Probe:
    """Probe the capacity at ``base`` with the shared bash capacity library."""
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


def build_policy(library: Path | None, base: Path, floor_seconds: int | None,
                 grace_seconds: int,
                 critical_floor_seconds: int | None = None) -> PressurePolicy | None:
    """A policy when a capacity library is given; the floor never exceeds the grace."""
    if library is None or not library.is_file():
        return None
    floor = grace_from_environment() if floor_seconds is None else max(floor_seconds, 0)
    floor = min(floor, grace_seconds)
    critical = (critical_floor_from_environment() if critical_floor_seconds is None
                else max(critical_floor_seconds, 0))
    return PressurePolicy(capacity_probe(library.absolute(), base), floor,
                          min(critical, floor))


def age_key(entry: Path) -> float:
    """Sort key: the later of mtime and ctime; unreadable entries sort last."""
    try:
        info = entry.lstat()
    except OSError:
        return float("inf")
    return max(info.st_mtime, info.st_ctime)


def add_arguments(parser: argparse.ArgumentParser) -> None:
    """Register the reaper's pressure flags."""
    parser.add_argument("--pressure-critical-floor-seconds", type=int, default=None,
                        help="minimum entry age while dispatch admission is blocked "
                             f"(default ${CRITICAL_FLOOR_ENVIRONMENT} or "
                             f"{DEFAULT_CRITICAL_FLOOR_SECONDS})")
    parser.add_argument("--pressure-probe-lib", type=Path, default=None,
                        help="disk-capacity-lib.sh path; enables pressure-aware "
                             "oldest-first reaping of grace-held entries")
    parser.add_argument("--pressure-grace-seconds", type=int, default=None,
                        help="minimum entry age under pressure (default "
                             f"${PRESSURE_GRACE_ENVIRONMENT} or "
                             f"{DEFAULT_PRESSURE_GRACE_SECONDS})")


def reap_oldest_first(held: list[Path], policy: PressurePolicy, deadline: float | None,
                      reap_entry: Callable[[Path, int, float], str]) -> dict[str, int]:
    """Reap grace-held entries oldest first while the probe reports pressure.

    ``reap_entry(entry, floor, now)`` keeps guarded entries and those younger
    than the floor. The probe runs before every entry (so after the previous
    removal); the loop stops once pressure clears, is unmeasurable or time is
    up. Returns the ``reaped`` and ``failed`` counts.
    """
    done = {"reaped": 0, "failed": 0}
    for entry in sorted(held, key=age_key):
        if deadline is not None and time.monotonic() >= deadline:
            break
        pressured, detail = policy.probe()
        if pressured is not True:
            break
        blocked = "admission_blocked=1" in detail.split()
        floor = policy.floor_seconds
        if blocked and policy.critical_floor_seconds is not None:
            floor = min(floor, policy.critical_floor_seconds)
        outcome = reap_entry(entry, floor, time.time())
        if outcome in done:
            done[outcome] += 1
            print(f"[trash-reaper] pressure reap {entry.name} {outcome}: {detail} "
                  f"pressure_floor_seconds={floor} admission_blocked={int(blocked)}",
                  file=sys.stderr)
    return done
