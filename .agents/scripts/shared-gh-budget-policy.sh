#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Pure reset-aware scheduling hints. Request admission owns actual quota spend.

# Scale the worker reserve proportionally to time remaining in the quota window
# using ceiling division (so a full-window test snapshot with 1-3s elapsed
# retains its exact boundary) while keeping a small floor for active workers
# right up to reset (GH#42273).
_gh_budget_scaled_worker_reserve() {
	local reserve_cap="$1"
	local reset="$2"
	local min_floor="${3:-50}"
	local now="${4:-}"
	local window="${5:-3600}"
	[[ "$reserve_cap" =~ ^[0-9]+$ ]] || return 1
	[[ "$reserve_cap" -gt 0 ]] || {
		printf '0\n'
		return 0
	}
	if [[ ! "$reset" =~ ^[1-9][0-9]{0,9}$ || ! "$window" =~ ^[1-9][0-9]{0,5}$ ]]; then
		printf '%s\n' "$reserve_cap"
		return 0
	fi
	[[ -n "$now" ]] || now=$(date +%s)
	[[ "$now" =~ ^[0-9]{1,10}$ ]] || {
		printf '%s\n' "$reserve_cap"
		return 0
	}
	local left=$((reset - now))
	if [[ "$left" -le 0 ]]; then
		printf '0\n'
		return 0
	fi
	[[ "$left" -le "$window" ]] || left="$window"
	local scaled=$((((reserve_cap * left) + window - 1) / window))
	if [[ "$min_floor" =~ ^[1-9][0-9]*$ && "$scaled" -lt "$min_floor" ]]; then
		scaled="$min_floor"
	fi
	[[ "$scaled" -le "$reserve_cap" ]] || scaled="$reserve_cap"
	printf '%s\n' "$scaled"
	return 0
}

# Optional pulse work must leave a worker reserve that decays proportionally
# over the remaining quota window instead of holding a flat 20% cliff into the
# final 10-15 minutes of every hour (GH#42273). Missing/unknown reset retains
# the full percentage cap fail-closed. This is a scheduling hint, not admission.
gh_budget_worker_reserve_allows() {
	local remaining="${1:-${AIDEVOPS_PULSE_REST_CORE_BUDGET_REMAINING:-}}"
	local limit="${2:-${AIDEVOPS_PULSE_REST_CORE_BUDGET_LIMIT:-}}"
	local reset="${3:-${AIDEVOPS_PULSE_REST_CORE_BUDGET_RESET:-}}"
	local percent="${AIDEVOPS_PULSE_WORKER_RESERVE_PERCENT:-20}"
	local min_floor="${AIDEVOPS_PULSE_WORKER_RESERVE_MIN_POINTS:-50}"
	# Force base 10 so values like 08/09 are not parsed as invalid octal.
	[[ "$percent" =~ ^[0-9]{1,2}$ && "$((10#$percent))" -le 90 ]] || percent=20
	percent=$((10#$percent))
	[[ "$min_floor" =~ ^[0-9]{1,4}$ ]] || min_floor=50
	min_floor=$((10#$min_floor))
	# Standalone routines have no wrapper-exported snapshot; long review loops
	# can also outlive one. Reuse the authoritative short gate cache, not a new
	# per-page quota request or indefinitely stale inherited environment.
	if [[ "$#" -eq 0 ]] && declare -F pulse_rest_core_priority_snapshot >/dev/null 2>&1; then
		local snapshot="" mode="" _adaptive="" _soft="" _hard="" _extra=""
		snapshot=$(pulse_rest_core_priority_snapshot 15) || snapshot=""
		read -r mode remaining limit _adaptive _soft _hard reset _extra <<<"$snapshot"
		# Operator-disabled quota gating reports "?" values by design; that is
		# not missing evidence, so do not defer optional work on it.
		[[ "$mode" == "disabled" ]] && return 0
		if [[ ! "$remaining" =~ ^[0-9]{1,9}$ || ! "$limit" =~ ^[1-9][0-9]{0,8}$ ]]; then
			printf '[pulse-budget] Deferring optional REST work: quota evidence unavailable\n' >&2
			return 1
		fi
	fi
	# Unknown evidence is left to the existing fail-closed quota policy.
	[[ "$remaining" =~ ^[0-9]{1,9}$ && "$limit" =~ ^[1-9][0-9]{0,8}$ ]] || return 0
	local reserve_cap=$(((limit * percent + 99) / 100))
	local threshold="$reserve_cap"
	if [[ "$reset" =~ ^[1-9][0-9]{0,9}$ ]]; then
		threshold=$(_gh_budget_scaled_worker_reserve "$reserve_cap" "$reset" "$min_floor") || threshold="$reserve_cap"
	fi
	if [[ "$remaining" -le "$threshold" ]]; then
		printf '[pulse-budget] Deferring optional REST work at worker reserve (%s/%s, threshold=%s, reserve=%s%%)\n' \
			"$remaining" "$limit" "$threshold" "$percent" >&2
		return 1
	fi
	return 0
}

gh_budget_window_threshold() {
	local cap="$1"
	local reset="$2"
	local now="${3:-}"
	local window="${4:-3600}"
	[[ "$cap" =~ ^[0-9]+$ ]] || return 1
	[[ -n "$now" ]] || now=$(date +%s)
	# Missing evidence cannot invent a reset or restore quota. Preserve the
	# configured scheduling hint until a valid snapshot replaces it.
	if [[ ! "$reset" =~ ^[0-9]{1,10}$ || ! "$now" =~ ^[0-9]{1,10}$ || ! "$window" =~ ^[1-9][0-9]{0,5}$ ]]; then
		printf '%s\n' "$cap"
		return 0
	fi
	local left=$((reset - now))
	[[ "$left" -ge 0 ]] || left=0
	[[ "$left" -le "$window" ]] || left="$window"
	# Round down: a scheduling hint must not strand the final available point.
	printf '%s\n' "$((cap * left / window))"
	return 0
}
