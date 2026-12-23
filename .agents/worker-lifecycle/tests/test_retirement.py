"""Exercise retirement only in disposable repositories, using the real backend."""

from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess  # nosec B404 # fixed creator program in disposable repositories
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
from uuid import UUID, uuid4, uuid5

from worker_lifecycle import (
    cleanup, cleanup_failure, finished_pull_requests, interrupted_removal, never_bound, never_owned, pull_requests,
    preservation, retirement, retirement_absence, trash,
)

from worker_lifecycle.admission import AdmissionClosed, AdmissionRegistry
from worker_lifecycle.cleanup import cleanup_pass, cleanup_worktree
from worker_lifecycle.never_owned import adopt_backlog, reclaim_unowned, retire_enrolled_only
from worker_lifecycle.owner_reconcile import reconcile_owner_runs
from worker_lifecycle.cleanup_plan import (
    _runs, enrolled_only_event_id, never_owned_authorized, prepare_cleanup,
)
from worker_lifecycle.creation import WorktreeSpec, create_worktree
from worker_lifecycle.enrollment import MARKER, GenerationEnrollment, _git_directory
from worker_lifecycle.hold_policy import HoldSchedule
from worker_lifecycle import unowned_evidence as unowned
from worker_lifecycle.unowned_evidence import (
    UNOWNED_AUTHORIZED, authorize as authorize_unowned, unowned_authorized, unowned_event_id,
)
from worker_lifecycle.recovery import prepare_retirement, recovery_evidence
from worker_lifecycle.refusal import refusal_code
from worker_lifecycle.retirement_proof import verify_retirement
from worker_lifecycle.retirement_proof_batch import verify_retirement_batch
from worker_lifecycle.retirement_trash import recover_nested
from worker_lifecycle.runtime import adapter_for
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


