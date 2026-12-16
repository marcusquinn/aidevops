<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Worktree Cleanup After Merge

After a PR merges, clean up the linked worktree and return the canonical repo to a clean state.

**Key constraint:** Merge through `full-loop-helper.sh merge`; it records cleanup ownership and avoids deleting the branch while its worktree is active.

## Automated Cleanup (workers — GH#6740)

A merge is not permission to remove the current worktree. The runtime can
still use it as its project directory. `full-loop-helper.sh merge` records a
deferred cleanup receipt. A queued merge is not a completed merge. The registry
checks generation identity, admission, registered owners, Git locks and PR
state before retirement. If a check fails, keep the tree and inspect the
refusal; never substitute a direct Git removal or directory deletion.

### Pipeline

1. Merge through `full-loop-helper.sh merge`, which defers cleanup of the current worktree.
2. The pulse (`pulse-dispatch-engine.sh:1011`) and `aidevops cleanup` / r922 start `cleanup-worktrees-async-helper.sh`:
   - single-runner lock `~/.aidevops/logs/cleanup_worktrees.lock`;
   - 10-minute cadence (`CLEANUP_WORKTREES_ASYNC_CADENCE_MIN`). Pressure (`capacity-pressure`, or `disk-headroom` below `AIDEVOPS_WORKTREE_CLEANUP_FREE_PERCENT`, default 15%) bypasses the cadence and raises the budget to 900 s (`CLEANUP_WORKTREES_PRESSURE_BUDGET`; routine 120 s).
