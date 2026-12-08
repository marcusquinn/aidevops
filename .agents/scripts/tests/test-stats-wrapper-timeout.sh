#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression tests for GH#29836 and GH#30546: stats-wrapper.sh must enforce its
# hard ceiling within the current scheduler invocation, propagate an aggregate
# GitHub deadline, and preserve successor PID ownership during EXIT cleanup.

set -uo pipefail

# Isolate non-reserve unit tests from host REST-core quota cache (GH#42064).
export AIDEVOPS_IGNORE_WORKER_RESERVE=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
WRAPPER_SCRIPT="${SCRIPT_DIR}/../stats-wrapper.sh"

TESTS_RUN=0
TESTS_FAILED=0

pass() {
	local name="$1"
	TESTS_RUN=$((TESTS_RUN + 1))
	printf 'PASS %s\n' "$name"
	return 0
}

fail() {
	local name="$1"
	local detail="${2:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf 'FAIL %s: %s\n' "$name" "$detail"
	return 0
}

run_harness() {
	local mode="$1"
	local harness="" output="" rc=0
	harness=$(mktemp "${TMPDIR:-/tmp}/stats-wrapper-timeout-XXXXXX") || return 1
	cat >"$harness" <<HARNESS
#!/usr/bin/env bash
set -euo pipefail
source "$WRAPPER_SCRIPT"
STATS_PIDFILE="\$1/stats.pid"
STATS_LOGFILE="\$1/stats.log"
HARNESS_TEMP_DIR="\$1"
case "$mode" in
deadline | hup | function-timeout | work-health-failure | work-healthy) STATS_TIMEOUT=60 ;;
*) STATS_TIMEOUT=1 ;;
esac
if [[ "$mode" != "work-health-failure" && "$mode" != "work-healthy" ]]; then
	_stats_wrapper_run_work() {
		case "$mode" in
		timeout)
			printf '%s\\n' "\$BASHPID" >"\$HARNESS_TEMP_DIR/child.pid"
			sleep 30
			;;
		normal)
			return 0
			;;
		deadline)
			printf '%s\n' "\${AIDEVOPS_GH_DEADLINE_EPOCH:-}" >"\$HARNESS_TEMP_DIR/gh-deadline"
			return 0
			;;
		hup)
			# Cover the waiting wrapper, its work shell, and an exec child.
			kill -HUP "\$\$" "\$BASHPID"
			bash -c 'kill -HUP "\$\$"; printf survived' >"\$HARNESS_TEMP_DIR/hup"
			return 0
			;;
		function-timeout)
			AIDEVOPS_GH_WRITE_TIMEOUT=1 _gh_with_timeout write _stats_test_slow_function
			return \$?
			;;
		esac
		return 0
	}
fi
_stats_test_slow_function() {
	sleep 30
	return 0
}
case "$mode" in
work-health-failure | work-healthy)
	STATS_TEST_HEALTH_RESULT="$mode"
	cat >"\$HARNESS_TEMP_DIR/stats-functions.sh" <<'STATS_FUNCTIONS'
update_health_issues() {
	printf 'health\n' >>"\$HARNESS_TEMP_DIR/calls"
	printf '%s\n' "\$AIDEVOPS_GH_DEADLINE_EPOCH" >"\$HARNESS_TEMP_DIR/health-deadline"
	if [[ "\$STATS_TEST_HEALTH_RESULT" == "work-health-failure" ]]; then
		return 124
	fi
	return 0
}
run_daily_quality_sweep() {
	printf 'sweep\n' >>"\$HARNESS_TEMP_DIR/calls"
	printf '%s\n' "\$AIDEVOPS_GH_DEADLINE_EPOCH" >"\$HARNESS_TEMP_DIR/sweep-deadline"
	return 0
}
STATS_FUNCTIONS
	SCRIPT_DIR="\$HARNESS_TEMP_DIR"
	;;
esac
main
HARNESS
	chmod +x "$harness"
	local temp_dir=""
	temp_dir=$(mktemp -d "${TMPDIR:-/tmp}/stats-wrapper-timeout-dir-XXXXXX") || {
		rm -f "$harness"
		return 1
	}
	output=$(timeout 12 bash "$harness" "$temp_dir" 2>&1) || rc=$?
	printf '%s\n' "$rc" >"$temp_dir/rc"
	printf '%s\n' "$output" >"$temp_dir/output"
	printf '%s\n' "$temp_dir"
	rm -f "$harness"
	return 0
}

test_timeout_kills_work_and_cleans_pidfile() {
	local temp_dir="" rc="" child_pid=""
	temp_dir=$(run_harness timeout) || {
		fail "timeout harness starts" "could not create harness"
		return 0
	}
	rc=$(<"$temp_dir/rc")
	if [[ "$rc" -ne 124 ]]; then
		fail "timeout returns 124" "got rc=$rc"
	elif [[ -f "$temp_dir/stats.pid" ]]; then
		fail "timeout cleans its PID file" "pidfile remains"
	elif ! grep -q 'STATS-TIMEOUT' "$temp_dir/stats.log" || ! grep -q 'HEALTH-DASHBOARD-FAIL exit=124' "$temp_dir/stats.log"; then
		fail "timeout emits terminal diagnostics" "missing timeout or EXIT-trap record"
	elif [[ ! -f "$temp_dir/child.pid" ]]; then
		fail "timeout starts bounded child" "child PID was not recorded"
	else
		child_pid=$(<"$temp_dir/child.pid")
		if kill -0 "$child_pid" 2>/dev/null; then
			fail "timeout terminates wrapper child" "child $child_pid remains alive"
		else
			pass "timeout kills work, cleans PID file, and records terminal diagnostics"
		fi
	fi
	rm -rf "$temp_dir"
	return 0
}

test_normal_completion_cleans_pidfile() {
	local temp_dir="" rc=""
	temp_dir=$(run_harness normal) || {
		fail "normal harness starts" "could not create harness"
		return 0
	}
	rc=$(<"$temp_dir/rc")
	if [[ "$rc" -eq 0 ]] && [[ ! -f "$temp_dir/stats.pid" ]] && grep -q 'Finished' "$temp_dir/stats.log"; then
		pass "healthy run completes and cleans its PID file"
	else
		fail "healthy run completes and cleans its PID file" "rc=$rc, pidfile=$([[ -f "$temp_dir/stats.pid" ]] && printf present || printf absent)"
	fi
	rm -rf "$temp_dir"
	return 0
}

