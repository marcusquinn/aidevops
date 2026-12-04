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

from .host import git, run

__all__ = ["derive", "prefetch_branch"]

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


def _lookup(path: Path, slug: str, cache: dict,
            timeout: int) -> tuple[list[dict], str | None]:
    """The branch's pull requests, or the reason none can be used."""
    branch = _branch(path, timeout)
    prs = _head_prs(branch, slug, cache, timeout) if branch else []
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
    found = [("pr", pr["number"]) for pr in prs]
    for pr in prs:
        cache[("pr", pr["number"], slug)] = (
            pr["state"] == "MERGED", f"pr-{pr['number']}-{pr['state'].lower()}")
    unmerged = any(pr["state"] != "MERGED" for pr in prs)
    if reason is None and not unmerged and not _contains_head(path, prs, timeout):
        reason = "head-ahead-of-merged-pr"
    return found, reason
