"""Temporary backlog cleanup contract, using disposable worktrees only."""

from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import subprocess  # nosec B404 # disposable fixture process, fixed argv
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
from uuid import uuid4

from tests import test_retirement as fixtures
from worker_lifecycle import cleanup as admission_cleanup
from worker_lifecycle import legacy_cleanup as legacy
from worker_lifecycle.admission import AdmissionRegistry
from worker_lifecycle.archive_path import validate_archive_path
from worker_lifecycle.enrollment import _git_directory
from worker_lifecycle.filesystem import FilesystemValidationError
from worker_lifecycle.process import ObservationUnavailable, ProcessObservation
from worker_lifecycle.retirement_containers import REMOVED
from worker_lifecycle.runtime import adapter_for


class DiscoveryBudgetContract(unittest.TestCase):
    def test_timeout_preserves_processing_time_and_rotates_sources(self):
        from types import SimpleNamespace
        from worker_lifecycle import legacy_discovery as discovery

        clock = [0.0]
        probes = []

        def probe(command, timeout):
            probes.append(command[2])
            if command[2] == "/a":
                self.assertEqual(timeout, 15)
                clock[0] += timeout
                raise subprocess.TimeoutExpired(command, timeout)
            return "worktree /main\0worktree /healthy\0"

        with tempfile.TemporaryDirectory() as directory, \
                patch.object(discovery, "managed_root", return_value=Path("/z")), \
                patch.object(discovery, "_directories", return_value=[]), \
                patch.object(discovery, "native_git", return_value="/git"), \
                patch.object(discovery, "time", SimpleNamespace(monotonic=lambda: clock[0])), \
                patch.object(discovery, "_run", side_effect=probe):
            store = SimpleNamespace(directory=Path(directory).resolve())
            existing = [{"path": "/known", "last_event": 1}]
            items, errors = discovery.discover(existing, ["/a", "/b"], 15, store)
            self.assertEqual(items, existing)
            self.assertEqual(errors[0]["reason"], "TimeoutExpired")
            self.assertLess(clock[0], 30)
            items, _ = discovery.discover([], ["/a", "/b"], 30, store)
            self.assertEqual(probes, ["/a", "/b", "/a"])
            self.assertEqual([item["path"] for item in items], ["/healthy"])

    def test_tail_budget_timeout_retries_with_full_slice_next_pass(self):
        from types import SimpleNamespace
        from worker_lifecycle import legacy_discovery as discovery

        clock = [0.0]
        timeouts = []

        def probe(command, timeout):
            timeouts.append((command[2], timeout))
            if timeout < 6:
                clock[0] += timeout
                raise subprocess.TimeoutExpired(command, timeout)
            clock[0] += 6
            return f"worktree /main\0worktree {command[2]}-tree\0"

        with tempfile.TemporaryDirectory() as directory, \
                patch.object(discovery, "managed_root", return_value=Path("/z")), \
                patch.object(discovery, "_directories", return_value=[]), \
                patch.object(discovery, "native_git", return_value="/git"), \
                patch.object(discovery, "time", SimpleNamespace(monotonic=lambda: clock[0])), \
                patch.object(discovery, "_run", side_effect=probe):
            store = SimpleNamespace(directory=Path(directory).resolve())
            items, errors = discovery.discover([], ["/a", "/b"], 10, store)
            self.assertEqual([item["path"] for item in items], ["/a-tree"])
            self.assertEqual(errors[0]["reason"], "TimeoutExpired")
            items, _ = discovery.discover([], ["/a", "/b"], clock[0] + 10, store)
            self.assertEqual([item["path"] for item in items], ["/b-tree"])
            self.assertEqual(timeouts[:3], [("/a", 10.0), ("/b", 4.0), ("/b", 10.0)])


