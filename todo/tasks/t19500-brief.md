<!-- aidevops:brief-schema=v2 -->

# Follow-up to PR #41257: scheduler enable failure can abort setup.sh, and the shared systemd host check is unused

## Origin

- **Created:** 2026-12-03
- **Session:** opencode (interactive)
- **Created by:** ai-interactive (review of PR #41257)
- **Conversation context:** PR #41257 (GH#41251, t19498) made Linux scheduler
  detection host-based. Review found five issues; the worker fixed one (the
  `test-legacy-dashboard-launchagent-cleanup.sh` ratchet, commit `ec9d910404`) and
  merged at 2026-12-03T19:05Z as `7b56785055`. The remaining four are now in
  `main` and are collected here.

## What

Two outcomes:

1. A failed `systemctl --user enable` during `setup.sh` reports the failure and
   lets the remaining schedulers install, instead of aborting the setup run.
   User-invoked `enable` commands keep exiting non-zero.
2. The shared `aidevops_systemd_host` function is the single systemd-host gate
   actually called by every scheduler decision site, instead of six inline copies
   of `[[ -d /run/systemd/system ]]`, with the stale cron-fallback comments and
   the inconsistent `daemon-reload` handling cleaned up.

## Why

**Item 1 is a behaviour regression already in `main`.** PR #41257 changed
`_install_scheduler_linux` so its systemd branch can `return 1`
(`.agents/scripts/setup/modules/schedulers-linux.sh:543`). That function
previously always returned 0 (warn, continue). It is called bare — not in a
condition, not followed by `||` — from at least:

- `.agents/scripts/setup/modules/schedulers.sh:159, 277, 371, 463, 624, 638`
- `.agents/scripts/setup/modules/schedulers-platform.sh:142, 272, 432, 647, 865, 927, 1067, 1163, 1275, 1410`
- `.agents/scripts/setup/modules/schedulers-pulse.sh:653, 1191`

`.agents/scripts/setup/modules/schedulers.sh:43` and `setup.sh:6` both set
`set -Eeuo pipefail`, and `.agents/scripts/setup/modules/setup-postflight.sh:38-59`
calls the `setup_*` functions bare. Confirmed the Bash semantics empirically: with
`set -Eeuo pipefail`, a nested function returning 1 from a bare call exits the
shell — neither the statement after it nor the outer caller's remaining
statements run.

Concrete consequence: on a systemd host where one `systemctl --user enable`
fails, `setup.sh` now aborts partway through postflight, leaving the remaining
schedulers uninstalled. At `schedulers.sh:624` the failure additionally skips the
screen-activity sampler install at `:638`. That is a wider outage than the bug
PR #41257 fixed, which broke a single schedule.

`setup.sh` is a batch installer of ~18 schedules. A per-item failure should be
reported, not fatal. The honest non-zero exit belongs in the user-invoked
commands, where PR #41257 already implemented it correctly
(`repo-sync-helper.sh:887`, `repo-aidevops-health-helper.sh:1284`,
`auto-update-helper-scheduler.sh:437,444`) — those stay as they are.

**Item 2 is the original task's requirement, not met.** GH#41251 asked for "one
shared function in `platform-detect.sh`, used by every place listed above instead
of its own `systemctl --user status`". The function was created
(`.agents/scripts/platform-detect.sh:45`) but is called only from
`_detect_linux_scheduler` at `:53`. All six other decision sites inline the check
with a comment saying "same as aidevops_systemd_host", in two different forms:

| Site | Current form |
|---|---|
| `.agents/scripts/setup/modules/schedulers-linux.sh:51` | `[[ "$(uname -s)" == "Linux" && -d /run/systemd/system ]]` |
| `.agents/scripts/deferred-job-scheduler.sh:218` | `[[ "$(uname -s)" == "Linux" && -d /run/systemd/system ]]` |
| `.agents/scripts/pulse-session-helper.sh:172` | `[[ -d /run/systemd/system ]]` |
| `.agents/scripts/repo-sync-helper.sh:124` | `[[ -d /run/systemd/system ]]` |
| `.agents/scripts/setup/modules/migrations.sh:2816` | `[[ ! -d /run/systemd/system ]]` |
| `.agents/scripts/setup/modules/migrations.sh:2924` | `[[ -d /run/systemd/system ]]` |

So the duplication the task set out to remove still exists — the probe changed
from `systemctl --user status` to a path test, in six copies. The next change to
the host-detection rule has to find and edit all seven places, which is exactly
the failure mode that produced GH#41251 (GH#37751 patched one site and the rest
kept flipping).

