#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Test systemd unit file generation (GH#18789)
#
# Verifies that generated service files use bare (unquoted) values for
# StandardOutput= and StandardError= directives. systemd does NOT strip
# outer quotes from those values — "append:/path" is treated as a literal
# filename with quote characters, causing the directive to be silently
# ignored. See GH#18789 for the investigation and fix.
#
# Requires: systemd-analyze (available on Linux with systemd)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)" || exit
REPO_SCRIPTS_DIR="${REPO_ROOT}/.agents/scripts"

# shellcheck source=../setup/modules/schedulers-linux.sh
source "${REPO_SCRIPTS_DIR}/setup/modules/schedulers-linux.sh"
# shellcheck source=../pulse-dispatch-preflight-lib.sh
source "${REPO_SCRIPTS_DIR}/pulse-dispatch-preflight-lib.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0

print_result() {
	local test_name="$1"
	local passed="$2"
	local message="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))

	if [[ "$passed" -eq 0 ]]; then
		printf '%bPASS%b %s\n' "$TEST_GREEN" "$TEST_RESET" "$test_name"
		return 0
	fi

	printf '%bFAIL%b %s\n' "$TEST_RED" "$TEST_RESET" "$test_name"
	if [[ -n "$message" ]]; then
		printf '       %s\n' "$message"
	fi
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

systemd_analyze_available() {
	if ! command -v systemd-analyze >/dev/null 2>&1; then
		printf 'SKIP: systemd-analyze not available; parse checks omitted\n'
		return 1
	fi
	return 0
}

# --- Unit generation helpers (mirrors the real generators) ---

generate_scheduler_unit() {
	local log_file="$1"
	local service_file="$2"
	printf '%s' "[Unit]
Description=aidevops test-service
After=network.target

[Service]
Type=oneshot
KillMode=control-group
ExecStart=/usr/bin/env bash -lc 'echo hello'
TimeoutStartSec=60
StandardOutput=append:${log_file}
StandardError=append:${log_file}

[Install]
WantedBy=multi-user.target
" >"$service_file"
	return 0
}

generate_autoupdate_unit() {
	local log_file="$1"
	local service_file="$2"
	printf '%s' "[Unit]
Description=aidevops auto-update-test
After=network.target

[Service]
Type=oneshot
KillMode=control-group
ExecStart=/usr/bin/env bash -lc 'echo check'
TimeoutStartSec=120
Nice=10
IOSchedulingClass=idle
StandardOutput=append:${log_file}
StandardError=append:${log_file}

[Install]
WantedBy=multi-user.target
" >"$service_file"
	return 0
}

generate_reposync_unit() {
	local log_file="$1"
	local service_file="$2"
	printf '%s' "[Unit]
Description=aidevops repo-sync-test
After=network.target

[Service]
Type=oneshot
KillMode=control-group
ExecStart=/usr/bin/env bash -lc 'echo sync'
TimeoutStartSec=300
Nice=10
IOSchedulingClass=idle
StandardOutput=append:${log_file}
StandardError=append:${log_file}

[Install]
WantedBy=multi-user.target
" >"$service_file"
	return 0
}

generate_supervisor_pulse_unit() {
	local log_file="$1"
	local service_file="$2"
	printf '%s' "[Unit]
Description=aidevops aidevops-supervisor-pulse
After=network.target

[Service]
Type=oneshot
KillMode=control-group
ExecStart=/usr/bin/env bash -lc 'echo pulse'
TimeoutStartSec=3600
TimeoutStopSec=30
SendSIGKILL=yes
StandardOutput=append:${log_file}
StandardError=append:${log_file}

[Install]
WantedBy=multi-user.target
" >"$service_file"
	return 0
}

test_real_scheduler_units_verify() {
	local tmpdir=""
	local service_name="aidevops-killmode-test-$$"
	local service_file=""
	local timer_file=""
	local service_text=""
	local timer_text=""
	local verify_output=""
	local rc=0
	tmpdir=$(mktemp -d)
	service_file="${tmpdir}/home/.config/systemd/user/${service_name}.service"
	timer_file="${tmpdir}/home/.config/systemd/user/${service_name}.timer"
	mkdir -p "${tmpdir}/bin" "${tmpdir}/home"
	printf '%s\n' '#!/usr/bin/env bash' 'exit 1' >"${tmpdir}/bin/systemctl"
	chmod +x "${tmpdir}/bin/systemctl"

	(
		export HOME="${tmpdir}/home"
		export PATH="${tmpdir}/bin:${PATH}"
		_install_scheduler_systemd "$service_name" "true" "60" \
			"${tmpdir}/scheduler.log" "" "false" "false" "" "60" >/dev/null 2>&1 || true
	)

	if [[ ! -f "$service_file" || ! -f "$timer_file" ]]; then
		rc=1
	else
		service_text=$(<"$service_file")
		timer_text=$(<"$timer_file")
		[[ "$service_text" == *"KillMode=control-group"* ]] || rc=1
		[[ "$service_text" == *"ExecStart=/usr/bin/env bash -lc"* ]] || rc=1
		[[ "$timer_text" == *"OnUnitActiveSec=60"* ]] || rc=1
		# GH#41903: a restarted timer must have a base to fire from.
		[[ "$timer_text" == *"OnActiveSec=60"* ]] || rc=1
		[[ "$timer_text" == *"Persistent=true"* ]] || rc=1

		if command -v systemd-analyze >/dev/null 2>&1; then
			if ! verify_output=$(systemd-analyze verify "$service_file" "$timer_file" 2>&1); then
				rc=1
			fi
		else
			verify_output="systemd-analyze unavailable; static unit assertions used"
		fi
	fi

	if [[ "$rc" -eq 0 ]]; then
		print_result "real shared scheduler service and timer verify" 0
	else
		print_result "real shared scheduler service and timer verify" 1 \
			"service=${service_file}: ${service_text//$'\n'/ | }; timer=${timer_file}: ${timer_text//$'\n'/ | }; verify=${verify_output:-not run}"
	fi
	rm -rf "$tmpdir"
	return 0
}

test_standalone_templates_use_control_group() {
	local relative_path=""
	local template_path=""
	local failures=""
	local -a templates=(
		"auto-update-helper-scheduler.sh"
		"routine-helper.sh"
		"repo-aidevops-health-helper.sh"
		"repo-sync-helper.sh"
		"worker-watchdog-cmd.sh"
		"setup/modules/schedulers-linux.sh"
	)

	for relative_path in "${templates[@]}"; do
		template_path="${REPO_SCRIPTS_DIR}/${relative_path}"
		if ! grep -q '^KillMode=control-group$' "$template_path" || grep -q '^KillMode=process$' "$template_path"; then
			failures+="${relative_path} "
		fi
	done

	if [[ -z "$failures" ]]; then
		print_result "synchronous systemd templates use control-group cleanup" 0
	else
		print_result "synchronous systemd templates use control-group cleanup" 1 \
			"Unexpected KillMode policy in: ${failures% }"
	fi
	return 0
}

# Render the real auto-update service via `auto-update-helper.sh enable` in an
# isolated HOME and print its TimeoutStartSec value.
# Args: $1 = scratch dir, $2 = update interval (minutes)
render_autoupdate_timeout() {
	local tmpdir="$1"
	local interval="$2"
	local home_dir="${tmpdir}/home-${interval}"
	local bin_dir="${tmpdir}/bin"
	local service_file="${home_dir}/.config/systemd/user/aidevops-auto-update.service"

	mkdir -p "$bin_dir" "${home_dir}/.aidevops"
	ln -s "${REPO_ROOT}/.agents" "${home_dir}/.aidevops/agents"
	# Hermetic stubs: never touch the real user's systemd, crontab or linger state.
	printf '%s\n' '#!/usr/bin/env bash' 'exit 0' >"${bin_dir}/systemctl"
	printf '%s\n' '#!/usr/bin/env bash' 'exit 0' >"${bin_dir}/crontab"
	printf '%s\n' '#!/usr/bin/env bash' 'exit 0' >"${bin_dir}/loginctl"
	chmod +x "${bin_dir}/systemctl" "${bin_dir}/crontab" "${bin_dir}/loginctl"

	HOME="$home_dir" PATH="${bin_dir}:${PATH}" AIDEVOPS_SCHEDULER=systemd \
		AIDEVOPS_UPDATE_INTERVAL="$interval" \
		bash "${REPO_SCRIPTS_DIR}/auto-update-helper.sh" enable >/dev/null 2>&1 || true

	if [[ -f "$service_file" ]]; then
		sed -n 's/^TimeoutStartSec=//p' "$service_file"
	fi
	return 0
}

# GH#37991: the auto-update unit timeout must fit a version update plus the
# freshness checks. It tracks the interval but never drops below 600s.
test_autoupdate_unit_timeout_floor() {
	local tmpdir=""
	local short_timeout=""
	local long_timeout=""
	local stale_templates=""
	local relative_path=""
	tmpdir=$(mktemp -d)

	short_timeout=$(render_autoupdate_timeout "$tmpdir" 1)
	long_timeout=$(render_autoupdate_timeout "$tmpdir" 15)
	rm -rf "$tmpdir"

	for relative_path in auto-update-helper.sh auto-update-helper-scheduler.sh; do
		if grep -q '^TimeoutStartSec=120$' "${REPO_SCRIPTS_DIR}/${relative_path}"; then
			stale_templates+="${relative_path} "
		fi
	done

	if [[ "$short_timeout" == "600" && "$long_timeout" == "900" && -z "$stale_templates" ]]; then
		print_result "auto-update unit timeout tracks interval with a 600s floor" 0
	else
		print_result "auto-update unit timeout tracks interval with a 600s floor" 1 \
			"interval 1m=>'${short_timeout}' (want 600), 15m=>'${long_timeout}' (want 900), hard-coded 120 in: ${stale_templates:-none}"
	fi
	return 0
}

# --- Tests ---

test_auto_update_idempotent_refresh() {
	local tmpdir rc=0
	tmpdir=$(mktemp -d)
	mkdir -p "${tmpdir}/home/.aidevops/agents/scripts" "${tmpdir}/home/.config/systemd/user"
	ln -s "${REPO_SCRIPTS_DIR}/auto-update-helper.sh" "${tmpdir}/home/.aidevops/agents/scripts/auto-update-helper.sh"
	(
		export HOME="${tmpdir}/home"
		# Source the real command implementation, then replace only external dependencies.
		source "${REPO_SCRIPTS_DIR}/auto-update-helper.sh" help >/dev/null
		_daemon_is_loaded() { return 0; }
		_get_scheduler_backend() { printf 'systemd\n'; return 0; }
		get_feature_toggle() { printf '17\n'; return 0; }
		systemctl() { printf '%s\n' "$*" >>"${tmpdir}/calls"; return 0; }
		local AUTO_UPDATE_SERVICE_CONTENT="" AUTO_UPDATE_TIMER_CONTENT=""
		_render_auto_update_systemd_units "$HOME/.aidevops/agents/scripts/auto-update-helper.sh" 17
		printf '%s' "$AUTO_UPDATE_TIMER_CONTENT" >"${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.timer"
		printf 'TimeoutStartSec=120\n' >"${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.service"
		cmd_enable --idempotent
		cmp -s "${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.service" <(printf '%s' "$AUTO_UPDATE_SERVICE_CONTENT") || exit 1
		grep -q '^OnUnitActiveSec=1020$' "${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.timer" || exit 1
		grep -q '^OnActiveSec=1020$' "${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.timer" || exit 1
		local inode inode_after
		inode=$(ls -di "${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.service") || exit 1
		[[ -n "$inode" ]] || exit 1
		cmd_enable --idempotent
		inode_after=$(ls -di "${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.service") || exit 1
		[[ -n "$inode_after" && "$inode" == "$inode_after" ]] || exit 1
		# One reload for the drift; the re-arm probe only reads timer state.
		[[ "$(grep -cx -- '--user daemon-reload' "${tmpdir}/calls")" == 1 ]] || exit 1
		! grep -q -- 'restart' "${tmpdir}/calls" || exit 1

		# Exercise recovery through the entrypoint and after guarded re-sourcing
		# of its shared scheduler, without a live user manager.
		local implementation reload_status reload_attempts fallback_calls status
		local unit_dir="$SYSTEMD_SERVICE_DIR"
		for implementation in standalone scheduler; do
			if [[ "$implementation" == scheduler ]]; then
				source "${REPO_SCRIPTS_DIR}/auto-update-helper-scheduler.sh"
			fi
			_daemon_is_loaded() { return 0; }
			_get_scheduler_backend() { printf 'systemd\n'; return 0; }
			reload_status=1 reload_attempts=0 fallback_calls=0
			systemctl() {
				[[ "$*" != *daemon-reload* ]] || reload_attempts=$((reload_attempts + 1))
				return "$reload_status"
			}
			_cmd_enable_cron() { fallback_calls=$((fallback_calls + 1)); return 0; }
			printf 'stale\n' >"${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.service"
			status=0
			cmd_enable --idempotent || status=$?
			[[ "$status" -ne 0 && "$reload_attempts" -eq 1 ]] || exit 1
			[[ -f "${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.reload-pending" ]] || exit 1
			reload_status=0
			cmd_enable --idempotent || exit 1
			[[ "$reload_attempts" -eq 2 ]] || exit 1
			[[ ! -f "${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.reload-pending" ]] || exit 1
			cmd_enable --idempotent || exit 1
			[[ "$reload_attempts" -eq 2 ]] || exit 1
			reload_status=1
			# GH#41251: reload failure on a systemd host fails; no cron fallback.
			status=0
			_cmd_enable_systemd "$HOME/.aidevops/agents/scripts/auto-update-helper.sh" 17 || status=$?
			[[ "$status" -ne 0 && "$fallback_calls" -eq 0 ]] || exit 1
			# A unit-directory error must fail rather than claim cron recovery.
			mv "$unit_dir" "${unit_dir}.saved" || exit 1
			printf 'not a directory\n' >"$unit_dir"
			status=0
			_cmd_enable_systemd "$HOME/.aidevops/agents/scripts/auto-update-helper.sh" 17 || status=$?
			rm -f "$unit_dir"
			mv "${unit_dir}.saved" "$unit_dir" || exit 1
			[[ "$status" -eq 1 && "$fallback_calls" -eq 0 ]] || exit 1
		done
	) || rc=1
	rm -rf "$tmpdir"
	print_result "auto-update idempotent enable repairs drift once" "$rc"
	return 0
}

# GH#41903: only an elapsed timer (active, no next trigger) is restarted.
test_rearm_only_restarts_elapsed_timer() {
	local tmpdir="" rc=0
	tmpdir=$(mktemp -d)
	(
		systemctl() {
			printf '%s\n' "$*" >>"${tmpdir}/calls"
			[[ "$*" != *--property=SubState* ]] || printf '%s\n' "$TIMER_SUB_STATE"
			return 0
		}
		TIMER_SUB_STATE=waiting aidevops_systemd_rearm_timer fixture.timer || exit 1
		TIMER_SUB_STATE=running aidevops_systemd_rearm_timer fixture.timer || exit 1
		! grep -q -- 'restart' "${tmpdir}/calls" || exit 1
		TIMER_SUB_STATE=elapsed aidevops_systemd_rearm_timer fixture.timer || exit 1
		grep -qx -- '--user restart fixture.timer' "${tmpdir}/calls" || exit 1
	) || rc=1
	rm -rf "$tmpdir"
	print_result "re-arm restarts only an elapsed systemd timer" "$rc"
	return 0
}

test_quoted_stdout_fails_verify() {
	local tmpdir
	tmpdir=$(mktemp -d)
	local service_file="${tmpdir}/test-quoted.service"
	local log_file="/tmp/test.log"

	printf '%s' "[Unit]
Description=test quoted stdout

[Service]
Type=oneshot
ExecStart=/usr/bin/true
StandardOutput=\"append:${log_file}\"
" >"$service_file"

	local output
	output=$(systemd-analyze verify "$service_file" 2>&1 || true)

	rm -rf "$tmpdir"

	if grep -q "Failed to parse output specifier" <<<"$output"; then
		print_result "quoted StandardOutput= fails systemd-analyze verify" 0
	else
		print_result "quoted StandardOutput= fails systemd-analyze verify" 1 \
			"Expected 'Failed to parse output specifier' but got: $output"
	fi
	return 0
}

test_bare_stdout_passes_verify() {
	local tmpdir
	tmpdir=$(mktemp -d)
	local service_file="${tmpdir}/test-bare.service"
	local log_file="/tmp/test.log"

	printf '%s' "[Unit]
Description=test bare stdout

[Service]
Type=oneshot
ExecStart=/usr/bin/true
StandardOutput=append:${log_file}
" >"$service_file"

	local output
	output=$(systemd-analyze verify "$service_file" 2>&1 || true)

	rm -rf "$tmpdir"

	if grep -q "Failed to parse output specifier" <<<"$output"; then
		print_result "bare StandardOutput= passes systemd-analyze verify" 1 \
			"Unexpected parse failure: $output"
	else
		print_result "bare StandardOutput= passes systemd-analyze verify" 0
	fi
	return 0
}

test_scheduler_unit_passes_verify() {
	local tmpdir
	tmpdir=$(mktemp -d)
	local service_file="${tmpdir}/scheduler.service"
	local log_file="/tmp/aidevops-scheduler.log"

	generate_scheduler_unit "$log_file" "$service_file"

	local output
	output=$(systemd-analyze verify "$service_file" 2>&1 || true)

	rm -rf "$tmpdir"

	if grep -q "Failed to parse output specifier" <<<"$output"; then
		print_result "scheduler generator: StandardOutput= passes verify" 1 \
			"Parse failure in generated unit: $output"
	else
		print_result "scheduler generator: StandardOutput= passes verify" 0
	fi
	return 0
}

test_autoupdate_unit_passes_verify() {
	local tmpdir
	tmpdir=$(mktemp -d)
	local service_file="${tmpdir}/autoupdate.service"
	local log_file="/tmp/aidevops-update.log"

	generate_autoupdate_unit "$log_file" "$service_file"

	local output
	output=$(systemd-analyze verify "$service_file" 2>&1 || true)

	rm -rf "$tmpdir"

	if grep -q "Failed to parse output specifier" <<<"$output"; then
		print_result "auto-update generator: StandardOutput= passes verify" 1 \
			"Parse failure in generated unit: $output"
	else
		print_result "auto-update generator: StandardOutput= passes verify" 0
	fi
	return 0
}

test_reposync_unit_passes_verify() {
	local tmpdir
	tmpdir=$(mktemp -d)
	local service_file="${tmpdir}/reposync.service"
	local log_file="/tmp/aidevops-repo-sync.log"

	generate_reposync_unit "$log_file" "$service_file"

	local output
	output=$(systemd-analyze verify "$service_file" 2>&1 || true)

	rm -rf "$tmpdir"

	if grep -q "Failed to parse output specifier" <<<"$output"; then
		print_result "repo-sync generator: StandardOutput= passes verify" 1 \
			"Parse failure in generated unit: $output"
	else
		print_result "repo-sync generator: StandardOutput= passes verify" 0
	fi
	return 0
}

test_supervisor_pulse_unit_uses_control_group_kill() {
	local tmpdir
	tmpdir=$(mktemp -d)
	local service_file="${tmpdir}/aidevops-supervisor-pulse.service"
	local log_file="/tmp/aidevops-supervisor-pulse.log"

	generate_supervisor_pulse_unit "$log_file" "$service_file"

	local output
	output=$(systemd-analyze verify "$service_file" 2>&1 || true)

	local kill_mode
	kill_mode=$(grep -E '^KillMode=' "$service_file" || true)
	local timeout_stop
	timeout_stop=$(grep -E '^TimeoutStopSec=30$' "$service_file" || true)
	local sigkill
	sigkill=$(grep -E '^SendSIGKILL=yes$' "$service_file" || true)

	rm -rf "$tmpdir"

	if grep -q "Failed to parse" <<<"$output"; then
		print_result "supervisor pulse unit verifies with control-group kill" 1 \
			"Parse failure in generated unit: $output"
	elif [[ "$kill_mode" != "KillMode=control-group" || -z "$timeout_stop" || -z "$sigkill" ]]; then
		print_result "supervisor pulse unit verifies with control-group kill" 1 \
			"Expected KillMode=control-group, TimeoutStopSec=30, SendSIGKILL=yes"
	else
		print_result "supervisor pulse unit verifies with control-group kill" 0
	fi
	return 0
}

test_no_literal_quotes_in_scheduler_unit() {
	local tmpdir
	tmpdir=$(mktemp -d)
	local service_file="${tmpdir}/scheduler.service"
	local log_file="/tmp/aidevops-scheduler.log"

	generate_scheduler_unit "$log_file" "$service_file"

	# StandardOutput= and StandardError= values must not contain literal "
	local bad_lines
	bad_lines=$(grep -E '^(StandardOutput|StandardError)=.*"' "$service_file" || true)

	rm -rf "$tmpdir"

	if [[ -n "$bad_lines" ]]; then
		print_result "scheduler unit has no quoted StandardOutput/StandardError" 1 \
			"Found literal quotes: $bad_lines"
	else
		print_result "scheduler unit has no quoted StandardOutput/StandardError" 0
	fi
	return 0
}

test_no_literal_quotes_in_autoupdate_unit() {
	local tmpdir
	tmpdir=$(mktemp -d)
	local service_file="${tmpdir}/autoupdate.service"
	local log_file="/tmp/aidevops-update.log"

	generate_autoupdate_unit "$log_file" "$service_file"

	local bad_lines
	bad_lines=$(grep -E '^(StandardOutput|StandardError)=.*"' "$service_file" || true)

	rm -rf "$tmpdir"

	if [[ -n "$bad_lines" ]]; then
		print_result "auto-update unit has no quoted StandardOutput/StandardError" 1 \
			"Found literal quotes: $bad_lines"
	else
		print_result "auto-update unit has no quoted StandardOutput/StandardError" 0
	fi
	return 0
}

test_no_literal_quotes_in_reposync_unit() {
	local tmpdir
	tmpdir=$(mktemp -d)
	local service_file="${tmpdir}/reposync.service"
	local log_file="/tmp/aidevops-repo-sync.log"

	generate_reposync_unit "$log_file" "$service_file"

	local bad_lines
	bad_lines=$(grep -E '^(StandardOutput|StandardError)=.*"' "$service_file" || true)

	rm -rf "$tmpdir"

	if [[ -n "$bad_lines" ]]; then
		print_result "repo-sync unit has no quoted StandardOutput/StandardError" 1 \
			"Found literal quotes: $bad_lines"
	else
		print_result "repo-sync unit has no quoted StandardOutput/StandardError" 0
	fi
	return 0
}

write_cleanup_launcher_stubs() {
	local bin_dir="$1"
	mkdir -p "$bin_dir"
	cat >"${bin_dir}/uname" <<'STUB'
#!/usr/bin/env bash
printf 'Linux\n'
exit 0
STUB
	cat >"${bin_dir}/systemctl" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "--user" && "${2:-}" == "list-units" && -n "${SYSTEMCTL_ACTIVE_UNIT:-}" ]]; then
	printf '  %s loaded active running aidevops cleanup\n' "$SYSTEMCTL_ACTIVE_UNIT"
