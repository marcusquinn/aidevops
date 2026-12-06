# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Proof that finished work's unpublished local commits were already delivered.

#aidevops:trust-boundary -- this widens archive-free removal (GH#41421), so each
proof is exact and every unreadable or ambiguous signal gives no proof, leaving
the tree on the archive-first path.

A squash merge whose branch was then deleted leaves HEAD outside every remote
ref, so ``host.nothing_to_lose`` counts delivered commits as unpushed. Neither
proof applies while a pull request for the checked-out branch is unmerged or the
branch's pull requests are unreadable. Either proof then shows the content is
already published:

* patch-equivalent: no merge commits between the origin default branch and HEAD,
  and either both trees are equal or every commit in that range has an
  equivalent patch upstream (``git cherry`` prints only ``-``).
* merged head: one merged pull request's recorded head is exactly HEAD; GitHub
  keeps that commit at ``refs/pull/<N>/head``. A HEAD that merely contains a
  merged head is not proof, because the later commits would be lost.

The same merged-head evidence also proves a tree's attempt finished while its
issue stays open (``merged_attempt``, GH#41729): a reopened or redispatched issue
is future work, done in a fresh tree, not this tree's unfinished work.
"""

from __future__ import annotations

from collections.abc import Callable
from pathlib import Path

from .branch import OBJECT_ID, _branch, _commit_prs, _detached_head, _head_prs
from .host import git, nothing_to_lose

__all__ = ["DELIVERED", "MERGED_ATTEMPT", "MERGED_HEAD", "PATCH_EQUIVALENT", "UNPUSHED",
           "delivered", "delivered_verifier", "has_unpushed", "merged_attempt",
           "merged_attempt_verifier"]

MERGED_ATTEMPT = "merged-attempt"
MERGED_HEAD = "delivered-merged-head"
PATCH_EQUIVALENT = "delivered-patch-equivalent"
DELIVERED = frozenset({MERGED_HEAD, PATCH_EQUIVALENT})
UNPUSHED = "unpushed-commits-"
BUDGET_EXHAUSTED = "budget-exhausted"
# Used only when the clone records no origin HEAD.
FALLBACK_DEFAULTS = ("origin/main", "origin/master")


def _default_ref(path: Path, timeout: int) -> str | None:
    """The origin default branch's remote-tracking ref, or None when unknown."""
    status, name = git(path, "symbolic-ref", "--short", "refs/remotes/origin/HEAD",
                       timeout=timeout)
    name = name.strip()
    for ref in ((name,) if status == 0 and name else FALLBACK_DEFAULTS):
        found, _ = git(path, "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}",
                       timeout=timeout)
        if found == 0:
            return ref
    return None


def _same_tree(path: Path, base: str, timeout: int) -> bool:
    trees = [git(path, "rev-parse", "--verify", f"{ref}^{{tree}}", timeout=timeout)
             for ref in ("HEAD", base)]
    return all(status == 0 and tree for status, tree in trees) and trees[0] == trees[1]


def _patch_equivalent(path: Path, timeout: int) -> bool:
    """True when HEAD's content is already on the origin default branch."""
    base = _default_ref(path, timeout)
    if base is None:
        return False
    status, merges = git(path, "rev-list", "--merges", "--count", f"{base}..HEAD",
                         timeout=timeout)
    if status != 0 or merges != "0":
        return False
    if _same_tree(path, base, timeout):
        return True
    status, cherry = git(path, "cherry", base, "HEAD", timeout=timeout)
    lines = cherry.splitlines() if status == 0 else []
    return bool(lines) and all(line.startswith("- ") for line in lines)


def _branch_prs(path: Path, slug: str, cache: dict, timeout: int) -> list[dict] | None:
    """The checked-out branch's PRs; [] without a branch; None when unreadable."""
    branch = _branch(path, timeout)
    if branch:
        return _head_prs(branch, slug, cache, timeout)
    head = _detached_head(path, timeout)
    return _commit_prs(head, slug, cache, timeout) if head else []


def _merged_head(path: Path, prs: list[dict], timeout: int) -> bool:
    """True when one (merged) pull request's recorded head is exactly HEAD."""
    status, head = git(path, "rev-parse", "--verify", "HEAD", timeout=timeout)
    if status != 0 or not OBJECT_ID.fullmatch(head):
        return False
    return any(pr.get("headRefOid") == head for pr in prs)


def delivered(path: Path, slug: str, cache: dict, *, timeout: int = 60) -> str | None:
    """Name the proof that HEAD's unpublished commits were delivered, or None."""
    prs = _branch_prs(path, slug, cache, timeout)
    if prs is None or any(pr["state"] != "MERGED" for pr in prs):
        return None
    if _patch_equivalent(path, timeout):
        return PATCH_EQUIVALENT
    return MERGED_HEAD if _merged_head(path, prs, timeout) else None


def merged_attempt(path: Path, slug: str, cache: dict, *, timeout: int = 60) -> bool:
    """Report that this tree's own pull request merged at exactly its HEAD.

    Every pull request for the checked-out branch (or a detached HEAD's commit)
    must be MERGED, and one's recorded head must equal HEAD. A later commit, an
    open or closed-unmerged pull request, no pull request, or an unreadable
    lookup is no proof.
    """
    prs = _branch_prs(path, slug, cache, timeout)
    if not prs or any(pr["state"] != "MERGED" for pr in prs):
        return False
    return _merged_head(path, prs, timeout)


def has_unpushed(path: Path, *, timeout: int = 60) -> bool:
    """Report whether HEAD has commits outside every remote ref (local check)."""
    status, count = git(path, "rev-list", "--count", "HEAD", "--not", "--remotes",
                        timeout=timeout)
    return status == 0 and count.isdigit() and count != "0"


Budget = Callable[[], int]


def _state(path: Path, remaining: Budget) -> tuple[bool, str]:
    """``nothing_to_lose`` bounded by the live pass budget; a spent budget refuses."""
    budget = remaining()
    if budget < 1:
        return False, BUDGET_EXHAUSTED
    return nothing_to_lose(path, timeout=min(budget, 60))


def _fresh_proof(path: Path, slug: str, remaining: Budget) -> str | None:
    """Prove delivery with pull requests read afresh, never from the pass cache."""
    budget = remaining()
    return delivered(path, slug, {}, timeout=min(budget, 60)) if budget >= 1 else None


def _recheck(path: Path, slug: str, remaining: Budget) -> tuple[bool, str]:
    before = _state(path, remaining)
    if before[0] or not before[1].startswith(UNPUSHED):
        return before
    proof = _fresh_proof(path, slug, remaining)
    # Read local state again after the proof: anything that landed refuses.
    after = _state(path, remaining) if proof else before
    if proof is None or after != before:
        return False, after[1]
    return True, proof


def delivered_verifier(slug: str, remaining: Budget) -> Callable[[Path], tuple[bool, str]]:
    """Removal-time re-check: still clean, and any unpushed commits still delivered.

    Pull requests are read afresh, so one opened since judgement still blocks
    removal, and every command is bounded by the live pass budget. The proof's
    GitHub read can take a while, so the local state is read again after it: an
    edit or commit landing during the lookup refuses instead of being force-removed.
    """
    return lambda path: _recheck(path, slug, remaining)


def _attempt_recheck(path: Path, slug: str, remaining: Budget) -> tuple[bool, str]:
    before = _state(path, remaining)
    if not before[0]:
        return before
    budget = remaining()
    if budget < 1:
        return False, BUDGET_EXHAUSTED
    if not merged_attempt(path, slug, {}, timeout=min(budget, 60)):
        return False, f"{MERGED_ATTEMPT}-unproven"
    after = _state(path, remaining)
    return (True, MERGED_ATTEMPT) if after == before else (False, after[1])


def merged_attempt_verifier(slug: str,
                            remaining: Budget) -> Callable[[Path], tuple[bool, str]]:
    """Removal-time re-check for ``MERGED_ATTEMPT``: clean, and still merged at HEAD.

    Pull requests are read afresh, so one opened for the branch since judgement
    blocks removal; local state is read again after the lookup, as in
    ``delivered_verifier``.
    """
    return lambda path: _attempt_recheck(path, slug, remaining)
