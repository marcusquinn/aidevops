#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# interactive-start-helper.sh — safe interactive issue implementation entrypoint.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_interactive_start_helper_cmd() {
	local name="$1"
	local resolved=""
	if resolved=$(command -v "$name" 2>/dev/null) && [[ -n "$resolved" ]]; then
		if [[ "$resolved" == /* ]]; then
			printf '%s' "$resolved"
			return 0
		fi
		printf '%s' "$name"
		return 0
	fi
	if [[ -x "${SCRIPT_DIR}/${name}" ]]; then
		printf '%s' "${SCRIPT_DIR}/${name}"
		return 0
	fi
	printf '%s' "$name"
	return 0
}

_usage() {
	cat <<'EOF'
Usage: interactive-start-helper.sh --issue N --repo owner/repo --task "description" [--auto-dispatch] [--background] [--replace-pr N --replacement-reason "reason"]

Claims the issue for interactive implementation, runs the pre-edit loop check,
validates and enters the linked worktree selected by pre-edit, refreshes the
claim with that worktree, and starts full-loop there. Foreground is the default;
--background requires explicit user background intent.

Before approval, repeat --source-path <repo-relative-file> to prepare a powerless
source proposal in the intended linked worktree. This mode does not claim the
issue or start implementation. It requires the live OpenCode session environment
and prints one human-owned bundled approval command; it never invokes sudo.
EOF
	return 0
}

_interactive_start_output_value() {
	local output="$1"
	local key="$2"
	local value=""
	local matches=0
	local line=""
	while IFS= read -r line; do
		line="${line%$'\r'}"
		case "$line" in
		"${key}="*)
			value="${line#*=}"
			matches=$((matches + 1))
			;;
		esac
	done <<<"$output"
	if [[ "$matches" -gt 1 ]]; then
		printf 'ERROR: pre-edit returned multiple %s values\n' "$key" >&2
		return 1
	fi
	printf '%s' "$value"
	return 0
}

_interactive_start_validate_linked_worktree() {
	local candidate="$1"
	if [[ -z "$candidate" || "$candidate" != /* || ! -d "$candidate" ]]; then
		printf 'ERROR: pre-edit returned an invalid worktree path: %s\n' "${candidate:-<empty>}" >&2
		return 1
	fi

	local resolved_path=""
	resolved_path=$(cd "$candidate" 2>/dev/null && pwd -P) || return 1
	local repo_root=""
	repo_root=$(git -C "$resolved_path" rev-parse --show-toplevel 2>/dev/null) || {
		printf 'ERROR: pre-edit worktree path is not a Git worktree: %s\n' "$resolved_path" >&2
		return 1
	}
	repo_root=$(cd "$repo_root" 2>/dev/null && pwd -P) || return 1
	if [[ "$repo_root" != "$resolved_path" ]]; then
		printf 'ERROR: pre-edit worktree path is not the registered worktree root: %s\n' "$resolved_path" >&2
		return 1
	fi

	local policy_helper="${SCRIPT_DIR}/canonical-write-policy-helper.py"
	local classification=""
	if [[ ! -f "$policy_helper" ]] ||
		! classification=$(python3 "$policy_helper" classify --cwd "$resolved_path" --field classification 2>/dev/null) ||
		[[ "$classification" != "linked" ]]; then
		printf 'ERROR: pre-edit path is not a safe linked worktree: %s\n' "$resolved_path" >&2
		return 1
	fi

	local registered=0
	local worktree_line=""
	while IFS= read -r worktree_line; do
		if [[ "$worktree_line" == "worktree ${resolved_path}" ]]; then
			registered=1
			break
		fi
	done < <(git -C "$resolved_path" worktree list --porcelain 2>/dev/null)
	if [[ "$registered" -ne 1 ]]; then
		printf 'ERROR: pre-edit path is not registered in Git worktree metadata: %s\n' "$resolved_path" >&2
		return 1
	fi

	printf '%s' "$resolved_path"
	return 0
}

_interactive_start_resolve_worktree() {
	local pre_edit_output="$1"
	local decision=""
	local worktree_path=""
	decision=$(_interactive_start_output_value "$pre_edit_output" "LOOP_DECISION") || return 1
	worktree_path=$(_interactive_start_output_value "$pre_edit_output" "WORKTREE_PATH") || return 1

	if [[ "$decision" == "worktree_created" && -z "$worktree_path" ]]; then
		printf 'ERROR: pre-edit reported worktree creation without WORKTREE_PATH\n' >&2
		return 1
	fi
	if [[ -n "$decision" && "$decision" != "worktree_created" ]]; then
		printf 'ERROR: pre-edit returned non-continuable decision: %s\n' "$decision" >&2
		return 1
	fi
	if [[ -z "$worktree_path" ]]; then
		worktree_path=$(git rev-parse --show-toplevel 2>/dev/null) || {
			printf 'ERROR: unable to resolve current linked worktree after pre-edit\n' >&2
			return 1
		}
	fi

	_interactive_start_validate_linked_worktree "$worktree_path"
	return $?
}

_interactive_start_parse_args() {
	_INTERACTIVE_START_ISSUE=""
	_INTERACTIVE_START_REPO=""
	_INTERACTIVE_START_TASK=""
	_INTERACTIVE_START_AUTO_DISPATCH=0
	_INTERACTIVE_START_BACKGROUND=0
	_INTERACTIVE_START_REPLACEMENT_PR=""
	_INTERACTIVE_START_REPLACEMENT_REASON=""
	_INTERACTIVE_START_HELP_REQUESTED=0
	_INTERACTIVE_START_SOURCE_PATHS=()
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		shift
		case "$arg" in
		--issue)
			[[ $# -gt 0 ]] || {
				printf 'ERROR: --issue requires a value\n' >&2
				return 2
			}
			local issue_value="$1"
			_INTERACTIVE_START_ISSUE="$issue_value"
			shift
			;;
		--repo)
			[[ $# -gt 0 ]] || {
				printf 'ERROR: --repo requires a value\n' >&2
				return 2
			}
			local repo_value="$1"
			_INTERACTIVE_START_REPO="$repo_value"
			shift
			;;
		--task)
			[[ $# -gt 0 ]] || {
				printf 'ERROR: --task requires a value\n' >&2
				return 2
			}
			local task_value="$1"
			_INTERACTIVE_START_TASK="$task_value"
			shift
			;;
		--auto-dispatch) _INTERACTIVE_START_AUTO_DISPATCH=1 ;;
		--replace-pr)
			[[ $# -gt 0 ]] || {
				printf 'ERROR: --replace-pr requires a value\n' >&2
				return 2
			}
			_INTERACTIVE_START_REPLACEMENT_PR="$1"
			shift
			;;
		--replacement-reason)
			[[ $# -gt 0 ]] || {
				printf 'ERROR: --replacement-reason requires a value\n' >&2
				return 2
			}
			_INTERACTIVE_START_REPLACEMENT_REASON="$1"
			shift
			;;
		--source-path)
			if [[ $# -eq 0 || -z "$1" || "$1" == /* || "$1" == ".." || "$1" == ../* || "$1" == */../* || "$1" == */.. ]]; then
				printf 'ERROR: --source-path requires a repository-relative candidate\n' >&2
				return 2
			fi
			_INTERACTIVE_START_SOURCE_PATHS+=("$1")
			shift
			;;
		--background | --bg) _INTERACTIVE_START_BACKGROUND=1 ;;
		--help | -h)
			_INTERACTIVE_START_HELP_REQUESTED=1
			_usage
			return 0
			;;
		*)
			printf 'ERROR: unknown option: %s\n' "$arg" >&2
			return 2
			;;
		esac
	done
	if [[ -z "$_INTERACTIVE_START_ISSUE" || -z "$_INTERACTIVE_START_REPO" || -z "$_INTERACTIVE_START_TASK" ]]; then
		_usage >&2
		return 2
	fi
	if [[ -n "$_INTERACTIVE_START_REPLACEMENT_PR" || -n "$_INTERACTIVE_START_REPLACEMENT_REASON" ]]; then
		if [[ ! "$_INTERACTIVE_START_REPLACEMENT_PR" =~ ^[1-9][0-9]*$ || ${#_INTERACTIVE_START_REPLACEMENT_REASON} -lt 20 ]]; then
			printf 'ERROR: explicit replacement requires --replace-pr N and a rationale of at least 20 characters\n' >&2
			return 2
		fi
	fi
	return 0
}

_interactive_start_prepare_sources() {
	local work_dir="$1"
	local session_id="${AIDEVOPS_OPENCODE_SESSION_ID:-${OPENCODE_SESSION_ID:-}}"
	if [[ -z "$session_id" || -z "${AIDEVOPS_SOURCE_CONTEXT_SOCKET:-}" || "$_INTERACTIVE_START_BACKGROUND" -ne 0 ]]; then
		printf 'ERROR: source preflight requires a live interactive OpenCode context; no approval was issued\n' >&2
		return 1
	fi
	local pre_edit_cmd=""
	pre_edit_cmd=$(_interactive_start_helper_cmd "pre-edit-check.sh")
	local pre_edit_output=""
	pre_edit_output=$(cd "$work_dir" && "$pre_edit_cmd" --loop-mode --issue "$_INTERACTIVE_START_ISSUE" --task "$_INTERACTIVE_START_TASK" 2>&1) || {
		printf '%s\n' "$pre_edit_output" >&2
		return 1
	}
	local worktree_path=""
	worktree_path=$(cd "$work_dir" && _interactive_start_resolve_worktree "$pre_edit_output") || return 1
	_interactive_start_reclaim_dead_owner "$worktree_path" "$session_id" || return 1
	local proposal_args=(propose --session "$session_id" --repo "$_INTERACTIVE_START_REPO" --issue "$_INTERACTIVE_START_ISSUE"
		--reason 'secret-bearing basename' --context-socket "$AIDEVOPS_SOURCE_CONTEXT_SOCKET")
	local candidate=""
	for candidate in "${_INTERACTIVE_START_SOURCE_PATHS[@]}"; do
		proposal_args+=(--path "$worktree_path/$candidate")
	done
	local proposal_id=""
	proposal_id=$("${SCRIPT_DIR}/source-access-helper.sh" "${proposal_args[@]}") || return 1
	if [[ ! "$proposal_id" =~ ^[a-f0-9]{64}$ ]]; then
		printf 'ERROR: source preflight did not return a valid powerless proposal\n' >&2
		return 1
	fi
	printf 'SOURCE_PROPOSAL_READY=%s\nWORKTREE_PATH=%s\n' "$proposal_id" "$worktree_path"
	printf 'Human terminal: aidevops approve issue %q %q --source-proposal %q\n' \
		"$_INTERACTIVE_START_ISSUE" "$_INTERACTIVE_START_REPO" "$proposal_id"
	return 0
}

# Reuse after an OpenCode restart: repair only this session's dead owner.
# Never roll a live lease or adopt a different session's worktree.
_interactive_start_reclaim_dead_owner() {
	local worktree_path="$1"
	local session_id="$2"
	# shellcheck source=shared-worktree-registry.sh
	source "${SCRIPT_DIR}/shared-worktree-registry.sh"
	local owner="" old_pid="" old_session="" old_batch="" old_task="" old_created="" old_start=""
	owner=$(check_worktree_owner_snapshot "$worktree_path") || {
		printf 'ERROR: source worktree has no registered owner\n' >&2
		return 1
	}
	IFS='|' read -r old_pid old_session old_batch old_task old_created old_start <<<"$owner"
	# aidevops:trust-boundary: a supplied session string alone cannot claim a lease.
	if [[ -z "${OPENCODE_SESSION_ID:-}" || "$session_id" != "$OPENCODE_SESSION_ID" ||
		"$old_session" != "$session_id" || ! "$old_pid" =~ ^[0-9]+$ ]]; then
		printf 'ERROR: source worktree belongs to another session\n' >&2
		return 1
	fi
	local live_pid=""
	live_pid=$(_resolve_worktree_owner_pid "") || return 1
	[[ "$live_pid" =~ ^[0-9]+$ ]] || return 1
	if [[ "$old_pid" == "$live_pid" ]]; then
		return 0
	fi
	if kill -0 "$old_pid" 2>/dev/null; then
		printf 'ERROR: source worktree has a live owner; refusing takeover\n' >&2
		return 1
	fi
	local branch=""
	branch=$(git -C "$worktree_path" symbolic-ref --quiet --short HEAD) || return 1
	# Atomic compare-and-swap prevents a concurrent owner change after inspection.
	if [[ -n "$old_task" && -n "$old_start" ]] &&
		transfer_worktree_ownership_if_expected "$worktree_path" "$branch" \
			--owner-pid "$live_pid" --session "$session_id" --task "$old_task" --batch "$old_batch" \
			--expected-owner-pid "$old_pid" --expected-session "$old_session" \
			--expected-task "$old_task" --expected-batch "$old_batch" \
			--expected-created-at "$old_created" --expected-process-start "$old_start"; then
		return 0
	fi
	printf 'ERROR: source worktree owner changed or has no transferable task lease\n' >&2
	return 1
}

# Resolve a registered repo slug to its local checkout path (empty if unknown).
_interactive_start_target_repo_path() {
	local repo_slug="$1"
	local repos_json="${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}"
	local target_repo=""
	[[ -f "$repos_json" ]] || return 0
	target_repo=$(jq -r --arg slug "$repo_slug" '.initialized_repos[]? | select(.slug == $slug) | .path // ""' "$repos_json" 2>/dev/null | sed -n '1p') || target_repo=""
	target_repo="${target_repo/#\~/$HOME}"
	printf '%s' "$target_repo"
	return 0
}

# True when the git checkout at $1 has an origin remote for the given slug.
_interactive_start_dir_matches_repo() {
	local dir="$1"
	local repo_slug="$2"
	local origin=""
	origin=$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git -C "$dir" remote get-url origin 2>/dev/null) || return 1
	origin=${origin%.git}
	case "$origin" in
	"https://github.com/${repo_slug}" | "git@github.com:${repo_slug}" | "ssh://git@github.com/${repo_slug}" | "ssh://git@github.com:22/${repo_slug}") return 0 ;;
	esac
	return 1
}

