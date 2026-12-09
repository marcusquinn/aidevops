#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Release aggregate recovery sub-library: aggregate preparation and reserved-lane authorization.
# Sourced by full-loop-release-aggregate-recovery.sh; see that file for the orchestrator.

# No include guard: the orchestrator guard covers loading, and re-sourcing the
# orchestrator must redefine these functions (tests rely on that).

# Exact-tip recovery runs the release checkout's own tooling. A pinned aggregate
# can predate pin support, so it runs the operator's installed tooling against
# the pinned checkout instead; the checkout still supplies every release input.
_full_loop_recovery_tool_dir() {
	if [[ -n "${_FULL_LOOP_AGGREGATE_RECOVERY_PIN:-}" ]]; then
		printf '%s\n' "$SCRIPT_DIR"
	else
		printf '%s\n' "$_FULL_LOOP_RELEASE_PATH/.agents/scripts"
	fi
	return 0
}

_full_loop_recovery_prepare_aggregate() {
	local repo="$1"
	local source_pr="$2"
	local expected_sources="$3"
	local worktree_base="${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME}/Git/_worktrees}"
	local resolver=""
	local checkout_ref="origin/main"
	local pin="${_FULL_LOOP_AGGREGATE_RECOVERY_PIN:-}"
	[[ -d "$worktree_base" ]] || return 1
	git -C "$REPO_ROOT" fetch origin main >/dev/null || return 1
	if [[ -n "$pin" ]]; then
		# A pinned aggregate stays valid while ordinary merges advance main,
		# never when main is rewritten past it (GH#34710).
		[[ "$pin" =~ $_FULL_LOOP_AGGREGATE_RECOVERY_SHA40_REGEX ]] || return 1
		git -C "$REPO_ROOT" merge-base --is-ancestor "$pin" origin/main || {
			printf 'Aggregate recovery refused: pinned commit %s is not in origin/main history\n' "$pin" >&2
			return 1
		}
		checkout_ref="$pin"
	fi
	local release_path="${worktree_base}/aidevops-release-aggregate-recovery-${source_pr}-$$"
	# GH#41921: bind recovery trees to this executor (the lane's `.executor` pid),
	# not the inherited interactive session.
	AIDEVOPS_WORKTREE_CREATE_OWNER_PID="$$" \
		worktree_create_registered "$REPO_ROOT" "$release_path" "$checkout_ref" --detach >/dev/null || return 1
	_FULL_LOOP_RELEASE_PATH="$release_path"
	trap 'cleanup_release_worktree' EXIT
	resolver="$(_full_loop_recovery_tool_dir)/release-provenance-helper.sh"
	# The provisional local tag may already be an ancestor of protected main.
	# Do not discover a snapshot baseline via that unpublished tag; validate the
	# reviewed exact-tip (or pinned) aggregate and its immutable manifest instead.
	_full_loop_resolve_requested_release_source "$repo" "$source_pr" "$_FULL_LOOP_RELEASE_PATH" \
		"$resolver" "$expected_sources" aggregate "$pin" || return 1
	[[ "$(jq -r '.mode' <<<"$_FULL_LOOP_RESOLVED_SOURCE_JSON")" == "aggregate" ]] || return 1
	_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED="$_FULL_LOOP_RESOLVED_EXPECTED_SOURCES"
	return 0
}

_full_loop_recovery_prepare_prepublication_source() {
	local repo="$1"
	local source_pr="$2"
	local expected_sources="$3"
	local worktree_base="${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME}/Git/_worktrees}"
	local resolver=""
	local resolved_mode=""
	local resolve_rc=0
	local previous_preserve_evidence="${_FULL_LOOP_PRESERVE_PREPUBLICATION_FAILURE_EVIDENCE:-false}"
	[[ -d "$worktree_base" ]] || return 1
	git -C "$REPO_ROOT" fetch origin main >/dev/null || return 1
	local release_path="${worktree_base}/aidevops-release-prepublication-recovery-${source_pr}-$$"
	# GH#41921: bind recovery trees to this executor (the lane's `.executor` pid).
	AIDEVOPS_WORKTREE_CREATE_OWNER_PID="$$" \
		worktree_create_registered "$REPO_ROOT" "$release_path" origin/main --detach >/dev/null || return 1
	_FULL_LOOP_RELEASE_PATH="$release_path"
	trap 'cleanup_release_worktree' EXIT
	resolver="$_FULL_LOOP_RELEASE_PATH/.agents/scripts/release-provenance-helper.sh"
	_FULL_LOOP_PRESERVE_PREPUBLICATION_FAILURE_EVIDENCE=true
	_full_loop_resolve_requested_release_source "$repo" "$source_pr" "$_FULL_LOOP_RELEASE_PATH" \
		"$resolver" "$expected_sources" || resolve_rc=$?
	_FULL_LOOP_PRESERVE_PREPUBLICATION_FAILURE_EVIDENCE="$previous_preserve_evidence"
	[[ "$resolve_rc" -eq 0 ]] || return "$resolve_rc"
	resolved_mode=$(jq -er '.mode' <<<"$_FULL_LOOP_RESOLVED_SOURCE_JSON") || return 1
	case "$resolved_mode" in direct | aggregate | snapshot) ;; *) return 1 ;; esac
	_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED="$_FULL_LOOP_RESOLVED_EXPECTED_SOURCES"
	return 0
}

