#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# PR repair and checkpoint ownership fences sourced by dispatch-claim-helper.sh.

[[ -n "${_DISPATCH_CLAIM_PR_TARGETS_LOADED:-}" ]] && return 0
_DISPATCH_CLAIM_PR_TARGETS_LOADED=1

#######################################
# GH#41681: classify whether a PR still carries the work identity the CI-repair
# router chose (_route_pr_resolve_work_issue -> _extract_pr_work_issue
# explicit). The router accepts, in order: the sole same-repository closing
# link; otherwise exactly one explicit For/Ref identity; otherwise a title
# target corroborated by a visible For/Ref reference. The fence accepts the
# same classes, using GitHub's authoritative closingIssuesReferences for
# "closes nothing" (the router reaches the non-closing classes only then).
#aidevops:trust-boundary — GH#41681: a For/Ref or corroborated-title identity
# is a repair target only, never closure authority (GH#36260). It is accepted
# only when the PR closes no issue at all and names exactly this issue; a
# closing link elsewhere, a different identity or several explicit identities
# stay refused, and the head SHA/ref and same-repository checks still apply.
# Args: $1=PR JSON (closingIssuesReferences, title, body), $2=repo slug,
#       $3=linked issue number
# Output: matched | closing_link_changed | ambiguous_link | unreadable
# Returns: 0 always
#######################################
_dch_pr_repair_identity() {
	local pr_json="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local closing_count="" pr_title="" pr_body="" explicit="" corroborated=""
	if _pr_closing_link_matches_issue "$pr_json" "$repo_slug" "$linked_issue"; then
		printf 'matched\n'
		return 0
	fi
	closing_count=$(printf '%s' "$pr_json" | jq -r \
		'.closingIssuesReferences | if type == "array" then length else "invalid" end' 2>/dev/null) || closing_count="invalid"
	if [[ "$closing_count" != "0" ]]; then
		printf 'closing_link_changed\n'
		return 0
	fi
	if ! declare -F _gh_pr_body_explicit_issues >/dev/null 2>&1; then
		local lib_dir="${BASH_SOURCE[0]%/*}"
		[[ "$lib_dir" == "${BASH_SOURCE[0]}" ]] && lib_dir="."
		# shellcheck source=./gh-closing-reference-lib.sh
		# shellcheck disable=SC1091 # Sibling library resolved at runtime
		if ! source "${lib_dir}/gh-closing-reference-lib.sh" 2>/dev/null ||
			! declare -F _gh_pr_body_explicit_issues >/dev/null 2>&1; then
			printf 'unreadable\n'
			return 0
		fi
	fi
	if ! pr_title=$(printf '%s' "$pr_json" | jq -r '.title // ""' 2>/dev/null) ||
		! pr_body=$(printf '%s' "$pr_json" | jq -r '.body // ""' 2>/dev/null) ||
		! explicit=$(_gh_pr_body_explicit_issues "$pr_body"); then
		printf 'unreadable\n'
		return 0
	fi
	if [[ "$explicit" == *$'\n'* || "$explicit" == "ambiguous" ]]; then
		printf 'ambiguous_link\n'
		return 0
	fi
	# The router uses the explicit identity whenever one exists, so the title
	# is consulted only without one, never to override it.
	if [[ -z "$explicit" ]]; then
		corroborated=$(_pr_title_corroborated_issue "$pr_title" "$pr_body") || corroborated=""
		explicit="$corroborated"
	fi
	if [[ -n "$explicit" && "$explicit" == "$linked_issue" ]]; then
		printf 'matched\n'
	else
		printf 'closing_link_changed\n'
	fi
	return 0
}

