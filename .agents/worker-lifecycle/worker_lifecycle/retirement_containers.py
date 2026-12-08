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
import subprocess
import time
from uuid import NAMESPACE_URL, uuid5

from .enrollment import _git_directory
from .interrupted_removal import restore_git_link
from .storage import LifecycleRegistry, StoreCapacity, StoreConflict

CONTAINER_PREFIXES = (".lifecycle-retire-", ".legacy-retire-")
REMOVED = "retirement-staging-removed"
EMPTY_MIN_AGE_SECONDS = 3600
# Refusals of the journaled retirement that a deletion-only tree may still resolve.
RESOLVABLE_REASONS = frozenset({"private-worktree-changed",
                                "interrupted-removal-content-changed"})
# Outcome statuses of an escalated refusal (legacy_staging.OPERATOR_REVIEW and repeat).
REFUSED_STATUSES = frozenset({"needs-operator-review", "already-escalated"})
DELETION_ONLY = "deletion-only-remote-contained"
EMPTY_CONTAINER = "empty-container"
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


def _details(container: str, plan: dict | None, reason: str) -> dict:
    details = {"container": container, "reason": reason}
    generation = (plan or {}).get("generation_id")
    if isinstance(generation, str):
        details["generation_id"] = generation
    return details


def _removed(store: LifecycleRegistry, info: os.stat_result, details: dict) -> dict:
    """Journal one removal; a failed write stays unrecorded and is reported."""
    key = str(uuid5(NAMESPACE_URL, "aidevops:staging-removed:"
                    f"{details['container']}:{info.st_dev}:{info.st_ino}"))
    outcome: dict[str, object] = {"path": details["container"], "status": "removed",
                                  "reason": details["reason"]}
    try:
        with store.connection(write=True) as connection:
            store._event(connection, key, {"type": REMOVED, **details})
    except (sqlite3.Error, StoreCapacity, StoreConflict, OSError):
        outcome["journal"] = "unrecorded"
    return outcome


def _owned(path: Path, info: os.stat_result, plan: dict | None) -> bool:
    """A real directory of ours, named as a container and bound to its plan's inode."""
    if not (container_name(path.name) and stat.S_ISDIR(info.st_mode)
            and info.st_uid == os.geteuid()):
        return False
    return plan is None or _expected_inode(plan) in (None, info.st_ino)


def _empty_removable(path: Path, info: os.stat_result, plan: dict | None) -> bool:
    if not _owned(path, info, plan):
        return False
    if plan is None:
        return time.time() - info.st_mtime >= EMPTY_MIN_AGE_SECONDS
    return _admin_gone(plan)


def remove_empty(store: LifecycleRegistry, container: str,
                 plan: dict | None = None) -> dict | None:
    """`rmdir` an empty private container and journal it; None when not eligible.

    Never recursive: a non-empty directory, a symlink or a foreign-owned path is
    left untouched and falls back to the caller's existing report.
    """
    path = Path(container)
    outcome: dict | None = None
    try:
        info = path.lstat()
        if _empty_removable(path, info, plan):
            path.rmdir()  # Refuses a non-empty directory and a symlink.
            outcome = _removed(store, info, _details(container, plan, EMPTY_CONTAINER))
    except FileNotFoundError:
        outcome = {"path": container, "status": "already-absent"}
    except OSError:
        pass
    return outcome


def finish_retired(store: LifecycleRegistry, plan: dict) -> dict:
    """Result fields for a retired generation's container, finishing a failed `rmdir`."""
    container = plan["container"]
    if os.path.lexists(container) and remove_empty(store, container, plan) is None:
        return {"container_cleanup_pending": True}
    return {}


def _linked_to_plan(tree: Path, plan: dict) -> None:
    """Require tree, `.git` link and plan to name one administration entry."""
    admin = Path(plan["git_directory"])
    if admin.parent != Path(plan["common"]) / "worktrees" or not admin.is_dir():
        raise ValueError("staging-administration-not-in-common-repository")
    if _git_directory(tree) != admin:
        raise ValueError("staging-administration-mismatch")


