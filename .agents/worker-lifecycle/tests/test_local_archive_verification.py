"""Local delta verification must not trust missing payloads via source alternates."""

import hashlib
import json
import unittest

from tests import test_preservation as fixtures


class LocalArchiveVerification(unittest.TestCase):
    setUp = fixtures.PreservationContract.setUp
    command = fixtures.PreservationContract.command
    git = fixtures.PreservationContract.git
    helper = fixtures.PreservationContract.helper
    archive = fixtures.PreservationContract.archive
    restore = fixtures.PreservationContract.restore

    def rewrite_inventory(self, archive, name, remove=False):
        path = archive / "manifest.json"
        manifest = json.loads(path.read_text())
        if remove:
            manifest["artifacts"] = [
                entry for entry in manifest["artifacts"] if entry["name"] != name
            ]
        else:
            payload = (archive / name).read_bytes()
            for entry in manifest["artifacts"]:
                if entry["name"] == name:
                    entry.update(size=len(payload),
                                 sha256=hashlib.sha256(payload).hexdigest())
        path.write_text(json.dumps(manifest))

    def test_delta_verifies_and_restores_without_full_audit_during_verification(self):
        (self.work / "mixed").write_text("staged\n")
        self.git(self.work, "add", "mixed")
        (self.work / "mixed").write_text("working\n")
        (self.work / "new-file").write_text("untracked\n")
        archive = self.archive()
        trace = self.root / "git-trace.log"
        self.env["GIT_TRACE"] = str(trace)
        self.helper("verify-local", archive)
        commands = trace.read_text()
        for forbidden in (" fsck", " checkout", " upload-pack", " fetch"):
            self.assertNotIn(forbidden, commands)
        self.env.pop("GIT_TRACE")
        restored, _ = self.restore(archive)
        self.assertEqual((restored / "mixed").read_text(), "working\n")
        self.assertEqual((restored / "new-file").read_text(), "untracked\n")
        self.assertEqual((restored / "local-commit").read_text(), "only local\n")

    def test_source_objects_do_not_hide_missing_unique_bundle(self):
        archive = self.archive()
        (archive / "commits.bundle").unlink()
        self.rewrite_inventory(archive, "commits.bundle", remove=True)
        result = self.helper("verify-local", archive, check=False)
        self.assertNotEqual(result.returncode, 0)

    def test_auto_merge_can_reuse_objects_from_the_retained_dependency(self):
        self.git(self.work, "update-ref", "refs/remotes/origin/published", "HEAD")
        (self.work / "merge-only").write_text("must be archived\n")
        self.git(self.work, "add", "merge-only")
        tree = self.git(self.work, "write-tree").decode().strip()
        self.git(self.work, "update-ref", "AUTO_MERGE", tree)
        self.git(self.work, "read-tree", "HEAD")
        (self.work / "merge-only").unlink()
        archive = self.archive()
        manifest = json.loads((archive / "manifest.json").read_text())
        self.assertEqual(manifest["remote_branch_state"], "published")
        self.helper("verify-local", archive)
        restored, _ = self.restore(archive)
        self.assertEqual(self.git(restored, "rev-parse", "AUTO_MERGE").decode().strip(),
                         tree)

    def test_source_objects_do_not_hide_missing_unique_auto_merge_tree(self):
        self.git(self.work, "update-ref", "refs/remotes/origin/published", "HEAD")
        (self.work / "merge-only").write_text("must be archived\n")
        self.git(self.work, "add", "merge-only")
        tree = self.git(self.work, "write-tree").decode().strip()
        self.git(self.work, "update-ref", "AUTO_MERGE", tree)
        self.git(self.work, "read-tree", "HEAD")
        (self.work / "merge-only").unlink()
        archive = self.archive()
        (archive / "commits.bundle").unlink()
        self.rewrite_inventory(archive, "commits.bundle", remove=True)
        result = self.helper("verify-local", archive, check=False)
        self.assertNotEqual(result.returncode, 0)

    def test_corrupt_bundle_fails_even_with_updated_artifact_hash(self):
        archive = self.archive()
        bundle = archive / "commits.bundle"
        payload = bundle.read_bytes()
        bundle.write_bytes(payload[:-1] + bytes([payload[-1] ^ 1]))
        self.rewrite_inventory(archive, "commits.bundle")
        result = self.helper("verify-local", archive, check=False)
        self.assertNotEqual(result.returncode, 0)

    def test_missing_patch_fails_even_with_updated_artifact_hash(self):
        (self.work / "mixed").write_text("must survive\n")
        archive = self.archive()
        (archive / "diff.patch").write_bytes(b"")
        self.rewrite_inventory(archive, "diff.patch")
        result = self.helper("verify-local", archive, check=False)
        self.assertNotEqual(result.returncode, 0)

    def test_conflicted_merge_verifies_and_restores(self):
        (self.repo / "mixed").write_text("upstream\n")
        self.git(self.repo, "commit", "-qam", "upstream change")
        (self.work / "mixed").write_text("local\n")
        self.git(self.work, "commit", "-qam", "local change")
        result = self.command("git", "-C", self.work, "merge", "develop", check=False)
        self.assertEqual(result.returncode, 1)
        archive = self.archive()
        self.helper("verify-local", archive)
        restored, _ = self.restore(archive)
        self.assertEqual((restored / "mixed").read_bytes(),
                         (self.work / "mixed").read_bytes())
        self.assertEqual(self.git(restored, "ls-files", "--stage", "-z"),
                         self.git(self.work, "ls-files", "--stage", "-z"))

    def test_unknown_policy_is_rejected(self):
        archive = self.archive()
        path = archive / "manifest.json"
        manifest = json.loads(path.read_text())
        manifest["capture_policy"] = "unknown-policy"
        path.write_text(json.dumps(manifest))
        result = self.helper("verify-local", archive, check=False)
        self.assertNotEqual(result.returncode, 0)

    def test_published_auto_merge_verify_local_scopes_rev_list_walks(self):
        self.git(self.work, "update-ref", "refs/remotes/origin/published", "HEAD")
        head_tree = self.git(self.work, "rev-parse", "HEAD^{tree}").decode().strip()
        self.git(self.work, "update-ref", "AUTO_MERGE", head_tree)
        trace_capture = self.root / "git-trace-capture.log"
        self.env["GIT_TRACE"] = str(trace_capture)
        archive = self.archive()
        self.env.pop("GIT_TRACE")
        manifest = json.loads((archive / "manifest.json").read_text())
        self.assertEqual(manifest["remote_branch_state"], "published")
        head_sha = manifest["head_sha"]
        base_sha = manifest["base_sha"]
        # capture_auto_merge must not walk the full base history for HEAD^{tree}.
        self.assertNotIn(
            f"rev-list --objects --no-object-names {base_sha}\n",
            trace_capture.read_text(),
        )

        trace_verify = self.root / "git-trace-verify.log"
        self.env["GIT_TRACE"] = str(trace_verify)
        self.helper("verify-local", archive)
        self.env.pop("GIT_TRACE")
        verify_commands = trace_verify.read_text()
        # Neither require_published_head nor verify_local fallback should run an
        # unbounded full-history rev-list --objects on head_sha in a non-promisor repo.
        self.assertNotIn(
            f"rev-list --objects --no-object-names --missing=print {head_sha}\n",
            verify_commands,
        )
        self.assertNotIn(
            f"rev-list --objects --no-object-names {head_sha}\n",
            verify_commands,
        )
        self.assertIn(f"^" + base_sha, verify_commands)
        restored, _ = self.restore(archive)
        self.assertEqual(
            self.git(restored, "rev-parse", "AUTO_MERGE").decode().strip(),
            head_tree,
        )

    def test_published_verify_local_rejects_missing_delta_object_and_missing_remote(self):
        self.git(self.work, "update-ref", "refs/remotes/origin/published", "HEAD")
        archive = self.archive()
        manifest = json.loads((archive / "manifest.json").read_text())
        self.assertEqual(manifest["remote_branch_state"], "published")
        # Remove the remote ref: must still fail with published-head-not-on-remote.
        self.git(self.work, "update-ref", "-d", "refs/remotes/origin/published")
        result = self.helper("verify-local", archive, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"published-head-not-on-remote", result.stderr)

        # Restore remote ref, delete a loose blob introduced in base..head:
        # scoped base..head check must reject with published-head-incomplete.
        self.git(self.work, "update-ref", "refs/remotes/origin/published", "HEAD")
        blob = self.git(self.work, "rev-parse", "HEAD:local-commit").decode().strip()
        loose = self.repo / ".git/objects" / blob[:2] / blob[2:]
        self.assertTrue(loose.is_file())
        loose.unlink()
        result = self.helper("verify-local", archive, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"published-head-incomplete", result.stderr)

    def test_promisor_pack_marker_keeps_full_published_head_walk(self):
        self.git(self.work, "update-ref", "refs/remotes/origin/published", "HEAD")
        archive = self.archive()
        manifest = json.loads((archive / "manifest.json").read_text())
        head_sha = manifest["head_sha"]
        marker = self.repo / ".git/objects/pack/test-dummy.promisor"
        marker.parent.mkdir(parents=True, exist_ok=True)
        marker.write_text("")
        trace = self.root / "git-trace-promisor.log"
        self.env["GIT_TRACE"] = str(trace)
        self.helper("verify-local", archive)
        self.env.pop("GIT_TRACE")
        self.assertIn(
            f"rev-list --objects --no-object-names --missing=print {head_sha}",
            trace.read_text(),
        )
