#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-merge-issue-closeout.sh — Linked-issue and partial-parent closeout
#
# Sourced by pulse-merge.sh (GH#21426). Functions resolve dependencies lazily
# through that orchestrator: _pm_issue_api, _extract_linked_issue, GitHub wrappers,
# dispatch-label cleanup, phase filing, and worker lifecycle helpers.
# _pm_close_primary_linked_issue also uses the caller's dynamically scoped
# pr_labels, _parent_task_guard, and _linked_labels; keep that calling contract.
# This library only defines functions and never performs closeout at source time.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard — preserve definitions when sourced more than once.
[[ -n "${_PULSE_MERGE_ISSUE_CLOSEOUT_LOADED:-}" ]] && return 0
_PULSE_MERGE_ISSUE_CLOSEOUT_LOADED=1

#######################################
# Resolve the original issue behind a superseded PR reference.
#
# When PR B resolves PR A, GitHub treats PR A as an issue number. The normal
# linked-issue extractor therefore returns PR A's number, not the issue that PR A
# originally resolved. If PR A is actually a pull request, inspect PR A and return
# its own linked issue so deterministic merge can close the original task too.
#
# Args: $1=merged_pr_number, $2=repo_slug, $3=candidate_issue_number
# Stdout: original issue number, or empty when candidate is not a PR chain
# Returns: 0 always
#######################################
_pm_resolve_superseded_original_issue() {
	local merged_pr_number="$1" repo_slug="$2" candidate_issue="$3"
	local original_issue

	[[ -z "$candidate_issue" ]] && return 0
	if ! gh api "repos/${repo_slug}/pulls/${candidate_issue}" >/dev/null 2>&1; then
		return 0
	fi

	original_issue=$(_extract_linked_issue "$candidate_issue" "$repo_slug" 2>/dev/null) || original_issue=""
	if [[ -z "$original_issue" || "$original_issue" == "$candidate_issue" || "$original_issue" == "$merged_pr_number" ]]; then
		return 0
	fi

	printf '%s' "$original_issue"
	return 0
}

_pm_pr_body_is_todo_projection() {
	local body="$1"
	case "$body" in
	*"<!-- aidevops:planning-publication:v1 "* | *"<!-- aidevops:issue-sync-todo-pr -->"* | *"<!-- aidevops:pulse-todo-handoff id="* | *"<!-- aidevops:pulse-todo-archive id="*) return 0 ;;
	esac
	return 1
}

#######################################
# Extract a non-closing parent/umbrella reference from a PR body.
#
# TODO-projection PRs reference tasks with `For #NNN` / `Ref #NNN` only for
# audit linkage; they deliver no task scope, so they never produce a partial
# closeout: planning publication (shared-todo-commit.sh, GH#36230), issue-sync
# TODO publication (issue-sync-git-push-helper.sh) and pulse TODO handoff
# (pulse-todo-publication.sh) (GH#36299). A forged marker only suppresses a
# comment, so marker-only matching is safe.
#
# Args: $1=pr_number, $2=repo_slug
# Stdout: issue number from the first `For #NNN` / `Ref #NNN` reference
# Returns: 0 always
#######################################
_pm_extract_partial_parent_reference() {
	local pr_number="$1"
	local repo_slug="$2"
	local pr_body="" parent_issue="" refs=""

	pr_body=$(gh_pr_view "$pr_number" --repo "$repo_slug" --json body --jq '.body // empty' 2>/dev/null) || pr_body=""
	_pm_pr_body_is_todo_projection "$pr_body" && return 0
	# Capture, then take the first line without an early-exit reader (GH#36235).
	refs=$(grep -ioE -- '(^|[[:space:]])(for|ref)[[:space:]]+#[0-9]+' <<<"$pr_body") || refs=""
	parent_issue="${refs%%$'\n'*}"
	parent_issue="${parent_issue##*#}"
	printf '%s' "$parent_issue"
	return 0
}

