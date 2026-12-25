#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# ci-skip-directive-lib.sh - detect GitHub CI-skip directives in commit messages (GH#42966)
#
# GitHub skips push and pull_request workflows when the head commit message
# contains [skip ci], [ci skip], [no ci], [skip actions], [actions skip] or a
# "skip-checks: true" trailer, even when the text only quotes the directive.
# Required checks then never report for that head.
#
# Sourced by full-loop-helper-commit.sh (pre-push) and gh-checks-wait-helper.sh
# (missing-required-check classification). Bash 3.2 compatible.

if [[ -n "${_CI_SKIP_DIRECTIVE_LIB_LOADED:-}" ]]; then
	return 0 2>/dev/null || true
fi
_CI_SKIP_DIRECTIVE_LIB_LOADED=1

_CI_SKIP_BRACKET_RE='\[(skip ci|ci skip|no ci|skip actions|actions skip)\]'
_CI_SKIP_TRAILER_RE='^[[:space:]]*skip-checks:[[:space:]]*true[[:space:]]*$'

# Directives appended to planning-only direct publication commits (TODO.md,
# todo/**) so neither GitHub Actions nor Render auto-deploy triggers on
# bookkeeping commits (GH#43691).
_CI_SKIP_PLANNING_TOKENS=('[skip ci]' '[skip render]')
# shellcheck disable=SC2034  # exported to sourcing callers
CI_SKIP_PLANNING_DIRECTIVES='[skip ci] [skip render]'

