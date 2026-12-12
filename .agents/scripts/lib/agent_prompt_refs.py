"""Guard generated agent maps against missing managed prompt files (GH#41001)."""

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn

import json
import os
import sys

from discovery_utils import atomic_json_write

MANAGED_PROMPT_PREFIX = "{file:~/.aidevops/agents/"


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
    if previous is None or previous == recorded:
        return True
    if not isinstance(previous, dict):
        return False
    if not previous.keys() - {"model", "variant"}:
        return True
    return "hidden" not in previous and previous == {
        key: value for key, value in candidate.items() if key != "hidden"
    }


def merge_generated_profiles(existing, generated, config_path, normalize=None):
    """Update only managed profiles. Even a visibility-only operator edit wins."""
    managed = recorded_profiles(config_path)
    merged = dict(existing)
    for name, profile in generated.items():
        prior = existing.get(name)
        recorded = managed.get(name)
        if normalize and isinstance(recorded, dict):
            recorded = normalize(recorded)
        if not _refreshable(prior, recorded, profile):
            continue
        pins = {key: value for key, value in (prior or {}).items() if key in ("model", "variant")}
        merged[name] = managed[name] = {**pins, **profile}
    atomic_json_write(config_path + ".aidevops-profiles.json", managed)
    return merged


def select_coordinator(config, agents):
    """Keep a native fallback when the operator's Build+ cannot be selected."""
    coordinator = agents.get("Build+", {})
    if (coordinator.get("mode") == "primary" and not coordinator.get("hidden")
            and not coordinator.get("disable")):
        config["default_agent"] = "Build+"
        return
    if agents.get("build") == {"disable": True}:
        agents.pop("build")
    if config.get("default_agent") == "Build+":
        config.pop("default_agent")


def _managed_prompt_path(ref, agents_dir):
    """Absolute path for a managed ``{file:~/.aidevops/agents/...}`` ref, else None."""
    if not isinstance(ref, str) or not ref.startswith(MANAGED_PROMPT_PREFIX) or not ref.endswith("}"):
        return None
    return os.path.join(agents_dir, ref[len(MANAGED_PROMPT_PREFIX):-1])


def _has_missing_prompt(agent, agents_dir):
    if not isinstance(agent, dict):
        return False
    paths = (_managed_prompt_path(agent.get(key), agents_dir) for key in ("prompt", "system"))
    return any(path is not None and not os.path.exists(path) for path in paths)


def prune_missing_prompt_agents(agents, agents_dir):
    """Drop agent entries whose managed prompt file does not resolve.

    Generators merge the previous ``agent`` map, so an entry for a private
    primary agent survives after its symlink leaves the runtime bundle. OpenCode
    rejects the whole config on one bad ``{file:...}`` reference and then fails
    to start in every repository; dropping the entry keeps startup working
    until the next agent-source sync restores it. Returns the removed names.
    """
    if not isinstance(agents, dict):
        return []
    removed = [name for name, agent in agents.items() if _has_missing_prompt(agent, agents_dir)]
    for name in removed:
        del agents[name]
        print(f"  Warning: dropped agent '{name}': its prompt file is missing from {agents_dir} "
              "(run: agent-sources-helper.sh sync)", file=sys.stderr)
    return removed
