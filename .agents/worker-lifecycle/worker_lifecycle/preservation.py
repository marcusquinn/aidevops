"""Preserve a closed generation's WIP as a Git ref without removing the source.

New captures pin uncommitted state under `refs/aidevops/wip/<generation>` in
the common repository (GH#42502). Archive-directory receipts written before
that change still verify through `verify_preservation`.
"""

from __future__ import annotations

from collections.abc import Iterator
from contextlib import contextmanager
from contextvars import ContextVar
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess  # nosec B404 # fixed local helper programs, explicit argv
import sys
import tempfile
import time
from uuid import UUID, uuid5

from .archive_path import validate_archive_path
from .cleanup_plan import prepare_cleanup
from .enrollment import _git_directory
from .helper_budget import helper_timeout, tracked_entries
from .storage import LifecycleRegistry, StoreConflict, encode


SCRIPTS = Path(__file__).resolve().parents[2] / "scripts"
_OPERATION_LOCKS: ContextVar[tuple[int, ...]] = ContextVar(
    "operation_locks", default=(),
)


@contextmanager
def inherit_operation_lock(descriptor: int) -> Iterator[None]:
    """Keep the operation locked while its explicit helper survives its caller."""
    token = _OPERATION_LOCKS.set((*_OPERATION_LOCKS.get(), descriptor))
    try:
        yield
    finally:
        _OPERATION_LOCKS.reset(token)


def _run(
    command: list[str], timeout: float | None = None,
    extra: dict[str, str] | None = None,
) -> str:
    limit = helper_timeout(None) if timeout is None else timeout
    environment = {
        name: value for name, value in os.environ.items()
        if not name.startswith("GIT_")
    }
    environment.update(
        GIT_OPTIONAL_LOCKS="0", GIT_TERMINAL_PROMPT="0",
        AIDEVOPS_WORKTREE_RECOVERY_POLICY="git-only",
        PYTHONDONTWRITEBYTECODE="1",
        # Inner archive Git calls share this call's limit (GH#41452) instead of
        # failing a large tree at their own fixed default first.
        AIDEVOPS_WORKTREE_GIT_TIMEOUT=str(max(int(limit), 1)),
    )
    # Only fixed, caller-named Git variables (a private index, a fixed identity).
    environment.update(extra or {})
    # Archive helpers create intermediate directories; do not inherit a caller's
    # group-writable umask or change permissions on existing recovery paths.
    # A timeout must let the helper tree clean its verification scratch
    # (GH#36468): SIGTERM the process group, then SIGKILL after a grace period.
    with subprocess.Popen(  # nosec B603 # local helpers and literal path arguments
        command, env=environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        pass_fds=_OPERATION_LOCKS.get(), umask=0o077, start_new_session=True,
    ) as process:
        try:
            stdout, stderr = process.communicate(timeout=limit)
        except BaseException as error:
            _terminate_group(process)
            stdout, stderr = process.communicate()
            if isinstance(error, subprocess.TimeoutExpired):
                raise subprocess.TimeoutExpired(
                    command, limit, output=stdout, stderr=stderr) from None
            raise
    if process.returncode:
        raise subprocess.CalledProcessError(process.returncode, command, stdout, stderr)
    return os.fsdecode(stdout).removesuffix("\n")


_TERMINATION_GRACE = 10


def _terminate_group(process: subprocess.Popen) -> None:
    for number, wait in ((signal.SIGTERM, _TERMINATION_GRACE), (signal.SIGKILL, None)):
        try:
            os.killpg(process.pid, number)
        except ProcessLookupError:
            return
        try:
            process.wait(timeout=wait)
            return
        except subprocess.TimeoutExpired:
            continue


# GH#41931: Git administration a dead worker left behind in an abandoned tree.
# A zero-byte index lock, or a `locked` marker naming Git's own interrupted
# `worktree add`, is removable once the generation's registered runs ended and
# the entry is older than this window. Anything fresher or differently named is
# still live ownership and holds.
STALE_GIT_STATE_SECONDS = 86400
_MAX_STALE_GIT_STATE_SECONDS = 604800
_INTERRUPTED_ADD = b"initializing"


