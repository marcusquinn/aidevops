#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Unit tests for Buzz thread-to-issue handoff bindings and milestone outbox (GH#42091)."""

from __future__ import annotations

import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import time
import unittest


REPO_ROOT = Path(__file__).resolve().parent.parent.parent
HELPER = REPO_ROOT / ".agents" / "scripts" / "team-interface-buzz-handoff.py"


class BuzzHandoffTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.state_dir = Path(self.tmp.name).resolve() / "buzz-issue-watches"

    def _run(self, *args: str) -> tuple[int, str, str]:
        env = {**os.environ, "AIDEVOPS_BUZZ_HANDOFF_STATE_DIR": str(self.state_dir)}
        proc = subprocess.run(  # nosec B603 -- fixed python interpreter and test helper
            [sys.executable, str(HELPER), *args],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        return proc.returncode, proc.stdout, proc.stderr

    def test_bind_record_milestone_dedup_and_terminal_close(self) -> None:
        rc, out, err = self._run(
            "bind",
            "--repo",
            "owner/repo",
            "--issue",
            "42",
            "--agent-key",
            "agent:1",
            "--conversation-key",
            "thread:99",
            "--now",
            "1000",
        )
        self.assertEqual(rc, 0, err)
        bound = json.loads(out)
        self.assertEqual(bound["repo"], "owner/repo")
        self.assertEqual(bound["issue"], 42)
        self.assertEqual(bound["expires_at"], 1000 + 7 * 86400)

        watches_file = self.state_dir / "watches.json"
        self.assertEqual(stat.S_IMODE(self.state_dir.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(watches_file.stat().st_mode), 0o600)

        # Intermediate milestone emits once with notify_owner=False.
        rc, out, err = self._run(
            "record-milestone",
            "--repo",
            "owner/repo",
            "--issue",
            "42",
            "--event",
            "in_progress",
            "--state",
            "open",
            "--labels",
            "status:in-progress,BAD LABEL!@#",
            "--now",
            "1100",
        )
        self.assertEqual(rc, 0, err)
        self.assertEqual(json.loads(out)["emitted"], 1)

        # Identical milestone deduplicates.
        rc, out, _ = self._run(
            "record-milestone",
            "--repo",
            "owner/repo",
            "--issue",
            "42",
            "--event",
            "in_progress",
            "--state",
            "open",
            "--labels",
            "status:in-progress",
            "--now",
            "1150",
        )
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(out)["emitted"], 0)

        # Merged milestone sets notify_owner=True and closes watch.
        rc, out, err = self._run(
            "record-milestone",
            "--repo",
            "owner/repo",
            "--issue",
            "42",
            "--event",
            "pr_merged",
            "--state",
            "closed",
            "--pr-number",
            "77",
            "--now",
            "1200",
        )
        self.assertEqual(rc, 0, err)
        self.assertEqual(json.loads(out)["emitted"], 1)

        outbox_file = self.state_dir / "outbox.jsonl"
        self.assertEqual(stat.S_IMODE(outbox_file.stat().st_mode), 0o600)
        lines = [json.loads(line) for line in outbox_file.read_text(encoding="utf-8").splitlines() if line.strip()]
        self.assertEqual(len(lines), 2)
        self.assertFalse(lines[0]["notify_owner"])
        self.assertEqual(lines[0]["labels"], ["status:in-progress"])
        self.assertTrue(lines[1]["notify_owner"])
        self.assertEqual(lines[1]["pr_url"], "https://github.com/owner/repo/pull/77")

        # Active list is now empty after terminal merge.
        rc, out, _ = self._run("list", "--active-only", "--json", "--now", "1300")
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(out), [])

    def test_expiry_pruning_and_validation(self) -> None:
        rc, _, _ = self._run(
            "bind",
            "--repo",
            "bad repo slug",
            "--issue",
            "1",
            "--agent-key",
            "a",
            "--conversation-key",
            "c",
        )
        self.assertEqual(rc, 2)

        rc, _, err = self._run(
            "bind",
            "--repo",
            "owner/repo",
            "--issue",
            "5",
            "--agent-key",
            "agent:1",
            "--conversation-key",
            "thread:1",
            "--ttl-days",
            "7",
            "--now",
            "1000",
        )
        self.assertEqual(rc, 0, err)
        rc, out, _ = self._run("prune", "--now", str(1000 + 8 * 86400))
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(out)["watches_removed"], 1)

    def _setup_routine_env(self) -> tuple[dict[str, str], Path]:
        root = Path(self.tmp.name).resolve()
        home = root / "home"
        repo = root / "ops-repo"
        scripts_dir = home / ".aidevops" / "agents" / "custom" / "scripts"
        scripts_dir.mkdir(parents=True)
        repo.mkdir(parents=True)

        ok_script = scripts_dir / "r-weekly-ads.sh"
        ok_script.write_text("#!/usr/bin/env bash\necho 'PRIVATE REPORT BODY SECRET'\nexit 0\n", encoding="utf-8")
        ok_script.chmod(0o700)

        (repo / "TODO.md").write_text(
            "## Routines\n\n"
            "- [x] r-weekly-ads Weekly Ads report repeat:weekly run:custom/scripts/r-weekly-ads.sh\n"
            "- [ ] r-disabled Disabled routine repeat:daily run:custom/scripts/r-weekly-ads.sh\n"
            "- [x] r-interactive Interactive gated routine repeat:daily run:custom/scripts/r-weekly-ads.sh #needs-approval\n"
            "- [x] r-persist Persistent routine repeat:persistent run:custom/scripts/r-weekly-ads.sh\n",
            encoding="utf-8",
        )
        repos_json = home / ".config" / "aidevops" / "repos.json"
        repos_json.parent.mkdir(parents=True)
        repos_json.write_text(
            json.dumps({"initialized_repos": [{"slug": "owner/ops", "path": str(repo), "pulse": True, "maintenance": True}]}),
            encoding="utf-8",
        )
        state_file = home / ".aidevops" / ".agent-workspace" / "state" / "routine-state.json"
        state_file.parent.mkdir(parents=True)
        env = {
            **os.environ,
            "HOME": str(home),
            "REPOS_JSON": str(repos_json),
            "ROUTINE_STATE_FILE": str(state_file),
            "LOGFILE": str(home / ".aidevops" / "logs" / "pulse.log"),
            "AIDEVOPS_BUZZ_HANDOFF_STATE_DIR": str(self.state_dir),
        }
        return env, state_file

    def _run_with_env(self, env: dict[str, str], *args: str) -> tuple[int, str, str]:
        proc = subprocess.run(  # nosec B603 -- fixed python interpreter and test helper
            [sys.executable, str(HELPER), *args],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        return proc.returncode, proc.stdout, proc.stderr

    def test_run_registered_routine_binds_posts_factual_receipt_and_enforces_guards(self) -> None:
        env, state_file = self._setup_routine_env()
        now = int(time.time())
        base_args = [
            "run-routine",
            "--repo",
            "owner/ops",
            "--agent-key",
            "agent:ops",
            "--conversation-key",
            "thread:ops1",
            "--now",
            str(now),
        ]

        # Disabled, unregistered, persistent, and approval-gated routines are refused.
        for routine_id, expected in [
            ("r-disabled", "disabled"),
            ("r-unknown", "not registered"),
            ("r-interactive", "interactive approval"),
            ("r-persist", "persistent"),
        ]:
            rc, out, _ = self._run_with_env(env, *base_args, "--routine", routine_id)
            self.assertEqual(rc, 2, out)
            payload = json.loads(out)
            self.assertFalse(payload["ok"])
            self.assertIn(expected, payload["error"])

        # Active lock refuses duplicate launch with "already running since ...".
        lock_dir = Path(f"{state_file}.r-weekly-ads.runner")
        lock_dir.mkdir(parents=True)
        (lock_dir / f"pid-{os.getpid()}").write_text(f"{os.getpid()}\n", encoding="utf-8")
        rc_busy, out_busy, _ = self._run_with_env(env, *base_args, "--routine", "r-weekly-ads")
        self.assertEqual(rc_busy, 3, out_busy)
        self.assertIn("already running since", json.loads(out_busy)["error"])
        (lock_dir / f"pid-{os.getpid()}").unlink()
        lock_dir.rmdir()

        # Valid registered routine runs once, binds thread, and emits start + completion with receipt path only.
        rc_ok, out_ok, err_ok = self._run_with_env(env, *base_args, "--routine", "r-weekly-ads", "--run-id", "run-ads-1")
        self.assertEqual(rc_ok, 0, err_ok + out_ok)
        self.assertTrue(json.loads(out_ok)["ok"])

        outbox_file = self.state_dir / "outbox.jsonl"
        deadline = 5.0
        records: list[dict[str, object]] = []
        end = time.monotonic() + deadline
        while time.monotonic() < end:
            if outbox_file.is_file():
                records = [json.loads(line) for line in outbox_file.read_text(encoding="utf-8").splitlines() if line.strip()]
                if any(r.get("event") == "routine_completed" for r in records):
                    break
            time.sleep(0.1)

        events = [r.get("event") for r in records]
        self.assertIn("routine_started", events)
        self.assertIn("routine_completed", events)
        completed = next(r for r in records if r.get("event") == "routine_completed")
        self.assertEqual(completed["exit_code"], 0)
        self.assertFalse(completed["notify_owner"])
        self.assertTrue(str(completed["receipt_path"]).endswith("/.aidevops/logs/routines/r-weekly-ads.log"))
        self.assertNotIn("PRIVATE REPORT BODY SECRET", outbox_file.read_text(encoding="utf-8"))

    def test_run_now_defaults_to_pulse_state_file_and_migrates_legacy(self) -> None:
        env, legacy_state_file = self._setup_routine_env()
        env = {k: v for k, v in env.items() if k != "ROUTINE_STATE_FILE"}
        home = Path(env["HOME"])
        canonical_state_file = home / ".aidevops" / ".agent-workspace" / "routine-state.json"
        canonical_state_file.write_text(
            json.dumps(
                {
                    "r-existing": {
                        "last_run": "2026-12-13T12:00:00Z",
                        "last_attempt": "2026-12-13T12:00:00Z",
                        "last_status": "success",
                    }
                }
            ),
            encoding="utf-8",
        )
        legacy_state_file.write_text(
            json.dumps(
                {
                    "r-existing": {
                        "last_run": "2026-12-13T08:00:00Z",
                        "last_attempt": "2026-12-13T08:00:00Z",
                        "last_status": "success",
                    },
                    "r-legacy": {
                        "last_run": "2026-12-13T15:00:00Z",
                        "last_attempt": "2026-12-13T15:00:00Z",
                        "last_status": "success",
                    },
                }
            ),
            encoding="utf-8",
        )
        runner = REPO_ROOT / ".agents" / "scripts" / "pulse-routine-run-now.sh"

        # Active Pulse runner lock beside canonical routine-state.json refuses run-now.
        lock_dir = Path(f"{canonical_state_file}.r-weekly-ads.runner")
        lock_dir.mkdir(parents=True)
        (lock_dir / f"pid-{os.getpid()}").write_text(f"{os.getpid()}\n", encoding="utf-8")
        proc_busy = subprocess.run(  # nosec B603 -- fixed in-tree bash runner
            ["/bin/bash", str(runner), "--repo", "owner/ops", "--routine", "r-weekly-ads"],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc_busy.returncode, 3, proc_busy.stderr + proc_busy.stdout)
        self.assertIn("already running since", proc_busy.stderr)
        (lock_dir / f"pid-{os.getpid()}").unlink()
        lock_dir.rmdir()

        # Legacy state was migrated once into canonical state and archived.
        self.assertFalse(legacy_state_file.exists())
        self.assertTrue(Path(f"{legacy_state_file}.migrated").is_file())
        migrated = json.loads(canonical_state_file.read_text(encoding="utf-8"))
        self.assertEqual(migrated["r-existing"]["last_run"], "2026-12-13T12:00:00Z")
        self.assertEqual(migrated["r-legacy"]["last_run"], "2026-12-13T15:00:00Z")

        # Run-now writes success into canonical routine-state.json, not state/routine-state.json.
        proc_ok = subprocess.run(  # nosec B603 -- fixed in-tree bash runner
            ["/bin/bash", str(runner), "--repo", "owner/ops", "--routine", "r-weekly-ads"],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc_ok.returncode, 0, proc_ok.stderr + proc_ok.stdout)
        deadline = time.monotonic() + 5.0
        state: dict[str, object] = {}
        while time.monotonic() < deadline:
            if canonical_state_file.is_file():
                state = json.loads(canonical_state_file.read_text(encoding="utf-8"))
                entry = state.get("r-weekly-ads")
                if isinstance(entry, dict) and entry.get("last_status") == "success":
                    break
            time.sleep(0.1)
        entry = state.get("r-weekly-ads")
        if not isinstance(entry, dict):
            self.fail(f"expected dict state entry, got {state!r}")
        self.assertEqual(entry.get("last_status"), "success")
        self.assertTrue(entry.get("last_run"))
        self.assertFalse(legacy_state_file.exists())


if __name__ == "__main__":
    unittest.main()
