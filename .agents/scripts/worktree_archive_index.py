#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Validate that a Git index and worktree can be represented by two patches."""

import hashlib
import os
from pathlib import Path
import re

from worktree_archive_administration import administration, auto_merge_oid, git
from worktree_archive_filesystem import supported_git_metadata
from worktree_archive_state import intent_to_add_differs, require_no_git_filters, supported_history, tagged_index

SHARED_INDEX = re.compile(rb'/.*/sharedindex\.(?:[0-9a-f]{40}|[0-9a-f]{64})')
OBJECT_ID = re.compile(rb'(?:[0-9a-f]{40}|[0-9a-f]{64})')


def archive_policies(manifest):
    """Validate policy declarations for explicit verification, not capture."""
    if not isinstance(manifest.get('include_ignored', False), bool):
        raise SystemExit('invalid ignored capture policy')
    capture_policy = manifest.get('capture_policy')
    if capture_policy not in (None, 'git-only'):
        raise SystemExit('unknown capture policy')
    if capture_policy == 'git-only' and (manifest.get('include_ignored') or manifest.get('git_admin_policy')):
        raise SystemExit('inconsistent Git-only policy')
    if capture_policy == 'git-only' and manifest.get('source_fingerprint', {}).get('schema') not in (2, 3, 4):
        raise SystemExit('unsupported Git changes fingerprint')
    merge = manifest.get('merge_policy')
    schema = manifest.get('source_fingerprint', {}).get('schema')
    if merge is not None or schema == 4:
        expected = (merge == 'structured-v1', capture_policy == 'git-only', schema == 4,
                    manifest.get('self_contained') is True)
        if not all(expected):
            raise SystemExit('invalid required merge policy')
    policy = manifest.get('git_admin_policy')
    if policy is not None and (policy != 'preserve-v1' or not isinstance(manifest.get('self_contained'), bool)):
        raise SystemExit('invalid Git administration policy')
    return capture_policy, policy


def index_dirs(root):
    """Resolve (admin, common, index.lock, split-index probe, HEAD) in one spawn for one capture pass."""
    # --absolute-git-dir is absolute before the --path-format switch.
    # --shared-index-path prints nothing outside split-index mode; --verify
    # prints its single revision after every option (GH#39560), so HEAD is last.
    lines = git(root, 'rev-parse', '--absolute-git-dir', '--path-format=absolute', '--git-common-dir',
                '--git-path', 'index.lock', '--shared-index-path',
                '--verify', 'HEAD').rstrip(b'\n').split(b'\n')
    head = lines.pop() if lines and OBJECT_ID.fullmatch(lines[-1]) else None
    # A newline inside a path must not shift fields: an optional fourth line is
    # accepted only as a shared index file, never as a displaced index.lock path.
    if head is None or len(lines) not in (3, 4) or (len(lines) == 4 and not SHARED_INDEX.fullmatch(lines[3])):
        raise ValueError('unexpected Git directory resolution')
    admin_raw, common_raw, lock = (os.fsdecode(line) for line in lines[:3])
    return Path(admin_raw), Path(common_raw), lock, b''.join(lines[3:]), head.decode('ascii')


def sparse_skip_worktree(root, admin, skipped):
    """GH#42281: accept `S` entries only for a real sparse checkout they came from.

    Excluded paths must be absent (nothing unrepresented on disk) and carry no
    staged change, because patches cannot describe either.
    """
    from worktree_archive_sparse import require_sparse_state
    try:
        require_sparse_state(root, admin)
    except ValueError as error:
        raise ValueError(f"index has skip-worktree/assume-unchanged entries outside sparse-checkout ({error})") from None
    if any(os.path.lexists(root / os.fsdecode(path)) for path in skipped):
        raise ValueError("git_admin:skip_worktree_present")
    staged = set(filter(None, git(root, "diff", "--cached", "--name-only", "-z", "--no-renames").split(b"\0")))
    if staged.intersection(skipped):
        raise ValueError("git_admin:staged_skip_worktree")


