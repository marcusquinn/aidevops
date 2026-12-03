<!-- aidevops:brief-schema=v2 -->

# Linux scheduler detection must read the host, not one `systemctl --user status` call

## Origin

- **Created:** 2026-12-03
- **Session:** opencode (interactive)
- **Created by:** human (reported with host evidence), filed by ai-interactive
- **Conversation context:** On a NixOS 26.05 host (systemd 260.5, user manager
  running, linger on, `XDG_RUNTIME_DIR=/run/user/1000`), `aidevops repo-sync enable`
  detected `cron`, printed `crontab: command not found` (no cron on that host) and
  left a broken systemd unit (`ExecStart=/bin/bash`, 203/EXEC) in place. Setting
  `AIDEVOPS_SCHEDULER=systemd` made the same command write a working unit.

## What

On Linux, the scheduler backend is decided by the host's init system
(`[ -d /run/systemd/system ]`, the same check `sd_booted()` performs), not by the
exit code of a `systemctl --user status` call. One shared function in
`platform-detect.sh` replaces every ad-hoc `systemctl --user status` probe, and
`systemctl --user` failures during enable surface systemctl's own error and a
non-zero exit instead of silently falling back to cron on a systemd host.
`AIDEVOPS_SCHEDULER` keeps overriding detection.

## Why

`systemctl --user status`'s exit code is not a stable answer to "is this a systemd
host". On the reporting host, six consecutive calls returned `0 141 141 141 141 141`
(141 = SIGPIPE; the cause is not known and it comes and goes), and
`systemctl --user show-environment` returned `0 0 141 141 141 0`. A single failed
call flips the whole framework to cron. Where cron does not exist (NixOS, minimal
containers, immutable images) the enable path then prints
`crontab: command not found`, reports nothing actionable, and leaves the previous
broken unit installed — a silent scheduling outage.

`systemctl is-system-running` is not a substitute: it returns non-zero (`degraded`)
whenever any unit has failed. `/run/systemd/system` is a plain directory test
created very early in boot (`mount-setup.c`), with no D-Bus dependency and no
dependence on unit state.

GH#37751 already hit this failure class and patched only the *status output*
(`_resolve_status_backend`, `.agents/scripts/auto-update-helper.sh:1040`); the
detection itself still flips.

## Tier

### Tier checklist

- [x] **Exact execution contract supplied?** Every edit site is named with current
      code and the intended replacement shape.
- [ ] **Targets and reference pattern verified?** Verified for all 9 files, but the
      worker must decide per call site whether a probe is detection-only (swap the
      check) or an enable path (fail loudly), and whether to keep
      `_resolve_status_backend`.
- [ ] **No semantic or design decision remains?** Removing the cron fallback changes
      failure behaviour on systemd hosts; the worker must keep non-systemd hosts on
      the old path.
- [x] **Bounded, reversible, low-consequence impact?** Shell-local, no trust
      boundary, revert is a single PR revert.
- [x] **No stateful coordination to invent?** Independent edits behind one shared
      function.
- [x] **Focused verification and rollback are explicit?** See Verification.
- [x] **No dispatch-path risk override?** Not in `self-hosting-files.conf`.

**Selected tier:** `tier:standard`

**Tier rationale:** Verified files and a decided detection contract, but the
fallback-removal boundary (which sites fail hard vs. keep cron for non-systemd
hosts) is a judgement the worker makes per call site.

## PR Conventions

Leaf task — PR body uses a closing keyword for this issue.

## How (Approach)

### Worker Quick-Start

```bash
# 1. Every ad-hoc probe to replace:
git grep -n "systemctl --user status" -- '.agents/scripts/*.sh' '.agents/scripts/setup/modules/*.sh'

# 2. Every cron fallback to remove on systemd hosts:
git grep -n "falling back to cron"

# 3. Reference pattern already in the tree (host check, not manager probe):
#    .agents/scripts/pulse-dispatch-worker-systemd.sh:223
#    [[ "$(uname -s)" == "Linux" ]] && { [[ -d /run/systemd/system || -n "${INVOCATION_ID:-}" ]] || ... }
```

Critical facts:

- `platform-detect.sh` exports `AIDEVOPS_SCHEDULER` and `AIDEVOPS_SCHEDULER_DETECTED`
  (`:185-186`); the override contract is "explicit `AIDEVOPS_SCHEDULER` wins", and
  `AIDEVOPS_SCHEDULER_DETECTED` must keep recording detection only.
