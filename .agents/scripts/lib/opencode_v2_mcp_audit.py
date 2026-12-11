# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Diff, safe file I/O, and loopback probe helpers for V1->V2 MCP onboarding (GH#42530)."""

from __future__ import annotations

import base64
from datetime import datetime
import json
import os
from pathlib import Path
import re
import shutil
import tempfile
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urlparse
from urllib.request import Request, urlopen

from opencode_v2_jsonc import read_regular_jsonc

_LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})
_REGISTRY_NAME_RE = re.compile(r"""\bname:\s*["']([^"']+)["']""")


def read_regular_json(path: Path) -> dict[str, Any] | None:
    """Read a non-symlink regular JSON object file; return None if missing/invalid."""
    # #aidevops:trust-boundary: refuse symlinks on OpenCode configs and service metadata.
    if path.is_symlink() or not path.is_file():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def atomic_write_json_private(path: Path, data: dict[str, Any]) -> None:
    """Atomically write JSON with 0600 permissions, refusing symlinks."""
    if path.is_symlink():
        raise ValueError(f"Refusing to write symlink target: {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(data, handle, indent=2)
            handle.write("\n")
        os.replace(tmp_name, str(path))
    except OSError:
        if os.path.exists(tmp_name):
            os.unlink(tmp_name)
        raise


def load_registry_mcp_names(registry_path: Path | None = None) -> set[str]:
    """Load aidevops-managed and deprecated MCP names from mcp-registry.mjs."""
    scripts_dir = Path(__file__).resolve().parent.parent
    candidates = [
        p
        for p in (
            registry_path,
            scripts_dir.parent / "plugins" / "opencode-aidevops" / "mcp-registry.mjs",
            Path.home() / ".aidevops" / "agents" / "plugins" / "opencode-aidevops" / "mcp-registry.mjs",
        )
        if p is not None and p.is_file()
    ]
    for candidate in candidates:
        text = candidate.read_text(encoding="utf-8")
        start = text.find("export function getMcpRegistry()")
        if start >= 0:
            return set(_REGISTRY_NAME_RE.findall(text[start:]))
    return set()


def _extract_mcp_map(config: dict[str, Any]) -> dict[str, dict[str, Any]]:
    raw_mcp = config.get("mcp")
    if not isinstance(raw_mcp, dict):
        return {}
    raw_servers = raw_mcp.get("servers") if isinstance(raw_mcp.get("servers"), dict) else raw_mcp
    return {k: v for k, v in raw_servers.items() if isinstance(k, str) and isinstance(v, dict)}


def _tool_prefix(name: str) -> str:
    return re.sub(r"[^a-zA-Z0-9_-]", "_", name) + "_"


def _has_namespace_collision(name: str, registry_names: set[str]) -> bool:
    """Mirror v2-mcp-adapter.mjs namespace collision rules (#aidevops:trust-boundary)."""
    prefix = _tool_prefix(name)
    if prefix.startswith("aidevops_"):
        return True
    return any(
        prefix.startswith(_tool_prefix(reg)) or _tool_prefix(reg).startswith(prefix)
        for reg in registry_names
    )


def diff_v1_user_mcps(
    v1_path: Path, v2_path: Path, registry_names: set[str]
) -> tuple[dict[str, dict[str, Any]], list[str]]:
    """Return (missing_user_servers, skipped_collisions) between V1 and V2 configs."""
    v1_cfg = read_regular_jsonc(v1_path)
    if not v1_cfg:
        return {}, []
    v2_servers = _extract_mcp_map(read_regular_json(v2_path) or {})
    missing: dict[str, dict[str, Any]] = {}
    collisions: list[str] = []
    for name, entry in sorted(_extract_mcp_map(v1_cfg).items()):
        if name in registry_names or name in v2_servers:
            continue
        if _has_namespace_collision(name, registry_names):
            collisions.append(name)
        else:
            missing[name] = entry
    return missing, collisions


def server_kind(entry: dict[str, Any]) -> str:
    stype = entry.get("type")
    if stype in ("local", "remote"):
        return str(stype)
    return "remote" if "url" in entry else "local"


def uses_aidevops_secret(entry: dict[str, Any]) -> bool:
    cmd = entry.get("command")
    if not isinstance(cmd, list):
        return False
    joined = " ".join(str(part) for part in cmd)
    return "aidevops secret" in joined or "secret-helper.sh" in joined


def load_loopback_service(service_path: Path) -> tuple[str, dict[str, str]] | None:
    """Return (base_url, headers) for a verified loopback V2 service, else None."""
    data = read_regular_json(service_path) or {}
    raw_url = data.get("url") if isinstance(data.get("url"), str) else ""
    parsed = urlparse(raw_url.strip())
    # #aidevops:trust-boundary: only talk to loopback V2 service endpoints.
    if parsed.scheme not in ("http", "https") or parsed.hostname not in _LOOPBACK_HOSTS:
        return None
    headers = {"Accept": "application/json"}
    password = data.get("password")
    if isinstance(password, str) and password:
        token = base64.b64encode(f"opencode:{password}".encode("utf-8")).decode("ascii")
        headers["Authorization"] = f"Basic {token}"
    return raw_url.strip().rstrip("/"), headers


def probe_local_mcp_connect(name: str, base_url: str, headers: dict[str, str]) -> str:
    """Connect then disconnect one local MCP server via V2 API; never raises."""
    encoded_name = quote(name, safe="")
    req_headers = {**headers, "Content-Type": "application/json"}
    connect_req = Request(
        f"{base_url}/api/experimental/mcp/{encoded_name}/connect",
        data=b"{}",
        headers=req_headers,
        method="POST",
    )
    try:
        with urlopen(connect_req, timeout=15) as resp:  # nosec B310 - loopback verified
            status = getattr(resp, "status", 200)
        disc_req = Request(
            f"{base_url}/api/experimental/mcp/{encoded_name}/disconnect",
            data=b"{}",
            headers=req_headers,
            method="POST",
        )
        try:
            with urlopen(disc_req, timeout=10):  # nosec B310 - loopback verified
                pass
        except (HTTPError, URLError, OSError):
            pass
        return "connected" if 200 <= status < 300 else f"http-{status}"
    except HTTPError as exc:
        if exc.code == 404:
            return "pending-reload (restart opencode2 service to load newly merged MCP)"
        return f"failed (HTTP {exc.code})"
    except (URLError, OSError):
        return "service-unreachable"


def create_backup(v2_path: Path) -> Path:
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    backup = v2_path.with_name(f"{v2_path.name}.v1-mcp-backup-{stamp}")
    shutil.copy2(str(v2_path), str(backup))
    os.chmod(str(backup), 0o600)
    return backup
