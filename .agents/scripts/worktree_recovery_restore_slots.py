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
import shutil
import sqlite3
import subprocess  # nosec B404 -- fixed framework helpers, argv only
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

# GH#42173: the registered verification copy opens a lifecycle registry admission
# (generation reservation) next to its Git registration. Proof cleanup releases it
# through the registry's own fenced operations while the slot still exists: once
# the slot directory is gone, absence reconciliation can no longer confirm it.
ADMISSION_PENDING = "restore-proof:admission-release-pending"
ADMISSION_RELEASED = ("no-reservation", "source-absent-reconciled")
REGISTRY_CLI = Path(__file__).resolve().parent.parent / "worker-lifecycle" / "worker-registry.py"
STATE_SCRIPT = Path(__file__).resolve().with_name("worker-lifecycle-state.sh")


def lifecycle_state_dir():
    """The lifecycle registry state directory, resolved as creation resolves it."""
    bash = shutil.which("bash")
    if bash is None or not STATE_SCRIPT.is_file():
        return None
    try:
        result = subprocess.run(  # nosec B603 -- resolved Bash, fixed framework script, argv only
            [bash, "-c", 'source "$1" && worker_lifecycle_state_dir', "state-dir", str(STATE_SCRIPT)],
            capture_output=True, text=True, timeout=20, check=False)
    except (OSError, subprocess.SubprocessError):
        return None
    lines = result.stdout.strip().splitlines()
    state = Path(lines[-1]) if result.returncode == 0 and lines else None
    return state if state is not None and state.is_absolute() else None


def admission_reserved(database, target):
    """True when the registry holds an admission for target; reads only.

    A missing table (registry older than admissions) holds none. A read that
    cannot complete raises, so the caller keeps the slot rather than guessing.
    """
    try:
        connection = sqlite3.connect(f"{database.as_uri()}?mode=ro", uri=True, timeout=10)
        try:
            if connection.execute("SELECT 1 FROM sqlite_master WHERE name = 'generation_admissions'").fetchone() is None:
                return False
            return connection.execute("SELECT 1 FROM generation_admissions WHERE path = ?",
                                      (str(target),)).fetchone() is not None
        finally:
            connection.close()
    except sqlite3.Error:
        raise ValueError(ADMISSION_PENDING) from None


def reserved_state_dir(target):
    """The registry state directory when it reserves target, else None."""
    state = lifecycle_state_dir()
    if state is None or not (state / "registry.sqlite3").is_file():
        return None
    return state if admission_reserved(state / "registry.sqlite3", target) else None


def registry_status(state, *arguments):
    """Run one registry CLI operation and return its JSON result (empty on failure)."""
    python = shutil.which("python3")
    if python is None:
        return {}
    environment = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    try:
        result = subprocess.run(  # nosec B603 -- resolved Python, fixed framework CLI, argv only
            [python, "-E", "-s", "-B", str(REGISTRY_CLI), "--state-dir", str(state), *arguments],
            env=environment, capture_output=True, text=True, timeout=120, check=False)
        value = json.loads(result.stdout)
    except (OSError, subprocess.SubprocessError, ValueError):
        return {}
    return value if isinstance(value, dict) else {}


def proof_generation(target):
    """Resolve the still-present verification copy, never enroll or authorize it."""
    try:
        state = reserved_state_dir(target)
    except ValueError:
        return None  # No attribution. release_admission still enforces the fence.
    if state is None:
        return None
    result = registry_status(state, "resolve-generation", "--path", str(target))
    return result.get("generation_id") if result.get("cleanup_authorized") is False else None


def relinquish_creator(target):
    """Best effort: end this session's own run on a verification copy.

    Call before Git removes the copy (the registry resolves the run through the
    tree's generation marker). A live creator run would otherwise keep the later
    release waiting. It never closes admission and never removes anything; a
    session that did not create the copy owns no run there and changes nothing.
    """
    pid = os.environ.get("AIDEVOPS_LIFECYCLE_RUNTIME_PID", "")
    session = os.environ.get("AIDEVOPS_LIFECYCLE_SESSION_ID", "")
    if not pid or not session:
        return
    try:
        state = reserved_state_dir(target)
    except ValueError:
        return  # The release step reports an unreadable registry.
    if state is not None:
        registry_status(state, "relinquish-session", "--path", str(target),
                        "--pid", pid, "--session-id", session)


def release_admission(target, receipt=None):
    """Release the lifecycle admission of an already-removed verification copy.

    Call while the slot directory still exists, then remove the slot only when
    this returns. The registry fences the release against retirement and
    admission; owners that have not ended keep it, and the caller retains the
    slot (ValueError) so a later pass can finish instead of orphaning it.
    """
    state = reserved_state_dir(target)
    if state is None:
        return
    arguments = ["release-vacant-path", "--path", str(target)]
    # Canonical proof journals can live in files or SQLite. Forward only a
    # bounded completion record; the registry verifies the private seal itself.
    if receipt and receipt.get("removed_at"):
        proof = json.dumps({key: receipt.get(key) for key in ("creation_sha256", "operation", "removed_at")})
        if len(proof) <= 512:
            arguments.extend(["--restore-proof", proof])
    status = registry_status(state, *arguments).get("status")
    require(status in ADMISSION_RELEASED, ADMISSION_PENDING)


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