def _validate_index_entries(root, admin, common, entries):
    """Partition and validate tracked index modes, gitlinks, metadata, and filters."""
    gitlinks = []
    regular_paths = []
    all_paths = []
    for metadata, entry_path in entries:
        mode, oid, stage = metadata.split()
        if stage != b"0":
            raise ValueError("unmerged index cannot be represented by two patches")
        if mode == b"160000":
            gitlinks.append((entry_path, oid))
        elif mode in (b"100644", b"100755", b"120000"):
            regular_paths.append(entry_path)
        else:
            raise ValueError("submodules or unmerged entries require separate preservation")
        all_paths.append(entry_path)
    allow_modules = False
    if gitlinks:
        # GH#43957: accept gitlinks only after proving nothing unrepresented
        # lives on disk or under `<admin>/modules`.
        from worktree_archive_submodules import validate_submodules
        allow_modules = validate_submodules(root, admin, common, gitlinks)
    supported_git_metadata(root, regular_paths)
    return allow_modules, all_paths


def git_index_state(path, head=None, dirs=None):
    root = Path(path).resolve(strict=True)
    # A caller may pass directories it resolved moments earlier in the same pass;
    # the same spawn resolved this pass's HEAD.
    admin, common, lock, shared_index, pass_head = dirs if dirs is not None else index_dirs(root)
    if os.path.lexists(lock):
        raise ValueError('git_admin:index_locked:index.lock')
    # Without an index Git would report the whole tree as staged deletions
    # and the checkout as untracked. An empty tree needs no index.
    if not shared_index and not (admin / 'index').exists():
        if int(git(root, 'cat-file', '-s', pass_head + '^{tree}')):
            raise ValueError('git_admin:missing_index')
    from worktree_archive_state import merge_pending, merge_state
    if merge_pending(root, admin=admin):
        state = merge_state(root, admin, common, head=pass_head)
        return {'head': state['head'], 'merge': state}
    # One read yields both the --stage bytes (digest below) and the -v flags.
    tags, index = tagged_index(root)
    entries = [entry.split(b"\t", 1) for entry in index.split(b"\0") if entry]
    allow_modules, all_paths = _validate_index_entries(root, admin, common, entries)
    if any(tag.islower() for tag in tags):
        raise ValueError("index has skip-worktree/assume-unchanged entries")
    skipped = [path for tag, (_, path) in zip(tags, entries) if tag == b"S"]
    if skipped:
        sparse_skip_worktree(root, admin, skipped)
    # Index-only metadata reads, not a working-tree scan or restore verification.
    if intent_to_add_differs(root, index):
        raise ValueError("intent-to-add index entries cannot be represented by two patches")
    # Git-only preserves current HEAD, not abandoned reflog/previous-HEAD history.
    # Unknown administration, unique drafts and interrupted operations still need
    # preservation. Structured merges returned above preserve required ORIG_HEAD.
    state = administration(root, dirs=(admin, common, shared_index), allow_modules=allow_modules)
    if state['files'].get('config.worktree'):
        # GH#36883: only known runtime-local keys are preserved (as bytes, never
        # restored); unknown, mixed or comment-only configuration is refused.
        from worktree_archive_runtime_config import classify
        classify(root, admin)
    if 'codex-archive.config' in state['files']:
        # GH#43525: only codex.archiveid is preserved (as bytes, never
        # restored); empty, unknown, mixed or comment-only files are refused.
        from worktree_archive_codex_identity import classify as classify_codex_identity
        classify_codex_identity(root, admin)
    if (admin / 'SQUASH_MSG').exists():
        raise ValueError('uncommitted squash draft requires separate preservation')
    # administration() listed the same private prefixes in this pass.
    supported_history(root, admin, require_reachable_history=False, private_refs=list(state['refs']))
    # Retain the Git-filter/LFS preservation guard; git_snapshot lists untracked files itself.
    require_no_git_filters(root, all_paths)
    result = {"head": head or pass_head,
              "index": hashlib.sha256(index).hexdigest(), "files": len(entries)}
    if "AUTO_MERGE" in state["files"]:
        # administration() proved this exact OID is a tree in this pass.
        result["auto_merge_validated"] = auto_merge_oid(bytes.fromhex(state["files"]["AUTO_MERGE"]))
    return result
