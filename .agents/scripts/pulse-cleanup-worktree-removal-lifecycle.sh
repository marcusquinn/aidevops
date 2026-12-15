#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Pulse Cleanup Worktree Removal — Lifecycle Operations
# =============================================================================
# Non-worktree siblings and stale localdev registrations only.
#
# Sourced by pulse-cleanup-worktree-removal.sh; dependencies and configuration
# are provided by the pulse-wrapper orchestrator.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_PULSE_CLEANUP_WORKTREE_REMOVAL_LIFECYCLE_LOADED:-}" ]] && return 0
_PULSE_CLEANUP_WORKTREE_REMOVAL_LIFECYCLE_LOADED=1
_PC_REMOVAL_SKIPPED="skipped"

if [[ -z "${_PULSE_CLEANUP_SCRIPT_DIR:-}" ]]; then
	_pulse_cleanup_worktree_removal_path="${BASH_SOURCE[0]%/*}"
	[[ "$_pulse_cleanup_worktree_removal_path" == "${BASH_SOURCE[0]}" ]] && _pulse_cleanup_worktree_removal_path="."
	_PULSE_CLEANUP_SCRIPT_DIR="$(cd "$_pulse_cleanup_worktree_removal_path" && pwd)"
	unset _pulse_cleanup_worktree_removal_path
fi

# Invalid registrations are a daily diagnostic, not a per-cycle log storm.
_pc_log_invalid_repo_path_once() {
	local repo_slug="$1"
	local day="" marker="" log_dir=""
	day=$(date -u +%Y-%m-%d) || return 1
	log_dir="${AIDEVOPS_LOG_DIR:-${HOME}/.aidevops/logs}"
	# A slug is untrusted configuration; use a fixed marker plus a safe hash.
	marker="${log_dir}/invalid-repo-path-${day}-$(printf '%s' "$repo_slug" | git hash-object --stdin)"
	if [[ ! -e "$marker" ]]; then
		mkdir -p "$log_dir" || return 1
		if ( set -C; : >"$marker" ) 2>/dev/null; then
			printf '[pulse-cleanup] stage=merged-pr repo=%s skipping cleanup — invalid repo path configured\n' "$repo_slug" >>"${LOGFILE:-/dev/null}"
		fi
	fi
	return 0
}

#######################################
# Check whether a sibling path is still registered as a git worktree.
#
# Args:
#   $1 - rp_orphan: canonical repo path
#   $2 - candidate_path: sibling path to check
# Returns: 0 if registered, 1 otherwise
#######################################
_pc_is_registered_worktree_path() {
	local rp_orphan="$1"
	local candidate_path="$2"
	[[ -n "$rp_orphan" && -n "$candidate_path" ]] || return 1

	local wt_line_orphan=""
	while IFS= read -r wt_line_orphan; do
		if [[ "$wt_line_orphan" == "worktree $candidate_path" ]]; then
			return 0
		fi
	done < <(git -C "$rp_orphan" worktree list --porcelain 2>/dev/null)
	return 1
}

#######################################
# Extract the PR number from the exact ci-repair sibling grammar emitted by
# `_ci_repair_create_worktree` in pulse-merge-feedback.sh.
#
# Args:
#   $1 - repo_name: canonical repo basename
#   $2 - candidate_name: sibling basename
# Outputs: embedded PR number
# Returns: 0 only for a producer-compatible ci-repair name, 1 otherwise
#######################################
_pc_ci_repair_pr_from_sibling_name() {
	local repo_name="$1"
	local candidate_name="$2"
	local generated_suffix=""
	[[ -n "$repo_name" && -n "$candidate_name" ]] || return 1
	case "$candidate_name" in
	"${repo_name}-"*) generated_suffix="${candidate_name#"${repo_name}-"}" ;;
	*) return 1 ;;
	esac
	if [[ "$generated_suffix" =~ ^[0-9a-f]{64}-ci-repair-pr([1-9][0-9]*)-[0-9a-f]{12}-[0-9a-f]{12}-a[1-9][0-9]*$ ]]; then
		printf '%s\n' "${BASH_REMATCH[1]}"
		return 0
	fi
	return 1
}

#######################################
# Validate an exact ci-repair sibling name without emitting its PR number.
#
# Args mirror _pc_ci_repair_pr_from_sibling_name.
# Returns: 0 only for a producer-compatible ci-repair name, 1 otherwise
#######################################
_pc_ci_repair_sibling_name_allowed() {
	local repo_name="$1"
	local candidate_name="$2"
	if _pc_ci_repair_pr_from_sibling_name "$repo_name" "$candidate_name" >/dev/null; then
		return 0
	fi
	return 1
}

