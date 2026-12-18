#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression tests for t3055 async post-dispatch housekeeping.

set -euo pipefail

TEST_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_ROOT="$(cd "${TEST_SCRIPT_DIR}/../../.." && pwd)" || exit 1

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""
LOGFILE=""
STAGE_LOG=""
ENGINE_SOURCED=0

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

_record_stage() {
	local stage_name="$1"
	if [[ "$stage_name" == "post_merge" && "${TEST_STAGE_SLEEP_ONCE:-0}" =~ ^[0-9]+$ && "${TEST_STAGE_SLEEP_ONCE:-0}" -gt 0 ]]; then
		sleep "$TEST_STAGE_SLEEP_ONCE"
		TEST_STAGE_SLEEP_ONCE=0
	fi
	printf '%s\n' "$stage_name" >>"$STAGE_LOG"
	return 0
}

_run_post_merge_review_scanner() { _record_stage "post_merge"; return 0; }
_run_pr_review_thread_response_scanner() { _record_stage "pr_review_thread_response"; return 0; }
_run_auto_decomposer_scanner() { _record_stage "auto_decomposer"; return 0; }
run_simplification_dedup_cleanup() { _record_stage "dedup_cleanup"; return 0; }
fast_fail_prune_expired() { _record_stage "fast_fail_prune"; return 0; }
_preflight_ownership_reconcile() { _record_stage "ownership_reconcile"; return 0; }

_pulse_run_optional_stage_with_timeout() {
	local stage_name="$1"
	local stage_timeout="$2"
	shift 2
	printf 'optional:%s:%s\n' "$stage_name" "$stage_timeout" >>"$STAGE_LOG"
	"$@"
	return 0
}

run_stage_with_timeout() {
	local stage_name="$1"
	local stage_timeout="$2"
	shift 2
	printf 'stage:%s:%s\n' "$stage_name" "$stage_timeout" >>"$STAGE_LOG"
	"$@"
	return 0
}

install_stage_stubs() {
	_run_post_merge_review_scanner() { _record_stage "post_merge"; return 0; }
	_run_pr_review_thread_response_scanner() { _record_stage "pr_review_thread_response"; return 0; }
	_run_auto_decomposer_scanner() { _record_stage "auto_decomposer"; return 0; }
	run_simplification_dedup_cleanup() { _record_stage "dedup_cleanup"; return 0; }
	fast_fail_prune_expired() { _record_stage "fast_fail_prune"; return 0; }
	_preflight_ownership_reconcile() { _record_stage "ownership_reconcile"; return 0; }
	build_dependency_graph_cache() { _record_stage "dep_graph:${PULSE_DEP_GRAPH_FORCE_REBUILD:-0}"; return 0; }
	refresh_blocked_status_from_graph() { _record_stage "blocked_refresh"; return 0; }
	release_repaired_brief_holds() { _record_stage "brief_hold_release"; return 0; }

	_pulse_run_budget_priority_stage_with_timeout() {
		local stage_name="$1"
		local stage_timeout="$2"
		shift 2
		printf 'budget:%s:%s\n' "$stage_name" "$stage_timeout" >>"$STAGE_LOG"
		"$@"
		return 0
	}

	_pulse_run_optional_stage_with_timeout() {
		local stage_name="$1"
		local stage_timeout="$2"
		shift 2
		printf 'optional:%s:%s\n' "$stage_name" "$stage_timeout" >>"$STAGE_LOG"
		"$@"
		return 0
	}

	run_stage_with_timeout() {
		local stage_name="$1"
		local stage_timeout="$2"
		shift 2
		printf 'stage:%s:%s\n' "$stage_name" "$stage_timeout" >>"$STAGE_LOG"
		"$@"
		return 0
	}
	return 0
}

setup_test_env() {
	TEST_ROOT="$(mktemp -d -t t3055-housekeeping.XXXXXX)"
	export HOME="${TEST_ROOT}/home"
	export REPOS_JSON="${HOME}/.config/aidevops/repos.json"
	mkdir -p "${HOME}/.aidevops/logs" "${HOME}/.aidevops/cache"
	LOGFILE="${TEST_ROOT}/pulse.log"
	STAGE_LOG="${TEST_ROOT}/stages.log"
	: >"$LOGFILE"
	: >"$STAGE_LOG"
	export LOGFILE STAGE_LOG
	export PRE_RUN_STAGE_TIMEOUT=9
	export PREFLIGHT_GROUP_TIMEOUT=9
	export STOP_FLAG="${TEST_ROOT}/stop.flag"
	export _PULSE_RATE_LIMIT_CB_LOADED=1
	export AIDEVOPS_PULSE_RELEASE_RECONCILE_ENABLED=0
	if [[ "$ENGINE_SOURCED" -eq 0 ]]; then
		unset _PULSE_DISPATCH_ENGINE_LOADED
		# shellcheck disable=SC1091
		source "${REPO_ROOT}/.agents/scripts/pulse-dispatch-engine.sh"
		ENGINE_SOURCED=1
	fi
	install_stage_stubs
	return 0
}

teardown_test_env() {
	_pulse_finish_post_dispatch_housekeeping
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	TEST_ROOT=""
	LOGFILE=""
	STAGE_LOG=""
	unset TEST_STAGE_SLEEP_ONCE AIDEVOPS_PULSE_ASYNC_POST_DISPATCH_HOUSEKEEPING
	unset _PULSE_RATE_LIMIT_CB_LOADED AIDEVOPS_PULSE_RELEASE_RECONCILE_ENABLED
	return 0
}

_wait_for_housekeeping_complete() {
	local lockdir="$1"
	local attempts=0
	while [[ "$attempts" -lt 12 ]]; do
		if [[ ! -d "$lockdir" ]] && grep -q '^ownership_reconcile$' "$STAGE_LOG" 2>/dev/null; then
			return 0
		fi
		sleep 1
		attempts=$((attempts + 1))
	done
	return 1
}

test_sync_housekeeping_runs_all_stages() {
	setup_test_env
	export AIDEVOPS_PULSE_ASYNC_POST_DISPATCH_HOUSEKEEPING=0
	export TEST_STAGE_SLEEP_ONCE=2
	local start_seconds="$SECONDS" failures=0 failmsg=""
	_pulse_start_post_dispatch_housekeeping 7
	if [[ $((SECONDS - start_seconds)) -ge 2 ]]; then
		failures=$((failures + 1))
		failmsg="service-owned lane blocked admission"
	fi
	local owned_pid="${_PULSE_OWNED_HOUSEKEEPING_PID:-}"
	_pulse_start_post_dispatch_housekeeping 7
	[[ -n "$owned_pid" && "${_PULSE_OWNED_HOUSEKEEPING_PID:-}" == "$owned_pid" ]] || failures=$((failures + 1))
	printf 'dispatch_admitted\n' >>"$STAGE_LOG"
	_pulse_finish_post_dispatch_housekeeping
	[[ -z "${_PULSE_OWNED_HOUSEKEEPING_PID:-}" ]] || failures=$((failures + 1))
	local expected
	for expected in post_merge pr_review_thread_response auto_decomposer dedup_cleanup fast_fail_prune ownership_reconcile; do
		if ! grep -q "^${expected}$" "$STAGE_LOG" 2>/dev/null; then
			failures=$((failures + 1))
			failmsg="${failmsg} | missing ${expected}"
		fi
	done
	if [[ "$failures" -eq 0 ]]; then
		print_result "service-owned housekeeping overlaps admission and joins all stages" 0
	else
		print_result "service-owned housekeeping overlaps admission and joins all stages" 1 "$failmsg"
	fi
	teardown_test_env
	return 0
}

