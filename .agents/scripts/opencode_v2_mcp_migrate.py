#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Audit and migrate user-defined OpenCode V1 MCP servers into isolated V2 config (GH#42530)."""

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

from opencode_v2_jsonc import resolve_v1_opencode_config  # noqa: E402
from opencode_v2_mcp_audit import (  # noqa: E402
    atomic_write_json_private,
    create_backup,
    describe_loopback_service_error,
    diff_v1_user_mcps,
    load_loopback_service,
    load_registry_mcp_names,
    probe_local_mcp_connect,
    read_regular_json,
    server_kind,
    uses_aidevops_secret,
)
from opencode_v2_mcp_schema import mcp_server_to_v1, mcp_server_to_v2  # noqa: E402

__all__ = [
    "diff_v1_user_mcps",
    "load_registry_mcp_names",
    "mcp_server_to_v1",
    "mcp_server_to_v2",
]


def _v2_root() -> Path:
    return Path(
        os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT", "").strip()
        or str(Path.home() / ".aidevops" / "runtimes" / "opencode-v2")
    ).expanduser()


def _default_v2_config() -> Path:
    explicit = os.environ.get("AIDEVOPS_OPENCODE_V2_CONFIG", "").strip()
    if explicit:
        return Path(explicit).expanduser()
    cfg_dir = os.environ.get("AIDEVOPS_OPENCODE_V2_CONFIG_DIR", "").strip()
    if cfg_dir:
        return Path(cfg_dir).expanduser() / "opencode.json"
    cfg_home = os.environ.get("AIDEVOPS_OPENCODE_V2_CONFIG_HOME", "").strip()
    if cfg_home:
        return Path(cfg_home).expanduser() / "opencode" / "opencode.json"
    return _v2_root() / "config" / "opencode" / "opencode.json"


def _default_v2_service_json() -> Path:
    state_home = os.environ.get("AIDEVOPS_OPENCODE_V2_STATE_HOME", "").strip()
    if state_home:
        return Path(state_home).expanduser() / "opencode" / "service.json"
    return _v2_root() / "state" / "opencode" / "service.json"


def _print_audit(
    missing: dict[str, dict[str, Any]], collisions: list[str], fmt: str
) -> None:
    if fmt == "json":
        payload = {
            "missing_count": len(missing),
            "missing": [
                {"name": n, "type": server_kind(e), "uses_aidevops_secret": uses_aidevops_secret(e)}
                for n, e in missing.items()
            ],
            "collisions": collisions,
        }
        print(json.dumps(payload, indent=2))
        return
    if not missing:
        if fmt == "text":
            print("0 user-defined V1 MCP servers missing from V2.")
        return
    if fmt == "summary":
        names = ", ".join(f"{n} ({server_kind(e)})" for n, e in missing.items())
        print(f"{len(missing)} user V1 MCP server(s) missing in V2: {names}")
        print("  Hint: aidevops opencode-runtime migrate-mcp --dry-run")
        return
    print(f"{len(missing)} user-defined V1 MCP server(s) missing from V2:")
    for name, entry in missing.items():
        notes = [
            note
            for cond, note in (
                (server_kind(entry) == "remote", "remote — sign in via /mcps after migration"),
                (uses_aidevops_secret(entry), "uses aidevops secret"),
            )
            if cond
        ]
        suffix = f" ({'; '.join(notes)})" if notes else ""
        print(f"  - {name} [{server_kind(entry)}]{suffix}")
    if collisions:
        print(f"Skipped namespace collision(s): {', '.join(collisions)}")
    print("Hint: aidevops opencode-runtime migrate-mcp --dry-run")


def _probe_migrated_locals(local_servers: list[str], service_path: Path) -> None:
    service = load_loopback_service(service_path)
    if service is None:
        msg = describe_loopback_service_error(service_path, "probing local MCP connections")
        print(msg if "non-loopback host" in msg else "V2 service offline — start/restart opencode2 to verify local MCP connections.")
        return
    base_url, headers = service
    print("Local MCP connection probe (connect -> disconnect):")
    for name in local_servers:
        print(f"  - {name}: {probe_local_mcp_connect(name, base_url, headers)}")


