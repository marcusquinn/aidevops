#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#41088: recover linked worktrees left `locked initializing` when
# `git worktree add` was interrupted (timeout, SIGKILL) mid-checkout.
#
# Git holds that lock for the whole checkout and never clears it after a kill.
# `worktree-helper.sh remove` refuses a locked worktree and the shared command
# policy blocks a bare `git worktree unlock`, so this guarded command is the one
# sanctioned recovery. It unlocks only the exact reason `initializing`, only for
# a registration older than a threshold, only when no process owns the path, and
# only after a verified recovery archive exists.

# Minimum age (seconds) of the lock before recovery is allowed.
WORKTREE_INITIALIZING_MIN_AGE_S="${WORKTREE_INITIALIZING_MIN_AGE_S:-300}"
_WT_INIT_LOCK_REASON="initializing"

# shellcheck source=portable-stat.sh
source "${BASH_SOURCE[0]%/*}/portable-stat.sh" || return 1

# Print the lock reason for an exact registered worktree path on stdout.
# Prints nothing for an unlocked worktree. Returns 1 when not registered.
# Args: $1=repo context, $2=absolute worktree path
_wt_init_lock_reason() {
	local repo="$1"
	local target="$2"
	local line="" current="" found=1 reason=""
	while IFS= read -r line; do
		case "$line" in
		"worktree "*)
			current="${line#worktree }"
			;;
		locked | "locked "*)
			if [[ "$current" == "$target" ]]; then
				reason="${line#locked}"
				reason="${reason# }"
			fi
			;;
		"")
			if [[ -n "$current" && "$current" == "$target" ]]; then
				found=0
				printf '%s' "$reason"
				return 0
			fi
			current=""
			reason=""
			;;
		esac
	done < <(
		git -C "$repo" worktree list --porcelain
		printf '\n'
	)
	return "$found"
}

# Print the Git administrative directory for a registered worktree path.
# Args: $1=repo context, $2=absolute worktree path
_wt_init_admin_dir() {
	local repo="$1"
	local target="$2"
	local common="" admin="" recorded=""
	common=$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir) || return 1
	for admin in "$common"/worktrees/*; do
		[[ -f "$admin/gitdir" ]] || continue
		recorded=$(<"$admin/gitdir")
		if [[ "${recorded%/.git}" == "$target" ]]; then
			printf '%s' "$admin"
			return 0
		fi
	done
	return 1
}

# Age in seconds of a file, or empty when unreadable. Portable GNU/BSD stat.
_wt_init_file_age() {
	local file="$1"
	local mtime=""
	mtime=$(_stat_batch '%Y' "$file") || return 1
	[[ "$mtime" =~ ^[0-9]+$ ]] || return 1
	printf '%s' "$(($(date +%s) - mtime))"
	return 0
}

# Return 0 when any process has its cwd inside the path or a git process names
# it in its arguments. Unreadable evidence counts as live (fail closed).
# Args: $1=absolute worktree path
_wt_init_path_has_live_process() {
	local target="$1"
	local proc="" cwd="" pid="" rest="" first="" base=""
	if [[ -d /proc/self ]]; then
		for proc in /proc/[0-9]*; do
			cwd=$(readlink "$proc/cwd" 2>/dev/null) || continue
			if [[ "$cwd" == "$target" || "$cwd" == "$target"/* ]]; then
				return 0
			fi
		done
	elif command -v lsof >/dev/null 2>&1; then
		[[ -z "$(lsof -t +D "$target" 2>/dev/null)" ]] || return 0
	else
		return 0
	fi
	while read -r pid rest; do
		[[ "$pid" == "$$" ]] && continue
		first="${rest%% *}"
		base="${first##*/}"
		[[ "$base" == git || "$base" == git-* ]] || continue
		[[ "$rest" == *"$target"* ]] && return 0
	done < <(ps -axo pid=,args= 2>/dev/null)
	return 1
}

# Print the sanctioned recovery command when a failed add left an initializing
# lock on this exact path. Silent otherwise. Always returns 0.
# Args: $1=repo context, $2=worktree path
worktree_report_initializing_lock() {
	local repo="$1"
	local path="$2"
	local reason="" abs=""
	abs=$(cd -- "$(dirname -- "$path")" 2>/dev/null && pwd -P) || return 0
	abs="${abs}/$(basename -- "$path")"
	reason=$(_wt_init_lock_reason "$repo" "$abs") || return 0
	[[ "$reason" == "$_WT_INIT_LOCK_REASON" ]] || return 0
	printf 'Worktree creation was interrupted and left %s locked as initializing.\n' "$abs" >&2
	printf 'Recovery (after the lock is older than %ss): worktree-helper.sh recover-initializing %q\n' \
		"$WORKTREE_INITIALIZING_MIN_AGE_S" "$abs" >&2
	return 0
}

