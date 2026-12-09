#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2034,SC2155
# =============================================================================
# Worktree Helper -- Commands Sub-Library
# =============================================================================
# Top-level command implementations: list, remove, status, switch, registry,
# and help. These depend on functions from worktree-helper-add.sh and
# worktree-helper-git.sh which are sourced first by the orchestrator.
#
# Usage: source "${SCRIPT_DIR}/worktree-helper-cmds.sh"
#
# Dependencies:
#   - shared-constants.sh (colour vars, print_* helpers)
#   - worktree-helper-git.sh (get_default_branch, get_repo_root,
#     get_repo_name, get_current_branch, is_main_worktree)
#   - worktree-helper-add.sh (trash_path, worktree_has_changes,
#     worktree_exists_for_branch, get_worktree_path_for_branch,
#     _remove_resolve_path, _remove_show_owner_error,
#     is_worktree_owned_by_others, unregister_worktree, prune_worktree_registry)
#   - worktree-helper-integration.sh (localdev_auto_branch_rm,
#     preview_proxy_auto_free)
#   - _WTAR_REMOVED, _WTAR_SKIPPED, _WTAR_WH_CALLER must be set by orchestrator
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_WORKTREE_CMDS_LIB_LOADED:-}" ]] && return 0
_WORKTREE_CMDS_LIB_LOADED=1
_WT_REMOVE_MODE_MANUAL="manual"
_WT_BOOL_TRUE="true"
_WT_BOOL_FALSE="false"

# Defensive SCRIPT_DIR fallback
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

if [[ -f "${SCRIPT_DIR}/full-loop-cleanup-receipt.sh" ]]; then
	# shellcheck source=./full-loop-cleanup-receipt.sh
	source "${SCRIPT_DIR}/full-loop-cleanup-receipt.sh"
fi

# --- cmd_list ---

# List all worktrees with branch names, merge status, and current marker.
cmd_list() {
	echo -e "${BOLD}Git Worktrees:${NC}"
	echo ""

	local current_path
	current_path=$(pwd)

	# Parse worktree list
	local worktree_path=""
	local worktree_branch=""
	local is_bare=0

	while IFS= read -r line; do
		if [[ "$line" =~ ^worktree\ (.+)$ ]]; then
			worktree_path="${BASH_REMATCH[1]}"
		elif [[ "$line" =~ ^branch\ refs/heads/(.+)$ ]]; then
			worktree_branch="${BASH_REMATCH[1]}"
		elif [[ "$line" == "bare" ]]; then
			is_bare=1
		elif [[ -z "$line" ]]; then
			# End of entry, print it
			if [[ -n "$worktree_path" ]]; then
				local marker=""
				if [[ "$worktree_path" == "$current_path" ]]; then
					marker=" ${GREEN}← current${NC}"
				fi

				if [[ "$is_bare" -eq 1 ]]; then
					echo -e "  ${YELLOW}(bare)${NC} $worktree_path"
				else
					# Check if branch is merged into default branch
					local merged_marker=""
					local default_branch
					default_branch=$(get_default_branch)
					local merged_branches=""
					merged_branches=$(git branch --merged "$default_branch" 2>/dev/null || true)
					if [[ -n "$worktree_branch" ]] && grep -q "^\s*$worktree_branch$" <<<"$merged_branches"; then
						merged_marker=" ${YELLOW}(merged)${NC}"
					fi

					echo -e "  ${BOLD}$worktree_branch${NC}$merged_marker$marker"
					echo -e "    $worktree_path"
				fi
				echo ""
			fi
			worktree_path=""
			worktree_branch=""
			is_bare=0
		fi
	done < <(
		git worktree list --porcelain
		echo ""
	)

	return 0
}

# --- cmd_remove helpers ---

