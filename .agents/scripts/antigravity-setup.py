#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Install the native aidevops Antigravity plugin and reconcile shared MCP defaults.

Owns only ``<config>/plugins/aidevops/`` and the missing shared entries of
``<config>/mcp_config.json``. Never writes ``<config>/config.json``: Antigravity
manages that file (userSettings, permission grants) itself.

Modes: plugin | agents | mcp | skills | all. Python 3.9+, standard library only.
"""

import argparse
import copy
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile

MARKER = "<!-- aidevops:antigravity:managed -->"
PLUGIN_NAME = "aidevops"
STATIC_AGENTS = ("aidevops", "domain-focused", "domain-light")
BLOCKED_TOOLS = ("search_marketplace", "schedule", "swarm", "run_workflow")
BASE_TOOLS = ("update_focus", "update_steps", "ask_question", "manage_task")
TOOL_MAP = {
    "read": ("read_file",), "glob": ("read_file",), "grep": ("read_file",),
    "write": ("write_file",), "edit": ("edit_file",), "bash": ("run_command",),
    "webfetch": ("search_web",),
    "task": ("invoke_subagent", "send_message", "manage_subagents"),
}
TOOL_ORDER = ("read_file", "edit_file", "write_file", "run_command", "search_web", *BASE_TOOLS,
              "invoke_subagent", "send_message", "manage_subagents")
MODEL_MAP = {"simple": "flash", "haiku": "flash", "standard": "inherit", "sonnet": "inherit",
             "thinking": "pro", "opus": "pro"}
PRE_TOOL_MATCHER = "^(run_command|edit_file|write_file|read_file|search_marketplace|schedule|invoke_subagent|swarm)$"
LAUNCHER = str(Path.home() / ".aidevops" / "agents" / "scripts" / "browser-mcp-launcher.sh")
MCP_DEFAULTS = {
    "context7": {"command": "npx", "args": ["-y", "@upstash/context7-mcp@latest"], "timeoutSeconds": 60},
    "playwright": {"command": "bash", "timeoutSeconds": 60,
                   "args": [LAUNCHER, "playwright", "npx", "-y", "@playwright/mcp@0.0.79",
                            "--headless", "--isolated"]},
    "shadcn": {"command": "npx", "args": ["-y", "shadcn@latest", "mcp"], "timeoutSeconds": 60},
    "openapi-search": {"serverUrl": "https://openapi-mcp.openapisearch.com/mcp"},
    "cloudflare-api": {"serverUrl": "https://mcp.cloudflare.com/mcp"},
}
SCRIPTS = Path(__file__).resolve().parent


def write_changed(path, text, default_mode=0o644):
    """Atomically update an owned file, preserving mode and detecting races."""
    original = path.read_bytes() if path.exists() else None
    if original == text.encode():
        return False
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=".aidevops-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as output:
            output.write(text)
            output.flush()
            os.fchmod(output.fileno(), path.stat().st_mode & 0o777 if path.exists() else default_mode)
        if (path.read_bytes() if path.exists() else None) != original:
            raise ValueError("destination changed concurrently; retry setup")
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    return True


def json_text(data):
    return json.dumps(data, indent=2) + "\n"


def read_version(agents):
    try:
        return (agents / "VERSION").read_text().strip() or "0.0.0"
    except OSError:
        return "0.0.0"


def plugin_json(plugin_dir, agents):
    """Manifest with only the keys Antigravity accepts; keep a user's disabled flag."""
    manifest = {
        "name": PLUGIN_NAME,
        "displayName": "aidevops",
        "description": "aidevops framework: worktree discipline, safety hooks, agents and workflow skills",
        "version": read_version(agents),
        "homepage": "https://aidevops.sh",
        "repository": "https://github.com/marcusquinn/aidevops",
    }
    existing = plugin_dir / "plugin.json"
    try:
        if json.loads(existing.read_text()).get("disabled") is True:
            manifest["disabled"] = True
    except (OSError, ValueError, AttributeError):
        pass
    return json_text(manifest)


