# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Host observation and removal mechanics for the finished-worktree reclaim pass.

Every reader here reports unavailability rather than an optimistic default.
Ownership is observed through the lifecycle registry (``reclaim.owners``); this
module scans no host processes.
"""

from __future__ import annotations

from collections.abc import Callable
import os
from pathlib import Path
import shutil
import subprocess  # nosec B404 -- fixed git and gh invocations only.
from typing import Union

from .trash import move_to_trash

# Git reads these before -C, so an inherited value would silently redirect every
# repository question at another checkout.
GIT_REDIRECTS = (
    "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_CEILING_DIRECTORIES", "GIT_NAMESPACE",
)


def _environment() -> dict[str, str]:
    # No optional locks: a status refresh would rewrite the index, resetting the
    # idle clock that review worktrees are judged by and racing a live writer.
    environment = {name: value for name, value in os.environ.items()
                   if name not in GIT_REDIRECTS}
    environment["GIT_OPTIONAL_LOCKS"] = "0"
    return environment


Timeout = Union[int, Callable[[], int]]  # noqa: UP007 -- runtime alias, Python < 3.10.


def run(command: list[str], timeout: Timeout = 60) -> tuple[int, str]:
    """Return the exit status and stripped stdout, never raising on failure.

    A callable ``timeout`` is read just before the command starts, so a budget
    shared by several commands is refreshed for each; below one second the
    command is not started and reports failure (no proof, never optimistic).
    """
    seconds = int(timeout()) if callable(timeout) else timeout
    if callable(timeout) and seconds < 1:
        return 1, ""
    try:
        completed = subprocess.run(  # nosec B603 -- argument vector, no shell.
            command, capture_output=True, text=True, timeout=max(seconds, 1),
            check=False, env=_environment(),
        )
    except (OSError, subprocess.SubprocessError):
        return 1, ""
    return completed.returncode, completed.stdout.strip()


def _git_executable() -> str:
    """The cached native Git; the PATH name only when it cannot be resolved.

    Imported lazily: ``wip_ref`` depends on modules that import this package.
    """
    from ..wip_ref import native_git  # Deferred: avoids an import cycle.
    try:
        return native_git()
    except ValueError:
        return "git"


def git(path: Path, *arguments: str, timeout: Timeout = 60) -> tuple[int, str]:
    return run([_git_executable(), "-C", str(path), *arguments], timeout=timeout)


# Marker written by full-loop-helper-merge-cleanup.sh to defer cleanup to a
# supervisor; framework state, not work. Porcelain status of it when untracked.
DEFERRED_MARKER = ".agents/.full-loop-cleanup-deferred"
DEFERRED_MARKER_STATUS = f"?? {DEFERRED_MARKER}"
# Removal-time compare-and-swap refusal: the evidence fingerprint recorded at
# judgement no longer matches the tree (GH#38348). Reported unprefixed.
EVIDENCE_CHANGED = "evidence-changed"
# Removal-time budget floor: the live pass budget was spent before or during the
# checks, so the tree is retried next pass (GH#41855). Also reported unprefixed:
# exhaustion is not a changed proof.
BUDGET_EXHAUSTED = "budget-exhausted"


def nothing_to_lose(path: Path, *, timeout: int = 60,
                    remaining: Callable[[], int] | None = None) -> tuple[bool, str]:
    """Confirm no uncommitted, untracked, or unpushed work exists in the worktree.

    Untracked and submodule reporting are requested explicitly: repository or
    global configuration can otherwise suppress exactly the files that removal
    would discard. Ignored build artifacts stay excluded and expected.

    With ``remaining`` (the live pass budget), each command is bounded by the
    smaller of ``timeout`` and what is left when it starts; a spent budget makes
    that command unreadable, which refuses. The caller names the spent budget.
    """
    bound: Timeout = (timeout if remaining is None
                      else lambda: min(timeout, int(remaining())))
    status, dirty = git(path, "status", "--porcelain", "-z", "--untracked-files=all",
                        "--ignore-submodules=none", timeout=bound)
    if status != 0:
        return False, "status-unreadable"
    if not state_verdict(dirty, "0")[0]:
        return False, "uncommitted-changes"
    status, unpushed = git(path, "rev-list", "--count", "HEAD", "--not", "--remotes",
                           timeout=bound)
    if status != 0:
        return False, "unpushed-state-unreadable"
    return state_verdict(dirty, unpushed)


def state_verdict(dirty: str, unpushed: str) -> tuple[bool, str]:
    """Judge already-read porcelain status (``-z``) and unpushed count.

    Lets a caller that holds both outputs (the evidence fingerprint reads the
    same commands) decide without running Git again.
    """
    # Only the untracked deferral marker is framework state; a tracked change to
    # that path reports a different status code and still refuses.
    if any(entry and entry != DEFERRED_MARKER_STATUS for entry in dirty.split("\0")):
        return False, "uncommitted-changes"
    if not unpushed.isdigit():
        return False, "unpushed-state-unreadable"
    return (unpushed == "0"), ("nothing-to-lose" if unpushed == "0"
                               else f"unpushed-commits-{unpushed}")


def _registered_worktree(metadata: Path, marker: Path) -> bool:
    """Confirm Git registers this metadata directory as a linked worktree.

    A main checkout created with `--separate-git-dir` has the same `.git` file
    shape, so only the `worktrees/` parent and the back-pointer Git writes there
    distinguish a linked worktree from it.
    """
    if metadata.parent.name != "worktrees":
        return False
    try:
        back = Path((metadata / "gitdir").read_text(encoding="utf-8").strip())
    except OSError:
        return False
    if not back.is_absolute():
        # Git resolves a relative back-pointer against the metadata directory;
        # resolving it against the process directory would refuse a valid worktree.
        back = metadata / back
    return back.resolve() == marker.resolve()


def metadata_directory(path: Path) -> Path | None:
    """Resolve a linked worktree's metadata directory from its `.git` file.

    A main checkout has a `.git` directory, not a file, and is never a candidate.
    """
    marker = path / ".git"
    if not marker.is_file():
        return None
    try:
        content = marker.read_text(encoding="utf-8").strip()
    except OSError:
        return None
    prefix = "gitdir:"
    if not content.startswith(prefix):
        return None
    metadata = Path(content[len(prefix):].strip())
    if not metadata.is_absolute():
        # Git permits a relative pointer; reading it from elsewhere would check
        # the wrong directory for locks and registration.
        metadata = (path / metadata).resolve()
    return metadata if _registered_worktree(metadata, marker) else None


def locked(path: Path) -> bool:
    """Report whether Git holds an explicit lock on this linked worktree."""
    metadata = metadata_directory(path)
    return metadata is not None and (metadata / "locked").exists()


def _removal_blocked(path: Path, verify: Callable[[Path], tuple[bool, str]],
                     owner: Callable[[Path], str | None]) -> str | None:
    """Re-check ownership and state at the last moment, naming the first blocker."""
    # Identity first: ownership and repository state mean nothing until the path
    # is known to be a removable linked worktree.
    identity = ((metadata_directory(path) is None, "not-a-linked-worktree"),
                (locked(path), "worktree-locked"))
    blocked = next((reason for failed, reason in identity if failed), None)
    if blocked is not None:
        return blocked
    reason = owner(path)
    if reason is not None:
        return "owners-appeared" if reason == "owner-alive" else reason
    clean, detail = verify(path)
    if clean:
        return None
    return (detail if detail in (EVIDENCE_CHANGED, BUDGET_EXHAUSTED)
            else f"changed-{detail}")


def _retire_to_trash(path: Path) -> bool:
    """Rename a verified tree into the trash and drop its Git registration.

    The rename is O(1) whatever the tree's size (GH#41612); the reaper deletes
    the files later. Only this tree's admin directory is dropped, which is what
    ``git worktree prune`` does for one missing entry, so the name is free for
    a new worktree at once without pruning every other missing registration in
    the repository (some may sit on an unmounted volume). If that fails, the
    pass-end prune of this repository drops the registration.
    """
    metadata = metadata_directory(path)
    if metadata is None or metadata.parent.name != "worktrees":
        return False
    if move_to_trash(path) is None:
        return False
    shutil.rmtree(metadata, ignore_errors=True)
    return True


def retire_verified(path: Path) -> tuple[bool, str]:
    """Retire a tree the caller already verified (GH#41717 merged-branch clean).

    Refuses locked worktrees and anything that is not a registered linked
    worktree; the caller owns every state, ownership and lease check. On any
    refusal or rename failure the tree is untouched so the caller falls back to
    ``git worktree remove``, never to a direct delete.
    """
    if metadata_directory(path) is None:
        return False, "not-a-linked-worktree"
    if locked(path):
        return False, "worktree-locked"
    if not _retire_to_trash(path):
        return False, "rename-failed"
    gone = not os.path.lexists(path)
    return gone, "retired" if gone else "removal-incomplete"


def remove(path: Path, verify: Callable[[Path], tuple[bool, str]],
           owner: Callable[[Path], str | None]) -> tuple[bool, str]:
    """Remove one worktree, re-verifying ownership and state immediately first.

    ``verify`` re-runs the caller's state checks and ``owner`` re-reads the
    registry, so a run admitted or an edit landing between judgement and
    deletion still refuses. A verified tree is renamed into the same-filesystem
    trash for the background reaper; only when that rename cannot happen does
    the per-file forced removal run. Forced removal is retained because ignored
    build artifacts are expected and Git refuses them otherwise; it is reached
    only after a fresh clean verdict.
    """
    blocked = _removal_blocked(path, verify, owner)
    if blocked is not None:
        return False, blocked
    if _retire_to_trash(path):
        gone = not os.path.lexists(path)
        return gone, "removed" if gone else "removal-incomplete"
    status, _ = git(path, "worktree", "remove", "--force", str(path))
    if status != 0 and path.exists():
        try:
            shutil.rmtree(path)
        except OSError as error:
            return False, f"removal-failed-{error.errno}"
    return (not path.exists()), ("removed" if not path.exists() else "removal-incomplete")


def free_bytes(path: Path) -> int | None:
    """Report free bytes on the filesystem holding ``path``, or None if unreadable."""
    try:
        stats = os.statvfs(path)
    except OSError:
        return None
    return stats.f_bavail * stats.f_frsize


def common_directory(path: Path) -> Path | None:
    """Resolve the repository whose worktree metadata needs pruning after removal."""
    status, common = git(path, "rev-parse", "--path-format=absolute", "--git-common-dir")
    return Path(common) if status == 0 and common else None
