#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Extract Git argv vectors and effective directories from shell commands."""

from __future__ import annotations

import os
import re
import shlex
from typing import Optional

SHELL_OPERATORS = {"&&", "||", ";", "|", "(", ")", "&"}
WRAPPERS = {"command", "sudo", "time", "nohup"}
REPOSITORY_ENVIRONMENT = {
    "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT",
    "GIT_TEMPLATE_DIR", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM",
}


def _shell_tokens(command: str) -> list[str]:
    # An unquoted newline ends a command like ';' does (GH#41764); quoted
    # newlines and backslash continuations stay inside their word.
    lexer = shlex.shlex(command, posix=True, punctuation_chars=";&|()\n")
    lexer.whitespace_split = True
    lexer.whitespace = lexer.whitespace.replace("\n", "")
    lexer.commenters = ""
    tokens: list[str] = []
    for token in lexer:
        if "\n" in token and not token.strip(";&|()\n"):
            # Operator runs such as '&&\n' or '\n\n' become the operator plus ';'.
            parts = re.split(r"(\n)", token)
            tokens.extend(";" if part == "\n" else part for part in parts if part)
        else:
            tokens.append(token)
    return tokens


def _assignment_name(token: str) -> str:
    if "=" not in token or token.startswith("-"):
        return ""
    return token.split("=", 1)[0]


def _skip_assignments(segment: list[str], start: int) -> int:
    index = start
    while index < len(segment):
        variable_name = _assignment_name(segment[index])
        if not variable_name:
            break
        if variable_name in REPOSITORY_ENVIRONMENT:
            raise PermissionError("Git repository environment override")
        index += 1
    return index


def _command_index(segment: list[str]) -> int:
    index = 0
    while index < len(segment):
        assignments_end = _skip_assignments(segment, index)
        if assignments_end != index:
            index = assignments_end
            continue
        if segment[index] in WRAPPERS:
            index += 1
            continue
        if segment[index] == "env":
            index = _skip_assignments(segment, index + 1)
            continue
        break
    return index


def _changed_directory(segment: list[str], cwd: str) -> str:
    target = os.path.expanduser(segment[1])
    return (
        target if os.path.isabs(target) else os.path.abspath(os.path.join(cwd, target))
    )


def _segment_invocation(
    segment: list[str], cwd: str
) -> tuple[Optional[list[str]], str]:
    if segment[0] == "cd" and len(segment) >= 2:
        return None, _changed_directory(segment, cwd)
    index = _command_index(segment)
    if index < len(segment) and os.path.basename(segment[index]) == "git":
        return segment[index + 1 :], cwd
    return None, cwd


def git_invocations(command: str, cwd: str) -> list[tuple[list[str], str]]:
    """Return each direct Git invocation and its effective working directory."""
    tokens = _shell_tokens(command)
    invocations: list[tuple[list[str], str]] = []
    segment: list[str] = []
    segment_cwd = cwd
    for token in tokens + [";"]:
        if token not in SHELL_OPERATORS:
            segment.append(token)
            continue
        if not segment:
            continue
        invocation, segment_cwd = _segment_invocation(segment, segment_cwd)
        if invocation is not None:
            invocations.append((invocation, segment_cwd))
        segment = []
    return invocations
