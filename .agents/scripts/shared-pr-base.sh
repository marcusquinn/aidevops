#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Shared PR base-branch resolution (GH#39167)
# =============================================================================
# One resolver for the branch a managed PR should target, shared by
# commit-and-pr, orphan recovery and the pulse merge pass. It never falls back
# to a hard-coded `main`: repositories whose default branch is `dev` (with a
# release-only `main`) otherwise received worker PRs against `main`.
#
# Resolution order (first non-empty wins):
#   1. env      WORKER_PR_BASE_BRANCH / DISPATCH_REPO_PR_BASE_BRANCH /
#               AIDEVOPS_PR_BASE_BRANCH (explicit dispatch base)
#   2. config   .aidevops.json then repos.json: pr_base_branch //
#               pr_target_branch // base_branch
#   3. remote   GitHub REST default_branch (authoritative remote default)
#   4. origin   refs/remotes/origin/HEAD of the work dir (API unavailable)
#   5. config   legacy `default_branch` alias (last resort only, because a
#               stale value must never override the live remote default)
#
# Public API:
#   aidevops_pr_base_resolve <repo_slug> [work_dir]   -> "<branch> <source>"
#   aidevops_pr_base_branch <repo_slug> [work_dir]    -> "<branch>"
#   aidevops_pr_base_is_stacked_parent <repo_slug> <branch>
#       0 = an open PR in the repo has <branch> as its head (real stacked
#       parent), 1 = none, 2 = lookup failed
#   aidevops_pr_base_allowed_branches <repo_slug> [work_dir]
#       Additional legitimate integration bases (GH#42632), one per line, from
#       `pr_base_branches_allowed` in .aidevops.json, else repos.json
#   aidevops_pr_base_kept_reason <repo_slug> <branch> [work_dir]
#       0 + reason when <branch> is a kept integration/default/protected branch
#       that must not trigger stacked-PR retargeting (GH#43169); 1 if disposable
#   aidevops_pr_base_merge_guard <pr> <repo_slug> <base> <head_oid> <labels>
#       Pulse merge-pass backstop for worker PRs on the wrong base.
#       0 = proceed, 1 = skip this cycle (retargeted, held, or unverifiable)
#
# Usage: source "${SCRIPT_DIR}/shared-pr-base.sh"
# =============================================================================

[[ -n "${_SHARED_PR_BASE_LOADED:-}" ]] && return 0
_SHARED_PR_BASE_LOADED=1

_AIDEVOPS_PR_BASE_CONFIG_FILTER='.pr_base_branch // .pr_target_branch // .base_branch // empty'
# A list (or a single string) of extra integration bases; non-strings ignored.
_AIDEVOPS_PR_BASE_ALLOWED_FILTER='(.pr_base_branches_allowed // empty)
	| if type == "array" then .[] else . end | select(type == "string" and length > 0)'
_AIDEVOPS_PR_BASE_MISMATCH_MARKER="aidevops:pr-base-mismatch"

_aidevops_pr_base_repos_json() {
	printf '%s\n' "${AIDEVOPS_REPOS_JSON:-${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}}"
	return 0
}

# Print one repos.json field for a slug (empty when absent).
# Args: $1=repo_slug $2=jq filter applied to the matching entry
_aidevops_pr_base_repos_json_field() {
	local repo_slug="$1"
	local filter="$2"
	local repos_json=""
	repos_json=$(_aidevops_pr_base_repos_json)
	[[ -n "$repo_slug" && -f "$repos_json" ]] || return 0
	command -v jq >/dev/null 2>&1 || return 0
	jq -r --arg slug "$repo_slug" \
		".initialized_repos[]? | select(.slug == \$slug) | ${filter}" \
		"$repos_json" 2>/dev/null | sed -n '1p'
	return 0
}