def _stale_state_limit() -> float:
    """Configured staleness window in seconds; malformed values keep the default."""
    value = os.environ.get("AIDEVOPS_WORKTREE_STALE_LOCK_SECONDS", "")
    if re.fullmatch(r"[0-9]{1,7}", value):
        return float(min(int(value), _MAX_STALE_GIT_STATE_SECONDS))
    return float(STALE_GIT_STATE_SECONDS)


def _older_than(entry: Path, limit: float) -> bool:
    """True only for a readable entry at least `limit` seconds old (fail closed)."""
    try:
        return time.time() - entry.lstat().st_mtime >= limit
    except OSError:
        return False


def _empty_regular(entry: Path) -> bool:
    """True for an existing zero-byte regular file, never a link or a directory."""
    try:
        info = entry.lstat()
    except OSError:
        return False
    return stat.S_ISREG(info.st_mode) and info.st_size == 0


def _interrupted_add(entry: Path) -> bool:
    """True when the lock reason is exactly Git's interrupted `worktree add`."""
    try:
        with entry.open("rb") as stream:
            return stream.read(64).strip() == _INTERRUPTED_ADD
    except OSError:
        return False


def require_recoverable_git_locks(path: Path) -> None:
    """Fail with a named lock hold before closing admission (GH#42082).

    Read-only precheck matching `recover_abandoned_locks`: an operator lock, a
    fresh `initializing` lock, or a fresh/non-empty `index.lock` raises before
    `prepare_cleanup` can permanently close admission. Stale abandoned locks
    pass here and are unlinked only after `prepare_cleanup` proves every
    registered run ended.
    """
    admin = _git_directory(path)
    limit = _stale_state_limit()
    locked = admin / "locked"
    if os.path.lexists(locked):
        # Git's `worktree add` holds `locked` for the whole checkout and never
        # clears it after a kill. Only its exact stale marker is recoverable.
        if not _interrupted_add(locked) or not _older_than(locked, limit):
            raise ValueError("git-worktree-locked")
    index_lock = admin / "index.lock"
    if os.path.lexists(index_lock) and not (
            _empty_regular(index_lock) and _older_than(index_lock, limit)):
        # A non-empty or fresh index lock still guards possible index data.
        raise ValueError("git_admin:index_locked")


def recover_abandoned_locks(path: Path) -> None:
    """Remove only the stale Git locks a dead worker cannot still own (GH#41931).

    Called after `prepare_cleanup` proved every registered run for this
    generation ended, and always before the first snapshot, so archive-first
    preservation still describes the tree it retires. A live owner returns
    earlier through that status check; a fresh entry, a non-empty index lock, an
    operator lock or any other lock reason stays untouched and raises a named
    hold instead of a bare helper failure.
    """
    require_recoverable_git_locks(path)
    admin = _git_directory(path)
    locked = admin / "locked"
    index_lock = admin / "index.lock"
    if os.path.lexists(locked):
        locked.unlink()
    if os.path.lexists(index_lock):
        index_lock.unlink()


def _snapshot(path: Path) -> dict:
    return json.loads(_run([
        sys.executable, "-E", "-s", "-B",
        str(SCRIPTS / "worktree_archive_snapshot.py"), "--git-only", str(path),
    ], timeout=helper_timeout(tracked_entries(path))))


def snapshot_entries(snapshot: dict) -> int | None:
    """Tracked path count a git-only snapshot recorded, for sizing helper limits."""
    value = snapshot.get("files")
    return value if isinstance(value, int) and not isinstance(value, bool) else None


