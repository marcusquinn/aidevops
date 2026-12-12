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

#######################################
# Resolve the maximum approval count and current-head approval count from active
# rulesets matching the repository default branch. This is separate from
# required status checks: GitHub stores ruleset approval requirements under
# pull_request rules, not as CI contexts, so an empty status context list is not
# enough to allow a merge.
#
# Args: $1=repo_slug, $2=default_branch, $3=optional pre-fetched rulesets JSON
# Stdout: tab-separated maximum required approvals and current-head approvals
# Returns: 0=requirement resolved, 1=ruleset API/parse error
#######################################
_ruleset_required_review_policy_for_default_branch() {
	local repo_slug="$1"
	local default_branch="$2"
	local rulesets_json="${3:-}"
	local rulesets_rc=0

	if [[ -z "$rulesets_json" ]]; then
		rulesets_json=$(_pmrc_gh_read gh api "repos/${repo_slug}/rulesets" 2>&1) || rulesets_rc=$?
		if [[ "$rulesets_rc" -ne 0 ]]; then
			_pmrc_emit_local_deferral "$rulesets_json"
			# GH#32951: private repos on plans without rulesets cannot carry a
			# ruleset approval policy, so the plan-unsupported 403 is a
			# definitive "none", matching the required-contexts path (GH#29484).
			if _pmrc_private_plan_feature_unavailable "$rulesets_json"; then
				aidevops_log_line "[pulse-merge] _ruleset_required_review_policy_for_default_branch: rulesets unavailable for ${repo_slug} on the private plan (HTTP 403) — no ruleset approval policy (GH#32951)"
				printf '0\t0'
				return 0
			fi
			aidevops_log_line "[pulse-merge] _ruleset_required_review_policy_for_default_branch: rulesets list failed for ${repo_slug} — caller will fail closed (GH#24577)"
			return 1
		fi
	fi
	if ! _pmrc_rulesets_list_schema_valid "$rulesets_json"; then
		aidevops_log_line "[pulse-merge] _ruleset_required_review_policy_for_default_branch: rulesets list parse failed for ${repo_slug} — caller will fail closed (GH#30638)"
		return 1
	fi
	[[ "$rulesets_json" != "[]" ]] || {
		printf '0\t0'
		return 0
	}

	local active_ids=""
	# shellcheck disable=SC2016  # jq variables are not shell expansions.
	active_ids=$(printf '%s' "$rulesets_json" | aidevops_run_with_log_stderr jq -r \
		--arg active "$PMRC_RULESET_ACTIVE" --arg branch "$PMRC_RULESET_BRANCH" \
		'.[] | select(.enforcement == $active and .target == $branch) | .id') || {
		aidevops_log_line "[pulse-merge] _ruleset_required_review_policy_for_default_branch: rulesets list parse failed for ${repo_slug} — caller will fail closed (GH#24577)"
		return 1
	}
	[[ -n "$active_ids" ]] || {
		printf '0\t0'
		return 0
	}

	local max_required=0
	local max_current_head_required=0
	local id="" detail="" include_patterns="" exclude_patterns="" pattern=""
	local matches_default=0 excluded_default=0 policy="" approval_count="" current_head_required=""
	while IFS= read -r id; do
		[[ -n "$id" ]] || continue
		detail=$(_pmrc_gh_read gh api "repos/${repo_slug}/rulesets/${id}" 2>/dev/null) || {
			aidevops_log_line "[pulse-merge] _ruleset_required_review_policy_for_default_branch: ruleset detail ${id} failed for ${repo_slug} — caller will fail closed (GH#24577)"
			return 1
		}
		if ! _pmrc_branch_ruleset_detail_schema_valid "$detail" "$id"; then
			aidevops_log_line "[pulse-merge] _ruleset_required_review_policy_for_default_branch: ruleset detail ${id} parse failed for ${repo_slug} — caller will fail closed (GH#30638)"
			return 1
		fi
		include_patterns=$(printf '%s' "$detail" | aidevops_run_with_log_stderr jq -r '.conditions.ref_name.include | .[]') || return 1
		exclude_patterns=$(printf '%s' "$detail" | aidevops_run_with_log_stderr jq -r '.conditions.ref_name.exclude // [] | .[]') || return 1

		matches_default=0
		while IFS= read -r pattern; do
			[[ -n "$pattern" ]] || continue
			_ruleset_ref_matches_default_branch "$pattern" "$default_branch" || continue
			matches_default=1
			break
		done <<<"$include_patterns"
		[[ "$matches_default" -eq 1 ]] || continue

		excluded_default=0
		while IFS= read -r pattern; do
			[[ -n "$pattern" ]] || continue
			_ruleset_ref_matches_default_branch "$pattern" "$default_branch" || continue
			excluded_default=1
			break
		done <<<"$exclude_patterns"
		[[ "$excluded_default" -eq 0 ]] || continue

		policy=$(_ruleset_pull_request_policy_from_detail "$detail") || {
			aidevops_log_line "[pulse-merge] _ruleset_required_review_policy_for_default_branch: pull-request policy parse failed for ruleset ${id} in ${repo_slug} — caller will fail closed (GH#30638)"
			return 1
		}
		IFS=$'\t' read -r approval_count current_head_required <<<"$policy"
		if [[ ! "$approval_count" =~ ^[0-9]+$ || ! "$current_head_required" =~ ^[0-9]+$ ]]; then
			aidevops_log_line "[pulse-merge] _ruleset_required_review_policy_for_default_branch: invalid policy aggregate for ruleset ${id} in ${repo_slug} — caller will fail closed (GH#30638)"
			return 1
		fi
		[[ "$approval_count" -gt "$max_required" ]] && max_required="$approval_count"
		[[ "$current_head_required" -gt "$max_current_head_required" ]] && max_current_head_required="$current_head_required"
	done <<<"$active_ids"

	printf '%s\t%s' "$max_required" "$max_current_head_required"
	return 0
}

