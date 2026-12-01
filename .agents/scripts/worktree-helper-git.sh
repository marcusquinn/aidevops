#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2034,SC2155
# =============================================================================
# Worktree Helper -- Git Utilities Sub-Library
# =============================================================================
# Core git query helpers and stale remote branch detection/handling.
# These functions are used across multiple commands (add, list, status, clean).
#
# Usage: source "${SCRIPT_DIR}/worktree-helper-git.sh"
#
# Dependencies:
#   - shared-constants.sh (colour vars, print_* helpers)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_WORKTREE_GIT_LIB_LOADED:-}" ]] && return 0
_WORKTREE_GIT_LIB_LOADED=1

# Defensive SCRIPT_DIR fallback
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

# --- Git Query Helpers ---

get_repo_root() {
	git rev-parse --show-toplevel 2>/dev/null || echo ""
}

# Get the repository name (basename of the repo root directory).
get_repo_name() {
	local root
	root=$(get_repo_root)
	if [[ -n "$root" ]]; then
		basename "$root"
	fi
}

# Get the current branch name, or empty string if detached/unavailable.
get_current_branch() {
	git branch --show-current 2>/dev/null || echo ""
}

# Resolve owner/repo from the origin remote when it is hosted on GitHub.
_origin_github_slug() {
	local origin_url=""
	local slug=""
	origin_url=$(git remote get-url origin 2>/dev/null || true)
	[[ -z "$origin_url" ]] && return 1

	case "$origin_url" in
	git@github.com:*)
		slug="${origin_url#git@github.com:}"
		;;
	ssh://git@github.com/*)
		slug="${origin_url#ssh://git@github.com/}"
		;;
	https://github.com/*)
		slug="${origin_url#https://github.com/}"
		;;
	http://github.com/*)
		slug="${origin_url#http://github.com/}"
		;;
	*)
		return 1
		;;
	esac
	slug="${slug%%\?*}"
	slug="${slug%%#*}"
	slug="${slug%/}"
	slug="${slug%.git}"
	if [[ -n "$slug" && "$slug" == */* ]]; then
		printf '%s\n' "$slug"
		return 0
	fi
	return 1
}

# Resolve a cached default branch from repos.json for the current origin slug.
_repos_json_default_branch() {
	local repo_slug="$1"
	local repos_json="${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}"
	local default_branch=""
	[[ -n "$repo_slug" ]] || return 1
	[[ -f "$repos_json" ]] || return 1
	command -v jq >/dev/null 2>&1 || return 1

	default_branch=$(jq -r --arg slug "$repo_slug" '
		first(.initialized_repos[]? | select(.slug == $slug) | .default_branch // empty) // empty
	' "$repos_json" 2>/dev/null || true)
	if [[ -n "$default_branch" && "$default_branch" != "null" ]]; then
		printf '%s\n' "$default_branch"
		return 0
	fi
	return 1
}

# Resolve the GitHub default branch via REST without GraphQL cost.
_github_default_branch() {
	local repo_slug="$1"
	local default_branch=""
	[[ -n "$repo_slug" ]] || return 1
	command -v gh >/dev/null 2>&1 || return 1

	default_branch=$(gh api "repos/${repo_slug}" --jq '.default_branch // empty' 2>/dev/null || true)
	if [[ -n "$default_branch" && "$default_branch" != "null" ]]; then
		printf '%s\n' "$default_branch"
		return 0
	fi
	return 1
}

# Resolve the default branch from `git remote show origin` when origin/HEAD is unset.
_remote_show_default_branch() {
	local default_branch=""
	default_branch=$(git remote show origin 2>/dev/null | sed -n 's/^[[:space:]]*HEAD branch: //p' | head -1 || true)
	if [[ -n "$default_branch" && "$default_branch" != "(unknown)" ]]; then
		printf '%s\n' "$default_branch"
		return 0
	fi
	return 1
}

# Resolve the remote's current default branch from live sources only (GitHub
# API, then `git remote show origin`). Cached pointers (origin/HEAD, repos.json)
# are skipped because they can name a branch upstream has deleted (GH#40916).
get_live_default_branch() {
	local repo_slug=""
	local default_branch=""
	repo_slug=$(_origin_github_slug || true)
	if [[ -n "$repo_slug" ]]; then
		default_branch=$(_github_default_branch "$repo_slug" || true)
	fi
	if [[ -z "$default_branch" ]]; then
		default_branch=$(_remote_show_default_branch || true)
	fi
	[[ -n "$default_branch" ]] || return 1
	printf '%s\n' "$default_branch"
	return 0
}

# Return 0 only when origin answers and confirms the branch is absent
# (`git ls-remote --exit-code` exit 2). Network, auth or timeout failures
# return 1 so callers keep their existing behaviour on an offline runner.
origin_branch_confirmed_absent() {
	local branch="$1"
	local ls_rc=0
	[[ -n "$branch" ]] || return 1
	GIT_TERMINAL_PROMPT=0 git ls-remote --exit-code --heads origin "refs/heads/${branch}" >/dev/null 2>&1 || ls_rc=$?
	[[ "$ls_rc" -eq 2 ]] && return 0
	return 1
}

# Get the default branch (GH#3797, GH#22037).
# Checks remote HEAD first, then configured/API metadata before local name fallbacks.
get_default_branch() {
	# Try origin first, then any other remote HEAD
	local default_branch=""
	local remote
	local repo_slug=""
	default_branch=$(git symbolic-ref "refs/remotes/origin/HEAD" 2>/dev/null | sed 's@^refs/remotes/origin/@@')
	# A pruned fetch leaves origin/HEAD dangling when upstream deletes its target;
	# fall through to the metadata sources instead of returning it (GH#40916).
	if [[ -n "$default_branch" ]] &&
		git show-ref --verify --quiet "refs/remotes/origin/${default_branch}" 2>/dev/null; then
		echo "$default_branch"
		return 0
	fi
	default_branch=""
	for remote in $(git remote 2>/dev/null); do
		[[ "$remote" == "origin" ]] && continue
		default_branch=$(git symbolic-ref "refs/remotes/${remote}/HEAD" 2>/dev/null | sed "s@^refs/remotes/${remote}/@@")
		if [[ -n "$default_branch" ]]; then
			echo "$default_branch"
			return 0
		fi
	done
	repo_slug=$(_origin_github_slug || true)
	if [[ -n "$repo_slug" ]]; then
		default_branch=$(_repos_json_default_branch "$repo_slug" || true)
		if [[ -n "$default_branch" ]]; then
			echo "$default_branch"
			return 0
		fi

		default_branch=$(_github_default_branch "$repo_slug" || true)
		if [[ -n "$default_branch" ]]; then
			echo "$default_branch"
			return 0
		fi
	fi
	default_branch=$(_remote_show_default_branch || true)
	if [[ -n "$default_branch" ]]; then
		echo "$default_branch"
		return 0
	fi

	# Fallback: check if main or master exists
	if git show-ref --verify --quiet refs/heads/main 2>/dev/null; then
		echo "main"
	elif git show-ref --verify --quiet refs/heads/master 2>/dev/null; then
		echo "master"
	else
		# Last resort default
		echo "main"
	fi
	return 0
}

# Check if the current directory is the main (non-linked) worktree.
# Returns 0 if main worktree, 1 if linked worktree.
is_main_worktree() {
	local git_dir
	git_dir=$(git rev-parse --git-dir 2>/dev/null)
	# Main worktree has .git as a directory, linked worktrees have .git as a file
	[[ -d "$git_dir" ]] && [[ "$git_dir" == ".git" || "$git_dir" == "$(get_repo_root)/.git" ]]
}

# List remote-tracking refs for a branch across all remotes.
# Outputs one refname per line (format: refs/remotes/<remote>/<branch>).
# Centralises the git for-each-ref glob so callers don't repeat the pattern.
_remote_refs_for_branch() {
	local branch="$1"
	git for-each-ref --format='%(refname)' "refs/remotes/*/$branch" 2>/dev/null
}

# Get the remote name for a branch (from git config or remote-tracking refs).
# Outputs the remote name (e.g., "origin", "upstream") or empty string if none.
# Prefers the configured upstream remote; falls back to scanning all remotes.
_get_branch_remote() {
	local branch="$1"
	# Prefer configured upstream
	local configured_remote
	configured_remote=$(git config "branch.$branch.remote" 2>/dev/null || echo "")
	if [[ -n "$configured_remote" ]]; then
		echo "$configured_remote"
		return 0
	fi
	# Fallback: prefer origin before checking other remotes for predictability
	local ref
	ref=$(git for-each-ref --format='%(refname)' "refs/remotes/origin/$branch" 2>/dev/null)
	if [[ -z "$ref" ]]; then
		ref=$(_remote_refs_for_branch "$branch" | head -1)
	fi
	if [[ -n "$ref" ]]; then
		# Extract remote name from refs/remotes/<remote>/<branch>
		local remote_name
		remote_name="${ref#refs/remotes/}"
		remote_name="${remote_name%%/*}"
		echo "$remote_name"
		return 0
	fi
	return 1
}

# Check if a branch exists on any remote.
# Returns 0 (true) if refs/remotes/<any>/<branch> exists, 1 otherwise.
_branch_exists_on_any_remote() {
	local branch="$1"
	local refs=""
	# Capture instead of piping into grep -q: an early-exiting reader can SIGPIPE
	# the producer and report a false negative under pipefail (SC2337).
	refs=$(_remote_refs_for_branch "$branch") || refs=""
	[[ -n "$refs" ]] && return 0
	return 1
}

# Check if a branch was ever pushed to remote
# Returns 0 (true) if branch has upstream or remote tracking
# Returns 1 (false) if branch was never pushed
branch_was_pushed() {
	local branch="$1"
	# Has upstream configured
	if git config "branch.$branch.remote" &>/dev/null; then
		return 0
	fi
	# Has remote tracking branch on any remote (not just origin)
	if _branch_exists_on_any_remote "$branch"; then
		return 0
	fi
	return 1
}

# Check if a stale remote branch exists for a branch name (t1060, GH#3797)
# A "stale remote" means refs/remotes/<remote>/$branch exists but no local branch does.
# This typically happens when a branch was merged via PR (remote deleted) but the
# local remote-tracking ref wasn't pruned, or when re-using a branch name.
# Checks all remotes, not just origin.
# Returns 0 if stale remote exists, 1 otherwise.
# Outputs: "<remote>|merged" or "<remote>|unmerged".
check_stale_remote_branch() {
	local branch="$1"

	# Only relevant if no local branch exists but remote ref does
	if branch_exists "$branch"; then
		return 1
	fi

	# Find the remote that has this branch (check all remotes, not just origin)
	local ref
	ref=$(_remote_refs_for_branch "$branch" | head -1)
	if [[ -z "$ref" ]]; then
		return 1
	fi

	# Extract remote name from refs/remotes/<remote>/<branch>
	local stale_remote
	stale_remote="${ref#refs/remotes/}"
	stale_remote="${stale_remote%%/*}"

	# Remote ref exists without a local branch — check if it's merged
	local default_branch
	default_branch=$(get_default_branch)
	local merged_remote_refs=""
	merged_remote_refs=$(git branch -r --merged "$default_branch" 2>/dev/null) || merged_remote_refs=""
	if grep -q "${stale_remote}/$branch$" <<<"$merged_remote_refs"; then
		echo "${stale_remote}|merged"
	else
		echo "${stale_remote}|unmerged"
	fi
	return 0
}

# Delete a stale remote ref and prune local tracking ref (GH#3797)
# Internal helper to avoid repeating the same 3-line pattern
# Args: $1=branch, $2=message, $3=remote (defaults to "origin")
_delete_stale_remote_ref() {
	local branch="$1"
	local message="$2"
	local remote="${3:-origin}"

	echo -e "${BLUE}${message}${NC}"
	git push "$remote" --delete "$branch" 2>/dev/null || true
	git fetch --prune "$remote" 2>/dev/null || true
	echo -e "${GREEN}Deleted ${remote}/$branch${NC}"
}

# Handle a merged stale remote branch (interactive or headless).
# Args: $1=branch, $2=stale_remote, $3=remote_commit
# Returns 0 to proceed, 1 to abort.
_handle_stale_merged() {
	local branch="$1"
	local stale_remote="$2"
	local remote_commit="$3"

	echo -e "${YELLOW}Stale remote branch detected: ${stale_remote}/$branch (already merged)${NC}"
	echo -e "  Last commit: $remote_commit"

	if [[ -t 0 ]]; then
		echo ""
		echo -e "Options:"
		echo -e "  1) Delete stale remote ref and continue (recommended)"
		echo -e "  2) Continue without deleting"
		echo -e "  3) Abort"
		read -rp "Choice [1]: " choice
		choice="${choice:-1}"
		case "$choice" in
		1) _delete_stale_remote_ref "$branch" "Deleting stale remote ref..." "$stale_remote" ;;
		2) echo -e "${YELLOW}Proceeding without deleting stale remote${NC}" ;;
		3)
			echo -e "${RED}Aborted${NC}"
			return 1
			;;
		*)
			echo -e "${RED}Invalid choice, aborting${NC}"
			return 1
			;;
		esac
	else
		# go for it — headless mode can safely auto-delete merged stale refs
		_delete_stale_remote_ref "$branch" "Headless mode: auto-deleting merged stale remote ref..." "$stale_remote"
	fi

	return 0
}