3. Pre-steps: registry reconcile, lifecycle receipts, worker-unit release, `git worktree prune` of missing metadata, branch-cleanup transport reclaim.
4. `cleanup_worktrees` runs the single authoritative registry pass with the full budget (capped at 900 s), followed by the detached trash reaper (observation-era legacy cleanup was removed in GH#42505 and interim reclaim decisions were removed in GH#42621):
   - `worker-registry.py cleanup` decides lifecycle retirement, preserves uncommitted state as `refs/aidevops/wip/<generation>`, and renames retired trees into `<base>/.reclaim-trash/<name>.<generation_id>`;
   - detached `worktree-trash-reap.py` deletes trash entries past the grace period (default 48 h, or oldest-first under capacity pressure).
5. The normal async run also scans **non-worktree** sibling directories, expires orphan quarantine, prunes stale localdev registrations, dirty backups and turbo caches, and maintains recovery archives. These operations cannot authorize linked-worktree retirement. There is no second interactive removal pass.
6. Inspect `~/.aidevops/logs/cleanup_worktrees.log` for the registry counts, refusals and final outcome. A lock or cadence skip is not a successful removal.

### Live owners and disposable trees (GH#43068)

A process registered with `register_worktree --owner-pid`, a claim, a transfer
or `worktree-helper.sh adopt` is also admitted as a lifecycle run of an enrolled
tree, so the registry pass reports `waiting-for-runs` while it lives and never
renames its cwd into `.reclaim-trash/`. When it exits (or its session
relinquishes on release or full-loop completion), the next pass retires the tree.

Linked worktrees are disposable and reconstructable by design, so cleanup can
reclaim finished trees continuously and keep disk and compute bounded. A retired
tree is recoverable from its branch, from `refs/aidevops/wip/<generation>` for
uncommitted state, from `<base>/.reclaim-trash/<name>.<generation_id>` within
the 48 h grace window, or by re-creating it from the originating issue or
session. Report a purge as a bug only when a live registered owner lost its tree.

### Capacity and lifecycle-only requests

`cleanup-worktrees-async-helper.sh --capacity REPO SECONDS` takes the same
lock, deducts lock wait from the budget and runs `worktree-helper.sh clean
--auto --capacity` in that repository. It skips cadence and unrelated
maintenance. A busy lock returns 75; an exhausted lock-wait budget returns 124.
The caller must recheck actual capacity. A successful pass can retire zero trees.
`--lifecycle-only` runs the scheduled registry path without the normal outlier
and archive-maintenance steps.

## Compact Recovery Archives

Use [`../scripts/worktree-archive-helper.md`](../scripts/worktree-archive-helper.md) for the standalone archive, restore, list, verify, and retention commands. The helper preserves local commits, tracked/staged changes, bounded untracked files, and exact base metadata under `~/.aidevops/recovery/archives/`.

`worker-registry.py cleanup` preserves every tree it retires as a verified Git
ref (`refs/aidevops/wip/<generation>`) before renaming the tree into
`<base>/.reclaim-trash/` (GH#42502, GH#42504); branches are never deleted.

Compact archive retention is separate from retirement. Old shell idle windows,
branch naming conventions and merge heuristics do not authorize cleanup. A
bounded hold TTL records the next action for its reason, not a deletion permit.
See the [lifecycle design](../worker-lifecycle/DESIGN.md#age-based-ttl-actions).

## Unregistered and third-party worktrees

Routine cleanup never adopts unknown trees. Use the explicitly authorized
[registry backlog adoption](../worker-lifecycle/DESIGN.md#never-bound-generations)
for eligible finished work. The sibling scan skips registered worktrees, valid
Git worktrees and standalone repositories. It moves only eligible leftovers to
recoverable orphan quarantine, not the registry retirement trash.

## Refused retirement and helper-retained worktrees

When many trees are stuck, or you must decide whether to change the registry,
add a remediation rule or fix the producer, follow
`reference/worktree-removal-triage.md`.

`worktree-helper.sh remove` uses the lifecycle registry; `--force` cannot
override it. A refusal prints the registry `detail`/`status` and the next step
(GH#36494):

- `not-enrolled`: the tree predates enrollment or was created without a declared
  runtime. Stop any process using it, enroll it with the printed
  `worker-registry.py enroll --path PATH` command, then preview and confirm
  `worker-registry.py retire-enrolled-only --path PATH` (add `--confirm` to
  preserve and retire; branches are kept). See
  [CLEANUP.md](../worker-lifecycle/CLEANUP.md).
- `waiting-for-runs`: a registered owner is still running; Pulse retries after it exits.
- `coverage-gap`: enrolled without a registered owner; it stays retained.
- `generation-marker-missing`: modern enrollment history exists but its marker is
  missing. Retain the tree and inspect Git admin metadata and registry history;
  legacy retirement is not applicable.
- `worktree-locked`: inspect the lock reason with `git worktree list --porcelain`.
  Only when the lock is no longer needed, run `git worktree unlock PATH` on the
  listed path and retry retirement.
- `generation-directory-mismatch` after the canonical checkout moved on disk
  (same installation, same worktree path and inodes; only the marker's admin
  path is stale): run `worker-registry.py --state-dir STATE_DIR rebind-moved-worktree --path PATH`
  (`canonical-recovery-helper.sh repair-worktrees` prints it per tree), then
  retry retirement. `STATE_DIR` must be this installation's existing lifecycle
  registry (configured by `~/.config/aidevops/lifecycle-state-dir` or
  `AIDEVOPS_LIFECYCLE_STATE_DIR`), not a new registry; rebind checks its identity
  against the marker. It journals the move, rewrites only that marker field, and
  refuses a tree whose inodes, path, registry generation or Git backlink differ.
- `generation-directory-mismatch` for a copy: the tree was copied from another host or
  restored from backup. Rescue its work first, then retire it with
  `worker-registry.py retire-foreign-worktree` (GH#37828); see
  `reference/machine-migration.md` "Retiring the copies". It needs a verified
  rescue receipt that still matches the tree, or a clean tree whose HEAD is
  reachable from a verified pushed ref (a live remote query, not a local
  remote-tracking ref alone). It archives before removing, leaves the marker untouched,
  never reopens admission, and refuses a marker of this installation, a registered
  generation or path, or a tree Git does not register at that exact path.

Script routines declare a lifecycle runtime only when their lifecycle prerequisite
checks pass and the workload is not private. With lifecycle disabled, missing
prerequisites or a private workload, the runner clears its ownership declarations;
do not expect automatic retirement. Otherwise, worktrees their helpers create
(for example badges sync) become eligible for registry cleanup after the routine
exits. `registry-state-unavailable`, `python3-unavailable`,
`jq-unavailable` and `lifecycle-disabled` name missing local prerequisites.

## Abandoned central test fixtures

The central test-fixture pass (`pulse-cleanup-fixture-orphans.sh`) is not wired
into production cleanup since #36224; `cleanup_worktrees()` does not call it, so
no `central-fixtures` rows are logged. Test producers must still set their own
`AIDEVOPS_WORKTREE_BASE_DIR` and remove it in teardown.

## Manual Cleanup (interactive sessions)

Run `worktree-helper.sh clean` from the repository. It verifies Git and the
canonical checkout, displays an inventory and asks for confirmation. The
inventory is not an eligibility verdict. The registry intersects its admissions
with the configured repository and linked paths, excluding the canonical
checkout and the caller’s worktree. `--auto` skips confirmation and keeps
stdout empty. `--force-merged` is accepted for compatibility only; it cannot
override holds and cannot be combined with `--capacity`.

A missing registry, state directory or configured maintenance scope is an
error. Restore the configuration and retry. For one explicit path use
`worktree-helper.sh remove PATH`; see the refusal guidance above. Neither
command deletes branches.

## Storage Cleanup Across All Stores

`aidevops cleanup` prints a read-only size report for every aidevops-owned store (tmp, worktrees, idle-worktree build artefacts, OpenCode DBs, observability) with the cleaner that owns each one. `aidevops cleanup artefacts` previews ignored, regenerable output (`node_modules/`, `.next/`, `.turbo/`, `dist/`, `build/`, Cargo `target/`, `.hermit` caches) in linked worktrees with no file edit or commit for `AIDEVOPS_WORKTREE_IDLE_DAYS` (default 14), no live cwd and no ownership claim; `--apply` uses `cargo clean` or moves it to Trash. `aidevops cleanup <store>` previews one store; `aidevops cleanup all --apply` runs every owning cleaner with its own safety gates. The default routine r922 Storage hygiene runs `all --apply` daily through a dedicated launchd/systemd job installed by `setup.sh`; the report shows whether it is installed. `aidevops cleanup report --efficiency` is an opt-in, read-only addition (bounded CPU sample, known harness cache leaves, platform routing to `/optimise-cpu` and `/optimise-<platform>-indexing-backups`); it rejects `--apply`, `all` and store targets, and the default report never runs it. Implementation: `scripts/storage-cleanup-helper.sh`.

OpenCode session history is kept forever by default. To cap it, run `aidevops config set storage.opencode_session_retention_days 180` (or set `AIDEVOPS_OPENCODE_SESSION_RETENTION_DAYS`): `aidevops cleanup opencode` then previews the sessions and bytes older than 180 days, and `--apply` (and r922) **permanently deletes** them from the active, archive and isolated project DBs, then VACUUMs. Live sessions, DBs with open holders and unstable WALs are skipped. Invalid or `0` values keep everything.

## Bulk Remote Branch Cleanup

Use the aidevops CLI route when the remote has accumulated old worker/worktree branches:

```bash
aidevops cleanup remote-branches              # dry-run audit
aidevops cleanup remote-branches --apply      # delete safe candidates
aidevops cleanup branches --repo ~/Git/aidevops --remote origin
```

The command deletes only branches with safety evidence: merged to the default branch or linked to a merged PR, with no open PR and no active local worktree. Unmerged branches are reported as `review` and are not deleted by default.

## Local Branch Cleanup

Use `aidevops cleanup local-branches` for a dry-run audit of local branches, or `aidevops cleanup local-branches --apply` to remove safe candidates. To inspect one branch, add `--branch NAME`. A full scan lists open PRs once per cache window (`AIDEVOPS_LOCAL_BRANCH_CLEANUP_OPEN_TTL_S`, default 60s) and caps closed-PR lookups with `--max-lookups N` (default 500); branches beyond the budget are kept with `lookup budget exhausted`, so rerun to continue a large backlog. Branch cleanup is independent of worktree retirement.

Only branches with no open PR and no active worktree are eligible. Their exact tip must be an ancestor of the remote default branch or match a merged PR's head SHA. Ref deletion uses an atomic SHA lease from an isolated linked worktree and logs the deleted branch and SHA for recovery. Failed GitHub evidence checks preserve branches rather than guessing whether they merged.

## See Also

- `workflows/git-workflow.md` — full worktree lifecycle
- `reference/session.md` — session and worktree conventions
- `full-loop.md` Step 4.9 — worker self-cleanup specification
