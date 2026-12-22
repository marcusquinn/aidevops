#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only checks the orphaned restore-slot sweep runs before any journal write.

GH#41661: for a sealed, never-compared copy, ``RestorationProof.cleanup``
publishes ``cleanup-pending`` (``adopt_sealed``) before it checks the slot's
entries and the current owner. The sweep reaches every orphan, so it applies
those same retention checks first: a refused slot keeps its copy and an
unchanged journal. The rules themselves are cleanup's; no new condition is
added, and the GH#36468 content-comparison exemption is unchanged. Unsealed
copies are guarded by ``recover_unsealed`` before it writes.
"""

import json
import os

from worktree_lifetime_archive import require
from worktree_recovery_migration_state import load


SEALED_ENTRIES = {"worktree", ".creation.json"}


def sealed_uncompared(slot, receipt):
    """True for a sealed copy that cleanup adopts (or adopted) without a comparison."""
    return bool(receipt.get("uncompared")) or (
        receipt.get("state") == "restoring" and os.path.lexists(slot / ".creation.json"))


def sealed_identity(slot, receipt):
    """The registration and owner cleanup will require, read without adopting."""
    if receipt.get("uncompared"):
        return receipt
    creation = slot / ".creation.json"
    require(creation.is_file() and not creation.is_symlink(), "restore-proof:slot-changed")
    return load(creation, "canonical-creation/v1")


def sealed_owner_matches(owner, sealed_owner):
    """GH#43483: an absent owner row (dead owner pruned) matches, as in the unsealed path."""
    return owner is None or list(owner) == sealed_owner


def sealed_registration_matches(current, sealed, owner):
    """GH#43565: pruning the owner row bumps only ownership_epoch (idle trigger)."""
    if current == sealed:
        return True
    if owner is not None or current is None:
        return False
    return {**current, "ownership_epoch": None} == {**sealed, "ownership_epoch": None}


def require_sealed_owner(target, sealed):
    """Refuse a transferred registration or owner, as cleanup would, but earlier."""
    from worktree_archive_registration import REGISTRATION_SQL, registration_table
    from worktree_lifetime_archive import transaction
    select_registration = REGISTRATION_SQL[registration_table(sealed["registration"])][0]
    with transaction() as connection:
        row = connection.execute(select_registration, (str(target),)).fetchone()
        owner = connection.execute("SELECT * FROM worktree_owners WHERE worktree_path = ?",
                                   (str(target),)).fetchone()
    require(row is not None and sealed_owner_matches(owner, sealed["owner"])
            and sealed_registration_matches(json.loads(row[0]), sealed["registration"], owner),
            "restore-proof:registration-changed")


def require_sweep_reclaimable(slot, receipt):
    """Raise ValueError for a sealed slot cleanup would keep; never writes."""
    if not os.path.lexists(slot) or not sealed_uncompared(slot, receipt):
        return
    require(slot == slot.resolve(strict=True), "restore-proof:slot-changed")
    require({entry.name for entry in slot.iterdir()} <= SEALED_ENTRIES, "restore-proof:unexpected-entry")
    target = slot / "worktree"
    if os.path.lexists(target):
        require_sealed_owner(target, sealed_identity(slot, receipt))
