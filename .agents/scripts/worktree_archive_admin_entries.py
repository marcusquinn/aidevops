#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Per-entry classification helpers for worktree archive Git administration."""

import os
import re

from worktree_archive_readiness import read_admin_bytes


OPERATIONS = {"MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "REBASE_HEAD",
              "rebase-merge", "rebase-apply", "sequencer", "BISECT_LOG"}
INDEPENDENT_INFRASTRUCTURE = {"objects", "refs", "config", "description", "hooks", "info", "packed-refs"}
PUBLISHER_DIR_RE = re.compile(r"^aidevops-publisher\.[A-Za-z0-9_-]{6}$")
PUBLISHER_FILES = frozenset({"ready", "go", "abort", "stdout.log", "stderr.log", "vm-exit"})


def validate_admin_entry(entry, name, allow_merge=False):
    if name == "index.lock":
        raise ValueError("git_admin:index_locked:index.lock")
    if name == "locked":
        # GH#41931: an operator lock or an interrupted `worktree add` lock is a
        # named refusal, never an unknown entry. The archive producer keeps it;
        # the lifecycle retires only after its own guarded staleness recovery.
        raise ValueError("git_admin:worktree_locked:locked")
    if name == "aidevops-recovery-hold":
        # GH#42613: an intentional preservation hold for unpublished post-terminal
        # commits (headless-runtime-worker-orphan.sh). Symlinks keep precedence.
        if entry.is_symlink():
            raise ValueError(f"git_admin:symlink:{name}")
        raise ValueError(f"git_admin:recovery_hold:{name}")
    if (name in OPERATIONS and not (allow_merge and name == 'MERGE_HEAD')) or name == "aidevops/js-install-partial":
        raise ValueError(f"git_admin:unfinished_operation:{name}")
    if entry.is_symlink():
        raise ValueError(f"git_admin:symlink:{name}")


def sparse_checkout_fingerprint(admin):
    # Fingerprint the restored pattern file without scanning unrelated
    # independent repository metadata (for example, info/exclude).
    name = "info/sparse-checkout"
    sparse = admin / name
    if not os.path.lexists(sparse):
        return {}
    validate_admin_entry(sparse, name)
    if not sparse.is_file():
        raise ValueError(f"git_admin:unknown_entry:{name}")
    return {name: read_admin_bytes(sparse, name).hex()}


def _is_publisher_state_dir(entry, name, linked):
    # GH#43003: full-loop-release-helper.sh stores detached publisher IPC/logs
    # under <git_dir>/aidevops-publisher.XXXXXX; not Git state to restore.
    if not linked or not PUBLISHER_DIR_RE.fullmatch(name):
        return False
    if entry.is_symlink() or not entry.is_dir():
        return False
    return all(
        not child.is_symlink() and child.is_file() and child.name in PUBLISHER_FILES
        for child in entry.iterdir()
    )


def admin_entry_ignorable(entry, name, linked):
    # Empty legacy "branches" dir: stock templates and some Git versions create
    # it, also in linked admin dirs (GH#36607); a non-empty one stays unknown.
    if name == "branches":
        return entry.is_dir() and not any(entry.iterdir())
    if _is_publisher_state_dir(entry, name, linked):
        return True
    # Independent restores contain ordinary repository infrastructure.
    return not linked and (name == "logs/refs" or name.split("/")[0] in INDEPENDENT_INFRASTRUCTURE)
