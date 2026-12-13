#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Capture, verify and restore the AUTO_MERGE tree and its object closure."""

import json
import os
from pathlib import Path
import stat
import subprocess  # nosec B404 -- exception types only; Git runs through worktree_archive_git.git

from worktree_archive_administration import validate_admin_entry
from worktree_archive_git import (
    auto_merge_oid, capture_bundle, fetch_preservation, git, validate_auto_merge,
)


def auto_merge(root, admin=None, validated=None):
    """Return the validated AUTO_MERGE tree, or None.

    A caller may share the admin directory it resolved in the same pass, and the
    AUTO_MERGE OID that pass already proved is a tree (`validated`). Only that
    exact OID skips the repeat `cat-file -t`; a changed file is still validated.
    """
    if admin is None:
        admin = Path(os.fsdecode(git(root, "rev-parse", "--absolute-git-dir").rstrip(b"\n")))
    path = Path(admin) / "AUTO_MERGE"
    if not os.path.lexists(path):
        return None
    validate_admin_entry(path, "AUTO_MERGE")
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, 'rb') as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise ValueError('git_admin:AUTO_MERGE_not_regular')
        oid = auto_merge_oid(stream.read(66))
    if oid != validated:
        validate_auto_merge(root, oid)
    return oid


def _is_ancestor(root, ancestor, descendant):
    """Return True when ancestor is reachable from descendant."""
    try:
        git(root, 'merge-base', '--is-ancestor', ancestor, descendant)
    except subprocess.CalledProcessError as error:
        if error.returncode == 1:
            return False
        raise
    return True


def _tree_covered_by_base(root, oid, head, head_covered, base):
    """Return True when tree ``oid`` is already covered by ``base``'s object graph.

    Avoids walking the entire history of ``base`` in the two dominant cases:
    the tree is already covered by ``base^{tree}``, or it was introduced in
    ``base..head`` (so it cannot be covered by ``base``). Falls back to the
    full ``base`` walk only for standalone trees outside both sets.
    """
    if not git(root, 'rev-list', '--objects', '--no-object-names',
               oid, '^' + base + '^{tree}').strip():
        return True
    if not head_covered:
        delta = git(root, 'rev-list', '--objects', '--no-object-names',
                    head, '^' + base).splitlines()
        if oid.encode('ascii') in delta:
            return False
    covered = git(root, 'rev-list', '--objects', '--no-object-names', base).splitlines()
    return oid.encode('ascii') in covered


def capture_auto_merge(root, archive, base, admin=None):
    # The archive helper passes the admin directory it resolved in this invocation.
    oid = auto_merge(root, Path(admin) if admin else None)
    if oid is None:
        return
    head = git(root, 'rev-parse', 'HEAD').strip().decode('ascii')
    head_covered = _is_ancestor(root, head, base)
    # Reuse the single bundle and exclude only objects durably covered by base.
    roots = []
    if not head_covered:
        roots.append(head)
    if not _tree_covered_by_base(root, oid, head, head_covered, base):
        roots.append(oid)
    if roots:
        capture_bundle(root, archive, roots, base)
    (archive / 'auto-merge-v1.json').write_text(
        json.dumps({'schema': 1, 'tree': oid}) + '\n', encoding='ascii')


def verify_auto_merge(root, archive, manifest):
    oid = manifest.get('source_fingerprint', {}).get('auto_merge')
    path = archive / 'auto-merge-v1.json'
    if oid is None:
        if path.exists():
            raise ValueError('git_admin:unexpected_AUTO_MERGE_artifact')
        return None
    auto_merge_oid(oid.encode('ascii'))
    if json.loads(path.read_text(encoding='ascii')) != {'schema': 1, 'tree': oid}:
        raise ValueError('git_admin:AUTO_MERGE_metadata_mismatch')
    # rev-list traverses trees; batch-check additionally proves every blob exists.
    try:
        closure = git(root, 'rev-list', '--objects', '--no-object-names', oid)
    except subprocess.SubprocessError:
        # Keep the exact missing/not-tree diagnostics for an unreadable root.
        validate_auto_merge(root, oid)
        raise
    checked = git(root, 'cat-file', '--batch-check', data=closure)
    lines = checked.splitlines()
    if len(lines) != len(closure.splitlines()) or any(line.endswith(b' missing') for line in lines):
        raise ValueError('git_admin:missing_AUTO_MERGE_object')
    # The batch already reports the root's type: no separate `cat-file -t` (GH#39560).
    if not any(line.split(b' ')[:2] == [oid.encode('ascii'), b'tree'] for line in lines):
        raise ValueError('git_admin:AUTO_MERGE_not_tree')
    return oid


def restore_auto_merge(root, archive, preserved=False):
    manifest = json.loads((archive / 'manifest.json').read_text(encoding='utf-8'))
    if manifest.get('source_fingerprint', {}).get('auto_merge') is None:
        return
    # preserved: this restore's preparation already imported the same bundle
    # into this new target; verify_auto_merge still proves the whole closure.
    # Otherwise reuse the admin dir fetch_preservation resolved (None only without a bundle).
    admin = None if preserved else fetch_preservation(root, archive)
    oid = verify_auto_merge(root, archive, manifest)
    if admin is None:
        admin = Path(os.fsdecode(git(root, 'rev-parse', '--absolute-git-dir').rstrip(b'\n')))
    (admin / 'AUTO_MERGE').write_text(oid + '\n', encoding='ascii')
