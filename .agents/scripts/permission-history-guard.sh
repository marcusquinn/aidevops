#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# permission-history-guard.sh — shared, fail-closed worker-permission hold guard
# (GH#40722; policy GH#30704, GH#33330).
#
# A worker permission request (`needs-maintainer-permissions` plus an
# `<!-- aidevops-permission-request -->` comment) is released only by a signed
# grant or a signed withdrawal. Removing the label by hand or posting an
# unsigned comment never releases it. Every worker-launch path must apply the
# same decision, identically on every runner, so the decision lives here and
# each launcher calls it instead of re-implementing it:
#
#   - _permission_history_requires_grant <issue> <slug>
#       History check used by dispatch_with_dedup (which already inspected the
#       live labels). Exit 0 = block, 1 = dispatchable.
#   - _permission_hold_blocks_issue <issue> <slug> <caller>
#       Full check for launchers that have no label data: reads the live
#       labels, runs the history check, and logs DISPATCH_BLOCK_REASON.
#       Exit 0 = block the launch, 1 = launch may proceed.
#   - _permission_hold_restore_label <issue> <slug> <caller>
#       Re-applies the hold label when history proves an unsigned request
#       but the label is missing (GH#40890). Never releases anything.
#
# Both set _DISPATCH_PERMISSION_VERIFY_RESULT. Anything unexpected (API error,
# malformed or non-array events, non-numeric counts, missing helper, malformed
# target) blocks; only a positively proven absence of history, NO_REQUEST,
# VERIFIED or WITHDRAWN releases.
#
# Sourced by pulse-dispatch-commit-gates.sh, pulse-triage.sh,
# pulse-merge-feedback-ci-repair.sh and pr-checkpoint-continuation-helper.sh.

[[ -n "${_PERMISSION_HISTORY_GUARD_LOADED:-}" ]] && return 0
_PERMISSION_HISTORY_GUARD_LOADED=1

_PHG_HOLD_LABEL="needs-maintainer-permissions"
_PHG_UNSIGNED_PATTERN='^[0-9]+$'
_PHG_ISSUE_PATTERN='^[1-9][0-9]*$'
_PHG_RESULT_API_ERROR="API_ERROR"
_PHG_RESULT_MALFORMED_TARGET="MALFORMED_TARGET"
_PHG_REASON_UNVERIFIED="permission_grant_unverified"

#######################################
# Resolve the physical directory of a script path, following symlinks. A
# runtime bundle may symlink this file while its siblings live elsewhere, so
# the logical dirname alone is not a reliable location for approval-helper.sh.
# Args: $1 - script path
# Output: absolute physical directory (nothing when unresolvable)
#######################################
_phg_physical_dir() {
	local source_path="$1"
	local link_target="" source_dir="" hops=0
	while [[ -L "$source_path" && "$hops" -lt 20 ]]; do
		link_target=$(readlink "$source_path") || break
		if [[ "$link_target" == /* ]]; then
			source_path="$link_target"
		elif [[ "$source_path" == */* ]]; then
			source_path="${source_path%/*}/${link_target}"
		else
			source_path="$link_target"
		fi
		hops=$((hops + 1))
	done
	source_dir="${source_path%/*}"
	[[ "$source_dir" != "$source_path" ]] || source_dir="."
	(cd "$source_dir" 2>/dev/null && pwd -P) || return 1
	return 0
}

# Captured at source time: BASH_SOURCE[0] is only reliable at top level.
_PHG_LOGICAL_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_PHG_LOGICAL_DIR" != "${BASH_SOURCE[0]}" ]] || _PHG_LOGICAL_DIR="."
_PHG_PHYSICAL_DIR=$(_phg_physical_dir "${BASH_SOURCE[0]}" 2>/dev/null) || _PHG_PHYSICAL_DIR=""

# Locate a sibling helper next to this module (logical dir first, then the
# symlink-resolved physical dir). Prints the path; returns 1 when absent.
# Args: $1 - helper file name
_phg_resolve_sibling() {
	local helper_name="$1"
	local candidate_dir=""
	for candidate_dir in "$_PHG_LOGICAL_DIR" "$_PHG_PHYSICAL_DIR"; do
		[[ -n "$candidate_dir" && -x "${candidate_dir}/${helper_name}" ]] || continue
		printf '%s/%s' "$candidate_dir" "$helper_name"
		return 0
	done
	return 1
}

_phg_resolve_approval_helper() {
	_phg_resolve_sibling "approval-helper.sh"
	return $?
}

