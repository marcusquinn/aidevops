#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Native Antigravity / agy plugin setup and lifecycle contract regression tests."""

from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess  # nosec B404 -- fixed local helper/validator invocations only.
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS.parent / "hooks"))
import antigravity_lifecycle as lifecycle  # noqa: E402

_SPEC = importlib.util.spec_from_file_location("antigravity_setup", SCRIPTS / "antigravity-setup.py")
if _SPEC is None or _SPEC.loader is None:
    raise RuntimeError("Failed to load antigravity-setup.py module specification")
setup = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(setup)

_AGENTS_MD_REL = "rules/AGENTS.md"
_HOOKS_JSON_REL = "hooks.json"
_MOCK_PATH = "/workspace/example.py"


def _build_fixture_agents(root: Path, agents_body: str = "# AI DevOps\n\nCore rules.\n") -> Path:
    """Create a minimal synthetic .agents tree for deterministic unit tests."""
    agents = root / "agents"
    (agents / "aidevops").mkdir(parents=True)
    (agents / "scripts/commands").mkdir(parents=True)
    (agents / "hooks").mkdir(parents=True)
    (agents / "VERSION").write_text("3.99.0\n", encoding="utf-8")
    (agents / "AGENTS.md").write_text("---\nmode: subagent\n---\n\n" + agents_body, encoding="utf-8")
    (agents / "build-plus.md").write_text(
        "---\ndescription: Build+ unified workflow\nmode: primary\ntools:\n  read: true\n  edit: true\n  bash: true\n---\n\n# Build+\n",
        encoding="utf-8",
    )
    (agents / "seo.md").write_text(
        "---\ndescription: SEO specialist\nmode: subagent\ntools:\n  read: true\n  webfetch: true\n---\n\n# SEO\n",
        encoding="utf-8",
    )
    (agents / "aidevops/recommendations.md").write_text("# Recommendations\n\nPrefer aidevops tools.\n", encoding="utf-8")
    (agents / "scripts/commands/full-loop.md").write_text(
        "---\ndescription: End-to-end development loop\n---\n\nRun full loop.\n",
        encoding="utf-8",
    )
    (agents / "hooks/antigravity_lifecycle.py").write_text("#!/usr/bin/env python3\n", encoding="utf-8")
    return agents


