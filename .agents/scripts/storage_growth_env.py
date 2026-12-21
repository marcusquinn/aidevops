#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Reaper-log and per-OS notes for storage-growth-diagnostics.py (GH#43104)."""

import hashlib
import os
import platform
import re

LOG_TAIL = 262144
GIB = 1024**3
HIGH_USAGE_PERCENT = 90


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


def volume(path):
    """Return (opaque id, usable free bytes, total bytes) for the path's volume."""
    st = os.stat(path)
    vfs = os.statvfs(path)
    ident = hashlib.sha256(str(st.st_dev).encode()).hexdigest()[:12]
    return ident, vfs.f_bavail * vfs.f_frsize, vfs.f_blocks * vfs.f_frsize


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


def volume_status_lines(ident, free, total):
    lines = ["    - volume %s usable free: %s of %s" % (ident, fmt(free), fmt(total))]
    warn = usage_warning(ident, free, total)
    if warn:
        lines.append(warn)
    return lines


def extra_volume_lines(bases_arg, seen, volume_fn=volume):
    """Report usable free space and >90% warnings for distinct additional worktree volumes."""
    lines = []
    for base in (b for b in (bases_arg or "").split(os.pathsep) if b):
        try:
            ident, free, total = volume_fn(base)
        except OSError:
            continue
        if ident in seen:
            continue
        seen.add(ident)
        lines += volume_status_lines(ident, free, total)
    return lines
