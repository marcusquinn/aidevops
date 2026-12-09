"""Retire controlled worktrees via a journaled private Git relocation.

The original public pathname is never passed to Git removal. A partial deletion
resumes only with deletion-only evidence (GH#37326); otherwise it stops with its
archive and remaining data retained.
"""

from __future__ import annotations

from collections.abc import Callable, Iterator
from contextlib import contextmanager
from dataclasses import dataclass
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import stat
import subprocess  # nosec B404 # classify helper exceptions, never execute error argv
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
    SCRIPTS, _run, inherit_operation_lock, preserve_wip, snapshot_matches,
    verify_preservation,
)
from .recovery import prepare_retirement, recovery_evidence
from .retirement_containers import finish_retired
from .retirement_locks import event_id as _event_id, lock_exclusive_named
from .storage import LifecycleRegistry, StoreConflict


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
    spec = importlib.util.spec_from_file_location(
        "lifecycle_native_git", SCRIPTS / "native_git.py",
    )
    if spec is None or spec.loader is None:
        raise ValueError("native-git-resolver-unavailable")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    try:
        executable = module.real_git()
    except RuntimeError as error:
        raise ValueError("native-git-unavailable") from error
    # Native removal of a large tree outlives ordinary helper calls (GH#37326).
    return _run([executable, *arguments], native_timeout(arguments))


def _preserved(store: LifecycleRegistry, plan: dict, root: Path) -> dict:
    receipt = _event(store, plan["preservation_id"])
    if (receipt is None or receipt.get("type") != "wip-preserved"
            or receipt.get("generation_id") != plan["generation_id"]):
        raise StoreConflict("preservation-receipt-unavailable")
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


def _new_plan(
    store: LifecycleRegistry, path: Path, generation: str, archive: ArchiveTarget,
) -> dict:
    repo, base, root = archive.repository, archive.base_branch, archive.root
    preserved = preserve_wip(store, path, repo, base, root)
    if (preserved["status"] != "wip-archive-verified"
            or preserved["generation_id"] != generation):
        raise StoreConflict("preservation-incomplete")
    admin = _git_directory(path)
    common = Path(_git("-C", str(path), "rev-parse", "--path-format=absolute",
                       "--git-common-dir"))
    container = Path(tempfile.mkdtemp(prefix=".lifecycle-retire-", dir=path.parent))
    plan = {
        "type": "retirement-planned", "generation_id": generation,
        "source": str(path), "repo": repo, "base": base, "output_root": str(root),
        "container": str(container),
        "container_identity": _directory_inode(container),
        "directory_identity": _directory_inode(path), "git_directory": str(admin),
        "git_identity": _directory_inode(admin), "common": str(common),
        "common_identity": _directory_inode(common),
        "preservation_id": preserved["operation_id"],
    }
    _record(store, generation, "planned", plan)
    return plan


def _relocate_source(
    store: LifecycleRegistry, path: Path, plan: dict, receipt: dict,
) -> None:
    # No process census: registered-runs-ended plus the snapshot comparison
    # below prove no writer and no change; unregistered writers are not owners.
    with DirectoryHandle(path) as original:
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


def _finish(
    store: LifecycleRegistry, path: Path, generation: str, plan: dict, root: Path,
) -> dict[str, object]:
    receipt = _preserved(store, plan, root)
    result: dict[str, object] = {
        "generation_id": generation, "status": "retired",
        "archive": receipt["archive"], "common_repository_required": True,
        "cleanup_authorized": False,
    }
    if _event(store, _event_id(generation, "retired")) is not None:
        # Never inspect/remove a replacement at the public name. Only the empty
        # private container a failed `rmdir` left behind is finished here (GH#41958).
        result.update(finish_retired(store, plan))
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
    try:
        container.rmdir()  # Empty owned container only; never recursive cleanup.
    except OSError:
        result["container_cleanup_pending"] = True
    return result


PLANNED_ABSENCE_TYPE = "retirement-absence-reconciled"
PLANNED_ABSENCE_OUTCOME = "planned-retirement-absent"
# A runner-side Git resolver failure says nothing about the preservation itself.
_TRANSIENT_PRESERVATION_CODES = frozenset({
    "native-git-unavailable", "native-git-resolver-unavailable",
})


def _missing(path: Path) -> bool:
    """Confirmed absence only: dangling links, replacements and access errors are present."""
    try:
        path.lstat()
    except FileNotFoundError:
        return True
    return False


def _source_parent_confirmed(path: Path, covers: Callable[[Path], bool] | None) -> bool:
    """The canonical source parent exists, or a retired-parent rule covers the path."""
    try:
        mode = path.parent.lstat().st_mode
    except FileNotFoundError:
        return covers is not None and covers(path)
    return stat.S_ISDIR(mode) and path.parent.resolve(strict=True) == path.parent


