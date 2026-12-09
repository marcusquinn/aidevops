#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Managed lifetime contracts; opt-in native user-systemd integration, no root."""

import importlib.util
from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import Mock, patch


HELPER = Path(__file__).resolve().parents[1] / "worktree-managed-lifetime.py"
sys.path.insert(0, str(HELPER.parent))
SPEC = importlib.util.spec_from_file_location("managed_lifetime", HELPER)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)
LIFECYCLE_REGISTRY = HELPER.parents[1] / "worker-lifecycle" / "worker-registry.py"


def create_lifecycle_worktree(run, state_dir, repo, path, branch):
    """GH#38667: create a tree the way production does, so retirement is authorised.

    Registry-authorised retirement needs a generation created and admitted by the
    worker-lifecycle registry whose runs have all ended. The creator is a
    short-lived fixture process, and the state directory is fixture-owned, so the
    real per-user registry is never read or written.
    """
    creator = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(120)"])  # nosec B603
    try:
        run([sys.executable, str(LIFECYCLE_REGISTRY), "--state-dir", str(state_dir), "create-worktree",
             "--repo", str(repo), "--path", str(path), "--ref", "HEAD", "--pid", str(creator.pid),
             "--session-id", "fixture-creator", "--initialize", "--", "-b", branch])
    finally:
        creator.kill()
        creator.wait()


def register_repository(home, repo):
    """Write repos.json just before the archive step: registering the repository
    earlier makes the canonical Git guard refuse the fixture's own commits."""
    config = home / ".config" / "aidevops" / "repos.json"
    config.parent.mkdir(parents=True, exist_ok=True)
    config.write_text(json.dumps({"initialized_repos": [{"slug": "owner/repo", "path": str(repo)}]}))
    config.chmod(0o600)


