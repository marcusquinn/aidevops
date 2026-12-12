#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read one bounded OpenCode v2 log snapshot; emit only fixed-field aggregates."""

import argparse
from collections import Counter
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import stat
import sys


UTC = timezone.utc
FIELD = re.compile(r'([A-Za-z][A-Za-z0-9_.-]*)=("(?:[^"\\]|\\.)*"|[^\s"=]+)(?:\s+|$)')
TYPES = ("entries", "file", "directory", "unknown")
MAX_LINE = 65536


class SafeParser(argparse.ArgumentParser):
    """Never include supplied arguments in diagnostics."""

    def error(self, message):
        self.exit(2, "error: invalid_arguments; use --help\n")


def utc(value):
    """Require explicit UTC, including on all log timestamps."""
    if not value.endswith(("Z", "+00:00")):
        raise ValueError
    result = datetime.fromisoformat(value.replace("Z", "+00:00"))
    return result.astimezone(UTC)


def stamp(value):
    return value.isoformat().replace("+00:00", "Z") if value else None


def fields(line):
    text = line.decode("utf-8", errors="strict").strip()
    result = {}
    end = 0
    for match in FIELD.finditer(text):
        if match.start() != end or match[1] in result:
            raise ValueError
        raw = match[2]
        result[match[1]] = json.loads(raw) if raw.startswith('"') else raw
        end = match.end()
    if end != len(text) or not all(result.get(key) for key in ("timestamp", "run", "message")):
        raise ValueError
    return utc(result["timestamp"]), result


def snapshot(path, limit):
    """Open without following a final symlink; never block on a FIFO/device."""
    if path.name != "opencode.log" or not stat.S_ISREG(path.lstat().st_mode):
        raise ValueError
    flags = os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(path, flags)
    with os.fdopen(fd, "rb") as source:
        before = os.fstat(source.fileno())
        if not stat.S_ISREG(before.st_mode):
            raise ValueError
        offset = max(0, before.st_size - limit)
        source.seek(offset)
        data = source.read(min(limit, before.st_size))
        after = os.fstat(source.fileno())
        current = path.stat()
    changed = (before.st_size != after.st_size or before.st_mtime_ns != after.st_mtime_ns
               or (before.st_dev, before.st_ino) != (current.st_dev, current.st_ino))
    partial = 0
    if offset:
        # Always discard the first fragment; it may have begun before the bound.
        _, separator, data = data.partition(b"\n")
        partial += 1
        if not separator:
            data = b""
    if data and not data.endswith(b"\n"):
        data, _, _ = data.rpartition(b"\n")
        partial += 1
    return data, offset > 0, changed, partial


