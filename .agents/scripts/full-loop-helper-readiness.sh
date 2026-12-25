#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Full-Loop Readiness -- exact-head remote evidence and pre-merge gates
# =============================================================================
# Sub-library for full-loop-helper-commit.sh. Function bodies retain caller-owned
# state, transition locks, API backpressure, check classification and authority.
#
# Usage: source "${_FULL_LOOP_COMMIT_DIR}/full-loop-helper-readiness.sh"
#
# Dependencies:
#   - full-loop-helper-commit.sh constants and sibling includes
#   - shared-constants.sh logging and exact-check helpers
#   - full-loop state/merge helpers supplied by the orchestrator
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_FULL_LOOP_READINESS_LIB_LOADED:-}" ]] && return 0
_FULL_LOOP_READINESS_LIB_LOADED=1

# Preserve a custom caller SCRIPT_DIR; authority diagnostics use the source path.
if [[ -z "${_FULL_LOOP_COMMIT_DIR:-}" ]]; then
	_FULL_LOOP_COMMIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	SCRIPT_DIR="$_FULL_LOOP_COMMIT_DIR"
fi

# GH#39027: printed approval commands need approval_cli_prefix even when this
# module is sourced without shared-constants.sh.
if ! declare -F approval_cli_prefix >/dev/null 2>&1; then
	# shellcheck source=./shared-approval-cli.sh
	source "$(dirname "${BASH_SOURCE[0]}")/shared-approval-cli.sh"
fi

# shellcheck source=./review-thread-gate-lib.sh
source "${_FULL_LOOP_COMMIT_DIR}/review-thread-gate-lib.sh"

_FULL_LOOP_BLOCKER_REVIEW_BOT="review-bot"
# jq definition shared by both required-check sources: a required context
# with no reported run at the PR head is pending, never absent (GH#38914).
_FULL_LOOP_MISSING_CHECK_JQ='def missing_check: {name: ., state: "MISSING", bucket: "pending"};'

# --- Pre-Merge Gate ---

# Pre-merge gate (GH#17541) — deterministic enforcement of review-bot-gate
# before any PR merge. Workers MUST call this before `gh pr merge`.
# Models the pulse-wrapper.sh pattern (line 8243-8262) for the worker merge path.
#
# Usage: full-loop-helper.sh pre-merge-gate <PR_NUMBER> [REPO]
# Exit codes: 0 = safe to merge, 1 = gate failed (do NOT merge)
_full_loop_persist_pr_check_evidence() {
	local status="$1"
	local head_sha="$2"
	local evidence="${3:-}"
	command -v load_state >/dev/null 2>&1 || return 0
	command -v save_state >/dev/null 2>&1 || return 0
	[[ -f "${STATE_FILE:-}" ]] || return 0
	command -v _full_loop_acquire_transition_lock >/dev/null 2>&1 || return 1
	_full_loop_acquire_transition_lock || return 1
	load_state || {
		_full_loop_release_transition_lock
		return 1
	}
	PR_CHECK_STATUS="$status"
	PR_CHECK_HEAD="$head_sha"
	PR_CHECK_EVIDENCE="$evidence"
	if ! save_state "${CURRENT_PHASE:-pr-review}" "$SAVED_PROMPT" "${PR_NUMBER:-}" "$STARTED_AT"; then
		_full_loop_release_transition_lock
		return 1
	fi
	_full_loop_release_transition_lock
	return 0
}

_full_loop_local_admission_evidence() {
	local diagnostics="$1" line=""
	while IFS= read -r line; do
		case "$line" in
		'gh_pr_checks_exact_json: [gh-transport] '*)
			# The exact-check wrapper adds only this bounded trusted prefix. Strip
			# it before parsing the transport evidence so the deadline survives
			# without accepting arbitrary text containing a transport marker.
			line="${line#gh_pr_checks_exact_json: }"
			;;
		esac
		case "$line" in
		'[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission '*)
			FULL_LOOP_PRE_MERGE_BLOCKER_KIND="${line#*error_kind=}"
			FULL_LOOP_PRE_MERGE_BLOCKER_KIND="${FULL_LOOP_PRE_MERGE_BLOCKER_KIND%% *}"
			FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL="retry-when-capacity-returns"
			[[ ! "$line" =~ retry_at=([0-9]+([.][0-9]+)?) ]] || FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL="${BASH_REMATCH[1]}"
			FULL_LOOP_REQUIRED_CHECKS_ERROR_EVIDENCE="$FULL_LOOP_PRE_MERGE_BLOCKER_KIND"
			FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL="$line"
			return 0
			;;
		esac
	done <<<"$diagnostics"
	return 1
}

