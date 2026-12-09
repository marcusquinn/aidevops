<!-- aidevops:brief-schema=v2 -->

# lifecycle: terminally reconcile planned retirements whose source, private container and Git admin dir are all gone

## Pre-flight (auto-populated by briefing workflow)

- [x] Memory recall: `planned retirement FileNotFoundError absence reconcile lifecycle` → 5 hits — no lesson on this failure; one notes #41982 phase-4 gate counts from 2026-12-15
- [x] Discovery pass: 9 commits / 0 open PRs touch target files recently (latest PR #42222 for GH#42174, PR #42154, PR #42110, PR #42070); no open claimed issue on this symptom
- [x] File refs verified: 8 refs checked against main 1ea71bada4, all present
- [x] Tier: `tier:thinking` — retirement-journal and preservation semantics span cleanup, absence and retirement modules
- [x] Seeded draft PR decision recorded: skipped — issue-only; the terminal event shape is the worker's design choice within the stated constraints

## Origin

- **Created:** 2026-12-09
- **Created by:** ai-interactive (maintainer-authorised)
- **Parent task:** #41982
- **Conversation context:** Disk/worktree diagnosis on a busy runner found the lifecycle cleanup pass failing the same ~20 generations every cycle with `FileNotFoundError` (errno 2). Evidence summary is in the #42174 comment 7523691967. PR #42222 (GH#42174, junk-admission reconciliation) did not cover this case.

## What

When a generation has a journaled `retirement-planned` event, but its source path, its private `.lifecycle-retire-*` container and its `.git/worktrees/<name>` admin directory are all gone, the cleanup pass must record one terminal, idempotent outcome and release the admission. It must not raise `FileNotFoundError` every cycle.

- New terminal event, for example `retirement-absence-reconciled` (status such as `planned-retirement-absent-reconciled`). The final name is the worker's choice; keep it additive and consistent with `worktree-absence-reconciled` in `absence.py`.
- Preservation claim: when a `wip-preserved` event (or the plan's own `preservation_id`) exists and its preservation evidence is still resolvable (archive receipt / wip-base ref recorded by the preservation step), record that `preservation_id` as verified. Otherwise record `preservation="unverified"` and surface the generation as `needs_attention`.
- No filesystem deletion, no ref deletion, no recursive cleanup. Only the registry admission is released and the journal is appended.

## Why

- Observed: about 20 distinct generations fail every pass (`_counter: failed, reason: FileNotFoundError, errno: 2, status: unavailable`), about 9 per cycle. Cleanup logs show `failed=10`.
- Each failure is recorded as a failed resume, so these rows keep their place in the rotation. Example generation `7737ae45-…` (worktree `…-gh44897`) has the event chain `admit, bind, close-admission, worktree-recovery-authorized, wip-preserved, retirement-planned, retirement-staging-escalated, retirement-staging-verify-failed`. Its source, container and admin dir are absent. Its `wip-preserved` archive and `refs/aidevops/wip-base/<preservation_id>` ref do exist.
- These failures add budget and log noise to every pass, inflate the `failed` metric that #41982 phase gates read, and leave admissions open forever.

## Tier

### Tier checklist (verify before assigning)

- [ ] **Exact execution contract supplied?** No; the event shape and the preservation-verification check are left to the worker.
- [x] **Targets and reference pattern verified?**
- [ ] **No semantic or design decision remains?** The preservation-evidence check is still open.
- [ ] **Bounded, reversible, low-consequence impact?** It changes terminal registry semantics.
- [ ] **No stateful coordination to invent?** Ordering between the planned journal, absence and admission release is involved.
- [x] **Focused verification and rollback are explicit?**
- [x] **No dispatch-path risk override?** worker-lifecycle Python is not listed in `.agents/configs/self-hosting-files.conf`.

**Selected tier:** `tier:thinking`

**Tier rationale:** The task defines when a journaled retirement may be declared finished without its private tree, and what preservation it may claim. That is a data-preservation decision across `cleanup.py`, `absence.py` and `retirement.py`.

## PR Conventions

Leaf task under parent #41982. Use a closing keyword only for this child issue. Reference the parent with `For #41982`.

## How (Approach)

### Progressive Context Plan

- **Read first:** `.agents/worker-lifecycle/worker_lifecycle/cleanup.py:98-130` (`_candidate`). If a plan exists, it jumps straight to `retire_worktree` and never calls `reconcile_absence`.
- **Read first:** `.agents/worker-lifecycle/worker_lifecycle/retirement.py:258-312` (`_finish`). Line 275 `container.resolve(strict=True)` raises `FileNotFoundError` when the container is gone. Lines 290-293 already accept "target gone + `removing` journaled + admin gone" as finished, but only when the container still exists.
- **Read first:** `.agents/worker-lifecycle/worker_lifecycle/absence.py:144-165`. `reconcile_absence` returns `retry-required` whenever a planned event exists (lines 163-164). A planned generation can therefore never be absence-reconciled.
- **Load only if:** `.agents/worker-lifecycle/worker_lifecycle/legacy_staging.py:71-89` (ESCALATED / HALF_STATE / VERIFY_FAILED, `VERIFY_FAILURE_LIMIT = 3`), if the staging-escalation events interact. GH#41545 HALF_STATE covers staging containers only, not a planned retirement without a container.
- **Load only if:** `.agents/worker-lifecycle/worker_lifecycle/interrupted_removal.py:109-138` (`resume_first`, `journaled_removals`, `resume_failed`), if the rows are journaled `removing` and are being resumed first.
- **Stop when:** the exact raising call, the terminal predicate and the preservation check are pinned.

### Files to Modify

- `EDIT: .agents/worker-lifecycle/worker_lifecycle/retirement.py:258-312`: add a terminal branch for the case where the planned container, target and admin dir are all absent (source absent too). Do not raise `FileNotFoundError`.
- `EDIT: .agents/worker-lifecycle/worker_lifecycle/cleanup.py:98-130`: route the planned + absent case into the new terminal path, and count it as `reconciled` in `cleanup_pass`, not `failed`.
- `EDIT: .agents/worker-lifecycle/worker_lifecycle/absence.py:144-165`: only if the worker places the terminal reconciliation here instead of in `retirement.py`. Keep one owner.
- Other files only under "Integration scope recovery" (for example `legacy_staging.py`, `interrupted_removal.py`, or registry compaction readers).

### Complete Write Surface

- **Callers/readers:** `cleanup_pass` → `_retire_candidate` → `finished_candidate` / `_candidate` → `retire_worktree` → `_finish`. `cleanup_worktree` (absent source → `planned_generation`). Hold schedule and quarantine record results (`HoldSchedule`, `CleanupQuarantine`). Event compaction for absence-reconciled generations (PR #42070, `archived_event_payload`).
- **Writers/mutation paths:** `LifecycleRegistry._event` journal append. `DELETE FROM generation_admissions` (admission release, as in `_finish` and `_commit_absence`).
- **Existing verification/tests:** worker-lifecycle test suite under `.agents/worker-lifecycle/` (run the existing suite; add a regression case only if no existing case covers the planned-absent branch). Production: the pulse `Cleanup diagnostics` log line.
- **Schemas/config:** event payloads are JSON in `events`; there is no schema migration. The new event type must be additive.
- **Generated/deployed mirrors:** deployed copy under the runtime agents dir is refreshed by `setup.sh`; no generated files.
- **Migrations/backfills:** existing stuck generations reconcile on the next pass. No separate backfill.
- **Cleanup/rollback paths:** none. The task is explicitly no-deletion. Revert the PR to roll back; already-written terminal events stay inert history.

### Implementation Steps

1. Reproduce from the registry (read-only): select admissions whose `planned` event exists, then check `source`, `container` and `git_directory` from the plan payload. Expect about 20 rows on an affected runner.
2. Define the terminal predicate. It applies only when the plan exists, the `retired` event does not exist, and source path, container, container/tree and admin dir are all absent (`os.path.lexists` false), while the parent dir of the source still exists or is covered by `RetiredParents`. Any partial presence keeps the current behaviour.
3. Preservation: verified only when the plan's `preservation_id` matches a `wip-preserved` (or archive receipt) event whose recorded evidence is still resolvable. Otherwise use `unverified` plus `needs_attention`. Never claim verified preservation without evidence.
4. In one write transaction: append the terminal event (idempotent event id via `_event_id(generation, "<name>")`) and release the admission. Replays return the stored event, as `_previous_absence` does.
5. `cleanup_pass`: map the new status to the `reconciled` counter. Make sure `resume_failed` does not quarantine or back off on it.

### Hazards and Compatibility

- **Concurrency/atomicity:** keep the generation `_lock`. Re-check absence inside the write transaction (pattern: `_commit_absence`).
- **Migration/rollback:** additive event; old readers ignore an unknown type. Rollback leaves the events inert.
- **Mixed-version/backward compatibility:** an older runtime that sees the released admission no longer selects the generation, which is safe.
- **Idempotency/retry:** deterministic event id; a second pass returns the prior event.
- **Partial failure/recovery:** if the container or tree reappears or is partially present, do not reconcile. Fall back to the existing `_finish` path.

### Verification Before Dispatch

```bash
python3 -m pytest .agents/worker-lifecycle -q -k "retire or absence or cleanup"
.agents/scripts/linters-local.sh --changed
```

- **Surface mapping:** the tests cover `_finish` / `_candidate` / `reconcile_absence`. On the runner, after deploy, the next `Cleanup diagnostics` lines show the formerly failing generations once as reconciled and then no longer.
- **Broad verification trigger:** Not required.

### Recoverability Checkpoint

- [ ] Focused functional verification passes
- [ ] WIP commit created before broad gates
- [ ] Evidence-triggered broad verification: not required

### Scope Boundaries

**Hard boundaries:** no deletion of worktrees, containers, refs or archives. No change to hold TTLs or cleanup budgets. Do not touch the never-bound admission path (separate concern).

**AI brief owner:** maintainer interactive session for parent #41982.

**Recovery:** preserve the current PR and use the structured runtime request in `reference/worker-discipline.md` when local recovery is unsafe.

### Files Scope

- `.agents/worker-lifecycle/worker_lifecycle/retirement.py`
- `.agents/worker-lifecycle/worker_lifecycle/cleanup.py`
- `.agents/worker-lifecycle/worker_lifecycle/absence.py`

## Acceptance Criteria

- [ ] A planned generation with source, container, tree and admin dir all absent ends with one terminal event and a released admission, and is counted as `reconciled`.

  ```yaml
  verify:
    method: codebase
    pattern: "retirement-absence-reconciled|planned-retirement-absent"
    path: ".agents/worker-lifecycle/worker_lifecycle"
  ```

- [ ] Preservation is claimed as verified only with a matching, resolvable preservation record; otherwise `unverified` plus `needs_attention`.
- [ ] Negative: no path, container, ref or archive is deleted by the new branch, and a partially present container or tree keeps the existing `_finish` behaviour.
- [ ] The existing worker-lifecycle tests pass, and changed-file lint is clean.

## Context & Decisions

- The maintainer chose a terminal reconciliation without deletion over keeping retries forever.
- Non-goal: never-bound admissions left by failed prelaunch lease renewal. That is a separate follow-up.
- PR #42222 (GH#42174) handles junk admissions below a retired parent, but not planned retirements (`reconcile_absence` exits early when a plan exists).

## Relevant Files

- `.agents/worker-lifecycle/worker_lifecycle/retirement.py:258` — `_finish`
- `.agents/worker-lifecycle/worker_lifecycle/cleanup.py:98` — `_candidate`
- `.agents/worker-lifecycle/worker_lifecycle/absence.py:163` — planned early exit
- `.agents/worker-lifecycle/worker_lifecycle/interrupted_removal.py:109` — `resume_first`
- `.agents/worker-lifecycle/worker_lifecycle/legacy_staging.py:71` — staging escalation constants

## Dependencies

- **Blocked by:** none
- **Blocks:** clean `failed` metrics for #41982 phase gates
- **External:** none
