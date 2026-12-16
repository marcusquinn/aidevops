#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2034,SC2155

# =============================================================================
# Git Worktree Helper Script -- Orchestrator
# =============================================================================
# Manage multiple working directories for parallel branch work.
# Each worktree is an independent directory on a different branch,
# sharing the same git database.
#
# Usage:
#   worktree-helper.sh [--repo <path> | -C <path>] <command> [options]
#
# Commands:
#   add <branch> [path] [--issue NNN] [--base REF] [--fresh-on-collision]
#                          Create worktree for branch (auto-names path)
#   list                   List all worktrees with status
#   remove <path|branch>   Remove a worktree
#   status                 Show current worktree info
#   switch <branch>        Open/create worktree for branch (prints path)
#   clean [--auto] [--capacity] [--force-merged]  Run registry cleanup
#   recovery [plan|apply] Inventory archives, write a plan, or explicitly apply
#                         one exact manifest with a new receipt
#   adopt <path> <session> <task>  Explicitly claim a registered dead-owner worktree
#   help                   Show this help
#
# Examples:
#   worktree-helper.sh add feature/auth
#   worktree-helper.sh switch bugfix/login
#   worktree-helper.sh list
#   worktree-helper.sh remove feature/auth
#   worktree-helper.sh clean
#
# Sub-libraries (sourced below):
#   worktree-helper-integration.sh  localdev + preview proxy integration
#   worktree-helper-git.sh          git utilities + stale remote handling
#   worktree-helper-add.sh          path utils + cmd_add and all its helpers
#   worktree-helper-cmds.sh         cmd_list, remove, status, switch, registry, help
#   worktree-clean-lib.sh           cmd_clean canonical preflight and registry CLI
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
source "${SCRIPT_DIR}/shared-constants.sh"

# shellcheck source=./disk-capacity-lib.sh
source "${SCRIPT_DIR}/disk-capacity-lib.sh"

# t2559: canonical-guard-helper.sh provides is_registered_canonical,
# assert_git_available, assert_main_worktree_sane. Sourced after
# shared-constants.sh so its fallback colour vars are available if this
# module is loaded standalone. Guarded in case older deployments lack
# the helper — sourcing errors fail open (guards become no-ops).
if [[ -f "${SCRIPT_DIR}/canonical-guard-helper.sh" ]]; then
	# shellcheck source=/dev/null
	source "${SCRIPT_DIR}/canonical-guard-helper.sh"
fi

# t2976/GH#23074: canonical audit logger for worktree-removal events
# (removed / skipped), including optional guard context when callers provide it.
# Fallback definitions guard against set -u failures when the helper is absent
# (e.g. older deployments). The source block below overrides these when the file exists.
# The stub uses command -v so it is only defined when the real function is not yet
# loaded — prevents unconditional overwrite when audit-worktree-removal-helper.sh was
# already sourced by a caller (e.g. pulse-cleanup.sh) before worktree-helper.sh is
# re-sourced; the double-source guard in that helper would otherwise prevent restore.
_WTAR_REMOVED="${_WTAR_REMOVED:-removed}"
_WTAR_SKIPPED="${_WTAR_SKIPPED:-skipped}"
command -v log_worktree_removal_event >/dev/null 2>&1 || log_worktree_removal_event() { :; }
if [[ -f "${SCRIPT_DIR}/audit-worktree-removal-helper.sh" ]]; then
	# shellcheck source=audit-worktree-removal-helper.sh
	source "${SCRIPT_DIR}/audit-worktree-removal-helper.sh"
fi
if [[ -f "${SCRIPT_DIR}/worktree-recovery-lifecycle-helper.sh" ]]; then
	# shellcheck source=worktree-recovery-lifecycle-helper.sh
	source "${SCRIPT_DIR}/worktree-recovery-lifecycle-helper.sh"
fi
# Caller ID used in every log_worktree_removal_event call below (avoids repeated literals).
_WTAR_WH_CALLER="worktree-helper.sh"

set -euo pipefail

[[ -z "${BOLD+x}" ]] && BOLD='\033[1m'

# nice — ownership registry functions are centralised in shared-constants.sh (t189):
#   register_worktree, unregister_worktree, check_worktree_owner,
#   is_worktree_owned_by_others, prune_worktree_registry

# =============================================================================
# Localdev + Preview Proxy Constants
# =============================================================================
# These constants are used by worktree-helper-integration.sh and must be
# defined before sourcing that sub-library.

