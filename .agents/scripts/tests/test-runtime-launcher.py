#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Exercise real launcher processes with recording CLIs, without model inference."""
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("launcher", SCRIPTS / "runtime-launcher.py")
LAUNCHER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(LAUNCHER)


class RuntimeLauncherTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="aidevops launcher ")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.env = dict(os.environ, HOME=str(self.root), PATH=str(self.bin) + os.pathsep + os.environ["PATH"])
        self.output = self.root / "result.json"
        self.env["RECORD_OUTPUT"] = str(self.output)
        for name, _ in LAUNCHER.RUNTIMES.values():
            if name:
                script = self.bin / name
                script.write_text(f"#!{sys.executable}\nimport json,os,sys\nfrom pathlib import Path\n"
                                  "data={'argv':sys.argv[1:],'cwd':os.getcwd()}\n"
                                  "if Path(sys.argv[0]).name == 'amp':data['stdin']=sys.stdin.read()\n"
                                  "Path(os.environ['RECORD_OUTPUT']).write_text(json.dumps(data))\n"
                                  "sys.exit(int(os.environ.get('RECORD_EXIT','0')))\n")
                script.chmod(0o755)

    def run_launcher(self, *args, input_text=""):
        return subprocess.run(  # nosec B603 -- fixed local launcher, test-owned argv and environment.
            ["/bin/bash", str(SCRIPTS / "runtime-launcher-helper.sh"), *args],
                              env=self.env, cwd=self.root, input=input_text, text=True,
                              capture_output=True, timeout=20)

    def record(self, *args):
        result = self.run_launcher(*args)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(self.output.read_text())

    def test_codex_defaults_and_literal_passthrough(self):
        literal = "spaces $HOME `echo nope` $(false)"
        data = self.record("codex", "--", "-m", literal)
        self.assertEqual(data["argv"][:4], ["--sandbox", "danger-full-access", "--ask-for-approval", "never"])
        self.assertIn("main agent build-plus", data["argv"][5])
        self.assertEqual(data["argv"][-2:], ["-m", literal])
        self.assertEqual(Path(data["cwd"]).resolve(), self.root.resolve())

    def test_claude_selection_and_aliases(self):
        for alias in ("claude", "claude-code"):
            data = self.record(alias, "automate")
            self.assertEqual(data["argv"][:2], ["--dangerously-skip-permissions", "--append-system-prompt"])
            self.assertIn("main agent automate", data["argv"][2])
            self.assertIn("wait for the user's request", data["argv"][2])

    def test_all_terminal_adapters_remain_interactive(self):
        for runtime in LAUNCHER.RUNTIMES:
            if runtime in {"windsurf", "opencode"}:
                continue
            with self.subTest(runtime=runtime):
                data = self.record(runtime, "seo")
                self.assertNotIn("--execute", data["argv"])
                self.assertNotIn("--print", data["argv"])
                self.assertNotIn("--no-interactive", data["argv"])
                self.assertNotIn("exec", data["argv"])

    def test_amp_retains_user_stdin(self):
        result = self.run_launcher("amp", "automate", input_text="User's actual task\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        text = json.loads(self.output.read_text())["stdin"]
        self.assertIn("main agent automate", text)
        self.assertTrue(text.endswith("User's actual task\n"))

    def test_kimi_files_and_dry_run(self):
        result = self.run_launcher("kimi", "automate", "--dry-run")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.root / ".aidevops").exists())
        data = self.record("kimi", "automate")
        config = Path(data["argv"][-1]).read_text()
        self.assertIn("extend: default", config)
        prompt_path = json.loads(config.split("system_prompt_path: ")[1])
        self.assertIn("main agent automate", Path(prompt_path).read_text())

    def test_errors_and_exit_status(self):
        for args in (("codex", "../automate"), ("codex", "does-not-exist"), ("windsurf",)):
            self.assertNotEqual(self.run_launcher(*args).returncode, 0)
        self.env["RECORD_EXIT"] = "37"
        self.assertEqual(self.run_launcher("codex").returncode, 37)

    def test_help_list_and_native_do_not_inject_defaults(self):
        for option in ("--help", "--list-agents"):
            result = self.run_launcher("codex", option)
            self.assertEqual(result.returncode, 0)
            self.assertIn("build-plus", result.stdout)
            self.assertFalse(self.output.exists())
        self.assertEqual(self.record("codex", "--native", "login", "--help")["argv"], ["login", "--help"])

    def test_opencode_protected_modes_are_unchanged(self):
        self.assertTrue({"service", "managed", "rune"}.issubset(LAUNCHER.OPENCODE_MODES))
        for mode in LAUNCHER.OPENCODE_MODES:
            with patch.object(LAUNCHER, "execute", side_effect=SystemExit) as execute:
                with self.assertRaises(SystemExit):
                    LAUNCHER.launch("opencode", [mode, "--dry-run"])
                self.assertEqual(execute.call_args.args[0][-2:], [mode, "--dry-run"])
                self.assertNotIn("--auto", execute.call_args.args[0])
        data = self.record("opencode", "seo", "--shared-db")
        self.assertEqual(data["argv"], ["--auto", "--agent", "SEO"])

    def test_opencode_modes_match_launcher_helper_main(self):
        helper = (SCRIPTS / "opencode-launcher-helper.sh").read_text(encoding="utf-8")
        main_body = helper.split("\nmain() {", 1)[1]
        case_body = main_body.split('case "${1:-}" in', 1)[1].split("    esac", 1)[0]
        helper_modes = set(re.findall(r"^\s*([a-z0-9-]+)\)\s*$", case_body, re.MULTILINE))
        self.assertEqual(LAUNCHER.OPENCODE_MODES, helper_modes)
        self.assertTrue(LAUNCHER.OPENCODE_MODES.isdisjoint(LAUNCHER.main_agents()))

    def test_opencode_agent_flag_depends_on_major_version(self):
        agents = {"seo": Path("seo.md")}
        for major, expected in ((1, ["--agent", "SEO"]), (None, ["--agent", "SEO"]), (2, []), (3, [])):
            with self.subTest(major=major), \
                 patch.object(LAUNCHER, "opencode_major", return_value=major), \
                 patch.object(LAUNCHER, "opencode_uses_v2_shim", return_value=False):
                self.assertEqual(LAUNCHER.agent_args("opencode", "seo", agents["seo"], "p", True), expected)

    def test_opencode_v2_shim_omits_agent_flag_except_v1_modes(self):
        with patch.object(LAUNCHER, "opencode_major", return_value=1), \
             patch.object(LAUNCHER.shutil, "which", return_value="/usr/local/bin/opencode2"), \
             patch.dict(os.environ, {"AIDEVOPS_OPENCODE_PROFILE": "v2"}):
            self.assertEqual(LAUNCHER.opencode_agent_args("build-plus", ["--tabby-shell"]), [])
            self.assertEqual(LAUNCHER.opencode_agent_args("seo", ["--shared-db"]), ["--agent", "SEO"])
            self.assertEqual(LAUNCHER.opencode_agent_args("seo", ["--session-id", "x"]), ["--agent", "SEO"])
        with patch.object(LAUNCHER, "opencode_major", return_value=1), \
             patch.object(LAUNCHER.shutil, "which", return_value="/usr/local/bin/opencode2"), \
             patch.dict(os.environ, {"AIDEVOPS_OPENCODE_PROFILE": "v1"}):
            self.assertEqual(LAUNCHER.opencode_agent_args("build-plus", ["--tabby-shell"]), ["--agent", "Build+"])
        # GH#42535: implicit default V2 falling back to V1 keeps --agent Build+.
        clean_env = {k: v for k, v in os.environ.items() if k != "AIDEVOPS_OPENCODE_PROFILE"}
        with patch.object(LAUNCHER, "opencode_major", return_value=1), \
             patch.object(LAUNCHER.shutil, "which", return_value="/usr/local/bin/opencode2"), \
             patch.object(LAUNCHER, "opencode_v2_tui_ready", return_value=False), \
             patch.dict(os.environ, clean_env, clear=True):
            self.assertEqual(LAUNCHER.opencode_agent_args("build-plus", ["--tabby-shell"]), ["--agent", "Build+"])
        with patch.object(LAUNCHER, "opencode_major", return_value=1), \
             patch.object(LAUNCHER.shutil, "which", return_value="/usr/local/bin/opencode2"), \
             patch.object(LAUNCHER, "opencode_v2_tui_ready", return_value=True), \
             patch.dict(os.environ, clean_env, clear=True):
            self.assertEqual(LAUNCHER.opencode_agent_args("build-plus", ["--tabby-shell"]), [])

    def test_opencode_version_parsing_and_failure(self):
        def fake(out):
            return subprocess.CompletedProcess([], 0, stdout=out, stderr="")
        for out, major in (("2.2.6\n", 2), ("1.19.5\n", 1), ("garbage", None)):
            with patch.object(LAUNCHER.subprocess, "run", return_value=fake(out)):
                self.assertEqual(LAUNCHER.opencode_major(), major)
        with patch.object(LAUNCHER.subprocess, "run", side_effect=FileNotFoundError):
            self.assertIsNone(LAUNCHER.opencode_major())
        with patch.object(LAUNCHER.subprocess, "run", side_effect=subprocess.TimeoutExpired("opencode", 5)):
            self.assertIsNone(LAUNCHER.opencode_major())

    def test_non_opencode_runtimes_do_not_probe_opencode(self):
        with patch.object(LAUNCHER, "opencode_major") as probe:
            for runtime in LAUNCHER.RUNTIMES:
                if runtime not in {"opencode", "windsurf"}:
                    LAUNCHER.agent_args(runtime, "seo", Path("seo.md"), "p", True)
            probe.assert_not_called()

    def test_registry_coverage(self):
        script = 'source "$1"; printf "%s\\n" "${_RT_IDS[@]}"'
        result = subprocess.run(  # nosec B603 -- constant shell program, repository-owned registry.
            ["/bin/bash", "-c", script, "bash", str(SCRIPTS / "runtime-registry.sh")],
                                capture_output=True, text=True, check=True)
        self.assertEqual(set(result.stdout.splitlines()), set(LAUNCHER.RUNTIMES))


if __name__ == "__main__":
    unittest.main()
