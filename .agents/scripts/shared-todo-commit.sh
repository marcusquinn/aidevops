#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Shared TODO.md Serialized Commit+Push (extracted from shared-constants.sh)
# =============================================================================
# Atomic-locked, pull-rebase-retry commit+push for TODO.md and adjacent
# planning files (todo/). Extracted from shared-constants.sh (t2441, GH#20094)
# to keep that file below the file-size-debt ratchet (1500 lines). Mirrors the
# Phase 1 (shared-feature-toggles.sh, t2427/PR #20063) and Phase 2
# (shared-model-tier.sh, t2440/PR #20092) split precedents.
#
# Prevents race conditions when multiple actors (supervisor, interactive
# sessions) push to TODO.md on main simultaneously. Workers (headless dispatch
# runners) must NOT call this function or edit TODO.md directly — they report
# status via exit code/log/mailbox; the supervisor handles all TODO.md updates.
#
# Public API (backward-compatible — single non-test caller is
# planning-commit-helper.sh, which sources shared-constants.sh and gets this
# function transitively):
#   - todo_commit_push <repo_path> <commit_message> [files]
#                                     — acquires lock, calls inner with
#                                       pull-rebase-retry, releases lock on
#                                       EXIT. `files` defaults to
#                                       "TODO.md todo/". Returns 0 on success
#                                       or 1 on failure after retries.
#
# Internal helpers:
#   - _todo_acquire_lock <log_target>  — portable atomic lock via mkdir,
#                                        with stale-lock detection (PID +
#                                        age safety net). Returns 0 on
#                                        acquired, 1 on timeout.
#   - _todo_release_lock              — removes the lock dir.
#   - _todo_commit_push_inner         — pull-rebase-retry loop bounded by
#                                        TODO_MAX_RETRIES.
#
# Tunable constants (readonly):
#   - TODO_LOCK_DIR              — ${HOME}/.aidevops/locks, or a user-scoped
#                                  /tmp fallback when HOME is unset
#   - TODO_LOCK_PATH             — ${TODO_LOCK_DIR}/todo-md.lock
#   - TODO_MAX_RETRIES           — 3
#   - TODO_LOCK_TIMEOUT          — 30 (seconds to wait for lock acquisition)
#   - TODO_STALE_LOCK_AGE        — 120 (seconds before age-based reclaim)
#   - AIDEVOPS_PLANNING_FORCE_PR_FALLBACK=1
#                                 — force the protected-default planning PR
#                                   path (test/operator override).
#   - AIDEVOPS_PLANNING_PR_REPO_SLUG=owner/repo
#                                 — override GitHub slug detection for PRs.
#
# Usage: source "${SCRIPT_DIR}/shared-todo-commit.sh"
#        # Sourced from shared-constants.sh — rarely sourced directly.
#
# Dependencies:
#   - git (must be on PATH).
#   - bash 4+ (uses `${var:-default}` and trap EXIT).
#   - portable-stat.sh (cross-platform stat via shared-constants.sh).
#   - $AIDEVOPS_LOG_FILE (optional — log target for lock + retry diagnostics;
#     defaults to /dev/null).
#
# NOTE: This file is sourced BY shared-constants.sh, so all print_* and other
# utility functions from shared-constants.sh are already in scope at load time.
# If sourcing this file standalone (e.g. in tests), source shared-constants.sh
# first — this library does not call any print_* helpers directly.
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_SHARED_TODO_COMMIT_LOADED:-}" ]] && return 0
_SHARED_TODO_COMMIT_LOADED=1

# =============================================================================
# TODO.md Serialized Commit+Push
# =============================================================================
# Provides atomic locking and pull-rebase-retry for TODO.md operations.
# Prevents race conditions when multiple actors (supervisor, interactive sessions)
# push to TODO.md on main simultaneously.
#
# Workers (headless dispatch runners) must NOT call this function or edit TODO.md
# directly. They report status via exit code/log/mailbox; the supervisor handles
# all TODO.md updates.
#
# Usage:
#   todo_commit_push "repo_path" "commit message"
#   todo_commit_push "repo_path" "commit message" "TODO.md todo/"  # custom paths
#
# Returns 0 on success, 1 on failure after retries.

# Guard against re-declaration when shared-constants.sh is sourced more than once
# in a process (the readonly statement would otherwise abort the second source).
if [[ -z "${TODO_LOCK_DIR:-}" ]]; then
	readonly TODO_LOCK_DIR="${HOME:-/tmp/aidevops-${USER:-uid-${UID:-shared}}}/.aidevops/locks"
	readonly TODO_LOCK_PATH="${TODO_LOCK_DIR}/todo-md.lock"
	readonly TODO_MAX_RETRIES=3
	readonly TODO_LOCK_TIMEOUT=30
	readonly TODO_STALE_LOCK_AGE=120
	readonly TODO_COMMIT_RESULT_NOOP="noop"
	readonly TODO_COMMIT_RESULT_DIRECT="direct"
	readonly TODO_COMMIT_RESULT_PR="pr"
fi
if [[ -z "${TODO_COMMIT_RESULT_NOOP:-}" ]]; then
	readonly TODO_COMMIT_RESULT_NOOP="noop"
	readonly TODO_COMMIT_RESULT_DIRECT="direct"
	readonly TODO_COMMIT_RESULT_PR="pr"
fi

# True when todo_commit_push has no log file: AIDEVOPS_LOG_FILE is unset or
# empty, so the log target fell back to the null device. An explicit
# AIDEVOPS_LOG_FILE=/dev/null is a configured opt-out and stays quiet (GH#40791).
_todo_log_discarded() {
	local log_target="$1"
	if [[ -z "${AIDEVOPS_LOG_FILE:-}" && "$log_target" == "/dev/null" ]]; then
		return 0
	fi
	return 1
}

# Record why publication stopped. todo_commit_push logs to AIDEVOPS_LOG_FILE,
# or /dev/null when it is unset; without a log file the reason also goes to
# stderr so interactive callers learn why publication failed (GH#40791).
_todo_report_failure() {
	local log_target="$1"
	local message="$2"
	printf '%s\n' "$message" >>"$log_target"
	if _todo_log_discarded "$log_target"; then
		printf '%s\n' "$message" >&2
	fi
	return 0
}

# good stuff — portable atomic lock using mkdir (works on macOS + Linux).
# mkdir is atomic on all POSIX systems -- only one process succeeds.
_todo_acquire_lock() {
	local log_target="${1:-/dev/null}"
	local waited=0

	while [[ $waited -lt $TODO_LOCK_TIMEOUT ]]; do
		if mkdir "$TODO_LOCK_PATH" 2>/dev/null; then
			echo $$ >"$TODO_LOCK_PATH/pid"
			return 0
		fi

		# Check for stale lock (owner process died)
		if [[ -f "$TODO_LOCK_PATH/pid" ]]; then
			local lock_pid
			lock_pid=$(cat "$TODO_LOCK_PATH/pid" 2>/dev/null || echo "")
			# t2421: command-aware liveness — bare kill -0 lies on macOS PID reuse
			if [[ -n "$lock_pid" ]] && ! _is_process_alive_and_matches "$lock_pid" "${FRAMEWORK_PROCESS_PATTERN:-}"; then
				echo "[todo_lock] Removing stale lock (PID $lock_pid dead or reused, t2421)" >>"$log_target"
				rm -rf "$TODO_LOCK_PATH"
				continue
			fi
		fi

		# Check lock age (safety net for orphaned locks)
		if [[ -d "$TODO_LOCK_PATH" ]]; then
			local lock_age
			lock_age=$(($(date +%s) - $(_file_mtime_epoch "$TODO_LOCK_PATH")))
			if [[ $lock_age -gt $TODO_STALE_LOCK_AGE ]]; then
				echo "[todo_lock] Removing stale lock (age ${lock_age}s > ${TODO_STALE_LOCK_AGE}s)" >>"$log_target"
				rm -rf "$TODO_LOCK_PATH"
				continue
			fi
		fi

		sleep 1
		waited=$((waited + 1))
	done

	_todo_report_failure "$log_target" "[todo_lock] Failed to acquire lock after ${TODO_LOCK_TIMEOUT}s"
	return 1
}