#######################################
# Preserve unregistered ci-repair siblings until their embedded PR is terminal.
#
# Non-ci-repair sibling families pass through unchanged. API failures and
# OPEN/unknown PR states fail closed so Pass 4 cannot trash a live repair.
#
# Args:
#   $1 - repo slug (owner/repo)
#   $2 - canonical repo basename
#   $3 - candidate sibling basename
# Returns: 0 when generic or terminal ci-repair cleanup is allowed, 1 otherwise
#######################################
_pc_orphan_sibling_pr_state_allowed() {
	local repo_slug="$1"
	local repo_name="$2"
	local candidate_name="$3"
	local pr_number=""
	pr_number=$(_pc_ci_repair_pr_from_sibling_name "$repo_name" "$candidate_name" 2>/dev/null) || return 0
	[[ -n "$repo_slug" ]] || return 1
	if _pc_pr_terminal_for_branch_archive "$pr_number" "$repo_slug" >/dev/null 2>&1; then
		return 0
	fi
	return 1
}

#######################################
# Determine whether a sibling name is a worker/worktree-derived outlier.
#
# Args:
#   $1 - repo_name: canonical repo basename
#   $2 - candidate_name: sibling basename
# Returns: 0 when the name matches an aidevops-created worktree pattern
#######################################
_pc_orphan_sibling_name_allowed() {
	local repo_name="$1"
	local candidate_name="$2"
	[[ -n "$repo_name" && -n "$candidate_name" ]] || return 1
	if _pc_ci_repair_sibling_name_allowed "$repo_name" "$candidate_name"; then
		return 0
	fi
	case "$candidate_name" in
	"${repo_name}-feature-"* | "${repo_name}-fix-"* | "${repo_name}-chore-"* | "${repo_name}-docs-"* | "${repo_name}-refactor-"* | "${repo_name}-bugfix-"* | "${repo_name}-issue-"* | "${repo_name}-gh"* | "${repo_name}-pr"* | "${repo_name}-t"[0-9]* | "${repo_name}-repair-"* | "${repo_name}-review-"* | "${repo_name}-release-"* | "${repo_name}-release-clone-"* | "${repo_name}.fix-"* | "${repo_name}.bugfix-"* | "${repo_name}.refactor-"*)
		return 0
		;;
	*)
		return 1
		;;
	esac
}

#######################################
# Linked-worktree bases examined by the orphan sibling scan: the configured
# base first, then legacy bases left by a base move (GH#40476). Relocation
# deliberately does not use this list; it stays repo-parent scoped.
#
# Outputs: one base path per line (may not exist; callers check)
# Returns: 0 always
#######################################
_pc_orphan_scan_bases() {
	if declare -F aidevops_worktree_base_dirs >/dev/null 2>&1; then
		aidevops_worktree_base_dirs
	elif declare -F aidevops_worktree_base_dir_configured >/dev/null 2>&1; then
		aidevops_worktree_base_dir_configured
	fi
	return 0
}

