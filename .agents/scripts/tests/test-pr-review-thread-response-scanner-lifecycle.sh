#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

# Re-review, locking, candidate rotation, and mutation tests.
# Sourced by test-pr-review-thread-response-scanner.sh; not a standalone suite.
# The entry point owns strict mode, TEST_SCRIPT_DIR, and shared test state.

[[ -n "${_PRRTS_TEST_LIFECYCLE_LOADED:-}" ]] && return 0
_PRRTS_TEST_LIFECYCLE_LOADED=1

test_mark_complete_requests_trusted_rereview_once_per_changed_head() {
	setup_test_env
	write_rereview_dispatch_state
	set_trusted_change_request_review
	export STUB_PULL_HEAD_OID="$TEST_HEAD_OID_2"
	export STUB_THREADS_MODE="none"
	$SCANNER mark-complete owner/repo 1 repaired_head
	$SCANNER mark-complete owner/repo 1 repaired_head
	local rereview_state="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.rereview"
	if [[ "$(wc -l <"$PR_EDIT_LOG")" -eq 1 ]] &&
		grep -Fq -- '--add-reviewer trusted-reviewer' "$PR_EDIT_LOG" &&
		grep -Fxq "head_sha=${TEST_HEAD_OID_2}" "$rereview_state" &&
		grep -Fxq 'reviewers=trusted-reviewer' "$rereview_state"; then
		print_result "mark-complete requests one trusted re-review per changed head" 0
	else
		print_result "mark-complete requests one trusted re-review per changed head" 1 \
			"edits=$(tr '\n' ';' <"$PR_EDIT_LOG" 2>/dev/null || printf ''), state=$(tr '\n' ';' <"$rereview_state" 2>/dev/null || printf '')"
	fi
	teardown_test_env
	return 0
}

test_mark_complete_skips_rereview_without_changed_head() {
	setup_test_env
	write_rereview_dispatch_state
	set_trusted_change_request_review
	export STUB_PULL_HEAD_OID="$TEST_HEAD_OID_1"
	$SCANNER mark-complete owner/repo 1 no_push
	local state_file="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.state"
	if [[ ! -s "$PR_EDIT_LOG" ]] && grep -Fxq 'analysis_complete=true' "$state_file"; then
		print_result "mark-complete does not request re-review without a changed head" 0
	else
		print_result "mark-complete does not request re-review without a changed head" 1
	fi
	teardown_test_env
	return 0
}

test_mark_complete_fails_closed_on_unknown_reviewer_identity() {
	setup_test_env
	write_rereview_dispatch_state
	export STUB_PULL_HEAD_OID="$TEST_HEAD_OID_2"
	export STUB_THREADS_MODE="none"
	export STUB_REVIEWS_RESPONSE='[[{"id":12,"submitted_at":"2026-08-28T01:00:00Z","state":"CHANGES_REQUESTED","commit_id":"'"$TEST_HEAD_OID_1"'","author_association":"OWNER","user":{"login":"unknown reviewer","type":"User"}}]]'
	$SCANNER mark-complete owner/repo 1 unknown_reviewer
	if [[ ! -s "$PR_EDIT_LOG" ]]; then
		print_result "mark-complete never requests an unvalidated reviewer identity" 0
	else
		print_result "mark-complete never requests an unvalidated reviewer identity" 1
	fi
	teardown_test_env
	return 0
}

test_mark_complete_defers_rereview_until_all_threads_converge() {
	setup_test_env
	write_rereview_dispatch_state
	set_trusted_change_request_review
	export STUB_PULL_HEAD_OID="$TEST_HEAD_OID_2"
	export STUB_THREADS_MODE="human"
	$SCANNER mark-complete owner/repo 1 partial_batch
	if [[ ! -s "$PR_EDIT_LOG" ]] && grep -Fq 'unresolved review threads remain' "$LOGFILE"; then
		print_result "mark-complete defers re-review while unresolved threads remain" 0
	else
		print_result "mark-complete defers re-review while unresolved threads remain" 1
	fi
	teardown_test_env
	return 0
}

test_mark_complete_preserves_incomplete_state_when_rereview_write_fails() {
	setup_test_env
	write_rereview_dispatch_state
	set_trusted_change_request_review
	export STUB_PULL_HEAD_OID="$TEST_HEAD_OID_2"
	export STUB_THREADS_MODE="none"
	export STUB_REREVIEW_REQUEST_FAIL="true"
	local mark_rc=0
	$SCANNER mark-complete owner/repo 1 request_failed || mark_rc=$?
	local state_file="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.state"
	local rereview_state="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.rereview"
	if [[ "$mark_rc" -eq 1 && ! -f "$rereview_state" ]] &&
		! grep -Fxq 'analysis_complete=true' "$state_file"; then
		print_result "mark-complete fails closed when the re-review request fails" 0
	else
		print_result "mark-complete fails closed when the re-review request fails" 1 "rc=${mark_rc}"
	fi
	teardown_test_env
	return 0
}

test_mark_blocked_never_requests_rereview() {
	setup_test_env
	write_rereview_dispatch_state
	set_trusted_change_request_review
	export STUB_PULL_HEAD_OID="$TEST_HEAD_OID_2"
	$SCANNER mark-blocked owner/repo 1 code remediation_failed
	if [[ ! -s "$PR_EDIT_LOG" ]]; then
		print_result "mark-blocked never requests re-review" 0
	else
		print_result "mark-blocked never requests re-review" 1
	fi
	teardown_test_env
	return 0
}

