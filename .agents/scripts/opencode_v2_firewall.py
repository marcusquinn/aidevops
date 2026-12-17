#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Opt-in host firewall helper for OpenCode 2 (`opencode2`) 0.0.0.0 binds (GH#43200).

Restricts inbound TCP on the isolated opencode2 service port to loopback and
the configured private-mesh interface (NetBird/Tailscale) while dropping all
other interfaces (LAN/Wi-Fi). Supports macOS `pf` (fenced anchor block in
`/etc/pf.conf`, never clobbering unrelated rules or calling global `pfctl -d`)
and Linux `nftables` (dedicated table `inet aidevops_opencode2`) or `ufw`
(comment-tagged rules). Dry-run previews require no root privileges.
"""

from __future__ import annotations

from dataclasses import dataclass
import json
import os
from pathlib import Path
import shutil
import subprocess  # nosec B404 -- fixed argv firewall/audit CLI execution
import sys
import tempfile
from urllib.parse import urlparse

_SCRIPTS_DIR = Path(__file__).absolute().parent
sys.path.insert(0, str(_SCRIPTS_DIR))
sys.path.insert(0, str(_SCRIPTS_DIR / "lib"))
from opencode_v2_firewall_cli import dispatch_cli, emit_audit_log, parse_args, resolve_user_home  # noqa: E402
from opencode_v2_firewall_linux import (  # noqa: E402
    disable_nft,
    disable_ufw,
    enable_nft,
    enable_ufw,
    probe_nft_loaded,
    probe_ufw_loaded,
)
from opencode_v2_firewall_pf import disable_pf, enable_pf, probe_pf_loaded  # noqa: E402
from opencode_v2_firewall_rules import (  # noqa: E402
    DEFAULT_PORT,
    MAX_PORT,
    MIN_PORT,
    NFT_RULE_FILE,
    NFT_TABLE_NAME,
    PF_ANCHOR_FILE,
    PF_ANCHOR_NAME,
    PF_BEGIN_MARKER,
    PF_CONF_FILE,
    PF_END_MARKER,
    SCHEMA,
    UFW_COMMENT,
    _atomic_write,
    _is_verified_macos_etc_symlink,
    _refuse_symlinks,
    parse_linux_mesh_interfaces,
    parse_macos_mesh_interfaces,
    parse_ufw_tagged_rule_numbers,
    render_nft_rules,
    render_pf_anchor,
    render_ufw_commands,
    require,
    strip_pf_managed_block,
    upsert_pf_managed_block,
    validate_interface,
    validate_port,
)
from opencode_v2_service_io import read_regular_json  # noqa: E402

__all__ = [
    "DEFAULT_PORT", "MAX_PORT", "MIN_PORT", "NFT_RULE_FILE", "NFT_TABLE_NAME",
    "PF_ANCHOR_FILE", "PF_ANCHOR_NAME", "PF_BEGIN_MARKER", "PF_CONF_FILE",
    "PF_END_MARKER", "SCHEMA", "UFW_COMMENT", "FirewallConfig", "FirewallManager",
    "_is_verified_macos_etc_symlink", "_refuse_symlinks",
    "parse_linux_mesh_interfaces", "parse_macos_mesh_interfaces",
    "parse_ufw_tagged_rule_numbers", "render_nft_rules", "render_pf_anchor",
    "render_ufw_commands", "strip_pf_managed_block", "upsert_pf_managed_block",
    "validate_interface", "validate_port",
]


def run_cmd(*args: str, check: bool = True, input_text: str | None = None) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(  # nosec B603 -- fixed argv list, shell=False
        list(args), input=input_text, capture_output=True, text=True, timeout=30, check=False
    )
    if check and result.returncode != 0:
        detail = (result.stderr or result.stdout or "").strip()
        suffix = f": {detail}" if detail else ""
        raise RuntimeError(f"{Path(args[0]).name} failed (exit {result.returncode}){suffix}")
    return result


@dataclass(frozen=True)
class FirewallConfig:
    home: Path | None = None
    platform: str | None = None
    pf_conf: Path = PF_CONF_FILE
    pf_anchor: Path = PF_ANCHOR_FILE
    nft_file: Path = NFT_RULE_FILE
    backend_override: str | None = None


class FirewallManager:
    def __init__(self, config: FirewallConfig | None = None) -> None:
        cfg = config or FirewallConfig()
        self.home = resolve_user_home(str(cfg.home) if cfg.home else None)
        self.platform = cfg.platform or sys.platform
        self.pf_conf = Path(cfg.pf_conf)
        self.pf_anchor = Path(cfg.pf_anchor)
        self.nft_file = Path(cfg.nft_file)
        self.backend_override = cfg.backend_override
        v2_root = Path(os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT") or (self.home / ".aidevops/runtimes/opencode-v2"))
        state_home = Path(os.environ.get("AIDEVOPS_OPENCODE_V2_STATE_HOME") or (v2_root / "state"))
        self.service_json = state_home / "opencode/service.json"
        self.config_file = self.home / ".config/aidevops/opencode2-firewall.json"

    def run(self, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
        return run_cmd(*args, check=check)

    def which(self, tool: str) -> str | None:
        return shutil.which(tool)

    def is_root(self) -> bool:
        return not hasattr(os, "geteuid") or os.geteuid() == 0

    def require_root(self, action: str) -> None:
        if not self.is_root():
            raise RuntimeError(
                f"Root privileges required for firewall {action}; re-run with sudo or preview with --dry-run"
            )

    def validate_syntax(self, cmd: list[str], content: str) -> None:
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", delete=False) as fh:
            tmp = Path(fh.name)
            fh.write(content)
        try:
            self.run(*cmd, str(tmp), check=True)
        finally:
            tmp.unlink(missing_ok=True)

    def resolve_backend(self) -> str:
        if self.platform == "darwin":
            require(self.backend_override in (None, "pf"), "macOS supports only the 'pf' backend")
            return "pf"
        require(self.platform == "linux", "Native Windows is unsupported; configure Windows Defender Firewall manually")
        if self.backend_override:
            require(self.backend_override in ("nft", "ufw"), f"Unsupported Linux backend: {self.backend_override}")
            return self.backend_override
        return "nft" if self.which("nft") else ("ufw" if self.which("ufw") else "nft")

    def read_service_port(self) -> int | None:
        if self.service_json.is_symlink():
            raise RuntimeError(f"Refusing symlinked service.json: {self.service_json}")
        data = read_regular_json(self.service_json)
        if not data:
            return None
        raw_port = data.get("port")
        if isinstance(raw_port, int) and not isinstance(raw_port, bool):
            return validate_port(raw_port)
        raw_url = data.get("url")
        if isinstance(raw_url, str) and raw_url.strip():
            parsed = urlparse(raw_url.strip())
            if parsed.port is not None:
                return validate_port(parsed.port)
        return None

    def detect_mesh_interfaces(self) -> list[str]:
        if self.platform == "darwin" and self.which("ifconfig"):
            res = self.run("ifconfig", check=False)
            return parse_macos_mesh_interfaces(res.stdout) if res.returncode == 0 else []
        if self.platform == "linux" and self.which("ip"):
            res = self.run("ip", "-o", "-4", "addr", "show", check=False)
            return parse_linux_mesh_interfaces(res.stdout) if res.returncode == 0 else []
        return []

    def resolve_mesh_interface(self, explicit: str | None) -> str:
        if explicit:
            return validate_interface(explicit)
        candidates = self.detect_mesh_interfaces()
        require(bool(candidates), "No active NetBird/Tailscale mesh interface (100.64.0.0/10) detected; pass --interface <if>")
        require(len(candidates) == 1, f"Multiple mesh interfaces detected ({', '.join(candidates)}); pass --interface <if> explicitly")
        return validate_interface(candidates[0])

    def load_config(self) -> dict[str, object] | None:
        if not self.config_file.exists():
            return None
        require(not self.config_file.is_symlink(), f"Refusing symlinked firewall config: {self.config_file}")
        data = read_regular_json(self.config_file)
        return data if data and data.get("schema") == SCHEMA else None

    def save_config(self, payload: dict[str, object]) -> None:
        _atomic_write(self.config_file, json.dumps(payload, indent=2) + "\n", 0o600, chown_sudo_user=True)

    def _audit(self, action: str, detail: str) -> None:
        emit_audit_log(_SCRIPTS_DIR, self.home, self.is_root(), action, detail)

    def audit(self, action: str, detail: str) -> None:
        self._audit(action, detail)

    def status(self) -> dict[str, object]:
        backend = self.resolve_backend()
        cfg = self.load_config() or {}
        live_port = self.read_service_port()
        detected_ifaces = self.detect_mesh_interfaces()
        cfg_port = cfg.get("port") if isinstance(cfg.get("port"), int) else None
        cfg_iface = str(cfg.get("interface") or "") or None
        installed = bool(
            (backend == "pf" and self.pf_anchor.is_file())
            or (backend == "nft" and self.nft_file.is_file())
            or bool(cfg.get("enabled"))
        )
        probes = {"pf": probe_pf_loaded, "nft": probe_nft_loaded, "ufw": probe_ufw_loaded}
        rules_loaded = probes[backend](self) if backend in probes else None
        enabled = bool(cfg.get("enabled")) and (rules_loaded is not False)
        port_drift = bool(enabled and cfg_port and live_port and cfg_port != live_port)
        iface_drift = bool(enabled and cfg_iface and detected_ifaces and cfg_iface not in detected_ifaces)
        note = (
            "macOS pf does not auto-enable across reboots without a LaunchDaemon; check status or re-run enable after reboot."
            if backend == "pf" else ""
        )
        return {
            "schema": SCHEMA, "platform": self.platform, "backend": backend,
            "enabled": enabled, "installed": installed, "rules_loaded": rules_loaded,
            "configured_port": cfg_port, "live_service_port": live_port,
            "configured_interface": cfg_iface, "detected_mesh_interfaces": detected_ifaces,
            "port_drift": port_drift, "interface_drift": iface_drift,
            "drifted": bool(port_drift or iface_drift), "boot_persistence_note": note,
        }

    def enable(self, interface: str | None = None, port: int | None = None, dry_run: bool = False) -> dict[str, object]:
        backend = self.resolve_backend()
        resolved_port = validate_port(port) if port is not None else (self.read_service_port() or DEFAULT_PORT)
        resolved_iface = self.resolve_mesh_interface(interface)
        handlers = {"pf": enable_pf, "nft": enable_nft, "ufw": enable_ufw}
        return handlers[backend](self, resolved_port, resolved_iface, dry_run)

    def disable(self, dry_run: bool = False) -> dict[str, object]:
        cfg = self.load_config() or {}
        backend = str(cfg.get("backend") or "") or self.resolve_backend()
        handlers = {"pf": disable_pf, "nft": disable_nft, "ufw": disable_ufw}
        return handlers[backend](self, dry_run)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv, __doc__)
    mgr = FirewallManager(FirewallConfig(backend_override=args.backend))
    return dispatch_cli(mgr, args)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (RuntimeError, OSError, ValueError, KeyError, subprocess.TimeoutExpired) as failure:
        print(f"opencode2 firewall: {failure}", file=sys.stderr)
        sys.exit(1)
