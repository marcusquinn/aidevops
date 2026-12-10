"""Derived-state persistence shared by the incremental session-time collectors.

t19433 / GH#40628. See session_time_incremental.py for the collection design.
"""

from __future__ import annotations

import hashlib
import json
import os
import sqlite3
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
    return TrackedState({"version": STATE_VERSION, "sessions": {}, "obs": {}})


class TrackedState(dict):
    """State dict that remembers what the SQLite store already holds.

    `_persisted` maps (kind, source) to {"meta": digest, "items": {(field, key): digest}}
    so save_state writes only rows whose serialised value changed.
    """

    _persisted = None


KINDS = ("sessions", "obs")
SCHEMA_SQL = (
    "CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT)",
    "CREATE TABLE IF NOT EXISTS sources (kind TEXT NOT NULL, source TEXT NOT NULL, meta TEXT NOT NULL, "
    "PRIMARY KEY (kind, source))",
    "CREATE TABLE IF NOT EXISTS items (kind TEXT NOT NULL, source TEXT NOT NULL, field TEXT NOT NULL, "
    "item_key TEXT NOT NULL, data TEXT NOT NULL, PRIMARY KEY (kind, source, field, item_key))",
)


def state_db_path(path):
    """SQLite store for a state path: `.db`/`.sqlite` as-is, else a sibling `.db`."""
    target = Path(path)
    if target.suffix in (".db", ".sqlite"):
        return target
    return target.with_suffix(".db")


def _connect(db_path):
    target = Path(db_path)
    if target.is_symlink() or not target.parent.is_dir():
        raise OSError("session-time state path is not a safe regular-file target")
    existed = target.exists()
    connection = sqlite3.connect(str(target), timeout=5.0)
    try:
        if not existed:
            os.chmod(target, 0o600)
        connection.execute("PRAGMA journal_mode=WAL")
        connection.execute("PRAGMA busy_timeout=5000")
        connection.execute("PRAGMA synchronous=NORMAL")
        for statement in SCHEMA_SQL:
            connection.execute(statement)
        connection.commit()
    except sqlite3.Error:
        connection.close()
        raise
    return connection


def _dumps(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=True)


def _digest(text):
    return hashlib.blake2b(text.encode("utf-8"), digest_size=8).digest()


def _split_entry(entry):
    """Split a source entry into scalar metadata and per-item dict rows."""
    meta, items = {}, {}
    for field_name, value in entry.items():
        if isinstance(value, dict) and field_name in ("sessions", "rows", "generations"):
            if field_name == "generations":
                meta[field_name] = sorted(value)
                for generation, generation_entry in value.items():
                    meta_g, items_g = _split_entry(generation_entry)
                    items[(f"generation-meta:{generation}", "")] = _dumps(meta_g)
                    for (sub_field, key), text in items_g.items():
                        items[(f"generation:{generation}:{sub_field}", key)] = text
            else:
                for key, item in value.items():
                    items[(field_name, str(key))] = _dumps(item)
                meta.setdefault("_dicts", []).append(field_name)
        else:
            meta[field_name] = value
    return meta, items


def _join_entry(meta, items_by_field):
    entry = {key: value for key, value in meta.items() if key not in ("_dicts", "generations")}
    for field_name in meta.get("_dicts", []):
        entry[field_name] = items_by_field.get(field_name, {})
    if "generations" in meta:
        generations = {}
        for generation in meta["generations"]:
            generation_meta = json.loads(items_by_field.get(f"generation-meta:{generation}", {}).get("", "{}"))
            prefix = f"generation:{generation}:"
            nested = {name[len(prefix):]: rows for name, rows in items_by_field.items() if name.startswith(prefix)}
            generations[generation] = _join_entry(generation_meta, nested)
        entry["generations"] = generations
    return entry


def _load_rows(connection):
    sources = {}
    for kind, source, meta in connection.execute("SELECT kind, source, meta FROM sources"):
        sources[(kind, source)] = [json.loads(meta), {}]
    for kind, source, field_name, key, data in connection.execute(
        "SELECT kind, source, field, item_key, data FROM items"
    ):
        slot = sources.get((kind, source))
        if slot is not None:
            slot[1].setdefault(field_name, {})[key] = data
    return sources


def _hydrate(items_by_field):
    """Decode item JSON strings; generation-meta rows stay raw for _join_entry."""
    decoded = {}
    for field_name, rows in items_by_field.items():
        if field_name.startswith("generation-meta:"):
            decoded[field_name] = rows
        else:
            decoded[field_name] = {key: json.loads(text) for key, text in rows.items()}
    return decoded


def _read_state(connection):
    state = empty_state()
    persisted = {}
    for (kind, source), (meta, items_by_field) in _load_rows(connection).items():
        if kind not in KINDS:
            continue
        digests = {"meta": _digest(_dumps(meta)), "items": {}}
        for field_name, rows in items_by_field.items():
            for key, text in rows.items():
                digests["items"][(field_name, key)] = _digest(text)
        persisted[(kind, source)] = digests
        state[kind][source] = _join_entry(meta, _hydrate(items_by_field))
    state._persisted = persisted
    return state


