#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-merge-review-thread-remediation.sh — review-thread remediation dispatch
#
# Sourced by pulse-merge.sh (GH#21426). Resolves configured repo paths and
# dispatches pr-review-thread-response-scanner.sh for unresolved review-thread
# merge blockers, recording the outcome in _PULSE_MERGE_REMEDIATION_OUTCOME.
# Functions resolve dependencies lazily through the orchestrator: the
# PULSE_REVIEW_REMEDIATION_* constants, PULSE_MERGE_BOOL_TRUE, _PULSE_MERGE_DIR,
# LOGFILE, PMRC_BLOCKER_* kinds, and the interactive handover helpers.
# _pulse_merge_review_thread_interactive_handover also reads the caller's
# dynamically scoped pr_labels, pr_updated_at, and pr_head_ref_oid.
# This library only defines functions and never dispatches at source time.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard — preserve definitions when sourced more than once.
[[ -n "${_PULSE_MERGE_REVIEW_THREAD_REMEDIATION_LOADED:-}" ]] && return 0
_PULSE_MERGE_REVIEW_THREAD_REMEDIATION_LOADED=1

_pulse_merge_repo_path_for_slug() {
	local repo_slug="$1"
	local repos_json="${AIDEVOPS_REPOS_JSON:-${HOME}/.config/aidevops/repos.json}"
	local repo_path=""
	[[ -n "$repo_slug" && -f "$repos_json" ]] || return 1
	repo_path=$(jq -r --arg slug "$repo_slug" '
		.initialized_repos[]?
		| select(((.slug // "") | ascii_downcase) == ($slug | ascii_downcase))
		| .path // empty
	' "$repos_json" 2>/dev/null | sed -n '1p') || repo_path=""
	[[ -n "$repo_path" ]] || return 1
	printf '%s\n' "${repo_path/#\~/$HOME}"
	return 0
}

_pulse_merge_review_thread_repeat_exhausted() {
	local repo_slug="$1"
	local pr_number="$2"
	local state_dir="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/pr-review-thread-response}"
	local safe_slug=""
	local state_file=""
	local analysis_complete=""
	local maintainer_attention=""
	local blocker_reason=""
	local key=""
	local value=""

	[[ "$repo_slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && "$pr_number" =~ ^[1-9][0-9]*$ ]] || return 1
	safe_slug="${repo_slug//\//-}"
	safe_slug="${safe_slug//:/-}"
	state_file="${state_dir}/${safe_slug}-${pr_number}.state"
	[[ -f "$state_file" ]] || return 1
	while IFS='=' read -r key value; do
		case "$key" in
		analysis_complete) analysis_complete="$value" ;;
		maintainer_attention) maintainer_attention="$value" ;;
		blocker_reason) blocker_reason="$value" ;;
		esac
	done <"$state_file"
	if [[ "$analysis_complete" == "$PULSE_MERGE_BOOL_TRUE" && "$maintainer_attention" == "$PULSE_MERGE_BOOL_TRUE" &&
		"$blocker_reason" == "same_unresolved_thread_fingerprint" ]]; then
		return 0
	fi
	return 1
}

# GH#38259: true when the review-thread worker finished analysing this exact
# head and parked the PR for maintainer attention.
_pulse_merge_review_thread_parked_at_head() {
	local repo_slug="$1"
	local pr_number="$2"
	local head_sha="$3"
	local state_dir="${AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/pr-review-thread-response}"
	local state_file="" key="" value="" analysed="" attention="" parked_head=""

	[[ "$repo_slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && "$pr_number" =~ ^[1-9][0-9]*$ ]] || return 1
	[[ "$head_sha" =~ ^[0-9a-f]{40,64}$ ]] || return 1
	state_file="${state_dir}/${repo_slug//\//-}-${pr_number}.state"
	[[ -f "$state_file" ]] || return 1
	while IFS='=' read -r key value; do
		case "$key" in
		analysis_complete) analysed="$value" ;;
		maintainer_attention) attention="$value" ;;
		last_head_sha) parked_head="$value" ;;
		esac
	done <"$state_file"
	if [[ "$analysed" == "$PULSE_MERGE_BOOL_TRUE" && "$attention" == "$PULSE_MERGE_BOOL_TRUE" && "$parked_head" == "$head_sha" ]]; then
		return 0
	fi
	return 1
}

#######################################
# GH#38291: an origin:interactive PR without worker-takeover belongs to its
# session. Hand it over first when that session is gone or proven idle;
# otherwise defer (the scanner's dispatch-pr guard would defer it anyway).
# Reads caller-scope pr_labels/pr_updated_at/pr_head_ref_oid when present
# (_process_single_ready_pr); unknown labels fall through to that guard.
# GH#39382: an orphan PR (no linked issue) is never stale, so it first gets a
# tracking issue (trust, opt-out and age gated) and is re-checked, mirroring
# the stale draft path (GH#39158). Owned or fresh PRs still defer.
# Returns: 0 to continue to dispatch-pr, 1 when the caller must defer.
#######################################
_pulse_merge_review_thread_interactive_handover() {
	local pr_number="$1"
	local repo_slug="$2"
	local reason="$3"
	local labels_csv=",${pr_labels:-},"
	local stale=0

	[[ "$labels_csv" == *",origin:interactive,"* && "$labels_csv" != *",origin:worker-takeover,"* ]] || return 0
	if declare -F _interactive_pr_is_stale >/dev/null 2>&1; then
		if _interactive_pr_is_stale "$pr_number" "$repo_slug" "${pr_updated_at:-}" "${pr_head_ref_oid:-}"; then
			stale=1
		elif declare -F _recover_interactive_pr_work_issue >/dev/null 2>&1 \
			&& _recover_interactive_pr_work_issue "$pr_number" "$repo_slug" >/dev/null \
			&& _interactive_pr_is_stale "$pr_number" "$repo_slug"; then
			stale=1
		fi
	fi
	if [[ "$stale" -eq 1 ]]; then
		if _interactive_pr_trigger_handover "$pr_number" "$repo_slug" "unresolved review threads ${reason}"; then
			return 0
		fi
		echo "[pulse-merge] review-thread remediation deferred for PR #${pr_number} in ${repo_slug} — interactive handover was not confirmed ${reason}" >>"$LOGFILE"
		return 1
	fi
	echo "[pulse-merge] review-thread remediation deferred for PR #${pr_number} in ${repo_slug} — origin:interactive PR still owned by an active or unverified session ${reason} (GH#38291)" >>"$LOGFILE"
	# GH#40728: memoize the deferral so unchanged passes skip the gate stack.
	declare -F _pmp_record_interactive_owned_verdict >/dev/null 2>&1 &&
		_pmp_record_interactive_owned_verdict "$repo_slug" "$pr_number"
	return 1
}

_pulse_merge_dispatch_review_thread_remediation() {
	local pr_number="$1"
	local repo_slug="$2"
	local reason="$3"
	local repo_path="" scanner="${_PULSE_MERGE_DIR:-}/pr-review-thread-response-scanner.sh"
	local scanner_rc=0
	_PULSE_MERGE_REMEDIATION_OUTCOME=""

	if ! _pulse_merge_review_thread_interactive_handover "$pr_number" "$repo_slug" "$reason"; then
		_PULSE_MERGE_REMEDIATION_OUTCOME="$PULSE_REVIEW_REMEDIATION_DEFERRED"
		return 0
	fi
	if [[ ! -x "$scanner" ]]; then
		echo "[pulse-merge] review-thread remediation skipped for PR #${pr_number} in ${repo_slug}: scanner missing or not executable (${scanner})" >>"$LOGFILE"
		return 1
	fi
	if ! repo_path="$(_pulse_merge_repo_path_for_slug "$repo_slug")"; then
		echo "[pulse-merge] review-thread remediation skipped for PR #${pr_number} in ${repo_slug}: repo path not found in configured repos" >>"$LOGFILE"
		return 1
	fi
	PR_REVIEW_THREAD_RESPONSE_INCLUDE_HUMAN=true "$scanner" dispatch-pr "$repo_slug" "$repo_path" "$pr_number" >>"$LOGFILE" 2>&1 || scanner_rc=$?
	if [[ "$scanner_rc" -eq "$PULSE_REVIEW_REMEDIATION_DEFERRED_RC" ]]; then
		_PULSE_MERGE_REMEDIATION_OUTCOME="$PULSE_REVIEW_REMEDIATION_DEFERRED"
		echo "[pulse-merge] review-thread remediation deferred for PR #${pr_number} in ${repo_slug} — response dispatch active or recently deduplicated ${reason}" >>"$LOGFILE"
		return 0
	fi
	if [[ "$scanner_rc" -eq "$PULSE_REVIEW_REMEDIATION_NO_MATCH_RC" ]]; then
		_PULSE_MERGE_REMEDIATION_OUTCOME="converged"
		echo "[pulse-merge] review-thread remediation converged for PR #${pr_number} in ${repo_slug} — no matching unresolved thread remained ${reason}" >>"$LOGFILE"
		return 0
	fi
	if [[ "$scanner_rc" -eq "$PULSE_REVIEW_REMEDIATION_MAINTAINER_ATTENTION_RC" ]]; then
		if _pulse_merge_review_thread_repeat_exhausted "$repo_slug" "$pr_number"; then
			_PULSE_MERGE_REMEDIATION_OUTCOME="$PULSE_REVIEW_REMEDIATION_REPEAT_EXHAUSTED"
			echo "[pulse-merge] review-thread remediation exhausted the same unresolved thread fingerprint for PR #${pr_number} in ${repo_slug} ${reason}" >>"$LOGFILE"
		else
			_PULSE_MERGE_REMEDIATION_OUTCOME="maintainer_attention"
			echo "[pulse-merge] review-thread remediation reached terminal maintainer attention for PR #${pr_number} in ${repo_slug} ${reason}" >>"$LOGFILE"
		fi
		return 0
	fi
	if [[ "$scanner_rc" -eq "$PULSE_REVIEW_REMEDIATION_RETRYABLE_FAILURE_RC" ]]; then
		_PULSE_MERGE_REMEDIATION_OUTCOME="failed"
		echo "[pulse-merge] review-thread remediation scan/launch failed for PR #${pr_number} in ${repo_slug} ${reason} (scanner_rc=${scanner_rc}); retry remains available" >>"$LOGFILE"
		return 1
	fi
	if [[ "$scanner_rc" -ne 0 ]]; then
		_PULSE_MERGE_REMEDIATION_OUTCOME="failed"
		echo "[pulse-merge] review-thread remediation returned unexpected outcome for PR #${pr_number} in ${repo_slug} ${reason} (scanner_rc=${scanner_rc})" >>"$LOGFILE"
		return 1
	fi
	_PULSE_MERGE_REMEDIATION_OUTCOME="queued"
	echo "[pulse-merge] review-thread remediation queued for PR #${pr_number} in ${repo_slug} ${reason}" >>"$LOGFILE"
	return 0
}

_pulse_merge_maybe_dispatch_review_thread_remediation() {
	local pr_number="$1"
	local repo_slug="$2"
	local merge_output="$3"

	[[ "$merge_output" == *"A conversation must be resolved"* ]] || return 0
	_pulse_merge_dispatch_review_thread_remediation "$pr_number" "$repo_slug" "after unresolved conversation merge blocker" || true
	return 0
}

_pulse_merge_maybe_dispatch_preflight_remediation() {
	local pr_number="$1"
	local repo_slug="$2"
	local blocker_kind="${_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND:-}"
	local reason=""

	if [[ -n "$blocker_kind" ]] && declare -F _pulse_cycle_state_note_blocker >/dev/null 2>&1; then
		_pulse_cycle_state_note_blocker "$blocker_kind" "$repo_slug" "$pr_number" || true
	fi
	# Consume the marker before any dispatch attempt so a failed or deduplicated
	# repair cannot leak into an unrelated later final-gate failure.
	_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND=""
	[[ "${DRY_RUN:-0}" != "1" ]] || return 0
	case "$blocker_kind" in
	"$PMRC_BLOCKER_REVIEW_BOT_THREADS") reason="after unresolved review-bot thread preflight blocker" ;;
	"$PMRC_BLOCKER_REQUIRED_REVIEW_THREADS") reason="after required unresolved review-thread preflight blocker" ;;
	*) return 0 ;;
	esac
	_pulse_merge_dispatch_review_thread_remediation "$pr_number" "$repo_slug" "$reason" || true
	return 0
}

_pulse_merge_changes_requested_thread_remediation_first_enabled() {
	[[ "${AIDEVOPS_CHANGES_REQUESTED_THREAD_REMEDIATION_FIRST:-0}" == "1" ]] || return 1
	return 0
}