test_mark_blocked_rejects_capacity_and_mark_progress_records() {
	setup_test_env
	local state_file="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.state"
	local rc=0
	$SCANNER mark-blocked owner/repo 1 infrastructure session_capacity_insufficient 2>/dev/null || rc=$?
	if [[ "$rc" -ne 0 && ! -f "$state_file" ]]; then
		print_result "mark-blocked refuses session_capacity reason" 0
	else
		print_result "mark-blocked refuses session_capacity reason" 1 "rc=${rc}"
	fi
	# Missing starting-head evidence must not create terminal progress state.
	unset AIDEVOPS_PR_REPAIR_HEAD_SHA
	rc=0
	AIDEVOPS_PR_REPAIR_HEAD_SHA="" $SCANNER mark-progress owner/repo 1 no_start 2>/dev/null || rc=$?
	if [[ "$rc" -eq 2 && ! -f "$state_file" ]]; then
		print_result "mark-progress rejects unknown starting head without writing state" 0
	else
		print_result "mark-progress rejects unknown starting head without writing state" 1
	fi
	write_rereview_dispatch_state
	local original_state=""
	original_state="$(<"$state_file")"
	rc=0
	$SCANNER mark-progress owner/repo 1 unchanged 2>/dev/null || rc=$?
	if [[ "$rc" -eq 2 && "$(<"$state_file")" == "$original_state" ]]; then
		print_result "mark-progress rejects unchanged published head without writing state" 0
	else
		print_result "mark-progress rejects unchanged published head without writing state" 1
	fi
	rc=0
	STUB_PULL_HEAD_OID=invalid $SCANNER mark-progress owner/repo 1 unknown_head 2>/dev/null || rc=$?
	if [[ "$rc" -eq 2 && "$(<"$state_file")" == "$original_state" ]]; then
		print_result "mark-progress fails closed on unverifiable published head" 0
	else
		print_result "mark-progress fails closed on unverifiable published head" 1
	fi
	export STUB_PULL_HEAD_OID="$TEST_HEAD_OID_2"
	$SCANNER mark-progress owner/repo 1 partial_enrichment
	if grep -Fxq 'analysis_complete=false' "$state_file" &&
		grep -Fxq 'maintainer_attention=false' "$state_file" &&
		grep -Fxq 'blocked_by=none' "$state_file"; then
		print_result "mark-progress records progress without attention" 0
	else
		print_result "mark-progress records progress without attention" 1
	fi
	# Exercise inflight ordering independently of head/fingerprint cooldown rules.
	rc=0
	bash -c '
		source "$1"
		now=$(date +%s)
		_prrts_write_state owner/repo 1 old_fingerprint 1 "$((now - 10))" 1 false "$TEST_HEAD_OID_1"
		_prrts_write_analysis_state owner/repo 1 false none false progress:partial
		_prrts_should_dispatch owner/repo 1 new_fingerprint "$now" "$TEST_HEAD_OID_1" || exit 1
		export STUB_ACTIVE_RESPONSE_WORKER=pr-review-thread-response-owner-repo-1
		rc=0
		_prrts_should_dispatch owner/repo 1 new_fingerprint "$now" "$TEST_HEAD_OID_2" || rc=$?
		[[ "$rc" -eq "$PRRTS_RC_DISPATCH_DEFERRED" ]] || exit 1
		unset STUB_ACTIVE_RESPONSE_WORKER
		# Simulate a later dispatch retaining an older progress record.
		state_file=$(_prrts_state_file owner/repo 1)
		printf "dispatched_at=%s\n" "$((now + 1))" >>"$state_file"
		rc=0
		_prrts_should_dispatch owner/repo 1 new_fingerprint "$((now + 2))" "$TEST_HEAD_OID_2" || rc=$?
		[[ "$rc" -eq "$PRRTS_RC_DISPATCH_DEFERRED" ]] || exit 1
	' _ "$SCANNER" || rc=$?
	print_result "fresh progress bypasses inflight only after active-worker guard; stale progress defers" "$rc"
	teardown_test_env
	return 0
}

test_mark_blocked_publishes_continuation_finding() {
	setup_test_env
	local gh_log="${TEST_ROOT}/continuation-gh.log"
	cat >"${TEST_ROOT}/bin/gh" <<'GH_STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${CONT_GH_LOG}"
if [[ "$*" == *'--method POST'* && "${CONT_POST_FAIL:-false}" == true ]]; then
	exit 1
fi
exit 0
GH_STUB
	chmod +x "${TEST_ROOT}/bin/gh"
	export CONT_GH_LOG="$gh_log"
	local details_file="${TEST_ROOT}/continuation-details.txt"
	printf 'needs a maintainer choice' >"$details_file"
	# Ordinary review workers carry no linked issue: nothing is published.
	$SCANNER mark-blocked owner/repo 1 decision needs_choice "$details_file"
	local ordinary_posts=0
	[[ -f "$gh_log" ]] && ordinary_posts=$(grep -c 'issues/77/comments' "$gh_log" || true)
	AIDEVOPS_PR_REPAIR_LINKED_ISSUE=77 AIDEVOPS_PR_REPAIR_HEAD_SHA="$TEST_HEAD_OID_1" \
		$SCANNER mark-blocked owner/repo 1 decision needs_choice "$details_file"
	if [[ "$ordinary_posts" -eq 0 ]] &&
		grep -Fq 'repos/owner/repo/issues/77/comments --method POST' "$gh_log" &&
		grep -Fq 'CONTINUATION_BLOCKER_FINDING' "$gh_log"; then
		print_result "mark-blocked publishes continuation finding only for continuation workers" 0
	else
		print_result "mark-blocked publishes continuation finding only for continuation workers" 1 \
			"log=$(tr '\n' ';' <"$gh_log" 2>/dev/null || printf '')"
	fi
	local pending_file="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.blocker-pending.json"
	export CONT_POST_FAIL=true
	AIDEVOPS_PR_REPAIR_LINKED_ISSUE=77 AIDEVOPS_PR_REPAIR_HEAD_SHA="$TEST_HEAD_OID_1" \
		$SCANNER mark-blocked owner/repo 1 decision publication_retry "$details_file"
	if [[ -s "$pending_file" ]] &&
		grep -Fxq 'analysis_complete=true' "${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.state"; then
		print_result "failed blocker publication persists payload without failing local completion" 0
	else
		print_result "failed blocker publication persists payload without failing local completion" 1
	fi
	unset CONT_POST_FAIL
	# A fresh recovery process needs neither the worker environment nor details file.
	rm -f "$details_file"
	bash -c 'source "$1"; _prrts_retry_continuation_blocker owner/repo 1 77' _ "$SCANNER"
	if [[ ! -f "$pending_file" ]] && grep -Fq 'publication_retry' "$gh_log"; then
		print_result "continuation recovery republishes saved finding and clears pending payload" 0
	else
		print_result "continuation recovery republishes saved finding and clears pending payload" 1
	fi
	unset CONT_GH_LOG
	teardown_test_env
	return 0
}

# t19039: logs every gh call; issue list and issue edit are switchable.
write_prerequisite_gh_stub() {
	cat >"${TEST_ROOT}/bin/gh" <<'GH_STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${PREREQ_GH_LOG}"
if [[ "$1" == "issue" && "${2:-}" == "list" ]]; then
	[[ "${PREREQ_LOOKUP_FAIL:-0}" == "1" ]] && exit 1
	printf '%s\n' "${PREREQ_ISSUE_LIST:-[]}"
	exit 0
fi
if [[ "$1" == "issue" && "${2:-}" == "edit" && "${PREREQ_EDIT_FAIL:-0}" == "1" ]]; then
	exit 1
fi
exit 0
GH_STUB
	chmod +x "${TEST_ROOT}/bin/gh"
	export PREREQ_GH_LOG="${TEST_ROOT}/prereq-gh.log"
	: >"$PREREQ_GH_LOG"
	return 0
}

