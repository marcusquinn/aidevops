#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Unit tests for isolated OpenCode V2 display preference migration (GH#43490)."""

from __future__ import annotations

import io
import json
import os
from pathlib import Path
import shutil
import subprocess  # nosec B404 -- fixed local helper script in test suite
import sys
import tempfile
import unittest
from unittest import mock

SCRIPTS_DIR = Path(__file__).resolve().parent.parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import opencode_v2_display_migrate as display_migrate  # noqa: E402


class TestOpenCodeV2DisplayMigrate(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name).resolve()
        self.v1_dir = self.root / "v1-config"
        self.v1_dir.mkdir(parents=True)
        self.v2_cli = self.root / "v2-config" / "cli.json"

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _write_v1(self, filename: str, payload: dict) -> Path:
        path = self.v1_dir / filename
        path.write_text(json.dumps(payload, indent=2), encoding="utf-8")
        return path

    def test_dry_run_makes_no_writes_and_reports_target_and_hint(self) -> None:
        self._write_v1("tui.json", {
            "theme": "tokyonight",
            "diff_style": "split",
            "plugin": ["some-v1-plugin"],
            "plugin_enabled": {"aidevops-tui": True},
            "provider": {"openai": {"apiKey": "secret-should-never-copy"}},
            "server": {"port": 4096},
        })
        buf = io.StringIO()
        with mock.patch("sys.stdout", buf):
            rc = display_migrate.main([
                "--v1-config-dir", str(self.v1_dir),
                "--v2-cli-config", str(self.v2_cli),
                "--tabby",
                "migrate", "--dry-run",
            ])
        output = buf.getvalue()
        self.assertEqual(rc, 0)
        self.assertFalse(self.v2_cli.exists())
        self.assertIn(str(self.v2_cli), output)
        self.assertIn('theme.name = "tokyonight"', output)
        self.assertIn('diffs.view = "split"', output)
        self.assertIn('tabs.mode = "off"', output)
        self.assertIn("runtime.opencode.specialist_visibility show", output)
        self.assertNotIn("secret-should-never-copy", output)
        self.assertNotIn("some-v1-plugin", output)

    def test_apply_in_tabby_copies_only_allowlisted_display_keys(self) -> None:
        self._write_v1("tui.json", {
            "theme": "tokyonight",
            "diff_style": "stacked",
            "plugin": ["v1-only"],
            "permissions": "allow-all",
            "credentials": {"profile": "excluded"},
            "session": {"thinking": "show", "permissions": "autoaccept"},
        })
        rc = display_migrate.main([
            "--v1-config-dir", str(self.v1_dir),
            "--v2-cli-config", str(self.v2_cli),
            "--tabby",
            "migrate", "--yes",
        ])
        self.assertEqual(rc, 0)
        data = json.loads(self.v2_cli.read_text(encoding="utf-8"))
        self.assertEqual(data["theme"], {"name": "tokyonight"})
        self.assertEqual(data["diffs"], {"view": "stacked"})
        self.assertEqual(data["tabs"], {"mode": "off"})
        self.assertEqual(data["session"], {"thinking": "show"})
        for forbidden in ("plugin", "plugins", "permissions", "credentials", "provider", "server"):
            self.assertNotIn(forbidden, data)
        self.assertNotIn("permissions", data["session"])

    def test_apply_non_tabby_omits_tabs_mode_off(self) -> None:
        self._write_v1("tui.json", {"theme": "tokyonight"})
        rc = display_migrate.main([
            "--v1-config-dir", str(self.v1_dir),
            "--v2-cli-config", str(self.v2_cli),
            "--no-tabby",
            "migrate", "--yes",
        ])
        self.assertEqual(rc, 0)
        data = json.loads(self.v2_cli.read_text(encoding="utf-8"))
        self.assertEqual(data["theme"], {"name": "tokyonight"})
        self.assertNotIn("tabs", data)

    def test_apply_twice_preserves_existing_v2_choices(self) -> None:
        self._write_v1("tui.json", {"theme": "tokyonight", "diff_style": "split"})
        self.assertEqual(display_migrate.main([
            "--v1-config-dir", str(self.v1_dir),
            "--v2-cli-config", str(self.v2_cli),
            "--tabby",
            "migrate", "--yes",
        ]), 0)
        # User customizes V2 cli.json after first run.
        customized = json.loads(self.v2_cli.read_text(encoding="utf-8"))
        customized["theme"]["name"] = "gruvbox"
        customized["tabs"]["mode"] = "auto"
        self.v2_cli.write_text(json.dumps(customized, indent=2), encoding="utf-8")

        self.assertEqual(display_migrate.main([
            "--v1-config-dir", str(self.v1_dir),
            "--v2-cli-config", str(self.v2_cli),
            "--tabby",
            "migrate", "--yes",
        ]), 0)
        after = json.loads(self.v2_cli.read_text(encoding="utf-8"))
        self.assertEqual(after["theme"]["name"], "gruvbox")
        self.assertEqual(after["tabs"]["mode"], "auto")

    def test_declining_confirmation_leaves_both_configs_unchanged(self) -> None:
        v1_path = self._write_v1("tui.json", {"theme": "tokyonight"})
        v1_before = v1_path.read_text(encoding="utf-8")
        with mock.patch("sys.stdin.isatty", return_value=True), mock.patch("builtins.input", return_value="n"):
            rc = display_migrate.main([
                "--v1-config-dir", str(self.v1_dir),
                "--v2-cli-config", str(self.v2_cli),
                "--tabby",
                "migrate",
            ])
        self.assertEqual(rc, 0)
        self.assertFalse(self.v2_cli.exists())
        self.assertEqual(v1_path.read_text(encoding="utf-8"), v1_before)

    def test_symlink_v2_cli_config_refused(self) -> None:
        self._write_v1("tui.json", {"theme": "tokyonight"})
        target = self.root / "real-cli.json"
        target.write_text("{}", encoding="utf-8")
        self.v2_cli.parent.mkdir(parents=True, exist_ok=True)
        self.v2_cli.symlink_to(target)
        rc = display_migrate.main([
            "--v1-config-dir", str(self.v1_dir),
            "--v2-cli-config", str(self.v2_cli),
            "--no-tabby",
            "migrate", "--yes",
        ])
        self.assertEqual(rc, 1)
        self.assertEqual(target.read_text(encoding="utf-8"), "{}")

    def test_shell_wrapper_migrate_display_dry_run(self) -> None:
        self._write_v1("tui.json", {"theme": "tokyonight"})
        wrapper = SCRIPTS_DIR / "opencode-runtime-switch-helper.sh"
        bash_bin = shutil.which("bash") or "/bin/bash"
        env = {**os.environ, "TERM_PROGRAM": "Tabby"}
        res = subprocess.run(  # nosec B603 -- fixed local helper and test fixtures
            [
                bash_bin, str(wrapper), "migrate-display", "--dry-run",
                "--v1-config-dir", str(self.v1_dir),
                "--v2-cli-config", str(self.v2_cli),
            ],
            capture_output=True, text=True, check=False, env=env,
        )
        self.assertEqual(res.returncode, 0, msg=res.stderr)
        self.assertIn('theme.name = "tokyonight"', res.stdout)
        self.assertIn('tabs.mode = "off"', res.stdout)
        self.assertFalse(self.v2_cli.exists())


if __name__ == "__main__":
    unittest.main()
