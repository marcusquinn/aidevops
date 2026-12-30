#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Release reconciliation lifecycle: channels, postflight, deployment and receipts.
# Sourced by full-loop-release-reconcile.sh; shares its constants and helpers.

[[ -n "${_FULL_LOOP_RELEASE_RECONCILE_LIFECYCLE_LOADED:-}" ]] && return 0
_FULL_LOOP_RELEASE_RECONCILE_LIFECYCLE_LOADED=1

if [[ -z "${SCRIPT_DIR:-}" ]]; then
	SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

_full_loop_release_expected_homebrew_formula() {
	local repo="$1"
	local tag_name="$2"
	local expected_sha="$3"
	local tarball_url="https://github.com/${repo}/archive/refs/tags/${tag_name}.tar.gz"
	local formula=""
	local url_count=""
	local sha_count=""

	formula=$(git -C "$REPO_ROOT" show "${tag_name}:homebrew/aidevops.rb") || return 1
	url_count=$(grep -cE '^[[:space:]]{2}url "https://github.com/.+/archive/refs/tags/v[0-9]+\.[0-9]+\.[0-9]+\.tar\.gz"$' \
		<<<"$formula" || true)
	sha_count=$(grep -cE '^[[:space:]]{2}sha256 "[0-9a-f]{64}"$' <<<"$formula" || true)
	[[ "$url_count" -eq 1 && "$sha_count" -eq 1 ]] || return 1
	formula=$(sed -E \
		-e "s|^([[:space:]]{2})url \"https://github.com/.+/archive/refs/tags/v[0-9]+\\.[0-9]+\\.[0-9]+\\.tar\\.gz\"$|\\1url \"${tarball_url}\"|" \
		-e "s|^([[:space:]]{2})sha256 \"[0-9a-f]{64}\"$|\\1sha256 \"${expected_sha}\"|" \
		<<<"$formula") || return 1
	[[ "$formula" == *"  url \"${tarball_url}\""* &&
		"$formula" == *"  sha256 \"${expected_sha}\""* ]] || return 1
	printf '%s\n' "$formula"
	return 0
}

