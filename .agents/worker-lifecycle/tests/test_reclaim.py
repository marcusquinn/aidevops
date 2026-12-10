#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Fixture-only reclaim evidence tests: every incomplete signal must refuse removal."""

import json
import os
from pathlib import Path
import shutil
import subprocess  # nosec B404 -- fixed offline Git fixtures only.
import sys
import tempfile
import time
import unittest
from unittest import mock
from uuid import uuid4

LIFECYCLE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(LIFECYCLE))
GIT = shutil.which("git")
if not GIT:
    raise RuntimeError("Git is required for fixture verification")

from worker_lifecycle.reclaim import archive as archive_stage  # noqa: E402
from worker_lifecycle.reclaim import decision  # noqa: E402
from worker_lifecycle.reclaim import delivered  # noqa: E402
from worker_lifecycle.reclaim import evidence as collector  # noqa: E402
from worker_lifecycle.reclaim import host  # noqa: E402
from worker_lifecycle.reclaim import owners as owners_module  # noqa: E402
from worker_lifecycle.reclaim import progress  # noqa: E402
from worker_lifecycle.reclaim import review  # noqa: E402
from worker_lifecycle.reclaim import sweep as reclaim  # noqa: E402
from worker_lifecycle.reclaim import trash as trash_module  # noqa: E402
from worker_lifecycle.runtime import adapter_for  # noqa: E402
from worker_lifecycle.storage import LifecycleRegistry  # noqa: E402

SLUG = "fixture/repo"
ORIGIN = f"git@github.com:{SLUG}.git"
GIT_TIMEOUT = 60


def git(path, *arguments):
    return subprocess.run([GIT, "-C", str(path), *arguments], check=True,  # nosec B603
                          capture_output=True, text=True, timeout=GIT_TIMEOUT)


def no_owner(path):
    return None


def owner_reporting(reason):
    return lambda path: reason


class ReferenceTests(unittest.TestCase):
    def test_extracts_issue_and_pull_request_numbers(self):
        self.assertEqual(collector.references("repo-feature-auto-20261112-gh22419"),
                         [("gh", 22419)])
        self.assertEqual(collector.references("repo-pr36801-ci-repair-abc"), [("pr", 36801)])

    def test_extracts_adjacent_references_sharing_a_separator(self):
        self.assertEqual(collector.references("repo-gh42-pr9001"),
                         [("gh", 42), ("pr", 9001)])

    def test_extracts_single_digit_references(self):
        self.assertEqual(collector.references("repo-gh7"), [("gh", 7)])

    def test_reports_no_reference_when_name_encodes_none(self):
        self.assertEqual(collector.references("repo-manual-investigation"), [])

    def test_ignores_digits_that_merely_follow_letters(self):
        self.assertEqual(collector.references("sprint2-release"), [])


class RepositoryTests(unittest.TestCase):
    def test_accepts_github_remotes_only(self):
        self.assertIsNotNone(collector.REMOTE_SLUG.search(ORIGIN))
        self.assertIsNotNone(collector.REMOTE_SLUG.search(f"https://github.com/{SLUG}"))
        self.assertIsNone(collector.REMOTE_SLUG.search(f"git@gitlab.example:{SLUG}.git"))


class GitFixture(unittest.TestCase):
    """A bare origin, a canonical clone and one finished linked worktree."""

    def setUp(self):
        # Keep user signing, hooks, templates, URL rewrites and inherited Git
        # selectors out of both fixture setup and the production probes it runs.
        environment = {key: value for key, value in os.environ.items()
                       if not key.startswith("GIT_")}
        environment.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
                           GIT_TERMINAL_PROMPT="0")
        isolated = mock.patch.dict(os.environ, environment, clear=True)
        isolated.start()
        self.addCleanup(isolated.stop)
        self.root = Path(tempfile.mkdtemp(prefix="reclaim-fixture-")).resolve()
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        self.origin = self.root / "origin.git"
        git(self.root, "init", "--bare", "-q", str(self.origin))
        self.canonical = self.root / "repo"
        git(self.root, "clone", "-q", str(self.origin), str(self.canonical))
        git(self.canonical, "config", "user.email", "fixture@example.invalid")
        git(self.canonical, "config", "user.name", "Fixture")
        (self.canonical / "README.md").write_text("fixture\n", encoding="utf-8")
        git(self.canonical, "add", "README.md")
        git(self.canonical, "commit", "-qm", "fixture: initial")
        git(self.canonical, "push", "-q", "origin", "HEAD:refs/heads/main")
        git(self.canonical, "fetch", "-q", "origin")
        # Rewrite the remote only after fetching: the slug the pass reads must look
        # like GitHub, while the fixture itself must stay a local path to clone from.
        git(self.canonical, "config", "remote.origin.url", ORIGIN)
        self.worktree = self.add_worktree("repo-gh4242")
        self.finished = {("gh", 4242, SLUG): (True, "issue-4242-closed")}

    def add_worktree(self, name):
        path = self.root / name
        git(self.canonical, "worktree", "add", "-q", "--detach", str(path), "HEAD")
        return path

    def decide(self, path=None, owner=no_owner, cache=None):
        return collector.evidence(path or self.worktree, owner,
                                  self.finished if cache is None else cache)


