# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Archive-first retirement of never-owned enrolled generations.

A never-owned tree is enrolled, has zero bound runs and no `created-worktree`
receipt, so it cannot prove its owners ended. `reclaim_unowned` authorizes it on
checked evidence (``reclaim.unowned``, GH#38405); `retire_enrolled_only` is the
legacy operator-confirmed path (GH#36516), removed with the legacy cleanup path.
Both reuse the cleanup executor (archive, verify, private move, native removal)
and keep the branch.
"""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
import subprocess  # nosec B404 # exception types only; Git execution is audited in retirement.py
import time
from typing import Literal, TypedDict
from uuid import UUID, uuid5

from .admission import AdmissionRegistry, wait_out_contention
from .archive_path import create_archive_root, validate_archive_path
from .cleanup import _candidate, finished_candidate
from .cleanup_failure import failure_details, failure_result
from .cleanup_plan import enrolled_only_event_id
from .cleanup_policy import pull_request_hold
from .cleanup_scope import CleanupScope, repositories as load_repositories
from .enrollment import GenerationEnrollment, _git_directory
from .finished_pull_requests import LOOKUP_TIMEOUT, pull_request_state, registry_prs
from .reclaim.evidence import references
from .reclaim.host import locked, metadata_directory
from .reclaim.trash import RESERVED_NAMES
from .reclaim.unowned import authorize as authorize_unowned, unowned_authorized
from .persistent_agent import is_persistent_agent_worktree
from .pull_requests import OpenPullRequestCache
from .retirement import _event, _git
from .retirement_containers import container_name
from .storage import LifecycleRegistry

__all__ = ["adopt_backlog", "reclaim_unowned", "retire_enrolled_only"]


def _never_owned(
    store: LifecycleRegistry, config: Path, root: Path, path: Path,
) -> tuple[str, dict[str, tuple[str, str]], dict[str, object]]:
    """Shared never-owned eligibility; a ``status`` in the result means ineligible.

    Eligible: enrolled, zero bound runs, no `created-worktree` receipt, and the
    tree's repository in the explicit maintenance scope.
    """
    if not root.is_absolute() or root.resolve() != root:
        raise ValueError("canonical-archive-root-required")
    repositories = load_repositories(config, explicit=True)
    generation = GenerationEnrollment(store).inspect_retirement(path)
    with store.connection() as connection:
        admission = connection.execute(
            "SELECT state FROM generation_admissions WHERE generation_id=?",
            (generation,),
        ).fetchone()
        owned = connection.execute(
            "SELECT 1 FROM bindings WHERE generation_id=?", (generation,),
        ).fetchone() or _event(store, str(uuid5(UUID(generation), "created-worktree")))
    result: dict[str, object] = {
        "generation_id": generation, "cleanup_authorized": False,
        "admission": admission["state"] if admission else "absent",
    }
    if admission is None or owned:
        return generation, repositories, dict(result, status="not-enrolled-only")
    common = _git("-C", str(path), "rev-parse", "--path-format=absolute",
                  "--git-common-dir")
    if common not in repositories:
        return generation, repositories, dict(result, status="outside-maintenance-scope")
    return generation, repositories, result


def _prepare_archive_root(root: Path, path: Path) -> None:
    if root.is_relative_to(path) or root.is_relative_to(_git_directory(path)):
        raise ValueError("archive-output-must-be-outside-worktree")
    create_archive_root(root)
    validate_archive_path(root)


def retire_enrolled_only(
    store: LifecycleRegistry, config: Path, root: Path, path: Path, confirm: bool,
) -> dict[str, object]:
    """Legacy operator-confirmed retirement; `reclaim_unowned` replaces it.

    Without `confirm` this only previews. Confirmation closes admission and
    records `operator_confirmed` evidence atomically, then retires.
    """
    generation, repositories, result = _never_owned(store, config, root, path)
    if "status" in result:
        return result
    if not confirm:
        return dict(result, status="enrolled-only-preview", confirm_required=True)
    _prepare_archive_root(root, path)
    AdmissionRegistry(store).authorize_enrolled_only(
        enrolled_only_event_id(generation), generation,
    )
    return _candidate(store, repositories, root, generation, path)


def reclaim_unowned(
    store: LifecycleRegistry, config: Path, root: Path, path: Path,
) -> dict[str, object]:
    """Evidence-backed retirement: no operator confirmation (GH#38405).

    Reclaim checks that no run was ever bound, no creation receipt exists, and
    clean, remote-contained Git state has an unchanged evidence fingerprint. It
    journals the facts with admission closure, then retires. Any refused fact
    keeps the tree, reported as ``reclaim-refused`` with the reason. A never-owned
    tree has no recorded runs; unregistered writers are not inferred from process
    cwd (GH#41439), and the archive snapshot comparison retains a changed tree.
    """
    generation, repositories, result = _never_owned(store, config, root, path)
    if "status" in result:
        return result
    _prepare_archive_root(root, path)
    found = [f"{kind}{number}" for kind, number in references(path.name)]
    refusal = authorize_unowned(store, path, generation, found)
    if refusal is not None:
        return _refused(store, generation, result, refusal)
    return _candidate(store, repositories, root, generation, path)


def _refused(
    store: LifecycleRegistry, generation: str, result: dict[str, object], reason: str,
) -> dict[str, object]:
    """Report a refusal, naming an authorization an earlier check left standing.

    A first check leaves admission open on refusal. A replay refusing after an
    earlier check authorized and closed admission (for example a crash before
    the retirement plan, then an edit) cannot undo it: admission never reopens,
    and the first event is never rewritten. That generation stays authorized,
    so a cleanup pass still retires it archive-first, preserving the edit; the
    flag says so instead of implying the tree is kept (GH#38417).
    """
    refused = dict(result, status="reclaim-refused", reason=reason)
    if unowned_authorized(store, generation):
        refused["standing_authorization"] = True
    return refused


def _adoptable(store: LifecycleRegistry, path: Path) -> str | None:
    """Name why a backlog entry is not adoptable, or None for an unenrolled tree.

    ``already-enrolled`` is not a refusal: the registry cleanup pass owns it.
    """
    if path.is_symlink() or not path.is_dir() or path.name in RESERVED_NAMES:
        return "not-a-candidate"
    if container_name(path.name):
        return "retirement-container"
    if metadata_directory(path) is None:
        return "not-a-linked-worktree"
    if locked(path):
        return "worktree-locked"
    return _enrollment_hold(store, path)


def _marker_only(store: LifecycleRegistry, path: Path) -> bool:
    """True when no admission row names this path: the marker is all that exists."""
    with store.connection() as connection:
        return connection.execute(
            "SELECT 1 FROM generation_admissions WHERE path=?", (str(path),),
        ).fetchone() is None


def _enrollment_hold(store: LifecycleRegistry, path: Path) -> str | None:
    """Only an explicit not-enrolled observation permits adoption."""
    try:
        GenerationEnrollment(store).inspect_retirement(path)
    except ValueError as error:
        if str(error) == "not-enrolled":
            return None
        if str(error) == "generation-not-open" and _marker_only(store, path):
            # An interrupted enrollment published its marker but never opened the
            # generation. `resolve(create=True)` re-validates the marker (foreign
            # or damaged ones refuse) and resumes, after the PR checks.
            return None
        return str(error)
    except (OSError, subprocess.SubprocessError):
        return "enrollment-unreadable"
    return "already-enrolled"


def _pre_enrollment_hold(scope: CleanupScope, path: Path) -> str | None:
    """Name a hold that applies before the tree is enrolled, or None.

    Persistent Buzz homes belong to Buzz maintenance (GH#42082), and an archive
    root inside the tree or its Git directory could not preserve the tree.
    """
    if is_persistent_agent_worktree(path, scope.config):
        return "persistent-agent-worktree"
    if scope.root.is_relative_to(path) or scope.root.is_relative_to(_git_directory(path)):
        return "archive-output-must-be-outside-worktree"
    return None


def _adopt_one(
    store: LifecycleRegistry, scope: CleanupScope, path: Path,
    cache: dict, open_prs: OpenPullRequestCache,
) -> dict[str, object]:
    """Enroll one unenrolled tree whose PRs are finished, then retire it archive-first.

    The PR lookup runs before enrollment, so a tree whose work is not finished
    is never touched. Enrollment only registers the tree; admission closes (and
    retirement archives first) through `finished_candidate`, where a session
    that admits first wins deterministically (closure refuses a bound run).
    """
    common = _git("-C", str(path), "rev-parse", "--path-format=absolute",
                  "--git-common-dir")
    if common not in scope.repositories:
        return {"status": "outside-maintenance-scope"}
    slug = scope.repositories[common][0]
    hold = _pre_enrollment_hold(scope, path) or open_prs.hold_reason(path, slug)
    if hold is not None:
        return {"status": "held", "reason": hold}
    state, numbers = pull_request_state(registry_prs(path, slug, cache, LOOKUP_TIMEOUT))
    reason = pull_request_hold(state)
    if reason is not None:
        return {"status": "held", "reason": reason, "pull_request": state}
    enrollment = GenerationEnrollment(store)
    generation = wait_out_contention(lambda: enrollment.resolve(path, create=True))
    result = finished_candidate(store, scope, generation, path, cache)
    return dict(result, adopted=True, pull_requests=numbers)


@dataclass(frozen=True)
class AdoptionLimits:
    limit: int = 25
    budget_seconds: float = 120


class AdoptionReport(TypedDict):
    status: str
    examined: int
    adopted: int
    retired: int
    held: int
    failed: int
    skipped: int
    results: list[dict[str, object]]
    cleanup_authorized: bool


_ADOPTION_COUNTER: dict[str, Literal["retired", "failed", "held"]] = {
    "retired": "retired", "unavailable": "failed",
}
_DEFAULT_ADOPTION_LIMITS = AdoptionLimits()


def _failed_entry(path: Path, error: Exception) -> dict[str, object]:
    """Report one failed entry with its cause instead of a bare failure."""
    failed = failure_result("", failure_details(error))
    failed.pop("_counter", None)
    failed["path"] = str(path)
    return failed


def _read_position(position: Path) -> str:
    try:
        # Remove only the newline `_save_position` adds; names may end in spaces.
        return position.read_text().removesuffix("\n")
    except OSError:
        return ""


def _save_position(position: Path, last: str, exhausted: bool) -> None:
    """Resume after the last entry handled; a full traversal restarts."""
    try:
        if exhausted:
            position.unlink(missing_ok=True)
        else:
            position.write_text(last + "\n")
    except OSError:
        pass


def _adopt_entry(
    store: LifecycleRegistry, scope: CleanupScope, path: Path,
    lookups: tuple[dict, OpenPullRequestCache], report: AdoptionReport,
) -> None:
    """Examine one base-directory entry and record the outcome in ``report``."""
    try:
        skipped = _adoptable(store, path)
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        # An unreadable entry (for example a non-UTF-8 `.git` file) is
        # reported and skipped so the continuation position still advances.
        report["examined"] += 1
        report["failed"] += 1
        report["results"].append(_failed_entry(path, error))
        return
    if skipped is not None:
        report["skipped"] += 1
        return
    report["examined"] += 1
    try:
        result = _adopt_one(store, scope, path, *lookups)
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        result = _failed_entry(path, error)
    # Any status other than a retirement or an error keeps the tree: held.
    report["adopted"] += bool(result.get("adopted"))
    report[_ADOPTION_COUNTER.get(str(result.get("status")), "held")] += 1
    result["path"] = str(path)
    report["results"].append(result)


def adopt_backlog(
    store: LifecycleRegistry, config: Path, root: Path, base_dir: Path,
    limits: AdoptionLimits = _DEFAULT_ADOPTION_LIMITS,
) -> AdoptionReport:
    """One bounded, idempotent adoption of the unenrolled in-scope backlog (GH#41980).

    Each unenrolled linked tree under ``base_dir`` whose repository is in the
    maintenance scope and whose PRs are all MERGED or CLOSED is enrolled and
    retired archive-first, keeping its branch; anything else is left untouched.
    Enrolled, locked, symlinked and out-of-scope entries are skipped, so a rerun
    after the backlog retired is a no-op. ``limit`` bounds the trees examined
    (PR lookups) and ``budget_seconds`` the whole pass; leftovers wait for the
    next run. An unreadable PR lookup holds, never retires.
    """
    if not 1 <= limits.limit <= 1000 or not 0 < limits.budget_seconds <= 900:
        raise ValueError("invalid-cleanup-budget")
    if not root.is_absolute() or root.resolve() != root or not base_dir.is_absolute():
        raise ValueError("canonical-archive-root-required")
    scope = CleanupScope(load_repositories(config), root, config)
    create_archive_root(root)
    validate_archive_path(root)
    deadline = time.monotonic() + limits.budget_seconds
    lookups: tuple[dict, OpenPullRequestCache] = ({}, OpenPullRequestCache())
    report: AdoptionReport = {
        "status": "adopt-backlog", "examined": 0, "adopted": 0, "retired": 0,
        "held": 0, "failed": 0, "skipped": 0, "results": [],
        "cleanup_authorized": False,
    }
    position = store.directory / "adopt-position"
    after = _read_position(position)
    last = after
    exhausted = True
    for path in (entry for entry in sorted(base_dir.iterdir()) if entry.name > after):
        if time.monotonic() >= deadline or report["examined"] >= limits.limit:
            exhausted = False
            break
        last = path.name
        _adopt_entry(store, scope, path, lookups, report)
    # Resume after the last entry handled so held trees cannot starve later ones.
    _save_position(position, last, exhausted)
    return report
