<!-- aidevops:brief-schema=v2 -->

# dispatch: worker that fails prelaunch lease renewal leaves a never-bound worktree and open lifecycle admission behind

> **Scope narrowed (maintainer, 2026-12-09):** this task is only (1) surface the `DISPATCH_LEASE_TRANSITION_DENIED` reason and (2) find and fix the root cause of the denial. Closure of never-bound generations (backlog and future) moved to the remediation mechanism: parent #42308, rule #42309. See the scope comment on #42301.

## Pre-flight (auto-populated by briefing workflow)

- [x] Memory recall: `planned retirement FileNotFoundError absence reconcile lifecycle` → 5 hits — no lesson on prelaunch renewal failures
- [x] Discovery pass: no open PR or issue mentions "prelaunch lease" (gh search); recent lifecycle PRs #42222, #42255 do not touch this exit path
- [x] File refs verified: 6 refs checked against origin/main dcbd8ca7dd, all present
- [x] Tier: `tier:thinking` — the change sits on the worker dispatch path (headless runtime, self-hosting) and must pick the release owner for a never-bound generation
- [x] Seeded draft PR decision recorded: skipped — root cause of the denial is unknown because the deny reason is discarded

## Origin

- **Created:** 2026-12-09
- **Created by:** ai-interactive (maintainer-authorised)
- **Parent task:** #41982
- **Conversation context:** A read-only diagnosis of why ~50 worktrees of one busy managed repo are never removed found that most are fresh worker worktrees whose worker died within seconds at prelaunch. Companion child: #42299 (planned-retirement FileNotFoundError).

## What

1. When the worker's prelaunch lease renewal is denied, the warning and the external outcome name the deny reason (`DISPATCH_LEASE_TRANSITION_DENIED reason=<…>` from `dispatch-claim-helper.sh`). Today it is discarded.
2. A worker that exits on `prelaunch_lease_renewal_failed` before ever binding to its generation must not leave a permanent open admission. Either the exit path releases or closes the never-bound generation, or the cleanup pass gets an owner-free closure for this proven case (no PR, no commits, clean tree, terminal `prelaunch_lease_renewal_failed` outcome). The worktree contents are deleted only through the normal registry retirement (archive-first); nothing is force-removed.
3. Diagnose and fix the actual cause of the denial, which follows a successful dispatcher renewal 3 seconds earlier.

## Why

Evidence from one runner, 2026-12-09:

- 32 per-issue pulse logs contain `Dispatch prelaunch lease expired before worker startup — deferring session issue-N` (`headless-runtime-run.sh:152`).
- Example sequence for one issue: `dispatcher_prelaunch_lease_renew_done` at 04:45:47Z, then the worker `prelaunch_lease_renew_start` at 04:45:50Z, then the warning. The dispatcher renewed fine; the worker renewal 3 s later was denied.
- The lifecycle registry holds 45 open never-bound admissions. For the 40 in this repo the only event is `open-admission`: no bindings, no runs, no `created-worktree` receipt. 26 still exist on disk (clean, 0 ahead).
- The issue numbers of the existing never-bound worktrees match the prelaunch-failure logs: 17 of 17 sampled.
- The cleanup pass skips them every cycle as `managed-admission-not-closed`. They can close only via finished-PR evidence. These issues have no PR, and the PR lookup also fails with `reference-lookup-unavailable` when GitHub core quota is low.
- Result: worktrees accumulate (disk, rotation budget, noise), and every redispatch creates another one.

## Tier

### Tier checklist (verify before assigning)

- [ ] **Exact execution contract supplied?** No; the release owner and the root cause are open.
- [x] **Targets and reference pattern verified?**
- [ ] **No semantic or design decision remains?** Exit-path release vs cleanup-side closure is still open.
- [ ] **Bounded, reversible, low-consequence impact?** It touches the dispatch path and admission closure.
- [ ] **No stateful coordination to invent?** Ordering between lease, claim and admission is involved.
- [x] **Focused verification and rollback are explicit?**
- [ ] **No dispatch-path risk override?** The headless runtime is listed in `.agents/configs/self-hosting-files.conf`.

