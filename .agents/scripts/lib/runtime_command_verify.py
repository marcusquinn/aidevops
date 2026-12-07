#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""OpenCode command parity verifier and shared filesystem predicates (GH#41894)."""

import glob
import os
from typing import List, Set

from runtime_command_formats import read_text_lines, render_opencode_lines

CMD_PREFIX = "aidevops-"


def bytes_match(dest_path: str, expected: bytes) -> bool:
    """Return True when dest_path is a regular file with exact expected bytes."""
    if not os.path.isfile(dest_path):
        return False
    try:
        with open(dest_path, "rb") as handle:
            return handle.read() == expected
    except OSError:
        return False


def is_non_regular_entry(path: str) -> bool:
    """Return True for symlinks or non-file entries that must not be overwritten."""
    return os.path.islink(path) or (os.path.lexists(path) and not os.path.isfile(path))


def bare_alias_allowed(name: str, main_src_dir: str, hardcoded: Set[str]) -> bool:
    """Return True when name is eligible for an unprefixed command alias."""
    return name not in hardcoded and not os.path.exists(os.path.join(main_src_dir, f"{name}.md"))


def _expected_opencode_bytes(src_path: str) -> bytes:
    return render_opencode_lines(read_text_lines(src_path)).encode("utf-8", errors="surrogateescape")


def _verify_main_opencode(main_src_dir: str, cmd_dir: str) -> bool:
    for src_path in sorted(glob.glob(os.path.join(main_src_dir, "*.md"))):
        if os.path.exists(src_path) and not bytes_match(
            os.path.join(cmd_dir, os.path.basename(src_path)),
            _expected_opencode_bytes(src_path),
        ):
            return False
    return True


def _verify_one_skill_opencode(
    src_path: str, main_src_dir: str, cmd_dir: str, hardcoded: Set[str]
) -> bool:
    cmd_name = os.path.splitext(os.path.basename(src_path))[0]
    expected = _expected_opencode_bytes(src_path)
    if not bytes_match(os.path.join(cmd_dir, f"{CMD_PREFIX}{cmd_name}.md"), expected):
        return False
    if not bare_alias_allowed(cmd_name, main_src_dir, hardcoded):
        return True
    bare_path = os.path.join(cmd_dir, f"{cmd_name}.md")
    return is_non_regular_entry(bare_path) or bytes_match(bare_path, expected)


def _verify_skills_opencode(
    skills_src_dir: str, main_src_dir: str, cmd_dir: str, hardcoded: Set[str]
) -> bool:
    for src_path in sorted(glob.glob(os.path.join(skills_src_dir, "*.md"))):
        cmd_name = os.path.splitext(os.path.basename(src_path))[0]
        if os.path.isfile(src_path) and cmd_name != "SKILL":
            if not _verify_one_skill_opencode(src_path, main_src_dir, cmd_dir, hardcoded):
                return False
    return True


def cmd_verify_opencode(argv: List[str]) -> int:
    """Verify deployed OpenCode command files match rendered sources."""
    if len(argv) != 3:
        return 2
    agents_dir, cmd_dir, hardcoded_raw = argv
    if not os.path.isdir(cmd_dir):
        return 1
    hardcoded = set(hardcoded_raw.split())
    main_dir = os.path.join(agents_dir, "commands")
    skills_dir = os.path.join(agents_dir, "scripts", "commands")
    matched = _verify_main_opencode(main_dir, cmd_dir) and _verify_skills_opencode(
        skills_dir, main_dir, cmd_dir, hardcoded
    )
    return 0 if matched else 1
