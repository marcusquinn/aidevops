#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# Per-attempt shared issue comment-thread snapshot for dispatch dedup layers
# (GH#43085).
#
# Several read-only dedup layers (zero-attempt backoff, NMR trusted-thread
# exemption, layer 5 dispatch comments, layer 6 cooldown/stale/cost checks)
# each paginated the full issue comment thread. On a 1000+ comment issue every
# layer cost tens to hundreds of seconds, the dedup_check stage consumed the
# whole per-candidate budget and every failed attempt added more claim/lease
# comments, making the next attempt slower.
#
# dispatch_comment_thread_begin opens a scope for one candidate attempt. Inside
# it, dispatch_comment_thread_fetch paginates the thread at most once (100 per
# page) and serves later readers, including child helper processes that inherit
# the exported scope, from the same snapshot. All comment scans share one
# deadline: once it is spent the scope is marked exceeded and every reader fails
# fast instead of starting another pagination, so the caller can fail closed
# with reason=comment_thread_too_large.
#
# Outside a scope, or for a different issue (for example a parent issue), the
# fetch is a plain paginated read, so callers keep their existing behaviour.
# The snapshot is never used by claim consensus or any post-dedup fence: those
# reads must observe comments posted after the snapshot.
#
# Output shape: `gh api --paginate --slurp` (an array of page arrays).

[[ -n "${_DISPATCH_COMMENT_THREAD_LOADED:-}" ]] && return 0
_DISPATCH_COMMENT_THREAD_LOADED=1

DISPATCH_COMMENT_THREAD_EXCEEDED_RC=124
_DCT_DIR_PREFIX="dispatch-comment-thread."
_DCT_SNAPSHOT_NAME="comments.json"
_DCT_EXCEEDED_NAME="exceeded"
_DCT_FETCHES_NAME="fetches"
_DCT_HITS_NAME="hits"

#######################################
# Resolve the shared comment-scan budget in seconds (default 90).
# Outputs: positive integer
# Returns: 0 always
#######################################
_dct_budget_seconds() {
	local budget="${DISPATCH_COMMENT_SCAN_BUDGET_SECONDS:-90}"
	[[ "$budget" =~ ^[0-9]+$ && "$budget" -gt 0 ]] || budget=90
	printf '%s\n' "$budget"
	return 0
}

#######################################
# Return success when the exported scope belongs to this repo/issue.
# Args: $1 = repo slug, $2 = issue number
# Returns: 0 when the scope is active for this issue, 1 otherwise
#######################################
_dct_scope_matches() {
	local repo_slug="$1"
	local issue_number="$2"
	local dir="${AIDEVOPS_DISPATCH_COMMENT_THREAD_DIR:-}"

	[[ -n "$dir" && -d "$dir" && ! -L "$dir" ]] || return 1
	[[ "${dir##*/}" == "${_DCT_DIR_PREFIX}"* ]] || return 1
	[[ "${AIDEVOPS_DISPATCH_COMMENT_THREAD_KEY:-}" == "${repo_slug}#${issue_number}" ]] || return 1
	return 0
}

#######################################
# Public predicate: is a shared snapshot scope active for this repo/issue?
# Lets callers with their own retry/budget wrappers prefer the snapshot.
# Args: $1 = repo slug, $2 = issue number
# Returns: 0 when active, 1 otherwise
#######################################
dispatch_comment_thread_active() {
	local repo_slug="$1"
	local issue_number="$2"
	_dct_scope_matches "$repo_slug" "$issue_number"
	return $?
}

#######################################
# Append one line to a scope counter file (line count is the counter).
# Args: $1 = counter file name
# Returns: 0 always
#######################################
_dct_count() {
	local name="$1"
	printf '1\n' >>"${AIDEVOPS_DISPATCH_COMMENT_THREAD_DIR}/${name}" 2>/dev/null || true
	return 0
}

