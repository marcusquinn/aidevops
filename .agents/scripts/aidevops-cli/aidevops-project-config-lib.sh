#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

[[ -n "${_AIDEVOPS_PROJECT_CONFIG_LIB_LOADED:-}" ]] && return 0
_AIDEVOPS_PROJECT_CONFIG_LIB_LOADED=1

_project_config_read_version() {
	local config_file="$1"
	jq -er '.version | select(type == "string" and length > 0)' "$config_file" 2>/dev/null
	return $?
}

_project_config_write_version() {
	local config_file="$1"
	local version="$2"
	local temp_file=""
	[[ -f "$config_file" && -n "$version" ]] || return 1
	command -v jq >/dev/null 2>&1 || return 1
	temp_file=$(mktemp "${config_file}.tmp.XXXXXX") || return 1
	if ! cp -p "$config_file" "$temp_file" ||
		! jq --arg version "$version" 'if type == "object" then .version = $version else error("project config must be an object") end' "$config_file" >"$temp_file" 2>/dev/null ||
		[[ ! -s "$temp_file" ]]; then
		rm -f "$temp_file"
		return 1
	fi
	if ! mv "$temp_file" "$config_file"; then
		rm -f "$temp_file"
		return 1
	fi
	return 0
}

_project_config_is_tracked() {
	local repo="$1"
	git -C "$repo" ls-files --error-unmatch -- .aidevops.json >/dev/null 2>&1
	return $?
}

_project_config_is_linked_worktree() {
	local repo="$1"
	local git_dir common_dir
	git_dir=$(git -C "$repo" rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 1
	common_dir=$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
	[[ "$git_dir" != "$common_dir" ]]
	return $?
}

_PROJECT_CONFIG_MIGRATION_MARKER="<!-- aidevops:project-config-migration -->"
# GitHub search matches the HTML-comment marker only as a quoted phrase. The
# unquoted form never matches, which let every update file another duplicate.
_PROJECT_CONFIG_MIGRATION_QUERY="\"${_PROJECT_CONFIG_MIGRATION_MARKER}\" in:body"
_PROJECT_CONFIG_MIGRATION_MAX_REPOS="${AIDEVOPS_PROJECT_CONFIG_MIGRATION_MAX_REPOS:-3}"

_project_config_repo_slug() {
	local repo="$1"
	local remote="" slug=""
	remote=$(git -C "$repo" remote get-url origin 2>/dev/null) || return 1
	case "$remote" in
	git@github.com:*) slug="${remote#git@github.com:}" ;;
	ssh://git@github.com/*) slug="${remote#ssh://git@github.com/}" ;;
	https://github.com/*) slug="${remote#https://github.com/}" ;;
	*) return 1 ;;
	esac
	slug="${slug%.git}"
	[[ "$slug" =~ ^[^/]+/[^/]+$ ]] || return 1
	printf '%s' "$slug"
	return 0
}

_project_config_can_file_migration() {
	local repo_slug="$1"
	local helper_dir="${BASH_SOURCE[0]%/*}"
	[[ "$helper_dir" == "${BASH_SOURCE[0]}" ]] && helper_dir="."
	# #aidevops:trust-boundary — public issue creation requires the same
	# authenticated collaborator permission proof as managed issue-state writes.
	# shellcheck source=../shared-gh-wrappers.sh
	source "${helper_dir}/../shared-gh-wrappers.sh" || return 1
	_gh_current_user_allows_repo_write "$repo_slug"
	return $?
}

# Returns 0 when an open migration issue or PR exists, 1 when none exists, and
# 2 when GitHub could not answer. Callers must not file on 2.
_project_config_migration_exists() {
	local repo_slug="$1"
	local query="$_PROJECT_CONFIG_MIGRATION_QUERY"
	local existing=""
	existing=$(gh issue list --repo "$repo_slug" --state open --search "$query" \
		--limit 1 --json number --jq '.[0].number // empty' 2>/dev/null) || return 2
	if [[ -n "$existing" ]]; then
		return 0
	fi
	existing=$(gh pr list --repo "$repo_slug" --state open --search "$query" \
		--limit 1 --json number --jq '.[0].number // empty' 2>/dev/null) || return 2
	if [[ -n "$existing" ]]; then
		return 0
	fi
	return 1
}

