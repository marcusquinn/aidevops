#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Fingerprint supported recovery contents; refuse states not preserved by archives.

This is read-only evidence, not permission to remove a worktree. Callers must
still establish ownership/quiescence and compare again immediately before removal.
Sampling is not atomic: cooperating-writer exclusion must cover verification and
removal; fingerprints do not fence arbitrary same-user writers.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
from worktree_recovery_timing import timed

from worktree_archive_filesystem import fingerprint, supported_directories
from worktree_archive_fingerprint import git_snapshot as git_snapshot
from worktree_archive_untracked import (
    verify_untracked_payload as verify_untracked_payload,
)
from worktree_archive_administration import (
    ADMIN_FILES, administration, git, load_administration,
)
from worktree_archive_state import inventories, skip_worktree_paths, supported_state
from worktree_archive_state import capture_merge, restore_merge
from worktree_archive_index import (
    archive_policies as archive_policies, git_index_state as git_index_state,
)
from worktree_archive_objects import (
    administration_roots, bundle_roots, capture_auto_merge, dependency_commit,
    base_graph_missing, require_independent_base_receiver, verify_imported_base,
    verify_auto_merge as verify_auto_merge,
    verify_git_objects as verify_git_objects,
)
from worktree_archive_auto_merge import restore_auto_merge as restore_auto_merge
from worktree_archive_git import (
    base_import_timeout,
    MISSING_PROMISOR_BASE, authorized_base_source, base_import_failure, base_upload_pack,
    capture_bundle as capture_bundle, fetch_preservation as fetch_preservation,
)


# Index by bool(imported): nothing is written unless the bundle was imported.
PRESERVATION_REPORT = ('', 'aidevops-archive-preservation-imported\n')


def report_preservation_import(imported):
    """Tell the restore shell that preparation imported this archive's bundle.

    The shell passes `--preserved` only to later steps of the same restore into
    the same new target, so they skip a repeat `bundle verify` + import of
    identical objects (GH#39560). Their own object-closure checks still run.
    """
    sys.stdout.write(PRESERVATION_REPORT[bool(imported)])


def preserved_option(extra):
    """Only the exact `--preserved` tail skips the repeat import; anything else keeps it."""
    return extra == ['--preserved']


def administration_digest(state):
    # Keep fingerprints small enough for the existing shell/argv interface even
    # when a repository's raw index or reflog is many megabytes.
    payload = json.dumps(state, sort_keys=True, separators=(',', ':')).encode('ascii')
    return hashlib.sha256(payload).hexdigest()


def capture_administration(root, archive, include_ignored, base=''):
    supported_state(root, True, include_ignored)
    inventories(root)
    state = administration(root)
    roots = set(bundle_roots(root, state))
    if base:
        if not re.fullmatch(r'(?:[0-9a-f]{40}|[0-9a-f]{64})', base):
            raise ValueError('git_admin:invalid_base')
        covered = git(root, 'rev-list', '--objects', '--no-object-names', base)
        roots.difference_update(oid.decode('ascii') for oid in covered.splitlines())
    if roots:
        capture_bundle(root, archive, sorted(roots), base)
    (archive / 'git-admin.json').write_text(json.dumps(state, sort_keys=True) + '\n', encoding='ascii')