test_async_housekeeping_returns_before_slow_stage() {
	setup_test_env
	export AIDEVOPS_PULSE_ASYNC_POST_DISPATCH_HOUSEKEEPING=1
	export TEST_STAGE_SLEEP_ONCE=2
	local lockdir
	lockdir="$(_pulse_post_dispatch_housekeeping_lockdir)"
	local start_seconds="$SECONDS"
	_pulse_start_post_dispatch_housekeeping 7
	local elapsed=$((SECONDS - start_seconds))

	local failures=0 failmsg=""
	if [[ "$elapsed" -ge 2 ]]; then
		failures=$((failures + 1))
		failmsg="${failmsg} | launch blocked for ${elapsed}s"
	fi
	# GH#33256: the async child must leave the launcher's process group so a
	# launchd job teardown cannot kill it, and monitor mode must be restored.
	local child_pid="" child_pgid="" own_pgid=""
	child_pid=$(sed -n 's/.*Async post-dispatch housekeeping: launched pid=\([0-9][0-9]*\).*/\1/p' "$LOGFILE" 2>/dev/null | tail -n 1)
	own_pgid=$(ps -o pgid= -p "$$" 2>/dev/null | tr -d ' ')
	[[ -n "$child_pid" ]] && child_pgid=$(ps -o pgid= -p "$child_pid" 2>/dev/null | tr -d ' ')
	if [[ -z "$child_pgid" || -z "$own_pgid" || "$child_pgid" == "$own_pgid" ]]; then
		failures=$((failures + 1))
		failmsg="${failmsg} | child pgid=${child_pgid:-none} shares launcher pgid=${own_pgid:-none}"
	fi
	if [[ $- == *m* ]]; then
		failures=$((failures + 1))
		failmsg="${failmsg} | monitor mode left enabled"
	fi
	if ! _wait_for_housekeeping_complete "$lockdir"; then
		failures=$((failures + 1))
		failmsg="${failmsg} | async stages did not complete"
	fi
	if ! grep -q 'Async post-dispatch housekeeping: launched pid=' "$LOGFILE" 2>/dev/null; then
		failures=$((failures + 1))
		failmsg="${failmsg} | launch log missing"
	fi

	if [[ "$failures" -eq 0 ]]; then
		print_result "post-dispatch housekeeping async launch does not block pulse" 0
	else
		print_result "post-dispatch housekeeping async launch does not block pulse" 1 "$failmsg"
	fi
	teardown_test_env
	return 0
}

test_housekeeping_lock_skips_live_duplicate() {
	setup_test_env
	local lockdir
	lockdir="$(_pulse_post_dispatch_housekeeping_lockdir)"
	mkdir -p "$lockdir"
	printf '%s\n' "$$" >"${lockdir}/pid"
	_pulse_run_post_dispatch_housekeeping_stages 7

	local failures=0 failmsg=""
	if [[ -s "$STAGE_LOG" ]]; then
		failures=$((failures + 1))
		failmsg="${failmsg} | stages ran despite live lock"
	fi
	if ! grep -q 'already running' "$LOGFILE" 2>/dev/null; then
		failures=$((failures + 1))
		failmsg="${failmsg} | duplicate skip log missing"
	fi

	if [[ "$failures" -eq 0 ]]; then
		print_result "post-dispatch housekeeping live lock skips duplicate" 0
	else
		print_result "post-dispatch housekeeping live lock skips duplicate" 1 "$failmsg"
	fi
	teardown_test_env
	return 0
}

# The lock names the shell that runs housekeeping, also on Bash 3.2 where $$
# is the cycle PID inside the async subshell. Only the async run writes
# async-pid, the marker pulse-lifecycle-helper.sh uses to keep it out of the
# main-cycle PID set; a synchronous run is the cycle itself.
test_housekeeping_lock_records_executing_shell() {
	setup_test_env
	local lockdir child_pid="" recorded="" marker="" failures=0 failmsg=""
	lockdir="$(_pulse_post_dispatch_housekeeping_lockdir)"
	(
		_PULSE_HOUSEKEEPING_ASYNC=1
		_pulse_acquire_post_dispatch_housekeeping_lock "$lockdir" || exit 1
		exit 0
	) &
	child_pid=$!
	if ! wait "$child_pid"; then
		failures=$((failures + 1))
		failmsg="${failmsg} | async lock not acquired"
	fi
	read -r recorded <"${lockdir}/pid" 2>/dev/null || recorded=""
	read -r marker <"${lockdir}/async-pid" 2>/dev/null || marker=""
	if [[ "$recorded" != "$child_pid" ]]; then
		failures=$((failures + 1))
		failmsg="${failmsg} | pid=${recorded:-none}, async subshell=${child_pid}"
	fi
	if [[ "$marker" != "$child_pid" ]]; then
		failures=$((failures + 1))
		failmsg="${failmsg} | async-pid=${marker:-none}, async subshell=${child_pid}"
	fi
	_pulse_release_post_dispatch_housekeeping_lock "$lockdir"

	if ! _pulse_acquire_post_dispatch_housekeeping_lock "$lockdir"; then
		failures=$((failures + 1))
		failmsg="${failmsg} | synchronous lock not acquired"
	fi
	read -r recorded <"${lockdir}/pid" 2>/dev/null || recorded=""
	if [[ "$recorded" != "$$" ]]; then
		failures=$((failures + 1))
		failmsg="${failmsg} | synchronous pid=${recorded:-none}, cycle=$$"
	fi
	if [[ -e "${lockdir}/async-pid" ]]; then
		failures=$((failures + 1))
		failmsg="${failmsg} | synchronous run wrote async-pid"
	fi
	_pulse_release_post_dispatch_housekeeping_lock "$lockdir"

	if [[ "$failures" -eq 0 ]]; then
		print_result "post-dispatch housekeeping lock records the executing shell" 0
	else
		print_result "post-dispatch housekeeping lock records the executing shell" 1 "$failmsg"
	fi
	teardown_test_env
	return 0
}

_catchup_stages() {
	grep -E '^(dep_graph:|blocked_refresh$|brief_hold_release$|ownership_reconcile$)' "$STAGE_LOG" 2>/dev/null | tr '\n' ' '
	return 0
}

# GH#33246: starved blocked-status maintenance catches up in the async lane.
test_housekeeping_blocker_refresh_catchup() {
	setup_test_env
	export DEP_GRAPH_CACHE_FILE="${TEST_ROOT}/dep-graph-cache.json"
	local failures=0 failmsg="" got=""

	printf '{}\n' >"$DEP_GRAPH_CACHE_FILE"
	touch -t 202601010000 "$DEP_GRAPH_CACHE_FILE"
	_pulse_run_post_dispatch_housekeeping_stages 7
	got=$(_catchup_stages)
	# GH#34287: the cheap terminal reconcile runs before the slow catch-up.
	if [[ "$got" != "ownership_reconcile dep_graph:1 blocked_refresh brief_hold_release " ]]; then
		failures=$((failures + 1))
		failmsg="${failmsg} | stale cache order: ${got}"
	fi
	# Recovery retains priority over optional scans inside the separate lane.
	local recovery_order=""
	recovery_order=$(grep -E '^(ownership_reconcile|dep_graph:1|blocked_refresh|brief_hold_release|post_merge)$' "$STAGE_LOG" | tr '\n' ' ')
	if [[ "$recovery_order" != "ownership_reconcile dep_graph:1 blocked_refresh brief_hold_release post_merge " ]]; then
		failures=$((failures + 1))
		failmsg="${failmsg} | optional scan precedes recovery: ${recovery_order}"
	fi

	: >"$STAGE_LOG"
	touch "$DEP_GRAPH_CACHE_FILE"
	_pulse_run_post_dispatch_housekeeping_stages 7
	got=$(_catchup_stages)
	if [[ "$got" != "ownership_reconcile brief_hold_release " ]]; then
		failures=$((failures + 1))
		failmsg="${failmsg} | fresh cache ran catch-up: ${got}"
	fi

	: >"$STAGE_LOG"
	rm -f "$DEP_GRAPH_CACHE_FILE"
	AIDEVOPS_PULSE_BLOCKER_REFRESH_MAX_AGE_S=0 _pulse_run_post_dispatch_housekeeping_stages 7
	got=$(_catchup_stages)
	if [[ "$got" != "ownership_reconcile brief_hold_release " ]]; then
		failures=$((failures + 1))
		failmsg="${failmsg} | disabled catch-up ran: ${got}"
	fi

	if [[ "$failures" -eq 0 ]]; then
		print_result "post-dispatch housekeeping catches up starved blocker refresh" 0
	else
		print_result "post-dispatch housekeeping catches up starved blocker refresh" 1 "$failmsg"
	fi
	unset DEP_GRAPH_CACHE_FILE
	teardown_test_env
	return 0
}