test_cleanup_preserves_successor_pidfile() {
	local temp_dir=""
	temp_dir=$(mktemp -d "${TMPDIR:-/tmp}/stats-wrapper-ownership-XXXXXX") || {
		fail "ownership harness starts" "could not create temp directory"
		return 0
	}
	if bash -c "source '$WRAPPER_SCRIPT'; STATS_PIDFILE='$temp_dir/stats.pid'; printf '%s %s\\n' 999999 1 >\"\$STATS_PIDFILE\"; _stats_wrapper_remove_own_pidfile; test -f \"\$STATS_PIDFILE\""; then
		pass "EXIT cleanup preserves a successor PID file"
	else
		fail "EXIT cleanup preserves a successor PID file" "cleanup removed a foreign PID file"
	fi
	rm -rf "$temp_dir"
	return 0
}

test_hup_survives_in_wrapper_and_descendants() {
	local temp_dir rc
	temp_dir=$(run_harness hup) || return 1
	rc=$(<"$temp_dir/rc")
	if [[ "$rc" -eq 0 && "$(<"$temp_dir/hup")" == survived ]] &&
		[[ ! -f "$temp_dir/stats.pid" ]] && ! grep -q 'HEALTH-DASHBOARD-FAIL' "$temp_dir/stats.log"; then
		pass "HUP leaves the wrapper, work shell and external command running"
	else
		fail "HUP leaves the wrapper, work shell and external command running" "rc=$rc"
	fi
	rm -rf "$temp_dir"
	return 0
}

test_stats_child_receives_aggregate_gh_deadline() {
	local temp_dir="" rc="" deadline="" now=""
	temp_dir=$(run_harness deadline) || {
		fail "deadline harness starts" "could not create harness"
		return 0
	}
	rc=$(<"$temp_dir/rc")
	deadline=$(<"$temp_dir/gh-deadline")
	now=$(date +%s)
	if [[ "$rc" -ne 0 ]]; then
		fail "stats child receives aggregate GitHub deadline" "got rc=$rc"
	elif [[ ! "$deadline" =~ ^[0-9]+$ ]]; then
		fail "stats child receives aggregate GitHub deadline" "deadline is not numeric: $deadline"
	elif [[ "$deadline" -le "$now" || "$deadline" -gt $((now + 35)) ]]; then
		fail "stats child receives aggregate GitHub deadline" "deadline $deadline is outside the reserved budget"
	else
		pass "stats child receives aggregate GitHub deadline"
	fi
	rm -rf "$temp_dir"
	return 0
}

test_function_write_times_out_before_outer_ceiling() {
	local temp_dir="" rc=""
	temp_dir=$(run_harness function-timeout) || {
		fail "function-timeout harness starts" "could not create harness"
		return 0
	}
	rc=$(<"$temp_dir/rc")
	if [[ "$rc" -ne 124 ]]; then
		fail "function write respects per-operation timeout" "got rc=$rc"
	elif grep -q 'STATS-TIMEOUT' "$temp_dir/stats.log"; then
		fail "function write respects per-operation timeout" "outer stats ceiling fired"
	else
		pass "function write respects per-operation timeout"
	fi
	rm -rf "$temp_dir"
	return 0
}

test_failed_health_update_still_runs_quality_sweep_once() {
	local temp_dir="" rc="" calls=""
	temp_dir=$(run_harness work-health-failure) || {
		fail "failed health harness starts" "could not create harness"
		return 0
	}
	rc=$(<"$temp_dir/rc")
	calls=$(<"$temp_dir/calls")
	if [[ "$rc" -ne 124 ]]; then
		fail "failed health update preserves its exit status" "got rc=$rc"
	elif [[ "$calls" != $'health\nsweep' ]]; then
		fail "failed health update runs one quality sweep after health" "calls=$calls"
	elif ! grep -q 'HEALTH-DASHBOARD-FAIL exit=124' "$temp_dir/stats.log"; then
		fail "failed health update preserves dashboard diagnostics" "missing health failure log"
	else
		pass "failed health update runs one quality sweep after health"
	fi
	rm -rf "$temp_dir"
	return 0
}

test_healthy_update_runs_health_then_quality_once() {
	local temp_dir="" rc="" calls=""
	temp_dir=$(run_harness work-healthy) || {
		fail "healthy work harness starts" "could not create harness"
		return 0
	}
	rc=$(<"$temp_dir/rc")
	calls=$(<"$temp_dir/calls")
	if [[ "$rc" -ne 0 ]]; then
		fail "healthy work completes" "got rc=$rc"
	elif [[ "$calls" != $'health\nsweep' ]]; then
		fail "healthy work runs health then one quality sweep" "calls=$calls"
	elif [[ "$(<"$temp_dir/sweep-deadline")" -ne "$(($(<"$temp_dir/health-deadline") + 20))" ]]; then
		fail "health leaves the reserved sweep budget intact" "stage deadlines were not isolated"
	else
		pass "healthy work runs health then one quality sweep"
	fi
	rm -rf "$temp_dir"
	return 0
}

