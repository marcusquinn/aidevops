#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

# Resolve native Git once from the system default PATH (portable to non-FHS
# hosts such as NixOS); fixtures must bypass the aidevops git wrapper.
TEST_NATIVE_GIT=$(command -p -v git) || {
	printf '%s\n' 'Native Git is unavailable on the system PATH' >&2
	exit 1
}
export TEST_NATIVE_GIT

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="${TEST_DIR}/.."
TEST_TMP_PARENT="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
mkdir -p "$TEST_TMP_PARENT"
TEST_ROOT="$(mktemp -d "${TEST_TMP_PARENT}/pulse-todo-sync-parallel-XXXXXX")"

cleanup() {
	rm -rf "$TEST_ROOT" 2>/dev/null || true
	return 0
}
trap cleanup EXIT

export HOME="${TEST_ROOT}/home"
export AIDEVOPS_TEMP_DIR="${TEST_ROOT}/tmp"
export WRAPPER_LOGFILE="${TEST_ROOT}/pulse-wrapper.log"
export LOGFILE="$WRAPPER_LOGFILE"
export REPOS_JSON="${TEST_ROOT}/repos.json"
export SCRIPT_DIR="$SCRIPTS_DIR"
unset PULSE_STAGE_DEADLINE_EPOCH PULSE_STAGE_FUSE_DEADLINE_EPOCH \
	PULSE_TODO_SYNC_DEADLINE_GUARD_S PULSE_TODO_SYNC_STAGE_RESERVE_S
mkdir -p "$HOME" "$AIDEVOPS_TEMP_DIR"
: >"$WRAPPER_LOGFILE"

# shellcheck source=../pulse-wrapper-cycle.sh
source "${SCRIPTS_DIR}/pulse-wrapper-cycle.sh"
real_sync_definition=$(declare -f sync_todo_refs_for_repo)

repo_json='[]'
for repo_number in 1 2 3 4 5 6; do
	repo_path="${TEST_ROOT}/repo-${repo_number}"
	mkdir -p "$repo_path"
	repo_json=$(jq -cn \
		--argjson repos "$repo_json" \
		--arg slug "owner/repo-${repo_number}" \
		--arg path "$repo_path" \
		'$repos + [{slug:$slug,path:$path,pulse:true,local_only:false}]')
done
jq -cn --argjson repos "$repo_json" '{initialized_repos:$repos}' >"$REPOS_JSON"

ACTIVE_DIR="${TEST_ROOT}/active"
COUNTER_LOCK="${TEST_ROOT}/counter.lock"
CALL_LOG="${TEST_ROOT}/calls.log"
TIMEOUT_LOG="${TEST_ROOT}/timeouts.log"
MAX_ACTIVE_FILE="${TEST_ROOT}/max-active"
mkdir -p "$ACTIVE_DIR"
printf '0\n' >"$MAX_ACTIVE_FILE"
: >"$CALL_LOG"
: >"$TIMEOUT_LOG"

_test_counter_lock_acquire() {
	while ! mkdir "$COUNTER_LOCK" 2>/dev/null; do
		sleep 0.01
	done
	return 0
}

_test_counter_lock_release() {
	rmdir "$COUNTER_LOCK" 2>/dev/null || true
	return 0
}

_test_active_count() {
	local active_file="" active_count=0
	for active_file in "$ACTIVE_DIR"/job.*; do
		[[ -f "$active_file" ]] || continue
		active_count=$((active_count + 1))
	done
	printf '%s\n' "$active_count"
	return 0
}

_pulse_refresh_repo() {
	local repo_path="$1"
	: "$repo_path"
	return 0
}

run_stage_with_timeout() {
	local stage_name="$1"
	local timeout_secs="$2"
	shift 2
	printf '%s|%s\n' "$stage_name" "$timeout_secs" >>"$TIMEOUT_LOG"
	"$@"
	return $?
}

sync_todo_refs_for_repo() {
	local repo_slug="$1"
	local repo_path="$2"
	local safe_slug="" active_file="" active_count=0 max_active=0
	: "$repo_path"
	safe_slug=$(printf '%s' "$repo_slug" | tr '/' '_')
	active_file="${ACTIVE_DIR}/job.${safe_slug}"
	_test_counter_lock_acquire
	: >"$active_file"
	printf '%s\n' "$repo_slug" >>"$CALL_LOG"
	active_count=$(_test_active_count)
	max_active=$(<"$MAX_ACTIVE_FILE")
	if [[ "$active_count" -gt "$max_active" ]]; then
		printf '%s\n' "$active_count" >"$MAX_ACTIVE_FILE"
	fi
	_test_counter_lock_release
	sleep 0.2
	_test_counter_lock_acquire
	rm -f "$active_file"
	_test_counter_lock_release
	[[ "$repo_slug" != "owner/repo-5" ]]
	return $?
}

export PULSE_TODO_SYNC_PARALLELISM=2
export PULSE_TODO_SYNC_REPO_TIMEOUT=7
export PRE_RUN_STAGE_TIMEOUT=30

unset PULSE_TODO_SYNC_REPO_TIMEOUT
[[ "$(_pulse_todo_sync_repo_timeout)" -eq 30 ]] || {
	printf 'FAIL default per-repo timeout did not inherit the enclosing stage ceiling\n' >&2
	exit 1
}
export PULSE_TODO_SYNC_REPO_TIMEOUT=7

