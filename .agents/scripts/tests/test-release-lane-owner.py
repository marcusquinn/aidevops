# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Real process lifecycle observations; no release/network operations."""

import importlib.util
import os
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location(
    "lane_owner", Path(__file__).resolve().parents[1] / "release-lane-owner.py"
)
OWNER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(OWNER)


class OwnerTests(unittest.TestCase):
    def test_current_executor_is_live(self):
        identity = OWNER.capture(os.getpid())
        self.assertEqual(OWNER.observe(identity)["state"], "live")
        self.assertEqual(len(identity["host_id"]), 64)

    def test_process_observation_ignores_path(self):
        expected = OWNER.process_start(os.getpid())
        with patch.dict(os.environ, {"PATH": "/nonexistent"}):
            self.assertEqual(OWNER.process_start(os.getpid()), expected)

    def test_exited_real_process_is_dead(self):
        child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])
        try:
            identity = OWNER.capture(child.pid)
        finally:
            child.terminate()
            child.wait(timeout=5)
        self.assertEqual(OWNER.observe(identity)["reason"], "process-absent")

    def _dead_identity(self):
        child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])
        try:
            identity = OWNER.capture(child.pid)
        finally:
            child.terminate()
            child.wait(timeout=5)
        return identity

    def test_live_detached_publisher_keeps_dead_launcher_live(self):
        # GH#42820: the launcher died; the signal-immune publisher still runs.
        executor = self._dead_identity()
        executor["publisher"] = OWNER.capture(os.getpid())
        self.assertEqual(OWNER.observe(executor),
                         {"state": "live", "reason": "detached-publisher-alive"})

    def test_dead_publisher_and_launcher_are_dead(self):
        executor = self._dead_identity()
        executor["publisher"] = self._dead_identity()
        self.assertEqual(OWNER.observe(executor)["state"], "dead")

    def test_publisher_never_changes_live_launcher_or_proves_death(self):
        live = OWNER.capture(os.getpid())
        live["publisher"] = self._dead_identity()
        self.assertEqual(OWNER.observe(live)["state"], "live")
        executor = self._dead_identity()
        for publisher in ({}, {"host_id": "foreign", "pid": os.getpid(), "started_at": "x"}, "bad"):
            executor["publisher"] = publisher
            self.assertEqual(OWNER.observe(executor)["state"], "unknown")
        executor["publisher"] = OWNER.capture(os.getpid())
        with patch.object(OWNER.os, "kill", side_effect=PermissionError):
            self.assertEqual(OWNER.observe(executor)["state"], "unknown")

    def test_pid_reuse_is_not_live(self):
        identity = OWNER.capture(os.getpid())
        identity["started_at"] = "a different process generation"
        self.assertEqual(OWNER.observe(identity)["reason"], "pid-reused")

    def test_foreign_and_legacy_identity_are_unknown(self):
        for identity in (None, {}, {"host_id": "foreign", "pid": os.getpid()}):
            self.assertEqual(OWNER.observe(identity)["state"], "unknown")

    def test_permission_is_unknown_not_dead(self):
        identity = OWNER.capture(os.getpid())
        with patch.object(OWNER.os, "kill", side_effect=PermissionError):
            self.assertEqual(OWNER.observe(identity)["state"], "unknown")

    def test_random_host_fallback_fails_closed(self):
        # The MAC-based digest is the identity off macOS and a legacy match on it.
        with patch.object(OWNER.uuid, "getnode", return_value=1 << 40):
            with self.assertRaises(ValueError):
                OWNER.legacy_host_id()
            with patch.object(OWNER.sys, "platform", "freebsd"), self.assertRaises(ValueError):
                OWNER.host_id()
            with (
                patch.object(OWNER.sys, "platform", "darwin"),
                patch.object(OWNER, "_platform_uuid", return_value="01234567-89ab-cdef-0123-456789abcdef"),
            ):
                self.assertEqual(OWNER.known_host_ids(), {OWNER.host_id()})

    def test_darwin_identity_ignores_hostname_and_mac(self):
        with (
            patch.object(OWNER.sys, "platform", "darwin"),
            patch.object(OWNER, "_platform_uuid", return_value="01234567-89ab-cdef-0123-456789abcdef"),
        ):
            first = OWNER.host_id()
            with (
                patch.object(OWNER.socket, "gethostname", return_value="renamed"),
                patch.object(OWNER.uuid, "getnode", return_value=0x00E04C123456),
            ):
                self.assertEqual(OWNER.host_id(), first)
                legacy = OWNER.legacy_host_id()
            self.assertNotEqual(first, legacy)

    def test_darwin_accepts_legacy_digest_for_current_hostname(self):
        with (
            patch.object(OWNER.sys, "platform", "darwin"),
            patch.object(OWNER, "_platform_uuid", return_value="01234567-89ab-cdef-0123-456789abcdef"),
            # A fixed unicast MAC keeps this independent of the test host's adapters.
            patch.object(OWNER.uuid, "getnode", return_value=0x00E04C123456),
        ):
            legacy = OWNER.legacy_host_id()
            self.assertIn(legacy, OWNER.known_host_ids())
            self.assertIn(OWNER.host_id(), OWNER.known_host_ids())
            identity = {"host_id": legacy, "pid": os.getpid(), "started_at": OWNER.process_start(os.getpid())}
            self.assertEqual(OWNER.observe(identity)["state"], "live")

    def test_darwin_platform_uuid_unavailable_fails_closed(self):
        with patch.object(OWNER.sys, "platform", "darwin"), patch.object(
                OWNER, "_platform_uuid", side_effect=ValueError("platform identity unavailable")):
            with self.assertRaises(ValueError):
                OWNER.host_id()

    def test_linux_pid_namespace_is_part_of_identity(self):
        with (
            patch.object(OWNER.sys, "platform", "linux"),
            patch.object(OWNER.Path, "read_text", return_value="boot-one"),
            patch.object(OWNER.os, "readlink", return_value="pid:[100]"),
        ):
            identity = OWNER.capture(os.getpid())
            with patch.object(OWNER.os, "readlink", return_value="pid:[200]"):
                self.assertEqual(OWNER.observe(identity)["state"], "unknown")
            with patch.object(OWNER.Path, "read_text", return_value="boot-two"):
                self.assertEqual(OWNER.observe(identity)["state"], "unknown")


if __name__ == "__main__":
    unittest.main()
