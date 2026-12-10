#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Interactive Session Scan -- Stale claim detection and PR orphan scanning
# =============================================================================
# Closed-not-merged PR orphan scanning, stamp-based stale claim detection,
# stampless claim discovery, and the scan-stale coordinator.
# Extracted from interactive-session-helper.sh (GH#21320).
#
# Usage: source "${SCRIPT_DIR}/interactive-session-helper-scan.sh"
#
# Dependencies:
#   - shared-constants.sh (_is_process_alive_and_matches, WORKER_PROCESS_PATTERN)
#   - interactive-session-helper-stamp.sh (_isc_list_stampless_interactive_claims)
#   - interactive-session-helper-commands.sh (_isc_cmd_release)
#   - Logging/utility functions from orchestrator (_isc_info, _isc_warn,
#     _isc_gh_reachable, _isc_current_user, _isc_stamp_path)
#   - CLAIM_STAMP_DIR from orchestrator
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_ISC_SCAN_LIB_LOADED:-}" ]] && return 0
_ISC_SCAN_LIB_LOADED=1

# Defensive SCRIPT_DIR fallback
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

# -----------------------------------------------------------------------------
# Internal helpers: closed-not-merged PR orphan scanning
# -----------------------------------------------------------------------------

# Compute a 14-day cutoff epoch.
# Supports GNU date (Linux) and BSD date (macOS).
_isc_compute_cutoff_epoch() {
	local epoch
	epoch=$(date -d '14 days ago' +%s 2>/dev/null ||
		date -v-14d +%s 2>/dev/null ||
		echo 0)
	printf '%s' "$epoch"
	return 0
}

