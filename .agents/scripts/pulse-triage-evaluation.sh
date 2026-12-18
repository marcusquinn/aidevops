#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Pulse Triage Evaluation -- Consolidation and simplification label
# re-evaluation, child/PR existence checks, and comment filtering.
# =============================================================================
# Extracted from pulse-triage.sh as part of the file-size-debt split
# (parent: GH#21146, child: GH#21326).
#
# Functions in this sub-library:
#   - _clear_needs_consolidation_label
#   - _reevaluate_consolidation_labels
#   - _post_simplification_gate_cleared_comment
#   - _reevaluate_stale_continuations
#   - _reevaluate_simplification_labels
#   - _consolidation_live_interactive_claim
#   - _consolidation_child_exists
#   - _consolidation_resolving_pr_exists
#   - _consolidation_substantive_comments
#   - _format_consolidation_comments_section
#
# Usage: source "${SCRIPT_DIR}/pulse-triage-evaluation.sh"
#
# Dependencies:
#   - shared-constants.sh (print_error, print_info, etc.)
#   - pulse-triage-cache.sh (_gh_idempotent_comment)
#   - pulse-triage-dispatch.sh (_consolidation_lock_label_present — lazy resolution)
#   - LOGFILE, REPOS_JSON, ISSUE_CONSOLIDATION_COMMENT_MIN_CHARS,
#     ISSUE_CONSOLIDATION_COMMENT_THRESHOLD (set by orchestrator)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_PULSE_TRIAGE_EVALUATION_LIB_LOADED:-}" ]] && return 0
_PULSE_TRIAGE_EVALUATION_LIB_LOADED=1
_PTE_JSON_ARRAY_TYPE="array"
_PTE_JSON_OBJECT_TYPE="object"
_PTE_JSON_STRING_TYPE="string"
_PTE_ISSUE_OPEN_STATE="OPEN"
_PTE_STATUS_CLAIMED="status:claimed"
_PTE_STATUS_IN_PROGRESS="status:in-progress"
_PTE_STATUS_IN_REVIEW="status:in-review"
_PTE_STATUS_QUEUED="status:queued"

# Defensive SCRIPT_DIR fallback
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

# --- Functions ---

#######################################
# Return whether another deferrable label-maintenance unit may start.
#######################################
_pte_rest_core_deferrable_allows_next() {
	local context="$1"
	local budget_rc=0
	if [[ "${_LABEL_MAINTENANCE_DEADLINE:-}" =~ ^[0-9]+$ ]] && [[ "$(date +%s)" -ge "$_LABEL_MAINTENANCE_DEADLINE" ]]; then
		echo "[pulse-wrapper] Label maintenance: deadline reached at ${context}; resuming next cycle" >>"${LOGFILE:-/dev/null}"
		return 1
	fi
	if declare -F pulse_rest_core_priority_allows_next >/dev/null 2>&1; then
		pulse_rest_core_priority_allows_next deferrable "$context" || budget_rc=$?
	elif declare -F pulse_rest_core_priority_allows >/dev/null 2>&1; then
		pulse_rest_core_priority_allows deferrable || budget_rc=$?
	else
		return 0
	fi
	[[ "$budget_rc" -eq 0 ]] && return 0
	echo "[pulse-wrapper] Label maintenance: REST-core reserve reached at ${context}; remaining work deferred (GH#29742)" >>"${LOGFILE:-/dev/null}"
	return 1
}

# Cursor helpers are inert outside the orchestrated maintenance stage. Persist
# before work so a watchdog kill can repeat at most the current idempotent unit.
# Numeric phases distinguish backfill's lock sweep, metadata and label sweep.
_pte_label_cursor_write() {
	local slug="$1" phase="${2:-0}" issue="${3:-0}"
	[[ -n "${_LABEL_CURSOR_FILE:-}" ]] || return 0
	local tmp=""
	tmp=$(mktemp "${_LABEL_CURSOR_FILE}.XXXXXX") || return 1
	printf '%s %s %s\n' "$slug" "$phase" "$issue" >"$tmp"
	mv -f "$tmp" "$_LABEL_CURSOR_FILE" || return 1
	return 0
}

_pte_label_repos() {
	local rows="$1"
	# Earlier repositories already completed in this sweep. Unknown/deleted
	# resume repositories reset the pass rather than dropping the entire list.
	printf '%s\n' "$rows" | awk -F '|' -v start="${_LABEL_CURSOR_SLUG:-}" '
		NF { a[++n]=$0; if ($(1) == start) s=n }
		END { if (!s) s=1; for (i=s; i<=n; i++) print a[i] }'
	return 0
}

_pte_label_issue_start() {
	local slug="$1" phase="$2" issue="$3"
	if [[ "$slug" == "${_LABEL_CURSOR_SLUG:-}" ]]; then
		[[ "$phase" -lt "${_LABEL_CURSOR_PHASE:-0}" ]] && return 1
		if [[ "$phase" -eq "${_LABEL_CURSOR_PHASE:-0}" && "$issue" -lt "${_LABEL_CURSOR_ISSUE:-0}" ]]; then
			return 1
		fi
	fi
	_pte_label_cursor_write "$slug" "$phase" "$issue" || return 2
	return 0
}

_pte_label_phase_needed() {
	local slug="$1" phase="$2"
	[[ "$slug" == "${_LABEL_CURSOR_SLUG:-}" && "$phase" -lt "${_LABEL_CURSOR_PHASE:-0}" ]] && return 1
	return 0
}

_pte_label_pass_finished() {
	local deferred="$1"
	[[ -n "${_LABEL_CURSOR_FILE:-}" ]] || return 0
	if [[ "$deferred" -ne 0 ]]; then
		# GH#37986: the held-first step can stop before the sweep writes a cursor.
		local resume="sweep start"
		[[ ! -r "$_LABEL_CURSOR_FILE" ]] || resume=$(<"$_LABEL_CURSOR_FILE")
		echo "[pulse-wrapper] Label maintenance: partial ${_LABEL_MAINTENANCE_KEY:-}; resume ${resume}" >>"${LOGFILE:-/dev/null}"
		return 2
	fi
	rm -f "$_LABEL_CURSOR_FILE" || return 1
	return 0
}

#######################################
# GH#37986: held-first helpers. The per-repository sweeps below spend their
# slices listing repositories that hold nothing, so a held issue in a
# repository late in sweep order could wait for days. Each re-evaluation
# substage first re-checks the open issues that carry its label, found with
# one search call per group of five owners (the pattern tbr_discover in
# terminal-blocker-recovery-helper.sh uses), and only then starts its sweep.
# The sweep stays the safety net: a failed, incomplete, truncated or empty
# search never proves that nothing is held. Inside the orchestrated stage the
# step uses at most two thirds of the substage's time, so a long held list
# cannot keep the sweep from advancing its own cursor.
#######################################

# Print one compact JSON object {slug,number} per open issue carrying a label,
# for the owners of the given repository rows. The search index can lag an
# edit, so it only names candidates: the body is read later, per issue.
# Arguments: $1 - label, $2 - repo rows ("slug" or "slug|path", one per line)
# Returns: 0 when every owner group answered, 1 otherwise (found rows still print)
_pte_held_issues() {
	local label="$1" rows="$2"
	local owners="" line="" owner="" group="" result="" rc=0
	local -a owner_list=()
	owners=$(printf '%s\n' "$rows" | sed -n 's|^\([A-Za-z0-9_.-][A-Za-z0-9_.-]*\)/.*$|\1|p' | sort -fu)
	[[ -n "$owners" ]] || return 1
	while IFS= read -r line; do
		[[ -n "${line// /}" ]] || continue
		read -ra owner_list <<<"$line"
		group=""
		for owner in "${owner_list[@]}"; do
			group+=" user:${owner}"
		done
		if ! _pte_rest_core_deferrable_allows_next "held_query:${label}"; then
			rc=1
			break
		fi
		# One page per owner group bounds the query; the sweep covers the rest.
		# GitHub's incomplete_results flag is a failed read, never absence.
		result=$(gh api -X GET search/issues \
			-f q="is:issue is:open label:\"${label}\"${group}" \
			-f sort=created -f order=asc -f per_page=100 \
			--jq 'if .incomplete_results then error("incomplete search results") else .items[] | select(.pull_request == null) | {slug: (.repository_url | sub("^.*/repos/"; "")), number} | tojson end' \
			2>/dev/null) || {
			rc=1
			continue
		}
		[[ -z "$result" ]] || printf '%s\n' "$result"
	done < <(printf '%s\n' "$owners" | paste -d' ' - - - - -)
	return "$rc"
}