#######################################
# Safely classify an unregistered sibling directory for trash cleanup.
#
# Args:
#   $1 - rp_orphan: canonical repo path
#   $2 - candidate_path: sibling path
#   $3 - now_epoch: current Unix timestamp
# Outputs: reason string when eligible
# Returns: 0 if eligible for trash move, 1 otherwise
#######################################
_pc_classify_orphan_sibling_dir() {
	local rp_orphan="$1"
	local candidate_path="$2"
	local now_epoch="$3"
	local quarantine_name="${_PC_ORPHAN_QUARANTINE_NAME:-_orphan}"
	[[ -d "$candidate_path" ]] || return 1
	# GH#41708: the orphan quarantine and its buckets are never candidates.
	case "$candidate_path" in
	*/"$quarantine_name" | */"$quarantine_name"/*) return 1 ;;
	esac
	# GH#41694: a path in the pass's registration snapshot is registered. The
	# shortcut only retains; unlisted paths still get every fresh check below.
	if [[ "${_PC_ORPHAN_REGISTERED_SNAPSHOT:-}" == *$'\n'"$candidate_path"$'\n'* ]]; then
		return 1
	fi

	local repo_parent="" central_base="" in_scope=0
	repo_parent=$(dirname "$rp_orphan")
	case "$candidate_path" in
	"$repo_parent"/*) in_scope=1 ;;
	*)
		while IFS= read -r central_base; do
			[[ -n "$central_base" ]] || continue
			case "$candidate_path" in
			"$central_base"/*)
				in_scope=1
				break
				;;
			esac
		done < <(_pc_orphan_scan_bases)
		;;
	esac
	[[ "$in_scope" -eq 1 ]] || return 1

	if command -v is_registered_canonical >/dev/null 2>&1; then
		is_registered_canonical "$candidate_path" && return 1
	fi
	_pc_is_registered_worktree_path "$rp_orphan" "$candidate_path" && return 1

	local age_grace="${ORPHAN_WORKTREE_GRACE_SECS:-1800}"
	local dir_mtime=""
	dir_mtime=$(_file_mtime_epoch "$candidate_path")
	[[ "$dir_mtime" -gt 0 ]] || return 1
	[[ $((now_epoch - dir_mtime)) -ge "$age_grace" ]] || return 1

	if [[ -f "$candidate_path/.git" ]]; then
		if git -C "$candidate_path" status --porcelain >/dev/null 2>&1; then
			return 1
		fi
		printf '%s\n' "unregistered-gitfile-status-fails"
		return 0
	fi
	if [[ -d "$candidate_path/.git" ]]; then
		local standalone_branch=""
		standalone_branch=$(git -C "$candidate_path" branch --show-current 2>/dev/null || true)
		case "$standalone_branch" in
		main | master)
			local status_out=""
			if status_out=$(git -C "$candidate_path" status --porcelain 2>/dev/null) && [[ -z "$status_out" ]]; then
				printf '%s\n' "unregistered-standalone-clean-${standalone_branch}-dir"
				return 0
			fi
			;;
		esac
		return 1
	fi
	printf '%s\n' "unregistered-non-git-worker-dir"
	return 0
}

# Shared preflight for fixture and sibling trash; holds never bypass safety checks.
_pc_orphan_trash_allowed() {
	local candidate="$1"
	local reason=""
	if reason=$(python3 "$_PULSE_CLEANUP_SCRIPT_DIR/orphan-cleanup-state.py" gate "$candidate"); then
		return 0
	fi
	if [[ -n "$reason" ]]; then
		log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_PC_CALLER" "$candidate" "$reason" "$_PC_REMOVAL_SKIPPED"
	fi
	return 1
}

_pc_orphan_trash_failed() {
	local candidate="$1"
	local reason=""
	reason=$(python3 "$_PULSE_CLEANUP_SCRIPT_DIR/orphan-cleanup-state.py" failure "$candidate") || true
	if [[ -n "$reason" ]]; then
		log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_PC_CALLER" "$candidate" "$reason" "$_PC_REMOVAL_SKIPPED"
	fi
	return 0
}

_pc_orphan_trash_succeeded() {
	local candidate="$1"
	python3 "$_PULSE_CLEANUP_SCRIPT_DIR/orphan-cleanup-state.py" clear "$candidate" >>"$LOGFILE" || true
	return 0
}

#######################################
# Sibling name prefixes for a repo: the legacy canonical basename, then the
# producer name from aidevops_repo_worktree_name, which is `<owner>-<repo>`
# for owner-based layouts (GH#41694). A prefix equal to the basename is
# printed once.
#
# Args:
#   $1 - rp_orphan: canonical repo path
# Outputs: one prefix per line
# Returns: 0 always
#######################################
_pc_orphan_sibling_prefixes() {
	local rp_orphan="$1"
	local legacy_prefix="" producer_prefix=""
	legacy_prefix=$(basename "$rp_orphan")
	[[ -n "$legacy_prefix" ]] && printf '%s\n' "$legacy_prefix"
	if declare -F aidevops_repo_worktree_name >/dev/null 2>&1; then
		producer_prefix=$(aidevops_repo_worktree_name "$rp_orphan" 2>/dev/null) || producer_prefix=""
	fi
	if [[ -n "$producer_prefix" && "$producer_prefix" != "$legacy_prefix" ]]; then
		printf '%s\n' "$producer_prefix"
	fi
	return 0
}

#######################################
# Run every Pass 4 gate for one sibling candidate and trash it when all pass.
# Local classification runs before the ci-repair PR lookup, so registered or
# young trees cost no GitHub call, and an otherwise-eligible tree held only by
# a non-terminal PR logs why it stays (GH#41694).
#
# Args:
#   $1 - rp_orphan: canonical repo path
#   $2 - repo_slug: owner/repo
#   $3 - prefix: sibling name prefix
#   $4 - candidate_path: sibling path
#   $5 - now_epoch: current Unix timestamp
# Returns: 0 when moved to trash, 1 otherwise
#######################################
_pc_orphan_sibling_try_trash() {
	local rp_orphan="$1"
	local repo_slug="$2"
	local prefix="$3"
	local candidate_path="$4"
	local now_epoch="$5"
	local candidate_name="" reason="" pr_number=""
	[[ -d "$candidate_path" ]] || return 1
	candidate_name=$(basename "$candidate_path")
	_pc_orphan_sibling_name_allowed "$prefix" "$candidate_name" || return 1
	reason=$(_pc_classify_orphan_sibling_dir "$rp_orphan" "$candidate_path" "$now_epoch") || return 1
	if ! _pc_orphan_sibling_pr_state_allowed "$repo_slug" "$prefix" "$candidate_name"; then
		pr_number=$(_pc_ci_repair_pr_from_sibling_name "$prefix" "$candidate_name" 2>/dev/null) || pr_number="unknown"
		log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_PC_CALLER" "$candidate_path" "ci-repair-pr${pr_number}-not-terminal" "$_PC_REMOVAL_SKIPPED"
		return 1
	fi
	_pc_orphan_trash_allowed "$candidate_path" || return 1
	echo "[pulse-wrapper] Orphan dir cleanup ($prefix): moving $candidate_path to trash — $reason" >>"$LOGFILE"
	if _pc_trash_orphan_dir "$candidate_path"; then
		_pc_orphan_trash_succeeded "$candidate_path"
		log_worktree_removal_event "$_WTAR_REMOVED" "$_WTAR_PC_CALLER" "$candidate_path" "$reason" "trash"
		return 0
	fi
	_pc_orphan_trash_failed "$candidate_path"
	return 1
}

#######################################
# Set _PC_ORPHAN_REGISTERED_SNAPSHOT to a repo's registered worktree paths from
# one `git worktree list`, newline-delimited and newline-wrapped (GH#41694).
# Without it, classification listed every worktree once per sibling candidate:
# O(n^2) git calls on a host with hundreds of linked worktrees.
#
# Args:
#   $1 - rp_orphan: canonical repo path
# Returns: 0 always (a failed listing leaves the snapshot empty: no shortcut)
#######################################
_pc_orphan_registered_snapshot() {
	local rp_orphan="$1"
	local wt_line="" snapshot=$'\n'
	_PC_ORPHAN_REGISTERED_SNAPSHOT=""
	while IFS= read -r wt_line; do
		if [[ "$wt_line" == "worktree "* ]]; then
			snapshot="${snapshot}${wt_line#worktree }"$'\n'
		fi
	done < <(git -C "$rp_orphan" worktree list --porcelain 2>/dev/null)
	_PC_ORPHAN_REGISTERED_SNAPSHOT="$snapshot"
	return 0
}

#######################################
# Trash stale sibling directories left behind after git worktree metadata loss.
#
# Args:
#   $1 - repos_json: managed repo registry
#   $2 - now_epoch: current Unix timestamp
#   $3 - budget_seconds: optional; stop before the next candidate once spent
#        (0 or empty = unbounded). A stopped pass resumes from the start.
# Outputs: number of directories moved to trash
# Returns: 0 always
#######################################
_pc_cleanup_orphan_sibling_dirs() {
	local repos_json="$1"
	local now_epoch="$2"
	local budget="${3:-0}"
	local moved_count=0 deadline=0
	[[ -f "$repos_json" ]] && command -v jq >/dev/null 2>&1 || { echo 0; return 0; }
	[[ "$budget" =~ ^[0-9]+$ ]] || budget=0
	[[ "$budget" -eq 0 ]] || deadline=$((SECONDS + budget))

	local repo_records_orphan
	repo_records_orphan=$(jq -r '.initialized_repos[] | select((.local_only // false) == false) | [(.path // ""), (.slug // "")] | @tsv' "$repos_json" 2>/dev/null || printf '')

	# Configured and legacy bases (GH#40476), resolved once per pass.
	local scan_base=""
	local -a scan_bases=()
	while IFS= read -r scan_base; do
		[[ -n "$scan_base" ]] && scan_bases+=("$scan_base")
	done < <(_pc_orphan_scan_bases)

	local rp_orphan="" repo_slug_orphan=""
	while IFS=$'\t' read -r rp_orphan repo_slug_orphan; do
		[[ -z "$rp_orphan" ]] && continue
		[[ -d "$rp_orphan/.git" || -f "$rp_orphan/.git" ]] || continue
		local repo_parent="" prefix="" candidate_path="" sibling_dir=""
		local -a sibling_dirs=() prefixes=()
		repo_parent=$(dirname "$rp_orphan")
		[[ -d "$repo_parent" ]] || continue
		sibling_dirs=("$repo_parent")
		for scan_base in ${scan_bases[@]+"${scan_bases[@]}"}; do
			[[ -d "$scan_base" && "$scan_base" != "$repo_parent" ]] && sibling_dirs+=("$scan_base")
		done
		# Collected first: gate commands must never read the prefix list as stdin.
		while IFS= read -r prefix; do
			[[ -n "$prefix" ]] && prefixes+=("$prefix")
		done < <(_pc_orphan_sibling_prefixes "$rp_orphan")
		_pc_orphan_registered_snapshot "$rp_orphan"
		for prefix in ${prefixes[@]+"${prefixes[@]}"}; do
			for sibling_dir in "${sibling_dirs[@]}"; do
				for candidate_path in "$sibling_dir/$prefix"-* "$sibling_dir/$prefix".*; do
					if [[ "$deadline" -gt 0 && "$SECONDS" -ge "$deadline" ]]; then
						echo "[pulse-wrapper] Orphan dir cleanup: ${budget}s budget spent at ${rp_orphan}; the rest resumes next pass" >>"$LOGFILE"
						break 4
					fi
					if _pc_orphan_sibling_try_trash "$rp_orphan" "$repo_slug_orphan" "$prefix" "$candidate_path" "$now_epoch"; then
						moved_count=$((moved_count + 1))
					fi
				done
			done
		done
	done <<<"$repo_records_orphan"
	_PC_ORPHAN_REGISTERED_SNAPSHOT=""

	echo "$moved_count"
	return 0
}

#######################################
# Reclaim localdev branch registrations whose worktrees no longer exist
# (GH#33970). Pulse removes worktrees through several guarded paths, none of
# which deregister localdev routes; one liveness-based prune per repository
# covers all of them, plus registrations left by earlier releases. API-free,
# non-fatal, and a no-op when no localdev branch is registered.
# Args: $1 = repos.json path
#######################################
_pc_prune_localdev_registrations() {
	local repos_json="$1"
	local ports_file="${HOME}/.local-dev-proxy/ports.json"
	local helper="${_PULSE_CLEANUP_SCRIPT_DIR:-${BASH_SOURCE[0]%/*}}/localdev-helper.sh"
	local repo="" output="" line=""
	[[ -f "$ports_file" && -f "$helper" && -f "$repos_json" ]] || return 0
	command -v jq >/dev/null 2>&1 || return 0
	jq -e '[.apps[]? | (.branches // {}) | length] | add // 0 | . > 0' "$ports_file" >/dev/null 2>&1 || return 0
	while IFS= read -r repo; do
		[[ -n "$repo" && -d "$repo" ]] || continue
		git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || continue
		if ! output=$(bash "$helper" branch prune --repo "$repo" 2>&1); then
			printf '[pulse-cleanup] localdev-prune repo=%s failed\n' "$repo" >>"${LOGFILE:-/dev/null}"
			continue
		fi
		while IFS= read -r line; do
			case "$line" in
			"PRUNE_RESULT "*" branches=0 routes=0") ;;
			"PRUNE_RESULT "*) printf '[pulse-cleanup] localdev-prune repo=%s %s\n' "$repo" "${line#PRUNE_RESULT }" >>"${LOGFILE:-/dev/null}" ;;
			esac
		done <<<"$output"
	done < <(jq -r '.initialized_repos[]? | .path // empty' "$repos_json" 2>/dev/null)
	return 0
}

#######################################
# Pass 4: filesystem outliers that are no longer present in git worktree
# metadata are moved to a recoverable trash bucket only; standalone git repos
# and valid gitfile worktrees are skipped. Pass 5: drop localdev branch
# registrations for removed worktrees (logs only, no stdout).
# Args: $1 = repos.json path, $2 = now epoch, $3 = optional Pass 4 budget (s)
# Stdout: number of outlier directories moved
#######################################
_pc_cleanup_outlier_passes() {
	local repos_json="$1"
	local now_epoch="$2"
	local budget="${3:-0}"
	local rc=0
	_pc_cleanup_orphan_sibling_dirs "$repos_json" "$now_epoch" "$budget" || rc=$?
	_pc_prune_localdev_registrations "$repos_json" >/dev/null 2>&1 || true
	return "$rc"
}