test_route_prerequisite_refuses_out_of_scope() {
	setup_test_env
	write_upstream_route_fixtures
	write_prerequisite_gh_stub
	local details="${TEST_ROOT}/up-details.txt" bad=0 rc=0 kind="" reason=""
	# Ordinary review-thread workers carry no linked issue.
	$SCANNER route-prerequisite owner/repo 1 code missing_guard "$details" >/dev/null 2>&1 || rc=$?
	[[ "$rc" -eq 2 ]] || bad=1
	while IFS=' ' read -r kind reason; do
		rc=0
		AIDEVOPS_PR_REPAIR_LINKED_ISSUE=42 $SCANNER route-prerequisite owner/repo 1 "$kind" "$reason" "$details" >/dev/null 2>&1 || rc=$?
		[[ "$rc" -eq 2 ]] || bad=1
	done <<'CASES'
decision missing_guard
maintainer missing_guard
code Capacity_exhausted
infrastructure starter_template_fix
code ---
CASES
	if [[ "$bad" -eq 0 && ! -s "$UPSTREAM_ISSUE_LOG" ]] && ! grep -q '^issue edit' "$PREREQ_GH_LOG"; then
		print_result "route-prerequisite refuses non-continuation, decision, capacity and upstream cases" 0
	else
		print_result "route-prerequisite refuses non-continuation, decision, capacity and upstream cases" 1 \
			"bad=${bad}, created=$(<"$UPSTREAM_ISSUE_LOG"), gh=$(tr '\n' ';' <"$PREREQ_GH_LOG")"
	fi
	teardown_test_env
	return 0
}

test_route_prerequisite_creates_holds_and_reuses() {
	setup_test_env
	write_upstream_route_fixtures
	write_prerequisite_gh_stub
	local details="${TEST_ROOT}/up-details.txt" first="" second="" rc=0
	local state_file="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.prerequisite"
	local marker="aidevops:checkpoint-prerequisite:owner/repo#42:missing_builder_guard"
	first="$(AIDEVOPS_PR_REPAIR_LINKED_ISSUE=42 $SCANNER route-prerequisite owner/repo 1 code "Missing builder guard" "$details" 2>/dev/null)" || first=""
	if [[ "$first" == "https://github.com/owner/repo/issues/77" ]] &&
		[[ "$(wc -l <"$UPSTREAM_ISSUE_LOG" | tr -d ' ')" == "1" ]] &&
		grep -Fq -- '--repo owner/repo' "$UPSTREAM_ISSUE_LOG" &&
		grep -Fq -- '--label auto-dispatch,tier:standard,bug' "$UPSTREAM_ISSUE_LOG" &&
		grep -Fq -- "$marker" "${UPSTREAM_ISSUE_LOG}.body" &&
		grep -Fq 'draft PR #1 (linked issue #42)' "${UPSTREAM_ISSUE_LOG}.body" &&
		grep -Fq 'issue edit 42 --repo owner/repo --add-label blocked-by:#77' "$PREREQ_GH_LOG" &&
		[[ -s "$state_file" ]]; then
		print_result "route-prerequisite creates one issue and holds the linked issue blocked-by:#N" 0
	else
		print_result "route-prerequisite creates one issue and holds the linked issue blocked-by:#N" 1 \
			"first=${first}, created=$(<"$UPSTREAM_ISSUE_LOG"), gh=$(tr '\n' ';' <"$PREREQ_GH_LOG")"
	fi
	# The finding names the routed prerequisite once, then the record is consumed.
	AIDEVOPS_PR_REPAIR_LINKED_ISSUE=42 AIDEVOPS_PR_REPAIR_HEAD_SHA="$TEST_HEAD_OID_1" \
		$SCANNER mark-blocked owner/repo 1 code missing_builder_guard "$details" >/dev/null 2>&1 || true
	if grep -Fq 'Prerequisite #77 is queued for a worker' "$PREREQ_GH_LOG" &&
		! grep -Fq 'Next action for the brief owner' "$PREREQ_GH_LOG" && [[ ! -f "$state_file" ]]; then
		print_result "continuation finding names the prerequisite and consumes the record" 0
	else
		print_result "continuation finding names the prerequisite and consumes the record" 1 "gh=$(tr '\n' ';' <"$PREREQ_GH_LOG")"
	fi
	export PREREQ_ISSUE_LIST="[{\"number\":77,\"state\":\"OPEN\",\"body\":\"<!-- ${marker} -->\"}]"
	second="$(AIDEVOPS_PR_REPAIR_LINKED_ISSUE=42 $SCANNER route-prerequisite owner/repo 1 code missing_builder_guard "$details" 2>/dev/null)" || second=""
	if [[ "$second" == "$first" && "$(wc -l <"$UPSTREAM_ISSUE_LOG" | tr -d ' ')" == "1" ]]; then
		print_result "route-prerequisite reuses an open prerequisite" 0
	else
		print_result "route-prerequisite reuses an open prerequisite" 1 "second=${second}"
	fi
	export PREREQ_ISSUE_LIST="[{\"number\":77,\"state\":\"CLOSED\",\"body\":\"<!-- ${marker} -->\"}]"
	rc=0
	AIDEVOPS_PR_REPAIR_LINKED_ISSUE=42 $SCANNER route-prerequisite owner/repo 1 code missing_builder_guard "$details" >/dev/null 2>&1 || rc=$?
	if [[ "$rc" -eq 3 && "$(wc -l <"$UPSTREAM_ISSUE_LOG" | tr -d ' ')" == "1" ]]; then
		print_result "route-prerequisite refuses a closed prerequisite instead of looping" 0
	else
		print_result "route-prerequisite refuses a closed prerequisite instead of looping" 1 "rc=${rc}"
	fi
	unset PREREQ_ISSUE_LIST
	# The reuse above rewrote the record; failure paths must not write one.
	rm -f "$state_file"
	export PREREQ_LOOKUP_FAIL=1
	rc=0
	AIDEVOPS_PR_REPAIR_LINKED_ISSUE=42 $SCANNER route-prerequisite owner/repo 1 code other_guard "$details" >/dev/null 2>&1 || rc=$?
	unset PREREQ_LOOKUP_FAIL
	export PREREQ_EDIT_FAIL=1
	local edit_rc=0
	AIDEVOPS_PR_REPAIR_LINKED_ISSUE=42 $SCANNER route-prerequisite owner/repo 1 code other_guard "$details" >/dev/null 2>&1 || edit_rc=$?
	unset PREREQ_EDIT_FAIL
	if [[ "$rc" -eq 1 && "$edit_rc" -eq 1 && "$(wc -l <"$UPSTREAM_ISSUE_LOG" | tr -d ' ')" == "2" && ! -f "$state_file" ]]; then
		print_result "route-prerequisite fails closed on lookup failure and records no hold when labelling fails" 0
	else
		print_result "route-prerequisite fails closed on lookup failure and records no hold when labelling fails" 1 \
			"lookup_rc=${rc}, edit_rc=${edit_rc}, created=$(wc -l <"$UPSTREAM_ISSUE_LOG")"
	fi
	teardown_test_env
	return 0
}

