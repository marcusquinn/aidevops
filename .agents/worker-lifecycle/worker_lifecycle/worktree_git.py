# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only Git/PR/fingerprint probes and trash-rename executor for the registry.

Extracted from the retired reclaim package (GH#42621) so active registry
modules share fail-closed Git state checks and O(1) trash retirement without
carrying reclaim decision, sweep, or idle-window code.
"""

from __future__ import annotations

from collections.abc import Callable
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess  # nosec B404 -- fixed git and gh invocations only.
from typing import Union

from .trash import move_to_trash

__all__ = [
    "BUDGET_EXHAUSTED",
    "Budget",
    "DEFERRED_MARKER",
    "DEFERRED_MARKER_STATUS",
    "EVIDENCE_CHANGED",
    "GIT_REDIRECTS",
    "HEAD_LIMIT",
    "OBJECT_ID",
    "Timeout",
    "_commit_prs",
    "_detached_head",
    "_head_prs",
    "_preservable",
    "fingerprint",
    "fingerprint_state",
    "git",
    "locked",
    "metadata_directory",
    "nothing_to_lose",
    "retire_verified",
    "run",
    "state_verdict",
]

# Git reads these before -C, so an inherited value would silently redirect every
# repository question at another checkout.
GIT_REDIRECTS = (
    "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_CEILING_DIRECTORIES", "GIT_NAMESPACE",
)

# Marker written by full-loop-helper-merge-cleanup.sh to defer cleanup to a
# supervisor; framework state, not work. Porcelain status of it when untracked.
DEFERRED_MARKER = ".agents/.full-loop-cleanup-deferred"
DEFERRED_MARKER_STATUS = f"?? {DEFERRED_MARKER}"
# Compare-and-swap refusal: the evidence fingerprint changed during checks.
EVIDENCE_CHANGED = "evidence-changed"
# Budget floor: live pass budget spent before or during checks.
BUDGET_EXHAUSTED = "budget-exhausted"

HEAD_LIMIT = 100
OBJECT_ID = re.compile(r"[0-9a-f]{40,64}")
_UNPUSHED = "unpushed-commits-"

Timeout = Union[int, Callable[[], int]]  # noqa: UP007 -- runtime alias, Python < 3.10.
Budget = Callable[[], int]


def _environment() -> dict[str, str]:
    # No optional locks: a status refresh would rewrite the index and race a live writer.
    environment = {name: value for name, value in os.environ.items()
                   if name not in GIT_REDIRECTS}
    environment["GIT_OPTIONAL_LOCKS"] = "0"
    return environment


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
    """The cached native Git; the PATH name only when it cannot be resolved."""
    from .wip_ref import native_git  # Deferred: avoids an import cycle.
    try:
        return native_git()
    except ValueError:
        return "git"


def git(path: Path, *arguments: str, timeout: Timeout = 60) -> tuple[int, str]:
    return run([_git_executable(), "-C", str(path), *arguments], timeout=timeout)


def _preservable(reason: str) -> bool:
    """Name local state preservation would keep; unreadable state never qualifies."""
    if reason == "uncommitted-changes":
        return True
    count = reason[len(_UNPUSHED):] if reason.startswith(_UNPUSHED) else ""
    return count.isdigit() and count != "0"


# Regenerable dependency/build directories: untracked content below one of these
# path components can be rebuilt, so it is not work worth preserving.
REGENERABLE_DIRECTORIES = frozenset({"node_modules", ".turbo", ".next", "dist"})


def _regenerable_entry(entry: str) -> bool:
    """True for a porcelain entry that holds nothing HEAD cannot rebuild.

    Tracked deletions (`` D``/``D ``) keep their content in HEAD, which the
    unpushed-count check separately proves is on a remote; untracked entries
    qualify only below a regenerable directory. Anything else (modified, added,
    renamed, conflicted, unparsable) is work and refuses.
    """
    if len(entry) < 4 or entry[2] != " ":
        return False
    code, path = entry[:2], entry[3:]
    if code in (" D", "D "):
        return True
    if code == "??":
        return any(part in REGENERABLE_DIRECTORIES for part in path.split("/"))
    return False


def state_verdict(dirty: str, unpushed: str) -> tuple[bool, str]:
    """Judge already-read porcelain status (``-z``) and unpushed count."""
    # Only the untracked deferral marker is framework state; a tracked change to
    # that path reports a different status code and still refuses.
    if any(entry and entry != DEFERRED_MARKER_STATUS and not _regenerable_entry(entry)
           for entry in dirty.split("\0")):
        return False, "uncommitted-changes"
    if not unpushed.isdigit():
        return False, "unpushed-state-unreadable"
    return (unpushed == "0"), ("nothing-to-lose" if unpushed == "0"
                               else f"unpushed-commits-{unpushed}")


def nothing_to_lose(path: Path, *, timeout: int = 60,
                    remaining: Callable[[], int] | None = None) -> tuple[bool, str]:
    """Confirm no uncommitted, untracked, or unpushed work exists in the worktree."""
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


def fingerprint_state(
    path: Path, *, timeout: int = 60, remaining: Budget | None = None,
) -> tuple[str, str, str] | None:
    """Return ``(digest, porcelain status, unpushed count)`` or None when unreadable.

    The status and count are the very outputs the digest covers, so a caller
    judging the tree's state can reuse them instead of running Git again.
    """
    try:
        identity = os.lstat(path)
    except OSError:
        return None
    parts = [f"{identity.st_dev}:{identity.st_ino}"]
    for arguments in (("rev-parse", "--verify", "HEAD"),
                      ("status", "--porcelain", "-z", "--untracked-files=all",
                       "--ignore-submodules=none"),
                      ("rev-list", "--count", "HEAD", "--not", "--remotes")):
        budget = timeout if remaining is None else min(timeout, remaining())
        if budget < 1:
            return None
        status, output = git(path, *arguments, timeout=budget)
        if status != 0:
            return None
        parts.append(output)
    digest = hashlib.sha256("\0\0".join(parts).encode("utf-8")).hexdigest()
    return digest, parts[2], parts[3]


def fingerprint(path: Path, *, timeout: int = 60, remaining: Budget | None = None) -> str | None:
    """Hash the tree instance, HEAD, porcelain status and unpushed count."""
    state = fingerprint_state(path, timeout=timeout, remaining=remaining)
    return None if state is None else state[0]


def _registered_worktree(metadata: Path, marker: Path) -> bool:
    """Confirm Git registers this metadata directory as a linked worktree."""
    if metadata.parent.name != "worktrees":
        return False
    try:
        back = Path((metadata / "gitdir").read_text(encoding="utf-8").strip())
    except OSError:
        return False
    if not back.is_absolute():
        back = metadata / back
    return back.resolve() == marker.resolve()


def metadata_directory(path: Path) -> Path | None:
    """Resolve a linked worktree's metadata directory from its `.git` file."""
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
        metadata = (path / metadata).resolve()
    return metadata if _registered_worktree(metadata, marker) else None


def locked(path: Path) -> bool:
    """Report whether Git holds an explicit lock on this linked worktree."""
    metadata = metadata_directory(path)
    return metadata is not None and (metadata / "locked").exists()


def _retire_to_trash(path: Path) -> bool:
    """Rename a verified tree into the trash and drop its Git registration."""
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
    worktree; the caller owns every state, ownership and lease check.
    """
    if metadata_directory(path) is None:
        return False, "not-a-linked-worktree"
    if locked(path):
        return False, "worktree-locked"
    if not _retire_to_trash(path):
        return False, "rename-failed"
    gone = not os.path.lexists(path)
    return gone, "retired" if gone else "removal-incomplete"


def _valid_prs(prs: object) -> bool:
    return isinstance(prs, list) and len(prs) < HEAD_LIMIT and all(
        isinstance(pr, dict) and isinstance(pr.get("number"), int)
        and isinstance(pr.get("state"), str) for pr in prs)


def _head_prs(branch: str, slug: str, cache: dict, timeout: Timeout) -> list[dict] | None:
    """Pull requests whose head is ``branch``, cached; None when unreadable."""
    key = ("head", branch, slug)
    if key not in cache:
        status, output = run(
            ["gh", "pr", "list", "--repo", f"github.com/{slug}", "--head", branch,
             "--state", "all", "--limit", str(HEAD_LIMIT),
             "--json", "number,state,headRefOid"], timeout=timeout)
        try:
            prs = json.loads(output) if status == 0 and output else None
        except ValueError:
            prs = None
        cache[key] = prs if _valid_prs(prs) else None
    return cache[key]


def _detached_head(path: Path, timeout: Timeout) -> str | None:
    """HEAD's object id when detached (planning-publication trees), else None."""
    status, _ = git(path, "symbolic-ref", "--quiet", "HEAD", timeout=timeout)
    if status == 0:
        return None
    status, head = git(path, "rev-parse", "--verify", "HEAD", timeout=timeout)
    head = head.strip()
    return head if status == 0 and OBJECT_ID.fullmatch(head) else None


def _normalise_pr(pr: object) -> dict | None:
    """Map a REST commit-pulls entry to the ``gh pr list`` shape; None if malformed."""
    if not isinstance(pr, dict) or not isinstance(pr.get("number"), int):
        return None
    head = pr.get("head")
    oid = head.get("sha") if isinstance(head, dict) else None
    if not isinstance(oid, str) or pr.get("state") not in ("open", "closed"):
        return None
    state = ("MERGED" if pr.get("merged_at") else
             "OPEN" if pr["state"] == "open" else "CLOSED")
    return {"number": pr["number"], "state": state, "headRefOid": oid}


def _commit_prs(head: str, slug: str, cache: dict, timeout: Timeout) -> list[dict] | None:
    """Pull requests associated with a commit, cached; None when unreadable."""
    key = ("commit", head, slug)
    if key not in cache:
        status, output = run(
            ["gh", "api", "--hostname", "github.com", "-X", "GET",
             f"repos/{slug}/commits/{head}/pulls",
             "-f", f"per_page={HEAD_LIMIT}"], timeout=timeout)
        try:
            raw = json.loads(output) if status == 0 and output else None
        except ValueError:
            raw = None
        prs = [_normalise_pr(pr) for pr in raw] if isinstance(raw, list) else None
        ok = prs is not None and len(prs) < HEAD_LIMIT and None not in prs
        cache[key] = prs if ok else None
    return cache[key]
