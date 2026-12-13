# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Shared symlink-safe JSON and loopback V2 service endpoint helpers (GH#42887)."""

from __future__ import annotations

import base64
import ipaddress
import json
from pathlib import Path
from typing import Any
from urllib.parse import ParseResult, urlparse

_LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})


def read_regular_json(path: Path) -> dict[str, Any] | None:
    """Read a non-symlink regular JSON object file; return None if missing/invalid."""
    # #aidevops:trust-boundary: refuse symlinks on credential, config, and service files.
    if path.is_symlink() or not path.is_file():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def _wildcard_loopback_host(host: str | None) -> str | None:
    """Map an unspecified IPv4/IPv6 bind host to its loopback peer, else None."""
    try:
        addr = ipaddress.ip_address(host or "")
    except ValueError:
        return None
    if addr.is_unspecified:
        return "127.0.0.1" if addr.version == 4 else "[::1]"
    return None


def _has_disallowed_url_parts(parsed: ParseResult) -> bool:
    """Reject non-HTTP(S) schemes, embedded userinfo, or query/fragment parts."""
    if parsed.scheme not in ("http", "https"):
        return True
    if parsed.username is not None or parsed.password is not None:
        return True
    return bool(parsed.query or parsed.fragment)


def _normalize_loopback_url(raw_url: str) -> str | None:
    """Normalize a loopback or wildcard V2 service URL to an explicit loopback base URL."""
    cleaned = raw_url.strip()
    parsed = urlparse(cleaned)
    # #aidevops:trust-boundary: never send Basic auth or API keys off loopback,
    # and reject embedded userinfo, query/fragment components, or invalid ports.
    if _has_disallowed_url_parts(parsed):
        return None
    try:
        port = parsed.port
    except ValueError:
        return None
    host = parsed.hostname
    if host in _LOOPBACK_HOSTS:
        return cleaned.rstrip("/")
    mapped = _wildcard_loopback_host(host)
    if mapped is None or port is None:
        return None
    path = parsed.path.rstrip("/")
    return f"{parsed.scheme}://{mapped}:{port}{path}"


def load_loopback_service(service_path: Path) -> tuple[str, dict[str, str]] | None:
    """Return (base_url, headers) for a verified loopback V2 service, else None."""
    data = read_regular_json(service_path) or {}
    raw_url = data.get("url") if isinstance(data.get("url"), str) else ""
    base_url = _normalize_loopback_url(raw_url)
    if base_url is None:
        return None
    headers = {"Accept": "application/json"}
    password = data.get("password")
    if isinstance(password, str) and password:
        token = base64.b64encode(f"opencode:{password}".encode("utf-8")).decode("ascii")
        headers["Authorization"] = f"Basic {token}"
    return base_url, headers


def _is_non_loopback_bind(raw_url: str) -> str | None:
    """Return the bound hostname if raw_url targets a specific non-loopback host."""
    parsed = urlparse(raw_url.strip())
    host = parsed.hostname
    if not host or parsed.scheme not in ("http", "https"):
        return None
    if host in _LOOPBACK_HOSTS or _wildcard_loopback_host(host) is not None:
        return None
    return host


def describe_loopback_service_error(service_path: Path, action: str) -> str:
    """Return an actionable message distinguishing offline vs non-loopback V2 service binds."""
    data = read_regular_json(service_path) or {}
    raw_url = data.get("url") if isinstance(data.get("url"), str) else ""
    host = _is_non_loopback_bind(raw_url)
    if host is not None:
        return (
            f"V2 service is bound to non-loopback host ({host}); refusing to send credentials off loopback. "
            f"Run this step before setting a mesh/interface hostname, or run `opencode2 service unset hostname && opencode2 service start` temporarily before {action}."
        )
    return f"V2 service is offline or not on loopback; start opencode2 before {action}."