# Explain a shared removal-guard refusal to an explicit/manual caller without
# exposing process details. Background cleanup callers do not call this helper.
# Args: $1=path_to_remove, $2=machine-readable guard reason
_remove_show_guard_error() {
	local path_to_remove="$1"
	local guard_reason="$2"

	printf '%b\n' "${RED}Error: Worktree removal refused: ${path_to_remove}${NC}" >&2
	case "$guard_reason" in
	current-worktree)
		printf '%s\n' "Reason: current-worktree — this command is running from inside the target." >&2
		printf '%s\n' "Recovery: change directory outside the target, then retry. --force cannot bypass this protection." >&2
		;;
	private-lifecycle-retirement)
		printf '%s\n' "Reason: private-lifecycle-retirement — the target is an archived tree awaiting journaled lifecycle retirement (GH#41503)." >&2
		printf '%s\n' "Recovery: let the Pulse staging sweep finish it, or run the recovery command it reports. --force cannot bypass this protection." >&2
		;;
	canonical-skip)
		printf '%s\n' "Reason: canonical-skip — the target is a registered canonical checkout." >&2
		printf '%s\n' "Recovery: preserve the canonical checkout and remove only an eligible linked worktree. --force cannot bypass this protection." >&2
		;;
	git-worktree-locked)
		printf '%s\n' "Reason: git-worktree-locked — Git metadata marks this worktree as explicitly locked." >&2
		printf '%s\n' "Recovery: preserve the worktree, or unlock it only after its owning observation or session has ended. --force cannot bypass this protection." >&2
		;;
	git-metadata-unreadable)
		printf '%s\n' "Reason: git-metadata-unreadable — the guard could not prove the exact worktree registration is readable and unlocked." >&2
		printf '%s\n' "Recovery: repair Git metadata access and verify the exact worktree block is unlocked before retrying. --force cannot bypass this protection." >&2
		;;
	git-worktree-identity-changed)
		printf '%s\n' "Reason: git-worktree-identity-changed — the worktree path, Git administration or HEAD changed or became unreadable during the archive/removal step." >&2
		printf '%s\n' "Recovery: the source was preserved; verify 'git worktree list --porcelain' still lists the exact path, then retry. --force cannot bypass this protection." >&2
		;;
	compact-recovery-capture-failed)
		printf '%s\n' "Reason: compact-recovery-capture-failed — the recoverable archive could not be captured or verified; the source was preserved." >&2
		printf '%s\n' "Recovery: read the capture diagnostic above or ${AIDEVOPS_CLEANUP_LOG:-${HOME}/.aidevops/logs/cleanup_worktrees.log}, resolve it, then retry. --force cannot bypass this protection." >&2
		;;
	*)
		printf '%s\n' "Reason: ${guard_reason:-guard-refused} — the shared safety guard did not authorize removal." >&2
		printf '%s\n' "Recovery: inspect the cleanup audit log, resolve the safety condition, then retry." >&2
		;;
	esac
	return 0
}

# Preserve a specific post-archive refusal, falling back to the generic notice.
_remove_show_archive_failure() {
	local path_to_remove="$1"
	if [[ -n "${WORKTREE_REMOVAL_GUARD_REASON:-}" ]]; then
		_remove_show_guard_error "$path_to_remove" "$WORKTREE_REMOVAL_GUARD_REASON"
	else
		printf '%b\n' "${YELLOW}Cleanup stopped: the source remains protected and its recoverable archive was retained.${NC}"
	fi
	return 0
}

# Validate that a resolved worktree path is safe to remove.
# Checks: shared non-overridable removal guard, then ownership.
# Args: $1=path_to_remove
# Returns 0 if safe to remove, 1 if blocked.
_remove_validate_path() {
	local path_to_remove="$1"
	local guard_caller="${SCRIPT_NAME:-worktree-helper.sh}"

	# The shared guard blocks canonical repos, Git-locked or metadata-unreadable
	# worktrees and this shell's cwd. --force may override ownership or
	# dirty-state policy, but it must never override these preservation
	# boundaries.
	if ! worktree_removal_guard "$path_to_remove" "$guard_caller" "$_WT_REMOVE_MODE_MANUAL"; then
		_remove_show_guard_error "$path_to_remove" "${WORKTREE_REMOVAL_GUARD_REASON:-}"
		return 1
	fi

	# Don't allow removing main worktree
	# NOTE: avoid piping git worktree list through head — with set -o pipefail
	# and many worktrees, head closes the pipe early, git gets SIGPIPE (exit 141),
	# and pipefail propagates the failure causing set -e to abort the script.
	local _porcelain main_worktree
	_porcelain=$(git worktree list --porcelain)
	main_worktree="${_porcelain%%$'\n'*}"      # first line
	main_worktree="${main_worktree#worktree }" # strip prefix
	if [[ "$path_to_remove" == "$main_worktree" ]]; then
		echo -e "${RED}Error: Cannot remove main worktree${NC}"
		return 1
	fi

	# Check if we're currently in the worktree to remove
	if [[ "$(pwd)" == "$path_to_remove"* ]]; then
		echo -e "${RED}Error: Cannot remove worktree while inside it${NC}"
		echo "First: cd $(get_repo_root)" || exit
		return 1
	fi

	# Ownership check (t189): refuse to remove worktrees owned by other sessions
	if is_worktree_owned_by_others "$path_to_remove"; then
		_remove_show_owner_error "$path_to_remove"
		if [[ "${WORKTREE_FORCE_REMOVE:-}" != "1" ]]; then
			# t2976: audit log — removal blocked by ownership registry
			log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$path_to_remove" "owned-skip" "skipped"
			return 1
		fi
		echo -e "${YELLOW}--force specified, proceeding with removal${NC}"
	fi

	# GH#35224: fail before any recovery archive or producer reservation exists.
	# Without --force Git refuses a dirty tree only after the archive is made,
	# and a later clean retry then hits permanent producer:source-drift.
	if [[ "${WORKTREE_FORCE_REMOVE:-}" != "1" ]] && worktree_has_changes "$path_to_remove"; then
		printf '%b\n' "${RED}Error: Worktree removal refused: ${path_to_remove}${NC}" >&2
		printf '%s\n' "Reason: worktree has uncommitted changes; re-run with --force to archive and remove." >&2
		printf '%s\n' "Recovery: commit or discard the changes, or run 'worktree-helper.sh remove <path> --force' to archive them and remove the worktree." >&2
		log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$path_to_remove" "dirty-requires-force" "skipped"
		return 1
	fi

	return 0
}

