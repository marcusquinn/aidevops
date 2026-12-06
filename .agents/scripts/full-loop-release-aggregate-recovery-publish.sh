#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Release aggregate recovery sub-library: state transactions and publication resume.
# Sourced by full-loop-release-aggregate-recovery.sh; see that file for the orchestrator.

# No include guard: the orchestrator guard covers loading, and re-sourcing the
# orchestrator must redefine these functions (tests rely on that).

_full_loop_recovery_begin_state_transaction() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local lane_expected=""
	local existing=""
	local read_rc=0
	existing=$(_full_loop_read_release_authorization "$repo" "$source_pr") || read_rc=$?
	if [[ "$read_rc" -eq 2 ]]; then
		_full_loop_recovery_reconstruct_authorization "$repo" "$source_pr" "$tag_name" || return 1
		read_rc=0
		existing=$(_full_loop_read_release_authorization "$repo" "$source_pr") || read_rc=$?
	fi
	[[ "$read_rc" -eq 0 ]] || return 1
	if [[ "$existing" == "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" ]]; then
		_full_loop_recovery_load_existing_state_transaction "$repo" "$source_pr" "$tag_name" && return 0
		if _full_loop_read_release_authorization_recovery_snapshot "$repo" "$source_pr" >/dev/null 2>&1; then
			_full_loop_recovery_refresh_state_transaction "$repo" "$source_pr" "$tag_name"
			return $?
		fi
	else
		if _full_loop_read_release_authorization_recovery_snapshot "$repo" "$source_pr" >/dev/null 2>&1; then
			_full_loop_recovery_refresh_state_transaction "$repo" "$source_pr" "$tag_name"
			return $?
		fi
		_FULL_LOOP_AGGREGATE_RECOVERY_PREVIOUS_AUTH="$existing"
		release_authorization_subset "$_FULL_LOOP_AGGREGATE_RECOVERY_PREVIOUS_AUTH" \
			"$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" || return 1
	fi
	_FULL_LOOP_AGGREGATE_RECOVERY_PREVIOUS_AUTH="$existing"
	release_lane_read "$repo" || return 1
	lane_expected=$(jq -er '.expected_sources' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	if ! release_lane_begin_aggregate_recovery "$repo" "$source_pr" "$tag_name" "$lane_expected" \
		"$_FULL_LOOP_AGGREGATE_RECOVERY_PREVIOUS_AUTH" "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" \
		"$_FULL_LOOP_AGGREGATE_RECOVERY_OLD_TAG_OBJECT"; then
		return 1
	fi
	_FULL_LOOP_AGGREGATE_RECOVERY_LANE_SNAPSHOT="$_AIDEVOPS_RELEASE_LANE_RECOVERY_SNAPSHOT"
	if ! _full_loop_expand_release_authorization_for_aggregate "$repo" "$source_pr" \
		"$_FULL_LOOP_AGGREGATE_RECOVERY_PREVIOUS_AUTH" "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED"; then
		release_lane_restore_aggregate_recovery "$repo" "$source_pr" \
			"$_FULL_LOOP_AGGREGATE_RECOVERY_LANE_SNAPSHOT" || true
		return 1
	fi
	release_lane_finish_aggregate_refresh "$repo" "$source_pr" "$tag_name" \
		"$_FULL_LOOP_AGGREGATE_RECOVERY_PREVIOUS_AUTH" "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" \
		"$_FULL_LOOP_AGGREGATE_RECOVERY_OLD_TAG_OBJECT" || return 1
	return 0
}

