"""GH#43068: shared-registry owners are admitted into the lifecycle authority.

Disposable Git integration driving the real shell bridge
(shared-worktree-registry.sh) against an isolated lifecycle store.
"""

from contextlib import contextmanager
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess  # nosec B404 # owned Git, Bash and sleeper processes in disposable fixtures
import sys
import tempfile
import unittest
from uuid import uuid4

from worker_lifecycle.admission import AdmissionClosed, AdmissionRegistry
from worker_lifecycle.cleanup_plan import prepare_cleanup
from worker_lifecycle.enrollment import GenerationEnrollment
from worker_lifecycle.owner_bridge import marker_present
from worker_lifecycle.session import admit_enrolled_session, admit_session
from worker_lifecycle.storage import LifecycleRegistry

ENTRY = Path(__file__).resolve().parents[1] / "worker-registry.py"
SCRIPTS = Path(__file__).resolve().parents[2] / "scripts"
REGISTRY_LIB = SCRIPTS / "shared-worktree-registry.sh"
INHERITED_PREFIXES = ("GIT_", "AIDEVOPS_", "WORKER_LIFECYCLE_", "OPENCODE_", "CLAUDE_", "WORKTREE_")


@unittest.skipUnless(shutil.which("sqlite3"), "the shared worktree registry needs the sqlite3 CLI")
class OwnerBridge(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="owner-bridge-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.repo = self.root / "repo"
        self.tree = self.root / "tree"
        self.git("init", "-q", str(self.repo))
        self.git("-C", str(self.repo), "commit", "-q", "--allow-empty", "-m", "fixture")
        self.git("-C", str(self.repo), "worktree", "add", "-q", "-b", "fixture-branch", str(self.tree))
        self.store = LifecycleRegistry.initialize(self.root / "state")
        self.enrollment = GenerationEnrollment(self.store)
        self.registry_db = self.root / "registry" / "worktree-registry.db"

    def git(self, *args):
        git = shutil.which("git")
        if git is None:
            self.fail("Git is required for the owner bridge integration")
        return subprocess.run(  # nosec B603 # resolved Git, fixed test operations, no shell
            [git, "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false",
             "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", *args],
            check=True, capture_output=True, timeout=15,
            env={name: value for name, value in os.environ.items() if not name.startswith("GIT_")},
        )

    @contextmanager
    def sleeper(self):
        with subprocess.Popen(  # nosec B603 # owned sleeper, terminated below
            [sys.executable, "-c", "import time; time.sleep(120)"],
        ) as process:
            try:
                yield process
            finally:
                process.kill()
                process.wait(timeout=10)

    def shell(self, script, *args, **extra):
        """Run SCRIPT after sourcing the registry library in an isolated environment."""
        bash = shutil.which("bash")
        if bash is None:
            self.fail("Bash is required for the owner bridge integration")
        env = {name: value for name, value in os.environ.items()
               if not name.startswith(INHERITED_PREFIXES)}
        home = self.root / "home"
        home.mkdir(exist_ok=True)
        env.update(
            HOME=str(home),
            WORKTREE_REGISTRY_DIR=str(self.registry_db.parent),
            WORKTREE_REGISTRY_DB=str(self.registry_db),
            AIDEVOPS_LIFECYCLE_STATE_DIR=str(self.store.directory),
        )
        env.update(extra)
        return subprocess.run(  # nosec B603 # fixed fixture script against owned stores
            [bash, "-c", 'source "$1" || exit 90; shift; ' + script,
             "fixture", str(REGISTRY_LIB), *args],
            env=env, capture_output=True, text=True, timeout=120,
        )

    def register(self, pid, *flags, session="build-session", task="build"):
        return self.shell(
            'register_worktree "$1" fixture-branch --task "$2" --session "$3" --owner-pid "$4" "${@:5}"',
            str(self.tree), task, session, str(pid), *flags,
        )

    def runs(self):
        return self.store.summary()["runs"]

    def owner_rows(self):
        if not self.registry_db.exists():
            return []
        with sqlite3.connect(self.registry_db) as connection:
            return connection.execute("SELECT owner_pid, owner_session FROM worktree_owners").fetchall()

    def cli(self, *args):
        completed = subprocess.run(  # nosec B603 # fixed CLI, isolated store and worktree
            [sys.executable, "-E", "-s", "-B", str(ENTRY), *args],
            capture_output=True, text=True, timeout=60,
        )
        return completed.returncode, json.loads(completed.stdout)

    def test_live_registered_owner_holds_tree_after_creator_exits(self):
        """The n42a sequence: creator A exits while registered owner B still runs."""
        with self.sleeper() as creator, self.sleeper() as owner:
            admit_session(self.store, self.tree, creator.pid, "creator-session")
            registered = self.register(owner.pid)
            self.assertEqual(registered.returncode, 0, registered.stderr)
            self.assertEqual(self.runs(), {"bound": 2})
            creator.kill()
            creator.wait(timeout=10)
            held = prepare_cleanup(self.store, self.tree)
            self.assertEqual((held["status"], held["unfinished_runs"]), ("waiting-for-runs", 1))
            self.assertEqual(held["admission"], "open")
            # Re-registration by the same owner replays its run.
            self.assertEqual(self.register(owner.pid).returncode, 0)
            self.assertEqual(self.store.summary()["runs"], {"bound": 1, "ended": 1})
        ended = prepare_cleanup(self.store, self.tree)
        self.assertEqual((ended["status"], ended["admission"]), ("registered-runs-ended", "closed"))

    def test_closed_generation_refuses_registration_without_registry_write(self):
        generation = self.enrollment.resolve(self.tree, create=True)
        AdmissionRegistry(self.store).close_generation(str(uuid4()), generation)
        with self.sleeper() as owner:
            refused = self.register(owner.pid)
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("generation-not-open", refused.stderr)
        self.assertEqual(self.owner_rows(), [])

    def test_rejected_claimant_is_never_admitted(self):
        """GH#41957: a conflicting claim leaves both registries unchanged."""
        self.enrollment.resolve(self.tree, create=True)
        with self.sleeper() as holder, self.sleeper() as claimant:
            self.assertEqual(self.register(holder.pid, session="holder").returncode, 0)
            claim = self.shell(
                'claim_worktree_ownership "$1" fixture-branch --session other --owner-pid "$2";'
                ' rc=$?; printf "%s %s" "$rc" "$WORKTREE_CLAIM_STATUS"',
                str(self.tree), str(claimant.pid),
            )
            self.assertEqual(claim.stdout, "1 conflict", claim.stderr)
            self.assertEqual(self.runs(), {"bound": 1})
            self.assertEqual([row[0] for row in self.owner_rows()], [holder.pid])

    def test_claim_refused_by_closed_generation_releases_the_row(self):
        generation = self.enrollment.resolve(self.tree, create=True)
        AdmissionRegistry(self.store).close_generation(str(uuid4()), generation)
        with self.sleeper() as claimant:
            claim = self.shell(
                'claim_worktree_ownership "$1" fixture-branch --session late --owner-pid "$2";'
                ' rc=$?; printf "%s %s" "$rc" "$WORKTREE_CLAIM_STATUS"',
                str(self.tree), str(claimant.pid),
            )
        self.assertEqual(claim.stdout, "1 unavailable", claim.stderr)
        self.assertEqual(self.owner_rows(), [])

    def test_prelaunch_opt_out_and_cleanup_lock_stay_never_bound(self):
        """GH#42309/GH#42465: transient holds must not bind a pre-created tree."""
        generation = self.enrollment.resolve(self.tree, create=True)
        with self.sleeper() as dispatcher:
            opted_out = self.register(dispatcher.pid, "--no-lifecycle-admit", session="dispatch-precreate-1")
            self.assertEqual(opted_out.returncode, 0, opted_out.stderr)
            lock = self.shell(
                'unregister_worktree "$1"; claim_worktree_ownership "$1" fixture-branch'
                ' --task worktree-removal --session "cleanup:$2" --owner-pid "$2"',
                str(self.tree), str(dispatcher.pid),
            )
            self.assertEqual(lock.returncode, 0, lock.stderr)
        # No run or binding: never_bound and release-prelaunch-abort still apply.
        self.assertEqual((self.runs(), self.store.summary()["bindings"]), ({}, 0))
        self.assertEqual(self.enrollment.resolve(self.tree), generation)

    def test_unenrolled_trees_are_a_no_op_without_touching_the_store(self):
        with self.sleeper() as owner:
            self.assertEqual(self.register(owner.pid).returncode, 0)
            plain = self.root / "plain"
            plain.mkdir()
            self.assertFalse(marker_present(plain))
            self.assertFalse(marker_present(self.tree))
            missing_state = self.root / "absent-state"
            for path in (self.tree, plain):
                code, report = self.cli("--state-dir", str(missing_state), "admit-session",
                                        "--if-enrolled", "--path", str(path),
                                        "--pid", str(owner.pid), "--session-id", "legacy")
                self.assertEqual((code, report["status"]), (0, "not-enrolled"))
        self.assertFalse(missing_state.exists())
        self.assertEqual((self.runs(), self.store.summary()["bindings"]), ({}, 0))
        self.assertEqual(len(self.owner_rows()), 1)

    def test_if_enrolled_refuses_initialize_and_unavailable_store(self):
        self.enrollment.resolve(self.tree, create=True)
        base = ["admit-session", "--if-enrolled", "--path", str(self.tree),
                "--pid", str(os.getpid()), "--session-id", "fixture"]
        code, report = self.cli("--state-dir", str(self.store.directory), *base, "--initialize")
        self.assertEqual((code, report.get("reason")), (2, "ValueError"))
        code, _ = self.cli("--state-dir", str(self.root / "absent-state"), *base)
        self.assertEqual(code, 2)
        self.assertEqual(self.runs(), {})
        with self.assertRaises(AdmissionClosed):
            generation = self.enrollment.inspect(self.tree)
            AdmissionRegistry(self.store).close_generation(str(uuid4()), generation)
            admit_enrolled_session(self.store, self.tree, os.getpid(), "late")

    def test_caller_release_relinquishes_its_bridge_admitted_run(self):
        """Steerage: a finished owner's release makes the tree purgeable at once."""
        self.enrollment.resolve(self.tree, create=True)
        released = self.shell(
            'register_worktree "$1" fixture-branch --task build --owner-pid "$$" || exit 3;'
            ' unregister_worktree_if_owner_pid "$1" "$$" || exit 4',
            str(self.tree),
        )
        self.assertEqual(released.returncode, 0, released.stderr)
        self.assertEqual(self.runs(), {"ended": 1})
        self.assertEqual(self.owner_rows(), [])


if __name__ == "__main__":
    unittest.main()