**Selected tier:** `tier:thinking`

**Tier rationale:** The change is on the dispatch path, and it requires a decision on who may close a never-bound generation and on what evidence.

## PR Conventions

Leaf task under parent #41982. Use a closing keyword only for this child issue. Reference the parent with `For #41982`.

## How (Approach)

### Progressive Context Plan

- **Read first:** `.agents/scripts/headless-runtime-run.sh:140-159`: the prelaunch renew step and its early `return 1`.
- **Read first:** `.agents/scripts/headless-runtime-worker-ownership.sh:398-417` (`_hrw_renew_dispatch_prelaunch_lease`). It calls `dispatch-claim-helper.sh transition prelaunch … 2>/dev/null || return 1`, so the deny reason is lost.
- **Read first:** `.agents/scripts/dispatch-claim-helper.sh:1442-1452` (`_transition_deny`, the allowlisted reasons) and `:1536+` (`cmd_transition`: `_resolve_runner`, `_fetch_claims` from GitHub, token match, owner/device/session/phase checks).
- **Read first:** `.agents/worker-lifecycle/worker_lifecycle/admission.py:203` (`close_unowned`: journals evidence and closes a generation with no binding and no creation receipt in one transaction). This is the existing primitive for never-owned closure. Reclaim's evidence path is `reclaim/unowned.py` (`authorize`).
- **Load only if:** `.agents/scripts/headless-runtime-worker-finish.sh:722` (`_hrw_release_worker_worktree`): it shows how the normal finish path releases the worktree; the prelaunch exit never reaches it.
- **Load only if:** `.agents/worker-lifecycle/worker_lifecycle/cleanup.py:133-160` (`_admit_finished`), if the closure is placed on the cleanup side.
- **Stop when:** the deny reason for a reproduced failure is known and the release owner is chosen.

### Files to Modify

- `EDIT: .agents/scripts/headless-runtime-worker-ownership.sh:398-417`: capture the `DISPATCH_LEASE_TRANSITION_DENIED reason=` line instead of discarding stderr; return it to the caller.
- `EDIT: .agents/scripts/headless-runtime-run.sh:150-156`: include the reason in the warning and the external outcome; release or close the never-bound generation on this exit (if the exit-path option is chosen).
- `EDIT: .agents/scripts/dispatch-claim-helper.sh`: only if the root cause is in `cmd_transition`, for example a phase/session mismatch after the dispatcher's own renewal.
- Cleanup-side alternative: `.agents/worker-lifecycle/worker_lifecycle/cleanup.py` or `reclaim/unowned.py`, under "Integration scope recovery".

### Complete Write Surface

- **Callers/readers:** pulse dispatch → headless runtime `cmd_run` → prelaunch renew. Pulse launch validation ("no active worker process within 35s"). The external outcome is consumed by pulse retry classification (`_HRFF_RETRY_CLASS_INFRASTRUCTURE`).
- **Writers/mutation paths:** GitHub claim comments (lease transitions), the local dispatch ledger (`dispatch-ledger-helper.sh renew`), lifecycle registry admissions/events.
- **Existing verification/tests:** existing suites under `.agents/scripts/tests/` covering dispatch-claim transitions and headless-runtime worktree claims (`test-headless-runtime-worktree-tests-claims.sh`); worker-lifecycle Python tests. Production: per-issue pulse logs and `cleanup_worktrees.log`.
- **Schemas/config:** none expected. A new closure event type must be additive.
- **Generated/deployed mirrors:** the deployed runtime copy via `setup.sh`.
- **Migrations/backfills:** existing never-bound admissions need one reconciliation path. Either the new cleanup-side closure covers them, or document a bounded one-time operator command. No deletion without archive-first retirement.
- **Cleanup/rollback paths:** revert the PR; closure events stay inert history.

### Implementation Steps

1. Make the deny reason visible (smallest change, ship first if useful): capture stderr from the transition call and log it.
2. Reproduce on a runner and record which reason fires (`lease_unmatched`, `claims_unavailable`, `session_mismatch`, `phase_disallowed`, …). Fix the cause or document why the denial is correct.
3. Choose the release owner for the never-bound generation:
   - (a) the worker exit path closes its own generation (it knows the session and path), or
   - (b) the cleanup pass closes never-bound generations whose dispatch ended with a terminal prelaunch outcome.
   Record the decision in the PR. Reuse `close_unowned` semantics: no binding, no creation receipt, evidence journaled.
