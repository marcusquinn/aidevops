#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# aidevops Headless Runtime Failure - Release Projection (GH#35101)
# =============================================================================
# Post-release projection functions split from headless-runtime-failure.sh:
# terminal lease emission, draft checkpoint / ownership / post-release state
# projection, blocked-release persistence checks, secret gates, merged
# no-progress handling and release runner login resolution.
# `_hrff_project_blocked_exit` deliberately stays in headless-runtime-failure.sh:
# the gh audit trust gate pins its caller script identity.
#
# Usage: sourced by headless-runtime-failure.sh (do not execute directly).
#
# Dependencies: shared-constants.sh (print_warning, print_info), gh, jq,
#   bash 3.2+
#
# Part of aidevops framework: https://aidevops.sh

# Include guard
[[ -n "${_HEADLESS_RUNTIME_FAILURE_PROJECT_LOADED:-}" ]] && return 0
readonly _HEADLESS_RUNTIME_FAILURE_PROJECT_LOADED=1

#######################################
# GH#35574: post this attempt's authenticated DISPATCH_LEASE phase=terminal at
# release time. dispatch-claim-helper.sh signs it with the claim's lease token,
# device and session plus AIDEVOPS_ATTEMPT_ID, which is exactly what
# _dd_has_matching_terminal_lease requires to retire a generation-marked
# dispatch. The later worker-event emission stays as a fallback and is a no-op
# once the lease is terminal. Never prints the token; always non-fatal.
#
# Args: $1 = issue_number, $2 = repo_slug, $3 = session_key (optional)
#######################################
_hrff_emit_release_terminal_lease() {
	local issue_number="$1"
	local repo_slug="$2"
	local session_key="${3:-}"
	local helper="${DISPATCH_CLAIM_HELPER:-${SCRIPT_DIR:-${BASH_SOURCE[0]%/*}}/dispatch-claim-helper.sh}"
	local lease_session=""

	[[ -n "${AIDEVOPS_DISPATCH_LEASE_TOKEN:-}" && "$issue_number" =~ ^[0-9]+$ && -n "$repo_slug" ]] || return 0
	if [[ ! -x "$helper" ]]; then
		print_warning "Terminal lease helper unavailable for #${issue_number}; retaining eligible checkpoint evidence locally"
	fi
	lease_session="${AIDEVOPS_DISPATCH_LEASE_SESSION:-${session_key:-issue-${issue_number}}}"
	# shellcheck source=./terminal-lease-recovery.sh
	source "${BASH_SOURCE[0]%/*}/terminal-lease-recovery.sh"
	if _terminal_lease_emit_or_record "$issue_number" "$repo_slug" "$lease_session" "$helper"; then
		print_info "Posted terminal dispatch lease on #${issue_number} after ready handoff release"
		return 0
	fi
	print_warning "Terminal dispatch lease not posted on #${issue_number}; checkpoint recovery recorded locally when eligible"
	return 0
}

