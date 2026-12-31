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

from lib.agent_catalogue import catalogued_profiles  # noqa: E402
from lib.antigravity_apparmor import linux_apparmor_userns_advisory  # noqa: E402
from lib.antigravity_plugin_fs import (  # noqa: E402
    VALID_SLUG_RE,
    collect_command_sources,
    prune_stale_files,
    read_version,
    write_changed,
)
from lib.antigravity_skills_manifest import reconcile_codex_skill_excludes  # noqa: E402
from lib.antigravity_plugin_render import (  # noqa: E402
    MAX_RULE_BYTES,
    PLUGIN_LOGO_SVG,
    render_agent_file,
    render_antigravity_extras_rule,
    render_manifest,
    render_mcp_config,
    render_runtime_bridge_rule,
    render_sidecar_config,
    render_skill_file,
    split_frontmatter,
    split_rule_chunks,
)

_MANAGED_MARKER = ".aidevops-managed-plugin"


def _write_chunked_rule(
    rules_dir: Path,
    base_name: str,
    body: str,
    headers: tuple[str, str],
    expected: set[Path],
) -> None:
    """Write a rule split cleanly on H2 sections with headroom reserved for frontmatter."""
    first_header, part_header = headers
    overhead = max(len(first_header.encode("utf-8")), len(part_header.encode("utf-8")))
    chunks = split_rule_chunks(body, max_bytes=MAX_RULE_BYTES - overhead)
    for idx, chunk in enumerate(chunks):
        filename = f"{base_name}.md" if idx == 0 else f"{base_name}-part{idx + 1}.md"
        if base_name == "AGENTS" and idx > 0:
            filename = f"aidevops-rules-part{idx + 1}.md"
        header = first_header if idx == 0 else part_header
        target = rules_dir / filename
        write_changed(target, header + chunk)
        expected.add(target)


def _sync_rules(plugin_dir: Path, agents: Path, expected: set[Path]) -> None:
    """Sync always-on AGENTS.md and model_decision rules safely under 24KB per file."""
    rules_dir = plugin_dir / "rules"
    agents_md = agents / "AGENTS.md"
    if agents_md.is_file():
        _, body = split_frontmatter(agents_md.read_text(encoding="utf-8"))
        _write_chunked_rule(rules_dir, "AGENTS", body.lstrip(), ("", "---\ntrigger: always_on\n---\n\n"), expected)

    bridge = rules_dir / "aidevops-antigravity.md"
    write_changed(bridge, render_runtime_bridge_rule(agents))
    expected.add(bridge)

    extras = rules_dir / "aidevops-antigravity-extras.md"
    write_changed(extras, render_antigravity_extras_rule(agents))
    expected.add(extras)

    optional_rules = (
        (
            agents / "build-plus.md",
            "aidevops-build-plus",
            "Unified Build+ coding, planning, deliberation, and DevOps execution workflow.",
        ),
        (
            agents / "aidevops/recommendations.md",
            "aidevops-recommendations",
            "Experience-based aidevops tool, hosting, DNS, OS, search, local dev, and service recommendations.",
        ),
    )
    for source, base_name, desc in optional_rules:
        if source.is_file():
            _, body = split_frontmatter(source.read_text(encoding="utf-8"))
            header = f"---\ntrigger: model_decision\ndescription: {json.dumps(desc)}\n---\n\n"
            _write_chunked_rule(rules_dir, base_name, body.lstrip(), (header, header), expected)


def _sync_agents(plugin_dir: Path, agents: Path, expected: set[Path]) -> int:
    """Generate Build+ main agent and top-level aidevops specialist subagents."""
    if os.environ.get("AIDEVOPS_FEATURE_AGENTS_ANTIGRAVITY", "yes") == "no":
        return 0
    agents_out = plugin_dir / "agents"
    count = 0
    managed = {row[1] for row in catalogued_profiles(agents)}
    for source in sorted(agents.glob("*.md")):
        slug = source.stem.lower()
        if not source.is_file() or source.name == "AGENTS.md" or not VALID_SLUG_RE.fullmatch(slug):
            continue
        filename, rendered = render_agent_file(slug, source, agents, managed=source.name in managed)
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
    """Write plugin-root hooks.json or remove stale hooks.json if source is missing."""
    target = plugin_dir / "hooks.json"
    hook_script = agents / "hooks" / "antigravity_lifecycle.py"
    if not hook_script.is_file():
        if target.exists():
            target.unlink()
        return
    # exec replaces the intermediate sh so os.getppid() stays bound to Antigravity's runtime.
    base_cmd = "exec python3 " + shlex.quote(str(hook_script))
    hooks_payload = {
        "aidevops-lifecycle": {
            "SessionStart": [{"type": "command", "command": f"{base_cmd} --event SessionStart", "timeout": 15}],
            "PreInvocation": [{"type": "command", "command": f"{base_cmd} --event PreInvocation", "timeout": 10}],
            "PreToolUse": [
                {
                    "matcher": "run_command|read_file|edit_file|write_file|replace_file_content|multi_replace_file_content|write_to_file|invoke_subagent|swarm|search_marketplace",
                    "hooks": [{"type": "command", "command": f"{base_cmd} --event PreToolUse", "timeout": 15}],
                }
            ],
            "Stop": [{"type": "command", "command": f"{base_cmd} --event Stop", "timeout": 10}],
        }
    }
    write_changed(target, json.dumps(hooks_payload, indent=2) + "\n")
    expected.add(target)


