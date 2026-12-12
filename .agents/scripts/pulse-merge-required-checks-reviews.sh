#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-merge-required-checks-reviews.sh — Ruleset approval policy and current-head review validation.
# Sourced by pulse-merge-required-checks.sh; shares its constants and helpers.

[[ -n "${_PULSE_MERGE_REQUIRED_CHECKS_REVIEWS_LOADED:-}" ]] && return 0
_PULSE_MERGE_REQUIRED_CHECKS_REVIEWS_LOADED=1

#######################################
# Parse one matching ruleset detail into aggregate approval requirements.
# #aidevops:trust-boundary — ruleset approval freshness controls whether an
# admin merge may reuse approvals from an older PR head. Require typed policy
# fields instead of treating unknown API evidence as policy=false.
#
# Args: $1=ruleset detail JSON
# Stdout: tab-separated required approvals and current-head approvals
# Returns: 0=valid policy, 1=invalid policy
#######################################
_ruleset_pull_request_policy_from_detail() {
	local detail="$1"
	# shellcheck disable=SC2016  # jq variables are not shell expansions.
	printf '%s' "$detail" | aidevops_run_with_log_stderr jq -er '
		[.rules[]? | select(.type == "pull_request") | .parameters as $parameters |
			if ($parameters | type) != "object"
				or ($parameters.required_approving_review_count | type) != "number"
				or $parameters.required_approving_review_count < 0
				or ($parameters.required_approving_review_count | floor) != $parameters.required_approving_review_count
				or ($parameters.dismiss_stale_reviews_on_push | type) != "boolean"
				or ($parameters.require_last_push_approval | type) != "boolean"
			then error("invalid pull-request approval policy")
			else {
				required: $parameters.required_approving_review_count,
				current_head_required: (
					if $parameters.dismiss_stale_reviews_on_push then
						$parameters.required_approving_review_count
					elif $parameters.require_last_push_approval and $parameters.required_approving_review_count > 0 then
						1
					else 0 end
				)
			} end]
		| "\([.[].required] | max // 0)\t\([.[].current_head_required] | max // 0)"
	'
	return $?
}

_pmrc_ruleset_review_summary_valid() {
	local count=""
	[[ "$#" -eq 6 ]] || return 1
	for count in "$@"; do
		[[ "$count" =~ ^[0-9]+$ ]] || return 1
	done
	return 0
}

_pmrc_ruleset_review_summary() {
	local pr_author="$1"
	local expected_head_sha="$2"
	local required_current_head_count="$3"
	local empty_string=""
	local summary=""

	summary=$(jq -er --arg author "$pr_author" --arg empty "$empty_string" \
		--arg expected_head "$expected_head_sha" --argjson required_current_head "$required_current_head_count" \
		--arg array_type "$PMRC_JSON_ARRAY" --arg object_type "$PMRC_JSON_OBJECT" \
		--arg number_type "$PMRC_JSON_NUMBER" --arg string_type "$PMRC_JSON_STRING" '
		def review_state:
			(.state // $empty) | if type == $string_type then . else error("invalid review state") end;
		def state_changing:
			. == "APPROVED" or . == "CHANGES_REQUESTED" or . == "DISMISSED";
		def known_state:
			state_changing or . == "COMMENTED" or . == "PENDING";
		($author | ascii_downcase) as $author_login |
		if type != $array_type or any(.[]; type != $array_type) or any(.[][]?; type != $object_type) then
			error("invalid paginated reviews response")
		elif any(.[][]?;
			((review_state | known_state) | not)
			or ((review_state | state_changing) and (
				(.user | type) != $object_type
				or (.user.login | type) != $string_type
				or (.user.login | length) == 0
				or (.submitted_at | type) != $string_type
				or (.submitted_at | length) == 0
				or ((try (.submitted_at | fromdateiso8601) catch null) == null)
				or (.id | type) != $number_type
				or .id <= 0
				or (.id | floor) != .id
				or ($required_current_head > 0 and (
					(.commit_id | type) != $string_type
					or (.commit_id | length) == 0
				))
			))
		) then
			error("malformed state-changing review")
		else
			(length) as $page_count |
			[.[][]?] as $all_reviews |
			[$all_reviews[] | review_state as $state | select($state | state_changing) | {
				login: ((.user.login // $empty) | ascii_downcase),
				state: $state,
				submitted_epoch: ((.submitted_at // $empty) | fromdateiso8601),
				id: (.id // 0),
				commit_id: (.commit_id // $empty)
			} | select(.login != $empty)] as $state_changing_reviews |
			($state_changing_reviews
				| group_by(.login)
				| map(max_by([.submitted_epoch, .id]))
				| map(select(.login != $author_login))
				| map(select(.state == "APPROVED"))) as $approved_reviews |
			[
				($approved_reviews | length),
				($approved_reviews | map(select(.commit_id == $expected_head)) | length),
				$page_count,
				($all_reviews | length),
				($state_changing_reviews | length),
				($state_changing_reviews | map(select(.commit_id == $expected_head)) | length)
			]
			| @tsv
		end
	' 2>/dev/null) || return 1
	printf '%s' "$summary"
	return 0
}

