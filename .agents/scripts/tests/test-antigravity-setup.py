#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Native Antigravity plugin installation and lifecycle hook contract tests.

Run: python3 .agents/scripts/tests/test-antigravity-setup.py
"""

import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
AGENTS = SCRIPTS.parent
sys.path.insert(0, str(AGENTS / "hooks"))
import antigravity_lifecycle as lifecycle

spec = importlib.util.spec_from_file_location("antigravity_setup", SCRIPTS / "antigravity-setup.py")
setup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(setup)

OPT_INS = ("AIDEVOPS_ALLOW_AGY_MARKETPLACE", "AIDEVOPS_ALLOW_AGY_SCHEDULE",
           "AIDEVOPS_ALLOW_AGY_ARTIFACTS", "AIDEVOPS_STOP_HOOK_DISABLE")
FEATURES = ("AIDEVOPS_FEATURE_ANTIGRAVITY_PLUGIN", "AIDEVOPS_FEATURE_ANTIGRAVITY_MCP",
            "AIDEVOPS_FEATURE_COMMANDS_ANTIGRAVITY")


def run_setup(root, mode="all", extra=()):
    argv = [mode, "--antigravity-config", str(root / "cfg"), "--agents", str(AGENTS),
            "--skills-home", str(root / "skills"), "--skip-validate", *extra]
    with contextlib.redirect_stdout(io.StringIO()):
        return setup.main(argv)


def snapshot(directory):
    return {str(p.relative_to(directory)): p.read_bytes() for p in sorted(directory.rglob("*")) if p.is_file()}


def pre_tool(name, args, **extra):
    return {"hookEventName": "PreToolUse", "cwd": str(AGENTS), "toolCall": {"id": "1", "name": name, "args": args}, **extra}


class CleanEnvironment(unittest.TestCase):
    def setUp(self):
        keep = {k: v for k, v in os.environ.items() if k not in OPT_INS + FEATURES
                and k not in ("FULL_LOOP_HEADLESS", "AIDEVOPS_HEADLESS", "OPENCODE_HEADLESS",
                              "CLAUDE_HEADLESS", "HEADLESS", "GITHUB_ACTIONS", "AIDEVOPS_WORKER_ID")}
        patcher = patch.dict(os.environ, keep, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)


class PluginInstallTests(CleanEnvironment):
    def test_all_creates_plugin_idempotently(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.assertEqual(run_setup(root), 0)
            plugin = root / "cfg/plugins/aidevops"
            for name in ("plugin.json", "hooks.json", "rules/AGENTS.md",
                         "agents/aidevops/agent.md", "agents/domain-focused/agent.md",
                         "agents/domain-light/agent.md", "agents/build-plus/agent.md",
                         "agents/research/agent.md"):
                self.assertTrue((plugin / name).is_file(), name)
            first = snapshot(root / "cfg")
            mtimes = {p: p.stat().st_mtime_ns for p in (root / "cfg").rglob("*") if p.is_file()}
            self.assertEqual(run_setup(root), 0)
            self.assertEqual(first, snapshot(root / "cfg"))
            self.assertEqual(mtimes, {p: p.stat().st_mtime_ns for p in (root / "cfg").rglob("*") if p.is_file()})

    def test_never_touches_config_json(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "cfg").mkdir()
            sentinel = b'{"userSettings": {"keep": true}}'
            (root / "cfg/config.json").write_bytes(sentinel)
            run_setup(root)
            self.assertEqual((root / "cfg/config.json").read_bytes(), sentinel)
        with tempfile.TemporaryDirectory() as temporary:
            run_setup(Path(temporary))
            self.assertFalse((Path(temporary) / "cfg/config.json").exists())

    def test_manifest_and_hooks_schema(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            run_setup(root)
            plugin = root / "cfg/plugins/aidevops"
            manifest = json.loads((plugin / "plugin.json").read_text())
            allowed = {"name", "displayName", "description", "version", "author", "homepage",
                       "repository", "logo", "suggestedPrompts", "disabled"}
            self.assertEqual(manifest["name"], "aidevops")
            self.assertLessEqual(set(manifest), allowed)
            self.assertFalse((plugin / "hooks").exists(), "hooks.json must sit at the plugin root")
            hooks = json.loads((plugin / "hooks.json").read_text())
            self.assertTrue(hooks["enabled"])
            pre = hooks["PreToolUse"][0]
            self.assertIn("run_command", pre["matcher"])
            self.assertIn("antigravity_lifecycle.py PreToolUse", pre["hooks"][0]["command"])
            self.assertEqual(pre["hooks"][0]["timeout"], 15)
            for event in ("SessionStart", "Stop"):
                self.assertEqual(hooks[event][0]["type"], "command")
                self.assertIn(str(AGENTS / "hooks/antigravity_lifecycle.py"), hooks[event][0]["command"])

    def test_disabled_flag_preserved(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            run_setup(root)
            path = root / "cfg/plugins/aidevops/plugin.json"
            data = json.loads(path.read_text())
            data["disabled"] = True
            path.write_text(json.dumps(data))
            run_setup(root)
            self.assertTrue(json.loads(path.read_text())["disabled"])

    def test_rules_size_cap_and_agents_md_untouched(self):
        rules = AGENTS / "templates/antigravity-plugin/rules/AGENTS.md"
        self.assertLess(len(rules.read_bytes()), 4096)
        self.assertFalse(rules.read_text().startswith("---"), "rules must have no YAML frontmatter")
        self.assertLessEqual((AGENTS / "AGENTS.md").stat().st_size, 24000)
        self.assertFalse((AGENTS / "plugins/aidevops/plugin.json").exists())
        self.assertFalse((AGENTS / "plugins/antigravity-aidevops/plugin.json").exists())
        with tempfile.TemporaryDirectory() as temporary:
            big = Path(temporary) / "tpl"
            (big / "rules").mkdir(parents=True)
            (big / "rules/AGENTS.md").write_text("x" * 24000)
            with self.assertRaises(ValueError):
                setup.install_plugin(Path(temporary) / "plugin", AGENTS, big)

    def test_custom_agent_frontmatter(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            run_setup(root)
            agents = root / "cfg/plugins/aidevops/agents"
            for path in agents.glob("*/agent.md"):
                front = path.read_text().split("---")[1]
                lines = dict(line.split(": ", 1) for line in front.strip().splitlines())
                self.assertEqual(lines["name"], path.parent.name)
                self.assertIn(lines["mainAgent"], ("true", "false"))
                self.assertIn(lines["model"], ("inherit", "flash", "pro"))
                tools = lines["tools"].strip("[]")
                for blocked in setup.BLOCKED_TOOLS:
                    self.assertNotIn(blocked, tools, path)
            self.assertIn("tools: []", (agents / "domain-focused/agent.md").read_text())
            self.assertIn("mainAgent: false", (agents / "domain-light/agent.md").read_text())
            self.assertIn("model: flash", (agents / "domain-light/agent.md").read_text())
            self.assertIn("mainAgent: true", (agents / "aidevops/agent.md").read_text())
            research = (agents / "research/agent.md").read_text()
            self.assertNotIn("edit_file", research)
            self.assertNotIn("run_command", research)
            self.assertIn("run_command", (agents / "build-plus/agent.md").read_text())
            self.assertIn(str(AGENTS / "research.md"), research)

    def test_prune_removes_only_managed_stale_agents(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            run_setup(root)
            agents = root / "cfg/plugins/aidevops/agents"
            (agents / "old-agent").mkdir()
            (agents / "old-agent/agent.md").write_text(f"---\nname: old-agent\n---\n{setup.MARKER}\n")
            (agents / "mine").mkdir()
            (agents / "mine/agent.md").write_text("---\nname: mine\n---\npersonal\n")
            run_setup(root)
            self.assertFalse((agents / "old-agent").exists())
            self.assertTrue((agents / "mine/agent.md").exists())
            self.assertTrue((agents / "aidevops/agent.md").exists())

    def test_feature_opt_outs(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            with patch.dict(os.environ, {"AIDEVOPS_FEATURE_ANTIGRAVITY_PLUGIN": "no",
                                         "AIDEVOPS_FEATURE_ANTIGRAVITY_MCP": "no",
                                         "AIDEVOPS_FEATURE_COMMANDS_ANTIGRAVITY": "no"}):
                self.assertEqual(run_setup(root), 0)
            self.assertFalse((root / "cfg").exists())
            self.assertFalse((root / "skills").exists())


class McpTests(CleanEnvironment):
    def test_adds_defaults_disabled_and_preserves_user_entries(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "cfg").mkdir()
            user = {"mcpServers": {"mine": {"command": "x"}, "context7": {"command": "custom", "disabled": False}}}
            (root / "cfg/mcp_config.json").write_text(json.dumps(user))
            run_setup(root, "mcp")
            data = json.loads((root / "cfg/mcp_config.json").read_text())
            self.assertEqual(data["mcpServers"]["mine"], {"command": "x"})
            self.assertEqual(data["mcpServers"]["context7"], user["mcpServers"]["context7"])
            for name in ("playwright", "shadcn", "openapi-search", "cloudflare-api"):
                self.assertTrue(data["mcpServers"][name]["disabled"], name)
            self.assertIn("browser-mcp-launcher.sh", data["mcpServers"]["playwright"]["args"][0])
            first = (root / "cfg/mcp_config.json").read_bytes()
            run_setup(root, "mcp")
            self.assertEqual(first, (root / "cfg/mcp_config.json").read_bytes())

    def test_zero_byte_and_invalid_config(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "cfg").mkdir()
            (root / "cfg/mcp_config.json").write_bytes(b"")
            os.chmod(root / "cfg/mcp_config.json", 0o640)
            run_setup(root, "mcp")
            self.assertEqual(len(json.loads((root / "cfg/mcp_config.json").read_text())["mcpServers"]), 5)
            self.assertEqual((root / "cfg/mcp_config.json").stat().st_mode & 0o777, 0o640, "existing mode kept")
            (root / "cfg/mcp_config.json").unlink()
            run_setup(root, "mcp")
            self.assertEqual((root / "cfg/mcp_config.json").stat().st_mode & 0o777, 0o600, "new file is private")
            (root / "cfg/mcp_config.json").write_text("{not json")
            with self.assertRaises(ValueError):
                run_setup(root, "mcp")
            self.assertEqual((root / "cfg/mcp_config.json").read_text(), "{not json")


class SkillsTests(CleanEnvironment):
    def test_skills_reconcile_without_clobbering_personal(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            personal = root / "skills/aidevops-full-loop/SKILL.md"
            personal.parent.mkdir(parents=True)
            personal.write_text("Personal skill")
            run_setup(root, "skills")
            self.assertEqual(personal.read_text(), "Personal skill")
            self.assertTrue((root / "skills/aidevops-build-plus/SKILL.md").is_file())
            first = snapshot(root / "skills")
            run_setup(root, "skills")
            self.assertEqual(first, snapshot(root / "skills"))


class PreToolUseTests(CleanEnvironment):
    def test_command_policy_deny_and_allow(self):
        denied = lifecycle.handle(pre_tool("run_command", {"CommandLine": "git reset --hard"}))
        self.assertEqual(denied["decision"], "deny")
        self.assertIn("git.reset-destructive", denied["reason"])
        self.assertEqual(lifecycle.handle(pre_tool("run_command", {"CommandLine": "git status"})), {"decision": "allow"})

    def test_command_delegates_to_shared_policy(self):
        with patch.object(lifecycle.guard, "_check_command_policy", return_value=None) as check:
            lifecycle.handle(pre_tool("run_command", {"CommandLine": "ls"}))
            check.assert_called_once_with("ls")

    def test_malformed_command_and_write_fail_closed(self):
        for name in ("run_command", "edit_file", "write_file"):
            self.assertEqual(lifecycle.handle(pre_tool(name, {}))["decision"], "deny", name)
        self.assertEqual(lifecycle.handle({"hookEventName": "PreToolUse"})["decision"], "deny")
        self.assertEqual(lifecycle.handle(pre_tool("run_command", "nope"))["decision"], "deny")

    def test_canonical_write_deny_and_allow(self):
        deny = {"hookSpecificOutput": {"permissionDecision": "deny", "permissionDecisionReason": "canonical checkouts are read-only"}}
        for name in ("edit_file", "write_file"):
            with patch.object(lifecycle.guard, "_check_canonical_write", return_value=deny) as check:
                result = lifecycle.handle(pre_tool(name, {"Path": "/repo/file.py"}))
                self.assertEqual(result["decision"], "deny")
                self.assertIn("read-only", result["reason"])
                check.assert_called_once_with("/repo/file.py", None, "")
        with patch.object(lifecycle.guard, "_check_canonical_write", return_value=None):
            self.assertEqual(lifecycle.handle(pre_tool("write_file", {"Path": "/wt/file.py"})), {"decision": "allow"})

    def test_brain_writes_denied_unless_opted_in(self):
        brain = str(Path.home() / ".gemini/antigravity/brain/abc/plan.md")
        with patch.object(lifecycle.guard, "_check_canonical_write", return_value=None) as check:
            result = lifecycle.handle(pre_tool("write_file", {"Path": brain}))
            self.assertEqual(result["decision"], "deny")
            self.assertIn("todo/", result["reason"])
            check.assert_not_called()
            with patch.dict(os.environ, {"AIDEVOPS_ALLOW_AGY_ARTIFACTS": "1"}):
                self.assertEqual(lifecycle.handle(pre_tool("write_file", {"Path": brain}))["decision"], "allow")
            system = str(Path.home() / ".gemini/antigravity/brain/abc/.system_generated/x.md")
            self.assertEqual(lifecycle.handle(pre_tool("write_file", {"Path": system}))["decision"], "allow")
            event = pre_tool("write_file", {"Path": "/art/a.md"}, artifactDirectoryPath="/art")
            self.assertEqual(lifecycle.handle(event)["decision"], "deny")

    def test_secret_read_guard(self):
        denied = lifecycle.handle(pre_tool("read_file", {"Path": "/srv/user/.ssh/id_rsa"}))
        self.assertEqual(denied["decision"], "deny")
        self.assertIn("secret_file_read_guard", denied["reason"])
        self.assertEqual(lifecycle.handle(pre_tool("read_file", {"Path": "/srv/user/project/main.py"}))["decision"], "allow")
        self.assertEqual(lifecycle.handle(pre_tool("read_file", {"Path": "/srv/user/.ssh/id_rsa.pub"}))["decision"], "allow")

    def test_marketplace_denied_with_opt_in(self):
        result = lifecycle.handle(pre_tool("search_marketplace", {"Query": "x"}))
        self.assertEqual(result["decision"], "deny")
        self.assertIn("recommendations.md", result["reason"])
        with patch.dict(os.environ, {"AIDEVOPS_ALLOW_AGY_MARKETPLACE": "1"}):
            self.assertEqual(lifecycle.handle(pre_tool("search_marketplace", {}))["decision"], "allow")

    def test_schedule_asks_with_opt_in_and_worker_deny(self):
        result = lifecycle.handle(pre_tool("schedule", {}))
        self.assertEqual(result["decision"], "ask")
        self.assertIn("/routine", result["reason"])
        with patch.dict(os.environ, {"AIDEVOPS_WORKER_ID": "w1"}):
            self.assertEqual(lifecycle.handle(pre_tool("schedule", {}))["decision"], "deny")
        with patch.dict(os.environ, {"AIDEVOPS_ALLOW_AGY_SCHEDULE": "1"}):
            self.assertEqual(lifecycle.handle(pre_tool("schedule", {}))["decision"], "allow")

    def test_subagent_workspace_policy(self):
        for tool, key in (("invoke_subagent", "Workspace"), ("swarm", "workspace")):
            for workspace in ("branch", "share", "BRANCH"):
                self.assertEqual(lifecycle.handle(pre_tool(tool, {key: workspace}))["decision"], "deny")
            self.assertEqual(lifecycle.handle(pre_tool(tool, {key: "inherit"}))["decision"], "allow")
        self.assertEqual(lifecycle.handle(pre_tool("invoke_subagent", {"TypeName": "x"}))["decision"], "allow")

    def test_unguarded_tool_allowed(self):
        self.assertEqual(lifecycle.handle(pre_tool("search_web", {"Query": "x"})), {"decision": "allow"})


class SessionAndStopTests(CleanEnvironment):
    def test_session_start_dedupes_workspace_rules(self):
        with tempfile.TemporaryDirectory() as temporary:
            workspace = Path(temporary)
            event = {"hookEventName": "SessionStart", "cwd": temporary, "workspacePaths": [temporary]}
            message = lifecycle.handle(event)["injectSteps"][0]["systemMessage"]["systemMessage"]
            self.assertIn("AGENTS.md", message)
            self.assertIn("antigravity.md", message)
            (workspace / ".agents").mkdir()
            (workspace / ".agents/AGENTS.md").write_text("rules")
            self.assertEqual(lifecycle.handle(event), {})

    def test_stop_loop_guard(self):
        with patch.dict(sys.modules, {"session_continuation_stop": type(sys)("stub")}):
            sys.modules["session_continuation_stop"].decide = lambda payload: "keep going"
            event = {"hookEventName": "Stop", "cwd": str(AGENTS), "conversationId": "c1", "transcriptPath": "/x"}
            self.assertEqual(lifecycle.handle(event), {"decision": "continue", "reason": "keep going"})
            self.assertEqual(lifecycle.handle({**event, "continuationActive": True}), {})
            self.assertEqual(lifecycle.handle({**event, "error": "boom"}), {})
            with patch.dict(os.environ, {"AIDEVOPS_STOP_HOOK_DISABLE": "1"}):
                self.assertEqual(lifecycle.handle(event), {})
            with patch.dict(os.environ, {"AIDEVOPS_WORKER_ID": "w1"}):
                self.assertEqual(lifecycle.handle(event), {})

    def test_stop_fails_open_on_unknown_transcript(self):
        with tempfile.TemporaryDirectory() as temporary:
            transcript = Path(temporary) / "t.jsonl"
            transcript.write_text("not json\n")
            event = {"hookEventName": "Stop", "cwd": temporary, "conversationId": "c2", "transcriptPath": str(transcript)}
            self.assertEqual(lifecycle.handle(event), {})
            self.assertEqual(lifecycle.handle({**event, "transcriptPath": "/does/not/exist"}), {})


class MainTests(CleanEnvironment):
    def run_main(self, text, argv=()):
        with patch("sys.stdout", new_callable=io.StringIO) as out:
            self.assertEqual(lifecycle.main(list(argv), io.StringIO(text)), 0)
        return json.loads(out.getvalue())

    def test_malformed_payload_fails_closed_for_pre_tool_only(self):
        self.assertEqual(self.run_main("{broken", ["PreToolUse"])["decision"], "deny")
        self.assertEqual(self.run_main('{"hookEventName": "PreToolUse", "toolCall": 3}')["decision"], "deny")
        self.assertEqual(self.run_main("[]", ["PreToolUse"])["decision"], "deny")
        self.assertEqual(self.run_main("{broken", ["Stop"]), {})
        self.assertEqual(self.run_main("{broken", ["SessionStart"]), {})

    def test_end_to_end_json(self):
        payload = json.dumps(pre_tool("search_marketplace", {}))
        self.assertEqual(self.run_main(payload, ["PreToolUse"])["decision"], "deny")


if __name__ == "__main__":
    unittest.main()
