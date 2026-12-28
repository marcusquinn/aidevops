#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
WRAPPER_SCRIPT="${SCRIPT_DIR}/../pulse-wrapper.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0
PS_MOCK_OUTPUT=""
PS_MOCK_UID_AWARE=0
GH_ISSUE_LIST_JSON="[]"
GH_ISSUE_LIST_EXIT=0
GH_ISSUE_LIST_ERR=""
GH_PR_LIST_JSON="[]"
GH_PR_CHECK_STATUS_JSON="[]"
TEST_ROOT=""
ORIGINAL_HOME="${HOME}"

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

setup_test_env() {
	TEST_ROOT=$(mktemp -d)
	export HOME="${TEST_ROOT}/home"
	export AIDEVOPS_TEMP_DIR="${TEST_ROOT}/tmp"
	export PULSE_JITTER_MAX=0
	mkdir -p "${HOME}/.aidevops/logs" "$AIDEVOPS_TEMP_DIR"
	# shellcheck source=/dev/null
	source "$WRAPPER_SCRIPT"

	# Override gh wrapper functions AFTER sourcing pulse-wrapper.sh so these
	# definitions shadow the real implementations.  gh_issue_list and gh_pr_list
	# call _gh_with_timeout which invokes the external `timeout` binary; that
	# spawns a new process which cannot see shell-function stubs.  Overriding at
	# this level bypasses _gh_with_timeout entirely and is the canonical test
	# pattern (see test-large-file-gate-dedup.sh:94-131).
	gh_issue_list() {
		if [[ "$GH_ISSUE_LIST_EXIT" -ne 0 ]]; then
			printf '%s\n' "$GH_ISSUE_LIST_ERR" >&2
			return "$GH_ISSUE_LIST_EXIT"
		fi
		printf '%s\n' "$GH_ISSUE_LIST_JSON"
		return 0
	}

	gh_pr_list() {
		printf '%s\n' "$GH_PR_LIST_JSON"
		return 0
	}

	# GH#21799: gh_pr_check_status_rest_batch replaces statusCheckRollup in
	# count_runnable_candidates.  Return pre-set per-test check status JSON.
	gh_pr_check_status_rest_batch() {
		printf '%s\n' "$GH_PR_CHECK_STATUS_JSON"
		return 0
	}

	return 0
}

teardown_test_env() {
	export HOME="$ORIGINAL_HOME"
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	return 0
}

ps() {
	if [[ "${2:-}" == "uid,pid,stat,etime,command" && "$PS_MOCK_UID_AWARE" -eq 0 ]]; then
		printf '%s\n' "$PS_MOCK_OUTPUT" | awk -v uid="$(command id -u)" '{ print uid, $0 }'
	else
		printf '%s\n' "$PS_MOCK_OUTPUT"
	fi
	return 0
}

gh() {
	if [[ "${1:-}" == "issue" && "${2:-}" == "list" ]]; then
		printf '%s\n' "$GH_ISSUE_LIST_JSON"
		return 0
	fi

	if [[ "${1:-}" == "pr" && "${2:-}" == "list" ]]; then
		printf '%s\n' "$GH_PR_LIST_JSON"
		return 0
	fi

	if [[ "${1:-}" == "api" && "${2:-}" == "user" ]]; then
		printf 'owner\n'
		return 0
	fi

	printf 'unsupported gh invocation in test stub\n' >&2
	return 1
}

run_count() {
	local mock_output="$1"
	PS_MOCK_UID_AWARE=0
	PS_MOCK_OUTPUT="$mock_output"
	count_active_workers
	return 0
}

test_foreign_workers_leave_runner_capacity_free() {
	local own_uid foreign_uid output
	own_uid=$(command id -u)
	foreign_uid=$((own_uid + 1))
	PS_MOCK_UID_AWARE=1
	PS_MOCK_OUTPUT="${foreign_uid} 501 S 00:30 /opt/bin/.opencode run --session-key issue-6001 --dir /repo-a /full-loop
${foreign_uid} 502 S 00:20 /opt/bin/.opencode run --session-key issue-6002 --dir /repo-b /full-loop"
	output=$(count_active_workers)
	PS_MOCK_UID_AWARE=0

	if [[ "$output" == "0" ]]; then
		print_result "foreign workers do not consume runner-local capacity" 0
		return 0
	fi
	print_result "foreign workers do not consume runner-local capacity" 1 \
		"Expected zero owned workers, got '${output}'"
	return 0
}

test_counts_workers_and_ignores_supervisor_session() {
	local output
	output=$(run_count "/usr/local/bin/.opencode run --dir /repo-a --title \"Issue #100\" \"/full-loop Implement issue #100\"
/usr/local/bin/.opencode run --dir /repo-b --title \"Issue #101 mentions /pulse\" \"/full-loop Implement issue #101 -- pulse reliability\"
/usr/local/bin/.opencode run --role pulse --session-key supervisor-pulse --dir /repo-a --title \"Supervisor Pulse\" --prompt \"/pulse state includes /full-loop markers\"
/usr/local/bin/.opencode run --dir /repo-c --title \"Routine\" \"/routine check\"")

	if [[ "$output" == "2" ]]; then
		print_result "counts full-loop workers without broad /pulse exclusions" 0
		return 0
	fi

	print_result "counts full-loop workers without broad /pulse exclusions" 1 "Expected 2 active workers, got '${output}'"
	return 0
}

test_returns_zero_when_no_full_loop_workers() {
	local output
	output=$(run_count "/usr/local/bin/.opencode run --role pulse --session-key supervisor-pulse --dir /repo-a --title \"Supervisor Pulse\" --prompt \"/pulse\"
/usr/local/bin/.opencode run --dir /repo-c --title \"Routine\" \"/routine check\"")

	if [[ "$output" == "0" ]]; then
		print_result "returns zero when no matching workers exist" 0
		return 0
	fi

	print_result "returns zero when no matching workers exist" 1 "Expected 0 active workers, got '${output}'"
	return 0
}

test_does_not_exclude_non_supervisor_role_pulse_commands() {
	local output
	output=$(run_count "/usr/local/bin/.opencode run --role pulse --session-key another-session --dir /repo-a --title \"Issue #200\" \"/full-loop Implement issue #200\"")

	if [[ "$output" == "1" ]]; then
		print_result "keeps non-supervisor role pulse commands countable" 0
		return 0
	fi

	print_result "keeps non-supervisor role pulse commands countable" 1 "Expected 1 active worker, got '${output}'"
	return 0
}

# Fix #1 & #2: prefetch_active_workers must use the same filter as count_active_workers
# so the snapshot count is consistent with the global capacity counter and the
# supervisor pulse is excluded via token-boundary matching (not substring grep).
test_prefetch_active_workers_excludes_supervisor() {
	PS_MOCK_OUTPUT="1 00:01 /usr/local/bin/.opencode run --dir /repo-a --title \"Issue #100\" \"/full-loop Implement issue #100\"
2 00:02 /usr/local/bin/.opencode run --role pulse --session-key supervisor-pulse --dir /repo-a --title \"Supervisor Pulse\" --prompt \"/pulse state includes /full-loop markers\"
3 00:03 /usr/local/bin/.opencode run --dir /repo-b --title \"Issue #101\" \"/full-loop Implement issue #101\""

	local prefetch_out
	prefetch_out=$(prefetch_active_workers 2>/dev/null)

	# Supervisor pulse must not appear in the snapshot
	if grep -q 'supervisor-pulse' <<<"$prefetch_out"; then
		print_result "prefetch_active_workers excludes supervisor pulse" 1 \
			"Supervisor pulse appeared in prefetch output"
		return 0
	fi

	# Both worker PIDs (1 and 3) must appear
	if grep -q 'PID 1' <<<"$prefetch_out" && grep -q 'PID 3' <<<"$prefetch_out"; then
		print_result "prefetch_active_workers excludes supervisor pulse" 0
		return 0
	fi

	print_result "prefetch_active_workers excludes supervisor pulse" 1 \
		"Expected PIDs 1 and 3 in prefetch output, got: $(echo "$prefetch_out" | grep 'PID' || echo 'none')"
	return 0
}

test_prefetch_active_workers_consistent_with_count() {
	PS_MOCK_OUTPUT="1 00:01 /usr/local/bin/.opencode run --dir /repo-a --title \"Issue #100\" \"/full-loop Implement issue #100\"
2 00:02 /usr/local/bin/.opencode run --role pulse --session-key supervisor-pulse --dir /repo-a --title \"Supervisor Pulse\" --prompt \"/pulse\"
3 00:03 /usr/local/bin/.opencode run --dir /repo-b --title \"Issue #101\" \"/full-loop Implement issue #101\""

	local count_out prefetch_worker_count
	count_out=$(count_active_workers)
	prefetch_worker_count=$(prefetch_active_workers 2>/dev/null | grep -c '^- PID' 2>/dev/null || true)

	if [[ "$count_out" == "$prefetch_worker_count" ]]; then
		print_result "prefetch_active_workers count matches count_active_workers" 0
		return 0
	fi

	print_result "prefetch_active_workers count matches count_active_workers" 1 \
		"count_active_workers=${count_out}, prefetch worker lines=${prefetch_worker_count}"
	return 0
}