test_mark_blocked_publishes_review_thread_finding() {
	setup_test_env
	local gh_log="${TEST_ROOT}/review-gh.log"
	local posted_flag="${TEST_ROOT}/review-posted.flag"
	cat >"${TEST_ROOT}/bin/gh" <<'GH_STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${REV_GH_LOG}"
if [[ "$*" == *'--method POST'* ]]; then
	[[ "${REV_POST_FAIL:-false}" == true ]] && exit 1
	: >"${REV_POSTED_FLAG}"
	exit 0
fi
if [[ "$*" == *'issues/1/comments'* && -f "${REV_POSTED_FLAG}" ]]; then
	printf '42\n'
fi
exit 0
GH_STUB
	chmod +x "${TEST_ROOT}/bin/gh"
	export REV_GH_LOG="$gh_log" REV_POSTED_FLAG="$posted_flag"
	local details_file="${TEST_ROOT}/review-details.txt"
	printf 'needs a maintainer choice' >"$details_file"
	local pr_posts=0
	$SCANNER mark-blocked owner/repo 1 decision needs_choice "$details_file"
	pr_posts=$(grep -c 'issues/1/comments.*--method POST' "$gh_log" || true)
	$SCANNER mark-blocked owner/repo 1 decision needs_choice "$details_file"
	local repeat_posts=0
	repeat_posts=$(grep -c 'issues/1/comments.*--method POST' "$gh_log" || true)
	if [[ "$pr_posts" -eq 1 && "$repeat_posts" -eq 1 ]] &&
		grep -Fq 'REVIEW_THREAD_BLOCKER_FINDING' "$gh_log"; then
		print_result "mark-blocked decision posts one PR comment per head" 0
	else
		print_result "mark-blocked decision posts one PR comment per head" 1 "posts=${pr_posts}/${repeat_posts}"
	fi
	rm -f "$posted_flag" "$gh_log"
	$SCANNER mark-blocked owner/repo 2 code needs_fix "$details_file"
	$SCANNER mark-blocked owner/repo 2 infrastructure needs_infra "$details_file"
	AIDEVOPS_PR_REPAIR_LINKED_ISSUE=77 AIDEVOPS_PR_REPAIR_HEAD_SHA="$TEST_HEAD_OID_1" \
		$SCANNER mark-blocked owner/repo 3 maintainer needs_choice "$details_file"
	if ! grep -Fq 'issues/2/comments' "$gh_log" && ! grep -Fq 'issues/3/comments' "$gh_log"; then
		print_result "code/infrastructure and continuation blocks publish no PR comment" 0
	else
		print_result "code/infrastructure and continuation blocks publish no PR comment" 1
	fi
	rm -f "$posted_flag" "$gh_log"
	export REV_POST_FAIL=true
	$SCANNER mark-blocked owner/repo 4 maintainer retry_reason "$details_file"
	local pending_file="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-4.review-blocker-pending.json"
	if [[ -s "$pending_file" ]] &&
		grep -Fxq 'analysis_complete=true' "${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-4.state"; then
		print_result "failed review-thread blocker post keeps state and pending payload" 0
	else
		print_result "failed review-thread blocker post keeps state and pending payload" 1
	fi
	unset REV_POST_FAIL
	bash -c 'source "$1"; _prrts_retry_review_thread_blocker owner/repo 4' _ "$SCANNER"
	if [[ ! -f "$pending_file" ]] && grep -Fq 'retry_reason' "$gh_log"; then
		print_result "review-thread blocker retry posts saved payload and clears pending" 0
	else
		print_result "review-thread blocker retry posts saved payload and clears pending" 1
	fi
	unset REV_GH_LOG REV_POSTED_FLAG
	teardown_test_env
	return 0
}

test_dispatch_pr_skips_when_pr_lock_held() {
	setup_test_env
	local lock_dir="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.lock"
	local dispatch_rc=0
	local owner_process_start=""
	owner_process_start=$(process_start_for_pid "$$")
	mkdir -p "$lock_dir"
	{
		printf 'pid=%s\n' "$$"
		printf 'created_at=%s\n' "$(date +%s)"
		printf 'owner_process_start=%s\n' "$owner_process_start"
	} >"${lock_dir}/metadata"
	$SCANNER dispatch-pr owner/repo "${TEST_ROOT}/repo" 1 || dispatch_rc=$?
	if [[ "$dispatch_rc" -eq 10 && ! -s "$HEADLESS_LOG" ]]; then
		print_result "dispatch-pr reports held repo PR lock as deferred" 0
	else
		print_result "dispatch-pr reports held repo PR lock as deferred" 1 "rc=${dispatch_rc}, lock-held dispatch unexpectedly launched"
	fi
	teardown_test_env
	return 0
}

test_dispatch_pr_reports_deduplicated_dispatch() {
	setup_test_env
	PR_REVIEW_THREAD_RESPONSE_INCLUDE_HUMAN=true $SCANNER dispatch-pr owner/repo "${TEST_ROOT}/repo" 1
	wait_for_headless_log || true
	: >"$HEADLESS_LOG"
	local dispatch_rc=0
	PR_REVIEW_THREAD_RESPONSE_INCLUDE_HUMAN=true $SCANNER dispatch-pr owner/repo "${TEST_ROOT}/repo" 1 || dispatch_rc=$?
	if [[ "$dispatch_rc" -eq 10 && ! -s "$HEADLESS_LOG" ]] &&
		grep -Eq 'dispatch state active|same thread fingerprint dispatched' "$LOGFILE" 2>/dev/null; then
		print_result "dispatch-pr reports a deduplicated targeted dispatch with deferred outcome" 0
	else
		print_result "dispatch-pr reports a deduplicated targeted dispatch with deferred outcome" 1 \
			"rc=${dispatch_rc}, headless=$(wc -c <"$HEADLESS_LOG" 2>/dev/null || printf 0), log=$(tr '\n' ';' <"$LOGFILE" 2>/dev/null || printf '')"
	fi
	teardown_test_env
	return 0
}