def hooks_json(agents):
    """Root hooks.json with an absolute, shell-quoted adapter path."""
    base = "python3 " + shlex.quote(str(agents / "hooks" / "antigravity_lifecycle.py"))

    def handler(event):
        return {"type": "command", "command": f"{base} {event}", "timeout": 15}

    return json_text({
        "enabled": True,
        "SessionStart": [handler("SessionStart")],
        "PreToolUse": [{"matcher": PRE_TOOL_MATCHER, "hooks": [handler("PreToolUse")]}],
        "Stop": [handler("Stop")],
    })


def template_dir(templates):
    directory = templates or SCRIPTS.parent / "templates" / "antigravity-plugin"
    if not (directory / "rules" / "AGENTS.md").is_file():
        raise ValueError(f"plugin templates not found in {directory}")
    return directory


def install_plugin(plugin_dir, agents, templates):
    """Write manifest, hooks, rules and the static agents."""
    source = template_dir(templates)
    rules = (source / "rules" / "AGENTS.md").read_text()
    if len(rules.encode()) >= 24000:
        raise ValueError("rules/AGENTS.md exceeds Antigravity's 24,000-byte per-file cap")
    write_changed(plugin_dir / "plugin.json", plugin_json(plugin_dir, agents))
    write_changed(plugin_dir / "hooks.json", hooks_json(agents))
    write_changed(plugin_dir / "rules" / "AGENTS.md", rules)
    for name in STATIC_AGENTS:
        write_changed(plugin_dir / "agents" / name / "agent.md",
                      (source / "agents" / name / "agent.md").read_text())
    print(f"Antigravity: plugin files reconciled in {plugin_dir}")


def load_agent_config(agents):
    """Import the shared primary-agent discovery from the deployed or source tree."""
    for lib in (agents / "scripts" / "lib", SCRIPTS / "lib"):
        if (lib / "agent_config.py").is_file():
            sys.path.insert(0, str(lib))
            import agent_config
            return agent_config
    raise ValueError("lib/agent_config.py not found; deploy agents first")


def agent_tools(config, display_name):
    """Map the shared per-agent tool profile to an explicit Antigravity allowlist."""
    profile = config.AGENT_TOOLS.get(display_name, config.DEFAULT_TOOLS)
    tools = set(BASE_TOOLS)
    for key, enabled in profile.items():
        if enabled is True:
            tools.update(TOOL_MAP.get(key, ()))
    tools.difference_update(BLOCKED_TOOLS)
    return [tool for tool in TOOL_ORDER if tool in tools]


def agent_text(record, config, agents):
    """Render a main-agent pointer file for one canonical primary agent."""
    frontmatter = record["frontmatter"]
    slug = Path(record["filename"]).stem
    description = frontmatter.get("description") or f"aidevops {record['display_name']} agent"
    model = MODEL_MAP.get(str(record.get("workload_tier") or "").lower(), "inherit")
    tools = ", ".join(agent_tools(config, record["display_name"]))
    return (f"---\nname: {slug}\ndescription: {json.dumps(str(description))}\ntools: [{tools}]\n"
            f"mainAgent: true\nsubagent: true\nmodel: {model}\n---\n{MARKER}\n\n"
            f"Read {agents / 'AGENTS.md'} and {agents / record['filename']} first, then follow "
            f"{record['display_name']} for the user's request. Plugin rules take precedence over "
            "Antigravity defaults.\n")


def prune_agents(plugin_dir, expected):
    """Remove stale managed agent files; unmarked (personal) files are never touched."""
    root = plugin_dir / "agents"
    if not root.is_dir():
        return
    for directory in sorted(root.iterdir()):
        target = directory / "agent.md"
        if directory.name in expected or not target.is_file():
            continue
        if MARKER in target.read_text():
            target.unlink()
            try:
                directory.rmdir()
            except OSError:
                pass
            print(f"Antigravity: removed stale agent {directory.name}")


def install_agents(plugin_dir, agents):
    """Generate Custom Agents for every canonical primary agent."""
    config = load_agent_config(agents)
    expected = set(STATIC_AGENTS)
    for record in config.iter_primary_agent_sources(str(agents)):
        slug = Path(record["filename"]).stem
        if slug in STATIC_AGENTS:
            continue
        write_changed(plugin_dir / "agents" / slug / "agent.md", agent_text(record, config, agents))
        expected.add(slug)
    prune_agents(plugin_dir, expected)
    print(f"Antigravity: reconciled {len(expected)} custom agents")


