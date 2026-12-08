## Task

Restore-proof verification copies (`<archive-root>/.producer-transactions/*/.restore-*/worktree`) must not leave open registry admissions or `.git/worktrees` metadata after their slot is cleaned. Child 4a of #41982.

<details>
<summary>Full task brief</summary>

## Task Brief

<!-- aidevops:brief-schema=v2 -->

## Pre-flight

- [x] Memory recall: `worktree cleanup restore proof registry admission`
- [x] Evidence: registry journal on the maintainer host, 2026-12-08 (see Why)
- [x] File refs verified at `main` a6747f1a66
- [x] Tier: `tier:thinking` (touches the archive recovery contract of GH#35305)

## Origin

- **Created:** 2026-12-08, session opencode:interactive, maintainer-approved ("1да" to filing 4a/4b/4f now)
- **Parent:** #41982 (phase 4 of #41956)

## What

A canonical restore proof (`worktree_archive_restore.py:171,199`) creates its verification copy with `worktree-archive-helper.sh restore --registered-verification-copy`, i.e. the ordinary registered creation primitive (`worktree-archive-helper.sh:796-799`). That opens a registry admission and Git worktree metadata. When the slot is later removed as a whole directory, the admission stays open and its parent is gone.

Make proof cleanup release what proof creation registered:

1. **Preferred:** the proof's cleanup (`RestorationProof.cleanup`, `recover_unsealed`, and the orphan sweep in `worktree_recovery_restore_slots.py`) closes the slot's registry admission and drops its Git registration (`git worktree remove` / prune for that entry) in the same operation that removes the slot. This keeps GH#35305's requirement that the proof uses the production restore path.
2. **Alternative (needs a recorded decision in the PR):** use the unregistered `--verification-copy` path (`worktree_archive_snapshot.py admin-prepare-restore`, `worktree-archive-helper.sh:800-801`). Only acceptable if the PR explains why it still proves production restorability.

Out of scope: reconciling the existing ~900 historical admissions (child 4b) and replacing archive preservation (4c).

## Why

On the maintainer host, 909 of 1031 open admissions are restore-proof slots whose parent directory no longer exists; `absence.py:145` holds them forever (`source-absence-unconfirmed/parent-missing`) because they have a binding/`created-worktree` event, and they consume ~23 of 25 registry rotation slots per run (`cleanup.py:287`). The log also shows `missing worktree metadata prune deferred ... an absent entry's parent directory is unavailable` and `retained:restore-proof:registration-changed` for 5 slots every run.

## How

- **Read first:** `.agents/scripts/worktree_archive_restore.py` (`RestorationProof`, cleanup and `recover_unsealed`), `.agents/scripts/worktree_recovery_restore_slots.py`, `.agents/scripts/worktree-archive-helper.sh` `prepare_restore_repository`, `.agents/worker-lifecycle/worker_lifecycle/admission.py` (close/release API).
- **Pattern:** registered creation already has a release path used by ordinary retirement; reuse it rather than deleting admission rows directly.

### Hazards and Compatibility

- Never remove a slot that `require_sweep_reclaimable` refuses; keep its fail-closed rules.
- Admission release must be fenced the same way ordinary retirement is (no row deletion outside the registry writer).
- Restore proofs run inside retirement; a failure to release must not retire the source tree.

### Verification

```bash
python3 -m unittest discover -s .agents/worker-lifecycle/tests
.agents/scripts/linters-local.sh --changed
```

- Run one restore proof on a host (or the existing proof test) and show that after cleanup no admission with the slot path is open and `git worktree list --porcelain` of the source repository has no entry for it.

### Files Scope

- .agents/scripts/worktree_archive_restore.py
- .agents/scripts/worktree_recovery_restore_slots.py
- .agents/scripts/worktree-archive-helper.sh

## Acceptance Criteria

- [ ] After a successful proof, no open admission and no Git worktree entry remain for the slot.
- [ ] After a crashed proof is reclaimed by the slot sweep, the same holds.
- [ ] A slot refused by `require_sweep_reclaimable` keeps both its admission and its directory (negative case).
- [ ] Worker-lifecycle tests pass; changed-file lint is clean.

## Dependencies

- **Parent:** #41982
- **Blocks:** 4c of #41982

</details>
