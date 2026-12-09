#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Persist completion of recorded parent processes without inventing unit receipts.

Parent completion is distinct from descendant quiescence and source deletion.
All mutations run inside the existing registry writer transaction. Old launches
remain in the generation history; new admission appends rather than overwrites.
"""

import re
import time

import worktree_lifetime_owner as owner
from worktree_lifetime_quiescence import quiescence as quiescence
from worktree_lifetime_quiescence import validate_quiescence as validate_quiescence

__all__ = ["quiescence", "validate_quiescence"]


IDENTITY_FIELDS = ("boot_id", "owner_pid", "owner_start", "cgroup", "cgroup_inode", "namespace")
ENDED = ("previous-boot", "pid-absent", "pid-reused")


def identity(launch):
    return {key: launch.get(key) for key in IDENTITY_FIELDS}


def valid_boot(value):
    return (isinstance(value, str) and
            re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", value) is not None)


def valid_boot_record(launch):
    return (isinstance(launch, dict) and launch.get("kind") == owner.KIND
            and valid_boot(launch.get("boot_id")))


def valid_process(launch):
    if not valid_boot_record(launch):
        return False
    pid, start = launch.get("owner_pid"), launch.get("owner_start")
    if type(pid) is not int or not isinstance(start, str):
        return False
    return pid > 0 and start.isdecimal()


def valid_timestamp(value):
    return type(value) in (int, float) and 0 < value <= time.time()


def finished(launch):
    if not valid_boot_record(launch):
        return False
    receipt = launch.get("process_completion")
    if not isinstance(receipt, dict):
        return False
    # GH#42339: a launch with boot_id but without owner_start can only finish
    # via a kernel boot transition; same-boot completion requires owner_start.
    allowed = ENDED if valid_process(launch) else ("previous-boot",)
    return all((receipt.get("schema") == 1, receipt.get("identity") == identity(launch),
                receipt.get("reason") in allowed, valid_timestamp(receipt.get("observed_at"))))


def observations(record, source):
    """Report cached completions and fresh unfinished-process observations only."""
    if source != "present" or record.get("manager") != owner.MANAGER:
        return {}
    return {"recorded_processes": [
        {"status": item["process_completion"]["reason"], "persisted": True}
        if finished(item) else owner.recorded_process_status(item)
        for item in record.get("launches", [])]}


def completion_status(launch):
    return owner.recorded_process_status(launch)["status"]


def reconcile(record):
    owner.require(record.get("manager") == owner.MANAGER, "not an owner-observed lifetime")
    owner.require_admission_observed(record)
    launches = record.get("launches")
    owner.require(isinstance(launches, list) and bool(launches), "missing launch history")
    counts = {"finished": 0, "active": 0, "unknown": 0}
    for launch in launches:
        if not valid_boot_record(launch):
            counts["unknown"] += 1
            continue
        if not finished(launch):
            status = completion_status(launch)
            allowed = ENDED if valid_process(launch) else ("previous-boot",)
            if status in allowed:
                launch["process_completion"] = {"schema": 1, "identity": identity(launch),
                                                "reason": status, "observed_at": time.time()}
            else:
                counts["active" if status == "same-process-alive" else "unknown"] += 1
        if finished(launch):
            counts["finished"] += 1
    # A summary, not a seal or deletion permit. Cleanup must still validate its
    # own completion, owner, policy, archive and generation-fencing contracts.
    record["process_reconciliation"] = dict(counts, observed_at=time.time())
    return counts


def reconcile_entries(observed):
    """Persist a preselected bounded registry batch without sealing or removing."""
    from pathlib import Path
    import sqlite3
    import subprocess
    import worktree_lifetime_archive as archive
    result = {"registry": observed["status"], "truncated": observed["truncated"],
              "records": 0, "finished": 0, "active": 0, "unknown": 0, "deferred": 0}
    managed = archive.managed_module()
    for entry in observed["entries"]:
        if entry.get("source") != "present" or "recorded_processes" not in entry:
            continue
        try:
            with archive.transaction() as connection:
                record = managed.load(connection, entry["path"])
                managed.verify_identity(record, Path(entry["path"]))
                counts = reconcile(record)
                managed.save(connection, record)
            result["records"] += 1
            for key in counts:
                result[key] += counts[key]
        except (OSError, ValueError, KeyError, TypeError, sqlite3.Error, subprocess.SubprocessError):
            result["deferred"] += 1
    return result
