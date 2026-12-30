#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Durable release-state discovery and recovery for full-loop publication.

[[ -n "${_FULL_LOOP_RELEASE_RECONCILE_LOADED:-}" ]] && return 0
_FULL_LOOP_RELEASE_RECONCILE_LOADED=1

if [[ -z "${SCRIPT_DIR:-}" ]]; then
	SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

_FULL_LOOP_RELEASE_FOUND_TAG=""
_FULL_LOOP_RELEASE_RUN_JSON=""
_FULL_LOOP_RELEASE_RUN_JOBS_JSON=""
_FULL_LOOP_RELEASE_NPM_VERSION=""
_FULL_LOOP_RELEASE_NPM_INTEGRITY=""
_FULL_LOOP_RELEASE_EVENT_PUSH="push"
_FULL_LOOP_RELEASE_EVENT_RECOVERY="workflow_dispatch"
_FULL_LOOP_RELEASE_JSON_ARRAY_TYPE="array"
_FULL_LOOP_RELEASE_JSON_NUMBER_TYPE="number"
_FULL_LOOP_RELEASE_JSON_OBJECT_TYPE="object"
_FULL_LOOP_RELEASE_STATUS_COMPLETED="completed"
_FULL_LOOP_RELEASE_CONCLUSION_FAILURE="failure"
_FULL_LOOP_RELEASE_CONCLUSION_SKIPPED="skipped"
_FULL_LOOP_RELEASE_CONCLUSION_SUCCESS="success"
_FULL_LOOP_RELEASE_JSON_STRING_TYPE="string"
_FULL_LOOP_RELEASE_MODE_RECONCILE="reconcile"
_FULL_LOOP_RELEASE_PHASE_REMOTE="remote-publication"
_FULL_LOOP_RELEASE_PHASE_COMMITTING="publication-committing"
_FULL_LOOP_RELEASE_PHASE_RECONCILE_REQUIRED="reconcile-required"
_FULL_LOOP_RELEASE_STEP_QUEUE_POSTFLIGHT="Queue exact-tag postflight"
_FULL_LOOP_RELEASE_STEP_DEFERRED_POSTFLIGHT="Record deferred postflight"
_FULL_LOOP_RELEASE_STEP_DEFERRED_GITHUB_RELEASE="Record deferred GitHub release"
# Correlated workflow_dispatch recoveries allowed while GitHub release creation
# keeps deferring on installation quota; at the 15-minute grace this spans the
# hourly quota window (GH#35565).
_FULL_LOOP_RELEASE_MAX_RECOVERY_RUNS=4
_FULL_LOOP_RELEASE_RECOVERY_RUN_COUNT=""
_FULL_LOOP_RELEASE_POSTFLIGHT_ABSENT_RC=6
_FULL_LOOP_RELEASE_POSTFLIGHT_FAILED_RC=9
_FULL_LOOP_RELEASE_PROVENANCE_PREDICATE="https://slsa.dev/provenance/v1"
_FULL_LOOP_RELEASE_TRUE="true"
_FULL_LOOP_RELEASE_SHA_REGEX='^[0-9a-f]{40}$'
_FULL_LOOP_RELEASE_VERSION_TAG_REGEX='^v[0-9]+\.[0-9]+\.[0-9]+$'
_FULL_LOOP_RELEASE_TIMESTAMP_REGEX='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'

# shellcheck source=./version-manager-protected-main.sh
source "${SCRIPT_DIR}/version-manager-protected-main.sh"
# shellcheck source=./full-loop-release-worktree-lib.sh
source "${SCRIPT_DIR}/full-loop-release-worktree-lib.sh"

# Explicit parent reloads must also restore lifecycle functions replaced by callers.
unset _FULL_LOOP_RELEASE_RECONCILE_LIFECYCLE_LOADED
# shellcheck source=./full-loop-release-reconcile-lifecycle.sh
# shellcheck disable=SC1091 # Sibling library resolved at runtime via SCRIPT_DIR
source "${SCRIPT_DIR}/full-loop-release-reconcile-lifecycle.sh"

_full_loop_release_epoch_seconds() {
	date +%s 2>/dev/null
	return $?
}

_full_loop_release_timing_start() {
	local phase="$1"
	local started_at=""

	started_at=$(_full_loop_release_epoch_seconds || true)
	[[ "$started_at" =~ ^[0-9]+$ ]] || started_at=0
	printf 'RELEASE_TIMING phase=%s state=start\n' "$phase" >&2
	printf '%s\n' "$started_at"
	return 0
}

_full_loop_release_timing_finish() {
	local phase="$1"
	local started_at="$2"
	local result="$3"
	local item_count="${4:-}"
	local finished_at=""
	local elapsed_seconds=0

	finished_at=$(_full_loop_release_epoch_seconds || true)
	if [[ "$started_at" =~ ^[0-9]+$ && "$finished_at" =~ ^[0-9]+$ &&
		"$finished_at" -ge "$started_at" ]]; then
		elapsed_seconds=$((finished_at - started_at))
	fi
	if [[ "$item_count" =~ ^[0-9]+$ ]]; then
		printf 'RELEASE_TIMING phase=%s state=finish elapsed_seconds=%s result=%s items=%s\n' \
			"$phase" "$elapsed_seconds" "$result" "$item_count" >&2
	else
		printf 'RELEASE_TIMING phase=%s state=finish elapsed_seconds=%s result=%s\n' \
			"$phase" "$elapsed_seconds" "$result" >&2
	fi
	return 0
}

_full_loop_release_tag_body() {
	local tag_name="$1"
	git -C "$REPO_ROOT" for-each-ref --format='%(contents)' "refs/tags/${tag_name}"
	return $?
}

_FULL_LOOP_RELEASE_VERIFIER=""
_FULL_LOOP_RELEASE_VERIFIER_TREE=""

# Create the verifier tree at the commit, or re-point a clean retained one.
# Args: $1=tree path, $2=origin/main commit
_full_loop_release_place_verifier_tree() {
	local tree_path="$1"
	local main_commit="$2"

	if [[ -e "$tree_path" ]]; then
		_full_loop_release_repoint_tag_worktree "$REPO_ROOT" "$tree_path" "$main_commit"
		return $?
	fi
	_full_loop_release_repo_in_cleanup_scope "$REPO_ROOT" "create release verifier worktree" || return 1
	worktree_create_registered "$REPO_ROOT" "$tree_path" "$main_commit" --detach >/dev/null 2>&1
	return $?
}

#aidevops:trust-boundary
# Select the provenance verifier from a detached worktree at exactly the freshly
# fetched origin/main, as release-run-new does, so a release that fixes the
# verifier can reconcile itself. The verifier is never taken from the tag being
# verified (the artifact must not vouch for itself). Falls back to the deployed
# runtime copy only when no control worktree can be prepared, and says so.
# Sets _FULL_LOOP_RELEASE_VERIFIER; _FULL_LOOP_RELEASE_VERIFIER_TREE is set only
# when a worktree needs removal afterwards.
_full_loop_release_select_verifier() {
	local worktree_base="${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME}/Git/_worktrees}"
	local tree_path="" main_commit="" checkout_commit=""
	local refresh_path="${_FULL_LOOP_RELEASE_PATH:-}"

	_FULL_LOOP_RELEASE_VERIFIER=""
	_FULL_LOOP_RELEASE_VERIFIER_TREE=""
	# The release-control name lets the existing stale-control reaper retire a
	# tree that lifecycle ownership kept past this process.
	tree_path="${worktree_base}/aidevops-release-control-verifier-$$"
	# The caller prepares a linked tag checkout first. Refresh through it, never
	# through REPO_ROOT, which may be the read-only canonical checkout on status.
	if [[ -n "$refresh_path" && -f "$refresh_path/.git" && -d "$worktree_base" ]] &&
		git -C "$refresh_path" fetch origin '+refs/heads/main:refs/remotes/origin/main' --quiet 2>/dev/null &&
		main_commit=$(git -C "$refresh_path" rev-parse --verify "refs/remotes/origin/main^{commit}" 2>/dev/null) &&
		[[ "$main_commit" =~ $_FULL_LOOP_RELEASE_SHA_REGEX ]] &&
		_full_loop_release_place_verifier_tree "$tree_path" "$main_commit"; then
		checkout_commit=$(git -C "$tree_path" rev-parse HEAD 2>/dev/null || true)
		if [[ "$checkout_commit" == "$main_commit" && -f "$tree_path/.git" &&
			-x "$tree_path/.agents/scripts/release-provenance-helper.sh" ]]; then
			_FULL_LOOP_RELEASE_VERIFIER="$tree_path/.agents/scripts/release-provenance-helper.sh"
			_FULL_LOOP_RELEASE_VERIFIER_TREE="$tree_path"
			printf 'release:verifier source=origin/main commit=%s\n' "$main_commit" >&2
			return 0
		fi
		_full_loop_release_remove_worktree "$tree_path" release-verifier-unverified >/dev/null 2>&1 || true
	fi
	printf 'release:verifier source=deployed-runtime (origin/main control worktree unavailable)\n' >&2
	[[ -x "${SCRIPT_DIR}/release-provenance-helper.sh" ]] || return 1
	_FULL_LOOP_RELEASE_VERIFIER="${SCRIPT_DIR}/release-provenance-helper.sh"
	return 0
}