sync_rc=0
sync_todo_refs_all_repos || sync_rc=$?
call_count=$(wc -l <"$CALL_LOG" | tr -d ' ')
timeout_count=$(wc -l <"$TIMEOUT_LOG" | tr -d ' ')
max_active=$(<"$MAX_ACTIVE_FILE")
remaining_active=$(_test_active_count)

[[ "$sync_rc" -eq 1 ]] || {
	printf 'FAIL aggregate sync did not preserve a child failure: rc=%s\n' "$sync_rc" >&2
	exit 1
}
[[ "$call_count" -eq 6 && "$timeout_count" -eq 6 ]] || {
	printf 'FAIL aggregate sync did not run all repositories: calls=%s timeouts=%s\n' \
		"$call_count" "$timeout_count" >&2
	exit 1
}
[[ "$max_active" -eq 2 && "$remaining_active" -eq 0 ]] || {
	printf 'FAIL aggregate sync violated its concurrency bound: max=%s remaining=%s\n' \
		"$max_active" "$remaining_active" >&2
	exit 1
}
if grep -Evq '\|7$' "$TIMEOUT_LOG"; then
	printf 'FAIL aggregate sync did not apply the configured per-repo timeout\n' >&2
	exit 1
fi
grep -q 'scheduled=6 failures=1 parallelism=2 per_repo_timeout=7s' "$WRAPPER_LOGFILE" || {
	printf 'FAIL aggregate sync omitted bounded batch telemetry\n' >&2
	exit 1
}

# A retry must consume only time remaining in the aggregate stage. Simulate a
# retryable first pass that leaves three seconds after the five-second guard;
# the old code would incorrectly grant a fresh ten-second per-repo timeout.
original_sync_definition=$(declare -f sync_todo_refs_for_repo)
retry_repos_json="${TEST_ROOT}/retry-repos.json"
jq -cn --arg slug owner/repo-retry --arg path "${TEST_ROOT}/repo-1" \
	'{initialized_repos:[{slug:$slug,path:$path,pulse:true,local_only:false}]}' >"$retry_repos_json"
export REPOS_JSON="$retry_repos_json"
export PRE_RUN_STAGE_TIMEOUT=15
export PULSE_TODO_SYNC_REPO_TIMEOUT=10
export PULSE_TODO_SYNC_RETRY_TIMEOUT=10
: >"$TIMEOUT_LOG"
TEST_NOW=100
date() {
	local format="${1:-}"
	if [[ "$format" == "+%s" ]]; then
		printf '%s\n' "$TEST_NOW"
		return 0
	fi
	command date "$@"
	return $?
}
sync_todo_refs_for_repo() {
	local repo_slug="$1"
	local repo_path="$2"
	: "$repo_slug" "$repo_path"
	retry_attempt=$((retry_attempt + 1))
	if [[ "$retry_attempt" -eq 1 ]]; then
		TEST_NOW=107
		return 25
	fi
	return 0
}
retry_attempt=0
retry_rc=0
sync_todo_refs_all_repos || retry_rc=$?
eval "$original_sync_definition"
unset -f date
[[ "$retry_rc" -eq 0 ]] || {
	printf 'FAIL aggregate retry did not complete within its shared budget: rc=%s\n' "$retry_rc" >&2
	exit 1
}
if ! grep -qx 'sync_todo_refs_repo_1|5' "$TIMEOUT_LOG" || ! grep -qx 'sync_todo_refs_repo_1|3' "$TIMEOUT_LOG"; then
	printf 'FAIL aggregate retry received a fresh per-repo timeout\n' >&2
	exit 1
fi
grep -q 'status=retrying repo=owner/repo-retry attempt=2 reason=remote_advanced timeout=3s' "$WRAPPER_LOGFILE" || {
	printf 'FAIL aggregate retry omitted remaining-budget diagnostics\n' >&2
	exit 1
}

# An unchanged typed mismatch has no safe recreate action. It must remain a
# truthful child failure without consuming the bounded remote-advance retry.
: >"$CALL_LOG"
: >"$TIMEOUT_LOG"
sync_todo_refs_for_repo() {
	local repo_slug="$1"
	local repo_path="$2"
	: "$repo_path"
	printf '%s\n' "$repo_slug" >>"$CALL_LOG"
	return 24
}
unchanged_rc=0
_pulse_sync_todo_repo_bounded owner/repo-unchanged "${TEST_ROOT}/repo-1" 10 1 || unchanged_rc=$?
eval "$original_sync_definition"
[[ "$unchanged_rc" -eq 24 ]] || {
	printf 'FAIL unchanged snapshot mismatch lost its typed result: rc=%s\n' "$unchanged_rc" >&2
	exit 1
}
[[ $(wc -l <"$CALL_LOG" | tr -d ' ') -eq 1 ]] || {
	printf 'FAIL unchanged snapshot mismatch consumed a useless recreation retry\n' >&2
	exit 1
}

