#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Headless Runtime Result Classification Helpers
# =============================================================================
# Focused phases used by headless-runtime-helper.sh::_handle_run_result. The
# original function remains a small orchestrator so its scanner identity is
# preserved while classifications stay independently testable.
#
# Usage: source "${SCRIPT_DIR}/headless-runtime-result.sh"
# Part of aidevops framework: https://aidevops.sh

# Result phases intentionally share the orchestrator's locals.
# shellcheck disable=SC2154

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_HEADLESS_RUNTIME_RESULT_LOADED:-}" ]] && return 0
_HEADLESS_RUNTIME_RESULT_LOADED=1

_RUN_RESULT_ROLE_WORKER="worker"
_RUN_RESULT_ROLE_PULSE="pulse"
_RUN_RESULT_ROLE_MODEL_REPLAY="${HEADLESS_ROLE_MODEL_REPLAY:-model-replay}"
_RUN_RESULT_RATE_LIMIT="rate_limit"
_RUN_RESULT_BLOCKED="blocked"
_RUN_RESULT_MODEL_BLOCKED_SIGNAL="model_blocked_signal"
_RUN_RESULT_POST_PR_HANDOFF="post_pr_handoff"
_RUN_RESULT_PREMATURE_EXIT="premature_exit"
_RUN_RESULT_MERGED_PARTIAL="merged_partial"

if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_result_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_result_lib_path" == "${BASH_SOURCE[0]}" ]] && _result_lib_path="."
	SCRIPT_DIR="$(cd "$_result_lib_path" && pwd)"
	unset _result_lib_path
fi

if [[ -f "${SCRIPT_DIR}/external-outcome-classifier.sh" ]]; then
	# shellcheck source=external-outcome-classifier.sh
	source "${SCRIPT_DIR}/external-outcome-classifier.sh"
fi

_initialize_run_result() {
	if [[ ! "${exit_code:-}" =~ ^[0-9]+$ ]]; then
		exit_code=1
	fi
	# GH#38481: the attempt's exit code is a caller local; keep it with the
	# per-attempt runtime classification for the runner-health recorder.
	_run_exit_code="$exit_code"
	discovered_session=$(extract_session_id_from_output "$output_file")
	activity_detected=$(output_has_activity "$output_file")
	_run_activity_detected="$activity_detected"
	_run_result_label="failed"
	_run_provider_error_type=""
	_run_provider_status=""
	_run_runtime_error_type=""
	_run_classification_source=""
	_run_classification_pattern=""
	_HRW_PR_LESS_VERIFIED_CONTEXT=""
	_HRW_OWN_MERGED_VERIFIED_CONTEXT=""
	_HRW_OWN_MERGED_RUNTIME_SESSION=""
	return 0
}

_run_result_has_permission_event() {
	if [[ "$role" == "$_RUN_RESULT_ROLE_WORKER" && -n "${_run_permission_request_file:-}" &&
		-f "${_run_permission_request_file}" ]]; then
		return 0
	fi
	return 1
}

_handle_run_result_permission_event() {
	if [[ -n "$discovered_session" ]]; then
		_store_headless_session_if_allowed "$provider" "$session_key" "$discovered_session" "$selected_model" "$role"
	fi
	local completion_evidence=""
	if completion_evidence=$(_hrw_post_merge_permission_completion_evidence \
		"$session_key" "$discovered_session" "$work_dir"); then
		local completed_pr="" cleanup_receipt="" cleanup_state="" executor_state="" cleanup_owner_session=""
		IFS=$'\t' read -r completed_pr cleanup_receipt cleanup_state executor_state cleanup_owner_session <<<"$completion_evidence"
		_run_result_label="$_HRW_STATUS_POST_MERGE_CLEANUP"
		_run_failure_reason=""
		_run_classification_source="merged_pr_cleanup_receipt"
		_run_classification_pattern="permission.asked_after_merged_objective"
		print_info "[lifecycle] post_merge_permission_reconciled session=${session_key} pr=${completed_pr} implementation=completed cleanup=${cleanup_state} executor=${executor_state} cleanup_authority=guarded-supervisor owner_session=${cleanup_owner_session} receipt=${cleanup_receipt} verify='full-loop-helper.sh status --json'"
		return 0
	fi
	_run_result_label="permission_required"
	_run_failure_reason="$_run_result_label"
	_run_classification_source="opencode_permission_event"
	_run_classification_pattern="permission.asked"
	print_warning "$selected_model requested a capability outside the worker permission boundary — pausing for maintainer approval"
	return 84
}

_handle_run_result_no_activity() {
	_run_result_label="no_activity"
	if [[ "$suppress_persistent_output" -eq 1 ]]; then
		rm -f "$output_file" 2>/dev/null || true
		print_warning "$selected_model returned exit 0 without any model activity (ephemeral output discarded)"
	else
		_preserve_no_activity_output "$output_file" "$session_key" "$selected_model"
		print_warning "$selected_model returned exit 0 without any model activity (no backoff recorded — forensic copy preserved via t2119)"
	fi
	return 75
}

_run_result_requires_task_complete() {
	if _headless_private_workload_enabled || [[ "$role" == "$_RUN_RESULT_ROLE_MODEL_REPLAY" ]]; then
		return 0
	fi
	return 1
}

