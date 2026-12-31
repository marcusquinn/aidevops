#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Issue Sync Helper — Push Command
# =============================================================================
# Issue creation from TODO.md: build task list, auto-assign, create issue,
# collision detection, and the cmd_push entry point.
#
# Note: _push_process_task is kept in the orchestrator (issue-sync-helper.sh)
# to preserve its (file, fname) identity key for the function-complexity gate.
#
# Usage: source "${SCRIPT_DIR}/issue-sync-helper-push.sh"
#
# Dependencies:
#   - shared-constants.sh (print_error, print_info, print_warning, print_success,
#     session_origin_label)
#   - issue-sync-lib.sh (strip_code_fences, add_gh_ref_to_todo, parse_task_line,
#     map_tags_to_labels, compose_issue_body, _extract_tier_from_brief,
#     _validate_tier_checklist, sync_relationships_for_task,
#     _parent_body_has_phase_markers, _post_parent_task_no_markers_warning)
#   - issue-sync-helper-labels.sh (ensure_labels_exist, gh_create_label,
#     gh_find_issue_by_title, gh_find_merged_pr, _apply_tier_label_replace)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_ISSUE_SYNC_HELPER_PUSH_LOADED:-}" ]] && return 0
_ISSUE_SYNC_HELPER_PUSH_LOADED=1

_PUSH_PUBLICATION_PENDING="pending"
_PUSH_PUBLICATION_CANONICAL="canonical"
_PUSH_STATUS_AVAILABLE="status:available"
_PUSH_BOOLEAN_TRUE="true"

# Defensive SCRIPT_DIR fallback
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi
# shellcheck source=./task-target-repo-lib.sh
source "${BASH_SOURCE[0]%/*}/task-target-repo-lib.sh"

# =============================================================================
# Push Helpers
# =============================================================================

# _push_build_task_list: populate tasks array from target or full TODO.md scan.
# Outputs one task ID per line to stdout; caller reads into array.
_push_build_task_list() {
	local target_task="$1" todo_file="$2"
	if [[ -n "$target_task" ]]; then
		echo "$target_task"
		return 0
	fi
	while IFS= read -r line; do
		local tid
		tid=$(echo "$line" | grep -oE 't[0-9]+(\.[0-9]+)*' | head -1 || echo "")
		[[ -n "$tid" ]] && ! grep -qE 'ref:GH#[0-9]+' <<<"$line" && echo "$tid"
	done < <(strip_code_fences <"$todo_file" | grep -E '^\s*- \[ \] t[0-9]+' || true)
	return 0
}

# _push_auto_assign_interactive: self-assign issue to the current user when
# origin is interactive and the task is NOT flagged for worker dispatch.
# t2157: skips assignment when auto-dispatch is in all_labels — the user said
# "let a worker handle it"; assigning the pusher creates the blocking combo
# (origin:interactive + assigned + active status) per GH#18352/t1996.
# t1970: eliminates the race where Maintainer Gate fires before self-assign.
# t1984: uses AIDEVOPS_SESSION_USER when set (workflow env -> github.actor).
_push_auto_assign_interactive() {
	local num="$1" repo="$2" all_labels="$3"
	# t2157: skip when auto-dispatch tag present — issue is worker-owned
	if [[ ",${all_labels}," == *",auto-dispatch,"* ]]; then
		print_info "Skipping auto-assign for #${num} — auto-dispatch entry is worker-owned (t2157)"
		return 0
	fi
	local current_user="${AIDEVOPS_SESSION_USER:-}"
	if [[ -z "$current_user" ]]; then
		# GH#18591: cache gh api user to avoid repeated API calls in loops.
		if [[ -z "${_CACHED_GH_USER:-}" ]]; then
			_CACHED_GH_USER=$(gh api user --jq '.login // ""' 2>/dev/null || echo "")
		fi
		current_user="$_CACHED_GH_USER"
	fi
	if [[ -n "$current_user" ]]; then
		if gh issue edit "$num" --repo "$repo" --add-assignee "$current_user" >/dev/null 2>&1; then
			print_info "Auto-assigned #${num} to @${current_user} (origin:interactive)"
		else
			print_warning "Could not self-assign #${num} — assign manually to unblock Maintainer Gate"
		fi
	fi
	return 0
}

