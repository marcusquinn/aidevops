#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Pulse Wrapper Cycle Helpers -- Per-cycle execution helpers
# =============================================================================
# Repo refresh, pulse runner, LLM supervisor wrapper, cache priming, TODO
# ref sync, and the sourced-detection helper. Extracted from
# pulse-wrapper.sh (GH#21311 / t2936-child) to bring the orchestrator
# below the 1500-line file-size-debt threshold. No behavioural changes.
#
# Usage: source "${SCRIPT_DIR}/pulse-wrapper-cycle.sh"
#
# Dependencies:
#   - shared-constants.sh (logging primitives via worker-lifecycle-common.sh)
#   - pulse-todo-sync-workspace.sh (owned isolated-clone lifecycle)
#   - pulse-wrapper-config.sh (LOGFILE, WRAPPER_LOGFILE, PULSE_DIR, PIDFILE,
#     LOCKDIR, STATE_FILE, HEADLESS_RUNTIME_HELPER, PULSE_MODEL,
#     PULSE_COLD_START_TIMEOUT[_UNDERFILLED], _PULSE_REFRESHED_THIS_CYCLE
#     associative array)
#   - pulse-watchdog.sh (_run_pulse_watchdog)
#   - pulse-instance-lock.sh (release_instance_lock, _handle_stale_llm_lock)
#   - pulse-capacity.sh (_compute_initial_underfill, _run_early_exit_recycle_loop)
#   - pulse-canonical-recovery.sh (pulse_canonical_recover, optional)
#   - pulse-cache-prime.sh (companion script invoked at runtime)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_PULSE_WRAPPER_CYCLE_LIB_LOADED:-}" ]] && return 0
_PULSE_WRAPPER_CYCLE_LIB_LOADED=1
_PULSE_CYCLE_DAILY_MODE="daily_sweep"

# Defensive SCRIPT_DIR fallback (matches issue-sync-lib.sh pattern)
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

if [[ -f "${SCRIPT_DIR}/pulse-todo-sync-workspace.sh" ]]; then
	# shellcheck source=pulse-todo-sync-workspace.sh
	source "${SCRIPT_DIR}/pulse-todo-sync-workspace.sh"
fi

# Sub-modules live beside this file regardless of the caller's SCRIPT_DIR.
_pulse_cycle_dir="${BASH_SOURCE[0]%/*}"
[[ "$_pulse_cycle_dir" == "${BASH_SOURCE[0]}" ]] && _pulse_cycle_dir="."

# shellcheck source=./pulse-wrapper-cycle-refresh.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${_pulse_cycle_dir}/pulse-wrapper-cycle-refresh.sh"

# shellcheck source=./pulse-wrapper-cycle-supervisor.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${_pulse_cycle_dir}/pulse-wrapper-cycle-supervisor.sh"

if [[ -f "${_pulse_cycle_dir}/ci-skip-directive-lib.sh" ]]; then
	# shellcheck source=./ci-skip-directive-lib.sh
	# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
	source "${_pulse_cycle_dir}/ci-skip-directive-lib.sh"
fi

# shellcheck source=./pulse-wrapper-cycle-stale-blocked.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${_pulse_cycle_dir}/pulse-wrapper-cycle-stale-blocked.sh"

# shellcheck source=./pulse-wrapper-cycle-todo-sync.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${_pulse_cycle_dir}/pulse-wrapper-cycle-todo-sync.sh"