# Keep held issues that belong to the given repository rows, attach each row's
# slug and path, and start after the issue a previous run reached, so a slice
# that cannot finish the list does not re-check the same leading issues.
# Arguments: $1 - JSON lines from _pte_held_issues, $2 - repo rows
# Stdout: one compact JSON object {slug,path,number} per issue
_pte_held_issue_order() {
	local held="$1" rows="$2" cursor_slug="" cursor_issue=0
	local cursor_file="${_LABEL_CURSOR_FILE:+${_LABEL_CURSOR_FILE%.cursor}.held}"
	if [[ -n "$cursor_file" && -r "$cursor_file" ]]; then
		read -r cursor_slug cursor_issue <"$cursor_file" || true
		if [[ ! "$cursor_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ || ! "$cursor_issue" =~ ^[0-9]{1,9}$ ]]; then
			cursor_slug="" cursor_issue=0
		fi
	fi
	printf '%s\n' "$held" | jq -cs --arg rows "$rows" --arg slug "$cursor_slug" --arg issue "$cursor_issue" '
		($rows | split("\n") | map(select(length > 0) | split("|")
			| {key: (.[0] | ascii_downcase), value: {slug: .[0], path: (.[1] // "")}}) | from_entries) as $repos
		| [$slug, ($issue | tonumber)] as $cursor
		| map(objects
			| {slug: (.slug | strings), number: (.number | numbers)}
			| ($repos[.slug | ascii_downcase]) as $repo
			| select($repo != null)
			| {slug: $repo.slug, path: $repo.path, number})
		| unique_by([.slug, .number])
		| map(select([.slug, .number] > $cursor)) + map(select([.slug, .number] <= $cursor))
		| .[]' 2>/dev/null
	return 0
}

# Record the held issue being re-checked. Inert outside the orchestrated stage.
_pte_held_cursor_write() {
	local slug="$1" issue="$2"
	[[ -n "${_LABEL_CURSOR_FILE:-}" ]] || return 0
	local file="${_LABEL_CURSOR_FILE%.cursor}.held" tmp=""
	tmp=$(mktemp "${file}.XXXXXX") || return 1
	printf '%s %s\n' "$slug" "$issue" >"$tmp"
	mv -f "$tmp" "$file" || return 1
	return 0
}

# Re-check the held issues carrying a label before the caller's sweep.
# Arguments: $1 - label, $2 - repo rows, $3 - per-issue function called with
#   (number, slug, body, repo_path) that returns 0 when it cleared the label,
#   $4 - budget-gate context prefix, $5 - "current-body" when the function
#   measures the issue body: the step then reads the current body, one call
#   per issue, because a stale search result could clear a hold that a newer
#   body still earns. Otherwise the function receives an empty body.
# Sets in the caller's scope: _PTE_HELD_CLEARED (count), _PTE_HELD_DONE
#   (space-delimited "slug#number" keys the sweep skips in this run)
# Returns: 0 to continue with the sweep (also when the step used its time
#   share; the next run resumes after the last issue it reached), 2 when a
#   budget or deadline gate stopped the step (the caller defers the sweep)
_pte_reevaluate_held_issues() {
	local label="$1" rows="$2" evaluate_fn="$3" context="$4" body_source="${5:-}"
	local held="" issue="" body="" checked=0 rc=0
	local slug="" num="" rpath=""
	local now="" share_deadline=0 share_used=""
	if [[ "${_LABEL_MAINTENANCE_DEADLINE:-}" =~ ^[0-9]+$ ]] && now=$(date +%s 2>/dev/null) &&
		[[ "$now" =~ ^[0-9]+$ && "$now" -lt "$_LABEL_MAINTENANCE_DEADLINE" ]]; then
		share_deadline=$((now + (_LABEL_MAINTENANCE_DEADLINE - now) * 2 / 3))
	fi
	held=$(_pte_held_issues "$label" "$rows") || true
	[[ -n "$held" ]] || return 0
	while IFS= read -r issue; do
		[[ -n "$issue" ]] || continue
		# read assigns all three, empty when the row cannot be parsed.
		IFS=$'\t' read -r slug num rpath < <(jq -r '[.slug, .number, .path] | @tsv' <<<"$issue") || true
		[[ -n "$slug" && "$num" =~ ^[0-9]+$ ]] || continue
		if [[ "$share_deadline" -gt 0 ]] && now=$(date +%s 2>/dev/null) &&
			[[ "$now" =~ ^[0-9]+$ && "$now" -ge "$share_deadline" ]]; then
			share_used="; time share used, the sweep continues"
			break
		fi
		if ! _pte_rest_core_deferrable_allows_next "${context}:${slug}#${num}"; then
			rc=2
			break
		fi
		_pte_held_cursor_write "$slug" "$num" || true
		body=""
		if [[ "$body_source" == "current-body" ]]; then
			# A failed or empty read leaves the issue to the sweep, which
			# lists bodies itself.
			body=$(gh_issue_view "$num" --repo "$slug" --json body --jq '.body // ""' 2>/dev/null) || body=""
			[[ -n "$body" ]] || continue
		fi
		# Measure against the latest remote state, as the sweep does (t2433).
		[[ -z "$rpath" ]] || _pulse_refresh_repo "$rpath"
		if "$evaluate_fn" "$num" "$slug" "$body" "$rpath"; then
			_PTE_HELD_CLEARED=$((_PTE_HELD_CLEARED + 1))
		fi
		_PTE_HELD_DONE+="${slug}#${num} "
		checked=$((checked + 1))
	done < <(_pte_held_issue_order "$held" "$rows")
	if [[ "$checked" -gt 0 || -n "$share_used" ]]; then
		echo "[pulse-wrapper] Label maintenance: held-first ${label} re-checked ${checked} issue(s), cleared ${_PTE_HELD_CLEARED}${share_used} (GH#37986)" >>"${LOGFILE:-/dev/null}"
	fi
	return "$rc"
}

# t2161: Idempotently remove the `needs-consolidation` label from an issue
# and log the reason. Used by `_issue_needs_consolidation`'s two auto-clear
# branches (in-flight resolving PR + post-filter substantive_count drop).
# Extracted to keep the parent function under the per-function complexity
# threshold. Args: $1=issue_number $2=repo_slug $3=reason (free-text).
_clear_needs_consolidation_label() {
	local issue_number="$1"
	local repo_slug="$2"
	local reason="$3"
	gh issue edit "$issue_number" --repo "$repo_slug" \
		--remove-label "needs-consolidation" >/dev/null 2>&1 || true
	echo "[pulse-wrapper] Consolidation gate cleared for #${issue_number} (${repo_slug}) — ${reason}" >>"$LOGFILE"
	return 0
}

#######################################
# Return validated metadata used by consolidation ownership checks. A complete
# pre-fetched dispatch bundle avoids another API call; partial or absent input
# is refreshed because ownership is mutable safety state.
# Args: $1=issue_number $2=repo_slug $3=optional pre-fetched issue JSON
# Returns: 0 with metadata on stdout, 2 when ownership cannot be verified
#######################################
_consolidation_issue_ownership_metadata() {
	local issue_number="$1"
	local repo_slug="$2"
	local metadata="${3:-}"

	if ! printf '%s' "$metadata" | jq -e --arg object_type "$_PTE_JSON_OBJECT_TYPE" '
		type == $object_type and has("state") and has("labels") and has("assignees")
	' >/dev/null 2>&1; then
		metadata=$(gh issue view "$issue_number" --repo "$repo_slug" \
			--json state,labels,assignees 2>/dev/null) || return 2
	fi
	if ! printf '%s' "$metadata" | jq -e \
		--arg array_type "$_PTE_JSON_ARRAY_TYPE" \
		--arg object_type "$_PTE_JSON_OBJECT_TYPE" \
		--arg string_type "$_PTE_JSON_STRING_TYPE" '
		type == $object_type and
		(.state | type == $string_type and length > 0) and
		(.labels | type == $array_type) and
		all(.labels[]; .name | type == $string_type and length > 0) and
		(.assignees | type == $array_type) and
		all(.assignees[]; .login | type == $string_type and length > 0)
	' >/dev/null 2>&1; then
		return 2
	fi
	printf '%s' "$metadata"
	return 0
}

#######################################
# Return whether validated issue metadata carries active ownership. The label
# and assignee must both exist; stale recovery remains responsible for clearing
# abandoned lifecycle state before consolidation may resume.
# Args: $1=validated issue metadata JSON
# Returns: 0=active ownership, 1=no active ownership
#######################################
_consolidation_metadata_has_active_ownership() {
	local metadata="$1"
	printf '%s' "$metadata" | jq -e \
		--arg claimed "$_PTE_STATUS_CLAIMED" \
		--arg in_progress "$_PTE_STATUS_IN_PROGRESS" \
		--arg in_review "$_PTE_STATUS_IN_REVIEW" \
		--arg open_state "$_PTE_ISSUE_OPEN_STATE" \
		--arg queued "$_PTE_STATUS_QUEUED" '
		(.state | ascii_upcase) == $open_state and
		([.labels[].name] | any(. == $queued or . == $claimed or
			. == $in_progress or . == $in_review)) and
		(.assignees | length > 0)
	' >/dev/null 2>&1
}

#######################################
# Return whether an issue has a fresh, positively verified interactive claim.
# This mirrors stale-assignment recovery's ownership proof: a signed claim
# comment must be recent, its author must still be assigned, and the open
# issue must retain an active lifecycle status. API or timestamp ambiguity returns 2 so
# consolidation defers rather than creating a conflicting planning task.
# Args: $1=issue_number $2=repo_slug $3=optional validated issue metadata
# Returns: 0=live claim, 1=no live claim, 2=ambiguous read
#######################################
_consolidation_live_interactive_claim() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_meta_json="${3:-}" comments_json="" claim_record=""
	local claim_timestamp="" claim_author="" claim_epoch="" now_epoch=""
	local claim_age=0 stale_threshold="${INTERACTIVE_STALE_THRESHOLD_SECONDS:-7200}"

	comments_json=$(gh api "repos/${repo_slug}/issues/${issue_number}/comments" \
		--paginate --jq '.' 2>/dev/null) || return 2
	claim_record=$(printf '%s' "$comments_json" | jq -sr \
		--arg array_type "$_PTE_JSON_ARRAY_TYPE" '
		add
		| [.[] | if type == $array_type then .[] else . end]
		| [.[]
		 | select((.body // "") | contains("<!-- aidevops-interactive-claim/v1 -->"))
		 | [(.created_at // .createdAt // ""), (.user.login // .author.login // "")] | @tsv]
		| last // empty
	' 2>/dev/null) || return 2
	[[ -n "$claim_record" ]] || return 1
	if [[ -z "$issue_meta_json" ]]; then
		issue_meta_json=$(_consolidation_issue_ownership_metadata \
			"$issue_number" "$repo_slug") || return 2
	fi
	IFS=$'\t' read -r claim_timestamp claim_author <<<"$claim_record"
	[[ -n "$claim_timestamp" && -n "$claim_author" ]] || return 2
	claim_epoch=$(date -u -d "$claim_timestamp" +%s 2>/dev/null) ||
		claim_epoch=$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$claim_timestamp" +%s 2>/dev/null) || return 2
	now_epoch=$(date +%s) || return 2
	[[ "$claim_epoch" =~ ^[0-9]+$ && "$now_epoch" =~ ^[0-9]+$ && "$stale_threshold" =~ ^[0-9]+$ ]] || return 2
	claim_age=$((now_epoch - claim_epoch))
	[[ "$claim_age" -ge 0 && "$claim_age" -lt "$stale_threshold" ]] || return 1

	if printf '%s' "$issue_meta_json" | jq -e \
		--arg claimed "$_PTE_STATUS_CLAIMED" \
		--arg claimant "$claim_author" \
		--arg in_progress "$_PTE_STATUS_IN_PROGRESS" \
		--arg in_review "$_PTE_STATUS_IN_REVIEW" \
		--arg open_state "$_PTE_ISSUE_OPEN_STATE" '
		(.state | ascii_upcase) == $open_state and
		([.labels[]?.name] | any(. == $claimed or . == $in_progress or . == $in_review)) and
		([.assignees[]?.login] | index($claimant) != null)
	' >/dev/null 2>&1; then
		return 0
	fi
	return 1
}

# Manual holds are independent of live session claims. Re-read at mutation
# boundaries, including direct terminal-breaker routes that bypass dispatch.
_consolidation_dispatch_defers_for_manual_hold() {
	local issue_number="$1"
	local repo_slug="$2"
	local metadata=""
	metadata=$(gh issue view "$issue_number" --repo "$repo_slug" \
		--json state,labels,assignees 2>/dev/null) || metadata=""
	if ! printf '%s' "$metadata" | jq -e \
		--arg array_type "$_PTE_JSON_ARRAY_TYPE" \
		--arg object_type "$_PTE_JSON_OBJECT_TYPE" \
		--arg string_type "$_PTE_JSON_STRING_TYPE" '
		def nonempty_string: type == $string_type and length > 0;
		type == $object_type and (.state | nonempty_string) and
		(.labels | type == $array_type) and
		all(.labels[]; .name | nonempty_string)
	' >/dev/null 2>&1; then
		echo "[pulse-wrapper] Consolidation: unreadable parent hold state for #${issue_number} in ${repo_slug}; deferring dispatch" >>"$LOGFILE"
		return 0
	fi
	if printf '%s' "$metadata" | jq -e --arg open_state "$_PTE_ISSUE_OPEN_STATE" '
		((.state | ascii_upcase) != $open_state) or
		([.labels[].name] | any(. == "no-auto-dispatch" or
			. == "hold-for-review" or . == "no-takeover" or . == "on hold"))
	' >/dev/null 2>&1; then
		echo "[pulse-wrapper] Consolidation: manual hold or non-open parent #${issue_number} in ${repo_slug}; deferring dispatch" >>"$LOGFILE"
		return 0
	fi
	return 1
}

_consolidation_dispatch_defers_for_interactive_claim() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_meta_json="${3:-}"
	local interactive_claim_rc=0

	_consolidation_live_interactive_claim \
		"$issue_number" "$repo_slug" "$issue_meta_json" || interactive_claim_rc=$?
	if [[ "$interactive_claim_rc" -eq 0 || "$interactive_claim_rc" -eq 2 ]]; then
		echo "[pulse-wrapper] Consolidation: live or unreadable interactive ownership for #${issue_number} in ${repo_slug}; deferring dispatch" >>"$LOGFILE"
		return 0
	fi
	return 1
}

_consolidation_classification_defers_for_ownership() {
	local issue_number="$1"
	local repo_slug="$2"
	local pre_fetched_json="${3:-}"
	local was_already_labeled="$4"
	local issue_meta_json="" interactive_claim_rc=0

	issue_meta_json=$(_consolidation_issue_ownership_metadata \
		"$issue_number" "$repo_slug" "$pre_fetched_json") || issue_meta_json=""
	[[ -n "$issue_meta_json" ]] || return 0
	if _consolidation_metadata_has_active_ownership "$issue_meta_json"; then
		[[ "$was_already_labeled" != false ]] &&
			_clear_needs_consolidation_label "$issue_number" "$repo_slug" "active lifecycle ownership exists"
		return 0
	fi
	_consolidation_live_interactive_claim \
		"$issue_number" "$repo_slug" "$issue_meta_json" || interactive_claim_rc=$?
	if [[ "$interactive_claim_rc" -eq 0 ]]; then
		[[ "$was_already_labeled" != false ]] &&
			_clear_needs_consolidation_label "$issue_number" "$repo_slug" "live interactive claim exists"
		return 0
	fi
	[[ "$interactive_claim_rc" -eq 2 ]] && return 0
	return 1
}

_consolidation_dispatch_defers_for_active_ownership() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_meta_json=""

	issue_meta_json=$(_consolidation_issue_ownership_metadata \
		"$issue_number" "$repo_slug") || issue_meta_json=""
	if [[ -z "$issue_meta_json" ]]; then
		echo "[pulse-wrapper] Consolidation: unreadable active ownership for #${issue_number} in ${repo_slug}; deferring dispatch" >>"$LOGFILE"
		return 0
	fi
	if _consolidation_metadata_has_active_ownership "$issue_meta_json"; then
		echo "[pulse-wrapper] Consolidation: active lifecycle ownership for #${issue_number} in ${repo_slug}; deferring dispatch" >>"$LOGFILE"
		return 0
	fi
	_consolidation_dispatch_defers_for_interactive_claim \
		"$issue_number" "$repo_slug" "$issue_meta_json"
}

_consolidation_dispatch_preflight_skips() {
	local issue_number="$1"
	local repo_slug="$2"

	_consolidation_skip_if_resolved "$issue_number" "$repo_slug" && return 0
	if _consolidation_resolving_pr_exists "$issue_number" "$repo_slug"; then
		echo "[pulse-wrapper] Consolidation: in-flight resolving PR exists for #${issue_number} in ${repo_slug}; skipping dispatch (t2161)" >>"$LOGFILE"
		return 0
	fi
	return 1
}

#######################################
# Re-evaluate all needs-consolidation labeled issues across pulse repos.
# Issues filtered out by list_dispatchable_issue_candidates_json (needs-*
# exclusion) never reach dispatch_with_dedup, so the auto-clear logic in
# _issue_needs_consolidation can't fire. This pass runs them through the
# current filter and removes the label if they no longer trigger.
# One gh issue list per repo + one _issue_needs_consolidation call per labeled
# issue. Runs between the initial fill and the post-maintenance refill so this
# cross-repository sweep cannot delay already-eligible work (GH#28880).
#######################################
_pte_reevaluate_consolidation_issue() {
	local num="$1" slug="$2"
	local meta="" labels="" issue_body=""
	# GH#39503: held file-size-debt issues never reach dispatch_with_dedup, so
	# close them here once the remote file is measured below threshold.
	meta=$(gh issue view "$num" --repo "$slug" --json labels,body 2>/dev/null) || meta=""
	if [[ -n "$meta" ]]; then
		labels=$(printf '%s' "$meta" | jq -r '[.labels[].name] | join(",")' 2>/dev/null) || labels=""
		issue_body=$(printf '%s' "$meta" | jq -r '.body // ""' 2>/dev/null) || issue_body=""
		if declare -F _consolidation_skip_for_resolved_file_size_debt >/dev/null 2>&1 &&
			_consolidation_skip_for_resolved_file_size_debt "$num" "$slug" "$labels" "$issue_body"; then
			return 0
		fi
	fi
	# _issue_needs_consolidation returns 1 (no consolidation needed)
	# AND auto-clears the label when was_already_labeled=true
	_issue_needs_consolidation "$num" "$slug" && return 1
	return 0
}

_reevaluate_consolidation_labels() {
	local repos_json="$REPOS_JSON"
	[[ -f "$repos_json" ]] || return 0

	local total_cleared=0 rest_deferred=0
	local held_label="needs-consolidation"
	local repo_rows="" _PTE_HELD_CLEARED=0 _PTE_HELD_DONE=" "
	repo_rows=$(jq -r '.initialized_repos[] | select(.maintenance != false and .pulse == true and (.local_only // false) == false and .slug != "") | .slug' "$repos_json" 2>/dev/null)
	# GH#37986: held issues first, then the per-repository sweep.
	_pte_reevaluate_held_issues "$held_label" "$repo_rows" \
		_pte_reevaluate_consolidation_issue "consolidation_held_issue" || rest_deferred=1
	total_cleared="$_PTE_HELD_CLEARED"
	while IFS= read -r slug; do
		[[ "$rest_deferred" -eq 0 ]] || break
		[[ -n "$slug" ]] || continue
		_pte_label_issue_start "$slug" 0 0 || { [[ "$?" -eq 1 ]] || return 1; }
		if ! _pte_rest_core_deferrable_allows_next "consolidation_repo:${slug}"; then
			rest_deferred=1
			break
		fi
		local issues_json
		issues_json=$(gh_issue_list --repo "$slug" --state open \
			--label "$held_label" \
			--json number --limit 50 2>/dev/null) || { rest_deferred=1; break; }

		while IFS= read -r num; do
			[[ "$num" =~ ^[0-9]+$ ]] || continue
			# Already re-checked by the held-first step in this run.
			[[ "$_PTE_HELD_DONE" != *" ${slug}#${num} "* ]] || continue
			_pte_label_issue_start "$slug" 1 "$num" || { [[ "$?" -eq 1 ]] && continue; return 1; }
			if ! _pte_rest_core_deferrable_allows_next "consolidation_issue:${slug}#${num}"; then
				rest_deferred=1
				break
			fi
			if _pte_reevaluate_consolidation_issue "$num" "$slug"; then
				total_cleared=$((total_cleared + 1))
			fi
		done < <(printf '%s' "$issues_json" | jq -r 'sort_by(.number) | .[]?.number // ""')
		[[ "$rest_deferred" -eq 0 ]] || break
	done < <(_pte_label_repos "$repo_rows")

	if [[ "$total_cleared" -gt 0 ]]; then
		echo "[pulse-wrapper] Consolidation re-evaluation: cleared ${total_cleared} stale needs-consolidation label(s)" >>"$LOGFILE"
	fi
	_pte_label_pass_finished "$rest_deferred" || return $?
	return 0
}

#######################################
# Post a "Large File Simplification Gate — CLEARED" follow-up comment
# on an issue whose `needs-simplification` label was just removed. This
# annotates the prior "Held from dispatch" comment as superseded so
# readers (workers, supervisors, humans) don't act on stale state.
#
# Idempotent: uses _gh_idempotent_comment with a per-issue marker so it
# only posts once per clearing event even if the re-eval loop visits the
# same issue across multiple cycles.
#
# t2042: addresses the misleading-comment failure mode where #18418
# carried a "Held from dispatch" comment from a pre-t2024 gate
# evaluation while dispatch was already proceeding under the
# scoped-range bypass.
#
# Arguments:
#   $1 - issue_number
#   $2 - repo_slug
# Returns: 0 always (best-effort, never blocks)
#######################################
_post_simplification_gate_cleared_comment() {
	local issue_number="$1"
	local repo_slug="$2"

	[[ "$issue_number" =~ ^[0-9]+$ ]] || return 0
	[[ -n "$repo_slug" ]] || return 0

	local _scoped_threshold="${SCOPED_RANGE_THRESHOLD:-300}"
	local _large_threshold="${LARGE_FILE_LINE_THRESHOLD:-2000}"
	local _marker="<!-- simplification-gate-cleared:${issue_number} -->"
	local _body="${_marker}
## Large File Simplification Gate — CLEARED

The previous \"Held from dispatch\" comment on this issue no longer
applies. On re-evaluation, the cited file references either fall within
the scoped-range bypass (≤ ${_scoped_threshold} lines per range) or the
target file has been simplified below ${_large_threshold} lines.

The \`needs-simplification\` label has been removed and the issue is
open for dispatch.

_Automated by \`_post_simplification_gate_cleared_comment()\` in pulse-triage.sh (t2042)_"

	_gh_idempotent_comment "$issue_number" "$repo_slug" \
		"$_marker" "$_body" || true
	return 0
}

#######################################
# t2170 Fix E (secondary): Check if ALL continuation citations in the
# large-file gate sticky comment are stale. Called when
# _issue_targets_large_files returned 0 (file still targeted) to detect
# deadlocked issues where phantom continuations prevent fresh gate
# re-evaluation.
#
# A continuation citation is stale when:
#   - The cited issue is CLOSED, AND one of:
#     (a) it carries `simplification-incomplete` (Fix D, t2169) — file
#         never simplified; short-circuits the wc -l check.
#     (b) _large_file_gate_verify_prior_reduced_size confirms file is
#         still over threshold.
#   - If the cited issue is OPEN → valid (work in progress), preserve.
#   - If the issue or its path is unresolvable → conservative: preserve.
#
# When ALL citations are stale the label is removed so the next dispatch
# cycle re-fires the gate fresh (which, post-Fix-A/B, files a new debt
# issue instead of re-citing the phantom).
#
# Arguments:
#   $1 - issue_number
#   $2 - repo_slug
#   $3 - repo_path
# Returns: 0 (cleared label), 1 (preserved label)
#######################################
_reevaluate_stale_continuations() {
	local issue_number="$1"
	local repo_slug="$2"
	local repo_path="$3"

	# Fetch the gate sticky comment through paginated REST because this operation
	# needs only comment bodies. map+.[0] preserves the full multi-line body
	# (.[]+head-1 would truncate to the heading line, losing the issue refs).
	local gate_comment
	gate_comment=$(set -o pipefail; gh api \
		"repos/${repo_slug}/issues/${issue_number}/comments?per_page=100" --paginate --slurp 2>/dev/null |
		jq -r --arg array_type "$_PTE_JSON_ARRAY_TYPE" '
			(if (type == $array_type and ((.[0]? | type) == $array_type)) then add else . end)
			| map(select((.body // "") | contains("## Large File Simplification Gate")))
			| .[0].body // empty
		') || gate_comment=""
	[[ -n "$gate_comment" ]] || return 1

	# Extract only the "recently-closed — continuation" issue numbers; open
	# "existing"/"new" entries don't cause the deadlock this fix targets.
	local continuation_nums
	continuation_nums=$(printf '%s' "$gate_comment" |
		grep -oE '#[0-9]+ \(recently-closed' |
		grep -oE '[0-9]+') || continuation_nums=""
	[[ -n "$continuation_nums" ]] || return 1

	local all_stale=1
	local cont_num
	while IFS= read -r cont_num; do
		[[ "$cont_num" =~ ^[0-9]+$ ]] || continue
		if ! _pte_rest_core_deferrable_allows_next "simplification_continuation:${repo_slug}#${issue_number}:${cont_num}"; then
			all_stale=0
			break
		fi

		local cont_info cont_state cont_labels
		cont_info=$(gh issue view "$cont_num" --repo "$repo_slug" \
			--json state,labels,title 2>/dev/null) || cont_info=""
		if [[ -z "$cont_info" ]]; then
			all_stale=0
			break # Unresolvable → conservative
		fi

		cont_state=$(printf '%s' "$cont_info" | jq -r --arg open_state "$_PTE_ISSUE_OPEN_STATE" '.state // $open_state' 2>/dev/null)
		cont_state_upper=$(printf '%s' "$cont_state" | tr '[:lower:]' '[:upper:]')
		if [[ "$cont_state_upper" != "CLOSED" ]]; then
			all_stale=0
			break # Open → work in progress
		fi

		# Closed — short-circuit via simplification-incomplete (Fix D, t2169)
		# or verify via file-size check.
		cont_labels=$(printf '%s' "$cont_info" | jq -r '[.labels[].name] | join(",")' 2>/dev/null) || cont_labels=""
		if [[ ",$cont_labels," == *",simplification-incomplete,"* ]]; then
			continue # definite stale, no wc -l needed
		fi

		# Parse path from title: "file-size-debt: <path> exceeds N lines"
		# Also handles legacy "simplification-debt: <path> exceeds N lines" titles
		# for backward compat during the label migration period.
		local cont_title cont_file_path
		cont_title=$(printf '%s' "$cont_info" | jq -r '.title // ""' 2>/dev/null) || cont_title=""
		cont_file_path=$(printf '%s' "$cont_title" |
			sed 's/^file-size-debt: //;s/^simplification-debt: //;s/ exceeds [0-9]* lines$//' 2>/dev/null) || cont_file_path=""
		if [[ -z "$cont_file_path" || "$cont_file_path" == "$cont_title" ]]; then
			all_stale=0
			break # Path unresolvable → conservative
		fi

		# Guard: function is in pulse-dispatch-large-file-gate.sh (sourced first)
		if ! declare -F _large_file_gate_verify_prior_reduced_size >/dev/null 2>&1; then
			all_stale=0
			break # Function unavailable → conservative
		fi

		# Returns 0 = file under threshold (valid), 1 = still over (stale)
		if _large_file_gate_verify_prior_reduced_size \
			"$cont_num" "$cont_file_path" "$repo_path"; then
			all_stale=0
			break # Prior work was effective → valid citation
		fi
	done < <(printf '%s\n' "$continuation_nums")

	if [[ "$all_stale" -eq 1 ]]; then
		gh issue edit "$issue_number" --repo "$repo_slug" \
			--remove-label "needs-simplification" >/dev/null 2>&1 || true
		echo "[pulse-triage] Cleared stale needs-simplification on #${issue_number} (all cited continuations phantom; next dispatch will re-evaluate the gate)" >>"$LOGFILE"
		return 0
	fi
	return 1
}

#######################################
# Backfill auto-dispatch metadata onto open simplification-debt issues that are
# already available and not explicitly blocked. Simplification scanners can
# create maintainer-review-shaped issues; after approval/normalization they may
# retain status:available + function-complexity-debt without auto-dispatch,
# leaving real work visible but unreachable by the pulse queue scanner.
#
# Arguments:
#   $1 - repo slug
# Outputs: number of issues updated
# Returns: 0 always (best-effort; label repair must not break pulse)
#######################################
_backfill_simplification_auto_dispatch_labels() {
	local slug="$1"
	local issues_json="[]"
	local updated=0
	if ! _pte_label_phase_needed "$slug" 1; then
		printf '0\n'
		return 0
	fi

	[[ -n "$slug" ]] || {
		printf '0\n'
		return 0
	}
	if ! _pte_rest_core_deferrable_allows_next "simplification_backfill_repo:${slug}"; then
		printf '0\n'
		return 2
	fi

	issues_json=$(gh_issue_list --repo "$slug" --state open \
		--label "function-complexity-debt" --label "status:available" \
		--json number,labels --limit 100 2>/dev/null) || return 2

	local num="" labels_to_add=""
	while IFS=$'\t' read -r num labels_to_add; do
		[[ "$num" =~ ^[0-9]+$ ]] || continue
		_pte_label_issue_start "$slug" 1 "$num" || { [[ "$?" -eq 1 ]] && continue; return 2; }
		_pte_rest_core_deferrable_allows_next "simplification_backfill_issue:${slug}#${num}" || return 2
		[[ -n "$labels_to_add" ]] || labels_to_add="auto-dispatch"
		if gh issue edit "$num" --repo "$slug" \
			--add-label "$labels_to_add" >/dev/null 2>&1; then
			updated=$((updated + 1))
		fi
	done < <(printf '%s' "$issues_json" | jq -r '
		sort_by(.number) | .[]?
		| (.labels | map(.name)) as $labels
		| select(($labels | index("auto-dispatch")) == null)
		| select(($labels | index("no-auto-dispatch")) == null)
		| select(($labels | index("needs-maintainer-review")) == null)
		| select(($labels | index("parent-task")) == null)
		| select(($labels | index("status:blocked")) == null)
		| select(($labels | index("status:queued")) == null)
		| select(($labels | index("status:in-progress")) == null)
		| select(($labels | index("status:in-review")) == null)
		| [(.number // empty), (if any($labels[]; startswith("tier:")) then "auto-dispatch" else "auto-dispatch,tier:standard" end)]
		| @tsv
	' 2>/dev/null)

	printf '%s\n' "$updated"
	return 0
}

#######################################
# Re-evaluate needs-simplification labeled issues across pulse repos.
# Same pattern as _reevaluate_consolidation_labels: issues filtered out
# by the needs-* exclusion never reach dispatch_with_dedup, so the
# auto-clear at the end of _issue_targets_large_files can't fire.
# This pass re-evaluates them and clears the label when the file is
# now excluded (lockfile, JSON config) or below threshold.
#
# t2170 Fix E (secondary): also runs _reevaluate_stale_continuations when
# _issue_targets_large_files returns 0 (file still targeted). This covers
# the deadlock where phantom continuation citations block the gate from
# re-firing and creating a fresh (accurate) debt issue.
#######################################
_pte_reevaluate_simplification_issue() {
	local num="$1" slug="$2" body="$3" rpath="$4"
	# _issue_targets_large_files returns 1 (no large files) AND
	# auto-clears the label when was_already_labeled.
	# t1998: pass force_recheck=true to bypass the
	# skip-if-already-labeled short-circuit at pulse-dispatch-core.sh:592.
	# Without this flag, the re-eval loop never sees a cleared case
	# because the function returns 0 immediately on any already-labeled
	# issue, keeping stale needs-simplification labels forever.
	if ! _issue_targets_large_files "$num" "$slug" "$body" "$rpath" "true"; then
		# t2042: post follow-up "CLEARED" comment so the original
		# "Held from dispatch" comment doesn't mislead readers.
		_post_simplification_gate_cleared_comment "$num" "$slug"
		return 0
	fi
	# t2170 Fix E (secondary): file still targets large files but
	# check if ALL cited continuation issues are stale/phantom.
	# Clears the label so the next dispatch cycle re-evaluates
	# the gate fresh — breaking the deadlock where a phantom
	# continuation blocks new accurate debt issue creation.
	_reevaluate_stale_continuations "$num" "$slug" "$rpath" && return 0
	return 1
}

_reevaluate_simplification_labels() {
	local repos_json="$REPOS_JSON"
	[[ -f "$repos_json" ]] || return 0

	local total_cleared=0
	local total_backfilled=0
	local rest_deferred=0
	local held_label="needs-simplification"
	local repo_rows="" _PTE_HELD_CLEARED=0 _PTE_HELD_DONE=" "
	repo_rows=$(jq -r '.initialized_repos[] | select(.maintenance != false and .pulse == true and (.local_only // false) == false and .slug != "" and .path != "") | "\(.slug)|\(.path)"' "$repos_json" 2>/dev/null)
	# GH#37986: held issues first, then the per-repository sweep.
	_pte_reevaluate_held_issues "$held_label" "$repo_rows" \
		_pte_reevaluate_simplification_issue "simplification_held_issue" "current-body" || rest_deferred=1
	total_cleared="$_PTE_HELD_CLEARED"
	while IFS='|' read -r slug rpath; do
		[[ "$rest_deferred" -eq 0 ]] || break
		[[ -n "$slug" && -n "$rpath" ]] || continue
		_pte_label_issue_start "$slug" 0 0 || { [[ "$?" -eq 1 ]] || return 1; }
		if ! _pte_rest_core_deferrable_allows_next "simplification_repo:${slug}"; then
			rest_deferred=1
			break
		fi

		# t2433/GH#20071: Pull repo to latest remote state before measuring
		# file sizes. Without this, a stale local copy causes
		# _issue_targets_large_files to use pre-split line counts, keeping
		# needs-simplification labels on issues that have already been resolved.
		# Sentinel in _pulse_refresh_repo prevents redundant pulls if both
		# the dispatch loop and triage loop hit the same repo in one cycle.
		_pulse_refresh_repo "$rpath"

		local backfilled_count=0
		backfilled_count=$(_backfill_simplification_auto_dispatch_labels "$slug") || { rest_deferred=1; break; }
		[[ "$backfilled_count" =~ ^[0-9]+$ ]] || backfilled_count=0
		total_backfilled=$((total_backfilled + backfilled_count))
		if ! _pte_rest_core_deferrable_allows_next "simplification_repo_after_backfill:${slug}"; then
			rest_deferred=1
			break
		fi

		local issues_json
		issues_json=$(gh_issue_list --repo "$slug" --state open \
			--label "$held_label" \
			--json number,body --limit 50 2>/dev/null) || { rest_deferred=1; break; }

		local issue="" num="" body=""
		while IFS= read -r issue; do
			num=$(jq -r '.number // ""' <<<"$issue")
			[[ "$num" =~ ^[0-9]+$ ]] || continue
			# Already re-checked by the held-first step in this run.
			[[ "$_PTE_HELD_DONE" != *" ${slug}#${num} "* ]] || continue
			_pte_label_issue_start "$slug" 2 "$num" || { [[ "$?" -eq 1 ]] && continue; return 1; }
			if ! _pte_rest_core_deferrable_allows_next "simplification_issue:${slug}#${num}"; then
				rest_deferred=1
				break
			fi
			body=$(jq -r '.body // ""' <<<"$issue")
			if _pte_reevaluate_simplification_issue "$num" "$slug" "$body" "$rpath"; then
				total_cleared=$((total_cleared + 1))
			fi
		done < <(printf '%s' "$issues_json" | jq -c 'sort_by(.number) | .[]?')
		[[ "$rest_deferred" -eq 0 ]] || break
	done < <(_pte_label_repos "$repo_rows")

	if [[ "$total_cleared" -gt 0 ]]; then
		echo "[pulse-wrapper] Simplification re-evaluation: cleared ${total_cleared} stale needs-simplification label(s)" >>"$LOGFILE"
	fi
	if [[ "$total_backfilled" -gt 0 ]]; then
		echo "[pulse-wrapper] Simplification re-evaluation: backfilled auto-dispatch on ${total_backfilled} function-complexity-debt issue(s)" >>"$LOGFILE"
	fi
	_pte_label_pass_finished "$rest_deferred" || return $?
	return 0
}

#######################################
# t1982/t2144/t2151: Check whether a consolidation-task child issue currently
# "owns" this parent. Used by both _issue_needs_consolidation (as a
# pre-filter) and _dispatch_issue_consolidation (as an idempotency guard)
# so that repeat calls on the same parent do not create duplicate children.
#
# A child "owns" the parent if ANY of:
#   (a) a consolidation-task child is currently open, OR
#   (b) a consolidation-task child closed within the grace window
#       (CONSOLIDATION_RECENT_CLOSE_GRACE_MIN minutes, default 30), OR
#   (c) (t2151) the parent carries the `consolidation-in-progress` label —
#       another pulse runner is mid-way through creating a child right now.
#   (d) a dispatch pointer's linked child is directly verified open/recent,
#       or GitHub cannot establish that linked child's state.
#
# (a) and (b) cover single-runner cascades (t1982 / t2144).
# (c) covers the cross-runner race window between "about to create child"
# and "child exists on GitHub". See `_consolidation_lock_acquire` for the
# lock protocol.
#
# The grace window exists because closing the consolidation-task child
# and applying the `consolidated` label to the parent are separate steps —
# the worker closes the child first, then updates the parent. Between
# those two API calls the state is {child: closed, parent: still needs-
# consolidation, no open child}. `_backfill_stale_consolidation_labels`
# previously saw this as "no child, dispatch a new one" and re-fired,
# cascading indefinitely (observed: #19321 → #19341 + #19367 cascade on
# 2026-04-16 across two pulse runners). The grace window collapses that
# race to a single cycle.
#
# Uses GitHub's `in:body` search over the consolidation-task label scope.
# The child body always contains the literal token "Consolidation target: #NNN"
# (see _compose_consolidation_child_body) which is the searchable anchor.
#
# Args: $1=parent_num $2=repo_slug [$3=grace_minutes_override]
# Returns: 0 if an open-or-recently-closed child exists OR lock label is
#          present, 1 otherwise.
#######################################
_consolidation_grace_cutoff() {
	local grace_minutes="$1"
	local cutoff_iso=""

	cutoff_iso=$(date -u -d "${grace_minutes} minutes ago" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null) || cutoff_iso=""
	if [[ -z "$cutoff_iso" ]]; then
		cutoff_iso=$(date -u -v-"${grace_minutes}"M +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null) || cutoff_iso=""
	fi
	[[ -n "$cutoff_iso" ]] || return 1
	printf '%s' "$cutoff_iso"
	return 0
}

#######################################
_consolidation_dispatch_comment_owns_parent() {
	local parent_num="$1"
	local repo_slug="$2"
	local grace_minutes="$3"

	[[ -n "$parent_num" && -n "$repo_slug" ]] || return 1

	local marker_state="" marker_count=0 marker_child=""
	marker_state=$(set -o pipefail; gh api "repos/${repo_slug}/issues/${parent_num}/comments?per_page=100" \
		--paginate --slurp | jq -r --arg array_type "$_PTE_JSON_ARRAY_TYPE" '
			[ (if (type == $array_type and ((.[0]? | type) == $array_type)) then .[] else . end)[]
			| select((.body // "") | contains("## Issue Consolidation Dispatched")) ] as $markers
			| [ $markers[]
				| ((.body // "") | try capture("filed as \\*\\*#(?<number>[1-9][0-9]*)\\*\\*").number catch "")
				| select(length > 0) ] as $children
			| "\($markers | length)|\($children | last // "")"
	') || return 0
	marker_count="${marker_state%%|*}"
	marker_child="${marker_state#*|}"
	[[ "$marker_count" =~ ^[0-9]+$ ]] || return 0
	[[ "$marker_count" -gt 0 ]] || return 1
	[[ "$marker_child" =~ ^[1-9][0-9]*$ ]] || {
		# A marker without a parseable child identity cannot be proven stale.
		return 0
	}

	local child_json=""
	child_json=$(gh issue view "$marker_child" --repo "$repo_slug" \
		--json state,closedAt 2>/dev/null) || return 0
	if printf '%s' "$child_json" | jq -e --arg open_state "$_PTE_ISSUE_OPEN_STATE" '.state == $open_state' >/dev/null 2>&1; then
		return 0
	fi
	printf '%s' "$child_json" | jq -e '.state == "CLOSED" and (.closedAt | type == "string")' >/dev/null 2>&1 || return 0
	[[ "$grace_minutes" =~ ^[0-9]+$ ]] || grace_minutes=30
	[[ "$grace_minutes" -gt 0 ]] || return 1

	local cutoff_iso=""
	cutoff_iso=$(_consolidation_grace_cutoff "$grace_minutes") || cutoff_iso=""
	[[ -n "$cutoff_iso" ]] || return 0
	if printf '%s' "$child_json" | jq -e --arg cutoff "$cutoff_iso" '.closedAt > $cutoff' >/dev/null 2>&1; then
		return 0
	fi
	return 1
}

#######################################
# GH#36536: Post-lock re-check for an open consolidation-task child. The
# search-based check in _consolidation_child_exists reads GitHub's eventually
# consistent search index, so a child created seconds earlier by another runner
# (which then released its lock) can be missed. This lists open
# consolidation-task issues by label (not search) and matches either the
# "Consolidation target: #N" body anchor or the "merge thread on #N" title.
# The body marker is anchored to the generated first line so copied parent
# text cannot masquerade as a child marker. Fails closed: an API error or
# invalid count returns 2 (distinct from a confirmed empty list).
# Args: $1=parent_num $2=repo_slug
# Returns: 0 if an open child names the parent, 1 if none, 2 on read error.
#######################################
_PTE_CONSOLIDATION_TASK_LABEL="consolidation-task"
_consolidation_open_child_listed() {
	local parent_num="$1"
	local repo_slug="$2"

	[[ "$parent_num" =~ ^[0-9]+$ && -n "$repo_slug" ]] || return 1

	# parent_num is validated numeric above, so inlining it in the filter is safe.
	local jq_filter="" match_count="" list_exit=0
	jq_filter="[.[]? | select(((.body // \"\") | test(\"^(## )?Consolidation target: #${parent_num}([^0-9]|\$)\")) or ((.title // \"\") | test(\"merge thread on #${parent_num}([^0-9]|\$)\")))] | length"
	match_count=$(gh_issue_list --repo "$repo_slug" --state open \
		--label "$_PTE_CONSOLIDATION_TASK_LABEL" \
		--json number,title,body --limit 1000 \
		--jq "$jq_filter" 2>/dev/null) || list_exit=$?
	[[ "$list_exit" -eq 0 ]] || return 2
	[[ "$match_count" =~ ^[0-9]+$ ]] || return 2
	[[ "$match_count" -gt 0 ]] && return 0
	return 1
}

_consolidation_child_exists() {
	local parent_num="$1"
	local repo_slug="$2"
	local grace_minutes="${3:-${CONSOLIDATION_RECENT_CLOSE_GRACE_MIN:-30}}"

	[[ -n "$parent_num" && -n "$repo_slug" ]] || return 1

	# Fast path: any open child immediately owns the parent.
	local open_count open_exit=0
	open_count=$(gh_issue_list --repo "$repo_slug" --state open \
		--label "$_PTE_CONSOLIDATION_TASK_LABEL" \
		--search "in:body \"Consolidation target: #${parent_num}\"" \
		--json number --jq 'length' --limit 5 2>/dev/null) || open_exit=$?
	if [[ "$open_exit" -ne 0 ]]; then
		# Fail closed: creating a duplicate consolidation child is worse than
		# retrying after a transient GitHub search/API issue.
		return 0
	fi
	[[ "$open_count" =~ ^[0-9]+$ ]] || open_count=0
	if [[ "$open_count" -gt 0 ]]; then
		return 0
	fi

	# t2151: lock label is a third blocking condition. A competing runner
	# that has acquired (or is acquiring) the lock owns the parent for the
	# duration of its critical section. Cheap — one label-read, no search.
	if _consolidation_lock_label_present "$parent_num" "$repo_slug"; then
		return 0
	fi

	# No open child — check for a recently-closed one within the grace
	# window. grace_minutes=0 disables the window (test hook).
	[[ "$grace_minutes" =~ ^[0-9]+$ ]] || grace_minutes=30
	if [[ "$grace_minutes" -eq 0 ]]; then
		_consolidation_dispatch_comment_owns_parent "$parent_num" "$repo_slug" "$grace_minutes"
		return $?
	fi

	local cutoff_iso=""
	cutoff_iso=$(_consolidation_grace_cutoff "$grace_minutes") || cutoff_iso=""
	# If both date variants fail, a pointer comment still provides a direct
	# linked-child check and fails closed if its state cannot be established.
	if [[ -z "$cutoff_iso" ]]; then
		_consolidation_dispatch_comment_owns_parent "$parent_num" "$repo_slug" "$grace_minutes"
		return $?
	fi

	local recent_closed_count recent_closed_exit=0
	recent_closed_count=$(gh_issue_list --repo "$repo_slug" --state closed \
		--label "$_PTE_CONSOLIDATION_TASK_LABEL" \
		--search "in:body \"Consolidation target: #${parent_num}\" closed:>${cutoff_iso}" \
		--json number --jq 'length' --limit 5 2>/dev/null) || recent_closed_exit=$?
	[[ "$recent_closed_exit" -eq 0 ]] || return 0
	[[ "$recent_closed_count" =~ ^[0-9]+$ ]] || recent_closed_count=0
	if [[ "$recent_closed_count" -gt 0 ]]; then
		return 0
	fi

	# Parent pointer comments are a search-lag fallback, not permanent
	# ownership. Resolve the linked child directly and retain ownership only
	# while it is open/recent, or when GitHub cannot prove its state.
	_consolidation_dispatch_comment_owns_parent "$parent_num" "$repo_slug" "$grace_minutes"
	return $?
}

#######################################
# t2161: Check whether an open PR with a GitHub-native closing keyword
# referencing this parent issue is currently in-flight. Used as a safety
# net by `_issue_needs_consolidation` and `_dispatch_issue_consolidation`
# to prevent the cascade observed in GH#19448 → GH#19469 → GH#19471, where
# version drift on a contributor runner caused a stale filter to falsely
# trigger consolidation while a fix PR was already mergeable.
#
# Why this is needed AT ALL given t2144's filter fix:
#   The substantive-comment filter is the right primary defence (it solves
#   the cause: noise comments). This helper is a defence-in-depth safety
#   net that holds even when:
#     (a) a contributor runner is running pre-t2144 code,
#     (b) a future filter regression slips through,
#     (c) a new operational comment shape ships and drifts past the regex.
#   In all three cases, the existence of an in-flight PR resolving the
#   parent is a strong, runtime-checkable "the work is in progress, do
#   not file a planning task on top of it" signal.
#
# Why "in-flight PR" is a stronger signal than "open PR":
#   GitHub only auto-closes the issue when the PR MERGES, so an open PR
#   with a closing keyword has not yet resolved the issue — but the work
#   is committed, reviewable, and a consolidation child filed now would
#   become noise the moment the PR merges (the issue closes within
#   seconds of merge). Asymmetric cost: skipping consolidation when there
#   is an in-flight fix is cheap and reversible (the next pulse cycle
#   fires if the PR closes without merging); filing a duplicate child
#   issue burns a worker session and pollutes the issue thread.
#
# Closing-keyword regex sourced from `_extract_linked_issue` in
# pulse-merge.sh:1173 — matches GitHub's full close keyword list:
# close/closes/closed, fix/fixes/fixed, resolve/resolves/resolved
# (case-insensitive). GH#33284: `For #NNN` / `Ref #NNN` also count here.
# They are non-closing for GitHub, but briefs that keep an issue open
# (held or blocked parents) direct workers to use them, so an open PR with
# them is still in-flight work on the parent. Bare `#NNN` mentions do NOT
# match. This helper only gates consolidation; closure semantics elsewhere
# are unchanged.
#
# Args: $1=parent_num $2=repo_slug
# Returns: 0 if an open PR with a closing or For/Ref keyword referencing the
#          parent exists, 1 otherwise (including network/parse errors — fail
#          open so a misbehaving search never blocks legitimate consolidation).
#######################################
_consolidation_resolving_pr_exists() {
	local parent_num="$1"
	local repo_slug="$2"

	[[ -n "$parent_num" && -n "$repo_slug" ]] || return 1

	# Fast prefilter: GitHub search for open PRs that mention the parent
	# anywhere in body. Cheap (one search hit, capped at 10 results) and
	# scopes the regex match below to the small candidate set.
	local prs_json
	prs_json=$(gh_pr_list --repo "$repo_slug" --state open \
		--search "in:body #${parent_num}" \
		--json number,body --limit 10 2>/dev/null) || prs_json="[]"
	[[ -n "$prs_json" ]] || prs_json="[]"

	# Filter for a closing or For/Ref keyword + #N (case-insensitive).
	# The trailing `\b` keeps #${parent_num} from matching
	# #${parent_num}1 / #${parent_num}99 etc.
	local match_count
	match_count=$(printf '%s' "$prs_json" | jq --arg n "$parent_num" '
		[.[] | select(
			(.body // "")
			| test("(?i)\\b(close[ds]?|fix(es|ed)?|resolve[ds]?|for|ref)[ \\t]+#" + $n + "\\b")
		)] | length
	' 2>/dev/null) || match_count=0
	[[ "$match_count" =~ ^[0-9]+$ ]] || match_count=0
	if [[ "$match_count" -gt 0 ]]; then
		return 0
	fi
	return 1
}

#######################################
# GH#40668: report why an issue must not be superseded by consolidation.
# A successor issue has a new number, so it would orphan inbound `Blocked by`
# edges, sub-issue/parent links and externally tracked references.
# Args: $1=issue_number $2=repo_slug $3=comma-separated labels
# Returns: 0 and prints a reason when protected; 1 when consolidation may run;
# 2 and prints a reason when protection evidence is unavailable.
# Incomplete body or native-graph reads fail closed until the next triage cycle.
#######################################
_consolidation_protected_reason() {
	local issue_number="$1"
	local repo_slug="$2"
	local labels_csv="${3:-}"

	if [[ ",${labels_csv}," == *",no-consolidation,"* ]]; then
		printf 'exemption label no-consolidation'
		return 0
	fi

	# The large-file gate owns the canonical file-size-debt issue: it reopens,
	# re-normalises and regenerates it, so a consolidation successor would only
	# be closed as a duplicate while the parent is reopened.
	if [[ ",${labels_csv}," == *",file-size-debt,"* ]]; then
		local debt_body=""
		if ! debt_body=$(gh issue view "$issue_number" --repo "$repo_slug" \
			--json body --jq '.body // ""' 2>/dev/null); then
			printf 'file-size-debt body unavailable'
			return 2
		fi
		if [[ "$debt_body" == *"aidevops:generator=large-file-simplification-gate"* ]]; then
			printf 'gate-owned canonical file-size-debt issue'
			return 0
		fi
	fi

	local open_json="" dependents=0
	if ! open_json=$(gh api "repos/${repo_slug}/issues?state=open&per_page=100" \
		--paginate 2>/dev/null); then
		printf 'open-issue dependency scan unavailable'
		return 2
	fi
	if ! dependents=$(printf '%s' "$open_json" | jq -es --arg n "$issue_number" '
		if length == 0 or any(.[]; type != "array") then error("invalid issue pages") else add end
		| [.[] | select(has("pull_request") | not) | select((.number | tostring) != $n)
			| select((.body // "") | test("(?i)(blocked[ -]?by|depends[ -]on)[^\\n]*#" + $n + "\\b"))
		] | length' 2>/dev/null); then
		printf 'open-issue dependency scan unavailable'
		return 2
	fi
	if [[ "$dependents" =~ ^[0-9]+$ && "$dependents" -gt 0 ]]; then
		printf 'dependency target of %s open issue(s)' "$dependents"
		return 0
	fi

	local owner="${repo_slug%%/*}" name="${repo_slug#*/}" graph_count=0 gql=""
	if [[ ! "$issue_number" =~ ^[0-9]+$ || ! "$owner" =~ ^[A-Za-z0-9_.-]+$ || ! "$name" =~ ^[A-Za-z0-9_.-]+$ ]]; then
		printf 'native relationship scan unavailable'
		return 2
	fi
	gql="query{repository(owner:\"${owner}\",name:\"${name}\"){issue(number:${issue_number}){blocking(first:1){totalCount} blockedBy(first:1){totalCount} subIssues(first:1){totalCount} parent{number}}}}"
	if ! graph_count=$(gh api graphql -f query="$gql" \
		--jq '.data.repository.issue | [.blocking.totalCount, .blockedBy.totalCount, .subIssues.totalCount, (if .parent then 1 else 0 end)] | if all(.[]; type == "number") then add else error("incomplete relationships") end' 2>/dev/null) || [[ ! "$graph_count" =~ ^[0-9]+$ ]]; then
		printf 'native relationship scan unavailable'
		return 2
	fi
	if [[ "$graph_count" =~ ^[0-9]+$ && "$graph_count" -gt 0 ]]; then
		printf 'native blocking, blocked-by, sub-issue or parent link'
		return 0
	fi
	return 1
}

#######################################
# Filter a fetched comments payload through the single consolidation
# significance predicate. Length is measured without the standard aidevops
# provenance footer so automation metadata cannot turn a short note into a
# substantive scope change. Original bodies are retained in the output.
# Args: $1=comments JSON (one array or paginated arrays)
# Returns: JSON array of {id, url, login, created_at, body} objects.
#######################################
_consolidation_filter_substantive_comments() {
	local comments_json="$1"
	local min_chars="$ISSUE_CONSOLIDATION_COMMENT_MIN_CHARS"

	printf '%s' "$comments_json" | jq -s --argjson min "$min_chars" '
		add as $comments |
		def significant_body:
			(.body // "")
			| split("\n<!-- aidevops:origin:")[0]
			| split("\n<!-- aidevops:sig -->")[0];
		(
			"DISPATCH_CLAIM nonce="
			+ "|^(<!-- ops:start[^>]*-->\\s*)?Dispatching worker"
			+ "|^<!-- (aidevops-interactive-claim/v1|nmr-hold|aidevops-signed|ops:start|provenance:start)"
			+ "|^<!-- WORKER_SUPERSEDED"
			+ "|^<!-- (COMPLETION_CHECK|PARTIAL_PARENT_CLOSEOUT):PR#"
			+ "|^<!-- stale-recovery-tick"
			+ "|^<!-- cost-circuit-breaker:fired"
			+ "|^<!-- triage-escalation"
			+ "|^<!-- review-feedback-"
			+ "|CLAIM_RELEASED reason="
			+ "|^(Worker failed:|## Worker Watchdog Kill)"
			+ "|^(\\*\\*)?Stale assignment recovered"
			+ "|^## (Triage Review|Completion Summary|Large File Simplification Gate|Issue Consolidation Needed|Issue Consolidation Dispatched|Additional Review Feedback|Cascade Tier Escalation)"
			+ "|^## Review: Recommendation:"
			+ "|^This quality-debt issue was auto-generated by"
			+ "|<!-- MERGE_SUMMARY -->"
			+ "|^Closing:"
			+ "|^Worker failed: orphan worktree"
			+ "|sudo (?:~/|/)?(?:[A-Za-z0-9._+-]+/)*aidevops approve"
			+ "|^_Automated by"
			+ "|^<!-- aidevops:brief-(hold|scope-normalized)"
			+ "|^Brief (repaired|scope normalized):"
			+ "|^(#{1,6}[[:space:]]*)?Implementation checkpoint\\b"
			# Maintainer recovery notes are audit trail with next steps for the
			# worker, not scope changes (GH#40668). Workers still read them.
			+ "|^(#{1,6}[[:space:]]*)?(Recovery decision|Recovery update|Brief owner reconciliation)\\b"
			+ "|^<!-- aidevops:recovery-note"
			# Framework-generated gate/classifier comments lead with an HTML
			# marker, so the "^## " heading pattern cannot match them (GH#43289).
			+ "|^<!-- simplification-gate-cleared:"
			+ "|^<!-- aidevops:fix-the-fixer-detector"
		) as $patterns |
		[$comments[] | select(
			(significant_body | length) >= $min
			and (.user.type != "Bot")
			and ((.body // "") | contains("<!-- aidevops:ops") | not)
			and ((.body // "") | test($patterns) | not)
			and ((.body // "") | test("(^|\\n)[[:space:]]*terminal-blocker-circuit:retry[[:space:]]*(\\n|$)") | not)
		) | {id: .id, url: .html_url, login: .user.login, created_at: .created_at, body: .body}]
	' 2>/dev/null || printf '[]'
	return 0
}

#######################################
# Fetch substantive comments for consolidation child composition.
# Args: $1=issue_number $2=repo_slug
#######################################
_consolidation_substantive_comments() {
	local issue_number="$1"
	local repo_slug="$2"
	local comments_json
	comments_json=$(gh api "repos/${repo_slug}/issues/${issue_number}/comments?per_page=100" \
		--paginate --jq '.' 2>/dev/null) || comments_json="[]"
	_consolidation_filter_substantive_comments "$comments_json"
	return $?
}

#######################################
# t1982: Format substantive comments JSON into a readable Markdown section.
# Returns formatted text to stdout. Called by _compose_consolidation_child_body.
#
# Args: $1=substantive_json
#######################################
_format_consolidation_comments_section() {
	local substantive_json="$1"
	local result
	result=$(printf '%s' "$substantive_json" | jq -r '
		if (. | length) == 0 then
			"_No substantive comments captured — the filter excluded everything. If this seems wrong, inspect the filter in _consolidation_substantive_comments._"
		else
			to_entries | map(
				"### Comment " + ((.key + 1) | tostring) + " — @" + .value.login + " at " + .value.created_at +
				"\n\n" + .value.body + "\n"
			) | join("\n---\n\n")
		end
	' 2>/dev/null) || result="_Comment fetch failed._"
	printf '%s' "$result"
	return 0
}
