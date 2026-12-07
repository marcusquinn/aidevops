#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# Task-scoped sparse worktrees (GH#41529).
#
# A repository declares bulk-data directories in the tracked file
# .aidevops/worktree-sparse.conf (one repo-relative directory per line, '#'
# comments; parsed as data, never sourced). New worktrees then skip those
# directories except the paths the issue's Files Scope names, so a two-file
# data task no longer checks out tens of thousands of generated files.
#
# Git refuses `git add` for new files outside the sparse definition, so every
# path a task may write must be re-included: headless creation is sparse only
# when the issue has a Files Scope, and any failure falls back to a full
# checkout. Requires Git 2.36+, which keeps sparse config per worktree.

[[ -n "${_WORKTREE_SPARSE_LIB_LOADED:-}" ]] && return 0
_WORKTREE_SPARSE_LIB_LOADED=1

WORKTREE_SPARSE_CONF_REL=".aidevops/worktree-sparse.conf"
WORKTREE_SPARSE_PATTERNS=""
WORKTREE_SPARSE_STATUS=""

# Git 2.36 stopped `sparse-checkout set` in a linked worktree from writing
# core.sparseCheckout to the shared config, which would sparsify every tree.
_worktree_sparse_git_supported() {
	local version="" major="" minor=""
	version=$(git version 2>/dev/null) || return 1
	[[ "$version" =~ ([0-9]+)\.([0-9]+) ]] || return 1
	major="${BASH_REMATCH[1]}"
	minor="${BASH_REMATCH[2]}"
	if [[ "$major" -gt 2 || ("$major" -eq 2 && "$minor" -ge 36) ]]; then
		return 0
	fi
	return 1
}