class EvidenceTests(GitFixture):
    def test_authorizes_finished_clean_and_pushed_worktree(self):
        verdict = self.decide()
        self.assertTrue(verdict["authorized"], verdict)
        self.assertEqual(verdict["reason"], "work-finished")

    def test_refuses_without_owner_observation(self):
        verdict = self.decide(owner=None)
        self.assertFalse(verdict["authorized"])
        self.assertEqual(verdict["reason"], "owner-observation-unavailable")

    def test_refuses_a_path_that_is_not_a_worktree(self):
        plain = self.root / "plain-gh4242"
        plain.mkdir()
        self.assertEqual(self.decide(path=plain)["reason"], "not-a-linked-worktree")

    def test_refuses_a_main_checkout(self):
        # A main checkout has a .git directory, so it must never be a candidate.
        self.assertEqual(self.decide(path=self.canonical)["reason"],
                         "not-a-linked-worktree")

    def test_refuses_a_locked_worktree(self):
        git(self.canonical, "worktree", "lock", str(self.worktree))
        self.assertEqual(self.decide()["reason"], "worktree-locked")

    def test_refuses_a_symlinked_candidate(self):
        link = self.root / "linked-gh4242"
        link.symlink_to(self.worktree)
        self.assertEqual(self.decide(path=link)["reason"], "symlinked-path")

    def test_refuses_when_the_name_encodes_no_reference(self):
        unnamed = self.add_worktree("repo-manual")
        # A detached tree with no associated pull request stays unknown (GH#41454).
        self.finished[("commit", self.head_oid(unnamed), SLUG)] = []
        self.assertEqual(self.decide(path=unnamed)["reason"], "reference-unknown")

    def branch_worktree(self, branch="feature/nameless"):
        path = self.root / "repo-manual-branch"
        git(self.canonical, "worktree", "add", "-q", "-b", branch, str(path), "HEAD")
        return path

    def head_oid(self, path):
        return git(path, "rev-parse", "HEAD").stdout.strip()

    def decide_branch(self, prs, path=None, branch="feature/nameless"):
        path = path or self.branch_worktree(branch)
        cache = {("head", branch, SLUG): prs}
        return self.decide(path=path, cache=cache)

    def pr(self, path, number=7, state="MERGED"):
        return {"number": number, "state": state, "headRefOid": self.head_oid(path)}

    def test_authorizes_a_nameless_worktree_whose_branch_merged(self):
        path = self.branch_worktree()
        verdict = self.decide_branch([self.pr(path)], path=path)
        self.assertTrue(verdict["authorized"], verdict)
        self.assertEqual(verdict["reason"], "work-finished")
        self.assertEqual(verdict["references"], ["pr7"])

    def test_branch_reference_refuses_open_closed_and_mixed(self):
        path = self.branch_worktree()
        for prs, reason in (
            ([self.pr(path, state="OPEN")], "pr-7-open"),
            ([self.pr(path, state="CLOSED")], "pr-7-closed"),
            ([self.pr(path), self.pr(path, 8, "OPEN")], "pr-8-open"),
        ):
            verdict = self.decide_branch(prs, path=path)
            self.assertFalse(verdict["authorized"], prs)
            self.assertEqual(verdict["reason"], reason)

    def test_branch_reference_refuses_head_ahead_of_the_merged_head(self):
        path = self.branch_worktree()
        merged = self.pr(path)
        git(path, "config", "user.email", "fixture@example.invalid")
        git(path, "config", "user.name", "Fixture")
        (path / "later.txt").write_text("after merge\n", encoding="utf-8")
        git(path, "add", "later.txt")
        git(path, "commit", "-qm", "fixture: after merge")
        verdict = self.decide_branch([merged], path=path)
        self.assertFalse(verdict["authorized"])
        self.assertEqual(verdict["reason"], "head-ahead-of-merged-pr")

    def test_branch_reference_refuses_lookup_failure_and_empty_result(self):
        path = self.branch_worktree()
        self.assertEqual(self.decide_branch(None, path=path)["reason"],
                         "reference-lookup-unavailable")
        self.assertEqual(self.decide_branch([], path=path)["reason"], "reference-unknown")

    def test_branch_reference_refuses_default_branch_names(self):
        # The canonical clone already holds its own default branch checked out.
        for branch in ("develop",):
            path = self.root / f"repo-manual-{branch}"
            git(self.canonical, "worktree", "add", "-q", "-b", branch, str(path), "HEAD")
            verdict = self.decide_branch([self.pr(path)], path=path, branch=branch)
            self.assertEqual(verdict["reason"], "reference-unknown")

    def test_name_reference_skips_the_branch_lookup(self):
        path = self.branch_worktree()
        git(self.canonical, "worktree", "move", str(path), str(self.root / "repo-gh4242-b"))
        verdict = self.decide(path=self.root / "repo-gh4242-b",
                              cache={("gh", 4242, SLUG): (True, "issue-4242-closed")})
        self.assertTrue(verdict["authorized"], verdict)
        self.assertEqual(verdict["references"], ["gh4242"])

    def test_refuses_a_remote_outside_github(self):
        git(self.canonical, "config", "remote.origin.url", f"git@gitlab.example:{SLUG}.git")
        self.assertEqual(self.decide()["reason"], "repository-unknown")

    def test_refuses_while_the_issue_remains_open(self):
        verdict = self.decide(cache={("gh", 4242, SLUG): (False, "issue-4242-open")})
        self.assertFalse(verdict["authorized"])
        self.assertEqual(verdict["reason"], "issue-4242-open")

    def test_refuses_every_reference_a_name_encodes(self):
        both = self.add_worktree("repo-pr9001-gh4242")
        cache = dict(self.finished)
        cache[("pr", 9001, SLUG)] = (False, "pr-9001-closed")
        self.assertEqual(self.decide(path=both, cache=cache)["reason"], "pr-9001-closed")

    def test_refuses_while_a_registered_owner_is_alive(self):
        self.assertEqual(self.decide(owner=owner_reporting("owner-alive"))["reason"],
                         "owner-alive")

    def test_refuses_when_ownership_is_unreadable(self):
        for reason in ("owner-unobservable", "owner-not-enrolled",
                       "owner-registry-unreadable"):
            self.assertEqual(self.decide(owner=owner_reporting(reason))["reason"], reason)

    def test_reads_owners_only_for_finished_work(self):
        asked = []
        cache = {("gh", 4242, SLUG): (False, "issue-4242-open")}
        self.decide(owner=asked.append, cache=cache)
        self.assertEqual(asked, [])

    def worktree_idle(self, name, idle=review.IDLE_SECONDS + 60):
        """Add a worktree whose Git HEAD and index were last touched ``idle`` ago."""
        tree = self.add_worktree(name)
        metadata = host.metadata_directory(tree)
        self.assertIsNotNone(metadata)
        moment = time.time() - idle
        for entry in ("HEAD", "index"):
            if (metadata / entry).exists():
                os.utime(metadata / entry, (moment, moment))
        return tree

    OPEN_REVIEW = {("pr", 9001, SLUG): (False, "pr-9001-open")}

    def test_authorizes_an_idle_review_tree_of_an_open_pull_request(self):
        tree = self.worktree_idle("repo-pr9001-review-fixture")
        verdict = self.decide(path=tree, cache=self.OPEN_REVIEW)
        self.assertTrue(verdict["authorized"], verdict)
        self.assertEqual(verdict["reason"], "review-idle")

    def test_dirty_idle_review_tree_is_refused_not_archived(self):
        # Its PR is still open, so local state is not finished work to preserve.
        tree = self.worktree_idle("repo-pr9001-review-fixture")
        (tree / "notes.md").write_text("local\n", encoding="utf-8")
        verdict = self.decide(path=tree, cache=self.OPEN_REVIEW)
        self.assertFalse(verdict["finished"], verdict)
        self.assertEqual(decision.classify(verdict), (decision.REFUSE, "uncommitted-changes"))

    def test_dirty_aged_review_tree_is_archived(self):
        # GH#41686: after 30 quiet days the idle label gives way to aged-idle.
        tree = self.worktree_idle("repo-pr9001-review-fixture",
                                  idle=review.AGED_IDLE_SECONDS + 60)
        (tree / "notes.md").write_text("local\n", encoding="utf-8")
        verdict = self.decide(path=tree, cache=self.OPEN_REVIEW)
        self.assertTrue(verdict["finished"], verdict)
        self.assertEqual(decision.classify(verdict), (decision.ARCHIVE, "uncommitted-changes"))
        (tree / "notes.md").unlink()
        self.assertEqual(self.decide(path=tree, cache=self.OPEN_REVIEW)["reason"], "aged-idle")

    def test_refuses_a_recently_active_review_tree(self):
        tree = self.worktree_idle("repo-pr9001-review-fixture", idle=60)
        self.assertEqual(self.decide(path=tree, cache=self.OPEN_REVIEW)["reason"],
                         "pr-9001-open")

    def test_refuses_an_idle_review_tree_with_a_live_owner(self):
        tree = self.worktree_idle("repo-pr9001-review-fixture")
        verdict = self.decide(path=tree, cache=self.OPEN_REVIEW,
                              owner=owner_reporting("owner-alive"))
        self.assertEqual(verdict["reason"], "owner-alive")

    def test_refuses_an_idle_review_tree_with_unknown_pull_request_state(self):
        tree = self.worktree_idle("repo-pr9001-review-fixture")
        verdict = self.decide(path=tree, cache={("pr", 9001, SLUG): (False, "pr-9001-none")})
        self.assertEqual(verdict["reason"], "pr-9001-none")

    OPEN_ISSUE = {("gh", 4242, SLUG): (False, "issue-4242-open")}
    WORKER = "repo-feature-auto-20261114-023500-gh4242"

    def test_authorizes_an_idle_worker_tree_of_an_open_issue(self):
        tree = self.worktree_idle(self.WORKER, idle=review.WORKER_IDLE_SECONDS + 60)
        verdict = self.decide(path=tree, cache=self.OPEN_ISSUE)
        self.assertTrue(verdict["authorized"], verdict)
        self.assertEqual(verdict["reason"], "worker-idle")

    def test_refuses_a_worker_tree_idle_under_six_hours(self):
        tree = self.worktree_idle(self.WORKER, idle=review.IDLE_SECONDS + 60)
        self.assertEqual(self.decide(path=tree, cache=self.OPEN_ISSUE)["reason"],
                         "issue-4242-open")

    def test_idle_worker_tree_removal_recheck_refuses_when_active(self):
        tree = self.worktree_idle(self.WORKER, idle=60)
        self.assertEqual(review.idle_verifier("worker-idle")(tree), (False, "worker-active"))

    def test_authorizes_an_idle_unreferenced_tree_only_after_72_hours(self):
        name = "repo-feature-auto-20261114-023500-4321"
        tree = self.worktree_idle(name, idle=review.UNREFERENCED_IDLE_SECONDS + 60)
        verdict = self.decide(path=tree)
        self.assertTrue(verdict["authorized"], verdict)
        self.assertEqual(verdict["reason"], "unreferenced-idle")
        recent = self.worktree_idle("repo-feature-auto-20261114-023501-4322",
                                    idle=review.WORKER_IDLE_SECONDS + 60)
        self.assertEqual(self.decide(path=recent)["reason"], "reference-unknown")

    def decide_pressured(self, path, cache=None, owner=no_owner, mode=review.PRESSURE):
        return collector.evidence(path, owner, self.OPEN_ISSUE if cache is None else cache,
                                  idle_mode=mode)

    def test_pressure_reclaims_an_idle_worker_tree_after_the_short_window(self):
        # GH#41728: open issue, nothing to lose, idle past 30 minutes but not 6 hours.
        tree = self.worktree_idle(self.WORKER, idle=review.PRESSURE_WORKER_IDLE_SECONDS + 60)
        self.assertEqual(self.decide(path=tree, cache=self.OPEN_ISSUE)["reason"],
                         "issue-4242-open")
        verdict = self.decide_pressured(tree)
        self.assertTrue(verdict["authorized"], verdict)
        self.assertEqual(verdict["reason"], "worker-idle")
        self.assertEqual(review.idle_verifier("worker-idle", review.PRESSURE)(tree),
                         (True, "nothing-to-lose"))
        self.assertEqual(review.idle_verifier("worker-idle")(tree), (False, "worker-active"))

    def test_pressure_shortens_review_and_unreferenced_windows(self):
        review_tree = self.worktree_idle("repo-pr9001-review-fixture",
                                         idle=review.PRESSURE_IDLE_SECONDS + 60)
        self.assertEqual(self.decide_pressured(review_tree, cache=self.OPEN_REVIEW)["reason"],
                         "review-idle")
        unreferenced = self.worktree_idle("repo-feature-auto-20261114-023500-4321",
                                          idle=review.PRESSURE_UNREFERENCED_IDLE_SECONDS + 60)
        self.assertEqual(self.decide(path=unreferenced)["reason"], "reference-unknown")
        self.assertEqual(self.decide_pressured(unreferenced, cache={})["reason"],
                         "unreferenced-idle")

    def test_pressure_still_refuses_a_recently_active_worker_tree(self):
        tree = self.worktree_idle(self.WORKER, idle=60)
        self.assertEqual(self.decide_pressured(tree)["reason"], "issue-4242-open")
        self.assertEqual(review.idle_verifier("worker-idle", review.PRESSURE)(tree),
                         (False, "worker-active"))

    def test_pressure_never_weakens_owner_lock_or_nothing_to_lose(self):
        tree = self.worktree_idle(self.WORKER, idle=review.PRESSURE_WORKER_IDLE_SECONDS + 60)
        self.assertEqual(self.decide_pressured(tree, owner=owner_reporting("owner-alive"))["reason"],
                         "owner-alive")
        (tree / "notes.md").write_text("local\n", encoding="utf-8")
        verdict = self.decide_pressured(tree)
        self.assertFalse(verdict["authorized"], verdict)
        self.assertEqual(decision.classify(verdict), (decision.REFUSE, "uncommitted-changes"))
        (tree / "notes.md").unlink()
        git(self.canonical, "worktree", "lock", str(tree))
        self.assertEqual(self.decide_pressured(tree)["reason"], "worktree-locked")

    def test_pressure_refuses_unpushed_work(self):
        tree = self.add_worktree(self.WORKER)
        git(tree, "commit", "-q", "--allow-empty", "-m", "fixture: local only")
        metadata = host.metadata_directory(tree)
        moment = time.time() - review.PRESSURE_WORKER_IDLE_SECONDS - 60
        for entry in ("HEAD", "index"):
            if (metadata / entry).exists():
                os.utime(metadata / entry, (moment, moment))
        verdict = self.decide_pressured(tree)
        self.assertFalse(verdict["authorized"], verdict)
        self.assertTrue(verdict["reason"].startswith(delivered.UNPUSHED), verdict)

    def test_unknown_idle_mode_keeps_the_normal_windows(self):
        tree = self.worktree_idle(self.WORKER, idle=review.PRESSURE_WORKER_IDLE_SECONDS + 60)
        for mode in ("", "PRESSURE", "unknown", None):
            self.assertEqual(review.idle_mode(mode), review.NORMAL)
            self.assertEqual(self.decide_pressured(tree, mode=mode)["reason"], "issue-4242-open")
        self.assertEqual(review.idle_windows(), {"review-idle": review.IDLE_SECONDS,
                                                 "worker-idle": review.WORKER_IDLE_SECONDS,
                                                 "unreferenced-idle":
                                                     review.UNREFERENCED_IDLE_SECONDS})
        self.assertEqual(review.AGED.window(review.PRESSURE), review.AGED_IDLE_SECONDS)

    def test_arguments_and_receipt_report_the_effective_idle_mode(self):
        self.assertEqual(reclaim.parse_arguments(["--idle-mode", "pressure"]).idle_mode,
                         review.PRESSURE)
        self.assertEqual(reclaim.parse_arguments(["--idle-mode", "bogus"]).idle_mode,
                         review.NORMAL)
        self.assertEqual(reclaim.parse_arguments([]).idle_mode, review.NORMAL)
        self.assertEqual(reclaim.new_receipt(self.root, dry_run=True)["idle_mode"], review.NORMAL)
        receipt = reclaim.new_receipt(self.root, dry_run=True, mode=review.PRESSURE)
        self.assertEqual(receipt["idle_mode"], review.PRESSURE)
        self.assertEqual(receipt["idle_windows"], {
            "review-idle": review.PRESSURE_IDLE_SECONDS,
            "worker-idle": review.PRESSURE_WORKER_IDLE_SECONDS,
            "unreferenced-idle": review.PRESSURE_UNREFERENCED_IDLE_SECONDS})

    AGED_IDLE = review.AGED_IDLE_SECONDS + 60

    def aged_unnamed(self, idle=AGED_IDLE):
        """A detached tree that no name or pull request references, quiet ``idle``."""
        tree = self.worktree_idle("repo-manual", idle=idle)
        self.finished[("commit", self.head_oid(tree), SLUG)] = []
        return tree

    def test_authorizes_an_aged_tree_whatever_its_reference(self):
        # GH#41686: unlisted shapes used to refuse reference-unknown forever.
        verdict = self.decide(path=self.aged_unnamed())
        self.assertTrue(verdict["authorized"], verdict)
        self.assertEqual(verdict["reason"], "aged-idle")
        planned = self.worktree_idle("repo-gh4242-plan", idle=self.AGED_IDLE)
        for state in ("issue-4242-open", "issue-4242-none"):
            verdict = self.decide(path=planned, cache={("gh", 4242, SLUG): (False, state)})
            self.assertEqual((verdict["authorized"], verdict["reason"]),
                             (True, "aged-idle"), state)

    def test_dirty_aged_tree_is_archived_not_refused(self):
        tree = self.aged_unnamed()
        (tree / "notes.md").write_text("local\n", encoding="utf-8")
        verdict = self.decide(path=tree)
        self.assertTrue(verdict["finished"], verdict)
        self.assertEqual(decision.classify(verdict), (decision.ARCHIVE, "uncommitted-changes"))

    def test_tree_quiet_under_thirty_days_keeps_its_reference_refusal(self):
        tree = self.aged_unnamed(idle=review.AGED_IDLE_SECONDS - 86400)
        self.assertEqual(self.decide(path=tree)["reason"], "reference-unknown")
        planned = self.worktree_idle("repo-gh4242-plan", idle=review.AGED_IDLE_SECONDS - 86400)
        self.assertEqual(self.decide(path=planned, cache=self.OPEN_ISSUE)["reason"],
                         "issue-4242-open")

    def test_aged_tree_still_refuses_owners_locks_and_foreign_remotes(self):
        tree = self.aged_unnamed()
        for reason in ("owner-alive", "owner-unobservable", "owner-registry-unreadable"):
            self.assertEqual(self.decide(path=tree, owner=owner_reporting(reason))["reason"],
                             reason)
        git(self.canonical, "worktree", "lock", str(tree))
        self.assertEqual(self.decide(path=tree)["reason"], "worktree-locked")
        git(self.canonical, "worktree", "unlock", str(tree))
        git(self.canonical, "config", "remote.origin.url", f"git@gitlab.example:{SLUG}.git")
        self.assertEqual(self.decide(path=tree)["reason"], "repository-unknown")

    def test_aged_removal_recheck_refuses_when_active(self):
        self.assertEqual(review.idle_verifier("aged-idle")(self.aged_unnamed()),
                         (True, "nothing-to-lose"))
        active = self.worktree_idle("repo-manual-active", idle=60)
        self.assertEqual(review.idle_verifier("aged-idle")(active), (False, "aged-active"))

    def test_aged_tree_never_enrolled_is_authorized(self):
        # A never-enrolled tree has no registered run, like one whose runs ended.
        not_enrolled = owner_reporting("owner-not-enrolled")
        verdict = self.decide(path=self.aged_unnamed(), owner=not_enrolled)
        self.assertEqual((verdict["authorized"], verdict["reason"], verdict["aged"]),
                         (True, "aged-idle", True), verdict)

    def test_young_tree_never_enrolled_still_refuses(self):
        tree = self.worktree_idle("repo-gh4242-young", idle=review.AGED_IDLE_SECONDS - 86400)
        verdict = self.decide(path=tree, owner=owner_reporting("owner-not-enrolled"),
                              cache={("gh", 4242, SLUG): (True, "issue-4242-closed")})
        self.assertEqual((verdict["authorized"], verdict["reason"], verdict["aged"]),
                         (False, "owner-not-enrolled", False), verdict)

    def test_never_enrolled_removal_recheck_refuses_once_active(self):
        check = review.aged_owner(owner_reporting("owner-not-enrolled"))
        tree = self.aged_unnamed()
        self.assertIsNone(check(tree))
        active = self.worktree_idle("repo-manual-active", idle=60)
        self.assertEqual(check(active), "owner-not-enrolled")
        self.assertEqual(review.aged_owner(owner_reporting("owner-alive"))(tree), "owner-alive")
        # Any outcome that passes is re-checked for age, ended runs included.
        self.assertIsNone(review.aged_owner(no_owner)(tree))
        self.assertEqual(review.aged_owner(no_owner)(active), "aged-active")

    def test_live_observation_only_run_blocks_an_unenrolled_tree(self):
        # launch._run_observed binds a run to the path without enrolling it.
        store = LifecycleRegistry.initialize(self.root / "state")
        adapter = adapter_for(store.installation_id())
        owners = owners_module.RegisteredOwners(store, adapter)
        tree = self.aged_unnamed()
        self.assertEqual(owners(tree), "owner-not-enrolled")
        store.register_attempt(str(uuid4()), adapter.capture(os.getpid()), str(uuid4()),
                               str(tree.resolve(strict=True)))
        self.assertEqual(owners(tree), "owner-alive")
        verdict = self.decide(path=tree, owner=owners)
        self.assertEqual((verdict["authorized"], verdict["reason"]), (False, "owner-alive"))

    def test_open_pull_request_still_refuses_outside_review_trees(self):
        tree = self.worktree_idle("repo-pr9001-ci-repair-fixture")
        self.assertEqual(self.decide(path=tree, cache=self.OPEN_REVIEW)["reason"],
                         "pr-9001-open")

    def test_review_exception_follows_the_trees_own_pull_request_only(self):
        # An open issue earlier in the name must not stand in for PR 9001's state.
        tree = self.worktree_idle("repo-gh4242-pr9001-review-fixture")
        cache = {("gh", 4242, SLUG): (False, "issue-4242-open"),
                 ("pr", 9001, SLUG): (False, "pr-9001-none")}
        self.assertEqual(self.decide(path=tree, cache=cache)["reason"], "issue-4242-open")
        own = self.worktree_idle("repo-pr9001-review-gh4242-fixture")
        self.assertEqual(self.decide(path=own, cache=cache)["reason"], "pr-9001-none")

    def test_refuses_uncommitted_changes(self):
        (self.worktree / "README.md").write_text("edited\n", encoding="utf-8")
        self.assertEqual(self.decide()["reason"], "uncommitted-changes")

    def test_refuses_untracked_files(self):
        (self.worktree / "notes.md").write_text("local\n", encoding="utf-8")
        self.assertEqual(self.decide()["reason"], "uncommitted-changes")

    def test_authorizes_when_only_the_cleanup_deferred_marker_is_untracked(self):
        marker = self.worktree / ".agents" / ".full-loop-cleanup-deferred"
        marker.parent.mkdir(exist_ok=True)
        marker.write_text("deferred\n", encoding="utf-8")
        self.assertEqual(self.decide()["reason"], "work-finished")

    def test_refuses_the_marker_alongside_another_untracked_file(self):
        marker = self.worktree / ".agents" / ".full-loop-cleanup-deferred"
        marker.parent.mkdir(exist_ok=True)
        marker.write_text("deferred\n", encoding="utf-8")
        (self.worktree / "notes.md").write_text("local\n", encoding="utf-8")
        self.assertEqual(self.decide()["reason"], "uncommitted-changes")

    def test_refuses_a_tracked_modification_of_the_marker_path(self):
        marker = self.worktree / ".agents" / ".full-loop-cleanup-deferred"
        marker.parent.mkdir(exist_ok=True)
        marker.write_text("deferred\n", encoding="utf-8")
        git(self.worktree, "add", "-f", str(marker))
        self.assertEqual(self.decide()["reason"], "uncommitted-changes")

    def test_refuses_untracked_files_hidden_by_configuration(self):
        git(self.worktree, "config", "status.showUntrackedFiles", "no")
        (self.worktree / "notes.md").write_text("local\n", encoding="utf-8")
        self.assertEqual(self.decide()["reason"], "uncommitted-changes")

    def test_refuses_unpushed_commits(self):
        (self.worktree / "README.md").write_text("changed\n", encoding="utf-8")
        git(self.worktree, "add", "README.md")
        git(self.worktree, "commit", "-qm", "fixture: unpushed")
        self.assertEqual(self.decide()["reason"], "unpushed-commits-1")

    def test_ignores_an_inherited_git_directory_variable(self):
        # An inherited GIT_DIR would otherwise answer every question from another
        # checkout, reporting a dirty candidate as clean.
        (self.worktree / "notes.md").write_text("local\n", encoding="utf-8")
        previous = os.environ.get("GIT_DIR")
        os.environ["GIT_DIR"] = str(self.origin)
        self.addCleanup(lambda: os.environ.pop("GIT_DIR", None) if previous is None
                        else os.environ.__setitem__("GIT_DIR", previous))
        self.assertEqual(self.decide()["reason"], "uncommitted-changes")

    def test_refuses_a_main_checkout_with_a_separate_git_directory(self):
        # --separate-git-dir gives a main checkout the same .git file shape, so only
        # registration distinguishes it from a linked worktree.
        separate = self.root / "separate-gh4242"
        git(self.root, "init", "-q", "--separate-git-dir",
            str(self.root / "separate.git"), str(separate))
        self.assertEqual(self.decide(path=separate)["reason"], "not-a-linked-worktree")
        removed, detail = host.remove(separate, host.nothing_to_lose, no_owner)
        self.assertFalse(removed)
        self.assertEqual(detail, "not-a-linked-worktree")
        self.assertTrue(separate.exists())

    def test_accepts_relative_worktree_links_from_another_directory(self):
        # Git resolves both pointers relatively; judgement must not depend on cwd.
        metadata = host.metadata_directory(self.worktree)
        self.assertIsNotNone(metadata)
        marker = self.worktree / ".git"
        relative_back = os.path.relpath(marker, metadata)
        (metadata / "gitdir").write_text(f"{relative_back}\n", encoding="utf-8")
        marker.write_text(f"gitdir: {os.path.relpath(metadata, self.worktree)}\n",
                          encoding="utf-8")
        origin = Path.cwd()
        try:
            os.chdir(self.root)
            self.assertEqual(host.metadata_directory(self.worktree), metadata)
            self.assertEqual(self.decide()["reason"], "work-finished")
        finally:
            os.chdir(origin)

    def test_removal_refuses_a_locked_worktree(self):
        git(self.canonical, "worktree", "lock", str(self.worktree))
        removed, detail = host.remove(self.worktree, host.nothing_to_lose, no_owner)
        self.assertFalse(removed)
        self.assertEqual(detail, "worktree-locked")
        self.assertTrue(self.worktree.exists())

    def test_removes_an_authorized_worktree(self):
        removed, detail = host.remove(self.worktree, host.nothing_to_lose, no_owner)
        self.assertTrue(removed, detail)
        self.assertFalse(self.worktree.exists())

    def test_removal_trashes_in_constant_time_and_the_reaper_deletes(self):
        # GH#41612: rename into the trash and deregister at once; delete later.
        removed, detail = host.remove(self.worktree, host.nothing_to_lose, no_owner)
        self.assertEqual((removed, detail), (True, "removed"))
        trash = self.root / trash_module.TRASH_NAME
        self.assertEqual(len(list(trash.iterdir())), 1)
        listed = git(self.canonical, "worktree", "list", "--porcelain").stdout
        self.assertNotIn(str(self.worktree), listed)
        self.assertNotIn(trash, progress.listing(self.root))
        outside = self.root / "outside"
        outside.mkdir()
        (outside / "keep.txt").write_text("keep\n", encoding="utf-8")
        (next(trash.iterdir()) / "link").symlink_to(outside, target_is_directory=True)
        # GH#42504: a fresh entry stays restorable for the grace period.
        receipt = trash_module.reap(self.root)
        self.assertEqual((receipt["reaped"], receipt["deferred_grace"]), (0, 1), receipt)
        receipt = trash_module.reap(self.root, grace_seconds=0)
        self.assertEqual((receipt["reaped"], receipt["failed"]), (1, 0), receipt)
        self.assertEqual(list(trash.iterdir()), [])
        self.assertTrue((outside / "keep.txt").exists())

    def test_orphan_quarantine_is_never_a_candidate(self):
        # GH#41708: pulse cleanup parks leftovers in <base>/_orphan.
        quarantine = self.root / trash_module.ORPHAN_QUARANTINE_NAME
        (quarantine / "aidevops-orphan-cleanup-20200101T000000Z").mkdir(parents=True)
        self.assertNotIn(quarantine, progress.listing(self.root))
        self.assertIn(self.worktree, progress.listing(self.root))

    def test_retirement_containers_are_never_judged(self):
        # GH#41958: private retirement containers belong to the registry path; judging
        # them reported `not-a-linked-worktree` refusals for every one.
        def dry_run():
            result = subprocess.run(  # nosec B603
                [sys.executable, "-E", "-s", "-B", str(LIFECYCLE / "worktree-reclaim.py"),
                 "--base-dir", str(self.root), "--state-dir", str(self.root / "no-registry"),
                 "--budget-seconds", "30"],
                check=True, capture_output=True, text=True, timeout=90)
            return json.loads(result.stdout)

        baseline = dry_run()
        for name in (".lifecycle-retire-empty", ".legacy-retire-empty"):
            (self.root / name).mkdir()
        (self.root / ".lifecycle-retire-held" / "tree").mkdir(parents=True)
        receipt = dry_run()
        self.assertEqual(receipt["scanned"], baseline["scanned"], receipt)
        self.assertEqual(receipt["refused"], baseline["refused"], receipt)
        self.assertTrue((self.root / ".lifecycle-retire-held" / "tree").is_dir())

    def test_refuses_removal_when_an_owner_appeared_after_judgement(self):
        removed, detail = host.remove(self.worktree, host.nothing_to_lose,
                                      owner_reporting("owner-alive"))
        self.assertFalse(removed)
        self.assertEqual(detail, "owners-appeared")
        self.assertTrue(self.worktree.exists())

    def test_refuses_removal_when_state_changed_after_judgement(self):
        (self.worktree / "notes.md").write_text("late\n", encoding="utf-8")
        removed, detail = host.remove(self.worktree, host.nothing_to_lose, no_owner)
        self.assertFalse(removed)
        self.assertEqual(detail, "changed-uncommitted-changes")
        self.assertTrue(self.worktree.exists())

    def test_unreadable_registry_refuses_every_candidate(self):
        result = subprocess.run(  # nosec B603
            [sys.executable, "-E", "-s", "-B", str(LIFECYCLE / "worktree-reclaim.py"),
             "--base-dir", str(self.root), "--state-dir", str(self.root / "no-registry"),
             "--apply", "--budget-seconds", "30"],
            check=True, capture_output=True, text=True, timeout=90)
        # An unreadable registry refuses every candidate, even with --apply.
        receipt = json.loads(result.stdout)
        self.assertEqual(receipt["owner_observation"], "unavailable")
        self.assertEqual(receipt["residual_risk"], "unregistered-processes-unobserved")
        self.assertEqual(receipt["removed"], 0)
        self.assertTrue(self.worktree.exists())


