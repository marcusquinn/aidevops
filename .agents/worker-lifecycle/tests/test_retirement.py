"""Exercise retirement only in disposable repositories, using the real backend."""

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess  # nosec B404 # fixed creator program in disposable repositories
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
from uuid import UUID, uuid4, uuid5

from worker_lifecycle import (
    cleanup_failure,
    finished_pull_requests,
    interrupted_removal,
    never_bound,
    preservation,
    retirement,
    trash,
)

from worker_lifecycle.cleanup import cleanup_pass
from worker_lifecycle.never_owned import reclaim_unowned, retire_enrolled_only
from worker_lifecycle.cleanup_plan import prepare_cleanup
from worker_lifecycle.creation import WorktreeSpec, create_worktree
from worker_lifecycle.enrollment import GenerationEnrollment, _git_directory
from worker_lifecycle.hold_policy import HoldSchedule
from worker_lifecycle.unowned_evidence import UNOWNED_AUTHORIZED
from worker_lifecycle.refusal import refusal_code
from worker_lifecycle.retirement_trash import recover_nested
from worker_lifecycle.storage import LifecycleRegistry, StoreConflict
from worker_lifecycle.trash import pending_retirement, reap


def age_past_clock_slack():
    """Let fixture content predate the backdated deletion-only boundary.

    The boundary sits one clock slack before the snapshot check (GH#37326), so
    content a fast runner wrote inside that window would count as a late change.
    """
    time.sleep(interrupted_removal.CLOCK_SLACK_NS / 1e9)


def legacy_preserve_wip(store, path, repo, base_branch, root):
    """Write the archive-backed receipt every plan recorded before GH#42502.

    Mirrors the retired archive producer with the archive primitives that
    legacy verification still uses, so journals from before the transition can
    be exercised. Only the returned status matches the new plan gate.
    """
    prepared = prepare_cleanup(store, path)
    generation = str(prepared["generation_id"])
    snapshot = preservation._snapshot(path)
    operation = str(uuid5(UUID(generation), "legacy-preserve-wip-fixture"))
    archive = Path(preservation._helper(
        "archive", str(path), "--repo", repo, "--unattributed",
        "--reason", "unattributed-worktree", "--base-branch", base_branch,
        "--output-root", str(root),
    ))
    manifest = preservation._verify(archive, path, root, snapshot)
    receipt = {
        "type": "wip-preserved", "generation_id": generation,
        "archive": str(archive), "snapshot": snapshot,
        "manifest_sha256": hashlib.sha256((archive / "manifest.json").read_bytes()).hexdigest(),
        "base_sha": manifest["base_sha"],
        "base_ref": preservation._retain_base(path, operation, manifest["base_sha"]),
        "common_repository_required": True,
    }
    with store.connection(write=True) as connection:
        store._event(connection, operation, receipt)
    return dict(prepared, status="wip-ref-verified", operation_id=operation)


def legacy_container_plan(store, path, generation, archive):
    """Journal the private-container plan every retirement used before GH#42504.

    Mirrors the retired plan producer so in-flight pre-trash plans (relocation
    by `git worktree move`, native removal, deletion-only resume) stay covered.
    """
    plan = retirement._plan_fields(store, path, generation, archive)
    container = Path(tempfile.mkdtemp(prefix=".lifecycle-retire-", dir=path.parent))
    plan.update(container=str(container), container_identity=container.lstat().st_ino)
    retirement._record(store, generation, "planned", plan)
    return plan