_run_result_is_issue_worker() {
	[[ "$role" == "$_RUN_RESULT_ROLE_WORKER" ]] || return 1
	[[ "$session_key" == issue-* ]] && return 0
	if [[ "$session_key" =~ ^manual-cli-([1-9][0-9]*)-[0-9]+$ ]]; then
		[[ "${WORKER_ISSUE_NUMBER:-}" == "${BASH_REMATCH[1]}" ]]
		return $?
	fi
	return 1
}

_run_result_fetch_live_issue() {
	local repo_slug="$1" issue_number="$2"
	gh api "repos/${repo_slug}/issues/${issue_number}" 2>/dev/null
	return $?
}

# GH#41499, GH#43496: true when a live issue is open, unblocked, carries the
# partial-delivery/v1 contract, and (when runner is passed) is solely assigned
# to that runner.
_run_result_issue_is_open_partial() {
	local live_issue="$1" runner="${2:-}"
	jq -e --arg runner "$runner" '.state == "open" and .pull_request == null
		and ((.body // "") | contains("partial-delivery/v1"))
		and ([.labels[]?.name] | index("status:blocked") == null)
		and ($runner == "" or ([.assignees[]?.login] == [$runner]))
	' <<<"$live_issue" >/dev/null 2>&1
	return $?
}

# GH#41499, GH#43496: verify that an exact-head commit belongs to a merged
# same-repository PR referencing this issue with a non-closing For/Ref keyword.
_run_result_head_has_merged_partial_pr() {
	local repo_slug="$1" issue_number="$2" head="$3" pr_number="${4:-}" prs=""
	[[ "$repo_slug" == */* && "$issue_number" =~ ^[1-9][0-9]*$ && "$head" =~ ^[0-9a-f]{40}$ ]] || return 1
	if [[ -n "$pr_number" && ! "$pr_number" =~ ^[1-9][0-9]*$ ]]; then
		return 1
	fi
	# A partial For/Ref PR intentionally has no closing linkage. Verify the
	# same-repository head and issue reference, not the completion-only verifier.
	prs=$(gh api --paginate --slurp "repos/${repo_slug}/commits/${head}/pulls?per_page=100" 2>/dev/null) || return 1
	jq -e --arg repo "$repo_slug" --arg head "$head" --arg issue "$issue_number" --arg pr "$pr_number" '
		flatten | any(.merged_at != null and .head.sha == $head
			and ($pr == "" or (.number != null and (.number | tostring) == $pr))
			and .head.repo.full_name == $repo and .base.repo.full_name == $repo
			and ((.body // "") | test("(?i)\\b(for|refs?)[[:space:]:]+#" + $issue + "(?![[:alnum:]_])")))
	' <<<"$prs" >/dev/null 2>&1
	return $?
}

# GH#41499: clean, already-delivered partial generations need more work, not
# an unknown fleet-wide hold. No prose inference may override an explicit reason.
_run_result_recover_delivered_partial() {
	local blocker_reason="$1"
	[[ "$blocker_reason" == unknown && "${AIDEVOPS_TERMINAL_BLOCKER_EXPLICIT_REASON:-}" == false ]] || return 1
	[[ -z "${AIDEVOPS_PR_REPAIR_NUMBER:-}" ]] || return 1
	local issue_number="${WORKER_ISSUE_NUMBER:-${session_key#issue-}}" repo_slug="${DISPATCH_REPO_SLUG:-}"
	local live_issue="" dirty="" head=""
	[[ "$issue_number" =~ ^[1-9][0-9]*$ && "$repo_slug" == */* ]] || return 1
	live_issue=$(_run_result_fetch_live_issue "$repo_slug" "$issue_number") || return 1
	_run_result_issue_is_open_partial "$live_issue" || return 1
	dirty=$(git -C "$work_dir" status --porcelain --untracked-files=all 2>/dev/null) || return 1
	[[ -z "$dirty" ]] || return 1
	head=$(git -C "$work_dir" rev-parse HEAD 2>/dev/null) || return 1
	_run_result_head_has_merged_partial_pr "$repo_slug" "$issue_number" "$head" || return 1
	unset AIDEVOPS_TERMINAL_BLOCKER_FINGERPRINT AIDEVOPS_TERMINAL_BLOCKER_EXPLICIT_REASON
	_run_result_label="$_RUN_RESULT_PREMATURE_EXIT"
	_run_failure_reason=""
	_run_classification_source="verified_delivered_partial"
	_run_classification_pattern="merged_partial_no_delivery"
	rm -f "$output_file"
	print_warning "$selected_model stopped on an already merged partial head — continuing unfinished ledger work, not recording an unknown hold"
	return 0
}

# GH#34681: never infer handoff from PR existence alone, or override an
# explicit (even unsupported) blocker reason. Use the exact-head verifier.
_run_result_reconcile_unknown_blocker() {
	local blocker_reason="$1"
	[[ "$blocker_reason" == unknown && "${AIDEVOPS_TERMINAL_BLOCKER_EXPLICIT_REASON:-}" == false ]] || return 1
	declare -F _worker_post_pr_handoff_confirmed >/dev/null 2>&1 || return 1
	_worker_post_pr_handoff_confirmed "$session_key" "$work_dir" || return 1
	# The checkpoint verifier establishes delivery, not CI health or local edits.
	# Fail closed on unreadable checks; pending checks are a monitoring handoff.
	local dirty="" branch="" head="" handoff="" checks_rc=0
	dirty=$(git -C "$work_dir" status --porcelain 2>/dev/null) || return 1
	[[ -z "$dirty" ]] || return 1
	branch=$(git -C "$work_dir" branch --show-current 2>/dev/null) || return 1
	head=$(git -C "$work_dir" rev-parse HEAD 2>/dev/null) || return 1
	handoff=$(_pr_handoff_state_for_branch_or_issue "$branch" "${session_key#issue-}" \
		"${DISPATCH_REPO_SLUG:-}" head-only "$head" 1) || return 1
	[[ "$handoff" =~ ^ready\|[1-9][0-9]*$ ]] || return 1
	declare -F gh_pr_checks_observed_json >/dev/null 2>&1 || return 1
	gh_pr_checks_observed_json "${DISPATCH_REPO_SLUG:-}" "${handoff#*|}" all "$head" >/dev/null 2>&1 || checks_rc=$?
	[[ "$checks_rc" -eq 0 || "$checks_rc" -eq 8 ]] || return 1
	_run_result_label="$_RUN_RESULT_POST_PR_HANDOFF"
	_run_failure_reason=""
	_run_classification_source="verified_pr_handoff"
	_run_classification_pattern="unknown_blocker_ready_pr"
	rm -f "$output_file"
	return 0
}

# GH#38303: true when the live issue is in the runner's own handed-off state,
# which `dispatch-claim-helper.sh verify-worker-ownership` refuses.
_run_result_issue_handed_off_by_runner() {
	local repo_slug="$1" issue_number="$2" runner="$3" live_issue="${4:-}"
	if [[ -z "$live_issue" ]]; then
		live_issue=$(_run_result_fetch_live_issue "$repo_slug" "$issue_number") || return 1
	fi
	jq -e --arg runner "$runner" '.pull_request == null
		and ([.assignees[]?.login] == [$runner])
		and (.state == "closed" or ([.labels[]?.name] | index("status:in-review") != null))
	' <<<"$live_issue" >/dev/null 2>&1
	return $?
}

# GH#43496: true when an open partial-delivery/v1 issue is solely owned by this
# runner, not blocked, and HEAD is the exact commit of a merged same-repo PR
# referencing this issue with a non-closing For/Ref keyword.
_run_result_issue_merged_partial_by_runner() {
	local repo_slug="$1" issue_number="$2" runner="$3" head="$4" pr_number="$5" live_issue="${6:-}"
	[[ "$pr_number" =~ ^[1-9][0-9]*$ ]] || return 1
	if [[ -z "$live_issue" ]]; then
		live_issue=$(_run_result_fetch_live_issue "$repo_slug" "$issue_number") || return 1
	fi
	_run_result_issue_is_open_partial "$live_issue" "$runner" || return 1
	_run_result_head_has_merged_partial_pr "$repo_slug" "$issue_number" "$head" "$pr_number"
	return $?
}

# GH#38303: a no-signal exit after the worker's own exact-head non-draft PR
# cannot continue: that handoff left the issue in a state the runtime ownership
# fence refuses. Route it through the post-PR handoff gate, which owns exact-head
# verification and summary/linkage preservation. Draft PRs, repair/checkpoint
# contracts, dirty worktrees, merged PRs lacking evidence and unreadable state
# keep the premature_exit continuation path. GH#38329: cleanliness uses the
# shared task-worktree status, so the post-merge cleanup-deferred marker that
# `full-loop-helper.sh merge` writes does not hide a merged own-PR handoff.
# GH#43496: open partial-delivery/v1 issues whose exact-head For/Ref PR merged
# intentionally stay open without status:in-review; verify them fail-closed and
# route to post_pr_handoff so worker_merged_partial releases without premature_exit.
_run_result_reconcile_signal_less_handoff() {
	[[ -z "${AIDEVOPS_PR_REPAIR_NUMBER:-}" ]] || return 1
	declare -F _pr_handoff_state_for_branch_or_issue >/dev/null 2>&1 || return 1
	declare -F _hrw_task_worktree_status >/dev/null 2>&1 || return 1
	local issue_number="${WORKER_ISSUE_NUMBER:-${session_key#issue-}}" repo_slug="${DISPATCH_REPO_SLUG:-}"
	local runner="${WORKER_GITHUB_LOGIN:-${AIDEVOPS_WORKER_GITHUB_LOGIN:-}}"
	[[ "$issue_number" =~ ^[1-9][0-9]*$ && -n "$repo_slug" && -n "$runner" && -d "${work_dir:-}" ]] || return 1
	local dirty="" branch="" head="" handoff="" handoff_state="" pr_number="" live_issue=""
	dirty=$(_hrw_task_worktree_status "$work_dir") || return 1
	[[ -z "$dirty" ]] || return 1
	branch=$(git -C "$work_dir" branch --show-current 2>/dev/null) || return 1
	head=$(git -C "$work_dir" rev-parse HEAD 2>/dev/null) || return 1
	[[ -n "$branch" && -n "$head" ]] || return 1
	handoff=$(_pr_handoff_state_for_branch_or_issue "$branch" "$issue_number" \
		"$repo_slug" head-only "$head" 1) || return 1
	handoff_state="${handoff%%|*}"
	pr_number="${handoff#*|}"
	case "$handoff_state" in
	ready | ready_missing_summary | ready_missing_linkage | merged | merged_missing_linkage) ;;
	*) return 1 ;;
	esac
	live_issue=$(_run_result_fetch_live_issue "$repo_slug" "$issue_number") || return 1
	local classification_pattern="$handoff_state"
	case "$handoff_state" in
	ready | ready_missing_summary | ready_missing_linkage)
		_run_result_issue_handed_off_by_runner "$repo_slug" "$issue_number" "$runner" "$live_issue" || return 1
		;;
	merged)
		if ! _run_result_issue_handed_off_by_runner "$repo_slug" "$issue_number" "$runner" "$live_issue"; then
			_run_result_issue_merged_partial_by_runner "$repo_slug" "$issue_number" "$runner" "$head" "$pr_number" "$live_issue" || return 1
			classification_pattern="$_RUN_RESULT_MERGED_PARTIAL"
		fi
		;;
	merged_missing_linkage)
		_run_result_issue_merged_partial_by_runner "$repo_slug" "$issue_number" "$runner" "$head" "$pr_number" "$live_issue" || return 1
		classification_pattern="$_RUN_RESULT_MERGED_PARTIAL"
		;;
	esac
	_run_result_label="$_RUN_RESULT_POST_PR_HANDOFF"
	_run_failure_reason=""
	_run_classification_source="worker_pr_handoff_without_signal"
	_run_classification_pattern="$classification_pattern"
	if [[ "$classification_pattern" == "$_RUN_RESULT_MERGED_PARTIAL" ]]; then
		print_info "[lifecycle] signal-less exit after own merged partial PR session=${session_key} pr=#${pr_number} state=${handoff_state} — routing through post-PR handoff gate"
	else
		print_info "[lifecycle] signal-less exit after own PR handoff session=${session_key} pr=#${pr_number} state=${handoff_state} — routing through post-PR handoff gate (continuation would be ownership-fenced)"
	fi
	rm -f "$output_file"
	return 0
}