class StoreOwner:
    """A registered-owner check with no live owner, backed by a real registry."""

    def __init__(self, store):
        self.store = store

    def __call__(self, path):
        return None


class NotEnrolledOwner(StoreOwner):
    """A real registry that has never enrolled the tree (GH#41686)."""

    def __call__(self, path):
        return "owner-not-enrolled"


def age(tree, idle=review.AGED_IDLE_SECONDS + 60):
    """Backdate a worktree's Git HEAD and index so it reads as quiet for ``idle``."""
    metadata = host.metadata_directory(tree)
    moment = time.time() - idle
    for entry in ("HEAD", "index"):
        if (metadata / entry).exists():
            os.utime(metadata / entry, (moment, moment))


class DecisionTests(GitFixture):
    """Three-way decision, fingerprint CAS and journaled authorization (GH#38348)."""

    def setUp(self):
        super().setUp()
        self.store = LifecycleRegistry.initialize(self.root / "state")

    def a_pass(self, *, apply_removal=True, owner=None):
        return reclaim.Pass(owner=owner if owner is not None else StoreOwner(self.store),
                            apply_removal=apply_removal,
                            deadline=time.monotonic() + 120, finished=dict(self.finished))

    def reclaim_events(self):
        with self.store.connection() as connection:
            return [row[0] for row in connection.execute(
                "SELECT json_extract(payload,'$.type') FROM events WHERE "
                "json_extract(payload,'$.type') LIKE 'reclaim-%' ORDER BY sequence")]

    def test_classifies_remove_archive_and_refuse(self):
        self.assertEqual(decision.classify(self.decide())[0], decision.REMOVE)
        (self.worktree / "notes.md").write_text("local\n", encoding="utf-8")
        self.assertEqual(decision.classify(self.decide()),
                         (decision.ARCHIVE, "uncommitted-changes"))
        live = self.decide(owner=owner_reporting("owner-alive"))
        self.assertEqual(decision.classify(live), (decision.REFUSE, "owner-alive"))
        open_issue = self.decide(cache={("gh", 4242, SLUG): (False, "issue-4242-open")})
        self.assertEqual(decision.classify(open_issue)[0], decision.REFUSE)

    def test_unpushed_finished_work_is_archived(self):
        (self.worktree / "README.md").write_text("changed\n", encoding="utf-8")
        git(self.worktree, "add", "README.md")
        git(self.worktree, "commit", "-qm", "fixture: unpushed")
        self.assertEqual(decision.classify(self.decide()),
                         (decision.ARCHIVE, "unpushed-commits-1"))

    def test_unreadable_state_is_never_archived(self):
        for reason in ("status-unreadable", "unpushed-state-unreadable",
                       "unpushed-commits-0", "unpushed-commits-x"):
            verdict = {"authorized": False, "finished": True, "reason": reason}
            self.assertEqual(decision.classify(verdict)[0], decision.REFUSE, reason)

    def test_fingerprint_tracks_head_and_status(self):
        first = decision.fingerprint(self.worktree)
        self.assertIsNotNone(first)
        self.assertEqual(decision.fingerprint(self.worktree), first)
        (self.worktree / "notes.md").write_text("local\n", encoding="utf-8")
        self.assertNotEqual(decision.fingerprint(self.worktree), first)
        self.assertIsNone(decision.fingerprint(self.root / "absent"))

    def move_to_other_pushed_work(self):
        """Move the worktree's HEAD to different work that is clean and pushed."""
        (self.canonical / "OTHER.md").write_text("other\n", encoding="utf-8")
        git(self.canonical, "add", "OTHER.md")
        git(self.canonical, "commit", "-qm", "fixture: other")
        # The origin URL is a GitHub-shaped placeholder, so mark the commit as
        # pushed through the remote-tracking ref rather than a real push.
        git(self.canonical, "update-ref", "refs/remotes/origin/main", "HEAD")
        git(self.worktree, "checkout", "-q", "--detach", "origin/main")
        self.assertEqual(host.nothing_to_lose(self.worktree), (True, "nothing-to-lose"))

    def test_removal_refuses_when_head_moved_to_other_clean_pushed_work(self):
        digest = decision.fingerprint(self.worktree)
        self.move_to_other_pushed_work()
        removed, detail = host.remove(
            self.worktree, decision.cas_verify(digest, host.nothing_to_lose), no_owner)
        self.assertFalse(removed)
        self.assertEqual(detail, "evidence-changed")
        self.assertTrue(self.worktree.exists())

    def test_head_moved_during_judgement_refuses_removal(self):
        original = reclaim.evidence

        def moving(*arguments, **options):
            self.move_to_other_pushed_work()
            return original(*arguments, **options)

        reclaim.evidence = moving
        try:
            receipt = reclaim.new_receipt(self.root, dry_run=False)
            reclaim.reclaim_one(self.worktree, self.a_pass(), receipt)
        finally:
            reclaim.evidence = original
        self.assertEqual(receipt["results"][0]["removal"], "evidence-changed")
        self.assertTrue(self.worktree.exists())

    def test_fingerprint_distinguishes_a_recreated_tree(self):
        digest = decision.fingerprint(self.worktree)
        aside = self.root / "aside"
        os.rename(self.worktree, aside)
        # Copy while the original still exists, so the new directory has its own inode.
        shutil.copytree(aside, self.worktree, symlinks=True)
        try:
            self.assertIsNotNone(decision.fingerprint(self.worktree))
            self.assertNotEqual(decision.fingerprint(self.worktree), digest)
        finally:
            shutil.rmtree(aside)

    def test_fingerprint_stops_when_the_budget_is_spent(self):
        self.assertIsNone(decision.fingerprint(self.worktree, remaining=lambda: 0))

    def test_dry_run_reports_decisions_and_writes_nothing(self):
        receipt = reclaim.new_receipt(self.root, dry_run=True)
        self.assertIsNone(reclaim.reclaim_one(self.worktree, self.a_pass(apply_removal=False),
                                              receipt))
        self.assertEqual(receipt["results"][0]["decision"], decision.REMOVE)
        self.assertEqual(self.reclaim_events(), [])
        self.assertTrue(self.worktree.exists())

    def test_applied_removal_journals_once_and_replays_idempotently(self):
        receipt = reclaim.new_receipt(self.root, dry_run=False)
        reclaim.reclaim_one(self.worktree, self.a_pass(), receipt)
        verdict = receipt["results"][0]
        self.assertEqual(verdict["removal"], "removed", verdict)
        self.assertNotIn("journal", verdict)
        self.assertFalse(self.worktree.exists())
        self.assertEqual(self.reclaim_events(), [decision.AUTHORIZED, decision.REMOVED])
        for kind in (decision.AUTHORIZED, decision.REMOVED):
            self.assertIsNone(decision.record(self.store, kind, verdict, verdict["fingerprint"]))
        self.assertEqual(self.reclaim_events(), [decision.AUTHORIZED, decision.REMOVED])

    def test_archive_candidates_are_queued_not_removed_or_journaled(self):
        (self.worktree / "notes.md").write_text("local\n", encoding="utf-8")
        receipt = reclaim.new_receipt(self.root, dry_run=False)
        reclaim.reclaim_one(self.worktree, self.a_pass(), receipt)
        self.assertEqual((receipt["archive_queued"], receipt["refused"], receipt["removed"]),
                         (1, 0, 0))
        self.assertEqual(self.reclaim_events(), [])
        self.assertTrue(self.worktree.exists())

    def test_aged_never_enrolled_tree_is_removed(self):
        age(self.worktree)
        receipt = reclaim.new_receipt(self.root, dry_run=False)
        reclaim.reclaim_one(self.worktree, self.a_pass(owner=NotEnrolledOwner(self.store)),
                            receipt)
        self.assertEqual(receipt["results"][0]["removal"], "removed", receipt["results"][0])
        self.assertFalse(self.worktree.exists())

    def test_aged_tree_touched_after_judgement_is_not_removed(self):
        # Index metadata changes leave the fingerprint alone; the age re-check catches them.
        age(self.worktree)
        original = reclaim.evidence

        def touching(*arguments, **options):
            verdict = original(*arguments, **options)
            os.utime(host.metadata_directory(self.worktree) / "index")
            return verdict

        reclaim.evidence = touching
        try:
            receipt = reclaim.new_receipt(self.root, dry_run=False)
            reclaim.reclaim_one(self.worktree, self.a_pass(), receipt)
        finally:
            reclaim.evidence = original
        self.assertEqual(receipt["results"][0]["removal"], "aged-active", receipt["results"][0])
        self.assertTrue(self.worktree.exists())

    def test_young_never_enrolled_tree_is_refused(self):
        receipt = reclaim.new_receipt(self.root, dry_run=False)
        reclaim.reclaim_one(self.worktree, self.a_pass(owner=NotEnrolledOwner(self.store)),
                            receipt)
        self.assertEqual(receipt["results"][0]["decision"], decision.REFUSE)
        self.assertTrue(self.worktree.exists())

    def test_removal_refuses_without_a_journal(self):
        receipt = reclaim.new_receipt(self.root, dry_run=False)
        reclaim.reclaim_one(self.worktree, self.a_pass(owner=no_owner), receipt)
        self.assertEqual(receipt["results"][0]["removal"], "journal-unavailable")
        self.assertEqual(receipt["failed"], 1)
        self.assertTrue(self.worktree.exists())

    def test_reclaim_events_are_archived_after_retention(self):
        receipt = reclaim.new_receipt(self.root, dry_run=False)
        reclaim.reclaim_one(self.worktree, self.a_pass(), receipt)
        result = self.store.compact(age=0, apply=True)
        self.assertGreaterEqual(result["archived_events"], 2)
        self.assertEqual(self.reclaim_events(), [])
        verdict = receipt["results"][0]
        # Archived event IDs keep replay idempotent through the digest tombstone.
        self.assertIsNone(decision.record(self.store, decision.REMOVED, verdict,
                                          verdict["fingerprint"]))


