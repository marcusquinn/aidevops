"""Accept confirmed disappearance without claiming preservation or deleting files."""

from __future__ import annotations

from dataclasses import dataclass
import json
import os
from pathlib import Path
import sqlite3
import stat
from uuid import UUID, uuid5

from .cleanup_plan import _refresh_runs, _runs
from .directory_handle import DirectoryHandle
from .journal_archive_lookup import archived_event_payload
from .retirement import _event, _event_id, _lock
from .runtime import adapter_for, require_ready
from .storage import LifecycleRegistry, StoreConflict


SANDBOX_PREFIX = "aidevops-sbx-"


def _absent(path: Path) -> bool:
    try:
        path.lstat()
    except FileNotFoundError:
        return True
    return False  # Includes dangling symlinks: never accept a replacement.


@dataclass(frozen=True)
class RetiredParents:
    """Where a wholesale-removed parent proves a retired tree (GH#42174).

    Restore-proof slots under ``<archive-root>/.producer-transactions/`` and
    test fixtures nested inside removed worktrees lose their whole parent tree.
    Such a path is junk only when its nearest existing ancestor is one of
    ``anchors``; a canonical repository and a direct child of ``base`` keep the
    ordinary rules.
    """

    anchors: tuple[Path, ...]
    base: Path | None = None
    canonical: frozenset[Path] = frozenset()
    # Per-user runtime directory holding ephemeral ``aidevops-sbx-*`` sandboxes.
    runtime: Path | None = None

    def _in_sandbox(self, path: Path) -> bool:
        """True for a path inside ``<runtime>/aidevops-sbx-*/``, never the root itself."""
        # The runtime directory must exist: an unmounted one proves nothing.
        if (self.runtime is None or not path.is_relative_to(self.runtime)
                or not self.runtime.is_dir()):
            return False
        parts = path.relative_to(self.runtime).parts
        return len(parts) > 1 and parts[0].startswith(SANDBOX_PREFIX)

    def covers(self, path: Path) -> bool:
        """True when ``path`` and its parent are gone below an existing anchor."""
        if not path.is_absolute() or path in self.canonical:
            return False
        if self.base is not None and path.parent == self.base:
            return False
        if not _absent(path) or not _absent(path.parent):
            return False
        if self._in_sandbox(path):
            # Ephemeral sandboxes vanish with their session; callers still
            # require every bound run to have ended before releasing.
            return True
        for ancestor in path.parents:
            try:
                mode = ancestor.lstat().st_mode
            except FileNotFoundError:
                continue
            return stat.S_ISDIR(mode) and ancestor in self.anchors
        return False


def retired_parents(
    archive_root: Path, repositories: dict[str, tuple[str, str]] | None = None,
) -> RetiredParents:
    """Anchors for the cleanup pass: archive transactions and the worktree base."""
    configured = os.environ.get("AIDEVOPS_WORKTREE_BASE_DIR") or str(
        Path.home() / "Git" / "_worktrees")
    base = Path(os.path.realpath(Path(configured).expanduser()))
    anchors = (archive_root / ".producer-transactions", base)
    canonical = frozenset(Path(common).parent for common in (repositories or {}))
    return RetiredParents(anchors, base, canonical, _runtime_directory())


def _runtime_directory() -> Path | None:
    """The per-user runtime directory (``$XDG_RUNTIME_DIR``, else ``/run/user/<uid>``)."""
    configured = os.environ.get("XDG_RUNTIME_DIR")
    if configured and Path(configured).is_absolute():
        return Path(os.path.realpath(configured))
    getuid = getattr(os, "getuid", None)
    return Path("/run/user") / str(getuid()) if getuid else None


def _parent_confirmed(parent: DirectoryHandle | RetiredParents, path: Path) -> bool:
    """Re-check the parent evidence inside the registry write transaction."""
    if isinstance(parent, RetiredParents):
        return parent.covers(path)
    return parent.matches_path()


def _commit_absence(
    connection: sqlite3.Connection, path: Path,
    generation: str, rows: list[dict], parent: DirectoryHandle | RetiredParents,
) -> dict:
    result = {"generation_id": generation, "cleanup_authorized": False}
    admission = connection.execute(
        "SELECT path FROM generation_admissions WHERE generation_id=?", (generation,),
    ).fetchone()
    if admission is None or admission["path"] != str(path):
        return dict(result, status="retry-required")
    current = connection.execute(
        "SELECT r.run_id,r.version,r.state FROM runs r JOIN bindings b USING(run_id) "
        "WHERE b.generation_id=? ORDER BY r.run_id", (generation,),
    ).fetchall()
    expected = sorted((row["run_id"], row["version"], "ended") for row in rows)
    if [tuple(row) for row in current] != expected:
        return dict(result, status="retry-required")
    creation = connection.execute(
        "SELECT payload FROM events WHERE event_id=?",
        (str(uuid5(UUID(generation), "created-worktree")),),
    ).fetchone()
    if creation is not None:
        receipt = json.loads(creation["payload"])
        if not any(receipt == {
            "type": "created-worktree", "generation_id": generation,
            "creator_run_id": row["run_id"], "path": str(path),
        } for row in rows):
            return dict(result, status="coverage-gap")
    retired = isinstance(parent, RetiredParents)
    if not _absent(path) or not _parent_confirmed(parent, path):
        return dict(result, status="retry-required")
    outcome = "source-disappeared" if creation else "creation-unconfirmed"
    evidence = dict(
        result, type="worktree-absence-reconciled", status="source-absent-reconciled",
        path=str(path), outcome=outcome, preservation="unverified",
        registered_runs=sorted(row["run_id"] for row in rows),
    )
    if retired:
        # Additive outcome: older readers treat it as another absence reason.
        evidence.update(reason="parent-missing", outcome="parent-retired")
    LifecycleRegistry._event(connection, _event_id(generation, "absence-reconciled"), evidence)
    released = connection.execute(
        "DELETE FROM generation_admissions WHERE generation_id=? AND path=?",
        (generation, str(path)),
    )
    if released.rowcount != 1:
        raise StoreConflict("absence-admission-changed")
    return evidence