#######################################
# GH#38785: Resolve the canonical origin URL for a fetch run from the sidecar
# cache. Git resolves a relative local URL from the checkout top level, so a
# relative path must be made absolute before running from another directory.
# Absolute paths, scheme://, and scp-style host:path URLs pass through.
# Arguments: repo_path, remote_url
# Stdout: fetchable URL
# Returns: 0 resolved; 1 relative local path that does not resolve
#######################################
_pulse_resolve_fetch_url() {
	local repo_path="$1"
	local fetch_source="$2"
	local base="" resolved=""

	if [[ "$fetch_source" == /* || "$fetch_source" == *://* || "$fetch_source" =~ ^[^/]+: ]]; then
		printf '%s' "$fetch_source"
		return 0
	fi
	base=$(_pulse_git_isolated_env git -C "$repo_path" rev-parse --show-toplevel 2>/dev/null) || base="$repo_path"
	resolved=$(cd "$base" 2>/dev/null && cd "$fetch_source" 2>/dev/null && pwd -P) || return 1
	[[ -n "$resolved" ]] || return 1
	printf '%s' "$resolved"
	return 0
}

#######################################
# _pulse_todo_sync_planning_intent
#
# Resolve whether the registered repository adopted TODO-based planning from
# trusted registration metadata only (repos.json `features`), never from pulse
# enablement or workspace contents. Prints one of: enabled, disabled, unknown,
# contradictory. Unknown/contradictory must stay visible to the caller.
#######################################
_pulse_todo_sync_planning_intent() {
	local repo_slug="$1"
	local repos_json="${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}"
	local intent=""
	[[ -f "$repos_json" ]] || {
		printf 'unknown\n'
		return 0
	}
	intent=$(jq -r --arg slug "$repo_slug" '
		[.initialized_repos[]? | select(.slug == $slug)
			| if (.features | type) == "array" then
				(if (.features | index("planning")) != null then "enabled" else "disabled" end)
			  else "unknown" end] | unique
		| if length == 0 then "unknown" elif length == 1 then .[0] else "contradictory" end
	' "$repos_json" 2>/dev/null) || intent=""
	case "$intent" in
	enabled | disabled | unknown | contradictory) printf '%s\n' "$intent" ;;
	*) printf 'unknown\n' ;;
	esac
	return 0
}

#######################################
# sync_todo_refs_for_repo
#
# Pull issue→TODO refs, close completed entries, and reopen entries whose
# linked issue reopened. Reconciliation runs from a fresh remote clone and
# publishes allowlisted planning paths through the fenced publisher. Failures
# are logged and returned so the caller can continue other repositories while
# preserving retryable evidence.
#######################################
sync_todo_refs_for_repo() (
	local repo_slug="$1"
	local repo_path="$2"
	local script_dir="${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)}"
	local workspace="" base_sha="" branch_name="" changed_paths=""
	local stage="" sync_failed=0 publication_rc=0 snapshot_rc=0 retry_action="none"
	local lifecycle_stage="workspace" stage_complete="complete" planning_intent=""
	local _pulse_todo_sync_exit_rc=0
	_PULSE_TODO_SYNC_WORKSPACE=""
	_PULSE_TODO_SYNC_WORKSPACE_ROOT=""
	_PULSE_TODO_SYNC_OWNER_PID=""
	_PULSE_TODO_SYNC_OWNER_START=""
	trap '_pulse_todo_sync_exit_cleanup "$?" "$_PULSE_TODO_SYNC_WORKSPACE_ROOT" "$repo_slug" "$lifecycle_stage" "$_PULSE_TODO_SYNC_OWNER_PID" "$_PULSE_TODO_SYNC_OWNER_START"; _pulse_todo_sync_exit_rc=$?; trap - EXIT; exit "$_pulse_todo_sync_exit_rc"' EXIT
	trap 'exit 143' TERM
	trap 'exit 130' INT
	trap 'exit 129' HUP

	# Every Git network call below (clone, snapshot, handoff, publication) and
	# every helper child inherits this subshell-scoped GitHub auth context.
	lifecycle_stage="auth"
	if ! declare -F _ptsw_isolate_github_git_auth >/dev/null 2>&1 ||
		! _ptsw_isolate_github_git_auth; then
		printf '[pulse-wrapper] TODO ref sync status=retryable_failure stage=auth reason=git_auth_isolation_unavailable repo=%s\n' \
			"$repo_slug" >>"$WRAPPER_LOGFILE"
		return 1
	fi

	lifecycle_stage="clone"
	_pulse_create_todo_sync_workspace "$repo_path" "$repo_slug" || {
		printf '[pulse-wrapper] TODO ref sync status=retryable_failure stage=workspace repo=%s\n' \
			"$repo_slug" >>"$WRAPPER_LOGFILE"
		return 1
	}
	workspace="$_PULSE_TODO_SYNC_WORKSPACE"
	lifecycle_stage="metadata"
	base_sha=$(git -C "$workspace" rev-parse HEAD 2>/dev/null) || {
		return 1
	}
	branch_name=$(git -C "$workspace" symbolic-ref --short HEAD 2>/dev/null) || {
		return 1
	}

	# A confirmed absent root TODO.md in a freshly prepared workspace is
	# non-applicable only when registration metadata says planning is not
	# enabled. A present TODO always keeps the legacy synchronization path.
	if [[ ! -e "${workspace}/TODO.md" ]]; then
		lifecycle_stage="planning_intent"
		planning_intent=$(_pulse_todo_sync_planning_intent "$repo_slug")
		case "$planning_intent" in
		disabled)
			printf '[pulse-wrapper] TODO ref sync status=skipped reason=planning_not_enabled repo=%s\n' \
				"$repo_slug" >>"$WRAPPER_LOGFILE"
			return 0 ;;
		enabled)
			printf '[pulse-wrapper] TODO ref sync status=retryable_failure stage=planning_file reason=missing_planning_file repo=%s\n' \
				"$repo_slug" >>"$WRAPPER_LOGFILE"
			return 1 ;;
		*)
			printf '[pulse-wrapper] TODO ref sync status=retryable_failure stage=planning_file reason=planning_intent_%s repo=%s\n' \
				"$planning_intent" "$repo_slug" >>"$WRAPPER_LOGFILE"
			return 1 ;;
		esac
	fi

	printf '[pulse-wrapper] Syncing TODO refs: repo=%s root=automation base=%s\n' \
		"$repo_slug" "${base_sha:0:12}" >>"$WRAPPER_LOGFILE"
	for stage in pull close reopen; do
		lifecycle_stage="$stage"
		if ! _pulse_run_issue_sync_stage "$script_dir" "$stage" "$repo_slug" "$workspace"; then
			printf '[pulse-wrapper] TODO ref sync status=retryable_failure stage=%s repo=%s\n' \
				"$stage" "$repo_slug" >>"$WRAPPER_LOGFILE"
			sync_failed=1
		fi
	done
	# Materialize TODO dependency edges before the graph and dispatch stages.
	# Failures remain retryable and the relationship helper moves affected
	# available issues to blocked rather than exposing an unverified ordering.
	lifecycle_stage="relationships"
	if ! _pulse_run_issue_sync_stage "$script_dir" relationships "$repo_slug" "$workspace"; then
		printf '[pulse-wrapper] TODO ref sync status=retryable_failure stage=relationships repo=%s\n' \
			"$repo_slug" >>"$WRAPPER_LOGFILE"
		sync_failed=1
	fi
	if [[ "$sync_failed" -ne 0 ]]; then
		return 1
	fi
	_pulse_todo_sync_exact_default_snapshot "$workspace" "$branch_name" "$base_sha" || snapshot_rc=$?
	if [[ "$snapshot_rc" -ne 0 ]]; then
		[[ "$snapshot_rc" -eq 25 ]] && retry_action="recreate"
		printf '[pulse-wrapper] TODO ref sync status=snapshot_mismatch stage=snapshot repo=%s base=%s class=%s wake=%s retry=%s\n' \
			"$repo_slug" "${base_sha:0:12}" "${_PULSE_TODO_SNAPSHOT_CLASS:-unknown}" \
			"${_PULSE_TODO_SNAPSHOT_WAKE:-manual_investigation}" "$retry_action" >>"$WRAPPER_LOGFILE"
		return "$snapshot_rc"
	fi

	if ! declare -F planning_publish >/dev/null 2>&1; then
		[[ -f "${script_dir}/planning-publisher.sh" ]] || {
			return 1
		}
		# shellcheck source=planning-publisher.sh
		source "${script_dir}/planning-publisher.sh"
	fi
	# shellcheck source=pulse-todo-publication.sh
	source "${script_dir}/pulse-todo-publication.sh"
	changed_paths=$(_planning_publish_changed_paths "$workspace")
	if [[ -z "$changed_paths" ]]; then
		# GH#41658: monthly TODO archive, only when the ref sync has nothing to
		# publish. 10 = nothing archived (mid-month); the legacy path continues.
		# Archive failures are logged by the stage and never fail the ref sync.
		local archive_rc=0
		lifecycle_stage="archive"
		pulse_todo_archive_stage "$workspace" "$repo_slug" "$branch_name" "$base_sha" "$script_dir" "$repo_path" || archive_rc=$?
		case "$archive_rc" in
		10)
			_pulse_todo_defer_clear "$repo_slug"
			;;
		4) return 4 ;;
		5)
			lifecycle_stage="$stage_complete"
			return 5 ;;
		*)
			lifecycle_stage="$stage_complete"
			return 0 ;;
		esac
		lifecycle_stage="publication"
	fi
	if [[ -n "$changed_paths" ]]; then
		local handoff_rc=0 defer_rc=0
		pulse_todo_publication_handoff "$workspace" "$repo_slug" "$branch_name" \
			"$base_sha" "$changed_paths" check || handoff_rc=$?
		case "$handoff_rc" in
		0)
			printf '[pulse-wrapper] TODO ref sync status=protected_branch_pr_pending repo=%s pr=%s wake=pr_merged_or_default_changes\n' \
				"$repo_slug" "$_PULSE_TODO_HANDOFF_URL" >>"$WRAPPER_LOGFILE"
			return 4 ;;
		4) ;; # No handoff yet; try the normal direct path.
		*)
			printf '[pulse-wrapper] TODO ref sync status=retryable_failure stage=handoff_lookup repo=%s\n' \
				"$repo_slug" >>"$WRAPPER_LOGFILE"
			return 1 ;;
		esac
		pulse_todo_check_publication_deferral "$workspace" "$repo_slug" "$branch_name" \
			"$changed_paths" "$repo_path" || defer_rc=$?
		if [[ "$defer_rc" -eq "${_PULSE_TODO_DEFER_EXIT_CODE:-5}" ]]; then
			printf '[pulse-wrapper] TODO ref sync status=deferred reason=%s repo=%s %s elapsed=%ss cap=%ss\n' \
				"$_PULSE_TODO_DEFER_REASON" "$repo_slug" "$_PULSE_TODO_DEFER_DETAIL" \
				"$_PULSE_TODO_DEFER_ELAPSED" "$_PULSE_TODO_DEFER_CAP" >>"$WRAPPER_LOGFILE"
			lifecycle_stage="$stage_complete"
			return "$defer_rc"
		fi
		if [[ "${_PULSE_TODO_DEFER_CAP_EXCEEDED:-0}" -eq 1 ]]; then
			printf '[pulse-wrapper] TODO ref sync status=defer_cap_exceeded reason=%s repo=%s %s elapsed=%ss cap=%ss\n' \
				"$_PULSE_TODO_DEFER_REASON" "$repo_slug" "$_PULSE_TODO_DEFER_DETAIL" \
				"$_PULSE_TODO_DEFER_ELAPSED" "$_PULSE_TODO_DEFER_CAP" >>"$WRAPPER_LOGFILE"
		fi
	fi
	PLANNING_PUBLISH_RESULT=""
	PLANNING_PUBLICATION_ID=""
	PLANNING_PUBLISHED_COMMIT=""
	lifecycle_stage="publication"
	local publish_msg="chore: sync GitHub issue refs to TODO.md"
	if declare -F ci_skip_append_planning_directives >/dev/null 2>&1; then
		publish_msg=$(ci_skip_append_planning_directives "$publish_msg" "$repo_slug" "$repo_path" "$workspace")
	else
		publish_msg="${publish_msg} ${CI_SKIP_PLANNING_DIRECTIVES:-[skip ci] [skip render]}"
	fi
	TMPDIR="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}" \
		AIDEVOPS_PLANNING_BASE_SHA="$base_sha" \
		planning_publish "$workspace" "$publish_msg" \
		origin "$branch_name" "$changed_paths" || publication_rc=$?
	case "$publication_rc" in
	0)
		_pulse_todo_defer_clear "$repo_slug"
		printf '[pulse-wrapper] TODO ref sync status=%s repo=%s commit=%s\n' \
			"${PLANNING_PUBLISH_RESULT:-noop}" "$repo_slug" "${PLANNING_PUBLISHED_COMMIT:0:12}" >>"$WRAPPER_LOGFILE" ;;
	2) printf '[pulse-wrapper] TODO ref sync status=retryable_conflict repo=%s base=%s\n' \
		"$repo_slug" "${base_sha:0:12}" >>"$WRAPPER_LOGFILE" ;;
	4)
		local handoff_rc=0
		pulse_todo_publication_handoff "$workspace" "$repo_slug" "$branch_name" \
			"$base_sha" "$changed_paths" publish || handoff_rc=$?
		if [[ "$handoff_rc" -eq 4 ]]; then
			printf '[pulse-wrapper] TODO ref sync status=protected_branch_pr_pending repo=%s pr=%s wake=pr_merged_or_default_changes\n' \
				"$repo_slug" "$_PULSE_TODO_HANDOFF_URL" >>"$WRAPPER_LOGFILE"
		else
			printf '[pulse-wrapper] TODO ref sync status=protected_branch_publication_deferred repo=%s wake=handoff_recovery\n' \
				"$repo_slug" >>"$WRAPPER_LOGFILE"
		fi ;;
	*) printf '[pulse-wrapper] TODO ref sync status=retryable_failure stage=publication repo=%s rc=%s\n' \
		"$repo_slug" "$publication_rc" >>"$WRAPPER_LOGFILE" ;;
	esac
	if [[ "$publication_rc" -eq 0 ]]; then
		lifecycle_stage="$stage_complete"
	fi
	return "$publication_rc"
)

# Only run main when executed directly, not when sourced.
# The pulse agent sources this file to access helper functions
# (check_external_contributor_pr, check_permission_failure_pr)
# without triggering the full pulse lifecycle.
#
# Shell-portable source detection (GH#3931):
#   bash: BASH_SOURCE[0] differs from $0 when sourced
#   zsh:  BASH_SOURCE is undefined; use ZSH_EVAL_CONTEXT instead
#         (contains "file" when sourced, "toplevel" when executed)
_pulse_is_sourced() {
	if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
		[[ "${BASH_SOURCE[0]}" != "${0}" ]]
	elif [[ -n "${ZSH_EVAL_CONTEXT:-}" ]]; then
		[[ ":${ZSH_EVAL_CONTEXT}:" == *":file:"* ]]
	else
		return 1
	fi
}