# Absent root TODO.md: skip only when trusted registration metadata says
# planning is not enabled; every other case stays a visible failure, and a
# present legacy TODO keeps running all sync stages. Owned workspaces are
# always cleaned.
absent_remote="${TEST_ROOT}/absent-remote.git"
absent_clone="${TEST_ROOT}/absent-clone"
legacy_remote="${TEST_ROOT}/legacy-remote.git"
legacy_clone="${TEST_ROOT}/legacy-clone"
for fixture in "absent:$absent_remote:$absent_clone:README.md" "legacy:$legacy_remote:$legacy_clone:TODO.md"; do
	IFS=: read -r _fx_name fx_remote fx_clone fx_file <<<"$fixture"
	"$TEST_NATIVE_GIT" init --bare --quiet --initial-branch=main "$fx_remote"
	"$TEST_NATIVE_GIT" clone --quiet "$fx_remote" "$fx_clone" 2>/dev/null
	"$TEST_NATIVE_GIT" -C "$fx_clone" config user.email test@example.com
	"$TEST_NATIVE_GIT" -C "$fx_clone" config user.name Test
	"$TEST_NATIVE_GIT" -C "$fx_clone" config commit.gpgsign false
	printf '%s\n' '- [ ] t1 fixture' >"${fx_clone}/${fx_file}"
	"$TEST_NATIVE_GIT" -C "$fx_clone" add "$fx_file"
	"$TEST_NATIVE_GIT" -C "$fx_clone" commit --quiet -m seed
	"$TEST_NATIVE_GIT" -C "$fx_clone" push --quiet origin main
	"$TEST_NATIVE_GIT" --git-dir="$fx_remote" symbolic-ref HEAD refs/heads/main
done
STAGE_LOG="${TEST_ROOT}/stages.log"
export REPOS_JSON="${TEST_ROOT}/planning-repos.json"
eval "$real_sync_definition"
original_stage_definition=$(declare -f _pulse_run_issue_sync_stage)
_pulse_run_issue_sync_stage() {
	printf '%s\n' "$2" >>"$STAGE_LOG"
	return 1
}
write_planning_repos() {
	local features_json="$1"
	jq -cn --argjson features "$features_json" --arg path "$absent_clone" \
		'{initialized_repos:[{slug:"owner/absent",path:$path,pulse:true,features:$features}]}' >"$REPOS_JSON"
	return 0
}
run_absent_case() {
	local expected_rc="$1" expected_log="$2" case_rc=0
	: >"$STAGE_LOG"
	: >"$WRAPPER_LOGFILE"
	sync_todo_refs_for_repo owner/absent "$absent_clone" || case_rc=$?
	[[ "$case_rc" -eq "$expected_rc" ]] || {
		printf 'FAIL absent TODO case expected rc=%s got %s (%s)\n' "$expected_rc" "$case_rc" "$expected_log" >&2
		exit 1
	}
	grep -q "$expected_log" "$WRAPPER_LOGFILE" || {
		printf 'FAIL absent TODO case missing log %s\n' "$expected_log" >&2
		exit 1
	}
	[[ ! -s "$STAGE_LOG" ]] || {
		printf 'FAIL absent TODO case ran issue-sync stages\n' >&2
		exit 1
	}
	grep -q 'workspace cleanup outcome=removed' "$WRAPPER_LOGFILE" || {
		printf 'FAIL absent TODO case did not clean its workspace\n' >&2
		exit 1
	}
	return 0
}
write_planning_repos '["code-quality"]'
run_absent_case 0 'status=skipped reason=planning_not_enabled repo=owner/absent'
write_planning_repos '["code-quality","planning"]'
run_absent_case 1 'reason=missing_planning_file repo=owner/absent'
write_planning_repos '"planning"'
run_absent_case 1 'reason=planning_intent_unknown repo=owner/absent'
jq -cn --arg path "$absent_clone" \
	'{initialized_repos:[{slug:"owner/absent",path:$path,features:["planning"]},{slug:"owner/absent",path:$path,features:[]}]}' >"$REPOS_JSON"
run_absent_case 1 'reason=planning_intent_contradictory repo=owner/absent'
rm -f "$REPOS_JSON"
run_absent_case 1 'reason=planning_intent_unknown repo=owner/absent'

: >"$STAGE_LOG"
legacy_rc=0
sync_todo_refs_for_repo owner/legacy "$legacy_clone" || legacy_rc=$?
[[ "$legacy_rc" -eq 1 && $(wc -l <"$STAGE_LOG" | tr -d ' ') -eq 4 ]] || {
	printf 'FAIL present legacy TODO did not run all sync stages: rc=%s\n' "$legacy_rc" >&2
	exit 1
}
eval "$original_stage_definition"
unset -f write_planning_repos run_absent_case
eval "$original_sync_definition"
export REPOS_JSON="$retry_repos_json"

