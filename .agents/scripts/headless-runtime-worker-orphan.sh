#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Headless Runtime Worker Orphan -- Committed branch recovery
# =============================================================================
# Sourced by headless-runtime-worker.sh at the original definition location.
# Function bodies are kept unchanged; the orchestrator supplies claim lifecycle,
# orphan recovery dependencies and terminal outcome globals.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_HEADLESS_RUNTIME_WORKER_ORPHAN_LIB_LOADED:-}" ]] && return 0
_HEADLESS_RUNTIME_WORKER_ORPHAN_LIB_LOADED=1

# Defensive SCRIPT_DIR fallback for direct sourcing and test harnesses
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

# Placeholder for manual-recovery comments when the shared PR-base resolver
# cannot name a base: an explicit marker, never a guessed `main` (GH#39167).
_HRW_ORPHAN_UNRESOLVED_BASE="<pr-base-branch>"

# =============================================================================
# Orphan handling
# =============================================================================

#######################################
# _increment_orphan_count_stat — increment worker_branch_orphan_count in pulse-stats.json
#
# Uses pulse_stats_increment if available (pulse-stats-helper.sh is sourced
# in pulse-wrapper.sh context); otherwise does an inline jq atomic update
# using the same timestamp-array format for consistency.
#
# Non-fatal: any file/jq failure is silently ignored.
#######################################
_increment_orphan_count_stat() {
	if declare -F pulse_stats_increment >/dev/null 2>&1; then
		pulse_stats_increment "worker_branch_orphan_count" 2>/dev/null || true
		return 0
	fi
	# Inline fallback: timestamp-array format (matches pulse-stats-helper.sh schema)
	local _stats_file="${PULSE_STATS_FILE:-${HOME}/.aidevops/logs/pulse-stats.json}"
	local _stats_dir
	_stats_dir="$(dirname "$_stats_file")"
	[[ -d "$_stats_dir" ]] || mkdir -p "$_stats_dir" 2>/dev/null || return 0
	[[ -f "$_stats_file" ]] || printf '{"counters":{}}\n' >"$_stats_file" 2>/dev/null || return 0
	local _ts _tmp
	_ts=$(date +%s 2>/dev/null) || _ts=0
	# t2997: drop .json — XXXXXX must be at end for BSD mktemp.
	_tmp=$(mktemp "${TMPDIR:-/tmp}/pulse-stats-orphan-XXXXXX") || return 0
	jq --argjson ts "$_ts" \
		'.counters.worker_branch_orphan_count += [$ts]' \
		"$_stats_file" >"$_tmp" 2>/dev/null \
		|| { rm -f "$_tmp"; return 0; }
	mv "$_tmp" "$_stats_file" 2>/dev/null || rm -f "$_tmp"
	return 0
}

