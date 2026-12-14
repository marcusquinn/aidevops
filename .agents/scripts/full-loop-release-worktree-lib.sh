#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# full-loop-release-worktree-lib.sh — audited removal for release-owned
# worktrees (GH#35024). Sourced by full-loop-release-helper.sh and
# full-loop-release-reconcile.sh.
#
# Every release, control, stale-control and reconcile-tag worktree removal goes
# through the audited fence in audit-worktree-removal-helper.sh: canonical,
# current-directory, Git-lock, active-CWD and managed-lifetime aware, with native
# non-force removal. A refusal preserves the worktree and is logged to
# cleanup_worktrees.log; callers decide whether a refusal is fatal.

[[ "${_FULL_LOOP_RELEASE_WORKTREE_LIB_LOADED:-}" == "1" ]] && return 0
_FULL_LOOP_RELEASE_WORKTREE_LIB_LOADED=1

# shellcheck source=./audit-worktree-removal-helper.sh
source "${BASH_SOURCE[0]%/*}/audit-worktree-removal-helper.sh"

# shellcheck source=./shared-worktree-create.sh
source "${BASH_SOURCE[0]%/*}/shared-worktree-create.sh"

_FULL_LOOP_RELEASE_CALLER="full-loop-release-helper.sh"

# GH#37365: control, preparation and reconcile-tag trees are named by, removed
# for and reaped against this executor's PID, so declare it as their lifecycle
# owner in place of an inherited runtime identity. Under an inherited
# interactive owner every release tree stayed waiting-for-runs until that
# long-lived runtime exited, refusing the EXIT trap, the stale reaper and
# registry cleanup alike. The executor's exit now ends the owning run.
# Excluded or unavailable lifecycle hosts clear the declaration (GH#36494).
_full_loop_release_declare_lifecycle_owner() {
	local executor_pid="$$"
	local started_epoch=""
	local release_session=""
	unset AIDEVOPS_LIFECYCLE_RUNTIME_PID AIDEVOPS_LIFECYCLE_SESSION_ID
	unset AIDEVOPS_WORKTREE_CREATE_OWNER_PID AIDEVOPS_WORKTREE_CREATE_SESSION
	started_epoch=$(date +%s 2>/dev/null || printf '0')
	release_session="release:${started_epoch}:${executor_pid}"
	# GH#42233: always bind registered worktree creation to this release
	# executor PID so control, verifier, preparation, and reconcile trees
	# never inherit a long-lived Pulse service unit PID (SYSTEMD_EXEC_PID).
	export AIDEVOPS_WORKTREE_CREATE_OWNER_PID="$executor_pid"
	export AIDEVOPS_WORKTREE_CREATE_SESSION="$release_session"
	if [[ "${AIDEVOPS_LIFECYCLE_DISABLED:-0}" == 1 || "${AIDEVOPS_PRIVATE_WORKLOAD:-0}" == 1 ]]; then
		return 0
	fi
	command -v python3 >/dev/null 2>&1 || return 0
	# shellcheck source=./worker-lifecycle-state.sh
	source "${BASH_SOURCE[0]%/*}/worker-lifecycle-state.sh" 2>/dev/null || return 0
	[[ -n "$(worker_lifecycle_state_dir 2>/dev/null)" ]] || return 0
	export AIDEVOPS_LIFECYCLE_RUNTIME_PID="$executor_pid"
	export AIDEVOPS_LIFECYCLE_SESSION_ID="$release_session"
	return 0
}

