#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Resolve, protect and maintain persistent linked worktrees for host-qualified
# Buzz main agents.
#
# Persistent agent homes live in their own base (default ${HOME}/Git/_worktrees-buzz)
# and carry a Git worktree lock, so generic worktree cleanup never treats an
# agent home that commits nothing as merged work (GH#41521). Buzz maintenance
# owns their lifecycle: `status` reports drift and `maintain` repairs locks.

set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
WORKTREE_HELPER="${AIDEVOPS_BUZZ_WORKTREE_MANAGER:-${SCRIPT_DIR}/worktree-helper.sh}"
BUZZ_LOCK_REASON="aidevops persistent Buzz agent home (GH#41521); release with team-interface-buzz-worktree.sh"
# Project validation uses a PATH Git the caller cannot modify (binary and
# directory chain not user-writable), never a user-owned or shim Git.
# shellcheck source=runtime-env.sh
source "${SCRIPT_DIR}/runtime-env.sh"
# shellcheck source=worktree-paths.sh
source "${SCRIPT_DIR}/worktree-paths.sh"
REAL_GIT=$(aidevops_resolve_trusted_tool git) || {
	printf 'team-interface-buzz-worktree: no trusted git found on PATH\n' >&2
	exit 1
}

# Report counters for status/maintain.
BUZZ_REPORT_ATTENTION=0
BUZZ_REPORT_TOTAL=0
BUZZ_REPORT_RELOCKED=0
BUZZ_REPORT_MIGRATED=0
BUZZ_SEEN_PATHS=""

fail() {
	local message="$1"
	printf 'team-interface-buzz-worktree: %s\n' "$message" >&2
	return 1
}

warn() {
	local message="$1"
	printf 'team-interface-buzz-worktree: warning: %s\n' "$message" >&2
	return 0
}

canonical_git_path() {
	local project_root="$1"
	local selector="$2"
	"$REAL_GIT" -C "$project_root" rev-parse --path-format=absolute "$selector" 2>/dev/null
	return $?
}

is_linked_worktree() {
	local project_root="$1"
	local git_dir=""
	local common_dir=""
	git_dir=$(canonical_git_path "$project_root" --git-dir) || return 1
	common_dir=$(canonical_git_path "$project_root" --git-common-dir) || return 1
	[[ "$git_dir" != "$common_dir" ]]
	return $?
}

validate_slug() {
	local value="$1"
	local label="$2"
	if [[ ! "$value" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]]; then
		fail "$label is invalid"
		return 1
	fi
	return 0
}

validate_resolved_worktree() {
	local canonical_root="$1"
	local worktree="$2"
	local expected_branch="$3"
	local canonical_common=""
	local worktree_common=""
	local actual_branch=""
	[[ -d "$worktree" && ! -L "$worktree" ]] || return 1
	canonical_common=$(canonical_git_path "$canonical_root" --git-common-dir) || return 1
	worktree_common=$(canonical_git_path "$worktree" --git-common-dir) || return 1
	actual_branch=$("$REAL_GIT" -C "$worktree" branch --show-current 2>/dev/null) || return 1
	[[ "$canonical_common" == "$worktree_common" && "$actual_branch" == "$expected_branch" ]] || return 1
	return 0
}

# Succeeds when the linked worktree carries a Git worktree lock.
worktree_is_locked() {
	local worktree="$1"
	local admin_dir=""
	admin_dir=$(canonical_git_path "$worktree" --git-dir) || return 1
	[[ -f "${admin_dir}/locked" ]] && return 0
	return 1
}

# Lock an agent home so every cleanup path that honours git-worktree-locked
# preserves it. Idempotent; the lock is taken from inside the linked worktree.
lock_agent_worktree() {
	local worktree="$1"
	worktree_is_locked "$worktree" && return 0
	"$REAL_GIT" -C "$worktree" worktree lock --reason "$BUZZ_LOCK_REASON" "$worktree" >/dev/null 2>&1 || {
		worktree_is_locked "$worktree" && return 0
		return 1
	}
	return 0
}

# Prints a directory path when it is safe to use as the Buzz base, creating it
# on first use. Refuses symlinks and non-directories.
ensure_buzz_base() {
	local base=""
	base=$(aidevops_buzz_worktree_base_dir_configured)
	[[ "$base" == /?* ]] || {
		fail "Buzz worktree base must be an absolute path"
		return 1
	}
	base="${base%/}"
	if [[ -L "$base" || (-e "$base" && ! -d "$base") ]]; then
		fail "Buzz worktree base is not a plain directory"
		return 1
	fi
	mkdir -p "$base" || {
		fail "Buzz worktree base could not be created"
		return 1
	}
	printf '%s\n' "$base"
	return 0
}

