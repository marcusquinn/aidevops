"""Journal reads, phase records and the per-generation retirement lock.

The primitives every retirement, absence and path-release flow shares. Event
IDs, payloads and lock names are durable: changing them orphans existing plans.
"""

from __future__ import annotations

from collections.abc import Iterator
from contextlib import contextmanager
import json
import os

from .filesystem import validate_private_path as _private
from .preservation import inherit_operation_lock
from .retirement_locks import event_id, lock_exclusive_named
from .storage import LifecycleRegistry, StoreConflict

__all__ = ["event_id", "generation_lock", "read_event", "record_phase"]


def read_event(store: LifecycleRegistry, key: str) -> dict | None:
    """Return one journaled event payload, or None when it was never recorded."""
    with store.connection() as connection:
        row = connection.execute(
            "SELECT payload FROM events WHERE event_id=?", (key,),
        ).fetchone()
    value = json.loads(row["payload"]) if row else None
    if value is not None and not isinstance(value, dict):
        raise StoreConflict("invalid-retirement-event")
    return value


def record_phase(store: LifecycleRegistry, generation: str, phase: str, data: dict) -> None:
    """Journal one retirement phase under its deterministic event ID."""
    with store.connection(write=True) as connection:
        store._event(connection, event_id(generation, phase), data)


@contextmanager
def generation_lock(store: LifecycleRegistry, generation: str) -> Iterator[None]:
    """Hold the exclusive retirement lock of one generation."""
    path = store.directory / f"retirement-{generation}.lock"
    descriptor = os.open(
        path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600,
    )
    try:
        _private(path)
        if not lock_exclusive_named(descriptor, path):
            raise StoreConflict("invalid-retirement-lock")
        # Close our descriptor, never explicitly unlock the shared description:
        # an already-started helper may still own it after controller death.
        with inherit_operation_lock(descriptor):
            yield
    finally:
        os.close(descriptor)
