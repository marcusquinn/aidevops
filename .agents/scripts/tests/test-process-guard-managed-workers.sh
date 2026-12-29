#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)" || exit
HELPER="${REPO_ROOT}/.agents/scripts/process-guard-helper.sh"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/process-guard-managed.XXXXXX")"
export HOME="${TEST_ROOT}/home"
export AIDEVOPS_PROCESS_GUARD_PROC_ROOT="${TEST_ROOT}/proc"
mkdir -p "$HOME" "$AIDEVOPS_PROCESS_GUARD_PROC_ROOT"

cleanup() {
	rm -rf "$TEST_ROOT"
	return 0
}
trap cleanup EXIT

# shellcheck source=../process-guard-helper.sh
source "$HELPER"

TESTS_RUN=0
TESTS_FAILED=0
MOCK_PROCESS_LINE=""
MOCK_PROCESS_AGE=0
MOCK_KILL_LOG="${TEST_ROOT}/kill.log"
MOCK_PROBE_LOG="${TEST_ROOT}/probe.log"
MOCK_DEAD_PIDS_FILE="${TEST_ROOT}/dead-pids.log"
MOCK_REUSED_PIDS_FILE="${TEST_ROOT}/reused-pids.log"
MOCK_PLATFORM="Linux"
MOCK_EXECUTABLE_PATH=""
MOCK_COMMAND=""
MOCK_COMMANDS=""
MOCK_LAUNCHD_PID=""
MOCK_SERVICE_UID="$(id -u)"
MOCK_PTY_UID="$(id -u)"
MOCK_PTY_IMAGE=""
# Space-separated "pid:uid" overrides for ps -o uid= lookups (empty uid = unknown).
MOCK_UIDS=""
# Newline-separated "pid|lstart" overrides for ps -o lstart= lookups.
MOCK_LSTARTS=""
# Space-separated "pid:ppid" pairs for the lineage walk.
MOCK_PARENTS=""
MOCK_CHILDREN=""
MOCK_CHILD_STATUS=1
MOCK_V2_IDLE=1
MOCK_V2_RESTART_LOG="${TEST_ROOT}/v2-restart.log"
MOCK_DENIED_PIDS=""
MOCK_DENIED_SIGKILL_PIDS=""
MOCK_DENIED_PROBE_PIDS=""
MOCK_SILENT_FAIL_PROBE_PIDS=""
MOCK_STUBBORN_SIGTERM_PIDS=""
MOCK_UNSTOPPABLE_PIDS=""
MOCK_REUSE_ON_SIGTERM_PIDS=""
MOCK_REUSED_UIDS=""
MOCK_REUSED_LSTARTS=""
MOCK_REUSED_COMMANDS=""
MOCK_REUSED_STAT_LINE=""
MOCK_SYSTEMD_USER_PROPS=""
MOCK_SYSTEMD_USER_RC=1
DESKTOP_CLI="/Users/test/Library/Application Support/ai.opencode.desktop/cli/2.0.24/opencode-cli"

: >"$MOCK_DEAD_PIDS_FILE"
: >"$MOCK_REUSED_PIDS_FILE"
: >"$MOCK_PROBE_LOG"

_mock_word_in_list() {
	local needle="$1"
	local haystack="$2"
	case " ${haystack} " in
	*" ${needle} "*) return 0 ;;
	esac
	return 1
}

_mock_pid_is_dead() {
	local pid="$1"
	[[ -f "$MOCK_DEAD_PIDS_FILE" ]] && grep -Fxq -- "$pid" "$MOCK_DEAD_PIDS_FILE"
}

_mock_pid_is_reused() {
	local pid="$1"
	[[ -f "$MOCK_REUSED_PIDS_FILE" ]] && grep -Fxq -- "$pid" "$MOCK_REUSED_PIDS_FILE"
}

_mock_pid_in_process_line() {
	local pid="$1"
	local line="" lpid=""
	[[ -n "$MOCK_PROCESS_LINE" ]] || return 1
	while IFS= read -r line; do
		[[ -z "$line" ]] && continue
		read -r lpid _ <<<"$line"
		if [[ "$lpid" == "$pid" ]]; then
			return 0
		fi
	done <<<"$MOCK_PROCESS_LINE"
	return 1
}

_mock_cmd_from_process_line() {
	local pid="$1"
	local line="" lpid="" _ppid="" _tty="" _rss="" _etime="" lcmd=""
	[[ -n "$MOCK_PROCESS_LINE" ]] || return 1
	while IFS= read -r line; do
		[[ -z "$line" ]] && continue
		read -r lpid _ppid _tty _rss _etime lcmd <<<"$line"
		if [[ "$lpid" == "$pid" ]]; then
			printf '%s' "$lcmd"
			return 0
		fi
	done <<<"$MOCK_PROCESS_LINE"
	return 1
}

_reset_signal_mocks() {
	: >"$MOCK_KILL_LOG"
	: >"$MOCK_PROBE_LOG"
	: >"$MOCK_DEAD_PIDS_FILE"
	: >"$MOCK_REUSED_PIDS_FILE"
	MOCK_DENIED_PIDS=""
	MOCK_DENIED_SIGKILL_PIDS=""
	MOCK_DENIED_PROBE_PIDS=""
	MOCK_SILENT_FAIL_PROBE_PIDS=""
	MOCK_STUBBORN_SIGTERM_PIDS=""
	MOCK_UNSTOPPABLE_PIDS=""
	MOCK_REUSE_ON_SIGTERM_PIDS=""
	MOCK_REUSED_UIDS=""
	MOCK_REUSED_LSTARTS=""
	MOCK_REUSED_COMMANDS=""
	MOCK_REUSED_STAT_LINE=""
	MOCK_LSTARTS=""
	MOCK_SYSTEMD_USER_PROPS=""
	MOCK_SYSTEMD_USER_RC=1
	return 0
}

_get_user_systemd_service_properties() {
	local unit_name="$1"
	local current_uid="${2:-}"
	: "$unit_name" "$current_uid"
	if [[ "$MOCK_SYSTEMD_USER_RC" -ne 0 ]]; then
		return "$MOCK_SYSTEMD_USER_RC"
	fi
	printf '%s\n' "$MOCK_SYSTEMD_USER_PROPS"
	return 0
}

ps() {
	if [[ "${1:-}" == "-o" && "${2:-}" == "uid=" && "${3:-}" == "-p" && -n "${4:-}" ]]; then
		local pid="$4" pair=""
		if _mock_pid_is_dead "$pid"; then
			return 1
		fi
		if _mock_pid_is_reused "$pid" && [[ -n "$MOCK_REUSED_UIDS" ]]; then
			for pair in $MOCK_REUSED_UIDS; do
				if [[ "${pair%%:*}" == "$pid" ]]; then
					[[ -n "${pair#*:}" ]] || return 1
					printf '%s\n' "${pair#*:}"
					return 0
				fi
			done
		fi
		if [[ "$pid" == "5101" ]]; then
			[[ -n "$MOCK_SERVICE_UID" ]] || return 1
			printf '%s\n' "$MOCK_SERVICE_UID"
			return 0
		fi
		if [[ "$pid" == "5102" ]]; then
			[[ -n "$MOCK_PTY_UID" ]] || return 1
			printf '%s\n' "$MOCK_PTY_UID"
			return 0
		fi
		if [[ -n "$MOCK_UIDS" ]]; then
			for pair in $MOCK_UIDS; do
				if [[ "${pair%%:*}" == "$pid" ]]; then
					[[ -n "${pair#*:}" ]] || return 1
					printf '%s\n' "${pair#*:}"
					return 0
				fi
			done
		fi
		if _mock_pid_in_process_line "$pid"; then
			printf '%s\n' "$(id -u)"
			return 0
		fi
		command ps "$@"
		return $?
	fi
	if [[ "${1:-}" == "-o" && "${2:-}" == "lstart=" && "${3:-}" == "-p" && -n "${4:-}" ]]; then
		local pid="$4" entry=""
		if _mock_pid_is_dead "$pid"; then
			return 1
		fi
		if _mock_pid_is_reused "$pid" && [[ -n "$MOCK_REUSED_LSTARTS" ]]; then
			while IFS= read -r entry; do
				if [[ "${entry%%|*}" == "$pid" ]]; then
					printf '%s\n' "${entry#*|}"
					return 0
				fi
			done <<<"$MOCK_REUSED_LSTARTS"
		fi
		if [[ -n "$MOCK_LSTARTS" ]]; then
			while IFS= read -r entry; do
				if [[ "${entry%%|*}" == "$pid" ]]; then
					printf '%s\n' "${entry#*|}"
					return 0
				fi
			done <<<"$MOCK_LSTARTS"
		fi
		if _mock_pid_in_process_line "$pid" || [[ "$pid" == "5101" || "$pid" == "5102" ]] || [[ " ${MOCK_UIDS} " == *" ${pid}:"* ]]; then
			printf 'Sat Dec 26 21:00:00 2026\n'
			return 0
		fi
		command ps "$@"
		return $?
	fi
	command ps "$@"
	return $?
}

pgrep() {
	local option="${1:-}"
	if [[ "$option" == "-P" ]]; then
		printf '%s' "$MOCK_CHILDREN"
		return "$MOCK_CHILD_STATUS"
	fi
	command pgrep "$@"
	return $?
}

_process_guard_platform() {
	printf '%s' "$MOCK_PLATFORM"
	return 0
}

_get_process_executable_path() {
	local pid="$1"
	if [[ "$pid" == 5102 ]]; then
		printf '%s' "$MOCK_PTY_IMAGE"
		return 0
	fi
	printf '%s' "$MOCK_EXECUTABLE_PATH"
	return 0
}

_get_process_command() {
	local pid="$1"
	local entry=""
	if _mock_pid_is_dead "$pid"; then
		return 0
	fi
	if _mock_pid_is_reused "$pid" && [[ -n "$MOCK_REUSED_COMMANDS" ]]; then
		while IFS= read -r entry; do
			if [[ "${entry%%|*}" == "$pid" ]]; then
				printf '%s' "${entry#*|}"
				return 0
			fi
		done <<<"$MOCK_REUSED_COMMANDS"
	fi
	# Newline-separated "pid|command" entries override MOCK_COMMAND per PID.
	if [[ -n "$MOCK_COMMANDS" ]]; then
		while IFS= read -r entry; do
			if [[ "${entry%%|*}" == "$pid" ]]; then
				printf '%s' "${entry#*|}"
				return 0
			fi
		done <<<"$MOCK_COMMANDS"
		return 0
	fi
	if [[ -n "$MOCK_COMMAND" ]]; then
		printf '%s' "$MOCK_COMMAND"
		return 0
	fi
	_mock_cmd_from_process_line "$pid" || true
	return 0
}

_launchd_job_pid() {
	local label="$1"
	: "$label"
	printf '%s' "$MOCK_LAUNCHD_PID"
	return 0
}

_get_process_parent_pid() {
	local pid="$1"
	local pair=""
	for pair in $MOCK_PARENTS; do
		if [[ "${pair%%:*}" == "$pid" ]]; then
			printf '%s' "${pair#*:}"
			return 0
		fi
	done
	printf '%s' "1"
	return 0
}

reset_macos_mocks() {
	MOCK_PLATFORM="Darwin"
	MOCK_EXECUTABLE_PATH=""
	MOCK_COMMAND=""
	MOCK_LAUNCHD_PID=""
	MOCK_PARENTS=""
	return 0
}

_list_ai_processes() {
	printf '%s\n' "$MOCK_PROCESS_LINE"
	return 0
}

_get_process_age() {
	local pid="$1"
	: "$pid"
	printf '%s' "$MOCK_PROCESS_AGE"
	return 0
}

_get_process_cwd() {
	local pid="$1"
	: "$pid"
	printf '%s' "${TEST_ROOT}/worktree"
	return 0
}

kill() {
	local sig="" pid=""
	if [[ "${1:-}" == -* ]]; then
		sig="$1"
		pid="${2:-}"
	else
		pid="${1:-}"
	fi
	if [[ "$sig" == "-0" ]]; then
		printf '%s\n' "$*" >>"$MOCK_PROBE_LOG"
		if _mock_word_in_list "$pid" "$MOCK_DENIED_PIDS" || _mock_word_in_list "$pid" "$MOCK_DENIED_PROBE_PIDS"; then
			printf 'kill: (%s) - Operation not permitted\n' "$pid" >&2
			return 1
		fi
		if _mock_word_in_list "$pid" "$MOCK_SILENT_FAIL_PROBE_PIDS"; then
			return 1
		fi
		if _mock_pid_is_dead "$pid"; then
			printf 'kill: (%s) - No such process\n' "$pid" >&2
			return 1
		fi
		return 0
	fi
	printf '%s\n' "$*" >>"$MOCK_KILL_LOG"
	if _mock_word_in_list "$pid" "$MOCK_DENIED_PIDS"; then
		printf 'kill: (%s) - Operation not permitted\n' "$pid" >&2
		return 1
	fi
	if [[ "$sig" == "-9" ]] && _mock_word_in_list "$pid" "$MOCK_DENIED_SIGKILL_PIDS"; then
		printf 'kill: (%s) - Operation not permitted\n' "$pid" >&2
		return 1
	fi
	if _mock_pid_is_dead "$pid"; then
		printf 'kill: (%s) - No such process\n' "$pid" >&2
		return 1
	fi
	if [[ -z "$sig" ]] && _mock_word_in_list "$pid" "$MOCK_REUSE_ON_SIGTERM_PIDS"; then
		printf '%s\n' "$pid" >>"$MOCK_REUSED_PIDS_FILE"
		if [[ -n "$MOCK_REUSED_STAT_LINE" && -d "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/${pid}" ]]; then
			printf '%s\n' "$MOCK_REUSED_STAT_LINE" >"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/${pid}/stat"
		fi
		return 0
	fi
	if [[ -z "$sig" ]] && _mock_word_in_list "$pid" "$MOCK_STUBBORN_SIGTERM_PIDS"; then
		return 0
	fi
	if _mock_word_in_list "$pid" "$MOCK_UNSTOPPABLE_PIDS"; then
		return 0
	fi
	printf '%s\n' "$pid" >>"$MOCK_DEAD_PIDS_FILE"
	return 0
}

