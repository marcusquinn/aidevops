#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression tests for dirty-worktree recovery dispatch holds.

set -euo pipefail

# Resolve native Git once from the system default PATH (portable to non-FHS
# hosts such as NixOS); fixtures must bypass the aidevops git wrapper.
TEST_NATIVE_GIT=$(command -p -v git) || {
	printf '%s\n' 'Native Git is unavailable on the system PATH' >&2
	exit 1
}
export TEST_NATIVE_GIT

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
LIB_SCRIPT="${SCRIPT_DIR}/../pulse-dispatch-lib.sh"
WORKER_LAUNCH_SCRIPT="${SCRIPT_DIR}/../pulse-dispatch-worker-launch.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0
TEST_GH_POST_COUNT=0
TEST_STATS_COUNTERS=""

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

gh() {
	local subcommand="$1"
	local endpoint="${2:-}"
	if [[ "$subcommand" == "api" && "$endpoint" == "repos/marcusquinn/aidevops/issues/26635/comments" && "$*" == *"--method POST"* ]]; then
		TEST_GH_POST_COUNT=$((TEST_GH_POST_COUNT + 1))
		return 0
	fi
	if [[ "$subcommand" != "api" || "$endpoint" != "repos/marcusquinn/aidevops/issues/26635/comments?per_page=100&since="* || "$*" != *"--paginate --slurp"* ]]; then
		printf 'unexpected gh call: %s\n' "$*" >&2
		return 1
	fi
	[[ -z "${TEST_GH_COMMENTS_STDERR:-}" ]] || printf '%s\n' "$TEST_GH_COMMENTS_STDERR" >&2
	printf '%s\n' "${TEST_GH_COMMENTS_JSON-[]}"
	return "${TEST_GH_COMMENTS_RC:-0}"
}

load_lib() {
	LOGFILE="${TMPDIR:-/tmp}/test-pulse-dispatch-dirty-worktree-marker.log"
	: >"$LOGFILE"
	# shellcheck disable=SC1090 # test sources the library under test by path.
	source "$LIB_SCRIPT"
	# shellcheck disable=SC1090 # test sources the worker launch helper by path.
	source "$WORKER_LAUNCH_SCRIPT"
	_dispatch_stats_increment() {
		TEST_STATS_COUNTERS="${TEST_STATS_COUNTERS}${1}"$'\n'
		return 0
	}
	return 0
}

test_recent_marker_blocks_dispatch() {
	local comments_json='[{"created_at":"2026-07-05T22:22:12Z","body":"WORKER_DIRTY_WORKTREE branch=feature/auto-20260706-000537-gh26635 runner_key=runner-other"}]'
	TEST_GH_COMMENTS_JSON="$comments_json" \
		AIDEVOPS_DIRTY_WORKTREE_NOW_EPOCH="1783291032" \
		DISPATCH_DIRTY_WORKTREE_HOLD_SECONDS="21600" \
		_dispatch_recent_dirty_worktree_marker_active "26635" "marcusquinn/aidevops"
	local rc=$?
	if [[ "$rc" -eq 0 && "$_DISPATCH_DIRTY_MARKER_STATE" == block:* ]]; then
		print_result "recent dirty marker blocks dispatch" 0
		return 0
	fi
	print_result "recent dirty marker blocks dispatch" 1 "expected active marker to block"
	return 0
}

