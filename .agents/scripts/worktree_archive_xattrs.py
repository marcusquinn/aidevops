#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Portable no-follow inspection of metadata requiring separate preservation."""

import ctypes
import errno
import os
import stat
import sys


def darwin_xattrs(path):
    """Use Darwin's libc ABI, including XATTR_NOFOLLOW for pathname inspection."""
    libc = ctypes.CDLL(None, use_errno=True)
    descriptor = isinstance(path, int)
    function = libc.flistxattr if descriptor else libc.listxattr
    function.argtypes = [ctypes.c_int if descriptor else ctypes.c_char_p,
                         ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
    function.restype = ctypes.c_ssize_t
    target = path if descriptor else os.fsencode(path)
    options = 0 if descriptor else 0x0001  # XATTR_NOFOLLOW
    for _ in range(3):
        size = function(target, None, 0, options)
        if size < 0:
            raise OSError(ctypes.get_errno(), "listxattr failed")
        if size == 0:
            return []
        buffer = ctypes.create_string_buffer(size)
        count = function(target, buffer, size, options)
        if count >= 0:
            return [os.fsdecode(name) for name in buffer.raw[:count].split(b"\0") if name]
        if ctypes.get_errno() != errno.ERANGE:
            raise OSError(ctypes.get_errno(), "listxattr failed")
    raise OSError(errno.ERANGE, "extended attributes changed during inspection")


def list_xattrs(path):
    """Return metadata requiring preservation; never follow a pathname symlink.

    Darwin provenance is OS bookkeeping, not restorable user data. Quarantine,
    resource forks, ACLs and all other attributes deliberately remain blocking.
    """
    try:
        if hasattr(os, "listxattr"):
            attributes = (os.listxattr(path) if isinstance(path, int)
                          else os.listxattr(path, follow_symlinks=False))
        elif sys.platform == "darwin":
            attributes = darwin_xattrs(path)
        else:
            raise ValueError("filesystem metadata inspection unavailable")
    except (OSError, AttributeError, NotImplementedError) as error:
        raise ValueError("filesystem metadata inspection unavailable") from error
    return [name for name in attributes
            if not (sys.platform == "darwin" and name == "com.apple.provenance")]


def process_umask():
    """Current umask when it keeps owner rwx and denies world writes, else 022.

    GH#36543: user-private-group hosts (umask 002) create 0775 directories and
    0664 files; restore recreates them under the same umask, so they round-trip.
    """
    mask = os.umask(0o022)  # Portable read; restore immediately.
    os.umask(mask)
    return mask if (mask & 0o702) == 0o002 else 0o022


def allowed_modes(directory, mask, private_root):
    if not directory:
        return {0o644, 0o755, 0o666 & ~mask, 0o777 & ~mask}
    # GH#42310: `mktemp -d` roots are 0700; directory modes are not archived.
    return {0o755, 0o777 & ~mask} | ({0o700} if private_root else set())


def supported_metadata(observed, attributes, tar_metadata=False, private_root=False):
    if observed.st_uid != os.geteuid() or observed.st_gid != os.getegid() or attributes:
        raise ValueError("ownership, ACLs or extended attributes require separate preservation")
    if tar_metadata and stat.S_ISREG(observed.st_mode):
        return  # PAX retains permissions; external inode relationships are not archived.
    if stat.S_ISLNK(observed.st_mode):
        # Git preserves link targets; tar additionally restores and verifies mode.
        # Ordinary mode bits vary with umask on macOS.
        if stat.S_IMODE(observed.st_mode) & 0o7000 or observed.st_nlink != 1:
            raise ValueError("special permissions or hard links require separate preservation")
        return
    directory = stat.S_ISDIR(observed.st_mode)
    mask = process_umask()
    allowed = allowed_modes(directory, mask, private_root)
    if stat.S_IMODE(observed.st_mode) not in allowed or (not directory and observed.st_nlink != 1):
        raise ValueError("special permissions or hard links require separate preservation")
