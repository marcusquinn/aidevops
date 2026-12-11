#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Project one declared custom provider into an isolated canary opencode.json (GH#42647).

Reads at most one selected provider entry from the operator's active V1 or V2
OpenCode config (refusing symlinks via opencode_v2_jsonc.read_regular_jsonc),
strips inline secret/header fields, falls back to a minimal OpenAI-compatible
definition derived from the validated routing-table endpoint, and writes the
merged isolated config with 0600 permissions.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import sys
from typing import Any

# Ensure sibling helper imports resolve when invoked directly as a script.
_LIB_DIR = Path(__file__).resolve().parent
if str(_LIB_DIR) not in sys.path:
    sys.path.insert(0, str(_LIB_DIR))

from opencode_v2_jsonc import read_regular_jsonc, resolve_v1_opencode_config  # noqa: E402

_PROVIDER_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
_HTTP_URL_RE = re.compile(r"^https?://[^/\s\x00-\x1f\x7f]+(?:/[^\s\x00-\x1f\x7f]*)?$")
_ENDPOINT_SUFFIXES = (
    "/chat/completions",
    "/completions",
    "/responses",
    "/messages",
    "/models",
)
_SECRET_KEY_SUBSTRINGS = (
    "key",
    "token",
    "secret",
    "auth",
    "pass",
    "header",
    "cookie",
    "credential",
)


def _is_valid_http_url(url: Any) -> bool:
    return isinstance(url, str) and bool(_HTTP_URL_RE.match(url))


def _derive_base_url(endpoint: str) -> str:
    cleaned = endpoint.rstrip("/")
    lowered = cleaned.lower()
    for suffix in _ENDPOINT_SUFFIXES:
        if lowered.endswith(suffix):
            return cleaned[: -len(suffix)].rstrip("/") or cleaned
    return cleaned


def _is_secret_key(name: str) -> bool:
    low = name.lower()
    return any(part in low for part in _SECRET_KEY_SUBSTRINGS)


def _sanitize_mapping(raw: Any) -> dict[str, Any]:
    """Recursively copy a JSON object while stripping secret-bearing keys."""
    if not isinstance(raw, dict):
        return {}
    out: dict[str, Any] = {}
    for key, val in raw.items():
        if not isinstance(key, str) or _is_secret_key(key):
            continue
        if isinstance(val, dict):
            out[key] = _sanitize_mapping(val)
        elif isinstance(val, list):
            out[key] = [
                _sanitize_mapping(item) if isinstance(item, dict) else item
                for item in val
            ]
        else:
            out[key] = val
    return out


def _resolve_v2_config_path(explicit: str = "") -> Path:
    if explicit:
        return Path(explicit).expanduser()
    env_cfg = os.environ.get("AIDEVOPS_OPENCODE_V2_CONFIG", "").strip()
    if env_cfg:
        return Path(env_cfg).expanduser()
    env_dir = os.environ.get("AIDEVOPS_OPENCODE_V2_CONFIG_DIR", "").strip()
    if env_dir:
        return resolve_v1_opencode_config(config_dir=Path(env_dir).expanduser())
    env_home = os.environ.get("AIDEVOPS_OPENCODE_V2_CONFIG_HOME", "").strip()
    if env_home:
        return resolve_v1_opencode_config(
            config_dir=Path(env_home).expanduser() / "opencode"
        )
    v2_root = os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT", "").strip()
    base_root = (
        Path(v2_root).expanduser()
        if v2_root
        else (Path.home() / ".aidevops" / "runtimes" / "opencode-v2")
    )
    return resolve_v1_opencode_config(config_dir=base_root / "config" / "opencode")


def _resolve_v1_config_path(explicit: str = "") -> Path:
    if explicit:
        return Path(explicit).expanduser()
    env_cfg = os.environ.get("OPENCODE_CONFIG", "").strip()
    if env_cfg:
        return Path(env_cfg).expanduser()
    xdg_cfg = os.environ.get("XDG_CONFIG_HOME", "").strip()
    config_dir = (
        Path(xdg_cfg).expanduser() / "opencode"
        if xdg_cfg
        else (Path.home() / ".config" / "opencode")
    )
    return resolve_v1_opencode_config(config_dir=config_dir)


def _load_source_provider(
    profile: str, provider_id: str, v1_explicit: str, v2_explicit: str
) -> dict[str, Any] | None:
    if profile == "v2":
        cfg = read_regular_jsonc(_resolve_v2_config_path(v2_explicit)) or {}
        for section in ("providers", "provider"):
            entries = cfg.get(section)
            if isinstance(entries, dict) and isinstance(entries.get(provider_id), dict):
                return entries[provider_id]
        return None
    cfg = read_regular_jsonc(_resolve_v1_config_path(v1_explicit)) or {}
    entries = cfg.get("provider")
    if isinstance(entries, dict) and isinstance(entries.get(provider_id), dict):
        return entries[provider_id]
    return None


