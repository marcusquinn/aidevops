#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# pulse-merge-process-routing.sh — Fix-Worker Routing for Merge-Pass PRs
# =============================================================================
# Routes review, conflict, CI and runtime-pending repairs to fix workers
# (t2203): linked-issue resolution, interactive PR work-issue recovery,
# origin trust checks, terminal-feedback guards, deferred retries, and the
# review-blocked CI repair lane that never falls through toward merge.
#
# Usage: source "${SCRIPT_DIR}/pulse-merge-process-routing.sh"
#        (sourced by pulse-merge-process.sh; split out for GH#27171)
#
# Dependencies:
#   - shared-constants.sh (gh_pr_view, gh_pr_list, etc.)
#   - LOGFILE (defaulted by pulse-merge-process.sh)
#   - pulse-merge-feedback.sh (_dispatch_pr_fix_worker, _dispatch_ci_fix_worker, ...)
#   - pulse-merge-conflict.sh (_interactive_pr_is_stale, _interactive_pr_trigger_handover)
#   - pulse-merge-process-update-branch.sh (_attempt_pr_ci_rebase_retry)
#
# Part of aidevops framework: https://aidevops.sh
# Library only: sourced, never executed directly.

# Include guard
[[ -n "${_PULSE_MERGE_PROCESS_ROUTING_LOADED:-}" ]] && return 0
_PULSE_MERGE_PROCESS_ROUTING_LOADED=1

# --- Functions ---

#######################################
# Keep a converged CHANGES_REQUESTED PR on a strictly non-merge path while
# evaluating bounded branch refresh and CI repair. All caller-side trust gates
# have already passed for the exact PR/head; the CI router independently binds
# actionable terminal failures to the live head before dispatch.
#
# Args: $1=pr_number, $2=repo_slug, $3=base_ref, $4=head_sha,
#       $5=linked_issue, $6=pr_labels, $7=updated_at, $8=repair_mode
# Returns: 1 always so review-blocked PRs never fall through toward merge.
#######################################
_handle_review_blocked_ci_repair() {
	local pr_number="$1"
	local repo_slug="$2"
	local base_ref="$3"
	local head_sha="$4"
	local linked_issue="$5"
	local pr_labels="$6"
	local updated_at="$7"
	local repair_mode="$8"
	local ci_rebase_only="${PULSE_REVIEW_GATE_MODE_CI_REBASE_ONLY:-ci-rebase-only}"
	local ci_repair_only="${PULSE_REVIEW_GATE_MODE_CI_REPAIR_ONLY:-ci-repair-only}"
	local route_rc=0

	if [[ "${DRY_RUN:-0}" == "1" ]]; then
		echo "[pulse-wrapper] DRY-RUN: PR #${pr_number} in ${repo_slug} remains CHANGES_REQUESTED; would evaluate ${repair_mode}" >>"$LOGFILE"
		return 1
	fi
	if _attempt_pr_ci_rebase_retry "$pr_number" "$repo_slug" "$base_ref" "$head_sha" "review-repair"; then
		return 1
	fi
	if [[ "$repair_mode" == "$ci_rebase_only" ]]; then
		echo "[pulse-wrapper] Merge pass: preserving PR #${pr_number} in ${repo_slug} — CHANGES_REQUESTED remains blocking and strict CI-drift rebase was not eligible or did not succeed" >>"$LOGFILE"
		return 1
	fi
	if [[ "$repair_mode" != "$ci_repair_only" ]]; then
		echo "[pulse-wrapper] Merge pass: preserving PR #${pr_number} in ${repo_slug} — unknown review-blocked CI repair mode ${repair_mode}" >>"$LOGFILE"
		return 1
	fi
	if _pr_required_checks_pass "$pr_number" "$repo_slug"; then
		echo "[pulse-wrapper] Merge pass: preserving PR #${pr_number} in ${repo_slug} — CHANGES_REQUESTED remains blocking and required checks do not need CI repair" >>"$LOGFILE"
		return 1
	fi

	_route_pr_to_fix_worker "$pr_number" "$repo_slug" "$linked_issue" "ci" "$pr_labels" "" "$updated_at" "$head_sha" || route_rc=$?
	if [[ "$route_rc" -eq "${PULSE_FEEDBACK_ROUTE_DEFERRED_RC:-75}" \
		|| "$route_rc" -eq "${PULSE_FEEDBACK_ROUTE_MAINTAINER_RC:-76}" ]]; then
		echo "[pulse-wrapper] Merge pass: CI repair-only route for PR #${pr_number} in ${repo_slug} remains partial; preserving the PR for retry or maintainer review" >>"$LOGFILE"
	else
		echo "[pulse-wrapper] Merge pass: preserving PR #${pr_number} in ${repo_slug} — CHANGES_REQUESTED remains blocking after trust-gated CI repair evaluation" >>"$LOGFILE"
	fi
	return 1
}

