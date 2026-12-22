"""Pin a closed generation's WIP as `refs/aidevops/wip/<generation>` (GH#42502).

Staged, unstaged and untracked non-ignored changes become one commit in the
common repository without removing or rewriting the source worktree.
"""

from __future__ import annotations

import os
from pathlib import Path
import re
import shutil
import subprocess  # nosec B404 # fixed local Git, explicit argv
import tempfile
from uuid import UUID, uuid5

from .archive_path import validate_archive_path
from .cleanup_plan import prepare_cleanup
from .enrollment import _git_directory
from .preservation import (
    _run, _snapshot, recover_abandoned_locks, require_recoverable_git_locks,
    snapshot_matches,
)
from .storage import LifecycleRegistry, StoreConflict, encode
from .wip_ref import (
    PRESERVATION_MODE, WIP_METADATA, native_git, resolve_commit, snapshot_digest,
    verify_wip_ref, wip_reference,
)


# A fixed identity and date make a replay of the same state the same commit, so
# the create-only `update-ref` is idempotent and any other value is a conflict.
_WIP_IDENTITY = {
    "GIT_AUTHOR_NAME": "aidevops lifecycle",
    "GIT_AUTHOR_EMAIL": "lifecycle@aidevops.invalid",
    "GIT_COMMITTER_NAME": "aidevops lifecycle",
    "GIT_COMMITTER_EMAIL": "lifecycle@aidevops.invalid",
    "GIT_AUTHOR_DATE": "946684800 +0000", "GIT_COMMITTER_DATE": "946684800 +0000",
}
# Capture never starts a filesystem monitor, writes a shared index into the
# worktree's administration directory, or runs automatic maintenance.
_CAPTURE_CONFIG = (
    "-c", "core.fsmonitor=false", "-c", "core.splitIndex=false",
    "-c", "core.untrackedCache=false", "-c", "gc.auto=0",
    "-c", "maintenance.auto=false",
)
# Names recorded by the snapshot's GH#43583 exclusion: one path component only.
_PLAIN_NAME = re.compile(r"\.?[A-Za-z0-9][A-Za-z0-9._-]*")


def _branch(path: Path) -> str:
    """The checked-out branch name, or `detached` as archive manifests recorded."""
    try:
        return _run([native_git(), "-C", str(path), "symbolic-ref", "--quiet",
                     "--short", "HEAD"])
    except subprocess.CalledProcessError:
        return "detached"


def _plain_name(value: object) -> bool:
    """A single directory name with no separator, glob or pathspec magic."""
    return isinstance(value, str) and _PLAIN_NAME.fullmatch(value) is not None


def _excluded_dirs(snapshot: dict) -> tuple[str, ...]:
    """Plain directory names the snapshot left out of its untracked payload."""
    names = snapshot.get("excluded_untracked_dirs", [])
    if not isinstance(names, list) or not all(map(_plain_name, names)):
        raise ValueError("git_admin:wip_ref_invalid_exclusion")
    if names != sorted(set(names)):
        raise ValueError("git_admin:wip_ref_invalid_exclusion")
    return tuple(names)


def _add_working(git: list[str], private: dict, excluded: tuple[str, ...]) -> None:
    """Stage the working state, leaving untracked files below `excluded` dirs out.

    GH#43583: `add --update` runs first, because the exclude pathspec would
    otherwise also skip edits to tracked files below such a directory.
    """
    if not excluded:
        _run([*git, "add", "--all"], extra=private)
        return
    _run([*git, "add", "--update"], extra=private)
    _run([*git, "add", "--all", "--", ".",
          *(f":(exclude,glob)**/{name}/**" for name in excluded)], extra=private)


def _capture_trees(git: list[str], path: Path,
                   excluded: tuple[str, ...] = ()) -> tuple[str, str]:
    """Return (index tree, working tree) built from a private copy of the index.

    `write-tree` may refresh the cache-tree and `add` rewrites stat data, so both
    run against a scratch index outside the worktree: the live index and working
    files are only read. `add --all` includes untracked files and honours
    `.gitignore`, so ignored files stay excluded, as do untracked files below
    the dirs the snapshot recorded as excluded.
    """
    live = _git_directory(path) / "index"
    with tempfile.TemporaryDirectory(prefix="aidevops-wip-index-") as scratch:
        index = Path(scratch) / "index"
        if os.path.lexists(live):
            # Keep the live mtime: Git's racy-clean check compares entry stat data
            # with the index file's mtime, so a fresh mtime would hide same-size
            # edits made in the second the file was staged.
            shutil.copy2(live, index)
        private = {"GIT_INDEX_FILE": str(index)}
        try:
            staged = _run([*git, "write-tree"], extra=private)
        except subprocess.CalledProcessError:
            # Unmerged stages have no tree: hold rather than drop them.
            raise ValueError("git_admin:wip_ref_index_unwritable") from None
        _add_working(git, private, excluded)
        working = _run([*git, "write-tree"], extra=private)
    return staged, working


