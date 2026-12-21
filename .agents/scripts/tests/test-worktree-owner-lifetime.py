#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Unified creation/owner evidence; native POC: test-worktree-owner-native.py."""

from contextlib import closing
import importlib.util
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import worktree_lifetime_owner as owner
import worktree_lifetime_proof as proof
import worktree_lifetime_release_receipt as release_receipt
import worktree_lifetime_unloaded as unloaded

SPEC = importlib.util.spec_from_file_location("lifetime", SCRIPTS / "worktree-managed-lifetime.py")
lifetime = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(lifetime)
REG_SPEC = importlib.util.spec_from_file_location("registry_owner", SCRIPTS / "shared-worktree-registry-owner.py")
registry = importlib.util.module_from_spec(REG_SPEC)
REG_SPEC.loader.exec_module(registry)


class CreationProducerTests(unittest.TestCase):
    def environment(self, root, home):
        # Never admit fixture worktrees to the calling runner's lifecycle state.
        env = {key: value for key, value in os.environ.items()
               if not key.startswith("AIDEVOPS_LIFECYCLE_")}
        env.update(HOME=str(home), AIDEVOPS_LIFECYCLE_STATE_DIR=str(root / "state"),
                   AIDEVOPS_PRIVATE_WORKLOAD="0", WORKTREE_REGISTRY_DIR=str(root / "registry"),
                   WORKTREE_REGISTRY_DB=str(root / "registry/owners.db"))
        return env

    def test_persistent_producers_register_new_branches_and_reuse_worktrees(self):
        base = Path(os.environ.get("AIDEVOPS_TEMP_DIR") or Path.home() / ".aidevops/.agent-workspace/tmp")
        with tempfile.TemporaryDirectory(prefix="skill-creation-", dir=base) as directory:
            root = Path(directory).resolve()
            repo, home = root / "repo", root / "home"
            home.mkdir()
            git = os.environ.get("AIDEVOPS_TEST_GIT_BIN", shutil.which("git"))
            env = self.environment(root, home)
            env["PATH"] = str(Path(git).parent) + os.pathsep + env["PATH"]

            def command(*args):
                result = subprocess.run([str(arg) for arg in args], env=env, text=True,
                                        capture_output=True, timeout=15, check=False)
                self.assertEqual(result.returncode, 0, result.stderr)
                return result.stdout.strip()

            command(git, "init", "-q", "-b", "main", repo)
            command(git, "-C", repo, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                    "commit", "--allow-empty", "-qm", "fixture")
            command(git, "-C", repo, "branch", "existing")
            script = ('source "$1/skill-update-pr-lib.sh"; WORKTREE_HELPER="$2/missing"; '
                      'log_info() { return 0; }; log_error() { printf "%s\\n" "$*" >&2; return 0; }; '
                      '_create_worktree_for_branch "$3" "$2/repo" fixture')
            for branch in ("new", "existing", "new"):
                with self.subTest(branch=branch):
                    path = command("bash", "-c", script, "fixture", SCRIPTS, root, branch)
                    self.assertEqual(path, str(root / ("repo-" + branch)))
                    self.assertTrue((Path(path) / ".git").is_file())
            script = ('source "$1/pulse-quality-debt.sh"; '
                      'create_quality_debt_worktree "$2/repo" 123 fixture')
            for attempt in range(2):
                with self.subTest(producer="quality-debt", attempt=attempt):
                    path = command("bash", "-c", script, "fixture", SCRIPTS, root)
                    self.assertEqual(path, str(root / "repo-bugfix-qd-123-fixture"))
                    self.assertTrue((Path(path) / ".git").is_file())
            with closing(sqlite3.connect(env["WORKTREE_REGISTRY_DB"])) as db:
                self.assertEqual(db.execute("SELECT branch FROM worktree_owners ORDER BY branch").fetchall(),
                                 [("bugfix/qd-123-fixture",), ("existing",), ("new",)])
            command(git, "clone", "--bare", "-q", repo, root / "origin.git")
            command(git, "-C", repo, "remote", "add", "origin", str(root / "origin.git"))
            script = ('source "$1/shared-todo-commit.sh"; '
                      '_todo_create_planning_worktree "$2/repo" "plan: fixture" main '
                      '0123456789abcdef "$2/planning.log" || exit 1; '
                      'printf "%s\\n" "$_TODO_PLANNING_PR_WORKTREE"')
            path = command("bash", "-c", script, "fixture", SCRIPTS, root)
            self.assertTrue((Path(path) / ".git").is_file())
            with closing(sqlite3.connect(env["WORKTREE_REGISTRY_DB"])) as db:
                self.assertEqual(db.execute("SELECT branch FROM worktree_owners WHERE worktree_path=?",
                                            (path,)).fetchone(), ("HEAD",))
            cleanup = subprocess.run(["bash", "-c",
                                      'source "$1/shared-todo-commit.sh"; _todo_remove_temp_worktree "$2" "$3"',
                                      "fixture", str(SCRIPTS), str(repo), path], env=env,
                                     text=True, capture_output=True, timeout=15)
            # Planning publication explicitly owns a synchronous legacy tree.
            self.assertEqual(cleanup.returncode, 0, cleanup.stderr)
            self.assertFalse(Path(path).exists())
            # Source release functions from a fixture linked checkout, so their
            # bootstrap cannot create a control worktree in the real repository.
            source = root / "repo-new"
            (source / "aidevops.sh").touch()
            (source / ".agents/scripts").mkdir(parents=True)
            (source / ".agents/scripts/version-manager.sh").touch()
            command(git, "-C", repo, "tag", "v1.0.0")
            # GH#42833: release worktree preparation requires repo in repos.json cleanup scope.
            (home / ".config/aidevops").mkdir(parents=True, exist_ok=True)
            (home / ".config/aidevops/repos.json").write_text(json.dumps({
                "initialized_repos": [{
                    "slug": "fixture/repo", "path": str(repo),
                    "pulse": False, "maintenance": False, "local_only": False,
                }],
            }), encoding="utf-8")
            script = ('source "$1/full-loop-release-helper.sh" help >/dev/null; '
                      '_full_loop_release_prepare_control_worktree "$2/repo" || exit 1; '
                      '_full_loop_release_prepare_tag_worktree v1.0.0 || exit 1; '
                      'tag_path="$_FULL_LOOP_RELEASE_PATH"; '
                      'release_lane_pin_snapshot() { return 0; }; '
                      '_full_loop_capture_release_authorization() { return 1; }; '
                      'if _full_loop_release_prepare_new fixture/repo 1 "$2/release-prepare" unused 1; '
                      'then exit 1; fi; '
                      'trap - EXIT; printf "%s\\n%s\\n%s\\n" '
                      '"$_FULL_LOOP_RELEASE_CONTROL_PATH" "$tag_path" "$_FULL_LOOP_RELEASE_PATH"')
            result = subprocess.run(["bash", "-c", script, "fixture", str(SCRIPTS), str(root)],
                                    cwd=source, env=dict(env, AIDEVOPS_WORKTREE_BASE_DIR=str(root),
                                                         AIDEVOPS_STATE_DIR=str(root / "state")),
                                    text=True, capture_output=True, timeout=20)
            self.assertEqual(result.returncode, 0, result.stderr)
            paths = result.stdout.strip().splitlines()
            self.assertEqual(len(paths), 3, result.stdout)
            self.assertEqual(paths[-1], str(root / "release-prepare"))
            with closing(sqlite3.connect(env["WORKTREE_REGISTRY_DB"])) as db:
                for release_path in paths:
                    self.assertTrue((Path(release_path) / ".git").is_file())
                    self.assertEqual(db.execute("SELECT branch FROM worktree_owners WHERE worktree_path=?",
                                                (release_path,)).fetchone(), ("HEAD",))

    def test_reserved_paths_and_registration_failure_preserve_sources(self):
        base = Path(os.environ.get("AIDEVOPS_TEMP_DIR") or Path.home() / ".aidevops/.agent-workspace/tmp")
        with tempfile.TemporaryDirectory(prefix="reserved-creation-", dir=base) as directory:
            root = Path(directory).resolve()
            repo = root / "repo"
            git = os.environ.get("AIDEVOPS_TEST_GIT_BIN") or shutil.which("git")
            env = self.environment(root, root)
            env["PATH"] = str(Path(git).parent) + os.pathsep + env["PATH"]
            subprocess.run([git, "init", "-q", "-b", "main", str(repo)], env=env, check=True, timeout=10)
            subprocess.run([git, "-C", str(repo), "-c", "user.name=Fixture", "-c",
                            "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false",
                            "commit", "--allow-empty", "-qm", "fixture"], env=env, check=True, timeout=10)
            script = ('source "$1/shared-worktree-create.sh"; '
                      'worktree_create_registered "$2" "$3" HEAD --detach')

            def create(path, **updates):
                return subprocess.run(["bash", "-c", script, "fixture", str(SCRIPTS), str(repo), str(path)],
                                      env=dict(env, **updates), capture_output=True, text=True, timeout=15)

            reserved = root / "reserved"
            reserved.mkdir()
            self.assertNotEqual(create(reserved).returncode, 0)
            result = create(reserved, AIDEVOPS_WORKTREE_CREATE_RESERVED_PATH=str(reserved))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue((reserved / ".git").is_file())
            nonempty = root / "nonempty"
            nonempty.mkdir()
            (nonempty / "keep").write_text("preserve")
            self.assertNotEqual(create(nonempty, AIDEVOPS_WORKTREE_CREATE_RESERVED_PATH=str(nonempty)).returncode, 0)
            self.assertEqual((nonempty / "keep").read_text(), "preserve")
            link = root / "link"
            link.symlink_to(nonempty, target_is_directory=True)
            self.assertNotEqual(create(link, AIDEVOPS_WORKTREE_CREATE_RESERVED_PATH=str(link)).returncode, 0)
            blocked = root / "blocked"
            blocked.write_text("not a registry directory")
            retained = root / "retained"
            result = create(retained, WORKTREE_REGISTRY_DIR=str(blocked), WORKTREE_REGISTRY_DB=str(blocked / "db"))
            self.assertNotEqual(result.returncode, 0)
            self.assertTrue((retained / ".git").is_file(), result.stderr)
            self.assertIn("Worktree retained", result.stderr)


