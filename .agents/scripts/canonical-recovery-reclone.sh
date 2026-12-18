#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Audited canonical checkout reclone for registered repos whose `.git` metadata
# was deleted or lost (GH#43285). Sourced by canonical-recovery-helper.sh
# (needs REAL_GIT, SCRIPT_DIR, registered_repo_slug, crl_acquire, crl_release).

[[ -n "${_CANONICAL_RECOVERY_RECLONE_LOADED:-}" ]] && return 0
_CANONICAL_RECOVERY_RECLONE_LOADED=1

_RECLONE_IGNORED_COUNT=0
_RECLONE_LEFTOVER_COUNT=0
_RECLONE_RESTORED_COUNT=0
_RECLONE_COLLIDING_COUNT=0
_RECLONE_LOCK_DIR=""
_RECLONE_STAGE_DIR=""

_reclone_cleanup_trap() {
	[[ -n "${_RECLONE_STAGE_DIR:-}" && -d "${_RECLONE_STAGE_DIR:-}" ]] && rm -rf "$_RECLONE_STAGE_DIR"
	[[ -n "${_RECLONE_LOCK_DIR:-}" ]] && crl_release "$_RECLONE_LOCK_DIR"
	_RECLONE_STAGE_DIR=""
	_RECLONE_LOCK_DIR=""
	return 0
}