_remove_finalize_post_removal() {
	local removed_branch="$1"
	local cleanup_receipt="$2"
	local path_to_remove="$3"

	# GH#34285: remove aidevops-labelled Docker resources for this worktree.
	if declare -F docker_resource_auto_teardown >/dev/null 2>&1; then
		docker_resource_auto_teardown "$path_to_remove"
	fi
	if [[ -n "$removed_branch" ]]; then
		localdev_auto_branch_rm "$removed_branch"
		preview_proxy_auto_free "$removed_branch"
		if [[ "${AIDEVOPS_WORKTREE_MAINTENANCE_KEEP_BRANCH:-}" == 1 ]]; then
			printf 'branch preserved: explicit worker archive plan for %s\n' "$removed_branch"
		elif [[ -f "${SCRIPT_DIR}/local-branch-cleanup-helper.sh" ]]; then
			bash "${SCRIPT_DIR}/local-branch-cleanup-helper.sh" --repo "$(get_repo_root)" --branch "$removed_branch" --apply ||
				printf 'branch preserved: local branch cleanup failed for %s\n' "$removed_branch" >&2
		else
			printf 'branch preserved: local branch cleanup helper unavailable for %s\n' "$removed_branch" >&2
		fi
	fi
	if [[ -z "$cleanup_receipt" ]]; then
		return 0
	fi
	if ! declare -F full_loop_mark_cleanup_receipt_cleaned >/dev/null 2>&1 ||
		! full_loop_mark_cleanup_receipt_cleaned "$cleanup_receipt" "$path_to_remove"; then
		printf '%b\n' "${YELLOW}Partial cleanup: worktree removal was audited, but its durable cleanup receipt was not transitioned.${NC}" >&2
		return 1
	fi
	return 0
}