# Resolve the local checkout for a slug from repos.json when the caller has no
# work dir (pulse merge pass), so committed .aidevops.json config still applies.
_aidevops_pr_base_work_dir() {
	local repo_slug="$1"
	local work_dir="${2:-}"
	if [[ -z "$work_dir" ]]; then
		work_dir=$(_aidevops_pr_base_repos_json_field "$repo_slug" '.path // empty')
		case "$work_dir" in
		\~/*) work_dir="${HOME}/${work_dir#\~/}" ;;
		esac
	fi
	[[ -n "$work_dir" && -d "$work_dir" ]] || return 0
	printf '%s\n' "$work_dir"
	return 0
}

# Args: $1=work_dir $2=jq filter
_aidevops_pr_base_repo_config_field() {
	local work_dir="$1"
	local filter="$2"
	[[ -n "$work_dir" && -f "${work_dir}/.aidevops.json" ]] || return 0
	command -v jq >/dev/null 2>&1 || return 0
	jq -r "$filter" "${work_dir}/.aidevops.json" 2>/dev/null | sed -n '1p'
	return 0
}

#######################################
# Resolve the PR base branch and the source that selected it.
# Args: $1=repo_slug (owner/repo) $2=work_dir (optional)
# Outputs: "<branch> <source>" (branch names cannot contain spaces)
# Returns: 0 resolved, 1 no source available (never guesses `main`)
#######################################
aidevops_pr_base_resolve() {
	local repo_slug="${1:-}"
	local work_dir=""
	work_dir=$(_aidevops_pr_base_work_dir "$repo_slug" "${2:-}")
	local base_branch="" source=""

	base_branch="${WORKER_PR_BASE_BRANCH:-${DISPATCH_REPO_PR_BASE_BRANCH:-${AIDEVOPS_PR_BASE_BRANCH:-}}}"
	[[ -n "$base_branch" ]] && source="env"

	if [[ -z "$base_branch" ]]; then
		base_branch=$(_aidevops_pr_base_repo_config_field "$work_dir" "$_AIDEVOPS_PR_BASE_CONFIG_FILTER")
		[[ -n "$base_branch" ]] && source="repo-config"
	fi
	if [[ -z "$base_branch" ]]; then
		base_branch=$(_aidevops_pr_base_repos_json_field "$repo_slug" "$_AIDEVOPS_PR_BASE_CONFIG_FILTER")
		[[ -n "$base_branch" ]] && source="repos-json"
	fi
	if [[ -z "$base_branch" && -n "$repo_slug" ]]; then
		base_branch=$(gh api "repos/${repo_slug}" --jq '.default_branch // empty' 2>/dev/null) || base_branch=""
		[[ -n "$base_branch" ]] && source="remote-default"
	fi
	if [[ -z "$base_branch" && -n "$work_dir" ]]; then
		# GH#41243: full refname; `--short` is ambiguous under a local `origin/<b>`.
		base_branch=$(git -C "$work_dir" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null) || base_branch=""
		[[ "$base_branch" == refs/remotes/origin/* ]] || base_branch=""
		base_branch="${base_branch#refs/remotes/origin/}"
		[[ -n "$base_branch" ]] && source="origin-head"
	fi
	if [[ -z "$base_branch" ]]; then
		base_branch=$(_aidevops_pr_base_repo_config_field "$work_dir" '.default_branch // empty')
		[[ -z "$base_branch" ]] && base_branch=$(_aidevops_pr_base_repos_json_field "$repo_slug" '.default_branch // empty')
		[[ -n "$base_branch" ]] && source="config-default-branch"
	fi

	[[ -n "$base_branch" ]] || return 1
	git check-ref-format --branch "$base_branch" >/dev/null 2>&1 || return 1
	printf '%s %s\n' "$base_branch" "$source"
	return 0
}

# Per-process cache for the pulse merge pass, which checks many PRs per repo.
# Entries: "<slug>|<branch> <source>" lines (Bash 3.2: no associative arrays).
# Call directly (not in $(...)) so the cache survives; the result is left in
# _AIDEVOPS_PR_BASE_RESOLVED.
_AIDEVOPS_PR_BASE_CACHE=""
_AIDEVOPS_PR_BASE_RESOLVED=""
_aidevops_pr_base_resolve_cached() {
	local repo_slug="$1"
	local line=""
	_AIDEVOPS_PR_BASE_RESOLVED=""
	while IFS= read -r line; do
		[[ -n "$line" && "${line%%|*}" == "$repo_slug" ]] || continue
		_AIDEVOPS_PR_BASE_RESOLVED="${line#*|}"
		return 0
	done <<<"$_AIDEVOPS_PR_BASE_CACHE"
	local resolved=""
	resolved=$(aidevops_pr_base_resolve "$repo_slug" "") || return 1
	_AIDEVOPS_PR_BASE_CACHE="${_AIDEVOPS_PR_BASE_CACHE}${repo_slug}|${resolved}"$'\n'
	_AIDEVOPS_PR_BASE_RESOLVED="$resolved"
	return 0
}

# Args: $1=repo_slug $2=work_dir (optional). Outputs the branch only.
aidevops_pr_base_branch() {
	local resolved=""
	resolved=$(aidevops_pr_base_resolve "$@") || return 1
	printf '%s\n' "${resolved%% *}"
	return 0
}

#######################################
# Additional legitimate integration bases for worker PRs (GH#42632), e.g. a
# long-lived data branch beside the code default. Same config chain as
# pr_base_branch: .aidevops.json first, else the repos.json entry.
# #aidevops:trust-boundary — read only from repo/runner config, never from PR
# labels, titles or bodies, so a PR cannot allow its own base.
# Args: $1=repo_slug $2=work_dir (optional)
# Outputs: one valid branch name per line (nothing when unconfigured)
#######################################
aidevops_pr_base_allowed_branches() {
	local repo_slug="${1:-}"
	local work_dir="" raw="" branch="" repos_json=""
	command -v jq >/dev/null 2>&1 || return 0
	work_dir=$(_aidevops_pr_base_work_dir "$repo_slug" "${2:-}")
	if [[ -n "$work_dir" && -f "${work_dir}/.aidevops.json" ]]; then
		raw=$(jq -r "$_AIDEVOPS_PR_BASE_ALLOWED_FILTER" "${work_dir}/.aidevops.json" 2>/dev/null) || raw=""
	fi
	repos_json=$(_aidevops_pr_base_repos_json)
	if [[ -z "$raw" && -n "$repo_slug" && -f "$repos_json" ]]; then
		raw=$(jq -r --arg slug "$repo_slug" \
			"first(.initialized_repos[]? | select(.slug == \$slug)) | ${_AIDEVOPS_PR_BASE_ALLOWED_FILTER}" \
			"$repos_json" 2>/dev/null) || raw=""
	fi
	while IFS= read -r branch; do
		[[ -n "$branch" && "$branch" != -* ]] || continue
		git check-ref-format --branch "$branch" >/dev/null 2>&1 || continue
		printf '%s\n' "$branch"
	done <<<"$raw"
	return 0
}

# Per-process cache of allowed bases for the merge pass. Entries:
# "<slug>|<branch> <branch> " lines; result left in
# _AIDEVOPS_PR_BASE_ALLOWED_RESOLVED (space-separated, possibly empty).
_AIDEVOPS_PR_BASE_ALLOWED_CACHE=""
_AIDEVOPS_PR_BASE_ALLOWED_RESOLVED=""
_aidevops_pr_base_allowed_cached() {
	local repo_slug="$1"
	local line="" branches=""
	_AIDEVOPS_PR_BASE_ALLOWED_RESOLVED=""
	while IFS= read -r line; do
		[[ -n "$line" && "${line%%|*}" == "$repo_slug" ]] || continue
		_AIDEVOPS_PR_BASE_ALLOWED_RESOLVED="${line#*|}"
		return 0
	done <<<"$_AIDEVOPS_PR_BASE_ALLOWED_CACHE"
	branches=$(aidevops_pr_base_allowed_branches "$repo_slug" "" | tr '\n' ' ')
	_AIDEVOPS_PR_BASE_ALLOWED_CACHE="${_AIDEVOPS_PR_BASE_ALLOWED_CACHE}${repo_slug}|${branches}"$'\n'
	_AIDEVOPS_PR_BASE_ALLOWED_RESOLVED="$branches"
	return 0
}

#######################################
# Base-mismatch hold markers (GH#42632). A held worker PR cannot be merged by
# pulse, so the dispatch PR backlog guardrail excludes it while the marker
# matches its live head and base
# (pulse-dispatch-current-state-guardrails.sh::_dispatch_repo_pr_base_hold_heads;
# keep the directory, file name and "<head>\t<base>\t<epoch>" format in sync).
# Args: $1=repo_slug $2=pr_number. Outputs the marker path; 1 when unsafe.
#######################################
_aidevops_pr_base_hold_marker_file() {
	local repo_slug="$1"
	local pr_number="$2"
	local state_dir="${PULSE_PR_BASE_HOLD_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/pulse-pr-base-holds}"
	[[ "$repo_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ && "$pr_number" =~ ^[1-9][0-9]*$ ]] || return 1
	printf '%s/%s--%s--pr-%s\n' "$state_dir" "${repo_slug%%/*}" "${repo_slug##*/}" "$pr_number"
	return 0
}

