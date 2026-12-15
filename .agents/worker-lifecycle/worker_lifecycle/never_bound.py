# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Unattended closure of never-bound generations by the cleanup pass (GH#42309).

A crash, reboot or refused lease between enrollment and the worker's admission
leaves an open generation that no run will ever bind, so no owner can end it.
The cleanup pass closes it with the `reclaim-unowned` authorization and then
retires it archive-first through the ordinary never-owned path.

A worker that aborts at prelaunch knows its attempt never launched, so it
releases its own generation at once (`release_prelaunch_abort`, GH#42465): the
same authorization, journaled with the abort cause, without the liveness grace.
"""

from __future__ import annotations

import json
from pathlib import Path
import re
from typing import Callable
from uuid import UUID, uuid5

from .admission import AdmissionClosed, AdmissionRegistry
from .cleanup_scope import CleanupScope
from .enrollment import GenerationEnrollment
from .preservation import require_recoverable_git_locks
from .unowned_evidence import (
    _checked, _payload, authorize as authorize_unowned, unowned_authorized, unowned_event_id,
)
from .worktree_git import locked
from .storage import LifecycleRegistry, StoreConflict

__all__ = ["GRACE", "NEVER_BOUND_GRACE_SECONDS", "OWNED", "PRELAUNCH_ABORT",
           "close_never_bound", "outcome", "owned", "release_prelaunch_abort"]

# Liveness grace for a never-bound generation. A dispatch admits its worker
# within minutes of enrollment, so a generation still unbound after this lost
# its dispatch. The grace only avoids pre-empting a launch; it is not safety
# evidence, which `authorize_unowned` checks on the tree itself.
NEVER_BOUND_GRACE_SECONDS = 6 * 3600
# `close_never_bound` result for a generation that has (or had) an owner.
OWNED = "owned"
# Hold reason while the liveness grace runs; `hold_policy` re-checks it hourly.
GRACE = "never-bound-grace"
# Payload key of the worker's own abort evidence in the authorization event.
PRELAUNCH_ABORT = "prelaunch_abort"
# Cause and attempt tokens, as `_hrff_log_prelaunch_abort` sanitizes them.
_TOKEN = re.compile(r"[A-Za-z0-9._:-]{1,128}")
# Stable refusal codes the registry raises; anything else reports its type.
_CODE = re.compile(r"[a-z0-9][a-z0-9-]{0,99}")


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


def _admission_refusal(store: LifecycleRegistry, generation: str,
                       grace: bool = True) -> str | None:
    """Hold reason unless admission is open and recorded (and past the grace)."""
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
    return GRACE if grace and float(row["age"]) < NEVER_BOUND_GRACE_SECONDS else None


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
        lambda: None if path.parent == scope.retired.base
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


def _code(error: Exception) -> str:
    """A registry refusal's stable code, never free text that could carry a path."""
    text = str(error)
    return text if _CODE.fullmatch(text) else type(error).__name__


def _close_prelaunch(store: LifecycleRegistry, path: Path, generation: str,
                     evidence: dict[str, str]) -> str | None:
    """Journal the never-bound authorization with the abort evidence; None once closed.

    The facts are `authorize_unowned`'s (nothing to lose under a fingerprint
    compare-and-swap, never archive-first) and the closure is
    `AdmissionRegistry.close_unowned`, so a run admitted meanwhile refuses and
    a replay writes nothing. The event keeps its shape, so the cleanup pass
    reads it like any other `reclaim-unowned` authorization.
    """
    digest, state = _checked(path)
    if digest is None:
        return state
    payload = _payload(path, generation, digest, [], state)
    payload[PRELAUNCH_ABORT] = evidence
    try:
        AdmissionRegistry(store).close_unowned(unowned_event_id(generation), generation, payload)
    except (AdmissionClosed, StoreConflict) as error:
        return _code(error)
    return None


def _enrolled(store: LifecycleRegistry, path: Path) -> tuple[Path, str | None, str | None]:
    """The resolved path and its enrolled generation, or the reason there is none."""
    refusal = "worktree-absent"
    try:
        path = path.resolve(strict=True)
        refusal = "not-enrolled"
        return path, GenerationEnrollment(store).inspect(path), None
    except FileNotFoundError:
        return path, None, refusal
    except ValueError as error:
        return path, None, _code(error)


def release_prelaunch_abort(store: LifecycleRegistry, path: Path, cause: str,
                            attempt: str) -> dict[str, object]:
    """Close the generation of a worker that aborted before launch (GH#42465).

    The worker's exit path calls this for its own dispatched tree. It closes
    admission only while the generation is still never-bound: the marker and
    registered path match (`GenerationEnrollment.inspect`), admission is open
    and recorded, no run was ever bound, no creation receipt exists, no Git
    lock is held, and the tree is clean with HEAD on a remote. Unlike
    `close_never_bound` there is no liveness grace: the aborted attempt is the
    evidence, journaled as ``prelaunch_abort`` (cause and attempt ID). It never
    archives or removes: the next cleanup pass retires the tree archive-first
    through the never-owned path and keeps the branch. Any refusal leaves
    admission open, so the grace-based closure stays the fallback.
    """
    if not (_TOKEN.fullmatch(cause) and _TOKEN.fullmatch(attempt)):
        raise ValueError("invalid-prelaunch-abort-evidence")
    if not path.is_absolute():
        raise ValueError("canonical-directory-required")
    result: dict[str, object] = {"cleanup_authorized": False}
    path, generation, refusal = _enrolled(store, path)
    if generation is not None:
        result["generation_id"] = generation
        if unowned_authorized(store, generation):
            return dict(result, status="already-released")
        checks = (
            lambda: OWNED if owned(store, generation) else None,
            lambda: _admission_refusal(store, generation, grace=False),
            lambda: _git_lock_refusal(path),
            lambda: _close_prelaunch(store, path, generation,
                                     {"cause": cause, "attempt_id": attempt}),
        )
        refusal = next((reason for reason in (check() for check in checks) if reason), None)
    if refusal is not None:
        return dict(result, status="retained", reason=refusal)
    return dict(result, status="released")


def outcome(refusal: str | None, retire: Callable[[], dict],
            finished: Callable[[], dict],
            grace_hold: Callable[[], dict] | None = None) -> dict:
    """The pass result for a coverage-gap generation after `close_never_bound`.

    A closed generation retires through the ordinary never-owned path
    (``retire``); otherwise the finished-PR decision applies unchanged, and a
    hold of a never-bound tree names the refusal as ``never_bound``. Inside the
    liveness grace the hold reason is the grace itself, so the hold schedule
    re-checks the tree soon after the grace instead of a day later on the
    finished-PR reason. With ``grace_hold`` the tree is held directly: the
    finished-PR lookup (a live GitHub call per branch) would only be overwritten
    by the grace reason, so it is skipped.
    """
    if refusal is None:
        return dict(retire(), never_bound="authorized")
    if refusal == GRACE and grace_hold is not None:
        return dict(grace_hold(), never_bound=GRACE)
    result = finished()
    if refusal != OWNED and result.get("status") == "held":
        result["never_bound"] = refusal
        if refusal == GRACE:
            result["finished_reason"] = result.get("reason")
            result["reason"] = GRACE
    return result