_worktree_sparse_valid_prefix() {
	local prefix="$1"
	local wrapped="/${prefix}/"
	[[ "$prefix" =~ ^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$ ]] || return 1
	[[ "$wrapped" != */./* && "$wrapped" != */../* && "$wrapped" != */.git/* ]] || return 1
	return 0
}

# Print validated bulk-data directory prefixes from config content on stdin,
# one per line, without leading or trailing slashes.
_worktree_sparse_parse_conf() {
	local line=""
	while IFS= read -r line || [[ -n "$line" ]]; do
		line="${line%%#*}"
		line="${line#"${line%%[![:space:]]*}"}"
		line="${line%"${line##*[![:space:]]}"}"
		[[ -n "$line" ]] || continue
		line="${line#/}"
		line="${line%/}"
		if ! _worktree_sparse_valid_prefix "$line"; then
			printf 'Sparse worktree: ignoring invalid %s entry: %s
' "$WORKTREE_SPARSE_CONF_REL" "$line" >&2
			continue
		fi
		printf '%s
' "$line"
	done
	return 0
}

# Print validated bulk-data directory prefixes from the working-tree config
# of repo_root. Silent when the repository declares none.
worktree_sparse_exclusions() {
	local repo_root="$1"
	local conf="${repo_root}/${WORKTREE_SPARSE_CONF_REL}"
	[[ -f "$conf" && ! -L "$conf" ]] || return 0
	_worktree_sparse_parse_conf <"$conf"
	return 0
}

# Print the config as committed at base_ref (the ref the new worktree starts
# from). Returns 1 when the ref or the file cannot be read, so the caller can
# fall back to the working tree. Symlinks (mode 120000) are refused.
_worktree_sparse_conf_at_ref() {
	local repo="$1"
	local base_ref="$2"
	local entry="" mode="" blob=""
	[[ -n "$base_ref" ]] || return 1
	entry=$(git -C "$repo" ls-tree "$base_ref" -- "$WORKTREE_SPARSE_CONF_REL" 2>/dev/null) || return 1
	[[ -n "$entry" ]] || return 1
	mode="${entry%% *}"
	[[ "$mode" == "100644" || "$mode" == "100755" ]] || return 1
	blob="${entry#* blob }"
	blob="${blob%%[[:space:]]*}"
	[[ "$blob" =~ ^[0-9a-f]{40,64}$ ]] || return 1
	git -C "$repo" cat-file blob "$blob" 2>/dev/null
	return $?
}

# Print Files Scope entries from an issue body with the scope guard's
# semantics (.agents/hooks/scope-guard-pre-push.sh): optional EDIT:/NEW:
# prefix, backticks stripped, globs kept. A trailing explanation after the
# first backticked token or word is ignored; line ranges are dropped.
# Returns 1 when the body has no Files Scope section.
worktree_sparse_scope_entries() {
	local body="$1"
	local line="" entry="" in_section=0 found=0 level=0
	while IFS= read -r line; do
		line="${line%$'\r'}"
		if [[ "$line" =~ ^(#{2,3})[[:space:]]+Files[[:space:]]+Scope[[:space:]]*$ ]]; then
			in_section=1
			found=1
			level=${#BASH_REMATCH[1]}
			continue
		fi
		[[ "$in_section" -eq 1 ]] || continue
		if [[ "$line" == "---" || "$line" == "</details>" ]]; then
			in_section=0
			continue
		fi
		if [[ "$line" =~ ^(#{1,6})[[:space:]] ]]; then
			[[ ${#BASH_REMATCH[1]} -gt "$level" ]] || in_section=0
			continue
		fi
		[[ "$line" =~ ^[[:space:]]*[-*][[:space:]]+(.*)$ ]] || continue
		entry="${BASH_REMATCH[1]}"
		# `EDIT: a`, EDIT: `a`, EDIT `a` and NEW: a; never EDITOR.md.
		if [[ "$entry" =~ ^(\`?)(EDIT|NEW)(:[[:space:]]*|[[:space:]]+)(.*)$ ]]; then
			entry="${BASH_REMATCH[1]}${BASH_REMATCH[4]}"
		fi
		if [[ "$entry" =~ ^\`([^\`]+)\` ]]; then
			entry="${BASH_REMATCH[1]}"
		else
			entry="${entry%%[[:space:]]*}"
		fi
		[[ "$entry" =~ ^(.*[^0-9:]):[0-9]+(-[0-9]+)?$ ]] && entry="${BASH_REMATCH[1]}"
		entry="${entry#./}"
		entry="${entry#/}"
		[[ -n "$entry" && "$entry" != *[\<\>{}]* && "$entry" != path/to/* ]] || continue
		[[ "/${entry}/" != */../* ]] || continue
		printf '%s\n' "$entry"
	done <<<"$body"
	[[ "$found" -eq 1 ]] || return 1
	return 0
}

# One anchored non-cone pattern. Literal entries escape glob brackets (scope
# guard: glob semantics only for entries containing * or ?).
_worktree_sparse_pattern() {
	local entry="$1"
	if [[ "$entry" != *[*?]* ]]; then
		entry="${entry//\\/\\\\}"
		entry="${entry//\[/\\[}"
		entry="${entry//\]/\\]}"
	fi
	printf '/%s\n' "$entry"
	return 0
}

_worktree_sparse_issue_body() {
	local issue="$1"
	local repo_slug="$2"
	local -a repo_args=()
	command -v gh >/dev/null 2>&1 || return 1
	[[ -z "$repo_slug" ]] || repo_args=(--repo "$repo_slug")
	if declare -F timeout_sec >/dev/null 2>&1; then
		timeout_sec 30 gh issue view "$issue" ${repo_args[@]+"${repo_args[@]}"} --json body --jq .body 2>/dev/null
		return $?
	fi
	gh issue view "$issue" ${repo_args[@]+"${repo_args[@]}"} --json body --jq .body 2>/dev/null
	return $?
}

# The checkout whose tracked config applies: the canonical root for linked
# trees (it carries the default branch), else the current top level.
_worktree_sparse_config_root() {
	local repo="$1"
	local common="" top=""
	common=$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || common=""
	if [[ "${common##*/}" == ".git" && -f "${common%/.git}/${WORKTREE_SPARSE_CONF_REL}" ]]; then
		printf '%s\n' "${common%/.git}"
		return 0
	fi
	top=$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null) || return 1
	printf '%s\n' "$top"
	return 0
}