def _sync_sidecars(plugin_dir: Path, agents: Path, expected: set[Path]) -> int:
    """Write plugin sidecars/session-bus-relay/sidecar.json when relay script exists."""
    relay_script = agents / "hooks" / "antigravity_session_bus_relay.py"
    target = plugin_dir / "sidecars" / "session-bus-relay" / "sidecar.json"
    if not relay_script.is_file():
        if target.exists():
            target.unlink()
        return 0
    write_changed(target, render_sidecar_config(relay_script))
    expected.add(target)
    return 1


def install_plugin(
    plugin_dir: Path,
    agents: Path,
    version: str = "",
    *,
    codex_skills_dir: Path | None = None,
) -> dict[str, int]:
    """Install or reconcile the Antigravity aidevops plugin without touching config.json."""
    agents = agents.expanduser().absolute()
    if not agents.is_dir() or not (agents / "AGENTS.md").is_file():
        raise ValueError(f"Invalid aidevops agents directory (missing AGENTS.md): {agents}")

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
    sidecar_count = _sync_sidecars(plugin_dir, agents, expected)

    prune_stale_files(plugin_dir, expected)
    if plugin_dir.parent.name == "plugins":
        skills_home = codex_skills_dir if codex_skills_dir is not None else (Path.home() / ".agents/skills")
        reconcile_codex_skill_excludes(plugin_dir.parent.parent, skills_home, enabled=skill_count > 0)
    print(
        f"Antigravity: reconciled aidevops plugin in {plugin_dir} "
        f"({agent_count} agents, {skill_count} skills, {sidecar_count} sidecars)"
    )
    return {"agents": agent_count, "skills": skill_count, "sidecars": sidecar_count}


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
        "sidecars": len(list((plugin_dir / "sidecars").glob("*/sidecar.json"))),
    }
    has_hooks = (plugin_dir / "hooks.json").is_file()
    print(
        f"Antigravity plugin '{data.get('name', 'aidevops')}' v{data.get('version', 'unknown')} "
        f"at {plugin_dir} (rules={counts['rules']}, agents={counts['agents']}, "
        f"skills={counts['skills']}, sidecars={counts['sidecars']}, hooks={has_hooks})"
    )
    advisory = linux_apparmor_userns_advisory()
    if advisory:
        print(advisory)
    return 0


def default_plugin_dir() -> Path:
    """Resolve the default Antigravity global plugin directory."""
    config_root = Path(os.environ.get("ANTIGRAVITY_CONFIG_DIR") or (Path.home() / ".gemini/config"))
    return config_root / "plugins" / "aidevops"


def install_cli_title(settings: Path, agents: Path) -> None:
    """Set only an absent agy window title; never replace a user command or opt-out."""
    script = agents / "hooks" / "antigravity_title.py"
    if not script.is_file() or not settings.parent.is_dir() or settings.is_symlink():
        return
    if os.environ.get("AIDEVOPS_SESSION_TITLE_ID", "").strip().lower() in {"false", "0"}:
        return
    try:
        data = json.loads(settings.read_text(encoding="utf-8")) if settings.is_file() else {}
        if not isinstance(data, dict) or "title" in data:
            return
        data["title"] = {"type": "command", "command": "python3 " + shlex.quote(str(script))}
        write_changed(settings, json.dumps(data, indent=2, ensure_ascii=False) + "\n")
    except (ValueError, OSError):
        print("Antigravity: could not safely configure agy window title; settings preserved.", file=sys.stderr)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("plugin", "all", "status", "skills"))
    parser.add_argument("--agents", type=Path, default=Path.home() / ".aidevops/agents")
    parser.add_argument("--plugin-dir", type=Path, default=default_plugin_dir())
    parser.add_argument("--version", default="")
    args = parser.parse_args()

    if args.mode == "status":
        return show_status(args.plugin_dir)
    if args.mode == "skills":
        # Command-only recovery never touches hooks, rules, MCPs or config.json.
        expected: set[Path] = set()
        _sync_skills(args.plugin_dir, args.agents, expected)
        if os.environ.get("AIDEVOPS_FEATURE_COMMANDS_ANTIGRAVITY", "yes") != "no":
            prune_stale_files(args.plugin_dir, expected, subdirs=("skills",))
        return 0
    install_plugin(args.plugin_dir, args.agents, version=args.version)
    # Plugin-only, staged and alternate-config installs must not touch real CLI settings.
    home = Path.home()
    if (args.mode == "all" and args.plugin_dir == home / ".gemini/config/plugins/aidevops"
            and args.agents == home / ".aidevops/agents"):
        install_cli_title(home / ".gemini/antigravity-cli/settings.json", args.agents)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError, TypeError, AttributeError) as error:
        raise SystemExit(f"Antigravity setup failed ({type(error).__name__}); inspect destination and retry") from None
