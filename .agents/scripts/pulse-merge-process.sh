#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# pulse-merge-process.sh — Merge Processing Orchestrator
# =============================================================================
# Extracted from pulse-merge.sh (GH#21301) to bring the parent file below
# the 1500-line file-size-debt threshold.
#
# Sources focused modules while retaining the core merge decision pipeline.
# Public and internal entry points remain available after this file is sourced:
#   - pulse-merge-timing.sh               — low-overhead timing aggregation
#   - pulse-merge-pass.sh                 — checkpoints, cursors, pass orchestration
#   - pulse-merge-backlog.sh              — backlog buckets/ordering, PR-list reads,
#                                           cursor enrichment (GH#27171)
#   - merge_ready_prs_all_repos           — top-level merge pass entry point
#   - _merge_ready_prs_for_repo           — per-repo PR iteration
#   - _pmp_consolidate_duplicate_pr_groups — safe superseded sibling PR cleanup
#   - _pmp_classify_pr_backlog_state      — PR backlog observability buckets
#   - _pmp_sort_prs_by_backlog_priority   — near-merge/fix-needed ordering
#   - _attempt_pr_update_branch           — fast-forward via update-branch
#   - _resolve_pr_mergeable_status        — UNKNOWN→MERGEABLE retry
#   - _pulse_merge_dismiss_coderabbit_nits — auto-dismiss CR-only reviews
#   - _pr_required_checks_pass            — required CI check verification
#   - _attempt_pr_ci_rebase_retry         — CI-drift rebase (t2805)
#   - _route_pr_to_fix_worker             — unified fix-worker dispatch (t2203)
#   - _retarget_stacked_children          — stacked PR retargeting (t2412)
#   - pulse-merge-process-worker-briefed.sh — worker-briefed trust chain
#                                           (_attempt_worker_briefed_auto_merge,
#                                           t2449; split out GH#27171)
#   - _attempt_green_behind_update_branch — green+BEHIND branch refresh (GH#26659)
#   - _check_required_checks_passing      — branch-protection context check (t2922)
#   - pulse-merge-process-update-branch.sh — update-branch, desync resync,
#                                           CI-drift rebase (GH#27171)
#   - pulse-merge-process-routing.sh      — fix-worker routing (GH#27171)
#   - pulse-merge-process-auto-merge.sh   — native auto-merge and protected
#                                           release holds (GH#27171)
#
# Usage: source "${SCRIPT_DIR}/pulse-merge-process.sh"
#        (sourced by pulse-merge.sh after pulse-merge-gates.sh)
#
# Dependencies:
#   - shared-constants.sh (gh_pr_list, gh_pr_comment, gh_issue_comment, etc.)
#   - worker-lifecycle-common.sh (unlock_issue_after_worker)
#   - LOGFILE, STOP_FLAG, PULSE_MERGE_BATCH_LIMIT (set by pulse-merge.sh defaults)
#   - _OW_LABEL_PAT (defined in pulse-merge.sh before sourcing this file)
#   - _pm_issue_api (defined in pulse-merge.sh before sourcing this file)
#   - _process_single_ready_pr (defined in pulse-merge.sh, resolved at call time)
#   - _dispatch_pr_fix_worker, _dispatch_conflict_fix_worker, _dispatch_ci_fix_worker
#     (defined in pulse-merge-feedback.sh, resolved at call time)
#   - _interactive_pr_is_stale, _interactive_pr_trigger_handover
#     (defined in pulse-merge-conflict.sh, resolved at call time)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_PULSE_MERGE_PROCESS_LOADED:-}" ]] && return 0
_PULSE_MERGE_PROCESS_LOADED=1

