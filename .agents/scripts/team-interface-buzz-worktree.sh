#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Resolve, protect and maintain persistent linked worktrees for host-qualified
# Buzz main agents.
#
# Persistent agent homes live in their own base (default ${HOME}/Git/_worktrees-buzz)
# and carry a Git worktree lock, so generic worktree cleanup never treats an
# agent home that commits nothing as merged work (GH#41521). Buzz maintenance
# owns their lifecycle: `status` reports drift, `maintain` repairs locks, and
# `release` unlocks and retires a sealed or unwanted home (GH#42082).

set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
WORKTREE_HELPER="${AIDEVOPS_BUZZ_WORKTREE_MANAGER:-${SCRIPT_DIR}/worktree-helper.sh}"
BUZZ_LOCK_REASON="aidevops persistent Buzz agent home (GH#41521); release with team-interface-buzz-worktree.sh"
readonly PORCELAIN_WORKTREE_PREFIX="worktree "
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

# Clear a stale missing Git worktree registration for this exact Buzz branch
# when its directory no longer exists on disk (GH#42087). Git omits the
# `prunable` marker while a missing worktree is still locked, so check path
# absence directly. Never touches live directories or other branches.
prune_stale_agent_worktree_entry() {
	local canonical_root="$1"
	local expected_branch="$2"
	local porcelain="" wt_line="" entry_path="" entry_branch="" entry_locked=false
	local pruned_any=false
	porcelain=$("$REAL_GIT" -C "$canonical_root" worktree list --porcelain 2>/dev/null) || return 0
	while IFS= read -r wt_line; do
		case "$wt_line" in
		"${PORCELAIN_WORKTREE_PREFIX}"*)
			entry_path="${wt_line#"$PORCELAIN_WORKTREE_PREFIX"}"
			entry_branch=""
			entry_locked=false
			;;
		"branch refs/heads/"*) entry_branch="${wt_line#branch refs/heads/}" ;;
		locked*) entry_locked=true ;;
		"")
			if [[ -n "$entry_path" && "$entry_branch" == "$expected_branch" && ! -e "$entry_path" && ! -L "$entry_path" ]]; then
				if [[ "$entry_locked" == true ]]; then
					"$REAL_GIT" -C "$canonical_root" worktree unlock "$entry_path" >/dev/null 2>&1 || true
				fi
				pruned_any=true
			fi
			entry_path=""
			;;
		esac
	done <<<"${porcelain}"$'\n'
	if [[ "$pruned_any" == true ]]; then
		"$REAL_GIT" -C "$canonical_root" worktree prune >/dev/null 2>&1 || true
	fi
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
		prune_stale_agent_worktree_entry "$canonical_root" "$branch"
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
	local rows="" line="" proc="" cwd=""
	if [[ -d /proc/self ]]; then
		for proc in /proc/[0-9]*; do
			cwd=$(readlink "$proc/cwd" 2>/dev/null) || continue
			[[ "$cwd" == "$worktree" ]] && return 0
			path_inside "$cwd" "$worktree" && return 0
		done
		return 1
	fi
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

# Resolve the lifecycle registry state directory without inheriting strict IFS.
buzz_lifecycle_state_dir() {
	local helper="${SCRIPT_DIR}/worker-lifecycle-state.sh"
	[[ "${AIDEVOPS_LIFECYCLE_DISABLED:-0}" != 1 && -f "$helper" ]] || return 1
	(
		IFS=$' \t\n'
		# shellcheck source=worker-lifecycle-state.sh
		source "$helper" && worker_lifecycle_state_dir
	) 2>/dev/null
	return $?
}

# Print the lifecycle reuse status (eligible|sealed) for WORKTREE when readable.
worktree_reuse_status() {
	local worktree="$1"
	local registry_cli="${SCRIPT_DIR}/../worker-lifecycle/worker-registry.py"
	local state_dir="" python="" output="" reuse=""
	[[ -f "$registry_cli" ]] && command -v jq >/dev/null 2>&1 || return 1
	python=$(type -P python3 2>/dev/null) || return 1
	state_dir=$(buzz_lifecycle_state_dir) || return 1
	[[ -n "$state_dir" && -d "$state_dir" ]] || return 1
	output=$("$python" -E -s -B "$registry_cli" --state-dir "$state_dir" \
		reuse-status --path "$worktree" 2>/dev/null) || return 1
	reuse=$(jq -r '.reuse // empty' 2>/dev/null <<<"$output") || return 1
	[[ -n "$reuse" ]] || return 1
	printf '%s\n' "$reuse"
	return 0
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
	local reuse_state=""
	reuse_state=$(worktree_reuse_status "$worktree" 2>/dev/null || true)
	if [[ "$reuse_state" == "sealed" ]]; then
		issues="${issues} sealed(run aidevops buzz worktrees release with the agent stopped)"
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
		"${PORCELAIN_WORKTREE_PREFIX}"*)
			path="${line#"$PORCELAIN_WORKTREE_PREFIX"}"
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

