"""Bounded sweep of private retirement containers left by interrupted removals."""

from __future__ import annotations

import json
import os
from pathlib import Path
import shlex
import sqlite3
import subprocess  # nosec B404 # exception classification; helpers execute fixed argv
import time
from uuid import UUID, uuid5

from . import legacy_cleanup
from .enrollment import _git_directory
from .interrupted_removal import restore_git_link
from .legacy_discovery import containers, managed_root
from .legacy_options import advance, queue, retained_outcome
from .owner_reconcile import reconcile_owner_runs
from .process import ObservationUnavailable
from .retirement import ArchiveTarget, _git, retire_worktree
from .retirement_containers import RESOLVABLE_REASONS, remove_empty, resolve_deletion_only
from .storage import StoreCapacity

# Bounded per-pass staging sweep: enough to drain residue without one pass
# spending its whole budget on a single large private tree.
STAGING_LIMIT = 2
# Empty removals and terminal reports spend no attempt, so a pass also bounds how
# many containers it examines; the persisted cursor rotates through the rest.
STAGING_EXAMINE_LIMIT = 10


def staged_plans(connection):
    """Map each journaled private container to its retirement kind and plan."""
    plans = {}
    for row in connection.execute("SELECT payload FROM events"):
        payload = json.loads(row["payload"])
        if not isinstance(payload, dict) or not isinstance(payload.get("container"), str):
            continue
        if payload.get("type") in ("retirement-planned", "legacy-worktree-removal-planned"):
            plans[payload["container"]] = (payload["type"], payload)
    return plans


def _sweep_one(store, container, entry, context):
    """Re-enter the journaled retirement path that owns one container."""
    kind, plan = entry
    repositories, adapter, options = context
    if kind == "retirement-planned":
        # A dead owner's unfinished run row must not strand the staged tree (GH#41374).
        # A run that stays unfinished (live or unobservable owner) is transient.
        if reconcile_owner_runs(store, plan["generation_id"]):
            raise ObservationUnavailable("owner-run-unfinished")
        outcome = retire_worktree(
            store, Path(plan["source"]), plan["generation_id"],
            ArchiveTarget(plan["repo"], plan["base"], Path(plan["output_root"])),
        )
        return {"path": container, "class": "lifecycle-staging",
                "status": outcome.get("status", "retired"),
                **({"reason": outcome["reason"]} if "reason" in outcome else {})}
    if kind == "legacy-worktree-removal-planned":
        status = legacy_cleanup.retire(store, {"path": plan["source"]},
                                       repositories, adapter, options)
        return {"path": container, "class": "legacy-staging", "status": status}
    # Never delete a private tree no journal can describe.
    return {"path": container, "class": "staging",
            "status": "needs-operator-review",
            "reason": "staging-container-unjournaled",
            "classification": "terminal"}


STAGING_CURSOR = "legacy-staging-position"
# Terminal escalation of a journaled container whose retirement keeps being refused.
ESCALATED = "retirement-staging-escalated"
OPERATOR_REVIEW = "needs-operator-review"
# Raised for ProcessCensusUnavailable and the plain ValueError form alike.
CENSUS_UNAVAILABLE = "proc-observation-unavailable"
# A private tree changed outside the journal after archiving (GH#41503).
PRIVATE_TREE_CHANGED = "private-worktree-changed"
# A container whose tree and administration are gone: the journaled retirement cannot
# resume (GH#41545). Reported once with a recovery that fits it.
HALF_STATE = "staging-container-half-state"
# A surviving tree whose Git administration is gone: Git can describe nothing, so no
# automated evidence can authorize removing it (GH#41958).
TREE_WITHOUT_ADMINISTRATION = "staging-tree-without-administration"
# Archive verification is terminal after this many recorded failures per container
# and generation, cumulatively across passes; intervening holds do not reset the
# budget, so a large repository cannot retry forever (GH#41545).
VERIFY_FAILURE_LIMIT = 3
VERIFY_FAILED = "retirement-staging-verify-failed"