test_dispatch_pr_reports_active_worker_as_deferred() {
	setup_test_env
	export STUB_ACTIVE_RESPONSE_WORKER="pr-review-thread-response-owner-repo-1"
	local dispatch_rc=0
	PR_REVIEW_THREAD_RESPONSE_INCLUDE_HUMAN=true $SCANNER dispatch-pr owner/repo "${TEST_ROOT}/repo" 1 || dispatch_rc=$?
	if [[ "$dispatch_rc" -eq 10 && ! -s "$HEADLESS_LOG" ]] &&
		grep -q 'response worker already active' "$LOGFILE" 2>/dev/null; then
		print_result "dispatch-pr reports an active response worker as deferred" 0
	else
		print_result "dispatch-pr reports an active response worker as deferred" 1 \
			"rc=${dispatch_rc}, headless=$(wc -c <"$HEADLESS_LOG" 2>/dev/null || printf 0), log=$(tr '\n' ';' <"$LOGFILE" 2>/dev/null || printf '')"
	fi
	teardown_test_env
	return 0
}

test_dispatch_pr_reclaims_stale_lock() {
	setup_test_env
	local lock_dir="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.lock"
	local old_epoch=""
	old_epoch="$(($(date +%s) - 120))"
	mkdir -p "$lock_dir"
	{
		printf 'pid=%s\n' "legacy-owner"
		printf 'created_at=%s\n' "$old_epoch"
	} >"${lock_dir}/metadata"
	PR_REVIEW_THREAD_RESPONSE_LOCK_STALE=60 $SCANNER dispatch-pr owner/repo "${TEST_ROOT}/repo" 1
	wait_for_headless_log || true
	local state_file="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.state"
	if [[ -s "$HEADLESS_LOG" && -f "$state_file" && ! -d "$lock_dir" ]]; then
		print_result "dispatch-pr reclaims stale repo PR lock" 0
	else
		print_result "dispatch-pr reclaims stale repo PR lock" 1 "headless=$(wc -c <"$HEADLESS_LOG" 2>/dev/null || printf 0), state=${state_file}, lock_dir=${lock_dir}"
	fi
	teardown_test_env
	return 0
}

test_dispatch_pr_reclaims_dead_young_lock() {
	setup_test_env
	local lock_dir="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.lock"
	mkdir -p "$lock_dir"
	{
		printf 'pid=%s\n' "999999"
		printf 'created_at=%s\n' "$(date +%s)"
		printf 'owner_process_start=%s\n' "dead-owner"
	} >"${lock_dir}/metadata"
	$SCANNER dispatch-pr owner/repo "${TEST_ROOT}/repo" 1
	wait_for_headless_log || true
	if [[ -s "$HEADLESS_LOG" && ! -d "$lock_dir" ]]; then
		print_result "dispatch-pr immediately reclaims a dead young lock owner" 0
	else
		print_result "dispatch-pr immediately reclaims a dead young lock owner" 1 "lock_dir=${lock_dir}"
	fi
	teardown_test_env
	return 0
}

test_dispatch_pr_reclaims_pid_reused_young_lock() {
	setup_test_env
	local lock_dir="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.lock"
	mkdir -p "$lock_dir"
	{
		printf 'pid=%s\n' "$$"
		printf 'created_at=%s\n' "$(date +%s)"
		printf 'owner_process_start=%s\n' "definitely-not-the-current-process-start"
	} >"${lock_dir}/metadata"
	$SCANNER dispatch-pr owner/repo "${TEST_ROOT}/repo" 1
	wait_for_headless_log || true
	if [[ -s "$HEADLESS_LOG" && ! -d "$lock_dir" ]]; then
		print_result "dispatch-pr reclaims a young lock after PID identity reuse" 0
	else
		print_result "dispatch-pr reclaims a young lock after PID identity reuse" 1 "lock_dir=${lock_dir}"
	fi
	teardown_test_env
	return 0
}

test_dispatch_pr_preserves_malformed_young_lock_until_age_fallback() {
	setup_test_env
	local lock_dir="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.lock"
	local dispatch_rc=0
	mkdir -p "$lock_dir"
	{
		printf 'pid=%s\n' "not-a-pid"
		printf 'created_at=%s\n' "$(date +%s)"
	} >"${lock_dir}/metadata"
	$SCANNER dispatch-pr owner/repo "${TEST_ROOT}/repo" 1 || dispatch_rc=$?
	if [[ "$dispatch_rc" -eq 10 && ! -s "$HEADLESS_LOG" && -d "$lock_dir" ]]; then
		print_result "dispatch-pr preserves malformed young legacy lock for age fallback" 0
	else
		print_result "dispatch-pr preserves malformed young legacy lock for age fallback" 1 "rc=${dispatch_rc}, lock_dir=${lock_dir}"
	fi
	teardown_test_env
	return 0
}

test_dispatch_pr_preserves_indeterminate_young_lock_until_age_fallback() {
	# Linux reads /proc/<pid>/stat directly, so the ps stub cannot make the
	# owner start token unobservable there; the path is only reachable via ps.
	if [[ -r "/proc/$$/stat" ]]; then
		print_skip "dispatch-pr preserves indeterminate young lock for age fallback" \
			"/proc start token is observable; ps-only path unreachable"
		return 0
	fi
	setup_test_env
	local lock_dir="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.lock"
	local dispatch_rc=0
	mkdir -p "$lock_dir"
	{
		printf 'pid=%s\n' "$$"
		printf 'created_at=%s\n' "$(date +%s)"
		printf 'owner_process_start=%s\n' "known-owner-start"
	} >"${lock_dir}/metadata"
	STUB_PS_LSTART_UNAVAILABLE=1 $SCANNER dispatch-pr owner/repo "${TEST_ROOT}/repo" 1 || dispatch_rc=$?
	if [[ "$dispatch_rc" -eq 10 && ! -s "$HEADLESS_LOG" && -d "$lock_dir" ]]; then
		print_result "dispatch-pr preserves indeterminate young lock for age fallback" 0
	else
		print_result "dispatch-pr preserves indeterminate young lock for age fallback" 1 "rc=${dispatch_rc}, lock_dir=${lock_dir}"
	fi
	teardown_test_env
	return 0
}

