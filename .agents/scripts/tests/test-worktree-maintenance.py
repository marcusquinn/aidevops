#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Maintenance authorization is distinct from missing historical completion."""

import importlib.util
from contextlib import closing
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import worktree_maintenance_boundary as boundary

SPEC = importlib.util.spec_from_file_location("maintenance", SCRIPTS / "worktree-maintenance.py")
maintenance = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(maintenance)
BASH = maintenance.executable("bash")
GIT = maintenance.executable("git")


class MaintenanceBoundaryTests(unittest.TestCase):
    def test_context_requires_no_service_or_admin_commands(self):
        with patch.object(boundary.sys, "platform", "linux"), patch.object(os, "getuid", return_value=1000), \
                patch.object(Path, "read_text", return_value="fixture-boot\n"), \
                patch.object(subprocess, "run", side_effect=AssertionError("unexpected process")):
            self.assertEqual(boundary.observe(), {"uid": 1000, "boot_id": "fixture-boot", "mode": "user-space"})

    def test_root_and_unsupported_platform_refuse(self):
        for platform, uid in (("linux", 0), ("darwin", 1000)):
            with self.subTest(platform=platform, uid=uid), patch.object(boundary.sys, "platform", platform), \
                    patch.object(os, "getuid", return_value=uid), self.assertRaises(ValueError):
                boundary.observe()

    def test_require_unused_never_enumerates_processes(self):
        with tempfile.TemporaryDirectory() as directory, \
                patch.object(os, "listdir", side_effect=AssertionError("unexpected process scan")), \
                patch.object(subprocess, "run", side_effect=AssertionError("unexpected process")):
            boundary.require_unused(Path(directory))

    def test_foreign_owned_source_refuses(self):
        uid = os.getuid()
        with tempfile.TemporaryDirectory() as directory, patch.object(os, "getuid", return_value=uid + 1), \
                self.assertRaisesRegex(ValueError, "source-owner-mismatch"):
            boundary.require_unused(Path(directory))