## Tier

### Tier checklist

- [x] **Exact execution contract supplied?** Every file, line and intended shape is named.
- [x] **Targets and reference pattern verified?** Verified against merge commit `7b56785055`; sourcing pattern at `repo-sync-helper.sh:112-117`.
- [ ] **No semantic or design decision remains?** The worker must decide, per site, whether sourcing `platform-detect.sh` is safe or an inline fallback is required, and must confirm no remaining bare caller of `_install_scheduler_linux` relies on a non-zero return.
- [x] **Bounded, reversible, low-consequence impact?** Shell-local; revert is a single PR revert.
- [x] **No stateful coordination to invent?** Independent edits behind one function.
- [x] **Focused verification and rollback are explicit?** See Verification.
- [x] **No dispatch-path risk override?** Not in `.agents/configs/self-hosting-files.conf`.

**Selected tier:** `tier:standard`

**Tier rationale:** Contract and line references are supplied, but the sourcing
decision per call site and the audit of ~18 bare callers under `set -e` need
judgement rather than a mechanical substitution.

## PR Conventions

Leaf task — PR body uses a closing keyword for this issue. Reference PR #41257 as
`Ref #41257` for context, never a closing keyword (it is already merged).

## How (Approach)

### Worker Quick-Start

```bash
# 1. The shared function that must become the single gate:
#    .agents/scripts/platform-detect.sh:36-50  (aidevops_systemd_host)

# 2. The sourcing pattern to copy (guarded, already in the tree):
#    .agents/scripts/repo-sync-helper.sh:112-117

# 3. Every remaining inline copy to replace:
git grep -n "run/systemd/system" -- .agents/scripts

# 4. Every bare caller to audit for the set -e hazard:
git grep -n "_install_scheduler_linux" -- .agents/scripts/setup/modules

# 5. Confirm the set -e context:
git grep -n "^set -" -- setup.sh .agents/scripts/setup/modules/schedulers.sh
```

Critical facts:

- `.agents/scripts/pulse-dispatch-worker-systemd.sh:223` deliberately keeps a
  richer condition (`-d /run/systemd/system || -n "$INVOCATION_ID"`, then a user
  service probe) for transient worker units. Leave it alone; it is not a
  scheduler-backend decision.
- `_install_scheduler_linux` already receives a `fail_msg` argument (`$9`) in all
  ~18 call sites. The non-systemd branch uses it at `schedulers-linux.sh:556`.
  Reuse it for the systemd-failure message instead of inventing new wording.
- `platform-detect.sh` runs `_aidevops_detect_platform` immediately on source
  (`:198`) and exports the `AIDEVOPS_*` variables. Sourcing it from setup modules
  is therefore not side-effect free — check for variable collisions before
  choosing the sourcing route in `schedulers-linux.sh` and `migrations.sh`.
- `aidevops_systemd_host` is documented as an "Exported function"
  (`platform-detect.sh:20-22`) but there is no `export -f`; it is only available
  to sourcing callers. Either export it or correct the wording as part of item 2.

### Files to Modify

- `EDIT: .agents/scripts/setup/modules/schedulers-linux.sh:538-545` — systemd
  enable failure prints `fail_msg` plus a `systemctl --user status <unit>` hint
  and returns 0, so `setup.sh` continues. Do not restore any cron fallback here.
- `EDIT: .agents/scripts/setup/modules/schedulers-linux.sh:162` — stale comment
  "Returns 0 on success, 1 if systemd enable fails (caller should fall back to
  cron)"; the caller no longer falls back to cron.