_remove_cleanup_and_execute() {
	local path_to_remove="$1"
	local repo_context=""
	local completed_mode="trash"
	local recoverable_archive=""
	local force_remove="$_WT_BOOL_FALSE"
	local audit_context="recovery_path=archive-first"
	local cleanup_receipt=""
	repo_context=$(get_repo_root) || return 1
	if [[ "${WORKTREE_FORCE_REMOVE:-}" == "1" ]]; then
		force_remove="$_WT_BOOL_TRUE"
	fi
	if declare -F full_loop_cleanup_receipt_for_worktree >/dev/null 2>&1; then
		cleanup_receipt=$(full_loop_cleanup_receipt_for_worktree "$path_to_remove" 2>/dev/null || true)
	fi

	# Capture branch name before removal for localdev cleanup (t1224.8)
	local removed_branch=""
	removed_branch="$(git -C "$path_to_remove" branch --show-current 2>/dev/null || echo "")"
	# Close the validation/removal race as tightly as possible. A process may
	# claim the worktree after cmd_remove validates it; recheck immediately
	# before the directory is moved or deregistered.
	if ! worktree_removal_guard "$path_to_remove" "${SCRIPT_NAME:-worktree-helper.sh}" "$_WT_REMOVE_MODE_MANUAL"; then
		_remove_show_guard_error "$path_to_remove" "${WORKTREE_REMOVAL_GUARD_REASON:-}"
		return 1
	fi
	if ! archive_worktree_path_recoverably "$path_to_remove" "${SCRIPT_NAME:-worktree-helper.sh}" \
		"manual-cleanup"; then
		_remove_show_guard_error "$path_to_remove" "${WORKTREE_REMOVAL_GUARD_REASON:-}"
		return 1
	fi
	recoverable_archive="$WORKTREE_RECOVERABLE_ARCHIVE_PATH"
	printf 'Recovery archive: %s\n' "$recoverable_archive"

	echo -e "${BLUE}Removing worktree: $path_to_remove${NC}"
	# Verify compact recovery first, then let native Git remove the source. A lock
	# acquired at any point before that command keeps the registered source
	# intact, while an interruption after it still leaves the archive.
	if ! remove_archived_worktree_path "$path_to_remove" "$recoverable_archive" \
		"${SCRIPT_NAME:-worktree-helper.sh}" "$_WT_REMOVE_MODE_MANUAL" \
		"$audit_context" "" "$force_remove"; then
		_remove_show_archive_failure "$path_to_remove"
		return 1
	fi
	if ! prune_missing_worktree_metadata "$repo_context" "$path_to_remove"; then
		printf '%b\n' "${YELLOW}Partial cleanup: the worktree archive is retained, but Git metadata verification failed.${NC}"
		printf '%s\n' "Recovery: preserve the archive, resolve Git metadata permissions, then verify the exact worktree is absent from 'git worktree list --porcelain'."
		log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$path_to_remove" "metadata-prune-failed" "partial-cleanup"
		return 1
	fi

	# Unregister ownership (t189)
	unregister_worktree "$path_to_remove"

	echo -e "${GREEN}Worktree removed successfully${NC}"

	# t2976: audit log — manual removal completed
	log_worktree_removal_event "$_WTAR_REMOVED" "$_WTAR_WH_CALLER" "$path_to_remove" "$_WT_REMOVE_MODE_MANUAL" "$completed_mode" "$audit_context"

	_remove_finalize_post_removal "$removed_branch" "$cleanup_receipt" "$path_to_remove" || return 1

	return 0
}

# --- cmd_remove ---

# Remove a worktree by branch name or path, with optional --force.
cmd_remove() {
	local target=""

	# Parse arguments
	while [[ $# -gt 0 ]]; do
		local _ropt="$1"
		shift
		case "$_ropt" in
		--force | -f)
			# Compatibility spelling; never bypass registry evidence.
			:
			;;
		*)
			target="$_ropt"
			;;
		esac
	done

	if [[ -z "$target" ]]; then
		echo -e "${RED}Error: Path or branch name required${NC}"
		echo "Usage: worktree-helper.sh remove <path|branch> [--force]"
		return 1
	fi

	# Resolve target to an absolute path
	local path_to_remove
	if ! path_to_remove=$(_remove_resolve_path "$target"); then
		return 1
	fi

	# The registry validates the generation, owners and preservation. Do not
	# infer authority from legacy ownership, cwd scans or branch/PR status.
	# shellcheck source=./worker-lifecycle-state.sh
	source "${BASH_SOURCE[0]%/*}/worker-lifecycle-state.sh" || return 1
	# GH#36494: an explicit operator request prints the refusal's next step.
	# GH#37432: an explicit removal may end the calling session's own run.
	if ! WORKER_LIFECYCLE_EXPLAIN_REFUSAL=1 WORKER_LIFECYCLE_RELINQUISH_CALLER=1 \
		worker_lifecycle_cleanup_worktree "$path_to_remove"; then
		printf 'Retirement refused; worktree retained: %s\n' "$path_to_remove" >&2
		printf '%s\n' '--force cannot override lifecycle registry checks.' >&2
		return 1
	fi

	return 0
}

# --- cmd_status ---

# Show status of the current worktree (repo, branch, type, total count).
cmd_status() {
	local repo_root
	repo_root=$(get_repo_root)

	if [[ -z "$repo_root" ]]; then
		echo -e "${RED}Error: Not in a git repository${NC}"
		return 1
	fi

	local current_branch
	current_branch=$(get_current_branch)

	echo -e "${BOLD}Current Worktree Status:${NC}"
	echo ""
	echo -e "  Repository: ${BOLD}$(get_repo_name)${NC}"
	echo -e "  Branch:     ${BOLD}$current_branch${NC}"
	echo -e "  Path:       $(pwd)"

	if is_main_worktree; then
		echo -e "  Type:       ${BLUE}Main worktree${NC}"
	else
		echo -e "  Type:       ${GREEN}Linked worktree${NC}"
	fi

	# Count total worktrees
	local count
	count=$(git worktree list | wc -l | tr -d ' ')
	echo ""
	echo -e "  Total worktrees: $count"

	if [[ "$count" -gt 1 ]]; then
		echo ""
		echo "Run 'worktree-helper.sh list' to see all worktrees"
	fi

	return 0
}

