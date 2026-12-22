# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Bind a managed worker completion to its exact imported generation (GH#43454)."""

from __future__ import annotations

from collections.abc import Iterator
from contextlib import ExitStack, contextmanager
import fcntl
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import time

from lib.opencode_archive_api import session_id
from lib.opencode_archive_evidence import WORKSPACE, missing, presence_detached, readonly
from lib.opencode_archive_policy import ROOT, STATE, owned
from lib.opencode_v2_service_io import read_regular_json

_GUARD_NAMES = (
    "time_viewed",
    "time_archived",
    "time_suspended",
    "time_compacting",
    "fork_session_id",
    "share_url",
    "revert",
)


@contextmanager
def generation_lock() -> Iterator[None]:
    # Serialize seeding against just the final recheck/PATCH, never an entire
    # maintenance scan. A resume either invalidates first or sees the archive.
    fd = os.open(STATE / ".generation.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "r+") as stream:
        fcntl.flock(stream, fcntl.LOCK_EX)
        yield


def save(sid: str, data: dict) -> None:
    target = STATE / f"{session_id(sid)}.worker"
    with tempfile.NamedTemporaryFile(dir=STATE, mode="w", delete=False) as stream:
        try:
            json.dump(data, stream)
            stream.flush()
            os.replace(stream.name, target)
        finally:
            Path(stream.name).unlink(missing_ok=True)


def detached_reason(sid: str) -> str:
    bus = Path(os.getenv("AIDEVOPS_SESSION_BUS_DIR") or WORKSPACE / "state/session-bus")
    work = Path(os.getenv("AIDEVOPS_WORK_DIR") or WORKSPACE / "work")
    if not presence_detached(bus / "presence" / f"{sid}.json"):
        return "presence_live"
    checks = (
        (work / "opencode-tabby-recovery" / sid, "tabby_recovery"),
        (STATE / f"{sid}.done", "already_done"),
        (STATE / f"{sid}.close", "tabby_close"),
    )
    for path, reason in checks:
        if not missing(path):
            return reason
    return ""


def detached(sid: str) -> bool:
    return detached_reason(sid) == ""


def _row_guard_reason(guards: list) -> str:
    for name, value in zip(_GUARD_NAMES, guards, strict=True):
        if value is not None:
            return f"guard_{name}"
    return ""


def _row_completion_reason(busy: object, idle: object, outcome: object) -> str:
    if not busy or not idle:
        return "missing_busy_or_idle"
    if idle < busy:
        return "idle_before_busy"
    if outcome not in ("succeeded", "failed"):
        return "outcome_not_terminal"
    return ""


def snapshot_with_reason(db: sqlite3.Connection, sid: str) -> tuple[list, str]:
    # No transcript or directory names in receipts. A changed message, part,
    # child or execution timestamp invalidates the entire retired generation.
    rows = db.execute(
        """SELECT id, parent_id, time_created, time_updated, time_busy, time_idle, idle_outcome,
                  time_viewed, time_archived, time_suspended, time_compacting, fork_session_id, share_url, revert
           FROM session_v2 WHERE id=? OR parent_id=? ORDER BY parent_id, id""", (sid, sid),
    ).fetchall()
    if not rows or rows[0][:2] != (sid, None):
        return [], "root_row_missing"
    result = []
    for key, parent, created, updated, busy, idle, outcome, *guards in rows:
        prefix = "child_" if parent is not None else ""
        reason = (
            _row_guard_reason(guards)
            or detached_reason(session_id(key))
            or _row_completion_reason(busy, idle, outcome)
        )
        if reason:
            return [], f"{prefix}{reason}"
        activity, activity_reason = activity_stamp_with_reason(db, key, parent)
        if not activity:
            return [], f"{prefix}{activity_reason}"
        result.append([key, created, updated, busy, idle, outcome, *activity])
    return result, ""


def snapshot(db: sqlite3.Connection, sid: str) -> list:
    return snapshot_with_reason(db, sid)[0]


def activity_stamp_with_reason(db: sqlite3.Connection, key: str, parent: str | None) -> tuple[tuple, str]:
    # Pending input, forks and deeper trees are ambiguous. Do not consume them.
    if db.execute(
        """SELECT 1 FROM session_inbox WHERE session_id=?
           UNION ALL SELECT 1 FROM session_v2 WHERE fork_session_id=? OR (parent_id=? AND ? IS NOT NULL)
           LIMIT 1""", (key, key, key, parent),
    ).fetchone():
        return (), "pending_inbox_or_fork"
    messages = db.execute(
        "SELECT count(*), max(max(time_created,time_updated)) FROM session_message WHERE session_id=?", (key,),
    ).fetchone()
    parts = db.execute(
        "SELECT count(*), max(max(time_created,time_updated)) FROM session_part WHERE session_id=?", (key,),
    ).fetchone()
    if not (messages[0] and messages[1]):
        return (), "missing_messages"
    return (*messages, *parts), ""


def activity_stamp(db: sqlite3.Connection, key: str, parent: str | None) -> tuple:
    return activity_stamp_with_reason(db, key, parent)[0]


def completed(row: dict, *, immediate: bool = False) -> bool:
    sid = session_id(row["id"])
    path = STATE / f"{sid}.worker"
    if not path.is_file() or not owned(path) or row.get("parentID"):
        return False
    receipt = read_regular_json(path) or {}
    at = receipt.get("at")
    if type(at) is not int or not 0 < at <= time.time() * 1000 - (0 if immediate else 7_200_000):
        return False
    stamp = row["time"]
    if any(stamp.get(k) for k in ("viewed", "archived", "suspended", "compacting")):
        return False
    with ExitStack() as stack:
        current = snapshot(readonly(stack, ROOT / "data/opencode/opencode.db"), sid)
    expected = [sid, *(stamp.get(k) for k in ("created", "updated", "busy", "idle")), row.get("outcome")]
    return bool(current and current[0][:6] == expected and current == receipt.get("generation"))
