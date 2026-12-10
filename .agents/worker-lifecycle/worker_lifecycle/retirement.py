"""Retire controlled worktrees via a journaled atomic rename into the trash.

New plans (`removal_mode: trash-rename`, GH#42504) re-verify preservation,
owner evidence, identity and snapshot, then rename the tree into
`<parent>/.reclaim-trash/<name>.<generation_id>` (the commit point), journal
`worktree-retired` with the admission release, and run `git worktree prune`.
A crash after the rename completes from that trash entry; a failed rename
keeps the tree and never falls back to deletion. Pre-GH#42504 plans keep their
private `.lifecycle-retire-*` relocation and native removal; a partial deletion
there resumes only with deletion-only evidence (GH#37326). New plans preserve
WIP as `refs/aidevops/wip/<generation>`; legacy archive receipts still verify
(GH#42502).
"""

from __future__ import annotations

from collections.abc import Callable, Iterator
from contextlib import contextmanager
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import subprocess  # nosec B404 # classify Git failures only; execution is via _run
import tempfile
from uuid import UUID

from .archive_path import validate_archive_path
from .cleanup_plan import _runs, never_owned_authorized, prepare_cleanup
from .directory_handle import DirectoryHandle
from .filesystem import validate_private_path as _private
from .interrupted_removal import (
    BOUNDARY, native_timeout, removal_started, require_removable, restore_git_link,
    validation_boundary,
)
from .enrollment import (
    MARKER, _directory_inode, _git_directory, _read_marker,
)
from .preservation import (
    _run, inherit_operation_lock, require_recoverable_git_locks, snapshot_matches,
    verify_preservation,
)
from .recovery import prepare_retirement, recovery_evidence
from .retirement_containers import finish_retired
from .retirement_locks import event_id as _event_id, lock_exclusive_named
from .retirement_queue import retirement_turn
from .storage import LifecycleRegistry, StoreConflict
from .trash import move_to_trash, trash_entry
from .wip_capture import preserve_wip
from .wip_ref import (
    git_ref_receipt, native_git, preservation_fields, verify_planned_wip_ref,
)

# Removal mode of every plan journaled since GH#42504; older plans carry none.
TRASH_RENAME = "trash-rename"


@dataclass(frozen=True)
class ArchiveTarget:
    repository: str
    base_branch: str
    root: Path
    recover: bool = False


def _id(path: Path) -> list[int]:
    info = path.lstat()
    return [info.st_dev, info.st_ino]


def _event(store: LifecycleRegistry, key: str) -> dict | None:
    with store.connection() as connection:
        row = connection.execute(
            "SELECT payload FROM events WHERE event_id=?", (key,),
        ).fetchone()
    value = json.loads(row["payload"]) if row else None
    if value is not None and not isinstance(value, dict):
        raise StoreConflict("invalid-retirement-event")
    return value


def _record(store: LifecycleRegistry, generation: str, phase: str, data: dict) -> None:
    with store.connection(write=True) as connection:
        store._event(connection, _event_id(generation, phase), data)


@contextmanager
def _lock(store: LifecycleRegistry, generation: str) -> Iterator[None]:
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


def _git(*arguments: str) -> str:
    # Reuse the framework resolver, not a PATH shim or a second resolver policy.
    executable = native_git()
    # Native removal of a large tree outlives ordinary helper calls (GH#37326).
    return _run([executable, *arguments], native_timeout(arguments))


def _preserved(store: LifecycleRegistry, plan: dict, root: Path) -> dict:
    """Re-verify the plan's `wip-preserved` receipt: a git ref or a legacy archive."""
    receipt = _event(store, plan["preservation_id"])
    if (receipt is None or receipt.get("type") != "wip-preserved"
            or receipt.get("generation_id") != plan["generation_id"]):
        raise StoreConflict("preservation-receipt-unavailable")
    if git_ref_receipt(receipt):
        return verify_planned_wip_ref(receipt, plan)
    return _archive_preserved(receipt, plan, root)


def _archive_preserved(receipt: dict, plan: dict, root: Path) -> dict:
    """Legacy archive receipts written before Git-ref preservation still verify."""
    archive = Path(receipt["archive"])
    if archive.resolve(strict=True) != archive or not archive.is_relative_to(root):
        raise StoreConflict("archive-outside-output-root")
    validate_archive_path(root, archive)
    digest = hashlib.sha256((archive / "manifest.json").read_bytes()).hexdigest()
    if digest != receipt["manifest_sha256"]:
        raise StoreConflict("archive-manifest-changed")
    common = Path(plan["common"])
    if (common.resolve(strict=True) != common
            or _directory_inode(common) != plan["common_identity"]
            or _git("--git-dir", str(common), "rev-parse", "--verify",
                    receipt["base_ref"]) != receipt["base_sha"]):
        raise StoreConflict("common-repository-or-base-pin-changed")
    manifest = verify_preservation(archive, root, receipt["snapshot"])
    if manifest.get("source_worktree") != plan["source"]:
        raise StoreConflict("archive-source-changed")
    return receipt


