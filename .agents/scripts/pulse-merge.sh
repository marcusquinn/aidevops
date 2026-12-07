#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-merge.sh — Co-extracted pr-gates + merge clusters (2-cycle) — PR gate checks (external contributor, permission, workflow scope) and merge-ready PR processing + linked-issue extraction.
#
# Extracted from pulse-wrapper.sh in Phase 4 of the phased decomposition
# (parent: GH#18356, plan: todo/plans/pulse-wrapper-decomposition.md §6).
#
# NOTE: This module contains TWO clusters (pr-gates + merge) that form a
# dependency cycle. They must be co-located in the same module so bash's
# lazy function name resolution can see both sides of the cycle after a
# single source. Splitting them would require defining stubs or ordering
# sources against call graphs — the plan chose co-extraction as simpler.
#
# GH#21301: further split — PR gate functions into pulse-merge-gates.sh,
# merge processing helpers into pulse-merge-process.sh. Functions over
# 100 lines stay here to preserve (file, fname) identity keys for the
# complexity scanners. Bash's lazy function resolution handles all
# cross-module calls at invocation time.
#
# In GH#19836 the module was further trimmed by extracting two downstream
# clusters that are called after the gate checks fire. They are sourced
# by pulse-wrapper.sh AFTER pulse-merge.sh so they can use shared merge
# helpers such as _extract_linked_issue, while Bash lazy resolution keeps
# the runtime cross-module calls safe. The dependency is one-way only
# (downstream → core); merge-core/pr-gates do not require the downstream
# modules at source time:
#   - pulse-merge-conflict.sh — conflict handling, interactive handover,
#     carry-forward diff, rebase nudges
#   - pulse-merge-feedback.sh — CI/conflict/review feedback routing to
#     linked issues with PR close
# Example cross-module call: _check_pr_merge_gates (merge-core) →
# _dispatch_pr_fix_worker (feedback) is resolved at invocation time.
#
# This module is sourced by pulse-wrapper.sh. It MUST NOT be executed
# directly — it relies on the orchestrator having sourced:
#   shared-constants.sh
#   worker-lifecycle-common.sh
# and having defined all PULSE_* configuration constants in the bootstrap
# section.
#
# Functions in this module (in source order):
#   - _pm_issue_api                          (module-level helper)
#   Functions delegated to sub-libraries:
#   - pulse-merge-gates.sh: check_external_contributor_pr, _external_pr_has_linked_issue,
#     _external_pr_linked_issue_crypto_approved, _pulse_merge_admin_safety_check,
#     check_permission_failure_pr, approve_collaborator_pr, check_pr_modifies_workflows,
#     check_gh_workflow_scope, check_workflow_merge_guard
#   - pulse-merge-process.sh: merge_ready_prs_all_repos, _merge_ready_prs_for_repo,
#     _attempt_pr_update_branch, _resolve_pr_mergeable_status,
#     _pulse_merge_dismiss_coderabbit_nits, _pr_required_checks_pass,
#     _attempt_pr_ci_rebase_retry, _route_pr_to_fix_worker,
#     _retarget_stacked_children, _attempt_worker_briefed_auto_merge,
#     _attempt_green_behind_update_branch, _check_required_checks_passing
#   - pulse-merge-author-checks.sh: _is_collaborator_author,
#     _is_owner_or_member_author, _check_interactive_pr_gates
#   - pulse-merge-issue-closeout.sh: linked-issue and superseded-issue closure,
#     non-closing parent references, and partial-parent closeout (GH#21426)
#   Large functions kept here for complexity identity-key preservation:
#   - _handle_changes_requested_review_gate
#   - _pm_reconcile_pr_closeout_comments
#   Orchestration retained here:
#   - _check_pr_merge_gates, _handle_post_merge_actions, _process_single_ready_pr
#   Extraction utilities (used by downstream modules):
#   - _extract_linked_issue
#   - _extract_merge_summary
#
# This was originally a pure move from pulse-wrapper.sh. Later additions
# (rebase nudges GH#18650/GH#18815, review-feedback routing t2093, the
# GH#19836 split, GH#21301 sub-library split) preserve that call site.

# Include guard — prevent double-sourcing.
[[ -n "${_PULSE_MERGE_LOADED:-}" ]] && return 0
_PULSE_MERGE_LOADED=1
PULSE_REVIEW_EVIDENCE_SCHEMA="aidevops.review-gate-evidence/v1"
PULSE_UNKNOWN_STATE="UNKNOWN"
# Keep synchronized with the targeted exit contract in the response scanner.
PULSE_REVIEW_REMEDIATION_DEFERRED_RC=10
PULSE_REVIEW_REMEDIATION_NO_MATCH_RC=11
PULSE_REVIEW_REMEDIATION_MAINTAINER_ATTENTION_RC=12
PULSE_REVIEW_REMEDIATION_RETRYABLE_FAILURE_RC=13
PULSE_REVIEW_REMEDIATION_REPEAT_EXHAUSTED="repeat_exhausted"
PULSE_REVIEW_REMEDIATION_DEFERRED="deferred"
PULSE_MERGE_BOOL_TRUE="true"
_PULSE_MERGE_REMEDIATION_OUTCOME=""
PULSE_REVIEW_DECISION_CHANGES_REQUESTED="CHANGES_REQUESTED"
PULSE_REVIEW_GATE_MODE_CI_REBASE_ONLY="ci-rebase-only"
PULSE_REVIEW_GATE_MODE_CI_REPAIR_ONLY="ci-repair-only"

# t2863: Module-level variable defaults (set -u guards).
# When this module is sourced standalone (e.g. pulse-merge-routine.sh, test
# harnesses), the pulse-wrapper.sh bootstrap has NOT run. Guard each bare var
# used across this module's functions so set -u does not abort them.
# The :=default form sets the var only when unset or empty; pre-existing values
# from the orchestrator bootstrap are preserved.
: "${LOGFILE:=${HOME}/.aidevops/logs/pulse.log}"
: "${STOP_FLAG:=${HOME}/.aidevops/logs/pulse-session.stop}"
: "${PULSE_MERGE_BATCH_LIMIT:=50}"
: "${PULSE_MERGE_CLOSE_CONFLICTING:=true}"

if [[ -f "${BASH_SOURCE[0]%/*}/pulse-merge-dirty-queue.sh" ]]; then
	# shellcheck source=./pulse-merge-dirty-queue.sh
	source "${BASH_SOURCE[0]%/*}/pulse-merge-dirty-queue.sh"
fi

# Comma-delimited label pattern constant — avoids matching "origin:worker-takeover"
# when checking for "origin:worker" in comma-joined label strings. (t2449)
_OW_LABEL_PAT=",origin:worker,"

# Build issue API path from repo slug and issue number. Module-level helper
# avoids repeating the path literal across multiple function scopes.
_pm_issue_api() {
	local slug="$1"
	local issue_num="$2"
	printf 'repos/%s/issues/%s' "$slug" "$issue_num"
	return 0
}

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

# REST-safe PR list fields consumed by _process_single_ready_pr. Exact
# mergeability, active review state, and check status are enriched separately
# from bounded REST endpoints before any classification or write decision.
_pulse_merge_ready_pr_json_fields() {
	printf '%s' 'number,state,author,title,isDraft,labels,updatedAt,headRefOid,headRefName,baseRefName,createdAt'
	return 0
}

# Source shared claim-lifecycle helpers (t2429). The _release_interactive_claim_on_merge
# function was extracted to shared-claim-lifecycle.sh so that both pulse-merge.sh and
# full-loop-helper.sh can call it after a successful PR merge. SCRIPT_DIR may not be set
# when this module is sourced by pulse-wrapper.sh; resolve from BASH_SOURCE.
_PULSE_MERGE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./gh-closing-reference-lib.sh
source "${_PULSE_MERGE_DIR}/gh-closing-reference-lib.sh"
source "${_PULSE_MERGE_DIR}/shared-claim-lifecycle.sh"
# GH#39167: shared PR base resolver + wrong-base worker PR merge guard.
# shellcheck source=./shared-pr-base.sh
source "${_PULSE_MERGE_DIR}/shared-pr-base.sh"

# Final duplicate-implementation fence for live interactive issue owners.
# shellcheck source=interactive-claim-fence.sh
source "${_PULSE_MERGE_DIR}/interactive-claim-fence.sh"

# Source shared phase-filing helpers (t2740). auto_file_next_phase is called
# from _handle_post_merge_actions to auto-file the next phase child issue
# when a phase child PR merges for a parent-task issue.
source "${_PULSE_MERGE_DIR}/shared-phase-filing.sh"

# Source terminal dispatch-label cleanup (GH#24012). Close paths strip
# auto-dispatch and active status labels before closing resolved issues so
# stale closed issues cannot poison dispatch caches/candidate scans.
# shellcheck source=shared-dispatch-label-cleanup.sh
source "${_PULSE_MERGE_DIR}/shared-dispatch-label-cleanup.sh"

# Source shared supersession helpers (GH#24399). Merge-ready PRs that use a
# closing keyword against an issue already closed by a different merged PR are
# duplicate worker outputs and must be closed before any merge attempt.
# shellcheck source=pr-supersession-helper.sh
source "${_PULSE_MERGE_DIR}/pr-supersession-helper.sh"

# Targeted remediation for stale GitHub CLI HTTP cache entries that can make
# `gh pr merge` return a cached 401 even after live gh auth succeeds (GH#24656).
# shellcheck source=gh-merge-cache-remediation-lib.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via _PULSE_MERGE_DIR
source "${_PULSE_MERGE_DIR}/gh-merge-cache-remediation-lib.sh"

# shellcheck source=./release-lane-helper.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via _PULSE_MERGE_DIR
source "${_PULSE_MERGE_DIR}/release-lane-helper.sh"

# shellcheck source=./manual-release-hold-helper.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via _PULSE_MERGE_DIR
source "${_PULSE_MERGE_DIR}/manual-release-hold-helper.sh"

# GH#37955: Cloudron manifest version bumps require release authority.
# shellcheck source=./cloudron-release-merge-guard-lib.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via _PULSE_MERGE_DIR
source "${_PULSE_MERGE_DIR}/cloudron-release-merge-guard-lib.sh"

readonly _PM_PARENT_TASK_LABEL_NEEDLE=",parent-task,"

# Source author permission check helpers (GH#21426 — extracted to bring
# pulse-merge.sh below the 2000-line file-size-debt threshold).
# shellcheck source=./pulse-merge-author-checks.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via _PULSE_MERGE_DIR
source "${_PULSE_MERGE_DIR}/pulse-merge-author-checks.sh"

# Source PR gate checking functions (GH#21301 — extracted to bring
# pulse-merge.sh below the 1500-line file-size-debt threshold).
# shellcheck source=./pulse-merge-gates.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via _PULSE_MERGE_DIR
source "${_PULSE_MERGE_DIR}/pulse-merge-gates.sh"

# Source fail-closed Dependabot worker intake for bot PRs that cannot use the
# narrow automatic merge policy or the linked worker-issue feedback router.
# shellcheck source=./pulse-dependabot-intake.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via _PULSE_MERGE_DIR
source "${_PULSE_MERGE_DIR}/pulse-dependabot-intake.sh"

# Source merge processing helpers (GH#21301 — extracted to bring
# pulse-merge.sh below the 1500-line file-size-debt threshold).
# shellcheck source=./pulse-merge-process.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via _PULSE_MERGE_DIR
source "${_PULSE_MERGE_DIR}/pulse-merge-process.sh"

# shellcheck source=./pulse-merge-required-checks.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via _PULSE_MERGE_DIR
source "${_PULSE_MERGE_DIR}/pulse-merge-required-checks.sh"

# shellcheck source=./pulse-merge-ci-drift-ledger.sh
# shellcheck disable=SC1091
source "${_PULSE_MERGE_DIR}/pulse-merge-ci-drift-ledger.sh"

# GH#34312: return merged non-closing worker partials to the dispatch queue.
# shellcheck source=./pulse-merge-partial-continuation.sh
# shellcheck disable=SC1091
source "${_PULSE_MERGE_DIR}/pulse-merge-partial-continuation.sh"

# GH#36028: restore open worker drafts that older runners projected blocked.
# shellcheck source=./pulse-draft-checkpoint-unblock.sh
# shellcheck disable=SC1091
source "${_PULSE_MERGE_DIR}/pulse-draft-checkpoint-unblock.sh"

# GH#36112: supersede conflicting Pulse TODO handoffs instead of routing them.
# shellcheck source=./pulse-merge-todo-handoff.sh
# shellcheck disable=SC1091
source "${_PULSE_MERGE_DIR}/pulse-merge-todo-handoff.sh"

# GH#39645: route held runtime-pending PRs to a live interactive verifier.
# shellcheck source=./pulse-merge-runtime-pending-notice.sh
# shellcheck disable=SC1091
source "${_PULSE_MERGE_DIR}/pulse-merge-runtime-pending-notice.sh"

# _release_interactive_claim_on_merge is now provided by shared-claim-lifecycle.sh
# (sourced at the top of this module, t2429/GH#20067). The backward-compatible
# underscore-prefixed alias is defined there so all existing call sites
# (including _handle_post_merge_actions below) continue to work unchanged.

#######################################
# Decide whether review routing must be deferred (GH#40691).
# Returns 0 (defer) when the linked issue carries a live interactive claim or
# every blocking CHANGES_REQUESTED review was submitted against an older head.
# Returns 1 when routing may continue. Fails open on unavailable evidence: the
# finalizer re-checks ownership before every destructive write.
# Args: $1=pr_number, $2=repo_slug, $3=linked_issue, $4=active_requests_json
#######################################
_review_routing_deferred_for_owner_or_head() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local active_requests="$4"
	local head_oid=""

	if [[ "$linked_issue" =~ ^[1-9][0-9]*$ ]] \
		&& declare -F _feedback_route_owner_allows >/dev/null 2>&1 \
		&& ! _feedback_route_owner_allows "$linked_issue" "$repo_slug"; then
		echo "[pulse-wrapper] Merge pass: review routing deferred: linked issue interactively claimed or ownership could not be verified (PR #${pr_number} in ${repo_slug}, issue #${linked_issue})" >>"$LOGFILE"
		return 0
	fi

	printf '%s\n' "$active_requests" | jq -e 'length > 0 and all(.[]; (.commit_id // "") != "")' >/dev/null 2>&1 || return 1
	head_oid=$(gh_pr_view "$pr_number" --repo "$repo_slug" --json headRefOid --jq '.headRefOid // ""' 2>/dev/null) || return 1
	[[ "$head_oid" =~ ^[0-9a-fA-F]{40}$ ]] || return 1
	if printf '%s\n' "$active_requests" | jq -e --arg head "$head_oid" \
		'all(.[]; .commit_id != $head)' >/dev/null 2>&1; then
		echo "[pulse-wrapper] Merge pass: review routing deferred: blocking review predates head (PR #${pr_number} in ${repo_slug})" >>"$LOGFILE"
		return 0
	fi
	return 1
}