_dispatch_pr_repair_by_kind() {
	local kind="$1"
	local pr_number="$2"
	local repo_slug="$3"
	local linked_issue="$4"
	local pr_title="$5"
	local checks_json="$6"
	local dispatch_rc=0
	case "$kind" in
		review) _dispatch_pr_fix_worker "$pr_number" "$repo_slug" "$linked_issue" || dispatch_rc=$? ;;
		conflict) _dispatch_conflict_fix_worker "$pr_number" "$repo_slug" "$linked_issue" "$pr_title" || dispatch_rc=$? ;;
		ci) _dispatch_ci_fix_worker "$pr_number" "$repo_slug" "$linked_issue" "$checks_json" || dispatch_rc=$? ;;
		runtime-pending-legacy) _dispatch_runtime_pending_completion_worker "$pr_number" "$repo_slug" "$linked_issue" || dispatch_rc=$? ;;
		runtime-verify-high) _dispatch_runtime_verify_high_worker "$pr_number" "$repo_slug" "$linked_issue" || dispatch_rc=$? ;;
		pr-rework) _dispatch_pr_rework_worker "$pr_number" "$repo_slug" "$linked_issue" || dispatch_rc=$? ;;
	esac
	return "$dispatch_rc"
}

_route_issue_origin_is_trusted() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local fallback_pr_author=""
	fallback_pr_author=$(gh_pr_view "$pr_number" --repo "$repo_slug" \
		--json author --jq '.author.login // ""' 2>/dev/null) || fallback_pr_author=""
	#aidevops:trust-boundary — issue-origin fallback is only for same-repo collaborator PRs whose PR labels lost origin metadata.
	if [[ -z "$fallback_pr_author" ]] \
		|| ! declare -F _is_collaborator_author >/dev/null 2>&1 \
		|| ! _is_collaborator_author "$fallback_pr_author" "$repo_slug"; then
		echo "[pulse-wrapper] _route_pr_to_fix_worker: PR #${pr_number} in ${repo_slug} linked issue #${linked_issue} has origin:worker but PR author trust could not be confirmed" >>"$LOGFILE"
		return 1
	fi
	if ! declare -F set_origin_label >/dev/null 2>&1 \
		|| ! set_origin_label "$pr_number" "$repo_slug" worker --pr >/dev/null 2>&1; then
		echo "[pulse-wrapper] _route_pr_to_fix_worker: PR #${pr_number} in ${repo_slug} trusted linked issue #${linked_issue} has origin:worker, but PR origin reconciliation failed — deferring routing" >>"$LOGFILE"
		return "${PULSE_FEEDBACK_ROUTE_DEFERRED_RC:-75}"
	fi
	local reconciled_labels=""
	if ! reconciled_labels=$(gh_pr_view "$pr_number" --repo "$repo_slug" \
		--json labels --jq '[.labels[].name] | join(",")' 2>/dev/null); then
		echo "[pulse-wrapper] _route_pr_to_fix_worker: PR #${pr_number} in ${repo_slug} origin:worker reconciliation from trusted linked issue #${linked_issue} was not verified — deferring routing" >>"$LOGFILE"
		return "${PULSE_FEEDBACK_ROUTE_DEFERRED_RC:-75}"
	fi
	local reconciled_label_list=",${reconciled_labels},"
	if [[ "$reconciled_label_list" != *"$_PMP_ORIGIN_WORKER_PATTERN"* \
		|| "$reconciled_label_list" == *"$_PMP_ORIGIN_INTERACTIVE_PATTERN"* \
		|| "$reconciled_label_list" == *"$_PMP_ORIGIN_TAKEOVER_PATTERN"* ]]; then
		echo "[pulse-wrapper] _route_pr_to_fix_worker: PR #${pr_number} in ${repo_slug} origin:worker reconciliation from trusted linked issue #${linked_issue} was not verified — deferring routing" >>"$LOGFILE"
		return "${PULSE_FEEDBACK_ROUTE_DEFERRED_RC:-75}"
	fi
	echo "[pulse-wrapper] _route_pr_to_fix_worker: PR #${pr_number} in ${repo_slug} restored origin:worker from trusted linked issue #${linked_issue}" >>"$LOGFILE"
	return 0
}

