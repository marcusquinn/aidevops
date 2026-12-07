"""Registry-owned convergence of private retirement containers (GH#41958).

A private container (`.lifecycle-retire-*`, `.legacy-retire-*`) is created by the
registry's own retirement and normally removed by it. Interrupted retirements leave
two kinds of residue, each with one bounded rule here, and no rule ever deletes
recursively:

* An empty container holds nothing. `rmdir` removes it and refuses a non-empty
  directory by construction, so a retirement that is still moving its tree in can
  never lose data. A journaled container must first have lost its Git administration
  (a live retirement still holds it); an unjournaled one must be older than
  `EMPTY_MIN_AGE_SECONDS`, which keeps clear of `mkdtemp` -> journal.
* A private tree whose Git-visible state is deletions only, with HEAD contained in a
  remote-tracking ref, holds nothing that is not already published. Native
  `git worktree remove --force` (one force never overrides a Git lock) may finish it.
  Anything else, including untracked content or a tree without Git administration,
  is never removed here.

The journal event carries no timestamp: replaying the same event id must produce the
same payload.
"""

from __future__ import annotations

from collections.abc import Callable
import os
from pathlib import Path
import sqlite3
import stat
import time
from uuid import NAMESPACE_URL, UUID, uuid5

from .enrollment import _directory_inode
from .interrupted_removal import BOUNDARY, validation_boundary
from .storage import LifecycleRegistry, StoreCapacity, StoreConflict

CONTAINER_PREFIXES = (".lifecycle-retire-", ".legacy-retire-")
REMOVED = "retirement-staging-removed"
EMPTY_MIN_AGE_SECONDS = 3600
# Refusals of the journaled retirement that a deletion-only tree may still resolve.
RESOLVABLE_REASONS = frozenset({"private-worktree-changed",
                                "interrupted-removal-content-changed"})
DELETION_ONLY = "deletion-only-remote-contained"
# `git status --porcelain` codes: staged deletion or worktree deletion, nothing else.
_DELETION_CODES = frozenset({" D", "D "})


def container_name(name: str) -> bool:
    """True when `name` is a private retirement container directory name."""
    return name.startswith(CONTAINER_PREFIXES)


def _expected_inode(plan: dict) -> int | None:
    identity = plan.get("container_identity")
    if isinstance(identity, list) and len(identity) == 2:
        return identity[1]
    return identity if isinstance(identity, int) else None


def _admin_gone(plan: dict) -> bool:
    """A live retirement still holds its Git administration; its absence ends it."""
    admin = plan.get("git_directory", plan.get("admin"))
    return isinstance(admin, str) and not os.path.lexists(admin)


def _event_present(store: LifecycleRegistry, generation: str, phase: str) -> bool:
    key = str(uuid5(UUID(generation), f"retirement-{phase}"))
    with store.connection() as connection:
        return connection.execute(
            "SELECT 1 FROM events WHERE event_id=?", (key,)).fetchone() is not None


def _retirement_in_progress(store: LifecycleRegistry, plan: dict | None) -> bool:
    """True while a journaled removal has started but `worktree-retired` is unrecorded.

    The container is the only handle that lets the owning retirement release its
    admission and record `worktree-retired`; removing it first strands the
    generation (GH#41958). A read failure is treated as in-progress, so an
    unreadable journal never authorizes deletion.
    """
    if not isinstance(plan, dict):
        return False
    generation = plan.get("generation_id")
    if not isinstance(generation, str):
        return False
    try:
        return (_event_present(store, generation, "removing")
                and not _event_present(store, generation, "retired"))
    except (sqlite3.Error, OSError):
        return True


def _journal(store: LifecycleRegistry, container: str, info: os.stat_result, plan: dict | None,
             reason: str) -> bool:
    """Record one removal; a failed write stays unrecorded and is reported."""
    key = str(uuid5(NAMESPACE_URL,
                    f"aidevops:staging-removed:{container}:{info.st_dev}:{info.st_ino}"))
    payload: dict[str, object] = {"type": REMOVED, "container": container, "reason": reason}
    if plan is not None and isinstance(plan.get("generation_id"), str):
        payload["generation_id"] = plan["generation_id"]
    try:
        with store.connection(write=True) as connection:
            store._event(connection, key, payload)
    except (sqlite3.Error, StoreCapacity, StoreConflict, OSError):
        return False
    return True