test_resumable_quality_batches() {
	local batch_home
	batch_home=$(mktemp -d "${TMPDIR:-/tmp}/stats-resume.XXXXXX") || return 1
	if (
		export HOME="$batch_home" LOGFILE="$batch_home/stats.log"
		export QUALITY_SWEEP_STATE_DIR="$batch_home/state" QUALITY_SWEEP_LAST_RUN="$batch_home/last-run"
		export QUALITY_SWEEP_REPO_TIMEOUT=3
		local scripts="${SCRIPT_DIR}/.."
		local SCRIPT_DIR="$scripts"
		# shellcheck source=../shared-constants.sh
		source "$scripts/shared-constants.sh"
		# shellcheck source=../worker-lifecycle-common.sh
		source "$scripts/worker-lifecycle-common.sh"
		# shellcheck source=../stats-functions.sh
		source "$scripts/stats-functions.sh"
		_quality_sweep_for_repo() {
			printf '%s\n' "$1" >>"$HOME/attempts"
			if [[ "$1" == owner/a ]]; then
				printf '%s\n' "$TMPDIR" >"$HOME/scratch"
				sleep 30 &
				printf '%s\n' "$!" >"$HOME/descendant"
				wait "$!"
			fi
			return 0
		}
		local entries=$'owner/a|/a\nowner/b|/b\nowner/c|/c' now descendant scratch
		now=$(date +%s)
		_quality_sweep_batch "$entries" tester "$((now + 5))" || exit 1
		[[ ! -f "$QUALITY_SWEEP_LAST_RUN" ]] || exit 2
		jq -e '.remaining == 2 and .complete == false and .visited == ["owner/a|/a"]' "$QUALITY_SWEEP_STATE_DIR/cursor.json" || {
			jq . "$QUALITY_SWEEP_STATE_DIR/cursor.json"
			exit 3
		}
		descendant=$(<"$HOME/descendant")
		if kill -0 "$descendant" 2>/dev/null; then
			# Some hosts briefly retain reparented zombies; they cannot run work.
			[[ "$(ps -p "$descendant" -o stat=)" == *Z* ]] || exit 4
		fi
		scratch=$(<"$HOME/scratch")
		[[ ! -d "$scratch" ]] || exit 5
		grep -q 'rc=124' "$LOGFILE" || exit 6
		# Config changes: retain progress, remove c, and add d without losing it.
		now=$(date +%s)
		_quality_sweep_batch $'owner/a|/a\nowner/b|/b\nowner/d|/d' tester "$((now + 10))" || exit 7
		[[ "$(<"$HOME/attempts")" == $'owner/a\nowner/b\nowner/d' ]] || exit 8
		[[ -s "$QUALITY_SWEEP_LAST_RUN" ]] || exit 9
		jq -e '.complete == true and .remaining == 0' "$QUALITY_SWEEP_STATE_DIR/cursor.json" || exit 10
		# A completed cycle must not skip the next day; corrupt state also resets.
		_quality_sweep_batch 'owner/b|/b' tester "$((now + 10))" || exit 11
		printf 'corrupt\n' >"$QUALITY_SWEEP_STATE_DIR/cursor.json"
		_quality_sweep_batch 'owner/d|/d' tester "$((now + 10))" || exit 12
		[[ "$(<"$HOME/attempts")" == $'owner/a\nowner/b\nowner/d\nowner/b\nowner/d' ]] || exit 13
		_batch_failure() { return 75; }
		local failure=0
		_stats_run_bounded 1 "$((now + 10))" _batch_failure || failure=$?
		[[ "$failure" -eq 75 ]] || exit 14
		# Expired admission must not invoke work or advance the cursor.
		_quality_sweep_batch 'owner/e|/e' tester "$now" || exit 15
		jq -e '.visited == [] and .remaining == 1' "$QUALITY_SWEEP_STATE_DIR/cursor.json" || exit 16
		_test_stats_preflight_deadlines || exit 17
	); then
		pass "quality batches resume, reconcile configuration, bound descendants and retain diagnostics"
	else
		fail "quality batches resume, reconcile configuration, bound descendants and retain diagnostics" "fixture exit=$?"
	fi
	rm -rf "$batch_home"
	return 0
}

test_quality_sweep_publishes_completed_tools_after_timeout() {
	local batch_home
	batch_home=$(mktemp -d "${TMPDIR:-/tmp}/stats-partial.XXXXXX") || return 1
	if (
		export HOME="$batch_home" LOGFILE="$batch_home/stats.log"
		export QUALITY_SWEEP_STATE_DIR="$batch_home/state"
		local scripts="${SCRIPT_DIR}/.."
		local SCRIPT_DIR="$scripts" sections body comment
		# shellcheck source=../shared-constants.sh
		source "$scripts/shared-constants.sh"
		# shellcheck source=../worker-lifecycle-common.sh
		source "$scripts/worker-lifecycle-common.sh"
		# shellcheck source=../stats-functions.sh
		source "$scripts/stats-functions.sh"
		_previous_qlty_smell_count() { printf '0'; return 0; }
		_sweep_shellcheck() { printf 'incomplete'; sleep 30; return 0; }
		_run_qlty_sweep_tool() { printf '### Qlty|2|B'; return 0; }
		_sweep_sonarcloud() { printf '### Sonar|OK|2|0|'; return 0; }
		_ensure_sonar_gate_blocker_issue() { return 0; }
		_sweep_codacy() { printf '### Codacy'; return 0; }
		_sweep_coderabbit() { printf '### CodeRabbit'; return 0; }
		_sweep_review_scanner() { printf '### Review'; return 0; }
		_save_sweep_state() { printf 'saved' >"$HOME/baseline"; return 0; }
		# Exercise the real bounded runner with a short ShellCheck allowance.
		_quality_sweep_timed_tool() {
			local seconds="$1" deadline="$2" name="$3"
			shift 3
			[[ "$name" == ShellCheck ]] && seconds=1
			_stats_run_bounded "$seconds" "$deadline" "$@"
		}
		AIDEVOPS_GH_DEADLINE_EPOCH=$(($(date +%s) + 100))
		sections=$(_run_sweep_tools owner/repo "$HOME") || exit 1
		[[ "$(<"$sections/tool_count")" == 5 ]] || exit 2
		[[ "$(<"$sections/skipped_tools")" == 'ShellCheck (rc=124)' ]] || exit 3
		[[ ! -s "$sections/shellcheck" && ! -f "$HOME/baseline" ]] || exit 4
		QUALITY_SWEEP_SKIPPED_TOOLS=$(<"$sections/skipped_tools")
		comment=$(_build_sweep_comment now owner/repo 5 '' '### Qlty' '### Sonar' '### Codacy' '### CodeRabbit' '### Review')
		body=$(_build_quality_issue_body now owner/repo 5 UNKNOWN OK 2 0 B 2 0 0 0 0 0 0 '' 0 0 '')
		[[ "$comment" == *'**Skipped tools**: ShellCheck (rc=124)'* ]] || exit 5
		[[ "$body" == *'**Skipped tools**: ShellCheck (rc=124)'* ]] || exit 6
		rm -rf "$sections"
	); then
		pass "quality sweep bounds a slow tool and renders truthful partial coverage"
	else
		fail "quality sweep bounds a slow tool and renders truthful partial coverage" "fixture exit=$?"
	fi
	rm -rf "$batch_home"
	return 0
}