fi
exit 0
STUB
	cat >"${bin_dir}/systemd-run" <<'STUB'
#!/usr/bin/env bash
{
	printf 'CALL'
	for arg in "$@"; do
		printf '\t%s' "$arg"
	done
	printf '\n'
} >>"$SYSTEMD_RUN_CAPTURE"
[[ "${SYSTEMD_RUN_FAIL:-0}" == "1" ]] && exit 1
exit 0
STUB
	cat >"${bin_dir}/nohup" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$NOHUP_CAPTURE"
exit 0
STUB
	chmod +x "${bin_dir}/uname" "${bin_dir}/systemctl" \
		"${bin_dir}/systemd-run" "${bin_dir}/nohup"
	return 0
}

write_cleanup_launcher_helpers() {
	local helper_dir="$1"
	local helper_name=""
	mkdir -p "$helper_dir"
	for helper_name in worktrees stashes remote-branches; do
		cat >"${helper_dir}/${helper_name}.sh" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
		chmod +x "${helper_dir}/${helper_name}.sh"
	done
	return 0
}

test_cleanup_helpers_use_transient_systemd_units() {
	local tmpdir=""
	local capture="" fallback_capture="" parent_log=""
	local calls=0 unit_count=0 launch_call_count=0 rc=0
	local merge_first_source="" cleanup_source=""
	tmpdir=$(mktemp -d)
	capture="${tmpdir}/systemd-run.log"
	fallback_capture="${tmpdir}/nohup.log"
	parent_log="${tmpdir}/pulse.log"
	write_cleanup_launcher_stubs "${tmpdir}/bin"
	write_cleanup_launcher_helpers "${tmpdir}/helpers"

	(
		export HOME="${tmpdir}/home"
		export PATH="${tmpdir}/bin:${PATH}"
		export XDG_CONFIG_HOME="${tmpdir}/xdg-config"
		export CLEANUP_WORKTREES_ASYNC_CADENCE_MIN=23
		export AIDEVOPS_DIRTY_BACKUP_MAX_UNTRACKED_FILES=1234
		export AIDEVOPS_REMOTE_BRANCH_CLEANUP_APPLY=1
		export SYSTEMD_RUN_CAPTURE="$capture"
		export NOHUP_CAPTURE="$fallback_capture"
		export UNRELATED_ENV_SENTINEL="must-not-cross-boundary"
		export GH_TOKEN="must-not-cross-boundary"
		LOGFILE="$parent_log"
		_preflight_launch_async_cleanup "${tmpdir}/helpers/worktrees.sh" "${tmpdir}/worktrees.log" "worktrees"
		_preflight_launch_async_cleanup "${tmpdir}/helpers/stashes.sh" "${tmpdir}/stashes.log" "stashes"
		_preflight_launch_async_cleanup "${tmpdir}/helpers/remote-branches.sh" "${tmpdir}/remote-branches.log" "remote-branches"
	)

	calls=$(wc -l <"$capture" | tr -d ' ')
	unit_count=$(grep -oE -- '--unit=[^[:space:]]+' "$capture" | sort -u | wc -l | tr -d ' ')
	[[ "$calls" == "3" && "$unit_count" == "3" ]] || rc=1
	for required in \
		'--collect' '--no-block' '--property=Type=exec' '--property=RuntimeMaxSec=3600' \
		'--property=TimeoutStopSec=30' '--property=KillMode=control-group' \
		'--property=SendSIGKILL=yes' '--property=Nice=10' \
		'--property=IOSchedulingClass=idle' $'\t-i\t' \
		"HOME=${tmpdir}/home" "PATH=${tmpdir}/bin:" \
		"XDG_CONFIG_HOME=${tmpdir}/xdg-config" \
		'CLEANUP_WORKTREES_ASYNC_CADENCE_MIN=23' \
		'AIDEVOPS_DIRTY_BACKUP_MAX_UNTRACKED_FILES=1234' \
		'AIDEVOPS_REMOTE_BRANCH_CLEANUP_APPLY=1'; do
		grep -qF -- "$required" "$capture" || rc=1
	done
	for unit_prefix in worktrees stashes remote-branches; do
		grep -qE -- "--unit=aidevops-cleanup-${unit_prefix}-[0-9]+-[0-9]+" "$capture" || rc=1
		grep -qF -- "--property=StandardOutput=append:${tmpdir}/${unit_prefix}.log" "$capture" || rc=1
		grep -qF -- "--property=StandardError=append:${tmpdir}/${unit_prefix}.log" "$capture" || rc=1
		grep -qF -- "${tmpdir}/helpers/${unit_prefix}.sh" "$capture" || rc=1
	done
	if grep -qE 'UNRELATED_ENV_SENTINEL=|GH_TOKEN=' "$capture"; then
		rc=1
	fi
	[[ ! -s "$fallback_capture" ]] || rc=1
	merge_first_source=$(declare -f _preflight_start_merge_first)
	[[ "$merge_first_source" == *"nohup"* ]] || rc=1
	[[ "$merge_first_source" != *"_preflight_launch_async_cleanup"* ]] || rc=1
	# GH#37218: launches live in the unbudgeted starter; the cleanup stage only
	# delegates to it when the cycle has not started the helpers yet.
	cleanup_source=$(declare -f _preflight_start_async_cleanups)
	launch_call_count=$(printf '%s\n' "$cleanup_source" | grep -c '_preflight_launch_async_cleanup')
	[[ "$launch_call_count" == "3" && "$cleanup_source" != *"nohup"* ]] || rc=1
	cleanup_source=$(declare -f _preflight_cleanup_and_ledger)
	[[ "$cleanup_source" == *"_preflight_start_async_cleanups"* && "$cleanup_source" != *"nohup"* ]] || rc=1
	[[ "$cleanup_source" != *"_preflight_launch_async_cleanup "* ]] || rc=1

	rm -rf "$tmpdir"
	print_result "cleanup helpers use isolated transient units with an environment allowlist" "$rc"
	return 0
}