_route_pr_issue_supplies_worker_origin() {
	local label_list="$1"
	local issue_labels="$2"
	[[ "$label_list" != *"$_PMP_ORIGIN_WORKER_PATTERN"* \
		&& "$label_list" != *"$_PMP_ORIGIN_TAKEOVER_PATTERN"* \
		&& "$label_list" != *"$_PMP_ORIGIN_INTERACTIVE_PATTERN"* \
		&& ",${issue_labels}," == *"$_PMP_ORIGIN_WORKER_PATTERN"* ]]
}

_route_pr_log_unroutable() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local kind="$4"
	local label_list="$5"
	if [[ "$label_list" == *"$_PMP_ORIGIN_INTERACTIVE_PATTERN"* ]]; then
		echo "[pulse-wrapper] _route_pr_to_fix_worker: PR #${pr_number} in ${repo_slug} retains active origin:interactive ownership; ${kind} repair routing is not eligible" >>"$LOGFILE"
	else
		echo "[pulse-wrapper] _route_pr_to_fix_worker: PR #${pr_number} in ${repo_slug} and linked issue #${linked_issue} have no trusted origin metadata for ${kind} repair routing" >>"$LOGFILE"
	fi
	return 0
}

_route_pr_has_linked_issue() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local kind="$4"
	[[ -n "$linked_issue" ]] && return 0
	echo "[pulse-wrapper] _route_pr_to_fix_worker: PR #${pr_number} in ${repo_slug} has no linked issue for ${kind} repair routing" >>"$LOGFILE"
	return 1
}