_todo_release_lock() {
	rm -rf "$TODO_LOCK_PATH"
	return 0
}

_todo_current_branch() {
	local repo_path="$1"
	local current_branch=""
	current_branch=$(git -C "$repo_path" branch --show-current 2>/dev/null) || current_branch=""
	printf '%s\n' "$current_branch"
	return 0
}

_todo_default_branch() {
	local repo_path="$1"
	local default_branch=""
	default_branch=$(git -C "$repo_path" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's|refs/remotes/origin/||') || default_branch=""
	if [[ -z "$default_branch" ]]; then
		default_branch=$(git -C "$repo_path" remote show origin 2>/dev/null | sed -n 's/.*HEAD branch: //p' | sed -n '1p') || default_branch=""
	fi
	if [[ -z "$default_branch" ]]; then
		if git -C "$repo_path" rev-parse --verify --quiet main >/dev/null 2>&1; then
			default_branch="main"
		elif git -C "$repo_path" rev-parse --verify --quiet master >/dev/null 2>&1; then
			default_branch="master"
		else
			default_branch=$(_todo_current_branch "$repo_path")
		fi
	fi
	printf '%s\n' "$default_branch"
	return 0
}

_todo_origin_slug() {
	local repo_path="$1"
	local override_slug="${AIDEVOPS_PLANNING_PR_REPO_SLUG:-}"
	if [[ -n "$override_slug" ]]; then
		printf '%s\n' "$override_slug"
		return 0
	fi

	local remote_url=""
	remote_url=$(git -C "$repo_path" remote get-url origin 2>/dev/null) || remote_url=""
	[[ -n "$remote_url" ]] || return 1

	local slug="$remote_url"
	case "$remote_url" in
	git@github.com:*) slug="${remote_url#git@github.com:}" ;;
	ssh://git@github.com/*) slug="${remote_url#ssh://git@github.com/}" ;;
	https://github.com/*) slug="${remote_url#https://github.com/}" ;;
	http://github.com/*) slug="${remote_url#http://github.com/}" ;;
	*) return 1 ;;
	esac
	slug="${slug%.git}"
	case "$slug" in
	*/*) printf '%s\n' "$slug" ;;
	*) return 1 ;;
	esac
	return 0
}

_todo_branch_requires_planning_pr() {
	local repo_path="$1"
	local branch_name="$2"
	local slug=""

	if [[ "${AIDEVOPS_PLANNING_FORCE_PR_FALLBACK:-0}" == "1" ]]; then
		return 0
	fi
	[[ -n "$branch_name" ]] || return 1
	# Not a GitHub origin: no GitHub protection can apply.
	slug=$(_todo_origin_slug "$repo_path") || return 1
	# Fail closed (GH#40844): from here the branch is treated as protected
	# unless GitHub positively reports neither legacy protection nor rules.
	command -v gh >/dev/null 2>&1 || return 0

	local legacy_out="" rules_count=""
	if legacy_out=$(gh api "repos/${slug}/branches/${branch_name}/protection" 2>&1); then
		return 0
	fi
	case "$legacy_out" in
	*"Branch not protected"*) ;; # definitive: no legacy protection
	*) return 0 ;;               # API error/unknown: cannot establish
	esac
	# Effective rulesets (including bypassable ones) also gate direct pushes.
	if ! rules_count=$(gh api "repos/${slug}/rules/branches/${branch_name}" --jq 'length' 2>/dev/null); then
		return 0
	fi
	if [[ "$rules_count" == "0" ]]; then
		return 1
	fi
	return 0
}

_todo_slugify_ref_fragment() {
	local raw_text="$1"
	local slug=""
	slug=$(printf '%s' "$raw_text" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//' | cut -c1-48)
	[[ -n "$slug" ]] || slug="planning-files"
	printf '%s\n' "$slug"
	return 0
}

_todo_safe_planning_path() {
	local rel_path="$1"
	case "$rel_path" in
	TODO.md | todo/*) return 0 ;;
	*) return 1 ;;
	esac
}

_todo_changed_planning_files() {
	local repo_path="$1"
	local files="$2"
	# --no-renames: a staged rename yields its source delete plus its destination
	# add, so the planning worktree deletes the source (GH#37002).
	{
		# shellcheck disable=SC2086 # files is the legacy space-delimited API.
		git -C "$repo_path" diff --no-renames --name-only HEAD -- $files 2>/dev/null || true
		# shellcheck disable=SC2086 # files is the legacy space-delimited API.
		git -C "$repo_path" diff --no-renames --name-only --cached -- $files 2>/dev/null || true
		# shellcheck disable=SC2086 # files is the legacy space-delimited API.
		git -C "$repo_path" ls-files --others --exclude-standard -- $files 2>/dev/null || true
	} | sort -u | grep -E '^(TODO\.md|todo/)' || true
	return 0
}

# Strip zero padding from every t<digits>(.<digits>)* token (t038.021 -> t38.21).
# Applied to both sides of a comparison, so only padding differences cancel.
_TODO_UNPAD_TASK_IDS_AWK='
function unpad_task_ids(s,   out, token, parts, count, index_, segment, rebuilt) {
	out = ""
	while (match(s, /t[0-9]+(\.[0-9]+)*/)) {
		token = substr(s, RSTART + 1, RLENGTH - 1)
		count = split(token, parts, ".")
		rebuilt = ""
		for (index_ = 1; index_ <= count; index_++) {
			segment = parts[index_]
			sub(/^0+/, "", segment)
			if (segment == "") segment = "0"
			rebuilt = rebuilt (index_ > 1 ? "." : "") segment
		}
		out = out substr(s, 1, RSTART - 1) "t" rebuilt
		s = substr(s, RSTART + RLENGTH)
	}
	return out s
}'

