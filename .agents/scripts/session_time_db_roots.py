"""Batched multi-root SQLite collection for session-time dashboards."""

from __future__ import annotations

import os
import sqlite3
from pathlib import Path

from session_time_common import path_matches
from session_time_db import (
    OBS_PLAN_QUERY,
    OBS_QUERY,
    append_observability,
    consume_session_record,
    detect_schemas,
    escaped_like,
    failure_reason,
    finalized_sessions,
    merge_generations,
    note_scan,
    observability_interval,
    readonly_connection,
    safe_cutoff,
    session_query,
    write_query_plan,
    write_selected_count,
)

try:
    from profile_harness_metrics import append_external_sessions as _append_external
except ImportError:
    _append_external = None


def root_filter(column, roots):
    clauses = []
    params = []
    for root in roots:
        escaped = escaped_like(root)
        clauses.append(
            f"({column} = ? OR {column} LIKE ? ESCAPE '\\' "
            f"OR {column} LIKE ? ESCAPE '\\' OR {column} LIKE ? ESCAPE '\\')"
        )
        params.extend((root, f"{escaped}/%", f"{escaped}.%", f"{escaped}-%"))
    return " OR ".join(clauses), params


def roots_session_query(schema, roots, since):
    if not roots:
        return session_query(schema, ("m.time_created >= ?",)), (since,)
    # The predicate holds only placeholders; every root is a bound parameter.
    predicate, root_params = root_filter("s.directory", roots)
    return session_query(schema, ("m.time_created >= ?", f"({predicate})")), (since, *root_params)


def append_external_for_engine(home, explicit, roots, since, target):
    sessions, seen, failures = target
    if not explicit and _append_external is not None:
        if _append_external(home, roots, since, (sessions, seen), path_matches):
            failures.add(None)


def consume_roots(source, roots, since, skipped):
    """Return one generation's finalized sessions by root."""
    connection, schema = source
    sessions = {root: {} for root in roots}
    query, params = roots_session_query(schema, [] if roots == [""] else roots, since)
    for record in connection.execute(query, params):
        for root in roots:
            if path_matches(record[2], root):
                skipped[root] += consume_session_record(sessions[root], record, root)
    return {root: finalized_sessions(sessions[root], schema.row_tags) for root in roots}


def query_session_db_roots(db_path, roots, since):
    """Return (sessions by root, failure reason or None, skipped rows by root)."""
    note_scan(db_path)
    roots = roots or [""]
    generations = []
    skipped = {root: 0 for root in roots}
    try:
        with readonly_connection(db_path) as connection:
            for schema in detect_schemas(connection, db_path):
                generations.append(consume_roots((connection, schema), roots, since, skipped))
    except (OSError, sqlite3.Error) as error:
        return {root: [] for root in roots}, failure_reason(error), skipped
    return {root: merge_generations(rows[root] for rows in generations) for root in roots}, None, skipped


def observability_query_roots(roots, cutoff):
    if not roots:
        return OBS_QUERY, OBS_PLAN_QUERY, (cutoff,)
    predicate, root_params = root_filter("project_path", roots)
    query = f"""
        SELECT timestamp, session_id, duration_ms, project_path FROM llm_requests
        WHERE timestamp >= ? AND duration_ms > 0
          AND typeof(duration_ms) IN ('integer','real')
          AND session_id IS NOT NULL AND session_id != ''
          AND ({predicate})
    """
    return query, "EXPLAIN QUERY PLAN " + query, (cutoff, *root_params)


def query_observability_roots(home, roots, since, now):
    roots = roots or [""]
    db_path = Path(os.environ.get("AIDEVOPS_OBS_DB_FILE", home / ".aidevops/.agent-workspace/observability/llm-requests.db"))
    if not db_path.is_file():
        return {root: {} for root in roots}, False, {root: 0 for root in roots}
    rows = {root: {} for root in roots}
    skipped = {root: 0 for root in roots}
    selected = 0
    query, plan_query, params = observability_query_roots([] if roots == [""] else roots, safe_cutoff(since))
    try:
        with readonly_connection(db_path) as connection:
            write_query_plan(connection, plan_query, params)
            for record in connection.execute(query, params):
                selected += 1
                interval = observability_interval(record, since, now)
                for root in roots:
                    if not path_matches(record[3], root):
                        continue
                    if interval is None:
                        skipped[root] += 1
                    else:
                        append_observability(rows[root], interval)
        write_selected_count(selected)
    except (OSError, sqlite3.Error):
        return {root: {} for root in roots}, False, skipped
    return rows, True, skipped