def recovery_command(store, plan, reason):
    """Operator command that resumes the journaled retirement; it is never run here."""
    registry = "~/.aidevops/agents/worker-lifecycle/worker-registry.py"
    base = f"python3 -E -s -B {registry} --state-dir {shlex.quote(str(store.directory))}"
    if reason == HALF_STATE:
        container = shlex.quote(plan["container"])
        # rmdir refuses a non-empty directory, so nothing recoverable is deleted.
        return f"rmdir -- {container} || ls -la -- {container}"
    if reason == TREE_WITHOUT_ADMINISTRATION:
        # Inspect only: the tree may hold the sole copy of unarchived work.
        return f"ls -la -- {shlex.quote(str(Path(plan['container']) / 'tree'))}"
    steps = []
    if reason == "retirement-owner-evidence-changed":
        steps.append(f"{base} reconcile")
    if reason == PRIVATE_TREE_CHANGED:
        # Name the entry a foreign writer changed before any retry (GH#41503).
        tree = shlex.quote(str(Path(plan["container"]) / "tree"))
        steps.append("python3 -E -s -B ~/.aidevops/agents/scripts/worktree_archive_snapshot.py"
                     f" --git-only {tree} >/dev/null")
    steps.append(
        f"{base} retire-worktree --path {shlex.quote(plan['source'])}"
        f" --generation-id {plan['generation_id']} --repo {shlex.quote(plan['repo'])}"
        f" --base-branch {shlex.quote(plan['base'])}"
        f" --output-root {shlex.quote(plan['output_root'])}")
    return " && ".join(steps)


def _verify_failure_exhausted(store, container, plan):
    """Record one verification failure; True once the cumulative limit is reached.

    Counts are scoped to this container and generation, not a consecutive streak.
    Non-verification passes do not reset them. A failed write stays unrecorded so
    a later pass retries it.
    """
    try:
        with store.connection(write=True) as connection:
            for index in range(VERIFY_FAILURE_LIMIT):
                key = str(uuid5(UUID(plan["generation_id"]),
                                f"staging-verify-failed:{container}:{index}"))
                if connection.execute("SELECT 1 FROM events WHERE event_id=?",
                                      (key,)).fetchone() is None:
                    store._event(connection, key, {
                        "type": VERIFY_FAILED, "generation_id": plan["generation_id"]})
                    return index + 1 >= VERIFY_FAILURE_LIMIT
    except (sqlite3.Error, StoreCapacity, OSError):
        return False
    return True


def _tree_without_administration(container, plan, error, outcome):
    """True when a retained refusal left a tree whose Git administration is gone."""
    if outcome.get("status") != "retained" or not isinstance(error, FileNotFoundError):
        return False
    return (os.path.lexists(Path(container) / "tree")
            and not os.path.lexists(plan["git_directory"]))


def escalate_container(store, container, entry, error, outcome):
    """Report a permanently refused staged retirement once, with a recovery command.

    The journal entry only suppresses repeat escalation; the sweep keeps retrying the
    journaled retirement every pass, and nothing here grants removal authority. Only
    a guard refusal (ValueError), a terminal half-state (missing tree or a tree
    without Git administration) and an archive
    verification with VERIFY_FAILURE_LIMIT cumulative recorded failures escalate;
    transient I/O, database and process census failures stay `retained` (GH#41374),
    including a failed escalation write,
    which stays unrecorded so a later pass retries it.
    """
    kind, plan = entry
    reason = outcome.get("reason", "unknown")
    if kind != "retirement-planned":
        return None
    if (outcome.get("status") == "needs-resume" and isinstance(error, FileNotFoundError)
            and not os.path.lexists(Path(container) / "tree")
            and not os.path.lexists(plan["git_directory"])):
        reason = HALF_STATE
    elif (outcome.get("status") == "retained" and outcome.get("archive_failure")
          and isinstance(error, subprocess.SubprocessError)):
        if not _verify_failure_exhausted(store, container, plan):
            return None
        reason = "archive-verification-failed:" + str(outcome.get("operation", "unknown"))
    elif _tree_without_administration(container, plan, error, outcome):
        reason = TREE_WITHOUT_ADMINISTRATION
    elif (outcome.get("status") != "retained" or not isinstance(error, ValueError)
          or reason == CENSUS_UNAVAILABLE):
        return None
    key = str(uuid5(UUID(plan["generation_id"]), "staging-escalated:" + container))
    try:
        with store.connection(write=True) as connection:
            first = connection.execute(
                "SELECT 1 FROM events WHERE event_id=?", (key,)).fetchone() is None
            if first:
                store._event(connection, key, {
                    "type": ESCALATED, "generation_id": plan["generation_id"],
                    "reason": reason})
    except (sqlite3.Error, StoreCapacity, OSError):
        return None
    return {"status": OPERATOR_REVIEW if first else "already-escalated",
            "reason": reason, "classification": "terminal",
            "recovery": recovery_command(store, plan, reason)}