test_cleanup_transient_failure_falls_back_once() {
	local tmpdir=""
	local capture="" fallback_capture="" parent_log=""
	local attempts=0 systemd_calls=0 fallback_calls=0 rc=0
	tmpdir=$(mktemp -d)
	capture="${tmpdir}/systemd-run.log"
	fallback_capture="${tmpdir}/nohup.log"
	parent_log="${tmpdir}/pulse.log"
	write_cleanup_launcher_stubs "${tmpdir}/bin"
	write_cleanup_launcher_helpers "${tmpdir}/helpers"

	(
		export HOME="${tmpdir}/home"
		export PATH="${tmpdir}/bin:${PATH}"
		export SYSTEMD_RUN_CAPTURE="$capture"
		export SYSTEMD_RUN_FAIL=1
		export NOHUP_CAPTURE="$fallback_capture"
		export AIDEVOPS_CLEANUP_SYSTEMD_RUNTIME_MAX_SEC="invalid"
		LOGFILE="$parent_log"
		_preflight_launch_async_cleanup "${tmpdir}/helpers/worktrees.sh" "${tmpdir}/worktrees.log" "worktrees"
		while [[ ! -s "$fallback_capture" && "$attempts" -lt 20 ]]; do
			sleep 0.05
			attempts=$((attempts + 1))
		done
	)

	systemd_calls=$(wc -l <"$capture" | tr -d ' ')
	fallback_calls=$(wc -l <"$fallback_capture" | tr -d ' ')
	[[ "$systemd_calls" == "1" && "$fallback_calls" == "1" ]] || rc=1
	grep -qF -- '--property=RuntimeMaxSec=3600' "$capture" || rc=1
	grep -qF -- "${tmpdir}/helpers/worktrees.sh" "$fallback_capture" || rc=1

	rm -rf "$tmpdir"
	print_result "failed transient cleanup submission uses exactly one nohup fallback" "$rc"
	return 0
}