_full_loop_recovery_process_uses_path() {
	local release_path="$1"
	local processes=""
	processes=$(ps -axo command= 2>/dev/null) || return 2
	[[ "$processes" != *"$release_path"* ]]
	return $?
}

# Publication/authorization probes run before this helper; the existing fenced
# recovery rechecks lane ownership afterwards. Never invent preservation evidence.
#aidevops:trust-boundary
_full_loop_recovery_restore_preparation() {
	local source_pr="$1"
	local owner_pid="$2"
	local release_path="$3"
	local snapshot="$4"
	local attempted_tag="$5"
	local worktree_base="${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME}/Git/_worktrees}"
	local registered=""
	local tag_rc=0
	_FULL_LOOP_RECOVERY_WORKTREE_RECONSTRUCTED=false
	[[ ! -L "$release_path" && "$release_path" == "$worktree_base/aidevops-release-${source_pr}-${owner_pid}" ]] || return 1
	if [[ -d "$release_path" ]]; then
		if _full_loop_recovery_preparation_owner_alive "$release_path"; then
			return 1
		fi
		return 0
	fi
	[[ ! -e "$release_path" && -d "$worktree_base" ]] || return 1
	[[ "$(_release_lane_executor_observe "$_AIDEVOPS_RELEASE_LANE_JSON" | jq -r '.state')" == "dead" ]] || return 1
	registered=$(git -C "$REPO_ROOT" worktree list --porcelain) || return 1
	if grep -Fxq "worktree $release_path" <<<"$registered"; then
		printf 'Missing release preparation still has a Git registration; refusing reconstruction.\n' >&2
		return 1
	fi
	git -C "$REPO_ROOT" show-ref --verify --quiet "refs/tags/${attempted_tag}" || tag_rc=$?
	[[ "$tag_rc" -eq 1 ]] || return 1
	mkdir "$release_path" || return 1
	# GH#41921: register the reconstructed preparation to the live recovery
	# executor ($$), not the dead recorded executor PID, while keeping owner_pid
	# for path and lane validation.
	if ! AIDEVOPS_WORKTREE_CREATE_RESERVED_PATH="$release_path" \
		AIDEVOPS_WORKTREE_CREATE_OWNER_PID="$$" \
		worktree_create_registered "$REPO_ROOT" "$release_path" "$snapshot" --detach >/dev/null; then
		rmdir "$release_path" 2>/dev/null || true
		return 1
	fi
	_FULL_LOOP_RECOVERY_WORKTREE_RECONSTRUCTED=true
	printf 'Reconstructed missing release preparation from its authorized snapshot; publication remains fenced.\n' >&2
	return 0
}

