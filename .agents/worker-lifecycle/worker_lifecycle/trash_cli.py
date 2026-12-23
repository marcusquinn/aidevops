# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Command line for trash reaping, recovery and verified retirement."""

from __future__ import annotations

import argparse
from contextlib import suppress
import json
import os
from pathlib import Path
import subprocess  # nosec B404 -- exception handling only
import sys

from . import trash
from .trash import (
    DEFAULT_GRACE_SECONDS, GRACE_ENVIRONMENT, REAPER_NICENESS, SCHEMA,
    grace_from_environment, reap,
)
from .trash_pressure import add_arguments, build_policy
from .worktree_base import resolved_worktree_base


def _recovery_command(arguments: argparse.Namespace) -> int:
    from .retirement_trash import recover_nested

    try:
        saved = recover_nested(arguments.base_dir, arguments.recover_nested,
                               arguments.recovery_dir)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(json.dumps({"schema": SCHEMA, "recovered": False, "reason": str(error)}))
        return 3
    print(json.dumps({"schema": SCHEMA, "recovered": True, "saved": str(saved)}))
    return 0


def _arguments(argv: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=trash.__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base-dir", type=Path, default=resolved_worktree_base())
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
        from worker_lifecycle.worktree_git import retire_verified
        retired, reason = retire_verified(arguments.retire.absolute())
        print(json.dumps({"schema": SCHEMA, "retired": retired, "reason": reason}))
        return 0 if retired else 3
    grace = arguments.grace_seconds
    if grace is None:
        grace = grace_from_environment()
    with suppress(OSError):
        os.nice(REAPER_NICENESS)
    base = arguments.base_dir.absolute()
    policy = build_policy(arguments.pressure_probe_lib, base,
                          arguments.pressure_grace_seconds, grace,
                          arguments.pressure_critical_floor_seconds)
    receipt = reap(base, budget_seconds=max(arguments.budget_seconds, 0),
                   grace_seconds=grace, pressure=policy)
    print(json.dumps(receipt))
    return 0


if __name__ == "__main__":
    sys.exit(main())
