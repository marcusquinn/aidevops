# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Profile classification helpers for Tabby V1 launch auditing (GH#42528).

Kept strictly separate from ``tabby_managed_profile.is_aidevops_managed_profile``
so ``tabby-profile-sync`` reconciliation never claims or removes custom profiles.
"""

from __future__ import annotations

import os
import re
from typing import Any, NamedTuple

from tabby_profile_utils import TABBY_OPENCODE_LAUNCH
from tabby_yaml_helpers import ProfileBlock, extract_profile_blocks

KEEP_V1_MARKER = "aidevops:keep-v1"

_SAFE_ASSIGN_RE = re.compile(
    r"^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=([^\s;|&`<>()'\"]*|'[^';]*'|\"[^\"$`;]*\")$"
)
_BARE_OPENCODE_RE = re.compile(r"^(?:exec\s+)?(?:/[^\s'\"]*/)?opencode$")
_TRAILING_SHELL_RE = re.compile(
    r"^exec\s+(?:(?:/[^\s'\"]*/)?(?P<shell>zsh|bash|fish|sh)|(?P<var>\$SHELL|\$\{SHELL\}))$"
)
_V2_COMMAND_SEG_RE = re.compile(
    r"^(?:exec\s+)?(?:aidevops\s+opencode|(?:/[^\s'\"]*/)?opencode2)(?:\s|$)"
)
_ANY_OPENCODE_TOKEN_RE = re.compile(r"opencode", re.IGNORECASE)
_CONFIG_INJECT_RE = re.compile(r"\bOPENCODE_CONFIG(?:_DIR|_CONTENT)?\b")
_UNSAFE_SHELL_RE = re.compile(r"\||&&|`|\$\(|\n")
_QUOTED_SEMI_RE = re.compile(r"'[^']*;[^']*'|\"[^\"]*;[^\"]*\"")
_INLINE_KEEP_V1_RE = re.compile(r"#.*aidevops:keep-v1", re.IGNORECASE)
_SHELL_BASENAMES = frozenset({"zsh", "bash", "sh", "fish"})


class ProfileFinding(NamedTuple):
    """Classification of one Tabby profile launching OpenCode V1."""

    name: str
    cwd: str
    category: str  # "migratable" | "custom_wrapper" | "opted_out"
    current_launch: str
    migrated_launch: str
    reason: str
    block_start: int
    block_end: int


class AuditResult(NamedTuple):
    """Structured result of auditing a Tabby config."""

    migratable: list[ProfileFinding]
    custom_wrappers: list[ProfileFinding]
    opted_out: list[ProfileFinding]


def extract_c_arg_index(args: list[str]) -> int | None:
    """Return index of the shell script following `-c` in *args*, if any."""
    try:
        idx = args.index("-c") + 1
    except ValueError:
        return None
    return idx if idx < len(args) else None


def _has_opt_out(block_lines: list[str], options: dict[str, Any], launch_text: str) -> bool:
    """Return True when the user explicitly opted this profile into V1."""
    has_comment = any(_INLINE_KEEP_V1_RE.search(line) for line in block_lines)
    env = options.get("env") if isinstance(options.get("env"), dict) else {}
    return (
        has_comment
        or str(env.get("AIDEVOPS_OPENCODE_PROFILE", "")).strip() == "v1"
        or "AIDEVOPS_OPENCODE_PROFILE=v1" in launch_text
    )


def _has_config_env_injection(options: dict[str, Any], launch_text: str) -> bool:
    env = options.get("env") if isinstance(options.get("env"), dict) else {}
    env_keys = " ".join(str(key) for key in env)
    return bool(_CONFIG_INJECT_RE.search(f"{env_keys} {launch_text}"))


def _invokes_v2(command: str, args: list[str], c_idx: int | None) -> bool:
    """Return True only when the profile executes V2 (not when 'opencode2' appears in an assignment)."""
    cmd_base = os.path.basename(command)
    if cmd_base == "opencode2":
        return True
    if cmd_base == "aidevops" and args and args[0] == "opencode":
        return True
    if c_idx is None:
        return False
    segments = [part.strip() for part in args[c_idx].split(";") if part.strip()]
    return any(_V2_COMMAND_SEG_RE.search(seg) for seg in segments)


def _prefix_is_safe(prefix: str) -> bool:
    match = _SAFE_ASSIGN_RE.fullmatch(prefix)
    return bool(match and not _CONFIG_INJECT_RE.search(match.group(1)))


def _suffix_is_safe(suffixes: list[str], command_base: str) -> bool:
    if not suffixes:
        return True
    if len(suffixes) != 1:
        return False
    match = _TRAILING_SHELL_RE.fullmatch(suffixes[0])
    if not match:
        return False
    return bool(match.group("var") or match.group("shell") == command_base)


def _rewrite_shell_launch(launch: str, command_base: str) -> str | None:
    """Return migrated launch command when *launch* is a safe bare-V1 launch."""
    if _UNSAFE_SHELL_RE.search(launch) or _QUOTED_SEMI_RE.search(launch):
        return None
    segments = [part.strip() for part in launch.split(";") if part.strip()]
    opencode_idx = next(
        (idx for idx, seg in enumerate(segments) if _BARE_OPENCODE_RE.fullmatch(seg)),
        None,
    )
    if opencode_idx is None:
        return None
    prefixes = segments[:opencode_idx]
    suffixes = segments[opencode_idx + 1 :]
    if not (all(_prefix_is_safe(p) for p in prefixes) and _suffix_is_safe(suffixes, command_base)):
        return None
    prefix_str = "; ".join(prefixes)
    return f"{prefix_str}; {TABBY_OPENCODE_LAUNCH}" if prefix_str else TABBY_OPENCODE_LAUNCH


def _build_finding(
    block: ProfileBlock,
    category: str,
    current_launch: str,
    migrated_launch: str,
    reason: str,
) -> ProfileFinding:
    options = block.data.get("options") or {}
    return ProfileFinding(
        name=str(block.data.get("name", "<unnamed>")),
        cwd=str(options.get("cwd", "")),
        category=category,
        current_launch=current_launch,
        migrated_launch=migrated_launch,
        reason=reason,
        block_start=block.start,
        block_end=block.end,
    )


def _classify_profile(block: ProfileBlock, lines: list[str]) -> ProfileFinding | None:
    """Classify one Tabby profile block; return None if not a V1 OpenCode launch."""
    profile = block.data
    options = profile.get("options")
    if profile.get("type") != "local" or not isinstance(options, dict):
        return None
    command = str(options.get("command") or "").strip()
    raw_args = options.get("args")
    args = [str(item) for item in raw_args] if isinstance(raw_args, list) else []
    c_idx = extract_c_arg_index(args)
    launch_text = args[c_idx] if c_idx is not None else command
    combined = f"{command} {' '.join(args)}".strip()
    if not _ANY_OPENCODE_TOKEN_RE.search(combined) or _invokes_v2(command, args, c_idx):
        return None
    if _has_opt_out(lines[block.start : block.end], options, combined):
        return _build_finding(block, "opted_out", launch_text, "", "explicit V1 opt-out")

    cmd_base = os.path.basename(command)
    can_rewrite = (
        c_idx is not None
        and cmd_base in _SHELL_BASENAMES
        and not _has_config_env_injection(options, launch_text)
    )
    rewritten = _rewrite_shell_launch(launch_text, cmd_base) if can_rewrite else None
    if rewritten is not None:
        return _build_finding(
            block, "migratable", launch_text, rewritten, "hand-edited bare opencode launch"
        )
    return _build_finding(
        block,
        "custom_wrapper",
        launch_text or combined,
        "",
        "custom wrapper or config injection — review manually",
    )


def audit_tabby_config(config_text: str) -> AuditResult:
    """Scan *config_text* and classify profiles still launching OpenCode V1."""
    lines = config_text.splitlines(keepends=True)
    buckets: dict[str, list[ProfileFinding]] = {
        "migratable": [],
        "custom_wrapper": [],
        "opted_out": [],
    }
    for block in extract_profile_blocks(config_text):
        finding = _classify_profile(block, lines)
        if finding is not None:
            buckets[finding.category].append(finding)
    return AuditResult(buckets["migratable"], buckets["custom_wrapper"], buckets["opted_out"])