_full_loop_recovery_load_remote_publication_state() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local provisional_tag_object=""
	_full_loop_release_validate_published_reconciliation_intent "$repo" "$source_pr" "$tag_name" \
		"$_FULL_LOOP_AGGREGATE_RECOVERY_TAG_SOURCE_JSON" || return 1
	jq -e --argjson source_pr "$source_pr" --arg tag "$tag_name" \
		--arg expected "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" \
		--arg sha40 "$_FULL_LOOP_AGGREGATE_RECOVERY_SHA40_REGEX" '
		.active == true and .source_pr == $source_pr and .tag == $tag
		and .phase == "remote-publication" and .expected_sources == $expected
		and ((.terminal_receipt // null) == null)
		and (.aggregate_recovery.provisional_tag_object | test($sha40))
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	provisional_tag_object=$(jq -er '.aggregate_recovery.provisional_tag_object' \
		<<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	_FULL_LOOP_AGGREGATE_RECOVERY_OLD_TAG_OBJECT="$provisional_tag_object"
	_AIDEVOPS_RELEASE_LANE_TOKEN=$(jq -er '.operation_token' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	return 0
}

_full_loop_recovery_transition_durable_publication() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local current_tag_object=""
	local reachability_rc=0
	local update_rc=0
	current_tag_object=$(git -C "$REPO_ROOT" rev-parse \
		"${_FULL_LOOP_AGGREGATE_RECOVERY_TAG_REF_PREFIX}${tag_name}") || return 1
	[[ "$current_tag_object" != "$_FULL_LOOP_AGGREGATE_RECOVERY_OLD_TAG_OBJECT" ]] || return 1
	_full_loop_recovery_tag_is_bound_to_current_aggregate "$tag_name" || return 1
	[[ "$(_full_loop_read_release_authorization "$repo" "$source_pr")" == "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" ]] || return 1
	release_lane_read "$repo" || return 1
	jq -e --argjson source_pr "$source_pr" --arg tag "$tag_name" \
		--arg token "$_AIDEVOPS_RELEASE_LANE_TOKEN" --arg expected "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" \
		--arg committing "$_FULL_LOOP_AGGREGATE_COMMIT_PHASE" '
		.active == true and .source_pr == $source_pr and .tag == $tag
		and .operation_token == $token and .phase == $committing
		and .expected_sources == $expected and ((.terminal_receipt // null) == null)
		and ((.aggregate_recovery.refresh // null) == null)
	' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return 1
	_full_loop_recovery_release_commit_main_reachability "$tag_name" || reachability_rc=$?
	case "$reachability_rc" in
	0) ;;
	2) return 8 ;;
	*) return 1 ;;
	esac
	release_lane_update "$repo" "$source_pr" remote-publication "$tag_name" || update_rc=$?
	if [[ "$update_rc" -ne 0 ]]; then
		release_lane_read "$repo" || return "$update_rc"
		jq -e --argjson source_pr "$source_pr" --arg tag "$tag_name" \
			--arg expected "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" '
			.active == true and .source_pr == $source_pr and .tag == $tag
			and .phase == "remote-publication" and .expected_sources == $expected
			and ((.terminal_receipt // null) == null)
		' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null || return "$update_rc"
		_AIDEVOPS_RELEASE_LANE_TOKEN=$(jq -er '.operation_token' \
			<<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return "$update_rc"
	fi
	return 0
}

_full_loop_recovery_release_commit_main_reachability() {
	local tag_name="$1"
	local release_commit=""
	local ancestry_rc=0
	git -C "$REPO_ROOT" fetch origin main >/dev/null || return 1
	release_commit=$(git -C "$REPO_ROOT" rev-parse "${tag_name}^{commit}") || return 1
	git -C "$REPO_ROOT" merge-base --is-ancestor "$release_commit" origin/main || ancestry_rc=$?
	case "$ancestry_rc" in
	0) return 0 ;;
	1) return 2 ;;
	*) return 1 ;;
	esac
}

_full_loop_recovery_report_pending_commit() {
	local source_pr="$1"
	local tag_name="$2"
	printf 'release:aggregate-recovery queued tag=%s source_pr=%s\n' "$tag_name" "$source_pr"
	printf 'The exact protected-main publication remains fenced until its release commit reaches main.\n'
	printf 'Resume with: aidevops release status %s\n' "$source_pr"
	printf 'Then rerun the same recover-aggregate command after the protected PR merges.\n'
	return 8
}

_full_loop_recovery_resume_publication() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local new_tag_object=""
	local reconcile_rc=0
	new_tag_object=$(git -C "$REPO_ROOT" rev-parse \
		"${_FULL_LOOP_AGGREGATE_RECOVERY_TAG_REF_PREFIX}${tag_name}") || return 1
	_full_loop_recovery_write_evidence "$repo" "$source_pr" "$tag_name" "$new_tag_object" || return 1
	_full_loop_release_existing_with_lane reconcile "$source_pr" || reconcile_rc=$?
	case "$reconcile_rc" in
	0 | 8) return "$reconcile_rc" ;;
	esac
	return 1
}

_full_loop_recovery_write_evidence() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local new_tag_object="$4"
	local receipt_path=""
	local evidence_path=""
	receipt_path=$(_full_loop_release_receipt_path "$repo" "$source_pr") || return 1
	evidence_path="${receipt_path%.status}.aggregate-recovery.json"
	jq -cn --arg repo "$repo" --argjson requested_pr "$source_pr" --arg tag "$tag_name" \
		--arg old "$_FULL_LOOP_AGGREGATE_RECOVERY_OLD_TAG_OBJECT" --arg new "$new_tag_object" \
		--argjson source "$_FULL_LOOP_RESOLVED_SOURCE_JSON" --arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
		'{schema_version:1,status:"queued",repository:$repo,requested_pr:$requested_pr,tag:$tag,
		  provisional_tag_object:$old,replacement_tag_object:$new,aggregate_source:$source,recorded_at:$now}' \
		>"${evidence_path}.tmp.$$" || return 1
	mv "${evidence_path}.tmp.$$" "$evidence_path" || return 1
	return 0
}