# Handle an unmerged stale remote branch (interactive or headless).
# GH#33194: an unmerged remote ref (e.g. an open PR head) must never be
# deleted here — the "stale, offer to delete" prompt applies only to
# already-merged remotes (_handle_stale_merged). The caller (cmd_add) checks
# out the branch directly on this remote ref instead of basing a new local
# branch on origin/<default>, so there is no divergence to warn about.
# Args: $1=branch, $2=stale_remote, $3=remote_commit
# Returns 0 to proceed (always — informational only).
_handle_stale_unmerged() {
	local branch="$1"
	local stale_remote="$2"
	local remote_commit="$3"

	echo -e "${BLUE}Unmerged remote branch detected: ${stale_remote}/$branch${NC}"
	echo -e "  Last commit: $remote_commit"
	echo -e "${BLUE}Worktree will be checked out on ${stale_remote}/$branch${NC}"

	return 0
}

# Resolve the ref for an unmerged remote branch (GH#33194) so cmd_add can
# check it out directly instead of basing a new local branch on
# origin/<default> and diverging from an open PR head. Outputs
# "<remote>/<branch>" on success. Returns 1 when no remote ref exists or it
# is already merged (the existing origin/<default> base path applies then).
_unmerged_remote_branch_ref() {
	local branch="$1"
	local stale_result=""
	stale_result=$(check_stale_remote_branch "$branch") || return 1
	local stale_remote="${stale_result%%|*}"
	local stale_status="${stale_result##*|}"
	[[ "$stale_status" == "unmerged" ]] || return 1
	printf '%s/%s\n' "$stale_remote" "$branch"
	return 0
}

# Handle stale remote branch before creating a new local branch (t1060)
# In interactive mode: warns user and offers to delete.
# In headless mode (no tty): auto-deletes if merged, warns and proceeds if unmerged.
# Returns 0 to proceed with branch creation, 1 to abort.
handle_stale_remote_branch() {
	local branch="$1"
	local stale_result
	stale_result=$(check_stale_remote_branch "$branch") || return 0

	# Parse "remote|status" from check_stale_remote_branch
	local stale_remote="${stale_result%%|*}"
	local stale_status="${stale_result##*|}"

	local remote_commit
	remote_commit=$(git rev-parse --short "refs/remotes/${stale_remote}/$branch" 2>/dev/null || echo "unknown")

	if [[ "$stale_status" == "merged" ]]; then
		_handle_stale_merged "$branch" "$stale_remote" "$remote_commit" || return 1
	else
		_handle_stale_unmerged "$branch" "$stale_remote" "$remote_commit" || return 1
	fi

	return 0
}