# Recover a tracking issue only for an aged, trusted interactive PR. The issue
# stays non-dispatchable until its closing link is persisted and the normal
# handover/claim gates have passed; draft handover then releases it
# (_interactive_handover_release_tracking_issue, GH#39908). A deterministic title + marker recovers a
# successful create followed by a failed PR edit without creating another issue.
_recover_interactive_pr_work_issue() {
	local pr_number="$1"
	local repo_slug="$2"
	local meta="" author="" title="Track interactive PR #${pr_number}" matches="" issue="" issue_meta=""
	local marker="<!-- pulse-interactive-tracking:${pr_number} -->"
	local body_file="" files="" created="" existing="" live_meta="" refusal=""
	[[ "${DRY_RUN:-0}" != "1" ]] || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" dry-run; return 1; }
	[[ "${AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE:-enforce}" == "enforce" ]] || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" mode-not-enforce; return 1; }
	meta=$(gh pr view "$pr_number" --repo "$repo_slug" --json state,author,labels,body,url,headRefOid) || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" pr-metadata-unavailable; return 1; }
	refusal=$(printf '%s' "$meta" | jq -r 'if .state != "OPEN" then "pr-not-open"
		elif ([.labels[].name] | index("origin:interactive")) == null then "origin-interactive-missing"
		else [.labels[].name | select(. == "no-takeover" or . == "needs-maintainer-review" or
		. == "external-contributor" or . == "hold-for-review")][0] // empty end') || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" pr-metadata-invalid; return 1; }
	[[ -z "$refusal" ]] || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" "$refusal"; return 1; }
	#aidevops:trust-boundary — labels alone cannot authorize creation or takeover.
	author=$(printf '%s' "$meta" | jq -r '.author.login // empty')
	[[ -n "$author" ]] && _is_collaborator_author "$author" "$repo_slug" || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" author-not-collaborator; return 1; }
	_interactive_pr_is_stale "$pr_number" "$repo_slug" "" "" "" 1 || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" "${_INTERACTIVE_PR_STALE_REFUSAL:-age-or-claim-not-eligible}"; return 1; }
	# For/Ref and legacy task-title numbers can name PRs or closed issues.
	# Only an open issue is reusable; unreadable metadata must fail closed.
	existing=$(_extract_pr_work_issue "$pr_number" "$repo_slug") || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" work-link-unavailable-or-ambiguous; return 1; }
	if [[ -n "$existing" ]]; then
		issue_meta=$(gh api "repos/${repo_slug}/issues/${existing}") || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" work-issue-metadata-unavailable; return 1; }
		# GH#42928: a For/Ref parent/research/held issue is never a work issue;
		# fall through to the deterministic tracking issue so Ref stays valid.
		if printf '%s' "$issue_meta" | jq -e 'type == ({} | type) and .pull_request == null and .state == "open"
			and (([.labels[]? | (if type == "object" then .name else . end)]
			| map(select(. == "parent-task" or . == "no-auto-dispatch" or . == "persistent" or . == "research"))
			| length) == 0)' >/dev/null; then
			issue="$existing"
		fi
	fi
	if [[ -z "$issue" ]]; then
		matches=$(gh api -X GET search/issues -f q="repo:${repo_slug} is:issue in:title \"${title}\"") || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" tracking-search-failed; return 1; }
		printf '%s' "$matches" | jq -e 'select(.incomplete_results == false) | .items | arrays' >/dev/null || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" tracking-search-incomplete; return 1; }
		issue=$(printf '%s' "$matches" | jq -r --arg title "$title" '.items[] | select(.title == $title) | .number') || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" tracking-search-invalid; return 1; }
	# Ambiguous search results must never choose somebody else's issue.
	[[ "$issue" != *$'\n'* ]] || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" tracking-search-ambiguous; return 1; }
	if [[ -n "$issue" ]]; then
		issue_meta=$(gh api "repos/${repo_slug}/issues/${issue}") || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" tracking-metadata-unavailable; return 1; }
		printf '%s' "$issue_meta" | jq -e --arg marker "$marker" '.pull_request == null and .state == "open" and (.body | contains($marker))' >/dev/null || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" tracking-issue-not-open-or-marker-mismatch; return 1; }
		author=$(printf '%s' "$issue_meta" | jq -r '.user.login // empty')
		_is_collaborator_author "$author" "$repo_slug" || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" tracking-author-not-collaborator; return 1; }
	else
		files=$(gh api --paginate "repos/${repo_slug}/pulls/${pr_number}/files" --jq '.[].filename') || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" pr-files-unavailable; return 1; }
		[[ -n "$files" ]] || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" pr-files-empty; return 1; }
		body_file=$(mktemp) || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" tracking-tempfile-failed; return 1; }
		{
			printf '%s\n\n## Outcome\n\nComplete existing interactive PR %s through its existing CI, review and merge gates. Preserve its commits; repair only evidenced failures.\n\n### Files Scope\n' "$marker" "$(printf '%s' "$meta" | jq -r '.url')"
			# shellcheck disable=SC2016 # Markdown code spans, not shell substitution
			while IFS= read -r existing; do printf -- '- `%s`\n' "$existing"; done <<<"$files"
			printf '\n### Verification\n\nUse the existing checks and verification documented on the source PR; inspect its exact-head CI and review feedback before repair. Do not bypass approval or security gates.\n'
			printf '\n### Recovery state\n\nInitially blocked pending verified PR linkage. Pulse owns linkage recovery; once the closing link is verified and the stale draft is handed over (origin:worker-takeover), the pulse releases this issue to available + auto-dispatch for one exact-head continuation of the source PR (GH#39908). No independent dispatch before that transition.\n'
		} >"$body_file"
		local create_rc=0
		created=$(gh_create_issue --repo "$repo_slug" --title "$title" --label origin:interactive --label status:blocked --body-file "$body_file") || create_rc=$?
		rm -f "$body_file"
		[[ "$create_rc" -eq 0 ]] || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" tracking-create-failed; return 1; }
		issue="${created##*/}"
	fi
	fi
	[[ "$issue" =~ ^[0-9]+$ ]] || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" tracking-number-invalid; return 1; }
	# Do not overwrite concurrent body edits, new commits or newly applied holds.
	live_meta=$(gh pr view "$pr_number" --repo "$repo_slug" --json state,author,labels,body,url,headRefOid) || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" pr-recheck-unavailable; return 1; }
	[[ "$(printf '%s' "$meta" | jq -Sc .)" == "$(printf '%s' "$live_meta" | jq -Sc .)" ]] || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" pr-changed-during-recovery; return 1; }
	local pr_body="" existing_closing=""
	pr_body=$(printf '%s' "$meta" | jq -r '.body // ""')
	# GH#41966: idempotency guard — do not append duplicate Resolves #N when
	# the PR body already carries a closing keyword targeting this issue.
	if existing_closing=$(_extract_linked_issue "$pr_number" "$repo_slug" "$pr_body") && [[ "$existing_closing" == "$issue" ]]; then
		printf '%s' "$issue"
		return 0
	fi
	body_file=$(mktemp) || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" linkage-tempfile-failed; return 1; }
	printf '%s\n\nResolves #%s\n' "$pr_body" "$issue" >"$body_file"
	local edit_rc=0
	gh_pr_edit_safe "$pr_number" --repo "$repo_slug" --body-file "$body_file" >/dev/null || edit_rc=$?
	rm -f "$body_file"
	[[ "$edit_rc" -eq 0 ]] || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" linkage-edit-failed; return 1; }
	existing=$(_extract_linked_issue "$pr_number" "$repo_slug") || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" linkage-read-failed; return 1; }
	[[ "$existing" == "$issue" ]] || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" linkage-not-confirmed; return 1; }
	printf '%s' "$issue"
	return 0
}

# Conflict checkpoints intentionally use For/Ref, not closing keywords.
# Resolve independently of the caller's closing-only target, retaining the
# existing linked-issue validation and all later routing guards (GH#33763).
# Partial worker deliveries also declare their work issue with a standalone
# For/Ref line. The merge gates already associate that explicit identity, so
# CI/review repair must use it too or the PR is stranded with failing checks
# and no route (GH#36260). It is a repair target only, never closure authority.
_route_pr_resolve_work_issue() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local kind="$4"
	if [[ "$kind" == "conflict" ]]; then
		linked_issue=$(_extract_pr_work_issue "$pr_number" "$repo_slug") || return 1
	elif [[ -z "$linked_issue" ]]; then
		linked_issue=$(_extract_pr_work_issue "$pr_number" "$repo_slug" explicit) || linked_issue=""
	fi
	if [[ -z "$linked_issue" ]]; then
		# Fall through so an unroutable PR always logs why, every cycle.
		linked_issue=$(_recover_interactive_pr_work_issue "$pr_number" "$repo_slug") || linked_issue=""
	fi
	_route_pr_has_linked_issue "$pr_number" "$repo_slug" "$linked_issue" "$kind" || return 1
	printf '%s' "$linked_issue"
	return 0
}