class AntigravitySetupTests(unittest.TestCase):
    def test_install_plugin_idempotent_and_preserves_config_json(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            agents = _build_fixture_agents(root)
            config_dir = root / "config"
            config_dir.mkdir()
            config_json = config_dir / "config.json"
            original_cfg = '{"plugins":{"aidevops":{"disabled":false}}}\n'
            config_json.write_text(original_cfg, encoding="utf-8")
            plugin_dir = config_dir / "plugins/aidevops"

            stale_agent = plugin_dir / "agents/aidevops-obsolete.md"
            active_tmp = plugin_dir / "rules/.aidevops-active-writer"
            stale_agent.parent.mkdir(parents=True)
            active_tmp.parent.mkdir(parents=True)
            stale_agent.write_text("stale", encoding="utf-8")
            active_tmp.write_text("inflight", encoding="utf-8")

            setup.install_plugin(plugin_dir, agents)
            first_manifest = (plugin_dir / "plugin.json").read_bytes()
            first_hooks = (plugin_dir / _HOOKS_JSON_REL).read_bytes()

            setup.install_plugin(plugin_dir, agents)
            self.assertEqual(config_json.read_text(encoding="utf-8"), original_cfg)
            self.assertEqual((plugin_dir / "plugin.json").read_bytes(), first_manifest)
            self.assertEqual((plugin_dir / _HOOKS_JSON_REL).read_bytes(), first_hooks)
            self.assertFalse(stale_agent.exists())
            self.assertTrue(active_tmp.exists())

            manifest = json.loads(first_manifest)
            self.assertEqual(manifest["name"], "aidevops")
            self.assertEqual(manifest["version"], "3.99.0")
            self.assertIn("mainAgent: true", (plugin_dir / "agents/aidevops-build-plus.md").read_text(encoding="utf-8"))
            self.assertIn("mainAgent: false", (plugin_dir / "agents/aidevops-seo.md").read_text(encoding="utf-8"))
            self.assertTrue((plugin_dir / "skills/aidevops-full-loop/SKILL.md").is_file())

            hooks_data = json.loads(first_hooks)
            session_cmd = hooks_data["aidevops-lifecycle"]["SessionStart"][0]["command"]
            pre_cmd = hooks_data["aidevops-lifecycle"]["PreToolUse"][0]["hooks"][0]["command"]
            self.assertTrue(session_cmd.startswith("exec python3 ") and "--event SessionStart" in session_cmd)
            self.assertTrue(pre_cmd.startswith("exec python3 ") and "--event PreToolUse" in pre_cmd)

            mcp_data = json.loads((plugin_dir / "mcp_config.json").read_text(encoding="utf-8"))
            self.assertTrue(all(server.get("disabled") is True for server in mcp_data["mcpServers"].values()))

    def test_source_validation_relative_paths_and_stale_hooks_cleanup(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            agents = _build_fixture_agents(root)
            plugin_dir = root / "plugin"

            old_cwd = os.getcwd()
            try:
                os.chdir(root)
                setup.install_plugin(plugin_dir, Path("agents"))
            finally:
                os.chdir(old_cwd)

            hooks_text = (plugin_dir / _HOOKS_JSON_REL).read_text(encoding="utf-8")
            self.assertIn(str(agents.resolve()), hooks_text)

            with self.assertRaises(ValueError):
                setup.install_plugin(plugin_dir, root / "missing-agents")
            self.assertTrue((plugin_dir / _AGENTS_MD_REL).is_file())

            (agents / "hooks/antigravity_lifecycle.py").unlink()
            setup.install_plugin(plugin_dir, agents)
            self.assertFalse((plugin_dir / _HOOKS_JSON_REL).exists())

    def test_large_rules_split_whole_sections_and_reject_oversized_section(self) -> None:
        sections = [f"## Section {idx}\n\n```bash\necho {idx}\n```\n" + ("Rule guidance line.\n" * 120) for idx in range(15)]
        large_body = "# Large AGENTS\n\n" + "\n".join(sections)

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            agents = _build_fixture_agents(root, agents_body=large_body)
            (agents / "build-plus.md").write_text("---\ndescription: Build+\n---\n\n" + large_body, encoding="utf-8")
            plugin_dir = root / "plugin"
            setup.install_plugin(plugin_dir, agents)

            for rel in (_AGENTS_MD_REL, "rules/aidevops-rules-part2.md", "rules/aidevops-build-plus.md", "rules/aidevops-build-plus-part2.md"):
                path = plugin_dir / rel
                self.assertTrue(path.is_file(), rel)
                self.assertLessEqual(path.stat().st_size, 24_000, rel)
                self.assertEqual(path.read_text(encoding="utf-8").count("```") % 2, 0, rel)
            self.assertIn("trigger: always_on", (plugin_dir / "rules/aidevops-rules-part2.md").read_text(encoding="utf-8"))
            self.assertIn("trigger: model_decision", (plugin_dir / "rules/aidevops-build-plus-part2.md").read_text(encoding="utf-8"))

            (agents / "AGENTS.md").write_text("# Huge\n\n## One\n\n" + ("x" * 25_000) + "\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                setup.install_plugin(plugin_dir, agents)

    def test_feature_flags_disable_and_prune_agents_and_skills(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            agents = _build_fixture_agents(root)
            plugin_dir = root / "plugin"
            setup.install_plugin(plugin_dir, agents)

            env = {
                "AIDEVOPS_FEATURE_AGENTS_ANTIGRAVITY": "no",
                "AIDEVOPS_FEATURE_COMMANDS_ANTIGRAVITY": "no",
            }
            with patch.dict(os.environ, env):
                setup.install_plugin(plugin_dir, agents)

            self.assertFalse((plugin_dir / "agents/aidevops-build-plus.md").exists())
            self.assertFalse((plugin_dir / "skills/aidevops-full-loop/SKILL.md").exists())
            self.assertTrue((plugin_dir / _AGENTS_MD_REL).is_file())
            self.assertTrue((plugin_dir / _HOOKS_JSON_REL).is_file())

    def test_lifecycle_session_start_pre_tool_use_and_desktop_fallback(self) -> None:
        start_out = lifecycle.handle({"hookEventName": "SessionStart"})
        msg = start_out["injectSteps"][0]["systemMessage"]["systemMessage"]
        self.assertIn("AGENTS.md", msg)
        self.assertIn("recommendations.md", msg)

        cmd_event = {
            "conversationId": "conv-1",
            "toolCall": {"name": "run_command", "args": {"CommandLine": "git status"}},
        }
        allow_payload = {"decision": "allow"}
        deny_payload = {"hookSpecificOutput": {"permissionDecision": "deny", "permissionDecisionReason": "blocked"}}
        with patch.object(lifecycle.guard, "_check_command_policy", return_value=None) as pol:
            with patch.object(lifecycle.guard, "_check_session_owner", return_value=None) as own:
                self.assertEqual(lifecycle.handle(cmd_event), allow_payload)
                pol.assert_called_once_with("git status")
                own.assert_called_once_with([], "conv-1", "git status")

        with patch.object(lifecycle.guard, "_check_command_policy", return_value=None):
            with patch.object(lifecycle.guard, "_check_session_owner", return_value=deny_payload):
                self.assertEqual(lifecycle.handle(cmd_event, forced_event="PreToolUse"), {"decision": "deny", "reason": "blocked"})

        with patch.object(lifecycle.guard, "_check_command_policy", return_value=deny_payload):
            self.assertEqual(lifecycle.handle(cmd_event), {"decision": "deny", "reason": "blocked"})

        missing_cmd = {"hookEventName": "PreToolUse", "toolCall": {"name": "run_command", "args": {}}}
        self.assertEqual(lifecycle.handle(missing_cmd)["decision"], "deny")

        edit_event = {
            "hookEventName": "PreToolUse",
            "conversationId": "conv-1",
            "toolCall": {"name": "edit_file", "args": {"Path": _MOCK_PATH}},
        }
        advisory = {"hookSpecificOutput": {"permissionDecision": "allow", "additionalContext": "note"}}
        with patch.object(lifecycle.guard, "_check_canonical_write", return_value=advisory) as check:
            self.assertEqual(lifecycle.handle(edit_event), allow_payload)
            check.assert_called_once_with(_MOCK_PATH, session_id="conv-1")

        with patch.object(lifecycle.guard, "_check_canonical_write", return_value=deny_payload):
            self.assertEqual(lifecycle.handle(edit_event), {"decision": "deny", "reason": "blocked"})

        missing_path = {"hookEventName": "PreToolUse", "toolCall": {"name": "write_file", "args": {}}}
        self.assertEqual(lifecycle.handle(missing_path)["decision"], "deny")

        secret_read = {"hookEventName": "PreToolUse", "toolCall": {"name": "read_file", "args": {"Path": "/workspace/.env"}}}
        self.assertEqual(lifecycle.handle(secret_read)["decision"], "deny")
        safe_read = {"hookEventName": "PreToolUse", "toolCall": {"name": "read_file", "args": {"Path": "/workspace/README.md"}}}
        self.assertEqual(lifecycle.handle(safe_read), allow_payload)

        branch_sub = {"hookEventName": "PreToolUse", "toolCall": {"name": "invoke_subagent", "args": {"Workspace": "branch"}}}
        self.assertEqual(lifecycle.handle(branch_sub)["decision"], "deny")
        inherit_sub = {"hookEventName": "PreToolUse", "toolCall": {"name": "invoke_subagent", "args": {"Workspace": "inherit"}}}
        self.assertEqual(lifecycle.handle(inherit_sub), allow_payload)

        mkt = {"hookEventName": "PreToolUse", "toolCall": {"name": "search_marketplace", "args": {"queries": ["foo"]}}}
        self.assertEqual(lifecycle.handle(mkt)["decision"], "deny")
        with patch.dict(os.environ, {"AIDEVOPS_ALLOW_AGY_MARKETPLACE": "1"}):
            self.assertEqual(lifecycle.handle(mkt), allow_payload)

        with tempfile.TemporaryDirectory() as temporary:
            self.assertEqual(lifecycle._resolve_event_cwd({"cwd": temporary}), temporary)
            self.assertEqual(lifecycle._resolve_event_cwd({"workspacePaths": [temporary]}), temporary)

    def test_real_setup_update_registry_and_agy_strict_validate(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            agents = root / ".aidevops/agents"
            agents.parent.mkdir(parents=True)
            agents.symlink_to(SCRIPTS.parent, target_is_directory=True)
            agy_config = root / "agy-config"
            agy_config.mkdir()

            cmd = 'source "$1"; print_info() { :; }; print_success() { :; }; update_antigravity_config; update_antigravity_config'
            subprocess.run(  # nosec B603 -- real setup module with isolated HOME
                ["/bin/bash", "-c", cmd, "test", str(SCRIPTS / "setup/modules/config.sh")],
                env={**os.environ, "HOME": str(root), "ANTIGRAVITY_CONFIG_DIR": str(agy_config)},
                capture_output=True,
                text=True,
                check=True,
            )

            plugin_dir = agy_config / "plugins/aidevops"
            self.assertTrue((plugin_dir / "plugin.json").is_file())
            self.assertTrue((plugin_dir / _AGENTS_MD_REL).is_file())
            self.assertTrue((plugin_dir / _HOOKS_JSON_REL).is_file())
            self.assertTrue((plugin_dir / "agents/aidevops-build-plus.md").is_file())
            self.assertTrue((plugin_dir / "skills/aidevops-full-loop/SKILL.md").is_file())

            reg = subprocess.run(  # nosec B603 -- repository-owned registry check
                [
                    "/bin/bash",
                    "-c",
                    'source "$1"; rt_validate_registry; rt_config_path antigravity; rt_binary antigravity; rt_headless_cmdline_pattern antigravity',
                    "test",
                    str(SCRIPTS / "runtime-registry.sh"),
                ],
                env={**os.environ, "ANTIGRAVITY_CONFIG_DIR": str(agy_config)},
                capture_output=True,
                text=True,
                check=True,
            )
            lines = reg.stdout.splitlines()
            self.assertEqual(lines[:2], [str(agy_config / "mcp_config.json"), "agy"])
            pattern = lines[2]
            for sample, expected_match in (
                ("agy -p task", 0),
                ("agy --dangerously-skip-permissions -p task", 0),
                ("/usr/local/bin/agy --print=json task", 0),
                ("agy --prompt-interactive task", 1),
                ("agy", 1),
            ):
                check = subprocess.run(  # nosec B603 -- POSIX ERE match matching session-count-helper
                    ["/bin/bash", "-c", '[[ "$1" =~ $2 ]]', "test", sample, pattern],
                    capture_output=True,
                    check=False,
                )
                self.assertEqual(check.returncode, expected_match, sample)

            agy_bin = shutil.which("agy")
            if agy_bin:
                val = subprocess.run(  # nosec B603 -- installed agy strict schema validation
                    [agy_bin, "plugin", "validate", str(plugin_dir), "--strict", "--json"],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(val.returncode, 0, val.stdout + val.stderr)
                self.assertEqual(json.loads(val.stdout).get("findings"), [], val.stdout)


if __name__ == "__main__":
    unittest.main()