# A canonical checkout that is behind still tracks .aidevops.json in its local
# index after the default branch has migrated, so only the default branch
# decides whether the repository still needs the migration. Returns 0 when the
# default branch tracks the file, 1 when GitHub reports it absent (HTTP 404),
# and 2 when the answer is unknown.
_project_config_remote_tracks_config() {
	local repo_slug="$1"
	local api_err=""
	if api_err=$(gh api --silent "repos/${repo_slug}/contents/.aidevops.json" 2>&1); then
		return 0
	fi
	if [[ "$api_err" == *"HTTP 404"* ]]; then
		return 1
	fi
	return 2
}

# Decide whether a repository whose local checkout tracks .aidevops.json needs a
# migration issue. Every unknown answer declines, so an API failure can delay a
# migration but can never file a duplicate.
_project_config_migration_needed() {
	local repo_slug="$1"
	local rc=0
	_project_config_remote_tracks_config "$repo_slug" || rc=$?
	if [[ "$rc" -eq 1 ]]; then
		print_info "Default branch no longer tracks .aidevops.json; this checkout is behind, so no migration is queued"
		return 1
	fi
	if [[ "$rc" -ne 0 ]]; then
		print_warning "Could not confirm whether the default branch tracks .aidevops.json; migration not queued"
		return 1
	fi
	rc=0
	_project_config_migration_exists "$repo_slug" || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_info "Tracked .aidevops.json migration is already queued for this repository"
		return 1
	fi
	if [[ "$rc" -ne 1 ]]; then
		print_warning "Could not check for an existing .aidevops.json migration; not queueing a possible duplicate"
		return 1
	fi
	return 0
}

_project_config_write_migration_issue() {
	local repo_slug="$1"
	local body_file="$2"
	local helper_dir="${BASH_SOURCE[0]%/*}"
	[[ "$helper_dir" == "${BASH_SOURCE[0]}" ]] && helper_dir="."
	local labels=() label=""
	for label in auto-dispatch tier:simple; do
		if "${helper_dir}/../label-sync-helper.sh" ensure "$repo_slug" "$label"; then
			labels+=(--label "$label")
		fi
	done
	"${helper_dir}/../gh-write-helper.sh" issue create --repo "$repo_slug" \
		--title "chore: stop tracking local .aidevops.json" --body-file "$body_file" \
		${labels[@]+"${labels[@]}"} >/dev/null
	return $?
}