#######################################
# Verify that a direct PR-remediation worker still targets the exact open PR
# head selected by its dispatcher. This command is read-only and fail-closed.
#
# Args:
#   $1 = pull request number
#   $2 = repo slug (owner/repo)
#   $3 = expected head SHA
#   $4 = expected head ref
#   $5 = expected work issue (optional): the sole same-repository closing
#        issue, or the router's non-closing For/Ref or corroborated-title
#        identity (GH#41681, _dch_pr_repair_identity)
# Returns:
#   exit 0 = open PR at the exact expected head
#   exit 1 = PR closed/merged or head changed
#   exit 2 = contract or metadata unavailable/invalid
#######################################
cmd_verify_pr_repair_target() {
	local pr_number="${1:-}"
	local repo_slug="${2:-}"
	local expected_head_sha="${3:-}"
	local expected_head_ref="${4:-}"
	local linked_issue="${5:-}"
	if [[ ! "$pr_number" =~ ^[0-9]+$ || -z "$repo_slug" || -z "$expected_head_sha" || -z "$expected_head_ref" ]]; then
		printf 'PR_REPAIR_TARGET_UNKNOWN: pr=#%s repo=%s reason=incomplete_contract\n' \
			"${pr_number:-missing}" "${repo_slug:-missing}"
		return 2
	fi
	if [[ -n "$linked_issue" && ! "$linked_issue" =~ ^[1-9][0-9]*$ ]]; then
		printf 'PR_REPAIR_TARGET_UNKNOWN: pr=#%s repo=%s reason=invalid_linked_issue\n' \
			"$pr_number" "$repo_slug"
		return 2
	fi

	local pr_json=""
	local pr_fields="state,headRefName,headRefOid,isCrossRepository"
	[[ -n "$linked_issue" ]] && pr_fields="${pr_fields},closingIssuesReferences,title,body"
	if ! pr_json=$(gh pr view "$pr_number" --repo "$repo_slug" \
		--json "$pr_fields" 2>/dev/null); then
		printf 'PR_REPAIR_TARGET_UNKNOWN: pr=#%s repo=%s reason=metadata_unavailable\n' \
			"$pr_number" "$repo_slug"
		return 2
	fi
	if ! printf '%s' "$pr_json" | jq -e '
		([.state, .headRefName, .headRefOid] |
		all((type == "string") and (length > 0))) and
		(.isCrossRepository | type) == "boolean"
	' >/dev/null 2>&1; then
		printf 'PR_REPAIR_TARGET_UNKNOWN: pr=#%s repo=%s reason=invalid_metadata\n' \
			"$pr_number" "$repo_slug"
		return 2
	fi
	if [[ -n "$linked_issue" ]]; then
		local identity=""
		identity=$(_dch_pr_repair_identity "$pr_json" "$repo_slug" "$linked_issue")
		case "$identity" in
		matched) ;;
		closing_link_changed | ambiguous_link)
			printf 'PR_REPAIR_TARGET_LOST: pr=#%s repo=%s issue=#%s reason=%s\n' \
				"$pr_number" "$repo_slug" "$linked_issue" "$identity"
			return 1
			;;
		*)
			printf 'PR_REPAIR_TARGET_UNKNOWN: pr=#%s repo=%s issue=#%s reason=identity_unreadable\n' \
				"$pr_number" "$repo_slug" "$linked_issue"
			return 2
			;;
		esac
	fi
	if printf '%s' "$pr_json" | jq -e \
		--arg expected_head_sha "$expected_head_sha" \
		--arg expected_head_ref "$expected_head_ref" '
		(.state == "OPEN") and (.isCrossRepository == false) and
		(.headRefOid == $expected_head_sha) and
		(.headRefName == $expected_head_ref)
	' >/dev/null 2>&1; then
		printf 'PR_REPAIR_TARGET_VALID: pr=#%s repo=%s head_sha=%s head_ref=%s\n' \
			"$pr_number" "$repo_slug" "$expected_head_sha" "$expected_head_ref"
		return 0
	fi

	local target_summary=""
	target_summary=$(printf '%s' "$pr_json" | jq -c \
		--arg expected_head_sha "$expected_head_sha" \
		--arg expected_head_ref "$expected_head_ref" '{
			state: .state,
			is_cross_repository: .isCrossRepository,
			head_sha: .headRefOid,
			head_ref: .headRefName,
			expected_head_sha: $expected_head_sha,
			expected_head_ref: $expected_head_ref
		}' 2>/dev/null) || target_summary="unparseable"
	printf 'PR_REPAIR_TARGET_LOST: pr=#%s repo=%s target=%s\n' \
		"$pr_number" "$repo_slug" "$target_summary"
	return 1
}