test_same_runner_marker_allows_resume() {
	local comments_json='[{"created_at":"2026-07-05T22:22:12Z","body":"WORKER_DIRTY_WORKTREE branch=feature/auto-20260706-000537-gh26635 runner_key=runner-test"}]'
	AIDEVOPS_RUNNER_IDENTITY_KEY="runner-test" \
		TEST_GH_COMMENTS_JSON="$comments_json" \
		AIDEVOPS_DIRTY_WORKTREE_NOW_EPOCH="1783291032" \
		DISPATCH_DIRTY_WORKTREE_HOLD_SECONDS="21600" \
		_dispatch_recent_dirty_worktree_marker_active "26635" "marcusquinn/aidevops"
	local rc=$?
	local marker_runner_key="${_DISPATCH_DIRTY_MARKER_STATE##*runner_key=}"
	if [[ "$rc" -eq 0 && "$marker_runner_key" == "runner-test" ]]; then
		print_result "active marker identifies owning runner for resume" 0
		return 0
	fi
	print_result "active marker identifies owning runner for resume" 1 "state=${_DISPATCH_DIRTY_MARKER_STATE} rc=${rc}"
	return 0
}

test_same_runner_skip_gate_proceeds() {
	local comments_json='[{"created_at":"2026-07-05T22:22:12Z","body":"WORKER_DIRTY_WORKTREE branch=feature/auto-20260706-000537-gh26635 runner_key=runner-test"}]'
	set +e
	AIDEVOPS_RUNNER_IDENTITY_KEY="runner-test" \
		TEST_GH_COMMENTS_JSON="$comments_json" \
		AIDEVOPS_DIRTY_WORKTREE_NOW_EPOCH="1783291032" \
		DISPATCH_DIRTY_WORKTREE_HOLD_SECONDS="21600" \
		_dispatch_skip_for_dirty_worktree_recovery "26635" "marcusquinn/aidevops"
	local rc=$?
	set -e
	if [[ "$rc" -eq 1 ]]; then
		print_result "same-runner dirty marker proceeds to worker resume" 0
		return 0
	fi
	print_result "same-runner dirty marker proceeds to worker resume" 1 "rc=${rc}"
	return 0
}

test_marker_without_runner_key_stays_blocked() {
	_dispatch_recent_dirty_worktree_marker_active() {
		_DISPATCH_DIRTY_MARKER_STATE="block:age=0"
		return 0
	}
	set +e
	AIDEVOPS_RUNNER_IDENTITY_KEY="block:age=0" \
		_dispatch_skip_for_dirty_worktree_recovery "26635" "marcusquinn/aidevops"
	local rc=$?
	set -e
	unset -f _dispatch_recent_dirty_worktree_marker_active
	if [[ "$rc" -eq 0 ]]; then
		print_result "marker without runner key cannot impersonate owning runner" 0
		return 0
	fi
	print_result "marker without runner key cannot impersonate owning runner" 1 "state=${_DISPATCH_DIRTY_MARKER_STATE} rc=${rc}"
	return 0
}

