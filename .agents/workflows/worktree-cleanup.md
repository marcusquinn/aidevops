<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Worktree Cleanup After Merge

After a PR merges, clean up the linked worktree and return the canonical repo to a clean state.

**Key constraint:** Merge through `full-loop-helper.sh merge`; it records cleanup ownership and avoids deleting the branch while its worktree is active.

## Automated Cleanup (workers — GH#6740)

Workers dispatched via `/full-loop` defer current-worktree cleanup after successful immediate merges through `full-loop-helper.sh merge` (Step 4.9). The parent runtime may still use the worktree as a logical project `--dir` even when no OS process cwd points there. The pulse `cleanup_worktrees()` stage removes the deferred worktree after the owner exits. `--auto` only queues the merge, so scheduled cleanup also handles that later after the PR actually merges.

```bash
# Fallback/manual sequence after a lifecycle-helper merge succeeds:
WORKTREE_PATH="$(pwd)"
BRANCH_NAME="$(git rev-parse --abbrev-ref HEAD)"
CANONICAL_DIR="$(git worktree list --porcelain | sed -n '1s/^worktree //p')"

cd "$CANONICAL_DIR" || cd "$HOME"
git fetch origin main 2>/dev/null || true

HELPER="$HOME/.aidevops/agents/scripts/worktree-helper.sh"
if [[ -x "$HELPER" ]]; then
  WORKTREE_FORCE_REMOVE=true "$HELPER" remove "$BRANCH_NAME" --force 2>/dev/null || true
else
  git worktree remove --force "$WORKTREE_PATH" 2>/dev/null || true
  git worktree prune 2>/dev/null || true
fi

git push origin --delete "$BRANCH_NAME" 2>/dev/null || true
git branch -D "$BRANCH_NAME" 2>/dev/null || true
```

Cleanup failures are non-fatal — the PR is already merged.

