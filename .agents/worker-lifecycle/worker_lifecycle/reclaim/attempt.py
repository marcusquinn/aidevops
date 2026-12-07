# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""A worker tree whose own attempt merged while its issue stays open (GH#41729).

An open issue then means future work, which a redispatch does in a fresh tree,
not unfinished work in this one. ``review._open_reference`` asks for the proof
only for the worker shape whose issue is confirmed open.

#aidevops:trust-boundary -- this widens what authorizes removal, so every
unreadable or ambiguous signal gives no proof and keeps today's refusal.
"""

from __future__ import annotations

from collections.abc import Callable
from pathlib import Path

from . import branch
from .host import Timeout, git, nothing_to_lose

__all__ = ["MERGED_ATTEMPT", "merged_attempt", "merged_attempt_verifier", "proof"]

MERGED_ATTEMPT = "merged-attempt"
MERGED_ATTEMPT_CHANGED = "merged-attempt-changed"
BUDGET_EXHAUSTED = "budget-exhausted"


def merged_attempt(path: Path, slug: str, cache: dict, timeout: Timeout) -> bool:
    """True when the checked-out branch's attempt merged with HEAD as its head.

    Proof needs a named branch (never a detached HEAD or default branch), a
    readable pull request list holding at least one pull request, every one
    MERGED, and one whose recorded head is exactly HEAD. A HEAD that merely
    contains a merged head is not proof: the later commits are new work.
    Anything unreadable gives no proof, and so does a branch switch during the
    lookup: the pull requests read belong to the branch that was queried.
    ``timeout`` is seconds, or a callable read before each command (a live budget).
    """
    name = branch._branch(path, timeout)
    prs = branch._head_prs(name, slug, cache, timeout) if name else None
    if not prs or any(pr["state"] != "MERGED" for pr in prs):
        return False
    status, head = git(path, "rev-parse", "--verify", "HEAD", timeout=timeout)
    head = head.strip()
    if status != 0 or not branch.OBJECT_ID.fullmatch(head):
        return False
    return (branch._branch(path, timeout) == name
            and any(pr.get("headRefOid") == head for pr in prs))


def proof(path: Path, slug: str, cache: dict, timeout: Timeout) -> str | None:
    """Name the merged-attempt proof, or None when there is none."""
    return MERGED_ATTEMPT if merged_attempt(path, slug, cache, timeout) else None


def merged_attempt_verifier(slug: str, remaining: Callable[[], int],
                            ) -> Callable[[Path], tuple[bool, str]]:
    """Removal-time re-check: the attempt still merged at HEAD, and nothing to lose.

    Pull requests are read afresh, never from the pass cache, so one opened since
    judgement blocks removal. Local state is read after the lookup, so an edit
    landing during it refuses; every command is bounded by the live pass budget.
    """
    def budget() -> int:
        # Read before every command, so no command outlives the pass deadline.
        return min(remaining(), 60)

    def verify(path: Path) -> tuple[bool, str]:
        if budget() < 1:
            return False, BUDGET_EXHAUSTED
        if not merged_attempt(path, slug, {}, budget):
            # A spent budget is not a changed proof: the tree is retried next pass.
            return False, BUDGET_EXHAUSTED if budget() < 1 else MERGED_ATTEMPT_CHANGED
        clean, detail = nothing_to_lose(path, remaining=remaining)
        # Success after the deadline would start removal past it.
        return (False, BUDGET_EXHAUSTED) if budget() < 1 else (clean, detail)

    return verify
