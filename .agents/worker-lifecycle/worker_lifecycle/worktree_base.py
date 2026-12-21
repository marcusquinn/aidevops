# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Resolve the operator-configured linked-worktree base directory."""

from __future__ import annotations

import json
import os
from pathlib import Path

from .permissions import FilePolicy, read_owned_file

_CONFIG_POLICY = FilePolicy("unsafe-repository-config", max_size=1048576, private=False)
_ENV_KEYS = ("AIDEVOPS_WORKTREE_BASE_DIR", "AIDEVOPS_WORKTREES_DIR")
_CONFIG_KEYS = ("worktree_base_dir", "worktrees_dir")


def _default_config_path() -> Path:
    env_path = os.environ.get("AIDEVOPS_REPOS_JSON", "").strip()
    if env_path:
        return Path(env_path).expanduser()
    return Path.home() / ".config" / "aidevops" / "repos.json"


def _base_from_config(config: Path) -> str:
    try:
        raw = read_owned_file(config, _CONFIG_POLICY)
        parsed = json.loads(raw.decode("utf-8"))
    except (OSError, ValueError):
        return ""
    if not isinstance(parsed, dict):
        return ""
    for key in _CONFIG_KEYS:
        value = parsed.get(key)
        if isinstance(value, str) and value.strip() and value.strip() != "null":
            return value.strip()
    return ""


def configured_worktree_base(config: Path | None = None) -> Path:
    """Resolve worktree base: env vars, then repos.json, then the default base."""
    for name in _ENV_KEYS:
        value = os.environ.get(name, "").strip()
        if value:
            return Path(value).expanduser()
    configured = _base_from_config(config if config is not None else _default_config_path())
    if configured:
        return Path(configured).expanduser()
    return Path.home() / "Git" / "_worktrees"


def resolved_worktree_base(config: Path | None = None) -> Path:
    """Return ``configured_worktree_base`` resolved when present."""
    base = configured_worktree_base(config)
    try:
        return base.resolve(strict=True)
    except OSError:
        return base