#######################################
# Project a released draft checkpoint as available for exact-head continuation.
# Returns non-zero when the projection fails, before the restores and lock
# decision that depend on it, so retry evidence replays the whole projection.
#
# Args: $1 = issue_number, $2 = repo_slug, $3 = runner_name
#######################################
_hrff_project_draft_checkpoint() {
	local issue_number="$1"
	local repo_slug="$2"
	local runner_name="$3"
	local spec_restore_rc=0 dispatch_restored=0

	# GH#36019: the draft is preserved work awaiting exact-head continuation
	# (pr-checkpoint-continuation-helper.sh dispatch-stalled). A closing-linked
	# draft projected as status:blocked was rejected by that target fence and
	# held silently; WORKER_DRAFT_CHECKPOINT dedup still blocks redispatch.
	if declare -F clear_active_status_on_release >/dev/null 2>&1 &&
		! clear_active_status_on_release "$issue_number" "$repo_slug" "$runner_name" available; then
		print_warning "Failed to project draft checkpoint state on #${issue_number}; retaining retry evidence"
		return 1
	fi
	# A draft may have merged between checkpoint classification and release.
	# Reconcile only after projection/unassignment; the shared guard requires
	# available state and proves that NO open PR still owns the issue.
	# shellcheck source=pulse-merge-partial-continuation.sh
	source "${BASH_SOURCE[0]%/*}/pulse-merge-partial-continuation.sh"
	if _pmpc_restore_available_dispatch "$repo_slug" "$issue_number" 1; then
		dispatch_restored=1
	fi
	# GH#38021: the escalation removed auto-dispatch, and a canonical
	# consolidated spec is filtered out of dispatch without it. Put back
	# only what this run removed; the draft still routes the exact head.
	_pmpc_restore_checkpoint_spec_dispatch "$repo_slug" "$issue_number" || spec_restore_rc=$?
	if [[ "$spec_restore_rc" -eq 0 ]]; then
		dispatch_restored=1
		print_info "Restored auto-dispatch on consolidated spec #${issue_number} removed by this run's draft checkpoint"
	elif [[ "$spec_restore_rc" -eq 2 ]]; then
		print_warning "[lifecycle] checkpoint_spec_dispatch_not_restored issue=${issue_number} — this run's draft checkpoint removed auto-dispatch; the issue was unreadable, held, owned or not available afterwards"
	fi
	# aidevops:trust-boundary — the lock decision follows the label state left
	# by the restores above (GH#30180). A restore returns the issue to the
	# dispatch queue, so this release must not reopen its conversation; the
	# unlock helper re-reads the labels in every other case.
	if [[ "$dispatch_restored" -eq 1 ]]; then
		print_info "Retaining conversation lock for #${issue_number} in ${repo_slug}: this release restored auto-dispatch"
	else
		_unlock_issue_after_dispatch_release "$issue_number" "$repo_slug"
	fi
	print_info "Projected draft checkpoint #${issue_number} for exact-head continuation"
	return 0
}

#######################################
# Return a ready-handoff issue to the queue when its non-closing PR already
# merged (GH#39857). The shared guard re-reads the issue, PR, comments and open
# PRs, and writes only when every continuation condition holds. Runs in a
# subshell so pulse globals stay isolated. Always non-fatal.
#
# Args: $1 = issue_number, $2 = repo_slug
#######################################
_hrff_revisit_merged_partial() (
	local issue_number="$1"
	local repo_slug="$2"
	local LOGFILE="" line=""
	LOGFILE=$(mktemp "${TMPDIR:-/tmp}/partial-revisit.XXXXXX") || return 0
	trap 'rm -f "$LOGFILE"' EXIT
	# shellcheck disable=SC1091
	source "${BASH_SOURCE[0]%/*}/pulse-merge.sh" >/dev/null 2>&1 || return 0
	declare -F _pmpc_revisit_in_review_issue >/dev/null 2>&1 || return 0
	_pmpc_revisit_in_review_issue "$repo_slug" "$issue_number" || true
	if [[ -s "$LOGFILE" ]]; then
		while IFS= read -r line; do print_info "$line"; done <"$LOGFILE"
	fi
	return 0
)

