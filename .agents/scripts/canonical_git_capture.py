#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Execute one OpenCode v2 capture step; never return an unbound Git permit."""

from __future__ import annotations

import configparser
import fcntl
import hashlib
import os
import re
import secrets
import shutil
import stat
import sys
import zlib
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
    # O_NOFOLLOW protects only the final component of an openat call.
    parts = Path(name).parts
    fd = os.open(parts[0], DIRECTORY, dir_fd=parent)
    try:
        for component in parts[1:]:
            child = os.open(component, DIRECTORY, dir_fd=fd)
            os.close(fd)
            fd = child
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


def source_index(gitdir: Path):
    with directory(gitdir) as source:
        index = identity(source, "index")
        require(index is None or (stat.S_ISREG(index[2]) and index[-1] == 1),
                "indirect or shared source index")
        return os.fstat(source).st_ino, index


def check_alternate(objects: int, work: Path, store: Path):
    with directory("info", objects) as info:
        alternate = read_small(info, "alternates")
    # Never start Git with publisher rights, even for a repository probe.
    gitdir = work / ".git"
    if gitdir.is_file():
        with directory(work) as root:
            marker = read_small(root, ".git").rstrip("\n")
        require(marker.startswith("gitdir: "), "invalid source marker")
        gitdir = (work / marker[8:]).resolve(strict=True)
    with directory(gitdir) as source:
        common = gitdir
        if identity(source, "commondir"):
            common = (gitdir / read_small(source, "commondir").rstrip("\n")).resolve(strict=True)
        require(identity(source, "HEAD") and gitdir != store and gitdir not in store.parents
                and store not in gitdir.parents, "invalid source metadata")
    require(common != store and common not in store.parents and store not in common.parents
            and (common / "objects").resolve(strict=True) == common / "objects"
            and alternate == f"{common}/objects\n", "unexpected source object store")
    return gitdir, source_index(gitdir), common, source_index(common)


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


def checked_stage(stage, owned):
    for name, expected in owned.items():
        current = identity(stage, name)
        # Creating loose objects changes the directory timestamps and link count.
        if name == "objects" and current:
            current = current[:3]
        require(current == expected, "stage member replaced")
    require(set(os.listdir(stage)) <= set(owned) | {"index"}, "unknown stage member")


def checked_index(stage):
    """Git may replace our copied input. Accept only checksum-backed new output."""
    with os.fdopen(os.open("index", READ, dir_fd=stage), "rb") as stream:
        info = os.fstat(stream.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1
                and stream.read(4) == b"DIRC" and info.st_size >= 32, "invalid index")
        stream.seek(0)
        digest = hashlib.sha1(usedforsecurity=False)
        remaining = info.st_size - 20
        while remaining:
            block = stream.read(min(65536, remaining))
            require(block, "truncated index")
            digest.update(block)
            remaining -= len(block)
        require(stream.read(20) == digest.digest(), "unverified index")
        return info


def clean_stage(stage: int, owned: dict) -> None:
    """Clean only the bounded Git layout, relative to the original open handle."""
    checked_stage(stage, owned)
    for name in os.listdir(stage):
        if name == "index":
            info = checked_index(stage)
            require(os.path.samestat(info, os.stat(name, dir_fd=stage, follow_symlinks=False)),
                    "stage index replaced")
            os.unlink(name, dir_fd=stage)
        elif name == "HEAD" or SPLIT.fullmatch(name):
            require(identity(stage, name) == owned[name], "foreign stage member")
            os.unlink(name, dir_fd=stage)
        elif name == "objects":
            with directory(name, stage) as objects:
                require(identity(stage, name)[:3] == owned[name], "foreign object directory")
                for prefix in os.listdir(objects):
                    require(re.fullmatch("[0-9a-f]{2}", prefix), "foreign output directory")
                    with directory(prefix, objects) as fanout:
                        for leaf in os.listdir(fanout):
                            require(re.fullmatch("[0-9a-f]{38}", leaf), "foreign object")
                            item = verify_object(fanout, prefix, leaf, cleaning=True)
                            require(os.path.samestat(item, os.stat(leaf, dir_fd=fanout, follow_symlinks=False)),
                                    "foreign loose object")
                            os.unlink(leaf, dir_fd=fanout)
                    os.rmdir(prefix, dir_fd=objects)
            os.rmdir(name, dir_fd=stage)
        elif name == "refs":
            os.rmdir(name, dir_fd=stage)