def _resolve_refused(store, container, entry, outcome):
    """Let deletion-only, remote-contained evidence finish an escalated refusal.

    Only a journaled retirement refused for a changed private tree qualifies; any
    failure or unmet evidence keeps the operator-review outcome (GH#41958). The
    second return value reports whether a native removal was attempted, so a
    failed attempt still spends the bounded attempt budget.
    """
    kind, plan = entry
    if (kind != "retirement-planned" or outcome.get("reason") not in RESOLVABLE_REASONS
            or outcome.get("status") not in (OPERATOR_REVIEW, "already-escalated")):
        return outcome, False
    attempted = []
    try:
        resolved = resolve_deletion_only(
            store, container, plan, (_git, _git_directory, restore_git_link),
            lambda: attempted.append(True))
    except (ValueError, OSError, sqlite3.Error, subprocess.SubprocessError):
        return outcome, bool(attempted)
    return (outcome if resolved is None else resolved), bool(attempted)


def _examine(store, container, entry, context):
    """Converge one container; returns (result, 1 when it spends an attempt else 0).

    An empty container holds nothing to retire and spends none (GH#41958). A terminal
    report (escalated or unjournaled) is retried every pass but must not starve the
    retirements that can still make progress; a failed native removal is real work
    and still spends the attempt budget.
    """
    removed = remove_empty(store, container, entry[1])
    if removed is not None:
        return {"class": "staging", **removed}, 0
    try:
        result = _sweep_one(store, container, entry, context)
        attempted_native = False
    except (ValueError, OSError, sqlite3.Error, ObservationUnavailable,
            subprocess.SubprocessError) as error:
        item = {"path": container, "modern": False}
        if entry[0] == "retirement-planned":
            item["git_directory"] = entry[1]["git_directory"]
        outcome = retained_outcome(item, error)
        outcome = escalate_container(store, container, entry, error, outcome) or outcome
        resolved, attempted_native = _resolve_refused(store, container, entry, outcome)
        result = {"path": container, "class": "staging", **resolved}
    return result, int(result.get("classification") != "terminal" or attempted_native)


def sweep_staging(store, repositories, adapter, options, deadline=None):
    """Complete or terminally report each private retirement container (GH#40569).

    Enumeration comes from the filesystem, so a container is found even when its
    generation left the cleanup rotation of either pass. Each one re-enters its own
    journaled retirement path, which keeps every dirty-content, identity and idle
    guard. Only `rmdir` of an empty container and removal of a published,
    deletion-only private tree delete anything (GH#41958); a container that no
    journal owns and that holds content is reported, never deleted.
    """
    if not options.apply:
        return []
    try:
        found = containers(managed_root())
    except (ValueError, OSError) as error:
        return [{"class": "staging", **retained_outcome({"path": "", "modern": False},
                                                        error)}]
    with store.connection() as connection:
        plans = staged_plans(connection)
    results = []
    # A persisted cursor rotates the selection so retained or failing containers
    # cannot starve later ones; the deadline is checked before every attempt.
    ordered = [item["path"] for item in queue(
        store, [{"path": name} for name in found], STAGING_CURSOR)]
    attempts = 0
    for container in ordered[:STAGING_EXAMINE_LIMIT]:
        if attempts >= STAGING_LIMIT or (
                deadline is not None and time.monotonic() >= deadline):
            break
        advance(store, container, STAGING_CURSOR)
        result, spent = _examine(store, container, plans.get(container, (None, None)),
                                 (repositories, adapter, options))
        results.append(result)
        attempts += spent
    return results
