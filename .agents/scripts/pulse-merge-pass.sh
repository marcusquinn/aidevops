#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# pulse-merge-pass.sh — Deterministic merge-pass checkpoint orchestration
# =============================================================================
# Provides checkpoint, PR cursor, graceful-budget, and all-repository pass
# helpers for pulse-merge-process.sh.
#
# Usage: source "${SCRIPT_DIR}/pulse-merge-pass.sh"
# Part of aidevops framework: https://aidevops.sh

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_PULSE_MERGE_PASS_LOADED:-}" ]] && return 0
_PULSE_MERGE_PASS_LOADED=1
_PMP_REWORK_LABEL="needs-review-fixes"

if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_pmp_pass_path="${BASH_SOURCE[0]%/*}"
	[[ "$_pmp_pass_path" == "${BASH_SOURCE[0]}" ]] && _pmp_pass_path="."
	SCRIPT_DIR="$(cd "$_pmp_pass_path" && pwd)"
	unset _pmp_pass_path
fi

_pmp_write_merge_checkpoint() {
	local checkpoint_file="$1"
	local repo_slug="$2"
	local checkpoint_dir=""

	[[ -n "$checkpoint_file" && -n "$repo_slug" ]] || return 0
	checkpoint_dir="${checkpoint_file%/*}"
	if [[ -n "$checkpoint_dir" && "$checkpoint_dir" != "$checkpoint_file" ]]; then
		mkdir -p "$checkpoint_dir" 2>/dev/null || return 0
	fi
	printf '%s\n' "$repo_slug" >"$checkpoint_file" 2>/dev/null || true
	return 0
}

_pmp_clear_merge_checkpoint() {
	local checkpoint_file="$1"

	[[ -n "$checkpoint_file" ]] || return 0
	rm -f "$checkpoint_file" 2>/dev/null || true
	return 0
}

# PR cursor files hold one `repo|next_index|last_pr|next_pr` line per repository
# so a repo paused mid-walk keeps its position while other repos are visited
# (GH#38213). Single-line files from older versions remain valid.

# Print the cursor line for one repo (nothing when absent).
_pmp_merge_pr_cursor_line_for_repo() {
	local cursor_file="$1"
	local repo_slug="$2"
	local line=""

	[[ -n "$cursor_file" && -f "$cursor_file" && -n "$repo_slug" ]] || return 0
	while IFS= read -r line || [[ -n "$line" ]]; do
		if [[ "${line%%|*}" == "$repo_slug" ]]; then
			printf '%s\n' "$line"
			return 0
		fi
	done <"$cursor_file"
	return 0
}

# Rewrite the cursor file without the repo's line, then optionally append a
# replacement line. Removes the file when nothing remains.
# Args: $1=cursor file, $2=repo slug, $3=replacement line (optional)
_pmp_rewrite_merge_pr_cursor_file() {
	local cursor_file="$1"
	local repo_slug="$2"
	local new_line="${3:-}"
	local kept="" line="" cursor_dir=""

	[[ -n "$cursor_file" ]] || return 0
	if [[ -f "$cursor_file" ]]; then
		while IFS= read -r line || [[ -n "$line" ]]; do
			[[ -n "$line" ]] || continue
			[[ "${line%%|*}" == "$repo_slug" ]] && continue
			kept="${kept}${line}"$'\n'
		done <"$cursor_file"
	fi
	[[ -n "$new_line" ]] && kept="${kept}${new_line}"$'\n'
	if [[ -z "$kept" ]]; then
		rm -f "$cursor_file" 2>/dev/null || true
		return 0
	fi
	cursor_dir="${cursor_file%/*}"
	if [[ -n "$cursor_dir" && "$cursor_dir" != "$cursor_file" ]]; then
		mkdir -p "$cursor_dir" 2>/dev/null || return 0
	fi
	printf '%s' "$kept" >"$cursor_file" 2>/dev/null || true
	return 0
}

# GH#38248/GH#39281: the walk's resume-lane records end with its cursor.
# Clears every repo's records, or only one repo's lines when $2 is given.
_pmp_clear_merge_lane_records() {
	local cursor_file="$1"
	local repo_slug="${2:-}"
	local record=""

	[[ -n "$cursor_file" ]] || return 0
	for record in "${cursor_file}.lane-served" "${cursor_file}.lane-refreshed" "${cursor_file}.lane-ci-served"; do
		[[ -f "$record" ]] || continue
		if [[ -n "$repo_slug" ]]; then
			_pmp_rewrite_merge_pr_cursor_file "$record" "$repo_slug"
		else
			rm -f "$record" 2>/dev/null || true
		fi
	done
	return 0
}

# Clear the whole cursor file, or only one repo's line when $2 is given.
_pmp_clear_merge_pr_cursor() {
	local cursor_file="$1"
	local repo_slug="${2:-}"

	[[ -n "$cursor_file" ]] || return 0
	if [[ -n "$repo_slug" ]]; then
		_pmp_rewrite_merge_pr_cursor_file "$cursor_file" "$repo_slug"
		_pmp_clear_merge_lane_records "$cursor_file" "$repo_slug"
		return 0
	fi
	rm -f "$cursor_file" 2>/dev/null || true
	_pmp_clear_merge_lane_records "$cursor_file"
	return 0
}

# Drop cursor lines for repos no longer in the walk. Args: $1=file, $2=repo rows
_pmp_prune_merge_pr_cursors() {
	local cursor_file="$1"
	local repo_rows="$2"
	local logfile="$3"
	local line="" stale_repo="" snapshot=""

	[[ -n "$cursor_file" && -f "$cursor_file" ]] || return 0
	# Snapshot first: the rewrite truncates the file being iterated.
	snapshot=$(<"$cursor_file") || return 0
	while IFS= read -r line || [[ -n "$line" ]]; do
		[[ -n "$line" ]] || continue
		stale_repo="${line%%|*}"
		if ! _pmp_repo_rows_contain_slug "$repo_rows" "$stale_repo"; then
			echo "[pulse-wrapper] Merge pass: ignoring stale PR cursor repo=${stale_repo}" >>"$logfile"
			_pmp_rewrite_merge_pr_cursor_file "$cursor_file" "$stale_repo"
		fi
	done <<<"$snapshot"
	return 0
}

_pmp_write_merge_pr_cursor() {
	local cursor_file="$1"
	local repo_slug="$2"
	local next_index="$3"
	local last_pr_number="$4"
	local next_pr_number="$5"

	[[ -n "$cursor_file" && -n "$repo_slug" ]] || return 0
	[[ "$next_index" =~ ^[0-9]+$ ]] || next_index=0
	_pmp_rewrite_merge_pr_cursor_file "$cursor_file" "$repo_slug" \
		"${repo_slug}|${next_index}|${last_pr_number}|${next_pr_number}"
	return 0
}