# The snapshot helper's deterministic refusals of a tree it can no longer describe:
# Git administration it does not know (for example `git_admin:unknown_entry:gc.log`)
# and untracked content beyond the archive limit (for example `node_modules/`
# exposed when a partial foreign removal deleted the tracked `.gitignore`).
_CHANGED_TREE_REFUSALS = (
    b"archive-snapshot: git_admin:",
    b"archive-snapshot: untracked payload exceeds configured limit",
)


def snapshot_matches(path: Path, expected: dict) -> bool:
    """Compare a tree with its receipt snapshot; a changed-tree refusal is a mismatch.

    A foreign fetch, auto-gc or interrupted removal inside an archived tree leaves
    state the snapshot refuses to describe. That refusal is evidence the tree
    changed, so it must reach the caller's terminal changed-tree outcome instead
    of a retryable helper failure (GH#41503). Timeouts and unavailable source
    evidence still raise.
    """
    try:
        return _snapshot(path) == expected
    except subprocess.CalledProcessError as error:
        stderr = os.fsencode(error.stderr or b"")
        if any(refusal in stderr for refusal in _CHANGED_TREE_REFUSALS):
            return False
        raise


def run_helper(*arguments: str, timeout: float | None = None) -> str:
    """Run ``worktree-archive-helper.sh`` under the git-only policy.

    A timeout terminates the helper's whole process group (``_run``).
    """
    bash = shutil.which("bash")
    if bash is None:
        raise ValueError("archive-bash-unavailable")
    return _run([bash, str(SCRIPTS / "worktree-archive-helper.sh"), *arguments],
                timeout=timeout)


# Position of the source worktree argument for helper commands that read one.
_SOURCE_ARGUMENT = {"archive": 1, "source-matches": 2}


def _helper(*arguments: str, entries: int | None = None) -> str:
    """Run the archive helper with a limit sized for a tree of `entries` paths.

    Without a recorded count, commands that read a source worktree size the
    limit from its index header (GH#41452); others keep the base limit.
    """
    position = _SOURCE_ARGUMENT.get(arguments[0] if arguments else "")
    if entries is None and position is not None and len(arguments) > position:
        entries = tracked_entries(arguments[position])
    return run_helper(*arguments, timeout=helper_timeout(entries))


def _retain_base(path: Path, operation: str, base: str) -> str:
    git = shutil.which("git")
    if git is None:
        raise ValueError("archive-git-unavailable")
    reference = f"refs/aidevops/wip-base/{operation}"
    command = [git, "-C", str(path)]
    try:
        _run([*command, "update-ref", reference, base, "0" * len(base)])
    except subprocess.CalledProcessError:
        # A retry may find its own pin, but must never overwrite another value.
        if _run([*command, "rev-parse", "--verify", reference]) != base:
            raise StoreConflict("archive-base-reference-conflict") from None
    return reference


def verify_preservation(archive: Path, root: Path, snapshot: dict) -> dict:
    """Verify deltas and payloads against the retained base without a full restore."""
    if archive.resolve(strict=True) != archive or not archive.is_relative_to(root):
        raise ValueError("archive-outside-private-output-root")
    validate_archive_path(root, archive)
    _helper("verify-local", str(archive), entries=snapshot_entries(snapshot))
    manifest = json.loads((archive / "manifest.json").read_bytes())
    if (manifest.get("capture_policy") != "git-only"
            or manifest.get("include_ignored", False) is not False
            or manifest.get("source_fingerprint") != snapshot):
        raise ValueError("archive-policy-or-content-mismatch")
    return manifest


def _verify(archive: Path, path: Path, root: Path, snapshot: dict) -> dict:
    manifest = verify_preservation(archive, root, snapshot)
    _helper("source-matches", str(archive), str(path), entries=snapshot_entries(snapshot))
    return manifest


WIP_REF_PREFIX = "refs/aidevops/wip/"
PRESERVATION_MODE = "git-ref"
_WIP_METADATA = "aidevops-wip-v1 "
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
_OBJECT_ID = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")