# Issue number encoded in the checkout's branch (bugfix/gh123-slug or
# feature/gh-123-slug), or empty for detached HEAD and branches naming no issue.
_interactive_start_branch_issue() {
	local dir="$1"
	local branch=""
	local pattern='(^|[/_-])gh-?([0-9]+)([^0-9]|$)'
	branch=$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git -C "$dir" symbolic-ref --quiet --short HEAD 2>/dev/null) || return 0
	if [[ "$branch" =~ $pattern ]]; then
		printf '%s' "${BASH_REMATCH[2]}"
	fi
	return 0
}

# Physical path of the main (canonical) worktree of the repository at $1.
_interactive_start_main_worktree() {
	local dir="$1"
	local line=""
	local main_path=""
	while IFS= read -r line; do
		[[ "$line" == "worktree "* ]] && main_path="${line#worktree }"
		break
	done < <(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git -C "$dir" worktree list --porcelain 2>/dev/null)
	[[ -n "$main_path" && -d "$main_path" ]] || return 1
	(cd "$main_path" 2>/dev/null && pwd -P)
	return $?
}

# Print the directory where pre-edit must run for --repo: the current checkout
# when it belongs to that repo, else the registered local path. A linked
# worktree whose branch belongs to a different issue is never reused for this
# issue (GH#40979): pre-edit runs from the main worktree so it creates or
# selects the worktree for this issue.
_interactive_start_resolve_work_dir() {
	local repo_slug="$1"
	local issue="$2"
	local top="" target="" branch_issue="" main_worktree="" top_resolved=""
	top=$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git rev-parse --show-toplevel 2>/dev/null) || top=""
	if [[ -n "$top" ]] && _interactive_start_dir_matches_repo "$top" "$repo_slug"; then
		branch_issue=$(_interactive_start_branch_issue "$top")
		if [[ -n "$branch_issue" && "$branch_issue" != "$issue" ]]; then
			main_worktree=$(_interactive_start_main_worktree "$top") || main_worktree=""
			top_resolved=$(cd "$top" 2>/dev/null && pwd -P) || top_resolved="$top"
			if [[ -n "$main_worktree" && "$main_worktree" != "$top_resolved" ]] &&
				_interactive_start_dir_matches_repo "$main_worktree" "$repo_slug"; then
				printf 'INFO: current linked worktree belongs to #%s; starting #%s from %s\n' \
					"$branch_issue" "$issue" "$main_worktree" >&2
				printf '%s' "$main_worktree"
				return 0
			fi
		fi
		printf '%s' "$PWD"
		return 0
	fi
	target=$(_interactive_start_target_repo_path "$repo_slug")
	if [[ -n "$target" && -d "$target" ]] && _interactive_start_dir_matches_repo "$target" "$repo_slug"; then
		printf '%s' "$target"
		return 0
	fi
	printf "ERROR: cannot resolve a local checkout for %s; run from its checkout or register it with 'aidevops repos'\n" "$repo_slug" >&2
	return 1
}