class RetirementFixtures(unittest.TestCase):
    """Shared disposable-repository fixtures; defines no tests of its own."""
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="lifecycle-retirement-")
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
        self.target = self.root / "worktree with spaces"
        self.output = self.root / "archives"
        self.output.mkdir(mode=0o700)
        self.store = LifecycleRegistry.initialize(self.root / "state")
        retirement._git("init", "-q", "--initial-branch=main", str(self.repo))
        self.git("config", "core.hooksPath", os.devnull)
        self.git("-c", "user.name=Fixture", "-c",
                 "user.email=fixture@example.invalid", "commit", "-q",
                 "--allow-empty", "-m", "fixture")

    def git(self, *arguments):
        return retirement._git("-C", str(self.repo), *arguments)

    def wip_refs(self):
        """Pinned WIP refs in the common repository; no archive is ever written."""
        self.assertEqual(list(self.output.rglob("manifest.json")), [])
        return self.git("for-each-ref", "--format=%(refname)", "refs/aidevops/wip/").split()

    def wip_files(self, result):
        """Files the verified WIP commit preserved, read from the pinned ref."""
        sha = result["wip_sha"]
        self.assertEqual(result["wip_ref"], f"refs/aidevops/wip/{result['generation_id']}")
        self.assertEqual(self.git("rev-parse", result["wip_ref"]), sha)
        names = self.git("ls-tree", "-r", "-z", "--name-only", sha).split("\0")
        return {name: self.git("show", f"{sha}:{name}") for name in names if name}

    def create(self):
        program = (
            "import os,sys; from pathlib import Path; "
            "from worker_lifecycle.creation import WorktreeSpec, create_worktree; "
            "from worker_lifecycle.storage import LifecycleRegistry; "
            "target=Path(sys.argv[3]); "
            "create_worktree(LifecycleRegistry(Path(sys.argv[1])), "
            "WorktreeSpec(Path(sys.argv[2]), target, 'HEAD', ('--detach',)), "
            "os.getpid(), 'owned-creator'); "
            "(target/'work.txt').write_text('unfinished result'); "
            "(target/'.gitignore').write_text('*.ignored\\n'); "
            "(target/'cache.ignored').write_text('discarded fixture')"
        )
        subprocess.run(  # nosec B603 # fixture paths are argv, no shell
            [sys.executable, "-E", "-s", "-B", "-c", program,
             str(self.store.directory), str(self.repo), str(self.target)],
            cwd=Path(__file__).resolve().parents[1],
            check=True, capture_output=True, timeout=30,
        )

    def retire(self):
        if not hasattr(self, "generation"):
            self.generation = GenerationEnrollment(self.store).inspect(self.target)
        return retirement.retire_worktree(
            self.store, self.target, self.generation,
            retirement.ArchiveTarget("fixture/repository", "main", self.output),
        )

    @staticmethod
    def container_plans():
        """Journal new plans in the pre-GH#42504 private-container shape."""
        return patch.object(retirement, "_new_plan", side_effect=legacy_container_plan)

    def interrupt_after_move(self):
        """Interrupt a pre-GH#42504 container plan right after `git worktree move`."""
        native = retirement._git

        def interrupted(*arguments):
            result = native(*arguments)
            if "move" in arguments:
                raise OSError("fixture interruption after relocation")
            return result

        # Uses RetirementContract directly so helper stays self-contained.
        with RetirementContract.container_plans(), \
                patch.object(retirement, "_git", side_effect=interrupted):
            with self.assertRaisesRegex(OSError, "fixture interruption"):
                self.retire()
        self.assertFalse(self.target.exists())

    def planned(self):
        return retirement._event(self.store, retirement._event_id(self.generation, "planned"))

    def interrupt_after_rename(self):
        """Kill a trash-rename retirement after the rename, before `worktree-retired`."""
        with patch.object(retirement, "_release_admission",
                          side_effect=OSError("fixture interruption after rename")):
            with self.assertRaisesRegex(OSError, "fixture interruption"):
                self.retire()
        plan = self.planned()
        self.assertEqual(plan["removal_mode"], "trash-rename")
        self.assertFalse(self.target.exists())
        self.assertTrue(Path(plan["trash_target"]).is_dir())
        self.assertIsNone(retirement._event(
            self.store, retirement._event_id(self.generation, "retired")))
        self.assertTrue(self.admitted())
        return plan

    def codex_config(self):
        """Install runtime-local configuration in the disposable worktree."""
        self.git("config", "extensions.worktreeConfig", "true")
        admin = retirement._git("-C", str(self.target), "rev-parse", "--absolute-git-dir")
        config = Path(admin) / "config.worktree"
        config.write_bytes(b'[codex]\n\tlocalEnvironmentConfigPath = /fixture/environment.toml\n')
        return config

    def codex_archive_config(self):
        """Install a Codex archive identity marker in the disposable worktree."""
        admin = retirement._git("-C", str(self.target), "rev-parse", "--absolute-git-dir")
        config = Path(admin) / "codex-archive.config"
        config.write_bytes(b"[codex]\n\tarchiveid = fixture-identity\n")
        return config

    def create_nested(self):
        self.base = self.root / "base"
        self.outer = self.base / "outer"
        self.git("worktree", "add", "-q", "--detach", str(self.outer))
        self.target = self.outer / "nested"
        os.environ["AIDEVOPS_WORKTREE_BASE_DIR"] = str(self.base)
        self.create()

    def legacy_nested_plan(self):
        """Stop an old writer at its durable plan, before making the guard."""
        self.create_nested()
        with patch.object(retirement, "trash_entry",
                          side_effect=lambda path, gen: trash.trash_root(path.parent)
                          / f"{path.name}.{gen}"), \
                patch.object(retirement, "require_trash_destination"), \
                patch.object(retirement, "_finish", side_effect=OSError("planned")):
            with self.assertRaisesRegex(OSError, "planned"):
                self.retire()
        return Path(self.planned()["trash_target"])

    def commit_outer(self, message):
        self.git("-C", str(self.outer), "-c", "user.name=Fixture", "-c",
                 "user.email=fixture@example.invalid", "commit", "-q", "-m", message)

    def stale_nested(self, name):
        """A linked tree moved into the outer trash whose Git admin was pruned."""
        source = self.outer / f"source-{uuid4().hex[:8]}"
        self.git("worktree", "add", "-q", "--detach", str(source))
        (source / "work.txt").write_text("unfinished result")
        entry = trash.trash_root(self.outer) / name
        source.rename(entry)
        self.git("worktree", "prune")
        return entry

    def check_tracked_recovery_refusal(self, mode, path):
        self.create_nested()
        trash.trash_root(self.outer).mkdir(mode=0o700)
        entry = self.stale_nested("nested.abcdef012345")
        oid = (self.git("rev-parse", "HEAD") if mode == "160000" else
               self.git("hash-object", "-w", str(entry / "work.txt")))
        outer = ("-C", str(self.outer))
        self.git(*outer, "update-index", "--add", "--cacheinfo", f"{mode},{oid},{path}")
        for state in ("index", "HEAD"):
            if state == "HEAD":
                self.commit_outer("track recovery alias")
                self.git(*outer, "update-index", "--force-remove", "--", path)
            with self.subTest(state=state):
                with self.assertRaisesRegex(ValueError, "tracked-nested-trash"):
                    recover_nested(self.base, entry, self.output)
                self.assertTrue(entry.is_dir())
                self.assertEqual(list(self.output.iterdir()), [])

    def backdate_git_state(self, path, seconds=None):
        """Age a Git administration entry past the abandoned-state window."""
        stamp = time.time() - (seconds or 2 * preservation.STALE_GIT_STATE_SECONDS)
        os.utime(path, (stamp, stamp))

    def enrolled_only(self, confirm):
        return retire_enrolled_only(
            self.store, self.cleanup_config(), self.output, self.target, confirm,
        )

    def interrupt_removal(self, late=None):
        """Delete part of the private tree, then fail as a timed-out native removal."""
        age_past_clock_slack()
        native = retirement._git

        def interrupted(*arguments):
            if "remove" in arguments:
                (Path(arguments[-1]) / "work.txt").unlink()
                if late is not None:
                    late(Path(arguments[-1]))
                raise OSError("fixture interruption during removal")
            return native(*arguments)

        with self.container_plans(), patch.object(retirement, "_git", side_effect=interrupted):
            with self.assertRaisesRegex(OSError, "fixture interruption"):
                self.retire()

    def cleanup_config(self, **settings):
        config = self.root / "repos.json"
        config.write_text(json.dumps({"initialized_repos": [{
            "path": str(self.repo), "slug": "fixture/repository", **settings,
        }]}))
        return config

    def recheck_due(self):
        """Bring every scheduled hold re-check due, as elapsed time would (GH#42174)."""
        holds = HoldSchedule(self.store.directory)
        for entry in holds.entries.values():
            entry["until"] = 0.0
        holds.changed = True
        holds.save({})

    def vanish_planned_retirement(self, keep_admin=False):
        """Remove the relocated tree, its container and admin dir outside the executor."""
        self.create()
        self.interrupt_after_move()
        plan = retirement._event(
            self.store, retirement._event_id(self.generation, "planned"))
        shutil.rmtree(plan["container"])
        if not keep_admin:
            shutil.rmtree(plan["git_directory"])
        return plan

    def admitted(self):
        with self.store.connection() as connection:
            return connection.execute(
                "SELECT 1 FROM generation_admissions WHERE generation_id=?",
                (self.generation,),
            ).fetchone() is not None

    def open_pr_fixture(self):
        self.create()
        self.git("remote", "add", "origin", "https://example.invalid/fixture/repository.git")
        head = retirement._git("-C", str(self.target), "rev-parse", "HEAD")
        return [{"number": 1, "head": {"ref": "unrelated", "sha": head}}]

    def unowned_fixture(self):
        """A never-owned enrolled tree whose HEAD is published to a remote."""
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.git("worktree", "add", "--detach", str(self.target), "HEAD")
        return GenerationEnrollment(self.store).resolve(self.target, create=True)

    def reclaim(self):
        return reclaim_unowned(self.store, self.cleanup_config(), self.output, self.target)

    def admission_state(self, generation):
        with self.store.connection() as connection:
            row = connection.execute(
                "SELECT state FROM generation_admissions WHERE generation_id=?",
                (generation,),
            ).fetchone()
        return row["state"] if row else None

    def finished(self, state="MERGED", prs=False):
        """Patch the registry's PR lookup: one PR in ``state``, or ``prs`` verbatim.

        ``prs=None`` stands for an unreadable lookup.
        """
        lookup = [{"number": 7, "state": state, "headRefOid": "0" * 40}] if prs is False else prs
        return patch.object(finished_pull_requests, "registry_prs", return_value=lookup)

    def finished_pass(self, **lookup):
        with self.finished(**lookup):
            return cleanup_pass(self.store, self.cleanup_config(), self.output)

    def never_bound_fixture(self, name, *, age=never_bound.NEVER_BOUND_GRACE_SECONDS + 60,
                            in_base=True):
        """A never-bound tree on its own branch, enrolled ``age`` seconds ago (GH#42309)."""
        base = self.root / "worktrees"
        base.mkdir(exist_ok=True)
        os.environ["AIDEVOPS_WORKTREE_BASE_DIR"] = str(base)  # setUp restores the environment.
        self.target = (base if in_base else self.root) / name
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.git("worktree", "add", "-q", "-b", f"branch-{name}", str(self.target), "HEAD")
        generation = GenerationEnrollment(self.store).resolve(self.target, create=True)
        with self.store.connection(write=True) as connection:
            connection.execute(
                "UPDATE events SET recorded_at=strftime('%Y-%m-%dT%H:%M:%fZ','now',?) "
                "WHERE event_id=?",
                (f"-{int(age)} seconds", str(uuid5(UUID(generation), "enroll"))))
        return generation

    def authorizations(self):
        with self.store.connection() as connection:
            return connection.execute(
                "SELECT COUNT(*) FROM events WHERE json_extract(payload,'$.type')=?",
                (UNOWNED_AUTHORIZED,)).fetchone()[0]


