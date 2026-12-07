#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Sourced by full-loop-release-helper.sh. Recovery grants no publication authority.

_FULL_LOOP_FOREIGN_PREPARING_CONTRACT="fenced-preparing/v1"
_FULL_LOOP_RESERVED_CONTRACT="fenced-prepublication/v1"
_FULL_LOOP_SEMVER_TAG_RE='^v[0-9]+\.[0-9]+\.[0-9]+$'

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
		--arg tag "$tag" --arg action "$action" --arg reserved "$_FULL_LOOP_RESERVED_CONTRACT" --arg contract "$_FULL_LOOP_FOREIGN_PREPARING_CONTRACT" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" '
		select(.active == true and .source_pr == $pr and .operation_token == $token
			and .phase == "preparing" and .tag == null and .terminal_receipt == null)
		| if $action == "arm" then
			.preparing_contract=$contract | .intended_tag=$tag
			| .reservation_contract=$reserved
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
	local absent_text="" attempted=""
	attempted=$(jq -r '.foreign_recovery.attempted_tag // empty' <<<"$state")
	if [[ -n "$attempted" ]]; then
		absent_text="All seven remote artifacts for ${attempted} were absent"
	else
		absent_text="No release tag newer than $(jq -r '.foreign_recovery.snapshot_base_tag' <<<"$state") exists on the remote"
	fi
	printf '%s\n\nRecovered the stale release reservation for PR #%s (reason: %s) before its publication gate. %s; the operation token was rotated and the lane is inactive with receipt abandoned-prepublication. No publication was performed.\n' \
		"$marker" "$source_pr" "$(jq -r '.reservation_recovery.reason' <<<"$state")" "$absent_text" |
		bash "${SCRIPT_DIR}/gh-write-helper.sh" pr comment "$source_pr" --repo "$repo" --body-file -
	return $?
}

