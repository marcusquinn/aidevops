# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Proof that finished work's unpublished local commits were already delivered.

#aidevops:trust-boundary -- this widens archive-free removal (GH#41421), so each
proof is exact and every unreadable or ambiguous signal gives no proof, leaving
the tree on the archive-first path.

A squash merge whose branch was then deleted leaves HEAD outside every remote
ref, so ``host.nothing_to_lose`` counts delivered commits as unpushed. Either
proof below shows the content is already published:

* patch-equivalent (local, checked first): no merge commits between the origin
  default branch and HEAD, and either both trees are equal or every commit in
  that range has an equivalent patch upstream (``git cherry`` prints only ``-``).
* merged head: every pull request whose head is the checked-out branch is MERGED
  and one recorded head is exactly HEAD; GitHub keeps that commit at
  ``refs/pull/<N>/head``. A HEAD that merely contains a merged head is not
  proof, because the later commits would be lost.
"""

from __future__ import annotations

from collections.abc import Callable
from pathlib import Path

from .branch import OBJECT_ID, _branch, _head_prs
from .host import git, nothing_to_lose

__all__ = ["DELIVERED", "MERGED_HEAD", "PATCH_EQUIVALENT", "UNPUSHED", "delivered",
           "delivered_verifier", "has_unpushed"]

MERGED_HEAD = "delivered-merged-head"
PATCH_EQUIVALENT = "delivered-patch-equivalent"
DELIVERED = frozenset({MERGED_HEAD, PATCH_EQUIVALENT})
UNPUSHED = "unpushed-commits-"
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


def _merged_head(path: Path, slug: str, cache: dict, timeout: int) -> bool:
    """True when every PR for the branch merged and one head is exactly HEAD."""
    branch = _branch(path, timeout)
    prs = _head_prs(branch, slug, cache, timeout) if branch else None
    status, head = git(path, "rev-parse", "--verify", "HEAD", timeout=timeout)
    if not prs or status != 0 or not OBJECT_ID.fullmatch(head):
        return False
    if any(pr["state"] != "MERGED" for pr in prs):
        return False
    return any(pr.get("headRefOid") == head for pr in prs)


def delivered(path: Path, slug: str, cache: dict, *, timeout: int = 60) -> str | None:
    """Name the proof that HEAD's unpublished commits were delivered, or None."""
    if _patch_equivalent(path, timeout):
        return PATCH_EQUIVALENT
    if _merged_head(path, slug, cache, timeout):
        return MERGED_HEAD
    return None


def has_unpushed(path: Path, *, timeout: int = 60) -> bool:
    """Report whether HEAD has commits outside every remote ref (local check)."""
    status, count = git(path, "rev-list", "--count", "HEAD", "--not", "--remotes",
                        timeout=timeout)
    return status == 0 and count.isdigit() and count != "0"


def delivered_verifier(slug: str, cache: dict) -> Callable[[Path], tuple[bool, str]]:
    """Removal-time re-check: still clean, and any unpushed commits still delivered."""

    def verify(path: Path, *, timeout: int = 60) -> tuple[bool, str]:
        clean, detail = nothing_to_lose(path, timeout=timeout)
        if clean or not detail.startswith(UNPUSHED):
            return clean, detail
        proof = delivered(path, slug, cache, timeout=timeout)
        return (True, proof) if proof else (False, detail)

    return verify
