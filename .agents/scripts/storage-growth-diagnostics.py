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
    vols = data["volumes"]
    entry = vols.get(ident) if isinstance(vols.get(ident), dict) else {}
    rows = clean(entry.get("obs", []), now)
    if rows and now - rows[-1][0] < COALESCE:
        rows[-1] = [now, free]
    elif rows and now < rows[-1][0]:
        rows = []  # invalid time order: reset baseline
    if not rows or rows[-1][0] != now:
        rows.append([now, free])
    rows = rows[-MAX_OBS:]
    state, detail = analyse(rows, now)
    last_warn = entry.get("warned", 0) if isinstance(entry.get("warned"), (int, float)) else 0
    if state == "warn" and now - last_warn >= REPEAT:
        print("growth: WARNING sustained free-space loss on the worktree volume: %s. "
              "Next: aidevops cleanup report, then aidevops cleanup diagnose "
              "(new writes vs retained snapshot blocks)" % detail)
        last_warn = now
    vols = {ident: {"obs": rows, "warned": int(last_warn)}}  # keep only the current volume
    data = {"version": VERSION, "volumes": vols}
    try:
        os.makedirs(args.history_dir, mode=0o700, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=args.history_dir, prefix=".growth-")
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(data, fh)
        os.replace(tmp, hist_path)
    except OSError:
        pass  # keep last good history; never fail the cleanup pass
    return 0


def fmt(n):
    return "%.1f GiB" % (n / GIB)


def tree_counts(bases, deadline):
    active, retired, buckets, seen = 0, 0, {"<1d": 0, "1-2d": 0, ">2d": 0}, 0
    trees = []
    now = time.time()
    for base in bases:
        try:
            with os.scandir(base) as it:
                for ent in it:
                    if time.monotonic() > deadline or seen >= SCAN_CAP:
                        return active, retired, buckets, trees, True
                    seen += 1
                    if ent.name == ".reclaim-trash" and ent.is_dir(follow_symlinks=False):
                        try:
                            with os.scandir(ent.path) as tr:
                                for t in tr:
                                    if seen >= SCAN_CAP:
                                        return active, retired, buckets, trees, True
                                    seen += 1
                                    retired += 1
                                    age = now - t.stat(follow_symlinks=False).st_mtime
                                    buckets["<1d" if age < 86400 else "1-2d" if age < 172800 else ">2d"] += 1
                        except OSError:
                            pass
                    elif not ent.name.startswith(".") and ent.is_dir(follow_symlinks=False):
                        active += 1
                        trees.append(ent.path)
        except OSError:
            continue
    return active, retired, buckets, trees, False


