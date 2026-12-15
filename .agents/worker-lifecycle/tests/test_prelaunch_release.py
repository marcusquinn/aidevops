# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""A worker aborted at prelaunch releases its own never-bound generation (GH#42465)."""

import json
import os
from pathlib import Path
import subprocess  # nosec B404 # fixed registry entry in disposable repositories
import sys
import tempfile
import unittest
from unittest.mock import patch

from worker_lifecycle import finished_pull_requests, retirement
from worker_lifecycle.cleanup import cleanup_pass
from worker_lifecycle.creation import WorktreeSpec, create_worktree
from worker_lifecycle.enrollment import GenerationEnrollment
from worker_lifecycle.never_bound import OWNED, PRELAUNCH_ABORT, release_prelaunch_abort
from worker_lifecycle.unowned_evidence import unowned_authorized, unowned_event_id
from worker_lifecycle.storage import LifecycleRegistry

CAUSE = "worker_claim_ready_transition_failed"
ATTEMPT = "attempt-1:fixture"


class PrelaunchRelease(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="lifecycle-prelaunch-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        environment = {
            key: value for key, value in os.environ.items()
            if not key.startswith(("GIT_", "AIDEVOPS_", "WORKTREE_REGISTRY_"))
        }
        environment.update(HOME=str(self.root), LC_ALL="C",
                           XDG_CONFIG_HOME=str(self.root / "config"))
        isolated = patch.dict(os.environ, environment, clear=True)
        isolated.start()
        self.addCleanup(isolated.stop)
        self.repo = self.root / "repository"
        self.output = self.root / "archives"
        self.output.mkdir(mode=0o700)
        self.store = LifecycleRegistry.initialize(self.root / "state")
        retirement._git("init", "-q", "--initial-branch=main", str(self.repo))
        self.git("config", "core.hooksPath", os.devnull)
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "-q", "--allow-empty", "-m", "fixture")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")

    def git(self, *arguments):
        return retirement._git("-C", str(self.repo), *arguments)

    def enrolled(self, name):
        """A freshly enrolled, never-bound dispatch tree on its own branch."""
        target = self.root / "worktrees" / name
        target.parent.mkdir(exist_ok=True)
        self.git("worktree", "add", "-q", "-b", f"branch-{name}", str(target), "HEAD")
        return target, GenerationEnrollment(self.store).resolve(target, create=True)

    def admission(self, generation):
        with self.store.connection() as connection:
            return connection.execute(
                "SELECT state FROM generation_admissions WHERE generation_id=?",
                (generation,)).fetchone()["state"]

    def release(self, target):
        return release_prelaunch_abort(self.store, target, CAUSE, ATTEMPT)

    def cleanup(self):
        config = self.root / "repos.json"
        config.write_text(json.dumps({"initialized_repos": [
            {"path": str(self.repo), "slug": "fixture/repository"}]}))
        with patch.object(finished_pull_requests, "registry_prs", return_value=[]):
            return cleanup_pass(self.store, config, self.output)

    def test_release_journals_cause_and_next_pass_retires_archive_first(self):
        target, generation = self.enrolled("aborted")
        result = self.release(target)
        self.assertEqual((result["status"], result["generation_id"]),
                         ("released", generation), result)
        self.assertEqual(self.admission(generation), "closed")
        self.assertTrue(unowned_authorized(self.store, generation))
        event = retirement._event(self.store, unowned_event_id(generation))
        self.assertEqual(event[PRELAUNCH_ABORT], {"cause": CAUSE, "attempt_id": ATTEMPT})
        self.assertEqual((event["owner_check"], event["git_state"]),
                         ("never-bound", "nothing-to-lose"))
        self.assertTrue(target.exists())  # The worker never removes its tree.
        # A replay writes nothing and reports the standing release.
        self.assertEqual(self.release(target)["status"], "already-released")
        self.assertEqual(retirement._event(self.store, unowned_event_id(generation)), event)
        # Inside the 6 h grace, the next pass retires it archive-first.
        report = self.cleanup()
        self.assertEqual(report["retired"], 1, report)
        self.assertFalse(target.exists())
        retired = report["results"][0]
        self.assertEqual(self.git("rev-parse", retired["wip_ref"]), retired["wip_sha"])
        self.git("rev-parse", "--verify", "refs/heads/branch-aborted")  # Branch kept.

    def test_release_never_closes_owned_changed_or_locked_trees(self):
        def untracked(target):
            (target / "untracked.txt").write_text("keep")

        def unpushed(target):
            retirement._git("-C", str(target), "-c", "user.name=Fixture",
                            "-c", "user.email=fixture@example.invalid", "commit", "-q",
                            "--allow-empty", "-m", "local only")

        def lock(target):
            self.git("worktree", "lock", str(target))

        for name, change, reason in (("untracked", untracked, "uncommitted-changes"),
                                     ("unpushed", unpushed, "unpushed-commits-1"),
                                     ("locked", lock, "git-worktree-locked")):
            with self.subTest(case=name):
                target, generation = self.enrolled(name)
                change(target)
                self.assertEqual((self.release(target)["status"], self.release(target)["reason"]),
                                 ("retained", reason))
                self.assertEqual(self.admission(generation), "open")
                self.assertIsNone(retirement._event(self.store, unowned_event_id(generation)))
        owned = self.root / "worktrees" / "owned"
        create_worktree(self.store, WorktreeSpec(self.repo, owned, "HEAD", ("--detach",)),
                        os.getpid(), "prelaunch-owned-fixture")
        result = self.release(owned)
        self.assertEqual((result["status"], result["reason"]), ("retained", OWNED))
        self.assertEqual(self.admission(result["generation_id"]), "open")

    def test_release_refuses_not_enrolled_absent_and_unsafe_evidence(self):
        plain = self.root / "worktrees" / "plain"
        plain.parent.mkdir(exist_ok=True)
        self.git("worktree", "add", "-q", "--detach", str(plain), "HEAD")
        self.assertEqual(self.release(plain)["reason"], "not-enrolled")
        self.assertEqual(self.release(self.root / "absent")["reason"], "worktree-absent")
        target, _ = self.enrolled("unsafe")
        for cause, attempt in (("bad cause", ATTEMPT), (CAUSE, ""), (CAUSE, "a/b")):
            with self.assertRaisesRegex(ValueError, "invalid-prelaunch-abort-evidence"):
                release_prelaunch_abort(self.store, target, cause, attempt)

    def test_release_cli_reports_json(self):
        target, generation = self.enrolled("cli")
        entry = Path(__file__).resolve().parents[1] / "worker-registry.py"
        completed = subprocess.run(  # nosec B603 # disposable registry and repositories
            [sys.executable, "-E", "-s", "-B", str(entry), "--state-dir",
             str(self.store.directory), "release-prelaunch-abort", "--path", str(target),
             "--cause", CAUSE, "--attempt-id", ATTEMPT],
            capture_output=True, check=True, timeout=120,
        )
        result = json.loads(completed.stdout)
        self.assertEqual((result["status"], result["generation_id"]), ("released", generation))
        self.assertEqual(self.admission(generation), "closed")


if __name__ == "__main__":
    unittest.main()
