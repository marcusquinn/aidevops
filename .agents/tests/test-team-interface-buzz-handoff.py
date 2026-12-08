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


if __name__ == "__main__":
    unittest.main()