class DeliveredTests(GitFixture):
    """Delivered unpushed commits skip the archive; anything less keeps it (GH#41421)."""

    BRANCH = "feature/delivered"
    a_pass = DecisionTests.a_pass
    reclaim_events = DecisionTests.reclaim_events

    def setUp(self):
        super().setUp()
        self.store = LifecycleRegistry.initialize(self.root / "state")
        self.tree = self.root / "repo-gh4242-delivered"
        git(self.canonical, "worktree", "add", "-q", "-b", self.BRANCH, str(self.tree), "HEAD")
        # No branch pull request by default; a cached entry never reaches GitHub.
        self.finished[("head", self.BRANCH, SLUG)] = []

    def commit(self, path, name, message=None):
        (path / name).write_text(f"{name}\n", encoding="utf-8")
        git(path, "add", name)
        git(path, "commit", "-qm", message or f"fixture: {name}")
        return EvidenceTests.head_oid(self, path)

    def publish(self, *names):
        """Land the named files upstream in one commit, as a squash merge does."""
        for name in names:
            (self.canonical / name).write_text(f"{name}\n", encoding="utf-8")
            git(self.canonical, "add", name)
        git(self.canonical, "commit", "-qm", "fixture: squash")
        # The origin URL is a GitHub-shaped placeholder; publish via the tracking ref.
        git(self.canonical, "update-ref", "refs/remotes/origin/main", "HEAD")

    def merged(self, *oids):
        self.finished[("head", self.BRANCH, SLUG)] = [
            {"number": 7 + index, "state": state, "headRefOid": oid}
            for index, (oid, state) in enumerate(oids)]

    def judged(self):
        return decision.classify(self.decide(path=self.tree))

    def test_patch_equivalent_commit_is_removed(self):
        self.commit(self.tree, "a.txt", "fixture: branch message")
        self.publish("a.txt")
        self.assertEqual(self.judged(), (decision.REMOVE, delivered.PATCH_EQUIVALENT))

    def test_squash_of_several_commits_is_removed_by_tree(self):
        self.commit(self.tree, "a.txt")
        self.commit(self.tree, "b.txt")
        self.publish("a.txt", "b.txt")
        self.assertEqual(self.judged(), (decision.REMOVE, delivered.PATCH_EQUIVALENT))

    def test_partially_upstream_work_is_archived(self):
        self.commit(self.tree, "a.txt")
        self.commit(self.tree, "b.txt")
        self.publish("a.txt")
        self.assertEqual(self.judged(), (decision.ARCHIVE, "unpushed-commits-2"))

    def test_merge_commit_blocks_patch_equivalence(self):
        self.commit(self.tree, "a.txt")
        self.publish("a.txt", "b.txt")
        git(self.tree, "merge", "-q", "--no-edit", "origin/main")
        self.assertEqual(self.judged(), (decision.ARCHIVE, "unpushed-commits-2"))

    def test_exact_merged_head_is_removed(self):
        self.merged((self.commit(self.tree, "a.txt"), "MERGED"))
        self.assertEqual(self.judged(), (decision.REMOVE, delivered.MERGED_HEAD))

    def test_head_ahead_of_merged_head_is_archived(self):
        self.merged((self.commit(self.tree, "a.txt"), "MERGED"))
        self.commit(self.tree, "later.txt")
        self.assertEqual(self.judged(), (decision.ARCHIVE, "unpushed-commits-2"))

    def test_open_pull_request_on_the_head_is_not_removed(self):
        head = self.commit(self.tree, "a.txt")
        self.merged((head, "MERGED"), (head, "OPEN"))
        self.assertEqual(self.judged(), (decision.ARCHIVE, "unpushed-commits-1"))

    def test_lookup_failure_is_never_removed(self):
        self.commit(self.tree, "a.txt")
        self.publish("a.txt")
        self.finished[("head", self.BRANCH, SLUG)] = None
        self.assertEqual(self.judged(), (decision.ARCHIVE, "unpushed-commits-1"))

    def test_open_pull_request_blocks_patch_equivalence(self):
        head = self.commit(self.tree, "a.txt")
        self.publish("a.txt")
        self.merged((head, "OPEN"))
        self.assertEqual(self.judged(), (decision.ARCHIVE, "unpushed-commits-1"))

    def test_no_commit_is_unique_without_proof(self):
        self.commit(self.tree, "a.txt")
        self.assertEqual(self.judged(), (decision.ARCHIVE, "unpushed-commits-1"))

    def test_unfinished_work_is_refused_despite_delivery(self):
        self.commit(self.tree, "a.txt")
        self.publish("a.txt")
        self.finished[("gh", 4242, SLUG)] = (False, "issue-4242-open")
        self.assertEqual(self.judged(), (decision.REFUSE, "issue-4242-open"))

    def removal_lookup(self, prs):
        """Answer the removal-time pull request lookup, which bypasses the pass cache."""
        return mock.patch.object(delivered, "_head_prs", return_value=prs)

    def test_applied_removal_journals_the_delivered_tree(self):
        self.merged((self.commit(self.tree, "a.txt"), "MERGED"))
        receipt = reclaim.new_receipt(self.root, dry_run=False)
        with self.removal_lookup(self.finished[("head", self.BRANCH, SLUG)]):
            reclaim.reclaim_one(self.tree, self.a_pass(), receipt)
        verdict = receipt["results"][0]
        self.assertEqual(verdict["removal"], "removed", verdict)
        self.assertFalse(self.tree.exists())
        self.assertEqual(self.reclaim_events(), [decision.AUTHORIZED, decision.REMOVED])

    def test_removal_rereads_pull_requests_opened_since_judgement(self):
        head = self.commit(self.tree, "a.txt")
        self.merged((head, "MERGED"))
        receipt = reclaim.new_receipt(self.root, dry_run=False)
        judged = self.finished[("head", self.BRANCH, SLUG)]
        reopened = [*judged, {"number": 8, "state": "OPEN", "headRefOid": head}]
        # Judgement reads the merged list, removal the one with a new open PR.
        with mock.patch.object(delivered, "_head_prs", side_effect=[judged, reopened]):
            reclaim.reclaim_one(self.tree, self.a_pass(), receipt)
        self.assertEqual(receipt["results"][0]["decision"], decision.REMOVE)
        self.assertEqual(receipt["results"][0]["removal"], "changed-unpushed-commits-1")
        self.assertTrue(self.tree.exists())

    def test_removal_refuses_when_delivery_no_longer_holds(self):
        base = EvidenceTests.head_oid(self, self.canonical)
        self.commit(self.tree, "a.txt")
        self.publish("a.txt")
        verify = delivered.delivered_verifier(SLUG, lambda: 60)
        with self.removal_lookup([]):
            self.assertEqual(verify(self.tree), (True, delivered.PATCH_EQUIVALENT))
            git(self.canonical, "update-ref", "refs/remotes/origin/main", base)
            self.assertEqual(verify(self.tree), (False, "unpushed-commits-1"))

    def test_removal_refuses_an_edit_made_during_the_lookup(self):
        head = self.commit(self.tree, "a.txt")
        merged = [{"number": 7, "state": "MERGED", "headRefOid": head}]

        def lookup_while_editing(*arguments):
            (self.tree / "notes.md").write_text("written mid-lookup\n", encoding="utf-8")
            return merged

        verify = delivered.delivered_verifier(SLUG, lambda: 60)
        with mock.patch.object(delivered, "_head_prs", side_effect=lookup_while_editing):
            self.assertEqual(verify(self.tree), (False, "uncommitted-changes"))

    def test_removal_recheck_stops_when_the_budget_is_spent(self):
        self.commit(self.tree, "a.txt")
        verify = delivered.delivered_verifier(SLUG, lambda: 0)
        self.assertEqual(verify(self.tree), (False, delivered.BUDGET_EXHAUSTED))

    def test_removal_recheck_refuses_a_budget_spent_during_the_lookup(self):
        head = self.commit(self.tree, "a.txt")
        merged = [{"number": 7, "state": "MERGED", "headRefOid": head}]
        left = [60]

        def lookup_spending_the_budget(*_args):
            left[0] = 0
            return merged

        verify = delivered.delivered_verifier(SLUG, lambda: left[0])
        with mock.patch.object(delivered, "_head_prs", side_effect=lookup_spending_the_budget):
            self.assertEqual(verify(self.tree), (False, delivered.BUDGET_EXHAUSTED))

    def test_nothing_to_lose_refuses_when_the_budget_is_spent_between_commands(self):
        reads = iter([60, 0])
        clean = host.nothing_to_lose(self.tree, remaining=lambda: next(reads, 0))
        self.assertEqual(clean, (False, "unpushed-state-unreadable"))
        self.assertEqual(host.nothing_to_lose(self.tree), (True, "nothing-to-lose"))