# The aggregate deadline is capped before spawning any repository job.
# shellcheck source=../process-safety-lib.sh
source "${SCRIPTS_DIR}/process-safety-lib.sh"
# shellcheck source=../worker-lifecycle-common.sh
source "${SCRIPTS_DIR}/worker-lifecycle-common.sh"
# shellcheck source=../pulse-watchdog.sh
source "${SCRIPTS_DIR}/pulse-watchdog.sh"
real_run_stage_definition=$(declare -f run_stage_with_timeout)
original_bounded_definition=$(declare -f _pulse_sync_todo_repo_bounded)
PULSE_START_EPOCH=0 PULSE_STALE_THRESHOLD=1800 PULSE_LOCK_MAX_AGE_S=1100
date() { [[ "${1:-}" == '+%s' ]] || return 1; printf '1000\n'; return 0; }
_pulse_sync_todo_repo_bounded() { printf '%s\n' "$5" >>"$CALL_LOG"; return 0; }
: >"$CALL_LOG"
sync_todo_refs_all_repos
unset -f date
eval "$original_bounded_definition"
unset PULSE_START_EPOCH PULSE_STALE_THRESHOLD PULSE_LOCK_MAX_AGE_S
[[ "$(<"$CALL_LOG")" == 1010 ]] || {
	printf 'FAIL TODO aggregate deadline exceeded cycle budget: %s\n' "$(<"$CALL_LOG")" >&2
	exit 1
}

# Verify non-FIFO slot reaping, next-cycle starvation priority, and explicit timeout telemetry.
# Restore the lightweight run_stage_with_timeout mock overridden by sourcing pulse-watchdog.sh.
run_stage_with_timeout() {
	local stage_name="$1"
	local timeout_secs="$2"
	shift 2
	printf '%s|%s\n' "$stage_name" "$timeout_secs" >>"$TIMEOUT_LOG"
	"$@"
	return $?
}

assert_first_repo() {
	local expected="$1"
	local log_file="$2"
	local actual=""
	actual=$(head -n 1 "$log_file")
	if [[ "$actual" != "$expected" ]]; then
		printf 'FAIL expected first repo %s got %s\n' "$expected" "$actual" >&2
		return 1
	fi
	return 0
}
export REPOS_JSON="${TEST_ROOT}/repos.json"
export AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE="${TEST_ROOT}/pulse-todo-sync-state.json"
export PULSE_TODO_SYNC_PARALLELISM=2
export PULSE_TODO_SYNC_REPO_TIMEOUT=10
export PRE_RUN_STAGE_TIMEOUT=30
rm -f "$AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE"

# 1. Non-FIFO slot reaping: a slow repo in slot 0 must not stall fast repos in slot 1.
ORDER_LOG="${TEST_ROOT}/completion-order.log"
: >"$ORDER_LOG"
: >"$WRAPPER_LOGFILE"
sync_todo_refs_for_repo() {
	local repo_slug="$1"
	local repo_path="$2"
	: "$repo_path"
	if [[ "$repo_slug" == "owner/repo-1" ]]; then
		sleep 0.6
	else
		sleep 0.02
	fi
	printf '%s\n' "$repo_slug" >>"$ORDER_LOG"
	return 0
}
fifo_rc=0
sync_todo_refs_all_repos || fifo_rc=$?
[[ "$fifo_rc" -eq 0 ]] || {
	printf 'FAIL non-FIFO slot reaping batch failed: rc=%s\n' "$fifo_rc" >&2
	exit 1
}
last_finished=$(tail -n 1 "$ORDER_LOG")
[[ "$last_finished" == "owner/repo-1" ]] || {
	printf 'FAIL slow repo in slot 0 blocked faster repos (last=%s)\n' "$last_finished" >&2
	cat "$ORDER_LOG" >&2
	exit 1
}

# 2. Starvation priority + timeout telemetry: timed-out/failed repos run first next cycle.
START_LOG="${TEST_ROOT}/start-order.log"
: >"$START_LOG"
: >"$WRAPPER_LOGFILE"
export PULSE_TODO_SYNC_PARALLELISM=1
sync_todo_refs_for_repo() {
	local repo_slug="$1"
	local repo_path="$2"
	: "$repo_path"
	printf '%s\n' "$repo_slug" >>"$START_LOG"
	if [[ "$repo_slug" == "owner/repo-6" ]]; then
		return 143
	fi
	if [[ "$repo_slug" == "owner/repo-5" ]]; then
		# EX_TEMPFAIL stands in for an aggregate_budget skip.
		return 75
	fi
	return 0
}
starve_rc=0
sync_todo_refs_all_repos || starve_rc=$?
[[ "$starve_rc" -eq 1 ]] || {
	printf 'FAIL starvation cycle did not preserve timeout/failure rc=%s\n' "$starve_rc" >&2
	exit 1
}
grep -q 'TODO ref sync status=timeout repo=owner/repo-6 timeout=[0-9]*s rc=143' "$WRAPPER_LOGFILE" || {
	printf 'FAIL missing explicit timeout telemetry for terminated repo\n' >&2
	cat "$WRAPPER_LOGFILE" >&2
	exit 1
}
[[ -s "$AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE" ]] || {
	printf 'FAIL starvation state was not persisted for failed/timed-out repos\n' >&2
	exit 1
}
jq -e '.priority == ["owner/repo-5", "owner/repo-6"]' "$AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE" >/dev/null || {
	printf 'FAIL persisted priority did not record budget-skip and timeout repos\n' >&2
	cat "$AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE" >&2
	exit 1
}

