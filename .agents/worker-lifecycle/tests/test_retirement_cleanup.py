"""Exercise cleanup passes and never-owned reclamation in disposable repositories."""

import json
import os
from pathlib import Path
import subprocess  # nosec B404 # fixed creator program in disposable repositories
import sys
import time
from unittest.mock import patch
from uuid import uuid4

from worker_lifecycle import (
    cleanup,
    finished_pull_requests,
    never_bound,
    never_owned,
    pull_requests,
    retirement,
)

from worker_lifecycle.admission import AdmissionClosed, AdmissionRegistry
from worker_lifecycle.cleanup import cleanup_pass, cleanup_worktree
from worker_lifecycle.never_owned import adopt_backlog, retire_enrolled_only
from worker_lifecycle.cleanup_plan import (
    enrolled_only_event_id, never_owned_authorized, prepare_cleanup,
)
from worker_lifecycle.creation import WorktreeSpec, create_worktree
from worker_lifecycle.enrollment import GenerationEnrollment
from worker_lifecycle.hold_policy import HoldSchedule
from worker_lifecycle import unowned_evidence as unowned
from worker_lifecycle.unowned_evidence import (
    UNOWNED_AUTHORIZED, authorize as authorize_unowned, unowned_authorized, unowned_event_id,
)
from worker_lifecycle.recovery import prepare_retirement, recovery_evidence
from worker_lifecycle.runtime import adapter_for
from worker_lifecycle.storage import LifecycleRegistry, StoreConflict

from tests.test_retirement import RetirementFixtures