# Fix #3: has_worker_for_repo_issue must use exact --dir matching to prevent
# sibling-path false positives (e.g. /tmp/aidevops matching /tmp/aidevops-tools).
test_has_worker_exact_dir_match_no_sibling_false_positive() {
	local repos_json_path="${HOME}/.config/aidevops/repos.json"
	mkdir -p "$(dirname "$repos_json_path")"
	printf '{"initialized_repos":[{"slug":"owner/repo","path":"/tmp/aidevops","pulse":true}]}\n' \
		>"$repos_json_path"
	REPOS_JSON="$repos_json_path"

	# Sibling repo path — must NOT match
	PS_MOCK_OUTPUT="/usr/local/bin/.opencode run --dir /tmp/aidevops-tools --title \"Issue #42\" \"/full-loop Implement issue #42\""

	if has_worker_for_repo_issue "42" "owner/repo"; then
		print_result "has_worker_for_repo_issue rejects sibling-path match" 1 \
			"Sibling path /tmp/aidevops-tools incorrectly matched repo /tmp/aidevops"
		return 0
	fi

	print_result "has_worker_for_repo_issue rejects sibling-path match" 0
	return 0
}

test_has_worker_exact_dir_match_accepts_correct_path() {
	local repos_json_path="${HOME}/.config/aidevops/repos.json"
	mkdir -p "$(dirname "$repos_json_path")"
	printf '{"initialized_repos":[{"slug":"owner/repo","path":"/tmp/aidevops","pulse":true}]}\n' \
		>"$repos_json_path"
	REPOS_JSON="$repos_json_path"

	# Exact repo path — must match
	PS_MOCK_OUTPUT="/usr/local/bin/.opencode run --dir /tmp/aidevops --title \"Issue #42\" \"/full-loop Implement issue #42\""

	if has_worker_for_repo_issue "42" "owner/repo"; then
		print_result "has_worker_for_repo_issue accepts exact path match" 0
		return 0
	fi

	print_result "has_worker_for_repo_issue accepts exact path match" 1 \
		"Exact path /tmp/aidevops was not matched"
	return 0
}

test_counts_review_issue_pr_workers() {
	# GH#12374: /review-issue-pr workers must be counted alongside /full-loop workers.
	local output
	output=$(run_count "/usr/local/bin/.opencode run --dir /repo-a --title \"Issue #300\" \"/review-issue-pr Review issue #300\"
/usr/local/bin/.opencode run --dir /repo-b --title \"Issue #301\" \"/full-loop Implement issue #301\"
/usr/local/bin/.opencode run --dir /repo-c --title \"Issue #302\" \"/review-issue-pr Review issue #302\"")

	if [[ "$output" == "3" ]]; then
		print_result "counts /review-issue-pr workers alongside /full-loop (GH#12374)" 0
		return 0
	fi

	print_result "counts /review-issue-pr workers alongside /full-loop (GH#12374)" 1 "Expected 3 active workers, got '${output}'"
	return 0
}

test_ignores_full_loop_helper_subshells_and_prose_args() {
	# GH#43788: full-loop-helper.sh subshells mentioning a runtime name in free-text
	# args (e.g. --testing "... Claude ...") and non-worker commands mentioning
	# /full-loop + Claude must never inflate active worker counts.
	local own_uid helper_cmd output
	own_uid=$(command id -u)
	helper_cmd="bash /opt/aidevops/agents/scripts/full-loop-helper.sh commit-and-pr --issue 43788 --testing \"Independent Claude review approved\""
	PS_MOCK_UID_AWARE=1
	PS_MOCK_OUTPUT="${own_uid} 801 S 02:10 bash /opt/aidevops/agents/scripts/headless-runtime-helper.sh run --role worker --session-key issue-43788 --dir /repo-a --title \"Issue #43788\"
${own_uid} 802 S 00:05 ${helper_cmd}
${own_uid} 803 S 00:04 ${helper_cmd}
${own_uid} 804 S 00:03 ${helper_cmd}
${own_uid} 805 S 00:02 git commit -m \"fix /full-loop with Claude\""
	output=$(count_active_workers)
	PS_MOCK_UID_AWARE=0
	if [[ "$output" != "1" ]]; then
		print_result "ignores full-loop-helper subshells alongside active worker (GH#43788)" 1 "Expected 1 active worker, got '${output}'"
		return 0
	fi
	print_result "ignores full-loop-helper subshells alongside active worker (GH#43788)" 0

	PS_MOCK_UID_AWARE=1
	PS_MOCK_OUTPUT="${own_uid} 812 S 00:05 ${helper_cmd}
${own_uid} 813 S 00:04 ${helper_cmd}
${own_uid} 814 S 00:03 ${helper_cmd}
${own_uid} 815 S 00:02 gh pr create --body \"Run /full-loop with Claude\""
	output=$(count_active_workers)
	PS_MOCK_UID_AWARE=0
	if [[ "$output" == "0" ]]; then
		print_result "counts zero for full-loop-helper and non-worker prose without a worker (GH#43788)" 0
	else
		print_result "counts zero for full-loop-helper and non-worker prose without a worker (GH#43788)" 1 "Expected 0 active workers, got '${output}'"
	fi
	return 0
}

test_policy_compatible_command_router() {
	local output=""
	output=$(
		get_max_workers_target() { printf '8\n'; }
		count_active_workers() { printf '3\n'; }
		_pulse_wrapper_run_command capacity
	)
	if [[ "$output" == "8|3|5" ]]; then
		print_result "command router exposes capacity without source-and-function shell control" 0
	else
		print_result "command router exposes capacity without source-and-function shell control" 1 "Expected 8|3|5, got '${output}'"
	fi

	output=$(
		list_dispatchable_issue_candidates() { printf '%s|%s\n' "$1" "$2"; }
		_pulse_wrapper_run_command list-candidates owner/repo 25
	)
	if [[ "$output" == "owner/repo|25" ]]; then
		print_result "command router delegates candidate listing to existing guarded implementation" 0
	else
		print_result "command router delegates candidate listing to existing guarded implementation" 1 "Unexpected output: '${output}'"
	fi

	if (_pulse_wrapper_run_command dispatch-foss not-a-number >/dev/null 2>&1); then
		print_result "command router rejects invalid FOSS capacity" 1
	else
		print_result "command router rejects invalid FOSS capacity" 0
	fi

	# GH#34323/GH#34329: conditional callers retain status and delegate output,
	# with exactly one machine-readable result appended.
	local expected_rc="" actual_rc="" stub_rc="" outcome="" expected_output=""
	for expected_rc in 0 1 3; do
		outcome="deferred"
		[[ "$expected_rc" -eq 0 ]] && outcome="launched"
		expected_output=$(printf 'dispatch:7\nPULSE_COMMAND_RESULT command=dispatch rc=%s outcome=%s' "$expected_rc" "$outcome")
		actual_rc=0
		output=$(
			_pulse_wrapper_list_scope() { printf 'owner/repo|%s\n' "$SCRIPT_DIR"; return 0; }
			dispatch_with_dedup() {
				printf 'dispatch:%s\n' "$#"
				return "$stub_rc"
			}
			stub_rc="$expected_rc"
			_pulse_wrapper_run_command dispatch 1 owner/repo "title" "Issue #1" gpt "$SCRIPT_DIR" "prompt"
		) || actual_rc=$?
		if [[ "$actual_rc" == "$expected_rc" && "$output" == "$expected_output" ]]; then
			print_result "command router propagates dispatch status ${expected_rc} in conditional context (GH#34323)" 0
		else
			print_result "command router propagates dispatch status ${expected_rc} in conditional context (GH#34323)" 1 \
				"Expected rc=${expected_rc} output='${expected_output}', got rc=${actual_rc} output='${output}'"
		fi
	done

	return 0
}

