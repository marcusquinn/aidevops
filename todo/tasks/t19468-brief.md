# t19468: fix(release): classify post-release deploy setup-lock contention (exit 75) as deferred, not PARTIAL RELEASE SUCCESS failure

Issue: GH#40992

## Origin

Interactive full-loop release of v3.39.316 (source PR #40981, release PR #40988), 2026-12-01.

## What

When the post-release agent sync in `run_post_release_agent_sync` gets exit 75 from `deploy-agents-on-merge.sh` (setup lock held by another in-flight deployment), classify it as **deployment deferred** (exit 76, the existing deferred path), not as a generic failure that prints `PARTIAL RELEASE SUCCESS ... post-publication gates failed` and `repair locally and rerun setup`.

This is the release-path sibling of #40154 / PR #40156, which fixed the same lock-timeout false failure for `aidevops update`.

## Why

Observed evidence (2026-12-01):

- `aidevops release reconcile 40981` at ~22:44Z verified all three public channels (GitHub release, npm 3.39.316, Homebrew 3.39.316, `RELEASE_REMOTE_STATE=published`), then ran the post-release agent sync.
- `deploy-agents-on-merge.sh` waited its 120 s ceiling (`wait_for_active_bundle_deploy`, `AIDEVOPS_DEPLOY_ACTIVE_BUNDLE_WAIT_TIMEOUT_S`) behind the scheduled auto-update, which was running `setup.sh --stage ai-session` (owner pid from `aidevops-auto-update check`) to deploy the same release. Its `deploy_aidevops_agents` stage alone took 552 s (`~/.aidevops/logs/setup-stage-timings.log`).
- Exit 75 reached `version-manager-release.sh:1087-1089`, which only exempts exits 0 and 2, so it returned 1. `run_post_publication_gates` (`:1122-1135`) then printed `PARTIAL RELEASE SUCCESS`, `Local deployment/convergence: failed (exit 1)`, and `repair locally and rerun setup`; reconcile exited 1.
- Nothing needed repair. After the auto-update finished, a second `aidevops release reconcile 40981` printed `Post-release aidevops runtime already contains release aceaccc633cf ... (verified no-op)` and `release:published tag=v3.39.316`.

Auto-update deploys a new release as soon as the version bumps, so this race is likely after most releases. The misleading "failed / repair locally" message makes an operator or agent investigate a healthy system or run setup again concurrently.

## Tier

`tier:standard`. Single exit-code classification change in one function plus message text; existing deferred contract (exit 76) and its reconcile handling already exist.

## How (Approach)

### Files to Modify

- EDIT: `.agents/scripts/version-manager-release.sh`, `run_post_release_agent_sync` around lines 1079-1090: when `sync_exit` is 75, print an info line that a concurrent setup deployment holds the lock (include the deploy script's lock-owner line from `sync_output`) and `return 76` instead of `print_error ... failed` / `return 1`.
- VERIFY (likely no change): `run_post_publication_gates` (`:1104-1139`) already maps `deployment_exit == 76` to the deferred message and `return 76`; confirm the deferred message suits lock contention (next action: rerun `aidevops release reconcile <source-PR>` after the active deployment finishes) and adjust wording only if needed.
- VERIFY: `.agents/scripts/full-loop-release-reconcile.sh:1595` handles `deployment_exit -eq 76` via `release_lane_defer_stale_runtime_recovery`; confirm the lane stays in a resumable, non-terminal state and is not marked failed.
- Reference pattern: PR #40156 (`aidevops.sh`, `_run_update_setup_transaction`) for how the update path treats a lock owned by an in-flight newer setup. An optional bounded handoff wait (poll `active_bundle_contains_expected_sha` until the lock owner exits) is acceptable, but the minimal fix is the 75 → 76 classification.

### Hazards and Compatibility

- Only exit 75 changes classification. Every other non-zero, non-2 exit must still return 1 and print `PARTIAL RELEASE SUCCESS`.
- Don't extend `wait_for_active_bundle_deploy`'s 120 s ceiling to setup's 900 s wait; that ceiling is deliberate (comment at `deploy-agents-on-merge.sh:359-360`).
- Hotfix propagation ordering in `run_post_publication_gates` must not change.

### Scope Boundaries

No changes to the setup lock, auto-update scheduling, or publication workflow.

### Files Scope

- `.agents/scripts/version-manager-release.sh`
- `.agents/scripts/tests/test-hot-deploy-flow.sh`

## Acceptance Criteria

- [ ] With `deploy-agents-on-merge.sh` returning 75, `run_post_publication_gates` returns 76 and prints the deferred message, not `PARTIAL RELEASE SUCCESS`.
- [ ] With any other non-zero, non-2 deploy exit, behaviour is unchanged (return 1, `PARTIAL RELEASE SUCCESS`).
- [ ] `release reconcile` after a lock-contention deferral leaves the lane resumable, and a later reconcile reaches `release:published` with the verified no-op path.
- [ ] `shellcheck .agents/scripts/version-manager-release.sh` is clean; `.agents/scripts/tests/test-hot-deploy-flow.sh` and `.agents/scripts/tests/test-version-manager-protected-publication.sh` pass. Extend the existing stubbed deploy-exit case in `test-hot-deploy-flow.sh` (around line 328) with an exit-75 case only if it's the cheapest proof.

## Relevant Files

- `.agents/scripts/version-manager-release.sh:1079-1139`
- `.agents/scripts/deploy-agents-on-merge.sh:351-387` (`wait_for_active_bundle_deploy`, returns 75)
- `.agents/scripts/full-loop-release-reconcile.sh:1595`
- `.agents/scripts/tests/test-hot-deploy-flow.sh:328`
- Precedent: #40154, PR #40156