_full_loop_release_verify_channels() {
	local repo="$1"
	local tag_name="$2"
	local version="${tag_name#v}"
	local release_json=""
	local npm_version=""
	local npm_integrity=""
	local tap_owner="${repo%%/*}"
	local formula=""
	local expected_formula=""
	local formula_sha=""
	local tarball_url="https://github.com/${repo}/archive/refs/tags/${tag_name}.tar.gz"
	local expected_sha=""
	local npm_rc=0

	release_json=$(gh api "repos/${repo}/releases/tags/${tag_name}" 2>/dev/null) || { _full_loop_release_channel_pending github-release; return 1; }
	jq -e --arg tag "$tag_name" '
		.tag_name == $tag and .draft == false and ((.published_at // "") | length > 0)
	' <<<"$release_json" >/dev/null || { _full_loop_release_channel_pending github-release; return 1; }
	_full_loop_release_verify_npm_provenance "$repo" "$tag_name" "$version" || npm_rc=$?
	[[ "$npm_rc" -eq 0 ]] || return "$npm_rc"
	npm_version="$_FULL_LOOP_RELEASE_NPM_VERSION"
	npm_integrity="$_FULL_LOOP_RELEASE_NPM_INTEGRITY"
	formula=$(gh api "repos/${tap_owner}/homebrew-tap/contents/Formula/aidevops.rb" \
		--jq '.content | @base64d' 2>/dev/null) || { _full_loop_release_channel_pending homebrew-formula; return 1; }
	command -v curl >/dev/null 2>&1 || { _full_loop_release_channel_pending homebrew-sha; return 1; }
	expected_sha=$(curl -fsSL "$tarball_url" | _full_loop_release_sha256_stream) || { _full_loop_release_channel_pending homebrew-sha; return 1; }
	expected_formula=$(_full_loop_release_expected_homebrew_formula \
		"$repo" "$tag_name" "$expected_sha") || { _full_loop_release_channel_pending homebrew-formula; return 1; }
	[[ "$formula" == "$expected_formula" ]] || { _full_loop_release_channel_pending homebrew-formula; return 1; }
	formula_sha="$expected_sha"
	printf 'GITHUB_RELEASE=%s\n' "$tag_name"
	printf 'NPM_VERSION=%s\n' "$npm_version"
	printf 'NPM_INTEGRITY=%s\n' "$npm_integrity"
	printf 'HOMEBREW_VERSION=%s\n' "$version"
	printf 'HOMEBREW_SHA256=%s\n' "$formula_sha"
	return 0
}

_full_loop_release_resolve_tag_commit() {
	local tag_name="$1"
	local tag_ref="refs/tags/${tag_name}^{commit}"
	local tag_commit=""

	tag_commit=$(git -C "$REPO_ROOT" rev-parse "$tag_ref" 2>/dev/null) || return 1
	[[ "$tag_commit" =~ $_FULL_LOOP_SHA40_REGEX ]] || return 1
	printf '%s\n' "$tag_commit"
	return 0
}

_full_loop_release_success_grace_expired() {
	local run_json="$1"
	local completed_at="" completed_epoch="" now_epoch=""
	completed_at=$(jq -er '.updated_at | select(type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))' <<<"$run_json") || return 8
	completed_epoch=$(jq -nr --arg completed_at "$completed_at" '$completed_at | try fromdateiso8601 catch empty') || return 8
	[[ "$completed_epoch" =~ ^[0-9]+$ ]] || return 8
	now_epoch=$(date -u +%s) || return 8
	[[ "$now_epoch" -ge "$completed_epoch" ]] || return 8
	[[ $((now_epoch - completed_epoch)) -ge 900 ]] || return 8
	return 0
}

# True when the selected publication run's jobs show a successful marker step.
# Returns 0 (marker present), 1 (absent) or another code (unverifiable).
_full_loop_release_run_has_marker_step() {
	local repo="$1"
	local step_name="$2"
	local run_id=""
	run_id=$(jq -er --arg number_type "$_FULL_LOOP_RELEASE_JSON_NUMBER_TYPE" \
		'.id | select(type == $number_type and . > 0 and floor == .)' \
		<<<"$_FULL_LOOP_RELEASE_RUN_JSON") || return 2
	_full_loop_release_fetch_run_jobs "$repo" "$run_id" || return 2
	jq -e --arg step "$step_name" \
		--arg completed "$_FULL_LOOP_RELEASE_STATUS_COMPLETED" \
		--arg success "$_FULL_LOOP_RELEASE_CONCLUSION_SUCCESS" '
		any(.jobs[]?.steps[]?; .name == $step and .status == $completed and .conclusion == $success)
	' <<<"$_FULL_LOOP_RELEASE_RUN_JOBS_JSON" >/dev/null
	return $?
}

# True when the publication run's jobs show the quota-deferred postflight marker.
_full_loop_release_run_postflight_deferred() {
	local repo="$1"
	_full_loop_release_run_has_marker_step "$repo" "$_FULL_LOOP_RELEASE_STEP_DEFERRED_POSTFLIGHT"
	return $?
}

# True when the run deferred GitHub release creation on installation quota.
_full_loop_release_run_github_release_deferred() {
	local repo="$1"
	_full_loop_release_run_has_marker_step "$repo" "$_FULL_LOOP_RELEASE_STEP_DEFERRED_GITHUB_RELEASE"
	return $?
}

# Channels are unverified after a successful run: report a quota-deferred
# GitHub release, then return 5 (dispatch one recovery now) or 8 (wait).
# A push run earns one recovery after the grace. A successful dispatch run
# never loops unless it also deferred on quota, bounded per correlation
# (GH#35565).
_full_loop_release_unverified_channels_action() {
	local repo="$1"
	local run_event=""
	local deferred_rc=0
	local retry_after=""
	local recovery_count="$_FULL_LOOP_RELEASE_RECOVERY_RUN_COUNT"

	run_event=$(jq -r '.event // ""' <<<"$_FULL_LOOP_RELEASE_RUN_JSON") || return 8
	_full_loop_release_run_github_release_deferred "$repo" || deferred_rc=$?
	if [[ "$deferred_rc" -eq 0 ]]; then
		printf 'GITHUB_RELEASE=deferred reason=installation-rate-limit\n'
		retry_after=$(jq -r '.updated_at | try (fromdateiso8601 + 900 | todateiso8601) catch empty' \
			<<<"$_FULL_LOOP_RELEASE_RUN_JSON" 2>/dev/null) || retry_after=""
		[[ -z "$retry_after" ]] || printf 'GITHUB_RELEASE_RETRY_AFTER=%s\n' "$retry_after"
	fi
	if [[ "$run_event" == "$_FULL_LOOP_RELEASE_EVENT_RECOVERY" ]]; then
		[[ "$deferred_rc" -eq 0 ]] || return 8
		[[ "$recovery_count" =~ ^[0-9]+$ ]] || return 8
		if [[ "$recovery_count" -ge "$_FULL_LOOP_RELEASE_MAX_RECOVERY_RUNS" ]]; then
			printf 'GITHUB_RELEASE_RECOVERY=exhausted runs=%s\n' "$recovery_count"
			return 8
		fi
	fi
	if ! _full_loop_release_success_grace_expired "$_FULL_LOOP_RELEASE_RUN_JSON"; then
		retry_after=$(jq -r '.updated_at | try (fromdateiso8601 + 900 | todateiso8601) catch empty' \
			<<<"$_FULL_LOOP_RELEASE_RUN_JSON" 2>/dev/null) || retry_after=""
		[[ -z "$retry_after" ]] || printf 'RELEASE_WAIT=channel-propagation retry_after=%s\n' "$retry_after"
		return 8
	fi
	return 5
}

# Select postflight evidence bound to the exact verified tag by run-name.
# Prints POSTFLIGHT_STATUS and returns 0 (terminal success), 8 (pending or
# unverifiable), 6 (absent) or 9 (terminal non-success). Read-only.
_full_loop_release_postflight_gate() {
	local repo="$1"
	local tag_name="$2"
	local runs_file=""
	local state=""
	local deferred_rc=0

	_full_loop_release_run_postflight_deferred "$repo" || deferred_rc=$?
	case "$deferred_rc" in
	0) ;;
	1) return 0 ;;
	*)
		printf 'POSTFLIGHT_STATUS=unverified\n'
		return 8
		;;
	esac
	runs_file=$(mktemp) || return 8
	if ! gh api --method GET "repos/${repo}/actions/workflows/postflight.yml/runs" \
		-f event="$_FULL_LOOP_RELEASE_EVENT_RECOVERY" -f branch=main -F per_page=100 --paginate \
		>"$runs_file" 2>/dev/null || ! _full_loop_release_runs_payload_valid "$runs_file"; then
		rm -f "$runs_file"
		printf 'POSTFLIGHT_STATUS=unverified\n'
		return 8
	fi
	#aidevops:trust-boundary
	state=$(jq -rs --arg title "Postflight Verification ${tag_name}" \
		--arg completed "$_FULL_LOOP_RELEASE_STATUS_COMPLETED" \
		--arg success "$_FULL_LOOP_RELEASE_CONCLUSION_SUCCESS" \
		--arg event "$_FULL_LOOP_RELEASE_EVENT_RECOVERY" '
		[.[].workflow_runs[]? | select(.event == $event and .head_branch == "main" and .display_title == $title)] as $runs
		| if ($runs | length) == 0 then "absent"
		  elif any($runs[]; .status == $completed and .conclusion == $success) then "succeeded"
		  elif any($runs[]; .status != $completed) then "pending"
		  else "failed" end
	' "$runs_file") || {
		rm -f "$runs_file"
		return 8
	}
	rm -f "$runs_file"
	printf 'POSTFLIGHT_STATUS=%s\n' "$state"
	case "$state" in
	succeeded) return 0 ;;
	absent) return "$_FULL_LOOP_RELEASE_POSTFLIGHT_ABSENT_RC" ;;
	failed) return "$_FULL_LOOP_RELEASE_POSTFLIGHT_FAILED_RC" ;;
	*) return 8 ;;
	esac
}

# Channels verified: the release is published only once any deferred postflight
# has reached terminal success.
_full_loop_release_published_if_postflight_ready() {
	local repo="$1"
	local tag_name="$2"
	local gate_rc=0
	_full_loop_release_postflight_gate "$repo" "$tag_name" || gate_rc=$?
	[[ "$gate_rc" -eq 0 ]] || return "$gate_rc"
	printf 'RELEASE_REMOTE_STATE=published\n'
	return 0
}

