#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Shared GH Wrappers -- Safe Edit, Close, Merge with Audit Logging
# =============================================================================
# Drop-in replacements for gh issue/pr edit/close/reopen/merge that add:
#   - Validation (no empty title/body, no stub titles)
#   - NDJSON audit logging via gh-audit-log-helper.sh
#   - REST fallback on GraphQL exhaustion
#
# Usage: source "${SCRIPT_DIR}/shared-gh-wrappers-safe-edit.sh"
#
# Dependencies:
#   - shared-constants.sh (print_info, etc.)
#   - _gh_validate_edit_args, _GH_EDIT_REJECTION_REASON (from orchestrator)
#   - shared-gh-wrappers-rest-fallback.sh (_rest_should_fallback,
#     _rest_issue_edit)
#   - gh CLI, jq
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]:-}" == "${0:-}" ]] && set -euo pipefail

# Include guard
[[ -n "${_SHARED_GH_WRAPPERS_SAFE_EDIT_LIB_LOADED:-}" ]] && return 0
_SHARED_GH_WRAPPERS_SAFE_EDIT_LIB_LOADED=1
_GH_AUDIT_ISSUE_EDIT_OP="issue_edit"
_GH_AUDIT_NMR_LABEL="needs-maintainer-review"
_GH_AUDIT_OPEN_STATE="open"

# Resolve this module's dependencies from its own location. Do not inherit a
# caller-owned SCRIPT_DIR from an interactive recovery shell.
_SHARED_GH_WRAPPERS_SAFE_EDIT_DIR="${_SHARED_GH_WRAPPERS_DIR:-}"
if [[ -z "${_SHARED_GH_WRAPPERS_SAFE_EDIT_DIR}" && -n "${BASH_SOURCE[0]:-}" ]]; then
	_SHARED_GH_WRAPPERS_SAFE_EDIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || _SHARED_GH_WRAPPERS_SAFE_EDIT_DIR=""
elif [[ -z "${_SHARED_GH_WRAPPERS_SAFE_EDIT_DIR}" && -n "${ZSH_VERSION:-}" && -f "${0:-}" ]]; then
	_SHARED_GH_WRAPPERS_SAFE_EDIT_DIR="$(cd "$(dirname "${0}")" 2>/dev/null && pwd)" || _SHARED_GH_WRAPPERS_SAFE_EDIT_DIR=""
fi

# Load dependencies when this focused module is sourced directly instead of via
# shared-gh-wrappers.sh. Set our include guard before this block so the
# orchestrator can safely source this file without recursive redefinition.
if ! command -v _gh_validate_edit_args >/dev/null 2>&1; then
	if [[ -f "${_SHARED_GH_WRAPPERS_SAFE_EDIT_DIR}/shared-gh-wrappers.sh" ]]; then
		# shellcheck source=shared-gh-wrappers.sh
		# shellcheck disable=SC1091  # resolved from this module's directory at runtime
		source "${_SHARED_GH_WRAPPERS_SAFE_EDIT_DIR}/shared-gh-wrappers.sh"
	fi
fi
if ! command -v _rest_should_fallback >/dev/null 2>&1 ||
	! command -v _rest_issue_edit >/dev/null 2>&1; then
	if [[ -f "${_SHARED_GH_WRAPPERS_SAFE_EDIT_DIR}/shared-gh-wrappers-rest-fallback.sh" ]]; then
		# shellcheck source=shared-gh-wrappers-rest-fallback.sh
		# shellcheck disable=SC1091  # resolved from this module's directory at runtime
		source "${_SHARED_GH_WRAPPERS_SAFE_EDIT_DIR}/shared-gh-wrappers-rest-fallback.sh"
	fi
fi
if ! command -v _gh_guard_public_write_args >/dev/null 2>&1 && [[ -f "${_SHARED_GH_WRAPPERS_SAFE_EDIT_DIR}/shared-gh-wrappers-create.sh" ]]; then
	# shellcheck source=shared-gh-wrappers-create.sh
	# shellcheck disable=SC1091  # resolved from this module's directory at runtime
	source "${_SHARED_GH_WRAPPERS_SAFE_EDIT_DIR}/shared-gh-wrappers-create.sh"
fi

#######################################
# Internal: audit-log a safety rejection.
# Non-fatal — if audit-log-helper.sh is unavailable, the stderr message
# from _gh_validate_edit_args is still emitted.
# Args:
#   $1 — operation name (e.g. "gh issue edit")
#   $2 — rejection reason
#   $3..N — original command args (truncated to 500 chars for the log)
#######################################
_gh_edit_audit_rejection() {
	local operation="$1"
	local reason="$2"
	shift 2
	local context
	context=$(printf '%q ' "$@")
	context=$(printf '%.500s' "$context")
	local audit_helper
	audit_helper="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/audit-log-helper.sh"
	if [[ -x "$audit_helper" ]]; then
		"$audit_helper" log operation.block \
			"gh_edit_safety: ${operation} rejected — ${reason}. Context: ${context}" \
			2>/dev/null || true
	fi
	return 0
}

# =============================================================================
# GH Audit Log Integration (GH#20145)
# =============================================================================
# Every destructive gh operation writes a structured NDJSON event to
# ~/.aidevops/logs/gh-audit.log via gh-audit-log-helper.sh record.
# Captures before/after state + anomaly signals. Fail-open: audit errors
# never block the main operation.

# _gh_extract_number_from_args lives in gh-closing-reference-lib.sh (sourced
# below), shared with the gh shim's edit-baseline privacy scan (GH#41040).