# Legacy prose checkpoints may accompany a merged non-closing PR. Live blocked
# state takes precedence over PR reconciliation; finish owns the release write.
_run_result_capture_live_blocker() {
	local issue_number="${WORKER_ISSUE_NUMBER:-${session_key#issue-}}" live_issue=""
	[[ "$issue_number" =~ ^[0-9]+$ && -n "${DISPATCH_REPO_SLUG:-}" ]] || return 1
	live_issue=$(gh api "repos/${DISPATCH_REPO_SLUG}/issues/${issue_number}" 2>/dev/null) || return 1
	jq -e '.state == "open" and .pull_request == null
		and ([.labels[]?.name] | index("status:blocked") != null)
		and ([.labels[]?.name | select(. == "status:in-review" or . == "status:in-progress" or . == "status:queued" or . == "status:claimed")] | length == 0)
	' <<<"$live_issue" >/dev/null 2>&1 || return 1
	if declare -F terminal_blocker_capture_output >/dev/null 2>&1; then
		terminal_blocker_capture_output "$output_file" true || true
	fi
	return 0
}

# GH#36457: infrastructure refusals are runner-local, not a task hold. Never
# replace an explicit policy/permission/secret dossier with this inference.
_run_result_classify_lifecycle_refusal() {
	[[ "${AIDEVOPS_TERMINAL_BLOCKER_EXPLICIT_REASON:-}" == false &&
		-z "${AIDEVOPS_TERMINAL_BLOCKER_MISSING_SECRETS:-}" &&
		"$(_terminal_blocker_reason "${AIDEVOPS_TERMINAL_BLOCKER_FINGERPRINT:-}")" == unknown ]] || return 1
	_hrff_lifecycle_refusal_only "$discovered_session" || return 1
	AIDEVOPS_TERMINAL_BLOCKER_FINGERPRINT=$(_terminal_blocker_hash 'v2:runner_capability_unmet') || return 1
	_run_classification_source="lifecycle_admission_evidence"
	_run_classification_pattern="refusals_without_completed_tools"
	return 0
}

