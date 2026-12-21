#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Bounded, advisory disk-growth diagnostics (GH#43104).

Subcommands:
  sample  Record one aggregate free-space observation and print a warning line
          when free space on that volume is sustainedly falling. Scheduler only.
  report  Read-only: free space, trend, retired vs active trees, reaper
          outcomes, duplicate-install hints and per-OS reclamation caveats.

Standard library only. History holds timestamp and free bytes keyed by an
opaque volume id: no paths, names or credentials. Nothing is ever deleted.
"""

import argparse
import hashlib
import json
import os
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from storage_growth_env import OS_NOTES, os_key, reaper_lines  # noqa: E402
from storage_growth_scan import dependency_lines, tree_counts, tree_lines  # noqa: E402

VERSION = 1
MAX_OBS = 96
MAX_AGE = 48 * 3600
COALESCE = 300  # seconds: nearer samples replace rather than add
MIN_INTERVAL = 600  # each trend interval must span real time
STALE = 6 * 3600
REPEAT = 6 * 3600
GIB = 1024**3
MIN_DROP = int(os.environ.get("AIDEVOPS_GROWTH_MIN_DROP_BYTES", 2 * GIB))
MIN_RATE = int(os.environ.get("AIDEVOPS_GROWTH_MIN_RATE_BYTES_H", GIB // 2))
HISTORY_NAME = "storage-growth-history.json"
HIGH_USAGE_PERCENT = 90


def volume(path):
    """Return (opaque id, usable free bytes, total bytes) for the path's volume."""
    st = os.stat(path)
    vfs = os.statvfs(path)
    ident = hashlib.sha256(str(st.st_dev).encode()).hexdigest()[:12]
    return ident, vfs.f_bavail * vfs.f_frsize, vfs.f_blocks * vfs.f_frsize


def load(path):
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return {"version": VERSION, "volumes": {}}, "missing or unreadable"
    if not isinstance(data, dict) or data.get("version") != VERSION:
        return {"version": VERSION, "volumes": {}}, "incompatible version"
    if not isinstance(data.get("volumes"), dict):
        return {"version": VERSION, "volumes": {}}, "corrupt"
    return data, ""


def valid_row(row, now):
    if not isinstance(row, list) or len(row) != 2:
        return False
    if not all(isinstance(v, (int, float)) for v in row):
        return False
    return now - MAX_AGE <= row[0] <= now + 60 and row[1] >= 0


def clean(rows, now):
    out = []
    for row in rows if isinstance(rows, list) else []:
        if valid_row(row, now):
            out.append([int(row[0]), int(row[1])])
    out.sort()
    return out[-MAX_OBS:]


def analyse(rows, now):
    """Return (state, detail). state: warn | ok | unknown."""
    if not rows:
        return "unknown", "no history yet"
    if now - rows[-1][0] > STALE:
        return "unknown", "latest sample is stale"
    # Trailing run of samples separated by meaningful intervals, each declining.
    run = [rows[-1]]
    for row in reversed(rows[:-1]):
        gap = run[0][0] - row[0]
        if gap < MIN_INTERVAL:
            continue
        if row[1] <= run[0][1]:
            break  # a recovery ends the decline
        run.insert(0, row)
    if len(run) < 3:
        return "unknown", "need 3 samples with 2 declining intervals (have %d usable)" % len(run)
    drop = run[0][1] - run[-1][1]
    hours = (run[-1][0] - run[0][0]) / 3600.0
    rate = drop / hours if hours > 0 else 0
    if drop < MIN_DROP or rate < MIN_RATE:
        return "ok", "net %.2f GiB over %.1fh (%.2f GiB/h) below warning threshold" % (
            -drop / GIB, hours, rate / GIB)
    left = run[-1][1] / rate  # rate is bytes/hour, so this is hours
    return "warn", "lost %.2f GiB over %.1fh (%.2f GiB/h, %d samples); ~%.1fh of free space at this rate" % (
        drop / GIB, hours, rate / GIB, len(run), left)


def cmd_sample(args):
    now = int(time.time())
    try:
        ident, free, _total = volume(args.path)
    except OSError as err:
        print("growth: sample unavailable (%s)" % err.__class__.__name__)
        return 0
    hist_path = os.path.join(args.history_dir, HISTORY_NAME)
    data, problem = load(hist_path)
    if problem == "incompatible version":
        print("growth: history has a newer schema; left untouched")
        return 0
    entry = data["volumes"].get(ident)
    entry = entry if isinstance(entry, dict) else {}
    rows = add_sample(clean(entry.get("obs", []), now), now, free)
    state, detail = analyse(rows, now)
    last_warn = entry.get("warned", 0)
    last_warn = last_warn if isinstance(last_warn, (int, float)) else 0
    if state == "warn" and now - last_warn >= REPEAT:
        print("growth: WARNING sustained free-space loss on the worktree volume: %s. "
              "Next: aidevops cleanup report, then aidevops cleanup diagnose "
              "(new writes vs retained snapshot blocks)" % detail)
        last_warn = now
    # Keep only the current volume.
    save(args.history_dir, hist_path, {"version": VERSION, "volumes": {ident: {"obs": rows, "warned": int(last_warn)}}})
    return 0