def native_git() -> str:
    """The framework's real Git, never a PATH shim or a second resolver policy."""
    spec = importlib.util.spec_from_file_location(
        "lifecycle_native_git", SCRIPTS / "native_git.py",
    )
    if spec is None or spec.loader is None:
        raise ValueError("native-git-resolver-unavailable")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    try:
        return module.real_git()
    except RuntimeError as error:
        raise ValueError("native-git-unavailable") from error


def wip_reference(generation: str) -> str:
    """The common-repository ref that pins one generation's WIP commit."""
    return WIP_REF_PREFIX + str(UUID(generation))


def snapshot_digest(snapshot: dict) -> str:
    return hashlib.sha256(encode(snapshot).encode("utf-8")).hexdigest()


def _resolve(git: list[str], reference: str) -> str | None:
    try:
        return _run([*git, "rev-parse", "--verify", "--quiet", reference + "^{commit}"])
    except subprocess.CalledProcessError:
        return None


def _branch(path: Path) -> str:
    """The checked-out branch name, or `detached` as archive manifests recorded."""
    try:
        return _run([native_git(), "-C", str(path), "symbolic-ref", "--quiet",
                     "--short", "HEAD"])
    except subprocess.CalledProcessError:
        return "detached"


def _capture_trees(git: list[str], path: Path) -> tuple[str, str]:
    """Return (index tree, working tree) built from a private copy of the index.

    `write-tree` may refresh the cache-tree and `add` rewrites stat data, so both
    run against a scratch index outside the worktree: the live index and working
    files are only read. `add --all` includes untracked files and honours
    `.gitignore`, so ignored files stay excluded.
    """
    live = _git_directory(path) / "index"
    with tempfile.TemporaryDirectory(prefix="aidevops-wip-index-") as scratch:
        index = Path(scratch) / "index"
        if os.path.lexists(live):
            shutil.copyfile(live, index)
        private = {"GIT_INDEX_FILE": str(index)}
        try:
            staged = _run([*git, "write-tree"], extra=private)
        except subprocess.CalledProcessError:
            # Unmerged stages have no tree: hold rather than drop them.
            raise ValueError("git_admin:wip_ref_index_unwritable") from None
        _run([*git, "add", "--all"], extra=private)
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


def _capture(path: Path, metadata: dict) -> str:
    """Commit the worktree's exact index and working state on top of HEAD.

    First parent HEAD keeps detached commits reachable; the second parent's tree
    is the staged index, so staged and unstaged changes stay distinguishable.
    """
    git = [native_git(), *_CAPTURE_CONFIG, "-C", str(path)]
    head = metadata["head_sha"]
    if _resolve(git, "HEAD") != head:
        raise StoreConflict("source-changed-during-preservation")
    staged, working = _capture_trees(git, path)
    index = _commit(git, staged, [head], "aidevops lifecycle WIP index")
    data = dict(metadata, index_tree=staged, working_tree=working)
    return _commit(git, working, [head, index], "aidevops lifecycle WIP preservation",
                   _WIP_METADATA + encode(data))


def _pin(path: Path, reference: str, wip: str) -> None:
    git = [native_git(), "-C", str(path)]
    try:
        _run([*git, "update-ref", reference, wip, "0" * len(wip)])
    except subprocess.CalledProcessError:
        # A replay finds its own identical commit; never overwrite another value.
        if _resolve(git, reference) != wip:
            raise StoreConflict("wip-ref-conflict") from None


def _commit_fields(git: list[str], commit: str) -> tuple[str, list[str], str]:
    """(tree, parents, message) of one commit object."""
    header, _, message = _run([*git, "cat-file", "commit", commit]).partition("\n\n")
    fields = [line.split(" ", 1) for line in header.splitlines() if " " in line]
    tree = next((value for key, value in fields if key == "tree"), "")
    return tree, [value for key, value in fields if key == "parent"], message


def _wip_metadata(message: str) -> dict | None:
    lines = [line[len(_WIP_METADATA):] for line in message.splitlines()
             if line.startswith(_WIP_METADATA)]
    try:
        value = json.loads(lines[0]) if len(lines) == 1 else None
    except ValueError:
        return None
    return value if isinstance(value, dict) else None