class PlanningTreeTests(GitFixture):
    """Detached planning-publication trees reach the delivery proof (GH#41454)."""

    a_pass = DecisionTests.a_pass
    reclaim_events = DecisionTests.reclaim_events
    commit = DeliveredTests.commit
    publish = DeliveredTests.publish
    judged = DeliveredTests.judged

    def setUp(self):
        super().setUp()
        self.store = LifecycleRegistry.initialize(self.root / "state")
        self.tree = self.root / "repo-planning-abcdef012345-99-plan-add-task"
        git(self.canonical, "worktree", "add", "-q", "--detach", str(self.tree), "HEAD")

    def commit_prs(self, *prs):
        head = EvidenceTests.head_oid(self, self.tree)
        self.finished[("commit", head, SLUG)] = [
            {"number": 30 + index, "state": state, "headRefOid": oid or head}
            for index, (oid, state) in enumerate(prs)]

    def test_merged_head_is_removed(self):
        self.commit(self.tree, "a.txt")
        self.commit_prs((None, "MERGED"))
        self.assertEqual(self.judged(), (decision.REMOVE, delivered.MERGED_HEAD))

    def test_patch_equivalent_is_removed(self):
        self.commit(self.tree, "a.txt")
        self.publish("a.txt")
        self.commit_prs((EvidenceTests.head_oid(self, self.canonical), "MERGED"))
        self.assertEqual(self.judged(), (decision.REMOVE, delivered.PATCH_EQUIVALENT))

    def test_rewritten_pr_head_is_archived(self):
        self.commit(self.tree, "a.txt")
        self.commit_prs(("0" * 40, "MERGED"))
        self.assertEqual(self.judged(), (decision.ARCHIVE, "unpushed-commits-1"))

    def test_open_pr_is_not_removed(self):
        self.commit(self.tree, "a.txt")
        self.commit_prs((None, "OPEN"))
        self.assertNotEqual(self.judged()[0], decision.REMOVE)

    def test_unreadable_lookup_is_not_removed(self):
        head = self.commit(self.tree, "a.txt")
        self.finished[("commit", head, SLUG)] = None
        self.assertNotEqual(self.judged()[0], decision.REMOVE)

    def test_rest_entries_are_normalised(self):
        from worker_lifecycle.reclaim import branch
        merged = {"number": 5, "state": "closed", "merged_at": "x", "head": {"sha": "a" * 40}}
        closed = {"number": 6, "state": "closed", "merged_at": None, "head": {"sha": "b" * 40}}
        self.assertEqual(branch._normalise(merged)["state"], "MERGED")
        self.assertEqual(branch._normalise(closed)["state"], "CLOSED")
        self.assertIsNone(branch._normalise({"number": 1}))