# Defensive defaults for standalone sourcing (test harnesses, pulse-merge-routine.sh)
: "${LOGFILE:=${HOME}/.aidevops/logs/pulse.log}"
: "${STOP_FLAG:=${HOME}/.aidevops/logs/pulse-session.stop}"
: "${PULSE_MERGE_BATCH_LIMIT:=50}"
: "${PULSE_MERGE_CHECKPOINT_FILE:=${HOME}/.aidevops/logs/pulse-merge-checkpoint}"
: "${PULSE_MERGE_PR_CURSOR_FILE:=${PULSE_MERGE_CHECKPOINT_FILE}.pr-cursor}"
: "${AIDEVOPS_UPDATE_BRANCH_CONFLICT_COOLDOWN_SECONDS:=3600}"
: "${AIDEVOPS_UPDATE_BRANCH_CONFLICT_COOLDOWN_DIR:=${HOME}/.aidevops/cache/pulse-update-branch-conflicts}"
_PMP_ORIGIN_INTERACTIVE_PATTERN=",origin:interactive,"
_PMP_ORIGIN_WORKER_PATTERN=",origin:worker,"
_PMP_ORIGIN_TAKEOVER_PATTERN=",origin:worker-takeover,"
_PMP_CHECK_FAILURE="FAILURE"

# Load the exact-output PR-list provider cache for standalone module tests and
# direct routine sourcing. pulse-wrapper.sh also sources this before the merge
# modules, so the include guard in pulse-pr-list-cache.sh keeps this idempotent.
_PULSE_MERGE_PROCESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./protected-release-helper.sh
source "${_PULSE_MERGE_PROCESS_DIR}/protected-release-helper.sh"
if [[ -f "${_PULSE_MERGE_PROCESS_DIR}/shared-pr-base.sh" ]]; then
	# shellcheck source=./shared-pr-base.sh
	# shellcheck disable=SC1091
	source "${_PULSE_MERGE_PROCESS_DIR}/shared-pr-base.sh"
fi
if [[ -f "${_PULSE_MERGE_PROCESS_DIR}/pulse-pr-list-cache.sh" ]]; then
	# shellcheck source=./pulse-pr-list-cache.sh
	# shellcheck disable=SC1091
	source "${_PULSE_MERGE_PROCESS_DIR}/pulse-pr-list-cache.sh"
fi

# Focused sub-libraries keep timing and pass checkpoint mechanics out of the
# core merge decision pipeline while preserving the original public source path.
# shellcheck source=./pulse-merge-timing.sh
# shellcheck disable=SC1091  # sub-library resolved via _PULSE_MERGE_PROCESS_DIR
source "${_PULSE_MERGE_PROCESS_DIR}/pulse-merge-timing.sh"
# shellcheck source=./pulse-merge-pass.sh
# shellcheck disable=SC1091  # sub-library resolved via _PULSE_MERGE_PROCESS_DIR
source "${_PULSE_MERGE_PROCESS_DIR}/pulse-merge-pass.sh"
# shellcheck source=./pulse-merge-rest-state.sh
# shellcheck disable=SC1091  # sub-library resolved via _PULSE_MERGE_PROCESS_DIR
source "${_PULSE_MERGE_PROCESS_DIR}/pulse-merge-rest-state.sh"
# shellcheck source=./pulse-merge-required-checks.sh
# shellcheck disable=SC1091  # sub-library resolved via _PULSE_MERGE_PROCESS_DIR
source "${_PULSE_MERGE_PROCESS_DIR}/pulse-merge-required-checks.sh"
# shellcheck source=./pulse-merge-unchanged-skip.sh
# shellcheck disable=SC1091  # sub-library resolved via _PULSE_MERGE_PROCESS_DIR
source "${_PULSE_MERGE_PROCESS_DIR}/pulse-merge-unchanged-skip.sh"
# shellcheck source=./pulse-merge-backlog.sh
# shellcheck disable=SC1091  # sub-library resolved via _PULSE_MERGE_PROCESS_DIR
source "${_PULSE_MERGE_PROCESS_DIR}/pulse-merge-backlog.sh"

# --- Functions ---