class LifetimeTests(unittest.TestCase):
    def test_absence_is_distinct_from_invalid_evidence(self):
        with closing(sqlite3.connect(":memory:")) as connection:
            with self.assertRaises(ValueError) as error:
                MODULE.load(connection, "/fixture")
            self.assertNotIsInstance(error.exception, MODULE.NotEnrolled)
            connection.execute("CREATE TABLE worktree_owners (worktree_path TEXT PRIMARY KEY, task_id TEXT, owner_session TEXT)")
            with self.assertRaises(MODULE.NotEnrolled):
                MODULE.load(connection, "/fixture")
            MODULE.initialize(connection)
            with self.assertRaises(MODULE.NotEnrolled):
                MODULE.load(connection, "/fixture")
            connection.execute("INSERT INTO worktree_managed_lifetimes VALUES (?, ?)", ("/fixture", "{}"))
            with self.assertRaises(ValueError) as error:
                MODULE.load(connection, "/fixture")
            self.assertNotIsInstance(error.exception, MODULE.NotEnrolled)

    def record(self):
        return {"schema": 1, "manager": "pulse", "state": "running",
                "identity": {"path": "/fixture", "source_inode": "1:2"},
                "launches": [{"unit": "aidevops-worker-fixture", "boot_id": "boot",
                              "invocation": "a" * 32, "cgroup": "/fixture-never-created"}]}

    def snapshot(self):
        return {"InvocationID": "a" * 32, "MainPID": "0", "Job": "",
                "ActiveState": "active", "SubState": "exited", "ExitType": "cgroup",
                "RemainAfterExit": "yes", "Restart": "no"}

    def test_missing_receipt_and_wrong_inode_refuse(self):
        record = self.record()
        with self.assertRaises(ValueError):
            MODULE.proof(record, "1:2", fresh=False)
        record["state"] = "sealed"
        record["sealed_at"] = time.time()
        with self.assertRaises(ValueError):
            MODULE.proof(record, "1:2", fresh=False)
        record["launches"][0]["quiescence"] = self.snapshot()
        MODULE.proof(record, "1:2", fresh=False)
        with self.assertRaises(ValueError):
            MODULE.proof(record, "1:3", fresh=False)

    def test_live_descendants_and_reused_invocation_refuse(self):
        for values in ({"SubState": "running"}, {"MainPID": "123"},
                       {"InvocationID": "b" * 32}, {"Job": "44"}):
            snapshot = dict(self.snapshot(), **values)
            with self.subTest(values=values), patch.object(MODULE, "boot_id", return_value="boot"), \
                    patch.object(MODULE, "unit_snapshot", return_value=snapshot):
                with self.assertRaises(ValueError):
                    MODULE.seal(self.record())

    def test_seal_fences_future_launches(self):
        record = self.record()
        with patch.object(MODULE, "boot_id", return_value="boot"), \
                patch.object(MODULE, "unit_snapshot", return_value=self.snapshot()), \
                patch.object(Path, "read_text", return_value="populated 0\nfrozen 0\n"):
            MODULE.seal(record)
        MODULE.proof(record, "1:2", fresh=False)
        with self.assertRaises(ValueError):
            MODULE.reserve(record, "aidevops-worker-next")

    def test_kernel_populated_veto(self):
        with patch.object(MODULE, "boot_id", return_value="boot"), \
                patch.object(MODULE, "unit_snapshot", return_value=self.snapshot()), \
                patch.object(Path, "read_text", return_value="populated 1\nfrozen 0\n"):
            with self.assertRaises(ValueError):
                MODULE.seal(self.record())

    def test_trigger_fences_claims_but_allows_cleanup_retry(self):
        with closing(sqlite3.connect(":memory:")) as connection:
            connection.execute("CREATE TABLE worktree_owners (worktree_path TEXT PRIMARY KEY, task_id TEXT, owner_session TEXT)")
            MODULE.initialize(connection)
            record = self.record()
            record["state"] = "sealed"
            MODULE.save(connection, record)
            with self.assertRaises(sqlite3.IntegrityError):
                connection.execute("INSERT INTO worktree_owners VALUES ('/fixture', 'task', 'worker')")
            connection.execute("INSERT INTO worktree_owners VALUES ('/fixture', 'worktree-removal', 'cleanup:123')")
            with self.assertRaises(sqlite3.IntegrityError):
                connection.execute("UPDATE worktree_owners SET owner_session = 'worker'")

    def test_retry_preserves_prior_quiescence(self):
        record = self.record()
        with patch.object(MODULE, "boot_id", return_value="boot"), \
                patch.object(MODULE, "unit_snapshot", return_value=self.snapshot()), \
                patch.object(Path, "read_text", return_value="populated 0\n"):
            MODULE.reserve(record, "aidevops-worker-next")
        self.assertEqual(record["state"], "reserved")
        self.assertEqual(len(record["launches"]), 2)
        self.assertIn("quiescence", record["launches"][0])
        MODULE.seal(record)
        MODULE.proof(record, "1:2", fresh=False)
        self.assertTrue(record["launches"][-1]["admission_cancelled"])
        with self.assertRaises(ValueError):
            MODULE.bind(record)

    def test_never_admitted_creation_can_be_closed(self):
        record = self.record()
        record.update(state="created", launches=[])
        MODULE.seal(record)
        MODULE.proof(record, "1:2", fresh=False)
        with self.assertRaises(ValueError):
            MODULE.reserve(record, "aidevops-worker-delayed")

    def test_admitted_work_cannot_be_disguised_as_cancelled(self):
        record = self.record()
        record["state"] = "reserved"
        with self.assertRaises(ValueError):
            MODULE.seal(record)

    # GH#35295: one launch contract for Pulse and manual dispatch.
    def test_provenance_is_classification_not_attribution(self):
        manual = {"AIDEVOPS_LAUNCH_ENTRYPOINT": "dispatch-single-issue", "AIDEVOPS_LAUNCH_TRIGGER": "manual",
                  "AIDEVOPS_LAUNCH_TRIGGER_EVIDENCE": "interactive-terminal"}
        with patch.dict(os.environ, manual, clear=False):
            self.assertEqual(MODULE.launch_contract.provenance(), {"entrypoint": "dispatch-single-issue", "trigger": "manual",
                                                   "trigger_evidence": "interactive-terminal"})
        # A claimed trigger without its evidence class, or unknown vocabulary,
        # is never recorded as a human or scheduled launch.
        for values in ({"AIDEVOPS_LAUNCH_TRIGGER": "manual", "AIDEVOPS_LAUNCH_TRIGGER_EVIDENCE": ""},
                       {"AIDEVOPS_LAUNCH_ENTRYPOINT": "operator-alex", "AIDEVOPS_LAUNCH_TRIGGER": "human",
                        "AIDEVOPS_LAUNCH_TRIGGER_EVIDENCE": "pulse-cycle"}):
            with self.subTest(values=values), patch.dict(os.environ, values, clear=False):
                observed = MODULE.launch_contract.provenance()
                self.assertIn(observed["trigger"], ("unknown",))
                self.assertIn(observed["entrypoint"], MODULE.launch_contract.ENTRYPOINTS + ("unknown",))
        with patch.dict(os.environ, {"AIDEVOPS_LAUNCH_TASK": "35295", "AIDEVOPS_LAUNCH_REPO": "owner/repo"}):
            self.assertEqual(MODULE.launch_contract.task_identity(), {"issue": "35295", "repo": "owner/repo"})
        with patch.dict(os.environ, {"AIDEVOPS_LAUNCH_TASK": "35295;rm", "AIDEVOPS_LAUNCH_REPO": "owner/repo"}):
            self.assertIsNone(MODULE.launch_contract.task_identity())

    def test_match_selects_exact_task_and_never_reopens_sealed(self):
        record = dict(self.record(), generation="g" * 32, task={"issue": "12", "repo": "owner/repo"})
        with patch.object(MODULE, "verify_identity"), patch("builtins.print") as printed:
            MODULE.inspect_record(record, Path("/fixture"), "match", ["12", "owner/repo"])
            printed.assert_called_with(f"{'g' * 32} exact")
            for extra in (["13", "owner/repo"], ["12", "other/repo"]):
                with self.subTest(extra=extra), self.assertRaises(MODULE.TaskMismatch):
                    MODULE.inspect_record(record, Path("/fixture"), "match", extra)
            # Pre-contract enrollments stay branch-nominated, but are labelled.
            MODULE.inspect_record(dict(record, task=None), Path("/fixture"), "match", ["13"])
            printed.assert_called_with(f"{'g' * 32} unrecorded")
            for state in ("sealed", "reserved"):
                with self.subTest(state=state), self.assertRaises(ValueError) as error:
                    MODULE.inspect_record(dict(record, state=state), Path("/fixture"), "match", ["12"])
                self.assertEqual(isinstance(error.exception, MODULE.SealedGeneration), state == "sealed")

    def test_reserve_rechecks_generation_and_links_attempts(self):
        record = dict(self.record(), generation="a" * 32)
        with patch.object(MODULE, "boot_id", return_value="boot"), \
                patch.object(MODULE, "unit_snapshot", return_value=self.snapshot()), \
                patch.object(Path, "read_text", return_value="populated 0\n"):
            with patch.dict(os.environ, {"AIDEVOPS_EXPECTED_GENERATION": "b" * 32}), self.assertRaises(ValueError):
                MODULE.reserve(record, "aidevops-worker-replaced")
            self.assertEqual(record["state"], "running")
            env = {"AIDEVOPS_EXPECTED_GENERATION": "a" * 32, "AIDEVOPS_LAUNCH_ENTRYPOINT": "pulse",
                   "AIDEVOPS_LAUNCH_TRIGGER": "scheduled", "AIDEVOPS_LAUNCH_TRIGGER_EVIDENCE": "pulse-cycle"}
            with patch.dict(os.environ, env):
                MODULE.reserve(record, "aidevops-worker-next")
        launch = record["launches"][-1]
        self.assertEqual((launch["attempt"], launch["retry_of"], launch["backend"]),
                         (2, "aidevops-worker-fixture", MODULE.BACKEND))
        self.assertEqual(launch["provenance"]["entrypoint"], "pulse")

    # GH#41191: a reboot can renumber st_dev while inodes and Git dirs persist.
    OLD_BOOT = "11111111-1111-1111-1111-111111111111"
    NEW_BOOT = "22222222-2222-2222-2222-222222222222"

    def rebooted_record(self):
        identity = {"path": "/fixture", "source_inode": "2048:1223015", "admin": "/repo/.git/worktrees/f",
                    "admin_inode": "2048:1076716", "common": "/repo/.git"}
        record = dict(self.record(), generation="g" * 32, task={"issue": "12", "repo": "owner/repo"},
                      identity=identity)
        record["launches"][0]["boot_id"] = self.OLD_BOOT
        return record

    def renumbered(self, record, **changes):
        observed = dict(record["identity"], source_inode="2064:1223015", admin_inode="2064:1076716")
        observed.update(changes)
        return observed

    def test_reboot_renumbered_device_rebinds_identity(self):
        record = self.rebooted_record()
        observed = self.renumbered(record)
        with patch.object(MODULE, "identity", return_value=observed), \
                patch.object(MODULE, "boot_id", return_value=self.NEW_BOOT), patch("builtins.print") as printed:
            MODULE.inspect_record(record, Path("/fixture"), "match", ["12", "owner/repo"])
            printed.assert_called_with(f"{'g' * 32} exact")
            self.assertEqual(record["identity"], observed)
            self.assertEqual(record["identity_rebinds"][0]["from"]["source_inode"], "2048:1223015")
            # cleanup-ready evaluates the ended boot instead of raising.
            MODULE.inspect_record(record, Path("/fixture"), "cleanup-ready", [])
        self.assertEqual(record["state"], "sealed")
        MODULE.proof(record, "2064:1223015", fresh=False)

    def test_identity_rebind_fails_closed_outside_reboot_device_change(self):
        cases = {
            "inode changed": (lambda record: self.renumbered(record, source_inode="2064:1223016"), self.NEW_BOOT),
            "same boot": (self.renumbered, self.OLD_BOOT),
            "admin moved": (lambda record: self.renumbered(record, admin="/other/.git/worktrees/f"), self.NEW_BOOT),
        }
        for name, (observe, current_boot) in cases.items():
            record = self.rebooted_record()
            with self.subTest(name), patch.object(MODULE, "identity", return_value=observe(record)), \
                    patch.object(MODULE, "boot_id", return_value=current_boot), \
                    self.assertRaisesRegex(ValueError, "worktree generation changed"):
                MODULE.verify_identity(record, Path("/fixture"))
            self.assertEqual(record["identity"]["source_inode"], "2048:1223015")
            self.assertNotIn("identity_rebinds", record)
        for change in ({"state": "sealed"}, {"archive_operation": {}}):
            record = dict(self.rebooted_record(), **change)
            with self.subTest(change), patch.object(MODULE, "identity", return_value=self.renumbered(record)), \
                    patch.object(MODULE, "boot_id", return_value=self.NEW_BOOT), \
                    self.assertRaisesRegex(ValueError, "worktree generation changed"):
                MODULE.verify_identity(record, Path("/fixture"))

    # GH#41677: macOS legacy-guards records prove the earlier boot by creation time.
    def legacy_record(self, created_at=1000.0):
        return {"schema": 1, "backend": "legacy-guards", "generation": "g" * 32,
                "created_at": created_at, "identity": dict(self.rebooted_record()["identity"])}

    def test_legacy_identity_renumbered_before_boot_is_accepted_unchanged(self):
        import worktree_lifetime_rebind as rebind
        record = self.legacy_record()
        before = json.dumps(record, sort_keys=True)
        with patch.object(MODULE, "identity", return_value=self.renumbered(record)), \
                patch.object(MODULE, "boot_id", return_value=self.NEW_BOOT), \
                patch.object(rebind, "boot_epoch", return_value=2000):
            MODULE.verify_identity(record, Path("/fixture"))
        # Sealed proofs compare the registration with its database row exactly.
        self.assertEqual(json.dumps(record, sort_keys=True), before)

    def test_legacy_identity_rebind_fails_closed(self):
        import worktree_lifetime_rebind as rebind
        unreadable = Mock(side_effect=OSError("fixture:no-boot-time"))
        cases = {
            "created after boot": (self.legacy_record(created_at=3000.0), {}, Mock(return_value=2000)),
            "inode changed": (self.legacy_record(), {"source_inode": "2064:1223016"}, Mock(return_value=2000)),
            "boot time unreadable": (self.legacy_record(), {}, unreadable),
            "managed record": (dict(self.legacy_record(), manager="pulse"), {}, Mock(return_value=2000)),
        }
        for name, (record, change, reader) in cases.items():
            with self.subTest(name), patch.object(MODULE, "identity", return_value=self.renumbered(record, **change)), \
                    patch.object(MODULE, "boot_id", return_value=self.NEW_BOOT), \
                    patch.object(rebind, "boot_epoch", new=reader), \
                    self.assertRaisesRegex(ValueError, "worktree generation changed"):
                MODULE.verify_identity(record, Path("/fixture"))

    def test_boot_epoch_reads_kern_boottime_seconds(self):
        import worktree_lifetime_rebind as rebind
        sample = "{ sec = 1796340517, usec = 513251 } Thu Dec  3 23:28:37 2026\n"
        with patch.object(rebind.sys, "platform", "darwin"), \
                patch.object(rebind.subprocess, "check_output", return_value=sample):
            self.assertEqual(rebind.boot_epoch(), 1796340517)
        with patch.object(rebind.sys, "platform", "darwin"), \
                patch.object(rebind.subprocess, "check_output", return_value="unavailable"), \
                self.assertRaises(ValueError):
            rebind.boot_epoch()

    @unittest.skipUnless(os.environ.get("AIDEVOPS_TEST_SYSTEMD") == "1", "explicit native systemd test")
    def test_native_child_lifetime_and_guard(self):
        base = Path(os.environ.get("AIDEVOPS_TEMP_DIR", str(Path.home() / ".aidevops/.agent-workspace/tmp")))
        self.assertTrue(base.is_dir())
        with tempfile.TemporaryDirectory(prefix="managed-lifetime-", dir=base) as temporary:
            root = Path(temporary).resolve()
            repo, worktree = root / "repo", root / "worktree"
            db = root / "registry.db"
            home = root / "home"
            home.mkdir()
            env = dict(os.environ, HOME=str(home), WORKTREE_REGISTRY_DIR=str(root), WORKTREE_REGISTRY_DB=str(db),
                       AIDEVOPS_WORKTREE_BASE_DIR=str(root), AIDEVOPS_LIFECYCLE_STATE_DIR=str(root / "lifecycle"),
                       AIDEVOPS_WORKTREE_TRASH_ROOT=str(root / "recovery"),
                       AIDEVOPS_CLEANUP_LOG=str(root / "cleanup.log"))
            git = os.environ.get("AIDEVOPS_TEST_GIT_BIN", "git")
            env["PATH"] = str(Path(git).parent) + os.pathsep + env["PATH"]

            def run(argv, check=True, timeout=30):
                # Fixture-owned argv and disposable paths only; no shell interpolation.
                result = subprocess.run(argv, env=env, text=True, capture_output=True, timeout=timeout, check=False)  # nosec B603
                if check:
                    self.assertEqual(result.returncode, 0, result.stderr)
                return result

            run([git, "init", str(repo)])
            run([git, "-C", str(repo), "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "--allow-empty", "-m", "fixture"])
            create_lifecycle_worktree(run, root / "lifecycle", repo, worktree, "fixture")
            run(["bash", "-c", 'source "$1/shared-worktree-registry.sh" && _init_registry_db',
                 "fixture", str(HELPER.parent)])
            helper = [sys.executable, str(HELPER)]
            run([*helper, "enroll", str(worktree)])
            # A failed submission remains a cleanup candidate, but classification
            # must not cancel admission or manufacture a durable removal proof.
            cancelled = root / "cancelled"
            run([git, "-C", str(repo), "worktree", "add", "-b", "cancelled", str(cancelled)])
            run([*helper, "enroll", str(cancelled)])
            run([*helper, "reserve", str(cancelled), "aidevops-worker-unsubmitted-fixture"])
            run([*helper, "cleanup-ready", str(cancelled)])
            self.assertEqual(json.loads(run([*helper, "status", str(cancelled)]).stdout)["state"], "reserved")
            self.assertNotEqual(run([*helper, "proof", str(cancelled)], check=False).returncode, 0)
            run([*helper, "seal", str(cancelled)])
            run([*helper, "proof", str(cancelled)])
            run([git, "-C", str(repo), "worktree", "remove", str(cancelled)])
            try:
                # Exercise the real dispatcher wrapper, including registry propagation.
                # Parent exits after readiness; a setsid descendant outlives it.
                run(["bash", "-c", 'set -e; SCRIPT_DIR="$1"; source "$1/pulse-dispatch-worker-systemd.sh"; '
                     '_DLW_MANAGED_WORKTREE=1; _DLW_WORKTREE_PATH="$2"; LOGFILE="$3/launch.log"; '
                     '_DLW_SYSTEMD_STATE_FILE="$3/launch.state"; '
                     '_dlw_exec_systemd_user_service aidevops-worker "$3/worker.log" fixture "$4" -c '
                     '\'import subprocess,time; subprocess.Popen(["sleep","6"],start_new_session=True); time.sleep(2)\'',
                     "_", str(HELPER.parent), str(worktree), str(root), sys.executable])
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    record = json.loads(run([*helper, "status", str(worktree)]).stdout)
                    if record["state"] == "running":
                        break
                    time.sleep(0.1)
                self.assertEqual(record["state"], "running")
                unit = record["launches"][-1]["unit"]
                time.sleep(2)
                self.assertNotEqual(run([*helper, "cleanup-ready", str(worktree)], check=False).returncode, 0)
                self.assertNotEqual(run([*helper, "seal", str(worktree)], check=False).returncode, 0)
                guard = str(HELPER.parent / "audit-worktree-removal-helper.sh")
                removal = run(["bash", "-c", 'source "$1"; _worktree_remove_with_native_git "$2" fixture fixture false',
                               "_", guard, str(worktree)], check=False)
                self.assertNotEqual(removal.returncode, 0)
                self.assertTrue(worktree.is_dir())
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    result = run([*helper, "seal", str(worktree)], check=False)
                    if result.returncode == 0:
                        break
                    time.sleep(0.2)
                self.assertEqual(result.returncode, 0, result.stderr)
                run([*helper, "proof", str(worktree)])
                run([*helper, "observe-idle", str(worktree)])
                first_idle = json.loads(run([*helper, "status", str(worktree)]).stdout)["idle"]
                run([*helper, "observe-idle", str(worktree)])
                self.assertEqual(json.loads(run([*helper, "status", str(worktree)]).stdout)["idle"]["since"], first_idle["since"])
                self.assertNotEqual(run([*helper, "idle-ready", str(worktree)], check=False).returncode, 0)
                self.assertNotEqual(run([*helper, "seal-idle", str(worktree)], check=False).returncode, 0)
                self.assertTrue(worktree.is_dir())
                # Real guard: unrelated unreadable processes may be replaced, positive cwd matches may not.
                run(["bash", "-c", 'source "$1"; worktree_removal_guard "$2" fixture fixture "" degraded', "_", guard, str(worktree)])
                active = run(["bash", "-c", 'source "$1"; worktree_removal_guard "$2" fixture fixture "$2" degraded', "_", guard, str(worktree)], check=False)
                self.assertNotEqual(active.returncode, 0)
                self.assertNotEqual(run([*helper, "reserve", str(worktree), unit + "-again"], check=False).returncode, 0)
                # Exercise the production archive/verify/native-remove path, not just a boolean proof.
                (worktree / "saved.txt").write_text("preserve staged user work\n")
                run([git, "-C", str(worktree), "add", "saved.txt"])
                (worktree / "unsaved.txt").write_text("preserve this user change\n")
                register_repository(home, repo)
                archived = run(["bash", "-c", 'set -e; source "$1"; '
                                'archive_worktree_path_recoverably "$2" fixture fixture; '
                                'archive="$WORKTREE_RECOVERABLE_ARCHIVE_PATH"; '
                                'remove_archived_worktree_path "$2" "$archive" fixture fixture fixture false true; '
                                'printf "%s\\n" "$archive"', "_", guard, str(worktree)], timeout=180)
                archive = Path(archived.stdout.strip().splitlines()[-1])
                self.assertFalse(worktree.exists())
                restored = root / "restored"
                run(["bash", str(HELPER.parent / "worktree-archive-helper.sh"),
                     "restore", str(archive), "--target", str(restored)])
                self.assertEqual((restored / "saved.txt").read_text(), "preserve staged user work\n")
                # Current git-only producers (fingerprint schema 3) also capture untracked work.
                self.assertEqual((restored / "unsaved.txt").read_text(), "preserve this user change\n")
                run([*helper, "proof", str(worktree), record["identity"]["source_inode"]])
            finally:
                record = json.loads(run([*helper, "status", str(worktree)]).stdout)
                for launch in record["launches"]:
                    run(["systemctl", "--user", "stop", launch["unit"]], check=False)
                    run(["systemctl", "--user", "reset-failed", launch["unit"]], check=False)
                run([git, "-C", str(repo), "worktree", "remove", str(worktree)], check=False)

    @unittest.skipUnless(os.environ.get("AIDEVOPS_TEST_SYSTEMD") == "1", "explicit native systemd test")
    def test_native_pulse_and_manual_share_one_lifecycle(self):
        """GH#35295 bounded end-to-end: both real adapters, one registry contract."""
        base = Path(os.environ.get("AIDEVOPS_TEMP_DIR", str(Path.home() / ".aidevops/.agent-workspace/tmp")))
        with tempfile.TemporaryDirectory(prefix="managed-launch-", dir=base) as temporary:
            root = Path(temporary).resolve()
            repo, db, home = root / "repo", root / "registry.db", root / "home"
            home.mkdir()
            env = dict(os.environ, HOME=str(home), WORKTREE_REGISTRY_DIR=str(root), WORKTREE_REGISTRY_DB=str(db),
                       AIDEVOPS_WORKTREE_BASE_DIR=str(root), AIDEVOPS_LIFECYCLE_STATE_DIR=str(root / "lifecycle"), AIDEVOPS_WORKTREE_TRASH_ROOT=str(root / "recovery"),
                       AIDEVOPS_CLEANUP_LOG=str(root / "cleanup.log"), AIDEVOPS_TEMP_DIR=str(root / "tmp"),
                       AIDEVOPS_WORKER_BACKEND="systemd")
            (root / "tmp").mkdir()
            scripts, helper = str(HELPER.parent), [sys.executable, str(HELPER)]
            worker = [sys.executable, "-c", "import time; time.sleep(2)"]

            def run(argv, check=True, extra=None, timeout=60):
                # Fixture-owned argv and disposable paths only; no shell interpolation.
                result = subprocess.run(argv, env=dict(env, **(extra or {})), text=True, capture_output=True,
                                        timeout=timeout, check=False)  # nosec B603
                if check:
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                return result

            def status(path):
                return json.loads(run([*helper, "status", str(path)]).stdout)

            def plain_worktree(path, branch):
                run(["git", "-C", str(repo), "worktree", "add", "-b", branch, str(path)])

            def registry_worktree(path, branch):
                create_lifecycle_worktree(run, root / "lifecycle", repo, path, branch)

            def enroll(path, branch, issue, origin, create=plain_worktree):
                # Same enrollment worktree-helper-add.sh performs under AIDEVOPS_WORKTREE_MANAGER.
                create(path, branch)
                keys = ("AIDEVOPS_LAUNCH_ENTRYPOINT", "AIDEVOPS_LAUNCH_TRIGGER", "AIDEVOPS_LAUNCH_TRIGGER_EVIDENCE")
                run([*helper, "enroll", str(path)], extra=dict(zip(keys, origin), AIDEVOPS_LAUNCH_TASK=issue,
                                                             AIDEVOPS_LAUNCH_REPO="owner/repo"))

            def settle(path):
                deadline = time.monotonic() + 20
                while time.monotonic() < deadline:
                    if run([*helper, "seal", str(path)], check=False).returncode == 0:
                        return
                    time.sleep(0.2)
                self.fail(f"generation did not quiesce: {path}")

            run(["git", "init", "-q", str(repo)])
            run(["git", "-C", str(repo), "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "-q", "--allow-empty", "-m", "fixture"])
            run(["bash", "-c", 'source "$1/shared-worktree-registry.sh" && _init_registry_db', "_", scripts])
            pulse_wt, manual_wt, duplicate = root / "pulse-wt", root / "manual-wt", root / "duplicate-wt"
            pulse_origin = ("pulse", "scheduled", "pulse-cycle")
            enroll(pulse_wt, "feature/auto-1-gh101", "101", pulse_origin)
            enroll(manual_wt, "feature/auto-2-gh102", "102", ("dispatch-single-issue", "manual", "interactive-terminal"),
                   create=registry_worktree)  # retired later through the lifecycle registry
            pulse_select = ('SCRIPT_DIR="$1"; source "$1/pulse-dispatch-worker-systemd.sh"; LOGFILE="$3/pulse.log"; '
                            '_dlw_select_issue_worktree "$2" 101 owner/repo; rc=$?; '
                            'printf "%s|%s|%s|%s\\n" "$rc" "$_DLW_REUSE_PATH" "$_DLW_REUSE_GENERATION" "$_DLW_REUSE_REFUSAL"')
            try:
                # Branch names only nominate: a second enrolled generation for the
                # same task is ambiguous and refused, never first-matched.
                enroll(duplicate, "feature/auto-3-gh101", "101", pulse_origin)
                selected = run(["bash", "-c", pulse_select, "_", scripts, str(repo), str(root)]).stdout.strip()
                self.assertTrue(selected.startswith("2|||worktree_reuse_ambiguous"), selected)
                run(["git", "-C", str(repo), "worktree", "remove", str(duplicate)])
                self.assertEqual(run([*helper, "match", str(manual_wt), "101", "owner/repo"], check=False).returncode, 4)

                # Pulse adapter: exact selection, then the shared reserve/bind launcher.
                selected = run(["bash", "-c", pulse_select, "_", scripts, str(repo), str(root)]).stdout.strip()
                rc, path, generation, _ = selected.split("|")
                self.assertEqual((rc, path, generation), ("0", str(pulse_wt), status(pulse_wt)["generation"]))
                run(["bash", "-c", 'SCRIPT_DIR="$1"; source "$1/pulse-dispatch-worker-systemd.sh"; LOGFILE="$3/pulse.log"; '
                     '_DLW_LAUNCH_ENTRYPOINT=pulse _DLW_LAUNCH_TRIGGER=scheduled _DLW_LAUNCH_TRIGGER_EVIDENCE=pulse-cycle '
                     '_DLW_LAUNCH_TASK=101 _DLW_LAUNCH_REPO=owner/repo _DLW_MANAGED_WORKTREE=1 '
                     '_DLW_WORKTREE_PATH="$2" _DLW_WORKTREE_GENERATION="$4"; log="$3/pulse-worker.log"; shift 4; '
                     '_dlw_launch_systemd_worker "$log" 101 "$@"',
                     "_", scripts, str(pulse_wt), str(root), generation, *worker])

                # Manual adapter: the real dispatch-single-issue functions. A
                # replaced generation is rejected before any unit starts.
                manual = ('source "$1/dispatch-single-issue-helper.sh"; _DSI_WORKTREE_PATH="$2"; '
                          '_dsi_set_launch_provenance 102 owner/repo; '
                          '_dsi_bind_worktree_lifetime 102 owner/repo resume || exit 7; '
                          '[[ "$_DSI_MANAGED_WORKTREE" == 1 ]] || exit 8; '
                          '[[ -z "$4" ]] || _DLW_WORKTREE_GENERATION="$4"; log="$3"; shift 4; '
                          '_dsi_launch_managed_worker "$log" 102 "$_DSI_WORKTREE_PATH" "$@"')
                replaced = run(["bash", "-c", manual, "_", scripts, str(manual_wt), str(root / "replaced.log"),
                                "f" * 32, *worker], check=False)
                self.assertNotEqual(replaced.returncode, 0)
                self.assertEqual((status(manual_wt)["state"], status(manual_wt)["launches"]), ("created", []))
                run(["bash", "-c", manual, "_", scripts, str(manual_wt), str(root / "manual.log"), "", *worker])
                self.assertRegex((root / "manual.log").read_text(), r"Dispatched PID: [0-9]+ backend=systemd-managed")

                for path, entrypoint in ((pulse_wt, "pulse"), (manual_wt, "dispatch-single-issue")):
                    settle(path)
                    run([*helper, "proof", str(path)])
                    record = status(path)
                    launch = record["launches"][-1]
                    self.assertEqual((record["state"], record["created_by"]["entrypoint"], launch["attempt"],
                                      launch["provenance"]["entrypoint"], launch["backend"]),
                                     ("sealed", entrypoint, 1, entrypoint, MODULE.BACKEND))
                    self.assertRegex(launch["invocation"], "^[0-9a-f]{32}$")
                    self.assertIn("bound_at", launch)
                    self.assertEqual(run([*helper, "match", str(path), record["task"]["issue"]], check=False).returncode, 5)
                # Non-interactive manual runs are never recorded as human-triggered.
                self.assertEqual(status(manual_wt)["launches"][-1]["provenance"]["trigger"], "unknown")
                self.assertEqual(status(pulse_wt)["launches"][-1]["provenance"]["trigger"], "scheduled")

                # The unchanged archive/cleanup pipeline decides for the manual generation.
                guard = str(HELPER.parent / "audit-worktree-removal-helper.sh")
                (manual_wt / "saved.txt").write_text("manual worker output\n")
                run(["git", "-C", str(manual_wt), "add", "saved.txt"])
                register_repository(home, repo)
                archived = run(["bash", "-c", 'set -e; source "$1"; archive_worktree_path_recoverably "$2" fixture fixture; '
                                'archive="$WORKTREE_RECOVERABLE_ARCHIVE_PATH"; '
                                'remove_archived_worktree_path "$2" "$archive" fixture fixture fixture false true; '
                                'printf "%s\\n" "$archive"', "_", guard, str(manual_wt)], timeout=180)
                archive = Path(archived.stdout.strip().splitlines()[-1])
                self.assertFalse(manual_wt.exists())
                # The receipt outlives the source: the archive still verifies.
                run(["bash", str(HELPER.parent / "worktree-archive-helper.sh"), "verify", str(archive)])
                run([*helper, "proof", str(manual_wt), record["identity"]["source_inode"]])
            finally:
                for path in (pulse_wt, manual_wt, duplicate):
                    result = run([*helper, "status", str(path)], check=False)
                    for launch in json.loads(result.stdout).get("launches", []) if result.returncode == 0 else []:
                        run(["systemctl", "--user", "stop", launch["unit"]], check=False)
                        run(["systemctl", "--user", "reset-failed", launch["unit"]], check=False)
                    run(["git", "-C", str(repo), "worktree", "remove", "--force", str(path)], check=False)


class IdlePolicyTests(unittest.TestCase):
    def setUp(self):
        self.connection = sqlite3.connect(":memory:")
        self.addCleanup(self.connection.close)
        self.connection.execute("CREATE TABLE worktree_owners (worktree_path TEXT PRIMARY KEY, owner_pid INTEGER, task_id TEXT, owner_session TEXT)")
        MODULE.initialize(self.connection)
        self.record = {"schema": 1, "manager": "pulse", "state": "created",
                       "generation": "fixture-generation", "launches": [],
                       "identity": {"path": "/fixture", "source_inode": "1:2"}}
        self.policy = MODULE.idle_policy

    def observe(self, wall=100000, monotonic=100000, boot="boot"):
        with patch.object(self.policy.time, "time", return_value=wall), \
                patch.object(self.policy.time, "monotonic", return_value=monotonic):
            self.policy.observe(self.connection, self.record, boot, MODULE.idle_quiescence)

    def elapsed(self, wall, monotonic, boot="boot"):
        with patch.object(self.policy.time, "time", return_value=wall), \
                patch.object(self.policy.time, "monotonic", return_value=monotonic):
            self.policy.require_elapsed(self.record, boot)

    def test_exact_boundary_and_observing_does_not_seal(self):
        self.observe()
        self.assertEqual(self.record["state"], "created")
        with self.assertRaises(ValueError):
            self.elapsed(186399, 186399)
        self.observe(186400, 186400)
        self.assertEqual(self.record["idle"]["since"], 100000)
        self.elapsed(186400, 186400)

    def test_configured_window_cannot_shorten_floor_or_bypass_either_clock(self):
        self.observe()
        with patch.object(self.policy.time, "time", return_value=272800), \
                patch.object(self.policy.time, "monotonic", return_value=186400):
            self.policy.require_elapsed(self.record, "boot", 86400)
            for minimum in (0, 86399, True, 172800):
                with self.subTest(minimum=minimum), self.assertRaises(ValueError):
                    self.policy.require_elapsed(self.record, "boot", minimum)
        with patch.object(self.policy.time, "time", return_value=272800), \
                patch.object(self.policy.time, "monotonic", return_value=272800):
            self.policy.require_elapsed(self.record, "boot", 172800)

    def test_clock_jumps_and_reboot_cannot_accelerate_expiry(self):
        self.observe()
        for wall, monotonic, boot in ((900000, 100001, "boot"),
                                      (99999, 186400, "boot"),
                                      (186400, 99999, "boot"),
                                      (186400, 186400, "new-boot")):
            with self.subTest(wall=wall, monotonic=monotonic, boot=boot), self.assertRaises(ValueError):
                self.elapsed(wall, monotonic, boot)
        self.observe(186400, 1, "new-boot")
        self.assertEqual(self.record["idle"]["monotonic_since"], 1)
        with self.assertRaises(ValueError):
            self.elapsed(186400, 1, "new-boot")

    def test_owner_insert_update_delete_reset_idle_in_existing_registry(self):
        for statement in ("INSERT INTO worktree_owners VALUES ('/fixture', 123, '', '')",
                          "UPDATE worktree_owners SET owner_pid = 456 WHERE worktree_path = '/fixture'",
                          "DELETE FROM worktree_owners WHERE worktree_path = '/fixture'"):
            self.record["idle"] = {"since": 100000}
            MODULE.save(self.connection, self.record)
            self.connection.execute(statement)
            self.record = MODULE.load(self.connection, "/fixture")
            self.assertNotIn("idle", self.record)
        self.assertEqual(self.record["ownership_epoch"], 3)

    def test_failed_observation_commits_invalidation(self):
        self.observe()
        MODULE.save(self.connection, self.record)
        self.connection.commit()
        self.connection.execute("BEGIN IMMEDIATE")
        with patch.object(MODULE, "boot_id", return_value="boot"), \
                patch.object(MODULE, "idle_quiescence", side_effect=ValueError("evidence unavailable")), \
                self.assertRaises(ValueError):
            MODULE.observe_idle(self.connection, self.record)
        self.assertFalse(self.connection.in_transaction)
        self.assertNotIn("idle", MODULE.load(self.connection, "/fixture"))

    def test_sealed_cleanup_owner_mutations_also_reset_idle(self):
        self.observe()
        self.record["state"] = "sealed"
        MODULE.save(self.connection, self.record)
        self.connection.execute("INSERT INTO worktree_owners VALUES ('/fixture', 123, 'worktree-removal', 'cleanup:123')")
        record = MODULE.load(self.connection, "/fixture")
        self.assertNotIn("idle", record)
        self.assertEqual(record["ownership_epoch"], 1)

    def test_readiness_checks_live_ownership(self):
        self.observe()
        self.connection.execute("INSERT INTO worktree_owners VALUES ('/fixture', ?, '', '')", (os.getpid(),))
        with patch.object(MODULE, "verify_identity"), self.assertRaisesRegex(ValueError, "owner remains alive"):
            MODULE.inspect_record(self.record, Path("/fixture"), "idle-ready", [], self.connection)

    def test_reservation_resets_idle_before_admission(self):
        self.observe()
        with patch.object(MODULE, "boot_id", return_value="boot"):
            MODULE.reserve(self.record, "aidevops-worker-next")
        self.assertNotIn("idle", self.record)
        with self.assertRaises(ValueError):
            self.observe()

    def test_live_or_inaccessible_owner_cannot_start_idle(self):
        self.connection.execute("INSERT INTO worktree_owners VALUES ('/fixture', ?, '', '')", (os.getpid(),))
        with self.assertRaises(ValueError):
            self.observe()
        with patch.object(self.policy.os, "kill", side_effect=PermissionError), self.assertRaises(PermissionError):
            self.observe()
        self.assertNotIn("idle", self.record)

    def test_corrupt_timestamps_and_generation_fail_closed(self):
        self.observe()
        for invalid in (None, True, -1, float("-inf"), float("nan"), "100000"):
            self.record["idle"]["since"] = invalid
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                self.elapsed(186400, 186400)
        self.observe()
        self.record["generation"] = "replacement"
        with self.assertRaises(ValueError):
            self.elapsed(186400, 186400)

    def test_sealed_receipt_is_not_fresh_quiescence_after_reboot(self):
        self.record.update(state="sealed", launches=[{"boot_id": "old-boot", "invocation": "a" * 32}])
        with patch.object(MODULE, "boot_id", return_value="new-boot"), self.assertRaises(ValueError):
            self.observe(186400, 1, "new-boot")
        self.assertNotIn("idle", self.record)


class OwnerUnavailableLaunchTests(unittest.TestCase):
    OLD_BOOT = "11111111-1111-1111-1111-111111111111"
    NEW_BOOT = "22222222-2222-2222-2222-222222222222"

    def test_observe_records_boot_id_and_owner_start_before_cgroup_failure(self):
        owner = MODULE.owner_lifetime
        with patch.object(owner, "boot_id", return_value=self.OLD_BOOT), \
                patch.object(owner, "process_identity", return_value="98765"), \
                patch.object(owner, "inode", side_effect=OSError("no cgroup")):
            obs = owner.observe(4242, "ses_1")
        self.assertEqual(obs["evidence"], "unavailable")
        self.assertEqual(obs["reason"], "owner-descendant-evidence-unavailable")
        self.assertEqual(obs["boot_id"], self.OLD_BOOT)
        self.assertEqual(obs["owner_start"], "98765")

        with patch.object(owner, "boot_id", return_value=self.OLD_BOOT), \
                patch.object(owner, "process_identity", side_effect=FileNotFoundError):
            obs_dead = owner.observe(4242, "ses_2")
        self.assertEqual(obs_dead["evidence"], "unavailable")
        self.assertEqual(obs_dead["reason"], "owner-descendant-evidence-unavailable")
        self.assertEqual(obs_dead["boot_id"], self.OLD_BOOT)
        self.assertNotIn("owner_start", obs_dead)

    def test_unavailable_launch_with_boot_id_reconciles_and_seals_after_reboot(self):
        owner = MODULE.owner_lifetime
        reconcile_mod = MODULE.process_reconciliation
        record = {
            "schema": 1, "manager": owner.MANAGER, "state": "running",
            "admission_epoch": 2, "observed_admission_epoch": 2,
            "identity": {"path": "/fixture", "source_inode": "1:2"},
            "launches": [
                {"kind": owner.KIND, "evidence": "unavailable", "owner_pid": 4242,
                 "owner_start": "98765", "boot_id": self.OLD_BOOT, "observed_at": time.time() - 60,
                 "reason": "owner-descendant-evidence-unavailable"},
                {"kind": owner.KIND, "evidence": "unavailable", "owner_pid": 4243,
                 "boot_id": self.OLD_BOOT, "observed_at": time.time() - 60,
                 "reason": "owner-descendant-evidence-unavailable"},
            ],
        }
        # Same boot: live matching PID stays active; launch without owner_start stays unknown.
        with patch.object(owner, "boot_id", return_value=self.OLD_BOOT), \
                patch.object(owner, "process_identity", return_value="98765"):
            counts = reconcile_mod.reconcile(record)
            self.assertEqual(counts, {"finished": 0, "active": 1, "unknown": 1})
            with self.assertRaisesRegex(ValueError, "recorded process is not reconciled as finished"):
                MODULE.seal(record)

        # Forged same-boot pid-absent completion without owner_start must be rejected.
        forged = dict(record["launches"][1], process_completion={
            "schema": 1, "identity": reconcile_mod.identity(record["launches"][1]),
            "reason": "pid-absent", "observed_at": time.time() - 1,
        })
        self.assertFalse(reconcile_mod.finished(forged))

        # After reboot: both launches reconcile via previous-boot and seal/proof succeed.
        with patch.object(owner, "boot_id", return_value=self.NEW_BOOT):
            counts = reconcile_mod.reconcile(record)
            self.assertEqual(counts, {"finished": 2, "active": 0, "unknown": 0})
            self.assertEqual([item["process_completion"]["reason"] for item in record["launches"]],
                             ["previous-boot", "previous-boot"])
            MODULE.seal(record)
            self.assertEqual(record["state"], "sealed")
            MODULE.proof(record, "1:2", fresh=True)

    def test_bootless_historical_launch_stays_unknown_in_automatic_reconcile(self):
        owner = MODULE.owner_lifetime
        reconcile_mod = MODULE.process_reconciliation
        record = {
            "schema": 1, "manager": owner.MANAGER, "state": "running",
            "admission_epoch": 2, "observed_admission_epoch": 2,
            "identity": {"path": "/fixture", "source_inode": "1:2"},
            "launches": [
                {"kind": owner.KIND, "evidence": "unavailable", "owner_pid": 4242,
                 "observed_at": time.time() - 30 * 86400,
                 "reason": "owner-descendant-evidence-unavailable"},
            ],
        }
        with patch.object(owner, "boot_id", return_value=self.NEW_BOOT):
            self.assertEqual(reconcile_mod.reconcile(record), {"finished": 0, "active": 0, "unknown": 1})
            with self.assertRaisesRegex(ValueError, "recorded process is not reconciled as finished"):
                MODULE.seal(record)


if __name__ == "__main__":
    unittest.main()
