"""OpenCode profile and config-source selection for Buzz runtime anchors (GH#43210)."""

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import os
from pathlib import Path

from _team_interface_buzz_runtime_io import RuntimeError as BuzzRuntimeError


def v2_opencode_config_source():
    """Return the isolated OpenCode V2 configuration directory path."""
    explicit_dir = os.environ.get("AIDEVOPS_OPENCODE_V2_CONFIG_DIR", "").strip()
    if explicit_dir:
        return Path(os.path.expanduser(explicit_dir))
    explicit_home = os.environ.get("AIDEVOPS_OPENCODE_V2_CONFIG_HOME", "").strip()
    if explicit_home:
        return Path(os.path.expanduser(explicit_home)) / "opencode"
    v2_root = os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT", "").strip()
    root_path = (
        Path(os.path.expanduser(v2_root))
        if v2_root
        else Path.home() / ".aidevops" / "runtimes" / "opencode-v2"
    )
    return root_path / "config" / "opencode"


def _has_regular_opencode_config(directory):
    """Return whether directory and its opencode.json exist as non-symlink entries."""
    config_file = directory / "opencode.json"
    return all(
        (
            not directory.is_symlink(),
            directory.is_dir(),
            not config_file.is_symlink(),
            config_file.is_file(),
        )
    )


def resolve_buzz_opencode_profile():
    """Return the OpenCode profile (`v2` or `v1`) to anchor for Buzz runtimes."""
    explicit = os.environ.get("AIDEVOPS_OPENCODE_PROFILE", "").strip().lower()
    if explicit in {"v1", "v2"}:
        return explicit
    if explicit:
        raise BuzzRuntimeError(f"unsupported OpenCode runtime profile: {explicit}")
    if _has_regular_opencode_config(v2_opencode_config_source()):
        return "v2"
    if _has_regular_opencode_config(Path.home() / ".config" / "opencode"):
        return "v1"
    return "v2"


def opencode_config_source(opencode_profile=None):
    """Return the current private OpenCode configuration selected for pinning."""
    profile = opencode_profile or resolve_buzz_opencode_profile()
    source = (
        v2_opencode_config_source()
        if profile == "v2"
        else Path.home() / ".config" / "opencode"
    )
    config = source / "opencode.json"
    if source.is_symlink() or not source.is_dir():
        raise BuzzRuntimeError("OpenCode config directory is unavailable for runtime pinning")
    if config.is_symlink() or not config.is_file():
        raise BuzzRuntimeError("OpenCode config is unavailable for runtime pinning")
    return source


def verify_pinned_plugin_config(root, config_value, opencode_profile):
    """Verify the anchored config selects the pinned plugin and matches its profile."""
    plugin_dir = root / "agents" / "plugins" / "opencode-aidevops"
    if opencode_profile == "v2":
        expected_plugin = (plugin_dir / "v2-plugin").as_uri()
        if config_value.get("plugins") != [expected_plugin]:
            raise BuzzRuntimeError("pinned OpenCode config does not select the anchored V2 plugin")
        if any(legacy_key in config_value for legacy_key in ("plugin", "agent", "permission")):
            raise BuzzRuntimeError("pinned OpenCode V2 config contains legacy V1 keys")
        return
    expected_plugin = (plugin_dir / "index.mjs").as_uri()
    if config_value.get("plugin") != [expected_plugin]:
        raise BuzzRuntimeError("pinned OpenCode config does not select the anchored plugin")