#aidevops:trust-boundary
# Queue postflight for the verified exact tag only, from main, without
# republishing. Uses the operator's own gh credential.
_full_loop_release_dispatch_postflight() {
	local repo="$1"
	local tag_name="$2"
	local audit_helper="${SCRIPT_DIR}/audit-log-helper.sh"
	local tag_detail="tag=$tag_name"

	[[ "$tag_name" =~ $_FULL_LOOP_RELEASE_VERSION_TAG_REGEX ]] || return 1
	_full_loop_release_resolve_tag_commit "$tag_name" >/dev/null || return 1
	if [[ -x "$audit_helper" ]]; then
		AUDIT_QUIET=true "$audit_helper" log operation.verify \
			"Dispatching exact-tag postflight reconciliation" \
			--detail "repo=${repo}" --detail "$tag_detail" || return 1
	fi
	gh workflow run postflight.yml --repo "$repo" --ref main -f "$tag_detail" || return 1
	printf 'release:postflight-queued tag=%s\n' "$tag_name"
	return 8
}

_full_loop_release_inspect_remote() {
	local repo="$1"
	local tag_name="$2"
	local tag_commit=""
	local run_status=""
	local run_conclusion=""
	local run_url=""
	local find_rc=0
	local channels_rc=0

	tag_commit=$(_full_loop_release_resolve_tag_commit "$tag_name") || return 1
	_full_loop_release_find_workflow_run "$repo" "$tag_name" "$tag_commit" || find_rc=$?
	if [[ "$find_rc" -eq 3 ]]; then
		printf 'RELEASE_TAG=%s\nWORKFLOW_STATUS=absent\n' "$tag_name"
		# The run list can serve stale snapshots; published channels mean
		# absence is uncorroborated, so do not dispatch a redundant recovery.
		if _full_loop_release_verify_channels "$repo" "$tag_name"; then
			printf 'WORKFLOW_LOOKUP=uncorroborated\n'
			return 8
		else
			channels_rc=$?
		fi
		[[ "$channels_rc" -ne 2 ]] || return 1
		return 3
	fi
	[[ "$find_rc" -eq 0 ]] || return 1
	run_status=$(jq -r '.status // ""' <<<"$_FULL_LOOP_RELEASE_RUN_JSON") || return 1
	run_conclusion=$(jq -r '.conclusion // ""' <<<"$_FULL_LOOP_RELEASE_RUN_JSON") || return 1
	run_url=$(jq -r '.html_url // ""' <<<"$_FULL_LOOP_RELEASE_RUN_JSON") || return 1
	printf 'RELEASE_TAG=%s\nWORKFLOW_STATUS=%s\n' "$tag_name" "$run_status"
	[[ -z "$run_url" ]] || printf 'WORKFLOW_URL=%s\n' "$run_url"
	if [[ "$run_status" != "completed" ]]; then
		return 8
	fi
	if [[ "$run_conclusion" != "success" ]]; then
		if _full_loop_release_find_workflow_run "$repo" "$tag_name" "$tag_commit" successful; then
			run_url=$(jq -r '.html_url // ""' <<<"$_FULL_LOOP_RELEASE_RUN_JSON") || return 1
			[[ -z "$run_url" ]] || printf 'RECOVERED_WORKFLOW_URL=%s\n' "$run_url"
			if _full_loop_release_verify_channels "$repo" "$tag_name"; then
				_full_loop_release_published_if_postflight_ready "$repo" "$tag_name"
				return $?
			else
				channels_rc=$?
			fi
			[[ "$channels_rc" -ne 2 ]] || return 1
			# A successful sibling is evidence of publication; a failed newer
			# recovery must not trigger another dispatch during propagation.
			return 8
		fi
		printf 'WORKFLOW_CONCLUSION=%s\n' "${run_conclusion:-unknown}"
		return 4
	fi
	_full_loop_release_verify_channels "$repo" "$tag_name" || channels_rc=$?
	[[ "$channels_rc" -ne 2 ]] || return 1
	if [[ "$channels_rc" -ne 0 ]]; then
		_full_loop_release_unverified_channels_action "$repo"
		return $?
	fi
	_full_loop_release_published_if_postflight_ready "$repo" "$tag_name"
	return $?
}

_full_loop_release_dispatch_recovery() {
	local repo="$1"
	local tag_name="$2"
	local audit_helper="${SCRIPT_DIR}/audit-log-helper.sh"
	local tag_commit=""
	local correlation=""

	tag_commit=$(_full_loop_release_resolve_tag_commit "$tag_name") || return 1
	correlation="$tag_commit"

	if [[ -x "$audit_helper" ]]; then
		AUDIT_QUIET=true "$audit_helper" log operation.verify \
			"Dispatching verified release reconciliation" \
			--detail "repo=${repo}" --detail "tag=${tag_name}" \
			--detail "correlation=${correlation}" || return 1
	fi
	gh workflow run publish-packages.yml --repo "$repo" --ref main \
		-f "tag=${tag_name}" -f "correlation=${correlation}" || return 1
	printf 'release:queued tag=%s correlation=%s\n' "$tag_name" "$correlation"
	return 8
}

# Prepare a verified checkout for the requested release tag, re-pointing a
# retained checkout when lifecycle ownership prevented its earlier removal.
# Args: $1=version tag; sets _FULL_LOOP_RELEASE_PATH on success.
_full_loop_release_prepare_tag_worktree() {
	local tag_name="$1"
	local worktree_base="${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME}/Git/_worktrees}"
	local release_path="${worktree_base}/aidevops-release-reconcile-${tag_name#v}-$$"
	local tag_commit=""
	local checkout_commit=""

	[[ "$tag_name" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	[[ -d "$worktree_base" ]] || return 1
	tag_commit=$(_full_loop_release_resolve_tag_commit "$tag_name") || return 1
	if [[ -n "${_FULL_LOOP_RELEASE_PATH:-}" ]]; then
		[[ -d "$_FULL_LOOP_RELEASE_PATH" ]] || return 1
		checkout_commit=$(git -C "$_FULL_LOOP_RELEASE_PATH" rev-parse HEAD 2>/dev/null) || return 1
		[[ "$checkout_commit" == "$tag_commit" ]] || return 1
		return 0
	fi
	case "${_FULL_LOOP_RELEASE_RETAINED_TAG_PATHS:-}" in
	*"|${release_path}|"*)
		_full_loop_release_repoint_tag_worktree "$REPO_ROOT" "$release_path" "$tag_commit" || return 1
		;;
	*)
		_full_loop_release_repo_in_cleanup_scope "$REPO_ROOT" "create release reconcile worktree" || return 1
		worktree_create_registered "$REPO_ROOT" "$release_path" "$tag_name" --detach >/dev/null || return 1
		;;
	esac
	checkout_commit=$(git -C "$release_path" rev-parse HEAD 2>/dev/null) || {
		_full_loop_release_remove_worktree "$release_path" release-tag-unverified || true
		return 1
	}
	if [[ "$checkout_commit" != "$tag_commit" ]]; then
		_full_loop_release_remove_worktree "$release_path" release-tag-mismatch || true
		return 1
	fi
	_FULL_LOOP_RELEASE_PATH="$release_path"
	trap 'cleanup_release_worktree' EXIT
	return 0
}