def store_dir(tree):
    mod = os.path.join(tree, "node_modules", ".modules.yaml")
    try:
        with open(mod, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh.read(65536).splitlines():
                m = re.match(r"\s*storeDir:\s*['\"]?(.+?)['\"]?\s*$", line)
                if m:
                    return m.group(1)
    except OSError:
        pass
    return None


def share_evidence(tree):
    pnpm = os.path.join(tree, "node_modules", ".pnpm")
    try:
        with os.scandir(pnpm) as it:
            for i, ent in enumerate(it):
                if i >= 20:
                    break
                pj = os.path.join(ent.path, "node_modules")
                try:
                    for pkg in os.scandir(pj):
                        pf = os.path.join(pkg.path, "package.json")
                        st = os.stat(pf, follow_symlinks=False)
                        return "hardlinked" if st.st_nlink > 1 else "single-reference"
                except OSError:
                    continue
    except OSError:
        pass
    return "unknown"


def log_outcomes(log):
    try:
        with open(log, "rb") as fh:
            fh.seek(0, os.SEEK_END)
            fh.seek(max(0, fh.tell() - LOG_TAIL))
            lines = fh.read().decode("utf-8", "replace").splitlines()
    except OSError:
        return None
    last_ok, later_busy, grace = None, 0, None
    for line in lines:
        if "outcome=" in line and "outcome=skipped" not in line and "outcome=failed" not in line:
            last_ok, later_busy = line.strip()[-160:], 0
        elif "outcome=failed" in line or "outcome=skipped" in line or "lock" in line.lower() and "held" in line.lower():
            later_busy += 1
        m = re.search(r"grace_seconds=(\d+)", line)
        if m:
            grace = m.group(1)
    return last_ok, later_busy, grace


def os_notes():
    sysname = platform.system()
    rel = platform.release().lower()
    if sysname == "Darwin":
        return ["macOS: raw free excludes purgeable space; local APFS snapshots may hold deleted blocks "
                "(unknown unless the snapshots row lists them). Check: tmutil listlocalsnapshots /"]
    if sysname == "Linux" and "microsoft" in rel:
        return ["WSL: guest free space is separate from the host virtual disk allocation, which does not "
                "shrink automatically (host check, PowerShell: Get-VHD). Host state: unknown from the guest."]
    if sysname == "Linux":
        return ["Linux: quotas, Btrfs/ZFS snapshots, shared extents and deleted-but-open files can delay "
                "reclamation (unknown without privileged probes). Check: lsof +L1; btrfs subvolume list / ; zfs list -t snapshot"]
    if sysname == "Windows":
        return ["Windows: NTFS hardlinks, possible ReFS block sharing and VSS shadow copies can retain space "
                "(unknown here). Check (elevated PowerShell): vssadmin list shadowstorage"]
    return ["unsupported platform: snapshot and sharing state unknown"]


def cmd_report(args):
    now = int(time.time())
    out = ["  Growth and duplication diagnostics (read-only; advisory; sizes are logical, not reclaimable bytes):"]
    try:
        ident, free, total = volume(args.path)
        out.append("    - volume %s usable free: %s of %s" % (ident, fmt(free), fmt(total)))
    except OSError as err:
        ident = None
        out.append("    - free space: unknown (%s)" % err.__class__.__name__)
    data, problem = load(os.path.join(args.history_dir, HISTORY_NAME))
    rows = clean((data["volumes"].get(ident) or {}).get("obs", []), now) if ident and isinstance(data["volumes"].get(ident), dict) else []
    if rows:
        state, detail = analyse(rows, now)
        span = (rows[-1][0] - rows[0][0]) / 3600.0
        out.append("    - trend: %s; %d samples over %.1fh, %s" % (state, len(rows), span, detail))
    else:
        out.append("    - trend: unknown (%s; history is written only by the scheduled worktree cleanup)" % (problem or "no samples for this volume"))
    bases = [b for b in args.bases.split(os.pathsep) if b]
    active, retired, buckets, trees, capped = tree_counts(bases, time.monotonic() + 5)
    out.append("    - trees: %d active, %d retired in .reclaim-trash (age <1d %d, 1-2d %d, >2d %d)%s" % (
        active, retired, buckets["<1d"], buckets["1-2d"], buckets[">2d"], "; scan capped, counts are lower bounds" if capped else ""))
    res = log_outcomes(args.log) if args.log else None
    if res is None:
        out.append("    - reaper outcomes: unknown (cleanup log unreadable)")
    else:
        last_ok, busy, grace = res
        out.append("    - last completed pass: %s" % (last_ok or "none in log tail"))
        out.append("    - skipped/failed/busy lines since: %d (a busy lock is not an empty backlog)%s" % (
            busy, "; observed grace_seconds=" + grace if grace else "; grace not observed in log"))
    stores, evid = {}, {"hardlinked": 0, "single-reference": 0, "unknown": 0}
    for tree in trees[:40]:
        sd = store_dir(tree)
        if sd:
            stores[sd] = stores.get(sd, 0) + 1
        evid[share_evidence(tree)] += 1
    temp = sum(1 for s in stores if re.search(r"(tmp|temp|worker)", s, re.I))
    out.append("    - dependency stores (sampled %d trees): %d distinct pnpm stores, %d look worker/temp-specific; "
               "link evidence: %d hardlinked, %d single-reference, %d unknown" % (
                   min(len(trees), 40), len(stores), temp, evid["hardlinked"], evid["single-reference"], evid["unknown"]))
    if len(stores) > 1 or evid["single-reference"] > 0:
        out.append("      Likely duplicate installs (risk signal only; distinct inodes do not prove distinct blocks).")
    out.append("    - snapshot-only entries: not measured here (unknown); never added to live or purgeable totals.")
    for note in os_notes():
        out.append("    - " + note)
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
