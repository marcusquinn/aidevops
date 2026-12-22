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
from lib.opencode_archive_receipts import completed, generation_lock, save, snapshot_with_reason
from lib.opencode_v2_service_io import read_regular_json


def enabled() -> bool:
    return ENABLED.is_file() and owned(ENABLED) and ENABLED.read_bytes() == b"enabled\n"


def _recorded_reason(stack: ExitStack, sid: str) -> str:
    if not enabled():
        return "policy_disabled"
    if os.getenv("AIDEVOPS_HEADLESS_ARCHIVE_ON_COMPLETE") == "0":
        return "opted_out"
    ledger = readonly(stack, LEDGER)
    if ledger.execute("SELECT 1 FROM worker_sessions WHERE session_id=?", (sid,)).fetchone() is None:
        return "not_in_worker_ledger"
    return ""


def recorded(stack: ExitStack, sid: str) -> bool:
    return _recorded_reason(stack, sid) == ""


def _evaluate_worker_generation(
    stack: ExitStack, db: sqlite3.Connection, sid: str, resume: int
) -> tuple[list[list[int | str]], str]:
    rec_reason = _recorded_reason(stack, sid)
    if rec_reason:
        return [], rec_reason
    generation, snap_reason = snapshot_with_reason(db, sid)
    if not generation:
        return [], snap_reason
    # A seeded copy that never started a fresh turn is not a completion.
    if generation[0][3] < resume:
        return [], "no_turn_after_resume"
    return generation, ""


def record_merge_with_reason(worker_db: Path) -> tuple[str, str]:
    with ExitStack() as stack:
        db = readonly(stack, worker_db)
        roots = db.execute("SELECT id FROM session_v2 WHERE parent_id IS NULL LIMIT 2").fetchall()
        if len(roots) != 1:
            return "", "no_root_session" if not roots else "multiple_root_sessions"
        sid = session_id(roots[0][0])
        if not missing(STATE / f"{sid}.done"):
            return "", "already_done"
        previous = read_regular_json(STATE / f"{sid}.worker") or {}
        resume = previous.get("resume", 0)
        # Never let a failed merge check or opted-out attempt reuse an old
        # completion, or fall through to the extended historical ledger rules.
        save(sid, {"resume": resume})
        generation, reason = _evaluate_worker_generation(stack, db, sid, resume)
    if reason:
        save(sid, {"resume": resume, "reason": reason})
        return "", reason
    save(sid, {"generation": generation, "at": int(time.time() * 1000)})
    return sid, ""


def record_merge(worker_db: Path) -> str:
    return record_merge_with_reason(worker_db)[0]


def archive_now(sid: str) -> str:
    # Receipt precedes network I/O. Contention or an offline owner leaves the
    # exact generation for scheduled retry; never patch a running service's DB.
    with os.fdopen(os.open(STATE / ".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600), "r+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if not enabled():
            return "policy_disabled"
        api = ArchiveAPI(ROOT / "state/opencode/service.json")
        if sid in api.protected():
            return "service_protected"
        with generation_lock():
            if completed(api.session(sid), immediate=True):
                api.archive(sid)
                record_archive(sid, "worker")
                return ""
            return "completion_recheck_failed"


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
        sid, reason = record_merge_with_reason(Path(value).absolute())
    if not sid:
        if reason and reason not in ("policy_disabled", "already_done"):
            print(f"reason={reason}")
        return
    deferred = archive_now(sid)
    if deferred and deferred != "policy_disabled":
        print(f"deferred={deferred}")


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (OSError, ValueError, TypeError, KeyError, HTTPException, sqlite3.Error) as error:
        sys.exit(f"Managed worker archive deferred: {type(error).__name__}")