# Exercise the real continuation selector against clean and dirty Git trees.
test_merged_partial_selection() {
	local repo_dir="$1" dirty_dir="$2" failures=""
	if ! failures=$(
		local repo_slug="owner/repo" receipt_author="MEMBER" merged=true fixture_select_rc=0 exact_head_enabled=0
		local source_repo="owner/repo" pr_body="For #26635" api_failure=0 receipt_pr=900
		local head="" candidate="$repo_dir" candidate_branch="feature/gh26635" action="" include_retired=0
		head=$("$TEST_NATIVE_GIT" -C "$repo_dir" rev-parse HEAD)
		gh() {
			local args="$*"
			if [[ "$args" == *'/pulls/900'* ]]; then
				jq -cn --argjson merged "$merged" --arg sha "$head" --arg repo "$source_repo" --arg body "$pr_body" \
					'{merged:$merged,body:$body,head:{ref:"feature/gh26635",sha:$sha,repo:{full_name:$repo}},base:{repo:{full_name:"owner/repo"}}}'
			elif [[ "$args" == *'/pulls/901'* ]]; then
				jq -cn '{merged:true,body:"For #26635",head:{ref:"feature/later-gh26635",sha:"2222222222222222222222222222222222222222",repo:{full_name:"owner/repo"}},base:{repo:{full_name:"owner/repo"}}}'
			elif [[ "$args" == *'/commits/'*'/pulls?'* ]]; then
				[[ "$api_failure" == 0 ]] || return 1
				if [[ "$exact_head_enabled" == 1 ]]; then
					# First page only contains a newer PR containing the old commit;
					# the exact older delivered head appears on the next page.
					jq -cn --arg sha "$head" --arg repo "$source_repo" --arg body "$pr_body" \
						'[[{merged_at:"2026-12-02T00:00:00Z",body:"For #26635",head:{sha:"2222222222222222222222222222222222222222",repo:{full_name:"owner/repo"}},base:{repo:{full_name:"owner/repo"}}}],
						[{merged_at:"2026-12-01T00:00:00Z",body:$body,head:{sha:$sha,repo:{full_name:$repo}},base:{repo:{full_name:"owner/repo"}}}]]'
				else
					printf '[]\n'
				fi
			else
				jq -cn --arg author "$receipt_author" --arg pr "$receipt_pr" \
					'[[{id:1,created_at:"2026-12-01T00:00:00Z",author_association:$author,body:("<!-- aidevops:ops kind=merged-partial-continuation pr=" + $pr + " -->")}]]'
			fi
			return 0
		}
		git() {
			local args="$*"
			if [[ "$args" == *'worktree list --porcelain'* ]]; then
				printf 'worktree %s\nbranch refs/heads/%s\n' "$candidate" "$candidate_branch"
				[[ "$include_retired" == 0 ]] || printf 'worktree %s\nbranch refs/heads/feature/gh26635\n' "$repo_dir"
			else
				"$TEST_NATIVE_GIT" "$@"
			fi
			return 0
		}
		_dlw_classify_reuse_candidate() { [[ "$fixture_select_rc" == 0 ]] || return 1; printf 'legacy\n'; return 0; }
		_dlw_reuse_head_rejected() { return 1; }
		_dlw_resume_existing_worktree() { action="resume"; return 0; }
		_dlw_create_continuation_worktree() {
			local issue="$1" path="$2" merged_branch="$3"
			[[ "$issue" == 26635 && "$path" == "$repo_dir" && "$merged_branch" == feature/gh26635 ]] || printf 'bad_create_args\n'
			action="create"
			return 0
		}
		local saved_script_dir="$SCRIPT_DIR"
		SCRIPT_DIR="${saved_script_dir}/.."
		local case_rc=0
		action="" case_rc=0
		_dlw_precreate_worktree 26635 "$repo_dir" || case_rc=$?
		[[ "$action" == create && "$case_rc" == 0 ]] || printf 'merged_tree_reused\n'
		candidate="$dirty_dir" action="" case_rc=0
		_dlw_precreate_worktree 26635 "$repo_dir" || case_rc=$?
		[[ "$action" == resume && "$case_rc" == 0 ]] || printf 'dirty_checkpoint_abandoned\n'
		candidate="$dirty_dir" candidate_branch="feature/new-gh26635" include_retired=1 action="" case_rc=0
		_dlw_precreate_worktree 26635 "$repo_dir" || case_rc=$?
		[[ "$action" == resume && "$case_rc" == 0 ]] || printf 'new_checkpoint_abandoned\n'
		candidate="$repo_dir" candidate_branch="feature/gh26635" receipt_author="NONE" include_retired=0 action="" case_rc=0
		_dlw_precreate_worktree 26635 "$repo_dir" || case_rc=$?
		[[ "$action" == resume && "$case_rc" == 0 ]] || printf 'outsider_receipt_trusted\n'
		exact_head_enabled=1 receipt_pr=901 receipt_author="MEMBER" pr_body=$'For\t#26635' action="" case_rc=0
		_dlw_precreate_worktree 26635 "$repo_dir" || case_rc=$?
		[[ "$action" == create && "$case_rc" == 0 ]] || printf 'older_receipt_free_merged_tree_reused\n'
		pr_body="Refs #26635" action="" case_rc=0
		_dlw_precreate_worktree 26635 "$repo_dir" || case_rc=$?
		[[ "$action" == create && "$case_rc" == 0 ]] || printf 'refs_merged_tree_reused\n'
		candidate="$dirty_dir" action="" case_rc=0
		_dlw_precreate_worktree 26635 "$repo_dir" || case_rc=$?
		[[ "$action" == resume && "$case_rc" == 0 ]] || printf 'receipt_free_dirty_checkpoint_abandoned\n'
		candidate="$repo_dir" source_repo="other/repo" action="" case_rc=0
		_dlw_precreate_worktree 26635 "$repo_dir" || case_rc=$?
		[[ "$action" == resume && "$case_rc" == 0 ]] || printf 'foreign_head_retired\n'
		source_repo="owner/repo" pr_body="For #266350" action="" case_rc=0
		_dlw_precreate_worktree 26635 "$repo_dir" || case_rc=$?
		[[ "$action" == resume && "$case_rc" == 0 ]] || printf 'different_issue_head_retired\n'
		pr_body="For #26635" api_failure=1 action="" case_rc=0
		_dlw_precreate_worktree 26635 "$repo_dir" || case_rc=$?
		[[ "$action" == resume && "$case_rc" == 0 ]] || printf 'failed_exact_head_api_inferred_merge\n'
		exact_head_enabled=0 api_failure=0 receipt_pr=900
		receipt_author="MEMBER" merged=false action="" case_rc=0
		_dlw_precreate_worktree 26635 "$repo_dir" || case_rc=$?
		[[ "$action" == resume && "$case_rc" == 0 ]] || printf 'unmerged_pr_retired\n'
		merged=true head="1111111111111111111111111111111111111111" action="" case_rc=0
		_dlw_precreate_worktree 26635 "$repo_dir" || case_rc=$?
		[[ "$action" == resume && "$case_rc" == 0 ]] || printf 'post_merge_commits_abandoned\n'
		fixture_select_rc=2 action=""
		local rc=0
		_dlw_precreate_worktree 26635 "$repo_dir" || rc=$?
		[[ "$rc" == 1 && -z "$action" && "$_DLW_PRECREATE_FAILURE_REASON" == worktree_reuse_evidence_unavailable ]] || printf 'selector_refusal_bypassed\n'
	) || [[ -n "$failures" ]]; then
		print_result "merged partial starts fresh; checkpoints and selector guards survive" 1 "$failures"
		return 0
	fi
	print_result "merged partial starts fresh; checkpoints and selector guards survive" 0
	return 0
}

