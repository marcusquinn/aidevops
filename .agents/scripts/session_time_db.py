"""Read-only SQLite collection for session and observability intervals."""

from __future__ import annotations

import datetime as dt
import glob
import json
import os
import sqlite3
import sys
from dataclasses import dataclass
from pathlib import Path

from opencode_db_compat import v2_db_path
from session_time_common import path_matches, safe_int

# Project only the message fields the interval engine reads. Selecting the raw
# m.data column made SQLite copy every message JSON blob (some over 60 MB) into
# the ORDER BY temp B-tree; on a 69 GB OpenCode DB that took hours and held a
# read snapshot that stopped WAL checkpoints (t19024). The multi-path
# json_extract returns a JSON array so Python keeps JSON typing (booleans stay
# booleans for safe_int). CASE keeps json_type/json_extract off invalid JSON;
# empty or NULL data reads as "{}" as before.
_MESSAGE_DATA = "coalesce(nullif(m.data, ''), '{}')"
_MESSAGE_SHAPE = f"""
    CASE WHEN json_valid({_MESSAGE_DATA}) THEN json_type({_MESSAGE_DATA}) END,
    CASE WHEN json_valid({_MESSAGE_DATA}) THEN json_type({_MESSAGE_DATA}, '$.time') END,"""
MESSAGE_FIELDS = f"""{_MESSAGE_SHAPE}
    CASE WHEN json_valid({_MESSAGE_DATA})
         THEN json_extract({_MESSAGE_DATA}, '$.role', '$.time.completed') END
"""
# OpenCode 2 stores the role in session_message.type, not in data (GH#40778).
# A boolean completed reads as 0/1 here, an epoch no message interval can use.
V2_MESSAGE_FIELDS = f"""{_MESSAGE_SHAPE}
    CASE WHEN json_valid({_MESSAGE_DATA})
         THEN json_array(m.type, json_extract({_MESSAGE_DATA}, '$.time.completed')) END
"""


@dataclass(frozen=True)
class SessionSchema:
    """One generation of OpenCode session tables."""

    name: str
    session_table: str
    message_table: str
    fields: str
    message_columns: frozenset
    filters: tuple = ()


# OpenCode 2 (@opencode/core 2.4.2 src/session/sql.ts) moved sessions to
# session_v2 and messages to session_message, whose type column also holds
# non-conversation rows (idle, system, synthetic, ...). OpenCode 1.19 runs the
# same migrations, so it has both generations' tables but writes only V1.
# SCHEMAS order breaks ties when one session exists in both generations.
V2_SCHEMA = SessionSchema(
    "opencode-v2", "session_v2", "session_message", V2_MESSAGE_FIELDS,
    frozenset({"session_id", "type", "time_created", "data"}),
    ("m.type IN ('user', 'assistant')",),
)
V1_SCHEMA = SessionSchema(
    "opencode-v1", "session", "message", MESSAGE_FIELDS,
    frozenset({"session_id", "time_created", "data"}),
)
SCHEMAS = (V2_SCHEMA, V1_SCHEMA)
SESSION_COLUMNS = frozenset({"id", "title", "parent_id", "directory"})
UNSUPPORTED_SCHEMA = "unsupported-session-schema"
READ_ERROR = "session-source-read-error"
OBS_QUERY = """
    SELECT timestamp, session_id, duration_ms, project_path FROM llm_requests
    WHERE timestamp >= ? AND duration_ms > 0
      AND typeof(duration_ms) IN ('integer','real')
      AND session_id IS NOT NULL AND session_id != ''
"""
OBS_ROOT_QUERY = """
    SELECT timestamp, session_id, duration_ms, project_path FROM llm_requests
    WHERE timestamp >= ? AND duration_ms > 0
      AND typeof(duration_ms) IN ('integer','real')
      AND session_id IS NOT NULL AND session_id != ''
      AND (project_path = ? OR project_path LIKE ? ESCAPE '\\'
           OR project_path LIKE ? ESCAPE '\\' OR project_path LIKE ? ESCAPE '\\')
"""
OBS_PLAN_QUERY = """
    EXPLAIN QUERY PLAN
    SELECT timestamp, session_id, duration_ms, project_path FROM llm_requests
    WHERE timestamp >= ? AND duration_ms > 0
      AND typeof(duration_ms) IN ('integer','real')
      AND session_id IS NOT NULL AND session_id != ''
"""
OBS_ROOT_PLAN_QUERY = """
    EXPLAIN QUERY PLAN
    SELECT timestamp, session_id, duration_ms, project_path FROM llm_requests
    WHERE timestamp >= ? AND duration_ms > 0
      AND typeof(duration_ms) IN ('integer','real')
      AND session_id IS NOT NULL AND session_id != ''
      AND (project_path = ? OR project_path LIKE ? ESCAPE '\\'
           OR project_path LIKE ? ESCAPE '\\' OR project_path LIKE ? ESCAPE '\\')
"""


def readonly_connection(db_path):
    uri = db_path.resolve().as_uri() + "?mode=ro"
    return sqlite3.connect(uri, uri=True, timeout=5)


