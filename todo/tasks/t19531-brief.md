# Transient systemd-run offload is gated by a redundant `systemctl --user` liveness probe

## What

Two helpers decide whether to offload work into a transient `systemd-run --user` unit, and
both gate that decision on `systemctl --user show-environment`:

- `.agents/scripts/pulse-dispatch-preflight-lib.sh:114-121`
  (`_preflight_cleanup_systemd_user_service_available`, GH#29292)
- `.agents/scripts/codegraph-worktree-init-helper.sh:270-277` (`_codegraph_systemd_available`)

```sh
_codegraph_systemd_available() {
	[[ "${AIDEVOPS_CODEGRAPH_FORCE_NO_SYSTEMD:-0}" == "1" ]] && return 1
	[[ "$(uname -s 2>/dev/null || printf '%s' unknown)" == "Linux" ]] || return 1
	command -v systemd-run >/dev/null 2>&1 || return 1
	command -v systemctl >/dev/null 2>&1 || return 1
	systemctl --user show-environment >/dev/null 2>&1 || return 1
	return 0
}
```

That last line is the unstable signal from GH#41251. On the reporting host (NixOS 26.05,
systemd 260.5, user manager running, linger on, `XDG_RUNTIME_DIR=/run/user/1000`) it returns
141 (SIGPIPE) intermittently:

```text
$ for i in 1 2 3 4 5 6; do systemctl --user show-environment >/dev/null 2>&1; printf '%s ' $?; done
0 0 141 141 141 0
```

## Why the probe is redundant rather than merely flaky

Both call sites already implement attempt-and-fallback inside the guarded branch, so the
failure the probe exists to avoid is already handled:

- `.agents/scripts/pulse-dispatch-preflight-lib.sh:218-224` — on a failed submission it logs
  "transient cleanup submission failed; using nohup fallback" and falls through to the
  `setsid`/`nohup` path at `:226-232`.
- `.agents/scripts/codegraph-worktree-init-helper.sh:319-337` — on a failed `systemd-run` it
  logs `status=submit-fallback reason=systemd-failed` and falls through to `setsid`/`nohup`
  at `:339-340`.

So the probe cannot prevent a failure mode; it can only skip an offload that would have
succeeded. When it flaps, the fallback it selects is byte-for-byte the fallback a failed
attempt would have selected anyway. Removing it therefore cannot introduce a new failure
path — it can only stop losing the isolated path for no reason.

Impact when it flaps: cleanup helpers and CodeGraph init run under `setsid`/`nohup` in the
parent pulse cgroup instead of a bounded transient unit, losing `RuntimeMaxSec`,
`KillMode=control-group`, `Nice`/`IOSchedulingClass=idle` and cgroup accounting. Nothing
breaks; resource containment silently degrades on a busy host.

No observed incident is attached to this issue. The flapping probe is demonstrated on the
host, and the code path is demonstrated by reading it, but no log evidence of a specific
degraded run was collected. Treat this as removing a known-bad signal, not as a repair.

## Change requested

1. Drop the `systemctl --user show-environment` line from both functions.
2. Keep the checks that are cheap and stable, and replace the liveness probe with the shared
   host gate so no attempt is made on a non-systemd host:
   - the explicit opt-outs `AIDEVOPS_SKIP_SYSTEMD_CLEANUP_SERVICE` and
     `AIDEVOPS_CODEGRAPH_FORCE_NO_SYSTEMD` — deliberate, keep as the first check;
   - `command -v systemd-run` and `command -v systemctl` — binary existence is stable;
   - `aidevops_systemd_host` from `.agents/scripts/platform-detect.sh` in place of both the
     `uname -s` test and the probe.
3. Source the gate without side effects, the pattern from GH#41260:
   `AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 source "<dir>/platform-detect.sh"`. Working examples:
   `.agents/scripts/deferred-job-scheduler.sh:11-14`,
   `.agents/scripts/pulse-session-helper.sh:38-41`. Check that neither file is sourced in a
   context that would be disturbed by it.
4. Leave the existing fallback logging in place; it already names the cause. Consider adding
   the `systemd-run` exit status to the two fallback log lines so a genuinely unusable user
   manager is diagnosable from the log rather than invisible.

## Explicitly not requested

Do not add a cached "user manager is dead" short-circuit in this change. A systemd host with
a genuinely broken user manager will now cost one failed `systemd-run` per call before the
fallback. That is the only real cost of removing the probe, and it is the correct trade
against a false negative; if it ever shows up as latency in pulse logs, caching the observed
failure is the fix, not restoring a per-call probe.

## Acceptance

1. Neither function calls `systemctl --user show-environment`, nor any other `systemctl`
   invocation whose exit code gates the offload decision.
2. On a systemd host, repeated calls select the transient-unit path consistently, including
   while `systemctl --user show-environment` returns non-zero.
3. When `systemd-run --user` genuinely fails, both sites still fall back to `setsid`/`nohup`
   and log the cause, exactly as today.
4. On a host without `/run/systemd/system`, and on macOS, the fallback path is selected
   without attempting `systemd-run`.
5. `AIDEVOPS_SKIP_SYSTEMD_CLEANUP_SERVICE=1` and `AIDEVOPS_CODEGRAPH_FORCE_NO_SYSTEMD=1`
   still force the fallback.

## Verification

- Follow the stub pattern in `.agents/scripts/tests/test-scheduler-setup-failure.sh`, which is
  the accepted regression style for this defect class (added by PR #41269, extended by
  PR #41289 and PR #41363): override `aidevops_systemd_host`, stub `systemctl`/`systemd-run`
  so the cases run on non-systemd hosts and macOS, and assert which path was taken.
- Cover both directions: a flapping `show-environment` must not change the chosen path, and a
  failing `systemd-run` must still reach the fallback.
- Existing suites touching these files, if any:
  run `.agents/scripts/affected-tests-helper.sh` for the two changed paths rather than
  guessing; CodeGraph and pulse-dispatch suites are the likely set.
- `.agents/scripts/linters-local.sh --changed` must exit 0.
- Runtime: on a systemd host, trigger a pulse preflight cleanup and a CodeGraph worktree init
  and confirm from `systemd-run`/journal that a transient unit was created, with no
  `submit-fallback` line in the log.

## Files

### Files Scope

- .agents/scripts/pulse-dispatch-preflight-lib.sh
- .agents/scripts/codegraph-worktree-init-helper.sh
- .agents/scripts/tests/test-scheduler-setup-failure.sh

### Where to look

- `.agents/scripts/pulse-dispatch-preflight-lib.sh:110-121` — the probe;
  `:214-232` — the caller with its existing fallback.
- `.agents/scripts/codegraph-worktree-init-helper.sh:270-277` — the probe;
  `:319-341` — the caller with its existing fallback.
- `.agents/scripts/platform-detect.sh` — `aidevops_systemd_host` and
  `AIDEVOPS_PLATFORM_LIBRARY_ONLY`; expected to be sourced, not modified.

Line numbers are at commit `8855a9d68f`. Re-read each range before editing.

## Context

Ref GH#41251 (original unstable-probe report, with the `show-environment` evidence),
GH#41260 / PR #41269 (shared host gate, `AIDEVOPS_PLATFORM_LIBRARY_ONLY`),
GH#41262 / PR #41289 (single scheduler resolver), GH#41361 / PR #41363 (same fix for
`worker-watchdog`). PR #41289 recorded these two sites as out of scope; GH#41361 confirmed
they are a different decision because the offload fallback is real, which is what this issue
resolves. GH#29292 introduced the preflight transient-service path.
