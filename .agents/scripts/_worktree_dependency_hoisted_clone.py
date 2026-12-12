# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""APFS directory-clone staging for pnpm node-linker=hoisted workspaces (GH#41072).

Hoisted trees are too large for the bounded copy path, so each canonical
node_modules is cloned with one copy-on-write clonefile(2) call into a private
staging directory inside the worktree. Publication reuses the no-replace
promotion in worktree-dependency-provision.py after the caller re-proves
ownership; pnpm's frozen reconciliation is the integrity check against the lock.
The canonical tree is only ever read.
"""

import ctypes
import errno
import os
from pathlib import Path
import shutil
import stat
import sys
import tempfile

from _worktree_dependency_identity import (Rejected, contained_path, git, regular_bytes,
                                          repository_identity, trusted, workspace_identity)
from _worktree_dependency_hoisted_seed import clone_source
from _worktree_dependency_hoisted_store import controller_store, installed_store
from _worktree_dependency_linker import is_hoisted_linker

CLONE_NOFOLLOW = 0x0001
UNSUPPORTED_ERRNOS = {errno.EXDEV, errno.ENOTSUP, errno.ENOSYS, errno.EPERM, errno.EINVAL}


def repo_is_hoisted(repo):
    """True for a trusted canonical pnpm workspace root with hoisted linker."""
    repo = contained_path(repo)
    if git(repo, "rev-parse", "--show-toplevel") != str(repo) or not (repo / ".git").is_dir():
        raise Rejected("not-repository-root")
    trusted(repo.stat())
    if not ((repo / "pnpm-workspace.yaml").is_file() and (repo / "pnpm-lock.yaml").is_file()):
        return False
    config = regular_bytes(repo / "pnpm-workspace.yaml")
    return is_hoisted_linker((repo,), regular_bytes, workspace_config=config)


def workspace_is_hoisted(repo, worktree):
    """True for a linked worktree of a pnpm workspace configured with the hoisted linker."""
    repo, _worktree = repository_identity(repo, worktree)
    return repo_is_hoisted(repo)


def clone_directory(source, destination):
    """One clonefile(2) call; refuses to follow a symlinked source."""
    if sys.platform != "darwin":
        raise Rejected("hoisted-clone-unsupported")
    libc = ctypes.CDLL(None, use_errno=True)
    clonefile = getattr(libc, "clonefile", None)
    if clonefile is None:
        raise Rejected("hoisted-clone-unsupported")
    clonefile.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32]
    clonefile.restype = ctypes.c_int
    if clonefile(os.fsencode(source), os.fsencode(destination), CLONE_NOFOLLOW) != 0:
        code = ctypes.get_errno()
        if code in UNSUPPORTED_ERRNOS:
            raise Rejected("hoisted-clone-unsupported")
        raise OSError(code, "clonefile")


def installed_stamp(modules):
    """Quiescence marker: pnpm rewrites .modules.yaml on every install."""
    try:
        info = (modules / ".modules.yaml").lstat()
    except FileNotFoundError:
        raise Rejected("missing-installed-identity") from None
    if not stat.S_ISREG(info.st_mode):
        raise Rejected("missing-installed-identity")
    return info.st_mtime_ns, info.st_size


def optional_bytes(path):
    return regular_bytes(path) if path.is_file() or path.is_symlink() else None


def matching_store(repo, worktree, modules=None):
    """Return the controller executable and its independently verified store."""
    pnpm = shutil.which("pnpm")
    if pnpm is None:
        raise Rejected("hoisted-pnpm-unavailable")
    # Relative PATH entries must not be reinterpreted under a subprocess cwd.
    pnpm = os.path.abspath(pnpm)
    if optional_bytes(repo / ".npmrc") != optional_bytes(worktree / ".npmrc"):
        raise Rejected("stale-npmrc-identity")
    expected = installed_store(modules if modules is not None else repo / "node_modules")
    # .npmrc identity is checked again for reconciliation. A trusted controller
    # setting may differ from the sandbox default; only the query supplies argv.
    for directory in (repo, worktree):
        store = controller_store(pnpm, directory)
        if store == expected:
            store = contained_path(store)
            trusted(store.stat())
            return pnpm, store
    raise Rejected("hoisted-store-mismatch")


def clone_targets(repo, worktree):
    """Root first, then each member whose canonical node_modules exists."""
    members, _ = workspace_identity(repo, worktree, allow_hoisted=True)
    if optional_bytes(repo / ".npmrc") != optional_bytes(worktree / ".npmrc"):
        raise Rejected("stale-npmrc-identity")
    targets = []
    for relative in dict.fromkeys([Path("."), *members]):
        destination = worktree / relative / "node_modules"
        if destination.exists() or destination.is_symlink():
            if relative == Path("."):
                raise Rejected("destination-exists")
            continue
        source = clone_source(repo, worktree, relative)
        if not source.is_dir():
            if relative == Path("."):
                raise Rejected("missing-installed-identity")
            continue
        trusted(source.lstat())
        targets.append((source, relative))
    return targets


def stage_clones(repo, worktree):
    """Clone into private staging dirs; return [(staged node_modules, relative)]."""
    if sys.platform != "darwin":
        raise Rejected("hoisted-clone-unsupported")
    repo, worktree = repository_identity(repo, worktree)
    targets = clone_targets(repo, worktree)
    before = installed_stamp(targets[0][0])
    matching_store(repo, worktree, targets[0][0])
    staged = []
    try:
        for source, relative in targets:
            stage = Path(tempfile.mkdtemp(prefix=".aidevops-deps-", dir=worktree))
            staged.append((stage / "node_modules", relative))
            clone_directory(source, stage / "node_modules")
        if installed_stamp(targets[0][0]) != before:
            raise Rejected("source-changed-during-clone")
        for clone, _ in staged:
            # Tool caches are not dependencies (GH#39037).
            shutil.rmtree(clone / ".cache", ignore_errors=True)
    except BaseException:
        discard(staged, worktree)
        raise
    return staged


def discard(staged, worktree):
    """Remove staging directories created by this module only."""
    for clone, _ in staged:
        stage = clone.parent
        if stage.parent == worktree and stage.name.startswith(".aidevops-deps-"):
            shutil.rmtree(stage, ignore_errors=True)
