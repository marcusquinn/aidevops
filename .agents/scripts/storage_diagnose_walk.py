# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Part of the read-only `aidevops cleanup diagnose` probe (GH#43103); see storage-diagnose.py."""

import os
import stat
import time
from storage_diagnose_births import top_level_names
from storage_diagnose_core import UNKNOWN


class Walk:
    """Accumulates one store's bounded scan."""

    def __init__(self, dev, max_entries, deadline):
        self.dev = dev
        self.max_entries = max_entries
        self.deadline = deadline
        self.apparent = 0
        self.allocated = 0
        self.allocation_known = True
        self.entries = 0
        self.db_bytes = 0
        self.wal_bytes = 0
        self.partial = set()
        self.notes = set()

    def add_file(self, name, st, seen):
        if st.st_nlink > 1:
            key = (st.st_dev, st.st_ino)
            if key in seen:
                self.notes.add("hardlinks-counted-once")
                return
            seen.add(key)
        self.apparent += st.st_size
        blocks = getattr(st, "st_blocks", None)
        if blocks is None:
            self.allocation_known = False
        else:
            self.allocated += blocks * 512
        if name.endswith((".db", ".sqlite", ".sqlite3")):
            self.db_bytes += st.st_size
        elif name.endswith(("-wal", "-journal")):
            self.wal_bytes += st.st_size

    def exhausted(self):
        if self.entries >= self.max_entries:
            self.partial.add("entry-limit")
            return True
        if time.monotonic() >= self.deadline:
            self.partial.add("timeout")
            return True
        return False


def walk_dir(walk, root, skip, seen):
    stack = [root]
    while stack:
        if walk.exhausted():
            return
        current = stack.pop()
        try:
            iterator = os.scandir(current)
        except PermissionError:
            walk.partial.add("permission-denied")
            continue
        except OSError:
            walk.partial.add("vanished-or-unreadable")
            continue
        with iterator:
            for entry in iterator:
                walk.entries += 1
                if walk.exhausted():
                    return
                walk_entry(walk, entry, stack, skip, seen)


def walk_entry(walk, entry, stack, skip, seen):
    try:
        st = entry.stat(follow_symlinks=False)
    except OSError:
        walk.partial.add("vanished-or-unreadable")
        return
    if stat.S_ISLNK(st.st_mode):
        walk.notes.add("symlinks-not-followed")
        return
    if st.st_dev != walk.dev:
        walk.notes.add("other-mounts-skipped")
        return
    if stat.S_ISDIR(st.st_mode):
        if entry.path in skip:
            return
        stack.append(entry.path)
    elif stat.S_ISREG(st.st_mode):
        walk.add_file(entry.name, st, seen)


def measure_store(item, ctx, seen):
    """Measure every root of one store. Absent roots are not zero bytes."""
    if item.get("overlaps"):
        return {"state": "overlaps-earlier-store"}
    present, failure = present_roots(item["roots"])
    if failure or not present:
        return failure or {"state": "absent"}
    return scan_present(item, present, ctx, seen)


def present_roots(roots):
    """([(root, stat)], failure result or None); symlink roots are ignored."""
    present = []
    for root in roots:
        try:
            st = os.stat(root, follow_symlinks=False)
        except FileNotFoundError:
            continue
        except OSError:
            return [], {"state": UNKNOWN, "reason": "permission-denied"}
        if not stat.S_ISLNK(st.st_mode):
            present.append((root, st))
    return present, None


def scan_present(item, present, ctx, seen):
    started = time.monotonic()
    deadline = min(started + ctx["clock"].probe_budget(), ctx["sample_deadline"])
    walk = Walk(present[0][1].st_dev, ctx["max_entries"], deadline)
    for root, st in present:
        walk.dev = st.st_dev
        if stat.S_ISREG(st.st_mode):
            walk.add_file(os.path.basename(root), st, seen)
        elif stat.S_ISDIR(st.st_mode):
            walk_dir(walk, root, ctx["skip_roots"], seen)
    devs = sorted({st.st_dev for _root, st in present})
    result = {
        "state": "partial" if walk.partial else "measured",
        # Midpoint of the scan, so rates use the elapsed time between scans.
        "measured_at": (started + time.monotonic()) / 2,
        "devs": devs,
        "same_filesystem": devs == [ctx["target_dev"]],
        "apparent_bytes": walk.apparent,
        "allocated_bytes": walk.allocated if walk.allocation_known else None,
        "entries_scanned": walk.entries,
        "partial_reasons": sorted(walk.partial),
        "notes": sorted(walk.notes),
    }
    if walk.db_bytes or walk.wal_bytes:
        result["database_bytes"] = walk.db_bytes
        result["wal_journal_bytes"] = walk.wal_bytes
    if item["category"] == "worktrees":
        result["top_level"] = top_level_names(present)
    return result
