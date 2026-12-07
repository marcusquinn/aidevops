#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# GH#42009: Regression coverage for per-PR mutual exclusion across CI-repair
# head SHAs and PR-loop remediation lanes (review-thread response and
# on-branch conflict repair).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
CI_REPAIR_SCRIPT="${SCRIPT_DIR}/../pulse-merge-feedback-ci-repair.sh"
LOCKS_SCRIPT="${SCRIPT_DIR}/../pr-review-thread-response-scanner-locks.sh"

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""
LOGFILE=""
GH_LOG=""
TEST_PR_HEAD_SHA=""
REPO_SLUG="owner/repo"
OTHER_REPO_SLUG="other/repo"
SHA_A="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
SHA_B="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
PR_NUM="100"
BG_PIDS=""

print_result() {
	local test_name="$1"
	local passed="$2"
	local detail="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$passed" -eq 0 ]]; then
		printf 'PASS %s\n' "$test_name"
		return 0
	fi
	printf 'FAIL %s\n' "$test_name"
	[[ -n "$detail" ]] && printf '     %s\n' "$detail"
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

spawn_sleeper() {
	local out_var="$1"
	local pid=""
	sleep 30 >/dev/null 2>&1 &
	pid=$!
	BG_PIDS="${BG_PIDS:+${BG_PIDS} }${pid}"
	printf -v "$out_var" '%s' "$pid"
	return 0
}

stop_pid() {
	local pid="$1"
	[[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 0
	kill "$pid" 2>/dev/null || true
	wait "$pid" 2>/dev/null || true
	return 0
}

cleanup_bg_pids() {
	local pid=""
	for pid in $BG_PIDS; do
		stop_pid "$pid"
	done
	BG_PIDS=""
	return 0
}

teardown_env() {
	cleanup_bg_pids
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		local state_file="" worker_pid=""
		while IFS= read -r state_file; do
			worker_pid=$(jq -r '.pid // empty' "$state_file" 2>/dev/null) || worker_pid=""
			[[ "$worker_pid" =~ ^[1-9][0-9]*$ && "$worker_pid" != "$$" ]] && stop_pid "$worker_pid"
		done < <(find "$TEST_ROOT" -name state.json -type f 2>/dev/null)
		rm -rf "$TEST_ROOT"
	fi
	TEST_ROOT=""
	return 0
}

trap 'teardown_env' EXIT

write_ci_stubs() {
	cat >"${TEST_ROOT}/bin/git" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"cat-file -e"* ]]; then exit 0; fi
if [[ "$*" == *"rev-parse HEAD"* ]]; then printf '%s\n' "${TEST_PR_HEAD_SHA}"; exit 0; fi
exit 0
EOF
	cat >"${TEST_ROOT}/bin/headless-runtime-helper.sh" <<'EOF'
#!/usr/bin/env bash
printf 'headless %s\n' "$*" >>"${GH_LOG}"
if [[ "$*" == *"--detach"* ]]; then
	sleep "${TEST_WORKER_SLEEP_SECONDS:-30}" >/dev/null 2>&1 &
	printf 'Dispatched PID: %s\n' "$!"
	exit 0
fi
exit 0
EOF
	cat >"${TEST_ROOT}/bin/worktree-helper.sh" <<'EOF'
#!/usr/bin/env bash
action="${1:-}"
shift || true
if [[ "$action" == "add" ]]; then
	printf 'worktree add %s %s\n' "${1:-}" "${2:-}" >>"${GH_LOG}"
	mkdir -p "${2:-}"
	exit 0
fi
exit 0
EOF
	cat >"${TEST_ROOT}/bin/ps" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-p" ]]; then
	if [[ -x /bin/ps ]]; then exec /bin/ps "$@"; fi
	exec /usr/bin/ps "$@"
fi
if [[ -n "${STUB_PS_LINES:-}" ]]; then
	printf '%s\n' "$STUB_PS_LINES"
fi
exit 0
EOF
	chmod +x "${TEST_ROOT}/bin/git" "${TEST_ROOT}/bin/headless-runtime-helper.sh" \
		"${TEST_ROOT}/bin/worktree-helper.sh" "${TEST_ROOT}/bin/ps"
	return 0
}

