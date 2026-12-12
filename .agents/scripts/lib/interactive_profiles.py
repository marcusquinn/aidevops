"""Interactive visibility and ownership shared by the OpenCode config writers."""

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn

import json
import os

from discovery_utils import atomic_json_write


def specialists_visible():
    """Opt back into the specialist picker without changing worker registration."""
    return os.environ.get("AIDEVOPS_SPECIALIST_VISIBILITY", "hide") == "show"


def merge_generated_profiles(existing, generated, config_path, normalize=None):
    """Refresh exact generated definitions; preserve same-name operator changes.

    A sidecar records the last generated definitions so even visibility-only
    operator changes survive. Adopt legacy definitions only on an exact match
    apart from the formerly absent hidden field, not by name or prompt alone.
    """
    manifest_path = config_path + ".aidevops-profiles.json"
    try:
        with open(manifest_path, encoding="utf-8") as handle:
            managed = json.load(handle)
        if not isinstance(managed, dict):
            managed = {}
    except (OSError, ValueError):
        managed = {}
    merged = dict(existing)
    for name, candidate in generated.items():
        previous = existing.get(name)
        recorded = managed.get(name)
        if normalize and isinstance(recorded, dict):
            recorded = normalize(recorded)
        legacy_match = (isinstance(previous, dict) and "hidden" not in previous and
                        previous == {key: value for key, value in candidate.items() if key != "hidden"})
        if previous is None or previous == candidate or previous == recorded or legacy_match:
            merged[name] = candidate
            managed[name] = candidate
    atomic_json_write(manifest_path, managed)
    return merged


def select_coordinator(config, agents):
    """Keep the host fallback when an operator Build+ cannot be selected."""
    coordinator = agents.get("Build+", {})
    if (coordinator.get("mode") == "primary" and not coordinator.get("hidden")
            and not coordinator.get("disable")):
        config["default_agent"] = "Build+"
    else:
        if agents.get("build") == {"disable": True}:
            agents.pop("build")
        if config.get("default_agent") == "Build+":
            config.pop("default_agent")
