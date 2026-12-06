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

from .branch import derive
from .delivered import MERGED_ATTEMPT, UNPUSHED, delivered, merged_attempt
from .host import git, locked, metadata_directory, nothing_to_lose, run
from .owners import OwnerCheck
from .review import AGED, IDLE_REASONS, aged, aged_owner, idle_shape, unfinished

__all__ = ["derives_references", "evidence", "prefetch", "references", "repository"]

# Labels whose local state is preserved by the archive stage rather than refused:
# finished work (including an attempt whose own pull request merged while its
# issue stays open), and an aged tree whose quiet period stands in for its reference.
PRESERVED = ("work-finished", MERGED_ATTEMPT, AGED.reason)
OPEN_ISSUE = re.compile(r"issue-\d{1,8}-open")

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
    ``finished`` is recorded only for ``work-finished`` or ``aged-idle`` work once
    every registered owner has ended, so local state found after that point is
    preservable (``decision.classify``), never a live writer's work in progress.
    An idle review tree's PR is still open, so its local state is never archive.
    """
    reason = owner(path)
    if reason is not None:
        return reason
    verdict["finished"] = label in PRESERVED
    clean, detail = nothing_to_lose(path, timeout=timeout)
    return None if clean else detail


def _delivery(path: Path, verdict: dict, cache: dict, timeout: int,
              reason: str | None) -> str | None:
    """Name the delivery proof that clears unpushed finished work (GH#41421).

    Only finished, owner-free, otherwise clean work qualifies; with no proof the
    unpushed reason stands, so the tree keeps the archive-first path.
    """
    if not (verdict["finished"] and reason and reason.startswith(UNPUSHED)):
        return None
    return delivered(path, verdict["repository"], cache, timeout=timeout)


def _attempt_merged(path: Path, found: list[tuple[str, int]], reason: str | None,
                    verdict: dict, cache: dict, timeout: int) -> bool:
    """Clear an open-issue refusal when this tree's own pull request merged (GH#41729).

    An open issue is future work, which a redispatch does in a fresh tree. Only
    issue references qualify, each read as open or closed; a pull request
    reference, or an issue whose state is unreadable, keeps today's refusal. The
    branch lookup is cached per pass, and the owner and nothing-to-lose checks
    still run afterwards, so the registry is still read only for finished work.
    """
    if not (reason and OPEN_ISSUE.fullmatch(reason) and found):
        return False
    query = Query(verdict["repository"], cache, timeout)
    for kind, number in found:
        if kind != "gh":
            return False
        done, detail = reference_finished(kind, number, query)
        if not done and detail != f"issue-{number}-open":
            return False
    return merged_attempt(path, query.slug, cache, timeout=timeout)


def derives_references(path: Path, slug: str) -> bool:
    """Report whether a nameless worktree may take references from its branch.

    The unreferenced idle shape is judged by idleness alone and keeps doing so.
    """
    shape = idle_shape(path.name, slug)
    return not references(path.name) and not (shape and shape[0].kind is None)

def evidence(path: Path, owner: OwnerCheck | None, cache: dict,
             *, timeout: int = 60) -> dict:
    """Decide one worktree, reporting the first missing proof as the reason.

    ``finished`` reports that the work is finished and no registered owner is
    alive, independently of whether removal would lose local state. Unpushed
    commits of finished work authorize removal only with a delivery proof
    (``reclaim.delivered``), reported as the reason.

    A refusal that came from reference state (unknown, open or unresolved) is
    replaced by ``aged-idle`` once the tree has been quiet for
    ``review.AGED_IDLE_SECONDS`` (GH#41686). A recorded repository marks that
    point: preconditions and ``repository-unknown`` never reach it, and the owner
    and nothing-to-lose checks still run after it. An aged idle-shape label
    (``review.IDLE_REASONS``) becomes ``aged-idle`` too, so its local state is
    archived and removal re-checks 30 days quiet. ``aged`` in the verdict makes
    judgement and removal accept a never-enrolled owner (``review.aged_owner``);
    every other owner reason still refuses.

    A younger tree refused only because its issue is open becomes
    ``merged-attempt`` when its own pull request merged at exactly HEAD
    (``delivered.merged_attempt``, GH#41729); every later check still applies.
    """
    verdict: dict = {"path": str(path), "authorized": False, "reason": "unevaluated",
                     "finished": False}
    found = references(path.name)
    finished = "work-finished"
    reason = _preconditions(path, owner)
    if reason is None:
        reason = _identity(path, found, verdict, timeout)
    if reason == "reference-unknown" and not found:
        found, reason = derive(path, verdict["repository"], cache, timeout)
        verdict["references"] = [f"{kind}{number}" for kind, number in found]
    if reason is None:
        query = Query(verdict["repository"], cache, timeout)
        reason, finished = unfinished(
            path, found, query.slug, partial(reference_finished, query=query))
    verdict["aged"] = "repository" in verdict and aged(path)
    if verdict["aged"] and (reason is not None or finished in IDLE_REASONS):
        reason, finished = None, AGED.reason
    # A missing owner observation is a precondition refusal, never an open issue.
    if _attempt_merged(path, found, reason, verdict, cache, timeout):
        reason, finished = None, MERGED_ATTEMPT
    if reason is None and owner is not None:
        check = aged_owner(owner) if verdict["aged"] else owner
        reason = _unsafe_to_remove(path, check, verdict, timeout, finished)
        proof = _delivery(path, verdict, cache, timeout, reason)
        if proof is not None:
            reason, finished = None, proof
    verdict["authorized"] = reason is None
    verdict["reason"] = reason or finished
    return verdict
