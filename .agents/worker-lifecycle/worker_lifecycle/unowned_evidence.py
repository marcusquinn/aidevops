# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Evidence-backed authorization and reference parsing for never-owned generations.

Extracted from the retired reclaim package (GH#42621; original authorization
contract GH#38405, finished-PR extension GH#41980).

A tree enrolled without any registered run cannot prove its owners ended,
because it never had one. This module verifies the tree's Git facts with a
compare-and-swap fingerprint check and journals ``reclaim-unowned-authorized``
in the same SQLite transaction that closes admission (``AdmissionRegistry.close_unowned``).
"""

from __future__ import annotations

from datetime import datetime, timezone
import json
from pathlib import Path
import re
from uuid import UUID, uuid5

from .admission import AdmissionClosed, AdmissionRegistry
from .storage import LifecycleRegistry, StoreConflict
from .worktree_git import (
    EVIDENCE_CHANGED, _preservable, fingerprint, fingerprint_state, state_verdict,
)

__all__ = [
    "ARCHIVE_FIRST",
    "FINISHED_STATES",
    "NEVER_BOUND",
    "NOTHING_TO_LOSE",
    "REFERENCE",
    "TIMEOUT",
    "UNOWNED_AUTHORIZED",
    "authorize",
    "pull_request_authorized",
    "references",
    "unowned_authorized",
    "unowned_event_id",
]

UNOWNED_AUTHORIZED = "reclaim-unowned-authorized"
NEVER_BOUND = "never-bound"
NOTHING_TO_LOSE = "nothing-to-lose"
# Local state exists but retirement preserves and verifies it first (GH#41980).
ARCHIVE_FIRST = "archive-first"
# Pull-request states that finish a tree's PR; mirrors cleanup_policy.
FINISHED_STATES = ("merged", "closed")
# Upper bound for each git/fingerprint probe of the tree.
TIMEOUT = 60

# Non-consuming boundaries: adjacent references such as repo-gh42-pr9001 must both
# be found, because one closed reference must never authorize removal while the
# other is still open.
REFERENCE = re.compile(r"(?<![a-z0-9])(gh|pr)(\d{1,8})(?![0-9])")


def references(name: str) -> list[tuple[str, int]]:
    """Extract every issue and pull request number encoded in a worktree name."""
    found: list[tuple[str, int]] = []
    for kind, number in REFERENCE.findall(name.lower()):
        entry = (kind, int(number))
        if entry not in found:
            found.append(entry)
    return found


def unowned_event_id(generation: str) -> str:
    """The idempotency key: one unowned authorization per generation."""
    return str(uuid5(UUID(generation), UNOWNED_AUTHORIZED))


def _payload(path: Path, generation: str, digest: str, refs: list[str],
             git_state: str) -> dict:
    return {
        "type": UNOWNED_AUTHORIZED, "schema": 1, "generation_id": generation,
        "path": str(path), "fingerprint": digest, "owner_check": NEVER_BOUND,
        "git_state": git_state, "references": list(refs),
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
              refs: list[str], pull_request: dict | None = None) -> str | None:
    """Check the facts and journal the authorization; return None or the refusal.

    Every unreadable fact refuses. Admission stays open on any refusal, so a
    refused tree remains admissible and is never half-authorized.
    ``pull_request`` is verified finished-PR evidence (``{"state", "numbers"}``);
    A sealed managed task with a verified closed issue is distinct from a PR.
    """
    if pull_request is not None and not _finished(pull_request):
        return "pull-request-evidence-invalid"
    evidence = {} if pull_request is None else {"pull_request": pull_request}
    return _journal(store, path, generation, refs, evidence)


def authorize_closed_task(store: LifecycleRegistry, path: Path, generation: str,
                          task: dict) -> str | None:
    """Keep the original task binding separate from finished PR numbers."""
    if not _closed_task(task):
        return "closed-task-evidence-invalid"
    return _journal(store, path, generation, ["gh" + task["issue"]], {"closed_task": task})


def _journal(store: LifecycleRegistry, path: Path, generation: str,
             refs: list[str], evidence: dict) -> str | None:
    digest, state = _checked(path, archive_first=bool(evidence))
    if digest is None:
        return state
    payload = _payload(path, generation, digest, refs, state)
    payload.update(evidence)
    try:
        AdmissionRegistry(store).close_unowned(
            unowned_event_id(generation), generation, payload)
    except (AdmissionClosed, StoreConflict) as error:
        return str(error)
    return None


def _closed_task(value: object) -> bool:
    if not isinstance(value, dict) or value.get("state") != "closed":
        return False
    patterns = {"repo": r"[\w.-]+/[\w.-]+", "issue": r"[1-9][0-9]{0,9}", "generation": r"[0-9a-f]{32}"}
    return all(isinstance(value.get(key), str) and re.fullmatch(pattern, value[key], re.ASCII)
               for key, pattern in patterns.items())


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
    """True only for a closed generation authorized on verified unowned evidence."""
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
    # Never infer task closure from a branch name or a missing PR.
    finished = _finished(payload.get("pull_request")) or _closed_task(payload.get("closed_task"))
    git_state = (state == NOTHING_TO_LOSE
                 or (state == ARCHIVE_FIRST and finished))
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
    # No PR means the ordinary pass holds; only managed reconciliation
    # can refresh the issue evidence for a retry before planning.
    return event is not None and bool({"pull_request", "closed_task"} & json.loads(event["payload"]).keys())
