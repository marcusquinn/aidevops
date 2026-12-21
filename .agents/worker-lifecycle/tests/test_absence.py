"""Reconcile disappearance in disposable repositories without claiming a backup."""

import errno
import os
import shutil
import subprocess  # nosec B404 # exception fixtures only, no process launch
import unittest
from unittest.mock import patch
from uuid import uuid4

from tests import test_retirement as fixtures
from worker_lifecycle import absence
from worker_lifecycle.admission import AdmissionRegistry
from worker_lifecycle.cleanup import _failure_details, cleanup_pass
from worker_lifecycle.enrollment import GenerationEnrollment
from worker_lifecycle.process import ProcessObservation
from worker_lifecycle.session import admit_session


class AbsenceContract(unittest.TestCase):
    setUp = fixtures.RetirementContract.setUp
    git = fixtures.RetirementContract.git
    create = fixtures.RetirementContract.create
    cleanup_config = fixtures.RetirementContract.cleanup_config

    def missing(self, created=True):
        if created:
            self.create()
        else:
            self.git("worktree", "add", "--detach", str(self.target), "HEAD")
            GenerationEnrollment(self.store).resolve(self.target, create=True)
        self.generation = GenerationEnrollment(self.store).inspect(self.target)
        self.git("worktree", "remove", "--force", str(self.target))

    def cleanup(self):
        return cleanup_pass(self.store, self.cleanup_config(), self.output)

    def reserved(self):
        with self.store.connection() as connection:
            return connection.execute(
                "SELECT 1 FROM generation_admissions WHERE generation_id=?",
                (self.generation,),
            ).fetchone() is not None

    def test_disappeared_source_finishes_without_claiming_preservation(self):
        self.missing()
        result = self.cleanup()
        self.assertEqual((result["reconciled"], result["retired"], result["failed"]), (1, 0, 0))
        self.assertEqual(result["archive_failed"], 0)
        self.assertEqual(result["results"][0]["outcome"], "source-disappeared")
        self.assertEqual(result["results"][0]["preservation"], "unverified")
        self.assertFalse(result["results"][0]["cleanup_authorized"])
        self.assertFalse(self.reserved())
        self.assertEqual(self.cleanup()["examined"], 0)
        self.assertEqual(list(self.output.iterdir()), [])
        with self.store.connection() as connection:
            self.assertIsNotNone(connection.execute(
                "SELECT 1 FROM generations WHERE generation_id=?", (self.generation,),
            ).fetchone())

    def test_empty_reservation_is_creation_unconfirmed(self):
        self.missing(created=False)
        report = self.cleanup()
        self.assertEqual(report["results"][0]["outcome"], "creation-unconfirmed")
        self.assertFalse(self.reserved())

    def test_replay_does_not_touch_replacement_and_path_can_be_reused(self):
        self.missing()
        original = self.cleanup()["results"][0]
        self.create()
        replacement = GenerationEnrollment(self.store).inspect(self.target)
        self.assertNotEqual(replacement, self.generation)
        replay = absence.reconcile_absence(self.store, self.target, self.generation)
        self.assertEqual(replay, original)
        self.assertTrue((self.target / "work.txt").is_file())

    def test_live_owner_prevents_reconciliation(self):
        self.git("worktree", "add", "--detach", str(self.target), "HEAD")
        owner = admit_session(self.store, self.target, os.getpid(), "live-owner")
        self.generation = owner["generation_id"]
        self.git("worktree", "remove", "--force", str(self.target))
        report = self.cleanup()
        self.assertEqual(report["results"][0]["status"], "waiting-for-runs")
        self.assertTrue(self.reserved())

    def test_unknown_owner_prevents_reconciliation(self):
        self.missing()

        def unknown(store, rows, adapter):
            for row in rows:
                store.observe(str(uuid4()), row["run_id"], row["version"],
                              ProcessObservation("unknown", "fixture-unavailable"))

        with patch.object(absence, "_refresh_runs", side_effect=unknown):
            report = self.cleanup()
        self.assertEqual(report["reconciled"], 0)
        self.assertTrue(self.reserved())

    def test_new_admission_after_observation_prevents_release(self):
        self.missing()
        native = absence._runs
        calls = []

        def racing(store, generation):
            rows = native(store, generation)
            calls.append(generation)
            if len(calls) == 2:
                adapter = absence.adapter_for(store.installation_id())
                AdmissionRegistry(store).admit(
                    str(uuid4()), adapter.capture(os.getpid()), generation,
                )
            return rows

        with patch.object(absence, "_runs", side_effect=racing):
            report = self.cleanup()
        self.assertEqual(report["results"][0]["status"], "retry-required")
        self.assertTrue(self.reserved())

    def runtime(self, name="aidevops-sbx-1000"):
        """A per-user runtime directory fixture and a worktree path below `name`."""
        runtime = self.root / "run"
        runtime.mkdir()
        self.target = runtime / name / "session" / "worktree"
        self.target.parent.mkdir(parents=True)
        return runtime

    def test_missing_parent_is_not_confirmed_absence(self):
        self.target = self.root / "parent" / "worktree"
        self.target.parent.mkdir()
        self.missing()
        self.target.parent.rmdir()
        with patch.dict(os.environ, {"XDG_RUNTIME_DIR": str(self.root / "none")}):
            report = self.cleanup()
        self.assertEqual(report["results"][0]["status"], "source-absence-unconfirmed")
        self.assertTrue(self.reserved())

    def test_dead_ephemeral_sandbox_admission_is_reconciled(self):
        runtime = self.runtime()
        self.missing()
        shutil.rmtree(runtime / "aidevops-sbx-1000" / "session")
        with patch.dict(os.environ, {"XDG_RUNTIME_DIR": str(runtime)}):
            report = self.cleanup()
        self.assertEqual(report["results"][0]["status"], "source-absent-reconciled")
        self.assertEqual(report["results"][0]["outcome"], "parent-retired")
        self.assertFalse(self.reserved())

    def test_sandbox_admission_with_live_run_stays_held(self):
        runtime = self.runtime()
        self.git("worktree", "add", "--detach", str(self.target), "HEAD")
        owner = admit_session(self.store, self.target, os.getpid(), "live-owner")
        self.generation = owner["generation_id"]
        self.git("worktree", "remove", "--force", str(self.target))
        shutil.rmtree(runtime / "aidevops-sbx-1000" / "session")
        with patch.dict(os.environ, {"XDG_RUNTIME_DIR": str(runtime)}):
            report = self.cleanup()
        self.assertEqual(report["results"][0]["status"], "waiting-for-runs")
        self.assertTrue(self.reserved())

    def test_missing_parent_outside_sandbox_prefix_stays_held(self):
        runtime = self.runtime(name="other-directory")
        self.missing()
        shutil.rmtree(runtime / "other-directory" / "session")
        with patch.dict(os.environ, {"XDG_RUNTIME_DIR": str(runtime)}):
            report = self.cleanup()
        self.assertEqual(report["results"][0]["status"], "source-absence-unconfirmed")
        self.assertTrue(self.reserved())

    def test_missing_parent_unbound_reservation_is_reconciled_once(self):
        self.target = self.root / "parent" / "worktree"
        self.target.parent.mkdir()
        self.missing(created=False)
        self.target.parent.rmdir()
        report = self.cleanup()
        self.assertEqual(report["results"][0]["status"], "source-absent-reconciled")
        self.assertEqual(report["results"][0]["reason"], "parent-missing")
        self.assertFalse(self.reserved())
        self.assertEqual(self.cleanup()["examined"], 0)

    def retired_parent(self, anchor, live=False):
        """A generation whose whole parent tree below ``anchor`` was removed."""
        self.target = anchor / "removed tree" / "slot" / "worktree"
        self.target.parent.mkdir(parents=True)
        if live:
            self.git("worktree", "add", "--detach", str(self.target), "HEAD")
            owner = admit_session(self.store, self.target, os.getpid(), "live-owner")
            self.generation = owner["generation_id"]
            self.git("worktree", "remove", "--force", str(self.target))
        else:
            self.missing()
        shutil.rmtree(anchor / "removed tree")

    def test_archive_transaction_slot_is_parent_retired(self):
        anchor = self.output / ".producer-transactions"
        self.retired_parent(anchor)
        report = self.cleanup()
        result = report["results"][0]
        self.assertEqual((report["reconciled"], report["held"]), (1, 0), report)
        self.assertEqual((result["outcome"], result["reason"]), ("parent-retired", "parent-missing"))
        self.assertEqual(result["preservation"], "unverified")
        self.assertFalse(result["cleanup_authorized"])
        self.assertFalse(self.reserved())
        self.assertTrue(anchor.is_dir())
        self.assertEqual(self.cleanup()["examined"], 0)

    def test_fixture_nested_in_removed_worktree_is_parent_retired(self):
        base = self.root / "Git" / "_worktrees"
        base.mkdir(parents=True)
        self.retired_parent(base)
        report = self.cleanup()
        self.assertEqual(report["results"][0]["outcome"], "parent-retired")
        self.assertFalse(self.reserved())

    def test_repos_json_worktree_base_dir_anchors_absence_and_never_bound(self):
        import json
        ssd_base = self.root / "ssd-worktrees"
        ssd_base.mkdir(parents=True)
        config = self.cleanup_config()
        data = json.loads(config.read_text(encoding="utf-8"))
        data["worktree_base_dir"] = str(ssd_base)
        config.write_text(json.dumps(data), encoding="utf-8")
        os.chmod(config, 0o600)
        self.retired_parent(ssd_base)
        report = cleanup_pass(self.store, config, self.output)
        self.assertEqual(report["results"][0]["outcome"], "parent-retired")
        self.assertFalse(self.reserved())
        self.assertEqual(absence.retired_parents(self.output, None, config).base, ssd_base)

    def scratch(self, *parts, mode=0o700):
        anchor = self.root.joinpath(*(parts or (".aidevops", ".agent-workspace", "tmp")))
        anchor.mkdir(mode=mode, parents=True)
        os.chmod(anchor, mode)
        return anchor

    def test_sensitive_temp_root_reconciles_vanished_job(self):
        self.retired_parent(self.scratch(".aidevops-private", "tmp"))
        result = self.cleanup()["results"][0]
        self.assertEqual(result["outcome"], "parent-retired")
        self.assertEqual(result["preservation"], "unverified")
        self.assertFalse(result["cleanup_authorized"])
        self.assertFalse(self.reserved())

    def test_sensitive_temp_root_live_owner_stays_reserved(self):
        self.retired_parent(self.scratch(".aidevops-private", "tmp"), live=True)
        self.assertEqual(self.cleanup()["results"][0]["status"], "waiting-for-runs")
        self.assertTrue(self.reserved())

    def test_sensitive_temp_root_requires_entire_job_gone(self):
        anchor = self.scratch(".aidevops-private", "tmp")
        self.retired_parent(anchor)
        (anchor / "removed tree").mkdir()
        self.assertEqual(self.cleanup()["results"][0]["status"], "source-absence-unconfirmed")
        self.assertTrue(self.reserved())

    def test_sensitive_temp_root_must_be_private(self):
        self.retired_parent(self.scratch(".aidevops-private", "tmp", mode=0o755))
        self.assertEqual(self.cleanup()["results"][0]["status"], "source-absence-unconfirmed")
        self.assertTrue(self.reserved())

    def test_private_scratch_requires_ended_runs_and_preserves_history(self):
        self.retired_parent(self.scratch())
        explicit = absence.reconcile_absence(self.store, self.target, self.generation)
        self.assertEqual(explicit["status"], "source-absence-unconfirmed")
        result = self.cleanup()["results"][0]
        self.assertEqual(result["outcome"], "parent-retired")
        self.assertEqual(result["preservation"], "unverified")
        self.assertFalse(result["cleanup_authorized"])
        self.assertNotIn("restore_proof", result)
        self.assertFalse(self.reserved())
        self.assertEqual(self.cleanup()["examined"], 0)

    def test_scratch_live_owner_stays_reserved(self):
        self.retired_parent(self.scratch(), live=True)
        self.assertEqual(self.cleanup()["results"][0]["status"], "waiting-for-runs")
        self.assertTrue(self.reserved())

    def test_replaced_scratch_root_cannot_confirm_absence(self):
        anchor = self.scratch()
        self.retired_parent(anchor)
        native = absence._commit_absence

        def replace(*args):
            anchor.rename(anchor.with_name("original"))
            anchor.mkdir(mode=0o700)
            return native(*args)

        with patch.object(absence, "_commit_absence", side_effect=replace):
            self.assertEqual(self.cleanup()["results"][0]["status"], "retry-required")
        self.assertTrue(self.reserved())

    def test_private_scratch_requires_entire_job_gone(self):
        anchor = self.scratch()
        self.retired_parent(anchor)
        (anchor / "removed tree").mkdir()
        self.assertEqual(self.cleanup()["results"][0]["status"], "source-absence-unconfirmed")
        self.assertTrue(self.reserved())

    def test_missing_proof_slot_below_surviving_transaction(self):
        transaction = self.output / ".producer-transactions" / ("a" * 64)
        transaction.mkdir(mode=0o700, parents=True)
        journal = transaction / "journal.json"
        journal.touch(mode=0o600)
        self.target = transaction / ".restore-abc12345" / "worktree"
        self.target.parent.mkdir()
        self.missing()
        self.target.parent.rmdir()
        result = self.cleanup()["results"][0]
        self.assertEqual(result["outcome"], "parent-retired")
        self.assertNotIn("restore_proof", result)
        self.assertTrue(journal.is_file())
        self.assertFalse(self.reserved())

    def test_live_owner_below_retired_parent_is_not_reconciled(self):
        self.retired_parent(self.output / ".producer-transactions", live=True)
        report = self.cleanup()
        self.assertEqual(report["results"][0]["status"], "waiting-for-runs")
        self.assertEqual(report["reconciled"], 0)
        self.assertTrue(self.reserved())
        # The held row waits for its re-check outside the rotation (GH#42174).
        again = self.cleanup()
        self.assertEqual((again["examined"], again["hold_deferred"]), (0, 1))
        self.assertEqual(again["needs_attention"], 0)
        self.assertTrue(self.reserved())

    def test_retired_parent_rule_excludes_top_level_and_canonical_paths(self):
        base = self.root / "Git" / "_worktrees"
        base.mkdir(parents=True)
        rule = absence.RetiredParents((base,), base, frozenset({base / "canonical"}))
        self.assertFalse(rule.covers(base / "top-level"))
        self.assertFalse(rule.covers(base / "canonical"))
        self.assertTrue(rule.covers(base / "removed" / "nested"))
        self.assertFalse(rule.covers(self.root / "elsewhere" / "nested"))
        (base / "removed").mkdir()
        self.assertFalse(rule.covers(base / "removed" / "nested"))  # parent exists

    def test_replacement_before_commit_is_retained(self):
        self.missing()
        native = absence._commit_absence

        def replacement(*args):
            self.target.mkdir()
            (self.target / "keep").write_text("replacement")
            return native(*args)

        with patch.object(absence, "_commit_absence", side_effect=replacement):
            report = self.cleanup()
        self.assertEqual(report["results"][0]["status"], "retry-required")
        self.assertTrue(self.reserved())
        self.assertEqual((self.target / "keep").read_text(), "replacement")

    def test_dangling_link_is_not_absence(self):
        self.missing()
        self.target.symlink_to(self.root / "missing")
        report = self.cleanup()
        self.assertEqual((report["reconciled"], report["failed"], report["archive_failed"]), (0, 1, 0))
        self.assertTrue(self.reserved())
        self.assertTrue(self.target.is_symlink())

    def test_access_failure_is_not_absence_or_archive_failure(self):
        self.missing()
        with patch.object(absence, "_absent", side_effect=PermissionError(errno.EACCES, "private")):
            report = self.cleanup()
        self.assertEqual((report["reconciled"], report["failed"], report["archive_failed"]), (0, 1, 0))
        self.assertEqual(report["results"][0]["errno"], errno.EACCES)
        self.assertTrue(self.reserved())

    def test_journal_failure_rolls_back_release(self):
        self.missing(created=False)
        native = self.store._event

        def interrupted(*args):
            native(*args)
            raise OSError("fixture journal interruption")

        with patch.object(type(self.store), "_event", side_effect=interrupted):
            self.assertEqual(self.cleanup()["failed"], 1)
        self.assertTrue(self.reserved())
        self.assertEqual(self.cleanup()["reconciled"], 1)

    def test_present_source_with_missing_git_metadata_is_not_reconciled(self):
        self.create()
        self.generation = GenerationEnrollment(self.store).inspect(self.target)
        (self.target / ".git").unlink()
        report = self.cleanup()
        self.assertEqual((report["reconciled"], report["failed"]), (0, 1))
        self.assertTrue(self.reserved())
        self.assertTrue((self.target / "work.txt").exists())

