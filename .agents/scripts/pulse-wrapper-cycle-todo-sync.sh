#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Pulse Wrapper Cycle -- TODO Sync
# =============================================================================
# Isolated-workspace TODO ref sync helpers (planning-intent resolver stays in the orchestrator).
# Split from pulse-wrapper-cycle.sh (GH#43654); function bodies moved verbatim.
#
# Usage: source "${SCRIPT_DIR}/pulse-wrapper-cycle-todo-sync.sh"
#
# Part of aidevops framework: https://aidevops.sh


# Include guard
[[ -n "${_PULSE_WRAPPER_CYCLE_TODO_SYNC_LIB_LOADED:-}" ]] && return 0
_PULSE_WRAPPER_CYCLE_TODO_SYNC_LIB_LOADED=1

#######################################
# _pulse_create_todo_sync_workspace
#
# Clone the current remote default branch into an isolated automation
# workspace. The registered human checkout is used only to resolve its remote.
#######################################
_pulse_create_todo_sync_workspace() {
	local repo_path="$1"
	local repo_slug="$2"
	local remote_url=""
	local remote_name="origin" configured_remote="" github_path=""
	: "$repo_slug"
	if [[ -f "${repo_path}/.aidevops.json" ]]; then
		configured_remote=$(jq -r '.remote // empty' "${repo_path}/.aidevops.json" 2>/dev/null || true)
		[[ -z "$configured_remote" ]] || remote_name="$configured_remote"
	fi
	remote_url=$(git -C "$repo_path" remote get-url "$remote_name" 2>/dev/null) || return 1
	[[ -n "$remote_url" ]] || return 1
	# Launchd has no SSH agent; GitHub HTTPS authenticates through the gh
	# helper that sync_todo_refs_for_repo installs process-locally (GH#34511).
	# Match only GitHub's standard SSH forms, preserving all other remotes.
	if [[ "$remote_url" =~ ^(git@github[.]com:|ssh://git@github[.]com/)([^/[:space:]]+/[^/[:space:]]+)$ ]]; then
		github_path="${BASH_REMATCH[2]}"
		remote_url="https://github.com/${github_path%.git}.git"
	fi
	declare -F _ptsw_create_workspace >/dev/null 2>&1 || return 1
	_ptsw_create_workspace "$remote_url"
	return $?
}

_pulse_todo_sync_exit_cleanup() {
	local original_rc="$1"
	local workspace_root="$2"
	local repo_slug="$3"
	local lifecycle_stage="$4"
	local owner_pid="$5"
	local owner_start="$6"
	local workspace_identity=""
	[[ -n "$workspace_root" ]] || return "$original_rc"
	workspace_identity=$(_ptsw_safe_identity "$workspace_root")
	if _ptsw_remove_owned_workspace "$workspace_root" "$owner_pid" "$owner_start"; then
		printf '[pulse-wrapper] TODO ref sync workspace cleanup outcome=removed stage=%s repo=%s workspace=%s\n' \
			"$lifecycle_stage" "$repo_slug" "$workspace_identity" >>"$WRAPPER_LOGFILE"
	else
		printf '[pulse-wrapper] TODO ref sync workspace cleanup outcome=failure stage=%s repo=%s workspace=%s\n' \
			"$lifecycle_stage" "$repo_slug" "$workspace_identity" >>"$WRAPPER_LOGFILE"
	fi
	return "$original_rc"
}

_pulse_run_issue_sync_stage() {
	local script_dir="$1"
	local stage="$2"
	local repo_slug="$3"
	local workspace="$4"
	"$BASH" "${script_dir}/issue-sync-helper.sh" "$stage" \
		--repo "$repo_slug" --project-root "$workspace" 2>&1
	return $?
}

_pulse_todo_sync_exact_default_snapshot() {
	local workspace="$1"
	local cloned_branch="$2"
	local expected_sha="$3"
	local head_sha="" remote_sha="" remote_snapshot=""
	local authoritative_branch="" authoritative_sha=""
	local field1="" field2="" field3=""
	_PULSE_TODO_SNAPSHOT_CLASS="invalid_metadata"
	_PULSE_TODO_SNAPSHOT_WAKE="valid_clone_metadata"
	[[ -n "$workspace" && -n "$cloned_branch" && -n "$expected_sha" ]] || return 20
	head_sha=$(git -C "$workspace" rev-parse HEAD 2>/dev/null) || return 20
	if [[ "$head_sha" != "$expected_sha" ]]; then
		_PULSE_TODO_SNAPSHOT_CLASS="workspace_head_changed"
		_PULSE_TODO_SNAPSHOT_WAKE="fresh_workspace_at_recorded_head"
		return 21
	fi

	# Re-resolve the remote HEAD on every validation attempt. The clone's local
	# origin/HEAD and fetch refspec are not authoritative after a default-branch
	# rename, and collapsing this lookup with a real tip advance caused identical
	# workspace recreations to consume the only retry (GH#32020).
	if ! remote_snapshot=$(git -C "$workspace" ls-remote --symref origin HEAD 2>/dev/null); then
		_PULSE_TODO_SNAPSHOT_CLASS="remote_resolution_failed"
		_PULSE_TODO_SNAPSHOT_WAKE="remote_default_lookup_succeeds"
		return 22
	fi
	while IFS=$'\t ' read -r field1 field2 field3; do
		if [[ "$field1" == "ref:" && "$field2" == refs/heads/* && "$field3" == "HEAD" ]]; then
			authoritative_branch="${field2#refs/heads/}"
		elif [[ "$field2" == "HEAD" && "$field1" =~ ^[0-9a-f]{40}$ ]]; then
			authoritative_sha="$field1"
		fi
	done <<<"$remote_snapshot"
	if [[ -z "$authoritative_branch" || -z "$authoritative_sha" ]]; then
		_PULSE_TODO_SNAPSHOT_CLASS="remote_identity_incomplete"
		_PULSE_TODO_SNAPSHOT_WAKE="remote_default_identity_available"
		return 22
	fi
	if [[ "$cloned_branch" != "$authoritative_branch" ]]; then
		_PULSE_TODO_SNAPSHOT_CLASS="wrong_branch_binding"
		_PULSE_TODO_SNAPSHOT_WAKE="clone_binds_authoritative_default"
		return 23
	fi
	if ! git -C "$workspace" fetch --quiet origin \
		"+refs/heads/${authoritative_branch}:refs/remotes/origin/${authoritative_branch}" \
		>/dev/null 2>&1; then
		_PULSE_TODO_SNAPSHOT_CLASS="fetch_failed"
		_PULSE_TODO_SNAPSHOT_WAKE="authoritative_default_fetch_succeeds"
		return 22
	fi
	remote_sha=$(git -C "$workspace" rev-parse \
		"refs/remotes/origin/${authoritative_branch}" 2>/dev/null) || {
		_PULSE_TODO_SNAPSHOT_CLASS="tracking_ref_unavailable"
		_PULSE_TODO_SNAPSHOT_WAKE="authoritative_tracking_ref_available"
		return 24
	}
	if [[ "$remote_sha" != "$authoritative_sha" ]]; then
		_PULSE_TODO_SNAPSHOT_CLASS="stale_tracking_ref"
		_PULSE_TODO_SNAPSHOT_WAKE="tracking_ref_matches_authoritative_tip"
		return 24
	fi
	if [[ "$head_sha" != "$remote_sha" ]]; then
		_PULSE_TODO_SNAPSHOT_CLASS="remote_advanced"
		_PULSE_TODO_SNAPSHOT_WAKE="fresh_workspace_at_remote_tip"
		return 25
	fi
	_PULSE_TODO_SNAPSHOT_CLASS="exact"
	_PULSE_TODO_SNAPSHOT_WAKE="none"
	return 0
}

_pulse_todo_sync_parallelism() {
	local parallelism="${PULSE_TODO_SYNC_PARALLELISM:-4}"
	[[ "$parallelism" =~ ^[1-9][0-9]*$ ]] || parallelism=4
	if [[ "$parallelism" -gt 8 ]]; then
		parallelism=8
	fi
	printf '%s\n' "$parallelism"
	return 0
}

_pulse_todo_sync_repo_timeout() {
	local stage_timeout="${PRE_RUN_STAGE_TIMEOUT:-600}"
	local repo_timeout="${PULSE_TODO_SYNC_REPO_TIMEOUT:-600}"
	[[ "$stage_timeout" =~ ^[1-9][0-9]*$ ]] || stage_timeout=600
	[[ "$repo_timeout" =~ ^[1-9][0-9]*$ ]] || repo_timeout=600
	if [[ "$repo_timeout" -gt "$stage_timeout" ]]; then
		repo_timeout="$stage_timeout"
	fi
	printf '%s\n' "$repo_timeout"
	return 0
}

_pulse_todo_sync_retry_timeout() {
	local repo_timeout="$1"
	local retry_timeout="${PULSE_TODO_SYNC_RETRY_TIMEOUT:-60}"
	[[ "$repo_timeout" =~ ^[1-9][0-9]*$ ]] || return 1
	[[ "$retry_timeout" =~ ^[1-9][0-9]*$ ]] || retry_timeout=60
	if [[ "$retry_timeout" -gt "$repo_timeout" ]]; then
		retry_timeout="$repo_timeout"
	fi
	printf '%s\n' "$retry_timeout"
	return 0
}

_pulse_todo_sync_deadline_guard() {
	local guard_seconds="${PULSE_TODO_SYNC_DEADLINE_GUARD_S:-}"
	if [[ "$guard_seconds" =~ ^[0-9]+$ ]]; then
		printf '%s\n' "$guard_seconds"
		return 0
	fi
	# GH#43742: allow once for reaping, descendant cleanup, and atomic state
	# publication (following pulse-prefetch-orchestration.sh:23-36). Under an
	# enclosing stage deadline, reserve 15s (matching _pulse_stage_cycle_timeout's
	# deferral floor and inner watchdog kill cleanup); standalone calls retain 5s.
	if [[ "${PULSE_STAGE_DEADLINE_EPOCH:-}" =~ ^[1-9][0-9]*$ ]]; then
		local stage_reserve="${PULSE_TODO_SYNC_STAGE_RESERVE_S:-15}"
		[[ "$stage_reserve" =~ ^[0-9]+$ ]] || stage_reserve=15
		printf '%s\n' "$stage_reserve"
		return 0
	fi
	printf '5\n'
	return 0
}

_pulse_todo_sync_deadline_remaining() {
	local aggregate_deadline="$1"
	local now="" remaining=0 guard_seconds=""
	[[ "$aggregate_deadline" =~ ^[1-9][0-9]*$ ]] || return 1
	guard_seconds=$(_pulse_todo_sync_deadline_guard) || return 1
	now=$(date +%s) || return 1
	[[ "$now" =~ ^[1-9][0-9]*$ ]] || return 1
	remaining=$((aggregate_deadline - now - guard_seconds))
	[[ "$remaining" -gt 0 ]] || return 1
	printf '%s\n' "$remaining"
	return 0
}

_pulse_todo_sync_resolve_deadline() {
	local started="$1"
	local stage_timeout="$2"
	local deadline=$((started + stage_timeout))
	local reason="aggregate_budget"
	local cycle_remaining="" cycle_deadline=0 stage_deadline="${PULSE_STAGE_DEADLINE_EPOCH:-}"
	if declare -F _pulse_cycle_remaining_seconds >/dev/null 2>&1 &&
		cycle_remaining=$(_pulse_cycle_remaining_seconds "${AIDEVOPS_PULSE_CYCLE_FINALISE_RESERVE_S:-90}"); then
		if [[ "$cycle_remaining" =~ ^-?[0-9]+$ ]]; then
			cycle_deadline=$((started + cycle_remaining))
			[[ "$cycle_deadline" -ge 1 ]] || cycle_deadline=1
			if [[ "$cycle_deadline" -lt "$deadline" ]]; then
				deadline="$cycle_deadline"
				reason="cycle_budget"
			fi
		fi
	fi
	if [[ "$stage_deadline" =~ ^[1-9][0-9]*$ && "$stage_deadline" -lt "$deadline" ]]; then
		deadline="$stage_deadline"
		reason="cycle_budget"
	fi
	_PULSE_TODO_AGGREGATE_DEADLINE="$deadline"
	_PULSE_TODO_DEADLINE_REASON="$reason"
	return 0
}

_pulse_todo_sync_initial_timeout() {
	local repo_timeout="$1"
	local retry_timeout="$2"
	local aggregate_deadline="${3:-}"
	local remaining_timeout="" initial_timeout="$repo_timeout"
	if [[ "$aggregate_deadline" =~ ^[1-9][0-9]*$ ]]; then
		remaining_timeout=$(_pulse_todo_sync_deadline_remaining "$aggregate_deadline") || return 1
		if [[ "$remaining_timeout" -le "$retry_timeout" ]]; then
			initial_timeout=$((remaining_timeout / 2))
		else
			initial_timeout=$((remaining_timeout - retry_timeout))
		fi
		if [[ "$initial_timeout" -gt "$repo_timeout" ]]; then
			initial_timeout="$repo_timeout"
		fi
		[[ "$initial_timeout" -gt 0 ]] || return 1
	fi
	printf '%s\n' "$initial_timeout"
	return 0
}

_pulse_refresh_and_sync_todo_repo() {
	local repo_slug="$1"
	local repo_path="$2"
	_pulse_refresh_repo "$repo_path" || true
	sync_todo_refs_for_repo "$repo_slug" "$repo_path"
	return $?
}

_pulse_todo_sync_log_attempt_outcome() {
	local repo_slug="$1"
	local job_index="$2"
	local requested_timeout="$3"
	local sync_rc="$4"
	local stage_outcome="$5"
	local stage_timeout="$6"
	local stage_duration="$7"
	local attempt_suffix="${8:-}"
	local effective_timeout="${stage_timeout:-$requested_timeout}"
	local elapsed_suffix=""

	if [[ "$sync_rc" -eq 124 && "$stage_outcome" == "deferred" ]]; then
		printf '[pulse-wrapper] TODO ref sync status=skipped reason=cycle_budget repo=%s job=%s%s\n' \
			"$repo_slug" "$job_index" "$attempt_suffix" >>"$WRAPPER_LOGFILE"
		# EX_TEMPFAIL: the parent prioritises budget-deferred repos next cycle.
		return 75
	fi
	if [[ "$sync_rc" -eq 124 || "$sync_rc" -eq 137 || "$sync_rc" -eq 143 ]]; then
		if [[ "$stage_duration" =~ ^[0-9]+$ ]]; then
			elapsed_suffix=" elapsed=${stage_duration}s"
		fi
		printf '[pulse-wrapper] TODO ref sync status=timeout repo=%s timeout=%ss rc=%s%s%s\n' \
			"$repo_slug" "$effective_timeout" "$sync_rc" "$attempt_suffix" "$elapsed_suffix" >>"$WRAPPER_LOGFILE"
	fi
	return "$sync_rc"
}

_pulse_sync_todo_repo_bounded() {
	local repo_slug="$1"
	local repo_path="$2"
	local repo_timeout="$3"
	local job_index="$4"
	local aggregate_deadline="${5:-}"
	local budget_reason="${6:-aggregate_budget}"
	local sync_rc=0 retry_timeout="" remaining_timeout="" initial_timeout=""
	retry_timeout=$(_pulse_todo_sync_retry_timeout "$repo_timeout") || return 1
	initial_timeout=$(_pulse_todo_sync_initial_timeout "$repo_timeout" "$retry_timeout" "$aggregate_deadline") || {
		printf '[pulse-wrapper] TODO ref sync status=skipped reason=%s repo=%s job=%s\n' \
			"$budget_reason" "$repo_slug" "$job_index" >>"$WRAPPER_LOGFILE"
		# EX_TEMPFAIL: the parent prioritises budget-skipped repos next cycle.
		return 75
	}
	_PULSE_STAGE_LAST_OUTCOME=""
	_PULSE_STAGE_LAST_TIMEOUT=""
	_PULSE_STAGE_LAST_DURATION=""
	if declare -F run_stage_with_timeout >/dev/null 2>&1; then
		run_stage_with_timeout "sync_todo_refs_repo_${job_index}" "$initial_timeout" \
			_pulse_refresh_and_sync_todo_repo "$repo_slug" "$repo_path" || sync_rc=$?
	else
		_pulse_refresh_and_sync_todo_repo "$repo_slug" "$repo_path" || sync_rc=$?
	fi
	_pulse_todo_sync_log_attempt_outcome \
		"$repo_slug" "$job_index" "$initial_timeout" "$sync_rc" \
		"${_PULSE_STAGE_LAST_OUTCOME:-}" "${_PULSE_STAGE_LAST_TIMEOUT:-}" \
		"${_PULSE_STAGE_LAST_DURATION:-}" "" || sync_rc=$?
	if [[ "$sync_rc" -eq 25 ]]; then
		if [[ "$aggregate_deadline" =~ ^[1-9][0-9]*$ ]]; then
			remaining_timeout=$(_pulse_todo_sync_deadline_remaining "$aggregate_deadline") || {
				printf '[pulse-wrapper] TODO ref sync status=retry_exhausted reason=%s repo=%s job=%s\n' \
					"$budget_reason" "$repo_slug" "$job_index" >>"$WRAPPER_LOGFILE"
				# EX_TEMPFAIL: budget-skipped repos are prioritised next cycle.
				return 75
			}
			if [[ "$remaining_timeout" -lt "$retry_timeout" ]]; then
				retry_timeout="$remaining_timeout"
			fi
		fi
		printf '[pulse-wrapper] TODO ref sync status=retrying repo=%s attempt=2 reason=remote_advanced timeout=%ss\n' \
			"$repo_slug" "$retry_timeout" >>"$WRAPPER_LOGFILE"
		sync_rc=0
		_PULSE_STAGE_LAST_OUTCOME=""
		_PULSE_STAGE_LAST_TIMEOUT=""
		_PULSE_STAGE_LAST_DURATION=""
		if declare -F run_stage_with_timeout >/dev/null 2>&1; then
			run_stage_with_timeout "sync_todo_refs_repo_${job_index}" "$retry_timeout" \
				sync_todo_refs_for_repo "$repo_slug" "$repo_path" || sync_rc=$?
		else
			sync_todo_refs_for_repo "$repo_slug" "$repo_path" || sync_rc=$?
		fi
		_pulse_todo_sync_log_attempt_outcome \
			"$repo_slug" "$job_index" "$retry_timeout" "$sync_rc" \
			"${_PULSE_STAGE_LAST_OUTCOME:-}" "${_PULSE_STAGE_LAST_TIMEOUT:-}" \
			"${_PULSE_STAGE_LAST_DURATION:-}" " attempt=2" || sync_rc=$?
		if [[ "$sync_rc" -eq 25 ]]; then
			printf '[pulse-wrapper] TODO ref sync status=retry_exhausted repo=%s reason=remote_advanced wake=fresh_workspace_at_remote_tip\n' \
				"$repo_slug" >>"$WRAPPER_LOGFILE"
		fi
	fi
	return "$sync_rc"
}

_pulse_todo_sync_state_file() {
	printf '%s\n' "${AIDEVOPS_PULSE_TODO_SYNC_STATE_FILE:-${HOME}/.aidevops/.agent-workspace/work/pulse-todo-sync-state.json}"
	return 0
}

_pulse_todo_sync_load_priority() {
	local state_file="$1"
	[[ -f "$state_file" ]] || return 0
	jq -r '(.priority // [])[]? | select(type == "string" and length > 0)' \
		"$state_file" 2>/dev/null || true
	return 0
}

_pulse_todo_sync_load_cursor() {
	local state_file="$1"
	local cursor="0"
	if [[ -f "$state_file" ]]; then
		cursor=$(jq -r '(.cursor // 0) | if type == "number" and . >= 0 then floor else 0 end' \
			"$state_file" 2>/dev/null || true)
	fi
	[[ "$cursor" =~ ^[0-9]+$ ]] || cursor=0
	printf '%s\n' "$cursor"
	return 0
}

_pulse_todo_sync_in_list() {
	local needle="$1"
	shift
	local item=""
	for item in "$@"; do
		[[ "$item" == "$needle" ]] && return 0
	done
	return 1
}

_pulse_todo_sync_order_repos() {
	local state_file="$1"
	local raw_rows="" line="" slug="" priority_lines="" cursor="0"
	local i=0 j=0 idx=0 offset=0 rem_count=0
	local -a all_slugs=() all_rows=() priority=() emitted=() remaining=()
	# Read the candidate rows from stdin so the caller keeps the canonical
	# maintenance/pulse/local-only selector inline (test-maintenance-selector-contract).
	raw_rows=$(cat)
	[[ -n "$raw_rows" ]] || return 0
	while IFS= read -r line; do
		[[ -n "$line" ]] || continue
		all_slugs+=("${line%%|*}")
		all_rows+=("$line")
	done <<<"$raw_rows"
	priority_lines=$(_pulse_todo_sync_load_priority "$state_file")
	while IFS= read -r slug; do
		[[ -n "$slug" ]] || continue
		priority+=("$slug")
	done <<<"$priority_lines"
	# Repos that timed out or were skipped for aggregate_budget run first so
	# they receive a full budget slice before the tail repos (GH#41952).
	for ((i = 0; i < ${#priority[@]}; i++)); do
		slug="${priority[$i]}"
		_pulse_todo_sync_in_list "$slug" "${all_slugs[@]+"${all_slugs[@]}"}" || continue
		_pulse_todo_sync_in_list "$slug" "${emitted[@]+"${emitted[@]}"}" && continue
		for ((j = 0; j < ${#all_slugs[@]}; j++)); do
			if [[ "${all_slugs[$j]}" == "$slug" ]]; then
				printf '%s\n' "${all_rows[$j]}"
				break
			fi
		done
		emitted+=("$slug")
	done
	for ((i = 0; i < ${#all_slugs[@]}; i++)); do
		if ! _pulse_todo_sync_in_list "${all_slugs[$i]}" "${emitted[@]+"${emitted[@]}"}"; then
			remaining+=("${all_rows[$i]}")
		fi
	done
	# Round-robin rotation: remaining repos start at the persisted cursor so no
	# fixed repos.json index is always served first across consecutive cycles.
	rem_count=${#remaining[@]}
	if [[ "$rem_count" -gt 0 ]]; then
		cursor=$(_pulse_todo_sync_load_cursor "$state_file")
		offset=$((cursor % rem_count))
		for ((i = 0; i < rem_count; i++)); do
			idx=$(((offset + i) % rem_count))
			printf '%s\n' "${remaining[$idx]}"
		done
	fi
	return 0
}

_pulse_todo_sync_save_state() {
	local state_file="$1"
	local next_cursor="$2"
	shift 2
	local state_dir="" tmp_file="" priority_json=""
	[[ "$next_cursor" =~ ^[0-9]+$ ]] || next_cursor=0
	state_dir="${state_file%/*}"
	[[ "$state_dir" != "$state_file" ]] || state_dir="."
	mkdir -p "$state_dir" 2>/dev/null || return 0
	priority_json=$(printf '%s\n' "$@" | jq -R -s '
		split("\n")
		| map(select(length > 0))
		| reduce .[] as $slug ([]; if index($slug) then . else . + [$slug] end)
	' 2>/dev/null || true)
	[[ -n "$priority_json" ]] || priority_json="[]"
	tmp_file="${state_file}.tmp.${BASHPID:-$$}"
	if jq -cn --argjson priority "$priority_json" --argjson cursor "$next_cursor" \
		'{priority: $priority, cursor: $cursor}' >"$tmp_file" 2>/dev/null; then
		mv "$tmp_file" "$state_file" 2>/dev/null || rm -f "$tmp_file" 2>/dev/null || true
	else
		rm -f "$tmp_file" 2>/dev/null || true
	fi
	return 0
}

_pulse_todo_sync_checkpoint_state() {
	local state_file="$1"
	local next_cursor="$2"
	local next_unscheduled_idx="$3"
	local idx=0
	local -a snapshot=()
	if [[ "${#_PULSE_TODO_PRIORITY_SLUGS[@]}" -gt 0 ]]; then
		snapshot+=("${_PULSE_TODO_PRIORITY_SLUGS[@]}")
	fi
	if [[ "${#_PULSE_TODO_ACTIVE_SLUGS[@]}" -gt 0 ]]; then
		snapshot+=("${_PULSE_TODO_ACTIVE_SLUGS[@]}")
	fi
	for ((idx = next_unscheduled_idx; idx < ${#_PULSE_TODO_ELIGIBLE_SLUGS[@]}; idx++)); do
		snapshot+=("${_PULSE_TODO_ELIGIBLE_SLUGS[$idx]}")
	done
	_pulse_todo_sync_save_state "$state_file" "$next_cursor" "${snapshot[@]+"${snapshot[@]}"}"
	return 0
}

_pulse_todo_sync_record_result() {
	local slug="$1"
	local job_rc="$2"
	# 0 = synced/noop; 5 = cleanly deferred for active strict checks or open-PR
	# TODO.md conflict (GH#43714) — neither is a batch failure or starvation.
	[[ "$job_rc" -ne 0 && "$job_rc" -ne 5 ]] || return 0
	_PULSE_TODO_SYNC_FAILURES=$((_PULSE_TODO_SYNC_FAILURES + 1))
	case "$job_rc" in
	75 | 124 | 137 | 143)
		# EX_TEMPFAIL (aggregate/cycle budget) and timeout/termination statuses are
		# the starvation signals persisted for the next cycle (GH#41952).
		_PULSE_TODO_PRIORITY_SLUGS+=("$slug")
		;;
	esac
	return 0
}

_pulse_todo_sync_record_unscheduled() {
	local start_idx="$1"
	local budget_reason="$2"
	local idx=0 slug=""
	for ((idx = start_idx; idx < ${#_PULSE_TODO_ELIGIBLE_SLUGS[@]}; idx++)); do
		slug="${_PULSE_TODO_ELIGIBLE_SLUGS[$idx]}"
		printf '[pulse-wrapper] TODO ref sync status=skipped reason=%s repo=%s\n' \
			"$budget_reason" "$slug" >>"$WRAPPER_LOGFILE"
		_pulse_todo_sync_record_result "$slug" 75
	done
	return 0
}

_pulse_todo_sync_reap_slots() {
	local block_until_one="${1:-0}"
	local idx=0 pid="" slug="" job_rc=0 reaped=0
	local -a next_pids=()
	local -a next_slugs=()

	while [[ "${#_PULSE_TODO_ACTIVE_PIDS[@]}" -gt 0 ]]; do
		next_pids=()
		next_slugs=()
		reaped=0
		for ((idx = 0; idx < ${#_PULSE_TODO_ACTIVE_PIDS[@]}; idx++)); do
			pid="${_PULSE_TODO_ACTIVE_PIDS[$idx]}"
			slug="${_PULSE_TODO_ACTIVE_SLUGS[$idx]}"
			if ! kill -0 "$pid" 2>/dev/null; then
				job_rc=0
				wait "$pid" || job_rc=$?
				_pulse_todo_sync_record_result "$slug" "$job_rc"
				reaped=1
			else
				next_pids+=("$pid")
				next_slugs+=("$slug")
			fi
		done
		_PULSE_TODO_ACTIVE_PIDS=("${next_pids[@]+"${next_pids[@]}"}")
		_PULSE_TODO_ACTIVE_SLUGS=("${next_slugs[@]+"${next_slugs[@]}"}")
		if [[ "$reaped" -eq 1 && -n "${_PULSE_TODO_STATE_FILE:-}" ]]; then
			_pulse_todo_sync_checkpoint_state \
				"$_PULSE_TODO_STATE_FILE" \
				"${_PULSE_TODO_NEXT_CURSOR:-0}" \
				"${_PULSE_TODO_NEXT_UNSCHEDULED_IDX:-0}"
		fi
		if [[ "$block_until_one" -eq 0 || "$reaped" -eq 1 || "${#_PULSE_TODO_ACTIVE_PIDS[@]}" -eq 0 ]]; then
			break
		fi
		sleep 0.05
	done
	return 0
}

#######################################
# sync_todo_refs_all_repos
#
# Refresh local TODO.md state for every pulse-enabled repo before dependency
# graph construction. This keeps closed GitHub blockers from being interpreted
# through stale local task ledgers during the same pulse cycle.
#######################################
sync_todo_refs_all_repos() {
	local repos_json="${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}"
	local repo_slug="" repo_path="" repo_role="" state_file="" ordered_rows="" state_cursor="0"
	local parallelism="" repo_timeout="" retry_timeout="" stage_timeout="" aggregate_started=""
	local aggregate_deadline="" budget_reason="aggregate_budget" scheduled=0 eligible_count=0
	local idx=0 next_cursor=0
	local -a eligible_paths=()
	_PULSE_TODO_ACTIVE_PIDS=()
	_PULSE_TODO_ACTIVE_SLUGS=()
	_PULSE_TODO_PRIORITY_SLUGS=()
	_PULSE_TODO_ELIGIBLE_SLUGS=()
	_PULSE_TODO_SYNC_FAILURES=0
	_PULSE_TODO_STATE_FILE=""
	_PULSE_TODO_NEXT_CURSOR=0
	_PULSE_TODO_NEXT_UNSCHEDULED_IDX=0

	[[ -f "$repos_json" ]] || return 0
	parallelism=$(_pulse_todo_sync_parallelism)
	repo_timeout=$(_pulse_todo_sync_repo_timeout)
	retry_timeout=$(_pulse_todo_sync_retry_timeout "$repo_timeout") || return 1
	stage_timeout="${PRE_RUN_STAGE_TIMEOUT:-600}"
	[[ "$stage_timeout" =~ ^[1-9][0-9]*$ ]] || stage_timeout=600
	aggregate_started=$(date +%s) || return 1
	[[ "$aggregate_started" =~ ^[1-9][0-9]*$ ]] || return 1
	_pulse_todo_sync_resolve_deadline "$aggregate_started" "$stage_timeout"
	aggregate_deadline="$_PULSE_TODO_AGGREGATE_DEADLINE"
	budget_reason="$_PULSE_TODO_DEADLINE_REASON"
	state_file=$(_pulse_todo_sync_state_file)
	state_cursor=$(_pulse_todo_sync_load_cursor "$state_file")
	ordered_rows=$(jq -r '.initialized_repos[] | select(.maintenance != false and .pulse == true and (.local_only // false) == false and .slug != "" and .path != "") | [.slug, .path, (.role // "")] | join("|")' "$repos_json" 2>/dev/null | _pulse_todo_sync_order_repos "$state_file" || true)
	while IFS='|' read -r repo_slug repo_path repo_role; do
		[[ -n "$repo_slug" && -n "$repo_path" ]] || continue
		if [[ "$repo_role" == "contributor" ]]; then
			printf '[pulse-wrapper] TODO ref sync status=skipped reason=contributor_role repo=%s\n' \
				"$repo_slug" >>"$WRAPPER_LOGFILE"
			continue
		fi
		repo_path="${repo_path/#\~/$HOME}"
		[[ -d "$repo_path" ]] || continue
		_PULSE_TODO_ELIGIBLE_SLUGS+=("$repo_slug")
		eligible_paths+=("$repo_path")
	done <<<"$ordered_rows"

	eligible_count=${#_PULSE_TODO_ELIGIBLE_SLUGS[@]}
	if [[ "$eligible_count" -gt 0 ]]; then
		next_cursor=$(((state_cursor + 1) % eligible_count))
	fi
	_PULSE_TODO_STATE_FILE="$state_file"
	_PULSE_TODO_NEXT_CURSOR="$next_cursor"
	_PULSE_TODO_NEXT_UNSCHEDULED_IDX=0
	# GH#43742: persist unfinished and unscheduled eligible repos from the parent
	# before launching any child so a hard kill cannot drop priority state.
	if [[ "$eligible_count" -gt 0 ]]; then
		_pulse_todo_sync_checkpoint_state "$state_file" "$next_cursor" 0
	fi

	for ((idx = 0; idx < eligible_count; idx++)); do
		repo_slug="${_PULSE_TODO_ELIGIBLE_SLUGS[$idx]}"
		repo_path="${eligible_paths[$idx]}"
		while [[ "${#_PULSE_TODO_ACTIVE_PIDS[@]}" -ge "$parallelism" ]]; do
			_pulse_todo_sync_reap_slots 1
		done
		if ! _pulse_todo_sync_initial_timeout "$repo_timeout" "$retry_timeout" "$aggregate_deadline" >/dev/null; then
			break
		fi
		scheduled=$((scheduled + 1))
		_PULSE_TODO_NEXT_UNSCHEDULED_IDX=$((idx + 1))
		_pulse_sync_todo_repo_bounded "$repo_slug" "$repo_path" "$repo_timeout" "$scheduled" "$aggregate_deadline" "$budget_reason" &
		_PULSE_TODO_ACTIVE_PIDS+=("$!")
		_PULSE_TODO_ACTIVE_SLUGS+=("$repo_slug")
	done

	while [[ "${#_PULSE_TODO_ACTIVE_PIDS[@]}" -gt 0 ]]; do
		_pulse_todo_sync_reap_slots 1
	done
	if [[ "$_PULSE_TODO_NEXT_UNSCHEDULED_IDX" -lt "$eligible_count" ]]; then
		_pulse_todo_sync_record_unscheduled "$_PULSE_TODO_NEXT_UNSCHEDULED_IDX" "$budget_reason"
		_PULSE_TODO_NEXT_UNSCHEDULED_IDX="$eligible_count"
	fi
	_pulse_todo_sync_save_state "$state_file" "$next_cursor" "${_PULSE_TODO_PRIORITY_SLUGS[@]+"${_PULSE_TODO_PRIORITY_SLUGS[@]}"}"
	echo "[pulse-wrapper] TODO ref sync batch completed scheduled=${scheduled} failures=${_PULSE_TODO_SYNC_FAILURES} parallelism=${parallelism} per_repo_timeout=${repo_timeout}s" >>"$WRAPPER_LOGFILE"
	[[ "$_PULSE_TODO_SYNC_FAILURES" -eq 0 ]]
	return $?
}