# GH#41497: a blocked exit with no explicit reason, after this run recorded an
# active runner source cooldown for this issue, is runner-local. Never replaces
# an explicit reason such as source_access_blocked.
_run_result_classify_source_cooldown() {
	local blocker_reason="$1"
	[[ "${AIDEVOPS_TERMINAL_BLOCKER_EXPLICIT_REASON:-}" == false &&
		-z "${AIDEVOPS_TERMINAL_BLOCKER_MISSING_SECRETS:-}" &&
		(-z "$blocker_reason" || "$blocker_reason" == unknown) &&
		-n "${WORKER_REPO_SLUG:-}" && "${WORKER_ISSUE_NUMBER:-}" =~ ^[0-9]+$ ]] || return 1
	bash "${SCRIPT_DIR}/runner-source-cooldown-helper.sh" check "$WORKER_REPO_SLUG" "$WORKER_ISSUE_NUMBER" >/dev/null 2>&1 || return 1
	AIDEVOPS_TERMINAL_BLOCKER_FINGERPRINT=$(_terminal_blocker_hash 'v2:runner_capability_unmet') || return 1
	_run_classification_source="runner_source_cooldown"
	_run_classification_pattern="source_cooldown"
	return 0
}

# Objective proof complements, rather than broadens, model marker parsing.
_run_result_terminal_completion_confirmed() {
	local rc=1 probe_cache_owner=0
	_HRW_PR_LESS_REJECTION=""
	_HRW_VERIFICATION_DEFERRED=""
	if [[ "${_run_classification_source:-}" == "pr_less_completion_rejected" ]]; then
		_run_classification_source=""
		_run_classification_pattern=""
	fi
	if [[ -z "${_HRW_TERM_PROBE_CACHE_ACTIVE:-}" ]] && declare -F _hrw_terminal_probe_cache_begin >/dev/null 2>&1; then
		_hrw_terminal_probe_cache_begin
		probe_cache_owner=1
	fi
	if _hrw_own_merged_terminal_complete "$session_key" "${work_dir:-}"; then
		_run_failure_reason=""
		_run_classification_source="merged_pr_cleanup_receipt"
		_run_classification_pattern="verified_own_merged_objective"
		rc=0
	elif _hrw_continued_merged_terminal_complete "$session_key" "${work_dir:-}"; then
		_run_failure_reason=""
		_run_classification_source="merged_pr_continuation_evidence"
		_run_classification_pattern="verified_prior_merged_objective"
		rc=0
	elif _hrw_pr_less_terminal_complete "$session_key" "${work_dir:-}" \
		"$(_hrw_issue_number_for_session "$session_key")" "${DISPATCH_REPO_SLUG:-}"; then
		if [[ -n "${_HRW_SCOPED_DELIVERY_RECEIPT:-}" ]]; then
			_run_failure_reason=""
			_run_classification_source="scoped_delivery_receipt"
			_run_classification_pattern="verified_already_delivered_scope"
		elif [[ -n "${_HRW_REVIEW_TRIAGE_VERIFIED:-}" ]]; then
			_run_failure_reason=""
			_run_classification_source="review_triage_receipt"
			_run_classification_pattern="verified_no_code_review_triage"
		fi
		rc=0
	# A triage receipt cannot be replaced by a model's completion token. Keep the
	# existing implementation marker path for other outcomes and merged receipts.
	elif [[ -z "${_HRW_REVIEW_TRIAGE_CANDIDATE:-}" &&
		"${_HRW_PR_LESS_REJECTION:-}" != issue_evidence_unavailable &&
		-z "${_HRW_VERIFICATION_DEFERRED:-}" ]] && output_has_completion_signal "$output_file"; then
		rc=0
	elif [[ -n "${_HRW_PR_LESS_REJECTION:-}" ]]; then
		_run_classification_source="pr_less_completion_rejected"
		_run_classification_pattern="$_HRW_PR_LESS_REJECTION"
	fi
	[[ "$probe_cache_owner" -eq 1 ]] && _hrw_terminal_probe_cache_end
	return "$rc"
}

