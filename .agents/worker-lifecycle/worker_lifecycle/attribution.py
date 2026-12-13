"""Read-only report: which pass removed a worktree, and which absences have no remover.

The registry journals one event per removal pass (registry retirement, reclaim,
observation-era legacy pass) and one when it finds a reserved tree already gone.
This module joins them by path so "who removed this tree" needs no ad-hoc SQL.
It opens the database with ``mode=ro`` and never takes the cleanup lock, so it
works while a cleanup pass is running (WAL readers do not block on the writer).
"""

from __future__ import annotations

import argparse
from collections import Counter
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import sqlite3

from .retirement_proof_paths import RECLAIM_TYPE, RECONSTRUCTIBLE_TYPE

DEFAULT_WINDOW = timedelta(days=7)
ABSENCE_TYPE = "worktree-absence-reconciled"
RETIRED_TYPE = "worktree-retired"
# Event type -> remover. Absence reconciliation is reported, never a remover.
REMOVERS = {
    RETIRED_TYPE: "registry",
    RECLAIM_TYPE: "reclaim",
    RECONSTRUCTIBLE_TYPE: "legacy",
}
HISTORY_LIMIT = 1000
UNATTRIBUTED_NOTE = (
    "removed outside registry, reclaim and legacy passes "
    "(e.g. manual git worktree remove or worktree-helper.sh clean)"
)


def timestamp(value: datetime) -> str:
    """Format like the journal's recorded_at so string comparison is chronological."""
    moment = value.astimezone(timezone.utc)
    return moment.strftime("%Y-%m-%dT%H:%M:%S.") + f"{moment.microsecond // 1000:03d}Z"


def parse_since(value: str | None, now: datetime | None = None) -> str:
    if value is None:
        return timestamp((now or datetime.now(timezone.utc)) - DEFAULT_WINDOW)
    try:
        parsed = datetime.fromisoformat(value[:-1] + "+00:00" if value.endswith("Z") else value)
    except ValueError as error:
        raise ValueError("invalid-since-timestamp") from error
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return timestamp(parsed)


def open_readonly(state_dir: Path) -> sqlite3.Connection:
    database = state_dir.absolute() / "registry.sqlite3"
    if not database.is_file():
        raise ValueError("registry-not-found")
    connection = sqlite3.connect(database.as_uri() + "?mode=ro", uri=True,
                                 timeout=5, isolation_level=None)
    connection.row_factory = sqlite3.Row
    connection.execute("PRAGMA query_only=ON")
    return connection


def _removal_path(connection: sqlite3.Connection, kind: str, payload: dict) -> str | None:
    if kind == RECLAIM_TYPE:
        value = payload.get("path")
    elif kind == RECONSTRUCTIBLE_TYPE:
        value = payload.get("source")
    else:
        return _generation_path(connection, payload.get("generation_id"))
    return value if isinstance(value, str) else None


def _generation_path(connection: sqlite3.Connection, generation: object) -> str | None:
    """Resolve a retired generation's path: generations table, then its admission event."""
    if not isinstance(generation, str):
        return None
    row = connection.execute("SELECT path FROM generations WHERE generation_id=?", (generation,)).fetchone()
    if row is not None:
        return row["path"]
    row = connection.execute(
        "SELECT json_extract(payload,'$.path') AS path FROM events "
        "WHERE json_extract(payload,'$.generation_id')=? "
        "AND json_extract(payload,'$.type') IN ('open-admission','created-worktree') "
        "AND json_extract(payload,'$.path') IS NOT NULL ORDER BY sequence LIMIT 1",
        (generation,),
    ).fetchone()
    return row["path"] if row is not None else None


def _removals(connection: sqlite3.Connection) -> list[dict]:
    """Every removal event, oldest first; memory is bounded by removals, not the journal."""
    removals = []
    cursor = connection.execute(
        "SELECT sequence, recorded_at, payload FROM events "
        "WHERE json_extract(payload,'$.type') IN (SELECT value FROM json_each(?)) "
        "ORDER BY sequence", (json.dumps(list(REMOVERS)),),
    )
    for row in cursor:
        payload = json.loads(row["payload"])
        kind = payload.get("type")
        removals.append({
            "sequence": row["sequence"], "recorded_at": row["recorded_at"], "type": kind,
            "remover": REMOVERS[kind], "path": _removal_path(connection, kind, payload),
        })
    return removals


def _absences(connection: sqlite3.Connection, since: str) -> list[dict]:
    rows = connection.execute(
        "SELECT sequence, recorded_at, json_extract(payload,'$.path') AS path, "
        "json_extract(payload,'$.generation_id') AS generation_id, "
        "json_extract(payload,'$.restore_proof.generation_id') AS proof_generation, "
        "json_extract(payload,'$.restore_proof.operation') AS proof_operation, "
        "json_extract(payload,'$.restore_proof.removed_at') AS proof_time, "
        "json_extract(payload,'$.outcome') AS outcome FROM events "
        "WHERE json_extract(payload,'$.type')=? AND recorded_at>=? ORDER BY sequence",
        (ABSENCE_TYPE, since),
    )
    return [dict(row) for row in rows]