class OwnerEvidenceTests(unittest.TestCase):
    def setUp(self):
        platform = patch.object(sys, "platform", "linux")
        platform.start()
        self.addCleanup(platform.stop)

    def test_macos_creation_keeps_legacy_guards_without_manufacturing_managed_proof(self):
        with closing(self.database()) as db, patch.object(sys, "platform", "darwin"), \
                patch.object(owner, "identity", return_value={"path": "/fixture", "source_inode": "1:2"}), \
                patch.object(owner, "observe") as observe:
            owner.register(db, "/fixture", 123, "legacy", creating=True)
            record = json.loads(db.execute("SELECT record FROM worktree_creation_backends").fetchone()[0])
            self.assertEqual(record["backend"], "legacy-guards")
            self.assertEqual(db.execute("SELECT count(*) FROM worktree_managed_lifetimes").fetchone()[0], 0)
            observe.assert_not_called()

    def test_prune_legacy_removes_only_provably_gone_rows(self):
        import worktree_archive_registration as registration
        base = Path(os.environ.get("AIDEVOPS_TEMP_DIR") or Path.home() / ".aidevops/.agent-workspace/tmp")
        with tempfile.TemporaryDirectory(prefix="prune-legacy-", dir=base) as directory, \
                closing(self.database()) as db:
            root = Path(directory).resolve()
            common = str(root / "live-common")
            Path(common).mkdir()
            listed, existing, owned = root / "listed", root / "existing", root / "owned"
            existing.mkdir()
            slot = root / ".producer-transactions" / "t" / ".restore-abc"
            gone, unlisted = root / "gone", root / "unlisted"
            db.execute("CREATE TABLE worktree_creation_backends (path TEXT PRIMARY KEY, record TEXT NOT NULL)")
            for path, base_common in ((existing, common), (owned, common), (slot, common), (listed, common),
                                      (unlisted, common), (gone, str(root / "no-common"))):
                db.execute("INSERT INTO worktree_creation_backends VALUES (?, ?)",
                           (str(path), json.dumps({"identity": {"common": base_common}})))
            db.execute("INSERT INTO worktree_owners (worktree_path) VALUES (?)", (str(owned),))
            original = registration._git_worktree_paths
            # Git still lists `listed` (directory gone); a missing common dir needs no Git.
            with patch.object(registration, "_git_worktree_paths",
                              side_effect=lambda c: {str(listed)} if c == common else original(c)):
                counts = registration.prune_legacy(db)
            kept = {row[0] for row in db.execute("SELECT path FROM worktree_creation_backends")}
            self.assertEqual(kept, {str(existing), str(owned), str(slot), str(listed)})
            self.assertEqual(counts, {"pruned": 2, "retained": 4, "deferred": 0})

    def test_legacy_selection_cannot_downgrade_existing_managed_generation(self):
        with closing(self.database()) as db, \
                patch.object(owner, "identity", return_value={"path": "/fixture", "source_inode": "1:2"}), \
                patch.object(owner, "observe", return_value={"owner_pid": 123}):
            owner.register(db, "/fixture", 123, "managed", creating=True)
            with patch.dict(os.environ, AIDEVOPS_WORKTREE_MANAGER="legacy-guards"):
                owner.register(db, "/fixture", 123, "managed", creating=True)
            record = json.loads(db.execute("SELECT record FROM worktree_managed_lifetimes").fetchone()[0])
            self.assertEqual(record["manager"], owner.MANAGER)
            with self.assertRaises(ValueError):
                lifetime.seal(record)

    def test_completed_owner_release_requires_receipt_dead_pid_and_exact_generation(self):
        base = Path(os.environ.get("AIDEVOPS_TEMP_DIR") or Path.home() / ".aidevops/.agent-workspace/tmp")
        cases = ("complete", "running", "unobserved", "live", "inaccessible", "changed-lease", "legacy")
        for case in cases:
            with self.subTest(case=case), tempfile.TemporaryDirectory(dir=base) as directory:
                database = str(Path(directory) / "owners.db")
                identity = {"path": "/fixture", "source_inode": "1:2"}
                snapshot = {"InvocationID": "invocation", "MainPID": "0", "Job": "",
                            "ExitType": "cgroup", "RemainAfterExit": "yes", "Restart": "no",
                            "ActiveState": "active", "SubState": "exited"}
                record = {"manager": owner.MANAGER, "state": "sealed", "sealed_at": time.time(),
                          "identity": identity, "admission_epoch": 0, "observed_admission_epoch": 0,
                          "launches": [{"kind": owner.KIND, "completion_evidence": "systemd-cgroup-v1",
                                        "invocation": "invocation", "quiescence": snapshot}]}
                record.update({"running": {"state": "running"},
                               "unobserved": {"admission_epoch": 1}}.get(case, {}))
                with closing(sqlite3.connect(database)) as db:
                    db.execute("""CREATE TABLE worktree_owners (worktree_path TEXT PRIMARY KEY,
                        owner_pid INTEGER, owner_process_start TEXT, created_at TEXT)""")
                    db.execute("INSERT INTO worktree_owners VALUES ('/fixture',123,'start','created')")
                    db.execute("CREATE TABLE worktree_managed_lifetimes (path TEXT PRIMARY KEY, record TEXT)")
                    if case != "legacy":
                        db.execute("INSERT INTO worktree_managed_lifetimes VALUES (?,?)", ("/fixture", json.dumps(record)))
                    db.commit()
                effect = {"live": None, "inaccessible": PermissionError}.get(case, ProcessLookupError)
                with patch.object(owner, "identity", return_value=identity), patch.object(registry.os, "kill", side_effect=effect):
                    result = registry.release_completed([
                        database, "/fixture", "123", "changed" if case == "changed-lease" else "start", "created"])
                self.assertEqual(result, int(case != "complete"))
                with closing(sqlite3.connect(database)) as db:
                    count = db.execute("SELECT count(*) FROM worktree_owners").fetchone()[0]
                self.assertEqual(count, int(case != "complete"))

    def test_rotation_fences_inode_reuse_and_rollback_preserves_fence(self):
        cases = ("closed", "running", "missing-receipt", "unobserved", "same-source", "same-admin",
                 "same-identities", "foreign", "stale-token")
        for case in cases:
            with self.subTest(case=case), closing(self.database()) as db:
                previous = {"path": "/fixture", "source_inode": "1:2", "admin_inode": "1:3"}
                current = dict(previous, source_inode="1:4", admin_inode="1:5")
                snapshot = {"InvocationID": "invocation", "MainPID": "0", "Job": "",
                            "ExitType": "cgroup", "RemainAfterExit": "yes", "Restart": "no",
                            "ActiveState": "active", "SubState": "exited"}
                record = {"manager": owner.MANAGER, "generation": "a" * 32, "state": "sealed",
                          "sealed_at": time.time(), "identity": previous,
                          "admission_epoch": 0, "observed_admission_epoch": 0,
                          "launches": [{"kind": owner.KIND, "completion_evidence": "systemd-cgroup-v1",
                                        "invocation": "invocation", "quiescence": snapshot}]}
                if case == "running":
                    record["state"] = "running"
                elif case == "missing-receipt":
                    record["launches"][0].pop("quiescence")
                elif case == "unobserved":
                    record["admission_epoch"] = 1
                elif case == "same-source":
                    current["source_inode"] = previous["source_inode"]
                elif case == "same-admin":
                    current["admin_inode"] = previous["admin_inode"]
                elif case == "same-identities":
                    current = dict(previous)
                elif case == "foreign":
                    record["manager"] = "pulse-cgroup-v1"
                encoded = json.dumps(record)
                db.execute("CREATE TABLE worktree_managed_lifetimes (path TEXT PRIMARY KEY, record TEXT)")
                db.execute("INSERT INTO worktree_managed_lifetimes VALUES (?,?)", ("/fixture", encoded))
                db.commit()
                db.execute("BEGIN IMMEDIATE")
                if case in ("running", "missing-receipt", "unobserved", "foreign"):
                    with self.assertRaises(ValueError):
                        owner.begin_creation(db, "/fixture")
                    db.rollback()
                    self.assertEqual(db.execute("SELECT record FROM worktree_managed_lifetimes").fetchone()[0], encoded)
                    continue
                token = owner.begin_creation(db, "/fixture")
                db.commit()  # This durable fence precedes the native Git operation.
                pending = db.execute("SELECT record FROM worktree_managed_lifetimes").fetchone()[0]
                with self.assertRaises(ValueError):
                    proof.proof(json.loads(pending), previous["source_inode"], fresh=False)
                db.execute("BEGIN IMMEDIATE")
                with patch.object(owner, "identity", return_value=current), \
                        patch.object(owner, "observe", return_value={"evidence": "unavailable"}), \
                        patch.dict(os.environ, AIDEVOPS_WORKTREE_CREATION_TOKEN="stale" if case == "stale-token" else token):
                    if case != "stale-token":
                        owner.prepare_creation(db, "/fixture")
                        self.assertEqual(db.execute("SELECT record FROM worktree_lifetime_history").fetchone()[0], encoded)
                        owner.register(db, "/fixture", 1, "replacement", creating=True)
                        replacement = json.loads(db.execute("SELECT record FROM worktree_managed_lifetimes").fetchone()[0])
                        self.assertNotEqual(replacement["generation"], record["generation"])
                        with self.assertRaises(ValueError):
                            proof.proof(replacement, current["source_inode"], fresh=False)
                    else:
                        with self.assertRaises(ValueError):
                            owner.prepare_creation(db, "/fixture")
                # Failure after Git creation must NOT revive the old sealed proof.
                db.rollback()
                self.assertEqual(db.execute("SELECT record FROM worktree_managed_lifetimes").fetchone()[0], pending)
                self.assertIsNone(db.execute("SELECT 1 FROM sqlite_master WHERE name='worktree_lifetime_history'").fetchone())

    @staticmethod
    def database():
        db = sqlite3.connect(":memory:")
        db.execute("""CREATE TABLE worktree_owners (worktree_path TEXT PRIMARY KEY,
                   owner_pid INTEGER, owner_session TEXT, owner_process_start TEXT,
                   task_id TEXT, owner_dead_seen_at TEXT)""")
        return db

    def test_uncontained_or_missing_cgroup_never_proves_completion(self):
        for observation in ({}, {"evidence": "observed", "cgroup": "/missing"},
                            {"evidence": "unavailable", "owner_pid": 99999999}):
            with self.subTest(observation=observation), self.assertRaises(ValueError):
                owner.drain(observation)

    def test_unavailable_process_is_recorded_not_invented(self):
        with patch.object(owner, "process_identity", side_effect=PermissionError):
            observation = owner.observe(123, "session")
        self.assertEqual(observation["evidence"], "unavailable")
        self.assertNotIn("completion_evidence", observation)

    def test_registration_transfer_and_legacy_boundary(self):
        identity = {"path": "/fixture", "source_inode": "1:2"}
        with closing(self.database()) as db, \
                patch.object(owner, "identity", return_value=identity), \
                patch.object(owner, "observe", side_effect=lambda pid, session: {
                    "kind": owner.KIND, "owner_pid": pid, "owner_session": session,
                    "evidence": "unavailable"}):
            owner.register(db, "/fixture", 1, "first")
            self.assertEqual(db.execute("SELECT count(*) FROM worktree_managed_lifetimes").fetchone()[0], 0)
            owner.register(db, "/fixture", 1, "first", creating=True)
            owner.register(db, "/fixture", 1, "first")
            owner.register(db, "/fixture", 2, "second")
            record = json.loads(db.execute("SELECT record FROM worktree_managed_lifetimes").fetchone()[0])
            self.assertEqual([launch["owner_pid"] for launch in record["launches"]], [1, 2])
            with self.assertRaises(ValueError):
                lifetime.seal(record)
            record["state"] = "sealed"
            db.execute("UPDATE worktree_managed_lifetimes SET record=?", (json.dumps(record),))
            with self.assertRaises(ValueError):
                owner.register(db, "/fixture", 3, "third")

    def test_generation_change_refuses(self):
        with closing(self.database()) as db, \
                patch.object(owner, "observe", return_value={"owner_pid": 1}), \
                patch.object(owner, "identity", return_value={"source_inode": "1:2"}) as identity:
            owner.register(db, "/fixture", 1, "first", creating=True)
            identity.return_value = {"source_inode": "1:3"}
            with self.assertRaises(ValueError):
                owner.register(db, "/fixture", 1, "first")

    def test_unverifiable_reboot_and_changed_invocation_refuse(self):
        launch = {"boot_id": "old", "unit": "aidevops-worker-fixture", "invocation": "first"}
        with self.assertRaises(ValueError):
            owner.drain_unit(launch, lambda: "new", lambda _: {})
        with self.assertRaises(ValueError):
            owner.drain_unit(launch, lambda: "old", lambda _: {"InvocationID": "second"})
        self.assertNotIn("quiescence", launch)

    OLD_BOOT = "1c11018b-6bde-48ad-b729-90b4b8d36b45"
    NEW_BOOT = "04f36445-ad8c-48fd-a4c8-0bb20313fe18"

    @staticmethod
    def unreachable(_unit):
        raise AssertionError("previous-boot unit evidence must not be sampled")

    def ended_boot_launch(self, **changes):
        launch = {"boot_id": self.OLD_BOOT, "unit": "aidevops-worker-fixture",
                  "invocation": "a" * 32, "cgroup": "/stale.service"}
        launch.update(changes)
        return launch

    @staticmethod
    def sealed(launch):
        return {"state": "sealed", "sealed_at": time.time(),
                "identity": {"source_inode": "1:2"}, "launches": [launch]}

    def test_ended_boot_drains_and_seals_without_unit_evidence(self):
        launch = self.ended_boot_launch()
        owner.drain_unit(launch, lambda: self.NEW_BOOT, self.unreachable)
        receipt = launch["quiescence"]
        self.assertEqual(receipt["group"], owner.PREVIOUS_BOOT_GROUP)
        self.assertEqual(receipt["observed_boot"], self.NEW_BOOT)
        self.assertEqual(receipt["InvocationID"], "a" * 32)
        self.assertTrue(owner.previous_boot_receipt_valid(launch, receipt))
        proof.proof(self.sealed(launch), "1:2", fresh=False)
        # Idempotent: a repeated drain rewrites an equivalent receipt.
        owner.drain_unit(launch, lambda: self.NEW_BOOT, self.unreachable)
        self.assertEqual(launch["quiescence"]["observed_boot"], self.NEW_BOOT)

    def test_forged_previous_boot_receipts_refuse(self):
        launch = self.ended_boot_launch()
        owner.drain_unit(launch, lambda: self.NEW_BOOT, self.unreachable)
        receipt = launch["quiescence"]
        forgeries = (dict(receipt, observed_boot=self.OLD_BOOT),
                     dict(receipt, observed_boot="new"),
                     dict(receipt, InvocationID="b" * 32),
                     dict(receipt, observed_at=time.time() + 3600),
                     dict(receipt, observed_at="now"))
        for forged in forgeries:
            with self.subTest(forged=forged), self.assertRaises(ValueError):
                proof.proof(self.sealed(dict(launch, quiescence=forged)), "1:2",
                            fresh=False)
        invalid_launch = dict(launch, boot_id="old",
                              quiescence=dict(receipt))
        with self.assertRaises(ValueError):
            proof.proof(self.sealed(invalid_launch), "1:2", fresh=False)

    def test_unbound_or_invalid_prior_boot_launch_refuses(self):
        for changes in ({"invocation": None}, {"invocation": ""},
                        {"invocation": "first"}, {"boot_id": "old"}):
            launch = self.ended_boot_launch(**changes)
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                owner.drain_unit(launch, lambda: self.NEW_BOOT, self.unreachable)
            self.assertNotIn("quiescence", launch)
        launch = self.ended_boot_launch()
        with self.assertRaises(ValueError):
            owner.drain_unit(launch, lambda: "new", self.unreachable)
        self.assertNotIn("quiescence", launch)

    def test_boot_change_during_previous_boot_observation_refuses(self):
        boots = iter((self.NEW_BOOT, "2b5d6d0c-4f0e-4b5e-9a39-0c4f7c1f5d11"))
        launch = self.ended_boot_launch()
        with self.assertRaises(ValueError):
            owner.drain_unit(launch, lambda: next(boots), self.unreachable)
        self.assertNotIn("quiescence", launch)

    def released_launch(self):
        return {"boot_id": self.OLD_BOOT, "unit": "aidevops-worker-fixture",
                "invocation": "a" * 32, "cgroup": "/released.service"}

    def release_receipt(self, launch, **changes):
        sample = {"InvocationID": launch["invocation"], "MainPID": "0", "Job": "",
                  "ActiveState": "active", "SubState": "exited", "ExitType": "cgroup",
                  "RemainAfterExit": "yes", "Restart": "no"}
        receipt = {"schema": release_receipt.RELEASE_SCHEMA, "unit": "aidevops-worker-fixture.service",
                   "InvocationID": launch["invocation"], "boot_id": launch["boot_id"],
                   "requested_at": time.time(), "quiescence": sample}
        receipt.update(changes)
        return receipt

    @staticmethod
    def collected(_unit):
        raise ValueError("unit evidence unavailable")

    def test_released_unit_drains_from_its_receipt(self):
        launch = self.released_launch()
        receipt = self.release_receipt(launch)
        owner.drain_unit(launch, lambda: self.OLD_BOOT, self.collected,
                         lambda _: {"LoadState": "not-found"}, lambda unit, inv: receipt)
        self.assertEqual(launch["quiescence"], receipt["quiescence"])
        proof.proof(self.sealed(launch), "1:2", fresh=False)

    def test_release_receipt_refuses_loaded_forged_or_missing(self):
        launch = self.released_launch()
        valid = self.release_receipt(launch)
        cases = ((lambda _: {"LoadState": "loaded", "InvocationID": "a" * 32}, valid),
                 (lambda _: {"LoadState": "not-found"}, None),
                 (lambda _: {"LoadState": "not-found"}, dict(valid, InvocationID="b" * 32)),
                 (lambda _: {"LoadState": "not-found"}, dict(valid, boot_id=self.NEW_BOOT)),
                 (lambda _: {"LoadState": "not-found"}, dict(valid, schema="other")),
                 (lambda _: {"LoadState": "not-found"}, dict(valid, requested_at=time.time() + 3600)),
                 (lambda _: {"LoadState": "not-found"},
                  dict(valid, quiescence=dict(valid["quiescence"], SubState="running"))))
        for presence, receipt in cases:
            candidate = dict(launch)
            with self.subTest(receipt=receipt), self.assertRaises(ValueError):
                owner.drain_unit(candidate, lambda: self.OLD_BOOT, self.collected, presence,
                                 lambda unit, inv, receipt=receipt: receipt)
            self.assertNotIn("quiescence", candidate)

    # GH#41144: a same-boot unit unloaded without a release receipt.
    WORKTREE = {"path": "/worktree", "source_inode": "fixture-inode"}

    @staticmethod
    def gone(_unit):
        return {"LoadState": "not-found"}

    def unloaded_launch(self, **changes):
        launch = {"boot_id": self.OLD_BOOT, "unit": "aidevops-worker-fixture",
                  "invocation": "a" * 32, "cgroup": "/gh41144-absent.service"}
        launch.update(changes)
        return launch

    def census_samples(self, **changes):
        now = time.time()
        sample = {"status": "available", "boot_id": self.OLD_BOOT, "uid": os.getuid(),
                  "references": 0, "uncertain": 0}
        return [dict(sample, observed_at=now - 4), {**sample, "observed_at": now - 2, **changes}]

    def drain_unloaded(self, launch, presence=None, samples=None, identity=WORKTREE):
        unloaded.drain_unit_with_census(launch, (identity, None), lambda: self.OLD_BOOT,
                                        self.collected, (presence or self.gone, lambda unit, inv: None))

    def unloaded_record(self, launch):
        return {"state": "sealed", "sealed_at": time.time(), "identity": dict(self.WORKTREE),
                "launches": [launch]}

    def test_unloaded_same_boot_unit_drains_and_proves(self):
        launch = self.unloaded_launch()
        self.drain_unloaded(launch)
        receipt = launch["quiescence"]
        self.assertEqual(receipt["group"], unloaded.UNLOADED_GROUP)
        self.assertEqual(receipt["InvocationID"], "a" * 32)
        self.assertNotIn("ActiveState", receipt)  # never a synthesized systemd sample
        proof.proof(self.unloaded_record(launch), "fixture-inode", fresh=False)
        # An owner launch whose recorded leader is gone qualifies too.
        owner_launch = self.unloaded_launch(owner_pid=4242, owner_start="77")
        with patch.object(owner, "recorded_process_status", return_value={"status": "pid-absent"}):
            self.drain_unloaded(owner_launch)
        self.assertIn("quiescence", owner_launch)

    def test_unloaded_unit_fails_closed_without_positive_evidence(self):
        def unreadable(_unit):
            raise subprocess.CalledProcessError(1, "systemctl")

        reloads = iter(({"LoadState": "not-found"}, {"LoadState": "loaded"}))
        cases = (("loaded", {"presence": lambda _: {"LoadState": "loaded"}}),
                 ("masked", {"presence": lambda _: {"LoadState": "masked"}}),
                 ("systemctl error", {"presence": unreadable}),
                 ("reloaded", {"presence": lambda _: next(reloads)}),
                 ("no worktree identity", {"identity": None}))
        for name, options in cases:
            launch = self.unloaded_launch()
            with self.subTest(name), self.assertRaises(ValueError):
                self.drain_unloaded(launch, **options)
            self.assertNotIn("quiescence", launch)
        for changes in ({"invocation": None}, {"invocation": "first"}):
            launch = self.unloaded_launch(**changes)
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                self.drain_unloaded(launch)
            self.assertNotIn("quiescence", launch)
        launch = self.unloaded_launch()
        with patch.object(owner, "require_cgroup_drained", side_effect=ValueError("cgroup remains populated")), \
                self.assertRaisesRegex(ValueError, "populated"):
            self.drain_unloaded(launch)
        launch = self.unloaded_launch(owner_pid=4242, owner_start="77")
        with patch.object(owner, "recorded_process_status", return_value={"status": "same-process-alive"}), \
                self.assertRaisesRegex(ValueError, "owner process"):
            self.drain_unloaded(launch)
        self.assertNotIn("quiescence", launch)

    def test_forged_unloaded_receipts_refuse(self):
        launch = self.unloaded_launch()
        self.drain_unloaded(launch)
        receipt = launch["quiescence"]
        self.assertNotIn("samples", receipt)
        samples = self.census_samples()
        forgeries = (dict(receipt, observed_boot=self.NEW_BOOT),
                     dict(receipt, InvocationID="b" * 32),
                     dict(receipt, worktree_identity=dict(self.WORKTREE, source_inode="other")),
                     dict(receipt, samples=[samples[0], dict(samples[1], references=1)]),
                     dict(receipt, samples=samples[:1]),
                     dict(receipt, observed_at=time.time() + 3600))
        for forged in forgeries:
            with self.subTest(forged=forged), self.assertRaises(ValueError):
                proof.proof(self.unloaded_record(dict(launch, quiescence=forged)), "fixture-inode",
                            fresh=False)
        other = dict(self.unloaded_record(launch), identity={"path": "/other", "source_inode": "fixture-inode"})
        with self.assertRaises(ValueError):
            proof.proof(other, "fixture-inode", fresh=False)
        # Receipts sealed with census samples keep validating (read-only compatibility).
        legacy = dict(receipt, samples=samples, observed_at=time.time() - 1)
        proof.proof(self.unloaded_record(dict(launch, quiescence=legacy)), "fixture-inode", fresh=False)

    def test_pulse_seal_recovers_unloaded_unit_without_release_row(self):
        launch = self.unloaded_launch()
        record = {"manager": "pulse", "state": "running", "identity": dict(self.WORKTREE),
                  "launches": [launch]}
        with patch.object(lifetime, "boot_id", return_value=self.OLD_BOOT), \
                patch.object(lifetime, "unit_snapshot", side_effect=ValueError("unit evidence unavailable")), \
                patch.object(release_receipt, "unit_presence", side_effect=self.gone), \
                patch.object(release_receipt, "read", return_value=None), \
                patch.object(release_receipt, "commit") as commit:
            lifetime.seal(record)
        commit.assert_not_called()
        self.assertEqual(record["state"], "sealed")
        self.assertEqual(launch["quiescence"]["group"], unloaded.UNLOADED_GROUP)
        proof.proof(record, "fixture-inode", fresh=False)

    def test_live_descendants_refuse_even_after_parent_exit(self):
        launch = {"boot_id": "boot", "unit": "aidevops-worker-fixture", "invocation": "first"}
        snapshot = {"InvocationID": "first", "MainPID": "0", "Job": "",
                    "ActiveState": "active", "SubState": "running"}
        with self.assertRaises(ValueError):
            owner.drain_unit(launch, lambda: "boot", lambda _: snapshot)

    def test_incomplete_owner_receipt_refuses(self):
        record = {"manager": owner.MANAGER, "state": "sealed", "sealed_at": time.time(),
                  "identity": {"source_inode": "1:2"},
                  "launches": [{"kind": owner.KIND, "quiescence": {"MainPID": "0"}}]}
        with patch.object(owner, "drain", side_effect=ValueError("invocation changed")):
            with self.assertRaises(ValueError):
                proof.proof(record, "1:2", fresh=False)

    def test_raw_ownership_change_invalidates_admission_not_liveness_updates(self):
        with closing(self.database()) as db, \
                patch.object(owner, "observe", return_value={"owner_pid": 1}), \
                patch.object(owner, "identity", return_value={"source_inode": "1:2"}):
            db.execute("INSERT INTO worktree_owners VALUES ('/fixture',1,'session','start','task','')")
            owner.register(db, "/fixture", 1, "session", creating=True)
            db.execute("UPDATE worktree_owners SET owner_dead_seen_at='now'")
            owner.check_admission(db, "/fixture")
            db.execute("UPDATE worktree_owners SET owner_pid=2")
            with self.assertRaises(ValueError):
                owner.check_admission(db, "/fixture")

    def test_raw_owner_path_move_invalidates_both_generations(self):
        with closing(self.database()) as db, \
                patch.object(owner, "observe", return_value={"owner_pid": 1}), \
                patch.object(owner, "identity", return_value={"source_inode": "1:2"}):
            db.execute("INSERT INTO worktree_owners VALUES ('/source',1,'session','start','task','')")
            for path in ("/source", "/target"):
                owner.register(db, path, 1, "session", creating=True)
                owner.check_admission(db, path)
            db.execute("UPDATE worktree_owners SET worktree_path='/target' WHERE worktree_path='/source'")
            for path in ("/source", "/target"):
                with self.assertRaises(ValueError):
                    owner.check_admission(db, path)

    def test_closed_managed_receipt_remains_valid_after_unit_collection(self):
        snapshot = {"InvocationID": "invocation", "MainPID": "0", "Job": "", "ExitType": "cgroup",
                    "RemainAfterExit": "yes", "Restart": "no", "ActiveState": "active", "SubState": "exited"}
        record = {"manager": owner.MANAGER, "state": "sealed", "sealed_at": time.time(),
                  "admission_epoch": 0, "observed_admission_epoch": 0,
                  "identity": {"source_inode": "1:2"},
                  "launches": [{"kind": owner.KIND, "completion_evidence": "systemd-cgroup-v1",
                                "invocation": "invocation", "quiescence": snapshot}]}
        with patch.object(owner, "unit_snapshot", side_effect=ValueError("unit collected")):
            proof.proof(record, "1:2", fresh=False)
        record["observed_admission_epoch"] = -1
        with self.assertRaises(ValueError):
            proof.proof(record, "1:2", fresh=False)