# --- release -----------------------------------------------------------------

canonical_root_for_worktree() {
	local worktree="$1"
	local line=""
	while IFS= read -r line; do
		case "$line" in
		"${PORCELAIN_WORKTREE_PREFIX}"*)
			printf '%s\n' "${line#"$PORCELAIN_WORKTREE_PREFIX"}"
			return 0
			;;
		esac
	done < <("$REAL_GIT" -C "$worktree" worktree list --porcelain 2>/dev/null || true)
	return 1
}

relinquish_caller_if_needed() {
	local python="$1" registry_cli="$2" state_dir="$3" target="$4"
	local pid="${AIDEVOPS_LIFECYCLE_RUNTIME_PID:-}"
	local session="${AIDEVOPS_LIFECYCLE_SESSION_ID:-}"
	local reply="" status=""
	[[ "$pid" =~ ^[1-9][0-9]*$ && -n "$session" ]] || return 1
	reply=$("$python" -E -s -B "$registry_cli" --state-dir "$state_dir" relinquish-session \
		--path "$target" --pid "$pid" --session-id "$session" 2>/dev/null) || return 1
	status=$(jq -r '.status // empty' 2>/dev/null <<<"$reply") || return 1
	[[ "$status" == "relinquished" ]]
	return $?
}

retire_enrolled_buzz_worktree() {
	local target="$1" state_dir="$2" repos_json="$3" archive_root="$4"
	local registry_cli="${SCRIPT_DIR}/../worker-lifecycle/worker-registry.py"
	local python="" result="" rc=0 status="" detail="" reason=""
	python=$(type -P python3 2>/dev/null) || {
		fail "python3 is required to retire an enrolled Buzz worktree"
		return 1
	}
	command -v jq >/dev/null 2>&1 || {
		fail "jq is required to retire an enrolled Buzz worktree"
		return 1
	}
	(umask 077 && mkdir -p "$archive_root") 2>/dev/null || {
		fail "archive root could not be created: $archive_root"
		return 1
	}
	archive_root=$(cd -P -- "$archive_root" && pwd -P) || {
		fail "archive root could not be resolved: $archive_root"
		return 1
	}
	result=$("$python" -E -s -B "$registry_cli" --state-dir "$state_dir" cleanup-worktree \
		--path "$target" --repos-config "$repos_json" --output-root "$archive_root") || rc=$?
	status=$(jq -r '.status // empty' 2>/dev/null <<<"$result" || true)
	detail=$(jq -r '.detail // empty' 2>/dev/null <<<"$result" || true)
	if [[ "$rc" -eq 0 && "$status" == "waiting-for-runs" && "$detail" == "waiting-for-caller" ]] &&
		relinquish_caller_if_needed "$python" "$registry_cli" "$state_dir" "$target"; then
		rc=0
		result=$("$python" -E -s -B "$registry_cli" --state-dir "$state_dir" cleanup-worktree \
			--path "$target" --repos-config "$repos_json" --output-root "$archive_root") || rc=$?
		status=$(jq -r '.status // empty' 2>/dev/null <<<"$result" || true)
		detail=$(jq -r '.detail // empty' 2>/dev/null <<<"$result" || true)
	fi
	if [[ "$rc" -eq 0 && "$status" == "coverage-gap" ]]; then
		rc=0
		result=$("$python" -E -s -B "$registry_cli" --state-dir "$state_dir" retire-enrolled-only \
			--confirm --path "$target" --repos-config "$repos_json" --output-root "$archive_root") || rc=$?
		status=$(jq -r '.status // empty' 2>/dev/null <<<"$result" || true)
		detail=$(jq -r '.detail // empty' 2>/dev/null <<<"$result" || true)
	fi
	if [[ "$rc" -eq 0 && "$status" == "retired" ]]; then
		return 0
	fi
	reason=$(jq -r '.reason // empty' 2>/dev/null <<<"$result" || true)
	fail "registry retirement refused (${detail:-${reason:-${status:-exit-$rc}}})"
	return 1
}