#######################################
# Verify the complete live authorization envelope for a stale worker draft
# continuation. Unlike ordinary PR repair, this requires draft mode, exact
# closing linkage, worker ownership labels, and a still-runnable linked issue.
# Args: PR number, repo slug, expected head SHA, expected head ref, linked issue,
#       expected issue assignee, original checkpoint author (optional)
# Returns: 0=valid, 1=eligibility changed, 2=invalid/unavailable metadata
#######################################
cmd_verify_pr_checkpoint_target() {
	local pr_number="${1:-}"
	local repo_slug="${2:-}"
	local expected_head_sha="${3:-}"
	local expected_head_ref="${4:-}"
	local linked_issue="${5:-}"
	local expected_assignee="${6:-}"
	local checkpoint_author="${7:-$expected_assignee}"
	local pr_json=""
	local issue_json=""
	local checkpoint_comments="[]"

	if [[ ! "$pr_number" =~ ^[1-9][0-9]*$ || -z "$repo_slug" ||
		! "$expected_head_sha" =~ ^[0-9a-fA-F]{40,64}$ || -z "$expected_head_ref" ||
		! "$linked_issue" =~ ^[1-9][0-9]*$ || -z "$expected_assignee" ||
		! "$checkpoint_author" =~ ^[A-Za-z0-9._-]+(\[bot\])?$ ]]; then
		printf 'PR_CHECKPOINT_TARGET_UNKNOWN: pr=#%s repo=%s issue=#%s reason=incomplete_contract\n' \
			"${pr_number:-missing}" "${repo_slug:-missing}" "${linked_issue:-missing}"
		return 2
	fi
	pr_json=$(gh pr view "$pr_number" --repo "$repo_slug" \
		--json number,state,body,isDraft,isCrossRepository,labels,headRefName,headRefOid,author,closingIssuesReferences 2>/dev/null) || {
		printf 'PR_CHECKPOINT_TARGET_UNKNOWN: pr=#%s repo=%s issue=#%s reason=pr_metadata_unavailable\n' \
			"$pr_number" "$repo_slug" "$linked_issue"
		return 2
	}
	issue_json=$(gh api "repos/${repo_slug}/issues/${linked_issue}" 2>/dev/null) || {
		printf 'PR_CHECKPOINT_TARGET_UNKNOWN: pr=#%s repo=%s issue=#%s reason=issue_metadata_unavailable\n' \
			"$pr_number" "$repo_slug" "$linked_issue"
		return 2
	}
	if ! printf '%s\n%s\n' "$pr_json" "$issue_json" | jq -se \
		'length == 2 and all(.[]; type == "object")' >/dev/null 2>&1; then
		printf 'PR_CHECKPOINT_TARGET_UNKNOWN: pr=#%s repo=%s issue=#%s reason=invalid_metadata\n' \
			"$pr_number" "$repo_slug" "$linked_issue"
		return 2
	fi
	# Compensation alone may encounter an unchanged or partially applied transfer.
	# Validate that live metadata is within this exact transfer before checking the
	# original claim against the intended owner state. All other metadata, history,
	# head and prelaunch fences below remain intact.
	if [[ $# -eq 9 ]]; then
		local previous_owner="$8" previous_status="$9"
		[[ "${AIDEVOPS_PR_CHECKPOINT_REQUIRE_PRELAUNCH:-0}" == 1 &&
			"${AIDEVOPS_PR_CHECKPOINT_ADMISSION_MODE:-}" == revision &&
			"$previous_owner" =~ ^([A-Za-z0-9._-]+(\[bot\])?)?$ && -n "$previous_status" ]] || return 1
		issue_json=$(jq -e --arg previous "$previous_owner" --arg runner "$expected_assignee" \
			--arg status "$previous_status" '
			[.assignees[].login] as $owners |
			[.labels[].name | select(startswith("status:"))] as $statuses |
			select(($owners | length) <= 2 and ($owners | unique | length) == ($owners | length) and
				all($owners[]; . == $runner or ($previous != "" and . == $previous)) and
				($statuses == ["status:" + $status] or $statuses == ["status:in-progress"])) |
			.assignees = [{login:$runner}]
		' <<<"$issue_json") || return 1
	fi
	if [[ "${AIDEVOPS_PR_CHECKPOINT_ADMISSION_MODE:-}" == automatic ]]; then
		_dch_verify_automatic_checkpoint "$repo_slug" "$pr_json" "$issue_json" "$pr_number" \
			"$linked_issue" "$expected_head_sha" "$expected_head_ref" "$expected_assignee" "$checkpoint_author"
		return $?
	fi
	case "${AIDEVOPS_PR_CHECKPOINT_ADMISSION_MODE:-revision}" in revision | "") ;; *) return 1 ;; esac
	if [[ "${AIDEVOPS_PR_CHECKPOINT_ADMISSION_MODE:-}" == revision ]]; then
		[[ -n "${AIDEVOPS_PR_CHECKPOINT_SESSION:-}" && -n "${AIDEVOPS_DISPATCH_LEASE_TOKEN:-}" ]] || return 1
	fi
	if [[ -n "${AIDEVOPS_PR_CHECKPOINT_SESSION:-}" ]]; then
		[[ -n "${AIDEVOPS_DISPATCH_LEASE_TOKEN:-}" ]] || return 1
		checkpoint_comments=$(gh api "repos/${repo_slug}/issues/${linked_issue}/comments?per_page=100" --paginate --slurp) || return 2
		local revision_approval=""
		revision_approval=$(_pr_checkpoint_revised_target "$repo_slug" "$pr_json" "$issue_json" \
			"$checkpoint_comments" "$expected_assignee" "$AIDEVOPS_DISPATCH_LEASE_TOKEN" "$AIDEVOPS_PR_CHECKPOINT_SESSION") || return 1
		jq -e --argjson pr "$pr_number" --argjson issue "$linked_issue" --arg head "$expected_head_sha" \
			--arg ref "$expected_head_ref" --arg runner "$checkpoint_author" \
			'.pr == $pr and .issue == $issue and .head == $head and .ref == $ref and .runner == $runner' \
			<<<"$revision_approval" >/dev/null || return 1
		printf 'PR_CHECKPOINT_TARGET_VALID: revised_checkpoint pr=#%s issue=#%s\n' "$pr_number" "$linked_issue"
		return 0
	fi
	checkpoint_comments=$(gh api "repos/${repo_slug}/issues/${linked_issue}/comments?per_page=100" \
		--paginate --slurp 2>/dev/null) || {
		printf 'PR_CHECKPOINT_TARGET_UNKNOWN: pr=#%s repo=%s issue=#%s reason=checkpoint_evidence_unavailable\n' \
			"$pr_number" "$repo_slug" "$linked_issue"
		return 2
	}
	if _pr_checkpoint_pr_metadata_is_eligible "$pr_json" "$repo_slug" "$pr_number" "$linked_issue" \
		"$expected_head_sha" "$expected_head_ref" "$checkpoint_author" &&
		_pr_checkpoint_issue_metadata_is_eligible "$issue_json" "$linked_issue" \
			"$expected_assignee" "$checkpoint_comments" "$checkpoint_author"; then
		printf 'PR_CHECKPOINT_TARGET_VALID: pr=#%s repo=%s issue=#%s assignee=%s head_sha=%s head_ref=%s\n' \
			"$pr_number" "$repo_slug" "$linked_issue" "$expected_assignee" "$expected_head_sha" "$expected_head_ref"
		return 0
	fi
	printf 'PR_CHECKPOINT_TARGET_LOST: pr=#%s repo=%s issue=#%s reason=eligibility_changed\n' \
		"$pr_number" "$repo_slug" "$linked_issue"
	return 1
}
