# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Unit tests for extracted read-only Git/PR/fingerprint and unowned helpers (GH#42621)."""

from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess  # nosec B404 # fixed Git fixtures, explicit argv
import tempfile
import unittest
from unittest.mock import patch

from worker_lifecycle import unowned_evidence, worktree_git


def _git(cwd: Path, *arguments: str) -> str:
    env = dict(
        os.environ,
        GIT_AUTHOR_NAME="Fixture",
        GIT_AUTHOR_EMAIL="fixture@example.invalid",
        GIT_COMMITTER_NAME="Fixture",
        GIT_COMMITTER_EMAIL="fixture@example.invalid",
    )
    completed = subprocess.run(  # nosec B603 B607
        ["git", *arguments], cwd=cwd, check=True, capture_output=True, text=True, env=env,
    )
    return completed.stdout.strip()


class WorktreeGitHelpersContract(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="lifecycle-wt-git-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(os.path.realpath(self.temp.name))
        self.remote = self.root / "remote.git"
        self.repo = self.root / "repo"
        self.work = self.root / "repo-feature-gh42"
        self.remote.mkdir()
        self.repo.mkdir()
        _git(self.remote, "init", "-q", "--bare")
        _git(self.repo, "init", "-q")
        _git(self.repo, "commit", "-q", "--allow-empty", "-m", "initial")
        _git(self.repo, "remote", "add", "origin", str(self.remote))
        _git(self.repo, "push", "-q", "origin", "HEAD:refs/heads/main")
        _git(self.repo, "fetch", "-q", "origin")
        _git(self.repo, "worktree", "add", "-q", "-b", "feature/gh42", str(self.work), "HEAD")

    def test_state_verdict_and_preservable_fail_closed(self):
        self.assertEqual(worktree_git.state_verdict("", "0"), (True, "nothing-to-lose"))
        self.assertEqual(
            worktree_git.state_verdict(f"{worktree_git.DEFERRED_MARKER_STATUS}\0", "0"),
            (True, "nothing-to-lose"),
        )
        self.assertEqual(
            worktree_git.state_verdict("?? stray.txt\0", "0"),
            (False, "uncommitted-changes"),
        )
        regenerable = " D src/a.ts\0D  src/b.ts\0?? node_modules/x/y.js\0?? packages/a/.turbo/log\0"
        self.assertEqual(worktree_git.state_verdict(regenerable, "0"), (True, "nothing-to-lose"))
        for dirty in (regenerable + "?? src/new.ts\0", regenerable + " M src/a.ts\0",
                      regenerable + "AD src/c.ts\0"):
            self.assertEqual(worktree_git.state_verdict(dirty, "0"), (False, "uncommitted-changes"))
        self.assertEqual(worktree_git.state_verdict(regenerable, "1"), (False, "unpushed-commits-1"))
        self.assertEqual(
            worktree_git.state_verdict("", "2"),
            (False, "unpushed-commits-2"),
        )
        self.assertEqual(
            worktree_git.state_verdict("", "bad"),
            (False, "unpushed-state-unreadable"),
        )
        self.assertTrue(worktree_git._preservable("uncommitted-changes"))
        self.assertTrue(worktree_git._preservable("unpushed-commits-3"))
        self.assertFalse(worktree_git._preservable("unpushed-commits-0"))
        self.assertFalse(worktree_git._preservable("status-unreadable"))

    def test_metadata_directory_locked_and_retire_verified(self):
        self.assertIsNone(worktree_git.metadata_directory(self.repo))
        metadata = worktree_git.metadata_directory(self.work)
        self.assertIsNotNone(metadata)
        self.assertFalse(worktree_git.locked(self.work))
        _git(self.repo, "worktree", "lock", str(self.work))
        self.assertTrue(worktree_git.locked(self.work))
        self.assertEqual(worktree_git.retire_verified(self.work), (False, "worktree-locked"))
        self.assertEqual(worktree_git.retire_verified(self.repo), (False, "not-a-linked-worktree"))
        _git(self.repo, "worktree", "unlock", str(self.work))
        self.assertEqual(worktree_git.retire_verified(self.work), (True, "retired"))
        self.assertFalse(self.work.exists())
        self.assertTrue((self.root / ".reclaim-trash").is_dir())

    def test_fingerprint_state_and_nothing_to_lose_detect_changes_and_budget(self):
        self.assertEqual(worktree_git.nothing_to_lose(self.work), (True, "nothing-to-lose"))
        first = worktree_git.fingerprint(self.work)
        self.assertIsNotNone(first)
        self.assertIsNone(worktree_git.fingerprint_state(self.work, remaining=lambda: 0))
        (self.work / "dirty.txt").write_text("x\n", encoding="utf-8")
        self.assertEqual(worktree_git.nothing_to_lose(self.work), (False, "uncommitted-changes"))
        self.assertNotEqual(worktree_git.fingerprint(self.work), first)

    def test_pr_lookups_and_detached_head_fail_closed(self):
        self.assertIsNone(worktree_git._detached_head(self.work, 30))
        _git(self.work, "checkout", "-q", "--detach", "HEAD")
        head = worktree_git._detached_head(self.work, 30)
        self.assertIsNotNone(head)

        cache: dict = {}
        payload = json.dumps([{"number": 7, "state": "MERGED", "headRefOid": head}])
        with patch.object(worktree_git, "run", return_value=(0, payload)):
            self.assertEqual(
                worktree_git._head_prs("feature/gh42", "owner/repo", cache, 30),
                [{"number": 7, "state": "MERGED", "headRefOid": head}],
            )
        commit_raw = json.dumps([
            {"number": 9, "state": "closed", "merged_at": "2026-12-01T00:00:00Z", "head": {"sha": head}},
        ])
        with patch.object(worktree_git, "run", return_value=(0, commit_raw)):
            self.assertEqual(
                worktree_git._commit_prs(head or "", "owner/repo", cache, 30),
                [{"number": 9, "state": "MERGED", "headRefOid": head}],
            )
        with patch.object(worktree_git, "run", return_value=(1, "")):
            self.assertIsNone(worktree_git._head_prs("other", "owner/repo", {}, 30))
            self.assertIsNone(worktree_git._commit_prs("a" * 40, "owner/repo", {}, 30))

    def test_references_extracts_adjacent_and_deduplicated_ids(self):
        self.assertEqual(
            unowned_evidence.references("repo-gh42-pr9001-gh42"),
            [("gh", 42), ("pr", 9001)],
        )
        self.assertEqual(unowned_evidence.references("repo-no-refs"), [])


if __name__ == "__main__":
    unittest.main()