# Record (pr_base set) or clear (pr_base empty) the hold marker. Best effort.
# Args: $1=repo_slug $2=pr_number $3=head_oid $4=pr_base
_aidevops_pr_base_sync_hold_marker() {
	local repo_slug="$1"
	local pr_number="$2"
	local head_oid="$3"
	local pr_base="$4"
	local marker="" tmp_file=""
	marker=$(_aidevops_pr_base_hold_marker_file "$repo_slug" "$pr_number") || return 0
	if [[ -z "$pr_base" || ! "$head_oid" =~ ^[0-9a-f]{7,40}$ ]]; then
		[[ ! -f "$marker" ]] || rm -f "$marker" 2>/dev/null || true
		return 0
	fi
	mkdir -p "${marker%/*}" 2>/dev/null || return 0
	tmp_file=$(mktemp "${marker}.XXXXXX" 2>/dev/null) || return 0
	if printf '%s\t%s\t%s\n' "$head_oid" "$pr_base" "$(date +%s)" >"$tmp_file" 2>/dev/null &&
		mv -f "$tmp_file" "$marker" 2>/dev/null; then
		return 0
	fi
	rm -f "$tmp_file" 2>/dev/null || true
	return 0
}

#######################################
# Is <branch> the head of an open same-repository PR (a stacked parent)?
# Args: $1=repo_slug $2=branch
# Returns: 0 yes, 1 no, 2 lookup failed
#######################################
aidevops_pr_base_is_stacked_parent() {
	local repo_slug="$1"
	local branch="$2"
	[[ "$repo_slug" == */* && -n "$branch" ]] || return 2
	local count=""
	count=$(gh api "repos/${repo_slug}/pulls?state=open&head=${repo_slug%%/*}:${branch}&per_page=1" \
		--jq 'length' 2>/dev/null) || return 2
	[[ "$count" =~ ^[0-9]+$ ]] || return 2
	[[ "$count" -gt 0 ]] && return 0
	return 1
}

# Standard long-lived integration branch names that are never disposable
# feature-PR heads (GH#43169). Zero-API fast path before branch lookups.
_aidevops_pr_base_is_standard_integration_branch() {
	local branch="$1"
	case "$branch" in
	main | master | develop | dev | staging | production | release/*)
		return 0
		;;
	esac
	return 1
}

# Percent-encode a branch name for GitHub REST branch/ruleset path segments.
_aidevops_pr_base_uri_encode() {
	local value="$1"
	if command -v jq >/dev/null 2>&1; then
		jq -rn --arg v "$value" '$v | @uri' 2>/dev/null && return 0
	fi
	printf '%s\n' "${value//\//%2F}"
	return 0
}

# Check live GitHub branch protection and deletion rulesets for <branch>.
# Outputs "protected-branch" or "deletion-ruleset" and returns 0 when protected.
_aidevops_pr_base_branch_is_protected() {
	local repo_slug="$1"
	local branch="$2"
	[[ "$repo_slug" == */* && -n "$branch" ]] || return 1
	local encoded=""
	encoded=$(_aidevops_pr_base_uri_encode "$branch")
	local protected=""
	protected=$(gh api "repos/${repo_slug}/branches/${encoded}" --jq '.protected // false' 2>/dev/null) || protected=""
	if [[ "$protected" == "true" ]]; then
		printf 'protected-branch\n'
		return 0
	fi
	local rules=""
	rules=$(gh api "repos/${repo_slug}/rules/branches/${encoded}" 2>/dev/null) || rules=""
	if [[ -n "$rules" ]] && printf '%s' "$rules" | jq -e 'type == "array" and any(.[]; .type == "deletion")' >/dev/null 2>&1; then
		printf 'deletion-ruleset\n'
		return 0
	fi
	return 1
}