test_quality_sweep_expired_budget_retries_and_publishes() {
	local batch_home
	batch_home=$(mktemp -d "${TMPDIR:-/tmp}/stats-expired.XXXXXX") || return 1
	if (
		export HOME="$batch_home" LOGFILE="$batch_home/stats.log"
		export QUALITY_SWEEP_STATE_DIR="$batch_home/state" QUALITY_SWEEP_LAST_RUN="$batch_home/last-run"
		local scripts="${SCRIPT_DIR}/.."
		local SCRIPT_DIR="$scripts" rc=0 now sections
		# shellcheck source=../shared-constants.sh
		source "$scripts/shared-constants.sh"
		# shellcheck source=../worker-lifecycle-common.sh
		source "$scripts/worker-lifecycle-common.sh"
		# shellcheck source=../stats-functions.sh
		source "$scripts/stats-functions.sh"
		_ensure_quality_issue() { printf '42'; return 0; }
		_previous_qlty_smell_count() { printf '0'; return 0; }
		_sweep_shellcheck() { printf '### ShellCheck findings'; return 0; }
		_run_qlty_sweep_tool() { printf '|0|UNKNOWN'; return 0; }
		_sweep_sonarcloud() { return 0; }
		_sweep_codacy() { return 0; }
		_sweep_coderabbit() { return 0; }
		_sweep_review_scanner() { return 0; }
		_update_quality_issue_body() { return 0; }
		_upsert_quality_sweep_comment() { printf 'published' >"$HOME/published"; return 0; }
		_minimize_superseded_dashboard_comments() { return 0; }
		# An already-passed tool deadline must never run/log individual tools.
		now=$(date +%s)
		AIDEVOPS_GH_DEADLINE_EPOCH="$now"
		sections=$(_run_sweep_tools owner/repo "$HOME") || rc=$?
		[[ "$rc" -eq 125 && -z "$sections" && ! -s "$LOGFILE" ]] || exit 1
		# Admission succeeds, but the publication reserve consumes the tool budget.
		QUALITY_SWEEP_REPO_TIMEOUT=30
		_quality_sweep_batch "owner/repo|$HOME" tester "$((now + 30))" || exit 2
		jq -e '.visited == [] and .remaining == 1 and .complete == false' "$QUALITY_SWEEP_STATE_DIR/cursor.json" || exit 3
		[[ "$(grep -c 'deferred: budget exhausted' "$LOGFILE")" -eq 1 ]] || exit 4
		! grep -Eq 'no tools available|Quality sweep tool|all eligible repositories visited' "$LOGFILE" || exit 5
		[[ ! -e "$QUALITY_SWEEP_LAST_RUN" && ! -e "$HOME/published" ]] || exit 6
		# A fresh stats sweep retries that same repository and publishes a real
		# ShellCheck section through the production aggregation/publication path.
		local REPOS_JSON="$HOME/repos.json" QUALITY_SWEEP_OFFPEAK=0 QUALITY_SWEEP_INTERVAL=0
		jq -n --arg path "$HOME" '{initialized_repos:[{slug:"owner/repo",path:$path,pulse:true}]}' >"$REPOS_JSON"
		gh() { return 0; }
		aidevops_repo_state_current_user() { printf 'tester'; return 0; }
		aidevops_can_run_repo_routines() { return 0; }
		QUALITY_SWEEP_REPO_TIMEOUT=120
		AIDEVOPS_GH_DEADLINE_EPOCH=$(($(date +%s) + 180))
		run_daily_quality_sweep || exit 7
		[[ -s "$HOME/published" && -s "$QUALITY_SWEEP_LAST_RUN" ]] || exit 8
		grep -q 'upserted findings on #42 in owner/repo (1 tools)' "$LOGFILE" || exit 9
		jq -e --arg entry "owner/repo|$HOME" '.visited == [$entry] and .remaining == 0 and .complete == true' "$QUALITY_SWEEP_STATE_DIR/cursor.json" || exit 10
		# Public entrypoint also defers before auth when the aggregate is expired.
		QUALITY_SWEEP_INTERVAL=0
		AIDEVOPS_GH_DEADLINE_EPOCH=$(date +%s)
		run_daily_quality_sweep || exit 11
		[[ "$(grep -c 'deferred: budget exhausted' "$LOGFILE")" -eq 2 ]] || exit 12
	); then
		pass "expired quality budget defers once, retains retry cursor and publishes next sweep"
	else
		fail "expired quality budget defers once, retains retry cursor and publishes next sweep" "fixture exit=$?"
	fi
	rm -rf "$batch_home"
	return 0
}

