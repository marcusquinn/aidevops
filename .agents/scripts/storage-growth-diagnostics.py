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
SCAN_CAP = 5000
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


def clean(rows, now):
    out = []
    for row in rows if isinstance(rows, list) else []:
        if (isinstance(row, list) and len(row) == 2 and all(isinstance(v, (int, float)) for v in row)
                and now - MAX_AGE <= row[0] <= now + 60 and row[1] >= 0):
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


def bucket(age):
    return "<1d" if age < 86400 else "1-2d" if age < 172800 else ">2d"


def scan_trash(path, budget):
    """Count retired entries (bounded by budget) and age buckets."""
    buckets, count = {"<1d": 0, "1-2d": 0, ">2d": 0}, 0
    now = time.time()
    try:
        with os.scandir(path) as it:
            for ent in it:
                if count >= budget:
                    return count, buckets, True
                count += 1
                buckets[bucket(now - ent.stat(follow_symlinks=False).st_mtime)] += 1
    except OSError:
        pass
    return count, buckets, False


def tree_counts(bases, deadline):
    res = {"active": 0, "retired": 0, "buckets": {"<1d": 0, "1-2d": 0, ">2d": 0}, "trees": [], "capped": False}
    seen = 0
    for base in bases:
        try:
            entries = list(os.scandir(base))
        except OSError:
            continue
        for ent in entries:
            seen += 1
            if time.monotonic() > deadline or seen >= SCAN_CAP:
                res["capped"] = True
                return res
            is_dir = ent.is_dir(follow_symlinks=False)
            if ent.name == ".reclaim-trash" and is_dir:
                n, b, capped = scan_trash(ent.path, SCAN_CAP - seen)
                res["retired"] += n
                res["capped"] = res["capped"] or capped
                for k in b:
                    res["buckets"][k] += b[k]
                seen += n
            elif is_dir and not ent.name.startswith("."):
                res["active"] += 1
                res["trees"].append(ent.path)
    return res


def store_dir(tree):
    mod = os.path.join(tree, "node_modules", ".modules.yaml")
    try:
        with open(mod, "r", encoding="utf-8", errors="replace") as fh:
            text = fh.read(65536)
    except OSError:
        return None
    m = re.search(r"^\s*storeDir:\s*['\"]?(.+?)['\"]?\s*$", text, re.M)
    return m.group(1) if m else None


def first_package_json(pnpm):
    """Return the first package.json under node_modules/.pnpm/*/node_modules/*, or None."""
    try:
        entries = list(os.scandir(pnpm))[:20]
    except OSError:
        return None
    for ent in entries:
        try:
            for pkg in os.scandir(os.path.join(ent.path, "node_modules")):
                return os.path.join(pkg.path, "package.json")
        except OSError:
            continue
    return None


def share_evidence(tree):
    pf = first_package_json(os.path.join(tree, "node_modules", ".pnpm"))
    if pf is None:
        return "unknown"
    try:
        return "hardlinked" if os.stat(pf, follow_symlinks=False).st_nlink > 1 else "single-reference"
    except OSError:
        return "unknown"


def read_tail(log):
    try:
        with open(log, "rb") as fh:
            fh.seek(0, os.SEEK_END)
            fh.seek(max(0, fh.tell() - LOG_TAIL))
            return fh.read().decode("utf-8", "replace").splitlines()
    except OSError:
        return None


def is_ok_outcome(line):
    return "outcome=" in line and "outcome=skipped" not in line and "outcome=failed" not in line


def is_busy(line):
    low = line.lower()
    return "outcome=failed" in line or "outcome=skipped" in line or ("lock" in low and "held" in low)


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


def tree_lines(res):
    b = res["buckets"]
    return ["    - trees: %d active, %d retired in .reclaim-trash (age <1d %d, 1-2d %d, >2d %d)%s" % (
        res["active"], res["retired"], b["<1d"], b["1-2d"], b[">2d"],
        "; scan capped, counts are lower bounds" if res["capped"] else "")]


def reaper_lines(log):
    res = log_outcomes(log) if log else None
    if res is None:
        return ["    - reaper outcomes: unknown (cleanup log unreadable)"]
    last_ok, busy, grace = res
    note = "; observed grace_seconds=" + grace if grace else "; grace not observed in log"
    return ["    - last completed pass: %s" % (last_ok or "none in log tail"),
            "    - skipped/failed/busy lines since: %d (a busy lock is not an empty backlog)%s" % (busy, note)]


def dependency_lines(trees):
    stores, evid = {}, {"hardlinked": 0, "single-reference": 0, "unknown": 0}
    for tree in trees[:40]:
        sd = store_dir(tree)
        if sd:
            stores[sd] = stores.get(sd, 0) + 1
        evid[share_evidence(tree)] += 1
    temp = sum(1 for s in stores if re.search(r"(tmp|temp|worker)", s, re.I))
    lines = ["    - dependency stores (sampled %d trees): %d distinct pnpm stores, %d look worker/temp-specific; "
             "link evidence: %d hardlinked, %d single-reference, %d unknown" % (
                 min(len(trees), 40), len(stores), temp, evid["hardlinked"], evid["single-reference"], evid["unknown"])]
    if len(stores) > 1 or evid["single-reference"] > 0:
        lines.append("      Likely duplicate installs (risk signal only; distinct inodes do not prove distinct blocks).")
    return lines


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
