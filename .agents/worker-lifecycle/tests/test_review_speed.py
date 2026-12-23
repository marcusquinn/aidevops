"""Read-only cleanup review hot path stays cheap without weakening guards (GH#42538)."""

import importlib.util
import os
from pathlib import Path
import subprocess  # nosec B404 # fixed Git fixtures, explicit argv
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from worker_lifecycle import (
    cleanup, journal_archive, retirement_queue, unowned_evidence as unowned,
    wip_ref, worktree_git as host,
)
from worker_lifecycle.retirement_queue import PassSteps, review_then_retire

GENERATIONS = [f"00000000-0000-4000-8000-00000000000{n}" for n in range(1, 4)]


def _directory(test):
    temporary = tempfile.TemporaryDirectory(prefix="lifecycle-speed-")
    test.addCleanup(temporary.cleanup)
    return Path(os.path.realpath(temporary.name))


class CursorContract(unittest.TestCase):
    def setUp(self):
        self.directory = _directory(self)
        self.store = SimpleNamespace(directory=self.directory)

    def test_flush_writes_the_last_row_once_without_per_row_fsync(self):
        cursor = cleanup._Cursor(self.store)
        with patch.object(os, "fsync") as fsync:
            for generation in GENERATIONS:
                cursor.advance({"generation_id": generation})
            self.assertFalse((self.directory / "cleanup-position").exists())
            cursor.flush()
            cursor.flush()  # Nothing pending: no second write.
        self.assertEqual(fsync.call_count, 1)
        self.assertEqual((self.directory / "cleanup-position").read_text(),
                         GENERATIONS[-1] + "\n")

    def test_resumed_removal_keeps_the_cursor(self):
        cursor = cleanup._Cursor(self.store)
        cursor.advance({"generation_id": GENERATIONS[0], "resume": True})
        cursor.flush()
        self.assertFalse((self.directory / "cleanup-position").exists())

    def test_review_flushes_before_retiring_and_on_failure(self):
        events = []

        def failing(row):
            raise RuntimeError("boom")

        steps = PassSteps(
            lambda row: events.append("begin"), failing,
            lambda row, result, kind: events.append("settle"),
            lambda: events.append("flush"),
        )
        steps_ok = PassSteps(
            lambda row: events.append("begin"),
            lambda row: (events.append("examine") or {"status": "retirement-queued"}, "held"),
            lambda row, result, kind: events.append("settle"),
            lambda: events.append("flush"),
        )
        report = {"examined": 0, "never_bound_authorized": 0}
        review_then_retire([{}, {}], float("inf"), steps_ok, report)
        # Flushed once after the whole review, before the first retirement.
        self.assertEqual(events.index("flush"), 4)
        self.assertEqual(events.count("flush"), 1)
        events.clear()
        report = {"examined": 0, "never_bound_authorized": 0}
        with self.assertRaises(RuntimeError):
            review_then_retire([{}, {}], float("inf"), steps, report)
        self.assertIn("flush", events)

    def test_review_reserves_half_budget_for_retirements_when_queued(self):
        # GH#43003: finite deadline yields review at 50% once queue is non-empty.
        clock = [0.0]
        retired = []

        def monotonic():
            return clock[0]

        def examine(row):
            if retirement_queue._REVIEWING.get():
                clock[0] += 10.0
                return {"status": "retirement-queued", "id": row["id"]}, "held"
            clock[0] += 2.0
            retired.append(row["id"])
            return {"status": "retired", "id": row["id"]}, "retired"

        steps = PassSteps(lambda row: None, examine, lambda row, result, kind: None)
        report = {"examined": 0, "never_bound_authorized": 0}
        rows = [{"id": n} for n in range(10)]
        with patch.object(retirement_queue.time, "monotonic", side_effect=monotonic):
            review_then_retire(rows, 100.0, steps, report)
        self.assertEqual(report["examined"], 5)
        self.assertEqual(report["retirement_queued"], 5)
        self.assertEqual(report["retirement_deferred"], 0)
        self.assertEqual(retired, [0, 1, 2, 3, 4])

    def test_hold_only_review_keeps_full_budget_when_queue_empty(self):
        # GH#43003: empty queue continues reviewing up to the full deadline.
        clock = [0.0]

        def monotonic():
            return clock[0]

        def examine(row):
            clock[0] += 10.0
            return {"status": "held", "id": row["id"]}, "held"

        steps = PassSteps(lambda row: None, examine, lambda row, result, kind: None)
        report = {"examined": 0, "never_bound_authorized": 0}
        rows = [{"id": n} for n in range(12)]
        with patch.object(retirement_queue.time, "monotonic", side_effect=monotonic):
            review_then_retire(rows, 100.0, steps, report)
        self.assertEqual(report["examined"], 10)
        self.assertEqual(report["retirement_queued"], 0)
        self.assertEqual(report["retirement_deferred"], 0)


