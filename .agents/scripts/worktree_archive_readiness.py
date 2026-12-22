#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Bounded, opaque framework records in the existing Git-admin artifact."""

READINESS_ADMIN_FILES = {
    "aidevops/js-readiness.json", "aidevops/js-restore.json",
    "aidevops/js-readiness-entry", "aidevops/js-prepare.json",
}
# Legacy admission diagnostics are preserved as data, not added to the current
# readiness protocol or interpreted as dependency-install approval.
OPAQUE_ADMIN_FILES = READINESS_ADMIN_FILES | {
    "aidevops/js-admission.json", "aidevops-profile-publication.json",
    # lint-staged's backup of unstaged changes stays in the Git dir when a
    # pre-commit hook is interrupted. It may hold the only copy of that work,
    # so it is preserved as bounded opaque data, never deleted or interpreted.
    "lint-staged_unstaged.patch",
    # GH#43525: Codex archive identity marker is validated as codex.archiveid
    # only, preserved as bounded evidence, and never restored to a new worktree.
    "codex-archive.config",
}
MAX_READINESS_BYTES = 1024 * 1024


def read_admin_bytes(entry, name):
    """Bound readiness input before allocation; leave Git's own files unchanged."""
    if name not in OPAQUE_ADMIN_FILES:
        return entry.read_bytes()
    with entry.open("rb") as handle:
        content = handle.read(MAX_READINESS_BYTES + 1)
    if len(content) > MAX_READINESS_BYTES:
        raise ValueError(f"git_admin:readiness_too_large:{name}")
    return content


def validate_readiness_payload(name, value):
    """Apply the same limit to encoded records before decoding/restoration."""
    if name not in OPAQUE_ADMIN_FILES:
        return
    if not isinstance(value, str) or len(value) > MAX_READINESS_BYTES * 2:
        raise ValueError(f"git_admin:readiness_too_large:{name}")
