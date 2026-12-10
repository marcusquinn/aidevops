#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Sourced by headless-runtime-helper.sh retry-verification. Pulse's normalize
# pass calls it each cycle. Never launch workers, reopen issues, or infer success
# from process exit: only the original terminal predicate may verify a marker.

_HRV_SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_HRV_SCRIPT_DIR" == "${BASH_SOURCE[0]}" ]] && _HRV_SCRIPT_DIR="."
if [[ -f "${_HRV_SCRIPT_DIR}/external-outcome-classifier.sh" ]]; then
	# shellcheck source=external-outcome-classifier.sh
	source "${_HRV_SCRIPT_DIR}/external-outcome-classifier.sh"
fi
unset _HRV_SCRIPT_DIR

# Prune markers strictly past the stated retention window (t19517). Freshly
# verified or active markers are never deleted so replay stays idempotent.
# Args: $1 = marker path, $2 = now epoch
# Returns: 0 if pruned, 1 if retained
_hrv_prune_stale_marker() {
	local path="$1" now="$2"
	local retention="${AIDEVOPS_VERIFICATION_DEFERRED_RETENTION_SECONDS:-86400}"
	local verified="" recorded_at="" expires_at="" cutoff=0
	[[ "$retention" =~ ^[1-9][0-9]*$ ]] || retention=86400
	verified=$(jq -r '.verified // false' "$path" 2>/dev/null) || return 1
	recorded_at=$(jq -r '.clearing_condition.recorded_at // 0' "$path" 2>/dev/null) || recorded_at=0
	expires_at=$(jq -r '.clearing_condition.expires_at // 0' "$path" 2>/dev/null) || expires_at=0
	[[ "$recorded_at" =~ ^[0-9]+$ ]] || recorded_at=0
	[[ "$expires_at" =~ ^[0-9]+$ ]] || expires_at=0
	if [[ "$verified" == "true" ]]; then
		cutoff=$((expires_at > 0 ? expires_at : (recorded_at > 0 ? recorded_at + retention : 0)))
		if ((cutoff > 0 && now >= cutoff + retention)); then
			rm -f "$path" 2>/dev/null || true
			return 0
		fi
		return 1
	fi
	if ((expires_at > 0 && now >= expires_at + retention)); then
		rm -f "$path" 2>/dev/null || true
		return 0
	fi
	return 1
}

# Check whether an unverified deferred marker's clearing condition allows a
# retry pass. Legacy markers without clearing_condition default to re-evaluate.
# Args: $1 = marker path, $2 = now epoch
_hrv_clearing_allows_retry() {
	local path="$1" now="$2" cond_json="" reason=""
	if ! declare -F eoc_should_rearm >/dev/null 2>&1; then
		return 0
	fi
	cond_json=$(jq -c '.clearing_condition // empty' "$path" 2>/dev/null) || cond_json=""
	if [[ -z "$cond_json" ]]; then
		return 0
	fi
	# When core cooldown is inactive (checked in _hrv_drain), pass "reset" for
	# rate_limit_reset triggers so markers drain immediately after reset.
	reason=$(eoc_should_rearm "verification_deferred" "$cond_json" "reset" "$now" 2>/dev/null) || return 1
	[[ -n "$reason" ]] || return 1
	return 0
}

