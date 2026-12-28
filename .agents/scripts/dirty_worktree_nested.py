#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Protect untracked Git roots in place. Never extract over a live repository."""

import os
import shutil
import stat
import subprocess
import sys
import tarfile
import unicodedata
from contextlib import contextmanager
from pathlib import Path
from typing import BinaryIO, cast


def require(condition, message):
    if not condition:
        raise ValueError(message)


def names(data):
    return [os.fsdecode(raw) for raw in data.split(b"\0") if raw]


def key(path):
    # Refuse aliases on case-insensitive and Unicode-normalizing volumes too.
    return tuple(unicodedata.normalize("NFD", part.casefold()) for part in path.split("/"))


def disjoint(roots, paths):
    protected = {key(root) for root in roots}
    ancestors = {root[:i] for root in protected for i in range(1, len(root))}
    for path in paths:
        parts = key(path)
        overlap = parts in ancestors or any(parts[:i] in protected for i in range(1, len(parts) + 1))
        require(not overlap, "tracked or ordinary path overlaps a protected nested repository")


def mount_identity(fd):
    device = os.fstat(fd).st_dev
    if sys.platform != "linux":
        return device, None
    # A Linux bind mount (including a single file) can retain the parent's
    # st_dev. Check the opened descriptor, never a re-resolved pathname.
    with Path(f"/proc/self/fdinfo/{fd}").open(encoding="ascii") as lines:
        for line in lines:
            if line.startswith("mnt_id:"):
                return device, int(line.partition(":")[2])
    raise ValueError("cannot verify nested mount identity")


@contextmanager
def directory(parent, path):
    # Pin each component, not just the leaf. A gitfile is data, not a path
    # to resolve. Neither a symlink nor a mount may extend the capture.
    fd = os.dup(parent)
    try:
        mount = mount_identity(fd)
        for part in path.split("/"):
            require(part not in ("", ".", ".."), "invalid nested path")
            child = os.open(part, os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd)
            fd = child
            require(mount_identity(fd) == mount, "nested repository crosses a mount")
        yield fd
    finally:
        os.close(fd)


class Budget:
    def __init__(self, backup):
        self.files = int(os.environ.get("AIDEVOPS_DIRTY_BACKUP_MAX_UNTRACKED_FILES") or 10000)
        self.size = int(os.environ.get("AIDEVOPS_DIRTY_BACKUP_MAX_UNTRACKED_BYTES") or 1073741824)
        for name in names((backup / "untracked-files.nul").read_bytes()):
            self.charge((backup / "untracked" / name).lstat().st_size)

    def charge(self, size):
        self.files -= 1
        self.size -= size
        require(min(self.files, self.size) >= 0, "untracked backup inventory exceeds configured limit")


def member(path, info):
    item = tarfile.TarInfo(path)
    item.mode = stat.S_IMODE(info.st_mode)
    return item


def add_file(archive, budget, fd, path, info):
    name = os.path.basename(path)
    item = member(path, info)
    if stat.S_ISLNK(info.st_mode):
        item.type = tarfile.SYMTYPE
        item.linkname = os.readlink(name, dir_fd=fd)
        budget.charge(len(os.fsencode(item.linkname)))
        archive.addfile(item)
        return
    require(stat.S_ISREG(info.st_mode), "unsupported object inside nested repository")
    budget.charge(info.st_size)
    item.size = info.st_size
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(name, flags, dir_fd=fd), "rb") as source:
        require(os.path.samestat(info, os.fstat(source.fileno())), "nested file replaced")
        require(mount_identity(source.fileno()) == mount_identity(fd), "nested file crosses a mount")
        archive.addfile(item, source)
        after = os.fstat(source.fileno())
        require(info.st_ctime_ns == after.st_ctime_ns, "nested file changed during capture")