test_command_router_outcomes_under_errexit() {
	local output="" expected_rc="" actual_rc="" outcome="" expected_output=""
	# Fresh bash processes exercise the CLI's set -euo pipefail even though this
	# test captures their status with ||. Command substitutions alone disable -e.
	local command_name=""
	for command_name in dispatch repo-cap; do
		for expected_rc in 0 1 3 7; do
			outcome="failed"
			case "${command_name}:${expected_rc}" in
			dispatch:0) outcome="launched" ;;
			dispatch:1 | dispatch:3) outcome="deferred" ;;
			repo-cap:0) outcome="at-cap" ;;
			repo-cap:1) outcome="below-cap" ;;
			esac
			actual_rc=0
			output=$(bash -euo pipefail -c '
				source "$1/pulse-wrapper-commands.sh"
				_pulse_wrapper_list_scope() { printf "owner/repo|%s\n" "$SCRIPT_DIR"; return 0; }
				stub_rc="$3"
				dispatch_with_dedup() { return "$stub_rc"; }
				check_repo_worker_cap() { return "$stub_rc"; }
				if [[ "$2" == dispatch ]]; then
					_pulse_wrapper_run_command dispatch 1 owner/repo title issue user "$SCRIPT_DIR" prompt
				else
					_pulse_wrapper_run_command repo-cap /tmp/repo
				fi
			' bash "$SCRIPT_DIR" "$command_name" "$expected_rc") || actual_rc=$?
			expected_output="PULSE_COMMAND_RESULT command=${command_name} rc=${expected_rc} outcome=${outcome}"
			if [[ "$actual_rc" == "$expected_rc" && "$output" == "$expected_output" ]]; then
				print_result "command router reports ${command_name} status ${expected_rc} under errexit (GH#34329)" 0
			else
				print_result "command router reports ${command_name} status ${expected_rc} under errexit (GH#34329)" 1 \
					"Expected rc=${expected_rc} output='${expected_output}', got rc=${actual_rc} output='${output}'"
			fi
		done
	done

	actual_rc=0
	output=$(bash -euo pipefail -c '
		source "$1/pulse-wrapper-commands.sh"
		_pulse_wrapper_list_scope() { printf "owner/repo|%s\n" "$SCRIPT_DIR"; return 0; }
		dispatch_with_dedup() { false; printf "unsafe continuation\n"; return 0; }
		_pulse_wrapper_run_command dispatch 1 owner/repo title issue user "$SCRIPT_DIR" prompt
	' bash "$SCRIPT_DIR") || actual_rc=$?
	if [[ "$actual_rc" == 1 && "$output" == 'PULSE_COMMAND_RESULT command=dispatch rc=1 outcome=deferred' ]]; then
		print_result "command router preserves fail-closed internal errexit (GH#34329)" 0
	else
		print_result "command router preserves fail-closed internal errexit (GH#34329)" 1 "rc=${actual_rc} output='${output}'"
	fi

	actual_rc=0
	output=$(_pulse_wrapper_run_command repo-cap 2>/dev/null) || actual_rc=$?
	if [[ "$actual_rc" == "2" && -z "$output" ]]; then
		print_result "command router keeps usage exit 2 (GH#34323)" 0
	else
		print_result "command router keeps usage exit 2 (GH#34323)" 1 "Expected rc=2, got rc=${actual_rc}"
	fi

	for command_name in dispatch repo-cap; do
		actual_rc=0
		output=$(_pulse_wrapper_run_command "$command_name" 2>&1 >/dev/null) || actual_rc=$?
		if [[ "$actual_rc" == 2 && "$output" == 'usage: pulse-wrapper.sh --command '* && "$output" != *PULSE_COMMAND_RESULT* ]]; then
			print_result "command router keeps ${command_name} usage stderr-only without outcome (GH#34329)" 0
		else
			print_result "command router keeps ${command_name} usage stderr-only without outcome (GH#34329)" 1 \
				"rc=${actual_rc} stderr='${output}'"
		fi
	done

	return 0
}

test_list_dispatchable_candidates_default_open_except_needs_labels() {
	GH_ISSUE_LIST_EXIT=0
	GH_ISSUE_LIST_ERR=""
	local repos_json_path="${HOME}/.config/aidevops/repos.json"
	mkdir -p "$(dirname "$repos_json_path")"
	printf '{"initialized_repos":[{"slug":"owner/repo","path":"/tmp/repo","pulse":true,"maintainer":"maintainer-bot"}]}\n' >"$repos_json_path"
	REPOS_JSON="$repos_json_path"

	GH_ISSUE_LIST_JSON='[
	  {"number":1,"title":"unassigned","updatedAt":"2026-03-31T00:00:00Z","assignees":[],"labels":[{"name":"priority:high"}]},
	  {"number":2,"title":"owner assigned","updatedAt":"2026-03-31T00:01:00Z","assignees":[{"login":"owner"}],"labels":[{"name":"quality-debt"}]},
	  {"number":3,"title":"maintainer assigned","updatedAt":"2026-03-31T00:02:00Z","assignees":[{"login":"maintainer-bot"}],"labels":[{"name":"file-size-debt"}]},
	  {"number":4,"title":"runner assigned","updatedAt":"2026-03-31T00:03:00Z","assignees":[{"login":"other-runner"}],"labels":[{"name":"priority:high"}]},
	  {"number":5,"title":"owner queued","updatedAt":"2026-03-31T00:04:00Z","assignees":[{"login":"owner"}],"labels":[{"name":"status:queued"}]},
	  {"number":6,"title":"needs review","updatedAt":"2026-03-31T00:05:00Z","assignees":[],"labels":[{"name":"needs-maintainer-review"}]},
	  {"number":7,"title":"needs docs","updatedAt":"2026-03-31T00:06:00Z","assignees":[],"labels":[{"name":"needs-docs"}]},
	  {"number":8,"title":"supervisor telemetry","updatedAt":"2026-03-31T00:07:00Z","assignees":[],"labels":[{"name":"supervisor"}]},
	  {"number":9,"title":"in progress but runnable","updatedAt":"2026-03-31T00:08:00Z","assignees":[{"login":"owner"}],"labels":[{"name":"status:in-progress"}]},
	  {"number":10,"title":"Infrastructure outage: 2 checks affected","updatedAt":"2026-03-31T00:09:00Z","assignees":[],"labels":[{"name":"infrastructure"},{"name":"source:ci-failure-miner"},{"name":"status:available"}]},
	  {"number":11,"title":"auto dispatch in review","updatedAt":"2026-03-31T00:10:00Z","assignees":[{"login":"owner"}],"labels":[{"name":"status:in-review"},{"name":"auto-dispatch"}]},
	  {"number":12,"title":"Implement infrastructure code","updatedAt":"2026-03-31T00:11:00Z","assignees":[],"labels":[{"name":"infrastructure"},{"name":"status:available"},{"name":"auto-dispatch"},{"name":"tier:standard"}]},
	  {"number":13,"title":"waiting for contributor evidence","updatedAt":"2026-03-31T00:12:00Z","assignees":[],"labels":[{"name":"status:needs-info"},{"name":"status:available"},{"name":"auto-dispatch"},{"name":"tier:standard"}]}
	]'
	GH_PR_LIST_JSON='[]'

	local output
	output=$(list_dispatchable_issue_candidates "owner/repo" 100)

	# t2924 filters active status labels at candidate-build time to avoid
	# re-evaluating always-blocked candidates every pulse cycle. auto-dispatch is
	# the exception: it must reach Layer 6 so stale assignment recovery can unstick
	# worker-intended issues left with status:in-review.
	if [[ "$output" == *$'1|unassigned'* && "$output" == *$'2|owner assigned'* && "$output" == *$'3|maintainer assigned'* && "$output" == *$'4|runner assigned'* && "$output" == *$'5|owner queued'* && "$output" == *$'11|auto dispatch in review'* && "$output" == *$'12|Implement infrastructure code'* && "$output" != *$'6|needs review'* && "$output" != *$'7|needs docs'* && "$output" != *$'8|supervisor telemetry'* && "$output" != *$'9|in progress but runnable'* && "$output" != *$'10|Infrastructure outage: 2 checks affected'* && "$output" != *$'13|waiting for contributor evidence'* ]]; then
		print_result "list_dispatchable_issue_candidates lets auto-dispatch active-status issues reach dedup" 0
		return 0
	fi

	print_result "list_dispatchable_issue_candidates lets auto-dispatch active-status issues reach dedup" 1 "Unexpected candidate set: ${output}"
	return 0
}

test_list_dispatchable_candidates_logs_cooldown_skip_not_failure() {
	GH_ISSUE_LIST_JSON='[]'
	GH_ISSUE_LIST_EXIT=75
	GH_ISSUE_LIST_ERR='[gh-cooldown] secondary-rate-limit active=true skip=read expires_at=2026-06-19T00:00:00Z'
	: >"$LOGFILE"

	local output log_text
	output=$(list_dispatchable_issue_candidates "owner/repo" 100)
	log_text=$(<"$LOGFILE")
	GH_ISSUE_LIST_EXIT=0
	GH_ISSUE_LIST_ERR=""

	if [[ -z "$output" && "$log_text" == *"cooldown skip"* && "$log_text" != *"FAILED"* ]]; then
		print_result "list_dispatchable_issue_candidates treats secondary cooldown as expected skip" 0
		return 0
	fi

	print_result "list_dispatchable_issue_candidates treats secondary cooldown as expected skip" 1 \
		"output=${output:-<empty>} log=${log_text:-<empty>}"
	return 0
}

test_count_runnable_candidates_counts_default_open_backlog() {
	local repos_json_path="${HOME}/.config/aidevops/repos.json"
	mkdir -p "$(dirname "$repos_json_path")"
	printf '{"initialized_repos":[{"slug":"owner/repo","path":"/tmp/repo","pulse":true,"maintainer":"maintainer-bot"}]}\n' >"$repos_json_path"
	REPOS_JSON="$repos_json_path"

	GH_ISSUE_LIST_JSON='[
	  {"number":1,"title":"unassigned","updatedAt":"2026-03-31T00:00:00Z","assignees":[],"labels":[]},
	  {"number":2,"title":"owner assigned","updatedAt":"2026-03-31T00:01:00Z","assignees":[{"login":"owner"}],"labels":[]},
	  {"number":3,"title":"maintainer assigned","updatedAt":"2026-03-31T00:02:00Z","assignees":[{"login":"maintainer-bot"}],"labels":[]},
	  {"number":4,"title":"runner assigned","updatedAt":"2026-03-31T00:03:00Z","assignees":[{"login":"other-runner"}],"labels":[]}
	]'
	# GH#21799: fixtures use headRefOid + REST check status (no statusCheckRollup).
	# PR 1: CHANGES_REQUESTED → counted. PR 2: APPROVED + FAIL check → counted.
	GH_PR_LIST_JSON='[
	  {"number":1,"reviewDecision":"CHANGES_REQUESTED","headRefOid":"aaa111"},
	  {"number":2,"reviewDecision":"APPROVED","headRefOid":"bbb222"}
	]'
	GH_PR_CHECK_STATUS_JSON='[
	  {"number":1,"status":"PASS"},
	  {"number":2,"status":"FAIL"}
	]'

	local count
	count=$(count_runnable_candidates)

	if [[ "$count" == "6" ]]; then
		print_result "count_runnable_candidates counts default-open backlog" 0
		return 0
	fi

	print_result "count_runnable_candidates counts default-open backlog" 1 "Expected 6 runnable items, got '${count}'"
	return 0
}