class ArchiveRootContract(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.parent = Path(temporary.name).resolve()
        self.root = self.parent / "archives"

    def test_missing_root_is_not_created(self):
        with self.assertRaisesRegex(ValueError, "archive-path-unavailable"):
            validate_archive_path(self.root)
        self.assertFalse(self.root.exists())

    def test_validation_does_not_change_contents_or_permissions(self):
        self.root.mkdir(mode=0o755)
        self.root.chmod(0o755)
        payload = self.root / "keep"
        payload.write_text("recovery evidence")
        payload.chmod(0o644)
        parent_mode = self.parent.stat().st_mode
        validate_archive_path(self.root)
        self.assertEqual(self.root.stat().st_mode & 0o777, 0o755)
        self.assertEqual(payload.stat().st_mode & 0o777, 0o644)
        self.assertEqual(payload.read_text(), "recovery evidence")
        self.assertEqual(self.parent.stat().st_mode, parent_mode)

    def test_unowned_or_externally_writable_root_is_not_adopted(self):
        self.root.mkdir(mode=0o755)
        self.root.chmod(0o755)
        with patch("worker_lifecycle.archive_path.os.getuid", return_value=os.getuid() + 1):
            with self.assertRaisesRegex(ValueError, "archive-path-wrong-owner"):
                validate_archive_path(self.root)
        self.assertEqual(self.root.stat().st_mode & 0o777, 0o755)
        self.root.chmod(0o777)
        with self.assertRaisesRegex(ValueError, "archive-path-externally-writable"):
            validate_archive_path(self.root)
        self.assertEqual(self.root.stat().st_mode & 0o777, 0o777)

    def test_links_and_files_fail_with_path_without_chmod(self):
        destination = self.parent / "destination"
        destination.mkdir(mode=0o755)
        destination.chmod(0o755)
        self.root.symlink_to(destination, target_is_directory=True)
        for target in (self.root, self.root / "nested"):
            with self.assertRaises(FilesystemValidationError) as raised:
                validate_archive_path(target)
            self.assertEqual(raised.exception.path, self.root)
        self.assertEqual(destination.stat().st_mode & 0o777, 0o755)
        self.assertFalse((destination / "nested").exists())
        self.root.unlink()
        self.root.write_text("not a directory")
        with self.assertRaisesRegex(ValueError, "archive-path-unavailable"):
            validate_archive_path(self.root)

    def test_intermediate_directory_and_archive_privacy(self):
        archive = self.root / "repo" / "unattributed" / "capture"
        archive.mkdir(mode=0o700, parents=True)
        self.root.chmod(0o755)
        validate_archive_path(self.root, archive)
        archive.parent.chmod(0o777)
        with self.assertRaisesRegex(ValueError, "archive-path-externally-writable"):
            validate_archive_path(self.root, archive)
        archive.parent.chmod(0o755)
        archive.chmod(0o755)
        with self.assertRaisesRegex(ValueError, "archive-directory-not-private"):
            validate_archive_path(self.root, archive)

    def test_writable_ancestor_above_root_is_rejected(self):
        self.root.mkdir(mode=0o755)
        self.parent.chmod(0o777)
        with self.assertRaisesRegex(ValueError, "archive-path-externally-writable"):
            validate_archive_path(self.root)


class LegacyCleanupContract(unittest.TestCase):
    git = fixtures.RetirementContract.git

    def setUp(self):
        fixtures.RetirementContract.setUp(self)
        self.scan_root = self.root / "_worktrees"
        self.scan_root.mkdir()
        environment = patch.dict(os.environ, {"AIDEVOPS_WORKTREE_BASE_DIR": str(self.scan_root)})
        environment.start()
        self.addCleanup(environment.stop)
        self.git("worktree", "add", "-q", "--detach", str(self.target))
        (self.target / "work.txt").write_text("unfinished work\n")
        (self.target / ".gitignore").write_text("*.ignored\n")
        (self.target / "private.ignored").write_text("not in archive")
        self.config = self.root / "repos.json"
        self.config.write_text(json.dumps({"initialized_repos": [
            {"path": str(self.repo), "slug": "fixture/repository"},
        ]}))
        self.owner = subprocess.Popen(  # nosec B603 # fixed disposable process
            [sys.executable, "-E", "-s", "-B", "-c", "import time; time.sleep(300)"],
        )
        self.addCleanup(self.stop_owner)
        identity = adapter_for(self.store.installation_id()).capture(self.owner.pid)
        self.store.register_attempt(
            str(uuid4()), identity, str(uuid4()), str(self.target),
        )

    def stop_owner(self):
        if self.owner.poll() is None:
            self.owner.terminate()
        self.owner.wait(timeout=10)

    def cleanup(self, **options):
        arguments = dict(apply=True, min_age=0, budget=120)
        arguments.update(options)
        return legacy.run(self.store, self.config, self.output, **arguments)

    def test_writer_release_preserves_body_errors_while_another_writer_is_busy(self):
        """Archive failures and interrupts escape unchanged without reacquiring a writer."""
        errors = (ValueError("archive-fingerprint-missing"),
                  subprocess.CalledProcessError(1, ["fixture-archive"]), KeyboardInterrupt())
        for error in errors:
            with self.subTest(error=type(error).__name__):
                blocker = self.store._connect()
                try:
                    with self.assertRaises(type(error)) as raised:
                        with self.store.connection(write=True) as connection:
                            with legacy.writer_released(connection):
                                blocker.execute("BEGIN IMMEDIATE")
                                raise error
                    self.assertIs(raised.exception, error)
                    self.assertTrue(self.target.exists())
                finally:
                    blocker.rollback()
                    blocker.close()

    def test_archive_capture_does_not_block_unrelated_admission(self):
        """Archive capture and verification allow independent admission with replay safety."""
        self.stop_owner()
        other = self.root / "admission-target"
        other.mkdir()
        generation, run = str(uuid4()), str(uuid4())
        admissions = AdmissionRegistry(self.store)
        admissions.open_generation(str(uuid4()), generation, other)
        identity = adapter_for(self.store.installation_id()).capture(os.getpid())
        helper = legacy._helper
        verify = legacy.verify_preservation
        acknowledged = []
        verification_runs = []

        def during_capture(*arguments):
            """Admit an unrelated run while the real capture helper executes."""
            if arguments[0] == "archive":
                # A second real SQLite connection competes with cleanup's writer.
                acknowledged.append(admissions.admit(run, identity, generation, str(other)))
            return helper(*arguments)

        def during_verification(*arguments):
            """Exercise fresh admission during both archive-verification stages."""
            candidate = str(uuid4())
            self.assertTrue(admissions.admit(candidate, identity, generation, str(other)))
            verification_runs.append(candidate)
            return verify(*arguments)

        with patch.object(legacy, "_helper", side_effect=during_capture), \
                patch.object(legacy, "verify_preservation", side_effect=during_verification):
            result = self.cleanup()
        self.assertEqual(acknowledged, [True], result)
        self.assertEqual(len(verification_runs), 2)
        self.assertEqual(result["retired"], 1, result)
        self.assertFalse(admissions.admit(run, identity, generation, str(other)))

    def test_archive_capture_rechecks_new_writer_before_removal(self):
        """Enrollment during capture prevents the cleanup source from being removed."""
        self.stop_owner()
        generation = str(uuid4())
        helper = legacy._helper

        def during_capture(*arguments):
            """Enroll the source before the capture returns to writer revalidation."""
            if arguments[0] == "archive":
                AdmissionRegistry(self.store).open_generation(str(uuid4()), generation, self.target)
            return helper(*arguments)

        with patch.object(legacy, "_helper", side_effect=during_capture):
            result = self.cleanup()
        self.assertEqual(result["retired"], 0, result)
        self.assertTrue(self.target.exists())
        self.assertIn("registered-writers-changed", json.dumps(result))
        with self.store.connection() as connection:
            row = connection.execute(
                "SELECT state FROM generation_admissions WHERE generation_id=?", (generation,),
            ).fetchone()
        self.assertEqual(row["state"], "open")

    def test_finish_verification_rechecks_new_writer_before_move(self):
        """Enrollment during final verification stops cleanup before native movement."""
        self.stop_owner()
        generation = str(uuid4())
        verify = legacy.verify_preservation
        calls = []

        def during_verification(*arguments):
            """Introduce a new source enrollment during the second verification call."""
            calls.append(True)
            if len(calls) == 2:
                AdmissionRegistry(self.store).open_generation(str(uuid4()), generation, self.target)
            return verify(*arguments)

        with patch.object(legacy, "verify_preservation", side_effect=during_verification):
            result = self.cleanup()
        self.assertEqual(len(calls), 2)
        self.assertEqual(result["retired"], 0, result)
        self.assertTrue(self.target.exists())
        self.assertIn("registered-writers-changed", json.dumps(result))

    def test_archive_writer_reacquisition_failure_retains_source_and_retries(self):
        """Failed writer reacquisition records no retirement and permits a safe retry."""
        self.stop_owner()
        helper = legacy._helper
        blocker = self.store._connect()

        def block_after_capture(*arguments):
            """Keep an independent writer busy after the capture has succeeded."""
            archive = helper(*arguments)
            if arguments[0] == "archive":
                blocker.execute("BEGIN IMMEDIATE")
            return archive

        try:
            with patch.dict(os.environ, {"AIDEVOPS_LIFECYCLE_BUSY_TIMEOUT_SECONDS": "0.2"}), \
                    patch.object(legacy, "_helper", side_effect=block_after_capture):
                result = self.cleanup()
            self.assertEqual(result["retired"], 0, result)
            self.assertTrue(self.target.exists())
            self.assertIn('"category": "contention"', json.dumps(result))
            with self.store.connection() as connection:
                operation = legacy.operation_id(self.store, str(self.target))
                for phase in ("archive", "plan", "retired"):
                    self.assertIsNone(legacy.receipt(connection, operation, phase))
        finally:
            blocker.rollback()
            blocker.close()
        retried = self.cleanup()
        self.assertEqual(retried["retired"], 1, retried)

    def test_archive_remove_retry_and_ignored_exclusion(self):
        self.stop_owner()
        self.output.mkdir(mode=0o755, exist_ok=True)
        self.output.chmod(0o755)
        before = self.store.summary()
        preview = self.cleanup(apply=False)
        self.assertEqual(preview["eligible"], 1, preview)
        self.assertEqual(self.store.summary(), before)
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o755)
        result = self.cleanup()
        self.assertEqual(result["retired"], 1, result)
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o755)
        self.assertFalse(self.target.exists())
        with self.store.connection() as connection:
            self.assertEqual(connection.execute(
                "SELECT count(*) FROM generation_admissions"
            ).fetchone()[0], 0)
            archives = [json.loads(row[0]) for row in connection.execute(
                "SELECT payload FROM events"
            ) if json.loads(row[0]).get("type") == "legacy-worktree-archive"]
        restored = self.root / "restored"
        legacy._helper("restore", archives[0]["archive"], "--target", str(restored),
                       "--verification-copy")
        self.assertEqual((restored / "work.txt").read_text(), "unfinished work\n")
        self.assertFalse((restored / "private.ignored").exists())
        self.target.mkdir()
        (self.target / "replacement").write_text("keep")
        again = self.cleanup()
        self.assertEqual(again["results"][0]["status"], "already-retired")
        self.assertEqual((self.target / "replacement").read_text(), "keep")

    def test_group_writable_caller_umask_keeps_new_archives_private(self):
        self.stop_owner()
        previous = os.umask(0o002)
        try:
            result = self.cleanup()
            self.assertEqual(os.umask(0o002), 0o002)
        finally:
            os.umask(previous)
        self.assertEqual(result["retired"], 1, result)
        self.assertFalse(self.target.exists())
        with self.store.connection() as connection:
            archives = [json.loads(row[0]) for row in connection.execute(
                "SELECT payload FROM events"
            ) if json.loads(row[0]).get("type") == "legacy-worktree-archive"]
        archive = Path(archives[0]["archive"])
        self.assertEqual(archive.parent.stat().st_mode & 0o777, 0o700)
        self.assertEqual(archive.stat().st_mode & 0o777, 0o700)

    def test_alive_and_recent_sources_remain(self):
        result = self.cleanup()
        self.assertEqual(result["results"][0]["reason"], "process-alive")
        self.stop_owner()
        result = self.cleanup(min_age=3600)
        self.assertEqual(result["results"][0]["reason"], "too-recent")
        self.assertTrue(self.target.exists())

    def test_discovers_unregistered_git_and_unregistered_directory_without_writes(self):
        outside = self.root / "outside registry\nworktree"
        self.git("worktree", "add", "-q", "--detach", str(outside))
        orphan = self.scan_root / "orphan"
        orphan.mkdir()
        (orphan / "keep").write_text("unregistered data")
        link = self.scan_root / "alias"
        link.symlink_to(outside, target_is_directory=True)
        before = self.store.summary()
        archives = list(self.output.iterdir())
        report = self.cleanup(apply=False)
        results = {row["path"]: row for row in report["results"]}
        self.assertEqual(results[str(outside)]["reason"], "outside-managed-worktree-base")
        self.assertIn(str(orphan), results)
        self.assertEqual(results[str(link)]["reason"], "noncanonical-path")
        self.assertNotIn(str(self.repo), results)
        self.assertEqual(len(results), 4)
        self.assertFalse(report["incomplete"])
        self.assertEqual(self.store.summary(), before)
        self.assertEqual(list(self.output.iterdir()), archives)
        self.assertEqual((orphan / "keep").read_text(), "unregistered data")

    def test_confirmed_unrecorded_source_archives_retires_and_restores(self):
        outside = self.root / "unrecorded"
        self.git("worktree", "add", "-q", "--detach", str(outside))
        (outside / "keep.txt").write_text("legacy work")
        (outside / ".gitignore").write_text("*.ignored\n")
        (outside / "private.ignored").write_text("excluded")
        before = self.store.summary()
        options = {"confirmed_paths": (str(outside),)}
        preview = self.cleanup(apply=False, **options)
        self.assertEqual(preview["eligible"], 1, preview)
        self.assertEqual(self.store.summary(), before)
        result = self.cleanup(**options)
        self.assertEqual(result["retired"], 1, result)
        self.assertEqual(result["paths"], 1)
        self.assertTrue(self.target.exists())
        self.assertFalse(outside.exists())
        with self.store.connection() as connection:
            self.assertIsNone(connection.execute(
                "SELECT 1 FROM generations WHERE path=?", (str(outside),),
            ).fetchone())
            operation = legacy.operation_id(self.store, str(outside))
            archive = legacy.receipt(connection, operation, "archive")
        self.assertTrue(archive["operator_confirmed"])
        restored = self.root / "operator-restored"
        legacy._helper("restore", archive["archive"], "--target", str(restored),
                       "--verification-copy")
        self.assertEqual((restored / "keep.txt").read_text(), "legacy work")
        self.assertFalse((restored / "private.ignored").exists())

    def test_operator_confirmation_does_not_override_alive_or_modern(self):
        options = {"confirmed_paths": (str(self.target),)}
        result = self.cleanup(**options)
        self.assertEqual(result["results"][0]["reason"], "process-alive")
        adapter = adapter_for(self.store.installation_id())
        native = adapter.observe

        def observed(identity):
            if identity.pid == self.owner.pid:
                return ProcessObservation("unknown", "fixture")
            return native(identity)

        with patch.object(type(adapter), "observe", side_effect=observed):
            result = self.cleanup(**options)
        self.assertEqual(result["results"][0]["reason"], "process-unknown")
        self.stop_owner()
        AdmissionRegistry(self.store).open_generation(
            str(uuid4()), str(uuid4()), self.target,
        )
        result = self.cleanup(**options)
        self.assertEqual(result["results"][0]["reason"], "outside-managed-worktree-base")
        self.assertTrue(self.target.exists())

    def test_confirmed_alias_keeps_recorded_owner_and_merged_modern_state(self):
        outside = self.root / "alias-target"
        self.git("worktree", "add", "-q", "--detach", str(outside))
        alias = self.root / "registered-alias"
        alias.symlink_to(outside, target_is_directory=True)
        identity = adapter_for(self.store.installation_id()).capture(self.owner.pid)
        self.store.register_attempt(str(uuid4()), identity, str(uuid4()), str(alias))
        options = {"confirmed_paths": (str(outside),)}
        result = self.cleanup(apply=False, **options)
        self.assertEqual(result["results"][0].get("reason"), "process-alive", result)
        self.assertTrue(outside.exists())
        self.stop_owner()
        AdmissionRegistry(self.store).open_generation(
            str(uuid4()), str(uuid4()), outside,
        )
        result = self.cleanup(**options)
        self.assertEqual(result["results"][0]["reason"], "outside-managed-worktree-base")
        with self.store.connection() as connection:
            item = next(row for row in legacy.inventory(connection)
                        if row["path"] == str(outside))
        self.assertEqual(len(item["generations"]), 2)
        self.assertEqual(len(item["runs"]), 1)
        self.assertTrue(item["unbound"])
        self.assertTrue(item["modern"])
        self.assertTrue(outside.exists())

    def test_confirmed_no_checkout_source_does_not_require_index_file(self):
        outside = self.root / "no-checkout"
        self.git("worktree", "add", "-q", "--detach", "--no-checkout", str(outside))
        admin = _git_directory(outside)
        self.assertFalse((admin / "index").exists())
        native = legacy._git

        def checked(*arguments):
            if "move" in arguments or "remove" in arguments:
                self.assertFalse((admin / "index").exists())
            return native(*arguments)

        with patch.object(legacy, "_git", side_effect=checked):
            result = self.cleanup(confirmed_paths=(str(outside),))
        self.assertEqual(result["retired"], 1, result)
        self.assertFalse(outside.exists())
        with self.store.connection() as connection:
            operation = legacy.operation_id(self.store, str(outside))
            archive = legacy.receipt(connection, operation, "archive")
        restored = self.root / "no-checkout-restored"
        legacy._helper("restore", archive["archive"], "--target", str(restored),
                       "--verification-copy")
        self.assertEqual(legacy._git("-C", str(restored), "ls-files", "--stage"), "")
        self.assertEqual(legacy._git("-C", str(restored), "ls-files", "--others",
                                    "--exclude-standard"), "")

    def test_operator_archive_only_retry_requires_confirmation(self):
        self.stop_owner()
        checkpoint = legacy.checkpoint

        def interrupted(store, connection, operation, phase, payload):
            checkpoint(store, connection, operation, phase, payload)
            if phase == "archive":
                raise OSError("fixture interruption after archive receipt")

        options = {"confirmed_paths": (str(self.target),)}
        with patch.object(legacy, "checkpoint", side_effect=interrupted):
            result = self.cleanup(**options)
        self.assertEqual(result["retired"], 0)
        for apply in (False, True):
            result = self.cleanup(apply=apply)
            self.assertEqual(result["results"][0]["reason"],
                             "operator-confirmation-required")
            self.assertTrue(self.target.exists())
        result = self.cleanup(**options)
        self.assertEqual(result["retired"], 1, result)

    def test_operator_plan_needs_confirmation_again_after_interruption(self):
        self.stop_owner()
        native = legacy._git

        def interrupted(*arguments):
            value = native(*arguments)
            if "move" in arguments:
                raise OSError("fixture interruption")
            return value

        options = {"confirmed_paths": (str(self.target),)}
        with patch.object(legacy, "_git", side_effect=interrupted):
            result = self.cleanup(**options)
        self.assertEqual(result["retired"], 0)
        result = self.cleanup()
        row = next(row for row in result["results"] if row["path"] == str(self.target))
        self.assertEqual(row["reason"], "operator-confirmation-required")
        self.target.mkdir()
        (self.target / "replacement").write_text("keep")
        result = self.cleanup(**options)
        self.assertEqual(result["retired"], 1, result)
        self.assertEqual((self.target / "replacement").read_text(), "keep")

    def test_discovery_errors_are_reported_without_hiding_other_sources(self):
        from worker_lifecycle import legacy_discovery
        with patch.object(legacy_discovery, "_registered", side_effect=OSError("unavailable")):
            report = self.cleanup(apply=False)
        self.assertTrue(report["incomplete"])
        self.assertEqual(len(report["discovery_errors"]), 1)
        self.assertEqual(report["results"][0]["reason"], "process-alive")

    def test_budget_includes_discovery(self):
        """GH#38158: discovery that exhausts the budget starts no item."""
        from types import SimpleNamespace
        from worker_lifecycle import legacy_runner
        clock = [1000.0]
        native = legacy_runner.discover

        def slow(*arguments):
            clock[0] += 5
            return native(*arguments)

        with patch.object(legacy_runner, "time", SimpleNamespace(monotonic=lambda: clock[0])), \
                patch.object(legacy_runner, "discover", side_effect=slow):
            report = self.cleanup(budget=1)
        self.assertEqual((report["examined"], report["paths"]), (0, 1), report)
        self.assertTrue(report["incomplete"])
        self.assertTrue(report["budget_exhausted"])
        self.assertTrue((self.target / "work.txt").exists())

    def test_git_filesystem_and_registry_discovery_are_deduplicated(self):
        self.git("worktree", "move", str(self.target), str(self.scan_root / "registered"))
        moved = self.scan_root / "registered"
        identity = adapter_for(self.store.installation_id()).capture(self.owner.pid)
        self.store.register_attempt(str(uuid4()), identity, str(uuid4()), str(moved))
        report = self.cleanup(apply=False)
        self.assertEqual(sum(row["path"] == str(moved) for row in report["results"]), 1)
        row = next(row for row in report["results"] if row["path"] == str(moved))
        self.assertEqual(row["reason"], "process-alive")

    def test_repeated_archive_failure_is_quarantined_without_starving_others(self):
        self.output.mkdir(mode=0o755, exist_ok=True)
        self.output.chmod(0o755)
        generations = {}
        for name in ("a", "b", "c"):
            path = self.scan_root / name
            path.mkdir()
            generation = str(uuid4())
            AdmissionRegistry(self.store).open_generation(str(uuid4()), generation, path)
            generations[generation] = path
        failing = min(generations)
        seen = []

        def candidate(store, repositories, root, generation, path):
            seen.append(generation)
            if generation == failing:
                raise subprocess.CalledProcessError(
                    1, ["bash", "/helper/worktree-archive-helper.sh", "verify-local", "x"],
                    stderr=b"fatal: unable to access 'https://user:token@host/private.git'\n")
            return {"generation_id": generation, "status": "held"}

        with patch.object(admission_cleanup, "_candidate", side_effect=candidate), \
                patch.object(admission_cleanup, "_pull_request_hold", return_value=None):
            first = admission_cleanup.cleanup_pass(
                self.store, self.config, self.output, limit=1)
            second = admission_cleanup.cleanup_pass(
                self.store, self.config, self.output, limit=1)
            third = admission_cleanup.cleanup_pass(
                self.store, self.config, self.output, limit=2)
        self.assertEqual((first["archive_failed"], first["failed"]), (1, 1))
        row = first["results"][0]
        self.assertTrue(row["quarantined"])
        self.assertEqual(row["command"], "worktree-archive-helper.sh verify-local")
        self.assertEqual(row["stderr_class"], "remote-access-failed")
        self.assertNotIn("token", json.dumps(first))
        # The quarantined generation no longer occupies the front of the run.
        self.assertEqual((second["quarantined"], second["examined"]), (1, 1))
        self.assertNotEqual(second["results"][0]["generation_id"], failing)
        self.assertEqual(third["quarantined"], 1)
        self.assertEqual(seen.count(failing), 1)
        self.assertEqual(len(set(seen) - {failing}), 2)

    def test_modern_generation_is_not_legacy(self):
        self.stop_owner()
        AdmissionRegistry(self.store).open_generation(
            str(uuid4()), str(uuid4()), self.target,
        )
        result = self.cleanup()
        self.assertEqual(result["results"][0]["reason"], "registry-owned")
        self.assertTrue(self.target.exists())

    def test_interrupt_after_move_preserves_replacement(self):
        self.stop_owner()
        native = legacy._git

        def interrupted(*arguments):
            value = native(*arguments)
            if "move" in arguments:
                raise OSError("fixture interruption")
            return value

        with patch.object(legacy, "_git", side_effect=interrupted):
            result = self.cleanup()
        self.assertEqual(result["retired"], 0, result)
        self.assertFalse(self.target.exists())
        self.target.mkdir()
        (self.target / "replacement").write_text("keep")
        configuration = self.config.read_text()
        disabled = json.loads(configuration)
        disabled["initialized_repos"][0]["maintenance"] = False
        self.config.write_text(json.dumps(disabled))
        refused = self.cleanup()
        self.assertEqual(refused["results"][0]["reason"], "repository-scope-changed")
        self.config.write_text(configuration)
        result = self.cleanup()
        self.assertEqual(result["retired"], 1, result)
        self.assertEqual((self.target / "replacement").read_text(), "keep")

    def interrupt_removal(self, late=None):
        """Delete part of the private tree, then fail as a timed-out native removal."""
        self.stop_owner()
        fixtures.age_past_clock_slack()
        native = legacy._git

        def interrupted(*arguments):
            if "remove" in arguments:
                (Path(arguments[-1]) / "work.txt").unlink()
                if late is not None:
                    late(Path(arguments[-1]))
                raise OSError("fixture interruption during removal")
            return native(*arguments)

        with patch.object(legacy, "_git", side_effect=interrupted):
            result = self.cleanup()
        self.assertEqual(result["retired"], 0, result)
        return next(self.root.glob(".legacy-retire-*/tree"))

    def test_interrupted_removal_resumes_with_deletions_only(self):
        self.interrupt_removal()
        result = self.cleanup()
        self.assertEqual(result["retired"], 1, result)
        self.assertEqual(list(self.root.glob(".legacy-retire-*")), [])
        self.assertNotIn(".legacy-retire-", self.git("worktree", "list", "--porcelain"))

    def test_write_after_removal_began_retains_private_tree(self):
        private = self.interrupt_removal(
            lambda tree: (tree / ".gitignore").write_text("late\n"))
        result = self.cleanup()
        self.assertEqual(result["retired"], 0, result)
        self.assertIn("interrupted-removal-content-changed", json.dumps(result["results"]))
        self.assertEqual((private / ".gitignore").read_text(), "late\n")

    def test_interrupted_removal_resumes_after_git_deleted_its_link(self):
        self.interrupt_removal(lambda tree: (tree / ".git").unlink())
        result = self.cleanup()
        self.assertEqual(result["retired"], 1, result)
        self.assertEqual(list(self.root.glob(".legacy-retire-*")), [])

    def test_write_before_removal_was_journaled_retains_private_tree(self):
        native = legacy.checkpoint

        def late(store, connection, operation, phase, payload):
            if phase == "removing":
                tree = next(self.root.glob(".legacy-retire-*/tree"))
                (tree / ".gitignore").write_text("late\n")
            native(store, connection, operation, phase, payload)

        with patch.object(legacy, "checkpoint", side_effect=late):
            private = self.interrupt_removal()
        result = self.cleanup()
        self.assertEqual(result["retired"], 0, result)
        self.assertIn("interrupted-removal-content-changed", json.dumps(result["results"]))
        self.assertEqual((private / ".gitignore").read_text(), "late\n")

    def test_archive_failure_retains_source(self):
        self.stop_owner()
        with patch.object(legacy, "_helper", side_effect=subprocess.SubprocessError):
            result = self.cleanup()
        self.assertEqual(result["retired"], 0, result)
        self.assertTrue((self.target / "work.txt").exists())

    def test_source_drift_after_verification_retains_source(self):
        self.stop_owner()
        verify = legacy.verify_preservation

        def changed(*arguments):
            result = verify(*arguments)
            (self.target / "new-work").write_text("keep")
            return result

        with patch.object(legacy, "verify_preservation", side_effect=changed):
            result = self.cleanup()
        self.assertEqual(result["retired"], 0, result)
        self.assertEqual((self.target / "new-work").read_text(), "keep")

    def test_native_move_holds_and_journaled_removal_releases_writer_lock(self):
        """Move excludes registry writers; the journaled removal does not (GH#38158)."""
        self.stop_owner()
        git = legacy._git
        observed = []

        def checked(*arguments):
            """Probe writer availability immediately before native move and removal."""
            if len(arguments) > 3 and arguments[2] == "worktree" and arguments[3] in ("move", "remove"):
                with closing(sqlite3.connect(self.store.path, timeout=0.01)) as other:
                    try:
                        other.execute("BEGIN IMMEDIATE")
                        other.rollback()
                        observed.append((arguments[3], "available"))
                    except sqlite3.OperationalError:
                        observed.append((arguments[3], "held"))
            return git(*arguments)

        with patch.object(legacy, "_git", side_effect=checked):
            result = self.cleanup()
        self.assertEqual(result["retired"], 1, result)
        self.assertEqual(observed, [("move", "held"), ("remove", "available")])

    def test_unknown_process_is_retained(self):
        adapter = adapter_for(self.store.installation_id())
        native = adapter.observe

        def observed(identity):
            if identity.pid == self.owner.pid:
                return ProcessObservation("unknown", "fixture")
            return native(identity)

        with patch.object(type(adapter), "observe", side_effect=observed):
            result = self.cleanup()
        self.assertEqual(result["results"][0]["reason"], "process-unknown")
        self.assertTrue(self.target.exists())

    def test_unavailable_observation_is_reported_per_path(self):
        adapter = adapter_for(self.store.installation_id())
        native = adapter.observe

        def observed(identity):
            if identity.pid == self.owner.pid:
                raise ObservationUnavailable("fixture-unavailable")
            return native(identity)

        with patch.object(type(adapter), "observe", side_effect=observed):
            result = self.cleanup()
        self.assertEqual(result["results"][0]["reason"], "fixture-unavailable")
        self.assertEqual(result["retired"], 0)
        self.assertTrue(self.target.exists())

    def test_failed_candidate_does_not_starve_next_pass(self):
        another = self.root / "another-worktree"
        self.git("worktree", "add", "-q", "--detach", str(another))
        identity = adapter_for(self.store.installation_id()).capture(self.owner.pid)
        self.store.register_attempt(str(uuid4()), identity, str(uuid4()), str(another))
        self.stop_owner()
        with patch.object(legacy, "_helper", side_effect=subprocess.SubprocessError):
            first = self.cleanup(limit=1)
            second = self.cleanup(limit=1)
        self.assertEqual((first["attempted"], second["attempted"]), (1, 1))
        self.assertNotEqual(first["results"][0]["path"], second["results"][0]["path"])
        self.assertTrue(self.target.exists() and another.exists())

    def test_pulse_runs_backlog_pass_without_admissions(self):
        self.stop_owner()
        config = self.root / ".config" / "aidevops" / "repos.json"
        config.parent.mkdir(parents=True)
        config.write_text(self.config.read_text())
        with self.store.connection(write=True) as connection:
            connection.execute(
                "UPDATE events SET recorded_at="
                "strftime('%Y-%m-%dT%H:%M:%fZ','now','-2 hours')"
            )
        admin = _git_directory(self.target)
        for path in (self.target, admin / "HEAD", admin / "index"):
            os.utime(path, (time.time() - 7200, time.time() - 7200))
        library = (Path(__file__).resolve().parents[2] / "scripts"
                   / "pulse-cleanup-worktree-removal.sh")
        environment = dict(
            os.environ, AIDEVOPS_LIFECYCLE_STATE_DIR=str(self.store.directory),
            AIDEVOPS_WORKTREE_ARCHIVE_ROOT=str(self.output),
        )
        command = ('source "$1"; LOGFILE="$2"; cleanup_worktrees 120; '
                   'printf "%s\\n" "$CLEANUP_WORKTREES_REMOVED_COUNT"')
        result = subprocess.run(  # nosec B603 B607 # fixed shell, fixture-only paths
            ["bash", "-c", command, "fixture", str(library),
             str(self.root / "pulse.log")],
            env=environment, cwd=self.root, capture_output=True, text=True, timeout=120,
            check=True,
        )
        self.assertEqual(result.stdout.strip(), "1", result.stderr)
        self.assertFalse(self.target.exists())
        self.assertIn("Observation-era cleanup: retired=1",
                      (self.root / "pulse.log").read_text())
        self.assertIn("skipped_nondumpable=0", (self.root / "pulse.log").read_text())