class RetirementCleanupContract(RetirementFixtures):
    def test_cleanup_pass_holds_tree_with_open_pull_request(self):
        prs = self.open_pr_fixture()
        config = self.cleanup_config()
        with patch.object(pull_requests, "open_pull_requests", return_value=prs) as lookup:
            report = cleanup_pass(self.store, config, self.output)
        self.assertEqual((report["retired"], report["held"], report["failed"]), (0, 1, 0))
        self.assertEqual(report["results"][0]["reason"], "open-pull-request")
        lookup.assert_called_once_with("fixture/repository")
        self.assertTrue((self.target / "work.txt").exists())
        self.assertEqual(list(self.output.iterdir()), [])
        # Once the PR is no longer open, normal retirement proceeds at the re-check.
        self.recheck_due()
        with patch.object(pull_requests, "open_pull_requests", return_value=[]):
            report = cleanup_pass(self.store, config, self.output)
        self.assertEqual(report["retired"], 1)
        self.assertFalse(self.target.exists())

    def test_cleanup_pass_holds_when_pull_request_state_unavailable(self):
        self.open_pr_fixture()
        failure = subprocess.CalledProcessError(1, ["gh", "api"])
        with patch.object(pull_requests, "open_pull_requests", side_effect=failure):
            report = cleanup_pass(self.store, self.cleanup_config(), self.output)
        result = report["results"][0]
        self.assertEqual((report["held"], report["failed"]), (1, 0))
        self.assertEqual(result["reason"], "pull-request-state-unavailable")
        self.assertNotIn("quarantined", result)
        self.assertTrue(self.target.exists())

    def test_cleanup_pass_resumes_planned_retirement_despite_open_pull_request(self):
        prs = self.open_pr_fixture()
        self.interrupt_after_move()
        with patch.object(pull_requests, "open_pull_requests", return_value=prs) as lookup:
            report = cleanup_pass(self.store, self.cleanup_config(), self.output)
        self.assertEqual((report["retired"], report["failed"]), (1, 0))
        lookup.assert_not_called()

    def test_explicit_cleanup_accepts_registered_quiet_repository(self):
        self.create()
        config = self.cleanup_config(maintenance=False, pulse=False)
        report = cleanup_pass(self.store, config, self.output)
        self.assertEqual((report["retired"], report["held"]), (0, 1))
        self.assertEqual(report["results"][0]["status"], "outside-maintenance-scope")
        self.assertTrue(self.target.exists())
        self.assertEqual(list(self.output.iterdir()), [])
        result = cleanup_worktree(self.store, config, self.output, self.target)
        self.assertEqual(result["status"], "retired")
        self.assertFalse(self.target.exists())
        self.assertEqual(self.wip_files(result)["work.txt"], "unfinished result")

    def test_explicit_cleanup_cli_resumes_missing_source_and_preserves_branch(self):
        self.create()
        retirement._git("-C", str(self.target), "checkout", "-b", "preserved-branch")
        head = self.git("rev-parse", "preserved-branch")
        self.interrupt_after_move()
        entry = Path(__file__).resolve().parents[1] / "worker-registry.py"
        completed = subprocess.run(  # nosec B603 # real CLI, disposable fixture
            [sys.executable, "-E", "-s", "-B", str(entry), "--state-dir",
             str(self.store.directory), "cleanup-worktree", "--path", str(self.target),
             "--repos-config", str(self.cleanup_config()),
             "--output-root", str(self.output)],
            capture_output=True, check=True, timeout=120,
        )
        result = json.loads(completed.stdout)
        self.assertEqual(result["status"], "retired", result)
        self.assertEqual(self.git("rev-parse", "preserved-branch"), head)
        self.assertEqual(list(self.root.glob(".lifecycle-retire-*")), [])
        self.assertEqual(self.wip_files(result)["work.txt"], "unfinished result")
        # The WIP commit sits on the branch tip, which cleanup leaves untouched.
        self.assertEqual(self.git("rev-parse", f"{result['wip_sha']}^1"), head)

    def test_explicit_resume_keeps_repository_scope(self):
        self.create()
        self.interrupt_after_move()
        result = cleanup_worktree(
            self.store, self.cleanup_config(local_only=True), self.output, self.target,
        )
        self.assertEqual(result["status"], "outside-maintenance-scope")
        self.assertTrue(list(self.root.glob(".lifecycle-retire-*/tree")))

    def test_explicit_resume_does_not_select_plan_for_existing_replacement(self):
        self.create()
        self.interrupt_after_move()
        self.target.mkdir()
        (self.target / "replacement").write_text("keep")
        with self.assertRaises((ValueError, OSError, subprocess.SubprocessError)):
            cleanup_worktree(self.store, self.cleanup_config(), self.output, self.target)
        self.assertEqual((self.target / "replacement").read_text(), "keep")
        self.assertTrue(list(self.root.glob(".lifecycle-retire-*/tree")))

    def test_explicit_cleanup_absence_without_plan_is_not_authorized(self):
        with self.assertRaisesRegex(ValueError, "retirement-plan-missing"):
            cleanup_worktree(self.store, self.cleanup_config(), self.output, self.target)

    def test_explicit_cleanup_still_requires_registered_nonlocal_repository(self):
        self.create()
        for settings in ({"local_only": True}, {"slug": "invalid"},
                         {"path": str(self.root / "unregistered")}):
            result = cleanup_worktree(
                self.store, self.cleanup_config(**settings), self.output, self.target,
            )
            self.assertEqual(result["status"], "outside-maintenance-scope")
            self.assertTrue(self.target.exists())
        config = self.root / "empty-repos.json"
        config.write_text(json.dumps({"initialized_repos": []}))
        result = cleanup_worktree(self.store, config, self.output, self.target)
        self.assertEqual(result["status"], "outside-maintenance-scope")
        self.assertTrue(self.target.exists())
        self.assertEqual(list(self.output.iterdir()), [])

    def test_enrolled_only_accepts_registered_quiet_repository(self):
        self.git("worktree", "add", "--detach", str(self.target), "HEAD")
        GenerationEnrollment(self.store).resolve(self.target, create=True)
        config = self.cleanup_config(maintenance=False, pulse=False)
        preview = retire_enrolled_only(
            self.store, config, self.output, self.target, False,
        )
        self.assertEqual(preview["status"], "enrolled-only-preview")
        result = retire_enrolled_only(
            self.store, config, self.output, self.target, True,
        )
        self.assertEqual(result["status"], "retired")
        self.assertFalse(self.target.exists())

    def test_reclaim_unowned_retires_on_evidence_without_confirmation(self):
        generation = self.unowned_fixture()
        result = self.reclaim()
        self.assertEqual(result["status"], "retired", result)
        self.assertFalse(self.target.exists())
        self.assertEqual(self.wip_refs(), [result["wip_ref"]])
        event = retirement._event(self.store, unowned_event_id(generation))
        self.assertEqual(event["type"], UNOWNED_AUTHORIZED)
        self.assertEqual((event["owner_check"], event["git_state"], event["path"]),
                         ("never-bound", "nothing-to-lose", str(self.target)))
        self.assertTrue(event["fingerprint"] and event["checked_at"])
        self.assertNotIn("operator_confirmed", event)
        self.assertIsNone(retirement._event(self.store, enrolled_only_event_id(generation)))

    def test_reclaim_unowned_authorization_is_idempotent_and_read_by_readers(self):
        generation = self.unowned_fixture()
        self.assertFalse(never_owned_authorized(self.store, generation))
        self.assertIsNone(authorize_unowned(self.store, self.target, generation, []))
        first = retirement._event(self.store, unowned_event_id(generation))
        self.assertIsNone(authorize_unowned(self.store, self.target, generation, []))
        self.assertEqual(retirement._event(self.store, unowned_event_id(generation)), first)
        self.assertEqual(self.admission_state(generation), "closed")
        self.assertTrue(unowned_authorized(self.store, generation))
        self.assertTrue(never_owned_authorized(self.store, generation))
        evidence = recovery_evidence(self.store, self.target, generation)
        self.assertEqual(evidence["authorization"], "reclaim")
        self.assertNotIn("operator_confirmed", evidence)
        prepared = prepare_cleanup(self.store, self.target)
        self.assertEqual(prepared["status"], "registered-runs-ended")
        retirement._validate_owner_evidence(self.store, generation)

    def test_reclaim_unowned_refuses_local_state_and_keeps_admission_open(self):
        def dirty():
            (self.target / "untracked.txt").write_text("keep")

        def unpushed():
            retirement._git("-C", str(self.target), "-c", "user.name=Fixture",
                            "-c", "user.email=fixture@example.invalid", "commit", "-q",
                            "--allow-empty", "-m", "local only")

        for change, reason in ((dirty, "uncommitted-changes"),
                               (unpushed, "unpushed-commits-1")):
            with self.subTest(reason=reason):
                # A refused path keeps its reservation, so each case gets its own.
                self.target = self.root / f"tree {reason}"
                generation = self.unowned_fixture()
                change()
                result = self.reclaim()
                self.assertEqual((result["status"], result["reason"]),
                                 ("reclaim-refused", reason))
                self.assertTrue(self.target.exists())
                self.assertEqual(self.admission_state(generation), "open")
                self.assertIsNone(retirement._event(self.store, unowned_event_id(generation)))
                self.assertFalse(never_owned_authorized(self.store, generation))

    def test_reclaim_unowned_refuses_change_during_check(self):
        generation = self.unowned_fixture()
        taken = unowned.fingerprint_state
        calls = []

        def change_after_check(path, **options):
            state = taken(path, **options)
            if not calls:  # Only the first read judges; the second is the CAS.
                (path / "late.txt").write_text("arrived during the check")
            calls.append(path)
            return state

        with patch.object(unowned, "fingerprint_state", side_effect=change_after_check):
            result = self.reclaim()
        self.assertEqual((result["status"], result["reason"]),
                         ("reclaim-refused", "evidence-changed"))
        self.assertTrue((self.target / "late.txt").exists())
        self.assertEqual(self.admission_state(generation), "open")

    def test_reclaim_unowned_reader_requires_recorded_facts(self):
        generation = self.unowned_fixture()
        self.assertIsNone(authorize_unowned(self.store, self.target, generation, []))
        self.assertTrue(unowned_authorized(self.store, generation))
        event = retirement._event(self.store, unowned_event_id(generation))
        with self.store.connection(write=True) as connection:
            connection.execute("UPDATE events SET payload=? WHERE event_id=?",
                               (json.dumps(dict(event, fingerprint="")),
                                unowned_event_id(generation)))
        self.assertFalse(unowned_authorized(self.store, generation))

    def test_reclaim_unowned_refused_replay_names_standing_authorization(self):
        """A crash after authorization, then an edit: the refusal must not imply the tree is kept."""
        generation = self.unowned_fixture()
        self.assertIsNone(authorize_unowned(self.store, self.target, generation, []))
        (self.target / "after-crash.txt").write_text("edit")
        result = self.reclaim()
        self.assertEqual((result["status"], result["reason"], result.get("standing_authorization")),
                         ("reclaim-refused", "uncommitted-changes", True), result)
        self.assertEqual(self.admission_state(generation), "closed")
        self.assertTrue(self.target.exists())
        # A first refusal has no standing authorization to report.
        self.target = self.root / "fresh tree"
        fresh = self.unowned_fixture()
        (self.target / "untracked.txt").write_text("keep")
        self.assertNotIn("standing_authorization", self.reclaim())
        self.assertEqual(self.admission_state(fresh), "open")

    def test_legacy_recovery_evidence_does_not_block_reclaim(self):
        """A legacy recovery record for the same tree is reused, not a conflict."""
        generation = self.unowned_fixture()
        self.assertIsNone(authorize_unowned(self.store, self.target, generation, []))
        evidence = recovery_evidence(self.store, self.target, generation)
        legacy = {key: value for key, value in evidence.items() if key != "authorization"}
        legacy["operator_confirmed"] = True
        recovered = retirement._event_id(generation, "recovered")
        with self.store.connection(write=True) as connection:
            self.store._event(connection, recovered, legacy)
        prepared = prepare_retirement(self.store, self.target, generation, True)
        self.assertEqual(prepared["status"], "registered-runs-ended")
        self.assertEqual(retirement._event(self.store, recovered), legacy)
        # A record for a different tree still conflicts.
        with self.store.connection(write=True) as connection:
            connection.execute("UPDATE events SET payload=? WHERE event_id=?",
                               (json.dumps(dict(legacy, directory_identity=[0, 0])), recovered))
        with self.assertRaises(StoreConflict):
            prepare_retirement(self.store, self.target, generation, True)

    def test_reclaim_unowned_refuses_any_admitted_run(self):
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.create()
        self.assertEqual(self.reclaim()["status"], "not-enrolled-only")
        self.assertTrue(self.target.exists())

    def test_reclaim_unowned_cli_retires_without_confirmation(self):
        generation = self.unowned_fixture()
        entry = Path(__file__).resolve().parents[1] / "worker-registry.py"
        completed = subprocess.run(  # nosec B603 # disposable registry and repositories
            [sys.executable, "-E", "-s", "-B", str(entry), "--state-dir",
             str(self.store.directory), "reclaim-unowned", "--repos-config",
             str(self.cleanup_config()), "--output-root", str(self.output),
             "--path", str(self.target)],
            capture_output=True, check=True, timeout=120,
        )
        self.assertEqual(json.loads(completed.stdout)["status"], "retired")
        self.assertFalse(self.target.exists())
        self.assertIsNotNone(retirement._event(self.store, unowned_event_id(generation)))

    def test_cleanup_retires_never_owned_tree_on_finished_pull_request(self):
        for state in ("MERGED", "CLOSED"):
            with self.subTest(state=state):
                self.target = self.root / f"tree {state}"
                generation = self.unowned_fixture()
                result = self.finished_pass(state=state, prs=False)
                self.assertEqual(result["retired"], 1, result)
                self.assertFalse(self.target.exists())
                event = retirement._event(self.store, unowned_event_id(generation))
                self.assertEqual(event["git_state"], "nothing-to-lose")
                self.assertEqual(result["results"][0]["decision"], "remove-candidate")

    def test_cleanup_archives_local_state_before_retiring_a_finished_tree(self):
        generation = self.unowned_fixture()
        (self.target / "keep.txt").write_text("local work")
        result = self.finished_pass(state="CLOSED", prs=False)
        self.assertEqual(result["retired"], 1, result)
        self.assertFalse(self.target.exists())
        self.assertEqual(self.wip_files(result["results"][0])["keep.txt"], "local work")
        event = retirement._event(self.store, unowned_event_id(generation))
        self.assertEqual((event["git_state"], event["pull_request"]),
                         ("archive-first", {"state": "closed", "numbers": [7]}))
        self.assertEqual(result["results"][0]["decision"], "archive-candidate")

    def test_cleanup_holds_unfinished_or_unknown_pull_requests(self):
        cases = (("open", [{"number": 7, "state": "OPEN", "headRefOid": "0" * 40}],
                  "pull-request-open"),
                 ("none", [], "pull-request-not-found"),
                 ("unreadable", None, "pull-request-state-unknown"),
                 ("odd-state", [{"number": 7, "state": "DRAFT", "headRefOid": "0" * 40}],
                  "pull-request-state-unknown"))
        for name, lookup, reason in cases:
            with self.subTest(case=name):
                self.target = self.root / f"tree {name}"
                generation = self.unowned_fixture()
                result = self.finished_pass(prs=lookup)
                self.assertEqual(result["retired"], 0, result)
                row = next(item for item in result["results"] if item["path"] == str(self.target))
                self.assertEqual((row["status"], row["reason"]), ("held", reason))
                self.assertTrue(self.target.exists())
                self.assertEqual(self.admission_state(generation), "open")
                self.assertIsNone(retirement._event(self.store, unowned_event_id(generation)))

    def test_finished_pull_request_does_not_override_a_live_owner(self):
        live = self.root / "live finished"
        create_worktree(
            self.store, WorktreeSpec(self.repo, live, "HEAD", ("--detach",)),
            os.getpid(), "live-finished-fixture",
        )
        result = self.finished_pass(state="MERGED")
        self.assertEqual((result["retired"], result["results"][0]["status"]),
                         (0, "waiting-for-runs"), result)
        self.assertTrue(live.exists())

    def test_finished_authorization_never_accepts_local_state_without_pull_request(self):
        generation = self.unowned_fixture()
        (self.target / "keep.txt").write_text("local work")
        self.assertEqual(authorize_unowned(self.store, self.target, generation, []),
                         "uncommitted-changes")
        self.assertEqual(
            authorize_unowned(self.store, self.target, generation, [],
                              {"state": "open", "numbers": [7]}),
            "pull-request-evidence-invalid")
        self.assertEqual(self.admission_state(generation), "open")

    def test_cleanup_retires_never_bound_tree_past_its_grace(self):
        generation = self.never_bound_fixture("lost-dispatch")
        result = self.finished_pass(prs=[])
        self.assertEqual((result["retired"], result["never_bound_authorized"]), (1, 1), result)
        self.assertEqual(result["results"][0]["never_bound"], "authorized")
        self.assertFalse(self.target.exists())
        self.assertEqual(self.wip_refs(), [result["results"][0]["wip_ref"]])
        event = retirement._event(self.store, unowned_event_id(generation))
        self.assertEqual((event["owner_check"], event["git_state"]),
                         ("never-bound", "nothing-to-lose"))
        self.assertNotIn("pull_request", event)
        self.git("rev-parse", "--verify", "refs/heads/branch-lost-dispatch")  # Branch kept.

    def test_cleanup_reviews_every_row_before_retiring_the_queue(self):
        """GH#42463: retirements wait for the review, then retire in queue order."""
        targets = [self.root / "worktrees" / name for name in ("lost-one", "lost-two")]
        for target in targets:
            self.never_bound_fixture(target.name)
        result = self.finished_pass(prs=[])
        self.assertEqual(
            (result["examined"], result["retirement_queued"], result["retired"],
             result["retirement_deferred"], result["never_bound_authorized"]),
            (2, 2, 2, 0, 2), result)
        self.assertEqual([row["status"] for row in result["results"]], ["retired", "retired"])
        self.assertFalse(any(target.exists() for target in targets))

    def test_cleanup_holds_never_bound_trees_that_do_not_qualify(self):
        def untracked():
            (self.target / "untracked.txt").write_text("keep")

        def unpushed():
            retirement._git("-C", str(self.target), "-c", "user.name=Fixture",
                            "-c", "user.email=fixture@example.invalid", "commit", "-q",
                            "--allow-empty", "-m", "local only")

        def lock():
            self.git("worktree", "lock", str(self.target))

        cases = (("young", {"age": 60}, None, "never-bound-grace"),
                 ("outside", {"in_base": False}, None, "never-bound-outside-worktree-base"),
                 ("untracked", {}, untracked, "uncommitted-changes"),
                 ("unpushed", {}, unpushed, "unpushed-commits-1"),
                 ("locked", {}, lock, "git-worktree-locked"))
        for name, options, change, refusal in cases:
            with self.subTest(case=name):
                generation = self.never_bound_fixture(name, **options)
                if change is not None:
                    change()
                result = self.finished_pass(prs=[])
                row = next(item for item in result["results"] if item["path"] == str(self.target))
                # An existing named hold (a Git lock) stops the pass before this check.
                self.assertEqual((row["status"], row.get("never_bound", row["reason"])),
                                 ("held", refusal), row)
                self.assertEqual(result["never_bound_authorized"], 0)
                self.assertTrue(self.target.exists())
                self.assertEqual(self.admission_state(generation), "open")
                self.assertIsNone(retirement._event(self.store, unowned_event_id(generation)))

    def test_never_bound_tree_in_grace_is_rechecked_hourly(self):
        """GH#42370: the grace, not the finished-PR reason, schedules the re-check."""
        generation = self.never_bound_fixture("in-grace", age=60)
        with patch.object(finished_pull_requests, "registry_prs",
                          side_effect=AssertionError("live PR lookup")) as lookup:
            result = cleanup_pass(self.store, self.cleanup_config(), self.output)
        # The grace holds directly: no per-branch `gh` lookup only to overwrite it.
        lookup.assert_not_called()
        row = next(item for item in result["results"] if item["path"] == str(self.target))
        self.assertEqual((row["status"], row["reason"], row["never_bound"]),
                         ("held", never_bound.GRACE, never_bound.GRACE), row)
        self.assertEqual(row["recheck_seconds"], 3600, row)
        entry = HoldSchedule(self.store.directory).entries[generation]
        self.assertEqual((entry["reason"], entry["attention"]), (never_bound.GRACE, False))

    def test_never_bound_closure_skips_any_owned_generation(self):
        os.environ["AIDEVOPS_WORKTREE_BASE_DIR"] = str(self.root)
        self.create()  # A creation receipt and a bound run.
        generation = GenerationEnrollment(self.store).inspect(self.target)
        scope = cleanup.CleanupScope({}, self.output)
        self.assertEqual(never_bound.close_never_bound(self.store, scope, generation, self.target),
                         never_bound.OWNED)
        self.assertEqual(self.admission_state(generation), "open")

    def test_never_bound_closure_races_admission_in_one_writer(self):
        scope = cleanup.CleanupScope({}, self.output)
        identity = adapter_for(self.store.installation_id()).capture(os.getpid())
        # Closure committed first: a late launch is denied.
        generation = self.never_bound_fixture("closed-first")
        self.assertIsNone(never_bound.close_never_bound(self.store, scope, generation, self.target))
        with self.assertRaisesRegex(AdmissionClosed, "generation-not-open"):
            AdmissionRegistry(self.store).admit(str(uuid4()), identity, generation)
        # A run admitted between the checks and the closure: closure refuses.
        generation = self.never_bound_fixture("admitted-first")
        close = AdmissionRegistry.close_unowned

        def admit_first(registry, event_id, generation_id, payload):
            AdmissionRegistry(LifecycleRegistry(self.store.directory)).admit(
                str(uuid4()), identity, generation_id)
            return close(registry, event_id, generation_id, payload)

        with patch.object(AdmissionRegistry, "close_unowned", new=admit_first):
            self.assertEqual(
                never_bound.close_never_bound(self.store, scope, generation, self.target),
                "generation-has-admitted-owner")
        self.assertEqual(self.admission_state(generation), "open")
        self.assertIsNone(retirement._event(self.store, unowned_event_id(generation)))
        self.assertTrue(self.target.exists())

    def test_never_bound_closure_replay_writes_no_second_authorization(self):
        scope = cleanup.CleanupScope({}, self.output)
        generation = self.never_bound_fixture("replayed")
        self.assertIsNone(never_bound.close_never_bound(self.store, scope, generation, self.target))
        first = retirement._event(self.store, unowned_event_id(generation))
        self.assertEqual(never_bound.close_never_bound(self.store, scope, generation, self.target),
                         "never-bound-admission-not-open")
        self.assertEqual(self.authorizations(), 1)
        self.assertEqual(retirement._event(self.store, unowned_event_id(generation)), first)
        # The standing authorization retires through the ordinary pass.
        result = self.finished_pass(prs=[])
        self.assertEqual(result["retired"], 1, result)
        self.assertEqual(self.authorizations(), 1)
        self.assertFalse(self.target.exists())

    def test_adopt_backlog_enrolls_and_retires_finished_trees_once(self):
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        backlog = self.root / "backlog"
        backlog.mkdir()
        finished, open_tree = backlog / "finished", backlog / "open"
        self.git("worktree", "add", "--detach", str(finished), "HEAD")
        self.git("worktree", "add", "--detach", str(open_tree), "HEAD")

        def lookup(path, slug, cache, timeout):
            state = "MERGED" if path.name == "finished" else "OPEN"
            return [{"number": 7, "state": state, "headRefOid": "0" * 40}]

        with patch.object(finished_pull_requests, "registry_prs", side_effect=lookup), \
                patch.object(never_owned, "registry_prs", side_effect=lookup):
            report = adopt_backlog(self.store, self.cleanup_config(), self.output, backlog)
            self.assertEqual((report["adopted"], report["retired"], report["held"]), (1, 1, 1),
                             report)
            self.assertFalse(finished.exists())
            self.assertTrue(open_tree.exists())
            with self.assertRaisesRegex(ValueError, "not-enrolled"):  # Never enrolled.
                GenerationEnrollment(self.store).inspect_retirement(open_tree)
            rerun = adopt_backlog(self.store, self.cleanup_config(), self.output, backlog)
            self.assertEqual((rerun["adopted"], rerun["retired"]), (0, 0))

    def test_adopt_backlog_skips_enrolled_unreadable_and_out_of_scope_trees(self):
        backlog = self.root / "backlog"
        backlog.mkdir()
        enrolled = backlog / "enrolled"
        self.git("worktree", "add", "--detach", str(enrolled), "HEAD")
        GenerationEnrollment(self.store).resolve(enrolled, create=True)
        lone = backlog / "unlookable"
        self.git("worktree", "add", "--detach", str(lone), "HEAD")
        (backlog / "plain").mkdir()
        with patch.object(never_owned, "registry_prs", return_value=None):
            report = adopt_backlog(self.store, self.cleanup_config(), self.output, backlog)
        self.assertEqual((report["adopted"], report["retired"], report["held"]), (0, 0, 1))
        self.assertEqual(report["results"][0]["reason"], "pull-request-state-unknown")
        self.assertTrue(enrolled.exists() and lone.exists())
        with self.assertRaisesRegex(ValueError, "not-enrolled"):
            GenerationEnrollment(self.store).inspect_retirement(lone)
        outside = adopt_backlog(self.store, self.cleanup_config(local_only=True),
                                self.output, backlog)
        self.assertEqual(outside["retired"], 0)
        self.assertTrue(lone.exists())

    def test_cleanup_respects_maintenance_scope_and_live_owner(self):
        self.create()
        for settings in ({"maintenance": False}, {"local_only": True}):
            self.recheck_due()
            result = cleanup_pass(
                self.store, self.cleanup_config(**settings), self.output,
            )
            self.assertEqual((result["retired"], result["held"]), (0, 1))
            self.assertTrue(self.target.exists())
        live = self.root / "live"
        create_worktree(
            self.store, WorktreeSpec(self.repo, live, "HEAD", ("--detach",)),
            os.getpid(), "live-cleanup-fixture",
        )
        # Remove the ended fixture through its normal executor first.
        self.retire()
        result = cleanup_pass(self.store, self.cleanup_config(), self.output)
        self.assertEqual((result["retired"], result["held"]), (0, 1))
        self.assertTrue(live.exists())
        self.assertEqual(result["results"][0]["status"], "waiting-for-runs")

    def test_cleanup_pass_skips_persistent_buzz_agent_homes_without_closing_admission(self):
        """GH#42082: registry cleanup never closes admission on persistent Buzz homes."""
        from worker_lifecycle.launch_state import reuse_status

        buzz_base = self.root / "worktrees-buzz"
        buzz_base.mkdir(mode=0o700)
        branch_home = self.root / "legacy-buzz-home"
        base_home = buzz_base / "repo-buzz-host-helper"
        self.git("worktree", "add", "-q", "-b", "buzz/test-host/build-plus",
                 str(branch_home), "HEAD")
        self.git("worktree", "add", "-q", "-b", "feature/in-buzz-base",
                 str(base_home), "HEAD")
        admit_program = (
            "import os,sys; from pathlib import Path; "
            "from worker_lifecycle.session import admit_session; "
            "from worker_lifecycle.storage import LifecycleRegistry; "
            "store = LifecycleRegistry(Path(sys.argv[1])); "
            "admit_session(store, Path(sys.argv[2]), os.getpid(), sys.argv[3])"
        )
        for index, home in enumerate((branch_home, base_home)):
            subprocess.run(  # nosec B603 # fixture paths are argv, no shell
                [sys.executable, "-E", "-s", "-B", "-c", admit_program,
                 str(self.store.directory), str(home), f"buzz-session-{index}"],
                cwd=Path(__file__).resolve().parents[1],
                check=True, capture_output=True, timeout=30,
            )
            self.git("worktree", "lock", "--reason",
                     "aidevops persistent Buzz agent home (GH#41521)", str(home))
        with patch.dict(os.environ, {"AIDEVOPS_BUZZ_WORKTREE_BASE_DIR": str(buzz_base)}):
            report = cleanup_pass(self.store, self.cleanup_config(), self.output)
        self.assertEqual((report["retired"], report["held"], report["failed"]),
                         (0, 2, 0), report)
        self.assertEqual([item["reason"] for item in report["results"]],
                         ["persistent-agent-worktree", "persistent-agent-worktree"])
        for home in (branch_home, base_home):
            self.assertTrue(home.exists())
            self.assertEqual(reuse_status(self.store.directory, home)["reuse"], "eligible")
            generation = GenerationEnrollment(self.store).inspect(home)
            with self.store.connection() as connection:
                row = connection.execute(
                    "SELECT state FROM generation_admissions WHERE generation_id=?",
                    (generation,),
                ).fetchone()
            self.assertEqual(row["state"], "open")

    def test_cleanup_pass_holds_operator_locked_tree_with_admission_open(self):
        """GH#42082: cleanup_pass holds a locked worktree before closing admission."""
        self.create()
        generation = GenerationEnrollment(self.store).inspect(self.target)
        self.git("worktree", "lock", "--reason", "operator hold", str(self.target))
        held = cleanup_pass(self.store, self.cleanup_config(), self.output)
        self.assertEqual((held["retired"], held["held"], held["failed"]), (0, 1, 0), held)
        self.assertEqual(held["results"][0]["reason"], "git-worktree-locked")
        with self.store.connection() as connection:
            row = connection.execute(
                "SELECT state FROM generation_admissions WHERE generation_id=?",
                (generation,),
            ).fetchone()
        self.assertEqual(row["state"], "open")
        self.git("worktree", "unlock", str(self.target))
        self.recheck_due()
        retired = cleanup_pass(self.store, self.cleanup_config(), self.output)
        self.assertEqual((retired["retired"], retired["held"], retired["failed"]),
                         (1, 0, 0), retired)
        self.assertFalse(self.target.exists())

    def test_cleanup_rotates_unproven_generations_without_adopting_them(self):
        for name in ("unknown-one", "unknown-two"):
            path = self.root / name
            self.git("worktree", "add", "--detach", str(path), "HEAD")
            GenerationEnrollment(self.store).resolve(path, create=True)
        config = self.cleanup_config()
        results = [cleanup_pass(self.store, config, self.output, limit=1)
                   for _ in range(3)]
        ids = [result["results"][0]["generation_id"] for result in results]
        self.assertNotEqual(ids[0], ids[1])
        self.assertEqual(ids[0], ids[2])
        self.assertTrue(all(result["held"] == 1 for result in results))
        self.assertEqual(list(self.output.iterdir()), [])

    def test_child_retains_lock_after_controller_death(self):
        import time

        ready = self.root / "child-ready"
        release = self.root / "child-release"
        generation = str(uuid4())
        child = (
            "import sys,time; from pathlib import Path; "
            "Path(sys.argv[1]).touch(); deadline=time.monotonic()+10\n"
            "while not Path(sys.argv[2]).exists() and time.monotonic()<deadline:\n"
            " time.sleep(.02)\n"
        )
        program = (
            "import sys; from pathlib import Path; "
            "from worker_lifecycle.retirement import _lock; "
            "from worker_lifecycle.preservation import _run; "
            "from worker_lifecycle.storage import LifecycleRegistry\n"
            "with _lock(LifecycleRegistry(Path(sys.argv[1])), sys.argv[2]):\n"
            " _run([sys.executable,'-E','-s','-B','-c',sys.argv[3],"
            "sys.argv[4],sys.argv[5]])\n"
        )
        with subprocess.Popen(  # nosec B603 # owned finite fixture processes
            [sys.executable, "-E", "-s", "-B", "-c", program,
             str(self.store.directory), generation, child, str(ready), str(release)],
            cwd=Path(__file__).resolve().parents[1],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        ) as controller:
            try:
                deadline = time.monotonic() + 5
                while not ready.exists() and time.monotonic() < deadline:
                    time.sleep(.02)
                self.assertTrue(ready.exists(), "owned child did not become ready")
                controller.kill()
                controller.communicate(timeout=5)
                with self.assertRaises(BlockingIOError):
                    with retirement._lock(self.store, generation):
                        pass
            finally:
                release.touch()
                if controller.poll() is None:
                    controller.communicate(timeout=15)
                # The owned child exits naturally; never signal a recycled PID.
                deadline = time.monotonic() + 5
                while True:
                    try:
                        with retirement._lock(self.store, generation):
                            break
                    except BlockingIOError:
                        if time.monotonic() >= deadline:
                            self.fail("owned child did not release its lock")
                        time.sleep(.02)
