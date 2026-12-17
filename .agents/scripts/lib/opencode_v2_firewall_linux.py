#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Linux nftables and UFW backend operations for the opt-in opencode2 host firewall (GH#43200)."""

from __future__ import annotations

from pathlib import Path
import re
import subprocess  # nosec B404 -- type annotation for CompletedProcess only
from typing import Protocol

from opencode_v2_firewall_rules import (
    NFT_TABLE_NAME,
    SCHEMA,
    UFW_COMMENT,
    _atomic_write,
    _refuse_symlinks,
    parse_ufw_tagged_rule_numbers,
    render_nft_rules,
    render_ufw_commands,
    require,
)


class _LinuxHost(Protocol):
    nft_file: Path

    def run(self, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]: ...
    def which(self, tool: str) -> str | None: ...
    def is_root(self) -> bool: ...
    def require_root(self, action: str) -> None: ...
    def validate_syntax(self, cmd: list[str], content: str) -> None: ...
    def load_config(self) -> dict[str, object] | None: ...
    def save_config(self, payload: dict[str, object]) -> None: ...
    def audit(self, action: str, detail: str) -> None: ...
    def status(self) -> dict[str, object]: ...


def enable_nft(host: _LinuxHost, port: int, mesh_if: str, dry_run: bool) -> dict[str, object]:
    rules = render_nft_rules(port, mesh_if)
    cmds = [f"nft -c -f {host.nft_file}", f"nft -f {host.nft_file}"]
    if dry_run:
        return {
            "dry_run": True, "action": "enable", "backend": "nft", "port": port,
            "interface": mesh_if, "rule_file": str(host.nft_file), "rules": rules, "commands": cmds,
        }
    host.require_root("enable")
    host.validate_syntax(["nft", "-c", "-f"], rules)
    _atomic_write(host.nft_file, rules, 0o644)
    if host.run("nft", "list", "table", "inet", NFT_TABLE_NAME, check=False).returncode == 0:
        host.run("nft", "delete", "table", "inet", NFT_TABLE_NAME, check=True)
    host.run("nft", "-f", str(host.nft_file), check=True)
    host.save_config({"schema": SCHEMA, "enabled": True, "backend": "nft", "port": port, "interface": mesh_if})
    host.audit("enable", f"backend=nft port={port} interface={mesh_if}")
    return dict(host.status(), applied=True)


def disable_nft(host: _LinuxHost, dry_run: bool) -> dict[str, object]:
    has_file = host.nft_file.exists()
    cmds = [f"nft delete table inet {NFT_TABLE_NAME}"]
    if dry_run:
        return {"dry_run": True, "action": "disable", "backend": "nft", "would_remove_file": has_file, "commands": cmds}
    host.require_root("disable")
    removed_table = host.run("nft", "delete", "table", "inet", NFT_TABLE_NAME, check=False).returncode == 0
    if has_file:
        _refuse_symlinks(host.nft_file)
        host.nft_file.unlink(missing_ok=True)
    prev = host.load_config()
    if prev:
        host.save_config({**prev, "enabled": False})
    host.audit("disable", "backend=nft table_removed")
    return dict(host.status(), removed=bool(removed_table or has_file))


def _remove_ufw_tagged_rules(host: _LinuxHost) -> int:
    res = host.run("ufw", "status", "numbered", check=False)
    if res.returncode != 0:
        return 0
    nums = parse_ufw_tagged_rule_numbers(res.stdout)
    for num in nums:
        host.run("ufw", "--force", "delete", str(num), check=True)
    return len(nums)


def enable_ufw(host: _LinuxHost, port: int, mesh_if: str, dry_run: bool) -> dict[str, object]:
    if dry_run:
        cmds = render_ufw_commands(port, mesh_if, has_existing_rules=True)
        return {
            "dry_run": True, "action": "enable", "backend": "ufw", "port": port,
            "interface": mesh_if, "commands": [" ".join(c) for c in cmds],
        }
    host.require_root("enable")
    status_res = host.run("ufw", "status", "numbered", check=True)
    require(
        "Status: active" in status_res.stdout,
        "UFW is inactive; enable UFW first (`sudo ufw enable`) or pass `--backend nft`",
    )
    _remove_ufw_tagged_rules(host)
    post_status = host.run("ufw", "status", "numbered", check=True)
    has_existing = bool(re.search(r"^\[\s*1\s*\]", post_status.stdout, re.MULTILINE))
    for cmd in render_ufw_commands(port, mesh_if, has_existing_rules=has_existing):
        host.run(*cmd, check=True)
    host.save_config({"schema": SCHEMA, "enabled": True, "backend": "ufw", "port": port, "interface": mesh_if})
    host.audit("enable", f"backend=ufw port={port} interface={mesh_if}")
    return dict(host.status(), applied=True)


def disable_ufw(host: _LinuxHost, dry_run: bool) -> dict[str, object]:
    if dry_run:
        return {
            "dry_run": True, "action": "disable", "backend": "ufw",
            "commands": [f"Delete ufw rules tagged with comment '{UFW_COMMENT}'"],
        }
    host.require_root("disable")
    removed_count = _remove_ufw_tagged_rules(host)
    prev = host.load_config()
    if prev:
        host.save_config({**prev, "enabled": False})
    host.audit("disable", f"backend=ufw removed={removed_count}")
    return dict(host.status(), removed=removed_count > 0, removed_count=removed_count)


def probe_nft_loaded(host: _LinuxHost) -> bool | None:
    if not host.which("nft"):
        return None
    res = host.run("nft", "list", "table", "inet", NFT_TABLE_NAME, check=False)
    if res.returncode == 0:
        return True
    err_lower = (res.stderr or "").lower()
    if (not host.is_root()) or "operation not permitted" in err_lower or "permission denied" in err_lower:
        return None
    return False


def probe_ufw_loaded(host: _LinuxHost) -> bool | None:
    if not host.which("ufw"):
        return None
    res = host.run("ufw", "status", "numbered", check=False)
    if res.returncode != 0:
        return None
    if "Status: active" not in res.stdout:
        return False
    return bool(parse_ufw_tagged_rule_numbers(res.stdout))
