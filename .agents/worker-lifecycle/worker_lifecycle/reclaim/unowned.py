# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Evidence-backed authorization for a never-owned enrolled generation (GH#38405).

A tree enrolled without any registered run (for example by a producer outside a
declared runtime) cannot prove its owners ended, because it never had one. The
legacy answer was an ``operator_confirmed`` event; Reclaim replaces it with the
facts it checked, recorded as ``reclaim-unowned-authorized``:

- owner check: no run was ever bound and no ``created-worktree`` receipt exists;
- git state: nothing removal would lose (clean, and HEAD contained in a remote);
- the tree's references and its evidence fingerprint, re-taken after the git
  check so a change during the check refuses (compare-and-swap).

A caller holding verified finished-PR evidence (GH#41980, ``pull_request``) may
also authorize a tree whose only blocker is preservable local state. The event
then records ``git_state=archive-first`` and the PR facts: retirement archives
and verifies before any removal, so nothing is discarded, and the branch stays.

The predicate, event and admission closure share one writer transaction
(``AdmissionRegistry.close_unowned``). The event is keyed by generation, so a
replay re-checks the facts and then leaves the first authorization unchanged.
Retirement itself stays archive-first; this only replaces the confirmation.

Imports stay leaf-level: ``cleanup_plan`` reads this module, and
``reclaim.owners``/``reclaim.evidence`` import ``cleanup_plan``.
"""

from __future__ import annotations

from datetime import datetime, timezone
import json
from pathlib import Path
from uuid import UUID, uuid5

from ..admission import AdmissionClosed, AdmissionRegistry
from ..storage import LifecycleRegistry, StoreConflict
from .decision import _preservable, fingerprint, fingerprint_state
from .host import EVIDENCE_CHANGED, state_verdict

__all__ = ["UNOWNED_AUTHORIZED", "authorize", "unowned_authorized", "unowned_event_id"]

UNOWNED_AUTHORIZED = "reclaim-unowned-authorized"
NEVER_BOUND = "never-bound"
NOTHING_TO_LOSE = "nothing-to-lose"
# Local state exists but retirement archives and verifies it first (GH#41980).
ARCHIVE_FIRST = "archive-first"
# Pull-request states that finish a tree's PR; mirrors cleanup_policy.
FINISHED_STATES = ("merged", "closed")
# Upper bound for each git/fingerprint probe of the tree.
TIMEOUT = 60


def unowned_event_id(generation: str) -> str:
    """The idempotency key: one Reclaim authorization per generation."""
    return str(uuid5(UUID(generation), UNOWNED_AUTHORIZED))


def _payload(path: Path, generation: str, digest: str, references: list[str],
             git_state: str) -> dict:
    return {
        "type": UNOWNED_AUTHORIZED, "schema": 1, "generation_id": generation,
        "path": str(path), "fingerprint": digest, "owner_check": NEVER_BOUND,
        "git_state": git_state, "references": list(references),
        "checked_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
    }


def _checked(path: Path, *, archive_first: bool = False) -> tuple[str | None, str]:
    """Return the evidence fingerprint and git state, or the refusal.

    Clean, remote-contained state is ``nothing-to-lose``. With ``archive_first``
    (finished-PR evidence), preservable local state is ``archive-first`` instead
    of a refusal; unreadable state always refuses. The fingerprint is re-taken
    after the git check, so a change during the check refuses (compare-and-swap).
    """
    taken = fingerprint_state(path, timeout=TIMEOUT)
    if taken is None:
        return None, "fingerprint-unavailable"
    # The fingerprint already read the status and unpushed count it hashes, so
    # the state is judged from those outputs instead of re-reading them.
    digest, dirty, unpushed = taken
    clean, detail = state_verdict(dirty, unpushed)
    state = NOTHING_TO_LOSE
    if not clean:
        if not (archive_first and _preservable(detail)):
            return None, detail
        state = ARCHIVE_FIRST
    if fingerprint(path, timeout=TIMEOUT) != digest:
        return None, EVIDENCE_CHANGED
    return digest, state


def authorize(store: LifecycleRegistry, path: Path, generation: str,
              references: list[str], pull_request: dict | None = None) -> str | None:
    """Check the facts and journal the authorization; return None or the refusal.

    Every unreadable fact refuses. Admission stays open on any refusal, so a
    refused tree remains admissible and is never half-authorized.
    ``pull_request`` is verified finished-PR evidence (``{"state", "numbers"}``);
    without it local state refuses as before.
    """
    if pull_request is not None and not _finished(pull_request):
        return "pull-request-evidence-invalid"
    digest, state = _checked(path, archive_first=pull_request is not None)
    if digest is None:
        return state
    payload = _payload(path, generation, digest, references, state)
    if pull_request is not None:
        payload["pull_request"] = pull_request
    try:
        AdmissionRegistry(store).close_unowned(
            unowned_event_id(generation), generation, payload)
    except (AdmissionClosed, StoreConflict) as error:
        return str(error)
    return None


def _finished(evidence: object) -> bool:
    """True for ``{"state": merged|closed, "numbers": [positive ints]}``."""
    if not isinstance(evidence, dict):
        return False
    numbers = evidence.get("numbers")
    return (evidence.get("state") in FINISHED_STATES and isinstance(numbers, list)
            and bool(numbers)
            and all(isinstance(n, int) and not isinstance(n, bool) and n > 0
                    for n in numbers))


def unowned_authorized(store: LifecycleRegistry, generation: str) -> bool:
    """True only for a closed generation Reclaim authorized and nothing ever owned."""
    with store.connection() as connection:
        event = connection.execute(
            "SELECT payload FROM events WHERE event_id=?",
            (unowned_event_id(generation),),
        ).fetchone()
        admission = connection.execute(
            "SELECT state FROM generation_admissions WHERE generation_id=?",
            (generation,),
        ).fetchone()
        bound = connection.execute(
            "SELECT 1 FROM bindings WHERE generation_id=?", (generation,),
        ).fetchone()
    if event is None or admission is None or bound is not None:
        return False
    try:
        payload = json.loads(event["payload"])
    except ValueError:
        return False
    if not isinstance(payload, dict):
        return False
    facts = tuple(payload.get(key) for key in
                  ("type", "schema", "generation_id", "owner_check"))
    expected = (UNOWNED_AUTHORIZED, 1, generation, NEVER_BOUND)
    state = payload.get("git_state")
    # Archive-first local state is accepted only with its finished-PR evidence.
    git_state = (state == NOTHING_TO_LOSE
                 or (state == ARCHIVE_FIRST and _finished(payload.get("pull_request"))))
    # Every fact the writer records must be present, not only the verdicts.
    recorded = all(isinstance(payload.get(key), str) and payload[key]
                   for key in ("fingerprint", "checked_at", "path"))
    return (facts == expected and git_state and recorded
            and admission["state"] == "closed")


def pull_request_authorized(store: LifecycleRegistry, generation: str) -> bool:
    """True when the standing authorization was granted on finished-PR evidence.

    Such a generation must pass the registry's PR decision again before any
    retirement is planned, so a failed first attempt cannot skip that recheck.
    """
    if not unowned_authorized(store, generation):
        return False
    with store.connection() as connection:
        event = connection.execute(
            "SELECT payload FROM events WHERE event_id=?",
            (unowned_event_id(generation),),
        ).fetchone()
    return event is not None and "pull_request" in json.loads(event["payload"])