_route_pr_issue_labels_for_dispatch() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local issue_meta=""
	local issue_labels=""

	if ! issue_meta=$(gh api "repos/${repo_slug}/issues/${linked_issue}" 2>/dev/null); then
		echo "[pulse-wrapper] _route_pr_to_fix_worker: linked issue #${linked_issue} metadata unavailable for PR #${pr_number} in ${repo_slug} — refusing destructive routing" >>"$LOGFILE"
		return "${PULSE_FEEDBACK_ROUTE_DEFERRED_RC:-75}"
	fi
	# The issues endpoint also returns pull requests. Never dispatch feedback to
	# another PR merely because a For/Ref declaration names its number.
	if ! printf '%s' "$issue_meta" | jq -e 'type == ({} | type) and (has("pull_request") | not)' >/dev/null 2>&1; then
		echo "[pulse-wrapper] _route_pr_to_fix_worker: target #${linked_issue} for PR #${pr_number} in ${repo_slug} is not a verified issue — refusing destructive routing" >>"$LOGFILE"
		return 1
	fi
	issue_labels=$(printf '%s' "$issue_meta" | jq -er '[.labels[].name] | join(",")') || return "${PULSE_FEEDBACK_ROUTE_DEFERRED_RC:-75}"
	[[ ",${issue_labels}," != *",needs-maintainer-review,"* ]] || return 1
	printf '%s\n' "$issue_labels"
	return 0
}

