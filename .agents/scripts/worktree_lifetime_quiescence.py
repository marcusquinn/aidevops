#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Boot-transition and same-boot recorded-identity quiescence receipt policy.

New receipts rely only on recorded process identities. Existing same-boot
census receipts remain valid on read.
"""

import os
import time

import worktree_lifetime_owner as owner

# Retained only to validate receipts written before recorded-identity quiescence.
CENSUS_INTERVAL = 2
ENDED_STATUSES = ("previous-boot", "pid-absent", "pid-reused")


def census_samples_valid(samples, boot):
    """Validate two empty same-boot samples recorded in an existing receipt."""
    return (isinstance(samples, list) and len(samples) == 2 and
            all(empty_census(sample, boot) for sample in samples) and
            samples[1]["observed_at"] - samples[0]["observed_at"] >= CENSUS_INTERVAL)


def quiescence(launch, worktree_identity=None, census_cache=None):
    """Require a boot transition or a recorded same-boot process that has ended."""
    from worktree_lifetime_reconcile import finished, identity, valid_boot
    owner.require(finished(launch), "recorded process is not reconciled as finished")
    before = owner.boot_id()
    owner.require(valid_boot(before), "boot identity unavailable")
    receipt = {"schema": "owner-observation-quiescence/v1", "identity": identity(launch),
               "process_completion": dict(launch["process_completion"]),
               "group": "previous-boot-ended", "observed_boot": before}
    if before == launch["boot_id"]:
        owner.require(owner.recorded_process_status(launch)["status"] in ENDED_STATUSES,
                      "recorded parent no longer finished")
        receipt["group"] = "same-boot-recorded-ended"
    owner.require(owner.boot_id() == before, "boot changed during observation")
    return dict(receipt, observed_at=time.time())


def _integer_equals(value, expected):
    return isinstance(value, int) and not isinstance(value, bool) and value == expected


def empty_census(sample, boot):
    from worktree_lifetime_reconcile import valid_timestamp
    return isinstance(sample, dict) and all((
        sample.get("status") == "available", sample.get("boot_id") == boot,
        _integer_equals(sample.get("uid"), os.getuid()),
        _integer_equals(sample.get("references"), 0),
        _integer_equals(sample.get("uncertain"), 0),
        valid_timestamp(sample.get("observed_at"))))


def validate_quiescence(launch, worktree_identity=None):
    from worktree_lifetime_reconcile import finished, identity, valid_boot, valid_timestamp
    invalid = "invalid observation completion receipt"
    owner.require(finished(launch), invalid)
    receipt = launch.get("observation_quiescence", {})
    owner.require(isinstance(receipt, dict), invalid)
    owner.require(all((receipt.get("schema") == "owner-observation-quiescence/v1",
                       receipt.get("identity") == identity(launch),
                       receipt.get("process_completion") == launch.get("process_completion"),
                       valid_boot(receipt.get("observed_boot")),
                       valid_timestamp(receipt.get("observed_at")))), invalid)
    if receipt.get("group") == "previous-boot-ended":
        owner.require(receipt["observed_boot"] != launch["boot_id"], invalid)
        return
    if receipt.get("group") == "same-boot-recorded-ended":
        owner.require(receipt["observed_boot"] == launch["boot_id"] and "samples" not in receipt, invalid)
        return
    samples = receipt.get("samples")
    owner.require(all((receipt.get("group") == "same-boot-proc-census",
                       receipt["observed_boot"] == launch["boot_id"],
                       isinstance(worktree_identity, dict),
                       receipt.get("worktree_identity") == worktree_identity,
                       isinstance(samples, list) and len(samples) == 2)), invalid)
    owner.require(all(empty_census(sample, receipt["observed_boot"]) for sample in samples), invalid)
    owner.require(samples[1]["observed_at"] - samples[0]["observed_at"] >= CENSUS_INTERVAL and
                  samples[1]["observed_at"] <= receipt["observed_at"], invalid)