test_health_dashboard_slow_cross_repo_rates_are_bounded_once() {
	local batch_home
	batch_home=$(mktemp -d "${TMPDIR:-/tmp}/stats-health-stages.XXXXXX") || return 1
	if (
		export HOME="$batch_home" LOGFILE="$batch_home/stats.log"
		local scripts="${SCRIPT_DIR}/.."
		local SCRIPT_DIR="$scripts"
		# shellcheck source=../shared-constants.sh
		source "$scripts/shared-constants.sh"
		# shellcheck source=../worker-lifecycle-common.sh
		source "$scripts/worker-lifecycle-common.sh"
		# shellcheck source=../stats-functions.sh
		source "$scripts/stats-functions.sh"
		_gather_health_stats() {
			printf '%s\0' 0 '_No open PRs_' 0 0 '_No active workers_' 0 \
				0 1 0.00 0.00 unknown 0 0 '?' 0 '' '_No diagnostics_'
		}
		_gather_activity_stats_for_repo() { printf '_Activity unavailable._\n'; }
		_gather_session_time_for_repo() { printf '_Session data unavailable._\n'; }
		_read_person_stats_cache() { printf '_Person stats unavailable._\n'; }
		_compute_worker_success_rates() {
			printf '%s\n' "$2" >>"$HOME/rate-attempts"
			sleep 30
		}
		local now rc=0 body
		now=$(date +%s)
		_stats_run_bounded 1 "$((now + 5))" _refresh_worker_success_rates_cache tester || rc=$?
		[[ "$rc" -eq 124 ]] || exit 1
		[[ "$(wc -l <"$HOME/rate-attempts" | tr -d ' ')" -eq 1 ]] || exit 2
		mkdir -p "$HOME/.aidevops/logs"
		jq -n --arg refreshed_at '2020-01-01T00:00:00Z' \
			'{rate24:"80% (4/5)",total24:"5",rate7:"90% (9/10)",total7:"10",refreshed_at:$refreshed_at}' \
			>"$HOME/.aidevops/logs/worker-success-rates-tester.json"
		body=$(_assemble_health_issue_body owner/repo "$HOME" tester owner-repo \
			2026-09-08T00:00:00Z Supervisor supervisor '' '' '' tester tester) || exit 3
		# GH#32730: untrustworthy rates omit the section rather than render stale
		# values or placeholder rows.
		[[ "$body" != *'80% (4/5)'* && "$body" == *'last_refresh: 2026-09-08T00:00:00Z'* ]] || exit 4
		[[ "$(wc -l <"$HOME/rate-attempts" | tr -d ' ')" -eq 1 ]] || exit 5
		jq -n '{rate24:"80% (4/5)",total24:"5",rate7:"90% (9/10)",total7:"10"}' \
			>"$HOME/.aidevops/logs/worker-success-rates-tester.json"
		body=$(_assemble_health_issue_body owner/repo "$HOME" tester owner-repo \
			2026-09-08T00:00:00Z Supervisor supervisor '' '' '' tester tester) || exit 6
		[[ "$body" != *'80% (4/5)'* ]] || exit 7
		jq -n --arg refreshed_at 'not-a-timestamp' \
			'{rate24:"80% (4/5)",total24:"5",rate7:"90% (9/10)",total7:"10",refreshed_at:$refreshed_at}' \
			>"$HOME/.aidevops/logs/worker-success-rates-tester.json"
		body=$(_assemble_health_issue_body owner/repo "$HOME" tester owner-repo \
			2026-09-08T00:00:00Z Supervisor supervisor '' '' '' tester tester) || exit 8
		[[ "$body" != *'80% (4/5)'* ]] || exit 9
		jq -n --arg refreshed_at '2999-01-01T00:00:00Z' \
			'{rate24:"80% (4/5)",total24:"5",rate7:"90% (9/10)",total7:"10",refreshed_at:$refreshed_at}' \
			>"$HOME/.aidevops/logs/worker-success-rates-tester.json"
		body=$(_assemble_health_issue_body owner/repo "$HOME" tester owner-repo \
			2026-09-08T00:00:00Z Supervisor supervisor '' '' '' tester tester) || exit 10
		[[ "$body" != *'80% (4/5)'* ]] || exit 11
		jq -n --arg refreshed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
			'{rate24:"80% (4/5)",total24:"5",rate7:"90% (9/10)",total7:"10",refreshed_at:$refreshed_at}' \
			>"$HOME/.aidevops/logs/worker-success-rates-tester.json"
		body=$(_assemble_health_issue_body owner/repo "$HOME" tester owner-repo \
			2026-09-08T00:00:00Z Supervisor supervisor '' '' '' tester tester) || exit 12
		[[ "$body" == *'| 24h | 80% (4/5) |'* && "$body" == *'| 7d | 90% (9/10) |'* ]] || exit 13
		local stage_file="$HOME/stage"
		_record_health_repo_stage "$stage_file" body-publication || exit 14
		[[ "$(<"$stage_file")" == body-publication\|* ]] || exit 15
		_update_health_issue_for_repo() {
			_record_health_repo_stage "$6" data-gather
			sleep 30
		}
		local _HEALTH_SCHEDULE_RUNNER=tester _HEALTH_WORK_DEADLINE
		local STATS_HEALTH_REPO_TIMEOUT=1
		_HEALTH_WORK_DEADLINE=$(($(date +%s) + 5))
		rc=0
		_refresh_health_repo_bounded owner/slow "$HOME" '' '' '' || rc=$?
		[[ "$rc" -eq 124 ]] || exit 16
		grep -q 'owner/slow (rc=124 stage=data-gather elapsed=[0-9]*s timeout=1s)' "$LOGFILE" || exit 17
		# GH#38631: a budget stop escalates the next budget; success resets it.
		[[ "$(<"$(_health_schedule_cache_file owner/slow tester).timeouts")" == 1 ]] || exit 23
		_HEALTH_WORK_DEADLINE=$(($(date +%s) + 8))
		rc=0
		_refresh_health_repo_bounded owner/slow "$HOME" '' '' '' || rc=$?
		grep -q 'owner/slow (rc=124 stage=data-gather elapsed=[0-9]*s timeout=2s)' "$LOGFILE" || exit 24
		_update_health_issue_for_repo() { return 0; }
		_refresh_health_repo_bounded owner/slow "$HOME" '' '' '' || exit 25
		[[ ! -f "$(_health_schedule_cache_file owner/slow tester).timeouts" ]] || exit 26
	); then
		pass "slow cross-repo rate collection is bounded once and leaves truthful render/stage evidence"
	else
		fail "slow cross-repo rate collection is bounded once and leaves truthful render/stage evidence" "fixture exit=$?"
	fi
	rm -rf "$batch_home"
	return 0
}

