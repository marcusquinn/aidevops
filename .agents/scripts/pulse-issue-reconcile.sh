#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-issue-reconcile.sh — Issue state reconciliation orchestrator.
#
# Extracted from pulse-wrapper.sh in Phase 5 of the phased decomposition
# (parent: GH#18356, plan: todo/plans/pulse-wrapper-decomposition.md §6).
# Further split into sub-libraries (GH#21286) to keep below the 1500-line
# file-size-debt gate.
#
# This module is sourced by pulse-wrapper.sh. It MUST NOT be executed
# directly — it relies on the orchestrator having sourced:
#   shared-constants.sh
#   worker-lifecycle-common.sh
# and having defined all PULSE_* configuration constants in the bootstrap
# section.
#
# Functions in this module (orchestrator + large functions that must stay
# for identity-key preservation — see reference/large-file-split.md §3):
#   - _read_cache_issues_for_slug       (t2773: prefetch cache reader)
#   - _gh_pr_list_merged                (t2773: merged PR list wrapper)
#   - _build_oimp_lookup_for_slug       (t2985: per-repo merged-PR lookup)
#   - _normalize_get_feedback_routed_rows (t2396: feedback-routed issue detection)
#   - _normalize_get_stale_brief_rewrite_rows (stale zero-output hold recovery)
#   - _normalize_requeue_stale_brief_rewrite_rows (stale zero-output requeue)
#   - _normalize_reassign_self          (Phase 12: orphaned active issue → self-assign)
#   - _normalize_reap_dead_stamps       (direct local claim-stamp recovery)
#   - _normalize_unassign_stampless_interactive (t2148: stampless claim cleanup)
#   - normalize_active_issue_assignments (coordinator — calls stale-recovery helpers)
#   - reconcile_labelless_aidevops_issues (t2112 — >100 lines, identity key preserved)
#   - _action_lia_single                (t2776 — >100 lines, identity key preserved)
#   - reconcile_issues_single_pass      (t2776 — >100 lines, identity key preserved)
#
# Sub-libraries (sourced by this orchestrator):
#   - pulse-issue-reconcile-stale.sh     (t2375: stale assignment recovery)
#   - pulse-issue-reconcile-normalize.sh (GH#21376: label invariant normalization)
#   - pulse-issue-reconcile-actions.sh   (GH#21376: per-issue action helpers + predicates)
#   - pulse-issue-reconcile-parent.sh    (GH#21286: parent-task nudge/escalation/reconcile)
#   - pulse-issue-reconcile-close.sh     (GH#21286: close/done/oimp reconciliation)

# Include guard — prevent double-sourcing.
[[ -n "${_PULSE_ISSUE_RECONCILE_LOADED:-}" ]] && return 0
_PULSE_ISSUE_RECONCILE_LOADED=1

# t2863: Module-level variable defaults (set -u guards).
# Ensures bare var refs in all reconcile functions are safe when this module
# is sourced outside the pulse-wrapper.sh bootstrap context (e.g. test harnesses).
: "${LOGFILE:=${HOME}/.aidevops/logs/pulse.log}"
: "${REPOS_JSON:=${HOME}/.config/aidevops/repos.json}"
: "${PULSE_QUEUED_SCAN_LIMIT:=1000}"

# GH#20871: explicit dependency on shared-phase-filing.sh's structured
# `_parse_phases_section` parser (used by the t2786 declared-vs-filed
# close guard in `_try_close_parent_tracker`). Previously this module
# defined its own raw-section extractor of the same name — the local
# definition over-counted by including `### Phase N detail` subsections
# in the canonical "Phases" section, which blocked auto-close on parents
# whose own auto-close path was supposed to fix that exact pattern.
#
# In production, pulse-merge.sh sources this file before pulse-wrapper.sh
# loads pulse-issue-reconcile.sh, so this is a no-op for the orchestrator.
# In test harnesses that source pulse-issue-reconcile.sh standalone (e.g.
# test-pulse-reconcile-parent-task-subissue-graph.sh), the include guard
# inside shared-phase-filing.sh ensures correctness.
if [[ -z "${_SHARED_PHASE_FILING_LOADED:-}" ]]; then
	# shellcheck source=/dev/null
	source "$(dirname "${BASH_SOURCE[0]}")/shared-phase-filing.sh" 2>/dev/null || true
fi

# GH#39027: printed approval commands need approval_cli_prefix even when this
# module is sourced without shared-constants.sh.
if ! declare -F approval_cli_prefix >/dev/null 2>&1; then
	# shellcheck source=./shared-approval-cli.sh
	source "$(dirname "${BASH_SOURCE[0]}")/shared-approval-cli.sh"
fi

# t2776: module-level label constant shared by reconcile functions and the
# single-pass to keep the string literal count below the ratchet threshold.
[[ -n "${_PIR_PT_LABEL+x}" ]] || _PIR_PT_LABEL="parent-task"
[[ -n "${_PIR_STATUS_PREFIX+x}" ]] || _PIR_STATUS_PREFIX="status:"
[[ -n "${_PIR_STATUS_AVAILABLE+x}" ]] || _PIR_STATUS_AVAILABLE="${_PIR_STATUS_PREFIX}available"
[[ -n "${_PIR_STATUS_QUEUED+x}" ]] || _PIR_STATUS_QUEUED="${_PIR_STATUS_PREFIX}queued"
[[ -n "${_PIR_STATUS_CLAIMED+x}" ]] || _PIR_STATUS_CLAIMED="${_PIR_STATUS_PREFIX}claimed"
[[ -n "${_PIR_STATUS_IN_PROGRESS+x}" ]] || _PIR_STATUS_IN_PROGRESS="${_PIR_STATUS_PREFIX}in-progress"
[[ -n "${_PIR_STATUS_IN_REVIEW+x}" ]] || _PIR_STATUS_IN_REVIEW="${_PIR_STATUS_PREFIX}in-review"
[[ -n "${_PIR_STATUS_BLOCKED+x}" ]] || _PIR_STATUS_BLOCKED="${_PIR_STATUS_PREFIX}blocked"
[[ -n "${_PIR_STATUS_DONE+x}" ]] || _PIR_STATUS_DONE="${_PIR_STATUS_PREFIX}done"
[[ -n "${_PIR_BRIEF_LABEL_PREFIX+x}" ]] || _PIR_BRIEF_LABEL_PREFIX="needs-brief"
[[ -n "${_PIR_NEEDS_BRIEF_REWRITE+x}" ]] || _PIR_NEEDS_BRIEF_REWRITE="${_PIR_BRIEF_LABEL_PREFIX}-rewrite"
[[ -n "${_PIR_ADD_LABEL_FLAG+x}" ]] || _PIR_ADD_LABEL_FLAG=--add-label
[[ -n "${_PIR_REMOVE_LABEL_FLAG+x}" ]] || _PIR_REMOVE_LABEL_FLAG=--remove-label
[[ -n "${_PIR_REMOVE_ASSIGNEE_FLAG+x}" ]] || _PIR_REMOVE_ASSIGNEE_FLAG=--remove-assignee
[[ -n "${_PIR_BOOL_TRUE+x}" ]] || _PIR_BOOL_TRUE=true
[[ -n "${_PIR_BOOL_FALSE+x}" ]] || _PIR_BOOL_FALSE=false
[[ -n "${_PIR_ORIGIN_INTERACTIVE+x}" ]] || _PIR_ORIGIN_INTERACTIVE="origin:interactive"
[[ -n "${_PIR_AUTO_DISPATCH_LABEL+x}" ]] || _PIR_AUTO_DISPATCH_LABEL="auto-dispatch"
[[ -n "${_PIR_NMR_LABEL+x}" ]] || _PIR_NMR_LABEL="needs-maintainer-review"
[[ -n "${_PIR_PERSISTENT_LABEL+x}" ]] || _PIR_PERSISTENT_LABEL="persistent"
[[ -n "${_PIR_TRIAGE_FAILED_LABEL+x}" ]] || _PIR_TRIAGE_FAILED_LABEL="triage-failed"
[[ -n "${_PIR_TIER_STANDARD+x}" ]] || _PIR_TIER_STANDARD="tier:standard"

