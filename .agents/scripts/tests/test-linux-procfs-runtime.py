#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Regression coverage for the sudo-session runtime evidence harness."""

from pathlib import Path
import shutil
import subprocess  # nosec B404 - needed to exercise the local shell entry point
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parent.parent
HARNESS = SCRIPTS / "linux-procfs-runtime-check.sh"


def run_harness(*args):
    bash = shutil.which("bash")
    if bash is None:
        raise RuntimeError("bash is required to run the harness")
    return subprocess.run(  # nosec B603 - fixed local script and arguments
        [bash, str(HARNESS), *args], capture_output=True, text=True, check=False,
    )


class RuntimeEvidenceTest(unittest.TestCase):
    def test_invalid_uid_fails_before_docker(self):
        result = run_harness("--uid", "0")
        self.assertEqual(result.returncode, 1)
        self.assertIn("--uid must be a positive integer", result.stderr)

    def test_census_mode_is_removed(self):
        result = run_harness("--uid", "1000")
        self.assertEqual(result.returncode, 1)
        self.assertIn("--sudo-session", result.stderr)

    def test_sudo_session_rejects_missing_repository_before_docker(self):
        with tempfile.TemporaryDirectory() as tree:
            result = run_harness("--sudo-session", "--head", tree)
        self.assertEqual(result.returncode, 1)
        self.assertIn("missing .agents/scripts/approval-helper.sh", result.stderr)


if __name__ == "__main__":
    unittest.main()
