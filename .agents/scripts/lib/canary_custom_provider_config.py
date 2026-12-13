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
import sys
from typing import Any

_LIB_DIR = Path(__file__).resolve().parent
if str(_LIB_DIR) not in sys.path:
    sys.path.insert(0, str(_LIB_DIR))

from canary_custom_provider_projection import (  # noqa: E402
    build_provider_entry,
    derive_base_url,
    is_valid_http_url,
    is_valid_provider_name,
)
from opencode_v2_jsonc import read_regular_jsonc, resolve_v1_opencode_config  # noqa: E402

_V2_DIR_ENVS = (
    ("AIDEVOPS_OPENCODE_V2_CONFIG_DIR", ""),
    ("AIDEVOPS_OPENCODE_V2_CONFIG_HOME", "opencode"),
    ("AIDEVOPS_OPENCODE_V2_ROOT", "config/opencode"),
)


def _resolve_config_path(profile: str, v1_explicit: str, v2_explicit: str) -> Path:
    direct_env = "AIDEVOPS_OPENCODE_V2_CONFIG" if profile == "v2" else "OPENCODE_CONFIG"
    direct = (v2_explicit if profile == "v2" else v1_explicit) or os.environ.get(direct_env, "").strip()
    if direct:
        return Path(direct).expanduser()
    if profile == "v2":
        for env_name, suffix in _V2_DIR_ENVS:
            val = os.environ.get(env_name, "").strip()
            if val:
                base = Path(val).expanduser()
                return resolve_v1_opencode_config(config_dir=base / suffix if suffix else base)
        return resolve_v1_opencode_config(config_dir=Path.home() / ".aidevops/runtimes/opencode-v2/config/opencode")
    xdg = os.environ.get("XDG_CONFIG_HOME", "").strip()
    cfg_dir = (Path(xdg).expanduser() if xdg else Path.home() / ".config") / "opencode"
    return resolve_v1_opencode_config(config_dir=cfg_dir)


def _load_source_provider(profile: str, provider_id: str, v1_explicit: str, v2_explicit: str) -> dict[str, Any]:
    cfg = read_regular_jsonc(_resolve_config_path(profile, v1_explicit, v2_explicit)) or {}
    for section in (("providers", "provider") if profile == "v2" else ("provider",)):
        entries = cfg.get(section)
        candidate = entries.get(provider_id) if isinstance(entries, dict) else None
        if isinstance(candidate, dict):
            return candidate
    return {}


def _write_json_atomic(target_path: Path, payload: dict[str, Any]) -> None:
    tmp_path = target_path.with_suffix(f".tmp.{os.getpid()}")
    encoded = (json.dumps(payload, indent=2) + "\n").encode("utf-8")
    try:
        fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            os.write(fd, encoded)
        finally:
            os.close(fd)
        os.replace(tmp_path, target_path)
    except OSError:
        tmp_path.unlink(missing_ok=True)
        raise


def _run_merge(args: argparse.Namespace) -> None:
    target_path = Path(args.target)
    checks = (
        (is_valid_provider_name(args.provider), f"invalid provider name: {args.provider}"),
        (bool(args.model) and not any(ch.isspace() for ch in args.model), f"invalid model id: {args.model}"),
        (is_valid_http_url(args.endpoint), f"invalid endpoint url: {args.endpoint}"),
        (not target_path.is_symlink() and target_path.is_file(), f"target config is not a regular file: {target_path}"),
    )
    for ok, msg in checks:
        if not ok:
            raise ValueError(msg)

    target_cfg = json.loads(target_path.read_text(encoding="utf-8"))
    if not isinstance(target_cfg, dict):
        raise ValueError("target config must be a JSON object")

    source = _load_source_provider(args.profile, args.provider, args.v1_config, args.v2_config)
    entry = build_provider_entry(
        args.profile, args.provider, args.model, derive_base_url(args.endpoint), source
    )
    target_cfg["providers" if args.profile == "v2" else "provider"] = {args.provider: entry}
    _write_json_atomic(target_path, target_cfg)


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
    try:
        _run_merge(parser.parse_args(argv))
    except (OSError, ValueError) as exc:
        print(f"canary custom provider config failed: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