_pmp_read_merge_pr_cursor_last() {
	local cursor_file="$1"
	local repo_slug="$2"
	local last_pr_var="$3"
	local cursor_repo="" cursor_next_index="" cursor_last_pr="" cursor_next_pr="" cursor_line=""

	[[ "$last_pr_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
	cursor_line=$(_pmp_merge_pr_cursor_line_for_repo "$cursor_file" "$repo_slug")
	if [[ -n "$cursor_line" ]]; then
		IFS='|' read -r cursor_repo cursor_next_index cursor_last_pr cursor_next_pr <<<"$cursor_line"
		printf -v "$last_pr_var" '%s' "$cursor_last_pr"
		return 0
	fi
	printf -v "$last_pr_var" '%s' ''
	return 0
}

_pmp_pr_cursor_index_for_number() {
	local pr_json="$1"
	local pr_number="$2"

	[[ -n "$pr_number" && "$pr_number" =~ ^[0-9]+$ ]] || return 1
	printf '%s' "$pr_json" | jq --argjson pr_number "$pr_number" 'map(.number == $pr_number) | index(true) // empty' 2>/dev/null
	return 0
}

_pmp_pr_object_at_index() {
	local pr_json="$1"
	local pr_index="$2"

	[[ "$pr_index" =~ ^[0-9]+$ ]] || return 1
	printf '%s' "$pr_json" | jq -c --argjson pr_index "$pr_index" '.[$pr_index]' 2>/dev/null
	return 0
}

_pmp_pr_number_at_index() {
	local pr_json="$1"
	local pr_index="$2"

	[[ "$pr_index" =~ ^[0-9]+$ ]] || return 1
	printf '%s' "$pr_json" | jq -r --argjson pr_index "$pr_index" '.[$pr_index].number // empty' 2>/dev/null
	return 0
}

_pmp_prepare_merge_pr_cursor_resume() {
	local repo_slug="$1"
	local pr_json="$2"
	local pr_count="$3"
	local cursor_file="$4"
	local logfile="$5"
	local start_index_var="$6"
	local cursor_repo="" cursor_next_index="" cursor_last_pr="" cursor_next_pr="" cursor_line=""
	local start_index=0 located_index=""

	[[ "$start_index_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
	[[ "$pr_count" =~ ^[0-9]+$ ]] || pr_count=0

	cursor_line=$(_pmp_merge_pr_cursor_line_for_repo "$cursor_file" "$repo_slug")
	if [[ -n "$cursor_line" ]]; then
		IFS='|' read -r cursor_repo cursor_next_index cursor_last_pr cursor_next_pr <<<"$cursor_line"
		if [[ "$cursor_repo" == "$repo_slug" ]]; then
			located_index=$(_pmp_pr_cursor_index_for_number "$pr_json" "$cursor_next_pr") || located_index=""
			if [[ "$located_index" =~ ^[0-9]+$ ]]; then
				start_index="$located_index"
			else
				located_index=$(_pmp_pr_cursor_index_for_number "$pr_json" "$cursor_last_pr") || located_index=""
				if [[ "$located_index" =~ ^[0-9]+$ ]]; then
					start_index=$((located_index + 1))
				elif [[ "$cursor_next_index" =~ ^[0-9]+$ ]]; then
					start_index="$cursor_next_index"
				fi
			fi
			if [[ "$start_index" -ge "$pr_count" ]]; then
				_pmp_clear_merge_pr_cursor "$cursor_file" "$repo_slug"
				start_index=0
			else
				echo "[pulse-wrapper] Merge pass: resuming ${repo_slug} at PR cursor index=${start_index} last_pr=${cursor_last_pr:-none} next_pr=${cursor_next_pr:-none}" >>"$logfile"
			fi
		fi
	fi

	printf -v "$start_index_var" '%s' "$start_index"
	return 0
}

_pmp_merge_pass_budget_deadline() {
	local pass_start="$1"
	local budget_seconds="${PULSE_MERGE_GRACEFUL_BUDGET_SECONDS:-}"
	local ceiling_seconds="${PULSE_MERGE_ROUTINE_TIMEOUT_SECONDS:-${PRE_RUN_STAGE_TIMEOUT:-0}}"
	local reserve_seconds="${PULSE_MERGE_GRACEFUL_BUDGET_RESERVE_SECONDS:-45}"

	[[ "$pass_start" =~ ^[0-9]+$ ]] || pass_start=0
	[[ "$reserve_seconds" =~ ^[0-9]+$ ]] || reserve_seconds=45
	if [[ -z "$budget_seconds" ]]; then
		[[ "$ceiling_seconds" =~ ^[0-9]+$ ]] || ceiling_seconds=0
		if [[ "$ceiling_seconds" -gt "$reserve_seconds" ]]; then
			budget_seconds=$((ceiling_seconds - reserve_seconds))
		else
			budget_seconds=0
		fi
	fi
	[[ "$budget_seconds" =~ ^[0-9]+$ ]] || budget_seconds=0
	local deadline=0 remaining="" now=""
	if [[ "$budget_seconds" -gt 0 && "$pass_start" -gt 0 ]]; then
		deadline=$((pass_start + budget_seconds))
	fi
	if declare -F _pulse_cycle_remaining_seconds >/dev/null 2>&1 && remaining=$(_pulse_cycle_remaining_seconds "${AIDEVOPS_PULSE_CYCLE_FINALISE_RESERVE_S:-90}"); then
		now=$(date +%s) || return 1
		if [[ "$deadline" -eq 0 || "$((now + remaining))" -lt "$deadline" ]]; then
			deadline=$((now + remaining))
		fi
	fi
	printf '%s' "$deadline"
	return 0
}

#######################################
# Effective graceful deadline for the current unit of merge work. The per-repo
# slice is the earlier deadline only after the repo completed one unit of real
# work in the current phase (_PMP_MERGE_REPO_SLICE_PROGRESS=1); before that the
# whole-pass deadline applies, so a PR whose enrichment or evaluation exceeds
# one slice still completes instead of repeating every pass (GH#38213).
# A promoted merge-lane item (_PMP_MERGE_LANE_SLICE_EXEMPT=1) also uses only
# the whole-pass deadline (GH#39396).
# Stdout: deadline epoch (0 = unbounded)
#######################################
_pmp_merge_effective_deadline_epoch() {
	local deadline_epoch="${_PMP_MERGE_PASS_DEADLINE_EPOCH:-0}"
	local slice_epoch="${_PMP_MERGE_REPO_SLICE_DEADLINE_EPOCH:-0}"

	[[ "$deadline_epoch" =~ ^[0-9]+$ ]] || deadline_epoch=0
	[[ "$slice_epoch" =~ ^[0-9]+$ ]] || slice_epoch=0
	[[ "${_PMP_MERGE_LANE_SLICE_EXEMPT:-0}" == "1" ]] && slice_epoch=0
	if [[ "${_PMP_MERGE_REPO_SLICE_PROGRESS:-0}" == "1" && "$slice_epoch" -gt 0 ]] \
		&& [[ "$deadline_epoch" -eq 0 || "$slice_epoch" -lt "$deadline_epoch" ]]; then
		deadline_epoch="$slice_epoch"
	fi
	printf '%s' "$deadline_epoch"
	return 0
}

_pmp_merge_pass_budget_exhausted() {
	local deadline_epoch=""
	local now_epoch=""

	deadline_epoch=$(_pmp_merge_effective_deadline_epoch)
	[[ "$deadline_epoch" =~ ^[0-9]+$ ]] || deadline_epoch=0
	[[ "$deadline_epoch" -gt 0 ]] || return 1
	now_epoch=$(_pmp_now_epoch)
	[[ "$now_epoch" =~ ^[0-9]+$ ]] || now_epoch=0
	[[ "$now_epoch" -ge "$deadline_epoch" ]] || return 1
	return 0
}

# Whole-pass budget only (ignores the per-repo slice).
_pmp_merge_whole_pass_budget_exhausted() {
	local slice_saved="${_PMP_MERGE_REPO_SLICE_DEADLINE_EPOCH:-0}"
	local rc=0

	_PMP_MERGE_REPO_SLICE_DEADLINE_EPOCH=0
	_pmp_merge_pass_budget_exhausted || rc=$?
	_PMP_MERGE_REPO_SLICE_DEADLINE_EPOCH="$slice_saved"
	return "$rc"
}

#######################################
# Compute the per-repo slice deadline for the repo about to be walked: the
# earlier of now+slice and the pass deadline. Slice defaults to a third of the
# graceful pass budget; PULSE_MERGE_REPO_SLICE_SECONDS=0 disables slicing.
# A repo walk may overrun the slice by at most one backlog enrichment or one
# processed PR: see _pmp_merge_effective_deadline_epoch (progress guarantee).
# Stdout: deadline epoch (0 = no slice)
#######################################
_pmp_merge_repo_slice_deadline() {
	local slice_seconds="${PULSE_MERGE_REPO_SLICE_SECONDS:-}"
	local pass_deadline="${_PMP_MERGE_PASS_DEADLINE_EPOCH:-0}"
	local pass_start="${_PMP_MERGE_PASS_START_EPOCH:-0}"
	local now_epoch="" deadline=0

	[[ "$pass_deadline" =~ ^[0-9]+$ ]] || pass_deadline=0
	[[ "$pass_start" =~ ^[0-9]+$ ]] || pass_start=0
	now_epoch=$(_pmp_now_epoch)
	[[ "$now_epoch" =~ ^[0-9]+$ ]] || now_epoch=0
	if [[ -z "$slice_seconds" ]]; then
		if [[ "$pass_deadline" -gt "$pass_start" && "$pass_start" -gt 0 ]]; then
			slice_seconds=$(((pass_deadline - pass_start) / 3))
		else
			slice_seconds=0
		fi
	fi
	[[ "$slice_seconds" =~ ^[0-9]+$ ]] || slice_seconds=0
	if [[ "$slice_seconds" -gt 0 && "$now_epoch" -gt 0 ]]; then
		deadline=$((now_epoch + slice_seconds))
		if [[ "$pass_deadline" -gt 0 && "$pass_deadline" -lt "$deadline" ]]; then
			deadline="$pass_deadline"
		fi
	fi
	printf '%s' "$deadline"
	return 0
}

#######################################
# Compute a separate graceful deadline for post-primary diagnostics. The
# default consumes at most 30s of the primary pass's 45s reserve and keeps a
# final 15s for summary/cleanup before the routine watchdog.
# Args: $1=overall pass start epoch, $2=diagnostic phase start epoch
# Stdout: deadline epoch (the start epoch means diagnostics are disabled)
#######################################
_pmp_merge_diagnostics_deadline() {
	local pass_start="$1"
	local diagnostics_start="$2"
	local budget_seconds="${PULSE_MERGE_DIAGNOSTIC_BUDGET_SECONDS:-30}"
	local ceiling_seconds="${PULSE_MERGE_ROUTINE_TIMEOUT_SECONDS:-${PRE_RUN_STAGE_TIMEOUT:-0}}"
	local final_reserve_seconds="${PULSE_MERGE_DIAGNOSTIC_FINAL_RESERVE_SECONDS:-15}"
	local deadline_epoch=0 hard_deadline=0

	[[ "$pass_start" =~ ^[0-9]+$ ]] || pass_start=0
	[[ "$diagnostics_start" =~ ^[0-9]+$ ]] || diagnostics_start=0
	[[ "$budget_seconds" =~ ^[0-9]+$ ]] || budget_seconds=30
	[[ "$ceiling_seconds" =~ ^[0-9]+$ ]] || ceiling_seconds=0
	[[ "$final_reserve_seconds" =~ ^[0-9]+$ ]] || final_reserve_seconds=15
	deadline_epoch=$((diagnostics_start + budget_seconds))
	if [[ "$ceiling_seconds" -gt 0 && "$pass_start" -gt 0 ]]; then
		hard_deadline=$((pass_start + ceiling_seconds - final_reserve_seconds))
		[[ "$hard_deadline" -lt "$diagnostics_start" ]] && hard_deadline="$diagnostics_start"
		[[ "$deadline_epoch" -gt "$hard_deadline" ]] && deadline_epoch="$hard_deadline"
	fi
	printf '%s' "$deadline_epoch"
	return 0
}

_pmp_merge_diagnostics_budget_exhausted() {
	local deadline_epoch="${_PMP_MERGE_DIAGNOSTIC_DEADLINE_EPOCH:-0}"
	local now_epoch=""

	[[ "$deadline_epoch" =~ ^[0-9]+$ ]] || deadline_epoch=0
	[[ "$deadline_epoch" -gt 0 ]] || return 1
	now_epoch=$(_pmp_now_epoch)
	[[ "$now_epoch" =~ ^[0-9]+$ ]] || now_epoch=0
	[[ "$now_epoch" -ge "$deadline_epoch" ]] || return 1
	return 0
}

#######################################
# Return whether one merge-pass REST work unit may start.
# Args: $1=priority, $2=static context.
#######################################
_pmp_rest_core_priority_allows_next() {
	local priority="$1"
	local context="$2"
	local budget_rc=0
	if declare -F pulse_rest_core_priority_allows_next >/dev/null 2>&1; then
		pulse_rest_core_priority_allows_next "$priority" "$context" || budget_rc=$?
	elif declare -F pulse_rest_core_priority_allows >/dev/null 2>&1; then
		pulse_rest_core_priority_allows "$priority" || budget_rc=$?
	else
		return 0
	fi
	[[ "$budget_rc" -eq 0 ]] && return 0
	echo "[pulse-wrapper] Merge pass: REST-core ${priority} unit deferred context=${context} rc=${budget_rc} (GH#29742)" >>"${LOGFILE:-/dev/null}"
	return 1
}

_pmp_pause_merge_pr_cursor() {
	local repo_slug="$1"
	local pr_json="$2"
	local cursor_index="$3"
	local pause_reason="$4"
	local merged_var="$5"
	local closed_var="$6"
	local failed_var="$7"
	local merged_count="$8"
	local closed_count="$9"
	local failed_count="${10}"
	local required_contexts_cache_dir="${11:-}"
	local author_permission_cache_dir="${12:-}"
	local next_pr="" last_pr=""
	local cursor_file="${PULSE_MERGE_PR_CURSOR_FILE:-}"
	local logfile="${LOGFILE:-/dev/null}"
	local lane_start="${_PMP_RESUME_LANE_START:-0}" lane_end="${_PMP_RESUME_LANE_END:-0}" lane_item_pr=""

	# GH#38248/GH#39281: the resume item runs first, then the lane items.
	# Before it runs, persist the resume item with its original predecessor;
	# after it ran, persist the first tail PR so unprocessed lane items are
	# promoted again by a later resume. Neither choice rewinds the walk.
	if [[ "$lane_start" =~ ^[0-9]+$ && "$lane_end" =~ ^[0-9]+$ && "$cursor_index" =~ ^[0-9]+$ && "$lane_end" -gt 0 ]]; then
		if [[ "$cursor_index" -le "$lane_start" && -n "${_PMP_RESUME_LANE_ITEM_PR:-}" ]]; then
			cursor_index="$lane_end"
			lane_item_pr="$_PMP_RESUME_LANE_ITEM_PR"
		elif [[ "$cursor_index" -gt "$lane_start" && "$cursor_index" -le "$lane_end" ]]; then
			cursor_index=$((lane_end + 1))
		fi
	fi
	if [[ -n "$lane_item_pr" ]]; then
		next_pr="$lane_item_pr"
		last_pr="${_PMP_RESUME_LANE_LAST_PR:-}"
	else
		next_pr=$(_pmp_pr_number_at_index "$pr_json" "$cursor_index") || next_pr=""
		_pmp_read_merge_pr_cursor_last "$cursor_file" "$repo_slug" last_pr || last_pr=""
	fi
	_pmp_write_merge_pr_cursor "$cursor_file" "$repo_slug" "$cursor_index" "$last_pr" "$next_pr"
	case "$pause_reason" in
	budget)
		echo "[pulse-wrapper] Merge pass: graceful time budget exhausted for ${repo_slug}; pausing at PR cursor index=${cursor_index} next_pr=${next_pr:-none}" >>"$logfile"
		;;
	cooldown)
		echo "[pulse-wrapper] Merge pass: GitHub cooldown active for ${repo_slug}; pausing remaining PR processing" >>"$logfile"
		;;
	rest-core)
		echo "[pulse-wrapper] Merge pass: REST-core launch headroom unavailable for ${repo_slug}; pausing at PR cursor index=${cursor_index} next_pr=${next_pr:-none}" >>"$logfile"
		;;
	stop) ;;
	esac
	eval "${merged_var}=${merged_count}; ${closed_var}=${closed_count}; ${failed_var}=${failed_count}"
	[[ -n "$required_contexts_cache_dir" ]] && rm -rf -- "$required_contexts_cache_dir"
	[[ -n "$author_permission_cache_dir" ]] && rm -rf -- "$author_permission_cache_dir"
	return 5
}

