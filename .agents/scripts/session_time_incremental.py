"""Incremental all-directories collection for the profile session-time step.

t19433 / GH#40628. The hourly profile routine re-read a year of every source DB
on each run and was starved under Background I/O (70+ min). This keeps a
derived state file: a rowid watermark per source DB, the per-session interval
state at that watermark, and immutable archive segments summarised once
(keyed by size + mtime). Each run reads only rows past the watermark, in short
rowid-chunked read-only transactions bounded by a time budget, so a first
build resumes across runs. Message rows are re-read until they are SETTLE_MS
old because assistant `time.completed` is written after the row is inserted.
"""

from __future__ import annotations

import copy
import os
import sqlite3
import time

from session_time_archive import (
    cached_archive_rows,
    entry_rows,
    entry_skipped,
    generation_state,
    keep_generations,
    maybe_record_anchor,
    prepare_archive_entry,
    prune_session_entry,
    public_rows,
    reset_generation,
)
from session_time_common import safe_int
from session_time_db import (
    UNSUPPORTED_SCHEMA,
    consume_session_record,
    db_paths,
    detect_schemas,
    failure_reason,
    merge_generations,
    note_scan,
    readonly_connection,
    session_query,
)
from session_time_incremental_obs import collect_observability_incremental
from session_time_state import Scan, file_meta, live_db_meta, load_state, save_state

try:
    from profile_harness_metrics import collect_external_sessions as _collect_external_sessions
except ImportError:
    _collect_external_sessions = None

SETTLE_MS = 2 * 3600 * 1000
SESSION_CHUNK_ROWS = 50000
DEFAULT_CHECKPOINT_INTERVAL_S = 60.0
# Module constants only; every value is bound as a parameter.
ROWID_RANGE = ("m.rowid > ?", "m.rowid <= ?", "m.time_created >= ?")


def chunk_query(schema):
    return session_query(schema, ROWID_RANGE, ", m.rowid")


def replay_query(schema):
    return session_query(schema, ("s.id = ?", *ROWID_RANGE), ", m.rowid")


def fold_record(sessions, record):
    skipped = consume_session_record(sessions, record[:7], "")
    if not skipped:
        sessions[record[0]]["previous_created"] = safe_int(record[3])
    return skipped


def fold_ordered_records(source, sessions, records, bounds):
    """Replay only sessions whose new rows precede already folded messages."""
    connection, schema = source
    since, high = bounds
    replay, skipped = set(), 0
    for record in records:
        created = safe_int(record[3])
        previous = sessions.get(record[0], {}).get("previous_created")
        if created is not None and previous is not None and created < previous:
            replay.add(record[0])
        skipped += fold_record(sessions, record)
    for session_id in replay:
        sessions.pop(session_id, None)
        # Bound replay to the same rowid snapshot and reporting window. Values
        # stay bound parameters; the SQL above is derived only from constants.
        for record in connection.execute(replay_query(schema), (session_id, 0, high, since)):
            fold_record(sessions, record)
    return skipped


def settled_boundary(rows, high, now):
    """Highest rowid whose row (and every earlier row) is old enough to fold.

    Malformed rows without a numeric created timestamp never settle with time,
    so they are folded (and counted in skipped) rather than pinning the cursor.
    """
    cutoff = now - SETTLE_MS
    for record in sorted(rows, key=lambda item: item[-1]):
        created = safe_int(record[3])
        if created is not None and created >= cutoff:
            return record[-1] - 1
    return high


def advance_session_chunk(source, entry, high, scan):
    """Fold one rowid chunk; return the unsettled tail rows."""
    connection, schema = source
    low = entry["rowid"]
    rows = [tuple(item) for item in connection.execute(chunk_query(schema), (low, high, scan.since))]
    boundary = settled_boundary(rows, high, scan.now)
    settled = [record for record in rows if record[-1] <= boundary]
    entry["skipped"] += fold_ordered_records(source, entry["sessions"], settled, (scan.since, boundary))
    entry["rowid"] = max(low, boundary)
    scan.checkpoint()
    return [record for record in rows if record[-1] > boundary]