# Rotate the operation token by CAS into abandoned-prepublication, then notify.
#aidevops:trust-boundary
_full_loop_release_foreign_commit() {
	local repo="$1"
	local source_pr="$2"
	local state="$3"
	local head="$4"
	local reason="$5"
	local evidence="$6"
	local new_token="$7"
	# Remote lookups cannot race the old launcher past its publication gate.
	state=$(jq -c --arg token "$new_token" --argjson evidence "$evidence" --arg reason "$reason" '
		.active=false | .phase="terminal" | .terminal_receipt="abandoned-prepublication"
		| .operation_token=$token | .updated_at=$evidence.checked_at | .foreign_recovery=$evidence
		| .reservation_recovery={observed_head:$evidence.observed_head,reason:$reason,at:$evidence.checked_at}
	' <<<"$state") || return 1
	# Either the old launcher's claim wins first (this CAS fails) or rotation fences it.
	_release_lane_write "$repo" "$state" "$head" || return $?
	_full_loop_release_foreign_notice "$repo" "$source_pr" "$state" true || return 1
	printf 'RELEASE_RESERVATION_RECOVERED source_pr=%s receipt=abandoned-prepublication reason=%s\n' "$source_pr" "$reason"
	return 0
}

#aidevops:trust-boundary
# Print "<reason> <tag>" for a lane shape eligible for foreign recovery.
# Exit 3 delegates (untouched reservations keep the local dead-owner path);
# exit 75 refuses a matching phase whose fields are incomplete or ambiguous.
_full_loop_foreign_recovery_shape() {
	local state="$1"
	local phase=""
	phase=$(jq -r '.phase' <<<"$state") || return 1
	case "$phase" in
	preparing)
		jq -er --arg contract "$_FULL_LOOP_FOREIGN_PREPARING_CONTRACT" '
			select(.active == true and .tag == null and .terminal_receipt == null
				and .preparing_contract == $contract
				and .prepublication_recovery == null and .aggregate_recovery == null
				and .aggregate_successor == null and .reserved_authorization_refresh == null
				and (.intended_tag | type == "string" and test("^v[0-9]+\\.[0-9]+\\.[0-9]+$")))
			| "verified-foreign-preparing " + .intended_tag' <<<"$state" || return 75
		;;
	reserved)
		# GH#41598: a reopened failed pre-publication attempt cannot reach
		# publication without a token CAS to preparing, so rotation fences it.
		if ! jq -e '(.prepublication_recovery // null) != null' <<<"$state" >/dev/null; then
			# GH#41775: an untouched reservation (never preparing) is fenced the same way.
			# Anything not exactly that shape keeps the local dead-owner path.
			jq -er --arg contract "$_FULL_LOOP_RESERVED_CONTRACT" --arg semver "$_FULL_LOOP_SEMVER_TAG_RE" '
				select(.active == true and .tag == null and .terminal_receipt == null
				and .reservation_contract == $contract
				and .preparing_contract == null and .intended_tag == null
				and (.preparing_recovery // null) == null
				and .aggregate_recovery == null and .aggregate_successor == null
				and .reserved_authorization_refresh == null
				and ((.snapshot_base_tag // "") | test($semver)))
				| "verified-foreign-untouched-reservation " + .snapshot_base_tag' <<<"$state" || return 3
			return 0
		fi
		jq -er '
			select(.active == true and .tag == null and .terminal_receipt == null
				and .reservation_contract == "fenced-prepublication/v1"
				and .aggregate_recovery == null and .aggregate_successor == null
				and .reserved_authorization_refresh == null
				and (.prepublication_recovery | type == "object")
				and .prepublication_recovery.previous_phase == "reconcile-required"
				and (.prepublication_recovery.attempted_tag | type == "string"
					and test("^v[0-9]+\\.[0-9]+\\.[0-9]+$")))
			| "verified-foreign-failed-prepublication " + .prepublication_recovery.attempted_tag' <<<"$state" || return 75
		;;
	*) return 3 ;;
	esac
	return 0
}

# An untouched reservation never reached version-manager, so no release tag
# newer than its pinned base may exist on the authoritative remote.
_full_loop_foreign_no_newer_tag() {
	local repo="$1"
	local base_tag="$2"
	local newer="" refs=""
	[[ "$base_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	# Capture first so a failed listing is uncertainty, never "no newer tag".
	refs=$(gh api --method GET --paginate "repos/${repo}/git/matching-refs/tags/v" --jq '.[].ref') || return 1
	# Exact line match: refs/tags/v1.2.3 must not be satisfied by refs/tags/v1.2.30.
	[[ $'\n'"$refs"$'\n' == *$'\n'"refs/tags/${base_tag}"$'\n'* ]] || return 1
	# Compare the numeric core so a prerelease (v1.2.4-rc1) above the base also refuses.
	newer=$(jq -Rrs --arg base "$base_tag" '
		def ver: ltrimstr("refs/tags/v") | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+([-+].*)?$"))
			| sub("[-+].*$"; "") | split(".") | map(tonumber);
		($base | ltrimstr("v") | split(".") | map(tonumber)) as $b
		| [split("\n")[] | select(length > 0) | ver | select(. > $b)] | length' <<<"$refs") || return 1
	[[ "$newer" == 0 ]]
	return $?
}

_full_loop_foreign_recovery_refuse() {
	local detail="$1"
	printf 'Reservation recovery refused: %s\n' "$detail" >&2
	return 75
}

#aidevops:trust-boundary
# GH#41597: a reopened failed pre-publication reservation whose executor ran on
# THIS host has no foreign lease to age. Prove it inert from here instead: the
# executor identity must be this host's, observed dead, and idle for the grace.
# Only the tagless reserved shape qualifies; the seven-artifact absence checks
# and the token-rotating CAS in the caller are unchanged. Prints the lease JSON.
_full_loop_foreign_own_host_lease() {
	local state="$1"
	local reason="$2"
	local lease=""
	local observation=""
	[[ "$reason" == verified-foreign-failed-prepublication ]] || return 1
	lease=$(python3 -I "${SCRIPT_DIR}/release-lane-owner.py" own-lease <<<"$state") || return 1
	observation=$(_release_lane_executor_observe "$state") || return 1
	[[ "$(jq -r '.state // "unknown"' <<<"$observation" 2>/dev/null)" == "$_AIDEVOPS_RELEASE_LANE_EXECUTOR_DEAD" ]] || return 1
	printf '%s\n' "$lease"
	return 0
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

# Check the authoritative repository, not a local clone's possibly stale refs.
# Any lookup failure or malformed answer is uncertainty, never absence.
#aidevops:trust-boundary
_full_loop_foreign_artifacts_absent() {
	local repo="$1"
	local tag="$2"
	local endpoint=""
	local status=""
	local prs=""
	for endpoint in "git/ref/tags/${tag}" "git/ref/aidevops/release-tags/${tag}" "git/ref/heads/chore/release-${tag}-provenance"; do
		status=$(_full_loop_recovery_http_status "repos/${repo}/${endpoint}") || return 1
		[[ "$status" == 404 ]] || return 1
	done
	prs=$(gh api --method GET --paginate "repos/${repo}/pulls" -f state=all \
		-f head="${repo%%/*}:chore/release-${tag}-provenance" -f per_page=100 --jq 'length') || return 1
	# Pagination must prove every page empty; malformed output is uncertainty.
	[[ "$prs" == 0 ]] || return 1
	_full_loop_recovery_verify_github_release_absent "$repo" "$tag" || return 1
	_full_loop_recovery_verify_npm_absent "$tag" || return 1
	_full_loop_foreign_homebrew_absent "$repo" "$tag" || return 1
	return 0
}

# Exit 3 delegates untouched reservations to the existing local-death path.
# Any uncertainty about a preparing lane refuses without changing ownership.
#aidevops:trust-boundary
_full_loop_release_recover_foreign_preparing() {
	local repo="$1"
	local source_pr="$2"
	local state="" head="" tag="" lease="" permission=""
	local evidence="" token="" shape="" shape_rc=0 reason=""
	[[ "$source_pr" =~ ^[0-9]+$ ]] || return 1
	release_lane_read "$repo" || return 1
	state="$_AIDEVOPS_RELEASE_LANE_JSON"
	head="$_AIDEVOPS_RELEASE_LANE_HEAD"
	jq -e --argjson pr "$source_pr" '.source_pr == $pr' <<<"$state" >/dev/null || return 75
	if jq -e '.active == false and .terminal_receipt == "abandoned-prepublication" and .foreign_recovery != null' <<<"$state" >/dev/null; then
		_full_loop_release_foreign_notice "$repo" "$source_pr" "$state"
		return $?
	fi
	shape=$(_full_loop_foreign_recovery_shape "$state") || shape_rc=$?
	if [[ "$shape_rc" -ne 0 ]]; then
		[[ "$shape_rc" -eq 3 ]] ||
			_full_loop_foreign_recovery_refuse "lane shape is ambiguous or incomplete (missing reservation contract, attempted tag or recovery marker fields)" || true
		return "$shape_rc"
	fi
	reason="${shape%% *}"
	tag="${shape#* }"
	[[ -n "$reason" && "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	if ! lease=$(python3 -I "${SCRIPT_DIR}/release-lane-owner.py" foreign-lease <<<"$state"); then
		# Local identity or fresh lease: an untouched reservation keeps the local path.
		[[ "$reason" == verified-foreign-untouched-reservation ]] && return 3
		# GH#41597: an executor on this host is recovered by proving it dead here.
		if ! lease=$(_full_loop_foreign_own_host_lease "$state" "$reason"); then
			_full_loop_foreign_recovery_refuse "no foreign executor idle for 2 hours, and no own-host failed pre-publication reservation with a dead executor idle for 5 minutes; check: aidevops release status ${source_pr}" || true
			return 75
		fi
		reason="verified-dead-own-failed-prepublication"
	fi
	permission=$(gh api "repos/${repo}" --jq '.permissions.push == true or .permissions.maintain == true or .permissions.admin == true') || {
		_full_loop_foreign_recovery_refuse "repository write authority could not be verified" || true
		return 75
	}
	[[ "$permission" == true ]] || {
		_full_loop_foreign_recovery_refuse "this account lacks repository write authority" || true
		return 75
	}
	if [[ "$reason" == verified-foreign-untouched-reservation ]]; then
		_full_loop_foreign_no_newer_tag "$repo" "$tag" || {
			_full_loop_foreign_recovery_refuse "a release tag newer than ${tag} exists or the remote tag list could not be proven" || true
			return 75
		}
		evidence=$(jq -cn --argjson lease "$lease" --arg head "$head" --arg base "$tag" \
			--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" '$lease + {observed_head:$head,
			attempted_tag:null,snapshot_base_tag:$base,checked_at:$now,newer_remote_tag:"absent"}') || return 1
		token=$(python3 -I -c 'import uuid; print(uuid.uuid4().hex)') || return 1
		_full_loop_release_foreign_commit "$repo" "$source_pr" "$state" "$head" "$reason" "$evidence" "$token"
		return $?
	fi
	_full_loop_foreign_artifacts_absent "$repo" "$tag" || {
		_full_loop_foreign_recovery_refuse "a remote publication artifact for ${tag} exists or could not be proven absent" || true
		return 75
	}
	evidence=$(jq -cn --argjson lease "$lease" --arg head "$head" --arg tag "$tag" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" --arg absent absent '$lease + {observed_head:$head,
		attempted_tag:$tag,checked_at:$now,remote_tag:$absent,staging_ref:$absent,
		protected_branch:$absent,protected_pr:$absent,github_release:$absent,npm:$absent,homebrew:$absent}') || return 1
	token=$(python3 -I -c 'import uuid; print(uuid.uuid4().hex)') || return 1
	_full_loop_release_foreign_commit "$repo" "$source_pr" "$state" "$head" "$reason" "$evidence" "$token"
	return $?
}
