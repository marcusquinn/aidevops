## What

Stop `worktree_creation_backends` (the macOS/legacy-guards creation registry) from growing without bound. Ordinary worktree retirement deletes the `worktree_owners` row but never the matching `worktree_creation_backends` row, so every worktree ever created on macOS keeps a row forever.

Add a bounded, fail-closed prune of legacy creation rows whose worktree is gone, run from the existing cleanup cadence (the same pass that already retires worktrees, or `worktree-archive-helper.sh sweep-scratch`).

## Why

Read-only count on the maintainer's Mac (2026-12-06): 26,235 rows; only 720 paths still exist; 25,515 rows point at removed paths, none of which has a `worktree_owners` row. The oldest stale row is from 2026-10-21, so this is roughly 600 rows a day at current worker throughput. Each restore proof and creation lookup reads this table by primary key, so the cost is registry size and backup churn rather than correctness, but it never stops growing.

## How

- Insert site: `.agents/scripts/worktree_lifetime_owner.py` `register()` (`INSERT OR REPLACE INTO worktree_creation_backends`, around line 428). A reused path already replaces its row.
- Deletion today happens only in restore-proof cleanup: `.agents/scripts/worktree_archive_restore.py` (`RestorationProof.cleanup`) and `.agents/scripts/worktree_archive_unsealed.py` (`recover_unsealed`), via `REGISTRATION_SQL[LEGACY_TABLE][1]` in `.agents/scripts/worktree_archive_registration.py`.
- Prune a row only when all hold, inside one registry transaction: the path does not exist (`os.path.lexists` false); no `worktree_owners` row names it; the path is not inside a `.producer-transactions/*/.restore-*` slot (restore proofs own those rows and compare them with sealed registrations); and Git no longer lists it for the record's `identity.common` (`git worktree list --porcelain -z`), or that common dir is gone.
- Bound the pass (row count or seconds) and report `pruned`/`retained` counts. Never delete a row for an existing path.
- Optional: prune the row in the normal removal path too, right after the owner row is deleted (`shared-worktree-registry-owner.py` / `worktree-owner-contract-remove.py`), so the sweep only handles backlog.

### Files Scope

- .agents/scripts/worktree_lifetime_owner.py
- .agents/scripts/worktree_archive_registration.py
- .agents/scripts/worktree-archive-helper.sh
- .agents/scripts/tests/test-worktree-owner-lifetime.py

## Acceptance

- A legacy row for a removed, unowned, unregistered path is pruned; rows for existing paths, owned paths, Git-registered paths and `.restore-*` slot targets are kept.
- `test-worktree-owner-lifetime.py` and the archive lifecycle restore cases still pass.
- On a macOS host with backlog, the pass reduces `SELECT COUNT(*) FROM worktree_creation_backends` to roughly the number of existing worktrees.