# GH#41921: a reconstruction can still fail closed while a prior lifetime owner
# is alive (the drain proof refuses a live owner). Name the true blocker
# path-free instead of a bare "could not be verified": the reason, whether the
# owner is the session or the executor, and how to clear it. Returns 0 only when
# a live owner was observed; otherwise returns 1 so the caller keeps its generic
# refusal.
#aidevops:trust-boundary
# Quietly probe whether a preparation path has a live registered owner.
# Prints the owner kind (session|executor) on stdout and returns 0 when alive.
_full_loop_recovery_preparation_owner_alive() {
	local release_path="$1"
	local owner_info=""
	local owner_pid=""
	local owner_kind="session"
	local lane_executor_pid="0"
	local registry_helper="${SCRIPT_DIR}/shared-worktree-registry.sh"
	if ! command -v check_worktree_owner >/dev/null 2>&1; then
		[[ -f "$registry_helper" ]] || return 1
		# shellcheck source=./shared-worktree-registry.sh
		source "$registry_helper" || return 1
	fi
	owner_info=$(check_worktree_owner "$release_path" 2>/dev/null) || return 1
	owner_pid="${owner_info%%|*}"
	[[ "$owner_pid" =~ ^[1-9][0-9]*$ ]] || return 1
	kill -0 "$owner_pid" 2>/dev/null || return 1
	lane_executor_pid=$(jq -r '.executor.pid // 0' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" 2>/dev/null) || lane_executor_pid=0
	[[ "$owner_pid" == "$lane_executor_pid" ]] && owner_kind="executor"
	printf '%s\n' "$owner_kind"
	return 0
}

_full_loop_recovery_preparation_owner_alive_diagnostic() {
	local release_path="$1"
	local owner_kind=""
	owner_kind=$(_full_loop_recovery_preparation_owner_alive "$release_path") || return 1
	printf 'Release preparation recovery refused: reason=preparation-owner-alive owner=%s; end or release the owning %s on the executor host, or retry once it exits.\n' \
		"$owner_kind" "$owner_kind" >&2
	return 0
}

# A preparing release runs entirely in an isolated detached worktree until its
# signed tag is pushed. A dead attempt can restart from the immutable snapshot
# only after both that worktree and all remote publication precursors are proven
# inert. Lookup failures are unknown and fail closed.
#aidevops:trust-boundary
_full_loop_recovery_dead_preparing() {
	local repo="$1"
	local source_pr="$2"
	local expected_sources="$3"
	local release_type="$4"
	local lane_sources=""
	local persisted_sources=""
	local snapshot=""
	local base_tag=""
	local attempted_tag=""
	local attempted_version=""
	local owner_pid=""
	local release_path=""
	local worktree_head=""
	local worktree_version=""
	local remote_refs=""
	local recovery_evidence=""
	local process_rc=0
	local permission=""
	local lane_read_rc=0
	release_lane_read "$repo" || lane_read_rc=$?
	case "$lane_read_rc" in
	0) ;;
	2) return 2 ;;
	*) return 1 ;;
	esac
	jq -e --argjson source_pr "$source_pr" --arg preparing "$_AIDEVOPS_RELEASE_LANE_PHASE_PREPARING" \
		'.active == true and .source_pr == $source_pr and .phase == $preparing' \
		<<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 2
	lane_sources=$(jq -er '.expected_sources' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	persisted_sources=$(_full_loop_read_release_authorization "$repo" "$source_pr") || return 1
	[[ "$expected_sources" == "$lane_sources" && "$persisted_sources" == "$lane_sources" ]] || return 1
	snapshot=$(jq -er '.snapshot_sha | select(test("^[0-9a-f]{40}$"))' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	base_tag=$(jq -er '.snapshot_base_tag | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))' \
		<<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	attempted_tag=$(_full_loop_release_expected_tag_at_commit "$snapshot" "$release_type") || return 1
	attempted_version="${attempted_tag#v}"
	owner_pid=$(jq -er '.executor.pid | select(type == "number" and . > 0 and floor == .)' \
		<<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	release_path=$(jq -r '.preparation.worktree // ""' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	if [[ -z "$release_path" ]]; then
		release_path="${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME}/Git/_worktrees}/aidevops-release-${source_pr}-${owner_pid}"
	fi
	case "$release_path" in
	"${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME}/Git/_worktrees}"/aidevops-release-"${source_pr}"-*) ;;
	*) return 1 ;;
	esac
	_full_loop_recovery_process_uses_path "$release_path" || process_rc=$?
	[[ "$process_rc" -eq 0 ]] || return 1
	permission=$(gh api "repos/${repo}" \
		--jq '.permissions.push == true or .permissions.maintain == true or .permissions.admin == true' 2>/dev/null) || return 1
	[[ "$permission" == "$_FULL_LOOP_RECOVERY_TRUE" ]] || return 1
	_full_loop_recovery_verify_channels_absent "$repo" "$attempted_tag" || return 1
	remote_refs=$(git -C "$REPO_ROOT" ls-remote --heads origin \
		"refs/heads/chore/release-${attempted_tag}-provenance") || return 1
	[[ -z "$remote_refs" ]] || return 1
	_full_loop_recovery_restore_preparation "$source_pr" "$owner_pid" "$release_path" "$snapshot" "$attempted_tag" || {
		# GH#41921: name a live prior owner instead of a bare refusal.
		if ! _full_loop_recovery_preparation_owner_alive_diagnostic "$release_path"; then
			printf 'Release preparation could not be verified or safely reconstructed; lane unchanged.\n' >&2
		fi
		return 1
	}
	worktree_head=$(git -C "$release_path" rev-parse HEAD 2>/dev/null) || return 1
	[[ "$worktree_head" == "$snapshot" ]] || return 1
	! git -C "$release_path" symbolic-ref -q HEAD >/dev/null 2>&1 || return 1
	! git -C "$release_path" show-ref --verify --quiet "refs/tags/${attempted_tag}" || return 1
	worktree_version=$(tr -d '[:space:]' <"$release_path/VERSION") || return 1
	[[ "v${worktree_version}" == "$base_tag" || "$worktree_version" == "$attempted_version" ]] || return 1
	recovery_evidence=$(jq -cn --arg tag "$attempted_tag" --arg expected "$lane_sources" \
		--arg head "$worktree_head" --arg path "$release_path" --arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
		--argjson reconstructed "$_FULL_LOOP_RECOVERY_WORKTREE_RECONSTRUCTED" \
		--arg absent "$_FULL_LOOP_RECOVERY_STATE_ABSENT" \
		'{type:"preparing-recovery/v1",attempted_tag:$tag,expected_sources:$expected,
		worktree_reconstructed:$reconstructed,
		worktree:$path,worktree_head:$head,worktree_state:"isolated",surviving_process:$absent,
		remote_tag:$absent,github_release:$absent,npm:$absent,homebrew:$absent,
		protected_branch:$absent,checked_at:$now}') || return 1
	release_lane_recover_dead_preparing "$repo" "$source_pr" "$lane_sources" "$attempted_tag" "$recovery_evidence"
	return $?
}

_full_loop_recovery_resolve_lane_authorization() {
	local lane_sources="$1"
	local reviewed_sources="$2"
	local lane_intent_json=""
	local reviewed_json=""
	lane_intent_json=$(release_authorization_intent_json "$lane_sources") || return 1
	reviewed_json=$(release_authorization_manifest_json "$reviewed_sources") || return 1
	jq -cern --argjson intent "$lane_intent_json" --argjson reviewed "$reviewed_json" '
		$intent | map(. as $candidate
			| ($reviewed | map(select(.pr == $candidate.pr))) as $matches
			| if (($matches | length) == 1
				and ($candidate.merge == null or $candidate.merge == $matches[0].merge))
				then $matches[0]
				else error("reserved lane intent does not match reviewed aggregate")
			  end)
		| map([.pr, .merge] | join("@")) | join(",")
	' 2>/dev/null
	return $?
}

_full_loop_recovery_normalize_failed_prepublication_sources() {
	local legacy_sources="$1"
	local normalized_sources=""
	normalized_sources=$(_full_loop_recovery_resolve_lane_authorization "$legacy_sources" \
		"$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED") || {
		_full_loop_recovery_failed_prepublication_refused \
			"legacy lane intent conflicts with the reviewed aggregate"
		return 1
	}
	printf '%s\n' "$normalized_sources"
	return 0
}

_full_loop_recovery_reserved_base_authorization() {
	local repo="$1"
	local source_pr="$2"
	local current_authorization="$3"
	local lane_sources="$4"
	local expected_sources="$5"
	local normalized_lane_sources=""
	local previous_record=""
	local previous_authorization=""
	normalized_lane_sources=$(_full_loop_recovery_resolve_lane_authorization \
		"$lane_sources" "$expected_sources") || return 1
	if [[ "$normalized_lane_sources" == "$current_authorization" ]]; then
		printf '%s\n' "$normalized_lane_sources"
		return 0
	fi
	[[ "$current_authorization" == "$expected_sources" ]] || return 1
	previous_record=$(_full_loop_read_release_authorization_recovery_snapshot \
		"$repo" "$source_pr") || return 1
	previous_authorization=$(_full_loop_recovery_record_authorization "$previous_record") || return 1
	[[ "$normalized_lane_sources" == "$previous_authorization" ]] || return 1
	printf '%s\n' "$previous_authorization"
	return 0
}

_full_loop_recovery_lane_has_prepublication_marker() {
	jq -e '((.prepublication_recovery // null) != null)' \
		<<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null
	return $?
}

_full_loop_recovery_lane_prepublication_sources() {
	jq -er --arg string_type "$_FULL_LOOP_AGGREGATE_RECOVERY_JSON_STRING_TYPE" '
		.prepublication_recovery.failed_expected_sources
		| select(type == $string_type and length > 0)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON"
	return $?
}

# GH#41643: before resolving persisted intent, replay a failure transition the
# parent lost (for example to a GitHub quota 403). Only this host's failure
# evidence can prove the child exited after the claim; without it, or on any
# mismatch, the claim stays reconcile-only and the normal flow refuses it.
#aidevops:trust-boundary
_full_loop_recovery_replay_lost_failure_transition() {
	local repo="$1"
	local source_pr="$2"
	local evidence_path=""
	local evidence_json=""
	local read_rc=0
	local replay_rc=0
	release_lane_read "$repo" || read_rc=$?
	case "$read_rc" in
	0) ;;
	2) return 0 ;;
	*) return "$read_rc" ;;
	esac
	jq -e --argjson pr "$source_pr" --arg committing "$_AIDEVOPS_RELEASE_LANE_PHASE_PUBLICATION_COMMIT" \
		'.active == true and .source_pr == $pr and .phase == $committing' \
		<<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 0
	evidence_path=$(_full_loop_release_evidence_path "$repo" "$source_pr" failure) || return 1
	if [[ ! -f "$evidence_path" ]] ||
		! evidence_json=$(jq -ce 'select(type == "object")' "$evidence_path" 2>/dev/null); then
		printf 'Lost failure transition not replayed for PR #%s: no readable failure evidence on this host; the claim stays reconcile-only\n' \
			"$source_pr" >&2
		return 0
	fi
	release_lane_replay_lost_failure_transition "$repo" "$source_pr" "$evidence_json" || replay_rc=$?
	case "$replay_rc" in
	0 | 3) ;;
	*) return "$replay_rc" ;;
	esac
	if [[ "$replay_rc" -eq 3 ]]; then
		printf 'Lost failure transition not replayed for PR #%s: lane, executor or evidence does not prove a failed exit after this claim\n' \
			"$source_pr" >&2
	fi
	return 0
}