def _deletion_only(git: Callable[..., str], tree: Path) -> bool:
    """True when every Git-visible change is a deletion; untracked paths are not."""
    status = git("-C", str(tree), "status", "--porcelain=v1", "-z",
                 "--untracked-files=all", "--ignore-submodules=none")
    return all(entry[:2] in _DELETION_CODES and entry[2:3] == " "
               for entry in status.split("\0") if entry)


def _remote_contained(git: Callable[..., str], tree: Path) -> bool:
    """True when HEAD resolves and a remote-tracking ref contains it."""
    git("-C", str(tree), "rev-parse", "--verify", "--quiet", "HEAD^{commit}")
    listed = git("-C", str(tree), "for-each-ref", "--contains", "HEAD", "--count=1",
                 "--format=%(refname)", "refs/remotes")
    return bool(listed.strip())


def _published_deletions(git: Callable[..., str], tree: Path, plan: dict) -> bool:
    admin = Path(plan["git_directory"])
    if not os.path.lexists(tree / ".git") and admin.is_dir():
        # An interrupted native removal deletes `.git` early; the backlink binds it.
        restore_git_link(tree, admin)
    _linked_to_plan(tree, plan)
    return _deletion_only(git, tree) and _remote_contained(git, tree)


def _tree_removed(store: LifecycleRegistry, path: Path, info: os.stat_result,
                  plan: dict) -> dict | None:
    """Close out a removed private tree: `rmdir` the container and journal it."""
    if os.path.lexists(path / "tree"):
        return None
    details = _details(str(path), plan, DELETION_ONLY)
    try:
        path.rmdir()
    except OSError:
        return {"path": str(path), "status": "removed", "reason": DELETION_ONLY,
                "container_cleanup_pending": True}
    return _removed(store, info, details)


def resolve_deletion_only(store: LifecycleRegistry, container: str,
                          plan: dict) -> dict | None:
    """Finish a refused private tree whose only changes are published deletions.

    Returns the outcome after removing it, or None when the evidence does not hold
    (the caller keeps its operator-review report). Errors from Git or the
    filesystem propagate to the caller, which treats them as "not resolved".
    """
    from .retirement import _git  # Deferred: retirement imports this module.

    path = Path(container)
    tree = path / "tree"
    info = path.lstat()
    outcome = None
    if _owned(path, info, plan) and stat.S_ISDIR(tree.lstat().st_mode):
        if _published_deletions(_git, tree, plan):
            _git("--git-dir", plan["common"], "worktree", "remove", "--force", str(tree))
            outcome = _tree_removed(store, path, info, plan)
    return outcome


def resolve_refused(store: LifecycleRegistry, container: str, entry: tuple,
                    outcome: dict) -> dict:
    """Let deletion-only, remote-contained evidence finish an escalated refusal.

    Only a journaled retirement refused for a changed private tree qualifies; any
    failure or unmet evidence keeps the operator-review outcome (GH#41958).
    """
    kind, plan = entry
    refused = (outcome.get("reason") in RESOLVABLE_REASONS
               and outcome.get("status") in REFUSED_STATUSES)
    resolved = None
    try:
        if kind == "retirement-planned" and refused:
            resolved = resolve_deletion_only(store, container, plan)
    except (ValueError, OSError, sqlite3.Error, subprocess.SubprocessError):
        pass
    return outcome if resolved is None else resolved


def tree_without_administration(container: str, plan: dict, outcome: dict,
                                error: BaseException) -> bool:
    """A surviving private tree whose recorded Git administration is gone."""
    if outcome.get("status") != "retained" or not isinstance(error, FileNotFoundError):
        return False
    return (os.path.lexists(Path(container) / "tree")
            and not os.path.lexists(plan["git_directory"]))