# Enrichment state is per repository (GH#38213) so visiting other repos between
# turns does not discard a large repo's partial enrichment. Optional $1=repo
# slug; explicit PULSE_MERGE_ENRICHMENT_*_FILE overrides stay single-file.
_pmp_merge_enrichment_repo_suffix() {
	local repo_slug="${1:-}"
	local safe=""

	[[ -n "$repo_slug" ]] || return 0
	safe="${repo_slug//[^A-Za-z0-9._-]/_}"
	printf '.%s' "$safe"
	return 0
}

_pmp_merge_enrichment_cache_file() {
	local process_cursor_file="${PULSE_MERGE_PR_CURSOR_FILE:-${LOGFILE:-/tmp/aidevops-pulse}.pr-cursor}"
	local suffix=""
	suffix=$(_pmp_merge_enrichment_repo_suffix "${1:-}")
	printf '%s' "${PULSE_MERGE_ENRICHMENT_CACHE_FILE:-${process_cursor_file}.enrichment-cache${suffix}}"
	return 0
}

_pmp_merge_enrichment_cursor_file() {
	local process_cursor_file="${PULSE_MERGE_PR_CURSOR_FILE:-${LOGFILE:-/tmp/aidevops-pulse}.pr-cursor}"
	local suffix=""
	suffix=$(_pmp_merge_enrichment_repo_suffix "${1:-}")
	printf '%s' "${PULSE_MERGE_ENRICHMENT_CURSOR_FILE:-${process_cursor_file}.enrichment-cursor${suffix}}"
	return 0
}

_pmp_write_merge_enrichment_cache() {
	local cache_file="$1"
	local repo_slug="$2"
	local cache_json="$3"
	local cache_state="" temporary_file=""
	cache_state=$(jq -cn --arg repo "$repo_slug" --argjson prs "$cache_json" '{repo:$repo,prs:$prs}') || return 1
	temporary_file=$(mktemp "${cache_file}.tmp.XXXXXX" 2>/dev/null) || return 1
	if ! printf '%s\n' "$cache_state" >"$temporary_file" || ! mv -f "$temporary_file" "$cache_file"; then
		rm -f "$temporary_file"
		return 1
	fi
	return 0
}

