"""Read-only tombstone and archived-event lookup for compacted generations (GH#42068)."""

from __future__ import annotations

from collections.abc import Iterable
import hashlib
import os
import sqlite3
from uuid import UUID, uuid5

from .journal_archive import read_archive_events
from .storage import LifecycleRegistry

__all__ = ["archived_event_payload", "has_archived_modern_generation"]


def _has_archive_table(connection: sqlite3.Connection) -> bool:
    return connection.execute(
        "SELECT 1 FROM sqlite_master WHERE name='archived_event_ids'",
    ).fetchone() is not None


def _generation_tombstone_ids(generation_id: str) -> tuple[str, str, str]:
    absence_id = f"retirement-absence-reconciled-{generation_id}"
    try:
        namespace = UUID(generation_id)
    except ValueError:
        return (absence_id, absence_id, absence_id)
    return (
        str(uuid5(namespace, "enroll")),
        str(uuid5(namespace, "created-worktree")),
        absence_id,
    )


def has_archived_modern_generation(
    connection: sqlite3.Connection, generation_ids: Iterable[str],
) -> set[str]:
    """Return generations whose modern enrollment or absence receipt was archived."""
    if not _has_archive_table(connection):
        return set()
    matched: set[str] = set()
    for generation_id in generation_ids:
        if connection.execute(
            "SELECT 1 FROM archived_event_ids WHERE event_id IN (?,?,?) LIMIT 1",
            _generation_tombstone_ids(generation_id),
        ).fetchone():
            matched.add(generation_id)
    return matched


def _archive_names(store: LifecycleRegistry) -> list[str]:
    try:
        return sorted(
            (name for name in os.listdir(store.directory)
             if name.startswith("events-archive-") and name.endswith(".json")),
            reverse=True,
        )
    except OSError:
        return []


def _matching_event_payload(events: list[dict], event_id: str, expected_sha: str) -> str | None:
    for row in events:
        if not isinstance(row, dict) or str(row.get("event_id")) != event_id:
            continue
        payload = row.get("payload")
        if isinstance(payload, str) and hashlib.sha256(payload.encode("utf-8")).hexdigest() == expected_sha:
            return payload
    return None


def archived_event_payload(
    store: LifecycleRegistry, connection: sqlite3.Connection, event_id: str,
) -> tuple[bool, str | None]:
    """Recover one archived event payload bound to its sha256 tombstone.

    Returns ``(False, None)`` when no tombstone exists (avoiding archive I/O),
    ``(True, payload)`` when a checksum-verified archive matches the tombstone,
    and ``(True, None)`` when the tombstone exists but verified archive evidence
    is unavailable so callers can fail closed.
    """
    if not _has_archive_table(connection):
        return False, None
    tombstone = connection.execute(
        "SELECT payload_sha256 FROM archived_event_ids WHERE event_id=?", (event_id,),
    ).fetchone()
    if tombstone is None:
        return False, None
    expected_sha = tombstone[0]
    for name in _archive_names(store):
        payload = _matching_event_payload(read_archive_events(store, name), event_id, expected_sha)
        if payload is not None:
            return True, payload
    return True, None
