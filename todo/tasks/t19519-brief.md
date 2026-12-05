# worker-watchdog still decides its scheduler backend from a `systemctl --user` exit code

## What

`.agents/scripts/worker-watchdog.sh:162-177` chooses between systemd and cron from the
exit code of a single `systemctl --user show-environment` call:

```sh
_get_scheduler_backend() {
	case "$(uname -s)" in
	Darwin) echo "launchd" ;;
	*)
		# Prefer systemd user services when available (GH#17369, GH#17691)
		# Use show-environment instead of status to avoid hangs when systemd user manager is unresponsive (GH#17724)
		if command -v systemctl >/dev/null 2>&1 &&
			systemctl --user show-environment >/dev/null 2>&1; then
			echo "systemd"
		else
			echo "cron"
		fi
		;;
	esac
	return 0
}
```

This is the defect GH#41251 reported and GH#41257 / GH#41260 / GH#41262 fixed everywhere
else. `worker-watchdog.sh` was not in the original list of sites because it probes with
`show-environment` rather than `status`, so every pass left it untouched.

The reporter's evidence covers `show-environment` directly. On a NixOS 26.05 host
(systemd 260.5, user manager running, linger on, `XDG_RUNTIME_DIR=/run/user/1000`):

```text
$ for i in 1 2 3 4 5 6; do systemctl --user show-environment >/dev/null 2>&1; printf '%s ' $?; done
0 0 141 141 141 0
```

The 141 (SIGPIPE) comes and goes; the cause is not known. One such call decides the backend.

## Why it matters

Three commands consume the result, so a flapped probe misroutes all of them:

- `.agents/scripts/worker-watchdog-cmd.sh:442` — `cmd_install` falls to `_install_cron`
  (`:454`). On a host with no `crontab` this is the exact failure GH#41251 described for
  `aidevops repo-sync enable`: `crontab: command not found`, nothing installed, and any
  existing timer left in place unnoticed.
- `.agents/scripts/worker-watchdog-cmd.sh:415` — `cmd_status` reports
  "crontab unavailable" (`:365`) on a working systemd host, hiding real timer state.
- `.agents/scripts/worker-watchdog-cmd.sh:617` — the uninstall path. A flapped probe makes
  it clean the backend that is not installed and leave the live units behind. Confirm this
  reading before changing it.

The watchdog is the component that restarts stalled workers, so a silently missing timer
degrades recovery rather than failing visibly.

## Two further inconsistencies in the same function

1. The comment at `.agents/scripts/worker-watchdog.sh:160` says
   "Matches pulse-session-helper.sh:get_scheduler_name() (GH#17691)". That parity no longer
   holds: GH#41260 (PR #41269) changed `get_scheduler_name`
   (`.agents/scripts/pulse-session-helper.sh:171-178`) to call `aidevops_systemd_host`. The
   comment now documents a relationship that was removed, which is how this site stayed
   invisible.
2. The header at `:159` documents `"unsupported"` as a possible output, and
   `worker-watchdog-cmd.sh:444-447` branches on it, but the `case` has only `Darwin)` and
   `*)`, so `"unsupported"` can never be returned and that branch is unreachable. Decide
   whether the resolver should return it for non-Linux/non-Darwin hosts or whether the
   consumer check should go.

## Change requested

1. Replace the probe in `_get_scheduler_backend` with the shared resolver introduced by
   GH#41262 (PR #41289) in `.agents/scripts/platform-detect.sh` — `aidevops_scheduler_backend`,
   with `aidevops_systemd_host` as the host gate. Confirm the current function names and
   contract in `platform-detect.sh` first; this brief was written from PR #41289's
   description, not from the merged file.
2. Source it without side effects, the pattern established by GH#41260:
   `AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 source "${SCRIPT_DIR}/platform-detect.sh"`. See
   `.agents/scripts/deferred-job-scheduler.sh:11-14` and
   `.agents/scripts/pulse-session-helper.sh:38-41` for working examples. Check that
   `worker-watchdog.sh` is only ever sourced/run in ways that tolerate this, and that it
   does not already set the `AIDEVOPS_*` variables detection would otherwise write.
