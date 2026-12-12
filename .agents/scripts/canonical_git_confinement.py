# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""One-way write confinement for the snapshot executor and all descendants."""

from __future__ import annotations

import ctypes
import errno
import os
import platform
import stat
import sys
from pathlib import Path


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
