# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Part of the read-only `aidevops cleanup diagnose` probe (GH#43103); see storage-diagnose.py."""

import os
import re
import stat
import time
from storage_diagnose_core import UNKNOWN, run_probe


def swap_probe(family, clock):
    if family == "macos":
        return macos_swap(clock)
    if family in ("linux", "wsl"):
        return linux_swap()
    note = "Windows/WSL: check the host pagefile (System Properties) from Windows" if family == "windows" \
        else "no supported read-only swap probe on this platform"
    return {"state": UNKNOWN, "reason": "unsupported-platform", "manual": note}


def macos_swap(clock):
    result = {"state": UNKNOWN, "kind": "dynamic-swapfiles"}
    out, reason = run_probe(["sysctl", "-n", "vm.swapusage"], clock.probe_budget(5))
    match = re.search(r"total = ([0-9.]+)M\s+used = ([0-9.]+)M", out or "")
    if match:
        result.update(state="measured", total_bytes=int(float(match.group(1)) * 1024 ** 2),
                      used_bytes=int(float(match.group(2)) * 1024 ** 2))
    else:
        result["reason"] = reason if reason != "ok" else "unparseable"
    count, allocated = 0, 0
    try:
        with os.scandir("/private/var/vm") as iterator:
            for entry in iterator:
                if entry.name.startswith("swapfile"):
                    count += 1
                    allocated += getattr(entry.stat(follow_symlinks=False), "st_blocks", 0) * 512
        result.update(swapfiles=count, swapfile_allocated_bytes=allocated)
    except OSError:
        result["swapfiles"] = UNKNOWN
    return result


def linux_swap():
    rows = []
    try:
        with open("/proc/swaps", encoding="utf-8") as handle:
            for line in handle.readlines()[1:]:
                parts = line.split()
                if len(parts) >= 4 and parts[2].isdigit() and parts[3].isdigit():
                    rows.append((parts[1], int(parts[2]) * 1024, int(parts[3]) * 1024))
    except OSError:
        return {"state": UNKNOWN, "reason": "proc-swaps-unreadable"}
    return {
        "state": "measured",
        "kind": "fixed" if rows else "none",
        "devices": len(rows),
        "swap_files": sum(1 for r in rows if r[0] == "file"),
        "total_bytes": sum(r[1] for r in rows),
        "used_bytes": sum(r[2] for r in rows),
        "note": "Linux swap files and partitions are preallocated; they do not grow on demand",
    }


def deleted_open_probe(family, target_dev, clock, max_entries):
    """Own-user processes only: count bytes held by deleted-but-open files."""
    if family not in ("linux", "wsl"):
        return {"state": UNKNOWN, "reason": "unsupported-platform",
                "manual": "lsof +L1 (own processes) lists deleted-open files"}
    deadline = time.monotonic() + clock.probe_budget()
    seen, scanned, partial, allocated = set(), 0, set(), 0
    try:
        pids = [p for p in os.listdir("/proc") if p.isdigit()]
    except OSError:
        return {"state": UNKNOWN, "reason": "proc-unreadable"}
    for pid in pids:
        if time.monotonic() >= deadline or scanned >= max_entries:
            partial.add("timeout" if scanned < max_entries else "entry-limit")
            break
        for path in own_fd_paths(pid):
            scanned += 1
            allocated += deleted_file_bytes(path, target_dev, seen)
    return {"state": "partial" if partial else "measured", "files": len(seen), "allocated_bytes": allocated,
            "scope": "own-user processes only; other users unknown without privilege",
            "partial_reasons": sorted(partial)}


def own_fd_paths(pid):
    """/proc fd paths of one own-user process; empty when unreadable."""
    fd_dir = "/proc/%s/fd" % pid
    try:
        if os.stat("/proc/" + pid).st_uid != os.getuid():
            return []
        return [os.path.join(fd_dir, fd) for fd in os.listdir(fd_dir)]
    except OSError:
        return []


def deleted_file_bytes(path, target_dev, seen):
    """Allocated bytes of a new deleted-open regular file on the target device, else 0."""
    try:
        if not os.readlink(path).endswith(" (deleted)"):
            return 0
        st = os.stat(path)
    except OSError:
        return 0
    key = (st.st_dev, st.st_ino)
    if st.st_dev != target_dev or not stat.S_ISREG(st.st_mode) or key in seen:
        return 0
    seen.add(key)
    return st.st_blocks * 512