# GH#41701: stage subshells share $$ and lose the sequence counter, so two
# launches from sibling subshells must get distinct units; a launch while a
# cleanup unit is active must not submit or fall back to nohup.
test_cleanup_unit_names_unique_across_subshells() {
	local tmpdir="" capture="" fallback_capture="" parent_log=""
	local calls=0 unit_count=0 fallback_calls=0 rc=0
	tmpdir=$(mktemp -d)
	capture="${tmpdir}/systemd-run.log"
	fallback_capture="${tmpdir}/nohup.log"
	parent_log="${tmpdir}/pulse.log"
	: >"$capture"
	: >"$fallback_capture"
	write_cleanup_launcher_stubs "${tmpdir}/bin"
	write_cleanup_launcher_helpers "${tmpdir}/helpers"

	(
		export HOME="${tmpdir}/home"
		export PATH="${tmpdir}/bin:${PATH}"
		export SYSTEMD_RUN_CAPTURE="$capture"
		export NOHUP_CAPTURE="$fallback_capture"
		LOGFILE="$parent_log"
		(_preflight_launch_async_cleanup "${tmpdir}/helpers/worktrees.sh" "${tmpdir}/worktrees.log" "worktrees")
		(_preflight_launch_async_cleanup "${tmpdir}/helpers/worktrees.sh" "${tmpdir}/worktrees.log" "worktrees")
		# A loaded active unit for the same name: no submission, no nohup.
		export SYSTEMCTL_ACTIVE_UNIT="aidevops-cleanup-worktrees-123-1-4567.service"
		(_preflight_launch_async_cleanup "${tmpdir}/helpers/worktrees.sh" "${tmpdir}/worktrees.log" "worktrees")
		# A different cleanup name is unaffected by the active worktrees unit.
		(_preflight_launch_async_cleanup "${tmpdir}/helpers/stashes.sh" "${tmpdir}/stashes.log" "stashes")
	)

	calls=$(wc -l <"$capture" | tr -d ' ')
	unit_count=$(grep -oE -- '--unit=[^[:space:]]+' "$capture" | sort -u | wc -l | tr -d ' ')
	fallback_calls=$(wc -l <"$fallback_capture" | tr -d ' ')
	[[ "$calls" == "3" && "$unit_count" == "3" && "$fallback_calls" == "0" ]] || rc=1
	grep -qF -- 'cleanup already running' "$parent_log" || rc=1

	rm -rf "$tmpdir"
	print_result "cleanup launches get unique units and skip duplicates without nohup fallback" "$rc"
	return 0
}