_route_pr_feedback_terminal_guard() {
	local has_routed_label="$1"
	local pr_number="$2"
	local repo_slug="$3"
	local linked_issue="$4"
	local kind="$5"
	local routed_label="$6"

	[[ "$has_routed_label" -eq 1 ]] || return 0
	# Review routing owns finer-grained idempotency: immutable review/comment
	# evidence distinguishes a genuinely new review generation from a replay.
	# The PR-level terminal label therefore cannot permanently suppress review
	# inspection. Conflict and CI routes remain terminal per PR/head.
	[[ "$kind" != "review" ]] || return 0
	if ! declare -F _feedback_route_guard_existing_terminal_label >/dev/null 2>&1; then
		echo "[pulse-wrapper] _route_pr_to_fix_worker: feedback finalizer unavailable behind ${routed_label} on PR #${pr_number} in ${repo_slug}" >>"$LOGFILE"
		return "${PULSE_FEEDBACK_ROUTE_DEFERRED_RC:-75}"
	fi
	_feedback_route_guard_existing_terminal_label "$pr_number" "$repo_slug" "$linked_issue" "$kind"
	return $?
}

_route_pr_preserve_deferred_retry() {
	local route_rc="$1"
	local pr_number="$2"
	local repo_slug="$3"
	local linked_issue="$4"
	local kind="$5"
	local queue_action="unavailable"

	[[ "$route_rc" -eq "${PULSE_FEEDBACK_ROUTE_DEFERRED_RC:-75}" ]] || return "$route_rc"
	if declare -F _pulse_merge_queue_defer >/dev/null 2>&1; then
		queue_action=$(_pulse_merge_queue_defer "$repo_slug" "$pr_number" 2>>"$LOGFILE") || queue_action="unavailable"
	elif declare -F _pulse_merge_queue_enqueue >/dev/null 2>&1; then
		queue_action=$(_pulse_merge_queue_enqueue "$repo_slug" "$pr_number" 2>>"$LOGFILE") || queue_action="unavailable"
	fi
	echo "[pulse-wrapper] _route_pr_to_fix_worker: preserved deferred ${kind} route for PR #${pr_number} and issue #${linked_issue} in ${repo_slug} (retry_hint=${queue_action})" >>"$LOGFILE"
	return "${PULSE_FEEDBACK_ROUTE_DEFERRED_RC:-75}"
}

_route_pr_issue_labels_with_retry() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local kind="$4"
	local issue_labels=""
	local route_rc=0

	issue_labels=$(_route_pr_issue_labels_for_dispatch "$pr_number" "$repo_slug" "$linked_issue") || route_rc=$?
	if [[ "$route_rc" -ne 0 ]]; then
		_route_pr_preserve_deferred_retry "$route_rc" "$pr_number" "$repo_slug" "$linked_issue" "$kind"
		return $?
	fi
	printf '%s' "$issue_labels"
	return 0
}