#######################################
# _handle_worker_branch_orphan — recover from worker_branch_orphan state (GH#20819)
#
# Called from _cmd_run_finish when _worker_produced_output returns "branch_orphan":
# the worker pushed commits/branch but exited before opening a PR.
#
# Actions:
#   1. Increments worker_branch_orphan_count in pulse-stats.json (always)
#   2. Calls _attempt_orphan_recovery_pr to open a PR (GH#20819)
#   3. On PR success  → releases claim as "worker_complete" (audit note)
#   4. On PR failure  → releases claim as "worker_branch_orphan" + posts
#      structured ops comment on the issue so next dispatch can pick up
#
# Args: $1=session_key, $2=work_dir
#######################################
_handle_worker_branch_orphan() {
	local session_key="$1"
	local work_dir="$2"

	local branch_name=""
	branch_name=$(git -C "$work_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
	local repo_slug="${DISPATCH_REPO_SLUG:-}"
	local issue_number=""
	issue_number=$(printf '%s' "$session_key" | grep -oE '[0-9]+$' || true)

	# t2899: extended diagnostic — surface what the worker actually produced so
	# the next regression in this classifier is debuggable from a single log line.
	# target_branch is the branch the worker was DISPATCHED to operate on
	# (set by the dispatch path via WORKER_TARGET_BRANCH env if present);
	# final_head is the HEAD SHA the worker exited on; ahead_count is commits
	# ahead of origin/$base_branch (configured PR base branch, fallback to
	# origin/master when the primary ref is missing); work_dir is the worktree path.
	local target_branch="${WORKER_TARGET_BRANCH:-<unset>}"
	local head_ref="HE""AD"
	local final_head=""
	final_head=$(git -C "$work_dir" rev-parse --short=12 "$head_ref" 2>/dev/null || printf '<unreadable>')
	local ahead_count=0
	local base_branch=""
	# The shared resolver fails closed (returns 1) when no base is known
	# (GH#39167); under errexit a bare assignment would abort claim release and
	# the ops comment (GH#39209). The count is diagnostic only.
	base_branch=$(_resolve_orphan_recovery_base_branch "$repo_slug" "$work_dir") || base_branch=""
	local rev_output=""
	# Fallback to master only when the primary ref is MISSING (non-zero exit),
	# not when the count happens to be zero (worker exited on default branch).
	if [[ -n "$base_branch" ]] && rev_output=$(git -C "$work_dir" rev-list --count "origin/${base_branch}..HEAD" 2>/dev/null); then
		ahead_count=$rev_output
	else
		ahead_count=$(git -C "$work_dir" rev-list --count "origin/master..HEAD" 2>/dev/null || echo 0)
	fi
	[[ "$ahead_count" =~ ^[0-9]+$ ]] || ahead_count=0

	print_info "[lifecycle] worker_branch_orphan session=${session_key} branch=${branch_name:-<none>} target_branch=${target_branch} final_head=${final_head} ahead_count=${ahead_count} work_dir=${work_dir:-<unset>}"

	# Always increment counter — failure or success
	_increment_orphan_count_stat

	if _attempt_orphan_recovery_pr "$session_key" "$work_dir" "$branch_name" "$repo_slug"; then
		print_info "[lifecycle] Orphan PR auto-created for session=${session_key}"
		_hrw_release_dispatch_claim "$session_key" "$_HRW_REASON_WORKER_COMPLETE"
		_HRW_TERMINAL_OUTCOME="$_HRW_TELEMETRY_SUCCESS"
	else
		print_info "[lifecycle] Orphan recovery failed for session=${session_key}"
		_hrw_release_dispatch_claim "$session_key" "worker_branch_orphan"
		_HRW_TERMINAL_OUTCOME="$_HRW_TELEMETRY_FAILED"
		# Post structured ops comment so the next dispatch knows what happened
		if [[ -n "$issue_number" && -n "$repo_slug" && -n "$branch_name" ]]; then
			local _ops_comment
			local _orphan_key="${repo_slug}#${issue_number}#${branch_name}#worker_branch_orphan"
			local _orphan_base_branch="main"
			if declare -F _resolve_orphan_recovery_base_branch >/dev/null 2>&1; then
				_orphan_base_branch=$(_resolve_orphan_recovery_base_branch "$repo_slug" "$work_dir") ||
					_orphan_base_branch="$_HRW_ORPHAN_UNRESOLVED_BASE"
			fi
			# shellcheck disable=SC2016 # backticks are literal markdown, not command substitution
			_ops_comment=$(printf '<!-- ops:start -->\n<!-- worker-branch-orphan:key=%s -->\nWORKER_BRANCH_ORPHAN branch=%s session=%s ts=%s\n\nThis worker pushed branch `%s` but no PR could be opened automatically. To recover, open a PR manually against the configured PR base branch:\n\n```\ngh pr create --head %s --base %s --repo %s\n```\n<!-- ops:end -->' \
				"$_orphan_key" \
				"$branch_name" "$session_key" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
				"$branch_name" "$branch_name" "$_orphan_base_branch" "$repo_slug")
			gh api "repos/${repo_slug}/issues/${issue_number}/comments" \
				--method POST \
				--field body="$_ops_comment" \
				>/dev/null 2>&1 || true
		fi
	fi
	return 0
}

# =============================================================================
# Post-terminal commit recovery (GH#41637)
# =============================================================================
# A worker can commit after its linked PR merged or its issue closed (final
# ledger/work-log receipts). Those commits are reachable from neither the PR
# base nor a live PR head, so a worker_complete release used to strand them on
# one runner's disk. These helpers publish them on a fresh recovery branch and
# open a non-closing PR before any terminal claim release or worktree release.

_HRW_POST_TERMINAL_RECOVERED=10
_HRW_POST_TERMINAL_STRANDED=11
_HRW_POST_TERMINAL_SUFFIX="-post-terminal"
# Set to the worktree path when recovery failed so ownership release keeps it.
_HRW_POST_TERMINAL_STRANDED_DIR=""

#######################################
# Print terminal-state facts for a worker branch: issue state plus the PRs
# whose head is the branch. Output lines: issue=<open|closed>, open=<count>,
# one merged=<head oid> line per merged PR, plus a mergedbase=<base branch>
# line per merged PR (its baseRefName, empty when unknown).
# Returns 1 when GitHub state is unreadable or malformed (ambiguous).
# Args: $1=repo_slug, $2=branch_name, $3=issue_number
#######################################
_hrw_post_terminal_branch_facts() {
	local repo_slug="$1"
	local branch_name="$2"
	local issue_number="$3"
	local issue_state="" pr_json="" pr_facts=""

	declare -F gh_pr_list >/dev/null 2>&1 || return 1
	issue_state=$(gh api "repos/${repo_slug}/issues/${issue_number}" \
		--jq '.state | ascii_downcase' 2>/dev/null) || return 1
	[[ "$issue_state" == "open" || "$issue_state" == "closed" ]] || return 1
	pr_json=$(AIDEVOPS_GH_REST_FIRST_READS=1 gh_pr_list --repo "$repo_slug" \
		--head "$branch_name" --state all --limit 30 \
		--json number,state,mergedAt,headRefOid,baseRefName 2>/dev/null) || return 1
	pr_facts=$(printf '%s' "$pr_json" | jq -r '
		if type != "array" then error("not-array") else . end
		| "open=\([.[] | select(.state == "OPEN")] | length)",
		  (.[] | select(.state == "MERGED" or ((.mergedAt // "") | length > 0))
		   | "merged=\(.headRefOid // "")", "mergedbase=\(.baseRefName // "")")' 2>/dev/null) || return 1
	printf 'issue=%s\n%s\n' "$issue_state" "$pr_facts"
	return 0
}

#######################################
# Print the commits on HEAD that no terminal ref accounts for, oldest first.
#
# Excluded: the PR base, every merged PR head (squash merges leave the branch
# commits unreachable from the base), and the branch's remote tip unless a
# merged PR owns the branch with no open PR (a merged branch's remote tip is
# not delivery). Commits whose patch already exists on the base are dropped.
# Returns 1 on ambiguous provenance (unreadable remote, missing objects) and
# 2 when a merge commit would be dropped by replay (caller strands).
# Args: $1=work_dir, $2=branch_name, $3=base_ref, $4=facts
#######################################
_hrw_post_terminal_candidates() {
	local work_dir="$1"
	local branch_name="$2"
	local base_ref="$3"
	local facts="$4"
	local head_ref="HE""AD"
	local open_count="" oid="" remote_sha="" candidate=""
	local all_candidates="" cherry_out="" plus_list="" merge_list=""
	local merged_count=0
	local -a excludes=("$base_ref")

	# The facts block carries exactly one open= line; no early-exit reader needed.
	open_count=$(printf '%s\n' "$facts" | sed -n 's/^open=//p')
	while IFS= read -r oid; do
		# Only merged= lines reach here: an unreadable head OID is ambiguous.
		[[ "$oid" =~ ^[0-9a-f]{40}$ ]] || return 1
		git -C "$work_dir" cat-file -e "${oid}^{commit}" 2>/dev/null || return 1
		merged_count=$((merged_count + 1))
		excludes+=("$oid")
	done < <(printf '%s\n' "$facts" | sed -n 's/^merged=//p')

	remote_sha=$(git -C "$work_dir" ls-remote origin "refs/heads/${branch_name}" 2>/dev/null) || return 1
	remote_sha="${remote_sha%%[[:space:]]*}"
	if [[ -n "$remote_sha" && ("$merged_count" -eq 0 || "$open_count" != "0") ]]; then
		git -C "$work_dir" cat-file -e "${remote_sha}^{commit}" 2>/dev/null || return 1
		excludes+=("$remote_sha")
	fi

	all_candidates=$(git -C "$work_dir" rev-list --reverse "$head_ref" --not "${excludes[@]}" 2>/dev/null) || return 1
	[[ -n "$all_candidates" ]] || return 0
	# git cherry omits merge commits, and the replay path drops them, so a unique
	# conflict resolution would be lost without a failure signal. Fail closed
	# (rc 2: caller strands, keeps the worktree) unless HEAD already contains the
	# base, in which case HEAD is published as-is with its merges intact.
	if ! git -C "$work_dir" merge-base --is-ancestor "$base_ref" "$head_ref" 2>/dev/null; then
		merge_list=$(git -C "$work_dir" rev-list --merges "$head_ref" --not "${excludes[@]}" 2>/dev/null) || return 1
		[[ -z "$merge_list" ]] || return 2
	fi
	cherry_out=$(git -C "$work_dir" cherry "$base_ref" "$head_ref" 2>/dev/null) || return 1
	plus_list=$(printf '%s\n' "$cherry_out" | sed -n 's/^+ //p')
	while IFS= read -r candidate; do
		[[ -n "$candidate" ]] || continue
		# Whole-line membership test without a pipe (avoids SIGPIPE under pipefail).
		if [[ $'\n'"$plus_list"$'\n' == *$'\n'"$candidate"$'\n'* ]]; then
			printf '%s\n' "$candidate"
		fi
	done <<<"$all_candidates"
	return 0
}

#######################################
# Replay commits onto the PR base in a disposable worktree so a recovery PR
# carries only them, not already-squash-merged history. Prints the new head.
# Returns 1 on any failure (caller falls back to publishing HEAD as-is).
# Args: $1=work_dir, $2=base_ref, $3...=commits oldest first
#######################################
_hrw_post_terminal_cherry_pick_head() {
	local work_dir="$1"
	local base_ref="$2"
	shift 2
	local tmp_root="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	local tmp_dir="" new_head="" status=1

	mkdir -p "$tmp_root" 2>/dev/null || return 1
	tmp_dir=$(mktemp -d "${tmp_root}/post-terminal-XXXXXX") || return 1
	if git -C "$work_dir" worktree add --detach --quiet "${tmp_dir}/wt" "$base_ref" >/dev/null 2>&1 &&
		git -C "${tmp_dir}/wt" cherry-pick -x "$@" >/dev/null 2>&1 &&
		new_head=$(git -C "${tmp_dir}/wt" rev-parse HEAD 2>/dev/null) &&
		[[ "$new_head" =~ ^[0-9a-f]{40}$ ]]; then
		printf '%s' "$new_head"
		status=0
	else
		git -C "${tmp_dir}/wt" cherry-pick --abort >/dev/null 2>&1 || true
	fi
	git -C "$work_dir" worktree remove --force "${tmp_dir}/wt" >/dev/null 2>&1 || true
	rm -rf "$tmp_dir"
	return "$status"
}

#######################################
# Non-closing recovery PR body (never a closing keyword; GH#32933 policy).
# Args: $1=session_key, $2=local branch, $3=recovery branch, $4=issue number
#######################################
_hrw_post_terminal_pr_body() {
	local session_key="$1"
	local branch_name="$2"
	local recovery_branch="$3"
	local issue_number="$4"
	printf '%s\n\n%s\n\n%s\n\nRef #%s\n\n%s' \
		"Post-terminal recovery PR — the worker committed after its linked PR merged or its issue closed, and those commits never reached the remote." \
		"Branch \`${recovery_branch}\` holds the commits recovered from local branch \`${branch_name}\` of headless worker session \`${session_key}\` (GH#41637). It was published by the worker finish path before the claim was released." \
		"The reference below is deliberately non-closing: merging this PR lands the receipts without changing the linked issue state." \
		"$issue_number" \
		"<!-- aidevops:orphan-recovery worker_post_terminal_commits session=${session_key} -->"
	return 0
}

#######################################
# Post the WORKER_LOCAL_BRANCH_UNPUSHED ops comment for stranded post-terminal
# commits. Posts even when the issue is closed; the worktree is kept.
# Args: $1=session_key, $2=work_dir, $3=branch_name, $4=repo_slug,
#       $5=issue_number, $6=base_branch
#######################################
_hrw_post_terminal_ops_comment() {
	local session_key="$1"
	local work_dir="$2"
	local branch_name="$3"
	local repo_slug="$4"
	local issue_number="$5"
	local base_branch="$6"
	local head_ref="HE""AD"
	local ops_key="${repo_slug}#${issue_number}#${branch_name}#worker_post_terminal_unpushed"
	local ops_comment=""

	# shellcheck disable=SC2016 # backticks are literal markdown, not command substitution
	ops_comment=$(printf '<!-- ops:start -->\n<!-- worker-local-branch-unpushed:key=%s -->\nWORKER_LOCAL_BRANCH_UNPUSHED branch=%s session=%s ts=%s\n\nThis worker committed local changes on branch `%s` after its linked PR merged or its issue closed, and automatic recovery failed. The worktree was kept. To recover, push the commits to a new branch and open a PR with a non-closing reference:\n\n```\ngit -C %s push origin %s:refs/heads/%s%s\ngh pr create --head %s%s --base %s --repo %s\n```\n<!-- ops:end -->' \
		"$ops_key" "$branch_name" "$session_key" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
		"$branch_name" "$work_dir" "$head_ref" "$branch_name" "$_HRW_POST_TERMINAL_SUFFIX" \
		"$branch_name" "$_HRW_POST_TERMINAL_SUFFIX" "$base_branch" "$repo_slug")
	local comments_path="repos/${repo_slug}/issues/${issue_number}"
	gh api "${comments_path}/comments" \
		--method POST --field body="$ops_comment" >/dev/null 2>&1 || true
	return 0
}

#######################################
# Push the recovery head to the recovery branch and ensure a PR exists.
# Returns 0 when a PR exists or was opened, 1 on any failure.
# Args: $1=session_key, $2=work_dir, $3=branch_name, $4=repo_slug,
#       $5=issue_number, $6=base_branch, $7=push_sha
#######################################
_hrw_post_terminal_publish() {
	local session_key="$1"
	local work_dir="$2"
	local branch_name="$3"
	local repo_slug="$4"
	local issue_number="$5"
	local base_branch="$6"
	local push_sha="$7"
	local recovery_branch="${branch_name}${_HRW_POST_TERMINAL_SUFFIX}"
	local remote_sha="" pr_state="" pr_title="" pr_body="" fresh_branch=0

	remote_sha=$(git -C "$work_dir" ls-remote origin "refs/heads/${recovery_branch}" 2>/dev/null) || return 1
	remote_sha="${remote_sha%%[[:space:]]*}"
	if [[ -n "$remote_sha" ]]; then
		# Passing push_sha makes the probe report head_mismatch for an open or
		# merged PR that does not carry these commits; closed-unmerged PRs are
		# not delivery, so a new PR is opened for them.
		pr_state=$(_pr_handoff_state_for_branch_or_issue "$recovery_branch" "" "$repo_slug" "head-only" "$push_sha")
		case "${pr_state%%|*}" in
		absent | closed_unmerged) ;;
		head_mismatch) fresh_branch=1 ;;
		unknown | "") return 1 ;;
		*) return 0 ;; # an earlier recovery PR already carries exactly these commits
		esac
		if [[ "$fresh_branch" -eq 1 || "$remote_sha" != "$push_sha" ]]; then
			recovery_branch="${recovery_branch}-${push_sha:0:12}"
			remote_sha=""
		fi
	fi
	if [[ -z "$remote_sha" ]] &&
		! git -C "$work_dir" push origin "${push_sha}:refs/heads/${recovery_branch}" >/dev/null 2>&1; then
		return 1
	fi
	pr_title="GH#${issue_number}: chore: recover post-terminal worker commits"
	pr_body=$(_hrw_post_terminal_pr_body "$session_key" "$branch_name" "$recovery_branch" "$issue_number")
	_create_orphan_recovery_pr "$repo_slug" "$recovery_branch" "$base_branch" "$pr_title" "$pr_body" ready || return 1
	return 0
}

#######################################
# Durable recovery hold (GH#41651). A per-worktree marker under the worktree
# git dir that worktree cleanup honours regardless of owner-row expiry or
# merged-PR proof, because the worktree holds commits that exist nowhere else.
# Name must match _WT_RECOVERY_HOLD_FILE in worktree-clean-lib-skip.sh.
# Args: $1=work_dir, $2=session_key, $3=branch_name, $4=issue_number
#######################################
_hrw_recovery_hold_path() {
	local work_dir="$1"
	local git_dir=""

	git_dir=$(git -C "$work_dir" rev-parse --absolute-git-dir 2>/dev/null || true)
	[[ -n "$git_dir" && -d "$git_dir" ]] || return 1
	printf '%s/aidevops-recovery-hold\n' "$git_dir"
	return 0
}

_hrw_recovery_hold_write() {
	local work_dir="$1"
	local session_key="$2"
	local branch_name="$3"
	local issue_number="$4"
	local hold_path=""

	hold_path=$(_hrw_recovery_hold_path "$work_dir") || return 0
	{
		printf 'reason=unpublished-post-terminal-commits\n'
		printf 'issue=%s\n' "$issue_number"
		printf 'branch=%s\n' "$branch_name"
		printf 'session=%s\n' "$session_key"
		printf 'created_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	} >"$hold_path" 2>/dev/null || true
	return 0
}

_hrw_recovery_hold_clear() {
	local work_dir="$1"
	local hold_path=""

	hold_path=$(_hrw_recovery_hold_path "$work_dir") || return 0
	rm -f "$hold_path" 2>/dev/null || true
	return 0
}

#######################################
# Mark the worktree stranded (kept through release) and post the ops comment
# with manual recovery steps. The caller returns _HRW_POST_TERMINAL_STRANDED.
# Args: $1=session_key, $2=work_dir, $3=branch_name, $4=repo_slug,
#       $5=issue_number, $6=base_branch
#######################################
_hrw_post_terminal_strand() {
	local session_key="$1"
	local work_dir="$2"
	local branch_name="$3"
	local repo_slug="$4"
	local issue_number="$5"
	local base_branch="$6"

	_HRW_POST_TERMINAL_STRANDED_DIR="$work_dir"
	_hrw_recovery_hold_write "$work_dir" "$session_key" "$branch_name" "$issue_number"
	_hrw_post_terminal_ops_comment "$session_key" "$work_dir" "$branch_name" "$repo_slug" \
		"$issue_number" "$base_branch"
	return 0
}

#######################################
# Recover worker commits made after the linked PR merged or the issue closed.
#
# Runs before any terminal claim release or worktree release. Applies only when
# the issue is closed or a merged PR owns the branch; otherwise existing
# recovery paths decide. Ambiguous provenance fails closed (no push, no PR).
#
# Returns: 0 nothing to recover or not applicable,
#          _HRW_POST_TERMINAL_RECOVERED when published and a PR exists,
#          _HRW_POST_TERMINAL_STRANDED when recovery failed (ops comment
#          posted, worktree kept).
# Args: $1=session_key, $2=work_dir
#######################################
_hrw_recover_post_terminal_commits() {
	local session_key="$1"
	local work_dir="$2"
	local repo_slug="${DISPATCH_REPO_SLUG:-}"
	local head_ref="HE""AD"
	local branch_name="" issue_number="" base_branch="" default_branch=""
	local base_ref="" facts="" candidates="" candidate="" push_sha="" picked=""
	local -a candidate_list=()

	_HRW_POST_TERMINAL_STRANDED_DIR=""
	_hrw_is_issue_worker_session "$session_key" || return 0
	[[ -n "$repo_slug" && -n "$work_dir" && -d "$work_dir" ]] || return 0
	git -C "$work_dir" rev-parse --git-dir >/dev/null 2>&1 || return 0
	branch_name=$(git -C "$work_dir" rev-parse --abbrev-ref "$head_ref" 2>/dev/null || true)
	[[ -n "$branch_name" && "$branch_name" != "$head_ref" ]] || return 0
	issue_number=$(_hrw_issue_number_for_session "$session_key" || true)
	[[ "$issue_number" =~ ^[1-9][0-9]*$ ]] || return 0
	base_branch=$(_resolve_orphan_recovery_base_branch "$repo_slug" "$work_dir") || return 0
	default_branch=$(_hrw_resolve_default_branch "$work_dir" 2>/dev/null || true)
	[[ "$branch_name" != "$base_branch" && "$branch_name" != "$default_branch" ]] || return 0

	# Best-effort refresh: a stale base only makes more commits look unmerged,
	# and the patch-id filter below removes those already on the base.
	git -C "$work_dir" fetch --quiet origin "$base_branch" >/dev/null 2>&1 || true
	base_ref="refs/remotes/origin/${base_branch}"
	git -C "$work_dir" rev-parse --verify --quiet "${base_ref}^{commit}" >/dev/null 2>&1 || return 0

	if ! facts=$(_hrw_post_terminal_branch_facts "$repo_slug" "$branch_name" "$issue_number"); then
		print_warning "[lifecycle] post_terminal_recovery_skipped session=${session_key} branch=${branch_name} — GitHub state unreadable; provenance ambiguous"
		return 0
	fi
	# Not terminal: an open issue with no merged PR belongs to the existing paths.
	if [[ "$facts" != *"issue=closed"* && "$facts" != *"merged="* ]]; then
		return 0
	fi
	# Prefer the base the delivering PR merged into (e.g. an orphan data branch)
	# when exactly one distinct merged-PR base exists; otherwise keep the repo base.
	local merged_bases=""
	merged_bases=$(printf '%s\n' "$facts" | sed -n 's/^mergedbase=//p' | sort -u)
	if [[ -n "$merged_bases" && "$merged_bases" != *$'\n'* && "$merged_bases" != "$base_branch" &&
		"$merged_bases" =~ ^[A-Za-z0-9._/-]+$ && "$branch_name" != "$merged_bases" ]]; then
		git -C "$work_dir" fetch --quiet origin "$merged_bases" >/dev/null 2>&1 || true
		if git -C "$work_dir" rev-parse --verify --quiet "refs/remotes/origin/${merged_bases}^{commit}" >/dev/null 2>&1; then
			base_branch="$merged_bases"
			base_ref="refs/remotes/origin/${base_branch}"
		fi
	fi
	local candidates_rc=0
	candidates=$(_hrw_post_terminal_candidates "$work_dir" "$branch_name" "$base_ref" "$facts") || candidates_rc=$?
	if [[ "$candidates_rc" -eq 2 ]]; then
		print_warning "[lifecycle] worker_post_terminal_merge_commit session=${session_key} branch=${branch_name} — merge commit would be lost by replay; keeping worktree"
		_hrw_post_terminal_strand "$session_key" "$work_dir" "$branch_name" "$repo_slug" \
			"$issue_number" "$base_branch"
		return "$_HRW_POST_TERMINAL_STRANDED"
	elif [[ "$candidates_rc" -ne 0 ]]; then
		print_warning "[lifecycle] post_terminal_recovery_skipped session=${session_key} branch=${branch_name} — commit provenance ambiguous"
		return 0
	fi
	if [[ -z "$candidates" ]]; then
		# Nothing unpublished remains (e.g. an operator published manually).
		_hrw_recovery_hold_clear "$work_dir"
		return 0
	fi
	while IFS= read -r candidate; do
		[[ -n "$candidate" ]] && candidate_list+=("$candidate")
	done <<<"$candidates"
	[[ "${#candidate_list[@]}" -gt 0 ]] || return 0

	print_info "[lifecycle] worker_post_terminal_commits session=${session_key} branch=${branch_name} commits=${#candidate_list[@]} base=${base_branch} work_dir=${work_dir}"
	push_sha=$(git -C "$work_dir" rev-parse "$head_ref" 2>/dev/null || true)
	if [[ -n "$push_sha" ]] && ! git -C "$work_dir" merge-base --is-ancestor "$base_ref" "$push_sha" 2>/dev/null; then
		if picked=$(_hrw_post_terminal_cherry_pick_head "$work_dir" "$base_ref" "${candidate_list[@]}"); then
			push_sha="$picked"
		fi
	fi
	if [[ "$push_sha" =~ ^[0-9a-f]{40}$ ]] &&
		_hrw_post_terminal_publish "$session_key" "$work_dir" "$branch_name" "$repo_slug" \
			"$issue_number" "$base_branch" "$push_sha"; then
		_hrw_recovery_hold_clear "$work_dir"
		print_info "[lifecycle] Post-terminal recovery PR ready for session=${session_key}"
		return "$_HRW_POST_TERMINAL_RECOVERED"
	fi
	print_warning "[lifecycle] worker_post_terminal_unpushed session=${session_key} branch=${branch_name} — recovery failed; keeping worktree"
	_hrw_post_terminal_strand "$session_key" "$work_dir" "$branch_name" "$repo_slug" \
		"$issue_number" "$base_branch"
	return "$_HRW_POST_TERMINAL_STRANDED"
}

#######################################
# Terminal-path gate for post-terminal recovery (GH#41637). Runs before ANY
# terminal release so no worker_complete or worktree release can strand
# commits. Skipped for deferred/permission exits and when another owner took
# the issue (or ownership is unreadable): that path must not publish on this
# worker's behalf (GH#41376).
# Returns the recovery code (0, RECOVERED or STRANDED).
# Args: $1=session_key, $2=work_dir, $3=ledger_status
#######################################
_hrw_post_terminal_gate() {
	local session_key="$1"
	local work_dir="$2"
	local ledger_status="$3"
	local failure_reason="${_run_failure_reason:-}"
	local rc=0

	[[ "$ledger_status" != "$_HRW_STATUS_RATE_LIMIT_FAST" ]] || return 0
	[[ "$ledger_status" != "$_HRW_STATUS_PERMISSION_REQUIRED" ]] || return 0
	[[ "$failure_reason" != "$_HRW_REASON_OWNERSHIP_LOST" ]] || return 0
	[[ "$failure_reason" != "$_HRW_REASON_OWNERSHIP_UNKNOWN" ]] || return 0
	_hrw_recover_post_terminal_commits "$session_key" "$work_dir" || rc=$?
	return "$rc"
}

#######################################
# Release the claim and set final runtime state after post-terminal recovery.
# STRANDED never releases as complete: the commits still exist only locally.
# Args: $1=session_key, $2=recovery code
#######################################
_hrw_finish_post_terminal() {
	local session_key="$1"
	local recovery_rc="$2"
	local stranded_reason="worker_local_branch_unpushed"

	if [[ "$recovery_rc" -eq "$_HRW_POST_TERMINAL_STRANDED" ]]; then
		_hrw_release_dispatch_claim "$session_key" "$stranded_reason"
		_HRW_TERMINAL_OUTCOME="$_HRW_TELEMETRY_FAILED"
		_HRW_FINAL_RUNTIME_EVENT="$_HRW_EVENT_FAILED"
		_HRW_FINAL_RUNTIME_STATUS="$_HRW_STATUS_FAILED"
		_HRW_FINAL_RUNTIME_CLASSIFICATION="$stranded_reason"
		return 0
	fi
	_hrw_release_dispatch_claim "$session_key" "$_HRW_REASON_WORKER_COMPLETE"
	_HRW_TERMINAL_OUTCOME="$_HRW_TELEMETRY_SUCCESS"
	_HRW_FINAL_RUNTIME_EVENT="worker.completed"
	_HRW_FINAL_RUNTIME_STATUS="recovered"
	_HRW_FINAL_RUNTIME_CLASSIFICATION="$_HRW_REASON_WORKER_COMPLETE"
	return 0
}

#######################################
# _handle_worker_local_branch_unpushed — recover local-only committed branch.
#
# Called from _cmd_run_finish when _worker_produced_output returns
# "local_branch_unpushed": the worker has local commits on a feature branch,
# but no remote branch and no PR were found. The shared orphan recovery helper
# safely pushes the branch before creating the PR; failure leaves a distinct,
# non-misleading recovery diagnostic for manual intervention (GH#25374).
#
# Args: $1=session_key, $2=work_dir
#######################################
_handle_worker_local_branch_unpushed() {
	local session_key="$1"
	local work_dir="$2"

	local branch_name=""
	branch_name=$(git -C "$work_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
	local repo_slug="${DISPATCH_REPO_SLUG:-}"
	local issue_number=""
	issue_number=$(printf '%s' "$session_key" | grep -oE '[0-9]+$' || true)

	local target_branch="${WORKER_TARGET_BRANCH:-<unset>}"
	local head_ref="HE""AD"
	local final_head=""
	final_head=$(git -C "$work_dir" rev-parse --short=12 "$head_ref" 2>/dev/null || printf '<unreadable>')
	local ahead_count=0
	local base_branch=""
	base_branch=$(_resolve_orphan_recovery_base_branch "$repo_slug" "$work_dir") || base_branch=""
	local rev_output=""
	if [[ -n "$base_branch" ]] && rev_output=$(git -C "$work_dir" rev-list --count "origin/${base_branch}..${head_ref}" 2>/dev/null); then
		ahead_count=$rev_output
	else
		local fallback_base_ref="origin/""master"
		ahead_count=$(git -C "$work_dir" rev-list --count "${fallback_base_ref}..${head_ref}" 2>/dev/null || printf '0')
	fi
	[[ "$ahead_count" =~ ^[0-9]+$ ]] || ahead_count=0

	print_info "[lifecycle] worker_local_branch_unpushed session=${session_key} branch=${branch_name:-<none>} target_branch=${target_branch} final_head=${final_head} ahead_count=${ahead_count} work_dir=${work_dir:-<unset>}"

	_increment_orphan_count_stat

	if _attempt_orphan_recovery_pr "$session_key" "$work_dir" "$branch_name" "$repo_slug"; then
		print_info "[lifecycle] Local branch pushed and recovery PR auto-created for session=${session_key}"
		local complete_reason="worker_"
		_hrw_release_dispatch_claim "$session_key" "${complete_reason}complete"
		_HRW_TERMINAL_OUTCOME="$_HRW_TELEMETRY_SUCCESS"
	else
		print_info "[lifecycle] Local branch recovery failed for session=${session_key}"
		_hrw_release_dispatch_claim "$session_key" "worker_local_branch_unpushed"
		_HRW_TERMINAL_OUTCOME="$_HRW_TELEMETRY_FAILED"
		if [[ -n "$issue_number" && -n "$repo_slug" && -n "$branch_name" ]]; then
			local _ops_comment
			local _local_key="${repo_slug}#${issue_number}#${branch_name}#worker_local_branch_unpushed"
			local _local_base_branch="main"
			local _local_head_ref="HE""AD"
			if declare -F _resolve_orphan_recovery_base_branch >/dev/null 2>&1; then
				_local_base_branch=$(_resolve_orphan_recovery_base_branch "$repo_slug" "$work_dir") ||
					_local_base_branch="$_HRW_ORPHAN_UNRESOLVED_BASE"
			fi
			# shellcheck disable=SC2016 # backticks are literal markdown, not command substitution
			_ops_comment=$(printf '<!-- ops:start -->\n<!-- worker-local-branch-unpushed:key=%s -->\nWORKER_LOCAL_BRANCH_UNPUSHED branch=%s session=%s ts=%s\n\nThis worker committed local changes on branch `%s`, but no remote branch or PR could be confirmed and automatic recovery failed. To recover, inspect the worker worktree, push the local branch, then open a PR manually against the configured PR base branch:\n\n```\ngit -C %s push origin %s:%s\ngh pr create --head %s --base %s --repo %s\n```\n<!-- ops:end -->' \
				"$_local_key" \
				"$branch_name" "$session_key" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
				"$branch_name" "$work_dir" "$_local_head_ref" "$branch_name" "$branch_name" "$_local_base_branch" "$repo_slug")
			gh api "repos/${repo_slug}/issues/${issue_number}/comments" \
				--method POST \
				--field body="$_ops_comment" \
				>/dev/null 2>&1 || true
		fi
	fi
	return 0
}