# GH#37926: a checkpoint-continuation session that leaves the draft head
# unchanged and records no terminal state (mark-complete/blocked/progress) did
# not succeed. Fails open (returns 1) whenever evidence is unavailable.
_run_result_continuation_exited_unchanged() {
	local repair_pr="${AIDEVOPS_PR_REPAIR_NUMBER:-}" start_head="${AIDEVOPS_PR_REPAIR_HEAD_SHA:-}"
	local repo_slug="${DISPATCH_REPO_SLUG:-}" state_dir="" state_file="" current_head=""
	[[ "$repair_pr" =~ ^[0-9]+$ && "$start_head" =~ ^[0-9a-fA-F]{40,64}$ && -n "$repo_slug" && -n "${work_dir:-}" ]] || return 1
	[[ -n "${AIDEVOPS_PR_REPAIR_LINKED_ISSUE:-}" ]] || return 1
	current_head=$(git -C "$work_dir" rev-parse HEAD 2>/dev/null) || return 1
	[[ "$current_head" == "$start_head" ]] || return 1
	state_dir="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/pr-review-thread-response}"
	state_file="${state_dir}/$(printf '%s' "$repo_slug" | tr '/:' '--')-${repair_pr}.state"
	if [[ -f "$state_file" ]] && grep -q '^completed_at=' "$state_file"; then
		return 1
	fi
	return 0
}

_run_result_flag_unchanged_continuation() {
	_run_result_label="$_RUN_RESULT_PREMATURE_EXIT"
	_run_classification_source="continuation_unchanged_head"
	_run_classification_pattern="no_terminal_state_unchanged_head"
	rm -f "$output_file"
	print_warning "$selected_model checkpoint continuation exited with unchanged head and no terminal state (premature exit — will attempt continuation)"
	return 0
}