class UnsupportedSchema(sqlite3.DatabaseError):
    """The source has tables but no supported OpenCode session schema."""


def table_columns(connection, table):
    return {row[0] for row in connection.execute("SELECT name FROM pragma_table_info(?)", (table,))}


def has_schema(connection, schema):
    return (SESSION_COLUMNS <= table_columns(connection, schema.session_table)
            and schema.message_columns <= table_columns(connection, schema.message_table))


def detect_schemas(connection, db_path):
    """Return every session generation present; () for a database without tables.

    OpenCode 1.19 has empty V2 tables, OpenCode 2 keeps migrated V1 tables, and
    a host that switches runtimes writes both, so each present generation is
    read. Raises UnsupportedSchema when tables exist but neither generation
    does, so a future table change reports the source instead of silently
    contributing zero sessions (GH#40778).
    """
    found = tuple(schema for schema in SCHEMAS if has_schema(connection, schema))
    if found or connection.execute("SELECT 1 FROM sqlite_master WHERE type = 'table' LIMIT 1").fetchone() is None:
        return found
    print(f"session-time: {db_path} has no supported OpenCode session tables "
          "(session_v2+session_message or session+message)", file=sys.stderr)
    raise UnsupportedSchema(str(db_path))


def merge_generations(generations):
    """Merge per-generation session rows; the most recently active copy wins.

    OpenCode 2's V1 migration copies a session into session_v2 under the same
    ID and leaves the V1 rows, so one session can appear in both generations.
    Generations arrive in SCHEMAS order, which keeps the first copy on ties.
    """
    merged = {}
    for rows in generations:
        for row in rows:
            current = merged.get(row["session_id"])
            if current is None or row["last"] > current["last"]:
                merged[row["session_id"]] = row
    return list(merged.values())


def failure_reason(error):
    return UNSUPPORTED_SCHEMA if isinstance(error, UnsupportedSchema) else READ_ERROR


def session_query(schema, conditions, extra_columns=""):
    """Root-session message SELECT; schema, conditions and columns are constants."""
    where = " AND ".join(("s.parent_id IS NULL", *schema.filters, *conditions))
    return f"""
        SELECT s.id, s.title, s.directory, m.time_created, {schema.fields}{extra_columns}
        FROM {schema.session_table} s JOIN {schema.message_table} m ON m.session_id=s.id
        WHERE {where}
        ORDER BY s.id, m.time_created
    """  # nosec B608


def archive_segments(directory):
    """Legacy archive plus monthly segments (GH#40419), legacy first."""
    pattern = str(directory / "opencode-archive-[0-9][0-9][0-9][0-9]-[0-1][0-9].db")
    found = [directory / "opencode-archive.db"]
    found.extend(Path(item) for item in sorted(glob.glob(pattern)))
    return [item for item in found if item.is_file() and not item.is_symlink()]


def db_paths(home, explicit):
    if explicit:
        path = Path(explicit)
        return [path] if path.is_file() else []
    data_dir = home / ".local/share/opencode"
    paths = [data_dir / "opencode.db"] + archive_segments(data_dir)
    work = Path(os.environ.get("AIDEVOPS_WORK_DIR", home / ".aidevops/.agent-workspace/work"))
    # opencode-launcher-helper.sh isolates each TUI, desktop and server launch in
    # its own OpenCode 1 data home (GH#32744); each may also carry an archive.
    for launcher in ("opencode-interactive", "opencode-desktop", "opencode-server"):
        for data in sorted(glob.glob(str(work / launcher / "*" / "opencode"))):
            paths.append(Path(data) / "opencode.db")
            paths.extend(archive_segments(Path(data)))
    # Isolated OpenCode 2 runtime DB + archives (GH#35902).
    v2_db = v2_db_path(home)
    if v2_db is not None:
        paths.append(v2_db)
        paths.extend(archive_segments(v2_db.parent))
    deduped, seen = [], set()
    for item in paths:
        if not item.is_file():
            continue
        try:
            key = (item.stat().st_dev, item.stat().st_ino)
        except OSError:
            continue
        if key not in seen:
            seen.add(key)
            deduped.append(item)
    return deduped


def note_scan(db_path):
    counter = os.environ.get("AIDEVOPS_SESSION_SCAN_COUNTER")
    if counter:
        with open(counter, "a", encoding="utf-8") as handle:
            handle.write(str(db_path) + "\n")


def parse_message(data_type, time_type, fields):
    """Return (role, completed) from MESSAGE_FIELDS, or None when malformed.

    Same rules as the former full-JSON parse: the root must be an object and
    `time`, when present, must be an object.
    """
    if data_type != "object" or time_type not in (None, "object"):
        return None
    try:
        role, completed = json.loads(fields)
    except (json.JSONDecodeError, TypeError, ValueError):
        return None
    return role, safe_int(completed)