#######################################
# GH#41376: project the issue after a worker_ownership_lost or
# worker_ownership_unknown release. The preserve-on-loss rule assumes another
# owner holds the issue, so it applies only when the live state shows one
# (another assignee, status:in-review, closed, no-auto-dispatch, or no
# dispatch-owned status at all). When the issue still names this runner as its
# sole assignee with an active status, nobody else will work it: release it like
# an ordinary failed attempt so it is redispatchable immediately. An unreadable
# issue keeps its labels but still retires this attempt's lease so dedup does
# not wait for the full lease expiry. Returns non-zero only when a status
# projection fails, so the caller keeps retry evidence.
#
# Args: $1 = issue_number, $2 = repo_slug, $3 = runner_name, $4 = reason,
#       $5 = session_key (optional)
#######################################
_hrff_project_ownership_release() {
	local issue_number="$1"
	local repo_slug="$2"
	local runner_name="$3"
	local reason="$4"
	local session_key="${5:-}"
	local issue_json="" issue_endpoint=""
	printf -v issue_endpoint 'repos/%s/issues/%s' "$repo_slug" "$issue_number"
	if ! issue_json=$(gh api "$issue_endpoint" 2>/dev/null) ||
		! jq -e 'type == "object" and (.labels | type) == "array" and (.assignees | type) == "array"' <<<"$issue_json" >/dev/null 2>&1; then
		_hrff_emit_release_terminal_lease "$issue_number" "$repo_slug" "$session_key"
		print_warning "Ownership of #${issue_number} unreadable after ${reason}; preserving labels and retiring this attempt's lease"
		return 0
	fi
	# aidevops:trust-boundary — only a sole-assignee, still-active issue that
	# names this runner is released; every other shape belongs to someone else.
	if ! jq -e --arg runner "$runner_name" --arg open "$_HRFF_OPEN_ISSUE_STATE" '
		.state == $open and .pull_request == null
		and ([.assignees[]?.login] == [$runner])
		and ([.labels[]?.name] as $labels
			| (($labels | index("status:in-progress")) != null or ($labels | index("status:queued")) != null)
			and (($labels | index("status:in-review")) == null)
			and (($labels | index("no-auto-dispatch")) == null))
	' <<<"$issue_json" >/dev/null 2>&1; then
		print_info "Preserving live issue ownership for #${issue_number} after ${reason}"
		return 0
	fi
	if declare -F clear_active_status_on_release >/dev/null 2>&1 &&
		! clear_active_status_on_release "$issue_number" "$repo_slug" "$runner_name" available; then
		print_warning "Failed to release #${issue_number} after ${reason}; retaining retry evidence"
		return 1
	fi
	_hrff_emit_release_terminal_lease "$issue_number" "$repo_slug" "$session_key"
	_unlock_issue_after_dispatch_release "$issue_number" "$repo_slug"
	print_info "Released #${issue_number} after ${reason}: observed state still names ${runner_name} as sole owner"
	return 0
}

# GH#42943: publication can race the release receipt. Recheck before a
# runner-local failure (including a replay) projects availability. An
# incomplete read keeps retry evidence rather than clearing an unknown hold.
_hrff_release_hold() {
	local issue="$1" repo="$2" runner="$3" comments="" live=""
	_hrff_blocked_exit_holds && return 0
	declare -F gh_issue_edit_safe >/dev/null 2>&1 || return 1
	comments=$(terminal_blocker_fetch_trusted_comments "$issue" "$repo" "$runner") || return 2
	live=$(terminal_blocker_fetch_issue "$repo" "$issue") || return 2
	TERMINAL_BLOCKER_SELF_LOGIN="$runner" terminal_blocker_dated_hold_active "$comments" "$live" "$repo" "$issue" >/dev/null || return 1
	return 0
}

