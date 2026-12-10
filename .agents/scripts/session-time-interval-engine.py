#!/usr/bin/env python3
"""CLI entrypoint for assistant session interval aggregation."""

from __future__ import annotations

import argparse
import json
import os
import signal
import sys
import tempfile
import time
from pathlib import Path

from session_time_aggregate import aggregate
from session_time_common import DAY_MS, WINDOWS, completed_day_window, path_matches
from session_time_db import READ_ERROR, UNSUPPORTED_SCHEMA, db_paths
from session_time_db_roots import query_observability_roots, query_session_db_roots
from session_time_incremental import collect_incremental
from session_time_state import maybe_collect_snapshot

try:
    from profile_harness_metrics import collect_external_sessions as _collect_external_sessions
except ImportError:
    _collect_external_sessions = None

STATUS_UNAVAILABLE = "unavailable"


def session_failure(failures, any_read):
    """Failure that must not publish as ok, or None (GH#40778).

    An unsupported schema never fixes itself, so it always surfaces. A read
    error surfaces only when no session source was readable: otherwise the
    observability rows alone would publish every session as a worker.
    """
    if UNSUPPORTED_SCHEMA in failures:
        return UNSUPPORTED_SCHEMA
    return READ_ERROR if failures and not any_read else None


def parser():
    result = argparse.ArgumentParser()
    result.add_argument("--repo", action="append", default=[])
    result.add_argument("--all-dirs", action="store_true")
    result.add_argument("--batch", action="store_true")
    result.add_argument("--db-path", default="")
    result.add_argument("--cache-file", default="")
    result.add_argument("--period", choices=tuple(WINDOWS) + ("profile", "all"), default="month")
    result.add_argument("--now-ms", type=int, default=int(time.time() * 1000))
    return result


def _place_external_row(row, roots, sessions, seen):
    directory = row.get("directory") or ""
    sid = row["session_id"]
    matched = False
    for root in roots:
        if path_matches(directory, root):
            matched = True
            if sid not in seen[root]:
                sessions[root].append(row)
                seen[root].add(sid)
    return matched


def _append_external_sessions(home, explicit, roots, since, sessions, seen):
    if explicit or _collect_external_sessions is None:
        return False
    if os.environ.get("PROFILE_HARNESS_USAGE_DISABLED") == "1":
        return False
    found_any = False
    for row in _collect_external_sessions(home):
        if int(row.get("last") or 0) >= since:
            found_any = _place_external_row(row, roots, sessions, seen) or found_any
    return found_any


def collect_sessions(home, explicit, roots, since):
    sessions = {root: [] for root in roots}
    seen = {root: set() for root in roots}
    skipped_rows = {root: 0 for root in roots}
    # One reason per source; None marks a source that was read.
    failures = set()
    for db_path in db_paths(home, explicit):
        queried, failure, skipped = query_session_db_roots(db_path, roots, since)
        failures.add(failure)
        for root in roots:
            skipped_rows[root] += skipped[root]
            for row in queried[root]:
                if row["session_id"] not in seen[root]:
                    sessions[root].append(row)
                    seen[root].add(row["session_id"])
    ext_read = _append_external_sessions(home, explicit, roots, since, sessions, seen)
    any_read = (None in failures) or ext_read
    failures.discard(None)
    source_ok = {root: any_read for root in roots}
    return sessions, source_ok, skipped_rows, session_failure(failures, any_read)


def collect_population(args, roots, since):
    """Collect sessions and observability rows; incremental for the profile run."""
    home = Path.home()
    state_file = os.environ.get("AIDEVOPS_SESSION_TIME_STATE_FILE", "")
    if state_file and args.period == "profile" and roots == [""]:
        return collect_incremental(home, args.db_path, state_file, since, args.now_ms)
    snapshot = maybe_collect_snapshot(state_file, args.db_path, roots, since, args.now_ms)
    if snapshot is not None:
        return snapshot
    sessions, session_ok, skipped, failure = collect_sessions(home, args.db_path, roots, since)
    obs_rows, obs_ok, obs_skipped = query_observability_roots(home, roots, since, args.now_ms)
    return {
        "sessions": sessions, "session_ok": session_ok, "skipped": skipped,
        "obs_rows": obs_rows, "obs_ok": obs_ok, "obs_skipped": obs_skipped,
        "complete": True, "session_failure": failure,
    }