_project_config_queue_migration() {
	local repo="$1"
	local repo_slug="" body_file="" queue_limit="$_PROJECT_CONFIG_MIGRATION_MAX_REPOS"
	[[ "$queue_limit" =~ ^[1-9][0-9]*$ ]] || queue_limit=3
	repo_slug=$(_project_config_repo_slug "$repo") || {
		print_warning "Tracked .aidevops.json needs a linked-worktree migration; no GitHub origin is available"
		return 0
	}
	_project_config_can_file_migration "$repo_slug" || {
		print_warning "Tracked .aidevops.json needs a linked-worktree migration; GitHub write access is unavailable"
		return 0
	}
	_project_config_migration_needed "$repo_slug" || return 0
	[[ "${_PROJECT_CONFIG_MIGRATIONS_QUEUED:-0}" -lt "$queue_limit" ]] || {
		print_info "Tracked .aidevops.json migration queue limit reached for this update"
		return 0
	}
	body_file=$(mktemp "${TMPDIR:-/tmp}/aidevops-project-config-migration.XXXXXX") || return 1
	trap 'rm -f "${body_file:-}"' RETURN
	printf '%s\n' "$_PROJECT_CONFIG_MIGRATION_MARKER" "## Goal" "" \
		"Stop tracking \`.aidevops.json\` while preserving its local bytes." "" \
		"## Files Scope" "" "- \`.aidevops.json\`" "- \`.gitignore\`" \
		"- \`.agents/recovery-policy.md\` (only when \`recovery_policy\` is declared)" "" \
		"## Implementation" "" \
		"In a fresh linked worktree, add \`.aidevops.json\` to \`.gitignore\`, run \`git rm --cached -- .aidevops.json\`, and commit the index-only migration. Never delete the local file or edit a canonical checkout." "" \
		"If \`.aidevops.json\` declares \`recovery_policy\`, move that section's \`json\` block into a tracked \`.agents/recovery-policy.md\` under \`# Recovery policy\` in the same PR, or delegated queue recovery stops (reference/recovery-policy.md)." "" \
		"## Verification" "" \
		"- Confirm \`.aidevops.json\` remains byte-identical in the worktree." \
		"- Confirm \`git ls-files -- .aidevops.json\` is empty and \`.gitignore\` contains the entry." >"$body_file"
	if _project_config_write_migration_issue "$repo_slug" "$body_file"; then
		_PROJECT_CONFIG_MIGRATIONS_QUEUED=$((_PROJECT_CONFIG_MIGRATIONS_QUEUED + 1))
		print_info "Queued tracked .aidevops.json migration for this repository"
	else
		print_warning "Tracked .aidevops.json needs a linked-worktree migration; queueing failed"
	fi
	return 0
}

_project_config_write_migration_plan() {
	local repo="$1"
	_project_config_queue_migration "$repo"
	return $?
}

_project_config_migrate_linked_worktree() {
	local repo="$1"
	_project_config_is_tracked "$repo" || return 0
	_project_config_is_linked_worktree "$repo" || return 1
	git -C "$repo" rm --cached -- .aidevops.json >/dev/null || return 1
	print_info "Staged .aidevops.json index migration in the linked worktree; local file preserved"
	return 0
}

# GH#39023: init run in a linked worktree writes the ignored config only to that
# worktree, which is removed after the bootstrap PR merges. A framework-owned
# copy keyed by slug lets `aidevops update` write it to the canonical checkout
# once that checkout ignores the file. project-config-restore-helper.sh
# --init-backup reads this same path.
_project_config_backup_dir() {
	printf '%s/.config/aidevops/project-config-backups' "$HOME"
	return 0
}

_project_config_backup_file() {
	local slug="$1"
	local digest=""
	# GH#41158: a local-only registration has no slug; key it by its absolute
	# canonical path. "path_<sha256>" never matches the slug glob "*--*.json".
	if [[ "$slug" == /* ]]; then
		digest=$(printf '%s' "$slug" | { sha256sum 2>/dev/null || shasum -a 256; } | awk '{ print $1 }')
		[[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 1
		printf '%s/path_%s.json' "$(_project_config_backup_dir)" "$digest"
		return 0
	fi
	# Owners have no consecutive hyphens, so the first "--" separates the parts.
	[[ "$slug" =~ ^[A-Za-z0-9]+(-[A-Za-z0-9]+)*/[A-Za-z0-9._-]+$ ]] || return 1
	[[ "${slug#*/}" != "." && "${slug#*/}" != ".." ]] || return 1
	printf '%s/%s--%s.json' "$(_project_config_backup_dir)" "${slug%%/*}" "${slug#*/}"
	return 0
}

_project_config_save_init_backup() {
	local project_root="$1" slug="$2"
	local config_file="${project_root}/.aidevops.json" backup="" backup_dir="" temp_file=""
	[[ -f "$config_file" && ! -L "$config_file" ]] || return 1
	backup=$(_project_config_backup_file "$slug") || return 1
	backup_dir="${backup%/*}"
	mkdir -p "$backup_dir" && chmod 700 "$backup_dir" || return 1
	[[ -d "$backup_dir" && ! -L "$backup_dir" ]] || return 1
	temp_file=$(mktemp "${backup_dir}/.backup.XXXXXX") || return 1
	if ! cat "$config_file" >"$temp_file" || ! chmod 600 "$temp_file" || ! mv -f "$temp_file" "$backup"; then
		rm -f "$temp_file"
		return 1
	fi
	return 0
}