@contextmanager
def quarantine(fd: int, name: str):
    """Own only a fresh directory. Never recursively clean a caller-selected path."""
    os.mkdir(name, 0o700, dir_fd=fd)
    with directory(name, fd) as stage:
        os.mkdir("objects", 0o700, dir_fd=stage)
        os.mkdir("refs", 0o700, dir_fd=stage)
        new_file(stage, "HEAD", b"ref: refs/heads/snapshot\n")
        owned = {"HEAD": identity(stage, "HEAD"), "refs": identity(stage, "refs"),
                 "objects": identity(stage, "objects")[:3]}
        try:
            yield stage, owned
        finally:
            clean_stage(stage, owned)
            require(os.path.samestat(os.fstat(stage), os.stat(name, dir_fd=fd, follow_symlinks=False)),
                    "capture directory replaced")
            os.rmdir(name, dir_fd=fd)


def verify_object(fd: int, prefix: str, name: str, *, cleaning=False) -> os.stat_result:
    """Validate loose Git object bytes and return the exact inode inspected."""
    digest = hashlib.sha1(usedforsecurity=False)
    inflate = zlib.decompressobj()
    with os.fdopen(os.open(name, READ, dir_fd=fd), "rb") as stream:
        info = os.fstat(stream.fileno())
        require(stat.S_ISREG(info.st_mode) and (info.st_nlink == 1 or (cleaning and info.st_nlink == 2)),
                "unsafe object")
        while chunk := stream.read(65536):
            while chunk:
                digest.update(inflate.decompress(chunk, 65536))
                chunk = inflate.unconsumed_tail
        require(inflate.eof and not inflate.unused_data and digest.hexdigest() == prefix + name,
                "invalid loose object")
        return info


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
                    item = verify_object(src, prefix, name)
                    try:
                        os.link(name, name, src_dir_fd=src, dst_dir_fd=dst, follow_symlinks=False)
                    except FileExistsError:
                        verify_object(dst, prefix, name)
                    else:
                        require(os.path.samestat(item, os.stat(name, dir_fd=dst, follow_symlinks=False)),
                                "loose object replaced")


@contextmanager
def index_lock(fd: int, index: str):
    """Reserve the target with Git's lock protocol; never follow an existing lock."""
    name = index + ".lock"
    with os.fdopen(os.open(name, CREATE, 0o600, dir_fd=fd), "wb") as output:
        try:
            yield output
        finally:
            if identity(fd, name) and os.path.samestat(
                os.fstat(output.fileno()), os.stat(name, dir_fd=fd, follow_symlinks=False)
            ):
                os.unlink(name, dir_fd=fd)


def publish_index(stage, fd, index, original, output):
    verified = checked_index(stage)
    lock = index + ".lock"
    reserved = os.fstat(output.fileno())
    require(reserved.st_nlink == 1 and os.path.samestat(
        reserved, os.stat(lock, dir_fd=fd, follow_symlinks=False)
    ), "index lock replaced")
    with os.fdopen(os.open("index", READ, dir_fd=stage), "rb") as source:
        info = os.fstat(source.fileno())
        require(os.path.samestat(verified, info), "stage index changed")
        shutil.copyfileobj(source, output)
        output.flush()
        os.utime(output.fileno(), ns=(info.st_atime_ns, info.st_mtime_ns))
    reserved = os.fstat(output.fileno())
    require(reserved.st_nlink == 1 and os.path.samestat(
        reserved, os.stat(lock, dir_fd=fd, follow_symlinks=False)
    ) and original == identity(fd, index), "concurrent index update")
    if original:
        os.replace(lock, index, src_dir_fd=fd, dst_dir_fd=fd)
    else:
        os.link(lock, index, src_dir_fd=fd, dst_dir_fd=fd, follow_symlinks=False)
    require(os.path.samestat(reserved, os.stat(index, dir_fd=fd, follow_symlinks=False)),
            "unexpected published index")