# Set WORKTREE_SPARSE_PATTERNS (newline-separated non-cone patterns, empty for
# a full checkout) and WORKTREE_SPARSE_STATUS (empty when nothing applies).
# Args: repository path, issue number (may be empty), mode, optional slug,
# optional base ref. The config is read from the base ref first (headless
# workers never fast-forward the canonical working tree), then the working tree.
#   scoped   - headless creation: sparse only when the issue has a Files Scope
#   explicit - `worktree-helper.sh add --sparse`: exclude every declared
#              directory, re-including the issue's Files Scope when available
worktree_sparse_resolve() {
	local repo="$1"
	local issue="$2"
	local mode="$3"
	local repo_slug="${4:-}"
	local base_ref="${5:-}"
	local root="" exclusions="" conf_content="" body="" entries="" prefix="" entry="" bare=""
	local patterns="/*" kept=0 included=0 covered=0
	WORKTREE_SPARSE_PATTERNS=""
	WORKTREE_SPARSE_STATUS=""
	if conf_content=$(_worktree_sparse_conf_at_ref "$repo" "$base_ref"); then
		exclusions=$(_worktree_sparse_parse_conf <<<"$conf_content")
	else
		root=$(_worktree_sparse_config_root "$repo") || root=""
		[[ -z "$root" ]] || exclusions=$(worktree_sparse_exclusions "$root")
	fi
	if [[ -z "$exclusions" ]]; then
		WORKTREE_SPARSE_STATUS="skipped reason=no-${WORKTREE_SPARSE_CONF_REL##*/}"
		return 0
	fi
	if ! _worktree_sparse_git_supported; then
		WORKTREE_SPARSE_STATUS="skipped reason=git-older-than-2.36"
		return 0
	fi
	if [[ "$issue" =~ ^[1-9][0-9]*$ ]]; then
		body=$(_worktree_sparse_issue_body "$issue" "$repo_slug") || body=""
	fi
	if ! entries=$(worktree_sparse_scope_entries "$body"); then
		if [[ "$mode" != explicit ]]; then
			WORKTREE_SPARSE_STATUS="skipped reason=no-files-scope"
			return 0
		fi
		entries=""
	fi
	while IFS= read -r prefix; do
		[[ -n "$prefix" ]] || continue
		covered=0
		while IFS= read -r entry; do
			bare="${entry%/}"
			[[ -n "$bare" && ("$bare" == "$prefix" || "$prefix" == "$bare"/*) ]] || continue
			covered=1
			break
		done <<<"$entries"
		[[ "$covered" -eq 0 ]] || continue
		patterns+=$'\n'"!/${prefix}/"
		kept=$((kept + 1))
	done <<<"$exclusions"
	if [[ "$kept" -eq 0 ]]; then
		WORKTREE_SPARSE_STATUS="skipped reason=files-scope-covers-every-exclusion"
		return 0
	fi
	while IFS= read -r entry; do
		[[ -n "$entry" ]] || continue
		patterns+=$'\n'"$(_worktree_sparse_pattern "$entry")"
		included=$((included + 1))
	done <<<"$entries"
	WORKTREE_SPARSE_PATTERNS="$patterns"
	WORKTREE_SPARSE_STATUS="requested excluded=${kept} included=${included}"
	return 0
}

_worktree_sparse_restore_shared_flag() {
	local config="$1"
	local before="$2"
	if [[ -n "$before" ]]; then
		git config --file "$config" core.sparseCheckout "$before" >/dev/null 2>&1
	else
		git config --file "$config" --unset core.sparseCheckout >/dev/null 2>&1
	fi
	return 0
}

# Populate a tree created with --no-checkout: sparse first, then a full
# checkout on any failure so creation never depends on sparse support.
# Prints one WORKTREE_SPARSE= line. Returns 1 only when the tree could not be
# populated at all (the caller retains it, like any failed creation).
# Args: worktree path, patterns, optional checkout worker count.
worktree_sparse_apply() {
	local path="$1"
	local patterns="$2"
	local workers="${3:-}"
	local common="" shared="" before="" after="" reason="" skipped=""
	local -a cfg=()
	[[ -z "$workers" ]] || cfg=(-c "checkout.workers=${workers}")
	common=$(git -C "$path" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || common=""
	shared="${common}/config"
	before=$(git config --file "$shared" --get core.sparseCheckout 2>/dev/null) || before=""
	if [[ -z "$common" || ! -f "$shared" ]]; then
		reason="common-config-unavailable"
	elif ! printf '%s\n' "$patterns" | git -C "$path" sparse-checkout set --no-cone --stdin >/dev/null 2>&1; then
		reason=sparse-set-failed
	else
		after=$(git config --file "$shared" --get core.sparseCheckout 2>/dev/null) || after=""
		if [[ "$after" != "$before" ]]; then
			_worktree_sparse_restore_shared_flag "$shared" "$before"
			reason="shared-config-changed"
		elif ! git -C "$path" ${cfg[@]+"${cfg[@]}"} checkout -q >/dev/null 2>&1; then
			reason=checkout-failed
		elif ! git -C "$path" diff --cached --quiet HEAD >/dev/null 2>&1; then
			reason=index-mismatch
		else
			skipped=$(git -C "$path" ls-files -t 2>/dev/null | awk '/^S /{n++} END{print n+0}')
			printf 'WORKTREE_SPARSE=applied skipped_files=%s\n' "${skipped:-0}"
			return 0
		fi
	fi
	git -C "$path" sparse-checkout disable >/dev/null 2>&1 || true
	if git -C "$path" ${cfg[@]+"${cfg[@]}"} checkout -q >/dev/null 2>&1 &&
		git -C "$path" diff --cached --quiet HEAD >/dev/null 2>&1; then
		printf 'WORKTREE_SPARSE=fallback-full reason=%s\n' "$reason"
		return 0
	fi
	printf 'WORKTREE_SPARSE=failed reason=%s\n' "$reason" >&2
	return 1
}