_dead_pid() {
	sleep 0 &
	local pid=$!
	wait "$pid" 2>/dev/null || true
	printf '%s\n' "$pid"
	return 0
}

# GH#34287: a run that reclaims a killed run's lock resumes at the first
# incomplete stage; a clean complete run clears the progress state.
test_housekeeping_resumes_after_interrupted_run() {
	setup_test_env
	local lockdir state_file now failures=0 failmsg=""
	lockdir="$(_pulse_post_dispatch_housekeeping_lockdir)"
	state_file="$(_pulse_post_dispatch_housekeeping_statefile)"
	now=$(date +%s)
	mkdir -p "$lockdir"
	_dead_pid >"${lockdir}/pid"
	printf 'post_merge_scanner=%s\npr_review_thread_response=%s\nauto_decomposer_scanner=%s\n' \
		"$((now - 60))" "$((now - 30))" "$((now - 4000))" >"$state_file"

	_pulse_run_post_dispatch_housekeeping_stages 7

	local skipped
	for skipped in post_merge pr_review_thread_response; do
		if grep -q "^${skipped}$" "$STAGE_LOG" 2>/dev/null; then
			failures=$((failures + 1))
			failmsg="${failmsg} | fresh completed stage ${skipped} re-ran"
		fi
	done
	local expected
	for expected in auto_decomposer dedup_cleanup fast_fail_prune ownership_reconcile; do
		if ! grep -q "^${expected}$" "$STAGE_LOG" 2>/dev/null; then
			failures=$((failures + 1))
			failmsg="${failmsg} | incomplete or stale stage ${expected} skipped"
		fi
	done
	if ! grep -q 'reclaiming stale lock' "$LOGFILE" 2>/dev/null; then
		failures=$((failures + 1))
		failmsg="${failmsg} | stale lock not reclaimed"
	fi
	if ! grep -q 'resume — skipping post_merge_scanner' "$LOGFILE" 2>/dev/null; then
		failures=$((failures + 1))
		failmsg="${failmsg} | resume skip log missing"
	fi
	if [[ -e "$state_file" ]]; then
		failures=$((failures + 1))
		failmsg="${failmsg} | complete run left progress state"
	fi

	# Resume disabled: every stage runs despite fresh state.
	: >"$STAGE_LOG"
	printf 'post_merge_scanner=%s\n' "$now" >"$state_file"
	AIDEVOPS_PULSE_HOUSEKEEPING_RESUME_WINDOW_S=0 _pulse_run_post_dispatch_housekeeping_stages 7
	if ! grep -q '^post_merge$' "$STAGE_LOG" 2>/dev/null; then
		failures=$((failures + 1))
		failmsg="${failmsg} | disabled resume skipped post_merge"
	fi

	if [[ "$failures" -eq 0 ]]; then
		print_result "post-dispatch housekeeping resumes at first incomplete stage" 0
	else
		print_result "post-dispatch housekeeping resumes at first incomplete stage" 1 "$failmsg"
	fi
	teardown_test_env
	return 0
}

_stage_rc_143() { return 143; }
_stage_rc_1() { return 1; }

# GH#34287: a stage killed by a signal is not recorded as complete.
test_housekeeping_signal_killed_stage_not_recorded() {
	setup_test_env
	local state_file failures=0 failmsg=""
	state_file="$(_pulse_post_dispatch_housekeeping_statefile)"
	if _pulse_run_resumable_housekeeping_stage "killed_stage" "$state_file" _stage_rc_143; then
		failures=$((failures + 1))
	fi
	if _pulse_run_resumable_housekeeping_stage "failed_stage" "$state_file" _stage_rc_1; then
		failures=$((failures + 1))
	fi
	if grep -q '^killed_stage=' "$state_file" 2>/dev/null; then
		failures=$((failures + 1))
		failmsg="${failmsg} | signal-killed stage recorded"
	fi
	if grep -q '^failed_stage=' "$state_file" 2>/dev/null; then
		failures=$((failures + 1))
		failmsg="${failmsg} | failed stage recorded as complete"
	fi
	if [[ "$failures" -eq 0 ]]; then
		print_result "post-dispatch housekeeping does not record signal-killed stages" 0
	else
		print_result "post-dispatch housekeeping does not record signal-killed stages" 1 "$failmsg"
	fi
	teardown_test_env
	return 0
}

# GH#34287: SIGTERM (deploy reconciliation) is attributed in pulse.log.
test_async_housekeeping_logs_termination() {
	setup_test_env
	export AIDEVOPS_PULSE_ASYNC_POST_DISPATCH_HOUSEKEEPING=1
	export TEST_STAGE_SLEEP_ONCE=2
	local failures=0 failmsg="" child_pid="" attempts=0
	_pulse_start_post_dispatch_housekeeping 7
	child_pid=$(sed -n 's/.*Async post-dispatch housekeeping: launched pid=\([0-9][0-9]*\).*/\1/p' "$LOGFILE" 2>/dev/null | tail -n 1)
	while [[ "$attempts" -lt 20 ]] && ! grep -q '^optional:post_merge_scanner:' "$STAGE_LOG" 2>/dev/null; do
		sleep 0.25
		attempts=$((attempts + 1))
	done
	if [[ -n "$child_pid" ]]; then
		kill -TERM "$child_pid" 2>/dev/null || true
	fi
	attempts=0
	while [[ "$attempts" -lt 12 ]] && ! grep -q 'terminated by SIGTERM' "$LOGFILE" 2>/dev/null; do
		sleep 1
		attempts=$((attempts + 1))
	done
	if ! grep -q 'Async post-dispatch housekeeping: terminated by SIGTERM during post_merge_scanner' "$LOGFILE" 2>/dev/null; then
		failures=$((failures + 1))
		failmsg="${failmsg} | termination log missing: $(grep -o 'terminated by.*' "$LOGFILE" 2>/dev/null | tr '\n' ' ')"
	fi
	if grep -q 'Async post-dispatch housekeeping: complete' "$LOGFILE" 2>/dev/null; then
		failures=$((failures + 1))
		failmsg="${failmsg} | killed run reported complete"
	fi
	if [[ "$failures" -eq 0 ]]; then
		print_result "post-dispatch housekeeping logs SIGTERM with active stage" 0
	else
		print_result "post-dispatch housekeeping logs SIGTERM with active stage" 1 "$failmsg"
	fi
	teardown_test_env
	return 0
}

# Exercise the complete maintenance path, not only the checkpoint helper.
# Failed, timed-out and budget-deferred work must resume without rerunning
# successful independent stages or carrying a deferral into the next stage.
test_housekeeping_retries_incomplete_stages() {
	local mode
	for mode in failure timeout deferred; do
		setup_test_env
		local state_file failures=0
		state_file="$(_pulse_post_dispatch_housekeeping_statefile)"
		_pulse_run_optional_stage_with_timeout() {
			local stage_name="$1"
			shift 2
			if [[ "$stage_name" == "post_merge_scanner" ]]; then
				case "$mode" in
				failure) return 1 ;;
				timeout) return 124 ;;
				deferred) _PULSE_BUDGET_STAGE_DEFERRED=1; return 0 ;;
				esac
			fi
			"$@"
			return 0
		}
		_pulse_run_post_dispatch_housekeeping_stages 7
		[[ -f "$state_file" ]] || failures=$((failures + 1))
		if grep -q '^post_merge_scanner=' "$state_file" 2>/dev/null; then
			failures=$((failures + 1))
		fi
		grep -q '^pr_review_thread_response=' "$state_file" || failures=$((failures + 1))
		if grep -q 'housekeeping: complete$' "$LOGFILE"; then
			failures=$((failures + 1))
		fi
		: >"$STAGE_LOG"
		install_stage_stubs
		_pulse_run_post_dispatch_housekeeping_stages 7
		grep -q '^post_merge$' "$STAGE_LOG" || failures=$((failures + 1))
		if grep -q '^pr_review_thread_response$' "$STAGE_LOG"; then
			failures=$((failures + 1))
		fi
		[[ ! -e "$state_file" ]] || failures=$((failures + 1))
		print_result "housekeeping resumes ${mode} without repeating successful stages" "$failures"
		teardown_test_env
	done
	return 0
}