# GH#38248: replace one PR's advisory cache entry after a resume-lane refresh.
# A missing or foreign cache is left alone; the next snapshot rebuilds it.
# Args: $1=repo slug, $2=freshly enriched PR object
_pmp_update_merge_enrichment_cache_entry() {
	local repo_slug="$1"
	local pr_obj="$2"
	local cache_file="" cache_state="" cache_json=""
	cache_file=$(_pmp_merge_enrichment_cache_file "$repo_slug")
	[[ -f "$cache_file" ]] || return 0
	cache_state=$(<"$cache_file")
	cache_json=$(printf '%s' "$cache_state" | jq -c --arg repo "$repo_slug" --argjson pr "$pr_obj" '
		select(.repo == $repo) | .prs | arrays
		| [.[] | select(.number != $pr.number)] + [$pr]' 2>/dev/null) || return 1
	[[ -n "$cache_json" ]] || return 0
	_pmp_write_merge_enrichment_cache "$cache_file" "$repo_slug" "$cache_json" || return 1
	return 0
}

_pmp_clear_merge_enrichment_state() {
	local cache_file="" cursor_file=""
	cache_file=$(_pmp_merge_enrichment_cache_file "${1:-}")
	cursor_file=$(_pmp_merge_enrichment_cursor_file "${1:-}")
	[[ -n "$cache_file" ]] && rm -f "$cache_file"
	[[ -n "$cursor_file" ]] && _pmp_clear_merge_pr_cursor "$cursor_file"
	return 0
}

_pmp_pause_merge_enrichment_cursor() {
	local repo_slug="$1"
	local pr_json="$2"
	local cursor_index="$3"
	local cursor_file="$4"
	local pause_reason="${5:-budget}"
	local next_pr="" last_pr=""
	next_pr=$(_pmp_pr_number_at_index "$pr_json" "$cursor_index") || next_pr=""
	_pmp_read_merge_pr_cursor_last "$cursor_file" "$repo_slug" last_pr || last_pr=""
	_pmp_write_merge_pr_cursor "$cursor_file" "$repo_slug" "$cursor_index" "$last_pr" "$next_pr"
	if [[ "$pause_reason" == "rest-core" ]]; then
		echo "[pulse-wrapper] Merge pass: REST-core launch headroom unavailable during enrichment for ${repo_slug}; pausing at enrichment cursor index=${cursor_index} next_pr=${next_pr:-none}" >>"${LOGFILE:-/dev/null}"
	else
		echo "[pulse-wrapper] Merge pass: graceful time budget exhausted during enrichment for ${repo_slug}; pausing at enrichment cursor index=${cursor_index} next_pr=${next_pr:-none}" >>"${LOGFILE:-/dev/null}"
	fi
	return 5
}

#######################################
# Build a complete advisory scheduling snapshot over multiple pulse cycles.
# Cached enrichment is used only for sorting and telemetry; each PR is enriched
# again immediately before authoritative eligibility processing.
# Args: $1=repo slug, $2=fresh PR array, $3=destination variable name
#######################################
_pmp_prepare_enriched_pr_backlog() {
	local repo_slug="$1"
	local fresh_json="$2"
	local output_var="$3"
	local cache_file="" cursor_file="" cache_state="" cached_json='[]' filtered_cache='[]'
	local pr_count=0 cursor_index=0 pr_obj="" cached_obj="" enriched_obj="" enrichment_rc=0

	[[ "$output_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
	# The reserve-limited fallback needs no expensive advisory snapshot. Each
	# cursor item still receives authoritative enrichment before any action.
	if [[ "${PULSE_MERGE_BACKLOG_ENRICHMENT:-1}" == 0 ]]; then
		printf -v "$output_var" '%s' "$fresh_json"
		return 0
	fi
	cache_file=$(_pmp_merge_enrichment_cache_file "$repo_slug")
	cursor_file=$(_pmp_merge_enrichment_cursor_file "$repo_slug")
	if [[ -f "$cache_file" ]]; then
		cache_state=$(<"$cache_file")
		if printf '%s' "$cache_state" | jq -e --arg repo "$repo_slug" '.repo == $repo and (.prs | type == "array")' >/dev/null 2>&1; then
			cached_json=$(printf '%s' "$cache_state" | jq -c '.prs') || return 1
		else
			cached_json='[]'
			_pmp_clear_merge_pr_cursor "$cursor_file"
		fi
	else
		_pmp_clear_merge_pr_cursor "$cursor_file"
	fi
	filtered_cache=$(jq -cn --argjson fresh "$fresh_json" --argjson cached "$cached_json" '
		[$cached[] | . as $cached_pr
		| select(any($fresh[]; .number == $cached_pr.number and ((.headRefOid // "") == ($cached_pr.headRefOid // ""))))]') || return 1
	_pmp_write_merge_enrichment_cache "$cache_file" "$repo_slug" "$filtered_cache" || return 1
	pr_count=$(printf '%s' "$fresh_json" | jq 'length' 2>/dev/null) || return 1
	# Reconcile from the start because list insertion, reordering, or head changes
	# can invalidate a positional cursor. Exact cached number/head pairs remain
	# cheap skips, so durable progress does not repeat network enrichment.
	cursor_index=0

	while [[ "$cursor_index" -lt "$pr_count" ]]; do
		if [[ -f "${STOP_FLAG:-/dev/null}" ]] || _pmp_merge_pass_budget_exhausted; then
			_pmp_pause_merge_enrichment_cursor "$repo_slug" "$fresh_json" "$cursor_index" "$cursor_file"
			return $?
		fi
		pr_obj=$(_pmp_pr_object_at_index "$fresh_json" "$cursor_index")
		cached_obj=$(jq -cn --argjson cache "$filtered_cache" --argjson pr "$pr_obj" '$cache | map(select(.number == $pr.number and ((.headRefOid // "") == ($pr.headRefOid // "")))) | last // empty') || cached_obj=""
		# GH#38248: non-worker drafts classify from list fields alone.
		if [[ -z "$cached_obj" ]] && declare -F _pmp_draft_enrichment_unneeded >/dev/null 2>&1 &&
			_pmp_draft_enrichment_unneeded "$pr_obj" advisory; then
			cached_obj="$pr_obj"
		fi
		if [[ -z "$cached_obj" ]]; then
			if ! _pmp_rest_core_priority_allows_next progress "merge_backlog_enrichment:${repo_slug}"; then
				_pmp_pause_merge_enrichment_cursor "$repo_slug" "$fresh_json" "$cursor_index" "$cursor_file" rest-core
				return $?
			fi
			enrichment_rc=0
			enriched_obj=$(_pmp_enrich_single_pr_for_processing "$repo_slug" "$pr_obj") || enrichment_rc=$?
			if [[ "$enrichment_rc" -eq 5 || "$enrichment_rc" -eq 6 ]]; then
				local pause_reason="budget"
				[[ "$enrichment_rc" -eq 6 ]] && pause_reason="rest-core"
				_pmp_pause_merge_enrichment_cursor "$repo_slug" "$fresh_json" "$cursor_index" "$cursor_file" "$pause_reason"
				return $?
			fi
			[[ "$enrichment_rc" -eq 0 && -n "$enriched_obj" ]] || enriched_obj=$(printf '%s' "$pr_obj" | jq -c '. + {mergeable:"UNKNOWN", reviewDecision:"UNKNOWN", statusCheckRollup:[]}') || return 1
			filtered_cache=$(jq -cn --argjson cache "$filtered_cache" --argjson pr "$enriched_obj" '[$cache[] | select(.number != $pr.number)] + [$pr]') || return 1
			_pmp_write_merge_enrichment_cache "$cache_file" "$repo_slug" "$filtered_cache" || return 1
			_PMP_MERGE_REPO_SLICE_PROGRESS=1 # real enrichment done; slice now binds
		fi
		cursor_index=$((cursor_index + 1))
		_pmp_write_merge_pr_cursor "$cursor_file" "$repo_slug" "$cursor_index" "$(printf '%s' "$pr_obj" | jq -r '.number // empty')" "$(_pmp_pr_number_at_index "$fresh_json" "$cursor_index")"
	done
	_pmp_clear_merge_pr_cursor "$cursor_file"
	filtered_cache=$(jq -cn --argjson fresh "$fresh_json" --argjson cache "$filtered_cache" '
		$fresh | map(. as $fresh_pr
		| ($cache | map(select(.number == $fresh_pr.number and ((.headRefOid // "") == ($fresh_pr.headRefOid // "")))) | last) as $cached_pr
		| if $cached_pr then $fresh_pr + {mergeable:$cached_pr.mergeable, reviewDecision:$cached_pr.reviewDecision, statusCheckRollup:$cached_pr.statusCheckRollup} else $fresh_pr end)') || return 1
	printf -v "$output_var" '%s' "$filtered_cache"
	return 0
}

_pmp_repo_rows_contain_slug() {
	local repo_rows="$1"
	local checkpoint_slug="$2"
	local row_slug="" row_path=""

	[[ -n "$repo_rows" && -n "$checkpoint_slug" ]] || return 1
	while IFS='|' read -r row_slug row_path; do
		[[ -n "$row_slug" ]] || continue
		if [[ "$row_slug" == "$checkpoint_slug" ]]; then
			return 0
		fi
	done <<<"$repo_rows"
	return 1
}

_pmp_prepare_merge_checkpoint_resume() {
	local repo_rows="$1"
	local checkpoint_file="$2"
	local logfile="$3"
	local checkpoint_var="$4"
	local resume_pending_var="$5"
	local resumed_var="$6"
	local checkpoint=""
	local resume_pending=0
	local resumed=0

	[[ "$checkpoint_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
	[[ "$resume_pending_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
	[[ "$resumed_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1

	if [[ -n "$checkpoint_file" && -f "$checkpoint_file" ]]; then
		IFS= read -r checkpoint <"$checkpoint_file" || [[ -n "$checkpoint" ]] || true
		if [[ -n "$checkpoint" ]]; then
			if _pmp_repo_rows_contain_slug "$repo_rows" "$checkpoint"; then
				resume_pending=1
				resumed=1
				echo "[pulse-wrapper] Deterministic merge pass resuming after checkpoint repo=${checkpoint}" >>"$logfile"
			else
				echo "[pulse-wrapper] Deterministic merge pass ignoring stale checkpoint repo=${checkpoint}" >>"$logfile"
				_pmp_clear_merge_checkpoint "$checkpoint_file"
				checkpoint=""
			fi
		fi
	fi

	printf -v "$checkpoint_var" '%s' "$checkpoint"
	printf -v "$resume_pending_var" '%s' "$resume_pending"
	printf -v "$resumed_var" '%s' "$resumed"
	return 0
}

_pmp_checkpoint_resume_skip_repo() {
	local repo_slug="$1"
	local checkpoint="$2"
	local resume_pending_var="$3"
	local resume_pending=""

	[[ "$resume_pending_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
	resume_pending="${!resume_pending_var:-}"
	[[ "$resume_pending" -eq 1 ]] || return 1
	if [[ "$repo_slug" == "$checkpoint" ]]; then
		printf -v "$resume_pending_var" '%s' '0'
	fi
	return 0
}

_pmp_add_counter_var() {
	local counter_var="$1"
	local increment="${2:-0}"
	local current=""

	[[ "$counter_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
	current="${!counter_var:-}"
	[[ "$current" =~ ^[0-9]+$ ]] || current=0
	[[ "$increment" =~ ^[0-9]+$ ]] || increment=0
	printf -v "$counter_var" '%s' "$((current + increment))"
	return 0
}

#######################################
# Resolve the pass-local evidence directory for one repository.
# Args: $1=repo slug
# Stdout: directory path
# Returns: 0=available, 1=pass-local evidence disabled/unavailable
#######################################
_pmp_same_pass_repo_dir() {
	local repo_slug="$1"
	local outcome_root="${AIDEVOPS_PULSE_MERGE_OUTCOME_DIR:-}"
	local repo_key=""

	[[ -n "$repo_slug" && -n "$outcome_root" && -d "$outcome_root" ]] || return 1
	repo_key=$(_pmp_cache_key "$repo_slug")
	[[ -n "$repo_key" ]] || return 1
	printf '%s/%s' "$outcome_root" "$repo_key"
	return 0
}

#######################################
# Record the authoritative outcome of one PR processed in this merge pass.
# The key includes repository identity, PR number, and the full head SHA. These
# records are diagnostic-only: merge trust gates never consume them.
# Args: $1=repo slug, $2=PR number, $3=full head SHA, $4=outcome
#######################################
_pmp_record_same_pass_pr_outcome() {
	local repo_slug="$1"
	local pr_number="$2"
	local head_sha="$3"
	local outcome="$4"
	local repo_dir=""
	local sha_key=""

	[[ "$pr_number" =~ ^[0-9]+$ && -n "$head_sha" ]] || return 1
	case "$outcome" in
	merged | progress | eligible-unmerged | deferred | blocked) ;;
	*) return 1 ;;
	esac
	repo_dir=$(_pmp_same_pass_repo_dir "$repo_slug") || return 1
	sha_key=$(_pmp_cache_key "$head_sha")
	[[ -n "$sha_key" ]] || return 1
	mkdir -p "${repo_dir}/outcomes" 2>/dev/null || return 1
	printf '%s\t%s\n' "$pr_number" "$outcome" >"${repo_dir}/outcomes/${pr_number}-${sha_key}.outcome" || return 1
	return 0
}

#######################################
# Mark one repository's same-pass PR outcomes as complete. The marker is only
# written after every PR in a successful list snapshot was processed.
# Args: $1=repo slug
#######################################
_pmp_mark_same_pass_repo_complete() {
	local repo_slug="$1"
	local repo_dir=""

	repo_dir=$(_pmp_same_pass_repo_dir "$repo_slug") || return 1
	mkdir -p "$repo_dir" 2>/dev/null || return 1
	: >"${repo_dir}/complete" || return 1
	return 0
}

#######################################
# Count exact merge-attempt failures from a complete same-pass repository
# snapshot. A return code of 1 means callers must not infer zero eligible PRs.
# Args: $1=repo slug
# Stdout: eligible-unmerged count
#######################################
_pmp_count_same_pass_eligible_unmerged() {
	local repo_slug="$1"
	local repo_dir="" outcome_file="" pr_number="" outcome=""
	local count=0

	repo_dir=$(_pmp_same_pass_repo_dir "$repo_slug") || return 1
	[[ -f "${repo_dir}/complete" ]] || return 1
	for outcome_file in "${repo_dir}/outcomes/"*.outcome; do
		[[ -f "$outcome_file" ]] || continue
		IFS=$'\t' read -r pr_number outcome <"$outcome_file" || return 1
		[[ "$pr_number" =~ ^[0-9]+$ ]] || return 1
		case "$outcome" in
		eligible-unmerged) count=$((count + 1)) ;;
		merged | progress | deferred | blocked) ;;
		*) return 1 ;;
		esac
	done
	printf '%s' "$count"
	return 0
}

#######################################
# Preserve normalized current-head check evidence already fetched by the final
# trust gate for later diagnostics in this same pass. This cache is deliberately
# never read by a merge decision.
# Args: $1=repo slug, $2=full head SHA, $3=normalized checks JSON array
#######################################
_pmp_record_same_pass_check_evidence() {
	local repo_slug="$1"
	local head_sha="$2"
	local checks_json="$3"
	local repo_dir=""
	local sha_key=""

	[[ -n "$head_sha" && -n "$checks_json" && "$checks_json" != "null" ]] || return 1
	repo_dir=$(_pmp_same_pass_repo_dir "$repo_slug") || return 1
	sha_key=$(_pmp_cache_key "$head_sha")
	[[ -n "$sha_key" ]] || return 1
	mkdir -p "${repo_dir}/checks" 2>/dev/null || return 1
	printf '%s\n' "$checks_json" >"${repo_dir}/checks/${sha_key}.json" || return 1
	return 0
}

#######################################
# Read normalized current-head check evidence captured earlier in this pass.
# Args: $1=repo slug, $2=full head SHA
# Stdout: normalized checks JSON array
# Returns: 0=valid evidence found, 1=missing/invalid
#######################################
_pmp_same_pass_check_evidence_get() {
	local repo_slug="$1"
	local head_sha="$2"
	local repo_dir=""
	local sha_key=""
	local evidence_file=""
	local checks_json=""

	[[ -n "$head_sha" ]] || return 1
	repo_dir=$(_pmp_same_pass_repo_dir "$repo_slug") || return 1
	sha_key=$(_pmp_cache_key "$head_sha")
	evidence_file="${repo_dir}/checks/${sha_key}.json"
	[[ -s "$evidence_file" ]] || return 1
	checks_json=$(<"$evidence_file")
	printf '%s' "$checks_json" | jq -e 'type == "array"' >/dev/null 2>&1 || return 1
	printf '%s' "$checks_json"
	return 0
}

#######################################
# Collect the zero-progress denominator from authoritative same-pass outcomes.
# Production callers require this path and never fall back to O(n) network gate
# re-evaluation. Standalone callers of the stuck helper retain its fallback.
# Args: $1=repo rows, $2=log file, $3=total var, $4=complete var
#######################################
_pmp_collect_same_pass_eligible_unmerged() {
	local repo_rows="$1"
	local logfile="$2"
	local total_var="$3"
	local complete_var="$4"
	local total=0 complete=1
	local repo_slug=""
	local repo_path=""
	local repo_eligible=""
	local AIDEVOPS_PULSE_REQUIRE_SAME_PASS_OUTCOME=1

	[[ "$total_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
	[[ "$complete_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
	while IFS='|' read -r repo_slug repo_path; do
		[[ -n "$repo_slug" ]] || continue
		if ! declare -F repo_allows_pulse_write_actions >/dev/null 2>&1 \
			|| ! repo_allows_pulse_write_actions "$repo_slug"; then
			continue
		fi
		if ! declare -F _pms_count_eligible_unmerged_for_repo >/dev/null 2>&1 \
			|| ! repo_eligible=$(_pms_count_eligible_unmerged_for_repo "$repo_slug" 2>/dev/null); then
			complete=0
			echo "[pulse-wrapper] Zero-progress snapshot unavailable for ${repo_slug}; aggregate not advanced" >>"$logfile"
			continue
		fi
		[[ "$repo_eligible" =~ ^[0-9]+$ ]] || { complete=0; continue; }
		total=$((total + repo_eligible))
	done <<<"$repo_rows"
	printf -v "$total_var" '%s' "$total"
	printf -v "$complete_var" '%s' "$complete"
	return 0
}

_pmp_diagnostic_seconds_for_repo() {
	local timing_rows="$1"
	local target_slug="$2"
	local row_slug="" elapsed=""

	while IFS='|' read -r row_slug elapsed; do
		[[ "$row_slug" == "$target_slug" ]] || continue
		[[ "$elapsed" =~ ^[0-9]+$ ]] || elapsed=0
		printf '%s' "$elapsed"
		return 0
	done <<<"$timing_rows"
	printf '0'
	return 0
}

#######################################
# Run expensive stuck classification only after every primary merge attempt.
# The detector receives the separate deadline and reports whether it completed.
# Args: $1=repo rows, $2=pass start, $3=log file, $4=timing rows var,
#       $5=complete var
#######################################
_pmp_run_stuck_diagnostics_for_repos() {
	local repo_rows="$1"
	local pass_start="$2"
	local logfile="$3"
	local timing_rows_var="$4"
	local complete_var="$5"
	local timing_rows="" complete=1
	local repo_slug=""
	local repo_path=""
	local diagnostics_start=""
	local stuck_start=""
	local stuck_seconds=0 repo_complete=1

	[[ "$timing_rows_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
	[[ "$complete_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
	diagnostics_start=$(_pmp_now_epoch)
	_PMP_MERGE_DIAGNOSTIC_DEADLINE_EPOCH=$(_pmp_merge_diagnostics_deadline "$pass_start" "$diagnostics_start")
	while IFS='|' read -r repo_slug repo_path; do
		[[ -n "$repo_slug" ]] || continue
		if ! declare -F repo_allows_pulse_write_actions >/dev/null 2>&1 \
			|| ! repo_allows_pulse_write_actions "$repo_slug"; then
			continue
		fi
		if _pmp_merge_diagnostics_budget_exhausted; then
			complete=0
			echo "[pulse-wrapper] Merge diagnostics: separate graceful budget exhausted before ${repo_slug}; remaining diagnostics deferred" >>"$logfile"
			break
		fi
		if ! _pmp_rest_core_priority_allows_next deferrable "merge_diagnostics:${repo_slug}"; then
			complete=0
			echo "[pulse-wrapper] Merge diagnostics: REST-core reserve reached before ${repo_slug}; remaining diagnostics deferred" >>"$logfile"
			break
		fi
		stuck_start=$(_pmp_now_epoch)
		repo_complete=1
		if declare -F pulse_merge_stuck_run_pass >/dev/null 2>&1; then
			pulse_merge_stuck_run_pass "$repo_slug" repo_complete || true
		fi
		stuck_seconds=0
		_pmp_add_elapsed_seconds stuck_seconds "$stuck_start"
		timing_rows="${timing_rows}${repo_slug}|${stuck_seconds}"$'\n'
		if [[ "$repo_complete" -ne 1 ]]; then
			complete=0
			break
		fi
	done <<<"$repo_rows"
	printf -v "$timing_rows_var" '%s' "$timing_rows"
	printf -v "$complete_var" '%s' "$complete"
	return 0
}

_pmp_log_repo_timing_rows() {
	local primary_rows="$1"
	local diagnostic_rows="$2"
	local repo_slug="" total_s=0 list_s=0 mergeability_s=0 ruleset_s=0 required_checks_s=0 list_state="complete"
	local merged=0 closed=0 failed=0 pr_count=0 stuck_s=0 enrichment_s=0 pr_s=0 slowest_pr="" trust_gate_s=0 slowest_stages="" memo_skips=0

	while IFS='|' read -r repo_slug total_s list_s mergeability_s ruleset_s required_checks_s merged closed failed pr_count list_state enrichment_s pr_s slowest_pr trust_gate_s slowest_stages memo_skips; do
		[[ -n "$repo_slug" ]] || continue
		stuck_s=$(_pmp_diagnostic_seconds_for_repo "$diagnostic_rows" "$repo_slug")
		[[ "$total_s" =~ ^[0-9]+$ ]] || total_s=0
		total_s=$((total_s + stuck_s))
		_pmp_log_repo_timing_summary "$repo_slug" "$total_s" "$list_s" "$mergeability_s" "$ruleset_s" "$required_checks_s" "$stuck_s" "$merged" "$closed" "$failed" "$pr_count" "$list_state" "$enrichment_s" "$pr_s" "$slowest_pr" "$trust_gate_s" "$slowest_stages" "$memo_skips"
	done <<<"$primary_rows"
	return 0
}

#######################################
# Persist the authoritative zero-progress signal before bounded diagnostics.
# Positive progress is conclusive even for partial/resumed passes; a no-progress
# denominator is valid only for a fresh, complete pass-local outcome snapshot.
# Args: $1=eligible, $2=merged, $3=closed, $4=pass complete,
#       $5=resumed from checkpoint, $6=outcomes complete
#######################################
_pmp_record_pass_zero_progress() {
	local eligible_unmerged="$1"
	local merged="$2"
	local closed="$3"
	local pass_complete="$4"
	local resumed_from_checkpoint="$5"
	local outcomes_complete="$6"

	declare -F pulse_merge_zero_progress_record >/dev/null 2>&1 || return 0
	if [[ "$merged" -gt 0 || "$closed" -gt 0 ]]; then
		pulse_merge_zero_progress_record 0 "$merged" "$closed" || true
		return 0
	fi
	if [[ "$pass_complete" -eq 1 && "$resumed_from_checkpoint" -eq 0 && "$outcomes_complete" -eq 1 ]]; then
		pulse_merge_zero_progress_record "$eligible_unmerged" "$merged" "$closed" || true
	fi
	return 0
}

# Persist conclusive queue-draining progress at the mutation boundary. The
# outer merge routine can be killed by its watchdog before the all-repo pass
# returns, so the end-of-pass aggregate remains a fallback rather than the only
# place that resets the zero-progress streak (GH#28285).
_pmp_record_deterministic_progress_now() {
	local merged_count="$1"
	local progress_count="$2"

	[[ "$merged_count" =~ ^[0-9]+$ ]] || merged_count=0
	[[ "$progress_count" =~ ^[0-9]+$ ]] || progress_count=0
	if [[ "$merged_count" -le 0 && "$progress_count" -le 0 ]]; then
		return 0
	fi
	if declare -F pulse_merge_zero_progress_record >/dev/null 2>&1; then
		pulse_merge_zero_progress_record 0 "$merged_count" "$progress_count" || true
	fi
	return 0
}

# A memo is only a negative scheduling hint, never merge authority. Keep the
# allowlist explicit: clock-driven repair, conflict and stale-run outcomes are
# deliberately not recorded. Canonical JSON is hashed locally; no API reads.
# GH#40794: ci_routed is the one repair outcome recorded, because it is not
# clock-driven: it holds only while the exact-head CI-repair lease names a live
# worker, so a dead or finished worker re-enters relaunch/fallback routing on
# the next pass, and any push, check, label or review change alters the key.
_pmp_verdict_key() {
	local repo_slug="$1" pr_obj="$2"
	jq -ceS --arg repo "$repo_slug" '
		select(.state == "OPEN" and (.number | type == "number")
			and (.headRefOid | type == "string" and length > 0)
			and (.updatedAt | type == "string" and length > 0))
		| [$repo, .number, .headRefOid, .updatedAt, .mergeStateStatus,
			.mergeable, (.statusCheckRollup // [] | sort_by(tojson)),
			([.labels[]?.name] | sort), .reviewDecision, .isDraft]' <<<"$pr_obj" |
		shasum -a 256 | cut -d ' ' -f 1
	return "${PIPESTATUS[0]}"
}

_pmp_evaluate_pr_with_memo() {
	local repo_slug="$1" pr_obj="$2" timing_prefix="$3" result=0
	if _pmp_negative_verdict_hit "$repo_slug" "$pr_obj"; then
		[[ -n "$timing_prefix" ]] && _pmp_add_counter_seconds "${timing_prefix}memo_skips" 1
		_pmp_add_counter_seconds _PMP_PASS_MEMO_SKIPS 1
		return 1
	fi
	# Thread counts recorded by an interactive-owned memo must come from this
	# PR's own evaluation, never a prior PR or the memo check above.
	_PMRC_LAST_REVIEW_THREAD_COUNTS=""
	_pmp_evaluate_pr_with_deadline "$repo_slug" "$pr_obj" "$timing_prefix" || result=$?
	return "$result"
}

_pmp_verdict_file() {
	local repo_slug="$1" pr_obj="$2" number=""
	[[ "$repo_slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
	number=$(jq -er '.number | numbers' <<<"$pr_obj") || return 1
	[[ "$number" =~ ^[0-9]+$ ]] || return 1
	printf '%s/%s/%s.json' "${AIDEVOPS_MERGE_VERDICT_DIR:-${HOME}/.aidevops/.agent-workspace/state/merge-verdicts}" "$repo_slug" "$number"
	return 0
}

_pmp_record_negative_verdict() {
	local repo_slug="$1" pr_obj="$2" verdict="$3" detail="${4:-}"
	local key="" state_file="" now=0 temporary=""
	case "$verdict" in
	draft | mergeable_unknown | review_unknown | cloudron_release_held | hold_for_review) detail="" ;;
	# GH#40728: detail is the exact unresolved "total:bot" thread count.
	interactive_owned) [[ "$detail" =~ ^[1-9][0-9]*:[0-9]+$ ]] || return 0 ;;
	# GH#40794: detail is the sha256 of the terminal failing required contexts.
	ci_routed) [[ "$detail" =~ ^[0-9a-f]{64}$ ]] || return 0 ;;
	*) return 0 ;;
	esac
	key=$(_pmp_verdict_key "$repo_slug" "$pr_obj") || return 0
	[[ "$key" =~ ^[0-9a-f]{64}$ ]] || return 0
	state_file=$(_pmp_verdict_file "$repo_slug" "$pr_obj") || return 0
	_pmp_now_epoch_into now
	mkdir -p "${state_file%/*}" || return 0
	temporary=$(mktemp "${state_file}.XXXXXX") || return 0
	if ! jq -cn --arg key "$key" --arg verdict "$verdict" --argjson epoch "$now" --arg detail "$detail" \
		'{key:$key,verdict:$verdict,epoch:$epoch} + (if $detail == "" then {} else {detail:$detail} end)' >"$temporary" ||
		! mv -f "$temporary" "$state_file"; then
		rm -f "$temporary"
	fi
	return 0
}

# GH#40728: record the GH#38291 interactive-ownership deferral of the PR being
# evaluated (caller-scope pr_obj). Only a same-evaluation review-thread
# snapshot of this exact PR supplies the thread counts; otherwise no memo.
_pmp_record_interactive_owned_verdict() {
	local repo_slug="$1" pr_number="$2" counts="${_PMRC_LAST_REVIEW_THREAD_COUNTS:-}" prefix=""
	prefix="${repo_slug}#${pr_number}:"
	[[ -n "${pr_obj:-}" && "$counts" == "$prefix"* ]] || return 0
	jq -e --argjson number "$pr_number" '.number == $number' <<<"$pr_obj" >/dev/null 2>&1 || return 0
	_pmp_record_negative_verdict "$repo_slug" "$pr_obj" interactive_owned "${counts#"$prefix"}"
	return 0
}

# GH#42018: record non-draft hold-for-review deferral of caller-scope pr_obj.
# Strictly a negative scheduling hint, never merge authority (#aidevops:trust-boundary).
_pmp_record_hold_for_review_verdict() {
	local repo_slug="$1" pr_number="$2"
	[[ -n "${pr_obj:-}" && "$pr_number" =~ ^[0-9]+$ ]] || return 0
	jq -e --argjson number "$pr_number" --arg rework "$_PMP_REWORK_LABEL" \
		'.number == $number and ([.labels[]?.name] | index($rework) == null)' <<<"$pr_obj" >/dev/null 2>&1 || return 0
	_pmp_record_negative_verdict "$repo_slug" "$pr_obj" hold_for_review
	return 0
}

# GH#40728: an interactive-owned memo holds only while the PR is still an
# undrafted, unheld origin:interactive PR without worker takeover, and one
# 1-point review-thread read still blocks on the same unresolved counts.
_pmp_interactive_owned_labels_hold() {
	local pr_obj="$1"
	jq -e '([.labels[]?.name] as $names | ($names | index("origin:interactive")) != null
		and ($names | index("origin:worker-takeover")) == null
		and ($names | index("hold-for-review")) == null) and (.isDraft != true)' <<<"$pr_obj" >/dev/null 2>&1 || return 1
	return 0
}

_pmp_interactive_owned_threads_unchanged() {
	local repo_slug="$1" pr_obj="$2" detail="$3" number="" base="" blocker="" clear=1
	[[ "$detail" =~ ^[1-9][0-9]*:[0-9]+$ ]] || return 1
	declare -F _pmrc_snapshot_review_threads_clear >/dev/null 2>&1 || return 1
	IFS=$'\t' read -r number base < <(jq -r '[(.number // ""), (.baseRefName // "")] | @tsv' <<<"$pr_obj") || return 1
	[[ "$number" =~ ^[0-9]+$ && -n "$base" ]] || return 1
	_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND=""
	_pmrc_snapshot_review_threads_clear "$repo_slug" "$number" "$base" || clear=0
	blocker="${_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND:-}"
	_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND=""
	[[ "$clear" -eq 0 && -n "$blocker" ]] || return 1
	[[ "$blocker" == "${PMRC_BLOCKER_REVIEW_BOT_THREADS:-}" || "$blocker" == "${PMRC_BLOCKER_REQUIRED_REVIEW_THREADS:-}" ]] || return 1
	[[ "${_PMRC_LAST_REVIEW_THREAD_COUNTS:-}" == "${repo_slug}#${number}:${detail}" ]] || return 1
	return 0
}

# GH#40794: true only while the `<repo_hash>-<pr>-<head>` lease claimed by
# _dispatch_ci_repair_session records a dispatched repair worker for this
# exact head whose pid and start time are still live. Local reads only.
_pmp_ci_repair_lease_live() {
	local repo_slug="$1" pr_number="$2" head_sha="$3" repo_hash="" state_file="" record="" pid="" pid_start=""
	local state_root="${AIDEVOPS_CI_REPAIR_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/ci-pr-repair}"
	[[ "$pr_number" =~ ^[1-9][0-9]*$ && "$head_sha" =~ ^[0-9A-Za-z]+$ ]] || return 1
	declare -F _ci_repair_pid_is_live >/dev/null 2>&1 || return 1
	declare -F _pmp_ci_repair_repo_hash >/dev/null 2>&1 || return 1
	repo_hash=$(_pmp_ci_repair_repo_hash "$repo_slug") || return 1
	state_file="${state_root}/${repo_hash}-${pr_number}-${head_sha}/state.json"
	[[ -f "$state_file" ]] || return 1
	record=$(jq -er --arg repo "$repo_slug" --arg pr "$pr_number" --arg head "$head_sha" '
		select(.repo == $repo and ((.pr // "") | tostring) == $pr and .head == $head and .status == "dispatched")
		| [(.pid // "" | tostring), (.pid_start // "" | tostring)] | @tsv' "$state_file" 2>/dev/null) || return 1
	IFS=$'\t' read -r pid pid_start <<<"$record"
	_ci_repair_pid_is_live "$pid" "$pid_start" || return 1
	return 0
}

# GH#40794: record the routed terminal-red outcome of the PR being evaluated
# (caller-scope pr_obj) only when the route left a live exact-head repair.
_pmp_record_ci_routed_verdict() {
	local repo_slug="$1" pr_number="$2" head_sha="$3" signature="$4"
	[[ -n "${pr_obj:-}" && "$signature" =~ ^[0-9a-f]{64}$ ]] || return 0
	jq -e --argjson number "$pr_number" --arg head "$head_sha" \
		'.number == $number and .headRefOid == $head' <<<"$pr_obj" >/dev/null 2>&1 || return 0
	_pmp_ci_repair_lease_live "$repo_slug" "$pr_number" "$head_sha" || return 0
	_pmp_record_negative_verdict "$repo_slug" "$pr_obj" ci_routed "$signature"
	return 0
}

_pmp_ci_routed_lease_holds() {
	local repo_slug="$1" pr_obj="$2" detail="$3" number="" head=""
	[[ "$detail" =~ ^[0-9a-f]{64}$ ]] || return 1
	IFS=$'\t' read -r number head < <(jq -r '[(.number // ""), (.headRefOid // "")] | @tsv' <<<"$pr_obj") || return 1
	_pmp_ci_repair_lease_live "$repo_slug" "$number" "$head" || return 1
	return 0
}

_pmp_negative_verdict_hit() {
	local repo_slug="$1" pr_obj="$2" ttl="${AIDEVOPS_MERGE_VERDICT_TTL_S:-1800}"
	local key="" state_file="" record="" verdict="" epoch="" now=0 age=0 number="" detail="" verdict_ttl=""
	# Due durable events require queue claim/refresh/acknowledgement, even if
	# a stale broad-list object happens to match an earlier negative memo.
	jq -e '._pulseDeferredRetry != true' <<<"$pr_obj" >/dev/null || return 1
	[[ "$ttl" =~ ^[0-9]+$ && "$ttl" -gt 0 ]] || return 1
	state_file=$(_pmp_verdict_file "$repo_slug" "$pr_obj") || return 1
	[[ -f "$state_file" ]] || return 1
	key=$(_pmp_verdict_key "$repo_slug" "$pr_obj") || return 1
	[[ "$key" =~ ^[0-9a-f]{64}$ ]] || return 1
	record=$(jq -er --arg key "$key" 'select(.key == $key)
		| select(.epoch | type == "number" and floor == . and . >= 0)
		| [.verdict, .epoch, (.detail // "-")] | @tsv' "$state_file" 2>/dev/null) || return 1
	IFS=$'\t' read -r verdict epoch detail <<<"$record"
	# Re-check the negative condition as well as the key: even a stale or damaged
	# memo must not park an apparently eligible PR. Never cache pass/eligible.
	case "$verdict" in
	draft) jq -e --arg rework "$_PMP_REWORK_LABEL" '.isDraft == true and ([.labels[]?.name] | index($rework) == null)' <<<"$pr_obj" >/dev/null || return 1 ;;
	mergeable_unknown) jq -e --arg unknown "${PULSE_UNKNOWN_STATE:-UNKNOWN}" '((.mergeable // "") | tostring) as $m | ($m == "" or $m == $unknown)' <<<"$pr_obj" >/dev/null || return 1 ;;
	review_unknown) jq -e --arg unknown "${PULSE_UNKNOWN_STATE:-UNKNOWN}" '((.reviewDecision // "") | tostring) as $d | ($d == "" or $d == $unknown)' <<<"$pr_obj" >/dev/null || return 1 ;;
	interactive_owned) _pmp_interactive_owned_labels_hold "$pr_obj" || return 1 ;;
	ci_routed) _pmp_ci_routed_lease_holds "$repo_slug" "$pr_obj" "$detail" || return 1 ;;
	hold_for_review) jq -e --arg rework "$_PMP_REWORK_LABEL" '.isDraft != true and ([.labels[]?.name] | index("hold-for-review") != null and index($rework) == null)' <<<"$pr_obj" >/dev/null || return 1; verdict_ttl="${AIDEVOPS_MERGE_VERDICT_HOLD_TTL_S:-900}" ;;
	cloudron_release_held) jq -e '.isDraft != true' <<<"$pr_obj" >/dev/null || return 1; verdict_ttl="${AIDEVOPS_MERGE_VERDICT_CLOUDRON_TTL_S:-900}" ;;
	*) return 1 ;;
	esac
	if [[ -n "$verdict_ttl" ]]; then
		[[ "$verdict_ttl" =~ ^[1-9][0-9]*$ ]] || return 1
		[[ "$verdict_ttl" -ge "$ttl" ]] || ttl="$verdict_ttl"
	fi
	_pmp_now_epoch_into now
	age=$((now - epoch))
	[[ "$age" -ge 0 && "$age" -lt "$ttl" ]] || return 1
	# Expire before the review-thread read, so a stale memo costs no API call.
	if [[ "$verdict" == interactive_owned ]]; then
		_pmp_interactive_owned_threads_unchanged "$repo_slug" "$pr_obj" "$detail" || return 1
	fi
	number=$(jq -r '.number' <<<"$pr_obj") || return 1
	printf '[pulse-wrapper] Merge pass: PR #%s unchanged since %s (memo age %ss)\n' "$number" "$verdict" "$age" >>"$LOGFILE"
	return 0
}

# Query up to 50 aliases per read. Only explicit integer zero counts are
# authoritative; partial/malformed/error responses fall back to per-repo reads.
# Stdout is a newline-separated list of confirmed empty repository slugs.
_pmp_empty_repo_prefilter() {
	local repo_rows="$1" slug="" path="" owner="" name="" query="" aliases='{}' count=0
	local AIDEVOPS_GH_DEADLINE_EPOCH="${AIDEVOPS_GH_DEADLINE_EPOCH:-}"
	_pmp_apply_merge_api_deadline
	while IFS='|' read -r slug path; do
		[[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || continue
		owner="${slug%/*}"; name="${slug#*/}"
		query="${query} r${count}: repository(owner:\"${owner}\",name:\"${name}\") { pullRequests(states: OPEN) { totalCount } }"
		aliases=$(jq -cn --argjson aliases "$aliases" --arg alias "r${count}" --arg slug "$slug" '$aliases + {($alias):$slug}') || return 1
		count=$((count + 1))
		if [[ "$count" -eq 50 ]]; then
			_pmp_empty_repo_prefilter_chunk "$query" "$aliases"
			query=""; aliases='{}'; count=0
		fi
	done <<<"$repo_rows"
	[[ "$count" -eq 0 ]] || _pmp_empty_repo_prefilter_chunk "$query" "$aliases"
	return 0
}

_pmp_empty_repo_prefilter_chunk() {
	local query="$1" aliases="$2" response=""
	response=$(_gh_with_timeout read gh api graphql -f "query={${query}}" 2>/dev/null) || return 0
	jq -er --argjson aliases "$aliases" '
		select((.errors // [] | length) == 0) | .data | objects | to_entries[]
		| select(.value.pullRequests.totalCount == 0) | $aliases[.key] // empty' <<<"$response" 2>/dev/null || true
	return 0
}

_pmp_filter_empty_merge_repos() {
	local rows="$1" destination="$2" empty_repos="" filtered="" slug="" path=""
	[[ "$destination" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
	empty_repos=$(_pmp_empty_repo_prefilter "$rows") || empty_repos=""
	_PMP_PREFILTER_EMPTY_REPOS=""
	while IFS='|' read -r slug path; do
		[[ -n "$slug" ]] || continue
		if [[ $'\n'"$empty_repos"$'\n' == *$'\n'"$slug"$'\n'* ]] && ! _pmp_repo_has_queue_work "$slug"; then
			_pmp_add_counter_seconds _PMP_PREFILTER_SKIPPED_REPOS 1
			_PMP_PREFILTER_EMPTY_REPOS="${_PMP_PREFILTER_EMPTY_REPOS}${slug}"$'\n'
		else
			filtered="${filtered}${slug}|${path}"$'\n'
		fi
	done <<<"$rows"
	printf -v "$destination" '%s' "$filtered"
	return 0
}

_pmp_repo_has_queue_work() {
	local repo_slug="$1" keys=""
	declare -F _pulse_merge_queue_priority_keys >/dev/null 2>&1 || return 1
	keys=$(_pulse_merge_queue_priority_keys "$repo_slug") || return 0
	[[ -n "$keys" ]] || return 1
	return 0
}

_pmp_skip_prefiltered_repo() {
	local repo_slug="$1" checkpoint_file="$2"
	[[ $'\n'"${_PMP_PREFILTER_EMPTY_REPOS:-}" == *$'\n'"$repo_slug"$'\n'* ]] || return 1
	_pmp_clear_merge_pr_cursor "${PULSE_MERGE_PR_CURSOR_FILE:-}" "$repo_slug"
	_pmp_clear_merge_enrichment_state "$repo_slug"
	_pmp_write_merge_checkpoint "$checkpoint_file" "$repo_slug"
	return 0
}

_pmp_process_merge_repo_for_pass() {
	local repo_slug="$1"
	local checkpoint_file="$2"
	local logfile="$3"
	local stop_flag="$4"
	local total_merged_var="$5"
	local total_closed_var="$6"
	local total_failed_var="$7"
	local completed_all_var="$8"
	_PMP_LAST_REPO_TIMING_ROW=""

	if _pmp_merge_pass_budget_exhausted; then
		printf -v "$completed_all_var" '%s' '0'
		return 0
	fi
	_pmp_skip_prefiltered_repo "$repo_slug" "$checkpoint_file" && return 0
	if ! declare -F repo_allows_pulse_write_actions >/dev/null 2>&1 \
		|| ! repo_allows_pulse_write_actions "$repo_slug"; then
		echo "[pulse-wrapper] Deterministic merge pass skipped ${repo_slug}: repo role is contributor/read-only" >>"$logfile"
		_pmp_write_merge_checkpoint "$checkpoint_file" "$repo_slug"
		return 0
	fi
	if ! _pmp_rest_core_priority_allows_next progress "merge_repo:${repo_slug}"; then
		echo "[pulse-wrapper] Deterministic merge pass paused before ${repo_slug}: REST-core launch headroom unavailable; checkpoint retained" >>"$logfile"
		printf -v "$completed_all_var" '%s' '0'
		return 0
	fi

	local repo_merged=0 repo_closed=0 repo_failed=0 _mr_repo_pr_count=0
	local _mr_repo_list_s=0 _mr_repo_mergeability_s=0 _mr_repo_ruleset_s=0 _mr_repo_required_checks_s=0 _mr_repo_list_state="complete"
	local _mr_repo_enrichment_s=0 _mr_repo_pr_s=0 _mr_repo_slowest_pr="" _mr_repo_trust_gate_s=0 _mr_repo_slowest_stages=""
	local _mr_repo_memo_skips=0
	local _mr_repo_start _mr_repo_total_s=0
	_mr_repo_start=$(_pmp_now_epoch)

	local _mr_repo_rc=0
	_PMP_MERGE_REPO_SLICE_DEADLINE_EPOCH=$(_pmp_merge_repo_slice_deadline)
	_PMP_MERGE_REPO_SLICE_PROGRESS=0
	_merge_ready_prs_for_repo "$repo_slug" repo_merged repo_closed repo_failed _mr_repo_pr_count "_mr_repo_" || _mr_repo_rc=$?
	declare -F _pmp_stage_timing_discard >/dev/null 2>&1 && _pmp_stage_timing_discard # GH#38259: every return path
	local _mr_slice_hit=0
	# Slice-only pause: the slice deadline elapsed but the pass budget did not.
	if [[ "$_mr_repo_rc" -eq 5 && "${_PMP_MERGE_REPO_SLICE_DEADLINE_EPOCH:-0}" -gt 0 ]] \
		&& _pmp_merge_pass_budget_exhausted && ! _pmp_merge_whole_pass_budget_exhausted; then
		_mr_slice_hit=1
	fi
	_PMP_MERGE_REPO_SLICE_DEADLINE_EPOCH=0
	_PMP_MERGE_REPO_SLICE_PROGRESS=0
	_pmp_add_counter_var "$total_merged_var" "$repo_merged"
	_pmp_add_counter_var "$total_closed_var" "$repo_closed"
	_pmp_add_counter_var "$total_failed_var" "$repo_failed"
	_pmp_add_elapsed_seconds _mr_repo_total_s "$_mr_repo_start"
	_PMP_LAST_REPO_TIMING_ROW="${repo_slug}|${_mr_repo_total_s}|${_mr_repo_list_s}|${_mr_repo_mergeability_s}|${_mr_repo_ruleset_s}|${_mr_repo_required_checks_s}|${repo_merged}|${repo_closed}|${repo_failed}|${_mr_repo_pr_count}|${_mr_repo_list_state}|${_mr_repo_enrichment_s}|${_mr_repo_pr_s}|${_mr_repo_slowest_pr}|${_mr_repo_trust_gate_s}|${_mr_repo_slowest_stages}|${_mr_repo_memo_skips}"
	if [[ "$_mr_repo_rc" -eq 5 ]]; then
		if [[ "$_mr_slice_hit" -eq 1 && ! -f "$stop_flag" ]]; then
			# Per-repo slice used (GH#38213): keep this repo's own PR cursor,
			# checkpoint here and let the walk continue with the next repo.
			echo "[pulse-wrapper] Deterministic merge pass: repo slice used for ${repo_slug}; PR cursor persisted, continuing with next repo" >>"$logfile"
			_PMP_REPO_SLICE_PAUSED=1
			_pmp_write_merge_checkpoint "$checkpoint_file" "$repo_slug"
			return 0
		fi
		echo "[pulse-wrapper] Deterministic merge pass paused mid-repo ${repo_slug}; PR cursor persisted" >>"$logfile"
		printf -v "$completed_all_var" '%s' '0'
		return 0
	fi

	_pmp_write_merge_checkpoint "$checkpoint_file" "$repo_slug"
	_pmp_clear_merge_pr_cursor "${PULSE_MERGE_PR_CURSOR_FILE:-}" "$repo_slug"

	if [[ -f "$stop_flag" ]]; then
		echo "[pulse-wrapper] Deterministic merge pass: stop flag appeared mid-run" >>"$logfile"
		printf -v "$completed_all_var" '%s' '0'
	fi
	return 0
}

# Initialise pass-level deadlines and per-repo slice state. Args: $1=pass start
_pmp_init_merge_pass_deadlines() {
	local pass_start="$1"

	_PMP_MERGE_PASS_START_EPOCH="$pass_start"
	_PMP_MERGE_PASS_DEADLINE_EPOCH=$(_pmp_merge_pass_budget_deadline "$pass_start")
	_PMP_MERGE_REPO_SLICE_DEADLINE_EPOCH=0
	_PMP_MERGE_REPO_SLICE_PROGRESS=0
	_PMP_REPO_SLICE_PAUSED=0
	return 0
}

# Create the same-pass outcome directory. Stdout: path (empty when unavailable)
_pmp_create_merge_outcome_dir() {
	local logfile="$1"
	local outcome_dir=""

	outcome_dir=$(mktemp -d "${TMPDIR:-/tmp}/aidevops-pulse-merge-outcomes.XXXXXX" 2>/dev/null) || outcome_dir=""
	if [[ -z "$outcome_dir" ]]; then
		echo "[pulse-wrapper] Same-pass merge outcome cache unavailable; zero-progress aggregate will fail closed" >>"$logfile"
	fi
	printf '%s' "$outcome_dir"
	return 0
}

_pmp_collect_parallel_merge_results() {
	local parallel_dir="$1"
	local launched_count="$2"
	local total_merged_var="$3"
	local total_closed_var="$4"
	local total_failed_var="$5"
	local completed_all_var="$6"
	local timing_rows_var="$7"
	local no_blocker="none"
	local r_idx=0 result_file="" key="" val=""
	local r_merged=0 r_closed=0 r_failed=0 r_completed=0 r_slice_paused=0 r_memo=0
	local r_timing="" r_bkind="$no_blocker" r_bfp="-"
	local agg_timing="${!timing_rows_var:-}"

	while [[ "$r_idx" -lt "$launched_count" ]]; do
		result_file="${parallel_dir}/${r_idx}.result"
		if [[ ! -f "$result_file" ]]; then
			printf -v "$completed_all_var" '%s' '0'
			r_idx=$((r_idx + 1))
			continue
		fi
		r_merged=0 r_closed=0 r_failed=0 r_completed=0 r_slice_paused=0 r_memo=0
		r_timing="" r_bkind="$no_blocker" r_bfp="-"
		while IFS='=' read -r key val; do
			case "$key" in
			MERGED) r_merged="$val" ;;
			CLOSED) r_closed="$val" ;;
			FAILED) r_failed="$val" ;;
			COMPLETED) r_completed="$val" ;;
			SLICE_PAUSED) r_slice_paused="$val" ;;
			MEMO_SKIPS) r_memo="$val" ;;
			BLOCKER_KIND) r_bkind="$val" ;;
			BLOCKER_FP) r_bfp="$val" ;;
			TIMING) r_timing="$val" ;;
			esac
		done <"$result_file"
		_pmp_add_counter_var "$total_merged_var" "$r_merged"
		_pmp_add_counter_var "$total_closed_var" "$r_closed"
		_pmp_add_counter_var "$total_failed_var" "$r_failed"
		_pmp_add_counter_seconds _PMP_PASS_MEMO_SKIPS "$r_memo"
		[[ "$r_completed" -eq 1 ]] || printf -v "$completed_all_var" '%s' '0'
		[[ "$r_slice_paused" -eq 1 ]] && _PMP_REPO_SLICE_PAUSED=1
		if [[ -n "$r_timing" ]]; then
			agg_timing="${agg_timing}${r_timing}"$'\n'
		fi
		if [[ "${_PULSE_CYCLE_BLOCKER_KIND:-$no_blocker}" == "$no_blocker" && "$r_bkind" != "$no_blocker" ]]; then
			_PULSE_CYCLE_BLOCKER_KIND="$r_bkind"
			_PULSE_CYCLE_BLOCKER_FINGERPRINT="$r_bfp"
		fi
		r_idx=$((r_idx + 1))
	done
	printf -v "$timing_rows_var" '%s' "$agg_timing"
	return 0
}

# Run active repositories in bounded parallel subshells (GH#42258).
# Per-repo PR processing remains strictly sequential inside each subshell.
# Uses POSIX-portable FIFO slot waiting (no wait -n) for Bash 3.2 compatibility.
_pmp_run_merge_repos_parallel() {
	local repo_rows="$1" checkpoint_file="$2" logfile="$3" stop_flag="$4" outcome_dir="$5"
	local concurrency="$6" total_merged_var="$7" total_closed_var="$8" total_failed_var="$9"
	local completed_all_var="${10}" timing_rows_var="${11}"
	local parallel_dir="${outcome_dir}/parallel" no_blocker="none"
	mkdir -p "$parallel_dir" || return 1

	local -a active_slugs=() slot_pids=()
	local slug="" _unused_path="" idx=0 pid=""
	while IFS='|' read -r slug _unused_path; do
		[[ -n "$slug" ]] || continue
		_pmp_skip_prefiltered_repo "$slug" "$checkpoint_file" && continue
		active_slugs+=("$slug")
	done <<<"$repo_rows"
	[[ "${#active_slugs[@]}" -gt 0 ]] || return 0

	while [[ "$idx" -lt "${#active_slugs[@]}" ]]; do
		if [[ -f "$stop_flag" ]]; then
			echo "[pulse-wrapper] Deterministic merge pass: stop flag appeared mid-run (parallel launch)" >>"$logfile"
			printf -v "$completed_all_var" '%s' '0'
			break
		fi
		if _pmp_merge_pass_budget_exhausted; then
			printf -v "$completed_all_var" '%s' '0'
			break
		fi
		while [[ "${#slot_pids[@]}" -ge "$concurrency" ]]; do
			wait "${slot_pids[0]}" 2>/dev/null || true
			slot_pids=("${slot_pids[@]:1}")
		done
		slug="${active_slugs[$idx]}"
		(
			local sub_merged=0 sub_closed=0 sub_failed=0 sub_completed=1
			local _PMP_PASS_MEMO_SKIPS=0 _PMP_REPO_SLICE_PAUSED=0 _PMP_LAST_REPO_TIMING_ROW=""
			local _PULSE_CYCLE_BLOCKER_KIND="$no_blocker" _PULSE_CYCLE_BLOCKER_FINGERPRINT="-"
			_pmp_process_merge_repo_for_pass "$slug" "${parallel_dir}/${idx}.checkpoint" "$logfile" "$stop_flag" \
				sub_merged sub_closed sub_failed sub_completed
			printf 'MERGED=%s\nCLOSED=%s\nFAILED=%s\nCOMPLETED=%s\nSLICE_PAUSED=%s\nMEMO_SKIPS=%s\nBLOCKER_KIND=%s\nBLOCKER_FP=%s\nTIMING=%s\n' \
				"$sub_merged" "$sub_closed" "$sub_failed" "$sub_completed" "${_PMP_REPO_SLICE_PAUSED:-0}" \
				"${_PMP_PASS_MEMO_SKIPS:-0}" "${_PULSE_CYCLE_BLOCKER_KIND:-$no_blocker}" "${_PULSE_CYCLE_BLOCKER_FINGERPRINT:--}" \
				"${_PMP_LAST_REPO_TIMING_ROW:-}" >"${parallel_dir}/${idx}.result"
		) &
		slot_pids+=("$!")
		idx=$((idx + 1))
	done
	if [[ "${#slot_pids[@]}" -gt 0 ]]; then
		for pid in "${slot_pids[@]}"; do
			wait "$pid" 2>/dev/null || true
		done
	fi
	_pmp_collect_parallel_merge_results "$parallel_dir" "$idx" \
		"$total_merged_var" "$total_closed_var" "$total_failed_var" "$completed_all_var" "$timing_rows_var"
	return 0
}

_pmp_run_merge_repos_for_pass() {
	local repo_rows="$1" active_rows="$2" checkpoint_file="$3" checkpoint="$4" _pmp_rp="$5"
	local logfile="$6" stop_flag="$7" outcome_dir="$8" total_merged_var="$9"
	local total_closed_var="${10}" total_failed_var="${11}" completed_all_var="${12}" timing_rows_var="${13}"
	local concurrency="${PULSE_MERGE_REPO_CONCURRENCY:-1}" active_count=0 repo_slug="" repo_path=""
	[[ "$concurrency" =~ ^[1-9][0-9]*$ ]] || concurrency=1
	[[ "$concurrency" -le 8 ]] || concurrency=8
	while IFS='|' read -r repo_slug repo_path; do
		[[ -n "$repo_slug" ]] && active_count=$((active_count + 1))
	done <<<"$active_rows"
	if [[ "$concurrency" -gt 1 && "$_pmp_rp" -eq 1 && -n "$outcome_dir" ]]; then
		# Checkpoint resume: keep only repos after the checkpoint repo (GH#42266).
		local _resume_pending="$_pmp_rp" remaining_rows="" remaining_active=0 row_slug="" row_path=""
		while IFS='|' read -r row_slug row_path; do
			[[ -n "$row_slug" ]] || continue
			_pmp_checkpoint_resume_skip_repo "$row_slug" "$checkpoint" _resume_pending && continue
			remaining_rows="${remaining_rows}${row_slug}|${row_path}"$'\n'
		done <<<"$repo_rows"
		while IFS='|' read -r row_slug row_path; do
			[[ -n "$row_slug" ]] || continue
			_pmp_skip_prefiltered_repo "$row_slug" "$checkpoint_file" && continue
			remaining_active=$((remaining_active + 1))
		done <<<"$remaining_rows"
		if [[ "$remaining_active" -gt 1 ]]; then
			_pmp_run_merge_repos_parallel "$remaining_rows" "$checkpoint_file" "$logfile" "$stop_flag" "$outcome_dir" \
				"$concurrency" "$total_merged_var" "$total_closed_var" "$total_failed_var" "$completed_all_var" "$timing_rows_var"
			return 0
		fi
	fi
	if [[ "$concurrency" -gt 1 && "$_pmp_rp" -eq 0 && "$active_count" -gt 1 && -n "$outcome_dir" ]]; then
		_pmp_run_merge_repos_parallel "$repo_rows" "$checkpoint_file" "$logfile" "$stop_flag" "$outcome_dir" \
			"$concurrency" "$total_merged_var" "$total_closed_var" "$total_failed_var" "$completed_all_var" "$timing_rows_var"
		return 0
	fi
	local agg_timing="${!timing_rows_var:-}"
	while IFS='|' read -r repo_slug repo_path; do
		[[ -n "$repo_slug" ]] || continue
		if _pmp_checkpoint_resume_skip_repo "$repo_slug" "$checkpoint" _pmp_rp; then
			continue
		fi
		_pmp_process_merge_repo_for_pass "$repo_slug" "$checkpoint_file" "$logfile" "$stop_flag" \
			"$total_merged_var" "$total_closed_var" "$total_failed_var" "$completed_all_var"
		if [[ -n "${_PMP_LAST_REPO_TIMING_ROW:-}" ]]; then
			agg_timing="${agg_timing}${_PMP_LAST_REPO_TIMING_ROW}"$'\n'
		fi
		if [[ "${!completed_all_var:-1}" -eq 0 ]]; then
			break
		fi
	done <<<"$repo_rows"
	printf -v "$timing_rows_var" '%s' "$agg_timing"
	return 0
}

merge_ready_prs_all_repos() {
	# Initialise required env vars with ${VAR:-default} guards so this
	# function can be called standalone from pulse-merge-routine.sh (t2862)
	# without relying on pulse-wrapper.sh having set them in the bootstrap.
	# When called from pulse-wrapper.sh the pre-existing values are kept.
	local _mr_stop_flag="${STOP_FLAG:-${HOME}/.aidevops/logs/pulse-session.stop}"
	local _mr_repos_json="${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}"
	local _mr_logfile="${LOGFILE:-${HOME}/.aidevops/logs/pulse.log}"
	local _mr_checkpoint_file="${PULSE_MERGE_CHECKPOINT_FILE:-${HOME}/.aidevops/logs/pulse-merge-checkpoint}"
	PULSE_MERGE_PR_CURSOR_FILE="${PULSE_MERGE_PR_CURSOR_FILE:-${_mr_checkpoint_file}.pr-cursor}"
	PULSE_MERGE_BATCH_LIMIT="${PULSE_MERGE_BATCH_LIMIT:-50}"
	local _mr_pass_start
	_mr_pass_start=$(_pmp_now_epoch)
	_pmp_init_merge_pass_deadlines "$_mr_pass_start"

	if [[ -f "$_mr_stop_flag" ]]; then
		echo "[pulse-wrapper] Deterministic merge pass skipped: stop flag present" >>"$_mr_logfile"
		return 0
	fi

	if [[ ! -f "$_mr_repos_json" ]]; then
		echo "[pulse-wrapper] Deterministic merge pass skipped: repos.json not found" >>"$_mr_logfile"
		return 0
	fi

	local total_merged=0 total_closed=0 total_failed=0
	local _PMP_PASS_MEMO_SKIPS=0 _PMP_PREFILTER_SKIPPED_REPOS=0 _PMP_PREFILTER_EMPTY_REPOS=""

	local total_eligible_unmerged=0
	local AIDEVOPS_PULSE_MERGE_OUTCOME_DIR=""
	local _mr_repo_rows="" _mr_active_repo_rows=""
	local _mr_checkpoint="" _mr_resume_pending=0 _mr_resumed_from_checkpoint=0
	local _mr_completed_all=1 _mr_outcomes_complete=1 _mr_diagnostics_complete=1
	local _mr_primary_timing_rows="" _mr_diagnostic_timing_rows=""
	AIDEVOPS_PULSE_MERGE_OUTCOME_DIR=$(_pmp_create_merge_outcome_dir "$_mr_logfile")

	_mr_repo_rows=$(jq -r '.initialized_repos[] | select(.maintenance != false and .pulse == true and (.local_only // false) == false and .slug != "") | [.slug, .path] | join("|")' "$_mr_repos_json" 2>/dev/null) || _mr_repo_rows=""
	_pmp_filter_empty_merge_repos "$_mr_repo_rows" _mr_active_repo_rows || _mr_active_repo_rows="$_mr_repo_rows"
	_pmp_prepare_merge_checkpoint_resume "$_mr_repo_rows" "$_mr_checkpoint_file" "$_mr_logfile" \
		_mr_checkpoint _mr_resume_pending _mr_resumed_from_checkpoint || true

	_pmp_run_merge_repos_for_pass "$_mr_repo_rows" "$_mr_active_repo_rows" "$_mr_checkpoint_file" \
		"$_mr_checkpoint" "$_mr_resume_pending" "$_mr_logfile" "$_mr_stop_flag" "$AIDEVOPS_PULSE_MERGE_OUTCOME_DIR" \
		total_merged total_closed total_failed _mr_completed_all _mr_primary_timing_rows

	if [[ "$_mr_completed_all" -eq 1 ]]; then
		_pmp_clear_merge_checkpoint "$_mr_checkpoint_file"
		# Per-repo cursors survive the pass; only drop repos no longer walked.
		_pmp_prune_merge_pr_cursors "$PULSE_MERGE_PR_CURSOR_FILE" "$_mr_repo_rows" "$_mr_logfile"
	fi
	if [[ "$_mr_completed_all" -eq 1 ]]; then
		if [[ "$_mr_resumed_from_checkpoint" -eq 0 && "${_PMP_REPO_SLICE_PAUSED:-0}" -eq 0 ]]; then
			_pmp_collect_same_pass_eligible_unmerged "$_mr_active_repo_rows" "$_mr_logfile" \
				total_eligible_unmerged _mr_outcomes_complete || _mr_outcomes_complete=0
		fi
	fi
	[[ "${_PMP_REPO_SLICE_PAUSED:-0}" -eq 1 ]] && _mr_outcomes_complete=0
	# Record the all-repository throughput signal before expensive diagnostics so
	# the watchdog cannot erase a completed primary-pass result (t3193).
	_pmp_record_pass_zero_progress "$total_eligible_unmerged" "$total_merged" "$total_closed" \
		"$_mr_completed_all" "$_mr_resumed_from_checkpoint" "$_mr_outcomes_complete"
	if [[ "$_mr_completed_all" -eq 1 ]]; then
		_pmp_run_stuck_diagnostics_for_repos "$_mr_active_repo_rows" "$_mr_pass_start" "$_mr_logfile" \
			_mr_diagnostic_timing_rows _mr_diagnostics_complete || _mr_diagnostics_complete=0
	fi
	_pmp_log_repo_timing_rows "$_mr_primary_timing_rows" "$_mr_diagnostic_timing_rows"

	echo "[pulse-wrapper] Deterministic merge pass complete: merged=${total_merged}, closed_conflicting=${total_closed}, failed=${total_failed}, eligible_unmerged=${total_eligible_unmerged}, diagnostics_complete=${_mr_diagnostics_complete}" >>"$_mr_logfile"
	# Write health counter deltas to a temp file (GH#18571, GH#15107).
	# run_stage_with_timeout backgrounds this function in a subshell, so
	# direct updates to _PULSE_HEALTH_* variables are lost on return.
	# The parent process reads this file after the stage completes.
	local _health_delta_file="${TMPDIR:-/tmp}/pulse-health-merge-$$.tmp"
	printf '%s %s %s %s\n' \
		"$total_merged" "$total_closed" \
		"${_PULSE_CYCLE_BLOCKER_KIND:-none}" \
		"${_PULSE_CYCLE_BLOCKER_FINGERPRINT:--}" \
		>"$_health_delta_file" || true
	local _mr_pass_total_s=0
	_pmp_add_elapsed_seconds _mr_pass_total_s "$_mr_pass_start"
	echo "[pulse-wrapper] deterministic_merge_pass timing: total_s=${_mr_pass_total_s} merged=${total_merged} closed_conflicting=${total_closed} failed=${total_failed} eligible_unmerged=${total_eligible_unmerged} memo_skips=${_PMP_PASS_MEMO_SKIPS} prefilter_skipped_repos=${_PMP_PREFILTER_SKIPPED_REPOS}" >>"$_mr_logfile"
	[[ -n "$AIDEVOPS_PULSE_MERGE_OUTCOME_DIR" ]] && rm -rf -- "$AIDEVOPS_PULSE_MERGE_OUTCOME_DIR"
	return 0
}