# Restore one saved init config through the restore helper's guards. The
# canonical config, when present, stays the source of truth and is never
# overwritten; the copy is then redundant and removed.
# Selector: a registered slug, or (GH#41158) the absolute path of a local_only
# registration. Shared with project-config-restore-helper.sh.
PROJECT_CONFIG_PICK_JQ='def pick(s): if (s | startswith("/")) then (.path == s and .local_only == true) else .slug == s end;'

_project_config_materialise_one() {
	local registry="$1" helper="$2" backup="$3" slug="$4"
	local count="" repo="" target="" reason=""
	count=$(jq -r --arg slug "$slug" "${PROJECT_CONFIG_PICK_JQ}"' [.initialized_repos[]? | select(pick($slug))] | length' "$registry" 2>/dev/null) || return 0
	if [[ "$count" == "0" ]]; then
		rm -f "$backup"
		print_info "Removed saved init config for unregistered $slug"
		return 0
	fi
	[[ "$count" == "1" ]] || return 0
	repo=$(jq -r --arg slug "$slug" "${PROJECT_CONFIG_PICK_JQ}"' .initialized_repos[] | select(pick($slug)) | .path // empty' "$registry" 2>/dev/null) || return 0
	[[ -n "$repo" && -d "$repo" ]] || return 0
	target="${repo}/.aidevops.json"
	if [[ -L "$target" ]]; then
		return 0
	elif [[ -e "$target" ]]; then
		rm -f "$backup"
		return 0
	fi
	if reason=$(AIDEVOPS_REPOS_FILE="$registry" bash "$helper" restore "$slug" --init-backup --apply 2>&1 >/dev/null) &&
		[[ -f "$target" ]] && cmp -s "$backup" "$target"; then
		rm -f "$backup"
		print_success "Restored .aidevops.json saved by aidevops init: $target"
	else
		print_info "Saved init config for $slug not restored yet: ${reason:-unknown reason}"
	fi
	return 0
}

_project_config_materialise_init_backups() {
	local registry="$1" helper="$2"
	local backup_dir="" backup="" name="" slug=""
	backup_dir=$(_project_config_backup_dir)
	[[ -d "$backup_dir" && ! -L "$backup_dir" && -f "$registry" && -f "$helper" ]] || return 0
	command -v jq >/dev/null 2>&1 || return 0
	for backup in "$backup_dir"/*--*.json; do
		[[ -f "$backup" && ! -L "$backup" ]] || continue
		name="${backup##*/}"
		name="${name%.json}"
		slug="${name%%--*}/${name#*--}"
		[[ "$(_project_config_backup_file "$slug")" == "$backup" ]] || continue
		_project_config_materialise_one "$registry" "$helper" "$backup" "$slug"
	done
	_project_config_materialise_path_backups "$registry" "$helper" "$backup_dir"
	return 0
}

# GH#41158: path-keyed backups belong to local_only registrations. A backup
# whose path no longer matches any such registration is left in place, because
# the registry may be mid-update; it is harmless and user-owned.
_project_config_materialise_path_backups() {
	local registry="$1" helper="$2" backup_dir="$3"
	local backup="" path=""
	while IFS= read -r path; do
		[[ "$path" == /* ]] || continue
		backup=$(_project_config_backup_file "$path") || continue
		[[ -f "$backup" && ! -L "$backup" ]] || continue
		[[ "${backup%/*}" == "$backup_dir" ]] || continue
		_project_config_materialise_one "$registry" "$helper" "$backup" "$path"
	done < <(jq -r '.initialized_repos[]? | select(.local_only == true and (.slug // "") == "") | .path // empty' "$registry" 2>/dev/null)
	return 0
}