#######################################
# Normalize known PR lifecycle states from mixed GitHub API paths.
#
# GraphQL emits uppercase enums while REST and cached projections can emit
# lowercase strings. Preserve unknown values so exact-state consumers still
# fail closed instead of accepting an unrecognised lifecycle state (t18168).
#
# Args: $1=destination variable name, $2=raw lifecycle state
#######################################
_pmp_normalize_pr_lifecycle_state_into() {
	local dest_var="$1"
	local raw_state="$2"
	local normalized_state=""

	[[ "$dest_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
	case "$raw_state" in
	[Oo][Pp][Ee][Nn]) normalized_state="OPEN" ;;
	[Cc][Ll][Oo][Ss][Ee][Dd]) normalized_state="CLOSED" ;;
	[Mm][Ee][Rr][Gg][Ee][Dd]) normalized_state="MERGED" ;;
	*) normalized_state="$raw_state" ;;
	esac
	printf -v "$dest_var" '%s' "$normalized_state"
	return 0
}

# Safe duplicate worker PR consolidation helpers (m-20260508-0e27c3 task 2.4).
_PULSE_MERGE_PROCESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./pulse-merge-duplicate-consolidation.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via _PULSE_MERGE_PROCESS_DIR
source "${_PULSE_MERGE_PROCESS_DIR}/pulse-merge-duplicate-consolidation.sh"
# Worker-briefed auto-merge trust chain (t2449/t3052/t3062/GH#35752), extracted
# to keep this orchestrator below the file-size threshold (GH#27171).
# shellcheck source=./pulse-merge-process-worker-briefed.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via _PULSE_MERGE_PROCESS_DIR
source "${_PULSE_MERGE_PROCESS_DIR}/pulse-merge-process-worker-briefed.sh"
# Update-branch/CI-drift rebase, fix-worker routing, and native auto-merge
# helpers live in focused modules to keep this orchestrator small (GH#27171).
# shellcheck source=./pulse-merge-process-update-branch.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via _PULSE_MERGE_PROCESS_DIR
source "${_PULSE_MERGE_PROCESS_DIR}/pulse-merge-process-update-branch.sh"
# shellcheck source=./pulse-merge-process-routing.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via _PULSE_MERGE_PROCESS_DIR
source "${_PULSE_MERGE_PROCESS_DIR}/pulse-merge-process-routing.sh"
# shellcheck source=./pulse-merge-process-auto-merge.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via _PULSE_MERGE_PROCESS_DIR
source "${_PULSE_MERGE_PROCESS_DIR}/pulse-merge-process-auto-merge.sh"

