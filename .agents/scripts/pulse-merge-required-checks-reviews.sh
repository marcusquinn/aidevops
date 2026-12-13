#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-merge-required-checks-reviews.sh — Ruleset approval policy parsing.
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