_full_loop_recovery_lane_requires_prepublication_transaction() {
	local repo="$1"
	local source_pr="$2"
	local persisted_sources="$3"
	local read_rc=0
	local lane_sources=""
	local lane_prs=""
	local persisted_prs=""
	local phase=""
	release_lane_read "$repo" || read_rc=$?
	case "$read_rc" in
	2) return 1 ;;
	0) ;;
	*) return 2 ;;
	esac
	jq -e --argjson source_pr "$source_pr" '
		.active == true and .source_pr == $source_pr and ((.terminal_receipt // null) == null)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	phase=$(jq -er '.phase' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 2
	if [[ "$phase" == "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED_REFRESH" ]]; then
		return 0
	fi
	if [[ "$phase" == "$_FULL_LOOP_FAILED_PREPUBLICATION_PHASE" ]]; then
		jq -e --arg string_type "$_FULL_LOOP_AGGREGATE_RECOVERY_JSON_STRING_TYPE" \
			'(.expected_sources | type) == $string_type' \
			<<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
		# GH#41636: a fenced claim records its tag before version-manager runs.
		jq -e '.tag == null' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null ||
			release_lane_failed_fenced_claim_tag "$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
		lane_sources=$(jq -er '.expected_sources' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 2
		[[ "$lane_sources" == "$persisted_sources" ]]
		return $?
	fi
	jq -e --arg reserved "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" \
		--arg string_type "$_FULL_LOOP_AGGREGATE_RECOVERY_JSON_STRING_TYPE" \
		'.phase == $reserved and .tag == null and (.expected_sources | type) == $string_type' \
		<<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	lane_sources=$(jq -er '.expected_sources' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 2
	if _full_loop_recovery_lane_has_prepublication_marker; then
		[[ "$lane_sources" == "$persisted_sources" ]]
		return $?
	fi
	lane_prs=$(release_authorization_intent_json "$lane_sources" | jq -c 'map(.pr)') || return 2
	persisted_prs=$(release_authorization_intent_json "$persisted_sources" | jq -c 'map(.pr)') || return 2
	[[ "$lane_prs" != "$persisted_prs" ]]
	return $?
}

_full_loop_recovery_prepare_reserved_retry_source() {
	local repo="$1"
	local source_pr="$2"
	local expected_sources="$3"
	local retry_assertion="${4-$expected_sources}"
	local phase=""
	release_lane_read "$repo" || return 1
	phase=$(jq -er '.phase' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	if [[ "$phase" == "$_FULL_LOOP_FAILED_PREPUBLICATION_PHASE" ]] ||
		_full_loop_recovery_lane_has_prepublication_marker; then
		# Omission discovers the advanced snapshot; persisted authorization remains
		# a required subset in the fenced refresh transaction, not an exact assertion.
		_full_loop_recovery_prepare_prepublication_source "$repo" "$source_pr" "$retry_assertion" || {
			_full_loop_recovery_failed_prepublication_refused "reviewed retry source is neither a valid direct source nor aggregate"
			return 1
		}
	else
		_full_loop_recovery_prepare_aggregate "$repo" "$source_pr" "$expected_sources" || return 1
	fi
	return 0
}

#aidevops:trust-boundary
_full_loop_recovery_load_reserved_lane_state() {
	local repo="$1"
	local source_pr="$2"
	local current_authorization="$3"
	local release_type="$4"
	local phase=""
	local lane_sources=""
	local failed_sources=""
	local normalized_lane_sources=""
	local normalized_failed_sources=""
	local fenced_tag=""
	_FULL_LOOP_RESERVED_RECOVERY_PHASE=""
	_FULL_LOOP_RESERVED_RECOVERY_LANE_SOURCES=""
	_FULL_LOOP_RESERVED_RECOVERY_FAILED_SOURCES=""
	_FULL_LOOP_RESERVED_RECOVERY_FAILED_PREPUBLICATION="false"
	release_lane_read "$repo" || return 1
	fenced_tag=$(release_lane_failed_fenced_claim_tag "$_AIDEVOPS_RELEASE_LANE_JSON") || fenced_tag=""
	jq -e --argjson source_pr "$source_pr" --arg fenced_tag "$fenced_tag" \
		--arg string_type "$_FULL_LOOP_AGGREGATE_RECOVERY_JSON_STRING_TYPE" '
		.active == true and .source_pr == $source_pr
		and (.tag == null or ($fenced_tag != "" and .tag == $fenced_tag))
		and (.expected_sources | type) == $string_type and (.phase | type) == $string_type
		and ((.terminal_receipt // null) == null)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || {
		printf 'Reserved release lane is not eligible for legacy authorization normalization for PR #%s\n' "$source_pr" >&2
		return 1
	}
	phase=$(jq -er '.phase' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	case "$phase" in
	"$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED")
		lane_sources=$(jq -er '.expected_sources' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
		if _full_loop_recovery_lane_has_prepublication_marker; then
			normalized_lane_sources=$(_full_loop_recovery_normalize_failed_prepublication_sources \
				"$lane_sources") || return 1
			[[ "$normalized_lane_sources" == "$current_authorization" ]] || {
				printf 'Failed pre-publication release recovery refused: lane and persisted authorization differ\n' >&2
				return 1
			}
			failed_sources=$(_full_loop_recovery_lane_prepublication_sources) || return 1
			normalized_failed_sources=$(_full_loop_recovery_normalize_failed_prepublication_sources \
				"$failed_sources") || return 1
			_full_loop_recovery_validate_failed_prepublication_intent "$repo" "$source_pr" \
				"$normalized_failed_sources" "$release_type" || return 1
			_FULL_LOOP_RESERVED_RECOVERY_FAILED_PREPUBLICATION="$_FULL_LOOP_RECOVERY_TRUE"
		fi
		;;
	"$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED_REFRESH")
		[[ "$(jq -r '.expected_sources' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")" == "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" ]] || return 1
		lane_sources=$(jq -er '.reserved_authorization_refresh.previous_expected_sources' \
			<<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
		if _full_loop_recovery_lane_has_prepublication_marker; then
			failed_sources=$(_full_loop_recovery_lane_prepublication_sources) || return 1
			[[ "$lane_sources" == "$failed_sources" ]] || return 1
			normalized_failed_sources=$(_full_loop_recovery_normalize_failed_prepublication_sources \
				"$failed_sources") || return 1
			_full_loop_recovery_validate_failed_prepublication_intent "$repo" "$source_pr" \
				"$normalized_failed_sources" "$release_type" || return 1
			_FULL_LOOP_RESERVED_RECOVERY_FAILED_PREPUBLICATION="$_FULL_LOOP_RECOVERY_TRUE"
		fi
		;;
	"$_FULL_LOOP_FAILED_PREPUBLICATION_PHASE")
		lane_sources=$(jq -er '.expected_sources' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
		normalized_lane_sources=$(_full_loop_recovery_normalize_failed_prepublication_sources \
			"$lane_sources") || return 1
		[[ "$normalized_lane_sources" == "$current_authorization" ]] || {
			printf 'Failed pre-publication release recovery refused: lane and persisted authorization differ\n' >&2
			return 1
		}
		failed_sources="$lane_sources"
		normalized_failed_sources="$normalized_lane_sources"
		if [[ -n "$fenced_tag" &&
			"$(_release_lane_executor_observe "$_AIDEVOPS_RELEASE_LANE_JSON" | jq -r '.state')" != "dead" ]]; then
			_full_loop_recovery_failed_prepublication_refused "fenced claim executor is not proven dead on this host"
			return 1
		fi
		_full_loop_recovery_validate_failed_prepublication_intent "$repo" "$source_pr" \
			"$normalized_failed_sources" "$release_type" || return 1
		if [[ -n "$fenced_tag" ]]; then
			[[ "$fenced_tag" == "$_FULL_LOOP_FAILED_PREPUBLICATION_TAG" ]] || {
				_full_loop_recovery_failed_prepublication_refused "fenced claim tag differs from the failed attempt evidence"
				return 1
			}
			_full_loop_recovery_verify_fenced_claim_absent "$repo" "$fenced_tag" || {
				_full_loop_recovery_failed_prepublication_refused "fenced claim staging ref, provenance branch or PR is not proven absent"
				return 1
			}
		fi
		_FULL_LOOP_RESERVED_RECOVERY_FAILED_PREPUBLICATION="$_FULL_LOOP_RECOVERY_TRUE"
		;;
	*)
		printf 'Pre-publication release recovery refused: lane phase %s is not eligible\n' "$phase" >&2
		return 1
		;;
	esac
	_FULL_LOOP_RESERVED_RECOVERY_PHASE="$phase"
	_FULL_LOOP_RESERVED_RECOVERY_LANE_SOURCES="$lane_sources"
	_FULL_LOOP_RESERVED_RECOVERY_FAILED_SOURCES="$failed_sources"
	return 0
}

_full_loop_recovery_repin_prepublication_snapshot() {
	local repo="$1"
	local source_pr="$2"
	local expected_sources="$3"
	local resolved_mode=""
	local resolved_snapshot=""
	local resolved_base=""
	resolved_mode=$(jq -er '.mode' <<<"$_FULL_LOOP_RESOLVED_SOURCE_JSON") || return 1
	[[ "$resolved_mode" == "snapshot" ]] || return 0
	resolved_snapshot=$(jq -er --arg sha40 "$_FULL_LOOP_AGGREGATE_RECOVERY_SHA40_REGEX" \
		'.source_merge | select(test($sha40))' \
		<<<"$_FULL_LOOP_RESOLVED_SOURCE_JSON") || return 1
	resolved_base=$(jq -er --arg sha40 "$_FULL_LOOP_AGGREGATE_RECOVERY_SHA40_REGEX" \
		'.snapshot_base | select(test($sha40))' \
		<<<"$_FULL_LOOP_RESOLVED_SOURCE_JSON") || return 1
	release_lane_repin_recovered_snapshot "$repo" "$source_pr" "$expected_sources" \
		"$resolved_snapshot" "$resolved_base"
	return $?
}

# GH#41597: every refusal of a reserved or failed pre-publication retry must
# explain itself. The stage label is set before each step; the wrapper reports
# the stage of any failure that did not already print a more specific reason.
_FULL_LOOP_RECOVERY_RETRY_STEP=""

# GH#41597: read the retained lane phase so a failure that stopped before the
# stage label was set still names the command that applies. Prints the phase of
# this PR's active reservation; any read failure stays silent uncertainty.
_full_loop_recovery_retry_retained_phase() {
	local repo="$1"
	local source_pr="$2"
	local phase=""
	release_lane_read "$repo" >/dev/null 2>&1 || return 1
	jq -e --argjson source_pr "$source_pr" '.active == true and .source_pr == $source_pr' \
		<<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null 2>&1 || return 1
	phase=$(jq -er '.phase' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" 2>/dev/null) || return 1
	printf '%s\n' "$phase"
	return 0
}

_full_loop_recovery_expand_reserved_authorization() {
	local repo="$1"
	local source_pr="$2"
	local rc=0
	local retained_phase=""
	local hint=""
	_FULL_LOOP_RECOVERY_RETRY_STEP="validate reserved receipt, existing release tag"
	_full_loop_recovery_expand_reserved_authorization_run "$@" || rc=$?
	if [[ "$rc" -ne 0 ]]; then
		# A failure before the lane is loaded may leave no active reservation,
		# so fencing is only claimed for a lane that is still active.
		printf 'Reserved release retry for PR #%s stopped at step "%s" (exit %s); no publication was started. If the reserved lane is active, it stays fenced.\n' \
			"$source_pr" "$_FULL_LOOP_RECOVERY_RETRY_STEP" "$rc" >&2
		case "$_FULL_LOOP_RECOVERY_RETRY_STEP" in
		"expand the reserved lane authorization" | "expand the persisted release authorization" | "finish the reserved authorization migration")
			hint="refresh"
			;;
		*)
			retained_phase=$(_full_loop_recovery_retry_retained_phase "$repo" "$source_pr") || retained_phase=""
			case "$retained_phase" in
			"$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED_REFRESH") hint="refresh" ;;
			"$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED") hint="recover" ;;
			*) hint="status" ;;
			esac
			;;
		esac
		case "$hint" in
		refresh)
			# The lane may be in reserved-authorization-refresh, which recover-reservation rejects.
			printf 'The authorization migration is resumable: rerun the same authorized release command for PR #%s to finish it; recover-reservation does not apply to this phase.\n' \
				"$source_pr" >&2
			;;
		recover)
			printf 'If the lane cannot resume and its executor is dead, recover it without publication after the 5-minute grace: aidevops release recover-reservation %s\n' \
				"$source_pr" >&2
			;;
		*)
			printf 'The retained lane phase cannot be resumed automatically; inspect it before retrying: aidevops release status %s\n' \
				"$source_pr" >&2
			;;
		esac
	fi
	return "$rc"
}