# Issue worker exited without confirmed completion. Returns 0 for a verified
# own-PR handoff (GH#38303) or external-classifier deferral (t19517), otherwise
# 77 so the attempt loop continues it.
_run_result_classify_incomplete_issue_exit() {
	_run_result_reconcile_signal_less_handoff && return 0
	# A rate-budget deferral is not missing evidence: never resume a possibly
	# finished session or count it as premature_exit/failure. The proof stays
	# unverified until re-checked.
	local is_deferred=0
	if [[ -n "${_HRW_VERIFICATION_DEFERRED:-}" ]]; then
		is_deferred=1
	elif declare -F eoc_is_deferred_reason >/dev/null 2>&1 &&
		eoc_is_deferred_reason "${_run_failure_reason:-}"; then
		is_deferred=1
	elif declare -F eoc_classify_external_call >/dev/null 2>&1 &&
		[[ -n "${_HRW_PR_LESS_REJECTION:-}" ]]; then
		eoc_classify_external_call 1 "${_HRW_PR_LESS_REJECTION}" "" "0" >/dev/null
		if [[ "${EOC_OUTCOME_CLASS:-}" == "deferred" ]]; then
			is_deferred=1
		fi
	fi
	if [[ "$is_deferred" -eq 1 ]]; then
		_run_result_label="verification_deferred"
		_run_failure_reason="verification_deferred"
		_run_classification_source="completion_verification_deferred"
		_run_classification_pattern="github_rate_limit_deferral"
		_hrw_record_verification_deferred "$session_key" "${work_dir:-}"
		rm -f "$output_file"
		print_warning "$selected_model completion proof deferred by GitHub rate budget session=${session_key} (no continuation; marker recorded, proof remains unverified until re-checked)"
		return 0
	fi
	_log_empty_result_gaps "$output_file" "$selected_model" "$session_key"
	_run_result_label="$_RUN_RESULT_PREMATURE_EXIT"
	rm -f "$output_file"
	print_warning "$selected_model worker exited with activity but no completion signal (premature exit — will attempt continuation)"
	return 77
}

_run_result_classify_terminal_blocked() {
	_run_result_label="$_RUN_RESULT_BLOCKED"
	_run_failure_reason="$_RUN_RESULT_BLOCKED"
	_run_classification_source="$_RUN_RESULT_MODEL_BLOCKED_SIGNAL"
	_run_classification_pattern="terminal_blocked"
	if declare -F terminal_blocker_capture_output >/dev/null 2>&1; then
		# Judge the final part with the pattern that classified this exit.
		terminal_blocker_capture_output "$output_file" false "${_HEADLESS_BLOCKED_LINE_PATTERN:-}" || true
		_run_result_classify_lifecycle_refusal || true
		local blocker_reason=""
		blocker_reason=$(_terminal_blocker_reason "${AIDEVOPS_TERMINAL_BLOCKER_FINGERPRINT:-}")
		_run_result_classify_source_cooldown "$blocker_reason" &&
			blocker_reason=$(_terminal_blocker_reason "${AIDEVOPS_TERMINAL_BLOCKER_FINGERPRINT:-}")
		_run_result_recover_delivered_partial "$blocker_reason" && return 77
		_run_result_reconcile_unknown_blocker "$blocker_reason" && return 0
		case "$blocker_reason" in
		push_policy_timeout | network_policy_timeout)
			_run_failure_reason="$blocker_reason"
			_run_classification_pattern="$blocker_reason"
			;;
		esac
	fi
	rm -f "$output_file"
	print_warning "$selected_model worker reported a terminal BLOCKED state"
	return 83
}

_handle_run_result_success_output() {
	if _run_result_requires_task_complete && ! _private_output_has_task_complete "$output_file"; then
		local incomplete_label="private_incomplete"
		local workload_label="private workload"
		if [[ "$role" == "$_RUN_RESULT_ROLE_MODEL_REPLAY" ]]; then
			incomplete_label="model_replay_incomplete"
			workload_label="model replay"
		fi
		_run_result_label="$incomplete_label"
		_run_failure_reason="$_run_result_label"
		rm -f "$output_file" 2>/dev/null || true
		print_warning "$selected_model $workload_label exited without TASK_COMPLETE"
		return 77
	fi
	if [[ "$role" != "$_RUN_RESULT_ROLE_PULSE" && -n "$discovered_session" ]]; then
		_store_headless_session_if_allowed "$provider" "$session_key" "$discovered_session" "$selected_model" "$role"
	fi
	if _run_result_is_issue_worker; then
		if _run_result_capture_live_blocker; then
			_run_result_label="$_RUN_RESULT_BLOCKED"
			_run_failure_reason="$_RUN_RESULT_BLOCKED"
			_run_classification_source="live_issue_blocked_backstop"
			_run_result_classify_source_cooldown "$(_terminal_blocker_reason "${AIDEVOPS_TERMINAL_BLOCKER_FINGERPRINT:-}")" || true
			_run_result_classify_lifecycle_refusal || true
			rm -f "$output_file"
			return 83
		fi
		if output_has_post_pr_handoff_signal "$output_file"; then
			_run_result_label="$_RUN_RESULT_POST_PR_HANDOFF"
			rm -f "$output_file"
			return 0
		fi
		if output_has_blocked_signal "$output_file"; then
			# shellcheck source=integration-recovery-helper.sh
			source "${SCRIPT_DIR}/integration-recovery-helper.sh"
			if integration_recovery_capture "$output_file" "$work_dir" 2>/dev/null; then
				if [[ "$(jq -r '.action' <<<"$_IR_CAPTURE_RESULT")" == "continue" ]]; then
					_run_result_label="integration_recovery"
					_run_failure_reason="adjacent_integration"
					rm -f "$output_file"
					return 88
				fi
				print_info "Integration recovery is durably owned by Pulse; existing checkpoint and safety gates remain in force"
			fi
		fi
		if output_has_missing_context_blocked_signal "$output_file"; then
			_run_result_label="brief_recovery"
			_run_failure_reason="missing_implementation_context"
			_run_classification_source="$_RUN_RESULT_MODEL_BLOCKED_SIGNAL"
			_run_classification_pattern="missing_implementation_context"
			rm -f "$output_file"
			print_warning "$selected_model worker reported missing implementation context — attempting one brief-recovery continuation"
			return 82
		fi
		if output_has_capability_blocked_signal "$output_file"; then
			_run_result_label="$_RUN_RESULT_BLOCKED"
			_run_failure_reason="capability_limit"
			_run_classification_source="$_RUN_RESULT_MODEL_BLOCKED_SIGNAL"
			_run_classification_pattern="capability_limit"
			rm -f "$output_file"
			print_warning "$selected_model worker reported a structured capability limit — evaluating bounded capability escalation"
			return 83
		fi
		if output_has_blocked_signal "$output_file"; then
			_run_result_classify_terminal_blocked
			return $?
		fi
		if ! _run_result_terminal_completion_confirmed; then
			_run_result_classify_incomplete_issue_exit
			return $?
		fi
	fi
	if ! _run_result_is_issue_worker && _run_result_continuation_exited_unchanged; then
		_run_result_flag_unchanged_continuation
		return 77
	fi
	_run_result_label="success"
	rm -f "$output_file"
	return 0
}