- `EDIT: .agents/scripts/setup/modules/schedulers-platform.sh:924` — stale comment
  "Linux / WSL: prefer systemd user timer, fall back to cron"; cron now applies
  only to hosts without `/run/systemd/system`.
- `EDIT: .agents/scripts/setup/modules/schedulers-linux.sh:47-53` — `_systemd_user_available`
  calls `aidevops_systemd_host`.
- `EDIT: .agents/scripts/deferred-job-scheduler.sh:216-220` — `_dj_systemd_available`
  calls `aidevops_systemd_host`.
- `EDIT: .agents/scripts/pulse-session-helper.sh:167-178` — `get_scheduler_name`
  calls `aidevops_systemd_host`.
- `EDIT: .agents/scripts/repo-sync-helper.sh:120-127` — the `platform-detect.sh`-absent
  fallback branch calls `aidevops_systemd_host` or documents why it cannot.
- `EDIT: .agents/scripts/setup/modules/migrations.sh:2815-2817` and `:2921-2925` —
  call `aidevops_systemd_host`.
- `EDIT: .agents/scripts/platform-detect.sh:18-22` — either `export -f aidevops_systemd_host`
  or correct the "Exported function" wording to "Function available to sourcing callers".
- `EDIT: .agents/scripts/repo-sync-helper.sh:885` and
  `.agents/scripts/repo-aidevops-health-helper.sh:1282` — resolve the
  `systemctl --user daemon-reload || true` inconsistency against
  `auto-update-helper-scheduler.sh:435-442`, which treats a reload failure as
  fatal. Pick one behaviour and apply it to all three; currently the reload error
  is printed and then ignored.

### Complete Write Surface

- **Callers/readers:** `_install_scheduler_linux` callers listed in Why (18 sites
  across `schedulers.sh`, `schedulers-platform.sh`, `schedulers-pulse.sh`) —
  audit each for reliance on a non-zero return; `AIDEVOPS_SCHEDULER` readers
  (`attribution-detection-helper.sh`, `auto-update-helper.sh`,
  `auto-update-helper-scheduler.sh`, `macos-local-checks.sh`,
  `repo-aidevops-health-helper.sh`, `repo-sync-helper.sh`, `routine-helper.sh`)
  need no change.
- **Writers/mutation paths:** systemd unit writes (`_install_scheduler_systemd`,
  `_refresh_auto_update_systemd_units`, the unit heredocs in `repo-sync-helper.sh`
  and `repo-aidevops-health-helper.sh`); crontab writes (`_install_scheduler_cron`,
  `_enable_cron`, `_cmd_enable_cron`) — unchanged, still the non-systemd backend.
