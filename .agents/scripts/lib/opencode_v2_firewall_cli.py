#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""CLI formatting, confirmation, and argument parsing for opencode2 firewall (GH#43200)."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import pwd
import shutil
import subprocess  # nosec B404 -- fixed argv audit logger execution
import sys
from typing import Protocol

from opencode_v2_firewall_rules import require


def resolve_user_home(explicit: str | None = None) -> Path:
    if explicit:
        return Path(explicit).expanduser()
    sudo_user = os.environ.get("SUDO_USER", "").strip()
    if sudo_user and sudo_user != "root" and hasattr(os, "geteuid") and os.geteuid() == 0:
        try:
            return Path(pwd.getpwnam(sudo_user).pw_dir)
        except KeyError:
            pass
    return Path.home()


def emit_audit_log(scripts_dir: Path, home: Path, is_root: bool, action: str, detail: str) -> None:
    helper = scripts_dir / "audit-log-helper.sh"
    if not (helper.is_file() and shutil.which("bash")):
        return
    cmd = ["bash", str(helper), "log", "config.change", f"opencode2 firewall {action}: {detail}"]
    run_user: str | None = None
    if is_root:
        sudo_user = os.environ.get("SUDO_USER", "").strip()
        if sudo_user and sudo_user != "root":
            try:
                pwd.getpwnam(sudo_user)
                run_user = sudo_user
            except KeyError:
                return
    try:
        subprocess.run(  # nosec B603 -- fixed argv audit logger, shell=False
            cmd, env={**os.environ, "HOME": str(home)}, user=run_user,
            capture_output=True, text=True, timeout=15, check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return


class _FirewallController(Protocol):
    def status(self) -> dict[str, object]: ...
    def enable(self, interface: str | None = None, port: int | None = None, dry_run: bool = False) -> dict[str, object]: ...
    def disable(self, dry_run: bool = False) -> dict[str, object]: ...


def format_summary(result: dict[str, object]) -> str:
    if not result.get("enabled"):
        return "disabled (aidevops opencode-runtime firewall enable --dry-run)"
    if result.get("drifted"):
        return "enabled (drift detected — re-run enable)"
    return f"enabled ({result.get('backend')}, {result.get('configured_interface')}:{result.get('configured_port')})"


def _format_status_human(result: dict[str, object]) -> str:
    state = "enabled" if result.get("enabled") else "disabled"
    loaded = result.get("rules_loaded")
    loaded_str = {True: "yes", False: "no"}.get(loaded, "unknown (run with sudo to query)") if isinstance(loaded, bool) else "unknown (run with sudo to query)"
    lines = [
        f"opencode2 firewall: {state} (backend={result['backend']}, rules_loaded={loaded_str})",
        f"  configured: port={result.get('configured_port') or 'unset'}, interface={result.get('configured_interface') or 'unset'}",
        f"  detected:   service_port={result.get('live_service_port') or 'unset'}, mesh_if={result.get('detected_mesh_interfaces') or 'none'}",
    ]
    if result.get("installed") and loaded is False:
        lines.append("  WARNING: rules are configured on disk but not currently loaded (rebooted?); re-run `sudo aidevops opencode-runtime firewall enable`")
    if result.get("drifted"):
        lines.append("  WARNING: drift detected (port or mesh interface changed); re-run `sudo aidevops opencode-runtime firewall enable`")
    if result.get("boot_persistence_note"):
        lines.append(f"  note: {result['boot_persistence_note']}")
    return "\n".join(lines)


def format_human(action: str, result: dict[str, object]) -> str:
    if result.get("dry_run"):
        lines = [f"[dry-run] opencode2 firewall {action} (backend={result['backend']}, no changes made)"]
        if result.get("rules"):
            lines.append("Rules:\n" + str(result["rules"]).rstrip())
        commands = result.get("commands")
        if isinstance(commands, list) and commands:
            lines.append("Commands:\n  " + "\n  ".join(str(c) for c in commands))
        return "\n".join(lines)
    if action == "status":
        return _format_status_human(result)
    if action == "enable":
        return f"Enabled opencode2 host firewall (backend={result['backend']}, port={result.get('configured_port')}, interface={result.get('configured_interface')})."
    return f"Disabled opencode2 host firewall (backend={result['backend']}, removed={result.get('removed')})."


def confirm_apply(action: str, preview: dict[str, object], assume_yes: bool) -> None:
    if assume_yes:
        return
    if not sys.stdin.isatty():
        raise RuntimeError(f"Refusing non-interactive firewall {action} without --yes; preview with --dry-run first")
    print(format_human(action, preview), file=sys.stderr)
    require(input(f"Apply host firewall {action}? [y/N]: ").strip().lower() in ("y", "yes"), f"Cancelled firewall {action}; no changes made")


def parse_args(argv: list[str] | None, description: str | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("action", choices=("status", "enable", "disable"))
    parser.add_argument("--interface", help="Mesh interface name (e.g. utun4, wt0, tailscale0)")
    parser.add_argument("--port", type=int, help="Override opencode2 service port (1024-65535)")
    parser.add_argument("--backend", choices=("pf", "nft", "ufw"), help="Override firewall backend")
    parser.add_argument("--dry-run", action="store_true", help="Preview rules and commands without applying")
    parser.add_argument("--yes", action="store_true", help="Skip interactive confirmation prompt")
    parser.add_argument("--json", action="store_true", help="Emit JSON output")
    parser.add_argument("--summary", action="store_true", help="Emit one-line status summary")
    return parser.parse_args(argv)


def dispatch_cli(mgr: _FirewallController, args: argparse.Namespace) -> int:
    if args.action == "status":
        result = mgr.status()
    elif args.action == "enable":
        if not args.dry_run:
            confirm_apply("enable", mgr.enable(args.interface, args.port, dry_run=True), args.yes)
        result = mgr.enable(args.interface, args.port, dry_run=args.dry_run)
    else:
        if not args.dry_run:
            confirm_apply("disable", mgr.disable(dry_run=True), args.yes)
        result = mgr.disable(dry_run=args.dry_run)
    if args.json:
        print(json.dumps(result, indent=2))
    elif args.summary and args.action == "status":
        print(format_summary(result))
    else:
        print(format_human(args.action, result))
    return 0