# A no-op catch-up checkpoint must not suppress recovery when its cache ages
# or disappears before an interrupted housekeeping run resumes.
test_blocker_catchup_checkpoint_rechecks_cache() {
	local cache_state
	for cache_state in fresh stale missing incomplete; do
		setup_test_env
		local failures=0 state_file got="" expected="ownership_reconcile "
		local DEP_GRAPH_CACHE_FILE="${TEST_ROOT}/dep-graph-cache.json"
		local AIDEVOPS_PULSE_BLOCKER_REFRESH_MAX_AGE_S=1800
		state_file="$(_pulse_post_dispatch_housekeeping_statefile)"
		printf '{}\n' >"$DEP_GRAPH_CACHE_FILE"
		_pulse_run_resumable_housekeeping_stage "blocker_refresh_catchup" "$state_file" \
			_pulse_run_blocker_refresh_catchup 7
		grep -q '^blocker_refresh_catchup=' "$state_file" || failures=$((failures + 1))
		[[ ! -s "$STAGE_LOG" ]] || failures=$((failures + 1))
		case "$cache_state" in
		stale) touch -t 202601010000 "$DEP_GRAPH_CACHE_FILE" ;;
		missing) rm -f "$DEP_GRAPH_CACHE_FILE" ;;
		incomplete) printf '{"rebuild_complete":false,"repos":{}}\n' >"$DEP_GRAPH_CACHE_FILE" ;;
		esac
		_pulse_run_post_dispatch_housekeeping_stages 7
		got=$(_catchup_stages)
		if [[ "$cache_state" != "fresh" ]]; then
			expected="${expected}dep_graph:1 blocked_refresh brief_hold_release "
		else
			expected="${expected}brief_hold_release "
			grep -q 'resume — skipping blocker_refresh_catchup' "$LOGFILE" || failures=$((failures + 1))
		fi
		[[ "$got" == "$expected" ]] || failures=$((failures + 1))
		[[ ! -e "$state_file" ]] || failures=$((failures + 1))
		print_result "blocker catch-up checkpoint rechecks ${cache_state} cache" "$failures" "$got"
		teardown_test_env
	done
	return 0
}

# Rebuilding writes a fresh cache before recovery completes. Even with an old
# successful checkpoint, failed/deferred/interrupted downstream work must retry.
test_blocker_catchup_resumes_pending_recovery() {
	local failed_stage mode
	for failed_stage in refresh_blocked_status_from_graph release_repaired_brief_holds; do
		for mode in failure deferred interrupted; do
			setup_test_env
			local failures=0 state_file pending_file got=""
			local DEP_GRAPH_CACHE_FILE="${TEST_ROOT}/dep-graph-cache.json"
			local AIDEVOPS_PULSE_BLOCKER_REFRESH_MAX_AGE_S=1800
			state_file="$(_pulse_post_dispatch_housekeeping_statefile)"
			pending_file="${state_file}.blocker-refresh-pending"
			_pulse_housekeeping_mark_stage_done "blocker_refresh_catchup" "$state_file"
			build_dependency_graph_cache() {
				[[ -f "$pending_file" ]] || return 1
				jq -n --argjson now "$(date +%s)" '{repos:{"owner/repo":{built_at:$now}}}' >"$DEP_GRAPH_CACHE_FILE"
				return 0
			}
			_pulse_run_budget_priority_stage_with_timeout() {
				local stage_name="$1"
				shift 2
				if [[ "$stage_name" == "$failed_stage" ]]; then
					case "$mode" in
					failure) return 1 ;;
					deferred) _PULSE_BUDGET_STAGE_DEFERRED=1; return 0 ;;
					interrupted) exit 143 ;;
					esac
				fi
				"$@" || return 1
				return 0
			}
			if ( _pulse_run_resumable_housekeeping_stage "blocker_refresh_catchup" "$state_file" \
				_pulse_run_blocker_refresh_catchup 7 ); then
				failures=$((failures + 1))
			fi
			[[ -f "$DEP_GRAPH_CACHE_FILE" && -f "$pending_file" ]] || failures=$((failures + 1))
			: >"$STAGE_LOG"
			install_stage_stubs
			_pulse_run_post_dispatch_housekeeping_stages 7
			got=$(_catchup_stages)
			if [[ "$failed_stage" == "refresh_blocked_status_from_graph" ]]; then
				[[ "$got" == "ownership_reconcile blocked_refresh brief_hold_release " ]] || failures=$((failures + 1))
			else
				[[ "$got" == "ownership_reconcile brief_hold_release " ]] || failures=$((failures + 1))
			fi
			[[ ! -e "$pending_file" && ! -e "${pending_file}.stages" && ! -e "$state_file" ]] || failures=$((failures + 1))
			print_result "catch-up retries ${mode} at ${failed_stage} with a fresh cache" "$failures" "$got"
			teardown_test_env
		done
	done
	return 0
}

test_blocker_catchup_invalidates_inner_checkpoints() {
	local mode
	for mode in missing malformed empty legacy mixed_stale future expired disabled incomplete; do
		setup_test_env
		local failures=0 pending_file progress_file got=""
		local DEP_GRAPH_CACHE_FILE="${TEST_ROOT}/graph.json"
		local AIDEVOPS_PULSE_BLOCKER_REFRESH_MAX_AGE_S=1800
		local AIDEVOPS_PULSE_HOUSEKEEPING_RESUME_WINDOW_S=1800
		pending_file="$(_pulse_post_dispatch_housekeeping_statefile).blocker-refresh-pending"
		progress_file="${pending_file}.stages"
		touch "$pending_file"
		_pulse_housekeeping_mark_stage_done "build_dependency_graph_cache" "$progress_file"
		_pulse_housekeeping_mark_stage_done "refresh_blocked_status_from_graph" "$progress_file"
		jq -n --argjson now "$(date +%s)" '{repos:{fresh:{built_at:$now}}}' >"$DEP_GRAPH_CACHE_FILE"
		case "$mode" in
		missing) rm -f "$DEP_GRAPH_CACHE_FILE" ;;
		malformed) printf 'invalid\n' >"$DEP_GRAPH_CACHE_FILE" ;;
		empty) printf '{"repos":{}}\n' >"$DEP_GRAPH_CACHE_FILE" ;;
		legacy) printf '{"repos":{"legacy":{}}}\n' >"$DEP_GRAPH_CACHE_FILE" ;;
		incomplete) jq -n --argjson now "$(date +%s)" '{rebuild_complete:false,repos:{fresh:{built_at:$now}}}' >"$DEP_GRAPH_CACHE_FILE" ;;
		mixed_stale) jq -n --argjson now "$(date +%s)" '{repos:{fresh:{built_at:$now},stale:{built_at:1}}}' >"$DEP_GRAPH_CACHE_FILE" ;;
		future) jq -n --argjson now "$(date +%s)" '{repos:{future:{built_at:($now+3600)}}}' >"$DEP_GRAPH_CACHE_FILE" ;;
		expired)
			printf 'build_dependency_graph_cache=1\n' >"$progress_file"
			_pulse_housekeeping_mark_stage_done "refresh_blocked_status_from_graph" "$progress_file"
			;;
		disabled) AIDEVOPS_PULSE_HOUSEKEEPING_RESUME_WINDOW_S=0 ;;
		esac
		_pulse_run_blocker_refresh_catchup 7
		got=$(_catchup_stages)
		[[ "$got" == "dep_graph:1 blocked_refresh brief_hold_release " ]] || failures=$((failures + 1))
		[[ ! -e "$pending_file" && ! -e "$progress_file" ]] || failures=$((failures + 1))
		print_result "catch-up invalidates ${mode} inner checkpoints" "$failures" "$got"
		teardown_test_env
	done
	return 0
}

