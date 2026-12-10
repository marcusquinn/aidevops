"""Derived-state persistence shared by the incremental session-time collectors.

t19433 / GH#40628. See session_time_incremental.py for the collection design.
"""

from __future__ import annotations

import json
import os
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable

# Rebuild aggregates folded before cross-chunk message ordering was tracked.
STATE_VERSION = 2
STALE_TEMP_AGE_S = 3600


@dataclass
class Scan:
    """Per-run parameters shared by every source scan."""

    since: int
    now: int
    deadline: float
    checkpoint: Callable[[], None]
    # Failure reasons of session sources this run could not read.
    failures: set = field(default_factory=set)
    # Sources that did not reach their head during this run (for diagnostics).
    incomplete_sources: list = field(default_factory=list)

    def expired(self):
        return time.monotonic() > self.deadline


def empty_state():
    return {"version": STATE_VERSION, "sessions": {}, "obs": {}}


def load_state(path):
    try:
        loaded = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return empty_state()
    if not isinstance(loaded, dict) or loaded.get("version") != STATE_VERSION:
        return empty_state()
    loaded.setdefault("sessions", {})
    loaded.setdefault("obs", {})
    return loaded


def cleanup_stale_temps(target):
    """Remove orphaned temp files left behind by interrupted state writes."""
    prefix = f".{target.name}."
    cutoff = time.time() - STALE_TEMP_AGE_S
    try:
        entries = list(target.parent.iterdir())
    except OSError:
        return
    for candidate in entries:
        if not candidate.name.startswith(prefix) or candidate.is_symlink():
            continue
        try:
            if candidate.lstat().st_mtime < cutoff:
                candidate.unlink()
        except OSError:
            continue


def save_state(path, state):
    target = Path(path)
    if target.is_symlink() or not target.parent.is_dir():
        raise OSError("session-time state path is not a safe regular-file target")
    cleanup_stale_temps(target)
    handle, temporary = tempfile.mkstemp(prefix=f".{target.name}.", dir=target.parent)
    try:
        os.fchmod(handle, 0o600)
        with os.fdopen(handle, "w", encoding="utf-8") as stream:
            json.dump(state, stream, separators=(",", ":"))
        os.replace(temporary, target)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def file_identity(db_path):
    stat = db_path.stat()
    return [stat.st_size, stat.st_mtime_ns]


def file_meta(db_path):
    """Return ([size, mtime_ns], inode) for archive identity and append checks."""
    stat = db_path.stat()
    return [stat.st_size, stat.st_mtime_ns], stat.st_ino


def live_db_meta(db_path):
    """Return ([size, mtime_ns, wal_size, wal_mtime_ns], inode, latest_mtime_ms) for settled DB skipping."""
    stat = db_path.stat()
    wal_size, wal_mtime_ns = 0, 0
    wal = Path(f"{db_path}-wal")
    if wal.is_file() and not wal.is_symlink():
        try:
            wstat = wal.stat()
            wal_size, wal_mtime_ns = wstat.st_size, wstat.st_mtime_ns
        except OSError:
            pass
    latest_mtime_ms = max(stat.st_mtime_ns, wal_mtime_ns) // 1_000_000
    return [stat.st_size, stat.st_mtime_ns, wal_size, wal_mtime_ns], stat.st_ino, latest_mtime_ms


def _bucket_snapshot_rows(sessions_all, obs_all, roots):
    """Group deduplicated session and observability rows into matching roots."""
    from session_time_common import path_matches

    dirs = {row.get("directory") or "" for row in sessions_all}
    dirs.update(row.get("directory") or "" for row in obs_all.values())
    if roots == [""]:
        dir_map = {directory: roots for directory in dirs}
    else:
        dir_map = {
            directory: [root for root in roots if path_matches(directory, root)]
            for directory in dirs
        }
    sessions_by_root = {root: [] for root in roots}
    for row in sessions_all:
        for root in dir_map[row.get("directory") or ""]:
            sessions_by_root[root].append(row)
    obs_by_root = {root: {} for root in roots}
    for session_id, row in obs_all.items():
        for root in dir_map[row.get("directory") or ""]:
            obs_by_root[root][session_id] = row
    return sessions_by_root, obs_by_root


def _snapshot_max_age():
    try:
        return float(os.environ.get("AIDEVOPS_SESSION_TIME_STATE_MAX_AGE_SECONDS", "86400"))
    except ValueError:
        return 86400.0


def _load_fresh_snapshot_state(state_file, explicit_db):
    """Return validated non-empty snapshot state, or None when unusable."""
    if not state_file or explicit_db or os.environ.get("AIDEVOPS_SESSION_TIME_STATE_SNAPSHOT") != "1":
        return None
    path = Path(state_file)
    if path.is_symlink() or not path.is_file():
        return None
    try:
        age = time.time() - path.stat().st_mtime
    except OSError:
        return None
    max_age = _snapshot_max_age()
    if max_age > 0 and (age < 0 or age > max_age):
        return None
    state = load_state(path)
    return state if (state["sessions"] or state["obs"]) else None


def maybe_collect_snapshot(state_file, explicit_db, roots, since, now):
    """Return read-only multi-root population from a fresh incremental state file.

    Enabled when AIDEVOPS_SESSION_TIME_STATE_SNAPSHOT=1 and state_file points to
    a fresh regular state file maintained by the hourly profile routine. Returns
    None when disabled, missing, stale, or empty so callers run live SQLite scans.
    """
    state = _load_fresh_snapshot_state(state_file, explicit_db)
    if state is None:
        return None
    from session_time_incremental import entry_rows
    from session_time_incremental_obs import clipped_obs_rows

    sessions_all, seen = [], set()
    for entry in state["sessions"].values():
        for row in entry_rows(entry):
            if row["session_id"] not in seen:
                sessions_all.append(row)
                seen.add(row["session_id"])
    scan = Scan(since, now, time.monotonic() + 60.0, lambda: None)
    obs_all = {}
    for entry in state["obs"].values():
        obs_all.update(clipped_obs_rows(entry.get("rows", {}), scan))
    sessions_by_root, obs_by_root = _bucket_snapshot_rows(sessions_all, obs_all, roots)
    has_sessions = bool(state["sessions"])
    return {
        "sessions": sessions_by_root,
        "session_ok": {root: has_sessions for root in roots},
        "skipped": {root: 0 for root in roots},
        "obs_rows": obs_by_root,
        "obs_ok": bool(state["obs"]),
        "obs_skipped": {root: 0 for root in roots},
        "complete": True,
        "session_failure": None,
    }
