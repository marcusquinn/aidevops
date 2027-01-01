#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Submodule (160000 gitlink) archive and refusal cases (GH#43957)."""

import json
import os
from pathlib import Path
import shutil


class SubmoduleCases:
    def _git_with_file_protocol(self, directory, *args):
        return self.git(directory, "-c", "protocol.file.allow=always", *args)

    def _create_submodule_fixture(self):
        """Create a bare submodule remote with two commits and add it to self.repo/self.work."""
        sub_remote = self.root / "sub-remote.git"
        sub_remote.mkdir()
        self.git(sub_remote, "init", "--bare", "-q", "--initial-branch=main")

        sub_seed = self.root / "sub-seed"
        sub_seed.mkdir()
        self.git(sub_seed, "init", "-q", "--initial-branch=main")
        (sub_seed / "lib.txt").write_text("v1\n")
        self.git(sub_seed, "add", "lib.txt")
        self.git(sub_seed, "commit", "-qm", "sub v1")
        self.git(sub_seed, "remote", "add", "origin", str(sub_remote))
        self.git(sub_seed, "push", "-q", "-u", "origin", "main")
        sha1 = self.git(sub_seed, "rev-parse", "HEAD").decode().strip()

        (sub_seed / "lib.txt").write_text("v2\n")
        self.git(sub_seed, "commit", "-qam", "sub v2")
        self.git(sub_seed, "push", "-q", "origin", "main")
        sha2 = self.git(sub_seed, "rev-parse", "HEAD").decode().strip()

        self._git_with_file_protocol(self.repo, "submodule", "add", "-q", str(sub_remote), "libs/sub")
        self.git(self.repo / "libs/sub", "checkout", "-q", sha1)
        self.git(self.repo, "add", ".gitmodules", "libs/sub")
        self.git(self.repo, "commit", "-qm", "add submodule")

        wt = self.root / "work-sub"
        self.git(self.repo, "worktree", "add", "-q", "-b", "feature/sub", str(wt))
        self.work = wt
        return sub_remote, sha1, sha2

    def test_uninitialized_and_clean_initialized_submodules_archive_verify_and_restore(self):
        _, sha1, sha2 = self._create_submodule_fixture()
        # 1. Uninitialized submodule (empty dir) archives, verifies and restores cleanly.
        self.assertTrue((self.work / "libs/sub").is_dir())
        self.assertEqual(list((self.work / "libs/sub").iterdir()), [])
        archive_uninit = self.archive()
        self.helper("verify", archive_uninit)
        self.helper("verify-local", archive_uninit)
        self.helper("source-matches", archive_uninit, self.work)
        proof, record = self.canonical_proof(archive_uninit)
        proof.check()
        self.assertEqual(record["canonical_restore"]["state"], "cleaned")

        # 2. Stray file inside an uninitialized submodule directory must fail closed
        # even though Git's parent status and ls-files ignore it.
        stray = self.work / "libs/sub/stray.txt"
        stray.write_text("must not be lost\n")
        self.assert_snapshot_refusal("submodule_uninitialized_nonempty")
        stray.unlink()

        # 3. Initialized clean submodule at the recorded commit archives, verifies and restores.
        self._git_with_file_protocol(self.work, "submodule", "update", "--init", "-q")
        admin = Path(self.git(self.work, "rev-parse", "--absolute-git-dir").decode().strip())
        self.assertTrue((admin / "modules/libs/sub").is_dir())
        archive_init = self.archive()
        self.helper("verify", archive_init)
        self.helper("verify-local", archive_init)
        self.helper("source-matches", archive_init, self.work)
        proof_init, record_init = self.canonical_proof(archive_init)
        proof_init.check()
        self.assertEqual(record_init["canonical_restore"]["state"], "cleaned")

        # 4. Staged gitlink pointer update to a published commit round-trips cleanly.
        self.git(self.work / "libs/sub", "checkout", "-q", sha2)
        self.git(self.work, "add", "libs/sub")
        archive_updated = self.archive()
        self.helper("verify-local", archive_updated)
        target = self.root / "restored-sub-update"
        self.helper("restore", archive_updated, "--target", target)
        self.assertEqual(
            self.git(target, "ls-files", "--stage", "libs/sub").decode().strip(),
            f"160000 {sha2} 0\tlibs/sub",
        )
        self.git(self.work / "libs/sub", "checkout", "-q", sha1)
        self.git(self.work, "reset", "-q", "HEAD", "libs/sub")

    def test_submodule_local_work_and_orphan_modules_are_refused_by_state(self):
        _, sha1, sha2 = self._create_submodule_fixture()
        self._git_with_file_protocol(self.work, "submodule", "update", "--init", "-q")
        sub = self.work / "libs/sub"
        admin = Path(self.git(self.work, "rev-parse", "--absolute-git-dir").decode().strip())
        sub_gitdir = admin / "modules/libs/sub"

        # Modified tracked file inside submodule.
        (sub / "lib.txt").write_text("local edit\n")
        self.assert_snapshot_refusal("submodule_dirty")
        self.git(sub, "checkout", "--", "lib.txt")

        # Untracked file inside submodule.
        (sub / "notes.txt").write_text("untracked\n")
        self.assert_snapshot_refusal("submodule_untracked")
        (sub / "notes.txt").unlink()

        # Different checked-out commit than index.
        self.git(sub, "checkout", "-q", sha2)
        self.assert_snapshot_refusal("submodule_commit_mismatch")
        self.git(sub, "checkout", "-q", sha1)

        # Unpublished local commit on HEAD (even when staged in the parent index).
        (sub / "lib.txt").write_text("unpushed\n")
        self.git(sub, "commit", "-qam", "local only")
        self.git(self.work, "add", "libs/sub")
        self.assert_snapshot_refusal("submodule_unpublished_commits")
        self.git(sub, "checkout", "-q", sha1)
        self.git(self.work, "reset", "-q", "HEAD", "libs/sub")

        # Unpublished commit on a non-HEAD local branch while HEAD is at recorded sha1.
        self.git(sub, "checkout", "-qb", "local-topic")
        (sub / "lib.txt").write_text("branch work\n")
        self.git(sub, "commit", "-qam", "branch only")
        self.git(sub, "checkout", "-q", sha1)
        self.assert_snapshot_refusal("submodule_unpublished_commits")
        self.git(sub, "branch", "-D", "local-topic")

        # Stash inside submodule.
        (sub / "lib.txt").write_text("stashed\n")
        self.git(sub, "stash", "push", "-q", "-m", "wip")
        self.assert_snapshot_refusal("submodule_unpublished_commits")
        self.git(sub, "stash", "drop", "-q")

        # Unfinished operation / lock inside submodule gitdir.
        lock = sub_gitdir / "index.lock"
        lock.write_bytes(b"")
        self.assert_snapshot_refusal("submodule_unfinished_operation")
        lock.unlink()

        # Orphaned/deinitialized module directory under `<admin>/modules`.
        orphan = admin / "modules/orphan-sub"
        orphan.mkdir(parents=True)
        self.assert_snapshot_refusal("submodule_orphan_module")
        shutil.rmtree(orphan)

        # Symlinked gitlink path fails closed.
        shutil.rmtree(sub)
        sub.symlink_to(self.root)
        self.assert_snapshot_refusal("submodule_unsafe_path")
        sub.unlink()
        sub.mkdir()

        # Non-git-only `inventories()` keeps refusing gitlinks by default.
        from worktree_archive_state import inventories

        with self.assertRaisesRegex(ValueError, "submodules or unmerged entries"):
            inventories(self.work)

    def test_recursive_submodule_refuses_dirty_nested_submodule(self):
        # Build a nested submodule inside the outer submodule.
        inner_remote = self.root / "inner-remote.git"
        inner_remote.mkdir()
        self.git(inner_remote, "init", "--bare", "-q", "--initial-branch=main")
        inner_seed = self.root / "inner-seed"
        inner_seed.mkdir()
        self.git(inner_seed, "init", "-q", "--initial-branch=main")
        (inner_seed / "inner.txt").write_text("inner\n")
        self.git(inner_seed, "add", "inner.txt")
        self.git(inner_seed, "commit", "-qm", "inner init")
        self.git(inner_seed, "remote", "add", "origin", str(inner_remote))
        self.git(inner_seed, "push", "-q", "-u", "origin", "main")

        outer_remote = self.root / "outer-remote.git"
        outer_remote.mkdir()
        self.git(outer_remote, "init", "--bare", "-q", "--initial-branch=main")
        outer_seed = self.root / "outer-seed"
        outer_seed.mkdir()
        self.git(outer_seed, "init", "-q", "--initial-branch=main")
        (outer_seed / "outer.txt").write_text("outer\n")
        self.git(outer_seed, "add", "outer.txt")
        self.git(outer_seed, "commit", "-qm", "outer init")
        self._git_with_file_protocol(outer_seed, "submodule", "add", "-q", str(inner_remote), "nested/inner")
        self.git(outer_seed, "commit", "-qm", "add nested submodule")
        self.git(outer_seed, "remote", "add", "origin", str(outer_remote))
        self.git(outer_seed, "push", "-q", "-u", "origin", "main")

        self._git_with_file_protocol(self.repo, "submodule", "add", "-q", str(outer_remote), "outer")
        self.git(self.repo, "commit", "-qm", "add outer submodule")
        wt = self.root / "work-recursive"
        self.git(self.repo, "worktree", "add", "-q", "-b", "feature/recursive", str(wt))
        self.work = wt

        self._git_with_file_protocol(self.work, "submodule", "update", "--init", "--recursive", "-q")
        # Clean recursive submodule passes snapshot & archive.
        archive = self.archive()
        self.helper("verify-local", archive)

        # Untracked file in nested submodule fails closed.
        nested_untracked = self.work / "outer/nested/inner/stray.txt"
        nested_untracked.write_text("nested local work\n")
        self.assert_snapshot_refusal("submodule_untracked")
        nested_untracked.unlink()

        # Stray file in uninitialized nested submodule also fails closed.
        wt2 = self.root / "work-recursive-partial"
        self.git(self.repo, "worktree", "add", "-q", "-b", "feature/recursive-partial", str(wt2))
        self.work = wt2
        self._git_with_file_protocol(self.work, "submodule", "update", "--init", "-q")
        (self.work / "outer/nested/inner/stray.txt").write_text("hidden stray\n")
        self.assert_snapshot_refusal("submodule_uninitialized_nonempty")