# GH#40917: exercise the real generators, not a copied unit template.
test_scheduler_node_login_prologue() {
	local tmpdir="" unit="" cron="" command="" escaped="" result="" rc=0
	tmpdir=$(mktemp -d)
	(
		export HOME="${tmpdir}/home"
		systemctl() { return 0; }
		crontab() {
			[[ "${1:-}" != -l ]] || return 0
			command cat
			return 0
		}
		_install_scheduler_systemd fixture 'command -v node' 60 "${tmpdir}/log" '' false false '' 60
		_install_scheduler_cron fixture '* * * * *' 'command -v node' "${tmpdir}/log" ''
	) >"${tmpdir}/cron"
	unit=$(<"${tmpdir}/home/.config/systemd/user/fixture.service")
	cron=$(<"${tmpdir}/cron")
	# shellcheck disable=SC2016
	[[ "$unit" == *'$$NVM_DIR/nvm.sh'* && "$unit" == *'$$HOME/.nvm'* ]] || rc=1
	[[ "$unit" == *'nvm use --silent default; fi; if [[ -n '* && "$unit" == *'export PATH; fi; command -v node'* ]] || rc=1
	[[ "$cron" == *'nvm use --silent default; fi; if [[ -n '* && "$cron" == *'export PATH; fi; command -v node'* && "$cron" != *$'\n'* ]] || rc=1
	command=$(_scheduler_login_command 'command -v node')
	# GH#43436: the PATH restore expands $HOME at runtime; no setup-time value is baked.
	[[ "$command" != *'PATH=/'* && "$command" != *'PATH="/'* && "$command" != *"${HOME}/"* ]] || rc=1
	# Cron consumes escaped percent signs before /bin/sh consumes quoting.
	# shellcheck disable=SC2016
	command='printf "%s" "a single '\''quote $HOME 100%"'
	escaped=$(_cron_escape "$command")
	[[ "$escaped" == *'\%'* ]] || rc=1
	escaped="${escaped//\\%/%}"
	result=$(sh -c "printf '%s' $escaped")
	[[ "$result" == "$command" ]] || rc=1
	rm -rf "$tmpdir"
	print_result "scheduler login prologue survives systemd and cron transport without rebaking PATH" "$rc"
	return 0
}