def _plan_fields(
    store: LifecycleRegistry, path: Path, generation: str, archive: ArchiveTarget,
) -> dict:
    """Preserve WIP, then return the plan fields every removal mode shares."""
    repo, base, root = archive.repository, archive.base_branch, archive.root
    preserved = preserve_wip(store, path, repo, base, root)
    if (preserved["status"] != "wip-ref-verified"
            or preserved["generation_id"] != generation):
        raise StoreConflict("preservation-incomplete")
    admin = _git_directory(path)
    common = Path(_git("-C", str(path), "rev-parse", "--path-format=absolute",
                       "--git-common-dir"))
    return {
        "type": "retirement-planned", "generation_id": generation,
        "source": str(path), "repo": repo, "base": base, "output_root": str(root),
        "directory_identity": _directory_inode(path), "git_directory": str(admin),
        "git_identity": _directory_inode(admin), "common": str(common),
        "common_identity": _directory_inode(common),
        "preservation_id": preserved["operation_id"],
    }


def _new_plan(
    store: LifecycleRegistry, path: Path, generation: str, archive: ArchiveTarget,
) -> dict:
    """Journal a trash-rename plan; its trash entry name is fixed up front."""
    plan = _plan_fields(store, path, generation, archive)
    plan.update(removal_mode=TRASH_RENAME,
                trash_target=str(trash_entry(path, generation)))
    _record(store, generation, "planned", plan)
    return plan


def _require_source_unchanged(
    store: LifecycleRegistry, path: Path, plan: dict, receipt: dict,
    original: DirectoryHandle,
) -> None:
    """Re-check owners, identity and snapshot immediately before the source moves.

    No process census: registered-runs-ended plus the snapshot comparison prove
    no writer and no change; unregistered writers are not owners.
    """
    prepared = prepare_cleanup(store, path)
    if (prepared["generation_id"] != plan["generation_id"]
            or prepared["status"] != "registered-runs-ended"):
        raise StoreConflict("source-changed-before-relocation")
    if not prepared["creation_verified"]:
        recovered = _event(store, _event_id(plan["generation_id"], "recovered"))
        if recovered != recovery_evidence(store, path, plan["generation_id"]):
            raise StoreConflict("recovery-evidence-changed")
    if (_directory_inode(path) != plan["directory_identity"]
            or not snapshot_matches(path, receipt["snapshot"])
            or not original.matches_path()):
        raise StoreConflict("source-changed-before-relocation")


def _relocate_source(
    store: LifecycleRegistry, path: Path, plan: dict, receipt: dict,
) -> None:
    """Pre-GH#42504 plans: claim the private container via native `git worktree move`."""
    with DirectoryHandle(path) as original:
        _require_source_unchanged(store, path, plan, receipt, original)
        # No force: Git locks and unsupported moves must stop the operation.
        target = Path(plan["container"]) / "tree"
        _git("--git-dir", plan["common"], "worktree", "move", str(path), str(target))


def _require_private_identity(
    store: LifecycleRegistry, path: Path, plan: dict, target: Path, admin: Path,
) -> None:
    """Bind the private tree, its Git administration and marker to the plan."""
    marker = {
        "format": 2, "installation_id": store.installation_id(),
        "generation_id": plan["generation_id"], "path": str(path),
        "directory": plan["directory_identity"],
        "git_directory": str(admin), "git_identity": plan["git_identity"],
    }
    _require_inodes(plan, target, admin)
    if _git_directory(target) != admin or _read_marker(admin / MARKER) != marker:
        raise StoreConflict("private-worktree-changed")


def _require_inodes(plan: dict, target: Path, admin: Path) -> None:
    """Bind the private tree and its Git administration directory identities."""
    if (_directory_inode(target) != plan["directory_identity"]
            or _directory_inode(admin) != plan["git_identity"]):
        raise StoreConflict("private-worktree-changed")


def _removal_start(store: LifecycleRegistry, generation: str) -> int | None:
    """Return the journaled deletion-only boundary, or None before removal began."""
    with store.connection() as connection:
        return removal_started(connection, _event_id(generation, "removing"),
                               _event_id(generation, "planned"))