# Fetch closed-not-merged PRs for a repo within the cutoff window.
# $1: slug (owner/repo), $2: cutoff_epoch
# Outputs: one line per PR, fields joined by \x01 (number|closedAt|title|branch|body).
_isc_fetch_filtered_prs() {
	local slug="$1"
	local cutoff_epoch="$2"
	local prs_raw
	prs_raw=$(gh_pr_list --repo "$slug" --state closed --limit 50 \
		--json number,title,headRefName,closedAt,mergedAt,body \
		2>/dev/null || echo "[]")
	[[ "$prs_raw" == "[]" || -z "$prs_raw" ]] && return 0
	# shellcheck disable=SC2016  # $cutoff is a jq argjson var, not a shell expansion
	printf '%s' "$prs_raw" | jq -r \
		--argjson cutoff "$cutoff_epoch" \
		'.[] | select(
			.mergedAt == null and
			.closedAt != null and
			(.closedAt | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) >= $cutoff
		) | [(.number | tostring), .closedAt, .title, (.headRefName // ""), .body] | join("\u0001")' \
		2>/dev/null || true
	return 0
}

# Extract issue numbers referenced by closing keywords in a PR body.
# Reads PR body from stdin. Outputs one issue number per line.
# Keywords matched: Resolves, Closes, Fixes, For (case-insensitive).
_isc_extract_pr_linked_issues() {
	grep -oiE '(resolves|closes|fixes|for) #[0-9]+' |
		grep -oE '[0-9]+' 2>/dev/null || true
	return 0
}

# Determine who closed a PR by checking for the deterministic merge pass marker.
# $1: slug (owner/repo), $2: pr_number
# Outputs: "deterministic merge pass (pulse-merge.sh) — HIGH severity" or "unknown".
_isc_get_pr_closed_by() {
	local slug="$1"
	local pr_number="$2"
	local pulse_match
	pulse_match=$(gh api "repos/${slug}/issues/${pr_number}/comments" \
		--jq '[.[] | select(.body | test("deterministic merge pass|pulse-merge"; "i"))] | length' \
		2>/dev/null || echo "0")
	if [[ "${pulse_match:-0}" -gt 0 ]]; then
		printf 'deterministic merge pass (pulse-merge.sh) — HIGH severity'
	else
		printf 'unknown'
	fi
	return 0
}

# Check whether a PR branch still exists on origin.
# $1: slug (owner/repo), $2: pr_branch (may be empty)
# Outputs: "yes" or "no".
_isc_pr_branch_on_origin() {
	local slug="$1"
	local pr_branch="$2"
	if [[ -z "$pr_branch" ]]; then
		printf 'no'
		return 0
	fi
	if gh api "repos/${slug}/git/refs/heads/${pr_branch}" >/dev/null 2>&1; then
		printf 'yes'
	else
		printf 'no'
	fi
	return 0
}

# Print one orphan PR/issue advisory entry to stdout.
# Args: pr_number issue_num pr_title pr_branch branch_exists closed_by pr_closed_at slug
_isc_print_orphan_pr_entry() {
	local pr_number="$1"
	local issue_num="$2"
	local pr_title="$3"
	local pr_branch="$4"
	local branch_exists="$5"
	local closed_by="$6"
	local pr_closed_at="$7"
	local slug="$8"
	printf '  STALE: PR #%s (closed not merged) → issue #%s still OPEN\n' \
		"$pr_number" "$issue_num"
	printf '    Title:      %s\n' "$pr_title"
	printf '    Branch:     %s (still on origin: %s)\n' \
		"${pr_branch:-unknown}" "$branch_exists"
	printf '    Closed by:  %s\n' "$closed_by"
	printf '    Closed at:  %s\n' "$pr_closed_at"
	printf '    Action:     gh pr reopen %s --repo %s\n' "$pr_number" "$slug"
	printf '\n'
	return 0
}

# -----------------------------------------------------------------------------
# Internal: scan closed-not-merged PRs whose linked issue is still open
# -----------------------------------------------------------------------------
# For each registered non-local repo, including dormant safety scope:
#   1. List PRs closed (not merged) in the last 14 days via gh pr list.
#   2. Extract linked issue numbers from the PR body keywords:
#      Resolves/Closes/Fixes/For #N.
#   3. For each linked issue that is still OPEN, print an advisory.
#
# Does NOT auto-reopen — surfaces for human triage only.
# Exit: 0 always. Prints orphan count to stdout.
_isc_scan_closed_pr_orphans() {
	local repos_json="${HOME}/.config/aidevops/repos.json"
	if [[ ! -f "$repos_json" ]]; then
		printf '0'
		return 0
	fi

	if ! _isc_gh_reachable; then
		_isc_warn "gh not reachable — skipping closed-PR orphan scan"
		printf '0'
		return 0
	fi

	local orphan_count=0
	local cutoff_epoch
	cutoff_epoch=$(_isc_compute_cutoff_epoch)

	local slug
	while IFS= read -r slug; do
		[[ -z "$slug" ]] && continue

		local pr_entries
		pr_entries=$(_isc_fetch_filtered_prs "$slug" "$cutoff_epoch")
		[[ -z "$pr_entries" ]] && continue

		local pr_entry
		while IFS= read -r pr_entry; do
			[[ -z "$pr_entry" ]] && continue

			local pr_number pr_closed_at pr_title pr_branch pr_body
			IFS=$'\x01' read -r pr_number pr_closed_at pr_title pr_branch pr_body <<<"$pr_entry"
			[[ -z "$pr_number" ]] && continue

			local issue_nums=()
			local raw_num
			while IFS= read -r raw_num; do
				[[ -z "$raw_num" ]] && continue
				issue_nums+=("$raw_num")
			done < <(printf '%s\n' "$pr_body" | _isc_extract_pr_linked_issues)

			local issue_num
			for issue_num in "${issue_nums[@]+"${issue_nums[@]}"}"; do
				[[ -z "$issue_num" ]] && continue

				local issue_state
				issue_state=$(gh_issue_view "$issue_num" --repo "$slug" \
					--json state --jq '.state' 2>/dev/null || echo "")
				[[ -z "$issue_state" ]] && continue

				if [[ "$issue_state" == "OPEN" ]]; then
					if [[ $orphan_count -eq 0 ]]; then
						printf '\nClosed-not-merged PRs with still-open linked issues:\n\n'
					fi
					local closed_by branch_exists
					closed_by=$(_isc_get_pr_closed_by "$slug" "$pr_number")
					branch_exists=$(_isc_pr_branch_on_origin "$slug" "$pr_branch")
					_isc_print_orphan_pr_entry \
						"$pr_number" "$issue_num" "$pr_title" "$pr_branch" \
						"$branch_exists" "$closed_by" "$pr_closed_at" "$slug"
					orphan_count=$((orphan_count + 1))
				fi
			done

		done <<<"$pr_entries"

	done < <(jq -r '.initialized_repos[] | select((.local_only // false) == false and .slug != "") | .slug' \
		"$repos_json" 2>/dev/null || true)

	printf '%d' "$orphan_count"
	return 0
}

# -----------------------------------------------------------------------------
# _isc_release_claim_by_stamp_path (t2414) — release a claim given a stamp path.
# -----------------------------------------------------------------------------
# Extracts issue+slug from the stamp JSON and delegates to `_isc_cmd_release`
# which handles stamp deletion and label transition atomically. Used by the
# Phase 1 auto-release path in `_isc_scan_dead_stamps_phase`.
# Fail-open: missing stamp, unparseable JSON, or missing fields → warn+skip.
#
# Args:
#   $1 stamp_path — absolute path to the .json stamp file
#
# Exit: 0 always.
_isc_release_claim_by_stamp_path() {
	local stamp_path="$1"
	local release_reason="${2:-dead-owner}"

	[[ -f "$stamp_path" ]] || return 0

	local r_issue r_slug
	r_issue=$(jq -r '.issue // empty' "$stamp_path" 2>/dev/null || echo "")
	r_slug=$(jq -r '.slug // empty' "$stamp_path" 2>/dev/null || echo "")

	if [[ -z "$r_issue" || -z "$r_slug" ]]; then
		_isc_warn "_isc_release_claim_by_stamp_path: stamp missing issue/slug — deleting: $stamp_path"
		rm -f "$stamp_path" 2>/dev/null || true
		return 0
	fi
	if ! [[ "$r_issue" =~ ^[1-9][0-9]*$ ]] || ! [[ "$r_slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
		_isc_warn "_isc_release_claim_by_stamp_path: invalid issue/slug — preserving: $stamp_path"
		return 0
	fi

	# Delegate to canonical release flow: stamp deletion + label transition.
	# --unassign is mandatory here: auto-release is the dead-stamp recovery
	# path, the runner that owned the claim is gone, so the self-assignment
	# is meaningless and must clear. Without it, the owner self-assignment
	# persists and keeps dispatch blocked per the t1996 invariant even after
	# the label transitions (GH#21057).
	# _isc_cmd_release is idempotent and fail-open on offline gh.
	_isc_cmd_release --unassign --reason "$release_reason" "$r_issue" "$r_slug"
	return 0
}

# Release one stamped claim only when its original same-host owner process is
# no longer alive. This narrow command is safe for scheduled pulse use: unlike
# scan-stale it does not enumerate unrelated repositories or PR orphans.
# Explicit no-auto-dispatch lockdowns and unverifiable metadata fail closed.
_isc_cmd_release_if_dead() {
	local issue="${1:-}"
	local slug="${2:-}"
	if ! [[ "$issue" =~ ^[1-9][0-9]*$ ]] || ! [[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
		_isc_err "usage: interactive-session-helper.sh release-if-dead <issue> <slug>"
		return 2
	fi

	local stamp_path
	stamp_path=$(_isc_stamp_path "$issue" "$slug")
	[[ -f "$stamp_path" ]] || return 1

	local stamp_hostname local_hostname pid stored_hash
	stamp_hostname=$(jq -r '.hostname // empty' "$stamp_path" 2>/dev/null || echo "")
	local_hostname=$(_isc_hostname_or_fallback)
	local cross_host_expired=0
	if [[ -z "$stamp_hostname" ]]; then
		return 1
	fi
	if [[ "$stamp_hostname" != "$local_hostname" ]]; then
		# GH#41326: cross-host stamps with an explicit expired lease_until can
		# transition via expire; active or unparseable remote leases stay closed.
		local lease_until="" lease_epoch="" now_epoch=""
		lease_until=$(jq -r '.lease_until // empty' "$stamp_path" 2>/dev/null || echo "")
		[[ -n "$lease_until" ]] || return 1
		if ! declare -F ownership_iso_to_epoch >/dev/null 2>&1 && [[ -r "${SCRIPT_DIR}/ownership-resolver.sh" ]]; then
			# shellcheck source=ownership-resolver.sh
			source "${SCRIPT_DIR}/ownership-resolver.sh" || true
		fi
		declare -F ownership_iso_to_epoch >/dev/null 2>&1 || return 1
		lease_epoch=$(ownership_iso_to_epoch "$lease_until" 2>/dev/null || echo "")
		now_epoch=$(date -u '+%s')
		[[ "$lease_epoch" =~ ^[0-9]+$ && "$lease_epoch" -le "$now_epoch" ]] || return 1
		cross_host_expired=1
	fi

	local label_rc=0
	local lockdown=0
	_isc_has_label "$issue" "$slug" "no-auto-dispatch" || label_rc=$?
	case "$label_rc" in
	0) lockdown=1 ;;
	2) return 1 ;;
	esac

	if [[ "$cross_host_expired" -eq 0 ]]; then
		pid=$(jq -r '.pid // empty' "$stamp_path" 2>/dev/null || echo "")
		stored_hash=$(jq -r '.owner_argv_hash // empty' "$stamp_path" 2>/dev/null || echo "")
		local stored_start claimed_at
		stored_start=$(jq -r '.owner_start_token // empty' "$stamp_path" 2>/dev/null || echo "")
		claimed_at=$(jq -r '.claimed_at // empty' "$stamp_path" 2>/dev/null || echo "")
		if [[ -n "$pid" ]] && _isc_stamp_owner_alive "$pid" "${WORKER_PROCESS_PATTERN:-}" "$stored_hash" "$stored_start" "$claimed_at"; then
			return 1
		fi
	fi

	if [[ "$lockdown" -eq 1 ]]; then
		# A lockdown on a closed issue protects no dispatch decision (GH#33873):
		# remove only the dead local stamp and leave labels/assignees untouched.
		_isc_issue_is_closed "$issue" "$slug" || return 1
		_isc_info "release-if-dead: removing dead stamp for closed lockdown issue #${issue} in ${slug}"
		rm -f "$stamp_path" 2>/dev/null || true
		return 0
	fi

	if [[ "$cross_host_expired" -eq 1 ]]; then
		_isc_info "release-if-dead: expiring #${issue} in ${slug} after cross-host lease expiry (host=${stamp_hostname})"
		_isc_release_claim_by_stamp_path "$stamp_path" "lease-expired"
		return 0
	fi

	_isc_info "release-if-dead: releasing #${issue} in ${slug} after same-host owner exit"
	_isc_release_claim_by_stamp_path "$stamp_path"
	return 0
}

# scan-stale Phase 1a helper (t2148) — stampless interactive claims.
# -----------------------------------------------------------------------------
# Iterates registered non-local repos from repos.json, calls
# _isc_list_stampless_interactive_claims per slug, prints findings to stdout.
# Extracted from _isc_cmd_scan_stale to keep the coordinator under the
# 100-line function cap enforced by the Complexity Analysis CI gate.
#
# Exit: 0 always.
_isc_scan_stampless_phase() {
	printf '\nScanning for stampless interactive claims (origin:interactive + self-assigned + no stamp)...\n'

	local repos_json_1a="${HOME}/.config/aidevops/repos.json"
	local stampless_count=0

	if [[ ! -f "$repos_json_1a" ]] || ! _isc_gh_reachable; then
		printf 'No stampless interactive claims.\n'
		return 0
	fi

	local runner_user_1a
	runner_user_1a=$(_isc_current_user)
	if [[ -z "$runner_user_1a" ]]; then
		printf 'No stampless interactive claims.\n'
		return 0
	fi

	local slug_1a
	while IFS= read -r slug_1a; do
		[[ -z "$slug_1a" ]] && continue

		local row
		while IFS= read -r row; do
			[[ -z "$row" ]] && continue
			local issue_num updated_at
			issue_num=$(printf '%s' "$row" | jq -r '.number' 2>/dev/null)
			updated_at=$(printf '%s' "$row" | jq -r '.updated_at' 2>/dev/null)
			[[ "$issue_num" =~ ^[0-9]+$ ]] || continue

			if [[ $stampless_count -eq 0 ]]; then
				printf '\nStampless interactive claims (origin:interactive + assigned, no stamp):\n\n'
			fi
			printf '  #%s in %s\n' "$issue_num" "$slug_1a"
			printf '    updated:  %s\n' "${updated_at:-unknown}"
			printf '    release:  gh issue edit %s --repo %s --remove-assignee %s\n' \
				"$issue_num" "$slug_1a" "$runner_user_1a"
			printf '\n'
			stampless_count=$((stampless_count + 1))
		done < <(_isc_list_stampless_interactive_claims "$runner_user_1a" "$slug_1a" 2>/dev/null || true)
	done < <(jq -r '.initialized_repos[] | select((.local_only // false) == false and .slug != "") | .slug' \
		"$repos_json_1a" 2>/dev/null || true)

	if [[ $stampless_count -eq 0 ]]; then
		printf 'No stampless interactive claims.\n'
	else
		printf 'Total: %d stampless claim(s). Unassign to unblock pulse dispatch, or leave for normalize auto-recovery (>24h).\n' "$stampless_count"
	fi

	return 0
}

# scan-stale Phase 1 helper (t2414) — stamp-based stale claim detection.
# -----------------------------------------------------------------------------
# Iterates $CLAIM_STAMP_DIR. For each local-hostname stamp with a verifiably
# dead PID and no recoverable worktree progress: either auto-releases (when
# auto_release_flag==1) or prints a report advisory. Live owners, worktrees with
# progress, lockdown labels, and unverifiable metadata fail closed.
# Extracted from _isc_cmd_scan_stale to keep the coordinator under the
# 100-line function cap (Complexity Analysis CI gate).
#
# Args:
#   $1 auto_release_flag — "1" to auto-release, "0" for report-only
#   $2 stamp_limit       — max stamp files to examine; "0" means unbounded
#
# Exit: 0 always.
_isc_worktree_has_recoverable_progress() {
	local worktree="$1"
	local status_output=""
	local default_ref=""
	local ahead_count=""
	[[ -n "$worktree" && -d "$worktree" ]] || return 1
	status_output=$(git -C "$worktree" status --porcelain 2>/dev/null) || return 2
	[[ -z "$status_output" ]] || return 0
	default_ref=$(git -C "$worktree" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null) || return 2
	[[ -n "$default_ref" ]] || return 2
	ahead_count=$(git -C "$worktree" rev-list --count "${default_ref}..HEAD" 2>/dev/null) || return 2
	[[ "$ahead_count" =~ ^[0-9]+$ ]] || return 2
	[[ "$ahead_count" -gt 0 ]] && return 0
	return 1
}

# Apply the auto-release decision for one dead, progress-free stamp.
# Sets _ISC_DEAD_STAMP_OUTCOME to one of:
#   released         — canonical release (stamp + labels/assignee)
#   closed-reaped    — closed lockdown issue; only the local stamp was removed
#   no-auto-dispatch — open lockdown issue; preserved (fail closed)
#   lookup-failed    — labels unverifiable; preserved (fail closed)
# A lockdown on a closed issue protects no dispatch decision, so its dead stamp
# is removed without changing labels or assignees (GH#33873).
_ISC_DEAD_STAMP_OUTCOME=""
_isc_auto_release_dead_stamp() {
	local stamp="$1"
	local issue="$2"
	local slug="$3"
	local label_rc=0
	_ISC_DEAD_STAMP_OUTCOME="lookup-failed"
	_isc_has_label "$issue" "$slug" "no-auto-dispatch" || label_rc=$?
	[[ "$label_rc" -eq 2 ]] && return 0
	if [[ "$label_rc" -eq 0 ]]; then
		_ISC_DEAD_STAMP_OUTCOME="no-auto-dispatch"
		# _isc_issue_is_closed returns 1 on lookup failure, so an unverifiable
		# state keeps the stamp.
		_isc_issue_is_closed "$issue" "$slug" || return 0
		_isc_info "[scan-stale] removing dead stamp for closed lockdown issue: $(basename "$stamp")"
		rm -f "$stamp" 2>/dev/null || true
		_ISC_DEAD_STAMP_OUTCOME="closed-reaped"
		return 0
	fi
	_isc_info "[scan-stale] auto-releasing dead stamp: $(basename "$stamp")"
	_isc_release_claim_by_stamp_path "$stamp" >/dev/null 2>&1 || true
	_ISC_DEAD_STAMP_OUTCOME="released"
	return 0
}

# Print the Phase 1 auto-release summary. Skipped dead stamps are reported so
# the pulse log never implies there are no stale stamps when every stamp was
# preserved by a fail-closed gate (GH#33873).
_isc_print_auto_release_summary() {
	local released="$1"
	local closed_reaped="$2"
	local skip_lockdown="$3"
	local skip_progress="$4"
	local skip_lookup="$5"
	local skipped=$((skip_lockdown + skip_progress + skip_lookup))
	local skip_detail="no-auto-dispatch=${skip_lockdown}, progress=${skip_progress}, lookup-failed=${skip_lookup}"

	if [[ "$released" -gt 0 ]]; then
		_isc_info "[scan-stale] Phase 1 auto-released $released stamp(s)."
		printf 'Phase 1: auto-released %d dead stamp(s) (PID gone or argv-hash mismatch).\n' "$released"
	fi
	if [[ "$closed_reaped" -gt 0 ]]; then
		printf 'Phase 1: removed %d dead stamp(s) for closed lockdown issues (labels unchanged).\n' "$closed_reaped"
	fi
	if [[ "$skipped" -gt 0 ]]; then
		printf 'No releasable stale claims for %d dead stamp(s) (skipped: %s).\n' "$skipped" "$skip_detail"
	elif [[ "$released" -eq 0 && "$closed_reaped" -eq 0 ]]; then
		printf 'No stale interactive claims.\n'
	fi
	return 0
}

# Examine one stamp with the Phase 1 safety gates. Sets _ISC_STAMP_OUTCOME to:
#   ignored  — invalid metadata, another host, or no owner PID (fail closed)
#   alive    — the owner process still runs
#   progress — the claim worktree holds dirty/ahead or unverifiable work
#   stale    — dead and releasable, report-only mode (fields in _ISC_STAMP_*)
#   or an _ISC_DEAD_STAMP_OUTCOME value when auto-release ran.
_ISC_STAMP_OUTCOME=""
_ISC_STAMP_ISSUE=""
_ISC_STAMP_SLUG=""
_ISC_STAMP_WORKTREE=""
_ISC_STAMP_PID=""
_isc_examine_dead_stamp() {
	local stamp="$1"
	local auto_release_flag="$2"
	local local_host="$3"
	_ISC_STAMP_OUTCOME="ignored"
	local issue slug worktree pid hostname stored_hash
	issue=$(jq -r '.issue // empty' "$stamp" 2>/dev/null || echo "")
	slug=$(jq -r '.slug // empty' "$stamp" 2>/dev/null || echo "")
	worktree=$(jq -r '.worktree_path // empty' "$stamp" 2>/dev/null || echo "")
	pid=$(jq -r '.pid // empty' "$stamp" 2>/dev/null || echo "")
	hostname=$(jq -r '.hostname // empty' "$stamp" 2>/dev/null || echo "")
	[[ "$issue" =~ ^[1-9][0-9]*$ ]] || return 0
	[[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 0
	# Only consider current-hostname stamps — cross-machine stamps
	# can't have their PID verified and must not be surfaced as stale.
	[[ "$hostname" == "$local_host" ]] || return 0
	# Missing owner metadata cannot prove that a claim is abandoned.
	[[ "$pid" =~ ^[0-9]+$ ]] || return 0

	# t2421: command-aware liveness — bare kill -0 lies on macOS PID reuse.
	# Read stored argv hash from stamp for higher precision.
	stored_hash=$(jq -r '.owner_argv_hash // empty' "$stamp" 2>/dev/null || echo "")
	local stored_start claimed_at
	stored_start=$(jq -r '.owner_start_token // empty' "$stamp" 2>/dev/null || echo "")
	claimed_at=$(jq -r '.claimed_at // empty' "$stamp" 2>/dev/null || echo "")
	if _isc_stamp_owner_alive "$pid" "${WORKER_PROCESS_PATTERN:-}" "$stored_hash" "$stored_start" "$claimed_at"; then
		_ISC_STAMP_OUTCOME="alive"
		return 0
	fi

	local progress_rc=0
	_isc_worktree_has_recoverable_progress "$worktree" || progress_rc=$?
	# Dirty/ahead work is a durable recovery checkpoint. Unknown Git
	# state also fails closed rather than releasing possible work.
	if [[ "$progress_rc" -eq 0 || "$progress_rc" -eq 2 ]]; then
		_ISC_STAMP_OUTCOME="progress"
		return 0
	fi

	_ISC_STAMP_ISSUE="$issue"
	_ISC_STAMP_SLUG="$slug"
	_ISC_STAMP_WORKTREE="$worktree"
	_ISC_STAMP_PID="$pid"
	if [[ "$auto_release_flag" == "1" ]]; then
		# Open lockdowns and GitHub lookup failures fail closed.
		_isc_auto_release_dead_stamp "$stamp" "$issue" "$slug"
		_ISC_STAMP_OUTCOME="$_ISC_DEAD_STAMP_OUTCOME"
		return 0
	fi
	_ISC_STAMP_OUTCOME="stale"
	return 0
}

# Rotation cursor for the bounded pulse reaper (GH#37524). A fixed cap over a
# fixed glob order examined the same first N stamps every cycle, so dead claims
# sorting later were never released and kept blocking dispatch. The cursor holds
# the basename of the last stamp a capped cycle examined; the next cycle resumes
# after it and wraps. The dotfile is invisible to the *.json enumerators.
_isc_reap_cursor_path() {
	printf '%s/.reap-cursor\n' "$CLAIM_STAMP_DIR"
	return 0
}

# Print the stored cursor, or nothing when absent or malformed (restart).
_isc_read_reap_cursor() {
	local cursor_file cursor=""
	cursor_file=$(_isc_reap_cursor_path)
	if [[ -f "$cursor_file" ]]; then
		IFS= read -r cursor <"$cursor_file" 2>/dev/null || true
	fi
	[[ "$cursor" =~ ^[A-Za-z0-9_.-]+\.json$ ]] || cursor=""
	printf '%s\n' "$cursor"
	return 0
}

# Persist the resume point after a capped cycle; clear it after a full pass.
# Args: $1 capped (0|1), $2 last examined stamp basename
_isc_write_reap_cursor() {
	local capped="$1"
	local last_examined="$2"
	local cursor_file
	cursor_file=$(_isc_reap_cursor_path)
	if [[ "$capped" != "1" || -z "$last_examined" ]]; then
		rm -f "$cursor_file" 2>/dev/null || true
		return 0
	fi
	local tmp_file="${cursor_file}.tmp.$$"
	if printf '%s\n' "$last_examined" >"$tmp_file" 2>/dev/null; then
		mv -f "$tmp_file" "$cursor_file" 2>/dev/null || rm -f "$tmp_file" 2>/dev/null || true
	fi
	return 0
}

# Print stamp paths, one per line: names after the cursor first, then the
# wrapped remainder. Byte order keeps glob order and [[ > ]] consistent.
_isc_ordered_stamp_paths() {
	local cursor="$1"
	local LC_ALL=C
	local stamp name
	for stamp in "$CLAIM_STAMP_DIR"/*.json; do
		[[ -f "$stamp" ]] || continue
		name="${stamp##*/}"
		if [[ -z "$cursor" || "$name" > "$cursor" ]]; then
			printf '%s\n' "$stamp"
		fi
	done
	[[ -n "$cursor" ]] || return 0
	for stamp in "$CLAIM_STAMP_DIR"/*.json; do
		[[ -f "$stamp" ]] || continue
		name="${stamp##*/}"
		if [[ ! "$name" > "$cursor" ]]; then
			printf '%s\n' "$stamp"
		fi
	done
	return 0
}

_isc_scan_dead_stamps_phase() {
	local auto_release_flag="${1:-0}"
	local stamp_limit="${2:-0}"
	local budget_seconds="${3:-0}"
	[[ "$stamp_limit" =~ ^[0-9]+$ ]] || stamp_limit=0
	[[ "$budget_seconds" =~ ^[0-9]+$ ]] || budget_seconds=0
	local stale_count=0
	local auto_released=0
	local closed_reaped=0
	local skip_lockdown=0 skip_progress=0 skip_lookup=0
	local stamps_examined=0 capped=0 last_examined="" cursor=""
	local phase_start=$SECONDS
	local local_host
	local_host=$(hostname 2>/dev/null || echo "unknown")
	# Only the bounded reaper rotates; unbounded scan-stale never touches it.
	[[ "$stamp_limit" -gt 0 ]] && cursor=$(_isc_read_reap_cursor)

	if [[ -d "$CLAIM_STAMP_DIR" ]]; then
		local stamp
		# fd 3 keeps gh/jq calls in the loop body from consuming the list.
		while IFS= read -r stamp <&3; do
			[[ -f "$stamp" ]] || continue
			if [[ "$stamp_limit" -gt 0 && "$stamps_examined" -ge "$stamp_limit" ]]; then
				capped=1
				break
			fi
			# GH#37565: a release costs several GitHub calls, so a count cap alone
			# let one cycle outlive the normalize stage budget and starve its
			# passes. Stop at the wall-clock budget; overshoot is one stamp.
			if [[ "$budget_seconds" -gt 0 && $((SECONDS - phase_start)) -ge "$budget_seconds" ]]; then
				capped=1
				break
			fi
			stamps_examined=$((stamps_examined + 1))
			last_examined="${stamp##*/}"
			# Persist the resume point before the slow work: a watchdog kill
			# then resumes after this stamp instead of losing the cycle, and a
			# stamp that always hangs cannot pin the rotation.
			[[ "$stamp_limit" -gt 0 ]] && _isc_write_reap_cursor 1 "$last_examined"
			_isc_examine_dead_stamp "$stamp" "$auto_release_flag" "$local_host"
			case "$_ISC_STAMP_OUTCOME" in
			ignored | alive) ;;
			progress) skip_progress=$((skip_progress + 1)) ;;
			released) auto_released=$((auto_released + 1)) ;;
			closed-reaped) closed_reaped=$((closed_reaped + 1)) ;;
			no-auto-dispatch) skip_lockdown=$((skip_lockdown + 1)) ;;
			stale)
				[[ $stale_count -eq 0 ]] && printf 'Stale interactive claims (dead session — PID gone or recycled by unrelated process):\n\n'
				printf '  #%s in %s\n' "$_ISC_STAMP_ISSUE" "$_ISC_STAMP_SLUG"
				printf '    worktree: %s\n' "${_ISC_STAMP_WORKTREE:-unknown}"
				printf '    pid:      %s (dead or argv-hash mismatch)\n' "${_ISC_STAMP_PID:-unknown}"
				printf '    release:  aidevops issue release %s\n' "$_ISC_STAMP_ISSUE"
				printf '\n'
				stale_count=$((stale_count + 1))
				;;
			*) skip_lookup=$((skip_lookup + 1)) ;;
			esac
		done 3< <(_isc_ordered_stamp_paths "$cursor")
	fi
	if [[ "$stamp_limit" -gt 0 ]]; then
		_isc_write_reap_cursor "$capped" "$last_examined"
		[[ "$capped" -eq 1 ]] &&
			printf 'Phase 1: examined %d stamp(s) this cycle; rotation resumes after %s.\n' "$stamps_examined" "$last_examined"
	fi

	if [[ "$auto_release_flag" == "1" ]]; then
		_isc_print_auto_release_summary "$auto_released" "$closed_reaped" \
			"$skip_lockdown" "$skip_progress" "$skip_lookup"
	else
		if [[ $stale_count -eq 0 ]]; then
			printf 'No stale interactive claims.\n'
		else
			# shellcheck disable=SC2016  # backticks are literal text, not command substitution
			printf 'Total: %d stale claim(s). Release via `aidevops issue release <N>` or reclaim by `cd`-ing into the worktree.\n' "$stale_count"
		fi
	fi
	return 0
}

