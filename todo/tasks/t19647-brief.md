<!-- aidevops:brief-schema=v2 -->

# lifecycle remediation phase 1: mechanism plus rule GH#42301 (never-bound worktrees after prelaunch lease failure)

## Pre-flight (auto-populated by briefing workflow)

- [x] Memory recall: `planned retirement FileNotFoundError absence reconcile lifecycle` → 5 hits — no remediation precedent
- [x] Discovery pass: no open PR touches `worker_lifecycle/cleanup.py` or `reclaim/unowned.py`; #42301 (narrowed to root cause) is in progress on another runner and touches only shell dispatch files
- [x] File refs verified: 9 refs checked against origin/main, all present
- [x] Tier: `tier:thinking` — grants automatic deletion authority (via archive-first retirement) to a new rule class
- [x] Seeded draft PR decision recorded: skipped — design decisions are recorded below; the worker owns the code shape

## Origin

- **Created:** 2026-12-09
- **Created by:** ai-interactive (maintainer decision)
- **Parent task:** #42308 (remediation parent), itself under #41982
- **Conversation context:** See #42308 "Decisions". The first rule cleans the never-bound worktrees described in #42301 (whose scope is now only the root cause).

## What

1. New package `worker_lifecycle/remediation/`. It provides a rule interface with: `defect` (for example `"GH#42301"`), `fixed_in`, `expires` (ISO date), `match(store, row) -> facts | None`, and an apply step limited to existing registry primitives. It also provides `run(store, rows, budget, apply)`, which returns per-rule counts `{matched, applied, refused:{reason:n}, expired}`.
2. `cleanup_pass` (`cleanup.py:247`) runs remediation as one bounded step under the existing pass lock, before the rotation. It adds `report["remediation"]` and writes the counts to the cleanup log line.
3. Switch: environment `AIDEVOPS_LIFECYCLE_REMEDIATION=report` matches and reports without applying. Default is apply.
4. Rule `gh42301_prelaunch_never_bound` matches a generation only when **all** of these hold:
   - admission `open`; the path exists and is directly under the managed worktree base (`legacy_discovery.managed_root()` / `absence.retired_parents` base);
   - the generation's only journaled event is `open-admission`: no `bindings` row, no runs, no `created-worktree` receipt;
   - the `open-admission` event is at least 6 hours old (constant in the rule). A launching worker binds within seconds;
   - the checked-out branch matches `^feature/auto-\d{8}-\d{6}-gh\d+$`. HEAD is not detached;
   - the tree is not locked (`reclaim.host.locked`).

   On match it calls `reclaim.unowned.authorize(store, path, generation, ["remediation:GH#42301", "gh<N>"])`. That re-checks never-bound plus `nothing_to_lose` (clean including untracked, HEAD contained in a remote) with a fingerprint compare-and-swap, journals `reclaim-unowned-authorized`, and closes the admission in one transaction. The existing pass then retires the tree archive-first through `never_owned_authorized`, exactly as `worker-registry.py reclaim-unowned --path` does today (`never_owned.py:104-124`).
5. `CLEANUP.md`: a short "Remediation rules" section covering the boundary rule, the action whitelist, the switch and rule expiry.

## Why

On one runner 26 never-bound worktrees exist on disk (45 never-bound admissions overall). Each matches a `prelaunch_lease_renewal_failed` worker log, 17/17 sampled. Nothing closes them: the cleanup pass holds them as `managed-admission-not-closed`, and Reclaim's branch references need a merged PR that never existed (`reclaim/branch.py:137`, `reference-unknown` / `reference-lookup-unavailable`). Every host running pulse accumulates them. An automatic, evidence-backed path cleans the backlog everywhere after `aidevops update`, with no per-host operator work.

## Tier

**Selected tier:** `tier:thinking`

**Tier rationale:** The task adds a new class of automatic deletion authority, even though the deletion still runs through archive-first retirement. The predicate boundary and the pass integration must be judged against registry invariants.

## PR Conventions

Leaf child of parent-task #42308: the PR closes this child issue and references the parent with `For #42308`.

## How (Approach)

### Progressive Context Plan

- **Read first:** `.agents/worker-lifecycle/worker_lifecycle/reclaim/unowned.py:1-125`: `authorize`, the payload, `close_unowned`, replay semantics.
- **Read first:** `.agents/worker-lifecycle/worker_lifecycle/never_owned.py:104-142` (`reclaim_unowned`): the operator path this rule automates.
- **Read first:** `.agents/worker-lifecycle/worker_lifecycle/cleanup.py:247-328` (`cleanup_pass`): lock, rows, holds, quarantine, report counters.
- **Load only if:** `.agents/worker-lifecycle/worker_lifecycle/cleanup_plan.py:81-88` (`never_owned_authorized`), if retirement after authorization does not proceed.
- **Load only if:** `.agents/worker-lifecycle/worker_lifecycle/reclaim/host.py:79-160` (`nothing_to_lose`, `locked`).
- **Stop when:** a scratch-registry run shows match → authorize → retire for the positive case, and every negative stays open.

### Files to Modify

- `NEW: .agents/worker-lifecycle/worker_lifecycle/remediation/__init__.py`: rule interface, rule list, `run`, switch, expiry warning.
- `NEW: .agents/worker-lifecycle/worker_lifecycle/remediation/gh42301_prelaunch_never_bound.py`: the rule.
- `EDIT: .agents/worker-lifecycle/worker_lifecycle/cleanup.py:247-328`: a bounded remediation step plus `report["remediation"]`.
- `EDIT: .agents/worker-lifecycle/CLEANUP.md`: the section described in What 5.
- `EDIT: .agents/worker-lifecycle/tests/test_reclaim.py`: focused cases (deletion authority justifies them). One positive case; negatives for bound run, creation receipt, too young, non-matching branch, dirty or untracked file, unpushed commit, report-only switch.