_full_loop_recovery_expand_reserved_authorization_run() {
	local repo="$1"
	local source_pr="$2"
	local expected_sources="$3"
	local release_type="${4:-patch}"
	local retry_assertion="${5-$expected_sources}"
	local previous_auth=""
	local lane_sources=""
	local phase=""
	local current_auth=""
	local observed_auth=""
	local existing_tag_rc=0
	local failed_prepublication=false
	_FULL_LOOP_FAILED_PREPUBLICATION_SOURCE_PR=""
	_FULL_LOOP_FAILED_PREPUBLICATION_SOURCE_MERGE=""
	_FULL_LOOP_FAILED_PREPUBLICATION_TAG=""
	_FULL_LOOP_RESERVED_RECOVERY_FAILED_SOURCES=""
	_full_loop_recovery_validate_reserved_receipt "$repo" "$source_pr" || return 1
	_full_loop_release_find_tag_for_pr "$repo" "$source_pr" || existing_tag_rc=$?
	[[ "$existing_tag_rc" -eq 2 ]] || return 1
	_FULL_LOOP_RECOVERY_RETRY_STEP="resolve reviewed retry source (receipt and tag checks passed)"
	_full_loop_recovery_prepare_reserved_retry_source "$repo" "$source_pr" "$expected_sources" "$retry_assertion" || return 1
	_FULL_LOOP_RECOVERY_RETRY_STEP="validate release candidates"
	_full_loop_validate_release_candidates "$repo" "$_FULL_LOOP_RESOLVED_SOURCE_JSON" || return 1
	_full_loop_release_reset_tag_worktree || return 1
	_FULL_LOOP_RECOVERY_RETRY_STEP="read persisted release authorization"
	current_auth=$(_full_loop_read_release_authorization "$repo" "$source_pr") || return 1
	_FULL_LOOP_RECOVERY_RETRY_STEP="validate reserved lane and failure evidence"
	_full_loop_recovery_load_reserved_lane_state "$repo" "$source_pr" "$current_auth" \
		"$release_type" || return 1
	phase="$_FULL_LOOP_RESERVED_RECOVERY_PHASE"
	lane_sources="$_FULL_LOOP_RESERVED_RECOVERY_LANE_SOURCES"
	failed_prepublication="$_FULL_LOOP_RESERVED_RECOVERY_FAILED_PREPUBLICATION"
	previous_auth=$(_full_loop_recovery_reserved_base_authorization "$repo" "$source_pr" \
		"$current_auth" "$lane_sources" "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED") || {
		printf 'Reserved release lane authorization cannot be normalized against reviewed aggregate PR #%s\n' "$source_pr" >&2
		return 1
	}
	release_authorization_subset "$previous_auth" "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" || return 1
	if [[ "$phase" == "$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED" && "$failed_prepublication" != "$_FULL_LOOP_RECOVERY_TRUE" &&
		"$lane_sources" == "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" &&
		"$current_auth" == "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" ]]; then
		_AIDEVOPS_RELEASE_LANE_TOKEN=$(jq -er '.operation_token' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
		_AIDEVOPS_RELEASE_LANE_RESULT="adopted"
		printf 'Reserved release authorization already matches the reviewed aggregate for PR #%s\n' "$source_pr"
		return 0
	fi
	_FULL_LOOP_RECOVERY_RETRY_STEP="acquire the reserved lane"
	release_lane_acquire "$repo" "$source_pr" "$lane_sources" || return $?
	case "$_AIDEVOPS_RELEASE_LANE_RESULT" in acquired | adopted) ;; *) return 1 ;; esac
	if [[ "$failed_prepublication" == "$_FULL_LOOP_RECOVERY_TRUE" ]]; then
		_FULL_LOOP_RECOVERY_RETRY_STEP="reopen the failed pre-publication lane"
		release_lane_reopen_failed_prepublication "$repo" "$source_pr" \
			"$_FULL_LOOP_RESERVED_RECOVERY_FAILED_SOURCES" \
			"$_FULL_LOOP_FAILED_PREPUBLICATION_SOURCE_PR" \
			"$_FULL_LOOP_FAILED_PREPUBLICATION_SOURCE_MERGE" \
			"$_FULL_LOOP_FAILED_PREPUBLICATION_TAG" || return 1
		phase="$_AIDEVOPS_RELEASE_LANE_PHASE_RESERVED"
	fi
	if [[ "$current_auth" == "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" &&
		"$lane_sources" == "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" ]]; then
		if [[ "$failed_prepublication" == "$_FULL_LOOP_RECOVERY_TRUE" ]]; then
			_FULL_LOOP_RECOVERY_RETRY_STEP="re-pin the recovered snapshot"
			_full_loop_recovery_repin_prepublication_snapshot "$repo" "$source_pr" \
				"$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" || return 1
		fi
		printf 'Pre-publication release authorization already matches the reviewed retry for PR #%s\n' "$source_pr"
		return 0
	fi
	_FULL_LOOP_RECOVERY_RETRY_STEP="expand the reserved lane authorization"
	release_lane_expand_reserved_authorization "$repo" "$source_pr" "$lane_sources" \
		"$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" || return 1
	if [[ "$current_auth" != "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" ]]; then
		_FULL_LOOP_RECOVERY_RETRY_STEP="expand the persisted release authorization"
		_full_loop_expand_release_authorization_for_aggregate "$repo" "$source_pr" \
			"$previous_auth" "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" || {
			observed_auth=$(_full_loop_read_release_authorization "$repo" "$source_pr") || return 1
			if [[ "$observed_auth" == "$previous_auth" ]]; then
				release_lane_restore_reserved_authorization "$repo" "$source_pr" \
					"$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" \
					"$_AIDEVOPS_RELEASE_LANE_RECOVERY_SNAPSHOT" || true
			fi
			[[ "$observed_auth" == "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" ]] || return 1
		}
	fi
	_FULL_LOOP_RECOVERY_RETRY_STEP="finish the reserved authorization migration"
	if ! release_lane_finish_reserved_authorization "$repo" "$source_pr" "$lane_sources" \
		"$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED"; then
		printf 'Reserved release lane authorization migration remains fenced for retry for PR #%s\n' "$source_pr" >&2
		return 1
	fi
	if [[ "$failed_prepublication" == "$_FULL_LOOP_RECOVERY_TRUE" ]]; then
		_FULL_LOOP_RECOVERY_RETRY_STEP="re-pin the recovered snapshot"
		_full_loop_recovery_repin_prepublication_snapshot "$repo" "$source_pr" \
			"$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" || return 1
	fi
	printf 'Expanded side-effect-free reserved release authorization for reviewed aggregate PR #%s\n' "$source_pr"
	return 0
}

