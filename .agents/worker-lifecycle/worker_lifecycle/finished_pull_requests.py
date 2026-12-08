"""Read-only registry evidence for retiring worktrees whose PRs have finished."""

from __future__ import annotations

from pathlib import Path
from typing import Literal, TypedDict

from .cleanup_plan import _runs, never_owned_authorized
from .cleanup_policy import FINISHED_PULL_REQUESTS, CleanupEvidence, PullRequestState
from .enrollment import GenerationEnrollment
from .reclaim.branch import _commit_prs, _detached_head, _head_prs
from .reclaim.decision import _preservable
from .reclaim.host import git, nothing_to_lose
from .storage import LifecycleRegistry

LOOKUP_TIMEOUT = 60


class _PullRequestDetail(TypedDict):
    pull_request: PullRequestState
    pull_requests: list[int]


class FinishedDetail(_PullRequestDetail, total=False):
    local_state: str


def pull_request_state(prs: list[dict] | None) -> tuple[PullRequestState, list[int]]:
    """Fold a branch's PRs without treating an unreadable lookup as absence."""
    if prs is None:
        return "unknown", []
    numbers = sorted(pr["number"] for pr in prs)
    states = {pr["state"] for pr in prs}
    state: PullRequestState = "unknown"
    if not prs:
        state = "none"
    elif "OPEN" in states:
        state = "open"
    elif states == {"MERGED"}:
        state = "merged"
    elif states <= {"MERGED", "CLOSED"}:
        state = "closed"
    return state, numbers


def registry_prs(path: Path, slug: str, cache: dict, timeout: int) -> list[dict] | None:
    """PRs for the attached branch of any name, or the detached HEAD's commit.

    Unlike reclaim's `branch_prs`, no default-branch name is excluded: a finished
    PR on an attached ``develop`` tree must not read as ``none``. [] only for an
    unresolvable HEAD; None when a lookup is unreadable.
    """
    status, name = git(path, "symbolic-ref", "--short", "HEAD", timeout=timeout)
    name = name.strip()
    if status == 0 and name:
        return _head_prs(name, slug, cache, timeout)
    head = _detached_head(path, timeout)
    return _commit_prs(head, slug, cache, timeout) if head else []


def _generation_verified(store: LifecycleRegistry, path: Path, generation: str) -> bool:
    try:
        return GenerationEnrollment(store).inspect(path) == generation
    except (ValueError, OSError):
        return False


def finished_evidence(
    store: LifecycleRegistry, path: Path, generation: str, slug: str, cache: dict,
) -> tuple[CleanupEvidence, FinishedDetail]:
    """Collect proof that a PR-bound tree is finished (GH#41980).

    The PR lookup runs first, and local evidence is read only for finished PRs.
    A recorded never-bound authorization stands in for an ended run when there
    are no registered runs. Registered writers are quiescent only with closed
    admission and all runs ended; retirement still verifies the archive snapshot.
    """
    state, numbers = pull_request_state(registry_prs(path, slug, cache, LOOKUP_TIMEOUT))
    detail: FinishedDetail = {"pull_request": state, "pull_requests": numbers}
    if state not in FINISHED_PULL_REQUESTS:
        return CleanupEvidence(pull_request=state), detail
    with store.connection() as connection:
        admission = connection.execute(
            "SELECT state FROM generation_admissions WHERE generation_id=?",
            (generation,),
        ).fetchone()
    rows = _runs(store, generation)
    never_owned = not rows and never_owned_authorized(store, generation)
    run_states: tuple[Literal["alive", "ended", "unknown"], ...]
    if rows:
        run_states = tuple("ended" if row["state"] == "ended" else "alive" for row in rows)
    else:
        run_states = ("ended",) if never_owned else ()
    closed = admission is not None and admission["state"] == "closed"
    clean, local = nothing_to_lose(path, timeout=LOOKUP_TIMEOUT)
    preservation: Literal["required", "verified", "unknown"] = (
        "verified" if clean else "required" if _preservable(local) else "unknown"
    )
    detail["local_state"] = local
    return CleanupEvidence(
        generation_verified=_generation_verified(store, path, generation),
        admission_closed=closed,
        ownership_complete=never_owned or (bool(rows) and all(row["admitted"] for row in rows)),
        writers_quiescent=closed and bool(run_states) and all(s == "ended" for s in run_states),
        run_states=run_states,
        inventory_complete=preservation != "unknown",
        preservation=preservation,
        pull_request=state,
    ), detail
