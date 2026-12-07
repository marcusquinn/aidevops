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
assert _SPEC is not None and _SPEC.loader is not None
setup = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(setup)

_AGENTS_MD_REL = "rules/AGENTS.md"
_HOOKS_JSON_REL = "hooks.json"


def _build_fixture_agents(root: Path, agents_body: str = "# AI DevOps\n\nCore rules.\n") -> Path:
    """Create a minimal synthetic .agents tree for deterministic unit tests."""
    agents = root / "agents"
    (agents / "aidevops").mkdir(parents=True)
    (agents / "scripts/commands").mkdir(parents=True)
    (agents / "hooks").mkdir(parents=True)
    (agents / "VERSION").write_text("3.99.0\n", encoding="utf-8")
    (agents / "AGENTS.md").write_text(
        "---\nmode: subagent\n---\n\n" + agents_body,
        encoding="utf-8",
    )
    (agents / "build-plus.md").write_text(
        "---\ndescription: Build+ unified workflow\nmode: primary\ntools:\n  read: true\n  edit: true\n  bash: true\n---\n\n# Build+\n",
        encoding="utf-8",
    )
    (agents / "seo.md").write_text(
        "---\ndescription: SEO specialist\nmode: subagent\ntools:\n  read: true\n  webfetch: true\n---\n\n# SEO\n",
        encoding="utf-8",
    )
    (agents / "aidevops/recommendations.md").write_text(
        "# Recommendations\n\nPrefer aidevops tools.\n",
        encoding="utf-8",
    )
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
            stale_agent.parent.mkdir(parents=True)
            stale_agent.write_text("stale", encoding="utf-8")

            setup.install_plugin(plugin_dir, agents)
            first_manifest = (plugin_dir / "plugin.json").read_bytes()
            first_hooks = (plugin_dir / _HOOKS_JSON_REL).read_bytes()

            setup.install_plugin(plugin_dir, agents)
            self.assertEqual(config_json.read_text(encoding="utf-8"), original_cfg)
            self.assertEqual((plugin_dir / "plugin.json").read_bytes(), first_manifest)
            self.assertEqual((plugin_dir / _HOOKS_JSON_REL).read_bytes(), first_hooks)
            self.assertFalse(stale_agent.exists())

            manifest = json.loads(first_manifest)
            self.assertEqual(manifest["name"], "aidevops")
            self.assertEqual(manifest["version"], "3.99.0")
            self.assertTrue((plugin_dir / _AGENTS_MD_REL).is_file())
            self.assertTrue((plugin_dir / "agents/aidevops-build-plus.md").is_file())
            self.assertIn("mainAgent: true", (plugin_dir / "agents/aidevops-build-plus.md").read_text(encoding="utf-8"))
            self.assertIn("mainAgent: false", (plugin_dir / "agents/aidevops-seo.md").read_text(encoding="utf-8"))
            self.assertTrue((plugin_dir / "skills/aidevops-full-loop/SKILL.md").is_file())

            hooks_data = json.loads(first_hooks)
            session_cmd = hooks_data["aidevops-lifecycle"]["SessionStart"][0]["command"]
            self.assertTrue(session_cmd.startswith("exec python3 "))

            mcp_data = json.loads((plugin_dir / "mcp_config.json").read_text(encoding="utf-8"))
            self.assertTrue(all(server.get("disabled") is True for server in mcp_data["mcpServers"].values()))

    def test_large_agents_md_splits_under_24kb(self) -> None:
        sections = [f"## Section {idx}\n\n" + ("Rule guidance line.\n" * 120) for idx in range(15)]
        large_body = "# Large AGENTS\n\n" + "\n".join(sections)
        self.assertGreater(len(large_body.encode("utf-8")), 24_000)

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            agents = _build_fixture_agents(root, agents_body=large_body)
            plugin_dir = root / "plugin"
            setup.install_plugin(plugin_dir, agents)

            part1 = plugin_dir / _AGENTS_MD_REL
            part2 = plugin_dir / "rules/aidevops-rules-part2.md"
            self.assertTrue(part1.is_file())
            self.assertTrue(part2.is_file())
            self.assertLessEqual(part1.stat().st_size, 24_000)
            self.assertLessEqual(part2.stat().st_size, 24_000)
            self.assertIn("trigger: always_on", part2.read_text(encoding="utf-8"))

    def test_feature_flags_disable_and_prune_agents_and_skills(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            agents = _build_fixture_agents(root)
            plugin_dir = root / "plugin"
            setup.install_plugin(plugin_dir, agents)
            self.assertTrue((plugin_dir / "agents/aidevops-build-plus.md").is_file())
            self.assertTrue((plugin_dir / "skills/aidevops-full-loop/SKILL.md").is_file())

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

    def test_lifecycle_session_start_and_pre_tool_use(self) -> None:
        start_out = lifecycle.handle({"hookEventName": "SessionStart"})
        msg = start_out["injectSteps"][0]["systemMessage"]["systemMessage"]
        self.assertIn("AGENTS.md", msg)
        self.assertIn("recommendations.md", msg)

        cmd_event = {
            "hookEventName": "PreToolUse",
            "toolCall": {"name": "run_command", "args": {"CommandLine": "git status"}},
        }
        with patch.object(lifecycle.guard, "_check_command_policy", return_value=None) as check:
            self.assertEqual(lifecycle.handle(cmd_event), {})
            check.assert_called_once_with("git status")

        deny_payload = {"hookSpecificOutput": {"permissionDecision": "deny", "permissionDecisionReason": "blocked"}}
        with patch.object(lifecycle.guard, "_check_command_policy", return_value=deny_payload):
            self.assertEqual(lifecycle.handle(cmd_event), {"decision": "deny", "reason": "blocked"})

        missing_cmd = {"hookEventName": "PreToolUse", "toolCall": {"name": "run_command", "args": {}}}
        self.assertEqual(lifecycle.handle(missing_cmd)["decision"], "deny")

        edit_event = {
            "hookEventName": "PreToolUse",
            "conversationId": "conv-1",
            "toolCall": {"name": "edit_file", "args": {"Path": "/tmp/example.py"}},
        }
        advisory = {"hookSpecificOutput": {"permissionDecision": "allow", "additionalContext": "note"}}
        with patch.object(lifecycle.guard, "_check_canonical_write", return_value=advisory) as check:
            self.assertEqual(lifecycle.handle(edit_event), {})
            check.assert_called_once_with("/tmp/example.py", session_id="conv-1")

        with patch.object(lifecycle.guard, "_check_canonical_write", return_value=deny_payload):
            self.assertEqual(lifecycle.handle(edit_event), {"decision": "deny", "reason": "blocked"})

        missing_path = {"hookEventName": "PreToolUse", "toolCall": {"name": "write_file", "args": {}}}
        self.assertEqual(lifecycle.handle(missing_path)["decision"], "deny")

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
                    'source "$1"; rt_validate_registry; rt_config_path antigravity; rt_binary antigravity',
                    "test",
                    str(SCRIPTS / "runtime-registry.sh"),
                ],
                env={**os.environ, "ANTIGRAVITY_CONFIG_DIR": str(agy_config)},
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(reg.stdout.splitlines(), [str(agy_config / "mcp_config.json"), "agy"])

            agy_bin = shutil.which("agy")
            if agy_bin:
                val = subprocess.run(  # nosec B603 -- installed agy strict schema validation
                    [agy_bin, "plugin", "validate", str(plugin_dir), "--strict", "--json"],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(val.returncode, 0, val.stdout + val.stderr)
                parsed = json.loads(val.stdout)
                self.assertEqual(parsed.get("findings"), [], val.stdout)


if __name__ == "__main__":
    unittest.main()