test_dispatch_pr_reclaims_aged_empty_orphan_lock() {
	setup_test_env
	local lock_dir="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.lock"
	local old_epoch=""
	old_epoch="$(($(date +%s) - 120))"
	mkdir -p "$lock_dir"
	python3 -c 'import os, sys; t = int(sys.argv[2]); os.utime(sys.argv[1], (t, t))' "$lock_dir" "$old_epoch"
	PR_REVIEW_THREAD_RESPONSE_EMPTY_LOCK_STALE=60 $SCANNER dispatch-pr owner/repo "${TEST_ROOT}/repo" 1
	wait_for_headless_log || true
	local state_file="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.state"
	if [[ -s "$HEADLESS_LOG" && -f "$state_file" && ! -d "$lock_dir" ]] &&
		grep -Fq 'removing stale dispatch lock' "$LOGFILE" 2>/dev/null; then
		print_result "dispatch-pr reclaims aged metadata-less orphan lock (GH#43295)" 0
	else
		print_result "dispatch-pr reclaims aged metadata-less orphan lock (GH#43295)" 1 "headless=$(wc -c <"$HEADLESS_LOG" 2>/dev/null || printf 0), lock_dir=${lock_dir}, log=$(tr '\n' ';' <"$LOGFILE" 2>/dev/null || printf '')"
	fi
	teardown_test_env
	return 0
}

test_dispatch_pr_preserves_fresh_empty_lock_within_grace() {
	setup_test_env
	local lock_dir="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR}/owner-repo-1.lock"
	local dispatch_rc=0
	mkdir -p "$lock_dir"
	PR_REVIEW_THREAD_RESPONSE_EMPTY_LOCK_STALE=60 $SCANNER dispatch-pr owner/repo "${TEST_ROOT}/repo" 1 || dispatch_rc=$?
	if [[ "$dispatch_rc" -eq 10 && ! -s "$HEADLESS_LOG" && -d "$lock_dir" ]]; then
		print_result "dispatch-pr preserves fresh metadata-less lock within grace (GH#43295)" 0
	else
		print_result "dispatch-pr preserves fresh metadata-less lock within grace (GH#43295)" 1 "rc=${dispatch_rc}, lock_dir=${lock_dir}"
	fi
	teardown_test_env
	return 0
}

test_dispatch_yields_at_stage_deadline_and_persists_cursor() {
	setup_test_env
	local state_dir="$AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR"
	local cursor_file="${state_dir}/owner-repo-cursor.state"
	local now_epoch=""
	now_epoch="$(date +%s)"
	export PR_REVIEW_THREAD_RESPONSE_MAX_PER_REPO=3
	export STUB_PR_LIST=$'1\tOne\tfalse\torigin:worker\tfeature/one\t'"${TEST_HEAD_OID_1}"$'\tworker-bot\n2\tTwo\tfalse\torigin:worker\tfeature/two\t'"${TEST_HEAD_OID_1}"$'\tworker-bot\n3\tThree\tfalse\torigin:worker\tfeature/three\t'"${TEST_HEAD_OID_1}"$'\tworker-bot'

	# Immediate deadline yield before scanning/dispatching any candidate.
	PULSE_STAGE_DEADLINE_EPOCH=$((now_epoch + 5)) \
		AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_CANDIDATE_RESERVE_SECONDS=10 \
		$SCANNER dispatch owner/repo "${TEST_ROOT}/repo"
	if [[ ! -s "$HEADLESS_LOG" ]] &&
		grep -Fq 'dispatch: owner/repo yielding, dispatched=0' "$LOGFILE" 2>/dev/null; then
		print_result "dispatch yields cleanly when stage deadline reserve already reached (GH#43295)" 0
	else
		print_result "dispatch yields cleanly when stage deadline reserve already reached (GH#43295)" 1 "log=$(tr '\n' ';' <"$LOGFILE" 2>/dev/null || printf '')"
	fi

	# Mid-loop deadline yield after PR #1 dispatches: persists incremental cursor=1 and skips PR #2/#3.
	: >"$LOGFILE"
	: >"$HEADLESS_LOG"
	mv "${TEST_ROOT}/bin/git" "${TEST_ROOT}/bin/git-original"
	cat >"${TEST_ROOT}/bin/git" <<'GIT_DEADLINE_WRAP'
#!/usr/bin/env bash
if [[ "$*" == *" fetch --no-tags --quiet origin "* && ! -f "${TEST_ROOT}/deadline-waited" && -n "${PULSE_STAGE_DEADLINE_EPOCH:-}" ]]; then
	: >"${TEST_ROOT}/deadline-waited"
	while [[ "$(date +%s)" -lt "${PULSE_STAGE_DEADLINE_EPOCH}" ]]; do
		sleep 0.1
	done
fi
exec "${TEST_ROOT}/bin/git-original" "$@"
GIT_DEADLINE_WRAP
	chmod +x "${TEST_ROOT}/bin/git"
	export TEST_ROOT
	now_epoch="$(date +%s)"
	PULSE_STAGE_DEADLINE_EPOCH=$((now_epoch + 3)) \
		AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_CANDIDATE_RESERVE_SECONDS=0 \
		$SCANNER dispatch owner/repo "${TEST_ROOT}/repo"
	local cursor_value=""
	cursor_value="$(grep '^pr_number=' "$cursor_file" 2>/dev/null || true)"
	if [[ -f "${state_dir}/owner-repo-1.state" && ! -f "${state_dir}/owner-repo-2.state" && ! -f "${state_dir}/owner-repo-3.state" ]] &&
		[[ "$cursor_value" == "pr_number=1" ]] &&
		grep -Fq 'yielding before PR #2 (stage deadline reserve)' "$LOGFILE" 2>/dev/null &&
		grep -Fq 'dispatch: owner/repo yielding, dispatched=1' "$LOGFILE" 2>/dev/null; then
		print_result "dispatch yields mid-repo at stage deadline and persists incremental cursor (GH#43295)" 0
	else
		print_result "dispatch yields mid-repo at stage deadline and persists incremental cursor (GH#43295)" 1 "cursor=${cursor_value}, pr1=$([[ -f "${state_dir}/owner-repo-1.state" ]] && printf yes || printf no), pr2=$([[ -f "${state_dir}/owner-repo-2.state" ]] && printf yes || printf no), log=$(tr '\n' ';' <"$LOGFILE" 2>/dev/null || printf '')"
	fi
	teardown_test_env
	return 0
}

test_dispatch_reports_graphql_budget_exhaustion_when_scan_blind() {
	setup_test_env
	export STUB_THREADS_MODE="rate_limit"
	export STUB_GRAPHQL_REMAINING="0"
	$SCANNER dispatch owner/repo "${TEST_ROOT}/repo"
	if grep -q 'dispatch: owner/repo skipped — GraphQL budget exhausted (1 PRs uncheckable)' "$LOGFILE" 2>/dev/null; then
		print_result "dispatch reports GraphQL exhaustion instead of no active PRs" 0
	else
		print_result "dispatch reports GraphQL exhaustion instead of no active PRs" 1 "log=$(tr '\n' ';' <"$LOGFILE" 2>/dev/null || printf '')"
	fi
	teardown_test_env
	return 0
}

