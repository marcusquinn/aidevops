## What

Run the lifecycle registry pass first in `cleanup_worktrees()`, ahead of the finished-worktree reclaim and observation-era passes.

## Why

Phase 3 (#41980, PR #42154) made the registry the deciding authority for enrolled worktrees, and reclaim now defers enrolled trees (`registry-owned`). The comment at `.agents/scripts/pulse-cleanup-worktree-removal.sh:292-294` still runs reclaim first because "it is the only pass that reliably retires anything". That premise no longer holds. With reclaim first, reclaim spends its budget share (and decides unenrolled trees) before the registry has run. The parent's direction (#41956) is that the registry retires everything it owns and the other collectors find nothing left. Running the registry first matches that until phase 4 (#41982) removes the legacy and reclaim decisions.

Evidence: first deployed phase-3 run at 2026-12-08T12:36Z (maintainer host cleanup log `cleanup_worktrees.log`): reclaim `removed=0 refused=1 deferred=8`, observation-era `retired=0`, registry `retired=0 failed=0 held=23`. Backlog adoption (`worker-registry.py cleanup --adopt-base-dir <worktree-base>`) returned `examined=0 skipped=23`, so there is no unenrolled backlog on this host.

## How

- `EDIT: .agents/scripts/pulse-cleanup-worktree-removal.sh`: in `cleanup_worktrees()` (~:274), move the `worker-registry.py ... cleanup` invocation and its accounting ahead of `_cleanup_reclaim_finished_worktrees` and `_cleanup_observation_era_worktrees`. Update the ordering comment. Keep the per-pass third of the budget. When the registry pass is unavailable, it must still log `Admission cleanup unavailable` and run the other two passes; it must not return early.
- Do not change reclaim/legacy decision logic (that is phase 4, #41982).

### Files Scope

- `.agents/scripts/pulse-cleanup-worktree-removal.sh`

## Verification

- `shellcheck .agents/scripts/pulse-cleanup-worktree-removal.sh`
- Existing tests that cover the cleanup entry point: `rg -l "cleanup_worktrees" .agents/scripts/tests`
- After deploy: in the host's `cleanup_worktrees.log`, `Lifecycle cleanup:` precedes `Finished-worktree reclaim:` in each run.

Parent: #41956
