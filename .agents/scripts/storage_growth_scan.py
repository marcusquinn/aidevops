#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Bounded tree and dependency-store scanning for storage-growth-diagnostics.py (GH#43104)."""

import os
import platform
import re
import time

SCAN_CAP = 5000
LOG_TAIL = 262144
GIB = 1024**3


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


def handle_entry(ent, res, seen):
    """Account one base entry; return how many extra entries were scanned."""
    is_dir = ent.is_dir(follow_symlinks=False)
    if not is_dir:
        return 0
    if ent.name == ".reclaim-trash":
        n, b, capped = scan_trash(ent.path, SCAN_CAP - seen)
        res["retired"] += n
        res["capped"] = res["capped"] or capped
        for k in b:
            res["buckets"][k] += b[k]
        return n
    if not ent.name.startswith("."):
        res["active"] += 1
        res["trees"].append(ent.path)
    return 0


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
            seen += handle_entry(ent, res, seen)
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


def tree_lines(res):
    b = res["buckets"]
    return ["    - trees: %d active, %d retired in .reclaim-trash (age <1d %d, 1-2d %d, >2d %d)%s" % (
        res["active"], res["retired"], b["<1d"], b["1-2d"], b[">2d"],
        "; scan capped, counts are lower bounds" if res["capped"] else "")]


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


def os_key():
    sysname = platform.system()
    if sysname == "Linux" and "microsoft" in platform.release().lower():
        return "wsl"
    return {"Darwin": "macos", "Linux": "linux", "Windows": "windows"}.get(sysname, "other")


def reaper_lines(log):
    res = log_outcomes(log) if log else None
    if res is None:
        return ["    - reaper outcomes: unknown (cleanup log unreadable)"]
    last_ok, busy, grace = res
    note = "; observed grace_seconds=" + grace if grace else "; grace not observed in log"
    return ["    - last completed pass: %s" % (last_ok or "none in log tail"),
            "    - skipped/failed/busy lines since: %d (a busy lock is not an empty backlog)%s" % (busy, note)]