#######################################
# Return 0 and print a reason when <branch> is a kept integration, default,
# configured, or protected branch that must not trigger stacked-PR retargeting
# (GH#43169). Returns 1 for disposable feature branches.
# Args: $1=repo_slug $2=branch $3=work_dir (optional)
#######################################
aidevops_pr_base_kept_reason() {
	local repo_slug="$1"
	local branch="$2"
	local work_dir="${3:-}"
	[[ -n "$branch" ]] || return 1

	if _aidevops_pr_base_is_standard_integration_branch "$branch"; then
		printf 'standard-integration\n'
		return 0
	fi

	local resolved="" pr_base="" base_source=""
	if resolved=$(aidevops_pr_base_resolve "$repo_slug" "$work_dir" 2>/dev/null); then
		pr_base="${resolved%% *}"
		base_source="${resolved#* }"
		if [[ "$branch" == "$pr_base" ]]; then
			printf 'pr-base\n'
			return 0
		fi
	fi

	local allowed="" line=""
	allowed=$(aidevops_pr_base_allowed_branches "$repo_slug" "$work_dir" 2>/dev/null || true)
	while IFS= read -r line; do
		[[ -n "$line" && "$line" == "$branch" ]] || continue
		printf 'allowed-base\n'
		return 0
	done <<<"$allowed"

	if [[ "$base_source" != "remote-default" && "$repo_slug" == */* ]]; then
		local default_branch=""
		default_branch=$(gh api "repos/${repo_slug}" --jq '.default_branch // empty' 2>/dev/null) || default_branch=""
		if [[ -n "$default_branch" && "$branch" == "$default_branch" ]]; then
			printf 'default-branch\n'
			return 0
		fi
	fi

	local protection_reason=""
	if protection_reason=$(_aidevops_pr_base_branch_is_protected "$repo_slug" "$branch"); then
		printf '%s\n' "$protection_reason"
		return 0
	fi
	return 1
}

# Args: $1=repo_slug $2=pr_number $3=marker. Returns 0 when a comment has it.
_aidevops_pr_base_comment_exists() {
	local repo_slug="$1"
	local pr_number="$2"
	local marker="$3"
	local bodies=""
	bodies=$(gh api "repos/${repo_slug}/issues/${pr_number}/comments?per_page=100" \
		--jq '.[].body' 2>/dev/null) || return 0
	[[ "$bodies" == *"$marker"* ]] && return 0
	return 1
}

# Args: $1=pr_number $2=repo_slug $3=body
_aidevops_pr_base_comment() {
	local pr_number="$1"
	local repo_slug="$2"
	local body="$3"
	declare -F gh_pr_comment >/dev/null 2>&1 || return 0
	gh_pr_comment "$pr_number" --repo "$repo_slug" --body "$body" >/dev/null 2>&1 || true
	return 0
}

#######################################
# Merge-pass backstop: a worker PR whose base is neither the resolved PR base,
# a configured `pr_base_branches_allowed` base (GH#42632), nor an open parent
# PR head is never merged into that base. When the head is built on the
# resolved base (diff shrinks), retarget once with an audit comment; otherwise
# post one diagnosis, record a hold marker for the dispatch backlog guardrail
# and hold. Either way, skip this cycle so required checks re-evaluate and no
# CI fix-worker is routed for failures caused by the base divergence.
# #aidevops:trust-boundary — the only mutation moves a PR to the configured
# or remote-default base, so a spoofed origin label gains no authority. The
# allowed-bases list comes only from repo/runner config, never from the PR.
# Args: $1=pr_number $2=repo_slug $3=pr_base_ref $4=head_oid $5=labels (",a,b,")
# Returns: 0 proceed, 1 skip this merge cycle
#######################################
aidevops_pr_base_merge_guard() {
	local pr_number="$1"
	local repo_slug="$2"
	local pr_base="$3"
	local head_oid="$4"
	local labels="$5"
	local log_file="${LOGFILE:-/dev/null}"
	local tag="[pulse-merge] PR #${pr_number} in ${repo_slug}"

	case "$labels" in
	*",origin:worker,"* | *",origin:worker-takeover,"*) ;;
	*) return 0 ;;
	esac
	[[ -n "$pr_base" && "$head_oid" =~ ^[0-9a-f]{7,40}$ ]] || return 0

	local resolved="" expected="" source=""
	if ! _aidevops_pr_base_resolve_cached "$repo_slug"; then
		echo "${tag}: PR base unresolvable; base check skipped (GH#39167)" >>"$log_file"
		return 0
	fi
	resolved="$_AIDEVOPS_PR_BASE_RESOLVED"
	expected="${resolved%% *}"
	source="${resolved#* }"
	if [[ "$pr_base" == "$expected" ]]; then
		_aidevops_pr_base_sync_hold_marker "$repo_slug" "$pr_number" "$head_oid" ""
		return 0
	fi
	_aidevops_pr_base_allowed_cached "$repo_slug"
	if [[ " ${_AIDEVOPS_PR_BASE_ALLOWED_RESOLVED} " == *" ${pr_base} "* ]]; then
		_aidevops_pr_base_sync_hold_marker "$repo_slug" "$pr_number" "$head_oid" ""
		return 0
	fi

	local parent_rc=0
	aidevops_pr_base_is_stacked_parent "$repo_slug" "$pr_base" || parent_rc=$?
	case "$parent_rc" in
	0)
		_aidevops_pr_base_sync_hold_marker "$repo_slug" "$pr_number" "$head_oid" ""
		return 0
		;;
	1) ;;
	*)
		echo "${tag}: base '${pr_base}' differs from PR base '${expected}' and the stacked-parent lookup failed; skipping this pass (GH#39167)" >>"$log_file"
		return 1
		;;
	esac

	local expected_ahead="" current_ahead=""
	expected_ahead=$(gh api "repos/${repo_slug}/compare/${expected}...${head_oid}" --jq '.ahead_by' 2>/dev/null) || expected_ahead=""
	current_ahead=$(gh api "repos/${repo_slug}/compare/${pr_base}...${head_oid}" --jq '.ahead_by' 2>/dev/null) || current_ahead=""
	if [[ "$expected_ahead" =~ ^[0-9]+$ && "$current_ahead" =~ ^[0-9]+$ ]] &&
		[[ "$expected_ahead" -gt 0 && "$expected_ahead" -le "$current_ahead" ]]; then
		if gh api -X PATCH "repos/${repo_slug}/pulls/${pr_number}" -f "base=${expected}" >/dev/null 2>&1; then
			_aidevops_pr_base_sync_hold_marker "$repo_slug" "$pr_number" "$head_oid" ""
			echo "${tag}: retargeted worker PR base '${pr_base}' -> '${expected}' (source: ${source}; ahead ${current_ahead} -> ${expected_ahead}); merge deferred to next cycle (GH#39167)" >>"$log_file"
			_aidevops_pr_base_comment "$pr_number" "$repo_slug" "<!-- ${_AIDEVOPS_PR_BASE_MISMATCH_MARKER} retargeted base=${pr_base} expected=${expected} -->
Retargeted this worker PR from \`${pr_base}\` to \`${expected}\`, the repository PR base (source: ${source}). \`${pr_base}\` is not the head branch of an open parent PR, and the head is built on \`${expected}\` (${expected_ahead} commits ahead of \`${expected}\`, ${current_ahead} ahead of \`${pr_base}\`). Required checks re-evaluate against the new base before the next merge attempt (GH#39167)."
			return 1
		fi
		echo "${tag}: retarget '${pr_base}' -> '${expected}' failed; skipping this pass (GH#39167)" >>"$log_file"
		return 1
	fi

	local hold_marker="<!-- ${_AIDEVOPS_PR_BASE_MISMATCH_MARKER} held base=${pr_base} expected=${expected} -->"
	if ! _aidevops_pr_base_comment_exists "$repo_slug" "$pr_number" "$hold_marker"; then
		_aidevops_pr_base_comment "$pr_number" "$repo_slug" "${hold_marker}
This worker PR targets \`${pr_base}\`, but the repository PR base is \`${expected}\` (source: ${source}) and \`${pr_base}\` is not the head branch of an open parent PR. The merge pass will not merge it into \`${pr_base}\` or route CI fix-workers for failures caused by that divergence. It was not retargeted automatically because the head is not built on \`${expected}\` (ahead of \`${expected}\`: ${expected_ahead:-unknown}, ahead of \`${pr_base}\`: ${current_ahead:-unknown}). Rebase the branch onto \`${expected}\` and run \`gh pr edit ${pr_number} --base ${expected}\`, set \`pr_base_branch\` if this repository integrates on \`${pr_base}\`, or add \`${pr_base}\` to \`pr_base_branches_allowed\` if it is an additional integration branch (GH#39167, GH#42632)."
	fi
	_aidevops_pr_base_sync_hold_marker "$repo_slug" "$pr_number" "$head_oid" "$pr_base"
	echo "${tag}: holding worker PR on base '${pr_base}' (PR base '${expected}', source: ${source}; ahead expected=${expected_ahead:-?} current=${current_ahead:-?}); excluded from the dispatch PR backlog count until its head or base changes (GH#39167, GH#42632)" >>"$log_file"
	_PMP_HUMAN_GATED=1
	return 1
}