# _push_create_issue_without_labels: degraded creation path for tokens that can
# create issues but cannot read/apply repository labels. Labels can be repaired
# by a later enrich/reconcile pass; the durable tracker issue is the invariant.
_push_create_issue_without_labels() {
	local repo="$1" title="$2" body="$3" assignee="$4"
	local -a fallback_args=("--repo" "$repo" "--title" "$title" "--body" "$body")
	[[ -n "$assignee" ]] && fallback_args+=("--assignee" "$assignee")
	gh issue create "${fallback_args[@]}" 2>&1 # aidevops-allow: raw-gh-wrapper
	return $?
}

_push_lock_created_issue() {
	local num="$1"
	local repo="$2"
	local origin_label="$3"
	local lock_owner="${repo%%/*}"
	local lock_user="${AIDEVOPS_SESSION_USER:-}"
	[[ -z "$lock_user" ]] && lock_user=$(gh api user --jq '.login // ""' 2>/dev/null || echo "")
	if [[ -n "$lock_user" && "$lock_user" == "$lock_owner" ]] ||
		[[ "$origin_label" == "origin:worker" ]]; then
		gh issue lock "$num" --repo "$repo" --reason "resolved" >/dev/null 2>&1 || true
	fi
	return 0
}

# GH#43928: reuse the signing and creator-label steps without gh_create_issue's
# post-create mutations. Sync must verify the mapping before locking or assigning.
_push_prepare_creation_body() {
	local repo="$1" body="$2" labels="$3"
	local _GH_WRAPPER_GENERATED_FOOTER=""
	_PUSH_CREATION_BODY="$body"
	_PUSH_CREATION_CREATOR_ARGS=()
	declare -F _gh_wrapper_auto_sig >/dev/null || return 0
	_gh_wrapper_auto_sig --body "$body"
	_PUSH_CREATION_BODY="${_GH_WRAPPER_SIG_MODIFIED_ARGS[1]}"
	[[ -n "$_GH_WRAPPER_GENERATED_FOOTER" ]] || return 0
	managed_creator_label_args "$repo" "$_GH_WRAPPER_GENERATED_FOOTER" \
		_gh_current_user_allows_repo_write _gh_managed_label_names_snapshot _gh_managed_label_create_runner --label "$labels"
	_PUSH_CREATION_CREATOR_ARGS=(${_MANAGED_CREATOR_ARGS[@]+"${_MANAGED_CREATOR_ARGS[@]}"})
	return 0
}

