# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Generation and archive watermark continuity for incremental session scans."""

from __future__ import annotations

from pathlib import Path

from session_time_db import SCHEMAS, V1_SCHEMA, merge_generations

INTERNAL_KEYS = ("previous_role", "previous_completed", "previous_created")
ANCHOR_LAST_QUERIES = {
    "message": "SELECT rowid, session_id, time_created FROM message WHERE rowid <= ? ORDER BY rowid DESC LIMIT 1",
    "session_message": (
        "SELECT rowid, session_id, time_created FROM session_message "
        "WHERE rowid <= ? ORDER BY rowid DESC LIMIT 1"
    ),
}
ANCHOR_COUNT_QUERIES = {
    "message": "SELECT COUNT(*) FROM message WHERE rowid <= ?",
    "session_message": "SELECT COUNT(*) FROM session_message WHERE rowid <= ?",
}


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


def public_rows(sessions, harness=None):
    rows = []
    for row in sessions.values():
        item = {k: v for k, v in row.items() if k not in INTERNAL_KEYS}
        if harness and "harness" not in item:
            item["harness"] = harness
        rows.append(item)
    return rows


def entry_rows(entry):
    found = {V1_SCHEMA.name: entry, **entry.get("generations", {})}
    return merge_generations(
        public_rows(found[schema.name]["sessions"], "opencode-v2" if schema.name == "opencode-v2" else None)
        for schema in SCHEMAS
        if schema.name in found
    )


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


def reset_generation(entry):
    entry.update(rowid=0, sessions={}, skipped=0)
    entry.pop("anchor", None)


def watermark_anchor(connection, schema, rowid):
    """Fingerprint rows <= rowid so append-only archive growth can resume."""
    if rowid <= 0:
        return None
    last_query = ANCHOR_LAST_QUERIES.get(schema.message_table)
    count_query = ANCHOR_COUNT_QUERIES.get(schema.message_table)
    if not last_query or not count_query:
        return None
    row = connection.execute(last_query, (rowid,)).fetchone()
    count = connection.execute(count_query, (rowid,)).fetchone()[0]
    return [row[0], row[1], row[2], count] if row is not None else [0, None, None, count]


def maybe_record_anchor(source, entry, enabled):
    """Persist watermark anchor for archive sources when enabled."""
    if enabled:
        connection, schema = source
        entry["anchor"] = watermark_anchor(connection, schema, entry["rowid"])


def archive_append_valid(connection, entry, schemas, archive_meta):
    """True when a modified archive kept all previously folded rows intact."""
    identity, inode = archive_meta
    prev_identity = entry.get("identity")
    if not prev_identity or entry.get("inode") != inode or identity[0] < prev_identity[0]:
        return False
    checked = False
    for schema in schemas:
        gen = generation_state(entry, schema)
        if gen.get("rowid", 0) <= 0:
            continue
        saved = gen.get("anchor")
        if not saved or watermark_anchor(connection, schema, gen["rowid"]) != saved:
            return False
        checked = True
    return checked


def prepare_archive_entry(connection, entry, schemas, archive_meta):
    """Preserve append-only archive watermarks; reset rewritten/replaced files."""
    identity, inode = archive_meta
    if entry.get("identity") == identity and entry.get("inode") == inode:
        return
    if not archive_append_valid(connection, entry, schemas, archive_meta):
        reset_generation(entry)
        entry["generations"] = {}
    entry["complete"] = False
    entry["identity"] = identity
    entry["inode"] = inode


def cached_archive_rows(entry, archive_meta):
    """Return cached rows when a completed archive has not changed."""
    if archive_meta is None:
        return None
    identity, inode = archive_meta
    if not (entry.get("complete") and entry.get("identity") == identity):
        return None
    if entry.get("inode") is None:
        entry["inode"] = inode
    return entry_rows(entry)


def _live_db_meta(db_path):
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


def settled_live_hit(path, entry, cutoff_ms):
    """Return (is_cached, live_meta) for a non-archive DB whose file+WAL are settled."""
    try:
        sig, inode, latest_mtime_ms = _live_db_meta(path)
    except OSError:
        return False, None
    hit = bool(entry.get("complete") and entry.get("live_sig") == sig and entry.get("inode") == inode and latest_mtime_ms < cutoff_ms)
    return hit, (sig, inode, latest_mtime_ms)


def record_source_completion(entry, archive_meta, live_meta, cutoff_ms, complete):
    """Persist archive or settled-live completion markers on ``entry``."""
    if archive_meta is not None and complete:
        entry["complete"], entry["identity"], entry["inode"] = True, archive_meta[0], archive_meta[1]
    elif live_meta is not None:
        if complete and live_meta[2] < cutoff_ms:
            entry["complete"], entry["live_sig"], entry["inode"] = True, live_meta[0], live_meta[1]
        else:
            entry["complete"] = False
            entry.pop("live_sig", None)
