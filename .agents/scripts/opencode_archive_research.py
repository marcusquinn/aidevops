#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Best-effort completion for one newly created V2 research root (GH#43832)."""

from __future__ import annotations

from contextlib import ExitStack
import fcntl
import os
from pathlib import Path
import re
import secrets
import signal
import sys
import time

from lib.opencode_archive_api import ArchiveAPI, session_id
from lib.opencode_archive_evidence import missing, readonly
from lib.opencode_archive_receipts import generation_lock, snapshot
import opencode_archive_worker as worker


def permitted() -> bool:
    if "0" in (os.getenv("AIDEVOPS_HEADLESS_ARCHIVE_ON_COMPLETE"), os.getenv("AIDEVOPS_AI_RESEARCH_ARCHIVE_ON_COMPLETE")):
        return False
    root = Path(os.getenv("AIDEVOPS_OPENCODE_V2_ROOT") or worker.ROOT)
    data = Path(os.getenv("AIDEVOPS_OPENCODE_V2_DATA_HOME") or root / "data")
    if root != worker.ROOT or data != worker.ROOT / "data":
        return False
    return not worker._archive_root_reason() and worker.enabled()


def prepare() -> str:
    if not permitted():
        return ""
    return f"AI research {time.time_ns() // 1_000_000}-{secrets.token_hex(16)}"


def generation(title: str, directory: Path, start: int, end: int) -> list:
    # No transcript, prompt or bearer data. The unpredictable invocation title
    # must match exactly one new, single-turn, detached root in the managed DB.
    with ExitStack() as stack:
        db = readonly(stack, worker.ROOT / "data/opencode/opencode.db")
        db.execute("BEGIN")
        rows = db.execute("SELECT id, directory FROM session_v2 WHERE title=? LIMIT 2", (title,)).fetchall()
        if len(rows) != 1 or Path(rows[0][1]).resolve() != directory:
            return []
        sid = session_id(rows[0][0])
        if not missing(worker.STATE / f"{sid}.worker"):
            return []
        turns = db.execute(
            "SELECT type FROM session_message WHERE session_id=? AND type IN ('user','synthetic') LIMIT 2",
            (sid,),
        ).fetchall()
        current = snapshot(db, sid)
        if turns != [("user",)] or len(current) != 1:
            return []
        _, created, updated, busy, idle, _, _, last_message, _, last_part = current[0]
        if not start <= created <= busy <= idle <= end or max(updated, last_message, last_part or 0) > end:
            return []
        return current


def matches(row: dict, title: str, original: list) -> bool:
    stamp = row["time"]
    if row.get("parentID") or row.get("title") != title:
        return False
    if any(stamp.get(k) for k in ("viewed", "archived", "suspended", "compacting")):
        return False
    expected = [row["id"], *(stamp.get(k) for k in ("created", "updated", "busy", "idle")), row.get("outcome")]
    return expected == original[0][:6]


def finish(title: str, directory: str) -> None:
    match = re.fullmatch(r"AI research ([0-9]{13})-[0-9a-f]{32}", title)
    if not match or not permitted():
        return
    start, end = int(match[1]), time.time_ns() // 1_000_000
    if not 0 <= end - start <= 100_000:
        return
    path = Path(directory).resolve(strict=True)
    fd = os.open(worker.STATE / ".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "r+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        original = generation(title, path, start, end)
        if not original:
            return
        sid = original[0][0]
        api = ArchiveAPI(worker.ROOT / "state/opencode/service.json")
        if sid in api.protected():
            return
        with generation_lock():
            if not matches(api.session(sid), title, original):
                return
            if permitted() and original == generation(title, path, start, end):
                api.archive(sid)
                worker.record_archive(sid, "research")


if __name__ == "__main__":
    # Bound the entire operation (including locks and the whole ancestor walk).
    signal.alarm(5)
    if sys.argv[1:] == ["prepare"]:
        print(prepare())
    elif len(sys.argv) == 4 and sys.argv[1] == "finish":
        finish(sys.argv[2], sys.argv[3])
