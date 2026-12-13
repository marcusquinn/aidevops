#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Canonical restoration cases using the existing archive lifecycle fixture."""

from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import sys
from unittest.mock import patch

import native_git


def hermetic_helper_path(path, native_bin):
    """Keep a host-installed aidevops Git policy shim off the helpers' PATH (GH#39560).

    Whether the shim leads PATH depends on the host and launcher, not on the
    case, so it was never a controlled test variable. Where it leads, each
    product Git call adds the shim's bash and Python guard launches (about 8x a
    native call); its verdict for these temporary repositories is always
    "allowed". guarded_object_import_proof below still installs the production
    shim explicitly to prove helper behaviour under it. Any other leading `git`
    (for example the git-spawn-profile-helper.sh logger) is kept, so spawn
    profiles still count every call.
    """
    shimmed = native_git.is_git_shim(shutil.which("git", path=path))
    return os.pathsep.join((str(native_bin), path)) if shimmed else path


class CanonicalCases:
    def guarded_object_import_proof(self, archive):
        """Exercise the production shim against a registered, base-only mirror."""
        manifest_path = archive / "manifest.json"
        manifest = json.loads(manifest_path.read_text())
        mirror = self.root / "canonical-mirror"
        self.run_command("git", "init", "--quiet", "--initial-branch=develop", mirror)
        self.git(mirror, "fetch", "--quiet", str(self.repo), manifest["base_sha"])
        self.git(mirror, "reset", "--hard", manifest["base_sha"])
        self.assertNotEqual(self.run_command("git", "-C", mirror, "cat-file", "-e",
                                             manifest["head_sha"], check=False).returncode, 0)
        self.git(mirror, "update-ref", "refs/archive/sentinel", manifest["base_sha"])
        manifest["source_git_common_dir"] = str(mirror / ".git")
        manifest_path.write_text(json.dumps(manifest))
        shim_directory = self.root / "guarded-bin"
        shim_directory.mkdir()
        (shim_directory / "git").symlink_to(Path(__file__).resolve().parents[1] / "git")
        registration = self.root / "registered-repos.json"
        registration.write_text(json.dumps({"initialized_repos": [{"path": str(mirror)}]}))
        self.env.update(PATH=str(shim_directory) + os.pathsep + self.env["PATH"],
                        AIDEVOPS_REPOS_FILE=str(registration))
        self.assertEqual(shutil.which("git", path=self.env["PATH"]), str(shim_directory / "git"))
        bundle = archive / "commits.bundle"
        self.assertEqual(self.run_command("git", "-C", mirror, "fetch", "--quiet",
                                          "--no-write-fetch-head", bundle, "HEAD", check=False).returncode, 42)
        self.assertEqual(self.run_command("git", "-C", mirror, "bundle", "unbundle", bundle,
                                          check=False).returncode, 42)
        refs = self.git(mirror, "for-each-ref")
        metadata = {name: (mirror / ".git" / name).read_bytes() for name in ("HEAD", "index", "FETCH_HEAD")}
        source_status = self.git(self.work, "status", "--porcelain=v1")
        proof, record = self.canonical_proof(archive)
        proof.check()
        self.assertEqual(record["canonical_restore"]["state"], "cleaned")
        self.assertEqual(self.git(mirror, "for-each-ref"), refs)
        self.assertEqual({name: (mirror / ".git" / name).read_bytes() for name in metadata}, metadata)
        self.assertEqual(self.git(self.work, "status", "--porcelain=v1"), source_status)
        self.assertTrue(self.work.is_dir())

    def test_guarded_canonical_restore_imports_commit_bundle(self):
        (self.work / "mixed.txt").write_bytes(b"unpublished commit\n")
        self.git(self.work, "commit", "-qam", "unpublished")
        self.guarded_object_import_proof(self.archive())

    def test_guarded_canonical_restore_imports_auto_merge_bundle(self):
        (self.work / "mixed.txt").write_bytes(b"unpublished commit\n")
        self.git(self.work, "commit", "-qam", "unpublished")
        (self.work / "mixed.txt").write_bytes(b"index-only tree\n")
        self.git(self.work, "add", "mixed.txt")
        self.auto_merge_path().write_bytes(self.git(self.work, "write-tree"))
        self.guarded_object_import_proof(self.archive())

    def test_guarded_canonical_restore_imports_structured_merge_bundle(self):
        self.start_conflicted_merge()
        self.guarded_object_import_proof(self.archive())

    def canonical_proof(self, archive, command=None):
        from worktree_archive_restore import RestorationProof
        from worktree_recovery_migration_state import publish
        directory = self.root / "proof"
        directory.mkdir(mode=0o700, exist_ok=True)
        manifest = json.loads((archive / "manifest.json").read_text())
        record = {"archive": str(archive), "source": {"snapshot": manifest["source_fingerprint"]},
                  "manifest_sha256": hashlib.sha256((archive / "manifest.json").read_bytes()).hexdigest()}
        with patch.dict(os.environ, self.env):
            proof = RestorationProof(directory, record, command or self.helper,
                                     lambda value: publish(directory / "journal.json", value))
        return proof, record

    def open_admissions(self):
        """Lifecycle registry admissions (GH#42173) still open under the proof directory."""
        database = self.root / "lifecycle" / "registry.sqlite3"
        if not database.is_file():
            return []
        with closing(sqlite3.connect(database)) as connection:
            return [row[0] for row in connection.execute(
                "SELECT path FROM generation_admissions WHERE path LIKE ? ORDER BY path",
                (str(self.root / "proof") + "/%",))]

    def assert_proof_removal(self, target, receipt):
        with closing(sqlite3.connect(self.root / "lifecycle" / "registry.sqlite3")) as connection:
            rows = connection.execute(
                "SELECT payload FROM events WHERE json_extract(payload,'$.path')=? "
                "AND json_extract(payload,'$.type')='worktree-absence-reconciled'", (str(target),)
            ).fetchall()
        self.assertEqual(len(rows), 1)
        event = json.loads(rows[0][0])
        self.assertEqual(event["restore_proof"], {"operation": receipt["operation"],
                                                 "removed_at": receipt["removed_at"],
                                                 "generation_id": event["generation_id"]})
        self.assertFalse(event["cleanup_authorized"])
        self.assertEqual(event["preservation"], "unverified")

    def test_canonical_proof_retains_slot_and_admission_when_cleanup_is_refused(self):
        def intruder(*args):
            self.helper(*args)
            (Path(args[3]).parent / "unexpected").write_bytes(b"not proof state")

        with self.assertRaisesRegex(ValueError, "unexpected-entry"):
            self.canonical_proof(self.archive(), intruder)
        receipt = json.loads((self.root / "proof/journal.json").read_text())["canonical_restore"]
        target = self.root / "proof" / receipt["slot"] / "worktree"
        self.assertTrue(target.is_dir())
        self.assertEqual(self.open_admissions(), [str(target)])
        self.assertIn(str(target).encode(), self.git(self.repo, "worktree", "list", "--porcelain"))

    def test_canonical_proof_keeps_slot_until_admission_is_released(self):
        from worktree_archive_restore import RestorationProof
        from worktree_recovery_migration_state import publish
        import worktree_recovery_restore_slots as slots
        real = slots.registry_status

        def refuse_release(state, *arguments):
            return {"status": "waiting-for-runs"} if arguments[0] == "release-vacant-path" else real(state, *arguments)

        with patch.object(slots, "registry_status", refuse_release), \
                self.assertRaisesRegex(ValueError, "admission-release-pending"):
            self.canonical_proof(self.archive())
        directory = self.root / "proof"
        record = json.loads((directory / "journal.json").read_text())
        receipt = record["canonical_restore"]
        slot = directory / receipt["slot"]
        # Git registration is gone, but the slot stays as the admission's parent.
        self.assertEqual(receipt["state"], "cleanup-pending")
        self.assertTrue(slot.is_dir())
        self.assertFalse((slot / "worktree").exists())
        self.assertEqual(self.open_admissions(), [str(slot / "worktree")])
        self.assertNotIn(str(slot).encode(), self.git(self.repo, "worktree", "list", "--porcelain"))
        # The next pass resumes the same cleanup and releases what creation opened.
        with patch.dict(os.environ, self.env):
            RestorationProof(directory, record, self.helper, lambda value: publish(directory / "journal.json", value))
        self.assertFalse(slot.exists())
        self.assertEqual(self.open_admissions(), [])
        self.assert_proof_removal(slot / "worktree", receipt)

    def test_canonical_proof_reuses_restore_and_cleans_registration(self):
        (self.work / "mixed.txt").write_bytes(b"staged\n")
        self.git(self.work, "add", "mixed.txt")
        (self.work / "mixed.txt").write_bytes(b"unstaged\n")
        (self.work / "binary.bin").write_bytes(b"\0changed\xff")
        (self.work / "run.sh").chmod(0o755)
        (self.work / "ordinary").write_bytes(b"untracked")
        (self.work / "link").symlink_to("mixed.txt")
        archive = self.archive()
        calls = []
        admitted = []

        def command(*args):
            calls.append(args[0])
            result = self.helper(*args)
            admitted.append(self.open_admissions())  # GH#42173: creation opens one admission
            return result

        proof, record = self.canonical_proof(archive, command)
        proof.check()
        proof.check()
        self.assertEqual(calls, ["restore"])
        receipt = record["canonical_restore"]
        self.assertEqual(receipt["state"], "cleaned")
        self.assertFalse((self.root / "proof" / receipt["slot"]).exists())
        target = str(self.root / "proof" / receipt["slot"] / "worktree")
        self.assertEqual(admitted, [[target]])
        self.assertEqual(self.open_admissions(), [])
        self.assert_proof_removal(target, receipt)
        with closing(sqlite3.connect(self.env["WORKTREE_REGISTRY_DB"])) as connection:
            self.assertIsNone(connection.execute("SELECT 1 FROM worktree_owners WHERE worktree_path = ?",
                                                (target,)).fetchone())
            self.assertIsNone(connection.execute("SELECT 1 FROM worktree_managed_lifetimes WHERE path = ?",
                                                (target,)).fetchone())
        self.assertNotIn(target.encode(), self.git(self.repo, "worktree", "list", "--porcelain"))
        # Contents, not inode/mtime or a saved verified boolean, bind the proof.
        path = archive / "diff.patch"
        path.write_bytes(path.read_bytes() + b"damage")
        with self.assertRaisesRegex(ValueError, "archive-changed"):
            proof.check()

    def test_canonical_proof_accepts_legacy_guards_creation_and_recovers_stuck_slot(self):
        # GH#35957: macOS (and explicit legacy-guards) creation records only a
        # worktree_creation_backends entry. Run that contract on Linux CI too.
        self.env["AIDEVOPS_WORKTREE_MANAGER"] = "legacy-guards"
        archive = self.archive()

        def unsealed(*args):
            # Pre-fix failure shape: registered copy, no sealed creation receipt.
            self.helper(*args)
            (Path(args[3]).parent / ".creation.json").unlink()
            raise ValueError("creation-interrupted")

        with self.assertRaisesRegex(ValueError, "creation-interrupted"):
            self.canonical_proof(archive, unsealed)
        from worktree_archive_restore import RestorationProof
        from worktree_recovery_migration_state import publish
        directory = self.root / "proof"
        record = json.loads((directory / "journal.json").read_text())
        stuck = record["canonical_restore"]
        self.assertEqual(stuck["state"], "restoring")
        stuck_target = directory / stuck["slot"] / "worktree"
        self.assertTrue(stuck_target.is_dir())
        self.assertEqual(self.open_admissions(), [str(stuck_target)])
        # Resume from the journalled record, as the producer/retirement callers do.
        with patch.dict(os.environ, self.env):
            proof = RestorationProof(directory, record, self.helper,
                                     lambda value: publish(directory / "journal.json", value))
        proof.check()
        self.assertEqual(self.open_admissions(), [])  # GH#42173: recover_unsealed releases it
        receipt = record["canonical_restore"]
        self.assertEqual(receipt["state"], "cleaned")
        self.assertEqual(receipt["registration"]["backend"], "legacy-guards")
        self.assertEqual(list((self.root / "proof").glob(".restore-*")), [])
        listed = self.git(self.repo, "worktree", "list", "--porcelain")
        self.assertNotIn(str(stuck_target).encode(), listed)
        self.assertNotIn(str(self.root / "proof" / receipt["slot"]).encode(), listed)
        with closing(sqlite3.connect(self.env["WORKTREE_REGISTRY_DB"])) as connection:
            self.assertEqual(connection.execute("SELECT COUNT(*) FROM worktree_creation_backends WHERE path LIKE ?",
                                                (str(self.root / "proof") + "/%",)).fetchone(), (0,))
            self.assertEqual(connection.execute("SELECT COUNT(*) FROM worktree_owners WHERE worktree_path LIKE ?",
                                                (str(self.root / "proof") + "/%",)).fetchone(), (0,))
        self.assertTrue(self.work.exists())

    def test_canonical_proof_requires_real_patch_application(self):
        archive = self.archive()
        payload = archive / "staged.patch"
        payload.write_bytes(b"not a patch\n")
        manifest_path = archive / "manifest.json"
        manifest = json.loads(manifest_path.read_text())
        for item in manifest["artifacts"]:
            if item["name"] == payload.name:
                item.update(size=payload.stat().st_size, sha256=hashlib.sha256(payload.read_bytes()).hexdigest())
        manifest_path.write_text(json.dumps(manifest))
        self.helper("verify", archive)  # Integrity alone is insufficient.

        def command(*args):
            result = self.helper(*args, check=False)
            if result.returncode:
                raise ValueError("patch-application-failed")

        with self.assertRaisesRegex(ValueError, "patch-application-failed"):
            self.canonical_proof(archive, command)
        receipt = json.loads((self.root / "proof/journal.json").read_text())["canonical_restore"]
        self.assertEqual(receipt["state"], "restoring")
        self.assertTrue((self.root / "proof" / receipt["slot"]).exists())
        self.assertTrue(self.work.exists())

    def test_canonical_proof_rejects_base_mutation(self):
        proof, _ = self.canonical_proof(self.archive())
        self.git(self.repo, "hash-object", "-w", "--stdin")
        with self.assertRaisesRegex(ValueError, "base-changed"):
            proof.check()

    def test_canonical_proof_rejects_creation_owner_transfer(self):
        def transfer(*args):
            self.helper(*args)
            with closing(sqlite3.connect(self.env["WORKTREE_REGISTRY_DB"])) as connection, connection:
                connection.execute("UPDATE worktree_owners SET owner_session = 'transferred' WHERE worktree_path = ?",
                                   (str(args[3]),))

        with self.assertRaisesRegex(ValueError, "creation-generation-changed"):
            self.canonical_proof(self.archive(), transfer)
        receipt = json.loads((self.root / "proof/journal.json").read_text())["canonical_restore"]
        self.assertEqual(receipt["state"], "restoring")
        self.assertTrue((self.root / "proof" / receipt["slot"] / "worktree").exists())
        self.assertTrue(self.work.exists())

    def test_canonical_proof_rejects_restored_state_mismatch(self):
        def changed(*args):
            self.helper(*args)
            (Path(args[3]) / "mixed.txt").write_bytes(b"changed after restore\n")

        with self.assertRaisesRegex(ValueError, "state-mismatch"):
            self.canonical_proof(self.archive(), changed)
        self.assertTrue(self.work.exists())

    def test_canonical_proof_rejects_alternate_introduced_during_restore(self):
        def changed(*args):
            self.helper(*args)
            (self.repo / ".git/objects/info/alternates").write_text("")

        with self.assertRaisesRegex(ValueError, "external-object-store-added"):
            self.canonical_proof(self.archive(), changed)
        self.assertTrue(self.work.exists())

    def test_canonical_managed_old_receipt_requires_revalidation(self):
        managed = self.managed_fixture()
        archive = self.prepare_managed(managed)
        with closing(sqlite3.connect(self.env["WORKTREE_REGISTRY_DB"])) as connection:
            record = managed.load(connection, str(self.work))
            record["archive_operation"].pop("canonical_restore")
            managed.save(connection, record)
            connection.commit()
        proof = Path(__file__).resolve().parents[1] / "worktree-managed-lifetime.py"
        failed = self.run_command(sys.executable, proof, "proof", self.work, check=False)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn(b"canonical restoration receipt unavailable", failed.stderr)
        self.assertTrue(self.work.exists())
        self.assertEqual(self.prepare_managed(managed), archive)
        self.assertEqual(self.managed_record(managed)["archive_operation"]["canonical_restore"]["state"], "cleaned")
        self.assertEqual(len(list((self.archives / ".lifecycle").iterdir())), 1)

    def test_canonical_retirement_revalidates_old_plan_without_proof(self):
        from worktree_recovery_migration_state import load, publish
        bucket, migration = self.retirement_fixture()
        plan = json.loads(self.retirement("retire-plan", bucket).stdout)
        path = Path(migration["receipt"]).parent / "retirement.json"
        record = load(path)
        record.pop("canonical_restore")
        publish(path, record)
        result = json.loads(self.retirement("retire", bucket, "--confirm", plan["confirmation_token"]).stdout)
        self.assertTrue(result["retired"])
        self.assertEqual(load(path)["canonical_restore"]["state"], "cleaned")

    def test_canonical_cleanup_resumes_after_native_removal_and_registry_commit(self):
        managed = self.managed_fixture()
        original = Path.rmdir

        def interrupted(path):
            if path.name.startswith(".restore-"):
                raise OSError("interrupted after native/registry cleanup")
            return original(path)

        with patch.object(Path, "rmdir", interrupted), self.assertRaisesRegex(OSError, "after native"):
            self.prepare_managed(managed)
        operation = self.managed_record(managed)["archive_operation"]
        receipt = operation["canonical_restore"]
        self.assertEqual(receipt["state"], "cleanup-pending")
        slot = Path(operation["directory"]) / receipt["slot"]
        self.assertFalse((slot / "worktree").exists())
        with closing(sqlite3.connect(self.env["WORKTREE_REGISTRY_DB"])) as connection:
            self.assertIsNone(connection.execute("SELECT 1 FROM worktree_owners WHERE worktree_path = ?",
                                                (str(slot / "worktree"),)).fetchone())
        self.prepare_managed(managed)
        self.assertFalse(slot.exists())
        self.assertEqual(self.managed_record(managed)["archive_operation"]["canonical_restore"]["state"], "cleaned")
        self.assertTrue(self.work.exists())
