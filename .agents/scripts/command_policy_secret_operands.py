#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Command-operand and inline-code extraction for shell secret-read policy."""

from __future__ import annotations

import re
from collections.abc import Callable
from dataclasses import dataclass

from command_policy_secret_paths import (
    RULE_CREDENTIAL_PATH,
    credential_path_reason,
    extract_path_candidates,
    secret_file_reason,
)

PathChecker = Callable[[str, str], "tuple[str, str] | None"]

INLINE_WORD_RE = re.compile(r"""[^\s"'`()\[\],;]+""")
INLINE_FILE_OPEN_RE = re.compile(
    r"""(?:open|read|readfile|readfilesync|read_text|read_bytes|load|file_get_contents|slurp|getline)\s*\([^)]{0,120}["']([^"']+)["']""",
    re.IGNORECASE,
)

# Prose-carrying long flags on non-content helpers (commit/PR/memory metadata).
PROSE_VALUE_FLAGS = frozenset({
    "--message", "--summary", "--testing", "--decisions",
    "--regression-evidence", "--title", "--body", "--notes", "--prompt",
    "--query", "--reason", "--replacement-reason", "--content",
})


@dataclass(frozen=True)
class OperandSpec:
    """Declarative flag layout for search and script-filter commands."""

    script_flags: frozenset[str]
    script_prefixes: tuple[str, ...]
    file_flags: frozenset[str]
    file_prefixes: tuple[str, ...]
    skip_one_flags: frozenset[str]
    skip_two_flags: frozenset[str] = frozenset()
    two_arg_file_flags: frozenset[str] = frozenset()
    collect_scripts: bool = True


def check_inline_code(code: str, cwd: str) -> tuple[str, str] | None:
    """Inspect inline script/filter text for credential-store paths or secret opens."""
    cred_hit = next(
        (
            (RULE_CREDENTIAL_PATH, f"inline command references {hit[1]}")
            for word in INLINE_WORD_RE.findall(code)
            for candidate in extract_path_candidates(word)
            for hit in (credential_path_reason(candidate, cwd),)
            if hit
        ),
        None,
    )
    if cred_hit:
        return cred_hit
    return next(
        (hit for match in INLINE_FILE_OPEN_RE.finditer(code) for hit in (secret_file_reason(match.group(1), cwd),) if hit),
        None,
    )


def _is_prose_inline_flag(arg: str) -> bool:
    return any(arg.startswith(f"{flag}=") for flag in PROSE_VALUE_FLAGS)


def check_tokens(
    items: list[str],
    cwd: str,
    checker: PathChecker,
    *,
    skip_prose_flags: bool = False,
) -> tuple[str, str] | None:
    """Check extracted path candidates across arguments with the given classifier."""
    index = 0
    while index < len(items):
        arg = items[index]
        if skip_prose_flags and arg in PROSE_VALUE_FLAGS:
            index += 2
            continue
        if not (skip_prose_flags and _is_prose_inline_flag(arg)):
            hit = next(
                (res for cand in extract_path_candidates(arg) for res in (checker(cand, cwd),) if res),
                None,
            )
            if hit:
                return hit
        index += 1
    return None


def consume_flag(args: list[str], index: int, flags: frozenset[str], prefixes: tuple[str, ...]) -> tuple[str | None, int]:
    """Match a flag with separate value or --flag=value form."""
    arg = args[index]
    if arg in flags:
        return (args[index + 1] if index + 1 < len(args) else ""), 2
    return (arg.split("=", 1)[1], 1) if arg.startswith(prefixes) else (None, 0)


def _step_option(args: list[str], index: int, spec: OperandSpec, scripts: list[str], files: list[str]) -> tuple[int, bool]:
    val, step = consume_flag(args, index, spec.script_flags, spec.script_prefixes)
    if step:
        if spec.collect_scripts and val:
            scripts.append(val)
        return step, True
    val, step = consume_flag(args, index, spec.file_flags, spec.file_prefixes)
    if step:
        if val:
            files.append(val)
        return step, True
    arg = args[index]
    if arg in spec.two_arg_file_flags and index + 2 < len(args):
        files.append(args[index + 2])
        return 3, False
    return (3 if arg in spec.skip_two_flags else (2 if arg in spec.skip_one_flags else 1)), False


def collect_operands(args: list[str], spec: OperandSpec) -> tuple[list[str], list[str]]:
    """Split script/pattern operands from file operands for search and filter tools."""
    scripts: list[str] = []
    files: list[str] = []
    has_first = False
    end_opts = False
    index = 0
    while index < len(args):
        arg = args[index]
        if end_opts or not arg.startswith("-"):
            target = files if has_first else (scripts if spec.collect_scripts else None)
            if target is not None:
                target.append(arg)
            has_first = True
            index += 1
        elif arg == "--":
            end_opts = True
            index += 1
        else:
            step, sets_first = _step_option(args, index, spec, scripts, files)
            has_first = has_first or sets_first
            index += step
    return scripts, files