def _planned_paths_absent(
    path: Path, plan: dict, covers: Callable[[Path], bool] | None,
) -> bool:
    """Source, private container, private tree and Git admin dir are all gone."""
    container = Path(plan["container"])
    paths = (path, container, container / "tree", Path(plan["git_directory"]))
    return all(_missing(item) for item in paths) and _source_parent_confirmed(path, covers)


def _preservation_claim(store: LifecycleRegistry, plan: dict) -> dict[str, object]:
    """Claim verified preservation only while the planned receipt still resolves.

    `_preserved` re-checks the archive manifest, archive contents and the
    wip-base ref pin. A definitive refusal records ``unverified`` plus
    ``needs_attention``; timeouts, access errors and an unavailable Git resolver
    propagate so the next pass retries instead of recording a false negative.
    """
    try:
        receipt = _preserved(store, plan, Path(plan["output_root"]))
    except (FileNotFoundError, NotADirectoryError, KeyError, TypeError,
            subprocess.CalledProcessError) as error:
        failure = type(error).__name__
    except ValueError as error:
        code = str(error.args[0]) if error.args else ""
        if code in _TRANSIENT_PRESERVATION_CODES:
            raise
        failure = code if isinstance(error, StoreConflict) else type(error).__name__
    else:
        return {
            "preservation": "verified", "preservation_id": plan["preservation_id"],
            "archive": receipt["archive"], "wip_base_ref": receipt["base_ref"],
            "common_repository_required": True,
        }
    return {
        "preservation": "unverified", "needs_attention": True,
        "planned_preservation_id": plan.get("preservation_id"),
        "preservation_failure": failure[:80],
    }


def reconcile_planned_absence(
    store: LifecycleRegistry, path: Path, generation: str,
    covers: Callable[[Path], bool] | None = None,
) -> dict | None:
    """Terminally reconcile a journaled retirement whose every path is gone (GH#42299).

    Applies only when the plan exists, `retired` does not, and the source, the
    private container, its tree and the Git admin dir are all confirmed absent
    under an existing source parent (or one ``covers`` accepts). It deletes
    nothing: it journals one outcome and releases the closed admission in one
    writer transaction, re-checking absence inside it. It shares the absence
    event slot, so replays return the stored outcome and terminal lock sweeps
    apply. Returns None when the rule does not apply; `_finish` then keeps its
    existing behaviour for any partially present state.
    """
    generation = str(UUID(generation))
    key = _event_id(generation, "absence-reconciled")
    with _lock(store, generation):
        previous = _event(store, key)
        if previous is not None:
            if previous.get("path") != str(path):
                raise StoreConflict("absence-path-changed")
            return previous
        plan = _event(store, _event_id(generation, "planned"))
        if (plan is None or plan.get("type") != "retirement-planned"
                or plan.get("generation_id") != generation
                or plan.get("source") != str(path)):
            raise StoreConflict("retirement-parameters-changed")
        if (_event(store, _event_id(generation, "retired")) is not None
                or not _planned_paths_absent(path, plan, covers)):
            return None
        claim = _preservation_claim(store, plan)
        removing = _event(store, _event_id(generation, "removing")) is not None
        with store.connection(write=True) as connection:
            if not _planned_paths_absent(path, plan, covers):
                return None
            admission = connection.execute(
                "SELECT path,state FROM generation_admissions WHERE generation_id=?",
                (generation,),
            ).fetchone()
            if (admission is None or admission["path"] != str(path)
                    or admission["state"] != "closed"):
                raise StoreConflict("retirement-admission-changed")
            evidence = {
                "generation_id": generation, "cleanup_authorized": False,
                "type": PLANNED_ABSENCE_TYPE, "status": "source-absent-reconciled",
                "outcome": PLANNED_ABSENCE_OUTCOME, "path": str(path),
                "container": plan["container"], "git_directory": plan["git_directory"],
                "removal_journaled": removing, **claim,
            }
            store._event(connection, key, evidence)
            released = connection.execute(
                "DELETE FROM generation_admissions "
                "WHERE generation_id=? AND path=? AND state='closed'",
                (generation, str(path)),
            )
            if released.rowcount != 1:
                raise StoreConflict("retirement-admission-changed")
        return evidence


def retire_worktree(
    store: LifecycleRegistry, path: Path, generation: str, archive: ArchiveTarget,
) -> dict[str, object]:
    """Retire controlled generations, or explicitly recover fully admitted owners."""
    repo, base, root = archive.repository, archive.base_branch, archive.root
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
            with DirectoryHandle(path):
                plan = _new_plan(store, path, generation, archive)
        if (plan.get("type") != "retirement-planned"
                or plan.get("generation_id") != generation
                or (plan["source"], plan["repo"], plan["base"], plan["output_root"])
                != (str(path), repo, base, str(root))):
            raise StoreConflict("retirement-parameters-changed")
        return _finish(store, path, generation, plan, root)