test_dirty_worktree_reuse_preserves_edits() {
	git() { "$TEST_NATIVE_GIT" "$@"; }
	local fixture_root=""
	fixture_root=$(mktemp -d)
	fixture_root=$(cd "$fixture_root" && pwd -P)
	local origin_dir="${fixture_root}/origin.git"
	local repo_dir="${fixture_root}/repo"
	local worktree_dir="${fixture_root}/dirty-worktree"
	# A fresh HOME (CI) has no managed-worktree registry; without a registry
	# file the reuse gate reports "evidence unavailable" and refuses reuse. An
	# initialised registry with no ownership/enrolment row means "not owned",
	# which is the case under test.
	local saved_registry_db="${WORKTREE_REGISTRY_DB-}" had_registry_db=0
	local saved_registry_dir="${WORKTREE_REGISTRY_DIR-}"
	[[ -z "${WORKTREE_REGISTRY_DB+x}" ]] || had_registry_db=1
	export WORKTREE_REGISTRY_DIR="${fixture_root}/registry"
	export WORKTREE_REGISTRY_DB="${WORKTREE_REGISTRY_DIR}/worktree-registry.db"
	_init_registry_db
	git init --bare "$origin_dir" >/dev/null 2>&1
	git clone "$origin_dir" "$repo_dir" >/dev/null 2>&1
	git -C "$repo_dir" config user.email "worker@example.invalid"
	git -C "$repo_dir" config user.name "Worker Test"
	git -C "$repo_dir" config commit.gpgsign false
	git -C "$repo_dir" checkout -b main >/dev/null 2>&1
	printf 'base\n' >"${repo_dir}/tracked.txt"
	git -C "$repo_dir" add tracked.txt
	git -C "$repo_dir" commit -m "test: seed" >/dev/null 2>&1
	git -C "$repo_dir" push -u origin main >/dev/null 2>&1
	git -C "$repo_dir" worktree add -b "feature/auto-test-gh26635" "$worktree_dir" main >/dev/null 2>&1
	printf 'staged\n' >"${worktree_dir}/tracked.txt"
	git -C "$worktree_dir" add tracked.txt
	printf 'unstaged\n' >>"${worktree_dir}/tracked.txt"
	printf 'untracked\n' >"${worktree_dir}/new.txt"
	local status_before=""
	status_before=$(git -C "$worktree_dir" status --porcelain)

	local test_script_dir="$SCRIPT_DIR"
	SCRIPT_DIR="${test_script_dir}/.."
	_dlw_precreate_worktree "26635" "$repo_dir"
	SCRIPT_DIR="$test_script_dir"
	local status_after=""
	status_after=$(git -C "$worktree_dir" status --porcelain)
	local result=0
	[[ "$_DLW_WORKTREE_REUSED" == "1" && "$_DLW_WORKTREE_PATH" == "$worktree_dir" && "$status_after" == "$status_before" ]] || result=1
	print_result "same-runner worktree reuse preserves staged, unstaged, and untracked edits" "$result" "before='${status_before}' after='${status_after}' reused=${_DLW_WORKTREE_REUSED}"
	test_merged_partial_selection "$repo_dir" "$worktree_dir"
	rm -rf "$fixture_root"
	if [[ "$had_registry_db" -eq 1 ]]; then
		export WORKTREE_REGISTRY_DB="$saved_registry_db"
		export WORKTREE_REGISTRY_DIR="$saved_registry_dir"
	else
		unset WORKTREE_REGISTRY_DIR
		unset WORKTREE_REGISTRY_DB
	fi
	unset -f git
	return 0
}

