"""Bounded registry-driven cleanup; repository configuration selects scope only."""

from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess  # nosec B404 # classify helper exceptions, never execute error argv
import tempfile
import time
from uuid import UUID, uuid5

from .absence import reconcile_absence, retired_parents
from .archive_path import create_archive_root, validate_archive_path
from .reclaim.host import locked
from .cleanup_failure import failure_details as _failure_details
from .cleanup_failure import failure_result as _failure_result
from .cleanup_plan import _runs, prepare_cleanup
from .cleanup_policy import decide_cleanup, pull_request_hold
from .cleanup_quarantine import CleanupQuarantine
from .cleanup_scope import CleanupScope, repositories as _repositories
from .enrollment import GenerationEnrollment
from .filesystem import validate_private_path as _private
from .finished_pull_requests import FinishedDetail, finished_evidence
from .hold_policy import HoldSchedule
from .interrupted_removal import journaled_removals, resume_failed, resume_first
from .persistent_agent import persistent_agent_hold
from .preservation import require_recoverable_git_locks
from .pull_requests import OpenPullRequestCache
from .reclaim.unowned import authorize as authorize_unowned
from .reclaim.unowned import pull_request_authorized
from .retirement import (
    ArchiveTarget, _event, _event_id, _git, _lock, retire_worktree,
)
from .retirement_absence import reconcile_planned_absence, report_unverified_reconciliations
from .retirement_lookup import planned_generation
from .storage import LifecycleRegistry, identifier

# Liveness grace for a never-bound generation (GH#42309). A dispatch admits its
# worker within minutes of enrollment, so a generation still unbound after this
# lost its dispatch (crash, reboot, refused lease). The grace only avoids
# pre-empting a launch; it is not safety evidence, which `authorize_unowned`
# checks on the tree itself.
NEVER_BOUND_GRACE_SECONDS = 6 * 3600
# `_close_never_bound` result for a generation that has (or had) an owner.
OWNED = "owned"


def owned(store: LifecycleRegistry, generation: str) -> bool:
    """True when a run was ever bound or a creation receipt exists.

    The never-owned definition shared by the pass and `reclaim-unowned`.
    """
    with store.connection() as connection:
        return bool(connection.execute(
            "SELECT 1 FROM bindings WHERE generation_id=?", (generation,),
        ).fetchone() or connection.execute(
            "SELECT 1 FROM events WHERE event_id=?",
            (str(uuid5(UUID(generation), "created-worktree")),),
        ).fetchone())


def _open_age(store: LifecycleRegistry, generation: str) -> float | str:
    """Seconds since an open generation's admission opened, or the hold reason."""
    with store.connection() as connection:
        state = connection.execute(
            "SELECT state FROM generation_admissions WHERE generation_id=?",
            (generation,),
        ).fetchone()
        row = connection.execute(
            "SELECT (julianday('now')-julianday(recorded_at))*86400 AS age, payload "
            "FROM events WHERE event_id=?",
            (str(uuid5(UUID(generation), "enroll")),),
        ).fetchone()
    if state is None or state["state"] != "open":
        return "never-bound-admission-not-open"
    if row is None or row["age"] is None:
        return "never-bound-admission-unrecorded"
    payload = json.loads(row["payload"])
    if (payload.get("type"), payload.get("generation_id")) != ("open-admission", generation):
        return "never-bound-admission-unrecorded"
    return float(row["age"])


def _close_never_bound(
    store: LifecycleRegistry, scope: CleanupScope, generation: str, path: Path,
) -> str | None:
    """Close admission for a never-bound generation with nothing to lose (GH#42309).

    A crash between enrollment and the worker's admission leaves an open
    generation that no run will ever bind, so no owner can end it. Qualifies
    only a direct child of the managed worktree base whose admission opened
    more than `NEVER_BOUND_GRACE_SECONDS` ago, with no binding, run or creation
    receipt and no Git lock. `authorize_unowned` then re-checks never-bound and
    nothing-to-lose (clean, untracked included, HEAD on a remote) under a
    fingerprint compare-and-swap and closes admission in the writer
    transaction that `admit` uses, so a racing launch either bound first (this
    refuses) or is denied with `AdmissionClosed`. Returns None once closed,
    `OWNED` when the generation is not never-bound, or the hold reason.
    """
    if owned(store, generation):
        return OWNED
    if path.parent != retired_parents(scope.root, scope.repositories).base:
        return "never-bound-outside-worktree-base"
    age = _open_age(store, generation)
    if isinstance(age, str):
        return age
    if age < NEVER_BOUND_GRACE_SECONDS:
        return "never-bound-grace"
    if locked(path):
        return "git-worktree-locked"
    try:
        require_recoverable_git_locks(path)
    except ValueError as error:
        return str(error)
    return authorize_unowned(store, path, generation, [])