#######################################
# Handle terminal CHANGES_REQUESTED review state for a PR.
#
# Security invariant: this helper never marks a PR mergeable and never bypasses
# collaborator, maintainer, review-bot, or branch-protection gates. A blocking
# review either remains a skip/repair-route, or trusted-author CodeRabbit-only
# advisory dismissal clears the aggregate block before normal gates run.
#
# Returns 0 if the caller may keep evaluating merge gates.
# Returns 1 if the PR remains review-blocked. A converged remediation may also
# set review_gate_mode_dest_var=ci-repair-only for an explicit repair-only path.
# Args: $1=pr_number, $2=repo_slug, $3=pr_review, $4=linked_issue, $5=pr_labels (optional),
#       $6=dismissed_dest_var (optional), $7=review_gate_mode_dest_var (optional)
#######################################
_handle_changes_requested_review_gate() {
	local pr_number="$1"
	local repo_slug="$2"
	local pr_review="$3"
	local linked_issue="$4"
	local pr_labels="${5:-}"
	local dismissed_dest_var="${6:-}"
	local review_gate_mode_dest_var="${7:-}"
	local _cr_pr_labels=""
	local _changes_requested="${PULSE_REVIEW_DECISION_CHANGES_REQUESTED:-CHANGES_REQUESTED}"
	local _ci_repair_only="${PULSE_REVIEW_GATE_MODE_CI_REPAIR_ONLY:-ci-repair-only}"
	local _route_after_converged_body_review=0 review_route_rc=0

	if [[ -n "$dismissed_dest_var" && "$dismissed_dest_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
		printf -v "$dismissed_dest_var" '%s' "0"
	fi
	if [[ -n "$review_gate_mode_dest_var" && "$review_gate_mode_dest_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
		printf -v "$review_gate_mode_dest_var" '%s' "merge"
	fi

	[[ "$pr_review" == "$_changes_requested" ]] || return 0

	# Fetch labels once — reused by both the nits-ok check and the
	# worker-routing block below.
	_cr_pr_labels="$pr_labels"
	if [[ -z "$_cr_pr_labels" ]]; then
		if ! _cr_pr_labels=$(gh_pr_view "$pr_number" --repo "$repo_slug" \
			--json labels --jq '[.labels[].name] | join(",")' 2>/dev/null); then
			echo "[pulse-wrapper] Merge pass: skipping review routing for PR #${pr_number} in ${repo_slug} — current PR labels unavailable" >>"$LOGFILE"
			return 1
		fi
	fi

	local active_requests=""
	local _cr_label_list=",${_cr_pr_labels},"
	local review_helper="${AIDEVOPS_REVIEW_BOT_GATE_HELPER:-${_PULSE_MERGE_DIR}/review-bot-gate-helper.sh}"
	#aidevops:trust-boundary — aggregate bot decisions never authorize destructive routing.
	[[ "$_cr_label_list" != *",external-contributor,"* ]] || return 1
	active_requests=$(_review_feedback_active_change_requests "$pr_number" "$repo_slug") || return 75
	if ! printf '%s\n' "$active_requests" | jq -e 'any(.[];
		.user.type == "User" and (.author_association == "OWNER"
			or .author_association == "MEMBER" or .author_association == "COLLABORATOR"))' >/dev/null; then
		# Only exact known bot identities may be dismissed. Other untrusted reviews
		# remain blocked, but must not close the PR or rewrite its linked issue.
		bash "$review_helper" dismiss-advisory-coderabbit "$pr_number" "$repo_slug" >>"$LOGFILE" 2>&1 || return 75
		if [[ -n "$dismissed_dest_var" && "$dismissed_dest_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
			printf -v "$dismissed_dest_var" '%s' "1"
		fi
		return 0
	fi

	# A cosmetic override never clears a trusted human change request (t2179).
	[[ "$_cr_label_list" != *",coderabbit-nits-ok,"* ]] || return 1

	# Optional policy override (GH#26535): by default CHANGES_REQUESTED worker
	# PRs keep the historical fast-routing behaviour below. Operators who prefer
	# preserving the PR/review context can opt in to a remediation-first cycle.
	if _pulse_merge_changes_requested_thread_remediation_first_enabled \
		&& [[ ( -n "${_OW_LABEL_PAT:-}" && "$_cr_label_list" == *"${_OW_LABEL_PAT:-}"* ) \
			|| "$_cr_label_list" == *",origin:worker-takeover,"* ]] \
		&& [[ "$_cr_label_list" != *",external-contributor,"* ]] \
		&& [[ "$_cr_label_list" != *",no-takeover,"* ]] \
		&& [[ "$_cr_label_list" != *",review-routed-to-issue,"* ]] \
		&& _pulse_merge_dispatch_review_thread_remediation "$pr_number" "$repo_slug" "after CHANGES_REQUESTED review gate"; then
		if [[ "$_PULSE_MERGE_REMEDIATION_OUTCOME" == "$PULSE_REVIEW_REMEDIATION_DEFERRED" ]]; then
			echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — reviewDecision=CHANGES_REQUESTED; response remediation already active/deferred, preserving PR" >>"$LOGFILE"
		elif [[ "$_PULSE_MERGE_REMEDIATION_OUTCOME" == "converged" ]]; then
			if declare -F _review_feedback_has_trusted_body_change_request >/dev/null 2>&1 \
				&& _review_feedback_has_trusted_body_change_request "$pr_number" "$repo_slug"; then
				_route_after_converged_body_review=1
				echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — review-thread remediation converged while a trusted human top-level CHANGES_REQUESTED body remains; applying the existing trust-gated fix-worker route" >>"$LOGFILE"
			else
				if [[ -n "$review_gate_mode_dest_var" && "$review_gate_mode_dest_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
					printf -v "$review_gate_mode_dest_var" '%s' "$_ci_repair_only"
				fi
				echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — reviewDecision=CHANGES_REQUESTED; no matching unresolved thread or trusted human top-level review body remained after refresh, preserving the review block while allowing trust-gated CI repair evaluation" >>"$LOGFILE"
			fi
		elif [[ "$_PULSE_MERGE_REMEDIATION_OUTCOME" == "maintainer_attention" ]]; then
			echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — reviewDecision=CHANGES_REQUESTED; terminal review-thread maintainer attention pending, preserving PR" >>"$LOGFILE"
		elif [[ "$_PULSE_MERGE_REMEDIATION_OUTCOME" == "$PULSE_REVIEW_REMEDIATION_REPEAT_EXHAUSTED" ]]; then
			echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — same unresolved thread fingerprint exhausted bounded response remediation; applying the existing trust-gated fix-worker route" >>"$LOGFILE"
		else
			echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — reviewDecision=CHANGES_REQUESTED; review-thread remediation queued" >>"$LOGFILE"
		fi
		[[ "$_PULSE_MERGE_REMEDIATION_OUTCOME" == "$PULSE_REVIEW_REMEDIATION_REPEAT_EXHAUSTED" \
			|| "$_route_after_converged_body_review" -eq 1 ]] || return 1
	fi

	# GH#40691: destructive routing only; claimed issue or newer head awaiting re-review preserves the PR.
	_review_routing_deferred_for_owner_or_head "$pr_number" "$repo_slug" "$linked_issue" "$active_requests" && return 1
	# Remediation unavailable or not dispatched: route worker PRs to fix dispatch (t2203).
	_route_pr_to_fix_worker "$pr_number" "$repo_slug" "$linked_issue" "review" "$_cr_pr_labels" || review_route_rc=$?
	if [[ "$review_route_rc" -eq "${PULSE_FEEDBACK_ROUTE_DEFERRED_RC:-75}" ]]; then
		echo "[pulse-wrapper] Merge pass: review feedback finalization deferred for PR #${pr_number} in ${repo_slug}; preserving retryable route state" >>"$LOGFILE"
	elif [[ "$review_route_rc" -eq "${PULSE_FEEDBACK_ROUTE_MAINTAINER_RC:-76}" ]]; then
		echo "[pulse-wrapper] Merge pass: review feedback finalization for PR #${pr_number} in ${repo_slug} requires maintainer review" >>"$LOGFILE"
	fi
	echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — reviewDecision=CHANGES_REQUESTED" >>"$LOGFILE"
	return 1
}

#######################################
# Run all merge-eligibility or repair-authority gate checks for a single PR.
# Returns 0 if all gates for the requested mode pass. Only merge mode permits
# the caller to proceed toward merge; repair-only modes must return after repair.
# Returns 1 if any gate fails (PR should be skipped).
# Args: $1=pr_number, $2=repo_slug, $3=pr_author, $4=pr_review, $5=linked_issue,
#       $6=pr_labels (optional), $7=expected_head_sha (optional),
#       $8=review_gate_mode (optional: merge|ci-rebase-only|ci-repair-only)
#######################################
_pm_gate_review_mode() {
	local pr_number="$1" repo_slug="$2" pr_review="$3" linked_issue="$4" pr_labels="$5"
	local review_gate_mode="$6" changes_requested="$7" ci_rebase_only="$8" ci_repair_only="$9"
	case "$review_gate_mode" in
	merge)
		_handle_changes_requested_review_gate "$pr_number" "$repo_slug" "$pr_review" "$linked_issue" "$pr_labels" || return 1
		;;
	"$ci_rebase_only" | "$ci_repair_only")
		if [[ "$pr_review" != "$changes_requested" ]]; then
			echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — ${review_gate_mode} review mode requires CHANGES_REQUESTED" >>"$LOGFILE"
			return 1
		fi
		;;
	*)
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — unknown review gate mode ${review_gate_mode}" >>"$LOGFILE"
		return 1
		;;
	esac
	return 0
}

_pm_gate_author_trust() {
	local pr_number="$1" repo_slug="$2" pr_author="$3" expected_head_sha="$4"
	local trusted_dest="$5" permission_dest="$6" author_collab_rc=0 permission="" trusted=0
	if _pulse_is_trusted_issue_sync_pr "$pr_number" "$repo_slug" "$expected_head_sha"; then
		trusted=1
		permission="write"
		echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — author ${pr_author} is trusted repository-generated Issue Sync automation, proceeding" >>"$LOGFILE"
	else
		_is_collaborator_author "$pr_author" "$repo_slug"
		author_collab_rc=$?
		permission="${_PULSE_AUTHOR_PERMISSION_VALUE:-}"
	fi
	printf -v "$trusted_dest" '%s' "$trusted"
	printf -v "$permission_dest" '%s' "$permission"
	if [[ "$trusted" -eq 0 && "$author_collab_rc" -eq 2 ]]; then
		[[ "${DRY_RUN:-0}" == "1" ]] || check_permission_failure_pr "$pr_number" "$repo_slug" "$pr_author" "${_PULSE_AUTHOR_PERMISSION_HTTP:-unknown}" "${_PULSE_AUTHOR_PERMISSION_REASON:-unknown}" || true
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — permission check failed for author ${pr_author} (HTTP ${_PULSE_AUTHOR_PERMISSION_HTTP:-unknown}, reason ${_PULSE_AUTHOR_PERMISSION_REASON:-unknown})" >>"$LOGFILE"
		return 1
	fi
	if [[ "$trusted" -eq 0 && "$author_collab_rc" -ne 0 ]]; then
		if _is_trusted_dependabot_update_pr "$pr_number" "$repo_slug" "$pr_author" "$expected_head_sha"; then
			# #aidevops:trust-boundary — verified provenance and dependency
			# allowlisting establish authenticity, not collaborator authority.
			# Dependabot remains external and may proceed only with independent,
			# current-head maintainer approval. A policy-only hold still enters the
			# Dependabot lifecycle router so existing replacement work can converge
			# or a tightly scoped maintainer-briefed intake can be created.
			if _has_maintainer_crypto_approval "$pr_number" "$repo_slug" "$expected_head_sha"; then
				echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — verified Dependabot author ${pr_author} remains external but has current-head maintainer crypto-approval, proceeding" >>"$LOGFILE"
			else
				echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — verified Dependabot author ${pr_author} remains external and lacks current-head maintainer crypto-approval; entering lifecycle reconciliation" >>"$LOGFILE"
				_pm_gate_route_ineligible_author "$pr_number" "$repo_slug" "$pr_author" "$expected_head_sha" "approval-required"
				return 1
			fi
		elif _has_maintainer_crypto_approval "$pr_number" "$repo_slug" "$expected_head_sha"; then
			echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — author ${pr_author} is not a collaborator but has maintainer crypto-approval, proceeding (t3063)" >>"$LOGFILE"
		else
			_pm_gate_route_ineligible_author "$pr_number" "$repo_slug" "$pr_author" "$expected_head_sha"
			return 1
		fi
	fi
	return 0
}

# Append a merge-pass log line at most once per PR head, so stable skips of
# bot PRs stay visible without repeating every cycle (GH#39280).
_pm_log_once_per_head() {
	local pr_number="$1" repo_slug="$2" head_sha="$3" kind="$4" message="$5"
	local state_dir="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/pulse-merge-log-once"
	local repo_key="${repo_slug//[^a-zA-Z0-9_.-]/-}" state_file="" previous=""
	state_file="${state_dir}/${kind}-${repo_key}-${pr_number}"
	[[ -f "$state_file" ]] && previous=$(<"$state_file")
	[[ -n "$head_sha" && "$previous" == "$head_sha" ]] && return 0
	echo "$message" >>"$LOGFILE"
	mkdir -p "$state_dir" 2>/dev/null && printf '%s\n' "$head_sha" >"$state_file" 2>/dev/null
	return 0
}

# Route a configured non-Dependabot dependency bot (GH#39280). Returns 1 when
# the author is not a configured bot so the caller keeps its Dependabot path.
# #aidevops:trust-boundary — configuration plus exact-head authenticity only
# selects a repair route; merge still requires current-head maintainer
# crypto-approval (GH#17671 defence-in-depth unchanged).
_pm_gate_route_configured_dependency_bot() {
	local pr_number="$1" repo_slug="$2" pr_author="$3" expected_head_sha="$4"
	local bot_slug="" terminal_rc=0 intake_rc=0
	declare -F _trusted_dependency_bot_for_author >/dev/null 2>&1 || return 1
	bot_slug=$(_trusted_dependency_bot_for_author "$pr_author" "$repo_slug") || return 1
	_check_required_checks_has_terminal_failure "$repo_slug" "$pr_number" "$expected_head_sha" || terminal_rc=$?
	if [[ "$terminal_rc" -ne 0 ]]; then
		_pm_log_once_per_head "$pr_number" "$repo_slug" "$expected_head_sha" dependency-bot-wait \
			"[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — configured dependency bot ${bot_slug} remains external; no terminal required-check failure on head ${expected_head_sha:0:12} (rc=${terminal_rc}) and no current-head maintainer crypto-approval (GH#39280)"
		return 0
	fi
	_pulse_route_dependabot_pr_to_worker_issue "$pr_number" "$repo_slug" "$pr_author" "$expected_head_sha" "terminal-ci-failure" || intake_rc=$?
	if [[ "$intake_rc" -eq 0 ]]; then
		echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — authentic configured dependency bot ${bot_slug} PR has terminal CI failures; routed to worker intake (GH#39280)" >>"$LOGFILE"
		return 0
	fi
	_pm_log_once_per_head "$pr_number" "$repo_slug" "$expected_head_sha" dependency-bot-intake \
		"[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — configured dependency bot ${bot_slug} terminal CI failure not routed (intake rc=${intake_rc}) (GH#39280)"
	return 0
}

_pm_gate_route_ineligible_author() {
	local pr_number="$1" repo_slug="$2" pr_author="$3" expected_head_sha="$4" intake_rc=0
	local reason="${5:-policy-ineligible}"
	if [[ "$reason" == "policy-ineligible" ]] &&
		_pm_gate_route_configured_dependency_bot "$pr_number" "$repo_slug" "$pr_author" "$expected_head_sha"; then
		return 0
	fi
	_pulse_route_dependabot_pr_to_worker_issue "$pr_number" "$repo_slug" "$pr_author" "$expected_head_sha" "$reason" || intake_rc=$?
	case "$intake_rc" in
	0) echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — authentic Dependabot PR requires ${reason}; routed to worker intake (GH#30351)" >>"$LOGFILE" ;;
	3) echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — authentic Dependabot PR has an explicit maintainer-review hold; preserving it without worker intake (GH#30389)" >>"$LOGFILE" ;;
	4)
		if [[ "${DRY_RUN:-0}" == "1" ]]; then
			echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — would close superseded Dependabot source after verified replacement PR #${_PULSE_DEPENDABOT_SUPERSEDING_PR:-unknown} (GH#30478)" >>"$LOGFILE"
		else
			echo "[pulse-wrapper] Merge pass: closed superseded Dependabot source PR #${pr_number} in ${repo_slug} after verified replacement PR #${_PULSE_DEPENDABOT_SUPERSEDING_PR:-unknown} (GH#30478)" >>"$LOGFILE"
		fi
		;;
	5) echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — exact-head Dependabot source contains non-Dependabot commit authorship; actionable maintainer hold applied" >>"$LOGFILE" ;;
	6) echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — completed Dependabot intake lacks verified replacement evidence; preserving source without duplicate intake" >>"$LOGFILE" ;;
	*)
		case "$pr_author" in
		app/* | *\[bot\])
			_pm_log_once_per_head "$pr_number" "$repo_slug" "$expected_head_sha" untrusted-bot \
				"[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — author ${pr_author} is not a collaborator; bot is not listed in repos.json trusted_dependency_bots (GH#39280)"
			;;
		*) echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — author ${pr_author} is not a collaborator" >>"$LOGFILE" ;;
		esac
		;;
	esac
	return 0
}

_pm_gate_repository_and_issue() {
	local pr_number="$1" repo_slug="$2" linked_issue="$3" expected_head_sha="$4" trusted_issue_sync="$5"
	local issue_labels="" pr_labels_for_ext="" ext_linked_for_log="" li_api=""
	if check_pr_modifies_workflows "$pr_number" "$repo_slug" 2>/dev/null && ! check_gh_workflow_scope 2>/dev/null; then
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — modifies workflow files but token lacks workflow scope" >>"$LOGFILE"
		return 1
	fi
	if [[ -n "$linked_issue" ]]; then
		li_api=$(_pm_issue_api "$repo_slug" "$linked_issue")
		issue_labels=$(gh api "$li_api" --jq '[.labels[].name] | join(",")' 2>/dev/null) || issue_labels=""
		if [[ "$issue_labels" == *"needs-maintainer-review"* ]]; then
			echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — linked issue #${linked_issue} has needs-maintainer-review" >>"$LOGFILE"
			return 1
		fi
	fi
	pr_labels_for_ext=$(gh_pr_view "$pr_number" --repo "$repo_slug" --json labels --jq '[.labels[].name] | join(",")' 2>/dev/null) || pr_labels_for_ext=""
	if [[ "$trusted_issue_sync" -eq 0 && "$pr_labels_for_ext" == *"external-contributor"* ]]; then
		_external_pr_has_linked_issue "$pr_number" "$repo_slug" || {
			echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — external-contributor PR has no linked issue (t1958)" >>"$LOGFILE"
			return 1
		}
		if ! _external_pr_linked_issue_crypto_approved "$pr_number" "$repo_slug"; then
			ext_linked_for_log=$(_extract_linked_issue "$pr_number" "$repo_slug" 2>/dev/null) || ext_linked_for_log="unknown"
			echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — external-contributor PR linked issue #${ext_linked_for_log} lacks crypto approval (t1958)" >>"$LOGFILE"
			return 1
		fi
		_external_pr_current_head_crypto_approved "$pr_number" "$repo_slug" "$expected_head_sha" || {
			echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — external-contributor PR lacks V2 crypto approval for current head" >>"$LOGFILE"
			return 1
		}
	fi
	return 0
}

_pm_gate_origin_authority() {
	local pr_number="$1" repo_slug="$2" linked_issue="$3" pr_author="$4"
	local trusted_issue_sync="$5" author_permission="$6" info_json="" labels_str="" is_draft="false"
	local hold_issue="$3" pr_body="" hold_released=0
	info_json=$(AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 gh_pr_view "$pr_number" --repo "$repo_slug" --json labels,isDraft,autoMergeRequest,headRefName,body 2>/dev/null) || info_json=""
	# #aidevops:trust-boundary — holds apply to every origin, including takeover.
	if ! printf '%s' "$info_json" | jq -e '(.isDraft | type) == "boolean" and (.labels | type) == "array"' >/dev/null 2>&1; then
		return 1
	fi
	labels_str=$(printf '%s' "$info_json" | jq -r '[.labels[].name] | join(",")' 2>/dev/null) || labels_str=""
	is_draft=$(printf '%s' "$info_json" | jq -r '.isDraft // false' 2>/dev/null) || is_draft="false"
	if [[ "$is_draft" == false ]] && _feedback_route_labels_include "$labels_str" hold-for-review; then
		# t19286: a closed-issue hold whose issue another merged PR closed is
		# superseded work, not a maintainer question. t19288: For #N recovery
		# and takeover PRs have no closing target; their one explicit work
		# issue is the proof target only, and the hold receipt must name it.
		if declare -F _feedback_route_close_superseded_closed_issue_hold >/dev/null 2>&1; then
			if [[ -z "$hold_issue" ]]; then
				pr_body=$(printf '%s' "$info_json" | jq -r '.body // ""' 2>/dev/null) || pr_body=""
				hold_issue=$(_extract_pr_work_issue "$pr_number" "$repo_slug" explicit "$pr_body" 2>/dev/null) || hold_issue=""
			fi
			_feedback_route_close_superseded_closed_issue_hold "$pr_number" "$repo_slug" "$hold_issue" && return 1
		fi
		# Recheck on the next merge pass after any verified recovery.
		if declare -F _feedback_route_release_projection_hold >/dev/null 2>&1 \
			&& _feedback_route_release_projection_hold "$pr_number" "$repo_slug"; then
			hold_released=1
		fi
		# GH#39645: route a liftable runtime-pending hold to a live verifier;
		# t19244: a red head of one goes to in-place CI repair instead.
		if declare -F _pmrp_route_held_pr >/dev/null 2>&1; then
			_pmrp_route_held_pr "$pr_number" "$repo_slug" "$linked_issue" "$labels_str" || true
		fi
	fi
	if [[ "$is_draft" == "true" || ",${labels_str}," == *",hold-for-review,"* ]]; then
		local stop_rc=0
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — PR is draft or has hold-for-review" >>"$LOGFILE"
		# #aidevops:trust-boundary — selection must revoke an already armed merge.
		# Do not invoke the draft fallback for PRs without a native request.
		if [[ "${DRY_RUN:-0}" != "1" ]] && printf '%s' "$info_json" | jq -e '.autoMergeRequest | type == "object"' >/dev/null; then
			_stop_external_native_auto_merge "$pr_number" "$repo_slug" \
				"PR is draft or has hold-for-review" || stop_rc=$?
			if [[ "$stop_rc" -ne 0 && "$stop_rc" -ne 2 ]]; then
				echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — native auto-merge hold failed; manual intervention required" >>"$LOGFILE"
			fi
		fi
		# GH#39158: stale origin:interactive drafts are handed to workers.
		if [[ "${DRY_RUN:-0}" != "1" && "$is_draft" == "true" && ",${labels_str}," == *",origin:interactive,"* ]] \
			&& declare -F _interactive_draft_pr_try_handover >/dev/null 2>&1; then
			_interactive_draft_pr_try_handover "$pr_number" "$repo_slug" "$labels_str" || true
		fi
		# GH#42018: memoize unchanged non-draft hold-for-review skips once any
		# armed native auto-merge is cleared and no hold was just released.
		if [[ "${DRY_RUN:-0}" != "1" && "$is_draft" == "false" && "$hold_released" -eq 0 ]] \
			&& [[ "$stop_rc" -eq 0 || "$stop_rc" -eq 2 ]] \
			&& declare -F _pmp_record_hold_for_review_verdict >/dev/null 2>&1; then
			_pmp_record_hold_for_review_verdict "$repo_slug" "$pr_number"
		fi
		_PMP_HUMAN_GATED=1 # GH#38248: live draft/hold read
		return 1
	fi
	# #aidevops:trust-boundary — GH#38042; a missing module fails closed.
	declare -F _pm_gate_unlabeled_worker_branch >/dev/null 2>&1 || return 1
	_pm_gate_unlabeled_worker_branch "$pr_number" "$repo_slug" "$pr_author" "$labels_str" "$info_json" || return 1
	if [[ "$labels_str" == *"origin:interactive"* ]]; then
		_check_interactive_pr_gates "$pr_number" "$repo_slug" "$labels_str" "$is_draft" || return 1
	fi
	if [[ -n "${_OW_LABEL_PAT:-}" && ",${labels_str}," == *"${_OW_LABEL_PAT:-}"* && "$trusted_issue_sync" -eq 0 ]]; then
		_attempt_worker_briefed_auto_merge "$pr_number" "$repo_slug" "$labels_str" "$is_draft" "$linked_issue" "$author_permission" "$pr_author" || return 1
	elif [[ "$trusted_issue_sync" -eq 1 ]]; then
		# GH#33955: generated-TODO trust replaces only linked-issue authority.
		# Maintainer opt-outs that the worker path enforces still apply.
		echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — exact-head Issue Sync trust satisfies worker authority without a linked issue" >>"$LOGFILE"
	fi
	return 0
}

_pm_gate_review_bot() {
	local pr_number="$1" repo_slug="$2" pr_author="$3" expected_head_sha="$4"
	local rbg_helper="${AGENTS_DIR:-$HOME/.aidevops/agents}/scripts/review-bot-gate-helper.sh"
	local rbg_observed_at="" rbg_result="" rbg_status=""
	[[ -f "$rbg_helper" ]] || return 0
	if _is_trusted_dependabot_update_pr "$pr_number" "$repo_slug" "$pr_author" "$expected_head_sha"; then
		rbg_observed_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || return 1
		_PULSE_REVIEW_GATE_EVIDENCE=$(jq -nc --arg schema "$PULSE_REVIEW_EVIDENCE_SCHEMA" --arg repo "$repo_slug" --arg pr "$pr_number" --arg head "$expected_head_sha" --arg author "$pr_author" --arg observed_at "$rbg_observed_at" \
			'{schema:$schema,repo:$repo,pr:$pr,head_sha:$head,status:"SKIP_TRUSTED_DEPENDABOT",author:{login:$author,association:"BOT",class:"trusted-bot"},permitted:true,reason:"trusted_dependabot_policy",state:"pass",merge_gate:"clear",exit_code:0,observed_at:$observed_at}')
		echo "[pulse-wrapper] Review bot gate: SKIP for trusted Dependabot dependency update PR #${pr_number} in ${repo_slug} (GH#24473)" >>"$LOGFILE"
		return 0
	fi
	rbg_result=$(bash "$rbg_helper" status-json "$pr_number" "$repo_slug" 2>/dev/null) || rbg_result=""
	rbg_status=$(jq -r --arg unknown "$PULSE_UNKNOWN_STATE" '.status // $unknown' <<<"$rbg_result" 2>/dev/null) || rbg_status="$PULSE_UNKNOWN_STATE"
	# #aidevops:trust-boundary — only exact-head permitted evidence can pass.
	if jq -e --arg schema "$PULSE_REVIEW_EVIDENCE_SCHEMA" --arg repo "$repo_slug" --arg pr "$pr_number" --arg head "$expected_head_sha" '
		.schema == $schema and .repo == $repo and (.pr | tostring) == $pr
		and .head_sha == $head and .permitted == true
		and .state == "pass" and .merge_gate == "clear"
	' <<<"$rbg_result" >/dev/null 2>&1; then
		rbg_observed_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || return 1
		_PULSE_REVIEW_GATE_EVIDENCE=$(jq -cS --arg observed_at "$rbg_observed_at" '.observed_at = $observed_at' <<<"$rbg_result") || return 1
		echo "[pulse-wrapper] Review bot gate: ${rbg_status} for PR #${pr_number} in ${repo_slug} (typed current-head evidence)" >>"$LOGFILE"
		return 0
	fi
	echo "[pulse-wrapper] Review bot gate: ${rbg_status:-${PULSE_UNKNOWN_STATE}} for PR #${pr_number} in ${repo_slug} — missing or unpermitted current-head evidence; skipping merge" >>"$LOGFILE"
	# Recovery only requests review; this invocation must still refuse merge.
	_pulse_recover_external_review "$pr_number" "$repo_slug" "$pr_author" "$expected_head_sha" "$rbg_result" "$rbg_helper" || true
	return 1
}

_check_pr_merge_gates() {
	local pr_number="$1" repo_slug="$2" pr_author="$3" pr_review="$4" linked_issue="$5"
	local pr_labels="${6:-}" expected_head_sha="${7:-}" review_gate_mode="${8:-merge}"
	local changes_requested="${PULSE_REVIEW_DECISION_CHANGES_REQUESTED:-CHANGES_REQUESTED}"
	local ci_rebase_only="${PULSE_REVIEW_GATE_MODE_CI_REBASE_ONLY:-ci-rebase-only}"
	local ci_repair_only="${PULSE_REVIEW_GATE_MODE_CI_REPAIR_ONLY:-ci-repair-only}"
	local trusted_issue_sync=0 author_permission=""
	_PULSE_REVIEW_GATE_EVIDENCE=""
	# Association is not closure authority. Keep this fallback local to the
	# gates so partial deliveries never reach post-merge issue closing.
	if [[ -z "$linked_issue" && ",${pr_labels}," == *",origin:worker,"* ]]; then
		linked_issue=$(_extract_pr_work_issue "$pr_number" "$repo_slug" explicit) || return 1
	fi
	if [[ -n "$linked_issue" ]] && _interactive_claim_fence_blocks_merge "$linked_issue" "$repo_slug" "$expected_head_sha"; then
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — linked issue #${linked_issue} has a live interactive owner with different unmerged work (GH#30274)" >>"$LOGFILE"
		return 1
	fi
	_pm_gate_review_mode "$pr_number" "$repo_slug" "$pr_review" "$linked_issue" "$pr_labels" \
		"$review_gate_mode" "$changes_requested" "$ci_rebase_only" "$ci_repair_only" || return 1
	_pm_gate_author_trust "$pr_number" "$repo_slug" "$pr_author" "$expected_head_sha" \
		trusted_issue_sync author_permission || return 1
	_pm_gate_repository_and_issue "$pr_number" "$repo_slug" "$linked_issue" "$expected_head_sha" "$trusted_issue_sync" || return 1
	_pm_gate_origin_authority "$pr_number" "$repo_slug" "$linked_issue" "$pr_author" \
		"$trusted_issue_sync" "$author_permission" || return 1
	# Creation wrappers are not final authority. Check before merge or repair,
	# but only route feedback after the existing author/issue trust gates pass.
	local closure_json="" closure_reason=""
	if ! closure_json=$(AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 gh_pr_view "$pr_number" --repo "$repo_slug" --json body,closingIssuesReferences 2>/dev/null); then
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — closing-reference metadata unavailable" >>"$LOGFILE"
		return 1
	fi
	if ! closure_reason=$(_gh_pr_merge_closure_check "$closure_json" "$repo_slug"); then
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — ${closure_reason}" >>"$LOGFILE"
		if ! _gh_pr_repair_merge_closure "$pr_number" "$repo_slug" "$closure_json"; then
			_route_pr_to_fix_worker "$pr_number" "$repo_slug" "$linked_issue" "review" "$pr_labels" || true
		fi
		return 1
	fi
	if [[ "$review_gate_mode" == "$ci_rebase_only" ]]; then
		echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} passed non-review trust gates for ${review_gate_mode} evaluation; CHANGES_REQUESTED remains blocking" >>"$LOGFILE"
		return 0
	fi
	[[ "$review_gate_mode" != "$ci_repair_only" ]] || echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} passed non-review trust gates for ${review_gate_mode} evaluation; requiring current-head review-bot evidence before CI repair" >>"$LOGFILE"
	_pm_gate_review_bot "$pr_number" "$repo_slug" "$pr_author" "$expected_head_sha"
	return $?
}

#######################################
# Refresh typed review evidence at the final merge boundary.
#
# #aidevops:trust-boundary — evidence captured by the upstream gate can become
# stale while Pulse posts reviews, updates branches, or attempts another merge
# path. Re-run the read-only helper for the exact current head before each merge
# call. Trusted Dependabot uses its dedicated live policy verifier instead.
# Args: $1=PR number, $2=repo slug, $3=expected head SHA
# Returns: 0=current evidence refreshed (or status-only fallback), 1=blocked
#######################################
_pulse_merge_refresh_review_gate_evidence() {
	local pr_number="$1"
	local repo_slug="$2"
	local expected_head_sha="$3"
	local current_evidence="${_PULSE_REVIEW_GATE_EVIDENCE:-}"
	local rbg_helper="${AGENTS_DIR:-$HOME/.aidevops/agents}/scripts/review-bot-gate-helper.sh"
	local refreshed_evidence="" evidence_status="" dependabot_author="" evidence_observed_at=""

	if jq -e --arg schema "$PULSE_REVIEW_EVIDENCE_SCHEMA" --arg repo "$repo_slug" --arg pr "$pr_number" --arg head "$expected_head_sha" '
		.schema == $schema
		and .repo == $repo and (.pr | tostring) == $pr and .head_sha == $head
		and .status == "SKIP_TRUSTED_DEPENDABOT" and .permitted == true
	' <<<"$current_evidence" >/dev/null 2>&1; then
		dependabot_author=$(jq -r '.author.login // ""' <<<"$current_evidence" 2>/dev/null) || dependabot_author=""
		if [[ -n "$dependabot_author" ]] && _is_trusted_dependabot_update_pr "$pr_number" "$repo_slug" "$dependabot_author" "$expected_head_sha"; then
			evidence_observed_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || return 1
			_PULSE_REVIEW_GATE_EVIDENCE=$(jq -cS --arg observed_at "$evidence_observed_at" '.observed_at = $observed_at' <<<"$current_evidence") || return 1
			return 0
		fi
		_PULSE_REVIEW_GATE_EVIDENCE=""
		return 1
	fi

	_PULSE_REVIEW_GATE_EVIDENCE=""
	if [[ ! -f "$rbg_helper" ]]; then
		return 0
	fi
	refreshed_evidence=$(bash "$rbg_helper" status-json "$pr_number" "$repo_slug" 2>/dev/null) || refreshed_evidence=""
	if ! _pmrc_review_evidence_permits_advisory "$refreshed_evidence" "$repo_slug" "$pr_number" "$expected_head_sha"; then
		evidence_status=$(jq -r --arg unknown "$PULSE_UNKNOWN_STATE" '.status // $unknown' <<<"$refreshed_evidence" 2>/dev/null) || evidence_status="$PULSE_UNKNOWN_STATE"
		echo "[pulse-merge] final trust gate: current-head review evidence is ${evidence_status:-${PULSE_UNKNOWN_STATE}} or unpermitted for PR #${pr_number} in ${repo_slug} — merge blocked" >>"$LOGFILE"
		return 1
	fi
	evidence_observed_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || return 1
	_PULSE_REVIEW_GATE_EVIDENCE=$(jq -cS --arg observed_at "$evidence_observed_at" '.observed_at = $observed_at' <<<"$refreshed_evidence") || {
		_PULSE_REVIEW_GATE_EVIDENCE=""
		return 1
	}
	return 0
}

#######################################
# Run the full-loop prospective TODO guard against the live base tip (GH#38703).
#
# Pulse merges must not land a head that duplicates TODO task IDs or ref:GH#
# mappings already on the base branch. The guard runs in its own process so
# full-loop globals cannot leak into the pulse cycle; it fails closed.
# Args: $1=PR number, $2=repo slug, $3=expected head SHA
# Returns: 0=no duplicate mappings, 1=blocked or indeterminate
#######################################
_pulse_merge_prospective_todo_gate() {
	local pr_number="$1"
	local repo_slug="$2"
	local expected_head_sha="$3"
	local helper="${_PULSE_MERGE_DIR}/full-loop-helper.sh"
	local guard_timeout="${AIDEVOPS_PULSE_PROSPECTIVE_TODO_TIMEOUT:-300}"
	[[ "$guard_timeout" =~ ^[1-9][0-9]*$ ]] || guard_timeout=300
	if [[ ! -f "$helper" ]]; then
		echo "[pulse-merge] Merge blocked for PR #${pr_number} in ${repo_slug}: prospective TODO guard helper is missing" >>"${LOGFILE:-/dev/null}"
		return 1
	fi
	if ! timeout_sec "$guard_timeout" bash "$helper" prospective-todo-guard \
		"$pr_number" "$repo_slug" "$expected_head_sha" >>"${LOGFILE:-/dev/null}" 2>&1; then
		echo "[pulse-merge] Merge blocked for PR #${pr_number} in ${repo_slug}: prospective TODO guard failed against the live base tip (GH#38703)" >>"${LOGFILE:-/dev/null}"
		return 1
	fi
	return 0
}

#######################################
# Revalidate all final merge authority and current-head evidence.
#
# #aidevops:trust-boundary — invoke this immediately before every native,
# admin, or direct merge call. Preparatory writes and failed merge attempts can
# race with external content/head changes; cached gate state is not authority.
# Args: $1=PR number, $2=repo slug, $3=expected head SHA
# Returns: 0=final snapshot authorized, 1=blocked
#######################################
_pulse_merge_final_trust_gate() {
	local pr_number="$1"
	local repo_slug="$2"
	local expected_head_sha="$3"
	local trust_gate_start=0 trust_gate_rc=0
	[[ -n "${timing_prefix:-}" ]] && trust_gate_start=$(_pmp_now_epoch)
	_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND=""
	_PULSE_MERGE_PREFLIGHT_BLOCKING_CHECKS_JSON="[]"
	if ! _pulse_merge_admin_safety_check "$pr_number" "$repo_slug" "$expected_head_sha"; then
		_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_MERGE_AUTHORITY"
		trust_gate_rc=1
	elif ! _pulse_merge_refresh_review_gate_evidence "$pr_number" "$repo_slug" "$expected_head_sha"; then
		_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_REVIEW_GATE"
		trust_gate_rc=1
	# GH#36922: re-run the worker-briefed verdict pinned to the exact head being
	# merged, so a planning-checkpoint classification of another head is void.
	elif declare -F worker_briefed_trust_verdict >/dev/null 2>&1 \
		&& ! WORKER_BRIEFED_EXPECTED_HEAD="$expected_head_sha" \
			worker_briefed_trust_verdict "$pr_number" "$repo_slug" >/dev/null; then
		_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_MERGE_AUTHORITY"
		trust_gate_rc=1
	elif ! _pulse_merge_preflight_snapshot_gate "$repo_slug" "$pr_number" "$expected_head_sha"; then
		trust_gate_rc=1
	# GH#38703: last and most expensive; only reached once every cheaper gate passes.
	elif ! _pulse_merge_prospective_todo_gate "$pr_number" "$repo_slug" "$expected_head_sha"; then
		_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_PROSPECTIVE_TODO"
		trust_gate_rc=1
	fi
	# Time every native/admin/direct invocation, including blocked gates and retries.
	[[ -n "${timing_prefix:-}" ]] && _pmp_add_elapsed_seconds "${timing_prefix}trust_gate_s" "$trust_gate_start"
	return "$trust_gate_rc"
}

# Merged-PR closing comment build and upsert (GH#38257).
# shellcheck source=./pulse-merge-pr-closeout.sh
# shellcheck disable=SC1091  # sibling library resolved through _PULSE_MERGE_DIR
source "${_PULSE_MERGE_DIR}/pulse-merge-pr-closeout.sh"

# Linked-issue closeout is kept separate from PR comment reconciliation above.
# shellcheck source=./pulse-merge-issue-closeout.sh
# shellcheck disable=SC1091  # sibling library resolved through _PULSE_MERGE_DIR
source "${_PULSE_MERGE_DIR}/pulse-merge-issue-closeout.sh"

_handle_post_merge_actions() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local merge_summary="$4"
	local pr_labels="${5:-}"
	local pr_base_ref_name="${6:-main}"
	local labels_supplied=0
	local _parent_task_guard=0 _linked_labels=""
	[[ $# -ge 5 ]] && labels_supplied=1

	local closing_comment
	closing_comment=$(_pm_build_closing_comment "$pr_number" "$repo_slug" \
		"$linked_issue" "$merge_summary" "$pr_base_ref_name")

	# Upsert one canonical PR closeout across concurrent runner accounts. Linked
	# PR conversation locks are not owned by worker lifecycle cleanup (GH#30280).
	_pm_upsert_pr_closing_comment "$pr_number" "$repo_slug" "$closing_comment"

	if [[ -n "$linked_issue" ]]; then
		_pm_close_primary_linked_issue "$pr_number" "$repo_slug" "$linked_issue" \
			"$closing_comment" "$labels_supplied"
		# GH#22964: close the original issue resolved by a superseded worker PR.
		_pm_close_superseded_original_issue "$pr_number" "$repo_slug" "$linked_issue" \
			"$closing_comment"
	fi

	# Post partial parent closeout if a For/Ref reference exists (GH#23937).
	_pm_handle_partial_parent_closeout "$pr_number" "$repo_slug" "$merge_summary" "$linked_issue"
	# GH#34312: a merged worker partial no longer owns its in-review target.
	if declare -F _pm_restore_partial_continuation >/dev/null 2>&1; then
		_pm_restore_partial_continuation "$pr_number" "$repo_slug" "$linked_issue" "$pr_labels" || true
	fi

	# Auto-release interactive claim if one exists for this issue (t2413).
	# Handles the "when a PR they opened merges" release trigger from AGENTS.md
	# so the agent does not have to remember to call release after every merge.
	_release_interactive_claim_on_merge "$pr_number" "$repo_slug" "$linked_issue"

	# Sequential phase auto-filing (t2740 — Gap C): when a phase child PR
	# merges and its linked child issue is closed, inspect the parent-task
	# issue's ## Phases section and auto-file the next phase. Only fires
	# when AIDEVOPS_SEQUENTIAL_PHASE_AUTOFILE=1. Best-effort — failures
	# are logged but do not block the merge completion path.
	if [[ -n "$linked_issue" && "${_parent_task_guard:-0}" -eq 0 ]]; then
		auto_file_next_phase "$linked_issue" "$repo_slug" || true
	fi

	_unblock_circuit_breaker_meta_pr "$linked_issue" "$repo_slug" "${_linked_labels:-}"

	declare -F invalidate_footprint_cache_for_issue >/dev/null 2>&1 && invalidate_footprint_cache_for_issue "${linked_issue:-}" || true
	return 0
}

#######################################
# Circuit-breaker meta-PR cleanup hook (t3076). When the merged PR's
# linked issue carries `circuit-breaker-meta`, delegate to the filer's
# unblock-on-merge subcommand: remove blocked-by:#<meta> from the
# original, clear NMR if no other breaker markers remain, post an
# unblock comment. Idempotent. Best-effort — failures never block
# the merge completion path.
#
# Args: $1=linked_issue, $2=repo_slug, $3=comma-padded labels CSV
# Returns: 0 always
#######################################
_unblock_circuit_breaker_meta_pr() {
	local linked_issue="$1"
	local repo_slug="$2"
	local labels_csv="$3"

	[[ -z "$linked_issue" ]] && return 0
	[[ ",${labels_csv}," == *",circuit-breaker-meta,"* ]] || return 0

	local filer="${AGENTS_DIR:-$HOME/.aidevops/agents}/scripts/circuit-breaker-meta-filer.sh"
	[[ -x "$filer" ]] || return 0

	"$filer" unblock-on-merge \
		--meta "$linked_issue" --repo "$repo_slug" >>"$LOGFILE" 2>&1 || true
	return 0
}

_pm_pr_labels_mark_intentional_followup() {
	local pr_labels_csv="$1"
	local labels_padded=",${pr_labels_csv},"

	case "$labels_padded" in
	*,intentional-follow-up,* | *,follow-up,* | *,do-not-close,* | *,hold-for-review,* | *,no-auto-dispatch,* | *,needs-maintainer-review,*)
		return 0
		;;
	esac
	return 1
}

_pm_close_superseded_duplicate_pr_if_issue_solved() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local pr_labels_csv="$4"

	[[ "$linked_issue" =~ ^[0-9]+$ ]] || return 1
	case ",${pr_labels_csv}," in
	*,origin:worker,* | *,origin:worker-takeover,*) ;;
	*) return 1 ;;
	esac
	if _pm_pr_labels_mark_intentional_followup "$pr_labels_csv"; then
		echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} links closed issue #${linked_issue} but has intentional-follow-up/protection label; not closing as duplicate (GH#24399)" >>"$LOGFILE"
		return 1
	fi

	local superseding_pr
	superseding_pr=$(_psh_find_merged_closer_for_closed_issue "$repo_slug" "$linked_issue" "$pr_number" 2>/dev/null) || superseding_pr=""
	[[ "$superseding_pr" =~ ^[0-9]+$ ]] || return 1

	if _gh_with_timeout write gh pr close "$pr_number" --repo "$repo_slug" \
		--comment "Closing as superseded: linked issue #${linked_issue} is already closed by merged PR #${superseding_pr}. This worker PR uses a closing keyword for the same issue, so merging it would duplicate an already-terminal fix.

Intentional follow-ups should use an explicit follow-up/protection label; For #${linked_issue} / Ref #${linked_issue} require an open issue.

_Closed by deterministic merge pass (GH#24399)._" 2>/dev/null; then
		if declare -F _pulse_merge_invalidate_pr_list_cache >/dev/null 2>&1; then
			_pulse_merge_invalidate_pr_list_cache "$repo_slug" "closed superseded duplicate PR #${pr_number}"
		fi
	fi
	echo "[pulse-wrapper] Merge pass: closed superseded duplicate PR #${pr_number} in ${repo_slug} — issue #${linked_issue} already closed by merged PR #${superseding_pr} (GH#24399)" >>"$LOGFILE"
	return 0
}

#######################################
# Invalidate repository-scoped PR-list caches after a confirmed terminal PR
# mutation. Invalidation is best-effort and never changes merge/close outcomes.
# Args: $1 = repository slug, $2 = audit reason
#######################################
_pulse_merge_invalidate_pr_list_cache() {
	local repo_slug="$1"
	local reason="$2"
	declare -F pulse_pr_list_cache_invalidate_repo >/dev/null 2>&1 || return 0
	if pulse_pr_list_cache_invalidate_repo "$repo_slug"; then
		echo "[pulse-wrapper] PR-list cache invalidated for ${repo_slug} after ${reason} (GH#28280)" >>"$LOGFILE"
	else
		echo "[pulse-wrapper] PR-list cache invalidation failed for ${repo_slug} after ${reason}; fresh terminal-state guards remain active (GH#28280)" >>"$LOGFILE"
	fi
	return 0
}

#######################################
# Re-read PR state without wrapper caches after a merge failure. A definitive
# CLOSED/MERGED result proves that the cached open-list entry is stale, so evict
# the repository cache and suppress failure remediation for terminal work.
# Args: $1 = PR number, $2 = repository slug
# Returns: 0 when terminal, 1 when OPEN/unknown/read failure
#######################################
_pulse_merge_failure_is_terminal() {
	local pr_number="$1"
	local repo_slug="$2"
	local current_state=""
	current_state=$(AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 gh pr view "$pr_number" --repo "$repo_slug" \
		--json state --jq '.state // ""' 2>/dev/null) || current_state=""
	case "$current_state" in
	CLOSED | closed | MERGED | merged)
		_pulse_merge_invalidate_pr_list_cache "$repo_slug" "fresh terminal state ${current_state} for PR #${pr_number}"
		echo "[pulse-wrapper] Deterministic merge: suppressing failed merge remediation for PR #${pr_number} in ${repo_slug} — fresh state=${current_state} is terminal (GH#28280)" >>"$LOGFILE"
		return 0
		;;
	esac
	return 1
}

#######################################
# Process a single PR end-to-end: gate checks, merge attempt,
# conflict detection, and closing comment posting.
#
# Extracted from _merge_ready_prs_for_repo (t2002 / GH#18450, Phase 12).
# Decomposed into focused helpers (GH#18682): _resolve_pr_mergeable_status,
# _check_pr_merge_gates, _handle_post_merge_actions.
# Enables per-PR debugging and unit testing in isolation.
#
# Args:
#   $1 - repo slug
#   $2 - PR JSON object (single element from gh pr list --json output)
# Returns:
#   0 = merged successfully
#   1 = skipped (gate failure or non-mergeable)
#   2 = closed conflicting
#   3 = merge failed
#   4 = native auto-merge requested/deferred; no merge completed this cycle
#######################################
_pmp_stage_parse_and_validate() {
	local record_separator=$'\x1e'
	IFS="$record_separator" read -r pr_number pr_state pr_mergeable pr_review pr_author pr_title pr_updated_at pr_head_ref_oid pr_head_ref_name pr_base_ref_name pr_labels pr_is_draft < <(
		printf '%s' "$pr_obj" | jq -r --arg unknown "$PULSE_UNKNOWN_STATE" \
			'"\(.number // "")\u001e\(.state // "")\u001e\(.mergeable // $unknown)\u001e\(if ((has("reviewDecision") | not) or .reviewDecision == null or (.reviewDecision | tostring | length) == 0) then $unknown else .reviewDecision end)\u001e\(.author.login // "unknown")\u001e\(.title // "")\u001e\(.updatedAt // "")\u001e\(.headRefOid // "")\u001e\(.headRefName // "")\u001e\(.baseRefName // "")\u001e\([(.labels // [])[].name] | join(","))\u001e\(.isDraft // false | tostring)"'
	)
	_pmp_normalize_pr_lifecycle_state_into pr_state "$pr_state"
	_pmp_normalize_mergeable_state_into pr_mergeable "$pr_mergeable"
	_pmp_normalize_review_decision_into pr_review "$pr_review"
	[[ -n "$timing_prefix" ]] && _mergeability_start=$(_pmp_now_epoch)
	[[ "$pr_number" =~ ^[0-9]+$ ]] || return 1
	if [[ "$pr_state" != "OPEN" ]]; then
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — state=${pr_state:-missing} is not OPEN (GH#28279)" >>"$LOGFILE"
		return 1
	fi
	if [[ "$pr_is_draft" == "$PULSE_MERGE_BOOL_TRUE" ]]; then
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — draft PR not eligible for auto-merge (GH#23525)" >>"$LOGFILE"
		_pmp_record_negative_verdict "$repo_slug" "$pr_obj" draft
		# GH#39158: stale origin:interactive drafts are handed to workers.
		if [[ "${DRY_RUN:-0}" != "1" && ",${pr_labels}," == *",origin:interactive,"* ]]; then
			_interactive_draft_pr_try_handover "$pr_number" "$repo_slug" "$pr_labels" || true
		fi
		_PMP_HUMAN_GATED=1 # GH#38248
		return 1
	fi
	if _pmp_is_protected_release_pr "$pr_head_ref_name" "$pr_labels"; then
		_pmp_hold_protected_release_pr "$pr_number" "$repo_slug" "$pr_head_ref_name" "$pr_head_ref_oid" || return 1
		echo "[pulse-wrapper] Merge pass: deferring protected release PR #${pr_number} in ${repo_slug} to provenance-preserving exact-merge reconciliation" >>"$LOGFILE"
		return 4
	fi
	if [[ "$repo_slug" == "${AIDEVOPS_RELEASE_LANE_COORDINATED_REPO:-marcusquinn/aidevops}" ]] \
		&& ! release_lane_merge_guard "$repo_slug" "$pr_number" "$pr_base_ref_name" "$pr_head_ref_name"; then
		echo "[pulse-wrapper] Merge pass: deferring PR #${pr_number} in ${repo_slug} for active exact-tip release lane" >>"$LOGFILE"
		return 1
	fi
	if [[ "$repo_slug" != "${AIDEVOPS_RELEASE_LANE_COORDINATED_REPO:-marcusquinn/aidevops}" ]] \
		&& ! manual_release_hold_check "$repo_slug" "$pr_number" 2>>"$LOGFILE"; then
		echo "[pulse-wrapper] Merge pass: deferring PR #${pr_number} in ${repo_slug} for active manual release hold" >>"$LOGFILE"
		return 1
	fi
	#aidevops:trust-boundary GH#37955 — a Cloudron package version bump is a
	# release; the raw merge below must never publish it without authority.
	# Not skipped for snapshot hold-for-review: the live-state gate re-reads
	# labels, so a hold removed mid-cycle must not bypass this check.
	local labels_csv=",${pr_labels},"
	if [[ "$repo_slug" != "${AIDEVOPS_RELEASE_LANE_COORDINATED_REPO:-marcusquinn/aidevops}" ]] \
		&& ! cloudron_release_merge_guard "$repo_slug" "$pr_number" "$pr_head_ref_oid" "$labels_csv" 2>>"$LOGFILE"; then
		if [[ "${DRY_RUN:-0}" != "1" ]] && declare -F _pmp_record_negative_verdict >/dev/null 2>&1; then
			_pmp_record_negative_verdict "$repo_slug" "$pr_obj" cloudron_release_held
		fi
		_PMP_HUMAN_GATED=1 # GH#42018: awaiting exact-head release authority
		echo "[pulse-wrapper] Merge pass: deferring PR #${pr_number} in ${repo_slug} — Cloudron release requires exact-head release authority (GH#37955)" >>"$LOGFILE"
		return 1
	fi
	# GH#39167: a worker PR on the wrong base is retargeted or held before any
	# conflict, CI-repair or merge routing can act on base-divergence failures.
	if [[ "${DRY_RUN:-0}" != "1" ]] && declare -F aidevops_pr_base_merge_guard >/dev/null 2>&1 \
		&& ! aidevops_pr_base_merge_guard "$pr_number" "$repo_slug" "$pr_base_ref_name" "$pr_head_ref_oid" "$labels_csv"; then
		return 1
	fi
	# GH#24634: refresh REST-first UNKNOWN state before conflict handling.
	[[ "$pr_mergeable" != UNKNOWN && -n "$pr_mergeable" ]] || _pmp_refresh_unknown_mergeable_state_into pr_mergeable "$pr_number" "$repo_slug" "$pr_mergeable"
	_pmp_review_decision_is_unknown "$pr_review" && _pmp_refresh_unknown_review_decision_into pr_review "$pr_number" "$repo_slug" "$pr_review"
	# GH#41083: retire a worker PR whose diff became empty after its content
	# merged elsewhere, before stale checks or conflict routing can strand it.
	if [[ "$pr_mergeable" != CONFLICTING ]] && declare -F _worker_briefed_retire_empty_base_merged_pr >/dev/null 2>&1 \
		&& _worker_briefed_retire_empty_base_merged_pr "$pr_number" "$repo_slug" "$pr_labels" "$pr_head_ref_oid"; then
		return 1
	fi
	return 10
}

_pmp_stage_handle_conflict() {
	local conflict_linked_issue="" conflict_issue_labels="" refetched_mergeable="" conflict_route_rc=0
	[[ "$pr_mergeable" == "CONFLICTING" && "$PULSE_MERGE_CLOSE_CONFLICTING" == "$PULSE_MERGE_BOOL_TRUE" ]] || return 10
	if [[ "${DRY_RUN:-0}" == "1" ]]; then
		echo "[pulse-wrapper] DRY-RUN: PR #${pr_number} in ${repo_slug} is CONFLICTING; would evaluate rebase, repair routing, or protected close" >>"$LOGFILE"
		return 2
	fi
	# GH#36112: a generated TODO handoff has no work issue; its Ref lines must
	# never reach issue routing, holds or the generic close path.
	local handoff_rc="${_PMTH_PROCEED:-10}"
	if declare -F _pmth_handle_conflicting_handoff >/dev/null 2>&1; then
		handoff_rc=0
		_pmth_handle_conflicting_handoff "$pr_number" "$repo_slug" "${pr_head_ref_name:-}" \
			"$pr_head_ref_oid" "$pr_labels" || handoff_rc=$?
	fi
	if [[ "$handoff_rc" -ne "${_PMTH_PROCEED:-10}" ]]; then
		[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}mergeability_s" "$_mergeability_start"
		return "$handoff_rc"
	fi
	conflict_linked_issue=$(_extract_linked_issue "$pr_number" "$repo_slug")
	if [[ -n "$conflict_linked_issue" ]]; then
		conflict_issue_labels=$(gh api "repos/${repo_slug}/issues/${conflict_linked_issue}" --jq '[.labels[].name] | join(",")' 2>/dev/null) || conflict_issue_labels=""
		if [[ "$conflict_issue_labels" == *"needs-maintainer-review"* ]]; then
			echo "[pulse-wrapper] Merge pass: skipping CONFLICTING-close of PR #${pr_number} in ${repo_slug} — linked issue #${conflict_linked_issue} has needs-maintainer-review (t2116)" >>"$LOGFILE"
			_post_rebase_nudge_on_worker_conflicting "$pr_number" "$repo_slug" "" "" 2>/dev/null || true
			[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}mergeability_s" "$_mergeability_start"
			return 1
		fi
	fi
	if _attempt_pr_update_branch "$pr_number" "$repo_slug" "$pr_head_ref_oid"; then
		refetched_mergeable=$(gh_pr_view "$pr_number" --repo "$repo_slug" --json mergeable --jq ".mergeable // \"${PULSE_UNKNOWN_STATE}\"" 2>/dev/null) || refetched_mergeable="$PULSE_UNKNOWN_STATE"
		pr_mergeable="$refetched_mergeable"
		_pmp_normalize_mergeable_state_into pr_mergeable "$pr_mergeable"
		echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — update-branch succeeded, refetched mergeable=${pr_mergeable} (t2116)" >>"$LOGFILE"
	fi
	[[ "$pr_mergeable" == "CONFLICTING" ]] || return 10
	_route_pr_to_fix_worker "$pr_number" "$repo_slug" "$conflict_linked_issue" "conflict" "$pr_labels" "$pr_title" "$pr_updated_at" "$pr_head_ref_oid" || conflict_route_rc=$?
	if [[ "$conflict_route_rc" -eq 0 ]]; then
		[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}mergeability_s" "$_mergeability_start"
		return 2
	fi
	if [[ "$conflict_route_rc" -eq "${PULSE_FEEDBACK_ROUTE_DEFERRED_RC:-75}" ]]; then
		[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}mergeability_s" "$_mergeability_start"
		return 4
	fi
	if [[ "$conflict_route_rc" -eq "${PULSE_FEEDBACK_ROUTE_MAINTAINER_RC:-76}" ]]; then
		[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}mergeability_s" "$_mergeability_start"
		return 1
	fi
	# GH#38169: an on-branch repair attempt owns the PR; keep it open and let a
	# later cycle merge it or fall back once the attempt fails or expires.
	if [[ "$conflict_route_rc" -eq "${PULSE_CONFLICT_REPAIR_ACTIVE_RC:-77}" ]]; then
		[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}mergeability_s" "$_mergeability_start"
		return 1
	fi
	if _pulse_route_dependabot_pr_to_worker_issue "$pr_number" "$repo_slug" "$pr_author" "$pr_head_ref_oid" "merge-conflict"; then
		echo "[pulse-wrapper] Merge pass: preserving authentic Dependabot PR #${pr_number} in ${repo_slug} after routing its merge conflict to worker intake (GH#30351)" >>"$LOGFILE"
		[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}mergeability_s" "$_mergeability_start"
		return 1
	fi
	if _close_conflicting_pr_skip_protected_precheck "$pr_number" "$repo_slug" "$pr_obj"; then
		[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}mergeability_s" "$_mergeability_start"
		return 1
	fi
	_close_conflicting_pr "$pr_number" "$repo_slug" "$pr_title"
	[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}mergeability_s" "$_mergeability_start"
	return 2
}

# GH#38259: a head parked by its review-thread worker spent 60-300s per cycle
# in every merge gate before the final snapshot blocked it on the same
# unresolved bot threads. One 1-point GraphQL read now confirms they remain;
# resolved threads, a new head, or a failed read fall through to full gates.
# Draft/held PRs fall through so _pm_gate_origin_authority still revokes an
# armed native auto-merge (#aidevops:trust-boundary); repeat-exhausted parks
# fall through so the CHANGES_REQUESTED fix-worker route stays reachable.
_pmp_review_threads_parked_skip() {
	local blocker=""
	[[ "${pr_is_draft:-}" != "$PULSE_MERGE_BOOL_TRUE" && ",${pr_labels:-}," != *",hold-for-review,"* ]] || return 1
	_pulse_merge_review_thread_parked_at_head "$repo_slug" "$pr_number" "$pr_head_ref_oid" || return 1
	! _pulse_merge_review_thread_repeat_exhausted "$repo_slug" "$pr_number" || return 1
	declare -F _pmrc_snapshot_review_threads_clear >/dev/null 2>&1 || return 1
	_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND=""
	_pmrc_snapshot_review_threads_clear "$repo_slug" "$pr_number" "$pr_base_ref_name" || blocker="${_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND:-}"
	_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND=""
	[[ "$blocker" == "$PMRC_BLOCKER_REVIEW_BOT_THREADS" ]] || return 1
	echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — review-thread worker parked head ${pr_head_ref_oid:0:12} for maintainer attention and its bot threads remain unresolved; merge gates not re-run (GH#38259)" >>"$LOGFILE"
	_PMP_HUMAN_GATED=1
	return 0
}

_pmp_stage_review_and_gates() {
	local early_linked_issue="" early_dismissed="0"
	if declare -F _pmp_review_threads_parked_skip >/dev/null 2>&1 && _pmp_review_threads_parked_skip; then
		return 1
	fi
	if [[ "$pr_review" == "$_changes_requested" ]]; then
		if [[ "${DRY_RUN:-0}" == "1" ]]; then
			echo "[pulse-wrapper] DRY-RUN: PR #${pr_number} in ${repo_slug} has CHANGES_REQUESTED; would evaluate review remediation or repair routing" >>"$LOGFILE"
			return 1
		fi
		early_linked_issue=$(_extract_linked_issue "$pr_number" "$repo_slug" 2>/dev/null) || early_linked_issue=""
		if ! _handle_changes_requested_review_gate "$pr_number" "$repo_slug" "$pr_review" "$early_linked_issue" "$pr_labels" early_dismissed _review_gate_mode; then
			if [[ "$_review_gate_mode" != "$_ci_rebase_only" && "$_review_gate_mode" != "$_ci_repair_only" ]]; then
				[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}mergeability_s" "$_mergeability_start"
				return 1
			fi
		fi
		[[ "$early_dismissed" != "1" ]] || pr_review="NONE"
	fi
	if _pmp_review_decision_is_unknown "$pr_review"; then
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — reviewDecision unavailable after refresh (GH#26218)" >>"$LOGFILE"
		_pmp_record_negative_verdict "$repo_slug" "$pr_obj" review_unknown
		return 1
	fi
	if ! _resolve_pr_mergeable_status "$pr_number" "$repo_slug" "$pr_mergeable" "$pr_head_ref_oid" "$pr_labels" "$pr_head_ref_name"; then
		[[ "$pr_mergeable" != UNKNOWN ]] || _pmp_record_negative_verdict "$repo_slug" "$pr_obj" mergeable_unknown
		[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}mergeability_s" "$_mergeability_start"
		return 1
	fi
	[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}mergeability_s" "$_mergeability_start"
	linked_issue=$(_extract_linked_issue "$pr_number" "$repo_slug")
	_check_pr_merge_gates "$pr_number" "$repo_slug" "$pr_author" "$pr_review" "$linked_issue" "$pr_labels" "$pr_head_ref_oid" "$_review_gate_mode" || return 1
	if [[ "$_review_gate_mode" != "$_ci_rebase_only" && "$_review_gate_mode" != "$_ci_repair_only" ]] \
		&& [[ "${DRY_RUN:-0}" != "1" ]] \
		&& declare -F _pm_close_superseded_duplicate_pr_if_issue_solved >/dev/null 2>&1 \
		&& _pm_close_superseded_duplicate_pr_if_issue_solved "$pr_number" "$repo_slug" "$linked_issue" "$pr_labels"; then
		return 1
	fi
	if [[ "$_review_gate_mode" == "$_ci_rebase_only" || "$_review_gate_mode" == "$_ci_repair_only" ]]; then
		[[ -n "$timing_prefix" ]] && _required_checks_start=$(_pmp_now_epoch)
		_handle_review_blocked_ci_repair "$pr_number" "$repo_slug" "$pr_base_ref_name" "$pr_head_ref_oid" "$linked_issue" "$pr_labels" "$pr_updated_at" "$_review_gate_mode" || true
		[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}required_checks_s" "$_required_checks_start"
		return 1
	fi
	return 10
}

_pmp_stage_required_checks() {
	local required_labels="$pr_labels" ci_route_rc=0
	local drift_names="" drift_signature="" drift_skip=0 drift_classification_unavailable=0
	[[ -n "$timing_prefix" ]] && _required_checks_start=$(_pmp_now_epoch)
	if ! _pr_required_checks_pass "$pr_number" "$repo_slug"; then
		if _is_trusted_dependabot_update_pr "$pr_number" "$repo_slug" "$pr_author" "$pr_head_ref_oid" \
			&& _trusted_dependabot_non_review_checks_green "$pr_number" "$repo_slug" "$pr_obj"; then
			echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: _pr_required_checks_pass bypassed for trusted Dependabot — all non-review-bot checks are green (GH#24477)" >>"$LOGFILE"
		elif [[ -n "${_OW_LABEL_PAT:-}" && ",${required_labels}," == *"${_OW_LABEL_PAT:-}"* ]] \
			&& _check_required_checks_passing "$repo_slug" "$pr_number"; then
			echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: _pr_required_checks_pass bypassed for origin:worker — branch-protection required contexts all pass (t2922)" >>"$LOGFILE"
		else
			if [[ "${DRY_RUN:-0}" == "1" ]]; then
				echo "[pulse-wrapper] DRY-RUN: PR #${pr_number} in ${repo_slug} has non-passing required checks; would evaluate CI-drift rebase or repair routing" >>"$LOGFILE"
				return 1
			fi
			# Never use old ledger evidence while checks are active, but do route
			# terminal failures from a fresh exact-head snapshot alongside them.
			if _check_required_checks_have_pending_or_in_progress "$repo_slug" "$pr_number" "$pr_head_ref_oid"; then
				_pmp_active_checks_allow_native_defer || true
				return 1
			fi
			if drift_names=$(_required_checks_terminal_failure_names "$repo_slug" "$pr_number" "$pr_head_ref_oid"); then
				if [[ -n "$drift_names" ]]; then
					drift_signature=$(printf '%s\n' "$drift_names" | shasum -a 256 | cut -d ' ' -f 1) || drift_signature=""
				fi
			else
				drift_classification_unavailable=1
				# The ledger accepts hexadecimal signatures, not literal sentinels.
				if ! drift_signature=$(printf 'classification-unavailable\n' | shasum -a 256 | cut -d ' ' -f 1) || [[ -z "$drift_signature" ]]; then
					echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: CI-drift signature hashing (shasum) failed while classification unavailable; deferring without rebase or CI fix-worker routing (GH#37066)" >>"$LOGFILE"
					[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}required_checks_s" "$_required_checks_start"
					return 1
				fi
				echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: CI-drift context classification unavailable (required-context/head/REST parse failure); allowing one rebase" >>"$LOGFILE"
			fi
			if [[ -n "$drift_signature" ]] && _ci_drift_ledger_should_skip "$repo_slug" "$pr_number" "$pr_head_ref_oid" "$drift_signature" "$drift_classification_unavailable"; then
				if [[ "$drift_classification_unavailable" -eq 1 ]]; then
					echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: CI-drift rebase already tried for this head while classification unavailable; deferring without rebase or CI fix-worker routing" >>"$LOGFILE"
					return 1
				fi
				drift_skip=1
				echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: CI-drift rebase already tried for the same failing required contexts (${drift_names//$'\n'/, }); routing to CI fix-worker" >>"$LOGFILE"
			fi
			if [[ "$drift_skip" -eq 0 ]] && _attempt_pr_ci_rebase_retry "$pr_number" "$repo_slug" "$pr_base_ref_name" "$pr_head_ref_oid"; then
				if [[ -n "$drift_signature" ]]; then
					_ci_drift_ledger_record "$repo_slug" "$pr_number" "$pr_head_ref_oid" "$drift_signature" || echo "[pulse-merge] CI-drift ledger write failed for PR #${pr_number}" >>"$LOGFILE"
				fi
				[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}required_checks_s" "$_required_checks_start"
				return 1
			fi
			if [[ "$drift_classification_unavailable" -eq 1 ]]; then
				_ci_drift_ledger_record "$repo_slug" "$pr_number" "$pr_head_ref_oid" "$drift_signature" || echo "[pulse-merge] CI-drift ledger write failed for PR #${pr_number}" >>"$LOGFILE"
				echo "[pulse-merge] PR #${pr_number} in ${repo_slug}: CI-drift rebase unsuccessful while classification unavailable; deferring without CI fix-worker routing" >>"$LOGFILE"
				return 1
			fi
			_route_pr_to_fix_worker "$pr_number" "$repo_slug" "$linked_issue" "ci" "$pr_labels" "" "$pr_updated_at" "$pr_head_ref_oid" || ci_route_rc=$?
			# GH#40794: while a live repair owns this head, later passes memo-skip
			# the unchanged red PR instead of re-paying this whole stage.
			if [[ "$ci_route_rc" -eq 0 ]] && declare -F _pmp_record_ci_routed_verdict >/dev/null 2>&1; then
				_pmp_record_ci_routed_verdict "$repo_slug" "$pr_number" "$pr_head_ref_oid" "$drift_signature"
			fi
			if [[ "$ci_route_rc" -eq 1 ]] && _pulse_route_dependabot_pr_to_worker_issue "$pr_number" "$repo_slug" "$pr_author" "$pr_head_ref_oid" "terminal-ci-failure"; then
				echo "[pulse-wrapper] Merge pass: authentic Dependabot PR #${pr_number} in ${repo_slug} has terminal CI failures; routed to worker intake (GH#30351)" >>"$LOGFILE"
			fi
			if [[ "$ci_route_rc" -eq "${PULSE_FEEDBACK_ROUTE_DEFERRED_RC:-75}" || "$ci_route_rc" -eq "${PULSE_FEEDBACK_ROUTE_MAINTAINER_RC:-76}" ]]; then
				echo "[pulse-wrapper] Merge pass: CI feedback route for PR #${pr_number} in ${repo_slug} remains partial; preserving the PR for retry or maintainer review" >>"$LOGFILE"
			fi
			[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}required_checks_s" "$_required_checks_start"
			return 1
		fi
	fi
	[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}required_checks_s" "$_required_checks_start"
	return 10
}

_pmp_stage_pre_merge() {
	local native_auto_rc=0
	if [[ "${DRY_RUN:-0}" == "1" ]]; then
		_pulse_merge_preflight_snapshot_gate "$repo_slug" "$pr_number" "$pr_head_ref_oid" || return 1
		echo "[pulse-wrapper] DRY-RUN: would merge PR #${pr_number} in ${repo_slug} (linked_issue=#${linked_issue:-none})" >>"$LOGFILE"
		return 0
	fi
	_attempt_existing_auto_merge_behind_update_branch "$pr_number" "$repo_slug" && return 1
	_attempt_green_behind_update_branch "$pr_number" "$repo_slug" && return 1
	approve_collaborator_pr "$pr_number" "$repo_slug" "$pr_author" "$pr_head_ref_oid" 2>/dev/null || true
	[[ -n "$timing_prefix" ]] && _ruleset_start=$(_pmp_now_epoch)
	if ! _check_ruleset_required_reviews_passing "$repo_slug" "$pr_number" "$pr_author" "$pr_head_ref_oid"; then
		[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}ruleset_s" "$_ruleset_start"
		return 1
	fi
	[[ -n "$timing_prefix" ]] && _pmp_add_elapsed_seconds "${timing_prefix}ruleset_s" "$_ruleset_start"
	merge_summary=$(_extract_merge_summary "$pr_number" "$repo_slug")
	_retarget_stacked_children "$pr_number" "$repo_slug" "$pr_head_ref_name" "$pr_base_ref_name"
	# GH#37795: the full final gate (admin safety, review refresh, worker-briefed
	# verdict, REST snapshot) runs once, immediately before each mutation
	# (_pmp_stage_admin_merge, native auto-merge, ruleset fallbacks). Here only the
	# cheap admin-authority check runs: it sets _PULSE_FINAL_REQUIRES_SYNCHRONOUS_MERGE,
	# which native auto-merge handling needs before it retains or arms auto-merge.
	# #aidevops:trust-boundary — revalidate exact-head authority before mutation.
	if ! _pulse_merge_admin_safety_check "$pr_number" "$repo_slug" "$pr_head_ref_oid"; then
		_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_MERGE_AUTHORITY"
		_pulse_merge_maybe_dispatch_preflight_remediation "$pr_number" "$repo_slug"
		return 1
	fi
	if ! _pmp_approve_issue_sync_action_required_runs "$pr_number" "$repo_slug" "$pr_head_ref_oid"; then
		return 1
	fi
	if [[ "${_PULSE_ISSUE_SYNC_RUNS_APPROVED:-0}" -gt 0 ]]; then
		return 1
	fi
	# Existing native auto-merge can return without a mutation-time gate. A
	# required check may have failed since selection; route it even with CI active.
	if ! _check_required_checks_passing "$repo_slug" "$pr_number" "$pr_head_ref_oid"; then
		_pmp_active_checks_allow_native_defer || return 1
	fi
	_set_native_auto_merge_or_skip "$pr_number" "$repo_slug" "${_PULSE_FINAL_REQUIRES_SYNCHRONOUS_MERGE:-0}" "$pr_review" "$pr_head_ref_oid" || native_auto_rc=$?
	case "$native_auto_rc" in 0) return 4 ;; 2 | 3) return 1 ;; esac
	return 10
}

_pmp_route_preflight_ci_failures() {
	local route_rc=0
	if [[ "${_PULSE_MERGE_PREFLIGHT_BLOCKING_CHECKS_JSON:-[]}" != "[]" ]]; then
		_route_pr_to_fix_worker "$pr_number" "$repo_slug" "$linked_issue" "ci" "$pr_labels" "" "$pr_updated_at" "$pr_head_ref_oid" "$_PULSE_MERGE_PREFLIGHT_BLOCKING_CHECKS_JSON" || route_rc=$?
		if [[ "$route_rc" -eq "${PULSE_FEEDBACK_ROUTE_DEFERRED_RC:-75}" || "$route_rc" -eq "${PULSE_FEEDBACK_ROUTE_MAINTAINER_RC:-76}" ]]; then
			echo "[pulse-wrapper] Merge pass: preflight feedback route for PR #${pr_number} in ${repo_slug} remains partial" >>"$LOGFILE"
		fi
	fi
	return 0
}

# Inspect only the exact-head snapshot, not the full authority/review gate.
# Pending-only CI may retain native auto-merge; terminal failures must route now.
_pmp_active_checks_allow_native_defer() {
	_pulse_merge_preflight_snapshot_gate "$repo_slug" "$pr_number" "$pr_head_ref_oid" && return 0
	_pulse_merge_maybe_dispatch_preflight_remediation "$pr_number" "$repo_slug"
	_pmp_route_preflight_ci_failures
	[[ "${_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND:-}" == "$PMRC_BLOCKER_CHECKS_ACTIVE" ]] && return 0
	return 1
}

# GH#37795: the single full final gate before the admin merge. A failure
# routes blocking checks to a fix worker, using current exact-head evidence.
_pmp_admin_final_gate_or_route() {
	_pulse_merge_final_trust_gate "$pr_number" "$repo_slug" "$pr_head_ref_oid" && return 0
	_pulse_merge_maybe_dispatch_preflight_remediation "$pr_number" "$repo_slug"
	_pmp_route_preflight_ci_failures
	return 1
}

_pmp_stage_admin_merge() {
	local original_output="" missing_output="" missing_exit=0
	# #aidevops:trust-boundary — revalidate at the mutation, not only selection.
	_pmp_admin_final_gate_or_route || return 1
	merge_output=$(gh pr merge "$pr_number" --repo "$repo_slug" --squash --admin --match-head-commit "$pr_head_ref_oid" 2>&1)
	_merge_exit=$?
	if [[ $_merge_exit -ne 0 ]] && gh_merge_remediate_stale_auth_cache "$merge_output" "pulse merge PR #${pr_number} in ${repo_slug}" "$LOGFILE"; then
		original_output="$merge_output"
		if ! _pulse_merge_final_trust_gate "$pr_number" "$repo_slug" "$pr_head_ref_oid"; then
			_pulse_merge_maybe_dispatch_preflight_remediation "$pr_number" "$repo_slug"
			return 1
		fi
		merge_output=$(gh pr merge "$pr_number" --repo "$repo_slug" --squash --admin --match-head-commit "$pr_head_ref_oid" 2>&1)
		_merge_exit=$?
		[[ $_merge_exit -eq 0 ]] || merge_output="${original_output}

[retry after stale gh cache remediation]
${merge_output}"
	fi
	[[ $_merge_exit -eq 0 ]] || merge_failure_context="[admin merge]
${merge_output}"
	if [[ $_merge_exit -ne 0 && "$merge_output" == *"Required status check"* \
		&& ( "$merge_output" == *" is expected"* || "$merge_output" == *" is pending"* ) ]]; then
		missing_output=$(_pmp_update_branch_rest "$pr_number" "$repo_slug" "$pr_head_ref_oid" 2>&1)
		missing_exit=$?
		if [[ $missing_exit -eq 0 ]]; then
			echo "[pulse-wrapper] Deterministic merge: admin merge reported an expected/pending required status check for PR #${pr_number} in ${repo_slug}; update-branch requested and merge deferred (GH#26899): ${merge_output}" >>"$LOGFILE"
			return 4
		fi
		merge_failure_context="${merge_failure_context}

[missing required-check update-branch fallback]
${missing_output}"
	fi
	return 10
}

#######################################
# True when the base branch's effective rules include an `update` rule
# (restrict updates to bypass actors). The runner is not a bypass actor, so
# neither admin merge nor native auto-merge can ever complete (GH#41502).
# Fails open (returns 1) when the rules cannot be read.
# Args: $1 repo slug, $2 base branch
#######################################
_pmp_base_has_update_rule() {
	local slug="$1" base="$2" rules=""
	[[ -n "$slug" && -n "$base" ]] || return 1
	# rc 2 = rules unavailable (API failure), distinct from confirmed-absent (1)
	rules=$(gh api "repos/${slug}/rules/branches/${base}" 2>/dev/null) || return 2
	[[ -n "$rules" ]] || return 1
	printf '%s' "$rules" | jq -e 'type == "array" and any(.[]; .type == "update")' >/dev/null 2>&1
}

# Marker path for a PR head already classified as ruleset-update-restricted.
_pmp_update_restricted_marker() {
	local slug="$1" pr="$2" head="$3"
	printf '%s/ruleset-update-restricted-%s-%s-%s' \
		"${AIDEVOPS_TEMP_DIR:-$HOME/.aidevops/.agent-workspace/tmp}" "${slug//\//_}" "$pr" "$head"
	return 0
}

# True when the head is marked restricted AND the base still has an update
# rule; a stale marker (rule removed) is deleted. Args: slug, pr, head.
_pmp_update_restriction_active() {
	local slug="$1" pr="$2" head="$3"
	local marker="" base=""
	marker=$(_pmp_update_restricted_marker "$slug" "$pr" "$head")
	[[ -f "$marker" ]] || return 1
	base=$(<"$marker")
	local rule_rc=0
	_pmp_base_has_update_rule "$slug" "$base" || rule_rc=$?
	# Unavailable rules keep the restriction; only a confirmed absence clears it.
	[[ "$rule_rc" -eq 1 ]] || return 0
	rm -f "$marker"
	return 1
}

_pmp_stage_ruleset_fallback() {
	local auto_output="" auto_exit=0 direct_original=""
	[[ $_merge_exit -ne 0 && "$merge_output" == *"Repository rule violations found"* ]] || return 10
	if _pmp_base_has_update_rule "$repo_slug" "${pr_base_ref_name:-}"; then
		local _marker=""
		_marker=$(_pmp_update_restricted_marker "$repo_slug" "$pr_number" "$pr_head_ref_oid")
		if [[ ! -f "$_marker" ]]; then
			mkdir -p "$(dirname "$_marker")" 2>/dev/null && printf '%s' "$pr_base_ref_name" >"$_marker" 2>/dev/null
			echo "[pulse-wrapper] Deterministic merge: PR #${pr_number} in ${repo_slug} classified blocked:ruleset-update-restricted for head ${pr_head_ref_oid}; base '${pr_base_ref_name}' has an update rule and a bypass actor must merge (GH#41502)" >>"$LOGFILE"
		fi
		return 1
	fi
	echo "[pulse-wrapper] Deterministic merge: admin merge hit repository rulesets for PR #${pr_number} in ${repo_slug}; evaluating protection-respecting fallbacks (GH#24438): ${merge_output}" >>"$LOGFILE"
	if [[ "${_PULSE_FINAL_REQUIRES_SYNCHRONOUS_MERGE:-0}" == "1" ]]; then
		auto_output="native auto-merge skipped: mutable external approval state requires synchronous final revalidation"
		auto_exit=1
	elif ! _repo_allows_auto_merge "$repo_slug"; then
		auto_output="native auto-merge skipped: repository does not allow auto-merge (GH#27879)"
		auto_exit=1
	else
		if ! _pulse_merge_final_trust_gate "$pr_number" "$repo_slug" "$pr_head_ref_oid"; then
			_pulse_merge_maybe_dispatch_preflight_remediation "$pr_number" "$repo_slug"
			return 1
		fi
		# Live authority can now require synchronous merging even if selection did not.
		[[ "${_PULSE_FINAL_REQUIRES_SYNCHRONOUS_MERGE:-0}" != "1" ]] || return 1
		auto_output=$(gh pr merge "$pr_number" --repo "$repo_slug" --auto --squash --match-head-commit "$pr_head_ref_oid" 2>&1)
		auto_exit=$?
	fi
	if [[ $auto_exit -eq 0 ]]; then
		echo "[pulse-wrapper] Deterministic merge: enabled native auto-merge for PR #${pr_number} in ${repo_slug} after ruleset blocked admin bypass (GH#24438)" >>"$LOGFILE"
		return 0
	fi
	merge_failure_context="${merge_failure_context}

[native auto-merge fallback]
${auto_output}"
	echo "[pulse-wrapper] Deterministic merge: native auto-merge fallback unavailable or failed for PR #${pr_number} in ${repo_slug}; retrying direct merge without --admin (GH#23087): ${auto_output}" >>"$LOGFILE"
	if ! _pulse_merge_final_trust_gate "$pr_number" "$repo_slug" "$pr_head_ref_oid"; then
		_pulse_merge_maybe_dispatch_preflight_remediation "$pr_number" "$repo_slug"
		return 1
	fi
	merge_output=$(gh pr merge "$pr_number" --repo "$repo_slug" --squash --match-head-commit "$pr_head_ref_oid" 2>&1)
	_merge_exit=$?
	if [[ $_merge_exit -ne 0 ]] && gh_merge_remediate_stale_auth_cache "$merge_output" "pulse direct merge PR #${pr_number} in ${repo_slug}" "$LOGFILE"; then
		direct_original="$merge_output"
		if ! _pulse_merge_final_trust_gate "$pr_number" "$repo_slug" "$pr_head_ref_oid"; then
			_pulse_merge_maybe_dispatch_preflight_remediation "$pr_number" "$repo_slug"
			return 1
		fi
		merge_output=$(gh pr merge "$pr_number" --repo "$repo_slug" --squash --match-head-commit "$pr_head_ref_oid" 2>&1)
		_merge_exit=$?
		[[ $_merge_exit -eq 0 ]] || merge_output="${direct_original}

[retry after stale gh cache remediation]
${merge_output}"
	fi
	[[ $_merge_exit -eq 0 ]] || merge_failure_context="${merge_failure_context}

[direct merge fallback]
${merge_output}"
	return 10
}

_pmp_stage_finalize_merge() {
	local labels="$pr_labels" role="collaborator" final_output="$merge_output"
	if [[ $_merge_exit -eq 0 ]]; then
		echo "[pulse-wrapper] Deterministic merge: merged PR #${pr_number} in ${repo_slug}" >>"$LOGFILE"
		declare -F _pulse_merge_invalidate_pr_list_cache >/dev/null 2>&1 && _pulse_merge_invalidate_pr_list_cache "$repo_slug" "merged PR #${pr_number}"
		_pmp_record_deterministic_progress_now 1 0
	fi
	sleep 1
	if [[ $_merge_exit -eq 0 || "$merge_output" == *"Merge already in progress"* ]]; then
		# Body edits do not change the gated head SHA (GH#39963). Refresh close
		# authority for both post-merge paths; never reuse the pre-gate target.
		local gate_linked_issue="$linked_issue"
		local AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 # Keep downstream continuation reads fresh too.
		linked_issue=$(_extract_linked_issue "$pr_number" "$repo_slug") || linked_issue=""
		if [[ "$linked_issue" != "$gate_linked_issue" ]]; then
			echo "[pulse-wrapper] linked issue changed between gate and merge for PR #${pr_number}: old=${gate_linked_issue:-none} new=${linked_issue:-none}" >>"$LOGFILE"
		fi
		# A failed/ambiguous read is no close authority. Partial continuation
		# and pulse-issue-reconcile-close.sh can reconcile later.
	fi
	if [[ $_merge_exit -eq 0 ]]; then
		if [[ "$labels" == *"origin:interactive"* ]]; then
			_is_owner_or_member_author "$pr_author" "$repo_slug" && role="owner-or-member" || true
			echo "[pulse-merge] auto-merged origin:interactive PR #${pr_number} (author=${pr_author}, role=${role})" >>"$LOGFILE"
		fi
		if [[ -n "${_OW_LABEL_PAT:-}" && ",${labels}," == *"${_OW_LABEL_PAT:-}"* ]]; then
			echo "[pulse-merge] auto-merged origin:worker (worker-briefed) PR #${pr_number} (author=${pr_author}, linked_issue=#${linked_issue:-unknown})" >>"$LOGFILE"
		fi
		_pmp_run_timed_stage _handle_post_merge_actions "$pr_number" "$repo_slug" "$linked_issue" "$merge_summary" "$labels" "$pr_base_ref_name"
		return 0
	fi
	if [[ "$merge_output" == *"Merge already in progress"* ]]; then
		echo "[pulse-wrapper] Deterministic merge: PR #${pr_number} in ${repo_slug} already has a merge in progress; counting as merge progress (GH#24383): ${merge_output}" >>"$LOGFILE"
		_pmp_run_timed_stage _handle_post_merge_actions "$pr_number" "$repo_slug" "$linked_issue" "$merge_summary" "$labels" "$pr_base_ref_name"
		return $?
	fi
	if declare -F _pulse_merge_failure_is_terminal >/dev/null 2>&1 && _pulse_merge_failure_is_terminal "$pr_number" "$repo_slug"; then
		return 1
	fi
	[[ -z "$merge_failure_context" ]] || final_output="$merge_failure_context"
	echo "[pulse-wrapper] Deterministic merge: FAILED PR #${pr_number} in ${repo_slug}: ${final_output}" >>"$LOGFILE"
	_pulse_merge_maybe_dispatch_review_thread_remediation "$pr_number" "$repo_slug" "$final_output"
	return 3
}

_process_single_ready_pr() {
	local repo_slug="$1" pr_obj="$2" timing_prefix="${3:-}" stage_rc=0
	local queue_parent_context="${_PULSE_MERGE_QUEUE_CONTEXT:-}"
	local _PULSE_MERGE_QUEUE_CONTEXT="" _PULSE_MERGE_QUEUE_OWNED=0 _PULSE_MERGE_QUEUE_DIRTY=0
	# GH#38248: set by draft/hold gates. Such a PR cannot progress without a
	# human, so its wake hint is satisfied; ready/unhold or polling re-wakes it.
	local _PMP_HUMAN_GATED=0 queue_result=0 queue_borrowed=0
	if declare -F _pulse_merge_queue_begin_object >/dev/null 2>&1; then
		_pulse_merge_queue_begin_object "$repo_slug" "$pr_obj" "$queue_parent_context" || return 4
		[[ "$_PULSE_MERGE_QUEUE_OWNED" == 0 && -n "$_PULSE_MERGE_QUEUE_CONTEXT" ]] && queue_borrowed=1
		if [[ "$_PULSE_MERGE_QUEUE_DIRTY" -eq 1 && "${4:-0}" != 1 ]]; then
			_pulse_merge_queue_refresh_object "$repo_slug" pr_obj || { _pulse_merge_queue_finish 1; return 1; }
		fi
	fi
	local pr_number="" pr_state="" pr_mergeable="" pr_review="" pr_author="" pr_title="" pr_updated_at=""
	local pr_head_ref_oid="" pr_head_ref_name="" pr_base_ref_name="" pr_labels="" pr_is_draft="false"
	local _mergeability_start="" _required_checks_start="" _ruleset_start=""
	local _review_gate_mode="merge" _changes_requested="${PULSE_REVIEW_DECISION_CHANGES_REQUESTED:-CHANGES_REQUESTED}"
	local _ci_rebase_only="${PULSE_REVIEW_GATE_MODE_CI_REBASE_ONLY:-ci-rebase-only}"
	local _ci_repair_only="${PULSE_REVIEW_GATE_MODE_CI_REPAIR_ONLY:-ci-repair-only}"
	local linked_issue="" merge_summary="" merge_output="" merge_failure_context="" _merge_exit=0
	local stage=""
	for stage in _pmp_stage_parse_and_validate _pmp_stage_handle_conflict \
		_pmp_stage_review_and_gates _pmp_stage_required_checks _pmp_stage_pre_merge \
		_pmp_stage_admin_merge _pmp_stage_ruleset_fallback; do
		stage_rc=0
		_pmp_run_timed_stage "$stage" || stage_rc=$? # GH#38259
		if [[ "$stage_rc" -ne 10 ]]; then
			queue_result="$stage_rc"
			if [[ "$_PMP_HUMAN_GATED" -eq 1 ]]; then
				queue_result=2
				# A borrowed lease is finished by its owner (process_pr), which
				# declares this variable; hand it the acknowledgement.
				[[ "$queue_borrowed" -eq 1 ]] && _PMP_OWNER_QUEUE_FINISH_RESULT=2
			fi
			declare -F _pulse_merge_queue_finish >/dev/null 2>&1 && _pulse_merge_queue_finish "$queue_result"
			return "$stage_rc"
		fi
	done
	stage_rc=0
	_pmp_run_timed_stage _pmp_stage_finalize_merge || stage_rc=$?
	declare -F _pulse_merge_queue_finish >/dev/null 2>&1 && _pulse_merge_queue_finish "$stage_rc"
	return "$stage_rc"
}

#######################################
# Process a single PR by (slug, pr_number) tuple. Webhook entry point (t3038).
#
# Fetches the PR JSON for the given (slug, pr_number) and delegates to
# _process_single_ready_pr. Used by pulse-merge-webhook-receiver.sh to
# fire merge attempts immediately on GitHub webhook events
# (check_suite.completed, pull_request_review.submitted, pull_request.labeled)
# instead of waiting for the next pulse-merge-routine cycle.
#
# The 120s polling loop in pulse-merge-routine.sh remains as backstop —
# webhook-driven merges are an optimization, not a replacement.
#
# Args:
#   $1 - repo slug (owner/repo)
#   $2 - PR number
# Returns:
#   0 = merged successfully
#   1 = skipped (gate failure, non-mergeable, or PR not found)
#   2 = closed conflicting
#   3 = merge failed
#   4 = native auto-merge requested/deferred; no merge completed this cycle
#######################################
process_pr() {
	local repo_slug="$1"
	local pr_number="$2"

	if [[ -z "$repo_slug" || -z "$pr_number" ]]; then
		echo "[pulse-merge] process_pr: missing slug or PR number (slug='${repo_slug}', pr='${pr_number}')" >>"$LOGFILE"
		return 1
	fi
	if ! [[ "$pr_number" =~ ^[0-9]+$ ]]; then
		echo "[pulse-merge] process_pr: invalid PR number '${pr_number}' for ${repo_slug}" >>"$LOGFILE"
		return 1
	fi

	local queue_parent_context="${_PULSE_MERGE_QUEUE_CONTEXT:-}"
	local _PULSE_MERGE_QUEUE_CONTEXT="" _PULSE_MERGE_QUEUE_OWNED=0 _PULSE_MERGE_QUEUE_DIRTY=0
	if declare -F _pulse_merge_queue_begin >/dev/null 2>&1; then
		_pulse_merge_queue_begin "$repo_slug" "$pr_number" event "$queue_parent_context" || return 4
	fi

	# Fetch the PR JSON in the same shape _merge_ready_prs_for_repo uses and
	# synthesize a single-PR object. _process_single_ready_pr expects a compact
	# JSON object with metadata used by draft, label, stale, and repair-routing
	# gates.
	local pr_obj
	pr_obj=$(AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 AIDEVOPS_GH_REST_FIRST_READS=1 gh_pr_view "$pr_number" --repo "$repo_slug" \
		--json "$(_pulse_merge_ready_pr_json_fields)" 2>/dev/null) || pr_obj=""

	if [[ -z "$pr_obj" || "$pr_obj" == "null" ]]; then
		echo "[pulse-merge] process_pr: gh pr view failed for ${repo_slug}#${pr_number}" >>"$LOGFILE"
		declare -F _pulse_merge_queue_finish >/dev/null 2>&1 && _pulse_merge_queue_finish 1
		return 1
	fi

	# Verify state is OPEN — closed/merged PRs should not be re-processed.
	local pr_state
	pr_state=$(printf '%s' "$pr_obj" | jq -r '.state // ""' 2>/dev/null) || pr_state=""
	_pmp_normalize_pr_lifecycle_state_into pr_state "$pr_state"
	if [[ "$pr_state" != "OPEN" ]]; then
		echo "[pulse-merge] process_pr: PR ${repo_slug}#${pr_number} is not OPEN (state=${pr_state}) — skipping" >>"$LOGFILE"
		local queue_result=1
		case "$pr_state" in CLOSED|MERGED) queue_result=2 ;; esac
		declare -F _pulse_merge_queue_finish >/dev/null 2>&1 && _pulse_merge_queue_finish "$queue_result"
		return 1
	fi

	echo "[pulse-merge] process_pr: webhook-triggered merge attempt for ${repo_slug}#${pr_number} (t3038)" >>"$LOGFILE"
	local process_result=0
	# GH#38248: the child borrows this lease, so it reports a human-gated
	# acknowledgement here; the returned status stays the child's own.
	local _PMP_OWNER_QUEUE_FINISH_RESULT=""
	_process_single_ready_pr "$repo_slug" "$pr_obj" "" 1 || process_result=$?
	declare -F _pulse_merge_queue_finish >/dev/null 2>&1 && _pulse_merge_queue_finish "${_PMP_OWNER_QUEUE_FINISH_RESULT:-$process_result}"
	return "$process_result"
}

#######################################
# Extract linked issue number from a same-repository GitHub-native closing clause
# in the PR body. PR title metadata is not issue identity.
#
# Close keyword matching (GH#18098): only GitHub-native keywords trigger auto-close —
# bare GH#NNN references in "Related" sections do NOT.  GitHub's full keyword list:
# close, closes, closed, fix, fixes, fixed, resolve, resolves, resolved (case-insensitive).
# Cross-repository references use owner/repo#NNN and do not match the local #NNN
# shape below.
#
# Args: $1=PR number, $2=repo slug, $3=optional already-fetched body
# Returns: issue number on stdout, or empty if none found
#######################################
_extract_linked_issue() {
	local pr_number="$1"
	local repo_slug="$2"
	local supplied_body="${3-}"
	local pr_body=""
	if [[ "$#" -ge 3 ]]; then
		pr_body="$supplied_body"
	elif ! pr_body=$(gh_pr_view "$pr_number" --repo "$repo_slug" --json body --jq '.body // empty' 2>/dev/null); then
		echo "[pulse-wrapper] _extract_linked_issue: PR #${pr_number} in ${repo_slug} body metadata unavailable — no routing target" >>"$LOGFILE"
		return 1
	fi

	# Match GitHub-native close keywords in the PR body only (case-insensitive).
	# Matches: close/closes/closed, fix/fixes/fixed, resolve/resolves/resolved.
	# Does NOT match bare GH#NNN, "Related #NNN", "For #NNN", "Ref #NNN", or other
	# non-closing references. (GH#18098 + t2108)
	#
	# The body keyword is AUTHORITATIVE. A project-specific GH#NNN title prefix
	# must not override or contradict a single native closing target. (t2108)
	local body_issues="" body_issue=""
	body_issues=$(_gh_pr_body_closing_issues "$pr_body") || body_issues=""

	# No closing keyword in the body → return empty. The PR is intentionally
	# not closing any issue (planning-only PR, multi-PR roadmap, "For #NNN"
	# reference, etc.). _handle_post_merge_actions will skip the close path
	# when this returns empty. (t2108)
	if [[ -z "$body_issues" ]]; then
		return 0
	fi
	if [[ "$body_issues" == *$'\n'* ]]; then
		body_issues=$(_drop_closing_pull_request_refs "$repo_slug" "$body_issues")
	fi
	if [[ "$body_issues" == *$'\n'* ]]; then
		echo "[pulse-wrapper] _extract_linked_issue: PR #${pr_number} in ${repo_slug} has ambiguous closing issue identities — no routing target" >>"$LOGFILE"
		return 1
	fi
	body_issue="$body_issues"

	printf '%s' "$body_issue"
	return 0
}

#######################################
# Drop closing-keyword targets that are pull requests. GitHub closing keywords
# link issues only, so prose such as "close #<source-PR> as superseded" in a
# Dependabot replacement body must not make the real target ambiguous; that
# held a replacement PR unmerged and footprint-deferred every other Dependabot
# intake (GH#36704; workflow counterpart GH#36682). Only called when several
# candidates exist, so the single-target hot path makes no API calls. A number
# is dropped only on positive pull-request evidence; lookup failures keep it.
# Args: $1=repo slug, $2=newline-separated candidate numbers
# Output: remaining candidates, newline-separated
#######################################
_drop_closing_pull_request_refs() {
	local repo_slug="$1"
	local candidates="$2"
	_gh_drop_closing_pull_request_refs "$repo_slug" "$candidates"
	return $?
}

#######################################
# Resolve a work target for conflict repair/carry-forward, never issue closing.
# A native closing target wins; ambiguous or unavailable closing metadata must
# not fall back. Otherwise require one distinct local For/Ref or title identity.
# Mode explicit accepts standalone declarations, or a title corroborated by a
# visible For/Ref when no closing or explicit target exists.
# Returns 2 (not 1) when explicit issue references are ambiguous, so callers can
# report a specific reason instead of a generic metadata failure (t2449).
# Args: $1=PR number, $2=repo slug, $3=mode, $4=optional fetched body
#######################################
_extract_pr_work_issue() {
	local pr_number="$1"
	local repo_slug="$2"
	local mode="${3:-repair}"
	local supplied_body="${4-}"
	local closing_issue="" pr_body="" pr_title=""
	[[ "$repo_slug" =~ ^[^/]+/[^/]+$ ]] || return 1
	[[ "$mode" == "repair" || "$mode" == "explicit" ]] || return 1
	if [[ "$#" -ge 4 ]]; then
		pr_body="$supplied_body"
		closing_issue=$(_extract_linked_issue "$pr_number" "$repo_slug" "$pr_body") || return 1
	else
		closing_issue=$(_extract_linked_issue "$pr_number" "$repo_slug") || return 1
	fi
	if [[ -n "$closing_issue" ]]; then
		printf '%s' "$closing_issue"
		return 0
	fi
	if [[ "$#" -lt 4 ]]; then
		pr_body=$(gh_pr_view "$pr_number" --repo "$repo_slug" --json body --jq '.body // empty' 2>/dev/null) || return 1
	fi
	if [[ "$mode" == "explicit" ]]; then
		local explicit_issues=""
		explicit_issues=$(_gh_pr_body_explicit_issues "$pr_body") || return 1
		if [[ "$explicit_issues" == *$'\n'* || "$explicit_issues" == "ambiguous" ]]; then
			echo "[pulse-wrapper] _extract_pr_work_issue: PR #${pr_number} in ${repo_slug} has ambiguous explicit issue identities — no merge association" >>"$LOGFILE"
			return 2
		fi
		# aidevops:trust-boundary: never infer from the title alone or fall back
		# after ambiguous closing/explicit metadata or a closing body reference.
		if [[ -z "$explicit_issues" ]] && ! _pmpc_pr_body_has_closing_ref "$pr_number" "$repo_slug" "$pr_body"; then
			explicit_issues=$(_pmpc_corroborated_target "$pr_number" "$repo_slug" "$pr_body") || explicit_issues=""
		fi
		printf '%s' "$explicit_issues"
		return 0
	fi
	pr_title=$(gh_pr_view "$pr_number" --repo "$repo_slug" --json title --jq '.title // empty' 2>/dev/null) || return 1

	local body_issues="" title_issue="" work_issues=""
	body_issues=$(printf '%s' "$pr_body" \
		| grep -ioE '(^|[^[:alnum:]_])(For|Ref)[[:space:]]+#[0-9]+' \
		| grep -oE '[0-9]+' | sort -u) || body_issues=""
	title_issue=$(printf '%s' "$pr_title" \
		| grep -oE '^(t[0-9]+|GH#[0-9]+)([^[:alnum:]_]|$)' \
		| grep -oE '[0-9]+') || title_issue=""
	work_issues=$(printf '%s\n%s\n' "$body_issues" "$title_issue" | grep -E '^[0-9]+$' | sort -u) || work_issues=""
	if [[ "$work_issues" == *$'\n'* ]]; then
		echo "[pulse-wrapper] _extract_pr_work_issue: PR #${pr_number} in ${repo_slug} has ambiguous work issue identities — no routing target" >>"$LOGFILE"
		return 1
	fi
	printf '%s' "$work_issues"
	return 0
}

#######################################
# Extract the worker's merge summary from PR comments.
#
# Workers post a structured comment tagged with <!-- MERGE_SUMMARY -->
# on the PR at creation time (full-loop.md step 4.2.1). This function
# finds the most recent such comment and returns its body (without the
# HTML tag) for use in closing comments.
#
# Args: $1=PR number, $2=repo slug
# Output: merge summary text on stdout (empty if none found)
#######################################
_extract_merge_summary() {
	local pr_number="$1"
	local repo_slug="$2"

	# Strategy 1: Look for explicit MERGE_SUMMARY tagged comment (richest content)
	local summary
	summary=$(gh api "repos/${repo_slug}/issues/${pr_number}/comments" \
		--jq '[.[] | select(.body | test("<!-- MERGE_SUMMARY -->"))] | last | .body // empty' \
		2>/dev/null) || summary=""

	if [[ -n "$summary" ]]; then
		# Strip the HTML marker tag
		summary=$(printf '%s' "$summary" | sed 's/<!-- MERGE_SUMMARY -->//')
		# Strip the worker's "written at PR creation time" note if present
		summary=$(printf '%s' "$summary" | sed '/written by the worker at PR creation time/d')
		printf '%s' "$summary"
		return 0
	fi

	# Strategy 2: Extract from PR body (always present, created atomically with PR).
	# Workers skip the MERGE_SUMMARY comment ~65% of the time, but the PR body
	# always contains a useful description of what was done (GH#17503).
	local pr_body
	pr_body=$(gh_pr_view "$pr_number" --repo "$repo_slug" \
		--json body --jq '.body // empty' 2>/dev/null) || pr_body=""

	if [[ -z "$pr_body" ]]; then
		return 0
	fi

	# Strip auto-generated bot content (CodeRabbit, SonarCloud, Codacy, etc.)
	# These start with <!-- This is an auto-generated comment or similar markers
	pr_body=$(printf '%s\n' "$pr_body" | sed '/<!-- This is an auto-generated comment/,$d')

	# Strip Closes/Fixes/Resolves #NNN (the closing comment adds its own PR reference)
	pr_body=$(printf '%s\n' "$pr_body" | sed -E 's/(Closes|Fixes|Resolves) #[0-9]+[[:space:]]*//')

	# Trim leading/trailing blank lines (BSD sed compatible)
	pr_body=$(printf '%s\n' "$pr_body" | sed '/./,$!d' | sed -E '/^[[:space:]]*$/{ N; }' | sed -E '/^[[:space:]]*$/d')

	# Only use if there's meaningful content left (more than just whitespace)
	if [[ -n "$pr_body" ]] && [[ "$(printf '%s' "$pr_body" | tr -d '[:space:]')" != "" ]]; then
		printf '%s' "$pr_body"
	fi

	return 0
}