class AdmitIndexContract(unittest.TestCase):
    def test_cursor_writes_do_not_invalidate_the_index(self):
        directory = _directory(self)
        store = SimpleNamespace(directory=directory)
        journal_archive._ADMIT_INDEX.pop(str(directory), None)
        self.addCleanup(journal_archive._ADMIT_INDEX.pop, str(directory), None)
        real = journal_archive._build_index
        with patch.object(journal_archive, "_build_index", side_effect=real) as build:
            journal_archive._admit_index(store)
            (directory / "cleanup-position").write_text("x\n")  # Bumps directory mtime.
            journal_archive._admit_index(store)
            self.assertEqual(build.call_count, 1)
            (directory / "events-archive-1.json").write_text("{}")  # A new archive.
            journal_archive._admit_index(store)
            self.assertEqual(build.call_count, 2)


class NativeGitContract(unittest.TestCase):
    def test_resolver_runs_once_and_reclaim_uses_it(self):
        wip_ref.native_git.cache_clear()
        self.addCleanup(wip_ref.native_git.cache_clear)
        with patch.object(importlib.util, "spec_from_file_location",
                          wraps=importlib.util.spec_from_file_location) as load:
            first, second = wip_ref.native_git(), wip_ref.native_git()
            self.assertEqual(first, second)
            self.assertEqual(load.call_count, 1)
        with patch.object(host, "run", return_value=(0, "")) as run:
            host.git(Path("/tree"), "status")
        self.assertEqual(run.call_args.args[0][0], first)


class UnownedAuthorizationContract(unittest.TestCase):
    def git(self, *arguments, cwd=None):
        environment = dict(os.environ, GIT_AUTHOR_NAME="F", GIT_AUTHOR_EMAIL="f@example.invalid",
                           GIT_COMMITTER_NAME="F", GIT_COMMITTER_EMAIL="f@example.invalid")
        subprocess.run(["git", *arguments], cwd=cwd, check=True, env=environment,  # nosec B603 B607
                       capture_output=True)

    def test_state_is_judged_from_the_fingerprint_reads(self):
        root = _directory(self)
        remote, tree = root / "remote.git", root / "tree"
        self.git("init", "-q", "--bare", str(remote))
        self.git("init", "-q", str(tree))
        self.git("commit", "-q", "--allow-empty", "-m", "first", cwd=tree)
        self.git("remote", "add", "origin", str(remote), cwd=tree)
        self.git("push", "-q", "origin", "HEAD:refs/heads/main", cwd=tree)
        self.git("fetch", "-q", "origin", cwd=tree)
        real = host.run
        seen = []

        def counting(command, timeout=60):
            seen.append(command[3])
            return real(command, timeout)

        with patch.object(host, "run", side_effect=counting):
            digest, state = unowned._checked(tree)
        self.assertEqual(state, unowned.NOTHING_TO_LOSE)
        self.assertIsNotNone(digest)
        # The judging read plus the compare-and-swap read: two of each, not three.
        self.assertEqual((seen.count("status"), seen.count("rev-list")), (2, 2), seen)


if __name__ == "__main__":
    unittest.main()