test_count_runnable_candidates_keeps_stdout_numeric_with_debug() {
	local repos_json_path="${HOME}/.config/aidevops/repos.json"
	mkdir -p "$(dirname "$repos_json_path")"
	printf '{"initialized_repos":[{"slug":"owner/repo","path":"/tmp/repo","pulse":true,"maintainer":"maintainer-bot"}]}\n' >"$repos_json_path"
	REPOS_JSON="$repos_json_path"

	GH_ISSUE_LIST_JSON='[
	  {"number":1,"title":"unassigned","updatedAt":"2026-03-31T00:00:00Z","assignees":[],"labels":[]}
	]'
	# GH#21799: fixtures use headRefOid + REST check status (no statusCheckRollup).
	GH_PR_LIST_JSON='[
	  {"number":1,"reviewDecision":"CHANGES_REQUESTED","headRefOid":"aaa111"}
	]'
	GH_PR_CHECK_STATUS_JSON='[{"number":1,"status":"PASS"}]'

	local count stderr_file
	stderr_file="${TEST_ROOT}/count-runnable-debug.stderr"
	PULSE_DEBUG=1 count=$(count_runnable_candidates 2>"$stderr_file")

	if [[ "$count" == "2" ]] && grep -q 'count_runnable_candidates repo=owner/repo issues=1 prs=1 total=2' "$stderr_file"; then
		print_result "count_runnable_candidates keeps stdout numeric with debug enabled" 0
		return 0
	fi

	print_result "count_runnable_candidates keeps stdout numeric with debug enabled" 1 \
		"Expected numeric stdout 2 with stderr debug log; got count='${count}', stderr='$(tr '\n' '|' <"$stderr_file")'"
	return 0
}

test_count_queued_without_worker_keeps_stdout_numeric_with_debug() {
	local repos_json_path="${HOME}/.config/aidevops/repos.json"
	mkdir -p "$(dirname "$repos_json_path")"
	printf '{"initialized_repos":[{"slug":"owner/repo","path":"/tmp/repo","pulse":true}]}\n' >"$repos_json_path"
	REPOS_JSON="$repos_json_path"

	GH_ISSUE_LIST_JSON='[
	  {"number":11,"assignees":[]}
	]'
	has_worker_for_repo_issue() {
		return 1
	}

	local count stderr_file
	stderr_file="${TEST_ROOT}/count-queued-debug.stderr"
	PULSE_DEBUG=1 count=$(count_queued_without_worker 2>"$stderr_file")
	unset -f has_worker_for_repo_issue

	if [[ "$count" == "1" ]] && grep -q 'count_queued_without_worker repo=owner/repo queued=1' "$stderr_file" && grep -q 'count_queued_without_worker repo=owner/repo issue=11 missing_worker=true' "$stderr_file"; then
		print_result "count_queued_without_worker keeps stdout numeric with debug enabled" 0
		return 0
	fi

	print_result "count_queued_without_worker keeps stdout numeric with debug enabled" 1 \
		"Expected numeric stdout 1 with stderr debug logs; got count='${count}', stderr='$(tr '\n' '|' <"$stderr_file")'"
	return 0
}

test_queue_governor_enters_merge_heavy_at_critical_backlog() {
	# Isolate the seeded target from the host's auto cap (cores/2) (GH#32686).
	local MAX_WORKERS_CAP=64
	STATE_FILE="${HOME}/.aidevops/logs/pulse-state.txt"
	QUEUE_METRICS_FILE="${HOME}/.aidevops/logs/pulse-queue-metrics"
	: >"$STATE_FILE"
	printf '12\n' >"${HOME}/.aidevops/logs/pulse-max-workers"
	PS_MOCK_OUTPUT="/usr/local/bin/.opencode run --dir /repo-a --title \"Issue #100\" \"/full-loop Implement issue #100\"
/usr/local/bin/.opencode run --dir /repo-b --title \"Issue #101\" \"/full-loop Implement issue #101\"
/usr/local/bin/.opencode run --dir /repo-c --title \"Issue #102\" \"/full-loop Implement issue #102\""

	_compute_queue_governor_guidance 180 40 12 8

	local state_text
	state_text=$(<"$STATE_FILE")
	if [[ "$state_text" == *"PULSE_QUEUE_MODE=merge-heavy"* && "$state_text" == *"PULSE_PR_BACKLOG_BAND=critical"* && "$state_text" == *"NEW_ISSUE_DISPATCH_PCT=10"* && "$state_text" == *"PULSE_WORKER_UTILIZATION_PCT=25"* ]]; then
		print_result "queue governor enters merge-heavy at critical backlog" 0
		return 0
	fi

	print_result "queue governor enters merge-heavy at critical backlog" 1 "Unexpected governor output: ${state_text}"
	return 0
}

test_queue_governor_enters_pr_heavy_at_heavy_backlog() {
	local MAX_WORKERS_CAP=64
	STATE_FILE="${HOME}/.aidevops/logs/pulse-state.txt"
	QUEUE_METRICS_FILE="${HOME}/.aidevops/logs/pulse-queue-metrics"
	: >"$STATE_FILE"
	printf 'prev_total_prs=80\nprev_total_issues=110\nprev_ready_prs=4\nprev_failing_prs=10\nprev_recorded_at=1\n' >"$QUEUE_METRICS_FILE"
	printf '8\n' >"${HOME}/.aidevops/logs/pulse-max-workers"
	PS_MOCK_OUTPUT="/usr/local/bin/.opencode run --dir /repo-a --title \"Issue #200\" \"/full-loop Implement issue #200\""

	_compute_queue_governor_guidance 110 120 3 28

	local state_text
	state_text=$(<"$STATE_FILE")
	if [[ "$state_text" == *"PULSE_QUEUE_MODE=pr-heavy"* && "$state_text" == *"PULSE_PR_BACKLOG_BAND=heavy"* && "$state_text" == *"PR_REMEDIATION_FOCUS_PCT=75"* && "$state_text" == *"NEW_ISSUE_DISPATCH_PCT=25"* ]]; then
		print_result "queue governor enters pr-heavy at heavy backlog" 0
		return 0
	fi

	print_result "queue governor enters pr-heavy at heavy backlog" 1 "Unexpected governor output: ${state_text}"
	return 0
}

test_queue_governor_reports_drain_rate_telemetry() {
	local MAX_WORKERS_CAP=64
	STATE_FILE="${HOME}/.aidevops/logs/pulse-state.txt"
	QUEUE_METRICS_FILE="${HOME}/.aidevops/logs/pulse-queue-metrics"
	: >"$STATE_FILE"
	local now_epoch previous_epoch
	now_epoch=$(date +%s)
	previous_epoch=$((now_epoch - 1800))
	printf 'prev_total_prs=120\nprev_total_issues=80\nprev_ready_prs=8\nprev_failing_prs=18\nprev_recorded_at=%s\n' "$previous_epoch" >"$QUEUE_METRICS_FILE"
	printf '6\n' >"${HOME}/.aidevops/logs/pulse-max-workers"
	PS_MOCK_OUTPUT="/usr/local/bin/.opencode run --dir /repo-a --title \"Issue #300\" \"/full-loop Implement issue #300\"
/usr/local/bin/.opencode run --dir /repo-b --title \"Issue #301\" \"/full-loop Implement issue #301\""

	_compute_queue_governor_guidance 114 82 6 16

	local state_text
	state_text=$(<"$STATE_FILE")
	local drain_rate_seen="false"
	if [[ "$state_text" == *"ESTIMATED_MERGE_DRAIN_PER_HOUR=12"* || "$state_text" == *"ESTIMATED_MERGE_DRAIN_PER_HOUR=11"* ]]; then
		drain_rate_seen="true"
	fi
	if [[ "$state_text" == *"OPEN_PR_DRAIN_PER_CYCLE=6"* && "$drain_rate_seen" == "true" && "$state_text" == *"PULSE_ACTIVE_WORKERS=2"* && "$state_text" == *"PULSE_MAX_WORKERS=6"* && "$state_text" == *"PULSE_WORKER_UTILIZATION_PCT=33"* ]]; then
		print_result "queue governor reports drain rate telemetry" 0
		return 0
	fi

	print_result "queue governor reports drain rate telemetry" 1 "Unexpected telemetry output: ${state_text}"
	return 0
}

# ─── dispatch_triage_reviews tests (GH#15655) ────────────────────────────────
#
# These tests exercise the parse → resolve → metadata → dispatch path of
# dispatch_triage_reviews() without external reads or real worker processes.
#
# Key regressions guarded:
#   #15614 — function never called (ordering bug, not tested here)
#   #15617 — grep -P (GNU-only), state-file format mismatch, wrong jq path
#   #15631 — head -n -2 (GNU-only) in model-availability-helper.sh
#   #15636 — ${model_args[@]} unbound variable under set -u