_route_pr_guard_and_dispatch_with_retry() {
	local has_routed_label="$1"
	local pr_number="$2"
	local repo_slug="$3"
	local linked_issue="$4"
	local kind="$5"
	local routed_label="$6"
	local pr_title="$7"
	local checks_json="$8"
	local repair_labels="${9:-}"
	local repair_head="${10:-}"
	local route_rc=0

	# Classify closed issues before recovering old terminal markers or dispatching.
	_feedback_route_guard_closed_issue "$pr_number" "$repo_slug" "$linked_issue" "$kind" || route_rc=$?
	# GH#38169: a worker-origin conflict first gets one bounded on-branch repair
	# attempt per head; the close-and-redispatch route below is the fallback.
	if [[ "$route_rc" -eq 0 && "$kind" == "conflict" && "$has_routed_label" -eq 0 && -n "$repair_labels" ]] \
		&& declare -F _route_pr_to_conflict_repair_worker >/dev/null 2>&1; then
		local repair_rc=0
		_route_pr_to_conflict_repair_worker "$pr_number" "$repo_slug" "$linked_issue" \
			"$repair_labels" "$repair_head" || repair_rc=$?
		[[ "$repair_rc" -ne "${PULSE_CONFLICT_REPAIR_ACTIVE_RC:-77}" ]] || return "$repair_rc"
		[[ "$repair_rc" -ne "${PULSE_FEEDBACK_ROUTE_DEFERRED_RC:-75}" ]] || route_rc="$repair_rc"
	fi
	if [[ "$route_rc" -eq 0 ]]; then
		_route_pr_feedback_terminal_guard "$has_routed_label" "$pr_number" "$repo_slug" \
			"$linked_issue" "$kind" "$routed_label" || route_rc=$?
	fi
	if [[ "$route_rc" -eq 0 ]]; then
		_dispatch_pr_repair_by_kind "$kind" "$pr_number" "$repo_slug" "$linked_issue" "$pr_title" "$checks_json" || route_rc=$?
	fi
	if [[ "$route_rc" -eq 0 || "$route_rc" -eq "${PULSE_FEEDBACK_ROUTE_MAINTAINER_RC:-76}" ]] \
		&& declare -F _pulse_merge_queue_finish >/dev/null 2>&1; then
		_pulse_merge_queue_finish 2
	fi
	_route_pr_preserve_deferred_retry "$route_rc" "$pr_number" "$repo_slug" "$linked_issue" "$kind"
	return $?
}

