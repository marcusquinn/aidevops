#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Bounded read-only summary of agent workspace packs for `aidevops cleanup report`.

Measures allocated bytes under ~/.aidevops/.agent-workspace/work without following
symlinks or crossing filesystem mounts, flags packs above the advisory GiB ceiling,
and detects same-volume `_Archive` directories (depth <= 2). Outputs only directory
basenames and sizes — never full paths or usernames, and never mutates files.
"""

import json
import os
import sys
import time

MAX_ENTRIES = 500_000
KIB = 1024
GIB_KIB = 1024 * 1024


def allocated_bytes(stat_result):
    blocks = getattr(stat_result, "st_blocks", None)
    return blocks * 512 if blocks is not None and blocks >= 0 else stat_result.st_size


def _scan_dir(cur, depth, root_dev, stack, budget):
    """Scan one directory; return (bytes, found_archive, partial)."""
    total = 0
    found_archive = False
    partial = False
    try:
        iterator = os.scandir(cur)
    except OSError:
        return 0, False, True
    with iterator as entries:
        for entry in entries:
            if budget[0] <= 0:
                return total, found_archive, True
            budget[0] -= 1
            try:
                st = entry.stat(follow_symlinks=False)
            except OSError:
                partial = True
                continue
            if st.st_dev != root_dev:
                continue
            total += allocated_bytes(st)
            if entry.is_dir(follow_symlinks=False):
                if depth <= 1 and entry.name == "_Archive":
                    found_archive = True
                stack.append((entry.path, depth + 1))
    return total, found_archive, partial


def scan_tree(path, root_dev, deadline, budget):
    """Return (bytes, same_vol_archive_found, partial)."""
    total = 0
    same_vol_archive = False
    partial = False
    stack = [(path, 0)]
    while stack:
        if time.monotonic() >= deadline or budget[0] <= 0:
            partial = True
            break
        cur, depth = stack.pop()
        sub_bytes, sub_arch, sub_partial = _scan_dir(cur, depth, root_dev, stack, budget)
        total += sub_bytes
        same_vol_archive = same_vol_archive or sub_arch
        partial = partial or sub_partial
    return total, same_vol_archive, partial


def human_kib(kib):
    size = float(kib)
    for unit in ("K", "M", "G", "T"):
        if size < 1024 or unit == "T":
            return ("%d%s" if unit == "K" else "%.1f%s") % (size, unit)
        size /= 1024
    return "%dK" % kib


def _build_notes(packs, total_kib, warn_gib, archives, partial):
    top = ", ".join("%s %s" % (name, human_kib((sz + KIB - 1) // KIB)) for sz, name in packs[:3] if sz > 0)
    notes = ["agent work packs (read-only; never auto-cleaned)"]
    if top:
        notes.append("top: %s" % top)
    if total_kib >= warn_gib * GIB_KIB:
        notes.append("WARNING: exceeds %d GiB advisory ceiling" % warn_gib)
    if archives:
        notes.append(
            "WARNING: same-volume _Archive in %s (offload to separate volume or prune superseded drafts)"
            % ", ".join(archives[:3])
        )
    if partial:
        notes.append("partial scan (bounded)")
    return "; ".join(notes)


def summarize(root, timeout_sec, warn_gib):
    if not os.path.isdir(root):
        return {"present": False, "size": "0K", "summary": "agent work packs (absent; never auto-cleaned)"}
    root_dev = os.lstat(root).st_dev
    deadline = time.monotonic() + max(1, timeout_sec)
    budget = [MAX_ENTRIES]
    try:
        entries = sorted(os.scandir(root), key=lambda e: e.name)
    except OSError:
        return {"present": True, "size": "?", "summary": "agent work packs (unreadable; never auto-cleaned)"}
    packs, archives, total_bytes, partial = [], [], 0, False
    for entry in entries:
        try:
            st = entry.stat(follow_symlinks=False)
        except OSError:
            partial = True
            continue
        if st.st_dev != root_dev:
            continue
        if entry.is_dir(follow_symlinks=False):
            size_b, has_arch, sub_partial = scan_tree(entry.path, root_dev, deadline, budget)
            size_b += allocated_bytes(st)
            total_bytes += size_b
            packs.append((size_b, entry.name))
            if has_arch:
                archives.append(entry.name)
            partial = partial or sub_partial
        else:
            total_bytes += allocated_bytes(st)
    packs.sort(reverse=True)
    total_kib = (total_bytes + KIB - 1) // KIB
    size_str = ("~%s" if partial else "%s") % human_kib(total_kib)
    return {
        "present": True,
        "size": size_str,
        "summary": _build_notes(packs, total_kib, warn_gib, archives, partial),
        "total_kib": total_kib,
        "warn": total_kib >= warn_gib * GIB_KIB,
        "same_vol_archives": archives,
        "partial": partial,
    }


def main(argv):
    root = argv[1] if len(argv) > 1 else os.path.expanduser("~/.aidevops/.agent-workspace/work")
    timeout_sec = int(argv[2]) if len(argv) > 2 and argv[2].isdigit() else 15
    warn_gib = int(argv[3]) if len(argv) > 3 and argv[3].isdigit() else 50
    result = summarize(root, timeout_sec, warn_gib)
    if "--json" in argv[4:]:
        json.dump(result, sys.stdout)
        sys.stdout.write("\n")
    else:
        sys.stdout.write("%s\t%s\n" % (result["size"], result["summary"]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