def _restore_private_link(plan: dict, target: Path, admin: Path) -> None:
    """Bind tree and administration to the plan before restoring a deleted `.git`."""
    _require_inodes(plan, target, admin)
    restore_git_link(target, admin)


def _remove_private(
    store: LifecycleRegistry, path: Path, plan: dict, receipt: dict,
    identity: Callable[..., None] = _require_private_identity,
) -> None:
    """Remove the private tree; `identity` binds it to its plan (foreign: marker bytes)."""
    target, admin = Path(plan["container"]) / "tree", Path(plan["git_directory"])
    generation = plan["generation_id"]
    # Snapshot, inode, marker and deletion-only checks bind the private tree.
    started, boundary = _removal_start(store, generation), validation_boundary()
    with DirectoryHandle(target) as tree, DirectoryHandle(admin) as metadata:
        if started is not None:
            _restore_private_link(plan, target, admin)
        identity(store, path, plan, target, admin)
        # An interrupted delete resumes only if nothing but deletions followed.
        # A tree changed outside the journal is a terminal refusal (GH#41503).
        require_removable(target, started,
                          lambda: snapshot_matches(target, receipt["snapshot"]), _git)
        if not tree.matches_path() or not metadata.matches_path():
            raise StoreConflict("private-worktree-changed")
        if started is None:
            _record(store, generation, "removing", {
                "type": "retirement-removing", "generation_id": generation,
                BOUNDARY: boundary,
            })
        # One force permits archived dirty/ignored state, never a Git lock.
        _git("--git-dir", plan["common"], "worktree", "remove", "--force", str(target))


def _validate_owner_evidence(store: LifecycleRegistry, generation: str) -> None:
    """Require closed admission and either ended owners or never-owned authorization."""
    with store.connection() as connection:
        admission = connection.execute(
            "SELECT state FROM generation_admissions WHERE generation_id=?",
            (generation,),
        ).fetchone()
    rows = _runs(store, generation)
    enrolled_only = not rows and never_owned_authorized(store, generation)
    if not enrolled_only:
        if admission is None or admission["state"] != "closed":
            raise StoreConflict("retirement-owner-evidence-changed")
        if not rows or not all(row["admitted"] and row["state"] == "ended" for row in rows):
            raise StoreConflict("retirement-owner-evidence-changed")


def _rename_to_trash(
    store: LifecycleRegistry, path: Path, plan: dict, receipt: dict, target: Path,
) -> None:
    """Re-verify the source, then rename it into its trash entry (the commit point).

    A Git lock, any identity or snapshot change, or a failed rename (`EXDEV`
    included) leaves the tree in place; nothing is ever deleted here.
    """
    admin = Path(plan["git_directory"])
    with DirectoryHandle(path) as original:
        # `git worktree move` refused locks; a rename must check them itself.
        require_recoverable_git_locks(path)
        if (_git_directory(path) != admin
                or _directory_inode(admin) != plan["git_identity"]):
            raise StoreConflict("source-changed-before-relocation")
        _require_source_unchanged(store, path, plan, receipt, original)
        moved = move_to_trash(path, generation_id=plan["generation_id"])
    if moved != target:
        raise StoreConflict("trash-rename-failed")


def _release_admission(store: LifecycleRegistry, plan: dict) -> None:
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


def _prune(plan: dict) -> dict[str, object]:
    """Drop the stale registration; best-effort, and it never reopens admission."""
    try:
        _git("--git-dir", plan["common"], "worktree", "prune")
    except (OSError, ValueError, subprocess.SubprocessError):
        return {"worktree_prune_pending": True}
    return {}


def _finish_trash(
    store: LifecycleRegistry, path: Path, plan: dict, receipt: dict,
) -> dict[str, object]:
    """Rename into the trash, or resume from the entry a crash left (GH#42504)."""
    generation = plan["generation_id"]
    target = Path(plan["trash_target"])
    if target != trash_entry(path, generation):
        raise StoreConflict("retirement-trash-target-changed")
    if not os.path.lexists(target):
        if not os.path.lexists(path):
            raise StoreConflict("retirement-outcome-unverified")
        _validate_owner_evidence(store, generation)
        _rename_to_trash(store, path, plan, receipt, target)
    # The rename preserves the inode: only the planned tree completes the journal.
    if (target.is_symlink() or not target.is_dir()
            or _directory_inode(target) != plan["directory_identity"]):
        raise StoreConflict("retirement-trash-entry-changed")
    _release_admission(store, plan)
    return _prune(plan)