#######################################
# Read a scope counter.
# Args: $1 = counter file name
# Outputs: integer
# Returns: 0 always
#######################################
_dct_counter_value() {
	local name="$1"
	local file="${AIDEVOPS_DISPATCH_COMMENT_THREAD_DIR:-}/${name}"
	local count=0
	if [[ -f "$file" ]]; then
		count=$(wc -l <"$file" 2>/dev/null | tr -d '[:space:]') || count=0
	fi
	[[ "$count" =~ ^[0-9]+$ ]] || count=0
	printf '%s\n' "$count"
	return 0
}

#######################################
# Run a read with a wall-clock limit. Uses shared timeout_sec when loaded,
# otherwise coreutils timeout/gtimeout, otherwise runs unbounded.
# Args: $1 = seconds, remaining = command
# Returns: command status (124 on timeout)
#######################################
_dct_run_bounded() {
	local secs="$1"
	shift
	local rc=0
	if declare -F timeout_sec >/dev/null 2>&1; then
		timeout_sec "$secs" "$@" || rc=$?
	elif command -v timeout >/dev/null 2>&1; then
		timeout "$secs" "$@" || rc=$?
	elif command -v gtimeout >/dev/null 2>&1; then
		gtimeout "$secs" "$@" || rc=$?
	else
		"$@" || rc=$?
	fi
	return "$rc"
}

#######################################
# Open a per-attempt comment-thread scope and export it to child helpers.
# A failure to create the scope is harmless: readers fall back to direct reads.
# Args: $1 = repo slug, $2 = issue number
# Returns: 0 when the scope is active, 1 otherwise
#######################################
dispatch_comment_thread_begin() {
	local repo_slug="$1"
	local issue_number="$2"
	local base="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	local dir="" now="" budget=""

	dispatch_comment_thread_end
	[[ -n "$repo_slug" && "$issue_number" =~ ^[0-9]+$ ]] || return 1
	mkdir -p "$base" 2>/dev/null || return 1
	# A stage killed mid-attempt cannot run _end; sweep its stale snapshots.
	find "$base" -maxdepth 1 -type d -name "${_DCT_DIR_PREFIX}*" -mmin +60 \
		-exec rm -rf {} + 2>/dev/null || true
	dir=$(umask 077 && mktemp -d "${base}/${_DCT_DIR_PREFIX}XXXXXX" 2>/dev/null) || return 1
	now=$(date -u +%s 2>/dev/null) || now=0
	[[ "$now" =~ ^[0-9]+$ && "$now" -gt 0 ]] || {
		rm -rf "$dir"
		return 1
	}
	budget=$(_dct_budget_seconds)
	export AIDEVOPS_DISPATCH_COMMENT_THREAD_DIR="$dir"
	export AIDEVOPS_DISPATCH_COMMENT_THREAD_KEY="${repo_slug}#${issue_number}"
	export AIDEVOPS_DISPATCH_COMMENT_THREAD_DEADLINE="$((now + budget))"
	return 0
}

#######################################
# Return success when the active scope spent its shared comment-scan budget.
# Returns: 0 when exceeded, 1 otherwise
#######################################
dispatch_comment_thread_exceeded() {
	local dir="${AIDEVOPS_DISPATCH_COMMENT_THREAD_DIR:-}"
	[[ -n "$dir" && -f "${dir}/${_DCT_EXCEEDED_NAME}" ]] || return 1
	return 0
}

#######################################
# Print one scope summary line: fetches, snapshot hits and exceeded flag.
# Outputs: "fetches=N hits=N exceeded=0|1"
# Returns: 0 always
#######################################
dispatch_comment_thread_summary() {
	local exceeded=0
	dispatch_comment_thread_exceeded && exceeded=1
	printf 'fetches=%s hits=%s exceeded=%s\n' \
		"$(_dct_counter_value "$_DCT_FETCHES_NAME")" \
		"$(_dct_counter_value "$_DCT_HITS_NAME")" "$exceeded"
	return 0
}

#######################################
# Close the active scope, removing its snapshot.
# Returns: 0 always
#######################################
dispatch_comment_thread_end() {
	local dir="${AIDEVOPS_DISPATCH_COMMENT_THREAD_DIR:-}"
	if [[ -n "$dir" && -d "$dir" && ! -L "$dir" && "${dir##*/}" == "${_DCT_DIR_PREFIX}"* ]]; then
		rm -rf "$dir"
	fi
	unset AIDEVOPS_DISPATCH_COMMENT_THREAD_DIR AIDEVOPS_DISPATCH_COMMENT_THREAD_KEY \
		AIDEVOPS_DISPATCH_COMMENT_THREAD_DEADLINE
	return 0
}