# Rebuild an absent per-PR authorization record from the fenced release lane
# (GH#34746). A lane reserved by another host or an older tool can reach
# remote-publication without this host's authorization file; the lane's
# expected_sources is the same resolved authorization, under the same trust.
# Only an active remote-publication lane for this exact source and tag, with no
# terminal receipt and a set the reviewed aggregate fully covers, qualifies.
_full_loop_recovery_reconstruct_authorization() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local lane_expected=""
	release_lane_read "$repo" || return 1
	jq -e --argjson pr "$source_pr" --arg tag "$tag_name" '
		.active == true and .phase == "remote-publication" and .source_pr == $pr
		and .tag == $tag and .terminal_receipt == null
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || {
		printf 'Aggregate recovery refused: no release authorization for PR #%s and the lane is not a matching remote-publication lane\n' "$source_pr" >&2
		return 1
	}
	lane_expected=$(jq -er '.expected_sources' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	release_authorization_subset "$lane_expected" "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" || {
		printf 'Aggregate recovery refused: lane authorization for PR #%s is not covered by the reviewed aggregate\n' "$source_pr" >&2
		return 1
	}
	_full_loop_persist_release_authorization "$repo" "$source_pr" "$lane_expected" || return 1
	printf 'Rebuilt absent release authorization for PR #%s from the fenced %s release lane\n' \
		"$source_pr" "$tag_name" >&2
	return 0
}