sleep() {
	local seconds="$1"
	: "$seconds"
	return 0
}

assert_eq() {
	local test_name="$1"
	local expected="$2"
	local actual="$3"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$actual" == "$expected" ]]; then
		printf 'PASS %s\n' "$test_name"
		return 0
	fi
	printf 'FAIL %s\n     expected=%s actual=%s\n' "$test_name" "$expected" "$actual"
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

write_cgroup() {
	local pid="$1"
	local cgroup_path="$2"
	mkdir -p "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/${pid}"
	printf '0::%s\n' "$cgroup_path" >"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/${pid}/cgroup"
	return 0
}

write_hybrid_cgroup() {
	local pid="$1"
	local cgroup_path="$2"
	mkdir -p "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/${pid}"
	printf '13:pids:/user.slice/user-1000.slice/user@1000.service\n1:name=systemd:%s\n0::%s\n' \
		"$cgroup_path" "$cgroup_path" >"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/${pid}/cgroup"
	return 0
}

test_managed_worker_runtime_is_delegated() {
	write_cgroup 4101 '/user.slice/user-1000.slice/user@1000.service/app.slice/aidevops-worker-27693-4001-17.service'
	local actual
	actual=$(_classify_runtime_limit 4101 2064 600)
	assert_eq "managed worker older than generic limit is delegated" "MANAGED" "$actual"
	return 0
}

test_managed_worker_descendant_is_delegated() {
	write_cgroup 4102 '/user.slice/user-1000.slice/user@1000.service/app.slice/aidevops-worker-27693-4001-17.service/runtime.scope'
	local actual
	actual=$(_classify_runtime_limit 4102 966 600)
	assert_eq "managed worker descendant inherits service protection" "MANAGED" "$actual"
	return 0
}

test_managed_observer_runtime_is_delegated() {
	write_cgroup 4103 '/user.slice/user-1000.slice/user@1000.service/app.slice/aidevops-worker-observer-27693-4001-18.service'
	local actual
	actual=$(_classify_runtime_limit 4103 1200 600)
	assert_eq "managed worker observer is delegated" "MANAGED" "$actual"
	return 0
}

test_suffixed_managed_worker_runtime_is_delegated() {
	local gen='0123456789abcdef0123456789abcdef'
	local base='/user.slice/user-1000.slice/user@1000.service/app.slice'
	local actual
	write_cgroup 4105 "${base}/aidevops-worker-27693-4001-17-${gen}.service"
	actual=$(_classify_runtime_limit 4105 7201 7200)
	assert_eq "suffixed managed worker is delegated" "MANAGED" "$actual"
	write_cgroup 4106 "${base}/aidevops-worker-27693-4001-17-${gen}.service/runtime.scope"
	actual=$(_classify_runtime_limit 4106 7201 7200)
	assert_eq "suffixed managed worker child scope is delegated" "MANAGED" "$actual"
	return 0
}

test_opencode_web_service_runtime_is_delegated() {
	write_hybrid_cgroup 4104 '/user.slice/user-1000.slice/user@1000.service/app.slice/opencode-web.service'
	local actual
	actual=$(_classify_runtime_limit 4104 7210 7200)
	assert_eq "OpenCode web server older than generic limit is delegated" "MANAGED" "$actual"
	return 0
}

test_opencode_web_service_descendant_is_delegated() {
	write_cgroup 4105 '/user.slice/user-1000.slice/user@1000.service/app.slice/opencode-web.service/browser.scope'
	local actual
	actual=$(_classify_runtime_limit 4105 9000 7200)
	assert_eq "OpenCode web-service descendant inherits protection" "MANAGED" "$actual"
	return 0
}

test_opencode_web_template_service_is_delegated() {
	write_cgroup 4106 '/user.slice/user-1000.slice/user@1000.service/app.slice/opencode-web@4096.service'
	local actual
	actual=$(_classify_runtime_limit 4106 9000 7200)
	assert_eq "OpenCode web template service inherits protection" "MANAGED" "$actual"
	return 0
}

test_opencode_web_watchdog_service_is_delegated() {
	write_hybrid_cgroup 4107 '/user.slice/user-1000.slice/user@1000.service/app.slice/opencode-web-watchdog.service'
	local actual
	actual=$(_classify_runtime_limit 4107 7210 7200)
	assert_eq "OpenCode web watchdog older than generic limit is delegated" "MANAGED" "$actual"
	return 0
}

test_unmanaged_lookalike_remains_over_limit() {
	write_cgroup 4201 '/user.slice/user-1000.slice/session-2.scope'
	local actual
	actual=$(_classify_runtime_limit 4201 966 600)
	assert_eq "unmanaged process remains eligible" "OVER" "$actual"
	return 0
}

test_command_string_is_not_lineage_evidence() {
	write_cgroup 4202 '/user.slice/user-1000.slice/aidevops-worker-not-a-real-unit.scope'
	local actual
	actual=$(_classify_runtime_limit 4202 966 600)
	assert_eq "worker-like cgroup text without valid service identity is rejected" "OVER" "$actual"
	return 0
}

test_opencode_web_scope_lookalike_remains_over_limit() {
	write_cgroup 4203 '/user.slice/user-1000.slice/opencode-web.scope'
	local actual
	actual=$(_classify_runtime_limit 4203 7210 7200)
	assert_eq "OpenCode-like scope without service identity is rejected" "OVER" "$actual"
	return 0
}

test_unavailable_cgroup_keeps_existing_behavior() {
	local actual
	actual=$(_classify_runtime_limit 4301 966 600)
	assert_eq "missing cgroup evidence fails closed to generic guard" "OVER" "$actual"
	return 0
}

test_fresh_managed_worker_is_not_misreported() {
	write_cgroup 4401 '/user.slice/user-1000.slice/user@1000.service/app.slice/aidevops-worker-27693-4001-19.service'
	local actual
	actual=$(_classify_runtime_limit 4401 300 600)
	assert_eq "fresh worker remains under limit" "OK" "$actual"
	return 0
}

test_kill_runaways_skips_managed_worker() {
	write_cgroup 4501 '/user.slice/user-1000.slice/user@1000.service/app.slice/aidevops-worker-27693-4001-20.service'
	MOCK_PROCESS_LINE='4501 1 ? 1024 16:06 bash /usr/bin/bash worker-wrapper opencode run'
	MOCK_PROCESS_AGE=966
	CHILD_RUNTIME_LIMIT=600
	: >"$MOCK_KILL_LOG"
	local output
	output=$(cmd_kill_runaways)
	assert_eq "kill path skips old managed worker" "No runaway processes found" "$output"
	assert_eq "managed worker receives no signal" "" "$(<"$MOCK_KILL_LOG")"
	return 0
}

test_kill_runaways_skips_opencode_web_service() {
	write_hybrid_cgroup 4504 '/user.slice/user-1000.slice/user@1000.service/app.slice/opencode-web.service'
	MOCK_PROCESS_LINE='4504 1 ? 2860032 2:00:10 /home/test/.opencode/bin/opencode serve --port 4096'
	MOCK_PROCESS_AGE=7210
	CHILD_RUNTIME_LIMIT=7200
	CHILD_RSS_LIMIT_KB=4194304
	: >"$MOCK_KILL_LOG"
	local output
	output=$(cmd_kill_runaways)
	assert_eq "kill path skips long-running OpenCode web service" "No runaway processes found" "$output"
	assert_eq "OpenCode web service receives no signal" "" "$(<"$MOCK_KILL_LOG")"
	return 0
}

test_kill_runaways_skips_opencode_web_watchdog() {
	write_hybrid_cgroup 4505 '/user.slice/user-1000.slice/user@1000.service/app.slice/opencode-web-watchdog.service'
	MOCK_PROCESS_LINE='4505 1 ? 3072 2:00:10 bash /home/test/.local/bin/opencode-web-watchdog.sh'
	MOCK_PROCESS_AGE=7210
	CHILD_RUNTIME_LIMIT=7200
	CHILD_RSS_LIMIT_KB=4194304
	: >"$MOCK_KILL_LOG"
	local output
	output=$(cmd_kill_runaways)
	assert_eq "kill path skips long-running OpenCode web watchdog" "No runaway processes found" "$output"
	assert_eq "OpenCode web watchdog receives no signal" "" "$(<"$MOCK_KILL_LOG")"
	return 0
}

test_kill_runaways_keeps_unmanaged_cleanup() {
	write_cgroup 4502 '/user.slice/user-1000.slice/session-2.scope'
	MOCK_PROCESS_LINE='4502 1 ? 1024 16:06 bash /usr/bin/bash stale-wrapper opencode run'
	MOCK_PROCESS_AGE=966
	CHILD_RUNTIME_LIMIT=600
	: >"$MOCK_KILL_LOG"
	local output
	output=$(cmd_kill_runaways)
	if [[ "$output" == *"Killing PID 4502"* && "$(<"$MOCK_KILL_LOG")" == *"4502"* ]]; then
		assert_eq "unmanaged orphan remains kill-eligible" "eligible" "eligible"
	else
		assert_eq "unmanaged orphan remains kill-eligible" "kill signal for 4502" "$output / $(<"$MOCK_KILL_LOG")"
	fi
	return 0
}

test_status_matches_kill_exemption() {
	write_cgroup 4503 '/user.slice/user-1000.slice/user@1000.service/app.slice/aidevops-worker-27693-4001-21.service'
	MOCK_PROCESS_LINE='4503 1 ? 1024 16:06 bash /usr/bin/bash worker-wrapper opencode run'
	MOCK_PROCESS_AGE=966
	CHILD_RUNTIME_LIMIT=600
	local output
	output=$(cmd_status)
	if [[ "$output" == *'"violations":0'* ]]; then
		assert_eq "status excludes managed runtime from violations" "0" "0"
	else
		assert_eq "status excludes managed runtime from violations" '"violations":0' "$output"
	fi
	return 0
}

test_linux_opencode_server_unit_is_delegated() {
	MOCK_PLATFORM="Linux"
	write_cgroup 4601 '/user.slice/user-1000.slice/user@1000.service/app.slice/aidevops-opencode-server.service'
	local actual
	actual=$(_classify_runtime_limit 4601 7210 7200)
	assert_eq "Linux aidevops OpenCode server unit is delegated" "MANAGED" "$actual"
	return 0
}

test_macos_opencode_server_lineage_is_delegated() {
	reset_macos_mocks
	MOCK_LAUNCHD_PID=4700
	MOCK_PARENTS="4702:4701 4701:4700 4700:1"
	assert_eq "macOS launchd OpenCode server job is delegated" "MANAGED" "$(_classify_runtime_limit 4700 7210 7200)"
	assert_eq "macOS launchd OpenCode server descendant is delegated" "MANAGED" "$(_classify_runtime_limit 4702 7210 7200)"
	assert_eq "macOS launchd owner label" "opencode-server-service" "$(_runtime_management_owner 4702)"
	return 0
}

test_macos_unrelated_or_missing_server_job_stays_over() {
	reset_macos_mocks
	MOCK_LAUNCHD_PID=4700
	MOCK_PARENTS="4710:1"
	assert_eq "macOS process outside server lineage stays eligible" "OVER" "$(_classify_runtime_limit 4710 7210 7200)"
	MOCK_LAUNCHD_PID=""
	MOCK_PARENTS="4702:4701 4701:4700"
	assert_eq "macOS lineage without running server job stays eligible" "OVER" "$(_classify_runtime_limit 4702 7210 7200)"
	return 0
}

test_macos_chat_agent_age_not_rss() {
	reset_macos_mocks
	local mock_role=server mock_owner=4712 mock_profile=team-ai
	launchctl() {
		local action="$1" target="${2:-}" label="sh.aidevops.chat-agent-team-ai-${mock_role}"
		case "$action" in
		list) printf '4712\t0\t%s\n' "$label" ;;
		print)
			[[ "$target" == "gui/$(id -u)/$label" ]] || return 1
			printf '\targuments = {\n\t\t/bin/bash\n\t\t%s\n\t\trun-%s\n\t\t%s\n\t}\n\tpid = %s\n' \
				"$HOME/.aidevops/agents/scripts/chat-agent-helper.sh" "$mock_role" "$mock_profile" "$mock_owner"
			;;
		*) return 1 ;;
		esac
		return 0
	}
	MOCK_PROCESS_LINE='4712 1 ?? 693248 02:00:29 opencode2 serve --hostname 127.0.0.1 --port 8123'
	MOCK_PROCESS_AGE=7229
	CHILD_RUNTIME_LIMIT=7200
	CHILD_RSS_LIMIT_KB=8388608
	: >"$MOCK_KILL_LOG"
	assert_eq "chat server at two hours" "chat-agent-service" "$(_runtime_management_owner 4712)"
	assert_eq "skip chat server age" "No runaway processes found" "$(cmd_kill_runaways)"
	assert_eq "no age signal to chat server" "" "$(<"$MOCK_KILL_LOG")"
	CHILD_RSS_LIMIT_KB=524288
	cmd_kill_runaways >/dev/null
	assert_eq "chat service RSS still enforced" "4712" "$(grep -o '4712' "$MOCK_KILL_LOG" | sort -u)"
	: >"$MOCK_DEAD_PIDS_FILE"
	: >"$MOCK_KILL_LOG"
	mock_role=bridge
	assert_eq "bridge job is managed" "MANAGED" "$(_classify_runtime_limit 4712 7229 7200)"
	assert_eq "identical argv outside job" "OVER" "$(_classify_runtime_limit 4713 7229 7200)"
	mock_profile=other
	assert_eq "mismatched launch profile" "OVER" "$(_classify_runtime_limit 4712 7229 7200)"
	mock_profile=team-ai
	mock_owner=4714
	assert_eq "replaced PID is not delegated" "OVER" "$(_classify_runtime_limit 4712 7229 7200)"
	unset -f launchctl
	MOCK_PLATFORM="Linux"
	return 0
}

