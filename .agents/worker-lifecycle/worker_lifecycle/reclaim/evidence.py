# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Evidence for reclaiming a finished worktree; every unreadable signal refuses.

This supplies none of the six proofs ``worker_lifecycle.cleanup_policy`` requires
and reports no cleanup authorization. It answers one narrower question: has this
worktree's work finished, and would removing it lose anything? Because removal is
archive-free, each check here fails closed.
"""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass
from functools import partial
import json
from pathlib import Path
import re

from .host import git, locked, metadata_directory, nothing_to_lose, run
from .owners import OwnerCheck
from .review import idle_shape, unfinished

__all__ = ["derives_references", "evidence", "prefetch", "prefetch_branch", "references",
           "repository"]

# Non-consuming boundaries: adjacent references such as repo-gh42-pr9001 must both
# be found, because one closed reference must never authorize removal while the
# other is still open.
REFERENCE = re.compile(r"(?<![a-z0-9])(gh|pr)(\d{1,8})(?![0-9])")
# Only GitHub origins are supported: a hostless slug would query an unrelated
# repository of the same name on GitHub.
REMOTE_SLUG = re.compile(
    r"^(?:git@github\.com:|ssh://git@github\.com/|git://github\.com/"
    r"|https?://(?:[^@/]+@)?github\.com/)([^/]+/[^/]+?)(?:\.git)?/?$",
)


def references(name: str) -> list[tuple[str, int]]:
    """Extract every issue and pull request number encoded in a worktree name."""
    found: list[tuple[str, int]] = []
    for kind, number in REFERENCE.findall(name.lower()):
        entry = (kind, int(number))
        if entry not in found:
            found.append(entry)
    return found


def repository(path: Path, *, timeout: int = 60) -> str | None:
    status, url = git(path, "remote", "get-url", "origin", timeout=timeout)
    match = REMOTE_SLUG.search(url.strip()) if status == 0 and url else None
    return match.group(1) if match else None


@dataclass(frozen=True)
class Query:
    """Where to ask whether a reference has finished, and what was already asked."""

    slug: str
    cache: dict
    timeout: int = 60


def reference_finished(kind: str, number: int, query: Query) -> tuple[bool, str]:
    """Report whether one reference is finished: an issue closed, or a merge.

    A pull request closed without merging is not finished work, so only MERGED
    authorizes removal.
    """
    key = (kind, number, query.slug)
    if key not in query.cache:
        noun, done = ("issue", "CLOSED") if kind == "gh" else ("pr", "MERGED")
        # Qualify the host: a bare slug follows GH_HOST, so an enterprise item with
        # the same slug and number could answer for the github.com one.
        status, output = run(
            ["gh", noun, "view", str(number), "--repo", f"github.com/{query.slug}",
             "--json", "state"],
            timeout=query.timeout,
        )
        state = json.loads(output).get("state") if status == 0 and output else None
        query.cache[key] = (state == done, f"{noun}-{number}-{str(state).lower()}")
    return query.cache[key]


BATCH_SIZE = 20


def _batch_query(items: list[tuple[str, int]]) -> str:
    """Build the batch query; the owner and name stay variables, never query text.

    Aliases interpolate safely because REFERENCE yields only digits, but a slug can
    carry a quote, and a slug parsed as query syntax is an injection.
    """
    fields = " ".join(
        f"{'g' if kind == 'gh' else 'p'}{number}: "
        f"{'issue' if kind == 'gh' else 'pullRequest'}(number: {number}) {{ state }}"
        for kind, number in items)
    return ("query($owner: String!, $name: String!) "
            f"{{ repository(owner: $owner, name: $name) {{ {fields} }} }}")


def _fill_batch(slug: str, items: list[tuple[str, int]], cache: dict, timeout: int) -> None:
    """Resolve one batch into the cache; absent aliases stay for the fallback.

    A batch naming a nonexistent number exits non-zero yet still returns the
    resolved aliases, so stdout is parsed regardless of the exit status.
    """
    owner, name = slug.split("/", 1)
    _, output = run(["gh", "api", "graphql", "--hostname", "github.com",
                     "-f", f"owner={owner}", "-f", f"name={name}",
                     "-f", f"query={_batch_query(items)}"], timeout=timeout)
    try:
        data = ((json.loads(output) or {}).get("data") or {}).get("repository") or {}
    except (ValueError, AttributeError):
        return
    for kind, number in items:
        node = data.get(f"{'g' if kind == 'gh' else 'p'}{number}")
        state = node.get("state") if isinstance(node, dict) else None
        if not isinstance(state, str):
            continue
        noun, done = ("issue", "CLOSED") if kind == "gh" else ("pr", "MERGED")
        cache[(kind, number, slug)] = (state == done, f"{noun}-{number}-{state.lower()}")


def _uncapped() -> float:
    """Stand in for a caller that tracks no budget, so ``cap`` alone bounds a batch."""
    return float("inf")


def prefetch(wanted: dict[str, list[tuple[str, int]]], cache: dict,
             *, remaining: Callable[[], float] = _uncapped, cap: int = 60) -> None:
    """Fill the cache ``reference_finished`` reads, one query per 20 references.

    ``remaining`` reports the caller's live budget, which batches share with the
    git and reference calls: a stalled batch returns empty instead of raising, so
    a per-batch timeout would let one slow repository spend the whole pass share.
    Any failure leaves the key absent, so judgement degrades to per-reference
    queries, and a reference still unresolved refuses rather than authorizing.
    """
    for slug, items in wanted.items():
        pending = [item for item in dict.fromkeys(items)
                   if (item[0], item[1], slug) not in cache]
        for start in range(0, len(pending), BATCH_SIZE):
            budget = int(min(remaining(), cap))
            if budget < 1:
                return
            _fill_batch(slug, pending[start:start + BATCH_SIZE], cache, budget)


def _preconditions(path: Path, owner: OwnerCheck | None) -> str | None:
    """Name the first missing precondition for judging this path at all."""
    failures = (
        (owner is None, "owner-observation-unavailable"),
        (path.is_symlink(), "symlinked-path"),
        (metadata_directory(path) is None, "not-a-linked-worktree"),
        (locked(path), "worktree-locked"),
    )
    return next((reason for failed, reason in failures if failed), None)


def _identity(path: Path, found: list[tuple[str, int]], verdict: dict,
              timeout: int) -> str | None:
    """Record the repository and references a decision needs, naming what is absent."""
    slug = repository(path, timeout=timeout)
    if slug is None:
        return "repository-unknown"
    verdict["repository"] = slug
    verdict["references"] = [f"{kind}{number}" for kind, number in found]
    shape = idle_shape(path.name, slug)
    return None if found or (shape and shape[0].kind is None) else "reference-unknown"


def _unsafe_to_remove(path: Path, owner: OwnerCheck, verdict: dict,
                      timeout: int, label: str) -> str | None:
    """Name what removal would disturb or discard, or nothing when it is safe.

    Runs only for finished candidates, so the registry is read after GitHub.
    ``finished`` is recorded only for ``work-finished`` work once every registered
    owner has ended, so local state found after that point is preservable
    (``decision.classify``), never a live writer's work in progress. An idle
    review tree's PR is still open, so its local state is never archive.
    """
    reason = owner(path)
    if reason is not None:
        return reason
    verdict["finished"] = label == "work-finished"
    clean, detail = nothing_to_lose(path, timeout=timeout)
    return None if clean else detail


DEFAULT_BRANCHES = frozenset({"main", "master", "develop"})
HEAD_LIMIT = 100


def derives_references(path: Path, slug: str) -> bool:
    """Report whether a nameless worktree may take references from its branch.

    The unreferenced idle shape is judged by idleness alone and keeps doing so.
    """
    shape = idle_shape(path.name, slug)
    return not references(path.name) and not (shape and shape[0].kind is None)


def _branch(path: Path, timeout: int) -> str | None:
    """The checked-out branch; detached HEAD and default branches give none."""
    status, name = git(path, "symbolic-ref", "--short", "HEAD", timeout=timeout)
    name = name.strip()
    return name if status == 0 and name and name.lower() not in DEFAULT_BRANCHES else None


def _head_prs(branch: str, query: Query) -> list[dict] | None:
    """Pull requests whose head is ``branch``, cached; None when unreadable."""
    key = ("head", branch, query.slug)
    if key not in query.cache:
        status, output = run(
            ["gh", "pr", "list", "--repo", f"github.com/{query.slug}", "--head", branch,
             "--state", "all", "--limit", str(HEAD_LIMIT),
             "--json", "number,state,headRefOid"], timeout=query.timeout)
        try:
            prs = json.loads(output) if status == 0 and output else None
        except ValueError:
            prs = None
        valid = isinstance(prs, list) and len(prs) < HEAD_LIMIT and all(
            isinstance(pr, dict) and isinstance(pr.get("number"), int)
            and isinstance(pr.get("state"), str) for pr in prs)
        query.cache[key] = prs if valid else None
    return query.cache[key]


def prefetch_branch(path: Path, slug: str, cache: dict, *, timeout: int = 60) -> None:
    """Warm the branch lookup so judgement stays within the pass call budget."""
    branch = _branch(path, timeout)
    if branch is not None:
        _head_prs(branch, Query(slug, cache, timeout))


def _contains_head(path: Path, prs: list[dict], timeout: int) -> bool:
    """True when the worktree HEAD is within a merged head; later commits are not."""
    for pr in prs:
        oid = pr.get("headRefOid")
        if isinstance(oid, str) and re.fullmatch(r"[0-9a-f]{40,64}", oid):
            status, _ = git(path, "merge-base", "--is-ancestor", "HEAD", oid, timeout=timeout)
            if status == 0:
                return True
    return False


def _branch_references(path: Path, query: Query,
                       timeout: int) -> tuple[list[tuple[str, int]], str | None]:
    """Derive references from the branch's pull requests, or name why none count.

    #aidevops:trust-boundary -- this widens what authorizes archive-free removal.
    Every pull request for the head must be MERGED, and one must contain HEAD.
    """
    branch = _branch(path, timeout)
    if branch is None:
        return [], "reference-unknown"
    prs = _head_prs(branch, query)
    if prs is None:
        return [], "reference-lookup-unavailable"
    if not prs:
        return [], "reference-unknown"
    found = [("pr", pr["number"]) for pr in prs]
    for pr in prs:
        query.cache[("pr", pr["number"], query.slug)] = (
            pr["state"] == "MERGED", f"pr-{pr['number']}-{pr['state'].lower()}")
    if any(pr["state"] != "MERGED" for pr in prs):
        return found, None  # unfinished() reports the open or closed reference.
    if not _contains_head(path, prs, timeout):
        return found, "head-ahead-of-merged-pr"
    return found, None


def evidence(path: Path, owner: OwnerCheck | None, cache: dict,
             *, timeout: int = 60) -> dict:
    """Decide one worktree, reporting the first missing proof as the reason.

    ``finished`` reports that the work is finished and no registered owner is
    alive, independently of whether removal would lose local state.
    """
    verdict: dict = {"path": str(path), "authorized": False, "reason": "unevaluated",
                     "finished": False}
    found = references(path.name)
    finished = "work-finished"
    reason = _preconditions(path, owner)
    if reason is None:
        reason = _identity(path, found, verdict, timeout)
    if reason == "reference-unknown" and not found:
        found, reason = _branch_references(
            path, Query(verdict["repository"], cache, timeout), timeout)
        verdict["references"] = [f"{kind}{number}" for kind, number in found]
    if reason is None:
        query = Query(verdict["repository"], cache, timeout)
        reason, finished = unfinished(
            path, found, query.slug, partial(reference_finished, query=query))
    if reason is None and owner is not None:
        reason = _unsafe_to_remove(path, owner, verdict, timeout, finished)
    verdict["authorized"] = reason is None
    verdict["reason"] = reason or finished
    return verdict