# _push_create_issue: create a GitHub issue for task_id with race-condition guard.
# Sets _PUSH_CREATED_NUM on success (empty on failure/skip).
# Returns 0=created, 1=skipped (race), 2=error.
_push_create_issue() {
	local task_id="$1" repo="$2" todo_file="$3" title="$4" body="$5" labels="$6" assignee="$7"
	_PUSH_CREATED_NUM=""
	# GH#32608: auto-dispatch is worker-owned unless an implementation session
	# explicitly claims it later. Never carry a TODO assignee into creation: it
	# would project status:claimed and permanently block Pulse after publication.
	if [[ ",${labels}," == *",auto-dispatch,"* && -n "$assignee" ]]; then
		print_info "Ignoring assignee for $task_id — auto-dispatch entry is worker-owned"
		assignee=""
	fi

	_push_prepare_creation_labels "$labels" "$assignee" "$repo" || return 2
	local publication_state="$_PUSH_CREATION_STATE"
	local origin_label="$_PUSH_CREATION_ORIGIN"
	local all_labels="$_PUSH_CREATION_ALL_LABELS"

	# cool — belt-and-suspenders race guard right before creation
	local recheck
	recheck=$(gh_find_issue_by_title "$repo" "${task_id}:" "all" 500)
	if [[ -n "$recheck" && "$recheck" != "null" ]]; then
		add_gh_ref_to_todo "$task_id" "$recheck" "$todo_file"
		return 1
	fi

	# Both transports receive the same signed body and label arguments.
	_push_prepare_creation_body "$repo" "$body" "$all_labels"
	body="$_PUSH_CREATION_BODY"
	local -a args=("--repo" "$repo" "--title" "$title" "--body" "$body" "--label" "$all_labels")
	[[ -n "$assignee" ]] && args+=("--assignee" "$assignee")
	args+=(${_PUSH_CREATION_CREATOR_ARGS[@]+"${_PUSH_CREATION_CREATOR_ARGS[@]}"})

	# GH#15234 Fix 1: gh issue create may return empty stdout (e.g. when label
	# application fails after issue creation) while still creating the issue
	# server-side. Treat empty URL or non-zero exit as a soft failure and attempt
	# a recovery lookup before declaring an error. Stderr is merged into the
	# combined output for diagnostics without requiring a temp file.
	local url gh_exit combined
	{
		combined=$(gh issue create "${args[@]}" 2>&1) # aidevops-allow: raw-gh-wrapper
		gh_exit=$?
	} || true
	# t3039: REST fallback when GraphQL is exhausted.
	# _rest_should_fallback and _rest_issue_create are provided by
	# shared-gh-wrappers-rest-fallback.sh, sourced transitively via shared-constants.sh.
	if [[ $gh_exit -ne 0 ]] && _rest_should_fallback 2>/dev/null; then
		print_info "[INFO] gh-wrapper: GraphQL exhausted, retrying issue create via REST for $task_id"
		{
			combined=$(_rest_issue_create "${args[@]}" 2>&1)
			gh_exit=$?
		} || true
	fi
	if [[ $gh_exit -ne 0 && "$combined" == *"repository.labels"* && "$publication_state" == "$_PUSH_PUBLICATION_CANONICAL" ]]; then
		print_warning "Label lookup failed for $task_id; retrying issue creation without labels"
		{
			combined=$(_push_create_issue_without_labels "$repo" "$title" "$body" "$assignee")
			gh_exit=$?
		} || true
	fi
	# Extract URL from combined output (stdout URL appears first on success)
	url=$(echo "$combined" | grep -oE 'https://github\.com/[^ ]+/issues/[0-9]+' | head -1 || echo "")

	if [[ $gh_exit -ne 0 || -z "$url" ]]; then
		# Issue may have been created despite the error — check before failing.
		# Brief pause for API consistency before the recovery lookup.
		sleep 1
		local recovery
		recovery=$(gh_find_issue_by_title "$repo" "${task_id}:" "all" 500)
		if [[ -n "$recovery" && "$recovery" != "null" ]]; then
			print_warning "gh create exited $gh_exit but issue found via recovery: #$recovery"
			log_verbose "gh output: ${combined:0:200}"
			_PUSH_CREATED_NUM="$recovery"
			_push_verify_created_mapping "$task_id" "$repo" "$todo_file" \
				"$recovery" "$publication_state" "Recovered" || return 2
			return 0
		fi
		print_error "Failed to create issue for $task_id (exit $gh_exit): ${combined:0:200}"
		return 2
	fi

	local num
	num=$(echo "$url" | grep -oE '[0-9]+$' || echo "")
	[[ -n "$num" ]] && _PUSH_CREATED_NUM="$num"
	if [[ -n "$num" ]]; then
		_push_verify_created_mapping "$task_id" "$repo" "$todo_file" \
			"$num" "$publication_state" "Created" || return 2
	fi

	# t1970/t1984/t2157: auto-assign interactive origin issues (not auto-dispatch).
	# Worker issues follow status:claimed + pulse-managed assignment instead.
	# GH#32703: decide from the TODO intent ($labels). The pending-publication
	# projection strips auto-dispatch, so $all_labels would self-assign
	# worker-owned tasks and strand them after publication.
	[[ -n "$num" && -z "$assignee" && "$origin_label" == "origin:interactive" ]] &&
		_push_auto_assign_interactive "$num" "$repo" "$labels"

	# Mapping validation above must precede this lock mutation.
	[[ -n "$num" ]] && _push_lock_created_issue "$num" "$repo" "$origin_label"
	return 0
}