- `repo-sync-helper.sh:109`, `repo-aidevops-health-helper.sh:132` and
  `auto-update-helper-scheduler.sh:54` each have their own `_get_scheduler_backend`
  that *sources* `platform-detect.sh`. Fixing `_detect_linux_scheduler` fixes all
  three; do not add a second detection implementation to them.
- `shared-constants.sh` colour rules apply to any new output; do not `readonly`
  shared colours outside `shared-constants.sh`.

### Files to Modify

- `EDIT: .agents/scripts/platform-detect.sh:35-43` — add the shared host check and
  use it in `_detect_linux_scheduler`.
- `EDIT: .agents/scripts/setup/modules/schedulers-linux.sh:49-53` —
  `_systemd_user_available` uses the shared check.
- `EDIT: .agents/scripts/setup/modules/schedulers-linux.sh:525-549` — on a systemd
  host, a failed `_install_scheduler_systemd` surfaces the error and returns
  non-zero; keep the cron branch for non-systemd hosts (`:550-558`).
- `EDIT: .agents/scripts/deferred-job-scheduler.sh:216-220` —
  `_dj_systemd_available` uses the shared check.
- `EDIT: .agents/scripts/pulse-session-helper.sh:164-180` — `get_scheduler_name`
  uses the shared check.
- `EDIT: .agents/scripts/setup/modules/migrations.sh:2815` — `migrate_cron_to_systemd`
  gate uses the shared check.
- `EDIT: .agents/scripts/setup/modules/migrations.sh:2923` — `has_systemd` uses the
  shared check.
- `EDIT: .agents/scripts/repo-sync-helper.sh:882-887` — no cron fallback on a systemd
  host; show systemctl's error, return non-zero.
- `EDIT: .agents/scripts/repo-aidevops-health-helper.sh:1282-1287` — same.
- `EDIT: .agents/scripts/auto-update-helper-scheduler.sh:435-448` — same for both the
  `daemon-reload` (`refresh_status -eq 2`) and `enable --now` paths.
- `EDIT: .agents/reference/platform-support.md` — document the detection rule and the
  no-cron-fallback-on-systemd behaviour.
- `EDIT: .agents/reference/repo-sync.md:10` — the "falling back to cron" sentence is
  now conditional on a non-systemd host.

### Complete Write Surface

- **Callers/readers:** `AIDEVOPS_SCHEDULER` readers —
  `attribution-detection-helper.sh`, `auto-update-helper.sh`,
  `auto-update-helper-scheduler.sh`, `macos-local-checks.sh`,
  `repo-aidevops-health-helper.sh`, `repo-sync-helper.sh`, `routine-helper.sh`.
  Readers need no change; they consume the exported value.
- **Writers/mutation paths:** crontab writes (`_install_scheduler_cron`,
  `_enable_cron`, `_cmd_enable_cron`) and systemd unit writes
  (`_install_scheduler_systemd`, `_refresh_auto_update_systemd_units`, the inline
  unit heredocs in `repo-sync-helper.sh` and `repo-aidevops-health-helper.sh`).
