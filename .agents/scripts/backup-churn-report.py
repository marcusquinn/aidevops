#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Rank backup churn from Backblaze's per-day "last files transmitted" logs.

Read-only. Each log line ends with " - /absolute/path"; deduplicated
(0-byte) uploads still count, because the client must still scan, hash and
record every new file. Directories are drilled down only while a child
holds at least --min-files uploads. Path segments that look volatile
(timestamps, PIDs, hashes) collapse into "*", so rotating snapshot or
worker-branch directories appear as one row instead of hundreds.

Modes:
  report (default)   ranked hot directories with Backblaze/Time Machine status
  --count-paths P..  upload counts under each given path prefix, one per line
"""

import argparse
import collections
import itertools
import json
import os
import re
import subprocess  # nosec B404 -- fixed read-only tmutil query only, never a shell
import sys

TMUTIL = "/usr/bin/tmutil"
VOLATILE = re.compile(r"\d{6,}|^[0-9a-fA-F]{16,}$")
# Optional leading timestamp; the first " - /" starts the uploaded path.
UPLOAD_LINE = re.compile(r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})?.*? - (/.*)$")
BZ_FILTER = re.compile(r'<bzdirfilter\s+dir="([^"]*)"\s+whichfiles="([^"]*)"')
TM_MARKERS = (("[Excluded]", "excluded"), ("[Included]", "included"))
ADVICE_BZ = "uploads despite a Backblaze rule; check the rule path"
ADVICE_TM = "Time Machine excludes it but Backblaze still uploads; add a Backblaze folder exclusion"


class Node(object):
    __slots__ = ("count", "children")

    def __init__(self):
        self.count = 0
        self.children = {}


def recent_logs(logs_dir, days):
    try:
        names = os.listdir(logs_dir)
    except OSError:
        names = []
    paths = [os.path.join(logs_dir, n) for n in names if n.endswith(".log")]
    readable = [p for p in paths if os.access(p, os.R_OK)]
    return sorted(readable, key=os.path.getmtime, reverse=True)[:days]


def read_lines(path):
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        yield from handle


def iter_uploads(log_paths):
    """Yield (timestamp_or_None, absolute_path) for each logged upload."""
    lines = itertools.chain.from_iterable(read_lines(p) for p in log_paths)
    matches = (UPLOAD_LINE.match(line.rstrip("\n")) for line in lines)
    return (m.groups() for m in matches if m)


def dir_key(path):
    """Parent directory segments, ending at "*" for the first volatile segment."""
    segments = [s for s in os.path.dirname(path).split("/") if s]
    cut = next((i for i, s in enumerate(segments) if VOLATILE.search(s)), None)
    if cut is None:
        return tuple(segments)
    return tuple(segments[:cut]) + ("*",)


def build_tree(log_paths):
    root = Node()
    stamps = set()
    for stamp, path in iter_uploads(log_paths):
        stamps.add(stamp)
        root.count += 1
        node = root
        for segment in dir_key(path):
            node = node.children.setdefault(segment, Node())
            node.count += 1
    stamps.discard(None)
    return root, min(stamps, default=None), max(stamps, default=None)


def hot_paths(node, segments, min_files, rows):
    """Append (path, uploads, is_remainder) rows; "*" nodes are always leaves."""
    heavy = [(name, child) for name, child in node.children.items() if child.count >= min_files]
    for name, child in heavy:
        hot_paths(child, segments + [name], min_files, rows)
    remainder = node.count - sum(child.count for _, child in heavy)
    # A leaf row covers the whole node; a drilled-down node keeps a row only
    # for what its heavy children did not cover, and only when that is hot.
    if not heavy or remainder >= min_files:
        rows.append(("/" + "/".join(segments), remainder, bool(heavy)))


def bz_filters(bzinfo):
    try:
        with open(bzinfo, "r", encoding="utf-8", errors="replace") as handle:
            text = handle.read()
    except OSError:
        return None
    return [(m.group(1).lower(), m.group(2).lower()) for m in BZ_FILTER.finditer(text)]


def bz_status(filters, path):
    """Longest matching Backblaze directory rule wins."""
    if filters is None:
        return "unknown"
    key = path.lower().rstrip("/") + "/"
    best = max(((len(d), w) for d, w in filters if key.startswith(d)), default=(0, ""))
    return "excluded" if best[1] == "none" else "included"


def tm_status(path):
    """tmutil failure (non-macOS, missing path) leaves the status unknown."""
    try:
        output = subprocess.run(  # nosec B603 -- absolute system tmutil, fixed read-only argv, path is data, no shell
            [TMUTIL, "isexcluded", path], capture_output=True, text=True, timeout=20, check=False
        ).stdout
    except (OSError, subprocess.SubprocessError):
        output = ""
    return next((status for marker, status in TM_MARKERS if marker in output), "unknown")


def advice(bz, tm, remainder):
    if remainder:
        return ""
    if bz == "excluded":
        return ADVICE_BZ
    return ADVICE_TM if tm == "excluded" else ""


def row_result(filters, total, path, count, remainder):
    concrete = path[:-2] if path.endswith("/*") else path
    bz = bz_status(filters, concrete)
    tm = tm_status(concrete)
    return {
        "path": path,
        "uploads": count,
        "remainder": remainder,
        "share": round(100.0 * count / total, 1),
        "backblaze": bz,
        "time_machine": tm,
        "advice": advice(bz, tm, remainder),
    }


def count_paths(log_paths, prefixes):
    keys = [p.rstrip("/") + "/" for p in prefixes]
    unique = set(keys)
    counts = collections.Counter()
    for _, path in iter_uploads(log_paths):
        counts.update(k for k in unique if path.startswith(k))
    print("\n".join(str(counts[k]) for k in keys))
    return 0


def build_payload(args, log_paths):
    root, first, last = build_tree(log_paths)
    rows = []
    hot_paths(root, [], args.min_files, rows)
    # Drop the root row: it only means no directory reached the threshold.
    rows = sorted((r for r in rows if r[0] != "/"), key=lambda row: row[1], reverse=True)
    filters = bz_filters(args.bzinfo)
    return {
        "logs": [os.path.basename(p) for p in log_paths],
        "total_uploads": root.count,
        "first": first,
        "last": last,
        "min_files": args.min_files,
        "hot_paths": [row_result(filters, root.count, *row) for row in rows[: args.top]],
    }


def print_text(payload):
    print("Backup churn from Backblaze upload logs (read-only)")
    print("Logs: %s" % (", ".join(payload["logs"]) or "none"))
    print("Uploads: %d between %s and %s" % (payload["total_uploads"], payload["first"], payload["last"]))
    print("Rows: directories with >= %d uploads; '*' collapses rotating names\n" % payload["min_files"])
    if not payload["hot_paths"]:
        print("No directory reached the threshold.")
    for row in payload["hot_paths"]:
        suffix = " (other files)" if row["remainder"] else ""
        print("%8d %5.1f%%  bz=%-8s tm=%-8s %s%s" % (
            row["uploads"], row["share"], row["backblaze"], row["time_machine"], row["path"], suffix))
        if row["advice"]:
            print("%25s-> %s" % ("", row["advice"]))
    print("\nReview included rows: exclude generated, cache or rotating state from both")
    print("Backblaze (Settings > Exclusions) and Time Machine; keep source files and .git objects.")
    return 0


def positive_int(text):
    value = int(text)
    if value < 1:
        raise argparse.ArgumentTypeError("must be a positive integer")
    return value


def main(argv):
    parser = argparse.ArgumentParser(description="Rank backup churn from Backblaze upload logs")
    parser.add_argument("--logs-dir", required=True)
    parser.add_argument("--bzinfo", default="")
    parser.add_argument("--days", type=positive_int, default=2, help="newest N daily logs (default 2)")
    parser.add_argument("--min-files", type=positive_int, default=1000)
    parser.add_argument("--top", type=positive_int, default=25)
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--count-paths", nargs="+", default=None)
    args = parser.parse_args(argv)
    log_paths = recent_logs(args.logs_dir, args.days)
    if args.count_paths is not None:
        return count_paths(log_paths, args.count_paths)
    payload = build_payload(args, log_paths)
    if args.json:
        print(json.dumps(payload, indent=2))
        return 0
    return print_text(payload)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
