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
MOCK_PLATFORM="Linux"
MOCK_EXECUTABLE_PATH=""
MOCK_COMMAND=""
MOCK_COMMANDS=""
MOCK_LAUNCHD_PID=""
MOCK_SERVICE_UID="$(id -u)"
MOCK_PTY_UID="$(id -u)"
MOCK_PTY_IMAGE=""
# Space-separated "pid:uid" overrides for ps -o uid= lookups.
MOCK_UIDS=""
# Space-separated "pid:ppid" pairs for the lineage walk.
MOCK_PARENTS=""
MOCK_CHILDREN=""
MOCK_CHILD_STATUS=1
MOCK_V2_IDLE=1
MOCK_V2_RESTART_LOG="${TEST_ROOT}/v2-restart.log"
DESKTOP_CLI="/Users/test/Library/Application Support/ai.opencode.desktop/cli/2.0.24/opencode-cli"

ps() {
	if [[ "$*" == '-o uid= -p 5101' ]]; then
		printf '%s\n' "$MOCK_SERVICE_UID"
		return 0
	fi
	if [[ "$*" == '-o uid= -p 5102' ]]; then
		printf '%s\n' "$MOCK_PTY_UID"
		return 0
	fi
	if [[ "${1:-}" == "-o" && "${2:-}" == "uid=" && "${3:-}" == "-p" && -n "${4:-}" && -n "$MOCK_UIDS" ]]; then
		local pair=""
		for pair in $MOCK_UIDS; do
			if [[ "${pair%%:*}" == "$4" ]]; then
				printf '%s\n' "${pair#*:}"
				return 0
			fi
		done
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
	printf '%s' "$MOCK_COMMAND"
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
	printf '%s\n' "$*" >>"$MOCK_KILL_LOG"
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
	output=$(cmd_kill_runaways)
	assert_eq "$platform PTY RSS enforced" yes "$(if [[ "$output" == *'RSS '* && -s "$MOCK_KILL_LOG" ]]; then printf yes; fi)"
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
	: >"$LOGFILE"
	MOCK_PROCESS_LINE="5101 1 ? 3000000 00:05:00 $binary run"
	MOCK_PROCESS_AGE=300
	output=$(cmd_kill_runaways)
	assert_eq "$platform unregistered opencode.exe over RSS killed" "yes" "$(if [[ -s "$MOCK_KILL_LOG" ]]; then printf yes; fi)"
	assert_eq "$platform unregistered opencode.exe attributed as ai-runtime" "yes" "$(if grep -q 'action=kill pid=5101 .*class=ai-runtime cmd=opencode.exe' "$LOGFILE"; then printf yes; fi)"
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
	output=$(cmd_kill_runaways)
	assert_eq "Linux desktop over RSS limit remains kill-eligible" "yes" "$(if [[ "$output" == *"Killing PID 5202"* && "$(<"$MOCK_KILL_LOG")" == *5202* ]]; then printf yes; fi)"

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

	printf '\n%s/%s tests passed.\n' "$((TESTS_RUN - TESTS_FAILED))" "$TESTS_RUN"
	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