test_idle_dashboard_lookup() {
	local batch_home
	batch_home=$(mktemp -d "${TMPDIR:-/tmp}/stats-health-idle.XXXXXX") || return 1
	if (
		export HOME="$batch_home" LOGFILE="$batch_home/stats.log"
		local scripts="${SCRIPT_DIR}/.."
		local SCRIPT_DIR="$scripts"
		source "$scripts/shared-constants.sh"
		source "$scripts/worker-lifecycle-common.sh"
		source "$scripts/stats-functions.sh"
		_resolve_health_runner_user() { printf 'tester\n'; return 0; }
		_get_runner_role() { printf 'supervisor\n'; return 0; }
		_dashboard_identity_aliases() { printf 'tester\ntester\n'; return 0; }
		_scan_active_workers() { printf 'x\0%s\0' 0; return 0; }
		gh_pr_list() { printf '0\n'; return 0; }
		gh_issue_list() { printf '0\n'; return 0; }
		_find_health_issue() { printf '%s\n' "${LOOKUP_RESULT:-}"; return 0; }
		_resolve_health_issue_number() { printf '42\n'; return 0; }
		_assemble_health_issue_body() { printf 'body\n'; return 0; }
		_update_health_issue_body_or_fail() { printf '%s\n' "$1" >"$HOME/published"; return 0; }
		_refresh_health_issue_title_from_body() { return 0; }
		_run_health_issue_maintenance() { return 0; }
		local cache stage="$HOME/stage" LOOKUP_RESULT=42
		cache=$(_health_schedule_cache_file owner/repo tester)
		_update_health_issue_for_repo owner/repo "$HOME" '' '' '' "$stage" || exit 1
		[[ "$(<"$cache")" == 42 && "$(<"$HOME/published")" == 42 ]] || exit 2
		[[ "$(<"${cache}.refresh-state")" == idle\|* ]] || exit 3
		LOOKUP_RESULT="$_HEALTH_QUERY_FAILED_SENTINEL"
		_update_health_issue_for_repo owner/failed "$HOME" '' '' '' "$stage" || exit 4
		[[ "$(<"$stage")" == deferred-issue-resolution\|* ]] || exit 5
		LOOKUP_RESULT=''
		_update_health_issue_for_repo owner/absent "$HOME" '' '' '' "$stage" || exit 6
		[[ "$(<"$stage")" == skipped-no-dashboard\|* ]] || exit 7
	); then
		pass "idle lookup refreshes existing dashboards and distinguishes lookup failures"
	else
		fail "idle lookup refreshes existing dashboards and distinguishes lookup failures" "fixture exit=$?"
	fi
	rm -rf "$batch_home"
	return 0
}

test_health_recovery_lane_candidates() {
	local batch_home
	batch_home=$(mktemp -d "${TMPDIR:-/tmp}/stats-health-recovery.XXXXXX") || return 1
	if (
		export HOME="$batch_home" LOGFILE="$batch_home/stats.log"
		local scripts="${SCRIPT_DIR}/.."
		local SCRIPT_DIR="$scripts"
		# shellcheck source=../shared-constants.sh
		source "$scripts/shared-constants.sh"
		# shellcheck source=../worker-lifecycle-common.sh
		source "$scripts/worker-lifecycle-common.sh"
		# shellcheck source=../stats-functions.sh
		source "$scripts/stats-functions.sh"
		# Recovery lane: at most one stale+failed repo follows the priority repo.
		local c t entries ordered
		mkdir -p "$HOME/.aidevops/logs"
		t=$(date +%s)
		for c in owner/p:0:0 owner/a:$((t - 200000)):$((t - 100)) owner/b:$((t - 300000)):$((t - 50)) owner/c:$((t - 100)):$((t - 100)); do
			local rs ep at f
			IFS=: read -r rs ep at <<<"$c"
			f=$(_health_schedule_cache_file "$rs" tester)
			printf 'ok|%s\n' "$ep" >"${f}.refresh-state"
			printf '%s\n' "$at" >"${f}.attempt"
		done
		entries=$'owner/p|/p\nowner/c|/c\nowner/a|/a\nowner/b|/b'
		ordered=$(_apply_health_recovery_lane "$entries" tester | cut -d'|' -f1 | tr '\n' ' ')
		[[ "$ordered" == 'owner/p owner/b owner/c owner/a ' ]] || exit 18
		if _health_repo_needs_recovery owner/c tester >/dev/null; then exit 19; fi
		local aged
		aged=$(_health_schedule_cache_file owner/aged tester)
		printf 'ok|%s\n' "$((t - 90000))" >"${aged}.refresh-state"
		printf '%s\n' "$((t - 90000))" >"${aged}.attempt"
		entries=$'owner/p|/p\nowner/c|/c\nowner/aged|/aged'
		ordered=$(_apply_health_recovery_lane "$entries" tester)
		[[ "$(_health_recovery_slug "$ordered" tester)" == owner/aged ]] || exit 22
		# Attempted but never refreshed (no .refresh-state) is recovered first.
		local nf
		nf=$(_health_schedule_cache_file owner/n tester)
		rm -f "${nf}.refresh-state"
		printf '%s\n' "$((t - 10))" >"${nf}.attempt"
		entries=$'owner/p|/p\nowner/c|/c\nowner/a|/a\nowner/n|/n'
		ordered=$(_apply_health_recovery_lane "$entries" tester | cut -d'|' -f1 | tr '\n' ' ')
		[[ "$ordered" == 'owner/p owner/n owner/c owner/a ' ]] || exit 20
		[[ "$(_health_recovery_slug $'owner/p|/p\nowner/n|/n' tester)" == owner/n ]] || exit 21
		# A genuinely skipped idle repo must not eclipse a three-day stale dashboard,
		# including after another skipped attempt.
		local idle stale
		idle=$(_health_schedule_cache_file owner/idle tester)
		stale=$(_health_schedule_cache_file owner/stale tester)
		printf 'idle|%s\n' "$((t - 259200))" >"${stale}.refresh-state"
		for c in 1 2; do
			printf '%s\n' "$t" >"${idle}.attempt"
			printf 'skipped-no-dashboard|%s\n' "$t" >"${idle}.stage"
			if _health_repo_needs_recovery owner/idle tester >/dev/null; then exit 27; fi
			entries=$'owner/p|/p\nowner/idle|/idle\nowner/stale|/stale'
			ordered=$(_apply_health_recovery_lane "$entries" tester)
			[[ "$(_health_recovery_slug "$ordered" tester)" == owner/stale ]] || exit 28
		done
		# Once lookup finds a dashboard, an old skipped stage must not hide it.
		printf '42\n' >"$idle"
		[[ "$(_health_repo_needs_recovery owner/idle tester)" == 0 ]] || exit 29
		# An interval deferral (cache later lost) stays recovery-eligible once aged.
		local lost
		lost=$(_health_schedule_cache_file owner/lost tester)
		printf 'idle|%s\n' "$((t - 259200))" >"${lost}.refresh-state"
		printf 'skipped-idle|%s\n' "$t" >"${lost}.stage"
		[[ "$(_health_repo_needs_recovery owner/lost tester)" == "$((t - 259200))" ]] || exit 30
	); then
		pass "recovery lane promotes stale-failed and never-refreshed repos, one per cycle"
	else
		fail "recovery lane promotes stale-failed and never-refreshed repos, one per cycle" "fixture exit=$?"
	fi
	rm -rf "$batch_home"
	return 0
}

