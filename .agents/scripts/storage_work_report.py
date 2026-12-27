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


def _alloc(st):
    blocks = getattr(st, "st_blocks", -1)
    return blocks * 512 if blocks >= 0 else st.st_size


def _human_kib(kib):
    units = ("K", "M", "G", "T")
    size, idx = float(kib), 0
    while size >= 1024 and idx < 3:
        size /= 1024
        idx += 1
    fmt = "%d%s" if idx == 0 else "%.1f%s"
    return fmt % (size, units[idx])


def _scan_dir(cur, depth, root_dev, stack, state):
    try:
        entries = list(os.scandir(cur))
    except OSError:
        state["partial"] = True
        return
    for entry in entries:
        if state["budget"] <= 0:
            state["partial"] = True
            return
        state["budget"] -= 1
        try:
            st = entry.stat(follow_symlinks=False)
        except OSError:
            state["partial"] = True
            continue
        if st.st_dev != root_dev:
            continue
        state["bytes"] += _alloc(st)
        if entry.is_dir(follow_symlinks=False):
            state["archive"] = state["archive"] or (depth <= 1 and entry.name == "_Archive")
            stack.append((entry.path, depth + 1))


def scan_tree(path, root_dev, deadline, budget):
    state = {"bytes": 0, "archive": False, "partial": False, "budget": budget[0]}
    stack = [(path, 0)]
    while stack and time.monotonic() < deadline and state["budget"] > 0:
        cur, depth = stack.pop()
        _scan_dir(cur, depth, root_dev, stack, state)
    state["partial"] = state["partial"] or bool(stack)
    budget[0] = state["budget"]
    return state["bytes"], state["archive"], state["partial"]


def _build_notes(packs, total_kib, warn_gib, archives, partial):
    top = ", ".join("%s %s" % (name, _human_kib((sz + KIB - 1) // KIB)) for sz, name in packs[:3] if sz > 0)
    parts = [
        "agent work packs (read-only; never auto-cleaned)",
        "top: %s" % top if top else "",
        "WARNING: exceeds %d GiB advisory ceiling" % warn_gib if total_kib >= warn_gib * GIB_KIB else "",
        "WARNING: same-volume _Archive in %s (offload to separate volume or prune superseded drafts)"
        % ", ".join(archives[:3]) if archives else "",
        "partial scan (bounded)" if partial else "",
    ]
    return "; ".join(filter(None, parts))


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
            if st.st_dev != root_dev:
                continue
            size_b = _alloc(st)
            if entry.is_dir(follow_symlinks=False):
                sub_b, has_arch, sub_partial = scan_tree(entry.path, root_dev, deadline, budget)
                size_b += sub_b
                packs.append((size_b, entry.name))
                if has_arch:
                    archives.append(entry.name)
                partial = partial or sub_partial
            total_bytes += size_b
        except OSError:
            partial = True
    packs.sort(reverse=True)
    total_kib = (total_bytes + KIB - 1) // KIB
    return {
        "present": True,
        "size": ("~%s" if partial else "%s") % _human_kib(total_kib),
        "summary": _build_notes(packs, total_kib, warn_gib, archives, partial),
        "total_kib": total_kib,
        "warn": total_kib >= warn_gib * GIB_KIB,
        "same_vol_archives": archives,
        "partial": partial,
    }


def main(argv):
    root = argv[1] if len(argv) > 1 else os.path.expanduser("~/.aidevops/.agent-workspace/work")
    timeout_sec = int(argv[2]) if len(argv) > 2 else 15
    warn_gib = int(argv[3]) if len(argv) > 3 else 50
    result = summarize(root, timeout_sec, warn_gib)
    out = json.dumps(result) if "--json" in argv[4:] else "%s\t%s" % (result["size"], result["summary"])
    sys.stdout.write(out + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
