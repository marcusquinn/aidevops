#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Shared command-policy decision: block shell reads of secret/credential files.

Evaluated for every runtime using command-policy-helper.py (OpenCode V1/V2,
Claude Code, Antigravity, Codex, bounded operations, and sandbox-exec). This
closes the shell-tool gap alongside pre-read file guards while remaining a
defense-in-depth tool boundary, not an OS sandbox.
"""

from __future__ import annotations

import os
from typing import Any

from command_policy_config import _decision
from command_policy_secret_operands import (
    OperandSpec,
    check_inline_code,
    check_tokens,
    collect_operands,
    consume_flag,
)
from command_policy_secret_paths import credential_path_reason, secret_file_reason
from command_policy_secret_stores import (
    check_gh_invocation,
    check_git_invocation,
    check_store_read,
)

# Commands that only inspect metadata, emit literal text, or authenticate via
# SSH without outputting private key content.
SAFE_METADATA_COMMANDS = frozenset({
    "test", "[", "stat", "chmod", "chown", "ssh", "echo", "printf", "true",
    "false", "basename", "dirname", "realpath", "readlink", "which", "command",
    "type", "pwd", "mkdir", "touch",
})

CONTENT_COMMANDS = frozenset({
    "cat", "head", "tail", "less", "more", "nl", "tac", "rev", "sed", "awk",
    "gawk", "mawk", "grep", "egrep", "fgrep", "rg", "ag", "ack", "cut", "sort",
    "uniq", "paste", "fold", "fmt", "column", "jq", "yq", "base64", "base32",
    "xxd", "hexdump", "od", "strings", "dd", "cp", "mv", "ln", "tar", "zip",
    "gzip", "bzip2", "xz", "zstd", "curl", "wget", "http", "xh", "scp",
    "rsync", "sftp", "nc", "ncat", "socat", "bat", "view", "vi", "vim",
    "nano", "open", "pbcopy", "xclip", "xsel", "diff", "cmp", "comm", "tee",
    "split", "csplit", "iconv", "tr", "openssl",
})

SEARCH_COMMANDS = frozenset({"rg", "grep", "egrep", "fgrep", "ag", "ack"})
SCRIPT_FILTER_COMMANDS = frozenset({"sed", "awk", "gawk", "mawk"})
JQ_FILTER_COMMANDS = frozenset({"jq", "yq"})
INTERPRETER_INLINE_FLAGS: dict[str, frozenset[str]] = {
    "python": frozenset({"-c"}),
    "python3": frozenset({"-c"}),
    "node": frozenset({"-e", "--eval", "-p", "--print"}),
    "bun": frozenset({"-e", "--eval", "-p", "--print"}),
    "deno": frozenset({"eval"}),
    "ruby": frozenset({"-e"}),
    "perl": frozenset({"-e", "-E"}),
    "php": frozenset({"-r"}),
    "lua": frozenset({"-e"}),
    "osascript": frozenset({"-e"}),
}

DENY_HINT = (
    "Use a non-secret fixture, aidevops secret check/run, or ask the user to "
    "inspect credentials locally. Public key files ending .pub are allowed."
)

_SEARCH_SPEC = OperandSpec(
    script_flags=frozenset({"-e", "--regexp"}),
    script_prefixes=("--regexp=",),
    file_flags=frozenset({"-f", "--file"}),
    file_prefixes=("--file=",),
    skip_one_flags=frozenset({
        "-A", "-B", "-C", "-g", "-m", "-t", "-T", "-j", "-M", "-d",
        "--after-context", "--before-context", "--context", "--glob", "--iglob",
        "--max-count", "--max-depth", "--max-filesize", "--type", "--type-not",
        "--color", "--threads", "--engine", "--encoding", "--include", "--exclude",
        "--exclude-dir",
    }),
    collect_scripts=False,
)

_SCRIPT_FILTER_SPEC = OperandSpec(
    script_flags=frozenset({"-e", "--expression", "--source"}),
    script_prefixes=("--expression=", "--source="),
    file_flags=frozenset({"-f", "--file"}),
    file_prefixes=("--file=",),
    skip_one_flags=frozenset({"-F", "-v"}),
)

_JQ_FILTER_SPEC = OperandSpec(
    script_flags=frozenset(),
    script_prefixes=(),
    file_flags=frozenset({"-f", "--from-file"}),
    file_prefixes=("--from-file=",),
    skip_one_flags=frozenset(),
    skip_two_flags=frozenset({"--arg", "--argjson"}),
    two_arg_file_flags=frozenset({"--rawfile", "--slurpfile"}),
)


def _check_interpreter_invocation(cmd: str, args: list[str], cwd: str) -> tuple[str, str] | None:
    inline_flags = INTERPRETER_INLINE_FLAGS[cmd]
    prefixes = tuple(f"{flag}=" for flag in inline_flags)
    index = 0
    while index < len(args):
        code, step = consume_flag(args, index, inline_flags, prefixes)
        hit = check_inline_code(code or "", cwd) if step else check_tokens([args[index]], cwd, credential_path_reason)
        if hit:
            return hit
        index += step or 1
    return None


def _check_script_filter(args: list[str], cwd: str, spec: OperandSpec) -> tuple[str, str] | None:
    scripts, files = collect_operands(args, spec)
    script_hit = next((hit for script in scripts for hit in (check_inline_code(script, cwd),) if hit), None)
    return script_hit or check_tokens(files, cwd, secret_file_reason)


def _check_command_body(cmd: str, args: list[str], cwd: str) -> tuple[str, str] | None:
    if cmd in SEARCH_COMMANDS:
        _, files = collect_operands(args, _SEARCH_SPEC)
        return check_tokens(files, cwd, secret_file_reason)
    if cmd in SCRIPT_FILTER_COMMANDS or cmd in JQ_FILTER_COMMANDS:
        spec = _JQ_FILTER_SPEC if cmd in JQ_FILTER_COMMANDS else _SCRIPT_FILTER_SPEC
        return _check_script_filter(args, cwd, spec)
    if cmd in INTERPRETER_INLINE_FLAGS:
        return _check_interpreter_invocation(cmd, args, cwd)
    is_content = cmd in CONTENT_COMMANDS
    checker = secret_file_reason if is_content else credential_path_reason
    return check_tokens(args, cwd, checker, skip_prose_flags=not is_content)


def _check_invocation(argv: list[str], cwd: str) -> tuple[str, str] | None:
    if not argv:
        return None
    cmd, args = os.path.basename(argv[0]), argv[1:]
    if cmd in SAFE_METADATA_COMMANDS:
        return None
    handlers = {
        "git": lambda: check_git_invocation(args, cwd, _SEARCH_SPEC),
        "gh": lambda: check_gh_invocation(args, cwd),
    }
    dispatch = handlers.get(cmd)
    return check_store_read(cmd, args) or (
        dispatch() if dispatch else (credential_path_reason(cwd, cwd) or _check_command_body(cmd, args, cwd))
    )


def evaluate_secret_reads(
    invocations: list[list[str]],
    cwd: str,
    *,
    allow_secret_io: bool = False,
) -> dict[str, Any]:
    """Forbid shell commands that read credential stores or secret files."""
    if allow_secret_io:
        return _decision(
            "allow", "secret.sandbox-allow-override", "Explicit sandbox secret-IO override enabled"
        )
    for argv in invocations:
        hit = _check_invocation(argv, cwd)
        if hit:
            rule_id, detail = hit
            return _decision(
                "forbid",
                rule_id,
                f"[secret-read-guard] blocked shell command accessing {detail}",
                DENY_HINT,
            )
    return _decision("allow", "secret.read-clean", "No secret-read targets detected in argv")
