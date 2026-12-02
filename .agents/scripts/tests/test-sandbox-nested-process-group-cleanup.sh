#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
HELPER="${SCRIPT_DIR}/../sandbox-exec-helper.sh"
TEST_ROOT="$(mktemp -d)"
TESTS_RUN=0
TESTS_FAILED=0
SURVIVOR_PIDS=""

# shellcheck source=../sandbox-exec-helper.sh
source "$HELPER"

cleanup() {
	local cleanup_pid=""
	local cleanup_pid_file=""
	local cleanup_pgid=""
	local self_pgid=""
	self_pgid="$(ps -o pgid= -p "$$" 2>/dev/null | tr -d '[:space:]')" || self_pgid=""
	for cleanup_pid in $SURVIVOR_PIDS; do
		kill -KILL "$cleanup_pid" 2>/dev/null || true
	done
	# Independent of test progress: kill every fixture PID (and its group)
	# recorded on disk, even if the run was interrupted before the PID was
	# added to SURVIVOR_PIDS.
	for cleanup_pid_file in "$TEST_ROOT"/*.pid; do
		[[ -f "$cleanup_pid_file" ]] || continue
		cleanup_pid="$(tr -d '[:space:]' <"$cleanup_pid_file" 2>/dev/null)" || cleanup_pid=""
		[[ "$cleanup_pid" =~ ^[0-9]+$ ]] || continue
		cleanup_pgid="$(ps -o pgid= -p "$cleanup_pid" 2>/dev/null | tr -d '[:space:]')" || cleanup_pgid=""
		if [[ -n "$cleanup_pgid" && "$cleanup_pgid" == "$cleanup_pid" && "$cleanup_pgid" != "$self_pgid" ]]; then
			kill -KILL -- "-${cleanup_pid}" 2>/dev/null || true
		fi
		kill -KILL "$cleanup_pid" 2>/dev/null || true
	done
	rm -rf "$TEST_ROOT"
	return 0
}

record_result() {
	local test_name="$1"
	local test_status="$2"
	local detail="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$test_status" -eq 0 ]]; then
		printf 'PASS %s\n' "$test_name"
		return 0
	fi
	printf 'FAIL %s: %s\n' "$test_name" "$detail" >&2
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

process_is_alive() {
	local process_pid="$1"
	local process_state=""
	if ! kill -0 "$process_pid" 2>/dev/null; then
		return 1
	fi
	process_state="$(ps -o stat= -p "$process_pid" 2>/dev/null | tr -d '[:space:]')" || return 1
	[[ "$process_state" != *Z* ]]
}

wait_for_pid_file() {
	local pid_file="$1"
	local attempts=0
	while [[ ! -s "$pid_file" && "$attempts" -lt 30 ]]; do
		sleep 0.1
		attempts=$((attempts + 1))
	done
	[[ -s "$pid_file" ]]
}

wait_for_process_exit() {
	local process_pid="$1"
	local attempts=0
	while process_is_alive "$process_pid" && [[ "$attempts" -lt 30 ]]; do
		sleep 0.1
		attempts=$((attempts + 1))
	done
	! process_is_alive "$process_pid"
}

write_fixture() {
	local fixture_path="$1"
	cat >"$fixture_path" <<'FIXTURE'
#!/usr/bin/env bash
pid_file="$1"
mode="$2"
if [[ "$mode" == "sigkill" ]]; then
	printf '%s\n' "$$" >"$pid_file"
	exec sleep 30
fi
setsid bash --norc --noprofile -c '
	printf "%s\n" "$$" >"$1"
	trap "" TERM
	# Lifetime cap so a SIGKILLed test runner cannot leak this forever.
	while [[ "$SECONDS" -lt 60 ]]; do sleep 1; done
' nested-session "$pid_file" &
if [[ "$mode" == "timeout" ]]; then
	wait
else
	sleep 1
fi
FIXTURE
	chmod +x "$fixture_path"
	return 0
}

test_dead_target_identity() {
	local dead_pid=""
	local dead_token=""
	local ps_marker="${TEST_ROOT}/dead-target-ps"
	command sleep 0.01 &
	dead_pid=$!
	wait "$dead_pid"
	ps() {
		printf 'called\n' >"$ps_marker"
		return 1
	}
	dead_token="$(_sandbox_get_proc_starttime "$dead_pid")"
	unset -f ps
	if [[ -z "$dead_token" && ! -e "$ps_marker" ]]; then
		record_result "dead Linux PID returns empty identity without ps fallback" 0
	else
		record_result "dead Linux PID returns empty identity without ps fallback" 1 "unexpected token or ps call"
	fi
	return 0
}

test_primary_poll_disappearance_race() {
	local target_pid=""
	local poll_pid=""
	command sleep 30 &
	target_pid=$!
	SURVIVOR_PIDS="${SURVIVOR_PIDS} ${target_pid}"
	# Reproduce a target disappearing between kill -0 and the state read.
	# The mock lives only in the background subshell.
	(
		_sandbox_child_state() {
			_SANDBOX_CHILD_STATE=""
			return 0
		}
		_sandbox_poll_child 10800 "$target_pid" "${TEST_ROOT}/race.tsv"
	) &
	poll_pid=$!
	SURVIVOR_PIDS="${SURVIVOR_PIDS} ${poll_pid}"
	if wait_for_process_exit "$poll_pid" && wait "$poll_pid"; then
		record_result "primary poll exits on empty process state" 0
	else
		record_result "primary poll exits on empty process state" 1 "poll survived missing state"
	fi
	return 0
}

test_secondary_watchdog_exit() {
	local target_pid=""
	local watchdog_pid=""
	local target_token=""
	local token_case=""
	local marker="${TEST_ROOT}/secondary-timeout"
	command sleep 30 &
	target_pid=$!
	SURVIVOR_PIDS="${SURVIVOR_PIDS} ${target_pid}"
	target_token="$(_sandbox_get_proc_starttime "$target_pid")"
	for token_case in "" "recycled-identity"; do
		_sandbox_spawn_watchdog_bg 10800 "$target_pid" "" "$token_case" "$marker"
		watchdog_pid=$!
		SURVIVOR_PIDS="${SURVIVOR_PIDS} ${watchdog_pid}"
		if wait_for_process_exit "$watchdog_pid" && wait "$watchdog_pid" && process_is_alive "$target_pid" && [[ ! -e "$marker" ]]; then
			record_result "secondary watchdog exits without signalling for token '${token_case}'" 0
		else
			record_result "secondary watchdog exits without signalling for token '${token_case}'" 1 "watchdog survived or signalled target"
		fi
	done
	_sandbox_spawn_watchdog_bg 10800 "$target_pid" "" "$target_token" "$marker"
	watchdog_pid=$!
	SURVIVOR_PIDS="${SURVIVOR_PIDS} ${watchdog_pid}"
	# Allow the independent watcher to enter its sleep before killing only
	# the target. No parent cleanup signals this watchdog.
	sleep 0.2
	kill -KILL "$target_pid"
	wait "$target_pid" 2>/dev/null || true
	if wait_for_process_exit "$watchdog_pid" && wait "$watchdog_pid" && [[ ! -e "$marker" ]]; then
		record_result "orphan-capable secondary watchdog exits after target SIGKILL" 0
	else
		record_result "orphan-capable secondary watchdog exits after target SIGKILL" 1 "watchdog survived dead target"
	fi
	return 0
}

test_child_sigkill_helper_exit() {
	local pid_file="${TEST_ROOT}/sigkill.pid"
	local fixture_path="${TEST_ROOT}/nested-fixture.sh"
	local helper_pid=""
	local target_pid=""
	local helper_status=0
	"$HELPER" run --timeout 10800 -- "$fixture_path" "$pid_file" sigkill >/dev/null 2>&1 &
	helper_pid=$!
	SURVIVOR_PIDS="${SURVIVOR_PIDS} ${helper_pid}"
	if ! wait_for_pid_file "$pid_file"; then
		record_result "SIGKILL child exits helper promptly" 1 "child PID file missing"
		return 0
	fi
	target_pid="$(tr -d '[:space:]' <"$pid_file")"
	SURVIVOR_PIDS="${SURVIVOR_PIDS} ${target_pid}"
	kill -KILL "$target_pid"
	if wait_for_process_exit "$helper_pid"; then
		wait "$helper_pid" || helper_status=$?
		if [[ "$helper_status" -eq 137 ]]; then
			record_result "SIGKILL child exits helper promptly" 0
		else
			record_result "SIGKILL child exits helper promptly" 1 "unexpected exit ${helper_status}"
		fi
	else
		record_result "SIGKILL child exits helper promptly" 1 "helper survived 3s with timeout 10800s"
	fi
	return 0
}

test_timeout_cleanup() {
	local fixture_path="${TEST_ROOT}/nested-fixture.sh"
	local pid_file="${TEST_ROOT}/timeout.pid"
	local sandbox_status=0
	local nested_pid=""
	write_fixture "$fixture_path"
	set +e
	"$HELPER" run --timeout 2 -- "$fixture_path" "$pid_file" timeout >/dev/null 2>&1
	sandbox_status=$?
	set -e
	if ! wait_for_pid_file "$pid_file"; then
		record_result "timeout fixture records nested PID" 1 "PID file missing"
		return 0
	fi
	nested_pid="$(tr -d '[:space:]' <"$pid_file")"
	SURVIVOR_PIDS="${SURVIVOR_PIDS} ${nested_pid}"
	if [[ "$sandbox_status" -eq 124 ]] && wait_for_process_exit "$nested_pid"; then
		record_result "timeout removes nested process group" 0
	else
		record_result "timeout removes nested process group" 1 "status=${sandbox_status} pid=${nested_pid}"
	fi
	return 0
}

test_normal_exit_and_unrelated_process() {
	local fixture_path="${TEST_ROOT}/nested-fixture.sh"
	local pid_file="${TEST_ROOT}/normal.pid"
	local sandbox_status=0
	local nested_pid=""
	local unrelated_pid=""
	sleep 30 &
	unrelated_pid=$!
	SURVIVOR_PIDS="${SURVIVOR_PIDS} ${unrelated_pid}"
	set +e
	"$HELPER" run --timeout 5 -- "$fixture_path" "$pid_file" normal >/dev/null 2>&1
	sandbox_status=$?
	set -e
	if ! wait_for_pid_file "$pid_file"; then
		record_result "normal fixture records nested PID" 1 "PID file missing"
		return 0
	fi
	nested_pid="$(tr -d '[:space:]' <"$pid_file")"
	SURVIVOR_PIDS="${SURVIVOR_PIDS} ${nested_pid}"
	if [[ "$sandbox_status" -eq 0 ]] && wait_for_process_exit "$nested_pid"; then
		record_result "normal exit removes nested process group" 0
	else
		record_result "normal exit removes nested process group" 1 "status=${sandbox_status} pid=${nested_pid}"
	fi
	if process_is_alive "$unrelated_pid"; then
		record_result "cleanup leaves unrelated process alive" 0
	else
		record_result "cleanup leaves unrelated process alive" 1 "pid=${unrelated_pid} was signalled"
	fi
	return 0
}

test_start_token_mismatch() {
	local snapshot_file="${TEST_ROOT}/recycled.tsv"
	local candidate_pid=""
	local candidate_pgid=""
	sleep 30 &
	candidate_pid=$!
	SURVIVOR_PIDS="${SURVIVOR_PIDS} ${candidate_pid}"
	candidate_pgid="$(ps -o pgid= -p "$candidate_pid" | tr -d '[:space:]')"
	printf '%s\t%s\t%s\n' "$candidate_pid" "$candidate_pgid" "definitely-not-the-start-token" >"$snapshot_file"
	_sandbox_pgkill_cleanup "" "" "" "$snapshot_file"
	if process_is_alive "$candidate_pid"; then
		record_result "start-token mismatch prevents recycled PID signal" 0
	else
		record_result "start-token mismatch prevents recycled PID signal" 1 "pid=${candidate_pid} was signalled"
	fi
	return 0
}

test_snapshot_removed_before_grace_period() {
	local snapshot_file="${TEST_ROOT}/consumed.tsv"
	local marker_file="${TEST_ROOT}/snapshot-state"
	local candidate_pid=""
	local candidate_pgid=""
	local candidate_token=""
	command sleep 30 &
	candidate_pid=$!
	SURVIVOR_PIDS="${SURVIVOR_PIDS} ${candidate_pid}"
	candidate_pgid="$(ps -o pgid= -p "$candidate_pid" | tr -d '[:space:]')"
	candidate_token="$(_sandbox_get_proc_starttime "$candidate_pid")"
	printf '%s\t%s\t%s\n' "$candidate_pid" "$candidate_pgid" "$candidate_token" >"$snapshot_file"
	sleep() {
		local sleep_delay="$1"
		if [[ "$sleep_delay" == "0.5" ]]; then
			if [[ -e "$snapshot_file" ]]; then
				printf 'present\n' >"$marker_file"
			else
				printf 'removed\n' >"$marker_file"
			fi
		fi
		command sleep "$sleep_delay"
		return 0
	}
	_sandbox_pgkill_cleanup "" "" "" "$snapshot_file"
	unset -f sleep
	if [[ -f "$marker_file" && "$(<"$marker_file")" == "removed" ]]; then
		record_result "snapshot is removed before TERM grace period" 0
	else
		record_result "snapshot is removed before TERM grace period" 1 "snapshot remained visible to terminating process"
	fi
	return 0
}

test_missing_self_pgid_avoids_group_signal() {
	local snapshot_file="${TEST_ROOT}/missing-self-pgid.tsv"
	local child_file="${TEST_ROOT}/missing-self-pgid-child.pid"
	local leader_pid=""
	local leader_pgid=""
	local leader_token=""
	local child_pid=""
	# shellcheck disable=SC2016 # $! and $1 belong to the child shell.
	setsid bash --norc --noprofile -c '
		sleep 30 &
		printf "%s\n" "$!" >"$1"
		wait
	' missing-self-pgid "$child_file" &
	leader_pid=$!
	SURVIVOR_PIDS="${SURVIVOR_PIDS} ${leader_pid}"
	if ! wait_for_pid_file "$child_file"; then
		record_result "missing self PGID avoids group signal" 1 "child PID file missing"
		return 0
	fi
	child_pid="$(tr -d '[:space:]' <"$child_file")"
	SURVIVOR_PIDS="${SURVIVOR_PIDS} ${child_pid}"
	leader_pgid="$(ps -o pgid= -p "$leader_pid" | tr -d '[:space:]')"
	leader_token="$(_sandbox_get_proc_starttime "$leader_pid")"
	printf '%s\t%s\t%s\n' "$leader_pid" "$leader_pgid" "$leader_token" >"$snapshot_file"
	ps() {
		local ps_args="$*"
		if [[ "$ps_args" == *"-p $$"* ]]; then
			return 1
		fi
		command ps "$@" || return 1
		return 0
	}
	_sandbox_pgkill_cleanup "" "" "" "$snapshot_file"
	unset -f ps
	if ! process_is_alive "$leader_pid" && process_is_alive "$child_pid"; then
		record_result "missing self PGID avoids group signal" 0
	else
		record_result "missing self PGID avoids group signal" 1 "cleanup signalled the process group"
	fi
	return 0
}

# GH#40830: after the sandbox child is reaped its PID may be recycled by an
# unrelated process (e.g. a launchd-parented app). Cleanup must not signal it,
# its descendants, or PID 1 / group 1. `kill` is shadowed for the PID-1 case
# so the test asserts on the decision and never signals anything real.
test_reaped_child_pid_never_signals_foreign_tree() {
	local snapshot_file="${TEST_ROOT}/foreign.tsv"
	local foreign_pid=""
	local foreign_child=""
	local foreign_child_file="${TEST_ROOT}/foreign-child.pid"
	local signals_file="${TEST_ROOT}/foreign-signals"
	: >"$snapshot_file"
	# Double-fork so the "recycled" process is outside this test's tree.
	# shellcheck disable=SC2016 # $! and $1 belong to the child shell.
	foreign_pid="$(sh -c 'sh -c '\''sleep 30 & printf "%s\n" "$!" >"$1"; wait'\'' foreign "$1" >/dev/null 2>&1 & printf "%s" "$!"' outer "$foreign_child_file")"
	SURVIVOR_PIDS="${SURVIVOR_PIDS} ${foreign_pid}"
	if ! wait_for_pid_file "$foreign_child_file"; then
		record_result "reaped child PID never signals a foreign tree" 1 "foreign child PID file missing"
		return 0
	fi
	foreign_child="$(tr -d '[:space:]' <"$foreign_child_file")"
	SURVIVOR_PIDS="${SURVIVOR_PIDS} ${foreign_child}"
	_sandbox_pgkill_cleanup "" "" "$foreign_pid" "$snapshot_file"
	if process_is_alive "$foreign_pid" && process_is_alive "$foreign_child"; then
		record_result "reaped child PID never signals a foreign tree" 0
	else
		record_result "reaped child PID never signals a foreign tree" 1 "foreign=${foreign_pid} child=${foreign_child} was signalled"
	fi

	: >"$snapshot_file"
	kill() {
		printf '%s\n' "$*" >>"$signals_file"
		return 0
	}
	_sandbox_pgkill_cleanup "" "1" "1" "$snapshot_file"
	unset -f kill
	if [[ ! -s "$signals_file" ]]; then
		record_result "PID 1 / group 1 is never signalled by sandbox cleanup" 0
	else
		record_result "PID 1 / group 1 is never signalled by sandbox cleanup" 1 "signals=$(tr '\n' ';' <"$signals_file")"
	fi
	return 0
}

# GH#41029: torn shared process-table rows (`1 3763 S Tue ...`) once made PID 1
# a "descendant", and cleanup TERMed every app on the host. A corrupt table
# must record nothing, impossible descendants must reject the walk, and a
# snapshot holding any impossible row must be discarded before signalling.
test_corrupt_process_table_never_widens_snapshot() {
	local table_file="${TEST_ROOT}/torn.tbl"
	local snapshot_file="${TEST_ROOT}/torn-snapshot.tsv"
	local signals_file="${TEST_ROOT}/torn-signals"
	local rows=""
	local rows_status=0
	printf '%s\n' '#ts=1' \
		' 5000   900  5000 Ss   Wed Dec  2 03:15:39 2026' \
		' 5001  5000  5000 S    Wed Dec  2 03:15:40 2026' \
		'     1  5001 S    Tue Dec  1 16:27:02 2026' \
		' 3763     1  3763 S    Tue Dec  1 16:27:02 2026' >"$table_file"
	rows="$(_sandbox_descendant_rows 5000 "Wed Dec 2 03:15:39 2026" "$table_file" 2>/dev/null)" || rows_status=$?
	if [[ "$rows_status" -eq 3 && -z "$rows" ]]; then
		record_result "torn process-table row rejects the whole read" 0
	else
		record_result "torn process-table row rejects the whole read" 1 "status=${rows_status} rows=${rows}"
	fi

	rows_status=0
	printf '%s\n' '#ts=1' \
		' 5000   900  5000 Ss   Wed Dec  2 03:15:39 2026' \
		' 5001  5000  5000 S    Wed Dec  2 03:15:40 2026' \
		' 3763  5001  3763 S    Tue Dec  1 16:27:02 2026' >"$table_file"
	rows="$(_sandbox_descendant_rows 5000 "Wed Dec 2 03:15:39 2026" "$table_file" 2>/dev/null)" || rows_status=$?
	if [[ "$rows_status" -eq 5 && -z "$rows" ]]; then
		record_result "descendant older than the sandbox child rejects the walk" 0
	else
		record_result "descendant older than the sandbox child rejects the walk" 1 "status=${rows_status} rows=${rows}"
	fi

	# Every snapshot row passes the live identity check and `kill` only
	# records, so only the sanitizer can stop a signal. The clean snapshot is
	# the positive control: it must be signalled.
	local clean_rows=$'5001\t5000\tWed Dec 2 03:15:40 2026\n'
	local corrupt_rows=$'5001\t5000\tWed Dec 2 03:15:40 2026\n1\tS\tDec 1 16:27:02 2026\n3763\t3763\tTue Dec 1 16:27:02 2026\n'
	local saved_identity_fn=""
	saved_identity_fn="$(declare -f _sandbox_snapshot_identity_matches)"
	_sandbox_snapshot_identity_matches() { return 0; }
	kill() {
		printf '%s\n' "$*" >>"$signals_file"
		return 0
	}
	printf '%s' "$clean_rows" >"$snapshot_file"
	: >"$signals_file"
	_sandbox_pgkill_cleanup "" "" "" "$snapshot_file" "Wed Dec 2 03:15:39 2026" 2>/dev/null
	local clean_signals=""
	clean_signals="$(tr '\n' ';' <"$signals_file")"

	printf '%s' "$corrupt_rows" >"$snapshot_file"
	: >"$signals_file"
	_sandbox_pgkill_cleanup "" "" "" "$snapshot_file" "Wed Dec 2 03:15:39 2026" 2>/dev/null
	local corrupt_signals=""
	corrupt_signals="$(tr '\n' ';' <"$signals_file")"
	local corrupt_removed=false
	[[ -e "$snapshot_file" ]] || corrupt_removed=true

	# A rejected snapshot that cannot be removed must still never be read.
	printf '%s' "$corrupt_rows" >"$snapshot_file"
	: >"$signals_file"
	rm() { return 1; }
	_sandbox_pgkill_cleanup "" "" "" "$snapshot_file" "Wed Dec 2 03:15:39 2026" 2>/dev/null
	unset -f rm
	local stuck_signals=""
	stuck_signals="$(tr '\n' ';' <"$signals_file")"
	unset -f kill _sandbox_snapshot_identity_matches
	# Restore the real identity check for later tests.
	eval "$saved_identity_fn"

	if [[ "$clean_signals" == *"5001"* && -z "$corrupt_signals" && "$corrupt_removed" == "true" && -z "$stuck_signals" ]]; then
		record_result "snapshot with impossible rows is discarded before signalling" 0
	else
		record_result "snapshot with impossible rows is discarded before signalling" 1 \
			"clean=${clean_signals} corrupt=${corrupt_signals} removed=${corrupt_removed} unremovable=${stuck_signals}"
	fi

	# Field ranges: a well-shaped but impossible date or clock is not a start.
	rows_status=0
	printf '%s\n' '#ts=1' \
		' 5000   900  5000 Ss   Wed Dec  2 03:15:39 2026' \
		' 5001  5000  5000 S    Wed Dec 32 03:15:40 2026' >"$table_file"
	rows="$(_sandbox_descendant_rows 5000 "Wed Dec 2 03:15:39 2026" "$table_file" 2>/dev/null)" || rows_status=$?
	if [[ "$rows_status" -eq 3 && -z "$rows" ]]; then
		record_result "impossible start date rejects the whole read" 0
	else
		record_result "impossible start date rejects the whole read" 1 "status=${rows_status} rows=${rows}"
	fi
	return 0
}

main() {
	trap cleanup EXIT
	trap 'cleanup; exit 130' INT
	trap 'cleanup; exit 143' TERM
	trap 'cleanup; exit 129' HUP
	# Synthetic rows and a `kill` stub only: no setsid needed (GH#41029).
	test_corrupt_process_table_never_widens_snapshot
	if ! command -v setsid >/dev/null 2>&1; then
		printf 'SKIP setsid is required for nested process-group fixture\n'
		printf 'Tests run: %d\nFailures: %d\n' "$TESTS_RUN" "$TESTS_FAILED"
		[[ "$TESTS_FAILED" -eq 0 ]]
		return $?
	fi
	test_timeout_cleanup
	test_normal_exit_and_unrelated_process
	test_start_token_mismatch
	test_snapshot_removed_before_grace_period
	test_missing_self_pgid_avoids_group_signal
	test_reaped_child_pid_never_signals_foreign_tree
	if [[ -d /proc/self ]]; then
		test_dead_target_identity
	fi
	test_primary_poll_disappearance_race
	test_secondary_watchdog_exit
	test_child_sigkill_helper_exit
	printf 'Tests run: %d\nFailures: %d\n' "$TESTS_RUN" "$TESTS_FAILED"
	[[ "$TESTS_FAILED" -eq 0 ]]
}

main "$@"
