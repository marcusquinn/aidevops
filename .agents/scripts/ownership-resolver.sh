#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# =============================================================================
# ownership-resolver.sh — Single ownership authority & resolver (GH#41326 / t19514)
#
# Resolves who owns a unit of work (keyed by <owner/repo>#<issue>, with PR and
# worktree as linked projections) from the extended forge claim marker
# (`aidevops-interactive-claim/v1`) and local claim stamps/registry rows.
#
# Decisions implemented (GH#41326 maintainer direction):
#   1. Identity: one record per issue; PR and worktree are linked projections.
#   2. Location: extends `aidevops-interactive-claim/v1` comments + assignee;
#      local stamps/registry rows act as same-host caches.
#   3. Cross-host liveness: bounded lease (`session_id`, `host`, `acquired_at`,
#      `lease_until`), keyed on session/host identity — NEVER on GitHub login.
#   4. Transitions: acquire | adopt | handover | release | expire.
#   5. Refusals: fixed reason-token catalog + clearing condition per token.
#   6. Fallback: resolver errors emit `resolver_unavailable` so callers fall
#      back to existing guards without introducing a silent hold.
#   7. Backfill: read-both — tolerates legacy stamps, comments, and labels.
#
# Usage (library or CLI):
#   source .agents/scripts/ownership-resolver.sh
#   ownership-resolver.sh conflict-reason <match_failed> <proof_rejected> <session_rejected> <ancestry_failure>
#   ownership-resolver.sh parse-comments [--now-epoch SEC] [--local-host HOST] [--caller-session SID] < comments.json
#   ownership-resolver.sh resolve-pr --labels CSV [--comments-file PATH] [--now-epoch SEC] [--caller-session SID]
# =============================================================================

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	set -euo pipefail
fi

[[ -n "${_OWNERSHIP_RESOLVER_LOADED:-}" ]] && return 0
_OWNERSHIP_RESOLVER_LOADED=1

_OWNERSHIP_RESOLVER_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_OWNERSHIP_RESOLVER_DIR" == "${BASH_SOURCE[0]}" ]] && _OWNERSHIP_RESOLVER_DIR="."
_OWNERSHIP_RESOLVER_PARSER="${_OWNERSHIP_RESOLVER_DIR}/ownership-resolver-parse.py"

# Default lease duration (4 hours) for cross-host ownership claims/adoptions.
OWNERSHIP_DEFAULT_LEASE_SECONDS="${AIDEVOPS_OWNERSHIP_LEASE_SECONDS:-14400}"

# Fixed status and reason constants (avoids repeated string literals).
OWNERSHIP_STATUS_OWNED="owned"
OWNERSHIP_STATUS_FREE="free"
OWNERSHIP_STATUS_EXPIRED="expired"
OWNERSHIP_STATUS_UNAVAILABLE="unavailable"
OWNERSHIP_REASON_UNAVAILABLE="resolver_unavailable"
OWNERSHIP_REASON_LIVE_INTERACTIVE="live_interactive_owner"
OWNERSHIP_REASON_LIVE_REMOTE="live_remote_owner"
OWNERSHIP_REASON_LEASE_EXPIRED="lease_expired"

# Derive the current session identity (keyed on session/host, NEVER GitHub login).
ownership_current_session_id() {
	local host_name="${1:-}"
	local owner_pid="${2:-$$}"
	if [[ -n "${AIDEVOPS_SESSION_ID:-}" ]]; then
		printf '%s\n' "$AIDEVOPS_SESSION_ID"
		return 0
	fi
	if [[ -n "${OPENCODE_SESSION_ID:-}" ]]; then
		printf '%s\n' "$OPENCODE_SESSION_ID"
		return 0
	fi
	if [[ -n "${WORKER_SESSION_KEY:-}" ]]; then
		printf '%s\n' "$WORKER_SESSION_KEY"
		return 0
	fi
	[[ -n "$host_name" ]] || host_name=$(hostname 2>/dev/null || printf 'unknown')
	printf 'session-%s-%s\n' "$host_name" "$owner_pid"
	return 0
}

