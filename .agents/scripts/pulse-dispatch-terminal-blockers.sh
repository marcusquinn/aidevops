#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Terminal blocker detection and reporting for Pulse dispatch.
# Sourced by pulse-dispatch-core.sh after its shared dependencies.

[[ -n "${_PULSE_DISPATCH_TERMINAL_BLOCKERS_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_TERMINAL_BLOCKERS_LOADED=1

#######################################
# Check issue comments for terminal blocker patterns (GH#5141)
#
# Scans the last N comments on an issue for known patterns that indicate
# a user-action-required blocker. Workers cannot resolve these — they
# require the repo owner to take a manual action (e.g., refresh a token,
# grant a scope, configure a secret). Dispatching workers against these
# issues wastes compute on guaranteed failures.
#
# Known terminal blocker patterns:
#   - workflow scope missing (token lacks `workflow` scope)
#   - token lacks scope / missing scope
#   - ACTION REQUIRED (supervisor-posted user-action comments)
#   - refusing to allow an OAuth App to create or update workflow
#   - authentication required / permission denied (persistent auth failures)
#
# When a blocker is detected, the function:
#   1. Adds `status:blocked` label to the issue
#   2. Posts a comment directing the user to the required action
#      (idempotent — checks for existing blocker comment first)
#
# Arguments:
#   $1 - issue number
#   $2 - repo slug (owner/repo)
#   $3 - (optional) max comments to scan (default: 5)
#
# Exit codes:
#   0 - terminal blocker detected (skip dispatch)
#   1 - no blocker found (safe to dispatch)
#   2 - API error (fail open — allow dispatch to proceed)
#######################################
#######################################
# Match terminal blocker patterns in comment bodies (GH#5627)
#
# Checks concatenated comment bodies against known blocker patterns.
# Returns blocker_reason and user_action via stdout (2 lines).
#
# Arguments:
#   $1 - all_bodies (concatenated comment text)
# Output: 2 lines to stdout (blocker_reason, user_action) — empty if no match
# Exit codes:
#   0 - blocker pattern matched
#   1 - no match
#######################################
_match_terminal_blocker_pattern() {
	local all_bodies="$1"
	local blocker_reason=""
	local user_action=""

	# Pattern 1: GitHub CLI too old for gh api --paginate --slurp
	if echo "$all_bodies" | grep -iE 'unknown flag: --slurp' >/dev/null; then
		local gh_slurp_message=""
		if declare -F aidevops_gh_slurp_status_message >/dev/null 2>&1; then
			gh_slurp_message=$(aidevops_gh_slurp_status_message)
		else
			gh_slurp_message="GitHub CLI (gh) is too old for gh api --paginate --slurp; upgrade gh to >= 2.51.0."
		fi
		blocker_reason="GitHub CLI prerequisite failed — ${gh_slurp_message}"
		user_action="Upgrade GitHub CLI to a version that supports \`gh api --paginate --slurp\` (minimum gh ${AIDEVOPS_GH_MIN_SLURP_VERSION:-2.51.0}), then remove the \`status:blocked\` label."
	# Pattern 2: workflow scope missing
	elif echo "$all_bodies" | grep -iE 'workflow scope|refusing to allow an OAuth App to create or update workflow|token lacks.*workflow' >/dev/null; then
		blocker_reason="GitHub token lacks \`workflow\` scope — workers cannot push workflow file changes"
		user_action="Run \`gh auth refresh -s workflow\` to add the workflow scope to your token, then remove the \`status:blocked\` label."
	# Pattern 3: generic token/auth scope issues
	elif echo "$all_bodies" | grep -iE 'token lacks.*scope|missing.*scope.*token|token.*missing.*scope' >/dev/null; then
		blocker_reason="GitHub token is missing a required scope — workers cannot complete this task"
		user_action="Check the error details in the comments above, run \`gh auth refresh -s <missing-scope>\` to add the required scope, then remove the \`status:blocked\` label."
	# Pattern 4: ACTION REQUIRED (supervisor-posted)
	# GH#39452: only a line-anchored heading counts ("ACTION REQUIRED:",
	# "**ACTION REQUIRED:**", "## ACTION REQUIRED:"), never the phrase quoted in prose/backticks.
	elif echo "$all_bodies" | grep -E '^[[:space:]]*(#{1,6}[[:space:]]+)?(\*\*)?ACTION REQUIRED(:\*\*|\*\*:|:)' >/dev/null; then
		blocker_reason="A previous supervisor comment flagged this issue as requiring user action"
		user_action="Read the supervisor action request above, complete the requested action, then remove the \`status:blocked\` label."
	# Pattern 5: persistent authentication/permission failures
	elif echo "$all_bodies" | grep -iE 'authentication required.*workflow|permission denied.*workflow|push declined.*workflow' >/dev/null; then
		blocker_reason="Persistent authentication or permission failure for workflow files"
		user_action="Check your GitHub token scopes with \`gh auth status\`, refresh if needed with \`gh auth refresh -s workflow\`, then remove the \`status:blocked\` label."
	fi

	if [[ -z "$blocker_reason" ]]; then
		return 1
	fi

	echo "$blocker_reason"
	echo "$user_action"
	return 0
}

#######################################
# Apply terminal blocker labels and comment to an issue (GH#5627)
#
# Idempotent — checks for existing label and comment before acting.
#
# Arguments:
#   $1 - issue_number
#   $2 - repo_slug
#   $3 - blocker_reason
#   $4 - user_action
#   $5 - all_bodies (for existing comment check)
#######################################
_apply_terminal_blocker() {
	local issue_number="$1"
	local repo_slug="$2"
	local blocker_reason="$3"
	local user_action="$4"
	local all_bodies="$5"

	# Check if already labelled
	local existing_labels
	existing_labels=$(gh_issue_view "$issue_number" --repo "$repo_slug" \
		--json labels --jq '[.labels[].name] | join(",")' 2>/dev/null) || existing_labels=""

	local already_blocked=0
	if [[ ",${existing_labels}," == *",status:blocked,"* ]]; then
		already_blocked=1
	fi

	# GH#38360: every pattern here needs a human on the runner or account.
	# Token and authentication failures need credentials; the rest (gh
	# upgrade, ACTION REQUIRED) need one maintainer action named in the comment.
	local companion="${BLOCKED_NEEDS_MAINTAINER_INPUT:-needs-maintainer-input}"
	case "$blocker_reason" in
	*[Tt]oken* | *[Aa]uthentication*) companion="${BLOCKED_NEEDS_CREDENTIALS:-needs-credentials}" ;;
	esac

	# Add label if not already present (t2033: use set_issue_status to atomically
	# clear all sibling status:* labels, not just available/queued)
	if [[ "$already_blocked" -eq 0 ]]; then
		set_issue_status "$issue_number" "$repo_slug" "blocked" --add-label "$companion" || true
	elif [[ ",${existing_labels}," != *",${companion},"* ]]; then
		# Already blocked but the classified companion is missing: add it only.
		declare -F ensure_blocked_companion_label >/dev/null 2>&1 &&
			ensure_blocked_companion_label "$repo_slug" "$companion"
		gh issue edit "$issue_number" --repo "$repo_slug" --add-label "$companion" >/dev/null 2>&1 || true
	fi

	# Post comment if not already posted (idempotent — safe against concurrent pulses)
	local blocker_body="**Terminal blocker detected** (GH#5141) — skipping dispatch.

**Reason:** ${blocker_reason}

**Action required:** ${user_action}

---
*This issue will not be dispatched to workers until the blocker is resolved. Once you have completed the required action, remove the \`status:blocked\` and \`${companion}\` labels to re-enable dispatch.*"

	_gh_idempotent_comment "$issue_number" "$repo_slug" \
		"Terminal blocker detected" "$blocker_body"

	return 0
}

check_terminal_blockers() {
	local issue_number="$1"
	local repo_slug="$2"
	local max_comments="${3:-5}"
	[[ "$max_comments" =~ $_PULSE_DISPATCH_UNSIGNED_INTEGER_PATTERN ]] || max_comments=5

	if [[ -z "$issue_number" || -z "$repo_slug" ]]; then
		echo "[pulse-wrapper] check_terminal_blockers: missing arguments" >>"$LOGFILE"
		return 2
	fi

	if [[ ! "$issue_number" =~ $_PULSE_DISPATCH_UNSIGNED_INTEGER_PATTERN ]]; then
		return 2
	fi

	# Fetch the last N comments across all pages (GH#43141).
	local raw_comments="" comments_json=""
	local _tb_comments_api="repos/${repo_slug}/issues/${issue_number}/comments"
	raw_comments=$(gh api "${_tb_comments_api}?per_page=100" --paginate --slurp 2>/dev/null)
	local api_exit=$?

	if [[ $api_exit -ne 0 ]]; then
		echo "[pulse-wrapper] check_terminal_blockers: API error (exit=$api_exit) for #${issue_number} in ${repo_slug} — failing open" >>"$LOGFILE"
		return 2
	fi

	comments_json=$(printf '%s' "$raw_comments" |
		jq -s "[ flatten[-${max_comments}:][] | select(type == \"object\") | {body: .body, created_at: .created_at, author_association: .author_association} ]" 2>/dev/null) || comments_json="[]"

	if [[ -z "$comments_json" || "$comments_json" == "[]" || "$comments_json" == "null" ]]; then
		return 1
	fi

	# GH#39452: drop the detector's own comments (they would re-match and
	# re-hold forever) and comments from untrusted authors.
	# #aidevops:trust-boundary
	local all_bodies
	all_bodies=$(echo "$comments_json" | jq -r '
		.[]
		| select((.author_association // "") | test("^(OWNER|MEMBER|COLLABORATOR)$"))
		| (.body // "")
		| select(startswith("**Terminal blocker detected** (GH#5141)") | not)' 2>/dev/null)

	if [[ -z "$all_bodies" ]]; then
		return 1
	fi

	# Match against known terminal blocker patterns
	local pattern_output
	pattern_output=$(_match_terminal_blocker_pattern "$all_bodies") || return 1

	local blocker_reason="" user_action=""
	blocker_reason=$(echo "$pattern_output" | sed -n '1p')
	user_action=$(echo "$pattern_output" | sed -n '2p')

	# Apply labels and comment
	_apply_terminal_blocker "$issue_number" "$repo_slug" "$blocker_reason" "$user_action" "$all_bodies"

	echo "[pulse-wrapper] check_terminal_blockers: blocker detected for #${issue_number} in ${repo_slug} — ${blocker_reason}" >>"$LOGFILE"
	return 0
}
