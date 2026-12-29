#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Report sustained disk refusal after Pulse recovery (GH#43823)."""

import os
from pathlib import Path
import sys

from lib.opencode_v2_restart_io import (
    default_advisories_dir, default_toast_dir, emit_failure_toast, write_text_atomic,
)

STATE = Path(os.environ.get("AIDEVOPS_LOG_DIR", Path.home() / ".aidevops/logs")) / "disk-recovery"


def record_refusal(state: Path, advisory: Path, before: int, after: int) -> None:
    previous = state.read_text(encoding="ascii").strip() if state.is_file() else ""
    if previous == "notified":
        return
    if after > before:
        write_text_atomic(state, "progress\n")
        return
    if previous != "stalled":
        write_text_atomic(state, "stalled\n")
        return
    message = (f"Dispatch still blocked: {after} KiB free after repeated cleanup. "
               "Run aidevops cleanup diagnose; review tool-owned caches before manual cleanup.")
    if write_text_atomic(advisory, message + "\n"):
        write_text_atomic(state, "notified\n")
        emit_failure_toast(default_toast_dir(), "Disk recovery stalled", message)
        print("[cleanup-worktrees-async] " + message)


def report(volume: str, reason: str, before: str, after: str) -> None:
    """Called under the async worktree lock, after rechecking the same volume."""
    device = os.stat(volume).st_dev
    state = STATE / f"blocked-{device}"
    advisory = default_advisories_dir() / f"disk-pressure-{device}.advisory"
    if any(path.parent.is_symlink() or path.is_symlink() for path in (state, advisory)):
        return
    if reason == "available":
        for path in (state, advisory):
            if path.is_file():
                path.unlink()
    elif reason in ("below-minimum-kb", "below-minimum-percent"):
        record_refusal(state, advisory, int(before), int(after))


if __name__ == "__main__":
    try:
        if len(sys.argv) == 6 and sys.argv[1] == "report":
            report(*sys.argv[2:])
    except (OSError, ValueError) as error:
        sys.exit(f"[disk-recovery] {type(error).__name__}; retrying next pass")