# GH#42833, GH#42961: Verify the repository is within repos.json explicit
# cleanup scope (registered, non-local_only, valid canonical branch) when the
# lifecycle registry is active on this host. Preserves GH#36567's repos.json
# trust boundary while preventing producer/consumer leaks on creation and
# failing fast with actionable --sync-only guidance on reap-stale.
# Args: $1=canonical repository root, $2=optional action description
# Returns: 0 when operation is allowed, 1 when outside cleanup scope
_full_loop_release_repo_in_cleanup_scope() {
	local repository_root="$1"
	local action="${2:-create registered release worktrees}"
	local state_dir="" python_bin="" lifecycle_root="" repos_file="" repo_common="" register_path=""
	if [[ "${AIDEVOPS_LIFECYCLE_DISABLED:-0}" == 1 || "${AIDEVOPS_PRIVATE_WORKLOAD:-0}" == 1 ]]; then
		return 0
	fi
	python_bin=$(type -P python3) || return 0
	# shellcheck source=./worker-lifecycle-state.sh
	source "${BASH_SOURCE[0]%/*}/worker-lifecycle-state.sh" 2>/dev/null || return 0
	state_dir=$(worker_lifecycle_state_dir 2>/dev/null) || state_dir=""
	[[ -n "$state_dir" && -d "$state_dir" ]] || return 0
	lifecycle_root="${BASH_SOURCE[0]%/*}/../worker-lifecycle"
	[[ -f "${lifecycle_root}/worker_lifecycle/cleanup_scope.py" ]] || return 0
	repos_file="${HOME}/.config/aidevops/repos.json"
	repo_common=$(cd -- "$repository_root" && cd -- "$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git rev-parse --git-common-dir)" && pwd -P) || return 1
	if "$python_bin" -E -s -B -c '
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from worker_lifecycle.cleanup_scope import repositories
try:
    scope = repositories(Path(sys.argv[2]), explicit=True)
except Exception:
    sys.exit(1)
sys.exit(0 if sys.argv[3] in scope else 1)
' "$lifecycle_root" "$repos_file" "$repo_common" 2>/dev/null; then
		return 0
	fi
	register_path="$repository_root"
	[[ "$repo_common" == */.git ]] && register_path="${repo_common%/.git}"
	printf 'full-loop-release: refusing to %s for %s (outside %s cleanup scope; register with: aidevops repos add %s --sync-only)\n' \
		"$action" "$register_path" "$repos_file" "$register_path" >&2
	return 1
}

# GH#39373: the EXIT trap and verifier cleanup run while this executor is still
# alive, so the registry answers waiting-for-caller for the executor's own run
# (declared above) and every release command leaked its trees to the next
# command's stale reaper (20-50 s per tree). Opt in to the GH#37432 contract:
# end only this executor's declared session run, then retry retirement once.
# Runs held by any other session are never ended; all checks still apply.
# Args: $1=worktree path, $2=short audit reason
# Returns: 0 when the path is absent afterwards, 1 when preserved
_full_loop_release_remove_worktree() {
	local wt_path="$1"
	local reason="$2"
	[[ -n "$wt_path" ]] || return 1
	[[ -e "$wt_path" || -L "$wt_path" ]] || return 0
	WORKER_LIFECYCLE_RELINQUISH_CALLER=1 remove_worktree_path_permanently "$wt_path" \
		"$_FULL_LOOP_RELEASE_CALLER" "$reason" "release_worktree=${reason}" || return 1
	return 0
}

# GH#37424: the worktree-exclusions backfill (setup/update) creates the empty
# Spotlight marker inside existing trees, which also bumps the root's mtime.
# Counting either made every release tree look active after each sweep, so
# idleness is judged by entries below the root other than that marker. Only
# the empty regular file at the root is the marker: a non-empty file, a
# directory, a symlink or a nested entry with that name is task data and
# still counts. Scanning from the root keeps the path out of find patterns.
# Args: $1=tree path, $2=optional find -maxdepth (default: whole tree)
# Returns: 0 when a qualifying entry changed within 30 minutes or the scan
#          failed (fail closed: unknown means active); 1 when idle.
_full_loop_release_tree_recently_active() {
	local tree_path="$1"
	local max_depth="${2:-}"
	local match=""
	if [[ -n "$max_depth" ]]; then
		match=$(cd -- "$tree_path" 2>/dev/null && find . -mindepth 1 -maxdepth "$max_depth" -mmin -30 \
			! \( -path ./.metadata_never_index -type f -empty \) -print -quit 2>/dev/null) || return 0
	else
		match=$(cd -- "$tree_path" 2>/dev/null && find . -mindepth 1 -mmin -30 \
			! \( -path ./.metadata_never_index -type f -empty \) -print -quit 2>/dev/null) || return 0
	fi
	[[ -n "$match" ]] && return 0
	return 1
}