def _history(connection: sqlite3.Connection, path: str) -> list[dict]:
    generations = {
        row[0] for row in connection.execute("SELECT generation_id FROM generations WHERE path=?", (path,))
    } | {
        row[0] for row in connection.execute(
            "SELECT json_extract(payload,'$.generation_id') FROM events "
            "WHERE json_extract(payload,'$.type') IN ('open-admission','created-worktree') "
            "AND json_extract(payload,'$.path')=?", (path,),
        ) if row[0]
    }
    rows = connection.execute(
        "SELECT sequence, recorded_at, payload FROM events "
        "WHERE instr(payload, ?) > 0 OR json_extract(payload,'$.generation_id') "
        "IN (SELECT value FROM json_each(?)) ORDER BY sequence LIMIT ?",
        (path, json.dumps(sorted(generations)), HISTORY_LIMIT),
    )
    return [
        {"sequence": row["sequence"], "recorded_at": row["recorded_at"],
         "type": json.loads(row["payload"]).get("type")}
        for row in rows
    ]


def _journal_span(connection: sqlite3.Connection) -> dict:
    row = connection.execute("SELECT MIN(recorded_at) AS first, COUNT(*) AS events FROM events").fetchone()
    return {"earliest_event": row["first"], "events": row["events"]}


def attribution_report(state_dir: Path, since: str | None = None, path: str | None = None) -> dict:
    window = parse_since(since)
    connection = open_readonly(state_dir)
    try:
        connection.execute("BEGIN")  # one snapshot for every query below
        if path is not None:
            return {"since": window, "path": path, "journal": _journal_span(connection),
                    "history": _history(connection, path)}
        removals = _removals(connection)
        daily: Counter = Counter(
            (item["recorded_at"][:10], item["remover"]) for item in removals
            if item["recorded_at"] >= window
        )
        absences = _absences(connection, window)
        earlier: dict[str, list[dict]] = {}
        for item in removals:
            if item["path"]:
                earlier.setdefault(item["path"], []).append(item)
        reconciled = []
        for absence in absences:
            prior = [r for r in earlier.get(absence["path"], []) if r["sequence"] < absence["sequence"]]
            removal = prior[-1] if prior else None
            # Producer evidence belongs only to this reconciliation, never to
            # later occupants of this path or the daily cleanup-pass counts.
            if (absence["proof_operation"] and absence["proof_time"] and absence["generation_id"]
                    and absence["proof_generation"] == absence["generation_id"]):
                removal = {"remover": "restore-proof", "type": ABSENCE_TYPE,
                           "recorded_at": absence["proof_time"]}
            reconciled.append({
                "path": absence["path"], "recorded_at": absence["recorded_at"],
                "outcome": absence["outcome"],
                "removed_by": removal["remover"] if removal else None,
                "removal_event": removal["type"] if removal else None,
                "removed_at": removal["recorded_at"] if removal else None,
            })
        return {
            "since": window,
            "journal": _journal_span(connection),
            "daily": [{"day": day, "remover": remover, "count": count}
                      for (day, remover), count in sorted(daily.items())],
            "absences": reconciled,
            "unattributed": [item for item in reconciled if item["removed_by"] is None],
            "unattributed_note": UNATTRIBUTED_NOTE,
        }
    finally:
        connection.close()


def read_only_output(args: argparse.Namespace) -> str:
    """Printable output of the registry's read-only commands (never opens for writing)."""
    if args.operation == "reuse-status":
        from .reuse_exclusion import reuse_status_or_excluded

        return json.dumps(reuse_status_or_excluded(args.state_dir, args.path), sort_keys=True)
    report = attribution_report(args.state_dir, args.since, args.path)
    return json.dumps(report, sort_keys=True) if args.json else render_text(report)


def render_text(report: dict) -> str:
    journal = report["journal"]
    lines = [f"since {report['since']}; journal has {journal['events']} events, "
             f"earliest {journal['earliest_event']} (older events may be archived)"]
    if "history" in report:
        lines.append(f"history for {report['path']}:")
        lines += [f"  {item['recorded_at']}  {item['type']}" for item in report["history"]]
        return "\n".join(lines)
    lines.append("removals per day:")
    lines += [f"  {item['day']}  {item['remover']:<9} {item['count']}" for item in report["daily"]]
    lines.append(f"absence reconciliations: {len(report['absences'])}")
    for item in report["absences"]:
        remover = item["removed_by"] or "UNATTRIBUTED"
        lines.append(f"  {item['recorded_at']}  {remover:<12} {item['path']}")
    lines.append(f"unattributed: {len(report['unattributed'])} ({report['unattributed_note']})")
    return "\n".join(lines)
