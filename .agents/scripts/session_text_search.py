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
    """Return about EXCERPT_CHARS of text around the first matched term."""
    flat = re.sub(r"\s+", " ", text or "").strip()
    folded = flat.casefold()
    pos = -1
    if len(folded) == len(flat):
        hits = [folded.find(t) for t in terms if folded.find(t) >= 0]
        pos = min(hits) if hits else -1
    start = max(0, pos - EXCERPT_CHARS // 3) if pos >= 0 else 0
    snippet = flat[start:start + EXCERPT_CHARS]
    prefix = "..." if start > 0 else ""
    suffix = "..." if start + EXCERPT_CHARS < len(flat) else ""
    return prefix + snippet + suffix


def iso_time(value):
    """Convert OpenCode epoch seconds or milliseconds to UTC ISO 8601."""
    try:
        stamp = int(value or 0)
    except (TypeError, ValueError):
        return ""
    if stamp <= 0:
        return ""
    if stamp > 20000000000:
        stamp //= 1000
    return datetime.fromtimestamp(stamp, timezone.utc).strftime(
        "%Y-%m-%dT%H:%M:%SZ")


def table_columns(conn, table):
    """Return the set of column names of *table* (empty when missing)."""
    rows = conn.execute(
        "SELECT name FROM pragma_table_info(?)", (table,)).fetchall()
    return {row[0] for row in rows}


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
    if not args.include_children and "parent_id" in session_cols:
        sql.append("  AND COALESCE(s.parent_id, '') = ''")
    if args.directory:
        sql.append(f"  AND {directory} LIKE ?")
        params.append(f"%{args.directory}%")
    # The Python matcher runs last, only on rows that passed cheap filters.
    sql.append("  AND aidevops_text_match(json_extract(p.data, '$.text'))")
    return "\n".join(sql), params


def collect_rows(cursor, label, terms, found):
    """Keep the newest matching message per session from *cursor* rows."""
    for sid, title, directory, created, text in cursor:
        key = (label, sid)
        previous = found.get(key)
        if previous and int(previous["_time"] or 0) >= int(created or 0):
            continue
        found[key] = {
            "source": label, "id": sid, "title": title,
            "directory": directory, "time": iso_time(created),
            "excerpt": excerpt(text, terms), "_time": int(created or 0),
        }


def search_db(label, path, args, matcher):
    """Search one database; return (status dict, list of result dicts)."""
    status = {"source": label, "status": "ok", "matches": 0}
    found = {}
    deadline = time.monotonic() + args.timeout
    uri = Path(path).resolve().as_uri() + "?mode=ro"
    try:
        with contextlib.closing(
                sqlite3.connect(uri, uri=True, timeout=5)) as conn:
            conn.execute("PRAGMA busy_timeout=5000")
            conn.execute("PRAGMA query_only=1")
            needed = {"session", "message", "part"}
            if not all(table_columns(conn, name) for name in needed):
                status["status"] = "skipped"
                status["detail"] = "no session/message/part tables"
                return status, []
            conn.create_function("aidevops_text_match", 1, matcher,
                                 deterministic=True)
            conn.set_progress_handler(
                lambda: 1 if time.monotonic() > deadline else 0,
                PROGRESS_STEPS)
            sql, params = build_query(table_columns(conn, "session"), args)
            collect_rows(conn.execute(sql, params), label, args.terms, found)
    except sqlite3.OperationalError as exc:
        if "interrupt" in str(exc).lower():
            status["status"] = "partial"
            status["detail"] = f"time limit {args.timeout:g}s reached"
        else:
            status["status"] = "error"
            status["detail"] = str(exc)
    except sqlite3.Error as exc:
        status["status"] = "error"
        status["detail"] = str(exc)
    status["matches"] = len(found)
    return status, list(found.values())


def parse_db_specs(specs):
    """Split LABEL=PATH specs, skipping malformed or missing entries."""
    parsed = []
    for spec in specs:
        label, sep, path = spec.partition("=")
        if sep and label and path and Path(path).is_file():
            parsed.append((label, path))
    return parsed


def print_table(results, statuses):
    """Print human-readable results and any non-ok database statuses."""
    if not results:
        print("No OpenCode sessions with matching message text found")
    for row in results:
        print(f"{row['time']:<20} {row['source']:<24.24} {row['id']:<30} "
              f"{row['title'][:60]}")
        if row["directory"]:
            print(f"    dir: {row['directory']}")
        print(f"    > {row['excerpt']}")
    for status in statuses:
        if status["status"] != "ok":
            print(f"[{status['status']}] {status['source']}: "
                  f"{status.get('detail', '')}", file=sys.stderr)


def main(argv=None):
    """Entry point."""
    args = parse_args(sys.argv[1:] if argv is None else argv)
    matcher = make_matcher(args.terms, args.match)
    statuses, results = [], []
    for label, path in parse_db_specs(args.db):
        status, rows = search_db(label, path, args, matcher)
        statuses.append(status)
        results.extend(rows)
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
