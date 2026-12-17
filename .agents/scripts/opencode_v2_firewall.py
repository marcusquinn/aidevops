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

import argparse
from datetime import datetime, timezone
import ipaddress
import json
import os
from pathlib import Path
import pwd
import re
import shutil
import subprocess  # nosec B404 -- fixed argv firewall/audit CLI execution
import sys
import tempfile
from urllib.parse import urlparse

_SCRIPTS_DIR = Path(__file__).absolute().parent
sys.path.insert(0, str(_SCRIPTS_DIR))
sys.path.insert(0, str(_SCRIPTS_DIR / "lib"))
from opencode_v2_service_io import read_regular_json  # noqa: E402


SCHEMA = "aidevops.opencode2-firewall/v1"
PF_ANCHOR_NAME = "sh.aidevops.opencode2"
PF_ANCHOR_FILE = Path("/etc/pf.anchors") / PF_ANCHOR_NAME
PF_CONF_FILE = Path("/etc/pf.conf")
PF_BEGIN_MARKER = "# BEGIN aidevops:opencode2-firewall"
PF_END_MARKER = "# END aidevops:opencode2-firewall"
NFT_TABLE_NAME = "aidevops_opencode2"
NFT_RULE_FILE = Path("/etc/nftables.d/aidevops-opencode2.nft")
UFW_COMMENT = "aidevops-opencode2"
DEFAULT_PORT = 4097
MIN_PORT = 1024
MAX_PORT = 65535

_IFACE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$")
_TOKEN_RE = re.compile(r"Token\s*:\s*([0-9]+)")
_CGNAT_NET = ipaddress.ip_network("100.64.0.0/10")
_LOOPBACK_IFACES = frozenset({"lo", "lo0"})


def require(condition: bool, message: str) -> None:
    if not condition:
        raise RuntimeError(message)