@contextmanager
def isolated_git(git, private, work, args, env):
    """Fork before either one-way sandbox. Git cannot inherit store-wide rights."""
    gate, signal = os.pipe()
    result, writer = os.pipe()
    pid = os.fork()
    if not pid:
        try:
            os.close(signal)
            os.close(result)
            expected = os.read(gate, 128)
            if not expected:
                os._exit(42)
            with directory(private) as stage:
                confine(private, stage)
                info = os.fstat(stage)
                require(expected == f"{info.st_dev}:{info.st_ino}".encode(), "stage changed")
            os.dup2(writer, 1)
            seal_metadata()
            os.execve(git, [git, "--git-dir", str(private), "--work-tree", str(work),
                            "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
                            "-c", "core.autocrlf=false", "-c", "core.splitIndex=false",
                            "-c", "index.version=4", "-c", "index.threads=1", *args], env)
        except BaseException:
            os._exit(42)
    os.close(gate)
    os.close(writer)
    status = None

    def run(stage):
        nonlocal status
        info = os.fstat(stage)
        os.write(signal, f"{info.st_dev}:{info.st_ino}".encode())
        with os.fdopen(result, "rb", closefd=False) as output:
            data = output.read(128)
        require(len(data) < 128, "unexpected Git output")
        _, status = os.waitpid(pid, 0)
        require(status == 0, "confined Git operation failed")
        require(re.fullmatch(rb"[0-9a-f]{40}\n", data) if args == ["write-tree"] else not data,
                "invalid capture output")
        return data

    try:
        yield run
    finally:
        os.close(signal)
        os.close(result)
        if status is None:
            os.waitpid(pid, 0)


def capture(git: str, argv: list[str]) -> bytes:
    store, work, index = capture_target(argv)
    require(not any((p / ".git").exists() for p in store.parents),
            "snapshot storage inside a checkout")
    require(":" not in str(store), "ambiguous alternate path")
    env = {"PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
           "GIT_ATTR_NOSYSTEM": "1", "GIT_NO_LAZY_FETCH": "1", "GIT_TERMINAL_PROMPT": "0"}
    with directory(store) as fd, directory("objects", fd) as objects:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        inspect_store(fd)
        check_config(fd, work)
        require(identity(fd, index + ".lock") is None, "index locked")
        original = identity(fd, index)
        source = check_alternate(objects, work, store)
        name = ".capture-" + secrets.token_hex(16)
        private = store / name
        env["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = str(store / "objects")
        env["TMPDIR"] = str(private)
        with isolated_git(git, private, work, argv[4:], env) as run:
            confine(store, fd)
            return transaction(fd, objects, index, original, private, argv, run, source)


def transaction(fd, objects, index, original, private, argv, run, source):
    store = private.parent
    with index_lock(fd, index) as lock:
        with quarantine(fd, private.name) as (stage, owned):
            if original:
                copy_index(fd, stage, index, "index")
            if argv[5:] == ["--no-split-index"]:
                for shared in os.listdir(fd):
                    if SPLIT.fullmatch(shared):
                        copy_index(fd, stage, shared, shared)
                        owned[shared] = identity(stage, shared)
            result = run(stage)
            require(os.path.samestat(os.fstat(fd), store.lstat())
                    and os.path.samestat(os.fstat(objects), (store / "objects").lstat())
                    and os.path.samestat(os.fstat(stage), private.lstat())
                    and original == identity(fd, index), "capture target changed")
            checked_stage(stage, owned)
            require(os.path.samestat(os.fstat(lock.fileno()), os.stat(
                index + ".lock", dir_fd=fd, follow_symlinks=False)), "index lock changed")
            inspect_store(fd)
            require(source == check_alternate(objects, Path.cwd(), store), "source index changed")
            publish_objects(stage, objects)
            if identity(stage, "index"):
                publish_index(stage, fd, index, original, lock)
            return result


def main() -> int:
    try:
        sys.stdout.buffer.write(capture(real_git(sys.argv[1]), sys.argv[2:]))
        return 0
    except (OSError, ValueError, RuntimeError, configparser.Error, zlib.error) as error:
        print(f"BLOCKED by canonical Git guard: private capture failed: {error}", file=sys.stderr)
        return 42


if __name__ == "__main__":
    raise SystemExit(main())
