# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Pure classification and YAML block rewriting for Tabby V1 launch migration (GH#42528).

Kept strictly separate from ``tabby_managed_profile.is_aidevops_managed_profile``
so ``tabby-profile-sync`` reconciliation never claims or removes custom profiles.
"""

from __future__ import annotations

import os
import re
from typing import Any, NamedTuple

from tabby_profile_utils import (
    TABBY_OPENCODE_LAUNCH,
    _block_end,
    _line_indent_len,
    _normalise_yaml_scalar,
    _parse_block_args,
    _parse_inline_args,
)
from tabby_yaml_helpers import (
    ProfileBlock,
    extract_profile_blocks,
    validate_yaml_document,
)

KEEP_V1_MARKER = "aidevops:keep-v1"

_SAFE_ASSIGN_RE = re.compile(
    r"^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=([^\s;|&`<>()]*|'[^']*'|\"[^\"$`]*\")$"
)
_BARE_OPENCODE_RE = re.compile(r"^(?:exec\s+)?(?:/[^\s'\"]*/)?opencode$")
_TRAILING_SHELL_RE = re.compile(
    r"^(?:exec\s+(?:/[^\s'\"]*/)?(?:zsh|bash|fish|sh|\$SHELL|\$\{SHELL\}))$"
)
_MANAGED_V2_RE = re.compile(
    r"(?:^|[\s;|&'\"/])(?:aidevops\s+opencode|opencode2)(?:$|[\s;|&'\"])"
)
_ANY_OPENCODE_TOKEN_RE = re.compile(r"opencode", re.IGNORECASE)
_CONFIG_INJECT_RE = re.compile(r"\bOPENCODE_CONFIG(?:_DIR|_CONTENT)?\b")
_UNSAFE_SHELL_RE = re.compile(r"\||&&|`|\$\(|\n")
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


def _extract_c_arg_index(args: list[str]) -> int | None:
    """Return index of the shell script following `-c` in *args*, if any."""
    try:
        idx = args.index("-c") + 1
    except ValueError:
        return None
    return idx if idx < len(args) else None


def _has_opt_out(block_lines: list[str], options: dict[str, Any], launch_text: str) -> bool:
    """Return True when the user explicitly opted this profile into V1."""
    comments = "\n".join(line for line in block_lines if line.lstrip().startswith("#")).lower()
    env = options.get("env") if isinstance(options.get("env"), dict) else {}
    return (
        KEEP_V1_MARKER in comments
        or str(env.get("AIDEVOPS_OPENCODE_PROFILE", "")).strip() == "v1"
        or "AIDEVOPS_OPENCODE_PROFILE=v1" in launch_text
    )


def _has_config_env_injection(options: dict[str, Any], launch_text: str) -> bool:
    """Return True when profile env or launch string injects OPENCODE_CONFIG*."""
    env = options.get("env") if isinstance(options.get("env"), dict) else {}
    env_keys = " ".join(str(key) for key in env)
    return bool(_CONFIG_INJECT_RE.search(f"{env_keys} {launch_text}"))


def _prefix_is_safe(prefix: str) -> bool:
    match = _SAFE_ASSIGN_RE.fullmatch(prefix)
    return bool(match and not _CONFIG_INJECT_RE.search(match.group(1)))


def _rewrite_shell_launch(launch: str) -> str | None:
    """Return migrated launch command when *launch* is a safe bare-V1 launch."""
    if _UNSAFE_SHELL_RE.search(launch):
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
    suffix_ok = not suffixes or (len(suffixes) == 1 and bool(_TRAILING_SHELL_RE.fullmatch(suffixes[0])))
    if not (all(_prefix_is_safe(p) for p in prefixes) and suffix_ok):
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
    c_idx = _extract_c_arg_index(args)
    launch_text = args[c_idx] if c_idx is not None else command
    combined = f"{command} {' '.join(args)}".strip()
    if not _ANY_OPENCODE_TOKEN_RE.search(combined) or _MANAGED_V2_RE.search(combined):
        return None

    if _has_opt_out(lines[block.start : block.end], options, combined):
        return _build_finding(block, "opted_out", launch_text, "", "explicit V1 opt-out")

    can_rewrite = (
        c_idx is not None
        and os.path.basename(command) in _SHELL_BASENAMES
        and not _has_config_env_injection(options, launch_text)
    )
    rewritten = _rewrite_shell_launch(launch_text) if can_rewrite else None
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


def _yaml_single_quote(value: str) -> str:
    return "'" + value.replace("'", "''") + "'"


def _rewrite_inline_args(
    indent: str, value: str, eol: str, old_launch: str, new_launch: str
) -> str | None:
    inline_args = _parse_inline_args(value)
    c_idx = _extract_c_arg_index(inline_args) if inline_args is not None else None
    if inline_args is None or c_idx is None or inline_args[c_idx] != old_launch:
        return None
    inline_args[c_idx] = new_launch
    rendered = ", ".join(_yaml_single_quote(item) for item in inline_args)
    return f"{indent}args: [{rendered}]{eol}"


def _rewrite_block_args_items(
    raw_items: list[str], old_launch: str, new_launch: str
) -> tuple[list[str], bool]:
    parsed_args = _parse_block_args([item.rstrip("\r\n") for item in raw_items])
    c_idx = _extract_c_arg_index(parsed_args)
    if c_idx is None or parsed_args[c_idx] != old_launch:
        return raw_items, False
    item_entries = [
        (rel_idx, item_line, re.match(r"^(?P<prefix>\s*-\s*)(?P<val>.+?)\s*$", item_line.rstrip("\r\n")))
        for rel_idx, item_line in enumerate(raw_items)
    ]
    matched = [(r, line, m) for r, line, m in item_entries if m is not None]
    if c_idx >= len(matched):
        return raw_items, False
    rel_idx, item_line, item_match = matched[c_idx]
    if _normalise_yaml_scalar(item_match.group("val")) != old_launch:
        return raw_items, False
    updated = list(raw_items)
    item_eol = item_line[len(item_line.rstrip("\r\n")) :]
    updated[rel_idx] = f"{item_match.group('prefix')}{_yaml_single_quote(new_launch)}{item_eol}"
    return updated, True


def _rewrite_profile_block_args(
    block_lines: list[str], old_launch: str, new_launch: str
) -> tuple[list[str], bool]:
    """Replace only the `-c` launch arg inside one profile block."""
    updated = list(block_lines)
    for idx, line in enumerate(updated):
        stripped = line.rstrip("\r\n")
        match = re.match(r"^(?P<indent>\s*)args:\s*(?P<value>.*)$", stripped)
        if not match:
            continue
        eol = line[len(stripped) :]
        value = match.group("value").strip()
        if _parse_inline_args(value) is not None:
            rewritten_line = _rewrite_inline_args(
                match.group("indent"), value, eol, old_launch, new_launch
            )
            if rewritten_line is not None:
                updated[idx] = rewritten_line
            return updated, rewritten_line is not None
        end = _block_end(
            [item.rstrip("\r\n") for item in updated], idx, _line_indent_len(stripped)
        )
        new_items, changed = _rewrite_block_args_items(
            updated[idx + 1 : end], old_launch, new_launch
        )
        if changed:
            updated[idx + 1 : end] = new_items
        return updated, changed
    return updated, False


def migrate_tabby_config(
    config_text: str,
) -> tuple[str, list[ProfileFinding], list[ProfileFinding], list[ProfileFinding]]:
    """Rewrite only migratable custom V1 profiles, validating YAML round-trip."""
    audit = audit_tabby_config(config_text)
    if not audit.migratable:
        return config_text, [], audit.custom_wrappers, audit.opted_out

    lines = config_text.splitlines(keepends=True)
    migrated: list[ProfileFinding] = []
    for finding in sorted(audit.migratable, key=lambda item: item.block_start, reverse=True):
        new_slice, changed = _rewrite_profile_block_args(
            lines[finding.block_start : finding.block_end],
            finding.current_launch,
            finding.migrated_launch,
        )
        if changed:
            lines[finding.block_start : finding.block_end] = new_slice
            migrated.append(finding)

    migrated.reverse()
    updated_text = "".join(lines)
    validate_yaml_document(updated_text)
    return updated_text, migrated, audit.custom_wrappers, audit.opted_out
