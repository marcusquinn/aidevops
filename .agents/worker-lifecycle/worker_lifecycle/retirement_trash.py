"""Journal and identity checks for trash-rename retirement (GH#42504).

`retirement.py` orchestrates the rename; these checks bind each step to its
plan. Owner evidence and the admission release are shared with the legacy
private-container path. Every check refuses with `StoreConflict` and never
touches the tree: a refusal leaves the worktree exactly where it was.
"""

from __future__ import annotations

import os
from pathlib import Path

from .cleanup_plan import _runs, never_owned_authorized
from .enrollment import _directory_inode, _git_directory
from .preservation import require_recoverable_admin_locks, require_recoverable_git_locks
from .retirement_locks import event_id as _event_id
from .storage import LifecycleRegistry, StoreConflict
from .trash import pending_retirement, require_trash_destination, trash_entry, trash_root


def guard_retirement(path: Path, target: Path) -> None:
    """Publish a reaper guard before the tree; retries keep an existing guard."""
    require_trash_destination(path, target)
    target.parent.mkdir(mode=0o700, exist_ok=True)
    if target.parent.is_symlink() or not target.parent.is_dir():
        raise StoreConflict("retirement-trash-root-changed")
    descriptor = os.open(pending_retirement(target),
                         os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    os.close(descriptor)


def unguard_retirement(target: Path) -> None:
    """Only callers with a durable worktree-retired event may release this guard."""
    pending_retirement(target).unlink(missing_ok=True)


def validate_owner_evidence(store: LifecycleRegistry, generation: str) -> None:
    """Require closed admission and either ended owners or never-owned authorization."""
    with store.connection() as connection:
        admission = connection.execute(
            "SELECT state FROM generation_admissions WHERE generation_id=?",
            (generation,),
        ).fetchone()
    rows = _runs(store, generation)
    if not rows and never_owned_authorized(store, generation):
        return
    closed = admission is not None and admission["state"] == "closed"
    ended = bool(rows) and all(row["admitted"] and row["state"] == "ended" for row in rows)
    if not (closed and ended):
        raise StoreConflict("retirement-owner-evidence-changed")


def release_admission(store: LifecycleRegistry, plan: dict) -> None:
    """Journal `worktree-retired` and release the closed admission in one transaction."""
    generation = plan["generation_id"]
    with store.connection(write=True) as connection:
        released = connection.execute(
            "DELETE FROM generation_admissions "
            "WHERE generation_id=? AND state='closed'",
            (generation,),
        )
        if released.rowcount != 1:
            raise StoreConflict("retirement-admission-changed")
        store._event(connection, _event_id(generation, "retired"), {
            "type": "worktree-retired", "generation_id": generation,
            "preservation_id": plan["preservation_id"],
        })


def planned_target(path: Path, plan: dict) -> Path:
    """Resume a committed legacy rename in place; never create a legacy root.

    Before the rename an old plan can safely use the new destination. A retry
    after that move derives it again, including after the source disappeared.
    """
    recorded = Path(plan["trash_target"])
    target = trash_entry(path, plan["generation_id"])
    legacy = trash_root(path.parent) / target.name
    if recorded not in (target, legacy):
        raise StoreConflict("retirement-trash-target-changed")
    if recorded.parent.is_symlink() or target.parent.is_symlink():
        raise StoreConflict("retirement-trash-root-changed")
    if recorded == legacy and os.path.lexists(legacy):
        return legacy
    return target


def require_registered_source(path: Path, plan: dict) -> None:
    """`git worktree move` refused Git locks; a plain rename must check them itself."""
    require_recoverable_git_locks(path)
    admin = Path(plan["git_directory"])
    if (_git_directory(path) != admin
            or _directory_inode(admin) != plan["git_identity"]):
        raise StoreConflict("source-changed-before-relocation")


def revert_if_locked(path: Path, target: Path, plan: dict) -> None:
    """Close the check-to-rename window: a Git lock taken meanwhile undoes the move.

    `git worktree move` checked the lock at its own commit point. The plan's
    administration directory survives the rename, so the same check runs again
    after it; a hold renames the tree back and refuses.
    """
    try:
        require_recoverable_admin_locks(Path(plan["git_directory"]))
    except ValueError:
        os.rename(target, path)
        raise


def require_trash_entry(target: Path, plan: dict) -> None:
    """The rename preserves the inode: only the planned tree completes the journal."""
    if (target.is_symlink() or not target.is_dir()
            or _directory_inode(target) != plan["directory_identity"]):
        raise StoreConflict("retirement-trash-entry-changed")
