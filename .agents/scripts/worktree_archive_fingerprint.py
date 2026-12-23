#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Fingerprint Git-only archive contents without restoring or changing them."""

import hashlib
import json
import os
import re
import subprocess
import tempfile
from pathlib import Path

from worktree_archive_git import git
from worktree_archive_index import git_index_state, index_dirs
from worktree_archive_state import auto_merge, merge_digest
from worktree_archive_untracked import untracked_contents


_EPHEMERAL_DIRS = frozenset({"node_modules", ".reclaim-trash", ".cache", ".turbo", ".next"})


def default_gitignore(root):
    """Resolve the fallback once. A missing entry is not an unreadable blob."""
    if os.path.lexists(root / ".gitignore"):
        return None
    refs = ("refs/remotes/origin/HEAD", "refs/remotes/origin/main",
            "refs/remotes/origin/master", "refs/heads/main", "refs/heads/master")
    available = git(root, "for-each-ref", "--format=%(refname)", *refs).splitlines()
    for ref in refs:
        if ref.encode() not in available:
            continue
        entry = git(root, "ls-tree", ref, "--", ".gitignore")
        if entry.startswith(b"100"):
            return entry.split()[2].decode("ascii")
        # Never borrow deletion policy from another branch when the
        # identified default branch itself has no regular .gitignore.
        break
    return None


def _standard_ignored(root, paths):
    """Keep normal excludes independent of negations in the fallback and vice versa."""
    if not paths:
        return set()
    # Prefix relative paths: check-ignore interprets a leading colon as
    # pathspec magic, but does not support --literal-pathspecs.
    data = b"".join(b"./" + name + b"\0" for name in paths)
    try:
        ignored = git(root, "check-ignore", "-z", "--stdin", data=data)
    except subprocess.CalledProcessError as error:
        if error.returncode == 1:  # no paths ignored
            return set()
        raise
    return {name.removeprefix(b"./") for name in ignored.split(b"\0") if name}


def untracked_paths(root, blob, *, include_ignored=False):
    """Use Git's own rules, preserving standard excludes and raw path bytes."""
    args = ("ls-files", "--others", "-z")
    if include_ignored:
        listing = git(root, *args)
    elif blob is None:
        listing = git(root, *args, "--exclude-standard")
    else:
        if not re.fullmatch(r"[0-9a-f]{40}(?:[0-9a-f]{24})?", blob):
            raise ValueError("git_admin:invalid_gitignore_blob")
        with tempfile.TemporaryDirectory(prefix="aidevops-ignore-") as directory:
            rules = Path(directory) / "exclude"
            rules.write_bytes(git(root, "cat-file", "blob", blob))
            # Prune ignored dependencies before checking the remaining paths.
            # A single combined list lets a nested !rule re-include secrets.
            listing = git(root, *args, f"--exclude-from={rules}")
        paths = set(filter(None, listing.split(b"\0")))
        return sorted(paths - _standard_ignored(root, paths))
    return sorted(filter(None, listing.split(b"\0")))


def _snapshot_paths(root, result):
    try:
        blob = default_gitignore(root)
        if blob is not None:
            result["default_gitignore_blob"] = blob
        return untracked_paths(root, blob)
    except (subprocess.SubprocessError, OSError) as error:
        raise ValueError("git_admin:untracked_inventory_unavailable") from error


def _limit_cause(paths, fallback):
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
    if fallback:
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
            paths = _snapshot_paths(root, result)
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
        paths = _snapshot_paths(root, result)
        size = sum((root / os.fsdecode(raw)).lstat().st_size for raw in paths)
        if (len(paths) > int(os.environ.get("AIDEVOPS_WORKTREE_ARCHIVE_MAX_UNTRACKED_FILES", "10000"))
                or size > int(os.environ.get("AIDEVOPS_WORKTREE_ARCHIVE_MAX_UNTRACKED_BYTES", "1073741824"))):
            cause = _limit_cause(paths, "default_gitignore_blob" in result)
            raise ValueError("untracked payload exceeds configured limit" + cause)
        contents = untracked_contents(root, paths)
        result.update(schema=3, untracked_files=len(paths), bytes=result["bytes"] + size,
                      untracked_symlink_modes=True,
                      untracked_sha256=hashlib.sha256(json.dumps(contents, ensure_ascii=True).encode("ascii")).hexdigest())
    return result


if __name__ == "__main__":
    # Lifecycle runs archive helpers in an isolated interpreter. Hand off
    # literal names through a private file, never a decoded argv or stdout.
    import sys

    source, ignore_blob, inventory = sys.argv[1:]
    with Path(inventory).open("xb") as output:
        for name in untracked_paths(Path(source), ignore_blob):
            output.write(name + b"\0")