test_dispatch_reports_fetch_errors_when_scan_blind() {
	setup_test_env
	export STUB_THREADS_MODE="error"
	export STUB_GRAPHQL_REMAINING="100"
	$SCANNER dispatch owner/repo "${TEST_ROOT}/repo"
	if grep -q 'dispatch: owner/repo skipped — 1 PRs had fetch errors' "$LOGFILE" 2>/dev/null; then
		print_result "dispatch reports fetch errors instead of no active PRs" 0
	else
		print_result "dispatch reports fetch errors instead of no active PRs" 1 "log=$(tr '\n' ';' <"$LOGFILE" 2>/dev/null || printf '')"
	fi
	teardown_test_env
	return 0
}

test_dispatch_rotates_candidates_with_repo_cursor() {
	setup_test_env
	export PR_REVIEW_THREAD_RESPONSE_MAX_PER_REPO=2
	export STUB_PR_LIST=$'1\tOne\tfalse\torigin:worker\tfeature/one\t'"${TEST_HEAD_OID_1}"$'\tworker-bot\n2\tTwo\tfalse\torigin:worker\tfeature/two\t'"${TEST_HEAD_OID_1}"$'\tworker-bot\n3\tThree\tfalse\torigin:worker\tfeature/three\t'"${TEST_HEAD_OID_1}"$'\tworker-bot\n4\tFour\tfalse\torigin:worker\tfeature/four\t'"${TEST_HEAD_OID_1}"$'\tworker-bot\n5\tFive\tfalse\torigin:worker\tfeature/five\t'"${TEST_HEAD_OID_1}"$'\tworker-bot'
	local state_dir="$AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR"
	local cursor_file="${state_dir}/owner-repo-cursor.state"

	$SCANNER dispatch owner/repo "${TEST_ROOT}/repo"
	local first_window=""
	first_window="$(for pr_number in 1 2 3 4 5; do if [[ -f "${state_dir}/owner-repo-${pr_number}.state" ]]; then printf '%s' "$pr_number"; fi; done)"
	rm -f "${state_dir}"/owner-repo-[0-9]*.state

	$SCANNER dispatch owner/repo "${TEST_ROOT}/repo"
	local second_window=""
	second_window="$(for pr_number in 1 2 3 4 5; do if [[ -f "${state_dir}/owner-repo-${pr_number}.state" ]]; then printf '%s' "$pr_number"; fi; done)"
	rm -f "${state_dir}"/owner-repo-[0-9]*.state

	$SCANNER dispatch owner/repo "${TEST_ROOT}/repo"
	local third_window=""
	third_window="$(for pr_number in 1 2 3 4 5; do if [[ -f "${state_dir}/owner-repo-${pr_number}.state" ]]; then printf '%s' "$pr_number"; fi; done)"
	local cursor_value=""
	cursor_value="$(grep '^pr_number=' "$cursor_file" 2>/dev/null || true)"

	if [[ "$first_window" == "12" && "$second_window" == "34" && "$third_window" == "15" && "$cursor_value" == "pr_number=1" ]]; then
		print_result "dispatch rotates candidate windows with repo cursor" 0
	else
		print_result "dispatch rotates candidate windows with repo cursor" 1 "first=${first_window}, second=${second_window}, third=${third_window}, cursor=${cursor_value}, log=$(tr '\n' ';' <"$LOGFILE" 2>/dev/null || printf '')"
	fi
	teardown_test_env
	return 0
}

test_dispatch_stale_cursor_falls_back_to_original_order() {
	setup_test_env
	export PR_REVIEW_THREAD_RESPONSE_MAX_PER_REPO=2
	export STUB_PR_LIST=$'1\tOne\tfalse\torigin:worker\tfeature/one\t'"${TEST_HEAD_OID_1}"$'\tworker-bot\n2\tTwo\tfalse\torigin:worker\tfeature/two\t'"${TEST_HEAD_OID_1}"$'\tworker-bot\n3\tThree\tfalse\torigin:worker\tfeature/three\t'"${TEST_HEAD_OID_1}"$'\tworker-bot'
	local state_dir="$AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR"
	local cursor_file="${state_dir}/owner-repo-cursor.state"
	printf 'pr_number=999\n' >"$cursor_file"

	$SCANNER dispatch owner/repo "${TEST_ROOT}/repo"
	local dispatched_window=""
	dispatched_window="$(for pr_number in 1 2 3; do if [[ -f "${state_dir}/owner-repo-${pr_number}.state" ]]; then printf '%s' "$pr_number"; fi; done)"
	local cursor_value=""
	cursor_value="$(grep '^pr_number=' "$cursor_file" 2>/dev/null || true)"

	if [[ "$dispatched_window" == "12" && "$cursor_value" == "pr_number=2" ]]; then
		print_result "dispatch stale cursor falls back to original order" 0
	else
		print_result "dispatch stale cursor falls back to original order" 1 "window=${dispatched_window}, cursor=${cursor_value}"
	fi
	teardown_test_env
	return 0
}

test_reply_and_resolve_use_graphql_mutations() {
	setup_test_env
	local body_file="${TEST_ROOT}/reply.md"
	printf '<!-- aidevops:review-thread-response:THREAD1 -->\n@reviewer fixed at file.sh:1; verified with test.sh\n' >"$body_file"
	$SCANNER reply owner/repo THREAD1 "$body_file" 'aidevops:review-thread-response:THREAD1'
	$SCANNER resolve owner/repo THREAD1
	if grep -q '^reply$' "$GRAPHQL_MUTATIONS_LOG" 2>/dev/null && grep -q '^resolve$' "$GRAPHQL_MUTATIONS_LOG" 2>/dev/null; then
		print_result "reply and resolve use GraphQL mutations" 0
	else
		print_result "reply and resolve use GraphQL mutations" 1 "mutations=$(tr '\n' ',' <"$GRAPHQL_MUTATIONS_LOG" 2>/dev/null || printf '')"
	fi
	teardown_test_env
	return 0
}

test_reply_rejects_impossible_mutation_responses() {
	setup_test_env
	local body_file="${TEST_ROOT}/reply.md"
	local missing_id_rc=0 partial_error_rc=0
	printf '<!-- aidevops:review-thread-response:THREAD1 -->\n@reviewer fixed at file.sh:1; verified with test.sh\n' >"$body_file"
	STUB_REPLY_RESPONSE_MODE="missing-id" $SCANNER reply owner/repo THREAD1 "$body_file" || missing_id_rc=$?
	STUB_REPLY_RESPONSE_MODE="partial-error" $SCANNER reply owner/repo THREAD1 "$body_file" || partial_error_rc=$?
	if [[ "$missing_id_rc" -ne 0 && "$partial_error_rc" -ne 0 ]]; then
		print_result "reply rejects impossible mutation response shapes" 0
	else
		print_result "reply rejects impossible mutation response shapes" 1 "missing_id_rc=${missing_id_rc}, partial_error_rc=${partial_error_rc}"
	fi
	teardown_test_env
	return 0
}

