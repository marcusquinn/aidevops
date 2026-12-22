#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Audit and migrate allowlisted OpenCode V1 display preferences into isolated V2 cli.json (GH#43490)."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import sys
from typing import Any

_LIB_DIR = str(Path(__file__).resolve().parent / "lib")
if _LIB_DIR not in sys.path:
    sys.path.insert(0, _LIB_DIR)

from opencode_v2_display_plan import (  # noqa: E402
    SPECIALIST_HINT,
    V2_CLI_SCHEMA_URL,
    compute_display_plan,
    describe_additions,
    detect_tabby_env,
)
from opencode_v2_mcp_audit import (  # noqa: E402
    atomic_write_json_private,
    create_backup,
    read_regular_json,
)


def default_v2_cli_config() -> Path:
    """Resolve the isolated OpenCode V2 cli.json path."""
    cfg_dir = os.environ.get("AIDEVOPS_OPENCODE_V2_CONFIG_DIR", "").strip()
    if cfg_dir:
        return Path(cfg_dir).expanduser() / "cli.json"
    cfg_home = os.environ.get("AIDEVOPS_OPENCODE_V2_CONFIG_HOME", "").strip()
    if cfg_home:
        return Path(cfg_home).expanduser() / "opencode" / "cli.json"
    root = Path(
        os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT", "").strip()
        or str(Path.home() / ".aidevops" / "runtimes" / "opencode-v2")
    ).expanduser()
    return root / "config" / "opencode" / "cli.json"


def _print_audit(plan: dict[str, Any], fmt: str) -> None:
    items = describe_additions(plan["additions"])
    if fmt == "json":
        print(json.dumps(plan, indent=2))
        return
    if not items:
        if fmt == "text":
            print(f"0 display preferences pending for V2 ({plan['v2_cli_path']}).")
        return
    if fmt == "summary":
        print(f"{len(items)} display preference(s) available for V2 cli.json: {', '.join(items)}")
        print("  Hint: aidevops opencode-runtime migrate-display --dry-run")
        return
    print(f"Target V2 terminal config: {plan['v2_cli_path']}")
    print(f"Detected sources: {', '.join(plan['sources']) if plan['sources'] else 'none'}")
    print(f"Tabby single-tab-row option: {'enabled (tabs.mode = off)' if plan['is_tabby'] else 'off (non-Tabby terminal)'}")
    print(f"{len(items)} display preference(s) would be added:")
    for line in items:
        print(f"  + {line}")
    if plan["preserved"]:
        print(f"Preserved existing V2 keys: {', '.join(plan['preserved'])}")
    print(f"Shift+Tab specialist list (separate setting): {plan['specialist_hint']}")
    print("Hint: aidevops opencode-runtime migrate-display --dry-run")


def _confirm_apply(v2_cli_path: Path) -> bool:
    if not sys.stdin.isatty():
        print("Non-interactive stdin: rerun with --yes to apply or --dry-run to preview.", file=sys.stderr)
        return False
    try:
        answer = input(f"Write previewed display preferences to {v2_cli_path}? [y/N] ").strip().lower()
    except EOFError:
        return False
    return answer in ("y", "yes")


def _apply_plan(v2_cli_path: Path, additions: dict[str, dict[str, Any]]) -> int:
    # #aidevops:trust-boundary: refuse symlinks and malformed existing JSON.
    if v2_cli_path.is_symlink():
        print(f"Refusing symlink V2 cli.json: {v2_cli_path}", file=sys.stderr)
        return 1
    existing = read_regular_json(v2_cli_path)
    if v2_cli_path.is_file() and existing is None:
        print(f"Refusing to overwrite invalid JSON V2 cli.json: {v2_cli_path}", file=sys.stderr)
        return 1
    merged: dict[str, Any] = dict(existing) if existing else {"$schema": V2_CLI_SCHEMA_URL}
    if v2_cli_path.is_file():
        print(f"Backup written: {create_backup(v2_cli_path)}")
    for section, values in additions.items():
        current = merged.get(section)
        section_map = dict(current) if isinstance(current, dict) else {}
        for key, val in values.items():
            section_map.setdefault(key, val)
        merged[section] = section_map
    atomic_write_json_private(v2_cli_path, merged)
    print(f"Updated V2 terminal config: {v2_cli_path}")
    for line in describe_additions(additions):
        print(f"  + {line}")
    print(f"Shift+Tab specialist list (separate setting): {SPECIALIST_HINT}")
    return 0


def _run_migrate(args: argparse.Namespace, plan: dict[str, Any], v2_cli_path: Path) -> int:
    additions = plan["additions"]
    if not additions:
        print(f"0 display preferences need migration; {v2_cli_path} unchanged.")
        print(f"Shift+Tab specialist list (separate setting): {SPECIALIST_HINT}")
        return 0
    _print_audit(plan, "text")
    if args.dry_run:
        print("Dry run: no files were written.")
        return 0
    if not args.yes and not _confirm_apply(v2_cli_path):
        print("Declined: both V1 and V2 configurations left unchanged.")
        return 0
    return _apply_plan(v2_cli_path, additions)


def _parse_args(argv: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Audit and migrate allowlisted OpenCode V1 display preferences into isolated V2 cli.json"
    )
    parser.add_argument("--v1-config-dir", default="", help="Path to global V1 ~/.config/opencode directory")
    parser.add_argument("--v2-cli-config", default="", help="Path to isolated V2 cli.json")
    tabby_group = parser.add_mutually_exclusive_group()
    tabby_group.add_argument("--tabby", dest="tabby", action="store_true", default=None, help="Include Tabby single-tab-row (tabs.mode=off)")
    tabby_group.add_argument("--no-tabby", dest="tabby", action="store_false", help="Do not suggest tabs.mode=off")
    sub = parser.add_subparsers(dest="command", required=True)
    p_audit = sub.add_parser("audit", help="Report allowlisted V1 display preferences missing in V2 cli.json")
    p_audit.add_argument("--format", choices=("text", "summary", "json"), default="text")
    p_mig = sub.add_parser("migrate", help="Preview or merge allowlisted V1 display preferences into V2 cli.json")
    p_mig.add_argument("--dry-run", action="store_true", help="Preview changes without writing")
    p_mig.add_argument("--yes", "-y", action="store_true", help="Apply without interactive prompt")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    """CLI entry point."""
    args = _parse_args(argv)
    v1_dir = Path(args.v1_config_dir).expanduser() if args.v1_config_dir else (Path.home() / ".config" / "opencode")
    v2_cli_path = Path(args.v2_cli_config).expanduser() if args.v2_cli_config else default_v2_cli_config()
    plan = compute_display_plan(v1_dir, v2_cli_path, detect_tabby_env(args.tabby))
    if args.command == "audit":
        _print_audit(plan, args.format)
        return 0
    return _run_migrate(args, plan, v2_cli_path)


if __name__ == "__main__":
    sys.exit(main())