# Parse ISO-8601 UTC timestamp (YYYY-MM-DDTHH:MM:SSZ) to epoch seconds.
ownership_iso_to_epoch() {
	local iso="$1"
	[[ "$iso" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 1
	local epoch=""
	epoch=$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$iso" '+%s' 2>/dev/null) ||
		epoch=$(date -u -d "$iso" '+%s' 2>/dev/null) ||
		epoch=$(python3 -c 'import calendar,sys,time; print(calendar.timegm(time.strptime(sys.argv[1], "%Y-%m-%dT%H:%M:%SZ")))' "$iso" 2>/dev/null) ||
		return 1
	[[ "$epoch" =~ ^[0-9]+$ ]] || return 1
	printf '%s\n' "$epoch"
	return 0
}

# Format epoch seconds as ISO-8601 UTC timestamp.
ownership_epoch_to_iso() {
	local epoch="$1"
	[[ "$epoch" =~ ^[0-9]+$ ]] || return 1
	local iso=""
	iso=$(date -u -r "$epoch" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null) ||
		iso=$(date -u -d "@${epoch}" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null) ||
		iso=$(python3 -c 'import datetime,sys; print(datetime.datetime.fromtimestamp(int(sys.argv[1]), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$epoch" 2>/dev/null) ||
		return 1
	printf '%s\n' "$iso"
	return 0
}

# Compute lease_until ISO timestamp from acquired_at epoch (or now) + lease TTL.
ownership_compute_lease_until() {
	local now_epoch="${1:-}"
	local ttl="${2:-$OWNERSHIP_DEFAULT_LEASE_SECONDS}"
	[[ "$now_epoch" =~ ^[0-9]+$ ]] || now_epoch=$(date -u '+%s')
	[[ "$ttl" =~ ^[0-9]+$ && "$ttl" -gt 0 ]] || ttl=14400
	ownership_epoch_to_iso "$((now_epoch + ttl))"
	return $?
}

# Build the parenthesized lease suffix embedded in `aidevops-interactive-claim/v1`
# comments (compatible with approval-snapshot-v2.sh without changing trust boundaries).
ownership_format_claim_host_lease() {
	local host_name="$1"
	local session_id="$2"
	local acquired_at="$3"
	local lease_until="$4"
	local transition="${5:-acquire}"
	printf '%s (transition=%s session=%s acquired_at=%s lease_until=%s)' \
		"$host_name" "$transition" "$session_id" "$acquired_at" "$lease_until"
	return 0
}

# Build a structured transition body for adopt | handover | release | expire.
ownership_format_transition_comment() {
	local transition="$1"
	local owner_kind="$2"
	local session_id="$3"
	local host_name="$4"
	local acquired_at="$5"
	local lease_until="${6:-none}"
	local pr_number="${7:-none}"
	case "$transition" in
	acquire | adopt | handover | release | expire) ;;
	*)
		printf '[ownership-resolver] ERROR: invalid transition: %s\n' "$transition" >&2
		return 1
		;;
	esac
	printf '<!-- ops:start -->\nOWNERSHIP_TRANSITION transition=%s owner_kind=%s session=%s host=%s acquired_at=%s lease_until=%s pr=%s\n<!-- ops:end -->\n' \
		"$transition" "$owner_kind" "$session_id" "$host_name" "$acquired_at" "$lease_until" "$pr_number"
	return 0
}

# Map pre-edit-check failure signals to a canonical WORKTREE_OWNERSHIP_CONFLICT_REASON
# token and actionable clearing condition (GH#41326 Decision 5).
# Output: "<reason_token>|<clearing_condition>"
ownership_conflict_reason_and_clearing() {
	local match_failed="${1:-}"
	local proof_rejected="${2:-}"
	local session_rejected="${3:-}"
	local ancestry_failure="${4:-}"

	local token="active_owner_conflict"
	local clearing="create a dedicated linked worktree for this session/task or wait for the active owner to release it"

	if [[ "$match_failed" == "origin" ]]; then
		token="caller_origin_mismatch"
		clearing="run from the owning worker session or create a dedicated linked worktree"
	elif [[ "$match_failed" == "headless" ]]; then
		token="caller_not_headless"
		clearing="use a separate linked worktree for interactive edits"
	elif [[ "$match_failed" == "pid" || "$session_rejected" == "owner_pid_mismatch" ]]; then
		token="owner_pid_mismatch"
		clearing="create a dedicated linked worktree or wait for the owning PID to exit"
	elif [[ "$match_failed" == "session" || "$session_rejected" == "session_key_mismatch" ]]; then
		token="owner_session_mismatch"
		clearing="create a dedicated linked worktree for this session"
	elif [[ "$match_failed" == "task" || "$session_rejected" == "task_mismatch" ]]; then
		token="owner_task_mismatch"
		clearing="create a dedicated linked worktree for this issue/task"
	elif [[ "$match_failed" == "path" || "$proof_rejected" == "claimed_path_mismatch" || "$session_rejected" == "path_mismatch" ]]; then
		token="owner_path_mismatch"
		clearing="run inside the owned worktree path or create a dedicated linked worktree"
	elif [[ "$match_failed" == "liveness" || "$ancestry_failure" == "liveness" || "$session_rejected" == "owner_pid_not_live" ]]; then
		token="owner_process_dead"
		clearing="prune stale worktree registry rows via worktree-helper.sh prune and retry"
	elif [[ "$match_failed" == "ancestry" || "$match_failed" == "ancestry_ppid_unreadable" || "$ancestry_failure" == "ancestry" || "$ancestry_failure" == "ancestry_ppid_unreadable" ]]; then
		token="owner_ancestry_unverified"
		clearing="pass dispatcher session identity (WORKER_SESSION_KEY/WORKER_ISSUE_NUMBER/WORKER_WORKTREE_PATH) or create a dedicated linked worktree"
	elif [[ "$session_rejected" == "owner_row_not_dispatched_worker" || "$proof_rejected" == "owner_row_not_worker" ]]; then
		token="interactive_owner_active"
		clearing="create a dedicated linked worktree; interactive owner must release or exit first"
	elif [[ -n "$proof_rejected" ]]; then
		token="owner_proof_${proof_rejected}"
		clearing="align worktree ownership proof or create a dedicated linked worktree"
	fi

	printf '%s|%s\n' "$token" "$clearing"
	return 0
}

# Extract a normalized claim-block reason token from dispatch-claim-helper output.
ownership_extract_claim_block_reason() {
	local claim_output="${1:-}"
	local reason=""
	reason=$(printf '%s\n' "$claim_output" | sed -n 's/.*CLAIM_BLOCKED:[[:space:]]*\([a-zA-Z0-9_-]*\).*/\1/p' | awk 'NR==1 {print}')
	if [[ -n "$reason" ]]; then
		printf '%s\n' "$reason"
		return 0
	fi
	printf '%s\n' "$OWNERSHIP_REASON_UNAVAILABLE"
	return 1
}

# Resolve ownership state from a chronological JSON array of issue/PR comments
# (stdin: JSON array of `{body, created_at}` objects).
# Prints tab-separated fields:
#   status \t reason \t transition \t owner_session \t owner_host \t lease_until \t clearing_condition
# Status values: owned | free | expired | unavailable
# Keyed strictly on session_id + host (NEVER GitHub login).
ownership_resolve_from_comments() {
	local now_epoch="${1:-}"
	local local_host="${2:-}"
	local caller_session="${3:-}"
	[[ "$now_epoch" =~ ^[0-9]+$ ]] || now_epoch=$(date -u '+%s')
	[[ -n "$local_host" ]] || local_host=$(hostname 2>/dev/null || printf 'unknown')

	if ! command -v python3 >/dev/null 2>&1 || [[ ! -r "$_OWNERSHIP_RESOLVER_PARSER" ]]; then
		printf '%s\t%s\t\t\t\t\t%s\n' \
			"$OWNERSHIP_STATUS_UNAVAILABLE" "$OWNERSHIP_REASON_UNAVAILABLE" \
			"ownership parser unavailable; falling back to existing guards"
		return 1
	fi

	python3 "$_OWNERSHIP_RESOLVER_PARSER" "$now_epoch" "$local_host" "$caller_session"
	return $?
}

# Evaluate whether a PR is owned by an interactive session, combining forge labels
# and (when supplied) the latest ownership transition comment (read-both).
# Args: $1=labels_csv, $2=comments_json_file (optional), $3=now_epoch (optional),
#       $4=caller_session (optional)
# Returns 0 when owned by an interactive session (workers must defer), 1 otherwise.
# Sets _OWNERSHIP_PR_REASON and _OWNERSHIP_PR_CLEARING for callers.
ownership_pr_owned_by_session() {
	local labels_csv="${1:-}"
	local comments_file="${2:-}"
	local now_epoch="${3:-}"
	local caller_session="${4:-}"
	local labels=",${labels_csv},"

	_OWNERSHIP_PR_REASON=""
	_OWNERSHIP_PR_CLEARING=""

	# Explicit worker-takeover label records handover to workers unless superseded
	# by a newer interactive adopt/acquire transition in comments.
	if [[ -n "$comments_file" && -r "$comments_file" ]]; then
		local resolved="" res_rc=0
		resolved=$(ownership_resolve_from_comments "$now_epoch" "" "$caller_session" <"$comments_file" 2>/dev/null) || res_rc=$?
		if [[ "$res_rc" -eq 0 && -n "$resolved" ]]; then
			local status="" reason="" transition="" _sess="" _host="" _lease="" clearing=""
			IFS=$'\t' read -r status reason transition _sess _host _lease clearing <<<"$resolved"
			if [[ "$status" == "$OWNERSHIP_STATUS_OWNED" ]]; then
				_OWNERSHIP_PR_REASON="$reason"
				_OWNERSHIP_PR_CLEARING="$clearing"
				return 0
			fi
			if [[ "$status" == "$OWNERSHIP_STATUS_FREE" && ( "$transition" == "handover" || "$transition" == "release" || "$transition" == "expire" ) ]]; then
				_OWNERSHIP_PR_REASON="$reason"
				_OWNERSHIP_PR_CLEARING="$clearing"
				return 1
			fi
		else
			# Decision 6: resolver unavailable -> fall back to existing label guard + named reason.
			_OWNERSHIP_PR_REASON="$OWNERSHIP_REASON_UNAVAILABLE"
			_OWNERSHIP_PR_CLEARING="comments resolver unavailable; fell back to origin:interactive label check"
		fi
	fi

	# Read-both label fallback (preserves exact GH#38291 / GH#41150 semantics).
	if [[ "$labels" == *,origin:interactive,* && "$labels" != *,origin:worker-takeover,* ]]; then
		[[ -n "$_OWNERSHIP_PR_REASON" ]] || _OWNERSHIP_PR_REASON="origin_interactive_label"
		[[ -n "$_OWNERSHIP_PR_CLEARING" ]] || _OWNERSHIP_PR_CLEARING="interactive session releases/hands over (origin:worker-takeover) or lease expires"
		return 0
	fi
	[[ -n "$_OWNERSHIP_PR_REASON" ]] || _OWNERSHIP_PR_REASON="unowned_by_interactive"
	return 1
}

_ownership_resolver_main() {
	local cmd="${1:-}"
	shift || true
	case "$cmd" in
	conflict-reason)
		local mf="${1:-}" pr="${2:-}" sr="${3:-}" af="${4:-}"
		ownership_conflict_reason_and_clearing "$mf" "$pr" "$sr" "$af"
		;;
	parse-comments)
		local now_e="" loc_h="" cal_s=""
		while [[ $# -gt 0 ]]; do
			local opt="$1"
			shift
			case "$opt" in
			--now-epoch) now_e="${1:-}"; shift ;;
			--local-host) loc_h="${1:-}"; shift ;;
			--caller-session) cal_s="${1:-}"; shift ;;
			*) printf '[ownership-resolver] ERROR: unknown option: %s\n' "$opt" >&2; return 2 ;;
			esac
		done
		ownership_resolve_from_comments "$now_e" "$loc_h" "$cal_s"
		return $?
		;;
	resolve-pr)
		local lbls="" cfile="" now_e="" cal_s=""
		while [[ $# -gt 0 ]]; do
			local opt="$1"
			shift
			case "$opt" in
			--labels) lbls="${1:-}"; shift ;;
			--comments-file) cfile="${1:-}"; shift ;;
			--now-epoch) now_e="${1:-}"; shift ;;
			--caller-session) cal_s="${1:-}"; shift ;;
			*) printf '[ownership-resolver] ERROR: unknown option: %s\n' "$opt" >&2; return 2 ;;
			esac
		done
		if ownership_pr_owned_by_session "$lbls" "$cfile" "$now_e" "$cal_s"; then
			printf 'owned\t%s\t%s\n' "$_OWNERSHIP_PR_REASON" "$_OWNERSHIP_PR_CLEARING"
			return 0
		fi
		printf 'free\t%s\t%s\n' "$_OWNERSHIP_PR_REASON" "$_OWNERSHIP_PR_CLEARING"
		return 1
		;;
	--help | -h | "")
		sed -n '5,27p' "$0" | sed -E 's/^# ?//'
		;;
	*)
		printf '[ownership-resolver] ERROR: unknown command: %s\n' "$cmd" >&2
		return 2
		;;
	esac
	return 0
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	_ownership_resolver_main "$@" || exit $?
fi