# Reset the active tag checkout without removing the control worktree.
# A checkout that cannot be removed stays registered for post-exit retirement
# and is re-pointed by a later prepare; clears _FULL_LOOP_RELEASE_PATH.
_full_loop_release_reset_tag_worktree() {
	local release_path="${_FULL_LOOP_RELEASE_PATH:-}"
	local control_path="${_FULL_LOOP_RELEASE_CONTROL_PATH:-}"
	[[ -n "$release_path" ]] || return 0
	[[ -z "$control_path" || "$release_path" != "$control_path" ]] || return 1
	# GH#37365: a refused removal keeps the tree registered for post-exit
	# retirement; a later prepare of the same path re-points it.
	if [[ -d "$release_path" ]] && ! _full_loop_release_remove_worktree "$release_path" release-tag-reset; then
		_FULL_LOOP_RELEASE_RETAINED_TAG_PATHS="${_FULL_LOOP_RELEASE_RETAINED_TAG_PATHS:-}|${release_path}|"
	fi
	_FULL_LOOP_RELEASE_PATH=""
	return 0
}

_full_loop_release_validate_explicit_reconciliation_intent() {
	local repo="$1"
	local requested_pr="$2"
	local source_json="$3"
	local persisted_sources="" persisted_json="" observed_json="" observed_sources=""
	persisted_sources=$(_full_loop_read_release_authorization "$repo" "$requested_pr") || return 1
	persisted_json=$(release_authorization_manifest_json "$persisted_sources") || return 1
	observed_json=$(release_authorization_observed_sources_json "$persisted_json" "$source_json") || return 1
	observed_sources=$(jq -r 'sort_by(.pr) | map([.pr, .merge] | join("@")) | join(",")' \
		<<<"$observed_json") || return 1
	release_authorization_compare "$persisted_sources" "$observed_sources"
}