def _merge_selected_servers(
    v2_path: Path,
    selected: dict[str, dict[str, Any]],
    service_path: Path,
    no_test: bool,
) -> int:
    if v2_path.is_symlink():
        print(f"Refusing symlink V2 config: {v2_path}", file=sys.stderr)
        return 1
    v2_cfg = read_regular_json(v2_path)
    if v2_path.is_file() and v2_cfg is None:
        print(f"Refusing to overwrite invalid JSON V2 config: {v2_path}", file=sys.stderr)
        return 1
    v2_cfg = v2_cfg or {}
    if v2_path.is_file():
        print(f"Backup written: {create_backup(v2_path)}")

    mcp_section = v2_cfg.get("mcp") if isinstance(v2_cfg.get("mcp"), dict) else {}
    servers = mcp_section.get("servers") if isinstance(mcp_section.get("servers"), dict) else {}
    remote_servers: list[str] = []
    local_servers: list[str] = []
    for name, entry in selected.items():
        converted = mcp_server_to_v2(entry)
        servers[name] = converted
        (remote_servers if converted.get("type") == "remote" else local_servers).append(name)

    mcp_section["servers"] = servers
    v2_cfg["mcp"] = mcp_section
    atomic_write_json_private(v2_path, v2_cfg)

    print(f"Migrated {len(selected)} user V1 MCP server(s) into V2 config (mcp.servers):")
    for name in selected:
        print(f"  + {name} [{server_kind(selected[name])}]")
    if remote_servers:
        print("Remote MCP servers requiring sign-in via /mcps in V2:")
        for name in remote_servers:
            print(f"  - {name} (needs_auth)")
    if local_servers and not no_test:
        _probe_migrated_locals(local_servers, service_path)
    return 0


def _run_migrate(
    args: argparse.Namespace,
    v2_path: Path,
    service_path: Path,
    missing: dict[str, dict[str, Any]],
    collisions: list[str],
) -> int:
    selected = {k: v for k, v in missing.items() if not args.name or k in set(args.name)}
    if args.name and not selected:
        unknown = sorted(set(args.name) - set(missing.keys()))
        print(f"No missing user V1 MCP server matched: {', '.join(unknown)}", file=sys.stderr)
        return 1
    if not selected:
        print("0 user V1 MCP servers need migration; V2 config unchanged.")
        return 0
    if args.dry_run:
        print(f"Dry run: {len(selected)} user V1 MCP server(s) would be merged into {v2_path}:")
        for name, entry in selected.items():
            print(f"  + {name} [{server_kind(entry)}]")
        if collisions:
            print(f"Skipped namespace collision(s): {', '.join(collisions)}")
        return 0
    return _merge_selected_servers(v2_path, selected, service_path, args.no_test)


def _parse_args(argv: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Audit and migrate user-defined OpenCode V1 MCP servers into isolated V2 config"
    )
    parser.add_argument("--v1-config", default="", help="Path to V1 opencode.json")
    parser.add_argument("--v2-config", default="", help="Path to V2 opencode.json")
    parser.add_argument("--registry", default="", help="Path to mcp-registry.mjs")
    parser.add_argument("--service-json", default="", help="Path to V2 service.json")
    sub = parser.add_subparsers(dest="command", required=True)
    p_audit = sub.add_parser("audit", help="Report user V1 MCP servers missing in V2")
    p_audit.add_argument("--format", choices=("text", "summary", "json"), default="text")
    p_mig = sub.add_parser("migrate", help="Merge missing user V1 MCP servers into V2 mcp.servers")
    p_mig.add_argument("--dry-run", action="store_true", help="Preview without modifying V2 config")
    p_mig.add_argument("--name", action="append", default=[], help="Migrate only specific server name(s)")
    p_mig.add_argument("--no-test", action="store_true", help="Skip live local MCP connect/disconnect probe")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    """CLI entry point."""
    args = _parse_args(argv)
    v1_path = resolve_v1_opencode_config(args.v1_config)
    v2_path = Path(args.v2_config).expanduser() if args.v2_config else _default_v2_config()
    reg_path = Path(args.registry).expanduser() if args.registry else None
    service_path = Path(args.service_json).expanduser() if args.service_json else _default_v2_service_json()
    missing, collisions = diff_v1_user_mcps(v1_path, v2_path, load_registry_mcp_names(reg_path))
    if args.command == "audit":
        _print_audit(missing, collisions, args.format)
        return 0
    return _run_migrate(args, v2_path, service_path, missing, collisions)


if __name__ == "__main__":
    sys.exit(main())