# --- cmd_switch ---

# Switch to a worktree for the given branch, creating one if needed.
cmd_switch() {
	local branch="${1:-}"

	if [[ -z "$branch" ]]; then
		echo -e "${RED}Error: Branch name required${NC}"
		echo "Usage: worktree-helper.sh switch <branch>"
		return 1
	fi

	# Check if worktree exists for this branch
	if worktree_exists_for_branch "$branch"; then
		local path
		path=$(get_worktree_path_for_branch "$branch")
		echo -e "${GREEN}Worktree exists for '$branch'${NC}"
		echo ""
		echo "Path: $path"
		echo ""
		echo "To switch:"
		echo "  cd $path" || exit
		return 0
	fi

	# Create new worktree
	echo -e "${BLUE}No worktree for '$branch', creating one...${NC}"
	cmd_add "$branch"
	return $?
}

# --- cmd_registry ---

# Verify the caller's live session owns a linked worktree. Read-only: never
# re-claims or adopts. Prints VERIFIED (0); prints STALE_OWNER_SAME_SESSION and
# returns 3 when the row names this session but its owner process exited or its
# PID was recycled (for example after a host reboot, GH#33853), so callers can
# recommend pre-edit re-claim instead of adopt. Every other failure returns 1
# without output. Exit 3 is part of the verify-owner CLI contract.
_registry_verify_owner() {
	local wt_path="${1:-}"
	local session_id="${2:-}"
	[[ -n "$wt_path" && "$session_id" == ses_* ]] || return 1

	local registry_path=""
	registry_path=$(_wt_registry_lookup_path "$wt_path") || return 1
	_wt_path_is_canonical "$registry_path" && return 1

	local snapshot="" owner_pid="" owner_session="" owner_process_start=""
	local owner_batch="" owner_task="" owner_created="" current_process_start=""
	snapshot=$(check_worktree_owner_snapshot "$registry_path" 2>/dev/null) || return 1
	IFS='|' read -r owner_pid owner_session owner_batch owner_task owner_created owner_process_start <<<"$snapshot"
	[[ "$owner_session" == "$session_id" && "$owner_pid" =~ ^[0-9]+$ ]] || return 1
	if ! kill -0 "$owner_pid" 2>/dev/null; then
		# kill -0 also fails for a live process owned by another user; only a
		# process that ps cannot find is reported as exited.
		if ps -p "$owner_pid" >/dev/null 2>&1; then
			return 1
		fi
		printf 'STALE_OWNER_SAME_SESSION\n'
		return 3
	fi
	current_process_start=$(_wt_process_start_token_for_pid "$owner_pid") || return 1
	[[ -n "$owner_process_start" ]] || return 1
	if [[ "$current_process_start" != "$owner_process_start" ]]; then
		# The recorded owner exited and its PID now names a different process.
		printf 'STALE_OWNER_SAME_SESSION\n'
		return 3
	fi
	printf 'VERIFIED\n'
	return 0
}