_full_loop_release_validate_published_reconciliation_intent() {
	local repo="$1"
	local requested_pr="$2"
	local tag_name="$3"
	local source_json="$4"
	local persisted_sources=""
	local persisted_json=""
	local observed_json=""
	local observed_sources=""
	local lane_sources=""
	local lane_intent_json=""

	[[ "$requested_pr" =~ ^[0-9]+$ && "$tag_name" =~ $_FULL_LOOP_RELEASE_VERSION_TAG_REGEX ]] || return 1
	declare -F release_lane_read >/dev/null 2>&1 || return 1
	persisted_sources=$(_full_loop_read_release_authorization "$repo" "$requested_pr") || return 1
	persisted_json=$(release_authorization_manifest_json "$persisted_sources") || return 1
	observed_json=$(release_authorization_observed_sources_json "$persisted_json" "$source_json") || return 1
	observed_sources=$(jq -r 'sort_by(.pr) | map([.pr, .merge] | join("@")) | join(",")' \
		<<<"$observed_json") || return 1
	release_authorization_compare "$persisted_sources" "$observed_sources" || return 1
	release_lane_read "$repo" || return 1
	# A verified published tag can precede its interrupted lane bookkeeping.
	# Recover only a missing tag bound to the exact modern signed snapshot.
	#aidevops:trust-boundary
	jq -e --argjson source_pr "$requested_pr" --arg tag_name "$tag_name" --argjson signed_source "$source_json" \
		--arg string_type "$_FULL_LOOP_RELEASE_JSON_STRING_TYPE" --arg object_type "$_FULL_LOOP_RELEASE_JSON_OBJECT_TYPE" \
		--arg sha_regex "$_FULL_LOOP_RELEASE_SHA_REGEX" --arg timestamp_regex "$_FULL_LOOP_RELEASE_TIMESTAMP_REGEX" \
		--arg exact_phase "exact-tag-deployment" --arg reconcile_phase "reconcile-required" '
		.active == true and .source_pr == $source_pr
		and (.tag == $tag_name or (.tag == null and .snapshot_manifest_bound == true
			and (.snapshot_sha | type) == $string_type
			and (.snapshot_sha | test($sha_regex))
			and .snapshot_sha == $signed_source.source_merge))
		and (.expected_sources | type) == $string_type
		and (.phase == "remote-publication" or .phase == $exact_phase or (
			.phase == $reconcile_phase
			and (.stale_runtime_recovery | type) == $object_type
			and .stale_runtime_recovery.type == "stale-runtime/v1"
			and .stale_runtime_recovery.failed_phase == $exact_phase
			and (.stale_runtime_recovery.attempt_head | type) == $string_type
			and (.stale_runtime_recovery.attempt_head | test($sha_regex))
			and (.stale_runtime_recovery.deferred_at | type) == $string_type
			and (.stale_runtime_recovery.deferred_at | test($timestamp_regex))
		))
		and ((.terminal_receipt // null) == null)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || {
		printf 'Published reconciliation refused: lane source/tag/snapshot identity does not match verified release %s for PR #%s.\n' "$tag_name" "$requested_pr" >&2
		return 1
	}
	lane_sources=$(jq -er '.expected_sources' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	if [[ "$lane_sources" != "$persisted_sources" ]]; then
		lane_intent_json=$(release_authorization_intent_json "$lane_sources") || return 1
		jq -e --argjson lane_intent "$lane_intent_json" --argjson persisted "$persisted_json" '
			all($lane_intent[]; .merge == null)
			and ([$lane_intent[].pr] | sort) == ([$persisted[].pr] | sort)
		' <<<"$persisted_json" >/dev/null || return 1
	fi
	return 0
}

_full_loop_release_finalize_reconciliation() {
	local repo="$1"
	local requested_pr="$2"
	local tag_name="$3"
	local source_json=""
	local source_pr=""
	local source_merge=""
	local requested_present=""
	local tag_commit=""
	local version_manager=""
	local deploy_helper=""
	local deployment_exit=0
	local attempt_head=""
	local attempt_owner=""

	source_json=$(_full_loop_release_source_json_from_tag "$tag_name") || return 1
	source_pr=$(jq -er '.source_pr' <<<"$source_json") || return 1
	source_merge=$(jq -er '.source_merge' <<<"$source_json") || return 1
	requested_present=$(jq -r --argjson requested "$requested_pr" \
		'([.source_pr] + [.aggregated_sources[].pr]) | any(. == $requested)' <<<"$source_json") || return 1
	[[ "$requested_present" == "$_FULL_LOOP_RELEASE_TRUE" ]] || return 1
	tag_commit=$(_full_loop_release_resolve_tag_commit "$tag_name") || return 1
	_full_loop_release_validate_published_reconciliation_intent \
		"$repo" "$requested_pr" "$tag_name" "$source_json" || {
		printf 'Published reconciliation refused: missing/invalid local explicit publication authorization or active matching lane for PR #%s (%s); inspect release status and the verified source manifest. Terminal cross-host publication requires interactive adopt-published, not replacement publication intent.\n' "$requested_pr" "$tag_name" >&2
		return 1
	}
	_full_loop_validate_release_candidates "$repo" "$source_json" \
		"$_FULL_LOOP_RELEASE_RECONCILE_AUTHORIZED" "$tag_name" "$tag_commit" || return 1
	_full_loop_release_prepare_tag_worktree "$tag_name" || return 1
	if declare -F release_lane_update_if_owned >/dev/null 2>&1; then
		release_lane_update_if_owned "$repo" "$requested_pr" "exact-tag-deployment" "$tag_name" || return 1
	fi
	attempt_head="${_AIDEVOPS_RELEASE_LANE_HEAD:-}"
	attempt_owner=$(jq -r '.owner // empty' <<<"${_AIDEVOPS_RELEASE_LANE_JSON:-}") || return 1
	version_manager="${SCRIPT_DIR}/version-manager.sh"
	deploy_helper="${SCRIPT_DIR}/deploy-agents-on-merge.sh"
	[[ -f "$version_manager" ]] || return 1
	[[ -f "$deploy_helper" ]] || return 1
	(
		cd "$_FULL_LOOP_RELEASE_PATH" || exit 1
		AIDEVOPS_RELEASE_INTENT_TRUSTED=1 \
			AIDEVOPS_RELEASE_SQUASH_RECOVERY=1 \
			AIDEVOPS_TRUSTED_ISSUE_PRIORITY="${AIDEVOPS_TRUSTED_ISSUE_PRIORITY:-}" \
			AIDEVOPS_RELEASE_LANE_SOURCE_PR="$requested_pr" \
			AIDEVOPS_RELEASE_LANE_TAG="$tag_name" \
			AIDEVOPS_SYNC_REPO_ROOT="$_FULL_LOOP_RELEASE_PATH" \
			AIDEVOPS_SYNC_DEPLOY_SCRIPT="$deploy_helper" \
			bash "$version_manager" post-release
	) || deployment_exit=$?
	if [[ "$deployment_exit" -ne 0 ]]; then
		if [[ "$deployment_exit" -eq 76 ]] && declare -F release_lane_defer_stale_runtime_recovery >/dev/null 2>&1; then
			[[ "$attempt_head" =~ ^[0-9a-f]{40}$ && "$attempt_owner" == "${_AIDEVOPS_RELEASE_LANE_OWNER_PREFIX}"* ]] || return 1
			release_lane_defer_stale_runtime_recovery "$repo" "$requested_pr" "$tag_name" "$attempt_head" "$attempt_owner" || return 1
		fi
		return "$deployment_exit"
	fi
	_full_loop_persist_release_success "$repo" "$_FULL_LOOP_RELEASE_PATH" "$source_json" \
		"$source_pr" "$source_merge" "$_FULL_LOOP_RELEASE_RECONCILE_AUTHORIZED"
	return $?
}

_full_loop_release_write_protected_successor_receipt() {
	local repo="$1"
	local source_pr="$2"
	local source_merge="$3"
	local protected_json="$4"
	local successor_pr="$5"
	local successor_merge="$6"
	local release_tag="$7"
	local release_commit="$8"
	local release_run="$9"
	local source_tag=""
	local source_tag_object=""
	local source_commit=""
	local protected_pr=""
	local protected_head=""
	local protected_merged_at=""
	local aggregate_path=""
	local evidence_path=""
	local now=""

	[[ "$source_pr" =~ ^[0-9]+$ && "$successor_pr" =~ ^[0-9]+$ && "$source_pr" != "$successor_pr" ]] || return 1
	[[ "$source_merge" =~ $_FULL_LOOP_SHA40_REGEX && "$successor_merge" =~ $_FULL_LOOP_SHA40_REGEX ]] || return 1
	[[ "$release_tag" =~ $_FULL_LOOP_RELEASE_VERSION_TAG_REGEX && "$release_commit" =~ $_FULL_LOOP_SHA40_REGEX ]] || return 1
	[[ "$release_run" =~ ^[0-9]+$ && "$release_run" -gt 0 ]] || return 1
	_full_loop_release_require_successor_receipt "$repo" "$successor_pr" "$release_tag" || return 1
	source_tag=$(jq -er '.source_tag' <<<"$protected_json") || return 1
	source_tag_object=$(jq -er '.source_tag_object' <<<"$protected_json") || return 1
	source_commit=$(jq -er '.source_commit' <<<"$protected_json") || return 1
	protected_pr=$(jq -er '.protected_pr' <<<"$protected_json") || return 1
	protected_head=$(jq -er '.protected_head' <<<"$protected_json") || return 1
	protected_merged_at=$(jq -er '.protected_merged_at' <<<"$protected_json") || return 1
	[[ "$source_tag" =~ $_FULL_LOOP_RELEASE_VERSION_TAG_REGEX && "$source_tag" != "$release_tag" ]] || return 1
	[[ "$source_tag_object" =~ $_FULL_LOOP_SHA40_REGEX && "$source_commit" =~ $_FULL_LOOP_SHA40_REGEX ]] || return 1
	[[ "$source_commit" != "$release_commit" && "$protected_head" =~ $_FULL_LOOP_SHA40_REGEX ]] || return 1
	[[ "$protected_pr" =~ ^[0-9]+$ && "$protected_merged_at" =~ $_FULL_LOOP_RELEASE_TIMESTAMP_REGEX ]] || return 1

	aggregate_path=$(_full_loop_release_evidence_path "$repo" "$source_pr" aggregate) || return 1
	evidence_path=$(_full_loop_release_evidence_path "$repo" "$source_pr" successor) || return 1
	[[ ! -e "$aggregate_path" ]] || return 1
	if [[ -f "$evidence_path" ]]; then
		_full_loop_verify_successor_superseded_release_evidence \
			"$evidence_path" "$repo" "$source_pr" || return 1
		jq -e --arg source_merge "$source_merge" --arg source_tag "$source_tag" \
			--arg source_tag_object "$source_tag_object" --arg source_commit "$source_commit" \
			--argjson protected_pr "$protected_pr" --arg protected_head "$protected_head" \
			--arg protected_merged_at "$protected_merged_at" --argjson successor_pr "$successor_pr" \
			--arg successor_merge "$successor_merge" --arg release_tag "$release_tag" \
			--arg release_commit "$release_commit" --argjson release_run "$release_run" '
			.source_merge == $source_merge and .source_release_tag == $source_tag
			and .source_release_tag_object == $source_tag_object
			and .source_release_commit == $source_commit
			and .source_protected_pr == $protected_pr
			and .source_protected_pr_head == $protected_head
			and .source_protected_pr_merged_at == $protected_merged_at
			and .successor_pr == $successor_pr and .successor_merge == $successor_merge
			and .release_tag == $release_tag and .release_commit == $release_commit
			and .release_workflow_run == $release_run
		' "$evidence_path" >/dev/null 2>&1 || return 1
	else
		now=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || return 1
		mkdir -p "${evidence_path%/*}" || return 1
		jq -cn --arg repo "$repo" --arg status "$_FULL_LOOP_RELEASE_SUPERSEDED" \
			--arg evidence_type "protected-predecessor-supersession" --argjson source_pr "$source_pr" \
			--arg source_merge "$source_merge" --arg source_tag "$source_tag" \
			--arg source_tag_object "$source_tag_object" --arg source_commit "$source_commit" \
			--argjson protected_pr "$protected_pr" --arg protected_head "$protected_head" \
			--arg protected_merged_at "$protected_merged_at" --argjson successor_pr "$successor_pr" \
			--arg successor_merge "$successor_merge" --arg release_tag "$release_tag" \
			--arg release_commit "$release_commit" --argjson release_run "$release_run" --arg now "$now" '
			{schema_version:2,evidence_type:$evidence_type,status:$status,repository:$repo,
			 pr_number:$source_pr,source_pr:$source_pr,source_merge:$source_merge,
			 source_release_tag:$source_tag,source_release_tag_object:$source_tag_object,
			 source_release_commit:$source_commit,source_protected_pr:$protected_pr,
			 source_protected_pr_head:$protected_head,
			 source_protected_pr_merged_at:$protected_merged_at,
			 successor_pr:$successor_pr,successor_merge:$successor_merge,
			 release_tag:$release_tag,release_commit:$release_commit,
			 release_workflow_run:$release_run,recorded_at:$now}
		' >"${evidence_path}.tmp.$$" || return 1
		mv "${evidence_path}.tmp.$$" "$evidence_path" || return 1
	fi
	_full_loop_verify_successor_superseded_release_evidence \
		"$evidence_path" "$repo" "$source_pr" || return 1
	_full_loop_write_release_receipt "$repo" "$source_pr" \
		"$_FULL_LOOP_RELEASE_SUPERSEDED" || return 1
	_full_loop_update_superseded_cleanup_receipt "$repo" "$source_pr"
	return $?
}

_full_loop_release_require_successor_receipt() {
	local repo="$1" successor_pr="$2" release_tag="$3"
	local receipt="" status="" adoption="" authorization=""
	receipt=$(_full_loop_release_receipt_path "$repo" "$successor_pr") || return 1
	[[ -f "$receipt" ]] || {
		printf 'Cannot settle stale release: local published receipt for successor PR #%s (%s) is missing; reconcile the successor or run aidevops release adopt-published %s --tag %s in an interactive maintainer session.\n' \
			"$successor_pr" "$release_tag" "$successor_pr" "$release_tag" >&2
		return 1
	}
	IFS= read -r status <"$receipt" || return 1
	[[ "$status" == "$_FULL_LOOP_RELEASE_PUBLISHED" ]] || return 1
	adoption="${receipt%.status}.adoption.json"
	authorization="${receipt%.status}.adoption-authorization.json"
	if cmp -s "$receipt" <(printf 'published\ncross-host-adoption/v1\n') ||
		[[ -e "$adoption" || -L "$adoption" || -e "$authorization" || -L "$authorization" ]]; then
		_full_loop_release_verify_adoption_evidence "$repo" "$successor_pr" "$release_tag" || return 1
	fi
	return 0
}

_full_loop_release_finalize_stale_supersession() {
	local repo="$1"
	local requested_pr="$2"
	local source_tag="$3"
	local release_tag="$4"
	local source_json=""
	local source_merge=""
	local source_commit=""
	local source_run=""
	local source_run_rc=0
	local protected_source=""
	local release_json=""
	local successor_pr=""
	local successor_merge=""
	local release_commit=""
	local release_run=""

	source_json=$(_full_loop_release_source_json_from_tag "$source_tag") || return 1
	source_merge=$(jq -er --argjson requested "$requested_pr" '
		if .source_pr == $requested then .source_merge
		else .aggregated_sources[] | select(.pr == $requested) | .merge end
	' <<<"$source_json") || return 1
	[[ "$source_merge" =~ $_FULL_LOOP_SHA40_REGEX ]] || return 1
	source_commit=$(_full_loop_release_resolve_tag_commit "$source_tag") || return 1
	if _full_loop_release_verify_stale_publication_run \
		"$repo" "$source_tag" "$source_commit"; then
		source_run=$(jq -er --arg number_type "$_FULL_LOOP_RELEASE_JSON_NUMBER_TYPE" \
			'.id | select(type == $number_type and . > 0 and floor == .)' \
			<<<"$_FULL_LOOP_RELEASE_RUN_JSON") || return 1
	else
		_full_loop_release_find_workflow_run \
			"$repo" "$source_tag" "$source_commit" || source_run_rc=$?
		[[ "$source_run_rc" -eq 3 ]] || return 1
		_full_loop_release_verify_protected_source_provenance \
			"$repo" "$source_tag" || return 1
	fi

	_full_loop_release_reset_tag_worktree || return 1
	_full_loop_release_verify_tag_provenance "$repo" "$release_tag" || return 1
	release_json=$(_full_loop_release_source_json_from_tag "$release_tag") || return 1
	successor_pr=$(jq -er --arg number_type "$_FULL_LOOP_RELEASE_JSON_NUMBER_TYPE" \
		'.source_pr | select(type == $number_type and . > 0 and floor == .)' \
		<<<"$release_json") || return 1
	successor_merge=$(jq -er --arg string_type "$_FULL_LOOP_RELEASE_JSON_STRING_TYPE" \
		'.source_merge | select(type == $string_type)' \
		<<<"$release_json") || return 1
	[[ "$successor_merge" =~ $_FULL_LOOP_SHA40_REGEX && "$successor_pr" != "$requested_pr" ]] || return 1
	release_commit=$(_full_loop_release_resolve_tag_commit "$release_tag") || return 1
	[[ "$source_commit" != "$release_commit" ]] || return 1
	git -C "$REPO_ROOT" merge-base --is-ancestor "$source_commit" "$release_commit" \
		>/dev/null 2>&1 || return 1
	if [[ -z "$source_run" ]]; then
		_version_manager_verify_protected_release_supersession \
			"$repo" "$source_tag" "$release_commit" || return 1
		protected_source="$_VERSION_MANAGER_PROTECTED_SUPERSESSION_JSON"
		[[ -n "$protected_source" ]] || return 1
	fi
	_full_loop_release_inspect_remote "$repo" "$release_tag" || return 1
	release_run=$(jq -er --arg number_type "$_FULL_LOOP_RELEASE_JSON_NUMBER_TYPE" \
		'.id | select(type == $number_type and . > 0 and floor == .)' \
		<<<"$_FULL_LOOP_RELEASE_RUN_JSON") || return 1
	[[ -z "$source_run" || "$source_run" != "$release_run" ]] || return 1
	_full_loop_release_require_successor_receipt "$repo" "$successor_pr" "$release_tag" || return 1

	if [[ -n "$source_run" ]]; then
		_full_loop_write_successor_release_receipt "$repo" "$requested_pr" "$source_merge" \
			"$source_tag" "$source_commit" "$source_run" "$successor_pr" "$successor_merge" \
			"$release_tag" "$release_commit" "$release_run"
	else
		_full_loop_release_write_protected_successor_receipt \
			"$repo" "$requested_pr" "$source_merge" "$protected_source" \
			"$successor_pr" "$successor_merge" "$release_tag" "$release_commit" "$release_run"
	fi
	return $?
}

# Preserve deployment proof separately from the supersession disposition. Only
# the exact-tag post-release gate can attest the active bundle (manifest, stamp,
# sentinels and materialized source); ancestry alone must not write evidence.
#aidevops:trust-boundary
_full_loop_release_record_stale_deployment() {
	local repo="$1"
	local requested_pr="$2"
	local source_tag="$3"
	local evidence_path=""
	local active_sha=""
	local tag_commit=""
	local version_manager="${SCRIPT_DIR}/version-manager.sh"
	local manifest=""
	local now=""
	local evidence_status=""
	local verified_sha=""

	evidence_path=$(_full_loop_release_evidence_path "$repo" "$requested_pr" successor) || return 1
	[[ -f "$evidence_path" ]] || return 1
	_full_loop_verify_successor_superseded_release_evidence "$evidence_path" "$repo" "$requested_pr" || return 1
	tag_commit=$(_full_loop_release_resolve_tag_commit "$source_tag") || return 1
	evidence_status=$(jq -r '.deployment.status // empty' "$evidence_path") || return 1
	if [[ "$evidence_status" == "deployed" ]]; then
		verified_sha=$(jq -r '.deployment.active_sha // empty' "$evidence_path") || return 1
		[[ "$verified_sha" =~ $_FULL_LOOP_RELEASE_SHA_REGEX ]] || return 1
		jq -e --arg tag "$source_tag" --arg timestamp_regex "$_FULL_LOOP_RELEASE_TIMESTAMP_REGEX" \
			'.deployment.tag == $tag and (.deployment.verified_at | test($timestamp_regex))' \
			"$evidence_path" >/dev/null || return 1
		git -C "$REPO_ROOT" merge-base --is-ancestor "$tag_commit" "$verified_sha" 2>/dev/null
		return $?
	fi
	[[ -z "$evidence_status" ]] || return 1
	# shellcheck source=./runtime-bundle-verifier.sh
	source "${SCRIPT_DIR}/runtime-bundle-verifier.sh" || return 1
	_runtime_bundle_verify_active_link "$HOME/.aidevops/agents" || return 0
	manifest="$_AIDEVOPS_RUNTIME_VERIFY_ACTIVE_ROOT/.bundle-manifest"
	active_sha=$(_runtime_bundle_verify_manifest_value "$manifest" git_sha 2>/dev/null) || return 0
	[[ "$active_sha" =~ $_FULL_LOOP_RELEASE_SHA_REGEX ]] || return 0
	git -C "$REPO_ROOT" merge-base --is-ancestor "$tag_commit" "$active_sha" 2>/dev/null || return 0
	_full_loop_release_prepare_tag_worktree "$source_tag" || return 1
	[[ -f "$version_manager" ]] || return 1
	(
		cd "$_FULL_LOOP_RELEASE_PATH" || exit 1
		AIDEVOPS_RELEASE_INTENT_TRUSTED=1 AIDEVOPS_RELEASE_SQUASH_RECOVERY=1 \
			AIDEVOPS_RELEASE_LANE_SOURCE_PR="$requested_pr" AIDEVOPS_RELEASE_LANE_TAG="$source_tag" \
			AIDEVOPS_SYNC_REPO_ROOT="$_FULL_LOOP_RELEASE_PATH" \
			bash "$version_manager" post-release
	) || return 1
	_runtime_bundle_verify_active_link "$HOME/.aidevops/agents" || return 1
	manifest="$_AIDEVOPS_RUNTIME_VERIFY_ACTIVE_ROOT/.bundle-manifest"
	verified_sha=$(_runtime_bundle_verify_manifest_value "$manifest" git_sha 2>/dev/null) || return 1
	[[ "$verified_sha" == "$active_sha" ]] || return 1
	now=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || return 1
	jq --arg tag "$source_tag" --arg sha "$active_sha" --arg now "$now" \
		'.deployment={status:"deployed",tag:$tag,active_sha:$sha,verified_at:$now}' \
		"$evidence_path" >"${evidence_path}.tmp.$$" || return 1
	mv "${evidence_path}.tmp.$$" "$evidence_path" || return 1
	_full_loop_verify_successor_superseded_release_evidence "$evidence_path" "$repo" "$requested_pr"
}

_full_loop_release_reconcile_protected_state() {
	local repo="$1"
	local requested_pr="$2"
	local tag_name="$3"
	local mode="$4"
	local protected_rc=0
	# Public status stays read-only for the whole protected-state check (GH#41837).
	if [[ "$mode" != "$_FULL_LOOP_RELEASE_MODE_RECONCILE" ]]; then
		_FULL_LOOP_RELEASE_READ_ONLY=1
	fi
	_version_manager_reconcile_protected_release_tag "$repo" "$tag_name" "$mode" \
		"${_AIDEVOPS_RELEASE_LANE_JSON:-}" || protected_rc=$?
	_FULL_LOOP_RELEASE_READ_ONLY=0
	[[ "$protected_rc" -eq 0 ]] || return 1
	case "$_VERSION_MANAGER_PROTECTED_RELEASE_RESULT" in
	"$_VERSION_MANAGER_RELEASE_PR_MISSING")
		[[ "$mode" == "$_FULL_LOOP_RELEASE_MODE_RECONCILE" ]] || return 8
		_full_loop_release_queue_preserved_tag "$repo" "$requested_pr" "$tag_name"
		return $?
		;;
	pr-pending | tag-ready | tag-pushed) return 8 ;;
	remote-tag-present) return 0 ;;
	*) return 1 ;;
	esac
}