# Render each standalone implementation in an isolated HOME, with no live
# systemctl calls. Re-running these installers also replaces existing units.
render_standalone_login_unit() (
	local home_dir="$1"
	local generator="$2"
	local script_path="$3"
	export HOME="$home_dir"
	mkdir -p "$HOME/.config/systemd/user"
	systemctl() { return 0; }
	export -f systemctl
	case "$generator" in
	auto-update)
		source "${REPO_SCRIPTS_DIR}/auto-update-helper.sh" help >/dev/null
		_render_auto_update_systemd_units "$script_path" 60
		printf '%s' "$AUTO_UPDATE_SERVICE_CONTENT" >"$HOME/.config/systemd/user/test.service"
		;;
	repo-sync|repo-aidevops-health)
		# shellcheck source=/dev/null
		source "${REPO_SCRIPTS_DIR}/${generator}-helper.sh" help >/dev/null
		_enable_systemd "$script_path" 60 >/dev/null
		;;
	worker-watchdog)
		source "${REPO_SCRIPTS_DIR}/worker-watchdog.sh"
		_install_systemd "$script_path" >/dev/null
		;;
	routine)
		bash "${REPO_SCRIPTS_DIR}/routine-helper.sh" install-systemd --name test \
			--schedule '0 9 * * *' --dir "$HOME" --prompt test >/dev/null
		;;
	esac
	return 0
)