cmd_registry() {
	local subcmd="${1:-list}"

	case "$subcmd" in
	list | ls)
		[[ ! -f "$WORKTREE_REGISTRY_DB" ]] && {
			echo "No registry entries"
			return 0
		}
		echo -e "${BOLD}Worktree Ownership Registry:${NC}"
		echo ""
		local entries
		entries=$(sqlite3 -separator '|' "$WORKTREE_REGISTRY_DB" "
                SELECT worktree_path, branch, owner_pid, owner_session, owner_batch, task_id, created_at
                FROM worktree_owners ORDER BY created_at DESC;
            " 2>/dev/null || echo "")
		if [[ -z "$entries" ]]; then
			echo "  (empty)"
			return 0
		fi
		while IFS='|' read -r wt_path branch pid session batch task created; do
			local alive_status="${RED}dead${NC}"
			if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
				alive_status="${GREEN}alive${NC}"
			fi
			echo -e "  ${BOLD}$branch${NC}"
			echo -e "    Path:    $wt_path"
			echo -e "    PID:     $pid ($alive_status)"
			[[ -n "$session" ]] && echo -e "    Session: $session"
			[[ -n "$batch" ]] && echo -e "    Batch:   $batch"
			[[ -n "$task" ]] && echo -e "    Task:    $task"
			echo -e "    Created: $created"
			echo ""
		done <<<"$entries"
		;;
	prune)
		shift # Remove 'prune' from args
		local verbose=0
		if [[ "${1:-}" == "-v" ]] || [[ "${1:-}" == "--verbose" ]]; then
			verbose=1
			export VERBOSE="1"
		fi

		[[ ! -f "$WORKTREE_REGISTRY_DB" ]] && {
			echo "No registry entries to prune"
			return 0
		}

		# Count before pruning
		local before_count
		before_count=$(sqlite3 "$WORKTREE_REGISTRY_DB" "SELECT COUNT(*) FROM worktree_owners;" 2>/dev/null || echo "0")

		echo -e "${BLUE}Pruning stale registry entries...${NC}"
		[[ "$verbose" -eq 1 ]] && echo ""
		prune_worktree_registry

		# Count after pruning
		local after_count
		after_count=$(sqlite3 "$WORKTREE_REGISTRY_DB" "SELECT COUNT(*) FROM worktree_owners;" 2>/dev/null || echo "0")
		local pruned=$((before_count - after_count))

		echo -e "${GREEN}Done: pruned $pruned of $before_count entries ($after_count remaining)${NC}"
		;;
	verify-owner)
		shift
		_registry_verify_owner "$@"
		return $?
		;;
	release)
		shift
		_registry_release "$@"
		return $?
		;;
	*)
		echo "Usage: worktree-helper.sh registry [list|prune|release [path] [--owner-pid PID] [--session ID]|verify-owner <path> <session>]"
		;;
	esac
	return 0
}

# GH#42216: Release only the caller's own worktree-registry row without removing
# the worktree directory. Fails closed when caller PID/session does not match.
_registry_release() {
	local wt_path=""
	local owner_pid="${OPENCODE_PID:-${PRE_EDIT_OWNER_PID:-${PPID:-$$}}}"
	local owner_session="${OPENCODE_SESSION_ID:-${CLAUDE_SESSION_ID:-}}"

	while [[ $# -gt 0 ]]; do
		local arg="$1"
		local opt_val="${2:-}"
		case "$arg" in
		--owner-pid)
			[[ $# -ge 2 ]] || {
				print_error "--owner-pid requires a value"
				return 1
			}
			owner_pid="$opt_val"
			shift 2
			;;
		--session)
			[[ $# -ge 2 ]] || {
				print_error "--session requires a value"
				return 1
			}
			owner_session="$opt_val"
			shift 2
			;;
		-*)
			print_error "Unknown option for registry release: $arg"
			return 1
			;;
		*)
			if [[ -n "$wt_path" ]]; then
				print_error "Unexpected argument: $arg"
				return 1
			fi
			wt_path="$arg"
			shift
			;;
		esac
	done

	if [[ -z "$wt_path" ]]; then
		wt_path=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
	fi
	if [[ -z "$wt_path" ]]; then
		print_error "Usage: worktree-helper.sh registry release [path] [--owner-pid PID] [--session ID]"
		return 1
	fi

	if unregister_worktree_if_owner_session "$wt_path" "$owner_pid" "$owner_session"; then
		print_success "Released registry ownership for $wt_path (pid=$owner_pid)"
		return 0
	fi
	print_error "Refused to release registry ownership for $wt_path (no matching row for pid=$owner_pid session=${owner_session:-<none>})"
	return 1
}

# --- cmd_help ---