def _build_provider_entry(
    profile: str,
    provider_id: str,
    model_id: str,
    fallback_base_url: str,
    source_entry: dict[str, Any] | None,
) -> dict[str, Any] | None:
    is_v2 = profile == "v2"
    settings_key = "settings" if is_v2 else "options"
    pkg_key = "package" if is_v2 else "npm"

    entry: dict[str, Any] = {}
    raw_settings: dict[str, Any] = {}
    raw_models: dict[str, Any] = {}

    if isinstance(source_entry, dict):
        name = source_entry.get("name")
        if isinstance(name, str) and name.strip():
            entry["name"] = name
        api_val = source_entry.get("api")
        if isinstance(api_val, str) and api_val.strip():
            entry["api"] = api_val
        pkg_val = source_entry.get(pkg_key) or (
            source_entry.get("npm") if is_v2 else source_entry.get("package")
        )
        if isinstance(pkg_val, str) and pkg_val.strip():
            entry[pkg_key] = pkg_val
        src_settings = source_entry.get(settings_key)
        if not isinstance(src_settings, dict):
            alt_key = "options" if is_v2 else "settings"
            src_settings = source_entry.get(alt_key)
        raw_settings = _sanitize_mapping(src_settings)
        src_models = source_entry.get("models")
        if isinstance(src_models, dict):
            raw_models = _sanitize_mapping(src_models)

    entry.setdefault("name", provider_id)
    if not is_v2:
        entry.setdefault("npm", "@ai-sdk/openai-compatible")

    if "baseURL" in raw_settings:
        if not _is_valid_http_url(raw_settings["baseURL"]):
            return None
    else:
        raw_settings["baseURL"] = fallback_base_url

    if model_id not in raw_models or not isinstance(raw_models.get(model_id), dict):
        raw_models[model_id] = {"name": model_id}

    entry[settings_key] = raw_settings
    entry["models"] = raw_models
    return entry


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Merge one declared custom provider into an isolated canary config."
    )
    parser.add_argument("--profile", choices=("v1", "v2"), required=True)
    parser.add_argument("--provider", required=True)
    parser.add_argument("--model", required=True)
    parser.add_argument("--endpoint", required=True)
    parser.add_argument("--target", required=True)
    parser.add_argument("--v1-config", default="")
    parser.add_argument("--v2-config", default="")
    args = parser.parse_args(argv)

    if not _PROVIDER_RE.match(args.provider):
        print(f"invalid provider name: {args.provider}", file=sys.stderr)
        return 1
    if not args.model or any(ch.isspace() for ch in args.model):
        print(f"invalid model id: {args.model}", file=sys.stderr)
        return 1
    if not _is_valid_http_url(args.endpoint):
        print(f"invalid endpoint url: {args.endpoint}", file=sys.stderr)
        return 1

    target_path = Path(args.target)
    if target_path.is_symlink() or not target_path.is_file():
        print(f"target config is not a regular file: {target_path}", file=sys.stderr)
        return 1

    try:
        target_cfg = json.loads(target_path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        print(f"failed to read target config: {exc}", file=sys.stderr)
        return 1
    if not isinstance(target_cfg, dict):
        print("target config must be a JSON object", file=sys.stderr)
        return 1

    fallback_base = _derive_base_url(args.endpoint)
    source_entry = _load_source_provider(
        args.profile, args.provider, args.v1_config, args.v2_config
    )
    provider_entry = _build_provider_entry(
        args.profile, args.provider, args.model, fallback_base, source_entry
    )
    if provider_entry is None:
        print(f"invalid baseURL in provider config for {args.provider}", file=sys.stderr)
        return 1

    top_key = "providers" if args.profile == "v2" else "provider"
    target_cfg[top_key] = {args.provider: provider_entry}

    tmp_path = target_path.with_suffix(f".tmp.{os.getpid()}")
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    try:
        fd = os.open(tmp_path, flags, 0o600)
        try:
            os.write(fd, (json.dumps(target_cfg, indent=2) + "\n").encode("utf-8"))
        finally:
            os.close(fd)
        os.replace(tmp_path, target_path)
    except OSError as exc:
        try:
            tmp_path.unlink()
        except OSError:
            pass
        print(f"failed to write isolated config: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