def add_directory(archive, budget, fd, path, root=False):
    info = os.fstat(fd)
    item = member(path, info)
    item.type = tarfile.DIRTYPE
    if root:
        marker = os.stat(".git", dir_fd=fd, follow_symlinks=False)
        require(stat.S_ISDIR(marker.st_mode) or stat.S_ISREG(marker.st_mode), "invalid nested .git")
        item.pax_headers["aidevops.identity"] = f"{info.st_dev}:{info.st_ino}:{marker.st_ino}"
    budget.charge(0)
    archive.addfile(item)
    for name in sorted(os.listdir(fd), key=os.fsencode):
        entry = os.stat(name, dir_fd=fd, follow_symlinks=False)
        child_path = f"{path}/{name}"
        if stat.S_ISDIR(entry.st_mode):
            with directory(fd, name) as child:
                add_directory(archive, budget, child, child_path)
        else:
            add_file(archive, budget, fd, child_path, entry)
    require(info.st_ctime_ns == os.fstat(fd).st_ctime_ns, "nested directory changed during capture")


class Compare:
    """Compare the live tree as a stream, without extracting or writing a second copy."""

    def __init__(self, saved):
        self.saved = saved

    def write(self, block):
        require(self.saved.read(len(block)) == block, "protected nested repository changed")
        return len(block)


def snapshot(repo, backup, roots, capture):
    budget = Budget(backup)
    path = backup / "nested.tar"
    with path.open("xb" if capture else "rb") as saved:
        # Tar streaming mode only calls write(bytes); typeshed expects a full IO.
        sink = saved if capture else cast(BinaryIO, Compare(saved))
        parent = os.open(repo, os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW)
        try:
            with tarfile.open(mode="w|", fileobj=sink, format=tarfile.PAX_FORMAT) as archive:
                for root in roots:
                    with directory(parent, root) as fd:
                        add_directory(archive, budget, fd, root, root=True)
        finally:
            os.close(parent)
        if not capture:
            require(not saved.read(1), "incomplete nested repository comparison")


def main(action, git, repo, *arguments):
    executable = shutil.which(git)
    if not executable or not os.path.isabs(executable):
        raise ValueError("native Git executable unavailable")
    # -C does not override a caller's explicit repository or index. Preserve
    # unrelated configuration and transport restrictions.
    env = os.environ.copy()
    for selector in (
        "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
        "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    ):
        env.pop(selector, None)

    def output(*args):
        argv = [executable, "-C", repo, *args]
        return names(subprocess.check_output(argv, env=env))  # nosec B603 -- resolved Git, fixed reads, no shell

    if action == "ignored":
        # Porcelain can be empty after a previous sync introduced ignore
        # rules. Without --directory, Git collapses only embedded repos.
        (target,) = arguments
        require(not target.startswith("-"), "invalid nested tree reference")
        ignored = output("ls-files", "--others", "--ignored", "--exclude-standard", "-z")
        hidden = [path[:-1] for path in ignored if path.endswith("/")]
        if hidden:
            disjoint(hidden, output("ls-tree", "-r", "--name-only", "-z", target))
        return

    backup_path, *targets = arguments
    backup = Path(backup_path)
    roots = names((backup / "nested-roots.nul").read_bytes())
    require(roots and action in ("capture", "preflight", "live", "clean"), "invalid nested check")
    if action in ("capture", "preflight"):
        disjoint(roots, names((backup / "untracked-files.nul").read_bytes()))
        disjoint(roots, output("ls-files", "--cached", "-z"))
        for target in ("HEAD", *targets):
            require(not target.startswith("-"), "invalid nested tree reference")
            disjoint(roots, output("ls-tree", "-r", "--name-only", "-z", target))
    if action == "clean":
        status = output("status", "--porcelain=v1", "--untracked-files=all", "-z")
        # A new ignore rule can hide a protected root, never a tracked delta.
        require(set(status) <= {f"?? {root}/" for root in roots}, "unexpected dirty state")
    snapshot(repo, backup, roots, action == "capture")


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (OSError, ValueError, subprocess.CalledProcessError, tarfile.TarError) as exc:
        sys.exit(f"Nested repository preservation failed: {exc}")