#aidevops:trust-boundary
# A protected PR is durable provenance, but it is not lane ownership. Verify the
# exact PR read-only before rotating a dead preparing lane through the existing
# preserved-tag CAS boundary.
_full_loop_release_recover_existing_protected_pr_lane() {
	local repo="$1"
	local requested_pr="$2"
	local tag_name="$3"
	local mode="$4"
	[[ "$mode" == "$_FULL_LOOP_RELEASE_MODE_RECONCILE" ]] || return 0
	release_lane_read "$repo" || return 1
	# GH#42742: explicit intent has been verified, but the publisher exited
	# before creating a PR. Bind the preserved-tag attempt to this lane revision.
	if [[ "$(jq -r '.phase' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")" == "$_FULL_LOOP_RELEASE_PHASE_COMMITTING" ]]; then
		[[ "$_AIDEVOPS_RELEASE_LANE_HEAD" =~ $_FULL_LOOP_RELEASE_SHA_REGEX ]] || return 1
		_full_loop_release_queue_preserved_tag "$repo" "$requested_pr" "$tag_name" "$_AIDEVOPS_RELEASE_LANE_HEAD"
		return $?
	fi
	if ! jq -e --argjson source_pr "$requested_pr" '
		.active == true and .source_pr == $source_pr and .phase == "preparing" and .tag == null
		and .terminal_receipt == null and .reservation_contract == "fenced-prepublication/v1"
		and .snapshot_manifest_bound == true
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null; then
		return 0
	fi
	_full_loop_release_verify_protected_source_provenance "$repo" "$tag_name" || return 1
	_version_manager_reconcile_protected_release_tag "$repo" "$tag_name" status || return 1
	case "$_VERSION_MANAGER_PROTECTED_RELEASE_RESULT" in
	pr-pending | tag-ready) ;;
	*) return 1 ;;
	esac
	_full_loop_release_claim_preserved_tag "$repo" "$requested_pr" "$tag_name"
}

