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


def _verified_events(store: LifecycleRegistry, name: str) -> list[dict] | None:
    try:
        with checked_directory(store.directory) as directory_fd:
            descriptor = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=directory_fd)
            with os.fdopen(descriptor, "rb") as stream:
                document = json.load(stream)
        evidence = document["evidence"]
        digest = hashlib.sha256(encode(evidence).encode("utf-8")).hexdigest()
        return list(evidence["events"]) if digest == document["sha256"] else None
    except (OSError, ValueError, KeyError, TypeError):
        return None


def read_archive_events(store: LifecycleRegistry, name: str) -> list[dict]:
    """Return events from one checksum-verified archive; untrusted yields []."""
    return _verified_events(store, name) or []


_FileKey = tuple[str, int, int, int]
_Index = dict[str, tuple[str, ...]]
# Verified archives are immutable, so one parse per file identity serves a whole
# reclaim pass. Only admit payloads are kept, bounding memory.
_ARCHIVED_ADMITS: dict[_FileKey, dict[str, str]] = {}
# Per state directory: (archive names with file identities, unverifiable
# archives, index). A new archive adds a name; `compact` writes the content after
# creating the file, which changes that file's size and mtime, so completing an
# archive rebuilds the index rather than keeping a miss. Other files in the
# directory (cleanup cursor, locks) never invalidate it.
_ADMIT_INDEX: dict[str, tuple[tuple[tuple[str, _FileKey | None], ...],
                              tuple[tuple[str, _FileKey | None], ...], _Index]] = {}


def _file_key(store: LifecycleRegistry, name: str) -> _FileKey | None:
    try:
        stat = os.stat(store.directory / name, follow_symlinks=False)
    except OSError:
        return None
    return (str(store.directory / name), stat.st_ino, stat.st_size, stat.st_mtime_ns)


def _archived_admits(store: LifecycleRegistry, name: str, key: _FileKey) -> dict[str, str] | None:
    """Admit payloads of one archive; None while it is unverifiable (not cached)."""
    if key not in _ARCHIVED_ADMITS:
        events = _verified_events(store, name)
        if events is None:
            return None
        admits: dict[str, str] = {}
        for row in events:
            payload = row.get("payload") if isinstance(row, dict) else None
            if isinstance(payload, str) and '"admit"' in payload:
                admits.setdefault(str(row.get("event_id")), payload)
        _ARCHIVED_ADMITS[key] = admits
    return _ARCHIVED_ADMITS[key]


def _build_index(store: LifecycleRegistry, names: list[str]) -> tuple[tuple[tuple[str, _FileKey | None], ...], _Index]:
    # A rolled-back compaction may archive an event twice; keep every distinct
    # copy so the tombstone digest, not file order, selects the payload.
    index: _Index = {}
    unverified: list[tuple[str, _FileKey | None]] = []
    for name in names:
        key = _file_key(store, name)
        admits = _archived_admits(store, name, key) if key is not None else None
        if admits is None:
            unverified.append((name, key))
            continue
        for event_id, payload in admits.items():
            if payload not in index.get(event_id, ()):
                index[event_id] = index.get(event_id, ()) + (payload,)
    return tuple(unverified), index


def _admit_index(store: LifecycleRegistry) -> _Index:
    directory = str(store.directory)
    try:
        names = sorted(name for name in os.listdir(store.directory)
                       if name.startswith("events-archive-") and name.endswith(".json"))
    except OSError:
        return {}
    # Keyed on the archives themselves, not the directory mtime: cursor and lock
    # files replaced in the directory must not invalidate the index.
    version = tuple((name, _file_key(store, name)) for name in names)
    cached = _ADMIT_INDEX.get(directory)
    if cached is not None and cached[0] == version:
        return cached[2]
    unverified, index = _build_index(store, names)
    _ADMIT_INDEX[directory] = (version, unverified, index)
    return index


def archived_admit_payload(
    store: LifecycleRegistry, connection: sqlite3.Connection, event_id: str,
) -> str | None:
    """Recover one archived admit payload bound to its digest tombstone.

    Compaction archives ended runs' admits even while their tree stays enrolled,
    and cleanup still needs them to prove the tree's writers ended (GH#41452).
    A payload is returned only when a checksum-verified archive holds it and
    its sha256 equals the event's tombstone; anything else is None.
    """
    if not connection.execute(
            "SELECT 1 FROM sqlite_master WHERE name='archived_event_ids'").fetchone():
        return None
    tombstone = connection.execute(
        "SELECT payload_sha256 FROM archived_event_ids WHERE event_id=?", (event_id,),
    ).fetchone()
    if tombstone is None:
        return None
    for payload in _admit_index(store).get(event_id, ()):
        if hashlib.sha256(payload.encode("utf-8")).hexdigest() == tombstone[0]:
            return payload
    return None