class MaintenancePlanTests(unittest.TestCase):
    def value(self):
        return {"schema": maintenance.SCHEMA, "machine": "fixture-machine",
                "uid": os.getuid(), "created_at": time.time(), "entries": []}

    def test_enrollment_and_owner_refusals_precede_global_visibility(self):
        with tempfile.TemporaryDirectory() as directory:
            for reason in ("maintenance:not-legacy-running", "maintenance:live-owner"):
                with self.subTest(reason=reason), patch.object(boundary, "observe"), \
                        patch.object(maintenance, "legacy", side_effect=ValueError(reason)), \
                        patch.object(boundary, "require_unused") as visibility, \
                        self.assertRaisesRegex(ValueError, reason):
                    maintenance.candidate(Path(directory).resolve(), {})
                visibility.assert_not_called()

    def test_plan_batch_reports_unexamined_worktrees_without_authorizing_them(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            listing = "\n\n".join("worktree " + str(root / name) for name in ("one", "two", "three"))
            with patch.object(maintenance, "repository", return_value={"path": str(root)}), \
                    patch.object(maintenance, "git", return_value=listing), \
                    patch.object(maintenance, "candidate", side_effect=lambda path, repo: {"path": str(path)}), \
                    patch.object(maintenance, "machine", return_value="fixture-machine"):
                value = maintenance.plan(root, limit=1, offset=1)
            self.assertEqual(value["scan"], {"total_worktrees": 3, "offset": 1, "examined": 1, "next_offset": 2})
            self.assertEqual(value["entries"], [{"path": str(root / "two"), "decision": "candidate"}])
            for limit, offset in ((0, 0), (201, 0), (1, -1)):
                with self.subTest(limit=limit, offset=offset), self.assertRaisesRegex(ValueError, "invalid-plan-range"):
                    maintenance.plan(root, limit=limit, offset=offset)

    def test_plan_requires_exact_token_host_and_freshness(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "plan.json"
            value = self.value()
            path.write_text(json.dumps(value))
            with patch.object(maintenance, "machine", return_value="fixture-machine"):
                self.assertEqual(maintenance.load_plan(path, maintenance.digest(value)), value)
                with self.assertRaises(ValueError):
                    maintenance.load_plan(path, "0" * 64)
                with patch.object(os, "getuid", return_value=value["uid"] + 1), \
                        self.assertRaisesRegex(ValueError, "wrong-user"):
                    maintenance.load_plan(path, maintenance.digest(value))
                old = dict(value, schema="aidevops.worktree-maintenance/v1")
                path.write_text(json.dumps(old))
                with self.assertRaisesRegex(ValueError, "plan-token-mismatch"):
                    maintenance.load_plan(path, maintenance.digest(old))
                value["created_at"] -= 8 * 86400
                path.write_text(json.dumps(value))
                with self.assertRaises(ValueError):
                    maintenance.load_plan(path, maintenance.digest(value))
            with patch.object(maintenance, "machine", return_value="another-machine"), self.assertRaises(ValueError):
                maintenance.load_plan(path, maintenance.digest(value))

    def test_proof_cannot_be_enabled_by_plan_environment_alone(self):
        with patch.object(boundary, "observe", side_effect=ValueError("user context unavailable")), \
                patch.object(maintenance, "load_plan") as load, self.assertRaises(ValueError):
            maintenance.proof(Path("/candidate"), Path("/plan"), "token")
        load.assert_not_called()

    def test_apply_does_not_spawn_removal_without_boundary(self):
        with patch.object(boundary, "observe", side_effect=ValueError("user context unavailable")), \
                patch.object(maintenance.subprocess, "run") as run, self.assertRaises(ValueError):
            maintenance.apply(Path("/plan"), "token")
        run.assert_not_called()

    def test_invalid_machine_identity_refuses(self):
        for value in (b"", b"uninitialized", b"0" * 32):
            with self.subTest(value=value), patch.object(Path, "read_bytes", return_value=value), \
                    self.assertRaisesRegex(ValueError, "invalid-machine-id"):
                maintenance.machine()

    def test_git_ignored_files_and_forensic_markers_are_retained(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            # Resolved Git executable and fixture-owned arguments; no shell.
            subprocess.run([GIT, "init", "--quiet", str(path)], check=True)  # nosec B603
            (path / ".gitignore").write_text("private-data\n")
            (path / "private-data").write_text("fixture data, not a credential")
            with self.assertRaisesRegex(ValueError, "ignored-content-requires-preservation"):
                maintenance.preservation_checks(path)
            (path / "private-data").unlink()
            maintenance.preservation_checks(path)
            (path / ".preserve-forensics").symlink_to("missing")
            with self.assertRaisesRegex(ValueError, "preserve-forensics"):
                maintenance.preservation_checks(path)

    def test_failed_maintenance_proof_never_claims_or_seals(self):
        script = '''
source "$1"
python3() { return 0; }
worktree_managed_lifetime_proof() { return 1; }
worktree_maintenance_removal_proof() { return 1; }
claim_worktree_ownership() { printf 'unexpected-claim' >&3; return 1; }
worktree_managed_prepare_removal /fixture branch 3>&1
'''
        for plan, confirmation in (("/plan", "digest"), ("/plan", ""), ("", "digest")):
            env = dict(os.environ, AIDEVOPS_WORKTREE_MAINTENANCE_PLAN=plan,
                       AIDEVOPS_WORKTREE_MAINTENANCE_CONFIRM=confirmation)
            # Static fixture shell text; paths are separate positional arguments.
            result = subprocess.run([BASH, "-c", script, "fixture",  # nosec B603
                                     str(SCRIPTS / "audit-worktree-removal-helper.sh")],
                                    env=env, capture_output=True, text=True, timeout=10)
            with self.subTest(plan=plan, confirmation=confirmation):
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertEqual(result.stdout, "")

    def test_guard_never_consults_process_cwd_or_lifetime_proof(self):
        # GH#41439: process cwd visibility no longer gates removal; the guard
        # must not call the census or turn lifetime proof into a degraded mode.
        script = '''
source "$1"
_worktree_guard_path_is_usable() { return 0; }
is_registered_canonical() { return 1; }
_worktree_git_lock_state() { printf '%s' "$_WT_GIT_STATE_CLEAR"; return 0; }
worktree_managed_lifetime_proof() { return "$PROOF_STATUS"; }
log_worktree_removal_event() { return 0; }
if worktree_removal_guard /fixture-candidate test maintenance; then status=0; else status=$?; fi
printf '%s|%s|%s' "$status" "${WORKTREE_REMOVAL_GUARD_VISIBILITY:-}" "$WORKTREE_REMOVAL_GUARD_REASON"
'''
        cases = (("/plan", 0, "0||"), ("/plan", 1, "0||"), ("", 0, "0||"), ("", 1, "0||"))
        for plan, status, expected in cases:
            env = dict(os.environ, AIDEVOPS_WORKTREE_MAINTENANCE_PLAN=plan,
                       AIDEVOPS_WORKTREE_MAINTENANCE_CONFIRM="fixture" if plan else "",
                       PROOF_STATUS=str(status))
            # Static fixture shell text; paths are separate positional arguments.
            result = subprocess.run([BASH, "-c", script, "fixture",  # nosec B603
                                     str(SCRIPTS / "audit-worktree-removal-helper.sh")],
                                    env=env, capture_output=True, text=True, timeout=10)
            with self.subTest(plan=plan, status=status):
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, expected)

    def test_missing_enrollment_cannot_bypass_final_maintenance_proof(self):
        script = '''
source "$1"
python3() { return 3; }
worktree_maintenance_removal_proof() { return 1; }
worktree_managed_require_removal_proof /fixture
'''
        env = dict(os.environ, AIDEVOPS_WORKTREE_MAINTENANCE_PLAN="/plan",
                   AIDEVOPS_WORKTREE_MAINTENANCE_CONFIRM="digest")
        # Static fixture shell text; paths are separate positional arguments.
        result = subprocess.run([BASH, "-c", script, "fixture",  # nosec B603
                                 str(SCRIPTS / "audit-worktree-removal-helper.sh")],
                                env=env, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 1, result.stderr)

    def test_direct_proof_revalidates_repository_not_just_plan_checksum(self):
        value = {"repository": {"path": "/repository", "tip": "invented-tip"}}
        with patch.object(boundary, "observe", return_value={}), \
                patch.object(maintenance, "load_plan", return_value=value), \
                patch.object(maintenance, "repository", return_value={"tip": "current-tip"}) as lookup, \
                patch.object(maintenance, "candidate") as candidate, \
                self.assertRaisesRegex(ValueError, "repository-changed"):
            maintenance.proof(Path("/candidate"), Path("/plan"), "checksum")
        lookup.assert_called_once_with(Path("/repository"))
        candidate.assert_not_called()


class WorkerMaintenanceTests(unittest.TestCase):
    def snapshot(self, directory=None):
        return {"status": "available", "uncertain_pids": [], "membership_unavailable": False,
                "runtime_inspection_unavailable": [],
                "processes": {123: {"start": "100", "state": "S", "worker_worktree": directory}}}

    def fixture(self, root):
        target = root / "target"
        target.mkdir()
        launch, runtime = root / "controller.log", root / "runtime.log"
        common = "session=fixture-1 pid=123 attempt_id=attempt:11111111-1111-4111-8111-111111111111"
        launch.write_text(f"[INFO] Detaching worker (log: {runtime})\n"
                          f"[INFO] [lifecycle] worker_detached {common} isolation=systemd_scope "
                          "unit=aidevops-worker-fixture-1-55-66.scope\n")
        runtime.write_text(f"[INFO] [lifecycle] post_worker_prepare {common} work_dir={target}\n"
                           f"[INFO] [lifecycle] pre_runtime_launch {common}\nmodel output is not evidence\n")
        # Evidence must not be group/world writable; do not inherit a 0002 umask.
        launch.chmod(0o644)
        runtime.chmod(0o644)
        return target, {"launch_log": str(launch), "runtime_log": str(runtime)}

    def test_only_independent_native_prefix_binds_worker_source(self):
        worker = maintenance.worker
        with tempfile.TemporaryDirectory() as directory, patch.object(worker, "LOG_ROOT", Path(directory)):
            target, selection = self.fixture(Path(directory))
            receipt = worker.evidence(target, selection)
            self.assertEqual(receipt["policy"], worker.POLICY)
            runtime = Path(selection["runtime_log"])
            runtime.write_text(runtime.read_text() + "another model event\n")
            self.assertEqual(worker.evidence(target, selection), receipt)
            runtime.write_bytes(runtime.read_bytes() + b"\xff")
            self.assertEqual(worker.evidence(target, selection), receipt)
            with self.assertRaisesRegex(ValueError, "worker-source-not-bound"):
                worker.evidence(target / "other", selection)
            Path(selection["launch_log"]).chmod(0o666)
            with self.assertRaisesRegex(ValueError, "untrusted-evidence"):
                worker.evidence(target, selection)
            launch = Path(selection["launch_log"])
            launch.unlink()
            os.mkfifo(launch)
            with self.assertRaisesRegex(ValueError, "untrusted-evidence"):
                worker.evidence(target, selection)

    def recorded_start(self, pid):
        fields = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[-1].split()
        return fields[19]

    def test_worker_require_unused_is_ownership_only(self):
        worker = maintenance.worker
        with tempfile.TemporaryDirectory() as directory, \
                patch.object(os, "listdir", side_effect=AssertionError("unexpected process scan")):
            worker.require_unused(Path(directory))

    def test_owner_generation_and_cleanup_labels_never_override_live_ownership(self):
        worker = maintenance.worker
        pid = os.getpid()
        start = self.recorded_start(pid)
        worker.owner_clear(None)
        worker.owner_clear((pid, "old", "task", str(int(start) + 1)))
        with self.assertRaisesRegex(ValueError, "live-owner"):
            worker.owner_clear((pid, "active", "task", start))
        with self.assertRaisesRegex(ValueError, "live-owner"):
            worker.owner_clear((pid, "cleanup:%d" % pid, "worktree-removal", start))
        with self.assertRaisesRegex(ValueError, "owner-generation-unavailable"):
            worker.owner_clear((pid, "active", "task", None))

    def test_absent_recorded_owner_is_clear(self):
        worker = maintenance.worker
        with patch("builtins.open", side_effect=FileNotFoundError()):
            worker.owner_clear((2 ** 22 + 7, "gone", "task", "1"))

    def test_ignored_discard_is_explicit_and_does_not_override_forensics(self):
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory)
            with patch.object(maintenance, "git", return_value="ignored-file"):
                maintenance.preservation_checks(target, discard_ignored=True)
                with self.assertRaisesRegex(ValueError, "ignored-content-requires-preservation"):
                    maintenance.preservation_checks(target)
                (target / ".preserve-forensics").touch()
                with self.assertRaisesRegex(ValueError, "preserve-forensics"):
                    maintenance.preservation_checks(target, discard_ignored=True)


class MaintenancePolicyTests(unittest.TestCase):
    def policy(self, scenario, branch="feature/example", archive_blocked=False):
        # Reuse the shell-gh stub pattern in the Pulse retention regressions;
        # exercise the actual shared predicates, without GitHub writes or reads.
        script = '''
gh() {
    local operation="$1 $2"
    case "$operation" in
    "pr list")
        case "$SCENARIO" in
        unavailable) return 1 ;;
        malformed) printf '[{}]' ;;
        truncated) jq -nc '[range(1;101) | {number:.,state:"MERGED"}]' ;;
        open) printf '[{"number":12,"state":"OPEN"}]' ;;
        *) printf '[{"number":12,"state":"MERGED"}]' ;;
        esac ;;
    "issue view")
        case "$SCENARIO" in
        issue-protected) printf 'preserve-forensics\n' ;;
        worker-blocked) printf 'status:blocked\n' ;;
        esac ;;
    "pr view")
        if [[ "$*" == *"--json state"* ]]; then
            printf 'OPEN\n'
        elif [[ "$SCENARIO" == pr-protected ]]; then
            printf 'security\n'
        fi ;;
    "api repos/fixture/repo/issues/42/comments") printf '[]' ;;
    *) return 1 ;;
    esac
    return 0
}
export -f gh
if [[ "$ARCHIVE_BLOCKED" == 1 ]]; then
    bash "$1" "$2" "$3" fixture/repo --archive-blocked
else
    bash "$1" "$2" "$3" fixture/repo
fi
'''
        with tempfile.TemporaryDirectory() as directory:
            # Static fixture shell text; scenario and branch are data, not shell text.
            return subprocess.run([BASH, "-c", script, "fixture",  # nosec B603
                                   str(SCRIPTS / "worktree-maintenance-policy.sh"), directory, branch],
                                  env=dict(os.environ, SCENARIO=scenario, ARCHIVE_BLOCKED="1" if archive_blocked else "0"),
                                  capture_output=True, text=True, timeout=10)

    def test_terminal_unprotected_pr_allows_policy(self):
        result = self.policy("clear")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_blocked_archive_choice_is_explicit_and_cannot_override_forensics(self):
        branch = "feature/enrichment-42-fixture"
        for explicit in (False, True):
            result = self.policy("worker-blocked", branch, explicit)
            self.assertEqual(result.returncode, 0 if explicit else 1, result.stderr)
            for scenario in ("issue-protected", "pr-protected", "open", "unavailable"):
                with self.subTest(explicit=explicit, scenario=scenario):
                    self.assertNotEqual(self.policy(scenario, branch, explicit).returncode, 0)

    def test_open_protected_unknown_or_truncated_prs_refuse(self):
        for scenario in ("open", "pr-protected", "unavailable", "malformed", "truncated"):
            with self.subTest(scenario=scenario):
                result = self.policy(scenario)
                self.assertNotEqual(result.returncode, 0, result.stdout)

    def test_enrichment_issue_retention_and_repair_pr_are_checked(self):
        result = self.policy("issue-protected", "feature/enrichment-42-fixture")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("protected-preserve-forensics", result.stdout)
        result = self.policy("clear", "repair/pr-42-fixture")
        self.assertEqual(result.returncode, 1, result.stderr)


class MaintenancePreservationTests(unittest.TestCase):
    def exercise_removal(self, authorized):
        # Reuse the archive suite's isolated real Git fixture. Only external
        # authorization/process visibility is substituted here; capture, restore,
        # source matching, native removal and registry contents remain real.
        spec = importlib.util.spec_from_file_location("archive_fixture", Path(__file__).with_name(
            "test-worktree-archive-lifecycle.py"))
        fixture_module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fixture_module)
        fixture = fixture_module.ArchiveLifecycle()
        # The archive fixture builds its canonical repository template per class (GH#39602).
        fixture_module.ArchiveLifecycle.setUpClass()
        self.addCleanup(fixture_module.ArchiveLifecycle.doClassCleanups)
        self.addCleanup(fixture.doCleanups)
        fixture.setUp()
        fixture.env.update(AIDEVOPS_WORKTREE_TRASH_ROOT=str(fixture.archives),
                           AIDEVOPS_CLEANUP_LOG=str(fixture.root / "cleanup.log"),
                           AIDEVOPS_WORKTREE_MAINTENANCE_PLAN=str(fixture.root / "plan"),
                           AIDEVOPS_WORKTREE_MAINTENANCE_CONFIRM="fixture-confirmation",
                           AIDEVOPS_WORKTREE_MANAGER="legacy-guards",
                           FIXTURE_AUTHORIZED="0" if authorized else "1",
                           FIXTURE_PROOF_LOG=str(fixture.root / "proof.log"),
                           FIXTURE_REPO=str(fixture.repo))
        if os.environ.get("AIDEVOPS_TEST_GIT_BIN"):
            fixture.env["AIDEVOPS_REAL_GIT_BIN"] = os.environ["AIDEVOPS_TEST_GIT_BIN"]
        fixture.run_command("bash", "-c", 'source "$1" && _init_registry_db',
                            "registry", SCRIPTS / "shared-worktree-registry.sh")
        record = {"manager": maintenance.owner.MANAGER, "state": "running",
                  "identity": maintenance.owner.identity(fixture.work),
                  "launches": [{"kind": maintenance.owner.KIND, "evidence": "observed"}]}
        original = json.dumps(record)
        with closing(maintenance.sqlite3.connect(fixture.env["WORKTREE_REGISTRY_DB"])) as db, db:
            db.execute("CREATE TABLE IF NOT EXISTS worktree_managed_lifetimes (path TEXT PRIMARY KEY, record TEXT)")
            db.execute("INSERT INTO worktree_managed_lifetimes VALUES (?, ?)", (str(fixture.work), original))
        with patch.dict(os.environ, fixture.env):
            self.assertEqual(maintenance.legacy(fixture.work), record)
            maintenance.preservation_checks(fixture.work)
        expected = (fixture.work / "mixed.txt").read_bytes()
        script = '''
set -euo pipefail
source "$1/audit-worktree-removal-helper.sh"
worktree_maintenance_removal_proof() {
    printf 'checked\n' >> "$FIXTURE_PROOF_LOG"
    return "$FIXTURE_AUTHORIZED"
}
# Native removal now belongs to the lifecycle registry, which needs enrolled
# registry state this fixture does not model (GH#39754). Substitute only that
# executor; it keeps the real maintenance-proof gate that callers apply.
_worktree_remove_with_native_git() {
    worktree_managed_require_removal_proof "$1" || return 1
    "$(_worktree_cleanup_real_git)" -C "$FIXTURE_REPO" worktree remove --force "$1"
}
archive_worktree_path_recoverably "$2" test-maintenance integration
printf 'ARCHIVE=%s\n' "$WORKTREE_RECOVERABLE_ARCHIVE_PATH"
remove_archived_worktree_path "$2" "$WORKTREE_RECOVERABLE_ARCHIVE_PATH" \
    test-maintenance maintenance-test '' false false
'''
        result = fixture.run_command("bash", "-c", script, "fixture", SCRIPTS, fixture.work,
                                     cwd=fixture.repo, check=False)
        self.assertEqual(result.returncode, 0 if authorized else 1,
                         (result.stdout + result.stderr).decode(errors="replace"))
        self.assertEqual((fixture.root / "proof.log").read_text(), "checked\n")
        self.assertEqual(fixture.work.exists(), not authorized)
        with closing(maintenance.sqlite3.connect(fixture.env["WORKTREE_REGISTRY_DB"])) as db:
            self.assertEqual(db.execute("SELECT record FROM worktree_managed_lifetimes WHERE path = ?",
                                        (str(fixture.work),)).fetchone()[0], original)
        locations = [line.removeprefix("ARCHIVE=") for line in result.stdout.decode().splitlines()
                     if line.startswith("ARCHIVE=")]
        self.assertEqual(len(locations), 1)
        archive = Path(locations[0])
        self.assertTrue((archive / "manifest.json").is_file())
        journal = json.loads(next(fixture.archives.glob(".producer-transactions/*/journal.json")).read_text())
        self.assertEqual(journal["source_removal_outcome"], "removed" if authorized else "pending")
        if authorized:
            self.assertEqual(journal["canonical_restore"]["state"], "cleaned")
            restored = fixture.root / "independent-restore"
            fixture.helper("restore", archive, "--target", restored)
            self.assertEqual((restored / "mixed.txt").read_bytes(), expected)
            self.assertNotIn(str(fixture.work).encode(), fixture.git(fixture.repo, "worktree", "list", "--porcelain"))

    def test_authorized_native_removal_restores_and_keeps_legacy_record(self):
        self.exercise_removal(True)

    def test_lost_authorization_retains_source_archive_and_legacy_record(self):
        self.exercise_removal(False)

    def test_legacy_observation_admits_bootless_owner_descendant_unavailable(self):
        worker = maintenance.worker
        valid_unavailable = {
            "kind": maintenance.owner.KIND, "evidence": "unavailable",
            "reason": "owner-descendant-evidence-unavailable", "observed_at": 1700000000.0,
        }
        self.assertTrue(worker.legacy_observation(valid_unavailable))
        self.assertFalse(worker.legacy_observation(dict(valid_unavailable, reason="other-error")))
        self.assertFalse(worker.legacy_observation(dict(valid_unavailable, completion_evidence="systemd-cgroup-v1")))
        self.assertFalse(worker.legacy_observation({"kind": maintenance.owner.KIND, "evidence": "unavailable"}))

        with patch.object(maintenance, "host_boot_time", return_value=1700005000):
            summary = maintenance.unavailable_launch_summary({"launches": [valid_unavailable]})
        self.assertEqual(summary, {
            "count": 1, "latest_observed_at": 1700000000.0,
            "host_boot_time": 1700005000, "predates_current_boot": True,
        })
        with patch.object(maintenance, "host_boot_time", return_value=1699990000):
            summary_same_boot = maintenance.unavailable_launch_summary({"launches": [valid_unavailable]})
        self.assertFalse(summary_same_boot["predates_current_boot"])
        self.assertIsNone(maintenance.unavailable_launch_summary({
            "launches": [{"kind": maintenance.owner.KIND, "evidence": "observed", "observed_at": 1700000000.0}],
        }))

        with tempfile.TemporaryDirectory() as directory:
            db_path = Path(directory) / "registry.db"
            work_path = Path(directory) / "wt"
            work_path.mkdir()
            fake_identity = {"path": str(work_path), "source_inode": "1:2", "admin": "/a", "admin_inode": "1:3", "common": "/c"}
            record = {
                "manager": maintenance.owner.MANAGER, "state": "running",
                "admission_epoch": 2, "identity": fake_identity,
                "launches": [valid_unavailable, dict(valid_unavailable, observed_at=1700000100.0)],
            }
            with closing(maintenance.sqlite3.connect(str(db_path))) as db, db:
                db.execute("CREATE TABLE worktree_managed_lifetimes (path TEXT PRIMARY KEY, record TEXT)")
                db.execute("CREATE TABLE worktree_owners (worktree_path TEXT PRIMARY KEY, owner_pid INTEGER)")
                db.execute("INSERT INTO worktree_managed_lifetimes VALUES (?, ?)",
                           (str(work_path), json.dumps(record)))
            with patch.object(maintenance.owner, "identity", return_value=fake_identity):
                self.assertEqual(worker.legacy(db_path.resolve().as_uri() + "?mode=ro", work_path), record)
                # Live owner PID must still refuse even for unavailable observation launches.
                with closing(maintenance.sqlite3.connect(str(db_path))) as db, db:
                    db.execute("INSERT INTO worktree_owners VALUES (?, ?)", (str(work_path), os.getpid()))
                with self.assertRaisesRegex(ValueError, "live-owner"):
                    worker.legacy(db_path.resolve().as_uri() + "?mode=ro", work_path)


if __name__ == "__main__":
    unittest.main()
