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
import hashlib
import os
from pathlib import Path
import shutil
import stat
import sys
import tempfile

from _worktree_dependency_identity import (Rejected, contained_path, regular_bytes,
                                          repository_identity, trusted, workspace_identity)
from _worktree_dependency_linker import is_hoisted_linker

CLONE_NOFOLLOW = 0x0001
SEED_ENV = "AIDEVOPS_DEPENDENCY_SEED_DIR"
SEED_STAMP = ".lock-sha256"
UNSUPPORTED_ERRNOS = {errno.EXDEV, errno.ENOTSUP, errno.ENOSYS, errno.EPERM, errno.EINVAL}


def workspace_is_hoisted(repo, worktree):
    """True for a pnpm workspace root configured with the hoisted linker."""
    repo, worktree = repository_identity(repo, worktree)
    if not ((repo / "pnpm-workspace.yaml").is_file() and (repo / "pnpm-lock.yaml").is_file()):
        return False
    config = regular_bytes(repo / "pnpm-workspace.yaml")
    return is_hoisted_linker((repo,), regular_bytes, workspace_config=config)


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


def seed_key(repo):
    return hashlib.sha256(os.fsencode(os.path.realpath(repo))).hexdigest()[:16]


def seed_root(repo):
    """Per-repo seed directory on the worktree volume, or None when not configured."""
    base = os.environ.get(SEED_ENV)
    return Path(base) / seed_key(repo) if base else None


def lock_digest(repo):
    return hashlib.sha256(regular_bytes(Path(repo) / "pnpm-lock.yaml")).hexdigest()


def seed_is_current(seed, repo):
    try:
        return regular_bytes(seed / SEED_STAMP).decode().strip() == lock_digest(repo)
    except (OSError, Rejected, UnicodeDecodeError):
        return False


def clone_source(repo, worktree, relative):
    """Canonical node_modules, or its same-volume seed when the volumes differ.

    clonefile(2) cannot cross APFS volumes, so a worktree volume separate from the
    canonical repo needs a seed copy on its own volume. Without a current seed the
    clone is refused rather than silently degrading to a full copy.
    """
    source = contained_path(repo / relative / "node_modules")
    if not source.is_dir() or worktree.stat().st_dev == source.stat().st_dev:
        return source
    seed = seed_root(repo)
    if seed is None or not seed_is_current(seed, repo):
        raise Rejected("cross-volume-seed-missing")
    seeded = contained_path(seed / relative / "node_modules")
    if seeded.is_dir() and seeded.stat().st_dev != worktree.stat().st_dev:
        raise Rejected("cross-volume-seed-missing")
    return seeded


def create_seed(repo, volume_dir):
    """Copy canonical hoisted node_modules onto the worktree volume (once per lockfile)."""
    repo = Path(repo).resolve()
    volume_dir = Path(volume_dir)
    seed = volume_dir / seed_key(repo)
    members, _ = workspace_identity(repo, repo, allow_hoisted=True)
    staging = Path(tempfile.mkdtemp(prefix=".seed-", dir=volume_dir))
    try:
        for relative in dict.fromkeys([Path("."), *members]):
            source = contained_path(repo / relative / "node_modules")
            if not source.is_dir():
                continue
            trusted(source.lstat())
            destination = staging / relative / "node_modules"
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copytree(source, destination, symlinks=True)
        (staging / SEED_STAMP).write_text(lock_digest(repo) + "\n")
        if seed.exists():
            shutil.rmtree(seed)
        os.replace(staging, seed)
    except BaseException:
        shutil.rmtree(staging, ignore_errors=True)
        raise
    return seed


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


def main(argv):
    """CLI for worktree-volume-helper.sh: seed <repo> <volume-dir> | key <repo>."""
    if len(argv) == 3 and argv[1] == "key":
        print(seed_key(argv[2]))
        return 0
    if len(argv) == 4 and argv[1] == "seed":
        if not workspace_is_hoisted(argv[2], argv[2]):
            print("seed-unsupported: not a hoisted pnpm workspace", file=sys.stderr)
            return 3
        print(create_seed(argv[2], argv[3]))
        return 0
    print("usage: seed <repo> <volume-dir> | key <repo>", file=sys.stderr)
    return 2


def discard(staged, worktree):
    """Remove staging directories created by this module only."""
    for clone, _ in staged:
        stage = clone.parent
        if stage.parent == worktree and stage.name.startswith(".aidevops-deps-"):
            shutil.rmtree(stage, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
