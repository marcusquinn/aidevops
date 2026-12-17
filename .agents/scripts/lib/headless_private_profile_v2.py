# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Fail-closed OpenCode V2 profile validator for --private-workload (GH#43214)."""

from __future__ import annotations

import hashlib
import hmac
import json
from pathlib import Path
from typing import Any, Callable

EXPECTED_ROOT_ENTRIES = frozenset({".opencode", "fetch-audit.jsonl", "instructions.md", "jobs.jsonl"})
EXPECTED_V2_OPENCODE_ENTRIES = frozenset({"opencode.json", "plugins"})
ALLOWED_V2_PLUGIN_EXTS = frozenset({".mjs", ".ts", ".js"})
REQUIRED_V2_CONFIG_KEYS = frozenset({
    "$schema",
    "agents",
    "autoupdate",
    "default_agent",
    "enabled_providers",
    "formatter",
    "instructions",
    "lsp",
    "model",
    "share",
    "snapshot",
})
OPTIONAL_V2_CONFIG_KEYS = frozenset({"plugins"})
EXPECTED_V2_AGENT_KEYS = frozenset({"description", "mode", "model", "permissions", "steps"})
ALLOWED_TOOLS = frozenset({"provisional_fetch", "provisional_submit"})


def parse_profile_cli_args(argv: list[str]) -> tuple[str, list[str]]:
    """Extract optional --profile v1|v2 flag while keeping positional compatibility."""
    profile = "v1"
    rest: list[str] = []
    it = iter(argv)
    for arg in it:
        if arg == "--profile":
            profile = next(it, "")
        elif arg.startswith("--profile="):
            profile = arg.split("=", 1)[1]
        else:
            rest.append(arg)
    if profile not in ("v1", "v2"):
        raise ValueError(f"Unsupported private workload profile: {profile}")
    return profile, rest


def _validate_v2_layout(
    root: Path,
    uid: int,
    private_entry: Callable[..., Any],
) -> tuple[Path, set[str], list[Path]]:
    opencode_root = root / ".opencode"
    plugins_root = opencode_root / "plugins"
    for path in (root, opencode_root, plugins_root):
        private_entry(path, directory=True, uid=uid)

    root_entries = {p.name for p in root.iterdir()}
    result_entries = root_entries & {"results.jsonl", "results.pending.jsonl"}
    if len(result_entries) != 1 or root_entries != EXPECTED_ROOT_ENTRIES | result_entries:
        raise ValueError("Unexpected V2 private workload root layout")

    for filename in ("fetch-audit.jsonl", "instructions.md", "jobs.jsonl", next(iter(result_entries))):
        private_entry(root / filename, directory=False, uid=uid)
    private_entry(opencode_root / "opencode.json", directory=False, uid=uid)

    plugin_files = sorted(plugins_root.iterdir(), key=lambda p: p.name)
    if not plugin_files:
        raise ValueError("V2 private workload requires at least one pinned plugin file")
    for pfile in plugin_files:
        if pfile.suffix not in ALLOWED_V2_PLUGIN_EXTS:
            raise ValueError(f"Unexpected V2 private plugin extension: {pfile.name}")
        private_entry(pfile, directory=False, uid=uid)
    return opencode_root, {p.name for p in opencode_root.iterdir()}, plugin_files


def _v2_profile_sha256(root: Path, plugin_files: list[Path]) -> str:
    rel_paths = [
        ".opencode/opencode.json",
        *(f".opencode/plugins/{p.name}" for p in plugin_files),
        "instructions.md",
        "jobs.jsonl",
    ]
    digest = hashlib.sha256()
    for rel in rel_paths:
        contents = (root / rel).read_bytes()
        digest.update(rel.encode("utf-8") + b"\0" + str(len(contents)).encode("ascii") + b"\0" + contents)
    return digest.hexdigest()


