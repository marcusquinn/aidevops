# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""References derived from a worktree's head branch when its name encodes none.

#aidevops:trust-boundary -- this widens what authorizes archive-free removal, so
every unreadable or ambiguous signal refuses with a named reason.
"""

from __future__ import annotations

import json
from pathlib import Path
import re
import time

from collections.abc import Callable

from .host import git, nothing_to_lose, run

__all__ = ["MERGED_ATTEMPT", "derive", "merged_attempt", "merged_attempt_verifier",
           "prefetch_branch"]

# A worker tree whose own attempt merged while its issue stays open (GH#41729).
MERGED_ATTEMPT = "merged-attempt"
MERGED_ATTEMPT_CHANGED = "merged-attempt-changed"
BUDGET_EXHAUSTED = "budget-exhausted"

DEFAULT_BRANCHES = frozenset({"main", "master", "develop"})
HEAD_LIMIT = 100
OBJECT_ID = re.compile(r"[0-9a-f]{40,64}")


def _branch(path: Path, timeout: int) -> str | None:
    """The checked-out branch; detached HEAD and default branches give none."""
    status, name = git(path, "symbolic-ref", "--short", "HEAD", timeout=timeout)
    name = name.strip()
    # The origin's own default branch (for example ``trunk``) is excluded too.
    _, remote = git(path, "symbolic-ref", "--short", "refs/remotes/origin/HEAD",
                    timeout=timeout)
    excluded = DEFAULT_BRANCHES | {remote.strip().removeprefix("origin/").lower()}
    return name if status == 0 and name and name.lower() not in excluded else None


def _valid(prs: object) -> bool:
    return isinstance(prs, list) and len(prs) < HEAD_LIMIT and all(
        isinstance(pr, dict) and isinstance(pr.get("number"), int)
        and isinstance(pr.get("state"), str) for pr in prs)


def _head_prs(branch: str, slug: str, cache: dict, timeout: int) -> list[dict] | None:
    """Pull requests whose head is ``branch``, cached; None when unreadable."""
    key = ("head", branch, slug)
    if key not in cache:
        status, output = run(
            ["gh", "pr", "list", "--repo", f"github.com/{slug}", "--head", branch,
             "--state", "all", "--limit", str(HEAD_LIMIT),
             "--json", "number,state,headRefOid"], timeout=timeout)
        try:
            prs = json.loads(output) if status == 0 and output else None
        except ValueError:
            prs = None
        cache[key] = prs if _valid(prs) else None
    return cache[key]


def _detached_head(path: Path, timeout: int) -> str | None:
    """HEAD's object id when detached (planning-publication trees), else None."""
    status, _ = git(path, "symbolic-ref", "--quiet", "HEAD", timeout=timeout)
    if status == 0:
        return None
    status, head = git(path, "rev-parse", "--verify", "HEAD", timeout=timeout)
    head = head.strip()
    return head if status == 0 and OBJECT_ID.fullmatch(head) else None


def _normalise(pr: object) -> dict | None:
    """Map a REST commit-pulls entry to the ``gh pr list`` shape; None if malformed."""
    if not isinstance(pr, dict) or not isinstance(pr.get("number"), int):
        return None
    head = pr.get("head")
    oid = head.get("sha") if isinstance(head, dict) else None
    if not isinstance(oid, str) or pr.get("state") not in ("open", "closed"):
        return None
    state = ("MERGED" if pr.get("merged_at") else
             "OPEN" if pr["state"] == "open" else "CLOSED")
    return {"number": pr["number"], "state": state, "headRefOid": oid}


def _commit_prs(head: str, slug: str, cache: dict, timeout: int) -> list[dict] | None:
    """Pull requests associated with a commit, cached; None when unreadable."""
    key = ("commit", head, slug)
    if key not in cache:
        status, output = run(
            ["gh", "api", "--hostname", "github.com", "-X", "GET",
             f"repos/{slug}/commits/{head}/pulls",
             "-f", f"per_page={HEAD_LIMIT}"], timeout=timeout)
        try:
            raw = json.loads(output) if status == 0 and output else None
        except ValueError:
            raw = None
        prs = [_normalise(pr) for pr in raw] if isinstance(raw, list) else None
        ok = prs is not None and len(prs) < HEAD_LIMIT and None not in prs
        cache[key] = prs if ok else None
    return cache[key]


