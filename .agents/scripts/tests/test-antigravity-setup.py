#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Native Antigravity / agy plugin setup and lifecycle contract regression tests."""

from __future__ import annotations

from contextlib import redirect_stdout
import importlib.util
import io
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
sys.path.insert(0, str(SCRIPTS))
sys.path.insert(0, str(SCRIPTS.parent / "hooks"))
import antigravity_lifecycle as lifecycle  # noqa: E402
from antigravity_title import window_title  # noqa: E402
from lib import antigravity_apparmor as apparmor  # noqa: E402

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
    shutil.copyfile(SCRIPTS.parent / "subagent-index.toon", agents / "subagent-index.toon")
    (agents / "AGENTS.md").write_text("---\nmode: subagent\n---\n\n" + agents_body, encoding="utf-8")
    (agents / "build-plus.md").write_text(
        "---\ndescription: Build+ unified workflow\nmode: primary\ntools:\n  read: true\n  edit: true\n  bash: true\n---\n\n# Build+\n",
        encoding="utf-8",
    )
    (agents / "seo.md").write_text(
        "---\ndescription: SEO specialist\nmode: primary\ntools:\n  read: true\n  webfetch: true\n---\n\n# SEO\n",
        encoding="utf-8",
    )
    (agents / "aidevops/recommendations.md").write_text("# Recommendations\n\nPrefer aidevops tools.\n", encoding="utf-8")
    (agents / "scripts/commands/full-loop.md").write_text(
        "---\ndescription: End-to-end development loop\n---\n\nRun full loop.\n",
        encoding="utf-8",
    )
    (agents / "hooks/antigravity_lifecycle.py").write_text("#!/usr/bin/env python3\n", encoding="utf-8")
    (agents / "hooks/antigravity_session_bus_relay.py").write_text("#!/usr/bin/env python3\n", encoding="utf-8")
    return agents