#######################################
# Decide whether an issue is broad enough to require partial closeout hygiene.
#
# Args: $1=issue body, $2=comma-separated label names
# Returns: 0=broad parent/umbrella issue, 1=normal leaf issue
#######################################
_pm_issue_needs_partial_closeout() {
	local issue_body="$1"
	local issue_labels="$2"
	local checklist_count

	if [[ ",${issue_labels}," == *"${_PM_PARENT_TASK_LABEL_NEEDLE}"* ]]; then
		return 0
	fi

	if grep -qiE -- '\b(parent|umbrella|roadmap|lifecycle|incident|acceptance criteria)\b' <<<"$issue_body"; then
		return 0
	fi

	checklist_count=$(printf '%s' "$issue_body" | grep -cE '^[[:space:]]*[-*+][[:space:]]*\[[ xX]\]' || true)
	[[ "$checklist_count" =~ ^[0-9]+$ ]] || checklist_count=0
	if [[ "$checklist_count" -ge 2 ]]; then
		return 0
	fi

	return 1
}

#######################################
# Extract unchecked acceptance criteria as a Markdown bullet list.
#
# Args: $1=issue body
# Stdout: bullet list (or a conservative fallback)
# Returns: 0 always
#######################################
_pm_unmet_acceptance_criteria() {
	local issue_body="$1"
	local criteria

	criteria=$(sed -nE 's/^[[:space:]]*[-*+][[:space:]]*\[[[:space:]]\][[:space:]]*/- /p' <<<"$issue_body") || criteria=""
	criteria=$(sed -n '1,20p' <<<"$criteria") || criteria=""
	if [[ -z "$criteria" ]]; then
		criteria="- Review the parent issue acceptance criteria and file worker-ready child issues for remaining scope."
	fi
	printf '%s' "$criteria"
	return 0
}

#######################################
# Verify whether a comment author holds repository write authority.
#
# #aidevops:trust-boundary — trust OWNER/MEMBER/COLLABORATOR directly. Under
# GitHub App installation tokens, private-organization members report
# author_association=CONTRIBUTOR (GH#24958); verify write/maintain/admin
# permission via _is_collaborator_author (or collaborators/<author>/permission)
# and fail closed for external contributors or lookup errors.
#
# Args: $1=author_association, $2=author login, $3=repo slug (optional)
# Returns: 0=trusted write collaborator, 1=untrusted or unverifiable
#######################################
_pm_comment_author_trusted() {
	local assoc="$1" author="$2" repo_slug="${3:-}"
	case "$assoc" in
	OWNER | MEMBER | COLLABORATOR) return 0 ;;
	esac
	[[ -n "$author" && -n "$repo_slug" ]] || return 1
	[[ "$author" =~ ^[A-Za-z0-9-]+$ ]] || return 1
	if declare -F _is_collaborator_author >/dev/null 2>&1; then
		if _is_collaborator_author "$author" "$repo_slug"; then
			return 0
		fi
		return 1
	fi
	local perm=""
	if declare -F _gh_with_timeout >/dev/null 2>&1; then
		perm=$(_gh_with_timeout read gh api "repos/${repo_slug}/collaborators/${author}/permission" --jq '.permission' 2>/dev/null) || return 1
	else
		perm=$(gh api "repos/${repo_slug}/collaborators/${author}/permission" --jq '.permission' 2>/dev/null) || return 1
	fi
	case "$perm" in
	admin | maintain | write) return 0 ;;
	esac
	return 1
}

