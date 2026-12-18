"""Secret-negative OpenCode config pinning for Buzz runtime anchors."""

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import hashlib
import json
from pathlib import Path
import re

from _team_interface_buzz_runtime_agents import drop_unsatisfiable_agent_prompts
from _team_interface_buzz_runtime_io import (
    RuntimeError,
    atomic_write,
    canonical_payload,
    command_dirname,
    command_payloads,
    hash_file_into,
)


SENSITIVE_CONFIG_KEY_PATTERN = re.compile(
    r"(?:api[_-]?key|access[_-]?(?:key|token)|auth[_-]?token|bearer[_-]?token|client[_-]?secret|private[_-]?key|refresh[_-]?token|secret[_-]?access[_-]?key|session[_-]?token|(?:encryption|service[_-]?account|signing|webhook)[_-]?key|password|passwd|secret|credentials?|authorization|cookie)$",
    re.IGNORECASE,
)
SENSITIVE_EXACT_CONFIG_KEYS = {"auth", "bearer", "key", "token"}
PRIVATE_CONTAINER_KEYS = {"env", "environment", "headers"}


def config_key_is_private(key):
    """Return whether one config key can directly or indirectly carry credentials."""
    key_text = str(key)
    return (
        key_text.casefold() in SENSITIVE_EXACT_CONFIG_KEYS
        or key_text.casefold() in PRIVATE_CONTAINER_KEYS
        or SENSITIVE_CONFIG_KEY_PATTERN.search(key_text) is not None
    )


def sanitize_opencode_config(value, path=()):
    """Remove persisted credential material from a private OpenCode config."""
    if isinstance(value, list):
        return [sanitize_opencode_config(item, path) for item in value]
    if not isinstance(value, dict):
        return value
    sanitized = {}
    for key, item in value.items():
        key_text = str(key)
        if config_key_is_private(key_text):
            continue
        sanitized[key] = sanitize_opencode_config(item, (*path, key_text))
    return sanitized