_full_loop_release_not_requested_status() {
	local repo="$1"
	local requested_pr="$2"
	release_lane_read "$repo" || return 1
	if jq -e --argjson source_pr "$requested_pr" '
		.active == true and .source_pr == $source_pr and .terminal_receipt == null
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null; then
		printf 'release:queued source_pr=%s phase=%s tag=%s\n' "$requested_pr" \
			"$(jq -r '.phase' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")" \
			"$(jq -r '.tag // "pending"' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")"
		return 8
	fi
	printf 'release:not-requested already recorded for PR #%s\n' "$requested_pr"
	return 0
}

# Map a non-success remote inspection result to the read-only or dispatching action.
_full_loop_release_handle_inspect_rc() {
	local mode="$1"
	local repo="$2"
	local tag_name="$3"
	local inspect_rc="$4"
	case "$inspect_rc" in
	8) return 8 ;;
	1) return 1 ;;
	"$_FULL_LOOP_RELEASE_POSTFLIGHT_ABSENT_RC")
		[[ "$mode" != "$_FULL_LOOP_RELEASE_MODE_RECONCILE" ]] && return 8
		_full_loop_release_dispatch_postflight "$repo" "$tag_name"
		return $?
		;;
	"$_FULL_LOOP_RELEASE_POSTFLIGHT_FAILED_RC")
		printf 'Postflight for %s did not succeed; inspect the Postflight Verification run before reconciling again.\n' "$tag_name" >&2
		return 1
		;;
	3 | 4 | 5)
		[[ "$mode" == "status" ]] && return "$inspect_rc"
		_full_loop_release_dispatch_recovery "$repo" "$tag_name"
		return $?
		;;
	*) return 1 ;;
	esac
}