# Refuse before claiming or creating a worktree when this session's project
# directory is outside the trusted Git workspace: the later direct writes into
# a cross-repository linked worktree would be denied by the write policy.
_interactive_start_probe_session_location() {
	local repo_slug="$1"
	local repos_json="${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}"
	local policy_helper="${SCRIPT_DIR}/canonical-write-policy-helper.py"
	local target_repo=""
	[[ -f "$repos_json" && -f "$policy_helper" ]] || return 0
	target_repo=$(_interactive_start_target_repo_path "$repo_slug")
	[[ -n "$target_repo" && -d "$target_repo" ]] || return 0
	local decision=""
	decision=$(python3 "$policy_helper" check-session --cwd "$PWD" --target "$target_repo" --field decision 2>/dev/null) || return 0
	if [[ "$decision" == "deny" ]]; then
		printf 'ERROR: this session runs outside the trusted Git workspace; direct writes to a linked worktree of %s would be denied.\n' "$repo_slug" >&2
		printf 'ACTION_REQUIRED=run_session_inside_git_workspace\n' >&2
		printf 'HINT: no claim or worktree was created. Restart the session from inside the Git workspace (the repo or its worktree), then re-run.\n' >&2
		return 1
	fi
	return 0
}

main() {
	_interactive_start_parse_args "$@" || return $?
	if [[ "$_INTERACTIVE_START_HELP_REQUESTED" -eq 1 ]]; then
		return 0
	fi
	_interactive_start_probe_session_location "$_INTERACTIVE_START_REPO" || return 1
	local work_dir=""
	work_dir=$(_interactive_start_resolve_work_dir "$_INTERACTIVE_START_REPO" "$_INTERACTIVE_START_ISSUE") || return 1
	if [[ -n "${_INTERACTIVE_START_SOURCE_PATHS[*]:-}" ]]; then
		_interactive_start_prepare_sources "$work_dir"
		return $?
	fi
	local issue="$_INTERACTIVE_START_ISSUE"
	local repo="$_INTERACTIVE_START_REPO"
	local task="$_INTERACTIVE_START_TASK"
	local auto_dispatch="$_INTERACTIVE_START_AUTO_DISPATCH"
	local background="$_INTERACTIVE_START_BACKGROUND"
	local replacement_pr="$_INTERACTIVE_START_REPLACEMENT_PR"
	local replacement_reason="$_INTERACTIVE_START_REPLACEMENT_REASON"
	# Reaching this entrypoint means the issue is being implemented locally.
	# Export the marker so asynchronous local children inherit that authority.
	export AIDEVOPS_INTERACTIVE_ISSUE_IMPLEMENTATION=1
	# Retain --auto-dispatch for CLI compatibility; takeover is now unconditional.
	: "$auto_dispatch"
	local initial_claim_args=(claim "$issue" "$repo" --implementing --defer-comment)
	if [[ -n "$replacement_pr" || -n "$replacement_reason" ]]; then
		initial_claim_args+=(--replace-pr "$replacement_pr" --replacement-reason "$replacement_reason")
	fi
	local session_helper_cmd="" pre_edit_cmd="" full_loop_cmd=""
	session_helper_cmd=$(_interactive_start_helper_cmd "interactive-session-helper.sh")
	pre_edit_cmd=$(_interactive_start_helper_cmd "pre-edit-check.sh")
	full_loop_cmd=$(_interactive_start_helper_cmd "full-loop-helper.sh")
	local claim_rc=0
	"$session_helper_cmd" "${initial_claim_args[@]}" || claim_rc=$?
	if [[ "$claim_rc" -eq 75 ]]; then
		printf 'WARNING: claim NOT applied for #%s in %s; a worker may pick it up. Continuing offline; retrying after worktree setup.\n' "$issue" "$repo" >&2
	elif [[ "$claim_rc" -ne 0 ]]; then
		printf 'ERROR: initial interactive claim failed for #%s in %s\n' "$issue" "$repo" >&2
		return 1
	fi

	local pre_edit_output=""
	local pre_edit_rc=0
	pre_edit_output=$(cd "$work_dir" && "$pre_edit_cmd" --loop-mode --issue "$issue" --task "$task" 2>&1) || pre_edit_rc=$?
	[[ -z "$pre_edit_output" ]] || printf '%s\n' "$pre_edit_output"
	if [[ "$pre_edit_rc" -ne 0 ]]; then
		return "$pre_edit_rc"
	fi

	local worktree_path=""
	worktree_path=$(cd "$work_dir" && _interactive_start_resolve_worktree "$pre_edit_output") || return 1
	local refresh_claim_args=(claim "$issue" "$repo" --implementing --worktree "$worktree_path")
	if [[ -n "$replacement_pr" || -n "$replacement_reason" ]]; then
		refresh_claim_args+=(--replace-pr "$replacement_pr" --replacement-reason "$replacement_reason")
	fi
	claim_rc=0
	"$session_helper_cmd" "${refresh_claim_args[@]}" || claim_rc=$?
	if [[ "$claim_rc" -eq 75 ]]; then
		printf 'WARNING: claim NOT applied for #%s in %s; a worker may pick it up. Continuing offline. Re-run: interactive-session-helper.sh claim %s %s --implementing --worktree "%s"\n' "$issue" "$repo" "$issue" "$repo" "$worktree_path" >&2
	elif [[ "$claim_rc" -ne 0 ]]; then
		printf 'ERROR: interactive claim refresh failed; recoverable worktree: %s\n' "$worktree_path" >&2
		return 1
	fi

	local start_args=(start "GH#${issue} ${task}")
	if [[ $background -eq 1 ]]; then
		start_args+=(--background)
	fi
	local full_loop_rc=0
	(
		cd "$worktree_path" || exit 1
		"$full_loop_cmd" "${start_args[@]}"
	) || full_loop_rc=$?
	if [[ "$full_loop_rc" -ne 0 ]]; then
		printf 'ERROR: full-loop start failed; recoverable worktree: %s\n' "$worktree_path" >&2
	fi
	return "$full_loop_rc"
}

main "$@"
