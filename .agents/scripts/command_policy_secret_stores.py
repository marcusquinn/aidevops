#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Password-store, printenv, git, and gh secret-read checks for command-policy-helper.py."""

from __future__ import annotations

import os
import re

from command_policy_secret_operands import (
    OperandSpec,
    check_tokens,
    collect_operands,
    consume_flag,
)
from command_policy_secret_paths import credential_path_reason, secret_file_reason

RULE_STORE_READ = "secret.store-read"
RULE_ENV_READ = "secret.env-read"

SENSITIVE_ENV_NAME_RE = re.compile(
    r"^(?:[A-Z_][A-Z0-9_]*)?(SECRET|TOKEN|PASSWORD|PASSWD|API_?KEY|PRIVATE_KEY|ACCESS_KEY|CREDENTIAL)[A-Z0-9_]*$",
    re.IGNORECASE,
)
PASS_METADATA_SUBCOMMANDS = frozenset({
    "ls", "list", "find", "search", "version", "help", "mounts", "recipients",
})


def _positional_args(args: list[str]) -> list[str]:
    result: list[str] = []
    after_sep = False
    for arg in args:
        if not after_sep and arg == "--":
            after_sep = True
        elif after_sep or not arg.startswith("-"):
            result.append(arg)
    return result


def _check_printenv(args: list[str]) -> tuple[str, str] | None:
    names = _positional_args(args)
    if not names:
        return RULE_ENV_READ, "unscoped environment dump (printenv without variable names)"
    bad_env = next((name for name in names if SENSITIVE_ENV_NAME_RE.match(name)), "")
    return (RULE_ENV_READ, f"sensitive environment variable print ({bad_env})") if bad_env else None


def check_store_read(cmd: str, args: list[str]) -> tuple[str, str] | None:
    """Block password-manager value reads and unscoped or sensitive printenv calls."""
    if cmd == "printenv":
        return _check_printenv(args)
    pos = _positional_args(args)
    first_pos = pos[0] if pos else ""
    if cmd in {"gopass", "pass"} and first_pos and first_pos not in PASS_METADATA_SUBCOMMANDS:
        return RULE_STORE_READ, f"password manager value read ({cmd} {first_pos})"
    if cmd == "op" and first_pos == "read":
        return RULE_STORE_READ, "1Password secret read (op read)"
    return None


def _resolve_git_cwd(flag: str, dir_val: str, cwd: str) -> str:
    if flag != "-C" or not dir_val:
        return cwd
    return dir_val if os.path.isabs(dir_val) else os.path.normpath(os.path.join(cwd, dir_val))


def _check_git_subcommand(
    subcmd: str, rest: list[str], cwd: str, search_spec: OperandSpec
) -> tuple[str, str] | None:
    if subcmd == "hash-object" or (subcmd == "diff" and "--no-index" in rest):
        return check_tokens(rest, cwd, secret_file_reason)
    if subcmd == "grep" and "--no-index" in rest:
        cred_hit = check_tokens(rest, cwd, credential_path_reason)
        if cred_hit:
            return cred_hit
        _, files = collect_operands(rest, search_spec)
        return check_tokens(files, cwd, secret_file_reason)
    return None


def check_git_invocation(args: list[str], cwd: str, search_spec: OperandSpec) -> tuple[str, str] | None:
    """Check git global dir flags plus non-repo file reads (diff/grep --no-index, hash-object)."""
    dir_flags = frozenset({"-C", "--git-dir", "--work-tree"})
    effective_cwd = cwd
    index = 0
    while index < len(args):
        dir_val, step = consume_flag(args, index, dir_flags, ("--git-dir=", "--work-tree="))
        if step:
            hit = credential_path_reason(dir_val or "", effective_cwd)
            if hit:
                return hit
            effective_cwd = _resolve_git_cwd(args[index], dir_val or "", effective_cwd)
            index += step
        elif args[index] in {"-c", "--config-env"}:
            index += 2
        elif not args[index].startswith("-"):
            return _check_git_subcommand(args[index], args[index + 1 :], effective_cwd, search_spec)
        else:
            index += 1
    return None


def _gh_field_target(value: str) -> str:
    if "=" not in value:
        return value
    rhs = value.split("=", 1)[1]
    return rhs[1:] if rhs.startswith("@") and len(rhs) > 1 else ""


def check_gh_invocation(args: list[str], cwd: str) -> tuple[str, str] | None:
    """Check gh CLI file-upload targets (--body-file, --input, --file, -F @file, gist create)."""
    file_flags = frozenset({"--body-file", "--input", "--file"})
    targets: list[str] = []
    positional: list[str] = []
    index = 0
    while index < len(args):
        val, step = consume_flag(args, index, file_flags, ("--body-file=", "--input=", "--file="))
        if step:
            targets.append(val or "")
            index += step
        elif args[index] == "-F" and index + 1 < len(args):
            targets.append(_gh_field_target(args[index + 1]))
            index += 2
        else:
            if not args[index].startswith("-"):
                positional.append(args[index])
            index += 1
    all_targets = targets + (positional[2:] if positional[:2] == ["gist", "create"] else [])
    return check_tokens(all_targets, cwd, secret_file_reason)
