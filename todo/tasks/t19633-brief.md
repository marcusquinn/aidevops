## Task

Stop held registry rows from starving the cleanup rotation: reconcile junk admissions whose parent directory is provably gone, and add a per-reason hold policy (re-check interval, TTL, TTL action) with `needs-attention` reporting. Child 4b of #41982.

<details>
<summary>Full task brief</summary>

## Task Brief

<!-- aidevops:brief-schema=v2 -->

## Pre-flight

- [x] Memory recall: `worktree cleanup registry held parent-missing rotation`
- [x] Evidence: read-only queries of the registry on the maintainer host, 2026-12-08
- [x] File refs verified at `main` a6747f1a66
- [x] Tier: `tier:thinking` (changes a fail-closed hold in the cleanup authority)

## Origin

- **Created:** 2026-12-08, session opencode:interactive, maintainer-approved ("1да" to filing 4a/4b/4f now; per-reason timings requested: "отдельные тайминги ... на удаление разных зависших статусов")
- **Parent:** #41982 (phase 4 of #41956)

## What

1. **Junk reconciliation.** `_reconcile_missing_parent` (`worker_lifecycle/absence.py:129-154`) returns `source-absence-unconfirmed/parent-missing` whenever the generation has a binding or `created-worktree` event. Allow reconciliation (journal `worktree-absence-reconciled` with a distinct `outcome`, e.g. `parent-retired`) when **all** hold:
   - the path is absent and its nearest existing ancestor is either `<archive-root>/.producer-transactions/` or `<worktree-base>` itself (i.e. the parent tree was removed as a whole),
   - every registered run of the generation is ended (same check as `_reconcile_source`),
   - the path is not the canonical repository or a direct child of `<worktree-base>` (those keep today's rules).
2. **Per-reason hold policy.** One table (new module, e.g. `worker_lifecycle/hold_policy.py`) maps each hold reason to `recheck_seconds`, `ttl_seconds` (or none) and `ttl_action` (`reconcile`, `report`, `retire`). Defaults from #41982 "Design" item 5. In this child `retire` is **not** enabled for any reason (needs 4c); TTL expiry only moves the row to `needs-attention`.
3. **Rotation.** `cleanup_pass` (`cleanup.py:245-313`) skips rows whose `recheck` time is in the future, so held rows stop consuming the 25-row `limit`. Store next-check time and hold-start time per generation (quarantine file or a registry table; follow the existing `CleanupQuarantine` pattern).
4. **Reporting.** `pulse-cleanup-worktree-removal.sh` `_cleanup_registry_worktrees` logs `needs_attention=<n>` on the `Lifecycle cleanup:` line and, at most once per day, one `Cleanup needs-attention:` line with reason counts.
5. `deferred-network` (PR lookup unavailable) never advances a row's TTL.

## Why

On the maintainer host 935 of 1031 open admissions are junk (909 restore-proof slots under `<archive-root>/.producer-transactions/`, 26 test-fixture worktrees nested inside removed worktrees). They are held forever and take ~23 of 25 rows per run, so a real tree is examined about every 41 runs (~10 h). The log line `Cleanup diagnostics: held source-absence-unconfirmed/parent-missing=19..23` repeats every run.

## How

- **Read first:** `.agents/worker-lifecycle/worker_lifecycle/absence.py`, `cleanup.py`, the `CleanupQuarantine` class, `.agents/worker-lifecycle/REGISTRY.md`, `DESIGN.md` retirement rules (~:161-197).
- **Pattern:** `_reconcile_source` for the ended-runs check; `CleanupQuarantine.partition/record` for per-row scheduling state.

### Hazards and Compatibility

- Reconciliation only releases a reservation; it never removes files. It must stay inside the registry write transaction like `_reconcile_missing_parent`.
- A direct child of `<worktree-base>` with a missing parent cannot occur; do not widen rules for top-level trees.
- Event types are additive; older readers must ignore the new `outcome` value.

### Verification

```bash
python3 -m unittest discover -s .agents/worker-lifecycle/tests
.agents/scripts/linters-local.sh --changed
```

- On a host: one registry cleanup pass; attach before/after counts of open admissions by category (top-level, nested, archive-root) and the `Lifecycle cleanup:` line.

### Files Scope

- .agents/worker-lifecycle/worker_lifecycle/absence.py
- .agents/worker-lifecycle/worker_lifecycle/cleanup.py
- .agents/worker-lifecycle/worker_lifecycle/hold_policy.py
- .agents/worker-lifecycle/REGISTRY.md
- .agents/scripts/pulse-cleanup-worktree-removal.sh

## Acceptance Criteria

- [ ] Junk admissions (archive-root slots, nested fixtures with ended runs) are reconciled; open admissions on the maintainer host drop by roughly 900+.
- [ ] A held row is not re-examined before its `recheck_seconds`; real trees are examined every run when the queue is otherwise idle.
- [ ] A row with a live run, or a top-level tree, is never reconciled by the new rule (negative case).
- [ ] TTL expiry produces `needs-attention`, never a removal.
- [ ] Worker-lifecycle tests pass; changed-file lint is clean.

## Dependencies

- **Parent:** #41982
- **Related:** 4a of #41982 (stops new junk); this child clears the backlog.

</details>