create_agent_worktree() {
	local canonical_root="$1"
	local branch="$2"
	local worktree="$3"
	[[ -x "$WORKTREE_HELPER" && ! -L "$WORKTREE_HELPER" ]] || {
		fail "canonical worktree manager is unavailable"
		return 1
	}
	(
		cd "$canonical_root" || exit 1
		AIDEVOPS_SESSION_ORIGIN=interactive "$WORKTREE_HELPER" add "$branch" "$worktree" >&2
	) || return 1
	return 0
}

resolve_agent_worktree() {
	local project_root="$1"
	local agent_slug="$2"
	local host_slug="$3"
	local canonical_root="" repository_name="" buzz_base="" legacy_base=""
	local branch="" name="" worktree="" legacy=""

	[[ "$project_root" == /* && -d "$project_root" && ! -L "$project_root" ]] || {
		fail "project root must be an absolute non-symlink directory"
		return 1
	}
	canonical_root=$("$REAL_GIT" -C "$project_root" rev-parse --show-toplevel 2>/dev/null) || {
		fail "project root is not a Git worktree"
		return 1
	}
	canonical_root=$(cd "$canonical_root" && pwd -P) || return 1
	[[ "$canonical_root" == "$project_root" ]] || {
		fail "project root must be the Git worktree root"
		return 1
	}
	validate_slug "$agent_slug" "agent slug" || return 1
	validate_slug "$host_slug" "host slug" || return 1
	if is_linked_worktree "$canonical_root"; then
		printf '%s\n' "$canonical_root"
		return 0
	fi

	repository_name=$(basename "$canonical_root")
	branch="buzz/${host_slug}/${agent_slug}"
	name="${repository_name}-buzz-${host_slug}-${agent_slug}"
	buzz_base=$(ensure_buzz_base) || return 1
	worktree="${buzz_base}/${name}"
	legacy_base=$(aidevops_worktree_base_dir_configured)
	legacy="${legacy_base%/}/${name}"
	# Homes created before GH#41521 stay where they are until an explicit
	# `maintain --migrate`; moving a live agent home would break its process.
	if [[ ! -e "$worktree" && "$legacy" != "$worktree" ]] &&
		validate_resolved_worktree "$canonical_root" "$legacy" "$branch"; then
		worktree="$legacy"
	elif [[ ! -d "$worktree" ]]; then
		create_agent_worktree "$canonical_root" "$branch" "$worktree" || return 1
	fi
	validate_resolved_worktree "$canonical_root" "$worktree" "$branch" || {
		fail "resolved agent worktree does not match its repository and branch binding"
		return 1
	}
	lock_agent_worktree "$worktree" || warn "agent worktree lock could not be applied; run: aidevops buzz worktrees maintain"
	(cd "$worktree" && pwd -P)
	return $?
}

# --- status / maintain -------------------------------------------------------

registered_repo_paths() {
	local repos_json="${AIDEVOPS_REPOS_JSON:-${HOME:-}/.config/aidevops/repos.json}"
	local path=""
	[[ -f "$repos_json" ]] && command -v jq >/dev/null 2>&1 || return 0
	while IFS= read -r path; do
		[[ -n "$path" ]] || continue
		path=$(aidevops_expand_home_path "$path")
		[[ -d "$path" ]] || continue
		printf '%s\n' "$path"
	done < <(jq -r '.initialized_repos[]?.path // empty' "$repos_json" 2>/dev/null || true)
	return 0
}

remote_default_ref() {
	local worktree="$1"
	local ref=""
	ref=$("$REAL_GIT" -C "$worktree" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null) || ref="origin/main"
	"$REAL_GIT" -C "$worktree" rev-parse --verify --quiet "${ref}^{commit}" >/dev/null 2>&1 || return 1
	printf '%s\n' "$ref"
	return 0
}

path_inside() {
	local path="$1"
	local dir="$2"
	[[ -n "$dir" ]] || return 1
	case "$path" in "${dir%/}"/*) return 0 ;; esac
	return 1
}

# Succeeds when a live process has its working directory inside PATH. Fails
# closed (reports in use) when process visibility is unavailable.
worktree_in_use() {
	local worktree="$1"
	local rows="" line=""
	command -v lsof >/dev/null 2>&1 || return 0
	rows=$(lsof -n -Fn -d cwd 2>/dev/null) || [[ -n "$rows" ]] || return 0
	while IFS= read -r line; do
		[[ "$line" == n* ]] || continue
		line="${line#n}"
		[[ "$line" == "$worktree" ]] && return 0
		path_inside "$line" "$worktree" && return 0
	done <<<"$rows"
	return 1
}

# Move a legacy agent home into the Buzz base while nothing runs in it.
migrate_agent_worktree() {
	local repo="$1"
	local worktree="$2"
	local buzz_base="$3"
	local target="${buzz_base}/${worktree##*/}"
	[[ ! -e "$target" ]] || return 1
	worktree_in_use "$worktree" && return 1
	if worktree_is_locked "$worktree"; then
		"$REAL_GIT" -C "$repo" worktree unlock "$worktree" >/dev/null 2>&1 || return 1
	fi
	if ! "$REAL_GIT" -C "$repo" worktree move "$worktree" "$target" >/dev/null 2>&1; then
		lock_agent_worktree "$worktree" || true
		return 1
	fi
	lock_agent_worktree "$target" || true
	printf '%s\n' "$target"
	return 0
}

seen_path() {
	local path="$1"
	case $'\n'"$BUZZ_SEEN_PATHS" in *$'\n'"$path"$'\n'*) return 0 ;; esac
	return 1
}