# Task IDs of added/changed live TODO.md task rows. A row whose only change is
# the zero padding of task IDs (task-id-normalize-helper.sh output) is metadata,
# not a task publication, and is omitted (GH#37002). Any other difference —
# checkbox, ref, text — keeps the row in the manifest. Both t-numbered rows and
# GitHub-numbered rows (GH#NNN) are detected from live lines only (excluding
# HTML comments and fenced code blocks, GH#43981).
_todo_changed_task_row_ids() {
	local repo_path="$1"
	[[ -f "${repo_path}/TODO.md" ]] || return 0
	{
		if git -C "$repo_path" cat-file -e HEAD:TODO.md 2>/dev/null; then
			git -C "$repo_path" show HEAD:TODO.md 2>/dev/null | _todo_live_lines
		fi
		printf '\034__AIDEVOPS_TODO_DIFF_SEP__\n'
		_todo_live_lines "${repo_path}/TODO.md"
	} | awk "${_TODO_UNPAD_TASK_IDS_AWK}"'
		$0 == "\034__AIDEVOPS_TODO_DIFF_SEP__" { seen_sep = 1; next }
		!seen_sep {
			old_rows[unpad_task_ids($0)]++
			next
		}
		{
			line = $0
			normalized = unpad_task_ids(line)
			# Same row modulo ID padding: one old row pairs with one new row.
			if (old_rows[normalized] > 0) {
				old_rows[normalized]--
				next
			}
			if (!match(line, /^[[:space:]]*- \[[^]]\][[:space:]]+(t[1-9][0-9]*(\.[1-9][0-9]*)*|GH#[0-9]+(\.[0-9]+)*)([[:space:]]|$)/)) next
			id = substr(line, RSTART, RLENGTH)
			sub(/^[[:space:]]*- \[[^]]\][[:space:]]+/, "", id)
			sub(/[[:space:]]+$/, "", id)
			print id
		}'
	return 0
}

# True when brief <rel_path> is a byte-identical rename of a padded brief
# that this change deletes (todo/tasks/t038.21-brief.md -> t38.21-brief.md).
_todo_brief_is_padding_rename() {
	local repo_path="$1"
	local rel_path="$2"
	local changed_files="$3"
	local candidate="" candidate_id="" task_id="" target_blob="" source_blob=""
	task_id="${rel_path##*/}"
	task_id="${task_id%-brief.md}"
	[[ -f "${repo_path}/${rel_path}" ]] || return 1
	target_blob=$(git -C "$repo_path" hash-object -- "$rel_path" 2>/dev/null) || return 1
	while IFS= read -r candidate; do
		[[ "$candidate" == todo/tasks/t*-brief.md && "$candidate" != "$rel_path" ]] || continue
		[[ ! -e "${repo_path}/${candidate}" ]] || continue
		candidate_id="${candidate##*/}"
		candidate_id="${candidate_id%-brief.md}"
		[[ "$(printf '%s\n' "$candidate_id" | awk "${_TODO_UNPAD_TASK_IDS_AWK}"' { print unpad_task_ids($0) }')" == "$task_id" ]] || continue
		source_blob=$(git -C "$repo_path" rev-parse --verify --quiet "HEAD:${candidate}" 2>/dev/null) || continue
		[[ "$source_blob" == "$target_blob" ]] && return 0
	done <<<"$changed_files"
	return 1
}

# True when this change deletes brief <rel_path> of a task whose completed or
# declined row lives in a todo/done/ archive: the prune-briefs contract of
# todo-archive-helper.sh (GH#41664). Such a brief maps to no current TODO row.
_todo_brief_is_archived_prune() {
	local repo_path="$1"
	local rel_path="$2"
	local task_id="" archive=""
	[[ ! -e "${repo_path}/${rel_path}" ]] || return 1
	task_id="${rel_path##*/}"
	task_id="${task_id%-brief.md}"
	for archive in "${repo_path}"/todo/done/*.md; do
		[[ -f "$archive" && ! -L "$archive" ]] || continue
		grep -Eq "^[[:space:]]*- \[[xX-]\][[:space:]]+${task_id//./\\.}([[:space:]]|\$)" "$archive" && return 0
	done
	return 1
}

_todo_changed_task_ids() {
	local repo_path="$1"
	local changed_files="$2"
	local rel_path=""
	local task_id=""
	{
		_todo_changed_task_row_ids "$repo_path"
		while IFS= read -r rel_path; do
			case "$rel_path" in
			todo/tasks/t*-brief.md)
				task_id="${rel_path##*/}"
				task_id="${task_id%-brief.md}"
				[[ "$task_id" =~ ^t[1-9][0-9]*(\.[1-9][0-9]*)*$ ]] || continue
				_todo_brief_is_padding_rename "$repo_path" "$rel_path" "$changed_files" && continue
				_todo_brief_is_archived_prune "$repo_path" "$rel_path" && continue
				printf '%s\n' "$task_id"
				;;
			esac
		done <<<"$changed_files"
	} | sort -u
	return 0
}