def with_pending(source, entry, pending, since):
    """Public rows: settled state plus unsettled rows folded into copies."""
    _, schema = source
    harness = "opencode-v2" if schema.name == "opencode-v2" else None
    touched = {record[0] for record in pending}
    working = {sid: copy.deepcopy(row) for sid, row in entry["sessions"].items() if sid in touched}
    high = max((record[-1] for record in pending), default=entry["rowid"])
    fold_ordered_records(source, working, pending, (since, high))
    merged = dict(entry["sessions"])
    merged.update(working)
    return public_rows(merged, harness)


def _advance_or_extend(source, entry, bounds, pending, scan):
    """Advance settled chunk or accumulate trailing unsettled rows."""
    cursor, high = bounds
    if not pending:
        return advance_session_chunk(source, entry, high, scan)
    connection, schema = source
    pending.extend(tuple(item) for item in connection.execute(chunk_query(schema), (cursor, high, scan.since)))
    return pending


def scan_rows(source, entry, scan, record_anchor=False, source_label=""):
    """Advance one source to its current top rowid within the time budget."""
    connection, schema = source
    harness = "opencode-v2" if schema.name == "opencode-v2" else None
    top_query = f"SELECT max(rowid) FROM {schema.message_table}"  # nosec B608
    top = connection.execute(top_query).fetchone()[0] or 0
    if top < entry["rowid"]:
        reset_generation(entry)
    cursor, pending = entry["rowid"], []
    while cursor < top:
        if scan.expired():
            maybe_record_anchor(source, entry, record_anchor)
            if source_label:
                scan.incomplete_sources.append(f"{source_label} ({entry['rowid']}/{top})")
            return public_rows(entry["sessions"], harness), True, False, False
        high = min(top, cursor + SESSION_CHUNK_ROWS)
        pending = _advance_or_extend(source, entry, (cursor, high), pending, scan)
        cursor = high
    maybe_record_anchor(source, entry, record_anchor)
    if pending:
        return with_pending(source, entry, pending, scan.since), True, True, False
    return public_rows(entry["sessions"], harness), True, True, True


def scan_session_source(db_path, entry, scan, archive_meta=None):
    """Return (public rows, ok, complete scan, fully persisted)."""
    note_scan(db_path)
    is_archive = archive_meta is not None
    try:
        with readonly_connection(db_path) as connection:
            schemas = detect_schemas(connection, db_path)
            if is_archive:
                prepare_archive_entry(connection, entry, schemas, archive_meta)
            keep_generations(entry, schemas)
            results = [
                scan_rows((connection, schema), generation_state(entry, schema), scan, is_archive, db_path.name)
                for schema in schemas
            ]
    except (OSError, sqlite3.Error) as error:
        scan.failures.add(failure_reason(error))
        return [], False, False, False
    rows = merge_generations(result[0] for result in results)
    return rows, True, all(result[2] for result in results), all(result[3] for result in results)


def session_entry(state, path, scan):
    """Existing or fresh entry for a source; archive validity is verified on open."""
    archive = path.name.startswith("opencode-archive")
    entry = state["sessions"].get(str(path))
    if entry is None:
        entry = {"rowid": 0, "sessions": {}, "skipped": 0, "complete": False}
    prune_session_entry(entry, scan.since)
    state["sessions"][str(path)] = entry
    return entry, archive


def _append_unique_rows(sessions, seen, rows):
    for row in rows:
        sid = row["session_id"]
        if sid not in seen:
            sessions.append(row)
            seen.add(sid)


def _cached_settled_live_rows(path, entry, scan):
    try:
        sig, inode, latest_mtime_ms = live_db_meta(path)
    except OSError:
        return None, None
    if (
        entry.get("complete")
        and entry.get("live_sig") == sig
        and entry.get("inode") == inode
        and latest_mtime_ms < scan.now - SETTLE_MS
    ):
        return entry_rows(entry), (sig, inode, latest_mtime_ms)
    return None, (sig, inode, latest_mtime_ms)


def _update_source_completion(entry, archive_meta, live_meta, scan, flags):
    if archive_meta is not None and all(flags):
        entry["complete"], entry["identity"], entry["inode"] = True, archive_meta[0], archive_meta[1]
    elif live_meta is not None:
        if all(flags) and live_meta[2] < scan.now - SETTLE_MS:
            entry["complete"], entry["live_sig"], entry["inode"] = True, live_meta[0], live_meta[1]
        else:
            entry["complete"] = False
            entry.pop("live_sig", None)