: >"$START_LOG"
sync_todo_refs_for_repo() {
	local repo_slug="$1"
	local repo_path="$2"
	: "$repo_path"
	printf '%s\n' "$repo_slug" >>"$START_LOG"
	return 0
}
recover_rc=0
sync_todo_refs_all_repos || recover_rc=$?
[[ "$recover_rc" -eq 0 ]] || {
	printf 'FAIL recovery cycle failed: rc=%s\n' "$recover_rc" >&2
	exit 1
}
first_two=$(head -n 2 "$START_LOG" | tr '\n' ',')
[[ "$first_two" == "owner/repo-5,owner/repo-6," ]] || {
	printf 'FAIL previously starved repos did not run first on next cycle (got %s)\n' "$first_two" >&2
	cat "$START_LOG" >&2
	exit 1
}
jq -e '.priority == [] and .cursor == 3' "$AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE" >/dev/null || {
	printf 'FAIL healthy cycle did not clear priority and advance the rotation cursor\n' >&2
	cat "$AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE" >&2
	exit 1
}

# 3. Round-robin rotation: the next cycle must start where the previous one left
# off instead of restarting at repos.json index 0.
: >"$START_LOG"
rotate_rc=0
sync_todo_refs_all_repos || rotate_rc=$?
[[ "$rotate_rc" -eq 0 ]] || {
	printf 'FAIL rotation cycle failed: rc=%s\n' "$rotate_rc" >&2
	exit 1
}
assert_first_repo "owner/repo-4" "$START_LOG" || exit 1

# 4. GH#43714: deferred repos (exit 5) are non-failures and do not enter starvation priority.
: >"$WRAPPER_LOGFILE"
sync_todo_refs_for_repo() {
	local repo_slug="$1"
	local repo_path="$2"
	: "$repo_path"
	if [[ "$repo_slug" == "owner/repo-2" ]]; then
		return 5
	fi
	return 0
}
defer_batch_rc=0
sync_todo_refs_all_repos || defer_batch_rc=$?
[[ "$defer_batch_rc" -eq 0 ]] || {
	printf 'FAIL deferred repo (rc=5) caused batch failure: rc=%s\n' "$defer_batch_rc" >&2
	exit 1
}
jq -e '.priority == []' "$AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE" >/dev/null || {
	printf 'FAIL deferred repo (rc=5) entered starvation priority\n' >&2
	cat "$AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE" >&2
	exit 1
}
grep -q 'TODO ref sync batch completed scheduled=6 failures=0' "$WRAPPER_LOGFILE" || {
	printf 'FAIL deferred repo incremented batch failure counter\n' >&2
	cat "$WRAPPER_LOGFILE" >&2
	exit 1
}

# Restore real run_stage_with_timeout for GH#43742 watchdog/deadline/interruption tests.
mock_run_stage_definition=$(declare -f run_stage_with_timeout)
eval "$real_run_stage_definition"

# 5. GH#43742: Shortened outer PULSE_STAGE_DEADLINE_EPOCH stops cleanly without
# outer watchdog kill, does not log unstarted repos as status=timeout, preserves
# status=timeout for a repo that really exceeded its budget, and runs deferred
# repos first on the next pass.
rm -f "$AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE"
: >"$START_LOG"
: >"$WRAPPER_LOGFILE"
export REPOS_JSON="${TEST_ROOT}/repos.json"
export PRE_RUN_STAGE_TIMEOUT=600
export PULSE_TODO_SYNC_REPO_TIMEOUT=600
export PULSE_TODO_SYNC_RETRY_TIMEOUT=60
export PULSE_TODO_SYNC_PARALLELISM=1
export AIDEVOPS_PULSE_STAGE_CYCLE_CLAMP=0
_pulse_refresh_repo() {
	local repo_path="$1"
	: "$repo_path"
	return 0
}
sync_todo_refs_for_repo() {
	local repo_slug="$1"
	local repo_path="$2"
	: "$repo_path"
	printf '%s\n' "$repo_slug" >>"$START_LOG"
	if [[ "$repo_slug" == "owner/repo-2" ]]; then
		sleep 30
		return 0
	fi
	sleep 0.2
	return 0
}
short_stage_rc=0
run_stage_with_timeout "sync_todo_refs_all_repos" 22 sync_todo_refs_all_repos || short_stage_rc=$?
[[ "$short_stage_rc" -eq 1 && "${_PULSE_STAGE_LAST_OUTCOME:-}" == "failed" ]] || {
	printf 'FAIL shortened outer stage was killed or returned unexpected status: rc=%s outcome=%s\n' \
		"$short_stage_rc" "${_PULSE_STAGE_LAST_OUTCOME:-}" >&2
	cat "$WRAPPER_LOGFILE" >&2
	exit 1
}
if grep -q 'Stage timeout: sync_todo_refs_all_repos' "$WRAPPER_LOGFILE"; then
	printf 'FAIL outer stage watchdog killed sync_todo_refs_all_repos instead of stopping cleanly\n' >&2
	cat "$WRAPPER_LOGFILE" >&2
	exit 1
