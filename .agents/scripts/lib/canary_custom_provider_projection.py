# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Pure projection and sanitization helpers for canary_custom_provider_config (GH#42647)."""

from __future__ import annotations

import re
from typing import Any

_PROVIDER_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
_HTTP_URL_RE = re.compile(r"^https?://[^/\s\x00-\x1f\x7f]+(?:/[^\s\x00-\x1f\x7f]*)?$")
_ENDPOINT_SUFFIXES = ("/chat/completions", "/completions", "/responses", "/messages", "/models")
_SECRET_SUBSTRINGS = ("key", "token", "secret", "auth", "pass", "header", "cookie", "credential")


def is_valid_provider_name(name: str) -> bool:
    return bool(_PROVIDER_RE.match(name))


def is_valid_http_url(url: Any) -> bool:
    return isinstance(url, str) and bool(_HTTP_URL_RE.match(url))


def derive_base_url(endpoint: str) -> str:
    cleaned = endpoint.rstrip("/")
    lowered = cleaned.lower()
    for suffix in _ENDPOINT_SUFFIXES:
        if lowered.endswith(suffix):
            return cleaned[: -len(suffix)].rstrip("/") or cleaned
    return cleaned


def sanitize_value(val: Any) -> Any:
    if isinstance(val, dict):
        return {
            k: sanitize_value(v)
            for k, v in val.items()
            if isinstance(k, str) and not any(s in k.lower() for s in _SECRET_SUBSTRINGS)
        }
    if isinstance(val, list):
        return [sanitize_value(item) for item in val]
    return val


def _first_str(mapping: dict[str, Any], *keys: str) -> str:
    for key in keys:
        val = mapping.get(key)
        if isinstance(val, str) and val.strip():
            return val
    return ""


def build_provider_entry(
    profile: str, provider_id: str, model_id: str, fallback_base_url: str, source: dict[str, Any]
) -> dict[str, Any]:
    is_v2 = profile == "v2"
    settings_key, alt_settings_key = ("settings", "options") if is_v2 else ("options", "settings")
    pkg_key, alt_pkg_key = ("package", "npm") if is_v2 else ("npm", "package")

    entry: dict[str, Any] = {"name": _first_str(source, "name") or provider_id}
    api_val = _first_str(source, "api")
    if api_val:
        entry["api"] = api_val
    pkg_val = _first_str(source, pkg_key, alt_pkg_key) or ("" if is_v2 else "@ai-sdk/openai-compatible")
    if pkg_val:
        entry[pkg_key] = pkg_val

    raw_settings = source.get(settings_key) if isinstance(source.get(settings_key), dict) else source.get(alt_settings_key)
    settings = sanitize_value(raw_settings) if isinstance(raw_settings, dict) else {}
    if not is_valid_http_url(settings.setdefault("baseURL", fallback_base_url)):
        raise ValueError(f"invalid baseURL in provider config for {provider_id}")

    raw_models = source.get("models")
    models = sanitize_value(raw_models) if isinstance(raw_models, dict) else {}
    if not isinstance(models.get(model_id), dict):
        models[model_id] = {"name": model_id}

    entry[settings_key] = settings
    entry["models"] = models
    return entry