report_line() {
	local state="$1"
	local worktree="$2"
	local branch="$3"
	local details="$4"
	printf '%-9s %s [%s] %s\n' "$state" "$worktree" "$branch" "$details"
	return 0
}

# Assess one registered Buzz agent home and apply maintain-mode repairs.
assess_agent_worktree() {
	local repo="$1" worktree="$2" branch="$3" prunable="$4" mode="$5" migrate="$6" buzz_base="$7"
	local issues="" info="" default_ref="" ahead="" behind="" moved=""
	seen_path "$worktree" && return 0
	BUZZ_REPORT_TOTAL=$((BUZZ_REPORT_TOTAL + 1))
	BUZZ_SEEN_PATHS="${BUZZ_SEEN_PATHS}${worktree}"$'\n'
	if [[ "$prunable" == true || ! -d "$worktree" ]]; then
		BUZZ_REPORT_ATTENTION=$((BUZZ_REPORT_ATTENTION + 1))
		report_line attention "$worktree" "$branch" "missing-directory (recreated on next agent start; git worktree prune clears the stale entry)"
		return 0
	fi
	if ! path_inside "$worktree" "$buzz_base"; then
		if [[ "$mode" == maintain && "$migrate" == true ]] && moved=$(migrate_agent_worktree "$repo" "$worktree" "$buzz_base"); then
			BUZZ_REPORT_MIGRATED=$((BUZZ_REPORT_MIGRATED + 1))
			info="${info} migrated-from=${worktree}"
			worktree="$moved"
			BUZZ_SEEN_PATHS="${BUZZ_SEEN_PATHS}${worktree}"$'\n'
		else
			issues="${issues} legacy-location(run maintain --migrate with the agent stopped)"
		fi
	fi
	if ! worktree_is_locked "$worktree"; then
		if [[ "$mode" == maintain ]] && lock_agent_worktree "$worktree"; then
			BUZZ_REPORT_RELOCKED=$((BUZZ_REPORT_RELOCKED + 1))
			info="${info} relocked"
		else
			issues="${issues} unlocked"
		fi
	else
		info="${info} locked"
	fi
	if default_ref=$(remote_default_ref "$worktree"); then
		ahead=$("$REAL_GIT" -C "$worktree" rev-list --count "${default_ref}..HEAD" 2>/dev/null || printf '?')
		behind=$("$REAL_GIT" -C "$worktree" rev-list --count "HEAD..${default_ref}" 2>/dev/null || printf '?')
		info="${info} ahead=${ahead} behind=${behind}"
		[[ "$ahead" == 0 || "$ahead" == "?" ]] || issues="${issues} unpublished-commits=${ahead}"
	fi
	local changes=""
	changes=$("$REAL_GIT" -C "$worktree" status --porcelain 2>/dev/null || true)
	[[ -z "$changes" ]] || info="${info} dirty"
	if [[ -n "$issues" ]]; then
		BUZZ_REPORT_ATTENTION=$((BUZZ_REPORT_ATTENTION + 1))
		report_line attention "$worktree" "$branch" "${issues# }${info:+ |}${info}"
	else
		report_line ok "$worktree" "$branch" "${info# }"
	fi
	return 0
}

