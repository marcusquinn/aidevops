#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Validate and copy bounded dependency snapshots for the controller restore path.

No permission changes, ownership transfers or worker resumes occur here. The only
install is the bounded frozen pnpm reconciliation of a cloned hoisted tree (GH#41072).
Callers must hold their existing restore lock and own the destination.
"""

import argparse
import ctypes
import errno
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess  # nosec B404 -- bounded fixed pnpm reconciliation only, never a shell.
from subprocess import SubprocessError
import sys

from _worktree_dependency_identity import (Rejected, contained_path, identity, open_directory,
                                          repository_identity, trusted, workspace_identity)
from _worktree_dependency_snapshot import snapshot


def publish(stage, worktree, relative):
    """Atomic no-replace promotion using pinned directories; no BSD mv fallback."""
    stage, worktree = contained_path(stage), contained_path(worktree)
    validate_promotion_source(stage, worktree)
    libc = ctypes.CDLL(None, use_errno=True)
    name, flag = ("renameatx_np", 4) if sys.platform == "darwin" else ("renameat2", 1)
    rename = getattr(libc, name, None)
    if rename is None:
        raise Rejected("atomic-no-replace-unavailable")
    rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    with open_directory(stage.parent) as source, open_directory(worktree / relative) as destination:
        trusted(os.fstat(source))
        trusted(os.fstat(destination))
        if rename(source, b"node_modules", destination, b"node_modules", flag) != 0:
            raise Rejected("atomic-promotion-refused")


def validate_promotion_source(stage, worktree):
    if (stage.name != "node_modules" or stage.parent.parent != worktree
            or not stage.parent.name.startswith(".aidevops-deps-")):
        raise Rejected("invalid-promotion-source")
    trusted(stage.parent.stat())
    if stage.parent.stat().st_mode & 0o077:
        raise Rejected("non-private-stage")


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo")
    parser.add_argument("worktree")
    parser.add_argument("relative")
    parser.add_argument("--snapshot", help="Validate a private staged copy instead of the source")
    parser.add_argument("--copy-to", help="Copy with enforced limits into an empty private staging directory")
    parser.add_argument("--publish", help="Validate and atomically promote a private staged copy without replacement")
    parser.add_argument("--max-bytes", type=int, default=64 * 1024 * 1024)
    parser.add_argument("--max-entries", type=int, default=20000)
    parser.add_argument("--workspace-list", action="store_true", help="Validate root identity and list pnpm members")
    parser.add_argument("--hoisted-check", action="store_true", help="Print hoisted or isolated for a pnpm workspace (GH#41072)")
    parser.add_argument("--hoisted-stage", action="store_true", help="APFS-clone hoisted node_modules into private staging")
    parser.add_argument("--hoisted-publish", help="Atomically promote one staged hoisted clone without replacement")
    parser.add_argument("--hoisted-reconcile", type=int, metavar="SECONDS",
                        help="Run bounded pnpm install --frozen-lockfile in the worktree")
    return parser.parse_args()


def reconcile_hoisted(worktree, timeout, repo):
    """Bounded frozen pnpm reconciliation; kills the whole process group on timeout."""
    from _worktree_dependency_hoisted_clone import matching_store
    repo, worktree = repository_identity(repo, worktree)
    store = matching_store(repo, worktree, worktree / "node_modules")
    pnpm = shutil.which("pnpm")
    if pnpm is None or not 0 < timeout <= 3600:
        raise Rejected("hoisted-reconcile-failed")
    command = [pnpm, "install", "--frozen-lockfile", "--prefer-offline", "--ignore-scripts",
               "--store-dir", str(store)]
    proc = subprocess.Popen(  # nosec B603 -- resolved pnpm, fixed arguments, no shell.
        command, cwd=worktree, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL, start_new_session=True)
    try:
        code = proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.wait()
        raise Rejected("hoisted-reconcile-timeout") from None
    if code != 0:
        raise Rejected("hoisted-reconcile-failed")


def run_hoisted(args):
    """Hoisted directory-clone modes; imported lazily so other modes are unchanged."""
    from _worktree_dependency_hoisted_clone import stage_clones, workspace_is_hoisted
    if args.hoisted_check:
        return "hoisted" if workspace_is_hoisted(args.repo, args.worktree) else "isolated"
    if args.hoisted_reconcile:
        reconcile_hoisted(contained_path(args.worktree), args.hoisted_reconcile, args.repo)
        return "reconciled"
    if args.hoisted_publish:
        _, worktree = repository_identity(args.repo, args.worktree)
        publish(contained_path(args.hoisted_publish), worktree, Path(args.relative))
        return "published"
    worktree = contained_path(args.worktree)
    return "\n".join(f"{clone}\t{relative}" for clone, relative in stage_clones(args.repo, worktree))


def staging_root(args, modules):
    staging = args.snapshot or args.publish
    root = contained_path(staging) if staging else modules
    if staging and not root.is_relative_to(contained_path(args.worktree)):
        raise Rejected("foreign-staging-directory")
    return root


def copy_destination(args):
    if not args.copy_to:
        return None
    output = contained_path(args.copy_to)
    if (not output.is_relative_to(contained_path(args.worktree))
            or output.stat().st_mode & 0o077 or any(output.iterdir())):
        raise Rejected("invalid-private-staging")
    trusted(output.stat())
    return output


def run(args):
    if not 0 < args.max_bytes <= 64 * 1024 * 1024 or not 0 < args.max_entries <= 20000:
        raise Rejected("invalid-budget")
    if args.hoisted_check or args.hoisted_stage or args.hoisted_publish or args.hoisted_reconcile:
        return run_hoisted(args)
    if args.workspace_list:
        repo, worktree = repository_identity(args.repo, args.worktree)
        members, _ = workspace_identity(repo, worktree)
        return "\n".join(str(member) for member in members)
    modules, inventory = identity(args.repo, args.worktree, Path(args.relative))
    root = staging_root(args, modules)
    result = snapshot(root, args.max_bytes, args.max_entries, copy_destination(args), inventory)
    if args.publish:
        publish(root, Path(args.worktree), Path(args.relative))
    return result


def rejection_reason(error):
    """Return a fixed, path-free reason code; never exception text."""
    if isinstance(error, Rejected) and re.fullmatch(r"[a-z0-9-]{1,64}", str(error)):
        return str(error)
    if isinstance(error, SubprocessError):
        return "git-query-failed"
    if isinstance(error, OSError):
        return f"os-error-{errno.errorcode.get(error.errno, 'unknown')}"
    return "invalid-metadata"


def main():
    args = parse_args()
    try:
        print(run(args))
        return 0
    except (OSError, ValueError, RuntimeError, SubprocessError) as error:
        # Never copy raw paths, package contents or subprocess stderr into logs.
        print(f"dependency-provision-rejected reason={rejection_reason(error)}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
