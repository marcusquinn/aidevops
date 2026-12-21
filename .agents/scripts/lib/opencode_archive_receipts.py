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
from lib.opencode_archive_evidence import WORKSPACE, missing, readonly
from lib.opencode_archive_policy import ROOT, STATE, owned
from lib.opencode_v2_service_io import read_regular_json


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


def detached(sid: str) -> bool:
    bus = Path(os.getenv("AIDEVOPS_SESSION_BUS_DIR") or WORKSPACE / "state/session-bus")
    work = Path(os.getenv("AIDEVOPS_WORK_DIR") or WORKSPACE / "work")
    clients = (bus / "presence" / f"{sid}.json", work / "opencode-tabby-recovery" / sid)
    return all(missing(p) for p in (*clients, STATE / f"{sid}.done", STATE / f"{sid}.close"))


def snapshot(db: sqlite3.Connection, sid: str) -> list:
    # No transcript or directory names in receipts. A changed message, part,
    # child or execution timestamp invalidates the entire retired generation.
    rows = db.execute(
        """SELECT id, parent_id, time_created, time_updated, time_busy, time_idle, idle_outcome,
                  time_viewed, time_archived, time_suspended, time_compacting, fork_session_id, share_url, revert
           FROM session_v2 WHERE id=? OR parent_id=? ORDER BY parent_id, id""", (sid, sid),
    ).fetchall()
    if not rows or rows[0][:2] != (sid, None):
        return []
    result = []
    for key, parent, created, updated, busy, idle, outcome, *guards in rows:
        if any(v is not None for v in guards) or not detached(session_id(key)):
            return []
        if not busy or not idle or idle <= busy or outcome not in ("succeeded", "failed"):
            return []
        activity = activity_stamp(db, key, parent)
        if not activity:
            return []
        result.append([key, created, updated, busy, idle, outcome, *activity])
    return result


def activity_stamp(db: sqlite3.Connection, key: str, parent: str | None) -> tuple:
    # Pending input, forks and deeper trees are ambiguous. Do not consume them.
    if db.execute(
        """SELECT 1 FROM session_inbox WHERE session_id=?
           UNION ALL SELECT 1 FROM session_v2 WHERE fork_session_id=? OR (parent_id=? AND ? IS NOT NULL)
           LIMIT 1""", (key, key, key, parent),
    ).fetchone():
        return ()
    messages = db.execute(
        "SELECT count(*), max(max(time_created,time_updated)) FROM session_message WHERE session_id=?", (key,),
    ).fetchone()
    parts = db.execute(
        "SELECT count(*), max(max(time_created,time_updated)) FROM session_part WHERE session_id=?", (key,),
    ).fetchone()
    return (*messages, *parts) if messages[0] and messages[1] else ()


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