#######################################
# Project issue lifecycle state after a persisted CLAIM_RELEASED comment.
# Reason-specific paths preserve state that authoritative handoffs already
# projected; the default path clears active status so re-dispatch is not
# blocked. GH#40018: returns non-zero when a status projection fails, before
# unlocking, so the caller keeps retry evidence and a replay finishes it from
# the persisted receipt; the released claim itself is never re-published.
#
# Args:
#   $1 = issue_number
#   $2 = repo_slug
#   $3 = runner_name
#   $4 = reason
#   $5 = session_key (optional; lease session fallback)
#######################################
_hrff_project_post_release_state() {
	local issue_number="$1"
	local repo_slug="$2"
	local runner_name="$3"
	local reason="$4"
	local session_key="${5:-}"

	# Older standalone consumers without safe-edit retain their existing cleanup;
	# only the full runtime's named safe-edit path can produce verified provenance.
	if [[ "$reason" == blocked ]]; then
		local hold_rc=0
		_hrff_release_hold "$issue_number" "$repo_slug" "$runner_name" || hold_rc=$?
		if [[ "$hold_rc" -eq 0 ]]; then
			_hrff_project_blocked_exit "$issue_number" "$repo_slug" "$runner_name" || return 1
			_unlock_issue_after_dispatch_release "$issue_number" "$repo_slug"
			return 0
		fi
		[[ "$hold_rc" -eq 1 ]] || return 1
	fi
	if [[ "$reason" == worker_merged_partial_no_progress ]]; then
		_hrff_project_merged_no_progress "$issue_number" "$repo_slug" "$runner_name"
		return $?
	fi
	if [[ "$reason" == "${_HRW_REASON_OWNERSHIP_LOST:-worker_ownership_lost}" ||
		"$reason" == "${_HRW_REASON_OWNERSHIP_UNKNOWN:-worker_ownership_unknown}" ]]; then
		_hrff_project_ownership_release "$issue_number" "$repo_slug" "$runner_name" "$reason" "$session_key"
		return $?
	fi
	if [[ "$reason" == "${_HRW_REASON_DRAFT_CHECKPOINT:-worker_draft_checkpoint}" ]]; then
		_hrff_project_draft_checkpoint "$issue_number" "$repo_slug" "$runner_name"
		return $?
	fi
	# GH#33545: same projection as a draft checkpoint (clear active status,
	# keep any blocker, unlock); only the operator-facing wording differs.
	if [[ "$reason" == "${_HRW_REASON_MERGED_PARTIAL:-worker_merged_partial}" ]]; then
		if declare -F clear_active_status_on_release >/dev/null 2>&1 &&
			! clear_active_status_on_release "$issue_number" "$repo_slug" "$runner_name"; then
			print_warning "Failed to project merged partial state on #${issue_number}; retaining retry evidence"
			return 1
		fi
		_unlock_issue_after_dispatch_release "$issue_number" "$repo_slug"
		print_info "Released merged partial #${issue_number} for continuation"
		return 0
	fi
	# GH#33287: ready-PR handoffs have already projected and verified
	# status:in-review with the runner assigned. The generic projection counts
	# only closing keywords, so a deliberate `For #N` PR would reset the issue
	# to status:available and orphan the open PR. Keep that state; only unlock.
	# GH#35574: this attempt has ended, so retire its generation-marked dispatch
	# lock now. Merged-partial continuation trusts CLAIM_RELEASED, but dedup
	# accepts only the authenticated terminal lease for marked dispatches.
	if [[ "$reason" == "${_HRW_REASON_READY_MISSING_LINKAGE:-worker_ready_missing_linkage}" ||
		"$reason" == "${_HRW_REASON_READY_MISSING_SUMMARY:-worker_ready_missing_summary}" ]]; then
		_hrff_emit_release_terminal_lease "$issue_number" "$repo_slug" "$session_key"
		# GH#39857: the `For #N` PR may have merged before this release, so the
		# merge-time restore saw an active claim and skipped it. Revisit before
		# deciding to unlock so restored auto-dispatch keeps its conversation lock.
		_hrff_revisit_merged_partial "$issue_number" "$repo_slug"
		_unlock_issue_after_dispatch_release "$issue_number" "$repo_slug"
		print_info "Preserved in-review handoff on #${issue_number} (reason: ${reason})"
		return 0
	fi

	# t2420: clear active-lifecycle status labels + worker assignment so the
	# pulse's combined-signal dedup guard (t1996) doesn't treat the issue
	# as active after release. Without this, orphan labels pin the issue
	# as "active" for the full 30-min TTL even though no worker holds the
	# claim, blocking re-dispatch. Preserves terminal states (done, blocked)
	# set by authoritative paths. Defensive skip if origin:interactive.
	# The release comment is already persisted; a failed projection returns
	# non-zero so retry evidence finishes it (GH#40018).
	# GH#34758: a runner-capability release is runner-local. Its open draft
	# stays available so a capable runner's exact-head continuation can run,
	# matching the "Projected state: status:available" recovery text.
	# GH#36019: every other non-blocked release (stall, clean, worker_complete,
	# ...) leaves preserved work that Pulse continues or records attention for;
	# only the terminal-blocker classes project an open draft as blocked.
	local draft_projection="available"
	if [[ "$reason" == blocked || "$reason" == push_policy_timeout || "$reason" == network_policy_timeout ]]; then
		draft_projection="blocked"
		if declare -F _terminal_blocker_reason >/dev/null 2>&1 &&
			[[ "$(_terminal_blocker_reason "${AIDEVOPS_TERMINAL_BLOCKER_FINGERPRINT:-}")" =~ ^(runner_capability_unmet|resource_contended)$ ]]; then
			draft_projection="available"
		fi
	fi
	if declare -F clear_active_status_on_release >/dev/null 2>&1 &&
		! clear_active_status_on_release "$issue_number" "$repo_slug" "$runner_name" "$draft_projection"; then
		print_warning "Failed to clear active status on #${issue_number}; retaining retry evidence"
		return 1
	fi
	_unlock_issue_after_dispatch_release "$issue_number" "$repo_slug"
	return 0
}

