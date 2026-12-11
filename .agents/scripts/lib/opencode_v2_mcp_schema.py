# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Canonical V1 <-> V2 OpenCode MCP server schema converters (GH#42530).

Aligned with ``v2-mcp-adapter.mjs`` and the pinned ``@opencode/cli`` V2 OpenAPI
schemas (``Mcp.LocalConfigEncoded``, ``Mcp.RemoteConfigEncoded``,
``Mcp.OAuthConfigEncoded`` — all ``additionalProperties: false``).
"""

from __future__ import annotations

from typing import Any

_LOCAL_ALLOWED_KEYS = frozenset(
    {"type", "command", "cwd", "environment", "disabled", "codemode", "timeout", "protocol", "pool"}
)
_REMOTE_ALLOWED_KEYS = frozenset(
    {"type", "url", "headers", "oauth", "disabled", "codemode", "timeout", "protocol", "pool"}
)
_TIMEOUT_KEYS = frozenset({"startup", "catalog", "execution"})
_OAUTH_V1_TO_V2: dict[str, str] = {
    "clientId": "client_id",
    "client_id": "client_id",
    "clientSecret": "client_secret",
    "client_secret": "client_secret",
    "scope": "scope",
    "callbackPort": "callback_port",
    "callback_port": "callback_port",
    "redirectUri": "redirect_uri",
    "redirect_uri": "redirect_uri",
    "authServerMetadataUrl": "auth_server_metadata_url",
    "auth_server_metadata_url": "auth_server_metadata_url",
}
_OAUTH_V2_TO_V1: dict[str, str] = {
    "client_id": "clientId",
    "client_secret": "clientSecret",
    "scope": "scope",
    "callback_port": "callbackPort",
    "redirect_uri": "redirectUri",
    "auth_server_metadata_url": "authServerMetadataUrl",
}


def _is_positive_number(value: Any) -> bool:
    return not isinstance(value, bool) and isinstance(value, (int, float)) and value > 0


def _convert_timeout_to_v2(value: Any) -> dict[str, int] | None:
    """Convert V1 scalar ms timeout or structured timeout dict to V2 Mcp.TimeoutConfig."""
    if _is_positive_number(value):
        return {"execution": int(value)}
    if not isinstance(value, dict):
        return None
    cleaned = {
        key: int(value[key])
        for key in _TIMEOUT_KEYS
        if key in value and _is_positive_number(value[key])
    }
    return cleaned or None


def _convert_oauth_field(mapped: str, val: Any) -> Any:
    if mapped == "callback_port":
        ok = not isinstance(val, bool) and isinstance(val, int) and 1 <= val <= 65535
        return val if ok else None
    return val if isinstance(val, str) else None


def _convert_oauth_to_v2(value: Any) -> dict[str, Any] | bool | None:
    """Convert V1 remote oauth config (camelCase or snake_case) to V2 Mcp.OAuthConfigEncoded."""
    if value is False:
        return False
    if not isinstance(value, dict):
        return None
    converted: dict[str, Any] = {}
    for key, val in value.items():
        mapped = _OAUTH_V1_TO_V2.get(key)
        coerced = _convert_oauth_field(mapped, val) if mapped and val is not None else None
        if mapped and coerced is not None:
            converted[mapped] = coerced
    return converted


def mcp_server_to_v2(server: dict[str, Any]) -> dict[str, Any]:
    """Convert one V1 MCP server entry into native OpenCode V2 schema."""
    raw_type = server.get("type")
    server_type = raw_type if raw_type in ("local", "remote") else ("remote" if "url" in server else "local")
    result = {k: v for k, v in server.items() if k not in {"enabled", "env", "timeout", "oauth"}}
    result["type"] = server_type
    if isinstance(server.get("enabled"), bool):
        result["disabled"] = not server["enabled"]
    if isinstance(server.get("env"), dict) and server["env"]:
        result["environment"] = dict(server["env"])
    v2_timeout = _convert_timeout_to_v2(server.get("timeout")) if "timeout" in server else None
    if v2_timeout is not None:
        result["timeout"] = v2_timeout
    v2_oauth = _convert_oauth_to_v2(server.get("oauth")) if server_type == "remote" and "oauth" in server else None
    if v2_oauth is not None:
        result["oauth"] = v2_oauth
    allowed = _REMOTE_ALLOWED_KEYS if server_type == "remote" else _LOCAL_ALLOWED_KEYS
    return {key: val for key, val in result.items() if key in allowed}


def _convert_timeout_to_v1(timeout_val: Any) -> int | None:
    if isinstance(timeout_val, dict):
        scalar = timeout_val.get("execution") or timeout_val.get("catalog") or timeout_val.get("startup")
        return int(scalar) if _is_positive_number(scalar) else None
    return int(timeout_val) if _is_positive_number(timeout_val) else None


def mcp_server_to_v1(server: dict[str, Any]) -> dict[str, Any]:
    """Convert one V2 MCP server entry back to OpenCode V1 schema."""
    result = {k: v for k, v in server.items() if k not in {"disabled", "environment", "timeout", "oauth"}}
    if isinstance(server.get("disabled"), bool):
        result["enabled"] = not server["disabled"]
    if isinstance(server.get("environment"), dict) and server["environment"]:
        result["env"] = dict(server["environment"])
    v1_timeout = _convert_timeout_to_v1(server.get("timeout")) if "timeout" in server else None
    if v1_timeout is not None:
        result["timeout"] = v1_timeout
    oauth_val = server.get("oauth")
    if oauth_val is False:
        result["oauth"] = False
    elif isinstance(oauth_val, dict):
        result["oauth"] = {_OAUTH_V2_TO_V1.get(key, key): val for key, val in oauth_val.items()}
    return result