test_standalone_node_login_prologue() {
	local tmpdir="" generator="" service_file="" unit="" line="" command="" result="" rc=0
	tmpdir=$(mktemp -d)
	for generator in auto-update repo-sync repo-aidevops-health worker-watchdog routine; do
		rc=0
		local home_dir="${tmpdir}/${generator} space%"
		local script_path="${home_dir}/fixture script.sh"
		mkdir -p "$home_dir/.nvm/bin" "$home_dir/.aidevops/agents/scripts"
		# Only the nvm fixture supplies node, after the login profile has run.
		# shellcheck disable=SC2016
		printf '%s\n' 'nvm() { PATH="$NVM_DIR/bin:$PATH"; export PATH; return 0; }' >"$home_dir/.nvm/nvm.sh"
		printf '#!/bin/sh\nprintf "fixture-node\\n"\n' >"$home_dir/.nvm/bin/node"
		printf '#!/usr/bin/env bash\nnode\n' >"$script_path"
		chmod +x "$script_path" "$home_dir/.nvm/bin/node"
		cp "$script_path" "$home_dir/.aidevops/agents/scripts/headless-runtime-helper.sh"
		render_standalone_login_unit "$home_dir" "$generator" "$script_path"
		for service_file in "$home_dir/.config/systemd/user/"*.service; do
			unit=$(<"$service_file")
			# shellcheck disable=SC2016
			[[ "$unit" == *'$$NVM_DIR/nvm.sh'* && "$unit" == *'$$HOME/.nvm'* ]] || rc=1
			[[ "$unit" == *'nvm use --silent default; fi;'* && "$unit" == *'Environment="PATH='* ]] || rc=1
			if systemd_analyze_available; then
				systemd-analyze verify "$service_file" || rc=1
			fi
			line=$(grep '^ExecStart=' "$service_file")
			command="${line#ExecStart=/usr/bin/env bash -lc }"
			# Undo the shared helper's systemd transport, not shell evaluation.
			command="${command:1:${#command}-2}"
			command="${command//\\\"/\"}"
			command="${command//\\\\/\\}"
			command="${command//%%/%}"
			command="${command//\$\$/\$}"
			result=$(HOME="$home_dir" NVM_DIR="$home_dir/.nvm" bash -lc "$command")
			[[ "$result" == fixture-node ]] || rc=1
		done
		print_result "${generator} unit activates nvm after login with systemd-safe quoting" "$rc"
	done
	rm -rf "$tmpdir"
	return 0
}