setup_env() {
	teardown_env
	TEST_ROOT=$(mktemp -d)
	mkdir -p "${TEST_ROOT}/home" "${TEST_ROOT}/bin" "${TEST_ROOT}/repo" \
		"${TEST_ROOT}/ci-state" "${TEST_ROOT}/review-state" \
		"${TEST_ROOT}/conflict-state" "${TEST_ROOT}/headless-runtime/locks"
	export HOME="${TEST_ROOT}/home"
	export LOGFILE="${TEST_ROOT}/pulse.log"
	export GH_LOG="${TEST_ROOT}/calls.log"
	: >"$LOGFILE"
	: >"$GH_LOG"
	export AIDEVOPS_CI_REPAIR_STATE_DIR="${TEST_ROOT}/ci-state"
	export AIDEVOPS_CI_REPAIR_WORKTREE_BASE_DIR="${TEST_ROOT}/worktrees"
	export AIDEVOPS_HEADLESS_RUNTIME_DIR="${TEST_ROOT}/headless-runtime"
	export AIDEVOPS_HEADLESS_RUNTIME_HELPER="${TEST_ROOT}/bin/headless-runtime-helper.sh"
	export AIDEVOPS_WORKTREE_HELPER="${TEST_ROOT}/bin/worktree-helper.sh"
	export AIDEVOPS_CI_REPAIR_SESSION_LOCK_WAIT_STEPS="0"
	export AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR="${TEST_ROOT}/review-state"
	export PULSE_CONFLICT_REPAIR_STATE_DIR="${TEST_ROOT}/conflict-state"
	unset AIDEVOPS_PULSE_CONFLICT_REPAIR_STATE_DIR PRRTS_REVIEW_THREAD_STATE_DIR STUB_PS_LINES
	export TEST_WORKER_SLEEP_SECONDS="30"
	export TEST_PR_HEAD_SHA="$SHA_A"
	write_ci_stubs
	export PATH="${TEST_ROOT}/bin:${ORIG_PATH}"
	return 0
}

load_ci_repair_module() {
	unset _PULSE_MERGE_FEEDBACK_CI_REPAIR_LOADED
	# shellcheck source=../pulse-merge-feedback-ci-repair.sh
	source "$CI_REPAIR_SCRIPT"
	_pulse_merge_repo_path_for_slug() {
		printf '%s\n' "${TEST_ROOT}/repo"
		return 0
	}
	_ci_repair_permission_hold_blocks() { return 1; }
	_ci_repair_resolve_runner_login() {
		printf '%s\n' "runner-bot"
		return 0
	}
	gh_authenticated_login_cached() {
		printf -v "$1" '%s' "runner-bot"
		return 0
	}
	_is_process_alive_and_matches() {
		local pid="$1"
		kill -0 "$pid" 2>/dev/null
		return $?
	}
	return 0
}

load_locks_module() {
	local lane_mode="${1:-review}"
	unset _PRRTS_LOCKS_LOADED
	PR_REVIEW_THREAD_RESPONSE_GLOBAL_LEASE_TTL="14400"
	_prrts_safe_slug() {
		local slug="$1"
		printf '%s' "$slug" | tr '/:' '--'
		return 0
	}
	_prrts_normalise_int() {
		local val="$1" def="$2" min="$3"
		[[ "$val" =~ ^[0-9]+$ && "$val" -ge "$min" ]] || val="$def"
		printf '%s\n' "$val"
		return 0
	}
	if [[ "$lane_mode" == "conflict" ]]; then
		export PRRTS_REVIEW_THREAD_STATE_DIR="${TEST_ROOT}/review-state"
		STATE_DIR="${TEST_ROOT}/conflict-state"
		export AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR="$STATE_DIR"
	else
		unset PRRTS_REVIEW_THREAD_STATE_DIR
		STATE_DIR="${TEST_ROOT}/review-state"
		export AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR="$STATE_DIR"
	fi
	# shellcheck source=../pr-review-thread-response-scanner-locks.sh
	source "$LOCKS_SCRIPT"
	if [[ "$lane_mode" == "conflict" ]]; then
		_prrts_session_key() {
			local slug="$1" pr="$2"
			printf 'pulse-conflict-repair-%s-%s\n' "$(_prrts_safe_slug "$slug")" "$pr"
			return 0
		}
	fi
	return 0
}

