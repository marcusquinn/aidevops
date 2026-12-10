#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Bounded full-text search of OpenCode session messages (GH#40642).

Called by `opencode-db-maintenance-helper.sh sessions --text TERM`. Each
database is opened read-only (`mode=ro`, never `sqlite3 -readonly`, which
fails on live WAL databases) and searched under a per-database deadline.
Only text parts of the chosen role are matched; tool output and synthetic
parts are skipped. Terms are bound/compared in Python with str.casefold(),
so Cyrillic and other non-ASCII scripts match case-insensitively.

Output: a table, or with --json an object with "results" and "databases".
A database that hit the deadline is reported "partial", never "no match".
Excerpts are the operator's own transcript text: treat them as data.
"""

import argparse
import contextlib
import json
import re
import sqlite3
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

from opencode_db_compat import extract_v2_text_parts, parse_json_dict

EXCERPT_CHARS = 160
PROGRESS_STEPS = 20000


def parse_args(argv):
    """Parse command-line arguments."""
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--db", action="append", default=[],
                        help="LABEL=PATH database to search (repeatable)")
    parser.add_argument("--term", action="append", default=[], required=True)
    parser.add_argument("--match", choices=("any", "all"), default="any")
    parser.add_argument("--role", choices=("user", "assistant", "any"),
                        default="user")
    parser.add_argument("--directory", default="")
    parser.add_argument("--include-children", action="store_true")
    parser.add_argument("--limit", type=int, default=20)
    parser.add_argument("--timeout", type=float, default=20.0,
                        help="per-database time limit in seconds")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    args.terms = [t.casefold() for t in args.term if t.strip()]
    if not args.terms:
        parser.error("--term must not be empty")
    if args.limit < 1 or args.timeout <= 0:
        parser.error("--limit and --timeout must be positive")
    return args


def make_matcher(terms, mode):
    """Return a predicate over raw text using casefolded term matching."""
    combine = all if mode == "all" else any

    def matches(text):
        if not text:
            return 0
        folded = str(text).casefold()
        return 1 if combine(term in folded for term in terms) else 0

    return matches


def excerpt(text, terms):
    """Return about EXCERPT_CHARS of text around the first matched term.

    Positions come from the casefolded text; a rare length change under
    casefold (for example German sharp s) only shifts the window slightly.
    """
    flat = re.sub(r"\s+", " ", text or "").strip()
    folded = flat.casefold()
    pos = min((i for i in map(folded.find, terms) if i >= 0), default=0)
    start = max(0, pos - EXCERPT_CHARS // 3)
    end = start + EXCERPT_CHARS
    return ("..." * (start > 0)) + flat[start:end] + ("..." * (end < len(flat)))


def iso_time(stamp):
    """Convert OpenCode epoch milliseconds (or seconds) to UTC ISO 8601."""
    seconds = stamp // 1000 if stamp > 20000000000 else stamp
    return datetime.fromtimestamp(max(seconds, 0), timezone.utc).strftime(
        "%Y-%m-%dT%H:%M:%SZ")


def table_columns(conn, table):
    """Return the set of column names of *table* (empty when missing)."""
    rows = conn.execute(
        "SELECT name FROM pragma_table_info(?)", (table,)).fetchall()
    return {row[0] for row in rows}


def _append_session_filters(sql, params, session_cols, args):
    directory = "s.directory" if "directory" in session_cols else "''"
    if not args.include_children and "parent_id" in session_cols:
        sql.append("  AND COALESCE(s.parent_id, '') = ''")
    if args.directory:
        sql.append(f"  AND {directory} LIKE ?")
        params.append(f"%{args.directory}%")


def _record_match(found, label, row, text, terms):
    sid, title, directory, created = row
    created = int(created or 0)
    if not text or found.get(sid, {}).get("_time", -1) >= created:
        return
    found[sid] = {
        "source": label, "id": sid, "title": title,
        "directory": directory, "time": iso_time(created),
        "excerpt": excerpt(text, terms), "_time": created,
    }


def build_query(session_cols, args):
    """Build the read-only search SQL and its bound parameters."""
    title = "s.title" if "title" in session_cols else "''"
    directory = "s.directory" if "directory" in session_cols else "''"
    sql = [
        f"SELECT s.id, COALESCE({title}, ''), COALESCE({directory}, ''),",
        "       m.time_created, json_extract(p.data, '$.text')",
        "FROM part p",
        "JOIN message m ON m.id = p.message_id",
        "JOIN session s ON s.id = p.session_id",
        "WHERE json_extract(p.data, '$.type') = 'text'",
        "  AND COALESCE(json_extract(p.data, '$.synthetic'), 0) = 0",
    ]
    params = []
    if args.role != "any":
        sql.append("  AND json_extract(m.data, '$.role') = ?")
        params.append(args.role)
    _append_session_filters(sql, params, session_cols, args)
    # The Python matcher runs last, only on rows that passed cheap filters.
    sql.append("  AND aidevops_text_match(json_extract(p.data, '$.text'))")
    return "\n".join(sql), params


def collect_rows(cursor, label, terms, found):
    """Keep the newest matching message per session from *cursor* rows."""
    for sid, title, directory, created, text in cursor:
        _record_match(found, label, (sid, title, directory, created), text, terms)


def build_v2_query(session_cols, args):
    """Build the read-only search SQL for OpenCode 2 session_v2/session_message."""
    title = "s.title" if "title" in session_cols else "''"
    directory = "s.directory" if "directory" in session_cols else "''"
    role_clause = "WHERE m.type IN ('user', 'assistant')" if args.role == "any" else "WHERE m.type = ?"
    params = [] if args.role == "any" else [args.role]
    sql = [
        f"SELECT s.id, COALESCE({title}, ''), COALESCE({directory}, ''),",
        "       m.time_created, m.type, m.data",
        "FROM session_message m",
        "JOIN session_v2 s ON s.id = m.session_id",
        role_clause,
    ]
    _append_session_filters(sql, params, session_cols, args)
    sql.append("  AND aidevops_v2_text_match(m.type, m.data)")
    return "\n".join(sql), params


def _extract_v2_joined_text(msg_type, raw_data):
    parsed = parse_json_dict(raw_data)
    return "\n".join(extract_v2_text_parts(str(msg_type or ""), parsed)) if parsed is not None else ""


def collect_v2_rows(cursor, label, terms, found):
    """Keep the newest matching V2 message per session from *cursor* rows."""
    for sid, title, directory, created, msg_type, raw_data in cursor:
        text = _extract_v2_joined_text(msg_type, raw_data)
        _record_match(found, label, (sid, title, directory, created), text, terms)


def search_db(label, path, args, matcher):
    """Search one database (V1, V2, or hybrid); return (status dict, results)."""
    status = {"source": label, "status": "ok", "matches": 0}
    found = {}
    deadline = time.monotonic() + args.timeout
    uri = Path(path).resolve().as_uri() + "?mode=ro"
    try:
        with contextlib.closing(
                sqlite3.connect(uri, uri=True, timeout=5)) as conn:
            conn.execute("PRAGMA busy_timeout=5000")
            conn.execute("PRAGMA query_only=1")
            v1_session_cols = table_columns(conn, "session")
            has_v1 = bool(v1_session_cols and table_columns(conn, "message")
                          and table_columns(conn, "part"))
            v2_session_cols = table_columns(conn, "session_v2")
            has_v2 = bool(v2_session_cols and table_columns(conn, "session_message"))
            if not has_v1 and not has_v2:
                status["status"] = "skipped"
                status["detail"] = "no session/message/part or session_v2/session_message tables"
                return status, []
            conn.create_function("aidevops_text_match", 1, matcher,
                                 deterministic=True)
            conn.create_function(
                "aidevops_v2_text_match",
                2,
                lambda mtype, raw: matcher(_extract_v2_joined_text(mtype, raw)),
                deterministic=True,
            )
            conn.set_progress_handler(
                lambda: 1 if time.monotonic() > deadline else 0,
                PROGRESS_STEPS)
            if has_v2:
                sql, params = build_v2_query(v2_session_cols, args)
                collect_v2_rows(conn.execute(sql, params), label, args.terms, found)
            if has_v1:
                sql, params = build_query(v1_session_cols, args)
                collect_rows(conn.execute(sql, params), label, args.terms, found)
    except sqlite3.Error as exc:
        # The progress-handler deadline surfaces as "interrupted".
        timed_out = "interrupt" in str(exc).lower()
        status["status"] = "partial" if timed_out else "error"
        status["detail"] = (f"time limit {args.timeout:g}s reached"
                            if timed_out else str(exc))
    status["matches"] = len(found)
    return status, list(found.values())


def parse_db_specs(specs):
    """Split LABEL=PATH specs, keeping only existing database files."""
    pairs = (spec.partition("=") for spec in specs)
    return [(label, path) for label, _, path in pairs
            if label and Path(path or "-").is_file()]


def print_table(results, statuses):
    """Print human-readable results and any non-ok database statuses."""
    lines = [f"{r['time']:<20} {r['source']:<24.24} {r['id']:<30} "
             f"{r['title'][:60]}\n    dir: {r['directory']}\n"
             f"    > {r['excerpt']}" for r in results]
    print("\n".join(lines) or
          "No OpenCode sessions with matching message text found")
    for status in (s for s in statuses if s["status"] != "ok"):
        print(f"[{status['status']}] {status['source']}: "
              f"{status.get('detail', '')}", file=sys.stderr)


def _dedupe_results_by_session_id(rows):
    """Deduplicate search hits by session ID across DBs, preferring newest and V2."""
    ordered = sorted(rows, key=lambda r: (r["_time"], "v2" in str(r.get("source", "")).lower()))
    return list({r["id"]: r for r in ordered}.values())


def main(argv=None):
    """Entry point."""
    args = parse_args(argv)
    matcher = make_matcher(args.terms, args.match)
    statuses, results = [], []
    for label, path in parse_db_specs(args.db):
        status, rows = search_db(label, path, args, matcher)
        statuses.append(status)
        results.extend(rows)
    results = _dedupe_results_by_session_id(results)
    results.sort(key=lambda row: row["_time"], reverse=True)
    results = results[:args.limit]
    for row in results:
        row.pop("_time", None)
    if args.json:
        json.dump({"results": results, "databases": statuses}, sys.stdout,
                  ensure_ascii=False, indent=2)
        sys.stdout.write("\n")
    else:
        print_table(results, statuses)
    return 0


if __name__ == "__main__":
    sys.exit(main())