### Complete Write Surface

- **Callers/readers:** the pulse cleanup pass (`cleanup_pass`); the attribution report (`worker-registry.py` attribution, t19634) reads events. The new authorization reuses the existing event type, so no reader changes.
- **Writers/mutation paths:** only `reclaim.unowned.authorize` → `AdmissionRegistry.close_unowned`. Removal happens only in the existing archive-first `retire_worktree`.
- **Existing verification/tests:** `.agents/worker-lifecycle/tests/test_reclaim.py`; production `cleanup_worktrees.log` / pulse `Cleanup diagnostics`.
- **Schemas/config:** no schema change; one new environment switch.
- **Generated/deployed mirrors:** deployed runtime copy via `setup.sh`.
- **Migrations/backfills:** none separate. The backlog is handled by the rule itself.
- **Cleanup/rollback paths:** revert the PR, or set `AIDEVOPS_LIFECYCLE_REMEDIATION=report`. Authorizations already written stay valid and retire archive-first (`_refused` semantics, GH#38417).

### Hazards and Compatibility

- **Concurrency/atomicity:** `close_unowned` refuses if a run was admitted meanwhile. The fingerprint compare-and-swap refuses a tree changed during the check.
- **Migration/rollback:** additive; the same event type as Reclaim.
- **Mixed-version/backward compatibility:** older runtimes already honor `reclaim-unowned-authorized`.
- **Idempotency/retry:** the event is keyed per generation; a replay leaves the first authorization unchanged.
- **Partial failure/recovery:** a refused fact keeps the admission open and is counted under `refused`.

### Verification Before Dispatch

```bash
python3 -m pytest .agents/worker-lifecycle/tests/test_reclaim.py -q
.agents/scripts/linters-local.sh --changed
```

- **Surface mapping:** tests cover the predicate and the switch. On a runner after deploy, `report["remediation"]["GH#42301"].matched` is greater than 0, and the matched trees retire archive-first in later passes (`status: retired`, archive path present, branch kept).
- **Broad verification trigger:** Not required.

### Scope Boundaries

**Hard boundaries:** no direct removal in remediation code. No change to Reclaim's PR-reference rules. Do not touch the dispatch shell path (#42301). Rules never match a detached HEAD, a non-`feature/auto-*` branch, or a tree with any registry owner evidence.

**AI brief owner:** maintainer interactive session for parent #42308.

**Recovery:** preserve the current PR and use the structured runtime request in `reference/worker-discipline.md` when local recovery is unsafe.

### Files Scope

- `.agents/worker-lifecycle/worker_lifecycle/remediation/__init__.py`
- `.agents/worker-lifecycle/worker_lifecycle/remediation/gh42301_prelaunch_never_bound.py`
- `.agents/worker-lifecycle/worker_lifecycle/cleanup.py`
- `.agents/worker-lifecycle/CLEANUP.md`
- `.agents/worker-lifecycle/tests/test_reclaim.py`

## Acceptance Criteria

- [ ] A never-bound, clean, pushed, ≥6 h old `feature/auto-*-gh<N>` worktree under the managed base is authorized with reference `remediation:GH#42301` and then retired archive-first by the pass; the branch is kept.

  ```yaml
  verify:
    method: codebase
    pattern: "remediation:GH#42301"
    path: ".agents/worker-lifecycle/worker_lifecycle/remediation"
  ```

- [ ] Negative: a bound run, creation receipt, age under 6 h, other branch shape, detached HEAD, lock, dirty or untracked file, or unpushed commit keeps the admission open, and the refusal is counted.
- [ ] Negative: remediation code never calls removal primitives.

  ```yaml
  verify:
    method: codebase
    pattern: "rmtree|git.*worktree.*remove|retire_verified|os\\.remove"
    path: ".agents/worker-lifecycle/worker_lifecycle/remediation"
    expect: absent
  ```

- [ ] `AIDEVOPS_LIFECYCLE_REMEDIATION=report` matches and reports without writing.
- [ ] Per-rule counts appear in `report["remediation"]` and in the cleanup log line; an expired rule logs a deletion warning.
- [ ] Existing worker-lifecycle tests pass; changed-file lint is clean.

## Context & Decisions

All design decisions are listed in parent #42308 ("Decisions"). The operator equivalent today is `worker-registry.py reclaim-unowned --path <tree>`.

## Relevant Files

- `.agents/worker-lifecycle/worker_lifecycle/reclaim/unowned.py:91` — `authorize`
- `.agents/worker-lifecycle/worker_lifecycle/never_owned.py:104` — `reclaim_unowned`
- `.agents/worker-lifecycle/worker_lifecycle/cleanup.py:247` — `cleanup_pass`
- `.agents/worker-lifecycle/worker_lifecycle/reclaim/host.py:79` — `nothing_to_lose`
- `.agents/worker-lifecycle/worker_lifecycle/legacy_discovery.py:46` — `managed_root`
- `.agents/worker-lifecycle/worker_lifecycle/reclaim/branch.py:137` — why Reclaim refuses today

## Dependencies

- **Blocked by:** none (independent of the #42301 root-cause fix)
- **Blocks:** backlog cleanup on all hosts
- **External:** none