class RetirementContract(RetirementFixtures):

    def test_retirement_restores_git_data_but_not_ignored_files(self):
        self.create()
        self.output.chmod(0o755)
        self.generation = GenerationEnrollment(self.store).inspect(self.target)
        entry = Path(__file__).resolve().parents[1] / "worker-registry.py"
        completed = subprocess.run(  # nosec B603 # real CLI, disposable fixture
            [sys.executable, "-E", "-s", "-B", str(entry), "--state-dir",
             str(self.store.directory), "retire-worktree", "--path", str(self.target),
             "--generation-id", self.generation, "--repo", "fixture/repository",
             "--base-branch", "main", "--output-root", str(self.output)],
            capture_output=True, check=True, timeout=120,
        )
        result = json.loads(completed.stdout)
        self.assertEqual(result["status"], "retired")
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o755)
        self.assertFalse(self.target.exists())
        self.assertNotIn(
            f"worktree {self.target}\n", self.git("worktree", "list", "--porcelain"),
        )
        files = self.wip_files(result)
        self.assertEqual(files["work.txt"], "unfinished result")
        self.assertNotIn("cache.ignored", files)
        self.assertEqual(len(self.wip_refs()), 1)
        self.target.mkdir()
        (self.target / "replacement").write_text("keep")
        self.assertEqual(self.retire(), result)
        self.assertEqual((self.target / "replacement").read_text(), "keep")

    def test_codex_config_retirement_preserves_work_without_restoring_config(self):
        """Runtime-local config never restores; the WIP ref keeps the work (GH#42502)."""
        self.create()
        config = self.codex_config()
        result = self.retire()
        self.assertEqual(result["status"], "retired")
        self.assertFalse(self.target.exists())
        self.assertFalse(config.exists())
        self.assertNotIn(f"worktree {self.target}\n", self.git("worktree", "list", "--porcelain"))
        files = self.wip_files(result)
        self.assertEqual(files["work.txt"], "unfinished result")
        self.assertNotIn("config.worktree", files)

    def test_codex_config_does_not_authorize_unowned_retirement(self):
        """Runtime config must not bypass the existing ownership requirement."""
        self.git("worktree", "add", "--detach", str(self.target))
        GenerationEnrollment(self.store).resolve(self.target, create=True)
        config = self.codex_config()
        content = config.read_bytes()
        self.assertEqual(self.retire()["status"], "coverage-gap")
        self.assertTrue(self.target.is_dir())
        self.assertEqual(config.read_bytes(), content)
        self.assertEqual(list(self.output.iterdir()), [])

    def test_codex_config_preservation_failure_keeps_source(self):
        """Mixed runtime and unknown keys fail closed before source removal."""
        self.create()
        config = self.codex_config()
        content = config.read_bytes() + b'[fixture]\n\tprivate = keep\n'
        config.write_bytes(content)
        with self.assertRaises(subprocess.CalledProcessError) as caught:
            self.retire()
        self.assertIn("git_admin:requires_preservation:config.worktree", str(caught.exception.stderr))
        self.assertTrue(self.target.is_dir())
        self.assertEqual(config.read_bytes(), content)
        self.assertEqual((self.target / "work.txt").read_text(), "unfinished result")

    def test_codex_config_drift_before_relocation_keeps_source(self):
        """Changed config invalidates preservation proof at the retirement boundary."""
        self.create()
        config = self.codex_config()
        original = config.read_bytes()
        changed = original.replace(b'environment', b'other')
        finish = retirement._finish

        def changed_source(*arguments):
            """Inject a config write after capture and before relocation."""
            config.write_bytes(changed)
            return finish(*arguments)

        with patch.object(retirement, "_finish", side_effect=changed_source):
            with self.assertRaisesRegex(StoreConflict, "source-changed-before-relocation"):
                self.retire()
        self.assertTrue(self.target.is_dir())
        self.assertEqual(config.read_bytes(), changed)
        self.assertEqual((self.target / "work.txt").read_text(), "unfinished result")
        self.assertEqual(len(self.wip_refs()), 1)

    def test_codex_archive_identity_retirement_preserves_work_without_restoring_config(self):
        """Codex archive identity retires through the WIP ref without an unpinned archive (GH#43525, GH#42502)."""
        self.create()
        config = self.codex_archive_config()
        result = self.retire()
        self.assertEqual(result["status"], "retired")
        self.assertFalse(self.target.exists())
        self.assertFalse(config.exists())
        self.assertNotIn(f"worktree {self.target}\n", self.git("worktree", "list", "--porcelain"))
        files = self.wip_files(result)
        self.assertEqual(files["work.txt"], "unfinished result")
        self.assertNotIn("codex-archive.config", files)
        self.assertEqual(list(self.output.iterdir()), [])

    def test_codex_archive_identity_does_not_authorize_unowned_retirement(self):
        """Codex archive identity must not bypass the existing ownership requirement."""
        self.git("worktree", "add", "--detach", str(self.target))
        GenerationEnrollment(self.store).resolve(self.target, create=True)
        config = self.codex_archive_config()
        content = config.read_bytes()
        self.assertEqual(self.retire()["status"], "coverage-gap")
        self.assertTrue(self.target.is_dir())
        self.assertEqual(config.read_bytes(), content)
        self.assertEqual(list(self.output.iterdir()), [])

    def test_codex_archive_identity_preservation_failure_keeps_source(self):
        """Mixed or unknown keys in codex-archive.config fail closed before source removal."""
        self.create()
        config = self.codex_archive_config()
        content = config.read_bytes() + b"[fixture]\n\tprivate = keep\n"
        config.write_bytes(content)
        with self.assertRaises(subprocess.CalledProcessError) as caught:
            self.retire()
        self.assertIn("git_admin:requires_preservation:codex-archive.config", str(caught.exception.stderr))
        self.assertTrue(self.target.is_dir())
        self.assertEqual(config.read_bytes(), content)
        self.assertEqual((self.target / "work.txt").read_text(), "unfinished result")

    def test_codex_archive_identity_drift_before_relocation_keeps_source(self):
        """Changed codex-archive.config invalidates preservation proof at the retirement boundary."""
        self.create()
        config = self.codex_archive_config()
        original = config.read_bytes()
        changed = original.replace(b"fixture-identity", b"other-identity")
        finish = retirement._finish

        def changed_source(*arguments):
            """Inject a config write after capture and before relocation."""
            config.write_bytes(changed)
            return finish(*arguments)

        with patch.object(retirement, "_finish", side_effect=changed_source):
            with self.assertRaisesRegex(StoreConflict, "source-changed-before-relocation"):
                self.retire()
        self.assertTrue(self.target.is_dir())
        self.assertEqual(config.read_bytes(), changed)
        self.assertEqual((self.target / "work.txt").read_text(), "unfinished result")
        self.assertEqual(len(self.wip_refs()), 1)

    def test_resume_after_move_preserves_public_replacement(self):
        self.create()
        self.interrupt_after_move()
        self.target.mkdir()
        (self.target / "replacement").write_text("keep")
        self.assertEqual(self.retire()["status"], "retired")
        self.assertEqual((self.target / "replacement").read_text(), "keep")

    def test_nested_retirement_uses_base_even_after_interruption(self):
        self.create_nested()
        plan = self.interrupt_after_rename()
        entry = trash.trash_root(self.base) / f"nested.{self.generation}"
        self.assertEqual(plan["trash_target"], str(entry))
        self.assertTrue(pending_retirement(entry).exists())
        self.assertEqual(self.retire()["trash_entry"], str(entry))
        self.assertFalse(trash.trash_root(self.outer).exists())

    def test_legacy_nested_plan_before_rename_redirects_and_resumes(self):
        old = self.legacy_nested_plan()
        with patch.object(retirement, "_release_admission", side_effect=OSError("crash")):
            with self.assertRaisesRegex(OSError, "crash"):
                self.retire()
        entry = trash.trash_root(self.base) / old.name
        self.assertTrue(pending_retirement(entry).exists())
        self.assertEqual(self.retire()["trash_entry"], str(entry))
        self.assertFalse(old.parent.exists())
        self.assertFalse(pending_retirement(entry).exists())

    def test_legacy_nested_rename_resumes_then_recovers_without_deletion(self):
        old = self.legacy_nested_plan()
        old.parent.mkdir(mode=0o700)
        pending_retirement(old).touch()
        self.target.rename(old)
        with self.assertRaisesRegex(ValueError, "guarded"):
            recover_nested(self.base, old, self.output)
        self.assertEqual(self.retire()["trash_entry"], str(old))
        self.assertFalse(pending_retirement(old).exists())
        cli = Path(__file__).resolve().parents[1] / "worktree-trash-reap.py"
        result = subprocess.run(  # nosec B603 -- real CLI with disposable paths.
            [sys.executable, "-E", "-s", "-B", str(cli), "--base-dir", str(self.base),
             "--recover-nested", str(old), "--recovery-dir", str(self.output)],
            capture_output=True, check=True, timeout=30)
        saved = Path(json.loads(result.stdout)["saved"])
        self.assertTrue(saved.is_relative_to(self.output))
        self.assertFalse(old.exists())
        self.assertEqual((saved / "work.txt").read_text(), "unfinished result")
        self.assertEqual(self.git("-C", str(self.outer), "status", "--porcelain"), "")

    def test_recovery_refuses_active_tracked_and_symlinked_entries(self):
        self.create_nested()
        entry = trash.trash_root(self.outer) / "nested.0123456789ab"
        entry.parent.mkdir(mode=0o700)
        entry.symlink_to(self.target, target_is_directory=True)
        with self.assertRaises(ValueError):
            recover_nested(self.base, entry, self.output)
        entry.unlink()
        self.target.rename(entry)
        with self.assertRaisesRegex(ValueError, "not-stale"):
            recover_nested(self.base, entry, self.output)
        # A file inside the target entry, staged and then only in HEAD.
        inside = f".reclaim-trash/{entry.name}/work.txt"
        blob = self.git("-C", str(self.outer), "hash-object", "-w", str(entry / "work.txt"))
        self.git("-C", str(self.outer), "update-index", "--add",
                 "--cacheinfo", f"100644,{blob},{inside}")
        with self.assertRaisesRegex(ValueError, "tracked-nested-trash"):
            recover_nested(self.base, entry, self.output)
        self.commit_outer("track nested entry")
        self.git("-C", str(self.outer), "rm", "-q", "--cached", inside)
        with self.assertRaisesRegex(ValueError, "tracked-nested-trash"):
            recover_nested(self.base, entry, self.output)
        self.assertTrue(entry.exists())
        self.assertEqual(list(self.output.iterdir()), [])

    def test_recovery_refuses_case_variant_descendant(self):
        self.check_tracked_recovery_refusal("100644", ".Reclaim-Trash/Nested.abcdef012345/work.txt")

    def test_recovery_refuses_file_root(self):
        self.check_tracked_recovery_refusal("100644", ".reclaim-trash")

    def test_recovery_refuses_symlink_root(self):
        self.check_tracked_recovery_refusal("120000", ".reclaim-trash")

    def test_recovery_refuses_gitlink_root(self):
        self.check_tracked_recovery_refusal("160000", ".reclaim-trash")

    def test_recovery_allows_untracked_entry_beside_tracked_sibling(self):
        """GH#43534: only the target entry's own tracked paths refuse recovery."""
        self.create_nested()
        self.git("worktree", "remove", "--force", str(self.target))
        root = trash.trash_root(self.outer)
        root.mkdir(mode=0o700)
        sibling = ".reclaim-trash/sibling.0123456789ab/file.txt"
        (self.outer / sibling).parent.mkdir()
        (self.outer / sibling).write_text("keep")
        self.git("-C", str(self.outer), "add", sibling)
        staged = self.stale_nested("nested.abcdef012345")
        saved = recover_nested(self.base, staged, self.output)
        self.assertFalse(staged.exists())
        self.assertEqual((saved / "work.txt").read_text(), "unfinished result")
        self.assertEqual(self.git("-C", str(self.outer), "status", "--porcelain"),
                         f"A  {sibling}")
        # Committed sibling, a git-checkout 0755 root and a glob-like name
        # that would match the sibling unless pathspecs are literal.
        self.commit_outer("legacy tracked trash")
        root.chmod(0o755)
        glob = self.stale_nested("*.0123456789ab")
        saved = recover_nested(self.base, glob, self.output)
        self.assertEqual(saved.name, glob.name)
        self.assertEqual((self.outer / sibling).read_text(), "keep")
        self.assertEqual(self.git("-C", str(self.outer), "status", "--porcelain"), "")
        # Group-writable sources and a non-private destination still refuse.
        refused = self.stale_nested("refused.abcdef012345")
        root.chmod(0o775)
        with self.assertRaisesRegex(ValueError, "private-same-device"):
            recover_nested(self.base, refused, self.output)
        root.chmod(0o755)
        self.output.chmod(0o750)
        with self.assertRaisesRegex(ValueError, "private-same-device"):
            recover_nested(self.base, refused, self.output)
        self.output.chmod(0o700)
        self.assertTrue(refused.exists())
        self.assertEqual(len(list(self.output.iterdir())), 2)

    def test_recovery_refuses_tracked_glob_named_entry(self):
        """A literal probe still finds a tracked entry whose name has glob magic."""
        self.create_nested()
        trash.trash_root(self.outer).mkdir(mode=0o700)
        entry = self.stale_nested("[n]ested.abcdef012345")
        inside = f".reclaim-trash/{entry.name}/work.txt"
        blob = self.git("-C", str(self.outer), "hash-object", "-w", str(entry / "work.txt"))
        self.git("-C", str(self.outer), "update-index", "--add",
                 "--cacheinfo", f"100644,{blob},{inside}")
        with self.assertRaisesRegex(ValueError, "tracked-nested-trash"):
            recover_nested(self.base, entry, self.output)
        self.assertTrue(entry.exists())
        self.assertEqual(list(self.output.iterdir()), [])

    def test_retirement_renames_into_generation_named_trash_entry(self):
        """GH#42504: one rename is the commit point; the reaper deletes later."""
        self.create()
        result = self.retire()
        entry = self.root / ".reclaim-trash" / f"{self.target.name}.{self.generation}"
        self.assertEqual((result["removal_mode"], result["trash_entry"]),
                         ("trash-rename", str(entry)), result)
        self.assertNotIn("worktree_prune_pending", result)
        self.assertFalse(self.target.exists())
        self.assertEqual((entry / "work.txt").read_text(), "unfinished result")
        self.assertLess(time.time() - entry.stat().st_mtime, 3600)
        listing = self.git("worktree", "list", "--porcelain")
        self.assertNotIn(str(self.target), listing)
        self.assertNotIn(".reclaim-trash", listing)
        self.assertFalse(self.admitted())
        self.assertEqual(list(self.root.glob(".lifecycle-retire-*")), [])

    def test_killed_pass_after_rename_completes_on_next_run(self):
        """GH#42504: a crash between rename and journal finishes from the trash entry."""
        self.create()
        plan = self.interrupt_after_rename()
        self.target.mkdir()
        (self.target / "replacement").write_text("keep")
        result = self.retire()
        self.assertEqual((result["status"], result["trash_entry"]),
                         ("retired", plan["trash_target"]), result)
        self.assertFalse(self.admitted())
        self.assertEqual((self.target / "replacement").read_text(), "keep")
        self.assertTrue(Path(plan["trash_target"]).is_dir())
        self.assertEqual(self.retire(), result)

    def test_changed_trash_entry_is_never_journaled_as_retired(self):
        self.create()
        plan = self.interrupt_after_rename()
        entry = Path(plan["trash_target"])
        entry.rename(entry.with_name("moved-aside"))
        entry.mkdir()
        with self.assertRaisesRegex(StoreConflict, "retirement-trash-entry-changed"):
            self.retire()
        self.assertTrue(self.admitted())

    def test_reaper_keeps_unfinished_retirement_even_without_grace(self):
        self.create()
        plan = self.interrupt_after_rename()
        entry = Path(plan["trash_target"])
        self.assertTrue(pending_retirement(entry).exists())
        report = reap(self.root, grace_seconds=0)
        self.assertEqual((report["reaped"], report["deferred_retirement"]), (0, 1))
        self.assertTrue(entry.exists())
        self.assertEqual(self.retire()["status"], "retired")
        self.assertFalse(pending_retirement(entry).exists())
        self.assertEqual(reap(self.root, grace_seconds=0)["reaped"], 1)

    def test_retired_replay_removes_guard_left_after_durable_release(self):
        self.create()
        with patch.object(retirement, "unguard_retirement",
                          side_effect=OSError("fixture guard cleanup interruption")):
            with self.assertRaisesRegex(OSError, "fixture guard cleanup"):
                self.retire()
        entry = Path(self.planned()["trash_target"])
        self.assertFalse(self.admitted())
        self.assertEqual(reap(self.root, grace_seconds=0)["deferred_retirement"], 1)
        self.assertEqual(self.retire()["status"], "retired")
        self.assertFalse(pending_retirement(entry).exists())
        self.assertEqual(reap(self.root, grace_seconds=0)["reaped"], 1)

    def test_lock_taken_after_source_check_reverts_trash_rename(self):
        self.create()
        unchanged = retirement._require_source_unchanged

        def lock_after_check(*arguments):
            unchanged(*arguments)
            self.git("worktree", "lock", str(self.target))

        with patch.object(retirement, "_require_source_unchanged",
                          side_effect=lock_after_check):
            with self.assertRaisesRegex(ValueError, "git-worktree-locked"):
                self.retire()
        self.assertTrue(self.target.is_dir())
        self.assertTrue(self.admitted())
        self.assertIsNone(retirement._event(
            self.store, retirement._event_id(self.generation, "retired")))
        self.git("worktree", "unlock", str(self.target))
        self.assertEqual(self.retire()["status"], "retired")

    def test_failed_rename_keeps_tree_and_never_deletes(self):
        """A refused rename (EXDEV, occupied target) leaves the tree and the admission."""
        self.create()
        with patch.object(retirement, "move_to_trash", return_value=None):
            with self.assertRaisesRegex(StoreConflict, "trash-rename-failed"):
                self.retire()
        self.assertEqual((self.target / "work.txt").read_text(), "unfinished result")
        self.assertTrue(self.admitted())
        self.assertEqual(self.retire()["status"], "retired")

    def test_failed_prune_still_retires_and_reports_pending(self):
        self.create()
        native = retirement._git

        def refuse_prune(*arguments):
            if "prune" in arguments:
                raise subprocess.CalledProcessError(1, ["git", "worktree", "prune"])
            return native(*arguments)

        with patch.object(retirement, "_git", side_effect=refuse_prune):
            result = self.retire()
            self.assertTrue(self.retire()["worktree_prune_pending"])
        self.assertEqual((result["status"], result["worktree_prune_pending"]),
                         ("retired", True), result)
        self.assertFalse(self.admitted())
        self.assertNotIn("worktree_prune_pending", self.retire())

    def test_process_cwd_in_registry_ended_tree_does_not_block_retirement(self):
        """GH#41439: unregistered process cwd is not an owner on the registry path."""
        self.create()
        previous = Path.cwd()
        try:
            os.chdir(self.target)
            self.assertEqual(self.retire()["status"], "retired")
        finally:
            os.chdir(previous)

    def test_git_lock_blocks_retirement_until_unlocked(self):
        """GH#41931 / GH#42082: an operator lock holds without closing admission."""
        self.create()
        self.git("worktree", "lock", str(self.target))
        with self.assertRaises(ValueError) as caught:
            self.retire()
        self.assertEqual(str(caught.exception), "git-worktree-locked")
        self.assertEqual(refusal_code(caught.exception, "cleanup-worktree"),
                         "git-worktree-locked")
        self.assertEqual((self.target / "work.txt").read_text(), "unfinished result")
        with self.store.connection() as connection:
            row = connection.execute(
                "SELECT state FROM generation_admissions WHERE generation_id=?",
                (self.generation,),
            ).fetchone()
        self.assertEqual(row["state"], "open")
        self.git("worktree", "unlock", str(self.target))
        self.assertEqual(self.retire()["status"], "retired")

    def test_stale_index_lock_is_recovered_and_retired_in_one_pass(self):
        """Acceptance: a stale zero-byte index lock retires in one pass."""
        self.create()
        admin = _git_directory(self.target)
        (admin / "index.lock").write_bytes(b"")
        self.backdate_git_state(admin / "index.lock")
        self.assertEqual(self.retire()["status"], "retired")
        self.assertFalse(self.target.exists())
        self.assertFalse((admin / "index.lock").exists())

    def test_index_lock_holds_unless_stale_and_empty(self):
        """Acceptance: a fresh or non-empty index lock still holds."""
        self.create()
        admin = _git_directory(self.target)
        lock = admin / "index.lock"
        for name, content, stale in (("fresh", b"", False),
                                     ("non-empty", b"index bytes", True)):
            with self.subTest(lock=name):
                lock.write_bytes(content)
                if stale:
                    self.backdate_git_state(lock)
                with self.assertRaises(ValueError) as caught:
                    self.retire()
                self.assertEqual(str(caught.exception), "git_admin:index_locked")
                self.assertTrue(lock.exists())
        self.assertEqual((self.target / "work.txt").read_text(), "unfinished result")

    def test_stale_interrupted_worktree_add_lock_is_recovered(self):
        """Acceptance: `locked` naming initializing retires like a stale lock."""
        self.create()
        locked = _git_directory(self.target) / "locked"
        locked.write_bytes(b"initializing\n")
        self.backdate_git_state(locked)
        self.assertEqual(self.retire()["status"], "retired")
        self.assertFalse(self.target.exists())

    def test_fresh_interrupted_worktree_add_lock_still_holds(self):
        """Acceptance: a fresh initializing lock is not forced."""
        self.create()
        locked = _git_directory(self.target) / "locked"
        locked.write_bytes(b"initializing\n")
        with self.assertRaises(ValueError) as caught:
            self.retire()
        self.assertEqual(str(caught.exception), "git-worktree-locked")
        self.assertTrue(locked.exists())
        self.assertEqual((self.target / "work.txt").read_text(), "unfinished result")

    def test_abandoned_rebase_is_held_with_named_reason(self):
        """Acceptance: an abandoned rebase is a reported hold, not a failure."""
        self.create()
        (_git_directory(self.target) / "rebase-merge").mkdir()
        report = cleanup_pass(self.store, self.cleanup_config(), self.output)
        self.assertEqual((report["retired"], report["held"], report["failed"]),
                         (0, 1, 0), report)
        result = report["results"][0]
        self.assertEqual(result["status"], "held")
        self.assertEqual(result["reason"], "git_admin:unfinished_operation")
        self.assertTrue(self.target.exists())

    def test_oversized_untracked_snapshot_is_held_without_retirement(self):
        self.create()
        config = self.cleanup_config()
        with patch.dict(os.environ, {"AIDEVOPS_WORKTREE_ARCHIVE_MAX_UNTRACKED_BYTES": "1"}):
            report = cleanup_pass(self.store, config, self.output)
            retry = cleanup_pass(self.store, config, self.output)
        self.assertEqual((report["held"], report["failed"], report["retired"]), (1, 0, 0), report)
        self.assertEqual(report["results"][0]["reason"], "untracked-payload-limit")
        self.assertEqual((retry["hold_deferred"], retry["examined"]), (1, 0), retry)
        self.assertEqual((self.target / "work.txt").read_text(), "unfinished result")
        self.assertEqual(self.wip_refs(), [])

    def test_missing_gitignore_node_modules_explosion_has_distinct_reason(self):
        """GH#43350: a build-dir explosion without .gitignore names its cause."""
        self.create()
        modules = self.target / "node_modules" / "pkg"
        modules.mkdir(parents=True)
        for index in range(5):
            (modules / f"f{index}.js").write_text("x")
        config = self.cleanup_config()
        with patch.dict(os.environ, {"AIDEVOPS_WORKTREE_ARCHIVE_MAX_UNTRACKED_FILES": "3"}):
            report = cleanup_pass(self.store, config, self.output)
        self.assertEqual((report["held"], report["retired"]), (1, 0), report)
        self.assertEqual(report["results"][0]["reason"], "untracked-payload-limit:missing-gitignore")
        self.assertTrue((modules / "f0.js").exists())

    def test_same_second_same_size_edit_survives_wip_capture(self):
        self.create()
        tracked = self.target / "tracked.txt"
        index = _git_directory(self.target) / "index"
        # Model a whole-second filesystem without racing a wall-clock tick.
        second = int(time.time()) - 2
        self.git("config", "core.trustctime", "false")
        tracked.write_text("v1")
        os.utime(tracked, (second, second))
        retirement._git("-C", str(self.target), "add", "tracked.txt")
        os.utime(index, (second, second))
        tracked.write_text("v2")
        os.utime(tracked, (second, second))
        self.assertEqual(int(tracked.stat().st_mtime), int(index.stat().st_mtime))
        result = self.retire()
        self.assertEqual(self.wip_files(result)["tracked.txt"], "v2")
        self.assertEqual(self.git("show", f"{result['wip_sha']}^2:tracked.txt"), "v1")

    def test_snapshot_recovery_hold_is_a_held_refusal(self):
        """GH#42613: aidevops-recovery-hold reports a named class, not unknown_entry."""
        command = [sys.executable, "-E", "-s", "-B",
                   str(self.root / "worktree_archive_snapshot.py"),
                   "--git-only", str(self.target)]
        refused = subprocess.CalledProcessError(
            1, command,
            stderr=b"archive-snapshot: git_admin:recovery_hold:aidevops-recovery-hold\n",
        )
        details = cleanup_failure.failure_details(refused)
        self.assertEqual(details["reason"], "git_admin:recovery_hold")
        self.assertTrue(cleanup_failure.abandoned_state(details))

    def test_snapshot_index_refusals_are_held_not_failed(self):
        command = [sys.executable, "-E", "-s", "-B",
                   str(self.root / "worktree_archive_snapshot.py"),
                   "--git-only", str(self.target)]
        for code in ("skip_worktree_present", "staged_skip_worktree", "missing_index"):
            with self.subTest(code=code):
                reason = f"git_admin:{code}"
                error = subprocess.CalledProcessError(
                    1, command, stderr=f"archive-snapshot: {reason}\n".encode(),
                )
                result = cleanup_failure.failure_result("generation", cleanup_failure.failure_details(error))
                self.assertEqual(result["reason"], reason)
                self.assertEqual(result["status"], "held")
                self.assertEqual(result["_counter"], "held")

    def test_snapshot_refusal_reports_only_the_admin_class(self):
        """GH#41931: snapshot failures name the class, never argv or free text."""
        command = [sys.executable, "-E", "-s", "-B",
                   str(self.root / "worktree_archive_snapshot.py"),
                   "--git-only", str(self.target)]
        refused = subprocess.CalledProcessError(
            1, command, stderr=b"archive-snapshot: git_admin:index_locked:index.lock\n",
        )
        details = cleanup_failure.failure_details(refused)
        self.assertEqual(details["reason"], "git_admin:index_locked")
        self.assertEqual(details["operation"], "archive-snapshot")
        self.assertNotIn(str(self.target), json.dumps(details))
        leaked = subprocess.CalledProcessError(
            1, command,
            stderr=b"archive-snapshot: unmerged index cannot be represented by two patches\n",
        )
        self.assertEqual(cleanup_failure.failure_details(leaked)["reason"],
                         "CalledProcessError")

    def test_unlocked_substring_is_not_a_worktree_lock(self):
        error = subprocess.CalledProcessError(
            1, ["git", "worktree", "remove"],
            stderr=b"fatal: path /tmp/unlocked is unavailable\n",
        )
        self.assertIsNone(refusal_code(error, "cleanup-worktree"))
        locked = subprocess.CalledProcessError(
            1, ["git", "worktree", "remove"],
            stderr=b"archive-snapshot: git_admin:unknown_entry:locked\n",
        )
        self.assertEqual(refusal_code(locked, "cleanup-worktree"), "worktree-locked")

    def test_creation_names_disk_quota_only_from_strerror(self):
        # GH#37922: only EDQUOT/ENOSPC text proves exhaustion; paths never leak.
        def add_failure(stderr):
            return subprocess.CalledProcessError(128, ["git", "worktree", "add"], stderr=stderr)

        quota = add_failure(b"error: unable to write file worktree/locked/x: Disk quota exceeded\n")
        full = add_failure(b"fatal: unable to write new index file: No space left on device\n")
        generic = add_failure(b"error: unable to write file worktree/x\n")
        self.assertEqual(refusal_code(quota, "create-worktree"), "disk-quota-exceeded")
        self.assertEqual(refusal_code(full, "create-worktree"), "disk-full")
        self.assertEqual(refusal_code(generic, "create-worktree"), "git-worktree-add-failed")
        self.assertIsNone(refusal_code(quota, "cleanup-worktree"))

    def test_late_write_before_relocation_preserves_source(self):
        self.create()
        finish = retirement._finish

        def changed_source(*arguments):
            (self.target / "late.txt").write_text("unarchived")
            return finish(*arguments)

        with patch.object(retirement, "_finish", side_effect=changed_source):
            with self.assertRaisesRegex(
                StoreConflict, "source-changed-before-relocation",
            ):
                self.retire()
        self.assertEqual((self.target / "late.txt").read_text(), "unarchived")
        self.assertIn(
            f"worktree {self.target}\n", self.git("worktree", "list", "--porcelain"),
        )
        self.assertEqual(len(self.wip_refs()), 1)

    def test_late_write_after_move_preserves_private_source(self):
        self.create()
        native = retirement._git
        removed = []

        def changed_private(*arguments):
            if "remove" in arguments:
                removed.append(arguments)
            result = native(*arguments)
            if "move" in arguments:
                (Path(arguments[-1]) / "late.txt").write_text("unarchived")
            return result

        with self.container_plans(), patch.object(retirement, "_git", side_effect=changed_private):
            with self.assertRaisesRegex(StoreConflict, "private-worktree-changed"):
                self.retire()
        private = next(self.root.glob(".lifecycle-retire-*/tree"))
        self.assertEqual((private / "late.txt").read_text(), "unarchived")
        self.assertEqual(removed, [])
        self.assertEqual(len(self.wip_refs()), 1)

    def test_late_lock_blocks_private_native_removal(self):
        self.create()
        # Git-ref preservation is fast: the resume's deletion-only check must not
        # see fixture writes from inside the backdated boundary as late changes.
        age_past_clock_slack()
        native = retirement._git
        removed = []

        def locked_private(*arguments):
            if "remove" in arguments:
                removed.append(arguments)
                # Acquire the lock after final validation, just before native Git.
                native("-C", str(self.repo), "worktree", "lock", arguments[-1])
            return native(*arguments)

        with self.container_plans(), patch.object(retirement, "_git", side_effect=locked_private):
            with self.assertRaises(subprocess.CalledProcessError) as caught:
                self.retire()
        self.assertEqual(refusal_code(caught.exception, "cleanup-worktree"), "worktree-locked")
        private = next(self.root.glob(".lifecycle-retire-*/tree"))
        self.assertEqual((private / "work.txt").read_text(), "unfinished result")
        self.assertEqual(len(removed), 1)
        self.assertEqual(removed[0][-1], str(private))
        self.assertEqual(removed[0].count("--force"), 1)
        self.assertEqual(len(self.wip_refs()), 1)
        self.git("worktree", "unlock", str(private))
        self.assertEqual(self.retire()["status"], "retired")

    def test_compaction_removes_only_free_terminal_retirement_locks(self):
        generation = str(uuid4())
        retirement._record(self.store, generation, "retired", {
            "type": "worktree-retired", "generation_id": generation})
        terminal = self.store.directory / f"retirement-{generation}.lock"
        terminal.write_bytes(b"")
        terminal.chmod(0o600)
        unknown = self.store.directory / f"retirement-{uuid4()}.lock"
        self.assertTrue(terminal.exists())
        unknown.write_bytes(b"")
        unknown.chmod(0o600)
        self.assertFalse(
            "retirement_locks_removed" in self.store.compact(apply=False))
        held = os.open(terminal, os.O_RDWR)
        try:
            import fcntl
            fcntl.flock(held, fcntl.LOCK_EX)
            result = self.store.compact(apply=True)
            self.assertEqual(result["retirement_locks_refused"], 1)
            self.assertTrue(terminal.exists())
        finally:
            os.close(held)
        result = self.store.compact(apply=True)
        self.assertEqual(result["retirement_locks_removed"], 1)
        self.assertFalse(terminal.exists())
        self.assertTrue(unknown.exists())

    def test_live_creator_keeps_admission_open(self):
        create_worktree(
            self.store, WorktreeSpec(self.repo, self.target, "HEAD", ("--detach",)),
            os.getpid(), "live-creator",
        )
        result = self.retire()
        self.assertNotEqual(result["status"], "retired")
        self.assertEqual(result["admission"], "open")
        self.assertTrue(self.target.exists())
        self.assertEqual(list(self.output.iterdir()), [])

    def test_existing_enrollment_does_not_authorize_removal(self):
        self.git("worktree", "add", "--detach", str(self.target))
        GenerationEnrollment(self.store).resolve(self.target, create=True)
        self.assertEqual(self.retire()["status"], "coverage-gap")
        self.assertTrue(self.target.exists())

    def _add_fixture_submodule(self):
        sub_remote = self.root / "sub-remote.git"
        sub_remote.mkdir()
        retirement._git("init", "--bare", "-q", "--initial-branch=main", str(sub_remote))
        sub_seed = self.root / "sub-seed"
        sub_seed.mkdir()
        retirement._git("init", "-q", "--initial-branch=main", str(sub_seed))
        (sub_seed / "lib.txt").write_text("v1\n")
        retirement._git("-C", str(sub_seed), "add", "lib.txt")
        retirement._git("-C", str(sub_seed), "-c", "user.name=Fixture",
                        "-c", "user.email=fixture@example.invalid",
                        "commit", "-qm", "sub v1")
        retirement._git("-C", str(sub_seed), "remote", "add", "origin", str(sub_remote))
        retirement._git("-C", str(sub_seed), "push", "-q", "-u", "origin", "main")
        sha1 = retirement._git("-C", str(sub_seed), "rev-parse", "HEAD")
        self.git("-c", "protocol.file.allow=always", "submodule", "add", "-q",
                 str(sub_remote), "libs/sub")
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "-qm", "add submodule")
        return sha1

    def test_retires_uninitialized_and_clean_submodules_and_holds_dirty(self):
        """GH#43957: clean/uninitialized submodules retire; local submodule work holds by name."""
        sha1 = self._add_fixture_submodule()
        # 1. Uninitialized submodule retires cleanly and pins its 160000 gitlink in the WIP ref.
        self.create()
        result = self.retire()
        self.assertEqual(result["status"], "retired")
        self.assertFalse(self.target.exists())
        ls_tree = self.git("ls-tree", result["wip_sha"], "libs/sub")
        self.assertIn(f"160000 commit {sha1}\tlibs/sub", ls_tree)

        # 2. Initialized clean submodule at the recorded commit retires cleanly.
        self.target = self.root / "worktree-sub-clean"
        del self.generation
        self.create()
        retirement._git("-C", str(self.target), "-c", "protocol.file.allow=always",
                        "submodule", "update", "--init", "-q")
        result_clean = self.retire()
        self.assertEqual(result_clean["status"], "retired")
        self.assertFalse(self.target.exists())

        # 3. Submodule with local work refuses with a named `git_admin:submodule_*` hold.
        self.target = self.root / "worktree-sub-dirty"
        del self.generation
        self.create()
        retirement._git("-C", str(self.target), "-c", "protocol.file.allow=always",
                        "submodule", "update", "--init", "-q")
        (self.target / "libs/sub/lib.txt").write_text("local submodule change\n")
        with self.assertRaises(subprocess.CalledProcessError) as caught:
            self.retire()
        details = cleanup_failure.failure_details(caught.exception)
        self.assertEqual(details["reason"], "git_admin:submodule_dirty")
        row = cleanup_failure.failure_result(self.generation, details)
        self.assertEqual(row["status"], "held")
        self.assertTrue(self.target.exists())
