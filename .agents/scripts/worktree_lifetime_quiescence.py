#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Generation-bound boot-transition and same-boot census receipt policy."""

import os
import time

import worktree_lifetime_owner as owner

CENSUS_INTERVAL = 2


def same_boot_census(worktree_identity, boot, census_cache=None):
    """Return two complete, empty path censuses of one worktree generation."""
    owner.require(isinstance(worktree_identity, dict) and
                  os.path.isabs(worktree_identity.get("path", "")) and
                  bool(worktree_identity.get("source_inode")),
                  "same-boot parent requires worktree generation identity")
    from worktree_census_resolution import describe_census
    from worktree_process_snapshot import path_census
    # This cache belongs to one seal/authorization call, never the registry.
    key = (worktree_identity["path"], worktree_identity["source_inode"], os.getuid(), boot)
    samples = census_cache.get(key) if census_cache is not None else None
    if samples is None:
        samples = []
        for index in range(2):
            if index:
                time.sleep(CENSUS_INTERVAL)
            sample = path_census(worktree_identity["path"],
                                 source_inode=worktree_identity["source_inode"])
            # Name the refusal class (counts only) instead of a bare refusal.
            owner.require(empty_census(sample, boot),
                          f"same-boot process census active or unavailable: {describe_census(sample)}")
            samples.append(sample)
        if census_cache is not None:
            census_cache[key] = samples
    owner.require(census_samples_valid(samples, boot), "process census interval too short")
    return samples


def census_samples_valid(samples, boot):
    """Two empty same-boot samples taken at least CENSUS_INTERVAL apart."""
    return (isinstance(samples, list) and len(samples) == 2 and
            all(empty_census(sample, boot) for sample in samples) and
            samples[1]["observed_at"] - samples[0]["observed_at"] >= CENSUS_INTERVAL)


def quiescence(launch, worktree_identity=None, census_cache=None):
    """Require a boot transition or two complete, empty Linux path censuses."""
    from worktree_lifetime_reconcile import finished, identity, valid_boot
    owner.require(finished(launch), "recorded process is not reconciled as finished")
    before = owner.boot_id()
    owner.require(valid_boot(before), "boot identity unavailable")
    receipt = {"schema": "owner-observation-quiescence/v1", "identity": identity(launch),
               "process_completion": dict(launch["process_completion"]),
               "group": "previous-boot-ended", "observed_boot": before}
    if before == launch["boot_id"]:
        samples = same_boot_census(worktree_identity, before, census_cache)
        owner.require(owner.recorded_process_status(launch)["status"] in
                      ("previous-boot", "pid-absent", "pid-reused"), "recorded parent no longer finished")
        receipt.update(group="same-boot-proc-census", worktree_identity=dict(worktree_identity),
                       samples=samples)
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
    samples = receipt.get("samples")
    owner.require(all((receipt.get("group") == "same-boot-proc-census",
                       receipt["observed_boot"] == launch["boot_id"],
                       isinstance(worktree_identity, dict),
                       receipt.get("worktree_identity") == worktree_identity,
                       isinstance(samples, list) and len(samples) == 2)), invalid)
    owner.require(all(empty_census(sample, receipt["observed_boot"]) for sample in samples), invalid)
    owner.require(samples[1]["observed_at"] - samples[0]["observed_at"] >= CENSUS_INTERVAL and
                  samples[1]["observed_at"] <= receipt["observed_at"], invalid)
