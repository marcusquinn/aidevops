# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""SQLite-backed incremental persistence for session-time derived state.

GH#42593: checkpoints upsert only rows whose serialised value changed instead
of rewriting one monolithic JSON file every interval.
"""

from __future__ import annotations

import json
import os
import sqlite3
import time
from pathlib import Path

from session_time_codec import (
    cleanup_stale_temps,
    digest as _digest,
    dumps as _dumps,
    join_entry as _join_entry,
    split_entry as _split_entry,
    state_db_path,
    state_mtime,
)

STATE_VERSION = 2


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


UPSERT_META_SQL = "INSERT OR REPLACE INTO meta (k, v) VALUES ('version', ?)"
UPSERT_SOURCE_SQL = "INSERT OR REPLACE INTO sources (kind, source, meta) VALUES (?, ?, ?)"
UPSERT_ITEM_SQL = "INSERT OR REPLACE INTO items (kind, source, field, item_key, data) VALUES (?, ?, ?, ?, ?)"
DELETE_ITEM_SQL = "DELETE FROM items WHERE kind = ? AND source = ? AND field = ? AND item_key = ?"
DELETE_SOURCE_SQL = "DELETE FROM sources WHERE kind = ? AND source = ?"
DELETE_SOURCE_ITEMS_SQL = "DELETE FROM items WHERE kind = ? AND source = ?"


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
        if field_name.endswith("/@meta"):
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


def _write_source(connection, kind, source, entry, old):
    """Write one source's changed rows; return its fresh digests."""
    meta, items = _split_entry(entry)
    meta_text = _dumps(meta)
    digests = {"meta": _digest(meta_text), "items": {}}
    if digests["meta"] != old["meta"]:
        connection.execute(UPSERT_SOURCE_SQL, (kind, source, meta_text))
    for item_id, text in items.items():
        digests["items"][item_id] = _digest(text)
        if old["items"].get(item_id) != digests["items"][item_id]:
            connection.execute(UPSERT_ITEM_SQL, (kind, source, item_id[0], item_id[1], text))
    for item_id in old["items"]:
        if item_id not in digests["items"]:
            connection.execute(DELETE_ITEM_SQL, (kind, source, item_id[0], item_id[1]))
    return digests


def _write_state(connection, state):
    """Upsert only changed rows and delete vanished ones inside one transaction."""
    persisted = getattr(state, "_persisted", None) or {}
    fresh = {}
    empty = {"meta": None, "items": {}}
    with connection:
        connection.execute(UPSERT_META_SQL, (str(STATE_VERSION),))
        for kind in KINDS:
            for source, entry in state.get(kind, {}).items():
                fresh[(kind, source)] = _write_source(
                    connection, kind, source, entry, persisted.get((kind, source), empty)
                )
        for key in set(persisted) - set(fresh):
            connection.execute(DELETE_SOURCE_SQL, key)
            connection.execute(DELETE_SOURCE_ITEMS_SQL, key)
    state._persisted = fresh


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