test_blocker_catchup_stops_after_failed_prerequisite() {
	local mode
	for mode in failure deferred; do
		setup_test_env
		local failures=0
		local DEP_GRAPH_CACHE_FILE="${TEST_ROOT}/missing-graph.json"
		local AIDEVOPS_PULSE_BLOCKER_REFRESH_MAX_AGE_S=1800
		_pulse_run_budget_priority_stage_with_timeout() {
			local stage_name="$1"
			shift 2
			if [[ "$stage_name" == "build_dependency_graph_cache" ]]; then
				if [[ "$mode" == "deferred" ]]; then
					_PULSE_BUDGET_STAGE_DEFERRED=1
					return 0
				fi
				return 1
			fi
			"$@"
			return 0
		}
		if _pulse_run_blocker_refresh_catchup 7; then
			failures=$((failures + 1))
		fi
		if grep -Eq '^(blocked_refresh|brief_hold_release)$' "$STAGE_LOG"; then
			failures=$((failures + 1))
		fi
		print_result "blocker catch-up stops after ${mode} prerequisite" "$failures"
		unset _PULSE_BUDGET_STAGE_DEFERRED
		teardown_test_env
	done
	return 0
}

test_pre_dispatch_blocker_refresh_admission() {
	local mode
	for mode in missing pending fresh async disabled locked; do
		setup_test_env
		local DEP_GRAPH_CACHE_FILE="${TEST_ROOT}/graph.json"
		local AIDEVOPS_PULSE_ASYNC_POST_DISPATCH_HOUSEKEEPING=0
		local AIDEVOPS_PULSE_BLOCKER_REFRESH_MAX_AGE_S=1800
		local lockdir="" pending_file="" failures=0
		lockdir="$(_pulse_post_dispatch_housekeeping_lockdir)"
		pending_file="$(_pulse_post_dispatch_housekeeping_statefile).blocker-refresh-pending"
		case "$mode" in
		missing) : ;;
		pending)
			touch "$DEP_GRAPH_CACHE_FILE" "$pending_file"
			;;
		fresh) touch "$DEP_GRAPH_CACHE_FILE" ;;
		async) AIDEVOPS_PULSE_ASYNC_POST_DISPATCH_HOUSEKEEPING=1 ;;
		disabled) AIDEVOPS_PULSE_BLOCKER_REFRESH_MAX_AGE_S=0 ;;
		locked) _pulse_acquire_post_dispatch_housekeeping_lock "$lockdir" ;;
		esac
		_pulse_run_pre_dispatch_blocker_refresh 600
		[[ ! -s "$STAGE_LOG" ]] || failures=$((failures + 1))
		[[ "$mode" != "locked" || -d "$lockdir" ]] || failures=$((failures + 1))
		[[ "$mode" != "pending" || -f "$pending_file" ]] || failures=$((failures + 1))
		print_result "recovery stays off admission path: ${mode}" "$failures"
		teardown_test_env
	done
	return 0
}

test_pre_dispatch_blocker_refresh_cycle_reserve() {
	setup_test_env
	local failures=0
	# Use the production watchdog and clock inside a subshell; all maintenance
	# commands remain the existing local stage stubs, with no GitHub operations.
	if ! (
		unset _PULSE_WATCHDOG_LOADED
		# shellcheck disable=SC1091
		source "${REPO_ROOT}/.agents/scripts/pulse-watchdog.sh"
		local DEP_GRAPH_CACHE_FILE="${TEST_ROOT}/graph.json"
		local AIDEVOPS_PULSE_ASYNC_POST_DISPATCH_HOUSEKEEPING=0
		local AIDEVOPS_PULSE_BLOCKER_REFRESH_MAX_AGE_S=1800
		local AIDEVOPS_PULSE_STAGE_CYCLE_CLAMP=1
		local PULSE_STALE_THRESHOLD=1800 PULSE_LOCK_MAX_AGE_S=1800
		local _PULSE_MAIN_DISPATCH_RESERVE_S=900
		local PULSE_HOUSEKEEPING_BUDGET_SECONDS=300
		local PULSE_HOUSEKEEPING_OWNERSHIP_BUDGET_SECONDS=600
		local PULSE_START_EPOCH="" now=""
		now=$(date +%s)
		# Reproduce late admission: dispatch already spent the available slice.
		PULSE_START_EPOCH=$((now - 1100))
		_pulse_start_post_dispatch_housekeeping 7
		_pulse_finish_post_dispatch_housekeeping
		grep -q '^dep_graph:1$' "$STAGE_LOG" || exit 1
		grep -q '^brief_hold_release$' "$STAGE_LOG" || exit 1
		# Scanner lane (300s) plus the caller-capped ownership allowance (7s).
		grep -q 'Stage start: post_dispatch_housekeeping (timeout 307s)' "$LOGFILE" || exit 1
		[[ "$_PULSE_MAIN_DISPATCH_RESERVE_S" == "900" && "$AIDEVOPS_PULSE_STAGE_CYCLE_CLAMP" == "1" ]] || exit 1
	); then
		failures=1
	fi
	print_result "background recovery has its own budget without changing dispatch reserves" "$failures"
	teardown_test_env
	return 0
}

test_housekeeping_weighted_timeouts() {
	setup_test_env
	local failures=0
	if ! (
		local AIDEVOPS_PULSE_ASYNC_POST_DISPATCH_HOUSEKEEPING=0
		local AIDEVOPS_PULSE_BLOCKER_REFRESH_MAX_AGE_S=1800
		local PULSE_HOUSEKEEPING_BUDGET_SECONDS=300
		local PULSE_HOUSEKEEPING_OWNERSHIP_BUDGET_SECONDS=600
		local PULSE_CACHE_PRIME_TIMEOUT=300
		local DEP_GRAPH_CACHE_FILE="${TEST_ROOT}/graph.json"
		_pulse_prime_caches_if_stale() { _record_stage "cache_prime"; return 0; }
		_pulse_start_post_dispatch_housekeeping 600
		_pulse_finish_post_dispatch_housekeeping
		# Batch stages must not inherit the cheap 12s scanner ceiling. The outer
		# lane still bounds total runtime and preserves completed checkpoints.
		# GH#37549: ownership reconcile is not a scanner share; it gets its own
		# allowance on top of the scanner lane instead of the 12s slice.
		grep -q '^stage:post_dispatch_housekeeping:900$' "$STAGE_LOG" || exit 1
		grep -q '^stage:preflight_ownership_reconcile:600$' "$STAGE_LOG" || exit 1
		grep -q '^budget:build_dependency_graph_cache:72$' "$STAGE_LOG" || exit 1
		grep -q '^optional:cache_prime:72$' "$STAGE_LOG" || exit 1
		grep -q '^budget:refresh_blocked_status_from_graph:72$' "$STAGE_LOG" || exit 1
		grep -q '^optional:auto_decomposer_scanner:72$' "$STAGE_LOG" || exit 1
		# GH#38204: post-merge per-repo setup outlives the cheap slice.
		grep -q '^optional:post_merge_scanner:72$' "$STAGE_LOG" || exit 1
		# GH#38489: trigger revisit searches and decides; the slice killed it.
		grep -q '^optional:trigger_revisit:72$' "$STAGE_LOG" || exit 1
		# GH#43295: review-thread scan + dispatch outlives the 12s cheap slice.
		grep -q '^optional:pr_review_thread_response:72$' "$STAGE_LOG" || exit 1
		# Explicit caller and cache-prime ceilings must still win.
		PULSE_CACHE_PRIME_TIMEOUT=3
		_pulse_start_post_dispatch_housekeeping 7
		_pulse_finish_post_dispatch_housekeeping
		grep -q '^budget:build_dependency_graph_cache:7$' "$STAGE_LOG" || exit 1
		grep -q '^budget:refresh_blocked_status_from_graph:7$' "$STAGE_LOG" || exit 1
		grep -q '^optional:auto_decomposer_scanner:7$' "$STAGE_LOG" || exit 1
		grep -q '^optional:post_merge_scanner:7$' "$STAGE_LOG" || exit 1
		grep -q '^optional:trigger_revisit:7$' "$STAGE_LOG" || exit 1
		grep -q '^optional:pr_review_thread_response:7$' "$STAGE_LOG" || exit 1
		grep -q '^optional:cache_prime:3$' "$STAGE_LOG" || exit 1
		grep -q '^stage:preflight_ownership_reconcile:7$' "$STAGE_LOG" || exit 1
		grep -q '^stage:post_dispatch_housekeeping:307$' "$STAGE_LOG" || exit 1
	); then
		failures=1
	fi
	print_result "batch housekeeping ceilings preserve caller and total lane limits" "$failures"
	teardown_test_env
	return 0
}