test_later_resolution_clears_marker() {
	local comments_json='[{"created_at":"2026-07-05T22:22:12Z","body":"WORKER_DIRTY_WORKTREE branch=feature/auto-20260706-000537-gh26635"},{"created_at":"2026-07-05T22:40:00Z","body":"<!-- worker-dirty-worktree:resolved --> recovered into PR #26666"}]'
	set +e
	TEST_GH_COMMENTS_JSON="$comments_json" \
		AIDEVOPS_DIRTY_WORKTREE_NOW_EPOCH="1783291032" \
		DISPATCH_DIRTY_WORKTREE_HOLD_SECONDS="21600" \
		_dispatch_recent_dirty_worktree_marker_active "26635" "marcusquinn/aidevops"
	local rc=$?
	set -e
	if [[ "$rc" -eq 1 ]]; then
		print_result "later resolution clears dirty marker" 0
		return 0
	fi
	print_result "later resolution clears dirty marker" 1 "expected resolved marker to fail open"
	return 0
}

test_expired_marker_does_not_block() {
	local comments_json='[{"created_at":"2026-07-05T22:22:12Z","body":"WORKER_DIRTY_WORKTREE branch=feature/auto-20260706-000537-gh26635"}]'
	set +e
	TEST_GH_COMMENTS_JSON="$comments_json" \
		AIDEVOPS_DIRTY_WORKTREE_NOW_EPOCH="1783377432" \
		DISPATCH_DIRTY_WORKTREE_HOLD_SECONDS="21600" \
		_dispatch_recent_dirty_worktree_marker_active "26635" "marcusquinn/aidevops"
	local rc=$?
	set -e
	if [[ "$rc" -eq 1 ]]; then
		print_result "expired dirty marker does not block" 0
		return 0
	fi
	print_result "expired dirty marker does not block" 1 "expected expired marker to allow dispatch"
	return 0
}

