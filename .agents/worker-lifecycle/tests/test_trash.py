"""Verify crash-window grace protection using disposable directories."""

import os
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import patch

from worker_lifecycle import trash


class NestedTrash(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="nested-trash-")
        self.addCleanup(temporary.cleanup)
        self.base = Path(temporary.name).resolve()
        self.outer = self.base / "outer"
        self.tree = self.outer / "subdir" / "tree"
        self.tree.mkdir(parents=True)
        (self.outer / ".git").write_text("gitdir: fixture")
        configured = patch.dict(os.environ, AIDEVOPS_WORKTREE_BASE_DIR=str(self.base))
        configured.start()
        self.addCleanup(configured.stop)

    def test_random_and_generation_entries_share_managed_root(self):
        for generation in (None, "generation"):
            with self.subTest(generation=generation):
                entry = trash.move_to_trash(self.tree, generation)
                self.assertEqual(entry.parent, trash.trash_root(self.base))
                if generation:
                    self.assertEqual(entry, trash.trash_entry(self.tree, generation))
                self.assertFalse(trash.trash_root(self.tree.parent).exists())
                entry.rename(self.tree)

    def test_unmanaged_or_misconfigured_nested_base_refused(self):
        for base in (self.base / "elsewhere", self.outer, self.tree.parent):
            with patch.dict(os.environ, AIDEVOPS_WORKTREE_BASE_DIR=str(base)):
                self.assertIsNone(trash.move_to_trash(self.tree))
                self.assertTrue(self.tree.is_dir())
                self.assertFalse(trash.trash_root(base).exists())
                self.assertFalse(trash.trash_root(self.tree.parent).exists())

    def test_cross_device_fails_before_creating_trash(self):
        original = Path.lstat

        def other_device(path):
            info = original(path)
            if path == self.tree:
                return os.stat_result((*info[:2], info.st_dev + 1, *info[3:]))
            return info

        with patch.object(Path, "lstat", other_device):
            self.assertIsNone(trash.move_to_trash(self.tree, "fixture"))
        self.assertTrue(self.tree.is_dir())
        self.assertFalse(trash.trash_root(self.base).exists())

    def test_symlink_trash_and_nested_reap_refused(self):
        trash.trash_root(self.base).symlink_to(self.outer, target_is_directory=True)
        self.assertIsNone(trash.move_to_trash(self.tree))
        nested = trash.trash_root(self.outer)
        nested.mkdir()
        (nested / "user-file").write_text("keep")
        self.assertEqual(trash.reap(self.outer, grace_seconds=0)["reaped"], 0)
        self.assertEqual((nested / "user-file").read_text(), "keep")

    def test_repos_json_worktree_base_dir_honored_without_env(self):
        import json
        config = self.base / "repos.json"
        for key in ("worktree_base_dir", "worktrees_dir"):
            with self.subTest(key=key):
                config.write_text(json.dumps({key: str(self.base)}), encoding="utf-8")
                os.chmod(config, 0o600)
                env = {k: v for k, v in os.environ.items()
                       if k not in ("AIDEVOPS_WORKTREE_BASE_DIR", "AIDEVOPS_WORKTREES_DIR")}
                env["AIDEVOPS_REPOS_JSON"] = str(config)
                with patch.dict(os.environ, env, clear=True):
                    self.assertEqual(trash._configured_base(), self.base)
                    entry = trash.move_to_trash(self.tree, "repos-json")
                    self.assertIsNotNone(entry)
                    self.assertEqual(entry.parent, trash.trash_root(self.base))
                    self.assertFalse(trash.trash_root(self.tree.parent).exists())
                    entry.rename(self.tree)


class TrashGrace(unittest.TestCase):
    def test_old_source_cannot_be_reaped_between_rename_and_stamp(self):
        with tempfile.TemporaryDirectory(prefix="lifecycle-trash-") as directory:
            base = Path(directory).resolve()
            source = base / "tree"
            source.mkdir()
            old = time.time() - 3 * 86400
            os.utime(source, (old, old))
            entry = trash.trash_entry(source, "fixture")

            def interrupted_stamp(*arguments):
                # The producer has published the renamed tree, but has not
                # stamped it. Exercise an overlapping reaper, then a crash.
                self.assertEqual(trash.reap(base)["deferred_grace"], 1)
                raise OSError("fixture crash before stamp")

            with patch.object(trash, "_stamp", side_effect=interrupted_stamp):
                with self.assertRaisesRegex(OSError, "fixture crash"):
                    trash.move_to_trash(source, "fixture")
            self.assertTrue(entry.exists())
            self.assertEqual(trash.reap(base)["deferred_grace"], 1)
            self.assertEqual(trash.reap(base, grace_seconds=0)["reaped"], 1)


if __name__ == "__main__":
    unittest.main()
