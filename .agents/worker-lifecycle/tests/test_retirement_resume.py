"""Exercise enrolled-only and interrupted retirement resumption in disposable repositories."""

from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess  # nosec B404 # fixed creator program in disposable repositories
import sys
from unittest.mock import patch
from uuid import uuid4

from worker_lifecycle import retirement, retirement_absence

from worker_lifecycle.admission import AdmissionClosed, AdmissionRegistry
from worker_lifecycle.cleanup import cleanup_pass
from worker_lifecycle.never_owned import retire_enrolled_only
from worker_lifecycle.cleanup_plan import enrolled_only_event_id
from worker_lifecycle.creation import WorktreeSpec, create_worktree
from worker_lifecycle.enrollment import MARKER, GenerationEnrollment
from worker_lifecycle.retirement_proof import verify_retirement
from worker_lifecycle.retirement_proof_batch import verify_retirement_batch
from worker_lifecycle.runtime import adapter_for
from worker_lifecycle.storage import LifecycleRegistry, StoreConflict

from tests.test_retirement import RetirementFixtures, legacy_preserve_wip


class RetirementResumeContract(RetirementFixtures):
    def test_enrolled_only_previews_then_archives_and_keeps_branch(self):
        self.git("worktree", "add", "-b", "chore/probe", str(self.target))
        (self.target / "README.md").write_text("staged change")
        retirement._git("-C", str(self.target), "add", "README.md")
        GenerationEnrollment(self.store).resolve(self.target, create=True)
        created_at = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
        preview = self.enrolled_only(False)
        self.assertEqual(preview["status"], "enrolled-only-preview")
        self.assertTrue(self.target.exists())
        self.assertEqual(list(self.output.iterdir()), [])
        result = self.enrolled_only(True)
        self.assertEqual(result["status"], "retired")
        self.assertFalse(self.target.exists())
        self.assertIn("chore/probe", self.git("branch", "--list", "chore/probe"))
        # The WIP commit's second parent records the exact staged index.
        self.assertEqual(self.git("show", f"{result['wip_sha']}^2:README.md"), "staged change")
        self.assertEqual(self.wip_files(result)["README.md"], "staged change")
        with self.store.connection() as connection:
            self.assertIsNone(connection.execute(
                "SELECT 1 FROM generation_admissions").fetchone())
        proof = verify_retirement(
            self.store, self.target, "fixture/repository", "chore/probe", created_at,
        )
        self.assertEqual(proof["status"], "retirement-verified")
        self.assertFalse(proof["cleanup_authorized"])
        receipts = self.root / "receipts"
        receipts.mkdir(mode=0o700)
        receipt = receipts / "fixture_repository-1.json"
        receipt.write_text(json.dumps({
            "worktree": str(self.target), "repository": "fixture/repository",
            "branch": "chore/probe", "created_at": created_at,
            "pr_number": 1, "resource_cleanup_state": "CLEANUP_DEFERRED",
        }))
        scripts = Path(__file__).resolve().parents[2] / "scripts"
        bash = shutil.which("bash")
        if bash is None:
            raise FileNotFoundError("bash is required for the cleanup receipt bridge")
        subprocess.run(  # nosec B603 # real consumer, disposable registry and archive
            [bash, "-c", 'source "$1/full-loop-cleanup-receipt.sh"; '
             'full_loop_mark_cleanup_cleaned_for_identity fixture/repository 1 "$2" "$3"',
             "fixture", str(scripts), str(self.target),
             str(self.root / "missing-removal.log")],
            env={**os.environ, "AIDEVOPS_LIFECYCLE_STATE_DIR": str(self.store.directory),
                 "AIDEVOPS_FULL_LOOP_CLEANUP_DIR": str(receipts)},
            check=True, capture_output=True, timeout=120,
        )
        self.assertEqual(json.loads(receipt.read_text())["resource_cleanup_state"], "CLEANED")
        for repository, branch, timestamp in (
            ("other/repository", "chore/probe", created_at),
            ("fixture/repository", "other-branch", created_at),
            ("fixture/repository", "chore/probe", "2000-01-01T00:00:00Z"),
            ("fixture/repository", "chore/probe", "9999-01-01T00:00:00Z"),
        ):
            with self.subTest(repository=repository, branch=branch, timestamp=timestamp):
                with self.assertRaises(StoreConflict):
                    verify_retirement(self.store, self.target, repository, branch, timestamp)
        self.target.symlink_to(self.root / "missing-replacement", target_is_directory=True)
        with self.assertRaises(StoreConflict):
            verify_retirement(self.store, self.target, "fixture/repository", "chore/probe", created_at)
        self.target.unlink()
        claim = "\t".join(("receipt.json", str(self.target), "fixture/repository",
                           "chore/probe", created_at))
        self.assertEqual(verify_retirement_batch(self.store, claim)["verified"], ["receipt.json"])
        # A moved WIP ref is never proof, by single or batch verification.
        self.git("update-ref", result["wip_ref"], f"{result['wip_sha']}^1")
        with self.assertRaisesRegex(StoreConflict, "wip-ref-missing-or-changed"):
            verify_retirement(self.store, self.target, "fixture/repository", "chore/probe", created_at)
        self.assertEqual(verify_retirement_batch(self.store, claim)["verified"], [])

    def test_legacy_archive_receipt_still_retires_and_proves(self):
        """Archive receipts recorded before GH#42502 keep verifying, never a WIP ref."""
        self.git("worktree", "add", "-b", "chore/legacy", str(self.target))
        (self.target / "README.md").write_text("legacy change")
        GenerationEnrollment(self.store).resolve(self.target, create=True)
        created_at = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
        with patch.object(retirement, "preserve_wip", side_effect=legacy_preserve_wip):
            result = self.enrolled_only(True)
        self.assertEqual(result["status"], "retired", result)
        self.assertNotIn("wip_ref", result)
        self.assertTrue((Path(result["archive"]) / "manifest.json").is_file())
        self.assertEqual(self.git("for-each-ref", "refs/aidevops/wip/"), "")
        proof = verify_retirement(
            self.store, self.target, "fixture/repository", "chore/legacy", created_at)
        self.assertEqual((proof["status"], proof["archive"]),
                         ("retirement-verified", result["archive"]))
        claim = "\t".join(("receipt.json", str(self.target), "fixture/repository",
                           "chore/legacy", created_at))
        self.assertEqual(verify_retirement_batch(self.store, claim)["verified"], ["receipt.json"])
        manifest = Path(result["archive"]) / "manifest.json"
        manifest.write_text(manifest.read_text() + "\n")
        with self.assertRaises(StoreConflict):
            verify_retirement(
                self.store, self.target, "fixture/repository", "chore/legacy", created_at)
        self.assertEqual(verify_retirement_batch(self.store, claim)["verified"], [])

    def test_legacy_archive_plan_resumes_and_reconciles_absence(self):
        """An in-flight legacy plan finishes, and its planned absence still verifies."""
        self.create()
        with patch.object(retirement, "preserve_wip", side_effect=legacy_preserve_wip):
            self.interrupt_after_move()
        plan = retirement._event(self.store, retirement._event_id(self.generation, "planned"))
        receipt = retirement._event(self.store, plan["preservation_id"])
        self.assertNotIn("preservation_mode", receipt)
        result = self.retire()
        self.assertEqual((result["status"], result["archive"]), ("retired", receipt["archive"]))
        self.assertEqual(self.retire(), result)
        absent = retirement_absence._preservation_claim(self.store, plan)
        self.assertEqual((absent["preservation"], absent["archive"], absent["wip_base_ref"]),
                         ("verified", receipt["archive"], receipt["base_ref"]), absent)
        manifest = Path(receipt["archive"]) / "manifest.json"
        manifest.write_bytes(manifest.read_bytes() + b"\n")
        with self.assertRaisesRegex(StoreConflict, "archive-manifest-changed"):
            self.retire()

    def test_enrolled_only_refuses_any_admitted_run(self):
        self.create()
        result = self.enrolled_only(True)
        self.assertEqual(result["status"], "not-enrolled-only")
        self.assertTrue(self.target.exists())

    def test_enrolled_only_invalid_archive_root_keeps_admission_open(self):
        self.git("worktree", "add", "--detach", str(self.target))
        generation = GenerationEnrollment(self.store).resolve(self.target, create=True)
        invalid = self.output / "not-a-directory"
        invalid.write_text("keep")
        with self.assertRaises(ValueError):
            retire_enrolled_only(
                self.store, self.cleanup_config(), invalid, self.target, True,
            )
        with self.store.connection() as connection:
            admission = connection.execute(
                "SELECT state FROM generation_admissions WHERE generation_id=?",
                (generation,),
            ).fetchone()
        self.assertEqual(admission["state"], "open")
        self.assertIsNone(retirement._event(self.store, enrolled_only_event_id(generation)))
        self.assertTrue(self.target.exists())
        self.assertEqual(invalid.read_text(), "keep")

    def test_enrolled_only_invalid_archive_keeps_admission_open(self):
        self.git("worktree", "add", "--detach", str(self.target))
        generation = GenerationEnrollment(self.store).resolve(self.target, create=True)
        self.output.chmod(0o777)
        with self.assertRaisesRegex(ValueError, "archive-path-externally-writable"):
            self.enrolled_only(True)
        self.assertTrue(self.target.exists())
        self.assertEqual(list(self.output.iterdir()), [])
        self.assertIsNone(retirement._event(
            self.store, enrolled_only_event_id(generation),
        ))
        self.assertEqual(self.enrolled_only(False)["admission"], "open")
        self.output.chmod(0o700)
        self.assertEqual(self.enrolled_only(True)["status"], "retired")

    def test_enrolled_only_contained_archive_keeps_admission_open(self):
        self.git("worktree", "add", "--detach", str(self.target))
        generation = GenerationEnrollment(self.store).resolve(self.target, create=True)
        git_directory = Path(retirement._git(
            "-C", str(self.target), "rev-parse", "--absolute-git-dir",
        ))
        for parent in (self.target, git_directory):
            for root in (parent, parent / "archives"):
                with self.subTest(root=root):
                    existed = root.exists()
                    with self.assertRaisesRegex(
                        ValueError, "archive-output-must-be-outside-worktree",
                    ):
                        retire_enrolled_only(
                            self.store, self.cleanup_config(), root, self.target, True,
                        )
                    self.assertEqual(root.exists(), existed)
                    self.assertTrue(self.target.exists())
                    self.assertIsNone(retirement._event(
                        self.store, enrolled_only_event_id(generation),
                    ))
                    self.assertEqual(self.enrolled_only(False)["admission"], "open")
        self.assertEqual(self.enrolled_only(True)["status"], "retired")

    def test_enrolled_only_admission_race_loses_after_closure(self):
        self.git("worktree", "add", "--detach", str(self.target))
        generation = GenerationEnrollment(self.store).resolve(self.target, create=True)
        self.assertEqual(self.enrolled_only(False)["status"], "enrolled-only-preview")
        AdmissionRegistry(self.store).authorize_enrolled_only(
            enrolled_only_event_id(generation), generation)
        identity = adapter_for(self.store.installation_id()).capture(os.getpid())
        with self.assertRaises(AdmissionClosed):
            AdmissionRegistry(self.store).admit(str(uuid4()), identity, generation)
        # Admitted first: the operation refuses instead.
        other = self.root / "second"
        self.git("worktree", "add", "--detach", str(other))
        second = GenerationEnrollment(self.store).resolve(other, create=True)
        AdmissionRegistry(self.store).admit(str(uuid4()), identity, second)
        with self.assertRaisesRegex(StoreConflict, "generation-has-admitted-owner"):
            AdmissionRegistry(self.store).authorize_enrolled_only(
                enrolled_only_event_id(second), second)

    def test_enrolled_only_public_path_refuses_admission_before_outer_check(self):
        self.git("worktree", "add", "--detach", str(self.target))
        generation = GenerationEnrollment(self.store).resolve(self.target, create=True)
        identity = adapter_for(self.store.installation_id()).capture(os.getpid())
        contender = LifecycleRegistry(self.store.directory)
        self.assertTrue(AdmissionRegistry(contender).admit(
            str(uuid4()), identity, generation))

        self.assertEqual(self.enrolled_only(True)["status"], "not-enrolled-only")
        self.assertTrue(self.target.exists())
        self.assertEqual(list(self.output.iterdir()), [])
        self.assertIsNone(retirement._event(
            self.store, enrolled_only_event_id(generation)))

    def test_enrolled_only_public_path_refuses_admission_before_inner_check(self):
        self.git("worktree", "add", "--detach", str(self.target))
        generation = GenerationEnrollment(self.store).resolve(self.target, create=True)
        identity = adapter_for(self.store.installation_id()).capture(os.getpid())
        contender = LifecycleRegistry(self.store.directory)
        authorize = AdmissionRegistry.authorize_enrolled_only

        def admit_before_authorization(registry, event_id, generation_id):
            self.assertTrue(AdmissionRegistry(contender).admit(
                str(uuid4()), identity, generation_id))
            return authorize(registry, event_id, generation_id)

        with patch.object(AdmissionRegistry, "authorize_enrolled_only",
                          new=admit_before_authorization):
            with self.assertRaisesRegex(StoreConflict, "generation-has-admitted-owner"):
                self.enrolled_only(True)
        self.assertTrue(self.target.exists())
        self.assertEqual(list(self.output.iterdir()), [])
        self.assertIsNone(retirement._event(
            self.store, enrolled_only_event_id(generation)))

    def test_enrolled_only_public_path_excludes_admission_after_inner_check(self):
        self.git("worktree", "add", "--detach", str(self.target))
        generation = GenerationEnrollment(self.store).resolve(self.target, create=True)
        identity = adapter_for(self.store.installation_id()).capture(os.getpid())
        contender = LifecycleRegistry(self.store.directory)
        connect = contender._connect
        event = self.store._event
        run = str(uuid4())
        attempts = []

        def no_lock_wait():
            connection = connect()
            connection.execute("PRAGMA busy_timeout=0")
            return connection

        def compete_after_checks(connection, event_id, payload):
            if event_id == enrolled_only_event_id(generation):
                # This event is written after both inner eligibility checks but
                # before closure. Never wait for a competing commit under the lock.
                self.assertTrue(connection.in_transaction)
                with ThreadPoolExecutor(max_workers=1) as executor:
                    attempt = executor.submit(
                        AdmissionRegistry(contender).admit, run, identity, generation,
                    )
                    with self.assertRaisesRegex(
                        sqlite3.OperationalError, "database is locked",
                    ):
                        attempt.result(timeout=5)
                attempts.append(event_id)
            return event(connection, event_id, payload)

        with patch.object(contender, "_connect", side_effect=no_lock_wait):
            with patch.object(self.store, "_event", side_effect=compete_after_checks):
                result = self.enrolled_only(True)
            self.assertEqual(attempts, [enrolled_only_event_id(generation)])
            self.assertEqual(result["status"], "retired")
            with self.assertRaisesRegex(AdmissionClosed, "generation-not-open"):
                AdmissionRegistry(contender).admit(run, identity, generation)
        self.assertFalse(self.target.exists())
        self.assertEqual(self.wip_refs(), [result["wip_ref"]])
        with self.store.connection() as connection:
            self.assertIsNone(connection.execute(
                "SELECT 1 FROM bindings WHERE generation_id=?", (generation,),
            ).fetchone())

    def test_moved_wip_ref_stops_resumption(self):
        self.create()
        generation = GenerationEnrollment(self.store).inspect(self.target)
        self.interrupt_after_move()
        plan = retirement._event(
            self.store, retirement._event_id(generation, "planned"),
        )
        receipt = retirement._event(self.store, plan["preservation_id"])
        self.git("update-ref", receipt["wip_ref"], receipt["head_sha"])
        with self.assertRaisesRegex(StoreConflict, "wip-ref-missing-or-changed"):
            self.retire()
        private = Path(plan["container"]) / "tree"
        self.assertEqual((private / "work.txt").read_text(), "unfinished result")

    def test_name_reuse_does_not_redirect_old_generation_retry(self):
        self.create()
        result = self.retire()
        create_worktree(
            self.store, WorktreeSpec(self.repo, self.target, "HEAD", ("--detach",)),
            os.getpid(), "replacement-creator",
        )
        replacement = GenerationEnrollment(self.store).inspect(self.target)
        self.assertNotEqual(replacement, self.generation)
        (self.target / "replacement").write_text("keep")
        self.assertEqual(self.retire(), result)
        self.assertEqual((self.target / "replacement").read_text(), "keep")

    def test_completed_remove_can_be_acknowledged_after_interruption(self):
        self.create()
        native = retirement._git

        def interrupted(*arguments):
            result = native(*arguments)
            if "remove" in arguments:
                raise OSError("fixture interruption after removal")
            return result

        with self.container_plans(), patch.object(retirement, "_git", side_effect=interrupted):
            with self.assertRaisesRegex(OSError, "fixture interruption"):
                self.retire()
        self.assertEqual(self.retire()["status"], "retired")
        self.assertFalse(self.target.exists())

    def test_incomplete_git_move_keeps_private_data_and_public_replacement(self):
        self.create()
        native = retirement._git

        def interrupted(*arguments):
            if "move" in arguments:
                Path(arguments[-2]).rename(arguments[-1])
                raise OSError("fixture interruption before Git metadata update")
            return native(*arguments)

        with self.container_plans(), patch.object(retirement, "_git", side_effect=interrupted):
            with self.assertRaisesRegex(OSError, "fixture interruption"):
                self.retire()
        self.target.mkdir()
        (self.target / "replacement").write_text("keep")
        with self.assertRaisesRegex(ValueError, "git-directory-backlink-mismatch"):
            self.retire()
        plan = retirement._event(
            self.store, retirement._event_id(self.generation, "planned"),
        )
        private = Path(plan["container"]) / "tree"
        self.assertEqual((private / "work.txt").read_text(), "unfinished result")
        self.assertEqual((self.target / "replacement").read_text(), "keep")

    def test_resume_rechecks_private_identity_not_unobtainable_owner_evidence(self):
        """GH#40569: a relocated tree completes; its private identity still gates."""
        self.create()
        self.interrupt_after_move()
        plan = retirement._event(
            self.store, retirement._event_id(self.generation, "planned"),
        )
        marker = Path(plan["git_directory"]) / MARKER
        original = marker.read_bytes()
        value = json.loads(original)
        value["generation_id"] = str(uuid4())
        marker.write_text(json.dumps(value))
        with self.assertRaisesRegex(StoreConflict, "private-worktree-changed"):
            self.retire()
        marker.write_bytes(original)
        # Owner evidence gated relocation only, where it was already proven. A run
        # row that can never reach `ended` must not strand the relocated tree.
        run = str(uuid4())
        identity = adapter_for(self.store.installation_id()).capture(os.getpid())
        self.store.register(str(uuid4()), run, identity)
        self.store.bind(str(uuid4()), run, self.generation, str(self.target))
        self.assertEqual(self.retire()["status"], "retired")
        self.assertFalse(Path(plan["container"]).exists())

    def test_partial_remove_resumes_when_only_deletions_followed(self):
        self.create()
        self.interrupt_removal()
        report = cleanup_pass(self.store, self.cleanup_config(), self.output)
        self.assertEqual((report["retired"], report["failed"]), (1, 0), report)
        self.assertEqual(list(self.root.glob(".lifecycle-retire-*")), [])
        self.assertNotIn(".lifecycle-retire-", self.git("worktree", "list", "--porcelain"))
        files = self.wip_files(report["results"][0])
        self.assertEqual(files["work.txt"], "unfinished result")

    def test_partial_remove_keeps_data_written_after_removal_began(self):
        self.create()
        self.interrupt_removal(lambda tree: (tree / ".gitignore").write_text("late\n"))
        with self.assertRaisesRegex(ValueError, "interrupted-removal-content-changed"):
            self.retire()
        plan = retirement._event(
            self.store, retirement._event_id(self.generation, "planned"),
        )
        private = Path(plan["container"]) / "tree"
        self.assertEqual((private / ".gitignore").read_text(), "late\n")

    def test_partial_remove_resumes_after_git_deleted_its_link(self):
        self.create()
        self.interrupt_removal(lambda tree: (tree / ".git").unlink())
        report = cleanup_pass(self.store, self.cleanup_config(), self.output)
        self.assertEqual((report["retired"], report["failed"]), (1, 0), report)
        self.assertEqual(list(self.root.glob(".lifecycle-retire-*")), [])

    def test_relocated_retirement_completes_with_unended_run_row(self):
        """GH#40569 mode B: an interrupted teardown cannot strand a staged tree."""
        self.create()
        self.interrupt_after_move()
        run = str(uuid4())
        identity = adapter_for(self.store.installation_id()).capture(os.getpid())
        self.store.register(str(uuid4()), run, identity)
        self.store.bind(str(uuid4()), run, self.generation, str(self.target))
        report = cleanup_pass(self.store, self.cleanup_config(), self.output)
        self.assertEqual((report["retired"], report["failed"]), (1, 0), report)
        self.assertEqual(list(self.root.glob(".lifecycle-retire-*")), [])
        self.assertNotIn(".lifecycle-retire-", self.git("worktree", "list", "--porcelain"))

    def test_reuse_status_reports_private_container_tree_as_excluded(self):
        """GH#41374: a relocated tree is a stable `excluded` answer, not an error."""
        from worker_lifecycle import launch_state
        from worker_lifecycle.reuse_exclusion import reuse_status_or_excluded

        self.create()
        self.interrupt_after_move()
        plan = retirement._event(
            self.store, retirement._event_id(self.generation, "planned"),
        )
        private = Path(plan["container"]) / "tree"
        with self.assertRaisesRegex(StoreConflict, "generation-directory-mismatch"):
            launch_state.reuse_status(self.store.directory, private)
        status = reuse_status_or_excluded(self.store.directory, private)
        self.assertEqual(status["reuse"], "excluded")
        self.assertFalse(status["cleanup_authorized"])

    def test_reuse_status_keeps_other_admission_refusals_as_errors(self):
        from worker_lifecycle.reuse_exclusion import reuse_status_or_excluded

        def refuse(*_):
            raise AdmissionClosed("reuse-admission-evidence-unavailable")

        with self.assertRaisesRegex(AdmissionClosed, "evidence-unavailable"):
            reuse_status_or_excluded(self.store.directory, self.root, refuse)

        def closed(*_):
            raise AdmissionClosed("generation-not-open")

        status = reuse_status_or_excluded(self.store.directory, self.root, closed)
        self.assertEqual(status["reuse"], "excluded")

    def test_partial_remove_keeps_data_written_before_removal_was_journaled(self):
        self.create()
        record = retirement._record

        def late(store, generation, phase, data):
            if phase == "removing":
                plan = retirement._event(store, retirement._event_id(generation, "planned"))
                (Path(plan["container"]) / "tree" / ".gitignore").write_text("late\n")
            record(store, generation, phase, data)

        with patch.object(retirement, "_record", side_effect=late):
            self.interrupt_removal()
        with self.assertRaisesRegex(ValueError, "interrupted-removal-content-changed"):
            self.retire()

    def test_failed_resume_backs_off_instead_of_holding_the_slot(self):
        self.create()
        self.interrupt_removal(lambda tree: (tree / ".gitignore").write_text("late\n"))
        config = self.cleanup_config()
        report = cleanup_pass(self.store, config, self.output)
        self.assertEqual(report["failed"], 1, report)
        self.assertTrue(report["results"][0]["quarantined"], report)
        report = cleanup_pass(self.store, config, self.output)
        self.assertEqual((report["examined"], report["quarantined"]), (0, 1), report)

    def test_cleanup_cli_uses_controlled_registry_candidates(self):
        self.create()
        self.output.chmod(0o755)
        config = self.cleanup_config()
        entry = Path(__file__).resolve().parents[1] / "worker-registry.py"
        completed = subprocess.run(  # nosec B603 # disposable registry and repositories
            [sys.executable, "-E", "-s", "-B", str(entry), "--state-dir",
             str(self.store.directory), "cleanup", "--repos-config", str(config),
             "--output-root", str(self.output)],
            capture_output=True, check=True, timeout=120,
        )
        result = json.loads(completed.stdout)
        self.assertEqual((result["retired"], result["failed"]), (1, 0))
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o755)
        self.assertFalse(self.target.exists())
        files = self.wip_files(result["results"][0])
        self.assertEqual(files["work.txt"], "unfinished result")
        self.assertNotIn("cache.ignored", files)

    def test_writable_archive_root_prevents_retirement(self):
        self.create()
        self.output.chmod(0o777)
        with self.assertRaisesRegex(ValueError, "archive-path-externally-writable"):
            self.retire()
        self.assertTrue(self.target.exists())
        self.assertEqual(self.wip_refs(), [])

    def test_git_ref_retirement_writes_nothing_under_the_archive_root(self):
        """GH#42502: no archive directory, so an archive subdirectory is irrelevant."""
        self.create()
        parent = self.output / "fixture__repository" / "unattributed"
        parent.mkdir(parents=True)
        parent.chmod(0o777)
        self.assertEqual(self.retire()["status"], "retired")
        self.assertFalse(self.target.exists())
        self.assertEqual(list(parent.iterdir()), [])
        self.assertEqual(len(self.wip_refs()), 1)

    def test_cleanup_reconciles_planned_retirement_with_every_path_absent(self):
        """GH#42299: one terminal outcome, released admission, verified preservation."""
        plan = self.vanish_planned_retirement()
        receipt = retirement._event(self.store, plan["preservation_id"])
        config = self.cleanup_config()
        report = cleanup_pass(self.store, config, self.output)
        self.assertEqual((report["reconciled"], report["failed"]), (1, 0), report)
        result = report["results"][0]
        self.assertEqual((result["type"], result["outcome"], result["preservation"]),
                         ("retirement-absence-reconciled", "planned-retirement-absent",
                          "verified"), result)
        self.assertEqual(result["preservation_id"], plan["preservation_id"])
        self.assertNotIn("needs_attention", result)
        self.assertFalse(self.admitted())
        self.assertEqual((result["wip_ref"], result["wip_sha"]),
                         (receipt["wip_ref"], receipt["wip_sha"]))
        self.assertEqual(self.git("rev-parse", receipt["wip_ref"]), receipt["wip_sha"])
        self.assertEqual(cleanup_pass(self.store, config, self.output)["examined"], 0)
        replay = retirement_absence.reconcile_planned_absence(
            self.store, self.target, self.generation)
        self.assertEqual(replay["status"], result["status"])
        self.assertEqual(replay["preservation_id"], plan["preservation_id"])

    def test_planned_absence_without_resolvable_preservation_needs_attention(self):
        plan = self.vanish_planned_retirement()
        receipt = retirement._event(self.store, plan["preservation_id"])
        self.git("update-ref", "-d", receipt["wip_ref"])
        report = cleanup_pass(self.store, self.cleanup_config(), self.output)
        result = report["results"][0]
        self.assertEqual((report["reconciled"], report["failed"]), (1, 0), report)
        self.assertEqual((result["preservation"], result["needs_attention"]),
                         ("unverified", True), result)
        self.assertNotIn("preservation_id", result)
        self.assertEqual(report["needs_attention"], 1, report)
        self.assertFalse(self.admitted())
        self.assertEqual(self.wip_refs(), [])

    def test_planned_absence_with_admin_dir_present_keeps_finish_behaviour(self):
        plan = self.vanish_planned_retirement(keep_admin=True)
        self.assertIsNone(retirement_absence.reconcile_planned_absence(
            self.store, self.target, self.generation))
        report = cleanup_pass(self.store, self.cleanup_config(), self.output)
        self.assertEqual((report["reconciled"], report["failed"]), (0, 1), report)
        self.assertTrue(self.admitted())
        self.assertTrue(Path(plan["git_directory"]).is_dir())

    def test_cleanup_resumes_private_generation_not_public_replacement(self):
        self.create()
        self.interrupt_after_move()
        self.target.mkdir()
        (self.target / "replacement").write_text("keep")
        result = cleanup_pass(self.store, self.cleanup_config(), self.output)
        self.assertEqual((result["retired"], result["failed"]), (1, 0))
        self.assertEqual((self.target / "replacement").read_text(), "keep")