class MergedAttemptTests(GitFixture):
    """A worker tree whose attempt merged is finished while its issue stays open (GH#41729)."""

    BRANCH = "feature/auto-20261206-181317-gh4242"
    a_pass = DecisionTests.a_pass
    reclaim_events = DecisionTests.reclaim_events
    commit = DeliveredTests.commit
    judged = DeliveredTests.judged

    def setUp(self):
        super().setUp()
        from worker_lifecycle.reclaim import attempt, branch
        self.attempt = attempt
        self.branch = branch
        self.store = LifecycleRegistry.initialize(self.root / "state")
        self.tree = self.root / "repo-feature-auto-20261206-181317-gh4242"
        git(self.canonical, "worktree", "add", "-q", "-b", self.BRANCH, str(self.tree), "HEAD")
        self.finished[("gh", 4242, SLUG)] = (False, "issue-4242-open")

    def prs(self, *entries):
        """Record the branch's pull requests: (state, head oid or None for HEAD)."""
        head = EvidenceTests.head_oid(self, self.tree)
        self.finished[("head", self.BRANCH, SLUG)] = [
            {"number": 7 + index, "state": state, "headRefOid": oid or head}
            for index, (state, oid) in enumerate(entries)]

    def test_clean_merged_attempt_is_removed_while_the_issue_is_open(self):
        self.prs(("MERGED", None))
        verdict = self.decide(path=self.tree)
        self.assertTrue(verdict["finished"], verdict)
        self.assertEqual(decision.classify(verdict), (decision.REMOVE, "merged-attempt"))

    def test_squash_merged_attempt_with_deleted_branch_is_removed(self):
        self.commit(self.tree, "a.txt")
        self.prs(("MERGED", None))
        self.assertEqual(self.judged(), (decision.REMOVE, delivered.MERGED_HEAD))

    def test_dirty_merged_attempt_is_archived(self):
        self.prs(("MERGED", None))
        (self.tree / "notes.md").write_text("local\n", encoding="utf-8")
        self.assertEqual(self.judged(), (decision.ARCHIVE, "uncommitted-changes"))

    def test_commits_beyond_the_merged_head_keep_the_open_issue_refusal(self):
        merged = EvidenceTests.head_oid(self, self.tree)
        self.commit(self.tree, "later.txt")
        self.prs(("MERGED", merged))
        self.assertEqual(self.judged(), (decision.REFUSE, "issue-4242-open"))
        # Pushing the later commit is still new work beyond the merged head.
        git(self.canonical, "update-ref", f"refs/remotes/origin/{self.BRANCH}",
            EvidenceTests.head_oid(self, self.tree))
        self.assertEqual(self.judged(), (decision.REFUSE, "issue-4242-open"))

    def test_open_or_closed_pull_request_keeps_the_open_issue_refusal(self):
        for entries in ((("MERGED", None), ("OPEN", None)), (("OPEN", None),),
                        (("CLOSED", None),)):
            self.prs(*entries)
            self.assertEqual(self.judged(), (decision.REFUSE, "issue-4242-open"), entries)

    def test_unreadable_or_empty_lookup_keeps_todays_decision(self):
        for prs in (None, []):
            self.finished[("head", self.BRANCH, SLUG)] = prs
            self.assertEqual(self.judged(), (decision.REFUSE, "issue-4242-open"), prs)

    def test_unreadable_issue_state_is_never_replaced(self):
        self.prs(("MERGED", None))
        self.finished[("gh", 4242, SLUG)] = (False, "issue-4242-none")
        self.assertEqual(self.judged(), (decision.REFUSE, "issue-4242-none"))

    def test_live_owner_still_refuses_a_merged_attempt(self):
        self.prs(("MERGED", None))
        verdict = self.decide(path=self.tree, owner=owner_reporting("owner-alive"))
        self.assertEqual(decision.classify(verdict), (decision.REFUSE, "owner-alive"))

    def test_other_shapes_do_not_take_the_merged_attempt_proof(self):
        self.prs(("MERGED", None))
        path = self.root / "repo-gh4242-interactive"
        git(self.canonical, "worktree", "move", str(self.tree), str(path))
        self.assertEqual(decision.classify(self.decide(path=path)),
                         (decision.REFUSE, "issue-4242-open"))

    def test_applied_removal_journals_the_merged_attempt(self):
        self.prs(("MERGED", None))
        receipt = reclaim.new_receipt(self.root, dry_run=False)
        with mock.patch.object(self.branch, "_head_prs",
                               return_value=self.finished[("head", self.BRANCH, SLUG)]):
            reclaim.reclaim_one(self.tree, self.a_pass(), receipt)
        verdict = receipt["results"][0]
        self.assertEqual(verdict["removal"], "removed", verdict)
        self.assertFalse(self.tree.exists())
        self.assertEqual(self.reclaim_events(), [decision.AUTHORIZED, decision.REMOVED])

    def test_removal_rereads_pull_requests_opened_since_judgement(self):
        self.prs(("MERGED", None))
        judged = self.finished[("head", self.BRANCH, SLUG)]
        reopened = [*judged, {**judged[0], "number": 8, "state": "OPEN"}]
        receipt = reclaim.new_receipt(self.root, dry_run=False)
        with mock.patch.object(self.branch, "_head_prs", side_effect=[judged, reopened]):
            reclaim.reclaim_one(self.tree, self.a_pass(), receipt)
        verdict = receipt["results"][0]
        self.assertEqual(verdict["decision"], decision.REMOVE)
        self.assertEqual(verdict["removal"], "changed-merged-attempt-changed", verdict)
        self.assertTrue(self.tree.exists())

    def test_removal_recheck_refuses_an_edit_and_a_spent_budget(self):
        self.prs(("MERGED", None))
        merged = self.finished[("head", self.BRANCH, SLUG)]
        verify = self.attempt.merged_attempt_verifier(SLUG, lambda: 60)
        with mock.patch.object(self.branch, "_head_prs", return_value=merged):
            self.assertEqual(verify(self.tree), (True, "nothing-to-lose"))
            (self.tree / "notes.md").write_text("late\n", encoding="utf-8")
            self.assertEqual(verify(self.tree), (False, "uncommitted-changes"))
        spent = self.attempt.merged_attempt_verifier(SLUG, lambda: 0)
        self.assertEqual(spent(self.tree), (False, self.attempt.BUDGET_EXHAUSTED))

    def test_budget_spent_by_the_lookup_is_exhaustion_not_a_changed_proof(self):
        self.prs(("MERGED", None))
        merged = self.finished[("head", self.BRANCH, SLUG)]
        left = [60]

        def lookup_spending_the_budget(*_args):
            left[0] = 0
            return merged

        verify = self.attempt.merged_attempt_verifier(SLUG, lambda: left[0])
        with mock.patch.object(self.branch, "_head_prs", side_effect=lookup_spending_the_budget):
            self.assertEqual(verify(self.tree), (False, self.attempt.BUDGET_EXHAUSTED))

    def test_budget_spent_during_removal_is_reported_as_exhaustion(self):
        self.prs(("MERGED", None))
        receipt = reclaim.new_receipt(self.root, dry_run=False)

        def exhausted(_path):
            return False, self.attempt.BUDGET_EXHAUSTED

        with mock.patch.object(reclaim, "merged_attempt_verifier", return_value=exhausted):
            reclaim.reclaim_one(self.tree, self.a_pass(), receipt)
        verdict = receipt["results"][0]
        self.assertEqual(verdict["removal"], "budget-exhausted", verdict)
        self.assertTrue(receipt["budget_exhausted"])
        self.assertEqual(receipt["failed"], 0)
        self.assertTrue(self.tree.exists())

    def test_budget_spent_between_local_checks_never_reports_success(self):
        self.prs(("MERGED", None))
        merged = self.finished[("head", self.BRANCH, SLUG)]
        left = [60]

        def clean_but_late(*_args, **_kwargs):
            left[0] = 0
            return True, "nothing-to-lose"

        verify = self.attempt.merged_attempt_verifier(SLUG, lambda: left[0])
        with mock.patch.object(self.branch, "_head_prs", return_value=merged), \
                mock.patch.object(self.attempt, "nothing_to_lose", side_effect=clean_but_late):
            self.assertEqual(verify(self.tree), (False, self.attempt.BUDGET_EXHAUSTED))

    def test_branch_switch_during_the_lookup_gives_no_proof(self):
        self.prs(("MERGED", None))
        merged = self.finished[("head", self.BRANCH, SLUG)]

        def switch_while_looking_up(*_args):
            git(self.tree, "checkout", "-q", "-b", "feature/other")
            return merged

        with mock.patch.object(self.branch, "_head_prs", side_effect=switch_while_looking_up):
            self.assertFalse(self.attempt.merged_attempt(self.tree, SLUG, {}, 60))