class AntigravitySetupTests(unittest.TestCase):
    def test_cli_title_uses_conversation_id_and_preserves_custom_settings(self) -> None:
        payload = {"conversation_id": "1234-ABC123", "session_id": "wrong-id0000",
                   "conversation_title": "Review\x07 tabs · @old123"}
        with patch.dict(os.environ, {"AIDEVOPS_SESSION_TITLE_ID": "1", "AIDEVOPS_SESSION_BUS_DISABLE": "0"}):
            self.assertEqual(window_title(payload), "Review tabs · @abc123")
            self.assertEqual(window_title({"session_id": "wrong-id0000"}), "Antigravity")
            with tempfile.TemporaryDirectory() as temporary:
                settings = Path(temporary) / "settings.json"
                settings.write_text('{"model":"keep"}', encoding="utf-8")
                setup.install_cli_title(settings, SCRIPTS.parent)
                installed = json.loads(settings.read_text(encoding="utf-8"))
                self.assertEqual(installed["model"], "keep")
                self.assertIn("antigravity_title.py", installed["title"]["command"])
                for custom in ('{"title":{"command":"mine"}}', '{"title":null}', "{broken"):
                    settings.write_text(custom, encoding="utf-8")
                    setup.install_cli_title(settings, SCRIPTS.parent)
                    self.assertEqual(settings.read_text(encoding="utf-8"), custom)
            os.environ["AIDEVOPS_SESSION_TITLE_ID"] = "false"
            self.assertEqual(window_title(payload), "Review tabs")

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

            codex_skills = root / "no-codex-skills"
            setup.install_plugin(plugin_dir, agents, codex_skills_dir=codex_skills)
            first_manifest = (plugin_dir / "plugin.json").read_bytes()
            first_hooks = (plugin_dir / _HOOKS_JSON_REL).read_bytes()

            setup.install_plugin(plugin_dir, agents, codex_skills_dir=codex_skills)
            self.assertEqual(config_json.read_text(encoding="utf-8"), original_cfg)
            self.assertFalse((config_dir / "skills.json").exists())
            self.assertEqual((plugin_dir / "plugin.json").read_bytes(), first_manifest)
            self.assertEqual((plugin_dir / _HOOKS_JSON_REL).read_bytes(), first_hooks)
            self.assertFalse(stale_agent.exists())
            self.assertTrue(active_tmp.exists())

            manifest = json.loads(first_manifest)
            self.assertEqual(manifest["name"], "aidevops")
            self.assertEqual(manifest["version"], "3.99.0")
            bp_text = (plugin_dir / "agents/aidevops-build-plus.md").read_text(encoding="utf-8")
            self.assertIn("mainAgent: true", bp_text)
            for interactive_tool in ("update_steps", "manage_subagents", "ask_question", "schedule"):
                self.assertIn(interactive_tool, bp_text)
            self.assertNotIn("update_focus", bp_text)
            self.assertIn("mainAgent: false", (plugin_dir / "agents/aidevops-seo.md").read_text(encoding="utf-8"))
            skill_text = (plugin_dir / "skills/aidevops-full-loop/SKILL.md").read_text(encoding="utf-8")
            self.assertIn("disable-model-invocation: true", skill_text)

            hooks_data = json.loads(first_hooks)
            session_cmd = hooks_data["aidevops-lifecycle"]["SessionStart"][0]["command"]
            pre_inv_cmd = hooks_data["aidevops-lifecycle"]["PreInvocation"][0]["command"]
            pre_cmd = hooks_data["aidevops-lifecycle"]["PreToolUse"][0]["hooks"][0]["command"]
            stop_cmd = hooks_data["aidevops-lifecycle"]["Stop"][0]["command"]
            self.assertTrue(session_cmd.startswith("exec python3 ") and "--event SessionStart" in session_cmd)
            self.assertTrue(pre_inv_cmd.startswith("exec python3 ") and "--event PreInvocation" in pre_inv_cmd)
            self.assertTrue(pre_cmd.startswith("exec python3 ") and "--event PreToolUse" in pre_cmd)
            self.assertTrue(stop_cmd.startswith("exec python3 ") and "--event Stop" in stop_cmd)
            bridge_text = (plugin_dir / "rules/aidevops-antigravity.md").read_text(encoding="utf-8")
            self.assertIn("aidevops sessions list", bridge_text)
            self.assertIn("watch-inbox --once", bridge_text)
            extras_text = (plugin_dir / "rules/aidevops-antigravity-extras.md").read_text(encoding="utf-8")
            self.assertIn("trigger: model_decision", extras_text)
            self.assertIn("image-generator", extras_text)
            self.assertIn("--mode image", extras_text)
            sidecar_json = plugin_dir / "sidecars/session-bus-relay/sidecar.json"
            self.assertTrue(sidecar_json.is_file())
            sidecar_data = json.loads(sidecar_json.read_text(encoding="utf-8"))
            self.assertEqual(sidecar_data["command"], "python3")
            self.assertEqual(sidecar_data["restart_policy"], "always")
            self.assertIn("antigravity_session_bus_relay.py", sidecar_data["args"][0])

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
            (agents / "hooks/antigravity_session_bus_relay.py").unlink()
            setup.install_plugin(plugin_dir, agents)
            self.assertFalse((plugin_dir / _HOOKS_JSON_REL).exists())
            self.assertFalse((plugin_dir / "sidecars/session-bus-relay/sidecar.json").exists())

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
            self.assertTrue((plugin_dir / "sidecars/session-bus-relay/sidecar.json").is_file())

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
                parsed_val = json.loads(val.stdout)
                self.assertEqual(parsed_val.get("findings"), [], val.stdout)
                self.assertEqual(parsed_val.get("components", {}).get("sidecars"), 1, val.stdout)

    def test_lifecycle_session_bus_presence_delivery_and_stop(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bus_dir = root / "bus"
            work_dir = root / "workspace"
            work_dir.mkdir()
            conv_id = "01928ae0-test-423b-8b3e-99df162d5cfa"
            sid = f"agy_{conv_id}"

            def queue_msg(msg_id: str, msg_type: str, text: str, origin: str = "opencode") -> None:
                inbox = bus_dir / "inbox" / sid
                inbox.mkdir(parents=True, exist_ok=True)
                payload = {
                    "v": 1,
                    "id": msg_id,
                    "type": msg_type,
                    "from": {"session_id": "ses_peer01", "handle": "repo-peer", "repo": "o/r", "branch": "main", "origin": origin},
                    "to": sid,
                    "to_handle": "",
                    "re": "",
                    "text": text,
                    "hops": 0,
                    "created_ms": 1700000000001,
                }
                (inbox / f"1700000000001-{msg_id}.json").write_text(json.dumps(payload) + "\n", encoding="utf-8")

            with patch.dict(os.environ, {"AIDEVOPS_SESSION_BUS_DIR": str(bus_dir), "AIDEVOPS_SESSION_TITLE_ID": "1"}):
                start_out = lifecycle.handle({
                    "hookEventName": "SessionStart",
                    "conversationId": conv_id,
                    "cwd": str(work_dir),
                    "transcriptPath": str(root / ".gemini/antigravity/transcript.jsonl"),
                })
                start_msg = start_out["injectSteps"][0]["systemMessage"]["systemMessage"]
                self.assertIn(sid, start_msg)
                self.assertIn("@2d5cfa", start_msg)
                self.assertIn("@2d5cfa", start_out["injectSteps"][0]["systemMessage"]["metadata"]["user_markdown"])
                self.assertIn("aidevops sessions", start_msg)
                presence = json.loads((bus_dir / "presence" / f"{sid}.json").read_text(encoding="utf-8"))
                self.assertEqual(presence["kind"], "antigravity")
                self.assertEqual(presence["runtime"], "antigravity-app")
                self.assertTrue(presence["messageable"])
                self.assertEqual(presence["status"], "busy")

                self.assertEqual(lifecycle.handle({"hookEventName": "PreInvocation", "conversationId": conv_id,
                                                   "cwd": str(work_dir), "lastUserInput": "Review tabs"}), {})
                queue_msg("msg_pre1", "ask", "Need status on PR?")
                pre_out = lifecycle.handle({"hookEventName": "PreInvocation", "conversationId": conv_id, "cwd": str(work_dir)})
                injected = pre_out["injectSteps"][0]["systemMessage"]["systemMessage"]
                self.assertIn("[aidevops session-bus] Question msg_pre1", injected)
                self.assertIn("aidevops sessions reply msg_pre1", injected)
                self.assertIn("> Need status on PR?", injected)
                self.assertTrue((bus_dir / "inbox" / sid / "delivered" / "1700000000001-msg_pre1.json").is_file())

                queue_msg("msg_stop1", "ask", "Quick follow-up?")
                stop_cont = lifecycle.handle({
                    "hookEventName": "Stop",
                    "conversationId": conv_id,
                    "cwd": str(work_dir),
                    "terminationReason": "NO_TOOL_CALL",
                    "continuationActive": False,
                })
                self.assertEqual(stop_cont["decision"], "continue")
                self.assertIn("Quick follow-up?", stop_cont["reason"])

                queue_msg("msg_chat1", "ask", "External chat ask", origin="chat:matrix:!room")
                subs = bus_dir / "subs" / sid
                subs.mkdir(parents=True, exist_ok=True)
                (subs / "ses_watch1.json").write_text(
                    json.dumps({"v": 1, "subscriber": "ses_watch1", "handle": "watcher", "created_ms": 1700000000000}),
                    encoding="utf-8",
                )
                stop_done = lifecycle.handle({
                    "hookEventName": "Stop",
                    "conversationId": conv_id,
                    "cwd": str(work_dir),
                    "terminationReason": "NO_TOOL_CALL",
                    "continuationActive": False,
                })
                self.assertEqual(stop_done["decision"], "stop")
                idle_presence = json.loads((bus_dir / "presence" / f"{sid}.json").read_text(encoding="utf-8"))
                self.assertEqual(idle_presence["status"], "idle")
                self.assertEqual(idle_presence["title"], "Review tabs")
                notices = list((bus_dir / "inbox" / "ses_watch1").glob("*.json"))
                self.assertEqual(len(notices), 1)
                self.assertEqual(json.loads(notices[0].read_text(encoding="utf-8"))["type"], "idle-notice")

            with patch.dict(os.environ, {"AIDEVOPS_SESSION_BUS_DIR": str(bus_dir), "AIDEVOPS_SESSION_BUS_DISABLE": "1"}):
                lifecycle.handle({"hookEventName": "SessionStart", "conversationId": "disabled-conv", "cwd": str(work_dir)})
                self.assertFalse((bus_dir / "presence" / "agy_disabled-conv.json").exists())

    def test_linux_apparmor_userns_advisory_and_status_output(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            sysctl = root / "apparmor_restrict_unprivileged_userns"
            profiles_dir = root / "apparmor.d"
            profiles_dir.mkdir()
            agy_path = root / ".local/bin/agy"
            agy_path.parent.mkdir(parents=True)
            agy_path.write_text("#!/bin/sh\n", encoding="utf-8")

            sysctl.write_text("1\n", encoding="utf-8")
            self.assertIsNone(
                setup.linux_apparmor_userns_advisory(
                    platform="darwin",
                    sysctl_path=sysctl,
                    profiles_dir=profiles_dir,
                    agy_bin=str(agy_path),
                )
            )
            self.assertIsNone(
                setup.linux_apparmor_userns_advisory(
                    platform="linux",
                    sysctl_path=sysctl,
                    profiles_dir=profiles_dir,
                    agy_bin="",
                )
            )

            sysctl.write_text("0\n", encoding="utf-8")
            self.assertIsNone(
                setup.linux_apparmor_userns_advisory(
                    platform="linux",
                    sysctl_path=sysctl,
                    profiles_dir=profiles_dir,
                    agy_bin=str(agy_path),
                )
            )

            sysctl.write_text("1\n", encoding="utf-8")
            advisory = setup.linux_apparmor_userns_advisory(
                platform="linux",
                sysctl_path=sysctl,
                profiles_dir=profiles_dir,
                agy_bin=str(agy_path),
            )
            self.assertIsNotNone(advisory)
            if advisory is None:
                self.fail("expected AppArmor advisory when userns=1 and no profile exists")
            self.assertIn("apparmor_restrict_unprivileged_userns=1", advisory)
            self.assertIn(str(agy_path.resolve()), advisory)
            self.assertIn("/etc/apparmor.d/agy", advisory)

            # Unreadable profiles directory fails gracefully (still emits advisory without crashing).
            with patch.object(Path, "iterdir", side_effect=PermissionError("denied")):
                self.assertIsNotNone(
                    setup.linux_apparmor_userns_advisory(
                        platform="linux",
                        sysctl_path=sysctl,
                        profiles_dir=profiles_dir,
                        agy_bin=str(agy_path),
                    )
                )

            # Commented-out, denied, wrong-block, or prefix-only attachments must not suppress the advisory.
            invalid_profiles = (
                f"abi <abi/4.0>,\nprofile agy {agy_path.resolve()} flags=(unconfined) {{\n  # userns,\n}}\n",
                f"abi <abi/4.0>,\nprofile agy {agy_path.resolve()} flags=(unconfined) {{\n  deny userns,\n}}\n",
                f"abi <abi/4.0>,\nprofile agy {agy_path.resolve()}-old flags=(unconfined) {{\n  userns,\n}}\n",
                (
                    f"abi <abi/4.0>,\nprofile agy {agy_path.resolve()} flags=(unconfined) {{\n  deny userns,\n}}\n"
                    "profile other /usr/bin/other flags=(unconfined) {\n  userns,\n}\n"
                ),
            )
            for invalid_profile in invalid_profiles:
                (profiles_dir / "agy").write_text(invalid_profile, encoding="utf-8")
                self.assertIsNotNone(
                    setup.linux_apparmor_userns_advisory(
                        platform="linux",
                        sysctl_path=sysctl,
                        profiles_dir=profiles_dir,
                        agy_bin=str(agy_path),
                    )
                )

            # Unreadable canonical /etc/apparmor.d/agy returns a qualified advisory instead of claiming verified.
            with patch.object(apparmor, "_read_bounded_profile", side_effect=PermissionError("root-only")):
                unreadable_advisory = setup.linux_apparmor_userns_advisory(
                    platform="linux",
                    sysctl_path=sysctl,
                    profiles_dir=profiles_dir,
                    agy_bin=str(agy_path),
                )
            self.assertIsNotNone(unreadable_advisory)
            if unreadable_advisory is None:
                self.fail("expected qualified advisory for unreadable canonical profile")
            self.assertIn("not readable without root", unreadable_advisory)

            # Active profile matching resolved path suppresses the advisory unless disabled via disable/.
            (profiles_dir / "agy").write_text(
                f"abi <abi/4.0>,\nprofile agy {agy_path.resolve()} flags=(unconfined) {{\n  userns,\n}}\n",
                encoding="utf-8",
            )
            self.assertIsNone(
                setup.linux_apparmor_userns_advisory(
                    platform="linux",
                    sysctl_path=sysctl,
                    profiles_dir=profiles_dir,
                    agy_bin=str(agy_path),
                )
            )
            disable_dir = profiles_dir / "disable"
            disable_dir.mkdir()
            (disable_dir / "agy").symlink_to(profiles_dir / "agy")
            self.assertIsNotNone(
                setup.linux_apparmor_userns_advisory(
                    platform="linux",
                    sysctl_path=sysctl,
                    profiles_dir=profiles_dir,
                    agy_bin=str(agy_path),
                )
            )
            (disable_dir / "agy").unlink()

            # Backup filenames (e.g. .bak, ~) must not suppress the advisory.
            (profiles_dir / "agy").unlink()
            for backup_name in ("agy.bak", "agy~", "agy.dpkg-old"):
                backup_file = profiles_dir / backup_name
                backup_file.write_text(
                    f"abi <abi/4.0>,\nprofile agy {agy_path.resolve()} flags=(unconfined) {{\n  userns,\n}}\n",
                    encoding="utf-8",
                )
                self.assertIsNotNone(
                    setup.linux_apparmor_userns_advisory(
                        platform="linux",
                        sysctl_path=sysctl,
                        profiles_dir=profiles_dir,
                        agy_bin=str(agy_path),
                    )
                )
                backup_file.unlink()

            # Custom filename using @{HOME} or parent-dir wildcard also suppresses the advisory.
            wildcard_glob = str(agy_path.resolve().parents[3] / "*" / ".local/bin/agy")
            for pattern in ("@{HOME}/.local/bin/agy", wildcard_glob):
                (profiles_dir / "local.agy").write_text(
                    f"abi <abi/4.0>,\ninclude <tunables/global>\nprofile agy {pattern} flags=(unconfined) {{\n  userns,\n}}\n",
                    encoding="utf-8",
                )
                self.assertIsNone(
                    setup.linux_apparmor_userns_advisory(
                        platform="linux",
                        sysctl_path=sysctl,
                        profiles_dir=profiles_dir,
                        agy_bin=str(agy_path),
                    )
                )

            # show_status prints the advisory when present and keeps exit code 0.
            agents = _build_fixture_agents(root)
            plugin_dir = root / "plugin"
            setup.install_plugin(plugin_dir, agents)
            buf = io.StringIO()
            with patch.object(setup, "linux_apparmor_userns_advisory", return_value="Advisory: test userns"):
                with redirect_stdout(buf):
                    rc = setup.show_status(plugin_dir)
            self.assertEqual(rc, 0)
            self.assertIn("Advisory: test userns", buf.getvalue())

    def test_codex_skill_deduplication_preserves_user_manifest_and_personal_skills(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            agents = _build_fixture_agents(root)
            config_dir = root / "config"
            plugin_dir = config_dir / "plugins/aidevops"
            codex_skills = root / ".agents/skills"
            skills_json = config_dir / "skills.json"

            # Without Codex skills installed, skills.json is not created.
            setup.install_plugin(plugin_dir, agents, codex_skills_dir=codex_skills)
            self.assertFalse(skills_json.exists())

            # With Codex-managed skills and an unmarked personal skill, only Codex-managed skills are excluded.
            (codex_skills / "aidevops-full-loop").mkdir(parents=True)
            (codex_skills / "aidevops-full-loop/SKILL.md").write_text(
                "---\nname: aidevops-full-loop\ndescription: \"test\"\n---\n\n<!-- aidevops:codex:start -->\nBody\n<!-- aidevops:codex:end -->\n",
                encoding="utf-8",
            )
            (codex_skills / "aidevops-personal").mkdir(parents=True)
            (codex_skills / "aidevops-personal/SKILL.md").write_text(
                "---\nname: aidevops-personal\ndescription: \"personal\"\n---\n\nPersonal workflow.\n",
                encoding="utf-8",
            )

            # Create from scratch when no skills.json exists yet, then clean up when disabled.
            setup.install_plugin(plugin_dir, agents, codex_skills_dir=codex_skills)
            self.assertEqual(
                json.loads(skills_json.read_text(encoding="utf-8")),
                {"exclude": ["/.agents/skills/aidevops-full-loop"]},
            )
            with patch.dict(os.environ, {"AIDEVOPS_FEATURE_COMMANDS_ANTIGRAVITY": "no"}):
                setup.install_plugin(plugin_dir, agents, codex_skills_dir=codex_skills)
            self.assertFalse(skills_json.exists())

            # Preserve existing user entries, inherits, custom excludes, and personal skill excludes.
            user_manifest = {
                "entries": [{"path": "/team/skills"}],
                "exclude": ["noisy-skill", "/.agents/skills/aidevops-personal", "/.agents/skills/aidevops-stale"],
            }
            skills_json.write_text(json.dumps(user_manifest, indent=2) + "\n", encoding="utf-8")
            setup.install_plugin(plugin_dir, agents, codex_skills_dir=codex_skills)
            first_bytes = skills_json.read_bytes()
            setup.install_plugin(plugin_dir, agents, codex_skills_dir=codex_skills)
            self.assertEqual(skills_json.read_bytes(), first_bytes)

            merged = json.loads(first_bytes)
            self.assertEqual(merged["entries"], [{"path": "/team/skills"}])
            self.assertEqual(
                merged["exclude"],
                ["noisy-skill", "/.agents/skills/aidevops-personal", "/.agents/skills/aidevops-full-loop"],
            )

            # Removing Codex skill prunes only the managed exclude and keeps user data intact.
            shutil.rmtree(codex_skills / "aidevops-full-loop")
            setup.install_plugin(plugin_dir, agents, codex_skills_dir=codex_skills)
            pruned = json.loads(skills_json.read_text(encoding="utf-8"))
            self.assertEqual(pruned["exclude"], ["noisy-skill", "/.agents/skills/aidevops-personal"])

            # Malformed or symlinked skills.json is preserved without raising.
            skills_json.write_text("{invalid json", encoding="utf-8")
            setup.install_plugin(plugin_dir, agents, codex_skills_dir=codex_skills)
            self.assertEqual(skills_json.read_text(encoding="utf-8"), "{invalid json")

            target_file = root / "external-skills.json"
            target_file.write_text('{"exclude":["keep"]}\n', encoding="utf-8")
            skills_json.unlink()
            skills_json.symlink_to(target_file)
            setup.install_plugin(plugin_dir, agents, codex_skills_dir=codex_skills)
            self.assertEqual(target_file.read_text(encoding="utf-8"), '{"exclude":["keep"]}\n')


if __name__ == "__main__":
    unittest.main()