_run_result_is_provider_account_failure() {
	case "${1:-}" in
	auth_error | access_denied | quota_exceeded | rate_limit | model_unavailable)
		return 0
		;;
	esac
	return 1
}

# Classify exit 124. Sets failure_reason and optional _run_result_handled_exit.
_classify_watchdog_run_result() {
	classify_failure_reason "$output_file" >/dev/null
	failure_reason="$_failure_reason"
	if _run_result_is_provider_account_failure "$failure_reason"; then
		print_warning "$selected_model watchdog saw provider/${failure_reason} marker — classifying as ${failure_reason} for rotation"
		return 0
	fi
	if [[ "$activity_detected" == "1" ]]; then
		local continue_session=""
		continue_session=$(extract_session_id_from_output "$output_file")
		if [[ "$role" != "$_RUN_RESULT_ROLE_PULSE" && -n "$continue_session" ]]; then
			_store_headless_session_if_allowed "$provider" "$session_key" "$continue_session" "$selected_model" "$role"
		fi
		if [[ "${_run_watchdog_hard_killed:-0}" -eq 1 ]]; then
			local hard_kill_label="watchdog_stall_killed"
			_run_result_label="$hard_kill_label"
			_run_failure_reason="$hard_kill_label"
			rm -f "$output_file"
			print_warning "$selected_model watchdog hard-kill (elapsed ≥ WORKER_STALL_HARD_KILL_SECONDS) — slot freed for re-dispatch (no continuation)"
			_run_result_handled_exit=79
			return 0
		fi
		_run_result_label="watchdog_stall_continue"
		rm -f "$output_file"
		print_warning "$selected_model watchdog stall with prior activity — will attempt session continuation"
		_run_result_handled_exit=78
		return 0
	fi
	if [[ -s "$output_file" && "$role" != "$_RUN_RESULT_ROLE_PULSE" ]]; then
		_run_result_label="watchdog_startup_continue"
		_run_failure_reason="startup_no_model_activity"
		rm -f "$output_file"
		print_warning "$selected_model watchdog startup stall without model activity — will attempt bounded continuation before provider backoff"
		_run_result_handled_exit=78
		return 0
	fi
	failure_reason="$_RUN_RESULT_RATE_LIMIT"
	_failure_provider_error_type="$_RUN_RESULT_RATE_LIMIT"
	_failure_provider_status="429"
	_failure_classification_source="watchdog_no_activity"
	_failure_classification_pattern="watchdog_timeout_no_activity"
	print_warning "$selected_model activity watchdog timeout (no activity) — classifying as rate_limit for rotation"
	return 0
}