_reclone_repo_is_local_only() {
	local repo="$1"
	local config_path="${AIDEVOPS_REPOS_CONFIG:-${HOME}/.config/aidevops/repos.json}"
	local rows="" entry_path="" local_only="" entry_real=""
	[[ -f "$config_path" ]] || return 1
	rows=$(jq -r '.initialized_repos[]? | [(.path // .repo_path // ""), ((.local_only // false) | tostring)] | @tsv' \
		"$config_path" 2>/dev/null) || return 1
	while IFS=$'\t' read -r entry_path local_only; do
		[[ -n "$entry_path" ]] || continue
		case "$entry_path" in
		~/*) entry_path="${HOME}/${entry_path#~/}" ;;
		esac
		entry_real=$(cd "$entry_path" 2>/dev/null && pwd -P) || continue
		if [[ "$entry_real" == "$repo" && "$local_only" == "true" ]]; then
			return 0
		fi
	done <<<"$rows"
	return 1
}

_reclone_resolve_remote_url() {
	local slug="$1"
	local proto=""
	if command -v gh >/dev/null 2>&1; then
		proto=$(gh config get git_protocol 2>/dev/null || true)
	fi
	if [[ "$proto" == "ssh" ]]; then
		printf 'git@github.com:%s.git\n' "$slug"
	else
		printf 'https://github.com/%s.git\n' "$slug"
	fi
	return 0
}

_reclone_discover_remote_head() {
	local remote_url="$1"
	local raw="" line="" branch="" sha=""
	raw=$(GIT_TERMINAL_PROMPT=0 "$REAL_GIT" ls-remote --symref "$remote_url" HEAD 2>/dev/null) || return 1
	while IFS= read -r line; do
		case "$line" in
		"ref: refs/heads/"*"	HEAD")
			branch="${line#ref: refs/heads/}"
			branch="${branch%%	HEAD}"
			;;
		*"	HEAD")
			sha="${line%%	HEAD}"
			;;
		esac
	done <<<"$raw"
	[[ -n "$branch" && "$sha" =~ ^[0-9a-fA-F]{40,64}$ ]] || return 1
	printf '%s\t%s\n' "$branch" "$sha"
	return 0
}

_reclone_stage_clone() {
	local remote_url="$1"
	local default_branch="$2"
	local target_sha="$3"
	local stage_clone="$4"
	local cloned_sha=""
	GIT_TERMINAL_PROMPT=0 "$REAL_GIT" clone --quiet --no-checkout "$remote_url" "$stage_clone" 2>/dev/null || return 1
	cloned_sha=$("$REAL_GIT" -C "$stage_clone" rev-parse --verify "refs/remotes/origin/${default_branch}^{commit}" 2>/dev/null || true)
	[[ "$cloned_sha" == "$target_sha" ]] || return 1
	if "$REAL_GIT" -C "$stage_clone" cat-file -e "${target_sha}:.gitignore" 2>/dev/null; then
		"$REAL_GIT" -C "$stage_clone" show "${target_sha}:.gitignore" >"${stage_clone}/.gitignore" || return 1
	fi
	return 0
}

_reclone_entry_is_ignored() {
	local stage_clone="$1"
	local entry_path="$2"
	local entry_name="$3"
	if [[ -d "$entry_path" && ! -L "$entry_path" ]]; then
		"$REAL_GIT" -C "$stage_clone" check-ignore --no-index -q -- "${entry_name}/" 2>/dev/null && return 0
	fi
	"$REAL_GIT" -C "$stage_clone" check-ignore --no-index -q -- "$entry_name" 2>/dev/null
	return $?
}

_reclone_move_existing_entries() {
	local repo_path="$1"
	local stage_clone="$2"
	local ignored_dir="$3"
	local leftovers_dir="$4"
	local entry="" name=""
	_RECLONE_IGNORED_COUNT=0
	_RECLONE_LEFTOVER_COUNT=0
	mkdir -p "$ignored_dir" "$leftovers_dir" || return 1
	while IFS= read -r -d '' entry; do
		name=$(basename "$entry")
		[[ "$name" == "." || "$name" == ".." ]] && continue
		if _reclone_entry_is_ignored "$stage_clone" "$entry" "$name"; then
			mv "$entry" "${ignored_dir}/${name}" || return 1
			_RECLONE_IGNORED_COUNT=$((_RECLONE_IGNORED_COUNT + 1))
		else
			mv "$entry" "${leftovers_dir}/${name}" || return 1
			_RECLONE_LEFTOVER_COUNT=$((_RECLONE_LEFTOVER_COUNT + 1))
		fi
	done < <(find "$repo_path" -mindepth 1 -maxdepth 1 -print0)
	return 0
}

_reclone_restore_ignored_entries() {
	local repo_path="$1"
	local ignored_dir="$2"
	local colliding_dir="$3"
	local entry="" name="" target=""
	_RECLONE_RESTORED_COUNT=0
	_RECLONE_COLLIDING_COUNT=0
	[[ -d "$ignored_dir" ]] || return 0
	while IFS= read -r -d '' entry; do
		name=$(basename "$entry")
		[[ "$name" == "." || "$name" == ".." ]] && continue
		target="${repo_path}/${name}"
		if [[ ! -e "$target" && ! -L "$target" ]]; then
			mv "$entry" "$target" || return 1
			_RECLONE_RESTORED_COUNT=$((_RECLONE_RESTORED_COUNT + 1))
		else
			mkdir -p "$colliding_dir" || return 1
			mv "$entry" "${colliding_dir}/${name}" || return 1
			printf 'IGNORED_LEFT_IN_BACKUP=%s\n' "$name"
			_RECLONE_COLLIDING_COUNT=$((_RECLONE_COLLIDING_COUNT + 1))
		fi
	done < <(find "$ignored_dir" -mindepth 1 -maxdepth 1 -print0)
	return 0
}

_reclone_report_orphaned_worktrees() {
	local repo_path="$1"
	local wt_base="${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME}/Git/_worktrees}"
	local repo_parent="" repo_base="" candidate="" git_file="" line="" expected_prefix=""
	repo_parent=$(dirname "$repo_path")
	repo_base=$(basename "$repo_path")
	expected_prefix="gitdir: ${repo_path}/.git/worktrees/"
	local -a search_roots=()
	[[ -d "$wt_base" ]] && search_roots+=("$wt_base")
	[[ -d "$repo_parent" ]] && search_roots+=("$repo_parent")
	[[ "${#search_roots[@]}" -gt 0 ]] || return 0
	local root=""
	for root in "${search_roots[@]}"; do
		while IFS= read -r -d '' candidate; do
			[[ "$candidate" == "$repo_path" ]] && continue
			if [[ "$root" == "$repo_parent" && "$root" != "$wt_base" ]]; then
				case "$(basename "$candidate")" in
				"${repo_base}-"*) ;;
				*) continue ;;
				esac
			fi
			git_file="${candidate}/.git"
			[[ -f "$git_file" && ! -L "$git_file" ]] || continue
			IFS= read -r line <"$git_file" || continue
			if [[ "$line" == "${expected_prefix}"* ]]; then
				printf 'ORPHANED_LINKED_WORKTREE=%s\n' "$candidate"
			fi
		done < <(find "$root" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null)
	done
	return 0
}

_reclone_lock_dir_for_repo() {
	local repo_path="$1"
	local lock_root="${HOME}/.aidevops/.agent-workspace/recovery/canonical/locks"
	local key=""
	mkdir -p "$lock_root" || return 1
	chmod 700 "$lock_root" 2>/dev/null || true
	key=$(printf '%s' "$repo_path" | cksum | awk '{print $1 "-" $2}')
	printf '%s/reclone-%s.lock\n' "$lock_root" "$key"
	return 0
}

_reclone_validate_target() {
	local repo_path="$1"
	local requested_slug="$2"
	local audit_file="$3"
	local audit_tool="$4"
	local out_slug_var="$5"
	if [[ -L "$repo_path" || ! -d "$repo_path" ]]; then
		printf 'BLOCKED: reclone target must be an existing non-symlink directory\n' >&2
		return 1
	fi
	if [[ -e "${repo_path}/.git" || -L "${repo_path}/.git" ]]; then
		printf 'BLOCKED: canonical .git already exists; use sync-mirror or restore-default instead\n' >&2
		return 1
	fi
	#aidevops:trust-boundary
	# Target must be registered in repos.json and match the caller's --slug.
	local _validated_slug="" reg_lower="" req_lower=""
	_validated_slug=$(registered_repo_slug "$repo_path") || {
		printf 'BLOCKED: registered canonical repository identity is invalid or ambiguous\n' >&2
		return 1
	}
	if [[ -z "$_validated_slug" ]]; then
		printf 'BLOCKED: repository is not registered in repos.json\n' >&2
		return 1
	fi
	reg_lower=$(printf '%s' "$_validated_slug" | tr '[:upper:]' '[:lower:]')
	req_lower=$(printf '%s' "$requested_slug" | tr '[:upper:]' '[:lower:]')
	if [[ "$reg_lower" != "$req_lower" ]]; then
		printf 'BLOCKED: --slug (%s) does not match registered slug (%s)\n' "$requested_slug" "$_validated_slug" >&2
		return 1
	fi
	if _reclone_repo_is_local_only "$repo_path"; then
		printf 'BLOCKED: local-only repository has no remote to reclone from\n' >&2
		return 1
	fi
	[[ -x "$audit_tool" ]] || {
		printf 'BLOCKED: tamper-evident audit helper is unavailable\n' >&2
		return 1
	}
	AUDIT_LOG_FILE="$audit_file" "$audit_tool" verify --quiet || {
		printf 'BLOCKED: audit chain verification failed\n' >&2
		return 1
	}
	printf -v "$out_slug_var" '%s' "$_validated_slug"
	return 0
}

_reclone_activate_and_verify() {
	local repo_path="$1"
	local stage_clone="$2"
	local ignored_dir="$3"
	local backup_dir="$4"
	local default_branch="$5"
	local target_sha="$6"
	local leftovers_dir="${backup_dir}/leftovers"
	local colliding_dir="${backup_dir}/colliding-ignored"
	_reclone_move_existing_entries "$repo_path" "$stage_clone" "$ignored_dir" "$leftovers_dir" || {
		printf 'BLOCKED: failed to preserve existing entries; see backup %s\n' "$backup_dir" >&2
		return 1
	}
	rm -f "${stage_clone}/.gitignore" 2>/dev/null || true
	mv "${stage_clone}/.git" "${repo_path}/.git" || {
		printf 'BLOCKED: failed to install cloned .git metadata; preserved leftovers at %s\n' "$backup_dir" >&2
		return 1
	}
	"$REAL_GIT" -C "$repo_path" checkout -q -f -B "$default_branch" "$target_sha" || {
		printf 'BLOCKED: failed to materialize %s at %s; preserved leftovers at %s\n' \
			"$default_branch" "$target_sha" "$backup_dir" >&2
		return 1
	}
	"$REAL_GIT" -C "$repo_path" branch --set-upstream-to="origin/${default_branch}" "$default_branch" >/dev/null 2>&1 || true
	"$REAL_GIT" -C "$repo_path" worktree prune >/dev/null 2>&1 || true
	_reclone_restore_ignored_entries "$repo_path" "$ignored_dir" "$colliding_dir" || {
		printf 'BLOCKED: failed while restoring ignored entries; see %s\n' "$backup_dir" >&2
		return 1
	}
	local final_branch="" final_sha="" final_status=""
	final_branch=$("$REAL_GIT" -C "$repo_path" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
	final_sha=$("$REAL_GIT" -C "$repo_path" rev-parse --verify HEAD 2>/dev/null || true)
	final_status=$("$REAL_GIT" -C "$repo_path" status --porcelain=v1 2>/dev/null || printf 'error')
	if [[ "$final_branch" != "$default_branch" || "$final_sha" != "$target_sha" || -n "$final_status" ]]; then
		printf 'BLOCKED: post-reclone verification failed (branch=%s sha=%s)\n' "$final_branch" "$final_sha" >&2
		return 1
	fi
	return 0
}

# Validate target, clone into a same-filesystem staging dir, preserve leftovers
# and ignored entries, activate `.git`, materialize the pinned default branch,
# verify cleanliness, prune worktrees, and report orphaned linked worktrees.
reclone_canonical_checkout() {
	local repo_path="$1"
	local requested_slug="$2"
	local audit_ref="$3"
	local issue_num="${4:-none}"
	local audit_file="${HOME}/.aidevops/logs/canonical-recovery-audit.jsonl"
	local audit_tool="${SCRIPT_DIR}/audit-log-helper.sh"
	local registered_slug=""
	_reclone_validate_target "$repo_path" "$requested_slug" "$audit_file" "$audit_tool" registered_slug || return 1

	local lock_dir=""
	lock_dir=$(_reclone_lock_dir_for_repo "$repo_path") || return 1
	crl_acquire "$lock_dir" "reclone" || {
		printf 'BLOCKED: canonical recovery lock is already held\n' >&2
		return 1
	}
	_RECLONE_LOCK_DIR="$lock_dir"
	_RECLONE_STAGE_DIR=""
	trap '_reclone_cleanup_trap' EXIT
	trap 'exit 143' TERM

	local remote_url="" head_info="" default_branch="" target_sha=""
	remote_url=$(_reclone_resolve_remote_url "$registered_slug")
	head_info=$(_reclone_discover_remote_head "$remote_url") || {
		printf 'BLOCKED: remote %s is unreachable or has no default branch\n' "$remote_url" >&2
		return 1
	}
	IFS=$'\t' read -r default_branch target_sha <<<"$head_info"

	local repo_parent="" repo_base="" ts="" backup_dir="" stage_dir=""
	repo_parent=$(dirname "$repo_path")
	repo_base=$(printf '%s' "$(basename "$repo_path")" | tr -c 'A-Za-z0-9._-' '_')
	ts=$(date -u +%Y%m%dT%H%M%SZ)
	backup_dir="${HOME}/.aidevops/.agent-workspace/recovery/canonical/reclone-${repo_base}-${ts}-$$"
	stage_dir=$(mktemp -d "${repo_parent}/.aidevops-reclone-${repo_base}.XXXXXX") || return 1
	_RECLONE_STAGE_DIR="$stage_dir"
	mkdir -p "$backup_dir" || return 1
	chmod 700 "$backup_dir" "$stage_dir" 2>/dev/null || true

	local stage_clone="${stage_dir}/clone"
	local ignored_dir="${stage_dir}/ignored"
	if ! _reclone_stage_clone "$remote_url" "$default_branch" "$target_sha" "$stage_clone"; then
		printf 'BLOCKED: failed to clone %s at %s (%s); canonical directory unchanged\n' \
			"$remote_url" "$default_branch" "$target_sha" >&2
		return 1
	fi

	AUDIT_LOG_FILE="$audit_file" AUDIT_QUIET=true "$audit_tool" log operation.verify \
		"Canonical checkout reclone authorized" \
		--detail "reference=${audit_ref}" --detail "issue=${issue_num}" \
		--detail "repo=${repo_path}" --detail "slug=${registered_slug}" \
		--detail "operation=reclone" --detail "branch=${default_branch}" \
		--detail "sha=${target_sha}" --detail "backup_dir=${backup_dir}" >/dev/null || {
		printf 'BLOCKED: recovery audit record could not be written\n' >&2
		return 1
	}

	_reclone_activate_and_verify "$repo_path" "$stage_clone" "$ignored_dir" "$backup_dir" \
		"$default_branch" "$target_sha" || return 1

	AUDIT_LOG_FILE="$audit_file" AUDIT_QUIET=true "$audit_tool" log operation.verify \
		"Canonical checkout recloned" \
		--detail "reference=${audit_ref}" --detail "issue=${issue_num}" \
		--detail "repo=${repo_path}" --detail "slug=${registered_slug}" \
		--detail "operation=reclone" --detail "branch=${default_branch}" \
		--detail "sha=${target_sha}" --detail "backup_dir=${backup_dir}" \
		--detail "leftovers=${_RECLONE_LEFTOVER_COUNT}" \
		--detail "ignored_restored=${_RECLONE_RESTORED_COUNT}" \
		--detail "ignored_colliding=${_RECLONE_COLLIDING_COUNT}" >/dev/null || {
		printf 'BLOCKED: completion audit record could not be written\n' >&2
		return 1
	}

	printf 'RECLONED_CANONICAL=%s\n' "$repo_path"
	printf 'RECLONE_SLUG=%s\n' "$registered_slug"
	printf 'RECLONE_BRANCH=%s\n' "$default_branch"
	printf 'RECLONE_SHA=%s\n' "$target_sha"
	printf 'RECLONE_BACKUP_DIR=%s\n' "$backup_dir"
	printf 'RECLONE_LEFTOVERS_PRESERVED=%s\n' "$_RECLONE_LEFTOVER_COUNT"
	printf 'RECLONE_IGNORED_RESTORED=%s\n' "$_RECLONE_RESTORED_COUNT"
	printf 'RECLONE_IGNORED_COLLIDING=%s\n' "$_RECLONE_COLLIDING_COUNT"
	_reclone_report_orphaned_worktrees "$repo_path"
	return 0
}
