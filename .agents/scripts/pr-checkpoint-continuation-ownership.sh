#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Checkpoint target selection and issue-ownership transfer functions; sourced by the orchestrator.

[[ -n "${_PCC_OWNERSHIP_LOADED:-}" ]] && return 0
_PCC_OWNERSHIP_LOADED=1

_pcc_issue_metadata_is_eligible() {
	local repo_slug="$1"
	local issue_json="$2"
	local linked_issue="$3"
	local expected_assignee="$4"
	local checkpoint_assignee="$5"
	local comments_json="[]"

	comments_json=$(_pcc_issue_comments "$repo_slug" "$linked_issue" 2>/dev/null) || return 2
	_pr_checkpoint_issue_metadata_is_eligible "$issue_json" "$linked_issue" \
		"$expected_assignee" "$comments_json" "$checkpoint_assignee" "$PCC_ALLOW_RELEASED"
	return $?
}

_pcc_target_row() {
	local repo_slug="$1"
	local pr_number="$2"
	local linked_issue="$3"
	local expected_assignee="${4:-}"
	local checkpoint_assignee="${5:-$expected_assignee}"
	local pr_json=""
	local issue_json=""
	local target_row=""
	local issue_assignee=""
	local issue_status=""
	local validation_rc=0
	local approval="" approval_id=0 comments="[]" link_kind="" rejection="" self_hold=0 tooling_commit=""
	pr_json=$(gh pr view "$pr_number" --repo "$repo_slug" \
		--json number,state,title,body,isDraft,isCrossRepository,labels,headRefName,headRefOid,author,closingIssuesReferences 2>/dev/null) || {
		_pcc_target_rejected pr_metadata_unavailable
		return 2
	}
	issue_json=$(gh api "repos/${repo_slug}/issues/${linked_issue}" 2>/dev/null) || {
		_pcc_target_rejected issue_metadata_unavailable
		return 2
	}
	if ! _pr_checkpoint_pr_metadata_is_eligible "$pr_json" "$repo_slug" "$pr_number" \
		"$linked_issue" "" "" "$checkpoint_assignee"; then
		rejection="pr_metadata_ineligible"
	elif _pcc_issue_metadata_is_eligible "$repo_slug" "$issue_json" "$linked_issue" \
		"$expected_assignee" "$checkpoint_assignee"; then
		:
	else
		validation_rc=$?
		[[ "$validation_rc" -ne 2 ]] || return 2
		rejection="issue_metadata_ineligible"
	fi
	if [[ -n "$rejection" ]]; then
		comments=$(_pcc_issue_comments "$repo_slug" "$linked_issue") || {
			_pcc_target_rejected issue_comments_unavailable
			return 2
		}
		approval=$(_pr_checkpoint_revised_target "$repo_slug" "$pr_json" "$issue_json" "$comments" "$expected_assignee") || {
			validation_rc=$?
			[[ "$validation_rc" -ne 2 ]] || return 2
			# Keep stdout exclusively TSV and omit bodies, titles and comments.
			_pcc_target_rejected "$rejection"
			printf '%s\n' "$pr_json" "$issue_json" | jq -sc \
				--arg expected_assignee "$expected_assignee" --arg checkpoint_author "$checkpoint_assignee" \
				--arg released "$PCC_ALLOW_RELEASED" '
				{pr:(.[0] | {number,state,isDraft,isCrossRepository,labels,headRefName,headRefOid,author,closingIssuesReferences}),
				 issue:(.[1] | {number,state,labels,assignees}),
				 expected_assignee:$expected_assignee,checkpoint_author:$checkpoint_author,allow_released:$released}' >&2
			return 1
		}
		jq -e --argjson issue "$linked_issue" --argjson pr "$pr_number" --arg runner "$checkpoint_assignee" \
			'.issue == $issue and .pr == $pr and .runner == $runner' <<<"$approval" >/dev/null || return 1
		approval_id=$(jq -r '.approval_id' <<<"$approval") || return 1
		# GH#36138: the approval answered the runner's own draft hold.
		self_hold=$(jq -r 'if .self_hold_superseded == true then 1 else 0 end' <<<"$approval") || return 1
		tooling_commit=$(jq -r '.diagnostic_tooling_commit // ""' <<<"$approval") || return 1
	fi
	issue_assignee=$(printf '%s' "$issue_json" | jq -er \
		--arg fallback "$expected_assignee" '.assignees[0].login // $fallback | select(type == "string" and length > 0)' 2>/dev/null) || return 1
	issue_status=$(printf '%s' "$issue_json" | jq -er '
		[.labels[]? | if type == "string" then . else (.name // empty) end |
		select(startswith("status:"))] | .[0] | sub("^status:"; "")
	' 2>/dev/null) || return 1
	target_row=$(jq -r --argjson pr "$pr_number" --arg issue "$linked_issue" '
		select(.number == $pr) |
		[.title // "", .headRefName, .headRefOid, .author.login // ""] | @tsv
	' <<<"$pr_json" 2>/dev/null || true)
	[[ -n "$target_row" ]] || return 1
	# GH#34008: a non-closing For/Ref checkpoint draft must gain a closing link
	# before ready.
	link_kind="closing"
	_pr_closing_link_matches_issue "$pr_json" "$repo_slug" "$linked_issue" || link_kind="for"
	printf '%s\t%s\t%s\t%s\t%s\t%s' "$target_row" "$issue_status" "$issue_assignee" "$approval_id" "$link_kind" "$self_hold"
	[[ -z "$tooling_commit" ]] || printf '\t%s' "$tooling_commit"
	printf '\n'
	return 0
}

_pcc_target_rejected() {
	local reason="$1"
	printf 'PR_CHECKPOINT_TARGET_REJECTED: reason=%s\n' "$reason" >&2
	return 0
}

_pcc_transfer_issue_ownership() {
	local linked_issue="$1"
	local repo_slug="$2"
	local previous_assignee="$3"
	local replacement_assignee="$4"
	[[ "$linked_issue" =~ ^[1-9][0-9]*$ && "$repo_slug" == */* ]] || return 1
	[[ -n "$previous_assignee" && -n "$replacement_assignee" ]] || return 1
	if [[ "$PCC_ALLOW_RELEASED" == true ]]; then
		# GH#33654: the stall release already unassigned the issue. Claim it
		# for the successor (even the same runner) so peers see a live owner.
		set_issue_status "$linked_issue" "$repo_slug" "in-progress" \
			--add-assignee "$replacement_assignee" >/dev/null 2>&1 || return 1
		return 0
	fi
	[[ "$previous_assignee" != "$replacement_assignee" ]] || return 0
	set_issue_status "$linked_issue" "$repo_slug" "in-progress" \
		--add-assignee "$replacement_assignee" \
		--remove-assignee "$previous_assignee" >/dev/null 2>&1 || return 1
	return 0
}

_pcc_login_is_safe() {
	local login="$1"
	[[ "$login" =~ ^[A-Za-z0-9._-]+(\[bot\])?$ ]] || return 1
	return 0
}

#######################################
# GH#36186: read the live PR author.login (the checkpoint author).
# Args: $1=repo slug, $2=PR number
# Output: author login; returns 1 when unreadable or unsafe
#######################################
_pcc_live_checkpoint_author() {
	local repo_slug="$1"
	local pr_number="$2"
	local pr_json="" author=""
	pr_json=$(gh pr view "$pr_number" --repo "$repo_slug" --json author 2>/dev/null) || return 1
	author=$(jq -er '.author.login | strings | select(length > 0)' <<<"$pr_json" 2>/dev/null) || return 1
	_pcc_login_is_safe "$author" || return 1
	printf '%s' "$author"
	return 0
}

_pcc_restore_issue_ownership() {
	local linked_issue="$1"
	local repo_slug="$2"
	local previous_assignee="$3"
	local replacement_assignee="$4"
	local previous_status="$5"
	local issue_json=""
	local -a restore_args=(--add-assignee "$previous_assignee" --remove-assignee "$replacement_assignee")
	# A released (unassigned) issue is restored to unassigned, not to the runner.
	[[ "$PCC_ALLOW_RELEASED" != true ]] || restore_args=(--remove-assignee "$replacement_assignee")
	issue_json=$(gh api "repos/${repo_slug}/issues/${linked_issue}" 2>/dev/null) || return 1
	_pcc_issue_metadata_is_eligible "$repo_slug" "$issue_json" "$linked_issue" \
		"$replacement_assignee" "$PCC_CHECKPOINT_ASSIGNEE" || return 1
	set_issue_status "$linked_issue" "$repo_slug" "$previous_status" \
		"${restore_args[@]}" >/dev/null 2>&1 || return 1
	return 0
}

_pcc_restore_transferred_ownership() {
	local repo_slug="$1"
	local pr_number="$2"
	if [[ "$PCC_OWNERSHIP_TRANSFERRED" -ne 1 ]]; then
		_prrts_log "dispatch: restore skipped — ownership was not transferred"
		return 0
	fi
	if [[ "${PCC_CLAIM_ACQUIRED:-0}" == 1 ]]; then
		local helper="${SCRIPT_DIR}/dispatch-claim-helper.sh"
		if [[ "${PRRTS_WORKER_LAUNCH_STARTED:-0}" == 1 ]]; then
			_prrts_log "dispatch: restore skipped — detached worker may already be running"
			return 1
		fi
		# This verifies the original claim itself, even without a separate lease
		# renewal. It rejects ready leases, head drift and intervening ownership.
		# Keep the array non-empty in both modes (Bash 3.2 + set -u safe).
		local -a verification_args=(verify-pr-checkpoint-target "$pr_number" "$repo_slug" "$PCC_HEAD_OID" "$PCC_HEAD_REF"
			"$PCC_LINKED_ISSUE" "$PCC_AUTHENTICATED_LOGIN" "$PCC_CHECKPOINT_ASSIGNEE")
		if [[ "$AIDEVOPS_PR_CHECKPOINT_ADMISSION_MODE" == revision ]]; then
			verification_args+=("$PCC_PREVIOUS_ASSIGNEE" "$PCC_ORIGINAL_STATUS")
		fi
		AIDEVOPS_PR_CHECKPOINT_REQUIRE_PRELAUNCH=1 \
			"$helper" "${verification_args[@]}" >/dev/null || {
			_prrts_log "dispatch: restore skipped — checkpoint claim or target no longer valid"
			return 1
		}
		local -a restore_args=()
		[[ -z "$PCC_PREVIOUS_ASSIGNEE" ]] || restore_args+=(--add-assignee "$PCC_PREVIOUS_ASSIGNEE")
		if [[ "$PCC_PREVIOUS_ASSIGNEE" != "$PCC_AUTHENTICATED_LOGIN" ]]; then
			restore_args+=(--remove-assignee "$PCC_AUTHENTICATED_LOGIN")
		fi
		set_issue_status "$PCC_LINKED_ISSUE" "$repo_slug" "$PCC_ORIGINAL_STATUS" "${restore_args[@]}" >/dev/null || {
			_prrts_log "dispatch: restore skipped — issue ownership restoration failed"
			return 1
		}
		if [[ "$AIDEVOPS_PR_CHECKPOINT_ADMISSION_MODE" == revision ]]; then
			_pcc_release_not_launched_claim "$repo_slug" "$pr_number" || return 1
		elif ! "$helper" transition terminal "$PCC_LINKED_ISSUE" "$repo_slug" "$AIDEVOPS_DISPATCH_LEASE_TOKEN" \
			"$AIDEVOPS_PR_CHECKPOINT_SESSION" >/dev/null; then
			_prrts_log "dispatch: restore skipped — terminal lease publication failed"
			return 1
		fi
		PCC_OWNERSHIP_TRANSFERRED=0
		PCC_ISSUE_ASSIGNEE="$PCC_PREVIOUS_ASSIGNEE"
		return 0
	fi
	if _pcc_restore_issue_ownership "$PCC_LINKED_ISSUE" "$repo_slug" \
		"$PCC_EXPECTED_ASSIGNEE" "$PCC_AUTHENTICATED_LOGIN" "$PCC_ORIGINAL_STATUS"; then
		PCC_OWNERSHIP_TRANSFERRED=0
		PCC_ISSUE_ASSIGNEE="$PCC_EXPECTED_ASSIGNEE"
		return 0
	fi
	_prrts_log "dispatch: failed to restore checkpoint owner ${repo_slug}#${PCC_LINKED_ISSUE} after PR #${pr_number} launch failure"
	return 1
}
