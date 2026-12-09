<!-- aidevops:brief-schema=v2 -->

# lifecycle: registry cleanup pass closes never-bound generations that have nothing to lose

## Pre-flight (auto-populated by briefing workflow)

- [x] Memory recall: `worktree removal registry remediation triage docs atomicity` → 5 hits — none for never-bound core closure
- [x] Discovery pass: no open PR touches `worker_lifecycle/cleanup.py` or `never_owned.py`; #42301 (root cause of lease denial) touches only shell dispatch files
- [x] File refs verified: 8 refs checked against origin/main, all present
- [x] Tier: `tier:thinking` — new automatic registry transition with deletion consequence (archive-first)
- [x] Seeded draft PR decision recorded: skipped — the worker owns the code shape

## Origin

- **Created:** 2026-12-09 (rewritten from a remediation-rule brief by maintainer decision)
- **Created by:** ai-interactive
- **Parent task:** #41982 (t19626)
- **Conversation context:** Triage rule in `reference/worktree-removal-triage.md` (docs PR pending): a state that a crash can produce belongs in the registry core, not an expiring remediation rule. Admission opens at enrollment (`enrollment.py:248`) before the worker admits its run, so a worker killed in that window (OOM, reboot, aborted dispatch) leaves the same state as the GH#42301 lease denial.

## What

The registry cleanup pass automatically closes and retires **never-bound** generations whose trees have nothing to lose, with no operator command and no defect-specific signature.

A generation qualifies only when **all** hold:

- admission `open`; the path exists under the managed worktree base and its repository is in the maintenance scope (same scope the pass already applies);
- never bound: no `bindings` row, no runs, no `created-worktree` receipt (the existing never-owned definition, `never_owned.py:49-63`). Interactive worktrees always have a binding and a receipt, so they never qualify;
- the `open-admission` event is older than a grace period (named constant, 6 h). The grace is **liveness only**: it avoids pre-empting a dispatch that is about to admit its worker. It is not safety evidence;
- the tree is not locked;
- `reclaim.unowned.authorize` succeeds: it rechecks never-bound and `nothing_to_lose` (clean including untracked files, HEAD contained in a remote ref) with a fingerprint compare-and-swap, journals `reclaim-unowned-authorized` and closes admission in one transaction.

The pass then retires the tree archive-first through the existing `never_owned_authorized` path, as `worker-registry.py reclaim-unowned --path` does today (`never_owned.py:104-124`). Branches are kept.

A never-bound tree that fails `nothing_to_lose` (dirty, untracked files, unpushed commits) stays held as today and reaches `needs-attention` via the hold policy; it is never archived-and-removed automatically by this change.

## Why

On one runner 45 never-bound admissions are open and 26 of those trees exist on disk. Nothing closes them: the pass holds them as `managed-admission-not-closed`, and Reclaim needs a merged PR that never existed (`reclaim/branch.py:137`). Every pulse host accumulates them. A crash between enrollment and admission is a normal fault in the registry's failure model (`DESIGN.md` "Failure acceptance matrix"), so the registry itself must converge on this state.

## Tier

**Selected tier:** `tier:thinking`

**Tier rationale:** adds an automatic registry transition that leads to removal; the race with a launching worker must be reasoned about.

## PR Conventions

Leaf child of #41982: the PR closes this issue and references the parent with `For #41982`.

## How (Approach)

### Progressive Context Plan

- **Read first:** `.agents/worker-lifecycle/worker_lifecycle/never_owned.py:40-142`: never-owned definition and the operator path to automate. Reuse its helpers; do not duplicate predicates.
- **Read first:** `.agents/worker-lifecycle/worker_lifecycle/reclaim/unowned.py:1-125`: `authorize`, payload, replay semantics.
- **Read first:** `.agents/worker-lifecycle/worker_lifecycle/cleanup.py:247-328` (`cleanup_pass`): lock, rows, holds, report counters.
- **Load only if:** `.agents/worker-lifecycle/worker_lifecycle/cleanup_plan.py:81-88` (`never_owned_authorized`), if retirement after authorization does not proceed.
- **Load only if:** `.agents/worker-lifecycle/worker_lifecycle/launch.py:95-150` and `admission.py:180-190`, to confirm a late worker launch is refused (`AdmissionClosed`) after closure.
- **Stop when:** a disposable-store run shows authorize → retire for the positive case and every negative stays open.

### Files to Modify

- `EDIT: .agents/worker-lifecycle/worker_lifecycle/cleanup.py`: authorize qualifying never-bound rows inside the pass, under the existing lock and budget; count them in the report and the log line.
- `EDIT: .agents/worker-lifecycle/worker_lifecycle/never_owned.py`: expose the shared check if needed; keep `reclaim-unowned` behaviour unchanged.
- `EDIT: .agents/worker-lifecycle/CLEANUP.md`: document the transition in "Registry-driven cleanup pass".
- `EDIT: .agents/worker-lifecycle/tests/test_reclaim.py`: focused cases (new deletion authority justifies them).

