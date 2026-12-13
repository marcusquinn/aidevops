#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Focused unit tests for the opt-in opencode2 one-shot login trigger (GH#42892)."""

import argparse
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess  # nosec B404 -- executes local helper script under test
import tempfile
import unittest
from unittest.mock import patch


BASH = shutil.which("bash") or "bash"
SCRIPTS_DIR = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "opencode_v2_reboot_trigger", SCRIPTS_DIR / "opencode_v2_reboot_trigger.py"
)
trigger_module = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(trigger_module)


class RebootTriggerTests(unittest.TestCase):
    def setUp(self):
        root = Path(
            os.environ.get(
                "AIDEVOPS_TEMP_DIR",
                Path.home() / ".aidevops/.agent-workspace/tmp",
            )
        )
        root.mkdir(parents=True, exist_ok=True)
        self.temporary = tempfile.TemporaryDirectory(dir=root)
        self.addCleanup(self.temporary.cleanup)
        self.home = Path(self.temporary.name)
        self.opencode2 = self.home / ".local/bin/opencode2"
        self.opencode2.parent.mkdir(parents=True, exist_ok=True)
        self.opencode2.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        self.opencode2.chmod(0o755)

    def test_macos_launchagent_enable_status_disable_roundtrip(self):
        trigger = trigger_module.RebootTrigger(self.home, "darwin")
        calls = []

        def fake_command(*args, check=True):
            calls.append(args)
            if args[:2] == ("launchctl", "print"):
                return argparse.Namespace(returncode=0, stdout="")
            return argparse.Namespace(returncode=0, stdout="")

        with patch.object(trigger_module, "command", side_effect=fake_command):
            enabled = trigger.enable()
            self.assertTrue(enabled["enabled"])
            self.assertTrue(enabled["installed"])
            self.assertTrue(enabled["managed"])
            self.assertEqual(enabled["label"], trigger_module.LABEL)
            self.assertTrue(trigger.definition.is_file())

            plist = plistlib.loads(trigger.definition.read_bytes())
            self.assertEqual(plist["Label"], "sh.aidevops.opencode2-boot-trigger")
            self.assertEqual(
                plist["ProgramArguments"], [str(self.opencode2), "service", "start"]
            )
            self.assertIs(plist["RunAtLoad"], True)
            self.assertIs(plist["KeepAlive"], False)
            self.assertEqual(plist["Umask"], 0o077)
            self.assertEqual(plist["AidevopsManaged"], trigger_module.SCHEMA)
            self.assertEqual(plist["EnvironmentVariables"]["HOME"], str(self.home))

            # Must not touch V1 opencode-service.json
            self.assertFalse(
                (self.home / ".config/aidevops/opencode-service.json").exists()
            )

            # Clean rollback on disable
            disabled = trigger.disable()
            self.assertFalse(disabled["enabled"])
            self.assertFalse(disabled["installed"])
            self.assertTrue(disabled["removed"])
            self.assertFalse(trigger.definition.exists())

            config = json.loads(trigger.config.read_text(encoding="utf-8"))
            self.assertFalse(config["enabled"])

        self.assertIn(("launchctl", "enable", trigger.target), calls)
        self.assertIn(("launchctl", "bootout", trigger.target), calls)
        self.assertIn(("launchctl", "disable", trigger.target), calls)

    def test_macos_enable_with_start_now_bootstraps_once(self):
        trigger = trigger_module.RebootTrigger(self.home, "darwin")
        calls = []

        def fake_command(*args, check=True):
            calls.append(args)
            if args[:2] == ("launchctl", "print"):
                return argparse.Namespace(returncode=1, stdout="")
            return argparse.Namespace(returncode=0, stdout="")

        with patch.object(trigger_module, "command", side_effect=fake_command):
            result = trigger.enable(start_now=True)

        self.assertTrue(result["enabled"])
        self.assertTrue(result["start_now"])
        self.assertIn(
            ("launchctl", "bootstrap", trigger.domain, str(trigger.definition)), calls
        )

    def test_linux_systemd_oneshot_roundtrip_and_killmode_process(self):
        trigger = trigger_module.RebootTrigger(self.home, "linux")
        calls = []
        unit_enabled = {"value": False}

        def fake_command(*args, check=True):
            calls.append(args)
            if args[:3] == ("systemctl", "--user", "show"):
                return argparse.Namespace(returncode=0, stdout="255")
            if args[:3] == ("systemctl", "--user", "enable"):
                unit_enabled["value"] = True
                return argparse.Namespace(returncode=0, stdout="")
            if args[:3] == ("systemctl", "--user", "disable"):
                unit_enabled["value"] = False
                return argparse.Namespace(returncode=0, stdout="")
            if args[:3] == ("systemctl", "--user", "is-enabled"):
                return argparse.Namespace(
                    returncode=0 if unit_enabled["value"] else 1,
                    stdout="enabled" if unit_enabled["value"] else "disabled",
                )
            return argparse.Namespace(returncode=0, stdout="")

        with patch.object(
            trigger_module.shutil, "which", return_value="/usr/bin/systemctl"
        ), patch.object(
            trigger_module.service_state.shutil, "which", return_value="/usr/bin/systemctl"
        ), patch.object(
            trigger_module, "command", side_effect=fake_command
        ), patch.object(
            trigger_module.service_state, "command", side_effect=fake_command
        ):
            enabled = trigger.enable()
            self.assertTrue(enabled["enabled"])
            self.assertEqual(enabled["label"], trigger_module.UNIT)

            unit_text = trigger.definition.read_text(encoding="utf-8")
            self.assertTrue(unit_text.startswith(f"# {trigger_module.SCHEMA}\n"))
            self.assertIn("Type=oneshot\n", unit_text)
            self.assertIn("RemainAfterExit=no\n", unit_text)
            self.assertIn("KillMode=process\n", unit_text)
            self.assertNotIn("Restart=", unit_text)
            self.assertIn(
                f'ExecStart="{self.opencode2}" service start\n', unit_text
            )
            self.assertIn("WantedBy=default.target\n", unit_text)

            disabled = trigger.disable()
            self.assertFalse(disabled["enabled"])
            self.assertFalse(disabled["installed"])
            self.assertTrue(disabled["removed"])
            self.assertFalse(trigger.definition.exists())

        self.assertIn(("systemctl", "--user", "daemon-reload"), calls)
        self.assertIn(("systemctl", "--user", "enable", trigger_module.UNIT), calls)
        self.assertIn(("systemctl", "--user", "disable", trigger_module.UNIT), calls)

    def test_dry_run_makes_no_filesystem_or_manager_changes(self):
        trigger = trigger_module.RebootTrigger(self.home, "darwin")
        with patch.object(trigger_module, "command") as command_mock:
            preview = trigger.enable(dry_run=True)
            self.assertTrue(preview["dry_run"])
            self.assertIn("sh.aidevops.opencode2-boot-trigger", preview["preview"])
            self.assertFalse(trigger.definition.exists())
            self.assertFalse(trigger.config.exists())
            command_mock.assert_not_called()

    def test_refuses_foreign_unit_symlink_and_worktree_binary(self):
        # Foreign plist refusal
        trigger = trigger_module.RebootTrigger(self.home, "darwin")
        trigger.definition.parent.mkdir(parents=True, exist_ok=True)
        trigger.definition.write_bytes(
            plistlib.dumps({"Label": trigger_module.LABEL, "RunAtLoad": True})
        )
        with self.assertRaisesRegex(RuntimeError, "not aidevops-managed"):
            trigger.enable(dry_run=True)
        with self.assertRaisesRegex(RuntimeError, "not aidevops-managed"):
            trigger.disable(dry_run=True)

        # Symlink refusal
        trigger.definition.unlink()
        outside = self.home / "outside.plist"
        outside.write_text("x", encoding="utf-8")
        trigger.definition.symlink_to(outside)
        with self.assertRaisesRegex(RuntimeError, "symlinked"):
            trigger.enable(dry_run=True)

        # Worktree binary refusal
        trigger.definition.unlink()
        wt_bin = self.home / "Git/_worktrees/repo/opencode2"
        wt_bin.parent.mkdir(parents=True, exist_ok=True)
        wt_bin.write_text("#!/usr/bin/env bash\n", encoding="utf-8")
        wt_bin.chmod(0o755)
        with self.assertRaisesRegex(RuntimeError, "worktree"):
            trigger.resolve_opencode2(str(wt_bin))

    def test_cli_dispatch_through_opencode_runtime_switch_helper(self):
        helper = SCRIPTS_DIR / "opencode-runtime-switch-helper.sh"
        env = {
            **os.environ,
            "HOME": str(self.home),
            "PATH": f"{self.opencode2.parent}:{os.environ.get('PATH', '/usr/bin:/bin')}",
        }
        status_proc = subprocess.run(  # nosec B603 -- fixed local helper script and synthetic HOME/PATH
            [BASH, str(helper), "reboot-trigger", "status", "--json"],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(status_proc.returncode, 0, status_proc.stderr)
        status_data = json.loads(status_proc.stdout)
        self.assertFalse(status_data["enabled"])
        self.assertEqual(status_data["mode"], "one-shot-login-trigger")

        dry_proc = subprocess.run(  # nosec B603 -- fixed local helper script and synthetic HOME/PATH
            [BASH, str(helper), "reboot-trigger", "enable", "--dry-run", "--json"],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(dry_proc.returncode, 0, dry_proc.stderr)
        dry_data = json.loads(dry_proc.stdout)
        self.assertTrue(dry_data["dry_run"])
        self.assertEqual(dry_data["opencode2"], str(self.opencode2))


if __name__ == "__main__":
    unittest.main()
