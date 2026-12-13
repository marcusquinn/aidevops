# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Secret-safe file I/O and loopback HTTP client for V1->V2 credential parity (GH#42529).

Security invariants (#aidevops:trust-boundary):
- Never calls ``GET /api/credential`` (which returns raw stored secrets in V2).
- Uses only secret-free ``GET /api/integration`` and loopback ``POST /api/integration/{id}/connect/key``.
- Refuses symlinked credential, config, or service files.
- Never includes secret values or raw HTTP error bodies in returned messages.
"""

from __future__ import annotations

import base64
import ipaddress
import json
from pathlib import Path
from typing import Any, NamedTuple
from urllib.error import HTTPError, URLError
from urllib.parse import ParseResult, quote, urlparse
from urllib.request import Request, urlopen

from opencode_v2_jsonc import read_regular_jsonc

_LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})
BRIDGED_OAUTH_PROVIDERS = frozenset({"anthropic", "openai", "xai"})


class CredentialPaths(NamedTuple):
    """Resolved V1/V2 paths for credential parity and migration."""

    v1_auth: Path
    v1_config: Path
    v2_config: Path
    v2_pool: Path
    service_json: Path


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
    if not host:
        return None
    try:
        addr = ipaddress.ip_address(host)
    except ValueError:
        return None
    if not addr.is_unspecified:
        return None
    return "127.0.0.1" if addr.version == 4 else "[::1]"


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
            f"Run this step before setting a mesh/interface hostname, or run `opencode2 service unset hostname` temporarily before {action}."
        )
    return f"V2 service is offline or not on loopback; start opencode2 before {action}."


def fetch_v2_integrations(
    base_url: str, headers: dict[str, str]
) -> dict[str, dict[str, Any]] | None:
    """Query secret-free GET /api/integration; return {id: item} or None if unreachable."""
    req = Request(f"{base_url}/api/integration", headers=headers, method="GET")
    try:
        with urlopen(req, timeout=15) as resp:  # nosec B310 - loopback verified
            payload = json.loads(resp.read().decode("utf-8"))
    except (HTTPError, URLError, OSError, UnicodeDecodeError, ValueError):
        return None
    items = payload.get("data") if isinstance(payload, dict) else payload
    if not isinstance(items, list):
        return None
    return {
        item["id"]: item
        for item in items
        if isinstance(item, dict) and isinstance(item.get("id"), str)
    }


def _pool_entry_has_usable_account(entry: Any) -> bool:
    accounts = entry.get("accounts") if isinstance(entry, dict) else entry
    if not isinstance(accounts, list):
        return False
    return any(
        isinstance(a, dict) and a.get("enabled", True) is not False and a.get("status") != "disabled"
        for a in accounts
    )


def load_v2_pool_providers(pool_path: Path) -> set[str]:
    """Return bridged providers with >=1 usable account in V2 oauth-pool.json."""
    data = read_regular_json(pool_path) or {}
    providers = data.get("providers") if isinstance(data.get("providers"), dict) else data
    return {
        pid
        for pid, entry in providers.items()
        if pid in BRIDGED_OAUTH_PROVIDERS and _pool_entry_has_usable_account(entry)
    }


def load_v1_auth_classification(auth_path: Path) -> tuple[list[str], list[str]]:
    """Return sorted (api_ids, oauth_ids) from V1 auth.json without retaining secrets."""
    data = read_regular_json(auth_path) or {}
    api_ids: list[str] = []
    oauth_ids: list[str] = []
    for pid, entry in sorted(data.items()):
        if not isinstance(pid, str) or not isinstance(entry, dict):
            continue
        if entry.get("type") == "api" and isinstance(entry.get("key"), str) and entry["key"].strip():
            api_ids.append(pid)
        elif entry.get("type") == "oauth":
            oauth_ids.append(pid)
    return api_ids, oauth_ids


def load_v1_api_key(auth_path: Path, provider_id: str) -> str | None:
    """Read one V1 API key directly at submission time without storing in audit dicts."""
    entry = (read_regular_json(auth_path) or {}).get(provider_id)
    if not isinstance(entry, dict) or entry.get("type") != "api":
        return None
    key_val = entry.get("key")
    return key_val if isinstance(key_val, str) and key_val.strip() else None


def _is_custom_v1_provider(entry: dict[str, Any]) -> bool:
    if any(key in entry for key in ("npm", "package", "api")):
        return True
    options = entry.get("options")
    return isinstance(options, dict) and any(k in options for k in ("baseURL", "apiKey", "headers"))


def load_custom_providers(v1_cfg_path: Path, v2_cfg_path: Path) -> list[str]:
    """Return sorted custom V1 opencode.json(c) `provider` IDs absent from V2 `providers`."""
    v1_providers = (read_regular_jsonc(v1_cfg_path) or {}).get("provider")
    if not isinstance(v1_providers, dict):
        return []
    v2_cfg = read_regular_jsonc(v2_cfg_path) or {}
    v2_providers = v2_cfg.get("providers") if isinstance(v2_cfg.get("providers"), dict) else v2_cfg.get("provider")
    v2_keys = set(v2_providers.keys()) if isinstance(v2_providers, dict) else set()
    return sorted(
        key
        for key, val in v1_providers.items()
        if isinstance(key, str) and isinstance(val, dict) and _is_custom_v1_provider(val) and key not in v2_keys
    )


def connect_api_key(
    base_url: str, headers: dict[str, str], provider_id: str, api_key: str
) -> tuple[bool, str]:
    """Submit one API key in-process to POST /api/integration/{id}/connect/key."""
    url = f"{base_url}/api/integration/{quote(provider_id, safe='')}/connect/key"
    req = Request(
        url,
        data=json.dumps({"key": api_key}).encode("utf-8"),
        headers={**headers, "Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urlopen(req, timeout=15) as resp:  # nosec B310 - loopback verified
            status = getattr(resp, "status", 200)
            return (200 <= status < 300), f"HTTP {status}"
    except HTTPError as exc:
        return False, f"HTTP {exc.code}"
    except (URLError, OSError):
        return False, "service-unreachable"