class ArchiveStageTests(GitFixture):
    """Stage 2: archive with commits bundled, verify, journal, then remove (GH#38394)."""

    a_pass = DecisionTests.a_pass
    reclaim_events = DecisionTests.reclaim_events

    def setUp(self):
        super().setUp()
        self.store = LifecycleRegistry.initialize(self.root / "state")
        self.archives = self.root / "archives"
        previous = os.environ.get("AIDEVOPS_WORKTREE_ARCHIVE_ROOT")
        os.environ["AIDEVOPS_WORKTREE_ARCHIVE_ROOT"] = str(self.archives)
        self.addCleanup(self.restore_environment, previous)
        git(self.canonical, "remote", "set-head", "origin", "main")

    @staticmethod
    def restore_environment(previous):
        if previous is None:
            os.environ.pop("AIDEVOPS_WORKTREE_ARCHIVE_ROOT", None)
        else:
            os.environ["AIDEVOPS_WORKTREE_ARCHIVE_ROOT"] = previous

    def publish_commit_and_dirty(self):
        """Commit work whose branch is on origin, then leave an uncommitted file."""
        (self.worktree / "README.md").write_text("published\n", encoding="utf-8")
        git(self.worktree, "commit", "-qam", "fixture: published")
        # Refs are shared with the canonical clone: this marks the commit as pushed.
        git(self.worktree, "update-ref", "refs/remotes/origin/feature", "HEAD")
        (self.worktree / "notes.md").write_text("local\n", encoding="utf-8")

    def run_pass(self, current):
        receipt = reclaim.new_receipt(self.root, dry_run=not current.apply_removal)
        reclaim.reclaim_one(self.worktree, current, receipt)
        return receipt, archive_stage.stage_two(current.queued, current, receipt)

    def manifests(self):
        return [json.loads(path.read_text(encoding="utf-8"))
                for path in self.archives.rglob("manifest.json")]

    def test_finished_tree_with_local_state_is_archived_then_removed(self):
        self.publish_commit_and_dirty()
        receipt, repositories = self.run_pass(self.a_pass())
        verdict = receipt["results"][0]
        self.assertEqual(verdict["removal"], "removed", verdict)
        self.assertEqual((receipt["archived"], receipt["removed"], receipt["failed"]), (1, 1, 0))
        self.assertFalse(self.worktree.exists())
        self.assertEqual(len(repositories), 1)
        self.assertEqual(self.reclaim_events(), [decision.ARCHIVED, decision.REMOVED])
        # The branch is on origin, yet the archive carries its commits (#38056).
        archive = Path(verdict["archive"]["path"])
        self.assertTrue((archive / "commits.bundle").is_file())
        self.assertEqual([m["remote_branch_state"] for m in self.manifests()], ["bundled"])

    def test_aged_never_enrolled_tree_with_local_state_is_archived_then_removed(self):
        self.publish_commit_and_dirty()
        age(self.worktree)
        receipt, _ = self.run_pass(self.a_pass(owner=NotEnrolledOwner(self.store)))
        verdict = receipt["results"][0]
        self.assertEqual(verdict["removal"], "removed", verdict)
        self.assertEqual((receipt["archived"], receipt["removed"]), (1, 1))
        self.assertFalse(self.worktree.exists())

    def archive_then_write(self, name, content):
        """Run one pass that writes ``name`` right after the archive is captured."""
        original = archive_stage.capture

        def late_write(*arguments, **options):
            result = original(*arguments, **options)
            (self.worktree / name).write_text(content, encoding="utf-8")
            return result

        archive_stage.capture = late_write
        try:
            receipt, _ = self.run_pass(self.a_pass())
        finally:
            archive_stage.capture = original
        self.assertEqual((receipt["removed"], receipt["failed"]), (0, 1))
        self.assertTrue(self.worktree.exists())
        self.assertEqual(len(self.manifests()), 1)
        self.assertEqual(self.reclaim_events(), [decision.ARCHIVED])
        return receipt["results"][0]["removal"]

    def test_new_file_after_archive_keeps_tree_and_archive(self):
        self.publish_commit_and_dirty()
        self.assertEqual(self.archive_then_write("late.md", "late\n"), "evidence-changed")

    def test_content_change_status_cannot_see_is_caught_by_source_matches(self):
        # Rewriting an already-untracked file leaves porcelain status unchanged,
        # so only the archive comparison can refuse this removal.
        self.publish_commit_and_dirty()
        self.assertEqual(self.archive_then_write("notes.md", "rewritten\n"),
                         "changed-" + archive_stage.SOURCE_CHANGED)

    def test_archive_failure_keeps_tree_and_is_deferrable(self):
        (self.worktree / "notes.md").write_text("local\n", encoding="utf-8")
        original = archive_stage.run_helper

        def failing(*arguments, **options):
            raise subprocess.CalledProcessError(1, ["worktree-archive-helper.sh"], b"", b"boom")

        archive_stage.run_helper = failing
        try:
            receipt, _ = self.run_pass(self.a_pass())
        finally:
            archive_stage.run_helper = original
        verdict = receipt["results"][0]
        self.assertEqual(verdict["removal"], "archive-failed")
        self.assertEqual(receipt["failed"], 1)
        self.assertTrue(self.worktree.exists())
        self.assertEqual(self.reclaim_events(), [])
        self.assertTrue(progress.unreadable(verdict))
        self.assertFalse(progress.unreadable({"removal": "archive-capacity"}))
        # A repeatedly timed-out archive backs off instead of blocking the queue.
        self.assertTrue(progress.unreadable({"removal": "archive-timeout"}))

    def test_unreadable_manifest_fails_one_tree_without_stopping_the_pass(self):
        (self.worktree / "notes.md").write_text("local\n", encoding="utf-8")
        original = archive_stage.archive_id

        def unreadable_manifest(archive):
            raise PermissionError("manifest.json")

        archive_stage.archive_id = unreadable_manifest
        try:
            receipt, _ = self.run_pass(self.a_pass())
        finally:
            archive_stage.archive_id = original
        verdict = receipt["results"][0]
        self.assertEqual((verdict["removal"], receipt["failed"]),
                         ("archive-verify-failed", 1))
        self.assertTrue(self.worktree.exists())
        self.assertEqual(self.reclaim_events(), [])

    def test_budget_spent_by_base_lookup_never_starts_an_archive(self):
        (self.worktree / "notes.md").write_text("local\n", encoding="utf-8")
        current = self.a_pass()
        original = archive_stage._base_branch

        def slow_lookup(path, timeout):
            # The lookup consumes the budget the stage-two admission saw.
            object.__setattr__(current, "deadline",
                               time.monotonic() + archive_stage.MIN_SECONDS - 5)
            return original(path, timeout)

        archive_stage._base_branch = slow_lookup
        try:
            receipt, _ = self.run_pass(current)
        finally:
            archive_stage._base_branch = original
        self.assertEqual(receipt["results"][0]["removal"], "archive-budget-exhausted")
        self.assertTrue(receipt["budget_exhausted"])
        self.assertEqual(receipt["failed"], 0)
        self.assertFalse(self.archives.exists())
        self.assertTrue(self.worktree.exists())

    def test_dry_run_queues_but_never_archives(self):
        (self.worktree / "notes.md").write_text("local\n", encoding="utf-8")
        receipt, repositories = self.run_pass(self.a_pass(apply_removal=False))
        self.assertEqual((receipt["archive_queued"], receipt["archived"]), (1, 0))
        self.assertEqual(repositories, set())
        self.assertFalse(self.archives.exists())
        self.assertEqual(self.reclaim_events(), [])
        self.assertTrue(self.worktree.exists())

    def test_low_budget_never_starts_an_archive(self):
        (self.worktree / "notes.md").write_text("local\n", encoding="utf-8")
        current = reclaim.Pass(owner=StoreOwner(self.store), apply_removal=True,
                               deadline=time.monotonic() + archive_stage.MIN_SECONDS - 5,
                               finished=dict(self.finished))
        receipt, _ = self.run_pass(current)
        self.assertEqual(receipt["results"][0]["removal"], "archive-budget-exhausted")
        self.assertTrue(receipt["budget_exhausted"])
        self.assertFalse(self.archives.exists())
        self.assertTrue(self.worktree.exists())

    def test_backlog_under_the_routine_budget_still_archives(self):
        # GH#41398: a 40 s pass with more trees than it can judge. Each backlog
        # judgement costs 5 s; without the stage-two reserve, stage 1 spends the
        # pass and the queued archive never starts.
        self.publish_commit_and_dirty()
        backlog = [self.root / f"zz-backlog-{index:02d}" for index in range(12)]
        current = reclaim.Pass(owner=StoreOwner(self.store), apply_removal=True,
                               deadline=time.monotonic() + 40, finished=dict(self.finished))
        original = reclaim.judge

        def slow_backlog(path, pass_, receipt):
            if path not in backlog:
                return original(path, pass_, receipt)
            object.__setattr__(pass_, "deadline", pass_.deadline - 5)
            verdict = {"path": str(path), "decision": decision.REFUSE, "reason": "fixture"}
            receipt["results"].append(verdict)
            receipt["refused"] += 1
            return verdict

        reclaim.judge = slow_backlog
        try:
            receipt = reclaim.new_receipt(self.root, dry_run=False)
            for path in reclaim.candidates([self.worktree, *backlog], current, receipt):
                reclaim.reclaim_one(path, current, receipt)
            archive_stage.stage_two(current.queued, current, receipt)
        finally:
            reclaim.judge = original
        self.assertEqual((receipt["archived"], receipt["removed"]), (1, 1), receipt)
        self.assertFalse(receipt["budget_exhausted"])
        self.assertLess(receipt["scanned"], len(backlog) + 1)
        self.assertFalse(self.worktree.exists())
        archive = Path(receipt["results"][0]["archive"]["path"])
        self.assertTrue((archive / "commits.bundle").is_file())