_full_loop_recovery_run_version_manager() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local version_manager=""
	local recovery_rc=0
	version_manager="$(_full_loop_recovery_tool_dir)/version-manager.sh"
	(
		cd "$_FULL_LOOP_RELEASE_PATH" || exit 1
		AIDEVOPS_RELEASE_PINNED_AGGREGATE_SHA="${_FULL_LOOP_AGGREGATE_RECOVERY_PIN:-}" \
			AIDEVOPS_RELEASE_INTENT_TRUSTED=1 \
			AIDEVOPS_RELEASE_LANE_REPOSITORY="$repo" \
			AIDEVOPS_RELEASE_LANE_SOURCE_PR="$source_pr" \
			AIDEVOPS_RELEASE_LANE_TAG="$tag_name" \
			AIDEVOPS_RELEASE_LANE_EXPECTED_SOURCES="$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" \
			AIDEVOPS_RELEASE_LANE_OPERATION_TOKEN="$_AIDEVOPS_RELEASE_LANE_TOKEN" \
			bash "$version_manager" recover-aggregate \
			--tag "$tag_name" --source-pr "$source_pr" \
			--expected-sources "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" \
			--old-tag-object "$_FULL_LOOP_AGGREGATE_RECOVERY_OLD_TAG_OBJECT"
	) || recovery_rc=$?
	case "$recovery_rc" in
	0 | 8) return "$recovery_rc" ;;
	esac
	return 1
}

_full_loop_recovery_resume_committing_queue() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local current_tag_object=""
	local recovery_rc=0
	local transition_rc=0
	current_tag_object=$(git -C "$REPO_ROOT" rev-parse \
		"${_FULL_LOOP_AGGREGATE_RECOVERY_TAG_REF_PREFIX}${tag_name}") || return 1
	_full_loop_release_prepare_tag_worktree "$tag_name" || return 1
	_full_loop_recovery_write_evidence "$repo" "$source_pr" "$tag_name" "$current_tag_object" || return 1
	_full_loop_recovery_run_version_manager "$repo" "$source_pr" "$tag_name" || recovery_rc=$?
	case "$recovery_rc" in
	0 | 8) ;;
	*) return 1 ;;
	esac
	_full_loop_recovery_transition_durable_publication "$repo" "$source_pr" "$tag_name" || transition_rc=$?
	case "$transition_rc" in
	0 | 8) return "$transition_rc" ;;
	*) return 1 ;;
	esac
}

_full_loop_recovery_tag_rollback_safe() {
	local repo="$1"
	local tag_name="$2"
	local current_object=""
	current_object=$(git -C "$REPO_ROOT" rev-parse \
		"${_FULL_LOOP_AGGREGATE_RECOVERY_TAG_REF_PREFIX}${tag_name}" 2>/dev/null) || return 1
	[[ "$current_object" == "$_FULL_LOOP_AGGREGATE_RECOVERY_OLD_TAG_OBJECT" ]] || return 1
	_full_loop_recovery_verify_channels_absent "$repo" "$tag_name" || return 1
	return 0
}

