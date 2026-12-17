#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""macOS pf backend operations for the opt-in opencode2 host firewall helper (GH#43200)."""

from __future__ import annotations

from datetime import datetime, timezone
from pathlib import Path
import subprocess  # nosec B404 -- type annotation for CompletedProcess only
from typing import Protocol

from opencode_v2_firewall_rules import (
    PF_ANCHOR_NAME,
    PF_BEGIN_MARKER,
    SCHEMA,
    _TOKEN_RE,
    _atomic_write,
    _refuse_symlinks,
    is_valid_pf_token,
    render_pf_anchor,
    strip_pf_managed_block,
    upsert_pf_managed_block,
)


class _PfHost(Protocol):
    pf_conf: Path
    pf_anchor: Path

    def run(self, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]: ...
    def which(self, tool: str) -> str | None: ...
    def require_root(self, action: str) -> None: ...
    def validate_syntax(self, cmd: list[str], content: str) -> None: ...
    def load_config(self) -> dict[str, object] | None: ...
    def save_config(self, payload: dict[str, object]) -> None: ...
    def audit(self, action: str, detail: str) -> None: ...
    def status(self) -> dict[str, object]: ...


def _read_pf_conf(host: _PfHost) -> str:
    if host.pf_conf.exists() or host.pf_conf.is_symlink():
        _refuse_symlinks(host.pf_conf)
    return host.pf_conf.read_text(encoding="utf-8") if host.pf_conf.is_file() else ""


def _backup_pf_conf(host: _PfHost, existing_conf: str) -> str:
    if not (host.pf_conf.is_file() and PF_BEGIN_MARKER not in existing_conf):
        return ""
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    backup = host.pf_conf.with_name(f"{host.pf_conf.name}.aidevops-backup-{stamp}")
    _atomic_write(backup, existing_conf, 0o644)
    return str(backup)


def enable_pf(host: _PfHost, port: int, mesh_if: str, dry_run: bool) -> dict[str, object]:
    anchor_text = render_pf_anchor(port, mesh_if)
    existing_conf = _read_pf_conf(host)
    updated_conf = upsert_pf_managed_block(existing_conf, host.pf_anchor)
    preview_cmds = [
        f"pfctl -nf {host.pf_anchor}",
        f"pfctl -nf {host.pf_conf}",
        f"pfctl -f {host.pf_conf}",
        "pfctl -E",
    ]
    if dry_run:
        return {
            "dry_run": True, "action": "enable", "backend": "pf", "port": port,
            "interface": mesh_if, "anchor_file": str(host.pf_anchor),
            "pf_conf": str(host.pf_conf), "rules": anchor_text, "commands": preview_cmds,
        }
    host.require_root("enable")
    host.validate_syntax(["pfctl", "-nf"], anchor_text)
    backup_path = _backup_pf_conf(host, existing_conf)
    had_anchor = host.pf_anchor.is_file()
    _atomic_write(host.pf_anchor, anchor_text, 0o644)
    try:
        host.validate_syntax(["pfctl", "-nf"], updated_conf)
    except Exception:
        if not had_anchor:
            host.pf_anchor.unlink(missing_ok=True)
        raise
    _atomic_write(host.pf_conf, updated_conf, 0o644)
    host.run("pfctl", "-f", str(host.pf_conf), check=True)
    enable_res = host.run("pfctl", "-E", check=True)
    token_match = _TOKEN_RE.search((enable_res.stdout or "") + "\n" + (enable_res.stderr or ""))
    pf_token = token_match.group(1) if token_match else ""
    prev = host.load_config() or {}
    prev_token = str(prev.get("pf_token") or "")
    if pf_token and prev_token != pf_token and is_valid_pf_token(prev_token):
        host.run("pfctl", "-X", prev_token, check=False)
    cfg: dict[str, object] = {
        "schema": SCHEMA, "enabled": True, "backend": "pf", "port": port,
        "interface": mesh_if, "pf_token": pf_token or prev_token,
        "backup": backup_path or str(prev.get("backup") or ""),
    }
    host.save_config(cfg)
    host.audit("enable", f"backend=pf port={port} interface={mesh_if}")
    return dict(host.status(), applied=True, backup=cfg["backup"])


def disable_pf(host: _PfHost, dry_run: bool) -> dict[str, object]:
    existing_conf = _read_pf_conf(host)
    has_block = PF_BEGIN_MARKER in existing_conf
    has_anchor = host.pf_anchor.exists()
    prev = host.load_config() or {}
    pf_token = str(prev.get("pf_token") or "")
    cmds = [f"pfctl -a {PF_ANCHOR_NAME} -F all", f"pfctl -f {host.pf_conf}"]
    if is_valid_pf_token(pf_token):
        cmds.append(f"pfctl -X {pf_token}")
    if dry_run:
        return {
            "dry_run": True, "action": "disable", "backend": "pf",
            "would_remove_anchor": has_anchor, "would_strip_pf_conf_block": has_block,
            "commands": cmds,
        }
    host.require_root("disable")
    host.run("pfctl", "-a", PF_ANCHOR_NAME, "-F", "all", check=False)
    if has_block:
        cleaned = strip_pf_managed_block(existing_conf)
        host.validate_syntax(["pfctl", "-nf"], cleaned)
        _atomic_write(host.pf_conf, cleaned, 0o644)
    if has_anchor:
        _refuse_symlinks(host.pf_anchor)
        host.pf_anchor.unlink(missing_ok=True)
    if host.pf_conf.is_file():
        host.run("pfctl", "-f", str(host.pf_conf), check=False)
    if is_valid_pf_token(pf_token):
        host.run("pfctl", "-X", pf_token, check=False)
    if prev:
        host.save_config({**prev, "enabled": False, "pf_token": ""})
    host.audit("disable", "backend=pf anchor_removed")
    return dict(host.status(), removed=bool(has_anchor or has_block))


def probe_pf_loaded(host: _PfHost) -> bool | None:
    if not host.which("pfctl"):
        return None
    info_res = host.run("pfctl", "-s", "info", check=False)
    if info_res.returncode != 0:
        return None
    if "Status: Enabled" not in info_res.stdout:
        return False
    res = host.run("pfctl", "-a", PF_ANCHOR_NAME, "-sr", check=False)
    return bool(res.stdout.strip()) if res.returncode == 0 else None