def _position(store: LifecycleRegistry) -> str:
    """Read the persisted cleanup position for the store."""
    path = store.directory / "cleanup-position"
    try:
        _private(path)
    except FileNotFoundError:
        return ""
    if path.stat().st_size > 64:
        raise ValueError("invalid-cleanup-position")
    return identifier(path.read_text(encoding="ascii").strip())


def _advance(store: LifecycleRegistry, row: dict) -> None:
    """Persist scheduling position before work; this file never grants authority.

    A resumed interrupted removal runs ahead of the rotation and keeps the cursor.
    """
    if row.get("resume"):
        return
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="ascii", dir=store.directory,
            prefix=".cleanup-position-", delete=False,
        ) as stream:
            temporary = Path(stream.name)
            stream.write(identifier(row["generation_id"]) + "\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, store.directory / "cleanup-position")
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def _pull_request_hold(
    store: LifecycleRegistry, repositories: dict[str, tuple[str, str]],
    generation: str, path: Path, pull_requests: OpenPullRequestCache,
) -> str | None:
    """Return the automatic pass's fail-closed PR hold reason (GH#36851).

    A tree whose branch or HEAD has an open PR, or whose PR state cannot be
    read, is held before any mutation. An already-planned retirement always
    resumes, an absent source is left to reconciliation, and unmanaged
    repositories stay out of scope, so none of those are held here. Guards run
    in `_candidate` order, so a changed generation still fails, never holds.
    """
    if _event(store, _event_id(generation, "planned")) is not None:
        return None
    try:
        path.lstat()
    except FileNotFoundError:
        return None
    if GenerationEnrollment(store).inspect(path) != generation:
        raise ValueError("cleanup-generation-changed")
    common = _git("-C", str(path), "rev-parse",
                  "--path-format=absolute", "--git-common-dir")
    if common not in repositories:
        return None
    return pull_requests.hold_reason(path, repositories[common][0])


def _candidate(
    store: LifecycleRegistry, repositories: dict[str, tuple[str, str]],
    root: Path, generation: str, path: Path,
) -> dict[str, object]:
    """Classify one worktree path as a cleanup candidate and return its result."""
    result: dict[str, object] = {
        "generation_id": generation, "status": "coverage-gap",
    }
    creation = _event(store, str(uuid5(UUID(generation), "created-worktree")))
    plan = _event(store, _event_id(generation, "planned"))
    if plan is not None:
        common = plan["common"]
    else:
        # A planned private relocation must resume instead of accepting absence.
        # lstat keeps dangling links distinct; access/metadata errors still fail.
        try:
            path.lstat()
        except FileNotFoundError:
            return reconcile_absence(store, path, generation,
                                     retired_parents(root, repositories))
        if GenerationEnrollment(store).inspect(path) != generation:
            raise ValueError("cleanup-generation-changed")
        common = _git("-C", str(path), "rev-parse",
                      "--path-format=absolute", "--git-common-dir")
    if common not in repositories:
        return dict(result, status="outside-maintenance-scope")
    slug, base = repositories[common]
    if plan is not None:
        # GH#42299: a plan whose source, container, tree and Git admin dir are
        # all gone ends terminally instead of failing `_finish` every pass.
        reconciled = reconcile_planned_absence(
            store, path, generation, retired_parents(root, repositories).covers)
        if reconciled is not None:
            return reconciled
        slug, base, root = plan["repo"], plan["base"], Path(plan["output_root"])
    return retire_worktree(
        store, path, generation,
        ArchiveTarget(slug, base, root, recover=creation is None),
    )


def _admit_finished(
    store: LifecycleRegistry, path: Path, generation: str, detail: FinishedDetail,
    observed: frozenset[str],
) -> str | None:
    """Close admission on finished-PR evidence; return the refusal, or None.

    Bound runs close through `prepare_cleanup` (every run must have ended). A
    never-owned tree closes through the never-bound authorization, which records
    the finished PRs and accepts preservable local state because retirement
    archives and verifies before removal. Closure is permanent, so it happens
    only after the PR lookup proved the tree's PRs finished, and only while the
    run set still equals ``observed`` (taken before that evidence): a session
    that admitted in between makes this retry later without closing admission.
    """
    runs = _runs(store, generation)
    if frozenset(row["run_id"] for row in runs) != observed:
        return "retry-required"
    # GH#42082: an operator lock or a live index lock holds before the
    # permanent admission closure; stale abandoned locks pass and recover later.
    require_recoverable_git_locks(path)
    if runs:
        status = str(prepare_cleanup(store, path)["status"])
        return None if status == "registered-runs-ended" else status
    numbers = detail["pull_requests"]
    return authorize_unowned(
        store, path, generation, [f"pr{number}" for number in numbers],
        {"state": detail["pull_request"], "numbers": list(numbers)},
    )


def finished_candidate(
    store: LifecycleRegistry, scope: CleanupScope, generation: str, path: Path, cache: dict,
) -> dict[str, object]:
    """Retire a PR-bound tree when the registry's own evidence says it is finished.

    The registry, not reclaim, decides (GH#41980): the evidence collector's
    result goes through `cleanup_policy.decide_cleanup`, with no name shape or
    idle window. PR state comes from the pass-shared lookup ``cache``; an
    unreadable lookup is ``unknown`` and holds, never removes. A journaled
    retirement, an absent source and an out-of-scope repository keep
    `_candidate`'s handling.
    """
    repositories, root = scope.repositories, scope.root
    plan = _event(store, _event_id(generation, "planned"))
    try:
        path.lstat()
    except FileNotFoundError:
        return _candidate(store, repositories, root, generation, path)
    if plan is not None:
        return _candidate(store, repositories, root, generation, path)
    if GenerationEnrollment(store).inspect(path) != generation:
        raise ValueError("cleanup-generation-changed")
    common = _git("-C", str(path), "rev-parse", "--path-format=absolute", "--git-common-dir")
    if common not in repositories:
        return {"generation_id": generation, "status": "outside-maintenance-scope"}
    slug = repositories[common][0]
    observed = frozenset(row["run_id"] for row in _runs(store, generation))
    evidence, detail = finished_evidence(store, path, generation, slug, cache)
    reason = pull_request_hold(evidence.pull_request)
    if reason is None and not evidence.admission_closed:
        reason = _admit_finished(store, path, generation, detail, observed)
        if reason is None:
            evidence, detail = finished_evidence(store, path, generation, slug, cache)
    decision = decide_cleanup(evidence)
    if reason is None and decision.action == "hold":
        reason = decision.reason
    if reason is not None:
        return dict(detail, generation_id=generation, status="held", reason=reason)
    return dict(_candidate(store, repositories, root, generation, path),
                decision=decision.action, **detail)


def _retire_candidate(
    store: LifecycleRegistry, scope: CleanupScope, generation: str, path: Path, cache: dict,
) -> dict[str, object]:
    """The established retirement, then the finished-PR decision for a coverage gap.

    A generation the established path cannot retire for lack of owner proof (a
    never-owned tree, or runs that were never admitted) is the registry's own
    case: a never-bound tree with nothing to lose closes on its own facts
    (GH#42309); otherwise it is decided on its finished-PR evidence, and a
    resulting hold names the never-bound refusal as ``never_bound``.
    """
    planned = _event(store, _event_id(generation, "planned")) is not None
    if not planned and pull_request_authorized(store, generation):
        # An authorization granted on PR evidence is rechecked before any plan.
        return finished_candidate(store, scope, generation, path, cache)
    result = _candidate(store, scope.repositories, scope.root, generation, path)
    if result.get("status") != "coverage-gap":
        return result
    refusal = _close_never_bound(store, scope, generation, path)
    if refusal is None:
        return dict(_candidate(store, scope.repositories, scope.root, generation, path),
                    never_bound="authorized")
    result = finished_candidate(store, scope, generation, path, cache)
    if refusal != OWNED and result.get("status") == "held":
        result["never_bound"] = refusal
    return result


def cleanup_worktree(
    store: LifecycleRegistry, config: Path, root: Path, path: Path,
) -> dict[str, object]:
    """Select the current generation once; never adopt or scan other candidates.

    An absent source may resume its unique journaled retirement, never a new one.
    """
    if not root.is_absolute() or root.resolve() != root:
        raise ValueError("canonical-archive-root-required")
    repositories = _repositories(config, explicit=True)
    try:
        path.lstat()
    except FileNotFoundError:
        generation = planned_generation(store, path)
    else:
        # Existing replacements, dangling links and damaged markers must still
        # pass physical enrollment; they cannot select a historical generation.
        generation = GenerationEnrollment(store).inspect_retirement(path)
    create_archive_root(root)
    validate_archive_path(root)
    return _candidate(store, repositories, root, generation, path)


def cleanup_pass(
    store: LifecycleRegistry, config: Path, root: Path,
    limit: int = 25, budget_seconds: float = 120,
) -> dict:
    """Budget between operations; the caller owns the hard watchdog.

    No filesystem census, age policy, branch removal or broad Git pruning.
    One fail-closed PR hold applies: an open PR on the tree's branch or HEAD, or
    unreadable PR state, keeps the tree (GH#36851). A generation without owner
    proof (never-owned, or unadmitted runs) is retired only on the registry's
    finished-PR evidence (`finished_candidate`, GH#41980): every PR of the tree
    MERGED or CLOSED and work preserved archive-first; any other state holds.
    A never-bound generation past its liveness grace with nothing to lose is
    closed on its own facts first (`_close_never_bound`, GH#42309), counted as
    ``never_bound_authorized``.

    A held generation waits for its reason's re-check time outside the
    rotation, and its TTL expiry is reported as ``needs_attention``, never acted
    on (`hold_policy`, GH#42174). Interrupted removals never wait.
    """
    if not 1 <= limit <= 1000 or not 0 < budget_seconds <= 900:
        raise ValueError("invalid-cleanup-budget")
    if not root.is_absolute() or root.resolve() != root:
        raise ValueError("canonical-archive-root-required")
    namespace = UUID(store.installation_id())
    report: dict = {"status": "cleanup-pass", "examined": 0, "retired": 0,
                    "held": 0, "failed": 0, "archive_failed": 0, "reconciled": 0,
                    "never_bound_authorized": 0, "results": [],
                    "cleanup_authorized": False}
    with _lock(store, str(uuid5(namespace, "cleanup-pass"))):
        repositories = _repositories(config)
        scope = CleanupScope(repositories, root, config)
        with store.connection() as connection:
            rows = [dict(row) for row in connection.execute(
                "SELECT generation_id,path,state FROM generation_admissions "
                "ORDER BY generation_id",
            )]
            journaled = journaled_removals(connection, rows, _event_id)
        after = _position(store)
        rows.sort(key=lambda row: (row["generation_id"] <= after, row["generation_id"]))
        deadline = time.monotonic() + budget_seconds
        create_archive_root(root)
        validate_archive_path(root)
        quarantine = CleanupQuarantine(store.directory)
        holds = HoldSchedule(store.directory)
        admitted = {row["generation_id"] for row in rows}
        holds.retain(admitted)
        pull_requests = OpenPullRequestCache()
        finished_pull_requests: dict = {}  # One lookup per branch for the pass.
        selected, report["quarantined"] = quarantine.partition(rows)
        # Held rows wait outside the rotation until their re-check (GH#42174).
        selected, report["hold_deferred"] = holds.partition(
            selected, lambda row: row["generation_id"] in journaled)
        # Reclaim one interrupted native removal before the rotation (GH#37326).
        selected = resume_first(selected, journaled.__contains__)
        for row in selected[:limit]:
            if time.monotonic() >= deadline:
                break
            generation, path = identifier(row["generation_id"]), Path(row["path"])
            _advance(store, row)
            report["examined"] += 1
            try:
                reason = persistent_agent_hold(store, config, generation, path) or _pull_request_hold(
                    store, repositories, generation, path, pull_requests,
                )
                result = (_retire_candidate(store, scope, generation, path,
                                            finished_pull_requests)
                          if reason is None else
                          {"generation_id": generation, "status": "held", "reason": reason})
                counter = {"retired": "retired", "source-absent-reconciled": "reconciled"}
                kind = counter.get(str(result["status"]), "held")
            except (ValueError, OSError, subprocess.SubprocessError) as error:
                # GH#41931: a named abandoned-tree refusal counts as held and is
                # reported with its cause instead of a bare failure.
                result = _failure_result(generation, _failure_details(error))
                kind = str(result.get("_counter", "failed"))
            report[kind] += 1
            result["path"] = str(path)
            report["archive_failed"] += bool(result.get("archive_failure", False))
            report["never_bound_authorized"] += result.get("never_bound") == "authorized"
            # A terminal reconciliation released its admission: never back it off.
            quarantine.record(row["generation_id"], result,
                              kind != "reconciled" and resume_failed(row, result))
            holds.schedule(row, result, kind)
            report["results"].append(result)
        quarantine.save(report)
        holds.finish(report, admitted)
        report_unverified_reconciliations(report)
    return report