def load_sanitized_opencode_config(source):
    """Load and structurally sanitize the OpenCode config selected for pinning."""
    try:
        config = json.loads((source / "opencode.json").read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise RuntimeError("OpenCode config is unavailable or invalid for runtime pinning") from error
    if not isinstance(config, dict):
        raise RuntimeError("OpenCode config must be a JSON object for runtime pinning")
    return sanitize_opencode_config(config)


def config_contains_private_fields(value, path=()):
    """Return whether a pinned config still contains a credential-bearing field."""
    if isinstance(value, list):
        found = any(config_contains_private_fields(item, path) for item in value)
    elif not isinstance(value, dict):
        found = False
    else:
        found = False
        for key, item in value.items():
            key_text = str(key)
            if (
                config_key_is_private(key_text)
                or config_contains_private_fields(item, (*path, key_text))
            ):
                found = True
                break
    return found


def hash_opencode_config(source, opencode_profile="v1"):
    """Hash only sanitized OpenCode config state and copied generated commands."""
    digest = hashlib.sha256()
    if opencode_profile != "v1":
        digest.update(f"profile:{opencode_profile}\0".encode("ascii"))
    digest.update(canonical_payload(load_sanitized_opencode_config(source)))
    cmd_name = command_dirname(opencode_profile)
    command = source / cmd_name
    if command.exists():
        if command.is_symlink():
            raise RuntimeError("OpenCode config pin source must not be a symbolic link")
        if command.is_file():
            digest.update(f"{cmd_name}\0".encode("ascii"))
            hash_file_into(digest, command)
        else:
            # Hash the snapshot the anchor stores, so linked commands (GH#40875)
            # contribute their content rather than failing the link policy.
            for relative, payload in command_payloads(
                source, follow_file_links=True, opencode_profile=opencode_profile
            ).items():
                digest.update(f"\0{cmd_name}/".encode("ascii"))
                digest.update(relative.as_posix().encode("utf-8"))
                digest.update(b"\0")
                digest.update(payload.encode("utf-8"))
    return digest.hexdigest()


def replace_agents_references(value, source_agents, pinned_agents):
    """Rewrite config references from mutable agent links to the pinned bundle."""
    replacements = (
        (str(Path.home() / ".aidevops" / "agents"), str(pinned_agents)),
        (str(source_agents), str(pinned_agents)),
        ("~/.aidevops/agents", str(pinned_agents)),
    )
    if isinstance(value, str):
        for old, new in replacements:
            value = value.replace(old, new)
        return value
    if isinstance(value, list):
        return [replace_agents_references(item, source_agents, pinned_agents) for item in value]
    if isinstance(value, dict):
        return {
            replace_agents_references(key, source_agents, pinned_agents): replace_agents_references(
                item, source_agents, pinned_agents
            )
            for key, item in value.items()
        }
    return value


def _bind_pinned_plugin_config(config, source_agents, pinned_agents, opencode_profile):
    """Bind the pinned aidevops plugin entry for V1 (`plugin`) or V2 (`plugins`)."""
    plugin_root = source_agents / "plugins" / "opencode-aidevops"
    if opencode_profile == "v2":
        v2_entry = plugin_root / "v2.mjs"
        v2_dir = plugin_root / "v2-plugin"
        v2_index = v2_dir / "index.mjs"
        if any(
            (
                v2_entry.is_symlink(),
                not v2_entry.is_file(),
                v2_dir.is_symlink(),
                not v2_dir.is_dir(),
                v2_index.is_symlink(),
                not v2_index.is_file(),
            )
        ):
            raise RuntimeError("pinned aidevops OpenCode V2 plugin is unavailable")
        for legacy_key in ("plugin", "agent", "permission"):
            config.pop(legacy_key, None)
        config["plugins"] = [
            (pinned_agents / "plugins" / "opencode-aidevops" / "v2-plugin").as_uri()
        ]
        return
    source_plugin = plugin_root / "index.mjs"
    if source_plugin.is_symlink() or not source_plugin.is_file():
        raise RuntimeError("pinned aidevops OpenCode plugin is unavailable")
    config["plugin"] = [
        (pinned_agents / "plugins" / "opencode-aidevops" / "index.mjs").as_uri()
    ]


def pinned_opencode_config(
    source, source_agents, pinned_agents, staged_agents=None, opencode_profile="v1"
):
    """Build the expected secret-negative OpenCode config for one anchor."""
    config = replace_agents_references(
        load_sanitized_opencode_config(source), source_agents, pinned_agents
    )
    if staged_agents is not None:
        drop_unsatisfiable_agent_prompts(config, pinned_agents, staged_agents)
    _bind_pinned_plugin_config(config, source_agents, pinned_agents, opencode_profile)
    return config


def expected_command_payloads(source, source_agents, pinned_agents, opencode_profile="v1"):
    """Rewrite expected command payloads to the immutable agent bundle."""
    return {
        relative: replace_agents_references(payload, source_agents, pinned_agents)
        for relative, payload in command_payloads(
            source, follow_file_links=True, opencode_profile=opencode_profile
        ).items()
    }


def pinned_content_digest(agents_digest, config, commands):
    """Hash the exact agent, dependency, config, and command anchor contract."""
    digest = hashlib.sha256()
    digest.update(agents_digest.encode("ascii"))
    digest.update(b"\0opencode.json\0")
    digest.update(canonical_payload(config))
    for relative, payload in sorted(commands.items()):
        digest.update(b"\0command/")
        digest.update(relative.as_posix().encode("utf-8"))
        digest.update(b"\0")
        digest.update(payload.encode("utf-8"))
    return digest.hexdigest()


def write_pinned_opencode_config(destination, config, commands, opencode_profile="v1"):
    """Write one prevalidated immutable OpenCode config contract."""
    destination.mkdir(mode=0o700, parents=True)
    atomic_write(destination / "opencode.json", canonical_payload(config))
    cmd_name = command_dirname(opencode_profile)
    for relative, payload in commands.items():
        command_path = destination / cmd_name / relative
        command_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        atomic_write(command_path, payload.encode("utf-8"))