write_lease_file() {
	local state_dir="$1" slug="$2" pr="$3" pid="$4" session_key="$5"
	local lease_dir="${state_dir}/global-capacity-leases"
	local safe_slug=""
	safe_slug=$(printf '%s' "$slug" | tr '/:' '--')
	mkdir -p "$lease_dir"
	{
		printf 'pid=%s\n' "$pid"
		printf 'created_at=%s\n' "$(date +%s)"
		printf 'session_key=%s\n' "$session_key"
	} >"${lease_dir}/${safe_slug}-${pr}.lease"
	return 0
}

write_ci_state_file() {
	local dir="$1" slug="$2" pr="$3" head="$4" pid="$5" pid_start="$6" status="$7" updated_at="$8"
	mkdir -p "$dir"
	jq -nc --arg repo "$slug" --argjson pr "$pr" --arg head "$head" \
		--argjson pid "$pid" --arg pid_start "$pid_start" --arg status "$status" \
		--argjson updated_at "$updated_at" \
		'{repo:$repo,pr:$pr,head:$head,pid:$pid,pid_start:$pid_start,status:$status,updated_at:$updated_at}' \
		>"${dir}/state.json"
	return 0
}

test_ci_repair_defers_across_shas_until_active_exits() {
	setup_env
	load_ci_repair_module
	local repo_hash="" state_a="" pid_a="" wt_before=0 wt_after=0
	repo_hash=$(_ci_repair_hash_text "$REPO_SLUG")
	export TEST_PR_HEAD_SHA="$SHA_A"
	_dispatch_ci_repair_session "$PR_NUM" "$REPO_SLUG" "42" "$SHA_A" "feat/x" "fp-a" "Lint failed"
	state_a="${AIDEVOPS_CI_REPAIR_STATE_DIR}/${repo_hash}-${PR_NUM}-${SHA_A}/state.json"
	pid_a=$(jq -r '.pid // empty' "$state_a")

	export TEST_PR_HEAD_SHA="$SHA_B"
	_dispatch_ci_repair_session "$PR_NUM" "$REPO_SLUG" "42" "$SHA_B" "feat/x" "fp-b" "Lint failed"
	wt_before=$(grep -c '^worktree add ' "$GH_LOG" || true)
	if [[ "${_CI_REPAIR_DISPATCH_RESULT:-}" == "active" && "$wt_before" -eq 1 ]] &&
		grep -Fq "deferring ${REPO_SLUG} PR #${PR_NUM} head ${SHA_B} — CI-repair worker active on head ${SHA_A} (pid ${pid_a})" "$LOGFILE"; then
		print_result "CI-repair on SHA B defers while SHA A worker is live" 0
	else
		print_result "CI-repair on SHA B defers while SHA A worker is live" 1 "result=${_CI_REPAIR_DISPATCH_RESULT:-}, wt=${wt_before}"
	fi

	stop_pid "$pid_a"
	_dispatch_ci_repair_session "$PR_NUM" "$REPO_SLUG" "42" "$SHA_B" "feat/x" "fp-b" "Lint failed"
	wt_after=$(grep -c '^worktree add ' "$GH_LOG" || true)
	if [[ "${_CI_REPAIR_DISPATCH_RESULT:-}" == "dispatched" && "$wt_after" -eq 2 ]]; then
		print_result "CI-repair on SHA B proceeds after SHA A worker exits" 0
	else
		print_result "CI-repair on SHA B proceeds after SHA A worker exits" 1 "result=${_CI_REPAIR_DISPATCH_RESULT:-}, wt=${wt_after}"
	fi
	teardown_env
	return 0
}

