"""Report-only cleanup decisions; no evidence collection or execution authority."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Literal

PullRequestState = Literal["merged", "closed", "open", "none", "unknown"]
# Finished means the PR can no longer take this tree's work; it says nothing
# about preserving that work, which `preservation` decides separately.
FINISHED_PULL_REQUESTS: tuple[PullRequestState, ...] = ("merged", "closed")


@dataclass(frozen=True)
class CleanupEvidence:
    """Required assertions from verified evidence collectors, not user flags.

    A path match or ended PID cannot establish generation, admission, coverage,
    or writer quiescence. The registry's PR-finished collector
    (``finished_pull_requests.finished_evidence``) is the production source of these proofs.
    Defaults deliberately describe insufficient evidence.

    ``pull_request`` is the state of every pull request whose head is the tree's
    branch or commit: ``merged`` (all merged), ``closed`` (all finished, at least
    one closed unmerged), ``open`` (any open), ``none`` (the lookup succeeded and
    found none) or ``unknown`` (the lookup failed or was malformed).
    """

    generation_verified: bool = False
    admission_closed: bool = False
    ownership_complete: bool = False
    writers_quiescent: bool = False
    run_states: tuple[Literal["alive", "ended", "unknown"], ...] = ()
    inventory_complete: bool = False
    preservation: Literal["required", "verified", "unknown"] = "unknown"
    pull_request: PullRequestState = "unknown"


@dataclass(frozen=True)
class CleanupDecision:
    action: Literal["hold", "archive-candidate", "remove-candidate"]
    reason: str

    @property
    def cleanup_authorized(self) -> Literal[False]:
        """A planning result must never act as an executor capability."""
        return False


def pull_request_hold(state: PullRequestState) -> str | None:
    """Name why a PR state keeps a tree, or None once the PR is finished."""
    if state in FINISHED_PULL_REQUESTS:
        return None
    return {
        "open": "pull-request-open",
        "none": "pull-request-not-found",
    }.get(state, "pull-request-state-unknown")


def decide_cleanup(evidence: CleanupEvidence) -> CleanupDecision:
    """Apply one launcher-independent policy without reading or modifying state."""
    requirements = (
        (evidence.generation_verified, "generation-unverified"),
        (evidence.admission_closed, "admission-not-closed"),
        (evidence.ownership_complete, "ownership-incomplete"),
        (bool(evidence.run_states) and all(state == "ended" for state in evidence.run_states), "runs-not-confirmed-ended"),
        (evidence.writers_quiescent, "writers-not-quiescent"),
        (evidence.inventory_complete, "inventory-incomplete"),
    )
    for satisfied, reason in requirements:
        if satisfied is not True:
            return CleanupDecision("hold", reason)
    pending = pull_request_hold(evidence.pull_request)
    if pending is not None:
        return CleanupDecision("hold", pending)
    if evidence.preservation == "required":
        return CleanupDecision("archive-candidate", "local-results-require-preservation")
    if evidence.preservation == "verified":
        return CleanupDecision("remove-candidate", "results-preserved")
    return CleanupDecision("hold", "preservation-unknown")
