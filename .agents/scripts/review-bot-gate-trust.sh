#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Review Bot Gate -- Trusted Account TODO Evidence
# =============================================================================
# Live-evidence checks for trusted account issue-sync and pulse TODO handoff PRs.
# Functions moved verbatim from review-bot-gate-helper.sh (GH#37011).
#
# Usage: source "${_RBG_SCRIPT_DIR}/review-bot-gate-trust.sh"
#
# Dependencies: constants and sibling functions defined by review-bot-gate-helper.sh
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_RBG_TRUST_LIB_LOADED:-}" ]] && return 0
_RBG_TRUST_LIB_LOADED=1

_RBG_TRUST_TODO_FILE="TODO.md"
_RBG_TRUST_MODIFIED="modified"

_rbg_pr_files_endpoint() {
	local repo="$1" pr_number="$2"
	printf 'repos/%s/pulls/%s/files?per_page=100\n' "$repo" "$pr_number"
	return 0
}

_rbg_account_todo_only_live_evidence() {
	local pr_number="$1"
	local repo="$2"
	local pr_metadata_json="$3"
	local allow_added_briefs="${4:-0}"
	local author_login=""
	local permission=""
	local changed_files=""

	author_login=$(jq -r '.user.login // empty' <<<"$pr_metadata_json" 2>/dev/null) || return 1
	[[ "$author_login" =~ ^[A-Za-z0-9-]+$ ]] || return 1

	permission=$(gh api "repos/${repo}/collaborators/${author_login}/permission" \
		--jq '.permission // empty') || return 2
	case "$permission" in
	admin | maintain | write) ;;
	*) return 1 ;;
	esac

	if [[ "$allow_added_briefs" == "1" ]]; then
		#aidevops:trust-boundary -- GH#34149: TODO.md must change, and every
		# other file must be a newly added brief capture under todo/tasks/.
		changed_files=$(gh api --paginate "$(_rbg_pr_files_endpoint "$repo" "$pr_number")" \
			--jq '.[] | [.filename, .status] | @tsv') || return 2
		_rbg_todo_with_added_briefs_only "$changed_files" || return 1
		return 0
	fi
	changed_files=$(gh api --paginate "$(_rbg_pr_files_endpoint "$repo" "$pr_number")" \
		--jq '.[].filename') || return 2
	[[ "$changed_files" == "$_RBG_TRUST_TODO_FILE" ]] || return 1
	return 0
}

# Input: "<filename>\t<status>" lines. Exactly one TODO.md modification plus
# zero or more added todo/tasks/tNNN-brief.md files; anything else fails.
_rbg_todo_with_added_briefs_only() {
	local changed_files="$1"
	local filename="" status="" todo_seen=0
	[[ -n "$changed_files" ]] || return 1
	while IFS=$'\t' read -r filename status; do
		if [[ "$filename" == "$_RBG_TRUST_TODO_FILE" && "$status" == "$_RBG_TRUST_MODIFIED" && "$todo_seen" -eq 0 ]]; then
			todo_seen=1
			continue
		fi
		[[ "$status" == "added" && "$filename" =~ ^todo/tasks/t[0-9]+(\.[0-9]+)*-brief\.md$ ]] || return 1
	done <<<"$changed_files"
	[[ "$todo_seen" -eq 1 ]] || return 1
	return 0
}

_rbg_is_trusted_account_issue_sync_pr() {
	local pr_number="$1"
	local repo="$2"
	local pr_metadata_json="$3"
	local expected_head_sha="$4"
	local evidence_rc=0

	_rbg_is_account_issue_sync_pr_metadata "$repo" "$pr_metadata_json" "$expected_head_sha" || return 1
	_rbg_account_todo_only_live_evidence "$pr_number" "$repo" "$pr_metadata_json" || evidence_rc=$?
	return "$evidence_rc"
}

# GH#41658: fetch one file at a commit into $4 (raw bytes). Absent -> empty file
# only when $5 is "optional"; any other failure returns 2.
_rbg_archive_fetch_file() {
	local repo="$1" sha="$2" path="$3" out_file="$4"
	gh api -H "Accept: application/vnd.github.raw" "repos/${repo}/contents/${path}?ref=${sha}" >"$out_file" || return 2
	return 0
}

