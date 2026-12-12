# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""One-way write confinement for the snapshot executor and all descendants."""

from __future__ import annotations

import ctypes
import errno
import os
import platform
import re
import stat
import sys
from contextlib import contextmanager
from pathlib import Path

from canonical_git_snapshot import TEMP_INDEX

DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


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


def _index_alias(name, base, info, current):
    if stat.S_ISDIR(info.st_mode):
        require(name != ".git", "nested repository")
        return 0
    require(stat.S_ISREG(info.st_mode), "indirect or special store member")
    if info.st_nlink == 1:
        return 0
    require(base == "." and (name == "index" or TEMP_INDEX.fullmatch(name)), "shared file")
    require(current and current[:2] == (info.st_dev, info.st_ino), "foreign index")
    return 1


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
            aliases += _index_alias(name, base, info, current)
    require(not aliases or (current and current[-1] == aliases), "external index alias")


def _darwin(store: Path) -> None:
    # Parameter binding, never interpolation into the policy language.
    sandbox = ctypes.CDLL("/usr/lib/libsandbox.dylib")
    params = (ctypes.c_char_p * 3)(b"STORE", os.fsencode(store), None)
    error = ctypes.c_char_p()
    profile = b"""(version 1)
        (allow default)
        (deny network*)
        (deny file-write*)
        (allow file-write* (subpath (param "STORE")) (literal "/dev/null"))"""
    if sandbox.sandbox_init_with_parameters(profile, 0, params, ctypes.byref(error)):
        raise PermissionError("cannot confine capture on macOS")


class _PathRule(ctypes.Structure):
    _pack_ = 1
    _fields_ = [("allowed_access", ctypes.c_uint64), ("parent_fd", ctypes.c_int32)]


def _linux(directory: int) -> None:
    # Linux UAPI: landlock_create_ruleset, landlock_add_rule, landlock_restrict_self.
    # ABI 3 is the first to mediate truncate. Unknown syscall tables fail closed.
    if platform.machine() not in {"x86_64", "aarch64"}:
        raise PermissionError("unsupported Landlock architecture")
    libc = ctypes.CDLL(None, use_errno=True)
    syscall = libc.syscall
    if syscall(444, None, 0, 1) < 3:
        raise PermissionError("Landlock ABI 3 or newer required")
    # Handle WRITE_FILE and REMOVE_DIR through TRUNCATE, leaving reads alone.
    # Never grant device, socket, fifo or symlink creation.
    handled = ctypes.c_uint64((1 << 1) | sum(1 << bit for bit in range(4, 15)))
    allowed = sum(1 << bit for bit in (1, 4, 5, 7, 8, 13, 14))
    ruleset = syscall(444, ctypes.byref(handled), ctypes.sizeof(handled), 0)
    if ruleset < 0:
        raise PermissionError("cannot create Landlock ruleset")
    try:
        # Git opens /dev/null O_RDWR on startup, even with all standard fds set.
        null = os.open(os.devnull, os.O_PATH | os.O_NOFOLLOW)
        try:
            info = os.fstat(null)
            device = _PathRule(1 << 1, null)
            if (not stat.S_ISCHR(info.st_mode) or info.st_rdev != os.makedev(1, 3)
                    or syscall(445, ruleset, 1, ctypes.byref(device), 0)):
                raise PermissionError("cannot bind null device")
        finally:
            os.close(null)
        rule = _PathRule(allowed, directory)
        if (syscall(445, ruleset, 1, ctypes.byref(rule), 0)
                or libc.prctl(38, 1, 0, 0, 0)  # PR_SET_NO_NEW_PRIVS
                or syscall(446, ruleset, 0)):
            raise PermissionError("cannot restrict snapshot writes")
    finally:
        os.close(ruleset)


def seal_metadata() -> None:
    """Landlock does not mediate Git's timestamp refresh on alternate objects."""
    if sys.platform != "linux":
        return  # Seatbelt file-write* already includes file-write-times.
    lib = ctypes.CDLL("libseccomp.so.2")
    lib.seccomp_init.restype = ctypes.c_void_p
    context = ctypes.c_void_p(lib.seccomp_init(0x7FFF0000))  # SCMP_ACT_ALLOW
    if not context:
        raise PermissionError("cannot create metadata filter")
    try:
        denied = 0x00050000 | errno.EPERM  # SCMP_ACT_ERRNO
        names = ["utimensat", "fchmod", "fchmodat", "fchown", "fchownat",
                 "setxattr", "lsetxattr", "fsetxattr", "removexattr", "lremovexattr",
                 "fremovexattr", "io_uring_setup", "connect"]
        if platform.machine() == "x86_64":
            names.extend(["utime", "utimes", "futimesat", "chmod", "chown", "lchown"])
        for name in names:
            number = lib.seccomp_syscall_resolve_name(name.encode())
            if number < 0 or lib.seccomp_rule_add(context, denied, number, 0):
                raise PermissionError("cannot configure metadata filter")
        # fchmodat2 has the same number on both supported architectures.
        if lib.seccomp_rule_add(context, denied, 452, 0) or lib.seccomp_load(context):
            raise PermissionError("cannot seal snapshot metadata")
    finally:
        lib.seccomp_release(context)


def confine(store: Path, directory: int) -> None:
    """Called only in the disposable executor, before the first write."""
    if sys.platform == "darwin":
        _darwin(store)
    elif sys.platform == "linux":
        _linux(directory)
    else:
        raise PermissionError("no snapshot write confinement on this platform")
    if not os.path.samestat(os.fstat(directory), store.lstat()):
        raise PermissionError("snapshot store changed")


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
            os.execve(git, [git, "--git-dir", str(private), "--work-tree", str(work),  # nosec B606 -- confined native Git, fixed protocol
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
