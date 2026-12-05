# Stop `git worktree list` consumers from fetching, gc-ing or removing relocated private retirement trees

Ref: GH#41503. Related: #41452, #41439.

## What

Find and close the gap that lets other code paths change a worktree after lifecycle retirement has
archived it and moved it into a private `.lifecycle-retire-*/tree` container. The staging sweep then
cannot finish that retirement and retries it on every pass, keeping the tree's disk space.

Expected outcome: once relocated, a private tree is invisible to non-lifecycle consumers and is not
changed by them. If it does change, the sweep reaches a terminal, reported outcome instead of
retrying forever.

## Why (observed 2026-12-05, Linux, v3.39.338, after #41492)

Evidence is in #41452 (issuecomment-7440918161). Repository names and local paths are placeholders.

Example container, a worker tree for a private repository:

- Journal for generation `a994e0e6-…`: admit and bind at 2026-12-04 04:45 UTC, `close-admission` at
  07:02, `worktree-recovery-authorized` at 08:23, then `wip-preserved` and `retirement-planned` at
  08:24. There is no `removing` or `retired` event. The archive exists.
- The tree was relocated to `<worktree-base>/.lifecycle-retire-87jdad4t/tree`. Git still registers
  it: it appears in `git worktree list --porcelain` with its branch.
- After archiving, its Git administration directory `<common>/worktrees/<name>/` gained `gc.log`
  (2026-12-05 10:14 UTC, "too many unreachable loose objects"). `FETCH_HEAD` was rewritten at
  2026-12-05 15:49 UTC (`branch 'develop' of <remote>`), and `logs/HEAD` mtime moved at 15:48 UTC
  with unchanged content. So something still runs `git fetch` (and an auto-gc) inside the relocated
  tree.
- The cleanup log shows `worktree-helper.sh` evaluating the relocated tree as an ordinary worktree
  (`worktree-skipped … branch-merged-unproven`) at 2026-12-05 00:51Z and 09:07Z.
- Result: `worktree_archive_snapshot.py --git-only <tree>` fails with
  `git_admin:unknown_entry:gc.log`, and the staging sweep reports `retained CalledProcessError`
  every pass (`.agents/worker-lifecycle/worker_lifecycle/legacy_staging.py`).

Related symptoms from the same host, possibly the same gap:

- Another relocated tree is partially deleted (tracked files, including `.gitignore`, removed) with
  no `removing` journal event.
- A third tree lost both its `.git` link and its administration directory.
- 17 containers are empty because their public source and administration were removed outside the
  journal.

## How (investigation first, then fix)

1. Identify every writer of a relocated tree.
   - Grep for `git worktree list` consumers that fetch, gc, rebase, clean or remove, and check
     whether they exclude `*/.lifecycle-retire-*/*` and `*/.legacy-retire-*/*`.
   - Starting points: `.agents/scripts/worktree-helper-cmds.sh`, `.agents/scripts/worktree-clean-lib.sh`,
     `.agents/scripts/cleanup-worktrees-async-helper.sh`, `.agents/scripts/pulse-dirty-pr-sweep.sh`,
     `.agents/scripts/pulse-canonical-maintenance.sh`, `.agents/scripts/local-branch-cleanup-helper.sh`,
     `.agents/scripts/remote-branch-cleanup-helper.sh` and `.agents/scripts/worktree-paths.sh`.
   - Reference pattern: `.agents/scripts/pulse-dispatch-worker-systemd.sh:191` already skips
     `*/.lifecycle-retire-*/*`.
   - Correlate with the timestamps above in `~/.aidevops/logs/*.log` (`pulse.log`,
     `cleanup_worktrees.log`), and find which caller produced the 15:49 UTC fetch.
2. Identify the path that deletes trees, or their public sources, without a `removing` event.
   Candidates: worktree-helper removal and trash-backed cleanup, `git worktree prune` callers, and
   capacity-pressure cleanup.
3. Fix at the cause: one shared exclusion predicate used by every worktree enumeration, or a
   lifecycle lock or flag on the relocated tree. Decide whether `git worktree lock` is compatible
   with `_remove_private` (it currently refuses a locked worktree by design).
4. Give the staging sweep a terminal outcome for journaled containers changed outside the journal:
   escalate once with a recovery command, or retire against the verified archive. Do not leave them
   as an infinite `retained` or `needs-resume`. See `escalate_container`, which escalates only on
   `ValueError`.

Unknown at filing time: which caller performed the fetch. The investigation must establish it from
logs and code, not assume it.

Prior related fixes: #41382 (GH#41374) already excludes retiring trees from dispatch reuse, and
PR #41358 (GH#41356) resumes interrupted retirement. Neither covers non-dispatch consumers that fetch,
gc or remove relocated trees. Further `git worktree list` consumers found in step 1 are in scope,
though their paths are not yet known.

## Files Scope

- `.agents/worker-lifecycle/worker_lifecycle/legacy_staging.py`
- `.agents/worker-lifecycle/worker_lifecycle/retirement.py`
- `.agents/scripts/worktree-helper-cmds.sh`
- `.agents/scripts/worktree-clean-lib.sh`
- `.agents/scripts/worktree-paths.sh`

## Verification

- Every enumeration found in step 1 skips `.lifecycle-retire-*` and `.legacy-retire-*` paths. Add a
  regression case alongside the existing worktree cleanup tests.
- Changing a relocated tree's administration after archiving (for example adding `gc.log`) produces
  one terminal escalation with a recovery command, not a repeated `CalledProcessError`.
- `python3 -B -m unittest discover -s .agents/worker-lifecycle/tests -v` passes (run from
  `.agents/worker-lifecycle` as `discover -s tests`). Run the affected shell tests under
  `.agents/scripts/tests/`.
- On the reporting host, the staging sweep no longer reports the same containers every pass.
