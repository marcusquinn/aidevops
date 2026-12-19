#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2034,SC2089,SC2090
# =============================================================================
# shared-constants-ownership.sh -- Ops markers, brief holds, status release, process ownership
# =============================================================================
# Extracted verbatim from shared-constants.sh (GH#20018); sourced by it.
# Part of aidevops framework: https://aidevops.sh

[[ -n "${_SHARED_CONSTANTS_OWNERSHIP_LOADED:-}" ]] && return 0
_SHARED_CONSTANTS_OWNERSHIP_LOADED=1

# Machine-readable provenance for automated issue comments. Kind is an
# identifier, never free-form issue content; callers prepend this to the body.
aidevops_ops_marker() {
	local kind="$1"
	[[ "$kind" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || return 1
	printf '<!-- aidevops:ops kind=%s -->\n' "$kind"
	return 0
}

# A brief hold belongs to the exact body that produced it, not merely to a
# status label. Only collaborator-authored comments can assert the marker.
# Returns 0 for a matching hold, 1 for no matching hold, 2 for bad evidence.
issue_has_active_brief_hold() {
	local comments_json="$1"
	local issue_body="$2"
	local body_hash="" verdict=""
	if command -v shasum >/dev/null 2>&1; then
		body_hash=$(printf '%s' "$issue_body" | shasum -a 256 | cut -c1-24) || return 2
	else
		body_hash=$(printf '%s' "$issue_body" | sha256sum | cut -c1-24) || return 2
	fi
	[[ "$body_hash" =~ ^[a-f0-9]{24}$ ]] || return 2
	verdict=$(printf '%s' "$comments_json" | jq -r --arg marker "<!-- aidevops:brief-hold reason=missing_files_scope body=${body_hash} -->" '
		arrays
		| (if ([.[0]? | arrays] | length) > 0 then add else . end)
		| if any(.[]?; ((.author_association // "") | IN("OWNER", "MEMBER", "COLLABORATOR"))
			and ((.body // "") | contains($marker))) then "held" else "absent" end
	' 2>/dev/null) || return 2
	case "$verdict" in
	held) return 0 ;;
	absent) return 1 ;;
	esac
	return 2
}

# Use before an automated blocked → available transition. An unreadable body
# or comment history must not silently release a hold.
issue_brief_hold_blocks_auto_release() {
	local issue_num="$1"
	local repo_slug="$2"
	local issue_json="" comments_json="" issue_body="" held_rc=0
	issue_json=$(gh api "repos/${repo_slug}/issues/${issue_num}" 2>/dev/null) || return 0
	# Avoid a comments lookup on ordinary issues that are not blocked.
	if ! printf '%s' "$issue_json" | jq -e '[.labels[]?.name] | index("status:blocked") != null' >/dev/null 2>&1; then
		return 1
	fi
	issue_body=$(printf '%s' "$issue_json" | jq -r '.body // ""') || return 0
	comments_json=$(gh api "repos/${repo_slug}/issues/${issue_num}/comments?per_page=100" --paginate --slurp 2>/dev/null) || return 0
	issue_has_active_brief_hold "$comments_json" "$issue_body" || held_rc=$?
	[[ "$held_rc" -ne 1 ]]
}


#######################################
# Project an authoritative lifecycle label on dispatch claim release (t2420).
#
# The current exact linked-PR state selects the projection: no linked PR is
# available, an open draft is blocked, an open non-draft PR is in-review, and
# an open PR with requested changes is available for repair, and a merged PR
# is done only after the issue is closed. Unreadable or ambiguous metadata
# is a no-write error; an open blocked issue retains its blocker.
#
# Args:
#   $1 — issue number
#   $2 — repo slug (owner/repo)
#   $3 — worker login to remove as assignee (optional; empty = no assignee change)
#   $4 — open-draft projection (optional; "blocked" default, or "available"
#        for runner-local releases that a capable runner continues, GH#34758)
#
# Returns:
#   0 on success, including idempotent no-ops
#   1 on gh failure (logged by gh to stderr; suppressed here)
#
# Example:
#   clear_active_status_on_release 20026 marcusquinn/aidevops "$(whoami)"
#######################################
clear_active_status_on_release() {
	local issue_num="$1"
	local repo_slug="$2"
	local worker_login="${3:-}"
	local draft_projection="${4:-blocked}"

	if [[ -z "$issue_num" || -z "$repo_slug" ]]; then
		return 0
	fi
	[[ "$draft_projection" == available ]] || draft_projection="blocked"

	# The release event alone does not identify a review-ready PR. Read the
	# current linked PR state before writing: drafts project as blocked partial
	# work, while non-draft OPEN PRs without requested changes project as
	# in-review. A failed or ambiguous read preserves the prior projection.
	local linked_prs_json="" projection="" done_status="done"
	local -a release_args=()
	[[ -z "$worker_login" ]] || release_args+=(--remove-assignee "$worker_login")
	linked_prs_json=$(gh pr list --repo "$repo_slug" --state all \
		--search "#${issue_num} in:body" \
		--json number,state,isDraft,reviewDecision,body --limit 20 2>/dev/null) || return 1
	projection=$(printf '%s' "$linked_prs_json" | jq -r --arg num "$issue_num" --arg draft "$draft_projection" '
		def available: "available";
		[.[] | select((.body // "") | test("(close[ds]?|fix(es|ed)?|resolve[ds]?)[[:space:]]*#" + $num + "\\b"; "i"))]
		| if length == 0 then available
		elif ([.[] | select(.state == "OPEN")] | length) != 0 and
			([.[] | select(.state == "OPEN")] | length) != 1 then "ambiguous"
		elif any(.state == "OPEN" and .isDraft == true) then $draft
		elif any(.state == "OPEN" and .reviewDecision == "CHANGES_REQUESTED") then available
		elif any(.state == "OPEN" and .isDraft == false) then "in-review"
		elif any(.state == "MERGED") then "done"
		else available end
	' 2>/dev/null) || return 1
	# GH#33374: a merged checkpoint (or a reopened issue) is not completion.
	# Bound every projection to live issue state, not the release reason.
	local issue_json="" issue_state=""
	issue_json=$(gh api "repos/${repo_slug}/issues/${issue_num}" 2>/dev/null) || return 1
	issue_state=$(printf '%s' "$issue_json" | jq -er '
		select((.labels | type) == "array") | .state | ascii_downcase
		| select(. == "open" or . == "closed")' 2>/dev/null) || return 1
	if [[ "$issue_state" == "closed" ]]; then
		projection="$done_status"
	elif printf '%s' "$issue_json" | jq -e 'any(.labels[]; .name == "status:blocked")' >/dev/null 2>&1; then
		if issue_brief_hold_blocks_auto_release "$issue_num" "$repo_slug"; then
			return 0
		fi
		projection="blocked"
	elif [[ "$projection" == "$done_status" ]]; then
		projection="available"
	fi
	case "$projection" in
	available)
		if issue_brief_hold_blocks_auto_release "$issue_num" "$repo_slug"; then
			printf 'clear_active_status_on_release: preserving brief hold on #%s in %s\n' "$issue_num" "$repo_slug" >&2
			return 0
		fi
		set_issue_status "$issue_num" "$repo_slug" available \
			${release_args[@]+"${release_args[@]}"} >/dev/null 2>&1
		;;
	blocked)
		set_issue_status "$issue_num" "$repo_slug" blocked \
			${release_args[@]+"${release_args[@]}"} >/dev/null 2>&1
		;;
	in-review)
		set_issue_status "$issue_num" "$repo_slug" in-review >/dev/null 2>&1
		;;
	done)
		set_issue_status "$issue_num" "$repo_slug" "$done_status" >/dev/null 2>&1
		;;
	*) return 1 ;;
	esac
	return $?
}

# =============================================================================
# TODO.md Serialized Commit+Push -- extracted module
# =============================================================================
# Functions: todo_commit_push (public), _todo_acquire_lock,
#            _todo_release_lock, _todo_commit_push_inner.
# Constants: TODO_LOCK_DIR, TODO_LOCK_PATH, TODO_MAX_RETRIES,
#            TODO_LOCK_TIMEOUT, TODO_STALE_LOCK_AGE (all readonly).
# Provides atomic mkdir-based locking + pull-rebase-retry for TODO.md and
# adjacent planning files (todo/). Prevents race conditions when multiple
# actors (supervisor, interactive sessions) push to TODO.md on main
# simultaneously. Workers must NOT call todo_commit_push directly — they
# report status via exit code/log/mailbox; the supervisor handles all
# TODO.md updates.
# Extracted to shared-todo-commit.sh (t2441, GH#20094) to keep this file
# below the file-size-debt ratchet (1500 lines). Mirrors the Phase 1
# (shared-feature-toggles.sh, t2427/PR #20063) and Phase 2
# (shared-model-tier.sh, t2440/PR #20092) split precedents. See
# shared-todo-commit.sh for full documentation.

_SC_SELF="${BASH_SOURCE[0]:-${0:-}}"
# shellcheck source=./shared-todo-commit.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via _SC_SELF
_source_shared_module_with_retry "${_SC_SELF%/*}/shared-todo-commit.sh"

# Managed session/worker temporary workspace.
# shellcheck source=./shared-temp-workspace.sh
_source_shared_module_with_retry "${_SC_SELF%/*}/shared-temp-workspace.sh"

# Pasteable `sudo aidevops approve` prefix for Linux secure_path (GH#39027).
# shellcheck source=./shared-approval-cli.sh
_source_shared_module_with_retry "${_SC_SELF%/*}/shared-approval-cli.sh"

# =============================================================================
# Worktree Ownership Registry (t189) — extracted module
# =============================================================================
# Functions: register_worktree, claim_worktree_ownership, unregister_worktree,
#            check_worktree_owner, is_worktree_owned_by_others, prune_worktree_registry
# Extracted to shared-worktree-registry.sh to keep this file < 2000 lines.
# See shared-worktree-registry.sh for full documentation.
#
# SQLite Backup-Before-Modify Pattern (t188) — extracted module
# Functions: backup_sqlite_db, verify_sqlite_backup, rollback_sqlite_db,
#            cleanup_sqlite_backups, verify_migration_rowcounts
# Extracted to shared-sqlite-backup.sh to keep this file < 2000 lines.
# See shared-sqlite-backup.sh for full documentation.

_SC_SELF="${BASH_SOURCE[0]:-${0:-}}"
# shellcheck source=/dev/null
[[ -r "${_SC_SELF%/*}/shared-worktree-registry.sh" ]] && source "${_SC_SELF%/*}/shared-worktree-registry.sh"
# shellcheck source=/dev/null
[[ -r "${_SC_SELF%/*}/shared-sqlite-backup.sh" ]] && source "${_SC_SELF%/*}/shared-sqlite-backup.sh"

# =============================================================================
# Export all constants for use in other scripts
# =============================================================================

# =============================================================================
# PID Liveness — command-aware process checks (t2421, GH#20027)
# =============================================================================
# Bare `kill -0 <PID>` lies when macOS recycles PIDs (wraps at 99999).
# These helpers verify the PID is alive AND its command matches what we expect.
#
# Constants: WORKER_PROCESS_PATTERN, PULSE_PROCESS_PATTERN, FRAMEWORK_PROCESS_PATTERN
# Functions: _process_start_token, _compute_argv_hash, _is_process_alive_and_matches
# =============================================================================

# Expected command patterns for PID-owner verification.
# Used by _is_process_alive_and_matches to distinguish real workers from
# PID-reuse impostors (e.g., "Brave Browser Helper (Renderer)").
# ps command= includes arguments. Anchor Antigravity to the executable, not
# a browser argument, and accept language_server only inside its installation.
_default_worker_pattern='opencode|claude|Claude|^([^[:space:]]*/)?(agy|antigravity|Antigravity)(([.]app)?/([^[:space:]]+/)?language_server)?([[:space:]]|$)'
[[ -z "${WORKER_PROCESS_PATTERN+x}" ]] && WORKER_PROCESS_PATTERN="$_default_worker_pattern"
[[ -z "${PULSE_PROCESS_PATTERN+x}" ]] && PULSE_PROCESS_PATTERN='pulse-wrapper'
[[ -z "${FRAMEWORK_PROCESS_PATTERN+x}" ]] && FRAMEWORK_PROCESS_PATTERN="${_default_worker_pattern}|pulse|aidevops|headless-runtime"
unset _default_worker_pattern

#######################################
# Return a stable process-start token for PID-reuse-resistant ownership checks.
# Uses Linux /proc start ticks when available and portable ps output elsewhere.
# Args: $1 = PID
# Outputs: process-start token on stdout.
# Returns: 0 on success, 1 on failure.
#######################################
_process_start_token() {
	local pid="$1"
	local stat_content=""
	local stat_after_comm=""
	local start_token=""
	[[ "$pid" =~ ^[0-9]+$ ]] || return 1
	if [[ -r "/proc/${pid}/stat" ]]; then
		stat_content=$(<"/proc/${pid}/stat") || stat_content=""
		[[ -n "$stat_content" ]] || return 1
		stat_after_comm="${stat_content##*) }"
		start_token=$(printf '%s\n' "$stat_after_comm" | awk '{print $20}') || start_token=""
	else
		start_token=$(LC_ALL=C ps -p "$pid" -o lstart= 2>/dev/null | tr -s ' ') || start_token=""
		start_token="${start_token#"${start_token%%[![:space:]]*}"}"
		start_token="${start_token%"${start_token##*[![:space:]]}"}"
	fi
	[[ -n "$start_token" ]] || return 1
	printf '%s\n' "$start_token"
	return 0
}

#######################################
# Compute a short hash of a process's command line.
# Portable across macOS (shasum) and Linux (sha256sum).
# Args: $1 = PID (defaults to $$)
# Outputs: 12-char hex hash on stdout, or empty string on failure.
# Returns: 0 on success, 1 on failure.
#######################################
_compute_argv_hash() {
	local pid="${1:-$$}"
	local cmd
	cmd=$(ps -p "$pid" -o command= 2>/dev/null) || return 1
	[[ -z "$cmd" ]] && return 1
	local hash
	if command -v shasum >/dev/null 2>&1; then
		hash=$(printf '%s' "$cmd" | shasum -a 256 2>/dev/null | cut -c1-12)
	elif command -v sha256sum >/dev/null 2>&1; then
		hash=$(printf '%s' "$cmd" | sha256sum 2>/dev/null | cut -c1-12)
	else
		# Fallback: no hash tool available, return empty (callers skip hash check)
		return 1
	fi
	[[ -n "$hash" ]] && printf '%s' "$hash" && return 0
	return 1
}

#######################################
# Check that a PID is alive AND its command matches expected pattern.
# Replaces bare `kill -0` checks that are vulnerable to PID reuse on macOS.
#
# Args:
#   $1 = PID to check
#   $2 = regex pattern (e.g., "opencode|claude"). If empty, falls back to
#        bare kill -0 (backward-compatible for callers that don't know
#        the expected command).
#   $3 = (optional) stored argv hash. If provided and non-empty, the
#        current process command hash must match. This catches PID reuse
#        even when the new process name happens to match the pattern
#        (e.g., two different claude sessions).
#   $4 = (optional) stored process-start token. If provided and non-empty,
#        the current process start token must match exactly.
#
# Returns: 0 if alive and matches, 1 otherwise.
#######################################
_is_process_alive_and_matches() {
	local pid="$1"
	local pattern="${2:-}"
	local stored_hash="${3:-}"
	local stored_start="${4:-}"

	# Basic validation
	[[ -z "$pid" ]] && return 1
	[[ "$pid" == "0" ]] && return 1
	[[ "$pid" =~ ^[0-9]+$ ]] || return 1

	# Step 1: is the PID alive at all?
	kill -0 "$pid" 2>/dev/null || return 1

	# Step 2: does the command match the expected pattern?
	if [[ -n "$pattern" ]]; then
		local cmd
		cmd=$(ps -p "$pid" -o command= 2>/dev/null) || return 1
		[[ -z "$cmd" ]] && return 1
		grep -qE "$pattern" <<<"$cmd" || return 1
	fi

	# Step 3: if a stored hash was provided, verify it matches
	if [[ -n "$stored_hash" ]]; then
		local current_hash
		current_hash=$(_compute_argv_hash "$pid") || current_hash=""
		if [[ -n "$current_hash" ]]; then
			[[ "$stored_hash" == "$current_hash" ]] || return 1
		fi
	fi

	# Step 4: a stored process-start token must always match exactly.
	if [[ -n "$stored_start" ]]; then
		local current_start
		current_start=$(_process_start_token "$pid") || return 1
		[[ "$stored_start" == "$current_start" ]] || return 1
	fi

	return 0
}