_push_prepare_creation_labels() {
	local labels="$1" assignee="$2" repo="$3"
	_PUSH_CREATION_STATE="${AIDEVOPS_PLANNING_PUBLICATION_STATE:-$_PUSH_PUBLICATION_CANONICAL}"
	if [[ "$_PUSH_CREATION_STATE" != "$_PUSH_PUBLICATION_PENDING" &&
		"$_PUSH_CREATION_STATE" != "$_PUSH_PUBLICATION_CANONICAL" ]]; then
		print_error "Invalid planning publication state: $_PUSH_CREATION_STATE"
		return 1
	fi
	if [[ "$_PUSH_CREATION_STATE" == "$_PUSH_PUBLICATION_PENDING" ]]; then
		labels=$(_push_pending_publication_labels "$labels")
	fi
	[[ -n "$labels" ]] && ensure_labels_exist "$labels" "$repo"
	local status_label="$_PUSH_STATUS_AVAILABLE"
	if [[ -n "$assignee" ]]; then
		status_label="status:claimed"
		# Must match _status_label_contract (shared-gh-wrappers-status.sh).
		gh_create_label "$repo" "$status_label" "F9D0C4" "Interactive implementation is actively claimed"
	fi
	_PUSH_CREATION_ORIGIN=$(session_origin_label)
	local _origin_color="C5DEF5"
	[[ "$_PUSH_CREATION_ORIGIN" == "origin:interactive" ]] && _origin_color="BFD4F2"
	gh_create_label "$repo" "$_PUSH_CREATION_ORIGIN" "$_origin_color" \
		"Created from ${_PUSH_CREATION_ORIGIN#origin:} session"
	_PUSH_CREATION_ALL_LABELS="${labels:+${labels},}${_PUSH_CREATION_ORIGIN}"
	if [[ "$_PUSH_CREATION_STATE" == "$_PUSH_PUBLICATION_CANONICAL" ||
		"$status_label" != "$_PUSH_STATUS_AVAILABLE" ]]; then
		_PUSH_CREATION_ALL_LABELS="${_PUSH_CREATION_ALL_LABELS},${status_label}"
	fi
	return 0
}

_push_verify_created_mapping() {
	local task_id="$1" repo="$2" todo_file="$3" issue_num="$4" publication_state="$5" verb="$6"
	if [[ "$publication_state" == "$_PUSH_PUBLICATION_PENDING" ]] &&
		! _push_verify_publication_pending "$issue_num" "$repo"; then
		print_error "${verb} #${issue_num}, but publication:pending could not be verified"
		return 1
	fi
	add_gh_ref_to_todo "$task_id" "$issue_num" "$todo_file"
	if ! require_task_issue_mapping "$task_id" "$todo_file" "$repo" "$issue_num"; then
		print_error "${verb} #${issue_num}, but immutable mapping validation failed"
		return 1
	fi
	return 0
}

_push_pending_publication_labels() {
	local labels="$1"
	local projected="" label=""
	while IFS= read -r label; do
		[[ -z "$label" || "$label" == "auto-dispatch" || "$label" == "$_PUSH_STATUS_AVAILABLE" || "$label" == "publication:pending" ]] && continue
		projected="${projected:+${projected},}${label}"
	done < <(printf '%s\n' "$labels" | tr ',' '\n')
	printf '%s\n' "${projected:+${projected},}publication:pending"
	return 0
}

_push_verify_publication_pending() {
	local issue_num="$1"
	local repo="$2"
	local pending
	pending=$(gh issue view "$issue_num" --repo "$repo" --json labels \
		--jq 'any(.labels[]?; .name == "publication:pending")' 2>/dev/null) || return 1
	grep -qx true <<<"$pending"
}

# GH#18041 (t1957): Collision detection — warn if a merged PR already uses
# this task ID. This catches task ID reuse (counter reset, fabricated IDs)
# before the issue is created, preventing permanent dispatch blocks.
# Extracted from _push_process_task to keep that function under the 100-line
# complexity gate (t2377 refactor).
_push_warn_if_task_id_collides() {
	local repo="$1" task_id="$2"
	local collision_pr
	# Planning PRs publish the task, not its implementation. Filter before
	# selecting evidence so a planning PR cannot hide a real ID collision.
	collision_pr=$(gh pr list --repo "$repo" --state merged --search "$task_id in:title" \
		--limit 100 --json number,url,title --jq "[.[] | select(.title | test(\"^${task_id}: plan([[:space:]]|$)\") | not)][0] | if . == null then empty else \"\(.number)|\(.url)\" end" 2>/dev/null) || collision_pr=""
	if [[ -n "$collision_pr" ]]; then
		local collision_num="${collision_pr%%|*}"
		local collision_url="${collision_pr#*|}"
		print_warning "TASK ID COLLISION: ${task_id} already used by merged PR #${collision_num} (${collision_url}). This issue will be blocked by the dedup guard. Re-ID the task with claim-task-id.sh."
	fi
	return 0
}

# =============================================================================
# cmd_push
# =============================================================================

_push_validate_targets() {
	local repo="$1" project_root="$2"
	shift 2
	local task_id brief_file declared
	for task_id in "$@"; do
		brief_file="$project_root/todo/tasks/${task_id}-brief.md"
		declared=$(task_brief_target_repo "$brief_file") || return 1
		task_require_target_repo "$declared" "$repo" "$brief_file" || return 1
	done
	return 0
}

