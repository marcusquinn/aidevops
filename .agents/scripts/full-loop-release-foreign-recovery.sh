#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Sourced by full-loop-release-helper.sh. Recovery grants no publication authority.

_FULL_LOOP_FOREIGN_PREPARING_CONTRACT="fenced-preparing/v1"

_full_loop_release_prepare_version_manager() {
	local repo="$1"
	local source_pr="$2"
	local release_path="$3"
	local release_type="$4"
	local tag=""
	_FULL_LOOP_RELEASE_VERSION_MANAGER="${AIDEVOPS_FULL_LOOP_VERSION_MANAGER:-$release_path/.agents/scripts/version-manager.sh}"
	[[ "$_FULL_LOOP_RELEASE_VERSION_MANAGER" = /* ]] || _FULL_LOOP_RELEASE_VERSION_MANAGER="$PWD/$_FULL_LOOP_RELEASE_VERSION_MANAGER"
	[[ -f "$_FULL_LOOP_RELEASE_VERSION_MANAGER" ]] || return 1
	tag=$(_full_loop_release_expected_tag_at_commit "$_FULL_LOOP_RESOLVED_SOURCE_MERGE" "$release_type") || return 1
	_full_loop_release_fence_preparing "$repo" "$source_pr" "$tag" arm || return 1
	# This CAS is the point of no automatic recovery. Never launch after losing it.
	_full_loop_release_fence_preparing "$repo" "$source_pr" "$tag" claim
	return $?
}

#aidevops:trust-boundary
# Only this launcher can assert the contract: its child cannot start until the
# second CAS wins. Never retrofit the assertion onto a historical executor.
_full_loop_release_fence_preparing() {
	local repo="$1"
	local source_pr="$2"
	local tag="$3"
	local action="$4"
	local state=""
	[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && "$source_pr" =~ ^[0-9]+$ ]] || return 1
	[[ "$action" == arm || "$action" == claim ]] || return 1
	release_lane_read "$repo" || return 1
	state=$(jq -ce --argjson pr "$source_pr" --arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" \
		--arg tag "$tag" --arg action "$action" --arg contract "$_FULL_LOOP_FOREIGN_PREPARING_CONTRACT" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" '
		select(.active == true and .source_pr == $pr and .operation_token == $token
			and .phase == "preparing" and .tag == null and .terminal_receipt == null)
		| if $action == "arm" then
			.preparing_contract=$contract | .intended_tag=$tag
			| .reservation_contract="fenced-prepublication/v1"
		  else select(.preparing_contract == $contract and .intended_tag == $tag)
			| .phase="publication-committing" | .tag=$tag end
		| .updated_at=$now | .lease_at=$now
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_release_lane_write "$repo" "$state" "$_AIDEVOPS_RELEASE_LANE_HEAD"
	return $?
}

_full_loop_release_foreign_notice() {
	local repo="$1"
	local source_pr="$2"
	local state="$3"
	local post_allowed="${4:-false}"
	local marker="" comments=""
	marker="<!-- aidevops:foreign-preparing-recovery:$(jq -er '.foreign_recovery.observed_head' <<<"$state") -->"
	comments=$(gh api --paginate "repos/${repo}/issues/${source_pr}/comments?per_page=100" \
		--jq '.[] | select(.author_association == "OWNER" or .author_association == "MEMBER" or .author_association == "COLLABORATOR") | .body') || return 1
	[[ "$comments" != *"$marker"* ]] || return 0
	# Only the winner of the recovery CAS may send. A concurrent retry cannot
	# duplicate a delayed/ambiguous POST; it can only confirm the durable marker.
	if [[ "$post_allowed" != true ]]; then
		printf 'RELEASE_RECOVERY_NOTICE=unconfirmed (lane already recovered; no duplicate notification sent)\n' >&2
		return 1
	fi
	printf '%s\n\nRecovered the stale foreign-host preparing reservation for PR #%s before its publication gate. All seven remote artifacts were absent; the operation token was rotated and the lane is inactive with receipt abandoned-prepublication. No publication was performed.\n' \
		"$marker" "$source_pr" | bash "${SCRIPT_DIR}/gh-write-helper.sh" pr comment "$source_pr" --repo "$repo" --body-file -
	return $?
}

_full_loop_foreign_homebrew_absent() {
	local repo="$1"
	local tag="$2"
	local formula=""
	local pattern='url[[:space:]]+"https://github.com/[A-Za-z0-9_.-]+/aidevops/archive/refs/tags/(v[0-9]+\.[0-9]+\.[0-9]+)\.tar\.gz"'
	formula=$(gh api "repos/${repo%%/*}/homebrew-tap/contents/Formula/aidevops.rb" --jq '.content | @base64d') || return 1
	[[ "$formula" == *'class Aidevops < Formula'* && "$formula" =~ $pattern ]] || return 1
	# Refuse an occurrence in any secondary/stable block too, not just the first URL.
	[[ "$formula" != *"$tag"* ]]
	return $?
}

# Exit 3 delegates untouched reservations to the existing local-death path.
# Any uncertainty about a preparing lane refuses without changing ownership.
#aidevops:trust-boundary
_full_loop_release_recover_foreign_preparing() {
	local repo="$1"
	local source_pr="$2"
	local state="" head="" tag="" lease="" permission="" status="" prs="" endpoint=""
	local evidence="" token=""
	[[ "$source_pr" =~ ^[0-9]+$ ]] || return 1
	release_lane_read "$repo" || return 1
	state="$_AIDEVOPS_RELEASE_LANE_JSON"
	head="$_AIDEVOPS_RELEASE_LANE_HEAD"
	jq -e --argjson pr "$source_pr" '.source_pr == $pr' <<<"$state" >/dev/null || return 75
	if jq -e '.active == false and .terminal_receipt == "abandoned-prepublication" and .foreign_recovery != null' <<<"$state" >/dev/null; then
		_full_loop_release_foreign_notice "$repo" "$source_pr" "$state"
		return $?
	fi
	jq -e '.phase == "preparing"' <<<"$state" >/dev/null || return 3
	jq -e --arg contract "$_FULL_LOOP_FOREIGN_PREPARING_CONTRACT" '.active == true and .tag == null and .terminal_receipt == null
		and .preparing_contract == $contract
		and .prepublication_recovery == null and .aggregate_recovery == null
		and .aggregate_successor == null and .reserved_authorization_refresh == null
		and (.intended_tag | type == "string" and test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))
	' <<<"$state" >/dev/null || return 75
	lease=$(python3 -I "${SCRIPT_DIR}/release-lane-owner.py" foreign-lease <<<"$state") || return 75
	permission=$(gh api "repos/${repo}" --jq '.permissions.push == true or .permissions.maintain == true or .permissions.admin == true') || return 75
	[[ "$permission" == true ]] || return 75
	tag=$(jq -er '.intended_tag' <<<"$state") || return 1
	# Check the authoritative repository, not a local clone's possibly stale refs.
	for endpoint in "git/ref/tags/${tag}" "git/ref/aidevops/release-tags/${tag}" "git/ref/heads/chore/release-${tag}-provenance"; do
		status=$(_full_loop_recovery_http_status "repos/${repo}/${endpoint}") || return 75
		[[ "$status" == 404 ]] || return 75
	done
	prs=$(gh api --method GET --paginate "repos/${repo}/pulls" -f state=all \
		-f head="${repo%%/*}:chore/release-${tag}-provenance" -f per_page=100 --jq 'length') || return 75
	# Pagination must prove every page empty; malformed output is uncertainty.
	[[ "$prs" == 0 ]] || return 75
	_full_loop_recovery_verify_github_release_absent "$repo" "$tag" || return 75
	_full_loop_recovery_verify_npm_absent "$tag" || return 75
	_full_loop_foreign_homebrew_absent "$repo" "$tag" || return 75
	evidence=$(jq -cn --argjson lease "$lease" --arg head "$head" --arg tag "$tag" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" --arg absent absent '$lease + {observed_head:$head,
		attempted_tag:$tag,checked_at:$now,remote_tag:$absent,staging_ref:$absent,
		protected_branch:$absent,protected_pr:$absent,github_release:$absent,npm:$absent,homebrew:$absent}') || return 1
	token=$(python3 -I -c 'import uuid; print(uuid.uuid4().hex)') || return 1
	state=$(jq -c --arg token "$token" --argjson evidence "$evidence" '
		.active=false | .phase="terminal" | .terminal_receipt="abandoned-prepublication"
		| .operation_token=$token | .updated_at=$evidence.checked_at | .foreign_recovery=$evidence
		| .reservation_recovery={observed_head:$evidence.observed_head,reason:"verified-foreign-preparing",at:$evidence.checked_at}
	' <<<"$state") || return 1
	# Remote lookups cannot race the old launcher past its publication gate:
	# either its claim wins first (this CAS fails), or this rotation fences it.
	_release_lane_write "$repo" "$state" "$head" || return $?
	_full_loop_release_foreign_notice "$repo" "$source_pr" "$state" true || return 1
	printf 'RELEASE_RESERVATION_RECOVERED source_pr=%s receipt=abandoned-prepublication reason=verified-foreign-preparing\n' "$source_pr"
	return 0
}