def _valid_wip_receipt(receipt: dict, source: str) -> bool:
    generation, snapshot = receipt.get("generation_id"), receipt.get("snapshot")
    wip, head = receipt.get("wip_sha"), receipt.get("head_sha")
    try:
        reference = wip_reference(str(generation))
    except ValueError:
        return False
    return (receipt.get("preservation_mode") == PRESERVATION_MODE
            and receipt.get("wip_ref") == reference
            and all(isinstance(value, str) and _OBJECT_ID.fullmatch(value)
                    for value in (wip, head))
            and isinstance(snapshot, dict) and snapshot.get("head") == head
            and receipt.get("source") == source)


def verify_wip_ref(common: Path, receipt: dict, source: str) -> dict:
    """Prove a git-ref receipt still resolves in `common` for `source` (GH#42502).

    The ref must name the recorded commit, whose first parent is the recorded
    HEAD, whose second parent records the index tree on the same HEAD, and whose
    metadata binds generation, source, repository, branch and snapshot digest.
    Any difference is a refusal; nothing is repaired or rewritten here.
    """
    if not _valid_wip_receipt(receipt, source):
        raise StoreConflict("wip-ref-receipt-invalid")
    git = [native_git(), "--git-dir", str(common)]
    wip, head = receipt["wip_sha"], receipt["head_sha"]
    if _resolve(git, receipt["wip_ref"]) != wip:
        raise StoreConflict("wip-ref-missing-or-changed")
    tree, parents, message = _commit_fields(git, wip)
    metadata = _wip_metadata(message)
    expected = {
        "schema": 1, "generation_id": receipt["generation_id"], "source": source,
        "repo": receipt.get("repo"), "branch": receipt.get("branch"),
        "head_sha": head, "snapshot_sha256": snapshot_digest(receipt["snapshot"]),
        "working_tree": tree,
    }
    if (metadata is None or len(parents) != 2 or parents[0] != head
            or {key: metadata.get(key) for key in expected} != expected):
        raise StoreConflict("wip-ref-commit-mismatch")
    index_tree, index_parents, _ = _commit_fields(git, parents[1])
    if index_parents != [head] or index_tree != metadata.get("index_tree"):
        raise StoreConflict("wip-ref-commit-mismatch")
    return metadata


def preserve_wip(
    store: LifecycleRegistry, path: Path, repo: str, base_branch: str, root: Path,
) -> dict[str, object]:
    """Close admission, then pin and verify WIP as `refs/aidevops/wip/<generation>`.

    Staged, unstaged and untracked non-ignored changes become one commit in the
    common repository; ignored files remain excluded. No archive directory or
    restore-proof worktree is created: `root` is only validated because
    retirement plans still record it for legacy archive receipts. Receipts
    describe the common repository dependency, not removal authority. A replay
    recomputes the same commit and verifies the pinned ref again.
    """
    if not root.is_absolute() or root.resolve(strict=True) != root:
        raise ValueError("canonical-output-root-required")
    validate_archive_path(root)
    if root.is_relative_to(path) or root.is_relative_to(_git_directory(path)):
        raise ValueError("archive-output-must-be-outside-worktree")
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
    wip = _capture(path, metadata)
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
    common = Path(_run([native_git(), "-C", source, "rev-parse",
                        "--path-format=absolute", "--git-common-dir"]))
    verify_wip_ref(common, receipt, source)
    current = prepare_cleanup(store, path)
    if (current["generation_id"] != generation
            or current["status"] != "registered-runs-ended"):
        raise StoreConflict("registered-runs-changed-during-preservation")
    with store.connection(write=True) as connection:
        store._event(connection, operation, receipt)
    return dict(current, status="wip-ref-verified", preservation_mode=PRESERVATION_MODE,
                wip_ref=reference, wip_sha=wip, common_repository_required=True,
                operation_id=operation)