cmd_push() {
	local target_task="${1:-}"
	# GH#34232: issue-first. The created issue body is composed from the brief,
	# so it leads and is dispatchable at creation; TODO.md/briefs are backups.
	# Callers whose bodies are template stubs (new-task batch) pass
	# AIDEVOPS_PLANNING_PUBLICATION_STATE=pending explicitly.
	if [[ -z "${AIDEVOPS_PLANNING_PUBLICATION_STATE:-}" ]]; then
		AIDEVOPS_PLANNING_PUBLICATION_STATE="$_PUSH_PUBLICATION_CANONICAL"
	fi
	_init_cmd || return 1
	local repo="$_CMD_REPO" todo_file="$_CMD_TODO" project_root="$_CMD_ROOT"

	# Guard: issue creation from TODO.md should only happen in ONE place to
	# prevent duplicates. CI (GitHub Actions issue-sync.yml) is the single
	# authority for bulk push. Local sessions use claim-task-id.sh (which
	# creates issues at claim time) or target a single task explicitly.
	#
	# The race condition: when TODO.md merges to main, both CI and local
	# pulse/supervisor run "push" simultaneously. Both see "no existing issue"
	# and both create one — producing duplicates (observed: t1365, t1366,
	# t1367, t1370.x, t1375.x all had duplicate issues).
	#
	# Fix: bulk push (no target_task) is CI-only unless --force-push is passed.
	# Single-task push (claim-task-id.sh path) is always allowed.
	if [[ -z "$target_task" && "${GITHUB_ACTIONS:-}" != "$_PUSH_BOOLEAN_TRUE" && "$FORCE_PUSH" != "$_PUSH_BOOLEAN_TRUE" ]]; then
		print_info "Bulk push skipped — CI is the single authority for issue creation from TODO.md"
		print_info "Use 'issue-sync-helper.sh push <task_id>' for single tasks, or --force-push to override"
		return 0
	fi
	if [[ "$FORCE_PUSH" == "$_PUSH_BOOLEAN_TRUE" && -z "$target_task" ]]; then
		print_info "FORCE_PUSH active — bypassing CI-only gate for bulk push (GH#20146 audit)"
	fi

	local tasks=()
	while IFS= read -r tid; do
		[[ -n "$tid" ]] && tasks+=("$tid")
	done < <(_push_build_task_list "$target_task" "$todo_file")

	[[ ${#tasks[@]} -eq 0 ]] && {
		print_info "No tasks to push"
		return 0
	}
	# Validate every brief before any label, TODO, or issue mutation, even in bulk.
	_push_validate_targets "$repo" "$project_root" "${tasks[@]}" || return 1

	print_info "Processing ${#tasks[@]} task(s) for push to $repo"
	gh_create_label "$repo" "$_PUSH_STATUS_AVAILABLE" "0E8A16" "Task is available for claiming"

	local created=0 skipped=0 failed=0 relationships_pending=0
	for task_id in "${tasks[@]}"; do
		local result
		if ! result=$(_push_process_task "$task_id" "$repo" "$todo_file" "$project_root"); then
			failed=$((failed + 1))
		fi
		[[ "$result" == *"CREATED"* ]] && created=$((created + 1))
		[[ "$result" == *"SKIPPED"* ]] && skipped=$((skipped + 1))
		[[ "$result" == *"RELATIONSHIPS_PENDING"* ]] && relationships_pending=$((relationships_pending + 1))
	done
	print_info "Push complete: $created created, $skipped skipped, $failed failed, $relationships_pending relationships pending"
	if [[ "$created" -gt 0 ]]; then
		# shellcheck source=./pulse-repo-dormancy.sh
		source "${SCRIPT_DIR}/pulse-repo-dormancy.sh"
		pulse_repo_wake "$repo" planning_publication || true
	fi
	if [[ $failed -gt 0 ]]; then
		print_error "Issue creation failed for $failed task(s); TODO.md still contains active task(s) without GitHub refs"
		return 1
	fi
	if [[ $relationships_pending -gt 0 ]]; then
		print_error "Relationship sync remains pending for $relationships_pending created task(s); durable refs were preserved. Recovery: rerun issue-sync-helper.sh relationships"
		return 2
	fi
	return 0
}