test_ci_repair_defers_for_preparing_sibling_within_grace() {
	setup_env
	load_ci_repair_module
	local repo_hash="" now="" wt_before=0 wt_after=0
	repo_hash=$(_ci_repair_hash_text "$REPO_SLUG")
	now=$(date +%s)
	export AIDEVOPS_CI_REPAIR_LAUNCH_GRACE_SECONDS="120"
	write_ci_state_file "${AIDEVOPS_CI_REPAIR_STATE_DIR}/${repo_hash}-${PR_NUM}-${SHA_A}" \
		"$REPO_SLUG" "$PR_NUM" "$SHA_A" "999999" "" "preparing" "$now"

	export TEST_PR_HEAD_SHA="$SHA_B"
	_dispatch_ci_repair_session "$PR_NUM" "$REPO_SLUG" "42" "$SHA_B" "feat/x" "fp-b" "Lint failed"
	wt_before=$(grep -c '^worktree add ' "$GH_LOG" || true)
	if [[ "${_CI_REPAIR_DISPATCH_RESULT:-}" == "active" && "$wt_before" -eq 0 ]]; then
		print_result "CI-repair defers when sibling SHA is preparing within grace" 0
	else
		print_result "CI-repair defers when sibling SHA is preparing within grace" 1 "result=${_CI_REPAIR_DISPATCH_RESULT:-}, wt=${wt_before}"
	fi

	write_ci_state_file "${AIDEVOPS_CI_REPAIR_STATE_DIR}/${repo_hash}-${PR_NUM}-${SHA_A}" \
		"$REPO_SLUG" "$PR_NUM" "$SHA_A" "999999" "" "preparing" "$((now - 300))"
	_dispatch_ci_repair_session "$PR_NUM" "$REPO_SLUG" "42" "$SHA_B" "feat/x" "fp-b" "Lint failed"
	wt_after=$(grep -c '^worktree add ' "$GH_LOG" || true)
	if [[ "${_CI_REPAIR_DISPATCH_RESULT:-}" == "dispatched" && "$wt_after" -eq 1 ]]; then
		print_result "CI-repair proceeds once sibling preparing state exceeds grace" 0
	else
		print_result "CI-repair proceeds once sibling preparing state exceeds grace" 1 "result=${_CI_REPAIR_DISPATCH_RESULT:-}, wt=${wt_after}"
	fi
	teardown_env
	return 0
}

test_ci_repair_defers_for_pr_loop_leases_and_processes() {
	setup_env
	load_ci_repair_module
	local lease_pid="" wt_count=0
	spawn_sleeper lease_pid
	write_lease_file "$AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR" "$REPO_SLUG" "$PR_NUM" "$lease_pid" \
		"pr-review-thread-response-owner-repo-${PR_NUM}"

	_dispatch_ci_repair_session "$PR_NUM" "$REPO_SLUG" "42" "$SHA_A" "feat/x" "fp-a" "Lint failed"
	wt_count=$(grep -c '^worktree add ' "$GH_LOG" || true)
	if [[ "${_CI_REPAIR_DISPATCH_RESULT:-}" == "active" && "$wt_count" -eq 0 ]] &&
		grep -Fq "pr-review-thread-response lease active" "$LOGFILE"; then
		print_result "CI-repair defers when live review-thread lease is active" 0
	else
		print_result "CI-repair defers when live review-thread lease is active" 1 "result=${_CI_REPAIR_DISPATCH_RESULT:-}, wt=${wt_count}"
	fi

	stop_pid "$lease_pid"
	export STUB_PS_LINES="headless-runtime-helper run --session-key pulse-conflict-repair-owner-repo-${PR_NUM} --dir /tmp/x"
	_dispatch_ci_repair_session "$PR_NUM" "$REPO_SLUG" "42" "$SHA_A" "feat/x" "fp-a" "Lint failed"
	wt_count=$(grep -c '^worktree add ' "$GH_LOG" || true)
	if [[ "${_CI_REPAIR_DISPATCH_RESULT:-}" == "active" && "$wt_count" -eq 0 ]]; then
		print_result "CI-repair defers when conflict-repair process is live" 0
	else
		print_result "CI-repair defers when conflict-repair process is live" 1 "result=${_CI_REPAIR_DISPATCH_RESULT:-}, wt=${wt_count}"
	fi

	export STUB_PS_LINES="headless-runtime-helper run --session-key pr-review-thread-response-owner-repo-${PR_NUM}0"
	_dispatch_ci_repair_session "$PR_NUM" "$REPO_SLUG" "42" "$SHA_A" "feat/x" "fp-a" "Lint failed"
	wt_count=$(grep -c '^worktree add ' "$GH_LOG" || true)
	if [[ "${_CI_REPAIR_DISPATCH_RESULT:-}" == "dispatched" && "$wt_count" -eq 1 ]]; then
		print_result "CI-repair proceeds after review-thread exits and ignores PR #1000 prefix" 0
	else
		print_result "CI-repair proceeds after review-thread exits and ignores PR #1000 prefix" 1 "result=${_CI_REPAIR_DISPATCH_RESULT:-}, wt=${wt_count}"
	fi
	teardown_env
	return 0
}