def _permissions_to_mapping(value: Any) -> dict[str, Any]:
    if isinstance(value, dict):
        return value
    if not isinstance(value, list):
        raise ValueError("Unexpected V2 restricted OpenCode permissions type")
    mapping: dict[str, Any] = {}
    for item in value:
        if not isinstance(item, dict) or set(item) != {"permission", "action"}:
            raise ValueError("Unexpected V2 restricted OpenCode permission rule")
        perm = item["permission"]
        if not isinstance(perm, str) or perm in mapping:
            raise ValueError("Duplicate or invalid V2 permission rule")
        mapping[perm] = item["action"]
    return mapping


def _validate_v2_permissions(value: Any, denied_capabilities: set[str]) -> None:
    expected_keys = {"*"} | ALLOWED_TOOLS | denied_capabilities
    mapping = _permissions_to_mapping(value)
    if set(mapping) != expected_keys:
        raise ValueError("Unexpected V2 restricted OpenCode permissions")
    if mapping["*"] != "deny" or any(mapping[t] != "allow" for t in ALLOWED_TOOLS):
        raise ValueError("Unsafe V2 restricted OpenCode permissions")
    if any(mapping[cap] != "deny" for cap in denied_capabilities):
        raise ValueError("Unsafe V2 restricted OpenCode permissions")


def _validate_v2_config(
    config: Any,
    expected: dict[str, Any],
    denied_capabilities: set[str],
    validate_values: Callable[..., None],
    validate_steps: Callable[..., None],
) -> None:
    if not isinstance(config, dict):
        raise ValueError("Unexpected V2 restricted OpenCode configuration")
    keys = set(config)
    if not (REQUIRED_V2_CONFIG_KEYS <= keys <= (REQUIRED_V2_CONFIG_KEYS | OPTIONAL_V2_CONFIG_KEYS)):
        raise ValueError("Unexpected V2 restricted OpenCode configuration keys")
    if "plugins" in config and config["plugins"] != []:
        raise ValueError("V2 private workload forbids external plugins array entries")
    validate_values(config, expected["model"], expected["agent"], expected["provider"])

    agents = config["agents"]
    if not isinstance(agents, dict) or set(agents) != {expected["agent"]}:
        raise ValueError("Unexpected V2 restricted OpenCode agents")
    agent_cfg = agents[expected["agent"]]
    if not isinstance(agent_cfg, dict) or set(agent_cfg) != EXPECTED_V2_AGENT_KEYS:
        raise ValueError("Unexpected V2 restricted OpenCode agent configuration")
    if agent_cfg["description"] != expected["description"]:
        raise ValueError("Invalid V2 restricted OpenCode agent description")
    if agent_cfg["mode"] != "primary" or agent_cfg["model"] != expected["model"]:
        raise ValueError("Invalid V2 restricted OpenCode agent runtime")
    validate_steps(agent_cfg["steps"], expected["job_count"])
    _validate_v2_permissions(agent_cfg["permissions"], denied_capabilities)


def validate_v2_profile(
    root: Path,
    uid: int,
    expected: dict[str, Any],
    helpers: dict[str, Any],
) -> None:
    """Validate and clean a V2 private workload directory (fail-closed)."""
    opencode_root, entries, plugin_files = _validate_v2_layout(
        root, uid, helpers["private_entry"]
    )
    helpers["cleanup_generated"](opencode_root, entries, uid, set(EXPECTED_V2_OPENCODE_ENTRIES))
    if not hmac.compare_digest(_v2_profile_sha256(root, plugin_files), expected["sha256"]):
        raise ValueError("V2 private workload profile hash mismatch")
    expected["job_count"] = helpers["job_count"](root / "jobs.jsonl")
    config: Any = json.loads((opencode_root / "opencode.json").read_text(encoding="utf-8"))
    _validate_v2_config(
        config,
        expected,
        helpers["denied_capabilities"],
        helpers["validate_values"],
        helpers["validate_steps"],
    )
