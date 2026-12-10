# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""YAML-safe in-place rewriter for custom Tabby V1 launch profiles (GH#42528)."""

from __future__ import annotations

from pathlib import Path
import re
import sys

import yaml

_LIB_DIR = str(Path(__file__).resolve().parent / "lib")
if _LIB_DIR not in sys.path:
    sys.path.insert(0, _LIB_DIR)

from tabby_profile_utils import (  # noqa: E402
    _block_end,
    _line_indent_len,
    _normalise_yaml_scalar,
    _parse_block_args,
)
from tabby_v1_launch_classify import (  # noqa: E402
    KEEP_V1_MARKER,
    AuditResult,
    ProfileFinding,
    audit_tabby_config,
    extract_c_arg_index,
)
from tabby_yaml_helpers import validate_yaml_document  # noqa: E402

__all__ = [
    "AuditResult",
    "KEEP_V1_MARKER",
    "ProfileFinding",
    "audit_tabby_config",
    "migrate_tabby_config",
]


def _yaml_single_quote(value: str) -> str:
    return "'" + value.replace("'", "''") + "'"


def _parse_yaml_inline_args(value: str) -> list[str] | None:
    """Parse YAML flow sequence (`args: [...]`) preserving quoted commas."""
    stripped = value.strip()
    if not (stripped.startswith("[") and stripped.endswith("]")):
        return None
    try:
        parsed = yaml.safe_load(stripped)
    except yaml.YAMLError:
        return None
    if not isinstance(parsed, list) or not all(isinstance(item, str) for item in parsed):
        return None
    return parsed


def _rewrite_inline_args(
    indent: str, value: str, eol: str, old_launch: str, new_launch: str
) -> str | None:
    inline_args = _parse_yaml_inline_args(value)
    c_idx = extract_c_arg_index(inline_args) if inline_args is not None else None
    if inline_args is None or c_idx is None or inline_args[c_idx] != old_launch:
        return None
    inline_args[c_idx] = new_launch
    rendered = ", ".join(_yaml_single_quote(item) for item in inline_args)
    return f"{indent}args: [{rendered}]{eol}"


def _rewrite_block_args_items(
    raw_items: list[str], old_launch: str, new_launch: str
) -> tuple[list[str], bool]:
    parsed_args = _parse_block_args([item.rstrip("\r\n") for item in raw_items])
    c_idx = extract_c_arg_index(parsed_args)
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
        if value.startswith("["):
            rewritten = _rewrite_inline_args(match.group("indent"), value, eol, old_launch, new_launch)
            if rewritten is not None:
                updated[idx] = rewritten
            return updated, rewritten is not None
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
    """Rewrite only migratable custom V1 profiles, retaining unrewritable layouts for review."""
    audit = audit_tabby_config(config_text)
    if not audit.migratable:
        return config_text, [], audit.custom_wrappers, audit.opted_out

    lines = config_text.splitlines(keepends=True)
    migrated: list[ProfileFinding] = []
    unrewritten: list[ProfileFinding] = []
    for finding in sorted(audit.migratable, key=lambda item: item.block_start, reverse=True):
        new_slice, changed = _rewrite_profile_block_args(
            lines[finding.block_start : finding.block_end],
            finding.current_launch,
            finding.migrated_launch,
        )
        if changed:
            lines[finding.block_start : finding.block_end] = new_slice
            migrated.append(finding)
        else:
            unrewritten.append(
                finding._replace(
                    category="custom_wrapper",
                    migrated_launch="",
                    reason="YAML layout could not be safely rewritten in place — review manually",
                )
            )

    migrated.reverse()
    unrewritten.reverse()
    updated_text = "".join(lines)
    if migrated:
        validate_yaml_document(updated_text)
    return updated_text, migrated, [*audit.custom_wrappers, *unrewritten], audit.opted_out