### Complete Write Surface

- **Callers/readers:** `cleanup_pass`; attribution report (reads the existing event type, no change).
- **Writers/mutation paths:** only `reclaim.unowned.authorize` → `AdmissionRegistry.close_unowned`; removal only via existing archive-first retirement.
- **Existing verification/tests:** `.agents/worker-lifecycle/tests/test_reclaim.py`; production `cleanup_worktrees.log`.
- **Schemas/config:** none.
- **Generated/deployed mirrors:** deployed runtime via `setup.sh`.
- **Migrations/backfills:** none; the backlog converges through normal passes.
- **Cleanup/rollback paths:** revert the PR. Authorizations already written stay valid and retire archive-first (GH#38417 semantics).

### Hazards and Compatibility

Answer each in the PR "Reliability" section (`reference/worktree-removal-triage.md` section 5):

- **Race with a launching worker:** closure and admission are serialized by the registry writer. Either the worker admitted first (then `close_unowned` refuses and the tree stays), or closure committed first and the worker's admission fails closed with `AdmissionClosed`. Verify the dispatch records a terminal outcome for that refusal and does not retry in a loop on the same path.
- **Crash points:** crash after authorization, before retirement → next pass retires via `never_owned_authorized`; crash during retirement → existing planned-retirement recovery.
- **Tree changed between check and commit:** fingerprint compare-and-swap refuses.
- **Idempotency:** authorization event keyed per generation; replay changes nothing.
- **Mixed versions:** older runtimes already honour `reclaim-unowned-authorized`.
- **Budget:** authorization work counts against the pass budget and limit; leftover rows wait for the next pass.

### Verification Before Dispatch

```bash
python3 -m pytest .agents/worker-lifecycle/tests/test_reclaim.py -q
.agents/scripts/linters-local.sh --changed
```

- **Surface mapping:** tests cover the predicate, the race and replay. On a runner after deploy, the cleanup log shows never-bound authorizations > 0 and those trees retire in later passes (archive present, branch kept).
- **Broad verification trigger:** Not required.

### Scope Boundaries

**Hard boundaries:** no defect-specific matching (branch shape, issue number, outcome strings). No direct removal outside existing retirement. No change to Reclaim's PR-reference rules. No change to the dispatch shell path (#42301). Never touch a tree with any binding, run, creation receipt, lock, dirty/untracked file or unpushed commit.

**AI brief owner:** maintainer interactive session.

**Recovery:** preserve the current PR and use the structured runtime request in `reference/worker-discipline.md` when local recovery is unsafe.

### Files Scope

- `.agents/worker-lifecycle/worker_lifecycle/cleanup.py`
- `.agents/worker-lifecycle/worker_lifecycle/never_owned.py`
- `.agents/worker-lifecycle/CLEANUP.md`
- `.agents/worker-lifecycle/tests/test_reclaim.py`

## Acceptance Criteria

- [ ] A never-bound, clean, pushed generation older than the grace period is authorized by the pass and then retired archive-first; the branch is kept.
- [ ] Negative: a binding, run, creation receipt, age under the grace period, lock, dirty or untracked file, or unpushed commit keeps the admission open and is counted as held.
- [ ] Race: when a run is admitted between the check and the closure, closure is refused and the tree stays; when closure commits first, a later admission fails with `AdmissionClosed` and the dispatch ends with a recorded outcome.
- [ ] Replay: running the pass twice writes no second authorization.
- [ ] No defect-specific predicates.

  ```yaml
  verify:
    method: codebase
    pattern: "feature/auto-|42301|prelaunch"
    path: ".agents/worker-lifecycle/worker_lifecycle/cleanup.py"
    expect: absent
  ```

- [ ] Existing worker-lifecycle tests pass; changed-file lint is clean.

## Relevant Files

- `.agents/worker-lifecycle/worker_lifecycle/never_owned.py:49` — never-owned definition
- `.agents/worker-lifecycle/worker_lifecycle/never_owned.py:104` — `reclaim_unowned`
- `.agents/worker-lifecycle/worker_lifecycle/reclaim/unowned.py:91` — `authorize`
- `.agents/worker-lifecycle/worker_lifecycle/cleanup.py:247` — `cleanup_pass`
- `.agents/worker-lifecycle/worker_lifecycle/cleanup_plan.py:81` — `never_owned_authorized`
- `.agents/worker-lifecycle/worker_lifecycle/enrollment.py:248` — admission opens at enrollment
- `.agents/worker-lifecycle/worker_lifecycle/admission.py:185` — late admission refused
- `.agents/worker-lifecycle/worker_lifecycle/reclaim/branch.py:137` — why Reclaim refuses today

## Dependencies

- **Blocked by:** none (independent of the #42301 root-cause fix)
- **Blocks:** backlog cleanup on all hosts
- **External:** none