3. Honour `AIDEVOPS_SCHEDULER` through that resolver, so the watchdog follows the same
   override contract as the rest (`.agents/reference/platform-support.md`, rewritten by
   PR #41289).
4. Do not add a separate user-manager health check. When a `systemctl --user` call that does
   the work fails, surface its error and return non-zero; never substitute cron on a systemd
   host. This matches `.agents/scripts/repo-sync-helper.sh:884-893`.
5. Fix the two inconsistencies above: correct or drop the stale parity comment at `:160`, and
   resolve the unreachable `"unsupported"` value one way or the other.

## Acceptance

1. On a systemd host the watchdog reports and installs systemd on every call, including while
   `systemctl --user show-environment` returns non-zero and while some user unit has failed.
2. On a systemd host with no `crontab`, `worker-watchdog --install` never writes a cron entry
   and never reports success it did not achieve.
3. `AIDEVOPS_SCHEDULER` is honoured by the watchdog exactly as the shared resolver defines it,
   with the same diagnostic for refused values.
4. On a host without `/run/systemd/system`, cron is used as before; macOS keeps launchd.
5. No remaining `systemctl --user` call in `worker-watchdog.sh` decides a backend.

## Verification

- Existing suites that touch the watchdog:
  `.agents/scripts/tests/test-pulse-watchdog-tick.sh`,
  `test-worker-watchdog-find-workers.sh`, `test-watchdog-no-false-kill.sh`,
  `test-watchdog-stall-cap.sh`, `test-watchdog-hard-kill-continuous-output.sh`.
- Mirror the regression style already accepted for this defect class in
  `.agents/scripts/tests/test-scheduler-setup-failure.sh` (added by PR #41269 and extended by
  PR #41289): override `aidevops_systemd_host` and stub `systemctl`/`crontab` so the case is
  executable on non-systemd hosts and macOS, and assert on disk that no cron write happened.
  That file is the pattern to copy; extend it or add a sibling.
- `.agents/scripts/linters-local.sh --changed` must exit 0.
- Runtime check on a systemd host: `worker-watchdog --status` while
  `systemctl --user show-environment` is made to fail, and an install/status/uninstall cycle.
  The reporter's host (NixOS, no `crontab`) is the natural place for acceptance 2; it writes
  to `~/.config/systemd/user`, so ask before running it there.

## Out of scope

Two other `systemctl --user show-environment` probes remain, and they are a different
decision — they gate whether work is offloaded to a transient `systemd-run --user` service,
and both have a real inline fallback, so a false negative degrades isolation instead of
installing a backend that does not exist:

- `.agents/scripts/pulse-dispatch-preflight-lib.sh:114-121`
  (`_preflight_cleanup_systemd_user_service_available`, GH#29292)
- `.agents/scripts/codegraph-worktree-init-helper.sh:270-277` (`_codegraph_systemd_available`)

They still inherit the instability and arguably should attempt `systemd-run --user` and fall
back on its failure rather than pre-probe, but that needs its own decision and touches pulse
dispatch. Do not change them here.

Also deliberately unchanged:

- `.agents/scripts/repo-sync-helper.sh:124` — documented standalone/mixed-version fallback for
  when `platform-detect.sh` is absent (PR #41269).
- `.agents/scripts/pulse-dispatch-worker-systemd.sh:223` — already host-based.
- Diagnostic strings naming `systemctl --user status` for humans to run
  (`.agents/scripts/routines/core-routines.sh`, `worker-watchdog-cmd.sh:603`,
  `.agents/scripts/setup/modules/schedulers-linux.sh:547`) are correct as they are.

## Files

### Files Scope

- .agents/scripts/worker-watchdog.sh
- .agents/scripts/worker-watchdog-cmd.sh
- .agents/scripts/platform-detect.sh
- .agents/scripts/tests/test-scheduler-setup-failure.sh
- .agents/reference/platform-support.md

### Where to look

- `.agents/scripts/worker-watchdog.sh:155-193` — the resolver and `_has_crontab`.
- `.agents/scripts/worker-watchdog-cmd.sh:355-380, 414-418, 441-455, 617` — consumers.
- `.agents/scripts/platform-detect.sh` — shared resolver and host gate; expected to be
  sourced, not modified, unless the unreachable `"unsupported"` value is resolved there.
- `.agents/scripts/tests/test-scheduler-setup-failure.sh` — regression pattern to follow.
- `.agents/reference/platform-support.md` — override contract; update if behaviour changes.

Line numbers are at commit `8855a9d68f`, which does not yet contain PR #41289. Re-read each
range before editing.

## Context

Ref GH#41251 (original report), PR #41257 (detection fix), GH#41260 / PR #41269 (shared gate
plus `AIDEVOPS_PLATFORM_LIBRARY_ONLY`), GH#41262 / PR #41289 (single resolver honouring
`AIDEVOPS_SCHEDULER`). PR #41289's own description records this file as left for follow-up:
"worker-watchdog.sh _get_scheduler_backend (separate systemctl probe)". GH#37751 is the
earlier partial fix that patched only status output.
