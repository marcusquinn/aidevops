# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Opt-in retention evidence for managed V2 roots. SQLite is read-only (GH#43433)."""

from __future__ import annotations

from contextlib import ExitStack, closing
import os
from pathlib import Path
import sqlite3
import time

from lib.opencode_archive_api import session_id
from lib.opencode_archive_policy import LEDGER, ROOT, STATE, owned
from lib.opencode_v2_service_io import read_regular_json

DAY = 86_400_000
WORKSPACE = Path.home() / ".aidevops/.agent-workspace"
EXTENDED = STATE / "extended"


def readonly(stack: ExitStack, path: Path) -> sqlite3.Connection:
    if not owned(path) or not path.is_file():
        raise ValueError("unsafe archive evidence")
    db = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=2)
    return stack.enter_context(closing(db))


def missing(path: Path) -> bool:
    # Permission errors, symlinks and inaccessible mounts are not retirement.
    try:
        path.lstat()
    except FileNotFoundError:
        return True
    return False


class Retention:
    def __init__(self, stack: ExitStack):
        self.history = readonly(stack, ROOT / "data/opencode/opencode.db")
        self.ledger = readonly(stack, LEDGER)
        self.lifecycle = readonly(stack, WORKSPACE / "worker-lifecycle/registry.sqlite3")
        self.presence = Path(os.getenv("AIDEVOPS_SESSION_BUS_DIR") or WORKSPACE / "state/session-bus") / "presence"
        self.recovery = Path(os.getenv("AIDEVOPS_WORK_DIR") or WORKSPACE / "work") / "opencode-tabby-recovery"
        self.worktrees = Path(os.getenv("AIDEVOPS_WORKTREE_BASE_DIR") or Path.home() / "Git/_worktrees")
        self.version = None
        self.ended: dict[str, int] = {}

    def retired(self, path: Path, require_record: bool) -> bool:
        if not path.is_absolute() or ".." in path.parts:
            return False
        if path.parent == self.worktrees:
            if not self.worktrees.is_dir():
                return False
        elif WORKSPACE not in path.parents:
            return False
        if not missing(path):
            return False
        # Refresh the unindexed lifecycle join when another process commits.
        version = self.lifecycle.execute("PRAGMA data_version").fetchone()
        if self.version != version:
            self.ended = dict(self.lifecycle.execute(
                """SELECT path, MIN(state IS 'ended') FROM generations
                   JOIN bindings USING(generation_id) JOIN runs USING(run_id) GROUP BY path"""
            ))
            self.version = version
        # Empty roots and known Tabby conversations can predate the registry.
        return bool(self.ended.get(str(path), not require_record))

    def history_counts(self, row: dict) -> tuple[int, int, int] | None:
        sid, stamp = row["id"], row["time"]
        # Reconcile the actual service root with its local history. Never read
        # transcript payloads. An unknown schema or mismatched row cannot qualify.
        record = self.history.execute(
            """SELECT directory, time_created, time_updated, time_viewed, time_busy, time_idle, idle_outcome
               FROM session_v2 WHERE id=? AND parent_id IS NULL AND fork_session_id IS NULL
               AND time_archived IS NULL AND time_suspended IS NULL AND time_compacting IS NULL
               AND share_url IS NULL AND revert IS NULL
               AND NOT EXISTS (SELECT 1 FROM session_v2 WHERE parent_id=? OR fork_session_id=?)
               AND NOT EXISTS (SELECT 1 FROM session_inbox WHERE session_id=?)""",
            (sid, sid, sid, sid),
        ).fetchone()
        times = tuple(stamp.get(k) for k in ("created", "updated", "viewed", "busy", "idle"))
        if record != (row["location"]["directory"], *times, row.get("outcome")):
            return None
        total, users, latest = self.history.execute(
            """SELECT COUNT(*), COUNT(CASE WHEN type='user' THEN 1 END),
                      MAX(MAX(time_created, time_updated)) FROM session_message WHERE session_id=?""",
            (sid,),
        ).fetchone()
        if total and not latest:
            return None
        return total, users, latest or 0

    def recovery_time(self, sid: str) -> float | None:
        marker = self.recovery / sid / "recovery.json"
        if missing(marker.parent):
            return 0
        if not owned(marker.parent) or missing(marker) or not owned(marker) or not marker.is_file():
            return None
        data = read_regular_json(marker) or {}
        if data.get("session_id") != sid or data.get("runtime") != "v2":
            return None
        return max(marker.stat().st_mtime, marker.parent.stat().st_mtime) * 1000

    def reason(self, row: dict) -> str:
        sid, stamp = session_id(row["id"]), row["time"]
        now = time.time() * 1000
        if row.get("parentID") or not stamp.get("created") or not stamp.get("updated"):
            return ""
        if stamp.get("archived") or stamp.get("suspended") or stamp.get("compacting"):
            return ""
        if stamp.get("busy") and stamp.get("idle", 0) <= stamp["busy"]:
            return ""
        last = max(stamp.values())
        if last >= now - 7 * DAY or not missing(STATE / f"{sid}.done"):
            return ""
        if not all(owned(p) and p.is_dir() for p in (self.presence, self.recovery)):
            raise ValueError("unsafe client evidence")
        if not missing(self.presence / f"{sid}.json") or not missing(STATE / f"{sid}.close"):
            return ""
        if self.ledger.execute("SELECT 1 FROM provider_sessions WHERE session_id=?", (sid,)).fetchone():
            return ""
        recovery = self.recovery_time(sid)
        counts = self.history_counts(row)
        if recovery is None or counts is None:
            return ""
        total, users, latest = counts
        quiet = now - max(last, recovery, latest)
        if quiet <= 7 * DAY:
            return ""
        return self.category(row, bool(recovery), total, users, quiet)

    def category(self, row: dict, tabby: bool, total: int, users: int, quiet: float) -> str:
        sid, stamp = row["id"], row["time"]
        path, outcome = Path(row["location"]["directory"]), row.get("outcome")
        worker = self.ledger.execute(
            "SELECT strftime('%s', recorded_at) FROM worker_sessions WHERE session_id=?", (sid,)
        ).fetchone()
        opt_out = os.getenv("AIDEVOPS_HEADLESS_ARCHIVE_ON_COMPLETE") == "0"
        if worker:
            if opt_out or tabby or stamp.get("viewed") or not worker[0]:
                return ""
            if int(worker[0]) * 1000 + 999 >= time.time() * 1000 - 7 * DAY:
                return ""
            if outcome == "failed" and stamp.get("busy") and self.retired(path, True):
                return "failed-worker"
            return ""
        if tabby or stamp.get("viewed"):
            if tabby and users and outcome == "succeeded" and path.parent == self.worktrees and self.retired(path, False):
                return "retired-tabby"
            return "interactive-30d" if users and quiet > 30 * DAY else ""
        if opt_out:
            return ""
        if not total and not row.get("title") and not outcome and not stamp.get("busy"):
            return "empty" if self.retired(path, False) else ""
        if users == 1 and outcome == "succeeded" and stamp.get("idle") and self.retired(path, True):
            return "single-prompt"
        return ""
