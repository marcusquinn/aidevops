#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Fingerprint Git-only archive contents without restoring or changing them."""

import hashlib
import json
import os
import subprocess
from pathlib import Path

from worktree_archive_git import git
from worktree_archive_index import git_index_state, index_dirs
from worktree_archive_state import auto_merge, merge_digest
from worktree_archive_untracked import untracked_contents


_EPHEMERAL_DIRS = frozenset({"node_modules", ".reclaim-trash", ".cache", ".turbo", ".next"})
_DEFAULT_REFS = ("origin/HEAD", "origin/main", "origin/master", "main", "master")


def _default_gitignore(root):
    """The default branch's root .gitignore bytes, or None when no ref has one."""
    for ref in _DEFAULT_REFS:
        try:
            return git(root, "cat-file", "blob", ref + ":.gitignore")
        except (subprocess.SubprocessError, OSError, ValueError):
            continue
    return None


def _default_branch_has_gitignore(root):
    return _default_gitignore(root) is not None


def _ignored_ephemeral_dirs(root):
    """Ephemeral dir names the default branch's root .gitignore ignores at any depth.

    GH#43583: only the plain forms `name`, `name/`, `**/name` and `**/name/` count,
    and any negation line mentioning a name drops it. Anchored, wildcard or other
    patterns never widen what retirement may leave out of the WIP ref.
    """
    data = _default_gitignore(root)
    if data is None:
        return frozenset()
    lines = [line.rstrip() for line in data.decode("utf-8", "replace").splitlines()]
    accepted = {name for name in _EPHEMERAL_DIRS for line in lines
                if line in (name, name + "/", "**/" + name, "**/" + name + "/")}
    negated = {name for name in accepted for line in lines if "!" in line and name in line}
    return frozenset(accepted - negated)


def _over_limit(count, size):
    return (count > int(os.environ.get("AIDEVOPS_WORKTREE_ARCHIVE_MAX_UNTRACKED_FILES", "10000"))
            or size > int(os.environ.get("AIDEVOPS_WORKTREE_ARCHIVE_MAX_UNTRACKED_BYTES", "1073741824")))


def _untracked_within_limits(root, paths):
    """Return (paths, bytes, excluded dir names) within the untracked limits, or raise.

    GH#43583: a `:missing-gitignore` explosion may leave out untracked paths below
    ephemeral dirs the default branch ignores, but only when everything else then
    fits the unchanged limits. Trees under the limit are described exactly as before.
    """
    sizes = [(root / os.fsdecode(raw)).lstat().st_size for raw in paths]
    if not _over_limit(len(paths), sum(sizes)):
        return paths, sum(sizes), ()
    cause = _limit_cause(root, paths)
    names = _ignored_ephemeral_dirs(root) if cause == ":missing-gitignore" else frozenset()
    kept, size, dropped = [], 0, set()
    for raw, length in zip(paths, sizes):
        hit = names.intersection(os.fsdecode(raw).split("/")[:-1])
        if hit:
            dropped.update(hit)
        else:
            kept.append(raw)
            size += length
    if dropped and not _over_limit(len(kept), size):
        return kept, size, tuple(sorted(dropped))
    raise ValueError("untracked payload exceeds configured limit" + cause)


def _limit_cause(root, paths):
    """Return ':missing-gitignore' when the limit is a missing-.gitignore explosion.

    Triggers when most untracked paths sit under well-known ephemeral dirs, or
    the root .gitignore is absent while the default branch has one. Only a fixed
    token is emitted: never filenames or prefixes.
    """
    if not paths:
        return ""
    ephemeral = sum(1 for raw in paths if _EPHEMERAL_DIRS.intersection(os.fsdecode(raw).split("/")[:-1]))
    if ephemeral * 2 > len(paths):
        return ":missing-gitignore"
    if not (root / ".gitignore").exists() and _default_branch_has_gitignore(root):
        return ":missing-gitignore"
    return ""


