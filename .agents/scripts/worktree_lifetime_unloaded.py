#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Same-boot quiescence for a bound unit that is provably gone (GH#41144).

A drained snapshot needs a loaded unit, a release receipt needs a committed
release and an ended-boot receipt needs a reboot. A transient unit unloaded
without a receipt in the same boot (a manual reset-failed or a user-manager
restart) fits none of them, so its worktree could never be reused or replaced.

This class covers only that case and only with positive evidence: systemd
reports the unit as not-found, its recorded cgroup is absent or unpopulated,
and the recorded owner process is gone. No process census is taken (GH#41439).
Receipts sealed earlier carry census samples and still validate. It never synthesizes systemd samples and never writes a
release receipt.
"""

import math
import subprocess
import time

import worktree_lifetime_owner as owner

UNLOADED_GROUP = "unit-unloaded-same-boot"
GONE_PROCESS_STATES = ("pid-absent", "pid-reused")


def owner_gone(launch):
    """Owner launches record their leader process; Pulse launches do not."""
    if "owner_pid" not in launch and "owner_start" not in launch:
        return True
    return owner.recorded_process_status(launch)["status"] in GONE_PROCESS_STATES


def receipt_valid(launch, receipt, worktree_identity):
    """Validate an unloaded-unit receipt for one bound same-boot launch."""
    if not isinstance(receipt, dict):
        return False
    observed_at = receipt.get("observed_at")
    floor = 0
    if "samples" in receipt:  # read-only compatibility with receipts sealed before GH#41439
        from worktree_lifetime_quiescence import census_samples_valid
        samples = receipt["samples"]
        if not census_samples_valid(samples, launch.get("boot_id")):
            return False
        floor = samples[1]["observed_at"]
    return all((receipt.get("group") == UNLOADED_GROUP,
                owner.valid_boot_id(launch.get("boot_id")),
                receipt.get("observed_boot") == launch.get("boot_id"),
                owner.valid_invocation(launch.get("invocation")),
                receipt.get("InvocationID") == launch.get("invocation"),
                isinstance(worktree_identity, dict),
                receipt.get("worktree_identity") == worktree_identity,
                type(observed_at) in (int, float)
                and math.isfinite(observed_at)
                and floor <= observed_at <= time.time()))


def unit_unloaded(unit, presence_reader=None):
    """True only for a successful systemctl read that reports not-found."""
    from worktree_lifetime_release_receipt import unit_presence
    try:
        return (presence_reader or unit_presence)(unit).get("LoadState") == "not-found"
    except (OSError, ValueError, subprocess.SubprocessError):
        return False


def applies(launch, current_boot, worktree_identity, presence_reader=None):
    """A bound same-boot launch, a worktree identity, and an unloaded unit."""
    bound = all((owner.valid_boot_id(current_boot),
                 launch.get("boot_id") == current_boot,
                 owner.valid_invocation(launch.get("invocation")),
                 isinstance(worktree_identity, dict)))
    return bound and unit_unloaded(launch["unit"], presence_reader)


def drain_unloaded(launch, boot_reader, presence_reader=None, census=None):
    """Record quiescence for an unloaded same-boot unit.

    census is (worktree_identity, unused); only the identity is read. Returns False when this
    evidence class does not apply (the unit is loaded or unreadable, the launch
    is unbound, or no worktree identity was supplied) so the caller re-raises
    its original refusal. Raises ValueError naming the refusal when the unit is
    gone but its work may not be.
    """
    worktree_identity = (census or (None, None))[0]
    current_boot = boot_reader()
    if not applies(launch, current_boot, worktree_identity, presence_reader):
        return False
    owner.require_cgroup_drained(launch.get("cgroup"))
    owner.require(owner_gone(launch), "recorded owner process is still alive")
    owner.require(unit_unloaded(launch["unit"], presence_reader), "unit reloaded during observation")
    owner.require(boot_reader() == current_boot, "boot changed during observation")
    receipt = {"group": UNLOADED_GROUP, "observed_boot": current_boot,
               "InvocationID": launch["invocation"], "worktree_identity": dict(worktree_identity),
               "observed_at": time.time()}
    owner.require(receipt_valid(launch, receipt, worktree_identity), "invalid unloaded-unit receipt")
    launch["quiescence"] = receipt
    return True


def drain_unit_with_census(launch, census, boot_reader=None, snapshot_reader=None, readers=None):
    """drain_unit, then this evidence class only for its unloaded-unit refusal.

    readers is (presence_reader, release_reader). Previous-boot, loaded-unit and
    release-receipt refusals propagate unchanged.
    """
    boot_reader = boot_reader or owner.boot_id
    presence_reader, release_reader = readers or (None, None)
    try:
        owner.drain_unit(launch, boot_reader, snapshot_reader or owner.unit_snapshot,
                         presence_reader, release_reader)
    except owner.UnitNotLoaded:
        if not drain_unloaded(launch, boot_reader, presence_reader, census):
            raise