# _ci_skip_sanitize_token: normalize one skip directive token; reject control chars or blanks.
_ci_skip_sanitize_token() {
	local raw="$1"
	local cleaned=""
	[[ "$raw" != *$'\n'* && "$raw" != *$'\r'* ]] || return 1
	cleaned=$(printf '%s' "$raw" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
	[[ -n "$cleaned" ]] || return 1
	printf '%s\n' "$cleaned"
	return 0
}

# _ci_skip_read_config_tokens: emit planning_skip_directives from .aidevops.json
# (when $2 is empty) or from repos.json for slug $2. Accepts string or string[].
_ci_skip_read_config_tokens() {
	local config_file="$1"
	local repo_slug="${2:-}"
	local raw="" line="" cleaned=""
	[[ -n "$config_file" && -f "$config_file" ]] || return 0
	command -v jq >/dev/null 2>&1 || return 0
	if [[ -n "$repo_slug" ]]; then
		raw=$(jq -r --arg slug "$repo_slug" '
			[.initialized_repos[]? | select(.slug == $slug) | .planning_skip_directives // empty]
			| .[0] // empty
			| if type == "array" then .[] else . end
			| select(type == "string")
		' "$config_file" 2>/dev/null || true)
	else
		raw=$(jq -r '
			(.planning_skip_directives // empty)
			| if type == "array" then .[] else . end
			| select(type == "string")
		' "$config_file" 2>/dev/null || true)
	fi
	[[ -n "$raw" ]] || return 0
	while IFS= read -r line; do
		if cleaned=$(_ci_skip_sanitize_token "$line"); then
			printf '%s\n' "$cleaned"
		fi
	done <<<"$raw"
	return 0
}

# _ci_skip_env_tokens: parse AIDEVOPS_PLANNING_EXTRA_SKIP_DIRECTIVES.
# Supports newline-delimited phrases, multiple bracketed phrases on one line
# (e.g. "[skip netlify] [vercel skip]"), or a single bare phrase.
_ci_skip_env_tokens() {
	local raw="${AIDEVOPS_PLANNING_EXTRA_SKIP_DIRECTIVES:-}"
	local line="" cleaned="" extracted=""
	[[ -n "$raw" ]] || return 0
	if [[ "$raw" == *$'\n'* ]]; then
		while IFS= read -r line; do
			if cleaned=$(_ci_skip_sanitize_token "$line"); then
				printf '%s\n' "$cleaned"
			fi
		done <<<"$raw"
		return 0
	fi
	if [[ "$raw" == *'['*']'* ]]; then
		extracted=$(printf '%s\n' "$raw" | grep -oE '\[[^][]+\]' || true)
		while IFS= read -r line; do
			if cleaned=$(_ci_skip_sanitize_token "$line"); then
				printf '%s\n' "$cleaned"
			fi
		done <<<"$extracted"
		return 0
	fi
	if cleaned=$(_ci_skip_sanitize_token "$raw"); then
		printf '%s\n' "$cleaned"
	fi
	return 0
}

# ci_skip_extra_planning_directives: emit deduplicated per-repo and env extra
# skip directives (GH#43714). Precedence: repo .aidevops.json -> fallback
# workspace .aidevops.json -> repos.json entry -> env override.
ci_skip_extra_planning_directives() {
	local repo_slug="${1:-}"
	local repo_path="${2:-}"
	local fallback_path="${3:-}"
	local repos_json="${AIDEVOPS_REPOS_JSON:-${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}}"
	local tokens=""
	if [[ -n "$repo_path" && -f "${repo_path}/.aidevops.json" ]]; then
		tokens=$(_ci_skip_read_config_tokens "${repo_path}/.aidevops.json")
	fi
	if [[ -z "$tokens" && -n "$fallback_path" && "$fallback_path" != "$repo_path" &&
		-f "${fallback_path}/.aidevops.json" ]]; then
		tokens=$(_ci_skip_read_config_tokens "${fallback_path}/.aidevops.json")
	fi
	if [[ -z "$tokens" && -n "$repo_slug" && -f "$repos_json" ]]; then
		tokens=$(_ci_skip_read_config_tokens "$repos_json" "$repo_slug")
	fi
	{
		[[ -z "$tokens" ]] || printf '%s\n' "$tokens"
		_ci_skip_env_tokens
	} | awk 'NF && !seen[$0]++'
	return 0
}

# ci_skip_append_planning_directives: append any missing planning-only skip
# directives (built-in defaults plus optional per-repo/env extras) to the
# subject line of commit message $1, preserving body lines.
ci_skip_append_planning_directives() {
	local message="$1"
	local repo_slug="${2:-}"
	local repo_path="${3:-}"
	local fallback_path="${4:-}"
	local subject="" rest="" token="" extra_tokens=""
	if [[ "$message" == *$'\n'* ]]; then
		subject="${message%%$'\n'*}"
		rest="${message#*$'\n'}"
	else
		subject="$message"
	fi
	for token in "${_CI_SKIP_PLANNING_TOKENS[@]}"; do
		if [[ "$subject" != *"$token"* ]]; then
			subject="${subject}${subject:+ }${token}"
		fi
	done
	extra_tokens=$(ci_skip_extra_planning_directives "$repo_slug" "$repo_path" "$fallback_path")
	if [[ -n "$extra_tokens" ]]; then
		while IFS= read -r token; do
			[[ -n "$token" ]] || continue
			if [[ "$subject" != *"$token"* ]]; then
				subject="${subject}${subject:+ }${token}"
			fi
		done <<<"$extra_tokens"
	fi
	if [[ -n "$rest" ]]; then
		printf '%s\n%s\n' "$subject" "$rest"
	else
		printf '%s\n' "$subject"
	fi
	return 0
}

# ci_skip_strip_planning_directives: remove built-in and configured per-repo
# planning skip tokens from commit message $1 so PR branch commits still run
# required checks (GH#43714).
ci_skip_strip_planning_directives() {
	local message="$1"
	local repo_slug="${2:-}"
	local repo_path="${3:-}"
	local fallback_path="${4:-}"
	local cleaned="$message" token="" extra_tokens=""
	for token in "${_CI_SKIP_PLANNING_TOKENS[@]}"; do
		cleaned="${cleaned//"$token"/}"
	done
	extra_tokens=$(ci_skip_extra_planning_directives "$repo_slug" "$repo_path" "$fallback_path")
	if [[ -n "$extra_tokens" ]]; then
		while IFS= read -r token; do
			[[ -n "$token" ]] || continue
			cleaned="${cleaned//"$token"/}"
		done <<<"$extra_tokens"
	fi
	printf '%s\n' "$cleaned" | sed -E 's/[[:space:]]{2,}/ /g; s/^[[:space:]]+//; s/[[:space:]]+$//'
	return 0
}

# ci_skip_directive_in_text: succeed (0) when stdin-free text arg $1 holds a directive.
ci_skip_directive_in_text() {
	local text="$1"
	[[ -n "$text" ]] || return 1
	# No -q: grep must consume all input so pipefail/SIGPIPE cannot flip a match.
	if printf '%s\n' "$text" | grep -Ei -- "$_CI_SKIP_BRACKET_RE" >/dev/null; then
		return 0
	fi
	if printf '%s\n' "$text" | grep -Ei -- "$_CI_SKIP_TRAILER_RE" >/dev/null; then
		return 0
	fi
	return 1
}

# ci_skip_directive_in_head: 0 when commit $1 (default HEAD) message has a
# directive. Optional $2 = git dir/worktree path.
ci_skip_directive_in_head() {
	local rev="${1:-HEAD}"
	local workdir="${2:-.}"
	local message=""
	message=$(git -C "$workdir" log -1 --format=%B "$rev" 2>/dev/null) || return 1
	ci_skip_directive_in_text "$message"
	return $?
}

# ci_skip_directive_in_head_body: 0 only when the directive appears outside the
# subject line (quoted in prose or as a trailer). A subject-line directive is a
# deliberate bookkeeping flow (issue-sync, repo-metrics) and is not flagged.
ci_skip_directive_in_head_body() {
	local rev="${1:-HEAD}"
	local workdir="${2:-.}"
	local subject="" body=""
	subject=$(git -C "$workdir" log -1 --format=%s "$rev" 2>/dev/null) || return 1
	if ci_skip_directive_in_text "$subject"; then
		return 1
	fi
	body=$(git -C "$workdir" log -1 --format=%b "$rev" 2>/dev/null) || return 1
	ci_skip_directive_in_text "$body"
	return $?
}

# ci_skip_directive_in_sha: 0 when the commit message of remote-known sha $1
# (full message from `gh api repos/<slug>/commits/<sha>`) has a directive.
ci_skip_directive_in_sha() {
	local repo="$1"
	local sha="$2"
	local message=""
	message=$(gh api "repos/${repo}/commits/${sha}" --jq '.commit.message // ""' 2>/dev/null) || return 1
	ci_skip_directive_in_text "$message"
	return $?
}
