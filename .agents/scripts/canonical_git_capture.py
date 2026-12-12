#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Execute one OpenCode v2 capture step; never return an unbound Git permit."""

from __future__ import annotations

import configparser
import fcntl
import os
import re
import secrets
import shutil
import stat
import subprocess  # nosec B404 -- fixed plumbing argv, no shell
import sys
from contextlib import contextmanager
from pathlib import Path

if __name__ == "__main__":
    # The shim runs with -IB: no PYTHONPATH, user site or bytecode writes.
    sys.path.insert(0, str(Path(__file__).resolve().parent))

from canonical_git_confinement import confine, seal_metadata
from canonical_git_snapshot import TEMP_INDEX, capture_target
from native_git import real_git

DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
READ = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
CREATE = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
SPLIT = re.compile(r"sharedindex\.[0-9a-f]{40}")


def require(condition: object, reason: str) -> None:
    if not condition:
        raise PermissionError(reason)


@contextmanager
def directory(name: str | Path, parent: int | None = None):
    fd = os.open(name, DIRECTORY, dir_fd=parent)
    try:
        yield fd
    finally:
        os.close(fd)


def identity(fd: int, name: str) -> tuple[int, ...] | None:
    try:
        info = os.stat(name, dir_fd=fd, follow_symlinks=False)
    except FileNotFoundError:
        return None
    return (info.st_dev, info.st_ino, info.st_mode, info.st_ctime_ns, info.st_nlink)


def inspect_store(fd: int) -> None:
    """Only the current index and its private temporary aliases may share an inode."""
    root = os.fstat(fd)
    require(root.st_uid == os.geteuid() and not root.st_mode & 0o022, "unsafe store owner or mode")
    current = identity(fd, "index")
    aliases = 0

    def fail(error: OSError) -> None:
        raise error

    for base, dirs, files, here in os.fwalk(".", dir_fd=fd, onerror=fail):
        for name in dirs + files:
            if base == "./hooks":
                require(name.endswith(".sample"), "unexpected hook")
            info = os.stat(name, dir_fd=here, follow_symlinks=False)
            require(info.st_dev == root.st_dev and info.st_uid == root.st_uid, "foreign store member")
            if stat.S_ISDIR(info.st_mode):
                require(name != ".git", "nested repository")
                continue
            require(stat.S_ISREG(info.st_mode), "indirect or special store member")
            if info.st_nlink > 1:
                require(base == "." and (name == "index" or TEMP_INDEX.fullmatch(name))
                        and current and current[:2] == (info.st_dev, info.st_ino), "shared file")
                aliases += 1
    require(not aliases or (current and current[-1] == aliases), "external index alias")


def read_small(fd: int, name: str) -> str:
    with os.fdopen(os.open(name, READ, dir_fd=fd), "rb") as stream:
        require(stat.S_ISREG(os.fstat(stream.fileno()).st_mode), "not a regular file")
        data = stream.read(65537)
        require(len(data) <= 65536, "oversize metadata")
        return data.decode()


def check_config(fd: int, work: Path) -> None:
    """Validate the supported layout, but never let Git interpret live configuration."""
    for name in ("commondir", "gitdir", "config.worktree", "index.lock"):
        require(identity(fd, name) is None, "indirect or busy store")
    config = configparser.ConfigParser(interpolation=None)
    config.read_string(read_small(fd, "config"))
    require(set(config.sections()) == {"core", "include"}
            and dict(config["include"]) == {"path": "opencode.gitconfig"}, "unexpected store config")
    core = dict(config["core"])
    require(core.pop("worktree", "") == str(work) and core.pop("bare", "") == "false"
            and core.pop("repositoryformatversion", "") == "0", "unbound store")
    require(set(core) <= {"filemode", "ignorecase", "precomposeunicode", "logallrefupdates", "symlinks"}
            and all(v in {"true", "false"} for v in core.values()), "unsafe store config")
    settings = configparser.ConfigParser(interpolation=None)
    settings.read_string(read_small(fd, "opencode.gitconfig"))
    require({k: dict(settings[k]) for k in settings.sections()} == {
        "core": {"autocrlf": "false", "longpaths": "true", "symlinks": "true",
                 "fsmonitor": "false", "untrackedcache": "true", "splitindex": "false"},
        "feature": {"manyfiles": "true"},
        "index": {"version": "4", "threads": "true"},
    }, "unrecognized OpenCode settings")


def check_alternate(objects: int, work: Path, store: Path, git: str, env: dict[str, str]) -> None:
    with directory("info", objects) as info:
        alternate = read_small(info, "alternates")
    result = subprocess.run(  # nosec B603 -- read-only metadata with scrubbed environment
        [git, "rev-parse", "--path-format=absolute", "--git-common-dir"],
        cwd=work, env=env, input=b"", capture_output=True, check=True, timeout=5,
    )
    common = Path(os.fsdecode(result.stdout.rstrip(b"\n"))).resolve(strict=True)
    require(common != store and common not in store.parents and store not in common.parents
            and alternate == f"{common}/objects\n", "unexpected source object store")