- **Existing verification/tests:** `test-systemd-unit-generation.sh`,
  `test-scheduler-dedup-linux.sh`, `test-deferred-job-helper.sh`,
  `test-repo-sync-helper-status.sh`, `test-repo-aidevops-health.sh`,
  `test-auto-update-health-check.sh` (GH#37751 cases),
  `test-legacy-dashboard-launchagent-cleanup.sh` (updated by `ec9d910404` — must
  stay green), `test-schedulers-pulse-interval.sh`,
  `test-platform-fix-regression-evidence.sh`,
  `test-launchd-install-if-changed.sh`, `test-mirror-sync-helper.sh` and
  `test-routine-tracking-updates.sh` (these three stub
  `_install_scheduler_linux() { return 0; }`, so a contract change must stay
  compatible with the stubs).
- **Schemas/config:** evidence-backed N/A — `AIDEVOPS_SCHEDULER` is an env
  override, no config key involved.
- **Generated/deployed mirrors:** `~/.aidevops/agents/` is refreshed by
  `setup.sh --non-interactive`; edit repo copies only.
- **Migrations/backfills:** `migrate_cron_to_systemd` (`migrations.sh:2810`) is
  marker-gated (`cron-to-systemd-v2-done`) and only removes cron entries with a
  matching installed timer — keep that property when swapping its gate.
- **Cleanup/rollback paths:** `_reconcile_linux_scheduler_duplicate`,
  `_remove_auto_update_cron_duplicate`, the `disable` commands in the three
  helpers — unchanged.

### Implementation Steps

1. Fix the setup-abort risk first, as the smallest high-value change. In
   `schedulers-linux.sh`, the systemd-failure branch becomes a visible,
   non-fatal report:

   ```bash
   else
   	# systemd host: never fall back to cron (it may not exist). Report and
   	# continue — setup.sh installs ~18 schedules and must not abort on one
   	# (schedulers.sh and setup.sh both run under `set -Eeuo pipefail`, and
   	# setup-postflight.sh calls every setup_* function bare). The honest
   	# non-zero exit lives in the user-invoked `enable` commands.
   	print_error "${fail_msg} — systemd enable failed for ${service_name}"
   	print_error "  diagnose with: systemctl --user status ${service_name}.timer"
   fi
   ```

   Then confirm no caller depended on the brief `return 1` contract introduced by
   PR #41257, and update the `:162` comment.

2. Make `aidevops_systemd_host` the single gate. For each of the six sites, prefer
   sourcing `platform-detect.sh` using the guarded pattern already in the tree:

   ```bash
   local _pd_path
   _pd_path="$(dirname "${BASH_SOURCE[0]}")/platform-detect.sh"
   if [[ -f "$_pd_path" ]]; then
   	# shellcheck source=platform-detect.sh
   	source "$_pd_path"
   fi
   ```

   Where sourcing is genuinely unsafe (for example if the immediate
   `_aidevops_detect_platform` run would clobber variables a setup module relies
   on), keep an inline check but state the specific reason in the comment rather
   than "same as aidevops_systemd_host". Note each such exception in the PR body
   so the exceptions are reviewable.

3. Resolve the `daemon-reload` inconsistency across the three helpers and remove
   the two stale cron comments.

4. Decide and apply the `export -f` question for `aidevops_systemd_host`.

### Hazards and Compatibility

- **Concurrency/atomicity:** evidence-backed N/A — read-only host check, no shared state.
- **Migration/rollback:** `migrate_cron_to_systemd` stays marker-gated and
  timer-matched; revert restores current behaviour.
- **Mixed-version/backward compatibility:** three test files stub
  `_install_scheduler_linux() { return 0; }`; the new contract must remain
  compatible with a stub that always succeeds.
- **Idempotency/retry:** enable paths stay idempotent. Item 1 deliberately makes
  setup tolerant again; it must not become silent — the failure text is the
  acceptance evidence.
- **Partial failure/recovery:** if `enable --now` fails after unit files are
  written, the files remain on disk, setup continues, and the printed diagnosis
  names the unit to inspect.
- **Sourcing side effects:** `platform-detect.sh` executes detection on source and
  exports `AIDEVOPS_*`; verify no setup module depends on an un-exported or
  differently-valued variable of the same name before adding the source.

### Complexity Impact

- **Target function:** `_install_scheduler_linux` in
  `.agents/scripts/setup/modules/schedulers-linux.sh:510`
- **Current line count:** ~50 lines (function); file 630 lines
- **Estimated growth:** −3 lines in the function; +~6 lines per sourcing site
- **Projected post-change:** function ~50 lines, file ~650 lines
- **Action required:** None — well under the 100-line function and 1500-line file gates.

### Verification Before Dispatch

```bash
# Item 1: a failing systemd enable must not abort a batch install.
# Reproduce with a stub that fails, then assert later schedules still install
# and the shell did not exit early.
bash .agents/scripts/tests/test-systemd-unit-generation.sh
bash .agents/scripts/tests/test-routine-tracking-updates.sh
bash .agents/scripts/tests/test-launchd-install-if-changed.sh
bash .agents/scripts/tests/test-mirror-sync-helper.sh

# Item 2: detection unchanged and still stable on a systemd host.
bash .agents/scripts/platform-detect.sh
bash .agents/scripts/tests/test-scheduler-dedup-linux.sh
bash .agents/scripts/tests/test-deferred-job-helper.sh
bash .agents/scripts/tests/test-auto-update-health-check.sh
bash .agents/scripts/tests/test-legacy-dashboard-launchagent-cleanup.sh
bash .agents/scripts/tests/test-repo-sync-helper-status.sh

# Changed-file lint:
.agents/scripts/linters-local.sh --changed
```

- **Surface mapping:** `test-systemd-unit-generation.sh` plus the three
  `_install_scheduler_linux`-stubbing suites cover the contract change in item 1;
  `platform-detect.sh` and the scheduler/deferred/auto-update suites cover item 2
  and prove the GH#41251 fix still holds;
  `test-legacy-dashboard-launchagent-cleanup.sh` guards the ratchet fixed in
  `ec9d910404`; `linters-local.sh --changed` covers ShellCheck on all touched
  scripts.
- **Broad verification trigger:** Not required — no shared config, dependency
  graph or release infrastructure change.

### Recoverability Checkpoint

- [ ] Focused functional verification passes: `bash .agents/scripts/platform-detect.sh` and `test-systemd-unit-generation.sh`
- [ ] WIP commit created before broad gates: `wip: scheduler follow-up for PR #41257`
- [ ] Evidence-triggered broad verification: not required — reason above

### Scope Boundaries

**Hard boundaries:** Do not restore any cron fallback on a systemd host — that is
the defect GH#41251 fixed. Do not change the non-zero exits in the user-invoked
`enable` commands (`repo-sync-helper.sh:887`,
`repo-aidevops-health-helper.sh:1284`, `auto-update-helper-scheduler.sh:437,444`).
Do not touch `pulse-dispatch-worker-systemd.sh:223`. Do not change
`_resolve_status_backend` (`auto-update-helper.sh:1040`) or its tests. Do not
widen `AIDEVOPS_SCHEDULER` override coverage here — that is a separate filed
task with its own blast radius. Do not change unit file content, intervals or
`OnCalendar` values.

**AI brief owner:** filing interactive session (marcusquinn/aidevops)

**Recovery:** preserve the PR and use the structured runtime request in
`reference/worker-discipline.md` if local recovery is unsafe.

### Files Scope

- `.agents/scripts/platform-detect.sh`
- `.agents/scripts/setup/modules/schedulers-linux.sh`
- `.agents/scripts/setup/modules/schedulers-platform.sh`
- `.agents/scripts/setup/modules/migrations.sh`
- `.agents/scripts/deferred-job-scheduler.sh`
- `.agents/scripts/pulse-session-helper.sh`
- `.agents/scripts/repo-sync-helper.sh`
- `.agents/scripts/repo-aidevops-health-helper.sh`

## Acceptance Criteria

- [ ] A failing `systemctl --user enable` inside `_install_scheduler_linux` prints
      an actionable error naming the unit and does **not** abort the caller; a
      batch install continues to the next schedule.

  ```yaml
  verify:
    method: bash
    run: "bash .agents/scripts/tests/test-systemd-unit-generation.sh"
  ```

- [ ] Negative: no cron fallback is reintroduced on a systemd host.

  ```yaml
  verify:
    method: codebase
    pattern: "_scheduler_prepare_cron_fallback"
    path: ".agents/scripts/setup/modules/schedulers-linux.sh"
  ```

  (The helper must still exist for the non-systemd branch; the systemd-failure
  branch must not call it. Confirm by reading the branch, not the count alone.)

- [ ] Every scheduler-backend decision calls `aidevops_systemd_host`; any
      remaining inline `-d /run/systemd/system` outside `platform-detect.sh` and
      `pulse-dispatch-worker-systemd.sh` carries a specific documented reason.

  ```yaml
  verify:
    method: bash
    run: "test \"$(git grep -c 'aidevops_systemd_host' -- .agents/scripts | wc -l)\" -ge 6"
  ```

- [ ] The user-invoked `enable` commands still exit non-zero on a systemd host
      when `systemctl --user enable` fails.

  ```yaml
  verify:
    method: codebase
    pattern: "not falling back to cron on a systemd host"
    path: ".agents/scripts"
  ```

- [ ] Stale comments are gone: no comment claims the caller falls back to cron
      after a systemd enable failure.

  ```yaml
  verify:
    method: codebase
    pattern: "caller should fall back to cron"
    path: ".agents/scripts"
    expect: absent
  ```

- [ ] `daemon-reload` failure handling is consistent across
      `repo-sync-helper.sh`, `repo-aidevops-health-helper.sh` and
      `auto-update-helper-scheduler.sh`.
- [ ] Detection still returns `systemd` on a systemd host, including while
      `systemctl --user status` returns non-zero (the GH#41251 fix holds).

  ```yaml
  verify:
    method: bash
    run: "test ! -d /run/systemd/system || bash .agents/scripts/platform-detect.sh | grep -q '^AIDEVOPS_SCHEDULER=systemd'"
  ```

- [ ] Existing suites pass: `test-systemd-unit-generation.sh`,
      `test-scheduler-dedup-linux.sh`, `test-deferred-job-helper.sh`,
      `test-auto-update-health-check.sh`,
      `test-legacy-dashboard-launchagent-cleanup.sh`,
      `test-repo-sync-helper-status.sh`, `test-routine-tracking-updates.sh`,
      `test-launchd-install-if-changed.sh`, `test-mirror-sync-helper.sh`.
- [ ] Changed-file lint clean: `.agents/scripts/linters-local.sh --changed`.

## Context & Decisions

- Item 1 chose "report and continue" over "return 1 and update ~18 bare call
  sites" because `setup.sh` is a batch installer: aborting on one schedule leaves
  the rest uninstalled, which is worse than the single broken schedule GH#41251
  fixed. Updating 18 bare calls under `set -Eeuo pipefail` also risks one missed
  site becoming a silent setup abort on a host with a real failure.
- An aggregated end-of-setup summary of failed schedules was considered and
  deliberately left out of scope as an enhancement, not part of this defect.
- Item 2 keeps the possibility of documented inline exceptions because
  `platform-detect.sh` executes detection and exports variables on source, which
  may not be safe inside every setup module. The requirement is a specific
  reason, not the current generic "same as aidevops_systemd_host" comment.
- Reviewed at PR head `6aec2e12aa`; the worker then added `ec9d910404` (ratchet
  test fix) and merged `7b56785055`. The four items here were not addressed.
- Prior art: GH#41251/PR #41257 (this change), GH#37751 (status-output-only fix
  that left detection flipping — the precedent for why one shared gate matters),
  GH#17695 Finding C (helpers delegating to `platform-detect.sh`), GH#17695
  Finding A (`_reconcile_linux_scheduler_duplicate`).

## Relevant Files

- `.agents/scripts/setup/modules/schedulers-linux.sh:538-545` — the `return 1` to
  make non-fatal; `:162` stale comment; `:47-53` the probe to delegate.
- `.agents/scripts/setup/modules/schedulers.sh:43` — `set -Eeuo pipefail`;
  `:624` and `:638` show a failure skipping the next install.
- `.agents/scripts/setup/modules/setup-postflight.sh:38-59` — bare `setup_*` calls.
- `.agents/scripts/platform-detect.sh:36-53` — the shared function and its only
  current caller.
- `.agents/scripts/repo-sync-helper.sh:112-117` — the guarded sourcing pattern to copy.
- `.agents/scripts/pulse-dispatch-worker-systemd.sh:223` — intentionally richer
  check, out of scope.

## Dependencies

- **Blocked by:** none
- **Blocks:** safe `setup.sh` runs on systemd hosts where one timer fails; a
  single-point host-detection rule for future changes.
- **External:** none.

## Estimate Breakdown

| Phase | Time | Notes |
|-------|------|-------|
| Research/read | 25m | Line references supplied; the main read is the ~18 caller audit |
| Implementation | 1h | 1 behaviour fix, 6 delegations, 2 comments, 1 consistency fix |
| Verification | 30m | 9 existing suites plus detection checks and changed-file lint |
| **Total** | **~2h** | |

Line numbers are at merge commit `7b567850551cac522892bbb0a7eb167e04121ed7`.