# Guarded recovery of a worktree locked `initializing`.
# Usage: worktree-helper.sh recover-initializing <path>
cmd_recover_initializing() {
	local requested="${1:-}"
	[[ $# -eq 1 && -n "$requested" ]] || {
		printf '%s\n' "Usage: worktree-helper.sh recover-initializing <path>" >&2
		return 1
	}
	local repo="" target="" reason="" admin="" age="" archive=""
	repo=$(get_repo_root) || {
		printf 'recover-initializing refused: not in a git repository\n' >&2
		return 1
	}
	if [[ -d "$requested" ]]; then
		target=$(cd -- "$requested" && pwd -P) || return 1
	else
		target=$(cd -- "$(dirname -- "$requested")" 2>/dev/null && pwd -P) || {
			printf 'recover-initializing refused: parent directory not found\n' >&2
			return 1
		}
		target="${target}/$(basename -- "$requested")"
	fi
	if ! reason=$(_wt_init_lock_reason "$repo" "$target"); then
		printf 'recover-initializing refused: path is not a registered worktree: %s\n' "$target" >&2
		return 1
	fi
	if [[ "$reason" != "$_WT_INIT_LOCK_REASON" ]]; then
		printf 'recover-initializing refused: lock reason is %q, not exactly "initializing"\n' "$reason" >&2
		return 1
	fi
	admin=$(_wt_init_admin_dir "$repo" "$target") || {
		printf 'recover-initializing refused: Git administrative directory not found\n' >&2
		return 1
	}
	age=$(_wt_init_file_age "$admin/locked") || {
		printf 'recover-initializing refused: lock age unreadable\n' >&2
		return 1
	}
	if ((age < WORKTREE_INITIALIZING_MIN_AGE_S)); then
		printf 'recover-initializing refused: lock is %ss old; minimum is %ss\n' \
			"$age" "$WORKTREE_INITIALIZING_MIN_AGE_S" >&2
		return 1
	fi
	if _wt_init_path_has_live_process "$target"; then
		printf 'recover-initializing refused: a live process holds the path or a git process names it\n' >&2
		return 1
	fi
	# Every guard has passed, so the lock is stale. The archive producer refuses
	# any locked worktree, so unlock, then archive; on archive failure restore the
	# exact lock and preserve the source. Nothing is removed before the archive
	# is verified.
	# Like canonical-recovery-helper.sh, use resolved native Git only for this
	# sanctioned mutation sequence. Do not exempt the caller or alter its PATH.
	local native_git=""
	# shellcheck source=runtime-env.sh
	AIDEVOPS_RUNTIME_ENV_LIBRARY_ONLY=1 source "${BASH_SOURCE[0]%/*}/runtime-env.sh" || return 1
	native_git=$(aidevops_resolve_native_git) || return 1
	"$native_git" -C "$repo" worktree unlock "$target" || return 1
	if [[ -e "$target" || -L "$target" ]]; then
		if ! archive_worktree_path_recoverably "$target" "${SCRIPT_NAME:-worktree-helper.sh}" \
			"recover-initializing"; then
			"$native_git" -C "$repo" worktree lock --reason "$_WT_INIT_LOCK_REASON" "$target" || true
			printf 'recover-initializing refused: recovery archive could not be captured; source preserved\n' >&2
			return 1
		fi
		archive="${WORKTREE_RECOVERABLE_ARCHIVE_PATH:-}"
		if [[ -z "$archive" || ! -e "$archive" ]]; then
			"$native_git" -C "$repo" worktree lock --reason "$_WT_INIT_LOCK_REASON" "$target" || true
			printf 'recover-initializing refused: recovery archive not verified; source preserved\n' >&2
			return 1
		fi
		printf 'Recovery archive: %s\n' "$archive"
	fi
	"$native_git" -C "$repo" worktree remove --force "$target" 2>/dev/null || true
	# A partial checkout can leave a directory Git declines to remove.
	if [[ -d "$target" && ! -L "$target" ]]; then
		rm -rf -- "$target" || return 1
	fi
	"$native_git" -C "$repo" worktree prune || return 1
	if _wt_init_lock_reason "$repo" "$target" >/dev/null || [[ -e "$target" || -e "$admin" ]]; then
		printf 'recover-initializing failed: registration or directory remains for %s\n' "$target" >&2
		return 1
	fi
	unregister_worktree "$target" >/dev/null 2>&1 || true
	printf 'Recovered interrupted worktree: %s\n' "$target"
	return 0
}