# Reap dead local claim stamps without depending on GitHub issue discovery.
# This is the scheduled-pulse entry point: it reuses the fail-closed Phase 1
# safety gates while bounding each cycle's filesystem and API work.
_isc_cmd_reap_dead_stamps() {
	local stamp_limit="${AIDEVOPS_DEAD_STAMP_REAP_LIMIT:-100}"
	if ! [[ "$stamp_limit" =~ ^[1-9][0-9]*$ ]]; then
		_isc_warn "invalid AIDEVOPS_DEAD_STAMP_REAP_LIMIT=${stamp_limit}; using 100"
		stamp_limit=100
	fi
	# GH#37565: leave most of the normalize stage budget to its passes.
	local budget_seconds="${AIDEVOPS_DEAD_STAMP_REAP_BUDGET_SECONDS:-60}"
	if ! [[ "$budget_seconds" =~ ^[1-9][0-9]*$ ]]; then
		_isc_warn "invalid AIDEVOPS_DEAD_STAMP_REAP_BUDGET_SECONDS=${budget_seconds}; using 60"
		budget_seconds=60
	fi

	_isc_scan_dead_stamps_phase 1 "$stamp_limit" "$budget_seconds"
	return 0
}

# -----------------------------------------------------------------------------
# Subcommand: scan-stale
# -----------------------------------------------------------------------------
# Three-phase stale detection coordinator. Phase 1 (t2414): auto-releases dead
# stamps (PID gone or argv-hash mismatch) when running in an interactive context
# (human TTY or AI agent runtime).
# Phase 1a: report-only (stampless origin:interactive claims).
# Phase 2: report-only (closed-not-merged PR orphans).
#
# Arguments:
#   [--auto-release]    — force Phase 1 auto-release on (overrides env/TTY)
#   [--no-auto-release] — force Phase 1 auto-release off (overrides env/TTY)
#
# Env: AIDEVOPS_SCAN_STALE_AUTO_RELEASE=0|1 — overrides runtime detection.
#
# Auto-release detection priority (t3205):
#   1. Explicit --auto-release / --no-auto-release flag
#   2. AIDEVOPS_SCAN_STALE_AUTO_RELEASE env var (0 or 1)
#   3. TTY (stdin AND stdout are terminals) → ON
#   4. Headless markers (FULL_LOOP_HEADLESS / AIDEVOPS_HEADLESS /
#      OPENCODE_HEADLESS / GITHUB_ACTIONS) → OFF (truly headless wins)
#   5. AI agent runtime markers (OPENCODE_SESSION_ID / OPENCODE_RUN_ID /
#      OPENCODE_PID / CLAUDECODE / CLAUDE_CODE / CLAUDE_SESSION_ID /
#      CLAUDE_CODE_SSE_PORT) → ON (agent driving an interactive user session)
#   6. Conservative default → OFF
#
# The AI-agent branch (5) closes the gap where an OpenCode TUI or Claude Code
# CLI agent drives `scan-stale` at session start (per the t2056 protocol) but
# the agent's bash subprocess is piped from the runtime, so [[ -t 0 && -t 1 ]]
# returns false. Without this branch, agents would re-discover the
# `--auto-release` flag every session as the same dead stamps reappear.
#
# Exit: 0 always.
_isc_cmd_scan_stale() {
	# --- auto-release flag resolution (t2414, t3205) ---
	# Priority: explicit flag > env var > TTY > headless > AI-agent > OFF.
	local auto_release_flag=""
	while [[ $# -gt 0 ]]; do
		local _arg="$1"
		case "$_arg" in
		--auto-release)
			auto_release_flag=1
			shift
			;;
		--no-auto-release)
			auto_release_flag=0
			shift
			;;
		*) shift ;;
		esac
	done
	if [[ -z "$auto_release_flag" && -n "${AIDEVOPS_SCAN_STALE_AUTO_RELEASE:-}" ]]; then
		auto_release_flag="${AIDEVOPS_SCAN_STALE_AUTO_RELEASE}"
	fi
	if [[ -z "$auto_release_flag" ]]; then
		if [[ -t 0 && -t 1 ]]; then
			# Human-driven TTY session.
			auto_release_flag=1
		elif [[ -n "${FULL_LOOP_HEADLESS:-}${AIDEVOPS_HEADLESS:-}${OPENCODE_HEADLESS:-}${GITHUB_ACTIONS:-}" ]]; then
			# Truly headless: pulse worker, CI runner, scheduled job.
			auto_release_flag=0
		elif [[ -n "${OPENCODE_SESSION_ID:-}${OPENCODE_RUN_ID:-}${OPENCODE_PID:-}${CLAUDECODE:-}${CLAUDE_CODE:-}${CLAUDE_SESSION_ID:-}${CLAUDE_CODE_SSE_PORT:-}" ]]; then
			# AI-agent runtime markers: user driving an OpenCode TUI or Claude
			# Code CLI session — agent's bash is piped, no TTY, but the
			# user is present and stale stamps should be auto-released.
			auto_release_flag=1
		else
			# Unknown context — conservative default.
			auto_release_flag=0
		fi
	fi

	# --- Phase 1: stamp-based stale claim detection (extracted for line-cap) ---
	_isc_scan_dead_stamps_phase "$auto_release_flag"

	# --- Phase 1a: stampless origin:interactive claims (t2148) ---
	_isc_scan_stampless_phase

	# --- Phase 2: closed-not-merged PR orphan detection (cross-repo) ---
	printf '\nScanning for closed-not-merged PRs with still-open linked issues...\n'
	local orphan_count
	orphan_count=$(_isc_scan_closed_pr_orphans 2>/dev/null || echo "0")
	if [[ "$orphan_count" -eq 0 ]]; then
		printf 'No closed-not-merged PR orphans found.\n'
	else
		printf 'Total: %d closed-not-merged PR orphan(s). Review the above — do NOT auto-reopen without verifying the close was unintentional.\n' "$orphan_count"
	fi
	return 0
}