@timed("base-import")
def seed_base(root, manifest):
    """Import only the recorded dependency graph, never unrelated source objects.

    The dependency is the exact base, or the published head when the archive
    omitted its bundle because the commits were already on a remote (GH#36607).
    A missing published head uses the same explicitly authorized origin fetch
    as a missing promisor base; there is no implicit network access.
    """
    base = dependency_commit(manifest)
    common = Path(manifest.get('source_git_common_dir', ''))
    if not re.fullmatch(r'(?:[0-9a-f]{40}|[0-9a-f]{64})', base):
        raise ValueError('git_admin:invalid_base')
    if not common.is_absolute() or not common.is_dir():
        raise ValueError('git_admin:base_repository_unavailable')
    deadline = time.monotonic() + base_import_timeout()

    def bounded_git(repository, *args):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise subprocess.TimeoutExpired('base-import', base_import_timeout())
        return git(repository, *args, timeout=remaining)

    try:
        require_independent_base_receiver(root, common, bounded_git)
        if base_graph_missing(common, base, bounded_git):
            # No shared-source lazy fetch, even for sealed partial clones. The
            # receiver is new operation-owned scratch, never the shared store.
            try:
                source, protocol = authorized_base_source(root, common, bounded_git)
            except (ValueError, subprocess.CalledProcessError):
                # This function also runs beneath the archive shell's inline
                # Python CLI: suppress exception chains containing Git argv.
                raise ValueError(MISSING_PROMISOR_BASE) from None
            bounded_git(root, '-c', 'protocol.allow=never', '-c', f'protocol.{protocol}.allow=always',
                        '-c', 'http.followRedirects=false', '-c', f'http.{source}.followRedirects=false',
                        'fetch', '--quiet', '--no-tags',
                        '--no-auto-maintenance', '--no-write-fetch-head', '--refetch',
                        '--upload-pack=' + base_upload_pack(), source, base)
        else:
            bounded_git(root, '-c', 'core.hooksPath=/dev/null', 'fetch', '--quiet', '--no-tags',
                        '--no-auto-maintenance', '--upload-pack=' + base_upload_pack(),
                        '--no-write-fetch-head', str(common), base)
        verify_imported_base(root, base, bounded_git)
        bounded_git(root, 'update-ref', 'refs/archive/base', base)
    except subprocess.CalledProcessError as error:
        raise ValueError(base_import_failure(error)) from None
    except subprocess.TimeoutExpired:
        raise ValueError('producer:base-import-timeout; local base import exceeded its time budget; '
                         'source and archive retained; retry when host load is lower or raise '
                         'AIDEVOPS_WORKTREE_BASE_IMPORT_TIMEOUT (seconds, max 1800)') from None


def prepare_incremental_restore(archive, target):
    """Return True only when the complete preservation bundle was imported."""
    manifest = json.loads((archive / 'manifest.json').read_text(encoding='utf-8'))
    target.mkdir(mode=0o755)
    object_format = 'sha256' if len(manifest['head_sha']) == 64 else 'sha1'
    git(target, 'init', '--quiet', f'--object-format={object_format}')
    if manifest.get('self_contained') is not True:
        seed_base(target, manifest)
    imported = False
    if (manifest.get('capture_policy') == 'git-only'
            and manifest.get('source_fingerprint', {}).get('auto_merge') is None):
        if (archive / 'commits.bundle').is_file():
            # HEAD only: later restore steps still import every preservation tip.
            git(target, 'fetch', '--quiet', '--no-write-fetch-head',
                str(archive / 'commits.bundle'), 'HEAD:refs/archive/head')
    else:
        imported = fetch_preservation(target, archive) is not None
    git(target, '-c', 'core.hooksPath=/dev/null', 'checkout', '--quiet', '--detach', manifest['head_sha'])
    return imported


def restore_administration(root, archive, preserved=False):
    state = load_administration(archive)
    # Clone fetches branch tips only. Import all preservation tips explicitly,
    # unless this restore's preparation already imported them into this target.
    # Reuse the directory fetch_preservation just resolved; nothing between the two moves it.
    admin = None if preserved else fetch_preservation(root, archive)
    if admin is None:
        admin = Path(os.fsdecode(git(root, "rev-parse", "--absolute-git-dir").rstrip(b"\n")))
    head = bytes.fromhex(state["files"]["HEAD"])
    updates = []
    if head.startswith(b"ref: "):
        branch = os.fsdecode(head[5:].strip())
        if not branch.startswith("refs/heads/"):
            raise ValueError("git_admin:unsupported_head")
        # update-ref resolves HEAD itself: no separate rev-parse spawn (GH#39560).
        updates.append((branch, "HEAD"))
    # load_administration admits only private-prefix refs, so none repeats the
    # refs/heads/ branch. One NUL-delimited transaction writes them all (GH#39560).
    updates.extend(state["refs"].items())
    if updates:
        git(root, "update-ref", "--stdin", "-z",
            data=b"".join(b"update " + os.fsencode(name) + b"\0" + value.encode("ascii") + b"\0\0"
                          for name, value in updates))
    for name in ADMIN_FILES - state['files'].keys():
        (admin / name).unlink(missing_ok=True)
    for name, value in state["files"].items():
        if name == "codex-archive.config":
            continue  # Preserve source identity as evidence, never bind it to a restore.
        target = admin / name
        # Newly reconstructed metadata directories may contain private state.
        target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        target.write_bytes(bytes.fromhex(value))
    if "config.worktree" in state["files"]:
        git(root, "config", "--file", str(admin / "config"), "extensions.worktreeConfig", "true")


