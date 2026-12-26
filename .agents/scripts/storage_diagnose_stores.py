# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Part of the read-only `aidevops cleanup diagnose` probe (GH#43103); see storage-diagnose.py."""

import os
import tempfile
from canonical_write_worktree_base import worktree_base_dir_from_environment
from storage_diagnose_core import HOME


def store(label, roots, category, protected, next_action):
    return {"label": label, "roots": [os.path.normpath(r) for r in roots if r],
            "category": category, "protected": protected, "next": next_action}


def worktree_bases():
    raw = os.environ.get("AIDEVOPS_DIAG_WORKTREE_BASES", "")
    bases = [b for b in raw.splitlines() if b.strip()]
    if not bases:
        bases = [os.path.expanduser(worktree_base_dir_from_environment())]
    return bases


def retirement_roots(bases):
    roots = []
    for base in bases:
        try:
            with os.scandir(base) as iterator:
                for entry in iterator:
                    if entry.name.startswith((".lifecycle-retire-", ".legacy-retire-")) and \
                            entry.is_dir(follow_symlinks=False):
                        roots.append(entry.path)
        except OSError:
            continue
    return roots


def platform_stores(family):
    lib = os.path.join(HOME, "Library")
    if family == "macos":
        return [
            store("docker-desktop-vm", [os.path.join(lib, "Containers", "com.docker.docker", "Data")],
                  "container-vm", False, "docker system df; aidevops cleanup docker (preview)"),
            store("orbstack-vm", [os.path.join(lib, "Group Containers", "HUBL4Z4JNM.dev.orbstack"),
                                  os.path.join(HOME, ".orbstack")],
                  "container-vm", False, "orb/docker system df; image is sparse, compare allocated"),
            store("user-logs", [os.path.join(lib, "Logs")], "logs", False, "owned by each app"),
            store("user-caches", [os.path.join(lib, "Caches")], "caches", False,
                  "owned by each tool; aidevops does not clean OS/tool caches"),
            store("trash", [os.path.join(HOME, ".Trash")], "trash", False, "aidevops cleanup trash (preview)"),
        ]
    if family in ("linux", "wsl", "bsd"):
        share = os.path.join(HOME, ".local", "share")
        return [
            store("container-storage", [os.path.join(share, "docker"), os.path.join(share, "containers"),
                                        "/var/lib/docker", "/var/lib/containers"],
                  "container-vm", False, "docker system df; aidevops cleanup docker (preview)"),
            store("user-caches", [os.path.join(HOME, ".cache")], "caches", False,
                  "owned by each tool; aidevops does not clean OS/tool caches"),
            store("trash", [os.path.join(share, "Trash")], "trash", False, "aidevops cleanup trash (preview)"),
        ]
    return []


def store_catalogue(family, extra_paths):
    bases = worktree_bases()
    workspace = os.path.join(HOME, ".aidevops", ".agent-workspace")
    work_root = os.environ.get("AIDEVOPS_WORK_DIR") or os.path.join(workspace, "work")
    v2_root = os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT") or os.path.join(
        HOME, ".aidevops", "runtimes", "opencode-v2"
    )
    stores = [
        store("worktrees", bases, "worktrees", "active work", "aidevops cleanup worktrees (preview)"),
        store("orphan-quarantine", [os.path.join(b, "_orphan") for b in bases], "quarantine",
              "recovery data", "aidevops cleanup trash (preview; buckets expire automatically)"),
        store("retirement-backlog", retirement_roots(bases), "retirement", "grace period",
              "converged by the scheduled worktree cleanup; never delete manually"),
        store("dirty-backups", [os.environ.get("AIDEVOPS_DIRTY_BACKUP_ROOT") or
                                os.path.join(workspace, "tmp", "dirty-main-backups")],
              "backups", "recovery data", "aidevops cleanup dirty-backups (preview)"),
        store("aidevops-tmp", [os.path.join(workspace, "tmp")], "temporary", False,
              "aidevops cleanup tmp (preview)"),
        store("aidevops-work", [work_root], "workspace", "agent work packs",
              "inspect per-pack usage read-only; prune superseded drafts or offload cold archives to a separate volume"),
        store("aidevops-recovery", [os.path.join(HOME, ".aidevops", "recovery")], "backups",
              "recovery data", "inspect read-only; no automatic expiry"),
        store("aidevops-logs", [os.path.join(HOME, ".aidevops", "logs")], "logs", False,
              "aidevops cleanup observability (preview)"),
        store("opencode-data", [os.path.join(HOME, ".local", "share", "opencode")], "history-database",
              "session history", "aidevops cleanup opencode (preview); never delete databases"),
        store("opencode-v2-data", [os.path.join(v2_root, "data")], "history-database",
              "session history", "aidevops cleanup opencode (preview); never delete databases"),
        store("system-temp", [tempfile.gettempdir()], "temporary", False, "owned by the OS and each tool"),
    ]
    stores.extend(platform_stores(family))
    for index, path in enumerate(extra_paths, 1):
        stores.append(store("path-%d" % index, [os.path.abspath(path)], "operator-path", False,
                            "inspect read-only"))
    claimed = set()
    for item in stores:
        # A root claimed by an earlier store (TMPDIR inside the workspace, for
        # example) is measured once, so overlapping stores are never summed.
        kept = [r for r in item["roots"] if r not in claimed]
        if item["roots"] and not kept:
            item["overlaps"] = True
        item["roots"] = kept
        claimed.update(kept)
    return stores


def nested_roots(stores):
    """Store roots skipped by other stores' walks so stores never overlap."""
    roots = set()
    for item in stores:
        roots.update(item["roots"])
    return roots