readonly LOCALDEV_PORTS_FILE="$HOME/.local-dev-proxy/ports.json"
readonly LOCALDEV_HELPER="${SCRIPT_DIR}/localdev-helper.sh"

# =============================================================================
# Preview Proxy Integration (GH#21560)
# =============================================================================
readonly PREVIEW_PROXY_HELPER="${SCRIPT_DIR}/preview-proxy-helper.sh"

# =============================================================================
# Sub-Libraries
# =============================================================================

# shellcheck source=./worktree-helper-integration.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/worktree-helper-integration.sh"

# shellcheck source=./worktree-helper-git.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/worktree-helper-git.sh"

# shellcheck source=./worktree-paths.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/worktree-paths.sh"

# shellcheck source=./worktree-helper-add.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/worktree-helper-add.sh"

# shellcheck source=./worktree-helper-cmds.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/worktree-helper-cmds.sh"

# shellcheck source=./worktree-helper-initializing.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/worktree-helper-initializing.sh"

# =============================================================================
# Clean Command sub-library (worktree-clean-lib.sh)
# =============================================================================
# shellcheck source=./worktree-clean-lib.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/worktree-clean-lib.sh"

# =============================================================================
# MAIN
# =============================================================================

# Print one refusal reason for cmd_adopt (GH#33853) and fail.
_adopt_refuse() {
	local reason="$1"
	printf 'adopt refused: %s\n' "$reason" >&2
	return 1
}