test_large_comment_payload_uses_stream_transport() {
	local padding=""
	padding=$(python3 -c 'print("x" * 150000)')
	TEST_GH_COMMENTS_JSON="[{\"created_at\":\"2026-07-05T22:22:12Z\",\"body\":\"WORKER_DIRTY_WORKTREE runner_key=runner-large ${padding}\"}]"
	set +e
	AIDEVOPS_DIRTY_WORKTREE_NOW_EPOCH="1783291032" \
		DISPATCH_DIRTY_WORKTREE_HOLD_SECONDS="21600" \
		_dispatch_recent_dirty_worktree_marker_active "26635" "marcusquinn/aidevops"
	local rc=$?
	set -e
	TEST_GH_COMMENTS_JSON="[]"
	if [[ "$rc" -eq 0 && "$_DISPATCH_DIRTY_MARKER_STATE" == *"runner_key=runner-large" ]]; then
		print_result "large comment payload avoids exec environment limits" 0
		return 0
	fi
	print_result "large comment payload avoids exec environment limits" 1 \
		"state=${_DISPATCH_DIRTY_MARKER_STATE} rc=${rc}"
	return 0
}

test_paginated_and_unknown_marker_evidence() {
	local recent='{"created_at":"2026-07-05T22:22:12Z","body":"WORKER_DIRTY_WORKTREE runner_key=runner-page-two"}'
	local resolved='{"created_at":"2026-07-05T22:40:00Z","body":"WORKER_DIRTY_WORKTREE_RESOLVED"}'
	local rc=0
	TEST_GH_COMMENTS_JSON="[[],[${recent}]]" AIDEVOPS_DIRTY_WORKTREE_NOW_EPOCH=1783291032 \
		DISPATCH_DIRTY_WORKTREE_HOLD_SECONDS=21600 \
		_dispatch_recent_dirty_worktree_marker_active 26635 marcusquinn/aidevops || rc=$?
	if [[ "$rc" -eq 0 && "$_DISPATCH_DIRTY_MARKER_STATE" == *runner_key=runner-page-two ]]; then
		print_result "recent marker on a later page is not missed" 0
	else
		print_result "recent marker on a later page is not missed" 1
	fi
	local bad_data=""
	for bad_data in '' '{}' '[{"body":"WORKER_DIRTY_WORKTREE"}]' \
		'[{"created_at":"2026-07-05T22:22:12","body":"WORKER_DIRTY_WORKTREE"}]'; do
		rc=0
		TEST_GH_COMMENTS_JSON="$bad_data" _dispatch_recent_dirty_worktree_marker_active 26635 marcusquinn/aidevops || rc=$?
		if [[ "$rc" -eq 0 && "$_DISPATCH_DIRTY_MARKER_STATE" == unknown ]]; then
			print_result "incomplete marker evidence holds instead of clearing" 0
		else
			print_result "incomplete marker evidence holds instead of clearing" 1 "$bad_data"
		fi
	done
	rc=0
	TEST_GH_COMMENTS_JSON='[]' TEST_GH_COMMENTS_RC=1 \
		_dispatch_recent_dirty_worktree_marker_active 26635 marcusquinn/aidevops || rc=$?
	if [[ "$rc" -eq 0 && "$_DISPATCH_DIRTY_MARKER_STATE" == unknown ]]; then
		print_result "API failure cannot become verified empty comments" 0
	else
		print_result "API failure cannot become verified empty comments" 1
	fi
	rc=0
	TEST_GH_COMMENTS_JSON="[[${resolved}],[${recent}]]" AIDEVOPS_DIRTY_WORKTREE_NOW_EPOCH=1783291032 \
		DISPATCH_DIRTY_WORKTREE_HOLD_SECONDS=21600 \
		_dispatch_recent_dirty_worktree_marker_active 26635 marcusquinn/aidevops || rc=$?
	if [[ "$rc" -eq 1 && "$_DISPATCH_DIRTY_MARKER_STATE" == clear ]]; then
		print_result "marker resolution uses timestamps rather than response order" 0
	else
		print_result "marker resolution uses timestamps rather than response order" 1
	fi
	return 0
}