def _migrate_legacy_json(connection, json_path):
    """Import a legacy monolithic JSON state once; the JSON is retired after commit."""
    try:
        loaded = json.loads(Path(json_path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return False
    if not isinstance(loaded, dict) or loaded.get("version") != STATE_VERSION:
        return False
    state = empty_state()
    state["sessions"] = loaded.get("sessions") or {}
    state["obs"] = loaded.get("obs") or {}
    _write_state(connection, state)
    return True


def _is_current(connection):
    row = connection.execute("SELECT v FROM meta WHERE k = 'version'").fetchone()
    return row is not None and row[0] == str(STATE_VERSION)


def load_state(path):
    db_path = state_db_path(path)
    try:
        connection = _connect(db_path)
    except (OSError, sqlite3.Error):
        return empty_state()
    try:
        if not _is_current(connection):
            connection.execute("DELETE FROM sources")
            connection.execute("DELETE FROM items")
            connection.commit()
            legacy = Path(path)
            if legacy != db_path and legacy.is_file() and not legacy.is_symlink():
                if _migrate_legacy_json(connection, legacy):
                    _retire_legacy_json(legacy)
        return _read_state(connection)
    except (sqlite3.Error, ValueError):
        return empty_state()
    finally:
        connection.close()


def _retire_legacy_json(legacy):
    try:
        legacy.unlink()
    except OSError:
        pass


def _write_state(connection, state):
    """Upsert only changed rows and delete vanished ones inside one transaction."""
    persisted = getattr(state, "_persisted", None) or {}
    fresh = {}
    with connection:
        connection.execute("INSERT OR REPLACE INTO meta (k, v) VALUES ('version', ?)", (str(STATE_VERSION),))
        for kind in KINDS:
            for source, entry in state.get(kind, {}).items():
                key = (kind, source)
                meta, items = _split_entry(entry)
                meta_text = _dumps(meta)
                old = persisted.get(key, {"meta": None, "items": {}})
                digests = {"meta": _digest(meta_text), "items": {}}
                if digests["meta"] != old["meta"]:
                    connection.execute(
                        "INSERT OR REPLACE INTO sources (kind, source, meta) VALUES (?, ?, ?)",
                        (kind, source, meta_text),
                    )
                for item_id, text in items.items():
                    digests["items"][item_id] = _digest(text)
                    if old["items"].get(item_id) != digests["items"][item_id]:
                        connection.execute(
                            "INSERT OR REPLACE INTO items (kind, source, field, item_key, data) "
                            "VALUES (?, ?, ?, ?, ?)",
                            (kind, source, item_id[0], item_id[1], text),
                        )
                for item_id in old["items"]:
                    if item_id not in digests["items"]:
                        connection.execute(
                            "DELETE FROM items WHERE kind = ? AND source = ? AND field = ? AND item_key = ?",
                            (kind, source, item_id[0], item_id[1]),
                        )
                fresh[key] = digests
        for key in list(persisted):
            if key not in fresh:
                connection.execute("DELETE FROM sources WHERE kind = ? AND source = ?", key)
                connection.execute("DELETE FROM items WHERE kind = ? AND source = ?", key)
    try:
        state._persisted = fresh
    except AttributeError:
        pass


def cleanup_stale_temps(target):
    """Remove orphaned temp files left behind by interrupted legacy state writes."""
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
    """Checkpoint dirty rows to the SQLite store; retire legacy JSON after commit."""
    target = Path(path)
    db_path = state_db_path(target)
    cleanup_stale_temps(target)
    connection = _connect(db_path)
    try:
        _write_state(connection, state)
        connection.execute("PRAGMA wal_checkpoint(PASSIVE)")
    finally:
        connection.close()
    if target != db_path and target.is_file() and not target.is_symlink():
        _retire_legacy_json(target)


def state_mtime(path):
    """Newest mtime of the SQLite store and its WAL, or None when absent."""
    db_path = state_db_path(path)
    times = []
    for candidate in (db_path, Path(f"{db_path}-wal")):
        try:
            times.append(candidate.stat().st_mtime)
        except OSError:
            continue
    return max(times) if times else None


def file_identity(db_path):
    stat = db_path.stat()
    return [stat.st_size, stat.st_mtime_ns]


def file_meta(db_path):
    """Return ([size, mtime_ns], inode) for archive identity and append checks."""
    stat = db_path.stat()
    return [stat.st_size, stat.st_mtime_ns], stat.st_ino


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
    path = state_db_path(state_file)
    if path.is_symlink() or not path.is_file():
        return None
    mtime = state_mtime(path)
    if mtime is None:
        return None
    age = time.time() - mtime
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