def run_cmd(*args: str, check: bool = True, input_text: str | None = None) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(  # nosec B603 -- fixed argv list, shell=False
        list(args),
        input=input_text,
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    if check and result.returncode != 0:
        detail = (result.stderr or result.stdout or "").strip()
        suffix = f": {detail}" if detail else ""
        raise RuntimeError(f"{Path(args[0]).name} failed (exit {result.returncode}){suffix}")
    return result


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


def validate_port(port: int) -> int:
    # #aidevops:trust-boundary: reject privileged or out-of-range ports before rule rendering.
    require(
        isinstance(port, int) and not isinstance(port, bool) and MIN_PORT <= port <= MAX_PORT,
        f"Port must be an integer between {MIN_PORT} and {MAX_PORT}",
    )
    return port


def validate_interface(iface: str) -> str:
    # #aidevops:trust-boundary: strict interface token validation prevents rule/command injection.
    cleaned = iface.strip() if isinstance(iface, str) else ""
    require(bool(_IFACE_RE.match(cleaned)), f"Invalid interface name: {iface!r}")
    require(cleaned not in _LOOPBACK_IFACES, "Mesh interface cannot be loopback; loopback is allowed automatically")
    return cleaned


def _is_verified_macos_etc_symlink(part: Path) -> bool:
    if sys.platform != "darwin" or part != Path("/etc") or not part.is_symlink():
        return False
    try:
        return part.lstat().st_uid == 0 and os.readlink(part) == "private/etc"
    except OSError:
        return False


def _refuse_symlinks(path: Path) -> None:
    # #aidevops:trust-boundary: never write or read managed state/rules through a symlink
    # (allow only the verified root-owned macOS OS symlink /etc -> private/etc on parents).
    require(not path.is_symlink(), f"Refusing symlinked path: {path}")
    for part in path.parents:
        if part.is_symlink() and not _is_verified_macos_etc_symlink(part):
            raise RuntimeError(f"Refusing symlinked path: {part}")


def _atomic_write(path: Path, text: str, mode: int, chown_sudo_user: bool = False) -> None:
    _refuse_symlinks(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=path.parent, delete=False) as fh:
        tmp = Path(fh.name)
        try:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
            os.chmod(tmp, mode)
            if chown_sudo_user and hasattr(os, "geteuid") and os.geteuid() == 0:
                uid_s, gid_s = os.environ.get("SUDO_UID", ""), os.environ.get("SUDO_GID", "")
                if uid_s.isdigit() and gid_s.isdigit():
                    os.chown(tmp, int(uid_s), int(gid_s))
            os.replace(tmp, path)
        finally:
            tmp.unlink(missing_ok=True)


def parse_macos_mesh_interfaces(ifconfig_text: str) -> list[str]:
    """Return macOS utun interfaces carrying a 100.64.0.0/10 (NetBird/Tailscale) IPv4 address."""
    matches: list[str] = []
    current = ""
    for line in ifconfig_text.splitlines():
        if line and not line[0].isspace():
            current = line.split(":", 1)[0].strip()
            continue
        if not current.startswith("utun"):
            continue
        stripped = line.strip()
        if stripped.startswith("inet "):
            parts = stripped.split()
            if len(parts) >= 2:
                try:
                    if ipaddress.ip_address(parts[1]) in _CGNAT_NET and current not in matches:
                        matches.append(current)
                except ValueError:
                    continue
    return matches


def parse_linux_mesh_interfaces(ip_addr_text: str) -> list[str]:
    """Return Linux non-loopback interfaces carrying a 100.64.0.0/10 IPv4 address."""
    matches: list[str] = []
    for line in ip_addr_text.splitlines():
        parts = line.split()
        if len(parts) < 4:
            continue
        iface = parts[1].rstrip(":")
        if iface in _LOOPBACK_IFACES or not _IFACE_RE.match(iface):
            continue
        ip_raw = parts[3].split("/", 1)[0]
        try:
            if ipaddress.ip_address(ip_raw) in _CGNAT_NET and iface not in matches:
                matches.append(iface)
        except ValueError:
            continue
    return matches


def render_pf_anchor(port: int, mesh_if: str) -> str:
    validate_port(port)
    validate_interface(mesh_if)
    return (
        f"# {SCHEMA} — restrict opencode2 port {port} to loopback and {mesh_if}\n"
        f"pass in quick on lo0 proto tcp from any to any port {port}\n"
        f"pass in quick on {mesh_if} proto tcp from any to any port {port}\n"
        f"block drop in quick proto tcp from any to any port {port}\n"
    )


def strip_pf_managed_block(pf_conf_text: str) -> str:
    out: list[str] = []
    inside = False
    for line in pf_conf_text.splitlines():
        stripped = line.strip()
        if stripped == PF_BEGIN_MARKER:
            require(not inside, f"Malformed pf.conf: nested {PF_BEGIN_MARKER}")
            inside = True
            continue
        if stripped == PF_END_MARKER:
            require(inside, f"Malformed pf.conf: stray {PF_END_MARKER} without matching begin marker")
            inside = False
            continue
        if not inside:
            out.append(line)
    require(not inside, f"Malformed pf.conf: unclosed {PF_BEGIN_MARKER} without matching end marker")
    while out and not out[-1].strip():
        out.pop()
    return ("\n".join(out) + "\n") if out else ""


def upsert_pf_managed_block(pf_conf_text: str, anchor_file: Path = PF_ANCHOR_FILE) -> str:
    base = strip_pf_managed_block(pf_conf_text)
    block = (
        f"{PF_BEGIN_MARKER}\n"
        f'anchor "{PF_ANCHOR_NAME}"\n'
        f'load anchor "{PF_ANCHOR_NAME}" from "{anchor_file}"\n'
        f"{PF_END_MARKER}\n"
    )
    if not base:
        return block
    return base + "\n" + block


def render_nft_rules(port: int, mesh_if: str) -> str:
    validate_port(port)
    validate_interface(mesh_if)
    return (
        f"# {SCHEMA} — restrict opencode2 port {port} to loopback and {mesh_if}\n"
        f"table inet {NFT_TABLE_NAME} {{\n"
        "  chain input {\n"
        "    type filter hook input priority 0; policy accept;\n"
        f'    iifname "lo" tcp dport {port} accept\n'
        f'    iifname "{mesh_if}" tcp dport {port} accept\n'
        f"    tcp dport {port} drop\n"
        "  }\n"
        "}\n"
    )


def render_ufw_commands(port: int, mesh_if: str, has_existing_rules: bool = True) -> list[list[str]]:
    validate_port(port)
    validate_interface(mesh_if)
    p = str(port)
    # Insert at position 1 in reverse priority order so final rule order is:
    # [1] allow lo, [2] allow <mesh_if>, [3] deny <port> (ahead of any broader LAN rules).
    # When UFW currently has zero rules, `ufw insert 1` fails on the first rule, so omit
    # `insert 1` for the initial deny and insert the two allow rules ahead of it.
    deny_cmd = (
        ["ufw", "insert", "1", "deny", "in", "to", "any", "port", p, "proto", "tcp", "comment", UFW_COMMENT]
        if has_existing_rules
        else ["ufw", "deny", "in", "to", "any", "port", p, "proto", "tcp", "comment", UFW_COMMENT]
    )
    return [
        deny_cmd,
        ["ufw", "insert", "1", "allow", "in", "on", mesh_if, "to", "any", "port", p, "proto", "tcp", "comment", UFW_COMMENT],
        ["ufw", "insert", "1", "allow", "in", "on", "lo", "to", "any", "port", p, "proto", "tcp", "comment", UFW_COMMENT],
    ]


def parse_ufw_tagged_rule_numbers(ufw_numbered_output: str) -> list[int]:
    numbers: list[int] = []
    for line in ufw_numbered_output.splitlines():
        if UFW_COMMENT not in line:
            continue
        match = re.match(r"^\[\s*([0-9]+)\s*\]", line.strip())
        if match:
            numbers.append(int(match.group(1)))
    return sorted(set(numbers), reverse=True)


class FirewallManager:
    def __init__(
        self,
        home: Path | None = None,
        platform: str | None = None,
        pf_conf: Path = PF_CONF_FILE,
        pf_anchor: Path = PF_ANCHOR_FILE,
        nft_file: Path = NFT_RULE_FILE,
        backend_override: str | None = None,
    ) -> None:
        self.home = resolve_user_home(str(home) if home else None)
        self.platform = platform or sys.platform
        self.pf_conf = Path(pf_conf)
        self.pf_anchor = Path(pf_anchor)
        self.nft_file = Path(nft_file)
        self.backend_override = backend_override
        v2_root = Path(os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT") or (self.home / ".aidevops/runtimes/opencode-v2"))
        state_home = Path(os.environ.get("AIDEVOPS_OPENCODE_V2_STATE_HOME") or (v2_root / "state"))
        self.service_json = state_home / "opencode/service.json"
        self.config_file = self.home / ".config/aidevops/opencode2-firewall.json"

    def resolve_backend(self) -> str:
        if self.platform == "darwin":
            require(self.backend_override in (None, "pf"), "macOS supports only the 'pf' backend")
            return "pf"
        require(self.platform == "linux", "Native Windows is unsupported; configure Windows Defender Firewall manually")
        if self.backend_override:
            require(self.backend_override in ("nft", "ufw"), f"Unsupported Linux backend: {self.backend_override}")
            return self.backend_override
        if shutil.which("nft"):
            return "nft"
        if shutil.which("ufw"):
            return "ufw"
        return "nft"

    def read_service_port(self) -> int | None:
        # #aidevops:trust-boundary: read_regular_json refuses symlinked service.json.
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
        if self.platform == "darwin":
            if not shutil.which("ifconfig"):
                return []
            res = run_cmd("ifconfig", check=False)
            return parse_macos_mesh_interfaces(res.stdout) if res.returncode == 0 else []
        if self.platform == "linux":
            if not shutil.which("ip"):
                return []
            res = run_cmd("ip", "-o", "-4", "addr", "show", check=False)
            return parse_linux_mesh_interfaces(res.stdout) if res.returncode == 0 else []
        return []

    def resolve_mesh_interface(self, explicit: str | None) -> str:
        if explicit:
            return validate_interface(explicit)
        candidates = self.detect_mesh_interfaces()
        require(
            len(candidates) > 0,
            "No active NetBird/Tailscale mesh interface (100.64.0.0/10) detected; pass --interface <if>",
        )
        require(
            len(candidates) == 1,
            f"Multiple mesh interfaces detected ({', '.join(candidates)}); pass --interface <if> explicitly",
        )
        return validate_interface(candidates[0])

    def load_config(self) -> dict[str, object] | None:
        if not self.config_file.exists():
            return None
        require(not self.config_file.is_symlink(), f"Refusing symlinked firewall config: {self.config_file}")
        data = read_regular_json(self.config_file)
        if data and data.get("schema") == SCHEMA:
            return data
        return None

    def save_config(self, payload: dict[str, object]) -> None:
        _atomic_write(self.config_file, json.dumps(payload, indent=2) + "\n", 0o600, chown_sudo_user=True)

    def _audit(self, action: str, detail: str) -> None:
        helper = _SCRIPTS_DIR / "audit-log-helper.sh"
        if not (helper.is_file() and shutil.which("bash")):
            return
        cmd = ["bash", str(helper), "log", "config.change", f"opencode2 firewall {action}: {detail}"]
        env = {**os.environ, "HOME": str(self.home)}
        run_user: str | None = None
        if hasattr(os, "geteuid") and os.geteuid() == 0:
            sudo_user = os.environ.get("SUDO_USER", "").strip()
            if sudo_user and sudo_user != "root":
                try:
                    pwd.getpwnam(sudo_user)
                    run_user = sudo_user
                except KeyError:
                    return
        try:
            subprocess.run(  # nosec B603 -- fixed argv audit logger, shell=False
                cmd,
                env=env,
                user=run_user,
                capture_output=True,
                text=True,
                timeout=15,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired):
            return

    def _require_root(self, action: str) -> None:
        if hasattr(os, "geteuid") and os.geteuid() != 0:
            raise RuntimeError(
                f"Root privileges required for firewall {action}; re-run with sudo or preview with --dry-run"
            )

    def _validate_syntax(self, cmd: list[str], content: str) -> None:
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", delete=False) as fh:
            tmp = Path(fh.name)
            fh.write(content)
        try:
            run_cmd(*cmd, str(tmp), check=True)
        finally:
            tmp.unlink(missing_ok=True)

    def _enable_pf(self, port: int, mesh_if: str, dry_run: bool) -> dict[str, object]:
        anchor_text = render_pf_anchor(port, mesh_if)
        if self.pf_conf.exists() or self.pf_conf.is_symlink():
            _refuse_symlinks(self.pf_conf)
        existing_conf = self.pf_conf.read_text(encoding="utf-8") if self.pf_conf.is_file() else ""
        updated_conf = upsert_pf_managed_block(existing_conf, self.pf_anchor)
        preview_cmds = [
            f"pfctl -nf {self.pf_anchor}",
            f"pfctl -nf {self.pf_conf}",
            f"pfctl -f {self.pf_conf}",
            "pfctl -E",
        ]
        if dry_run:
            return {
                "dry_run": True, "action": "enable", "backend": "pf", "port": port,
                "interface": mesh_if, "anchor_file": str(self.pf_anchor),
                "pf_conf": str(self.pf_conf), "rules": anchor_text, "commands": preview_cmds,
            }
        self._require_root("enable")
        self._validate_syntax(["pfctl", "-nf"], anchor_text)
        backup_path = ""
        if self.pf_conf.is_file() and PF_BEGIN_MARKER not in existing_conf:
            stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
            backup = self.pf_conf.with_name(f"{self.pf_conf.name}.aidevops-backup-{stamp}")
            _atomic_write(backup, existing_conf, 0o644)
            backup_path = str(backup)
        had_anchor = self.pf_anchor.is_file()
        _atomic_write(self.pf_anchor, anchor_text, 0o644)
        try:
            self._validate_syntax(["pfctl", "-nf"], updated_conf)
        except Exception:
            if not had_anchor:
                self.pf_anchor.unlink(missing_ok=True)
            raise
        _atomic_write(self.pf_conf, updated_conf, 0o644)
        run_cmd("pfctl", "-f", str(self.pf_conf), check=True)
        enable_res = run_cmd("pfctl", "-E", check=True)
        token_match = _TOKEN_RE.search((enable_res.stdout or "") + "\n" + (enable_res.stderr or ""))
        pf_token = token_match.group(1) if token_match else ""
        prev = self.load_config() or {}
        prev_token = str(prev.get("pf_token") or "")
        if pf_token and prev_token and prev_token != pf_token and prev_token.isascii() and prev_token.isdigit():
            run_cmd("pfctl", "-X", prev_token, check=False)
        cfg: dict[str, object] = {
            "schema": SCHEMA, "enabled": True, "backend": "pf", "port": port,
            "interface": mesh_if, "pf_token": pf_token or prev_token,
            "backup": backup_path or str(prev.get("backup") or ""),
        }
        self.save_config(cfg)
        self._audit("enable", f"backend=pf port={port} interface={mesh_if}")
        return dict(self.status(), applied=True, backup=cfg["backup"])

    def _disable_pf(self, dry_run: bool) -> dict[str, object]:
        if self.pf_conf.exists() or self.pf_conf.is_symlink():
            _refuse_symlinks(self.pf_conf)
        existing_conf = self.pf_conf.read_text(encoding="utf-8") if self.pf_conf.is_file() else ""
        has_block = PF_BEGIN_MARKER in existing_conf
        has_anchor = self.pf_anchor.exists()
        prev = self.load_config() or {}
        pf_token = str(prev.get("pf_token") or "")
        cmds = [f"pfctl -a {PF_ANCHOR_NAME} -F all", f"pfctl -f {self.pf_conf}"]
        if pf_token.isascii() and pf_token.isdigit():
            cmds.append(f"pfctl -X {pf_token}")
        if dry_run:
            return {
                "dry_run": True, "action": "disable", "backend": "pf",
                "would_remove_anchor": has_anchor, "would_strip_pf_conf_block": has_block,
                "commands": cmds,
            }
        self._require_root("disable")
        run_cmd("pfctl", "-a", PF_ANCHOR_NAME, "-F", "all", check=False)
        if has_block:
            cleaned = strip_pf_managed_block(existing_conf)
            self._validate_syntax(["pfctl", "-nf"], cleaned)
            _atomic_write(self.pf_conf, cleaned, 0o644)
        if has_anchor:
            _refuse_symlinks(self.pf_anchor)
            self.pf_anchor.unlink(missing_ok=True)
        if self.pf_conf.is_file():
            run_cmd("pfctl", "-f", str(self.pf_conf), check=False)
        if pf_token.isascii() and pf_token.isdigit():
            run_cmd("pfctl", "-X", pf_token, check=False)
        if prev:
            self.save_config({**prev, "enabled": False, "pf_token": ""})
        self._audit("disable", "backend=pf anchor_removed")
        return dict(self.status(), removed=bool(has_anchor or has_block))

    def _enable_nft(self, port: int, mesh_if: str, dry_run: bool) -> dict[str, object]:
        rules = render_nft_rules(port, mesh_if)
        cmds = [f"nft -c -f {self.nft_file}", f"nft -f {self.nft_file}"]
        if dry_run:
            return {
                "dry_run": True, "action": "enable", "backend": "nft", "port": port,
                "interface": mesh_if, "rule_file": str(self.nft_file), "rules": rules, "commands": cmds,
            }
        self._require_root("enable")
        self._validate_syntax(["nft", "-c", "-f"], rules)
        _atomic_write(self.nft_file, rules, 0o644)
        if run_cmd("nft", "list", "table", "inet", NFT_TABLE_NAME, check=False).returncode == 0:
            run_cmd("nft", "delete", "table", "inet", NFT_TABLE_NAME, check=True)
        run_cmd("nft", "-f", str(self.nft_file), check=True)
        self.save_config({"schema": SCHEMA, "enabled": True, "backend": "nft", "port": port, "interface": mesh_if})
        self._audit("enable", f"backend=nft port={port} interface={mesh_if}")
        return dict(self.status(), applied=True)

    def _disable_nft(self, dry_run: bool) -> dict[str, object]:
        has_file = self.nft_file.exists()
        cmds = [f"nft delete table inet {NFT_TABLE_NAME}"]
        if dry_run:
            return {"dry_run": True, "action": "disable", "backend": "nft", "would_remove_file": has_file, "commands": cmds}
        self._require_root("disable")
        removed_table = run_cmd("nft", "delete", "table", "inet", NFT_TABLE_NAME, check=False).returncode == 0
        if has_file:
            _refuse_symlinks(self.nft_file)
            self.nft_file.unlink(missing_ok=True)
        prev = self.load_config()
        if prev:
            self.save_config({**prev, "enabled": False})
        self._audit("disable", "backend=nft table_removed")
        return dict(self.status(), removed=bool(removed_table or has_file))

    def _enable_ufw(self, port: int, mesh_if: str, dry_run: bool) -> dict[str, object]:
        if dry_run:
            cmds = render_ufw_commands(port, mesh_if, has_existing_rules=True)
            return {
                "dry_run": True, "action": "enable", "backend": "ufw", "port": port,
                "interface": mesh_if, "commands": [" ".join(c) for c in cmds],
            }
        self._require_root("enable")
        status_res = run_cmd("ufw", "status", "numbered", check=True)
        require(
            "Status: active" in status_res.stdout,
            "UFW is inactive; enable UFW first (`sudo ufw enable`) or pass `--backend nft`",
        )
        self._remove_ufw_tagged_rules()
        post_status = run_cmd("ufw", "status", "numbered", check=True)
        has_existing = bool(re.search(r"^\[\s*1\s*\]", post_status.stdout, re.MULTILINE))
        for cmd in render_ufw_commands(port, mesh_if, has_existing_rules=has_existing):
            run_cmd(*cmd, check=True)
        self.save_config({"schema": SCHEMA, "enabled": True, "backend": "ufw", "port": port, "interface": mesh_if})
        self._audit("enable", f"backend=ufw port={port} interface={mesh_if}")
        return dict(self.status(), applied=True)

    def _remove_ufw_tagged_rules(self) -> int:
        res = run_cmd("ufw", "status", "numbered", check=False)
        if res.returncode != 0:
            return 0
        nums = parse_ufw_tagged_rule_numbers(res.stdout)
        for num in nums:
            run_cmd("ufw", "--force", "delete", str(num), check=True)
        return len(nums)

    def _disable_ufw(self, dry_run: bool) -> dict[str, object]:
        if dry_run:
            return {
                "dry_run": True, "action": "disable", "backend": "ufw",
                "commands": [f"Delete ufw rules tagged with comment '{UFW_COMMENT}'"],
            }
        self._require_root("disable")
        removed_count = self._remove_ufw_tagged_rules()
        prev = self.load_config()
        if prev:
            self.save_config({**prev, "enabled": False})
        self._audit("disable", f"backend=ufw removed={removed_count}")
        return dict(self.status(), removed=removed_count > 0, removed_count=removed_count)

    def _probe_loaded(self, backend: str) -> bool | None:
        if backend == "pf":
            if not shutil.which("pfctl"):
                return None
            info_res = run_cmd("pfctl", "-s", "info", check=False)
            if info_res.returncode != 0:
                return None
            if "Status: Enabled" not in info_res.stdout:
                return False
            res = run_cmd("pfctl", "-a", PF_ANCHOR_NAME, "-sr", check=False)
            if res.returncode != 0:
                return None
            return bool(res.stdout.strip())
        if backend == "nft":
            if not shutil.which("nft"):
                return None
            res = run_cmd("nft", "list", "table", "inet", NFT_TABLE_NAME, check=False)
            if res.returncode == 0:
                return True
            err_lower = (res.stderr or "").lower()
            if (hasattr(os, "geteuid") and os.geteuid() != 0) or "operation not permitted" in err_lower or "permission denied" in err_lower:
                return None
            return False
        if backend == "ufw":
            if not shutil.which("ufw"):
                return None
            res = run_cmd("ufw", "status", "numbered", check=False)
            if res.returncode != 0:
                return None
            if "Status: active" not in res.stdout:
                return False
            return bool(parse_ufw_tagged_rule_numbers(res.stdout))
        return None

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
        rules_loaded = self._probe_loaded(backend)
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
            "drifted": bool(port_drift or iface_drift),
            "boot_persistence_note": note,
        }

    def enable(self, interface: str | None = None, port: int | None = None, dry_run: bool = False) -> dict[str, object]:
        backend = self.resolve_backend()
        resolved_port = validate_port(port) if port is not None else (self.read_service_port() or DEFAULT_PORT)
        resolved_iface = self.resolve_mesh_interface(interface)
        if backend == "pf":
            return self._enable_pf(resolved_port, resolved_iface, dry_run=dry_run)
        if backend == "nft":
            return self._enable_nft(resolved_port, resolved_iface, dry_run=dry_run)
        return self._enable_ufw(resolved_port, resolved_iface, dry_run=dry_run)

    def disable(self, dry_run: bool = False) -> dict[str, object]:
        cfg = self.load_config() or {}
        backend = str(cfg.get("backend") or "") or self.resolve_backend()
        if backend == "pf":
            return self._disable_pf(dry_run=dry_run)
        if backend == "nft":
            return self._disable_nft(dry_run=dry_run)
        return self._disable_ufw(dry_run=dry_run)


def _format_summary(result: dict[str, object]) -> str:
    if not result.get("enabled"):
        return "disabled (aidevops opencode-runtime firewall enable --dry-run)"
    if result.get("drifted"):
        return "enabled (drift detected — re-run enable)"
    return f"enabled ({result.get('backend')}, {result.get('configured_interface')}:{result.get('configured_port')})"


def _format_human(action: str, result: dict[str, object]) -> str:
    if result.get("dry_run"):
        lines = [f"[dry-run] opencode2 firewall {action} (backend={result['backend']}, no changes made)"]
        if result.get("rules"):
            lines.append("Rules:\n" + str(result["rules"]).rstrip())
        if result.get("commands"):
            lines.append("Commands:\n  " + "\n  ".join(str(c) for c in result["commands"]))  # type: ignore[attr-defined]
        return "\n".join(lines)
    if action == "status":
        state = "enabled" if result.get("enabled") else "disabled"
        loaded = result.get("rules_loaded")
        loaded_str = "yes" if loaded is True else ("no" if loaded is False else "unknown (run with sudo to query)")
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
    if action == "enable":
        return f"Enabled opencode2 host firewall (backend={result['backend']}, port={result.get('configured_port')}, interface={result.get('configured_interface')})."
    return f"Disabled opencode2 host firewall (backend={result['backend']}, removed={result.get('removed')})."


def _confirm_apply(action: str, preview: dict[str, object], assume_yes: bool) -> None:
    if assume_yes:
        return
    if not sys.stdin.isatty():
        raise RuntimeError(
            f"Refusing non-interactive firewall {action} without --yes; preview with --dry-run first"
        )
    print(_format_human(action, preview), file=sys.stderr)
    answer = input(f"Apply host firewall {action}? [y/N]: ").strip().lower()
    require(answer in ("y", "yes"), f"Cancelled firewall {action}; no changes made")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("status", "enable", "disable"))
    parser.add_argument("--interface", help="Mesh interface name (e.g. utun4, wt0, tailscale0)")
    parser.add_argument("--port", type=int, help="Override opencode2 service port (1024-65535)")
    parser.add_argument("--backend", choices=("pf", "nft", "ufw"), help="Override firewall backend")
    parser.add_argument("--dry-run", action="store_true", help="Preview rules and commands without applying")
    parser.add_argument("--yes", action="store_true", help="Skip interactive confirmation prompt")
    parser.add_argument("--json", action="store_true", help="Emit JSON output")
    parser.add_argument("--summary", action="store_true", help="Emit one-line status summary")
    args = parser.parse_args(argv)
    mgr = FirewallManager(backend_override=args.backend)
    if args.action == "status":
        result = mgr.status()
    elif args.action == "enable":
        if not args.dry_run:
            _confirm_apply("enable", mgr.enable(args.interface, args.port, dry_run=True), args.yes)
        result = mgr.enable(args.interface, args.port, dry_run=args.dry_run)
    else:
        if not args.dry_run:
            _confirm_apply("disable", mgr.disable(dry_run=True), args.yes)
        result = mgr.disable(dry_run=args.dry_run)
    if args.json:
        print(json.dumps(result, indent=2))
    elif args.summary and args.action == "status":
        print(_format_summary(result))
    else:
        print(_format_human(args.action, result))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (RuntimeError, OSError, ValueError, KeyError, subprocess.TimeoutExpired) as failure:
        print(f"opencode2 firewall: {failure}", file=sys.stderr)
        sys.exit(1)