- **Existing verification/tests:** `.agents/scripts/tests/test-scheduler-dedup-linux.sh`,
  `test-schedulers-pulse-interval.sh`, `test-systemd-unit-generation.sh`,
  `test-deferred-job-helper.sh`, `test-repo-sync-helper-status.sh`,
  `test-repo-aidevops-health.sh`, `test-auto-update-health-check.sh:356-373`
  (GH#37751 `_resolve_status_backend` cases — must still pass),
  `test-legacy-dashboard-launchagent-cleanup.sh:49`,
  `test-platform-fix-regression-evidence.sh`.
- **Schemas/config:** none — `AIDEVOPS_SCHEDULER` is an env override, not config.
- **Generated/deployed mirrors:** `~/.aidevops/agents/scripts/` is refreshed by
  `setup.sh --non-interactive`; edit the repo copy only.
- **Migrations/backfills:** `migrate_cron_to_systemd` (`migrations.sh:2810`) will now
  run on hosts that previously skipped it because one probe failed. It is marker-gated
  (`cron-to-systemd-v2-done`) and only removes cron entries that have a matching
  installed timer — confirm that remains true before dispatching further.
- **Cleanup/rollback paths:** `_reconcile_linux_scheduler_duplicate`,
  `_remove_auto_update_cron_duplicate`, `disable` commands in the three helpers.

### Implementation Steps

1. In `.agents/scripts/platform-detect.sh`, add a shared, exported-name function
   above `_detect_linux_scheduler` and use it. This is the whole detection contract:

   ```bash
   # Return 0 when this host runs systemd as its init system.
   # Mirrors sd_booted(3): "checks whether the directory /run/systemd/system/
   # exists", created in mount-setup.c very early during boot. Deliberately NOT
   # `systemctl --user status` — that call's exit code is unstable (observed
   # SIGPIPE/141 on an otherwise healthy systemd 260.5 user manager) and a single
   # failure must not switch the backend to cron, which may not exist on the host.
   # Deliberately NOT `systemctl is-system-running` — it returns `degraded`
   # (non-zero) whenever any unit has failed.
   aidevops_systemd_host() {
   	[[ "$(uname -s 2>/dev/null)" == "Linux" ]] || return 1
   	[[ -d /run/systemd/system ]] || return 1
   	return 0
   }

   _detect_linux_scheduler() {
   	# Scheduler: systemd user services on a systemd host; cron only without one
   	if aidevops_systemd_host; then
   		AIDEVOPS_SCHEDULER="systemd"
   	else
   		AIDEVOPS_SCHEDULER="cron"
   	fi
   	return 0
   }
   ```

   Add `aidevops_systemd_host` to the usage/exported-symbol comment block at the top
   of the file so sourcing callers can rely on it.

2. Replace the detection-only probes, each keeping its existing return contract:
   `schedulers-linux.sh:49-53` (`_systemd_user_available`),
   `deferred-job-scheduler.sh:216-220` (`_dj_systemd_available`),
   `pulse-session-helper.sh:171-176` (`get_scheduler_name`),
   `migrations.sh:2815`, `migrations.sh:2923`. Each of these files must reach the
   shared function: source `platform-detect.sh` the way
   `repo-sync-helper.sh:112-117` does (guarded `[[ -f "$_pd_path" ]]`), or, where
   sourcing is not safe in that context, call `[[ -d /run/systemd/system ]]` inline
   with a comment pointing at `aidevops_systemd_host`. Do not keep
   `command -v systemctl` as the deciding condition; a systemd host without
   `systemctl` on `PATH` is a real error worth surfacing, not a reason to write cron.

3. Remove the cron fallbacks on systemd hosts. In `repo-sync-helper.sh:882-887`,
   `repo-aidevops-health-helper.sh:1282-1287` and
   `auto-update-helper-scheduler.sh:435-448`: drop the `2>/dev/null` that hides
   systemctl's message (both the `daemon-reload` and `enable --now` calls), print the
   failure with the existing `print_error`, and return non-zero. Do not call
   `_enable_cron` / `_cmd_enable_cron` from these systemd paths. Keep those cron
   functions — they remain the backend for non-systemd hosts.

4. In `schedulers-linux.sh:541-548`, replace the fallback branch with a visible
   failure and a non-zero return for the systemd-host case, leaving the
   `else` branch at `:550-558` (non-systemd host → cron) unchanged.

5. Leave GH#37751's `_resolve_status_backend` (`auto-update-helper.sh:1040-1057`) and
   its tests in place; detection no longer needs it, but removing it is out of scope
   and its tests must keep passing. Add a one-line comment noting detection is now
   host-based.

6. Update `.agents/reference/platform-support.md` and
   `.agents/reference/repo-sync.md:10`.

### Hazards and Compatibility

- **Concurrency/atomicity:** none — read-only host check, no shared state.
- **Migration/rollback:** `migrate_cron_to_systemd` now runs on hosts that previously
  skipped it; it is marker-gated and only removes cron entries with a matching
  installed timer. Rollback is a plain revert; already-installed units and crontab
  entries are untouched by this change.
- **Mixed-version/backward compatibility:** a host that previously got cron (because
  one probe failed) and now gets systemd may hold both a cron entry and a timer —
  `_reconcile_linux_scheduler_duplicate` and `_remove_auto_update_cron_duplicate`
  already handle that on successful systemd install; verify they run on this path.
- **Idempotency/retry:** enable paths stay idempotent; a failed enable now exits
  non-zero, so callers and routines may see a new failure where they previously saw
  a bogus success. That is the intended change.
- **Partial failure/recovery:** if `enable --now` fails after the unit files are
  written, the files remain on disk (as before) but the command now reports failure
  so the operator can act.

### Complexity Impact

- **Target function:** `_detect_linux_scheduler` in `platform-detect.sh`
- **Current line count:** 9 lines; **Estimated growth:** +0 (new helper is separate,
  ~6 lines); **Projected:** well under the 100-line gate.
- **Action required:** None. Largest touched file is `migrations.sh` (2955 lines,
  already over the 1500-line shell guidance) — the change there is two one-line
  conditions, so it must not grow the file materially.

### Verification Before Dispatch

```bash
# Detection is stable and host-based (run on the systemd host):
bash .agents/scripts/platform-detect.sh
for i in 1 2 3 4 5 6; do bash .agents/scripts/platform-detect.sh | grep '^AIDEVOPS_SCHEDULER='; done

# Detection survives a failed user unit and a non-zero `systemctl --user status`:
systemctl --user status >/dev/null 2>&1; printf 'status rc=%s\n' $?
bash .agents/scripts/platform-detect.sh | grep '^AIDEVOPS_SCHEDULER=systemd'

# Override still wins:
AIDEVOPS_SCHEDULER=cron bash -c 'source .agents/scripts/platform-detect.sh; printf "%s\n" "$AIDEVOPS_SCHEDULER"'

# No-systemd host behaviour (container without /run/systemd/system) stays cron.

# Existing checks:
bash .agents/scripts/tests/test-auto-update-health-check.sh
bash .agents/scripts/tests/test-scheduler-dedup-linux.sh
bash .agents/scripts/tests/test-deferred-job-helper.sh
bash .agents/scripts/tests/test-systemd-unit-generation.sh
bash .agents/scripts/tests/test-repo-sync-helper-status.sh
.agents/scripts/linters-local.sh --changed
```

- **Surface mapping:** `platform-detect.sh` runs prove acceptance 1 (stable systemd
  detection, including while `systemctl --user status` is non-zero) and criterion 3
  (override). The `repo-sync enable` run under `env -u XDG_RUNTIME_DIR` proves
  acceptance 2 (non-zero exit, systemctl error visible, no crontab entry written).
  `test-auto-update-health-check.sh` protects the GH#37751 status behaviour;
  the scheduler/systemd/deferred tests protect the probe call sites;
  `linters-local.sh --changed` covers ShellCheck on all touched scripts.
- **Broad verification trigger:** Not required — no shared config, dependency graph
  or release infrastructure changes.

### Recoverability Checkpoint

- [ ] Focused functional verification passes: `bash .agents/scripts/platform-detect.sh`
      plus the failing-`enable` repo-sync run
- [ ] WIP commit created before broad gates: `wip: host-based linux scheduler detection`
- [ ] Evidence-triggered broad verification: not required — reason above

### Scope Boundaries

**Hard boundaries:** Do not change `_resolve_status_backend` behaviour or delete its
tests. Do not change macOS/launchd or Windows detection. Do not alter unit file
content, `ExecStart` composition, intervals or `OnCalendar` values — the reporter's
`ExecStart=/bin/bash` 203/EXEC unit is a separate concern already covered by
GH#41114 / GH#40917. Do not remove the cron backend; it remains correct for hosts
without `/run/systemd/system`.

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
- `.agents/scripts/auto-update-helper.sh`
- `.agents/reference/platform-support.md`
- `.agents/reference/repo-sync.md`

## Acceptance Criteria

- [ ] On a systemd host the backend is `systemd` on every call, including while a user
      unit has failed and while `systemctl --user status` returns non-zero.

  ```yaml
  verify:
    method: bash
    run: "test ! -d /run/systemd/system || for i in 1 2 3 4 5 6; do bash .agents/scripts/platform-detect.sh | grep -q '^AIDEVOPS_SCHEDULER=systemd' || exit 1; done"
  ```

- [ ] On a systemd host where `systemctl --user enable` fails (e.g.
      `env -u XDG_RUNTIME_DIR aidevops repo-sync enable`), the command exits non-zero,
      systemctl's own error is visible, and no crontab entry is written.

  ```yaml
  verify:
    method: manual
    prompt: "On a systemd host run `env -u XDG_RUNTIME_DIR aidevops repo-sync enable`; confirm non-zero exit, systemctl's error text in output, and that `crontab -l` gained no aidevops repo-sync entry."
  ```

- [ ] On a host without `/run/systemd/system`, cron is selected as before; macOS keeps
      launchd.

  ```yaml
  verify:
    method: codebase
    pattern: "AIDEVOPS_SCHEDULER=\"cron\""
    path: ".agents/scripts/platform-detect.sh"
  ```

- [ ] `AIDEVOPS_SCHEDULER` still overrides detection, and
      `AIDEVOPS_SCHEDULER_DETECTED` still reports the detected value.

  ```yaml
  verify:
    method: bash
    run: "test \"$(AIDEVOPS_SCHEDULER=cron bash -c 'source .agents/scripts/platform-detect.sh; printf %s \"$AIDEVOPS_SCHEDULER\"')\" = cron"
  ```

- [ ] Negative: no scheduler-backend decision anywhere in `.agents/scripts` is made
      from the exit code of `systemctl --user status`.

  ```yaml
  verify:
    method: codebase
    pattern: "systemctl --user status >/dev/null 2>&1 \\|\\| return 1"
    path: ".agents/scripts"
    expect: absent
  ```

- [ ] Negative: no systemd-host enable path falls back to cron.

  ```yaml
  verify:
    method: codebase
    pattern: "falling back to cron"
    path: ".agents/scripts"
    expect: absent
  ```

- [ ] Existing checks pass: `test-auto-update-health-check.sh` (GH#37751 cases),
      `test-scheduler-dedup-linux.sh`, `test-deferred-job-helper.sh`,
      `test-systemd-unit-generation.sh`, `test-repo-sync-helper-status.sh`.
- [ ] Changed-file lint clean: `.agents/scripts/linters-local.sh --changed`
      (ShellCheck zero violations on all touched scripts).

## Context & Decisions

- `/run/systemd/system` chosen over `systemctl --user status` because it is exactly
  what `sd_booted(3)` tests, is created in `mount-setup.c` early in boot, needs no
  D-Bus, and does not depend on unit state.
- `systemctl is-system-running` ruled out: returns `degraded` (non-zero) when any
  unit has failed.
- Probing the *user manager* separately was ruled out: when a `systemctl --user` call
  that does real work (`daemon-reload`, `enable --now`) fails, its own error is the
  better signal. Falling back to cron on a systemd host is actively harmful — cron may
  be absent, and the stale unit stays installed unnoticed.
- `pulse-dispatch-worker-systemd.sh:223` already uses the `-d /run/systemd/system`
  pattern; this task makes it the shared rule.
- Non-goal: the broken `ExecStart=/bin/bash` unit (203/EXEC) seen on the host —
  separate concern, see GH#41114 / GH#40917.
- Prior art: GH#37751 (status-output-only fix), GH#17695 Finding C (helpers delegating
  to `platform-detect.sh`), GH#17691, t1917.

## Relevant Files

- `.agents/scripts/platform-detect.sh:35-43` — the detection to replace; `:185-186`
  exports the override contract.
- `.agents/scripts/pulse-dispatch-worker-systemd.sh:223` — existing host-check pattern
  to follow.
- `.agents/scripts/auto-update-helper.sh:1031-1057` — GH#37751 workaround and the
  comment describing this exact failure mode.
- `.agents/scripts/repo-sync-helper.sh:109-128` — `_get_scheduler_backend` delegation
  pattern (and its `uname`-only fallback that still echoes `cron` on Linux when
  `platform-detect.sh` is missing; align it if trivially safe).
- `.agents/scripts/tests/test-auto-update-health-check.sh:356-373` — GH#37751 cases
  that must keep passing.

## Dependencies

- **Blocked by:** none
- **Blocks:** reliable scheduling on systemd hosts without cron (NixOS, minimal
  images); removes the need for per-host `AIDEVOPS_SCHEDULER=systemd` workarounds.
- **External:** acceptance criterion 2 needs a systemd host to confirm manually.

## Estimate Breakdown

| Phase | Time | Notes |
|-------|------|-------|
| Research/read | 20m | 9 named files, line ranges supplied; ~400 lines to read |
| Implementation | 1h | 1 new helper + 5 probe swaps + 4 fallback removals + 2 docs |
| Verification | 25m | platform-detect runs, failing-enable run, 5 existing tests, changed-file lint |
| **Total** | **~1h45m** | |

Line numbers are at commit `8d50d7697f734dc0e4f2c0c4730cb4b10af84542`.
