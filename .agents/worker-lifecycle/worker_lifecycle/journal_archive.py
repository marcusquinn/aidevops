"""Read-only access to compacted journal evidence (``events-archive-*.json``).

`journal.compact` writes each archive once (``O_EXCL``) with an embedded
checksum and leaves a sha256 tombstone per event in ``archived_event_ids``.
Readers here never write; anything unverifiable reads as absent, so callers
fail closed.
"""

from __future__ import annotations

import hashlib
import json
import os
import sqlite3

from .filesystem import checked_directory
from .storage import LifecycleRegistry, encode

__all__ = ["archived_admit_payload", "read_archive_events"]


def read_archive_events(store: LifecycleRegistry, name: str) -> list[dict]:
    """Return events from one checksum-verified archive; untrusted yields []."""
    try:
        with checked_directory(store.directory) as directory_fd:
            descriptor = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=directory_fd)
            with os.fdopen(descriptor, "rb") as stream:
                document = json.load(stream)
        evidence = document["evidence"]
        digest = hashlib.sha256(encode(evidence).encode("utf-8")).hexdigest()
        return list(evidence["events"]) if digest == document["sha256"] else []
    except (OSError, ValueError, KeyError, TypeError):
        return []


# Archives are immutable O_EXCL appends, so one parse per file identity serves a
# whole reclaim pass. Only admit payloads are kept, bounding memory.
_ARCHIVED_ADMITS: dict[tuple[str, int, int, int], dict[str, str]] = {}


def _archived_admits(store: LifecycleRegistry, name: str) -> dict[str, str]:
    try:
        stat = os.stat(store.directory / name, follow_symlinks=False)
    except OSError:
        return {}
    key = (str(store.directory / name), stat.st_ino, stat.st_size, stat.st_mtime_ns)
    if key not in _ARCHIVED_ADMITS:
        admits: dict[str, str] = {}
        for row in read_archive_events(store, name):
            payload = row.get("payload") if isinstance(row, dict) else None
            if isinstance(payload, str) and '"admit"' in payload:
                admits.setdefault(str(row.get("event_id")), payload)
        _ARCHIVED_ADMITS[key] = admits
    return _ARCHIVED_ADMITS[key]


def archived_admit_payload(
    store: LifecycleRegistry, connection: sqlite3.Connection, event_id: str,
) -> str | None:
    """Recover one archived admit payload bound to its digest tombstone.

    A payload is returned only when a checksum-verified archive holds it and
    its sha256 equals the event's tombstone; anything else is None. This reads
    admits compacted before enrolled generations kept them online (GH#41452).
    """
    if not connection.execute(
            "SELECT 1 FROM sqlite_master WHERE name='archived_event_ids'").fetchone():
        return None
    tombstone = connection.execute(
        "SELECT payload_sha256 FROM archived_event_ids WHERE event_id=?", (event_id,),
    ).fetchone()
    if tombstone is None:
        return None
    try:
        names = sorted(name for name in os.listdir(store.directory)
                       if name.startswith("events-archive-") and name.endswith(".json"))
    except OSError:
        return None
    for name in names:
        payload = _archived_admits(store, name).get(event_id)
        if (payload is not None
                and hashlib.sha256(payload.encode("utf-8")).hexdigest() == tombstone[0]):
            return payload
    return None