# Stub prompt construction and worker dispatch so these tests exercise the
# candidate parse, repository resolution, metadata propagation, and slot
# accounting path without GitHub reads, sensitive artifacts, or model launch.
# Prompt security and runtime dispatch have dedicated regression suites.
_setup_dispatch_stub() {
	export DISPATCH_LOG_FILE="${TEST_ROOT}/dispatch.log"
	export TRIAGE_CLEANUP_LOG_FILE="${TEST_ROOT}/triage-cleanup.log"
	: >"$DISPATCH_LOG_FILE"
	: >"$TRIAGE_CLEANUP_LOG_FILE"

	local default_snapshot_hash=""
	local default_public_revision=""
	printf -v default_snapshot_hash '%064d' 0
	printf -v default_public_revision '%040d' 0
	TRIAGE_TEST_PROMPT_METADATA="issue||${default_snapshot_hash}|${default_public_revision}"

	_build_triage_review_prompt() {
		local issue_num="$1"
		local repo_slug="$2"
		local repo_path="$3"
		local result_var="${4:-}"
		local artifact_dir="${TEST_ROOT}/prompt-artifacts-${issue_num}"
		local prompt_file="${artifact_dir}/prompt-${repo_slug//\//-}-${repo_path##*/}.md"
		mkdir -p "$artifact_dir"
		printf 'test prompt for %s\n' "$issue_num" >"$prompt_file"
		local result="${prompt_file}|test-content-${issue_num}|${TRIAGE_TEST_PROMPT_METADATA}"
		if [[ -n "$result_var" ]]; then
			printf -v "$result_var" '%s' "$result"
		else
			printf '%s\n' "$result"
		fi
		return 0
	}

	_triage_cleanup_sensitive_artifact_dir() {
		local artifact_dir="$1"
		printf '%s\n' "$artifact_dir" >>"$TRIAGE_CLEANUP_LOG_FILE"
		rm -rf "$artifact_dir"
		return 0
	}

	_dispatch_triage_review_worker() {
		local issue_num="$1"
		local repo_slug="$2"
		local repo_path="$3"
		local resolved_model="${6:-}"
		local resolved_tier="${11:-}"
		printf '%s|%s|%s|%s|%s\n' \
			"$issue_num" "$repo_slug" "$repo_path" "$resolved_model" "$resolved_tier" \
			>>"$DISPATCH_LOG_FILE"
		_PAD_TRIAGE_LAST_OUTCOME="${TRIAGE_TEST_OUTCOME:-posted}"
		return 0
	}

	# Keep prepass tests isolated from live REST-core evidence. Dedicated coverage
	# below overrides this helper to verify the blocked launch path.
	_dispatch_rest_core_progress_allows_next() {
		local context="$1"
		[[ -n "$context" ]] || return 1
		return 0
	}

	return 0
}

_make_repos_json() {
	local slug="$1"
	local path="$2"
	local repos_json_path="${HOME}/.config/aidevops/repos.json"
	mkdir -p "$(dirname "$repos_json_path")"
	printf '{"initialized_repos":[{"slug":"%s","path":"%s","pulse":true}]}\n' \
		"$slug" "$path" >"$repos_json_path"
	printf '%s\n' "$repos_json_path"
	return 0
}

_make_state_file() {
	local state_path="${TEST_ROOT}/pulse-state.txt"
	printf '%s' "$1" >"$state_path"
	printf '%s\n' "$state_path"
	return 0
}

