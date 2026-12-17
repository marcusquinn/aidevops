#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# dispatch-claim-helper.sh — Cross-machine dispatch claim via GitHub comments (t1686)
#
# Implements optimistic locking for dispatch dedup across multiple runners.
# Before dispatching a worker for an issue, a runner posts a claim comment
# (plain text — visible in rendered view), waits a consensus window,
# then checks if its claim is the oldest. Only the first claimant proceeds;
# others back off.
#
# This closes the race window in the is_assigned check (GH#4947) where two
# runners can both read "unassigned" before either writes their assignment.
#
# Protocol:
#   1. Post claim: DISPATCH_CLAIM nonce=UUID runner=LOGIN ts=ISO max_age_s=SECONDS
#   2. Sleep consensus window (DISPATCH_CLAIM_WINDOW, default 8s)
#   3. Re-read paginated comments, find all DISPATCH_CLAIM within the window
#   4. Oldest active claim wins — others back off and delete their losing
#      claim comments; CLAIM_DEFERRED contention stays in runner logs
#
# Usage:
#   dispatch-claim-helper.sh claim <issue-number> <repo-slug> [runner-login]
#     Attempt to claim an issue for dispatch.
#     Exit 0 = claim won (safe to dispatch)
#     Exit 1 = claim lost (another runner was first — do NOT dispatch)
#     Exit 2 = coordination error (fail closed — do NOT dispatch this cycle)
#
#   dispatch-claim-helper.sh check <issue-number> <repo-slug>
#     Check if any active claim exists on this issue.
#     Exit 0 = active claim exists (do NOT dispatch)
#     Exit 1 = no active claim (safe to proceed to claim step)
#
#   dispatch-claim-helper.sh help
#     Show usage information.

set -euo pipefail

_DCH_STARTUP_SECONDS="$SECONDS"
_DCH_SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_DCH_SCRIPT_DIR" == "${BASH_SOURCE[0]}" ]] && _DCH_SCRIPT_DIR="."
# shellcheck source=pr-checkpoint-target-lib.sh
source "${_DCH_SCRIPT_DIR}/pr-checkpoint-target-lib.sh"
# shellcheck source=dispatch-claim-checkpoint.sh
source "${_DCH_SCRIPT_DIR}/dispatch-claim-checkpoint.sh"
# shellcheck source=dispatch-claim-automatic-checkpoint.sh
source "${_DCH_SCRIPT_DIR}/dispatch-claim-automatic-checkpoint.sh"
# shellcheck source=dispatch-claim-trust.sh
source "${_DCH_SCRIPT_DIR}/dispatch-claim-trust.sh"
# shellcheck source=./dispatch-claim-runtime.sh
# shellcheck disable=SC1091 # Sibling library resolved at runtime
source "${_DCH_SCRIPT_DIR}/dispatch-claim-runtime.sh"
# shellcheck source=./dispatch-claim-filters.sh
# shellcheck disable=SC1091 # Sibling library resolved at runtime
source "${_DCH_SCRIPT_DIR}/dispatch-claim-filters.sh"
unset _DCH_SCRIPT_DIR

# Consensus window — how long to wait after posting a claim before checking
# who won. Must be long enough for GitHub API propagation across runners.
DISPATCH_CLAIM_WINDOW="${DISPATCH_CLAIM_WINDOW:-8}"

# Maximum age (seconds) of a claim comment to consider it active.
# Claims older than this are stale and ignored by the lock check.
# GH#17503: Increased from 120s to 1800s (30 min) — claim comments are never
# deleted (audit trail), so the TTL must cover a full worker lifecycle.
DISPATCH_CLAIM_MAX_AGE="${DISPATCH_CLAIM_MAX_AGE:-1800}"

# Claim-only grace (seconds). If a DISPATCH_CLAIM is older than this but the
# issue still has no assignee and no later "Dispatching worker" comment, treat
# it as a pre-launch orphan instead of blocking retries for the full TTL.
DISPATCH_CLAIM_ORPHAN_GRACE="${DISPATCH_CLAIM_ORPHAN_GRACE:-120}"
DISPATCH_READY_LEASE_TTL="${DISPATCH_READY_LEASE_TTL:-7200}"
AIDEVOPS_DEVICE_ID_FILE="${AIDEVOPS_DEVICE_ID_FILE:-${HOME}/.aidevops/state/device-id}"

# Number of issue comments to request per GitHub REST page when reading claim
# markers. GitHub defaults to the oldest 30 comments, which misses fresh claims
# on long issue threads; always paginate with the maximum page size.
DISPATCH_CLAIM_COMMENT_FETCH_PER_PAGE="${DISPATCH_CLAIM_COMMENT_FETCH_PER_PAGE:-100}"

# GH#15317: Self-reclaim removed. Previously, same-runner stale claims were
# "reclaimed" after this threshold, creating dispatch loops. Now stale self-
# claims are cleaned up and treated as lost. Variable kept for backward compat.
DISPATCH_CLAIM_SELF_RECLAIM_AGE="${DISPATCH_CLAIM_SELF_RECLAIM_AGE:-30}"

# Claim comment marker — used as both the posting format and the search pattern.
# Plain text format: visible in rendered GitHub issue view.
CLAIM_MARKER="DISPATCH_CLAIM"
LEGACY_DEVICE_MARKER="legacy"
JSON_NULL_MARKER="null"
LEASE_PHASE_PRELAUNCH="prelaunch"

_issue_comments_endpoint() {
	local repo_slug="$1"
	local issue_number="$2"
	printf 'repos/%s/issues/%s/comments' "$repo_slug" "$issue_number"
	return 0
}

# t2399/t2401: Runtime override for cross-runner dispatch coordination.
#
# Allows a local runner to ignore DISPATCH_CLAIMs from specific peer runners
# or from runners running framework versions older than a configured floor.
# Both filters are self-correcting: once the peer recovers or upgrades, the
# filter auto-sunsets (version filter) or the operator removes the login
# (t2399 login-gated filter).
#
# Config file (optional, user-level): ~/.config/aidevops/dispatch-override.conf
#   DISPATCH_CLAIM_IGNORE_RUNNERS="login1 login2"  # space or comma separated
#   DISPATCH_CLAIM_MIN_VERSION="3.8.78"            # semver floor; older claims ignored
#   DISPATCH_OVERRIDE_ENABLED=true                 # default true when config exists
#
# Version field (t2401): claim bodies include version=X.Y.Z sourced from
# ~/.aidevops/agents/VERSION. Legacy claims (pre-t2401) have no version field
# and are treated as "unknown" — below any configured floor.
#
# Safety: filters are UNIDIRECTIONAL — if only one runner filters the other,
# the filtered runner's claim-race still honours the filterer's claim (normal
# dedup behaviour). If BOTH runners filter each other, double-dispatch is
# possible. Intended for temporary, unilateral use during peer-degraded
# incidents.
DISPATCH_OVERRIDE_CONF="${DISPATCH_OVERRIDE_CONF:-${HOME}/.config/aidevops/dispatch-override.conf}"
DISPATCH_CLAIM_IGNORE_RUNNERS="${DISPATCH_CLAIM_IGNORE_RUNNERS:-}"
DISPATCH_CLAIM_MIN_VERSION="${DISPATCH_CLAIM_MIN_VERSION:-}"
DISPATCH_OVERRIDE_ENABLED="${DISPATCH_OVERRIDE_ENABLED:-true}"
if [[ -r "$DISPATCH_OVERRIDE_CONF" ]]; then
	# shellcheck disable=SC1090
	source "$DISPATCH_OVERRIDE_CONF" 2>/dev/null || true
fi

# t2401: Framework VERSION file location. Override for tests.
AIDEVOPS_VERSION_FILE="${AIDEVOPS_VERSION_FILE:-${HOME}/.aidevops/agents/VERSION}"

# t2422: Simultaneous-claim tiebreaker window (seconds). When our claim loses
# to a winner whose timestamp is within this many seconds of ours, treat the
# race as a "close tiebreaker" and post a CLAIM_DEFERRED audit comment so the
# deterministic resolution is visible in the issue timeline. Large windows
# waste API writes; small windows (<=5s) catch only genuine races.
DISPATCH_TIEBREAKER_WINDOW="${DISPATCH_TIEBREAKER_WINDOW:-5}"

# GH#24398: direct dispatch-claim-helper.sh callers must not post a
# DISPATCH_CLAIM on top of another runner's active lifecycle assignment. Unit
# tests that exercise the low-level claim protocol can opt out explicitly; the
# dispatch-dedup-helper.sh wrapper always runs the guard before routing here.
DISPATCH_CLAIM_ASSIGNMENT_GUARD="${DISPATCH_CLAIM_ASSIGNMENT_GUARD:-enabled}"

# t2422: Source the structured override resolver so _override_resolve is
# available to _apply_structured_filter below. The resolver is sourceable —
# its main() is gated by BASH_SOURCE. If the resolver is missing (partial
# deploy), _apply_structured_filter short-circuits as a no-op.
DISPATCH_CLAIM_HELPER_DIR="${DISPATCH_CLAIM_HELPER_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
if [[ -r "${DISPATCH_CLAIM_HELPER_DIR}/lib/version.sh" ]]; then
	# shellcheck source=lib/version.sh
	source "${DISPATCH_CLAIM_HELPER_DIR}/lib/version.sh"
fi
if [[ -r "${DISPATCH_CLAIM_HELPER_DIR}/gh-signature-helper-detect.sh" ]]; then
	# shellcheck source=gh-signature-helper-detect.sh
	source "${DISPATCH_CLAIM_HELPER_DIR}/gh-signature-helper-detect.sh"
fi
if [[ -r "${DISPATCH_CLAIM_HELPER_DIR}/shared-repo-state-guard.sh" ]]; then
	# shellcheck source=shared-repo-state-guard.sh
	source "${DISPATCH_CLAIM_HELPER_DIR}/shared-repo-state-guard.sh"
fi
if [[ -r "${DISPATCH_CLAIM_HELPER_DIR}/interactive-claim-fence.sh" ]]; then
	# shellcheck source=interactive-claim-fence.sh
	source "${DISPATCH_CLAIM_HELPER_DIR}/interactive-claim-fence.sh"
fi
if [[ -r "${DISPATCH_CLAIM_HELPER_DIR}/dispatch-override-resolve.sh" ]]; then
	# shellcheck disable=SC1091
	source "${DISPATCH_CLAIM_HELPER_DIR}/dispatch-override-resolve.sh"
fi
: "${AIDEVOPS_UNKNOWN_VERSION:=unknown}"

#######################################
# Return a secure fallback file path for claim POST stderr capture.
# Used only when mktemp is unavailable; never falls back to world-writable /tmp.
# Returns:
#   path on stdout, exit 0; exit 1 when no private writable directory is available
#######################################
_claim_post_error_fallback_path() {
	if [[ -n "${HOME:-}" && -d "$HOME" && -w "$HOME" ]]; then
		local home_dir="${HOME%/}"
		local path="${home_dir}/.aidevops-claim-post-error.$$.$RANDOM"
		if (set -C; umask 077; : >"$path"); then
			if chmod 600 "$path"; then
				printf '%s' "$path"
				return 0
			fi
			rm -f "$path" 2>/dev/null || true
		fi
	fi

	printf '%s\n' "Error: mktemp failed and HOME is unavailable for secure claim POST stderr capture" >&2
	return 1
}

