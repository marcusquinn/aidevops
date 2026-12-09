**Target repository:** marcusquinn/aidevops

<!-- aidevops:brief-schema=v2 -->

## Pre-flight (auto-populated by briefing workflow)

- [x] Memory recall: `stale_assignment_reset worker died dispatch` → 5 hits, none on claim-ready aborts under core cooldown
- [x] Discovery pass: open issue search for `claims_unavailable`, `worker_claim_ready_transition_failed` and `claim-release-retry` → no open duplicates. Related closed work: GH#41838 (bounded wait for `local_admission` deferrals on the ready transition), GH#34057 (sanitized deny reasons), GH#42301 (prelaunch renewal denial).
- [x] File refs verified against `origin/main` 1348396841
- [x] Tier: `tier:thinking`. The change is on the worker dispatch path (self-hosting) and must choose who can declare a dead same-device dispatch terminal.
- [x] Seeded draft PR decision: skipped. Two design options remain open (see How).

## Origin

- **Created:** 2026-12-09
- **Created by:** ai-interactive (maintainer-authorised)
- **Conversation context:** Read-only diagnosis of why #42309 never started work. The worker exited before the model ran, and the issue then stayed undispatchable for about 2 hours.

## What

When GitHub core quota is under pressure, a worker can abort at the claim `prelaunch → ready` transition (`worker_claim_ready_transition_failed reason=claims_unavailable`) after model selection and the canary already ran. Two outcomes are wrong:

1. **Wasted launch:** the transition gives up immediately on a `deferred_by=primary_cooldown` read deferral. It only waits for `deferred_by=local_admission`, and only inside a 60 s budget.
2. **Long lockout:** the terminal claim release also needs core quota, so it goes to the `claim-release-retry` queue. The dispatch comment stays non-terminal, and every redispatch is blocked as `dedup_active_claim_durable_launch` until the 7200 s active-worker window ends. This happens even though the same runner and device already know the worker PID is dead (the stale-assignment reset sees it).

Target outcome: a prelaunch abort caused by a GitHub read deferral is classified as a deferred launch, not a worker failure, and the issue becomes dispatchable again on the same device as soon as GitHub admission allows. It does not wait out the 2 h window.

## Why

Evidence from runner `alex-solovyev`, 2026-12-09 (UTC):

- #42309 attempt `attempt:0382c53b…`: worker launched 15:31:06. Prelaunch renewal took 33 s (15:31:06–15:31:39). The ready transition failed at 15:32:09 with `reason=claims_unavailable`. The same per-issue log shows `[gh-cooldown] primary-core active=true retry_at=1796830869` (15:41:09), while the prelaunch lease `expires_at=1796830697` (15:38:17). So waiting inside the current lease could not have succeeded.
- After the abort: `claim_release_retry_recorded` at 15:32:11. 70 minutes later the row still had `attempts=0` (the queue held 55 rows, 3 processed per pulse pass, rows sorted by file name). Stale-assignment reset at 16:02 reported `dispatch PID 463713 not running` and reset labels. The redispatch at 16:10 was still blocked: `non-terminal dispatch comment … active-worker window: 4834s remaining`.
- An issue in another (private) managed repo, same failure at 16:12:08 (`reason=claims_unavailable`, the transition took 49 s). A `deferred_by=local_admission` line appears only from the release path. The transition's own deferral details are lost, because `_hrw_transition_claim_ready` keeps only the allowlisted reason.
- `headless-prelaunch.log` lists 6 recent `worker_claim_ready_transition_failed` aborts: #42309 here and 5 in a private managed repo.
- Core quota was exhausted again at 16:39Z (`gh-cooldown-events.jsonl`: `github-core-primary-exhausted`, `/user`, 66 403s/min). This pressure recurs, so the abort path needs to degrade cleanly.

## Tier

### Tier checklist (verify before assigning)

- [ ] **Exact execution contract supplied?** No. The terminal-evidence design is open.
- [x] **Targets and reference pattern verified?**
- [ ] **No semantic or design decision remains?** Who may override the active-worker window remains open.
- [ ] **Bounded, reversible, low-consequence impact?** It touches dispatch dedup.
- [ ] **No stateful coordination to invent?** It involves lease, claim comment, local ledger and retry queue.
- [x] **Focused verification and rollback are explicit?**
- [ ] **No dispatch-path risk override?** The files are on the dispatch path.

**Selected tier:** `tier:thinking`

**Tier rationale:** Relaxing the active-worker window wrongly causes double dispatch. The override must be proven safe for multi-runner logins that share one GitHub account.

## PR Conventions

Leaf task. Use `Resolves #<this issue>`. Reference `Ref #42309` and `Ref #41838` for context.

## How (Approach)

### Progressive Context Plan