# Walk one repository's registered worktrees and assess its Buzz agent homes.
scan_repo_worktrees() {
	local repo="$1" mode="$2" migrate="$3" buzz_base="$4"
	local porcelain="" line="" path="" branch="" prunable=false
	porcelain=$("$REAL_GIT" -C "$repo" worktree list --porcelain 2>/dev/null) || return 0
	while IFS= read -r line; do
		case "$line" in
		"worktree "*)
			path="${line#worktree }"
			branch=""
			prunable=false
			;;
		"branch refs/heads/"*) branch="${line#branch refs/heads/}" ;;
		prunable*) prunable=true ;;
		"")
			if [[ -n "$path" ]] && { aidevops_is_buzz_agent_branch "$branch" || path_inside "$path" "$buzz_base"; }; then
				assess_agent_worktree "$repo" "$path" "${branch:-detached}" "$prunable" "$mode" "$migrate" "$buzz_base"
			fi
			path=""
			;;
		esac
	done <<<"${porcelain}"$'\n'
	return 0
}

# Directories in the Buzz base that no registered repository owns.
report_orphan_directories() {
	local buzz_base="$1"
	local entry=""
	[[ -d "$buzz_base" ]] || return 0
	for entry in "$buzz_base"/*; do
		[[ -e "$entry" || -L "$entry" ]] || continue
		seen_path "$entry" && continue
		BUZZ_REPORT_TOTAL=$((BUZZ_REPORT_TOTAL + 1))
		BUZZ_REPORT_ATTENTION=$((BUZZ_REPORT_ATTENTION + 1))
		report_line attention "$entry" "unregistered" "orphan-directory (not a registered worktree; review before removing)"
	done
	return 0
}

# status: report only. maintain: also relock (and migrate with --migrate).
# Exit 0 when every agent home is healthy, 1 when any needs attention.
report_agent_worktrees() {
	local mode="$1"
	local migrate="$2"
	local buzz_base="" repo=""
	buzz_base=$(aidevops_buzz_worktree_base_dir_configured)
	buzz_base="${buzz_base%/}"
	printf 'Buzz agent worktree base: %s\n' "$buzz_base"
	while IFS= read -r repo; do
		[[ -n "$repo" ]] || continue
		scan_repo_worktrees "$repo" "$mode" "$migrate" "$buzz_base"
	done < <(registered_repo_paths)
	report_orphan_directories "$buzz_base"
	printf 'Summary: total=%s attention=%s relocked=%s migrated=%s\n' \
		"$BUZZ_REPORT_TOTAL" "$BUZZ_REPORT_ATTENTION" "$BUZZ_REPORT_RELOCKED" "$BUZZ_REPORT_MIGRATED"
	[[ "$BUZZ_REPORT_ATTENTION" -eq 0 ]] && return 0
	return 1
}

usage() {
	cat >&2 <<'EOF'
usage: team-interface-buzz-worktree.sh resolve PROJECT_ROOT AGENT_SLUG
       team-interface-buzz-worktree.sh status
       team-interface-buzz-worktree.sh maintain [--migrate]
EOF
	return 0
}

main() {
	local command="${1:-}"
	case "$command" in
	resolve)
		if (($# != 3)); then
			usage
			return 64
		fi
		resolve_agent_worktree "$2" "$3" "${AIDEVOPS_BUZZ_HOST_SLUG:?AIDEVOPS_BUZZ_HOST_SLUG is required}"
		return $?
		;;
	status)
		(($# == 1)) || {
			usage
			return 64
		}
		report_agent_worktrees status false
		return $?
		;;
	maintain)
		local migrate=false
		if (($# == 2)) && [[ "$2" == "--migrate" ]]; then
			migrate=true
		elif (($# != 1)); then
			usage
			return 64
		fi
		report_agent_worktrees maintain "$migrate"
		return $?
		;;
	*)
		usage
		return 64
		;;
	esac
}

# Positional contract is intentionally PROJECT_ROOT + AGENT_SLUG; the trusted
# host slug remains an environment binding supplied by the verified runtime.
main "$@"
