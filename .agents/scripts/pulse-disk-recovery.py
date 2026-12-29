#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Coordinate Pulse scratch passes and report sustained disk refusal (GH#43823)."""

import fcntl
import os
from pathlib import Path
import subprocess
import sys
import time

from lib.opencode_v2_restart_io import (
    default_advisories_dir, default_toast_dir, emit_failure_toast, write_text_atomic,
)

STATE = Path(os.environ.get("AIDEVOPS_LOG_DIR", Path.home() / ".aidevops/logs")) / "disk-recovery"


def sweep(volume: str = "") -> None:
    """Share one nonblocking sweep with scheduled preflight. Never relax eligibility."""
    root = Path(os.environ.get("AIDEVOPS_TEMP_DIR", Path.home() / ".aidevops/.agent-workspace/tmp"))
    if not root.exists():
        return
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        identity = os.fstat(fd)
        if volume and identity.st_dev != os.stat(volume).st_dev:
            print("[system-cleanup] skipped=different-volume")
            return
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("[system-cleanup] skipped=running")
            return
        stamp = STATE / f"scratch-{identity.st_dev}-{identity.st_ino}"
        if stamp.is_file() and not stamp.is_symlink() and 0 <= time.time() - stamp.stat().st_mtime < 60:
            print("[system-cleanup] skipped=recent")
            return
        raw = os.environ.get("PULSE_SCRATCH_CLEANUP_MAX_SECONDS", "")
        budget = int(raw) if raw.isdecimal() and 0 < len(raw) <= 6 and int(raw) else 60
        helper = Path(__file__).with_name("task-temp-helper.sh")
        subprocess.run(["bash", str(helper), "cleanup", "--force", "--max-seconds", str(budget)],
                       check=True, pass_fds=(fd,))
        write_text_atomic(stamp, "completed\n")
    finally:
        os.close(fd)


def report(volume: str, reason: str, before: str, after: str) -> None:
    """Called under the async worktree lock, after rechecking the same volume."""
    device = os.stat(volume).st_dev
    state = STATE / f"blocked-{device}"
    advisory = default_advisories_dir() / f"disk-pressure-{device}.advisory"
    if reason == "available":
        for path in (state, advisory):
            if not path.parent.is_symlink() and not path.is_symlink() and path.is_file():
                path.unlink()
        return
    if reason not in ("below-minimum-kb", "below-minimum-percent"):
        return
    if state.is_symlink() or STATE.is_symlink():
        return
    previous = state.read_text(encoding="ascii").strip() if state.is_file() else ""
    if previous == "notified":
        return
    if int(after) > int(before):
        write_text_atomic(state, "progress\n")
        return
    if previous != "stalled":
        write_text_atomic(state, "stalled\n")
        return
    message = (f"Dispatch still blocked: {int(after)} KiB free after repeated cleanup. "
               "Run aidevops cleanup diagnose; review tool-owned caches before manual cleanup.")
    if write_text_atomic(advisory, message + "\n"):
        write_text_atomic(state, "notified\n")
        emit_failure_toast(default_toast_dir(), "Disk recovery stalled", message)
        print("[cleanup-worktrees-async] " + message)


if __name__ == "__main__":
    try:
        {"sweep": sweep, "report": report}[sys.argv[1]](*sys.argv[2:])
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"[disk-recovery] {type(error).__name__}; retrying next pass")
