# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Part of the read-only `aidevops cleanup diagnose` probe (GH#43103); see storage-diagnose.py."""

import time
from storage_diagnose_core import GIB, SCHEMA, UNKNOWN
from storage_diagnose_fs import quota_evidence
from storage_diagnose_sample import fs_summary, residual, store_rows
from storage_diagnose_snap import indexing_health


def capability_matrix(report):
    probes = [("filesystem", report["filesystem"]), ("quota", report["quota"]), ("swap", report["swap"]),
              ("deleted_open_files", report["deleted_open_files"]), ("snapshots", report["snapshots"]),
              ("containers", report["containers"]), ("indexing_health", report["indexing_health"])]
    matrix = []
    for name, data in probes:
        entry = {"probe": name, "state": data.get("state", UNKNOWN)}
        for key in ("reason", "manual"):
            if key in data:
                entry[key] = data[key]
        matrix.append(entry)
    return matrix


def human_bytes(value, signed=False):
    if value is None:
        return UNKNOWN
    sign = ("+" if value >= 0 else "-") if signed else ("-" if value < 0 else "")
    size = float(abs(value))
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if size < 1024 or unit == "TiB":
            return "%s%.1f %s" % (sign, size, unit)
        size /= 1024
    return UNKNOWN


def next_steps(report):
    steps = []
    if report["coverage"]["samples"] < 2:
        steps.append("Rates are unknown from one sample: rerun with --interval 30 to measure growth.")
    for row in report["growth"][:3]:
        rate = row["growth"]["rate_bytes_per_second"]
        if rate > 0:
            guard = " Protected (%s): preview only, never delete by hand." % row["protected"] if row["protected"] else ""
            steps.append("%s grows %s/s; next: %s.%s" % (row["label"], human_bytes(rate, True), row["next"], guard))
    for row in report["stores"]:
        if row.get("allocation_below_apparent"):
            steps.append("%s: allocated %s vs apparent %s; judge pressure by allocated bytes, not file size."
                         % (row["label"], human_bytes(row.get("allocated_bytes")), human_bytes(row.get("apparent_bytes"))))
    steps.extend(platform_steps(report))
    held = report["deleted_open_files"].get("allocated_bytes") or 0
    if held >= GIB:
        steps.append("Deleted-but-open files hold %s; it is released when the owning process exits "
                     "(not done automatically)." % human_bytes(held))
    if (report["filesystem"].get("inodes_used_percent") or 0) >= 90:
        steps.append("Inode pressure: many small files can exhaust inodes while bytes remain free.")
    if report["quota"]["state"] in ("limited", "exhausted"):
        steps.append("An account quota applies: quota headroom, not df, bounds this account's writes.")
    if report["residual"].get("unexplained_bytes", 0) >= GIB:
        steps.append("Most loss is unexplained by scanned stores; check snapshots and system or other-user "
                     "stores before assuming a cause.")
    return steps[:12]


def platform_steps(report):
    family, steps = report["platform"]["family"], []
    snaps = report["snapshots"]
    if family == "macos":
        counts = snaps.get("counts") or {}
        if counts.get("time_machine"):
            steps.append("Time Machine local snapshots (%d) hold deleted blocks. Thinning is user-initiated "
                         "and can exceed 10 minutes; after a timeout, rerun diagnose to recheck free space "
                         "and snapshot counts before considering any retry." % counts["time_machine"])
        steps.append("Directory backup exclusions do not prevent APFS volume snapshots.")
    elif family == "wsl":
        steps.append("WSL: guest df excludes host VHDX growth; check host free space and ext4.vhdx "
                     "allocation from Windows (read-only).")
    elif family in ("windows", "other"):
        steps.append("Unsupported probes are unknown, not zero: check VSS shadow storage and pagefile "
                     "from the host with read-only tools.")
    if snaps.get("manual"):
        steps.append("Snapshots: %s." % snaps["manual"])
    return steps


def build_report(args, ctx, stores, samples, started):
    rows = store_rows(stores, samples)
    growth = sorted([r for r in rows if "rate_bytes_per_second" in r["growth"]],
                    key=lambda r: r["growth"]["rate_bytes_per_second"], reverse=True)
    sized = sorted(rows, key=lambda r: r.get("allocated_bytes") or r.get("apparent_bytes") or -1, reverse=True)
    fs_info = fs_summary(ctx, samples)
    report = {
        "schema": SCHEMA, "read_only": True, "platform": ctx["platform"],
        "units": {"size": "bytes", "rate": "bytes_per_second", "time": "seconds"},
        "coverage": {
            "samples": len(samples), "interval_requested_seconds": args.interval,
            "elapsed_seconds": round(time.monotonic() - started, 3),
            "runtime_limit_seconds": args.max_runtime, "probe_timeout_seconds": args.probe_timeout,
            "max_entries_per_store": args.max_entries,
            "entries_scanned": sum(r.get("entries_scanned", 0) for r in rows),
            "stores_partial": [r["label"] for r in rows if r["state"] == "partial"],
            "stores_unknown": [r["label"] for r in rows if r["state"] == UNKNOWN],
            "scan_rules": "bounded per store; symlinks not followed; mounts not crossed; stores never overlap",
        },
        "filesystem": fs_info,
        "quota": quota_evidence(),
        "growth": growth,
        "growth_state": "measured" if len(samples) > 1 else "unknown: single-sample",
        "stores": sized,
        "residual": residual(fs_info, rows, samples),
        "swap": samples[-1]["swap"],
        "deleted_open_files": samples[-1]["deleted_open"],
        "snapshots": snapshot_summary(samples),
        "containers": ctx["docker"],
        "indexing_health": indexing_health() if ctx["family"] == "macos" else
        {"state": "not-applicable"},
    }
    report["capabilities"] = capability_matrix(report)
    report["next_steps"] = next_steps(report)
    return report


def snapshot_summary(samples):
    last = dict(samples[-1]["snapshots"])
    first = samples[0]["snapshots"]
    if len(samples) > 1 and first.get("counts") and last.get("counts"):
        last["count_delta"] = {k: last["counts"][k] - first["counts"].get(k, 0) for k in last["counts"]}
    return last