def source_rows(path, entry, archive, scan):
    archive_meta = file_meta(path) if archive else None
    cached = cached_archive_rows(entry, archive_meta)
    if cached is not None:
        return cached, True, True
    live_cached, live_meta = (None, None) if archive else _cached_settled_live_rows(path, entry, scan)
    if live_cached is not None:
        return live_cached, True, True
    if scan.expired():
        scan.incomplete_sources.append(f"{path.name} (deferred)")
        return entry_rows(entry), True, False
    rows, ok, done, persisted = scan_session_source(path, entry, scan, archive_meta)
    _update_source_completion(entry, archive_meta, live_meta, scan, (ok, done, persisted))
    return rows, ok, done


def collect_sessions_incremental(home, explicit, state, scan):
    paths = db_paths(home, explicit)
    keys = {str(path) for path in paths}
    state["sessions"] = {key: value for key, value in state["sessions"].items() if key in keys}
    sessions, seen, ok, complete, skipped = [], set(), False, True, 0
    for path in paths:
        entry, archive = session_entry(state, path, scan)
        rows, source_ok, source_done = source_rows(path, entry, archive, scan)
        ok = ok or source_ok
        complete = complete and source_ok and source_done
        skipped += entry_skipped(entry)
        _append_unique_rows(sessions, seen, rows)
    return sessions, ok, complete, skipped


def checkpoint_interval_seconds():
    raw = os.environ.get("AIDEVOPS_SESSION_TIME_CHECKPOINT_INTERVAL_S", str(DEFAULT_CHECKPOINT_INTERVAL_S))
    try:
        return max(0.0, float(raw))
    except ValueError:
        return DEFAULT_CHECKPOINT_INTERVAL_S


def _external_cache_db(state_file):
    from pathlib import Path

    env_cache = os.environ.get("PROFILE_HARNESS_ROLLUP_DB_FILE", "").strip()
    if env_cache:
        return Path(env_cache).expanduser()
    return Path(state_file).parent / "profile-harness-rollup.db" if state_file else None


def _merge_external_incremental(home, db_path, state_file, rows, since):
    if db_path or _collect_external_sessions is None:
        return False
    if os.environ.get("PROFILE_HARNESS_USAGE_DISABLED") == "1":
        return False
    seen = {row["session_id"] for row in rows}
    found = False
    for item in _collect_external_sessions(home, cache_db=_external_cache_db(state_file)):
        if int(item.get("last") or 0) >= since:
            found = True
            if item["session_id"] not in seen:
                rows.append(item)
                seen.add(item["session_id"])
    return found


def collect_incremental(home, db_path, state_file, since, now):
    """Return the collected population plus a `complete` flag for the profile run."""
    try:
        budget = float(os.environ.get("AIDEVOPS_SESSION_TIME_BUDGET_S", "240"))
    except ValueError:
        budget = 240.0
    interval = checkpoint_interval_seconds()
    state = load_state(state_file)
    last_saved = [time.monotonic()]

    def save_now():
        try:
            save_state(state_file, state)
        except OSError as error:
            raise RuntimeError(f"session-time: failed to save checkpoint {state_file}: {error}") from error
        last_saved[0] = time.monotonic()

    def checkpoint():
        if time.monotonic() - last_saved[0] >= interval:
            save_now()

    scan = Scan(since, now, time.monotonic() + max(1.0, budget), checkpoint)
    rows, session_ok, sessions_done, skipped = collect_sessions_incremental(home, db_path, state, scan)
    obs_rows, obs_ok, obs_done, obs_skipped = collect_observability_incremental(home, state, scan)
    save_now()
    ext_ok = _merge_external_incremental(home, db_path, state_file, rows, since)
    return {
        "sessions": {"": rows},
        "session_ok": {"": session_ok or ext_ok},
        "skipped": {"": skipped},
        "obs_rows": {"": obs_rows},
        "obs_ok": obs_ok,
        "obs_skipped": {"": obs_skipped},
        "complete": sessions_done and obs_done,
        "incomplete_sources": scan.incomplete_sources,
        # Transient read errors stay incomplete and retry; an unreadable
        # schema never resolves by waiting, so it reports unavailable.
        "session_failure": UNSUPPORTED_SCHEMA if UNSUPPORTED_SCHEMA in scan.failures else None,
    }