# Print the overview and commands section of the help output.
_help_print_overview_and_commands() {
	cat <<'EOF'
Git Worktree Helper - Parallel Branch Development

OVERVIEW
  Git worktrees allow multiple working directories, each on a different branch,
  sharing the same git database. Perfect for:
  - Multiple terminal tabs on different branches
  - Parallel AI sessions without branch conflicts
  - Quick context switching without stashing

GLOBAL OPTIONS
  --repo <path>, -C <path>
                         Run the subcommand against the Git repository at <path>
                         without requiring a shell cd first (useful in runtimes
                         without a per-command working directory option)

COMMANDS
  add <branch> [path] [--issue NNN] [--base REF]
                         Create worktree for branch
						 Path auto-generated as ~/Git/_worktrees/{repo}-{branch-slug}
                         --issue NNN: explicit issue number for auto-claim (t2260)
                         --base REF:  explicit base for new branch. Default is
                                      origin/<default-branch> (t2802). Also honours
                                      AIDEVOPS_WORKTREE_BASE env var.

  list                   List all worktrees with status

  remove <path|branch> [--force]
                         Remove a worktree (keeps branch)
                         Refuses if owned by another active session (t189)
                         Use --force to override ownership check

  status                 Show current worktree info

  switch <branch>        Get/create worktree for branch (prints path)

  clean [--auto] [--force-merged]
                         Remove worktrees for merged branches
                         --auto: skip confirmation prompt (for automated cleanup)
                         --force-merged: force-remove dirty worktrees when PR is
                           confirmed merged (dirty state = abandoned WIP). Also
                           detects squash merges via gh pr list.
                          Skips worktrees owned by other active sessions (t189)

  recover-initializing <path>
                         Archive then remove a worktree left `locked initializing`
                         by an interrupted add. Refuses other lock reasons, fresh
                         locks, live owners and unverified archives.

  recovery               Read-only inventory of current and legacy recoverable
                         worktree archives. Attributed and unknown buckets remain
                         protected for manual review; this command never deletes.
  recovery plan --output <absolute-path>
                         Write an exact read-only cleanup plan. Existing or
                         symlinked outputs and ambiguous evidence fail closed.
  recovery apply --plan <absolute-path> --receipt <absolute-new-path>
                 --confirm <manifest-token>
                         Apply only exact candidates from a supported plan after
                         locked revalidation, staging, and receipt publication.

  registry [list|prune]  View or prune the ownership registry (t189, t197)
                         list: Show all registered worktrees with ownership info
                         prune [-v|--verbose]: Clean dead/corrupted entries:
                           - Dead PIDs with missing directories
                           - Paths with ANSI escape codes
                           - Test artifacts in /tmp or /var/folders

  help                   Show this help

OWNERSHIP SAFETY (t189)
  Worktrees are registered to the creating session's PID. Removal is blocked
  if another session's process is still alive. This prevents cross-session
  worktree removal that destroys another agent's working directory.

  Registry: ~/.aidevops/.agent-workspace/worktree-registry.db

EOF
	return 0
}