test_service_owned_lane_timeout_resumes() {
	setup_test_env
	local failures=0
	if ! (
		unset _WORKER_LIFECYCLE_COMMON_LOADED
		# shellcheck disable=SC1091
		source "${REPO_ROOT}/.agents/scripts/worker-lifecycle-common.sh"
		unset _PULSE_WATCHDOG_LOADED
		# shellcheck disable=SC1091
		source "${REPO_ROOT}/.agents/scripts/pulse-watchdog.sh"
		local AIDEVOPS_PULSE_ASYNC_POST_DISPATCH_HOUSEKEEPING=0
		local PULSE_HOUSEKEEPING_BUDGET_SECONDS=4
		local PULSE_HOUSEKEEPING_OWNERSHIP_BUDGET_SECONDS=1
		local TEST_STAGE_SLEEP_ONCE=10
		local state_file="" start_seconds="$SECONDS"
		state_file="$(_pulse_post_dispatch_housekeeping_statefile)"
		_pulse_start_post_dispatch_housekeeping 30
		local supervisor_pid="$_PULSE_OWNED_HOUSEKEEPING_PID" marker="" lock_owner="" lockdir=""
		lockdir="$(_pulse_post_dispatch_housekeeping_lockdir)"
		_pulse_finish_post_dispatch_housekeeping
		[[ $((SECONDS - start_seconds)) -lt 10 ]] || exit 1
		read -r marker <"${lockdir}/async-pid" || exit 1
		read -r lock_owner <"${lockdir}/pid" || exit 1
		[[ "$marker" == "$supervisor_pid" && "$marker" != "$lock_owner" ]] || exit 1
		grep -q 'Stage timeout: post_dispatch_housekeeping' "$LOGFILE" || exit 1
		grep -q '^preflight_ownership_reconcile=' "$state_file" || exit 1
		if grep -q '^post_merge_scanner=' "$state_file"; then exit 1; fi
		# The dead-owner lock is reclaimed and successful stages are reused.
		# A repeatedly slow scanner must still let later stages and cache prime
		# finish within the lane, rather than consuming its whole budget again.
		_pulse_run_optional_stage_with_timeout() { run_stage_with_timeout "$@"; return $?; }
		_pulse_prime_caches_if_stale() { _record_stage "cache_prime"; return 0; }
		PULSE_HOUSEKEEPING_BUDGET_SECONDS=30
		_pulse_start_post_dispatch_housekeeping 7
		_pulse_finish_post_dispatch_housekeeping
		grep -q '^pr_review_thread_response=' "$state_file" || exit 1
		grep -q '^cache_prime=' "$state_file" || exit 1
		if grep -q '^post_merge_scanner=' "$state_file"; then exit 1; fi
		TEST_STAGE_SLEEP_ONCE=0
		_pulse_start_post_dispatch_housekeeping 7
		_pulse_finish_post_dispatch_housekeeping
		grep -q '^post_merge$' "$STAGE_LOG" || exit 1
		[[ ! -f "$state_file" ]] || exit 1
	); then
		failures=1
	fi
	print_result "service-owned lane times out and resumes checkpoints" "$failures"
	teardown_test_env
	return 0
}

# GH#38489: the trigger-revisit helper's own deadline lands before the stage
# kill, so a long pass exits cleanly; a smaller explicit budget still wins.
test_trigger_revisit_budget_below_stage_timeout() {
	setup_test_env
	local failures=0
	if ! (
		SCRIPT_DIR="${TEST_ROOT}/bin"
		REPOS_JSON="${TEST_ROOT}/repos.json"
		mkdir -p "$SCRIPT_DIR"
		printf '{}\n' >"$REPOS_JSON"
		export BUDGET_LOG="${TEST_ROOT}/budget.log"
		cat >"${SCRIPT_DIR}/terminal-blocker-trigger-revisit.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s %s\n' "$1" "${AIDEVOPS_TRIGGER_REVISIT_BUDGET_S:-}" >>"$BUDGET_LOG"
EOF
		chmod +x "${SCRIPT_DIR}/terminal-blocker-trigger-revisit.sh"
		_pulse_enabled_repo_slugs() { printf 'owner/a\nowner/b\n'; return 0; }
		get_repo_role_by_slug() { printf 'maintainer\n'; return 0; }
		_run_terminal_blocker_trigger_revisit 72
		_run_terminal_blocker_trigger_revisit 7
		AIDEVOPS_TRIGGER_REVISIT_BUDGET_S=30 _run_terminal_blocker_trigger_revisit 72
		_run_terminal_blocker_trigger_revisit
		[[ "$(tr '\n' ';' <"$BUDGET_LOG")" == 'pulse 62;pulse 1;pulse 30;pulse 240;' ]] || exit 1
	); then
		failures=1
	fi
	print_result "trigger revisit budget ends before its stage timeout" "$failures"
	teardown_test_env
	return 0
}

_register_test_release_repo() {
	mkdir -p "${TEST_ROOT}/canonical-repo/.git" "${HOME}/.config/aidevops"
	jq -cn --arg p "${TEST_ROOT}/canonical-repo" \
		'{"initialized_repos":[{"slug":"test/repo","path":$p,"pulse":true,"local_only":false}]}' \
		>"${HOME}/.config/aidevops/repos.json"
	return 0
}

