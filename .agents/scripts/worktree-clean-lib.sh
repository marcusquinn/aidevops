#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_WORKTREE_CLEAN_LIB_LOADED:-}" ]] && return 0
_WORKTREE_CLEAN_LIB_LOADED=1
# t2559: preflight guard for cmd_clean. Combines L1 (empty-derivation),
# L2 (sane main-worktree-path), and L3 (git-in-PATH) into a single entry point.
# On success, prints the validated main_worktree_path to stdout and returns 0.
# On any failure, prints the reason to stderr and returns 1 so cmd_clean can
# refuse to touch any filesystem state.
#
# Extracted to keep cmd_clean body under the 100-line complexity threshold
# while preserving all four defensive layers from the 2026-04-20 incident.
_clean_preflight_main_worktree() {
	# L3: refuse to run cleanup at all if git is missing from PATH.
	# Without git, the worktree-list derivation below returns empty, and the
	# downstream `[[ "$worktree_path" != "$main_wt_path" ]]` guard reduces to
	# "!= empty" — always true for real paths — and canonical gets swept.
	if command -v assert_git_available >/dev/null 2>&1; then
		if ! assert_git_available; then
			echo -e "${RED}Refusing worktree cleanup — git not in PATH${NC}" >&2
			return 1
		fi
	fi

	# L1: derive main worktree path from porcelain; fail loud on empty output.
	# The first entry in `git worktree list --porcelain` is always the main
	# worktree. Avoid piping through head — with set -o pipefail and many
	# worktrees, head closes the pipe early → git SIGPIPE (exit 141) →
	# pipefail → set -e abort.
	if ! git rev-parse --git-dir >/dev/null 2>&1; then
		echo -e "${YELLOW}Warning: skipping worktree cleanup — current directory is not a git repository${NC}" >&2
		return 1
	fi

	local _porcelain main_worktree_path
	if ! _porcelain=$(git worktree list --porcelain 2>/dev/null) || [[ -z "$_porcelain" ]]; then
		echo -e "${RED}FATAL: 'git worktree list --porcelain' returned empty — refusing cleanup${NC}" >&2
		return 1
	fi
	main_worktree_path="${_porcelain%%$'\n'*}"           # first line
	main_worktree_path="${main_worktree_path#worktree }" # strip prefix

	# L2: validate the extracted path is sane (non-empty, absolute) before
	# handing it to cleanup loops as the "never trash this" anchor.
	if command -v assert_main_worktree_sane >/dev/null 2>&1; then
		if ! assert_main_worktree_sane "$main_worktree_path"; then
			echo -e "${RED}Refusing worktree cleanup — main_worktree_path derivation is not sane${NC}" >&2
			return 1
		fi
	elif [[ -z "$main_worktree_path" || "${main_worktree_path:0:1}" != "/" ]]; then
		# Fallback when canonical-guard-helper is missing: still refuse to run.
		echo -e "${RED}FATAL: derived main_worktree_path is empty or non-absolute: '$main_worktree_path'${NC}" >&2
		return 1
	fi

	printf '%s\n' "$main_worktree_path"
	return 0
}

# The inventory previews scope, not a second decision about eligibility.
# Even --force-merged cannot override ownership, preservation or registry holds.
cmd_clean() {
	local auto=false capacity=false force=false reply="" main_worktree_path=""
	local state_dir="" python="" budget=120 option=""
	local scripts="${BASH_SOURCE[0]%/*}"
	local registry="${scripts}/../worker-lifecycle/worker-registry.py"
	for option in "$@"; do
		case "$option" in
		--auto) auto=true ;;
		--capacity) capacity=true ;;
		--force-merged) force=true ;;
		*) printf 'Unknown clean option: %s\n' "$option" >&2; return 1 ;;
		esac
	done
	if [[ "$capacity" == true ]]; then
		[[ "$auto" == true && "$force" == false ]] || return 1
		budget="${AIDEVOPS_CAPACITY_REPO_BUDGET_S:-120}"
		[[ "$budget" =~ ^[1-9][0-9]{0,4}$ ]] || return 1
		((budget <= 900)) || budget=900
	fi
	main_worktree_path=$(_clean_preflight_main_worktree) || return 1
	if [[ "${AIDEVOPS_LIFECYCLE_DISABLED:-0}" == 1 || ! -r "$registry" ]] ||
		! python=$(type -P python3); then
		printf 'Cleanup unavailable: enable lifecycle and verify python3 and %s\n' "$registry" >&2
		return 1
	fi
	# shellcheck source=./worker-lifecycle-state.sh
	source "${scripts}/worker-lifecycle-state.sh" || return 1
	if ! state_dir=$(worker_lifecycle_state_dir) || [[ ! -d "$state_dir" ]]; then
		printf 'Cleanup unavailable: check AIDEVOPS_LIFECYCLE_STATE_DIR and registry initialization.\n' >&2
		return 1
	fi
	if [[ "$auto" != true ]]; then
		printf 'Inventory for %s (only eligible linked worktrees may retire):\n' "$main_worktree_path" >&2
		git worktree list >&2 || return 1
		printf 'Run registry cleanup for this repository? [y/N] ' >&2
		IFS= read -r reply || return 1
		[[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]] || return 0
	fi
	local repos_cfg="${AIDEVOPS_REPOS_JSON:-${HOME}/.config/aidevops/repos.json}"
	local cleanup_out=""
	if ! cleanup_out=$("$python" -E -s -B "$registry" --state-dir "$state_dir" cleanup \
		--repository "$main_worktree_path" --budget-seconds "$budget" \
		--repos-config "$repos_cfg" \
		--output-root "${AIDEVOPS_WORKTREE_ARCHIVE_ROOT:-${HOME}/.aidevops/recovery/archives}" 2>&1); then
		[[ -n "$cleanup_out" ]] && printf '%s\n' "$cleanup_out" >&2
		if [[ "$cleanup_out" == *"repository-not-in-cleanup-scope"* ]]; then
			printf 'Repository %s is outside %s cleanup scope; register with: aidevops repos add %s --sync-only (writes pulse: false, maintenance: false), then retry cleanup.\n' \
				"$main_worktree_path" "$repos_cfg" "$main_worktree_path" >&2
		else
			printf 'Registry cleanup failed; check lifecycle state and repository maintenance configuration.\n' >&2
		fi
		return 1
	fi
	[[ -n "$cleanup_out" ]] && printf '%s\n' "$cleanup_out" >&2
	return 0
}
