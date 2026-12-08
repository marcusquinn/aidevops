#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Deterministic parsing of the supported shell-command subset."""

from __future__ import annotations

import re
import shlex

from command_policy_dispatch import CommandParseError
from command_policy_wrappers import _expand_argv as _expand_wrapped_argv

SHELL_OPERATORS = {"&&", "||", ";", "|"}
_TOKEN_BOUNDARY_CHARS = {" ", "\t", ";", "&", "|"}
_SAFE_STREAM_REDIRECTION_RE = re.compile(
    r"(?:2>&1|1>&2|(?:[12]|&)?>[ \t]*/dev/null)(?=[ \t;&|]|$)"
)


def _strip_safe_stream_redirections(command: str) -> str:
    """Remove standalone non-filesystem stream redirects and trailing unquoted ';'.

    Only fd-to-fd merges (2>&1, 1>&2) and exact /dev/null discards
    (>/dev/null, 1>/dev/null, 2>/dev/null, &>/dev/null) at lexical token
    boundaries (never after an escaped character) are removed so downstream
    guards still inspect the exact executable argv while file redirections
    remain forbidden. A single unquoted, unescaped trailing ';' after non-empty
    command text is also stripped before shlex tokenization so quoted/escaped
    ';' operands are never mistaken for separators.
    """
    out: list[str] = []
    quote_state = (False, False, False)
    at_boundary = True
    trailing_semicolon_pos: int | None = None
    index = 0
    length = len(command)
    while index < length:
        char = command[index]
        single, double, escaped, consumed = _shell_quote_state(char, *quote_state)
        quote_state = (single, double, escaped)
        unquoted = not (consumed or single or double)
        if unquoted and at_boundary:
            match = _SAFE_STREAM_REDIRECTION_RE.match(command, index)
            if match is not None:
                out.append(" ")
                trailing_semicolon_pos = None
                index = match.end()
                continue
        if unquoted and char == ";":
            trailing_semicolon_pos = len(out)
        elif not (unquoted and char in {" ", "\t"}):
            trailing_semicolon_pos = None
        out.append(char)
        at_boundary = unquoted and char in _TOKEN_BOUNDARY_CHARS
        index += 1
    if trailing_semicolon_pos is not None and "".join(out[:trailing_semicolon_pos]).strip():
        out[trailing_semicolon_pos] = " "
    return "".join(out)


def _scan_supported_shell(command: str) -> None:
    _validate_command_text(command)
    quote_state = (False, False, False)
    index = 0
    while index < len(command):
        char = command[index]
        next_char = command[index + 1] if index + 1 < len(command) else ""
        single, double, escaped, consumed = _shell_quote_state(char, *quote_state)
        quote_state = (single, double, escaped)
        if consumed or single:
            index += 1
            continue
        _validate_shell_character(command, index, char, next_char, double)
        index += 1
    if any(quote_state):
        raise CommandParseError("unterminated shell quoting or escape")


def _validate_command_text(command: str) -> None:
    if not command.strip():
        raise CommandParseError("command is empty")
    if "\n" in command or "\r" in command:
        raise CommandParseError(
            "multiline shell commands are unsupported",
            "join independent commands on one line with '&&' or ';', or write a script with the Write tool and run 'python3 <script>' or 'bash <script>'.",
        )


def _shell_quote_state(
    char: str, single: bool, double: bool, escaped: bool
) -> tuple[bool, bool, bool, bool]:
    if escaped:
        return single, double, False, True
    if char == "\\" and not single:
        return single, double, True, True
    if char == "'" and not double:
        return not single, double, False, True
    if char == '"' and not single:
        return single, not double, False, True
    return single, double, False, False


def _validate_shell_character(
    command: str, index: int, char: str, next_char: str, double: bool
) -> None:
    if double:
        if char in {"`", "$"}:
            raise CommandParseError(
                "dynamic shell expansion is unsupported",
                "replace $VAR/$(...) with literal values, pass single-quoted literals for jq/awk/python, or write a script with the Write tool and run 'python3 <script>' or 'bash <script>'.",
            )
        return
    _validate_unquoted_character(command, index, char, next_char)


def _validate_unquoted_character(
    command: str, index: int, char: str, next_char: str
) -> None:
    brace_reason = (
        "unquoted braces are unsupported (brace expansion or grouping); "
        "quote literal braces such as '@{u}' or 'repos/{owner}/{repo}'"
    )
    expansion_hint = (
        "replace $VAR/$(...) with literal values, single-quote literal '$' tokens, "
        "or write a script with the Write tool and run 'python3 <script>' or 'bash <script>'."
    )
    redirect_hint = (
        "use Read/Write/Edit tools for file I/O, pass a path flag (e.g. '--output <file>' "
        "or '--body-file <file>'), or use only '2>&1' / '>/dev/null'."
    )
    grouping_hint = (
        "run commands sequentially on one line with '&&' or ';' using the tool's workdir/cwd "
        "instead of '(...)', or run a script file."
    )
    glob_hint = (
        "quote literal patterns (e.g. 'git ls-files \"*.py\"' or 'rg --files -g \"*.md\"'), "
        "or pass explicit file paths."
    )
    invalid: dict[str, tuple[str, str]] = {
        "`": ("dynamic shell expansion is unsupported", expansion_hint),
        "$": ("dynamic shell expansion is unsupported", expansion_hint),
        "<": ("shell redirection is unsupported", redirect_hint),
        ">": ("shell redirection is unsupported", redirect_hint),
        "(": ("shell grouping and subshell syntax are unsupported", grouping_hint),
        ")": ("shell grouping and subshell syntax are unsupported", grouping_hint),
        "{": (brace_reason, ""),
        "}": (brace_reason, ""),
        "*": ("unquoted shell glob syntax is unsupported", glob_hint),
        "[": ("unquoted shell glob syntax is unsupported", glob_hint),
    }
    if char in invalid:
        reason, hint = invalid[char]
        raise CommandParseError(reason, hint)
    if char == "&" and next_char != "&" and (index == 0 or command[index - 1] != "&"):
        raise CommandParseError(
            "background shell execution is unsupported",
            "run the command in the foreground, or use the runtime's bounded/background operation tool instead of trailing '&'.",
        )


def _expand_argv(argv: list[str]) -> list[list[str]]:
    return _expand_wrapped_argv(argv, _shell_invocations)


def _shell_invocations(command: str) -> list[list[str]]:
    _validate_command_text(command)
    normalized = _strip_safe_stream_redirections(command)
    _scan_supported_shell(normalized)
    try:
        lexer = shlex.shlex(normalized, posix=True, punctuation_chars=";&|()")
        lexer.whitespace_split = True
        lexer.commenters = ""
        tokens = list(lexer)
    except ValueError as exc:
        raise CommandParseError(f"unable to tokenize shell command: {exc}") from exc
    invocations, segment = _expand_shell_tokens(tokens)
    if not segment:
        raise CommandParseError("shell command ends with an operator")
    invocations.extend(_expand_argv(segment))
    if not invocations:
        raise CommandParseError("command produced no executable argv")
    return invocations


def _expand_shell_tokens(tokens: list[str]) -> tuple[list[list[str]], list[str]]:
    invocations: list[list[str]] = []
    segment: list[str] = []
    for token in tokens:
        if token in SHELL_OPERATORS:
            if not segment:
                raise CommandParseError("empty or repeated shell operator segment")
            invocations.extend(_expand_argv(segment))
            segment = []
        elif token and all(char in ";&|()" for char in token):
            raise CommandParseError(f"unsupported shell operator {token}")
        else:
            segment.append(token)
    return invocations, segment
