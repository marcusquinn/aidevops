# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Part of the read-only `aidevops cleanup diagnose` probe (GH#43103); see storage-diagnose.py."""

import os
import stat
import time


def top_level_names(present):
    """Worktree names (kept in memory, never printed) and births in 24h."""
    names, recent, basis = set(), 0, "ctime"
    cutoff = time.time() - 86400
    for root, st in present:
        if not stat.S_ISDIR(st.st_mode):
            continue
        for name, born, kind in worktree_entries(root):
            names.add(name)
            recent += 1 if born >= cutoff else 0
            basis = "birthtime" if kind == "birthtime" else basis
    return {"names": sorted(names), "recent_24h": recent, "time_basis": basis}


def worktree_entries(root):
    """(name, creation time, basis) for each worktree directory under root."""
    found = []
    try:
        with os.scandir(root) as iterator:
            for entry in iterator:
                if entry.name.startswith((".", "_")) or not entry.is_dir(follow_symlinks=False):
                    continue
                est = entry.stat(follow_symlinks=False)
                born = getattr(est, "st_birthtime", None)
                found.append((entry.name, est.st_ctime if born is None else born,
                              "ctime" if born is None else "birthtime"))
    except OSError:
        pass
    return found