# Live evidence for a Pulse TODO archive handoff: the author must hold write
# permission, the changed files must be TODO.md, todo/done archives and removed
# todo/tasks briefs only, and todo-archive-helper.sh verify-diff must prove the
# change moves TODO.md rows into archives without any other edit. Returns 0
# trusted, 1 untrusted, 2 API failure.
_rbg_pulse_todo_archive_live_evidence() {
	local pr_number="$1" repo="$2" pr_metadata_json="$3" head_sha="$4"
	local author_login="" permission="" files="" filename="" status="" todo_seen=0
	local base_sha="" work="" path="" rc=0 helper="${_RBG_SCRIPT_DIR}/todo-archive-helper.sh"

	[[ -f "$helper" ]] || return 1
	author_login=$(jq -r '.user.login // empty' <<<"$pr_metadata_json" 2>/dev/null) || return 1
	[[ "$author_login" =~ ^[A-Za-z0-9-]+$ ]] || return 1
	permission=$(gh api "repos/${repo}/collaborators/${author_login}/permission" \
		--jq '.permission // empty') || return 2
	case "$permission" in
	admin | maintain | write) ;;
	*) return 1 ;;
	esac
	files=$(gh api --paginate "$(_rbg_pr_files_endpoint "$repo" "$pr_number")" \
		--jq '.[] | [.filename, .status] | @tsv') || return 2
	[[ -n "$files" ]] || return 1
	base_sha=$(gh api "repos/${repo}/compare/$(jq -r '.base.sha // empty' <<<"$pr_metadata_json")...${head_sha}" \
		--jq '.merge_base_commit.sha // empty') || return 2
	[[ "$base_sha" =~ ^[0-9a-f]{40}$ ]] || return 2
	work=$(mktemp -d "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/rbg-archive.XXXXXX") || return 2
	mkdir -p "${work}/base/done" "${work}/head/done" || { rm -rf "$work"; return 2; }
	: >"${work}/deleted.txt"
	#aidevops:trust-boundary -- GH#41658: only TODO.md edits, todo/done archive
	# additions or appends, and todo/tasks brief deletions can be fetched here;
	# todo-archive-helper.sh then proves the rows are conserved.
	while IFS=$'\t' read -r filename status; do
		if [[ "$filename" == "$_RBG_TRUST_TODO_FILE" && "$status" == "$_RBG_TRUST_MODIFIED" && "$todo_seen" -eq 0 ]]; then
			todo_seen=1
			_rbg_archive_fetch_file "$repo" "$base_sha" "$filename" "${work}/base/TODO.md" || rc=$?
			[[ "$rc" -ne 0 ]] || _rbg_archive_fetch_file "$repo" "$head_sha" "$filename" "${work}/head/TODO.md" || rc=$?
		elif [[ "$filename" =~ ^todo/done/((20[0-9]{2}-[0-9]{2})|undated)\.md$ && ( "$status" == "added" || "$status" == "$_RBG_TRUST_MODIFIED" ) ]]; then
			path="${filename#todo/done/}"
			if [[ "$status" == "$_RBG_TRUST_MODIFIED" ]]; then
				_rbg_archive_fetch_file "$repo" "$base_sha" "$filename" "${work}/base/done/${path}" || rc=$?
			fi
			[[ "$rc" -ne 0 ]] || _rbg_archive_fetch_file "$repo" "$head_sha" "$filename" "${work}/head/done/${path}" || rc=$?
		elif [[ "$filename" =~ ^todo/tasks/t[0-9]+(\.[0-9]+)*-brief\.md$ && "$status" == "removed" ]]; then
			printf '%s\n' "$filename" >>"${work}/deleted.txt"
		else
			rm -rf "$work"
			return 1
		fi
		[[ "$rc" -eq 0 ]] || { rm -rf "$work"; return 2; }
	done <<<"$files"
	if [[ "$todo_seen" -ne 1 ]]; then
		rm -rf "$work"
		return 1
	fi
	bash "$helper" verify-diff --dir "$work" >/dev/null 2>&1 || rc=1
	rm -rf "$work"
	return "$rc"
}

_rbg_is_trusted_pulse_todo_archive_pr() {
	local pr_number="$1"
	local repo="$2"
	local pr_metadata_json="$3"
	local expected_head_sha="$4"
	local evidence_rc=0

	_rbg_is_pulse_todo_archive_pr_metadata "$repo" "$pr_metadata_json" "$expected_head_sha" || return 1
	_rbg_pulse_todo_archive_live_evidence "$pr_number" "$repo" "$pr_metadata_json" "$expected_head_sha" || evidence_rc=$?
	return "$evidence_rc"
}

_rbg_is_trusted_pulse_todo_handoff_pr() {
	local pr_number="$1"
	local repo="$2"
	local pr_metadata_json="$3"
	local expected_head_sha="$4"
	local evidence_rc=0

	_rbg_is_pulse_todo_handoff_pr_metadata "$repo" "$pr_metadata_json" "$expected_head_sha" || return 1
	_rbg_account_todo_only_live_evidence "$pr_number" "$repo" "$pr_metadata_json" 1 || evidence_rc=$?
	return "$evidence_rc"
}