# Adoption is explicit, never a side effect of verify-owner. Recheck the complete
# lease and liveness under a SQLite write transaction; preserve task and batch.
cmd_adopt() {
	local requested_path="${1:-}" session_id="${2:-}" task_id="${3:-}"
	[[ $# -eq 3 ]] || { _adopt_refuse "usage: worktree-helper.sh adopt <path> <session> <task>"; return 1; }
	[[ "$session_id" =~ ^ses_[A-Za-z0-9_-]+$ ]] || { _adopt_refuse "session must be an OpenCode ses_ identifier"; return 1; }
	[[ -n "$task_id" ]] || { _adopt_refuse "task is empty; adopt requires the registered task ID"; return 1; }
	_wt_is_trusted_opencode_session "$session_id" || { _adopt_refuse "session does not match the current OPENCODE_SESSION_ID"; return 1; }
	[[ -d "$requested_path" && ! -L "$requested_path" ]] || { _adopt_refuse "path is not an existing non-symlink directory"; return 1; }
	local wt_path="" git_dir="" common_dir="" branch="" snapshot=""
	wt_path=$(_wt_registry_lookup_path "$requested_path") || { _adopt_refuse "path could not be resolved in the worktree registry"; return 1; }
	[[ "$(git -C "$wt_path" rev-parse --show-toplevel)" == "$wt_path" ]] || { _adopt_refuse "path is not a Git worktree root"; return 1; }
	git_dir=$(git -C "$wt_path" rev-parse --absolute-git-dir) || { _adopt_refuse "Git directory is unreadable"; return 1; }
	common_dir=$(git -C "$wt_path" rev-parse --path-format=absolute --git-common-dir) || { _adopt_refuse "Git common directory is unreadable"; return 1; }
	[[ "$git_dir" != "$common_dir" ]] || { _adopt_refuse "path is a canonical checkout, not a linked worktree"; return 1; }
	branch=$(git -C "$wt_path" symbolic-ref --quiet --short HEAD) || { _adopt_refuse "worktree HEAD is detached"; return 1; }
	snapshot=$(check_worktree_owner_snapshot "$wt_path") || { _adopt_refuse "worktree has no registry owner row"; return 1; }
	local old_pid="" old_session="" old_batch="" old_task="" old_created="" old_start=""
	IFS='|' read -r old_pid old_session old_batch old_task old_created old_start <<<"$snapshot"
	[[ "$old_pid" =~ ^[1-9][0-9]*$ ]] || { _adopt_refuse "registry owner PID is invalid"; return 1; }
	if [[ "$old_task" != "$task_id" ]]; then
		if [[ -z "$old_task" ]]; then
			_adopt_refuse "registry task_id is empty; adopt requires a matching task ID. If this worktree belongs to the current session, run pre-edit-check.sh (or aidevops_pre_edit_check) in it to re-claim"
		else
			_adopt_refuse "task does not match the registered task ID"
		fi
		return 1
	fi
	# Permission errors and PID reuse are conservatively treated as live.
	python3 - "$old_pid" <<'PY' || { _adopt_refuse "registered owner is live or its liveness is unavailable"; return 1; }
import os
import sys
try:
    os.kill(int(sys.argv[1]), 0)
except ProcessLookupError:
    sys.exit(0)
except OSError:
    pass
sys.exit(1)
PY
	"${SCRIPT_DIR}/audit-log-helper.sh" log operation.verify \
		"Explicit worktree adoption requested" "session=$session_id" "task=$task_id" >/dev/null || return 1
	local new_pid="" new_start="" new_comm=""
	new_pid=$(_resolve_worktree_owner_pid "") || return 1
	new_start=$(_wt_process_start_token_for_pid "$new_pid") || return 1
	new_comm=$(_get_proc_comm "$new_pid")
	python3 "${SCRIPT_DIR}/shared-worktree-registry-owner.py" adopt \
		"$WORKTREE_REGISTRY_DB" "$wt_path" "$branch" "$new_pid" "$session_id" \
		"$old_batch" "$old_task" "$new_comm" "$new_start" \
		"$old_pid" "$old_session" "$old_batch" "$old_task" "$old_created" "$old_start" || return 1
	# GH#43068: the adopter must also hold a lifecycle run, or cleanup could
	# retire the tree under it once the original creator is gone.
	if ! _wt_admit_lifecycle_owner "$wt_path" "$new_pid" "$session_id" "$old_task" 0; then
		_wt_lifecycle_compensate_owner_row "$wt_path" "$new_pid" "$session_id" "$new_start" || true
		_adopt_refuse "lifecycle registry refused the adopting owner; the worktree may already be retiring"
		return 1
	fi
	_registry_verify_owner "$wt_path" "$session_id" >/dev/null || return 1
	"${SCRIPT_DIR}/audit-log-helper.sh" log config.change \
		"Worktree adoption verified" "session=$session_id" "task=$task_id" >/dev/null || return 1
	printf 'ADOPTED\n'
	return 0
}

_wt_enter_target_repo() {
	local target_repo="$1"
	if [[ -z "$target_repo" ]]; then
		printf 'Error: --repo/-C requires a repository directory path\n' >&2
		return 1
	fi
	if [[ ! -d "$target_repo" ]]; then
		printf 'Error: repository directory not found: %s\n' "$target_repo" >&2
		return 1
	fi
	cd "$target_repo" || {
		printf 'Error: unable to enter repository directory: %s\n' "$target_repo" >&2
		return 1
	}
	return 0
}

main() {
	local target_repo=""
	while [[ $# -gt 0 ]]; do
		local opt_arg="$1"
		case "$opt_arg" in
		--repo | -C)
			local opt_val="${2:-}"
			if [[ $# -lt 2 || -z "$opt_val" ]]; then
				printf 'Error: %s requires a repository directory path\n' "$opt_arg" >&2
				return 1
			fi
			target_repo="$opt_val"
			shift 2
			;;
		--repo=* | -C=*)
			target_repo="${opt_arg#*=}"
			if [[ -z "$target_repo" ]]; then
				printf 'Error: %s requires a repository directory path\n' "${opt_arg%%=*}" >&2
				return 1
			fi
			shift
			;;
		*)
			break
			;;
		esac
	done

	if [[ -n "$target_repo" ]]; then
		_wt_enter_target_repo "$target_repo" || return 1
	fi

	local command="${1:-help}"
	shift || true

	case "$command" in
	run)
		python3 "${SCRIPT_DIR}/worktree-managed-run.py" "$@"
		;;
	adopt)
		cmd_adopt "$@"
		;;
	add)
		cmd_add "$@"
		;;
	list | ls)
		cmd_list "$@"
		;;
	remove | rm)
		cmd_remove "$@"
		;;
	status | st)
		cmd_status "$@"
		;;
	switch | sw)
		cmd_switch "$@"
		;;
	clean)
		cmd_clean "$@"
		;;
	recovery)
		cmd_recovery "$@"
		;;
	recover-initializing)
		cmd_recover_initializing "$@"
		;;
	registry | reg)
		cmd_registry "$@"
		;;
	help | --help | -h)
		cmd_help
		;;
	*)
		echo -e "${RED}Unknown command: $command${NC}"
		echo "Run 'worktree-helper.sh help' for usage"
		return 1
		;;
	esac
}

main "$@"
