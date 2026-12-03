<!-- aidevops:brief-schema=v2 -->

# AIDEVOPS_SCHEDULER overrides the backend only in three helpers, not in setup, migrations, pulse or deferred jobs

## Origin

- **Created:** 2026-12-03
- **Session:** opencode (interactive)
- **Created by:** ai-interactive (review of PR #41257)
- **Conversation context:** Reviewing PR #41257 (GH#41251) found that the
  documented `AIDEVOPS_SCHEDULER` override is honoured by only three of the eight
  scheduler-backend decision sites, and that `platform-detect.sh` overwrites an
  explicitly set value when sourced. Deliberately kept out of PR #41257 and its
  follow-up (GH#41260) because it changes behaviour on paths where the variable
  never had any effect.

## What

`AIDEVOPS_SCHEDULER` is honoured consistently: one resolution point decides the
Linux scheduler backend, an explicitly set value wins everywhere that decides a
backend, and sourcing `platform-detect.sh` no longer silently discards an
operator's explicit choice. Where honouring the override is deliberately not
supported, that is documented rather than silent.

## Why

`.agents/reference/platform-support.md:232` states "`AIDEVOPS_SCHEDULER`
overrides detection". That is true only for consumers that check the variable
*before* sourcing `platform-detect.sh`:

- `.agents/scripts/repo-sync-helper.sh:111`
- `.agents/scripts/repo-aidevops-health-helper.sh:132`
- `.agents/scripts/auto-update-helper-scheduler.sh:54`

It is ignored by every other backend decision:

- `.agents/scripts/setup/modules/schedulers-linux.sh:51` `_systemd_user_available`
  — this is the `setup.sh` path, covering roughly 18 schedules
- `.agents/scripts/deferred-job-scheduler.sh:218` `_dj_systemd_available`
- `.agents/scripts/pulse-session-helper.sh:172` `get_scheduler_name`
- `.agents/scripts/setup/modules/migrations.sh:2816` `migrate_cron_to_systemd`
- `.agents/scripts/setup/modules/migrations.sh:2924` `cleanup_legacy_dashboard_launchagent`

Additionally, `platform-detect.sh` runs `_aidevops_detect_platform` immediately on
source (`:198`) and assigns `AIDEVOPS_SCHEDULER` unconditionally from detection,
so an explicitly set value is overwritten. Verified on a systemd host: with
`AIDEVOPS_SCHEDULER=cron` exported before `source .agents/scripts/platform-detect.sh`,
the result is `override=systemd detected=systemd`. The override therefore is not
implemented in detection at all — it is an accident of which consumers happen to
check the variable first.

This mattered less before PR #41257 because a cron fallback existed: an operator
who wanted cron on a systemd host often got it when the `systemctl --user status`
probe failed. PR #41257 correctly removed that fallback, so there is now no way
to choose cron on a systemd host for the setup, migration, pulse or deferred-job
paths — and no diagnostic saying the request was ignored.

Scope note: this is a behaviour change on paths where the variable never applied.
It is filed separately from GH#41260 for exactly that reason; the blast radius is
larger than the defect GH#41251 fixed.

## Tier

### Tier checklist

- [x] **Exact execution contract supplied?** Partially — all eight sites and the
      clobbering line are named, but the resolution design is the task's output.
- [x] **Targets and reference pattern verified?** Verified at merge commit `7b56785055`.
- [ ] **No semantic or design decision remains?** The central decisions are open:
      whether the override is honoured everywhere or explicitly refused on some
      paths, and whether `platform-detect.sh` must stop clobbering an explicit value.
- [ ] **Bounded, reversible, low-consequence impact?** Reversible, but it changes
      scheduling behaviour during `setup.sh` and a cron-to-systemd migration.
- [ ] **No stateful coordination to invent?** `migrate_cron_to_systemd` mutates
      crontab and units; honouring the override there needs explicit ordering care.
- [x] **Focused verification and rollback are explicit?** See Verification.
- [x] **No dispatch-path risk override?** Not in `.agents/configs/self-hosting-files.conf`.

**Selected tier:** `tier:thinking`

**Tier rationale:** The consequential decision — does an operator-set
`AIDEVOPS_SCHEDULER=cron` force cron installation on a systemd host during setup
and migration, or is it refused with a diagnostic — is unresolved, and it governs
whether the migration path may remove working systemd timers.

## PR Conventions

Leaf task — PR body uses a closing keyword for this issue. Reference `Ref #41260`
and `Ref #41257` for context, never a closing keyword for those.

## How (Approach)

### Progressive Context Plan

- **Read first:** `.agents/scripts/platform-detect.sh:36-60` and `:180-200` —
  shows the detection function, the unconditional assignment, and the
  `AIDEVOPS_SCHEDULER_DETECTED` export that already distinguishes detection from
  override. This decides whether a fix belongs in detection or in a new resolver.
- **Read next:** `.agents/scripts/repo-sync-helper.sh:104-128` — the existing
  consumer-side override pattern that currently works, and the shape any shared
  resolver must preserve.
- **Load only if:** `.agents/scripts/setup/modules/migrations.sh:2805-2860` — only
  when deciding whether the override may influence `migrate_cron_to_systemd`,
  which removes cron entries that have a matching installed timer.
- **Load only if:** `.agents/reference/platform-support.md:225-240` — when writing
  the corrected documentation.
- **Why:** the decision is whether an operator may force cron on a systemd host,
  and the migration path is the one place where honouring that could remove
  working timers.
- **Stop when:** the resolution point, the refusal-vs-honour decision per path,
  and the diagnostic wording are settled.

### Decisions To Resolve

1. **Honour or refuse.** Does `AIDEVOPS_SCHEDULER=cron` on a systemd host install
   cron schedules, or is it refused with a clear message? Consider: cron may not
   exist on the host (the original GH#41251 failure was `crontab: command not
   found` on NixOS), so honouring the override can produce no working scheduler at
   all. A refusal that names the reason may be the better contract, with the
   override remaining meaningful on hosts where both backends exist.
2. **Resolution point.** One shared resolver (extending `aidevops_systemd_host`,
   or a new `aidevops_scheduler_backend` that applies the override once), versus
   keeping the consumer-side pattern and extending it to the five missing sites.
   The shared resolver is preferred if it does not force unsafe sourcing into
   setup modules — see the sourcing side-effect hazard below.
3. **`platform-detect.sh` clobbering.** Should sourcing preserve an explicitly set
   `AIDEVOPS_SCHEDULER` while still reporting detection in
   `AIDEVOPS_SCHEDULER_DETECTED`? The two variables already exist for this
   distinction (`:185-186`), and `_resolve_status_backend`
   (`.agents/scripts/auto-update-helper.sh:1043`) already compares them, so
   preserving the explicit value is likely correct — but it changes what every
   current sourcing caller observes, so each must be checked.
4. **Migration safety.** May the override influence `migrate_cron_to_systemd` and
   `cleanup_legacy_dashboard_launchagent` at all, given they mutate crontab and
   units? A defensible answer is "no, migrations follow the host" with a
   documented reason.
5. **Unsupported values.** `AIDEVOPS_SCHEDULER=launchd` on Linux, or an unknown
   string: today these flow through unvalidated. Decide whether to validate and
   refuse.

### Files Likely Involved

- `.agents/scripts/platform-detect.sh:36-60`, `:180-200` — detection, assignment,
  and the detected/effective split.
- `.agents/scripts/setup/modules/schedulers-linux.sh:47-53` — setup path probe.
- `.agents/scripts/deferred-job-scheduler.sh:216-220`.
- `.agents/scripts/pulse-session-helper.sh:164-180`.
- `.agents/scripts/setup/modules/migrations.sh:2815-2817`, `:2921-2925`.
- `.agents/scripts/repo-sync-helper.sh:104-128`,
  `.agents/scripts/repo-aidevops-health-helper.sh:128-145`,
  `.agents/scripts/auto-update-helper-scheduler.sh:50-70` — the three working
  consumers whose behaviour must not regress.
- `.agents/reference/platform-support.md:232` — the claim to make accurate.

### Complete Write Surface

- **Callers/readers:** `AIDEVOPS_SCHEDULER` readers —
  `attribution-detection-helper.sh`, `auto-update-helper.sh`,
  `auto-update-helper-scheduler.sh`, `macos-local-checks.sh`,
  `repo-aidevops-health-helper.sh`, `repo-sync-helper.sh`, `routine-helper.sh`.
  Each must be checked against decision 3 before changing the clobbering
  behaviour.
- **Writers/mutation paths:** `_install_scheduler_systemd`,
  `_install_scheduler_cron`, `_enable_cron`, `_cmd_enable_cron`,
  `_refresh_auto_update_systemd_units`, `migrate_cron_to_systemd`,
  `cleanup_legacy_dashboard_launchagent`.
- **Existing verification/tests:** `test-auto-update-health-check.sh:356-373`
  (GH#37751 `_resolve_status_backend`, which reads both variables and must keep
  passing), `test-scheduler-dedup-linux.sh`, `test-systemd-unit-generation.sh`,
  `test-deferred-job-helper.sh`, `test-repo-sync-helper-status.sh`,
  `test-repo-aidevops-health.sh`, `test-legacy-dashboard-launchagent-cleanup.sh`,
  `test-platform-fix-regression-evidence.sh`.
- **Schemas/config:** evidence-backed N/A today — but decision 2 may introduce a
  config key, which would then need `aidevops config` surface and documentation.
- **Generated/deployed mirrors:** `~/.aidevops/agents/` refreshed by
  `setup.sh --non-interactive`; edit repo copies only.
- **Migrations/backfills:** `migrate_cron_to_systemd` is marker-gated
  (`cron-to-systemd-v2-done`) and only removes cron entries with a matching
  installed timer. Any override influence here must preserve both properties.
- **Cleanup/rollback paths:** `_reconcile_linux_scheduler_duplicate`,
  `_remove_auto_update_cron_duplicate`, the three `disable` commands.

### Hazards and Compatibility

- **Sourcing side effects:** `platform-detect.sh` executes detection and exports
  seven `AIDEVOPS_*` variables on source. Pulling it into setup modules to reach a
  shared resolver may collide with their existing variables; verify before
  choosing that route. This is why GH#41260 allows documented inline exceptions.
- **Mixed-version/backward compatibility:** hosts that currently hold both a cron
  entry and a systemd timer (possible after the pre-GH#41251 flip-flopping) must
  not end up with both active. `_reconcile_linux_scheduler_duplicate` and
  `_remove_auto_update_cron_duplicate` exist for this; confirm they run on
  whichever path the override selects.
- **Migration/rollback:** honouring the override inside `migrate_cron_to_systemd`
  could remove cron entries while cron is the operator's chosen backend, or
  conversely leave duplicates. Resolve decision 4 before touching it.
- **Idempotency/retry:** repeated `setup.sh` runs must converge on one backend,
  not alternate.
- **Partial failure/recovery:** with no cron fallback (GH#41251), a refused or
  honoured override that cannot install anything must say so rather than report
  success.
- **Honouring cron on a host without cron:** the motivating NixOS host has no
  `crontab`. Honouring `AIDEVOPS_SCHEDULER=cron` there yields no scheduler; the
  diagnostic must make that explicit.

### Verification Before Dispatch

```bash
# Current (defective) behaviour to change — explicit value is discarded on source:
bash .agents/scripts/platform-detect.sh
# then, with AIDEVOPS_SCHEDULER=cron exported before sourcing, confirm the
# effective and detected values and that they are distinguishable.

# The three consumers that already honour the override must not regress:
bash .agents/scripts/tests/test-repo-sync-helper-status.sh
bash .agents/scripts/tests/test-repo-aidevops-health.sh
bash .agents/scripts/tests/test-auto-update-health-check.sh

# The five sites being brought into the contract:
bash .agents/scripts/tests/test-deferred-job-helper.sh
bash .agents/scripts/tests/test-scheduler-dedup-linux.sh
bash .agents/scripts/tests/test-systemd-unit-generation.sh
bash .agents/scripts/tests/test-legacy-dashboard-launchagent-cleanup.sh

# Changed-file lint:
.agents/scripts/linters-local.sh --changed
```

- **Surface mapping:** `platform-detect.sh` runs prove decision 3;
  the three consumer suites prove no regression in the paths that work today;
  the deferred-job, scheduler-dedup, systemd-unit and dashboard-cleanup suites
  cover the five newly-governed sites; `test-auto-update-health-check.sh`
  specifically protects `_resolve_status_backend`, which reads both variables;
  `linters-local.sh --changed` covers ShellCheck.
- **Broad verification trigger:** Not required unless decision 2 introduces a
  config key, in which case the config surface's own checks apply.

### Safety-Stop Recovery

- **Original objective:** make `AIDEVOPS_SCHEDULER` behave as documented, or
  document precisely where it does not apply, without reintroducing a silent cron
  fallback on systemd hosts.
- **Preserved user directions:** do not undo GH#41251; keep migrations safe.
- **Trigger and evidence:** not triggered.
- **Remaining acceptance criteria:** all, until verified.
- **Unsafe route not to repeat:** none yet.
- **Next safe route:** n/a.
- **Resume condition:** n/a.
- **Owner and status:** filing interactive session; not-triggered.

### Scope Boundaries

**Hard boundaries:** Do not reintroduce an automatic cron fallback on a systemd
host (GH#41251). Do not change `_resolve_status_backend`
(`.agents/scripts/auto-update-helper.sh:1040`) behaviour or delete its tests. Do
not change macOS/launchd or Windows detection. Do not change unit file content,
intervals or `OnCalendar` values. Do not do GH#41260's work here (making
`aidevops_systemd_host` the single host gate and the `setup.sh` abort fix);
prefer landing after GH#41260 so this builds on one gate rather than six inline
copies.

**AI brief owner:** filing interactive session (marcusquinn/aidevops)

**Recovery:** preserve the PR and use the structured runtime request in
`reference/worker-discipline.md` if local recovery is unsafe.

### Files Scope

- `.agents/scripts/platform-detect.sh`
- `.agents/scripts/setup/modules/schedulers-linux.sh`
- `.agents/scripts/setup/modules/migrations.sh`
- `.agents/scripts/deferred-job-scheduler.sh`
- `.agents/scripts/pulse-session-helper.sh`
- `.agents/scripts/repo-sync-helper.sh`
- `.agents/scripts/repo-aidevops-health-helper.sh`
- `.agents/scripts/auto-update-helper-scheduler.sh`
- `.agents/reference/platform-support.md`

## Acceptance Criteria

- [ ] Decisions 1-5 are recorded in the PR body with their rationale, so the
      contract is reviewable rather than implied by code.

  ```yaml
  verify:
    method: manual
    prompt: "Confirm the PR body states, for each of the five decisions, what was chosen and why — especially whether AIDEVOPS_SCHEDULER=cron on a systemd host is honoured or refused, and whether migrations follow the host."
  ```

- [ ] Every scheduler-backend decision either honours `AIDEVOPS_SCHEDULER` or
      refuses it with a diagnostic naming the reason; no site silently ignores it.

  ```yaml
  verify:
    method: codebase
    pattern: "AIDEVOPS_SCHEDULER"
    path: ".agents/scripts/setup/modules/schedulers-linux.sh"
  ```

- [ ] Sourcing `platform-detect.sh` with `AIDEVOPS_SCHEDULER` already set leaves
      the effective value intact and still reports detection separately in
      `AIDEVOPS_SCHEDULER_DETECTED`.

  ```yaml
  verify:
    method: bash
    run: "test \"$(AIDEVOPS_SCHEDULER=cron bash -c 'source .agents/scripts/platform-detect.sh; printf %s \"$AIDEVOPS_SCHEDULER\"')\" = cron"
  ```

- [ ] Negative: on a systemd host with no `AIDEVOPS_SCHEDULER` set, the backend is
      still `systemd` — the GH#41251 fix is untouched.

  ```yaml
  verify:
    method: bash
    run: "test ! -d /run/systemd/system || bash .agents/scripts/platform-detect.sh | grep -q '^AIDEVOPS_SCHEDULER=systemd'"
  ```

- [ ] Negative: no automatic cron fallback is reintroduced on a systemd host.

  ```yaml
  verify:
    method: codebase
    pattern: "falling back to cron on a systemd host"
    path: ".agents/scripts"
    expect: absent
  ```

  (Phrase the check against whatever wording lands; the requirement is that no
  code path silently substitutes cron for a failed systemd enable.)

- [ ] `.agents/reference/platform-support.md` describes the real contract,
      including any paths where the override deliberately does not apply.
- [ ] Existing suites pass: `test-auto-update-health-check.sh`,
      `test-repo-sync-helper-status.sh`, `test-repo-aidevops-health.sh`,
      `test-deferred-job-helper.sh`, `test-scheduler-dedup-linux.sh`,
      `test-systemd-unit-generation.sh`,
      `test-legacy-dashboard-launchagent-cleanup.sh`.
- [ ] Changed-file lint clean: `.agents/scripts/linters-local.sh --changed`.

## Context & Decisions

- Kept out of PR #41257 and GH#41260 deliberately: it changes behaviour on paths
  where `AIDEVOPS_SCHEDULER` never had any effect, which is a wider radius than
  the detection defect GH#41251 fixed.
- Prefer sequencing after GH#41260, so the override is applied at one host gate
  rather than six inline copies of `[[ -d /run/systemd/system ]]`.
- The detected/effective split already exists (`AIDEVOPS_SCHEDULER` and
  `AIDEVOPS_SCHEDULER_DETECTED`, `platform-detect.sh:185-186`) and is already
  consumed by `_resolve_status_backend`, so the mechanism for a correct fix is in
  place; the gap is that detection assigns unconditionally.
- Observed evidence: on this systemd host, `AIDEVOPS_SCHEDULER=cron` before
  sourcing yields `override=systemd detected=systemd`.
- Relevant history: GH#41251/PR #41257 (host-based detection, removed cron
  fallback), GH#41260 (single host gate and setup-abort follow-up), GH#37751
  (`_resolve_status_backend`, the detected/effective comparison), GH#17695
  Finding C (consumer-side delegation pattern).
- The motivating host (NixOS) has no `crontab`, which is why "honour cron
  everywhere" is not obviously the right answer.

## Relevant Files

- `.agents/scripts/platform-detect.sh:52-60` — unconditional assignment;
  `:185-186` — the detected/effective export pair.
- `.agents/scripts/repo-sync-helper.sh:109-128` — the consumer pattern that works.
- `.agents/scripts/auto-update-helper.sh:1040-1057` — existing consumer of both
  variables; must keep passing its tests.
- `.agents/scripts/setup/modules/migrations.sh:2810-2826` — marker-gated migration
  whose safety properties constrain decision 4.
- `.agents/reference/platform-support.md:232` — the inaccurate claim.

## Dependencies

- **Blocked by:** none, but prefer landing after GH#41260 (single host gate).
- **Blocks:** a usable operator escape hatch for choosing the scheduler backend on
  hosts where both backends exist.
- **External:** none.

## Estimate Breakdown

| Phase | Time | Notes |
|-------|------|-------|
| Research/read | 40m | Eight decision sites, seven readers, migration safety properties |
| Decisions | 30m | The five decisions above, recorded in the PR body |
| Implementation | 1h | Resolution point plus five sites plus documentation |
| Verification | 30m | Seven existing suites, override checks, changed-file lint |
| **Total** | **~2h40m** | |

Line numbers are at merge commit `7b567850551cac522892bbb0a7eb167e04121ed7`.