test_review_thread_worker_active_respects_ci_repair() {
	setup_env
	load_locks_module "review"
	local repo_hash="" ci_pid="" ci_start="" now=""
	repo_hash=$(_prrts_sha256_text "$REPO_SLUG")
	now=$(date +%s)
	spawn_sleeper ci_pid
	ci_start=$(ps -p "$ci_pid" -o lstart= 2>/dev/null || true)
	write_ci_state_file "${AIDEVOPS_CI_REPAIR_STATE_DIR}/${repo_hash}-${PR_NUM}-${SHA_A}" \
		"$REPO_SLUG" "$PR_NUM" "$SHA_A" "$ci_pid" "$ci_start" "dispatched" "$now"

	if _prrts_worker_active "$REPO_SLUG" "$PR_NUM" &&
		! _prrts_worker_active "$REPO_SLUG" "101" &&
		! _prrts_worker_active "$OTHER_REPO_SLUG" "$PR_NUM"; then
		print_result "review-thread _prrts_worker_active detects live CI-repair lease for exact PR only" 0
	else
		print_result "review-thread _prrts_worker_active detects live CI-repair lease for exact PR only" 1
	fi

	write_ci_state_file "${AIDEVOPS_CI_REPAIR_STATE_DIR}/${repo_hash}-${PR_NUM}-${SHA_A}" \
		"$REPO_SLUG" "$PR_NUM" "$SHA_A" "$ci_pid" "Mon Jan  1 00:00:00 1990" "dispatched" "$now"
	if ! _prrts_worker_active "$REPO_SLUG" "$PR_NUM"; then
		print_result "review-thread _prrts_worker_active ignores reused CI-repair PID with mismatched pid_start" 0
	else
		print_result "review-thread _prrts_worker_active ignores reused CI-repair PID with mismatched pid_start" 1
	fi

	stop_pid "$ci_pid"
	write_ci_state_file "${AIDEVOPS_CI_REPAIR_STATE_DIR}/${repo_hash}-${PR_NUM}-${SHA_A}" \
		"$REPO_SLUG" "$PR_NUM" "$SHA_A" "$ci_pid" "$ci_start" "dispatched" "$now"
	if ! _prrts_worker_active "$REPO_SLUG" "$PR_NUM"; then
		print_result "review-thread _prrts_worker_active returns 1 when CI-repair PID is dead" 0
	else
		print_result "review-thread _prrts_worker_active returns 1 when CI-repair PID is dead" 1
	fi

	export STUB_PS_LINES="headless-runtime-helper run --session-key ci-repair-${repo_hash}-${PR_NUM}-${SHA_A:0:12}"
	if _prrts_worker_active "$REPO_SLUG" "$PR_NUM" && ! _prrts_worker_active "$REPO_SLUG" "10"; then
		print_result "review-thread _prrts_worker_active detects live CI-repair process prefix" 0
	else
		print_result "review-thread _prrts_worker_active detects live CI-repair process prefix" 1
	fi
	teardown_env
	return 0
}

test_conflict_and_review_thread_cross_lane_exclusion() {
	setup_env
	load_locks_module "review"
	local conflict_pid="" review_pid=""
	spawn_sleeper conflict_pid
	write_lease_file "$PULSE_CONFLICT_REPAIR_STATE_DIR" "$REPO_SLUG" "$PR_NUM" "$conflict_pid" \
		"pulse-conflict-repair-owner-repo-${PR_NUM}"

	if _prrts_worker_active "$REPO_SLUG" "$PR_NUM"; then
		print_result "review-thread defers when conflict-repair lease is live" 0
	else
		print_result "review-thread defers when conflict-repair lease is live" 1
	fi

	stop_pid "$conflict_pid"
	if ! _prrts_worker_active "$REPO_SLUG" "$PR_NUM"; then
		print_result "review-thread ignores dead conflict-repair lease PID" 0
	else
		print_result "review-thread ignores dead conflict-repair lease PID" 1
	fi

	load_locks_module "conflict"
	spawn_sleeper review_pid
	write_lease_file "${TEST_ROOT}/review-state" "$REPO_SLUG" "$PR_NUM" "$review_pid" \
		"pr-review-thread-response-owner-repo-${PR_NUM}"

	if _prrts_worker_active "$REPO_SLUG" "$PR_NUM"; then
		print_result "conflict-repair defers when review-thread lease is live" 0
	else
		print_result "conflict-repair defers when review-thread lease is live" 1
	fi

	stop_pid "$review_pid"
	if ! _prrts_worker_active "$REPO_SLUG" "$PR_NUM"; then
		print_result "conflict-repair ignores dead review-thread lease PID" 0
	else
		print_result "conflict-repair ignores dead review-thread lease PID" 1
	fi
	teardown_env
	return 0
}

