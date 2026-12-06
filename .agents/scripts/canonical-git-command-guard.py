#!/usr/bin/env python3
"""Fail-closed policy for Git commands targeting a canonical worktree."""

from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import subprocess  # nosec B404 -- fixed resolved Git argv only, never a shell
import sys
from pathlib import Path
from typing import Optional

from canonical_git_policy import BLOCK_EXIT, classify_git_argv, real_git
from canonical_shell_parser import git_invocations


SCRIPT_DIR = Path(__file__).resolve().parent


def _recovery_helper_command() -> str:
    helper = SCRIPT_DIR / "canonical-recovery-helper.sh"
    return shlex.quote(str(helper))


def _parse_invocations(
    command: str, cwd: str
) -> tuple[list[tuple[list[str], str]], Optional[tuple[bool, str]]]:
    try:
        return git_invocations(command, cwd), None
    except PermissionError:
        return [], (
            False,
            "Git repository environment override is not permitted in guarded shell commands",
        )
    except ValueError:
        if "git" in command:
            return [], (False, "unable to parse command containing Git")
        return [], (True, "no Git invocation")


def _first_blocked_invocation(
    invocations: list[tuple[list[str], str]], cwd: str, real_git_path: str
) -> Optional[tuple[bool, str]]:
    for argv, invocation_cwd in invocations:
        if invocation_cwd != cwd and (
            invocation_cwd.startswith("~") or re.search(r"[$`*?\[\]{}]", invocation_cwd)
        ):
            return False, "unresolved shell syntax in Git repository target"
        allowed, reason = classify_git_argv(
            argv, invocation_cwd, real_git_path, check_unresolved=True
        )
        if not allowed:
            return False, reason
    return None


def classify_command(command: str, cwd: str, real_git: str) -> tuple[bool, str]:
    if re.search(r"(?:^|\s)GIT_(?:DIR|WORK_TREE|COMMON_DIR)=", command):
        return (
            False,
            "Git repository environment override is not permitted in guarded shell commands",
        )
    invocations, parse_result = _parse_invocations(command, cwd)
    if parse_result is not None:
        return parse_result
    if (
        not invocations
        and "git" in command
        and re.search(r"(?:^|[\s'\"])(?:/\S*/)?git\s+", command)
    ):
        return False, "unclassified nested Git invocation"
    blocked = _first_blocked_invocation(invocations, cwd, real_git)
    return blocked or (True, "no prohibited canonical Git mutation")


def main() -> int:
    # Everything after the first `--` is the Git argv, passed verbatim.
    raw = sys.argv[1:]
    positional_argv: Optional[list[str]] = None
    if "--" in raw:
        split_at = raw.index("--")
        positional_argv = raw[split_at + 1 :]
        raw = raw[:split_at]
    parser = argparse.ArgumentParser()
    parser.add_argument("--cwd", default=None)
    parser.add_argument("--command", default="")
    parser.add_argument("--argv-json", default="")
    parser.add_argument("--real-git", default="")
    args = parser.parse_args(raw)
    if args.cwd is None:
        # os.getcwd() raises when the working directory was deleted; fall back
        # to the shell's PWD so absolute `git -C <path>` calls still classify.
        try:
            args.cwd = os.getcwd()
        except FileNotFoundError:
            args.cwd = os.environ.get("PWD", "")
    try:
        real_git_path = real_git(args.real_git)
    except RuntimeError as error:
        print(str(error), file=sys.stderr)
        return BLOCK_EXIT
    if positional_argv is not None:
        allowed, reason = classify_git_argv(positional_argv, args.cwd, real_git_path)
    elif args.argv_json:
        try:
            git_argv = json.loads(args.argv_json)
        except json.JSONDecodeError:
            print("BLOCKED: invalid Git argv", file=sys.stderr)
            return BLOCK_EXIT
        allowed, reason = classify_git_argv(git_argv, args.cwd, real_git_path)
    else:
        allowed, reason = classify_command(args.command, args.cwd, real_git_path)
    if allowed:
        return 0
    recovery_helper = _recovery_helper_command()
    print(
        f"BLOCKED by canonical Git guard: {reason}. Use a linked worktree for edits. "
        "For an explicitly authorized clean canonical fast-forward, use "
        f"{recovery_helper} fast-forward-current; use sync-mirror when "
        "verified preservation is required. After a canonical checkout moved, mend "
        f"linked-worktree pointers with {recovery_helper} repair-worktrees. "
        f"{_maintenance_guidance(reason, recovery_helper, args.cwd, str(real_git_path))}"
        "Direct canonical Git mutation remains prohibited.",
        file=sys.stderr,
    )
    return BLOCK_EXIT


# GH#39722: repository maintenance has one sanctioned, audited canonical path.
MAINTENANCE_SUBCOMMANDS = ("gc", "maintenance", "reflog", "prune", "repack", "pack-refs")


def _maintenance_guidance(reason: str, recovery_helper: str, cwd: str = "", git_bin: str = "") -> str:
    if "'git worktree'" in reason:
        # GH#40058: dead registrations have an audited prune route.
        return (
            "For registrations whose worktree path no longer exists, run "
            f"{recovery_helper} prune-missing-worktrees --repo PATH "
            "--confirm PRUNE_MISSING_WORKTREES. "
            "For interrupted creation locked as initializing, run "
            f"{shlex.quote(str(SCRIPT_DIR / 'worktree-helper.sh'))} "
            "recover-initializing PATH (checks lock age, live processes and "
            "recovery archive before removal). "
        )
    if not any(f"'git {name}'" in reason for name in MAINTENANCE_SUBCOMMANDS):
        return ""
    if cwd and git_bin and _needs_incremental(cwd, git_bin):
        # GH#41734: full gc cannot converge here; incremental maintenance can.
        return (
            "This repository is a partial clone or has more packs than "
            "gc.autoPackLimit, so full gc will not converge. Run "
            f"{recovery_helper} maintenance-incremental --repo PATH (dry run), "
            "then add --apply; it sets gc.auto=0 for the canonical checkout and "
            "its worktrees, runs the incremental tasks and registers the "
            "canonical path. "
        )
    return (
        "For stale lock files and canonical gc, run "
        f"{recovery_helper} maintenance-gc --repo PATH (dry run), then add --apply. "
    )


def _git_output(git_bin: str, cwd: str, *git_args: str) -> str:
    try:
        result = subprocess.run(  # nosec B603 -- resolved real Git, fixed read-only argv
            [git_bin, "-C", cwd, *git_args],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    return result.stdout if result.returncode == 0 else ""


def _needs_incremental(cwd: str, git_bin: str) -> bool:
    if _git_output(git_bin, cwd, "config", "--get", "remote.origin.partialclonefilter").strip():
        return True
    packs = 0
    for line in _git_output(git_bin, cwd, "count-objects", "-v").splitlines():
        key, _, value = line.partition(":")
        if key.strip() == "packs" and value.strip().isdigit():
            packs = int(value)
    limit_text = _git_output(git_bin, cwd, "config", "--get", "gc.autoPackLimit").strip()
    limit = int(limit_text) if limit_text.isdigit() else 50
    return limit > 0 and packs > limit


if __name__ == "__main__":
    raise SystemExit(main())
