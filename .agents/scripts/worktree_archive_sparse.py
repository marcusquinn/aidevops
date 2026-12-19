#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Sparse-checkout state for Git-only archives (GH#42281).

Git-created sparse worktrees keep core.sparseCheckout[Cone] in config.worktree
(preserved as bytes by worktree_archive_runtime_config) and patterns in
info/sparse-checkout. Patterns travel in the fingerprint; `restore-sparse`
re-applies them to an independent restored clone, never to a shared config.
"""

import json
import os
from pathlib import Path
import subprocess

from worktree_archive_git import git

SPARSE_CONFIG_KEYS = frozenset({"core.sparsecheckout", "core.sparsecheckoutcone", "index.sparse"})
SPARSE_FIELD = "sparse_checkout"


def sparse_patterns(admin):
    """Return the linked worktree's sparse-checkout pattern bytes, or None."""
    from worktree_archive_admin_entries import sparse_checkout_fingerprint
    found = sparse_checkout_fingerprint(Path(admin))
    return bytes.fromhex(found["info/sparse-checkout"]) if found else None


def require_sparse_state(root, admin):
    """Skip-worktree entries are supported only as real sparse-checkout state."""
    if sparse_patterns(admin) is None:
        raise ValueError("git_admin:skip_worktree_without_sparse_patterns")
    try:
        enabled = git(root, "config", "--bool", "--get", "core.sparseCheckout").strip()
    except subprocess.CalledProcessError:
        enabled = b""
    if enabled != b"true":
        raise ValueError("git_admin:skip_worktree_without_sparse_config")


def sparse_fields(admin):
    patterns = sparse_patterns(admin)
    return {} if patterns is None else {SPARSE_FIELD: patterns.hex()}


def restore_sparse(target, archive, config_name, keys_field):
    """Re-apply captured sparse-checkout layout to an independent restored clone."""
    manifest = json.loads((Path(archive) / "manifest.json").read_text(encoding="utf-8"))
    saved = manifest.get("source_fingerprint", {})
    encoded = saved.get(SPARSE_FIELD)
    if encoded is None:
        return
    target = Path(target).resolve(strict=True)
    admin = Path(os.fsdecode(git(target, "rev-parse", "--absolute-git-dir").rstrip(b"\n")))
    info = admin / "info"
    info.mkdir(mode=0o700, exist_ok=True)
    (info / "sparse-checkout").write_bytes(bytes.fromhex(encoded))
    config_path = Path(archive) / config_name
    if not config_path.is_file() or "core.sparsecheckout" not in (saved.get(keys_field) or ()):
        return  # Inert patterns: keep the file, leave the layout full.
    cone = False
    for entry in git(target, "config", "--file", "-", "--no-includes", "--null", "--list",
                     data=config_path.read_bytes()).split(b"\0"):
        key, _, value = entry.partition(b"\n")
        if key.decode("ascii").lower() == "core.sparsecheckoutcone":
            cone = value.strip().lower() in (b"true", b"yes", b"on", b"1")
    git(target, "config", "core.sparseCheckout", "true")
    git(target, "config", "core.sparseCheckoutCone", "true" if cone else "false")
    git(target, "sparse-checkout", "reapply")
