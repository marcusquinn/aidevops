# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Same-volume node_modules seed for cross-volume hoisted clones (GH#41531).

clonefile(2) cannot cross APFS volumes, so a worktree volume separate from the
canonical repo needs a seed copy on its own volume. Without a current seed the
clone is refused rather than silently degrading to a full copy.
"""

import hashlib
import os
from pathlib import Path
import shutil
import sys
import tempfile

from _worktree_dependency_identity import (Rejected, contained_path, regular_bytes,
                                          trusted, workspace_identity)

SEED_ENV = "AIDEVOPS_DEPENDENCY_SEED_DIR"
SEED_STAMP = ".lock-sha256"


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
    """Canonical node_modules, or its same-volume seed when the volumes differ."""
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


def main(argv):
    """CLI for worktree-volume-helper.sh: seed <repo> <volume-dir> | key <repo>."""
    from _worktree_dependency_hoisted_clone import workspace_is_hoisted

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


if __name__ == "__main__":
    sys.exit(main(sys.argv))
