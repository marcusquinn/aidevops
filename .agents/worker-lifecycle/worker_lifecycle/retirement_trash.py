"""Journal and identity checks for trash-rename retirement (GH#42504).

`retirement.py` orchestrates the rename; these checks bind each step to its
plan. Owner evidence and the admission release are shared with the legacy
private-container path. Legacy recovery validates ownership and Git evidence
before quarantining one explicit entry outside the reaper (GH#43004).
"""

from __future__ import annotations

import os
from pathlib import Path
import re
import stat
import tempfile
import unicodedata

from .cleanup_plan import _runs, never_owned_authorized
from .directory_handle import DirectoryHandle
from .enrollment import _directory_inode, _git_directory, native_git
from .preservation import _run, require_recoverable_admin_locks, require_recoverable_git_locks
from .retirement_locks import event_id as _event_id
from .storage import LifecycleRegistry, StoreConflict
from .trash import (
    RESERVED_NAMES, TRASH_NAME, _present, _require_plain_base, pending_retirement,
    require_trash_destination, trash_entry, trash_root,
)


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


def _entry_key(name: str) -> str:
    """Conservatively refuse case and normalization aliases on every volume."""
    return unicodedata.normalize("NFD", name.casefold())


def _check_tracked_entry(command: list[str], entry_name: str) -> None:
    target = _entry_key(entry_name)
    staged = _run([*command, "ls-files", "-z", "--", f":(icase,literal){TRASH_NAME}"], timeout=10)
    for path in staged.split("\0"):
        if not path:
            continue
        _, separator, nested = path.partition("/")
        if not separator or _entry_key(nested.partition("/")[0]) == target:
            raise ValueError("tracked-nested-trash")

    # ls-tree lacks icase pathspecs. Inspect only the top level and each
    # matching root's immediate children, using Git's actual tree spelling.
    roots = _run([*command, "ls-tree", "-z", "HEAD"], timeout=10)
    for record in roots.split("\0"):
        metadata, _, root = record.partition("\t")
        if _entry_key(root) != TRASH_NAME:
            continue
        if metadata.split(" ")[1:2] != ["tree"]:
            raise ValueError("tracked-nested-trash")
        children = _run([*command, "ls-tree", "-z", "--name-only", f"HEAD:{root}"], timeout=10)
        if any(_entry_key(name) == target for name in children.split("\0")):
            raise ValueError("tracked-nested-trash")


def _untracked_outer(outer: Path, entry_name: str) -> Path:
    """Require a linked outer tree and no tracked target entry in HEAD or the index.

    Only the target entry is probed (GH#43534): a sibling an old commit tracked
    under the trash root is never moved, so it must not strand an untracked
    entry. Compare names as data, never as globs or pathspec magic.
    The trash root itself must be
    untracked or a tracked tree: a tracked file, symlink or gitlink there
    still refuses.
    """
    if (not entry_name or entry_name in (".", "..")
            or "/" in entry_name or "\0" in entry_name):
        raise ValueError("invalid-or-guarded-nested-entry")
    admin = _git_directory(outer)
    git = native_git(os.environ.copy())
    if not git:
        raise ValueError("git-unavailable")
    _check_tracked_entry([git, "-C", str(outer)], entry_name)
    return admin.parent


def _require_stale_link(entry: Path, admins: Path) -> None:
    """Recognize only Git's absolute linked-tree file, never probe an arbitrary path."""
    link = entry / ".git"
    if not stat.S_ISREG(link.lstat().st_mode):
        raise ValueError("invalid-nested-git-link")
    with os.fdopen(os.open(link, os.O_RDONLY | os.O_NOFOLLOW), "rb") as stream:
        raw = stream.read(4097)
    prefix = b"gitdir: " + os.fsencode(admins) + b"/"
    name = raw.removeprefix(prefix).removesuffix(b"\n")
    if (len(raw) > 4096 or raw != prefix + name + b"\n"
            or not re.fullmatch(rb"[^/\n]+", name) or _present(admins / os.fsdecode(name))):
        raise ValueError("nested-git-link-not-stale")


def _require_private(path: Path, device: int, forbidden: int = 0o077) -> None:
    info = path.lstat()
    if (not stat.S_ISDIR(info.st_mode) or info.st_dev != device
            or info.st_uid != os.getuid() or info.st_mode & forbidden):
        raise ValueError("private-same-device-directory-required")


def _recovery_outer(base: Path, entry: Path, recovery: Path) -> Path:
    """Only direct children of an actual managed outer tree are eligible."""
    _require_plain_base(base)
    _require_plain_base(recovery)
    root, outer = entry.parent, entry.parent.parent
    if root != trash_root(outer) or outer.parent != base or recovery.is_relative_to(base):
        raise ValueError("invalid-nested-trash-path")
    if outer.name in RESERVED_NAMES or outer.name == ".." or not stat.S_ISDIR(outer.lstat().st_mode):
        raise ValueError("invalid-outer-worktree")
    device = base.stat().st_dev
    # A legacy source root `git checkout` created is 0755 (GH#43534). Integrity
    # only needs that no other user can add, rename or remove its entries, so
    # group/other write is refused while read is tolerated; the entry leaves
    # for a destination that must stay strictly owner-only.
    _require_private(root, device, forbidden=0o022)
    _require_private(recovery, device)
    return outer


def recover_nested(base: Path, entry: Path, recovery: Path) -> Path:
    """Quarantine one explicit legacy entry without ever making it reapable."""
    outer = _recovery_outer(base, entry, recovery)
    suffix = r"(?:[a-f0-9]{12}|[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})"
    info = entry.lstat()
    if (not re.fullmatch(r".+\." + suffix, entry.name) or not stat.S_ISDIR(info.st_mode)
            or info.st_dev != base.stat().st_dev or _present(pending_retirement(entry))):
        raise ValueError("invalid-or-guarded-nested-entry")
    with DirectoryHandle(entry) as source, DirectoryHandle(recovery) as destination:
        _require_stale_link(entry, _untracked_outer(outer, entry.name))
        if not source.matches_path() or not destination.matches_path() or _present(pending_retirement(entry)):
            raise ValueError("nested-recovery-evidence-changed")
        # A fresh private container avoids overwriting an earlier recovery.
        target = Path(tempfile.mkdtemp(dir=recovery, prefix="nested-")) / entry.name
        os.rename(entry, target)
    return target
