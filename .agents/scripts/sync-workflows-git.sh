#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Sync Workflows -- Git remote and worktree helpers
# =============================================================================
# Logging, reusable-ref validation, GitHub remote resolution and apply-worktree preparation.
#
# Sourced by sync-workflows-helper.sh; not intended for direct execution.
# Relies on constants and globals defined by the orchestrator.
#
# Part of aidevops framework: https://aidevops.sh

# Include guard
[[ -n "${_SYNC_WORKFLOWS_GIT_LIB_LOADED:-}" ]] && return 0
_SYNC_WORKFLOWS_GIT_LIB_LOADED=1

# ─── Helpers ────────────────────────────────────────────────────────────────

_die() {
	local _msg="$1"
	local _code="${2:-2}"
	printf '[%s] %sERROR%s: %s\n' "$SCRIPT_NAME" "$_C_RED" "$_C_NC" "$_msg" >&2
	exit "$_code"
}

_escape_sed_replacement() {
	local _text="$1"
	printf '%s' "$_text" | sed 's/[&|]/\\&/g'
	return 0
}

_normalise_reusable_ref() {
	local _ref="$1"
	_ref="${_ref#@}"
	printf '%s\n' "$_ref"
	return 0
}

_validate_reusable_repo() {
	local _repo="$1"
	if [[ ! "$_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
		_die "invalid workflow_reusable_repo: $_repo"
	fi
	return 0
}

_validate_reusable_ref() {
	local _ref="$1"
	if [[ -z "$_ref" || "$_ref" =~ [[:space:][:cntrl:]] ]]; then
		_die "invalid workflow_reusable_ref: $_ref"
	fi
	return 0
}

_warn() {
	local _msg="$1"
	printf '[%s] %sWARN%s: %s\n' "$SCRIPT_NAME" "$_C_YELLOW" "$_C_NC" "$_msg" >&2
	return 0
}

_info() {
	local _msg="$1"
	printf '[%s] %s\n' "$SCRIPT_NAME" "$_msg" >&2
	return 0
}

_is_linked_worktree() {
	local _path="$1"
	local _git_dir _common_dir _path_abs
	_git_dir=$(git -C "$_path" rev-parse --absolute-git-dir 2>/dev/null) || return 1
	_common_dir=$(git -C "$_path" rev-parse --git-common-dir 2>/dev/null) || return 1
	if [[ "$_common_dir" != /* ]]; then
		_path_abs=$(cd "$_path" && pwd -P) || return 1
		_common_dir="${_path_abs}/${_common_dir}"
	fi
	[[ "$_git_dir" != "$_common_dir" ]] || return 1
	return 0
}

_github_slug_from_remote_url() {
	local _url="$1"
	local _slug=""
	case "$_url" in
	git@github.com:*) _slug="${_url#git@github.com:}" ;;
	ssh://git@github.com/*) _slug="${_url#ssh://git@github.com/}" ;;
	https://github.com/*) _slug="${_url#https://github.com/}" ;;
	http://github.com/*) _slug="${_url#http://github.com/}" ;;
	git://github.com/*) _slug="${_url#git://github.com/}" ;;
	*) return 1 ;;
	esac
	_slug="${_slug%%\?*}"
	_slug="${_slug%%#*}"
	_slug="${_slug%/}"
	_slug="${_slug%.git}"
	[[ -n "$_slug" && "$_slug" == */* && "${_slug#*/}" != */* ]] || return 1
	printf '%s\n' "$_slug"
	return 0
}

# GH#35162: sandboxed headless workers never receive SSH_AUTH_SOCK (GH#33064),
# so a GitHub SSH remote fails authentication there even when the runner's gh
# credential has access. Retry one SSH authentication failure over HTTPS with
# that credential, scoped to the single command; the configured remote is
# never rewritten. Same pattern as worktree-helper-add.sh
# _worktree_fetch_origin_branch.
_github_ssh_rewrite_prefix() {
	local _url="$1"
	case "$_url" in
	git@github.com:*) printf 'git@github.com:\n' ;;
	ssh://git@github.com/*) printf 'ssh://git@github.com/\n' ;;
	*) return 1 ;;
	esac
	return 0
}

_is_ssh_auth_failure() {
	local _stderr_text="$1"
	case "$_stderr_text" in
	*"ssh_askpass"* | *"Permission denied (publickey)"* | *"Could not read from remote repository"*) return 0 ;;
	*) return 1 ;;
	esac
}

# _git_remote_network <path> <remote> <git-args...>
# Run a fetch/push against <remote>; stdout is discarded, stderr is replayed
# only when the command still fails.
_git_remote_network() {
	local _path="$1"
	local _remote="$2"
	shift 2
	local _stderr="" _rc=0 _url="" _prefix=""
	if _stderr=$(GIT_TERMINAL_PROMPT=0 git -C "$_path" "$@" 2>&1 >/dev/null); then
		return 0
	else
		_rc=$?
	fi
	_url=$(git -C "$_path" remote get-url --push "$_remote" 2>/dev/null || true)
	if _prefix=$(_github_ssh_rewrite_prefix "$_url") &&
		_is_ssh_auth_failure "$_stderr" &&
		command -v gh >/dev/null 2>&1 &&
		gh auth status --hostname github.com >/dev/null 2>&1; then
		GIT_TERMINAL_PROMPT=0 git -C "$_path" \
			-c credential.helper= \
			-c "credential.helper=!gh auth git-credential" \
			-c "url.https://github.com/.insteadOf=${_prefix}" \
			"$@" >/dev/null 2>&1
		return $?
	fi
	[[ -n "$_stderr" ]] && printf '%s\n' "$_stderr" >&2
	return "$_rc"
}

# Resolve the remote that represents the registry's GitHub repository. Prefer
# an exact fetch+push URL identity match; retain origin only for local mirrors
# where no configured remote is parseable as GitHub at all.
_resolve_github_remote() {
	local _repo_path="$1"
	local _expected_slug="$2"
	local _expected_lower
	_expected_lower=$(printf '%s' "$_expected_slug" | tr '[:upper:]' '[:lower:]') || return 1
	local _remote_names
	_remote_names=$(git -C "$_repo_path" remote 2>/dev/null) || return 1
	local _remote=""
	local _fetch_url="" _push_url=""
	local _fetch_slug="" _push_slug=""
	local _fetch_lower="" _push_lower=""
	local _candidate=""
	local _github_seen=0
	while IFS= read -r _remote; do
		[[ -n "$_remote" ]] || continue
		_fetch_url=$(git -C "$_repo_path" config --get "remote.${_remote}.url" 2>/dev/null || true)
		_push_url=$(git -C "$_repo_path" config --get "remote.${_remote}.pushurl" 2>/dev/null || true)
		[[ -n "$_push_url" ]] || _push_url="$_fetch_url"
		_fetch_slug=$(_github_slug_from_remote_url "$_fetch_url" 2>/dev/null || true)
		_push_slug=$(_github_slug_from_remote_url "$_push_url" 2>/dev/null || true)
		if [[ -n "$_fetch_slug" || -n "$_push_slug" ]]; then
			_github_seen=1
		fi
		[[ -n "$_fetch_slug" && -n "$_push_slug" ]] || continue
		_fetch_lower=$(printf '%s' "$_fetch_slug" | tr '[:upper:]' '[:lower:]') || return 1
		_push_lower=$(printf '%s' "$_push_slug" | tr '[:upper:]' '[:lower:]') || return 1
		[[ "$_fetch_lower" == "$_expected_lower" && "$_push_lower" == "$_expected_lower" ]] || continue
		if [[ "$_remote" == "origin" ]]; then
			printf '%s\n' "$_remote"
			return 0
		fi
		[[ -n "$_candidate" ]] || _candidate="$_remote"
	done <<<"$_remote_names"
	if [[ -n "$_candidate" ]]; then
		printf '%s\n' "$_candidate"
		return 0
	fi
	if [[ "$_github_seen" -eq 0 ]] && git -C "$_repo_path" remote get-url origin >/dev/null 2>&1; then
		printf 'origin\n'
		return 0
	fi
	return 1
}

_remote_default_ref() {
	local _remote="$1"
	local _default_branch="$2"
	printf '%s/%s\n' "$_remote" "$_default_branch"
	return 0
}

_worktree_for_branch() {
	local _repo_path="$1"
	local _branch="$2"
	local _line _candidate=""
	while IFS= read -r _line; do
		case "$_line" in
		worktree\ *) _candidate="${_line#worktree }" ;;
		"branch refs/heads/${_branch}")
			printf '%s\n' "$_candidate"
			return 0
			;;
		esac
	done < <(git -C "$_repo_path" worktree list --porcelain 2>/dev/null)
	return 1
}

# Refresh a canonical repository's remote-tracking branch from linked-worktree
# context so the canonical Git guard remains intact. Bootstrap an owned, locked
# scratch worktree (scratch-worktree-helper.sh, GH#35024) when the repository
# has no linked worktree yet.
_refresh_remote_from_linked_context() {
	local _repo_path="$1"
	local _remote="$2"
	local _default_branch="$3"
	local _base_dir="$4"
	local _slug="$5"
	local _fetch_path=""
	local _line _candidate
	while IFS= read -r _line; do
		case "$_line" in
		worktree\ *)
			_candidate="${_line#worktree }"
			if [[ -d "$_candidate" ]] && _is_linked_worktree "$_candidate"; then
				_fetch_path="$_candidate"
				break
			fi
			;;
		esac
	done < <(git -C "$_repo_path" worktree list --porcelain 2>/dev/null)

	local _bootstrap_path=""
	if [[ -z "$_fetch_path" ]]; then
		: "$_slug" # retained for caller compatibility; the helper names by repo
		scratch_worktree_add "$_repo_path" "$_base_dir" workflow-sync-fetch HEAD || return 1
		_bootstrap_path="$SCRATCH_WORKTREE_PATH"
		_fetch_path="$_bootstrap_path"
	fi

	local _fetch_rc=0
	local _cleanup_rc=0
	_git_remote_network "$_fetch_path" "$_remote" fetch --no-tags --quiet "$_remote" \
		"+refs/heads/${_default_branch}:refs/remotes/${_remote}/${_default_branch}" \
		2>/dev/null || _fetch_rc=$?
	if [[ -n "$_bootstrap_path" ]]; then
		scratch_worktree_remove "$_bootstrap_path" "$SCRIPT_NAME" || _cleanup_rc=$?
	fi
	[[ "$_fetch_rc" -eq 0 && "$_cleanup_rc" -eq 0 ]] || return 1
	return 0
}

# _prepare_apply_worktree <slug> <classified-path> <branch>
# Emits the safe linked worktree path used for mutation.
_prepare_apply_worktree() {
	local _slug="$1"
	local _classified_path="$2"
	local _branch="$3"
	if _is_linked_worktree "$_classified_path"; then
		if command -v is_worktree_owned_by_others >/dev/null 2>&1 && \
			is_worktree_owned_by_others "$_classified_path"; then
			return 1
		fi
		printf '%s\n' "$_classified_path"
		return 0
	fi
	git -C "$_classified_path" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 1

	local _remote
	_remote=$(_resolve_github_remote "$_classified_path" "$_slug") || return 1
	local _default_branch
	_default_branch=$(git -C "$_classified_path" symbolic-ref --short "refs/remotes/${_remote}/HEAD" 2>/dev/null || true)
	_default_branch="${_default_branch#"${_remote}"/}"
	[[ -z "$_default_branch" ]] && _default_branch="$_BRANCH_DEFAULT_NAME"

	local _existing
	_existing=$(_worktree_for_branch "$_classified_path" "$_branch") || _existing=""
	if [[ -n "$_existing" ]]; then
		_is_linked_worktree "$_existing" || return 1
		if command -v is_worktree_owned_by_others >/dev/null 2>&1 && \
			is_worktree_owned_by_others "$_existing"; then
			return 1
		fi
		printf '%s\n' "$_existing"
		return 0
	fi

	local _base_dir="${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME:+$HOME/Git/_worktrees}}"
	[[ -n "$_base_dir" ]] || return 1
	local _safe_name
	_safe_name=$(printf '%s-%s' "$_slug" "$_branch" | sed 's|[^A-Za-z0-9._-]|-|g')
	local _worktree_path="${_base_dir}/${_safe_name}"
	local _default_ref
	_default_ref=$(_remote_default_ref "$_remote" "$_default_branch")
	mkdir -p "$_base_dir" || return 1
	[[ ! -e "$_worktree_path" ]] || return 1
	_refresh_remote_from_linked_context \
		"$_classified_path" "$_remote" "$_default_branch" "$_base_dir" "$_slug" || return 1
	(
		# shellcheck source=shared-worktree-create.sh
		source "${BASH_SOURCE[0]%/*}/shared-worktree-create.sh" || exit 1
		AIDEVOPS_WORKTREE_CREATE_TASK=workflow-sync worktree_create_registered \
			"$_classified_path" "$_worktree_path" "$_default_ref" -q -B "$_branch"
	) >/dev/null || return 1
	printf '%s\n' "$_worktree_path"
	return 0
}