#######################################
# Fetch issue state as JSON for the audit log.
# Non-blocking: returns an explicitly unavailable snapshot on any failure so a
# read outage can never masquerade as a destructive edit.
# Args: $1=issue_num $2=repo_slug
# Output: JSON {"capture_status":"ok|unavailable","title_len":N|null,
#               "body_len":N|null,"labels":["l1",...]|null}
#######################################
_gh_audit_fetch_issue_state_json() {
	local issue_num="$1"
	local repo="$2"
	local unavailable='{"capture_status":"unavailable","title_len":null,"body_len":null,"labels":null}'

	[[ -z "$issue_num" || -z "$repo" ]] && printf '%s\n' "$unavailable" && return 0
	[[ ! "$issue_num" =~ ^[0-9]+$ ]] && printf '%s\n' "$unavailable" && return 0
	command -v jq &>/dev/null || {
		printf '%s\n' "$unavailable"
		return 0
	}

	local data=""
	if command -v gh_issue_view >/dev/null 2>&1; then
		data=$(gh_issue_view "$issue_num" --repo "$repo" \
			--json title,body,labels,assignees 2>/dev/null) || data=""
	fi
	# REST-first routing can be locally unavailable while GitHub's GraphQL
	# transport remains healthy. Audit capture must try the independent native
	# read before declaring the state unavailable, while preserving the caller's
	# aggregate deadline and the standard per-read timeout.
	if [[ -z "$data" ]]; then
		data=$(_gh_with_timeout read gh issue view "$issue_num" --repo "$repo" \
			--json title,body,labels,assignees 2>/dev/null) || data=""
	fi
	# The routed wrapper's fallback decision can itself be stale or unavailable.
	# Audit capture is read-only, so exhaust the independent REST transport before
	# recording a visibility gap.
	if [[ -z "$data" ]] && command -v _rest_issue_view >/dev/null 2>&1; then
		data=$(_rest_issue_view "$issue_num" --repo "$repo" \
			--json title,body,labels,assignees 2>/dev/null) || data=""
	fi
	if [[ -z "$data" ]]; then
		printf '%s\n' "$unavailable"
		return 0
	fi

	jq -c --arg array_type array '{
		capture_status: "ok",
		title_len: ((.title // "") | length),
		body_len:  ((.body  // "") | length),
		labels:    ([.labels[]?.name // empty]),
		assignees: (if (.assignees | type) == $array_type then [.assignees[].login] else null end)
	}' <<<"$data" 2>/dev/null || printf '%s\n' "$unavailable"
	return 0
}

#######################################
# Fetch PR state as JSON for the audit log.
# Non-blocking: returns an explicitly unavailable snapshot on any failure so a
# read outage can never masquerade as a destructive edit.
# Args: $1=pr_num $2=repo_slug
# Output: JSON {"capture_status":"ok|unavailable","title_len":N|null,
#               "body_len":N|null,"labels":["l1",...]|null}
#######################################
_gh_audit_fetch_pr_state_json() {
	local pr_num="$1"
	local repo="$2"
	local unavailable='{"capture_status":"unavailable","title_len":null,"body_len":null,"labels":null}'

	[[ -z "$pr_num" || -z "$repo" ]] && printf '%s\n' "$unavailable" && return 0
	[[ ! "$pr_num" =~ ^[0-9]+$ ]] && printf '%s\n' "$unavailable" && return 0
	command -v jq &>/dev/null || {
		printf '%s\n' "$unavailable"
		return 0
	}

	local data=""
	if command -v gh_pr_view >/dev/null 2>&1; then
		data=$(gh_pr_view "$pr_num" --repo "$repo" \
			--json title,body,labels 2>/dev/null) || data=""
	fi
	# Mirror issue capture: a failed REST-capable wrapper is not proof that the
	# native GraphQL read is unavailable. Keep this independent transport bounded
	# by the same timeout and aggregate-deadline path as issue capture.
	if [[ -z "$data" ]]; then
		data=$(_gh_with_timeout read gh pr view "$pr_num" --repo "$repo" \
			--json title,body,labels 2>/dev/null) || data=""
	fi
	if [[ -z "$data" ]] && command -v _rest_pr_view >/dev/null 2>&1; then
		data=$(_rest_pr_view "$pr_num" --repo "$repo" \
			--json title,body,labels 2>/dev/null) || data=""
	fi
	if [[ -z "$data" ]]; then
		printf '%s\n' "$unavailable"
		return 0
	fi

	jq -c '{
		capture_status: "ok",
		title_len: ((.title // "") | length),
		body_len:  ((.body  // "") | length),
		labels:    ([.labels[]?.name // empty])
	}' <<<"$data" 2>/dev/null || printf '%s\n' "$unavailable"
	return 0
}

#######################################
# Print an absolute form of a caller's BASH_SOURCE entry.
# A helper started by relative path (for example `.agents/scripts/x.sh` from a
# worktree root) reports that relative path in BASH_SOURCE, so the anchored
# `*/agents/scripts/<name>` provenance patterns below and in the anomaly
# filter never match it (GH#34821). Resolve it against the current directory
# only when it still names an existing file; otherwise keep the original.
# Provenance stays a hint: every exemption still re-verifies live GitHub state.
# Args: $1=caller_script
#######################################
_gh_audit_absolute_caller_script() {
	local caller_script="$1"
	local caller_dir=""
	if [[ -n "$caller_script" && "$caller_script" != /* && -f "$caller_script" ]]; then
		caller_dir="$(dirname "$caller_script")"
		caller_dir="$(cd "$caller_dir" 2>/dev/null && pwd)" || caller_dir=""
		if [[ -n "$caller_dir" ]]; then
			printf '%s/%s\n' "$caller_dir" "$(basename "$caller_script")"
			return 0
		fi
	fi
	printf '%s\n' "$caller_script"
	return 0
}

#######################################
# Print the audit proof flags for a signed-approval label transition, or {}.
# Args: $1=op $2=repo $3=number $4=caller_script (absolute) $5=caller_function
#######################################
_gh_audit_signed_approval_flags() {
	local op="$1" repo="$2" number="$3" caller_script="$4" caller_function="$5"
	local verification="" verification_rc=0
	# aidevops:trust-boundary — caller provenance alone is spoofable. Record the
	# exemption proof only after independently re-verifying the signed approval
	# and authenticated actor authority against current GitHub state.
	local approval_target_type=""
	if [[ "$op" == "$_GH_AUDIT_ISSUE_EDIT_OP" && "$caller_function" == "_approval_apply_issue_lifecycle_updates" ]]; then
		approval_target_type="issue"
	elif [[ "$op" == "pr_edit" && "$caller_function" == "_approval_apply_pr_lifecycle_updates" ]]; then
		approval_target_type="pr"
	fi
	if [[ -n "$approval_target_type" ]] && command -v cmd_verify &>/dev/null; then
		verification=$(cmd_verify "$approval_target_type" "$number" "$repo" --require-authority 2>/dev/null) || verification=""
		if [[ "$verification" == "VERIFIED" ]]; then
			printf '%s\n' '{"approval_verified":"v2-current-state"}'
			return 0
		fi
	fi
	# aidevops:trust-boundary — a signed worker-permission grant clears its
	# needs-maintainer-permissions hold only after the grant comment is posted.
	# Re-verify that signed grant against the latest live request (GH#37906);
	# caller provenance alone never earns the exemption.
	if [[ "$op" == "$_GH_AUDIT_ISSUE_EDIT_OP" && "$caller_function" == "_apply_permission_approval_state" ]] &&
		[[ "$caller_script" == */agents/scripts/approval-helper-permissions.sh ||
			"$caller_script" == */.agents/scripts/approval-helper-permissions.sh ]] &&
		command -v cmd_verify_permissions &>/dev/null; then
		verification=$(cmd_verify_permissions issue "$number" "$repo" 2>/dev/null) || verification_rc=$?
		if [[ "$verification_rc" -eq 0 && "$verification" == "VERIFIED" ]]; then
			printf '%s\n' '{"permission_approval_verified":"v1-current-state"}'
			return 0
		fi
		if [[ "$verification_rc" -eq 1 && "$verification" == "WITHDRAWN" ]]; then
			printf '%s\n' '{"permission_withdrawal_verified":"v1-current-state"}'
			return 0
		fi
	fi
	printf '%s\n' '{}'
	return 0
}

#######################################
# Print one field of the logical caller frame of an audited wrapper.
# Must be called directly from the wrapper (command substitution is fine):
# frame 1 is the wrapper, frame 2 its caller. Frames whose source is exactly
# protected-label-guard.sh are skipped so audit records name the logical caller.
# aidevops:trust-boundary — match the guard's script suffix only, never a
# function name, so another script cannot hide behind a lookalike function.
# Falls back to frame 2 when no non-guard frame exists.
# Args:
#   $1  field — script | function | line
#######################################
_gh_audit_caller_frame() {
	local field="$1"
	local i=2 n="${#FUNCNAME[@]}" src
	while ((i < n)); do
		src="${BASH_SOURCE[i]:-}"
		if [[ "$src" != */protected-label-guard.sh && "$src" != "protected-label-guard.sh" ]]; then
			break
		fi
		i=$((i + 1))
	done
	if ((i >= n)); then
		i=2
	fi
	case "$field" in
	script) printf '%s\n' "${BASH_SOURCE[i]:-}" ;;
	function) printf '%s\n' "${FUNCNAME[i]:-}" ;;
	*) printf '%s\n' "${BASH_LINENO[i - 1]:-0}" ;;
	esac
	return 0
}

#######################################
# Write one audit record via gh-audit-log-helper.sh record.
# Non-blocking: silently returns 0 on any failure.
# Args:
#   $1  op               — issue_edit | issue_close | etc.
#   $2  repo             — owner/repo (may be empty)
#   $3  number           — integer (may be empty, skips record if so)
#   $4  before_json      — state before operation
#   $5  after_json       — state after operation
#   $6  caller_script    — BASH_SOURCE of the wrapper's caller
#   $7  caller_function  — FUNCNAME of the wrapper's caller
#   $8  caller_line      — BASH_LINENO of the call site
#######################################
_gh_audit_record_op() {
	local op="$1" repo="$2" number="$3"
	local before_json="$4" after_json="$5"
	local caller_script="$6" caller_function="$7" caller_line="$8"
	local flags_json="{}"

	# Skip audit when number is unavailable or not an integer
	[[ -z "$number" || ! "$number" =~ ^[0-9]+$ ]] && return 0
	[[ -z "$repo" ]] && return 0
	caller_script="$(_gh_audit_absolute_caller_script "$caller_script")"

	local audit_helper
	audit_helper="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/gh-audit-log-helper.sh"
	[[ ! -x "$audit_helper" ]] && return 0
	flags_json="$(_gh_audit_signed_approval_flags "$op" "$repo" "$number" "$caller_script" "$caller_function")"
	# aidevops:trust-boundary — neither a CLI name nor token ownership alone
	# authorizes suppressing another runner's claim removal.
	if [[ "$op" == "$_GH_AUDIT_ISSUE_EDIT_OP" &&
		("$caller_function" == "_issue_edit_signed" || "$caller_function" == "_issue_status") ]] &&
		[[ "$caller_script" == */agents/scripts/gh-write-helper.sh ||
			"$caller_script" == */.agents/scripts/gh-write-helper.sh ]] &&
		_gh_audit_verify_lifecycle_transition "$repo" "$number" "$before_json" "$after_json"; then
		flags_json='{"lifecycle_transition_verified":"v1-owned-current-state"}'
	fi
	# aidevops:trust-boundary — trusted-author NMR normalization is expected only
	# when the immutable snapshots show a pure NMR removal and live GitHub state
	# independently confirms both issue-author and current-token write authority.
	if [[ "$op" == "$_GH_AUDIT_ISSUE_EDIT_OP" && "$caller_function" == "_nmr_edit_issue_labels" ]] &&
		[[ "$caller_script" == */agents/scripts/pulse-nmr-approval.sh ||
			"$caller_script" == */.agents/scripts/pulse-nmr-approval.sh ]] &&
		_gh_audit_verify_trusted_author_nmr_transition "$repo" "$number" "$before_json" "$after_json"; then
		flags_json='{"trusted_author_nmr_verified":"v1-current-state"}'
	fi
	# aidevops:trust-boundary — a PR handoff removes an active worker status only
	# after full-loop opened a reviewable PR. Restrict the audit exemption to that
	# framework path and independently verify the resulting live lifecycle state.
	if [[ "$op" == "$_GH_AUDIT_ISSUE_EDIT_OP" ]] &&
		{ { [[ "$caller_function" == "_label_issue_in_review" ]] &&
			[[ "$caller_script" == */agents/scripts/full-loop-helper-commit.sh ||
				"$caller_script" == */.agents/scripts/full-loop-helper-commit.sh ]]; } ||
			{ [[ "$caller_function" == "main" ]] &&
				[[ "$caller_script" == */agents/scripts/full-loop-helper.sh ||
					"$caller_script" == */.agents/scripts/full-loop-helper.sh ]]; }; } &&
		_gh_audit_verify_full_loop_review_transition "$repo" "$number" "$before_json" "$after_json"; then
		flags_json='{"pr_review_handoff_verified":"v1-current-state"}'
	fi
	# aidevops:trust-boundary — the explicit CLI path must additionally prove an
	# open, non-draft closing PR and current actor ownership, never just a hint.
	if [[ "$op" == "$_GH_AUDIT_ISSUE_EDIT_OP" && "$caller_function" == "_issue_review_handoff" ]] &&
		[[ "$caller_script" == */agents/scripts/gh-write-helper.sh ||
			"$caller_script" == */.agents/scripts/gh-write-helper.sh ]] &&
		_gh_audit_verify_full_loop_review_transition "$repo" "$number" "$before_json" "$after_json" &&
		_gh_verify_owned_review_handoff_pr "$repo" "$number" "${_GH_REVIEW_HANDOFF_PR:-}"; then
		flags_json='{"pr_review_handoff_verified":"v2-owned-pr-current-state"}'
	fi
	# aidevops:trust-boundary — only the runtime projection after a persisted,
	# trusted blocked release may attest this transition; re-read GitHub.
	if [[ "$op" == "$_GH_AUDIT_ISSUE_EDIT_OP" && "$caller_function" == "_hrff_project_blocked_exit" ]] &&
		[[ "$caller_script" == */agents/scripts/headless-runtime-failure.sh ||
			"$caller_script" == */.agents/scripts/headless-runtime-failure.sh ]] &&
		_gh_audit_verify_worker_blocked_exit "$repo" "$number"; then
		flags_json='{"worker_blocked_exit_verified":"v1-release-persisted"}'
	fi
	# aidevops:trust-boundary — planning publication may remove its temporary
	# manual hold only after preserving publication:pending. Require an exact,
	# content-preserving transition and re-read the current issue so a generic
	# wrapper invocation cannot suppress an unrelated protected-label removal.
	if [[ "$op" == "$_GH_AUDIT_ISSUE_EDIT_OP" &&
		"$caller_function" == "_publication_reconcile_one" ]] &&
		[[ "$caller_script" == */agents/scripts/planning-publication-reconcile.sh ||
			"$caller_script" == */.agents/scripts/planning-publication-reconcile.sh ]] &&
		_gh_audit_verify_planning_publication_transition "$repo" "$number" "$before_json" "$after_json"; then
		flags_json='{"planning_publication_verified":"v1-current-state"}'
	fi

	GH_AUDIT_QUIET=true "$audit_helper" record \
		--op "$op" \
		--repo "$repo" \
		--number "$number" \
		--before-json "${before_json:-{\}}" \
		--after-json "${after_json:-{\}}" \
		--caller-script "${caller_script:-unknown}" \
		--caller-function "${caller_function:-unknown}" \
		--caller-line "${caller_line:-0}" \
		--flags-json "$flags_json" \
		2>/dev/null || true

	return 0
}

#######################################
# Verify a pure core-status replacement against current GitHub ownership.
# Active claims additionally require the exact live worker lease, not merely
# the shared token login. Missing/legacy ownership evidence stays reportable.
# Args: repo, issue number, before JSON, after JSON
#######################################
_gh_audit_verify_lifecycle_transition() {
	local repo="$1" number="$2" before_json="$3" after_json="$4"
	local actor="" issue_json="" permission="" comments="" leases=""
	local helper_dir="${BASH_SOURCE[0]%/*}"
	jq -en --arg array_type array --arg number_type number \
		--argjson before "$before_json" --argjson after "$after_json" '
		def core: test("^status:(available|queued|claimed|in-progress|in-review|done|blocked)$");
		$before.capture_status == "ok" and $after.capture_status == "ok"
		and ($before.labels | type) == $array_type and ($after.labels | type) == $array_type
		and ($before.assignees | type) == $array_type and ($before.assignees | length) == 1
		and $before.assignees == $after.assignees
		and ($before.title_len | type) == $number_type and ($before.body_len | type) == $number_type
		and $before.title_len == $after.title_len and $before.body_len == $after.body_len
		and ([$before.labels[] | select(core)] | length) == 1
		and ([$after.labels[] | select(core)] | length) == 1
		and (($before.labels - $after.labels) | length) == 1
		and (($after.labels - $before.labels) | length) == 1
		and all(($before.labels - $after.labels)[]; core)
		and all(($after.labels - $before.labels)[]; core)
	' >/dev/null 2>&1 || return 1
	actor=$(gh api user --jq .login 2>/dev/null) || return 1
	[[ -n "$actor" && "$actor" != null ]] || return 1
	permission=$(gh api "repos/${repo}/collaborators/${actor}/permission" --jq .permission 2>/dev/null) || return 1
	case "$permission" in admin | maintain | write) ;; *) return 1 ;; esac
	issue_json=$(gh api "repos/${repo}/issues/${number}" 2>/dev/null) || return 1
	jq -e --arg actor "$actor" --arg open "$_GH_AUDIT_OPEN_STATE" --argjson after "$after_json" '
		.pull_request == null and (.state == $open or .state == "closed")
		and $after.assignees == [$actor]
		and [.assignees[].login] == [$actor]
		and ([.labels[].name] | sort) == ($after.labels | sort)
		and (.title | length) == $after.title_len and (.body // "" | length) == $after.body_len
		and (if ($after.labels | index("status:done")) != null then .state == "closed" else .state == $open end)
	' <<<"$issue_json" >/dev/null 2>&1 || return 1
	if jq -e 'any(.labels[]; test("^status:(claimed|in-progress)$"))' <<<"$before_json" >/dev/null; then
		[[ -n "${AIDEVOPS_DISPATCH_LEASE_TOKEN:-}" && -n "${AIDEVOPS_PR_CHECKPOINT_SESSION:-}" ]] || return 1
		comments=$(gh api "repos/${repo}/issues/${number}/comments?per_page=100" --paginate --slurp 2>/dev/null |
			jq -ce 'add | arrays') || return 1
		leases=$(printf '%s\n%s\n' "$comments" "$comments" | jq -nc \
			--argjson now "$(date +%s)" --argjson max_age 1800 --argjson include_terminal false \
			-f "${helper_dir}/dispatch-lease-claims.jq" 2>/dev/null) || return 1
		jq -e --arg actor "$actor" --arg token "$AIDEVOPS_DISPATCH_LEASE_TOKEN" \
			--arg session "$AIDEVOPS_PR_CHECKPOINT_SESSION" --argjson now "$(date +%s)" '
			length == 1 and .[0].claim_author == $actor
			and .[0].lease_token == $token and .[0].session == $session
			and .[0].lease_phase == "ready"
			and .[0].lease_expires_at > $now
		' <<<"$leases" >/dev/null 2>&1 || return 1
	fi
	return 0
}

#######################################
# Independently verify the explicit handoff's closing PR and current owner.
# Args: repo, issue number, PR number. Fail closed on unavailable live reads.
# Precondition failures return 3, distinct from a failed write (1).
#######################################
_gh_review_handoff_failure() {
	local reason="$1"
	printf 'REVIEW_HANDOFF=%s\n' "$reason" >&2
	return 3
}

_gh_verify_owned_review_handoff_pr() {
	local repo="$1" number="$2" pr="$3"
	local actor="" issue_json="" pr_json="" reason="" default_branch=""
	local unavailable="api-unavailable"
	[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ &&
		"$number" =~ ^[1-9][0-9]*$ && "$pr" =~ ^[1-9][0-9]*$ ]] || {
		_gh_review_handoff_failure invalid-arguments; return 3
	}
	actor=$(gh api user --jq '.login' 2>/dev/null) || {
		_gh_review_handoff_failure api-unavailable; return 3
	}
	[[ -n "$actor" && "$actor" != "null" ]] || {
		_gh_review_handoff_failure api-unavailable; return 3
	}
	issue_json=$(gh api "repos/${repo}/issues/${number}" 2>/dev/null) || {
		_gh_review_handoff_failure api-unavailable; return 3
	}
	reason=$(jq -er --arg actor "$actor" --arg unavailable "$unavailable" --arg text_type string '
		if (.state | type) != $text_type or (.assignees | type) != "array" then $unavailable
		elif (.state | ascii_upcase) != "OPEN" then "issue-not-open"
		elif .pull_request != null then "issue-is-pr"
		elif ([.assignees[]?.login] | index($actor)) == null then "issue-not-assigned-to-actor"
		else "ok" end
	' <<<"$issue_json" 2>/dev/null) || reason="$unavailable"
	[[ "$reason" == ok ]] || { _gh_review_handoff_failure "$reason"; return 3; }
	pr_json=$(gh pr view "$pr" --repo "$repo" \
		--json state,isDraft,author,closingIssuesReferences,baseRefName,body 2>/dev/null) || {
		_gh_review_handoff_failure api-unavailable; return 3
	}
	# GitHub leaves closingIssuesReferences empty for PRs whose base is not the
	# default branch; resolve the default branch so the body can be used instead.
	if jq -e '(.closingIssuesReferences | arrays | length) == 0' <<<"$pr_json" >/dev/null 2>&1; then
		default_branch=$(gh api "repos/${repo}" --jq '.default_branch // ""' 2>/dev/null) || {
			_gh_review_handoff_failure api-unavailable; return 3
		}
	fi
	reason=$(jq -er --arg actor "$actor" --arg repo "$repo" --argjson number "$number" \
		--arg default_branch "$default_branch" --arg unavailable "$unavailable" --arg text_type string '
		if (.state | type) != $text_type or (.isDraft | type) != "boolean"
			or (.author.login | type) != $text_type or (.closingIssuesReferences | type) != "array"
		then $unavailable
		elif .state != "OPEN" then "pr-not-open"
		elif .isDraft then "pr-draft"
		elif .author.login != $actor then "pr-not-authored-by-actor"
		elif any(.closingIssuesReferences[]?;
			.number == $number
			and ((.repository.owner.login + "/" + .repository.name) | ascii_downcase) == ($repo | ascii_downcase))
		then "ok"
		elif $default_branch != "" and (.baseRefName | type) == $text_type
			and .baseRefName != $default_branch
			and ((.body // "") | test("(?im)^[ \\t]*(resolves|closes|fixes)[ \\t]+(" + ($repo | gsub("[.]"; "[.]")) + ")?#" + ($number | tostring) + "([^0-9]|$)"))
		then "ok"
		else "pr-missing-closing-reference" end
	' <<<"$pr_json" 2>/dev/null) || reason="$unavailable"
	[[ "$reason" == ok ]] || { _gh_review_handoff_failure "$reason"; return 3; }
	return 0
}

#######################################
# Verify that a full-loop PR handoff changed only the active worker status.
# Args: repo, issue number, before JSON, after JSON
# Returns: 0 only for a comparable in-progress -> in-review transition whose
# current remote state still reflects the completed handoff.
#######################################
_gh_audit_verify_full_loop_review_transition() {
	local repo="$1"
	local number="$2"
	local before_json="$3"
	local after_json="$4"
	local issue_json=""
	local active_status="status:in-progress"
	local review_status="status:in-review"
	local capture_ok="ok"
	local open_state="$_GH_AUDIT_OPEN_STATE"

	[[ -n "$repo" && "$number" =~ ^[0-9]+$ ]] || return 1
	jq -e -n --arg active "$active_status" --arg review "$review_status" --arg capture_ok "$capture_ok" \
		--argjson before "$before_json" --argjson after "$after_json" '
		($before.capture_status // $capture_ok) == $capture_ok
		and ($after.capture_status // $capture_ok) == $capture_ok
		and ([$before.labels[]?] | index($active) != null)
		and ([$before.labels[]?] | index($review) == null)
		and ([$after.labels[]?] | index($active) == null)
		and ([$after.labels[]?] | index($review) != null)
	' >/dev/null 2>&1 || return 1

	issue_json=$(gh api "repos/${repo}/issues/${number}" 2>/dev/null) || return 1
	printf '%s\n' "$issue_json" | jq -e --arg active "$active_status" --arg review "$review_status" --arg open "$open_state" '
		(.state | strings | ascii_downcase) == $open
		and ([.labels[]?.name] | index($review) != null)
		and ([.labels[]?.name] | index($active) == null)
	' >/dev/null 2>&1 || return 1
	return 0
}

_gh_audit_verify_worker_blocked_exit() {
	local repo="$1" number="$2"
	local issue_json="" comments_json="" actor=""
	[[ -n "$repo" && "$number" =~ ^[0-9]+$ ]] || return 1
	issue_json=$(gh api "repos/${repo}/issues/${number}" 2>/dev/null) || return 1
	jq -e --arg open "$_GH_AUDIT_OPEN_STATE" '.state == $open and .pull_request == null
		and ([.labels[]?.name] | index("status:blocked") != null)
		and ([.labels[]?.name | select(. == "status:in-progress" or . == "status:queued" or . == "status:claimed")] | length == 0)
	' <<<"$issue_json" >/dev/null 2>&1 || return 1
	comments_json=$(gh api "repos/${repo}/issues/${number}/comments?per_page=100" --paginate --slurp 2>/dev/null |
		jq -ce 'add | arrays') || return 1
	actor=$(gh api user --jq .login 2>/dev/null) || return 1
	# shellcheck source=./terminal-blocker-circuit.sh
	source "${BASH_SOURCE[0]%/*}/terminal-blocker-circuit.sh"
	# Circuit markers alone do not prove that CLAIM_RELEASED was persisted.
	comments_json=$(jq -c 'map(select((.body // "") | test("(?m)^CLAIM_RELEASED reason=blocked |^DISPATCH_CLAIM ")))' <<<"$comments_json") || return 1
	TERMINAL_BLOCKER_SELF_LOGIN="$actor" terminal_blocker_has_current_hold "$comments_json"
	return $?
}

#######################################
# Verify that planning publication released only its temporary manual hold.
# Args: repo, issue number, before JSON, after JSON
# Returns: 0 only for a comparable no-auto-dispatch removal that retains the
# publication blocker and is still reflected by the current remote issue.
#######################################
_gh_audit_verify_planning_publication_transition() {
	local repo="$1"
	local number="$2"
	local before_json="$3"
	local after_json="$4"
	local issue_json=""
	local manual_hold="no-auto-dispatch"
	local publication_hold="publication:pending"
	local auto_dispatch="auto-dispatch"
	local open_state="$_GH_AUDIT_OPEN_STATE"

	[[ -n "$repo" && "$number" =~ ^[0-9]+$ ]] || return 1
	jq -e -n --arg manual "$manual_hold" --arg publication "$publication_hold" \
		--arg auto "$auto_dispatch" --argjson before "$before_json" --argjson after "$after_json" '
		($before.capture_status // "ok") == "ok"
		and ($after.capture_status // "ok") == "ok"
		and $before.title_len == $after.title_len
		and $before.body_len == $after.body_len
		and ([$before.labels[]?] | index($manual) != null)
		and ([$before.labels[]?] | index($publication) != null)
		and ([$after.labels[]?] | index($manual) == null)
		and ([$after.labels[]?] | index($publication) != null)
		and ([$after.labels[]?] | index($auto) != null)
	' >/dev/null 2>&1 || return 1

	issue_json=$(gh api "repos/${repo}/issues/${number}" 2>/dev/null) || return 1
	printf '%s\n' "$issue_json" | jq -e --arg manual "$manual_hold" \
		--arg publication "$publication_hold" --arg auto "$auto_dispatch" --arg open "$open_state" '
		(.state | strings | ascii_downcase) == $open
		and ([.labels[]?.name] | index($manual) == null)
		and ([.labels[]?.name] | index($publication) != null)
		and ([.labels[]?.name] | index($auto) != null)
	' >/dev/null 2>&1 || return 1
	return 0
}

#######################################
# Verify an audited trusted-author NMR normalization against live GitHub state.
# Args: repo, issue number, before JSON, after JSON
# Returns: 0 only for a comparable NMR removal by a write-authorized actor on a
# write-authorized author's issue; 1 for incomplete or untrusted evidence.
#######################################
_gh_audit_verify_trusted_author_nmr_transition() {
	local repo="$1"
	local number="$2"
	local before_json="$3"
	local after_json="$4"
	local issue_json=""
	local issue_identity=""
	local issue_author=""
	local issue_association=""
	local issue_author_type=""
	local current_actor=""

	[[ -n "$repo" && "$number" =~ ^[0-9]+$ ]] || return 1
	declare -F _gh_actor_has_repo_write_authority >/dev/null 2>&1 || return 1
	jq -e -n --arg nmr "$_GH_AUDIT_NMR_LABEL" \
		--argjson before "$before_json" --argjson after "$after_json" '
		($before.capture_status // "ok") == "ok"
		and ($after.capture_status // "ok") == "ok"
		and ([$before.labels[]?] | index($nmr) != null)
		and ([$after.labels[]?] | index($nmr) == null)
	' >/dev/null 2>&1 || return 1

	issue_json=$(gh api "repos/${repo}/issues/${number}" 2>/dev/null) || return 1
	printf '%s\n' "$issue_json" | jq -e --arg nmr "$_GH_AUDIT_NMR_LABEL" '
		([.labels[]?.name] | index($nmr) == null)
		and ([.labels[]?.name] | index("external-contributor") == null)
	' >/dev/null 2>&1 || return 1
	issue_identity=$(printf '%s\n' "$issue_json" | jq -r '
		if (.user.login // "") != "" and (.author_association // "") != ""
		then [(.user.login // ""), (.author_association // ""), (.user.type // "")] | @tsv
		else error("missing issue identity") end
	' 2>/dev/null) || return 1
	IFS=$'\t' read -r issue_author issue_association issue_author_type <<<"$issue_identity"
	[[ -n "$issue_author" && -n "$issue_association" ]] || return 1
	if [[ "$issue_author_type" != "Bot" ]]; then
		_gh_actor_has_repo_write_authority "$repo" "$issue_author" "$issue_association" >/dev/null 2>&1 || return 1
	fi

	current_actor=$(gh api user --jq '.login // empty' 2>/dev/null) || return 1
	[[ -n "$current_actor" ]] || return 1
	_gh_actor_has_repo_write_authority "$repo" "$current_actor" "COLLABORATOR" >/dev/null 2>&1 || return 1
	return 0
}

#######################################
# Return success when an issue edit contains at least one label delta. A failed
# native edit may have partially converged before rejecting an already-absent
# removal, so the validated REST delta path is safe to reconcile once.
_gh_issue_edit_has_label_deltas() {
	local arg=""
	for arg in "$@"; do
		case "${arg%%=*}" in
		--add-label | --remove-label) return 0 ;;
		esac
	done
	return 1
}

#######################################
# True when the gh issue edit args carry a --body/--body-file value.
#######################################
_gh_edit_args_have_body() {
	local _a
	for _a in "$@"; do
		case "$_a" in
		--body | -b | --body=* | --body-file | -F | --body-file=*) return 0 ;;
		esac
	done
	return 1
}

#######################################
# GH#41040: load the live body of the public issue/PR being edited, so the
# guard scans only submitted lines that are not already public. REST keeps
# GraphQL free, and issues/<N> also serves PR bodies. Private targets are
# skipped because the guard passes them unscanned. The read is bound to
# github.com and skipped when GH_HOST points the write elsewhere. Any failure
# leaves the baseline unset, so the guard keeps the full scan (fail closed).
# Arguments: gh edit argv, after repo pinning
# Sets: _GH_GUARD_BASELINE_SET, _GH_GUARD_BASELINE_BODY
#######################################
_gh_guard_load_body_baseline() {
	local num="" repo="" body=""
	_GH_GUARD_BASELINE_SET=0
	_GH_GUARD_BASELINE_BODY=""
	_gh_edit_args_have_body "$@" || return 0
	[[ -z "${GH_HOST:-}" || "${GH_HOST}" == "github.com" ]] || return 0
	num="$(_gh_extract_number_from_args "$@")"
	repo="$(_gh_extract_repo_from_args "$@")"
	[[ "$num" =~ ^[0-9]+$ && "$repo" =~ ^[^/[:space:]]+/[^/[:space:]]+$ ]] || return 0
	command -v privacy_is_target_public >/dev/null 2>&1 || return 0
	privacy_is_target_public "https://github.com/${repo}.git" || return 0
	body="$(_rest_api_call read gh api "repos/${repo}/issues/${num}" --hostname github.com --jq '.body // ""' 2>/dev/null)" || return 0
	_GH_GUARD_BASELINE_BODY="$body"
	_GH_GUARD_BASELINE_SET=1
	return 0
}

#######################################
# GH#41040: privacy-guard an issue/PR edit. Body lines that the live public
# body already contains are not new disclosure; titles stay fully scanned.
# The baseline is cleared whatever the outcome.
# Arguments: gh edit argv, after repo pinning
# Returns: the guard's status
#######################################
_gh_guard_public_edit_args() {
	local rc=0
	_gh_guard_load_body_baseline "$@"
	_gh_guard_public_write_args "$@" || rc=$?
	_GH_GUARD_BASELINE_SET=0
	_GH_GUARD_BASELINE_BODY=""
	return "$rc"
}

#######################################
# gh_issue_edit_safe — drop-in replacement for gh issue edit.
# Validates --title/--body before delegating. Rejects empty/stub values.
# Records an audit event to gh-audit.log on success.
# All arguments are forwarded to gh issue edit on success.
# Returns 1 with stderr message on validation failure.
#######################################
_gh_snapshot_target_repo() {
	local _r=""
	_r="$(_gh_extract_repo_from_args "$@")"
	if [[ -z "$_r" ]] && command -v _gh_resolve_target_repo >/dev/null 2>&1; then
		if _gh_resolve_target_repo "$@" 2>/dev/null; then
			_r="${_GH_TARGET_REPO:-}"
		fi
	fi
	printf '%s' "$_r"
	return 0
}

gh_issue_edit_safe() {
	local _gh_op="gh issue edit"
	_gh_wrapper_enter_cleanup_scope
	gh_record_call graphql gh_issue_edit_safe 2>/dev/null || true
	if ! _gh_wrapper_normalize_stdin_body_file "$@"; then
		_gh_edit_audit_rejection "$_gh_op" "$_GH_EDIT_REJECTION_REASON" "$@"
		return 1
	fi
	set -- "${_GH_WRAPPER_BODY_FILE_ARGS[@]}"
	if ! _gh_validate_edit_args "$@"; then
		_gh_edit_audit_rejection "$_gh_op" "$_GH_EDIT_REJECTION_REASON" "$@"
		return 1
	fi
	_gh_wrapper_pin_target_repo "$_gh_op" "$@" || return 1
	set -- "${_GH_WRAPPER_TARGET_ARGS[@]}"
	if ! _gh_guard_public_edit_args "$@"; then
		return 1
	fi
	local _num _repo _before _after
	_num="$(_gh_extract_number_from_args "$@")"
	_repo="$(_gh_extract_repo_from_args "$@")"
	_before="$(_gh_audit_fetch_issue_state_json "$_num" "$_repo")"
	local _snap_repo
	_snap_repo="$(_gh_snapshot_target_repo "$@")"
	gh issue edit "$@"
	local _exit=$?
	if [[ $_exit -ne 0 ]]; then
		if _rest_should_fallback; then
			print_info "[INFO] gh-wrapper: GraphQL exhausted, falling back to REST for issue edit"
			_rest_issue_edit "$@"
			_exit=$?
		elif _gh_issue_edit_has_label_deltas "$@"; then
			print_info "[INFO] gh-wrapper: reconciling failed issue-label edit through validated REST deltas"
			_rest_issue_edit "$@"
			_exit=$?
		fi
	fi
	if [[ "$_exit" -eq 0 ]] && command -v _rest_issue_list_snapshot_invalidate >/dev/null 2>&1; then
		_rest_issue_list_snapshot_invalidate "${_snap_repo:-$_repo}"
	fi
	_after="$(_gh_audit_fetch_issue_state_json "$_num" "$_repo")"
	_gh_audit_record_op "$_GH_AUDIT_ISSUE_EDIT_OP" "$_repo" "$_num" "$_before" "$_after" \
		"$(_gh_audit_caller_frame script)" "$(_gh_audit_caller_frame function)" "$(_gh_audit_caller_frame line)"
	return "$_exit"
}

#######################################
# GH#33539: find a negated GitHub closing keyword in PR body text.
# GitHub parses `close/fix/resolve` + issue reference as closure intent even
# under negation ("Do not close #123"), so merging closes the issue anyway.
# Fenced code blocks and inline code spans are ignored, matching GitHub.
# Args: $1 = body text
# Output: first offending phrase on stdout
# Exit: 0 found, 1 clean
#######################################
# shellcheck source=./gh-closing-reference-lib.sh
source "${_SHARED_GH_WRAPPERS_SAFE_EDIT_DIR}/gh-closing-reference-lib.sh"

# GH#36174: merge-time defence for creation-wrapper bypasses. This is a
# read-only check: callers hold the PR and use their existing repair route.
# Args: $1=PR JSON (body, closingIssuesReferences), $2=repository slug
# Output: one diagnostic on failure. Returns: 0=safe, 1=contradiction/unavailable
_gh_pr_merge_closure_check() {
	local pr_json="$1" repo_slug="$2"
	local body_text="" stripped="" contradiction=""
	local backtick=$'\x60'
	if ! printf '%s' "$pr_json" | jq -e '
		(.body | type) == "string" and ((.closingIssuesReferences | arrays | length) >= 0)
		and all(.closingIssuesReferences[]; (.number | type) == "number")
	' >/dev/null 2>&1; then
		printf '%s\n' 'closing-reference metadata unavailable'
		return 1
	fi
	body_text=$(printf '%s' "$pr_json" | jq -r '.body') || return 1
	if _gh_pr_body_negated_closing_ref "$body_text" >/dev/null; then
		printf '%s\n' 'negated closing reference in PR body (GH#33539)'
		return 1
	fi
	local undeclared=""
	if undeclared=$(_gh_pr_body_undeclared_closing_ref "$body_text" "$repo_slug"); then
		printf 'closing keyword in prose for %s has no Resolves/Fixes/Closes declaration (GH#40026)\n' "$undeclared"
		return 1
	fi
	# GH#40752: a checkpoint declares unfinished work; only For #N keeps it open.
	local native_closing=""
	native_closing=$(printf '%s' "$pr_json" | jq -r '[.closingIssuesReferences[].number | "#" + tostring] | join(", ")') || return 1
	if [[ -n "$native_closing" ]] && _gh_pr_body_declares_checkpoint "$body_text" >/dev/null; then
		printf 'body declares a checkpoint but natively closes %s (GH#40752)\n' "$native_closing"
		return 1
	fi
	stripped=$(printf '%s\n' "$body_text" |
		awk '/^[[:space:]]*(```|~~~)/ { fenced = !fenced; next } !fenced' |
		sed -E "s/${backtick}[^${backtick}]*${backtick}//g")
	contradiction=$(printf '%s' "$pr_json" | jq -r --arg body "$stripped" --arg repo "$repo_slug" '
		[ $body | split("\n")[]
		  | scan("(?i)^[[:space:]]*(?:For|Ref):?[[:space:]]+(?:([a-z0-9_.-]+/[a-z0-9_.-]+))?#([0-9]+)")
		  | {repo: (.[0] // $repo), number: (.[1] | tonumber)} ] as $nonclosing
		| [.closingIssuesReferences[] as $ref
		   | ($ref.repository | .nameWithOwner //
		       (if .owner.login and .name then .owner.login + "/" + .name else $repo end)) as $ref_repo
		   | $nonclosing[]
		   | select(.number == $ref.number and
		       (.repo | ascii_downcase) == ($ref_repo | ascii_downcase))
		   | .number] | unique | map("#" + tostring) | join(", ")
	') || return 1
	if [[ -n "$contradiction" ]]; then
		printf 'For/Ref contradicts native closing references: %s\n' "$contradiction"
		return 1
	fi
	return 0
}

# Repair body-only contradictions without manufacturing review feedback. Keep
# code examples and unrelated valid closing references intact. The caller still
# holds this merge pass, so the next pass reads fresh GitHub closing metadata.
# Args: $1=PR number, $2=repository slug, $3=PR JSON
_gh_pr_repair_merge_closure() {
	local pr_number="$1" repo_slug="$2" pr_json="$3"
	local body_text="" discovery_body="" offending="" phrases="" repaired="" body_file="" repair_rc=0
	body_text=$(printf '%s' "$pr_json" | jq -er '.body | strings') || return 1
	discovery_body="$body_text"
	while offending=$(_gh_pr_body_negated_closing_ref "$discovery_body"); do
		# Inline-code stripping can produce a phrase absent from the raw body.
		# Leave unsupported repairs to the caller rather than looping forever.
		[[ "$discovery_body" == *"$offending"* ]] || return 1
		phrases+="${offending}"$'\n'
		discovery_body="${discovery_body//"$offending"/The issue remains open.}"
	done
	command -v python3 >/dev/null 2>&1 || return 1
	# shellcheck disable=SC2016 # Literal Python regexes contain Markdown backticks, not shell substitutions.
	repaired=$(printf '%s' "$pr_json" | python3 -c '
import json, re, sys
pr = json.load(sys.stdin)
repo, phrases = sys.argv[1].lower(), sys.argv[2].splitlines()
repo_field, number_field = "repo", "number"
body = pr["body"]
# Use the same fence and inline-code exclusions as GH#33539.
chunks, fenced = [], False
for line in body.splitlines(keepends=True):
    if re.match(r"^\s*(```|~~~)", line):
        fenced = not fenced
        chunks.append((False, line))
    elif fenced:
        chunks.append((False, line))
    else:
        chunks.extend((i % 2 == 0, text) for i, text in enumerate(re.split(r"(`[^`]*`)", line)))
prose = "".join(text if editable else "\n" for editable, text in chunks)
ref = r"(?:(?P<repo>[\w.-]+/[\w.-]+))?#(?P<number>[0-9]+)"
nonclosing = {(m.group(repo_field).lower() if m.group(repo_field) else repo, int(m.group(number_field)))
              for m in re.finditer(r"\b(?:For|Ref):?\s+" + ref, prose, re.I)}
native = set()
for issue in pr["closingIssuesReferences"]:
    repository = issue.get("repository") or {}
    slug = repository.get("nameWithOwner")
    if not slug and repository.get("owner", {}).get("login") and repository.get("name"):
        slug = repository["owner"]["login"] + "/" + repository["name"]
    native.add(((slug or repo).lower(), issue[number_field]))
targets = nonclosing & native
closing = re.compile(r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?):?\s+" + ref, re.I)
def neutralize(match):
    identity = ((match.group(repo_field) or repo).lower(), int(match.group(number_field)))
    return "Ref " + (match.group(repo_field) or "") + "#" + match.group(number_field) if identity in targets else match.group(0)
result = []
for editable, text in chunks:
    if editable:
        for phrase in phrases:
            text = text.replace(phrase, "leave the issue open")
        text = closing.sub(neutralize, text)
    result.append(text)
sys.stdout.write("".join(result))
' "$repo_slug" "$phrases") || return 1
	[[ "$repaired" != "$body_text" ]] || return 1
	# Validate the proposed body before any write; cross-line or unsupported
	# references that cannot be repaired safely stay held and use normal routing.
	local repaired_json=""
	repaired_json=$(printf '%s' "$pr_json" | jq --arg body "$repaired" '.body = $body | .closingIssuesReferences = []') || return 1
	_gh_pr_merge_closure_check "$repaired_json" "$repo_slug" >/dev/null || return 1
	body_file=$(mktemp) || return 1
	printf '%s\n' "$repaired" >"$body_file"
	gh_pr_edit_safe "$pr_number" --repo "$repo_slug" --body-file "$body_file" >/dev/null 2>&1 || repair_rc=$?
	rm -f "$body_file"
	return "$repair_rc"
}

#######################################
# GH#33539: reject managed PR create/edit bodies whose negated closing keyword
# GitHub would still treat as a closing reference. Issue bodies/comments are
# not checked: only PR bodies feed closingIssuesReferences.
# Args: the argument list passed to gh pr create/edit
# Returns: 0 clean or no body, 1 rejected (stderr + _GH_EDIT_REJECTION_REASON)
#######################################
# _gh_validate_pr_closing_keywords is shared with the PATH shim above.

#######################################
# gh_pr_edit_safe — drop-in replacement for gh pr edit.
# Validates --title/--body before delegating. Rejects empty/stub values.
# Records an audit event to gh-audit.log on success.
# All arguments are forwarded to gh pr edit on success.
# Returns 1 with stderr message on validation failure.
#######################################
gh_pr_edit_safe() {
	local _gh_op="gh pr edit"
	_gh_wrapper_enter_cleanup_scope
	gh_record_call graphql gh_pr_edit_safe 2>/dev/null || true
	if ! _gh_wrapper_normalize_stdin_body_file "$@"; then
		_gh_edit_audit_rejection "$_gh_op" "$_GH_EDIT_REJECTION_REASON" "$@"
		return 1
	fi
	set -- "${_GH_WRAPPER_BODY_FILE_ARGS[@]}"
	if command -v _gh_wrapper_auto_sig >/dev/null 2>&1; then
		_gh_wrapper_auto_sig "$@"
		set -- "${_GH_WRAPPER_SIG_MODIFIED_ARGS[@]}"
	fi
	if ! _gh_validate_edit_args "$@"; then
		_gh_edit_audit_rejection "$_gh_op" "$_GH_EDIT_REJECTION_REASON" "$@"
		return 1
	fi
	_gh_wrapper_pin_target_repo "$_gh_op" "$@" || return 1
	set -- "${_GH_WRAPPER_TARGET_ARGS[@]}"
	local _GH_PR_IDENTITY_ORIGIN="edit"
	if ! _gh_validate_pr_closing_keywords "$@"; then
		_gh_edit_audit_rejection "$_gh_op" "$_GH_EDIT_REJECTION_REASON" "$@"
		return 1
	fi
	if ! _gh_guard_public_edit_args "$@"; then
		return 1
	fi
	local _num _repo _before _after
	_num="$(_gh_extract_number_from_args "$@")"
	_repo="$(_gh_extract_repo_from_args "$@")"
	_before="$(AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 _gh_audit_fetch_pr_state_json "$_num" "$_repo")"
	gh pr edit "$@"
	local _exit=$?
	if [[ "$_exit" -eq 0 ]] && command -v _rest_pr_view_cache_invalidate >/dev/null 2>&1; then
		_rest_pr_view_cache_invalidate "$_repo" "$_num" || true
	fi
	_after="$(AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 _gh_audit_fetch_pr_state_json "$_num" "$_repo")"
	_gh_audit_record_op "pr_edit" "$_repo" "$_num" "$_before" "$_after" \
		"$(_gh_audit_caller_frame script)" "$(_gh_audit_caller_frame function)" "$(_gh_audit_caller_frame line)"
	return "$_exit"
}

#######################################
# gh_issue_close_safe — close a GitHub issue with audit logging.
# Records before/after state in gh-audit.log. Comment-bearing close calls are
# signed before the native one-shot close so retries cannot double-post.
# All arguments are forwarded to gh issue close.
# Returns the exit code of the underlying gh command.
#######################################
gh_issue_close_safe() {
	_gh_wrapper_enter_cleanup_scope
	gh_record_call graphql gh_issue_close_safe 2>/dev/null || true
	if command -v _gh_wrapper_auto_sig >/dev/null 2>&1; then
		_gh_wrapper_auto_sig "$@"
		set -- "${_GH_WRAPPER_SIG_MODIFIED_ARGS[@]}"
	fi
	local _num _repo _before _after
	_num="$(_gh_extract_number_from_args "$@")"
	_repo="$(_gh_extract_repo_from_args "$@")"
	_before="$(_gh_audit_fetch_issue_state_json "$_num" "$_repo")"
	local _snap_repo
	_snap_repo="$(_gh_snapshot_target_repo "$@")"
	gh issue close "$@"
	local _exit=$?
	if [[ "$_exit" -eq 0 ]] && command -v _rest_issue_list_snapshot_invalidate >/dev/null 2>&1; then
		_rest_issue_list_snapshot_invalidate "${_snap_repo:-$_repo}"
	fi
	_after="$(_gh_audit_fetch_issue_state_json "$_num" "$_repo")"
	_gh_audit_record_op "issue_close" "$_repo" "$_num" "$_before" "$_after" \
		"$(_gh_audit_caller_frame script)" "$(_gh_audit_caller_frame function)" "$(_gh_audit_caller_frame line)"
	return "$_exit"
}

#######################################
# gh_issue_reopen_safe — reopen a GitHub issue with audit logging.
# Records before/after state in gh-audit.log.
# All arguments are forwarded to gh issue reopen.
# Returns the exit code of the underlying gh command.
#######################################
gh_issue_reopen_safe() {
	gh_record_call graphql gh_issue_reopen_safe 2>/dev/null || true
	local _num _repo _before _after
	_num="$(_gh_extract_number_from_args "$@")"
	_repo="$(_gh_extract_repo_from_args "$@")"
	_before="$(_gh_audit_fetch_issue_state_json "$_num" "$_repo")"
	local _snap_repo
	_snap_repo="$(_gh_snapshot_target_repo "$@")"
	gh issue reopen "$@"
	local _exit=$?
	if [[ "$_exit" -eq 0 ]] && command -v _rest_issue_list_snapshot_invalidate >/dev/null 2>&1; then
		_rest_issue_list_snapshot_invalidate "${_snap_repo:-$_repo}"
	fi
	_after="$(_gh_audit_fetch_issue_state_json "$_num" "$_repo")"
	_gh_audit_record_op "issue_reopen" "$_repo" "$_num" "$_before" "$_after" \
		"$(_gh_audit_caller_frame script)" "$(_gh_audit_caller_frame function)" "$(_gh_audit_caller_frame line)"
	return "$_exit"
}

#######################################
# gh_pr_close_safe — close a GitHub PR with audit logging.
# Records before/after state in gh-audit.log.
# All arguments are forwarded to gh pr close.
# Returns the exit code of the underlying gh command.
#######################################
gh_pr_close_safe() {
	gh_record_call graphql gh_pr_close_safe 2>/dev/null || true
	local _num _repo _before _after
	_num="$(_gh_extract_number_from_args "$@")"
	_repo="$(_gh_extract_repo_from_args "$@")"
	_before="$(_gh_audit_fetch_pr_state_json "$_num" "$_repo")"
	gh pr close "$@"
	local _exit=$?
	_after="$(_gh_audit_fetch_pr_state_json "$_num" "$_repo")"
	_gh_audit_record_op "pr_close" "$_repo" "$_num" "$_before" "$_after" \
		"$(_gh_audit_caller_frame script)" "$(_gh_audit_caller_frame function)" "$(_gh_audit_caller_frame line)"
	return "$_exit"
}

#######################################
# gh_pr_merge_safe — merge a GitHub PR with audit logging.
# Records before/after state in gh-audit.log.
# All arguments are forwarded to gh pr merge.
# Returns the exit code of the underlying gh command.
#######################################
gh_pr_merge_safe() {
	gh_record_call graphql gh_pr_merge_safe 2>/dev/null || true
	local _num _repo _before _after
	_num="$(_gh_extract_number_from_args "$@")"
	_repo="$(_gh_extract_repo_from_args "$@")"
	_before="$(_gh_audit_fetch_pr_state_json "$_num" "$_repo")"
	gh pr merge "$@"
	local _exit=$?
	_after="$(_gh_audit_fetch_pr_state_json "$_num" "$_repo")"
	_gh_audit_record_op "pr_merge" "$_repo" "$_num" "$_before" "$_after" \
		"$(_gh_audit_caller_frame script)" "$(_gh_audit_caller_frame function)" "$(_gh_audit_caller_frame line)"
	return "$_exit"
}
