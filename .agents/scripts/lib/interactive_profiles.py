"""Interactive visibility and ownership shared by the OpenCode config writers."""

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn

import json
import os

from discovery_utils import atomic_json_write


def _read_specialist_visibility_setting():
    """Read runtime.opencode.specialist_visibility from settings.json fail-safely."""
    settings_path = os.environ.get("AIDEVOPS_SETTINGS_FILE") or os.path.join(
        os.path.expanduser("~"), ".config", "aidevops", "settings.json"
    )
    try:
        with open(settings_path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    runtime = data.get("runtime")
    opencode = runtime.get("opencode") if isinstance(runtime, dict) else None
    return opencode.get("specialist_visibility") if isinstance(opencode, dict) else None


def specialists_visible():
    """Opt back into the specialist picker without changing worker registration."""
    override = os.environ.get("AIDEVOPS_SPECIALIST_VISIBILITY", "").strip()
    if override:
        return override == "show"
    return _read_specialist_visibility_setting() == "show"


def recorded_profiles(config_path):
    """Missing or invalid generation evidence cannot establish ownership."""
    try:
        with open(config_path + ".aidevops-profiles.json", encoding="utf-8") as handle:
            managed = json.load(handle)
    except (OSError, ValueError):
        return {}
    return managed if isinstance(managed, dict) else {}


def _refreshable(previous, recorded, candidate):
    """Allow model-only seeds and exact pre-visibility definitions, not custom edits."""
    if previous is None or (isinstance(recorded, dict) and previous == recorded):
        return True
    if not isinstance(previous, dict):
        return False
    if not previous.keys() - {"model", "variant"}:
        return True
    legacy = candidate.copy()
    legacy.pop("hidden", None)
    return previous == legacy


def merge_generated_profiles(existing, generated, config_path, normalize=None):
    """Update only managed profiles. Even a visibility-only operator edit wins."""
    managed = recorded_profiles(config_path)
    merged = dict(existing)
    for name, candidate in generated.items():
        previous = existing.get(name)
        recorded = managed.get(name)
        if normalize and isinstance(recorded, dict):
            recorded = normalize(recorded)
        if not _refreshable(previous, recorded, candidate):
            continue
        pins = {key: value for key, value in (previous or {}).items() if key in ("model", "variant")}
        merged[name] = managed[name] = {**pins, **candidate}
    atomic_json_write(config_path + ".aidevops-profiles.json", managed)
    return merged


def select_coordinator(config, agents):
    """Keep the host fallback when an operator Build+ cannot be selected."""
    coordinator = agents.get("Build+", {})
    if (coordinator.get("mode") == "primary" and not coordinator.get("hidden")
            and not coordinator.get("disable")):
        config["default_agent"] = "Build+"
        return

    if agents.get("build") == {"disable": True}:
        agents.pop("build")
    if config.get("default_agent") == "Build+":
        config.pop("default_agent")
