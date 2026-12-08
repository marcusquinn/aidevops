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
import tempfile
from uuid import UUID

from .archive_path import validate_archive_path
from .cleanup_plan import _runs, never_owned_authorized, prepare_cleanup
from .cleanup_policy import CleanupEvidence, PullRequestState
from .directory_handle import DirectoryHandle
from .filesystem import validate_private_path as _private
from .interrupted_removal import (
    BOUNDARY, native_timeout, removal_started, require_removable, restore_git_link,
    validation_boundary,
)
from .enrollment import (
    MARKER, GenerationEnrollment, _directory_inode, _git_directory, _read_marker,
)
from .preservation import (
    SCRIPTS, _run, inherit_operation_lock, preserve_wip, snapshot_matches,
    verify_preservation,
)
from .reclaim.branch import branch_prs
from .reclaim.decision import _preservable
from .reclaim.host import nothing_to_lose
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


def pull_request_state(prs: list[dict] | None) -> tuple[PullRequestState, list[int]]:
    """Fold a branch's pull requests into one policy state and their numbers.

    ``None`` (an unreadable or malformed lookup) is ``unknown``, never absence;
    any state other than OPEN, CLOSED or MERGED is ``unknown`` too.
    """
    if prs is None:
        return "unknown", []
    numbers = sorted(pr["number"] for pr in prs)
    states = {pr["state"] for pr in prs}
    if not prs:
        return "none", numbers
    if "OPEN" in states:
        return "open", numbers
    if states == {"MERGED"}:
        return "merged", numbers
    if states <= {"MERGED", "CLOSED"}:
        return "closed", numbers
    return "unknown", numbers


def _generation_verified(store: LifecycleRegistry, path: Path, generation: str) -> bool:
    try:
        return GenerationEnrollment(store).inspect(path) == generation
    except (ValueError, OSError):
        return False


def finished_evidence(
    store: LifecycleRegistry, path: Path, generation: str, slug: str,
    cache: dict, timeout: int = 60,
) -> tuple[CleanupEvidence, dict[str, object]]:
    """Collect the registry's proof that a PR-bound tree is finished (GH#41980).

    Reads only: the enrolled generation, closed admission, bound runs, the tree's
    own PRs (``reclaim.branch.branch_prs`` through the pass-shared ``cache``, so
    an unreadable or budget-limited lookup is ``unknown`` and holds) and its
    local Git state. No name shape or idle window is consulted. The PR lookup
    runs first and the Git reads only for a finished PR, so held trees cost one
    cached call.

    A never-owned generation has no run to end: its recorded never-bound
    authorization (closed admission, no binding, no creation receipt) stands in
    for ``ended``, and unregistered writers are not inferred (GH#41439). Registered
    writers are quiescent exactly when admission is closed and every run ended;
    the archive snapshot comparison in `_relocate_source` retains a changed tree.
    """
    state, numbers = pull_request_state(branch_prs(path, slug, cache, timeout))
    detail: dict[str, object] = {"pull_request": state, "pull_requests": numbers}
    if state not in ("merged", "closed"):
        return CleanupEvidence(pull_request=state), detail
    with store.connection() as connection:
        admission = connection.execute(
            "SELECT state FROM generation_admissions WHERE generation_id=?",
            (generation,),
        ).fetchone()
    rows = _runs(store, generation)
    never_owned = not rows and never_owned_authorized(store, generation)
    if rows:
        run_states = tuple("ended" if row["state"] == "ended" else "alive" for row in rows)
    else:
        run_states = ("ended",) if never_owned else ()
    closed = admission is not None and admission["state"] == "closed"
    clean, local = nothing_to_lose(path, timeout=timeout)
    preservation = "verified" if clean else "required" if _preservable(local) else "unknown"
    detail["local_state"] = local
    return CleanupEvidence(
        generation_verified=_generation_verified(store, path, generation),
        admission_closed=closed,
        ownership_complete=never_owned or (bool(rows) and all(row["admitted"] for row in rows)),
        writers_quiescent=closed and bool(run_states) and all(s == "ended" for s in run_states),
        run_states=run_states,
        inventory_complete=preservation != "unknown",
        preservation=preservation,
        pull_request=state,
    ), detail
