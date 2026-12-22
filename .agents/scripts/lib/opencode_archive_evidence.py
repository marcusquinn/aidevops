# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Opt-in retention evidence for managed V2 roots. SQLite is read-only (GH#43433)."""

from __future__ import annotations

from contextlib import ExitStack, closing
import os
from pathlib import Path
import sqlite3
import subprocess  # nosec B404 -- fixed `ps` argv probe only, never a shell

from lib.opencode_archive_policy import LEDGER, ROOT, STATE, exited, owned
from lib.opencode_v2_service_io import read_regular_json

WORKSPACE = Path.home() / ".aidevops/.agent-workspace"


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


def _pid_start_token(pid: int) -> str | None:
    """Return the UTC `ps` start token for a live PID, or None if unavailable."""
    try:
        result = subprocess.run(  # nosec B603 B607 -- fixed ps probe without shell
            ["ps", "-o", "lstart=", "-p", str(pid)],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
            env={**os.environ, "LC_ALL": "C", "TZ": "UTC"},
        )
    except (OSError, subprocess.SubprocessError):
        return None
    text = " ".join(result.stdout.split())
    return f"ps:{text}" if result.returncode == 0 and text else None


def _headless_presence_detached(data: dict) -> bool:
    """Return True when a headless presence payload's PID exited or was recycled."""
    pid = data.get("pid")
    if exited(pid):
        return True
    token = data.get("start_token")
    if not isinstance(token, str) or not token.startswith("ps:") or type(pid) is not int or pid < 2:
        return False
    live_token = _pid_start_token(pid)
    return bool(live_token and live_token != token)


def presence_detached(path: Path) -> bool:
    """Return True when no live client owns a session-bus presence record (GH#43481)."""
    if missing(path):
        return True
    if not owned(path) or not path.is_file():
        return False
    data = read_regular_json(path)
    return bool(data and data.get("kind") == "headless" and _headless_presence_detached(data))


class ArchiveEvidence:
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
        return self.ended_run(path, require_record)

    def ended_run(self, path: Path, require_record: bool = True) -> bool:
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
               AND NOT EXISTS (SELECT 1 FROM session_v2 WHERE fork_session_id=?)""",
            (sid, sid),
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

    def protected(self, sid: str) -> bool:
        if not all(owned(p) and p.is_dir() for p in (self.presence, self.recovery)):
            raise ValueError("unsafe client evidence")
        if not presence_detached(self.presence / f"{sid}.json"):
            return True
        guards = (STATE / f"{sid}.close", STATE / f"{sid}.done")
        if not all(missing(p) for p in guards):
            return True
        return self.ledger.execute("SELECT 1 FROM provider_sessions WHERE session_id=?", (sid,)).fetchone() is not None

    def recorded(self, sid: str) -> int | None:
        worker = self.ledger.execute(
            "SELECT strftime('%s', recorded_at) FROM worker_sessions WHERE session_id=?", (sid,)
        ).fetchone()
        if not worker:
            return None
        # Zero distinguishes an invalid record (never eligible) from no record.
        return int(worker[0]) * 1000 + 999 if worker[0] else 0