class ProcessReconciliationTests(unittest.TestCase):
    def record(self):
        return {"manager": owner.MANAGER, "state": "running", "admission_epoch": 2,
                "observed_admission_epoch": 2, "launches": [
                    {"kind": owner.KIND, "boot_id": "11111111-1111-1111-1111-111111111111",
                     "owner_pid": number, "owner_start": "10"} for number in (100, 101)]}

    def test_finished_history_is_retained_and_not_polled_again(self):
        import worktree_lifetime_reconcile as reconcile
        record = self.record()
        with patch.object(owner, "recorded_process_status", side_effect=[
                {"status": "pid-absent"}, {"status": "same-process-alive"}]) as observe:
            self.assertEqual(reconcile.reconcile(record), {"finished": 1, "active": 1, "unknown": 0})
            self.assertEqual(observe.call_count, 2)
        with patch.object(owner, "recorded_process_status", return_value={"status": "unknown"}) as observe:
            self.assertEqual(reconcile.reconcile(record), {"finished": 1, "active": 0, "unknown": 1})
            self.assertEqual(observe.call_count, 1)
        self.assertEqual(len(record["launches"]), 2)
        self.assertEqual(record["state"], "running")
        self.assertNotIn("observation_quiescence", record["launches"][0])
        record["launches"][0]["owner_start"] = "11"
        self.assertFalse(reconcile.finished(record["launches"][0]))

    def test_previous_boot_does_not_require_old_pid_or_invocation(self):
        launch = self.record()["launches"][0]
        with patch.object(owner, "boot_id", return_value="22222222-2222-2222-2222-222222222222"), \
                patch.object(owner, "process_identity", side_effect=AssertionError("old boot PID inspected")):
            self.assertEqual(owner.recorded_process_status(launch)["status"], "previous-boot")

    def test_matching_reused_denied_and_absent_pid_are_distinct(self):
        launch = self.record()["launches"][0]
        cases = (("10", "same-process-alive"), ("20", "pid-reused"),
                 (PermissionError(), "unknown"), (FileNotFoundError(), "pid-absent"))
        for value, expected in cases:
            options = {"side_effect": value} if isinstance(value, Exception) else {"return_value": value}
            with self.subTest(expected=expected), patch.object(owner, "boot_id", return_value=launch["boot_id"]), \
                    patch.object(owner, "process_identity", **options), \
                    patch.object(Path, "is_file", return_value=True), \
                    patch.object(os.path, "lexists", return_value=False):
                self.assertEqual(owner.recorded_process_status(launch)["status"], expected)

    def test_incomplete_admission_refuses_reconciliation(self):
        import worktree_lifetime_reconcile as reconcile
        record = self.record()
        record["admission_epoch"] += 1
        with self.assertRaisesRegex(ValueError, "ownership changed"):
            reconcile.reconcile(record)

    def test_dead_parent_does_not_bypass_populated_or_unknown_group(self):
        import worktree_lifetime_reconcile as reconcile
        record = self.record()
        with patch.object(owner, "recorded_process_status", return_value={"status": "pid-absent"}):
            reconcile.reconcile(record)
        launch = record["launches"][0]
        for status in ("same-process-alive", "unknown"):
            with self.subTest(status=status), patch.object(owner, "boot_id", return_value=launch["boot_id"]), \
                    patch.object(owner, "recorded_process_status", return_value={"status": status}), \
                    self.assertRaisesRegex(ValueError, "no longer finished"):
                reconcile.quiescence(launch)
        with patch.object(owner, "boot_id", return_value="22222222-2222-2222-2222-222222222222"):
            launch["observation_quiescence"] = reconcile.quiescence(launch)
            reconcile.validate_quiescence(launch)
        self.assertNotIn("completion_evidence", launch)
        self.assertNotIn("invocation", launch)

    def test_inconsistent_or_malformed_receipts_are_not_deletion_proof(self):
        import worktree_lifetime_reconcile as reconcile
        record = self.record()
        with patch.object(owner, "recorded_process_status", return_value={"status": "pid-absent"}), \
                patch.object(owner, "boot_id", return_value="22222222-2222-2222-2222-222222222222"):
            reconcile.reconcile(record)
            launch = record["launches"][0]
            receipt = reconcile.quiescence(launch)
        for field, value in (("observed_boot", launch["boot_id"]), ("observed_boot", "malformed"),
                             ("group", "absent"), ("group", "generation-retired"), ("group", "empty")):
            launch["observation_quiescence"] = dict(receipt, **{field: value})
            with self.subTest(field=field, value=value), self.assertRaises(ValueError):
                reconcile.validate_quiescence(launch)
        launch["observation_quiescence"] = receipt
        launch["owner_pid"] = None
        self.assertFalse(reconcile.finished(launch))

    def test_same_boot_recorded_ended_seals_without_sleeping_or_scanning(self):
        import worktree_lifetime_reconcile as reconcile
        record = self.record()
        record["identity"] = {"path": "/worktree", "source_inode": "fixture-inode"}
        boot = record["launches"][0]["boot_id"]
        with patch.object(owner, "boot_id", return_value=boot), \
                patch.object(owner, "recorded_process_status", return_value={"status": "pid-reused"}), \
                patch.object(time, "sleep", side_effect=AssertionError("unexpected sleep")), \
                patch.object(os, "listdir", side_effect=AssertionError("unexpected process scan")):
            lifetime.seal(record)
            proof.proof(record, "fixture-inode", fresh=False)
        for launch in record["launches"]:
            receipt = launch["observation_quiescence"]
            self.assertEqual(receipt["group"], "same-boot-recorded-ended")
            self.assertNotIn("samples", receipt)
            self.assertEqual(receipt["identity"], reconcile.identity(launch))
            self.assertEqual(receipt["process_completion"], launch["process_completion"])
            receipt["samples"] = []
            with self.assertRaises(ValueError):
                reconcile.validate_quiescence(launch)
            del receipt["samples"]
            receipt["observed_boot"] = "22222222-2222-2222-2222-222222222222"
            with self.assertRaises(ValueError):
                reconcile.validate_quiescence(launch)

    def test_existing_same_boot_census_receipt_still_validates(self):
        import worktree_lifetime_reconcile as reconcile
        record = self.record()
        identity = {"path": "/worktree", "source_inode": "fixture-inode"}
        launch = record["launches"][0]
        boot = launch["boot_id"]
        with patch.object(owner, "recorded_process_status", return_value={"status": "pid-absent"}):
            reconcile.reconcile(record)
        now = time.time()
        sample = {"status": "available", "boot_id": boot, "uid": os.getuid(),
                  "references": 0, "uncertain": 0}
        samples = [dict(sample, observed_at=now - 4), dict(sample, observed_at=now - 2)]
        legacy = {"schema": "owner-observation-quiescence/v1", "identity": reconcile.identity(launch),
                  "process_completion": dict(launch["process_completion"]),
                  "group": "same-boot-proc-census", "observed_boot": boot,
                  "worktree_identity": dict(identity), "samples": samples, "observed_at": now - 1}
        launch["observation_quiescence"] = legacy
        reconcile.validate_quiescence(launch, identity)
        with self.assertRaises(ValueError):
            reconcile.validate_quiescence(launch, dict(identity, source_inode="other"))
        for bad in (dict(samples[1], references=1), dict(samples[1], uncertain=1),
                    dict(samples[1], status="unavailable"),
                    dict(samples[1], observed_at=samples[0]["observed_at"] + 1)):
            launch["observation_quiescence"] = dict(legacy, samples=[samples[0], bad])
            with self.assertRaises(ValueError):
                reconcile.validate_quiescence(launch, identity)

    def test_same_boot_idle_quiescence_uses_recorded_identity_only(self):
        import worktree_lifetime_reconcile as reconcile
        record = self.record()
        record["identity"] = {"path": "/worktree", "source_inode": "fixture-inode"}
        boot = record["launches"][0]["boot_id"]
        with patch.object(owner, "boot_id", return_value=boot), \
                patch.object(owner, "recorded_process_status", return_value={"status": "pid-absent"}), \
                patch.object(time, "sleep", side_effect=AssertionError("unexpected sleep")):
            reconcile.reconcile(record)
            lifetime.idle_quiescence(record)
        self.assertEqual(record["state"], "sealed")
        for launch in record["launches"]:
            receipt = launch["observation_quiescence"]
            self.assertEqual(receipt["group"], "same-boot-recorded-ended")
            reconcile.validate_quiescence(launch, record["identity"])

    def test_present_removal_proof_rechecks_recorded_parents(self):
        with tempfile.TemporaryDirectory() as directory:
            record = self.record()
            record["identity"] = {"path": directory, "source_inode": "fixture-inode"}
            boot = record["launches"][0]["boot_id"]
            with patch.object(owner, "boot_id", return_value=boot), \
                    patch.object(owner, "recorded_process_status", return_value={"status": "pid-absent"}) as parent:
                lifetime.seal(record)
                parent.reset_mock()
                proof.inspect(record, Path(directory), ["fixture-inode"], None, lambda *_: None)
                self.assertEqual(parent.call_count, 2)
                with closing(sqlite3.connect(":memory:")) as db:
                    db.execute("CREATE TABLE worktree_managed_lifetimes (path TEXT PRIMARY KEY, record TEXT)")
                    db.execute("INSERT INTO worktree_managed_lifetimes VALUES (?, ?)",
                               (directory, json.dumps(record)))
                    for status in ("same-process-alive", "unknown"):
                        parent.return_value = {"status": status}
                        with self.subTest(admission=status), \
                                self.assertRaisesRegex(ValueError, "parent no longer finished"):
                            owner.begin_creation(db, directory)
                    parent.return_value = {"status": "pid-absent"}
                    self.assertTrue(owner.begin_creation(db, directory))
                parent.return_value = {"status": "same-process-alive"}
                with self.assertRaisesRegex(ValueError, "parent no longer finished"):
                    proof.inspect(record, Path(directory), ["fixture-inode"], None, lambda *_: None)

    def test_same_boot_alive_or_unknown_recorded_process_preserves_worktree(self):
        for status in ("same-process-alive", "unknown"):
            record = self.record()
            record["identity"] = {"path": "/worktree", "source_inode": "fixture-inode"}
            boot = record["launches"][0]["boot_id"]
            with self.subTest(status=status), patch.object(owner, "boot_id", return_value=boot), \
                    patch.object(owner, "recorded_process_status", return_value={"status": status}), \
                    self.assertRaises(ValueError):
                lifetime.seal(record)
            self.assertEqual(record["state"], "running")
            self.assertNotIn("observation_quiescence", record["launches"][0])

    def test_seal_checks_every_launch_and_preserves_distinct_receipt_contract(self):
        import worktree_lifetime_reconcile as reconcile
        record = self.record()
        record["identity"] = {"source_inode": "fixture-inode"}
        with patch.object(owner, "boot_id", return_value="22222222-2222-2222-2222-222222222222"):
            lifetime.seal(record)
            proof.proof(record, "fixture-inode", fresh=False)
        self.assertEqual(record["state"], "sealed")
        self.assertTrue(all(reconcile.finished(launch) for launch in record["launches"]))
        del record["launches"][0]["observation_quiescence"]
        with self.assertRaisesRegex(ValueError, "observation completion"):
            proof.proof(record, "fixture-inode", fresh=False)


    def test_active_recorded_process_is_not_persisted_as_completion(self):
        import worktree_lifetime_reconcile as reconcile
        record = self.record()
        with patch.object(owner, "recorded_process_status", return_value={"status": "same-process-alive"}):
            self.assertEqual(reconcile.reconcile(record), {"finished": 0, "active": 2, "unknown": 0})
        self.assertTrue(all("process_completion" not in launch for launch in record["launches"]))

    def test_idle_quiescence_reconciles_exited_owner_cgroup_before_drain(self):
        import worktree_lifetime_reconcile as reconcile
        record = self.record()
        record["identity"] = {"path": "/worktree", "source_inode": "fixture-inode"}
        boot = record["launches"][0]["boot_id"]
        with patch.object(owner, "boot_id", return_value=boot), \
                patch.object(owner, "recorded_process_status", return_value={"status": "pid-absent"}):
            lifetime.idle_quiescence(record)
        self.assertEqual(record["state"], "sealed")
        self.assertTrue(all(reconcile.finished(launch) for launch in record["launches"]))
        # Alive owner still fails closed without sealing.
        alive = self.record()
        alive["identity"] = {"path": "/worktree", "source_inode": "fixture-inode"}
        with patch.object(owner, "boot_id", return_value=boot), \
                patch.object(owner, "recorded_process_status", return_value={"status": "same-process-alive"}), \
                self.assertRaisesRegex(ValueError, "not reconciled as finished"):
            lifetime.idle_quiescence(alive)
        self.assertEqual(alive["state"], "running")

    def test_lifecycle_status_reconciles_owner_cgroup_and_terminal_honors_repos_json(self):
        import worktree_lifecycle_status as status_mod
        import worktree_lifecycle_terminal as terminal_mod
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            ssd_base = root / "ssd-worktrees"
            wt = ssd_base / "repo-feature"
            wt.mkdir(parents=True)
            config = root / "repos.json"
            config.write_text(json.dumps({"worktree_base_dir": str(ssd_base)}), encoding="utf-8")
            db_path = root / "owners.db"
            record = dict(self.record(), schema=1)
            record["identity"] = {"path": str(wt), "source_inode": owner.inode(wt),
                                  "admin": str(root / "admin"), "admin_inode": "1:1",
                                  "common": str(root / "common")}
            record["task"] = {"issue": "43415", "repo": "fixture/repo"}
            with closing(sqlite3.connect(str(db_path))) as db:
                db.execute("CREATE TABLE worktree_owners (worktree_path TEXT PRIMARY KEY, owner_pid INTEGER)")
                lifetime.initialize(db)
                lifetime.save(db, record)
                db.commit()
            env = {k: v for k, v in os.environ.items()
                   if k not in ("AIDEVOPS_WORKTREE_BASE_DIR", "AIDEVOPS_WORKTREES_DIR")}
            env.update(WORKTREE_REGISTRY_DB=str(db_path), WORKTREE_REGISTRY_DIR=str(root),
                       AIDEVOPS_REPOS_JSON=str(config), AIDEVOPS_LIFECYCLE_DISABLED="0")
            with patch.dict(os.environ, env, clear=True), \
                    patch.object(status_mod.archive, "managed_module", return_value=lifetime), \
                    patch.object(owner, "recorded_process_status", return_value={"status": "pid-absent"}), \
                    patch.object(lifetime, "verify_identity", return_value=None):
                observed = status_mod.records(10, selected_paths=[str(wt)])
                self.assertEqual(len(observed["entries"]), 1)
                self.assertIn("recorded_processes", observed["entries"][0])
                reconciled = status_mod.reconcile_processes(10)
                self.assertEqual((reconciled["records"], reconciled["finished"]), (1, 2))
                self.assertEqual(terminal_mod.reserve_present(10), [str(wt)])
                self.assertEqual(status_mod.report(10)["storage"]["worktrees"]["path"], str(ssd_base))


if __name__ == "__main__":
    unittest.main()
