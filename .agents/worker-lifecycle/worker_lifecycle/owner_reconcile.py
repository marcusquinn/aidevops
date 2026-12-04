"""Observe-only reconciliation of a generation's unfinished owner runs."""

from __future__ import annotations

from .cleanup_plan import _refresh_runs, _runs
from .runtime import adapter_for, require_ready
from .storage import LifecycleRegistry, StoreConflict


def _unfinished(store: LifecycleRegistry, generation: str) -> list:
    return [row for row in _runs(store, generation)
            if row["admitted"] and row["state"] != "ended"]


def reconcile_owner_runs(store: LifecycleRegistry, generation: str) -> int:
    """Observe a generation's unfinished admitted runs; return how many remain.

    Observe-only (GH#41374): a run becomes `ended` solely because its recorded
    process identity is gone. A live or unobservable owner is left untouched, so a
    killed owner's unfinished teardown stops stranding a staged retirement while a
    running owner still blocks it. An unavailable process census raises
    `ObservationUnavailable`, so the staging sweep reports a transient `retained`
    instead of reading the unfinished run as a permanent owner-evidence refusal.
    """
    try:
        adapter = adapter_for(store.installation_id())
        require_ready(adapter)
        rows = _unfinished(store, generation)
        if rows:
            _refresh_runs(store, rows, adapter)
    except (StoreConflict, OSError):
        pass
    return len(_unfinished(store, generation))