def add_sample(rows, now, free):
    if rows and now < rows[-1][0]:
        rows = []  # invalid time order: reset baseline
    if rows and now - rows[-1][0] < COALESCE:
        rows[-1] = [now, free]
    else:
        rows.append([now, free])
    return rows[-MAX_OBS:]


def save(directory, hist_path, data):
    try:
        os.makedirs(directory, mode=0o700, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=directory, prefix=".growth-")
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(data, fh)
        os.replace(tmp, hist_path)
    except OSError:
        pass  # keep last good history; never fail the cleanup pass


def fmt(n):
    return "%.1f GiB" % (n / GIB)


def usage_warning(ident, free, total):
    """Return an advisory warning line when a volume exceeds HIGH_USAGE_PERCENT used."""
    if total <= 0:
        return None
    used_pct = (total - free) * 100.0 / total
    if used_pct <= HIGH_USAGE_PERCENT:
        return None
    return "    - WARNING: volume %s is %.0f%% full (>%d%% threshold; %s usable free of %s)" % (
        ident, used_pct, HIGH_USAGE_PERCENT, fmt(free), fmt(total))


def extra_volume_lines(bases_arg, seen):
    """Report usable free space and >90% warnings for distinct additional worktree volumes."""
    lines = []
    for base in (b for b in (bases_arg or "").split(os.pathsep) if b):
        try:
            ident, free, total = volume(base)
        except OSError:
            continue
        if ident in seen:
            continue
        seen.add(ident)
        lines.append("    - volume %s usable free: %s of %s" % (ident, fmt(free), fmt(total)))
        warn = usage_warning(ident, free, total)
        if warn:
            lines.append(warn)
    return lines


def free_lines(args, now):
    seen = set()
    try:
        ident, free, total = volume(args.path)
    except OSError as err:
        lines = ["    - free space: unknown (%s)" % err.__class__.__name__]
        lines += extra_volume_lines(getattr(args, "bases", ""), seen)
        return None, lines
    seen.add(ident)
    data, problem = load(os.path.join(args.history_dir, HISTORY_NAME))
    entry = data["volumes"].get(ident)
    rows = clean(entry.get("obs", []), now) if isinstance(entry, dict) else []
    lines = ["    - volume %s usable free: %s of %s" % (ident, fmt(free), fmt(total))]
    warn = usage_warning(ident, free, total)
    if warn:
        lines.append(warn)
    if not rows:
        lines.append("    - trend: unknown (%s; history is written only by the scheduled worktree cleanup)"
                     % (problem or "no samples for this volume"))
    else:
        state, detail = analyse(rows, now)
        span = (rows[-1][0] - rows[0][0]) / 3600.0
        lines.append("    - trend: %s; %d samples over %.1fh, %s" % (state, len(rows), span, detail))
    lines += extra_volume_lines(getattr(args, "bases", ""), seen)
    return ident, lines


def cmd_report(args):
    now = int(time.time())
    out = ["  Growth and duplication diagnostics (read-only; advisory; sizes are logical, not reclaimable bytes):"]
    out += free_lines(args, now)[1]
    res = tree_counts([b for b in args.bases.split(os.pathsep) if b], time.monotonic() + 5)
    out += tree_lines(res) + reaper_lines(args.log) + dependency_lines(res["trees"])
    out.append("    - snapshot-only entries: not measured here (unknown); never added to live or purgeable totals.")
    out.append("    - " + OS_NOTES[os_key()])
    print("\n".join(out))
    return 0


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name, fn in (("sample", cmd_sample), ("report", cmd_report)):
        p = sub.add_parser(name)
        p.add_argument("--path", required=True, help="a path on the worktree filesystem")
        p.add_argument("--history-dir", required=True)
        if name == "report":
            p.add_argument("--bases", default="", help="os.pathsep-separated worktree bases")
            p.add_argument("--log", default="")
        p.set_defaults(fn=fn)
    args = ap.parse_args(argv)
    try:
        return args.fn(args)
    except Exception as err:  # advisory tool: never break callers
        print("growth: diagnostics unavailable (%s)" % err.__class__.__name__)
        return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
