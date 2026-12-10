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
import shutil
import sys

from tabby_v1_launch_rewrite import (
    KEEP_V1_MARKER,
    AuditResult,
    ProfileFinding,
    audit_tabby_config,
    migrate_tabby_config,
)
from tabby_yaml_helpers import load_yaml_simple, save_yaml

__all__ = [
    "AuditResult",
    "KEEP_V1_MARKER",
    "ProfileFinding",
    "audit_tabby_config",
    "default_tabby_config_path",
    "migrate_tabby_config",
]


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


def _create_timestamped_backup(config_path: str) -> str:
    """Create a timestamped backup beside *config_path* preserving permissions."""
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    backup_path = f"{config_path}.v1-tabby-backup-{stamp}"
    shutil.copy2(config_path, backup_path)
    return backup_path


def _format_loc(item: ProfileFinding) -> str:
    return f" ({item.cwd})" if item.cwd else ""


def _print_wrappers(wrappers: list[ProfileFinding]) -> None:
    if not wrappers:
        return
    print(f"Needs manual review ({len(wrappers)} custom wrapper profile(s), left untouched):")
    for item in wrappers:
        print(f"  ! {item.name}{_format_loc(item)}: {item.current_launch}")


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
        print(f"  - {item.name}{_format_loc(item)} [migratable]")
    for item in audit.custom_wrappers:
        print(f"  - {item.name}{_format_loc(item)} [custom wrapper — review manually]")
    if audit.migratable:
        print("  Hint: aidevops opencode-runtime migrate-tabby --dry-run")


def _print_dry_run(
    migrated: list[ProfileFinding],
    wrappers: list[ProfileFinding],
    opted_out: list[ProfileFinding],
) -> int:
    if not migrated and not wrappers:
        print("Dry run: 0 Tabby profiles need migration.")
        return 0
    print(f"Dry run: {len(migrated)} profile(s) would be migrated:")
    for item in migrated:
        print(f"  ~ {item.name}{_format_loc(item)}")
        print(f"      before: {item.current_launch}")
        print(f"      after:  {item.migrated_launch}")
    _print_wrappers(wrappers)
    if opted_out:
        print(f"Opted out ({len(opted_out)} profile(s) kept on V1).")
    return 0


def _apply_migration(config_path: str, config_text: str, dry_run: bool) -> int:
    updated_text, migrated, wrappers, opted_out = migrate_tabby_config(config_text)
    if dry_run:
        return _print_dry_run(migrated, wrappers, opted_out)
    if not migrated:
        print("0 migratable Tabby profiles found; config.yaml unchanged.")
        _print_wrappers(wrappers)
        return 0
    backup_path = _create_timestamped_backup(config_path)
    save_yaml(config_path, updated_text)
    print(f"Backup written: {backup_path}")
    print(f"Migrated {len(migrated)} Tabby profile(s) to V2-aware launcher:")
    for item in migrated:
        print(f"  ~ {item.name}{_format_loc(item)}")
    _print_wrappers(wrappers)
    print("Restart Tabby for migrated profiles to take effect.")
    return 0


def _parse_args(argv: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Audit and migrate custom Tabby profiles that still launch OpenCode V1"
    )
    parser.add_argument("--tabby-config", default="", help="Path to Tabby config.yaml")
    sub = parser.add_subparsers(dest="command", required=True)
    p_audit = sub.add_parser("audit", help="Report Tabby profiles still launching V1")
    p_audit.add_argument("--format", choices=("text", "summary", "json"), default="text")
    p_migrate = sub.add_parser("migrate", help="Migrate safe custom V1 profiles to aidevops launcher")
    p_migrate.add_argument("--dry-run", action="store_true", help="Preview without modifying config")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    """CLI entry point."""
    args = _parse_args(argv)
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
    return _apply_migration(config_path, config_text, args.dry_run)


if __name__ == "__main__":
    sys.exit(main())