def new_file(fd: int, name: str, data: bytes) -> None:
    with os.fdopen(os.open(name, CREATE, 0o600, dir_fd=fd), "wb") as stream:
        stream.write(data)


def copy_index(src: int, dst: int, name: str, target: str) -> None:
    with os.fdopen(os.open(name, READ, dir_fd=src), "rb") as source:
        info = os.fstat(source.fileno())
        require(stat.S_ISREG(info.st_mode), "invalid index")
        with os.fdopen(os.open(target, CREATE, 0o600, dir_fd=dst), "wb") as output:
            shutil.copyfileobj(source, output)
            output.flush()
            os.utime(output.fileno(), ns=(info.st_atime_ns, info.st_mtime_ns))


@contextmanager
def quarantine(fd: int):
    """Own only a fresh directory. Never recursively clean a caller-selected path."""
    name = ".capture-" + secrets.token_hex(16)
    os.mkdir(name, 0o700, dir_fd=fd)
    with directory(name, fd) as stage:
        try:
            os.mkdir("objects", 0o700, dir_fd=stage)
            os.mkdir("refs", 0o700, dir_fd=stage)
            new_file(stage, "HEAD", b"ref: refs/heads/snapshot\n")
            new_file(stage, "config", b"[core]\n\thooksPath = /dev/null\n\tfsmonitor = false\n"
                     b"\tautocrlf = false\n\tsplitIndex = false\n[index]\n\tversion = 4\n")
            yield name, stage
        finally:
            require(os.path.samestat(os.fstat(stage), os.stat(name, dir_fd=fd, follow_symlinks=False)),
                    "capture directory replaced")
            shutil.rmtree(name, dir_fd=fd)


def publish_objects(stage: int, objects: int) -> None:
    """Install only new loose objects, never opening an existing member for writing."""
    with directory("objects", stage) as source:
        for prefix in os.listdir(source):
            require(re.fullmatch("[0-9a-f]{2}", prefix), "unexpected Git output")
            try:
                os.mkdir(prefix, 0o700, dir_fd=objects)
            except FileExistsError:
                pass
            with directory(prefix, source) as src, directory(prefix, objects) as dst:
                for name in os.listdir(src):
                    require(re.fullmatch("[0-9a-f]{38}", name), "unexpected loose object")
                    item = os.stat(name, dir_fd=src, follow_symlinks=False)
                    require(stat.S_ISREG(item.st_mode) and item.st_nlink == 1, "unsafe object")
                    try:
                        os.link(name, name, src_dir_fd=src, dst_dir_fd=dst, follow_symlinks=False)
                    except FileExistsError:
                        raise PermissionError("object publication collision") from None


def capture(git: str, argv: list[str]) -> bytes:
    store, work, index = capture_target(argv)
    env = {"PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
           "GIT_ATTR_NOSYSTEM": "1", "GIT_NO_LAZY_FETCH": "1", "GIT_TERMINAL_PROMPT": "0"}
    with directory(store) as fd, directory("objects", fd) as objects:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        inspect_store(fd)
        check_config(fd, work)
        require(identity(fd, index + ".lock") is None, "index locked")
        original = identity(fd, index)
        confine(store, fd)
        check_alternate(objects, work, store, git, env)
        with quarantine(fd) as (name, stage):
            if original:
                copy_index(fd, stage, index, "index")
            if argv[5:] == ["--no-split-index"]:
                for shared in os.listdir(fd):
                    if SPLIT.fullmatch(shared):
                        copy_index(fd, stage, shared, shared)
            private = store / name
            env["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = str(store / "objects")
            env["TMPDIR"] = str(private)
            seal_metadata()
            result = subprocess.run(  # nosec B603 -- exact v2 argv only, inherited kernel policy
                [git, "--git-dir", str(private), "--work-tree", str(work), *argv[4:]],
                cwd=work, env=env, stdout=subprocess.PIPE, check=True,
            )
            require(os.path.samestat(os.fstat(fd), store.lstat())
                    and os.path.samestat(os.fstat(objects), (store / "objects").lstat())
                    and os.path.samestat(os.fstat(stage), private.lstat())
                    and original == identity(fd, index), "capture target changed")
            inspect_store(fd)
            publish_objects(stage, objects)
            if identity(stage, "index"):
                require(original == identity(fd, index) and not identity(fd, index + ".lock"),
                        "concurrent index update")
                os.replace("index", index, src_dir_fd=stage, dst_dir_fd=fd)
            return result.stdout


def main() -> int:
    try:
        sys.stdout.buffer.write(capture(real_git(sys.argv[1]), sys.argv[2:]))
        return 0
    except (OSError, ValueError, RuntimeError, configparser.Error, subprocess.SubprocessError) as error:
        print(f"BLOCKED by canonical Git guard: private capture failed: {error}", file=sys.stderr)
        return 42


if __name__ == "__main__":
    raise SystemExit(main())