# GH#37365: this executor owns its tag checkouts until it exits, so lifecycle
# retirement refuses a mid-run reset (waiting-for-caller). The reset retains
# the tree for post-exit retirement; re-preparing the same PID-named path
# re-points that retained tree instead of requiring its removal. Only a linked
# tree of this repository with no tracked, untracked or ignored changes moves.
# Args: $1=repo root, $2=retained worktree path, $3=target commit
_full_loop_release_repoint_tag_worktree() {
	local repo_root="$1"
	local wt_path="$2"
	local target_commit="$3"
	local wt_common="" repo_common="" dirty_state="" head_commit=""
	[[ -f "$wt_path/.git" && ! -L "$wt_path" ]] || return 1
	wt_common=$(cd -- "$wt_path" && cd -- "$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git rev-parse --git-common-dir)" && pwd -P) || return 1
	repo_common=$(cd -- "$repo_root" && cd -- "$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git rev-parse --git-common-dir)" && pwd -P) || return 1
	[[ "$wt_common" == "$repo_common" ]] || return 1
	dirty_state=$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git -C "$wt_path" status --porcelain --ignored) || return 1
	[[ -z "$dirty_state" ]] || return 1
	git -C "$wt_path" checkout --quiet --detach "$target_commit" || return 1
	head_commit=$(git -C "$wt_path" rev-parse HEAD) || return 1
	[[ "$head_commit" == "$target_commit" ]] || return 1
	return 0
}

# GH#37339, GH#42961: reconcile tag, control, control-verifier, and preparation
# checkouts leak when the creating process is SIGKILLed (the EXIT trap never
# runs), and detached trees are invisible to capacity cleanup. Reap those whose
# owner PID is dead and that have been idle 30+ minutes, except the active
# release lane's own trees.
# Args: $1=worktree base, $2=protected PID, $3=protected source PR,
#       $4=protected tag version (no leading v), $5=max removal attempts,
#       $6=repo root: only linked trees of that repository are candidates
#       (empty = every repository, for callers with no repository context)
# Every removal is non-force through _full_loop_release_remove_worktree.
# GH#37424: candidates are visited newest-first (reverse name order: reconcile
# tag trees, control/verifier trees, then higher preparation PR numbers).
# Ascending order let legacy low-numbered trees that lifecycle refuses on every
# pass spend the whole attempt limit, so newer reapable trees were never reached.
_full_loop_release_reap_stale_release_worktrees() {
	local worktree_base="$1"
	local protected_pid="${2:-}"
	local protected_pr="${3:-}"
	local protected_version="${4:-}"
	local limit="${5:-10}"
	local repo_root="${6:-}"
	local repo_common="" wt_common=""
	local stale_path="" name="" owner_pid="" reason="" dirty_state=""
	local pr="" version="" attempts=0 index=0
	local candidates=()

	[[ "$limit" =~ ^[0-9]+$ ]] || return 1
	[[ -d "$worktree_base" ]] || return 0
	if [[ -n "$repo_root" ]]; then
		# GH#37433: an unresolvable repository identity reaps nothing.
		repo_common=$(cd -- "$repo_root" && cd -- "$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git rev-parse --git-common-dir)" && pwd -P) || return 0
	fi
	# Without nullglob an empty base yields the literal pattern, which the
	# directory test below skips, so the array is never empty.
	candidates=("$worktree_base"/aidevops-release-*)
	index=${#candidates[@]}
	while [[ "$index" -gt 0 ]]; do
		index=$((index - 1))
		stale_path="${candidates[$index]}"
		[[ "$attempts" -lt "$limit" ]] || break
		[[ -d "$stale_path" && ! -L "$stale_path" && -f "$stale_path/.git" ]] || continue
		name="${stale_path##*/}"
		pr=""
		version=""
		if [[ "$name" =~ ^aidevops-release-reconcile-([0-9]+\.[0-9]+\.[0-9]+)-([0-9]+)$ ]]; then
			version="${BASH_REMATCH[1]}"
			owner_pid="${BASH_REMATCH[2]}"
			reason="release-reconcile-stale"
		elif [[ "$name" =~ ^aidevops-release-control-(verifier-)?([0-9]+)$ ]]; then
			owner_pid="${BASH_REMATCH[2]}"
			reason="release-control-stale"
		elif [[ "$name" =~ ^aidevops-release-([0-9]+)-([0-9]+)$ ]]; then
			pr="${BASH_REMATCH[1]}"
			owner_pid="${BASH_REMATCH[2]}"
			reason="release-preparation-stale"
		else
			continue
		fi
		[[ "$owner_pid" != "$$" ]] || continue
		[[ -z "$protected_pid" || "$owner_pid" != "$protected_pid" ]] || continue
		[[ -z "$pr" || -z "$protected_pr" || "$pr" != "$protected_pr" ]] || continue
		# GH#42233: protected_version shields only the active lane executor's
		# own reconcile tree (or all matching trees when protected_pid is unknown),
		# not idle trees left by dead reconcile attempts with different PIDs.
		if [[ -n "$version" && -n "$protected_version" && "$version" == "$protected_version" ]]; then
			if [[ -z "$protected_pid" || "$owner_pid" == "$protected_pid" ]]; then
				continue
			fi
		fi
		kill -0 "$owner_pid" 2>/dev/null && continue
		if [[ -n "$repo_common" ]]; then
			wt_common=$(cd -- "$stale_path" && cd -- "$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git rev-parse --git-common-dir)" && pwd -P) || continue
			[[ "$wt_common" == "$repo_common" ]] || continue
		fi
		# Any entry modified within 30 minutes (nested files included) means active.
		# A failed scan or status probe proves nothing, so the tree is kept.
		_full_loop_release_tree_recently_active "$stale_path" && continue
		# Preserve trees with tracked or untracked changes; never rely on force.
		dirty_state=$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git -C "$stale_path" status --porcelain 2>/dev/null) || continue
		[[ -z "$dirty_state" ]] || continue
		attempts=$((attempts + 1))
		_full_loop_release_remove_worktree "$stale_path" "$reason" || true
	done
	return 0
}