- **Read first:** `.agents/scripts/headless-runtime-worker-prepare.sh:602-626` (`_hrw_transition_claim_ready`): 60 s defer budget, stderr reduced to the allowlisted reason.
- **Read first:** `.agents/scripts/dispatch-claim-runtime.sh:204-273` (`_dch_local_admission_wait_seconds`, `_dch_gh_read_with_deferral`): only `deferred_by=local_admission` is waited on. `deferred_by=primary_cooldown` (emitted by `.agents/scripts/shared-gh-primary-cooldown.sh:95-110`) fails fast.
- **Read first:** `.agents/scripts/dispatch-dedup-helper.sh:724-760` (`_is_dispatch_comment_active`): the 7200 s window. The comment there says local process state cannot disprove a remote worker of the same login. The dispatch comment does carry `device=` and `attempt_id=` in its `aidevops:dispatch` marker.
- **Read first:** `.agents/scripts/headless-runtime-release-retry.sh:190-294` (`_hrrr_process_row`, `_hrrr_drain`): batch 3, file-name order, and the private row with lease, device and attempt evidence.
- **Load only if:** `.agents/scripts/pulse-issue-reconcile-stale.sh:500-520` (stale-assignment reset that already proves `dispatch PID not running` locally) and `:52-60` (drain invocation).
- **Load only if:** `.agents/scripts/headless-runtime-failure.sh:821` (where the retry row is recorded), `.agents/scripts/worker-terminal-health.py:21` (`COORDINATION_REASONS`).
- **Stop when:** the same-device terminal-evidence rule is chosen and justified, and the transition's deferral kind is visible in the per-issue log.

### Files to Modify

- `EDIT: .agents/scripts/headless-runtime-worker-prepare.sh:602-626`: keep the sanitized `DISPATCH_CLAIM_READ_DEFERRED` / `deferred_by=… retry_at=…` facts in the warning (no raw stderr, no tokens). On a read-deferral failure, set a distinct prelaunch outcome (for example `worker_claim_ready_deferred`) instead of a generic failure.
- `EDIT: .agents/scripts/dispatch-claim-runtime.sh:204-221`: decide whether `deferred_by=primary_cooldown` with `retry_at` inside the remaining budget is also waited on. It must stay bounded by the prelaunch lease expiry, and must never extend it.
- `EDIT: .agents/scripts/dispatch-dedup-helper.sh:724-760` **or** the release-retry path (choose one, see step 3).
- `EDIT: .agents/scripts/headless-runtime-release-retry.sh:263-294`: fair ordering, so fresh prelaunch-abort rows are not starved behind older rows (for example oldest `next_after` first, or prelaunch aborts first).
- `EDIT: .agents/scripts/tests/test-dispatch-atomic-lease.sh` / `.agents/scripts/tests/test-claim-release-retry.sh` / `.agents/scripts/tests/test-dispatch-dedup-helper-is-assigned.sh`: only to keep existing cases accurate if behaviour changes. Add a case only where an acceptance criterion needs it.

### Complete Write Surface

- **Callers/readers:** pulse `dispatch_with_dedup` → layer 5 dispatch-comment dedup. Headless runtime `cmd_run` → worker prepare → claim transition. Pulse normalize → `_normalize_deferred_claim_releases` and stale-assignment reset. `worker-terminal-health.py` and the `pr-checkpoint-continuation` release patterns consume the outcome reason.
- **Writers/mutation paths:** GitHub dispatch/claim comments (terminal markers), local `claim-release-retry/*.json` rows, dispatch negative cache (`dispatch-negative-cache/<repo>--<issue>`), local dispatch ledger.
- **Existing verification/tests:** `test-dispatch-atomic-lease.sh` (ready-transition deferral cases around lines 825-860), `test-claim-release-retry.sh`, `test-dispatch-dedup-helper-is-assigned.sh` (active-worker window cases around lines 585-629), `test-pulse-dispatch-negative-cache-material.sh`.
- **Schemas/config:** a new outcome reason must be added to every allowlist that enumerates `worker_claim_ready_transition_failed` (`rg -n worker_claim_ready_transition_failed .agents/scripts`).
- **Generated/deployed mirrors:** deployed runtime copy via `setup.sh`.
- **Migrations/backfills:** none. Existing retry rows keep their schema (`schema: 1`). Any new field must be optional.
- **Cleanup/rollback paths:** revert the PR. Retry rows and comments stay valid history.

### Implementation Steps

1. Make the transition's deferral cause observable. Log the sanitized `deferred_by` and `retry_at` from the helper's `DISPATCH_CLAIM_READ_DEFERRED` / transport lines next to `reason=claims_unavailable`.
2. Avoid the wasted launch where possible: when the deferral `retry_at` lies beyond the prelaunch lease expiry, exit with a distinct deferred outcome as soon as possible. Prefer before the canary if the transition can run earlier; record the decision in the PR.
3. Remove the 2 h lockout. Choose one option and justify it in the PR:
   - (a) **Same-device terminal evidence in dedup:** `_is_dispatch_comment_active` treats a non-terminal dispatch comment as inactive only when its marker `device=` equals the local device ID, its `attempt_id` has a local terminal prelaunch record (retry row or ledger), and the recorded PID is not running. Other devices sharing the login stay blocked as today.
   - (b) **Faster release replay:** the retry drain prioritises prelaunch-abort rows and replays them as soon as core admission returns, so the terminal marker is posted within one or two pulse passes.