fi
grep -Eq 'TODO ref sync status=timeout repo=owner/repo-2 timeout=[1-3]s rc=124 elapsed=[0-9]+s' "$WRAPPER_LOGFILE" || {
	printf 'FAIL genuinely timed-out repo did not log bounded timeout telemetry\n' >&2
	cat "$WRAPPER_LOGFILE" >&2
	exit 1
}
for unstarted_repo in owner/repo-3 owner/repo-4 owner/repo-5 owner/repo-6; do
	if grep -qx "$unstarted_repo" "$START_LOG"; then
		printf 'FAIL unstarted repo %s launched after outer stage budget expired\n' "$unstarted_repo" >&2
		cat "$START_LOG" >&2
		exit 1
	fi
	if grep -q "status=timeout repo=${unstarted_repo}" "$WRAPPER_LOGFILE"; then
		printf 'FAIL unstarted repo %s was falsely logged as status=timeout\n' "$unstarted_repo" >&2
		cat "$WRAPPER_LOGFILE" >&2
		exit 1
	fi
	grep -q "TODO ref sync status=skipped reason=cycle_budget repo=${unstarted_repo}" "$WRAPPER_LOGFILE" || {
		printf 'FAIL unstarted repo %s missing cycle_budget skip telemetry\n' "$unstarted_repo" >&2
		cat "$WRAPPER_LOGFILE" >&2
		exit 1
	}
done
jq -e '.priority == ["owner/repo-2", "owner/repo-3", "owner/repo-4", "owner/repo-5", "owner/repo-6"]' \
	"$AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE" >/dev/null || {
	printf 'FAIL shortened stage did not persist priority state for timed-out and unstarted repos\n' >&2
	cat "$AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE" >&2
	exit 1
}
: >"$START_LOG"
sync_todo_refs_for_repo() {
	local repo_slug="$1"
	local repo_path="$2"
	: "$repo_path"
	printf '%s\n' "$repo_slug" >>"$START_LOG"
	return 0
}
next_pass_rc=0
sync_todo_refs_all_repos || next_pass_rc=$?
[[ "$next_pass_rc" -eq 0 ]] || {
	printf 'FAIL next pass after shortened stage failed: rc=%s\n' "$next_pass_rc" >&2
	exit 1
}
assert_first_repo "owner/repo-2" "$START_LOG" || exit 1
deferred_order=$(head -n 5 "$START_LOG" | tr '\n' ',')
[[ "$deferred_order" == "owner/repo-2,owner/repo-3,owner/repo-4,owner/repo-5,owner/repo-6," ]] || {
	printf 'FAIL deferred repos did not run first in order on next pass (got %s)\n' "$deferred_order" >&2
	cat "$START_LOG" >&2
	exit 1
}
jq -e '.priority == []' "$AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE" >/dev/null || {
	printf 'FAIL healthy next pass did not clear deferred priority list\n' >&2
	cat "$AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE" >&2
	exit 1
}

# 6. GH#43742: Pre-start cycle deferral (124 with _PULSE_STAGE_LAST_OUTCOME=deferred)
# maps to EX_TEMPFAIL (75) without status=timeout, preserves run_stage_with_timeout's
# shared 124 contract, and keeps true timeouts classified as status=timeout.
: >"$CALL_LOG"
: >"$WRAPPER_LOGFILE"
export AIDEVOPS_PULSE_STAGE_CYCLE_CLAMP=1
now_epoch=$(date +%s)
export PULSE_START_EPOCH="$now_epoch"
export PULSE_STALE_THRESHOLD=100
export PULSE_LOCK_MAX_AGE_S=100
export AIDEVOPS_PULSE_CYCLE_FINALISE_RESERVE_S=90
# Remaining cycle budget is 10s (< 15s floor), so run_stage_with_timeout defers pre-start.
direct_defer_rc=0
run_stage_with_timeout "sync_todo_refs_direct_defer" 30 \
	bash -c "printf 'started\n' >>\"$CALL_LOG\"" || direct_defer_rc=$?
[[ "$direct_defer_rc" -eq 124 && "${_PULSE_STAGE_LAST_OUTCOME:-}" == "deferred" && ! -s "$CALL_LOG" ]] || {
	printf 'FAIL run_stage_with_timeout did not preserve 124 + deferred outcome: rc=%s outcome=%s\n' \
		"$direct_defer_rc" "${_PULSE_STAGE_LAST_OUTCOME:-}" >&2
	exit 1
}
_pulse_refresh_repo() {
	local repo_path="$1"
	printf 'refresh:%s\n' "$repo_path" >>"$CALL_LOG"
	return 0
}
sync_todo_refs_for_repo() {
	local repo_slug="$1"
	printf 'sync:%s\n' "$repo_slug" >>"$CALL_LOG"
	return 0
}
bounded_defer_rc=0
_pulse_sync_todo_repo_bounded "owner/repo-deferred" "${TEST_ROOT}/repo-1" 30 1 || bounded_defer_rc=$?
[[ "$bounded_defer_rc" -eq 75 ]] || {
	printf 'FAIL pre-start cycle deferral did not map to priority path (75): rc=%s\n' "$bounded_defer_rc" >&2
	exit 1
}
[[ ! -s "$CALL_LOG" ]] || {
	printf 'FAIL pre-start cycle deferral invoked refresh or sync\n' >&2
	cat "$CALL_LOG" >&2
	exit 1
}
grep -q 'TODO ref sync status=skipped reason=cycle_budget repo=owner/repo-deferred job=1' "$WRAPPER_LOGFILE" || {
	printf 'FAIL pre-start cycle deferral missing cycle_budget skip log\n' >&2
	cat "$WRAPPER_LOGFILE" >&2
	exit 1
}
if grep -q 'status=timeout repo=owner/repo-deferred' "$WRAPPER_LOGFILE"; then
	printf 'FAIL pre-start cycle deferral was falsely logged as status=timeout\n' >&2
	cat "$WRAPPER_LOGFILE" >&2
	exit 1