# Runtime-only projection, called only after CLAIM_RELEASED persistence.
_hrff_blocked_release_persisted() {
	local issue_number="$1" repo_slug="$2" runner_name="$3"
	local comments_json=""
	_HRFF_PERSISTED_RELEASE_UNRECORDED=0
	comments_json=$(terminal_blocker_fetch_trusted_comments "$issue_number" "$repo_slug") || return 1
	comments_json=$(jq -c 'map(select((.body // "")
		| test("(?m)^CLAIM_RELEASED reason=blocked |^DISPATCH_CLAIM ")))' <<<"$comments_json") || return 1
	# Without an attempt boundary, historical releases cannot deduplicate this
	# attempt. Legacy consumers still use the existing circuit retry semantics.
	jq -e 'any(.[]; (.body // "")
		| test("(?m)^DISPATCH_CLAIM "))' <<<"$comments_json" >/dev/null 2>&1 || return 1
	TERMINAL_BLOCKER_SELF_LOGIN="$runner_name" terminal_blocker_has_current_hold "$comments_json" || return 1
	# The persisted receipt, not this retry, decides the projection: a retry
	# must not turn an evidence=unrecorded release into status:blocked.
	if jq -e --arg self "$runner_name" --argjson authoritative "$_TBC_AUTHORITATIVE_ASSOCIATIONS" \
		"${_TBC_HOLD_EVIDENCE_JQ}"'
		map(select(hold_evidence($authoritative; $self)))
		| sort_by([.created_at // "", .id // 0]) | last | (.body // "")
		| test("(?m)^CLAIM_RELEASED reason=blocked .* evidence=unrecorded$")
	' <<<"$comments_json" >/dev/null 2>&1; then
		_HRFF_PERSISTED_RELEASE_UNRECORDED=1
	fi
	return 0
}

#######################################
# GH#38360: print the needs-* companion that explains this blocked exit.
# Missing runner secrets need credentials; otherwise the classified blocker
# reason picks the owner (unknown or unclassified routes to AI recovery).
# Prints nothing when the shared companion mapping is unavailable.
#######################################
_hrff_blocked_companion_label() {
	declare -F blocked_needs_label_for_reason >/dev/null 2>&1 || return 0
	if [[ -n "${AIDEVOPS_TERMINAL_BLOCKER_MISSING_SECRETS:-}" ]]; then
		blocked_needs_label_for_reason missing_secret
		return 0
	fi
	local reason=""
	if declare -F _terminal_blocker_reason >/dev/null 2>&1; then
		reason=$(_terminal_blocker_reason "${AIDEVOPS_TERMINAL_BLOCKER_FINGERPRINT:-}" 2>/dev/null) || reason=""
	fi
	blocked_needs_label_for_reason "${reason:-unknown}"
	return 0
}

# GH#42048: Positive check for an open native blockedBy dependency. Returns 0
# only when GraphQL confirms at least one OPEN blockedBy issue; API errors fail
# safe to 1 so callers retain their default companion label.
_hrff_has_open_native_blocker() {
	local issue_number="$1" repo_slug="$2"
	local owner="${repo_slug%%/*}" name="${repo_slug#*/}" result=""
	[[ "$issue_number" =~ ^[1-9][0-9]*$ && -n "$owner" && -n "$name" && "$repo_slug" == */* ]] || return 1
	# shellcheck disable=SC2016 # GraphQL variables are expanded by GitHub.
	result=$(gh api graphql -F owner="$owner" -F name="$name" -F number="$issue_number" \
		-f query='query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){issue(number:$number){blockedBy(first:50){nodes{state}}}}}' \
		2>/dev/null) || return 1
	jq -e 'any(.data.repository.issue.blockedBy.nodes[]?; .state == "OPEN")' <<<"$result" >/dev/null 2>&1
	return $?
}

_hrff_apply_missing_secret_gates() {
	local issue_number="$1" repo_slug="$2"
	local name=""
	for name in ${AIDEVOPS_TERMINAL_BLOCKER_MISSING_SECRETS:-}; do
		[[ "$name" =~ ^[A-Z][A-Z0-9_]{0,127}$ ]] || return 1
		gh label create "needs-secret:${name}" --repo "$repo_slug" --color D93F0B >/dev/null 2>&1 || true
		gh_issue_edit_safe "$issue_number" --repo "$repo_slug" --add-label "needs-secret:${name}" || return 1
	done
	return 0
}

# Preserve terminal closure and concurrent ownership when a partial repeats.
# A no-progress hold is deliberately sticky: only brief-owner reconciliation
# may release it, so new delivery cannot erase an unrelated existing blocker.
_hrff_project_merged_no_progress() {
	local issue_number="$1"
	local repo_slug="$2"
	local runner_name="$3"
	local issue_json="" projection=""
	local issue_endpoint=""
	printf -v issue_endpoint 'repos/%s/issues/%s' "$repo_slug" "$issue_number"
	issue_json=$(gh api "$issue_endpoint" 2>/dev/null) || return 1
	projection=$(printf '%s' "$issue_json" | jq -er --arg runner "$runner_name" --arg open "$_HRFF_OPEN_ISSUE_STATE" '
		if .state == "closed" then "done"
		elif .state != $open then empty
		elif any(.assignees[]?; .login != $runner) then "preserve"
		else "blocked" end') || return 1
	[[ "$projection" != preserve ]] || return 0
	set_issue_status "$issue_number" "$repo_slug" "$projection" --remove-assignee "$runner_name" || return 1
	_unlock_issue_after_dispatch_release "$issue_number" "$repo_slug"
	print_info "Projected unchanged merged partial #${issue_number} as ${projection}; AI brief owner owns reconciliation"
	return 0
}

#######################################
# Resolve the GitHub login whose dispatch claim should be released.
# Prefer the identity captured by the dispatcher because the local OS user can
# differ from the GitHub assignee in bot/cross-account worker setups (GH#23854).
# Globals:
#   WORKER_GITHUB_LOGIN, AIDEVOPS_WORKER_GITHUB_LOGIN
# Outputs:
#   GitHub login or OS username fallback.
#######################################
_hrff_resolve_release_runner_login() {
	local runner_login="${WORKER_GITHUB_LOGIN:-${AIDEVOPS_WORKER_GITHUB_LOGIN:-}}"
	if [[ -n "$runner_login" ]]; then
		printf '%s\n' "$runner_login"
		return 0
	fi

	if command -v gh >/dev/null 2>&1; then
		runner_login=$(gh api user --jq '.login // ""' || true)
		if [[ "$runner_login" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$ ]]; then
			printf '%s\n' "$runner_login"
			return 0
		fi
	fi

	runner_login=$(whoami)
	printf '%s\n' "$runner_login"
	return 0
}