# ── Test 1: typed triage outcomes do not consume implementation slots ─────────
test_dispatch_triage_reviews_returns_typed_outcome() {
	DISPATCH_LOG_FILE="${TEST_ROOT}/dispatch-t1.log"
	: >"$DISPATCH_LOG_FILE"

	local repos_json
	repos_json=$(_make_repos_json "owner/repo" "/tmp/repo")

	local state_file
	state_file=$(_make_state_file "## owner/repo

- Issue #100: Fix login bug [status: **needs-review**] [created: 2026-01-01T00:00:00Z]
- Issue #101: Add dark mode [status: **needs-review**] [created: 2026-01-02T00:00:00Z]
- Issue #102: Already reviewed [status: **reviewed**] [created: 2026-01-03T00:00:00Z]
")

	STATE_FILE="$state_file"
	TRIAGE_STATE_FILE="$state_file"
	# model-availability-helper.sh is not available in test env; resolved_model
	# will be empty, which exercises the no-model branch (same as production
	# when all models are rate-limited).
	local outcome
	outcome=$(dispatch_triage_reviews 5 "$repos_json" 2>/dev/null)

	if [[ "$(printf '%s' "$outcome" | jq -r '.schema')" == "aidevops.pulse-triage-outcome/v1" && \
		"$(printf '%s' "$outcome" | jq -r '.attempted')" == "2" && \
		"$(printf '%s' "$outcome" | jq -r '.posted')" == "2" ]]; then
		print_result "dispatch_triage_reviews returns typed outcomes without implementation slot accounting" 0
		return 0
	fi

	print_result "dispatch_triage_reviews returns typed outcomes without implementation slot accounting" 1 \
		"Unexpected outcome '${outcome}'"
	return 0
}

test_dispatch_triage_reviews_propagates_resolved_tier() {
	DISPATCH_LOG_FILE="${TEST_ROOT}/dispatch-tier.log"
	: >"$DISPATCH_LOG_FILE"
	local model_helper="${TEST_ROOT}/model-availability-helper.sh"
	# shellcheck disable=SC2016 # Keep fixture parameter expansion for its runtime.
	printf '%s\n' \
		'#!/usr/bin/env bash' \
		'if [[ "${1:-}" == "resolve" && "${2:-}" == "thinking" ]]; then' \
		'  printf "%s\\n" "openai/gpt-5.6-sol"' \
		'  exit 0' \
		'fi' \
		'exit 1' >"$model_helper"
	chmod +x "$model_helper"
	local MODEL_AVAILABILITY_HELPER="$model_helper"
	local repos_json=""
	repos_json=$(_make_repos_json "owner/repo" "/tmp/repo")
	local state_file=""
	state_file=$(_make_state_file "## owner/repo

- Issue #150: Thinking review [status: **needs-review**] [created: 2026-01-01T00:00:00Z]
")
	STATE_FILE="$state_file"
	TRIAGE_STATE_FILE="$state_file"

	dispatch_triage_reviews 1 "$repos_json" >/dev/null 2>/dev/null
	local dispatch_record=""
	dispatch_record=$(<"$DISPATCH_LOG_FILE")
	if [[ "$dispatch_record" == "150|owner/repo|/tmp/repo|openai/gpt-5.6-sol|thinking" ]]; then
		print_result "dispatch_triage_reviews pairs a thinking model with tier:thinking" 0
		return 0
	fi

	print_result "dispatch_triage_reviews pairs a thinking model with tier:thinking" 1 \
		"Unexpected dispatch record '${dispatch_record}'"
	return 0
}

# ── Test 2: no stderr errors (catches GNU grep -P / head -n -N regressions) ───
test_dispatch_triage_reviews_no_stderr_errors() {
	local repos_json
	repos_json=$(_make_repos_json "owner/repo" "/tmp/repo")

	local state_file
	state_file=$(_make_state_file "## owner/repo

- Issue #200: Needs triage [status: **needs-review**] [created: 2026-01-01T00:00:00Z]
")

	STATE_FILE="$state_file"
	TRIAGE_STATE_FILE="$state_file"
	local stderr_file="${TEST_ROOT}/triage-stderr.txt"
	dispatch_triage_reviews 3 "$repos_json" 2>"$stderr_file" >/dev/null

	local stderr_content
	stderr_content=$(<"$stderr_file")

	# Fail if any of the known macOS-incompatible error strings appear.
	if [[ "$stderr_content" == *"illegal line count"* ]]; then
		print_result "dispatch_triage_reviews produces no 'illegal line count' stderr (head -n -N)" 1 \
			"stderr: ${stderr_content}"
		return 0
	fi
	if [[ "$stderr_content" == *"unbound variable"* ]]; then
		print_result "dispatch_triage_reviews produces no 'unbound variable' stderr (set -u)" 1 \
			"stderr: ${stderr_content}"
		return 0
	fi
	if [[ "$stderr_content" == *"invalid option"* && "$stderr_content" == *"grep"* ]]; then
		print_result "dispatch_triage_reviews produces no grep -P stderr (GNU-only flag)" 1 \
			"stderr: ${stderr_content}"
		return 0
	fi

	print_result "dispatch_triage_reviews produces no macOS-incompatible stderr errors" 0
	return 0
}

# ── Test 3: returns available unchanged when no needs-review entries ──────────
test_dispatch_triage_reviews_returns_zero_when_no_candidates() {
	local repos_json
	repos_json=$(_make_repos_json "owner/repo" "/tmp/repo")

	local state_file
	state_file=$(_make_state_file "## owner/repo

- Issue #300: Already done [status: **reviewed**] [created: 2026-01-01T00:00:00Z]
")

	STATE_FILE="$state_file"
	TRIAGE_STATE_FILE="$state_file"
	local outcome
	outcome=$(dispatch_triage_reviews 4 "$repos_json" 2>/dev/null)

	if [[ "$(printf '%s' "$outcome" | jq -r '.attempted')" == "0" ]]; then
		print_result "dispatch_triage_reviews returns a zero typed outcome when no candidates exist" 0
		return 0
	fi

	print_result "dispatch_triage_reviews returns a zero typed outcome when no candidates exist" 1 \
		"Unexpected outcome '${outcome}'"
	return 0
}

# ── Test 4: caps dispatches at triage_max=2 even with more candidates ─────────
test_dispatch_triage_reviews_caps_at_triage_max() {
	local repos_json
	repos_json=$(_make_repos_json "owner/repo" "/tmp/repo")

	local state_file
	state_file=$(_make_state_file "## owner/repo

- Issue #400: First [status: **needs-review**] [created: 2026-01-01T00:00:00Z]
- Issue #401: Second [status: **needs-review**] [created: 2026-01-02T00:00:00Z]
- Issue #402: Third [status: **needs-review**] [created: 2026-01-03T00:00:00Z]
")

	STATE_FILE="$state_file"
	TRIAGE_STATE_FILE="$state_file"
	local outcome
	outcome=$(dispatch_triage_reviews 10 "$repos_json" 2>/dev/null)

	if [[ "$(printf '%s' "$outcome" | jq -r '.attempted')" == "2" ]]; then
		print_result "dispatch_triage_reviews caps dispatches at triage_max=2" 0
		return 0
	fi

	print_result "dispatch_triage_reviews caps dispatches at triage_max=2" 1 \
		"Unexpected outcome '${outcome}'"
	return 0
}

# ── Test 5: returns available=0 unchanged when no slots ──────────────────────
test_dispatch_triage_reviews_honours_zero_budget() {
	local repos_json
	repos_json=$(_make_repos_json "owner/repo" "/tmp/repo")

	local state_file
	state_file=$(_make_state_file "## owner/repo

- Issue #500: Needs triage [status: **needs-review**] [created: 2026-01-01T00:00:00Z]
")

	STATE_FILE="$state_file"
	TRIAGE_STATE_FILE="$state_file"
	local outcome
	outcome=$(dispatch_triage_reviews 0 "$repos_json" 2>/dev/null)

	if [[ "$(printf '%s' "$outcome" | jq -r '.attempted')" == "0" ]]; then
		print_result "dispatch_triage_reviews honours a zero independent triage budget" 0
		return 0
	fi

	print_result "dispatch_triage_reviews honours a zero independent triage budget" 1 \
		"Unexpected outcome '${outcome}'"
	return 0
}

# ── Test 6: jq path uses .initialized_repos[] not .[] ────────────────────────
# Regression for #15617 bug 4: wrong jq path caused path lookup to return empty,
# so no workers were dispatched even when candidates existed.
test_dispatch_triage_reviews_resolves_repo_path_via_initialized_repos() {
	local repos_json_path="${HOME}/.config/aidevops/repos.json"
	mkdir -p "$(dirname "$repos_json_path")"
	# Use the correct .initialized_repos[] structure; a flat .[] would fail.
	printf '{"initialized_repos":[{"slug":"owner/myrepo","path":"/tmp/myrepo","pulse":true}]}\n' \
		>"$repos_json_path"

	local state_file
	state_file=$(_make_state_file "## owner/myrepo

- Issue #600: Needs triage [status: **needs-review**] [created: 2026-01-01T00:00:00Z]
")

	STATE_FILE="$state_file"
	TRIAGE_STATE_FILE="$state_file"
	local outcome
	outcome=$(dispatch_triage_reviews 3 "$repos_json_path" 2>/dev/null)

	if [[ "$(printf '%s' "$outcome" | jq -r '.attempted')" == "1" ]]; then
		print_result "dispatch_triage_reviews resolves repo path via .initialized_repos[] (not .[])" 0
		return 0
	fi

	print_result "dispatch_triage_reviews resolves repo path via .initialized_repos[] (not .[])" 1 \
		"Unexpected outcome '${outcome}' — likely jq path bug"
	return 0
}

# ── Test 7: returns available unchanged when state file is missing ────────────
test_dispatch_triage_reviews_returns_zero_when_no_state_file() {
	local repos_json
	repos_json=$(_make_repos_json "owner/repo" "/tmp/repo")

	# Clear TRIAGE_STATE_FILE so the function falls back to deriving from STATE_FILE.
	TRIAGE_STATE_FILE=""
	STATE_FILE="/nonexistent/state-file-that-does-not-exist.txt"
	local outcome
	outcome=$(dispatch_triage_reviews 7 "$repos_json" 2>/dev/null)

	if [[ "$(printf '%s' "$outcome" | jq -r '.attempted')" == "0" ]]; then
		print_result "dispatch_triage_reviews returns a zero typed outcome when state is missing" 0
		return 0
	fi

	print_result "dispatch_triage_reviews returns a zero typed outcome when state is missing" 1 \
		"Unexpected outcome '${outcome}'"
	return 0
}

_assert_malformed_triage_metadata_rejected() {
	local case_name="$1"
	local issue_num="$2"
	local metadata="$3"
	local repos_json
	repos_json=$(_make_repos_json "owner/repo" "/tmp/repo")
	local state_file
	state_file=$(_make_state_file "## owner/repo

- Issue #${issue_num}: Malformed metadata [status: **needs-review**] [created: 2026-01-01T00:00:00Z]
")

	TRIAGE_TEST_PROMPT_METADATA="$metadata"
	DISPATCH_LOG_FILE="${TEST_ROOT}/dispatch-malformed-${issue_num}.log"
	: >"$DISPATCH_LOG_FILE"
	: >"$TRIAGE_CLEANUP_LOG_FILE"
	: >"$LOGFILE"
	STATE_FILE="$state_file"
	TRIAGE_STATE_FILE="$state_file"

	local outcome
	outcome=$(dispatch_triage_reviews 3 "$repos_json" 2>/dev/null)
	local artifact_dir="${TEST_ROOT}/prompt-artifacts-${issue_num}"
	local failure=""
	[[ "$(printf '%s' "$outcome" | jq -r '.attempted')" == "0" ]] || failure="${failure} attempted-nonzero;"
	[[ "$(printf '%s' "$outcome" | jq -r '.preparation_failed')" == "1" ]] || failure="${failure} missing-preparation-failure;"
	[[ ! -s "$DISPATCH_LOG_FILE" ]] || failure="${failure} worker-dispatched;"
	[[ ! -d "$artifact_dir" ]] || failure="${failure} artifact-not-removed;"
	grep -Fxq "$artifact_dir" "$TRIAGE_CLEANUP_LOG_FILE" 2>/dev/null || failure="${failure} cleanup-not-called;"
	grep -q "reason=triage-item-kind-propagation-failed" "$LOGFILE" 2>/dev/null || failure="${failure} infrastructure-retry-not-recorded;"

	if [[ -z "$failure" ]]; then
		print_result "dispatch_triage_reviews rejects ${case_name}" 0
		return 0
	fi

	print_result "dispatch_triage_reviews rejects ${case_name}" 1 "$failure"
	return 0
}

_set_valid_triage_test_metadata() {
	local snapshot_hash="" public_revision=""
	printf -v snapshot_hash '%064d' 0
	printf -v public_revision '%040d' 0
	TRIAGE_TEST_PROMPT_METADATA="issue||${snapshot_hash}|${public_revision}"
	return 0
}

test_dispatch_triage_reviews_types_infrastructure_failures() {
	local repos_json="" state_file="" outcome=""
	_set_valid_triage_test_metadata
	repos_json=$(_make_repos_json "owner/repo" "/tmp/repo")
	state_file=$(_make_state_file "## owner/repo

- Issue #800: Runtime fails [status: **needs-review**] [created: 2026-01-01T00:00:00Z]
")
	STATE_FILE="$state_file"
	TRIAGE_STATE_FILE="$state_file"
	TRIAGE_TEST_OUTCOME="infrastructure_failed"
	outcome=$(dispatch_triage_reviews 1 "$repos_json" 2>/dev/null)
	TRIAGE_TEST_OUTCOME="posted"
	if [[ "$(printf '%s' "$outcome" | jq -r '.attempted')" == "1" && \
		"$(printf '%s' "$outcome" | jq -r '.infrastructure_failed')" == "1" && \
		"$(printf '%s' "$outcome" | jq -r '.posted')" == "0" ]]; then
		print_result "dispatch_triage_reviews exposes infrastructure failures as typed outcomes" 0
		return 0
	fi
	print_result "dispatch_triage_reviews exposes infrastructure failures as typed outcomes" 1 \
		"Unexpected outcome '${outcome}'"
	return 0
}

test_dispatch_triage_reviews_counts_prefetch_infrastructure_failures() {
	local repos_json="" state_file="" outcome="" original_builder=""
	repos_json=$(_make_repos_json "owner/repo" "/tmp/repo")
	state_file=$(_make_state_file "## owner/repo

- Issue #801: Prefetch fails [status: **needs-review**] [created: 2026-01-01T00:00:00Z]
")
	STATE_FILE="$state_file"
	TRIAGE_STATE_FILE="$state_file"
	original_builder=$(declare -f _build_triage_review_prompt)
	_build_triage_review_prompt() {
		_PAD_TRIAGE_LAST_BUILD_OUTCOME="$_PAD_TRIAGE_OUTCOME_INFRASTRUCTURE_FAILED"
		return 1
	}
	outcome=$(dispatch_triage_reviews 1 "$repos_json" 2>/dev/null)
	eval "$original_builder"
	if [[ "$(printf '%s' "$outcome" | jq -r '.attempted')" == "0" && \
		"$(printf '%s' "$outcome" | jq -r '.infrastructure_failed')" == "1" ]]; then
		print_result "dispatch_triage_reviews counts prompt-build infrastructure failures" 0
		return 0
	fi
	print_result "dispatch_triage_reviews counts prompt-build infrastructure failures" 1 \
		"Unexpected outcome '${outcome}'"
	return 0
}

test_triage_prepass_has_independent_once_per_cycle_budget() {
	local repos_json="" state_file="" first="" second="" dispatch_count=""
	local enrichment_definition=""
	_set_valid_triage_test_metadata
	repos_json=$(_make_repos_json "owner/repo" "/tmp/repo")
	state_file=$(_make_state_file "## owner/repo

- Issue #810: First [status: **needs-review**] [created: 2026-01-01T00:00:00Z]
- Issue #811: Second [status: **needs-review**] [created: 2026-01-02T00:00:00Z]
")
	STATE_FILE="$state_file"
	TRIAGE_STATE_FILE="$state_file"
	DISPATCH_LOG_FILE="${TEST_ROOT}/dispatch-prepass.log"
	: >"$DISPATCH_LOG_FILE"
	_PULSE_CYCLE_ID="triage-prepass-once"
	PULSE_TRIAGE_BUDGET_PER_CYCLE=2
	PULSE_TRIAGE_REFRESH_INTERVAL_SECONDS=300
	enrichment_definition=$(declare -f dispatch_enrichment_workers)
	dispatch_enrichment_workers() {
		local available_slots="$1"
		printf '%s\n' "$available_slots"
		return 0
	}
	first=$(_dispatch_run_prepasses 5)
	second=$(_dispatch_run_prepasses 5)
	eval "$enrichment_definition"
	dispatch_count=$(wc -l <"$DISPATCH_LOG_FILE" | tr -d ' ')
	if [[ "$first" == "5 2 0" && "$second" == "5 0 0" && "$dispatch_count" == "2" ]]; then
		print_result "triage prepass uses an independent once-per-cycle budget without consuming worker slots" 0
		return 0
	fi
	print_result "triage prepass uses an independent once-per-cycle budget without consuming worker slots" 1 \
		"first=${first} second=${second} dispatch_count=${dispatch_count}"
	return 0
}

test_triage_prepass_rest_gate_blocks_before_review_api() {
	local repos_json="" state_file="" outcome="" dispatch_count="" gate_calls=""
	local enrichment_definition="" gate_definition="" marker=""
	_set_valid_triage_test_metadata
	repos_json=$(_make_repos_json "owner/repo" "/tmp/repo")
	state_file=$(_make_state_file "## owner/repo

- Issue #812: REST blocked [status: **needs-review**] [created: 2026-01-03T00:00:00Z]
")
	STATE_FILE="$state_file"
	TRIAGE_STATE_FILE="$state_file"
	DISPATCH_LOG_FILE="${TEST_ROOT}/dispatch-prepass-rest-block.log"
	local gate_log="${TEST_ROOT}/dispatch-prepass-rest-gate.log"
	: >"$DISPATCH_LOG_FILE"
	: >"$gate_log"
	_PULSE_CYCLE_ID="triage-prepass-rest-block"
	PULSE_TRIAGE_BUDGET_PER_CYCLE=2
	enrichment_definition=$(declare -f dispatch_enrichment_workers)
	gate_definition=$(declare -f _dispatch_rest_core_progress_allows_next)
	dispatch_enrichment_workers() {
		local available_slots="$1"
		printf 'enrichment:%s\n' "$available_slots" >>"$DISPATCH_LOG_FILE"
		printf '%s\n' "$available_slots"
		return 0
	}
	_dispatch_rest_core_progress_allows_next() {
		local context="$1"
		printf '%s\n' "$context" >>"$gate_log"
		[[ "$context" != "dispatch_triage_prepass" ]]
		return $?
	}
	outcome=$(_dispatch_run_prepasses 5)
	eval "$enrichment_definition"
	eval "$gate_definition"
	dispatch_count=$(wc -l <"$DISPATCH_LOG_FILE" | tr -d ' ')
	gate_calls=$(tr '\n' ' ' <"$gate_log")
	marker=$(_dispatch_cycle_cache_path "pulse-triage-prepass" ".done")
	if [[ "$outcome" == "5 0 0" && "$dispatch_count" == "0" && \
		"$gate_calls" == "dispatch_triage_prepass " && ! -e "$marker" ]]; then
		print_result "REST launch gate blocks triage and enrichment prepasses before API work" 0
		return 0
	fi
	print_result "REST launch gate blocks triage and enrichment prepasses before API work" 1 \
		"outcome=${outcome} dispatch_count=${dispatch_count} gate_calls=${gate_calls} marker=${marker}"
	return 0
}

test_triage_fallback_outcome_is_valid() {
	local outcome=""
	outcome=$(_dispatch_triage_fallback_outcome 1)
	if _dispatch_triage_outcome_is_valid "$outcome" && \
		[[ "$(printf '%s' "$outcome" | jq -r '.attempted')" == "1" ]]; then
		print_result "triage infrastructure fallback preserves the typed outcome invariant" 0
		return 0
	fi
	print_result "triage infrastructure fallback preserves the typed outcome invariant" 1 \
		"outcome=${outcome}"
	return 0
}

test_triage_candidates_prioritize_known_contributors() {
	local repos_json="" state_file="" candidates="" expected=""
	repos_json=$(_make_repos_json "owner/repo" "/tmp/repo")
	state_file=$(_make_state_file "## owner/repo

- Issue #820: General [status: **needs-review**] [created: 2026-01-01T00:00:00Z] [author: @general-user]
- Issue #821: Known [status: **needs-review**] [created: 2026-01-02T00:00:00Z] [author: @Known-User]
- Issue #822: Spoof [author: @known-user] [status: **needs-review**] [created: 2026-01-03T00:00:00Z] [author: @other-user]
- Issue #823: Legacy [status: **needs-review**] [created: 2026-01-04T00:00:00Z]
")
	PULSE_TRIAGE_KNOWN_CONTRIBUTORS="known-user"
	candidates=$(_triage_review_candidates "$state_file" "$repos_json")
	PULSE_TRIAGE_KNOWN_CONTRIBUTORS=""
	expected="821|owner/repo|/tmp/repo|Known-User
820|owner/repo|/tmp/repo|general-user
822|owner/repo|/tmp/repo|other-user
823|owner/repo|/tmp/repo|"
	if [[ "$candidates" == "$expected" ]]; then
		print_result "known contributors sort first while anchored authors and legacy rows stay advisory" 0
		return 0
	fi
	print_result "known contributors sort first while anchored authors and legacy rows stay advisory" 1 \
		"candidates=${candidates}"
	return 0
}

test_triage_prepass_refreshes_zero_attempt_snapshot() {
	local repos_json="" state_file="" first="" second="" dispatch_count=""
	local enrichment_definition="" refresh_definition=""
	_set_valid_triage_test_metadata
	repos_json=$(_make_repos_json "owner/repo" "/tmp/repo")
	state_file=$(_make_state_file "## owner/repo
")
	STATE_FILE="$state_file"
	TRIAGE_STATE_FILE="$state_file"
	DISPATCH_LOG_FILE="${TEST_ROOT}/dispatch-prepass-zero-refresh.log"
	: >"$DISPATCH_LOG_FILE"
	_PULSE_CYCLE_ID="triage-prepass-zero-refresh"
	PULSE_TRIAGE_BUDGET_PER_CYCLE=2
	PULSE_TRIAGE_REFRESH_INTERVAL_SECONDS=0
	enrichment_definition=$(declare -f dispatch_enrichment_workers)
	refresh_definition=$(declare -f refresh_triage_review_state)
	dispatch_enrichment_workers() {
		local available_slots="$1"
		printf '%s\n' "$available_slots"
		return 0
	}
	refresh_triage_review_state() {
		printf '## owner/repo\n\n- Issue #824: Arrived later [status: **needs-review**] [created: 2026-01-05T00:00:00Z] [author: @new-user]\n' >"$TRIAGE_STATE_FILE"
		return 0
	}
	first=$(_dispatch_run_prepasses 5)
	second=$(_dispatch_run_prepasses 5)
	eval "$enrichment_definition"
	eval "$refresh_definition"
	dispatch_count=$(wc -l <"$DISPATCH_LOG_FILE" | tr -d ' ')
	if [[ "$first" == "5 0 0" && "$second" == "5 1 0" && "$dispatch_count" == "1" ]]; then
		print_result "stale zero-attempt triage marker refreshes and reviews a newly arrived issue" 0
		return 0
	fi
	print_result "stale zero-attempt triage marker refreshes and reviews a newly arrived issue" 1 \
		"first=${first} second=${second} dispatch_count=${dispatch_count}"
	return 0
}

test_triage_prepass_refresh_preserves_cumulative_budget() {
	local repos_json="" state_file="" first="" second="" third="" dispatch_count="" marker="" cumulative=""
	local enrichment_definition="" refresh_definition=""
	_set_valid_triage_test_metadata
	repos_json=$(_make_repos_json "owner/repo" "/tmp/repo")
	state_file=$(_make_state_file "## owner/repo

- Issue #825: Initial [status: **needs-review**] [created: 2026-01-05T00:00:00Z] [author: @first-user]
")
	STATE_FILE="$state_file"
	TRIAGE_STATE_FILE="$state_file"
	DISPATCH_LOG_FILE="${TEST_ROOT}/dispatch-prepass-cumulative.log"
	: >"$DISPATCH_LOG_FILE"
	_PULSE_CYCLE_ID="triage-prepass-cumulative"
	PULSE_TRIAGE_BUDGET_PER_CYCLE=2
	PULSE_TRIAGE_REFRESH_INTERVAL_SECONDS=0
	enrichment_definition=$(declare -f dispatch_enrichment_workers)
	refresh_definition=$(declare -f refresh_triage_review_state)
	dispatch_enrichment_workers() {
		local available_slots="$1"
		printf '%s\n' "$available_slots"
		return 0
	}
	refresh_triage_review_state() {
		printf '## owner/repo\n\n- Issue #826: Later [status: **needs-review**] [created: 2026-01-06T00:00:00Z] [author: @second-user]\n' >"$TRIAGE_STATE_FILE"
		return 0
	}
	first=$(_dispatch_run_prepasses 5)
	second=$(_dispatch_run_prepasses 5)
	third=$(_dispatch_run_prepasses 5)
	marker=$(_dispatch_cycle_cache_path "pulse-triage-prepass" ".done")
	cumulative=$(jq -r '.attempted' "$marker")
	eval "$enrichment_definition"
	eval "$refresh_definition"
	dispatch_count=$(wc -l <"$DISPATCH_LOG_FILE" | tr -d ' ')
	if [[ "$first" == "5 1 0" && "$second" == "5 1 0" && "$third" == "5 0 0" && \
		"$dispatch_count" == "2" && "$cumulative" == "2" ]]; then
		print_result "stale refreshes spend only the cumulative triage budget remaining in the cycle" 0
		return 0
	fi
	print_result "stale refreshes spend only the cumulative triage budget remaining in the cycle" 1 \
		"first=${first} second=${second} third=${third} dispatch_count=${dispatch_count} cumulative=${cumulative}"
	return 0
}

# ── Test 8: malformed propagated metadata fails closed before dispatch ────────
test_dispatch_triage_reviews_rejects_malformed_metadata() {
	local snapshot_hash=""
	local public_revision=""
	local alternate_revision=""
	local base_revision=""
	printf -v snapshot_hash '%064d' 0
	printf -v public_revision '%040d' 0
	printf -v alternate_revision '%040d' 1
	printf -v base_revision '%040d' 2

	_assert_malformed_triage_metadata_rejected \
		"unknown item kind" 701 "unknown||${snapshot_hash}|${public_revision}"
	_assert_malformed_triage_metadata_rejected \
		"issue metadata carrying a PR revision" 702 \
		"issue|${base_revision}:${public_revision}|${snapshot_hash}|${public_revision}"
	_assert_malformed_triage_metadata_rejected \
		"malformed snapshot hash" 703 "issue||not-a-snapshot|${public_revision}"
	_assert_malformed_triage_metadata_rejected \
		"malformed public revision" 704 "issue||${snapshot_hash}|not-a-revision"
	_assert_malformed_triage_metadata_rejected \
		"malformed PR revision" 705 "pr|not-a-pr-revision|${snapshot_hash}|${public_revision}"
	_assert_malformed_triage_metadata_rejected \
		"PR head disagreeing with public revision" 706 \
		"pr|${base_revision}:${alternate_revision}|${snapshot_hash}|${public_revision}"
	return 0
}

_run_fast_worker_count_cases() {
	test_counts_workers_and_ignores_supervisor_session
	test_foreign_workers_leave_runner_capacity_free
	test_returns_zero_when_no_full_loop_workers
	test_does_not_exclude_non_supervisor_role_pulse_commands
	test_prefetch_active_workers_excludes_supervisor
	test_prefetch_active_workers_consistent_with_count
	test_has_worker_exact_dir_match_no_sibling_false_positive
	test_has_worker_exact_dir_match_accepts_correct_path
	test_counts_review_issue_pr_workers
	test_ignores_full_loop_helper_subshells_and_prose_args
	test_policy_compatible_command_router
	test_command_router_outcomes_under_errexit
	test_list_dispatchable_candidates_default_open_except_needs_labels
	test_list_dispatchable_candidates_logs_cooldown_skip_not_failure
	test_count_runnable_candidates_counts_default_open_backlog
	test_count_runnable_candidates_keeps_stdout_numeric_with_debug
	test_count_queued_without_worker_keeps_stdout_numeric_with_debug
	test_queue_governor_enters_merge_heavy_at_critical_backlog
	test_queue_governor_enters_pr_heavy_at_heavy_backlog
	test_queue_governor_reports_drain_rate_telemetry
	test_dispatch_triage_reviews_returns_zero_when_no_candidates
	test_dispatch_triage_reviews_honours_zero_budget
	test_dispatch_triage_reviews_returns_zero_when_no_state_file
	test_triage_prepass_rest_gate_blocks_before_review_api
	test_triage_fallback_outcome_is_valid
	test_triage_candidates_prioritize_known_contributors
	return 0
}

_worker_count_case_specs() {
	# Order slowest triage cases first (LPT) and bundle the 25 sub-second unit
	# tests so pulse-wrapper.sh is sourced once for them rather than 25 times.
	printf '%s\n' \
		test_dispatch_triage_reviews_rejects_malformed_metadata \
		test_triage_prepass_refresh_preserves_cumulative_budget \
		test_dispatch_triage_reviews_returns_typed_outcome \
		test_dispatch_triage_reviews_caps_at_triage_max \
		test_triage_prepass_has_independent_once_per_cycle_budget \
		test_triage_prepass_refreshes_zero_attempt_snapshot \
		test_dispatch_triage_reviews_resolves_repo_path_via_initialized_repos \
		test_dispatch_triage_reviews_types_infrastructure_failures \
		test_dispatch_triage_reviews_no_stderr_errors \
		_run_fast_worker_count_cases \
		test_dispatch_triage_reviews_propagates_resolved_tier \
		test_dispatch_triage_reviews_counts_prefetch_infrastructure_failures
	return 0
}

_worker_count_jobs() {
	local requested="${AIDEVOPS_TEST_JOBS:-}" detected=""
	if [[ "$requested" =~ ^[1-9][0-9]*$ ]]; then
		printf '%s\n' "$requested"
		return 0
	fi
	if command -v nproc >/dev/null 2>&1; then
		detected=$(nproc 2>/dev/null || true)
	elif command -v sysctl >/dev/null 2>&1; then
		detected=$(sysctl -n hw.ncpu 2>/dev/null || true)
	fi
	if [[ ! "$detected" =~ ^[1-9][0-9]*$ ]]; then
		detected=4
	fi
	if [[ "$detected" -gt 8 ]]; then
		detected=8
	fi
	printf '%s\n' "$detected"
	return 0
}

_run_single_worker_count_case() {
	local result_dir="$1"
	local case_fn="$2"
	local rc=0
	mkdir -p "$result_dir" || return 1
	TESTS_RUN=0
	TESTS_FAILED=0
	setup_test_env
	_setup_dispatch_stub
	"$case_fn" >"${result_dir}/output.log" 2>&1 || rc=$?
	teardown_test_env
	printf '%s %s\n' "$TESTS_RUN" "$TESTS_FAILED" >"${result_dir}/counts"
	printf '%s\n' "$rc" >"${result_dir}/rc"
	return 0
}

_aggregate_worker_count_cases() {
	local suite_root="$1"
	local cases_file="$2"
	local case_count="$3"
	local idx=0 case_dir="" spec="" rc="" c_run=0 c_fail=0
	while [[ "$idx" -lt "$case_count" ]]; do
		idx=$((idx + 1))
		case_dir="${suite_root}/case-${idx}"
		spec=$(sed -n "${idx}p" "$cases_file")
		if [[ -f "${case_dir}/output.log" ]]; then
			cat "${case_dir}/output.log"
		fi
		rc=$(cat "${case_dir}/rc" 2>/dev/null || echo "missing")
		if [[ "$rc" != "0" || ! -f "${case_dir}/counts" ]]; then
			print_result "${spec} (runner exit=${rc})" 1 "case subprocess did not complete cleanly"
			continue
		fi
		read -r c_run c_fail <"${case_dir}/counts"
		if [[ ! "$c_run" =~ ^[1-9][0-9]*$ || ! "$c_fail" =~ ^[0-9]+$ ]]; then
			print_result "${spec} (invalid counts)" 1 "expected positive test count"
			continue
		fi
		TESTS_RUN=$((TESTS_RUN + c_run))
		TESTS_FAILED=$((TESTS_FAILED + c_fail))
	done
	return 0
}

SUITE_ROOT=""

main() {
	if [[ "${1:-}" == "--run-case" ]]; then
		_run_single_worker_count_case "${2:-}" "${3:-}"
		return $?
	fi

	local cases_file="" ids_file="" case_count=0 workers=1 idx=0 spec=""
	SUITE_ROOT=$(mktemp -d) || return 1
	trap 'rm -rf -- "${SUITE_ROOT:-}"' EXIT
	cases_file="${SUITE_ROOT}/cases.txt"
	ids_file="${SUITE_ROOT}/cases.ids"
	_worker_count_case_specs >"$cases_file"
	case_count=$(wc -l <"$cases_file" | tr -d ' ')
	workers=$(_worker_count_jobs)
	if [[ "$workers" -gt "$case_count" ]]; then
		workers="$case_count"
	fi
	if [[ "$workers" -le 1 ]]; then
		while [[ "$idx" -lt "$case_count" ]]; do
			idx=$((idx + 1))
			spec=$(sed -n "${idx}p" "$cases_file")
			_run_single_worker_count_case "${SUITE_ROOT}/case-${idx}" "$spec"
		done
	else
		while [[ "$idx" -lt "$case_count" ]]; do
			idx=$((idx + 1))
			printf '%s\n' "$idx"
		done >"$ids_file"
		WC_CASES_FILE="$cases_file" \
			WC_SELF_SCRIPT="${SCRIPT_DIR}/test-pulse-wrapper-worker-count.sh" \
			WC_SUITE_ROOT="$SUITE_ROOT" \
			xargs -P "$workers" -n 1 bash -c \
			'idx="$1"; spec=$(sed -n "${idx}p" "$WC_CASES_FILE"); bash "$WC_SELF_SCRIPT" --run-case "${WC_SUITE_ROOT}/case-${idx}" "$spec"' \
			_ <"$ids_file" || true
	fi
	_aggregate_worker_count_cases "$SUITE_ROOT" "$cases_file" "$case_count"

	printf '\nRan %s tests, %s failed\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -ne 0 ]]; then
		exit 1
	fi

	return 0
}

main "$@"