def _finish(
    store: LifecycleRegistry, path: Path, generation: str, plan: dict, root: Path,
) -> dict[str, object]:
    receipt = _preserved(store, plan, root)
    result: dict[str, object] = {
        "generation_id": generation, "status": "retired",
        **preservation_fields(receipt), "common_repository_required": True,
        "cleanup_authorized": False,
    }
    trash = plan.get("removal_mode") == TRASH_RENAME
    if trash:
        result.update(removal_mode=TRASH_RENAME, trash_entry=plan["trash_target"])
    if _event(store, _event_id(generation, "retired")) is not None:
        # Never inspect/remove a replacement at the public name. Only the empty
        # private container a failed `rmdir` left behind is finished here (GH#41958).
        if not trash:
            result.update(finish_retired(store, plan))
        return result
    if trash:
        result.update(_finish_trash(store, path, plan, receipt))
        return result
    container = Path(plan["container"])
    if (container.parent != path.parent
            or not container.name.startswith(".lifecycle-retire-")
            or container.resolve(strict=True) != container
            or _directory_inode(container) != plan["container_identity"]):
        raise StoreConflict("retirement-container-changed")
    _private(container, directory=True)
    target = container / "tree"
    admin = Path(plan["git_directory"])
    removing = _event(store, _event_id(generation, "removing"))
    if not os.path.lexists(target) and removing is None:
        # Owner evidence gates relocation only, where `prepare_cleanup` proves the
        # runs ended. Once the private tree is relocated, a run row that can never
        # reach `ended` (a killed owner's unfinished teardown) must not strand it
        # (GH#40569). The inode, marker, idle and deletion-only checks in
        # `_remove_private` still gate the removal itself.
        _validate_owner_evidence(store, generation)
        _relocate_source(store, path, plan, receipt)
    if os.path.lexists(target):
        _remove_private(store, path, plan, receipt)
    elif removing is None or os.path.lexists(admin):
        raise StoreConflict("retirement-outcome-unverified")
    if os.path.lexists(target):
        raise StoreConflict("private-worktree-still-present")
    _release_admission(store, plan)
    try:
        container.rmdir()  # Empty owned container only; never recursive cleanup.
    except OSError:
        result["container_cleanup_pending"] = True
    return result


def retire_worktree(
    store: LifecycleRegistry, path: Path, generation: str, archive: ArchiveTarget,
) -> dict[str, object]:
    """Retire controlled generations, or explicitly recover fully admitted owners."""
    root = archive.root
    if not path.is_absolute() or path.parent.resolve(strict=True) != path.parent:
        raise ValueError("canonical-source-parent-required")
    if not root.is_absolute() or root.resolve(strict=True) != root:
        raise ValueError("canonical-output-root-required")
    validate_archive_path(root)
    generation = str(UUID(generation))
    with store.connection() as connection:
        row = connection.execute(
            "SELECT path FROM generations WHERE generation_id=?", (generation,),
        ).fetchone()
    if row is None or row["path"] != str(path):
        raise StoreConflict("generation-path-mismatch")
    with _lock(store, generation):
        plan = _event(store, _event_id(generation, "planned"))
        if plan is None:
            prepared = prepare_retirement(store, path, generation, archive.recover)
            if prepared["status"] != "registered-runs-ended":
                return prepared
        # A cleanup-pass review queues the expensive steps (GH#42463);
        # `prepare_retirement` above is idempotent on the retry.
        return retirement_turn(
            generation, lambda: _plan_and_finish(store, path, generation, archive, plan))


def _plan_and_finish(
    store: LifecycleRegistry, path: Path, generation: str, archive: ArchiveTarget,
    plan: dict | None,
) -> dict[str, object]:
    """Journal a plan when none exists, check it, then preserve, relocate and remove."""
    plan = plan or _journal_plan(store, path, generation, archive)
    expected = ("retirement-planned", generation, str(path), archive.repository,
                archive.base_branch, str(archive.root))
    fields = ("type", "generation_id", "source", "repo", "base", "output_root")
    if tuple(map(plan.get, fields)) != expected:
        raise StoreConflict("retirement-parameters-changed")
    return _finish(store, path, generation, plan, archive.root)


def _journal_plan(
    store: LifecycleRegistry, path: Path, generation: str, archive: ArchiveTarget,
) -> dict:
    """Preserve WIP and journal the plan while the source directory is held."""
    with DirectoryHandle(path):
        return _new_plan(store, path, generation, archive)
