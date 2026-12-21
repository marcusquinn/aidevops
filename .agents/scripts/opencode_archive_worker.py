#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Managed V2 headless merge and resume hooks, including Pulse (GH#43454)."""

from __future__ import annotations

from contextlib import ExitStack
import fcntl
from http.client import HTTPException
import os
from pathlib import Path
import sqlite3
import sys
import time

from lib.opencode_archive_api import ArchiveAPI, session_id
from lib.opencode_archive_evidence import missing, readonly
from lib.opencode_archive_policy import ENABLED, LEDGER, ROOT, STATE, owned, record_archive
from lib.opencode_archive_receipts import completed, generation_lock, save, snapshot
from lib.opencode_v2_service_io import read_regular_json


def enabled() -> bool:
    return ENABLED.is_file() and owned(ENABLED) and ENABLED.read_bytes() == b"enabled\n"


def recorded(stack: ExitStack, sid: str) -> bool:
    if not enabled() or os.getenv("AIDEVOPS_HEADLESS_ARCHIVE_ON_COMPLETE") == "0":
        return False
    ledger = readonly(stack, LEDGER)
    return ledger.execute("SELECT 1 FROM worker_sessions WHERE session_id=?", (sid,)).fetchone() is not None


def record_merge(worker_db: Path) -> str:
    with ExitStack() as stack:
        db = readonly(stack, worker_db)
        roots = db.execute("SELECT id FROM session_v2 WHERE parent_id IS NULL LIMIT 2").fetchall()
        if len(roots) != 1:
            return ""
        sid = session_id(roots[0][0])
        if not missing(STATE / f"{sid}.done"):
            return ""
        previous = read_regular_json(STATE / f"{sid}.worker") or {}
        # Never let a failed merge check or opted-out attempt reuse an old
        # completion, or fall through to the extended historical ledger rules.
        save(sid, {"resume": previous.get("resume", 0)})
        if not recorded(stack, sid):
            return ""
        generation = snapshot(db, sid)
    # A seeded copy that never started a fresh turn is not a completion.
    if not generation or generation[0][3] < previous.get("resume", 0):
        return ""
    save(sid, {"generation": generation, "at": int(time.time() * 1000)})
    return sid


def archive_now(sid: str) -> None:
    # Receipt precedes network I/O. Contention or an offline owner leaves the
    # exact generation for scheduled retry; never patch a running service's DB.
    with os.fdopen(os.open(STATE / ".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600), "r+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if not enabled():
            return
        api = ArchiveAPI(ROOT / "state/opencode/service.json")
        if sid in api.protected():
            return
        with generation_lock():
            if completed(api.session(sid), immediate=True):
                api.archive(sid)
                record_archive(sid, "worker")


def main(action: str, value: str) -> None:
    if not owned(ROOT) or not STATE.is_dir() or not owned(STATE):
        return
    with generation_lock():
        if action == "resume":
            sid = session_id(value)
            if missing(STATE / f"{sid}.done"):
                save(sid, {"resume": int(time.time() * 1000)})
            return
        if action != "merged":
            raise ValueError("unknown archive hook")
        sid = record_merge(Path(value).absolute())
    if sid:
        archive_now(sid)


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (OSError, ValueError, TypeError, KeyError, HTTPException, sqlite3.Error) as error:
        sys.exit(f"Managed worker archive deferred: {type(error).__name__}")
