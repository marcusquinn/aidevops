# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Part of the read-only `aidevops cleanup diagnose` probe (GH#43103); see storage-diagnose.py."""

import json
import os
import re
from storage_diagnose_core import UNKNOWN, env_int, redact, run_probe


def classify_snapshot_names(lines):
    counts = {"time_machine": 0, "os_update": 0, "other": 0}
    for name in lines:
        if name.startswith("com.apple.TimeMachine."):
            counts["time_machine"] += 1
        elif name.startswith("com.apple.os.update-"):
            counts["os_update"] += 1
        else:
            counts["other"] += 1
    return counts


def macos_snapshots(mount, clock):
    out, reason = run_probe(["diskutil", "apfs", "listSnapshots", mount], clock.probe_budget(10))
    if out is None:
        tm_out, reason = run_probe(["tmutil", "listlocalsnapshots", mount], clock.probe_budget(10))
        if tm_out is None:
            return {"state": UNKNOWN, "reason": reason}
        names = [line.strip() for line in tm_out.splitlines() if line.startswith("com.apple.")]
        return {"state": "measured", "source": "tmutil", "counts": classify_snapshot_names(names)}
    names = [m.group(1).strip() for m in re.finditer(r"Name:\s+(\S+)", out)]
    result = {"state": "measured", "source": "diskutil", "counts": classify_snapshot_names(names)}
    purgeable = env_int("AIDEVOPS_DIAG_IMPORTANT_AVAILABLE_KB")
    result["important_available_bytes"] = purgeable * 1024 if purgeable is not None else UNKNOWN
    return result


def zfs_snapshots(source, clock):
    out, reason = run_probe(["zfs", "get", "-Hp", "-o", "value", "usedbysnapshots", source],
                            clock.probe_budget(10))
    value = (out or "").strip()
    if not value.isdigit():
        return {"state": UNKNOWN, "reason": reason if reason != "ok" else "unparseable", "fs": "zfs"}
    return {"state": "measured", "fs": "zfs", "used_by_snapshots_bytes": int(value),
            "note": "bytes unique to snapshots of this dataset (zfs usedbysnapshots)"}


SNAPSHOT_MANUAL = {
    "btrfs": "sudo btrfs subvolume list -s <mount> (root required; not run)",
    "lvm": "sudo lvs (root required; not run)",
    "wsl": "host: wsl --system df / Optimize-VHD guidance; guest df excludes VHDX growth on the host",
    "windows": "vssadmin list shadowstorage (admin required; not run)",
}


def snapshot_probe(family, mount, source, fstype, clock):
    if family == "macos":
        return macos_snapshots(mount, clock)
    if fstype == "zfs" and source:
        return zfs_snapshots(source, clock)
    result = {"state": UNKNOWN, "reason": "filesystem-type-unknown"}
    if fstype == "btrfs":
        result = {"state": UNKNOWN, "reason": "requires-privilege", "fs": "btrfs",
                  "manual": SNAPSHOT_MANUAL["btrfs"]}
    elif source and source.startswith("/dev/mapper/"):
        result = {"state": UNKNOWN, "reason": "requires-privilege", "fs": fstype,
                  "manual": SNAPSHOT_MANUAL["lvm"]}
    elif family in ("wsl", "windows"):
        result = {"state": UNKNOWN, "reason": "host-side", "manual": SNAPSHOT_MANUAL[family]}
    elif fstype:
        result = {"state": "not-applicable", "fs": fstype}
    return result


def docker_probe(clock):
    out, reason = run_probe(["docker", "system", "df", "--format", "{{json .}}"], clock.probe_budget(15))
    if out is None:
        return {"state": UNKNOWN, "reason": reason}
    rows = []
    for line in out.splitlines()[:8]:
        try:
            row = json.loads(line)
        except ValueError:
            continue
        rows.append({k: str(row.get(k, ""))[:40] for k in ("Type", "TotalCount", "Size", "Reclaimable")})
    return {"state": "measured", "rows": rows,
            "note": "docker-reported; overlaps the VM disk image allocation, never add to it"}


def indexing_health():
    raw = os.environ.get("AIDEVOPS_DIAG_INDEXING_HEALTH", "")
    try:
        data = json.loads(raw) if raw else None
    except ValueError:
        data = None
    if not isinstance(data, dict):
        return {"state": UNKNOWN, "reason": "not-sampled"}
    keep = {k: redact(data.get(k, UNKNOWN))[:120] for k in ("backblaze_health", "fseventsd_health", "backup_memory")}
    keep.update(state="measured", source="optimise-indexing-backups-helper.sh health")
    return keep