def _commit(git: list[str], tree: str, parents: list[str], *message: str) -> str:
    # Internal objects pinned under refs/aidevops and never pushed: an unattended
    # pass cannot answer a signing prompt, and a signature breaks replay identity.
    command = [*git, "commit-tree", "--no-gpg-sign", tree]
    for parent in parents:
        command += ["-p", parent]
    for paragraph in message:
        command += ["-m", paragraph]
    return _run(command, extra=_WIP_IDENTITY)


def _capture(path: Path, metadata: dict, excluded: tuple[str, ...] = ()) -> str:
    """Commit the worktree's exact index and working state on top of HEAD.

    First parent HEAD keeps detached commits reachable; the second parent's tree
    is the staged index, so staged and unstaged changes stay distinguishable.
    """
    git = [native_git(), *_CAPTURE_CONFIG, "-C", str(path)]
    head = metadata["head_sha"]
    if resolve_commit(git, "HEAD") != head:
        raise StoreConflict("source-changed-during-preservation")
    staged, working = _capture_trees(git, path, excluded)
    index = _commit(git, staged, [head], "aidevops lifecycle WIP index")
    data = dict(metadata, index_tree=staged, working_tree=working)
    return _commit(git, working, [head, index], "aidevops lifecycle WIP preservation",
                   WIP_METADATA + encode(data))


def _pin(path: Path, reference: str, wip: str) -> None:
    git = [native_git(), "-C", str(path)]
    try:
        _run([*git, "update-ref", reference, wip, "0" * len(wip)])
    except subprocess.CalledProcessError:
        # A replay finds its own identical commit; never overwrite another value.
        if resolve_commit(git, reference) != wip:
            raise StoreConflict("wip-ref-conflict") from None


def _validate_root(path: Path, root: Path) -> None:
    if not root.is_absolute() or root.resolve(strict=True) != root:
        raise ValueError("canonical-output-root-required")
    validate_archive_path(root)
    if root.is_relative_to(path) or root.is_relative_to(_git_directory(path)):
        raise ValueError("archive-output-must-be-outside-worktree")


def _common_directory(source: str) -> Path:
    return Path(_run([native_git(), "-C", source, "rev-parse",
                      "--path-format=absolute", "--git-common-dir"]))


def preserve_wip(
    store: LifecycleRegistry, path: Path, repo: str, base_branch: str, root: Path,
) -> dict[str, object]:
    """Close admission, then pin and verify WIP as `refs/aidevops/wip/<generation>`.

    Ignored files remain excluded. No archive directory or restore-proof
    worktree is created: `root` is only validated because retirement plans still
    record it for legacy archive receipts. Receipts describe the common
    repository dependency, not removal authority. A replay recomputes the same
    commit and verifies the pinned ref again.
    """
    _validate_root(path, root)
    require_recoverable_git_locks(path)
    prepared = prepare_cleanup(store, path)
    if prepared["status"] != "registered-runs-ended":
        return prepared
    generation = str(prepared["generation_id"])
    recover_abandoned_locks(path)
    snapshot = _snapshot(path)
    if "merge_sha256" in snapshot:
        # An in-progress merge lives in administration files a commit cannot carry.
        raise ValueError("git_admin:wip_ref_merge_state")
    operation = str(uuid5(UUID(generation), encode({
        "type": "preserve-wip-ref", "snapshot": snapshot, "repo": repo,
        "base_branch": base_branch,
    })))
    source = str(path)
    metadata = {
        "schema": 1, "generation_id": generation, "source": source, "repo": repo,
        "branch": _branch(path), "head_sha": str(snapshot["head"]),
        "snapshot_sha256": snapshot_digest(snapshot),
    }
    # The snapshot digest in the WIP metadata binds the recorded exclusion.
    wip = _capture(path, metadata, _excluded_dirs(snapshot))
    # Capture read the tree after the snapshot: pin only an unchanged state.
    if not snapshot_matches(path, snapshot):
        raise StoreConflict("source-changed-during-preservation")
    reference = wip_reference(generation)
    _pin(path, reference, wip)
    receipt = {
        "type": "wip-preserved", "generation_id": generation,
        "preservation_mode": PRESERVATION_MODE, "wip_ref": reference, "wip_sha": wip,
        "head_sha": metadata["head_sha"], "branch": metadata["branch"],
        "source": source, "repo": repo, "snapshot": snapshot,
        "common_repository_required": True,
    }
    verify_wip_ref(_common_directory(source), receipt, source)
    current = prepare_cleanup(store, path)
    if (current["generation_id"] != generation
            or current["status"] != "registered-runs-ended"):
        raise StoreConflict("registered-runs-changed-during-preservation")
    with store.connection(write=True) as connection:
        store._event(connection, operation, receipt)
    return dict(current, status="wip-ref-verified", preservation_mode=PRESERVATION_MODE,
                wip_ref=reference, wip_sha=wip, common_repository_required=True,
                operation_id=operation)