# Print the examples, directory structure, and notes sections of the help output.
_help_print_examples_and_notes() {
	cat <<'EOF'
EXAMPLES
  # Start work on a feature (creates worktree)
  worktree-helper.sh add feature/user-auth
  cd ~/Git/_worktrees/myrepo-feature-user-auth || exit

  # Open another terminal for a bugfix
  worktree-helper.sh add bugfix/login-timeout
  cd ~/Git/_worktrees/myrepo-bugfix-login-timeout || exit

  # List all worktrees
  worktree-helper.sh list

  # After merging, clean up
  worktree-helper.sh clean

  # View ownership registry
  worktree-helper.sh registry list

DIRECTORY STRUCTURE
  ~/Git/myrepo/                                 # Main worktree (main branch)
  ~/Git/_worktrees/myrepo-feature-user-auth/    # Linked worktree (feature/user-auth)
  ~/Git/_worktrees/myrepo-bugfix-login/         # Linked worktree (bugfix/login)

STALE REMOTE DETECTION (t1060, GH#3797)
  When creating a new branch, the script checks for stale remote refs
  on all configured remotes (not just origin).

  Interactive mode:
    - Merged stale: offers to delete (recommended) or continue
    - Unmerged stale: warns and defaults to abort (data safety)

  Headless mode (no tty):
    - Merged stale: auto-deletes the remote ref and continues
    - Unmerged stale: warns but proceeds without deleting

LOCALDEV INTEGRATION (t1224.8)
  For projects registered with 'localdev add', worktree creation auto-runs
  'localdev branch <project> <branch>' to create a subdomain route
  (e.g., feature-auth.myapp.local). Worktree removal auto-cleans the route.

  Detection: matches repo name against ~/.local-dev-proxy/ports.json
  Requires: localdev-helper.sh in the same scripts directory

NOTES
  - All worktrees share the same .git database (commits, stashes, refs)
  - Each worktree is independent - no branch switching affects others
  - Removing a worktree does NOT delete the branch
  - Main worktree cannot be removed

EOF
	return 0
}

_cmd_recovery_plan() {
	local output_path=""
	local max_classify="${AIDEVOPS_WORKTREE_RECOVERY_PLAN_MAX_CLASSIFY:-100}"
	local classification_offset="${AIDEVOPS_WORKTREE_RECOVERY_PLAN_OFFSET:-0}"
	local deadline_seconds="${AIDEVOPS_WORKTREE_RECOVERY_PLAN_DEADLINE_SECONDS:-120}"
	local max_classify_set=0
	local classification_offset_set=0
	local deadline_seconds_set=0
	local option=""

	while [[ "$#" -gt 0 ]]; do
		option="$1"
		shift
		[[ "$#" -gt 0 ]] || return 1
		case "$option" in
		--output)
			[[ -z "$output_path" ]] || return 1
			output_path="$1"
			;;
		--max-classify)
			[[ "$max_classify_set" -eq 0 ]] || return 1
			max_classify="$1"
			max_classify_set=1
			;;
		--offset)
			[[ "$classification_offset_set" -eq 0 ]] || return 1
			classification_offset="$1"
			classification_offset_set=1
			;;
		--deadline-seconds)
			[[ "$deadline_seconds_set" -eq 0 ]] || return 1
			deadline_seconds="$1"
			deadline_seconds_set=1
			;;
		*) return 1 ;;
		esac
		shift
	done
	[[ -n "$output_path" && "$max_classify" =~ ^[0-9]+$ &&
		"${#max_classify}" -le 4 && "$max_classify" -ge 1 && "$max_classify" -le 1000 &&
		"$classification_offset" =~ ^[0-9]+$ && "${#classification_offset}" -le 10 &&
		"$deadline_seconds" =~ ^[0-9]+$ && "${#deadline_seconds}" -le 4 &&
		"$deadline_seconds" -ge 1 && "$deadline_seconds" -le 3600 ]] || {
		printf '%s\n' "Usage: worktree-helper.sh recovery plan --output <absolute-path> [--max-classify <1-1000>] [--offset <non-negative-integer>] [--deadline-seconds <1-3600>]" >&2
		return 1
	}
	declare -F worktree_recovery_plan_write >/dev/null 2>&1 || return 1
	AIDEVOPS_WORKTREE_RECOVERY_PLAN_MAX_CLASSIFY="$max_classify" \
		AIDEVOPS_WORKTREE_RECOVERY_PLAN_OFFSET="$classification_offset" \
		AIDEVOPS_WORKTREE_RECOVERY_PLAN_DEADLINE_SECONDS="$deadline_seconds" \
		worktree_recovery_plan_write "$output_path" || return 1
	return 0
}

_cmd_recovery_apply() {
	local plan_path=""
	local receipt_path=""
	local confirmation=""
	local option=""

	while [[ "$#" -gt 0 ]]; do
		option="$1"
		shift
		[[ "$#" -gt 0 ]] || return 1
		case "$option" in
		--plan)
			[[ -z "$plan_path" ]] || return 1
			plan_path="$1"
			;;
		--receipt)
			[[ -z "$receipt_path" ]] || return 1
			receipt_path="$1"
			;;
		--confirm)
			[[ -z "$confirmation" ]] || return 1
			confirmation="$1"
			;;
		*) return 1 ;;
		esac
		shift
	done
	[[ -n "$plan_path" && -n "$receipt_path" && -n "$confirmation" ]] || {
		printf '%s\n' "Usage: worktree-helper.sh recovery apply --plan <absolute-path> --receipt <absolute-new-path> --confirm <manifest-token>" >&2
		return 1
	}
	declare -F worktree_recovery_apply >/dev/null 2>&1 || return 1
	worktree_recovery_apply "$plan_path" "$receipt_path" "$confirmation" || return 1
	return 0
}

cmd_recovery() {
	local action="${1:-status}"

	case "$action" in
	status)
		[[ "$#" -eq 0 || ("$#" -eq 1 && "$1" == "status") ]] || return 1
		if declare -F worktree_recovery_lifecycle_status >/dev/null 2>&1; then
			worktree_recovery_lifecycle_status || return 1
		else
			worktree_recovery_inventory || return 1
		fi
		;;
	plan)
		shift
		_cmd_recovery_plan "$@" || return 1
		;;
	apply)
		shift
		_cmd_recovery_apply "$@" || return 1
		;;
	legacy-report)
		shift
		python3 "$SCRIPT_DIR/worktree_recovery_legacy_report.py" "$@" || return 1
		;;
	*) return 1 ;;
	esac
	return 0
}

# Display usage information and available commands.
cmd_help() {
	_help_print_overview_and_commands
	_help_print_examples_and_notes
	return 0
}
