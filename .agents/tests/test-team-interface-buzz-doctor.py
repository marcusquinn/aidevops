#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Unit tests for aidevops buzz doctor (GH#42095)."""

from __future__ import annotations

import json
import os
from pathlib import Path
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
import unittest


REPO_ROOT = Path(__file__).resolve().parent.parent.parent
DOCTOR = REPO_ROOT / ".agents" / "scripts" / "team-interface-buzz-doctor.py"


class BuzzDoctorTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.home = self.root / "home"
        self.home.mkdir(mode=0o700)
        self.agents_bundle = self.root / "runtime-bundles" / "bundle-new" / "agents"
        (self.agents_bundle / "plugins" / "buzz-aidevops").mkdir(parents=True)
        (self.agents_bundle / "plugins" / "buzz-aidevops" / "plugin.js").write_text(
            'const PLUGIN_VERSION = "1.3.5";\n', encoding="utf-8"
        )
        self.agents_link = self.home / ".aidevops" / "agents"
        self.agents_link.parent.mkdir(parents=True, exist_ok=True)
        self.agents_link.symlink_to(self.agents_bundle)
        self.deployed_plugin_dir = self.home / ".aidevops" / "plugins" / "buzz-aidevops"
        self.deployed_plugin_dir.mkdir(parents=True)
        (self.deployed_plugin_dir / "plugin.js").write_text(
            'const PLUGIN_VERSION = "1.3.5";\n', encoding="utf-8"
        )
        self.work_dir = self.home / ".aidevops" / ".agent-workspace" / "work"
        self.work_dir.mkdir(parents=True)
        self.state_file = self.root / "doctor-state.json"
        self.wt_helper = self.root / "mock-worktree.sh"
        self.wt_marker = self.root / "maintain-called"
        self.proc_fixture = self.root / "processes.json"
        self.proc_fixture.write_text("[]\n", encoding="utf-8")
        self._write_mock_worktree_helper(unlocked=False)

    def _write_mock_worktree_helper(self, unlocked: bool) -> None:
        wt_path = self.root / "wt-live"
        wt_path.mkdir(exist_ok=True)
        script = f"""#!/usr/bin/env bash
set -euo pipefail
if [[ "${{1:-}}" == "maintain" ]]; then
  touch "{self.wt_marker}"
  exit 0
fi
if [[ -f "{self.wt_marker}" || "{str(unlocked).lower()}" == "false" ]]; then
  printf 'Buzz agent worktree base: {self.root}\\n'
  printf 'ok        {wt_path} [buzz/test/build-plus] locked ahead=0 behind=0\\n'
  printf 'Summary: total=1 attention=0 relocked=0 migrated=0\\n'
  exit 0
fi
printf 'Buzz agent worktree base: {self.root}\\n'
printf 'attention {wt_path} [buzz/test/build-plus] unlocked | ahead=0 behind=0\\n'
printf 'Summary: total=1 attention=1 relocked=0 migrated=0\\n'
exit 1
"""
        self.wt_helper.write_text(script, encoding="utf-8")
        self.wt_helper.chmod(0o700)

    def _run(self, *args: str) -> tuple[int, str, str]:
        env = {
            **os.environ,
            "HOME": str(self.home),
            "AIDEVOPS_BUZZ_AGENTS_DIR": str(self.agents_link),
            "AIDEVOPS_BUZZ_PLUGIN_DIR": str(self.deployed_plugin_dir),
            "AIDEVOPS_WORK_DIR": str(self.work_dir),
            "AIDEVOPS_LIFECYCLE_STATE_DIR": str(self.root / "no-registry"),
            "AIDEVOPS_BUZZ_DOCTOR_STATE": str(self.state_file),
            "AIDEVOPS_BUZZ_DOCTOR_PROCESS_FIXTURE": str(self.proc_fixture),
            "AIDEVOPS_BUZZ_WORKTREE_HELPER": str(self.wt_helper),
        }
        proc = subprocess.run(  # nosec B603 -- fixed python interpreter and test target
            [sys.executable, str(DOCTOR), *args],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        return proc.returncode, proc.stdout, proc.stderr

    def test_healthy_environment_reports_ok(self) -> None:
        rc, out, err = self._run("--json")
        self.assertEqual(rc, 0, err)
        data = json.loads(out)
        self.assertTrue(data["ok"])
        self.assertEqual(data["findings"], [])
        self.assertEqual(stat.S_IMODE(self.state_file.stat().st_mode), 0o600)

        rc_sum, out_sum, _ = self._run("--summary")
        self.assertEqual(rc_sum, 0)
        self.assertEqual(out_sum.strip(), "Buzz health: ok")

    def test_detects_unlocked_worktree_dead_cwd_stale_bundle_drift_and_telemetry(self) -> None:
        self._write_mock_worktree_helper(unlocked=True)
        (self.deployed_plugin_dir / "plugin.js").write_text(
            'const PLUGIN_VERSION = "1.3.3";\n', encoding="utf-8"
        )
        live_cwd = self.root / "wt-live"
        missing_cwd = self.root / "wt-deleted"
        self.proc_fixture.write_text(
            json.dumps(
                [
                    {
                        "pid": 44444,
                        "uid": os.getuid(),
                        "command": f"node {self.root}/runtime-bundles/bundle-old/agents/scripts/team-interface-acp-cwd-proxy.mjs --cwd {missing_cwd} --no-publish -- opencode",
                    },
                    {
                        "pid": 44445,
                        "uid": os.getuid(),
                        "command": f"node {self.root}/runtime-bundles/bundle-new/agents/scripts/team-interface-acp-cwd-proxy.mjs --cwd {live_cwd} --no-publish -- opencode",
                    },
                ]
            ),
            encoding="utf-8",
        )
        shard_db = self.work_dir / "opencode-interactive" / "buzz-host-build-plugin" / "opencode" / "opencode.db"
        shard_db.parent.mkdir(parents=True)
        conn = sqlite3.connect(str(shard_db))
        conn.execute("CREATE TABLE part (time_created INTEGER, data TEXT)")
        now_ms = int(time.time() * 1000)
        for i in range(6):
            state = (
                {"status": "error", "error": "BLOCKED by shared command policy (forbid, command.parse-error): bad"}
                if i < 4
                else {"status": "completed"}
            )
            conn.execute(
                "INSERT INTO part (time_created, data) VALUES (?, ?)",
                (now_ms, json.dumps({"type": "tool", "state": state})),
            )
        conn.commit()
        conn.close()

        rc, out, err = self._run("--json")
        self.assertEqual(rc, 1, err)
        data = json.loads(out)
        self.assertFalse(data["ok"])
        self.assertFalse(data["alert_deduplicated"])
        categories = {item["category"] for item in data["findings"]}
        self.assertEqual(categories, {"worktrees", "processes", "plugin", "telemetry"})
        self.assertEqual(data["telemetry"]["policy_blocks"], 4)

        # Second identical run marks alert_deduplicated=True.
        rc2, out2, _ = self._run("--json")
        self.assertEqual(rc2, 1)
        self.assertTrue(json.loads(out2)["alert_deduplicated"])

        # --fix relocks unlocked worktree and records SIGTERM repair for dead/stale process.
        rc_fix, out_fix, err_fix = self._run("--fix", "--json")
        self.assertEqual(rc_fix, 1, err_fix)
        fixed = json.loads(out_fix)
        self.assertTrue(self.wt_marker.exists())
        self.assertTrue(any("relocked" in line for line in fixed["repairs"]))
        self.assertTrue(any("44444" in line for line in fixed["repairs"]))
        self.assertFalse(any("44445" in line for line in fixed["repairs"]))
        # Worktree finding is gone after relock.
        self.assertNotIn("worktrees", {item["category"] for item in fixed["findings"]})

        rc_sum, out_sum, _ = self._run("--summary")
        self.assertEqual(rc_sum, 0)
        self.assertIn("Buzz health:", out_sum)
        self.assertNotIn("record(s)", out_sum)

    def test_warns_on_builtin_buzz_acp_opencode_and_stays_clean_for_aidevops_path(self) -> None:
        live_cwd = self.root / "wt-live"
        # Normal aidevops path (proxy + child opencode acp) + unrelated terminal opencode acp stays clean.
        self.proc_fixture.write_text(
            json.dumps(
                [
                    {
                        "pid": 50000,
                        "ppid": 1,
                        "uid": os.getuid(),
                        "command": "/Applications/Buzz.app/Contents/MacOS/Buzz",
                    },
                    {
                        "pid": 50001,
                        "ppid": 50000,
                        "uid": os.getuid(),
                        "command": f"node {self.root}/runtime-bundles/bundle-new/agents/scripts/team-interface-acp-cwd-proxy.mjs --cwd {live_cwd} --no-publish -- opencode",
                    },
                    {
                        "pid": 50002,
                        "ppid": 50001,
                        "uid": os.getuid(),
                        "command": f"opencode acp --cwd {live_cwd}",
                    },
                    {
                        "pid": 50003,
                        "ppid": 99999,
                        "uid": os.getuid(),
                        "parent_command": "/bin/zsh",
                        "command": "opencode acp",
                    },
                ]
            ),
            encoding="utf-8",
        )
        rc_clean, out_clean, err_clean = self._run("--json")
        self.assertEqual(rc_clean, 0, err_clean)
        self.assertTrue(json.loads(out_clean)["ok"])

        # Buzz-launched raw opencode acp outside the aidevops proxy produces one report-only warning.
        self.proc_fixture.write_text(
            json.dumps(
                [
                    {
                        "pid": 50000,
                        "ppid": 1,
                        "uid": os.getuid(),
                        "command": "/Applications/Buzz.app/Contents/MacOS/Buzz",
                    },
                    {
                        "pid": 50010,
                        "ppid": 50000,
                        "uid": os.getuid(),
                        "agent": "ops-agent",
                        "command": f"opencode acp --cwd {live_cwd}",
                    },
                    {
                        "pid": 50012,
                        "ppid": 50000,
                        "uid": os.getuid(),
                        "agent": "ops-v2-agent",
                        "command": f"{self.root}/bin/opencode2 acp",
                    },
                    {
                        "pid": 50011,
                        "ppid": 50000,
                        "uid": os.getuid(),
                        "command": f"node {self.root}/runtime-bundles/bundle-new/agents/scripts/team-interface-acp-cwd-proxy.mjs --cwd {live_cwd} --no-publish -- opencode",
                    },
                ]
            ),
            encoding="utf-8",
        )
        rc_warn, out_warn, err_warn = self._run("--json")
        self.assertEqual(rc_warn, 1, err_warn)
        warn_data = json.loads(out_warn)
        self.assertEqual(len(warn_data["findings"]), 2)
        finding = warn_data["findings"][0]
        self.assertEqual(finding["category"], "processes")
        self.assertEqual(finding["severity"], "warning")
        self.assertFalse(finding["repairable"])
        self.assertIn("buzz.acp", finding["summary"])
        self.assertIn("ops-agent", finding["summary"])
        self.assertIn("ops-v2-agent", warn_data["findings"][1]["summary"])

        # --fix must NOT kill the built-in buzz.acp process.
        rc_fix, out_fix, err_fix = self._run("--fix", "--json")
        self.assertEqual(rc_fix, 1, err_fix)
        fixed = json.loads(out_fix)
        self.assertEqual(fixed["repairs"], [])

    def test_plugin_manifest_holds_min_buzz_version(self) -> None:
        manifest_path = REPO_ROOT / ".agents" / "plugins" / "buzz-aidevops" / "manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertNotIn("minBuzzVersion", manifest)

    def _setup_v2_runtime(
        self, default_model: str, pins: dict[str, str] | None = None
    ) -> Path:
        v2_root = self.home / ".aidevops" / "runtimes" / "opencode-v2"
        v2_cfg_dir = v2_root / "config" / "opencode"
        v2_db = v2_root / "data" / "opencode" / "opencode.db"
        v2_cfg_dir.mkdir(parents=True, exist_ok=True)
        v2_db.parent.mkdir(parents=True, exist_ok=True)
        (v2_cfg_dir / "opencode.json").write_text(
            json.dumps({"default_agent": "Build+", "model": default_model}),
            encoding="utf-8",
        )
        if pins is not None:
            pins_file = self.home / ".config" / "aidevops" / "buzz-model-pins.json"
            pins_file.parent.mkdir(parents=True, exist_ok=True)
            pins_file.write_text(
                json.dumps({"version": 1, "pins": pins}),
                encoding="utf-8",
            )
        return v2_db

    def _seed_v2_drift_db(self, v2_db: Path, sentinel: str) -> None:
        live_wt = self.root / "wt-live"
        unrelated_dir = self.root / "other-project"
        unrelated_dir.mkdir(exist_ok=True)
        now_ms = int(time.time() * 1000)
        conn = sqlite3.connect(str(v2_db))
        conn.execute("CREATE TABLE session_v2 (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, tokens_input INTEGER)")
        conn.execute("CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, time_created INTEGER, data TEXT)")
        conn.executemany(
            "INSERT INTO session_v2 (id, parent_id, directory, tokens_input) VALUES (?, ?, ?, ?)",
            [
                ("ses_buzz_root", None, str(live_wt), 1000),
                ("ses_buzz_child", "ses_buzz_root", str(live_wt), 200),
                ("ses_tui_other", None, str(unrelated_dir), 99999),
            ],
        )
        root_tools = [
            {"type": "text", "text": sentinel},
            {"type": "tool", "name": "bash", "state": {"status": "error", "error": "BLOCKED by policy: bad"}},
            {"type": "tool", "name": "bash", "state": {"status": "error", "error": "BLOCKED by policy: bad2"}},
            {"type": "tool", "name": "bash", "state": {"status": "error", "error": "BLOCKED by policy: bad3"}},
            {"type": "tool", "name": "read", "state": {"status": "completed", "output": sentinel}},
        ]
        rows = [
            (
                "msg_root_1",
                "ses_buzz_root",
                "assistant",
                now_ms,
                json.dumps(
                    {
                        "agent": "Build+",
                        "model": {"providerID": "anthropic", "id": "claude-opus-4-7", "variant": "high"},
                        "tokens": {"input": 4200, "cache": {"read": 800, "write": 100}},
                        "content": root_tools,
                    }
                ),
            ),
            (
                "msg_child_1",
                "ses_buzz_child",
                "assistant",
                now_ms,
                json.dumps(
                    {
                        "agent": "research-only",
                        "model": {"providerID": "anthropic", "id": "claude-haiku-4-5"},
                        "tokens": {"input": 500},
                        "content": [{"type": "tool", "name": "read", "state": {"status": "completed"}}],
                    }
                ),
            ),
            (
                "msg_other_1",
                "ses_tui_other",
                "assistant",
                now_ms,
                json.dumps(
                    {
                        "agent": "Build+",
                        "model": {"providerID": "xai", "id": "grok"},
                        "content": [{"type": "tool", "name": "bash", "state": {"status": "error", "error": "BLOCKED: ignore"}}],
                    }
                ),
            ),
        ]
        for idx in range(3):
            rows.append(
                (
                    f"msg_sys_{idx}",
                    "ses_buzz_root",
                    "system",
                    now_ms,
                    json.dumps(
                        {
                            "description": "Instructions updated: core/instructions",
                            "metadata": {"notice": "instructions"},
                            "text": f"Instructions updated {sentinel}",
                        }
                    ),
                )
            )
        conn.executemany(
            "INSERT INTO session_message (id, session_id, type, time_created, data) VALUES (?, ?, ?, ?, ?)",
            rows,
        )
        conn.commit()
        conn.close()

    def test_scans_shared_v2_db_telemetry_route_drift_and_instruction_reloads(self) -> None:
        v2_db = self._setup_v2_runtime("openai/gpt-5.4", {"build-plus-test": "openai/gpt-5.4"})
        sentinel = "PRIVATE_CONVERSATION_BODY_MUST_NOT_APPEAR"
        self._seed_v2_drift_db(v2_db, sentinel)

        rc, out, err = self._run("--json")
        self.assertEqual(rc, 1, err)
        self.assertNotIn(sentinel, out)
        data = json.loads(out)
        telemetry = data["telemetry"]
        self.assertTrue(telemetry["v2_db_scanned"])
        self.assertEqual(telemetry["v2_sessions_scanned"], 2)
        self.assertEqual(telemetry["v2_assistant_turns"], 2)
        self.assertEqual(telemetry["v2_instruction_reloads"], 3)
        self.assertEqual(telemetry["v2_input_tokens"], 5600)
        self.assertEqual(telemetry["tool_calls"], 5)
        self.assertEqual(telemetry["tool_errors"], 3)
        self.assertEqual(telemetry["policy_blocks"], 3)
        member = telemetry["v2_members"]["build-plus-test"]
        self.assertEqual(member["observed_models"], ["anthropic/claude-opus-4-7"])
        self.assertEqual(member["expected_model"], "openai/gpt-5.4")
        summaries = [item["summary"] for item in data["findings"] if item["category"] == "telemetry"]
        self.assertTrue(any("policy-blocked" in s for s in summaries), summaries)
        self.assertTrue(any("unexpected route" in s and "anthropic/claude-opus-4-7" in s for s in summaries), summaries)
        self.assertTrue(any("3 instruction reloads" in s for s in summaries), summaries)

    def test_v2_db_healthy_when_root_matches_member_pin(self) -> None:
        v2_db = self._setup_v2_runtime("anthropic/claude-opus-4-7", {"build-plus-test": "openai/gpt-5.4"})
        now_ms = int(time.time() * 1000)
        conn = sqlite3.connect(str(v2_db))
        conn.execute("CREATE TABLE session_v2 (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT)")
        conn.execute("CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, time_created INTEGER, data TEXT)")
        conn.execute("INSERT INTO session_v2 VALUES (?, ?, ?)", ("ses_pin_ok", "", str(self.root / "wt-live")))
        conn.executemany(
            "INSERT INTO session_message VALUES (?, ?, ?, ?, ?)",
            [
                (
                    "msg_ok_1",
                    "ses_pin_ok",
                    "assistant",
                    now_ms,
                    json.dumps(
                        {
                            "agent": "Build+",
                            "model": {"providerID": "openai", "id": "gpt-5.4"},
                            "content": [{"type": "tool", "name": "read", "state": {"status": "completed"}}],
                        }
                    ),
                ),
                (
                    "msg_comp_1",
                    "ses_pin_ok",
                    "assistant",
                    now_ms,
                    json.dumps({"agent": "compaction", "model": {"providerID": "openai", "id": "gpt-6-luna"}, "content": []}),
                ),
            ],
        )
        conn.commit()
        conn.close()

        rc, out, err = self._run("--json")
        self.assertEqual(rc, 0, f"expected healthy ok=True, got: {out} err={err}")
        data = json.loads(out)
        self.assertTrue(data["ok"])
        self.assertEqual(data["telemetry"]["v2_members"]["build-plus-test"]["expected_model"], "openai/gpt-5.4")

    def _v2_log_path(self) -> Path:
        log_path = self.home / ".aidevops" / "runtimes" / "opencode-v2" / "data" / "opencode" / "log" / "opencode.log"
        log_path.parent.mkdir(parents=True, exist_ok=True)
        return log_path

    @staticmethod
    def _iso_utc(epoch_ms: int) -> str:
        from datetime import datetime, timezone

        return datetime.fromtimestamp(epoch_ms / 1000.0, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"

    def test_v2_cold_start_reports_healthy_latency_and_ignores_help_and_warm_reconnects(self) -> None:
        (self.agents_bundle / "plugins" / "buzz-aidevops" / "plugin.js").write_text(
            'const PLUGIN_VERSION = "1.3.5";\n'
            'const START_TIMEOUT_MS = 180_000;\n'
            'const REQUEST_TIMEOUT_MS = 60_000;\n'
            'acp.request("session/new", { cwd }, REQUEST_TIMEOUT_MS);\n',
            encoding="utf-8",
        )
        now_ms = int(time.time() * 1000)
        start_ms = now_ms - 120_000
        live_wt = self.root / "wt-live"
        lines = [
            f'timestamp={self._iso_utc(start_ms - 5_000)} level=INFO run=help01 message="cli starting" args="[\\"acp\\",\\"--help\\"]" role=cli',
            f'timestamp={self._iso_utc(start_ms)} level=INFO run=acp001 message="cli starting" args="[\\"acp\\"]" role=cli',
            f'timestamp={self._iso_utc(start_ms + 80)} level=INFO run=srv001 message="cli starting" args="[\\"serve\\",\\"--stdio\\",\\"--port\\",\\"0\\"]" role=cli',
            f'timestamp={self._iso_utc(start_ms + 900)} level=INFO run=srv001 message="location services booted" directory={live_wt} durationMs=820 role=server',
            f'timestamp={self._iso_utc(start_ms + 4_200)} level=INFO run=srv001 message="mcp connected" server=buzz tools=4 directory={live_wt} role=server',
            # Warm second session connect on the same server run must not overwrite cold-start latency.
            f'timestamp={self._iso_utc(start_ms + 45_000)} level=INFO run=srv001 message="mcp connected" server=buzz tools=4 directory={live_wt} role=server',
        ]
        self._v2_log_path().write_text("\n".join(lines) + "\n", encoding="utf-8")

        rc, out, err = self._run("--json")
        self.assertEqual(rc, 0, f"expected healthy ok=True, got: {out} err={err}")
        data = json.loads(out)
        self.assertTrue(data["ok"])
        cold = data["telemetry"]["v2_cold_start"]
        self.assertTrue(cold["log_scanned"])
        self.assertEqual(cold["session_open_bound_ms"], 60_000)
        self.assertEqual(cold["warn_threshold_ms"], 30_000)
        self.assertEqual(cold["acp_starts"], 1)
        self.assertEqual(cold["connected_starts"], 1)
        self.assertEqual(cold["missing_mcp_starts"], 0)
        agent_info = cold["agents"]["build-plus-test"]
        self.assertEqual(agent_info["latest_latency_ms"], 4_200)
        self.assertEqual(agent_info["latest_status"], "ok")

        rc_human, out_human, err_human = self._run()
        self.assertEqual(rc_human, 0, err_human)
        self.assertIn("V2 ACP cold-start latency", out_human)
        self.assertIn("build-plus-test: 4.2s", out_human)

    def test_v2_cold_start_warns_at_half_bound_and_respects_plugin_session_timeout(self) -> None:
        (self.agents_bundle / "plugins" / "buzz-aidevops" / "plugin.js").write_text(
            'const PLUGIN_VERSION = "1.3.5";\n'
            'const REQUEST_TIMEOUT_MS = 60_000;\n'
            'acp.request("session/new", { cwd }, REQUEST_TIMEOUT_MS);\n',
            encoding="utf-8",
        )
        now_ms = int(time.time() * 1000)
        start_ms = now_ms - 180_000
        live_wt = self.root / "wt-live"
        lines = [
            f'timestamp={self._iso_utc(start_ms)} level=INFO run=acp002 message="cli starting" args="[\\"acp\\"]" role=cli',
            f'timestamp={self._iso_utc(start_ms + 70)} level=INFO run=srv002 message="cli starting" args="[\\"serve\\",\\"--stdio\\",\\"--port\\",\\"0\\"]" role=cli',
            f'timestamp={self._iso_utc(start_ms + 35_000)} level=INFO run=srv002 message="mcp connected" server=buzz tools=4 directory={live_wt} role=server',
        ]
        self._v2_log_path().write_text("\n".join(lines) + "\n", encoding="utf-8")

        rc, out, err = self._run("--json")
        self.assertEqual(rc, 1, err)
        data = json.loads(out)
        self.assertFalse(data["ok"])
        warn_findings = [f for f in data["findings"] if f["severity"] == "warning" and f["category"] == "telemetry"]
        self.assertEqual(len(warn_findings), 1, data["findings"])
        self.assertIn("35.0s", warn_findings[0]["summary"])
        self.assertIn("60s", warn_findings[0]["summary"])

        # Raising the plugin's session/new timeout to 180s raises the 50% warning threshold to 90s.
        (self.agents_bundle / "plugins" / "buzz-aidevops" / "plugin.js").write_text(
            'const PLUGIN_VERSION = "1.3.5";\n'
            'const START_TIMEOUT_MS = 180_000;\n'
            'acp.request("session/new", { cwd }, START_TIMEOUT_MS);\n',
            encoding="utf-8",
        )
        rc2, out2, err2 = self._run("--json")
        self.assertEqual(rc2, 0, f"expected 35s to be healthy under 180s bound: {out2} err={err2}")
        data2 = json.loads(out2)
        self.assertEqual(data2["telemetry"]["v2_cold_start"]["session_open_bound_ms"], 180_000)
        self.assertEqual(data2["telemetry"]["v2_cold_start"]["warn_threshold_ms"], 90_000)

    def test_v2_cold_start_fails_on_missing_mcp_connected_and_skips_inflight_or_symlink(self) -> None:
        now_ms = int(time.time() * 1000)
        live_wt = self.root / "wt-live"
        # An in-flight start 5s ago (below 60s bound, no shutdown, no newer start) must stay clean.
        inflight_ms = now_ms - 5_000
        self._v2_log_path().write_text(
            f'timestamp={self._iso_utc(inflight_ms)} level=INFO run=acp003 message="cli starting" args="[\\"acp\\"]" role=cli\n',
            encoding="utf-8",
        )
        rc_inflight, out_inflight, err_inflight = self._run("--json")
        self.assertEqual(rc_inflight, 0, f"in-flight start must not false-positive: {out_inflight} err={err_inflight}")

        # A timed-out start (90s ago, > 60s bound) without mcp connected server=buzz fails with severity=error.
        failed_ms = now_ms - 90_000
        lines = [
            f'timestamp={self._iso_utc(failed_ms)} level=INFO run=acp004 message="cli starting" args="[\\"acp\\"]" role=cli',
            f'timestamp={self._iso_utc(failed_ms + 60)} level=INFO run=srv004 message="cli starting" args="[\\"serve\\",\\"--stdio\\",\\"--port\\",\\"0\\"]" role=cli',
            f'timestamp={self._iso_utc(failed_ms + 2_000)} level=INFO run=srv004 message="location services booted" directory={live_wt} durationMs=1900 role=server',
        ]
        self._v2_log_path().write_text("\n".join(lines) + "\n", encoding="utf-8")

        rc_fail, out_fail, err_fail = self._run("--json")
        self.assertEqual(rc_fail, 1, err_fail)
        fail_data = json.loads(out_fail)
        self.assertFalse(fail_data["ok"])
        err_findings = [f for f in fail_data["findings"] if f["severity"] == "error" and f["category"] == "telemetry"]
        self.assertEqual(len(err_findings), 1, fail_data["findings"])
        self.assertEqual(err_findings[0]["target"], "build-plus-test")
        self.assertIn("mcp connected server=buzz", err_findings[0]["summary"])
        self.assertEqual(fail_data["telemetry"]["v2_cold_start"]["missing_mcp_starts"], 1)

        # Symlinked opencode.log is refused safely.
        target_log = self.root / "elsewhere.log"
        target_log.write_text("\n".join(lines) + "\n", encoding="utf-8")
        log_path = self._v2_log_path()
        log_path.unlink()
        log_path.symlink_to(target_log)
        rc_sym, out_sym, err_sym = self._run("--json")
        self.assertEqual(rc_sym, 0, err_sym)
        self.assertFalse(json.loads(out_sym)["telemetry"]["v2_cold_start"]["log_scanned"])


if __name__ == "__main__":
    unittest.main()