4. Ensure the existing archive-first retirement then removes the clean tree. Do not remove directly.

### Hazards and Compatibility

- **Concurrency/atomicity:** a redispatch of the same issue may create a new generation while the old one closes. Close only the generation recorded for this attempt, inside the registry writer transaction (`close_unowned` refuses if a run was admitted meanwhile).
- **Migration/rollback:** additive events; rollback leaves admissions as today.
- **Mixed-version/backward compatibility:** older cleanup ignores the new closure evidence and keeps holding, which is safe.
- **Idempotency/retry:** the `close_unowned` replay returns False without rewriting.
- **Partial failure/recovery:** if closure fails, the current behaviour (held) remains. Log it, do not block the worker exit.

### Verification Before Dispatch

```bash
.agents/scripts/linters-local.sh --changed
shellcheck .agents/scripts/headless-runtime-run.sh .agents/scripts/headless-runtime-worker-ownership.sh
```

- **Surface mapping:** on a runner after deploy, a prelaunch failure log line names its reason. The next cleanup passes show the never-bound generation closed, then retired archive-first. The count of open never-bound admissions stops growing.
- **Broad verification trigger:** dispatch path change. Run the existing dispatch-claim and headless-runtime suites touched by the diff.

### Scope Boundaries

**Hard boundaries:** no direct `rm`/`git worktree remove` of worker trees. No change to lease TTLs or pulse concurrency without evidence. Do not touch the planned-retirement path (#42299).

**AI brief owner:** maintainer interactive session for parent #41982.

**Recovery:** preserve the current PR and use the structured runtime request in `reference/worker-discipline.md` when local recovery is unsafe.

### Files Scope

- `.agents/scripts/headless-runtime-run.sh`
- `.agents/scripts/headless-runtime-worker-ownership.sh`
- `.agents/scripts/dispatch-claim-helper.sh`
- `.agents/worker-lifecycle/worker_lifecycle/cleanup.py`
- `.agents/worker-lifecycle/worker_lifecycle/reclaim/unowned.py`

## Acceptance Criteria

- [ ] A prelaunch renewal failure logs its `DISPATCH_LEASE_TRANSITION_DENIED` reason.

  ```yaml
  verify:
    method: codebase
    pattern: "prelaunch.*2>/dev/null \\|\\| return 1"
    path: ".agents/scripts/headless-runtime-worker-ownership.sh"
    expect: absent
  ```

- [ ] A generation whose worker exited on `prelaunch_lease_renewal_failed` with no binding and no creation receipt is closed with journaled evidence, and is then retired archive-first by the normal pass.
- [ ] Negative: a generation with any admitted run, creation receipt, commits ahead or dirty state is never closed by the new path.
- [ ] The root cause of the denial after a successful dispatcher renewal is identified in the PR, and fixed or justified.
- [ ] Changed-file lint and ShellCheck are clean; the affected existing suites pass.

## Context & Decisions

- Quota exhaustion was the first hypothesis. The timing evidence (dispatcher renew OK, worker renew denied 3 s later) makes it unproven, so step 1 makes the reason observable before deciding.
- Non-goal: planned-retirement FileNotFoundError (#42299).

## Relevant Files

- `.agents/scripts/headless-runtime-run.sh:151` — prelaunch failure exit
- `.agents/scripts/headless-runtime-worker-ownership.sh:398` — renewal, stderr discarded
- `.agents/scripts/dispatch-claim-helper.sh:1442` — deny reasons
- `.agents/scripts/dispatch-claim-helper.sh:1536` — `cmd_transition`
- `.agents/worker-lifecycle/worker_lifecycle/admission.py:203` — `close_unowned`
- `.agents/scripts/headless-runtime-worker-finish.sh:722` — normal worktree release

## Dependencies

- **Blocked by:** none
- **Blocks:** worktree accumulation on busy runners
- **External:** none