def verify_administration(archive, scratch, manifest):
    """Prove every admin/index object is available without the source database.

    Only verify_object_graph calls this, after it bundle-verified the bare scratch.
    """
    state = load_administration(archive)
    if administration_digest(state) != manifest.get('source_fingerprint', {}).get('git_admin'):
        raise ValueError('git_admin:fingerprint_mismatch')
    fetch_preservation(scratch, archive, verified_scratch=True)
    git(scratch, 'update-ref', 'HEAD', manifest['head_sha'])
    (scratch / 'index').write_bytes(bytes.fromhex(state['files']['index']))
    roots = administration_roots(scratch, state)
    checked = git(scratch, 'cat-file', '--batch-check', data=('\n'.join(roots) + '\n').encode('ascii'))
    if len(checked.splitlines()) != len(roots) or any(line.endswith(b' missing') for line in checked.splitlines()):
        raise ValueError('git_admin:missing_object')


def snapshot(path, preserve_git_admin=False, include_ignored=False, git_only=False):
    if git_only:
        return git_snapshot(path)
    root = Path(path).resolve(strict=True)
    supported_state(root, preserve_git_admin, include_ignored)
    index, paths = inventories(root, include_ignored)
    supported_directories(root)
    head = git(root, "rev-parse", "--verify", "HEAD").strip().decode("ascii")
    skipped = skip_worktree_paths(root) if preserve_git_admin else set()
    contents = [[os.fsdecode(raw), fingerprint(root, raw)] for raw in paths if raw not in skipped]
    values = [head, index.hex(), contents]
    if preserve_git_admin:
        values.append(administration(root))
    payload = json.dumps(values, ensure_ascii=True, separators=(",", ":")).encode("ascii")
    # Git/index mutations during sampling are not a valid stable snapshot.
    if inventories(root, include_ignored) != (index, paths) or git(root, "rev-parse", "--verify", "HEAD").strip().decode("ascii") != head:
        raise ValueError("Git state changed while fingerprinting")
    supported_state(root, preserve_git_admin, include_ignored)
    working_bytes = sum(value[2] for _, value in contents if value[0] == "file")
    return {"schema": 1, "head": head, "files": len(paths), "bytes": working_bytes,
            "sha256": hashlib.sha256(payload).hexdigest()}


def main(argv):
    command = argv[0] if argv else ''
    handlers = {
        'auto-merge-capture': ((4, 5), lambda: capture_auto_merge(Path(argv[1]), Path(argv[2]).resolve(), *argv[3:])),
        'merge-capture': ((3,), lambda: capture_merge(Path(argv[1]), Path(argv[2]).resolve())),
        'merge-restore': ((3, 4), lambda: restore_merge(Path(argv[1]), Path(argv[2]).resolve(),
                                                        preserved_option(argv[3:]))),
        'auto-merge-restore': ((3, 4), lambda: restore_auto_merge(Path(argv[1]), Path(argv[2]).resolve(),
                                                                  preserved_option(argv[3:]))),
        'admin-capture': ((4, 5), lambda: capture_administration(Path(argv[1]), Path(argv[2]).resolve(), argv[3] == '1', *argv[4:])),
        'admin-prepare-restore': ((3,), lambda: report_preservation_import(
            prepare_incremental_restore(Path(argv[1]).resolve(), Path(argv[2]).resolve()))),
        'admin-restore': ((3, 4), lambda: restore_administration(Path(argv[1]), Path(argv[2]).resolve(),
                                                                 preserved_option(argv[3:]))),
        'admin-verify': ((2,), lambda: load_administration(Path(argv[1]))),
    }
    lengths, handler = handlers.get(command, ((), None))
    if len(argv) in lengths:
        handler()
        return 0
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--preserve-git-admin", action="store_true")
    parser.add_argument("--include-ignored", action="store_true")
    parser.add_argument("--git-only", action="store_true")
    parser.add_argument("worktree")
    args = parser.parse_args(argv)
    if args.git_only and (args.preserve_git_admin or args.include_ignored):
        parser.error("--git-only cannot expand the WIP capture policy")
    value = snapshot(
        args.worktree, args.preserve_git_admin, args.include_ignored, args.git_only,
    )
    print(json.dumps(value, sort_keys=True))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        reason = str(error) if isinstance(error, ValueError) else "source evidence unavailable"
        print(f"archive-snapshot: {reason}", file=sys.stderr)
        sys.exit(1)