# GH#42046: post-dispatch housekeeping reconciles dead post-preparation release
# lanes without touching inactive, preparing, live-executor, or fresh foreign
# lanes, handles exit 0/8/76 cleanly, and enforces cadence + no trusted intent.
test_housekeeping_reconciles_dead_release_lanes() {
	setup_test_env
	local failures=0 failmsg=""
	if ! (
		export AIDEVOPS_PULSE_RELEASE_RECONCILE_ENABLED=1
		export AIDEVOPS_PULSE_RELEASE_RECONCILE_INTERVAL_SECONDS=0
		export AIDEVOPS_PULSE_RELEASE_RECONCILE_FOREIGN_GRACE_SECONDS=600
		export AIDEVOPS_RELEASE_LANE_COORDINATED_REPO="test/repo"
		export AIDEVOPS_RELEASE_INTENT_TRUSTED="should-be-stripped"
		_register_test_release_repo
		reconcile_log="${TEST_ROOT}/release-reconcile.log"
		: >"$reconcile_log"
		lane_rc=0 lane_json="" stub_exec_state="dead" invoke_rc=0
		release_lane_read() {
			[[ "$1" == "test/repo" ]] || return 1
			_AIDEVOPS_RELEASE_LANE_JSON="$lane_json"
			return "$lane_rc"
		}
		_release_lane_executor_observe() {
			printf '{"state":"%s"}\n' "$stub_exec_state"
			return 0
		}
		_pulse_invoke_release_reconcile() {
			printf '%s:%s:%s\n' "$1" "$2" "$3" >>"$reconcile_log"
			return "$invoke_rc"
		}
		now_iso=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
		old_iso="2020-01-01T00:00:00Z"

		# No-op cases: inactive, preparing, reserved, live executor, fresh foreign executor, missing ref, cooldown.
		for noop_case in inactive preparing reserved live fresh-foreign absent cooldown; do
			lane_rc=0
			stub_exec_state="dead"
			case "$noop_case" in
			inactive) lane_json='{"active":false,"source_pr":42,"phase":"terminal","tag":"v1.2.3","terminal_receipt":"published"}' ;;
			preparing) lane_json='{"active":true,"source_pr":42,"phase":"preparing","tag":"v1.2.3","terminal_receipt":null}' ;;
			reserved) lane_json='{"active":true,"source_pr":42,"phase":"reserved","tag":null,"terminal_receipt":null}' ;;
			live)
				stub_exec_state="live"
				lane_json='{"active":true,"source_pr":42,"phase":"remote-publication","tag":"v1.2.3","terminal_receipt":null}'
				;;
			fresh-foreign)
				stub_exec_state="unknown"
				lane_json=$(jq -cn --arg ts "$now_iso" \
					'{active:true,source_pr:42,phase:"remote-publication",tag:"v1.2.3",terminal_receipt:null,updated_at:$ts}')
				;;
			absent) lane_rc=2 ;;
			cooldown) lane_rc=76 ;;
			esac
			_pulse_reconcile_dead_release_lane 45 || exit 1
		done
		[[ ! -s "$reconcile_log" ]] || { printf 'noop ran reconcile: %s\n' "$(cat "$reconcile_log")" >&2; exit 1; }
		grep -q 'Release lane reconcile: deferred by GitHub cooldown (repo=test/repo)' "$LOGFILE" || { printf 'missing read cooldown log\n' >&2; exit 1; }

		# Eligible dead lanes (remote-publication rc=8, exact-tag-deployment rc=0,
		# reconcile-required rc=76) plus stale foreign lane invoke reconcile cleanly.
		for active_case in remote-8 deploy-0 reconcile-76 stale-foreign-8; do
			lane_rc=0
			stub_exec_state="dead"
			case "$active_case" in
			remote-8)
				invoke_rc=8
				lane_json='{"active":true,"source_pr":42,"phase":"remote-publication","tag":"v1.2.3","terminal_receipt":null}'
				;;
			deploy-0)
				invoke_rc=0
				lane_json='{"active":true,"source_pr":43,"phase":"exact-tag-deployment","tag":"v1.2.4","terminal_receipt":null}'
				;;
			reconcile-76)
				invoke_rc=76
				lane_json='{"active":true,"source_pr":44,"phase":"reconcile-required","tag":"v1.2.5","terminal_receipt":null}'
				;;
			stale-foreign-8)
				stub_exec_state="unknown"
				invoke_rc=8
				lane_json=$(jq -cn --arg ts "$old_iso" \
					'{active:true,source_pr:45,phase:"remote-publication",tag:"v1.2.6",terminal_receipt:null,updated_at:$ts}')
				;;
			esac
			_pulse_reconcile_dead_release_lane 45 || { printf 'active case %s returned nonzero\n' "$active_case" >&2; exit 1; }
		done
		[[ "$(tr '\n' ';' <"$reconcile_log")" =~ ^test/repo:42:3[0-5]\;test/repo:43:3[0-5]\;test/repo:44:3[0-5]\;test/repo:45:3[0-5]\;$ ]] || { printf 'active log mismatch: %s\n' "$(tr '\n' ';' <"$reconcile_log")" >&2; exit 1; }
		grep -q 'Release lane reconcile: repo=test/repo source_pr=42 phase=remote-publication tag=v1.2.3 rc=8' "$LOGFILE" || { printf 'missing rc=8 log\n' >&2; exit 1; }
		grep -q 'Release lane reconcile: repo=test/repo source_pr=43 phase=exact-tag-deployment tag=v1.2.4 rc=0' "$LOGFILE" || { printf 'missing rc=0 log\n' >&2; exit 1; }
		grep -q 'Release lane reconcile: deferred by GitHub cooldown (repo=test/repo source_pr=44 tag=v1.2.5)' "$LOGFILE" || { printf 'missing reconcile cooldown log\n' >&2; exit 1; }

		# Sentinel cadence skips immediate repeat when interval > 0.
		AIDEVOPS_PULSE_RELEASE_RECONCILE_INTERVAL_SECONDS=300 _pulse_reconcile_dead_release_lane 45 || exit 1
		[[ "$(wc -l <"$reconcile_log" | tr -d ' ')" -eq 4 ]] || { printf 'cadence did not skip\n' >&2; exit 1; }
	); then
		failures=1
		failmsg="dead release-lane reconciliation assertions failed"
	fi
	print_result "post-dispatch housekeeping reconciles dead post-preparation release lanes safely" "$failures" "$failmsg"
	teardown_test_env
	return 0
}

test_housekeeping_release_reconcile_backoff() {
	setup_test_env
	local failures=0 failmsg=""
	if ! (
		export AIDEVOPS_PULSE_RELEASE_RECONCILE_ENABLED=1
		export AIDEVOPS_RELEASE_LANE_COORDINATED_REPO="test/repo"
		export AIDEVOPS_PULSE_RELEASE_RECONCILE_INTERVAL_SECONDS=0
		export AIDEVOPS_PULSE_RELEASE_RECONCILE_BACKOFF_BASE_SECONDS=600
		_register_test_release_repo
		local reconcile_log="${TEST_ROOT}/reconcile-backoff.log"
		local lane_json="" invoke_rc=1
		release_lane_read() {
			_AIDEVOPS_RELEASE_LANE_JSON="$lane_json"
			return 0
		}
		_release_lane_executor_observe() {
			printf '{"state":"dead"}\n'
			return 0
		}
		_pulse_invoke_release_reconcile() {
			printf '%s:%s:%s\n' "$1" "$2" "$3" >>"$reconcile_log"
			_PULSE_RELEASE_RECONCILE_ERR_EXCERPT="exact-tag-deployment failed: missing checksum"
			return "$invoke_rc"
		}
		lane_json='{"active":true,"source_pr":46,"phase":"exact-tag-deployment","tag":"v1.2.7","terminal_receipt":null}'
		_pulse_reconcile_dead_release_lane 45 || exit 1
		[[ "$(wc -l <"$reconcile_log" | tr -d ' ')" -eq 1 ]] || { printf 'first failure did not run\n' >&2; exit 1; }
		grep -q 'non-fatal rc=1.*failures=1 backoff=600s stderr="exact-tag-deployment failed: missing checksum"' "$LOGFILE" || { printf 'missing failure backoff/stderr log\n' >&2; exit 1; }
		_pulse_reconcile_dead_release_lane 45 || exit 1
		[[ "$(wc -l <"$reconcile_log" | tr -d ' ')" -eq 1 ]] || { printf 'backoff did not suppress repeat failure\n' >&2; exit 1; }
		invoke_rc=0
		lane_json='{"active":true,"source_pr":46,"phase":"exact-tag-deployment","tag":"v1.2.8","terminal_receipt":null}'
		_pulse_reconcile_dead_release_lane 45 || exit 1
		[[ "$(wc -l <"$reconcile_log" | tr -d ' ')" -eq 2 ]] || { printf 'tag change did not reset backoff\n' >&2; exit 1; }
		[[ ! -f "${HOME}/.aidevops/logs/pulse-release-lane-reconcile-backoff.state" ]] || { printf 'rc=0 did not clear backoff state\n' >&2; exit 1; }
	); then
		failures=1
		failmsg="dead release-lane reconcile failure backoff assertions failed"
	fi
	print_result "post-dispatch housekeeping backs off repeated release_lane_reconcile failures (GH#42233)" "$failures" "$failmsg"
	teardown_test_env
	return 0
}