def remove_empty(store: LifecycleRegistry, container: str, plan: dict | None = None,
                 now: float | None = None) -> dict | None:
    """`rmdir` an empty private container and journal it; None when not eligible.

    Never recursive: a non-empty directory, a symlink or a foreign-owned path is
    left untouched and falls back to the caller's existing report.
    """
    path = Path(container)
    if not container_name(path.name):
        return None
    try:
        info = path.lstat()
    except FileNotFoundError:
        return {"path": container, "status": "already-absent"}
    except OSError:
        return None
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid():
        return None
    if plan is None:
        if (time.time() if now is None else now) - info.st_mtime < EMPTY_MIN_AGE_SECONDS:
            return None
    else:
        expected = _expected_inode(plan)
        if (expected is not None and expected != info.st_ino) or not _admin_gone(plan):
            return None
        # A mid-removal retirement must finish its journal first; the retry then
        # records `worktree-retired` and removes the container itself (GH#41958).
        if _retirement_in_progress(store, plan):
            return None
    try:
        path.rmdir()  # Refuses a non-empty directory and a symlink.
    except FileNotFoundError:
        return {"path": container, "status": "already-absent"}
    except OSError:
        return None
    outcome: dict[str, object] = {"path": container, "status": "removed",
                                  "reason": "empty-container"}
    if not _journal(store, container, info, plan, "empty-container"):
        outcome["journal"] = "unrecorded"
    return outcome


def _linked_to_plan(tree: Path, plan: dict, git_directory: Callable[[Path], Path]) -> Path:
    """Return the administration only when tree, link and plan name the same entry."""
    admin = Path(plan["git_directory"])
    common = Path(plan["common"])
    if admin.parent != common / "worktrees" or not admin.is_dir():
        raise ValueError("staging-administration-not-in-common-repository")
    if git_directory(tree) != admin:
        raise ValueError("staging-administration-mismatch")
    return admin


def _deletion_only(git: Callable[..., str], tree: Path) -> bool:
    """True when every Git-visible change is a deletion; untracked paths are not."""
    status = git("-C", str(tree), "status", "--porcelain=v1", "-z",
                 "--untracked-files=all", "--ignored=matching", "--ignore-submodules=none")
    for entry in filter(None, status.split("\0")):
        if entry[:2] not in _DELETION_CODES or entry[2:3] != " ":
            return False
    # `assume-unchanged` / `skip-worktree` hide tracked edits from status.
    flags = git("-C", str(tree), "ls-files", "-v", "-z")
    return all(entry[:1] == "H" for entry in filter(None, flags.split("\0")))


def _remote_contained(git: Callable[..., str], tree: Path) -> bool:
    """True when HEAD resolves and a remote-tracking ref contains it."""
    git("-C", str(tree), "rev-parse", "--verify", "--quiet", "HEAD^{commit}")
    listed = git("-C", str(tree), "for-each-ref", "--contains", "HEAD", "--count=1",
                 "--format=%(refname)", "refs/remotes")
    return bool(listed.strip())


def resolve_deletion_only(store: LifecycleRegistry, container: str, plan: dict,
                          git: Callable[..., str],
                          git_directory: Callable[[Path], Path],
                          restore_link: Callable[[Path, Path], None],
                          before_remove: Callable[[], None] | None = None) -> dict | None:
    """Finish a refused private tree whose only changes are published deletions.

    Returns the outcome after removing it, or None when the evidence does not hold
    (the caller keeps its operator-review report). Errors from Git or the
    filesystem propagate to the caller, which treats them as "not resolved".
    """
    path = Path(container)
    tree = path / "tree"
    info = path.lstat()
    expected = _expected_inode(plan)
    if (not container_name(path.name) or not stat.S_ISDIR(info.st_mode)
            or info.st_uid != os.geteuid()
            or (expected is not None and expected != info.st_ino)
            or not stat.S_ISDIR(tree.lstat().st_mode)):
        return None
    admin = Path(plan["git_directory"])
    # Path agreement alone does not prove identity: a copied tree can keep the
    # `.git` backlink and pass as the plan's directory (GH#41958). Bind the tree,
    # its Git administration and the common repository before touching anything.
    if (not admin.is_dir()
            or _directory_inode(tree) != plan["directory_identity"]
            or _directory_inode(admin) != plan["git_identity"]
            or _directory_inode(Path(plan["common"])) != plan["common_identity"]):
        return None
    if not os.path.lexists(tree / ".git"):
        # Interrupted native removal deletes `.git` early; the backlink binds it.
        restore_link(tree, admin)
    _linked_to_plan(tree, plan, git_directory)
    boundary = validation_boundary()
    if not _deletion_only(git, tree) or not _remote_contained(git, tree):
        return None
    if before_remove is not None:
        before_remove()
    generation = plan["generation_id"]
    # Journal a resumable removal first: the owning retirement then releases
    # admission, records `worktree-retired` and removes the container (GH#41958).
    if not _event_present(store, generation, "removing"):
        with store.connection(write=True) as connection:
            store._event(connection, str(uuid5(UUID(generation), "retirement-removing")), {
                "type": "retirement-removing", "generation_id": generation,
                BOUNDARY: boundary})
    # Narrow the evidence-to-removal window. `--force` is needed because Git treats
    # deleted tracked files as dirty; writers outside admission stay a bounded exposure.
    if not _deletion_only(git, tree):
        return None
    git("--git-dir", plan["common"], "worktree", "remove", "--force", str(tree))
    if os.path.lexists(tree):
        return None
    return {"path": container, "status": "removed", "reason": DELETION_ONLY,
            "container_cleanup_pending": True}
