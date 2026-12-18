"""Sanitize deployed agent trees before immutable Buzz runtime anchoring."""

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

from functools import partial
from pathlib import Path
import re
import shutil
import sys


GENERATED_PLUGIN_DEPENDENCIES = Path("plugins/opencode-aidevops/node_modules")
TRANSIENT_AGENT_IGNORE = shutil.ignore_patterns(".DS_Store", "__pycache__", "*.pyc")
# setup.sh links these to stable user state outside the bundle (GH#34088).
# Anchors snapshot their contents so overrides such as custom routing apply
# and the anchor stays immutable and free of absolute links.
USER_STATE_LINKS = ("custom", "draft")


def pinned_agents_copy_ignore(source_agents, directory, names):
    """Ignore transient files, separately pinned dependencies and user-state links."""
    ignored = set(TRANSIENT_AGENT_IGNORE(directory, names))
    relative_directory = Path(directory).relative_to(source_agents)
    if relative_directory == GENERATED_PLUGIN_DEPENDENCIES.parent:
        ignored.add(GENERATED_PLUGIN_DEPENDENCIES.name)
    if relative_directory == Path("."):
        ignored.update(
            name for name in USER_STATE_LINKS
            if name in names and (Path(directory) / name).is_symlink()
        )
    return ignored


def copy_user_state_snapshots(source_agents, destination):
    """Copy linked custom/draft trees as real directories inside the anchor."""
    for name in USER_STATE_LINKS:
        link = Path(source_agents) / name
        if not link.is_symlink():
            continue
        target = link.resolve(strict=False)
        if not target.is_dir():
            continue
        shutil.copytree(target, Path(destination) / name, symlinks=True, ignore=TRANSIENT_AGENT_IGNORE)


FILE_REFERENCE = re.compile(r"\{file:([^}]+)\}")


def missing_prompt_file(prompt, pinned_agents, staged_agents):
    """Return the first pinned {file:} prompt path absent from the staged tree."""
    prefix = str(pinned_agents) + "/"
    for reference in FILE_REFERENCE.findall(prompt):
        relative = reference[len(prefix):]
        if reference.startswith(prefix) and not (Path(staged_agents) / relative).is_file():
            return relative
    return None


def drop_unsatisfiable_agent_prompts(config, pinned_agents, staged_agents):
    """Drop agent entries whose {file:} prompt is absent from the pinned tree.

    OpenCode rejects the whole config for one missing file reference, so
    deployed-only private agents are removed with a named warning (GH#41018).
    Supports both V1 (`agent`) and V2 (`agents`) config maps (GH#43210).
    """
    for section_key in ("agent", "agents"):
        agents = config.get(section_key)
        for name in list(agents if isinstance(agents, dict) else ()):
            prompt = agents[name].get("prompt") if isinstance(agents[name], dict) else None
            missing = missing_prompt_file(prompt, pinned_agents, staged_agents) if isinstance(prompt, str) else None
            if missing:
                print(
                    f"warning: dropping agent '{name}' from pinned Buzz config: "
                    f"prompt file '{missing}' is absent from the pinned agents tree",
                    file=sys.stderr,
                )
                del agents[name]
    return config


def snapshot_user_state_file_links(source_agents, destination):
    """Replace top-level file links into custom/draft with regular file copies."""
    source_agents = Path(source_agents)
    roots = []
    for name in USER_STATE_LINKS:
        root = (source_agents / name).resolve(strict=False)
        if root.is_dir():
            roots.append(root)
    for entry in source_agents.iterdir():
        if not entry.is_symlink() or entry.name in USER_STATE_LINKS:
            continue
        target = entry.resolve(strict=False)
        if not target.is_file() or not any(root in target.parents for root in roots):
            continue
        copied = Path(destination) / entry.name
        if copied.is_symlink() or copied.exists():
            copied.unlink()
        shutil.copy2(target, copied)


def copy_pinned_agents(source_agents, destination):
    """Copy one agent tree without its generated external dependency link."""
    shutil.copytree(
        source_agents,
        destination,
        symlinks=True,
        ignore=partial(pinned_agents_copy_ignore, source_agents),
    )
    copy_user_state_snapshots(source_agents, destination)
    snapshot_user_state_file_links(source_agents, destination)
