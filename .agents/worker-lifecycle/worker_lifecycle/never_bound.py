# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Unattended closure of never-bound generations by the cleanup pass (GH#42309).

A crash, reboot or refused lease between enrollment and the worker's admission
leaves an open generation that no run will ever bind, so no owner can end it.
The cleanup pass closes it with the `reclaim-unowned` authorization and then
retires it archive-first through the ordinary never-owned path.
"""

from __future__ import annotations

import json
from pathlib import Path
from typing import Callable
from uuid import UUID, uuid5

from .absence import retired_parents
from .cleanup_scope import CleanupScope
from .preservation import require_recoverable_git_locks
from .reclaim.host import locked
from .reclaim.unowned import authorize as authorize_unowned
from .storage import LifecycleRegistry

__all__ = ["GRACE", "NEVER_BOUND_GRACE_SECONDS", "OWNED", "close_never_bound", "outcome",
           "owned"]

# Liveness grace for a never-bound generation. A dispatch admits its worker
# within minutes of enrollment, so a generation still unbound after this lost
# its dispatch. The grace only avoids pre-empting a launch; it is not safety
# evidence, which `authorize_unowned` checks on the tree itself.
NEVER_BOUND_GRACE_SECONDS = 6 * 3600
# `close_never_bound` result for a generation that has (or had) an owner.
OWNED = "owned"
# Hold reason while the liveness grace runs; `hold_policy` re-checks it hourly.
GRACE = "never-bound-grace"


def owned(store: LifecycleRegistry, generation: str) -> bool:
    """True when a run was ever bound or a creation receipt exists.

    The never-owned definition shared by the pass and `reclaim-unowned`.
    """
    with store.connection() as connection:
        return bool(connection.execute(
            "SELECT 1 FROM bindings WHERE generation_id=?", (generation,),
        ).fetchone() or connection.execute(
            "SELECT 1 FROM events WHERE event_id=?",
            (str(uuid5(UUID(generation), "created-worktree")),),
        ).fetchone())


def _admission_refusal(store: LifecycleRegistry, generation: str) -> str | None:
    """Hold reason unless admission is open and opened past the grace."""
    with store.connection() as connection:
        state = connection.execute(
            "SELECT state FROM generation_admissions WHERE generation_id=?",
            (generation,),
        ).fetchone()
        row = connection.execute(
            "SELECT (julianday('now')-julianday(recorded_at))*86400 AS age, payload "
            "FROM events WHERE event_id=?",
            (str(uuid5(UUID(generation), "enroll")),),
        ).fetchone()
    if state is None or state["state"] != "open":
        return "never-bound-admission-not-open"
    recorded = row is not None and row["age"] is not None
    payload = json.loads(row["payload"]) if recorded else {}
    if (payload.get("type"), payload.get("generation_id")) != ("open-admission", generation):
        return "never-bound-admission-unrecorded"
    return GRACE if float(row["age"]) < NEVER_BOUND_GRACE_SECONDS else None


def _git_lock_refusal(path: Path) -> str | None:
    """Hold reason for a locked worktree or a live Git lock file."""
    if locked(path):
        return "git-worktree-locked"
    try:
        require_recoverable_git_locks(path)
    except ValueError as error:
        return str(error)
    return None


def _refusal(store: LifecycleRegistry, scope: CleanupScope, generation: str,
             path: Path) -> str | None:
    """First hold reason among the read-only never-bound checks, in order."""
    checks = (
        lambda: OWNED if owned(store, generation) else None,
        lambda: None if path.parent == retired_parents(scope.root, scope.repositories).base
        else "never-bound-outside-worktree-base",
        lambda: _admission_refusal(store, generation),
        lambda: _git_lock_refusal(path),
    )
    return next((reason for reason in (check() for check in checks) if reason), None)


def close_never_bound(
    store: LifecycleRegistry, scope: CleanupScope, generation: str, path: Path,
) -> str | None:
    """Close admission for a never-bound generation with nothing to lose.

    Qualifies only a direct child of the managed worktree base whose admission
    opened more than `NEVER_BOUND_GRACE_SECONDS` ago, with no binding, run or
    creation receipt and no Git lock. `authorize_unowned` then re-checks
    never-bound and nothing-to-lose (clean, untracked included, HEAD on a
    remote) under a fingerprint compare-and-swap and closes admission in the
    writer transaction that `admit` uses, so a racing launch either bound first
    (this refuses) or is denied with `AdmissionClosed`. Returns None once
    closed, `OWNED` when the generation is not never-bound, or the hold reason.
    """
    refusal = _refusal(store, scope, generation, path)
    return refusal if refusal else authorize_unowned(store, path, generation, [])


def outcome(refusal: str | None, retire: Callable[[], dict],
            finished: Callable[[], dict]) -> dict:
    """The pass result for a coverage-gap generation after `close_never_bound`.

    A closed generation retires through the ordinary never-owned path
    (``retire``); otherwise the finished-PR decision applies unchanged, and a
    hold of a never-bound tree names the refusal as ``never_bound``. Inside the
    liveness grace the hold reason is the grace itself, so the hold schedule
    re-checks the tree soon after the grace instead of a day later on the
    finished-PR reason (kept as ``finished_reason``).
    """
    if refusal is None:
        return dict(retire(), never_bound="authorized")
    result = finished()
    if refusal != OWNED and result.get("status") == "held":
        result["never_bound"] = refusal
        if refusal == GRACE:
            result["finished_reason"] = result.get("reason")
            result["reason"] = GRACE
    return result