test_housekeeping_skips_unregistered_release_repo() {
	setup_test_env
	local failures=0 failmsg=""
	if ! (
		export AIDEVOPS_PULSE_RELEASE_RECONCILE_ENABLED=1
		export AIDEVOPS_RELEASE_LANE_COORDINATED_REPO="test/repo"
		export AIDEVOPS_PULSE_RELEASE_RECONCILE_INTERVAL_SECONDS=0
		local calls_log="${TEST_ROOT}/unregistered-reconcile.log"
		: >"$calls_log"
		release_lane_read() {
			printf 'read:%s\n' "$1" >>"$calls_log"
			return 0
		}
		_release_lane_executor_observe() {
			printf '{"state":"dead"}\n'
			return 0
		}
		_pulse_invoke_release_reconcile() {
			printf 'invoke:%s\n' "$1" >>"$calls_log"
			return 0
		}
		mkdir -p "${TEST_ROOT}/canonical-repo/.git" "${HOME}/.config/aidevops"

		# 1. Missing repos.json skips without reading the remote lane.
		rm -f "${HOME}/.config/aidevops/repos.json"
		_pulse_reconcile_dead_release_lane 45 || exit 1

		# 2. Empty initialized_repos skips.
		printf '{"initialized_repos":[]}\n' >"${HOME}/.config/aidevops/repos.json"
		_pulse_reconcile_dead_release_lane 45 || exit 1

		# 3. Registered with pulse:false skips.
		jq -cn --arg p "${TEST_ROOT}/canonical-repo" \
			'{"initialized_repos":[{"slug":"test/repo","path":$p,"pulse":false,"local_only":false}]}' \
			>"${HOME}/.config/aidevops/repos.json"
		_pulse_reconcile_dead_release_lane 45 || exit 1

		# 4. Registered with local_only:true skips.
		jq -cn --arg p "${TEST_ROOT}/canonical-repo" \
			'{"initialized_repos":[{"slug":"test/repo","path":$p,"pulse":true,"local_only":true}]}' \
			>"${HOME}/.config/aidevops/repos.json"
		_pulse_reconcile_dead_release_lane 45 || exit 1

		[[ ! -s "$calls_log" ]] || { printf 'unregistered repo triggered reconcile: %s\n' "$(cat "$calls_log")" >&2; exit 1; }
	); then
		failures=1
		failmsg="unregistered release repo was not skipped"
	fi
	print_result "post-dispatch housekeeping skips release_lane_reconcile when repo is outside repos.json (GH#42833)" "$failures" "$failmsg"
	teardown_test_env
	return 0
}

test_housekeeping_release_reconcile_invocation_and_stage() {
	setup_test_env
	local failures=0 failmsg=""
	if ! (
		export AIDEVOPS_PULSE_RELEASE_RECONCILE_ENABLED=1
		export AIDEVOPS_RELEASE_INTENT_TRUSTED="should-be-stripped"
		export AIDEVOPS_MANAGED_WORKTREE_RUN_UNIT="aidevops-supervisor-pulse.service"
		# Real invocation strips AIDEVOPS_RELEASE_INTENT_TRUSTED and AIDEVOPS_MANAGED_WORKTREE_RUN_UNIT.
		unset -f _pulse_invoke_release_reconcile
		unset _PULSE_DISPATCH_ENGINE_HOUSEKEEPING_LOADED
		# shellcheck disable=SC1091
		source "${REPO_ROOT}/.agents/scripts/pulse-dispatch-engine-housekeeping.sh"
		fake_dir="${TEST_ROOT}/fake-release-bin"
		mkdir -p "$fake_dir"
		env_log="${TEST_ROOT}/reconcile-env.log"
		cat >"${fake_dir}/full-loop-release-helper.sh" <<'EOF'
#!/usr/bin/env bash
printf 'args=%s repo=%s trusted=%s unit=%s\n' "$*" "${AIDEVOPS_FULL_LOOP_REPO:-}" "${AIDEVOPS_RELEASE_INTENT_TRUSTED:-UNSET}" "${AIDEVOPS_MANAGED_WORKTREE_RUN_UNIT:-UNSET}" >>"${RECONCILE_ENV_LOG:?}"
if [[ "${RECONCILE_FAIL_STDERR:-0}" == "1" ]]; then
	printf 'reconcile error: deploy failed\n' >&2
	exit 1
fi
exit 8
EOF
		chmod +x "${fake_dir}/full-loop-release-helper.sh"
		real_rc=0
		_PULSE_DISPATCH_ENGINE_SCRIPT_DIR="$fake_dir" RECONCILE_ENV_LOG="$env_log" \
			_pulse_invoke_release_reconcile "test/repo" 42 30 || real_rc=$?
		[[ "$real_rc" -eq 8 ]] || { printf 'real invoke rc=%s expected 8\n' "$real_rc" >&2; exit 1; }
		grep -qx 'args=reconcile 42 repo=test/repo trusted=UNSET unit=UNSET' "$env_log" || { printf 'env log mismatch: %s\n' "$(cat "$env_log" 2>/dev/null || true)" >&2; exit 1; }
		fail_rc=0
		_PULSE_DISPATCH_ENGINE_SCRIPT_DIR="$fake_dir" RECONCILE_ENV_LOG="$env_log" RECONCILE_FAIL_STDERR=1 \
			_pulse_invoke_release_reconcile "test/repo" 42 30 || fail_rc=$?
		[[ "$fail_rc" -eq 1 ]] || { printf 'fail invoke rc=%s expected 1\n' "$fail_rc" >&2; exit 1; }
		[[ "${_PULSE_RELEASE_RECONCILE_ERR_EXCERPT:-}" == *"reconcile error: deploy failed"* ]] || { printf 'missing stderr excerpt: %s\n' "${_PULSE_RELEASE_RECONCILE_ERR_EXCERPT:-}" >&2; exit 1; }

		# Wired into _pulse_run_post_dispatch_housekeeping_stages as a resumable stage.
		: >"$STAGE_LOG"
		_pulse_reconcile_dead_release_lane() { _record_stage "release_lane_reconcile:$1"; return 0; }
		_pulse_run_post_dispatch_housekeeping_stages 7 45 7
		grep -q '^optional:release_lane_reconcile:45$' "$STAGE_LOG" || { printf 'missing optional stage log\n' >&2; exit 1; }
		grep -q '^release_lane_reconcile:45$' "$STAGE_LOG" || { printf 'missing stage execution log\n' >&2; exit 1; }
	); then
		failures=1
		failmsg="release-lane invocation or stage wiring failed"
	fi
	print_result "post-dispatch housekeeping strips trusted intent and wires release_lane_reconcile stage" "$failures" "$failmsg"
	teardown_test_env
	return 0
}

main() {
	test_sync_housekeeping_runs_all_stages
	test_async_housekeeping_returns_before_slow_stage
	test_housekeeping_lock_skips_live_duplicate
	test_housekeeping_lock_records_executing_shell
	test_housekeeping_blocker_refresh_catchup
	test_housekeeping_resumes_after_interrupted_run
	test_housekeeping_signal_killed_stage_not_recorded
	test_housekeeping_retries_incomplete_stages
	test_blocker_catchup_checkpoint_rechecks_cache
	test_blocker_catchup_resumes_pending_recovery
	test_blocker_catchup_invalidates_inner_checkpoints
	test_blocker_catchup_stops_after_failed_prerequisite
	test_pre_dispatch_blocker_refresh_admission
	test_pre_dispatch_blocker_refresh_cycle_reserve
	test_housekeeping_weighted_timeouts
	test_service_owned_lane_timeout_resumes
	test_trigger_revisit_budget_below_stage_timeout
	test_housekeeping_reconciles_dead_release_lanes
	test_housekeeping_release_reconcile_backoff
	test_housekeeping_skips_unregistered_release_repo
	test_housekeeping_release_reconcile_invocation_and_stage
	test_async_housekeeping_logs_termination

	printf '\n============================================\n'
	printf 'Tests run:    %d\n' "$TESTS_RUN"
	printf 'Tests failed: %d\n' "$TESTS_FAILED"
	printf '============================================\n'

	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		exit 1
	fi
	exit 0
}

main "$@"