test_legacy_ci_and_conflict_lane_edge_cases() {
	setup_env
	load_ci_repair_module
	local legacy_pid="" legacy_start="" now="" legacy_dir="" wt_count=0
	now=$(date +%s)
	spawn_sleeper legacy_pid
	legacy_start=$(ps -p "$legacy_pid" -o lstart= 2>/dev/null || true)
	legacy_dir="${AIDEVOPS_CI_REPAIR_STATE_DIR}/owner_repo-${PR_NUM}-${SHA_A}-legacyfp"
	write_ci_state_file "$legacy_dir" "$REPO_SLUG" "$PR_NUM" "$SHA_A" "$legacy_pid" "$legacy_start" "dispatched" "$now"

	export TEST_PR_HEAD_SHA="$SHA_B"
	_dispatch_ci_repair_session "$PR_NUM" "$REPO_SLUG" "42" "$SHA_B" "feat/x" "fp-b" "Lint failed"
	wt_count=$(grep -c '^worktree add ' "$GH_LOG" || true)
	if [[ "${_CI_REPAIR_DISPATCH_RESULT:-}" == "active" && "$wt_count" -eq 0 ]]; then
		print_result "CI-repair on SHA B defers for live legacy sibling on SHA A" 0
	else
		print_result "CI-repair on SHA B defers for live legacy sibling on SHA A" 1 "result=${_CI_REPAIR_DISPATCH_RESULT:-}, wt=${wt_count}"
	fi

	load_locks_module "conflict"
	if _prrts_worker_active "$REPO_SLUG" "$PR_NUM"; then
		print_result "conflict-repair _prrts_worker_active detects live legacy CI-repair lease" 0
	else
		print_result "conflict-repair _prrts_worker_active detects live legacy CI-repair lease" 1
	fi

	stop_pid "$legacy_pid"
	write_lease_file "${TEST_ROOT}/review-state" "$REPO_SLUG" "$PR_NUM" "0" "pr-review-thread-response-owner-repo-${PR_NUM}"
	export STUB_PS_LINES="headless-runtime-helper run --session-key pr-review-thread-response-owner-repo-${PR_NUM}0"
	if ! _prrts_worker_active "$REPO_SLUG" "$PR_NUM"; then
		print_result "conflict-repair ignores dead CI-repair, pid=0 lease, and PR #1000 process" 0
	else
		print_result "conflict-repair ignores dead CI-repair, pid=0 lease, and PR #1000 process" 1
	fi

	export STUB_PS_LINES="headless-runtime-helper run --session-key pr-review-thread-response-owner-repo-${PR_NUM} --dir /tmp/y"
	if _prrts_worker_active "$REPO_SLUG" "$PR_NUM"; then
		print_result "conflict-repair detects live review-thread process" 0
	else
		print_result "conflict-repair detects live review-thread process" 1
	fi
	teardown_env
	return 0
}

ORIG_PATH="$PATH"
test_ci_repair_defers_across_shas_until_active_exits
test_ci_repair_defers_for_preparing_sibling_within_grace
test_ci_repair_defers_for_pr_loop_leases_and_processes
test_review_thread_worker_active_respects_ci_repair
test_conflict_and_review_thread_cross_lane_exclusion
test_legacy_ci_and_conflict_lane_edge_cases

printf '\nTests run: %d, failed: %d\n' "$TESTS_RUN" "$TESTS_FAILED"
if [[ "$TESTS_FAILED" -ne 0 ]]; then
	exit 1
fi
exit 0
