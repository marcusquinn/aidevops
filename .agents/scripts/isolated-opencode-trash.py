#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only Linux accounting for Trash redirected by the OpenCode launcher."""

import datetime
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess  # nosec B404 -- only used for fixed, read-only system du argv.
import sys
import time


PROJECT = re.compile(r"project-.+-[0-9]+\Z")
DATE = re.compile(rb"^DeletionDate=(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)$", re.M)


def deletion_date(metadata):
    try:
        fd = os.open(metadata, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                return None
            data = stream.read(4097)
        matches = DATE.findall(data) if len(data) <= 4096 else []
        if len(matches) != 1 or not data.startswith(b"[Trash Info]\n"):
            return None
        value = matches[0].decode("ascii")
        datetime.datetime.fromisoformat(value)
        return value
    except (OSError, ValueError):
        return None


def count_entries(trash, deadline, result):
    files, info = trash / "files", trash / "info"
    if files.is_symlink() or not files.is_dir():
        return
    have_info = not info.is_symlink() and info.is_dir()
    with os.scandir(files) as entries:
        for entry in entries:
            if time.monotonic() >= deadline:
                raise TimeoutError
            result["entries"] += 1
            date = deletion_date(info / (entry.name + ".trashinfo")) if have_info else None
            if date is None:
                result["unknown_dates"] += 1
            elif result["oldest"] is None or date < result["oldest"]:
                result["oldest"] = date


def du_rows(root, seconds):
    executable = shutil.which("du", path="/usr/bin:/bin:/run/current-system/sw/bin")
    if executable is None:
        raise FileNotFoundError("du not found in trusted system locations")
    output = subprocess.check_output(  # nosec B603 -- executable from fixed system directories; root is a literal operand.
        [executable, "-k", "-0", "--max-depth=2", "--", str(root)],
        stderr=subprocess.DEVNULL, timeout=seconds,
    )
    return output.rstrip(b"\0").split(b"\0")


def measure(root, seconds):
    result = dict(other_kib=0, trash_kib=0, entries=0, unknown_dates=0, oldest=None)
    if not root.is_absolute() or root.is_symlink():
        raise ValueError("invalid isolated storage root")
    if not root.exists():
        return result
    if not root.is_dir():
        raise ValueError("isolated storage root is not a directory")
    deadline = time.monotonic() + seconds
    for row in du_rows(root, seconds):
        size, path = row.split(b"\t", 1)
        current = Path(os.fsdecode(path))
        if current == root:
            result["other_kib"] = int(size)
            continue
        if current.name != "Trash" or current.parent.parent != root:
            continue
        if not PROJECT.fullmatch(current.parent.name):
            continue
        if not (current.parent.is_symlink() or current.is_symlink()):
            result["trash_kib"] += int(size)
            count_entries(current, deadline, result)
    # Both totals come from the same du run, including hardlink accounting.
    result["other_kib"] -= result["trash_kib"]
    if result["other_kib"] < 0:
        raise ValueError("inconsistent isolated storage totals")
    return result


def main():
    try:
        print(json.dumps(measure(Path(sys.argv[1]), float(sys.argv[2]))))
    except (TimeoutError, subprocess.TimeoutExpired):
        return 124
    except (OSError, ValueError, subprocess.SubprocessError):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