test_macos_desktop_bundle_processes_are_delegated() {
	reset_macos_mocks
	local bundle="/Applications/OpenCode.app/Contents"
	MOCK_EXECUTABLE_PATH="${bundle}/Frameworks/OpenCode Helper (GPU).app/Contents/MacOS/OpenCode Helper (GPU)"
	assert_eq "desktop Electron helper is delegated" "MANAGED" "$(_classify_runtime_limit 4801 7231 7200)"
	MOCK_EXECUTABLE_PATH="${bundle}/Frameworks/Squirrel.framework/Resources/ShipIt"
	assert_eq "desktop Squirrel ShipIt is delegated" "MANAGED" "$(_classify_runtime_limit 4802 7231 7200)"
	assert_eq "desktop owner label" "opencode-desktop-app" "$(_runtime_management_owner 4802)"
	return 0
}

test_macos_desktop_cli_only_serve_is_delegated() {
	reset_macos_mocks
	MOCK_EXECUTABLE_PATH="$DESKTOP_CLI"
	MOCK_COMMAND="${DESKTOP_CLI} serve --service"
	assert_eq "desktop bundled server is delegated" "MANAGED" "$(_classify_runtime_limit 4803 7231 7200)"
	MOCK_COMMAND="${DESKTOP_CLI} run --model x serve"
	assert_eq "desktop bundled CLI run stays eligible" "OVER" "$(_classify_runtime_limit 4804 7231 7200)"
	MOCK_COMMAND="opencode-cli serve --service"
	assert_eq "relative argv0 bundled server is delegated" "MANAGED" "$(_classify_runtime_limit 4805 7231 7200)"
	MOCK_COMMAND="renamed-argv serve --service"
	assert_eq "unparseable argv fails closed" "OVER" "$(_classify_runtime_limit 4808 7231 7200)"
	return 0
}

test_desktop_argv_text_is_not_ownership_evidence() {
	reset_macos_mocks
	MOCK_EXECUTABLE_PATH="/bin/sleep"
	MOCK_COMMAND="/fake/OpenCode.app/Contents/MacOS/OpenCode --user-data-dir=ai.opencode.desktop"
	assert_eq "spoofed desktop argv stays eligible" "OVER" "$(_classify_runtime_limit 4806 7231 7200)"
	MOCK_PLATFORM="Linux"
	MOCK_EXECUTABLE_PATH="/opt/OpenCode.app/Contents/MacOS/OpenCode"
	assert_eq "desktop path classification is macOS-only" "OVER" "$(_classify_runtime_limit 4807 7231 7200)"
	return 0
}

test_kill_runaways_desktop_runtime_skipped_rss_enforced() {
	reset_macos_mocks
	MOCK_EXECUTABLE_PATH="/Applications/OpenCode.app/Contents/Frameworks/OpenCode Helper (Renderer).app/Contents/MacOS/OpenCode Helper (Renderer)"
	MOCK_PROCESS_LINE='4901 4900 ?? 693248 02:00:31 /Applications/OpenCode.app/Contents/Frameworks/OpenCode Helper (Renderer).app/Contents/MacOS/OpenCode Helper (Renderer) --user-data-dir=/Users/test/Library/Application Support/ai.opencode.desktop'
	MOCK_PROCESS_AGE=7231
	CHILD_RUNTIME_LIMIT=7200
	CHILD_RSS_LIMIT_KB=8388608
	: >"$MOCK_KILL_LOG"
	assert_eq "kill path skips old desktop helper" "No runaway processes found" "$(cmd_kill_runaways)"
	assert_eq "desktop helper receives no signal" "" "$(<"$MOCK_KILL_LOG")"
	CHILD_RSS_LIMIT_KB=524288
	: >"$MOCK_KILL_LOG"
	local output
	output=$(cmd_kill_runaways)
	if [[ "$output" == *"Killing PID 4901"* && "$(<"$MOCK_KILL_LOG")" == *"4901"* ]]; then
		assert_eq "desktop helper over RSS limit remains kill-eligible" "eligible" "eligible"
	else
		assert_eq "desktop helper over RSS limit remains kill-eligible" "kill signal for 4901" "$output / $(<"$MOCK_KILL_LOG")"
	fi
	MOCK_PLATFORM="Linux"
	return 0
}

test_bounded_operation_supervisor_runtime_and_rss() {
	reset_macos_mocks
	local platform=""
	local output=""
	local script="${TEST_ROOT}/plugins/opencode-aidevops/bounded-operation-supervisor.mjs"
	for platform in Linux Darwin; do
		MOCK_PLATFORM="$platform"
		: >"$MOCK_KILL_LOG"
		: >"$MOCK_DEAD_PIDS_FILE"
		MOCK_COMMAND="node $script"
		assert_eq "$platform supervisor runtime is delegated" "MANAGED" "$(_classify_runtime_limit 4951 7300 7200)"
		assert_eq "$platform supervisor owner label" "bounded-operation-supervisor" "$(_runtime_management_owner 4951)"
		MOCK_COMMAND="/opt/homebrew/bin/node $script"
		assert_eq "$platform absolute Node path is delegated" "MANAGED" "$(_classify_runtime_limit 4951 7300 7200)"
		MOCK_PROCESS_LINE="4951 4950 ? 1024 02:01:40 $MOCK_COMMAND"
		MOCK_PROCESS_AGE=7300
		CHILD_RUNTIME_LIMIT=7200
		CHILD_RSS_LIMIT_KB=8388608
		: >"$MOCK_KILL_LOG"
		assert_eq "$platform kill path skips old supervisor" "No runaway processes found" "$(cmd_kill_runaways)"
		assert_eq "$platform supervisor receives no runtime signal" "" "$(<"$MOCK_KILL_LOG")"
		output=$(cmd_scan)
		assert_eq "$platform scan delegates supervisor runtime" "yes" "$(if [[ "$output" == *MANAGED* && "$output" == *bounded-operation-supervisor* ]]; then printf yes; fi)"
		CHILD_RSS_LIMIT_KB=512
		output=$(cmd_kill_runaways)
		assert_eq "$platform supervisor remains RSS kill-eligible" "yes" "$(if [[ "$output" == *"Killing PID 4951"* && "$(<"$MOCK_KILL_LOG")" == *4951* ]]; then printf yes; fi)"
	done
	for MOCK_COMMAND in "node ${TEST_ROOT}/job.mjs" "bash $script" "node -e $script" "node ${TEST_ROOT}/job.mjs $script" "node $script --extra" "node ${script}.bak" "node ${TEST_ROOT}/bounded-operation-supervisor.mjs"; do
		assert_eq "lookalike stays runtime-governed: $MOCK_COMMAND" "OVER" "$(_classify_runtime_limit 4951 7300 7200)"
	done
	MOCK_COMMAND=""
	MOCK_PLATFORM="Linux"
	return 0
}

test_buzz_acp_runtime_delegated_rss_enforced() {
	reset_macos_mocks
	local agents="${HOME}/.aidevops/agents/scripts"
	local worktree="${TEST_ROOT}/worktrees/repo-buzz"
	local proxy="node ${agents}/team-interface-acp-cwd-proxy.mjs --cwd ${worktree} --no-publish -- ${agents}/opencode-launcher-helper.sh remote-interactive --overlay ${TEST_ROOT}/o.json --dir ${worktree} --session-id host-agent-plugin"
	local v2_outer_proxy="node ${agents}/team-interface-acp-cwd-proxy.mjs --cwd ${worktree} --agents-link ${HOME}/.aidevops/agents --no-publish -- ${agents}/opencode-launcher-helper.sh remote-interactive --overlay ${TEST_ROOT}/o.json --dir ${worktree} --session-id host-agent-plugin"
	local v2_inner_proxy="node ${agents}/team-interface-acp-cwd-proxy.mjs --cwd ${worktree} --no-publish -- ${HOME}/.local/bin/opencode2 acp"
	local acp="/opt/homebrew/bin/opencode acp --cwd ${worktree}"
	local output=""
	MOCK_COMMANDS="5001|${proxy}
5002|${acp}
5003|node /usr/lib/node_modules/opencode-ai/bin/opencode acp --cwd /w
5004|/usr/lib/node_modules/opencode-ai/bin/.opencode acp --cwd /w
5005|${v2_outer_proxy}
5006|${v2_inner_proxy}
5007|${HOME}/.local/bin/opencode2 acp
5008|${HOME}/.aidevops/runtimes/opencode-v2/runtime/node_modules/@opencode/cli/bin/opencode-cli acp
5010|node ${TEST_ROOT}/job.mjs ${agents}/team-interface-acp-cwd-proxy.mjs --cwd /w --no-publish -- ${agents}/opencode-launcher-helper.sh remote-interactive
5011|node ${agents}/team-interface-acp-cwd-proxy.mjs --cwd /w -- ${agents}/opencode-launcher-helper.sh remote-interactive
5012|${acp}
5013|/opt/homebrew/bin/opencode run --cwd /w
5014|${HOME}/.local/bin/opencode2 acp
5020|bash ${agents}/opencode-launcher-helper.sh remote-interactive
5021|${acp}"
	MOCK_PARENTS="5002:5001 5003:5001 5004:5003 5006:5005 5007:5006 5008:5007 5012:4999 5013:5001 5014:4999 5021:5020"
	assert_eq "Buzz ACP proxy is delegated" "MANAGED" "$(_classify_runtime_limit 5001 7259 7200)"
	assert_eq "Buzz ACP owner label" "buzz-acp-plugin" "$(_runtime_management_owner 5001)"
	assert_eq "opencode acp child of the proxy is delegated" "MANAGED" "$(_classify_runtime_limit 5002 7259 7200)"
	assert_eq "npm opencode acp wrapper is delegated" "MANAGED" "$(_classify_runtime_limit 5003 7259 7200)"
	assert_eq "npm opencode acp binary under wrapper is delegated" "MANAGED" "$(_classify_runtime_limit 5004 7259 7200)"
	assert_eq "Buzz V2 outer proxy with --agents-link is delegated" "MANAGED" "$(_classify_runtime_limit 5005 7259 7200)"
	assert_eq "Buzz V2 inner opencode2 acp proxy is delegated" "MANAGED" "$(_classify_runtime_limit 5006 7259 7200)"
	assert_eq "opencode2 acp child of V2 proxy is delegated" "MANAGED" "$(_classify_runtime_limit 5007 7259 7200)"
	assert_eq "opencode-cli acp grandchild of V2 proxy is delegated" "MANAGED" "$(_classify_runtime_limit 5008 7259 7200)"
	assert_eq "Node mentioning the proxy in arguments stays eligible" "OVER" "$(_classify_runtime_limit 5010 7259 7200)"
	assert_eq "proxy without --no-publish stays eligible" "OVER" "$(_classify_runtime_limit 5011 7259 7200)"
	assert_eq "opencode acp without a proxy parent stays eligible" "OVER" "$(_classify_runtime_limit 5012 7259 7200)"
	assert_eq "non-acp opencode under the proxy stays eligible" "OVER" "$(_classify_runtime_limit 5013 7259 7200)"
	assert_eq "opencode2 acp without a proxy parent stays eligible" "OVER" "$(_classify_runtime_limit 5014 7259 7200)"
	assert_eq "opencode acp under a non-proxy launcher stays eligible" "OVER" "$(_classify_runtime_limit 5021 7259 7200)"
	MOCK_PROCESS_LINE="5001 4990 ?? 32768 02:00:59 ${proxy}"
	MOCK_PROCESS_AGE=7259
	CHILD_RUNTIME_LIMIT=7200
	CHILD_RSS_LIMIT_KB=8388608
	: >"$MOCK_KILL_LOG"
	assert_eq "kill path skips old Buzz ACP proxy" "No runaway processes found" "$(cmd_kill_runaways)"
	assert_eq "Buzz ACP proxy receives no runtime signal" "" "$(<"$MOCK_KILL_LOG")"
	CHILD_RSS_LIMIT_KB=512
	output=$(cmd_kill_runaways)
	assert_eq "Buzz ACP proxy remains RSS kill-eligible" "yes" "$(if [[ "$output" == *"Killing PID 5001"* && "$(<"$MOCK_KILL_LOG")" == *5001* ]]; then printf yes; fi)"
	MOCK_COMMANDS=""
	MOCK_PLATFORM="Linux"
	return 0
}