# Classify non-watchdog signal exits before generic provider parsing.
_classify_signal_run_result() {
	local local_kill_reason="${_metric_kill_reason:-}"
	if _run_result_is_issue_worker &&
		[[ "${exit_code:-}" == "137" || "${exit_code:-}" == "143" ]] &&
		[[ -n "$local_kill_reason" && "$local_kill_reason" != "natural" && "$local_kill_reason" != "unknown" ]]; then
		_run_result_label="local_kill"
		_run_failure_reason="$local_kill_reason"
		if [[ "${exit_code:-}" == "143" ]]; then
			_run_runtime_error_type="sigterm"
		else
			_run_runtime_error_type="sigkill"
		fi
		_run_classification_source="worker_kill_reason_sentinel"
		_run_classification_pattern="$local_kill_reason"
		rm -f "$output_file"
		print_warning "$selected_model worker was terminated by local kill source ${local_kill_reason} — not attempting provider/runtime continuation"
		_run_result_handled_exit=83
		return 0
	fi
	classify_failure_reason "$output_file" "${exit_code:-}" >/dev/null
	failure_reason="$_failure_reason"
	if [[ "${exit_code:-}" == "137" && "$activity_detected" == "1" ]] &&
		! _run_result_is_provider_account_failure "$failure_reason"; then
		local signal_session=""
		signal_session=$(extract_session_id_from_output "$output_file")
		if [[ "$role" != "$_RUN_RESULT_ROLE_PULSE" && -n "$signal_session" ]]; then
			_store_headless_session_if_allowed "$provider" "$session_key" "$signal_session" "$selected_model" "$role"
		fi
		_run_result_label="signal_killed_continue"
		_run_failure_reason="signal_killed_continue"
		_run_runtime_error_type="sigkill"
		_run_classification_source="worker_exit_diagnostics"
		_run_classification_pattern="exit_137_with_activity"
		rm -f "$output_file"
		print_warning "$selected_model worker exited with SIGKILL after activity — will attempt session continuation"
		_run_result_handled_exit=78
		return 0
	fi
	return 0
}

_copy_run_failure_classification() {
	_run_result_label="$failure_reason"
	_run_provider_error_type="${_failure_provider_error_type:-}"
	_run_provider_status="${_failure_provider_status:-}"
	_run_runtime_error_type="${_failure_runtime_error_type:-}"
	_run_classification_source="${_failure_classification_source:-}"
	_run_classification_pattern="${_failure_classification_pattern:-}"
	return 0
}

# Route interruptions with durable session evidence to dedicated continuations.
_handle_transient_run_result() {
	if _run_result_is_issue_worker &&
		! _run_result_is_provider_account_failure "$failure_reason" &&
		runtime_signal_terminated_candidate "$output_file" "$exit_code" "$activity_detected"; then
		if [[ -n "$discovered_session" ]]; then
			_store_headless_session_if_allowed "$provider" "$session_key" "$discovered_session" "$selected_model" "$role"
		fi
		_run_result_label="signal_terminated_continue"
		_run_failure_reason="signal_terminated_continue"
		_run_runtime_error_type="sigterm"
		_run_classification_source="worker_exit_diagnostics"
		_run_classification_pattern="sigterm_or_terminated_tail"
		rm -f "$output_file"
		print_warning "$selected_model worker received SIGTERM after activity — will attempt session continuation"
		_run_result_handled_exit=78
		return 0
	fi
	if _run_result_is_issue_worker &&
		service_interruption_continue_candidate \
			"$failure_reason" "$exit_code" "$activity_detected" "$discovered_session" \
			"${_failure_provider_error_type:-}" "$output_file"; then
		if [[ -n "$discovered_session" ]]; then
			_store_headless_session_if_allowed "$provider" "$session_key" "$discovered_session" "$selected_model" "$role"
		fi
		local interruption_label="service_interruption_continue"
		_run_result_label="$interruption_label"
		_run_failure_reason="$failure_reason"
		print_warning "$selected_model service interruption after activity/session evidence — will attempt session continuation"
		_run_result_handled_exit=81
	fi
	return 0
}

_finish_failed_run_result() {
	if [[ "$role" == "$_RUN_RESULT_ROLE_MODEL_REPLAY" ]]; then
		rm -f "$output_file"
		_run_failure_reason="$failure_reason"
		_run_should_retry=0
		return "$exit_code"
	fi
	if attempt_pool_recovery "$provider" "$failure_reason" "$output_file"; then
		_run_should_retry=1
		rm -f "$output_file"
		_run_failure_reason="$failure_reason"
		return 76
	fi
	if [[ "${_failure_runtime_error_type:-}" == "invalid_request_content" ]]; then
		# GH#42842: the persisted history itself is rejected (e.g. corrupt
		# attachment); resuming it fails identically, so start fresh.
		clear_session_id "$provider" "$session_key"
		print_warning "$selected_model rejected session content (invalid request) — next attempt starts a fresh session"
	fi
	if [[ "${_failure_runtime_error_type:-}" == "provider_credential_missing" ]]; then
		# GH#40693: resuming the same (oversized) session re-runs the compaction
		# that lacked credentials; the next attempt starts fresh instead.
		clear_session_id "$provider" "$session_key"
		print_warning "$selected_model run failed on a provider without credentials in this process — next attempt starts a fresh session"
	fi
	# GH#42649: model_unavailable (gateway 404 / entitlement rejection) means the
	# model ID itself is unroutable rather than an account-scoped pulse rate limit.
	# Record it under $selected_model so both pulse retries and workers skip it;
	# keep #15167 pulse/<model> isolation for rate_limit/provider_error.
	if [[ "$role" == "$_RUN_RESULT_ROLE_PULSE" && "$failure_reason" != "model_unavailable" ]]; then
		record_provider_backoff "$provider" "$failure_reason" "$output_file" "${_RUN_RESULT_ROLE_PULSE}/${selected_model}" "$suppress_persistent_output"
	else
		record_provider_backoff "$provider" "$failure_reason" "$output_file" "$selected_model" "$suppress_persistent_output"
	fi
	rm -f "$output_file"
	_run_failure_reason="$failure_reason"
	_run_should_retry=0
	return "$exit_code"
}