#######################################
# Mark the scope exceeded with the observed reason.
# Args: $1 = reason token
# Returns: 0 always
#######################################
_dct_mark_exceeded() {
	local reason="$1"
	printf '%s\n' "$reason" >"${AIDEVOPS_DISPATCH_COMMENT_THREAD_DIR}/${_DCT_EXCEEDED_NAME}" 2>/dev/null || true
	return 0
}

#######################################
# Fetch the issue comment thread, at most once per active scope.
# Args: $1 = repo slug, $2 = issue number
# Outputs: slurped comment pages JSON
# Returns: 0 on success; 124 when the shared budget is spent; gh status or 1
#          on another read/parse failure (partial output is never emitted)
#######################################
dispatch_comment_thread_fetch() {
	local repo_slug="$1"
	local issue_number="$2"
	# Path first, query as a GET field: keeps the comments path as the bare
	# argument callers and stubs historically matched (gh api PATH ... --slurp).
	local endpoint="repos/${repo_slug}/issues/${issue_number}/comments"

	if ! _dct_scope_matches "$repo_slug" "$issue_number"; then
		gh api "$endpoint" --method GET -f per_page=100 --paginate --slurp
		return $?
	fi

	local dir="$AIDEVOPS_DISPATCH_COMMENT_THREAD_DIR"
	local snapshot="${dir}/${_DCT_SNAPSHOT_NAME}"
	if [[ -s "$snapshot" && ! -L "$snapshot" ]]; then
		_dct_count "$_DCT_HITS_NAME"
		cat "$snapshot"
		return $?
	fi
	dispatch_comment_thread_exceeded && return "$DISPATCH_COMMENT_THREAD_EXCEEDED_RC"

	local now="" deadline="${AIDEVOPS_DISPATCH_COMMENT_THREAD_DEADLINE:-0}" remaining=0
	now=$(date -u +%s 2>/dev/null) || now=0
	[[ "$deadline" =~ ^[0-9]+$ && "$now" =~ ^[0-9]+$ ]] || deadline=0
	remaining=$((deadline - now))
	if [[ "$remaining" -le 0 ]]; then
		_dct_mark_exceeded deadline_spent
		return "$DISPATCH_COMMENT_THREAD_EXCEEDED_RC"
	fi

	local tmp="" rc=0 t0=""
	tmp=$(mktemp "${dir}/fetch.XXXXXX" 2>/dev/null) || {
		gh api "$endpoint" --method GET -f per_page=100 --paginate --slurp
		return $?
	}
	declare -F _ds_now_ns >/dev/null 2>&1 && t0=$(_ds_now_ns)
	_dct_count "$_DCT_FETCHES_NAME"
	_dct_run_bounded "$remaining" gh api "$endpoint" --method GET -f per_page=100 --paginate --slurp >"$tmp" || rc=$?
	if [[ -n "$t0" ]] && declare -F _ds_record >/dev/null 2>&1; then
		_ds_record "$issue_number" "$repo_slug" "dedup.comment_thread_fetch" "$t0" ""
	fi
	case "$rc" in
	0) ;;
	124 | 137 | 143)
		rm -f "$tmp"
		_dct_mark_exceeded fetch_timeout
		return "$DISPATCH_COMMENT_THREAD_EXCEEDED_RC"
		;;
	*)
		rm -f "$tmp"
		return "$rc"
		;;
	esac
	if ! jq -e 'type == "array"' <"$tmp" >/dev/null 2>&1; then
		rm -f "$tmp"
		return 1
	fi
	mv -f "$tmp" "$snapshot" || {
		rm -f "$tmp"
		return 1
	}
	cat "$snapshot"
	return $?
}

