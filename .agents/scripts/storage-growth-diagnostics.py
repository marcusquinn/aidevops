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
import platform
import re
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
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
LOG_TAIL = 262144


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














def read_tail(log):
    try:
        with open(log, "rb") as fh:
            fh.seek(0, os.SEEK_END)
            fh.seek(max(0, fh.tell() - LOG_TAIL))
            return fh.read().decode("utf-8", "replace").splitlines()
    except OSError:
        return None


def is_ok_outcome(line):
    if "outcome=" not in line:
        return False
    return not re.search(r"outcome=(skipped|failed)", line)


def is_busy(line):
    if re.search(r"outcome=(skipped|failed)", line):
        return True
    return bool(re.search(r"lock.*held", line, re.I))


def log_outcomes(log):
    lines = read_tail(log)
    if lines is None:
        return None
    last_ok, busy, grace = None, 0, None
    for line in lines:
        if is_ok_outcome(line):
            last_ok, busy = line.strip()[-160:], 0
        elif is_busy(line):
            busy += 1
        m = re.search(r"grace_seconds=(\d+)", line)
        grace = m.group(1) if m else grace
    return last_ok, busy, grace


OS_NOTES = {
    "macos": "macOS: raw free excludes purgeable space; local APFS snapshots may hold deleted blocks "
             "(unknown unless the snapshots row lists them). Check: tmutil listlocalsnapshots /",
    "wsl": "WSL: guest free space is separate from the host virtual disk allocation, which does not "
           "shrink automatically (host check, PowerShell: Get-VHD). Host state: unknown from the guest.",
    "linux": "Linux: quotas, Btrfs/ZFS snapshots, shared extents and deleted-but-open files can delay "
             "reclamation (unknown without privileged probes). Check: lsof +L1; btrfs subvolume list / ; zfs list -t snapshot",
    "windows": "Windows: NTFS hardlinks, possible ReFS block sharing and VSS shadow copies can retain space "
               "(unknown here). Check (elevated PowerShell): vssadmin list shadowstorage",
    "other": "unsupported platform: snapshot and sharing state unknown",
}


def os_key():
    sysname = platform.system()
    if sysname == "Linux" and "microsoft" in platform.release().lower():
        return "wsl"
    return {"Darwin": "macos", "Linux": "linux", "Windows": "windows"}.get(sysname, "other")


def free_lines(args, now):
    try:
        ident, free, total = volume(args.path)
    except OSError as err:
        return None, ["    - free space: unknown (%s)" % err.__class__.__name__]
    data, problem = load(os.path.join(args.history_dir, HISTORY_NAME))
    entry = data["volumes"].get(ident)
    rows = clean(entry.get("obs", []), now) if isinstance(entry, dict) else []
    lines = ["    - volume %s usable free: %s of %s" % (ident, fmt(free), fmt(total))]
    if not rows:
        lines.append("    - trend: unknown (%s; history is written only by the scheduled worktree cleanup)"
                     % (problem or "no samples for this volume"))
        return ident, lines
    state, detail = analyse(rows, now)
    span = (rows[-1][0] - rows[0][0]) / 3600.0
    lines.append("    - trend: %s; %d samples over %.1fh, %s" % (state, len(rows), span, detail))
    return ident, lines




def reaper_lines(log):
    res = log_outcomes(log) if log else None
    if res is None:
        return ["    - reaper outcomes: unknown (cleanup log unreadable)"]
    last_ok, busy, grace = res
    note = "; observed grace_seconds=" + grace if grace else "; grace not observed in log"
    return ["    - last completed pass: %s" % (last_ok or "none in log tail"),
            "    - skipped/failed/busy lines since: %d (a busy lock is not an empty backlog)%s" % (busy, note)]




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
