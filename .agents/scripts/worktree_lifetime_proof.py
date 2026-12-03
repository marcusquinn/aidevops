#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Validate sealed lifetime receipts and optional archive recovery evidence."""

import worktree_lifetime_idle as idle_policy
import worktree_lifetime_owner as owner_lifetime
import worktree_lifetime_unloaded as unloaded


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def owner_proof(record, fresh):
    require(bool(record["launches"]), "missing owner admission evidence")
    owner_lifetime.require_admission_observed(record)
    census_cache = {}
    for launch in record["launches"]:
        if launch.get("completion_evidence") is None:
            from worktree_lifetime_reconcile import validate_quiescence
            validate_quiescence(launch, record["identity"])
            if fresh:
                # Persisted path observations are history, not present-tense
                # deletion authority. Recheck parents and references now.
                owner_lifetime.drain(launch, record["identity"], census_cache)
            continue
        require(launch.get("kind") == owner_lifetime.KIND and
                launch.get("completion_evidence") == "systemd-cgroup-v1" and
                launch.get("quiescence") and not launch.get("admission_cancelled"),
                "missing owner completion receipt")


def proof(record, source_inode, *, fresh):
    require(not record.get("creation_pending"), "replacement creation has no completed admission")
    require(record["state"] == "sealed" and record["identity"]["source_inode"] == source_inode,
            "no matching sealed generation")
    require(record.get("sealed_at", 0) > 0, "missing sealing receipt")
    if record.get("manager") == owner_lifetime.MANAGER:
        owner_proof(record, fresh)
        # Only closed managed invocations reach this point. Validate their durable
        # receipts below, just like Pulse; arbitrary empty cgroups never qualify.
    if not record["launches"]:
        require(record.get("admission_cancelled") is True, "missing admission cancellation")
    for launch in record["launches"]:
        if record.get("manager") == owner_lifetime.MANAGER and launch.get("completion_evidence") is None:
            continue  # Independently validated observation receipt above, not a unit receipt.
        if launch.get("admission_cancelled") is True:
            require(launch["invocation"] is None, "admitted work cannot be cancelled")
            continue
        snapshot = launch.get("quiescence", {})
        require(snapshot.get("InvocationID") == launch["invocation"] and bool(launch["invocation"]),
                "invalid receipt invocation")
        if snapshot.get("group") == owner_lifetime.PREVIOUS_BOOT_GROUP:
            # An ended boot replaces the systemd snapshot only when its boot IDs
            # are valid and differ and the bound invocation matches.
            require(owner_lifetime.previous_boot_receipt_valid(launch, snapshot),
                    "invalid previous-boot receipt")
            continue
        if snapshot.get("group") == unloaded.UNLOADED_GROUP:
            # GH#41144: a same-boot unit proven gone, bound to this generation.
            require(unloaded.receipt_valid(launch, snapshot, record["identity"]),
                    "invalid unloaded-unit receipt")
            continue
        require(snapshot.get("MainPID") == "0" and not snapshot.get("Job"), "receipt has pending work")
        require(snapshot.get("ExitType") == "cgroup" and snapshot.get("RemainAfterExit") == "yes"
                and snapshot.get("Restart") == "no", "invalid receipt lifetime contract")
        require((snapshot.get("ActiveState"), snapshot.get("SubState")) in
                (("active", "exited"), ("failed", "failed")), "invalid descendant receipt")


def inspect(record, path, extra, connection, verify_identity):
    require(len(extra) <= 1, "invalid source identity")
    if not extra:
        verify_identity(record, path)
        observed = path.stat()
        source_inode = f"{observed.st_dev}:{observed.st_ino}"
    else:
        source_inode = extra[0]
    present = path.exists()
    if present:
        verify_identity(record, path)
    proof(record, source_inode, fresh=present)
    if "archive_operation" in record:
        from worktree_lifetime_archive import require_verified
        require(record["archive_operation"]["phase"] in ("verified", "removed"),
                "archive operation is not removal-ready")
        if not extra:
            idle_policy.owner_clear(connection, str(path))
        require_verified(record, source=not extra)
