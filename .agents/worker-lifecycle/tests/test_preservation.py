"""Qualify WIP preservation mechanics, not legacy lifecycle or cleanup authority.

`preserve-wip` pins a Git-ref WIP commit (GH#42502); the archive payload
mechanics below remain the contract legacy receipts still verify against.
Requires the Git/Bash archive backend included in the portable registry validator.
Only disposable repositories are used.
"""

import errno
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess  # nosec B404 # fixed Git/archive operations in disposable repositories
import sys
import tarfile
import tempfile
import unittest

from worker_lifecycle.enrollment import GenerationEnrollment
from worker_lifecycle.storage import LifecycleRegistry


HELPER = Path(__file__).resolve().parents[2] / "scripts" / "worktree-archive-helper.sh"


class PreservationContract(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="preservation-contract-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.repo = self.root / "repo"
        self.work = self.root / "work"
        self.marker = self.root / "legacy-state-must-not-be-used"
        self.marker.write_text("not a lifecycle database")
        self.env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
        self.env.update(
            HOME=str(self.root), XDG_CONFIG_HOME=str(self.root / "config"),
            GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1", GIT_TERMINAL_PROMPT="0",
            GIT_AUTHOR_NAME="Fixture", GIT_COMMITTER_NAME="Fixture",
            GIT_AUTHOR_EMAIL="fixture@example.invalid", GIT_COMMITTER_EMAIL="fixture@example.invalid",
            AIDEVOPS_WORKTREE_RECOVERY_POLICY="git-only",
            AIDEVOPS_WORKTREE_BASE_DIR=str(self.root),
            AIDEVOPS_RECOVERY_TIMING_LOG=str(self.root / "timing.jsonl"),
            WORKTREE_REGISTRY_DB=str(self.marker), WORKTREE_REGISTRY_DIR=str(self.root / "unused-registry"),
            PYTHONDONTWRITEBYTECODE="1", LC_ALL="C",
        )
        self.command("git", "init", "-q", "--initial-branch=develop", self.repo)
        (self.repo / "mixed").write_bytes(b"base\n")
        (self.repo / "binary").write_bytes(b"\x00\xffbase")
        (self.repo / ".gitignore").write_text("*.ignored\n")
        self.git(self.repo, "add", ".")
        self.git(self.repo, "commit", "-qm", "base")
        self.git(self.repo, "worktree", "add", "-qb", "fixture/local", self.work)
        (self.work / "local-commit").write_bytes(b"only local\n")
        self.git(self.work, "add", "local-commit")
        self.git(self.work, "commit", "-qm", "unpublished work")

    def command(self, *args, check=True, umask=-1):
        result = subprocess.run(  # nosec B603 # test-owned argv, no shell interpolation
            [str(arg) for arg in args], env=self.env, capture_output=True,
            timeout=60, umask=umask,
        )
        if check:
            self.assertEqual(result.returncode, 0, result.stderr.decode(errors="replace"))
        return result

    def git(self, directory, *args):
        return self.command("git", "-C", directory, *args).stdout

    def helper(self, *args, check=True, umask=-1):
        return self.command("bash", HELPER, *args, check=check, umask=umask)

    def archive(self):
        result = self.helper("archive", self.work, "--repo", "fixture/repository",
                             "--issue", "1", "--reason", "failed-worker", "--base-branch", "develop",
                             "--output-root", self.root / "archives")
        return Path(os.fsdecode(result.stdout).strip())

    def restore(self, archive, *, check=True):
        target = self.root / "restored"
        result = self.helper("restore", archive, "--target", target, "--verification-copy", check=check)
        return target, result

    def test_tar_metadata_survives_different_creation_and_restore_umasks(self):
        masks = (0o022, 0o077, 0o002)
        modes, links = {}, {}
        program = (
            "import os,sys; from pathlib import Path; root=Path(sys.argv[1]); "
            "os.symlink('mixed',root/sys.argv[2]); "
            "os.symlink('absent',root/sys.argv[3]); "
            "(root/sys.argv[4]).write_bytes(b'payload\\n')"
        )
        for mask in masks:
            names = [f"{kind}-{mask:o}" for kind in ("link", "dangling", "file")]
            self.command(sys.executable, "-c", program, self.work, *names, umask=mask)
            for name in names:
                path = self.work / name
                modes[name] = stat.S_IMODE(path.lstat().st_mode)
                if path.is_symlink():
                    links[name] = os.readlink(path)
        archive = self.archive()
        manifest = json.loads((archive / "manifest.json").read_text())
        self.assertTrue(manifest["source_fingerprint"]["untracked_symlink_modes"])
        with tarfile.open(archive / "untracked.tar.gz") as payload:
            for name, mode in modes.items():
                self.assertEqual(payload.getmember(name).mode, mode)
        self.helper("verify", archive)
        original_target_mode = stat.S_IMODE((self.work / "mixed").stat().st_mode)
        for mask in masks:
            target = self.root / f"restored-{mask:o}"
            self.helper("restore", archive, "--target", target,
                        "--verification-copy", umask=mask)
            restored = json.loads(self.command(
                sys.executable, HELPER.with_name("worktree_archive_snapshot.py"),
                "--git-only", target,
            ).stdout)
            self.assertEqual(restored, manifest["source_fingerprint"])
            for name, mode in modes.items():
                self.assertEqual(stat.S_IMODE((target / name).lstat().st_mode), mode)
                self.assertEqual(stat.S_IMODE((self.work / name).lstat().st_mode), mode)
                if name in links:
                    self.assertTrue((target / name).is_symlink())
                    self.assertEqual(os.readlink(target / name), links[name])
                else:
                    self.assertEqual((target / name).read_bytes(), b"payload\n")
            # Git restores the tracked target; symlink chmod must not touch it.
            self.assertEqual(stat.S_IMODE((target / "mixed").stat().st_mode) & 0o111, 0)
            self.assertEqual(stat.S_IMODE((self.work / "mixed").stat().st_mode),
                             original_target_mode)

    def test_unpublished_commit_index_working_files_and_links_round_trip(self):
        (self.work / "mixed").write_bytes(b"staged\n")
        self.git(self.work, "add", "mixed")
        (self.work / "mixed").write_bytes(b"unstaged\n")
        (self.work / "binary").write_bytes(b"\x00\xffchanged")
        (self.work / "new file\nwith newline").write_bytes(b"untracked\n")
        (self.work / "link").symlink_to("mixed")
        head = self.git(self.work, "rev-parse", "HEAD")
        staged = self.git(self.work, "diff", "--cached", "--binary")
        unstaged = self.git(self.work, "diff", "--binary")
        archive = self.archive()
        self.helper("verify", archive)
        # Leave the source data intact, but unavailable at the captured worktree path.
        self.work.rename(self.root / "retained-source")
        target, _ = self.restore(archive)
        self.assertEqual(self.git(target, "rev-parse", "HEAD"), head)
        self.assertEqual(self.git(target, "diff", "--cached", "--binary"), staged)
        self.assertEqual(self.git(target, "diff", "--binary"), unstaged)
        self.assertEqual((target / "local-commit").read_bytes(), b"only local\n")
        self.assertEqual((target / "new file\nwith newline").read_bytes(), b"untracked\n")
        self.assertEqual(os.readlink(target / "link"), "mixed")
        self.git(target, "fsck", "--connectivity-only")
        self.assertEqual(self.marker.read_text(), "not a lifecycle database")
        self.assertFalse((self.root / "unused-registry").exists())

    def test_corrupt_archive_is_refused_and_source_stays(self):
        (self.work / "mixed").write_bytes(b"unique work\n")
        archive = self.archive()
        with (archive / "diff.patch").open("ab") as stream:
            stream.write(b"corruption")
        self.assertNotEqual(self.helper("verify", archive, check=False).returncode, 0)
        target, result = self.restore(archive, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(target.exists())
        self.assertEqual((self.work / "mixed").read_bytes(), b"unique work\n")

    def test_compact_deletions_preserve_index_and_working_state(self):
        # Include binary, executable, symlink and non-shell-safe names.
        raw_name = os.fsdecode(b"raw-\xff")
        try:
            (self.work / raw_name).write_bytes(b"probe")
        except OSError as error:
            if error.errno != errno.EILSEQ:
                raise
            self.skipTest("filesystem rejects non-UTF-8 file names (EILSEQ), e.g. macOS APFS")
        (self.work / raw_name).unlink()
        names = ("large", "space\nname", ":(glob)*", "executable", raw_name)
        for name in names:
            (self.work / name).write_bytes(b"deleted content\n" * 10000)
        (self.work / "executable").chmod(0o755)
        (self.work / "deleted-link").symlink_to("mixed")
        self.git(self.work, "add", ".")
        self.git(self.work, "commit", "-qm", "deletion bases")
        self.git(self.work, "rm", "binary", "deleted-link")
        (self.work / "mixed").write_bytes(b"staged modification\n")
        self.git(self.work, "add", "mixed")
        (self.work / "mixed").unlink()
        for name in names:
            (self.work / name).unlink()
        # A staged deletion may coexist with a new ordinary untracked file.
        (self.work / "binary").write_bytes(b"replacement untracked\n")
        staged = self.git(self.work, "diff", "--cached", "--binary")
        working = self.git(self.work, "diff", "--binary")
        archive = self.archive()
        manifest = json.loads((archive / "manifest.json").read_text())
        self.assertEqual(manifest["deletion_policy"], "compact-v1")
        self.assertLess((archive / "deletions-v1.json").stat().st_size, 4096)
        self.assertLess((archive / "diff.patch").stat().st_size, 4096)
        self.helper("verify-local", archive)
        self.helper("source-matches", archive, self.work)
        target, _ = self.restore(archive)
        self.assertEqual(self.git(target, "diff", "--cached", "--binary"), staged)
        self.assertEqual(self.git(target, "diff", "--binary"), working)
        self.assertEqual((target / "binary").read_bytes(), b"replacement untracked\n")
        self.assertFalse((target / "deleted-link").is_symlink())

    def test_legacy_full_deletion_patch_remains_readable(self):
        (self.work / "mixed").unlink()
        (self.work / "binary").unlink()
        archive = self.archive()
        # Reconstruct the pre-extension on-disk format, with its original
        # fingerprint unchanged, rather than exercising only new captures.
        patch = self.git(self.work, "diff", "--binary", "--full-index")
        (archive / "diff.patch").write_bytes(patch)
        (archive / "deletions-v1.json").unlink()
        manifest = json.loads((archive / "manifest.json").read_text())
        del manifest["deletion_policy"]
        manifest["artifacts"] = [item for item in manifest["artifacts"]
                                 if item["name"] != "deletions-v1.json"]
        for item in manifest["artifacts"]:
            if item["name"] == "diff.patch":
                item.update(size=len(patch), sha256=hashlib.sha256(patch).hexdigest())
        (archive / "manifest.json").write_text(json.dumps(manifest))
        self.helper("verify-local", archive)
        target, _ = self.restore(archive)
        self.assertEqual(self.git(target, "diff", "--binary", "--full-index"), patch)

    def test_compact_deletions_ignore_local_diff_order_and_rename_settings(self):
        """Source-local diff configuration cannot change reconstructed hashes."""
        order = self.root / "diff-order"
        order.write_text("mixed\nlocal-commit\nbinary\n")
        self.git(self.work, "config", "diff.orderFile", str(order))
        self.git(self.work, "config", "diff.renames", "false")
        self.git(self.work, "mv", "local-commit", "renamed")
        self.git(self.work, "rm", "binary")
        (self.work / "mixed").write_bytes(b"staged modification\n")
        self.git(self.work, "add", "mixed")
        (self.work / "mixed").unlink()
        archive = self.archive()
        self.helper("verify-local", archive)
        self.helper("source-matches", archive, self.work)
        target, _ = self.restore(archive)
        self.assertEqual(self.git(target, "ls-files", "--stage", "-z"),
                         self.git(self.work, "ls-files", "--stage", "-z"))
        self.assertEqual((target / "renamed").read_bytes(), b"only local\n")
        self.assertFalse((target / "mixed").exists())

    def test_gitlink_deletion_is_refused_during_capture(self):
        """Do not publish compact records that the restoration reader rejects."""
        oid = self.git(self.work, "rev-parse", "HEAD").decode().strip()
        self.git(self.work, "update-index", "--add", "--cacheinfo", "160000", oid, "submodule")
        self.git(self.work, "commit", "-qm", "gitlink base")
        self.git(self.work, "update-index", "--force-remove", "submodule")
        before = self.git(self.work, "diff", "--cached", "--raw")
        result = self.helper("archive", self.work, "--repo", "fixture/repository",
                             "--issue", "1", "--reason", "failed-worker",
                             "--base-branch", "develop", "--output-root", self.root / "archives",
                             check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"unsafe deletion mode", result.stderr)
        self.assertFalse(list((self.root / "archives").rglob("manifest.json")))
        self.assertEqual(self.git(self.work, "diff", "--cached", "--raw"), before)

    def test_unsafe_or_wrong_deletion_identity_is_refused(self):
        (self.work / "mixed").unlink()
        archive = self.archive()
        payload = archive / "deletions-v1.json"
        original = json.loads(payload.read_text())
        for path, oid in ((b"../outside", original["unstaged"][0][2]),
                          (b"mixed", "0" * 40)):
            with self.subTest(path=path, oid=oid):
                value = {"staged": [], "unstaged": [[path.hex(), "100644", oid]]}
                data = json.dumps(value).encode()
                payload.write_bytes(data)
                manifest = json.loads((archive / "manifest.json").read_text())
                for item in manifest["artifacts"]:
                    if item["name"] == payload.name:
                        item.update(
                            size=len(data), sha256=hashlib.sha256(data).hexdigest(),
                        )
                (archive / "manifest.json").write_text(json.dumps(manifest))
                self.assertNotEqual(self.helper("verify-local", archive,
                                                check=False).returncode, 0)

    def test_late_source_change_invalidates_snapshot(self):
        archive = self.archive()
        (self.work / "mixed").write_bytes(b"late change\n")
        result = self.helper("source-matches", archive, self.work, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.work / "mixed").read_bytes(), b"late change\n")

    def ended_run(self):
        """Enroll the tree and end one real launched run that leaves a result."""
        entry = Path(__file__).resolve().parents[1]
        self.store = LifecycleRegistry.initialize(self.root / "state")
        GenerationEnrollment(self.store).resolve(self.work, create=True)
        self.command(sys.executable, "-E", "-s", "-B", entry / "worker-launch.py",
                     "--state-dir", self.store.directory, "--worktree", self.work,
                     "--", "touch", self.work / "worker-result")
        self.output = self.root / "verified-archives"
        self.output.mkdir(mode=0o700)

    def preserve_via_registry(self, *, check=True):
        """Run the real `preserve-wip` CLI against an ended run (GH#42502)."""
        entry = Path(__file__).resolve().parents[1]
        if not hasattr(self, "store"):
            self.ended_run()
        result = self.command(
            sys.executable, "-E", "-s", "-B", entry / "worker-registry.py",
            "--state-dir", self.store.directory, "preserve-wip", "--path", self.work,
            "--repo", "fixture/repository", "--base-branch", "develop",
            "--output-root", self.output, check=check,
        )
        return json.loads(result.stdout) if check else result

    def wip_tree(self, wip):
        """{path: (mode, content)} of one pinned WIP commit tree."""
        listing = self.git(self.repo, "ls-tree", "-r", "-z", wip).split(b"\0")
        entries = {}
        for line in filter(None, listing):
            meta, name = line.split(b"\t", 1)
            mode, _, blob = meta.split(b" ")
            entries[name.decode()] = (mode.decode(),
                                      self.git(self.repo, "cat-file", "blob", blob.decode()))
        return entries

    def test_registry_cli_pins_exact_wip_as_git_ref_without_ignored_data(self):
        """Staged, unstaged, untracked, deletions and links in one ref; no archive."""
        (self.work / "mixed").write_bytes(b"staged result\n")
        self.git(self.work, "add", "mixed")
        (self.work / "mixed").write_bytes(b"unstaged result\n")
        (self.work / "binary").unlink()
        (self.work / "link").symlink_to("mixed")
        (self.work / "private.ignored").write_bytes(b"private fixture; do not preserve\n")
        live = Path(os.fsdecode(self.git(self.work, "rev-parse", "--path-format=absolute",
                                         "--git-path", "index").strip()))
        index = live.read_bytes()
        head = self.git(self.work, "rev-parse", "HEAD").decode().strip()
        report = self.preserve_via_registry()
        generation = report["generation_id"]
        self.assertEqual(report["status"], "wip-ref-verified")
        self.assertEqual((report["preservation_mode"], report["wip_ref"]),
                         ("git-ref", f"refs/aidevops/wip/{generation}"))
        self.assertFalse(report["cleanup_authorized"])
        self.assertTrue(report["common_repository_required"])
        wip = report["wip_sha"]
        self.assertEqual(self.git(self.repo, "rev-parse", "--verify", report["wip_ref"])
                         .decode().strip(), wip)
        # The live index and working files are only read, never rewritten.
        self.assertEqual(live.read_bytes(), index)
        self.assertEqual((self.work / "mixed").read_bytes(), b"unstaged result\n")
        self.assertEqual(list(self.output.iterdir()), [])
        tree = self.wip_tree(wip)
        self.assertEqual(tree["mixed"][1], b"unstaged result\n")
        self.assertEqual(tree["link"], ("120000", b"mixed"))
        self.assertEqual(tree["local-commit"][1], b"only local\n")
        self.assertIn("worker-result", tree)
        self.assertNotIn("binary", tree)
        self.assertNotIn("private.ignored", tree)
        self.assertTrue((self.work / "private.ignored").exists())
        # First parent is HEAD; the second parent's tree is the exact staged index.
        self.assertEqual(self.git(self.repo, "rev-parse", f"{wip}^1").decode().strip(), head)
        self.assertEqual(self.git(self.repo, "show", f"{wip}^2:mixed"), b"staged result\n")
        self.assertEqual(self.git(self.repo, "show", f"{wip}^2:binary"), b"\x00\xffbase")
        self.assertEqual(self.marker.read_text(), "not a lifecycle database")
        self.assertFalse((self.root / "unused-registry").exists())
        # A replay recomputes the same commit and writes nothing new.
        before = self.store.summary()
        self.assertEqual(self.preserve_via_registry(), report)
        self.assertEqual(self.store.summary(), before)
        # A moved WIP ref is refused, never overwritten, and the source stays.
        self.git(self.repo, "update-ref", report["wip_ref"], head)
        self.assertEqual(self.preserve_via_registry(check=False).returncode, 2)
        self.assertEqual(self.git(self.repo, "rev-parse", report["wip_ref"]).decode().strip(), head)
        self.assertEqual((self.work / "mixed").read_bytes(), b"unstaged result\n")
        self.assertEqual(self.store.summary(), before)

    def test_clean_detached_head_stays_reachable_from_wip_ref_after_gc(self):
        """Detached commits survive worktree, branch and reflog removal (GH#42502)."""
        self.ended_run()
        self.git(self.work, "checkout", "-q", "--detach")
        (self.work / "detached").write_bytes(b"detached only\n")
        self.git(self.work, "add", "detached", "worker-result")
        self.git(self.work, "commit", "-qm", "detached work")
        self.assertEqual(self.git(self.work, "status", "--porcelain"), b"")
        head = self.git(self.work, "rev-parse", "HEAD").decode().strip()
        report = self.preserve_via_registry()
        wip = report["wip_sha"]
        self.assertEqual(self.git(self.repo, "rev-parse", f"{wip}^1").decode().strip(), head)
        # A clean tree still pins a commit whose trees equal HEAD's.
        head_tree = self.git(self.repo, "rev-parse", f"{head}^{{tree}}")
        self.assertEqual(self.git(self.repo, "rev-parse", f"{wip}^{{tree}}"), head_tree)
        self.assertEqual(self.git(self.repo, "rev-parse", f"{wip}^2^{{tree}}"), head_tree)
        # Only this test's disposable repository is modified or garbage-collected.
        self.git(self.repo, "worktree", "remove", "--force", self.work)
        self.git(self.repo, "branch", "-D", "fixture/local")
        self.git(self.repo, "reflog", "expire", "--expire=now", "--all")
        self.git(self.repo, "gc", "-q", "--prune=now")
        self.assertEqual(self.git(self.repo, "rev-parse", report["wip_ref"]).decode().strip(), wip)
        self.assertEqual(self.git(self.repo, "show", f"{head}:detached"), b"detached only\n")
        self.assertEqual(self.git(self.repo, "show", f"{head}:local-commit"), b"only local\n")

    def test_wip_archive_excludes_ignored_files(self):
        """Honor the ignore policy without changing the original local files."""
        ignored = self.work / "important.ignored"
        ignored.write_bytes(b"unique local configuration\n")
        archive = self.archive()
        target, _ = self.restore(archive)
        self.assertFalse((target / ignored.name).exists())
        self.assertEqual(ignored.read_bytes(), b"unique local configuration\n")

    def test_supported_git_metadata_reuses_directory_fds_and_rejects_symlinks(self):
        scripts = Path(__file__).resolve().parents[2] / "scripts"
        if str(scripts) not in sys.path:
            sys.path.insert(0, str(scripts))
        from worktree_archive_filesystem import supported_git_metadata

        tree = self.root / "meta-tree"
        (tree / "a/b").mkdir(parents=True)
        (tree / "a/b/one.txt").write_text("1")
        (tree / "a/b/two.txt").write_text("2")
        (tree / "a/link.txt").symlink_to("b/one.txt")
        supported_git_metadata(
            tree,
            [b"a/b/one.txt", b"a/b/two.txt", b"a/link.txt",
             b"missing/dir/skip1.txt", b"missing/dir/skip2.txt"],
        )
        (tree / "symdir").symlink_to("a")
        with self.assertRaises(OSError):
            supported_git_metadata(tree, [b"symdir/b/one.txt"])


if __name__ == "__main__":
    unittest.main()
