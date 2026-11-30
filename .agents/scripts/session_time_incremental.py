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

from session_time_common import safe_int
from session_time_db import (
    SCHEMAS,
    UNSUPPORTED_SCHEMA,
    V1_SCHEMA,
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
from session_time_state import Scan, file_identity, load_state, save_state

SETTLE_MS = 2 * 3600 * 1000
SESSION_CHUNK_ROWS = 50000
INTERNAL_KEYS = ("previous_role", "previous_completed", "previous_created")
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


def generation_state(entry, schema):
    """Watermark and session state for one table generation of a source.

    V1 keeps the pre-GH#40778 entry layout so saved watermarks stay valid; a
    rowid watermark only ever describes the message table it was read from.
    """
    if schema is V1_SCHEMA:
        return entry
    return entry.setdefault("generations", {}).setdefault(schema.name, {"rowid": 0, "sessions": {}, "skipped": 0})


def stored_generations(entry):
    """Stored generation states in SCHEMAS order (the merge tie-break order)."""
    found = {V1_SCHEMA.name: entry, **entry.get("generations", {})}
    return [found[schema.name] for schema in SCHEMAS if schema.name in found]


def keep_generations(entry, schemas):
    """Drop state for generations whose tables a source no longer has."""
    names = {schema.name for schema in schemas}
    if V1_SCHEMA.name not in names:
        entry.update(rowid=0, sessions={}, skipped=0)
    entry["generations"] = {name: item for name, item in entry.get("generations", {}).items() if name in names}


def entry_rows(entry):
    return merge_generations(public_rows(item["sessions"]) for item in stored_generations(entry))


def entry_skipped(entry):
    return sum(item["skipped"] for item in stored_generations(entry))


def prune_session_entry(entry, floor):
    for item in stored_generations(entry):
        kept = {}
        for session_id, row in item.get("sessions", {}).items():
            if row.get("last", 0) < floor:
                continue
            row["human"] = [interval for interval in row["human"] if interval[1] >= floor]
            row["machine"] = [interval for interval in row["machine"] if interval[1] >= floor]
            kept[session_id] = row
        item["sessions"] = kept


def public_rows(sessions):
    return [{k: v for k, v in row.items() if k not in INTERNAL_KEYS} for row in sessions.values()]


def settled_boundary(rows, high, now):
    """Highest rowid whose row (and every earlier row) is old enough to fold."""
    cutoff = now - SETTLE_MS
    for record in sorted(rows, key=lambda item: item[-1]):
        created = safe_int(record[3])
        if created is None or created >= cutoff:
            return record[-1] - 1
    return high


def advance_session_chunk(source, entry, top, scan):
    """Fold one rowid chunk; return the unsettled tail rows."""
    connection, schema = source
    low = entry["rowid"]
    high = min(top, low + SESSION_CHUNK_ROWS)
    rows = [tuple(item) for item in connection.execute(chunk_query(schema), (low, high, scan.since))]
    boundary = settled_boundary(rows, high, scan.now)
    settled = [record for record in rows if record[-1] <= boundary]
    entry["skipped"] += fold_ordered_records(source, entry["sessions"], settled, (scan.since, boundary))
    entry["rowid"] = max(low, boundary)
    scan.checkpoint()
    return [record for record in rows if record[-1] > boundary], high == top


def with_pending(source, entry, pending, since):
    """Public rows: settled state plus unsettled rows folded into copies."""
    touched = {record[0] for record in pending}
    working = {sid: copy.deepcopy(row) for sid, row in entry["sessions"].items() if sid in touched}
    high = max((record[-1] for record in pending), default=entry["rowid"])
    fold_ordered_records(source, working, pending, (since, high))
    merged = dict(entry["sessions"])
    merged.update(working)
    return public_rows(merged)


def scan_rows(source, entry, scan):
    """Advance one source to its current top rowid within the time budget."""
    connection, schema = source
    top_query = f"SELECT max(rowid) FROM {schema.message_table}"  # nosec B608
    top = connection.execute(top_query).fetchone()[0] or 0
    if top < entry["rowid"]:
        entry.update(rowid=0, sessions={}, skipped=0)
    while entry["rowid"] < top:
        if scan.expired():
            return public_rows(entry["sessions"]), True, False, False
        pending, reached_top = advance_session_chunk(source, entry, top, scan)
        if pending:
            return with_pending(source, entry, pending, scan.since), True, reached_top, False
    return public_rows(entry["sessions"]), True, True, True


def scan_session_source(db_path, entry, scan):
    """Return (public rows, ok, complete scan, fully persisted)."""
    note_scan(db_path)
    try:
        with readonly_connection(db_path) as connection:
            schemas = detect_schemas(connection, db_path)
            keep_generations(entry, schemas)
            results = [scan_rows((connection, schema), generation_state(entry, schema), scan) for schema in schemas]
    except (OSError, sqlite3.Error) as error:
        scan.failures.add(failure_reason(error))
        return [], False, False, False
    rows = merge_generations(result[0] for result in results)
    return rows, True, all(result[2] for result in results), all(result[3] for result in results)


def session_entry(state, path, scan):
    """Existing or fresh entry for a source; archives reset on identity change."""
    archive = path.name.startswith("opencode-archive")
    entry = state["sessions"].get(str(path))
    if entry is None or (archive and entry.get("identity") != file_identity(path)):
        entry = {"rowid": 0, "sessions": {}, "skipped": 0, "complete": False}
    prune_session_entry(entry, scan.since)
    state["sessions"][str(path)] = entry
    return entry, archive


def source_rows(path, entry, archive, scan):
    identity = file_identity(path) if archive else None
    if archive and entry.get("complete") and entry.get("identity") == identity:
        return entry_rows(entry), True, True
    rows, ok, done, persisted = scan_session_source(path, entry, scan)
    if archive and ok and done and persisted:
        entry["complete"], entry["identity"] = True, identity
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
        for row in rows:
            if row["session_id"] not in seen:
                sessions.append(row)
                seen.add(row["session_id"])
    return sessions, ok, complete, skipped


def collect_incremental(home, db_path, state_file, since, now):
    """Return the collected population plus a `complete` flag for the profile run."""
    try:
        budget = float(os.environ.get("AIDEVOPS_SESSION_TIME_BUDGET_S", "240"))
    except ValueError:
        budget = 240.0
    state = load_state(state_file)

    def checkpoint():
        try:
            save_state(state_file, state)
        except OSError as error:
            raise RuntimeError(f"session-time: failed to save checkpoint {state_file}: {error}") from error

    scan = Scan(since, now, time.monotonic() + max(1.0, budget), checkpoint)
    rows, session_ok, sessions_done, skipped = collect_sessions_incremental(home, db_path, state, scan)
    obs_rows, obs_ok, obs_done, obs_skipped = collect_observability_incremental(home, state, scan)
    checkpoint()
    return {
        "sessions": {"": rows},
        "session_ok": {"": session_ok},
        "skipped": {"": skipped},
        "obs_rows": {"": obs_rows},
        "obs_ok": obs_ok,
        "obs_skipped": {"": obs_skipped},
        "complete": sessions_done and obs_done,
        # Transient read errors stay incomplete and retry; an unreadable
        # schema never resolves by waiting, so it reports unavailable.
        "session_failure": UNSUPPORTED_SCHEMA if UNSUPPORTED_SCHEMA in scan.failures else None,
    }