class StagingSweepContract(unittest.TestCase):
    """Legacy-only sweep coverage stays outside the registry bundle's test list."""

    setUp = fixtures.RetirementContract.setUp
    git = fixtures.RetirementContract.git
    create = fixtures.RetirementContract.create
    retire = fixtures.RetirementContract.retire
    interrupt_after_move = fixtures.RetirementContract.interrupt_after_move

    def staging_environment(self):
        environment = patch.dict(os.environ, {"AIDEVOPS_WORKTREE_BASE_DIR": str(self.root)})
        environment.start()
        self.addCleanup(environment.stop)

    def sweep(self, repositories, apply=True, deadline=None):
        from worker_lifecycle.legacy_options import CleanupOptions
        from worker_lifecycle.legacy_staging import sweep_staging

        return sweep_staging(
            self.store, repositories, adapter_for(self.store.installation_id()),
            CleanupOptions(self.output, apply=apply, min_age=0),
            time.monotonic() + 120 if deadline is None else deadline,
        )

    def test_staging_sweep_completes_relocated_container_without_rotation(self):
        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        common = self.git("rev-parse", "--path-format=absolute", "--git-common-dir")
        results = self.sweep({common: ("fixture/repository", "main")})
        self.assertEqual([result["status"] for result in results], ["retired"], results)
        self.assertEqual(list(self.root.glob(".lifecycle-retire-*")), [])
        self.assertNotIn(".lifecycle-retire-", self.git("worktree", "list", "--porcelain"))

    def test_staging_sweep_reports_unjournaled_container_without_deleting(self):
        self.staging_environment()
        container = self.root / ".lifecycle-retire-unjournaled"
        (container / "tree").mkdir(parents=True)
        (container / "tree" / "keep.txt").write_text("keep")
        self.assertEqual(self.sweep({}, apply=False), [])
        results = self.sweep({})
        self.assertEqual(results[0]["status"], "needs-operator-review", results)
        self.assertEqual(results[0]["reason"], "staging-container-unjournaled", results)
        self.assertEqual(results[0]["classification"], "terminal", results)
        self.assertEqual((container / "tree" / "keep.txt").read_text(), "keep")

    def test_staging_sweep_preserves_returned_guard_reason(self):
        from worker_lifecycle import legacy_staging

        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        with patch.object(legacy_staging, "retire_worktree", return_value={
                "status": "held", "reason": "fixture-guard"}):
            results = self.sweep({})
        self.assertEqual(results[0]["status"], "held")
        self.assertEqual(results[0]["reason"], "fixture-guard")

    def test_staging_sweep_escalates_refused_container_once_with_recovery(self):
        """GH#41374: a permanently refused retirement is reported once, never silent."""
        from worker_lifecycle import legacy_staging
        from worker_lifecycle.storage import StoreConflict

        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        refusal = StoreConflict("retirement-owner-evidence-changed")
        with patch.object(legacy_staging, "retire_worktree", side_effect=refusal):
            first = self.sweep({})
            second = self.sweep({})
        self.assertEqual(first[0]["status"], "needs-operator-review", first)
        self.assertEqual(first[0]["reason"], "retirement-owner-evidence-changed", first)
        self.assertEqual(first[0]["classification"], "terminal", first)
        self.assertIn("worker-registry.py", first[0]["recovery"])
        self.assertIn(" reconcile && ", first[0]["recovery"])
        self.assertIn("retire-worktree --path", first[0]["recovery"])
        self.assertEqual(second[0]["status"], "already-escalated", second)
        self.assertEqual(len(list(self.root.glob(".lifecycle-retire-*"))), 1)

    def test_staging_sweep_escalates_foreign_administration_change_once(self):
        """GH#41503: a foreign fetch/gc in an archived private tree is terminal, not retried."""
        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        [container] = self.root.glob(".lifecycle-retire-*")
        link = (container / "tree" / ".git").read_text().strip()
        admin = Path(link.removeprefix("gitdir:").strip())
        (admin / "gc.log").write_text("warning: too many unreachable loose objects\n")
        first = self.sweep({})
        second = self.sweep({})
        self.assertEqual(first[0]["status"], "needs-operator-review", first)
        self.assertEqual(first[0]["reason"], "private-worktree-changed", first)
        self.assertEqual(first[0]["classification"], "terminal", first)
        self.assertIn("worktree_archive_snapshot.py --git-only", first[0]["recovery"])
        self.assertIn("retire-worktree --path", first[0]["recovery"])
        self.assertEqual(second[0]["status"], "already-escalated", second)
        self.assertTrue((container / "tree").is_dir())

    def test_staging_sweep_escalates_untracked_payload_refusal(self):
        """GH#41503: a partial foreign removal exposing oversized untracked content is terminal."""
        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        [container] = self.root.glob(".lifecycle-retire-*")
        (container / "tree" / "exposed.bin").write_bytes(b"0123456789")
        with patch.dict(os.environ, {"AIDEVOPS_WORKTREE_ARCHIVE_MAX_UNTRACKED_BYTES": "1"}):
            results = self.sweep({})
        self.assertEqual(results[0]["status"], "needs-operator-review", results)
        self.assertEqual(results[0]["reason"], "private-worktree-changed", results)
        self.assertTrue((container / "tree" / "exposed.bin").is_file())

    def test_staging_sweep_escalates_half_state_container_once(self):
        """GH#41545: a container whose tree is gone is reported once, not every pass."""
        from worker_lifecycle import legacy_staging

        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        [container] = self.root.glob(".lifecycle-retire-*")
        _git_directory(container / "tree").rename(self.root / "saved-administration")
        (container / "tree").rename(self.root / "saved-tree")
        # Stray content keeps the container non-empty, so `rmdir` cannot converge it.
        (container / "stray.txt").write_text("keep")
        with patch.object(legacy_staging, "retire_worktree",
                          side_effect=FileNotFoundError("fixture missing source")):
            first = self.sweep({})
            second = self.sweep({})
        self.assertEqual(first[0]["status"], "needs-operator-review", first)
        self.assertEqual(first[0]["reason"], "staging-container-half-state", first)
        self.assertEqual(first[0]["classification"], "terminal", first)
        self.assertIn("rmdir --", first[0]["recovery"])
        self.assertEqual(second[0]["status"], "already-escalated", second)
        self.assertEqual((container / "stray.txt").read_text(), "keep")

    def journal_types(self):
        with self.store.connection() as connection:
            return [json.loads(row["payload"]).get("type")
                    for row in connection.execute("SELECT payload FROM events")]

    def test_staging_sweep_removes_empty_journaled_half_state_container(self):
        """GH#41958: a container whose tree and administration are gone is converged."""
        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        [container] = self.root.glob(".lifecycle-retire-*")
        _git_directory(container / "tree").rename(self.root / "saved-administration")
        (container / "tree").rename(self.root / "saved-tree")
        first = self.sweep({})
        self.assertEqual([(r["status"], r["reason"]) for r in first],
                         [("removed", "empty-container")], first)
        self.assertFalse(container.exists())
        self.assertEqual(self.journal_types().count(REMOVED), 1)
        self.assertEqual(self.sweep({}), [])

    def test_staging_sweep_keeps_empty_container_while_administration_exists(self):
        """A retirement that has not moved its tree yet still owns the empty container."""
        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        [container] = self.root.glob(".lifecycle-retire-*")
        (container / "tree").rename(self.root / "saved-tree")  # administration remains
        with patch("worker_lifecycle.legacy_staging.retire_worktree",
                   side_effect=FileNotFoundError("fixture missing tree")):
            results = self.sweep({})
        self.assertTrue(container.is_dir())
        self.assertNotEqual(results[0]["status"], "removed", results)

    def test_staging_sweep_removes_old_empty_unjournaled_container_only(self):
        """GH#41958: an empty unjournaled container goes after the age floor; content stays."""
        self.staging_environment()
        young = self.root / ".lifecycle-retire-young"
        old = self.root / ".legacy-retire-old"
        full = self.root / ".lifecycle-retire-full"
        for container in (young, old, full):
            container.mkdir()
        (full / "tree").mkdir()
        (full / "tree" / "keep.txt").write_text("keep")
        aged = time.time() - 2 * 3600
        for container in (old, full):
            os.utime(container, (aged, aged))
        results = {Path(result["path"]).name: result for result in self.sweep({})}
        self.assertEqual(results[old.name]["status"], "removed", results)
        self.assertFalse(old.exists())
        self.assertEqual(results[young.name]["reason"], "staging-container-unjournaled")
        self.assertEqual(results[full.name]["reason"], "staging-container-unjournaled")
        self.assertTrue(young.is_dir())
        self.assertEqual((full / "tree" / "keep.txt").read_text(), "keep")
        self.assertEqual(self.journal_types().count(REMOVED), 1)

    def test_empty_container_removals_do_not_consume_the_attempt_limit(self):
        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        aged = time.time() - 2 * 3600
        for index in range(4):
            container = self.root / f".lifecycle-retire-empty{index}"
            container.mkdir()
            os.utime(container, (aged, aged))
        common = self.git("rev-parse", "--path-format=absolute", "--git-common-dir")
        results = self.sweep({common: ("fixture/repository", "main")})
        self.assertEqual(sorted(r["status"] for r in results),
                         ["removed"] * 4 + ["retired"], results)
        self.assertEqual(list(self.root.glob(".lifecycle-retire-*")), [])

    def refused_tree(self):
        """A journaled container whose private tree has only deletions, HEAD published."""
        (self.repo / "tracked.txt").write_text("tracked")
        self.git("add", "tracked.txt")
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "-q", "-m", "tracked")
        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        [container] = self.root.glob(".lifecycle-retire-*")
        tree = container / "tree"
        for name in ("work.txt", ".gitignore", "cache.ignored", "tracked.txt"):
            (tree / name).unlink()
        return container, tree

    def test_staging_sweep_removes_published_deletion_only_tree(self):
        """GH#41958: deletions with HEAD in a remote-tracking ref are safe to finish."""
        container, tree = self.refused_tree()
        admin = _git_directory(tree)
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        results = self.sweep({})
        self.assertEqual([(r["status"], r["reason"]) for r in results],
                         [("removed", "deletion-only-remote-contained")], results)
        self.assertFalse(container.exists())
        self.assertFalse(admin.exists())
        self.assertEqual(self.journal_types().count(REMOVED), 1)

    def test_staging_sweep_keeps_deletion_only_tree_without_published_head(self):
        container, tree = self.refused_tree()
        first = self.sweep({})
        second = self.sweep({})
        self.assertEqual(first[0]["status"], "needs-operator-review", first)
        self.assertEqual(second[0]["status"], "already-escalated", second)
        self.assertTrue(tree.is_dir())

    def test_staging_sweep_keeps_published_tree_with_untracked_content(self):
        container, tree = self.refused_tree()
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        (tree / "unpublished.txt").write_text("only copy")
        results = self.sweep({})
        self.assertEqual(results[0]["status"], "needs-operator-review", results)
        self.assertEqual((tree / "unpublished.txt").read_text(), "only copy")

    def test_staging_sweep_keeps_published_tree_with_modified_content(self):
        container, tree = self.refused_tree()
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        (tree / "tracked.txt").write_text("edited")
        results = self.sweep({})
        self.assertEqual(results[0]["status"], "needs-operator-review", results)
        self.assertEqual((tree / "tracked.txt").read_text(), "edited")

    def test_staging_sweep_reports_tree_without_administration_once(self):
        """GH#41958: no Git evidence exists, so the tree is escalated and never removed."""
        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        [container] = self.root.glob(".lifecycle-retire-*")
        _git_directory(container / "tree").rename(self.root / "saved-administration")
        first = self.sweep({})
        second = self.sweep({})
        self.assertEqual(first[0]["status"], "needs-operator-review", first)
        self.assertEqual(first[0]["reason"], "staging-tree-without-administration", first)
        self.assertIn("ls -la --", first[0]["recovery"])
        self.assertEqual(second[0]["status"], "already-escalated", second)
        self.assertTrue((container / "tree").is_dir())

    def test_staging_sweep_keeps_tree_when_wip_ref_is_missing(self):
        """GH#42502: a missing WIP ref is a definitive refusal, escalated, never removal."""
        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        [reference] = self.git("for-each-ref", "--format=%(refname)",
                               "refs/aidevops/wip/").split()
        self.git("update-ref", "-d", reference)
        results = self.sweep({})
        self.assertEqual(results[0]["status"], "needs-operator-review", results)
        self.assertIn("wip-ref-missing-or-changed", json.dumps(results[0]))
        [container] = self.root.glob(".lifecycle-retire-*")
        self.assertTrue((container / "tree").is_dir())

    def test_staging_sweep_retains_missing_tree_with_administration_present(self):
        from worker_lifecycle import legacy_staging

        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        [container] = self.root.glob(".lifecycle-retire-*")
        (container / "tree").rename(self.root / "saved-tree")
        with patch.object(legacy_staging, "retire_worktree",
                          side_effect=FileNotFoundError("fixture missing tree")):
            results = self.sweep({})
        self.assertEqual(results[0]["status"], "retained", results)
        self.assertNotIn("recovery", results[0])

    def test_staging_sweep_retains_when_verification_event_capacity_exhausted(self):
        from worker_lifecycle import legacy_staging
        from worker_lifecycle.storage import StoreCapacity

        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        failure = subprocess.TimeoutExpired(
            ["bash", "worktree-archive-helper.sh", "verify-local", "archive"], 1)
        with patch.object(legacy_staging, "retire_worktree", side_effect=failure), \
                patch.object(self.store, "_event", side_effect=StoreCapacity("full")):
            results = self.sweep({})
        self.assertEqual(results[0]["status"], "retained", results)
        self.assertNotIn("recovery", results[0])
        with self.store.connection() as connection:
            self.assertFalse(any(json.loads(row["payload"]).get("type")
                                 == legacy_staging.VERIFY_FAILED
                                 for row in connection.execute("SELECT payload FROM events")))

    def test_staging_sweep_escalates_repeated_verification_failure_once(self):
        """GH#41545: N cumulative failures escalate even with an intervening owner hold."""
        from worker_lifecycle import legacy_staging

        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        failure = subprocess.TimeoutExpired(
            ["bash", "worktree-archive-helper.sh", "verify-local", "archive"], 1)
        limit = legacy_staging.VERIFY_FAILURE_LIMIT
        with patch.object(legacy_staging, "retire_worktree", side_effect=failure):
            results = [self.sweep({})[0]]
            with patch.object(legacy_staging, "reconcile_owner_runs", return_value=1):
                held = self.sweep({})[0]
            self.assertEqual(held["status"], "retained", held)
            self.assertEqual(held["reason"], "owner-run-unfinished", held)
            results.extend(self.sweep({})[0] for _ in range(limit))
        for result in results[:limit - 1]:
            self.assertEqual(result["status"], "retained", result)
        self.assertEqual(results[limit - 1]["status"], "needs-operator-review", results)
        self.assertIn("archive-verification-failed", results[limit - 1]["reason"])
        self.assertEqual(results[limit]["status"], "already-escalated", results)

    def test_staging_sweep_does_not_escalate_transient_failures(self):
        from worker_lifecycle import legacy_staging

        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        with patch.object(legacy_staging, "retire_worktree",
                          side_effect=OSError("fixture transient failure")):
            results = self.sweep({})
        self.assertEqual(results[0]["status"], "retained", results)
        self.assertNotIn("recovery", results[0])

    def test_staging_sweep_reconciles_dead_owner_before_retirement(self):
        from worker_lifecycle import legacy_staging

        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        generation = self.generation
        with patch.object(legacy_staging, "reconcile_owner_runs",
                          return_value=0) as reconcile, \
                patch.object(legacy_staging, "retire_worktree",
                             return_value={"status": "retired"}):
            results = self.sweep({})
        reconcile.assert_called_once_with(self.store, generation)
        self.assertEqual(results[0]["status"], "retired", results)

    def test_staging_sweep_keeps_unfinished_owner_run_retained(self):
        """A live or unobservable owner is transient: no escalation, no retirement."""
        from worker_lifecycle import legacy_staging

        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        with patch.object(legacy_staging, "reconcile_owner_runs", return_value=1), \
                patch.object(legacy_staging, "retire_worktree") as retire:
            results = self.sweep({})
        retire.assert_not_called()
        self.assertEqual(results[0]["status"], "retained", results)
        self.assertEqual(results[0]["reason"], "owner-run-unfinished", results)
        self.assertNotIn("recovery", results[0])

    def test_staging_sweep_does_not_escalate_unavailable_process_census(self):
        from worker_lifecycle import legacy_staging

        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        with patch.object(legacy_staging, "retire_worktree",
                          side_effect=ValueError("proc-observation-unavailable")):
            results = self.sweep({})
        self.assertEqual(results[0]["status"], "retained", results)
        self.assertNotIn("recovery", results[0])

    def test_staging_sweep_retains_when_escalation_write_fails(self):
        from worker_lifecycle import legacy_staging
        from worker_lifecycle.storage import StoreCapacity, StoreConflict

        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        for error in (sqlite3.OperationalError("database is locked"), StoreCapacity("full")):
            with self.subTest(error=type(error).__name__), \
                    patch.object(legacy_staging, "retire_worktree",
                                 side_effect=StoreConflict("retirement-owner-evidence-changed")), \
                    patch.object(self.store, "_event", side_effect=error):
                results = self.sweep({})
            self.assertEqual(results[0]["status"], "retained", results)
            self.assertNotIn("recovery", results[0])

    def test_pulse_summary_reports_staging_status_reason_and_count(self):
        self.staging_environment()
        for index in range(2):
            (self.root / f".lifecycle-retire-unknown{index}").mkdir()
        config = self.root / ".config" / "aidevops" / "repos.json"
        config.parent.mkdir(parents=True)
        config.write_text(json.dumps({"initialized_repos": []}))
        library = (Path(__file__).resolve().parents[2] / "scripts"
                   / "pulse-cleanup-worktree-removal.sh")
        log = self.root / "staging-pulse.log"
        command = ('source "$1"; LOGFILE="$2"; '
                   'CLEANUP_WORKTREES_REMOVED_COUNT=0; CLEANUP_WORKTREES_ARCHIVED_COUNT=0; '
                   '_cleanup_observation_era_worktrees "$3" "$4" 120')
        subprocess.run(  # nosec B603 B607 # fixed shell, disposable fixture paths
            ["bash", "-c", command, "fixture", str(library), str(log),
             str(self.store.directory), sys.executable],
            cwd=self.root, capture_output=True, text=True, timeout=120, check=True,
        )
        summary = log.read_text().split(" staging=", 1)[1].strip()
        self.assertEqual(json.loads(summary), [{
            "status": "needs-operator-review", "reason": "staging-container-unjournaled",
            "count": 2,
        }])
        self.assertEqual(len(list(self.root.glob(".lifecycle-retire-*"))), 2)

    def test_persistent_containers_do_not_starve_journaled_retirement(self):
        self.create()
        self.interrupt_after_move()
        self.staging_environment()
        persistent = [self.root / f".lifecycle-retire-000{index}" for index in range(2)]
        for container in persistent:
            container.mkdir()
        common = self.git("rev-parse", "--path-format=absolute", "--git-common-dir")
        repositories = {common: ("fixture/repository", "main")}
        first = self.sweep(repositories)
        # Terminal reports spend no attempt, so the journaled retirement runs in the
        # same pass instead of waiting behind them (GH#41958).
        self.assertEqual([result["path"] for result in first][:2], list(map(str, persistent)))
        self.assertIn("retired", [result["status"] for result in first], first)
        self.assertTrue(all(container.exists() for container in persistent))

    def test_staging_deadline_checked_after_discovery_and_between_attempts(self):
        from worker_lifecycle import legacy_staging

        self.staging_environment()
        for index in range(2):
            (self.root / f".lifecycle-retire-{index}").mkdir()
        with patch.object(legacy_staging.time, "monotonic", return_value=10), \
                patch.object(legacy_staging, "_sweep_one") as attempt:
            self.assertEqual(self.sweep({}, deadline=10), [])
            attempt.assert_not_called()
        with patch.object(legacy_staging.time, "monotonic", side_effect=[9, 10]), \
                patch.object(legacy_staging, "_sweep_one", return_value={}) as attempt:
            self.assertEqual(self.sweep({}, deadline=10), [{}])
            self.assertEqual(attempt.call_count, 1)

    def test_staging_discovery_denial_is_reported(self):
        from worker_lifecycle import legacy_staging

        self.staging_environment()
        with patch.object(legacy_staging, "containers", side_effect=PermissionError("private")):
            results = self.sweep({})
        self.assertEqual(len(results), 1)
        self.assertEqual(results[0]["status"], "retained", results)
        self.assertNotIn("private", json.dumps(results))