_full_loop_recovery_resume_prepared_state() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local tag_sources="$4"
	local transition_rc=0
	[[ "$tag_sources" == "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" ]] || return 2
	if _full_loop_recovery_load_existing_state_transaction "$repo" "$source_pr" "$tag_name"; then
		_full_loop_recovery_tag_is_bound_to_current_aggregate "$tag_name" || return 2
		_full_loop_recovery_transition_durable_publication "$repo" "$source_pr" "$tag_name" || transition_rc=$?
		if [[ "$transition_rc" -eq 8 ]]; then
			transition_rc=0
			_full_loop_recovery_resume_committing_queue "$repo" "$source_pr" "$tag_name" || transition_rc=$?
			if [[ "$transition_rc" -eq 8 ]]; then
				_full_loop_recovery_report_pending_commit "$source_pr" "$tag_name"
				return $?
			fi
		fi
		[[ "$transition_rc" -eq 0 ]] || return 1
		_full_loop_recovery_resume_publication "$repo" "$source_pr" "$tag_name"
		return $?
	fi
	if _full_loop_recovery_tag_is_bound_to_current_aggregate "$tag_name"; then
		_full_loop_recovery_load_remote_publication_state "$repo" "$source_pr" "$tag_name" || return 1
		_full_loop_recovery_resume_publication "$repo" "$source_pr" "$tag_name"
		return $?
	fi
	return 2
}

_full_loop_recovery_handle_failed_version_manager() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local resume_rc=0
	local transition_rc=0
	_full_loop_recovery_transition_durable_publication "$repo" "$source_pr" "$tag_name" || transition_rc=$?
	if [[ "$transition_rc" -eq 0 ]]; then
		_full_loop_recovery_resume_publication "$repo" "$source_pr" "$tag_name" || resume_rc=$?
		case "$resume_rc" in
		0) return 0 ;;
		8)
			printf 'release:aggregate-recovery queued tag=%s source_pr=%s\n' "$tag_name" "$source_pr"
			printf 'Resume with: aidevops release status %s\n' "$source_pr"
			printf 'Resume with: aidevops release reconcile %s\n' "$source_pr"
			return 8
			;;
		esac
	elif [[ "$transition_rc" -eq 8 ]]; then
		_full_loop_recovery_report_pending_commit "$source_pr" "$tag_name"
		return $?
	fi
	if _full_loop_recovery_tag_rollback_safe "$repo" "$tag_name"; then
		printf 'Aggregate recovery failed before durable publication; the fenced transaction was retained for idempotent retry\n' >&2
	else
		printf 'Aggregate recovery failed after tag state changed; expanded recovery state was retained for reconciliation\n' >&2
	fi
	return 1
}

_full_loop_recovery_finish_version_manager() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local new_tag_object=""
	local transition_rc=0
	new_tag_object=$(git -C "$REPO_ROOT" rev-parse \
		"${_FULL_LOOP_AGGREGATE_RECOVERY_TAG_REF_PREFIX}${tag_name}") || return 1
	if [[ "$new_tag_object" == "$_FULL_LOOP_AGGREGATE_RECOVERY_OLD_TAG_OBJECT" ]] ||
		! _full_loop_recovery_tag_is_bound_to_current_aggregate "$tag_name"; then
		printf 'Aggregate recovery did not produce the exact replacement tag; the fenced transaction was retained for retry\n' >&2
		return 1
	fi
	_full_loop_recovery_write_evidence "$repo" "$source_pr" "$tag_name" "$new_tag_object" || return 1
	_full_loop_recovery_transition_durable_publication "$repo" "$source_pr" "$tag_name" || transition_rc=$?
	if [[ "$transition_rc" -eq 8 ]]; then
		_full_loop_recovery_report_pending_commit "$source_pr" "$tag_name"
		return $?
	fi
	[[ "$transition_rc" -eq 0 ]] || return 1
	printf 'release:aggregate-recovery queued tag=%s source_pr=%s\n' "$tag_name" "$source_pr"
	printf 'Resume with: aidevops release status %s\n' "$source_pr"
	printf 'Resume with: aidevops release reconcile %s\n' "$source_pr"
	return 8
}
