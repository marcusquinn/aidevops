# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Require recorded completion or positive Tabby exit intent, never absence alone."""

from __future__ import annotations

import os
from pathlib import Path
import sqlite3
import time

from lib.opencode_archive_api import session_id
from lib.opencode_v2_service_io import read_regular_json

ROOT = Path.home() / ".aidevops/runtimes/opencode-v2"
STATE = ROOT / "archive-sync"
ENABLED = STATE / "enabled"
LEDGER = Path.home() / ".aidevops/.agent-workspace/headless-runtime/state.db"


def owned(path: Path) -> bool:
    st = path.lstat()
    return path.resolve() == path and st.st_uid == os.getuid() and not st.st_mode & 0o022


def workers() -> dict[str, int]:
    if os.getenv("AIDEVOPS_HEADLESS_ARCHIVE_ON_COMPLETE") == "0" or not LEDGER.is_file():
        return {}
    if not owned(LEDGER):
        raise ValueError("unsafe worker ledger")
    # provider_sessions is a resume mapping, not evidence a worker completed.
    db = sqlite3.connect(LEDGER.as_uri() + "?mode=ro", uri=True, timeout=2)
    try:
        if not db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='worker_sessions'").fetchone():
            return {}
        rows = db.execute("SELECT session_id, strftime('%s', recorded_at) FROM worker_sessions")
        return {sid: int(stamp) * 1000 + 999 for sid, stamp in rows if stamp}
    finally:
        db.close()


def record_archive(sid: str, kind: str) -> None:
    # Only after native readback. A later manual restore must survive a tick.
    done = STATE / f"{session_id(sid)}.done"
    if not os.path.lexists(done):
        with done.open("x") as stream:
            stream.write(f"{kind} {int(time.time())}\n")
    (STATE / f"{sid}.worker").unlink(missing_ok=True)
    if kind == "tabby":
        (STATE / f"{sid}.close").unlink(missing_ok=True)


def exited(pid: int) -> bool:
    if type(pid) is not int or pid < 2:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


def deliberate(row: dict, marker: Path) -> bool:
    if not marker.is_file() or not owned(marker):
        return False
    receipt = read_regular_json(marker) or {}
    at = receipt.get("at", 0)
    if not 120_000 <= time.time() * 1000 - at <= 86_400_000:
        return False
    stamp = row["time"]
    if stamp["updated"] != receipt.get("updated") or stamp.get("viewed", 0) > at:
        return False
    return max(stamp.get("idle", 0), stamp.get("busy", 0)) <= at and exited(receipt.get("pid"))


def deliberate_exit(row: dict) -> bool:
    sid = session_id(row["id"])
    if row.get("parentID") or row["time"].get("archived") or row["time"].get("suspended"):
        return False
    return deliberate(row, STATE / f"{sid}.close")