4. Fix the drain ordering fairness in `_hrrr_drain` regardless of the option chosen in step 3.

### Hazards and Compatibility

- **Concurrency/atomicity:** option (a) must never unblock a comment from another device. Same login on several runners is a supported setup (see the comment at `dispatch-dedup-helper.sh:730`).
- **Migration/rollback:** additive reason and log fields. Older pulses ignore them and keep the 7200 s window.
- **Mixed-version/backward compatibility:** dispatch comments without `device=` or `attempt_id=` keep current behaviour.
- **Idempotency/retry:** replaying a release for an already-terminal claim must stay a no-op (existing `_hrff_release_dispatch_claim_attempt` guards).
- **Partial failure/recovery:** if evidence is missing or unreadable, fail closed to today's window.

### Verification Before Dispatch

```bash
.agents/scripts/linters-local.sh --changed
shellcheck .agents/scripts/headless-runtime-worker-prepare.sh .agents/scripts/dispatch-claim-runtime.sh .agents/scripts/dispatch-dedup-helper.sh .agents/scripts/headless-runtime-release-retry.sh
bash .agents/scripts/tests/test-dispatch-atomic-lease.sh
bash .agents/scripts/tests/test-claim-release-retry.sh
bash .agents/scripts/tests/test-dispatch-dedup-helper-is-assigned.sh
```

- **Surface mapping:** on a runner after deploy, a prelaunch claim-ready abort logs its `deferred_by` and `retry_at`. The issue is redispatched on the same device once GitHub admission recovers, not about 2 h after the dispatch comment. `rg "Deferred claim releases" ~/.aidevops/logs/pulse.log` shows fresh prelaunch rows resolving.
- **Broad verification trigger:** dispatch path change. Run the existing dispatch-claim, dedup and release-retry suites touched by the diff.

### Scope Boundaries

**Hard boundaries:** no change to lease TTLs, `DISPATCH_ACTIVE_WORKER_MAX_AGE` defaults, or pulse concurrency. No change to how core quota is spent (separate concern). No unblocking based on login alone.

**AI brief owner:** maintainer interactive session.

**Recovery:** preserve the current PR and use the structured runtime request in `reference/worker-discipline.md` when local recovery is unsafe.

### Files Scope

- `.agents/scripts/headless-runtime-worker-prepare.sh`
- `.agents/scripts/dispatch-claim-runtime.sh`
- `.agents/scripts/dispatch-claim-helper.sh`
- `.agents/scripts/dispatch-dedup-helper.sh`
- `.agents/scripts/headless-runtime-release-retry.sh`
- `.agents/scripts/headless-runtime-failure.sh`
- `.agents/scripts/worker-terminal-health.py`
- `.agents/scripts/pr-checkpoint-continuation-helper.sh`
- `.agents/scripts/pr_checkpoint_events.py`
- `.agents/scripts/pulse-draft-checkpoint-unblock.sh`
- `.agents/scripts/worker-lifecycle-common-escalation-gate.sh`
- `.agents/scripts/tests/test-dispatch-atomic-lease.sh`
- `.agents/scripts/tests/test-claim-release-retry.sh`
- `.agents/scripts/tests/test-dispatch-dedup-helper-is-assigned.sh`

## Acceptance Criteria

- [ ] A claim-ready transition failure caused by a GitHub read deferral logs the sanitized `deferred_by` and `retry_at` in the per-issue worker log.
- [ ] After a same-device prelaunch claim-ready abort, the issue is dispatchable again once GitHub admission recovers, with no wait for the 7200 s active-worker window (option a), or the terminal marker is posted within two pulse passes after admission recovers (option b).
- [ ] Negative: a non-terminal dispatch comment from another device, or one without matching local terminal evidence, still blocks for the full active-worker window.
- [ ] Negative: the transition never waits past the prelaunch lease expiry, and never retries sent writes.
- [ ] Fresh prelaunch-abort retry rows are not starved by older rows in `_hrrr_drain`.
- [ ] Changed-file lint and ShellCheck are clean, and the affected existing suites pass.

## Context & Decisions

- GH#41838 deliberately fails fast when `retry_at` is outside the budget. This task keeps that for the wait, but changes what the failure means for redispatch.
- Non-goal: reducing core-quota consumption (`/user` 403 bursts at 16:39Z). File separately if it persists.
- Non-goal: the never-bound worktree the abort leaves behind. That is covered by #42309.

## Relevant Files

- `.agents/scripts/headless-runtime-worker-prepare.sh:602` — ready transition
- `.agents/scripts/dispatch-claim-runtime.sh:204` — deferral wait parser
- `.agents/scripts/shared-gh-primary-cooldown.sh:95` — `primary_cooldown` deferral emitter
- `.agents/scripts/dispatch-dedup-helper.sh:724` — active-worker window
- `.agents/scripts/headless-runtime-release-retry.sh:263` — retry drain
- `.agents/scripts/pulse-issue-reconcile-stale.sh:510` — local worker-gone detection

## Dependencies

- **Blocked by:** none
- **Blocks:** timely redispatch under core-quota pressure
- **External:** none
