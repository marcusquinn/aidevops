"""Bounded registry-driven cleanup; repository configuration selects scope only."""

from __future__ import annotations

import os
from pathlib import Path
import subprocess  # nosec B404 # classify helper exceptions, never execute error argv
import tempfile
import time
from uuid import UUID, uuid5

from .absence import reconcile_absence, retired_parents
from .archive_path import create_archive_root, validate_archive_path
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
from .never_bound import GRACE, close_never_bound, outcome as never_bound_outcome
from .persistent_agent import persistent_agent_hold
from .preservation import require_recoverable_git_locks
from .pull_requests import OpenPullRequestCache
from .unowned_evidence import authorize as authorize_unowned
from .unowned_evidence import pull_request_authorized
from .retirement import (
    ArchiveTarget, _event, _event_id, _git, _lock, retire_worktree,
)
from .retirement_absence import reconcile_planned_absence, report_unverified_reconciliations
from .retirement_lookup import planned_generation
from .retirement_queue import PassSteps, review_then_retire
from .storage import LifecycleRegistry, identifier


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


class _Cursor:
    """The rotation position, written once per phase instead of once per row.

    Replacing a file in the store directory costs an fsync and bumps the
    directory's mtime, so a per-row write made a long review slow. The position
    never grants authority; it only schedules the next pass, so the last
    reviewed generation is flushed when the review ends (also on an exception).
    """

    def __init__(self, store: LifecycleRegistry) -> None:
        self._store = store
        self._pending: str | None = None

    def advance(self, row: dict) -> None:
        """Remember a row's position. A resumed removal keeps the cursor."""
        if not row.get("resume"):
            self._pending = identifier(row["generation_id"])

    def flush(self) -> None:
        """Persist the remembered position, if any, atomically."""
        pending, self._pending = self._pending, None
        if pending is None:
            return
        temporary = None
        try:
            with tempfile.NamedTemporaryFile(
                mode="w", encoding="ascii", dir=self._store.directory,
                prefix=".cleanup-position-", delete=False,
            ) as stream:
                temporary = Path(stream.name)
                stream.write(pending + "\n")
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(temporary, self._store.directory / "cleanup-position")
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
    return never_bound_outcome(
        close_never_bound(store, scope, generation, path),
        lambda: _candidate(store, scope.repositories, scope.root, generation, path),
        lambda: finished_candidate(store, scope, generation, path, cache),
        lambda: {"generation_id": generation, "status": "held", "reason": GRACE})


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


def _linked_paths(repository: Path, repositories: dict) -> set[str]:
    """Narrow a pass, never authorize one. Exclude canonical and caller trees."""
    checkout = repository.resolve(strict=True)
    if str(checkout / ".git") not in repositories:
        raise ValueError("repository-not-in-cleanup-scope")
    listing = _git("-C", str(checkout), "worktree", "list", "--porcelain", "-z")
    paths = [Path(field.removeprefix("worktree ")) for field in listing.split("\0")
             if field.startswith("worktree ")]
    if not paths or paths[0] != checkout:
        raise ValueError("canonical-worktree-mismatch")
    cwd = Path.cwd()
    return {str(path) for path in paths[1:] if path.is_absolute()
            and path != checkout and path != cwd and path not in cwd.parents}


def cleanup_pass(
    store: LifecycleRegistry, config: Path, root: Path,
    limit: int = 1000, budget_seconds: float = 120,
    *, repository: Path | None = None,
) -> dict:
    """Budget between operations; the caller owns the hard watchdog.

    Two phases (GH#42463): a review gives up to ``limit`` ready rows their
    decision and queues those that reach archive-first retirement
    (`retirement_queue`); the queue then retires in order while the budget
    lasts, always at least one, and reports the rest as
    ``retirement_deferred`` for the next pass to review again.

    No filesystem census, age policy, branch removal or broad Git pruning.
    One fail-closed PR hold applies: an open PR on the tree's branch or HEAD, or
    unreadable PR state, keeps the tree (GH#36851). A generation without owner
    proof (never-owned, or unadmitted runs) is retired only on the registry's
    finished-PR evidence (`finished_candidate`, GH#41980): every PR of the tree
    MERGED or CLOSED and work preserved archive-first; any other state holds.
    A never-bound generation past its liveness grace with nothing to lose is
    closed on its own facts first (`never_bound.close_never_bound`, GH#42309), counted as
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
        paths = None
        if repository is not None:
            checkout = repository.resolve(strict=True)
            paths = _linked_paths(checkout, repositories)
            common = str(checkout / ".git")
            repositories = {common: repositories[common]}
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
        # Retention above sees the full store, even on repository-local passes.
        if paths is not None:
            selected = [row for row in selected if row["path"] in paths]
        # Held rows wait outside the rotation until their re-check (GH#42174).
        selected, report["hold_deferred"] = holds.partition(
            selected, lambda row: row["generation_id"] in journaled)
        # Reclaim one interrupted native removal before the rotation (GH#37326).
        selected = resume_first(selected, journaled.__contains__)

        def examine(row: dict) -> tuple[dict, str]:
            generation, path = identifier(row["generation_id"]), Path(row["path"])
            try:
                reason = persistent_agent_hold(
                    store, config, generation, path, scope.buzz_base,
                ) or _pull_request_hold(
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
            result["path"] = str(path)
            return result, kind

        def settle(row: dict, result: dict, kind: str) -> None:
            report[kind] += 1
            report["archive_failed"] += bool(result.get("archive_failure", False))
            # A terminal reconciliation released its admission: never back it off.
            quarantine.record(row["generation_id"], result,
                              kind != "reconciled" and resume_failed(row, result))
            holds.schedule(row, result, kind)
            report["results"].append(result)

        # Review every ready row, then retire the queue in order (an interrupted
        # removal first): one slow retirement no longer ends the review (GH#42463).
        cursor = _Cursor(store)
        steps = PassSteps(cursor.advance, examine, settle, cursor.flush)
        review_then_retire(selected[:limit], deadline, steps, report)
        quarantine.save(report)
        holds.finish(report, admitted)
        report_unverified_reconciliations(report)
    return report