#######################################
# Post a claim comment on a GitHub issue.
# The comment is plain text — visible in rendered view.
#
# Args:
#   $1 = issue number
#   $2 = repo slug (owner/repo)
#   $3 = runner login
#   $4 = nonce
#   $5 = ISO timestamp
#   $6 = optional reason fields (space-separated key=value tokens)
# Returns:
#   exit 0 + comment ID on stdout if posted
#   exit 1 on failure
#######################################
_post_claim() {
	local issue_number="$1"
	local repo_slug="$2"
	local runner="$3"
	local nonce="$4"
	local ts="$5"
	local reason_fields="${6:-}"
	local claim_session="${7:-issue-${issue_number}}"

	if declare -F aidevops_can_manage_repo_issue_state >/dev/null 2>&1; then
		if ! aidevops_can_manage_repo_issue_state "$repo_slug" "$runner"; then
			echo "CLAIM_SKIPPED: repo_state_not_managed issue=#${issue_number} repo=${repo_slug}" >&2
			return 1
		fi
	fi

	# t2401: include framework version so peers can filter claims from older runners.
	local version
	version=$(_resolve_version)
	local opencode_version="$AIDEVOPS_UNKNOWN_VERSION"
	if declare -F _detect_opencode_version >/dev/null 2>&1; then
		opencode_version=$(_detect_opencode_version 2>/dev/null || printf '%s' "")
		opencode_version="${opencode_version:-$AIDEVOPS_UNKNOWN_VERSION}"
	fi

	local device_id="" expires_at="" now_epoch=""
	device_id=$(_resolve_device_id)
	now_epoch=$(_now_epoch)
	expires_at="$((now_epoch + DISPATCH_CLAIM_ORPHAN_GRACE))"
	local machine_readable_part="${CLAIM_MARKER} nonce=${nonce} runner=${runner} ts=${ts} max_age_s=${DISPATCH_CLAIM_MAX_AGE} version=${version} opencode_version=${opencode_version} lease_token=${nonce} device=${device_id} session=${claim_session} phase=prelaunch expires_at=${expires_at}"
	if [[ -n "$reason_fields" ]]; then
		machine_readable_part+=" ${reason_fields}"
	fi

	local body="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
${machine_readable_part}
<!-- ops:end -->"

	local attempts="${DISPATCH_CLAIM_POST_ATTEMPTS:-3}"
	local retry_delay="${DISPATCH_CLAIM_POST_RETRY_DELAY:-2}"
	if ! [[ "$attempts" =~ ^[1-9][0-9]*$ ]]; then
		attempts=3
	fi
	if ! [[ "$retry_delay" =~ ^[0-9]+$ ]]; then
		retry_delay=2
	fi

	local comment_id="" attempt=1 post_err_file="" post_error_summary="" post_started=0 post_context=""
	_dch_stage_context post_context "$issue_number" "$repo_slug"
	post_err_file=$(mktemp 2>/dev/null || _claim_post_error_fallback_path) || return 1
	while [[ "$attempt" -le "$attempts" ]]; do
		post_started=$SECONDS
		if comment_id=$(gh api "$(_issue_comments_endpoint "$repo_slug" "$issue_number")" \
			--method POST \
			--field body="$body" \
			--jq '.id' 2>"$post_err_file"); then
			printf '[dispatch-claim] stage=claim_post elapsed_s=%s rc=0 attempt=%s%s\n' "$((SECONDS - post_started))" "$attempt" "$post_context" >&2
			break
		fi
		printf '[dispatch-claim] stage=claim_post elapsed_s=%s rc=1 attempt=%s%s\n' "$((SECONDS - post_started))" "$attempt" "$post_context" >&2

		post_error_summary=$(tr '\n' ' ' <"$post_err_file" | cut -c1-240 2>/dev/null || printf '%s' "unknown")
		if [[ "$attempt" -lt "$attempts" ]]; then
			echo "Warning: claim comment POST failed on #${issue_number} in ${repo_slug} (attempt ${attempt}/${attempts}): ${post_error_summary:-unknown}; retrying" >&2
			sleep "$retry_delay"
		fi
		attempt=$((attempt + 1))
	done
	rm -f "$post_err_file" 2>/dev/null || true

	if [[ -z "$comment_id" ]]; then
		echo "Error: failed to post claim comment on #${issue_number} in ${repo_slug} after ${attempts} attempt(s): ${post_error_summary:-unknown}" >&2
		return 1
	fi

	if [[ -z "$comment_id" || "$comment_id" == "$JSON_NULL_MARKER" ]]; then
		echo "Error: claim comment posted but no ID returned" >&2
		return 1
	fi

	printf '%s' "$comment_id"
	return 0
}