# Args: $1=verifier subcommand, $2=repo slug, $3=version tag
_full_loop_release_run_verifier() {
	local subcommand="$1"
	local repo="$2"
	local tag_name="$3"
	local verify_rc=0

	_full_loop_release_prepare_tag_worktree "$tag_name" || return 1
	_full_loop_release_select_verifier || return 1
	(
		cd "$_FULL_LOOP_RELEASE_PATH" || exit 1
		# Read-only status must not fetch; the verifier then uses existing origin refs.
		AIDEVOPS_RELEASE_PROVENANCE_READ_ONLY="${_FULL_LOOP_RELEASE_READ_ONLY:-0}" \
			bash "$_FULL_LOOP_RELEASE_VERIFIER" "$subcommand" --tag "$tag_name" --repo "$repo" >/dev/null
	) || verify_rc=$?
	if [[ -n "$_FULL_LOOP_RELEASE_VERIFIER_TREE" ]]; then
		_full_loop_release_remove_worktree "$_FULL_LOOP_RELEASE_VERIFIER_TREE" release-verifier-done >/dev/null 2>&1 || true
	fi
	_FULL_LOOP_RELEASE_VERIFIER_TREE=""
	return "$verify_rc"
}

_full_loop_release_verify_tag_provenance() {
	local repo="$1"
	local tag_name="$2"

	_full_loop_release_run_verifier verify "$repo" "$tag_name"
	return $?
}

_full_loop_release_verify_protected_source_provenance() {
	local repo="$1"
	local tag_name="$2"

	_full_loop_release_run_verifier verify-local-source "$repo" "$tag_name"
	return $?
}

_full_loop_release_verify_candidate_tag_provenance() {
	local repo="$1"
	local tag_name="$2"
	local protected_state_rc=0

	_version_manager_classify_remote_tag "$tag_name" || return 1
	case "$_VERSION_MANAGER_REMOTE_TAG_STATE" in
	"$_VERSION_MANAGER_TAG_STATE_MATCHING")
		_full_loop_release_verify_tag_provenance "$repo" "$tag_name"
		return $?
		;;
	"$_VERSION_MANAGER_TAG_STATE_ABSENT")
		_full_loop_release_verify_protected_source_provenance "$repo" "$tag_name" || return 1
		_version_manager_reconcile_protected_release_tag "$repo" "$tag_name" status \
			>/dev/null || protected_state_rc=$?
		[[ "$protected_state_rc" -eq 0 ]] || return 1
		case "$_VERSION_MANAGER_PROTECTED_RELEASE_RESULT" in
		pr-pending | tag-ready | "$_VERSION_MANAGER_RELEASE_PR_MISSING") return 0 ;;
		remote-tag-present)
			_full_loop_release_verify_tag_provenance "$repo" "$tag_name"
			return $?
			;;
		esac
		;;
	esac
	return 1
}

# GH#34433: every deferred claim names its reason and the next command instead
# of returning a silent 75.
_full_loop_release_preserved_claim_deferred() {
	local source_pr="$1"
	local reason="$2"
	printf 'Preserved-tag recovery for PR #%s not claimed: %s\n' "$source_pr" "$reason" >&2
	printf 'Inspect: aidevops release status %s; retry: aidevops release reconcile %s\n' \
		"$source_pr" "$source_pr" >&2
	return 0
}

