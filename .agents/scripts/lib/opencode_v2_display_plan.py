# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Allowlisted OpenCode V1->V2 display preference extraction and planning (GH#43490)."""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any

from opencode_v2_jsonc import read_regular_jsonc
from opencode_v2_mcp_audit import read_regular_json

# #aidevops:trust-boundary: strictly allowlist pure display keys; never copy
# plugins, credentials, providers, MCP definitions, permissions, or server config.
_ALLOWED_THEME_KEYS = frozenset({"name", "mode"})
_ALLOWED_DIFFS_KEYS = frozenset({"view", "tree"})
_ALLOWED_TABS_KEYS = frozenset({"mode", "layout", "indicators"})
_ALLOWED_SESSION_DISPLAY_KEYS = frozenset(
    {"sidebar", "terminal", "scrollbar", "thinking", "markdown", "grouping", "image_preview"}
)
V2_CLI_SCHEMA_URL = "https://opencode.ai/v2/cli.json"
SPECIALIST_HINT = (
    "settings-helper.sh set runtime.opencode.specialist_visibility show && opencode2 service restart"
)


def detect_tabby_env(override: bool | None = None) -> bool:
    """Return True when running inside Tabby (matches tool-install.sh:1213)."""
    if override is not None:
        return override
    return os.environ.get("TERM_PROGRAM") == "Tabby" or bool(
        os.environ.get("TABBY_CONFIG_DIRECTORY", "").strip()
    )


def _filter_dict(raw: Any, allowed: frozenset[str]) -> dict[str, Any]:
    if not isinstance(raw, dict):
        return {}
    return {
        k: v
        for k, v in raw.items()
        if isinstance(k, str) and k in allowed and isinstance(v, (str, bool, int, float))
    }


def extract_display_prefs(raw: dict[str, Any]) -> dict[str, dict[str, Any]]:
    """Extract only allowlisted display preference sections from a V1 tui/cli config."""
    out: dict[str, dict[str, Any]] = {}
    theme = raw.get("theme")
    if isinstance(theme, str) and theme.strip():
        out["theme"] = {"name": theme.strip()}
    elif isinstance(theme, dict):
        filtered = _filter_dict(theme, _ALLOWED_THEME_KEYS)
        if filtered:
            out["theme"] = filtered

    diffs = _filter_dict(raw.get("diffs"), _ALLOWED_DIFFS_KEYS)
    diff_style = raw.get("diff_style")
    if isinstance(diff_style, str) and diff_style.strip() and "view" not in diffs:
        diffs["view"] = diff_style.strip()
    for section, values in (
        ("diffs", diffs),
        ("tabs", _filter_dict(raw.get("tabs"), _ALLOWED_TABS_KEYS)),
        ("session", _filter_dict(raw.get("session"), _ALLOWED_SESSION_DISPLAY_KEYS)),
    ):
        if values:
            out[section] = values
    return out


def _read_v1_sources(v1_dir: Path) -> tuple[dict[str, dict[str, Any]], list[Path]]:
    merged: dict[str, dict[str, Any]] = {}
    sources: list[Path] = []
    for stem in ("tui", "cli"):
        for ext in (".json", ".jsonc"):
            candidate = v1_dir / f"{stem}{ext}"
            data = read_regular_jsonc(candidate)
            if data is None:
                continue
            sources.append(candidate)
            for section, values in extract_display_prefs(data).items():
                merged.setdefault(section, {}).update(values)
            break
    return merged, sources


def compute_display_plan(
    v1_dir: Path, v2_cli_path: Path, is_tabby: bool
) -> dict[str, Any]:
    """Compute non-destructive additions for isolated V2 cli.json."""
    v1_prefs, sources = _read_v1_sources(v1_dir)
    if is_tabby and "mode" not in v1_prefs.get("tabs", {}):
        v1_prefs.setdefault("tabs", {})["mode"] = "off"

    existing = read_regular_json(v2_cli_path) or {}
    additions: dict[str, dict[str, Any]] = {}
    preserved: list[str] = []
    for section, values in sorted(v1_prefs.items()):
        cur_section = existing.get(section)
        cur_map = cur_section if isinstance(cur_section, dict) else {}
        for key, val in sorted(values.items()):
            if key in cur_map:
                preserved.append(f"{section}.{key}")
            else:
                additions.setdefault(section, {})[key] = val

    return {
        "v2_cli_path": str(v2_cli_path),
        "sources": [str(p) for p in sources],
        "is_tabby": is_tabby,
        "additions": additions,
        "preserved": preserved,
        "specialist_hint": SPECIALIST_HINT,
    }


def describe_additions(additions: dict[str, dict[str, Any]]) -> list[str]:
    """Format planned display additions as sorted display lines."""
    return [
        f"{section}.{key} = {json.dumps(val)}"
        for section, values in sorted(additions.items())
        for key, val in sorted(values.items())
    ]