#######################################
# Read the live comment thread, bypassing the snapshot. For freshness rechecks
# immediately before a mutation (for example a stale-assignment takeover). On
# success inside a matching scope the snapshot is replaced, so later readers in
# the same attempt see at least this revision.
# Args: $1 = repo slug, $2 = issue number
# Outputs: slurped comment pages JSON
# Returns: gh status (partial output is never emitted)
#######################################
dispatch_comment_thread_fetch_fresh() {
	local repo_slug="$1"
	local issue_number="$2"
	# Path first, query as a GET field: keeps the comments path as the bare
	# argument callers and stubs historically matched (gh api PATH ... --slurp).
	local endpoint="repos/${repo_slug}/issues/${issue_number}/comments"
	local pages="" rc=0

	pages=$(gh api "$endpoint" --method GET -f per_page=100 --paginate --slurp) || rc=$?
	[[ "$rc" -eq 0 ]] || return "$rc"
	if _dct_scope_matches "$repo_slug" "$issue_number"; then
		local dir="$AIDEVOPS_DISPATCH_COMMENT_THREAD_DIR" tmp=""
		_dct_count "$_DCT_FETCHES_NAME"
		if tmp=$(mktemp "${dir}/fetch.XXXXXX" 2>/dev/null); then
			if printf '%s' "$pages" >"$tmp" && jq -e 'type == "array"' <"$tmp" >/dev/null 2>&1; then
				mv -f "$tmp" "${dir}/${_DCT_SNAPSHOT_NAME}" || rm -f "$tmp"
			else
				rm -f "$tmp"
			fi
		fi
	fi
	printf '%s' "$pages"
	return 0
}

#######################################
# Record one comment_thread_too_large block for an issue and count recent ones.
# State lives under the workspace so recurrence survives pulse cycles.
# Args: $1 = repo slug, $2 = issue number
# Outputs: occurrences within DISPATCH_COMMENT_THREAD_RECURRENCE_WINDOW_SECONDS
#          (default 86400), including this one
# Returns: 0 always
#######################################
dispatch_comment_thread_record_too_large() {
	local repo_slug="$1"
	local issue_number="$2"
	local state_dir="${AIDEVOPS_DISPATCH_COMMENT_THREAD_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/state/dispatch-comment-thread}"
	local window="${DISPATCH_COMMENT_THREAD_RECURRENCE_WINDOW_SECONDS:-86400}"
	local now="" file="" tmp="" line="" count=0

	[[ "$window" =~ ^[0-9]+$ ]] || window=86400
	now=$(date -u +%s 2>/dev/null) || now=0
	if [[ ! "$now" =~ ^[0-9]+$ || "$now" -eq 0 || ! "$issue_number" =~ ^[0-9]+$ ]] ||
		[[ ! "$repo_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] ||
		! mkdir -p "$state_dir" 2>/dev/null; then
		printf '1\n'
		return 0
	fi
	file="${state_dir}/${repo_slug//\//--}--${issue_number}"
	tmp=$(mktemp "${file}.XXXXXX" 2>/dev/null) || {
		printf '1\n'
		return 0
	}
	if [[ -f "$file" && ! -L "$file" ]]; then
		while IFS= read -r line; do
			[[ "$line" =~ ^[0-9]+$ && "$line" -le "$now" && $((now - line)) -lt "$window" ]] || continue
			printf '%s\n' "$line" >>"$tmp"
			count=$((count + 1))
		done <"$file"
	fi
	printf '%s\n' "$now" >>"$tmp"
	count=$((count + 1))
	mv -f "$tmp" "$file" 2>/dev/null || rm -f "$tmp"
	printf '%s\n' "$count"
	return 0
}

#######################################
# Clear the recurrence record after a scan that stayed within budget.
# Args: $1 = repo slug, $2 = issue number
# Returns: 0 always
#######################################
dispatch_comment_thread_clear_too_large() {
	local repo_slug="$1"
	local issue_number="$2"
	local state_dir="${AIDEVOPS_DISPATCH_COMMENT_THREAD_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/state/dispatch-comment-thread}"
	[[ "$repo_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ && "$issue_number" =~ ^[0-9]+$ ]] || return 0
	local file="${state_dir}/${repo_slug//\//--}--${issue_number}"
	if [[ -f "$file" && ! -L "$file" ]]; then
		rm -f "$file"
	fi
	return 0
}