class FailureDiagnostics(unittest.TestCase):
    def test_two_element_git_failure_has_sanitized_diagnostics(self):
        error = subprocess.CalledProcessError(1, ["git", "status"], stderr=b"fatal: Permission denied")
        report = _failure_details(error)
        self.assertEqual(report["operation"], "status")
        self.assertEqual(report["command"], "git status")
        self.assertEqual(report["stderr_class"], "permission-denied")

    def test_archive_validation_code_without_raw_arguments_or_stderr(self):
        error = subprocess.CalledProcessError(
            1, ["bash", "/helper/worktree-archive-helper.sh", "archive", "private-argument"],
            stderr=b"private-stderr\nValueError: merge:unpreserved_fetch_head\n",
        )
        self.assertEqual(_failure_details(error), {
            "reason": "merge:unpreserved_fetch_head", "operation": "archive",
            "returncode": 1, "archive_failure": True,
            "command": "worktree-archive-helper.sh archive",
        })

    def test_stderr_class_is_fixed_vocabulary_never_free_text(self):
        error = subprocess.CalledProcessError(
            1, ["bash", "/helper/worktree-archive-helper.sh", "verify-local", "x"],
            stderr=b"fatal: unable to access 'https://user:token@host/private.git'\n",
        )
        report = _failure_details(error)
        self.assertEqual(report["stderr_class"], "remote-access-failed")
        self.assertEqual(report["command"], "worktree-archive-helper.sh verify-local")
        self.assertNotIn("token", str(report))
        self.assertNotIn("private", str(report))

    def test_generic_failure_does_not_disclose_message_or_count_as_archive(self):
        for error in (subprocess.CalledProcessError(128, ["git", "private-argument"],
                                                  stderr=b"private-stderr"),
                      ValueError("message containing private details")):
            report = _failure_details(error)
            self.assertNotIn("private", str(report))
            self.assertNotIn("archive_failure", report)

    def test_retirement_git_failure_names_subcommand_without_arguments(self):
        # GH#38997: `git worktree move` failures must not collapse to bare CalledProcessError.
        from worker_lifecycle.cli_errors import error_details
        error = subprocess.CalledProcessError(
            128, ["git", "-C", "/private/repo", "worktree", "move", "/private/a", "/private/b"],
            stderr=b"fatal: unable to access '/private/x': Permission denied\n",
        )
        report = error_details(error, "retire-worktree")
        self.assertEqual(report["helper"], "git worktree move")
        self.assertEqual(report["helper_returncode"], 128)
        self.assertEqual(report["helper_stderr_class"], "permission-denied")
        self.assertNotIn("private", str(report))

    def test_archive_timeout_is_classified_without_raw_command(self):
        error = subprocess.TimeoutExpired(
            ["bash", "/helper/worktree-archive-helper.sh", "verify-local", "private"], 120,
        )
        report = _failure_details(error)
        self.assertEqual(report["operation"], "verify-local")
        self.assertEqual(report["timeout_seconds"], 120)
        self.assertTrue(report["archive_failure"])