test_scheduler_node_default_is_live() {
	local tmpdir="" command="" result="" version="" home_dir="" lead="" input="" rc=0
	tmpdir=$(mktemp -d)
	mkdir -p "${tmpdir}/home/.nvm/first" "${tmpdir}/home/.nvm/second"
	# Expand fixture variables only when the scheduled shell sources nvm.sh.
	# shellcheck disable=SC2016
	printf '%s\n' 'nvm() { PATH="$NVM_DIR/$(<"$NVM_DIR/alias"):$PATH"; export PATH; return 0; }' >"${tmpdir}/home/.nvm/nvm.sh"
	for version in first second; do
		printf '#!/bin/sh\nexit 0\n' >"${tmpdir}/home/.nvm/${version}/node"
		chmod +x "${tmpdir}/home/.nvm/${version}/node"
	done
	command=$(_scheduler_login_command 'command -v node')
	for version in first second; do
		printf '%s\n' "$version" >"${tmpdir}/home/.nvm/alias"
		result=$(HOME="${tmpdir}/home" NVM_DIR="" bash -c "$command")
		[[ "$result" == "${tmpdir}/home/.nvm/${version}/node" ]] || rc=1
	done
	# GH#43436: without nvm, the aidevops-owned dirs lead once in service order
	# and the rest of the post-profile PATH keeps its order. Covers a profile
	# that assigned PATH (Debian, NixOS), one that kept it and prepended a copy
	# (Ubuntu), scattered duplicates, and an already-restored PATH (idempotent).
	home_dir="${tmpdir}/home"
	lead="${home_dir}/.aidevops/agents/scripts:${home_dir}/.aidevops/bin:${home_dir}/.local/bin"
	# shellcheck disable=SC2016
	command=$(_scheduler_login_command 'printf "%s" "$PATH"')
	for input in "/usr/bin:/bin" "${home_dir}/.local/bin:${lead}:/usr/bin:/bin" \
		"/usr/bin:${home_dir}/.aidevops/bin:/bin:${home_dir}/.aidevops/bin" "${lead}:/usr/bin:/bin"; do
		result=$(HOME="$home_dir" NVM_DIR="${tmpdir}/missing" PATH="$input" "$BASH" -c "$command")
		[[ "$result" == "${lead}:/usr/bin:/bin" ]] || rc=1
	done
	# Empty entries survive even when an owned dir is their only neighbour, and
	# none is added when the input has none.
	result=$(HOME="$home_dir" NVM_DIR="${tmpdir}/missing" PATH="${home_dir}/.local/bin:" "$BASH" -c "$command")
	[[ "$result" == "${lead}:" ]] || rc=1
	result=$(HOME="$home_dir" NVM_DIR="${tmpdir}/missing" PATH="/usr/bin::${home_dir}/.local/bin" "$BASH" -c "$command")
	[[ "$result" == "${lead}:/usr/bin:" ]] || rc=1
	result=$(HOME="$home_dir" NVM_DIR="${tmpdir}/missing" PATH="${home_dir}/.local/bin" "$BASH" -c "$command")
	[[ "$result" == "$lead" ]] || rc=1
	rm -rf "$tmpdir"
	print_result "scheduler resolves changed nvm default at runtime and restores aidevops PATH dirs once" "$rc"
	return 0
}

# --- Main ---

main() {
	printf 'Running systemd unit generation tests...\n\n'
	test_scheduler_node_login_prologue
	test_standalone_node_login_prologue
	test_scheduler_node_default_is_live
	test_real_scheduler_units_verify
	test_standalone_templates_use_control_group
	test_autoupdate_unit_timeout_floor
	test_auto_update_idempotent_refresh
	test_rearm_only_restarts_elapsed_timer

	if systemd_analyze_available; then
		# Confirm the bug exists with quoted values (regression anchor)
		test_quoted_stdout_fails_verify

		# Confirm bare values work
		test_bare_stdout_passes_verify

		# Test each generator produces valid units
		test_scheduler_unit_passes_verify
		test_autoupdate_unit_passes_verify
		test_reposync_unit_passes_verify
		test_supervisor_pulse_unit_uses_control_group_kill
	fi

	# Test no literal quotes appear in generated output
	test_no_literal_quotes_in_scheduler_unit
	test_no_literal_quotes_in_autoupdate_unit
	test_no_literal_quotes_in_reposync_unit
	test_cleanup_helpers_use_transient_systemd_units
	test_cleanup_unit_names_unique_across_subshells
	test_cleanup_transient_failure_falls_back_once

	printf '\n%s/%s tests passed.\n' \
		"$((TESTS_RUN - TESTS_FAILED))" "$TESTS_RUN"

	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