fi

# 6b. Pre-start cycle deferral on attempt 2 (retry) also maps to 75 without status=timeout.
: >"$WRAPPER_LOGFILE"
_pulse_cycle_remaining_seconds_orig=$(declare -f _pulse_cycle_remaining_seconds)
retry_defer_counter="${TEST_ROOT}/retry-defer-count"
printf '0\n' >"$retry_defer_counter"
_pulse_cycle_remaining_seconds() {
	local count=0
	count=$(<"$retry_defer_counter")
	count=$((count + 1))
	printf '%s\n' "$count" >"$retry_defer_counter"
	if [[ "$count" -eq 1 ]]; then
		printf '30\n'
	else
		printf '10\n'
	fi
	return 0
}
sync_todo_refs_for_repo() {
	local repo_slug="$1"
	local repo_path="$2"
	: "$repo_slug" "$repo_path"
	return 25
}
retry_defer_rc=0
_pulse_sync_todo_repo_bounded "owner/repo-retry-defer" "${TEST_ROOT}/repo-1" 30 1 || retry_defer_rc=$?
eval "$_pulse_cycle_remaining_seconds_orig"
[[ "$retry_defer_rc" -eq 75 ]] || {
	printf 'FAIL retry pre-start cycle deferral did not map to 75: rc=%s\n' "$retry_defer_rc" >&2
	exit 1
}
grep -q 'TODO ref sync status=skipped reason=cycle_budget repo=owner/repo-retry-defer job=1 attempt=2' "$WRAPPER_LOGFILE" || {
	printf 'FAIL retry pre-start cycle deferral missing cycle_budget attempt=2 log\n' >&2
	cat "$WRAPPER_LOGFILE" >&2
	exit 1
}
if grep -q 'status=timeout repo=owner/repo-retry-defer' "$WRAPPER_LOGFILE"; then
	printf 'FAIL retry pre-start cycle deferral was falsely logged as status=timeout\n' >&2
	cat "$WRAPPER_LOGFILE" >&2
	exit 1
fi
unset PULSE_START_EPOCH PULSE_STALE_THRESHOLD PULSE_LOCK_MAX_AGE_S AIDEVOPS_PULSE_CYCLE_FINALISE_RESERVE_S

# 6c. True watchdog timeout remains 124 and logs status=timeout with elapsed time.
: >"$WRAPPER_LOGFILE"
export AIDEVOPS_PULSE_STAGE_CYCLE_CLAMP=0
_pulse_refresh_repo() {
	local repo_path="$1"
	: "$repo_path"
	return 0
}
sync_todo_refs_for_repo() {
	sleep 30
	return 0
}
true_timeout_rc=0
_pulse_sync_todo_repo_bounded "owner/repo-true-timeout" "${TEST_ROOT}/repo-1" 1 1 || true_timeout_rc=$?
[[ "$true_timeout_rc" -eq 124 && "${_PULSE_STAGE_LAST_OUTCOME:-}" == "timeout" ]] || {
	printf 'FAIL true timeout did not retain 124 + timeout outcome: rc=%s outcome=%s\n' \
		"$true_timeout_rc" "${_PULSE_STAGE_LAST_OUTCOME:-}" >&2
	exit 1
}
grep -Eq 'TODO ref sync status=timeout repo=owner/repo-true-timeout timeout=1s rc=124 elapsed=[0-9]+s' "$WRAPPER_LOGFILE" || {
	printf 'FAIL true timeout missing bounded status=timeout telemetry\n' >&2
	cat "$WRAPPER_LOGFILE" >&2
	exit 1
}

# 7. GH#43742: Slow _pulse_refresh_repo is bounded inside the repo stage timeout,
# and budget consumed during refresh prevents an unbounded retry.
: >"$CALL_LOG"
: >"$WRAPPER_LOGFILE"
_pulse_refresh_repo() {
	sleep 30
	return 0
}
sync_todo_refs_for_repo() {
	printf 'sync_ran\n' >>"$CALL_LOG"
	return 0
}
slow_refresh_rc=0
_pulse_sync_todo_repo_bounded "owner/repo-slow-refresh" "${TEST_ROOT}/repo-1" 1 1 || slow_refresh_rc=$?
[[ "$slow_refresh_rc" -eq 124 && ! -s "$CALL_LOG" ]] || {
	printf 'FAIL slow refresh was not bounded by repo timeout: rc=%s calls=%s\n' \
		"$slow_refresh_rc" "$(wc -l <"$CALL_LOG" | tr -d ' ')" >&2
	exit 1
}
grep -Eq 'TODO ref sync status=timeout repo=owner/repo-slow-refresh timeout=1s rc=124 elapsed=[0-9]+s' "$WRAPPER_LOGFILE" || {
	printf 'FAIL slow refresh timeout missing status=timeout telemetry\n' >&2
	cat "$WRAPPER_LOGFILE" >&2
	exit 1
}