def git_snapshot(path, patches=None, metadata=None, include_untracked=True):
    """Describe Git changes and ordinary untracked files, excluding Git-ignored files.

    Capture passes its already-written patches, so describing the archive does
    not repeat diffs or verify restoration. Comparison is a separate operation.
    """
    root = Path(path).resolve(strict=True)
    # The legacy admission record is preserved only by preserve-v1's git-admin.json.
    # Guard this policy boundary even with cached metadata or a structured merge;
    # git_index_state is also used independently of the archive capture policy.
    # The profile publication record is deliberately excluded: profile-readme
    # recovery retires completed publication worktrees through Git-only capture.
    # One spawn resolves admin, common, lock and shared-index paths; git_index_state reuses them
    # within this snapshot pass (no result is cached across passes).
    dirs = index_dirs(root)
    admin = dirs[0]
    for name in ('aidevops/js-admission.json',):
        if os.path.lexists(admin / name):
            raise ValueError(f'git_admin:requires_preservation:{name}')
    # Only metadata read in this pass may vouch for AUTO_MERGE; caller-supplied
    # metadata never skips validation.
    validated = None
    if metadata is None:
        metadata = git_index_state(root, dirs=dirs)
        validated = metadata.get('auto_merge_validated')
    if 'merge' in metadata:
        if os.path.lexists(admin / "codex-archive.config"):
            raise ValueError("git_admin:requires_preservation:codex-archive.config")
        state = metadata['merge']
        result = {'schema': 4, 'policy': 'git-only', 'head': state['head'],
                  'files': len(state['working']), 'bytes': sum(len(value[1]) // 2 for value in state['working'].values() if value),
                  'merge_sha256': merge_digest(state)}
        if include_untracked:
            paths = sorted(filter(None, git(root, 'ls-files', '--others', '--exclude-standard', '-z').split(b'\0')))
            contents = untracked_contents(root, paths)
            result.update(untracked_files=len(paths), untracked_symlink_modes=True,
                          untracked_sha256=hashlib.sha256(json.dumps(contents, ensure_ascii=True).encode('ascii')).hexdigest())
        return result
    # Scratch verification must not inherit source-local rename/order settings.
    from worktree_archive_deletions import OPTIONS as options

    staged = (patches / "staged.patch").read_bytes() if patches else git(root, "diff", "--cached", *options)
    unstaged = (patches / "diff.patch").read_bytes() if patches else git(root, "diff", *options)
    head = metadata["head"]
    values = [head, metadata["index"],
              hashlib.sha256(staged).hexdigest(), hashlib.sha256(unstaged).hexdigest()]
    result = {"schema": 2, "policy": "git-only", "head": head, "files": metadata["files"],
               "bytes": len(staged) + len(unstaged),
               "sha256": hashlib.sha256(json.dumps(values).encode("ascii")).hexdigest()}
    oid = auto_merge(root, admin, validated)
    if oid is not None:
        result['auto_merge'] = oid
    # GH#36883: bind preserved runtime-local config so source-matches blocks
    # retirement when it appears, changes or disappears after capture.
    from worktree_archive_runtime_config import fingerprint_fields
    result.update(fingerprint_fields(root, admin))
    # GH#43525: bind preserved Codex archive identity so source-matches blocks
    # retirement when it appears, changes or disappears after capture.
    from worktree_archive_codex_identity import fingerprint_fields as identity_fields
    result.update(identity_fields(root, admin))
    if include_untracked:
        paths = sorted(filter(None, git(root, "ls-files", "--others", "--exclude-standard", "-z").split(b"\0")))
        paths, size, excluded = _untracked_within_limits(root, paths)
        contents = untracked_contents(root, paths)
        result.update(schema=3, untracked_files=len(paths), bytes=result["bytes"] + size,
                      untracked_symlink_modes=True,
                      untracked_sha256=hashlib.sha256(json.dumps(contents, ensure_ascii=True).encode("ascii")).hexdigest())
        if excluded:
            # WIP capture leaves exactly these dirs' untracked files out (GH#43583).
            result["excluded_untracked_dirs"] = list(excluded)
    return result