# Candidates are limited to linked worktrees of ${REPO_ROOT}, the repository
# whose lane is read; a missing REPO_ROOT reaps nothing (GH#37433).
# Args: $1=repo slug, $2=max removal attempts
# No lane (rc 2) or an inactive lane protects nothing; any other read failure
# reaps nothing so an unreadable lane can never expose its own trees.
_full_loop_release_reap_with_lane() {
	local repo="$1"
	local limit="${2:-10}"
	local worktree_base="${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME}/Git/_worktrees}"
	local read_rc=0
	local repo_root="${REPO_ROOT:-}"
	local protected_pid="" protected_pr="" protected_version=""

	[[ -n "$repo_root" ]] || return 0
	release_lane_read "$repo" || read_rc=$?
	case "$read_rc" in
	0)
		if [[ "$(jq -r '.active' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" 2>/dev/null || true)" == "true" ]]; then
			protected_pid=$(jq -r '.executor.pid // empty | select(type == "number") | tostring' \
				<<<"$_AIDEVOPS_RELEASE_LANE_JSON" 2>/dev/null || true)
			protected_pr=$(jq -r '.source_pr // empty | select(type == "number") | tostring' \
				<<<"$_AIDEVOPS_RELEASE_LANE_JSON" 2>/dev/null || true)
			protected_version=$(jq -r '.tag // empty | select(type == "string") | ltrimstr("v")' \
				<<<"$_AIDEVOPS_RELEASE_LANE_JSON" 2>/dev/null || true)
		fi
		;;
	2) ;;
	*) return 0 ;;
	esac
	_full_loop_release_reap_stale_release_worktrees "$worktree_base" "$protected_pid" \
		"$protected_pr" "$protected_version" "$limit" "$repo_root"
	return 0
}
