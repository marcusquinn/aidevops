#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Bridge terminal managed lifetimes to the registry's archive-first executor."""

import copy
import json
import os
from pathlib import Path
import re
import sys

from canonical_write_worktree_base import worktree_base_dir_from_environment
import worktree_lifetime_archive as archive
from worktree_recovery_restore_slots import lifecycle_state_dir

SCRIPTS = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS.parent / "worker-lifecycle"))


def _worktree_base():
    return Path(worktree_base_dir_from_environment()).expanduser().resolve(strict=False)


def reserve_present(limit):
    """Rotate over actual worktrees, not thousands of historical receipts."""
    if os.environ.get("AIDEVOPS_LIFECYCLE_DISABLED") == "1":
        return []
    base = _worktree_base()
    try:
        paths = [str(path) for path in base.iterdir() if not path.name.startswith(".")]
    except OSError:
        return []
    with archive.transaction() as connection:
        connection.execute("CREATE TABLE IF NOT EXISTS worktree_terminal_cursor "
                           "(singleton INTEGER PRIMARY KEY CHECK(singleton=1), after_path TEXT NOT NULL)")
        previous = connection.execute("SELECT after_path FROM worktree_terminal_cursor").fetchone()
        rows = connection.execute("""
            SELECT path FROM worktree_managed_lifetimes
            WHERE path IN (SELECT value FROM json_each(?))
              AND json_valid(record) AND json_extract(record, '$.task.issue') IS NOT NULL
              AND (json_extract(record, '$.state') = 'running'
                   OR json_extract(record, '$.terminal_reconcile') = 1)
            ORDER BY path <= ?, path LIMIT ?
        """, (json.dumps(paths), previous[0] if previous else "", limit)).fetchall()
        if rows:
            connection.execute("INSERT OR REPLACE INTO worktree_terminal_cursor VALUES (1, ?)", (rows[-1][0],))
        return [row[0] for row in rows]


def task_closed(slug, issue):
    from worker_lifecycle.worktree_git import run
    # The issues endpoint also returns PRs, including merged PRs as closed.
    status, data = run(["gh", "api", f"repos/{slug}/issues/{issue}"], timeout=10)
    archive.require(status == 0, "task lookup failed")
    value = json.loads(data)
    if not isinstance(value, dict) or value.get("state") != "closed":
        return False
    url = value.get("repository_url")
    return (str(value.get("number")) == issue and isinstance(url, str)
            and url.casefold().endswith("/repos/" + slug.casefold()))


def observe(managed, path):
    with archive.transaction() as connection:
        record = managed.load(connection, str(path))
        managed.idle_policy.owner_clear(connection, str(path))
    archive.require(record["state"] == "running" or
                    (record["state"] == "sealed" and record.get("terminal_reconcile") is True),
                    "not a running task or interrupted retirement")
    archive.require("archive_operation" not in record and record.get("generation"), "conflicting operation")
    sealed = copy.deepcopy(record)
    managed.verify_identity(sealed, path)
    managed.idle_quiescence(sealed)
    managed.proof(sealed, sealed["identity"]["source_inode"], fresh=True)
    return record, sealed


def seal(managed, path, original, sealed):
    # Probes run outside the writer transaction. Reject any intervening
    # ownership, admission, task, launch history or filesystem change.
    with archive.transaction() as connection:
        current = managed.load(connection, str(path))
        archive.require(current == original, "lifetime changed")
        managed.idle_policy.owner_clear(connection, str(path))
        managed.verify_identity(current, path)
        archive.require(current["identity"] == sealed["identity"], "worktree changed")
        sealed["terminal_reconcile"] = True
        managed.save(connection, sealed)


def retire(managed, path):
    # Load the retirement runtime only for a present candidate. Receipt-only
    # reconciliation does not need an installed worker registry.
    from worker_lifecycle.cleanup import _candidate, _runs, finished_candidate
    from worker_lifecycle.cleanup_scope import CleanupScope, repositories
    from worker_lifecycle.enrollment import GenerationEnrollment
    from worker_lifecycle.finished_pull_requests import LOOKUP_TIMEOUT, pull_request_state, registry_prs
    from worker_lifecycle.never_owned import _adoptable, _pre_enrollment_hold, _prepare_archive_root
    from worker_lifecycle.preservation import require_recoverable_git_locks
    from worker_lifecycle.pull_requests import OpenPullRequestCache
    from worker_lifecycle.retirement import _git
    from worker_lifecycle.storage import LifecycleRegistry
    from worker_lifecycle.unowned_evidence import authorize_closed_task

    base = _worktree_base()
    archive.require(path.parent == base.resolve(strict=True) and path == path.resolve(strict=True),
                    "outside managed worktree base")
    record, sealed = observe(managed, path)
    task = record["task"]
    issue = task["issue"]
    archive.require(isinstance(issue, str) and re.fullmatch(r"[1-9][0-9]{0,9}", issue), "invalid task")
    config = Path(os.environ.get("AIDEVOPS_REPOS_JSON") or Path.home() / ".config/aidevops/repos.json").expanduser()
    root = Path(os.environ.get("AIDEVOPS_WORKTREE_ARCHIVE_ROOT") or Path.home() / ".aidevops/recovery/archives")
    scope = CleanupScope(repositories(config), root, config)
    common = _git("-C", str(path), "rev-parse", "--path-format=absolute", "--git-common-dir")
    slug = scope.repositories[common][0]
    archive.require(task["repo"] in ("", slug), "repository mismatch")
    directory = lifecycle_state_dir()
    archive.require(directory is not None, "registry unavailable")
    store = LifecycleRegistry(directory)
    hold = _adoptable(store, path)
    archive.require(hold in (None, "already-enrolled"), "not adoptable")
    archive.require(not _pre_enrollment_hold(scope, path), "protected worktree")
    require_recoverable_git_locks(path)
    archive.require(not OpenPullRequestCache().hold_reason(path, slug), "open or unreadable PR")
    cache = {}
    state, _ = pull_request_state(registry_prs(path, slug, cache, LOOKUP_TIMEOUT))
    archive.require(state in ("closed", "merged", "none"), "unfinished or unknown PR")
    # A branch may have an older closed PR unrelated to this generation.
    # Check the exact task number (issue or PR) before sealing it.
    archive.require(task_closed(slug, issue), "task is not closed")
    _prepare_archive_root(root, path)
    enrollment = GenerationEnrollment(store)
    generation = (enrollment.resolve(path, create=True) if hold is None
                  else enrollment.inspect_retirement(path))
    runs = _runs(store, generation)
    archive.require(all(run["state"] == "ended" and run["admitted"] for run in runs),
                    "registry owner not confirmed ended")
    seal(managed, path, record, sealed)
    if state != "none":
        result = finished_candidate(store, scope, generation, path, cache)
    else:
        if not runs:
            evidence = dict(repo=slug, issue=issue, state="closed", generation=record["generation"])
            refusal = authorize_closed_task(store, path, generation, evidence)
            archive.require(refusal is None, "registry admission refused")
        result = _candidate(store, scope.repositories, root, generation, path)
    archive.require(result["status"] == "retired", "registry retirement deferred")