def session_row(sessions, values):
    session_id, title, directory, created = values
    return sessions.setdefault(session_id, {
        "session_id": session_id,
        "title": title or "",
        "directory": directory or "",
        "human": [],
        "machine": [],
        "first": created,
        "last": created,
        "previous_role": None,
        "previous_completed": None,
    })


def apply_message(row, role, created, completed):
    previous = row["previous_completed"]
    if role == "user" and row["previous_role"] == "assistant" and previous:
        gap = created - previous
        if 0 < gap <= 3600000:
            row["human"].append((previous, created))
    if role == "assistant" and completed and completed > created:
        row["machine"].append((created, completed))
    row.update(previous_role=role, previous_completed=completed)
    row["first"] = min(row["first"], created)
    row["last"] = max(row["last"], completed or created)


def consume_session_record(sessions, record, root):
    session_id, title, directory, raw_created, data_type, time_type, fields = record
    created = safe_int(raw_created)
    parsed = parse_message(data_type, time_type, fields)
    if not path_matches(directory, root) or not session_id or created is None or parsed is None:
        return 1 if path_matches(directory, root) else 0
    row = session_row(sessions, (session_id, title, directory, created))
    apply_message(row, parsed[0], created, parsed[1])
    return 0


def finalized_sessions(sessions):
    for row in sessions.values():
        row.pop("previous_role", None)
        row.pop("previous_completed", None)
    return list(sessions.values())


def read_generation(connection, schema, root, since):
    sessions, skipped = {}, 0
    for record in connection.execute(session_query(schema, ("m.time_created >= ?",)), (since,)):
        skipped += consume_session_record(sessions, record, root)
    return finalized_sessions(sessions), skipped


def query_session_db(db_path, root, since):
    note_scan(db_path)
    generations, skipped = [], 0
    try:
        with readonly_connection(db_path) as connection:
            for schema in detect_schemas(connection, db_path):
                rows, generation_skipped = read_generation(connection, schema, root, since)
                generations.append(rows)
                skipped += generation_skipped
    except (OSError, sqlite3.Error):
        return [], False, skipped
    return merge_generations(generations), True, skipped


def parse_iso_ms(value):
    try:
        parsed = dt.datetime.fromisoformat(str(value).replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.timezone.utc)
        return int(parsed.timestamp() * 1000)
    except (OSError, ValueError, TypeError, OverflowError):
        return None


def safe_cutoff(since):
    try:
        seconds = float(since) / 1000
        seconds = min(253402300799.0, max(0.0, seconds))
        parsed = dt.datetime.fromtimestamp(seconds, dt.timezone.utc)
    except (OSError, OverflowError, TypeError, ValueError):
        parsed = dt.datetime(1970, 1, 1, tzinfo=dt.timezone.utc)
    return parsed.isoformat(timespec="milliseconds").replace("+00:00", "Z")


def escaped_like(value):
    return value.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")


def observability_query(root, cutoff):
    if not root:
        return OBS_QUERY, OBS_PLAN_QUERY, (cutoff,)
    escaped = escaped_like(root)
    params = (cutoff, root, f"{escaped}/%", f"{escaped}.%", f"{escaped}-%")
    return OBS_ROOT_QUERY, OBS_ROOT_PLAN_QUERY, params


def write_query_plan(connection, query, params):
    plan_file = os.environ.get("AIDEVOPS_OBS_QUERY_PLAN_FILE")
    if not plan_file:
        return
    plan = connection.execute(query, params).fetchall()
    Path(plan_file).write_text("\n".join(str(row[3]) for row in plan) + "\n", encoding="utf-8")


def observability_interval(record, since, now):
    timestamp, session_id, duration_ms, project_path = record
    end = parse_iso_ms(timestamp)
    duration = safe_int(duration_ms)
    if end is None or duration is None or end < since:
        return None
    end = min(now, end)
    start = max(since, end - duration)
    if end <= start:
        return None
    return session_id, project_path, start, end


def append_observability(rows, interval):
    session_id, project_path, start, end = interval
    row = rows.setdefault(session_id, {"intervals": [], "directory": project_path or ""})
    row["intervals"].append((start, end))


def write_selected_count(selected):
    counter = os.environ.get("AIDEVOPS_OBS_ROW_COUNTER")
    if counter:
        with open(counter, "a", encoding="utf-8") as handle:
            handle.write(f"{selected}\n")


def query_observability(home, root, since, now):
    db_path = Path(os.environ.get("AIDEVOPS_OBS_DB_FILE", home / ".aidevops/.agent-workspace/observability/llm-requests.db"))
    if not db_path.is_file():
        return {}, False, 0
    rows, skipped, selected = {}, 0, 0
    query, plan_query, params = observability_query(root, safe_cutoff(since))
    try:
        with readonly_connection(db_path) as connection:
            write_query_plan(connection, plan_query, params)
            for record in connection.execute(query, params):
                selected += 1
                interval = observability_interval(record, since, now)
                if interval is None:
                    skipped += 1
                else:
                    append_observability(rows, interval)
        write_selected_count(selected)
    except (OSError, sqlite3.Error):
        return {}, False, skipped
    return rows, True, skipped