_full_loop_release_local_adoption_required() {
	local repo="$1" requested_pr="$2" tag_name="$3"
	release_lane_read "$repo" || return 1
	jq -e --argjson pr "$requested_pr" --arg tag "$tag_name" '
		.active == false and .phase == "terminal" and .terminal_receipt == "published"
		and .source_pr == $pr and .tag == $tag
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	printf 'RELEASE_LOCAL_ADOPTION_REQUIRED=1\naidevops release adopt-published %s --tag %s\n' "$requested_pr" "$tag_name"
	return 0
}

# Tag discovery for status/reconcile. Only reconcile may fetch or write refs;
# status stays read-only so it never mutates a canonical checkout.
_full_loop_release_find_tag_for_mode() {
	local mode="$1"
	local repo="$2"
	local requested_pr="$3"
	local find_rc=0

	if [[ "$mode" == "$_FULL_LOOP_RELEASE_MODE_RECONCILE" ]]; then
		_FULL_LOOP_RELEASE_READ_ONLY=0
	else
		_FULL_LOOP_RELEASE_READ_ONLY=1
	fi
	_full_loop_release_find_tag_for_pr "$repo" "$requested_pr" || find_rc=$?
	_FULL_LOOP_RELEASE_READ_ONLY=0
	return "$find_rc"
}