#######################################
# Route a PR to the appropriate fix worker based on origin label and kind.
#
# Consolidates the shared routing pattern used by the review, conflict, and CI
# gates. Each gate checks exclusion labels, then dispatches worker-origin PRs
# directly and hands over stale interactive PRs before dispatch.
#
# Args:
#   $1 = pr_number
#   $2 = repo_slug
#   $3 = linked_issue (empty string → no routing possible)
#   $4 = kind          (review | conflict | ci | runtime-pending-legacy | runtime-verify-high)
#   $5 = pr_labels     (optional — comma-separated; fetched if empty)
#   $6 = pr_title      (optional — passed to conflict dispatch)
#   $7 = updated_at    (optional — passed to staleness check)
#   $8 = head_ref_oid  (optional — passed to staleness check)
#   $9 = checks_json   (optional — head-bound terminal blocker evidence for CI repair)
#
# Returns: 0 if dispatched, 1 if not routable, 75 if finalization is deferred,
#          76 if ambiguous state was preserved for maintainer review, or
#          77 (conflict only) while an on-branch repair attempt owns the PR
#          (GH#38169, pulse-merge-conflict-repair.sh). Confirmed handovers
#          use the same bounded repair path as worker-origin PRs.
#
# Design: case-statement dispatch over kind — no dynamic function calls.
# Per-kind return semantics are handled by the CALLER, not here.
# t2203 — extracted from three inline blocks in _check_pr_merge_gates
# and _process_single_ready_pr.
#######################################
_route_pr_to_fix_worker() {
	local pr_number="$1" repo_slug="$2"
	local linked_issue="$3" kind="$4"
	local pr_labels="${5:-}" pr_title="${6:-}"
	local updated_at="${7:-}" head_ref_oid="${8:-}"
	local checks_json="${9:-}"
	local issue_labels=""
	local issue_has_worker_origin=0
	local label_list="" has_routed_label=0
	local takeover_pattern="$_PMP_ORIGIN_TAKEOVER_PATTERN"

	linked_issue=$(_route_pr_resolve_work_issue "$pr_number" "$repo_slug" "$linked_issue" "$kind") || return 1

	# Fetch labels if not provided by caller
	if [[ -z "$pr_labels" ]]; then
		if ! pr_labels=$(gh_pr_view "$pr_number" --repo "$repo_slug" \
			--json labels --jq '[.labels[].name] | join(",")' 2>/dev/null); then
			echo "[pulse-wrapper] _route_pr_to_fix_worker: current labels unavailable for PR #${pr_number} in ${repo_slug} — refusing destructive routing" >>"$LOGFILE"
			return 1
		fi
	fi
	label_list=",${pr_labels},"

	# Kind-specific "already routed" exclusion label
	local routed_label
	case "$kind" in
		review)   routed_label="review-routed-to-issue" ;;
		conflict) routed_label="conflict-feedback-routed" ;;
		ci)       routed_label="ci-feedback-routed" ;;
		runtime-pending-legacy) routed_label="runtime-pending-legacy-routed" ;;
		runtime-verify-high) routed_label="runtime-verify-high-routed" ;;
		pr-rework) routed_label="pr-rework-routed" ;;
		*)
			echo "[pulse-wrapper] _route_pr_to_fix_worker: unknown kind '${kind}'" >>"$LOGFILE"
			return 1
			;;
	esac

	# These labels preserve explicit human/external ownership before any route
	# recovery can inspect or mutate the PR and linked issue.
	if [[ "$label_list" == *",no-takeover,"* \
		|| "$label_list" == *",needs-maintainer-review,"* \
		|| "$label_list" == *",external-contributor,"* ]]; then
		return 1
	fi
	if [[ "$label_list" == *",${routed_label},"* ]]; then
		has_routed_label=1
	fi

	# A linked issue on explicit maintainer hold is never rewritten or reopened.
	issue_labels=$(_route_pr_issue_labels_with_retry "$pr_number" "$repo_slug" "$linked_issue" "$kind") || return $?

	if _route_pr_issue_supplies_worker_origin "$label_list" "$issue_labels"; then
		issue_has_worker_origin=1
	fi

	# Worker-origin PRs: dispatch directly
	if [[ ( -n "${_OW_LABEL_PAT:-}" && "$label_list" == *"${_OW_LABEL_PAT:-}"* ) ]] \
		|| [[ "$label_list" == *"$takeover_pattern"* ]] \
		|| [[ "$issue_has_worker_origin" -eq 1 ]]; then
		if [[ "$issue_has_worker_origin" -eq 1 ]]; then
			local origin_reconcile_rc=0
			_route_issue_origin_is_trusted "$pr_number" "$repo_slug" "$linked_issue" \
				|| origin_reconcile_rc=$?
			if [[ "$origin_reconcile_rc" -ne 0 ]]; then
				_route_pr_preserve_deferred_retry "$origin_reconcile_rc" "$pr_number" "$repo_slug" "$linked_issue" "$kind"
				return $?
			fi
		fi
		_route_pr_guard_and_dispatch_with_retry "$has_routed_label" "$pr_number" "$repo_slug" \
			"$linked_issue" "$kind" "$routed_label" "$pr_title" "$checks_json" \
			"${label_list}${issue_labels:+${issue_labels},}" "$head_ref_oid"
		return $?
	fi

	# Stale interactive PRs: handover first, then dispatch
	if [[ "$label_list" == *"$_PMP_ORIGIN_INTERACTIVE_PATTERN"* ]] \
		&& _interactive_pr_is_stale "$pr_number" "$repo_slug" "$updated_at" "$head_ref_oid" "" 0 "$kind"; then
		if ! _interactive_pr_trigger_handover "$pr_number" "$repo_slug"; then
			echo "[pulse-wrapper] _route_pr_to_fix_worker: interactive handover was not confirmed for PR #${pr_number} in ${repo_slug} — refusing destructive routing" >>"$LOGFILE"
			return 1
		fi
		if ! pr_labels=$(gh_pr_view "$pr_number" --repo "$repo_slug" \
			--json labels --jq '[.labels[].name] | join(",")' 2>/dev/null) \
			|| [[ ",${pr_labels}," != *"$takeover_pattern"* ]]; then
			echo "[pulse-wrapper] _route_pr_to_fix_worker: origin:worker-takeover not confirmed for PR #${pr_number} in ${repo_slug} — refusing destructive routing" >>"$LOGFILE"
			return 1
		fi
		_route_pr_guard_and_dispatch_with_retry "$has_routed_label" "$pr_number" "$repo_slug" \
			"$linked_issue" "$kind" "$routed_label" "$pr_title" "$checks_json" \
			",${pr_labels},${issue_labels}," "$head_ref_oid"
		return $?
	fi

	# Not routable (no matching origin label or not stale). Keep one bounded,
	# terminal diagnostic so a lost provenance label cannot become a silent loop.
	_route_pr_log_unroutable "$pr_number" "$repo_slug" "$linked_issue" "$kind" "$label_list"
	return 1
}
