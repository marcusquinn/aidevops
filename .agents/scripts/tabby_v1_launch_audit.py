#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Audit and migrate custom Tabby profiles that still launch OpenCode V1 (GH#42528).

Keeps custom-profile detection strictly separate from
``tabby_managed_profile.is_aidevops_managed_profile`` so ``tabby-profile-sync``
reconciliation never claims or removes user-customised profiles.
"""

from __future__ import annotations

import argparse
from datetime import datetime
import json
import os
import re
import shutil
import sys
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
    load_yaml_simple,
    save_yaml,
    validate_yaml_document,
)

KEEP_V1_MARKER = "aidevops:keep-v1"

# Safe leading shell statements (e.g. `DISABLE_AUTO_TITLE=true`) allowed before
# an automatic `opencode` -> `exec aidevops opencode --tabby-shell` rewrite.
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


def default_tabby_config_path() -> str:
    """Resolve Tabby config.yaml matching tabby-helper.sh."""
    override = os.environ.get("TABBY_CONFIG", "").strip()
    if override:
        return override
    config_dir = os.environ.get("TABBY_CONFIG_DIRECTORY", "").strip()
    if config_dir:
        return os.path.join(config_dir.rstrip("/"), "config.yaml")
    if sys.platform == "darwin":
        return os.path.expanduser("~/Library/Application Support/tabby/config.yaml")
    xdg_config = os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config")
    return os.path.join(xdg_config, "tabby", "config.yaml")


def _extract_c_arg_index(args: list[str]) -> int | None:
    """Return index of the shell script following `-c` in *args*, if any."""
    for index, value in enumerate(args):
        if value == "-c" and index + 1 < len(args):
            return index + 1
    return None


def _has_opt_out(block_lines: list[str], options: dict[str, Any], launch_text: str) -> bool:
    """Return True when the user explicitly opted this profile into V1."""
    for line in block_lines:
        stripped = line.lstrip()
        if stripped.startswith("#") and KEEP_V1_MARKER in stripped.lower():
            return True
    env = options.get("env")
    if isinstance(env, dict) and str(env.get("AIDEVOPS_OPENCODE_PROFILE", "")).strip() == "v1":
        return True
    return "AIDEVOPS_OPENCODE_PROFILE=v1" in launch_text


def _has_config_env_injection(options: dict[str, Any], launch_text: str) -> bool:
    """Return True when profile env or launch string injects OPENCODE_CONFIG*."""
    env = options.get("env")
    if isinstance(env, dict):
        for key in env:
            if _CONFIG_INJECT_RE.search(str(key)):
                return True
    return bool(_CONFIG_INJECT_RE.search(launch_text))


def _rewrite_shell_launch(launch: str) -> str | None:
    """Return migrated launch command when *launch* is a safe bare-V1 launch.

    Preserves safe leading assignments such as ``DISABLE_AUTO_TITLE=true;`` and
    replaces bare ``opencode`` / ``/path/to/opencode`` (plus optional trailing
    ``exec zsh``) with ``TABBY_OPENCODE_LAUNCH``. Returns ``None`` for custom
    wrappers, flags, or unsupported shell syntax.
    """
    if any(token in launch for token in ("|", "&&", "||", "`", "$(", "\n")):
        return None
    segments = [part.strip() for part in launch.split(";") if part.strip()]
    if not segments:
        return None

    opencode_idx = next(
        (idx for idx, seg in enumerate(segments) if _BARE_OPENCODE_RE.fullmatch(seg)),
        None,
    )
    if opencode_idx is None:
        return None

    prefixes = segments[:opencode_idx]
    for prefix in prefixes:
        match = _SAFE_ASSIGN_RE.fullmatch(prefix)
        if not match or _CONFIG_INJECT_RE.search(match.group(1)):
            return None

    suffixes = segments[opencode_idx + 1 :]
    if len(suffixes) > 1 or (suffixes and not _TRAILING_SHELL_RE.fullmatch(suffixes[0])):
        return None

    prefix_str = "; ".join(prefixes)
    if prefix_str:
        return f"{prefix_str}; {TABBY_OPENCODE_LAUNCH}"
    return TABBY_OPENCODE_LAUNCH


def _classify_profile(block: ProfileBlock, lines: list[str]) -> ProfileFinding | None:
    """Classify one Tabby profile block; return None if not a V1 OpenCode launch."""
    profile = block.data
    if profile.get("type") != "local":
        return None
    options = profile.get("options")
    if not isinstance(options, dict):
        return None

    name = str(profile.get("name") or "<unnamed>")
    cwd = str(options.get("cwd") or "")
    command = str(options.get("command") or "").strip()
    raw_args = options.get("args")
    args = [str(item) for item in raw_args] if isinstance(raw_args, list) else []
    c_idx = _extract_c_arg_index(args)
    launch_text = args[c_idx] if c_idx is not None else command
    combined = f"{command} {' '.join(args)}".strip()

    if not _ANY_OPENCODE_TOKEN_RE.search(combined):
        return None
    if _MANAGED_V2_RE.search(combined):
        return None

    block_lines = lines[block.start : block.end]
    if _has_opt_out(block_lines, options, combined):
        return ProfileFinding(
            name=name,
            cwd=cwd,
            category="opted_out",
            current_launch=launch_text,
            migrated_launch="",
            reason="explicit V1 opt-out",
            block_start=block.start,
            block_end=block.end,
        )

    command_base = os.path.basename(command)
    if (
        c_idx is not None
        and command_base in _SHELL_BASENAMES
        and not _has_config_env_injection(options, launch_text)
    ):
        rewritten = _rewrite_shell_launch(launch_text)
        if rewritten is not None:
            return ProfileFinding(
                name=name,
                cwd=cwd,
                category="migratable",
                current_launch=launch_text,
                migrated_launch=rewritten,
                reason="hand-edited bare opencode launch",
                block_start=block.start,
                block_end=block.end,
            )

    return ProfileFinding(
        name=name,
        cwd=cwd,
        category="custom_wrapper",
        current_launch=launch_text or combined,
        migrated_launch="",
        reason="custom wrapper or config injection — review manually",
        block_start=block.start,
        block_end=block.end,
    )


def audit_tabby_config(config_text: str) -> AuditResult:
    """Scan *config_text* and classify profiles still launching OpenCode V1."""
    lines = config_text.splitlines(keepends=True)
    migratable: list[ProfileFinding] = []
    custom_wrappers: list[ProfileFinding] = []
    opted_out: list[ProfileFinding] = []
    for block in extract_profile_blocks(config_text):
        finding = _classify_profile(block, lines)
        if finding is None:
            continue
        if finding.category == "migratable":
            migratable.append(finding)
        elif finding.category == "custom_wrapper":
            custom_wrappers.append(finding)
        else:
            opted_out.append(finding)
    return AuditResult(migratable, custom_wrappers, opted_out)


def _yaml_single_quote(value: str) -> str:
    """Render *value* as a safe single-quoted YAML scalar."""
    return "'" + value.replace("'", "''") + "'"


def _rewrite_profile_block_args(
    block_lines: list[str], old_launch: str, new_launch: str
) -> tuple[list[str], bool]:
    """Replace only the `-c` launch arg inside one profile block."""
    updated = list(block_lines)
    for idx, line in enumerate(updated):
        stripped = line.rstrip("\r\n")
        eol = line[len(stripped) :]
        match = re.match(r"^(?P<indent>\s*)args:\s*(?P<value>.*)$", stripped)
        if not match:
            continue
        indent = match.group("indent")
        value = match.group("value").strip()
        inline_args = _parse_inline_args(value)
        if inline_args is not None:
            c_idx = _extract_c_arg_index(inline_args)
            if c_idx is not None and inline_args[c_idx] == old_launch:
                inline_args[c_idx] = new_launch
                rendered = ", ".join(_yaml_single_quote(item) for item in inline_args)
                updated[idx] = f"{indent}args: [{rendered}]{eol}"
                return updated, True
            return updated, False

        block_end = _block_end(
            [item.rstrip("\r\n") for item in updated], idx, _line_indent_len(stripped)
        )
        raw_items = updated[idx + 1 : block_end]
        parsed_args = _parse_block_args([item.rstrip("\r\n") for item in raw_items])
        c_idx = _extract_c_arg_index(parsed_args)
        if c_idx is None or parsed_args[c_idx] != old_launch:
            return updated, False

        item_seen = 0
        for rel_idx, item_line in enumerate(raw_items):
            item_stripped = item_line.rstrip("\r\n")
            item_eol = item_line[len(item_stripped) :]
            item_match = re.match(r"^(?P<prefix>\s*-\s*)(?P<val>.+?)\s*$", item_stripped)
            if not item_match:
                continue
            if item_seen == c_idx and _normalise_yaml_scalar(item_match.group("val")) == old_launch:
                updated[idx + 1 + rel_idx] = (
                    f"{item_match.group('prefix')}{_yaml_single_quote(new_launch)}{item_eol}"
                )
                return updated, True
            item_seen += 1
        return updated, False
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
    # Apply from bottom to top so earlier line indices remain stable.
    for finding in sorted(audit.migratable, key=lambda item: item.block_start, reverse=True):
        slice_lines = lines[finding.block_start : finding.block_end]
        new_slice, changed = _rewrite_profile_block_args(
            slice_lines, finding.current_launch, finding.migrated_launch
        )
        if changed:
            lines[finding.block_start : finding.block_end] = new_slice
            migrated.append(finding)

    migrated.reverse()
    updated_text = "".join(lines)
    validate_yaml_document(updated_text)
    return updated_text, migrated, audit.custom_wrappers, audit.opted_out


def _create_timestamped_backup(config_path: str) -> str:
    """Create a timestamped backup beside *config_path* preserving permissions."""
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    backup_path = f"{config_path}.v1-tabby-backup-{stamp}"
    shutil.copy2(config_path, backup_path)
    return backup_path


def _print_audit(audit: AuditResult, fmt: str) -> None:
    total = len(audit.migratable) + len(audit.custom_wrappers)
    if fmt == "json":
        payload = {
            "v1_count": total,
            "migratable": [item._asdict() for item in audit.migratable],
            "custom_wrappers": [item._asdict() for item in audit.custom_wrappers],
            "opted_out": [item._asdict() for item in audit.opted_out],
        }
        print(json.dumps(payload, indent=2))
        return

    if total == 0:
        if fmt == "text":
            print("0 Tabby profiles still launch V1.")
        return

    if fmt == "summary":
        print(
            f"{total} Tabby profile(s) still launch V1 "
            f"({len(audit.migratable)} migratable, {len(audit.custom_wrappers)} custom wrapper)"
        )
    else:
        print(f"{total} Tabby profile(s) still launch V1:")
    for item in audit.migratable:
        loc = f" ({item.cwd})" if item.cwd else ""
        print(f"  - {item.name}{loc} [migratable]")
    for item in audit.custom_wrappers:
        loc = f" ({item.cwd})" if item.cwd else ""
        print(f"  - {item.name}{loc} [custom wrapper — review manually]")
    if audit.migratable:
        print("  Hint: aidevops opencode-runtime migrate-tabby --dry-run")


def main(argv: list[str] | None = None) -> int:
    """CLI entry point."""
    parser = argparse.ArgumentParser(
        description="Audit and migrate custom Tabby profiles that still launch OpenCode V1"
    )
    parser.add_argument("--tabby-config", default="", help="Path to Tabby config.yaml")
    sub = parser.add_subparsers(dest="command", required=True)

    p_audit = sub.add_parser("audit", help="Report Tabby profiles still launching V1")
    p_audit.add_argument("--format", choices=("text", "summary", "json"), default="text")

    p_migrate = sub.add_parser("migrate", help="Migrate safe custom V1 profiles to aidevops launcher")
    p_migrate.add_argument("--dry-run", action="store_true", help="Preview without modifying config")

    args = parser.parse_args(argv)
    config_path = args.tabby_config or default_tabby_config_path()
    if not os.path.isfile(config_path) or os.path.islink(config_path):
        if args.command == "audit":
            if args.format == "json":
                print(json.dumps({"v1_count": 0, "migratable": [], "custom_wrappers": [], "opted_out": []}))
            return 0
        print(f"Tabby config not found: {config_path}", file=sys.stderr)
        return 1

    config_text = load_yaml_simple(config_path)
    if args.command == "audit":
        _print_audit(audit_tabby_config(config_text), args.format)
        return 0

    updated_text, migrated, wrappers, opted_out = migrate_tabby_config(config_text)
    if args.dry_run:
        if not migrated and not wrappers:
            print("Dry run: 0 Tabby profiles need migration.")
            return 0
        print(f"Dry run: {len(migrated)} profile(s) would be migrated:")
        for item in migrated:
            loc = f" ({item.cwd})" if item.cwd else ""
            print(f"  ~ {item.name}{loc}")
            print(f"      before: {item.current_launch}")
            print(f"      after:  {item.migrated_launch}")
        if wrappers:
            print(f"Needs manual review ({len(wrappers)} custom wrapper profile(s), left untouched):")
            for item in wrappers:
                loc = f" ({item.cwd})" if item.cwd else ""
                print(f"  ! {item.name}{loc}: {item.current_launch}")
        if opted_out:
            print(f"Opted out ({len(opted_out)} profile(s) kept on V1).")
        return 0

    if not migrated:
        print("0 migratable Tabby profiles found; config.yaml unchanged.")
        if wrappers:
            print(f"Needs manual review ({len(wrappers)} custom wrapper profile(s), left untouched):")
            for item in wrappers:
                loc = f" ({item.cwd})" if item.cwd else ""
                print(f"  ! {item.name}{loc}: {item.current_launch}")
        return 0

    backup_path = _create_timestamped_backup(config_path)
    save_yaml(config_path, updated_text)
    print(f"Backup written: {backup_path}")
    print(f"Migrated {len(migrated)} Tabby profile(s) to V2-aware launcher:")
    for item in migrated:
        loc = f" ({item.cwd})" if item.cwd else ""
        print(f"  ~ {item.name}{loc}")
    if wrappers:
        print(f"Needs manual review ({len(wrappers)} custom wrapper profile(s), left untouched):")
        for item in wrappers:
            loc = f" ({item.cwd})" if item.cwd else ""
            print(f"  ! {item.name}{loc}: {item.current_launch}")
    print("Restart Tabby for migrated profiles to take effect.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