class ProgressTests(GitFixture):
    """Scan cursor and repeat-unreadable backoff across passes (GH#38376)."""

    def setUp(self):
        super().setUp()
        self.state = Path(tempfile.mkdtemp(prefix="reclaim-state-")).resolve()
        self.addCleanup(shutil.rmtree, self.state, ignore_errors=True)
        self.quarantine = progress.open_quarantine(self.state)

    def a_pass(self, owner, *, apply_removal=True, limit=0):
        return reclaim.Pass(owner=owner, apply_removal=apply_removal, limit=limit,
                            deadline=time.monotonic() + 120, finished=dict(self.finished),
                            quarantine=self.quarantine)

    def judge_once(self, owner, **options):
        receipt = reclaim.new_receipt(self.root, dry_run=not options.get("apply_removal", True))
        reclaim.reclaim_one(self.worktree, self.a_pass(owner, **options), receipt)
        return receipt["results"][0]

    def test_rotation_resumes_after_the_cursor_and_wraps(self):
        paths = [Path(name) for name in ("c", "a", "d", "b")]
        self.assertEqual([p.name for p in progress.ordered(paths, "")], ["a", "b", "c", "d"])
        self.assertEqual([p.name for p in progress.ordered(paths, "b")], ["c", "d", "a", "b"])
        self.assertEqual([p.name for p in progress.ordered(paths, "z")], ["a", "b", "c", "d"])

    def test_cursor_round_trips_and_rejects_anything_but_a_name(self):
        self.assertEqual(progress.read_cursor(self.state), "")
        self.assertTrue(progress.write_cursor(self.state, "repo-gh4242"))
        self.assertEqual(progress.read_cursor(self.state), "repo-gh4242")
        for hostile in ("../escape", "..", 7, ""):
            (self.state / progress.CURSOR_NAME).write_text(json.dumps({"after": hostile}),
                                                          encoding="utf-8")
            self.assertEqual(progress.read_cursor(self.state), "", hostile)
        (self.state / progress.CURSOR_NAME).write_text("not json", encoding="utf-8")
        self.assertEqual(progress.read_cursor(self.state), "")
        self.assertTrue(progress.write_cursor(self.state, "kept"))
        os.chmod(self.state / progress.CURSOR_NAME, 0o644)
        # A cursor anyone could have written is ignored, never followed.
        self.assertEqual(progress.read_cursor(self.state), "")

    def test_repeat_unreadable_refusal_is_deferred_and_readable_state_clears_it(self):
        unreadable = owner_reporting("owner-registry-unreadable")
        first = self.judge_once(unreadable)
        self.assertNotIn("quarantined", first)
        self.assertFalse(self.quarantine.deferred(str(self.worktree)))
        second = self.judge_once(unreadable)
        self.assertTrue(second["quarantined"])
        self.assertTrue(self.quarantine.deferred(str(self.worktree)))
        receipt = reclaim.new_receipt(self.root, dry_run=False)
        seen = list(reclaim.candidates([self.worktree], self.a_pass(unreadable, limit=1),
                                       receipt))
        self.assertEqual((seen, receipt["quarantine_deferred"], receipt["scanned"]), ([], 1, 0))
        # Once readable again, the tree is judged normally and its entry is dropped.
        self.quarantine.entries[str(self.worktree)]["until"] = 0
        self.judge_once(owner_reporting("owner-alive"))
        self.assertNotIn(str(self.worktree), self.quarantine.entries)

    def test_pass_wide_and_network_refusals_are_never_deferred(self):
        for _ in range(3):
            self.judge_once(None)  # owner-observation-unavailable
            self.finished = {("gh", 4242, SLUG): (False, "issue-4242-none")}
            self.judge_once(no_owner)
        self.assertEqual(self.quarantine.entries, {})

    def test_dry_run_records_no_backoff(self):
        for _ in range(3):
            self.judge_once(owner_reporting("owner-unobservable"), apply_removal=False)
        self.assertEqual(self.quarantine.entries, {})

    def test_stopped_pass_names_its_resume_point_and_full_pass_clears_it(self):
        paths = [self.worktree, self.add_worktree("repo-gh4243")]
        receipt = reclaim.new_receipt(self.root, dry_run=True)
        self.assertEqual(list(reclaim.candidates(paths, self.a_pass(None, limit=1), receipt)),
                         paths[:1])
        self.assertEqual(receipt["resume_after"], "repo-gh4242")
        receipt = reclaim.new_receipt(self.root, dry_run=True)
        self.assertEqual(list(reclaim.candidates(paths, self.a_pass(None), receipt)), paths)
        self.assertEqual(receipt["resume_after"], "")

    def test_stalled_prefetch_leaves_budget_for_judgement(self):
        current = reclaim.Pass(owner=None, apply_removal=False,
                               deadline=time.monotonic() + 100)
        granted = []
        original = reclaim.prefetch

        def stalled(wanted, cache, *, remaining):
            granted.append(remaining())
            # Stall for as long as the prefetch share allows.
            time.sleep(min(remaining(), 1.5))

        reclaim.prefetch = stalled
        try:
            reclaim.prefetch_references([self.worktree], current)
        finally:
            reclaim.prefetch = original
        self.assertLessEqual(granted[0], 100 * reclaim.PREFETCH_SHARE)
        self.assertGreater(current.remaining(), 40)
        receipt = reclaim.new_receipt(self.root, dry_run=True)
        self.assertEqual(list(reclaim.candidates([self.worktree], current, receipt)),
                         [self.worktree])

    def test_queued_archive_stops_judging_at_the_stage_two_reserve(self):
        # GH#41398: a voluntary stop for stage 2 is not budget exhaustion, and
        # without a queued tree the same budget still judges.
        current = reclaim.Pass(owner=None, apply_removal=False,
                               deadline=time.monotonic() + reclaim.STAGE_TWO_RESERVE - 1)
        receipt = reclaim.new_receipt(self.root, dry_run=True)
        self.assertEqual(list(reclaim.candidates([self.worktree], current, receipt)),
                         [self.worktree])
        current.queued.append((Path("queued"), {}))
        receipt = reclaim.new_receipt(self.root, dry_run=True)
        self.assertEqual(list(reclaim.candidates([self.worktree], current, receipt)), [])
        self.assertFalse(receipt["budget_exhausted"])

    def test_prefetch_leaves_the_stage_two_reserve(self):
        current = reclaim.Pass(owner=None, apply_removal=False,
                               deadline=time.monotonic() + 40)
        granted = []
        original = reclaim.prefetch

        def record(wanted, cache, *, remaining):
            granted.append(remaining())

        reclaim.prefetch = record
        try:
            reclaim.prefetch_references([self.worktree], current)
        finally:
            reclaim.prefetch = original
        self.assertLessEqual(granted[0], 40 - reclaim.STAGE_TWO_RESERVE)

    def test_budget_skipped_archive_is_judged_first_on_the_next_pass(self):
        paths = [Path(name) for name in ("a", "b", "c")]
        skipped = {"removal": archive_stage.BUDGET_EXHAUSTED}

        def resume(queued):
            receipt = {"cursor_start": "", "resume_after": "c"}
            progress.resume_at(paths, archive_stage.budget_skipped(queued), receipt)
            return receipt["resume_after"]

        self.assertEqual(resume([(paths[0], {"removal": "removed"}), (paths[1], skipped)]), "a")
        self.assertEqual(progress.ordered(paths, "a")[0].name, "b")
        # Archived or failed trees leave the cursor alone.
        self.assertEqual(resume([(paths[1], {"removal": "removed"})]), "c")
        # A pass that started with the skipped tree advances normally.
        self.assertEqual(resume([(paths[0], skipped)]), "c")

    def run_cli(self, *extra):
        result = subprocess.run(  # nosec B603
            [sys.executable, "-E", "-s", "-B", str(LIFECYCLE / "worktree-reclaim.py"),
             "--base-dir", str(self.root), "--state-dir", str(self.state),
             "--budget-seconds", "60", "--limit", "1", *extra],
            check=True, capture_output=True, text=True, timeout=90)
        return json.loads(result.stdout)

    def test_limited_applied_passes_advance_through_the_listing(self):
        names = sorted(path.name for path in self.root.iterdir() if path.is_dir())
        first = self.run_cli("--apply")
        second = self.run_cli("--apply")
        self.assertEqual((first["cursor_start"], first["resume_after"]), ("", names[0]))
        self.assertEqual((second["cursor_start"], second["resume_after"]),
                         (names[0], names[1]))
        dry = self.run_cli()
        # A dry run reads the cursor but never moves it.
        self.assertEqual(dry["cursor_start"], names[1])
        self.assertEqual(progress.read_cursor(self.state), names[1])


class BatchTests(unittest.TestCase):
    def run_with(self, status, output):
        original = collector.run
        self.commands = []
        def record(command, timeout=60):
            self.commands.append(command)
            return (status, output)
        collector.run = record
        self.addCleanup(setattr, collector, "run", original)

    def test_repository_identity_is_bound_as_variables_not_query_text(self):
        # A slug can carry a quote, and a slug parsed as query syntax is an injection.
        self.run_with(0, '{"data":{"repository":{"g1":{"state":"CLOSED"}}}}')
        hostile = 'owner", name: "other'
        collector.prefetch({f'{hostile}/repo': [("gh", 1)]}, {})
        command = self.commands[0]
        query = next(argument.partition("=")[2] for argument in command
                     if argument.startswith("query="))
        self.assertNotIn(hostile, query)
        self.assertIn("$owner", query)
        self.assertIn(f"owner={hostile}", command)
        self.assertEqual(command[command.index(f"owner={hostile}") - 1], "-f")
        self.assertEqual(command[command.index("name=repo") - 1], "-f")

    def test_batch_populates_cache_and_tolerates_nonzero_exit(self):
        self.run_with(1, '{"data":{"repository":{"g1":{"state":"CLOSED"},'
                         '"p2":{"state":"OPEN"},"g3":null}},"errors":[{}]}')
        cache = {}
        collector.prefetch({SLUG: [("gh", 1), ("pr", 2), ("gh", 3)]}, cache)
        self.assertEqual(cache[("gh", 1, SLUG)], (True, "issue-1-closed"))
        self.assertEqual(cache[("pr", 2, SLUG)], (False, "pr-2-open"))
        self.assertNotIn(("gh", 3, SLUG), cache)

    def test_failed_batch_leaves_cache_for_per_reference_fallback(self):
        self.run_with(1, "not json")
        cache = {}
        collector.prefetch({SLUG: [("gh", 1)]}, cache)
        self.assertEqual(cache, {})

    def test_free_space_accounting(self):
        self.assertEqual(reclaim.reclaimed_bytes(100, 350, 2), 250)
        self.assertEqual(reclaim.reclaimed_bytes(100, 350, 0), 0)
        self.assertEqual(reclaim.reclaimed_bytes(None, 350, 2), 0)
        self.assertEqual(reclaim.reclaimed_bytes(350, 100, 2), 0)


if __name__ == "__main__":
    unittest.main()
