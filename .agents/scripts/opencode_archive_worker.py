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
import stat
import sys
import time

from lib.opencode_archive_api import ArchiveAPI, session_id
from lib.opencode_archive_evidence import missing, readonly
from lib.opencode_archive_policy import ENABLED, LEDGER, ROOT, STATE, owned, record_archive
from lib.opencode_archive_receipts import completed, generation_lock, save, snapshot_with_reason
from lib.opencode_v2_service_io import read_regular_json

_DEFER_REASON_CODES = {
    "unsafe archive evidence": "unsafe_archive_evidence",
    "managed V2 loopback service unavailable": "service_unavailable",
    "managed service identity changed": "service_identity_changed",
    "unavailable or oversized V2 response": "service_response_invalid",
    "session identity changed": "session_identity_changed",
    "archive request not accepted": "archive_request_rejected",
    "archive not confirmed by service": "archive_not_confirmed",
    "invalid session identity": "invalid_session_id",
    "unknown archive hook": "unknown_archive_hook",
}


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


def _worker_db_reason(worker_db: Path) -> str:
    # #aidevops:trust-boundary: classify unsafe worker DB paths before readonly()
    # so logs distinguish symlink/mode/owner rejections without leaking paths.
    try:
        st = worker_db.lstat()
    except FileNotFoundError:
        return "worker_db_missing"
    except OSError:
        return "worker_db_unreadable"
    checks = (
        (stat.S_ISLNK(st.st_mode), "worker_db_symlink"),
        (not stat.S_ISREG(st.st_mode), "worker_db_not_file"),
        (st.st_uid != os.getuid(), "worker_db_wrong_owner"),
        (bool(st.st_mode & 0o022), "worker_db_writable_mode"),
        (worker_db.resolve() != worker_db, "worker_db_symlink_ancestor"),
    )
    return next((reason for failed, reason in checks if failed), "")


def _archive_root_reason() -> str:
    if not ROOT.exists() and not ROOT.is_symlink():
        reason = "root_absent"
    elif not owned(ROOT):
        reason = "root_not_owned"
    elif not STATE.exists() and not STATE.is_symlink():
        reason = "state_absent"
    elif not STATE.is_dir() or not owned(STATE):
        reason = "state_not_owned"
    else:
        reason = ""
    return reason


def _format_deferral(error: Exception) -> str:
    code = _DEFER_REASON_CODES.get(str(error)) if isinstance(error, ValueError) else None
    suffix = f" ({code})" if code else ""
    return f"Managed worker archive deferred: {type(error).__name__}{suffix}"


def _resolve_merge_root(
    stack: ExitStack, worker_db: Path
) -> tuple[sqlite3.Connection | None, str, str]:
    db_reason = _worker_db_reason(worker_db)
    if db_reason:
        return None, "", db_reason
    db = readonly(stack, worker_db)
    roots = db.execute("SELECT id FROM session_v2 WHERE parent_id IS NULL LIMIT 2").fetchall()
    if len(roots) != 1:
        return None, "", "no_root_session" if not roots else "multiple_root_sessions"
    sid = session_id(roots[0][0])
    return (None, "", "already_done") if not missing(STATE / f"{sid}.done") else (db, sid, "")


def record_merge_with_reason(worker_db: Path) -> tuple[str, str]:
    with ExitStack() as stack:
        db, sid, reason = _resolve_merge_root(stack, worker_db)
        if db is None:
            return "", reason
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
    root_reason = _archive_root_reason()
    if root_reason:
        if action == "merged" and root_reason != "state_absent":
            print(f"reason={root_reason}")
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
        sys.exit(_format_deferral(error))