test_stale_bounded_operation_supervisor_reaping() {
	reset_macos_mocks
	local script="${TEST_ROOT}/old-bundle/agents/plugins/opencode-aidevops/bounded-operation-supervisor.mjs"
	local output="" platform=""
	MOCK_COMMAND="node $script"
	MOCK_PROCESS_LINE="4952 1 ? 1024 2-00:00:00 $MOCK_COMMAND"
	MOCK_PROCESS_AGE=172800
	CHILD_RUNTIME_LIMIT=7200
	CHILD_RSS_LIMIT_KB=8388608
	MOCK_CHILDREN=""
	MOCK_CHILD_STATUS=1
	for platform in Linux Darwin; do
		MOCK_PLATFORM="$platform"
		: >"$MOCK_KILL_LOG"
		: >"$MOCK_DEAD_PIDS_FILE"
		assert_eq "$platform stale missing supervisor exceeds runtime" "OVER" "$(_classify_runtime_limit 4952 172800 7200)"
		assert_eq "$platform stale supervisor has no lifecycle owner" "" "$(_runtime_management_owner 4952)"
		output=$(cmd_scan)
		assert_eq "$platform scan identifies stale supervisor violation" "yes" "$(if [[ "$output" == *OVER* ]]; then printf yes; fi)"
		assert_eq "$platform scan never signals" "" "$(<"$MOCK_KILL_LOG")"
		output=$(cmd_kill_runaways)
		assert_eq "$platform stale orphan gets only direct SIGKILL" "-9 4952" "$(<"$MOCK_KILL_LOG")"
		assert_eq "$platform reap is explained" "yes" "$(if [[ "$output" == *"stale orphan bounded-operation supervisor"* ]]; then printf yes; fi)"
		MOCK_PARENTS="4952:4950"
		: >"$MOCK_KILL_LOG"
		assert_eq "$platform live parent protects even exhausted supervisor" "No runaway processes found" "$(cmd_kill_runaways)"
		assert_eq "$platform live parent receives no signal" "" "$(<"$MOCK_KILL_LOG")"
		MOCK_PARENTS=""
	done
	: >"$MOCK_DEAD_PIDS_FILE"
	MOCK_PLATFORM="Linux"
	MOCK_PROCESS_AGE=86700
	assert_eq "budget plus maximum grace boundary is protected" "No runaway processes found" "$(cmd_kill_runaways)"
	MOCK_PROCESS_AGE=86400
	assert_eq "maximum budget boundary is protected" "MANAGED" "$(_classify_runtime_limit 4952 86400 7200)"
	MOCK_PROCESS_AGE=86701
	MOCK_CHILDREN=4953
	MOCK_CHILD_STATUS=0
	assert_eq "supervisor with children remains protected" "No runaway processes found" "$(cmd_kill_runaways)"
	MOCK_CHILDREN=""
	MOCK_CHILD_STATUS=2
	assert_eq "failed child inspection remains protected" "No runaway processes found" "$(cmd_kill_runaways)"
	MOCK_CHILD_STATUS=1
	mkdir -p "${script%/*}" "${TEST_ROOT}/old-bundle/agents" "${HOME}/.aidevops/agents"
	: >"$script"
	printf '3.39.289\n' >"${HOME}/.aidevops/agents/VERSION"
	printf '3.39.277\n' >"${TEST_ROOT}/old-bundle/agents/VERSION"
	assert_eq "existing older bundle is reapable" "OVER" "$(_classify_runtime_limit 4952 86701 7200)"
	printf '3.39.289\n' >"${TEST_ROOT}/old-bundle/agents/VERSION"
	assert_eq "current bundle remains protected" "No runaway processes found" "$(cmd_kill_runaways)"
	printf '3.40.0\n' >"${TEST_ROOT}/old-bundle/agents/VERSION"
	assert_eq "newer bundle remains protected" "MANAGED" "$(_classify_runtime_limit 4952 86701 7200)"
	printf 'unknown\n' >"${TEST_ROOT}/old-bundle/agents/VERSION"
	assert_eq "invalid version is not stale evidence" "MANAGED" "$(_classify_runtime_limit 4952 86701 7200)"
	assert_eq "protected supervisors received no signals" "" "$(<"$MOCK_KILL_LOG")"
	MOCK_COMMAND=""
	return 0
}

test_command_basename_handles_spaced_paths() {
	local spaced_dir="${TEST_ROOT}/Library/Application Support/ai.opencode.desktop/cli/2.0.24"
	mkdir -p "$spaced_dir"
	: >"${spaced_dir}/opencode-cli"
	assert_eq "basename keeps spaced executable path" "opencode-cli" \
		"$(_command_basename "${spaced_dir}/opencode-cli serve --service")"
	assert_eq "basename of plain command" "shellcheck" "$(_command_basename "/usr/bin/shellcheck --shell=bash x.sh")"
	assert_eq "basename of relative command" "bash" "$(_command_basename "bash /usr/bin/bash worker-wrapper")"
	return 0
}

test_v2_pty_daemon() {
	local platform="$1" binary="$2" v2_root="$3"
	local image="${v2_root}/cache/opencode/bin/opencode-pty/0.6.1-b1d093db7b4673a3/opencode-pty"
	local daemon="$image daemon --runtime-dir $v2_root/state/opencode/pty --name 00000000-0000-4000-8000-000000000001"
	local service="5101|$binary serve --service" output=""
	MOCK_PTY_IMAGE="$image"
	mkdir -p "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5102"
	ln -sf "$image" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5102/exe"
	MOCK_COMMANDS="$service"$'\n'"5102|$daemon"
	MOCK_PROCESS_LINE="5102 5101 ? 1024 2:00:01 $daemon"
	: >"$MOCK_KILL_LOG"
	output=$(cmd_scan)
	assert_eq "$platform PTY owner in scan" yes "$(if [[ "$output" == *'runtime delegated to opencode-v2-pty'* ]]; then printf yes; fi)"
	assert_eq "$platform PTY status" 0 "$(cmd_status | jq -r '.violations')"
	assert_eq "$platform PTY survives age limit" "No runaway processes found" "$(cmd_kill_runaways)"
	assert_eq "$platform no PTY signal" "" "$(<"$MOCK_KILL_LOG")"
	MOCK_PROCESS_LINE="5102 5101 ? 3000000 2:00:01 $daemon"
	: >"$MOCK_DEAD_PIDS_FILE"
	output=$(cmd_kill_runaways)
	assert_eq "$platform PTY RSS enforced" yes "$(if [[ "$output" == *'RSS '* && -s "$MOCK_KILL_LOG" ]]; then printf yes; fi)"
	: >"$MOCK_DEAD_PIDS_FILE"
	MOCK_PARENTS="5102:1"
	assert_eq "$platform orphan PTY" OVER "$(_classify_runtime_limit 5102 7220 7200)"
	MOCK_PARENTS="5102:5101"
	MOCK_PTY_UID="other"
	assert_eq "$platform foreign PTY" OVER "$(_classify_runtime_limit 5102 7220 7200)"
	MOCK_PTY_UID="$(id -u)"
	MOCK_COMMANDS="$service"$'\n'"5102|$daemon extra"
	assert_eq "$platform wrong PTY arguments" OVER "$(_classify_runtime_limit 5102 7220 7200)"
	MOCK_COMMANDS="$service"$'\n'"5102|$daemon"
	MOCK_PTY_IMAGE="${TEST_ROOT}/lookalike/opencode-pty"
	ln -sf "$MOCK_PTY_IMAGE" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5102/exe"
	assert_eq "$platform forged PTY argv" OVER "$(_classify_runtime_limit 5102 7220 7200)"
	MOCK_COMMANDS=""
	MOCK_PTY_IMAGE=""
	return 0
}

_assert_v2_service_over_rss_lifecycle() {
	local platform="$1" binary="$2" v2_root="$3" registration="$4" output=""
	# Service above child limit (2GB) but within V2 service soft limit (4GB) stays untouched.
	MOCK_PROCESS_LINE="5101 1 ? 3000000 2:00:01 $MOCK_COMMAND"
	assert_eq "$platform status uses V2 soft limit" "0" "$(cmd_status | jq -r '.violations')"
	assert_eq "$platform kill path preserves service under V2 soft limit" "No runaway processes found" "$(cmd_kill_runaways)"
	assert_eq "$platform service under V2 soft limit gets no signal" "" "$(<"$MOCK_KILL_LOG")"
	# Busy service over V2 soft limit (4GB) but under hard cap (8GB) defers restart and emits one rate-limited toast.
	MOCK_PROCESS_LINE="5101 1 ? 5000000 2:00:01 $MOCK_COMMAND"
	MOCK_V2_IDLE=1
	export AIDEVOPS_V2_TOAST_DIR="${TEST_ROOT}/toasts-${platform}"
	export AIDEVOPS_PROCESS_GUARD_NOW_EPOCH=1700000000
	export AIDEVOPS_PROCESS_GUARD_RSS_TOAST_COOLDOWN_SECONDS=3600
	rm -rf "$AIDEVOPS_V2_TOAST_DIR" "${v2_root}/state/opencode/process-guard-rss-toast.epoch"
	_process_guard_v2_service_is_idle() { return "$MOCK_V2_IDLE"; }
	_process_guard_v2_service_restart() { printf 'restart\n' >>"$MOCK_V2_RESTART_LOG"; return 0; }
	output=$(cmd_kill_runaways)
	assert_eq "$platform busy V2 service over soft limit defers" "yes" "$(if [[ "$output" == *'Deferred restart for opencode-v2-service'* ]]; then printf yes; fi)"
	assert_eq "$platform busy V2 service gets no raw kill signal" "" "$(<"$MOCK_KILL_LOG")"
	assert_eq "$platform busy V2 service not restarted yet" "" "$(<"$MOCK_V2_RESTART_LOG")"
	assert_eq "$platform busy V2 deferral logged with ai-runtime" "yes" "$(if grep -q 'action=defer-restart owner=opencode-v2-service .*class=ai-runtime' "$LOGFILE"; then printf yes; fi)"
	assert_eq "$platform busy V2 emits one toast" "1" "$(wc -l <"${AIDEVOPS_V2_TOAST_DIR}/toasts.jsonl" | tr -d '[:space:]')"
	# Second run within cooldown does not duplicate toast.
	output=$(cmd_kill_runaways)
	assert_eq "$platform toast cooldown suppresses duplicate" "1" "$(wc -l <"${AIDEVOPS_V2_TOAST_DIR}/toasts.jsonl" | tr -d '[:space:]')"
	# Idle service over V2 soft limit performs graceful service restart with no raw kill signal.
	MOCK_V2_IDLE=0
	output=$(cmd_kill_runaways)
	assert_eq "$platform idle V2 service over soft limit restarts gracefully" "yes" "$(if [[ "$output" == *'Restarted opencode-v2-service'* ]]; then printf yes; fi)"
	assert_eq "$platform idle V2 restart sends no raw kill" "" "$(<"$MOCK_KILL_LOG")"
	assert_eq "$platform idle V2 invoked graceful restart once" "1" "$(wc -l <"$MOCK_V2_RESTART_LOG" | tr -d '[:space:]')"
	assert_eq "$platform idle V2 restart logged" "yes" "$(if grep -q 'action=restart owner=opencode-v2-service .*class=ai-runtime' "$LOGFILE"; then printf yes; fi)"
	# Emergency hard cap triggers graceful restart even when busy, still without raw SIGKILL.
	MOCK_V2_IDLE=1
	MOCK_PROCESS_LINE="5101 1 ? 9000000 2:00:01 $MOCK_COMMAND"
	output=$(cmd_kill_runaways)
	assert_eq "$platform busy V2 over hard cap restarts gracefully" "yes" "$(if [[ "$output" == *'hard cap'* && "$output" == *'Restarted opencode-v2-service'* ]]; then printf yes; fi)"
	assert_eq "$platform hard cap restart sends no raw kill" "" "$(<"$MOCK_KILL_LOG")"
	assert_eq "$platform hard cap invoked graceful restart" "2" "$(wc -l <"$MOCK_V2_RESTART_LOG" | tr -d '[:space:]')"
	unset AIDEVOPS_V2_TOAST_DIR AIDEVOPS_PROCESS_GUARD_NOW_EPOCH AIDEVOPS_PROCESS_GUARD_RSS_TOAST_COOLDOWN_SECONDS
	test_v2_pty_daemon "$platform" "$binary" "$v2_root"
	# Unregistered opencode.exe exceeding child RSS still gets killed with class=ai-runtime.
	rm -f "$registration"
	: >"$MOCK_KILL_LOG"
	: >"$MOCK_DEAD_PIDS_FILE"
	: >"$LOGFILE"
	MOCK_COMMAND="$binary run"
	MOCK_PROCESS_LINE="5101 1 ? 3000000 00:05:00 $binary run"
	MOCK_PROCESS_AGE=300
	output=$(cmd_kill_runaways)
	assert_eq "$platform unregistered opencode.exe over RSS killed" "yes" "$(if [[ -s "$MOCK_KILL_LOG" ]]; then printf yes; fi)"
	assert_eq "$platform unregistered opencode.exe attributed as ai-runtime" "yes" "$(if grep -q 'action=kill pid=5101 .*class=ai-runtime cmd=opencode.exe' "$LOGFILE"; then printf yes; fi)"
	: >"$MOCK_DEAD_PIDS_FILE"
	MOCK_COMMAND="$binary serve --service"
	printf '{"pid":5101}\n' >"$registration"
	MOCK_PROCESS_AGE=7201
	return 0
}