# Print TODO.md lines outside HTML comments and fenced code blocks (GH#17804
# guard), so scaffolded format examples never count as real task rows.
_todo_live_lines() {
	local todo_file="${1:-}"
	awk '
		{
			line = $0
			if (!in_comment && line ~ /^[[:space:]]*(```|~~~)/) { in_fence = !in_fence; next }
			if (in_fence) next
			out = ""
			while (length(line) > 0) {
				if (in_comment) {
					pos = index(line, "-->")
					if (pos == 0) { line = ""; break }
					line = substr(line, pos + 3); in_comment = 0
				} else {
					pos = index(line, "<!--")
					if (pos == 0) { out = out line; line = ""; break }
					out = out substr(line, 1, pos - 1)
					line = substr(line, pos + 4); in_comment = 1
				}
			}
			print out
		}' ${todo_file:+"$todo_file"} 2>/dev/null
	return 0
}

_todo_changed_task_manifest() {
	local repo_path="$1"
	local changed_files="$2"
	local task_ids=""
	local task_id=""
	local task_id_regex=""
	local task_line=""
	local task_count=0
	local issue_refs=""
	local issue_count=0
	local issue_num=""
	local row_issue_num=""
	local manifest=""
	task_ids=$(_todo_changed_task_ids "$repo_path" "$changed_files")
	[[ -n "$task_ids" ]] || return 0
	while IFS= read -r task_id; do
		[[ -n "$task_id" ]] || continue
		if [[ "$task_id" == GH#* && ! "$task_id" =~ ^GH#[1-9][0-9]*$ ]]; then
			printf '[todo_commit_push] Planning publication cannot safely map %s: expected a valid positive GH#NNN task ID.\n' \
				"$task_id" >&2
			return 2
		fi
		task_id_regex="${task_id//./\\.}"
		task_count=$(_todo_live_lines "${repo_path}/TODO.md" |
			grep -Ec "^[[:space:]]*- \[[^]]\][[:space:]]+${task_id_regex}([[:space:]]|$)" || true)
		if [[ "$task_count" -ne 1 ]]; then
			printf '[todo_commit_push] Planning publication cannot safely map %s: expected one current TODO entry, found %s.\n' \
				"$task_id" "$task_count" >&2
			return 2
		fi
		task_line=$(_todo_live_lines "${repo_path}/TODO.md" |
			grep -E "^[[:space:]]*- \[[^]]\][[:space:]]+${task_id_regex}([[:space:]]|$)") || return 2
		issue_refs=$(printf '%s\n' "$task_line" | awk '
			{
				for (i = 1; i <= NF; i++) {
					if ($i ~ /^ref:GH#/) {
						if ($i ~ /^ref:GH#[1-9][0-9]*$/) {
							print substr($i, 8)
						} else {
							print "INVALID:" $i
						}
					}
				}
			}')
		if grep -q '^INVALID:' <<<"$issue_refs"; then
			printf '[todo_commit_push] Planning publication cannot safely map %s: invalid same-repository ref:GH#NNN field.\n' \
				"$task_id" >&2
			return 2
		fi
		issue_count=$(printf '%s\n' "$issue_refs" | grep -Ec '^[1-9][0-9]*$' || true)
		if [[ "$issue_count" -ne 1 ]]; then
			printf '[todo_commit_push] Planning publication cannot safely map %s: expected one same-repository ref:GH#NNN field, found %s.\n' \
				"$task_id" "$issue_count" >&2
			return 2
		fi
		issue_num="$issue_refs"
		if [[ "$task_id" == GH#* ]]; then
			row_issue_num="${task_id#GH#}"
			if [[ "$row_issue_num" != "$issue_num" ]]; then
				printf '[todo_commit_push] Planning publication cannot safely map %s: row ID does not match ref:GH#%s.\n' \
					"$task_id" "$issue_num" >&2
				return 2
			fi
		fi
		manifest="${manifest}${manifest:+$'\n'}${task_id}"$'\t'"${issue_num}"
	done <<<"$task_ids"
	printf '%s\n' "$manifest" | sort -u
	return 0
}

_todo_planning_publication_id() {
	local repo_path="$1"
	local changed_files="$2"
	local rel_path=""
	local object_id=""
	local snapshot=""
	while IFS= read -r rel_path; do
		[[ -n "$rel_path" ]] || continue
		_todo_safe_planning_path "$rel_path" || continue
		if [[ -f "${repo_path}/${rel_path}" ]]; then
			object_id=$(git -C "$repo_path" hash-object -- "$rel_path") || return 1
		else
			object_id="deleted"
		fi
		snapshot="${snapshot}${rel_path}"$'\t'"${object_id}"$'\n'
	done <<<"$changed_files"
	[[ -n "$snapshot" ]] || return 1
	printf '%s' "$snapshot" | git -C "$repo_path" hash-object --stdin
	return $?
}

_todo_copy_planning_changes_to_worktree() {
	local repo_path="$1"
	local worktree_path="$2"
	local changed_files="$3"
	local log_target="${4:-/dev/null}"

	# The worktree is discarded on failure, so a conflict never publishes a
	# partial result. Returns 2 for a retryable conflict (GH#39120).
	local rel_path rc
	while IFS= read -r rel_path; do
		[[ -n "$rel_path" ]] || continue
		_todo_safe_planning_path "$rel_path" || continue
		rc=0
		_todo_merge_planning_path "$repo_path" "$worktree_path" "$rel_path" "$log_target" || rc=$?
		[[ "$rc" -eq 0 ]] || return "$rc"
	done <<<"$changed_files"
	return 0
}

# Blob id of <rev>:<path> in a checkout, or "-" when absent.
_todo_blob_or_absent() {
	local checkout="$1"
	local rev_path="$2"
	local blob=""
	blob=$(git -C "$checkout" rev-parse "$rev_path" 2>/dev/null) || blob="-"
	printf '%s' "$blob"
	return 0
}

_todo_planning_conflict_message() {
	local rel_path="$1"
	local log_target="$2"
	local msg="[todo_commit_push] Planning PR fallback conflict: ${rel_path} has overlapping edits or an add/delete conflict against the snapshot base. Retryable: preserve local commits and staged changes; do not reset or move HEAD. Reconcile every selected planning file against the same exact fetched default-branch commit, preserving remote changes and re-applying local edits, then set AIDEVOPS_PLANNING_BASE_SHA to that reconciled commit for the retry. Never change the base after reconciling only the named conflicting file. Retrying against the original snapshot base can conflict again, even after reconciliation. For newly created issue lines, defer the local append and let Pulse's fresh default-branch sync seed eligible open orphan issues after the default six-hour grace period (requires a valid task-ID title and no open PR already adding the row), then publish the seeded row via its planning publisher. Local issue-sync-helper.sh pull only updates the caller's TODO.md; it neither seeds an already-present row nor publishes to the default branch."
	printf '%s\n' "$msg" >&2
	printf '%s\n' "$msg" >>"$log_target"
	return 0
}

# Copy (or delete) the caller's planning file in the worktree.
_todo_take_caller_planning_copy() {
	local repo_path="$1"
	local worktree_path="$2"
	local rel_path="$3"
	local ours_sha="$4"
	if [[ "$ours_sha" == "-" ]]; then
		rm -f "${worktree_path}/${rel_path}" || return 1
		return 0
	fi
	mkdir -p "${worktree_path}/$(dirname "$rel_path")" || return 1
	cp -p "${repo_path}/${rel_path}" "${worktree_path}/${rel_path}" || return 1
	return 0
}

# Merge one caller planning file onto the worktree's origin/<default> copy.
# base = pinned snapshot (HEAD by default), ours = caller file, theirs = worktree.
# Mirrors the decision table in _planning_publish_build_index. Returns 2 for a
# retryable conflict, 1 for a hard failure (GH#39120).
_todo_merge_planning_path() {
	local repo_path="$1"
	local worktree_path="$2"
	local rel_path="$3"
	local log_target="$4"
	local base_sha="" ours_sha="-" theirs_sha=""
	local head_ref="HEAD:${rel_path}"
	local base_commit=""
	base_commit=$(git -C "$repo_path" rev-parse --verify "${AIDEVOPS_PLANNING_BASE_SHA:-HEAD}^{commit}") || return 1
	base_sha=$(_todo_blob_or_absent "$repo_path" "${base_commit}:${rel_path}")
	theirs_sha=$(_todo_blob_or_absent "$worktree_path" "$head_ref")
	if [[ -e "${repo_path}/${rel_path}" ]]; then
		ours_sha=$(git -C "$repo_path" hash-object -- "$rel_path") || return 1
	fi

	if [[ "$theirs_sha" == "$base_sha" ]]; then
		# Default branch did not move this file: take the caller's copy.
		_todo_take_caller_planning_copy "$repo_path" "$worktree_path" "$rel_path" "$ours_sha"
		return $?
	fi
	if [[ "$ours_sha" == "$base_sha" || "$ours_sha" == "$theirs_sha" ]]; then
		return 0
	fi
	if [[ "$base_sha" == "-" || "$ours_sha" == "-" || "$theirs_sha" == "-" ]]; then
		_todo_planning_conflict_message "$rel_path" "$log_target"
		return 2
	fi

	_todo_three_way_merge_planning_path "$repo_path" "$worktree_path" "$rel_path" "$log_target" "$base_sha" "$theirs_sha"
	return $?
}

# Three-way merge helper for _todo_merge_planning_path. Returns 2 for a
# retryable conflict, 1 for a hard failure.
_todo_three_way_merge_planning_path() {
	local repo_path="$1"
	local worktree_path="$2"
	local rel_path="$3"
	local log_target="$4"
	local base_sha="$5"
	local theirs_sha="$6"
	local tmp_dir="" merge_rc=0
	tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/aidevops-planning-merge.XXXXXX") || return 1
	if ! git -C "$repo_path" cat-file blob "$base_sha" >"${tmp_dir}/base" ||
		! cp -p "${repo_path}/${rel_path}" "${tmp_dir}/ours" ||
		! git -C "$worktree_path" cat-file blob "$theirs_sha" >"${tmp_dir}/theirs"; then
		rm -rf "$tmp_dir"
		return 1
	fi
	git merge-file -p --diff3 "${tmp_dir}/ours" "${tmp_dir}/base" "${tmp_dir}/theirs" >"${tmp_dir}/merged" 2>/dev/null || merge_rc=$?
	if [[ "$merge_rc" -ne 0 ]]; then
		rm -rf "$tmp_dir"
		[[ "$merge_rc" -ge 1 && "$merge_rc" -le 127 ]] || return 1
		_todo_planning_conflict_message "$rel_path" "$log_target"
		return 2
	fi
	cp "${tmp_dir}/merged" "${worktree_path}/${rel_path}" || {
		rm -rf "$tmp_dir"
		return 1
	}
	rm -rf "$tmp_dir"
	return 0
}

# Refuse to publish a TODO.md that deletes or un-completes task lines the
# commit message does not name (GH#35062 guard, shared via planning-publisher).
_todo_guard_planning_task_regression() {
	local worktree_path="$1"
	local changed_files="$2"
	local commit_msg="$3"
	if ! declare -F _planning_publish_guard_task_regression >/dev/null 2>&1; then
		# shellcheck source=./planning-publisher.sh
		source "${BASH_SOURCE[0]%/*}/planning-publisher.sh" || return 1
	fi
	local parent_sha="" resolved_file="" rel_path="" staged="" rc=0
	parent_sha=$(git -C "$worktree_path" rev-parse HEAD) || return 1
	resolved_file=$(mktemp "${TMPDIR:-/tmp}/aidevops-planning-resolved.XXXXXX") || return 1
	while IFS= read -r rel_path; do
		[[ -n "$rel_path" ]] || continue
		_todo_safe_planning_path "$rel_path" || continue
		# Archives let the guard tell moved rows from deleted ones (GH#41664).
		[[ "$(basename "$rel_path")" == "TODO.md" || "$rel_path" == todo/done/*.md ]] || continue
		staged=$(_todo_blob_or_absent "$worktree_path" ":${rel_path}")
		printf 'file\t-\t-\t%s\t%s\n' "$staged" "$rel_path" >>"$resolved_file"
	done <<<"$changed_files"
	_planning_publish_guard_task_regression "$worktree_path" "$parent_sha" "$resolved_file" "$commit_msg" || rc=$?
	rm -f "$resolved_file"
	return "$rc"
}

_todo_clean_source_planning_changes() {
	local repo_path="$1"
	local changed_files="$2"

	local rel_path
	while IFS= read -r rel_path; do
		[[ -n "$rel_path" ]] || continue
		_todo_safe_planning_path "$rel_path" || continue
		# Restore from HEAD, not the index: a staged rename removes its source
		# from the index (HEAD still has it) and stages a destination that HEAD
		# lacks (GH#37002).
		git -C "$repo_path" reset -q HEAD -- "$rel_path" >/dev/null 2>&1 || true
		if git -C "$repo_path" cat-file -e "HEAD:${rel_path}" 2>/dev/null; then
			git -C "$repo_path" checkout -q -- "$rel_path" >/dev/null 2>&1 || return 1
		else
			rm -f "${repo_path}/${rel_path}" || return 1
		fi
	done <<<"$changed_files"
	return 0
}

_todo_remove_temp_worktree() {
	local repo_path="$1"
	local worktree_path="$2"
	[[ -n "$worktree_path" ]] || return 0
	if [[ -e "${worktree_path}/.git" ]]; then
		(
			# shellcheck source=audit-worktree-removal-helper.sh
			source "${BASH_SOURCE[0]%/*}/audit-worktree-removal-helper.sh" || exit 1
			worktree_managed_require_removal_proof "$worktree_path"
		) || return 1
		git -C "$repo_path" worktree remove --force "$worktree_path" >/dev/null 2>&1 || return 1
	fi
	[[ ! -e "$worktree_path" ]] || return 1
	return 0
}

_todo_planning_pr_body() {
	local source_branch="$1"
	local default_branch="$2"
	local commit_msg="$3"
	local publication_id="$4"
	local task_manifest="$5"
	local task_id=""
	local issue_num=""
	local issue_refs=""
	while IFS=$'\t' read -r task_id issue_num; do
		[[ -n "$task_id" && "$issue_num" =~ ^[1-9][0-9]*$ ]] || continue
		if ! grep -Eq "(^|[[:space:]])${issue_num}($|[[:space:]])" <<<"$issue_refs"; then
			issue_refs="${issue_refs}${issue_refs:+ }${issue_num}"
		fi
	done <<<"$task_manifest"
	cat <<EOF
## Planning publication

- Publishes TODO.md and todo/ planning-file changes through a PR because ${default_branch} does not accept direct planning pushes.
- Source branch at helper invocation: ${source_branch}.
- Commit message: ${commit_msg}.

## Task and issue manifest

<!-- aidevops:planning-publication:v1 id=${publication_id} -->
EOF
	while IFS=$'\t' read -r task_id issue_num; do
		[[ -n "$task_id" && "$issue_num" =~ ^[1-9][0-9]*$ ]] || continue
		printf '<!-- aidevops:planning-task:v1 task=%s issue=%s -->\n' "$task_id" "$issue_num"
	done <<<"$task_manifest"
	for issue_num in $issue_refs; do
		printf -- '- For #%s\n' "$issue_num"
	done
	cat <<EOF

## Security and architecture guardrails

- This PR does not update .task-counter.
- Task IDs still come from claim-task-id.sh CAS allocation on a branch that permits atomic counter pushes.
- Do not replace counter allocation with a PR-backed counter update; PR review is not an atomic ID lock.

## Merge note

- Merge this planning-only PR before expecting pulse or issue-sync to see the TODO/todo changes.
EOF
	return 0
}

_todo_planning_pr_title() {
	local commit_msg="$1"
	local task_manifest="$2"
	local manifest_count=0
	local task_id=""
	local subject="$commit_msg"
	manifest_count=$(printf '%s\n' "$task_manifest" | grep -c $'^[^\t][^\t]*\t[1-9][0-9]*$' || true)
	if [[ "$manifest_count" -eq 1 ]]; then
		task_id="${task_manifest%%$'\t'*}"
		subject="${commit_msg#*: }"
		printf '%s: %s\n' "$task_id" "$commit_msg"
		return 0
	fi
	subject="${commit_msg#*: }"
	printf 'chore: %s\n' "$subject"
	return 0
}

_todo_planning_pr_slug() {
	local repo_path="$1"
	local log_target="$2"

	local slug=""
	if ! command -v gh >/dev/null 2>&1 || ! command -v gh_create_pr >/dev/null 2>&1; then
		_todo_report_failure "$log_target" "[todo_commit_push] Planning PR fallback unavailable: gh/gh_create_pr not available"
		return 1
	fi
	slug=$(_todo_origin_slug "$repo_path") || {
		_todo_report_failure "$log_target" "[todo_commit_push] Planning PR fallback unavailable: cannot resolve GitHub repo slug"
		return 1
	}
	printf '%s\n' "$slug"
	return 0
}

_TODO_PLANNING_PR_BRANCH=""
_TODO_PLANNING_PR_WORKTREE=""
_TODO_PLANNING_PR_COMMIT=""
_TODO_PLANNING_PR_REUSED=0

_todo_create_planning_worktree() {
	local repo_path="$1"
	local commit_msg="$2"
	local default_branch="$3"
	local publication_id="$4"
	local log_target="$5"

	if git -C "$repo_path" remote get-url origin >/dev/null 2>&1; then
		git -C "$repo_path" fetch -q origin "$default_branch" 2>>"$log_target" || {
			_todo_report_failure "$log_target" "[todo_commit_push] Planning PR fallback failed: cannot fetch origin/${default_branch}"
			return 1
		}
	fi

	local repo_abs parent_dir repo_name slug_part branch_name worktree_path remote_commit
	repo_abs=$(cd "$repo_path" 2>/dev/null && pwd -P) || return 1
	parent_dir=$(dirname "$repo_abs") || return 1
	repo_name=$(basename "$repo_abs") || return 1
	slug_part=$(_todo_slugify_ref_fragment "$commit_msg")
	branch_name="planning/${publication_id:0:12}-${slug_part}"
	worktree_path="${parent_dir}/${repo_name}-planning-${publication_id:0:12}-$$-${slug_part}"
	_TODO_PLANNING_PR_BRANCH="$branch_name"
	_TODO_PLANNING_PR_WORKTREE=""
	_TODO_PLANNING_PR_COMMIT=""
	_TODO_PLANNING_PR_REUSED=0

	if git -C "$repo_path" ls-remote --exit-code --heads origin "refs/heads/${branch_name}" >/dev/null 2>&1; then
		git -C "$repo_path" fetch -q origin "+refs/heads/${branch_name}:refs/remotes/origin/${branch_name}" 2>>"$log_target" || return 1
		remote_commit=$(git -C "$repo_path" rev-parse "refs/remotes/origin/${branch_name}" 2>/dev/null) || return 1
		if ! git -C "$repo_path" log -1 --format=%B "$remote_commit" 2>/dev/null |
			grep -Fx "Planning-Publication-ID: ${publication_id}" >/dev/null; then
			printf '%s\n' "[todo_commit_push] Planning publication branch collision: ${branch_name}" >>"$log_target"
			printf '[todo_commit_push] Existing remote branch %s does not match publication %s; refusing to overwrite it.\n' \
				"$branch_name" "$publication_id" >&2
			return 1
		fi
		_TODO_PLANNING_PR_COMMIT="$remote_commit"
		_TODO_PLANNING_PR_REUSED=1
		return 0
	fi

	if [[ -e "$worktree_path" ]]; then
		_todo_report_failure "$log_target" "[todo_commit_push] Planning PR fallback failed: worktree path already exists"
		return 1
	fi

	# Capture stderr: it goes to the log, and to the caller only on failure,
	# since git prints progress there on success (GH#40791). Without a temp
	# file, fall back to appending straight to the log target.
	local create_error_file="" create_rc=0
	create_error_file=$(mktemp -t aidevops-planning-worktree-error.XXXXXX 2>/dev/null) || create_error_file=""
	(
		# shellcheck source=shared-worktree-create.sh
		source "${BASH_SOURCE[0]%/*}/shared-worktree-create.sh" || exit 1
		# Synchronous, process-scoped publication tree: this helper creates,
		# uses and removes it. Own it here, not by the calling runtime, so the
		# managed-lifetime removal proof can pass while that runtime is alive
		# (GH#38586; same pattern as remote-branch-cleanup-helper.sh GH#35490).
		AIDEVOPS_WORKTREE_MANAGER=legacy-guards \
			AIDEVOPS_WORKTREE_CREATE_OWNER_PID="$$" \
			AIDEVOPS_WORKTREE_CREATE_TASK=planning-publication \
			worktree_create_registered "$repo_path" "$worktree_path" "origin/${default_branch}" --detach
	) >/dev/null 2>>"${create_error_file:-$log_target}" || create_rc=$?
	if [[ -n "$create_error_file" ]]; then
		cat "$create_error_file" >>"$log_target"
		if [[ "$create_rc" -ne 0 ]] && _todo_log_discarded "$log_target"; then
			cat "$create_error_file" >&2
		fi
		rm -f "$create_error_file"
	fi
	if [[ "$create_rc" -ne 0 ]]; then
		_todo_report_failure "$log_target" "[todo_commit_push] Planning PR fallback failed: cannot create linked worktree"
		return 1
	fi

	_TODO_PLANNING_PR_WORKTREE="$worktree_path"
	return 0
}

_todo_commit_planning_worktree() {
	local repo_path="$1"
	local worktree_path="$2"
	local changed_files="$3"
	local files="$4"
	local commit_msg="$5"
	local branch_name="$6"
	local publication_id="$7"
	local log_target="$8"
	local commit_sha=""
	if [[ "$_TODO_PLANNING_PR_REUSED" -eq 1 ]]; then
		return 0
	fi

	local copy_rc=0
	_todo_copy_planning_changes_to_worktree "$repo_path" "$worktree_path" "$changed_files" "$log_target" || copy_rc=$?
	if [[ "$copy_rc" -ne 0 ]]; then
		# rc 2 is a conflict that _todo_planning_conflict_message already reported.
		[[ "$copy_rc" -eq 2 ]] ||
			_todo_report_failure "$log_target" "[todo_commit_push] Planning PR fallback failed: cannot copy planning changes"
		return 1
	fi

	local file=""
	# shellcheck disable=SC2086 # files is the legacy space-delimited API.
	for file in $files; do
		git -C "$worktree_path" add "$file" 2>>"$log_target" || true
	done
	if git -C "$worktree_path" diff --cached --quiet 2>/dev/null; then
		printf '%s\n' "[todo_commit_push] No changes staged in planning PR worktree" >>"$log_target"
		TODO_COMMIT_PUSH_RESULT="$TODO_COMMIT_RESULT_NOOP"
		return 0
	fi

	# The guard names the regressed task IDs on stderr; keep them visible.
	# Without a log file, inherit fd 2 rather than reopening /dev/stderr: on
	# Linux that open fails for socket stderr, and the failed redirection would
	# read as a guard refusal without running the guard (GH#40825).
	local guard_rc=0
	if _todo_log_discarded "$log_target"; then
		_todo_guard_planning_task_regression "$worktree_path" "$changed_files" "$commit_msg" || guard_rc=$?
	else
		_todo_guard_planning_task_regression "$worktree_path" "$changed_files" "$commit_msg" 2>>"$log_target" || guard_rc=$?
	fi
	if [[ "$guard_rc" -ne 0 ]]; then
		_todo_report_failure "$log_target" "[todo_commit_push] Planning PR fallback refused: stale snapshot would delete or un-complete unnamed tasks"
		return 1
	fi

	git -C "$worktree_path" commit -m "$commit_msg" \
		-m "Planning-Publication-ID: ${publication_id}" --no-verify >/dev/null 2>>"$log_target" || {
		_todo_report_failure "$log_target" "[todo_commit_push] Planning PR fallback failed: commit failed"
		return 1
	}
	commit_sha=$(git -C "$worktree_path" rev-parse HEAD 2>/dev/null) || return 1
	_TODO_PLANNING_PR_COMMIT="$commit_sha"
	git -C "$repo_path" update-ref "refs/aidevops/planning/${publication_id}" "$commit_sha" || return 1

	local push_error_file push_error
	push_error_file=$(mktemp -t aidevops-planning-push-error.XXXXXX 2>/dev/null) || push_error_file=""
	[[ -n "$push_error_file" ]] || {
		printf '[todo_commit_push] Planning PR fallback failed: cannot allocate push diagnostic capture.\n' >&2
		return 1
	}

	#aidevops:trust-boundary
	# GH#34459: the planning worktree is a fresh, dependency-free checkout of
	# origin/<default>, so the repo-verify pre-push guard (format/lint/typecheck)
	# cannot start there (same failure as GH#34434 for release worktrees). This
	# push carries only TODO.md and todo/* files (_todo_safe_planning_path) and
	# the planning PR still runs CI, so skip only repo-verify for this one
	# command; the privacy, credential, complexity, scope and duplicate-TODO
	# guards still run.
	AIDEVOPS_PREPUSH_REPO_VERIFY=0 git -C "$worktree_path" push origin "HEAD:refs/heads/${branch_name}" >/dev/null 2>"$push_error_file" || {
		push_error=$(<"$push_error_file") || push_error=""
		rm -f "$push_error_file"
		[[ -z "$push_error" ]] || printf '%s\n' "$push_error" >&2
		[[ -z "$push_error" ]] || printf '%s\n' "$push_error" >>"$log_target"
		_todo_report_failure "$log_target" "[todo_commit_push] Planning PR fallback failed: branch push failed"
		return 1
	}
	cat "$push_error_file" >>"$log_target"
	rm -f "$push_error_file"
	return 0
}

# GH#38344: best-effort creation of the labels the planning PR applies, so a
# newly initialised repo does not reject PR creation. A provisioning failure is
# logged and PR creation still runs, which is never worse than the prior path.
_todo_ensure_planning_pr_labels() {
	local slug="$1"
	local log_target="$2"
	declare -F managed_labels_ensure_planning_pr_set >/dev/null 2>&1 || return 0
	declare -F _gh_managed_label_names_snapshot >/dev/null 2>&1 || return 0
	declare -F _gh_managed_label_create_runner >/dev/null 2>&1 || return 0
	managed_labels_ensure_planning_pr_set "$slug" \
		_gh_managed_label_names_snapshot _gh_managed_label_create_runner && return 0
	printf '%s\n' "[todo_commit_push] Planning PR label provisioning failed; attempting PR creation anyway" >>"$log_target"
	return 0
}

_todo_open_planning_pr() {
	local slug="$1"
	local default_branch="$2"
	local branch_name="$3"
	local current_branch="$4"
	local commit_msg="$5"
	local publication_id="$6"
	local task_manifest="$7"
	local log_target="$8"

	local pr_title pr_body pr_url pr_error_file pr_error
	pr_title=$(_todo_planning_pr_title "$commit_msg" "$task_manifest")
	pr_body=$(_todo_planning_pr_body "$current_branch" "$default_branch" "$commit_msg" \
		"$publication_id" "$task_manifest")
	pr_error_file=$(mktemp -t aidevops-planning-pr-error.XXXXXX 2>/dev/null) || pr_error_file=""
	[[ -n "$pr_error_file" ]] || {
		printf '[todo_commit_push] Planning PR fallback failed: cannot allocate diagnostic capture.\n' >&2
		return 1
	}
	_todo_ensure_planning_pr_labels "$slug" "$log_target"
	pr_url=$(AIDEVOPS_PR_CREATE_READY=1 gh_create_pr \
		--repo "$slug" \
		--base "$default_branch" \
		--head "$branch_name" \
		--title "$pr_title" \
		--label "allow-auto-merge" \
		--body "$pr_body" 2>"$pr_error_file") || {
		pr_error=$(<"$pr_error_file") || pr_error=""
		rm -f "$pr_error_file"
		[[ -z "$pr_error" ]] || printf '%s\n' "$pr_error" >&2
		if [[ -n "$pr_error" ]] && ! _todo_log_discarded "$log_target"; then
			printf '%s\n' "$pr_error" >>"$log_target"
		fi
		_todo_report_failure "$log_target" "[todo_commit_push] Planning PR fallback failed: PR creation failed"
		return 1
	}
	rm -f "$pr_error_file"
	printf '%s\n' "$pr_url"
	return 0
}

_todo_existing_planning_pr_url() {
	local slug="$1"
	local branch_name="$2"
	local pr_url=""
	pr_url=$(gh pr list --repo "$slug" --head "$branch_name" --state open \
		--json url --jq '.[0].url // empty' 2>/dev/null) || pr_url=""
	[[ -n "$pr_url" ]] || return 1
	printf '%s\n' "$pr_url"
	return 0
}

_todo_finalize_planning_pr() {
	local repo_path="$1"
	local worktree_path="$2"
	local publication_id="$3"
	local terminal_rc="$4"
	local pr_state="$5"
	local source_state="$6"
	local log_target="$7"
	local cleanup_state="not-created"
	local remote_state="not-pushed"
	local report_recovery=0
	if [[ -n "$worktree_path" ]]; then
		if _todo_remove_temp_worktree "$repo_path" "$worktree_path"; then
			cleanup_state="removed"
		else
			cleanup_state="retained"
			report_recovery=1
			# GH#38586: once the PR is open and caller edits are cleaned, the
			# publication succeeded; a retained disposable tree is a warning.
			if [[ "$pr_state" != "open" && "$pr_state" != "open-reused" ||
				"$source_state" != "cleaned" ]]; then
				terminal_rc=1
			fi
		fi
	fi
	[[ "$terminal_rc" -eq 0 ]] || report_recovery=1
	if [[ -n "${_TODO_PLANNING_PR_BRANCH:-}" ]] &&
		git -C "$repo_path" ls-remote --exit-code --heads origin \
			"refs/heads/${_TODO_PLANNING_PR_BRANCH}" >/dev/null 2>&1; then
		remote_state="pushed"
		git -C "$repo_path" update-ref -d "refs/aidevops/planning/${publication_id}" 2>/dev/null || true
	elif [[ -n "${_TODO_PLANNING_PR_COMMIT:-}" ]]; then
		remote_state="local-recovery-ref"
	fi
	if [[ "$report_recovery" -eq 1 ]]; then
		if [[ "$terminal_rc" -eq 0 ]]; then
			printf '[todo_commit_push] Planning PR is %s, but the disposable worktree was retained (%s); routine worktree cleanup can reclaim it.\n' \
				"$pr_state" "$worktree_path" >&2
		else
			printf '[todo_commit_push] Planning publication stopped after %s; caller planning edits are %s and the disposable worktree is %s.\n' \
				"$remote_state" "$source_state" "$cleanup_state" >&2
		fi
		printf 'AIDEVOPS_PLANNING_RECOVERY_PUBLICATION_ID=%s\n' "$publication_id" >&2
		printf 'AIDEVOPS_PLANNING_RECOVERY_BRANCH=%s\n' "${_TODO_PLANNING_PR_BRANCH:-}" >&2
		printf 'AIDEVOPS_PLANNING_RECOVERY_COMMIT=%s\n' "${_TODO_PLANNING_PR_COMMIT:-}" >&2
		printf 'AIDEVOPS_PLANNING_RECOVERY_REMOTE_STATE=%s\n' "$remote_state" >&2
		printf 'AIDEVOPS_PLANNING_RECOVERY_PR_STATE=%s\n' "$pr_state" >&2
		printf 'AIDEVOPS_PLANNING_RECOVERY_SOURCE_STATE=%s\n' "$source_state" >&2
		printf 'AIDEVOPS_PLANNING_RECOVERY_WORKTREE_STATE=%s\n' "$cleanup_state" >&2
		if [[ "$terminal_rc" -ne 0 ]]; then
			printf '[todo_commit_push] For transient failures, retry with the same planning snapshot; publication %s reuses branch %s instead of creating a duplicate.\n' \
				"$publication_id" "${_TODO_PLANNING_PR_BRANCH:-unknown}" >&2
			printf '[todo_commit_push] A pre-push content block requires fixing the reported content before retrying. A guard failure that is not a content block (for example, an inventory enumeration or scan failure) can be retried after the reported environment problem is resolved.\n' >&2
		fi
		if ! _todo_log_discarded "$log_target"; then
			printf '%s\n' "[todo_commit_push] Recovery publication=${publication_id} branch=${_TODO_PLANNING_PR_BRANCH:-} commit=${_TODO_PLANNING_PR_COMMIT:-} remote=${remote_state} pr=${pr_state} source=${source_state} worktree=${cleanup_state}" >>"$log_target"
		fi
	fi
	return "$terminal_rc"
}

_todo_create_planning_pr() {
	local repo_path="$1"
	local commit_msg="$2"
	local files="$3"
	local current_branch="$4"
	local default_branch="$5"
	local log_target="$6"

	local slug="" changed_files="" branch_name="" worktree_path="" pr_url=""
	local task_manifest="" publication_id="" pr_state="not-created" source_state="preserved"
	local terminal_rc=0 manifest_rc=0
	slug=$(_todo_planning_pr_slug "$repo_path" "$log_target") || return 1
	changed_files=$(_todo_changed_planning_files "$repo_path" "$files")
	if [[ -z "$changed_files" ]]; then
		printf '%s\n' "[todo_commit_push] No planning changes available for PR fallback" >>"$log_target"
		TODO_COMMIT_PUSH_RESULT="$TODO_COMMIT_RESULT_NOOP"
		return 0
	fi
	task_manifest=$(_todo_changed_task_manifest "$repo_path" "$changed_files") || manifest_rc=$?
	if [[ "$manifest_rc" -ne 0 ]]; then
		_todo_report_failure "$log_target" "[todo_commit_push] Planning PR fallback failed: changed task/issue manifest is ambiguous"
		return 1
	fi
	publication_id=$(_todo_planning_publication_id "$repo_path" "$changed_files") || {
		_todo_report_failure "$log_target" "[todo_commit_push] Planning PR fallback failed: cannot derive publication identity"
		return 1
	}

	_todo_create_planning_worktree "$repo_path" "$commit_msg" "$default_branch" "$publication_id" "$log_target" || return 1
	branch_name="$_TODO_PLANNING_PR_BRANCH"
	worktree_path="$_TODO_PLANNING_PR_WORKTREE"
	_todo_commit_planning_worktree "$repo_path" "$worktree_path" "$changed_files" "$files" \
		"$commit_msg" "$branch_name" "$publication_id" "$log_target" || terminal_rc=$?
	if [[ "$terminal_rc" -eq 0 && "$TODO_COMMIT_PUSH_RESULT" != "$TODO_COMMIT_RESULT_NOOP" ]]; then
		pr_url=$(_todo_existing_planning_pr_url "$slug" "$branch_name" 2>/dev/null || true)
		if [[ -n "$pr_url" ]]; then
			pr_state="open-reused"
		else
			pr_url=$(_todo_open_planning_pr "$slug" "$default_branch" "$branch_name" "$current_branch" \
				"$commit_msg" "$publication_id" "$task_manifest" "$log_target") || terminal_rc=$?
			[[ "$terminal_rc" -eq 0 ]] && pr_state="open" || pr_state="missing"
		fi
	fi

	if [[ "$terminal_rc" -eq 0 && "$TODO_COMMIT_PUSH_RESULT" != "$TODO_COMMIT_RESULT_NOOP" ]] &&
		! _todo_clean_source_planning_changes "$repo_path" "$changed_files"; then
		_todo_report_failure "$log_target" "[todo_commit_push] Planning PR created but source planning cleanup failed"
		terminal_rc=1
		source_state="modified"
	elif [[ "$terminal_rc" -eq 0 ]]; then
		source_state="cleaned"
	fi
	_todo_finalize_planning_pr "$repo_path" "$worktree_path" "$publication_id" "$terminal_rc" \
		"$pr_state" "$source_state" "$log_target" || return $?
	if [[ "$TODO_COMMIT_PUSH_RESULT" == "$TODO_COMMIT_RESULT_NOOP" ]]; then
		return 0
	fi
	TODO_COMMIT_PUSH_RESULT="$TODO_COMMIT_RESULT_PR"
	TODO_COMMIT_PUSH_PR_URL="$pr_url"
	printf '%s\n' "[todo_commit_push] Planning PR created: ${pr_url}" >>"$log_target"
	return 0
}

todo_commit_push() {
	local repo_path="$1"
	local commit_msg="$2"
	local files="${3:-TODO.md todo/}"
	local log_target="${AIDEVOPS_LOG_FILE:-/dev/null}"
	TODO_COMMIT_PUSH_RESULT=""
	TODO_COMMIT_PUSH_PR_URL=""

	mkdir -p "$TODO_LOCK_DIR" 2>/dev/null || true

	if ! _todo_acquire_lock "$log_target"; then
		return 1
	fi

	# Ensure lock is released on exit (including signals)
	trap '_todo_release_lock' EXIT

	local rc=0
	_todo_commit_push_inner "$repo_path" "$commit_msg" "$files" "$log_target" || rc=$?

	_todo_release_lock
	trap - EXIT

	return $rc
}

_todo_commit_push_inner() {
	local repo_path="$1"
	local commit_msg="$2"
	local files="$3"
	local log_target="$4"
	local attempt=0
	local current_branch=""
	local default_branch=""

	current_branch=$(_todo_current_branch "$repo_path")
	default_branch=$(_todo_default_branch "$repo_path")
	if [[ -n "$default_branch" ]] &&
		_todo_branch_requires_planning_pr "$repo_path" "$default_branch"; then
		printf '%s\n' "[todo_commit_push] Default branch ${default_branch} requires PR publication for planning files" >>"$log_target"
		_todo_create_planning_pr "$repo_path" "$commit_msg" "$files" "${current_branch:-detached HEAD}" "$default_branch" "$log_target"
		return $?
	fi

	# Detached HEAD cannot be pushed as a named branch; committing locally and
	# pushing a stale local ref would falsely report "direct" (GH#33707).
	if [[ -z "$current_branch" ]]; then
		_todo_report_failure "$log_target" "[todo_commit_push] Detached HEAD: refusing local-only commit; publication unavailable"
		return 1
	fi

	# Stage and commit before pull/rebase. Pulling first fails when the caller has
	# unstaged planning edits; after a local planning commit, rebase can safely
	# linearise against a moved remote branch before push.
	local file
	for file in $files; do
		git -C "$repo_path" add "$file" 2>/dev/null || true
	done

	if git -C "$repo_path" diff --cached --quiet 2>/dev/null; then
		echo "[todo_commit_push] No changes staged" >>"$log_target"
		TODO_COMMIT_PUSH_RESULT="$TODO_COMMIT_RESULT_NOOP"
		return 0
	fi

	if ! git -C "$repo_path" commit -m "$commit_msg" --no-verify 2>>"$log_target"; then
		_todo_report_failure "$log_target" "[todo_commit_push] Commit failed"
		return 1
	fi

	while [[ $attempt -lt $TODO_MAX_RETRIES ]]; do
		attempt=$((attempt + 1))

		# Push first; only pay the rebase cost if the remote moved or rejected.
		if git -C "$repo_path" push origin "$current_branch" 2>>"$log_target"; then
			echo "[todo_commit_push] Success on attempt $attempt" >>"$log_target"
			TODO_COMMIT_PUSH_RESULT="$TODO_COMMIT_RESULT_DIRECT"
			return 0
		fi

		echo "[todo_commit_push] Push failed (attempt $attempt/$TODO_MAX_RETRIES), retrying..." >>"$log_target"

		# Push failed: pull --rebase to incorporate remote changes, then retry push
		git -C "$repo_path" pull --rebase origin "$current_branch" 2>>"$log_target" || {
			git -C "$repo_path" rebase --abort 2>/dev/null || true
			sleep 1
			continue
		}

		# Retry push after rebase
		if git -C "$repo_path" push origin "$current_branch" 2>>"$log_target"; then
			echo "[todo_commit_push] Success after rebase on attempt $attempt" >>"$log_target"
			TODO_COMMIT_PUSH_RESULT="$TODO_COMMIT_RESULT_DIRECT"
			return 0
		fi

		sleep $((attempt))
	done

	_todo_report_failure "$log_target" "[todo_commit_push] Failed after $TODO_MAX_RETRIES attempts"
	return 1
}