test_resolve_rejects_impossible_mutation_responses() {
	setup_test_env
	local wrong_thread_rc=0 partial_error_rc=0
	STUB_RESOLVE_RESPONSE_MODE="wrong-thread" $SCANNER resolve owner/repo THREAD1 || wrong_thread_rc=$?
	STUB_RESOLVE_RESPONSE_MODE="partial-error" $SCANNER resolve owner/repo THREAD1 || partial_error_rc=$?
	if [[ "$wrong_thread_rc" -ne 0 && "$partial_error_rc" -ne 0 ]]; then
		print_result "resolve rejects impossible mutation response shapes" 0
	else
		print_result "resolve rejects impossible mutation response shapes" 1 "wrong_thread_rc=${wrong_thread_rc}, partial_error_rc=${partial_error_rc}"
	fi
	teardown_test_env
	return 0
}

test_reply_auto_prepends_thread_author() {
	setup_test_env
	local body_file="${TEST_ROOT}/reply.md"
	local captured=""
	printf '<!-- aidevops:review-thread-response:THREAD1 -->\nfixed at file.sh:1; verified with test.sh\n' >"$body_file"
	$SCANNER reply owner/repo THREAD1 "$body_file" 'aidevops:review-thread-response:THREAD1'
	captured=$(<"$GRAPHQL_BODY_CAPTURE")
	if [[ "$captured" == @reviewer\ * ]]; then
		print_result "reply prepends review thread author mention" 0
	else
		print_result "reply prepends review thread author mention" 1 "body=${captured}"
	fi
	teardown_test_env
	return 0
}

test_reply_sends_author_mention_body_as_raw_field() {
	setup_test_env
	local body_file="${TEST_ROOT}/reply.md"
	local captured="" flag=""
	printf '<!-- aidevops:review-thread-response:THREAD1 -->\nfixed at file.sh:1; verified with test.sh\n' >"$body_file"
	$SCANNER reply owner/repo THREAD1 "$body_file" 'aidevops:review-thread-response:THREAD1'
	captured=$(<"$GRAPHQL_BODY_CAPTURE")
	flag=$(<"$GRAPHQL_BODY_FLAG_CAPTURE")
	if [[ "$flag" == "-f" && "$captured" == @reviewer\ * ]]; then
		print_result "reply sends author-mention body as raw GraphQL field" 0
	else
		print_result "reply sends author-mention body as raw GraphQL field" 1 "flag=${flag}, body=${captured}"
	fi
	teardown_test_env
	return 0
}

test_reply_does_not_double_prepend_thread_author() {
	setup_test_env
	local body_file="${TEST_ROOT}/reply.md"
	local mention_count=""
	printf '<!-- aidevops:review-thread-response:THREAD1 -->\n@reviewer fixed at file.sh:1; verified with test.sh\n' >"$body_file"
	$SCANNER reply owner/repo THREAD1 "$body_file" 'aidevops:review-thread-response:THREAD1'
	mention_count=$(grep -o '@reviewer' "$GRAPHQL_BODY_CAPTURE" 2>/dev/null | wc -l | tr -d '[:space:]')
	if [[ "$mention_count" == "1" ]]; then
		print_result "reply does not double-prepend thread author mention" 0
	else
		print_result "reply does not double-prepend thread author mention" 1 "count=${mention_count}"
	fi
	teardown_test_env
	return 0
}

test_reply_falls_back_when_thread_author_missing() {
	setup_test_env
	export STUB_THREAD_AUTHOR_MODE="missing"
	local body_file="${TEST_ROOT}/reply.md"
	local captured=""
	printf '<!-- aidevops:review-thread-response:THREAD1 -->\nfixed at file.sh:1; verified with test.sh\n' >"$body_file"
	$SCANNER reply owner/repo THREAD1 "$body_file" 'aidevops:review-thread-response:THREAD1'
	captured=$(<"$GRAPHQL_BODY_CAPTURE")
	if [[ "$captured" == '<!-- aidevops:review-thread-response:THREAD1 -->'* ]]; then
		print_result "reply falls back when thread author is missing" 0
	else
		print_result "reply falls back when thread author is missing" 1 "body=${captured}"
	fi
	teardown_test_env
	return 0
}

test_reply_skips_duplicate_marker() {
	setup_test_env
	export STUB_THREADS_MODE="marker"
	cat >"${TEST_ROOT}/bin/gh" <<'GH_STUB_MARKER'
#!/usr/bin/env bash
if [[ "$1" == "api" && "${2:-}" == "rate_limit" ]]; then
	printf '100\n'
	exit 0
fi
if [[ "$1" == "api" && "${2:-}" == "graphql" ]]; then
	[[ "${AIDEVOPS_GH_GRAPHQL_COST_FROM_RESPONSE:-}" == "1" && "$*" == *"rateLimit"* ]] || exit 1
	if [[ "$*" == *"comments(first: 100)"* ]]; then
		printf '{"data":{"node":{"comments":{"nodes":[{"body":"<!-- aidevops:review-thread-response:THREAD1 --> already"}],"pageInfo":{"hasNextPage":false}}},"rateLimit":{"cost":1}}}\n'
		exit 0
	fi
	if [[ "$*" == *"addPullRequestReviewThreadReply"* ]]; then
		printf 'reply\n' >>"${GRAPHQL_MUTATIONS_LOG:-/dev/null}"
		printf '{"data":{"addPullRequestReviewThreadReply":{"comment":{"id":"COMMENT1"}},"rateLimit":{"cost":1}}}\n'
		exit 0
	fi
fi
printf '{}\n'
exit 0
GH_STUB_MARKER
	chmod +x "${TEST_ROOT}/bin/gh"
	local body_file="${TEST_ROOT}/reply.md"
	printf '<!-- aidevops:review-thread-response:THREAD1 -->\n@reviewer duplicate\n' >"$body_file"
	$SCANNER reply owner/repo THREAD1 "$body_file" 'aidevops:review-thread-response:THREAD1'
	if [[ ! -s "$GRAPHQL_MUTATIONS_LOG" ]]; then
		print_result "reply skips duplicate idempotency marker" 0
	else
		print_result "reply skips duplicate idempotency marker" 1 "unexpected mutation"
	fi
	teardown_test_env
	return 0
}
