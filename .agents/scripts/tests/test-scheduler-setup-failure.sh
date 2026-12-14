#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# GH#41260: setup must continue after a failed timer enable under strict mode.
set -Eeuo pipefail

TEST_SCRIPTS_DIR="$(cd "${BASH_SOURCE[0]%/*}/.." && pwd)"
HOME=$(mktemp -d)
export HOME
trap 'rm -rf "$HOME"' EXIT

# Loading host-check functions must not run detection or clobber caller state.
AIDEVOPS_SCHEDULER=cron
AIDEVOPS_PLATFORM=sentinel
AIDEVOPS_CLIPBOARD_COPY=sentinel
# shellcheck source=../platform-detect.sh
AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 source "$TEST_SCRIPTS_DIR/platform-detect.sh"
# shellcheck source=../setup/modules/schedulers-linux.sh
source "$TEST_SCRIPTS_DIR/setup/modules/schedulers-linux.sh"
# shellcheck source=../deferred-job-scheduler.sh
source "$TEST_SCRIPTS_DIR/deferred-job-scheduler.sh"
[[ "$AIDEVOPS_SCHEDULER" == cron && "$AIDEVOPS_PLATFORM" == sentinel && "$AIDEVOPS_CLIPBOARD_COPY" == sentinel ]]
printf 'PASS: shared host-gate libraries preserve caller platform state and overrides\n'
# The checks below exercise host-only behaviour; override cases follow at the end.
unset AIDEVOPS_SCHEDULER

# Override only host identity and external tools, never the setup dispatcher.
# This also makes the regression executable on non-systemd hosts and macOS.
uname() {
	printf 'Linux\n'
	return 0
}
aidevops_systemd_host() { return 0; }
enable_calls=0
cron_writes="$HOME/cron-writes"
errors=""
systemctl() {
	local user_arg="$1"
	local action="$2"
	local option="${3:-}"
	local unit="${4:-}"
	[[ "$user_arg" == --user ]] || return 1
	if [[ "$action" == enable && "$option" == --now ]]; then
		enable_calls=$((enable_calls + 1))
		[[ "$unit" != first.timer ]] || return 1
	fi
	return 0
}
crontab() {
	local action="${1:-}"
	# Successful timer installs may read cron to reconcile old duplicates.
	# Record mutations on disk so pipeline subshells cannot hide a fallback.
	if [[ "$action" != -l ]]; then
		printf '%s\n' "$action" >>"$cron_writes"
	fi
	return 1
}
print_info() { return 0; }
print_warning() { return 0; }
print_error() {
	local message="$1"
	errors+="$message"$'\n'
	return 0
}
install_fixture() {
	local name="$1"
	_install_scheduler_linux "$name" "$name" '* * * * *' true 60 \
		"$HOME/$name.log" '' success "Failed $name" false false
	return 0
}

# Prove the forbidden-write observation survives a pipeline subshell.
printf 'fixture\n' | crontab - || true
[[ -s "$cron_writes" ]]
rm -f "$cron_writes"

# Bare calls deliberately retain errexit. A return 1 from the first dispatcher
# aborts this process before the second timer can be installed.
install_fixture first
install_fixture second
[[ "$enable_calls" -eq 2 && ! -e "$cron_writes" ]]
[[ "$errors" == *'Failed first — systemd enable failed for first'* ]]
[[ "$errors" == *'systemctl --user status first.timer'* ]]
[[ -f "$HOME/.config/systemd/user/second.timer" ]]
printf 'PASS: failed enable reports unit diagnosis, continues strict-mode setup and never installs cron\n'

_detect_linux_scheduler
[[ "$AIDEVOPS_SCHEDULER" == systemd ]]
_systemd_user_available
_dj_systemd_available
aidevops_systemd_host() { return 1; }
_detect_linux_scheduler
[[ "$AIDEVOPS_SCHEDULER" == cron ]]
if _systemd_user_available || _dj_systemd_available; then
	printf 'FAIL: scheduler consumers ignored the shared host gate\n' >&2
	exit 1
fi
printf 'PASS: detection, setup and deferred-job decisions follow the shared host gate\n'

# GH#41262: an explicit AIDEVOPS_SCHEDULER is honoured or refused with a reason
# at every install decision, and removal paths keep following the host.
aidevops_systemd_host() { return 0; }
AIDEVOPS_SCHEDULER=cron
[[ "$(aidevops_scheduler_backend)" == cron ]]
if aidevops_use_systemd || _systemd_user_available || _dj_systemd_available; then
	printf 'FAIL: AIDEVOPS_SCHEDULER=cron ignored by an install decision\n' >&2
	exit 1
fi
_systemd_host_available
AIDEVOPS_SCHEDULER=systemd
[[ "$(aidevops_scheduler_backend)" == systemd ]]
_systemd_user_available
aidevops_systemd_host() { return 1; }
refusal_out="$(aidevops_scheduler_backend 2>&1 >/dev/null)"
[[ "$refusal_out" == *'AIDEVOPS_SCHEDULER=systemd ignored'* ]]
[[ "$(aidevops_scheduler_backend 2>/dev/null)" == cron ]]
AIDEVOPS_SCHEDULER=launchd
refusal_out="$(aidevops_scheduler_backend 2>&1 >/dev/null)"
[[ "$refusal_out" == *'unsupported on Linux'* ]]
[[ "$(aidevops_scheduler_backend 2>/dev/null)" == cron ]]
unset AIDEVOPS_SCHEDULER
printf 'PASS: install decisions honour or refuse AIDEVOPS_SCHEDULER with a diagnostic\n'

# Sourcing keeps an explicit value and still reports detection separately.
(
	unset -f aidevops_systemd_host
	AIDEVOPS_SCHEDULER=cron
	# shellcheck source=../platform-detect.sh
	source "$TEST_SCRIPTS_DIR/platform-detect.sh"
	[[ "$AIDEVOPS_SCHEDULER" == cron ]]
	if aidevops_systemd_host; then
		[[ "$AIDEVOPS_SCHEDULER_DETECTED" == systemd ]]
	else
		[[ "$AIDEVOPS_SCHEDULER_DETECTED" == cron ]]
	fi
)
printf 'PASS: sourcing platform-detect.sh preserves an explicit AIDEVOPS_SCHEDULER\n'

# cron selected without crontab: report it, install nothing, never use systemd.
aidevops_systemd_host() { return 0; }
AIDEVOPS_SCHEDULER=cron
errors=""
enable_calls=0
(
	unset -f crontab
	uname() { printf 'Linux\n'; }
	# shellcheck disable=SC2123  # intentionally hide every external crontab
	PATH="$HOME/no-such-bin"
	install_fixture third
	[[ "$errors" == *'crontab is not installed'* ]]
	[[ "$enable_calls" -eq 0 ]]
)
unset AIDEVOPS_SCHEDULER
printf 'PASS: cron selected without crontab reports the cause and does not substitute systemd\n'

# GH#41361: worker-watchdog follows the shared resolver, never a systemctl probe.
rm -f "$cron_writes"
(
	# shellcheck source=../worker-watchdog.sh
	source "$TEST_SCRIPTS_DIR/worker-watchdog.sh"
	uname() {
		printf 'Linux\n'
		return 0
	}
	aidevops_systemd_host() { return 0; }
	unset AIDEVOPS_SCHEDULER
	# User-manager probe flaps (141); backend must stay systemd.
	systemctl() {
		[[ "${2:-}" != show-environment ]] || return 141
		return 0
	}
	[[ "$(_get_scheduler_backend)" == systemd ]]
	cmd_install >/dev/null
	[[ -f "$HOME/.config/systemd/user/aidevops-worker-watchdog.timer" && ! -e "$cron_writes" ]]
	# Failed enable surfaces an error, returns non-zero, never writes cron.
	systemctl() { [[ "${2:-}" != enable ]]; }
	if cmd_install >/dev/null 2>&1; then
		printf 'FAIL: failed systemd enable reported success\n' >&2
		exit 1
	fi
	[[ ! -e "$cron_writes" ]]
	# Host without systemd uses cron; override honoured.
	aidevops_systemd_host() { return 1; }
	[[ "$(_get_scheduler_backend)" == cron ]]
	aidevops_systemd_host() { return 0; }
	AIDEVOPS_SCHEDULER=cron
	[[ "$(_get_scheduler_backend)" == cron ]]
)
printf 'PASS: worker-watchdog backend follows the shared resolver and never falls back to cron\n'

# GH#41465: offload uses stable host checks, then attempts submission. Exercise
# the real launchers but stub external work so no cleanup or index job can run.
(
	AIDEVOPS_PLATFORM=sentinel
	AIDEVOPS_CLIPBOARD_COPY=sentinel
	AIDEVOPS_SCHEDULER=cron
	# shellcheck source=../pulse-dispatch-preflight-lib.sh
	source "$TEST_SCRIPTS_DIR/pulse-dispatch-preflight-lib.sh"
	# The executable's help action loads its functions without launching a job.
	# shellcheck source=../codegraph-worktree-init-helper.sh
	source "$TEST_SCRIPTS_DIR/codegraph-worktree-init-helper.sh" help >/dev/null
	[[ "$AIDEVOPS_PLATFORM" == sentinel && "$AIDEVOPS_CLIPBOARD_COPY" == sentinel && "$AIDEVOPS_SCHEDULER" == cron ]]
	unset AIDEVOPS_SCHEDULER

	LOGFILE="$HOME/offload.log"
	_CODEGRAPH_LOG_DIR="$HOME"
	_CODEGRAPH_LOG_FILE="$HOME/codegraph-offload.log"
	_CODEGRAPH_STATE_DIR="$HOME/codegraph-state"
	local_host=1
	submit_rc=0
	probe_rc=0
	submit_calls=0
	probe_calls=0
	fallback_calls="$HOME/offload-fallbacks"
	aidevops_systemd_host() {
		[[ "$local_host" == 1 ]] || return 1
		return 0
	}
	systemctl() {
		probe_calls=$((probe_calls + 1))
		return "$probe_rc"
	}
	systemd-run() {
		submit_calls=$((submit_calls + 1))
		return "$submit_rc"
	}
	setsid() {
		printf 'fallback\n' >>"$fallback_calls"
		return 0
	}
	# Join the stub child at the existing detach point, avoiding races in assertions.
	disown() {
		local child_pid="$1"
		wait "$child_pid"
		return 0
	}
	_codegraph_resolve_bin() {
		printf 'fixture-codegraph\n'
		return 0
	}
	_codegraph_resolve_worktree() {
		local worktree="$1"
		printf '%s\n' "$worktree"
		return 0
	}
	_codegraph_new_lifecycle_context() {
		AIDEVOPS_LIFECYCLE_STATE_DIR="$HOME/lifecycle"
		AIDEVOPS_CODEGRAPH_GENERATION_ID=fixture-generation
		AIDEVOPS_CODEGRAPH_RUN_ID=fixture-run
		return 0
	}
	launch_offload_pair() {
		_preflight_launch_async_cleanup fixture-cleanup "$HOME/cleanup.log" fixture
		_codegraph_launch "$HOME" 41465
		return 0
	}

	for probe_rc in 0 141 141 0 141 0; do
		launch_offload_pair
	done
	[[ "$submit_calls" -eq 12 && "$probe_calls" -eq 0 && ! -e "$fallback_calls" ]]
	printf 'PASS: both offload launchers consistently submit without a user-manager probe\n'

	submit_rc=1
	launch_offload_pair
	[[ "$submit_calls" -eq 14 && "$(wc -l <"$fallback_calls")" -eq 2 ]]
	grep -q 'transient cleanup submission failed; using nohup fallback' "$LOGFILE"
	grep -q 'status=submit-fallback reason=systemd-failed' "$_CODEGRAPH_LOG_FILE"
	printf 'PASS: failed submissions retain both fallback paths and cause logging\n'

	local_host=0
	launch_offload_pair
	[[ "$submit_calls" -eq 14 && "$(wc -l <"$fallback_calls")" -eq 4 ]]
	local_host=1
	AIDEVOPS_SKIP_SYSTEMD_CLEANUP_SERVICE=1
	AIDEVOPS_CODEGRAPH_FORCE_NO_SYSTEMD=1
	launch_offload_pair
	[[ "$submit_calls" -eq 14 && "$probe_calls" -eq 0 && "$(wc -l <"$fallback_calls")" -eq 6 ]]
	printf 'PASS: non-systemd hosts and explicit opt-outs never attempt submission\n'

	unset AIDEVOPS_SKIP_SYSTEMD_CLEANUP_SERVICE AIDEVOPS_CODEGRAPH_FORCE_NO_SYSTEMD
	# Restore the real shared host gate and simulate macOS with binaries present.
	# shellcheck source=../platform-detect.sh
	AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 source "$TEST_SCRIPTS_DIR/platform-detect.sh"
	uname() {
		printf 'Darwin\n'
		return 0
	}
	launch_offload_pair
	[[ "$submit_calls" -eq 14 && "$probe_calls" -eq 0 && "$(wc -l <"$fallback_calls")" -eq 8 ]]
	printf 'PASS: the shared host gate prevents offload attempts on macOS\n'
)

# GH#41482: enforce the macOS executability claim on Linux hosts too by
# re-running the suite once under a simulated Darwin uname shim on PATH.
if [[ -z "${_TEST_SCHEDULER_DARWIN_REEXEC:-}" && "$(command uname -s)" != "Darwin" && "${1:-}" != --systemd-runtime ]]; then
	darwin_bin="$HOME/darwin-shim-bin"
	mkdir -p "$darwin_bin"
	printf '#!/bin/sh\necho Darwin\n' >"$darwin_bin/uname"
	chmod +x "$darwin_bin/uname"
	_TEST_SCHEDULER_DARWIN_REEXEC=1 PATH="$darwin_bin:$PATH" bash "${BASH_SOURCE[0]}" >/dev/null
	printf 'PASS: suite passes end-to-end under simulated Darwin uname\n'
fi

# Explicit runtime verification on a systemd host with a working user manager.
# Use harmless payloads, not repository cleanup or a real CodeGraph index build.
if [[ "${1:-}" == --systemd-runtime ]]; then
	(
		# shellcheck source=../pulse-dispatch-preflight-lib.sh
		source "$TEST_SCRIPTS_DIR/pulse-dispatch-preflight-lib.sh"
		# shellcheck source=../codegraph-worktree-init-helper.sh
		source "$TEST_SCRIPTS_DIR/codegraph-worktree-init-helper.sh" help >/dev/null
		aidevops_systemd_host
		LOGFILE="$HOME/runtime-cleanup.log"
		_CODEGRAPH_LOG_DIR="$HOME"
		_CODEGRAPH_LOG_FILE="$HOME/runtime-codegraph.log"
		_CODEGRAPH_STATE_DIR="$HOME/runtime-state"
		# Keep the lifecycle/index payload local and inert; exercise the real
		# submission paths, unit properties, and user manager in both launchers.
		_SCRIPT_PATH=$(type -P true)
		_codegraph_resolve_bin() {
			type -P true
			return 0
		}
		# Only submission is under test: the inert payload never uses a repo.
		# Do not depend on running this suite from a linked worktree.
		_codegraph_resolve_worktree() {
			local worktree="$1"
			printf '%s\n' "$worktree"
			return 0
		}
		_codegraph_new_lifecycle_context() {
			AIDEVOPS_LIFECYCLE_STATE_DIR="$HOME/lifecycle"
			AIDEVOPS_CODEGRAPH_GENERATION_ID=runtime-fixture
			AIDEVOPS_CODEGRAPH_RUN_ID=runtime-fixture
			return 0
		}
		_preflight_launch_async_cleanup "$_SCRIPT_PATH" "$HOME/runtime-payload.log" offload-test
		_codegraph_launch "$HOME" "41465-$$"
		grep -q 'cleanup started in an isolated transient user service' "$LOGFILE"
		grep -q 'status=submitted mode=systemd' "$_CODEGRAPH_LOG_FILE"
		if grep -q 'fallback' "$LOGFILE" "$_CODEGRAPH_LOG_FILE"; then
			printf 'FAIL: real user-manager submission used a fallback\n' >&2
			exit 1
		fi
		printf 'PASS: both real systemd-run user submissions created transient units (inert payloads)\n'
	)
fi

# GH#42982: crontab probes must not fire the ERR trap (exit 127) when crontab is absent.
(
	nocron_bin="$HOME/nocron-bin"
	mkdir -p "$nocron_bin"
	for _tool in grep cat; do
		ln -sf "$(type -P "$_tool")" "$nocron_bin/$_tool"
	done
	unset -f crontab
	PATH="$nocron_bin"
	trap 'printf "FAIL: ERR trap fired at line %s\n" "$LINENO" >&2; exit 1' ERR
	# shellcheck source=../setup/_scheduler_runtime.sh
	source "$TEST_SCRIPTS_DIR/setup/_scheduler_runtime.sh"
	_ensure_cron_path
	printf 'PASS: crontab-less PATH does not trigger ERR trap in _ensure_cron_path\n'
)