class RetirementContract(unittest.TestCase):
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

    def codex_config(self):
        """Install runtime-local configuration in the disposable worktree."""
        self.git("config", "extensions.worktreeConfig", "true")
        admin = retirement._git("-C", str(self.target), "rev-parse", "--absolute-git-dir")
        config = Path(admin) / "config.worktree"
        config.write_bytes(b'[codex]\n\tlocalEnvironmentConfigPath = /fixture/environment.toml\n')
        return config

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

    def codex_archive_config(self):
        """Install a Codex archive identity marker in the disposable worktree."""
        admin = retirement._git("-C", str(self.target), "rev-parse", "--absolute-git-dir")
        config = Path(admin) / "codex-archive.config"
        config.write_bytes(b"[codex]\n\tarchiveid = fixture-identity\n")
        return config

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

    def backdate_git_state(self, path, seconds=None):
        """Age a Git administration entry past the abandoned-state window."""
        stamp = time.time() - (seconds or 2 * preservation.STALE_GIT_STATE_SECONDS)
        os.utime(path, (stamp, stamp))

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

    def commit_default_ignore(self, rules):
        (self.repo / ".gitignore").write_text(rules)
        self.git("add", ".gitignore")
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "-qm", "default gitignore")

    def orphan_without_gitignore(self, rules):
        self.create()
        self.commit_default_ignore(rules)
        (self.target / ".gitignore").unlink()
        git = ("-C", str(self.target))
        retirement._git(*git, "switch", "--orphan", "data")
        tracked = self.target / "vendor/node_modules/tracked.js"
        tracked.parent.mkdir(parents=True)
        tracked.write_text("original")
        retirement._git(*git, "add", "vendor/node_modules/tracked.js")
        retirement._git(*git, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                        "commit", "-qm", "orphan data")
        tracked.write_text("edited")
        for directory in ("node_modules/pkg", "vendor/node_modules"):
            modules = self.target / directory
            modules.mkdir(parents=True, exist_ok=True)
            for index in range(3):
                (modules / f"f{index}.js").write_text("dependency")
        (self.target / ".env").write_text("local fixture")

    def test_missing_gitignore_retires_over_limit_without_ignored_files(self):
        self.orphan_without_gitignore("**/node_modules/\n.env\n*.ignored\n")
        with patch.dict(os.environ, {"AIDEVOPS_WORKTREE_ARCHIVE_MAX_UNTRACKED_FILES": "1"}):
            snapshot = preservation._snapshot(self.target)
            self.assertEqual(snapshot["default_gitignore_blob"], self.git("rev-parse", "main:.gitignore"))
            self.assertEqual(snapshot["untracked_files"], 1)
            self.assertEqual(preservation._snapshot(self.target), snapshot)
            report = cleanup_pass(self.store, self.cleanup_config(), self.output)
        self.assertEqual((report["held"], report["retired"], report["failed"]), (0, 1, 0), report)
        self.assertEqual(self.wip_files(report["results"][0]), {
            "work.txt": "unfinished result", "vendor/node_modules/tracked.js": "edited",
        })

    def test_missing_gitignore_excludes_secrets_under_limit_and_keeps_user_rules(self):
        self.orphan_without_gitignore("node_modules/\n.env\n*.ignored\n*.tmp\n!keep.tmp\n!user.local\n")
        excludes = self.root / "user ignore"
        excludes.write_text("user.local\n")
        self.git("config", "core.excludesFile", str(excludes))
        # A negation in either policy must not cancel the other's exclusion.
        (self.target / "vendor/.gitignore").write_text("!.env\n")
        (self.target / "vendor/.env").write_text("local fixture")
        for name in ("user.local", "skip.tmp", "keep.tmp", ":(glob)*"):
            (self.target / name).write_text("fixture")
        files = self.wip_files(self.retire())
        self.assertEqual(set(files), {"work.txt", "vendor/node_modules/tracked.js",
                                      "vendor/.gitignore", "keep.tmp", ":(glob)*"})

    def test_missing_gitignore_holds_when_default_does_not_ignore_dependencies(self):
        self.orphan_without_gitignore(".env\n")
        with patch.dict(os.environ, {"AIDEVOPS_WORKTREE_ARCHIVE_MAX_UNTRACKED_FILES": "3"}):
            report = cleanup_pass(self.store, self.cleanup_config(), self.output)
        self.assertEqual((report["held"], report["retired"]), (1, 0), report)
        self.assertEqual(report["results"][0]["reason"], "untracked-payload-limit:missing-gitignore")
        self.assertTrue((self.target / "node_modules/pkg/f0.js").exists())
        self.assertEqual(self.wip_refs(), [])

    def test_missing_gitignore_holds_when_remaining_bytes_exceed_limit(self):
        self.orphan_without_gitignore("node_modules/\n.env\n*.ignored\n")
        with patch.dict(os.environ, {"AIDEVOPS_WORKTREE_ARCHIVE_MAX_UNTRACKED_BYTES": "1"}):
            report = cleanup_pass(self.store, self.cleanup_config(), self.output)
        self.assertEqual((report["held"], report["retired"]), (1, 0), report)
        self.assertTrue((self.target / "work.txt").exists())
        self.assertEqual(self.wip_refs(), [])

    def test_own_gitignore_unchanged_and_missing_gitignore_binds_rule_changes(self):
        self.create()
        before = preservation._snapshot(self.target)
        self.commit_default_ignore("*.ignored\nwork.txt\n")
        self.assertEqual(preservation._snapshot(self.target), before)
        (self.target / ".gitignore").unlink()
        fallback = preservation._snapshot(self.target)
        self.assertEqual(fallback["untracked_files"], 0)
        self.commit_default_ignore("*.ignored\nwork.txt\n# changed policy\n")
        self.assertFalse(preservation.snapshot_matches(self.target, fallback))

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

    def enrolled_only(self, confirm):
        return retire_enrolled_only(
            self.store, self.cleanup_config(), self.output, self.target, confirm,
        )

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

    def test_reconcile_owner_runs_ends_dead_owner_and_keeps_live_owner(self):
        """GH#41374: only a vanished process ends a run row; a live owner stays."""
        self.create()
        generation = GenerationEnrollment(self.store).inspect(self.target)
        states = [row["state"] for row in _runs(self.store, generation)]
        self.assertNotIn("ended", states)
        self.assertEqual(reconcile_owner_runs(self.store, generation), 0)
        self.assertEqual(
            {row["state"] for row in _runs(self.store, generation)}, {"ended"})
        live = self.root / "live-worktree"
        create_worktree(
            self.store, WorktreeSpec(self.repo, live, "HEAD", ("--detach",)),
            os.getpid(), "live-owner",
        )
        live_generation = GenerationEnrollment(self.store).inspect(live)
        self.assertEqual(reconcile_owner_runs(self.store, live_generation), 1)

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

    def open_pr_fixture(self):
        self.create()
        self.git("remote", "add", "origin", "https://example.invalid/fixture/repository.git")
        head = retirement._git("-C", str(self.target), "rev-parse", "HEAD")
        return [{"number": 1, "head": {"ref": "unrelated", "sha": head}}]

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

    def finished(self, state="MERGED", prs=False):
        """Patch the registry's PR lookup: one PR in ``state``, or ``prs`` verbatim.

        ``prs=None`` stands for an unreadable lookup.
        """
        lookup = [{"number": 7, "state": state, "headRefOid": "0" * 40}] if prs is False else prs
        return patch.object(finished_pull_requests, "registry_prs", return_value=lookup)

    def finished_pass(self, **lookup):
        with self.finished(**lookup):
            return cleanup_pass(self.store, self.cleanup_config(), self.output)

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