test_evidence_unavailable_hold_is_typed() {
	local rc=0
	TEST_STATS_COUNTERS=""
	set +e
	TEST_GH_COMMENTS_JSON='[]' TEST_GH_COMMENTS_RC=75 \
		TEST_GH_COMMENTS_STDERR='[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=1893456000 reason="fixture"' \
		_dispatch_skip_for_dirty_worktree_recovery 26635 marcusquinn/aidevops
	rc=$?
	set -e
	local result=0
	[[ "$rc" -eq 0 ]] || result=1
	[[ "$_DISPATCH_DIRTY_MARKER_STATE" == unknown ]] || result=1
	[[ "$_DISPATCH_DIRTY_MARKER_EVIDENCE_KIND" == transport_deferred ]] || result=1
	[[ "$_DISPATCH_DIRTY_MARKER_REQUEST_ATTEMPTED" == false ]] || result=1
	[[ "$_DISPATCH_DIRTY_MARKER_DEFERRED_BY" == local_admission ]] || result=1
	[[ "$_DISPATCH_DIRTY_MARKER_RETRY_AT" == 1893456000 ]] || result=1
	[[ "$_DISPATCH_DIRTY_MARKER_EXIT_CODE" == 75 ]] || result=1
	grep -q 'DISPATCH_BLOCK_REASON reason=dirty_worktree_evidence_unavailable evidence_kind=transport_deferred attempted=false deferred_by=local_admission retry_at=1893456000 exit_code=75' "$LOGFILE" || result=1
	[[ "$TEST_STATS_COUNTERS" == *"dispatch_candidate_blocked_dirty_worktree_evidence_unavailable"* ]] || result=1
	print_result "unavailable marker evidence emits a typed conservative hold" "$result"
	return 0
}

test_failed_and_unparsable_evidence_are_distinct() {
	local rc=0 result=0
	TEST_GH_COMMENTS_JSON='[]' TEST_GH_COMMENTS_RC=1 TEST_GH_COMMENTS_STDERR='provider read failed' \
		_dispatch_recent_dirty_worktree_marker_active 26635 marcusquinn/aidevops || rc=$?
	[[ "$rc" -eq 0 && "$_DISPATCH_DIRTY_MARKER_EVIDENCE_KIND" == transport_failed ]] || result=1
	[[ "$_DISPATCH_DIRTY_MARKER_REQUEST_ATTEMPTED" == unknown && "$_DISPATCH_DIRTY_MARKER_EXIT_CODE" == 1 ]] || result=1
	rc=0
	TEST_GH_COMMENTS_JSON='{}' TEST_GH_COMMENTS_RC=0 TEST_GH_COMMENTS_STDERR='' \
		_dispatch_recent_dirty_worktree_marker_active 26635 marcusquinn/aidevops || rc=$?
	[[ "$rc" -eq 0 && "$_DISPATCH_DIRTY_MARKER_EVIDENCE_KIND" == unparsable ]] || result=1
	[[ "$_DISPATCH_DIRTY_MARKER_REQUEST_ATTEMPTED" == true && "$_DISPATCH_DIRTY_MARKER_EXIT_CODE" == 0 ]] || result=1
	print_result "failed and unparsable marker evidence retain distinct metadata" "$result"
	return 0
}