test_health_priority_backoff() {
	local batch_home
	batch_home=$(mktemp -d "${TMPDIR:-/tmp}/stats-health-priority.XXXXXX") || return 1
	if (
		export HOME="$batch_home" LOGFILE="$batch_home/stats.log"
		local scripts="${SCRIPT_DIR}/.."
		local SCRIPT_DIR="$scripts" _HEALTH_SCHEDULE_RUNNER=tester
		source "$scripts/shared-constants.sh"
		source "$scripts/worker-lifecycle-common.sh"
		source "$scripts/stats-functions.sh"
		_refresh_health_repo_bounded() { printf 'attempt\n' >>"$HOME/calls"; return 1; }
		local i result slug
		for i in 1 2 3; do
			result=0
			slug=$(_refresh_priority_health_issue 'owner/p|/p') || result=$?
			[[ "$result" -eq 1 && "$slug" == owner/p ]] || exit 1
		done
		result=0
		slug=$(_refresh_priority_health_issue 'owner/p|/p') || result=$?
		[[ "$result" -eq 75 && "$slug" == owner/p ]] || exit 2
		[[ "$(wc -l <"$HOME/calls" | tr -d ' ')" -eq 3 ]] || exit 3
		result=0
		_refresh_priority_health_issue 'owner/p|/p' >/dev/null || result=$?
		[[ "$result" -eq 1 && "$(wc -l <"$HOME/calls" | tr -d ' ')" -eq 4 ]] || exit 4
		_refresh_health_repo_bounded() { return 0; }
		_refresh_priority_health_issue 'owner/p|/p' >/dev/null || [[ "$?" -eq 75 ]] || exit 5
		_refresh_priority_health_issue 'owner/p|/p' >/dev/null || exit 6
		[[ ! -f "$(_health_schedule_cache_file owner/p tester).priority-backoff" ]] || exit 7
	); then
		pass "priority failures back off alternate cycles until success"
	else
		fail "priority failures back off alternate cycles until success" "fixture exit=$?"
	fi
	rm -rf "$batch_home"
	return 0
}

test_recovery_publication_precedes_aggregate_work() {
	local batch_home
	batch_home=$(mktemp -d "${TMPDIR:-/tmp}/stats-health-first.XXXXXX") || return 1
	if (
		export HOME="$batch_home" LOGFILE="$batch_home/stats.log"
		local scripts="${SCRIPT_DIR}/.." SCRIPT_DIR="${SCRIPT_DIR}/.."
		source "$scripts/shared-constants.sh"
		source "$scripts/worker-lifecycle-common.sh"
		source "$scripts/stats-functions.sh"
		local entries=$'owner/p|/p\nowner/aged|/aged\nowner/fresh|/fresh'
		local STATS_OPTIONAL_WORK_RESERVE_SECONDS=0 STATS_HEALTH_AGGREGATE_TIMEOUT=1
		local AIDEVOPS_GH_DEADLINE_EPOCH cache now age calls
		gh() { return 0; }
		aidevops_repo_state_current_user() { printf tester; return 0; }
		_health_routine_repo_entries() { printf '%s\n' "$entries"; return 0; }
		_update_health_issue_for_repo() {
			local slug="$1" cache
			printf '%s\n' "$slug" >>"$HOME/calls"
			cache=$(_health_schedule_cache_file "$slug" tester)
			_record_health_issue_refresh_state "$cache" active
			return 0
		}
		_refresh_worker_success_rates_cache() { printf 'aggregate\n' >>"$HOME/calls"; sleep 30; return 0; }
		_refresh_person_stats_cache() { return 0; }
		_health_summaries_json() { printf '{}'; return 0; }
		mkdir -p "$HOME/.aidevops/logs"
		cache=$(_health_schedule_cache_file owner/aged tester)
		for age in 129600 108000; do
			now=$(date +%s)
			printf 'active|%s\n' "$((now - age))" >"${cache}.refresh-state"
			# A recent failed attempt must not conceal the old success.
			printf '%s\n' "$now" >"${cache}.attempt"
			printf '' >"$HOME/calls"
			AIDEVOPS_GH_DEADLINE_EPOCH=$((now + 20))
			update_health_issues || exit 1
			calls=$(<"$HOME/calls")
			if [[ "$age" -eq 129600 ]]; then
				[[ "$calls" == $'owner/aged\nowner/p\naggregate\nowner/fresh' ]] || exit 2
			else
				[[ "$calls" == $'owner/p\nowner/aged\naggregate\nowner/fresh' ]] || exit 3
			fi
			[[ "$(<"${cache}.refresh-state")" == active\|* ]] || exit 4
		done
	); then
		pass "36h recovery publishes first, 30h after priority, both before slow aggregates exactly once"
	else
		fail "recovery publication precedes aggregate work" "fixture exit=$?"
	fi
	rm -rf "$batch_home"
	return 0
}

test_health_dashboard_reserves_publication_time_from_history() {
	if (
		local scripts="${SCRIPT_DIR}/.."
		local SCRIPT_DIR="$scripts"
		# shellcheck source=../shared-constants.sh
		source "$scripts/shared-constants.sh"
		# shellcheck source=../worker-lifecycle-common.sh
		source "$scripts/worker-lifecycle-common.sh"
		# shellcheck source=../stats-functions.sh
		source "$scripts/stats-functions.sh"
		local now timeout
		now=$(date +%s)
		AIDEVOPS_GH_DEADLINE_EPOCH=$((now + 10))
		STATS_HEALTH_ACTIVITY_TIMEOUT=60
		STATS_HEALTH_PUBLICATION_RESERVE_SECONDS=4
		timeout=$(_stats_health_optional_section_timeout 2)
		[[ "$timeout" -ge 2 && "$timeout" -le 3 ]] || exit 1
		timeout=$(_stats_health_optional_section_timeout 1)
		[[ "$timeout" -ge 4 && "$timeout" -le 6 ]] || exit 2
		AIDEVOPS_GH_DEADLINE_EPOCH=$((now + 3))
		timeout=$(_stats_health_optional_section_timeout 1)
		[[ "$timeout" -eq 0 ]] || exit 3
	); then
		pass "history sections share remaining time and reserve dashboard publication"
	else
		fail "history sections share remaining time and reserve dashboard publication" "fixture exit=$?"
	fi
	return 0
}