def _previous_absence(store: LifecycleRegistry, generation: str) -> dict | None:
    event_id = _event_id(generation, "absence-reconciled")
    previous = _event(store, event_id)
    if previous is not None:
        return previous
    with store.connection() as connection:
        archived, payload = archived_event_payload(store, connection, event_id)
    if not archived:
        return None
    if payload is None:
        raise StoreConflict("archived-absence-evidence-unavailable")
    return json.loads(payload)


def reconcile_absence(
    store: LifecycleRegistry, path: Path, generation: str,
    retired: RetiredParents | None = None,
) -> dict:
    """Fence retirement and admission; retain immutable history and all Git data.

    Empty reservations can finish only without a creation receipt. Owners must
    be admitted and ended. A missing parent is accepted for an unbound,
    never-created reservation, or (with ``retired``) when the whole parent tree
    is gone below an anchor and every registered run ended; neither claims
    preservation.
    """
    result = {"generation_id": generation, "cleanup_authorized": False}
    with _lock(store, generation):
        previous = _previous_absence(store, generation)
        if previous is not None:
            if previous.get("path") != str(path):
                raise StoreConflict("absence-path-changed")
            return previous  # Replays never inspect a replacement generation.
        if _event(store, _event_id(generation, "planned")) is not None:
            return dict(result, status="retry-required")
        return _reconcile_source(store, path, generation, retired)


def _ended_runs(store: LifecycleRegistry, generation: str) -> tuple[list[dict], str | None]:
    """Refresh the registered runs; name the hold unless every run is admitted and ended."""
    rows = _runs(store, generation)
    if not all(row["admitted"] for row in rows):
        return rows, "coverage-gap"
    if rows:
        adapter = adapter_for(store.installation_id())
        require_ready(adapter)
        _refresh_runs(store, rows, adapter)
        rows = _runs(store, generation)
    if not all(row["admitted"] and row["state"] == "ended" for row in rows):
        return rows, "waiting-for-runs"
    return rows, None


def _reconcile_source(
    store: LifecycleRegistry, path: Path, generation: str,
    retired: RetiredParents | None = None,
) -> dict:
    result = {"generation_id": generation, "cleanup_authorized": False}
    try:
        parent = DirectoryHandle(path.parent)
    except FileNotFoundError:
        return _reconcile_missing_parent(store, path, generation, retired)
    with parent:
        if not _absent(path):
            return dict(result, status="retry-required")
        rows, hold = _ended_runs(store, generation)
        if hold is not None:
            return dict(result, status=hold)
        # Serialize the snapshot validation, journal and admission release together.
        with store.connection(write=True) as connection:
            return _commit_absence(connection, path, generation, rows, parent)


def _reconcile_retired_parent(
    store: LifecycleRegistry, path: Path, generation: str, retired: RetiredParents,
) -> dict:
    """Release a junk admission whose parent tree was removed as a whole (GH#42174).

    Only the reservation is released; nothing is removed. Every registered run
    must have ended, and the creation receipt must name one of them, as for an
    ordinary disappearance.
    """
    result = {"generation_id": generation, "cleanup_authorized": False}
    rows, hold = _ended_runs(store, generation)
    if hold is not None:
        return dict(result, status=hold)
    with store.connection(write=True) as connection:
        return _commit_absence(connection, path, generation, rows, retired)


def _reconcile_missing_parent(
    store: LifecycleRegistry, path: Path, generation: str,
    retired: RetiredParents | None = None,
) -> dict:
    """Release an unowned reservation, or a junk admission below a retired parent.

    Both are atomically fenced against admission inside the write transaction.
    """
    held = _release_unowned(store, path, generation)
    if held.get("status") != "source-absence-unconfirmed":
        return held
    if retired is None or not retired.covers(path):
        return held
    return _reconcile_retired_parent(store, path, generation, retired)


def _release_unowned(store: LifecycleRegistry, path: Path, generation: str) -> dict:
    """Release only an unowned reservation, atomically fenced against admission."""
    result = {"generation_id": generation, "cleanup_authorized": False}
    with store.connection(write=True) as connection:
        admission = connection.execute(
            "SELECT path FROM generation_admissions WHERE generation_id=?", (generation,),
        ).fetchone()
        if admission is None or admission["path"] != str(path):
            return dict(result, status="retry-required")
        bound = connection.execute(
            "SELECT 1 FROM bindings WHERE generation_id=?", (generation,),
        ).fetchone()
        creation = connection.execute(
            "SELECT 1 FROM events WHERE event_id=?",
            (str(uuid5(UUID(generation), "created-worktree")),),
        ).fetchone()
        if bound or creation or not _absent(path.parent):
            return dict(result, status="source-absence-unconfirmed", reason="parent-missing")
        evidence = dict(
            result, type="worktree-absence-reconciled", status="source-absent-reconciled",
            path=str(path), reason="parent-missing", outcome="creation-unconfirmed",
            preservation="unverified", registered_runs=[],
        )
        LifecycleRegistry._event(connection, _event_id(generation, "absence-reconciled"), evidence)
        connection.execute("DELETE FROM generation_admissions WHERE generation_id=?", (generation,))
        return evidence
