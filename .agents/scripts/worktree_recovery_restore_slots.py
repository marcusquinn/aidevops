#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Reclaim orphaned canonical restore-proof slots under their operation locks.

GH#41661: a canonical restoration proof keeps a ``.restore-*`` registered
worktree in its transaction directory until it cleans up. A proof that dies
first leaves that slot behind, and only the next proof for the same
transaction reclaimed it, which never runs once the source worktree is gone.
This cleanup-only pass applies the proof's own fail-closed reclaim rules
(``reclaim_previous``, which ``RestorationProof`` also calls) and never
starts a new restore.
"""

import hashlib
import json
import os
from pathlib import Path
import subprocess  # nosec B404 -- exception classification only
import sys
import time

from worktree_lifetime_archive import inode, require
from worktree_lifetime_rebind import rebind_journal_devices
from worktree_recovery_migration_state import load, publish
from worktree_recovery_partials import transaction_directory
from worktree_recovery_restore_slot_guard import require_sweep_reclaimable


# (slot present, apply) -> stdout outcome
OUTCOMES = {(True, True): "removed", (True, False): "would-remove",
            (False, True): "reconciled", (False, False): "would-reconcile"}


def reclaim_previous(directory, record, save, common):
    """Reclaim the journal's previous canonical-restore slot, if any.

    The caller holds the exclusive operation lock. A new restoration proof and
    this sweep share it, so both apply the same fail-closed rules: an empty
    slot is removed by identity, an unsealed copy needs Git identity proof,
    and a sealed copy needs its sealed registration. A malformed receipt
    raises rather than being skipped. Returns True only when this call
    reclaimed a slot.
    """
    from worktree_archive_restore import RestorationProof
    previous = record.get("canonical_restore")
    if not previous or previous.get("state") == "cleaned":
        return False
    old_slot = directory / previous["slot"]
    if previous.get("state") == "restoring" and old_slot.is_dir() and not any(old_slot.iterdir()):
        require(old_slot == old_slot.resolve(strict=True) and inode(old_slot) == previous["slot_inode"]
                and old_slot.parent == directory and old_slot.name.startswith(".restore-"),
                "restore-proof:slot-changed")
        old_slot.rmdir()
        previous["state"] = "cleaned"
        save(record)
    elif previous.get("state") == "restoring" and not os.path.lexists(old_slot / ".creation.json"):
        RestorationProof.recover_unsealed(directory, previous, save, record, common)
    else:
        RestorationProof.cleanup(directory, previous, save, record)
    return True


def pending_receipt(record):
    """Return the journal's unreclaimed canonical-restore receipt, or None."""
    receipt = record.get("canonical_restore")
    if isinstance(receipt, dict) and receipt.get("state") != "cleaned":
        return receipt
    return None


def unlocked_candidate(directory):
    """Cheap pre-filter, so the sweep locks only transactions with a slot.

    Producer captures take the same lock without waiting; locking every
    transaction on every pass would make concurrent captures report busy.
    Unreadable journals stay candidates so the locked pass reports them.
    """
    from worktree_recovery_producer import SCHEMA
    try:
        return pending_receipt(load(directory / "journal.json", SCHEMA)) is not None
    except (OSError, ValueError):
        return True


def recorded_common(record):
    """Return the base repository named by both the archive and the journal."""
    archive = Path(record["archive"])
    require(archive.is_absolute() and archive == archive.resolve(strict=True), "restore-proof:unsafe-archive")
    manifest = (archive / "manifest.json").read_bytes()
    require(hashlib.sha256(manifest).hexdigest() == record["manifest_sha256"], "restore-proof:manifest-changed")
    common = Path(json.loads(manifest)["source_git_common_dir"])
    identity = record["source"].get("identity", {})
    require(str(common) == identity.get("common_path", identity.get("common")), "restore-proof:wrong-base")
    return common


def reclaim_transaction(directory, apply, results):
    """Classify (and optionally reclaim) one transaction's slot under its lock."""
    from worktree_recovery_producer import SCHEMA
    journal = directory / "journal.json"
    record = load(journal, SCHEMA)
    receipt = pending_receipt(record)
    if receipt is None:
        return
    # GH#41677: a reboot may renumber st_dev; re-bind (in memory) only that proven case.
    rebind_journal_devices(directory, record)
    require(record["directory_inode"] == inode(directory), "producer:reservation-changed")
    name = receipt["slot"]
    require(Path(name).name == name and name.startswith(".restore-"), "restore-proof:unsafe-slot")
    slot = directory / name
    common = recorded_common(record)
    # A recorded slot that no longer exists needs only a journal update.
    present = os.path.lexists(slot)
    # Refuse before any receipt transition, so a kept slot keeps its journal.
    require_sweep_reclaimable(slot, receipt)
    if apply:
        reclaim_previous(directory, record, lambda value: publish(journal, value), common)
    results.append((OUTCOMES[(present, apply)], slot))


def reclaim_directory(directory, apply):
    """Keep completed outcomes visible even when the reclaim is retained."""
    from worktree_recovery_producer import operation_lock
    results = []
    try:
        with operation_lock(directory):
            reclaim_transaction(directory, apply, results)
    except BlockingIOError:
        print(f"busy\t{directory}", file=sys.stderr)
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        reason = str(error) if isinstance(error, ValueError) else "producer:evidence-unavailable"
        print(f"retained:{reason}\t{directory}", file=sys.stderr)
        return 1
    finally:
        for outcome, path in results:
            print(f"{outcome}\t{path}")
    return 0


def sweep_restore_slots(root, apply, budget_seconds=0):
    """Reclaim orphaned restore slots; skip busy locks, stop within the budget.

    Each reclaim updates its own journal, so a pass stopped by the budget (or
    the caller's timeout) resumes at the next pass. ``budget_seconds`` <= 0 is
    unbounded. Returns 1 when any slot was retained.
    """
    require(root.is_absolute(), "producer:unsafe-storage-root")
    transactions = root / ".producer-transactions"
    if not transactions.is_dir() or transactions.is_symlink():
        return 0
    transactions = root.resolve(strict=True) / ".producer-transactions"
    deadline = time.monotonic() + budget_seconds if budget_seconds > 0 else None
    status = 0
    for directory in sorted(transactions.iterdir()):
        if not transaction_directory(directory) or not unlocked_candidate(directory):
            continue
        if deadline is not None and time.monotonic() >= deadline:
            print(f"deferred:budget\t{directory}", file=sys.stderr)
            break
        status |= reclaim_directory(directory, apply)
    return status