def branch_prs(path: Path, slug: str, cache: dict,
               timeout: int) -> list[dict] | None:
    """PRs for the checked-out branch, or for a detached HEAD's commit.

    [] when neither applies; None when the lookup is unreadable.
    """
    branch = _branch(path, timeout)
    if branch:
        return _head_prs(branch, slug, cache, timeout)
    head = _detached_head(path, timeout)
    return _commit_prs(head, slug, cache, timeout) if head else []


def prefetch_branch(path: Path, slug: str, cache: dict, *, timeout: int = 60) -> None:
    """Warm the branch lookup so judgement stays within the pass call budget."""
    started = time.monotonic()
    branch = _branch(path, timeout)
    left = timeout - int(time.monotonic() - started)
    if branch is not None and left >= 1:
        _head_prs(branch, slug, cache, left)


def _contains_head(path: Path, prs: list[dict], timeout: int) -> bool:
    """True when the worktree HEAD is within a merged head; later commits are not."""
    for pr in prs:
        oid = pr.get("headRefOid")
        if isinstance(oid, str) and OBJECT_ID.fullmatch(oid):
            status, _ = git(path, "merge-base", "--is-ancestor", "HEAD", oid,
                            timeout=timeout)
            if status == 0:
                return True
    return False


def merged_attempt(path: Path, slug: str, cache: dict, timeout: int) -> bool:
    """True when the checked-out branch's attempt merged with HEAD as its head.

    An open issue then means future work, which a redispatch does in a fresh
    tree, not unfinished work in this one (GH#41729). Proof needs a named branch
    (never a detached HEAD or default branch), a readable pull request list
    holding at least one pull request, every one MERGED, and one whose recorded
    head is exactly HEAD. A HEAD that merely contains a merged head is not proof:
    the later commits are new work. Anything unreadable gives no proof.
    """
    branch = _branch(path, timeout)
    prs = _head_prs(branch, slug, cache, timeout) if branch else None
    if not prs or any(pr["state"] != "MERGED" for pr in prs):
        return False
    status, head = git(path, "rev-parse", "--verify", "HEAD", timeout=timeout)
    head = head.strip()
    if status != 0 or not OBJECT_ID.fullmatch(head):
        return False
    return any(pr.get("headRefOid") == head for pr in prs)


def merged_attempt_verifier(slug: str, remaining: Callable[[], int],
                            ) -> Callable[[Path], tuple[bool, str]]:
    """Removal-time re-check: the attempt still merged at HEAD, and nothing to lose.

    Pull requests are read afresh, never from the pass cache, so one opened since
    judgement blocks removal. Local state is read after the lookup, so an edit
    landing during it refuses; every command is bounded by the live pass budget.
    """
    def verify(path: Path) -> tuple[bool, str]:
        budget = remaining()
        if budget < 1:
            return False, BUDGET_EXHAUSTED
        if not merged_attempt(path, slug, {}, min(budget, 60)):
            return False, MERGED_ATTEMPT_CHANGED
        budget = remaining()
        if budget < 1:
            return False, BUDGET_EXHAUSTED
        return nothing_to_lose(path, timeout=min(budget, 60))

    return verify


def _lookup(path: Path, slug: str, cache: dict,
            timeout: int) -> tuple[list[dict], str | None]:
    """The branch's pull requests, or the reason none can be used."""
    prs = branch_prs(path, slug, cache, timeout)
    reason = ("reference-lookup-unavailable" if prs is None
              else None if prs else "reference-unknown")
    return prs or [], reason


def derive(path: Path, slug: str, cache: dict,
           timeout: int) -> tuple[list[tuple[str, int]], str | None]:
    """Derive references from the branch's pull requests, or name why none count.

    Every pull request for the head must be MERGED (an open or closed one stays in
    the references so the caller reports it), and one must contain HEAD.
    """
    prs, reason = _lookup(path, slug, cache, timeout)
    # GitHub associated a detached HEAD's commit with these PRs itself, so the
    # ancestry check applies only to branch lookups; the delivery proof still
    # decides whether unpushed commits can be dropped.
    detached = _branch(path, timeout) is None
    found = [("pr", pr["number"]) for pr in prs]
    for pr in prs:
        cache[("pr", pr["number"], slug)] = (
            pr["state"] == "MERGED", f"pr-{pr['number']}-{pr['state'].lower()}")
    unmerged = any(pr["state"] != "MERGED" for pr in prs)
    if (reason is None and not unmerged and not detached
            and not _contains_head(path, prs, timeout)):
        reason = "head-ahead-of-merged-pr"
    return found, reason