test_prelaunch_lease_failure_logs_durable_reason() {
	local fixture_dir=""
	fixture_dir=$(mktemp -d)
	local worker_log="${fixture_dir}/worker.log"
	local pulse_log="${fixture_dir}/pulse.log"
	local original_logfile="$LOGFILE"
	cat >"${fixture_dir}/dispatch-claim-helper.sh" <<'STUB'
#!/usr/bin/env bash
exit 7
STUB
	chmod +x "${fixture_dir}/dispatch-claim-helper.sh"
	local original_script_dir="$SCRIPT_DIR"
	SCRIPT_DIR="$fixture_dir"
	LOGFILE="$pulse_log"
	_claim_lease_token="secret-token-must-not-appear"
	_claim_lease_device="test-device"
	set +e
	_dlw_renew_prelaunch_lease "26635" "marcusquinn/aidevops" \
		"session-test" "$worker_log" "attempt-prelaunch-26635"
	local rc=$?
	set -e
	SCRIPT_DIR="$original_script_dir"
	LOGFILE="$original_logfile"
	unset _claim_lease_token _claim_lease_device
	local result=0
	[[ "$rc" -eq 1 ]] || result=1
	grep -q 'issue=26635 repo=marcusquinn/aidevops session=session-test helper_rc=7' \
		"$worker_log" || result=1
	grep -q 'issue=26635 repo=marcusquinn/aidevops session=session-test helper_rc=7' \
		"$pulse_log" || result=1
	grep -Eq 'ts=[^ ]+ attempt_id=attempt-prelaunch-26635$' "$worker_log" || result=1
	if grep -q 'secret-token-must-not-appear' "$worker_log" "$pulse_log"; then
		result=1
	fi
	print_result "prelaunch lease failure is durable without token disclosure" \
		"$result" "rc=${rc}"
	rm -rf "$fixture_dir"
	return 0
}

test_expired_marker_clears_once_with_audit() {
	local marker='{"created_at":"2026-07-05T22:22:12Z","body":"WORKER_DIRTY_WORKTREE branch=feature/auto-20260706-000537-gh26635 runner_key=runner-other"}'
	TEST_GH_POST_COUNT=0
	set +e
	TEST_GH_COMMENTS_JSON="[${marker}]" \
		AIDEVOPS_DIRTY_WORKTREE_NOW_EPOCH="1783377432" \
		DISPATCH_DIRTY_WORKTREE_HOLD_SECONDS="21600" \
		_dispatch_skip_for_dirty_worktree_recovery "26635" "marcusquinn/aidevops"
	local first_rc=$?
	set -e
	local resolution='{"created_at":"2026-07-07T22:40:00Z","body":"<!-- worker-dirty-worktree:resolved --> WORKER_DIRTY_WORKTREE_RESOLVED"}'
	set +e
	TEST_GH_COMMENTS_JSON="[${marker},${resolution}]" \
		AIDEVOPS_DIRTY_WORKTREE_NOW_EPOCH="1783377432" \
		DISPATCH_DIRTY_WORKTREE_HOLD_SECONDS="21600" \
		_dispatch_skip_for_dirty_worktree_recovery "26635" "marcusquinn/aidevops"
	local second_rc=$?
	set -e
	if [[ "$first_rc" -eq 1 && "$second_rc" -eq 1 && "$TEST_GH_POST_COUNT" -eq 1 ]]; then
		print_result "expired unrecoverable marker clears once with audit evidence" 0
		return 0
	fi
	print_result "expired unrecoverable marker clears once with audit evidence" 1 "first=${first_rc} second=${second_rc} posts=${TEST_GH_POST_COUNT}"
	return 0
}

main() {
	load_lib
	test_recent_marker_blocks_dispatch
	test_same_runner_marker_allows_resume
	test_same_runner_skip_gate_proceeds
	test_dirty_worktree_reuse_preserves_edits
	test_later_resolution_clears_marker
	test_expired_marker_does_not_block
	test_large_comment_payload_uses_stream_transport
	test_paginated_and_unknown_marker_evidence
	test_evidence_unavailable_hold_is_typed
	test_failed_and_unparsable_evidence_are_distinct
	test_prelaunch_lease_failure_logs_durable_reason
	test_expired_marker_clears_once_with_audit
	test_marker_without_runner_key_stays_blocked

	printf '\nRan %s tests, %s failed.\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