# 7b. Slow refresh consuming remaining aggregate budget skips retry with 75.
: >"$CALL_LOG"
: >"$WRAPPER_LOGFILE"
eval "$mock_run_stage_definition"
TEST_NOW=100
date() {
	local format="${1:-}"
	if [[ "$format" == "+%s" ]]; then
		printf '%s\n' "$TEST_NOW"
		return 0
	fi
	command date "$@"
	return $?
}
_pulse_refresh_repo() {
	TEST_NOW=111
	return 0
}
sync_todo_refs_for_repo() {
	printf 'sync_attempt\n' >>"$CALL_LOG"
	return 25
}
refresh_budget_rc=0
_pulse_sync_todo_repo_bounded "owner/repo-refresh-budget" "${TEST_ROOT}/repo-1" 10 1 115 || refresh_budget_rc=$?
unset -f date
eval "$real_run_stage_definition"
[[ "$refresh_budget_rc" -eq 75 && $(wc -l <"$CALL_LOG" | tr -d ' ') -eq 1 ]] || {
	printf 'FAIL slow refresh did not block retry after consuming aggregate budget: rc=%s calls=%s\n' \
		"$refresh_budget_rc" "$(wc -l <"$CALL_LOG" | tr -d ' ')" >&2
	exit 1
}
grep -q 'TODO ref sync status=retry_exhausted reason=aggregate_budget repo=owner/repo-refresh-budget job=1' "$WRAPPER_LOGFILE" || {
	printf 'FAIL slow refresh retry skip missing retry_exhausted telemetry\n' >&2
	cat "$WRAPPER_LOGFILE" >&2
	exit 1
}

# 8. GH#43742: Forced interruption (SIGKILL, no exit trap) preserves the atomic
# parent checkpoint of unfinished and unscheduled repos + cursor, and the next
# pass starts with the interrupted repo first.
rm -f "$AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE" "${TEST_ROOT}/repo2-started" "${TEST_ROOT}/repo2.pid"
: >"$START_LOG"
: >"$WRAPPER_LOGFILE"
export REPOS_JSON="${TEST_ROOT}/repos.json"
export PRE_RUN_STAGE_TIMEOUT=60
export PULSE_TODO_SYNC_REPO_TIMEOUT=30
export PULSE_TODO_SYNC_PARALLELISM=1
export AIDEVOPS_PULSE_STAGE_CYCLE_CLAMP=0
_pulse_refresh_repo() {
	local repo_path="$1"
	: "$repo_path"
	return 0
}
sync_todo_refs_for_repo() {
	local repo_slug="$1"
	local repo_path="$2"
	: "$repo_path"
	if [[ "$repo_slug" == "owner/repo-2" ]]; then
		sleep 60 &
		printf '%s\n' "$!" >"${TEST_ROOT}/repo2.pid"
		: >"${TEST_ROOT}/repo2-started"
		wait "$!" || true
		return 0
	fi
	return 0
}
(
	sync_todo_refs_all_repos
) &
kill_stage_pid=$!
waited_ticks=0
while [[ ! -f "${TEST_ROOT}/repo2-started" && "$waited_ticks" -lt 200 ]]; do
	sleep 0.05
	waited_ticks=$((waited_ticks + 1))
done
[[ -f "${TEST_ROOT}/repo2-started" ]] || {
	kill -9 "$kill_stage_pid" 2>/dev/null || true
	wait "$kill_stage_pid" 2>/dev/null || true
	printf 'FAIL forced-interruption fixture did not reach owner/repo-2\n' >&2
	exit 1
}
kill -9 "$kill_stage_pid" 2>/dev/null || true
wait "$kill_stage_pid" 2>/dev/null || true
if [[ -s "${TEST_ROOT}/repo2.pid" ]]; then
	_force_kill_tree "$(<"${TEST_ROOT}/repo2.pid")" || true
fi
jq -e '.priority == ["owner/repo-2", "owner/repo-3", "owner/repo-4", "owner/repo-5", "owner/repo-6"] and .cursor == 1' \
	"$AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE" >/dev/null || {
	printf 'FAIL hard kill lost incremental priority/cursor checkpoint\n' >&2
	cat "$AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE" >&2
	exit 1
}
: >"$START_LOG"
sync_todo_refs_for_repo() {
	local repo_slug="$1"
	local repo_path="$2"
	: "$repo_path"
	printf '%s\n' "$repo_slug" >>"$START_LOG"
	return 0
}
resume_after_kill_rc=0
sync_todo_refs_all_repos || resume_after_kill_rc=$?
[[ "$resume_after_kill_rc" -eq 0 ]] || {
	printf 'FAIL recovery pass after hard kill failed: rc=%s\n' "$resume_after_kill_rc" >&2
	exit 1
}
assert_first_repo "owner/repo-2" "$START_LOG" || exit 1
kill_resume_order=$(head -n 5 "$START_LOG" | tr '\n' ',')
[[ "$kill_resume_order" == "owner/repo-2,owner/repo-3,owner/repo-4,owner/repo-5,owner/repo-6," ]] || {
	printf 'FAIL recovery pass after hard kill did not run unfinished/unscheduled repos first (got %s)\n' "$kill_resume_order" >&2
	cat "$START_LOG" >&2
	exit 1
}

printf 'PASS TODO reference sync uses bounded parallel jobs and preserves aggregate retry budgets\n'
