#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

# Shared worktree path policy.
# Default: keep canonical repos under ~/Git and create aidevops linked worktrees
# in one flat, backup-excludable directory:
#   ~/Git/_worktrees/<owner>-<repo>-<branch-slug>
# Root-level personal repositories retain <repo>-<branch-slug>.

[[ -n "${_AIDEVOPS_WORKTREE_PATHS_LOADED:-}" ]] && return 0
_AIDEVOPS_WORKTREE_PATHS_LOADED=1

aidevops_expand_home_path() {
	local path="$1"
	case "$path" in
	\~) printf '%s\n' "${HOME:-}" ;;
	\~/*) printf '%s/%s\n' "${HOME:-}" "${path#\~/}" ;;
	*) printf '%s\n' "$path" ;;
	esac
	return 0
}

aidevops_worktree_base_dir_configured() {
	local repos_json="${AIDEVOPS_REPOS_JSON:-${HOME:-}/.config/aidevops/repos.json}"
	local configured=""
	if [[ -n "${AIDEVOPS_WORKTREE_BASE_DIR:-}" ]]; then
		configured="$AIDEVOPS_WORKTREE_BASE_DIR"
	elif [[ -n "${AIDEVOPS_WORKTREES_DIR:-}" ]]; then
		configured="$AIDEVOPS_WORKTREES_DIR"
	elif [[ -f "$repos_json" ]] && command -v jq >/dev/null 2>&1; then
		configured=$(jq -r '.worktree_base_dir // .worktrees_dir // empty' "$repos_json" 2>/dev/null || true)
	fi
	if [[ -z "$configured" || "$configured" == "null" ]]; then
		configured="~"'/Git/_worktrees'
	fi
	aidevops_expand_home_path "$configured"
	return 0
}

aidevops_ensure_worktree_base_dir() {
	local base_dir="$1"
	if [[ -z "$base_dir" ]]; then
		printf 'Worktree base directory refused: empty configuration\n' >&2
		return 1
	fi
	if [[ -e "$base_dir" && ! -d "$base_dir" ]]; then
		printf 'Worktree base directory refused: configured path is not a directory\n' >&2
		return 1
	fi
	if ! mkdir -p "$base_dir" 2>/dev/null; then
		printf 'Worktree base directory refused: directory creation failed\n' >&2
		return 1
	fi
	return 0
}

aidevops_worktree_base_dir() {
	local base_dir
	base_dir=$(aidevops_worktree_base_dir_configured)
	aidevops_ensure_worktree_base_dir "$base_dir" || return 1
	printf '%s\n' "$base_dir"
	return 0
}

# Persistent Buzz agent homes (branch buzz/<host>/<agent>) live in their own
# base so the generic linked-worktree scanners never enumerate them and Buzz
# maintenance owns their lifecycle (GH#41521). It stays under the Git
# workspace by default so the canonical write policy trusts it. Never part of
# aidevops_worktree_base_dirs.
aidevops_buzz_worktree_base_dir_configured() {
	local repos_json="${AIDEVOPS_REPOS_JSON:-${HOME:-}/.config/aidevops/repos.json}"
	local configured="${AIDEVOPS_BUZZ_WORKTREE_BASE_DIR:-}"
	if [[ -z "$configured" && -f "$repos_json" ]] && command -v jq >/dev/null 2>&1; then
		configured=$(jq -r '.buzz_worktree_base_dir // empty' "$repos_json" 2>/dev/null || true)
	fi
	if [[ -z "$configured" || "$configured" == "null" ]]; then
		configured="~"'/Git/_worktrees-buzz'
	fi
	aidevops_expand_home_path "$configured"
	return 0
}

# Succeeds when BRANCH is in the reserved persistent Buzz agent namespace.
aidevops_is_buzz_agent_branch() {
	local branch="$1"
	[[ "$branch" =~ ^buzz/[a-z0-9][a-z0-9-]{0,63}/[a-z0-9][a-z0-9-]{0,63}$ ]] && return 0
	return 1
}

# Prints the symlink-resolved path of an existing directory.
aidevops_physical_dir() {
	local dir="$1"
	[[ -d "$dir" ]] || return 1
	(cd -P -- "$dir" 2>/dev/null && pwd -P) || return 1
	return 0
}

# Legacy linked-worktree bases still on disk after worktree_base_dir moved
# (GH#40476): the historical default base (_worktrees under the Git root) when
# it differs from the configured base, then each entry of the colon-separated
# AIDEVOPS_LEGACY_WORKTREE_BASES. Prints existing, non-symlink, absolute
# directories that neither equal nor nest with the configured base or each
# other. Never guesses other locations.
aidevops_legacy_worktree_base_dirs() {
	local configured="" seen="" list="" entry="" candidate="" physical="" known="" overlap=0
	local -a extra=()
	configured=$(aidevops_worktree_base_dir_configured)
	seen=$(aidevops_physical_dir "$configured") || seen="$configured"
	[[ -n "${HOME:-}" ]] && list="${HOME}/Git/_worktrees"
	if [[ -n "${AIDEVOPS_LEGACY_WORKTREE_BASES:-}" ]]; then
		IFS=':' read -r -a extra <<<"$AIDEVOPS_LEGACY_WORKTREE_BASES"
		for entry in ${extra[@]+"${extra[@]}"}; do
			[[ -n "$entry" ]] || continue
			list="${list}${list:+$'\n'}$(aidevops_expand_home_path "$entry")"
		done
	fi
	while IFS= read -r candidate; do
		[[ "$candidate" == /?* ]] || continue
		candidate="${candidate%/}"
		[[ -d "$candidate" && ! -L "$candidate" ]] || continue
		physical=$(aidevops_physical_dir "$candidate") || continue
		overlap=0
		while IFS= read -r known; do
			case "$physical" in "$known" | "$known"/*) overlap=1 ;; esac
			case "$known" in "$physical"/*) overlap=1 ;; esac
		done <<<"$seen"
		[[ "$overlap" -eq 0 ]] || continue
		seen="${seen}"$'\n'"${physical}"
		printf '%s\n' "$candidate"
	done <<<"$list"
	return 0
}

# Every linked-worktree base in use: the configured base first (printed even
# before it exists; callers check), then aidevops_legacy_worktree_base_dirs.
aidevops_worktree_base_dirs() {
	aidevops_worktree_base_dir_configured
	aidevops_legacy_worktree_base_dirs
	return 0
}

# Succeeds when PATH is, or is inside, a private worker-lifecycle retirement
# container (`.lifecycle-retire-*` or `.legacy-retire-*`; prefixes match
# worker_lifecycle/retirement_containers.py `CONTAINER_PREFIXES`). Git still registers the
# relocated tree, so it appears in `git worktree list`; only the journaled
# lifecycle sweep may touch it. Any fetch, gc, reuse or removal from another
# consumer changes its archived snapshot and strands retirement (GH#41503).
aidevops_worktree_is_private_retirement() {
	local path="$1"
	[[ -n "$path" ]] || return 1
	case "/${path%/}/" in
	*/.lifecycle-retire-*/* | */.legacy-retire-*/*) return 0 ;;
	esac
	return 1
}

aidevops_branch_slug() {
	local branch="$1"
	printf '%s\n' "$branch" | tr '/' '-' | tr '[:upper:]' '[:lower:]'
	return 0
}

aidevops_canonical_worktree_path() {
	local repo_path="${1:-.}"
	local main_wt=""
	main_wt=$(git -C "$repo_path" worktree list --porcelain 2>/dev/null | awk '/^worktree / {print substr($0, 10); exit}' || true)
	if [[ -n "$main_wt" ]]; then
		printf '%s\n' "$main_wt"
		return 0
	fi
	git -C "$repo_path" rev-parse --show-toplevel 2>/dev/null || printf '%s\n' "$repo_path"
	return 0
}

aidevops_repo_worktree_name() {
	local repo_path="${1:-.}"
	local canonical=""
	local parent_dir=""
	local configured_parent=""
	local relative=""
	local candidate_name=""
	local repos_json="${AIDEVOPS_REPOS_JSON:-${HOME:-}/.config/aidevops/repos.json}"
	canonical=$(aidevops_canonical_worktree_path "$repo_path")

	if [[ -f "$repos_json" ]] && command -v jq >/dev/null 2>&1; then
		while IFS= read -r configured_parent; do
			[[ -n "$configured_parent" ]] || continue
			parent_dir=$(aidevops_expand_home_path "$configured_parent")
			case "$canonical" in
			"$parent_dir"/*)
				relative="${canonical#"$parent_dir"/}"
				break
				;;
			esac
		done < <(jq -r '.git_parent_dirs[]? // empty' "$repos_json" 2>/dev/null || true)
	fi
	if [[ -z "$relative" && -n "${HOME:-}" ]]; then
		parent_dir="${HOME}/Git"
		case "$canonical" in
		"$parent_dir"/*) relative="${canonical#"$parent_dir"/}" ;;
		esac
	fi

	if [[ "$relative" == */* && "${relative#*/}" != */* ]]; then
		candidate_name="${relative//\//-}"
	else
		candidate_name=$(basename "$canonical")
	fi
	printf '%s\n' "$candidate_name" | tr '[:upper:]' '[:lower:]'
	return 0
}

aidevops_generate_worktree_path() {
	local repo_path="$1"
	local branch="$2"
	local repo_name slug base_dir
	repo_name=$(aidevops_repo_worktree_name "$repo_path")
	slug=$(aidevops_branch_slug "$branch")
	base_dir=$(aidevops_worktree_base_dir) || return 1
	printf '%s/%s-%s\n' "$base_dir" "$repo_name" "$slug"
	return 0
}

# Serialize registry transactions without flock (including Bash 3.2 hosts).
# Nested migrations reuse the caller's lock. The subshell confines traps and
# transaction state; never steal a lock whose owner may still be writing.
aidevops_with_registry_lock() (
	local registry="$1"
	shift
	if [[ "${AIDEVOPS_REGISTRY_LOCK_HELD:-}" == "$registry" ]]; then
		"$@"
		return $?
	fi
	local lock_dir="${registry}.lock" attempts=0
	mkdir -p "$(dirname "$registry")" || return 1
	until mkdir "$lock_dir" 2>/dev/null; do
		attempts=$((attempts + 1))
		if [[ "$attempts" -ge 300 ]]; then
			printf 'Timed out acquiring registry lock\n' >&2
			return 1
		fi
		sleep 0.1
	done
	local AIDEVOPS_REGISTRY_LOCK_HELD="$registry"
	local AIDEVOPS_REGISTRY_TEMP_FILE=""
	# GH#43297: confine umask inside the registry lock subshell so multi-step
	# transactions that recreate AIDEVOPS_REGISTRY_TEMP_FILE after mv never
	# produce a group-writable repos.json under umask 0002.
	umask 077
	trap 'rm -f "$AIDEVOPS_REGISTRY_TEMP_FILE"; rmdir "$lock_dir"' EXIT
	trap 'exit 1' HUP INT TERM
	AIDEVOPS_REGISTRY_TEMP_FILE=$(mktemp "${registry}.tmp.XXXXXX") || return 1
	"$@"
	return $?
)

aidevops_migrate_repos_json_worktree_base_dir() {
	local repos_json="${1:-${AIDEVOPS_REPOS_JSON:-${HOME:-}/.config/aidevops/repos.json}}"
	aidevops_with_registry_lock "$repos_json" _aidevops_migrate_repos_json_worktree_base_dir "$@"
	return $?
}

_aidevops_migrate_repos_json_worktree_base_dir() {
	local repos_json="${1:-${AIDEVOPS_REPOS_JSON:-${HOME:-}/.config/aidevops/repos.json}}"
	local default_value="${2:-~'/Git/_worktrees'}"
	[[ -n "$repos_json" ]] || return 1
	mkdir -p "${repos_json%/*}" 2>/dev/null || return 1
	if [[ ! -f "$repos_json" ]]; then
		printf '{"initialized_repos": [], "git_parent_dirs": ["~/Git"], "worktree_base_dir": "%s"}\n' "$default_value" >"$AIDEVOPS_REGISTRY_TEMP_FILE" || return 1
		mv "$AIDEVOPS_REGISTRY_TEMP_FILE" "$repos_json" || return 1
		return 0
	fi
	command -v jq >/dev/null 2>&1 || return 0
	if jq -e '.worktree_base_dir // .worktrees_dir // empty' "$repos_json" >/dev/null 2>&1; then
		return 0
	fi
	local temp_file="$AIDEVOPS_REGISTRY_TEMP_FILE"
	if jq --arg dir "$default_value" '. + {worktree_base_dir: $dir}' "$repos_json" >"$temp_file"; then
		mv "$temp_file" "$repos_json" || return 1
		return 0
	fi
	rm -f "$temp_file" 2>/dev/null || true
	return 1
}