Deferred ownership expires even while the owning runtime lives (GH#32528):
interactive TUIs host many sequential full-loops for hours or days. A live
owner's post-merge lease ends after `WORKTREE_DEFERRED_OWNER_MAX_HOURS`
(default 4) or as soon as the same session registers a newer worktree. Expiry
releases only the exact `post-merge-cleanup` registry claim;
dirty-content, open-PR, and merge-proof guards still decide removal. On macOS
the async cleanup helper starts under `setsid` so launchd's process-group
teardown at pulse exit cannot kill a run midway.

### Pipeline

1. Merge through `full-loop-helper.sh merge`, which defers cleanup of the current worktree.
2. The pulse (`pulse-dispatch-engine.sh:1011`) and `aidevops cleanup` / r922 start `cleanup-worktrees-async-helper.sh`:
   - single-runner lock `~/.aidevops/logs/cleanup_worktrees.lock`;
   - 10-minute cadence (`CLEANUP_WORKTREES_ASYNC_CADENCE_MIN`). Pressure (`capacity-pressure`, or `disk-headroom` below `AIDEVOPS_WORKTREE_CLEANUP_FREE_PERCENT`, default 15%) bypasses the cadence and raises the budget to 900 s (`CLEANUP_WORKTREES_PRESSURE_BUDGET`; routine 120 s).
3. Pre-steps: registry reconcile, lifecycle receipts, worker-unit release, `git worktree prune` of missing metadata, branch-cleanup transport reclaim.
4. `cleanup_worktrees` gives each registry pass a third of the budget:
   - `worktree-reclaim.py` moves finished trees into `<base>/.reclaim-trash`, deleted by a detached `worktree-trash-reap.py`;
   - `worker-legacy-cleanup.py` handles observation-era trees;
   - `worker-registry.py cleanup` handles lifecycle retirement.
5. Then `_recover_interactive_capacity` (`worktree-helper.sh clean --auto --capacity` per repo over the count threshold), dirty-backup and turbo-cache pruning, recovery maintenance and compact-archive retention.
6. Each run of `cleanup-worktrees-async-helper.sh` ends with one `[cleanup-worktrees-async] outcome=<success|no-progress|safety-skip|failed> removed= archived= archive_failed= refused= skip_reasons=` row in `~/.aidevops/logs/cleanup_worktrees.log`, written after all registry passes. Counts cover the whole run, not one row per pass. `archived` also counts observation-era retirements removed without an archive, so it does not prove an archive exists; check `archive_failed` and the audit rows (`mode=compact-archive`).

## Compact Recovery Archives

Use [`../scripts/worktree-archive-helper.md`](../scripts/worktree-archive-helper.md) for the standalone archive, restore, list, verify, and retention commands. The helper preserves local commits, tracked/staged changes, bounded untracked files, and exact base metadata under `~/.aidevops/recovery/archives/`.

The registry passes archive most of what they retire: `worker-registry.py cleanup`
archives everything it retires, and reclaim stage 2 archives finished trees that
have local state. Exceptions without an archive: reclaim stage 1 can remove a
finished tree with unpushed commits when delivery is proven, and the
observation-era pass (`worker-legacy-cleanup.py`) can remove a reconstructible
tree. Each archive is verified before the full worktree is removed;
local commits, dirty patches, bounded untracked state, and available failure
context remain restorable. Audit rows use `mode=compact-archive`, and async
cleanup reports removed, archived, and failed-archive totals.

Scope: the 24-hour idle minimum and the configurable windows below govern only
the shell removal lifecycle (`worktree-helper.sh`) for local-commit,
generated-dirty, and unattributed worktrees. Registry retirement
(`worker-registry.py cleanup`) and reclaim stage 2 archives (Python
worker-lifecycle code) do not read them; they archive when a tree is retired or
finished, not after a configurable window. Reclaim stage 1 uses its own
Git-quiet thresholds (`reclaim/review.py`), which apply only as idle exceptions,
not to every stage-1 removal: a clean tree with a merged PR can be reclaimed
without waiting for its shape's threshold, and the 30-day rule can let an aged
tree with local changes enter stage 2 for archival. Thresholds: 2 hours for PR review trees, 6 hours
for worker trees with an issue reference, 72 hours for unreferenced worker
trees, and 30 days for any other tree. Registry retirement is gated by ownership
and retirement proofs, not an idle window. Several thresholds are shorter than
24 hours.

In that shell lifecycle, ordinary managed worktrees require at least 24 hours of confirmed idle; the shipped
class defaults remain 7 or 14 days. Independent restore verification precedes
guarded removal. Unattributed
archives are stored under an `unattributed` target rather than being falsely
assigned to an issue or PR.

Archive candidacy requires boot- and generation-bound observations in the existing
ownership registry: both wall and monotonic time must reach the interval. Owner
changes invalidate idle; Git mtimes alone cannot authorize removal. Missing or
unsupported evidence preserves the source. Configure longer windows
in `~/.config/aidevops/config.jsonc` (hours, minimum 24) or with the environment
overrides, which take precedence:

| Config key (`storage.`) | Default | Env override |
|---|---|---|
| `worktree_local_commit_archive_hours` | 168 | `ORPHAN_LOCAL_COMMIT_ARCHIVE_SECS` (seconds) |
| `worktree_generated_dirty_archive_hours` | 168 | `ORPHAN_GENERATED_DIRTY_ARCHIVE_SECS` (seconds) |
| `worktree_unattributed_archive_hours` | 336 | `WORKTREE_UNATTRIBUTED_RETENTION_DAYS` (days) |

For example, `aidevops config set storage.worktree_unattributed_archive_hours 24`.
Malformed or sub-24-hour values fall back to the default. A shorter window only
makes a worktree an archive candidate sooner; owner, open-PR, process, lock,
preservation-marker and archive-verification guards still decide removal, and
compact-archive expiry stays in `dry-run` unless separately enabled.
Each attempt captures its configured window at entry; overlapping classes use the
longest applicable window. A later attempt requesting a window larger than the
archive operation's authorization retains source and recovery for a new
preservation decision; the older receipt cannot silently satisfy stricter policy.

Full worktrees remain required for live owners/sessions/processes, recent worker
metrics, security or forensics markers/labels, repeated zero-session failures,
unclear repository/task attribution, remote policy lookup failures, and archive
creation or verification failures.

Terminal branch PR cleanup carries the PR number from the verified lookup;
timestamp-only branch names do not need an embedded issue number. Any open PR
for the same head vetoes terminal cleanup. PR retention labels and any parsed
branch issue's retention labels must both permit archival.

## Unregistered and third-party worktrees

The unregistered/third-party and central-fixture passes
(`pulse-cleanup-worktree-removal-central.sh`, `pulse-cleanup-fixture-orphans.sh`)
are not wired into production cleanup since #36224. Only the three registry
passes above run, so no `thirdparty` rows are logged.

## Refused retirement and helper-retained worktrees

When many trees are stuck, or you must decide whether to change the registry,
add a remediation rule or fix the producer, follow
`reference/worktree-removal-triage.md`.

`worktree-helper.sh remove` uses the lifecycle registry; `--force` cannot
override it. A refusal prints the registry `detail`/`status` and the next step
(GH#36494):

- `not-enrolled`: the tree predates enrollment or was created without a declared
  runtime. Stop any process using it, then run the printed
  `worker-legacy-cleanup.py --confirm-legacy-path PATH` preview; add `--apply`
  to archive, verify and remove it. Branches are kept. See
  [LEGACY-CLEANUP.md](../worker-lifecycle/LEGACY-CLEANUP.md).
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

Legacy records with no descendant-completion contract use the explicit
[legacy maintenance workflow](../reference/worktree-legacy-maintenance.md), not
retroactive enrollment or a forced `sealed` state. `aidevops cleanup maintenance
plan --repo PATH` is read-only; application stays entirely in user space and
requires clear candidate-local process evidence. No administrative access or
session shutdown is requested. It is never part of routine `all --apply`.

```bash
# Merge through the lifecycle helper (required from inside a worktree)
full-loop-helper.sh merge PR_NUMBER OWNER/REPO --squash

# Return to canonical repo and pull
CANONICAL_DIR="$(git worktree list --porcelain | sed -n '1s/^worktree //p')"
cd "$CANONICAL_DIR"
git fetch origin main

# Remove merged worktrees
worktree-helper.sh clean
```

`worktree-helper.sh clean` removes worktrees whose branches have been merged, archiving them recoverably first; add `--auto` to skip the confirmation prompt. Run from the canonical repo (on `main`). If unavailable: `git worktree prune` only removes stale metadata; never delete worktree directories manually.

## Storage Cleanup Across All Stores

`aidevops cleanup` prints a read-only size report for every aidevops-owned store (tmp, worktrees, idle-worktree build artefacts, OpenCode DBs, observability) with the cleaner that owns each one. `aidevops cleanup artefacts` previews ignored, regenerable output (`node_modules/`, `.next/`, `.turbo/`, `dist/`, `build/`, Cargo `target/`, `.hermit` caches) in linked worktrees with no file edit or commit for `AIDEVOPS_WORKTREE_IDLE_DAYS` (default 14), no live cwd and no ownership claim; `--apply` uses `cargo clean` or moves it to Trash. `aidevops cleanup <store>` previews one store; `aidevops cleanup all --apply` runs every owning cleaner with its own safety gates. The default routine r922 Storage hygiene runs `all --apply` daily through a dedicated launchd/systemd job installed by `setup.sh`; the report shows whether it is installed. Implementation: `scripts/storage-cleanup-helper.sh`.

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

Use `aidevops cleanup local-branches` for a dry-run audit of local branches, or `aidevops cleanup local-branches --apply` to remove safe candidates. To inspect one branch, add `--branch NAME`. A full scan lists open PRs once per cache window (`AIDEVOPS_LOCAL_BRANCH_CLEANUP_OPEN_TTL_S`, default 60s) and caps closed-PR lookups with `--max-lookups N` (default 500); branches beyond the budget are kept with `lookup budget exhausted`, so rerun to continue a large backlog. Worktree `remove` and `clean` run single-branch cleanup automatically after removing a worktree; a refused cleanup preserves the branch and does not fail worktree removal.

Only branches with no open PR and no active worktree are eligible. Their exact tip must be an ancestor of the remote default branch or match a merged PR's head SHA. Ref deletion uses an atomic SHA lease from an isolated linked worktree and logs the deleted branch and SHA for recovery. Failed GitHub evidence checks preserve branches rather than guessing whether they merged.

## See Also

- `workflows/git-workflow.md` — full worktree lifecycle
- `reference/session.md` — session and worktree conventions
- `full-loop.md` Step 4.9 — worker self-cleanup specification