retire_unenrolled_buzz_worktree() {
	local canonical_root="$1" target="$2" state_dir="$3"
	local registry_cli="${SCRIPT_DIR}/../worker-lifecycle/worker-registry.py"
	local changes="" python=""
	changes=$("$REAL_GIT" -C "$target" status --porcelain 2>/dev/null || printf 'unreadable')
	if [[ -n "$changes" ]]; then
		fail "unenrolled Buzz worktree has uncommitted changes; commit or discard them before releasing"
		return 1
	fi
	"$REAL_GIT" -C "$canonical_root" worktree remove "$target" >/dev/null 2>&1 || {
		fail "git worktree remove failed for $target"
		return 1
	}
	"$REAL_GIT" -C "$canonical_root" worktree prune >/dev/null 2>&1 || true
	if [[ -n "$state_dir" && -d "$state_dir" && -f "$registry_cli" ]] &&
		python=$(type -P python3 2>/dev/null); then
		"$python" -E -s -B "$registry_cli" --state-dir "$state_dir" \
			release-vacant-path --path "$target" >/dev/null 2>&1 || true
	fi
	return 0
}

# Unlock and safely retire a persistent Buzz agent home (GH#42082).
# Never reopens a closed generation; preserves the branch and archives WIP when
# enrolled in the lifecycle registry. Restores the lock if retirement fails.
release_agent_worktree() {
	local requested="$1"
	local target="" branch="" buzz_base="" current_dir="" admin_dir="" canonical_root=""
	local was_locked=false state_dir="" repos_json="" archive_root=""
	[[ "$requested" == /* && -d "$requested" && ! -L "$requested" ]] || {
		fail "worktree path must be an absolute non-symlink directory"
		return 1
	}
	target=$(cd -P -- "$requested" && pwd -P) || return 1
	is_linked_worktree "$target" || {
		fail "target is not a linked Git worktree: $target"
		return 1
	}
	branch=$("$REAL_GIT" -C "$target" branch --show-current 2>/dev/null || true)
	buzz_base=$(aidevops_buzz_worktree_base_dir_configured)
	if ! aidevops_is_buzz_agent_branch "$branch" && ! path_inside "$target" "${buzz_base%/}"; then
		fail "refusing to release non-Buzz worktree: $target"
		return 1
	fi
	current_dir=$(pwd -P 2>/dev/null || true)
	if [[ "$current_dir" == "$target" ]] || path_inside "$current_dir" "$target"; then
		fail "cannot release Buzz worktree while current working directory is inside it"
		return 1
	fi
	if worktree_in_use "$target"; then
		fail "Buzz agent worktree is in use; stop the Buzz agent before releasing: $target"
		return 1
	fi
	admin_dir=$(canonical_git_path "$target" --git-dir) || {
		fail "could not resolve Git administrative directory for $target"
		return 1
	}
	canonical_root=$(canonical_root_for_worktree "$target") || {
		fail "could not resolve canonical repository for $target"
		return 1
	}
	if worktree_is_locked "$target"; then
		was_locked=true
		"$REAL_GIT" -C "$canonical_root" worktree unlock "$target" >/dev/null 2>&1 || {
			fail "could not unlock Buzz agent worktree: $target"
			return 1
		}
	fi
	state_dir=$(buzz_lifecycle_state_dir 2>/dev/null || true)
	repos_json="${AIDEVOPS_REPOS_JSON:-${HOME:-}/.config/aidevops/repos.json}"
	archive_root="${AIDEVOPS_WORKTREE_ARCHIVE_ROOT:-${HOME:-}/.aidevops/recovery/archives}"
	local retired=false
	if [[ -f "${admin_dir}/aidevops-generation.json" && -n "$state_dir" && -d "$state_dir" ]]; then
		retire_enrolled_buzz_worktree "$target" "$state_dir" "$repos_json" "$archive_root" && retired=true
	else
		retire_unenrolled_buzz_worktree "$canonical_root" "$target" "$state_dir" && retired=true
	fi
	if [[ "$retired" != true ]]; then
		if [[ "$was_locked" == true && -d "$target" ]]; then
			lock_agent_worktree "$target" || true
		fi
		return 1
	fi
	printf 'Released Buzz agent worktree: %s (branch preserved: %s)\n' "$target" "${branch:-detached}"
	return 0
}

usage() {
	cat >&2 <<'EOF'
usage: team-interface-buzz-worktree.sh resolve PROJECT_ROOT AGENT_SLUG
       team-interface-buzz-worktree.sh status
       team-interface-buzz-worktree.sh maintain [--migrate]
       team-interface-buzz-worktree.sh release WORKTREE_PATH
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
	release)
		if (($# != 2)); then
			usage
			return 64
		fi
		local release_target="$2"
		release_agent_worktree "$release_target"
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