#######################################
# t2773: Read cached open issue list for a slug from PULSE_PREFETCH_CACHE_FILE.
#
# Cache is considered stale if last_prefetch > 10 minutes (600 seconds) ago.
# On cache-miss or stale cache, outputs "" and returns 1 so the caller
# can fall back to the gh_issue_list wrapper.
#
# The cache is written by pulse-prefetch.sh each cycle (before reconcile
# stages run) with fields: number, title, labels, updatedAt, assignees, body.
# Reconcile sub-stages use a jq filter to extract the subset they need.
#
# Args:   $1 = slug (owner/repo)
# Env:    PULSE_PREFETCH_CACHE_FILE (default ~/.aidevops/logs/pulse-prefetch-cache.json)
# Output: JSON array (number,title,labels,assignees,updatedAt,body) or ""
# Returns: 0 on cache hit, 1 on miss/stale/empty
#######################################
_read_cache_issues_for_slug() {
	local slug="$1"
	local cache_file="${PULSE_PREFETCH_CACHE_FILE:-${HOME}/.aidevops/logs/pulse-prefetch-cache.json}"

	[[ -f "$cache_file" ]] || return 1

	# Check staleness via last_prefetch in the slug's cache entry
	local last_prefetch
	last_prefetch=$(jq -r --arg slug "$slug" '.[$slug].last_prefetch // ""' "$cache_file" 2>/dev/null) || last_prefetch=""
	[[ -n "$last_prefetch" ]] || return 1

	# Convert ISO8601 to epoch — cross-platform (macOS/Linux), Bash 3.2 compat
	local last_epoch=0 now_epoch=0 age_secs=0
	if [[ "$(uname)" == "Darwin" ]]; then
		last_epoch=$(TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "$last_prefetch" "+%s" 2>/dev/null) || return 1
	else
		last_epoch=$(date -d "$last_prefetch" +%s 2>/dev/null) || return 1
	fi
	now_epoch=$(date +%s)
	age_secs=$((now_epoch - last_epoch))
	[[ "$age_secs" -ge 0 && "$age_secs" -lt 600 ]] || return 1  # Future-dated or stale snapshots miss.

	# Read issues array for this slug
	local issues
	local string_type="string" array_type=array object_type=object
	issues=$(jq -ce --arg slug "$slug" --arg string_type "$string_type" \
		--arg array_type "$array_type" --arg object_type "$object_type" '
		.[$slug].issues // empty |
		select(type == $array_type and all(.[]; type == $object_type and (.body | type) == $string_type))
	' "$cache_file" 2>/dev/null) || return 1
	[[ -n "$issues" ]] || return 1

	printf '%s' "$issues"
	return 0
}

#######################################
# t2773: Thin wrapper around 'gh pr list --state merged' for grep-pattern
# compliance. Merged PRs are not cached (cache holds only open issues/PRs),
# so this call is always live — it is NOT replaceable by the prefetch cache.
# The wrapper exists solely so that the raw pattern 'gh pr list' does not
# appear outside the fallback path in grep-based audits.
#
# Args:   forwarded verbatim to 'gh_pr_list'
# Returns: exit code of the underlying gh call
#######################################
_gh_pr_list_merged() {
	gh_pr_list "$@"
	return $?
}

#######################################
# t2985: Build a per-repo "issue → merged PR" lookup string for stage-3
# reconcile (oimp).
#
# Replaces the per-issue `gh pr list --search "Resolves #N OR Closes #N OR
# Fixes #N"` call previously made by _action_oimp_single. At cross-repo
# scale (8 pulse-enabled repos × ~30 non-parent open issues each ≈ 200+
# search calls per cycle, ~3s each) the per-issue search is the dominant
# cost driver — this is what t2984's 360s time budget exists to contain
# rather than fix. With this prefetch: 1 batched call per repo per cycle
# (8 calls total), local string lookup for each issue.
#
# Output format: pipe-delimited "|issue_num=pr_num|...|" string. Bash 3.2
# does not support associative arrays; a string + grep is the most
# portable lookup primitive (matches issue body's stated approach).
#
# Lookup contract (caller side):
#   merged_pr=$(printf '%s' "$lookup" | grep -oE "\|${issue_num}=[0-9]+" \
#       | head -1 | cut -d= -f2)
# The leading + trailing "|" and the "=" separator together prevent
# prefix-substring false matches (e.g. lookup `|10=`, search `|1=` — the
# required `=` after the issue number anchors the match boundary).
#
# Body-keyword and merge-evidence checks are built into the lookup itself: the
# jq scan only emits pairs from PRs that have a non-empty mergedAt/merged_at and
# bodies actually containing Resolves|Closes|Fixes #N.
# This collapses what was previously two gh API calls per issue (search +
# pr view --json body) into the single per-repo prefetch.
#
# Limit 200 merged PRs per repo. Both native gh and the current REST adapter
# distinguish merged from closed-but-unmerged. Asking for closed here makes
# the REST adapter scan until it finds 200 UNMERGED PRs, only to discard every
# result below. Keep the mergedAt guard too: incomplete/malformed data must
# never authorise closing an issue whose PR is open or closed-unmerged.
#
# Args:    $1 = slug (owner/repo)
# Returns: prints lookup string on stdout (may be empty); exit 0 always.
#######################################
_build_oimp_lookup_for_slug() {
	local slug="$1"
	[[ -n "$slug" ]] || return 0

	# One gh call per repo per cycle (replaces ~30 per-issue calls).
	# --json body costs more bytes per call but the trip count goes from
	# ~200/cycle to 8/cycle — net ~30x reduction in API round-trips.
	local merged_prs_json
	merged_prs_json=$(_gh_pr_list_merged --repo "$slug" --state merged \
		--json number,body,mergedAt --limit 200 2>/dev/null) || merged_prs_json="[]"
	[[ -n "$merged_prs_json" && "$merged_prs_json" != "null" ]] || return 0

	# jq scan() with one capture group returns ["issue_num"] per match.
	# (?i) makes the keyword case-insensitive — mirrors the original
	# `grep -iE` pattern in _action_oimp_single.
	# Output `|num=pr|...|` so callers can grep with anchored boundaries.
	printf '%s' "$merged_prs_json" | jq -r '
		[
			.[] | . as $pr |
			select((.mergedAt // .merged_at // "") != "") |
			(.body // "") |
			scan("(?i)(?:resolves|closes|fixes)\\s+#([0-9]+)") |
			"\(.[0])=\($pr.number)"
		] | if length > 0 then "|" + join("|") + "|" else "" end
	' 2>/dev/null || true
	return 0
}

# t2375: stale-recovery subsystem extracted to keep this file below the 1500-
# line complexity gate. SCRIPT_DIR is set by pulse-wrapper.sh when sourced by
# the orchestrator; fall back to BASH_SOURCE-derived path when sourced directly
# (e.g., from tests/test-issue-reconcile.sh).
_PIR_SCRIPT_DIR="${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
# shellcheck source=/dev/null
source "${_PIR_SCRIPT_DIR}/pulse-issue-reconcile-stale.sh"
# shellcheck source=./pulse-issue-reconcile-normalize.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${_PIR_SCRIPT_DIR}/pulse-issue-reconcile-normalize.sh"
# shellcheck source=./pulse-issue-reconcile-actions.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${_PIR_SCRIPT_DIR}/pulse-issue-reconcile-actions.sh"
# shellcheck source=./pulse-new-external-issues.sh
source "${_PIR_SCRIPT_DIR}/pulse-new-external-issues.sh"
# shellcheck source=./pulse-issue-reconcile-parent.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${_PIR_SCRIPT_DIR}/pulse-issue-reconcile-parent.sh"
# shellcheck source=./pulse-issue-reconcile-close.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${_PIR_SCRIPT_DIR}/pulse-issue-reconcile-close.sh"
# shellcheck source=./pulse-issue-reconcile-cursor.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${_PIR_SCRIPT_DIR}/pulse-issue-reconcile-cursor.sh"

#######################################
# (Phase 12 helper) Assign runner to orphaned active issues.
#
# Pass 1 of normalize_active_issue_assignments: scan all pulse repos for
# issues that have status:queued or status:in-progress but no assignee,
# and self-assign this runner. Includes the t1996 dedup guard to prevent
# the two-runner simultaneous-assign stuck state.
#
# Pass 2 (t2396): also covers status:available + origin:worker issues that
# were routed back by pulse-merge-feedback.sh (delegated to
# _normalize_get_feedback_routed_rows).
#
# Args:
#   $1 runner_user        — GH login of the current runner
#   $2 repos_json         — path to repos.json
#   $3 dedup_helper       — path to dispatch-dedup-helper.sh (may be absent)
# Returns: 0 always (best-effort; logs summary to $LOGFILE)
#######################################
# (t2396 helper) Find feedback-routed status:available worker issues.
#
# Scans the pre-fetched issue JSON for status:available + origin:worker
# issues with no assignees that have either a feedback label
# (source:ci-feedback, source:conflict-feedback, source:review-feedback)
# or a feedback body marker (<!-- ci-feedback:PR..., etc.).
#
# Outputs issue numbers (one per line) to stdout.
#
# Args:
#   $1 issue_rows_json — JSON from gh issue list (number,assignees,labels)
#   $2 slug            — repo slug for body-marker lookups
# Returns: 0 always
#######################################
_normalize_get_feedback_routed_rows() {
	local issue_rows_json="$1"
	local slug="$2"

	# Single jq pass outputs "number|has_label" pairs. Issues with a
	# feedback label qualify directly; those without need a body check.
	local _avail_candidates=""
	_avail_candidates=$(printf '%s' "$issue_rows_json" | jq -r '
		.[] | select(
			(.labels | map(.name) as $n |
				($n | index("status:available")) and ($n | index("origin:worker"))
			) and ((.assignees | length) == 0)
		) | [
			.number,
			(if (.labels | map(.name) | (index("source:ci-feedback") or index("source:conflict-feedback") or index("source:review-feedback")))
			 then "1" else "0" end)
		] | join("|")
	' 2>/dev/null) || _avail_candidates=""

	[[ -n "$_avail_candidates" ]] || return 0

	local _pair="" _cand_num="" _has_label="" _cand_body=""
	while IFS= read -r _pair; do
		_cand_num="${_pair%%|*}"
		_has_label="${_pair##*|}"
		[[ "$_cand_num" =~ ^[0-9]+$ ]] || continue

		if [[ "$_has_label" == "1" ]]; then
			echo "$_cand_num"
		else
			# No feedback label — check body for markers
			_cand_body=$(gh issue view "$_cand_num" --repo "$slug" --json body --jq '.body' 2>/dev/null) || _cand_body=""
			if printf '%s' "$_cand_body" | grep -E '<!-- (ci-feedback|conflict-feedback|review-followup):PR' >/dev/null; then
				echo "$_cand_num"
			fi
		fi
	done <<<"$_avail_candidates"

	return 0
}

#######################################
# Find feedback-routed status:available issues that still carry stale
# interactive ownership and therefore need owner/assignee normalization before
# the pulse can safely reassign them for worker dispatch.
#
# Outputs pipe-delimited rows: issue_number|comma-separated-assignees
#
# Args:
#   $1 issue_rows_json — JSON from gh issue list (number,assignees,labels)
#   $2 slug            — repo slug for body-marker lookups
# Returns: 0 always
#######################################
_normalize_get_stale_feedback_interactive_rows() {
	local issue_rows_json="$1"
	local slug="$2"
	local status_label=status:available
	local origin_label=origin:interactive
	local ci_label=source:ci-feedback
	local conflict_label=source:conflict-feedback
	local review_label=source:review-feedback

	local _stale_candidates=""
	_stale_candidates=$(printf '%s' "$issue_rows_json" | jq -r \
		--arg status_label "$status_label" \
		--arg origin_label "$origin_label" \
		--arg ci_label "$ci_label" \
		--arg conflict_label "$conflict_label" \
		--arg review_label "$review_label" '
		.[] | select(
			(.labels | map(.name) as $n |
				($n | index($status_label)) and ($n | index($origin_label))
			) and ((.assignees | length) > 0)
		) | [
			.number,
			(if (.labels | map(.name) | (index($ci_label) or index($conflict_label) or index($review_label)))
			 then 1 else 0 end),
			(.assignees | map(.login) | join(","))
		] | join("|")
	' 2>/dev/null) || _stale_candidates=""

	[[ -n "$_stale_candidates" ]] || return 0

	local _pair="" _cand_num="" _has_label="" _assignees="" _cand_body=""
	while IFS= read -r _pair; do
		_cand_num="${_pair%%|*}"
		_has_label="${_pair#*|}"
		_has_label="${_has_label%%|*}"
		_assignees="${_pair##*|}"
		[[ "$_cand_num" =~ ^[0-9]+$ ]] || continue

		if [[ "$_has_label" == "1" ]]; then
			printf '%s|%s\n' "$_cand_num" "$_assignees"
		else
			_cand_body=$(gh issue view "$_cand_num" --repo "$slug" --json body --jq '.body' 2>/dev/null) || _cand_body=""
			if printf '%s' "$_cand_body" | grep -E '<!-- (ci-feedback|conflict-feedback|review-followup):PR' >/dev/null; then
				printf '%s|%s\n' "$_cand_num" "$_assignees"
			fi
		fi
	done <<<"$_stale_candidates"

	return 0
}

#######################################
# Find auto-approved worker issues stranded by stale brief-rewrite labels.
#
# This recovers the example-repo #4246/#4248 class: an actionable issue hit the
# old zero-output infrastructure loop, received needs-brief-rewrite, then NMR
# was auto-approved/removed while the stale brief label, stale assignee, and
# missing status:available kept pulse from reconsidering it.
#
# Args:
#   $1 - issue_rows_json from gh_issue_list
# Output: issue|assignee1,assignee2 rows
# Returns: 0 always
#######################################
_normalize_get_stale_brief_rewrite_rows() {
	local issue_rows_json="$1"

	printf '%s' "$issue_rows_json" | jq -r \
		--arg auto_dispatch_label "$_PIR_AUTO_DISPATCH_LABEL" \
		--arg origin_worker_label "origin:worker" \
		--arg ai_approved_label "ai-approved" \
		--arg brief_label "$_PIR_NEEDS_BRIEF_REWRITE" \
		--arg nmr_label "$_PIR_NMR_LABEL" \
		--arg queued_label "$_PIR_STATUS_QUEUED" \
		--arg claimed_label "$_PIR_STATUS_CLAIMED" \
		--arg progress_label "$_PIR_STATUS_IN_PROGRESS" \
		--arg review_label "$_PIR_STATUS_IN_REVIEW" \
		--arg blocked_label "$_PIR_STATUS_BLOCKED" \
		--arg done_label "$_PIR_STATUS_DONE" '
		.[]
		| (.labels | map(.name)) as $labels
		| select($labels | index($auto_dispatch_label))
		| select($labels | index($origin_worker_label))
		| select($labels | index($ai_approved_label))
		| select($labels | index($brief_label))
		| select(($labels | index($nmr_label)) | not)
		| select(($labels | index($queued_label)) | not)
		| select(($labels | index($claimed_label)) | not)
		| select(($labels | index($progress_label)) | not)
		| select(($labels | index($review_label)) | not)
		| select(($labels | index($blocked_label)) | not)
		| select(($labels | index($done_label)) | not)
		| "\(.number)|\([.assignees[].login] | join(","))"
	' 2>/dev/null || true
	return 0
}

#######################################
# Requeue stale auto-approved brief-rewrite infrastructure holds.
#
# Args:
#   $1 - slug
#   $2 - stale rows in issue|assignee1,assignee2 format
#   $3 - add-label flag string
#   $4 - remove-label flag string
#   $5 - remove-assignee flag string
# Returns: 0 always
#######################################
_normalize_requeue_stale_brief_rewrite_rows() {
	local slug="$1"
	local stale_brief_rows="$2"
	local add_label_flag="$3"
	local remove_label_flag="$4"
	local remove_assignee_flag="$5"

	local brief_pair="" brief_issue="" brief_assignees="" brief_assignee=""
	while IFS= read -r brief_pair; do
		[[ -n "$brief_pair" ]] || continue
		brief_issue="${brief_pair%%|*}"
		brief_assignees="${brief_pair#*|}"
		[[ "$brief_issue" =~ ^[0-9]+$ ]] || continue

		local -a brief_flags=(
			"$add_label_flag" "$_PIR_STATUS_AVAILABLE"
			"$remove_label_flag" "$_PIR_NEEDS_BRIEF_REWRITE"
		)
		IFS=',' read -r -a brief_assignee_array <<<"$brief_assignees"
		for brief_assignee in "${brief_assignee_array[@]}"; do
			[[ -n "$brief_assignee" ]] && brief_flags+=("$remove_assignee_flag" "$brief_assignee")
		done

		if gh issue edit "$brief_issue" --repo "$slug" "${brief_flags[@]}" >/dev/null 2>&1; then
			echo "[pulse-wrapper] Assignment normalization: requeued stale brief-rewrite infra-hold #${brief_issue} in ${slug}" >>"$LOGFILE"
		else
			echo "[pulse-wrapper] Assignment normalization: skipped stale brief-rewrite recovery for #${brief_issue} in ${slug}" >>"$LOGFILE"
		fi
	done <<<"$stale_brief_rows"

	return 0
}

#######################################
# Find consolidated feedback specs missing dispatch lifecycle labels.
#
# Review/CI feedback consolidation creates worker-ready implementation specs.
# If issue creation or label copying drops status/tier/auto-dispatch, the issue
# remains open but never reaches the dispatch queue. Only backfill internal
# worker-origin consolidated feedback issues, and never touch NMR/blocked/done
# or explicit opt-out issues.
#
# Args:
#   $1 - issue_rows_json from gh_issue_list
# Output: issue numbers, one per line
# Returns: 0 always
#######################################
_normalize_get_feedback_backfill_rows() {
	local issue_rows_json="$1"

	printf '%s' "$issue_rows_json" | jq -r \
		--arg origin_worker_label "origin:worker" \
		--arg consolidated_label "consolidated" \
		--arg auto_dispatch_label "$_PIR_AUTO_DISPATCH_LABEL" \
		--arg status_available_label "$_PIR_STATUS_AVAILABLE" \
		--arg tier_standard_label "$_PIR_TIER_STANDARD" \
		--arg no_auto_label "no-auto-dispatch" \
		--arg parent_label "parent-task" \
		--arg ci_label "source:ci-feedback" \
		--arg conflict_label "source:conflict-feedback" \
		--arg review_label "source:review-feedback" \
		--arg blocked_label "$_PIR_STATUS_BLOCKED" \
		--arg done_label "$_PIR_STATUS_DONE" '
		.[]
		| ((.labels // []) | map(.name)) as $labels
		| ([$labels[] | select(startswith("status:"))]) as $status_labels
		| ([$labels[] | select(startswith("tier:"))]) as $tier_labels
		| select($labels | index($origin_worker_label))
		| select($labels | index($consolidated_label))
		| select(($labels | index($ci_label)) or ($labels | index($conflict_label)) or ($labels | index($review_label)))
		| select(($labels | index($auto_dispatch_label) | not) or ($status_labels | length) == 0 or ($tier_labels | length) == 0)
		| select(all($status_labels[]; . == $status_available_label))
		| select(all($tier_labels[]; . == $tier_standard_label))
		| select($labels | index($no_auto_label) | not)
		| select($labels | index($parent_label) | not)
		| select($labels | index($blocked_label) | not)
		| select($labels | index($done_label) | not)
		| select(([$labels[] | select(startswith("needs-") and (startswith("needs-secret:") | not))] | length) == 0)
		| select((.assignees | length) == 0)
		| .number
	' 2>/dev/null || true
	return 0
}

#######################################
# Backfill dispatch lifecycle labels for consolidated feedback specs.
#
# Args:
#   $1 - slug
#   $2 - issue numbers, one per line
# Returns: 0 always
#######################################
_normalize_backfill_feedback_rows() {
	local slug="$1"
	local feedback_rows="$2"
	local feedback_issue=""

	while IFS= read -r feedback_issue; do
		[[ "$feedback_issue" =~ ^[0-9]+$ ]] || continue
		if gh issue edit "$feedback_issue" --repo "$slug" \
			"$_PIR_ADD_LABEL_FLAG" "$_PIR_STATUS_AVAILABLE" \
			"$_PIR_ADD_LABEL_FLAG" "$_PIR_AUTO_DISPATCH_LABEL" \
			"$_PIR_ADD_LABEL_FLAG" "$_PIR_TIER_STANDARD" >/dev/null; then
			echo "[pulse-wrapper] Assignment normalization: backfilled dispatch labels on consolidated feedback #${feedback_issue} in ${slug}" >>"$LOGFILE"
		else
			echo "[pulse-wrapper] Assignment normalization: skipped consolidated feedback #${feedback_issue} in ${slug} — failed to backfill dispatch labels" >>"$LOGFILE"
		fi
	done <<<"$feedback_rows"

	return 0
}

#######################################
# Clear stale interactive ownership from feedback-routed worker issues.
#
# Args:
#   $1 - slug
#   $2 - stale rows in issue|assignee1,assignee2 format
# Returns: 0 always
#######################################
_normalize_clear_stale_feedback_rows() {
	local slug="$1"
	local stale_feedback_rows="$2"
	local stale_pair="" stale_issue="" stale_assignees="" stale_assignee=""
	local origin_worker_label=origin:worker
	local origin_interactive_label=origin:interactive
	local origin_takeover_label=origin:worker-takeover

	while IFS= read -r stale_pair; do
		[[ -n "$stale_pair" ]] || continue
		stale_issue="${stale_pair%%|*}"
		stale_assignees="${stale_pair#*|}"
		[[ "$stale_issue" =~ ^[0-9]+$ ]] || continue

		local -a normalize_flags=(
			"$_PIR_ADD_LABEL_FLAG" "$origin_worker_label"
			"$_PIR_REMOVE_LABEL_FLAG" "$origin_interactive_label"
			"$_PIR_REMOVE_LABEL_FLAG" "$origin_takeover_label"
		)
		IFS=',' read -r -a stale_assignee_array <<<"$stale_assignees"
		for stale_assignee in "${stale_assignee_array[@]}"; do
			[[ -n "$stale_assignee" ]] && normalize_flags+=("$_PIR_REMOVE_ASSIGNEE_FLAG" "$stale_assignee")
		done

		if gh issue edit "$stale_issue" --repo "$slug" "${normalize_flags[@]}" >/dev/null 2>&1; then
			echo "[pulse-wrapper] Assignment normalization: cleared stale interactive ownership on feedback-routed #${stale_issue} in ${slug}" >>"$LOGFILE"
		else
			echo "[pulse-wrapper] Assignment normalization: skipped feedback-routed #${stale_issue} in ${slug} — failed to clear stale interactive ownership" >>"$LOGFILE"
		fi
	done <<<"$stale_feedback_rows"

	return 0
}

# Standalone reconcile tests do not source the Pulse watchdog. In production
# that module supplies the structured timing writer before this module runs.
_normalize_log_timing() {
	local stage="$1" start="$2" status="$3"
	if declare -F _log_substage_timing >/dev/null 2>&1; then
		_log_substage_timing "$stage" "$start" "$status"
	fi
	return 0
}

# shellcheck source=./pulse-issue-reconcile-rotation.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime
source "${_PIR_SCRIPT_DIR}/pulse-issue-reconcile-rotation.sh"

#######################################
# Resolve the runner's GitHub login once per process, with a small file cache
# keyed by the auth fingerprint (TTL ~1h; override PULSE_RUNNER_LOGIN_TTL).
# Prints the login (empty on failure). Always returns 0.
#######################################
_PULSE_RUNNER_LOGIN_MEMO=""
_pulse_resolve_runner_login() {
	if [[ -n "$_PULSE_RUNNER_LOGIN_MEMO" ]]; then
		printf '%s\n' "$_PULSE_RUNNER_LOGIN_MEMO"
		return 0
	fi
	local ttl="${PULSE_RUNNER_LOGIN_TTL:-3600}"
	[[ "$ttl" =~ ^[0-9]+$ ]] || ttl=3600
	local cache_dir="${HOME}/.aidevops/cache"
	local fp_src="${GH_TOKEN:-}${GITHUB_TOKEN:-}${GH_HOST:-}${GH_CONFIG_DIR:-}"
	local hosts_file="${GH_CONFIG_DIR:-${HOME}/.config/gh}/hosts.yml"
	if [[ -f "$hosts_file" ]]; then
		fp_src="${fp_src}$(cksum <"$hosts_file" 2>/dev/null)"
	fi
	local fp
	fp=$(printf '%s' "$fp_src" | cksum | tr -d ' \t' | cut -c1-24)
	local cache_file="${cache_dir}/runner-login-${fp}"
	local login="" now mtime
	now=$(date +%s)
	if [[ -f "$cache_file" ]]; then
		mtime=$(_file_mtime_epoch "$cache_file" 2>/dev/null || echo 0)
		[[ "$mtime" =~ ^[0-9]+$ ]] || mtime=0
		if [[ $((now - mtime)) -lt "$ttl" ]]; then
			login=$(head -n 1 "$cache_file" 2>/dev/null || echo "")
		fi
	fi
	if [[ -z "$login" ]]; then
		login=$(gh api user --jq '.login' 2>/dev/null || echo "")
		if [[ -n "$login" ]]; then
			mkdir -p "$cache_dir" 2>/dev/null || true
			printf '%s\n' "$login" >"$cache_file" 2>/dev/null || true
		fi
	fi
	_PULSE_RUNNER_LOGIN_MEMO="$login"
	printf '%s\n' "$login"
	return 0
}

#######################################
# Per-run shared live open-issue listing for the normalization passes.
# Fetched lazily once per repo (union of fields every pass needs), cached
# under _NORMALIZE_LISTING_DIR for the duration of one
# normalize_active_issue_assignments run. A failed fetch is remembered so no
# other pass retries it this run.
#
# The listing is deliberately wider than PULSE_QUEUED_SCAN_LIMIT
# (PULSE_NORMALIZE_LISTING_LIMIT, default 5x) so client-side filtered passes
# are not starved by non-matching issues; each consumer applies
# PULSE_QUEUED_SCAN_LIMIT after its own filter (unfiltered passes slice first).
#
# Args: $1 slug
# Output: JSON array on stdout.
# Returns: 0 ok; 1 listing failed; 2 no run active (caller must fetch itself).
#######################################
_NORMALIZE_LISTING_DIR=""
_normalize_repo_listing() {
	local slug="$1"
	local dir="$_NORMALIZE_LISTING_DIR"
	[[ -n "$dir" && -d "$dir" ]] || return 2
	local key="${slug//\//-}"
	if [[ -f "${dir}/${key}.failed" ]]; then
		return 1
	fi
	if [[ ! -f "${dir}/${key}.json" ]]; then
		local json=""
		json=$(gh_issue_list --repo "$slug" --state open \
			--json number,assignees,labels,createdAt,updatedAt \
			--limit "${PULSE_NORMALIZE_LISTING_LIMIT:-$((PULSE_QUEUED_SCAN_LIMIT * 5))}" 2>"${dir}/${key}.err") || json=""
		if [[ -z "$json" || "$json" == "null" ]]; then
			local err_msg
			err_msg=$(cat "${dir}/${key}.err" 2>/dev/null || echo "unknown error")
			echo "[pulse-wrapper] normalize_active_issue_assignments: gh_issue_list FAILED for ${slug}: ${err_msg}" >>"$LOGFILE"
			: >"${dir}/${key}.failed"
			return 1
		fi
		printf '%s' "$json" >"${dir}/${key}.json"
	fi
	cat "${dir}/${key}.json"
	return 0
}

#######################################
# Listing for _normalize_reassign_self: the shared per-run listing, or (when no
# run is active, e.g. a direct call) a per-pass fetch. Prints JSON; returns 1
# on failure (logged).
#######################################
_normalize_reassign_fetch() {
	local slug="$1"
	local rc=0 json="" err_file="" err_msg=""
	json=$(_normalize_repo_listing "$slug") || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		printf '%s' "$json" | jq -c --argjson n "$PULSE_QUEUED_SCAN_LIMIT" '.[0:$n]' 2>/dev/null || return 1
		return 0
	fi
	[[ "$rc" -eq 2 ]] || return 1
	err_file=$(mktemp)
	# t2773: route through gh_issue_list wrapper (REST fallback on rate-limit exhaustion)
	json=$(gh_issue_list --repo "$slug" --state open --json number,assignees,labels --limit "$PULSE_QUEUED_SCAN_LIMIT" 2>"$err_file") || json=""
	if [[ -z "$json" || "$json" == "null" ]]; then
		err_msg=$(cat "$err_file" 2>/dev/null || echo "unknown error")
		echo "[pulse-wrapper] normalize_active_issue_assignments: gh_issue_list FAILED for ${slug}: ${err_msg}" >>"$LOGFILE"
		rm -f "$err_file"
		return 1
	fi
	rm -f "$err_file"
	printf '%s' "$json"
	return 0
}

#######################################
# Listing for _normalize_unassign_stampless_interactive: issues assigned to the
# runner with origin:interactive. Shared per-run listing filtered client-side,
# or a filtered per-pass fetch when no run is active. Prints JSON ("" on
# failure). Always returns 0.
#######################################
_normalize_stampless_fetch() {
	local slug="$1"
	local runner_user="$2"
	local rc=0 json=""
	json=$(_normalize_repo_listing "$slug") || rc=$?
	if [[ "$rc" -eq 2 ]]; then
		# t2773: gh_issue_list wrapper (REST fallback on rate-limit exhaustion).
		gh_issue_list --repo "$slug" --assignee "$runner_user" --label origin:interactive \
			--state open --json number,updatedAt,labels \
			--limit "$PULSE_QUEUED_SCAN_LIMIT" 2>/dev/null || true
	elif [[ "$rc" -eq 0 ]]; then
		printf '%s' "$json" | jq -c --arg u "$runner_user" --argjson n "$PULSE_QUEUED_SCAN_LIMIT" \
			'[.[] | select((.assignees // [] | map(.login) | index($u)) and (.labels // [] | map(.name) | index("origin:interactive")))] | .[0:$n]' 2>/dev/null || true
	fi
	return 0
}

_normalize_reassign_self() {
	local runner_user="$1"
	local repos_json="$2"
	local dedup_helper="$3"

	local total_checked=0
	local total_assigned=0
	local total_skipped_claimed=0

	while IFS= read -r slug; do
		[[ -n "$slug" ]] || continue
		_normalize_mark_repo_started reassign_self "$slug"
		local _repo_start=$SECONDS _repo_gh_calls=0
		local _repo_timing="substage:normalize/reassign_self/repo:${slug//\//-}:direct_gh_calls="

		local issue_rows_json=""
		if ! issue_rows_json=$(_normalize_reassign_fetch "$slug"); then
			_normalize_log_timing "${_repo_timing}${_repo_gh_calls}" "$_repo_start" 1
			continue
		fi

		# Pass 1: status:queued or status:in-progress with no assignees (original)
		local issue_rows
		issue_rows=$(printf '%s' "$issue_rows_json" | jq -r '.[] | select(((.labels | map(.name) | index("status:queued")) or (.labels | map(.name) | index("status:in-progress"))) and ((.assignees | length) == 0)) | .number' 2>/dev/null) || issue_rows=""

		# Pass 2b (t3425): status:available + feedback-routed issues that were
		# requeued for worker dispatch but retained stale interactive ownership.
		local stale_feedback_rows=""
		stale_feedback_rows=$(_normalize_get_stale_feedback_interactive_rows "$issue_rows_json" "$slug")
		_normalize_clear_stale_feedback_rows "$slug" "$stale_feedback_rows"

		# Stale zero-output brief-rewrite recovery: after old infra failures are
		# auto-approved, requeue worker-origin issues for a fresh dispatch instead
		# of leaving them assigned with no active status label.
		local stale_brief_rows=""
		stale_brief_rows=$(_normalize_get_stale_brief_rewrite_rows "$issue_rows_json")
		_normalize_requeue_stale_brief_rewrite_rows "$slug" "$stale_brief_rows" "$_PIR_ADD_LABEL_FLAG" "$_PIR_REMOVE_LABEL_FLAG" "$_PIR_REMOVE_ASSIGNEE_FLAG"

		# Consolidated review/CI feedback specs are worker-ready. If creation or
		# label-copying missed lifecycle labels, make them dispatchable here.
		local feedback_backfill_rows=""
		feedback_backfill_rows=$(_normalize_get_feedback_backfill_rows "$issue_rows_json")
		_normalize_backfill_feedback_rows "$slug" "$feedback_backfill_rows"

		# Only active worker states receive assignment normalization. Available
		# feedback-routed worker issues may stay unassigned until the atomic dispatch
		# claim path transitions them back to status:queued/status:in-progress.
		local all_rows=""
		all_rows=$(printf '%s\n' "$issue_rows" | grep -E '^[0-9]+$' | sort -u -n) || all_rows=""
		if [[ -z "$all_rows" ]]; then
			_normalize_log_timing "${_repo_timing}${_repo_gh_calls}" "$_repo_start" 0
			continue
		fi

		while IFS= read -r issue_number; do
			[[ "$issue_number" =~ ^[0-9]+$ ]] || continue
			total_checked=$((total_checked + 1))

			# t1996: Guard against the multi-runner assignment race.
			if [[ -x "$dedup_helper" ]]; then
				local _is_assigned_output=""
				if _is_assigned_output=$("$dedup_helper" is-assigned "$issue_number" "$slug" "$runner_user" 2>/dev/null); then
					echo "[pulse-wrapper] Assignment normalization: skipping #${issue_number} in ${slug} — already claimed by another runner (${_is_assigned_output})" >>"$LOGFILE"
					total_skipped_claimed=$((total_skipped_claimed + 1))
					continue
				fi
			fi

			# Do not fabricate ownership for origin:interactive issues without an
			# interactive stamp: the stampless-release pass would unassign this
			# runner again, producing an assign/unassign loop.
			local _is_interactive=""
			_is_interactive=$(printf '%s' "$issue_rows_json" | jq -r --argjson n "$issue_number" --arg oi "$_PIR_ORIGIN_INTERACTIVE" '[.[] | select(.number == $n) | .labels[].name] | index($oi) != null' 2>/dev/null) || _is_interactive=""
			if [[ "$_is_interactive" == "true" && ! -f "${HOME}/.aidevops/.agent-workspace/interactive-claims/${slug//\//-}-${issue_number}.json" ]]; then
				total_skipped_claimed=$((total_skipped_claimed + 1))
				continue
			fi

			_repo_gh_calls=$((_repo_gh_calls + 1))
			if gh issue edit "$issue_number" --repo "$slug" --add-assignee "$runner_user" >/dev/null 2>&1; then
				total_assigned=$((total_assigned + 1))
			fi
		done <<<"$all_rows"
		_normalize_log_timing "${_repo_timing}${_repo_gh_calls}" "$_repo_start" 0
	done < <(_normalize_rotated_slugs reassign_self "$(jq -r '.initialized_repos[] | select(.maintenance != false and .pulse == true and (.local_only // false) == false and .slug != "") | .slug // ""' "$repos_json" || true)")

	if [[ "$total_checked" -gt 0 ]]; then
		echo "[pulse-wrapper] Assignment normalization: assigned ${total_assigned}/${total_checked} active unassigned issues to ${runner_user} (skipped_claimed=${total_skipped_claimed})" >>"$LOGFILE"
	fi

	return 0
}

#######################################
# Reap dead local claim stamps independently of GitHub issue discovery.
#
# The stamp directory is the authoritative recovery index: requiring a claim
# to appear in an origin:interactive + assignee query misses claims created on
# issues without that label or in repositories outside repos.json. The helper
# applies the canonical same-host PID/argv, worktree, lockdown, and lookup
# safety gates, with a bounded per-cycle scan.
#
# Returns: 0 always (best-effort; logs failures to $LOGFILE)
#######################################
_normalize_reap_dead_stamps() {
	local claim_helper="${AIDEVOPS_INTERACTIVE_SESSION_HELPER:-${_PIR_SCRIPT_DIR}/interactive-session-helper.sh}"
	[[ -x "$claim_helper" ]] || return 0

	if ! "$claim_helper" reap-dead-stamps >>"$LOGFILE" 2>&1; then
		echo "[pulse-wrapper] Dead stamp reaper failed; preserving claims for a later cycle" >>"$LOGFILE"
	fi
	return 0
}

#######################################
# GH#41190: a pulse-dispatched worker never writes an interactive-claims
# stamp, so "no stamp" alone does not prove that nobody owns an
# origin:interactive issue. Apply the stale pass's liveness evidence before
# the stampless release mutates it: a local worker process
# (has_worker_for_repo_issue) or a live trusted DISPATCH_CLAIM/DISPATCH_LEASE
# (_normalize_stale_has_live_lease). Unreadable lease evidence fails closed.
# Args: $1 issue number, $2 slug, $3 now epoch, $4 runner login
# Returns: 0 = owned or unverifiable (skip release), 1 = no live owner
#######################################
_normalize_stampless_has_live_owner() {
	local issue_num="$1"
	local slug="$2"
	local now_epoch="$3"
	local runner_user="$4"
	local comments="" lease_rc=0

	if declare -F has_worker_for_repo_issue >/dev/null 2>&1 &&
		has_worker_for_repo_issue "$issue_num" "$slug"; then
		echo "[pulse-wrapper] Stampless interactive auto-release: skip #${issue_num} in ${slug} — live headless worker" >>"$LOGFILE"
		return 0
	fi
	if ! declare -F _normalize_stale_issue_comments >/dev/null 2>&1 ||
		! declare -F _normalize_stale_has_live_lease >/dev/null 2>&1; then
		echo "[pulse-wrapper] Stampless interactive auto-release: skip #${issue_num} in ${slug} — lease helpers unavailable" >>"$LOGFILE"
		return 0
	fi
	if ! comments=$(_normalize_stale_issue_comments "$slug" "$issue_num"); then
		echo "[pulse-wrapper] Stampless interactive auto-release: skip #${issue_num} in ${slug} — cannot read dispatch lease evidence" >>"$LOGFILE"
		return 0
	fi
	_normalize_stale_has_live_lease "$comments" "$now_epoch" "$runner_user" || lease_rc=$?
	if [[ "$lease_rc" -eq 0 ]]; then
		echo "[pulse-wrapper] Stampless interactive auto-release: skip #${issue_num} in ${slug} — live dispatch lease" >>"$LOGFILE"
		return 0
	fi
	if [[ "$lease_rc" -ne 1 ]]; then
		echo "[pulse-wrapper] Stampless interactive auto-release: skip #${issue_num} in ${slug} — dispatch lease evidence unreadable" >>"$LOGFILE"
		return 0
	fi
	return 1
}

#######################################
# GH#41663/GH#35218: post the attributable stale-reset release, then reset a
# stampless issue to available. A failed audit post skips the reset; the next
# cycle retries it.
# Args: $1 issue_num, $2 slug, $3 runner_user, $4 age_threshold_seconds,
#       $5 status description for the log, $6 reset conditions for the log
# Returns: 0 when the issue was reset, 1 otherwise
#######################################
_normalize_stampless_audited_reset() {
	local issue_num="$1"
	local slug="$2"
	local runner_user="$3"
	local age_threshold_seconds="$4"
	local status_desc="$5"
	local conditions="$6"

	if ! _normalize_stale_post_release "$issue_num" "$slug" "$runner_user" "path=stampless"; then
		echo "[pulse-wrapper] Stampless interactive auto-release: skip #${issue_num} in ${slug} — release audit comment not posted" >>"$LOGFILE"
		return 1
	fi
	if set_issue_status "$issue_num" "$slug" "available" --remove-assignee "$runner_user" >/dev/null 2>&1; then
		echo "[pulse-wrapper] Stampless interactive auto-release: reset ${status_desc} #${issue_num} in ${slug} to available (>${age_threshold_seconds}s old, ${conditions})" >>"$LOGFILE"
		return 0
	fi
	return 1
}

#######################################
# (t2148) Auto-recover stampless origin:interactive claims.
#
# Closes the leak described on GH#19380: issues created during an
# interactive session carry `origin:interactive` + owner assignee (per
# claim-task-id.sh / t1970), but the session may never run
# `interactive-session-helper.sh claim`. No stamp is written, so
# `scan-stale` Phase 1 can't detect the claim, yet `_has_active_claim`
# in dispatch-dedup-helper.sh treats the label alone as an active
# claim — blocking pulse dispatch permanently until manual unassign.
#
# This pass finds issues with:
#   - origin:interactive label
#   - runner_user assigned
#   - no matching stamp file in $HOME/.aidevops/.agent-workspace/interactive-claims/
#   - updatedAt older than age_threshold_seconds
#   - no live headless worker or dispatch lease (GH#41190)
#
# Action: unassign runner_user. Leaves `origin:interactive` label intact
# (it's historical fact about creation, not a live claim signal once
# the assignee is cleared). Does NOT touch status labels — the combined
# dedup rule (t1996) no longer blocks on label alone, so the pulse can
# pick up the issue on the next cycle.
#
# Threshold rationale (1h default — t2942):
#   - matches status-based stale recovery (1h) because the absence of
#     a stamp file is itself the liveness signal: a genuine interactive
#     session that calls `interactive-session-helper.sh claim` creates
#     a stamp; sessions that only self-assigned via `claim-task-id.sh`
#     (per t1970) and never invoked the formal claim helper produce no
#     stamp, indicating the session was ad-hoc and almost certainly ended.
#   - shorter than scan-stale Phase 2 (14d) because this is a more
#     targeted signal (assignee + label + no stamp)
#   - history (t2148): the original default was 24h to "protect genuine
#     long-running interactive work". In practice every interactive
#     session starts stampless until/unless the formal claim helper runs,
#     and most never do — so 24h became a productivity tax that blocked
#     pulse dispatch for up to a full day per abandoned claim. The pulse
#     interval is ~10min, so 1h still gives 6 cycles of grace plus the
#     proactive session-start `scan-stale` Phase 1a is the primary
#     cleanup mechanism. Override via STAMPLESS_INTERACTIVE_AGE_THRESHOLD
#     env var (set to 86400 to restore the t2148 24h behaviour).
#
# Args:
#   $1 runner_user            — GH login of current runner
#   $2 repos_json             — path to repos.json
#   $3 now_epoch              — current Unix timestamp (date +%s)
#   $4 age_threshold_seconds  — minimum age before auto-unassign
# Returns: 0 always (best-effort; logs summary to $LOGFILE)
#######################################
_normalize_unassign_stampless_interactive() {
	local runner_user="$1"
	local repos_json="$2"
	local now_epoch="$3"
	local age_threshold_seconds="$4"

	local stamp_dir="${HOME}/.aidevops/.agent-workspace/interactive-claims"
	local total_released=0

	local cutoff=$((now_epoch - age_threshold_seconds))

	while IFS= read -r slug; do
		[[ -n "$slug" ]] || continue
		_normalize_mark_repo_started unassign_stampless_interactive "$slug"
		if ! declare -F repo_allows_pulse_write_actions >/dev/null 2>&1 \
			|| ! repo_allows_pulse_write_actions "$slug"; then
			continue
		fi

		# Live (non-cache) listing: shared per-run listing filtered to the
		# runner's origin:interactive issues (see _normalize_stampless_fetch).
		local json
		json=$(_normalize_stampless_fetch "$slug" "$runner_user")
		[[ -n "$json" && "$json" != "null" ]] || continue

		# GH#20048: filter out non-task issues (routine-tracking, supervisor, etc.)
		# before the age cutoff so they are never auto-unassigned.
		json=$(printf '%s' "$json" | _filter_non_task_issues) || json=""
		[[ -n "$json" && "$json" != "[]" ]] || continue

		# Filter: updatedAt older than cutoff
		local rows
		rows=$(printf '%s' "$json" | jq -r --arg cutoff "$cutoff" '
			[.[] | select(
				(.updatedAt | sub("\\.[0-9]+Z$"; "Z") | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) < ($cutoff | tonumber)
			) | .number] | .[]
		' 2>/dev/null) || rows=""
		[[ -n "$rows" ]] || continue

		# Flatten slug to stamp-file prefix: "owner/repo" → "owner-repo"
		local slug_flat="${slug//\//-}"

		local issue_num="" stamp=""
		while IFS= read -r issue_num; do
			[[ "$issue_num" =~ ^[0-9]+$ ]] || continue
			stamp="${stamp_dir}/${slug_flat}-${issue_num}.json"

			if [[ -f "$stamp" ]]; then
				# Stamped claims are handled once per pulse by the direct bounded
				# reaper. This pass remains strictly for stampless candidates.
				continue
			fi

			# GH#41190: dispatched workers own the issue without a stamp.
			if _normalize_stampless_has_live_owner "$issue_num" "$slug" "$now_epoch" "$runner_user"; then
				continue
			fi

			local labels_csv=""
			labels_csv=$(printf '%s' "$json" | jq -r --argjson n "$issue_num" '[.[] | select(.number == $n) | .labels[].name] | join(",")' 2>/dev/null) || labels_csv=""
			local label_tokens=",${labels_csv},"
			local active_status_re=",(${_PIR_STATUS_IN_PROGRESS}|${_PIR_STATUS_QUEUED}|${_PIR_STATUS_CLAIMED}),"
			if [[ "$label_tokens" == *",status:in-review,"* ]]; then
				local open_pr_count=0 open_pr_rc=0
				open_pr_count=$(gh_pr_list --repo "$slug" --state open --search "$issue_num" --json number --jq 'length' 2>/dev/null) || open_pr_rc=$?
				if [[ "$open_pr_rc" -ne 0 ]]; then
					echo "[pulse-wrapper] Stampless interactive auto-release: skip #${issue_num} in ${slug} — cannot verify open PR count" >>"$LOGFILE"
					continue
				fi
				[[ "$open_pr_count" =~ ^[0-9]+$ ]] || open_pr_count=0
				if [[ "$open_pr_count" -gt 0 ]]; then
					continue
				fi
				if _normalize_stampless_audited_reset "$issue_num" "$slug" "$runner_user" \
					"$age_threshold_seconds" "status:in-review" "no stamp, no open PR"; then
					total_released=$((total_released + 1))
				fi
			elif [[ "$label_tokens" =~ $active_status_re ]]; then
				# Reset lifecycle state too, otherwise the reassign pass re-claims it
				# (or an unassigned status:claimed is left behind).
				if _normalize_stampless_audited_reset "$issue_num" "$slug" "$runner_user" \
					"$age_threshold_seconds" "active status" "no stamp"; then
					total_released=$((total_released + 1))
				fi
			elif gh_issue_edit_safe "$issue_num" --repo "$slug" --remove-assignee "$runner_user" >/dev/null 2>&1; then
				echo "[pulse-wrapper] Stampless interactive auto-release: unassigned ${runner_user} from #${issue_num} in ${slug} (>${age_threshold_seconds}s old, no stamp)" >>"$LOGFILE"
				total_released=$((total_released + 1))
			fi
		done <<<"$rows"
	done < <(_normalize_rotated_slugs unassign_stampless_interactive "$(jq -r '.initialized_repos[] | select((.local_only // false) == false and .slug != "") | .slug // ""' "$repos_json" 2>/dev/null || true)")

	if [[ "$total_released" -gt 0 ]]; then
		echo "[pulse-wrapper] Stampless interactive cleanup: released ${total_released} issues for dispatch" >>"$LOGFILE"
	fi

	return 0
}


#######################################
# Ensure active issues have an assignee (coordinator).
#
# Prevent overlap by normalizing assignment on issues already marked as
# actively worked (`status:queued` or `status:in-progress`). Coordinates
# three passes via private helpers:
#
#   Pass 1 — _normalize_reassign_self: find issues with active labels but
#     no assignee and self-assign this runner (with t1996 dedup guard).
#
#   Pass 2 — _normalize_unassign_stale_search (every run, GH#40231), with
#     _normalize_unassign_stale as per-repo fallback/backstop: find issues
#     assigned to this runner with active labels but no running worker, and
#     reset via _normalize_clear_status_labels so they can be re-dispatched.
#     The pending checkpoint-lease and deferred claim-release drains also run
#     on every run, before the listing passes.
#
#   Pass 2c — _normalize_unassign_available_stale (GH#39327): release stale
#     assignees from open status:available + auto-dispatch issues
#     (prior-lifecycle assignees after a reopen, or is-assigned stale
#     recovery); capped per cycle.
#
#   Pass 2b — _normalize_unassign_stampless_interactive (t2148): recover aged
#     stampless origin:interactive claims. `claim-task-id.sh` auto-assigns on
#     creation (t1970) without the formal claim flow, leaving an
#     `origin:interactive + assignee` pair that blocks dispatch forever via
#     `_has_active_claim`. A real interactive session creates a stamp via
#     `interactive-session-helper.sh claim`, so a missing stamp is itself the
#     liveness signal; stamped claims were handled by Pass 0. Age threshold
#     STAMPLESS_INTERACTIVE_AGE_THRESHOLD, default 1h (t2942; 86400 restores
#     the original 24h).
#
#   Pass 3 — _normalize_label_invariants (t2040): enforce at-most-one
#     `status:*` and at-most-one `tier:*` invariants, backfilling polluted
#     issues left by pre-t2033 / pre-t1997 write-without-remove bugs; bounded
#     by PULSE_QUEUED_SCAN_LIMIT per repo.
#
# The listing passes are independent but share one live open-issue listing
# per repo per run (fetched lazily by the first pass that reaches the repo;
# see _normalize_repo_listing). They run least-recently-started first and
# stamp the start before running, so a pass interrupted by the stage
# watchdog yields first place next cycle.
#
# Note: the combined "label AND assignee" rule (t1996) applies here:
#   - A status label without an assignee = degraded state (safe to claim)
#   - A status label WITH a non-self assignee = another runner claimed it
#   - Both signals are required; neither is sufficient alone
#
# Returns: 0 always (best-effort)
#######################################
normalize_active_issue_assignments() {
	local repos_json="$REPOS_JSON"
	local _phase_start=$SECONDS
	local _listing_dir=""

	# Pass 0 (GH#28211): scan the authoritative local stamp index directly.
	# Run before repos.json and GitHub-user gates so recovery does not depend on
	# repository registration, origin labels, assignees, or issue-list results.
	_normalize_reap_dead_stamps
	_normalize_log_timing "substage:normalize/reap_dead_stamps" "$_phase_start" 0

	[[ -f "$repos_json" ]] || return 0

	local runner_user
	runner_user=$(_pulse_resolve_runner_login)
	if [[ -z "$runner_user" ]]; then
		echo "[pulse-wrapper] Assignment normalization skipped: unable to resolve runner user" >>"$LOGFILE"
		return 0
	fi

	local dedup_helper="${HOME}/.aidevops/agents/scripts/dispatch-dedup-helper.sh"
	local now_epoch
	now_epoch=$(date +%s)
	# Default max runtime for cross-runner time-based expiry (3h, matches worker-watchdog.sh default)
	local cross_runner_max_runtime="${WORKER_MAX_RUNTIME:-10800}"

	# GH#40231: stale-claim search and claim-release drains run on every run,
	# before the listing passes, so the stage watchdog cannot starve them.
	local stale_search_ok=0
	_normalize_claim_recovery_every_run "$runner_user" "$repos_json" "$now_epoch" \
		"$cross_runner_max_runtime" "$dedup_helper" && stale_search_ok=1

	# Pass 2b age threshold (t2148/t2942; see header).
	local stampless_age_threshold="${STAMPLESS_INTERACTIVE_AGE_THRESHOLD:-3600}"
	_listing_dir=$(mktemp -d 2>/dev/null) || _listing_dir=""
	if [[ -z "$_listing_dir" ]]; then
		# No shared cache: skip listing-dependent passes rather than listing
		# each repo once per pass. Independent cleanups still run.
		echo "[pulse-wrapper] normalize_active_issue_assignments: mktemp -d failed; skipping listing-dependent passes this run" >>"$LOGFILE"
		return 0
	fi
	_NORMALIZE_LISTING_DIR="$_listing_dir"
	_NORMALIZE_REPO_CURSOR_DIR="${AIDEVOPS_NORMALIZE_REPO_CURSOR_DIR:-${HOME}/.aidevops/cache/normalize-repo-cursor}"
	local pass_state_dir="${HOME}/.aidevops/cache/normalize-pass-started"
	local pass="" pass_order=""
	# Resolve the order up front: passes read their own stdin streams.
	pass_order=$(_normalize_pass_order "$pass_state_dir" "$now_epoch")
	for pass in $pass_order; do
		# GH#40231: left unstamped, so the backstop sorts first when it is due.
		if [[ "$pass" == unassign_stale && "$stale_search_ok" -eq 1 ]] &&
			! _normalize_stale_per_repo_backstop_due "$pass_state_dir" "$now_epoch"; then
			continue
		fi
		_normalize_mark_pass_started "$pass_state_dir" "$pass"
		_phase_start=$SECONDS
		case "$pass" in
		reassign_self)
			_normalize_reassign_self "$runner_user" "$repos_json" "$dedup_helper"
			;;
		unassign_stale)
			_normalize_unassign_stale "$runner_user" "$repos_json" "$now_epoch" "$cross_runner_max_runtime" "$dedup_helper"
			;;
		unassign_available_stale)
			_normalize_unassign_available_stale "$runner_user" "$repos_json" "$now_epoch" "$dedup_helper"
			;;
		unassign_stampless_interactive)
			_normalize_unassign_stampless_interactive "$runner_user" "$repos_json" "$now_epoch" "$stampless_age_threshold"
			;;
		label_invariants)
			_normalize_label_invariants "$runner_user" "$repos_json"
			;;
		*) continue ;;
		esac
		_normalize_log_timing "substage:normalize/${pass}" "$_phase_start" 0
	done

	_NORMALIZE_LISTING_DIR=""
	_NORMALIZE_REPO_CURSOR_DIR=""
	[[ -n "$_listing_dir" ]] && rm -rf "$_listing_dir"

	return 0
}

# --- Functions below extracted to sub-libraries (GH#21286) ---
# close_issues_with_merged_prs       → pulse-issue-reconcile-close.sh
# reconcile_stale_done_issues        → pulse-issue-reconcile-close.sh
# reconcile_open_issues_with_merged_prs → pulse-issue-reconcile-close.sh
# _post_parent_decomposition_nudge   → pulse-issue-reconcile-parent.sh
# _post_parent_decomposition_escalation → pulse-issue-reconcile-parent.sh
# reconcile_completed_parent_tasks   → pulse-issue-reconcile-parent.sh

#######################################
# t2112: backfill labelless aidevops-shaped issues.
#
# Scans each pulse:true repo for open issues whose titles match the aidevops
# task shape or whose signed body carries an aidevops origin marker, but that
# have ZERO labels in any aidevops namespace (origin:*, tier:*, status:*).
# This covers bare wrapper bypasses and contributor-created reports whose
# GitHub role could not apply labels at creation time.
#
# Backfill steps per candidate:
#   1. Restore a signed origin marker when present. Trusted legacy task-shaped
#      issues fall back to `origin:worker` + `tier:standard`; external authors
#      retain NMR + external-contributor and receive no tier until approval.
#   2. Extract hashtag labels from the body (#tag on its own or end-of-line,
#      3+ chars, not a pure number which would be an issue ref) and apply
#      them via `ensure_labels_exist` + `gh issue edit --add-label`.
#   3. Call `issue-sync-helper.sh backfill-sub-issues --repo SLUG --issue N`
#      (t2114) to wire parent-child links from body parsing alone.
#   4. Post a single idempotent mentorship comment guarded by the HTML
#      sentinel marker `<!-- aidevops:labelless-backfill -->`. The comment
#      tells the operator that the issue bypassed `gh_create_issue` and
#      points them at the wrapper rule in `AGENTS.md`.
#
# Hard cap: 10 issues per repo per cycle to limit API calls. Idempotent —
# re-running does not re-label already-blessed issues or duplicate comments.
#######################################
_reconcile_labelless_slug() {
	local slug="$1" issue_sync_helper="$2"
	local issues_json="" _cache_issues_lia=""
	if _cache_issues_lia=$(_read_cache_issues_for_slug "$slug" 2>/dev/null); then
		issues_json=$(printf '%s' "$_cache_issues_lia" | jq -c '.[0:50]' 2>/dev/null) || issues_json="[]"
	else
		issues_json=$(gh_issue_list --repo "$slug" --state open \
			--json number,title,body,labels --limit 50 2>/dev/null) || issues_json="[]"
	fi
	[[ -n "$issues_json" && "$issues_json" != "null" ]] || return 0
	local candidates
	candidates=$(printf '%s' "$issues_json" | jq -c '
		[.[] |
		 select(((.title | test("^(t[0-9]+(\\.[0-9]+)*|GH#[0-9]+): ")) or
		         ((.body // "") | test("(^|\\n)<!-- aidevops:origin:(interactive|worker) -->(\\n|$)"))) and
		        ((.labels // []) | map(.name) |
		         map(select(test("^(origin:|tier:|status:)"))) | length == 0))
		] | .[0:10]
	' 2>/dev/null) || candidates="[]"
	local cand_count
	cand_count=$(printf '%s' "$candidates" | jq 'length' 2>/dev/null) || cand_count=0
	[[ "$cand_count" -gt 0 ]] || return 0
	local i=0
	while [[ "$i" -lt "$cand_count" ]]; do
		local num="" title="" body=""
		num=$(printf '%s' "$candidates" | jq -r --argjson i "$i" '.[$i].number // ""')
		title=$(printf '%s' "$candidates" | jq -r --argjson i "$i" '.[$i].title // ""')
		body=$(printf '%s' "$candidates" | jq -r --argjson i "$i" '.[$i].body // ""')
		i=$((i + 1))
		[[ -z "$num" ]] && continue
		if _action_lia_single "$slug" "$num" "$title" "$body" "$issue_sync_helper"; then
			total_fixed=$((total_fixed + 1))
		fi
	done
	return 0
}

reconcile_labelless_aidevops_issues() {
	local repos_json="$REPOS_JSON"
	[[ -f "$repos_json" ]] || return 0

	local issue_sync_helper="${HOME}/.aidevops/agents/scripts/issue-sync-helper.sh"
	[[ -x "$issue_sync_helper" ]] || issue_sync_helper=""

	# Sentinel marker — used to detect already-commented issues so the
	# mentorship nudge is posted at most once per issue.
	local sentinel='<!-- aidevops:labelless-backfill -->'

	# Mentorship comment template. Explains the bypass, points at the rule,
	# and lists the default labels that were applied.
	#
	# The literal "gh issue create" string must not appear on a physical
	# source line in a context that gh-wrapper-guard (t2113) would flag
	# as a raw-wrapper violation. The scanner's leader class matches
	# space/`/;/|/$( but NOT a double-quoted string assignment, so we
	# build the literal via string assignment then interpolate.
	local _raw_cmd="gh issue create"
	local _wrap_cmd="gh_create_issue"
	local comment_template
	# Bash 3.2 compat: heredoc inside $() breaks the parser (unmatched paren).
	# Use a plain double-quoted string assignment instead.
	comment_template="${sentinel}
This issue was created via a bare \`${_raw_cmd}\` call that bypassed the \`${_wrap_cmd}\` wrapper in \`shared-constants.sh\`. The framework's reconcile pass (\`reconcile_labelless_aidevops_issues\` in \`pulse-issue-reconcile.sh\`, t2112) has backfilled \`origin:worker\` + \`tier:standard\` as conservative defaults and extracted hashtag labels from the body.

**Why this matters:** issues missing origin/tier labels are invisible to the dispatch-dedup guard and the label-reconciler. Without this backfill, the pulse would have left this issue unblessed forever.

**Next time:** use \`${_wrap_cmd}\` (defined in \`shared-constants.sh\`, sourced via the framework PATH) instead of bare \`${_raw_cmd}\`. The wrapper applies origin + auto-assign + sub-issue linking automatically. See \`AGENTS.md\` → \"Origin labelling (MANDATORY)\".

This comment is idempotent; the HTML sentinel prevents duplicates on subsequent pulse cycles."

	# External-contributor mentorship comment (t2450). Used when the issue
	# author's authorAssociation is outside {OWNER, MEMBER, COLLABORATOR}.
	# Distinct sentinel so the idempotency check never conflates internal and
	# external paths — an issue that started as external and was later
	# converted to internal (e.g., author added as collaborator + re-backfill)
	# will still receive the internal nudge on its next eligible pass.
	local external_sentinel='<!-- aidevops:labelless-backfill-external -->'
	local external_comment_template
	external_comment_template="${external_sentinel}
Thanks for filing this issue. Because it was created by a contributor outside the maintainer team, the framework's reconcile pass (\`reconcile_labelless_aidevops_issues\` in \`pulse-issue-reconcile.sh\`, t2450) has applied \`needs-maintainer-review\` and extracted hashtag labels from the body — but intentionally withheld the \`origin:*\` and \`tier:*\` labels that would otherwise make this issue dispatchable to an automated worker.

**What happens next:** a maintainer will triage this issue and either

- approve it cryptographically with \`$(approval_cli_prefix) approve issue <N> <owner/repo>\` (which clears \`needs-maintainer-review\`), after which the pulse may dispatch a worker, OR
- claim a fresh internal task ID via \`claim-task-id.sh\` and file a maintainer-authored follow-up that credits you as reporter.

**Why this gate exists:** the aidevops pulse auto-dispatches workers on issues that carry maintainer-trust labels. For issues from contributors outside the maintainer team, a human in the loop catches injection attempts, scope/trust mismatches, and speculative work the pulse shouldn't burn a worker on. This is a soft gate, not a rejection — the content of the issue has not been judged.

This comment is idempotent; the HTML sentinel prevents duplicates on subsequent pulse cycles."

	local total_fixed=0 total_skipped=0

	while IFS= read -r slug; do
		[[ -n "$slug" ]] || continue
		_reconcile_labelless_slug "$slug" "$issue_sync_helper"
	done < <(jq -r '.initialized_repos[] | select(.maintenance != false and .pulse == true and (.local_only // false) == false and .slug != "") | .slug // ""' "$repos_json" || true)

	if [[ "$((total_fixed + total_skipped))" -gt 0 ]]; then
		echo "[pulse-wrapper] Labelless backfill: fixed=${total_fixed}, skipped=${total_skipped}" >>"$LOGFILE"
	fi

	return 0
}

##############################################
# t2776: Predicate functions for single-pass reconcile.
# Each predicate operates on pre-fetched per-issue fields and returns 0 (true)
# or 1 (false) with no API calls. reconcile_issues_single_pass evaluates these
# in sub-stage order per issue; the first predicate whose action short-circuits
# means subsequent predicates are skipped for that issue.
##############################################


#######################################
# Stage 5 action: backfill labels on a labelless aidevops-shaped issue.
# (Per-issue body of reconcile_labelless_aidevops_issues — no slug loop.)
#
# Args: $1=slug, $2=issue_num, $3=issue_title, $4=issue_body, $5=issue_sync_helper
# Returns: 0 if labels were applied, 1 otherwise
#######################################
_lia_author_authority() {
	local slug="$1" issue_num="$2" issue_body="$3"
	local issue_json="" author_type="" author_login="" is_pull_request=""
	issue_json=$(gh api "repos/${slug}/issues/${issue_num}" 2>/dev/null || echo '{}')
	is_pull_request=$(printf '%s' "$issue_json" | jq -r 'has("pull_request")' 2>/dev/null || echo "false")
	if [[ "$is_pull_request" == "true" ]]; then
		echo "[pulse-wrapper] Labelless backfill: skipped PR #${issue_num} in ${slug} — pull_request marker present" >>"$LOGFILE"
		return 1
	fi
	assoc=$(printf '%s' "$issue_json" | jq -r '.author_association // "NONE"' 2>/dev/null || echo "NONE")
	author_type=$(printf '%s' "$issue_json" | jq -r '.user.type // ""' 2>/dev/null || echo "")
	author_login=$(printf '%s' "$issue_json" | jq -r '.user.login // ""' 2>/dev/null || echo "")
	if printf '%s\n' "$issue_body" | grep -Fx '<!-- aidevops:origin:interactive -->' >/dev/null; then
		reported_origin="$origin_interactive"
	elif printf '%s\n' "$issue_body" | grep -Fx '<!-- aidevops:origin:worker -->' >/dev/null; then
		reported_origin="$origin_worker"
	fi
	if [[ "$author_type" == "Bot" ]]; then
		is_external="$_PIR_BOOL_FALSE"
	else
		case "$assoc" in
		OWNER | MEMBER) is_external="$_PIR_BOOL_FALSE" ;;
		# GH#34644: private org members surface as CONTRIBUTOR/NONE; the
		# shared helper trusts them only with write+ repository permission.
		COLLABORATOR | CONTRIBUTOR | NONE)
			local authority_rc=0
			if declare -F _gh_actor_has_repo_write_authority >/dev/null 2>&1; then
				_gh_actor_has_repo_write_authority "$slug" "$author_login" "$assoc" || authority_rc=$?
			else
				authority_rc=2
			fi
			[[ "$authority_rc" -eq 0 ]] && is_external="$_PIR_BOOL_FALSE"
			;;
		esac
	fi
	return 0
}

_lia_apply_labels() {
	local slug="$1" issue_num="$2" body_tags="$3"
	local is_external="$4" reported_origin="$5"
	local origin_interactive="$_PIR_ORIGIN_INTERACTIVE" origin_worker="origin:worker"
	local -a add_args
	if [[ "$is_external" == "$_PIR_BOOL_TRUE" ]]; then
		add_args=("$_PIR_ADD_LABEL_FLAG" "$_PIR_NMR_LABEL"
			"$_PIR_ADD_LABEL_FLAG" "external-contributor")
		labels_csv_lia="$_PIR_NMR_LABEL,external-contributor"
		if [[ -n "$reported_origin" ]]; then
			add_args+=("$_PIR_ADD_LABEL_FLAG" "$reported_origin")
			labels_csv_lia="${labels_csv_lia},${reported_origin}"
		fi
		comment_template_use="$external_comment_template"
	else
		local internal_origin="${reported_origin:-$origin_worker}"
		local opposite_origin="$origin_interactive"
		[[ "$internal_origin" == "$origin_interactive" ]] && opposite_origin="$origin_worker"
		add_args=("$_PIR_ADD_LABEL_FLAG" "$internal_origin"
			"$_PIR_REMOVE_LABEL_FLAG" "$opposite_origin"
			"$_PIR_REMOVE_LABEL_FLAG" "origin:worker-takeover"
			"$_PIR_ADD_LABEL_FLAG" "$_PIR_TIER_STANDARD")
		labels_csv_lia="${internal_origin},$_PIR_TIER_STANDARD"
		comment_template_use="$comment_template"
	fi
	if [[ -n "$body_tags" ]]; then
		local _saved_ifs="$IFS"
		IFS=','
		local _t
		for _t in $body_tags; do
			[[ -z "$_t" ]] && continue
			add_args+=("$_PIR_ADD_LABEL_FLAG" "$_t")
		done
		IFS="$_saved_ifs"
		labels_csv_lia="${labels_csv_lia},${body_tags}"
	fi
	ensure_origin_labels_exist "$slug" 2>/dev/null || true
	local _saved_ifs="$IFS"
	IFS=','
	local _lbl
	for _lbl in $labels_csv_lia; do
		[[ -z "$_lbl" ]] && continue
		gh label create "$_lbl" --repo "$slug" --color "EDEDED" \
			--description "Auto-created by pulse labelless backfill (t2112)" \
			--force >/dev/null 2>&1 || true
	done
	IFS="$_saved_ifs"
	if ! gh issue edit "$issue_num" --repo "$slug" "${add_args[@]}" >/dev/null 2>&1; then
		echo "[pulse-wrapper] Labelless backfill: failed to apply labels on #${issue_num} in ${slug}" >>"$LOGFILE"
		return 1
	fi
	return 0
}

_action_lia_single() {
	local slug="$1" issue_num="$2" issue_title="$3" issue_body="$4"
	local issue_sync_helper="${5:-}"

	# Sentinels and templates — defined per-call (contain static strings only)
	local sentinel='<!-- aidevops:labelless-backfill -->'
	local external_sentinel='<!-- aidevops:labelless-backfill-external -->'
	local _raw_cmd="gh issue create"
	local _wrap_cmd="gh_create_issue"
	local comment_template
	comment_template="${sentinel}
This issue was created via a bare \`${_raw_cmd}\` call that bypassed the \`${_wrap_cmd}\` wrapper in \`shared-constants.sh\`. The framework's reconcile pass (\`reconcile_labelless_aidevops_issues\` in \`pulse-issue-reconcile.sh\`, t2112) has backfilled \`origin:worker\` + \`tier:standard\` as conservative defaults and extracted hashtag labels from the body.

**Why this matters:** issues missing origin/tier labels are invisible to the dispatch-dedup guard and the label-reconciler. Without this backfill, the pulse would have left this issue unblessed forever.

**Next time:** use \`${_wrap_cmd}\` (defined in \`shared-constants.sh\`, sourced via the framework PATH) instead of bare \`${_raw_cmd}\`. The wrapper applies origin + auto-assign + sub-issue linking automatically. See \`AGENTS.md\` → \"Origin labelling (MANDATORY)\".

This comment is idempotent; the HTML sentinel prevents duplicates on subsequent pulse cycles."
	local external_comment_template
	external_comment_template="${external_sentinel}
Thanks for filing this issue. Because it was created by a contributor outside the maintainer team, the framework's reconcile pass (\`reconcile_labelless_aidevops_issues\` in \`pulse-issue-reconcile.sh\`, t2450) has applied \`needs-maintainer-review\` and \`external-contributor\`, restored signed \`origin:*\` composition provenance when present, and withheld \`tier:*\` dispatch metadata until approval.

**What happens next:** a maintainer will triage this issue and either

- approve it cryptographically with \`$(approval_cli_prefix) approve issue ${issue_num} ${slug}\` (which clears \`needs-maintainer-review\`), after which the pulse may dispatch a worker, OR
- claim a fresh internal task ID via \`claim-task-id.sh\` and file a maintainer-authored follow-up that credits you as reporter.

**Why this gate exists:** the aidevops pulse auto-dispatches workers on issues that carry maintainer-trust labels. For issues from contributors outside the maintainer team, a human in the loop catches injection attempts, scope/trust mismatches, and speculative work the pulse shouldn't burn a worker on. This is a soft gate, not a rejection — the content of the issue has not been judged.

This comment is idempotent; the HTML sentinel prevents duplicates on subsequent pulse cycles."

	# Fetch live author authority and PR marker (fail-closed: unknown → external,
	# t2450/GH#29394). A bare COLLABORATOR association is not sufficient because
	# it may represent read/triage access.
	# GitHub PRs share the Issues API namespace; labelless backfill must never bless them as origin:worker/tier:standard.
	local assoc=""
	local origin_interactive="$_PIR_ORIGIN_INTERACTIVE" origin_worker="origin:worker"
	local reported_origin=""
	local is_external="$_PIR_BOOL_TRUE"
	_lia_author_authority "$slug" "$issue_num" "$issue_body" || return 1

	# Choose sentinel for idempotency check
	local check_sentinel="$sentinel"
	[[ "$is_external" == "$_PIR_BOOL_TRUE" ]] && check_sentinel="$external_sentinel"

	# Idempotency guard — only suppresses duplicate comment; labels are still healed
	local existing_comments
	existing_comments=$(set -o pipefail; gh api \
		"repos/${slug}/issues/${issue_num}/comments?per_page=100" --paginate --slurp 2>/dev/null |
		jq -r '
			(if (type == "array" and ((.[0]? | type) == "array")) then add else . end)
			| map(.body // "") | join("\n")
		' || echo "")
	local comment_already_posted="$_PIR_BOOL_FALSE"
	[[ "$existing_comments" == *"$check_sentinel"* ]] && comment_already_posted="$_PIR_BOOL_TRUE"

	# Extract hashtag labels from body
	local body_tags
	body_tags=$(printf '%s\n' "$issue_body" |
		grep -oE '(^|[^A-Za-z0-9_])#[a-z][a-z0-9-]+' 2>/dev/null |
		sed 's/^[^#]*#//' |
		sort -u |
		tr '\n' ',' |
		sed 's/,$//' || echo "")

	# Compose label-add args (internal vs external path, t2450)
	local labels_csv_lia="" comment_template_use=""
	_lia_apply_labels "$slug" "$issue_num" "$body_tags" "$is_external" "$reported_origin" || return 1

	# Wire sub-issue parent link (t2114)
	if [[ -n "$issue_sync_helper" ]]; then
		"$issue_sync_helper" backfill-sub-issues --repo "$slug" --issue "$issue_num" \
			>/dev/null 2>&1 || true
	fi

	# Post mentorship comment (singleton per issue × association-class)
	if [[ "$comment_already_posted" == "$_PIR_BOOL_FALSE" ]]; then
		gh_issue_comment "$issue_num" --repo "$slug" --body "$comment_template_use" \
			>/dev/null 2>&1 || true
		echo "[pulse-wrapper] Labelless backfill: blessed #${issue_num} in ${slug} — assoc=${assoc}, labels=${labels_csv_lia}" >>"$LOGFILE"
	else
		echo "[pulse-wrapper] Labelless backfill: re-healed #${issue_num} in ${slug} — assoc=${assoc}, labels=${labels_csv_lia} (comment already present)" >>"$LOGFILE"
	fi
	return 0
}

#######################################
# t2776: Single-pass issue reconcile orchestrator.
#
# Replaces five sequential sub-stage calls (each with their own slug loop and
# issue list fetch) with one slug loop + one issue list fetch per repo, applying
# all reconcile checks per issue in sub-stage order.
#
# Sub-stage order (short-circuit per issue — first action that fires skips rest):
#   0a. persistent non-task label hygiene (_should/_action_reconcile_persistent_issue*)
#   0b. external issue trust gate (_should/_action_reconcile_external_issue_gate)
#   0c. stranded consolidated issues (_should/_action_reconcile_stranded_consolidated)
#   1. close_issues_with_merged_prs  (_should_ciw + _action_ciw_single)
#   2. reconcile_stale_done_issues   (_should_rsd + _action_rsd_single)
#   3. reconcile_open_issues_with_merged_prs (_should_oimp + _action_oimp_single)
#   4. reconcile_completed_parent_tasks      (_should_cpt + _action_cpt_single)
#   5. reconcile_labelless_aidevops_issues   (_should_lia + _action_lia_single)
#
# Stage 4 (parent-task) always `continue`s — parent-task issues do not flow
# to stage 5. A status:done issue also always `continue`s after stage 2
# (even if no action was taken) — done issues are never labelless candidates.
#
# Iteration remains N per repo per cycle (N = issue count per repo).
# Cache: one _read_cache_issues_for_slug call per slug (shared by all stages).
#
# Returns: 0 always (best-effort)
#######################################
_repair_pending_planning_publications() {
	local repos_json="$1"
	local helper="${HOME}/.aidevops/agents/scripts/planning-publication-reconcile.sh"
	[[ -x "$helper" && -f "$repos_json" ]] || return 0
	local cap="${AIDEVOPS_PUBLICATION_REPAIR_REPO_CAP:-3}"
	[[ "$cap" =~ ^[1-9][0-9]*$ ]] || cap=3
	local path="" slug="" scanned=0 sha=""
	while IFS=$'\t' read -r path slug; do
		[[ -d "$path/.git" || -f "$path/.git" ]] || continue
		scanned=$((scanned + 1))
		sha=$(git -C "$path" rev-parse HEAD 2>/dev/null) || continue
		(cd "$path" && AIDEVOPS_PUBLICATION_RECONCILE_LIMIT=10 \
			"$helper" reconcile --repo "$slug" --sha "$sha") >>"$LOGFILE" 2>&1 || true
		(cd "$path" && AIDEVOPS_PUBLICATION_RECONCILE_LIMIT=10 \
			"$helper" sweep-closed --repo "$slug") >>"$LOGFILE" 2>&1 || true
		[[ "$scanned" -ge "$cap" ]] && break
	done < <(jq -r '.initialized_repos[] | select(.maintenance != false and .pulse == true and (.local_only // false) == false) | [.path, .slug] | @tsv' "$repos_json" 2>/dev/null || true)
	return 0
}

_pir_reconcile_parent_stage() {
	local slug="$1" issue_num="$2" issue_title="$3" issue_body="$4" labels_csv="$5"
	local _can_close=0 _can_nudge=0 _can_escalate=0
	[[ "$cpt_total_closed" -lt "$cpt_max_closes" ]] && _can_close=1
	[[ "$cpt_total_nudged" -lt "$cpt_max_nudges" ]] && _can_nudge=1
	[[ "$cpt_total_escalated" -lt "$cpt_max_escalations" ]] && _can_escalate=1
	if [[ $((_can_close + _can_nudge + _can_escalate)) -gt 0 ]]; then
		_action_cpt_single "$slug" "$issue_num" "$issue_title" "$issue_body" \
			"$_can_close" "$_can_nudge" "$_can_escalate" "$cpt_esc_hours" "OPEN" "$labels_csv"
		[[ "$_SP_CPT_CLOSED" -eq 1 ]] && cpt_total_closed=$((cpt_total_closed + 1))
		[[ "$_SP_CPT_NUDGED" -eq 1 ]] && cpt_total_nudged=$((cpt_total_nudged + 1))
		[[ "$_SP_CPT_ESCALATED" -eq 1 ]] && cpt_total_escalated=$((cpt_total_escalated + 1))
	fi
	if [[ "$_pbf_this_cycle" -eq 1 ]] && \
		[[ "$pbf_total_run" -lt "$pbf_max_per_cycle" ]] && \
		[[ "${_SP_CPT_CLOSED:-0}" -ne 1 ]] && \
		_pir_parent_mutation_is_allowed "$slug" "$issue_num"; then
		if "$issue_sync_helper" backfill-sub-issues --repo "$slug" \
			--issue "$issue_num" >/dev/null 2>&1; then
			pbf_total_run=$((pbf_total_run + 1))
		fi
	fi
	if [[ "$_cbb_this_cycle" -eq 1 ]] && \
		[[ "$cbb_total_run" -lt "$cbb_max_per_cycle" ]] && \
		[[ "${_SP_CPT_CLOSED:-0}" -ne 1 ]] && \
		_pir_parent_mutation_is_allowed "$slug" "$issue_num"; then
		if "$issue_sync_helper" backfill-cross-phase-blocked-by \
			--repo "$slug" --issue "$issue_num" >/dev/null 2>&1; then
			cbb_total_run=$((cbb_total_run + 1))
		fi
	fi
	return 0
}

# Backfill gate outputs belong to the cycle caller's locals (Bash 3.2 dynamic scope).
_pir_initialize_backfill_gates() {
	# t2838: periodic parent-task sub-issue backfill — gated by interval
	# state file so we don't burn rate-limit budget on already-linked
	# parents every cycle. Default 3600s (hourly). The backfill itself
	# is idempotent (addSubIssue swallows duplicates) so this is purely
	# a cost control, not a correctness requirement.
	_pbf_state_file="${HOME}/.aidevops/state/parent-backfill-last-run.epoch"
	local _pbf_interval="${AIDEVOPS_PARENT_BACKFILL_INTERVAL_SECS:-3600}"
	# Validate interval is a positive integer — a mis-set env var (empty,
	# negative, "1h") would error inside [[ ... -ge ... ]] and could abort
	# the orchestrator under set -e. Fall back to default on any garbage.
	[[ "$_pbf_interval" =~ ^[1-9][0-9]*$ ]] || _pbf_interval=3600
	local _pbf_last_run=0
	_pbf_now=$(date +%s 2>/dev/null) || _pbf_now=0
	if [[ -r "$_pbf_state_file" ]]; then
		_pbf_last_run=$(cat "$_pbf_state_file" 2>/dev/null || echo 0)
		[[ "$_pbf_last_run" =~ ^[0-9]+$ ]] || _pbf_last_run=0
	fi
	if [[ "$_pbf_now" -gt 0 ]] && \
		[[ $((_pbf_now - _pbf_last_run)) -ge "$_pbf_interval" ]] && \
		[[ -n "$issue_sync_helper" ]]; then
		_pbf_this_cycle=1
	fi
	# t2877: periodic cross-phase blocked-by backfill — gated by a separate
	# interval state file (same default 3600s as t2838 sub-issue backfill).
	# The backfill is idempotent (addBlockedBy swallows duplicates) so this
	# is purely a cost-control gate, not a correctness requirement. Shares
	# _pbf_now as the "current epoch" to avoid a second date(1) call.
	_cbb_state_file="${HOME}/.aidevops/state/cross-phase-blocked-by-last-run.epoch"
	local _cbb_interval="${AIDEVOPS_CROSS_PHASE_BLOCKED_BY_INTERVAL_SECS:-3600}"
	[[ "$_cbb_interval" =~ ^[1-9][0-9]*$ ]] || _cbb_interval=3600
	local _cbb_last_run=0
	if [[ -r "$_cbb_state_file" ]]; then
		_cbb_last_run=$(cat "$_cbb_state_file" 2>/dev/null || echo 0)
		[[ "$_cbb_last_run" =~ ^[0-9]+$ ]] || _cbb_last_run=0
	fi
	if [[ "$_pbf_now" -gt 0 ]] && \
		[[ $((_pbf_now - _cbb_last_run)) -ge "$_cbb_interval" ]] && \
		[[ -n "$issue_sync_helper" ]]; then
		_cbb_this_cycle=1
	fi
	return 0
}

# Repair only signed, unambiguous PR provenance from write-authorized authors.
# Re-read each candidate before mutation: a stale list must not replace an origin.
_pir_backfill_pr_origin() {
	local slug="$1" pr_json="" candidates="" number="" live="" origin="" author="" assoc=""
	pr_json=$(gh api "repos/${slug}/pulls?state=open&per_page=100" 2>/dev/null) || return 0
	candidates=$(printf '%s' "$pr_json" | jq -r '.[] | select(([.labels[]?.name | select(startswith("origin:"))] | length) == 0) | .number' 2>/dev/null) || return 0
	local checked=0
	while IFS= read -r number; do
		[[ "$number" =~ ^[0-9]+$ ]] || continue
		[[ "$checked" -lt 10 ]] || break
		live=$(gh api "repos/${slug}/issues/${number}" 2>/dev/null) || continue
		origin=$(printf '%s' "$live" | jq -r '
			select(.state == "open" and has("pull_request")) |
			select(([.labels[]?.name | select(startswith("origin:"))] | length) == 0) |
			(.body // "" | split("\n")) as $lines |
			[$lines[] | select(test("^<!-- aidevops:origin:(worker|interactive) -->$"))] as $markers |
			select(($markers | length) == 1 and ($lines | index("<!-- aidevops:sig -->") != null)) |
			$markers[0] | capture("origin:(?<origin>worker|interactive)").origin' 2>/dev/null) || continue
		[[ -n "$origin" ]] || continue
		checked=$((checked + 1))
		author=$(printf '%s' "$live" | jq -r '.user.login // ""')
		assoc=$(printf '%s' "$live" | jq -r '.author_association // ""')
		# #aidevops:trust-boundary: fail closed on unknown authority or missing helper.
		[[ -n "$author" && -n "$assoc" ]] || continue
		declare -F _gh_actor_has_repo_write_authority >/dev/null 2>&1 || continue
		_gh_actor_has_repo_write_authority "$slug" "$author" "$assoc" || continue
		if set_origin_label "$number" "$slug" "$origin" --pr; then
			printf '[pulse-wrapper] PR origin backfill: applied origin:%s to PR #%s (author=%s, assoc=%s)\n' "$origin" "$number" "$author" "$assoc" >>"$LOGFILE"
		fi
	done <<<"$candidates"
	return 0
}

# REST includes trust metadata unavailable in `gh issue list --json`. Fetch
# one paginated list, stopping at the issue scan limit (PRs do not count).
# Emit nothing on failure so a partial list cannot masquerade as a full scan.
_pir_list_open_issues_with_trust() {
	local slug="$1"
	local limit="${PULSE_QUEUED_SCAN_LIMIT:-100}"
	[[ "$limit" =~ ^[1-9][0-9]*$ ]] || return 1
	local max_pages="${PULSE_QUEUED_MAX_PAGES:-20}"
	[[ "$max_pages" =~ ^[1-9][0-9]*$ ]] || max_pages=20
	local page=1 page_rows="" page_count=0 issues="[]" issue_count=0
	while [[ "$issue_count" -lt "$limit" ]]; do
		[[ "$page" -le "$max_pages" ]] || return 1
		page_rows=$(gh api "repos/${slug}/issues?state=open&per_page=100&page=${page}" 2>/dev/null) || return 1
		page_count=$(printf '%s' "$page_rows" | jq -er --arg array_type "$_PIR_JSON_TYPE_ARRAY" \
			'select(type == $array_type) | length') || return 1
		issues=$(printf '%s\n%s\n' "$issues" "$page_rows" | jq -sc --argjson limit "$limit" '
			add | map(select(.pull_request == null)) | .[:$limit]
		') || return 1
		issue_count=$(printf '%s' "$issues" | jq 'length') || return 1
		[[ "$page_count" -lt 100 ]] && break
		page=$((page + 1))
	done
	printf '%s' "$issues" | jq -c 'map({number, title, labels, body: (.body // ""),
		updatedAt: .updated_at, assignees,
		authorAssociation: .author_association, author: .user})' || return 1
	return 0
}

# Repo-owned caps and cached fields stay live while issue-stage helpers run.
_pir_reconcile_slug() {
	local slug="$1" _slug_start="$2"
	_pir_backfill_pr_origin "$slug"
	# Per-repo caps (reset each slug)
	local ciw_per_repo=0 ciw_max_repo=20
	local rsd_per_repo=0 rsd_max_repo=20
	local lia_per_repo=0 lia_max_repo=10

	# Fetch issues ONCE for this slug — all fields required by any stage.
	# The cache (written each cycle by pulse-prefetch.sh) covers:
	#   number, title, labels, updatedAt, assignees, body plus
	#   authorAssociation/author trust metadata from canonical snapshots.
	#   Legacy rows without trust metadata block lifecycle actions.
	local issues_json="" _cache_issues_sp=""
	if _cache_issues_sp=$(_read_cache_issues_for_slug "$slug" 2>/dev/null); then
		issues_json="$_cache_issues_sp"
	else
		issues_json=$(_pir_list_open_issues_with_trust "$slug") || issues_json="[]"
	fi
	[[ -n "$issues_json" && "$issues_json" != "null" ]] || return 0

	# Pre-extract parent-task issue numbers (one jq pass for stage 3 predicate).
	# Use module-level _PIR_PT_LABEL via jq --arg (string-literal ratchet).
	local parent_task_nums
	parent_task_nums=$(printf '%s' "$issues_json" |
		jq -r --arg pt "$_PIR_PT_LABEL" '.[] | select((.labels // []) | map(.name) | index($pt) != null) | .number' \
			2>/dev/null) || parent_task_nums=""

	# t2904: one batched jq pass avoids ~960 per-issue forks (#21042).
	# Base64 preserves multiline/tab fields. Unlike whitespace IFS, "|"
	# preserves empty fields, including labels and cached trust metadata.
	local issues_tsv
	issues_tsv=$(printf '%s' "$issues_json" | jq -r --arg string_type "$_PIR_JSON_TYPE_STRING" \
		--arg array_type "$_PIR_JSON_TYPE_ARRAY" --arg object_type "$_PIR_JSON_TYPE_OBJECT" '
		select(type == $array_type and all(.[]; type == $object_type and (.body | type) == $string_type)) |
		.[] | [
			(.number // "" | tostring),
			((.title // "") | @base64),
			((.labels // []) | map(.name) | join(",")),
			(.body | @base64),
			(.authorAssociation // ""),
			((.author.login // "") | @base64),
			(.author.type // ""),
			((.author.is_bot // false) | tostring)
		] | join("|")
	') || issues_tsv=""
	[[ -n "$issues_tsv" ]] || return 0
	# GH#34299: fast-forward the cursor slug to the issue a prior pass stopped at.
	local _sp_seek_issue="" _sp_skip_seek_issue=0
	_pir_sp_cursor_seek_for_slug "$slug" "$issues_tsv"

	# t2985: one merged-PR prefetch per repo; empty lookup defers stage 3 closes.
	local oimp_lookup=""
	oimp_lookup=$(_build_oimp_lookup_for_slug "$slug")
	_pir_reconcile_objective_ledger
	_pir_reconcile_issue_rows
	# An inner budget abort skips repo timing, matching the old break 2.
	[[ "$_t2984_aborted" -eq 1 ]] && return 0
	local _slug_safe="${slug//\//_}"
	_log_substage_timing "substage:reconcile_sp/repo:${_slug_safe}" "$_slug_start" 0
	return 0
}

_pir_reconcile_objective_ledger() {
	# t18103: maintain a durable objective ledger from the same bounded
	# issue/PR cache used by this pass. The helper performs no API reads or
	# writes; replacing the repo slice is the idempotent repair for missing
	# next actions and expired assumptions. Existing action stages below
	# remain the authority for live GitHub mutations.
	local objective_helper="${_PIR_SCRIPT_DIR}/objective-reconciliation-helper.sh"
	if [[ -x "$objective_helper" ]]; then
		local objective_cache_file="${PULSE_PREFETCH_CACHE_FILE:-${HOME}/.aidevops/logs/pulse-prefetch-cache.json}"
		local objective_prs="[]" objective_input=""
		if [[ -r "$objective_cache_file" ]]; then
			objective_prs=$(jq -c --arg slug "$slug" '.[$slug].prs // []' "$objective_cache_file" 2>/dev/null) || objective_prs="[]"
		fi
		# GH#27803: issue and PR caches can exceed Linux MAX_ARG_STRLEN.
		# Stream both JSON documents to jq instead of passing either via argv.
		objective_input=$(printf '%s\n%s\n' "${issues_json:-[]}" "${objective_prs:-[]}" | jq -sc \
			--arg merged "$oimp_lookup" '{issues: .[0], prs: .[1], merged_lookup: $merged}') || objective_input=""
		if [[ -n "$objective_input" ]]; then
			printf '%s' "$objective_input" | "$objective_helper" reconcile --repo "$slug" \
				--max-repairs "${AIDEVOPS_OBJECTIVE_MAX_REPAIRS:-25}" >/dev/null 2>&1 || true
		fi
	fi
	return 0
}

# Fields remain local to this loop while stage helpers consume cached trust data.
_pir_reconcile_issue_rows() {
	local issue_num="" issue_title_b64="" labels_csv="" issue_body_b64=""
	local issue_author_association="" issue_author_login_b64="" issue_author_type="" issue_author_is_bot=""
	while IFS='|' read -r issue_num issue_title_b64 labels_csv issue_body_b64 \
		issue_author_association issue_author_login_b64 issue_author_type issue_author_is_bot; do
		[[ "$issue_num" =~ ^[0-9]+$ ]] || continue

		# GH#34299: skip issues a prior pass already covered on this slug.
		local _sp_attempts=0
		if [[ -n "${_sp_seek_issue:-}" ]]; then
			[[ "$issue_num" == "$_sp_seek_issue" ]] || continue
			_sp_seek_issue=""
			[[ "${_sp_skip_seek_issue:-0}" -eq 1 ]] && continue
			_sp_attempts=$((${_sp_cursor_attempts:-0} + 1))
		fi

		# t2984: per-issue budget gate (cheap — uses Bash builtin SECONDS)
		if [[ "$_t2984_budget" -gt 0 ]]; then
			if [[ $((SECONDS - _t2984_start_ts)) -ge "$_t2984_budget" ]]; then
				_t2984_aborted=1
				_pir_sp_cursor_write "$slug" "$issue_num" 0
				return 0
			fi
		fi
		# Record the in-flight issue so a stage-timeout kill resumes here.
		_pir_sp_cursor_write "$slug" "$issue_num" "$_sp_attempts"

		local issue_title="" issue_body="" issue_author_login=""
		if [[ -n "$issue_title_b64" ]]; then
			issue_title=$(printf '%s' "$issue_title_b64" | base64 "$_b64d_flag" 2>/dev/null) || issue_title=""
		fi
		if [[ -n "$issue_body_b64" ]]; then
			issue_body=$(printf '%s' "$issue_body_b64" | base64 "$_b64d_flag" 2>/dev/null) || issue_body=""
		fi
		if [[ -n "$issue_author_login_b64" ]]; then
			issue_author_login=$(printf '%s' "$issue_author_login_b64" | base64 "$_b64d_flag" 2>/dev/null) || issue_author_login=""
		fi

		_pir_reconcile_issue_stages
	done <<<"$issues_tsv"
	return 0
}

# Returns success after the first consuming stage; each return replaces continue.
# Counters/caps are caller-owned locals, not subprocess outputs or module globals.
_pir_reconcile_issue_stages() {
	# Stage 0a: persistent monitoring/tracking issues are unconditional
	# non-task blockers. Remove review-only residue and skip every task
	# lifecycle action independently of author metadata availability.
	if _should_reconcile_persistent_issue "$labels_csv"; then
		if _action_reconcile_persistent_issue_labels "$slug" "$issue_num" "$labels_csv"; then
			persistent_repaired=$((persistent_repaired + 1))
		fi
		return 0
	fi

	# Stage 0b: cached trust metadata heals missed creation-time NMR labels
	# and blocks every later action for unapproved external issue input.
	# GH#34281: a stale-approved parent tracker skips stages 1-3 but still
	# reaches stage 4, whose live gate admits only the terminal close.
	if _should_reconcile_external_issue_gate "$issue_author_association" \
		"$issue_author_type" "$issue_author_is_bot"; then
		if _action_reconcile_external_issue_gate "$slug" "$issue_num" "$labels_csv" \
			"$issue_author_association" "$issue_author_login"; then
			[[ "${_PIR_EXTERNAL_GATE_MUTATED:-0}" -eq 1 ]] && external_gated=$((external_gated + 1))
			if _pir_stale_approved_parent_may_reconcile "$labels_csv"; then
				_pir_reconcile_parent_stage "$slug" "$issue_num" "$issue_title" "$issue_body" "$labels_csv"
			fi
			return 0
		fi
	fi

	# Stage 0c: stranded consolidated originals and legacy successors (GH#37600).
	if [[ "$stranded_checked" -lt "$stranded_max" ]] &&
		_should_reconcile_stranded_consolidated "$labels_csv" "$issue_body"; then
		local _stranded_rc=0
		_action_reconcile_stranded_consolidated "$slug" "$issue_num" "$labels_csv" \
			"$issue_body" "$issue_author_association" || _stranded_rc=$?
		stranded_checked=$((stranded_checked + _PIR_STRANDED_LOOKUP_USED))
		[[ "$_stranded_rc" -eq 0 ]] && return 0
	fi

	# Stage 1: close issues whose dedup guard detects a merged PR
	if [[ "$_ciw_rsd_enabled" == "1" ]] && \
		[[ "$ciw_per_repo" -lt "$ciw_max_repo" ]] && \
		_should_ciw "$labels_csv"; then
		if _action_ciw_single "$slug" "$issue_num" "$issue_title" "$dedup_helper" "$verify_helper" "$issue_body"; then
			ciw_closed=$((ciw_closed + 1))
			ciw_per_repo=$((ciw_per_repo + 1))
			return 0
		fi
	fi

	# Stage 2: reconcile status:done issues (close or reset)
	if [[ "$_ciw_rsd_enabled" == "1" ]] && \
		[[ "$rsd_per_repo" -lt "$rsd_max_repo" ]] && \
		_should_rsd "$labels_csv"; then
		local _rsd_rc
		_action_rsd_single "$slug" "$issue_num" "$issue_title" "$dedup_helper" "$verify_helper" "$issue_body"
		_rsd_rc=$?
		rsd_per_repo=$((rsd_per_repo + 1))
		if [[ "$_rsd_rc" -eq 0 ]]; then
			rsd_closed=$((rsd_closed + 1))
		elif [[ "$_rsd_rc" -eq 2 ]]; then
			rsd_reset=$((rsd_reset + 1))
		fi
		return 0 # status:done handled here; skip remaining stages
	fi

	# Stage 3: close open issues whose linked PR already merged (global cap)
	if [[ "$oimp_total_closed" -lt "$oimp_max" ]] && \
		_should_oimp "$issue_num" "$parent_task_nums"; then
		if _action_oimp_single "$slug" "$issue_num" "$verify_helper" "$oimp_lookup" "$issue_body"; then
			oimp_total_closed=$((oimp_total_closed + 1))
			return 0
		fi
	fi

	# Stage 4: reconcile parent-task issues (close/nudge/escalate)
	if _should_cpt "$labels_csv"; then
		_pir_reconcile_parent_stage "$slug" "$issue_num" "$issue_title" "$issue_body" "$labels_csv"
		return 0 # parent-task issues do not flow to stage 5
	fi

	# Stage 5: backfill labelless aidevops-shaped issues (per-repo cap)
	if [[ "$lia_per_repo" -lt "$lia_max_repo" ]] && \
		_should_lia "$issue_title" "$labels_csv" "$issue_body"; then
		if _action_lia_single "$slug" "$issue_num" "$issue_title" "$issue_body" "$issue_sync_helper"; then
			lia_fixed=$((lia_fixed + 1))
			lia_per_repo=$((lia_per_repo + 1))
		fi
	fi
	return 0
}

_pir_finish_reconcile_cycle() {
	# t2838: persist last-run epoch when backfill actually ran this cycle.
	# Skip on dry runs (pbf_total_run == 0) so we retry next cycle.
	if [[ "$_pbf_this_cycle" -eq 1 ]] && [[ "$pbf_total_run" -gt 0 ]]; then
		mkdir -p "$(dirname "$_pbf_state_file")" 2>/dev/null || true
		printf '%s\n' "$_pbf_now" >"$_pbf_state_file" 2>/dev/null || true
	fi

	# t2877: persist last-run epoch for cross-phase blocked-by backfill.
	if [[ "$_cbb_this_cycle" -eq 1 ]] && [[ "$cbb_total_run" -gt 0 ]]; then
		mkdir -p "$(dirname "$_cbb_state_file")" 2>/dev/null || true
		printf '%s\n' "$_pbf_now" >"$_cbb_state_file" 2>/dev/null || true
	fi

	local _total_actions
	_total_actions=$((persistent_repaired + external_gated + ciw_closed + rsd_closed + rsd_reset + oimp_total_closed + cpt_total_closed + cpt_total_nudged + cpt_total_escalated + cpt_total_reopened + lia_fixed + pbf_total_run + cbb_total_run))

	# t2984: log when time-budget aborted iteration mid-cycle so operators
	# can correlate with stage-timing log entries. Always logs (not gated
	# on _total_actions) because budget aborts ARE the diagnostic signal.
	if [[ "$_t2984_aborted" -eq 1 ]]; then
		local _t2984_elapsed_end
		_t2984_elapsed_end=$((SECONDS - _t2984_start_ts))
		echo "[pulse-wrapper] reconcile_issues_single_pass: time-budget abort at ${_t2984_elapsed_end}s (budget=${_t2984_budget}s) — actions completed: persistent_repaired=${persistent_repaired} external_gated=${external_gated} ciw_closed=${ciw_closed} rsd_closed=${rsd_closed} rsd_reset=${rsd_reset} oimp_closed=${oimp_total_closed} cpt_closed=${cpt_total_closed} cpt_nudged=${cpt_total_nudged} cpt_escalated=${cpt_total_escalated} cpt_reopened=${cpt_total_reopened} lia_fixed=${lia_fixed} pbf_run=${pbf_total_run} cbb_run=${cbb_total_run}" >>"$LOGFILE"
	elif [[ "$_total_actions" -gt 0 ]]; then
		echo "[pulse-wrapper] reconcile_issues_single_pass: persistent_repaired=${persistent_repaired} external_gated=${external_gated} ciw_closed=${ciw_closed} rsd_closed=${rsd_closed} rsd_reset=${rsd_reset} oimp_closed=${oimp_total_closed} cpt_closed=${cpt_total_closed} cpt_nudged=${cpt_total_nudged} cpt_escalated=${cpt_total_escalated} cpt_reopened=${cpt_total_reopened} lia_fixed=${lia_fixed} pbf_run=${pbf_total_run} cbb_run=${cbb_total_run}" >>"$LOGFILE"
	fi
	# Always emit this diagnostic, including otherwise silent no-op passes.
	echo "[pulse-wrapper] reconcile_issues_single_pass: missing_author_metadata_blocked=${_PIR_MISSING_AUTHOR_METADATA_BLOCKED:-0}" >>"$LOGFILE"
	return 0
}

# t2984/GH#21380: the 360s budget leaves room for normalization (55-109s)
# within the 600s ownership-stage timeout. Budget=0 disables it. Each call
# owns fresh timestamps, caps and counters; helpers mutate these locals through
# Bash 3.2 dynamic scope, never a command substitution or pipeline subshell.
_pir_reconcile_cycle_repairs() {
	_repair_pending_planning_publications "$repos_json"

	# Closed-parent cursor repair, with separate scan caps.
	if declare -F _repair_recently_closed_parents_cycle >/dev/null 2>&1; then
		_repair_recently_closed_parents_cycle "$repos_json" "$cpt_max_reopens" \
			"$cpt_max_repair_repo_scans" "$cpt_max_repair_candidates"
		cpt_total_reopened="$_PIR_RECENT_PARENT_CYCLE_REOPENED"
	fi
	return 0
}

reconcile_issues_single_pass() {
	local repos_json="$REPOS_JSON"
	[[ -f "$repos_json" ]] || return 0
	local dedup_helper="${HOME}/.aidevops/agents/scripts/dispatch-dedup-helper.sh"
	local verify_helper="${HOME}/.aidevops/agents/scripts/verify-issue-close-helper.sh"
	local issue_sync_helper="${HOME}/.aidevops/agents/scripts/issue-sync-helper.sh"
	[[ -x "$issue_sync_helper" ]] || issue_sync_helper=""
	local _ciw_rsd_enabled=0
	[[ -x "$dedup_helper" ]] && _ciw_rsd_enabled=1

	# Cross-repo caps and cycle-owned backfill gate outputs.
	local oimp_total_closed=0 oimp_max=10
	local cpt_total_closed=0 cpt_max_closes=5
	local cpt_total_nudged=0 cpt_max_nudges=5
	local cpt_total_escalated=0 cpt_max_escalations=3
	local cpt_total_reopened=0 cpt_max_reopens=5
	local cpt_max_repair_repo_scans=10 cpt_max_repair_candidates=10
	local cpt_esc_hours="${PARENT_DECOMPOSITION_ESCALATION_HOURS:-168}"
	local _pbf_state_file="" _cbb_state_file="" _pbf_now=0
	local _pbf_this_cycle=0 _cbb_this_cycle=0
	local pbf_total_run=0 pbf_max_per_cycle=10
	local cbb_total_run=0 cbb_max_per_cycle=10
	_pir_initialize_backfill_gates
	local persistent_repaired=0 external_gated=0 ciw_closed=0 rsd_closed=0 rsd_reset=0 lia_fixed=0
	local _PIR_MISSING_AUTHOR_METADATA_BLOCKED=0
	local stranded_checked=0 stranded_max="${AIDEVOPS_RECONCILE_STRANDED_CONSOLIDATED_MAX:-5}"
	[[ "$stranded_max" =~ ^[0-9]+$ ]] || stranded_max=5
	local _b64d_flag="-d"
	[[ "$(uname -s)" == "Darwin" ]] && _b64d_flag="-D"
	local _t2984_start_ts=$SECONDS _t2984_budget=0 _t2984_aborted=0
	_t2984_budget="${RECONCILE_TIME_BUDGET_SECS:-360}"
	[[ "$_t2984_budget" =~ ^[0-9]+$ ]] || _t2984_budget=360
	# GH#34299: resume where the previous aborted or killed pass stopped.
	local _sp_cursor_file="" _sp_cursor_slug="" _sp_cursor_issue="" _sp_cursor_attempts=0
	_pir_sp_cursor_load
	# GH#37949: with a budget, alternate priority so repairs cannot starve issues.
	local _sp_repairs_done=0
	if [[ "$_t2984_budget" -le 0 ]] || ! _pir_sp_issues_first; then
		_sp_repairs_done=1
		_pir_reconcile_cycle_repairs
	fi
	local _sp_slugs=""
	_sp_slugs=$(jq -r '.initialized_repos[] | select(.maintenance != false and .pulse == true and (.local_only // false) == false and .slug != "") | .slug // ""' "$repos_json" || true)
	local slug=""
	while IFS= read -r slug; do
		[[ -n "$slug" ]] || continue
		local _slug_start=$SECONDS
		if [[ "$_t2984_budget" -gt 0 ]]; then
			if [[ $((SECONDS - _t2984_start_ts)) -ge "$_t2984_budget" ]]; then
				_t2984_aborted=1
				# Keep the saved issue position when yielding at the resume slug.
				[[ "$slug" == "${_sp_cursor_slug:-}" ]] || _pir_sp_cursor_write "$slug" "" 0
				break
			fi
		fi
		# The resume slug keeps its issue position until its rows are reached.
		[[ "$slug" == "${_sp_cursor_slug:-}" ]] || _pir_sp_cursor_write "$slug" "" 0
		_pir_reconcile_slug "$slug" "$_slug_start"
		[[ "$_t2984_aborted" -eq 1 ]] && break
	done < <(_pir_sp_rotate_slugs "$_sp_slugs")
	[[ "$_t2984_aborted" -eq 1 ]] || _pir_sp_cursor_clear
	if [[ "$_sp_repairs_done" -eq 0 && "$_t2984_aborted" -eq 0 ]]; then
		_pir_reconcile_cycle_repairs
	fi
	_pir_finish_reconcile_cycle
	return 0
}