def reconcile_mcp(data):
    """Add missing shared defaults disabled; never alter user entries or choices."""
    desired = copy.deepcopy(data)
    servers = desired.setdefault("mcpServers", {})
    if not isinstance(servers, dict):
        raise ValueError("mcpServers is not an object")
    messages = []
    for name, default in MCP_DEFAULTS.items():
        if name not in servers:
            servers[name] = dict(copy.deepcopy(default), disabled=True)
            messages.append(f"{name}: added disabled; enable explicitly when needed")
    return desired, messages


def install_mcp(config_dir):
    path = config_dir / "mcp_config.json"
    text = path.read_text() if path.exists() else ""
    data = json.loads(text) if text.strip() else {}
    if not isinstance(data, dict):
        raise ValueError("mcp_config.json is not a JSON object")
    desired, messages = reconcile_mcp(data)
    if desired == data:
        print("Antigravity MCP configuration already reconciled")
        return
    for message in messages:
        print(f"Antigravity: {message}")
    write_changed(path, json_text(desired), default_mode=0o600)


def load_codex_setup():
    spec = importlib.util.spec_from_file_location("codex_setup", SCRIPTS / "codex-setup.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def install_skills(skills_home, agents):
    """Reuse the shared pointer skills; personal skills and existing ones are not duplicated."""
    shared = load_codex_setup()
    for name, source in shared.command_sources(agents).items():
        target = skills_home / name / "SKILL.md"
        if not source.is_file() or not re.fullmatch(r"[a-z0-9-]+", name):
            continue
        if target.exists() and shared.START not in target.read_text():
            print(f"Antigravity: preserved personal skill {name}")
            continue
        write_changed(target, shared.skill_text(name, source, agents))
    print(f"Antigravity: reconciled workflow skills in {skills_home}")


def validate(plugin_dir):
    """Run `agy plugin validate` when available; return False on failure."""
    agy = shutil.which("agy")
    if not agy:
        return True
    result = subprocess.run(  # nosec B603 -- fixed argv, no shell
        [agy, "plugin", "validate", str(plugin_dir)], capture_output=True, text=True,
        timeout=60, check=False)
    output = (result.stdout + result.stderr).strip()
    if output:
        print(output)
    if result.returncode != 0:
        print(f"Antigravity: plugin validation reported errors (exit {result.returncode})")
        return False
    return True


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("plugin", "agents", "mcp", "skills", "all"))
    parser.add_argument("--agents", type=Path, default=Path.home() / ".aidevops/agents")
    parser.add_argument("--antigravity-config", type=Path, default=Path(
        os.environ.get("ANTIGRAVITY_CONFIG_DIR") or Path.home() / ".gemini" / "config"))
    parser.add_argument("--skills-home", type=Path, default=Path.home() / ".agents/skills")
    parser.add_argument("--templates", type=Path, default=None)
    parser.add_argument("--skip-validate", action="store_true")
    args = parser.parse_args(argv)
    enabled = os.environ.get
    plugin_dir = args.antigravity_config / "plugins" / PLUGIN_NAME
    ok = True
    if args.mode in ("plugin", "agents", "all") and enabled("AIDEVOPS_FEATURE_ANTIGRAVITY_PLUGIN", "yes") != "no":
        if args.mode in ("plugin", "all"):
            install_plugin(plugin_dir, args.agents, args.templates)
        if args.mode in ("agents", "all"):
            install_agents(plugin_dir, args.agents)
        if not args.skip_validate:
            ok = validate(plugin_dir)
    if args.mode in ("mcp", "all") and enabled("AIDEVOPS_FEATURE_ANTIGRAVITY_MCP", "yes") != "no":
        install_mcp(args.antigravity_config)
    if args.mode in ("skills", "all") and enabled("AIDEVOPS_FEATURE_COMMANDS_ANTIGRAVITY", "yes") != "no":
        install_skills(args.skills_home, args.agents)
    return 0 if ok else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, TypeError, AttributeError, ImportError, subprocess.SubprocessError) as error:
        raise SystemExit(f"Antigravity setup failed ({type(error).__name__}: {error}); config left consistent, retry") from None
