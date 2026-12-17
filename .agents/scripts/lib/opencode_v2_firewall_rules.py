#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Pure constants, validation, safe file IO, and rule rendering for opencode2 firewall (GH#43200)."""

from __future__ import annotations

import ipaddress
import os
from pathlib import Path
import re
import sys
import tempfile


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


def is_valid_pf_token(token: str) -> bool:
    return bool(token and token.isascii() and token.isdigit())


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


def _chown_to_sudo_user(path: Path) -> None:
    if not (hasattr(os, "geteuid") and os.geteuid() == 0):
        return
    uid_s, gid_s = os.environ.get("SUDO_UID", ""), os.environ.get("SUDO_GID", "")
    if uid_s.isdigit() and gid_s.isdigit():
        os.chown(path, int(uid_s), int(gid_s))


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
            if chown_sudo_user:
                _chown_to_sudo_user(tmp)
            os.replace(tmp, path)
        finally:
            tmp.unlink(missing_ok=True)


def _is_cgnat_ip(raw_ip: str) -> bool:
    try:
        return ipaddress.ip_address(raw_ip) in _CGNAT_NET
    except ValueError:
        return False


def parse_macos_mesh_interfaces(ifconfig_text: str) -> list[str]:
    """Return macOS utun interfaces carrying a 100.64.0.0/10 (NetBird/Tailscale) IPv4 address."""
    matches: list[str] = []
    current = ""
    for line in ifconfig_text.splitlines():
        if line and not line[0].isspace():
            current = line.split(":", 1)[0].strip()
            continue
        parts = line.strip().split()
        if current.startswith("utun") and len(parts) >= 2 and parts[0] == "inet":
            if _is_cgnat_ip(parts[1]) and current not in matches:
                matches.append(current)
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
        if _is_cgnat_ip(parts[3].split("/", 1)[0]) and iface not in matches:
            matches.append(iface)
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
        elif stripped == PF_END_MARKER:
            require(inside, f"Malformed pf.conf: stray {PF_END_MARKER} without matching begin marker")
            inside = False
        elif not inside:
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
    return (base + "\n" + block) if base else block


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
    deny_prefix = ["ufw", "insert", "1"] if has_existing_rules else ["ufw"]
    deny_cmd = [*deny_prefix, "deny", "in", "to", "any", "port", p, "proto", "tcp", "comment", UFW_COMMENT]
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
