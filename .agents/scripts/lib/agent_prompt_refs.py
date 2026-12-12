"""Guard generated agent maps against missing managed prompt files (GH#41001)."""

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn

import os
import sys

MANAGED_PROMPT_PREFIX = "{file:~/.aidevops/agents/"


def _operator_profile(prior, generated):
    """Model-only seed entries are not replacements for a generated profile."""
    source = prior.get("prompt") or prior.get("system")
    if not source:
        return bool(prior.keys() - {"model", "variant"})
    expected = generated.get("prompt") or generated.get("system")
    return source not in (expected, MANAGED_PROMPT_PREFIX + "prompts/build.txt}")


def merge_generated_profiles(existing, generated):
    """Refresh managed profiles but never replace a same-name operator prompt."""
    merged = dict(existing)
    for name, profile in generated.items():
        prior = existing.get(name)
        if isinstance(prior, dict) and not profile.get("disable"):
            if prior.get("disable") or _operator_profile(prior, profile):
                continue
            pins = {key: prior[key] for key in ("model", "variant") if prior.get(key)}
            profile = {**pins, **profile}
        merged[name] = profile
    return merged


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