test_registered_v2_service() {
	local platform="" output="" binary="" invalid=""
	local v2_root="${HOME}/.aidevops/runtimes/opencode-v2"
	local registration="${v2_root}/state/opencode/service.json"
	MOCK_COMMANDS=""
	MOCK_PARENTS="5101:1 5102:5101"
	MOCK_LAUNCHD_PID=""
	mkdir -p "${registration%/*}" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5101"
	for platform in Darwin Linux; do
		MOCK_PLATFORM="$platform"
		binary="${v2_root}/runtime/node_modules/@opencode/cli/bin/opencode.exe"
		MOCK_EXECUTABLE_PATH="$binary"
		ln -sf "$binary" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5101/exe"
		MOCK_COMMAND="$binary serve --service"
		printf '{"pid":5101}\n' >"$registration"
		assert_eq "$platform registered detached v2 service is managed" "MANAGED" "$(_classify_runtime_limit 5101 7201 7200)"
		assert_eq "$platform v2 owner label" "opencode-v2-service" "$(_runtime_management_owner 5101)"
		assert_eq "$platform boundary remains OK" "OK" "$(_classify_runtime_limit 5101 7200 7200)"
		assert_eq "$platform child is not registered service" "OVER" "$(_classify_runtime_limit 5102 7201 7200)"
		MOCK_PROCESS_LINE="5101 1 ? 1024 2:00:01 $MOCK_COMMAND"
		MOCK_PROCESS_AGE=7201
		CHILD_RUNTIME_LIMIT=7200
		CHILD_RSS_LIMIT_KB=2097152
		OPENCODE_V2_SERVICE_RSS_LIMIT_KB=4194304
		OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB=8388608
		: >"$MOCK_KILL_LOG"
		: >"$MOCK_V2_RESTART_LOG"
		: >"$LOGFILE"
		output=$(cmd_scan)
		assert_eq "$platform scan reports managed v2 service" "yes" "$(if [[ "$output" == *'runtime delegated to opencode-v2-service'* ]]; then printf yes; fi)"
		output=$(cmd_status)
		assert_eq "$platform status excludes service age violation" "0" "$(jq -r '.violations' <<<"$output")"
		assert_eq "$platform kill path preserves service" "No runaway processes found" "$(cmd_kill_runaways)"
		assert_eq "$platform service gets no signal" "" "$(<"$MOCK_KILL_LOG")"
		_assert_v2_service_over_rss_lifecycle "$platform" "$binary" "$v2_root" "$registration"
		for invalid in 'opencode.exe run' 'node opencode.exe serve --service' "$binary serve" "$binary serve --service-extra" "$binary serve --service run"; do
			MOCK_COMMAND="$invalid"
			assert_eq "$platform non-service argv stays governed" "OVER" "$(_classify_runtime_limit 5101 7201 7200)"
		done
		MOCK_COMMAND="$binary serve --service"
		MOCK_EXECUTABLE_PATH="${TEST_ROOT}/lookalike/opencode.exe"
		ln -sf "$MOCK_EXECUTABLE_PATH" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5101/exe"
		assert_eq "$platform untrusted executable stays governed" "OVER" "$(_classify_runtime_limit 5101 7201 7200)"
		MOCK_EXECUTABLE_PATH="$binary"
		ln -sf "$binary" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5101/exe"
		MOCK_SERVICE_UID="different-user"
		assert_eq "$platform foreign owner stays governed" "OVER" "$(_classify_runtime_limit 5101 7201 7200)"
		MOCK_SERVICE_UID=""
		assert_eq "$platform vanished process stays governed" "OVER" "$(_classify_runtime_limit 5101 7201 7200)"
		MOCK_SERVICE_UID="$(id -u)"
		for invalid in '{"pid":5999}' '{"pid":"5101"}' '{"pid":null}' 'not-json'; do
			printf '%s\n' "$invalid" >"$registration"
			assert_eq "$platform stale or invalid registration stays governed" "OVER" "$(_classify_runtime_limit 5101 7201 7200)"
		done
		rm "$registration"
		assert_eq "$platform missing registration stays governed" "OVER" "$(_classify_runtime_limit 5101 7201 7200)"
	done
	# Profile overrides resolve identically to setup's current service registration.
	export AIDEVOPS_OPENCODE_V2_ROOT="${TEST_ROOT}/custom-v2"
	export AIDEVOPS_OPENCODE_V2_STATE_HOME="${TEST_ROOT}/custom-state"
	mkdir -p "${AIDEVOPS_OPENCODE_V2_STATE_HOME}/opencode"
	registration="${AIDEVOPS_OPENCODE_V2_STATE_HOME}/opencode/service.json"
	printf '{"pid":5101}\n' >"$registration"
	binary="${AIDEVOPS_OPENCODE_V2_ROOT}/runtime/node_modules/@opencode/cli/bin/opencode"
	ln -sf "$binary" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5101/exe"
	MOCK_COMMAND="opencode serve --service"
	assert_eq "custom profile and native basename are supported" "MANAGED" "$(_classify_runtime_limit 5101 7201 7200)"
	unset AIDEVOPS_OPENCODE_V2_ROOT AIDEVOPS_OPENCODE_V2_STATE_HOME
	reset_macos_mocks
	return 0
}

test_linux_opencode_desktop_and_launcher_protection() {
	local uid="" scope="" output=""
	uid="$(id -u)"
	scope="/user.slice/user-${uid}.slice/user@${uid}.service/app.slice/app-gnome-ai.opencode.desktop-5201.scope"
	MOCK_PLATFORM="Linux"
	MOCK_UIDS="5201:${uid} 5202:${uid} 5203:${uid} 5204:${uid} 5205:${uid} 5206:99999 5207:${uid}"
	MOCK_PARENTS="5202:5201 5203:5201 5204:1 5205:1 5206:1 5207:1"
	mkdir -p \
		"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5201" \
		"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5202" \
		"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5203" \
		"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5204" \
		"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5205" \
		"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5206" \
		"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5207"
	printf '0::%s\n' "$scope" >"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5201/cgroup"
	printf '0::%s\n' "$scope" >"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5202/cgroup"
	printf '0::%s\n' "$scope" >"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5203/cgroup"
	printf '0::%s\n' "/user.slice/user-${uid}.slice/user@${uid}.service/app.slice/app-gnome-org.gnome.Terminal-5204.scope" >"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5204/cgroup"
	printf '0::%s\n' "$scope" >"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5205/cgroup"
	printf '0::%s\n' "$scope" >"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5206/cgroup"
	printf '0::%s\n' "$scope" >"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5207/cgroup"
	ln -sf "/usr/bin/bash" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5201/exe"
	ln -sf "/usr/bin/opencode" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5202/exe"
	ln -sf "/usr/bin/opencode" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5203/exe"
	ln -sf "/usr/bin/opencode" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5204/exe"
	ln -sf "/usr/bin/bash" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5205/exe"
	ln -sf "/usr/bin/opencode" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5206/exe"
	ln -sf "/bin/sleep" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5207/exe"
	MOCK_COMMANDS="5201|bash /usr/local/bin/aidevops opencode-rune launch --native-service-file --source-binary /usr/bin/opencode
5202|/usr/bin/opencode
5203|/usr/bin/opencode run --model x
5204|/usr/bin/opencode
5205|/usr/bin/bash -c opencode-something
5206|/usr/bin/opencode
5207|/usr/bin/opencode"
	MOCK_CHILDREN="5202"
	MOCK_CHILD_STATUS=0

	assert_eq "Linux desktop GUI binary is delegated" "MANAGED" "$(_classify_runtime_limit 5202 7228 7200)"
	assert_eq "Linux desktop owner label" "opencode-desktop-app" "$(_runtime_management_owner 5202)"
	assert_eq "Linux aidevops desktop launcher is delegated" "MANAGED" "$(_classify_runtime_limit 5201 7227 7200)"
	assert_eq "Linux headless CLI run in desktop scope stays governed" "OVER" "$(_classify_runtime_limit 5203 7228 7200)"
	assert_eq "Linux opencode outside desktop scope stays governed" "OVER" "$(_classify_runtime_limit 5204 7228 7200)"
	assert_eq "Linux unrelated bash in desktop scope stays governed" "OVER" "$(_classify_runtime_limit 5205 7228 7200)"
	assert_eq "Linux foreign-UID desktop binary stays governed" "OVER" "$(_classify_runtime_limit 5206 7228 7200)"
	assert_eq "Linux forged argv binary in desktop scope stays governed" "OVER" "$(_classify_runtime_limit 5207 7228 7200)"

	# Integrated cmd_kill_runaways exercises both launcher and desktop GUI together.
	MOCK_PROCESS_LINE="5201 30815 ? 6144 02:00:27 bash /usr/local/bin/aidevops opencode-rune launch --native-service-file --source-binary /usr/bin/opencode
5202 5201 ? 342016 02:00:28 /usr/bin/opencode"
	MOCK_PROCESS_AGE=7228
	CHILD_RUNTIME_LIMIT=7200
	CHILD_RSS_LIMIT_KB=8388608
	: >"$MOCK_KILL_LOG"
	assert_eq "kill-runaways skips both Linux desktop and launcher past 7200s" "No runaway processes found" "$(cmd_kill_runaways)"
	assert_eq "Linux desktop and launcher receive no age kill signals" "" "$(<"$MOCK_KILL_LOG")"
	output=$(cmd_scan)
	assert_eq "scan reports Linux desktop managed owner" "yes" "$(if [[ "$output" == *'runtime delegated to opencode-desktop-app'* ]]; then printf yes; fi)"
	assert_eq "status reports zero violations for Linux desktop and launcher" "0" "$(cmd_status | jq -r '.violations')"

	# RSS enforcement remains active for Linux desktop processes.
	CHILD_RSS_LIMIT_KB=262144
	: >"$MOCK_KILL_LOG"
	: >"$MOCK_DEAD_PIDS_FILE"
	output=$(cmd_kill_runaways)
	assert_eq "Linux desktop over RSS limit remains kill-eligible" "yes" "$(if [[ "$output" == *"Killing PID 5202"* && "$(<"$MOCK_KILL_LOG")" == *5202* ]]; then printf yes; fi)"
	: >"$MOCK_DEAD_PIDS_FILE"

	# Childless launcher is no longer protected.
	CHILD_RSS_LIMIT_KB=8388608
	MOCK_CHILDREN=""
	MOCK_CHILD_STATUS=1
	assert_eq "Linux childless launcher stays governed" "OVER" "$(_classify_runtime_limit 5201 7227 7200)"

	MOCK_COMMANDS=""
	MOCK_UIDS=""
	MOCK_PARENTS=""
	return 0
}

test_adaptive_rss_limits_and_setup_policy() {
	local out=""
	# Pure floor/ceiling adaptive limits across host RAM specs and shared/dedicated profiles.
	out=$(
		HOME="${TEST_ROOT}/adaptive-home" AIDEVOPS_PROCESS_GUARD_TOTAL_RAM_MB=4096 AIDEVOPS_DEVICE_PROFILE=shared \
			CHILD_RSS_LIMIT_KB="" OPENCODE_V2_SERVICE_RSS_LIMIT_KB="" OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB="" \
			bash -c 'source "$1"; printf "%s %s %s %s" "$PROCESS_GUARD_DEVICE_PROFILE" "$((CHILD_RSS_LIMIT_KB/1024))" "$((OPENCODE_V2_SERVICE_RSS_LIMIT_KB/1024))" "$((OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB/1024))"' _ "$HELPER"
	)
	assert_eq "4GB shared hits floors and 50% hard cap" "shared 1024 2048 2048" "$out"

	out=$(
		HOME="${TEST_ROOT}/adaptive-home" AIDEVOPS_PROCESS_GUARD_TOTAL_RAM_MB=8192 AIDEVOPS_DEVICE_PROFILE=shared \
			CHILD_RSS_LIMIT_KB="" OPENCODE_V2_SERVICE_RSS_LIMIT_KB="" OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB="" \
			bash -c 'source "$1"; printf "%s %s %s %s" "$PROCESS_GUARD_DEVICE_PROFILE" "$((CHILD_RSS_LIMIT_KB/1024))" "$((OPENCODE_V2_SERVICE_RSS_LIMIT_KB/1024))" "$((OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB/1024))"' _ "$HELPER"
	)
	assert_eq "8GB shared scales safely" "shared 1228 2048 4096" "$out"

	out=$(
		HOME="${TEST_ROOT}/adaptive-home" AIDEVOPS_PROCESS_GUARD_TOTAL_RAM_MB=16384 AIDEVOPS_DEVICE_PROFILE=shared \
			CHILD_RSS_LIMIT_KB="" OPENCODE_V2_SERVICE_RSS_LIMIT_KB="" OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB="" \
			bash -c 'source "$1"; printf "%s %s %s %s" "$PROCESS_GUARD_DEVICE_PROFILE" "$((CHILD_RSS_LIMIT_KB/1024))" "$((OPENCODE_V2_SERVICE_RSS_LIMIT_KB/1024))" "$((OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB/1024))"' _ "$HELPER"
	)
	assert_eq "16GB shared scales proportionally" "shared 2457 3276 6552" "$out"

	out=$(
		HOME="${TEST_ROOT}/adaptive-home" AIDEVOPS_PROCESS_GUARD_TOTAL_RAM_MB=65536 AIDEVOPS_DEVICE_PROFILE=shared \
			CHILD_RSS_LIMIT_KB="" OPENCODE_V2_SERVICE_RSS_LIMIT_KB="" OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB="" \
			bash -c 'source "$1"; printf "%s %s %s %s" "$PROCESS_GUARD_DEVICE_PROFILE" "$((CHILD_RSS_LIMIT_KB/1024))" "$((OPENCODE_V2_SERVICE_RSS_LIMIT_KB/1024))" "$((OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB/1024))"' _ "$HELPER"
	)
	assert_eq "64GB shared hits shared ceilings" "shared 8192 12288 24576" "$out"

	out=$(
		HOME="${TEST_ROOT}/adaptive-home" AIDEVOPS_PROCESS_GUARD_TOTAL_RAM_MB=8192 AIDEVOPS_DEVICE_PROFILE=dedicated \
			CHILD_RSS_LIMIT_KB="" OPENCODE_V2_SERVICE_RSS_LIMIT_KB="" OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB="" \
			bash -c 'source "$1"; printf "%s %s %s %s" "$PROCESS_GUARD_DEVICE_PROFILE" "$((CHILD_RSS_LIMIT_KB/1024))" "$((OPENCODE_V2_SERVICE_RSS_LIMIT_KB/1024))" "$((OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB/1024))"' _ "$HELPER"
	)
	assert_eq "8GB dedicated uses dedicated floors and 50% hard cap" "dedicated 2048 3072 4096" "$out"

	out=$(
		HOME="${TEST_ROOT}/adaptive-home" AIDEVOPS_PROCESS_GUARD_TOTAL_RAM_MB=65536 AIDEVOPS_DEVICE_PROFILE=dedicated \
			CHILD_RSS_LIMIT_KB="" OPENCODE_V2_SERVICE_RSS_LIMIT_KB="" OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB="" \
			bash -c 'source "$1"; printf "%s %s %s %s" "$PROCESS_GUARD_DEVICE_PROFILE" "$((CHILD_RSS_LIMIT_KB/1024))" "$((OPENCODE_V2_SERVICE_RSS_LIMIT_KB/1024))" "$((OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB/1024))"' _ "$HELPER"
	)
	assert_eq "64GB dedicated scales higher" "dedicated 16384 19660 32768" "$out"

	out=$(
		HOME="${TEST_ROOT}/adaptive-home" AIDEVOPS_PROCESS_GUARD_TOTAL_RAM_MB=131072 AIDEVOPS_DEVICE_PROFILE=dedicated \
			CHILD_RSS_LIMIT_KB="" OPENCODE_V2_SERVICE_RSS_LIMIT_KB="" OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB="" \
			bash -c 'source "$1"; printf "%s %s %s %s" "$PROCESS_GUARD_DEVICE_PROFILE" "$((CHILD_RSS_LIMIT_KB/1024))" "$((OPENCODE_V2_SERVICE_RSS_LIMIT_KB/1024))" "$((OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB/1024))"' _ "$HELPER"
	)
	assert_eq "128GB dedicated hits dedicated ceilings" "dedicated 16384 24576 49152" "$out"

	# config.jsonc overrides profile and explicit MB limits, while env KB beats config.
	local cfg_home="${TEST_ROOT}/cfg-home"
	mkdir -p "${cfg_home}/.config/aidevops"
	cat >"${cfg_home}/.config/aidevops/config.jsonc" <<'EOF'
{
  // Dedicated workstation overrides
  "safety": {
    "device_profile": "dedicated",
    "child_rss_limit_mb": 6144,
    "v2_service_rss_limit_mb": 10240
  }
}
EOF
	out=$(
		HOME="$cfg_home" JSONC_USER="${cfg_home}/.config/aidevops/config.jsonc" AIDEVOPS_PROCESS_GUARD_TOTAL_RAM_MB=65536 \
			AIDEVOPS_DEVICE_PROFILE="" CHILD_RSS_LIMIT_KB="" OPENCODE_V2_SERVICE_RSS_LIMIT_KB="" OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB="" \
			bash -c 'source "$1"; printf "%s %s %s" "$PROCESS_GUARD_DEVICE_PROFILE" "$((CHILD_RSS_LIMIT_KB/1024))" "$((OPENCODE_V2_SERVICE_RSS_LIMIT_KB/1024))"' _ "$HELPER"
	)
	assert_eq "config.jsonc overrides profile and MB limits" "dedicated 6144 10240" "$out"

	out=$(
		HOME="$cfg_home" JSONC_USER="${cfg_home}/.config/aidevops/config.jsonc" AIDEVOPS_PROCESS_GUARD_TOTAL_RAM_MB=65536 \
			CHILD_RSS_LIMIT_KB=3145728 OPENCODE_V2_SERVICE_RSS_LIMIT_KB=5242880 OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB="" \
			bash -c 'source "$1"; printf "%s %s" "$((CHILD_RSS_LIMIT_KB/1024))" "$((OPENCODE_V2_SERVICE_RSS_LIMIT_KB/1024))"' _ "$HELPER"
	)
	assert_eq "explicit KB env vars override config.jsonc" "3072 5120" "$out"

	# Scheduler templates no longer hardcode an 8 GB CHILD_RSS_LIMIT_KB.
	local schedulers_file="${REPO_ROOT}/.agents/scripts/setup/modules/schedulers.sh"
	assert_eq "schedulers.sh omits hardcoded 8GB CHILD_RSS_LIMIT_KB" "no" "$(if grep -q '8388608' "$schedulers_file"; then printf yes; else printf no; fi)"

	# Non-interactive setup backfills process-guard when Pulse is enabled or already present.
	local runtime_helpers="${REPO_ROOT}/.agents/scripts/setup/_runtime_helpers.sh"
	local setup_exec="${REPO_ROOT}/.agents/scripts/setup/modules/setup-execution.sh"
	assert_eq "setup-execution wires non-interactive process-guard helper" "yes" "$(if grep -q '_should_setup_noninteractive_process_guard' "$setup_exec"; then printf yes; else printf no; fi)"
	out=$(
		bash -c '
			source "$1"
			_scheduler_detect_installed() { return 1; }
			config_enabled() { [[ "$1" == "orchestration.supervisor_pulse" ]]; }
			if _should_setup_noninteractive_process_guard; then printf yes; else printf no; fi
		' _ "$runtime_helpers"
	)
	assert_eq "non-interactive setup installs process-guard when Pulse is enabled" "yes" "$out"
	out=$(
		bash -c '
			source "$1"
			_scheduler_detect_installed() { [[ "$1" == "Process guard" ]]; }
			config_enabled() { return 1; }
			if _should_setup_noninteractive_process_guard; then printf yes; else printf no; fi
		' _ "$runtime_helpers"
	)
	assert_eq "non-interactive setup refreshes existing process-guard when Pulse is disabled" "yes" "$out"
	out=$(
		bash -c '
			source "$1"
			_scheduler_detect_installed() { return 1; }
			config_enabled() { return 1; }
			if _should_setup_noninteractive_process_guard; then printf yes; else printf no; fi
		' _ "$runtime_helpers"
	)
	assert_eq "non-interactive setup skips process-guard when absent and Pulse disabled" "no" "$out"
	return 0
}