_test_stats_preflight_deadlines() {
	local REPOS_JSON="$HOME/repos.json" start elapsed
	local STATS_OPTIONAL_WORK_RESERVE_SECONDS=0 QUALITY_SWEEP_CLEANUP_RESERVE_SECONDS=0
	local QUALITY_SWEEP_OFFPEAK=0 QUALITY_SWEEP_INTERVAL=0 AIDEVOPS_GH_DEADLINE_EPOCH
	# Both public paths must bound raw permission lookups, not just tool runs.
	jq -n --arg path "$HOME" '{initialized_repos:[{slug:"owner/slow",path:$path,pulse:true}]}' >"$REPOS_JSON"
	gh() { return 0; }
	aidevops_repo_state_current_user() { printf 'tester\n'; return 0; }
	aidevops_can_run_repo_routines() { sleep 30; return 0; }
	start=$(date +%s)
	AIDEVOPS_GH_DEADLINE_EPOCH=$((start + 5))
	update_health_issues || return 1
	elapsed=$(($(date +%s) - start))
	[[ "$elapsed" -lt 6 ]] || return 2
	grep -q 'Health dashboard permission preflight deferred/failed' "$LOGFILE" || return 3
	start=$(date +%s)
	AIDEVOPS_GH_DEADLINE_EPOCH=$((start + 5))
	run_daily_quality_sweep || return 4
	elapsed=$(($(date +%s) - start))
	[[ "$elapsed" -lt 6 ]] || return 5
	grep -q 'Quality sweep permission preflight deferred/failed' "$LOGFILE" || return 6
	return 0
}

test_worker_success_rates_graphql_batch_and_error_propagation() {
	local batch_home
	batch_home=$(mktemp -d "${TMPDIR:-/tmp}/stats-worker-rates-gql.XXXXXX") || return 1
	if (
		export HOME="$batch_home" LOGFILE="$batch_home/stats.log"
		mkdir -p "$HOME/.config/aidevops" "$HOME/bin"
		jq -n '{initialized_repos:[
			{slug:"owner/alpha",path:"/tmp/alpha",pulse:true},
			{slug:"owner/beta",path:"/tmp/beta",pulse:true},
			{slug:"owner/paused",path:"/tmp/paused",pulse:true,maintenance:false}
		]}' >"$HOME/.config/aidevops/repos.json"
		cat >"$HOME/bin/gh" <<'FAKEGH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$HOME/gh-calls.log"
[[ "$1" == "api" && "$2" == "graphql" ]] || exit 99
payload=$(cat)
printf '%s\n' "$payload" >>"$HOME/gh-payloads.log"
if [[ "${FAKE_GH_FAIL:-0}" == "1" ]]; then
	printf '{"errors":[{"message":"boom"}]}\n'
	exit 0
fi
printf '{"data":{"m0":{"issueCount":8},"u0":{"issueCount":2}}}\n'
FAKEGH
		chmod +x "$HOME/bin/gh"
		export PATH="$HOME/bin:$PATH"
		local scripts="${SCRIPT_DIR}/.." SCRIPT_DIR="${SCRIPT_DIR}/.."
		source "$scripts/shared-constants.sh"
		source "$scripts/worker-lifecycle-common.sh"
		source "$scripts/stats-functions.sh"
		local out="" rc=0
		out=$(_compute_worker_success_rates tester 24) || exit 1
		[[ "$out" == $'8\t10\t80% (8/10)' ]] || exit 2
		[[ "$(wc -l <"$HOME/gh-calls.log" | tr -d ' ')" -eq 1 ]] || exit 3
		grep -q 'owner/alpha' "$HOME/gh-payloads.log" || exit 4
		grep -q 'owner/beta' "$HOME/gh-payloads.log" || exit 5
		! grep -q 'owner/paused' "$HOME/gh-payloads.log" || exit 6
		jq -n '{initialized_repos:[range(1;11) | {slug:"org\(if . <= 5 then 1 else 2 end)/r\(.)",path:"/tmp/r\(.)",pulse:true}]}' >"$HOME/.config/aidevops/repos.json"
		printf '' >"$HOME/gh-calls.log"
		printf '' >"$HOME/gh-payloads.log"
		out=$(_compute_worker_success_rates tester 168) || exit 7
		[[ "$out" == $'8\t10\t80% (8/10)' && "$(wc -l <"$HOME/gh-calls.log" | tr -d ' ')" -eq 1 ]] || exit 8
		grep -q 'user:org1 user:org2' "$HOME/gh-payloads.log" || exit 9
		FAKE_GH_FAIL=1 _compute_worker_success_rates tester 24 >/dev/null || rc=$?
		[[ "$rc" -ne 0 ]] || exit 10
	); then
		pass "worker success rates batch via GraphQL issueCount, respect maintenance filter, and propagate errors"
	else
		fail "worker success rates GraphQL batch" "fixture exit=$?"
	fi
	rm -rf "$batch_home"
	return 0
}

main_test() {
	test_timeout_kills_work_and_cleans_pidfile
	test_normal_completion_cleans_pidfile
	test_hup_survives_in_wrapper_and_descendants
	test_cleanup_preserves_successor_pidfile
	test_stats_child_receives_aggregate_gh_deadline
	test_function_write_times_out_before_outer_ceiling
	test_failed_health_update_still_runs_quality_sweep_once
	test_healthy_update_runs_health_then_quality_once
	test_resumable_quality_batches
	test_quality_sweep_publishes_completed_tools_after_timeout
	test_quality_sweep_expired_budget_retries_and_publishes
	test_health_dashboard_slow_cross_repo_rates_are_bounded_once
	test_idle_dashboard_lookup
	test_health_recovery_lane_candidates
	test_health_priority_backoff
	test_recovery_publication_precedes_aggregate_work
	test_health_dashboard_reserves_publication_time_from_history
	test_worker_success_rates_graphql_batch_and_error_propagation
	printf '\nRan %s tests, %s failed.\n' "$TESTS_RUN" "$TESTS_FAILED"
	[[ "$TESTS_FAILED" -eq 0 ]]
}

main_test "$@"