#######################################
# Build gh-pr-checks-shaped evidence for resolved required contexts from REST
# check-runs on the exact PR head (GH#37923). A required context with no run is
# reported pending, never absent. Latest run per name wins.
# Args: $1=repo_slug, $2=head_sha, $3=newline-delimited required contexts
# Output: JSON array of {name,state,bucket}
# Returns: 0=built, 1=head/read/parse failure
#######################################
_full_loop_required_checks_from_check_runs() {
	local repo="$1" head_sha="$2" contexts="$3"
	local runs="" contexts_json=""
	[[ "$head_sha" =~ ^[0-9a-fA-F]{6,64}$ && -n "$contexts" ]] || return 1
	runs=$(gh api --paginate "repos/${repo}/commits/${head_sha}/check-runs?per_page=100" \
		--jq '.check_runs[] | {id,name,status,conclusion,head_sha}' 2>/dev/null) || return 1
	contexts_json=$(printf '%s\n' "$contexts" | jq -R -s -c 'split("\n") | map(select(length > 0))') || return 1
	printf '%s\n' "$runs" | jq -s -c --arg head "$head_sha" --argjson contexts "$contexts_json" "${_FULL_LOOP_MISSING_CHECK_JQ}"'
		def classify:
			if .status != "completed" then {state: "IN_PROGRESS", bucket: "pending"}
			elif .conclusion == "success" then {state: "SUCCESS", bucket: "pass"}
			elif .conclusion == "skipped" then {state: "SKIPPED", bucket: "skipping"}
			elif .conclusion == "cancelled" then {state: "CANCELLED", bucket: "cancel"}
			else {state: ((.conclusion // "UNKNOWN") | ascii_upcase), bucket: "fail"} end;
		[.[] | select(.head_sha == $head)] as $runs
		| [$contexts[] as $c
			| ([$runs[] | select(.name == $c)] | sort_by(.id) | last) as $r
			| if $r == null then ($c | missing_check)
			  else ({name: $c} + ($r | classify)) end]'
	return $?
}

# A PR to a non-default base is gated by that base's requirements, not the
# default branch's contexts (which never run there, GH#42602). A base lookup
# failure keeps the default-branch behaviour.
_full_loop_pr_base_required_contexts() {
	local repo="$1"
	local pr_number="$2"
	local pr_base_ref=""
	# An unknown PR base must not select the resolver's default-branch fallback.
	# Preserve transport diagnostics so local admission deferrals remain retryable.
	pr_base_ref=$(gh api "repos/${repo}/pulls/${pr_number}" --jq '.base.ref // ""') || return 1
	[[ "$pr_base_ref" =~ ^[A-Za-z0-9._/-]+$ ]] || return 1
	_required_contexts_for_default_branch "$repo" "$pr_base_ref"
	return $?
}

_full_loop_query_required_checks() {
	local pr_number="$1"
	local repo="$2"
	local pr_head_ref="$3"
	local head_sha="${4:-}"
	local required_contexts=""
	local required_contexts_rc=0
	local required_checks=""
	local required_rc=0
	local required_checks_stderr=""
	local required_checks_stderr_file=""
	local minimum_check_count=1
	local expected_no_required_checks="no required checks reported on the '${pr_head_ref}' branch"

	FULL_LOOP_REQUIRED_CHECKS_JSON=""
	FULL_LOOP_REQUIRED_CHECKS_ERROR_EVIDENCE="unavailable"
	FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL="required-context resolution failed"
	FULL_LOOP_REQUIRED_CHECKS_SUCCESS_EVIDENCE="required-checks-pass"
	FULL_LOOP_REQUIRED_CHECKS_SUCCESS_SUMMARY="required checks are terminal-success"
	FULL_LOOP_PRE_MERGE_BLOCKER_KIND=""
	FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL=""

	required_checks_stderr_file=$(mktemp "${TMPDIR:-/tmp}/aidevops-full-loop-required-checks.XXXXXX") || {
		FULL_LOOP_REQUIRED_CHECKS_ERROR_EVIDENCE="stderr-capture-unavailable"
		FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL="cannot capture gh stderr"
		return 1
	}
	required_contexts=$(_full_loop_pr_base_required_contexts "$repo" "$pr_number" 2>"$required_checks_stderr_file") || required_contexts_rc=$?
	if [[ "$required_contexts_rc" -ne 0 ]]; then
		# A passing rollup cannot establish completeness while base policy is
		# unknown. Keep admission metadata, but reject every unresolved lookup.
		_full_loop_local_admission_evidence "$(<"$required_checks_stderr_file")" || true
		rm -f "$required_checks_stderr_file"
		return 1
	fi
	if [[ "$required_contexts_rc" -eq 0 && -z "$required_contexts" ]]; then
		rm -f "$required_checks_stderr_file"
		FULL_LOOP_REQUIRED_CHECKS_JSON="[]"
		FULL_LOOP_REQUIRED_CHECKS_SUCCESS_EVIDENCE="no-required-checks"
		FULL_LOOP_REQUIRED_CHECKS_SUCCESS_SUMMARY="no required checks are configured"
		return 0
	fi

	required_checks=$(gh_pr_checks_exact_json "$repo" "$pr_number" required \
		2>"$required_checks_stderr_file") || required_rc=$?
	required_checks_stderr=$(<"$required_checks_stderr_file")
	rm -f "$required_checks_stderr_file"
	FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL="exact check read exit ${required_rc}"
	if [[ "$required_rc" -ne 0 ]] && _full_loop_local_admission_evidence "$required_checks_stderr"; then
		return 1
	fi
	if [[ "$required_checks_stderr" == *"error_kind=github-api-cooldown"* ]]; then
		FULL_LOOP_PRE_MERGE_BLOCKER_KIND="$_FULL_LOOP_ERROR_COOLDOWN"
		FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL="unknown"
		if [[ "$required_checks_stderr" =~ expires_at=([0-9]+) ]]; then
			FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL="${BASH_REMATCH[1]}"
		fi
		FULL_LOOP_REQUIRED_CHECKS_ERROR_EVIDENCE="$_FULL_LOOP_ERROR_COOLDOWN"
		if [[ "$FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL" =~ ^[0-9]+$ ]]; then
			FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL="GitHub API cooldown is active until epoch ${FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL}"
		else
			FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL="GitHub API cooldown is active"
		fi
	elif [[ "$required_checks_stderr" == *"error_kind=github-api-read-deferred"* ]]; then
		FULL_LOOP_PRE_MERGE_BLOCKER_KIND="$_FULL_LOOP_ERROR_READ_DEFERRED"
		FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL="retry-when-capacity-returns"
		FULL_LOOP_REQUIRED_CHECKS_ERROR_EVIDENCE="$_FULL_LOOP_ERROR_READ_DEFERRED"
		FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL="GitHub API read capacity is deferred; preserve the PR and retry when capacity returns"
	fi

	if [[ "$required_rc" -eq 1 && -z "$required_checks" && -n "$pr_head_ref" && "$required_checks_stderr" == "$expected_no_required_checks" ]]; then
		# GH#37923: an empty PR rollup is not evidence that requirements are
		# absent. Authoritative positive requirements are evaluated from exact-head
		# REST check-runs; an unresolved resolver (error) never means "none".
		if [[ -n "$required_contexts" ]]; then
			required_checks=$(_full_loop_required_checks_from_check_runs "$repo" "$head_sha" "$required_contexts") || {
				FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL="PR check rollup is empty and exact-head check-runs are unavailable"
				return 1
			}
			FULL_LOOP_REQUIRED_CHECKS_SUCCESS_SUMMARY="required checks are terminal-success (exact-head check-runs)"
		else
			required_checks="[]"
			minimum_check_count=0
			FULL_LOOP_REQUIRED_CHECKS_SUCCESS_EVIDENCE="no-required-checks"
			FULL_LOOP_REQUIRED_CHECKS_SUCCESS_SUMMARY="no required checks are configured"
		fi
	elif [[ -n "$required_checks_stderr" || ("$required_rc" -ne 0 && "$required_rc" -ne 1 && "$required_rc" -ne 8) ]]; then
		return 1
	fi
	if [[ -z "$required_checks" ]] || ! printf '%s' "$required_checks" | jq -e --argjson minimum "$minimum_check_count" \
		'type == "array" and length >= $minimum' >/dev/null 2>&1; then
		return 1
	fi
	if [[ "$required_contexts_rc" -eq 0 && -n "$required_contexts" ]]; then
		required_checks=$(_full_loop_add_unreported_required_checks "$required_checks" "$required_contexts") || return 1
	fi
	FULL_LOOP_REQUIRED_CHECKS_JSON="$required_checks"
	return 0
}

#######################################
# GH#38914: a fresh head's rollup lists only contexts whose jobs exist, so a
# later required job (needs:, a gate workflow) is absent, not pending. Append
# each absent required context as pending, as the exact-head check-run path
# does, instead of granting terminal-success to the reported subset.
# Args: $1=required checks JSON array, $2=newline-delimited required contexts
# Output: JSON array with unreported contexts appended as pending
# Returns: 0=built, 1=parse failure
#######################################
_full_loop_add_unreported_required_checks() {
	local required_checks="$1"
	local required_contexts="$2"
	local missing_json="" missing_names=""

	missing_json=$(printf '%s' "$required_checks" | jq -c --arg contexts "$required_contexts" '
		(map(.name)) as $names
		| [$contexts | split("\n")[] | select(length > 0)
			| select(. as $c | any($names[]; . == $c) | not)]') || return 1
	if [[ "$missing_json" == "[]" ]]; then
		printf '%s\n' "$required_checks"
		return 0
	fi
	missing_names=$(printf '%s' "$missing_json" | jq -r 'join(", ")') || missing_names=""
	print_info "Required contexts not yet reported at the PR head: ${missing_names}" >&2
	printf '%s' "$required_checks" | jq -c --argjson missing "$missing_json" \
		"${_FULL_LOOP_MISSING_CHECK_JQ}"' . + [$missing[] | missing_check]' || return 1
	return 0
}

_full_loop_review_bot_gate_helper_path() {
	local helper_path="${SCRIPT_DIR}/review-bot-gate-helper.sh"

	if [[ ! -f "$helper_path" ]]; then
		helper_path="${HOME}/.aidevops/agents/scripts/review-bot-gate-helper.sh"
	fi
	[[ -f "$helper_path" ]] || return 1
	printf '%s\n' "$helper_path"
	return 0
}

#######################################
# Fetch the fixed full-loop PR readiness snapshot with response-owned cost.
# Native `gh pr view` does not expose its GraphQL operation cost, so concurrent
# activity can otherwise leave the benchmark attempt unattributed.
# Args: $1=pr_number, $2=repo_slug
# Output: gh-pr-view-compatible readiness JSON
# Returns: 0=complete exact-cost snapshot, otherwise transport/validation failure
#######################################
_full_loop_pr_readiness_json_graphql() {
	local pr_number="$1"
	local repo_slug="$2"
	local owner="${repo_slug%%/*}"
	local name="${repo_slug#*/}"
	local response="" pr_json=""
	local jq_string_type="string"

	[[ "$pr_number" =~ ^[0-9]+$ && -n "$owner" && -n "$name" && "$repo_slug" == */* ]] || return 1
	# shellcheck disable=SC2016  # GraphQL variables are expanded by GitHub.
	response=$(AIDEVOPS_GH_GRAPHQL_COST_FROM_RESPONSE=1 \
		AIDEVOPS_GH_ROUTE_DECISION="full-loop-readiness-exact-cost" \
		gh api graphql -F owner="$owner" -F name="$name" -F pr="$pr_number" -f query='
		query($owner: String!, $name: String!, $pr: Int!) {
			repository(owner: $owner, name: $name) {
				pullRequest(number: $pr) {
					state
					isDraft
					reviewDecision
					headRefOid
					headRefName
				}
			}
			rateLimit { cost }
		}') || return $?

	pr_json=$(printf '%s' "$response" | jq -ce --arg string_type "$jq_string_type" '
		select(((.errors // []) | type) == "array")
		| select(((.errors // []) | length) == 0)
		| select((.data.rateLimit.cost | type) == "number")
		| select(.data.rateLimit.cost > 0 and (.data.rateLimit.cost | floor) == .data.rateLimit.cost)
		| .data.repository.pullRequest
		| select(type == "object")
		| select((.state | type) == $string_type)
		| select((.isDraft | type) == "boolean")
		| select((.headRefOid | type) == $string_type)
		| select((.headRefName | type) == $string_type)
		| {state, isDraft, reviewDecision, headRefOid, headRefName}
	' 2>/dev/null) || return 1
	printf '%s\n' "$pr_json"
	return 0
}

# Classify GitHub read diagnostics as a local deferral (cooldown, read ramp or
# local admission) so callers report "retry later" instead of a gate failure.
# Sets the pre-merge blocker kind/detail and required-check evidence on a match.
# Genuine failures (HTTP errors, quota, timeouts) return 1 and stay fail-closed.
# Args: diagnostics. Returns: 0 = deferral classified, 1 = not a deferral.
_full_loop_classify_gh_read_failure() {
	local diagnostics="${1:-}"
	if _full_loop_local_admission_evidence "$diagnostics"; then
		return 0
	elif [[ "$diagnostics" == *'error_kind=github-api-cooldown'* ||
		"$diagnostics" == *'[gh-cooldown] secondary-rate-limit active=true'* ||
		"$diagnostics" == *'[gh-cooldown] primary-'*' active=true'* ]]; then
		FULL_LOOP_PRE_MERGE_BLOCKER_KIND="$_FULL_LOOP_ERROR_COOLDOWN"
		FULL_LOOP_REQUIRED_CHECKS_ERROR_EVIDENCE="$FULL_LOOP_PRE_MERGE_BLOCKER_KIND"
		FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL="GitHub API cooldown is active"
		if [[ "$diagnostics" =~ expires_at=([0-9]+) ]]; then
			FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL="${BASH_REMATCH[1]}"
			FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL+=" until epoch ${BASH_REMATCH[1]}"
		fi
		return 0
	elif [[ "$diagnostics" == *'[gh-cooldown] read-ramp active=true'* ||
		"$diagnostics" == *'error_kind=github-api-read-deferred'* ]]; then
		FULL_LOOP_PRE_MERGE_BLOCKER_KIND="$_FULL_LOOP_ERROR_READ_DEFERRED"
		FULL_LOOP_REQUIRED_CHECKS_ERROR_EVIDENCE="$FULL_LOOP_PRE_MERGE_BLOCKER_KIND"
		FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL="GitHub API read capacity is deferred (recovery/admission)"
		return 0
	fi
	return 1
}

# Capture at the caller boundary: command substitution cannot propagate blocker
# globals. Keep transport evidence distinct without replaying a readiness read.
_full_loop_read_pr_readiness() {
	local pr_number="$1" repo="$2"
	local error_file="" diagnostics="" read_rc=0
	FULL_LOOP_PR_READINESS_JSON=""
	FULL_LOOP_PRE_MERGE_BLOCKER_KIND=""
	FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL=""
	error_file=$(mktemp "${TMPDIR:-/tmp}/aidevops-pr-readiness.XXXXXX") || return 1
	FULL_LOOP_PR_READINESS_JSON=$(_full_loop_pr_readiness_json_graphql "$pr_number" "$repo" 2>"$error_file") || read_rc=$?
	diagnostics=$(<"$error_file")
	rm -f "$error_file"
	[[ "$read_rc" -ne 0 ]] || return 0
	FULL_LOOP_REQUIRED_CHECKS_ERROR_EVIDENCE="readiness-unavailable"
	FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL="PR readiness read failed (exit ${read_rc})"
	if _full_loop_classify_gh_read_failure "$diagnostics"; then
		: # Cooldown or read deferral owns the reason and deadline.
	elif [[ "$read_rc" -eq 124 ]]; then
		FULL_LOOP_REQUIRED_CHECKS_ERROR_EVIDENCE="readiness-timeout"
		FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL="PR readiness read timed out; evidence remains unknown"
	fi
	_full_loop_record_check_read_failure "$pr_number" ""
	return 1
}

_full_loop_reconcile_stale_coderabbit_review() {
	local pr_number="$1"
	local repo="$2"
	local expected_head="$3"
	local rbg_helper=""
	local refreshed_json=""

	FULL_LOOP_RECONCILED_PR_JSON=""
	rbg_helper=$(_full_loop_review_bot_gate_helper_path) || {
		print_error "review-bot-gate-helper.sh not found — cannot reconcile stale CodeRabbit review state"
		return 1
	}
	print_info "Checking whether CodeRabbit's blocking review is superseded at exact head ${expected_head}..."
	if ! bash "$rbg_helper" reconcile-stale-coderabbit "$pr_number" "$repo" "$expected_head"; then
		print_error "PR #${pr_number} retains changes-requested review state; automatic reconciliation was not authorized"
		return 1
	fi
	_full_loop_read_pr_readiness "$pr_number" "$repo" || {
		print_error "Cannot refresh PR #${pr_number} after CodeRabbit reconciliation"
		return 1
	}
	refreshed_json="$FULL_LOOP_PR_READINESS_JSON"
	if [[ "$(printf '%s' "$refreshed_json" | jq -r '.headRefOid // empty')" != "$expected_head" ]]; then
		print_error "PR #${pr_number} head changed during CodeRabbit reconciliation"
		return 1
	fi
	FULL_LOOP_RECONCILED_PR_JSON="$refreshed_json"
	return 0
}

# Keep transport backpressure distinct from CI or malformed-evidence failures.
_full_loop_record_check_read_failure() {
	local pr_number="$1"
	local verified_head="$2"
	FULL_LOOP_PR_CHECK_STATUS="$_FULL_LOOP_CHECK_INDETERMINATE"
	case "$FULL_LOOP_PRE_MERGE_BLOCKER_KIND" in
	github-api-cooldown | github-api-read-deferred) FULL_LOOP_PR_CHECK_STATUS="$_FULL_LOOP_CHECK_DEFERRED" ;;
	esac
	export FULL_LOOP_PR_CHECK_STATUS
	_full_loop_persist_pr_check_evidence "$FULL_LOOP_PR_CHECK_STATUS" "$verified_head" "$FULL_LOOP_REQUIRED_CHECKS_ERROR_EVIDENCE" || true
	if [[ "$FULL_LOOP_PR_CHECK_STATUS" == "$_FULL_LOOP_CHECK_DEFERRED" ]]; then
		print_info "PR #${pr_number} verification deferred (${FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL}); no CI failure, repair or duplicate implementation is established"
	else
		print_error "PR #${pr_number} required-check evidence is indeterminate (${FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL})"
	fi
	return 0
}

_full_loop_query_capability_checks() {
	local pr_number="$1" repo="$2" pr_head_ref="$3" verified_head="$4"
	# shellcheck source=repo-actions-capability-lib.sh
	source "${_FULL_LOOP_COMMIT_DIR}/repo-actions-capability-lib.sh"
	if repo_actions_unavailable "$repo"; then
		repo_actions_verify_local "$repo" "$pr_number" "$verified_head" || return 1
		FULL_LOOP_REQUIRED_CHECKS_JSON='[]'
		FULL_LOOP_REQUIRED_CHECKS_SUCCESS_EVIDENCE="trusted-local-verification"
		FULL_LOOP_REQUIRED_CHECKS_SUCCESS_SUMMARY="trusted local checks passed; Actions unavailable"
	else
		_full_loop_query_required_checks "$pr_number" "$repo" "$pr_head_ref" "$verified_head" || {
			_full_loop_record_check_read_failure "$pr_number" "$verified_head"
			return 1
		}
	fi
	return 0
}

#aidevops:trust-boundary GH#36901 -- the review-bot-gate maintainer override is
# active only when cmd_merge parsed an explicit interactive flag. main() clears
# any inherited value, and an undeclared headless probe fails closed.
_full_loop_rbg_override_active() {
	[[ -n "${_FULL_LOOP_RBG_OVERRIDE_REASON:-}" ]] || return 1
	declare -F _merge_is_headless_session >/dev/null 2>&1 || return 1
	_merge_is_headless_session && return 1
	return 0
}

# Succeeds only when every non-passing required check is a terminal
# review-bot-gate failure. Pending, missing or any other failing check blocks.
_full_loop_non_passing_only_review_bot_gate() {
	local non_passing="$1"
	printf '%s' "$non_passing" | jq -e '
		type == "array" and length > 0 and
		all(.[]; (.name == "review-bot-gate" or .name == "gate / review-bot-gate") and (.bucket // "") == "fail")
	' >/dev/null 2>&1
	return $?
}

# Accepts the non-passing set only under an active override whose sole failure
# is review-bot-gate; records the override as the success evidence.
_full_loop_accept_rbg_override() {
	local pr_number="$1" non_passing="$2"
	_full_loop_rbg_override_active || return 1
	_full_loop_non_passing_only_review_bot_gate "$non_passing" || return 1
	print_warning "PR #${pr_number}: terminal review-bot-gate failure accepted by maintainer override (GH#36901): ${_FULL_LOOP_RBG_OVERRIDE_REASON}"
	FULL_LOOP_REQUIRED_CHECKS_SUCCESS_EVIDENCE="review-bot-gate-maintainer-override"
	FULL_LOOP_REQUIRED_CHECKS_SUCCESS_SUMMARY="required checks passed except review-bot-gate (maintainer override)"
	return 0
}

#######################################
# Pulse parity (GH#27137, GH#39227, GH#43722): after required checks pass, a
# terminal non-required failure that the pulse classifiers do not treat as
# advisory (infrastructure, Qlty companions, provider quota, configured
# advisories) blocks the merge. Pending non-required checks never block once
# required checks have passed; when no required contexts are configured, active
# checks or head workflow runs remain pending. Snapshot read failures defer the
# merge; they are neither a pass nor a CI failure.
# Args: $1=pr_number, $2=repo, $3=verified head, $4=required checks JSON
# Returns: 0=acceptable, 1=blocked or deferred
#######################################
_full_loop_enforce_nonrequired_check_gate() {
	local pr_number="$1" repo="$2" verified_head="$3" required_checks="$4"
	local required_contexts="" checks_json="" snapshot_rc=0 kind="" failure_names=""
	local snapshot_read_timeout=""

	# Trusted local verification has no Actions checks; an accepted review-bot-gate
	# override is itself a failing required context the classifiers would reject.
	case "${FULL_LOOP_REQUIRED_CHECKS_SUCCESS_EVIDENCE:-}" in
	trusted-local-verification | review-bot-gate-maintainer-override) return 0 ;;
	esac
	declare -F _pmrc_snapshot_checks_acceptable >/dev/null 2>&1 || return 0
	# The pulse classifiers append diagnostics to LOGFILE; blocking names are
	# reported below, so discard them unless the caller configured a log.
	: "${LOGFILE:=/dev/null}"
	required_contexts=$(printf '%s' "$required_checks" | jq -r '.[]?.name // empty' 2>/dev/null) || required_contexts=""

	# GH#39590: the snapshot reads through _pmrc_gh_read, not _flm_gh_read, so it
	# missed the GH#38535 merge read timeout and kept the generic 15s budget (10s
	# retry). Paced paginated check-run reads exceed that under sustained local
	# demand and deferred every merge. Scope the merge budget to this call only;
	# pulse merge passes keep their own deadline-bounded defaults.
	if declare -F _flm_merge_read_timeout >/dev/null 2>&1; then
		snapshot_read_timeout=$(_flm_merge_read_timeout) || snapshot_read_timeout=""
	fi
	[[ "$snapshot_read_timeout" =~ ^[1-9][0-9]{0,3}$ ]] || snapshot_read_timeout=60
	checks_json=$(AIDEVOPS_GH_READ_TIMEOUT="$snapshot_read_timeout" \
		AIDEVOPS_PULSE_MERGE_SNAPSHOT_RETRY_TIMEOUT_SECONDS=30 \
		_pmrc_snapshot_checks_with_retry "$repo" "$verified_head" 2>/dev/null) || snapshot_rc=$?
	if [[ "$snapshot_rc" -ne 0 ]]; then
		FULL_LOOP_PRE_MERGE_BLOCKER_KIND="$_FULL_LOOP_ERROR_READ_DEFERRED"
		FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL="$_FULL_LOOP_RETRY_DETAIL"
		FULL_LOOP_REQUIRED_CHECKS_ERROR_EVIDENCE="$_FULL_LOOP_ERROR_READ_DEFERRED"
		FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL="non-required check snapshot read exit ${snapshot_rc}; preserve the PR and retry"
		_full_loop_record_check_read_failure "$pr_number" "$verified_head"
		return 1
	fi
	if _pmrc_snapshot_checks_acceptable "$repo" "$pr_number" "$checks_json" "$required_contexts" "" "$verified_head" >&2; then
		return 0
	fi
	kind="${_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND:-}"
	case "$kind" in
	"$PMRC_BLOCKER_CHECKS_ACTIVE")
		if [[ -n "$required_contexts" ]]; then
			return 0 # only pending non-required checks after required checks passed
		fi
		FULL_LOOP_PR_CHECK_STATUS="${_FULL_LOOP_CHECK_PENDING:-pending}"
		export FULL_LOOP_PR_CHECK_STATUS
		_full_loop_persist_pr_check_evidence "$FULL_LOOP_PR_CHECK_STATUS" "$verified_head" "active-checks-pending" || true
		print_info "PR #${pr_number} has active checks or workflow runs at the current head (no required checks configured); waiting before merge (GH#43722)"
		return 1
		;;
	"$PMRC_BLOCKER_CHECKS_FAILED") ;;
	*)
		FULL_LOOP_REQUIRED_CHECKS_ERROR_EVIDENCE="nonrequired-snapshot-unavailable"
		FULL_LOOP_REQUIRED_CHECKS_ERROR_DETAIL="non-required check classification unavailable (${kind:-unknown})"
		_full_loop_record_check_read_failure "$pr_number" "$verified_head"
		return 1
		;;
	esac
	FULL_LOOP_PR_CHECK_STATUS="$_FULL_LOOP_CHECK_TERMINAL_FAILURE"
	FULL_LOOP_PR_FAILURE_EVIDENCE="${_PULSE_MERGE_PREFLIGHT_BLOCKING_CHECKS_JSON:-[]}"
	export FULL_LOOP_PR_CHECK_STATUS FULL_LOOP_PR_FAILURE_EVIDENCE
	failure_names="${_PULSE_MERGE_PREFLIGHT_BLOCKING_NAMES:-}"
	[[ -n "$failure_names" ]] || failure_names=$(printf '%s' "$FULL_LOOP_PR_FAILURE_EVIDENCE" | jq -r 'map(.name) | join(",")' 2>/dev/null) || failure_names=""
	_full_loop_persist_pr_check_evidence "$FULL_LOOP_PR_CHECK_STATUS" "$verified_head" "${failure_names:-nonrequired-check-failure}" || true
	print_error "PR #${pr_number} has terminal non-required check failures at the current head: ${failure_names:-unclassified} (GH#27137 parity)"
	return 1
}

_full_loop_report_actions_outage_if_active() {
	local pr_number="$1"
	[[ "${AIDEVOPS_SKIP_GITHUB_ACTIONS_STATUS:-0}" != "1" ]] || return 0
	local helper="${AIDEVOPS_GH_STATUS_HELPER:-${_FULL_LOOP_COMMIT_DIR}/gh-status-helper.sh}"
	local status_json="" status_rc=0 incident_name=""
	[[ -x "$helper" ]] || return 0
	status_json=$("$helper" check-actions --json 2>/dev/null) || status_rc=$?
	if [[ "$status_rc" -eq 1 ]]; then
		incident_name=$(printf '%s' "$status_json" | jq -r '.incident // "GitHub Actions incident"' 2>/dev/null) || incident_name="GitHub Actions incident"
		print_warning "ACTIONS_INCIDENT=active: GitHub Status reports an active Actions incident (${incident_name}); deferring PR #${pr_number} checks until recovery"
	fi
	return 0
}

_full_loop_verify_pr_readiness() {
	local pr_number="$1"
	local repo="$2"
	local pr_json=""
	local verified_head=""
	local review_decision=""
	local readiness_failures=""

	_full_loop_read_pr_readiness "$pr_number" "$repo" || return 1
	pr_json="$FULL_LOOP_PR_READINESS_JSON"
	verified_head=$(printf '%s' "$pr_json" | jq -r '.headRefOid // empty')
	review_decision=$(printf '%s' "$pr_json" | jq -r '(.reviewDecision // "") | ascii_upcase')
	if [[ "$review_decision" == "CHANGES_REQUESTED" && -n "$verified_head" ]]; then
		_full_loop_reconcile_stale_coderabbit_review "$pr_number" "$repo" "$verified_head" || return 1
		pr_json="$FULL_LOOP_RECONCILED_PR_JSON"
	fi

	readiness_failures=$(printf '%s' "$pr_json" | jq -r --arg pr "$pr_number" --arg repo "$repo" '
		def up(v): (v // "" | ascii_upcase);
		[
			if .state != "OPEN" then "PR #\($pr) is not open" else empty end,
			if .isDraft == true then "PR #\($pr) is a draft; mark it ready with: gh pr ready \($pr) --repo \($repo)" else empty end,
			if up(.reviewDecision) == "CHANGES_REQUESTED" then "PR #\($pr) has changes requested" else empty end,
			if (.headRefOid // "") == "" then "PR #\($pr) has no stable head" else empty end
		][]') || return 1
	if [[ -n "$readiness_failures" ]]; then
		while IFS= read -r readiness_failure; do
			print_error "$readiness_failure"
		done <<<"$readiness_failures"
		return 1
	fi
	verified_head=$(printf '%s' "$pr_json" | jq -r '.headRefOid // empty')
	local pr_head_ref=""
	pr_head_ref=$(printf '%s' "$pr_json" | jq -r '.headRefName // empty')

	local required_checks=""
	_full_loop_query_capability_checks "$pr_number" "$repo" "$pr_head_ref" "$verified_head" || return 1
	required_checks="$FULL_LOOP_REQUIRED_CHECKS_JSON"
	local post_checks_head=""
	post_checks_head=$(AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 gh pr view "$pr_number" --repo "$repo" \
		--json headRefOid --jq '.headRefOid // empty' 2>/dev/null) || true
	if [[ -z "$post_checks_head" || "$post_checks_head" != "$verified_head" ]]; then
		FULL_LOOP_PR_CHECK_STATUS="$_FULL_LOOP_CHECK_INDETERMINATE"
		export FULL_LOOP_PR_CHECK_STATUS
		_full_loop_persist_pr_check_evidence "$FULL_LOOP_PR_CHECK_STATUS" "$post_checks_head" "head-drift-during-check-query" || true
		print_error "PR #${pr_number} head changed while required checks were queried; refresh exact-head evidence"
		return 1
	fi
	local non_passing=""
	# GitHub accepts completed SKIPPED checks for non-applicable required gates.
	# Do not admit other skipping states or infer completion from the bucket alone.
	non_passing=$(printf '%s' "$required_checks" | jq -c '[.[] | select(((.bucket == "pass") or (.bucket == "skipping" and .state == "SKIPPED")) | not)]')
	_full_loop_accept_rbg_override "$pr_number" "$non_passing" && non_passing='[]'
	if [[ "$(printf '%s' "$non_passing" | jq 'length')" -gt 0 ]]; then
		if printf '%s' "$non_passing" | jq -e --arg pending "$_FULL_LOOP_CHECK_PENDING" 'all(.[]; (.bucket // "") == $pending)' >/dev/null 2>&1; then
			FULL_LOOP_PR_CHECK_STATUS="$_FULL_LOOP_CHECK_PENDING"
			export FULL_LOOP_PR_CHECK_STATUS
			_full_loop_persist_pr_check_evidence "$FULL_LOOP_PR_CHECK_STATUS" "$verified_head" "required-checks-pending" || true
			print_info "PR #${pr_number} required checks are pending at the current head; no repair action is eligible"
			_full_loop_report_actions_outage_if_active "$pr_number"
		else
			FULL_LOOP_PR_CHECK_STATUS="terminal-failure"
			FULL_LOOP_PR_FAILURE_EVIDENCE=$(printf '%s' "$non_passing" | jq -c --arg pending "$_FULL_LOOP_CHECK_PENDING" '[.[] | select((.bucket // "") != $pending) | {name,state,bucket}]')
			export FULL_LOOP_PR_CHECK_STATUS FULL_LOOP_PR_FAILURE_EVIDENCE
			local failure_names=""
			failure_names=$(printf '%s' "$FULL_LOOP_PR_FAILURE_EVIDENCE" | jq -r 'map(.name) | join(",")')
			_full_loop_persist_pr_check_evidence "$FULL_LOOP_PR_CHECK_STATUS" "$verified_head" "$failure_names" || true
			print_error "PR #${pr_number} has terminal required-check failures at the current head"
		fi
		return 1
	fi
	_full_loop_enforce_nonrequired_check_gate "$pr_number" "$repo" "$verified_head" "$required_checks" || return 1
	FULL_LOOP_PR_CHECK_STATUS="terminal-success"
	export FULL_LOOP_PR_CHECK_STATUS
	local local_branch=""
	local_branch=$(git branch --show-current 2>/dev/null || true)
	if [[ -n "$local_branch" && "$local_branch" == "$pr_head_ref" ]]; then
		local local_head=""
		local_head=$(git rev-parse HEAD 2>/dev/null || true)
		if [[ -z "$local_head" || "$local_head" != "$verified_head" ]]; then
			local repo_root=""
			repo_root=$(git rev-parse --show-toplevel 2>/dev/null || true)
			if [[ -n "$repo_root" ]] && planning_verify_publication_receipt \
				"$repo_root" origin "$pr_head_ref" "$verified_head"; then
				print_info "Verified checkout-free planning publication receipt at PR head ${verified_head}; local Git state remains untouched"
			else
				print_error "PR #${pr_number} head drifted from the current worktree without a valid checkout-free planning publication receipt; push or refresh review evidence before merge"
				return 1
			fi
		fi
	fi
	_full_loop_persist_pr_check_evidence "$FULL_LOOP_PR_CHECK_STATUS" "$verified_head" "$FULL_LOOP_REQUIRED_CHECKS_SUCCESS_EVIDENCE" || true

	FULL_LOOP_VERIFIED_PR_HEAD_SHA="$verified_head"
	export FULL_LOOP_VERIFIED_PR_HEAD_SHA
	print_success "Remote PR evidence verified at head ${verified_head}; ${FULL_LOOP_REQUIRED_CHECKS_SUCCESS_SUMMARY}"
	return 0
}

# GH#27137: same unresolved review-bot thread gate as the pulse merge pass.
# Fails closed on unresolved or unverifiable threads.
_full_loop_enforce_review_thread_gate() {
	local pr_number="$1"
	local repo="$2"
	local thread_count="" thread_msg="" thread_hint="" err_file="" diagnostics="" read_rc=0
	err_file=$(mktemp "${TMPDIR:-/tmp}/aidevops-thread-gate.XXXXXX") || return 1
	thread_count=$(review_thread_gate_unresolved_bot_count "$repo" "$pr_number" 2>"$err_file") || read_rc=$?
	diagnostics=$(<"$err_file")
	rm -f "$err_file"
	if [[ "$read_rc" -ne 0 ]]; then
		FULL_LOOP_PRE_MERGE_BLOCKER_KIND=""
		FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL=""
		# A local deferral is not a bot finding: the caller reports "Merge deferred".
		if _full_loop_classify_gh_read_failure "$diagnostics"; then
			return 1
		fi
		[[ -z "$diagnostics" ]] || printf '%s\n' "$diagnostics" >&2
		thread_msg="Merge blocked: unable to verify review-bot threads for PR #${pr_number} (GH#27137)"
	elif [[ "$thread_count" -gt 0 ]]; then
		thread_msg="Merge blocked: ${thread_count} unresolved review-bot thread(s) (GH#27137) on PR #${pr_number}; resolve or classify them first"
		thread_hint="pr-review-thread-response-scanner.sh scan-pr ${repo} ${pr_number} (thread_id:url pairs in column 3); after reading and verifying each finding: pr-review-thread-response-scanner.sh reply ${repo} <thread_id> <body_file>, then pr-review-thread-response-scanner.sh resolve ${repo} <thread_id>"
	fi
	if [[ -n "$thread_msg" ]]; then
		FULL_LOOP_PRE_MERGE_BLOCKER_KIND="$_FULL_LOOP_BLOCKER_REVIEW_BOT"
		print_error "$thread_msg"
		[[ -z "$thread_hint" ]] || print_info "Review threads: ${thread_hint}" >&2
		return 1
	fi
	return 0
}

_full_loop_rbg_admission_deferred() {
	local rbg_output="$1"
	local retry_at=""
	if [[ "$rbg_output" == *"error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at="* ]]; then
		retry_at="${rbg_output##*deferred_by=local_admission retry_at=}"
		retry_at="${retry_at%%[[:space:]]*}"
		if [[ "$retry_at" =~ ^[0-9]{1,10}([.][0-9]+)?$ ]]; then
			FULL_LOOP_PRE_MERGE_BLOCKER_KIND="github-api-read-deferred"
			FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL="$retry_at"
			return 0
		fi
	fi
	if [[ "$rbg_output" == *"[gh-cooldown] read-ramp active=true"* && "$rbg_output" == *"action=defer"* ]]; then
		FULL_LOOP_PRE_MERGE_BLOCKER_KIND="github-api-read-deferred"
		FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL=""
		return 0
	fi
	return 1
}

cmd_pre_merge_gate() {
	local pr_number="${1:-}"
	local repo="${2:-}"
	FULL_LOOP_PRE_MERGE_BLOCKER_KIND=""
	FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL=""

	if [[ -z "$pr_number" ]]; then
		print_error "Usage: full-loop-helper.sh pre-merge-gate <PR_NUMBER> [REPO]"
		return 1
	fi

	# Auto-detect repo from git remote if not provided
	if [[ -z "$repo" ]]; then
		repo=$(gh repo view --json nameWithOwner -q '.nameWithOwner' 2>/dev/null || echo "")
		if [[ -z "$repo" ]]; then
			print_error "Cannot detect repo. Pass REPO as second argument."
			return 1
		fi
	fi

	# Clear prior observations so an early readiness failure cannot reuse stale CI evidence.
	FULL_LOOP_PR_CHECK_STATUS=""
	FULL_LOOP_PR_FAILURE_EVIDENCE=""
	if ! _full_loop_verify_pr_readiness "$pr_number" "$repo"; then
		# Diagnostic only: never turn a failed authority check into merge readiness.
		# The gate reports as its commit-status context, its job name or its
		# workflow check name; mirrors pulse-merge-required-checks.sh (GH#39064).
		if [[ "$FULL_LOOP_PR_CHECK_STATUS" == "terminal-failure" ]] &&
			printf '%s' "$FULL_LOOP_PR_FAILURE_EVIDENCE" | jq -e '
				["maintainer-gate", "Maintainer Review & Assignee Gate",
					"gate / Maintainer Review & Assignee Gate"] as $authority |
				type == "array" and length > 0 and
				all(.[]; .name as $name | any($authority[]; . == $name))
			' >/dev/null 2>&1; then
			_full_loop_report_external_authority_preflight "$pr_number" "$repo" 1 || true
		fi
		return 1
	fi

	local rbg_helper=""
	if ! rbg_helper=$(_full_loop_review_bot_gate_helper_path); then
		FULL_LOOP_PRE_MERGE_BLOCKER_KIND="$_FULL_LOOP_BLOCKER_REVIEW_BOT"
		print_error "review-bot-gate-helper.sh not found — refusing an unreviewed merge"
		return 1
	fi

	print_info "Running review bot gate for PR #${pr_number} in ${repo}..."

	# Check once. Pending review is persisted by the lifecycle caller and resumed
	# by the next provider/check event; this avoids a fixed-duration polling loop.
	local rbg_result=""
	rbg_result=$(bash "$rbg_helper" check "$pr_number" "$repo" 2>&1) || true

	local rbg_status=""
	rbg_status=$(printf '%s' "$rbg_result" | grep -oE '(PASS_RATE_LIMITED|PASS_ADVISORY|PASS|SKIP|WAITING)' | tail -1)

	case "$rbg_status" in
	PASS | PASS_ADVISORY | SKIP | PASS_RATE_LIMITED)
		print_success "Review bot gate: ${rbg_status} — safe to merge PR #${pr_number}"
		;;
	*)
		if _full_loop_rbg_admission_deferred "$rbg_result"; then
			return 1
		fi
		#aidevops:trust-boundary GH#36901 -- only the explicit interactive
		# maintainer override continues; external authority still runs below.
		if _full_loop_rbg_override_active; then
			print_warning "Review bot gate: ${rbg_status:-FAILED} — continuing under maintainer override (GH#36901) for PR #${pr_number}"
			# GH#27137: the override never bypasses unresolved review-bot threads.
			_full_loop_enforce_review_thread_gate "$pr_number" "$repo" || return 1
			_full_loop_report_external_authority_preflight "$pr_number" "$repo"
			return $?
		fi
		FULL_LOOP_PRE_MERGE_BLOCKER_KIND="$_FULL_LOOP_BLOCKER_REVIEW_BOT"
		print_error "Review bot gate: ${rbg_status:-FAILED} — do NOT merge PR #${pr_number}"
		printf '%s\n' "$rbg_result" | tail -5
		return 1
		;;
	esac

	_full_loop_enforce_review_thread_gate "$pr_number" "$repo" || return 1

	_full_loop_report_external_authority_preflight "$pr_number" "$repo"
	return $?
}

_full_loop_report_external_authority_preflight() {
	local pr_number="$1"
	local repo="$2"
	local diagnostic_only="${3:-0}"

	#aidevops:trust-boundary GH#17671/GH#28622 -- resolve every authority target
	# from the final live PR snapshot. This diagnostic never grants authority; the
	# merge transport repeats the same evaluation immediately before its write.
	#aidevops:trust-boundary -- advisory only; never grants merge authority.
	local verifier_dir="" active_dir="" verifier_bundle="" active_bundle=""
	verifier_dir=$(cd -P "$_FULL_LOOP_COMMIT_DIR" 2>/dev/null && pwd) || verifier_dir=""
	if [[ "$verifier_dir" == */runtime-bundles/*/agents/scripts ]]; then
		active_dir=$(cd -P "$HOME/.aidevops/agents/scripts" 2>/dev/null && pwd) || active_dir=""
		if [[ "$active_dir" == */runtime-bundles/*/agents/scripts && "$active_dir" != "$verifier_dir" ]]; then
			verifier_bundle=${verifier_dir%/agents/scripts}
			active_bundle=${active_dir%/agents/scripts}
			printf 'APPROVAL_NOTE: verifier bundle %s is older than active bundle %s; re-run with ~/.aidevops/agents/scripts/approval-helper.sh before re-signing\n' "${verifier_bundle##*/}" "${active_bundle##*/}" >&2
		fi
	fi
	declare -p FULL_LOOP_EXTERNAL_AUTHORITY_APPROVAL_TARGETS >/dev/null 2>&1 ||
		FULL_LOOP_EXTERNAL_AUTHORITY_APPROVAL_TARGETS=()
	# GH#38007: advisory=1 (separate from diagnostic_only, which also makes the
	# Cloudron guard read-only) lets a live PR needs-maintainer-review label
	# become target pr:N so one batch command covers every missing approval.
	# Merge transports never pass it and keep the unconditional hold.
	if ! _merge_collect_external_authority_gaps "$pr_number" "$repo" "" "$diagnostic_only" 1; then
		FULL_LOOP_PRE_MERGE_BLOCKER_KIND="external-authority"
		FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL="unable to verify external/fork authority"
		return 1
	fi
	if [[ "${#FULL_LOOP_EXTERNAL_AUTHORITY_TARGETS[@]}" -gt 0 ]]; then
		local approval_targets=""
		approval_targets="${FULL_LOOP_EXTERNAL_AUTHORITY_TARGETS[*]}"
		FULL_LOOP_PRE_MERGE_BLOCKER_KIND="external-authority"
		FULL_LOOP_PRE_MERGE_BLOCKER_DETAIL="${approval_targets}"
		print_error "External/fork PR #${pr_number} has missing cryptographic development authority"
		print_info "After finalizing all approval-bound PR metadata, run this one command:"
		printf '%s approve batch %s %s\n' "$(approval_cli_prefix)" "$approval_targets" "$repo"
		return 1
	fi

	#aidevops:trust-boundary -- distinguish absent authority targets from verified
	# targets without changing the fail-closed authority evaluation above.
	if [[ "${#FULL_LOOP_EXTERNAL_AUTHORITY_APPROVAL_TARGETS[@]}" -gt 0 ]]; then
		print_success "External/fork authority preflight: verified for ${FULL_LOOP_EXTERNAL_AUTHORITY_APPROVAL_TARGETS[*]} on PR #${pr_number}"
	else
		print_success "External/fork authority preflight: no external authority targets for PR #${pr_number}"
	fi
	return 0
}

# GH#39842: commit-and-pr continuing an existing draft completes the
# draft->ready transition for worker completions and interactive --ready runs,
# behind the same pushed-head proof as non-draft creation (_effective_pr_ready).
# Interactive runs without --ready keep the draft. Failure keeps the durable draft
# and prints the exact command. Reads caller-scoped create_ready and
# FULL_LOOP_PUSHED_BRANCH. Args: $1=PR $2=repo $3=origin label. Always returns 0.
_ready_continued_draft_pr() {
	local pr_number="$1"
	local repo="$2"
	local origin_label="$3"
	local want_ready="${create_ready:-0}"
	[[ "$origin_label" != "origin:worker" ]] || want_ready=1
	[[ "$want_ready" -eq 1 ]] || return 0
	local ready_cmd="gh pr ready ${pr_number} --repo ${repo}"
	local is_draft=""
	is_draft=$(_gh_with_timeout read gh api "repos/${repo}/pulls/${pr_number}" --jq '.draft' 2>/dev/null) || is_draft=""
	# A confirmed non-draft needs nothing; an unreadable state keeps any draft
	# but still prints the recovery command.
	[[ "$is_draft" != "false" ]] || return 0
	if [[ "$is_draft" != "true" ]]; then
		print_warning "Could not read draft state of continued PR #${pr_number}; if it is still draft, run: ${ready_cmd}"
		return 0
	fi
	local head_branch="${FULL_LOOP_PUSHED_BRANCH:-}"
	[[ -n "$head_branch" ]] || head_branch=$(git branch --show-current 2>/dev/null || echo "")
	if [[ "$(_effective_pr_ready 1 "$head_branch")" != "1" ]]; then
		print_warning "Continued PR #${pr_number} stays draft until its pushed head is verified; then run: ${ready_cmd}"
		return 0
	fi
	if _gh_with_timeout write gh pr ready "$pr_number" --repo "$repo" >/dev/null 2>&1; then # aidevops-allow: raw-gh-wrapper
		print_info "Marked continued draft PR #${pr_number} ready for review"
		return 0
	fi
	print_warning "Could not mark continued draft PR #${pr_number} ready; run: ${ready_cmd}"
	return 0
}