def requested_periods(period):
    if period == "profile":
        return ["day", "week", "28d", "year"]
    if period == "all":
        return ["day", "week", "month", "quarter", "year"]
    return [period]


def aggregate_periods(periods, context, completed_days=False):
    result = {}
    for period in periods:
        if completed_days:
            days = WINDOWS.get(period, WINDOWS["month"]) // DAY_MS
            since, end = completed_day_window(context["now"], days)
            semantics = "completed-local-calendar-days"
        else:
            since, end = context["now"] - WINDOWS.get(period, WINDOWS["month"]), context["now"]
            semantics = "rolling-clock-window"
        result[period] = aggregate(context["sessions"], context["obs_rows"], since, end, context["source_ok"])
        result[period]["skipped_malformed_rows"] = context["skipped"]
        result[period]["period_start_ms"] = since
        result[period]["period_end_ms"] = end
        result[period]["period_semantics"] = semantics
        if context.get("session_failure"):
            # A session source could not be read (GH#40778): a partial
            # population must not publish as ok, and a schema the collector
            # cannot read must not freeze previously published data.
            result[period]["status"] = STATUS_UNAVAILABLE
            result[period]["reason"] = context["session_failure"]
        elif not context.get("complete", True):
            # Partial first build: callers keep previously published data.
            result[period]["status"] = "incomplete"
            if context.get("incomplete_sources"):
                result[period]["incomplete_sources"] = context["incomplete_sources"]
    return result


def write_cache(cache_file, payloads):
    if not cache_file:
        return
    path = Path(cache_file)
    if path.is_symlink() or not path.parent.is_dir():
        raise OSError("session-time cache path is not a safe regular-file target")
    current = {}
    if path.is_file():
        loaded = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(loaded, dict):
            current = loaded
    for root, period_payloads in payloads.items():
        cached_periods = current.get(root, {})
        if not isinstance(cached_periods, dict):
            cached_periods = {}
        cached_periods.update(period_payloads)
        current[root] = cached_periods
    handle, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        os.fchmod(handle, 0o600)
        with os.fdopen(handle, "w", encoding="utf-8") as stream:
            json.dump(current, stream, indent=2, sort_keys=True)
            stream.write("\n")
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def _handle_sigterm(_signum, _frame):
    raise SystemExit(143)


def main():
    signal.signal(signal.SIGTERM, _handle_sigterm)
    args = parser().parse_args()
    if args.all_dirs and args.repo:
        raise SystemExit("--all-dirs cannot be combined with --repo")
    roots = [""] if args.all_dirs else [os.path.abspath(item) for item in (args.repo or ["."])]
    roots = list(dict.fromkeys(roots))
    population = collect_population(args, roots, args.now_ms - WINDOWS["year"] - 2 * DAY_MS)
    periods = requested_periods(args.period)
    payloads = {}
    for root in roots:
        context = {
            "sessions": population["sessions"][root],
            "obs_rows": population["obs_rows"][root],
            "now": args.now_ms,
            "source_ok": population["session_ok"][root] or population["obs_ok"],
            "skipped": population["skipped"][root] + population["obs_skipped"][root],
            "complete": population["complete"],
            "incomplete_sources": population.get("incomplete_sources", []),
            "session_failure": population.get("session_failure"),
        }
        result = aggregate_periods(periods, context, args.period == "profile")
        payloads[root] = result if len(periods) > 1 else result[periods[0]]
    if args.period != "profile":
        cache_payloads = {
            root: result if len(periods) > 1 else {periods[0]: result}
            for root, result in payloads.items()
        }
        write_cache(args.cache_file, cache_payloads)
    payload = payloads if args.batch or len(roots) > 1 else payloads[roots[0]]
    print(json.dumps(payload, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