# Fetch the issue event pages with a bounded retry. Prints the slurped JSON.
_phg_fetch_events() {
	local issue_number="$1"
	local repo_slug="$2"
	# Resolve symlinked deployments just like the approval helper lookup.
	local read_helper=""
	read_helper=$(_phg_resolve_sibling "dispatch-preflight-read.sh") || return 1
	# shellcheck source=./dispatch-preflight-read.sh
	source "$read_helper"
	local attempts="${AIDEVOPS_PERMISSION_HISTORY_ATTEMPTS:-2}"
	local retry_delay="${AIDEVOPS_PERMISSION_HISTORY_RETRY_DELAY:-1}"
	local attempt=1 events_json=""
	[[ "$attempts" =~ ^[1-9][0-9]*$ ]] || attempts=2
	[[ "$attempts" -le 3 ]] || attempts=3
	[[ "$retry_delay" =~ $_PHG_UNSIGNED_PATTERN ]] || retry_delay=1
	[[ "$retry_delay" -le 5 ]] || retry_delay=1
	while [[ "$attempt" -le "$attempts" ]]; do
		if events_json=$(_dispatch_preflight_read gh api "repos/${repo_slug}/issues/${issue_number}/events?per_page=100" --paginate --slurp 2>/dev/null) &&
			[[ -n "$events_json" ]]; then
			printf '%s' "$events_json"
			return 0
		fi
		if [[ "$attempt" -lt "$attempts" ]]; then
			sleep "$retry_delay"
		fi
		attempt=$((attempt + 1))
	done
	return 1
}

#######################################
# History check: has this issue ever carried the permission hold label, and if
# so is the latest trusted request released by a signed grant or withdrawal?
#
# Args: $1 issue number, $2 repo slug
# Exit: 0 = block (unverified), 1 = dispatchable
# Sets: _DISPATCH_PERMISSION_VERIFY_RESULT
#######################################
_permission_history_requires_grant() {
	local issue_number="$1"
	local repo_slug="$2"
	local events_json="" labeled_count="" verification="" approval_helper=""
	_DISPATCH_PERMISSION_VERIFY_RESULT=""
	_PHG_VERIFY_OUTPUT_PRESENT=0
	if [[ ! "$issue_number" =~ $_PHG_ISSUE_PATTERN || "$repo_slug" != */* ]]; then
		_DISPATCH_PERMISSION_VERIFY_RESULT="$_PHG_RESULT_MALFORMED_TARGET"
		return 0
	fi
	_DISPATCH_PERMISSION_VERIFY_RESULT="$_PHG_RESULT_API_ERROR"
	events_json=$(_phg_fetch_events "$issue_number" "$repo_slug") || return 0
	[[ -n "$events_json" ]] || return 0
	# --paginate --slurp yields a non-empty array of pages (arrays of event
	# objects). Any other shape cannot prove the absence of hold history: block,
	# never infer a zero count.
	jq -e 'type == "array" and length > 0 and all(.[]; type == "array" and all(.[]; type == "object"))' \
		<<<"$events_json" >/dev/null 2>&1 || return 0
	labeled_count=$(jq -r --arg label "$_PHG_HOLD_LABEL" '
		[.[][] | select((.event // "") == "labeled" and ((.label.name // "") | ascii_downcase) == $label)] | length
	' <<<"$events_json" 2>/dev/null) || labeled_count=""
	[[ "$labeled_count" =~ $_PHG_UNSIGNED_PATTERN ]] || return 0
	# Only a proven zero count releases; the verified history is now known.
	_DISPATCH_PERMISSION_VERIFY_RESULT=""
	[[ "$labeled_count" -gt 0 ]] || return 1
	approval_helper=$(_phg_resolve_approval_helper) || {
		_DISPATCH_PERMISSION_VERIFY_RESULT="HELPER_MISSING"
		return 0
	}
	verification=$("$approval_helper" verify-permissions issue "$issue_number" "$repo_slug" 2>/dev/null) || true
	_DISPATCH_PERMISSION_VERIFY_RESULT="${verification:-NO_APPROVAL}"
	# An empty verifier output still blocks as NO_APPROVAL, but it is not proof
	# of an unsigned request; _permission_hold_restore_label keys off this.
	[[ -n "$verification" ]] && _PHG_VERIFY_OUTPUT_PRESENT=1
	[[ "$verification" == "NO_REQUEST" ]] && return 1
	[[ "$verification" == "VERIFIED" ]] && return 1
	# GH#33330: verify-permissions evaluates only the latest request, so a
	# signed withdrawal releases that request alone; a newer request blocks.
	[[ "$verification" == "WITHDRAWN" ]] && return 1
	return 0
}

#######################################
# GH#40890: project an active, unsigned hold back onto the issue. The history
# check above blocks even when the label is gone (hand removal, a failed label
# write, or a later request posted without one), but /decisions, batch
# withdrawal and the blocked-status invariants all discover holds by label, so
# a label-less hold sat on status:available indefinitely. Restoring
# needs-maintainer-permissions + status:blocked only ever tightens the hold;
# only the signed grant/withdrawal flow removes it.
#
# Call immediately after _permission_history_requires_grant returned 0. Writes
# only for verify-permissions results that prove an unsigned request (the same
# set the dispatch negative cache treats as durable), never for API_ERROR,
# HELPER_MISSING or MALFORMED_TARGET, nor for an empty verifier output (which
# blocks as NO_APPROVAL but proves nothing), and only where pulse may write.
#
# Known race, accepted: a signed grant landing between the history check and
# this write leaves the label on a granted issue. That fails closed and stays
# visible in /decisions; re-checking would double the API cost per candidate.
#
# Args: $1 issue number, $2 repo slug, $3 caller tag for the log line
# Exit: 0 = label restored, 1 = not applicable or write failed
#######################################
_permission_hold_restore_label() {
	local issue_number="$1"
	local repo_slug="$2"
	local caller="${3:-dispatch}"
	local result="${_DISPATCH_PERMISSION_VERIFY_RESULT:-}"
	local block_helper=""
	local -a block_cmd=()
	[[ "$issue_number" =~ $_PHG_ISSUE_PATTERN && "$repo_slug" == */* ]] || return 1
	[[ "${_PHG_VERIFY_OUTPUT_PRESENT:-0}" == "1" ]] || return 1
	case "$result" in
	NO_APPROVAL | STALE_APPROVAL | UNTRUSTED_APPROVAL | LEGACY_APPROVAL | MALFORMED_APPROVAL) ;;
	*) return 1 ;;
	esac
	declare -F repo_allows_pulse_write_actions >/dev/null 2>&1 || return 1
	repo_allows_pulse_write_actions "$repo_slug" || return 1
	block_helper=$(_phg_resolve_sibling "worker-permission-helper.sh") || return 1
	block_cmd=("$block_helper" block --issue "$issue_number" --repo "$repo_slug")
	# Bound the label write so a slow GitHub call cannot stall the dispatch loop.
	if declare -F timeout_sec >/dev/null 2>&1; then
		block_cmd=(timeout_sec "${AIDEVOPS_PERMISSION_RESTORE_TIMEOUT:-60}" "${block_cmd[@]}")
	fi
	if "${block_cmd[@]}" >/dev/null 2>&1; then
		echo "[${caller}] permission_hold_label_restored signal=${result} issue=#${issue_number} repo=${repo_slug}" >>"${LOGFILE:-/dev/null}"
		return 0
	fi
	echo "[${caller}] permission_hold_label_restore_failed signal=${result} issue=#${issue_number} repo=${repo_slug}" >>"${LOGFILE:-/dev/null}"
	return 1
}

