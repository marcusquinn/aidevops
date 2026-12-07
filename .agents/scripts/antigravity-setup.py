#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Install and reconcile the native Antigravity / agy aidevops plugin bundle."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import shlex
import sys

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

from lib.antigravity_plugin_fs import (  # noqa: E402
    VALID_SLUG_RE,
    collect_command_sources,
    prune_stale_files,
    read_version,
    write_changed,
)
from lib.antigravity_plugin_render import (  # noqa: E402
    PLUGIN_LOGO_SVG,
    render_agent_file,
    render_manifest,
    render_mcp_config,
    render_model_decision_rule,
    render_runtime_bridge_rule,
    render_skill_file,
    split_frontmatter,
    split_rule_chunks,
)

_MANAGED_MARKER = ".aidevops-managed-plugin"


def _sync_rules(plugin_dir: Path, agents: Path, expected: set[Path]) -> None:
    """Sync always-on AGENTS.md (split safely if >24KB) and model_decision rules."""
    rules_dir = plugin_dir / "rules"
    agents_md = agents / "AGENTS.md"
    if agents_md.is_file():
        _, body = split_frontmatter(agents_md.read_text(encoding="utf-8"))
        for idx, chunk in enumerate(split_rule_chunks(body.lstrip())):
            target = rules_dir / ("AGENTS.md" if idx == 0 else f"aidevops-rules-part{idx + 1}.md")
            content = chunk if idx == 0 else "---\ntrigger: always_on\n---\n\n" + chunk
            write_changed(target, content)
            expected.add(target)

    bridge = rules_dir / "aidevops-antigravity.md"
    write_changed(bridge, render_runtime_bridge_rule(agents))
    expected.add(bridge)

    optional_rules = (
        (
            agents / "build-plus.md",
            rules_dir / "aidevops-build-plus.md",
            "Unified Build+ coding, planning, deliberation, and DevOps execution workflow.",
        ),
        (
            agents / "aidevops/recommendations.md",
            rules_dir / "aidevops-recommendations.md",
            "Experience-based aidevops tool, hosting, DNS, OS, search, local dev, and service recommendations.",
        ),
    )
    for source, target, desc in optional_rules:
        if source.is_file():
            write_changed(target, render_model_decision_rule(desc, source.read_text(encoding="utf-8")))
            expected.add(target)


def _sync_agents(plugin_dir: Path, agents: Path, expected: set[Path]) -> int:
    """Generate Build+ main agent and top-level aidevops specialist subagents."""
    if os.environ.get("AIDEVOPS_FEATURE_AGENTS_ANTIGRAVITY", "yes") == "no":
        return 0
    agents_out = plugin_dir / "agents"
    count = 0
    for source in sorted(agents.glob("*.md")):
        slug = source.stem.lower()
        if not source.is_file() or source.name == "AGENTS.md" or not VALID_SLUG_RE.fullmatch(slug):
            continue
        filename, rendered = render_agent_file(slug, source, agents)
        target = agents_out / filename
        write_changed(target, rendered)
        expected.add(target)
        count += 1
    return count


def _sync_skills(plugin_dir: Path, agents: Path, expected: set[Path]) -> int:
    """Generate workflow pointer skills inside the Antigravity plugin bundle."""
    if os.environ.get("AIDEVOPS_FEATURE_COMMANDS_ANTIGRAVITY", "yes") == "no":
        return 0
    skills_out = plugin_dir / "skills"
    count = 0
    for name, source in collect_command_sources(agents).items():
        target = skills_out / name / "SKILL.md"
        write_changed(target, render_skill_file(name, source, agents))
        expected.add(target)
        count += 1
    return count


def _sync_hooks(plugin_dir: Path, agents: Path, expected: set[Path]) -> None:
    """Write plugin-root hooks.json wiring Antigravity lifecycle events to shared guards."""
    hook_script = agents / "hooks" / "antigravity_lifecycle.py"
    if not hook_script.is_file():
        return
    # exec replaces the intermediate sh so os.getppid() stays bound to Antigravity's runtime.
    command = "exec python3 " + shlex.quote(str(hook_script))
    hooks_payload = {
        "aidevops-lifecycle": {
            "SessionStart": [{"type": "command", "command": command, "timeout": 15}],
            "PreToolUse": [
                {
                    "matcher": "run_command|edit_file|write_file|replace_file_content|multi_replace_file_content|write_to_file",
                    "hooks": [{"type": "command", "command": command, "timeout": 15}],
                }
            ],
        }
    }
    target = plugin_dir / "hooks.json"
    write_changed(target, json.dumps(hooks_payload, indent=2) + "\n")
    expected.add(target)


def install_plugin(plugin_dir: Path, agents: Path, version: str = "") -> dict[str, int]:
    """Install or reconcile the Antigravity aidevops plugin without touching config.json."""
    expected: set[Path] = set()
    plugin_dir.mkdir(parents=True, exist_ok=True)

    for rel, content in (
        ("plugin.json", render_manifest(read_version(agents, version))),
        ("assets/logo.svg", PLUGIN_LOGO_SVG),
        (_MANAGED_MARKER, "managed by aidevops antigravity-setup.py\n"),
        ("mcp_config.json", render_mcp_config(agents)),
    ):
        target = plugin_dir / rel
        write_changed(target, content)
        expected.add(target)

    _sync_rules(plugin_dir, agents, expected)
    agent_count = _sync_agents(plugin_dir, agents, expected)
    skill_count = _sync_skills(plugin_dir, agents, expected)
    _sync_hooks(plugin_dir, agents, expected)

    prune_stale_files(plugin_dir, expected)
    print(
        f"Antigravity: reconciled aidevops plugin in {plugin_dir} "
        f"({agent_count} agents, {skill_count} skills)"
    )
    return {"agents": agent_count, "skills": skill_count}


def show_status(plugin_dir: Path) -> int:
    """Report current installation state of the Antigravity aidevops plugin."""
    manifest = plugin_dir / "plugin.json"
    if not manifest.is_file():
        print(f"Antigravity plugin not installed at {plugin_dir}")
        return 1
    data = json.loads(manifest.read_text(encoding="utf-8"))
    counts = {
        "rules": len(list((plugin_dir / "rules").glob("*.md"))),
        "agents": len(list((plugin_dir / "agents").glob("*.md"))),
        "skills": len(list((plugin_dir / "skills").glob("*/SKILL.md"))),
    }
    has_hooks = (plugin_dir / "hooks.json").is_file()
    print(
        f"Antigravity plugin '{data.get('name', 'aidevops')}' v{data.get('version', 'unknown')} "
        f"at {plugin_dir} (rules={counts['rules']}, agents={counts['agents']}, "
        f"skills={counts['skills']}, hooks={has_hooks})"
    )
    return 0


def default_plugin_dir() -> Path:
    """Resolve the default Antigravity global plugin directory."""
    config_root = Path(os.environ.get("ANTIGRAVITY_CONFIG_DIR") or (Path.home() / ".gemini/config"))
    return config_root / "plugins" / "aidevops"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("plugin", "all", "status"))
    parser.add_argument("--agents", type=Path, default=Path.home() / ".aidevops/agents")
    parser.add_argument("--plugin-dir", type=Path, default=default_plugin_dir())
    parser.add_argument("--version", default="")
    args = parser.parse_args()

    if args.mode == "status":
        return show_status(args.plugin_dir)
    install_plugin(args.plugin_dir, args.agents, version=args.version)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError, TypeError, AttributeError) as error:
        raise SystemExit(f"Antigravity setup failed ({type(error).__name__}); inspect destination and retry") from None
