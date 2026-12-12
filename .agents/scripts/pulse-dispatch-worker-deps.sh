#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Restore gitignored node_modules into pre-created worker worktrees.
# Sourced by pulse-dispatch-worker-launch.sh; uses LOGFILE from the caller.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_PULSE_DISPATCH_WORKER_DEPS_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_WORKER_DEPS_LOADED=1

###############################################################################
# Restore gitignored dependencies (node_modules) in a worktree.
#
# Git worktrees only contain tracked files. Directories like node_modules/
# are gitignored, so they never appear in worktrees — even when the
# canonical repo has them installed. If a project tool (e.g. .opencode/
# tool/session-rename.ts) imports from node_modules, the runtime crashes
# on startup: "Cannot find module '@opencode-ai/plugin'".
#
# This caused 100% worker failure rate: 15 of 27 open issues stuck in
# dispatch-fail loops, 9 falsely escalated to tier:thinking. Workers
# exited 0 with zero model activity because the tool-loading error
# prevented the session from starting.
#
# After creating or resetting a worktree, share the controller's locks and
# validated workspace provisioning. Keep the dispatch-specific package budget.
#
# Arguments: worktree_path, repo_path
###############################################################################
_dlw_remove_generated_root_node_tool_link() {
	local worktree_path="$1"
	local repo_path="$2"
	local _src_bin="${repo_path}/node_modules/.bin"
	local _dst_bin="${worktree_path}/node_modules/.bin"
	local _link_target=""
	[[ -L "$_dst_bin" ]] || return 0
	_link_target=$(readlink "$_dst_bin" 2>/dev/null) || return 0
	[[ "$_link_target" == "$_src_bin" ]] || return 0
	rm -f "$_dst_bin" 2>/dev/null || return 0
	echo "[dispatch_with_dedup] Removed generated cross-boundary node_modules/.bin link from ${worktree_path}" >>"$LOGFILE"
	return 0
}

_dlw_restore_worktree_deps() {
	local worktree_path="$1"
	local repo_path="$2"

	[[ -z "$worktree_path" || -z "$repo_path" ]] && return 0
	[[ ! -d "$worktree_path" || ! -d "$repo_path" ]] && return 0
	[[ "${WORKTREE_NODE_MODULES_RESTORE_ENABLED:-1}" == "1" ]] || return 0

	# Keep the helper path valid on subsequent calls after lazy loading.
	local SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
	if ! declare -F _with_worktree_dependency_locks >/dev/null 2>&1; then
		# shellcheck source=worktree-helper-add.sh
		source "${SCRIPT_DIR}/worktree-helper-add.sh" || return 0
	fi
	_with_worktree_dependency_locks "$worktree_path" "$repo_path" dispatch _dlw_restore_packages >>"$LOGFILE" 2>&1
	return 0
}

_dlw_restore_packages() {
	local worktree_path="$1"
	local repo_path="$2"
	# Find directories in the worktree that have a package.json but are
	# missing node_modules. Only check top-level and one level deep —
	# deeper nesting is unlikely and find is expensive.
	local _pkg_dir=""
	local _attempted=0
	local _max_dirs="${WORKTREE_NODE_MODULES_RESTORE_MAX_DIRS:-2}"
	local _restore_root="${WORKTREE_NODE_MODULES_RESTORE_ROOT_ENABLED:-auto}"
	[[ "$_max_dirs" =~ ^[0-9]+$ ]] || _max_dirs=2
	while IFS= read -r _pkg_dir; do
		if ((_attempted >= _max_dirs)); then
			break
		fi
		local _dir=""
		_dir=$(dirname "$_pkg_dir") || continue
		local _rel_dir=""
		_rel_dir="${_dir#"$worktree_path"}" || continue
		# _rel_dir is now e.g. "/.opencode" or "" (for root package.json)
		if [[ -z "$_rel_dir" && "$_restore_root" != "1" && "$_restore_root" != "auto" ]]; then
			_dlw_remove_generated_root_node_tool_link "$worktree_path" "$repo_path"
			echo "[dispatch_with_dedup] Skipping root node_modules restore for ${worktree_path} (set WORKTREE_NODE_MODULES_RESTORE_ROOT_ENABLED=1 to enable)" >>"$LOGFILE"
			continue
		fi
		local _src_nm="${repo_path}${_rel_dir}/node_modules"
		local _dst_nm="${worktree_path}${_rel_dir}/node_modules"
		# The validator accepts only a package-local package-lock.json or
		# pnpm-lock.yaml (not bun.lock, nor a workspace member whose lock is at
		# the root); skip guaranteed rejections before they spend the budget.
		if [[ -d "$_src_nm" && ! -d "$_dst_nm" ]] &&
			[[ -f "${_dir}/package-lock.json" || -f "${_dir}/pnpm-lock.yaml" ]]; then
			# Rejections also spend preparation time and must not exhaust the
			# prelaunch lease by retrying every package in a large worktree.
			_attempted=$((_attempted + 1))
			if ! _provision_worktree_node_modules "$worktree_path" "$repo_path" "${_rel_dir#/}" >>"$LOGFILE" 2>&1; then
				echo "[dispatch_with_dedup] Dependency provisioning unavailable; no external permission granted" >>"$LOGFILE"
			fi
		fi
	done < <(find "$worktree_path" -maxdepth 3 -name "package.json" -not -path "*/node_modules/*" 2>/dev/null)
	return 0
}
