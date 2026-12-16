# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Part of the read-only `aidevops cleanup diagnose` probe (GH#43103); see storage-diagnose.py."""

import os
import re
from storage_diagnose_core import UNKNOWN, env_int, run_probe


def mount_point(path):
    path = os.path.realpath(path)
    while not os.path.ismount(path):
        parent = os.path.dirname(path)
        if parent == path:
            break
        path = parent
    return path


def linux_mount_row(mount):
    """(source, fstype) for a mount from /proc/self/mounts; last match wins."""
    found = (None, None)
    try:
        with open("/proc/self/mounts", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                parts = line.split()
                if len(parts) >= 3 and parts[1].replace("\\040", " ") == mount:
                    found = (parts[0], parts[2])
    except OSError:
        pass
    return found


def mount_row(mount, family, clock):
    if family in ("linux", "wsl"):
        return linux_mount_row(mount)
    argv = ["mount", "-p"] if family == "bsd" else ["mount"]
    out, _reason = run_probe(argv, clock.probe_budget(5))
    for line in (out or "").splitlines():
        if family == "bsd":
            parts = line.split()
            if len(parts) >= 3 and parts[1] == mount:
                return parts[0], parts[2]
        match = re.match(r"^(\S+) on (.+) \(([^,)]+)", line)
        if match and match.group(2) == mount:
            return match.group(1), match.group(3)
    return None, None


def fs_sample(target):
    try:
        st = os.statvfs(target)
    except (OSError, AttributeError) as exc:
        return {"state": UNKNOWN, "reason": type(exc).__name__}
    return {
        "state": "measured",
        "total_bytes": st.f_blocks * st.f_frsize,
        "free_bytes": st.f_bfree * st.f_frsize,
        "available_bytes": st.f_bavail * st.f_frsize,
        "inodes_total": st.f_files or None,
        "inodes_free": st.f_ffree if st.f_files else None,
    }

def quota_evidence():
    """Quota state measured once by disk-capacity-lib.sh in the shell wrapper."""
    state = os.environ.get("AIDEVOPS_DIAG_QUOTA_STATE") or UNKNOWN
    result = {"state": state, "source": "disk-capacity-lib.sh", "sampled": "once"}
    if state in ("limited", "exhausted"):
        for key in ("HEADROOM_KB", "LIMIT_KB", "SOFT_EXCEEDED"):
            value = env_int("AIDEVOPS_DIAG_QUOTA_" + key)
            if value is not None:
                name = key.lower().replace("_kb", "_bytes")
                result[name] = value * 1024 if key.endswith("_KB") else value
    return result