#######################################
# Resolve only the maximum approval count for callers that do not evaluate
# review freshness themselves.
#
# Args: $1=repo_slug, $2=default_branch, $3=optional pre-fetched rulesets JSON
# Stdout: integer maximum required_approving_review_count (0 when none)
# Returns: 0=requirement resolved, 1=ruleset API/parse error
#######################################
_ruleset_required_review_count_for_default_branch() {
	local repo_slug="$1"
	local default_branch="$2"
	local rulesets_json="${3:-}"
	local policy="" required_count="" current_head_required=""
	policy=$(_ruleset_required_review_policy_for_default_branch "$repo_slug" "$default_branch" "$rulesets_json") || return 1
	IFS=$'\t' read -r required_count current_head_required <<<"$policy"
	[[ "$required_count" =~ ^[0-9]+$ && "$current_head_required" =~ ^[0-9]+$ ]] || return 1
	printf '%s' "$required_count"
	return 0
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

#######################################
# Verify active ruleset pull_request approval requirements for one PR.
#
# Args: $1=repo_slug, $2=pr_number, $3=pr_author, $4=expected_head_sha
# Returns: 0=passes/no ruleset approval requirement, 1=missing/unverifiable
#######################################
_check_ruleset_required_reviews_passing() {
	local repo_slug="$1"
	local pr_number="$2"
	local pr_author="$3"
	local expected_head_sha="${4:-}"

	local default_branch="" policy="" required_count="" required_current_head_count=""
	default_branch=$(_pmrc_gh_read gh api "repos/${repo_slug}" --jq '.default_branch' 2>/dev/null) || default_branch=""
	if [[ -z "$default_branch" ]]; then
		echo "[pulse-merge] _check_ruleset_required_reviews_passing: failed to resolve default branch for ${repo_slug} — failing closed (GH#24577)" >>"$LOGFILE"
		return 1
	fi
	policy=$(_ruleset_required_review_policy_for_default_branch "$repo_slug" "$default_branch") || return 1
	IFS=$'\t' read -r required_count required_current_head_count <<<"$policy"
	if [[ ! "$required_count" =~ ^[0-9]+$ || ! "$required_current_head_count" =~ ^[0-9]+$ ]]; then
		echo "[pulse-merge] _check_ruleset_required_reviews_passing: invalid ruleset approval policy for ${repo_slug} — failing closed (GH#30638)" >>"$LOGFILE"
		return 1
	fi
	[[ "$required_count" -eq 0 ]] && return 0
	if [[ -z "$pr_author" ]]; then
		echo "[pulse-merge] _check_ruleset_required_reviews_passing: PR #${pr_number} in ${repo_slug} has no verifiable author — failing closed (GH#30586)" >>"$LOGFILE"
		return 1
	fi
	if [[ "$required_current_head_count" -gt 0 && -z "$expected_head_sha" ]]; then
		echo "[pulse-merge] _check_ruleset_required_reviews_passing: PR #${pr_number} in ${repo_slug} requires current-head approval but has no expected head — failing closed (GH#30638)" >>"$LOGFILE"
		return 1
	fi

	local reviews_pages="" approval_counts="" approved_count="" current_head_approved_count=""
	local review_page_count="" review_total_count="" state_changing_count="" current_head_state_count="" review_payload_bytes=""
	reviews_pages=$(AIDEVOPS_GH_ROUTE_DECISION="pulse-ruleset-reviews-rest" \
		_pmrc_gh_read gh api "repos/${repo_slug}/pulls/${pr_number}/reviews?per_page=100" --paginate --slurp 2>&1) || {
		_pmrc_emit_local_deferral "$reviews_pages"
		reviews_pages=""
	}
	if [[ -z "$reviews_pages" || "$reviews_pages" == null ]]; then
		echo "[pulse-merge] _check_ruleset_required_reviews_passing: review fetch failed for PR #${pr_number} in ${repo_slug} with ruleset requiring ${required_count} approval(s) (transport=failed) — failing closed (GH#24577)" >>"$LOGFILE"
		return 1
	fi
	# #aidevops:trust-boundary — the parser returns counters only; raw review
	# bodies and identities never reach diagnostics.
	approval_counts=$(printf '%s' "$reviews_pages" |
		_pmrc_ruleset_review_summary "$pr_author" "$expected_head_sha" "$required_current_head_count") || approval_counts=""
	IFS=$'\t' read -r approved_count current_head_approved_count review_page_count review_total_count state_changing_count current_head_state_count <<<"$approval_counts"
	if ! _pmrc_ruleset_review_summary_valid "$approved_count" "$current_head_approved_count" "$review_page_count" \
		"$review_total_count" "$state_changing_count" "$current_head_state_count"; then
		echo "[pulse-merge] _check_ruleset_required_reviews_passing: review parse failed for PR #${pr_number} in ${repo_slug} — failing closed (GH#24577)" >>"$LOGFILE"
		return 1
	fi
	if [[ "$approved_count" -lt "$required_count" || "$current_head_approved_count" -lt "$required_current_head_count" ]]; then
		review_payload_bytes=$(printf '%s' "$reviews_pages" | LC_ALL=C wc -c | tr -d '[:space:]') || review_payload_bytes=0
		[[ "$review_payload_bytes" =~ ^[0-9]+$ ]] || review_payload_bytes=0
		echo "[pulse-merge] _check_ruleset_required_reviews_passing: PR #${pr_number} in ${repo_slug} has ${approved_count}/${required_count} ruleset-required approval(s), including ${current_head_approved_count}/${required_current_head_count} required on expected head ${expected_head_sha:0:12} — deferring merge; diagnostic transport=success pages=${review_page_count} reviews=${review_total_count} state_changing=${state_changing_count} expected_head_state_changing=${current_head_state_count} payload_bytes=${review_payload_bytes} (GH#31891)" >>"$LOGFILE"
		return 1
	fi
	echo "[pulse-merge] _check_ruleset_required_reviews_passing: PR #${pr_number} in ${repo_slug} satisfies ${approved_count}/${required_count} ruleset-required approval(s), including ${current_head_approved_count}/${required_current_head_count} required on expected head ${expected_head_sha:0:12} (GH#30638)" >>"$LOGFILE"
	return 0
}