#######################################
# Full launch check for launchers that hold no label data (consolidation,
# CI-repair and checkpoint-continuation workers). Reads the live labels, then
# applies the history check. An unreadable label set blocks.
#
# Args: $1 issue number, $2 repo slug, $3 caller tag for the log line
# Exit: 0 = block the launch, 1 = launch may proceed
# Sets: _DISPATCH_PERMISSION_VERIFY_RESULT
# Logs: DISPATCH_BLOCK_REASON (same vocabulary as dispatch_with_dedup)
#######################################
_permission_hold_blocks_issue() {
	local issue_number="$1"
	local repo_slug="$2"
	local caller="${3:-launch}"
	local labels_csv="" reason="$_PHG_REASON_UNVERIFIED" signal=""
	_DISPATCH_PERMISSION_VERIFY_RESULT=""
	if [[ ! "$issue_number" =~ $_PHG_ISSUE_PATTERN || "$repo_slug" != */* ]]; then
		_DISPATCH_PERMISSION_VERIFY_RESULT="$_PHG_RESULT_MALFORMED_TARGET"
	elif ! labels_csv=$(gh api "repos/${repo_slug}/issues/${issue_number}" \
		--jq '[.labels[]?.name | ascii_downcase] | join(",")' 2>/dev/null); then
		_DISPATCH_PERMISSION_VERIFY_RESULT="$_PHG_RESULT_API_ERROR"
	elif [[ ",${labels_csv}," == *",${_PHG_HOLD_LABEL},"* ]]; then
		_DISPATCH_PERMISSION_VERIFY_RESULT="LABEL_PRESENT"
		reason="needs_maintainer_permissions"
	elif ! _permission_history_requires_grant "$issue_number" "$repo_slug"; then
		return 1
	fi
	signal="${_DISPATCH_PERMISSION_VERIFY_RESULT:-unknown}"
	[[ "$reason" != "needs_maintainer_permissions" ]] || signal="$_PHG_HOLD_LABEL"
	echo "[${caller}] DISPATCH_BLOCK_REASON reason=${reason} signal=${signal} issue=#${issue_number} repo=${repo_slug}" >>"${LOGFILE:-/dev/null}"
	return 0
}