#######################################
# Detect a trusted worker completion declaration for a merged For/Ref PR.
#
# A worker can finish a phase completely yet open its PR with non-closing
# `For #N`. A partial-parent closeout would then ask for child issues covering
# non-existent remaining scope and feed consolidation (GH#38971). The
# declaration is a trusted comment naming this PR with "Resolves this issue".
# An explicit non-"none" `Unfinished rows:` ledger entry in the merge summary
# or the comment vetoes the declaration.
#
# Args: $1=pr_number, $2=comments JSON array, $3=merge_summary, $4=repo_slug (optional)
# Returns: 0=completion declared, 1=otherwise
#######################################
_pm_worker_declared_completion() {
	local pr_number="$1"
	local comments_json="$2"
	local merge_summary="${3:-}"
	local repo_slug="${4:-}"
	local unfinished_re='unfinished rows:[[:space:]]*[*_]*[[:space:]]*[^[:space:]n*_]'
	local candidate_lines="" assoc="" author=""

	if grep -iE -- "$unfinished_re" <<<"$merge_summary" >/dev/null 2>&1; then
		return 1
	fi
	candidate_lines=$(printf '%s' "$comments_json" | jq -r --arg pr "#${pr_number}" --arg re "$unfinished_re" '
		.[]?
		| (.body // "") as $b
		| select(($b | test("resolves this issue"; "i"))
		  and ($b | contains($pr))
		  and (($b | test($re; "i")) | not))
		| "\(.author_association // "")\u001f\(.user.login // "")"
	' 2>/dev/null) || candidate_lines=""
	while IFS=$'\x1f' read -r assoc author; do
		[[ -z "$assoc" && -z "$author" ]] && continue
		if _pm_comment_author_trusted "$assoc" "$author" "$repo_slug"; then
			return 0
		fi
	done <<<"$candidate_lines"
	return 1
}

#######################################
# Fetch and flatten all pages of issue comments for closeout/dedup checks.
#
# Fails closed (returns 1) when the API request or JSON flattening fails so
# callers never mistake a transient read error for an empty thread and bypass
# deduplication or duplicate a rolling closeout comment.
#
# Args: $1=issue_api (e.g. repos/owner/repo/issues/123)
# Stdout: flattened JSON array of comment objects
# Returns: 0 on verified JSON array, 1 otherwise
#######################################
_pm_fetch_issue_comments_json() {
	local issue_api="$1"
	local raw_pages="" flattened=""

	if declare -F _gh_with_timeout >/dev/null 2>&1; then
		raw_pages=$(_gh_with_timeout read gh api "${issue_api}/comments?per_page=100" --paginate --slurp 2>/dev/null) || return 1
	else
		raw_pages=$(gh api "${issue_api}/comments?per_page=100" --paginate --slurp 2>/dev/null) || return 1
	fi
	[[ -n "$raw_pages" ]] || return 1

	flattened=$(printf '%s' "$raw_pages" | jq -cs 'flatten' 2>/dev/null) || return 1
	[[ "${flattened:0:1}" == "[" ]] || return 1
	printf '%s' "$flattened"
	return 0
}

#######################################
# Extract a compact one-line summary for rolling partial closeout entries,
# skipping bare issue-reference lines (`For #N`, `Ref #N`), headings, and rules.
#
# Args: $1=delivered_body, $2=pr_number
# Stdout: single-line summary capped at 220 characters
# Returns: 0 always
#######################################
_pm_compact_delivery_line() {
	local delivered_body="$1" pr_number="$2"
	local compact_line=""

	compact_line=$(printf '%s' "$delivered_body" | awk '
		{
			gsub(/^[[:space:]]+|[[:space:]]+$/, "")
			if ($0 == "" || $0 ~ /^<!--/ || $0 ~ /^#/ || $0 ~ /^---+$/) next
			if (tolower($0) ~ /^(for|ref|fixes|closes|resolves|part of)[[:space:]]+#[0-9]+([[:space:].,;:-]*)$/) next
			sub(/^[-*+][[:space:]]+/, "")
			if (length($0) > 220) $0 = substr($0, 1, 217) "..."
			print
			exit
		}')
	[[ -n "$compact_line" ]] || compact_line="Merged partial delivery PR #${pr_number}."
	printf '%s' "$compact_line"
	return 0
}

#######################################
# Post partial parent/umbrella closeout when a For/Ref PR merges.
#
# Non-closing references intentionally do not flow through the normal linked
# issue close path. This helper keeps the parent open but leaves an explicit
# closeout trail naming delivered work and follow-ups so broad parents are not
# left ambiguous after a leaf PR merge (GH#23937).
#
# Args: $1=pr_number, $2=repo_slug, $3=merge_summary, $4=linked_issue (optional)
# Returns: 0 always (best-effort post-merge hygiene)
#######################################
_pm_handle_partial_parent_closeout() {
	local pr_number="$1"
	local repo_slug="$2"
	local merge_summary="$3"
	local linked_issue="${4:-}"
	local parent_issue="" issue_api="" issue_json="" issue_body="" issue_labels="" issue_state="" dedup_count="" followups="" delivered_body=""

	parent_issue=$(_pm_extract_partial_parent_reference "$pr_number" "$repo_slug") || parent_issue=""
	[[ -n "$parent_issue" ]] || return 0
	[[ "$parent_issue" != "$linked_issue" ]] || return 0

	issue_api=$(_pm_issue_api "$repo_slug" "$parent_issue")
	issue_json=$(gh api "$issue_api" 2>/dev/null) || issue_json=""
	if [[ -z "$issue_json" ]]; then
		return 0
	fi
	local _RS=$'\x1e'
	IFS="$_RS" read -r -d '' issue_body issue_labels issue_state < <(
		printf '%s' "$issue_json" | jq -j --arg rs "$_RS" \
			'(.body // ""), $rs, ([.labels[]?.name] | join(",")), $rs, (.state // ""), "\u0000"'
	) || true

	# The comment asserts the parent remains open; a closed issue has no
	# remaining scope to describe (GH#36299).
	if [[ "$issue_state" == "closed" ]]; then
		return 0
	fi

	if ! _pm_issue_needs_partial_closeout "$issue_body" "$issue_labels"; then
		return 0
	fi

	local comments_json=""
	if ! comments_json=$(_pm_fetch_issue_comments_json "$issue_api"); then
		echo "[pulse-wrapper] Deterministic merge: skipped partial parent closeout on #${parent_issue} for PR #${pr_number} — could not read issue comments" >>"$LOGFILE"
		return 0
	fi

	dedup_count=$(printf '%s' "$comments_json" |
		jq --arg marker "PARTIAL_PARENT_CLOSEOUT:PR#${pr_number}" '[.[]? | select((.body // "") | contains($marker))] | length' 2>/dev/null) || dedup_count=0
	[[ "$dedup_count" =~ ^[0-9]+$ ]] || dedup_count=0
	if [[ "$dedup_count" -gt 0 ]]; then
		echo "[pulse-wrapper] Deterministic merge: skipped duplicate partial parent closeout on #${parent_issue} for PR #${pr_number} (GH#23937)" >>"$LOGFILE"
		return 0
	fi

	if _pm_worker_declared_completion "$pr_number" "$comments_json" "$merge_summary" "$repo_slug"; then
		# Completion check instead of a partial closeout: no follow-up scope
		# list, so no needless consolidation (GH#38971).
		gh_issue_comment "$parent_issue" --repo "$repo_slug" --body "<!-- COMPLETION_CHECK:PR#${pr_number} -->
## Completion Check

PR #${pr_number} merged with a non-closing \`For\`/\`Ref\` reference, but the worker's completion comment declares this issue resolved. Verify the acceptance criteria against the merged PR and close this issue as completed; no follow-up child issues are expected." 2>/dev/null || true
		echo "[pulse-wrapper] Deterministic merge: completion declared on #${parent_issue} for PR #${pr_number}; posted completion check instead of partial closeout (GH#38971)" >>"$LOGFILE"
		return 0
	fi

	followups=$(_pm_unmet_acceptance_criteria "$issue_body")
	delivered_body="${merge_summary:-PR #${pr_number} merged as a leaf delivery.}"

	# GH#43141: Multi-session partial-delivery / session-cap-split issues merge
	# dozens of leaf PRs; update a single rolling closeout comment in place so
	# threads do not bloat into hundreds of 3 KB boilerplate comments while still
	# keeping every PARTIAL_PARENT_CLOSEOUT:PR#N marker for cost/stale scanners.
	if [[ "$issue_body" == *"<!-- aidevops:completion-contract:partial-delivery/v1 -->"* ||
		"$issue_body" == *"<!-- aidevops:recovery-policy:session_cap_split:"* ]]; then
		_pm_upsert_rolling_partial_closeout "$parent_issue" "$repo_slug" "$pr_number" "$delivered_body" "$comments_json"
		return 0
	fi

	local partial_comment
	partial_comment="<!-- PARTIAL_PARENT_CLOSEOUT:PR#${pr_number} -->
## Partial Parent Closeout

PR #${pr_number} merged against this broad parent using a non-closing \`For #${parent_issue}\` / \`Ref #${parent_issue}\` reference, so the parent remains open.

### Delivered

${delivered_body}

### Follow-ups still requiring closure or child issues

${followups}

### Closeout rule

Do not close this parent until the remaining acceptance criteria are covered by merged release evidence or an explicit maintainer/operator closeout decision is posted."

	gh_issue_comment "$parent_issue" --repo "$repo_slug" --body "$partial_comment" 2>/dev/null || true
	echo "[pulse-wrapper] Deterministic merge: posted partial parent closeout on issue #${parent_issue} for PR #${pr_number} (GH#23937)" >>"$LOGFILE"
	return 0
}

#######################################
# Select the newest trusted rolling partial-closeout comment (optionally
# restricted to one author login), outputting id, author, and body separated
# by ASCII RS (\x1e) and terminated by NUL.
#
# Walks candidate rolling comments newest-first so an untrusted newer forgery
# cannot shadow an older write-authorized rolling comment, and falls back to
# authenticated collaborator permission checks when GitHub App tokens report
# author_association=CONTRIBUTOR for private-organization members (GH#24958).
#
# Args: $1=comments_json, $2=repo_slug, $3=filter_login (optional)
# Stdout: "<id>\x1e<author>\x1e<body>\0" when found, empty otherwise
# Returns: 0 always
#######################################
_pm_select_rolling_closeout() {
	local comments_json="$1" repo_slug="$2" filter_login="${3:-}"
	local _RS=$'\x1e'
	local candidates="" cand_id="" cand_assoc="" cand_author="" matched_id=""

	candidates=$(printf '%s' "$comments_json" | jq -r --arg login "$filter_login" '
		[ .[]?
		  | select($login == "" or (.user.login // "") == $login)
		  | select((.body // "") | contains("<!-- PARTIAL_PARENT_CLOSEOUT:ROLLING -->")) ]
		| reverse[]
		| "\((.id // "") | tostring)\u001f\(.author_association // "")\u001f\(.user.login // "")"
	' 2>/dev/null) || candidates=""

	while IFS=$'\x1f' read -r cand_id cand_assoc cand_author; do
		[[ "$cand_id" =~ ^[0-9]+$ ]] || continue
		if _pm_comment_author_trusted "$cand_assoc" "$cand_author" "$repo_slug"; then
			matched_id="$cand_id"
			break
		fi
	done <<<"$candidates"

	[[ -n "$matched_id" ]] || return 0
	printf '%s' "$comments_json" | jq -j --arg rs "$_RS" --arg id "$matched_id" '
		[ .[]? | select(((.id // "") | tostring) == $id) ]
		| first // empty
		| ((.id // "") | tostring), $rs, (.user.login // ""), $rs, (.body // ""), "\u0000"
	' 2>/dev/null || true
	return 0
}

#######################################
# Upsert a compact rolling partial-parent closeout comment on multi-session
# partial-delivery / session-cap-split issues (GH#43141).
#######################################
_pm_upsert_rolling_partial_closeout() {
	local parent_issue="$1" repo_slug="$2" pr_number="$3" delivered_body="$4" comments_json="$5"
	local _RS=$'\x1e'
	local compact_line="" rolling_id="" rolling_author="" rolling_body="" updated_body=""
	compact_line=$(_pm_compact_delivery_line "$delivered_body" "$pr_number")
	local entry_line="- PR #${pr_number}: ${compact_line} <!-- PARTIAL_PARENT_CLOSEOUT:PR#${pr_number} -->"

	#aidevops:trust-boundary — only PATCH a rolling closeout comment authored
	# by a write-authorized collaborator; if cross-author PATCH fails, fall back
	# to the viewer's own rolling comment before creating a new one. Fail closed
	# when PATCH fails on an existing comment owned by the viewer (or viewer
	# identity cannot be confirmed) so transient errors never spawn duplicates.
	local _pm_attempt_idx=0 _pm_first_id="" _pm_first_author="" _pm_first_patch_attempted=0
	while [[ "$_pm_attempt_idx" -lt 2 ]]; do
		local _pm_filter_login=""
		if [[ "$_pm_attempt_idx" -eq 1 ]]; then
			[[ "$_pm_first_patch_attempted" -eq 1 ]] || break
			_pm_filter_login=$(gh api user --jq '.login' 2>/dev/null || true)
			if [[ -z "$_pm_filter_login" || -z "$_pm_first_author" || "$_pm_filter_login" == "$_pm_first_author" ]]; then
				echo "[pulse-wrapper] Deterministic merge: skipped rolling partial parent closeout on issue #${parent_issue} for PR #${pr_number} — PATCH of existing rolling comment ${_pm_first_id} failed" >>"$LOGFILE"
				return 0
			fi
		fi

		rolling_id=""
		rolling_author=""
		rolling_body=""
		IFS="$_RS" read -r -d '' rolling_id rolling_author rolling_body < <(
			_pm_select_rolling_closeout "$comments_json" "$repo_slug" "$_pm_filter_login"
		) || true

		if [[ "$_pm_attempt_idx" -eq 0 ]]; then
			_pm_first_id="$rolling_id"
			_pm_first_author="$rolling_author"
		elif [[ "$rolling_id" == "$_pm_first_id" ]]; then
			break
		fi

		if [[ "$rolling_id" =~ ^[0-9]+$ && -n "$rolling_body" && $((${#rolling_body} + ${#entry_line} + 16)) -lt 60000 ]]; then
			[[ "$_pm_attempt_idx" -eq 0 ]] && _pm_first_patch_attempted=1
			if [[ "$rolling_body" == *"### Closeout rule"* ]]; then
				local _pm_prefix="${rolling_body%%### Closeout rule*}"
				while [[ "$_pm_prefix" == *$'\n' || "$_pm_prefix" == *$'\r' ]]; do
					_pm_prefix="${_pm_prefix%?}"
				done
				updated_body="${_pm_prefix}
${entry_line}

### Closeout rule${rolling_body#*### Closeout rule}"
			else
				updated_body="${rolling_body}
${entry_line}"
			fi
			local patch_ok=0
			if declare -F _gh_with_timeout >/dev/null 2>&1; then
				_gh_with_timeout write gh api "repos/${repo_slug}/issues/comments/${rolling_id}" --method PATCH --raw-field body="$updated_body" >/dev/null 2>&1 && patch_ok=1
			else
				gh api "repos/${repo_slug}/issues/comments/${rolling_id}" --method PATCH --raw-field body="$updated_body" >/dev/null 2>&1 && patch_ok=1
			fi
			if [[ "$patch_ok" -eq 1 ]]; then
				echo "[pulse-wrapper] Deterministic merge: updated rolling partial parent closeout comment ${rolling_id} on issue #${parent_issue} for PR #${pr_number} (GH#43141)" >>"$LOGFILE"
				return 0
			fi
			if [[ "$_pm_attempt_idx" -eq 1 ]]; then
				echo "[pulse-wrapper] Deterministic merge: skipped rolling partial parent closeout on issue #${parent_issue} for PR #${pr_number} — PATCH of viewer rolling comment ${rolling_id} failed" >>"$LOGFILE"
				return 0
			fi
		fi
		_pm_attempt_idx=$((_pm_attempt_idx + 1))
	done

	local rolling_comment
	rolling_comment="<!-- PARTIAL_PARENT_CLOSEOUT:ROLLING -->
## Partial Parent Closeout (Rolling Delivery Log)

Multi-session partial PRs merged against this issue using non-closing \`For #${parent_issue}\` / \`Ref #${parent_issue}\` references; the issue remains open until the ledger is complete.

### Delivered PRs

${entry_line}

### Closeout rule

Do not close this parent until the remaining acceptance criteria are covered by merged release evidence or an explicit maintainer/operator closeout decision is posted."

	gh_issue_comment "$parent_issue" --repo "$repo_slug" --body "$rolling_comment" 2>/dev/null || true
	echo "[pulse-wrapper] Deterministic merge: created rolling partial parent closeout on issue #${parent_issue} for PR #${pr_number} (GH#43141)" >>"$LOGFILE"
	return 0
}

_pm_close_primary_linked_issue() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local closing_comment="$4"
	local labels_supplied="$5"

		# t2099 / GH#19032: parent-task close guard. Parent roadmap issues must
		# stay open until ALL phase children merge (t2046). The PR-body keyword
		# guard prevents workers from writing Closes/Resolves/Fixes against a
		# parent, and they instead use "For #NNN" / "Ref #NNN". Keep this
		# independent metadata guard as defence in depth in case a parent PR body
		# accidentally contains a native closing clause.
		#
		# Behaviour:
		#   - Still post the closing comment (it doubles as a phase-merged
		#     status update on the parent).
		#   - SKIP the `gh issue close` call.
		#   - SKIP fast_fail_reset and unlock (both tied to closing).
		_parent_task_guard=0
		local _pm_li_api
		_pm_li_api=$(_pm_issue_api "$repo_slug" "$linked_issue")
		_linked_labels=$(gh api "${_pm_li_api}" \
			--jq '[.labels[].name] | join(",")' 2>/dev/null) || _linked_labels=""
		if [[ ",${_linked_labels}," == *"${_PM_PARENT_TASK_LABEL_NEEDLE}"* ]]; then
			_parent_task_guard=1
			echo "[pulse-wrapper] Deterministic merge: skipping close of parent-task issue #${linked_issue} (PR #${pr_number} is a phase child; parent stays open until all phases merge) — t2099/GH#19032" >>"$LOGFILE"
		fi

		# Dedup guard: skip if closing comment for this PR already exists (GH#18098, GH#43141).
		local _dedup_count
		_dedup_count=$(gh api "${_pm_li_api}/comments?per_page=100" --paginate --slurp \
			2>/dev/null | jq -s --arg prnum "PR #${pr_number}" \
			'[flatten[] | select((.body? // "") | contains($prnum))] | length' 2>/dev/null) || _dedup_count=0
		[[ "$_dedup_count" =~ ^[0-9]+$ ]] || _dedup_count=0
		if [[ "$_dedup_count" -gt 0 ]]; then
			echo "[pulse-wrapper] Deterministic merge: skipped duplicate closing comment on #${linked_issue} — PR #${pr_number} already referenced in existing comment (GH#18098)" >>"$LOGFILE"
		else
			gh_issue_comment "$linked_issue" --repo "$repo_slug" \
				--body "$closing_comment" 2>/dev/null || true
		fi

		if [[ "$_parent_task_guard" -eq 0 ]]; then
			if [[ "$labels_supplied" -eq 0 ]]; then
				pr_labels=$(gh_pr_view "$pr_number" --repo "$repo_slug" \
					--json labels --jq '[.labels[].name] | join(",")' 2>/dev/null) || pr_labels=""
			fi
			local _solved_actor=""
			_solved_actor=$(solved_actor_from_pr_labels "$pr_labels") || _solved_actor=""
			[[ -n "$_solved_actor" ]] && set_solved_label "$linked_issue" "$repo_slug" "$_solved_actor" || true
			clear_terminal_issue_dispatch_labels "$linked_issue" "$repo_slug" "post-merge-pr-${pr_number}" || true
			if _gh_with_timeout write gh issue close "$linked_issue" --repo "$repo_slug" 2>/dev/null; then
				# Closing is not a status transition in GitHub's label model. Converge
				# explicitly so a merged issue cannot remain dashboard-visible as
				# available, queued, claimed, in-progress, or in-review.
				set_issue_status "$linked_issue" "$repo_slug" "done" || true
				reconcile_dependants_after_verified_closure "$repo_slug" "$linked_issue" || true
			fi
			# Reset fast-fail counter now that the issue is resolved (GH#2076)
			fast_fail_reset "$linked_issue" "$repo_slug" || true
			# t1934: Unlock the issue (locked at dispatch time)
			unlock_issue_after_worker "$linked_issue" "$repo_slug"
		fi
	return 0
}

_pm_close_superseded_original_issue() {
	local pr_number="$1"
	local repo_slug="$2"
	local linked_issue="$3"
	local closing_comment="$4"
	local _superseded_original_issue
	_superseded_original_issue=$(_pm_resolve_superseded_original_issue \
		"$pr_number" "$repo_slug" "$linked_issue") || _superseded_original_issue=""
	if [[ -n "$_superseded_original_issue" ]]; then
			local _sup_api _sup_labels _sup_parent_guard=0 _sup_dedup_count
			_sup_api=$(_pm_issue_api "$repo_slug" "$_superseded_original_issue")
			_sup_labels=$(gh api "${_sup_api}" \
				--jq '[.labels[].name] | join(",")' 2>/dev/null) || _sup_labels=""
			if [[ ",${_sup_labels}," == *"${_PM_PARENT_TASK_LABEL_NEEDLE}"* ]]; then
				_sup_parent_guard=1
				echo "[pulse-wrapper] Deterministic merge: skipping close of parent-task original issue #${_superseded_original_issue} via superseded PR #${linked_issue} (merged PR #${pr_number}) — GH#22964" >>"$LOGFILE"
			fi

			_sup_dedup_count=$(gh api "${_sup_api}/comments?per_page=100" --paginate --slurp \
				2>/dev/null | jq -s --arg prnum "PR #${pr_number}" \
				'[flatten[] | select((.body? // "") | contains($prnum))] | length' 2>/dev/null) || _sup_dedup_count=0
			[[ "$_sup_dedup_count" =~ ^[0-9]+$ ]] || _sup_dedup_count=0
			if [[ "$_sup_dedup_count" -gt 0 ]]; then
				echo "[pulse-wrapper] Deterministic merge: skipped duplicate closing comment on original issue #${_superseded_original_issue} via superseded PR #${linked_issue} — PR #${pr_number} already referenced (GH#22964)" >>"$LOGFILE"
			else
				gh_issue_comment "$_superseded_original_issue" --repo "$repo_slug" \
					--body "$closing_comment" 2>/dev/null || true
			fi

			if [[ "$_sup_parent_guard" -eq 0 ]]; then
				local _sup_solved_actor=""
				_sup_solved_actor=$(solved_actor_from_pr_labels "$pr_labels") || _sup_solved_actor=""
				[[ -n "$_sup_solved_actor" ]] && set_solved_label "$_superseded_original_issue" "$repo_slug" "$_sup_solved_actor" || true
				clear_terminal_issue_dispatch_labels "$_superseded_original_issue" "$repo_slug" "post-merge-superseded-pr-${pr_number}" || true
				if _gh_with_timeout write gh issue close "$_superseded_original_issue" --repo "$repo_slug" 2>/dev/null; then
					set_issue_status "$_superseded_original_issue" "$repo_slug" "done" || true
					reconcile_dependants_after_verified_closure "$repo_slug" "$_superseded_original_issue" || true
				fi
				fast_fail_reset "$_superseded_original_issue" "$repo_slug" || true
				unlock_issue_after_worker "$_superseded_original_issue" "$repo_slug"
			fi
	fi
	return 0
}