_hrv_retry_one() {
	local path="$1" row="" session="" worktree="" branch="" head="" tmp=""
	[[ -f "$path" && ! -L "$path" ]] || return 1
	row=$(jq -ce 'def text: type == "string"; select(.verified != true)
		| select(.session | text and test("^(issue-[1-9][0-9]*|manual-cli-[1-9][0-9]*-[0-9]+)$"))
		| select(.repo | text and test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"))
		| select(.worktree | text and startswith("/"))
		| select(.branch | text and length > 0)
		| select(.head | text and test("^[0-9a-f]{40}$"))' "$path") || return 1
	session=$(jq -r '.session' <<<"$row")
	worktree=$(jq -r '.worktree' <<<"$row")
	branch=$(jq -r '.branch' <<<"$row")
	head=$(jq -r '.head' <<<"$row")
	# Bind replay to the recorded context, never a later occupant of this path.
	[[ -d "$worktree" ]] || return 1
	[[ "$(git -C "$worktree" branch --show-current)" == "$branch" ]] || return 1
	[[ "$(git -C "$worktree" rev-parse HEAD)" == "$head" ]] || return 1
	local DISPATCH_REPO_SLUG WORKER_ISSUE_NUMBER AIDEVOPS_ATTEMPT_ID AIDEVOPS_ATTEMPT_STARTED_AT discovered_session
	DISPATCH_REPO_SLUG=$(jq -r '.repo' <<<"$row")
	WORKER_ISSUE_NUMBER=$(jq -r '.issue_number // ""' <<<"$row")
	WORKER_ISSUE_NUMBER=$(_hrw_issue_number_for_session "$session") || return 1
	AIDEVOPS_ATTEMPT_ID=$(jq -r '.attempt_id // ""' <<<"$row")
	AIDEVOPS_ATTEMPT_STARTED_AT=$(jq -r '.attempt_started_at // ""' <<<"$row")
	discovered_session=$(jq -r '.runtime_session // ""' <<<"$row")
	# No inherited in-process cache or other worker's runtime owner can prove it.
	local _HRW_PR_LESS_VERIFIED_CONTEXT="" _HRW_OWN_MERGED_VERIFIED_CONTEXT=""
	local _HRW_OWN_MERGED_RUNTIME_SESSION="" _HRW_VERIFICATION_DEFERRED=""
	_hrw_terminal_objective_complete "$session" "$worktree" || return 1
	# All failures (including renewed deferral) leave the original marker intact.
	# Successful proof is durable and idempotent, not a second completion metric.
	[[ "$(jq -c . "$path")" == "$row" && ! -L "$path" ]] || return 1
	[[ "$(git -C "$worktree" branch --show-current)" == "$branch" ]] || return 1
	[[ "$(git -C "$worktree" rev-parse HEAD)" == "$head" ]] || return 1
	tmp=$(mktemp "${path}.XXXXXX") || return 1
	if jq --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
		'. + {verified:true, verified_at:$at}' "$path" >"$tmp" && mv -f "$tmp" "$path"; then
		return 0
	fi
	rm -f "$tmp"
	return 1
}

_hrv_drain() {
	local dir="${AIDEVOPS_VERIFICATION_DEFERRED_DIR:-${HOME}/.aidevops/.agent-workspace/verification-deferred}"
	local path="" checked=0 verified=0 limit=10 cursor="" round="" now=""
	[[ -d "$dir" ]] || return 0
	# The shared gh wrapper also enforces admission if a budget resets mid-pass.
	if declare -F _gh_primary_cooldown_active >/dev/null 2>&1 && _gh_primary_cooldown_active core; then
		return 0
	fi
	now=$(date +%s)
	[[ ! -f "$dir/.cursor" ]] || IFS= read -r cursor <"$dir/.cursor" || true
	# Round-robin bookkeeping is separate from proof markers. Unverifiable old
	# rows must not starve newer attempts, even if a pass reaches its time limit.
	for round in after before; do
		for path in "$dir"/*.json; do
			if [[ "$round" == after ]]; then
				[[ "$path" > "$cursor" ]] || continue
			else
				[[ ! "$path" > "$cursor" ]] || continue
			fi
			[[ -f "$path" && ! -L "$path" ]] || continue
			if _hrv_prune_stale_marker "$path" "$now"; then
				continue
			fi
			jq -e '.verified != true' "$path" >/dev/null 2>&1 || continue
			_hrv_clearing_allows_retry "$path" "$now" || continue
			printf '%s\n' "$path" >"$dir/.cursor" || return 1
			checked=$((checked + 1))
			if _hrv_retry_one "$path"; then
				verified=$((verified + 1))
			fi
			[[ "$checked" -lt "$limit" ]] || break 2
		done
	done
	printf 'Deferred completion verification: checked=%s verified=%s\n' "$checked" "$verified"
	return 0
}