#######################################
# Merge ready PRs for a single repo.
#
# Fetches the PR list for the repo, iterates, and delegates each PR
# to _process_single_ready_pr. Uses eval to return counts to caller
# (Bash 3.2 compat: no nameref).
# GH#33569: opted-in callers skip an unchanged PR set that recently evaluated
# to a no-op (_pmu_skip_unchanged_repo); complete from-start evaluations record
# fresh evidence (_pmu_record_repo_evaluation). Skipped outcomes stay incomplete.
#
# Args:
#   $1 - repo slug
#   $2 - nameref for merged count
#   $3 - nameref for closed count
#   $4 - nameref for failed count
#######################################
_merge_ready_prs_for_repo() {
	local repo_slug="$1"
	# Bash 3.2 compat: no nameref. Use eval to set caller variables.
	local _merged_var="$2"
	local _closed_var="$3"
	local _failed_var="$4"
	local _pr_count_var="${5:-}"
	local _timing_prefix="${6:-}"

	local merged=0 closed=0 failed=0
	# Propagate the graceful deadline into every nested bounded GitHub read
	# and write, including the multi-call per-PR safety/eligibility evaluator.
	local AIDEVOPS_GH_DEADLINE_EPOCH="${AIDEVOPS_GH_DEADLINE_EPOCH:-}"
	_pmp_apply_merge_api_deadline
	local pr_json="" pr_merge_err="" _list_start="" pr_count="" pr_list_timeout="" pr_list_rc=0
	local pr_list_complete=1 outcomes_complete=1
	_pmp_now_epoch_into _list_start
	if ! pr_list_timeout=$(_pmp_merge_pr_list_timeout_seconds); then
		_pmp_record_pr_list_timing "$_timing_prefix" "$_list_start" 0
		if [[ -n "$_pr_count_var" ]]; then
			[[ "$_pr_count_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
			printf -v "$_pr_count_var" '%s' '0'
		fi
		eval "${_merged_var}=0; ${_closed_var}=0; ${_failed_var}=0"
		return 5
	fi
	pr_merge_err=$(mktemp)
	pr_json=$(_pmp_fetch_ready_pr_list "$repo_slug" "$pr_list_timeout" "$pr_merge_err") || pr_list_rc=$?
	if [[ "$pr_list_rc" -ne 0 || -z "$pr_json" || "$pr_json" == "null" ]]; then
		local _pr_merge_err_msg
		_pr_merge_err_msg=$(cat "$pr_merge_err" 2>/dev/null || echo "unknown error")
		echo "[pulse-wrapper] _process_merge_batch: pulse_pr_list_get FAILED for ${repo_slug}: list_state=incomplete rc=${pr_list_rc} timeout_s=${pr_list_timeout}: ${_pr_merge_err_msg}" >>"$LOGFILE"
		pr_json="[]"
		pr_list_complete=0
	fi
	pr_json=$(_pmp_include_queued_pr_targets_or_fallback "$repo_slug" "$pr_json" "$pr_merge_err") || pr_list_complete=0
	pr_count=$(printf '%s' "$pr_json" | jq 'length' 2>/dev/null) || { pr_count=0; pr_list_complete=0; }
	[[ "$pr_count" =~ ^[0-9]+$ ]] || { pr_count=0; pr_list_complete=0; }
	_pmp_record_pr_list_timing "$_timing_prefix" "$_list_start" "$pr_list_complete"
	if [[ -n "$_pr_count_var" ]]; then
		[[ "$_pr_count_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
		printf -v "$_pr_count_var" '%s' "$pr_count"
	fi

	if [[ "$pr_count" -eq 0 ]] || _pmu_skip_unchanged_repo "$repo_slug" "$pr_json" "$pr_list_complete"; then
		eval "${_merged_var}=0; ${_closed_var}=0; ${_failed_var}=0"
		if [[ "$pr_count" -eq 0 && "$pr_list_complete" -eq 1 ]]; then
			_pmp_clear_merge_enrichment_state "$repo_slug"; _pmp_mark_same_pass_repo_complete "$repo_slug" 2>/dev/null || true
		fi
		return 0
	fi

	local AIDEVOPS_PULSE_REQUIRED_CONTEXTS_CACHE_DIR="" AIDEVOPS_PULSE_AUTHOR_PERMISSION_CACHE_DIR=""
	_pmp_setup_merge_repo_caches "$repo_slug"

	local preparation_rc=0
	_pmp_prepare_repo_processing_backlog "$repo_slug" "$_timing_prefix" || preparation_rc=$?
	if [[ "$preparation_rc" -ne 0 ]]; then
		_pmp_cleanup_merge_repo_caches
		eval "${_merged_var}=0; ${_closed_var}=0; ${_failed_var}=0"
		return "$preparation_rc"
	fi

	local i=0 _PMP_RESUME_LANE_START=0 _PMP_RESUME_LANE_END=0 _PMP_RESUME_MERGE_LANE_END=0 _PMP_MERGE_LANE_SLICE_EXEMPT=0 _PMP_RESUME_LANE_LAST_PR="" _PMP_RESUME_LANE_ITEM_PR=""
	_pmp_resume_cursor_with_priority_lane "$repo_slug" i || i=0 # GH#38248
	local _evaluated_from_start=$((i == 0 && _PMP_RESUME_LANE_END == 0))
	while [[ "$i" -lt "$pr_count" ]]; do
		local pr_obj="" _pr_start=""
		_pr_start=$(_pmp_now_epoch) # GH#33307: time the whole per-PR unit
		_pmp_prepare_pr_at_cursor "$repo_slug" "$pr_json" "$i" pr_obj "$_merged_var" "$_closed_var" "$_failed_var" "$merged" "$closed" "$failed" "$AIDEVOPS_PULSE_REQUIRED_CONTEXTS_CACHE_DIR" "$AIDEVOPS_PULSE_AUTHOR_PERMISSION_CACHE_DIR" || return $?
		[[ -n "$pr_obj" ]] || {
			[[ -n "$_timing_prefix" ]] && _pmp_record_pr_processing_timing "$_timing_prefix" "$_pr_start" ""
			i=$((i + 1))
			continue
		}
		local _cursor_last_pr="" _cursor_next_pr="" _pr_head_sha="" _cursor_write_index=0 _cursor_write_last=""
		_cursor_last_pr=$(printf '%s' "$pr_obj" | jq -r '.number // empty' 2>/dev/null) || _cursor_last_pr=""
		_pr_head_sha=$(printf '%s' "$pr_obj" | jq -r '.headRefOid // empty' 2>/dev/null) || _pr_head_sha=""

		local _pr_rc=0
		_pmp_evaluate_pr_with_memo "$repo_slug" "$pr_obj" "$_timing_prefix" || _pr_rc=$?
		[[ -n "$_timing_prefix" ]] && _pmp_record_pr_processing_timing "$_timing_prefix" "$_pr_start" "$_cursor_last_pr" # GH#38259: rc 124 too
		if [[ "$_pr_rc" -eq 124 ]]; then
			_pmp_pause_merge_pr_cursor "$repo_slug" "$pr_json" "$i" budget "$_merged_var" "$_closed_var" "$_failed_var" "$merged" "$closed" "$failed" "$AIDEVOPS_PULSE_REQUIRED_CONTEXTS_CACHE_DIR" "$AIDEVOPS_PULSE_AUTHOR_PERMISSION_CACHE_DIR"
			return $?
		fi
		i=$((i + 1))
		_pmp_lane_clamped_cursor "$repo_slug" "$i" _cursor_write_index _cursor_next_pr "$pr_obj" _cursor_write_last "$_cursor_last_pr" || { _cursor_write_index="$i"; _cursor_next_pr=""; _cursor_write_last="$_cursor_last_pr"; }
		_pmp_record_processed_pr_result "$repo_slug" "$_cursor_last_pr" "$_pr_head_sha" "$_pr_rc" merged closed failed || outcomes_complete=0
		_pmp_write_merge_pr_cursor "$PULSE_MERGE_PR_CURSOR_FILE" "$repo_slug" "$_cursor_write_index" "$_cursor_write_last" "$_cursor_next_pr"
	done
	_pmp_clear_merge_pr_cursor "$PULSE_MERGE_PR_CURSOR_FILE" "$repo_slug"
	_pmp_clear_merge_enrichment_state "$repo_slug"

	_pmp_cleanup_merge_repo_caches
	if [[ "$pr_list_complete" -eq 1 && "$outcomes_complete" -eq 1 ]]; then _pmp_mark_same_pass_repo_complete "$repo_slug" 2>/dev/null || true; fi
	_pmu_record_repo_evaluation "$repo_slug" "$merged" "$closed" "$failed" "$((pr_list_complete * _evaluated_from_start))"

	eval "${_merged_var}=${merged}; ${_closed_var}=${closed}; ${_failed_var}=${failed}"
	return 0
}

#######################################
# Auto-dismiss CodeRabbit-only CHANGES_REQUESTED reviews when the
# coderabbit-nits-ok PR label has been applied by a maintainer (t2179).
#
# Delegates reviewer enumeration and dismissal to review-bot-gate-helper.sh so
# the maintainer override and exact-head reconciliation share one trust boundary.
#
# Returns: 0 if all CR reviews dismissed (or none existed)
#          1 if a non-CR human review is blocking dismissal
#
# Arguments: $1=pr_number, $2=repo_slug
#######################################
_pulse_merge_dismiss_coderabbit_nits() {
	local pr_number="$1"
	local repo_slug="$2"
	local review_helper="${AIDEVOPS_REVIEW_BOT_GATE_HELPER:-${_PULSE_MERGE_PROCESS_DIR}/review-bot-gate-helper.sh}"
	local helper_output=""

	if [[ ! -f "$review_helper" ]]; then
		review_helper="${HOME}/.aidevops/agents/scripts/review-bot-gate-helper.sh"
	fi
	[[ -f "$review_helper" ]] || return 1
	if ! helper_output=$(bash "$review_helper" dismiss-coderabbit-nits "$pr_number" "$repo_slug" 2>&1); then
		[[ -n "$helper_output" ]] && printf '%s\n' "$helper_output" >>"$LOGFILE"
		return 1
	fi
	[[ -n "$helper_output" ]] && printf '%s\n' "$helper_output" >>"$LOGFILE"

	return 0
}

#######################################
# Verify no branch-protection-required check on a PR is in a terminal failed
# state. Skips PRs with terminal failed CI even when the merge would use
# --admin (which bypasses branch protection), but leaves queued/pending/
# in-progress/expected checks on the normal non-terminal path.
#
# t3514: delegate to REST-backed branch-protection context verification so
# merge readiness does not spend GraphQL on `gh pr checks --required`.
#
# An empty result (no required checks defined in branch protection) is
# treated as "nothing is failing" → merge allowed. Fail-closed on API
# errors — a bubbling gh failure should never auto-merge.
#
# Arguments: $1=pr_number, $2=repo_slug
# Returns: 0 if no required check is terminal failed, 1 if any terminal failed
#          or required-check state cannot be verified.
#######################################
_pr_required_checks_pass() {
	local pr_number="$1"
	local repo_slug="$2"
	local _terminal_rc=0
	_check_required_checks_has_terminal_failure "$repo_slug" "$pr_number"
	_terminal_rc=$?
	if [[ $_terminal_rc -eq 0 ]]; then
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — REST required checks have terminal failure (t3567)" >>"$LOGFILE"
		return 1
	fi
	if [[ $_terminal_rc -ne 1 ]]; then
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — REST required checks could not be classified (t3567)" >>"$LOGFILE"
		return 1
	fi
	return 0
}

#######################################
# Retarget direct child PRs before deleting the merged parent branch.
# Children move to the branch the parent merges into (its baseRefName), so a
# stack on `dev` stays on `dev`; never a hard-coded `main` (GH#39167).
#
# Args:
#   $1 - parent PR number
#   $2 - repo slug
#   $3 - parent head ref from per-cycle PR context (optional)
#   $4 - parent base ref from per-cycle PR context (optional)
# Returns: 0 always (errors are non-fatal)
#######################################
_retarget_stacked_children() {
	local parent_pr_number="$1"
	local repo_slug="$2"
	local parent_head_ref="${3:-}"
	local parent_base_ref="${4:-}"
	if [[ -z "$parent_head_ref" ]]; then
		parent_head_ref=$(gh_pr_view "$parent_pr_number" --repo "$repo_slug" --json headRefName -q '.headRefName' 2>/dev/null) || parent_head_ref=""
	fi
	if [[ -z "$parent_head_ref" ]]; then
		return 0
	fi

	# GH#43169: skip kept integration branches before listing open PRs.
	local kept_reason=""
	case "$parent_head_ref" in
	main | master | develop | dev | staging | production | release/*)
		echo "[pulse-merge] skipping stacked PR retargeting for PR #${parent_pr_number} in ${repo_slug}: head branch '${parent_head_ref}' is a kept branch (standard-integration) (GH#43169)" >>"$LOGFILE"
		return 0
		;;
	esac

	local children
	children=$(gh_pr_list --repo "$repo_slug" --base "$parent_head_ref" --state open --json number -q '.[].number' 2>/dev/null) || children=""
	if [[ -z "$children" ]]; then
		return 0
	fi

	# GH#43169: do not retarget open PRs off default, configured, or protected head branches.
	if declare -F aidevops_pr_base_kept_reason >/dev/null 2>&1 &&
		kept_reason=$(aidevops_pr_base_kept_reason "$repo_slug" "$parent_head_ref" ""); then
		echo "[pulse-merge] skipping stacked PR retargeting for PR #${parent_pr_number} in ${repo_slug}: head branch '${parent_head_ref}' is a kept branch (${kept_reason}) (GH#43169)" >>"$LOGFILE"
		return 0
	fi

	local target_base="$parent_base_ref" target_source="parent-base"
	if [[ -z "$target_base" ]]; then
		target_base=$(gh_pr_view "$parent_pr_number" --repo "$repo_slug" --json baseRefName -q '.baseRefName' 2>/dev/null) || target_base=""
	fi
	if [[ -z "$target_base" ]] && declare -F aidevops_pr_base_branch >/dev/null 2>&1; then
		target_base=$(aidevops_pr_base_branch "$repo_slug" "") || target_base=""
		target_source="repo-pr-base"
	fi
	if [[ -z "$target_base" ]]; then
		echo "[pulse-merge] cannot resolve parent PR #${parent_pr_number} base in ${repo_slug}; stacked children of '${parent_head_ref}' not retargeted (GH#39167)" >>"$LOGFILE"
		return 0
	fi

	local child
	while IFS= read -r child; do
		[[ -z "$child" ]] && continue
		echo "[pulse-merge] retargeting stacked PR #${child} from '${parent_head_ref}' to '${target_base}' (${target_source}) before deleting parent PR #${parent_pr_number} branch (t2412)" >>"$LOGFILE"
		gh pr edit "$child" --repo "$repo_slug" --base "$target_base" 2>&1 | tee -a "$LOGFILE" || true
	done <<<"$children"
	return 0
}

#######################################
# Verify all branch-protection-required check contexts have passed on a PR.
#
# Uses the branch protection API as the authoritative source for required
# contexts — more precise than `gh pr checks --required` which can be
# confused by null-status non-required checks (CodeRabbit, qlty, linked-
# issue-check, url-allowlist, etc.) that report indefinitely and trigger the
# fail-closed path spuriously. (t2922)
#
# Called from _process_single_ready_pr to provide an escape hatch for
# origin:worker PRs when _pr_required_checks_pass fires on phantom pending
# contexts that are absent from branch_protection.required_status_checks.
#
# Passing state for each required context:
#   - StatusContext: state == SUCCESS
#   - CheckRun: conclusion in {SUCCESS, NEUTRAL, SKIPPED}
# Any context absent from the rollup, or in any other state, is non-passing.
# Fail-closed on API errors.
#
# Args: $1=repo_slug, $2=pr_number
# Returns: 0=all required contexts passing, 1=some not passing or API error
#######################################
_check_required_checks_passing() {
	local repo_slug="$1"
	local pr_number="$2"
	local pr_sha="${3:-}"

	# GH#32951: expose why contexts are not passing so native auto-merge can
	# tell never-reported contexts from in-flight ones. Empty = unknown.
	_PULSE_REQUIRED_CHECKS_NONPASS_COUNT=""
	_PULSE_REQUIRED_CHECKS_MISSING_COUNT=""
	_PULSE_CHECKS_IN_FLIGHT_COUNT=""

	# Resolve required contexts (delegates default-branch lookup + branch
	# protection API + 404 distinction to the helper). Empty stdout + exit 0
	# means "no enforcement required, treat as PASS"; exit 1 means real error.
	local required_contexts=""
	# GH#42763: resolve against the PR's verified base, not the default branch.
	required_contexts=$(_pmrc_pr_base_required_contexts "$repo_slug" "$pr_number") || return 1

	# No required contexts → nothing required, treat as passing.
	if [[ -z "$required_contexts" ]]; then
		local fallback_rc=0
		_check_required_pr_checks_passing_fallback "$repo_slug" "$pr_number" >/dev/null
		fallback_rc=$?
		if [[ $fallback_rc -eq 0 ]]; then
			echo "[pulse-merge] _check_required_checks_passing: no branch/ruleset contexts and PR required checks are passing or absent for PR #${pr_number} in ${repo_slug} — allowing (t2922)" >>"$LOGFILE"
			return 0
		fi
		if [[ $fallback_rc -eq 1 ]]; then
			echo "[pulse-merge] _check_required_checks_passing: PR-level required checks are not passing for PR #${pr_number} in ${repo_slug} despite no branch/ruleset contexts — failing closed (t2922)" >>"$LOGFILE"
			return 1
		fi
		echo "[pulse-merge] _check_required_checks_passing: PR-level required checks fallback failed for PR #${pr_number} in ${repo_slug} — failing closed (t2922)" >>"$LOGFILE"
		return 1
	fi

	# GH#21799: replace GraphQL statusCheckRollup with REST check-runs (single
	# PR, separate budget pool). check-runs is heavier than check-suites
	# (~111KB/PR) but exposes per-context .name fields needed for matching
	# branch-protection required_status_checks. Single-PR path → cost is fine.
	if [[ -z "$pr_sha" ]]; then
		pr_sha=$(gh_pr_view "$pr_number" --repo "$repo_slug" \
			--json headRefOid --jq '.headRefOid' 2>/dev/null) || pr_sha=""
	fi
	if [[ -z "$pr_sha" ]]; then
		echo "[pulse-merge] _check_required_checks_passing: headRefOid fetch failed for PR #${pr_number} in ${repo_slug} — failing closed (t2922, GH#21799)" >>"$LOGFILE"
		return 1
	fi

	# REST check-runs returns the granular per-context list with .name +
	# .conclusion + .status. Need check-runs (not check-suites) because
	# branch-protection required_status_checks are matched by NAME.
	local rollup_json=""
	rollup_json=$(gh_pr_check_runs_rest "$repo_slug" "$pr_sha" 2>/dev/null) || rollup_json=""
	if [[ -z "$rollup_json" || "$rollup_json" == "null" ]]; then
		echo "[pulse-merge] _check_required_checks_passing: REST check-runs fetch failed for PR #${pr_number} in ${repo_slug} — failing closed (t2922, GH#21799)" >>"$LOGFILE"
		return 1
	fi

	# Build JSON array from newline-delimited required_contexts string.
	local req_json
	req_json=$(printf '%s' "$required_contexts" \
		| jq -Rsc '[split("\n")[] | select(length > 0)]' 2>/dev/null) || req_json="[]"

	# Count required contexts that are not in a passing state. check-runs
	# objects expose `.name`, `.conclusion`, and `.status`. Status
	# `completed` + conclusion in {success, neutral, skipped} → PASS.
	# Also count required contexts absent from the exact-head rollup and any
	# check still in flight (GH#32951).
	local counts="" failing_count="" missing_count="" in_flight_count="" _fc_exit=0
	counts=$(jq -nr \
		--argjson req "$req_json" \
		--argjson checks "$rollup_json" \
		'($req | map(
			. as $ctx |
			($checks | map(select((.name // "") == $ctx)) | last) as $c |
			if $c == null then "NOT_FOUND"
			elif (($c.conclusion // "" | ascii_upcase)
				| . == "SUCCESS" or . == "NEUTRAL" or . == "SKIPPED") then "PASS"
			else "FAIL"
			end
		)) as $states |
		($checks | map(select(((.status // "completed") | ascii_downcase) != "completed")) | length) as $in_flight |
		"\($states | map(select(. != "PASS")) | length) \($states | map(select(. == "NOT_FOUND")) | length) \($in_flight)"' 2>/dev/null) || _fc_exit=$?
	read -r failing_count missing_count in_flight_count <<<"$counts"

	if [[ $_fc_exit -ne 0 || ! "$failing_count" =~ ^[0-9]+$ || ! "$missing_count" =~ ^[0-9]+$ || ! "$in_flight_count" =~ ^[0-9]+$ ]]; then
		echo "[pulse-merge] _check_required_checks_passing: jq evaluation failed for PR #${pr_number} in ${repo_slug} — failing closed (t2922)" >>"$LOGFILE"
		return 1
	fi
	_PULSE_REQUIRED_CHECKS_NONPASS_COUNT="$failing_count"
	_PULSE_REQUIRED_CHECKS_MISSING_COUNT="$missing_count"
	_PULSE_CHECKS_IN_FLIGHT_COUNT="$in_flight_count"

	if [[ "$failing_count" -gt 0 ]]; then
		echo "[pulse-merge] _check_required_checks_passing: ${failing_count} required context(s) not passing for PR #${pr_number} in ${repo_slug} (${missing_count} never reported, ${in_flight_count} check(s) in flight) (t2922)" >>"$LOGFILE"
		return 1
	fi

	echo "[pulse-merge] _check_required_checks_passing: all required contexts passing for PR #${pr_number} in ${repo_slug} (t2922)" >>"$LOGFILE"
	return 0
}
