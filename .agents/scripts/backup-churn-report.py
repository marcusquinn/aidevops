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
import json
import os
import re
import subprocess
import sys

VOLATILE_DIGITS = re.compile(r"\d{6,}")
VOLATILE_HEX = re.compile(r"^[0-9a-fA-F]{16,}$")
LINE_TIME = re.compile(r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})")


def is_volatile(segment):
    return bool(VOLATILE_DIGITS.search(segment) or VOLATILE_HEX.match(segment))


def recent_logs(logs_dir, days):
    try:
        names = [n for n in os.listdir(logs_dir) if n.endswith(".log")]
    except OSError:
        return []
    paths = [os.path.join(logs_dir, n) for n in names]
    paths = [p for p in paths if os.path.isfile(p) and os.access(p, os.R_OK)]
    paths.sort(key=os.path.getmtime, reverse=True)
    return paths[: max(days, 1)]


def iter_uploads(log_paths):
    """Yield (timestamp_or_None, absolute_path) for each logged upload."""
    for log_path in log_paths:
        with open(log_path, "r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                index = line.find(" - /")
                if index < 0:
                    continue
                match = LINE_TIME.match(line)
                yield (match.group(1) if match else None), line[index + 3 :].rstrip("\n")


def dir_key(path):
    """Parent directory segments, truncated after the first volatile segment."""
    segments = [s for s in os.path.dirname(path).split("/") if s]
    key = []
    for segment in segments:
        if is_volatile(segment):
            key.append("*")
            break
        key.append(segment)
    return tuple(key)


class Node(object):
    __slots__ = ("count", "children")

    def __init__(self):
        self.count = 0
        self.children = {}


def build_tree(log_paths):
    root = Node()
    total = 0
    first = last = None
    for stamp, path in iter_uploads(log_paths):
        total += 1
        if stamp:
            first = stamp if first is None or stamp < first else first
            last = stamp if last is None or stamp > last else last
        node = root
        node.count += 1
        for segment in dir_key(path):
            node = node.children.setdefault(segment, Node())
            node.count += 1
    return root, total, first, last


def hot_paths(node, segments, min_files, rows):
    heavy = [(name, child) for name, child in node.children.items() if child.count >= min_files]
    if (segments and segments[-1] == "*") or not heavy:
        rows.append(("/" + "/".join(segments), node.count, False))
        return
    for name, child in heavy:
        hot_paths(child, segments + [name], min_files, rows)
    remainder = node.count - sum(child.count for _, child in heavy)
    if segments and remainder >= min_files:
        rows.append(("/" + "/".join(segments), remainder, True))


def bz_filters(bzinfo):
    try:
        with open(bzinfo, "r", encoding="utf-8", errors="replace") as handle:
            text = handle.read()
    except OSError:
        return None
    pattern = r'<bzdirfilter\s+dir="([^"]*)"\s+whichfiles="([^"]*)"'
    return [(m.group(1).lower(), m.group(2).lower()) for m in re.finditer(pattern, text)]


def bz_status(filters, path):
    if filters is None:
        return "unknown"
    key = path.lower().rstrip("/") + "/"
    best = None
    for directory, which in filters:
        if key.startswith(directory) and (best is None or len(directory) > len(best[0])):
            best = (directory, which)
    return "excluded" if best is not None and best[1] == "none" else "included"


def tm_status(path):
    if sys.platform != "darwin" or not os.path.exists(path):
        return "unknown"
    try:
        output = subprocess.run(
            ["tmutil", "isexcluded", path], capture_output=True, text=True, timeout=20, check=False
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return "unknown"
    if "[Excluded]" in output:
        return "excluded"
    if "[Included]" in output:
        return "included"
    return "unknown"


def advice(bz, tm, remainder):
    if remainder:
        return ""
    if bz == "excluded":
        return "uploads despite a Backblaze rule; check the rule path"
    if tm == "excluded":
        return "Time Machine excludes it but Backblaze still uploads; add a Backblaze folder exclusion"
    return ""


def count_paths(log_paths, prefixes):
    keys = [p.rstrip("/") + "/" for p in prefixes]
    counts = [0] * len(keys)
    for _, path in iter_uploads(log_paths):
        for index, key in enumerate(keys):
            if path.startswith(key):
                counts[index] += 1
    for value in counts:
        print(value)
    return 0


def report(args, log_paths):
    root, total, first, last = build_tree(log_paths)
    rows = []
    if total:
        hot_paths(root, [], args.min_files, rows)
    rows.sort(key=lambda row: row[1], reverse=True)
    rows = rows[: args.top]
    filters = bz_filters(args.bzinfo)
    results = []
    for path, count, remainder in rows:
        concrete = path[:-2] if path.endswith("/*") else path
        bz = bz_status(filters, concrete)
        tm = tm_status(concrete)
        results.append(
            {
                "path": path,
                "uploads": count,
                "remainder": remainder,
                "share": round(100.0 * count / total, 1) if total else 0.0,
                "backblaze": bz,
                "time_machine": tm,
                "advice": advice(bz, tm, remainder),
            }
        )
    if args.json:
        payload = {
            "logs": [os.path.basename(p) for p in log_paths],
            "total_uploads": total,
            "first": first,
            "last": last,
            "min_files": args.min_files,
            "hot_paths": results,
        }
        print(json.dumps(payload, indent=2))
        return 0
    print("Backup churn from Backblaze upload logs (read-only)")
    print("Logs: %s" % (", ".join(os.path.basename(p) for p in log_paths) or "none"))
    print("Uploads: %d between %s and %s" % (total, first or "?", last or "?"))
    print("Rows: directories with >= %d uploads; '*' collapses rotating names\n" % args.min_files)
    if not results:
        print("No directory reached the threshold.")
        return 0
    for row in results:
        suffix = " (other files)" if row["remainder"] else ""
        print("%8d %5.1f%%  bz=%-8s tm=%-8s %s%s" % (
            row["uploads"], row["share"], row["backblaze"], row["time_machine"], row["path"], suffix))
        if row["advice"]:
            print("%25s-> %s" % ("", row["advice"]))
    print("\nReview included rows: exclude generated, cache or rotating state from both")
    print("Backblaze (Settings > Exclusions) and Time Machine; keep source files and .git objects.")
    return 0


def main(argv):
    parser = argparse.ArgumentParser(description="Rank backup churn from Backblaze upload logs")
    parser.add_argument("--logs-dir", required=True)
    parser.add_argument("--bzinfo", default="")
    parser.add_argument("--days", type=int, default=2, help="newest N daily logs (default 2)")
    parser.add_argument("--min-files", type=int, default=1000)
    parser.add_argument("--top", type=int, default=25)
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--count-paths", nargs="+", default=None)
    args = parser.parse_args(argv)
    if args.min_files < 1 or args.top < 1 or args.days < 1:
        parser.error("--days, --min-files and --top must be positive")
    log_paths = recent_logs(args.logs_dir, args.days)
    if args.count_paths is not None:
        return count_paths(log_paths, args.count_paths)
    return report(args, log_paths)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
