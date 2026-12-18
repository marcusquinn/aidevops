# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Fail-closed ownership and Linux UPG permission checks for private configs."""

import errno
import grp
import os
import pwd
import sys


# #aidevops:trust-boundary — mirror worker_lifecycle.permissions UPG rule so
# non-secret configs (repos.json) on Linux umask 0002 hosts pass only when no
# other principal or POSIX access ACL can write them.
def user_private_group(gid: int) -> bool:
    try:
        owner = pwd.getpwuid(os.getuid())
        group = grp.getgrgid(gid)
    except KeyError:
        return False
    if gid != owner.pw_gid or group.gr_name != owner.pw_name:
        return False
    if any(member != owner.pw_name for member in group.gr_mem):
        return False
    return all(entry.pw_gid != gid or entry.pw_uid == owner.pw_uid for entry in pwd.getpwall())


def no_extended_access_acl(fd: int) -> bool:
    if sys.platform != "linux" or not hasattr(os, "getxattr"):
        return False
    try:
        os.getxattr(fd, "system.posix_acl_access")
    except OSError as error:
        return error.errno == errno.ENODATA
    return False


def group_write_is_private(fd: int, info: os.stat_result) -> bool:
    return (info.st_uid == os.getuid() and user_private_group(info.st_gid)
            and no_extended_access_acl(fd))