test_v2_service_restart_systemd_scope() {
	local scope_home="${TEST_ROOT}/v2-scope-home"
	local scope_bin="${TEST_ROOT}/v2-scope-bin"
	local v2_root="${scope_home}/.aidevops/runtimes/opencode-v2"
	local run_log="${TEST_ROOT}/pg-systemd-run.log"
	local svc_log="${TEST_ROOT}/pg-v2-service.log"
	mkdir -p "${scope_home}/.local/bin" "${v2_root}/runtime/node_modules/.bin" "$scope_bin"

	cat >"${scope_bin}/systemd-run" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${PG_SCOPE_RUN_LOG}"
while [[ $# -gt 0 ]]; do
	if [[ "$1" == "--" ]]; then
		shift
		break
	fi
	shift
done
"$@"
exit $?
SH
	cat >"${v2_root}/runtime/node_modules/.bin/opencode2" <<'SH'
#!/usr/bin/env bash
printf '%s|state=%s|data=%s|cfg=%s\n' \
	"$*" "${XDG_STATE_HOME:-}" "${XDG_DATA_HOME:-}" "${XDG_CONFIG_HOME:-}" >>"${PG_SCOPE_SVC_LOG}"
exit 0
SH
	chmod +x "${scope_bin}/systemd-run" "${v2_root}/runtime/node_modules/.bin/opencode2"

	# Linux systemd host: _process_guard_v2_service_restart inherits transient scope wrapping.
	: >"$run_log"
	: >"$svc_log"
	HOME="$scope_home" PATH="${scope_bin}:${PATH}" PG_SCOPE_RUN_LOG="$run_log" PG_SCOPE_SVC_LOG="$svc_log" \
		bash -c '
		set -euo pipefail
		source "$1"
		_process_guard_load_v2_upgrade_lib
		systemd_scope_available() { return 0; }
		_process_guard_v2_service_restart
	' _ "$HELPER"
	assert_eq "process-guard V2 restart invokes systemd-run once on Linux systemd" "1" "$(wc -l <"$run_log" | tr -d '[:space:]')"
	assert_eq "process-guard V2 restart uses transient user scope flags" "yes" "$(if grep -Fq -- '--user --scope --collect --quiet' "$run_log" && grep -Fq -- '--unit=aidevops-opencode2-service-restart-' "$run_log"; then printf yes; else printf no; fi)"
	assert_eq "process-guard V2 restart passes XDG overrides inside scope" "yes" "$(if grep -Fq "service restart|state=${v2_root}/state|data=${v2_root}/data|cfg=${v2_root}/config" "$svc_log"; then printf yes; else printf no; fi)"

	# Non-systemd host: _process_guard_v2_service_restart runs directly without systemd-run.
	: >"$run_log"
	: >"$svc_log"
	HOME="$scope_home" PATH="${scope_bin}:${PATH}" PG_SCOPE_RUN_LOG="$run_log" PG_SCOPE_SVC_LOG="$svc_log" \
		bash -c '
		set -euo pipefail
		source "$1"
		_process_guard_load_v2_upgrade_lib
		systemd_scope_available() { return 1; }
		_process_guard_v2_service_restart
	' _ "$HELPER"
	assert_eq "process-guard V2 restart skips systemd-run when unavailable" "" "$(<"$run_log")"
	assert_eq "process-guard V2 restart runs directly when systemd unavailable" "1" "$(wc -l <"$svc_log" | tr -d '[:space:]')"

	# Scoped opencode.exe PID inside aidevops-opencode2-service-*.scope remains classified as opencode-v2-service.
	local registration="${HOME}/.aidevops/runtimes/opencode-v2/state/opencode/service.json"
	local binary="${HOME}/.aidevops/runtimes/opencode-v2/runtime/node_modules/@opencode/cli/bin/opencode.exe"
	mkdir -p "${registration%/*}" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5101"
	printf '{"pid":5101}\n' >"$registration"
	printf '0::/user.slice/user-1000.slice/user@1000.service/app.slice/aidevops-opencode2-service-restart-999-1-42.scope\n' >"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5101/cgroup"
	ln -sf "$binary" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5101/exe"
	MOCK_PLATFORM="Linux"
	MOCK_EXECUTABLE_PATH="$binary"
	MOCK_COMMAND="$binary serve --service"
	MOCK_SERVICE_UID="$(id -u)"
	assert_eq "scoped opencode2 service owner remains opencode-v2-service" "opencode-v2-service" "$(_runtime_management_owner 5101)"
	assert_eq "scoped opencode2 service runtime stays MANAGED" "MANAGED" "$(_classify_runtime_limit 5101 7201 7200)"
	rm -f "$registration" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5101/cgroup" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/5101/exe"
	return 0
}

_setup_custom_user_systemd_fixtures() {
	local uid="" unit_cg="" child_sub_cg="" binary="" local_bin=""
	uid="$(id -u)"
	unit_cg="/user.slice/user-${uid}.slice/user@${uid}.service/app.slice/opencode2-trial.service"
	child_sub_cg="${unit_cg}/child.scope"
	binary="${HOME}/.aidevops/runtimes/opencode-v2/runtime/node_modules/@opencode/cli/bin/opencode"
	local_bin="${HOME}/.local/bin/opencode2"
	_reset_signal_mocks
	MOCK_PLATFORM="Linux"
	MOCK_UIDS="6101:${uid} 6102:${uid} 6103:${uid} 6104:${uid} 6105:${uid} 6106:${uid} 6107:${uid} 6108:${uid} 6109:${uid}"
	MOCK_PARENTS="6101:1 6102:6101 6103:6101 6104:1 6105:1 6106:1 6107:1 6108:1 6109:1"
	mkdir -p \
		"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6101" \
		"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6102" \
		"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6103" \
		"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6104" \
		"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6105" \
		"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6106" \
		"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6107" \
		"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6108" \
		"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6109"
	write_cgroup 6101 "$unit_cg"
	write_cgroup 6102 "$unit_cg"
	write_cgroup 6103 "$child_sub_cg"
	write_cgroup 6104 "$unit_cg"
	write_cgroup 6105 "/system.slice/opencode2-trial.service"
	write_cgroup 6106 "/user.slice/user-99999.slice/user@99999.service/app.slice/opencode2-trial.service"
	write_cgroup 6107 "/user.slice/user-${uid}.slice/user@${uid}.service/app.slice/opencode2-trial.scope"
	write_cgroup 6108 "/user.slice/user-${uid}.slice/session-2.scope"
	write_cgroup 6109 "$unit_cg"

	ln -sf "$binary" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6101/exe"
	ln -sf "$binary" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6102/exe"
	ln -sf "$binary" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6103/exe"
	ln -sf "${TEST_ROOT}/lookalike/opencode2" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6104/exe"
	ln -sf "$binary" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6105/exe"
	ln -sf "$binary" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6106/exe"
	ln -sf "$binary" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6107/exe"
	ln -sf "$binary" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6108/exe"
	ln -sf "/usr/bin/shellcheck" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6109/exe"

	MOCK_COMMANDS="6101|${local_bin} serve --port 4096
6102|${local_bin} serve --port 4097
6103|${local_bin} serve --port 4098
6104|${local_bin} serve --port 4096
6105|${local_bin} serve --port 4096
6106|${local_bin} serve --port 4096
6107|${local_bin} serve --port 4096
6108|${local_bin} serve --port 4096
6109|/usr/bin/shellcheck /tmp/orphan.sh"
	MOCK_SYSTEMD_USER_RC=0
	MOCK_SYSTEMD_USER_PROPS="Id=opencode2-trial.service
LoadState=loaded
ActiveState=active
SubState=running
MainPID=6101
ControlGroup=${unit_cg}"
	return 0
}

test_linux_custom_user_systemd_opencode_server() {
	local binary="${HOME}/.aidevops/runtimes/opencode-v2/runtime/node_modules/@opencode/cli/bin/opencode"
	local local_bin="${HOME}/.local/bin/opencode2"
	local output=""
	_setup_custom_user_systemd_fixtures

	# Verified custom Linux user systemd OpenCode server delegates age only.
	assert_eq "verified custom systemd OpenCode server is MANAGED" "MANAGED" "$(_classify_runtime_limit 6101 7207 7200)"
	assert_eq "custom systemd OpenCode server owner label" "opencode-systemd-user-service" "$(_runtime_management_owner 6101)"
	assert_eq "custom systemd OpenCode server under age limit stays OK" "OK" "$(_classify_runtime_limit 6101 7200 7200)"

	# Upgraded binary with Linux (deleted) exe suffix and global flags before serve still match.
	ln -sf "${local_bin} (deleted)" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6101/exe"
	MOCK_COMMANDS="6101|opencode2 --log-level info serve --port 4096"
	assert_eq "custom systemd server tolerates deleted exe suffix and global flags" "MANAGED" "$(_classify_runtime_limit 6101 7207 7200)"
	ln -sf "$binary" "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6101/exe"
	MOCK_COMMANDS="6101|${local_bin} serve --port 4096
6102|${local_bin} serve --port 4097
6109|/usr/bin/shellcheck /tmp/orphan.sh"

	# Scan, status, and kill-runaways agree on custom server age delegation.
	MOCK_PROCESS_LINE="6101 1 ? 1048576 2:00:07 ${local_bin} serve --port 4096"
	MOCK_PROCESS_AGE=7207
	CHILD_RUNTIME_LIMIT=7200
	CHILD_RSS_LIMIT_KB=2097152
	OPENCODE_V2_SERVICE_RSS_LIMIT_KB=4194304
	OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB=8388608
	: >"$MOCK_KILL_LOG"
	: >"$MOCK_V2_RESTART_LOG"
	: >"$LOGFILE"
	output=$(cmd_scan)
	assert_eq "scan reports custom systemd OpenCode server owner" "yes" "$(if [[ "$output" == *'runtime delegated to opencode-systemd-user-service'* && "$output" == *'0 violation(s)'* ]]; then printf yes; fi)"
	assert_eq "status reports zero violations for custom systemd server" "0" "$(cmd_status | jq -r '.violations')"
	assert_eq "kill-runaways skips custom systemd server past 2h" "No runaway processes found" "$(cmd_kill_runaways)"
	assert_eq "custom systemd server receives no age signal" "" "$(<"$MOCK_KILL_LOG")"

	# RSS ceiling stays enforced at CHILD_RSS_LIMIT_KB and stays separate from registered V2 restart path.
	MOCK_PROCESS_LINE="6101 1 ? 3000000 2:00:07 ${local_bin} serve --port 4096"
	: >"$MOCK_KILL_LOG"
	: >"$MOCK_DEAD_PIDS_FILE"
	: >"$MOCK_V2_RESTART_LOG"
	: >"$LOGFILE"
	output=$(cmd_scan)
	assert_eq "scan flags custom systemd server over child RSS limit" "yes" "$(if [[ "$output" == *'OVER_RSS'* && "$output" == *'1 violation(s)'* ]]; then printf yes; fi)"
	assert_eq "status flags custom systemd server over child RSS limit" "1" "$(cmd_status | jq -r '.violations')"
	output=$(cmd_kill_runaways)
	assert_eq "custom systemd server over child RSS is terminated directly" "yes" "$(if [[ "$output" == *'Killed 1 process(es)'* && "$(<"$MOCK_KILL_LOG")" == *6101* ]]; then printf yes; fi)"
	assert_eq "custom systemd server over RSS does not use registered V2 restart path" "" "$(<"$MOCK_V2_RESTART_LOG")"
	assert_eq "custom systemd opencode2 kill is attributed as ai-runtime" "yes" "$(if grep -q 'action=kill pid=6101 .*class=ai-runtime cmd=opencode2' "$LOGFILE"; then printf yes; fi)"
	: >"$MOCK_DEAD_PIDS_FILE"

	# Child in same unit cgroup (even running trusted opencode2 serve) is NOT exempted (MainPID mismatch).
	assert_eq "child in same custom systemd unit stays OVER" "OVER" "$(_classify_runtime_limit 6102 7207 7200)"
	assert_eq "descendant in sub-cgroup stays OVER" "OVER" "$(_classify_runtime_limit 6103 7207 7200)"
	MOCK_PROCESS_LINE="6101 1 ? 1048576 2:00:07 ${local_bin} serve --port 4096
6102 6101 ? 1048576 2:00:07 ${local_bin} serve --port 4097"
	: >"$MOCK_KILL_LOG"
	: >"$MOCK_DEAD_PIDS_FILE"
	assert_eq "status flags child while skipping custom server MainPID" "1" "$(cmd_status | jq -r '.violations')"
	output=$(cmd_kill_runaways)
	assert_eq "kill-runaways terminates child but spares MainPID server" "yes" "$(if [[ "$(<"$MOCK_KILL_LOG")" == *"6102"* && "$(<"$MOCK_KILL_LOG")" != *"6101"* && "$output" == *'Killed 1 process(es)'* ]]; then printf yes; fi)"
	: >"$MOCK_DEAD_PIDS_FILE"

	# Orphan shellcheck inside the custom unit still triggers #43307 orphan cleanup.
	MOCK_PROCESS_LINE="6109 1 ? 1024 03:00 /usr/bin/shellcheck /tmp/orphan.sh"
	MOCK_PROCESS_AGE=180
	: >"$MOCK_KILL_LOG"
	: >"$MOCK_DEAD_PIDS_FILE"
	output=$(cmd_kill_runaways)
	assert_eq "orphan shellcheck inside custom unit is still reaped" "yes" "$(if [[ "$(<"$MOCK_KILL_LOG")" == *"6109"* && "$output" == *'Killed 1 process(es)'* ]]; then printf yes; fi)"
	_reset_signal_mocks
	return 0
}

test_linux_custom_user_systemd_opencode_server_rejects_lookalikes() {
	local uid="" unit_cg="" local_bin="${HOME}/.local/bin/opencode2" invalid=""
	uid="$(id -u)"
	unit_cg="/user.slice/user-${uid}.slice/user@${uid}.service/app.slice/opencode2-trial.service"
	_setup_custom_user_systemd_fixtures

	# Lookalike executable, system slice, foreign user slice, scope, and session scope all fail closed.
	MOCK_SYSTEMD_USER_PROPS="Id=opencode2-trial.service
LoadState=loaded
ActiveState=active
SubState=running
MainPID=6104
ControlGroup=${unit_cg}"
	assert_eq "untrusted lookalike executable stays OVER" "OVER" "$(_classify_runtime_limit 6104 7207 7200)"
	assert_eq "system.slice unit stays OVER" "OVER" "$(_classify_runtime_limit 6105 7207 7200)"
	assert_eq "other user's systemd unit stays OVER" "OVER" "$(_classify_runtime_limit 6106 7207 7200)"
	assert_eq "systemd scope lookalike stays OVER" "OVER" "$(_classify_runtime_limit 6107 7207 7200)"
	assert_eq "session scope opencode2 serve stays OVER" "OVER" "$(_classify_runtime_limit 6108 7207 7200)"

	# Non-serve invocations stay governed even with trusted image + active unit + MainPID.
	MOCK_SYSTEMD_USER_PROPS="Id=opencode2-trial.service
LoadState=loaded
ActiveState=active
SubState=running
MainPID=6101
ControlGroup=${unit_cg}"
	for invalid in \
		"${local_bin} run --prompt serve" \
		"${local_bin} --prompt serve" \
		"${local_bin} acp" \
		"${local_bin}" \
		"${local_bin} serve --help" \
		"${local_bin} -- serve" \
		"renamed-argv serve --port 4096"; do
		MOCK_COMMANDS="6101|${invalid}"
		assert_eq "non-serve invocation stays OVER: ${invalid}" "OVER" "$(_classify_runtime_limit 6101 7207 7200)"
	done
	MOCK_COMMANDS="6101|${local_bin} serve --port 4096"

	# Inactive/exited/mismatched-cgroup/unreachable systemd proofs fail closed.
	MOCK_SYSTEMD_USER_PROPS="Id=opencode2-trial.service
LoadState=loaded
ActiveState=inactive
SubState=dead
MainPID=6101
ControlGroup=${unit_cg}"
	assert_eq "inactive user service stays OVER" "OVER" "$(_classify_runtime_limit 6101 7207 7200)"

	MOCK_SYSTEMD_USER_PROPS="Id=opencode2-trial.service
LoadState=loaded
ActiveState=active
SubState=exited
MainPID=6101
ControlGroup=${unit_cg}"
	assert_eq "exited oneshot user service stays OVER" "OVER" "$(_classify_runtime_limit 6101 7207 7200)"

	MOCK_SYSTEMD_USER_PROPS="Id=opencode2-trial.service
LoadState=loaded
ActiveState=active
SubState=running
MainPID=6101
ControlGroup=/user.slice/user-${uid}.slice/user@${uid}.service/app.slice/other.service"
	assert_eq "mismatched ControlGroup stays OVER" "OVER" "$(_classify_runtime_limit 6101 7207 7200)"

	MOCK_SYSTEMD_USER_RC=1
	assert_eq "failed systemctl query fails closed" "OVER" "$(_classify_runtime_limit 6101 7207 7200)"

	MOCK_SYSTEMD_USER_RC=0
	MOCK_SYSTEMD_USER_PROPS="Id=opencode2-trial.service
LoadState=loaded
ActiveState=active
SubState=running
MainPID=6101
ControlGroup=${unit_cg}"
	MOCK_PLATFORM="Darwin"
	assert_eq "custom Linux systemd classifier does not match Darwin" "OVER" "$(_classify_runtime_limit 6101 7207 7200)"

	MOCK_PLATFORM="Linux"
	MOCK_COMMANDS=""
	MOCK_UIDS=""
	MOCK_PARENTS=""
	_reset_signal_mocks
	return 0
}

test_uid_boundary_and_list_ai_processes() {
	local list_out="" pgrep_args_file="${TEST_ROOT}/pgrep-args.log" output=""
	_reset_signal_mocks

	# Real _list_ai_processes restricts pgrep by UID and filters foreign/unknown UIDs from ps
	# while preserving internal command spacing verbatim.
	list_out=$(
		PGREP_ARGS_FILE="$pgrep_args_file" HOME="$HOME" bash -c '
			set -euo pipefail
			source "$1"
			_process_guard_current_uid() { printf "%s" "1000"; }
			pgrep() {
				printf "%s\n" "$*" >"$PGREP_ARGS_FILE"
				printf "7001\n7002\n7003\n"
				return 0
			}
			ps() {
				printf "   0 7001     1 ?  1024 3-00:00:00 /usr/bin/earlyoom --prefer opencode\n"
				printf "1000 7002     1 ?  2048 02:10:00 pnpm exec playwright   test   --list --grep @flaky\n"
				printf "   ? 7003     1 ?  1024 02:10:00 /usr/bin/opencode run\n"
				return 0
			}
			_list_ai_processes
		' _ "$HELPER"
	)
	assert_eq "pgrep is scoped to current effective UID" "yes" "$(if grep -q -- '-u 1000 -f ' "$pgrep_args_file"; then printf yes; fi)"
	assert_eq "list_ai_processes excludes foreign UID earlyoom" "no" "$(if [[ "$list_out" == *earlyoom* ]]; then printf yes; else printf no; fi)"
	assert_eq "list_ai_processes excludes unknown UID" "no" "$(if [[ "$list_out" == *7003* ]]; then printf yes; else printf no; fi)"
	assert_eq "list_ai_processes preserves current-user row and multi-space command" "7002     1 ?  2048 02:10:00 pnpm exec playwright   test   --list --grep @flaky" "$list_out"

	# Foreign-UID and unknown-UID processes are skipped identically by scan, status, and kill-runaways.
	MOCK_PLATFORM="Linux"
	MOCK_UIDS="6201:0 6202:"
	MOCK_COMMANDS="6201|/usr/bin/earlyoom --prefer opencode
6202|/usr/bin/opencode run"
	MOCK_PROCESS_LINE="6201 1 ? 102400 10-00:00:00 /usr/bin/earlyoom --prefer opencode
6202 1 ? 102400 03:00:00 /usr/bin/opencode run"
	MOCK_PROCESS_AGE=10800
	CHILD_RUNTIME_LIMIT=7200
	CHILD_RSS_LIMIT_KB=2097152
	: >"$MOCK_KILL_LOG"
	: >"$LOGFILE"
	output=$(cmd_scan)
	assert_eq "scan skips foreign and unknown UID processes" "yes" "$(if [[ "$output" == *'Total: 0 processes, 0MB RSS, 0 violation(s)'* && "$output" != *earlyoom* ]]; then printf yes; fi)"
	output=$(cmd_status)
	assert_eq "status reports zero processes and violations for foreign/unknown UIDs" "0 0" "$(jq -r '"\(.process_count) \(.violations)"' <<<"$output")"
	output=$(cmd_kill_runaways)
	assert_eq "kill-runaways skips foreign and unknown UIDs" "No runaway processes found" "$output"
	assert_eq "foreign and unknown UIDs receive zero signals" "" "$(<"$MOCK_KILL_LOG")"
	assert_eq "foreign and unknown UIDs do not log Killed" "no" "$(if grep -q 'Killed\|action=kill' "$LOGFILE"; then printf yes; else printf no; fi)"

	# Direct _terminate_runaway_pid refuses foreign and unknown UIDs before any signal.
	local rc=0
	_terminate_runaway_pid 6201 "/usr/bin/earlyoom --prefer opencode" 0 || rc=$?
	assert_eq "direct terminate refuses foreign UID" "1 refused foreign_uid=0" "${rc} ${_PROCESS_GUARD_TERM_OUTCOME} ${_PROCESS_GUARD_TERM_DETAIL}"
	rc=0
	_terminate_runaway_pid 6202 "/usr/bin/opencode run" 0 || rc=$?
	assert_eq "direct terminate refuses unknown UID" "1 refused unknown_uid" "${rc} ${_PROCESS_GUARD_TERM_OUTCOME} ${_PROCESS_GUARD_TERM_DETAIL}"
	assert_eq "direct terminate refusals emit zero signals" "" "$(<"$MOCK_KILL_LOG")"

	MOCK_COMMANDS=""
	MOCK_UIDS=""
	_reset_signal_mocks
	return 0
}

test_signal_confirmed_exit_and_pid_reuse() {
	local uid="" output=""
	uid="$(id -u)"
	CHILD_RUNTIME_LIMIT=7200
	CHILD_RSS_LIMIT_KB=2097152
	MOCK_PROCESS_AGE=7300

	# 1. Confirmed exit on SIGTERM (no SIGKILL needed).
	_reset_signal_mocks
	MOCK_PLATFORM="Linux"
	MOCK_UIDS="6301:${uid}"
	MOCK_COMMANDS="6301|/usr/bin/opencode run stale"
	MOCK_PROCESS_LINE="6301 1 ? 204800 02:01:40 /usr/bin/opencode run stale"
	: >"$LOGFILE"
	output=$(cmd_kill_runaways)
	assert_eq "confirmed SIGTERM exit sends only SIGTERM" "6301" "$(<"$MOCK_KILL_LOG")"
	assert_eq "confirmed SIGTERM exit reports killed count and freed MB" "yes" "$(if [[ "$output" == *'Killed 1 process(es), freed ~200MB'* ]]; then printf yes; fi)"
	assert_eq "confirmed SIGTERM exit logs action=kill" "yes" "$(if grep -q 'action=kill pid=6301 .*rss_mb=200' "$LOGFILE"; then printf yes; fi)"

	# 2. Confirmed exit after identity-verified SIGKILL escalation (Linux /proc/<pid>/stat starttime).
	_reset_signal_mocks
	MOCK_PLATFORM="Linux"
	MOCK_UIDS="6302:${uid}"
	MOCK_STUBBORN_SIGTERM_PIDS="6302"
	mkdir -p "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6302"
	printf '6302 (opencode) S 1 6302 6302 0 -1 4194304 0 0 0 0 0 0 0 0 20 0 1 0 111111 0 0\n' \
		>"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6302/stat"
	MOCK_COMMANDS="6302|/usr/bin/opencode run stubborn"
	MOCK_PROCESS_LINE="6302 1 ? 307200 02:01:40 /usr/bin/opencode run stubborn"
	: >"$LOGFILE"
	output=$(cmd_kill_runaways)
	assert_eq "stubborn target escalates SIGTERM then SIGKILL" $'6302\n-9 6302' "$(<"$MOCK_KILL_LOG")"
	assert_eq "confirmed SIGKILL exit reports killed count and freed MB" "yes" "$(if [[ "$output" == *'Killed 1 process(es), freed ~300MB'* ]]; then printf yes; fi)"
	assert_eq "confirmed SIGKILL exit logs action=kill" "yes" "$(if grep -q 'action=kill pid=6302 .*rss_mb=300' "$LOGFILE"; then printf yes; fi)"

	# 3. PID reuse before SIGKILL escalation (same UID, identical command, different /proc/<pid>/stat starttime).
	_reset_signal_mocks
	MOCK_PLATFORM="Linux"
	MOCK_UIDS="6303:${uid}"
	MOCK_REUSE_ON_SIGTERM_PIDS="6303"
	mkdir -p "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6303"
	printf '6303 (opencode) S 1 6303 6303 0 -1 4194304 0 0 0 0 0 0 0 0 20 0 1 0 222222 0 0\n' \
		>"${AIDEVOPS_PROCESS_GUARD_PROC_ROOT}/6303/stat"
	MOCK_REUSED_STAT_LINE='6303 (opencode) S 1 6303 6303 0 -1 4194304 0 0 0 0 0 0 0 0 20 0 1 0 333333 0 0'
	MOCK_COMMANDS="6303|/usr/bin/opencode run target"
	MOCK_PROCESS_LINE="6303 1 ? 409600 02:01:40 /usr/bin/opencode run target"
	: >"$LOGFILE"
	output=$(cmd_kill_runaways)
	assert_eq "PID reuse aborts SIGKILL escalation" "6303" "$(<"$MOCK_KILL_LOG")"
	assert_eq "PID reuse does not report Killed" "no" "$(if [[ "$output" == *'Killed '* ]] || grep -q 'action=kill pid=6303' "$LOGFILE"; then printf yes; else printf no; fi)"
	assert_eq "PID reuse logs unconfirmed attempt separately" "yes" "$(if grep -q 'action=kill-unconfirmed outcome=unconfirmed detail=pid_reused_before_sigkill pid=6303' "$LOGFILE"; then printf yes; fi)"

	# 4. PID reuse on Darwin (changed lstart + command) and pre-signal reuse abort escalation.
	_reset_signal_mocks
	MOCK_PLATFORM="Darwin"
	MOCK_UIDS="6304:${uid}"
	MOCK_LSTARTS="6304|Sat Dec 26 19:00:00 2026"
	MOCK_REUSE_ON_SIGTERM_PIDS="6304"
	MOCK_REUSED_LSTARTS="6304|Sat Dec 26 21:05:00 2026"
	MOCK_REUSED_COMMANDS="6304|/usr/bin/vim notes.md"
	MOCK_COMMANDS="6304|/usr/bin/opencode run old"
	MOCK_PROCESS_LINE="6304 1 ? 409600 02:01:40 /usr/bin/opencode run old"
	: >"$LOGFILE"
	output=$(cmd_kill_runaways)
	assert_eq "Darwin PID reuse aborts SIGKILL escalation" "6304" "$(<"$MOCK_KILL_LOG")"
	assert_eq "Darwin PID reuse records unconfirmed separately" "yes" "$(if grep -q 'action=kill-unconfirmed outcome=unconfirmed detail=pid_reused_before_sigkill pid=6304' "$LOGFILE"; then printf yes; fi)"

	_reset_signal_mocks
	MOCK_PLATFORM="Linux"
	MOCK_UIDS="6305:${uid}"
	MOCK_COMMANDS="6305|/usr/bin/vim unrelated.txt"
	MOCK_PROCESS_LINE="6305 1 ? 409600 02:01:40 /usr/bin/opencode run gone"
	: >"$LOGFILE"
	output=$(cmd_kill_runaways)
	assert_eq "pre-signal PID reuse sends zero signals" "" "$(<"$MOCK_KILL_LOG")"
	assert_eq "pre-signal PID reuse records unconfirmed separately" "yes" "$(if grep -q 'action=kill-unconfirmed outcome=unconfirmed detail=pid_reused_before_signal pid=6305' "$LOGFILE"; then printf yes; fi)"

	MOCK_COMMANDS=""
	MOCK_UIDS=""
	_reset_signal_mocks
	return 0
}

test_signal_denied_unstoppable_and_mixed_accounting() {
	local uid="" output=""
	uid="$(id -u)"
	CHILD_RUNTIME_LIMIT=7200
	CHILD_RSS_LIMIT_KB=2097152
	MOCK_PROCESS_AGE=7300

	# 1. Denied SIGTERM (EPERM): no escalation, no false Killed, refused logged separately.
	_reset_signal_mocks
	MOCK_PLATFORM="Linux"
	MOCK_UIDS="6306:${uid}"
	MOCK_DENIED_PIDS="6306"
	MOCK_COMMANDS="6306|/usr/bin/opencode run protected"
	MOCK_PROCESS_LINE="6306 1 ? 512000 02:01:40 /usr/bin/opencode run protected"
	: >"$LOGFILE"
	output=$(cmd_kill_runaways)
	assert_eq "denied SIGTERM does not escalate to SIGKILL" "6306" "$(<"$MOCK_KILL_LOG")"
	assert_eq "denied SIGTERM does not count as killed" "no" "$(if [[ "$output" == *'Killed '* ]] || grep -q 'action=kill pid=6306' "$LOGFILE"; then printf yes; else printf no; fi)"
	assert_eq "denied SIGTERM logs kill-refused" "yes" "$(if grep -q 'action=kill-refused outcome=refused detail=sigterm_denied pid=6306' "$LOGFILE"; then printf yes; fi)"

	# 2. Denied kill -0 probe (EPERM) MUST NOT infer death or escalate.
	_reset_signal_mocks
	MOCK_PLATFORM="Linux"
	MOCK_UIDS="6307:${uid}"
	MOCK_STUBBORN_SIGTERM_PIDS="6307"
	MOCK_DENIED_PROBE_PIDS="6307"
	MOCK_COMMANDS="6307|/usr/bin/opencode run probe-denied"
	MOCK_PROCESS_LINE="6307 1 ? 512000 02:01:40 /usr/bin/opencode run probe-denied"
	: >"$LOGFILE"
	output=$(cmd_kill_runaways)
	assert_eq "EPERM on kill -0 does not escalate to SIGKILL" "6307" "$(<"$MOCK_KILL_LOG")"
	assert_eq "EPERM on kill -0 never infers death" "no" "$(if [[ "$output" == *'Killed '* ]] || grep -q 'action=kill pid=6307' "$LOGFILE"; then printf yes; else printf no; fi)"
	assert_eq "EPERM on kill -0 records refusal" "yes" "$(if grep -q 'action=kill-refused outcome=refused detail=probe_permission_denied pid=6307' "$LOGFILE"; then printf yes; fi)"

	# 3. Silent non-ESRCH kill -0 failure never infers death.
	_reset_signal_mocks
	MOCK_PLATFORM="Linux"
	MOCK_UIDS="6308:${uid}"
	MOCK_STUBBORN_SIGTERM_PIDS="6308"
	MOCK_SILENT_FAIL_PROBE_PIDS="6308"
	MOCK_COMMANDS="6308|/usr/bin/opencode run silent-probe"
	MOCK_PROCESS_LINE="6308 1 ? 512000 02:01:40 /usr/bin/opencode run silent-probe"
	: >"$LOGFILE"
	output=$(cmd_kill_runaways)
	assert_eq "silent kill -0 failure never infers death" "no" "$(if [[ "$output" == *'Killed '* ]] || grep -q 'action=kill pid=6308' "$LOGFILE"; then printf yes; else printf no; fi)"
	assert_eq "silent kill -0 failure records refusal when PID still in ps" "yes" "$(if grep -q 'action=kill-refused outcome=refused detail=probe_permission_denied pid=6308' "$LOGFILE"; then printf yes; fi)"

	# 4. Process remaining alive after SIGKILL is recorded as unconfirmed, not killed.
	_reset_signal_mocks
	MOCK_PLATFORM="Linux"
	MOCK_UIDS="6309:${uid}"
	MOCK_UNSTOPPABLE_PIDS="6309"
	MOCK_COMMANDS="6309|/usr/bin/opencode run d-state"
	MOCK_PROCESS_LINE="6309 1 ? 614400 02:01:40 /usr/bin/opencode run d-state"
	: >"$LOGFILE"
	output=$(cmd_kill_runaways)
	assert_eq "unstoppable target receives SIGTERM and SIGKILL" $'6309\n-9 6309' "$(<"$MOCK_KILL_LOG")"
	assert_eq "unstoppable target is not counted as killed" "no" "$(if [[ "$output" == *'Killed '* ]] || grep -q 'action=kill pid=6309' "$LOGFILE"; then printf yes; else printf no; fi)"
	assert_eq "unstoppable target logs still_alive_after_sigkill" "yes" "$(if grep -q 'action=kill-unconfirmed outcome=unconfirmed detail=still_alive_after_sigkill pid=6309' "$LOGFILE"; then printf yes; fi)"

	# 5. Mixed batch: scan, status, kill count, and freed-memory totals agree strictly.
	_reset_signal_mocks
	MOCK_PLATFORM="Linux"
	MOCK_UIDS="6310:${uid} 6311:${uid} 6312:0"
	MOCK_DENIED_PIDS="6311"
	MOCK_COMMANDS="6310|/usr/bin/opencode run ok-to-kill
6311|/usr/bin/opencode run denied-to-kill
6312|/usr/bin/earlyoom --prefer opencode"
	MOCK_PROCESS_LINE="6310 1 ? 204800 02:01:40 /usr/bin/opencode run ok-to-kill
6311 1 ? 819200 02:01:40 /usr/bin/opencode run denied-to-kill
6312 1 ? 512000 10-00:00:00 /usr/bin/earlyoom --prefer opencode"
	: >"$LOGFILE"
	output=$(cmd_scan)
	assert_eq "mixed scan counts only current-user processes" "yes" "$(if [[ "$output" == *'Total: 2 processes, 1000MB RSS, 2 violation(s)'* && "$output" != *earlyoom* ]]; then printf yes; fi)"
	assert_eq "mixed status matches scan counts" "2 1000 2" "$(cmd_status | jq -r '"\(.process_count) \(.total_rss_mb) \(.violations)"')"
	output=$(cmd_kill_runaways)
	assert_eq "mixed kill frees only confirmed kill RSS" "yes" "$(if [[ "$output" == *'Killed 1 process(es), freed ~200MB'* && "$output" == *'Termination incomplete: 1 refused, 0 unconfirmed'* ]]; then printf yes; fi)"
	assert_eq "mixed kill summary logs exact counts" "yes" "$(if grep -q 'action=kill-summary killed=1 freed_mb=200 refused=1 unconfirmed=0' "$LOGFILE"; then printf yes; fi)"
	assert_eq "mixed kill never signals foreign UID 6312" "no" "$(if grep -q '6312' "$MOCK_KILL_LOG"; then printf yes; else printf no; fi)"

	MOCK_COMMANDS=""
	MOCK_UIDS=""
	_reset_signal_mocks
	return 0
}

main() {
	test_managed_worker_runtime_is_delegated
	test_managed_worker_descendant_is_delegated
	test_managed_observer_runtime_is_delegated
	test_suffixed_managed_worker_runtime_is_delegated
	test_opencode_web_service_runtime_is_delegated
	test_opencode_web_service_descendant_is_delegated
	test_opencode_web_template_service_is_delegated
	test_opencode_web_watchdog_service_is_delegated
	test_unmanaged_lookalike_remains_over_limit
	test_command_string_is_not_lineage_evidence
	test_opencode_web_scope_lookalike_remains_over_limit
	test_unavailable_cgroup_keeps_existing_behavior
	test_fresh_managed_worker_is_not_misreported
	test_kill_runaways_skips_managed_worker
	test_kill_runaways_skips_opencode_web_service
	test_kill_runaways_skips_opencode_web_watchdog
	test_kill_runaways_keeps_unmanaged_cleanup
	test_status_matches_kill_exemption
	test_linux_opencode_server_unit_is_delegated
	test_macos_opencode_server_lineage_is_delegated
	test_macos_unrelated_or_missing_server_job_stays_over
	test_macos_chat_agent_age_not_rss
	test_macos_desktop_bundle_processes_are_delegated
	test_macos_desktop_cli_only_serve_is_delegated
	test_desktop_argv_text_is_not_ownership_evidence
	test_kill_runaways_desktop_runtime_skipped_rss_enforced
	test_bounded_operation_supervisor_runtime_and_rss
	test_buzz_acp_runtime_delegated_rss_enforced
	test_stale_bounded_operation_supervisor_reaping
	test_command_basename_handles_spaced_paths
	test_registered_v2_service
	test_linux_opencode_desktop_and_launcher_protection
	test_adaptive_rss_limits_and_setup_policy
	test_v2_service_restart_systemd_scope
	test_linux_custom_user_systemd_opencode_server
	test_linux_custom_user_systemd_opencode_server_rejects_lookalikes
	test_uid_boundary_and_list_ai_processes
	test_signal_confirmed_exit_and_pid_reuse
	test_signal_denied_unstoppable_and_mixed_accounting

	printf '\n%s/%s tests passed.\n' "$((TESTS_RUN - TESTS_FAILED))" "$TESTS_RUN"
	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