#######################################
# Detect whether a new claim would be taking over a non-terminal worker.
#
# A dispatch comment without a later terminal marker is active ownership for
# DISPATCH_ACTIVE_WORKER_MAX_AGE seconds. The dedup layer suppresses those
# claims. If that extended window has expired, annotate the next claim so the
# public issue thread shows a stale-worker takeover instead of a bare claim.
#
# Args:
#   $1 = issue number
#   $2 = repo slug
# Returns: reason key=value tokens on stdout, or empty string.
#######################################
_detect_stale_worker_takeover_reason() {
	local issue_number="$1"
	local repo_slug="$2"
	local active_worker_max_age="${DISPATCH_ACTIVE_WORKER_MAX_AGE:-7200}"
	[[ "$active_worker_max_age" =~ ^[0-9]+$ ]] || active_worker_max_age=7200

	local raw_comments comments_json
	if _dch_snapshot_valid && [[ -s "$DISPATCH_CLAIM_SNAPSHOT_FILE" ]]; then
		raw_comments=$(<"$DISPATCH_CLAIM_SNAPSHOT_FILE")
	else
		raw_comments=$(_dch_timed takeover_comments gh api "repos/${repo_slug}/issues/${issue_number}/comments?per_page=${DISPATCH_CLAIM_COMMENT_FETCH_PER_PAGE}" \
		--paginate --slurp \
		2>/dev/null) || {
		printf '%s' ""
		return 0
	}
	fi
	comments_json=$(printf '%s' "$raw_comments" | jq -c --arg array_type array '[ (
		if (type == $array_type and ((.[0]? | type) == $array_type)) then
			.[]
		else
			.
		end
	)[] | {body_start: ((.body // "")[:300]), created_at: .created_at}]' 2>/dev/null) || comments_json="[]"

	if [[ -z "$comments_json" || "$comments_json" == "$JSON_NULL_MARKER" || "$comments_json" == "[]" ]]; then
		printf '%s' ""
		return 0
	fi

	local last_dispatch_json dispatch_created_at
	last_dispatch_json=$(printf '%s' "$comments_json" | jq -c '
		[.[] | select((.body_start // "") | test("(^|\\n)Dispatching worker"))]
		| sort_by(.created_at) | reverse | first // empty
	' 2>/dev/null) || last_dispatch_json=""
	if [[ -z "$last_dispatch_json" || "$last_dispatch_json" == "$JSON_NULL_MARKER" ]]; then
		printf '%s' ""
		return 0
	fi

	dispatch_created_at=$(printf '%s' "$last_dispatch_json" | jq -r '.created_at // ""' 2>/dev/null) || dispatch_created_at=""
	[[ -n "$dispatch_created_at" ]] || { printf '%s' ""; return 0; }

	local has_terminal
	has_terminal=$(printf '%s' "$comments_json" | jq -r --arg dispatch_ts "$dispatch_created_at" '
		[.[] | select(
			.created_at > $dispatch_ts and (
				(.body_start | test("TASK_COMPLETE"; "i")) or
				(.body_start | test("FULL_LOOP_COMPLETE"; "i")) or
				(.body_start | test("Worker failed"; "i")) or
				(.body_start | test("Worker Watchdog Kill"; "i")) or
				(.body_start | test("BLOCKED"; "i")) or
				(.body_start | test("Kill signal sent"; "i")) or
				(.body_start | test("Closes #"; "i")) or
				(.body_start | test("gh pr merge"; "i")) or
				(.body_start | test("MERGE_SUMMARY"; "i")) or
				(.body_start | test("Stale assignment recovered"; "i")) or
				(.body_start | test("CLAIM_RELEASED"; "i"))
			)
		)] | length
	' 2>/dev/null) || has_terminal=0
	if [[ "$has_terminal" -gt 0 ]]; then
		printf '%s' ""
		return 0
	fi

	local dispatch_epoch now_epoch age
	dispatch_epoch=$(_iso_to_epoch "$dispatch_created_at")
	now_epoch=$(_now_epoch)
	[[ "$dispatch_epoch" =~ ^[0-9]+$ ]] || dispatch_epoch=0
	[[ "$now_epoch" =~ ^[0-9]+$ ]] || now_epoch=0
	age=$((now_epoch - dispatch_epoch))
	if [[ "$age" -ge "$active_worker_max_age" ]]; then
		printf 'reason=stale_worker_takeover prior_dispatch_age_s=%s no_terminal=true' "$age"
		return 0
	fi

	printf '%s' ""
	return 0
}

#######################################
# Delete a comment by ID.
# Args:
#   $1 = repo slug
#   $2 = comment ID
# Returns: exit 0 on success, exit 1 on failure (non-fatal)
#######################################
_delete_comment() {
	local repo_slug="$1"
	local comment_id="$2"

	gh api "repos/${repo_slug}/issues/comments/${comment_id}" \
		--method DELETE 2>/dev/null || {
		echo "Warning: failed to delete comment ${comment_id} in ${repo_slug}" >&2
		return 1
	}
	return 0
}

#######################################
# Fetch all claim/release marker comments from a GitHub issue.
#
# GitHub's issue-comments REST endpoint defaults to page 1 (oldest 30). Long
# issue threads can place fresh DISPATCH_CLAIM comments beyond that page, making
# runners unable to see their own just-posted claim. Use per_page=100 plus
# --paginate/--slurp, then normalize real gh output (array of pages) and test
# mocks (single array) before filtering.
#
# Args:
#   $1 = issue number
#   $2 = repo slug
# Returns: JSON array of {id, body, created_at} marker comments.
#######################################
_fetch_claim_marker_comments() {
	local issue_number="$1"
	local repo_slug="$2"
	local since="${3:-}"

	local raw_comments
	raw_comments=$(_dch_gh_read_with_deferral claim_comments \
		_dch_timed claim_comments gh api "repos/${repo_slug}/issues/${issue_number}/comments?per_page=${DISPATCH_CLAIM_COMMENT_FETCH_PER_PAGE}${since:+&since=$since}" \
		--paginate --slurp) || {
		echo "Error: failed to fetch comments for #${issue_number} in ${repo_slug}" >&2
		return 1
	}
	# Snapshot reuse is for takeover annotation only. Every consensus read still
	# fetches the live timeline after posting the new claim.
	if [[ -z "$since" ]] && _dch_snapshot_valid; then
		printf '%s' "$raw_comments" >"$DISPATCH_CLAIM_SNAPSHOT_FILE" || return 1
	fi

	printf '%s' "$raw_comments" | jq -c --arg marker "${CLAIM_MARKER}" --arg array_type array '
		[ (
			if (type == $array_type and ((.[0]? | type) == $array_type)) then
				.[]
			else
				.
			end
		)[]
		| select((.body // "" | ascii_downcase) | (contains(($marker | ascii_downcase) + " nonce=") or contains("dispatch_lease") or contains("claim_released") or contains("dispatching worker")))
		| {id: .id, body: .body, created_at: .created_at, updated_at: (.updated_at // .created_at), author: (.user.login // ""), author_association: (.author_association // "")} ]
	' || {
		echo "Error: failed to parse comments for #${issue_number} in ${repo_slug}" >&2
		return 1
	}
	return 0
}

#######################################
# Fetch recent claim comments on an issue.
# Returns JSON array of {id, nonce, runner, ts, ts_epoch} objects.
#
# Args:
#   $1 = issue number
#   $2 = repo slug
# Returns: JSON array on stdout, exit 0 on success, exit 1 on failure
#######################################
_fetch_claims() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_runner="${3:-}"
	# GH#43024: optional as-of epoch. A caller whose lease was valid when it
	# started (cmd_transition on a 1000+ comment thread) evaluates expiry at that
	# instant, not after a slow fetch/parse has consumed the remaining lease.
	local as_of_epoch="${4:-}"

	local now_epoch
	if [[ "$as_of_epoch" =~ ^[0-9]+$ ]]; then
		now_epoch="$as_of_epoch"
	else
		now_epoch=$(_now_epoch)
	fi

	# Fetch claim/release markers from every issue-comment page. Releases are
	# resolved by dispatch-lease-claims.jq against their exact claim ID and nonce;
	# a generic later CLAIM_RELEASED must not retire another generation.
	# Only handoff knows the exact winning comment. The reducer accepts events
	# strictly after it; include the preceding second for same-second events.
	local comments_json handoff_id="${5:-}" since="${6:-}"
	comments_json=$(_fetch_claim_marker_comments "$issue_number" "$repo_slug" "$since") || return 1

	if [[ -z "$comments_json" || "$comments_json" == "$JSON_NULL_MARKER" || "$comments_json" == "[]" ]]; then
		printf '[]'
		return 0
	fi

	local claims_only
	claims_only=$(printf '%s' "$comments_json" | jq -c --arg marker "${CLAIM_MARKER}" --arg id "$handoff_id" '
		[.[] | select($id == "" or (.id | tostring) == $id)
		| select(.body | ascii_downcase | contains(($marker | ascii_downcase) + " nonce="))]
	' 2>/dev/null) || claims_only="[]"

	if [[ "$claims_only" == "[]" ]]; then
		printf '[]'
		return 0
	fi

	# Parse claim fields from comment bodies and filter by max age.
	# t2401: version is an optional trailing field; legacy pre-t2401 claims
	# lack it and parse as "unknown".
	local permission_trusted_authors
	permission_trusted_authors=$(_claim_permission_trusted_authors "$comments_json" "$repo_slug")
	local parsed
	parsed=$(printf '%s\n%s\n' "$claims_only" "$comments_json" | jq -nc --argjson now "$now_epoch" \
		--argjson max_age "$DISPATCH_CLAIM_MAX_AGE" --argjson include_terminal true \
		--argjson permission_trusted_authors "$permission_trusted_authors" \
		-f "${DISPATCH_CLAIM_HELPER_DIR}/dispatch-lease-claims.jq" 2>/dev/null) || {
		echo "Error: failed to parse claim comments" >&2
		return 1
	}
	# Keep expired prelaunch claims long enough to audit their automatic release.
	# Terminal and expired ready leases retain the normal consumer semantics.
	parsed=$(jq -c --argjson now "$now_epoch" --arg prelaunch "$LEASE_PHASE_PRELAUNCH" '[.[] | select(.lease_phase != "terminal")
		| select(.lease_phase == $prelaunch or .lease_expires_at == 0 or .lease_expires_at >= $now)]' <<<"$parsed") || return 1

	# t2400: Apply runtime override filter (extracted to keep _fetch_claims
	# under the 100-line complexity threshold — same behaviour, separate fn).
	parsed=$(_apply_ignore_filter "$parsed" "$issue_number" "$repo_slug" "$self_runner")
	parsed=$(_filter_orphan_prelaunch_claims "$parsed" "$comments_json" "$issue_number" "$repo_slug" "$self_runner" "$permission_trusted_authors") || return 1
	# Orphan auditing must not prolong ordinary distributed lease expiry.
	# Only an explicit as_of_epoch pins the clock; otherwise use a fresh clock so
	# leases that expired during a slow fetch are not retained.
	local final_now_epoch="$now_epoch"
	[[ "$as_of_epoch" =~ ^[0-9]+$ ]] || final_now_epoch=$(_now_epoch)
	parsed=$(jq -c --argjson now "$final_now_epoch" '[.[] | select(.lease_expires_at <= 0 or
		(.lease_expires_at | floor) != .lease_expires_at or .lease_expires_at >= $now)]' <<<"$parsed") || return 1

	printf '%s' "$parsed"
	return 0
}

#######################################
# Remove claim-only pre-launch orphans from the active claim set.
# Args: parsed claims JSON, marker comments JSON, issue number, repo slug,
#       optional self runner
# Returns: filtered claims JSON on stdout
#######################################
_filter_orphan_prelaunch_claims() {
	local parsed_claims="$1"
	local comments_json="$2"
	local issue_number="$3"
	local repo_slug="$4"
	local self_runner="${5:-}"
	local permission_trusted_authors="${6:-}"

	if [[ -z "$parsed_claims" || "$parsed_claims" == "[]" ]]; then
		printf '%s' "${parsed_claims:-[]}"
		return 0
	fi
	[[ "$DISPATCH_CLAIM_ORPHAN_GRACE" =~ ^[0-9]+$ ]] || DISPATCH_CLAIM_ORPHAN_GRACE=120

	# Most active claims are still inside the pre-launch grace window. Avoid an
	# issue details request unless at least one claim is old enough to be a
	# recoverable orphan candidate.
	if ! printf '%s' "$parsed_claims" | jq -e --argjson grace "$DISPATCH_CLAIM_ORPHAN_GRACE" 'any(.age_seconds > $grace)' >/dev/null 2>&1; then
		printf '%s' "$parsed_claims"
		return 0
	fi

	local issue_state_json="" assignee_count="" sole_assignee="" orphan_queued_owner=""
	local label_queued="status:queued"
	local label_available="status:available"
	issue_state_json=$(_dch_timed orphan_assignment gh api "repos/${repo_slug}/issues/${issue_number}" \
		--jq "{count: ((.assignees // []) | length), sole: ((.assignees // [])[0].login // \"\"), queued_only: ((((.labels // []) | map(.name)) | map(select(startswith(\"status:\")))) == [\"${label_queued}\"])}" 2>/dev/null) || {
		printf '%s' "$parsed_claims"
		return 0
	}
	# Metadata uncertainty must not convert an otherwise active claim into an
	# orphan. The claim expiry path remains available on the next successful read.
	if [[ "$issue_state_json" =~ ^[0-9]+$ ]]; then
		# Backward compatibility for test stubs returning a bare assignee count.
		assignee_count="$issue_state_json"
	else
		assignee_count=$(printf '%s' "$issue_state_json" | jq -r '.count // empty' 2>/dev/null) || assignee_count=""
		sole_assignee=$(printf '%s' "$issue_state_json" | jq -r '.sole // ""' 2>/dev/null) || sole_assignee=""
	fi
	[[ "$assignee_count" =~ ^[0-9]+$ ]] || { printf '%s' "$parsed_claims"; return 0; }
	if [[ "$assignee_count" -gt 0 ]]; then
		local queued_only="false"
		if [[ ! "$issue_state_json" =~ ^[0-9]+$ ]]; then
			queued_only=$(printf '%s' "$issue_state_json" | jq -r '.queued_only // false' 2>/dev/null) || queued_only="false"
		fi
		# GH#42556: when a killed prelaunch launcher left this runner as sole
		# assignee in status:queued with an expired prelaunch-only lease, allow
		# _post_orphan_claim_release (_dch_orphan_release_valid) to verify and
		# release both the lease and the stranded queued assignment.
		local effective_self_runner="$self_runner"
		if [[ "$assignee_count" -eq 1 && "$queued_only" == "true" ]]; then
			[[ -n "$effective_self_runner" ]] || effective_self_runner=$(_resolve_runner "" 2>/dev/null || true)
		fi
		if [[ "$assignee_count" -eq 1 && -n "$effective_self_runner" && "$sole_assignee" == "$effective_self_runner" && "$queued_only" == "true" ]]; then
			orphan_queued_owner="$sole_assignee"
		else
			printf '%s' "$parsed_claims"
			return 0
		fi
	fi

	local filtered_claims orphaned_claims removed_count
	filtered_claims=$(_filter_claims_with_launch_evidence "$parsed_claims" "$comments_json" "$repo_slug" "$permission_trusted_authors")
	orphaned_claims=$(printf '%s\n%s\n' "$parsed_claims" "$filtered_claims" | jq -nc '
		input as $before | input as $after |
		[$before[] | select(.id as $id | [$after[].id] | index($id) | not)]
	' 2>/dev/null) || orphaned_claims="[]"
	removed_count=$(printf '%s\n%s\n' "$parsed_claims" "$filtered_claims" | jq -nr 'input as $before | input as $after | $before | length - ($after | length)' 2>/dev/null) || removed_count=0
	if [[ "$removed_count" -gt 0 ]]; then
		# A failed live revalidation must refresh consensus as well: a renewal may
		# have arrived after our snapshot. Failure to read is a coordination error.
		if ! _post_orphan_claim_release "$issue_number" "$repo_slug" "$self_runner" "$orphaned_claims" "$comments_json"; then
			# GH#43089: bound the fresh read to the earliest claim already in
			# consideration (older events cannot affect these claims).
			local refresh_since
			refresh_since=$(jq -r '[.[].created_epoch // 0 | select(. > 0)] | if length > 0 then min - 1 | todateiso8601 else "" end' <<<"$parsed_claims" 2>/dev/null) || refresh_since=""
			comments_json=$(_fetch_claim_marker_comments "$issue_number" "$repo_slug" "$refresh_since") || return 1
			permission_trusted_authors=$(_claim_permission_trusted_authors "$comments_json" "$repo_slug")
			filtered_claims=$(printf '%s\n%s\n' "$comments_json" "$comments_json" | jq -nc \
				--argjson now "$(_now_epoch)" --argjson max_age "$DISPATCH_CLAIM_MAX_AGE" \
				--argjson include_terminal false --argjson permission_trusted_authors "$permission_trusted_authors" \
				-f "${DISPATCH_CLAIM_HELPER_DIR}/dispatch-lease-claims.jq") || return 1
		elif [[ -n "$orphan_queued_owner" ]]; then
			gh issue edit "$issue_number" --repo "$repo_slug" \
				--remove-assignee "$orphan_queued_owner" \
				--remove-label "$label_queued" \
				--add-label "$label_available" >/dev/null 2>&1 || true
		fi
	fi
	printf '%s' "$filtered_claims"
	return 0
}

#######################################
# Keep fresh claims and claims with later worker-launch evidence.
# Args: parsed claims JSON, marker comments JSON
# Returns: filtered claims JSON on stdout
#######################################
_filter_claims_with_launch_evidence() {
	local parsed_claims="$1"
	local comments_json="$2"
	local repo_slug="${3:-}"
	local permission_trusted_authors="${4:-}"
	# Reuse the fetch snapshot to avoid a second lookup during orphan filtering.
	if [[ -z "$permission_trusted_authors" ]]; then
		permission_trusted_authors=$(_claim_permission_trusted_authors "$comments_json" "$repo_slug")
	fi

	printf '%s\n%s\n' "$parsed_claims" "$comments_json" | jq -nc \
		--argjson permission_trusted_authors "$permission_trusted_authors" \
		--arg prelaunch "$LEASE_PHASE_PRELAUNCH" \
		--arg empty "" --argjson orphan_grace "$DISPATCH_CLAIM_ORPHAN_GRACE" --argjson now "$(_now_epoch)" '
		def field($body; $name):
			((try ($body | capture("(^|[[:space:]])" + $name + "=(?<value>[^[:space:]]+)").value) catch $empty) // $empty);
		input as $claims |
		input as $comments |
		[$claims[]
		| . as $claim
		| ([ $comments[]
			| select([(.created_at | fromdateiso8601? // 0), (.id | tonumber? // 0)] >
				 [($claim.created_epoch // 0), ($claim.id | tonumber? // 0)])
			# aidevops:trust-boundary
			| select((.author_association // $empty) as $assoc | (.author // .user.login // $empty) as $login |
				$assoc == "OWNER" or $assoc == "MEMBER" or $assoc == "COLLABORATOR" or
				(($assoc == "CONTRIBUTOR" or $assoc == "NONE") and $login != $empty and ($permission_trusted_authors | index($login) != null)))
			| select((.author // $empty) != $empty and (.author // $empty) == ($claim.claim_author // $empty))
			| (.body // $empty) as $body
			| select($body | test("(^|\\n)Dispatching worker"; "i"))
			| select(($claim.lease_token // $empty) != $empty and ($claim.device // $empty) != $empty and ($claim.session // $empty) != $empty)
			| select(field($body; "lease_token") == $claim.lease_token)
			| select(field($body; "device") == $claim.device)
			| select(field($body; "session") == $claim.session)
			| select(field($body; "claim_id") == ($claim.id | tostring))
		  ] | length) as $launch_count
		| select(.lease_phase != $prelaunch or
			((.lease_expires_at // 0) | tostring | test("^[1-9][0-9]*$") | not) or
			.lease_expires_at >= $now or (.age_seconds // 0) <= $orphan_grace or $launch_count > 0)
		] | sort_by([.created_at, .nonce])
	' 2>/dev/null || printf '%s' "$parsed_claims"
	return 0
}

#######################################
# Post a terminal release marker for claim-only pre-launch orphans.
# Args: issue number, repo slug, optional runner, orphan-claim JSON snapshot,
#       optional marker snapshot for automatic release revalidation
# The explicit abort command has already validated its caller-supplied session.
#######################################
_post_orphan_claim_release() {
	local issue_number="$1"
	local repo_slug="$2"
	local runner="${3:-}"
	local orphaned_claims="$4"
	local snapshot="${5:-}" live="" device="" session=""
	[[ -n "$runner" ]] || runner=$(_resolve_runner "")
	if [[ -n "$snapshot" ]]; then
		device=$(_resolve_device_id) || return 1
		session="${AIDEVOPS_PR_CHECKPOINT_SESSION:-issue-${issue_number}}"
	fi

	local claim_id nonce claim_author body
	while IFS=$'\t' read -r claim_id nonce claim_author; do
		[[ "$claim_id" =~ ^[0-9]+$ && -n "$nonce" && "$claim_author" == "$runner" ]] || return 1
		if [[ -n "$snapshot" ]]; then
			# Do not reuse the earlier consensus snapshot at this write boundary.
			# GH#43089: the release check only inspects this claim and later
			# events carrying its nonce, so read from just before the claim.
			local live_since
			live_since=$(jq -r --argjson id "$claim_id" '[.[] | select(.id == $id) | .created_at | fromdateiso8601? | select(. > 0)] | if length > 0 then .[0] - 1 | todateiso8601 else "" end' <<<"$snapshot" 2>/dev/null) || live_since=""
			live=$(_fetch_claim_marker_comments "$issue_number" "$repo_slug" "$live_since") || return 1
			_dch_orphan_release_valid "$snapshot" "$live" "$claim_id" "$nonce" "$runner" "$device" "$session" || return 1
		fi
		body="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
CLAIM_RELEASED reason=claim_only_no_worker runner=${runner} ts=$(_now_utc) claim_id=${claim_id} nonce=${nonce}
<!-- ops:end -->"
		gh api "$(_issue_comments_endpoint "$repo_slug" "$issue_number")" \
			--method POST --field body="$body" >/dev/null 2>&1 || return 1
		_dch_ledger_remove_nonce "$nonce"
	done < <(printf '%s' "$orphaned_claims" | jq -r '.[] | [.id, .nonce, .claim_author] | @tsv' 2>/dev/null)
	return 0
}

#aidevops:trust-boundary — automatic releases require the local device/session,
# known elapsed expiry for every event, and an unchanged exact-token timeline.
_dch_orphan_release_valid() {
	local snapshot="$1" live="$2" claim_id="$3" nonce="$4" runner="$5" device="$6" session="$7"
	jq -ne --argjson id "$claim_id" --arg nonce "$nonce" --arg runner "$runner" \
		--arg prelaunch "$LEASE_PHASE_PRELAUNCH" \
		--arg device "$device" --arg session "$session" --argjson now "$(_now_epoch)" '
		def fields: [scan("(?:^|\\s)([a-z_]+)=([^\\s]+)") | {key: .[0], value: .[1]}] | from_entries;
		def own: .author == $runner and (.updated_at // .created_at) == .created_at
			and (.author_association | IN("OWNER", "MEMBER", "COLLABORATOR"));
		def related: [.[] | select((.body // "") | contains($nonce))] | sort_by(.id);
		input as $before | input as $after
		| [$after[] | select(.id == $id)] as $claims
		| ($claims | length) == 1 and
		($claims[0] as $claim | ($claim.body | fields) as $f
		| ($claim | own) and $f.runner == $runner and $f.nonce == $nonce
			and $f.lease_token == $nonce and $f.device == $device and $f.session == $session
			and (($before | related) == ($after | related))
			and ([$after[] | select(.id >= $id) | select(.body | contains($nonce))] as $events
				| all($events[]; own)
				and all($events[]; .body | test("(^|\\n)(CLAIM_RELEASED |Dispatching worker)"; "i") | not)
				and ([$events[].body | split("\n")[] | select(test("^(DISPATCH_CLAIM|DISPATCH_LEASE) ")) | fields] as $leases
					| ($leases | length) > 0 and all($leases[];
						.lease_token == $nonce and .device == $device and .session == $session and .phase == $prelaunch
						and ((.expires_at // "") | test("^[1-9][0-9]*$"))
						and ((.expires_at | tonumber) < $now)))))
	' <<<"${snapshot}
${live}" >/dev/null 2>&1 || return 1
	return 0
}

#######################################
# Record a close-window loss in runner logs without adding another issue comment.
# The winning DISPATCH_CLAIM is the durable ownership record; loser comments
# are deleted below so multi-runner contention cannot inflate issue threads.
#
# Args:
#   $1 = issue number
#   $2 = repo slug
#   $3 = our runner login (the loser)
#   $4 = our nonce
#   $5 = winner runner login
#   $6 = winner nonce
#   $7 = |delta| in seconds between claim timestamps
# Returns:
#   exit 0 after the local audit record is emitted
#######################################
_post_deferred() {
	local issue_number="$1"
	local repo_slug="$2"
	local our_runner="$3"
	local our_nonce="$4"
	local winner_runner="$5"
	local winner_nonce="$6"
	local delta_s="$7"

	local ts
	ts=$(_now_utc)
	printf 'CLAIM_DEFERRED runner=%s nonce=%s ts=%s deferring_to_runner=%s deferring_to_nonce=%s delta_s=%s issue=#%s repo=%s\n' \
		"$our_runner" "$our_nonce" "$ts" "$winner_runner" "$winner_nonce" "$delta_s" "$issue_number" "$repo_slug" >&2
	return 0
}

_delete_losing_claim_comment() {
	local repo_slug="$1"
	local comment_id="$2"
	[[ "$comment_id" =~ ^[0-9]+$ ]] || return 0
	gh api "repos/${repo_slug}/issues/comments/${comment_id}" --method DELETE >/dev/null 2>&1 || true
	return 0
}

#######################################
# GH#38352: pre-claim assignment check with is-assigned's exit contract
# (0 = blocked, 1 = free, other = error). A validated layer-6 free verdict for
# this launch answers "free" without a second is-assigned run; any mismatch
# runs the full recovery-enabled check. Only this pre-consensus guard may
# reuse evidence: _guard_no_active_assignment_read_only stays a fresh read.
# Args: dedup helper path, issue number, repo slug, runner login
#######################################
_dch_pre_claim_assignment_check() {
	local dedup_helper="$1" issue_number="$2" repo_slug="$3" runner="$4"
	if _dch_assignment_verdict_reusable "$issue_number" "$repo_slug" "$runner"; then
		return 1
	fi
	"$dedup_helper" is-assigned "$issue_number" "$repo_slug" "$runner"
	return $?
}

#######################################
# Local interactive-ownership fence shared by the pre- and post-consensus
# guards. Prints the CLAIM_BLOCKED line that pulse dispatch classifies.
# Args: $1 = issue number, $2 = repo slug
# Returns: 0 when a live or unprovable interactive owner blocks, 1 otherwise
#######################################
_dch_interactive_fence_blocks() {
	local issue_number="$1"
	local repo_slug="$2"
	declare -F _interactive_claim_fence_blocks_dispatch >/dev/null 2>&1 || return 1
	_interactive_claim_fence_blocks_dispatch "$issue_number" "$repo_slug" || return 1
	# GH#41326: emit canonical reason token + clearing condition alongside the block.
	local block_reason="live_interactive_owner"
	local clearing="interactive owner releases claim, exits (release-if-dead), or lease expires"
	if ! declare -F ownership_extract_claim_block_reason >/dev/null 2>&1 &&
		[[ -r "${DISPATCH_CLAIM_HELPER_DIR:-}/ownership-resolver.sh" ]]; then
		# shellcheck source=ownership-resolver.sh
		source "${DISPATCH_CLAIM_HELPER_DIR}/ownership-resolver.sh" || true
	fi
	if [[ -n "${OWNERSHIP_REASON_LIVE_INTERACTIVE:-}" ]]; then
		block_reason="$OWNERSHIP_REASON_LIVE_INTERACTIVE"
	fi
	printf 'CLAIM_BLOCKED: %s issue=#%s repo=%s clearing=%s\n' \
		"$block_reason" "$issue_number" "$repo_slug" "$clearing"
	return 0
}

#######################################
# Fail-closed guard before posting a DISPATCH_CLAIM.
# Args:
#   $1 = issue number
#   $2 = repo slug
#   $3 = runner login
# Returns:
#   exit 0 = safe to post claim
#   exit 1 = active assignment/guard block; do not post claim
#######################################
_guard_no_active_assignment_before_claim() {
	local issue_number="$1"
	local repo_slug="$2"
	local runner="$3"

	if [[ "$DISPATCH_CLAIM_ASSIGNMENT_GUARD" != "enabled" ]]; then
		return 0
	fi
	if [[ "${AIDEVOPS_TEST_MODE:-}" == "1" && -z "${AIDEVOPS_FORCE_CLAIM_ASSIGNMENT_GUARD:-}" ]]; then
		return 0
	fi
	# GH#41242: is-assigned never reaches the fence for an unassigned issue, so
	# without this local check every cycle posted a claim the post-consensus
	# guard then revoked.
	_dch_interactive_fence_blocks "$issue_number" "$repo_slug" && return 1

	local dedup_helper="${DISPATCH_ASSIGNMENT_GUARD_HELPER:-${DISPATCH_CLAIM_HELPER_DIR}/dispatch-dedup-helper.sh}"
	if [[ ! -x "$dedup_helper" ]]; then
		printf 'CLAIM_BLOCKED: assignment_guard_unavailable issue=#%s repo=%s helper=%s\n' \
			"$issue_number" "$repo_slug" "$dedup_helper"
		return 1
	fi

	local guard_output="" guard_rc=0
	guard_output=$(_dch_timed assignment_guard _dch_pre_claim_assignment_check "$dedup_helper" "$issue_number" "$repo_slug" "$runner" 2>&1) || guard_rc=$?
	case "$guard_rc" in
	0)
		printf 'CLAIM_BLOCKED: active_assignment issue=#%s repo=%s runner=%s signal=%s\n' \
			"$issue_number" "$repo_slug" "$runner" "$guard_output"
		return 1
		;;
	1)
		return 0
		;;
	*)
		printf 'CLAIM_BLOCKED: assignment_guard_error issue=#%s repo=%s runner=%s rc=%s signal=%s\n' \
			"$issue_number" "$repo_slug" "$runner" "$guard_rc" "$guard_output"
		return 1
		;;
	esac
}

_guard_no_active_assignment_read_only() {
	local issue_number="$1"
	local repo_slug="$2"
	local runner="$3"
	local skip_cost_budget="${4:-0}"
	_dch_interactive_fence_blocks "$issue_number" "$repo_slug" && return 1
	local dedup_helper="${DISPATCH_ASSIGNMENT_GUARD_HELPER:-${DISPATCH_CLAIM_HELPER_DIR}/dispatch-dedup-helper.sh}"
	if [[ ! -x "$dedup_helper" ]]; then
		printf 'CLAIM_BLOCKED: assignment_guard_unavailable issue=#%s repo=%s helper=%s\n' \
			"$issue_number" "$repo_slug" "$dedup_helper"
		return 1
	fi

	local guard_output=""
	local guard_rc=0
	# Only the post-consensus claim call may skip its already-passed cost gate;
	# launch-time ownership checks keep the budget guard enabled by default.
	guard_output=$(_dch_timed final_assignment_guard env AIDEVOPS_DDH_SKIP_COST_BUDGET="$skip_cost_budget" "$dedup_helper" is-assigned-read-only "$issue_number" "$repo_slug" "$runner" 2>&1) || guard_rc=$?
	case "$guard_rc" in
	0)
		printf 'CLAIM_BLOCKED: active_assignment issue=#%s repo=%s runner=%s signal=%s\n' \
			"$issue_number" "$repo_slug" "$runner" "$guard_output"
		return 1
		;;
	1)
		return 0
		;;
	*)
		printf 'CLAIM_BLOCKED: assignment_guard_error issue=#%s repo=%s runner=%s rc=%s signal=%s\n' \
			"$issue_number" "$repo_slug" "$runner" "$guard_rc" "$guard_output"
		return 1
		;;
	esac
}

_resolve_claim_race_result() {
	local issue_number="$1"
	local repo_slug="$2"
	local runner="$3"
	local nonce="$4"
	local comment_id="$5"
	local claims="$6"
	local claim_count=""
	claim_count=$(printf '%s' "$claims" | jq 'length' 2>/dev/null) || claim_count=0
	if [[ "$claim_count" -eq 0 ]]; then
		echo "CLAIM_ERROR: own_claim_not_visible no claims found after posting — blocking dispatch (fail-closed)" >&2
		return 2
	fi

	local oldest_nonce oldest_runner oldest_ts oldest_age_seconds oldest_device our_device lease_expires_at now_epoch
	oldest_nonce=$(printf '%s' "$claims" | jq -r '.[0].nonce // ""' 2>/dev/null) || oldest_nonce=""
	oldest_runner=$(printf '%s' "$claims" | jq -r '.[0].runner // "unknown"' 2>/dev/null) || oldest_runner="unknown"
	oldest_ts=$(printf '%s' "$claims" | jq -r '.[0].ts // ""' 2>/dev/null) || oldest_ts=""
	oldest_age_seconds=$(printf '%s' "$claims" | jq -r '.[0].age_seconds // 0' 2>/dev/null) || oldest_age_seconds=0
	oldest_device=$(printf '%s' "$claims" | jq -r --arg fallback "$LEGACY_DEVICE_MARKER" '.[0].device // $fallback' 2>/dev/null) || oldest_device="$LEGACY_DEVICE_MARKER"
	our_device=$(_resolve_device_id)
	now_epoch=$(_now_epoch)
	# Consensus/API latency consumes the persisted lease; logging a fresh
	# now+grace here falsely promises an extension that was never published.
	lease_expires_at=$(printf '%s' "$claims" | jq -r '.[0].lease_expires_at // 0') || return 2
	[[ "$lease_expires_at" =~ ^[0-9]+$ ]] || return 2
	if [[ "$lease_expires_at" -gt 0 && "$lease_expires_at" -lt "$now_epoch" ]]; then
		printf 'CLAIM_ERROR: selected lease expired during consensus issue=#%s\n' "$issue_number" >&2
		return 2
	fi
	if [[ "$oldest_nonce" == "$nonce" ]]; then
		printf 'CLAIM_WON: runner=%s nonce=%s issue=#%s comment_id=%s lease_token=%s device=%s phase=prelaunch expires_at=%s\n' \
			"$runner" "$nonce" "$issue_number" "$comment_id" "$nonce" "$our_device" "$lease_expires_at"
		return 0
	fi
	if [[ "$oldest_runner" == "$runner" && ( "$oldest_device" == "$LEGACY_DEVICE_MARKER" || "$oldest_device" == "$our_device" ) && "$oldest_nonce" != "$nonce" ]]; then
		_delete_losing_claim_comment "$repo_slug" "$comment_id"
		printf 'CLAIM_STALE_SELF: runner=%s found own prior claim on issue #%s (age=%ss) — backing off (new claim removed)\n' \
			"$runner" "$issue_number" "$oldest_age_seconds"
		return 1
	fi
	_handle_close_window_loss "$issue_number" "$repo_slug" "$runner" "$nonce" \
		"$oldest_runner" "$claims" || true
	_delete_losing_claim_comment "$repo_slug" "$comment_id"
	# GH#34922: name the winning claim (runner + claim time) so callers can
	# report the concrete competitor instead of a generic "another runner won".
	printf 'CLAIM_LOST: runner=%s lost to %s on issue #%s winner_claim_ts=%s winner_age=%ss — backing off (losing claim removed)\n' \
		"$runner" "$oldest_runner" "$issue_number" "${oldest_ts:-n/a}" "$oldest_age_seconds"
	return 1
}

#######################################
# GH#34922: fetch active claims, re-reading while our own claim is not yet
# visible. The issue-comments endpoint can lag the POST that created our
# claim; without a re-read that gap reads as "no claims" (fail-closed error)
# or as a loss to a younger competitor, so the first dispatch on a fresh
# issue fails although nobody else holds a claim. An older competing claim
# still wins once our claim is visible; after the bounded retries the
# existing resolution runs unchanged (fail-closed).
# Args: $1 issue number, $2 repo slug, $3 runner, $4 our nonce
# Output: claims JSON on stdout
# Returns: 0 on fetch success, 1 on fetch failure
#######################################
_fetch_claims_until_own_visible() {
	local issue_number="$1"
	local repo_slug="$2"
	local runner="$3"
	local nonce="$4"
	local retries="${DISPATCH_CLAIM_VISIBILITY_RETRIES:-3}"
	local delay="${DISPATCH_CLAIM_VISIBILITY_RETRY_DELAY:-2}"
	local attempt=0
	local claims=""
	[[ "$retries" =~ ^[0-9]+$ ]] || retries=3
	[[ "$delay" =~ ^[0-9]+$ ]] || delay=2

	while true; do
		claims=$(_fetch_claims "$issue_number" "$repo_slug" "$runner") || return 1
		if printf '%s' "$claims" | jq -e --arg nonce "$nonce" 'any(.[]?; .nonce == $nonce)' >/dev/null 2>&1; then
			break
		fi
		if [[ "$attempt" -ge "$retries" ]]; then
			printf 'CLAIM_VISIBILITY: own_claim_not_visible issue=#%s reads=%s\n' \
				"$issue_number" "$((attempt + 1))" >&2
			break
		fi
		attempt=$((attempt + 1))
		_dch_timed claim_visibility_retry sleep "$delay"
	done
	printf '%s' "$claims"
	return 0
}

#######################################
# Attempt to claim an issue for dispatch.
#
# Protocol:
#   1. Post claim comment with unique nonce
#   2. Sleep consensus window
#   3. Fetch all claim comments (sorted by [created_at, nonce] — t2422 tiebreaker)
#   4. If this runner's claim is the oldest active claim → won
#   5. If another runner's claim is older → remove our losing claim and back off;
#      record close-window contention only in runner logs.
#   6. A winner whose lease was mostly consumed by slow consensus renews it
#      once before handoff (GH#36771); an expired lease fails closed.
#
# Args:
#   $1 = issue number
#   $2 = repo slug (owner/repo)
#   $3 = runner login (optional, auto-detected)
# Returns:
#   exit 0 = claim won (safe to dispatch)
#   exit 1 = claim lost (do NOT dispatch)
#   exit 2 = coordination error (fail closed; caller must not dispatch)
#######################################
cmd_claim() {
	local issue_number="${1:-}"
	local repo_slug="${2:-}"
	local runner_login="${3:-}"

	if [[ -z "$issue_number" || -z "$repo_slug" ]]; then
		echo "Error: claim requires <issue-number> <repo-slug>" >&2
		return 2
	fi

	if [[ ! "$issue_number" =~ ^[0-9]+$ ]]; then
		echo "Error: issue number must be numeric, got: ${issue_number}" >&2
		return 2
	fi

	local runner
	runner=$(_resolve_runner "$runner_login") || runner="unknown"

	if declare -F aidevops_can_manage_repo_issue_state >/dev/null 2>&1; then
		if ! aidevops_can_manage_repo_issue_state "$repo_slug" "$runner"; then
			echo "CLAIM_SKIPPED: repo_state_not_managed issue=#${issue_number} repo=${repo_slug} — not dispatching" >&2
			return 1
		fi
	fi

	if ! _guard_no_active_assignment_before_claim "$issue_number" "$repo_slug" "$runner"; then
		return 1
	fi

	local nonce
	nonce=$(_generate_nonce)

	local ts
	ts=$(_now_utc)

	# Step 1: Post claim
	local comment_id
	local claim_reason
	claim_reason=$(_dch_timed takeover_reason _detect_stale_worker_takeover_reason "$issue_number" "$repo_slug")

	comment_id=$(_post_claim "$issue_number" "$repo_slug" "$runner" "$nonce" "$ts" "$claim_reason") || {
		echo "CLAIM_ERROR: failed to post claim — blocking dispatch (fail-closed)" >&2
		return 2
	}

	# Step 2: Wait consensus window
	_dch_timed consensus_window sleep "$DISPATCH_CLAIM_WINDOW"

	# Step 3: Fetch all claims (re-read while our own claim is not yet visible)
	local claims
	claims=$(_fetch_claims_until_own_visible "$issue_number" "$repo_slug" "$runner" "$nonce") || {
		echo "CLAIM_ERROR: failed to fetch claims — blocking dispatch (fail-closed)" >&2
		return 2
	}

	local race_rc=0 race_output=""
	# Publish the win only once the live assignment and lease checks pass.
	race_output=$(_resolve_claim_race_result "$issue_number" "$repo_slug" "$runner" "$nonce" "$comment_id" "$claims") || race_rc=$?
	if [[ "$race_rc" -ne 0 ]]; then
		[[ -z "$race_output" ]] || printf '%s\n' "$race_output"
		return "$race_rc"
	fi

	# The interactive owner can arrive during the consensus window after the
	# pre-claim assignment guard. Revalidate the live assignment before handing
	# the winning lease back to the dispatcher, and delete the lease on loss.
	if [[ "${AIDEVOPS_TEST_MODE:-}" != "1" || -n "${AIDEVOPS_FORCE_CLAIM_ASSIGNMENT_GUARD:-}" ]]; then
		if ! _guard_no_active_assignment_read_only "$issue_number" "$repo_slug" "$runner" 1; then
			_delete_losing_claim_comment "$repo_slug" "$comment_id"
			printf 'CLAIM_REVOKED: interactive_or_active_assignment_after_consensus issue=#%s repo=%s runner=%s comment_id=%s\n' \
				"$issue_number" "$repo_slug" "$runner" "$comment_id"
			return 1
		fi
	fi
	local won_expires_at="" won_since=""
	won_expires_at=$(printf '%s' "$claims" | jq -r '.[0].lease_expires_at // 0' 2>/dev/null) || won_expires_at=""
	won_since=$(jq -r '.[0].created_epoch | select(. > 0) | . - 1 | todateiso8601' <<<"$claims") || won_since=""
	if ! _dch_timed handoff_lease _ensure_claim_handoff_lease "$issue_number" "$repo_slug" "$nonce" "$won_expires_at" "$comment_id" "$won_since"; then
		echo "CLAIM_ERROR: winning lease cannot cover the launch handoff — blocking dispatch (fail-closed)" >&2
		return 2
	fi
	printf '%s\n' "$race_output"
	return 0
}

#######################################
# GH#36771: keep a won prelaunch lease valid across the dispatcher handoff.
# The initial lease starts at claim POST, but the consensus window, visibility
# re-reads and the post-consensus assignment guard all consume it before the
# dispatcher's first renewal. Observed slow guards left about 12s of a 120s
# lease at CLAIM_WON, so the first renewal ~19s later saw an expired lease.
# When less than half the grace remains, renew once through cmd_transition
# (owner, device, session, token and expiry checks unchanged). An expired
# lease is never renewed or revived; any failure fails closed.
# Args: $1 issue number, $2 repo slug, $3 lease token (our nonce),
#       $4 persisted lease expiry epoch (must be positive for a new claim)
#       $5-$6 optional winning comment ID and server-time lower bound
# Returns: 0 when the lease covers the handoff, 1 otherwise
#######################################
_ensure_claim_handoff_lease() {
	local issue_number="$1"
	local repo_slug="$2"
	local lease_token="$3"
	local lease_expires_at="$4"
	local grace="$DISPATCH_CLAIM_ORPHAN_GRACE" now_epoch="" remaining=0
	[[ "$lease_expires_at" =~ ^[0-9]+$ ]] || return 1
	[[ "$lease_expires_at" -gt 0 ]] || return 1
	[[ "$grace" =~ ^[0-9]+$ ]] || grace=120
	now_epoch=$(_now_epoch)
	[[ "$now_epoch" =~ ^[0-9]+$ ]] || return 1
	remaining=$((lease_expires_at - now_epoch))
	if [[ "$remaining" -lt 0 ]]; then
		printf 'CLAIM_ERROR: lease_expired_before_handoff issue=#%s expired_s=%s\n' \
			"$issue_number" "$((0 - remaining))" >&2
		return 1
	fi
	[[ "$remaining" -lt "$((grace / 2))" ]] || return 0
	if ! cmd_transition "$LEASE_PHASE_PRELAUNCH" "$issue_number" "$repo_slug" \
		"$lease_token" "issue-${issue_number}" "$grace" "${@:5:2}"; then
		printf 'CLAIM_ERROR: handoff_lease_renewal_failed issue=#%s remaining_s=%s\n' \
			"$issue_number" "$remaining" >&2
		return 1
	fi
	printf 'CLAIM_LEASE_RENEWED: issue=#%s remaining_s=%s ttl_s=%s\n' \
		"$issue_number" "$remaining" "$grace" >&2
	return 0
}

cmd_guard_ownership() {
	local issue_number="${1:-}"
	local repo_slug="${2:-}"
	local runner_login="${3:-}"
	if [[ ! "$issue_number" =~ ^[0-9]+$ || -z "$repo_slug" ]]; then
		return 2
	fi
	local runner=""
	runner=$(_resolve_runner "$runner_login") || runner="unknown"
	# GH#41344: the dispatcher's final ownership fence runs minutes after the
	# same attempt's layer-6 cost gate passed. Re-running that gate here is an
	# uncached timeline + full comment-thread aggregation (the claim and lease
	# comments posted since bump updatedAt, so the cost cache always misses), and
	# its cost grows with thread size. Only an explicit dispatcher opt-in skips
	# it; every other caller keeps the budget guard.
	local skip_cost_budget=0
	[[ "${DISPATCH_GUARD_SKIP_COST_BUDGET:-0}" == "1" ]] && skip_cost_budget=1
	_guard_no_active_assignment_read_only "$issue_number" "$repo_slug" "$runner" "$skip_cost_budget"
	return $?
}

cmd_verify_worker_ownership() {
	local issue_number="${1:-}"
	local repo_slug="${2:-}"
	local runner="${3:-}"
	if [[ ! "$issue_number" =~ ^[0-9]+$ || -z "$repo_slug" || -z "$runner" ]]; then
		return 2
	fi

	local issue_json=""
	if ! issue_json=$(gh issue view "$issue_number" --repo "$repo_slug" \
		--json state,labels,assignees 2>/dev/null); then
		printf 'WORKER_OWNERSHIP_UNKNOWN: issue=#%s repo=%s runner=%s\n' \
			"$issue_number" "$repo_slug" "$runner"
		return 2
	fi
	if printf '%s' "$issue_json" | jq -e --arg runner "$runner" '
		(.state == "OPEN") and
		([.labels[].name] as $labels |
			(($labels | index("status:queued")) != null or
			 ($labels | index("status:in-progress")) != null) and
			(($labels | index("status:in-review")) == null) and
			(($labels | index("no-auto-dispatch")) == null)) and
		((.assignees | length) == 1) and
		(.assignees[0].login == $runner)
	' >/dev/null 2>&1; then
		printf 'WORKER_OWNERSHIP_VALID: issue=#%s repo=%s runner=%s\n' \
			"$issue_number" "$repo_slug" "$runner"
		return 0
	fi

	local ownership_summary=""
	ownership_summary=$(printf '%s' "$issue_json" | jq -c '{
		state: (.state // "unknown"),
		labels: [.labels[].name],
		assignees: [.assignees[].login]
	}' 2>/dev/null) || ownership_summary="unparseable"
	printf 'WORKER_OWNERSHIP_LOST: issue=#%s repo=%s runner=%s state=%s\n' \
		"$issue_number" "$repo_slug" "$runner" "$ownership_summary"
	return 1
}

#######################################
# GH#41681: classify whether a PR still carries the work identity the CI-repair
# router chose (_route_pr_resolve_work_issue -> _extract_pr_work_issue
# explicit). The router accepts, in order: the sole same-repository closing
# link; otherwise exactly one explicit For/Ref identity; otherwise a title
# target corroborated by a visible For/Ref reference. The fence accepts the
# same classes, using GitHub's authoritative closingIssuesReferences for
# "closes nothing" (the router reaches the non-closing classes only then).
#aidevops:trust-boundary — GH#41681: a For/Ref or corroborated-title identity
# is a repair target only, never closure authority (GH#36260). It is accepted
# only when the PR closes no issue at all and names exactly this issue; a
# closing link elsewhere, a different identity or several explicit identities
# stay refused, and the head SHA/ref and same-repository checks still apply.
# Args: $1=PR JSON (closingIssuesReferences, title, body), $2=repo slug,
#       $3=linked issue number
# Output: matched | closing_link_changed | ambiguous_link | unreadable
# Returns: 0 always
#######################################
_dch_pr_repair_identity() {
	local pr_json="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local closing_count="" pr_title="" pr_body="" explicit="" corroborated=""
	if _pr_closing_link_matches_issue "$pr_json" "$repo_slug" "$linked_issue"; then
		printf 'matched\n'
		return 0
	fi
	closing_count=$(printf '%s' "$pr_json" | jq -r \
		'.closingIssuesReferences | if type == "array" then length else "invalid" end' 2>/dev/null) || closing_count="invalid"
	if [[ "$closing_count" != "0" ]]; then
		printf 'closing_link_changed\n'
		return 0
	fi
	if ! declare -F _gh_pr_body_explicit_issues >/dev/null 2>&1; then
		local lib_dir="${BASH_SOURCE[0]%/*}"
		[[ "$lib_dir" == "${BASH_SOURCE[0]}" ]] && lib_dir="."
		# shellcheck source=./gh-closing-reference-lib.sh
		# shellcheck disable=SC1091 # Sibling library resolved at runtime
		if ! source "${lib_dir}/gh-closing-reference-lib.sh" 2>/dev/null ||
			! declare -F _gh_pr_body_explicit_issues >/dev/null 2>&1; then
			printf 'unreadable\n'
			return 0
		fi
	fi
	if ! pr_title=$(printf '%s' "$pr_json" | jq -r '.title // ""' 2>/dev/null) ||
		! pr_body=$(printf '%s' "$pr_json" | jq -r '.body // ""' 2>/dev/null) ||
		! explicit=$(_gh_pr_body_explicit_issues "$pr_body"); then
		printf 'unreadable\n'
		return 0
	fi
	if [[ "$explicit" == *$'\n'* || "$explicit" == "ambiguous" ]]; then
		printf 'ambiguous_link\n'
		return 0
	fi
	# The router uses the explicit identity whenever one exists, so the title
	# is consulted only without one, never to override it.
	if [[ -z "$explicit" ]]; then
		corroborated=$(_pr_title_corroborated_issue "$pr_title" "$pr_body") || corroborated=""
		explicit="$corroborated"
	fi
	if [[ -n "$explicit" && "$explicit" == "$linked_issue" ]]; then
		printf 'matched\n'
	else
		printf 'closing_link_changed\n'
	fi
	return 0
}

#######################################
# Verify that a direct PR-remediation worker still targets the exact open PR
# head selected by its dispatcher. This command is read-only and fail-closed.
#
# Args:
#   $1 = pull request number
#   $2 = repo slug (owner/repo)
#   $3 = expected head SHA
#   $4 = expected head ref
#   $5 = expected work issue (optional): the sole same-repository closing
#        issue, or the router's non-closing For/Ref or corroborated-title
#        identity (GH#41681, _dch_pr_repair_identity)
# Returns:
#   exit 0 = open PR at the exact expected head
#   exit 1 = PR closed/merged or head changed
#   exit 2 = contract or metadata unavailable/invalid
#######################################
cmd_verify_pr_repair_target() {
	local pr_number="${1:-}"
	local repo_slug="${2:-}"
	local expected_head_sha="${3:-}"
	local expected_head_ref="${4:-}"
	local linked_issue="${5:-}"
	if [[ ! "$pr_number" =~ ^[0-9]+$ || -z "$repo_slug" || -z "$expected_head_sha" || -z "$expected_head_ref" ]]; then
		printf 'PR_REPAIR_TARGET_UNKNOWN: pr=#%s repo=%s reason=incomplete_contract\n' \
			"${pr_number:-missing}" "${repo_slug:-missing}"
		return 2
	fi
	if [[ -n "$linked_issue" && ! "$linked_issue" =~ ^[1-9][0-9]*$ ]]; then
		printf 'PR_REPAIR_TARGET_UNKNOWN: pr=#%s repo=%s reason=invalid_linked_issue\n' \
			"$pr_number" "$repo_slug"
		return 2
	fi

	local pr_json=""
	local pr_fields="state,headRefName,headRefOid,isCrossRepository"
	[[ -n "$linked_issue" ]] && pr_fields="${pr_fields},closingIssuesReferences,title,body"
	if ! pr_json=$(gh pr view "$pr_number" --repo "$repo_slug" \
		--json "$pr_fields" 2>/dev/null); then
		printf 'PR_REPAIR_TARGET_UNKNOWN: pr=#%s repo=%s reason=metadata_unavailable\n' \
			"$pr_number" "$repo_slug"
		return 2
	fi
	if ! printf '%s' "$pr_json" | jq -e '
		([.state, .headRefName, .headRefOid] |
		all((type == "string") and (length > 0))) and
		(.isCrossRepository | type) == "boolean"
	' >/dev/null 2>&1; then
		printf 'PR_REPAIR_TARGET_UNKNOWN: pr=#%s repo=%s reason=invalid_metadata\n' \
			"$pr_number" "$repo_slug"
		return 2
	fi
	if [[ -n "$linked_issue" ]]; then
		local identity=""
		identity=$(_dch_pr_repair_identity "$pr_json" "$repo_slug" "$linked_issue")
		case "$identity" in
		matched) ;;
		closing_link_changed | ambiguous_link)
			printf 'PR_REPAIR_TARGET_LOST: pr=#%s repo=%s issue=#%s reason=%s\n' \
				"$pr_number" "$repo_slug" "$linked_issue" "$identity"
			return 1
			;;
		*)
			printf 'PR_REPAIR_TARGET_UNKNOWN: pr=#%s repo=%s issue=#%s reason=identity_unreadable\n' \
				"$pr_number" "$repo_slug" "$linked_issue"
			return 2
			;;
		esac
	fi
	if printf '%s' "$pr_json" | jq -e \
		--arg expected_head_sha "$expected_head_sha" \
		--arg expected_head_ref "$expected_head_ref" '
		(.state == "OPEN") and (.isCrossRepository == false) and
		(.headRefOid == $expected_head_sha) and
		(.headRefName == $expected_head_ref)
	' >/dev/null 2>&1; then
		printf 'PR_REPAIR_TARGET_VALID: pr=#%s repo=%s head_sha=%s head_ref=%s\n' \
			"$pr_number" "$repo_slug" "$expected_head_sha" "$expected_head_ref"
		return 0
	fi

	local target_summary=""
	target_summary=$(printf '%s' "$pr_json" | jq -c \
		--arg expected_head_sha "$expected_head_sha" \
		--arg expected_head_ref "$expected_head_ref" '{
			state: .state,
			is_cross_repository: .isCrossRepository,
			head_sha: .headRefOid,
			head_ref: .headRefName,
			expected_head_sha: $expected_head_sha,
			expected_head_ref: $expected_head_ref
		}' 2>/dev/null) || target_summary="unparseable"
	printf 'PR_REPAIR_TARGET_LOST: pr=#%s repo=%s target=%s\n' \
		"$pr_number" "$repo_slug" "$target_summary"
	return 1
}

#######################################
# Verify the complete live authorization envelope for a stale worker draft
# continuation. Unlike ordinary PR repair, this requires draft mode, exact
# closing linkage, worker ownership labels, and a still-runnable linked issue.
# Args: PR number, repo slug, expected head SHA, expected head ref, linked issue,
#       expected issue assignee, original checkpoint author (optional)
# Returns: 0=valid, 1=eligibility changed, 2=invalid/unavailable metadata
#######################################
cmd_verify_pr_checkpoint_target() {
	local pr_number="${1:-}"
	local repo_slug="${2:-}"
	local expected_head_sha="${3:-}"
	local expected_head_ref="${4:-}"
	local linked_issue="${5:-}"
	local expected_assignee="${6:-}"
	local checkpoint_author="${7:-$expected_assignee}"
	local pr_json=""
	local issue_json=""
	local checkpoint_comments="[]"

	if [[ ! "$pr_number" =~ ^[1-9][0-9]*$ || -z "$repo_slug" ||
		! "$expected_head_sha" =~ ^[0-9a-fA-F]{40,64}$ || -z "$expected_head_ref" ||
		! "$linked_issue" =~ ^[1-9][0-9]*$ || -z "$expected_assignee" ||
		! "$checkpoint_author" =~ ^[A-Za-z0-9._-]+(\[bot\])?$ ]]; then
		printf 'PR_CHECKPOINT_TARGET_UNKNOWN: pr=#%s repo=%s issue=#%s reason=incomplete_contract\n' \
			"${pr_number:-missing}" "${repo_slug:-missing}" "${linked_issue:-missing}"
		return 2
	fi
	pr_json=$(gh pr view "$pr_number" --repo "$repo_slug" \
		--json number,state,body,isDraft,isCrossRepository,labels,headRefName,headRefOid,author,closingIssuesReferences 2>/dev/null) || {
		printf 'PR_CHECKPOINT_TARGET_UNKNOWN: pr=#%s repo=%s issue=#%s reason=pr_metadata_unavailable\n' \
			"$pr_number" "$repo_slug" "$linked_issue"
		return 2
	}
	issue_json=$(gh api "repos/${repo_slug}/issues/${linked_issue}" 2>/dev/null) || {
		printf 'PR_CHECKPOINT_TARGET_UNKNOWN: pr=#%s repo=%s issue=#%s reason=issue_metadata_unavailable\n' \
			"$pr_number" "$repo_slug" "$linked_issue"
		return 2
	}
	if ! printf '%s\n%s\n' "$pr_json" "$issue_json" | jq -se \
		'length == 2 and all(.[]; type == "object")' >/dev/null 2>&1; then
		printf 'PR_CHECKPOINT_TARGET_UNKNOWN: pr=#%s repo=%s issue=#%s reason=invalid_metadata\n' \
			"$pr_number" "$repo_slug" "$linked_issue"
		return 2
	fi
	# Compensation alone may encounter an unchanged or partially applied transfer.
	# Validate that live metadata is within this exact transfer before checking the
	# original claim against the intended owner state. All other metadata, history,
	# head and prelaunch fences below remain intact.
	if [[ $# -eq 9 ]]; then
		local previous_owner="$8" previous_status="$9"
		[[ "${AIDEVOPS_PR_CHECKPOINT_REQUIRE_PRELAUNCH:-0}" == 1 &&
			"${AIDEVOPS_PR_CHECKPOINT_ADMISSION_MODE:-}" == revision &&
			"$previous_owner" =~ ^([A-Za-z0-9._-]+(\[bot\])?)?$ && -n "$previous_status" ]] || return 1
		issue_json=$(jq -e --arg previous "$previous_owner" --arg runner "$expected_assignee" \
			--arg status "$previous_status" '
			[.assignees[].login] as $owners |
			[.labels[].name | select(startswith("status:"))] as $statuses |
			select(($owners | length) <= 2 and ($owners | unique | length) == ($owners | length) and
				all($owners[]; . == $runner or ($previous != "" and . == $previous)) and
				($statuses == ["status:" + $status] or $statuses == ["status:in-progress"])) |
			.assignees = [{login:$runner}]
		' <<<"$issue_json") || return 1
	fi
	if [[ "${AIDEVOPS_PR_CHECKPOINT_ADMISSION_MODE:-}" == automatic ]]; then
		_dch_verify_automatic_checkpoint "$repo_slug" "$pr_json" "$issue_json" "$pr_number" \
			"$linked_issue" "$expected_head_sha" "$expected_head_ref" "$expected_assignee" "$checkpoint_author"
		return $?
	fi
	case "${AIDEVOPS_PR_CHECKPOINT_ADMISSION_MODE:-revision}" in revision | "") ;; *) return 1 ;; esac
	if [[ "${AIDEVOPS_PR_CHECKPOINT_ADMISSION_MODE:-}" == revision ]]; then
		[[ -n "${AIDEVOPS_PR_CHECKPOINT_SESSION:-}" && -n "${AIDEVOPS_DISPATCH_LEASE_TOKEN:-}" ]] || return 1
	fi
	if [[ -n "${AIDEVOPS_PR_CHECKPOINT_SESSION:-}" ]]; then
		[[ -n "${AIDEVOPS_DISPATCH_LEASE_TOKEN:-}" ]] || return 1
		checkpoint_comments=$(gh api "repos/${repo_slug}/issues/${linked_issue}/comments?per_page=100" --paginate --slurp) || return 2
		local revision_approval=""
		revision_approval=$(_pr_checkpoint_revised_target "$repo_slug" "$pr_json" "$issue_json" \
			"$checkpoint_comments" "$expected_assignee" "$AIDEVOPS_DISPATCH_LEASE_TOKEN" "$AIDEVOPS_PR_CHECKPOINT_SESSION") || return 1
		jq -e --argjson pr "$pr_number" --argjson issue "$linked_issue" --arg head "$expected_head_sha" \
			--arg ref "$expected_head_ref" --arg runner "$checkpoint_author" \
			'.pr == $pr and .issue == $issue and .head == $head and .ref == $ref and .runner == $runner' \
			<<<"$revision_approval" >/dev/null || return 1
		printf 'PR_CHECKPOINT_TARGET_VALID: revised_checkpoint pr=#%s issue=#%s\n' "$pr_number" "$linked_issue"
		return 0
	fi
	checkpoint_comments=$(gh api "repos/${repo_slug}/issues/${linked_issue}/comments?per_page=100" \
		--paginate --slurp 2>/dev/null) || {
		printf 'PR_CHECKPOINT_TARGET_UNKNOWN: pr=#%s repo=%s issue=#%s reason=checkpoint_evidence_unavailable\n' \
			"$pr_number" "$repo_slug" "$linked_issue"
		return 2
	}
	if _pr_checkpoint_pr_metadata_is_eligible "$pr_json" "$repo_slug" "$pr_number" "$linked_issue" \
		"$expected_head_sha" "$expected_head_ref" "$checkpoint_author" &&
		_pr_checkpoint_issue_metadata_is_eligible "$issue_json" "$linked_issue" \
			"$expected_assignee" "$checkpoint_comments" "$checkpoint_author"; then
		printf 'PR_CHECKPOINT_TARGET_VALID: pr=#%s repo=%s issue=#%s assignee=%s head_sha=%s head_ref=%s\n' \
			"$pr_number" "$repo_slug" "$linked_issue" "$expected_assignee" "$expected_head_sha" "$expected_head_ref"
		return 0
	fi
	printf 'PR_CHECKPOINT_TARGET_LOST: pr=#%s repo=%s issue=#%s reason=eligibility_changed\n' \
		"$pr_number" "$repo_slug" "$linked_issue"
	return 1
}

#######################################
# Emit one allowlisted lease-transition denial reason on stderr (GH#34057).
# Stdout stays reserved for machine-readable output, exit codes are owned by
# the caller, and no token, nonce, login or API text is ever included.
# Args: $1 = reason
#######################################
_transition_deny() {
	local reason="$1"
	case "$reason" in
	invalid_phase | invalid_arguments | identity_unavailable | claims_unavailable | \
		lease_unmatched | claim_malformed | owner_mismatch | device_mismatch | \
		session_mismatch | phase_disallowed | mutation_failed) ;;
	*) reason="unclassified" ;;
	esac
	printf 'DISPATCH_LEASE_TRANSITION_DENIED reason=%s\n' "$reason" >&2
	return 0
}

# Best-effort presentation hygiene only: never delete or edit parser evidence.
# The claim predates attempt allocation, so its exact lease/device/session is
# the binding; later leases and dispatches must also match the finished attempt.
# Bound the entire operation to five seconds, with no retries or pagination.
_minimize_finished_attempt_comments() {
	local issue_number="$1" repo_slug="$2" runner="$3" lease_token="$4"
	local device="$5" session="$6" attempt_id="$7"
	local phase="${8:-terminal}"
	[[ "$phase" == terminal ]] || return 0
	local limiter="" deadline=$((SECONDS + 5)) remaining="" response="" ids="" id=""
	if command -v timeout >/dev/null 2>&1; then
		limiter="timeout"
	elif command -v gtimeout >/dev/null 2>&1; then
		limiter="gtimeout"
	else
		printf 'DISPATCH_COMMENT_HYGIENE deferred=timeout_unavailable\n' >&2
		return 0
	fi
	# A REST budget probe avoids spending any GraphQL points when scarce.
	remaining=$("$limiter" 2 gh api rate_limit --jq '.resources.graphql.remaining' 2>/dev/null) || remaining=""
	if [[ ! "$remaining" =~ ^[0-9]+$ || "$remaining" -lt 100 ]]; then
		printf 'DISPATCH_COMMENT_HYGIENE deferred=graphql_budget\n' >&2
		return 0
	fi
	remaining=$((deadline - SECONDS))
	[[ "$remaining" -gt 0 ]] || return 0
	response=$("$limiter" "$remaining" gh api graphql \
		-f owner="${repo_slug%/*}" -f name="${repo_slug#*/}" -F number="$issue_number" \
		-f query="query(\$owner: String!, \$name: String!, \$number: Int!) {
			rateLimit { remaining }
			repository(owner: \$owner, name: \$name) {
				issue(number: \$number) {
					comments(last: 100) { nodes { id body isMinimized author { login } } }
				}
			}
		}" 2>/dev/null) || {
		printf 'DISPATCH_COMMENT_HYGIENE deferred=query_failed\n' >&2
		return 0
	}
	ids=$(printf '%s' "$response" | jq -er --arg runner "$runner" --arg token "$lease_token" \
		--arg device "$device" --arg session "$session" --arg attempt "$attempt_id" '
		def fields: split("\n") | map(split(" ")[] | select(test("^[a-z_]+="))
			| capture("^(?<key>[a-z_]+)=(?<value>[^ ]+)$")) | from_entries;
		def identity:
			fields | .lease_token == $token and .device == $device and .session == $session;
		select((.errors // [] | length) == 0 and .data.rateLimit.remaining >= 100)
		| [.data.repository.issue.comments.nodes[]
			| select(.author.login == $runner) ] as $comments
		# Require the terminal marker to be visible in this bounded window.
		| select(any($comments[]; .body | identity and
			(test("(^|\n)DISPATCH_LEASE phase=terminal ")) and
			(fields | .attempt_id == $attempt)))
		| $comments[] | select(.isMinimized == false)
		| select(.body | identity)
		| select(.body | test("(^|\n)(CLAIM_RELEASED|.*TERMINAL_BLOCKER|Terminal blocker)"; "i") | not)
		| select(.body | test("(^|\n)DISPATCH_CLAIM ") or
			((fields | .attempt_id == $attempt) and
			 test("(^|\n)(DISPATCH_LEASE phase=(prelaunch|ready|terminal) |Dispatching worker)")) or
			# Early prelaunch renewal can precede attempt allocation too.
			(test("(^|\n)DISPATCH_LEASE phase=prelaunch ") and
			 (fields | .attempt_id == "unknown")))
		| .id' 2>/dev/null) || {
		printf 'DISPATCH_COMMENT_HYGIENE deferred=no_candidates\n' >&2
		return 0
	}
	while IFS= read -r id; do
		[[ -n "$id" ]] || continue
		remaining=$((deadline - SECONDS))
		if [[ "$remaining" -le 0 ]]; then
			printf 'DISPATCH_COMMENT_HYGIENE deferred=deadline\n' >&2
			return 0
		fi
		if ! "$limiter" "$remaining" gh api graphql -f id="$id" -f query="mutation(\$id: ID!) {
			minimizeComment(input: {subjectId: \$id, classifier: OUTDATED}) { clientMutationId }
		}" >/dev/null 2>&1; then
			printf 'DISPATCH_COMMENT_HYGIENE deferred=minimize_failed\n' >&2
			return 0
		fi
	done <<<"$ids"
	return 0
}

# The reducer uses GitHub's creation time, not the timestamp in the body.
# Never retry an uncertain POST or sync an ignored renewal to the ledger.
_post_lease_transition() {
	local endpoint="$1" body="$2" phase="$3" prior="$4" expires="$5"
	local created="" posted=""
	if [[ "$phase" != terminal && "$prior" -gt 0 && "$prior" -lt "$(_now_epoch)" ]]; then
		_transition_deny lease_unmatched
		return 1
	fi
	if ! created=$(gh api "$endpoint" --method POST --field body="$body" --jq '.created_at' 2>/dev/null); then
		_transition_deny mutation_failed
		return 1
	fi
	[[ "$phase" != terminal ]] || return 0
	if ! posted=$(jq -ner --arg created "$created" '$created | fromdateiso8601' 2>/dev/null); then
		_transition_deny mutation_failed
		return 1
	fi
	if [[ ("$prior" -gt 0 && "$posted" -gt "$prior") || "$posted" -gt "$expires" ]]; then
		_transition_deny lease_unmatched
		return 1
	fi
	return 0
}

# Only the bounded dispatcher warm-up pins its request. Never extend a
# caller's TTL via the cap or coalesce independent worker renewals by age.
_dch_transition_expiry() {
	local phase="$1" now="$2" ttl="$3" cap="${AIDEVOPS_PRELAUNCH_EXPIRY_CAP:-}"
	local expiry=$((now + ttl))
	if [[ "$phase" == "$LEASE_PHASE_PRELAUNCH" && "$cap" =~ ^[1-9][0-9]{0,10}$ && "$cap" -lt "$expiry" ]]; then
		expiry="$cap"
	fi
	printf '%s\n' "$expiry"
	return 0
}

cmd_transition() {
	local phase="${1:-}" issue_number="${2:-}" repo_slug="${3:-}" lease_token="${4:-}" session_key="${5:-}"
	local ttl="${6:-}"
	case "$phase" in "$LEASE_PHASE_PRELAUNCH" | ready | terminal) ;; *)
		echo "Error: transition phase must be prelaunch, ready, or terminal" >&2
		_transition_deny invalid_phase
		return 1
		;;
	esac
	if [[ ! "$issue_number" =~ ^[0-9]+$ || -z "$repo_slug" || -z "$lease_token" ]]; then
		_transition_deny invalid_arguments
		return 1
	fi
	if [[ ! "$ttl" =~ ^[0-9]+$ ]]; then
		if [[ "$phase" == "$LEASE_PHASE_PRELAUNCH" ]]; then
			ttl="$DISPATCH_CLAIM_ORPHAN_GRACE"
		else
			ttl="$DISPATCH_READY_LEASE_TTL"
		fi
	fi
	local active_claims="" current_phase="" current_expires_at="" claim_record="" claim_author="" claim_device="" claim_session="" current_login="" current_device=""
	# Resolve this runner before filtering so a stale self-ignore cannot hide its lease.
	if ! current_login=$(_resolve_runner "") || [[ -z "$current_login" ]]; then
		_transition_deny identity_unavailable
		return 1
	fi
	local entry_epoch="" # GH#43024: expiry judged at entry, not after slow fetch
	entry_epoch=$(_now_epoch)
	if ! active_claims=$(_fetch_claims "$issue_number" "$repo_slug" "$current_login" "$entry_epoch" "${@:7:2}"); then
		_transition_deny claims_unavailable
		return 1
	fi
	claim_record=$(printf '%s' "$active_claims" | jq -c --arg token "$lease_token" '[.[] | select(.lease_token == $token)] | last // empty' 2>/dev/null) || {
		_transition_deny claim_malformed
		return 1
	}
	# Absent record is only "unmatched"; expired prelaunch claims never authorize renewal.
	if [[ -z "$claim_record" ]]; then
		_transition_deny lease_unmatched
		return 1
	fi
	current_phase=$(printf '%s' "$claim_record" | jq -r '.lease_phase // ""' 2>/dev/null) || current_phase=""
	if [[ -z "$current_phase" ]]; then
		_transition_deny claim_malformed
		return 1
	fi
	local claim_fields_ok=1
	current_expires_at=$(printf '%s' "$claim_record" | jq -r '.lease_expires_at // 0' 2>/dev/null) || claim_fields_ok=0
	claim_author=$(printf '%s' "$claim_record" | jq -r '.claim_author // ""' 2>/dev/null) || claim_fields_ok=0
	claim_device=$(printf '%s' "$claim_record" | jq -r '.device // ""' 2>/dev/null) || claim_fields_ok=0
	claim_session=$(printf '%s' "$claim_record" | jq -r '.session // ""' 2>/dev/null) || claim_fields_ok=0
	if [[ "$claim_fields_ok" -ne 1 || ! "$current_expires_at" =~ ^[0-9]+$ || -z "$claim_author" ]]; then
		_transition_deny claim_malformed
		return 1
	fi
	current_device=$(_resolve_device_id)
	if [[ "$current_login" != "$claim_author" ]]; then
		_transition_deny owner_mismatch
		return 1
	fi
	if [[ "$current_device" != "$claim_device" ]]; then
		_transition_deny device_mismatch
		return 1
	fi
	if [[ "${session_key:-issue-${issue_number}}" != "$claim_session" ]]; then
		_transition_deny session_mismatch
		return 1
	fi
	if [[ ("$phase" == "$LEASE_PHASE_PRELAUNCH" || "$phase" == "ready") && "$current_phase" != "$LEASE_PHASE_PRELAUNCH" ]]; then
		_transition_deny phase_disallowed
		return 1
	fi
	local expires_at="0" now_epoch="" body="" attempt_id="${AIDEVOPS_ATTEMPT_ID:-unknown}"
	[[ "$attempt_id" =~ ^[a-zA-Z0-9][a-zA-Z0-9._:-]{0,127}$ ]] || attempt_id="unknown"
	now_epoch=$(_now_epoch)
	# Reducer ignores renewals after prior expiry; deny if the lease lapsed mid-fetch.
	if [[ "$current_expires_at" -gt 0 && "$current_expires_at" -lt "$now_epoch" ]]; then
		_transition_deny lease_unmatched
		return 1
	fi
	[[ "$phase" == "terminal" ]] || expires_at=$(_dch_transition_expiry "$phase" "$now_epoch" "$ttl")
	_prelaunch_lease_covers_window "$phase" "$now_epoch" "$current_expires_at" "$expires_at" && return 0
	body="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
DISPATCH_LEASE phase=${phase} lease_token=${lease_token} device=$(_resolve_device_id) session=${session_key:-issue-${issue_number}} expires_at=${expires_at} ts=$(_now_utc) attempt_id=${attempt_id}
<!-- ops:end -->"
	_post_lease_transition "$(_issue_comments_endpoint "$repo_slug" "$issue_number")" \
		"$body" "$phase" "$current_expires_at" "$expires_at" || return 1
	_dch_ledger_sync_transition "$phase" "$lease_token" "$expires_at"
	_minimize_finished_attempt_comments "$issue_number" "$repo_slug" "$current_login" \
		"$lease_token" "$current_device" "${session_key:-issue-${issue_number}}" "$attempt_id" "$phase" || true
	return 0
}

#######################################
# True when an active prelaunch lease already covers the requested window,
# tolerating small clock/truncation skew between $SECONDS and epoch time
# when >=60 s of lease remain (GH#43141).
#######################################
_prelaunch_lease_covers_window() {
	local phase="$1" now_epoch="$2" current_expires_at="$3" expires_at="$4"
	[[ "$phase" == "$LEASE_PHASE_PRELAUNCH" ]] || return 1
	local renew_slack="${DISPATCH_LEASE_PRELAUNCH_RENEW_SLACK:-30}"
	[[ "$renew_slack" =~ ^[0-9]+$ ]] || renew_slack=30
	if [[ "$expires_at" -le "$current_expires_at" ]] ||
		[[ "$current_expires_at" -ge $((now_epoch + 60)) && "$expires_at" -le $((current_expires_at + renew_slack)) ]]; then
		return 0
	fi
	return 1
}

#######################################
# Detect close-window DISPATCH_CLAIM race and emit CLAIM_DEFERRED (t2422).
#
# If the winner's claim arrived within DISPATCH_TIEBREAKER_WINDOW seconds of
# ours, both runners likely raced on the same pulse cycle. Posts a
# CLAIM_DEFERRED audit comment so the deterministic [created_at, nonce]
# tiebreaker is visible on the issue timeline for post-hoc race diagnosis.
#
# Args:
#   $1 = issue number
#   $2 = repo slug
#   $3 = our runner login (the loser)
#   $4 = our nonce
#   $5 = winner runner login
#   $6 = claims JSON array (from _fetch_claims)
# Returns: exit 0 always (non-fatal — loser backs off regardless).
#######################################
_handle_close_window_loss() {
	local issue_number="$1"
	local repo_slug="$2"
	local our_runner="$3"
	local our_nonce="$4"
	local winner_runner="$5"
	local claims="$6"

	local winner_epoch our_epoch delta_s winner_nonce
	winner_epoch=$(printf '%s' "$claims" | jq -r '.[0].created_epoch // 0' 2>/dev/null) || winner_epoch=0
	our_epoch=$(printf '%s' "$claims" | jq -r --arg n "$our_nonce" '[.[] | select(.nonce == $n)] | .[0].created_epoch // 0' 2>/dev/null) || our_epoch=0
	winner_nonce=$(printf '%s' "$claims" | jq -r '.[0].nonce // ""' 2>/dev/null) || winner_nonce=""

	# Non-numeric or zero epochs → cannot compute delta, skip silently.
	[[ "$winner_epoch" =~ ^[0-9]+$ ]] || return 0
	[[ "$our_epoch" =~ ^[0-9]+$ ]] || return 0
	((winner_epoch > 0)) || return 0
	((our_epoch > 0)) || return 0

	if ((our_epoch >= winner_epoch)); then
		delta_s=$((our_epoch - winner_epoch))
	else
		delta_s=$((winner_epoch - our_epoch))
	fi

	((delta_s <= DISPATCH_TIEBREAKER_WINDOW)) || return 0

	printf '[coordination] deferring to runner=%s nonce=%s ts_delta=%ss (within tiebreaker window)\n' \
		"$winner_runner" "$winner_nonce" "$delta_s" >&2
	_post_deferred "$issue_number" "$repo_slug" "$our_runner" "$our_nonce" \
		"$winner_runner" "$winner_nonce" "$delta_s" || true
	return 0
}

#######################################
# Check if any active claim exists on an issue.
# Used as a quick pre-check before entering the full claim protocol.
#
# Args:
#   $1 = issue number
#   $2 = repo slug (owner/repo)
# Returns:
#   exit 0 = active claim exists (do NOT dispatch — someone is already claiming)
#   exit 1 = no active claim (safe to proceed to claim step)
#   exit 2 = coordination error (caller must fail closed)
#######################################
cmd_check() {
	local issue_number="${1:-}"
	local repo_slug="${2:-}"

	if [[ -z "$issue_number" || -z "$repo_slug" ]]; then
		echo "Error: check requires <issue-number> <repo-slug>" >&2
		return 2
	fi

	if declare -F aidevops_can_manage_repo_issue_state >/dev/null 2>&1; then
		if ! aidevops_can_manage_repo_issue_state "$repo_slug"; then
			printf 'CLAIM_SKIPPED: repo_state_not_managed issue=#%s repo=%s — treating as active to block dispatch\n' \
				"$issue_number" "$repo_slug" >&2
			return 0
		fi
	fi

	local claims
	claims=$(_fetch_claims "$issue_number" "$repo_slug") || {
		# Callers treat coordination read errors as a dispatch block.
		return 2
	}

	local claim_count
	claim_count=$(printf '%s' "$claims" | jq 'length' 2>/dev/null) || claim_count=0

	if [[ "$claim_count" -gt 0 ]]; then
		local oldest_runner oldest_ts
		oldest_runner=$(printf '%s' "$claims" | jq -r '.[0].runner // "unknown"' 2>/dev/null) || oldest_runner="unknown"
		oldest_ts=$(printf '%s' "$claims" | jq -r '.[0].ts // ""' 2>/dev/null) || oldest_ts=""
		printf 'ACTIVE_CLAIM: runner=%s ts=%s on issue #%s (%d total claims)\n' \
			"$oldest_runner" "$oldest_ts" "$issue_number" "$claim_count"
		return 0
	fi

	return 1
}

#######################################
# Run the read-only precheck and claim in one helper process. Retain the
# assignment guard and a fresh post-consensus timeline; the precheck snapshot
# is only takeover evidence, never authorization for the winning lease.
#######################################
cmd_check_and_claim() {
	local issue_number="${1:-}" repo_slug="${2:-}" runner="${3:-}"
	local check_rc=0
	_dch_timed claim_precheck cmd_check "$issue_number" "$repo_slug" || check_rc=$?
	case "$check_rc" in
	0) return 1 ;;
	1) ;;
	*) return 2 ;;
	esac
	_dch_timed claim_consensus cmd_claim "$issue_number" "$repo_slug" "$runner"
	return $?
}

#######################################
# Show help
#######################################
show_help() {
	cat <<'HELP'
dispatch-claim-helper.sh — Cross-machine dispatch claim via GitHub comments (t1686)

Implements optimistic locking to prevent multiple runners from dispatching
workers for the same issue. Uses plain-text comments as a distributed lock
mechanism via GitHub's append-only comment timeline.

Usage:
  dispatch-claim-helper.sh check-and-claim <issue-number> <repo-slug> [runner-login]
    Precheck and claim with one startup. Same exit codes as claim.

  dispatch-claim-helper.sh claim <issue-number> <repo-slug> [runner-login]
    Attempt to claim an issue for dispatch.
    Exit 0 = claim won (safe to dispatch)
    Exit 1 = claim lost (do NOT dispatch)
    Exit 2 = coordination error (fail closed; do NOT dispatch)

  dispatch-claim-helper.sh check <issue-number> <repo-slug>
    Query whether an active claim exists on this issue.
    Exit 0 = active claim exists (do NOT dispatch)
    Exit 1 = no active claim (safe to proceed to claim step)
    Exit 2 = coordination error (fail closed; do NOT dispatch)

  dispatch-claim-helper.sh guard-ownership <issue-number> <repo-slug> [runner-login]
    Read-only final assignment fence after claim consensus.
    Exit 0 = no active assignment (safe to continue)
    Exit 1 = interactive/active assignment exists (do NOT assign or spawn)

  dispatch-claim-helper.sh verify-worker-ownership <issue-number> <repo-slug> <runner-login>
    Verify the live worker runtime still owns the issue exclusively.
    Exit 0 = OPEN + queued/in-progress + sole expected assignee
    Exit 1 = ownership changed (terminalize worker lease)
    Exit 2 = metadata unavailable or invalid (fail closed)

  dispatch-claim-helper.sh verify-pr-repair-target <pr-number> <repo-slug> <head-sha> <head-ref> [linked-issue]
    Verify a direct PR-remediation worker still targets the exact open PR head.
    Exit 0 = open PR at the exact expected head
    Exit 1 = PR closed/merged or head changed
    Exit 2 = contract or metadata unavailable/invalid (fail closed)

  dispatch-claim-helper.sh verify-pr-checkpoint-target <pr-number> <repo-slug> <head-sha> <head-ref> <linked-issue> <expected-assignee> [checkpoint-author]
    Verify a stale draft continuation still has its complete authorization envelope.
    Exit 0 = exact worker draft and runnable linked issue remain eligible
    Exit 1 = draft, linkage, labels, issue state, assignment, or head changed
    Exit 2 = contract or metadata unavailable/invalid (fail closed)

  dispatch-claim-helper.sh close-expired-pr-checkpoint-lease <issue-number> <repo-slug> <claim-comment-id> <session> [--complete-released]
    Close your own checkpoint attempt whose ready lease expired with no release
    or terminal lease (GH#36544). Same account, device and session only; refuses
    a live lease, unknown expiry, later coordination or a live local executor.
    --complete-released explicitly completes one fully identity-bound blocked,
    clean or worker_complete release by appending only its missing terminal lease.
    Default behavior and automatic outbox recovery do not accept those releases.
    Exit 0 = missing release/terminal events appended; no existing event changed
    Exit 1 = denied (PR_CHECKPOINT_LEASE_CLOSE_DENIED reason=...)
    Exit 2 = invalid arguments

  dispatch-claim-helper.sh help
    Show this help.

Environment:
  DISPATCH_CLAIM_WINDOW    Consensus window in seconds (default: 8)
  DISPATCH_CLAIM_MAX_AGE   Max age of claim comments in seconds (default: 1800 = 30 min)
  DISPATCH_CLAIM_ORPHAN_GRACE  Claim-only pre-launch grace and initial lease in seconds
                           (default: 120); a winner with under half left renews once
  DISPATCH_CLAIM_POST_ATTEMPTS  Claim comment POST attempts (default: 3)
  DISPATCH_CLAIM_POST_RETRY_DELAY  Seconds between claim POST attempts (default: 2)

Protocol:
  1. Runner posts plain-text claim comment with unique nonce
     and max_age_s (active claim window in seconds)
  2. Waits DISPATCH_CLAIM_WINDOW seconds to allow other runners to post
  3. Fetches all claim comments on the issue
  4. Oldest active claim wins (claims older than DISPATCH_CLAIM_MAX_AGE are ignored)
     — others back off and remove their losing claim comments
  5. Winner proceeds with dispatch; claim blocks re-dispatch until TTL expires

Examples:
  # Claim before dispatching (in pulse dedup guard):
  #   RUNNER=\$(gh api user --jq '.login')
  #   dispatch-claim-helper.sh claim 42 owner/repo "\$RUNNER"
  #   Exit 0 → won claim, proceed with dispatch
  #   Exit 1 → lost claim, back off
  #   Exit 2 → coordination error, block this dispatch cycle
HELP
	return 0
}

#######################################
# Main
#######################################
main() {
	local command="${1:-help}"
	shift || true

	case "$command" in
	check-and-claim)
		cmd_check_and_claim "$@"
		;;
	claim)
		cmd_claim "$@"
		;;
	check)
		cmd_check "$@"
		;;
	guard-ownership)
		cmd_guard_ownership "$@"
		;;
	verify-worker-ownership)
		cmd_verify_worker_ownership "$@"
		;;
	verify-pr-repair-target)
		cmd_verify_pr_repair_target "$@"
		;;
	verify-pr-checkpoint-target)
		cmd_verify_pr_checkpoint_target "$@"
		;;
	claim-pr-checkpoint)
		cmd_claim_pr_checkpoint "$@"
		;;
	claim-automatic-pr-checkpoint)
		cmd_claim_automatic_pr_checkpoint "$@"
		;;
	abort-pr-checkpoint-claim)
		cmd_abort_pr_checkpoint_claim "$@"
		;;
	sweep-pr-checkpoint-claim)
		cmd_sweep_pr_checkpoint_claim "$@"
		;;
	sweep-checkpoint-ledger)
		cmd_sweep_checkpoint_ledger "$@"
		;;
	close-expired-pr-checkpoint-lease)
		cmd_close_expired_pr_checkpoint_lease "$@"
		;;
	transition)
		# Only cmd_claim may supply a handoff-specific comment range.
		cmd_transition "${@:1:6}"
		;;
	help | --help | -h)
		show_help
		;;
	*)
		echo "Error: Unknown command: $command" >&2
		show_help
		return 1
		;;
	esac
}

# Include all library/config sourcing in startup attribution without spawning
# another timer process under host load.
if [[ -n "${AIDEVOPS_DISPATCH_CLAIM_CALL_LOG:-}" ]]; then
	# GH#37883: tag issue-keyed commands; PR-keyed commands stay untagged.
	_dch_startup_context=""
	case "${1:-}" in
	check-and-claim | claim | check | guard-ownership | verify-worker-ownership)
		_dch_stage_context _dch_startup_context "${2:-}" "${3:-}"
		;;
	transition)
		_dch_stage_context _dch_startup_context "${3:-}" "${4:-}"
		;;
	esac
	printf '[dispatch-claim] stage=startup elapsed_s=%s rc=0%s\n' \
		"$((SECONDS - _DCH_STARTUP_SECONDS))" "$_dch_startup_context" >>"$AIDEVOPS_DISPATCH_CLAIM_CALL_LOG"
fi
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	main "$@"
fi