# GH#42742: verify-local-source checks provenance, not local signer trust.
# Verify the object itself and bind its header and snapshot range to the lane.
#aidevops:trust-boundary
_full_loop_release_verify_interrupted_snapshot() {
	local tag="$1"
	local source_json="$2"
	local object="$_VERSION_MANAGER_LOCAL_TAG_OBJECT" commit="$_VERSION_MANAGER_LOCAL_TAG_COMMIT"
	local header="" base_tag="" base_object=""
	jq -e --argjson source "$source_json" --arg sha "$_FULL_LOOP_RELEASE_SHA_REGEX" '
		$source.mode == "snapshot" and $source.source_merge == .snapshot_sha
		and $source.snapshot_base == .snapshot_base and (.snapshot_base | test($sha))
		and (.snapshot_base_object | test($sha))
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	base_tag=$(jq -er '.snapshot_base_tag' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	[[ "$base_tag" =~ $_FULL_LOOP_RELEASE_VERSION_TAG_REGEX ]] || return 1
	base_object=$(git -C "$REPO_ROOT" rev-parse --verify "refs/tags/$base_tag") || return 1
	[[ "$base_object" == "$(jq -er '.snapshot_base_object' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")" ]] || return 1
	[[ "$(git -C "$REPO_ROOT" rev-parse "${base_object}^{commit}")" == "$(jq -er '.snapshot_base' <<<"$source_json")" ]] || return 1
	git -C "$REPO_ROOT" verify-tag "$object" >/dev/null 2>&1 || return 1
	header=$(git -C "$REPO_ROOT" cat-file tag "$object" | sed -n '1,3p') || return 1
	[[ "$header" == "$(printf 'object %s\ntype commit\ntag %s' "$commit" "$tag")" ]] || return 1
	[[ "$(git -C "$REPO_ROOT" rev-parse --verify "refs/tags/$tag")" == "$object" ]] || return 1
	return 0
}

# GH#43378: only a failed, fenced direct snapshot with exact local evidence
# may use the signed commit itself as the initial protected head pin.
#aidevops:trust-boundary
_full_loop_release_verify_staged_failure() {
	local repo="$1"
	local source_pr="$2"
	local tag="$3"
	local snapshot="$4"
	local evidence="" release_type="" normalized=""
	evidence=$(_full_loop_release_evidence_path "$repo" "$source_pr" failure) || return 1
	[[ -f "$evidence" && ! -L "$evidence" ]] || return 1
	release_type=$(jq -er --arg tag "$tag" 'select(.attempted_tag == $tag) | .release_type' "$evidence") || return 1
	normalized=$(_full_loop_recovery_resolve_failed_prepublication_evidence \
		"$repo" "$source_pr" "$snapshot" "$release_type") || return 1
	jq -e --argjson pr "$source_pr" --arg sha "$snapshot" --arg tag "$tag" \
		'.source_pr == $pr and .source_merge == $sha and .attempted_tag == $tag' \
		<<<"$normalized" >/dev/null || return 1
	return 0
}

# GH#42742: the publisher may die after pushing its merge but before staging
# the signed tag. Parent topology alone does not prove a clean merge tree.
#aidevops:trust-boundary
_full_loop_release_interrupted_head() {
	local repo="$1"
	local tag="$2"
	local snapshot="$3"
	local release_commit="$4"
	local prior_head="${5:-}"
	local require_stage="${6:-false}"
	local branch="" head="" staging="" empty="" tree="" expected=""
	[[ "$tag" == "$(_full_loop_release_latest_tag)" ]] || return 1
	branch=$(_version_manager_protected_release_branch_name "${tag#v}") || return 1
	staging=$(git -C "$REPO_ROOT" ls-remote origin "refs/aidevops/release-tags/$tag") || return 1
	[[ "$require_stage" == false || (-n "$staging" && "$prior_head" == "$release_commit") ]] || return 1
	if [[ -n "$staging" ]]; then
		# A retry needs an existing pin or the verified failed snapshot's direct commit.
		[[ "$prior_head" =~ $_FULL_LOOP_RELEASE_SHA_REGEX ]] || return 1
		_version_manager_build_staged_tag_envelope "$_VERSION_MANAGER_LOCAL_TAG_OBJECT" "$release_commit" || return 1
		[[ "$staging" == "$_VERSION_MANAGER_STAGED_TAG_ENVELOPE"$'\t'"refs/aidevops/release-tags/$tag" ]] || return 1
	fi
	empty=$(gh api --method GET "repos/${repo}/pulls" -f state=all -f "head=${repo%%/*}:$branch" \
		--jq 'type == "array" and length == 0') || return 1
	[[ "$empty" == "$_FULL_LOOP_RELEASE_TRUE" ]] || return 1
	_version_manager_remote_branch_head "$branch" || return 1
	head="$_VERSION_MANAGER_PROTECTED_RELEASE_HEAD"
	# GH#42808: the publisher can also die after local signing and before any
	# push. With no prior pin, and staging ref, PR and branch all proven absent,
	# report "nothing pushed" (empty head) so the normal protected PR path runs.
	if [[ -z "$head" && -z "$prior_head" && -z "$staging" ]]; then
		printf '\n'
		return 0
	fi
	[[ "$head" =~ $_FULL_LOOP_RELEASE_SHA_REGEX ]] || return 1
	[[ -z "$prior_head" || "$prior_head" == "$head" ]] || return 1
	_version_manager_fetch_recovery_branch "$branch" || return 1
	[[ "$head" == "$(git -C "$REPO_ROOT" rev-parse "refs/remotes/origin/$branch")" ]] || return 1
	_version_manager_verify_recovery_head "$head" "$release_commit" "$snapshot" origin/main || return 1
	if [[ "$head" != "$release_commit" ]]; then
		tree=$(git -C "$REPO_ROOT" rev-parse "${head}^{tree}") || return 1
		expected=$(git -C "$REPO_ROOT" merge-tree --write-tree "${head}^1" "$release_commit") || return 1
		[[ "$tree" == "$expected" ]] || return 1
	fi
	printf '%s\n' "$head"
	return 0
}

#aidevops:trust-boundary
_full_loop_release_verify_preserved_owner() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local observation="" executor_state="" owner_pid="" release_path="" permission=""
	observation=$(_release_lane_executor_observe "$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	executor_state=$(jq -r '.state // "unknown"' <<<"$observation" 2>/dev/null) || executor_state="unreadable"
	if [[ "$executor_state" != "dead" ]]; then
		_full_loop_release_preserved_claim_deferred "$source_pr" \
			"previous release executor is ${executor_state}, not proven dead"
		return 75
	fi
	owner_pid=$(jq -er '.executor.pid | select(type == "number" and . > 0 and floor == .)' \
		<<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	# Only a previously recovered lane belongs to a reconciliation worktree.
	release_path="${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME}/Git/_worktrees}/aidevops-release-${source_pr}-${owner_pid}"
	if [[ "$(jq -r '.phase' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")" == "$_FULL_LOOP_RELEASE_PHASE_REMOTE" ]]; then
		release_path="${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME}/Git/_worktrees}/aidevops-release-reconcile-${tag_name#v}-${owner_pid}"
	fi
	if ! _full_loop_recovery_process_uses_path "$release_path"; then
		_full_loop_release_preserved_claim_deferred "$source_pr" \
			"cannot prove no live process still uses ${release_path}"
		return 75
	fi
	permission=$(gh api "repos/${repo}" \
		--jq '.permissions.push == true or .permissions.maintain == true or .permissions.admin == true') || return 1
	if [[ "$permission" != "$_FULL_LOOP_RELEASE_TRUE" ]]; then
		_full_loop_release_preserved_claim_deferred "$source_pr" \
			"GitHub credentials lack push, maintain or admin permission on ${repo}"
		return 75
	fi
	return 0
}

#aidevops:trust-boundary
# A signed candidate is not publication authority. Claim only its exact modern
# snapshot lane, after proving the old local executor and descendants are gone.
# GH#34433: a version-manager failure after local signing moves the lane from
# preparing to reconcile-required without a tag. That state is still
# pre-publication, so it is claimable under exactly the same proofs. A
# same-source reclaim removes the fenced contract; as in dead-preparing
# recovery, accept only lineage verified back to a fenced reservation.
_full_loop_release_claim_preserved_tag() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local expected_head="${4:-}"
	local expected_sources="" source_json="" snapshot="" release_parent=""
	local lane_head="" state_json="" token=""
	local lane_summary="" reclaim_evidence="" reclaim_rc=0
	local interrupted_head="" phase="" require_stage=false
	release_lane_read "$repo" || return 1
	lane_head="$_AIDEVOPS_RELEASE_LANE_HEAD"
	[[ -z "$expected_head" || "$expected_head" == "$lane_head" ]] || return 1
	_version_manager_local_tag_identity "$tag_name" || return 1
	reclaim_evidence=$(_release_lane_resolve_reclaim_evidence "$repo") || reclaim_rc=$?
	case "$reclaim_rc" in
	0) [[ -n "$reclaim_evidence" ]] || reclaim_evidence="null" ;;
	3)
		_full_loop_release_preserved_claim_deferred "$source_pr" \
			"lane has neither the fenced reservation contract nor verified reclaim lineage"
		return 75
		;;
	*) return 1 ;;
	esac
	if ! jq -e --argjson pr "$source_pr" --arg tag "$tag_name" \
		--arg phase "$_FULL_LOOP_RELEASE_PHASE_REMOTE" \
		--arg committing "$_FULL_LOOP_RELEASE_PHASE_COMMITTING" --arg repo "$repo" \
		--arg reconcile "$_FULL_LOOP_RELEASE_PHASE_RECONCILE_REQUIRED" \
		--arg object "$_VERSION_MANAGER_LOCAL_TAG_OBJECT" \
		--arg commit "$_VERSION_MANAGER_LOCAL_TAG_COMMIT" \
		--argjson reclaim "$reclaim_evidence" '
		.active == true and .source_pr == $pr and .terminal_receipt == null
		and (.reservation_contract == "fenced-prepublication/v1" or $reclaim != null)
		and .snapshot_manifest_bound == true
		and (.aggregate_recovery // null) == null and (.aggregate_successor // null) == null
		and (.reserved_authorization_refresh // null) == null
		and (.prepublication_recovery // null) == null
		and (((.phase == "preparing" or .phase == $reconcile) and .tag == null)
			or ((.phase == $committing or .phase == $reconcile) and .repository == $repo
				and .reservation_contract == "fenced-prepublication/v1"
				and .preparing_contract == "fenced-preparing/v1"
				and .tag == $tag and .intended_tag == $tag
				and .preserved_tag_recovery == null)
			or (.phase == $phase and .tag == $tag
				and .preserved_tag_recovery.tag_object == $object
				and .preserved_tag_recovery.release_commit == $commit))
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null; then
		lane_summary=$(jq -r '"source_pr=\(.source_pr // "none") phase=\(.phase // "unknown") tag=\(.tag // "pending")"' \
			<<<"$_AIDEVOPS_RELEASE_LANE_JSON" 2>/dev/null) || lane_summary="unreadable"
		_full_loop_release_preserved_claim_deferred "$source_pr" \
			"lane ${lane_summary} is not a claimable pre-publication state for ${tag_name}"
		return 75
	fi
	expected_sources=$(_full_loop_read_release_authorization "$repo" "$source_pr") || return 1
	[[ "$expected_sources" == "$(jq -er '.expected_sources' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")" ]] || return 1
	source_json=$(_full_loop_release_source_json_from_tag "$tag_name") || return 1
	_full_loop_recovery_source_matches_authorization "$expected_sources" "$source_json" || return 1
	snapshot=$(jq -er '.snapshot_sha' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	release_parent=$(git -C "$REPO_ROOT" rev-parse "${_VERSION_MANAGER_LOCAL_TAG_COMMIT}^") || return 1
	[[ "$snapshot" == "$release_parent" ]] || return 1
	_full_loop_release_verify_preserved_owner "$repo" "$source_pr" "$tag_name" || return $?
	_full_loop_recovery_verify_channels_absent "$repo" "$tag_name" || return 1
	interrupted_head=$(jq -er '.preserved_tag_recovery.protected_head // ""' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	phase=$(jq -er '.phase' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	require_stage=$(jq -r --arg failed "$_FULL_LOOP_RELEASE_PHASE_RECONCILE_REQUIRED" \
		'.phase == $failed and .tag != null' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	if [[ "$require_stage" == true ]]; then
		_full_loop_release_verify_staged_failure "$repo" "$source_pr" "$tag_name" "$snapshot" || return 1
		interrupted_head="$_VERSION_MANAGER_LOCAL_TAG_COMMIT"
	fi
	if [[ -n "$interrupted_head" || "$phase" == "$_FULL_LOOP_RELEASE_PHASE_COMMITTING" ]]; then
		_full_loop_release_verify_interrupted_snapshot "$tag_name" "$source_json" || return 1
		interrupted_head=$(_full_loop_release_interrupted_head "$repo" "$tag_name" "$snapshot" \
			"$_VERSION_MANAGER_LOCAL_TAG_COMMIT" "$interrupted_head" "$require_stage") || return 1
		# Empty only when nothing was pushed and no earlier claim pinned a head (GH#42808).
		[[ -z "$interrupted_head" || "$interrupted_head" =~ $_FULL_LOOP_RELEASE_SHA_REGEX ]] || return 1
	fi
	token=$(uuidgen) || return 1
	state_json=$(jq -c --arg token "$token" --arg tag "$tag_name" \
		--arg phase "$_FULL_LOOP_RELEASE_PHASE_REMOTE" \
		--arg head "$interrupted_head" \
		--arg object "$_VERSION_MANAGER_LOCAL_TAG_OBJECT" --arg commit "$_VERSION_MANAGER_LOCAL_TAG_COMMIT" \
		--arg owner "${_AIDEVOPS_RELEASE_LANE_OWNER_PREFIX}$$" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" --argjson executor "$(_release_lane_executor_capture)" \
		--argjson reclaim "$reclaim_evidence" '
		.executor as $previous_executor | .phase=$phase | .tag=$tag
		| .operation_token=$token | .owner=$owner | .executor=$executor | .updated_at=$now
		| .preserved_tag_recovery={tag_object:$object,release_commit:$commit,
			previous_executor:$previous_executor,claimed_at:$now}
		| if $head != "" then .preserved_tag_recovery.protected_head=$head end
		| if $reclaim == null then . else .preserved_tag_recovery.reservation_lineage=$reclaim end
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_release_lane_write "$repo" "$state_json" "$lane_head" || return $?
	_AIDEVOPS_RELEASE_LANE_TOKEN="$token"
	return 0
}

_full_loop_release_queue_preserved_tag() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local expected_head="${4:-}"
	_full_loop_release_verify_protected_source_provenance "$repo" "$tag_name" || return 1
	_full_loop_release_claim_preserved_tag "$repo" "$source_pr" "$tag_name" "$expected_head" || return $?
	# Bash uses dynamic scope: never shadow these with the queue's tag_object
	# and release_commit locals, which are re-resolved after claiming the lane.
	local -r claimed_tag_object="$_VERSION_MANAGER_LOCAL_TAG_OBJECT"
	local -r claimed_release_commit="$_VERSION_MANAGER_LOCAL_TAG_COMMIT"
	local -r claimed_lane_token="$_AIDEVOPS_RELEASE_LANE_TOKEN"
	(
		REPO_ROOT="$_FULL_LOOP_RELEASE_PATH"
		AIDEVOPS_VERSION_MANAGER_REPO_SLUG="$repo"
		#aidevops:trust-boundary
		# Existing protected-main mutation boundaries recheck this rotated token
		# and the immutable local tag, in addition to any aggregate fence.
		_version_manager_verify_preserved_lane_fence() {
			local pinned=""
			release_lane_read "$repo" || return 1
			jq -e --argjson pr "$source_pr" --arg token "$claimed_lane_token" --arg tag "$tag_name" \
				--arg object "$claimed_tag_object" --arg commit "$claimed_release_commit" \
				--arg phase "$_FULL_LOOP_RELEASE_PHASE_REMOTE" '
				.active == true and .source_pr == $pr and .phase == $phase
				and .operation_token == $token and .tag == $tag and .terminal_receipt == null
				and .preserved_tag_recovery.tag_object == $object
				and .preserved_tag_recovery.release_commit == $commit
			' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
			pinned=$(jq -r '.preserved_tag_recovery.protected_head // empty' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
			if [[ -n "$pinned" ]]; then
				[[ "$pinned" == "$_VERSION_MANAGER_PROTECTED_RELEASE_HEAD" ]] || return 1
				_version_manager_remote_branch_head "$_VERSION_MANAGER_PROTECTED_RELEASE_BRANCH" || return 1
				[[ "$pinned" == "$_VERSION_MANAGER_PROTECTED_RELEASE_HEAD" ]] || return 1
			fi
			_version_manager_local_tag_identity "$tag_name" || return 1
			[[ "$_VERSION_MANAGER_LOCAL_TAG_OBJECT" == "$claimed_tag_object" &&
				"$_VERSION_MANAGER_LOCAL_TAG_COMMIT" == "$claimed_release_commit" ]]
			return $?
		}
		_version_manager_queue_protected_main_release "${tag_name#v}"
	) || return 1
	return 8
}

_full_loop_release_raw_candidate_tags_for_pr() {
	local requested_pr="$1"
	local legacy_source_lookup="$2"
	local candidate_tag=""
	local tag_body=""
	local trailer=""
	local source_merge=""
	local legacy_source_marker=""
	local matched=0
	local pipeline_status=()

	[[ "$requested_pr" =~ ^[0-9]+$ ]] || return 1
	git -C "$REPO_ROOT" for-each-ref --sort=-version:refname \
		--format='%(refname:short)%00%(contents)%00' 'refs/tags/v[0-9]*.[0-9]*.[0-9]*' |
		while IFS= read -r -d '' candidate_tag && IFS= read -r -d '' tag_body; do
			candidate_tag="${candidate_tag#$'\n'}"
			[[ -n "$candidate_tag" ]] || continue
			matched=0
			source_merge=""
			while IFS= read -r trailer; do
				case "$trailer" in
				"Aidevops-Source-PR: ${requested_pr}" | "Aidevops-Aggregated-Source: ${requested_pr}@"*)
					matched=1
					;;
				"Aidevops-Source-Merge: "*)
					source_merge="${trailer#Aidevops-Source-Merge: }"
					;;
				esac
			done <<<"$tag_body"
			if [[ "$matched" -eq 0 && -n "$source_merge" ]]; then
				legacy_source_marker=",${source_merge},"
				[[ "$legacy_source_lookup" == *"$legacy_source_marker"* ]] && matched=1
			fi
			if [[ "$matched" -eq 1 ]]; then
				printf '%s\n' "$candidate_tag"
			fi
			true
		done
	pipeline_status=("${PIPESTATUS[@]}")
	[[ "${pipeline_status[0]}" -eq 0 && "${pipeline_status[1]}" -eq 0 ]] || return 1
	return 0
}

_full_loop_release_candidate_tags_for_pr() {
	local requested_pr="$1"
	local ref_format='%(refname:short)%1f'
	local trailer_index=""
	local legacy_source_merges=""
	local legacy_source_lookup=""
	local candidate_tag=""
	local source_prs=""
	local source_merge=""
	local aggregated_sources=""
	local direct_marker=",${requested_pr},"
	local aggregate_marker=",${requested_pr}@"
	local legacy_source_marker=""
	local emitted=0

	[[ "$requested_pr" =~ ^[0-9]+$ ]] || return 1
	ref_format+='%(trailers:key=Aidevops-Source-PR,valueonly,separator=%x2C)%1f'
	ref_format+='%(trailers:key=Aidevops-Source-Merge,valueonly,separator=%x2C)%1f'
	ref_format+='%(trailers:key=Aidevops-Aggregated-Source,valueonly,separator=%x2C)'
	trailer_index=$(git -C "$REPO_ROOT" for-each-ref --sort=-version:refname \
		--format="$ref_format" 'refs/tags/v[0-9]*.[0-9]*.[0-9]*') || return 1
	legacy_source_merges=$(git -C "$REPO_ROOT" log --all --fixed-strings \
		--grep="Aidevops-Release-Aggregates: ${requested_pr}@" --format='%H') || return 1
	legacy_source_lookup=",${legacy_source_merges//$'\n'/,},"

	while IFS=$'\x1f' read -r candidate_tag source_prs source_merge aggregated_sources; do
		[[ -n "$candidate_tag" ]] || continue
		if [[ ",${source_prs}," == *"$direct_marker"* ]] ||
			[[ ",${aggregated_sources}," == *"$aggregate_marker"* ]]; then
			printf '%s\n' "$candidate_tag"
			emitted=1
			continue
		fi
		legacy_source_marker=",${source_merge},"
		if [[ -n "$source_merge" && "$legacy_source_lookup" == *"$legacy_source_marker"* ]]; then
			printf '%s\n' "$candidate_tag"
			emitted=1
		fi
	done <<<"$trailer_index"
	if [[ "$emitted" -eq 0 ]]; then
		# Some signed annotated tags do not expose parsed custom trailers through
		# `for-each-ref %(trailers:...)` even though their raw tag body is valid and
		# `_full_loop_release_source_json_from_tag` can verify it. Build one raw-body
		# index and emit only tags with an exact direct, aggregate, or legacy source
		# marker. The caller still reconstructs and verifies every emitted candidate,
		# while no-match lookups avoid reconstructing every historical release.
		_full_loop_release_raw_candidate_tags_for_pr "$requested_pr" "$legacy_source_lookup" || return 1
	fi
	return 0
}

#aidevops:trust-boundary
# Discovery may adopt an object, never publish it. The caller still verifies the
# signed source manifest and the protected PR's exact-head/main ancestry.
_full_loop_release_recover_lane_tag() {
	local repo="$1"
	local requested_pr="$2"
	local tag_name="" tag_ref="" branch_name="" body="" tag_object="" release_commit=""
	local fetched_object="" fetched_commit="" staging_ref="" api_tag="" lane_rc=0
	local marker_regex='<!-- aidevops:release-provenance tag=(v[0-9]+\.[0-9]+\.[0-9]+) tag-object=([0-9a-f]{40}) release-commit=([0-9a-f]{40}) merge-method=merge -->'

	release_lane_read "$repo" || lane_rc=$?
	case "$lane_rc" in 0) ;; 2) return 0 ;; *) return 1 ;; esac
	if ! jq -e --argjson pr "$requested_pr" --arg phase "$_FULL_LOOP_RELEASE_PHASE_REMOTE" \
		--arg string "$_FULL_LOOP_RELEASE_JSON_STRING_TYPE" '
		.active == true and .source_pr == $pr and .phase == $phase
		and .terminal_receipt == null and (.tag | type == $string)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null; then
		return 0
	fi
	tag_name=$(jq -er '.tag' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	[[ "$tag_name" =~ $_FULL_LOOP_RELEASE_VERSION_TAG_REGEX ]] || return 1
	branch_name=$(_version_manager_protected_release_branch_name "${tag_name#v}") || return 1
	_version_manager_find_protected_release_pr "$repo" "$branch_name" || return 1
	[[ -n "$_VERSION_MANAGER_PROTECTED_PR_NUMBER" ]] || return 1
	_version_manager_verify_protected_pr_state \
		"$(jq -r '.state' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON")" \
		"$(jq -r '.merged_at // ""' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON")" || return 1
	[[ "$(jq -r '.state' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON")" == "closed" ]] || return 0
	body=$(jq -r '.body // ""' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	[[ "$body" =~ $marker_regex && "${BASH_REMATCH[1]}" == "$tag_name" ]] || return 1
	tag_object="${BASH_REMATCH[2]}"
	release_commit="${BASH_REMATCH[3]}"
	_version_manager_verify_protected_pr_identity "$repo" "$branch_name" "${tag_name#v}" \
		"$tag_object" "$release_commit" || return 1
	staging_ref=$(git -C "$REPO_ROOT" ls-remote origin "refs/aidevops/release-tags/${tag_name}") || return 1
	if [[ -n "$staging_ref" ]]; then
		git -C "$REPO_ROOT" fetch --no-tags origin "refs/aidevops/release-tags/${tag_name}" --quiet || return 1
		fetched_object=$(git -C "$REPO_ROOT" rev-parse FETCH_HEAD) || return 1
		# GH#34753: the ref holds a commit envelope carrying the raw tag bytes.
		_version_manager_decode_staged_tag "$fetched_object" || return 1
		fetched_object="$_VERSION_MANAGER_STAGED_TAG_OBJECT"
	else
		# Older protected PRs have no staging ref. GitHub retains the signed
		# payload; restore only bytes hashing to the PR's pinned object. Its
		# API verification verdict is NOT a substitute for local verify-tag.
		api_tag=$(gh api "repos/${repo}/git/tags/${tag_object}") || return 1
		jq -e --arg tag "$tag_name" --arg commit "$release_commit" \
			--arg string "$_FULL_LOOP_RELEASE_JSON_STRING_TYPE" '
			.tag == $tag and .object.sha == $commit and .object.type == "commit"
			and (.verification.payload | type == $string)
			and (.verification.signature | type == $string)
		' <<<"$api_tag" >/dev/null || return 1
		fetched_object=$(jq -j '.verification.payload + .verification.signature' <<<"$api_tag" |
			git -C "$REPO_ROOT" hash-object -t tag -w --stdin) || return 1
		[[ "$fetched_object" == "$tag_object" ]] || return 1
		git -C "$REPO_ROOT" fetch --no-tags origin main --quiet || return 1
	fi
	fetched_commit=$(git -C "$REPO_ROOT" rev-parse "${fetched_object}^{commit}") || return 1
	[[ "$fetched_object" == "$tag_object" && "$fetched_commit" == "$release_commit" ]] || return 1
	[[ "$(git -C "$REPO_ROOT" cat-file -t "$fetched_object")" == "tag" ]] || return 1
	# CAS creation refuses to replace any pre-existing local tag, including a
	# concurrent discovery result. All publication remains in the verifier path.
	printf -v tag_ref 'refs/tags/%s' "$tag_name"
	git -C "$REPO_ROOT" update-ref "$tag_ref" "$tag_object" \
		0000000000000000000000000000000000000000 || return 1
	printf '%s\n' "$tag_name"
	return 0
}

_full_loop_release_find_tag_for_pr() {
	local repo="$1"
	local requested_pr="$2"
	local candidate_tag=""
	local candidate_tags=""
	local tag_body=""
	local trailer=""
	local requested_present="false"
	local textually_matched=0
	local candidate_count=0
	local candidate_number=0
	local discovery_started=""
	local phase_started=""

	_FULL_LOOP_RELEASE_FOUND_TAG=""
	discovery_started=$(_full_loop_release_timing_start release-tag-discovery)
	phase_started=$(_full_loop_release_timing_start release-tag-fetch)
	if [[ "${_FULL_LOOP_RELEASE_READ_ONLY:-0}" == "1" ]]; then
		# Read-only status never mutates REPO_ROOT (canonical Git guard).
		printf 'RELEASE_TAG_FETCH=skipped (read-only status; run aidevops release reconcile %s to refresh tags)\n' "$requested_pr" >&2
		_full_loop_release_timing_finish release-tag-fetch "$phase_started" skipped
	elif ! git -C "$REPO_ROOT" fetch origin --tags --quiet; then
		_full_loop_release_timing_finish release-tag-fetch "$phase_started" failed
		_full_loop_release_timing_finish release-tag-discovery "$discovery_started" failed
		return 1
	else
		_full_loop_release_timing_finish release-tag-fetch "$phase_started" ok
	fi
	phase_started=$(_full_loop_release_timing_start release-tag-candidate-index)
	if ! candidate_tags=$(_full_loop_release_candidate_tags_for_pr "$requested_pr"); then
		_full_loop_release_timing_finish release-tag-candidate-index "$phase_started" failed
		_full_loop_release_timing_finish release-tag-discovery "$discovery_started" failed
		return 1
	fi
	if [[ -z "$candidate_tags" && "${_FULL_LOOP_RELEASE_READ_ONLY:-0}" != "1" ]]; then
		candidate_tags=$(_full_loop_release_recover_lane_tag "$repo" "$requested_pr") || return 1
	fi
	while IFS= read -r candidate_tag; do
		[[ -n "$candidate_tag" ]] && candidate_count=$((candidate_count + 1))
	done <<<"$candidate_tags"
	_full_loop_release_timing_finish release-tag-candidate-index "$phase_started" ok "$candidate_count"
	while IFS= read -r candidate_tag; do
		[[ -n "$candidate_tag" ]] || continue
		candidate_number=$((candidate_number + 1))
		phase_started=$(_full_loop_release_timing_start release-tag-candidate-body)
		if ! tag_body=$(_full_loop_release_tag_body "$candidate_tag"); then
			_full_loop_release_timing_finish release-tag-candidate-body "$phase_started" failed "$candidate_number"
			_full_loop_release_timing_finish release-tag-discovery "$discovery_started" failed "$candidate_count"
			return 1
		fi
		_full_loop_release_timing_finish release-tag-candidate-body "$phase_started" ok "$candidate_number"
		textually_matched=0
		while IFS= read -r trailer; do
			case "$trailer" in
			"Aidevops-Source-PR: ${requested_pr}" | "Aidevops-Aggregated-Source: ${requested_pr}@"*)
				textually_matched=1
				break
				;;
			esac
		done <<<"$tag_body"
		phase_started=$(_full_loop_release_timing_start release-tag-provenance-reconstruction)
		if ! source_json=$(_full_loop_release_source_json_from_tag "$candidate_tag"); then
			_full_loop_release_timing_finish release-tag-provenance-reconstruction "$phase_started" invalid "$candidate_number"
			if [[ "$textually_matched" -ne 0 ]]; then
				_full_loop_release_timing_finish release-tag-discovery "$discovery_started" failed "$candidate_count"
				return 1
			fi
			continue
		fi
		_full_loop_release_timing_finish release-tag-provenance-reconstruction "$phase_started" ok "$candidate_number"
		requested_present=$(jq -r --argjson requested "$requested_pr" \
			'([.source_pr] + [.aggregated_sources[].pr]) | any(. == $requested)' <<<"$source_json") || {
			_full_loop_release_timing_finish release-tag-discovery "$discovery_started" failed "$candidate_count"
			return 1
		}
		if [[ "$textually_matched" -eq 1 && "$requested_present" != "$_FULL_LOOP_RELEASE_TRUE" ]]; then
			_full_loop_release_timing_finish release-tag-discovery "$discovery_started" failed "$candidate_count"
			return 1
		fi
		[[ "$requested_present" == "$_FULL_LOOP_RELEASE_TRUE" ]] || continue
		phase_started=$(_full_loop_release_timing_start release-tag-signature-verification)
		if ! _full_loop_release_verify_candidate_tag_provenance "$repo" "$candidate_tag"; then
			_full_loop_release_timing_finish release-tag-signature-verification "$phase_started" failed "$candidate_number"
			_full_loop_release_timing_finish release-tag-discovery "$discovery_started" failed "$candidate_count"
			return 1
		fi
		_full_loop_release_timing_finish release-tag-signature-verification "$phase_started" ok "$candidate_number"
		_FULL_LOOP_RELEASE_FOUND_TAG="$candidate_tag"
		_full_loop_release_timing_finish release-tag-discovery "$discovery_started" found "$candidate_count"
		return 0
	done <<<"$candidate_tags"
	_full_loop_release_timing_finish release-tag-discovery "$discovery_started" not-found "$candidate_count"
	return 2
}

_full_loop_release_latest_tag() {
	local latest_tag=""
	while IFS= read -r latest_tag; do
		[[ -n "$latest_tag" ]] || continue
		printf '%s\n' "$latest_tag"
		return 0
	done < <(git -C "$REPO_ROOT" tag --list 'v[0-9]*.[0-9]*.[0-9]*' --sort=-version:refname)
	return 1
}

_full_loop_release_source_merge_trailer_values() {
	local source_merge="$1"
	local trailer_key="$2"
	local commit_message=""
	local parsed_trailers=""

	commit_message=$(git -C "$REPO_ROOT" log -1 --format='%B' "$source_merge" 2>/dev/null) || return 1
	parsed_trailers=$(git -C "$REPO_ROOT" interpret-trailers --parse <<<"$commit_message") || return 1
	awk -v prefix="${trailer_key}: " \
		'index($0, prefix) == 1 { print substr($0, length(prefix) + 1) }' \
		<<<"$parsed_trailers"
	return $?
}

_full_loop_release_manifest_json_from_source_merge() {
	local source_pr="$1"
	local source_merge="$2"
	local manifest_pr=""
	local manifest_entries=""
	local aggregate_payload=""
	local aggregate_pr=""
	local aggregate_merge=""
	local aggregates_json="[]"

	manifest_pr=$(_full_loop_release_source_merge_trailer_values \
		"$source_merge" "Aidevops-Release-Aggregator-PR") || return 1
	manifest_entries=$(_full_loop_release_source_merge_trailer_values \
		"$source_merge" "Aidevops-Release-Aggregates") || return 1
	if [[ -z "$manifest_pr" && -z "$manifest_entries" ]]; then
		printf '[]\n'
		return 0
	fi
	[[ "$manifest_pr" == "$source_pr" && -n "$manifest_entries" ]] || return 1
	while IFS= read -r aggregate_payload; do
		[[ -n "$aggregate_payload" ]] || continue
		aggregate_pr="${aggregate_payload%%@*}"
		aggregate_merge="${aggregate_payload#*@}"
		[[ "$aggregate_payload" == *@* && "$aggregate_pr" =~ ^[0-9]+$ && "$aggregate_merge" =~ $_FULL_LOOP_SHA40_REGEX ]] || return 1
		[[ "$aggregate_pr" != "$source_pr" ]] || return 1
		if jq -e --argjson pr "$aggregate_pr" 'any(.[]; .pr == $pr)' <<<"$aggregates_json" >/dev/null; then
			return 1
		fi
		aggregates_json=$(jq -cn --argjson pr "$aggregate_pr" --arg merge "$aggregate_merge" \
			--argjson existing "$aggregates_json" '$existing + [{pr:$pr,merge:$merge}]') || return 1
	done <<<"$manifest_entries"
	printf '%s\n' "$aggregates_json"
	return 0
}

_full_loop_release_source_json_from_tag() {
	local tag_name="$1"
	local tag_body=""
	local trailer=""
	local source_pr=""
	local source_merge=""
	local aggregate_pr=""
	local aggregate_merge=""
	local aggregate_payload=""
	local aggregates_json="[]"
	local snapshot_base=""

	tag_body=$(_full_loop_release_tag_body "$tag_name") || return 1
	while IFS= read -r trailer; do
		case "$trailer" in
		"Aidevops-Source-PR: "*) source_pr="${trailer#Aidevops-Source-PR: }" ;;
		"Aidevops-Source-Merge: "*) source_merge="${trailer#Aidevops-Source-Merge: }" ;;
		"Aidevops-Snapshot-Base: "*)
			[[ -z "$snapshot_base" ]] || return 1
			snapshot_base="${trailer#Aidevops-Snapshot-Base: }"
			[[ "$snapshot_base" =~ $_FULL_LOOP_SHA40_REGEX ]] || return 1
			;;
		"Aidevops-Aggregated-Source: "*)
			aggregate_payload="${trailer#Aidevops-Aggregated-Source: }"
			aggregate_pr="${aggregate_payload%%@*}"
			aggregate_merge="${aggregate_payload#*@}"
			[[ "$aggregate_pr" =~ ^[0-9]+$ && "$aggregate_merge" =~ $_FULL_LOOP_SHA40_REGEX ]] || return 1
			if jq -e --argjson pr "$aggregate_pr" 'any(.[]; .pr == $pr)' <<<"$aggregates_json" >/dev/null; then
				return 1
			fi
			aggregates_json=$(jq -cn --argjson pr "$aggregate_pr" --arg merge "$aggregate_merge" \
				--argjson existing "$aggregates_json" '$existing + [{pr:$pr,merge:$merge}]') || return 1
			;;
		esac
	done <<<"$tag_body"
	[[ "$source_pr" =~ ^[0-9]+$ && "$source_merge" =~ $_FULL_LOOP_SHA40_REGEX ]] || return 1
	if [[ -z "$snapshot_base" ]] && jq -e --argjson source_pr "$source_pr" 'any(.[]; .pr == $source_pr)' <<<"$aggregates_json" >/dev/null; then
		return 1
	fi
	if [[ -n "$snapshot_base" ]]; then
		jq -e --argjson pr "$source_pr" --arg sha "$source_merge" \
			'any(.[]; .pr == $pr and .merge == $sha)' <<<"$aggregates_json" >/dev/null || return 1
	fi
	if [[ "$aggregates_json" == "[]" ]]; then
		aggregates_json=$(_full_loop_release_manifest_json_from_source_merge \
			"$source_pr" "$source_merge") || return 1
	fi
	jq -cn --argjson source_pr "$source_pr" --arg source_merge "$source_merge" \
		--argjson aggregated_sources "$aggregates_json" --arg snapshot_base "$snapshot_base" \
		'{source_pr:$source_pr,source_merge:$source_merge,aggregated_sources:$aggregated_sources}
		| if $snapshot_base != "" then . + {mode:"snapshot",snapshot_base:$snapshot_base} else . end'
	return $?
}

_full_loop_release_resolve_tag_expected_sources() {
	local repo="$1"
	local requested_pr="$2"
	local tag_name="$3"
	local expected_sources="$4"
	local resolver="${SCRIPT_DIR}/release-provenance-helper.sh"
	local authorization_json=""
	local resolver_args=(resolve-tag-expected-sources --tag "$tag_name" --source-pr "$requested_pr" --repo "$repo" --branch main)
	[[ -x "$resolver" ]] || return 1
	[[ -n "$expected_sources" ]] && resolver_args+=(--expected-sources "$expected_sources")
	_full_loop_release_prepare_tag_worktree "$tag_name" || return 1
	authorization_json=$(cd "$_FULL_LOOP_RELEASE_PATH" && bash "$resolver" "${resolver_args[@]}") || return 1
	jq -er '.expected_sources | sort_by(.pr) | map("\(.pr)@\(.merge)") | join(",")' <<<"$authorization_json"
	return $?
}

_full_loop_release_observed_sources_for_expected() {
	local tag_name="$1"
	local expected_sources="$2"
	local expected_json=""
	local observed_json=""
	local source_json=""
	expected_json=$(release_authorization_manifest_json "$expected_sources") || return 1
	source_json=$(_full_loop_release_source_json_from_tag "$tag_name") || return 1
	observed_json=$(release_authorization_observed_sources_json "$expected_json" "$source_json") || return 1
	jq -r 'map("\(.pr)@\(.merge)") | join(",")' <<<"$observed_json"
	return $?
}

_full_loop_release_record_authorization_gap() {
	local repo="$1"
	local requested_pr="$2"
	local tag_name="$3"
	local expected_sources="$4"
	local reason="$5"
	local observed_sources=""
	local tag_object=""
	local release_commit=""
	local tag_ref=""
	[[ "$requested_pr" =~ ^[0-9]+$ && "$tag_name" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	[[ -n "$expected_sources" && -n "$reason" ]] || return 1
	git -C "$REPO_ROOT" fetch origin --tags --quiet || return 1
	_full_loop_release_verify_tag_provenance "$repo" "$tag_name" || return 1
	expected_sources=$(_full_loop_release_resolve_tag_expected_sources \
		"$repo" "$requested_pr" "$tag_name" "$expected_sources") || return 1
	observed_sources=$(_full_loop_release_observed_sources_for_expected "$tag_name" "$expected_sources") || return 1
	if release_authorization_compare "$expected_sources" "$observed_sources"; then
		printf 'Cannot record authorization-gap evidence: expected and observed sources match for %s\n' "$tag_name" >&2
		return 1
	fi
	printf -v tag_ref 'refs/tags/%s' "$tag_name"
	tag_object=$(git -C "$REPO_ROOT" rev-parse "$tag_ref" 2>/dev/null) || return 1
	release_commit=$(git -C "$REPO_ROOT" rev-parse "${tag_ref}^{commit}" 2>/dev/null) || return 1
	_full_loop_persist_release_authorization "$repo" "$requested_pr" "$expected_sources" || return 1
	_full_loop_write_release_authorization_gap_evidence "$repo" "$requested_pr" "$expected_sources" \
		"$observed_sources" "$tag_object" "$release_commit" "$reason" || return 1
	printf 'release:authorization-gap tag=%s requested_pr=%s\n' "$tag_name" "$requested_pr"
	return 0
}

_full_loop_release_runs_payload_valid() {
	local runs_file="$1"
	[[ -f "$runs_file" ]] || return 1
	jq -es --arg array_type "$_FULL_LOOP_RELEASE_JSON_ARRAY_TYPE" \
		--arg object_type "$_FULL_LOOP_RELEASE_JSON_OBJECT_TYPE" '
		length > 0
		and all(.[]; type == $object_type and (.workflow_runs | type == $array_type))
	' "$runs_file" >/dev/null
	return $?
}

_full_loop_release_find_workflow_run() {
	local repo="$1"
	local tag_name="$2"
	local tag_commit="$3"
	local push_runs_file=""
	local recovery_runs_file=""
	local display_title="Publish ${tag_name}"
	local selection_mode="${4:-latest}"
	local selection_rc=0
	local selection_json=""
	[[ "$selection_mode" == "latest" || "$selection_mode" == "successful" ]] || return 1

	_FULL_LOOP_RELEASE_RUN_JSON=""
	_FULL_LOOP_RELEASE_RECOVERY_RUN_COUNT=""
	push_runs_file=$(mktemp) || return 1
	recovery_runs_file=$(mktemp) || {
		rm -f "$push_runs_file"
		return 1
	}
	if ! gh api --method GET "repos/${repo}/actions/workflows/publish-packages.yml/runs" \
		-f event=push -f head_sha="$tag_commit" -F per_page=100 --paginate >"$push_runs_file" 2>/dev/null ||
		! gh api --method GET "repos/${repo}/actions/workflows/publish-packages.yml/runs" \
			-f event=workflow_dispatch -F per_page=100 --paginate >"$recovery_runs_file" 2>/dev/null ||
		! _full_loop_release_runs_payload_valid "$push_runs_file" ||
		! _full_loop_release_runs_payload_valid "$recovery_runs_file"; then
		rm -f "$push_runs_file" "$recovery_runs_file"
		return 1
	fi
	selection_json=$(jq -cn --arg sha "$tag_commit" --arg tag "$tag_name" --arg title "$display_title" \
		--arg push_event "$_FULL_LOOP_RELEASE_EVENT_PUSH" \
		--arg recovery_event "$_FULL_LOOP_RELEASE_EVENT_RECOVERY" \
		--arg selection_mode "$selection_mode" --arg completed "$_FULL_LOOP_RELEASE_STATUS_COMPLETED" \
		--arg success "$_FULL_LOOP_RELEASE_CONCLUSION_SUCCESS" \
		--arg string_type "$_FULL_LOOP_RELEASE_JSON_STRING_TYPE" \
		--arg sha_regex "$_FULL_LOOP_RELEASE_SHA_REGEX" \
		--slurpfile push "$push_runs_file" --slurpfile recovery "$recovery_runs_file" '
		[($recovery[]?.workflow_runs[]?
			| select(.event == $recovery_event and .head_branch == "main"
				and ((.head_sha | type) == $string_type)
				and (.head_sha | test($sha_regex))
				and .display_title == ($title + " [" + $sha + "." + .head_sha + "]")))] as $recoveries
		| {recovery_count: ($recoveries | length),
		   selected: ([($push[]?.workflow_runs[]? | select(.event == $push_event and .head_branch == $tag and .head_sha == $sha))]
			+ $recoveries
			| if $selection_mode == "successful" then
				map(select(.status == $completed and .conclusion == $success))
			  else . end
			| sort_by(.created_at // "") | last)}
	') || selection_rc=$?
	rm -f "$push_runs_file" "$recovery_runs_file"
	[[ "$selection_rc" -eq 0 ]] || return 1
	_FULL_LOOP_RELEASE_RECOVERY_RUN_COUNT=$(jq -er '.recovery_count' <<<"$selection_json") || return 1
	_FULL_LOOP_RELEASE_RUN_JSON=$(jq -c '.selected // empty' <<<"$selection_json") || return 1
	[[ -n "$_FULL_LOOP_RELEASE_RUN_JSON" && "$_FULL_LOOP_RELEASE_RUN_JSON" != "null" ]] || return 3
	jq -e --arg string_type "$_FULL_LOOP_RELEASE_JSON_STRING_TYPE" \
		--arg sha_regex "$_FULL_LOOP_RELEASE_SHA_REGEX" \
		--arg number_type "$_FULL_LOOP_RELEASE_JSON_NUMBER_TYPE" \
		--arg completed "$_FULL_LOOP_RELEASE_STATUS_COMPLETED" \
		--arg push_event "$_FULL_LOOP_RELEASE_EVENT_PUSH" \
		--arg recovery_event "$_FULL_LOOP_RELEASE_EVENT_RECOVERY" '
		((.id | type) == $number_type)
		and (.event == $push_event or .event == $recovery_event)
		and ((.head_sha | type) == $string_type)
		and (.head_sha | test($sha_regex))
		and ((.status | type) == $string_type)
		and ((.status // "") | length > 0)
		and ((.created_at | type) == $string_type)
		and ((.created_at // "") | length > 0)
		and (if .status == $completed then
			((.conclusion | type) == $string_type) and ((.conclusion // "") | length > 0)
		else .conclusion == null or ((.conclusion | type) == $string_type) end)
	' <<<"$_FULL_LOOP_RELEASE_RUN_JSON" >/dev/null || return 1
	return 0
}

_full_loop_release_run_jobs_payload_valid() {
	local jobs_json="$1"
	jq -e --arg array_type "$_FULL_LOOP_RELEASE_JSON_ARRAY_TYPE" \
		--arg number_type "$_FULL_LOOP_RELEASE_JSON_NUMBER_TYPE" \
		--arg object_type "$_FULL_LOOP_RELEASE_JSON_OBJECT_TYPE" '
		type == $object_type and (.total_count | type == $number_type and . >= 0 and floor == .)
		and (.jobs | type == $array_type) and .total_count == (.jobs | length)
	' <<<"$jobs_json" >/dev/null
	return $?
}

_full_loop_release_fetch_run_jobs() {
	local repo="$1"
	local run_id="$2"
	local jobs_json=""
	[[ "$repo" == */* && "$run_id" =~ ^[0-9]+$ && "$run_id" -gt 0 ]] || return 1
	_FULL_LOOP_RELEASE_RUN_JOBS_JSON=""
	jobs_json=$(gh api --method GET "repos/${repo}/actions/runs/${run_id}/jobs" \
		-F per_page=100 2>/dev/null) || return 1
	_full_loop_release_run_jobs_payload_valid "$jobs_json" || return 1
	_FULL_LOOP_RELEASE_RUN_JOBS_JSON="$jobs_json"
	return 0
}

_full_loop_release_stale_publication_jobs_valid() {
	local jobs_json="$1"
	jq -e --arg array_type "$_FULL_LOOP_RELEASE_JSON_ARRAY_TYPE" \
		--arg number_type "$_FULL_LOOP_RELEASE_JSON_NUMBER_TYPE" \
		--arg completed "$_FULL_LOOP_RELEASE_STATUS_COMPLETED" \
		--arg failure "$_FULL_LOOP_RELEASE_CONCLUSION_FAILURE" \
		--arg skipped "$_FULL_LOOP_RELEASE_CONCLUSION_SKIPPED" \
		--arg success "$_FULL_LOOP_RELEASE_CONCLUSION_SUCCESS" \
		--arg queue_step "$_FULL_LOOP_RELEASE_STEP_QUEUE_POSTFLIGHT" '
		. as $payload
		| ($payload.jobs | length) == 1
		and ($payload.jobs[0] as $job
			| $job.name == "Publish GitHub, npm, and Homebrew"
			and $job.status == $completed and $job.conclusion == $failure
			and ($job.steps | type == $array_type and length > 0)
			and ([$job.steps[] | select(.name == $queue_step)] | length == 1)
			and ([$job.steps[] | select(.conclusion == $failure)] | length == 1)
			and (($job.steps | map(.number)) as $numbers
				| ($numbers | all(type == $number_type and . > 0 and floor == .))
				and ($numbers | length) == ($numbers | unique | length))
			and (($job.steps | map(select(.name == $queue_step))[0].number) as $queue_number
				| ([$job.steps[] | select(.name == "Checkout verified tag")] | length == 1)
				and ([$job.steps[] | select(.name == "Checkout verified tag" and .number < $queue_number and .status == $completed and .conclusion == $success)] | length == 1)
				and ([$job.steps[] | select(.name == "Verify immutable release provenance")] | length == 1)
				and ([$job.steps[] | select(.name == "Verify immutable release provenance" and .number < $queue_number and .status == $completed and .conclusion == $success)] | length == 1)
				and ([$job.steps[] | select(.name == "Create or reconcile GitHub release")] | length == 1)
				and ([$job.steps[] | select(.name == "Create or reconcile GitHub release" and .number < $queue_number and .status == $completed and .conclusion == $success)] | length == 1)
				and ([$job.steps[] | select(.name == "Verify npm publication")] | length == 1)
				and ([$job.steps[] | select(.name == "Verify npm publication" and .number < $queue_number and .status == $completed and .conclusion == $success)] | length == 1)
				and ([$job.steps[] | select(.name == "Verify Homebrew tap")] | length == 1)
				and ([$job.steps[] | select(.name == "Verify Homebrew tap" and .number < $queue_number and .status == $completed and .conclusion == $success)] | length == 1)
				and ($job.steps | all(
					.status == $completed
					and if .name == $queue_step then .conclusion == $failure
					else (.conclusion == $success or .conclusion == $skipped) end))))
	' <<<"$jobs_json" >/dev/null
	return $?
}

_full_loop_release_verify_stale_publication_run() {
	local repo="$1"
	local tag_name="$2"
	local tag_commit="$3"
	local run_id=""
	local run_status=""
	local run_conclusion=""
	_full_loop_release_find_workflow_run "$repo" "$tag_name" "$tag_commit" || return 1
	run_id=$(jq -er --arg number_type "$_FULL_LOOP_RELEASE_JSON_NUMBER_TYPE" \
		'.id | select(type == $number_type and . > 0 and floor == .)' \
		<<<"$_FULL_LOOP_RELEASE_RUN_JSON") || return 1
	run_status=$(jq -er --arg string_type "$_FULL_LOOP_RELEASE_JSON_STRING_TYPE" \
		'.status | select(type == $string_type)' \
		<<<"$_FULL_LOOP_RELEASE_RUN_JSON") || return 1
	run_conclusion=$(jq -er --arg string_type "$_FULL_LOOP_RELEASE_JSON_STRING_TYPE" \
		'.conclusion | select(type == $string_type)' \
		<<<"$_FULL_LOOP_RELEASE_RUN_JSON") || return 1
	[[ "$run_status" == "$_FULL_LOOP_RELEASE_STATUS_COMPLETED" ]] || return 1
	if [[ "$run_conclusion" == "$_FULL_LOOP_RELEASE_CONCLUSION_SUCCESS" ]]; then
		return 0
	fi
	[[ "$run_conclusion" == "$_FULL_LOOP_RELEASE_CONCLUSION_FAILURE" ]] || return 1
	_full_loop_release_fetch_run_jobs "$repo" "$run_id" || return 1
	_full_loop_release_stale_publication_jobs_valid "$_FULL_LOOP_RELEASE_RUN_JOBS_JSON"
	return $?
}

_full_loop_release_sha256_stream() {
	local digest=""
	if command -v sha256sum >/dev/null 2>&1; then
		digest=$(sha256sum | awk '{print $1}') || return 1
	elif command -v shasum >/dev/null 2>&1; then
		digest=$(shasum -a 256 | awk '{print $1}') || return 1
	else
		return 1
	fi
	[[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 1
	printf '%s\n' "$digest"
	return 0
}

# Print which release channel is still pending so a silent reconcile exit 8
# is diagnosable. Informational only; never changes exit codes.
_full_loop_release_channel_pending() {
	local channel="$1"
	printf 'CHANNEL_PENDING=%s\n' "$channel"
	return 0
}

_full_loop_release_verify_npm_provenance() {
	local repo="$1"
	local tag_name="$2"
	local version="$3"
	local npm_metadata=""
	local npm_version=""
	local npm_integrity=""
	local npm_shasum=""
	local audit_dir=""
	local audit_json=""
	local provenance_payload=""
	local expected_digest=""
	local audit_rc=0

	_FULL_LOOP_RELEASE_NPM_VERSION=""
	_FULL_LOOP_RELEASE_NPM_INTEGRITY=""
	command -v npm >/dev/null 2>&1 || { _full_loop_release_channel_pending npm-metadata; return 1; }
	command -v node >/dev/null 2>&1 || { _full_loop_release_channel_pending npm-metadata; return 1; }
	npm_metadata=$(npm view "aidevops@${version}" version dist --json 2>/dev/null) || { _full_loop_release_channel_pending npm-metadata; return 1; }
	npm_version=$(jq -er --arg string_type "$_FULL_LOOP_RELEASE_JSON_STRING_TYPE" \
		'.version | select(type == $string_type)' <<<"$npm_metadata") || { _full_loop_release_channel_pending npm-metadata; return 1; }
	npm_integrity=$(jq -er --arg string_type "$_FULL_LOOP_RELEASE_JSON_STRING_TYPE" \
		'.dist.integrity | select(type == $string_type)' <<<"$npm_metadata") || { _full_loop_release_channel_pending npm-metadata; return 1; }
	npm_shasum=$(jq -er --arg string_type "$_FULL_LOOP_RELEASE_JSON_STRING_TYPE" \
		'.dist.shasum | select(type == $string_type)' <<<"$npm_metadata") || { _full_loop_release_channel_pending npm-metadata; return 1; }
	[[ "$npm_version" == "$version" ]] || { _full_loop_release_channel_pending npm-metadata; return 1; }
	[[ "$npm_integrity" =~ ^sha512-[A-Za-z0-9+/]+={0,2}$ ]] || { _full_loop_release_channel_pending npm-metadata; return 1; }
	[[ "$npm_shasum" =~ ^[0-9a-f]{40}$ ]] || { _full_loop_release_channel_pending npm-metadata; return 1; }
	jq -e --arg provenance_predicate "$_FULL_LOOP_RELEASE_PROVENANCE_PREDICATE" \
		--arg string_type "$_FULL_LOOP_RELEASE_JSON_STRING_TYPE" '
		.dist.attestations.provenance.predicateType == $provenance_predicate
		and ((.dist.attestations.url // "") | type == $string_type and length > 0)
	' <<<"$npm_metadata" >/dev/null || { _full_loop_release_channel_pending npm-provenance; return 1; }
	expected_digest=$(node -e \
		'process.stdout.write(Buffer.from(process.argv[1], "base64").toString("hex"))' \
		"${npm_integrity#sha512-}") || { _full_loop_release_channel_pending npm-metadata; return 1; }
	[[ "$expected_digest" =~ ^[0-9a-f]{128}$ ]] || { _full_loop_release_channel_pending npm-metadata; return 1; }

	audit_dir=$(mktemp -d "${TMPDIR:-/tmp}/aidevops-npm-provenance.XXXXXX") || { _full_loop_release_channel_pending npm-provenance; return 1; }
	(
		_FULL_LOOP_RELEASE_AUDIT_DIR="$audit_dir"
		trap 'command rm -rf -- "$_FULL_LOOP_RELEASE_AUDIT_DIR"' EXIT
		npm install --prefix "$audit_dir" --ignore-scripts --no-audit --no-fund --save-exact \
			"aidevops@${version}" >/dev/null 2>&1 || { _full_loop_release_channel_pending npm-provenance; exit 1; }
		audit_json=$(npm --prefix "$audit_dir" audit signatures \
			--json --include-attestations 2>/dev/null) || { _full_loop_release_channel_pending npm-provenance; exit 1; }
		if ! jq -e --arg array_type "$_FULL_LOOP_RELEASE_JSON_ARRAY_TYPE" --arg object_type 'object' '
			type == $object_type and (.invalid | type == $array_type)
			and (.missing | type == $array_type) and (.verified | type == $array_type)
			and all(.verified[]; type == $object_type and (.attestationBundles | type == $array_type))
		' <<<"$audit_json" >/dev/null 2>&1; then
			printf 'release: npm audit output lacks verified-attestation capability or is malformed (npm %s); use an npm version that supports --include-attestations JSON output\n' "$(npm --version 2>/dev/null || printf 'unknown')" >&2
			exit 2
		fi
		jq -e --arg version "$version" \
			--arg array_type "$_FULL_LOOP_RELEASE_JSON_ARRAY_TYPE" \
			--arg provenance_predicate "$_FULL_LOOP_RELEASE_PROVENANCE_PREDICATE" '
		(.invalid | type == $array_type and length == 0)
		and (.missing | type == $array_type and length == 0)
		and ([.verified[]
			| select(.name == "aidevops" and .version == $version)
			| select(.attestations.provenance.predicateType == $provenance_predicate)
			| .attestationBundles[]
			| select(.predicateType == $provenance_predicate)
		] | length == 1)
	' <<<"$audit_json" >/dev/null || { _full_loop_release_channel_pending npm-provenance; exit 1; }
		provenance_payload=$(jq -er --arg version "$version" \
			--arg provenance_predicate "$_FULL_LOOP_RELEASE_PROVENANCE_PREDICATE" '
		[.verified[]
			| select(.name == "aidevops" and .version == $version)
			| .attestationBundles[]
			| select(.predicateType == $provenance_predicate)
			| .bundle.dsseEnvelope.payload
		] | if length == 1 then .[0] | @base64d else empty end
	' <<<"$audit_json") || { _full_loop_release_channel_pending npm-provenance; exit 1; }
		jq -e --arg subject "pkg:npm/aidevops@${version}" \
			--arg digest "$expected_digest" --arg repository "https://github.com/${repo}" \
			--arg tag_ref "refs/tags/${tag_name}" --arg recovery_ref "refs/heads/main" \
			--arg array_type "$_FULL_LOOP_RELEASE_JSON_ARRAY_TYPE" \
			--arg provenance_predicate "$_FULL_LOOP_RELEASE_PROVENANCE_PREDICATE" '
		._type == "https://in-toto.io/Statement/v1"
		and .predicateType == $provenance_predicate
		and (.subject | type == $array_type and length == 1)
		and .subject[0].name == $subject
		and .subject[0].digest.sha512 == $digest
		and .predicate.buildDefinition.buildType
			== "https://slsa-framework.github.io/github-actions-buildtypes/workflow/v1"
		and .predicate.buildDefinition.externalParameters.workflow.repository == $repository
		and .predicate.buildDefinition.externalParameters.workflow.path
			== ".github/workflows/publish-packages.yml"
		and (.predicate.buildDefinition.externalParameters.workflow.ref == $tag_ref
			or .predicate.buildDefinition.externalParameters.workflow.ref == $recovery_ref)
		and .predicate.runDetails.builder.id == "https://github.com/actions/runner/github-hosted"
	' <<<"$provenance_payload" >/dev/null || { _full_loop_release_channel_pending npm-provenance; exit 1; }
		exit 0
	) || audit_rc=$?
	[[ "$audit_rc" -eq 0 ]] || return "$audit_rc"
	_FULL_LOOP_RELEASE_NPM_VERSION="$npm_version"
	_FULL_LOOP_RELEASE_NPM_INTEGRITY="$npm_integrity"
	return 0
}

_full_loop_release_existing_command() {
	local mode="$1"
	local requested_pr="$2"
	local repo=""
	local tag_name=""
	local latest_tag=""
	local inspect_rc=0
	local receipt_path=""
	local receipt_status=""
	local source_json=""

	[[ "$mode" == "status" || "$mode" == "$_FULL_LOOP_RELEASE_MODE_RECONCILE" ]] || return 1
	[[ "$requested_pr" =~ ^[0-9]+$ ]] || return 1
	repo=$(_full_loop_resolve_repo "${AIDEVOPS_FULL_LOOP_REPO:-}") || return 1
	receipt_path=$(_full_loop_release_receipt_path "$repo" "$requested_pr") || return 1
	[[ -f "$receipt_path" ]] && IFS= read -r receipt_status <"$receipt_path" || true
	printf 'RELEASE_RECEIPT=%s\n' "${receipt_status:-missing}"
	case "$receipt_status" in
	"" | "$_FULL_LOOP_PHASE_FAILED" | "$_FULL_LOOP_RELEASE_PUBLISHED" | "$_FULL_LOOP_RELEASE_SUPERSEDED") ;;
	"$_FULL_LOOP_RELEASE_NOT_REQUESTED") ;;
	*)
		printf 'Cannot reconcile unknown release:%s evidence for PR #%s\n' "$receipt_status" "$requested_pr" >&2
		return 1
		;;
	esac
	if [[ "$receipt_status" == "$_FULL_LOOP_RELEASE_NOT_REQUESTED" && "$mode" != "$_FULL_LOOP_RELEASE_MODE_RECONCILE" ]]; then
		_full_loop_release_not_requested_status "$repo" "$requested_pr"
		return $?
	fi
	_full_loop_release_find_tag_for_mode "$mode" "$repo" "$requested_pr" || return $?
	tag_name="$_FULL_LOOP_RELEASE_FOUND_TAG"
	if [[ "$receipt_status" == "$_FULL_LOOP_RELEASE_NOT_REQUESTED" ]]; then
		source_json=$(_full_loop_release_source_json_from_tag "$tag_name") || return 1
		_full_loop_release_validate_explicit_reconciliation_intent \
			"$repo" "$requested_pr" "$source_json" || {
			printf 'Cannot reconcile release:not-requested without matching explicit publication intent for PR #%s\n' \
				"$requested_pr" >&2
			return 1
		}
		_full_loop_release_recover_existing_protected_pr_lane \
			"$repo" "$requested_pr" "$tag_name" "$mode" || return $?
		_full_loop_release_validate_published_reconciliation_intent \
			"$repo" "$requested_pr" "$tag_name" "$source_json" || {
			printf 'Cannot reconcile release:not-requested without matching explicit publication intent for PR #%s\n' \
				"$requested_pr" >&2
			return 1
		}
	fi
	latest_tag=$(_full_loop_release_latest_tag) || return 1
	if [[ "$tag_name" != "$latest_tag" ]]; then
		printf 'STALE_RELEASE_TAG=%s\nLATEST_RELEASE_TAG=%s\n' "$tag_name" "$latest_tag"
		if [[ "$receipt_status" == "$_FULL_LOOP_RELEASE_SUPERSEDED" ]]; then
			_full_loop_verify_superseded_release_receipt "$repo" "$requested_pr" || return 1
			if [[ "$mode" == "$_FULL_LOOP_RELEASE_MODE_RECONCILE" ]]; then
				_full_loop_release_record_stale_deployment "$repo" "$requested_pr" "$tag_name" || return 1
				_full_loop_update_superseded_cleanup_receipt "$repo" "$requested_pr" || return 1
			fi
			printf 'release:superseded already recorded for PR #%s\n' "$requested_pr"
			return 0
		fi
		[[ "$mode" == "$_FULL_LOOP_RELEASE_MODE_RECONCILE" ]] || return 1
		[[ -z "$receipt_status" || "$receipt_status" == "$_FULL_LOOP_PHASE_FAILED" ]] || return 1
		_full_loop_release_finalize_stale_supersession \
			"$repo" "$requested_pr" "$tag_name" "$latest_tag" || return 1
		_full_loop_release_record_stale_deployment "$repo" "$requested_pr" "$tag_name" || return 1
		printf 'release:superseded source_tag=%s successor_tag=%s\n' "$tag_name" "$latest_tag"
		return 0
	fi
	_full_loop_release_reconcile_protected_state "$repo" "$requested_pr" "$tag_name" "$mode" || return $?
	_full_loop_release_inspect_remote "$repo" "$tag_name" || inspect_rc=$?
	if [[ "$inspect_rc" -eq 0 ]]; then
		if [[ "$mode" == "$_FULL_LOOP_RELEASE_MODE_RECONCILE" ]]; then
			case "$receipt_status" in
			"$_FULL_LOOP_RELEASE_PUBLISHED")
				printf 'release:published already recorded for PR #%s\n' "$requested_pr"
				;;
			"$_FULL_LOOP_RELEASE_SUPERSEDED")
				_full_loop_verify_superseded_release_receipt "$repo" "$requested_pr" || return 1
				_full_loop_update_superseded_cleanup_receipt "$repo" "$requested_pr" || return 1
				printf 'release:superseded already recorded for PR #%s\n' "$requested_pr"
				;;
			*)
				if [[ -z "$receipt_status" ]] && _full_loop_release_local_adoption_required "$repo" "$requested_pr" "$tag_name"; then
					return 10
				fi
				_full_loop_release_finalize_reconciliation "$repo" "$requested_pr" "$tag_name" || return 1
				printf 'release:published tag=%s\n' "$tag_name"
				;;
			esac
		fi
		return 0
	fi
	_full_loop_release_handle_inspect_rc "$mode" "$repo" "$tag_name" "$inspect_rc"
	return $?
}