def summarize(data, start, end):
    records = []
    skipped = 0
    observed = []
    for line in data.splitlines():
        try:
            if len(line) > MAX_LINE:
                raise ValueError
            at, item = fields(line)
        except (ValueError, UnicodeError, RecursionError):
            skipped += 1
            continue
        observed.append(at)
        if start <= at < end:
            records.append((at, item))
    # Interleaved flush batches need not be timestamp-ordered in the shared file.
    records.sort(key=lambda record: record[0])
    counts = Counter()
    types = {kind: Counter() for kind in TYPES}
    roots = set()
    runs = set()
    clients = set()
    stalled = set()
    candidates = set()
    stops = {}
    minutes = Counter()
    disconnect_minutes = Counter()
    supported = 0
    for at, item in records:
        run = item["run"]
        message = item["message"]
        if message in ("watcher subscribe", "watcher started", "watcher stopped"):
            supported += 1
            event = {"watcher subscribe": "subscriptions", "watcher started": "native_starts",
                     "watcher stopped": "native_stops"}[message]
            counts[event] += 1
            kind = item.get("type", "unknown")
            kind = kind if kind in TYPES else "unknown"
            types[kind][event] += 1
            runs.add(run)
            target = item.get("path")
            if not target:
                counts["unpairable_watcher_records"] += 1
                continue
            # Keep raw targets private and exact; don't join Windows/POSIX aliases.
            roots.add(target)
            key = (run, target, kind)
            if event == "native_stops":
                stops[key] = at
                minutes[at.replace(second=0, microsecond=0)] += 1
            elif event == "native_starts":
                previous = stops.pop(key, None)
                if previous is not None and 0 <= (at - previous).total_seconds() <= 1:
                    counts["rapid_reopens"] += 1
                    types[kind]["rapid_reopens"] += 1
        elif message == "cli starting":
            supported += 1
            try:
                args = json.loads(item.get("args", "null"))
            except (ValueError, RecursionError):
                args = None
            if isinstance(args, list) and args and args[0] == "serve" and "--service" in args:
                counts["service_start_attempts"] += 1
                candidates.add(run)
            elif args is None:
                counts["unclassified_cli_starts"] += 1
        elif message in ("event stream connecting", "event stream connected", "event stream disconnected"):
            supported += 1
            clients.add(run)
            event = {"event stream connecting": "client_connect_attempts",
                     "event stream connected": "client_connections",
                     "event stream disconnected": "client_disconnections"}[message]
            counts[event] += 1
            if event == "client_disconnections":
                disconnect_minutes[at.replace(second=0, microsecond=0)] += 1
                if item.get("error") == "Event stream stalled":
                    counts["client_stalls"] += 1
                    stalled.add(run)
        else:
            counts["unsupported_messages"] += 1
    keys = ("subscriptions", "native_starts", "native_stops", "rapid_reopens",
            "unpairable_watcher_records", "service_start_attempts", "unclassified_cli_starts",
            "client_connect_attempts", "client_connections", "client_disconnections", "client_stalls")
    peak = max(minutes.values(), default=0)
    return {
        "observed_record_interval_utc": {"first": stamp(min(observed)) if observed else None,
                                         "last": stamp(max(observed)) if observed else None},
        "selected_records": len(records), "supported_records": supported,
        "skipped_malformed_or_unsupported_format": skipped,
        "unsupported_messages": counts["unsupported_messages"],
        "observed_counts": {key: counts[key] if supported else None for key in keys},
        "watcher_types": {kind: {key: types[kind][key] if supported else None
                                 for key in ("subscriptions", "native_starts", "native_stops", "rapid_reopens")}
                          for kind in TYPES},
        "unique_watcher_roots": len(roots) if supported else None,
        "watcher_runs": len(runs), "client_runs": len(clients),
        "stalled_client_runs": len(stalled), "candidate_service_runs": len(candidates),
        "peak_stop_minute_utc": stamp(min(at for at, value in minutes.items() if value == peak)) if peak else None,
        "peak_stops_per_utc_minute": peak if supported else None,
        "peak_client_disconnections_per_utc_minute": max(disconnect_minutes.values(), default=0) if supported else None,
        "confirmed_service_replacements": None, "distinct_server_outages": None,
    }


def main():
    parser = SafeParser(description=__doc__)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--log", type=Path, help="Identified local regular opencode.log (not a v1 log)")
    source.add_argument("--data-root", type=Path, help="Isolated v2 application data root; reads log/opencode.log only")
    parser.add_argument("--start", required=True, help="Inclusive ISO timestamp with Z or +00:00")
    parser.add_argument("--end", required=True, help="Exclusive ISO timestamp with Z or +00:00")
    parser.add_argument("--max-bytes", type=int, default=8 * 1024 * 1024,
                        help="Tail byte limit, 1..67108864; default 8388608")
    args = parser.parse_args()
    try:
        start, end = utc(args.start), utc(args.end)
        if start >= end or not 1 <= args.max_bytes <= 64 * 1024 * 1024:
            raise ValueError
    except ValueError:
        parser.error("invalid interval or bound")
    base = args.data_root or Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local" / "share") / "opencode"
    path = args.log or base / "log" / "opencode.log"
    try:
        data, bounded, changed, fragments = snapshot(path, args.max_bytes)
        report = summarize(data, start, end)
    except (OSError, ValueError, UnicodeError, RecursionError):
        print('{"schema":1,"status":"input_unavailable_or_invalid","coverage":"unknown"}')
        return 1
    report.update({
        "schema": 1, "status": "partial_evidence", "coverage": "unknown",
        "requested_interval_utc": {"start_inclusive": stamp(start), "end_exclusive": stamp(end)},
        "bytes_parsed": len(data), "tail_limited": bounded, "snapshot_changed": changed,
        "discarded_boundary_fragments": fragments,
        "interpretation": ["Counts are observations, not complete interval totals; missing evidence is unknown.",
                           "Rapid reopens pair one stop with the next start of the same run, exact target and type within one second.",
                           "Entries watches are non-recursive; subscriptions are not native lifetimes or skill-only evidence.",
                           "Client runs cannot reliably be joined to detached servers; outages and replacements remain unknown.",
                           "Timing and log volume do not establish CPU use or stall causation.",
                           "Only v2 key=value records are supported; Rust interpolated messages and v1 formats are not counted."],
    })
    print(json.dumps(report, sort_keys=True, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    sys.exit(main())
