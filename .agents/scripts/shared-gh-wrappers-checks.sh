#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Shared GH Wrappers -- PR Check Status (REST check-suites/check-runs)
# =============================================================================
# REST-based PR check status helpers (GH#21799). Replaces the GraphQL
# `statusCheckRollup` field — the heaviest single field in the pulse's
# GraphQL payload — with per-PR REST calls that hit the separate REST
# budget pool (5000/hr, mostly unused) instead of the shared GraphQL pool.
#
# Why this exists:
#   - GraphQL `statusCheckRollup` is ~21KB per PR, ~230KB per pulse cycle
#     across 11 open PRs (cycle observed via `gh-api-instrument.sh report`).
#   - REST `/commits/{sha}/check-suites` is ~1.3KB per PR (~15x smaller),
#     uses a separate budget pool, and returns conclusion+status enough to
#     derive PASS/FAIL/PENDING.
#   - For consumers that need per-context names (required-status-checks
#     filtering, name-based check exclusions), `/commits/{sha}/check-runs`
#     is heavier (~111KB per PR) but still hits the separate REST pool —
#     and is only used in single-PR paths (merge gate, NMR recovery).
#
# Public API:
#   gh_pr_check_status_rest <slug> <sha>
#     → echoes "PASS" | "FAIL" | "PENDING" | "none"
#       Aggregate status derived from check-suites conclusions.
#       Use for any consumer that only needs the rolled-up state.
#
#   gh_pr_check_runs_rest <slug> <sha>
#     → echoes JSON array of check-runs ([{id,name,conclusion,status}, ...])
#       in creation order: the newest run per name is the last match.
#       Use when per-context filtering by name is required (e.g.
#       skip-by-name in NMR/merge-gate pipelines).
#
#   gh_pr_check_status_rest_batch <slug> <pr_json>
#     → echoes JSON array [{"number":N,"status":"..."},...].
#       Convenience for prefetch/capacity/governor consumers that fetch a
#       PR list (with .number and .headRefOid) and need each PR's
#       aggregated status.
#
#   gh_pr_checks_exact_json <slug> <pr_number> <required|all>
#     → echoes the internal `gh pr checks --json` field superset while every
#       GraphQL page reports its own operation-owned rateLimit.cost.
#
#   gh_pr_checks_observed_json <slug> <pr_number> <required|all> <head_sha>
#     → coalesces short-lived immutable-head observations. Consequential gates
#       must continue to call gh_pr_checks_exact_json directly.
#
# Usage: source "${SCRIPT_DIR}/shared-gh-wrappers-checks.sh"
#
# Dependencies:
#   - gh CLI (for `gh api`)
#   - jq
#   - bash 3.2+ (no associative arrays / nameref usage)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]:-}" == "${0:-}" ]] && set -euo pipefail

# Include guard
[[ -n "${_SHARED_GH_WRAPPERS_CHECKS_LIB_LOADED:-}" ]] && return 0
_SHARED_GH_WRAPPERS_CHECKS_LIB_LOADED=1

_gh_checks_lib_dir="${_SHARED_GH_WRAPPERS_DIR:-}"
if [[ -z "$_gh_checks_lib_dir" && -n "${BASH_SOURCE[0]:-}" ]]; then
	_gh_checks_lib_dir="${BASH_SOURCE[0]%/*}"
	[[ "$_gh_checks_lib_dir" == "${BASH_SOURCE[0]}" ]] && _gh_checks_lib_dir="."
elif [[ -z "$_gh_checks_lib_dir" && -n "${ZSH_VERSION:-}" && -f "${0:-}" ]]; then
	_gh_checks_lib_dir="${0%/*}"
	[[ "$_gh_checks_lib_dir" == "$0" ]] && _gh_checks_lib_dir="."
fi
if ! declare -F gh_request_state_singleflight_begin >/dev/null 2>&1 && [[ -f "${_gh_checks_lib_dir}/shared-gh-request-state.sh" ]]; then
	# shellcheck source=./shared-gh-request-state.sh
	# shellcheck disable=SC1091
	source "${_gh_checks_lib_dir}/shared-gh-request-state.sh"
fi
unset _gh_checks_lib_dir

_GH_PR_CHECK_STATUS_SCHEMA="aidevops-gh-pr-check-status/v1"
_GH_PR_CHECK_STATUS_PROJECTION="check-suites-aggregate/v1"
_GH_PR_CHECK_STATUS_SOURCE="rest-check-suites"
_GH_PR_CHECK_STATUS_NONE=none
# Shared jq verdict over objects with .conclusion (check suites or the newest
# check run per name). $cancelled is the state for a cancellation with no real
# failure: suites defer it for named resolution (GH#40660), runs treat it as FAIL.
# shellcheck disable=SC2016 # $cancelled is a jq parameter.
_GH_PR_CHECK_VERDICT_JQ='def check_verdict($cancelled):
	if all(.conclusion == "success" or .conclusion == "skipped" or .conclusion == "neutral") then "PASS"
	elif any(.conclusion == "failure" or .conclusion == "timed_out") then "FAIL"
	elif any(.conclusion == "cancelled") then $cancelled
	else "PENDING"
	end;'
_GH_PR_CHECK_STATUS_CACHE_PUT_OK=0
_GH_PR_CHECK_STATUS_FETCH_INVALIDATED=0
_GH_PR_CHECK_STATUS_INVALIDATION_INITIAL="${_GHRS_INVALIDATION_INITIAL:-0000000000000000000000000000000000000000000000000000000000000000}"
_GH_PR_CHECKS_OBSERVATION_SCHEMA="aidevops-gh-pr-checks-observation/v1"
_GH_PR_CHECKS_OBSERVATION_PROJECTION="status-rollup-exact/v1"
_GH_PR_CHECKS_OBSERVATION_SOURCE="graphql-status-rollup"
_GH_PR_CHECKS_OBSERVATION_PUT_OK=0
_GH_PR_CHECKS_OBSERVATION_CACHE_HIT=0
_GH_PR_CHECKS_OBSERVATION_COORDINATION_EXIT=3
_GH_PR_CHECKS_JSON_ARRAY_TYPE='array'
_GH_PR_CHECKS_JSON_NUMBER_TYPE='number'
_GH_PR_CHECKS_VALIDATION_STATUS='validated'

#######################################
# Record an observational check-status cache decision without counting an HTTP
# attempt. The transport wrapper records actual REST attempts separately.
# Args: $1=decision
#######################################
_gh_pr_check_status_cache_record() {
	local decision="$1"
	if declare -F gh_record_call >/dev/null 2>&1; then
		gh_record_call other gh_pr_check_status_cache unknown other "$decision" "" cache 2>/dev/null || true
	fi
	if declare -F gh_record_efficiency_evidence >/dev/null 2>&1; then
		case "$decision" in
		hit-empty)
			gh_record_efficiency_evidence cache.fresh_empty_hits 1 2>/dev/null || true
			;;
		hit-*)
			gh_record_efficiency_evidence cache.fresh_hits 1 2>/dev/null || true
			;;
		miss | bypass | bypass-disabled)
			gh_record_efficiency_evidence cache.misses 1 2>/dev/null || true
			;;
		invalid | invalid-* | refresh-*)
			gh_record_efficiency_evidence cache.misses 1 2>/dev/null || true
			gh_record_efficiency_evidence cache.stale 1 2>/dev/null || true
			gh_record_efficiency_evidence guardrails.stale_snapshot_detections 1 2>/dev/null || true
			gh_record_efficiency_evidence guardrails.forced_live_refreshes 1 2>/dev/null || true
			;;
		invalidate)
			gh_record_efficiency_evidence cache.invalidated 1 2>/dev/null || true
			;;
		fetch)
			gh_record_efficiency_evidence path_budgets.aggregate_check_fetches 1 2>/dev/null || true
			if [[ "${AIDEVOPS_GH_API_EFFICIENCY_CYCLE_ID:-}" =~ ^[0-9]+$ ]]; then
				gh_record_efficiency_evidence path_budgets.cycle_scoped_aggregate_check_fetches 1 2>/dev/null || true
			fi
			;;
		publish-fenced | publish-invalidated)
			gh_record_efficiency_evidence guardrails.stale_snapshot_detections 1 2>/dev/null || true
			;;
		esac
	fi
	return 0
}

_gh_pr_check_status_record_actionable_head() {
	local slug="$1"
	local sha="$2"
	local normalized_sha=""
	local token=""
	local cycle_id="${AIDEVOPS_GH_API_EFFICIENCY_CYCLE_ID:-}"
	local cycle_token=""
	_gh_pr_check_status_cache_identity_valid "$slug" "$sha" || return 0
	declare -F gh_record_efficiency_evidence >/dev/null 2>&1 || return 0
	gh_record_efficiency_evidence population.actionable_changes 1 2>/dev/null || true
	normalized_sha=$(printf '%s' "$sha" | tr '[:upper:]' '[:lower:]')
	if declare -F _ghrs_digest >/dev/null 2>&1; then
		token=$(_ghrs_digest "$normalized_sha") || token=""
	fi
	if [[ -n "$token" ]]; then
		gh_record_efficiency_evidence population.actionable_head_token "$token" 2>/dev/null || true
	else
		gh_record_efficiency_evidence population.actionable_head_hash_failures 1 2>/dev/null || true
	fi
	[[ "$cycle_id" =~ ^[0-9]+$ ]] || return 0
	if declare -F _ghrs_digest >/dev/null 2>&1; then
		cycle_token=$(_ghrs_digest "${cycle_id}"$'\034'"${normalized_sha}") || cycle_token=""
	fi
	if [[ -n "$cycle_token" ]]; then
		gh_record_efficiency_evidence path_budgets.cycle_scoped_actionable_head_token "$cycle_token" 2>/dev/null || true
	else
		gh_record_efficiency_evidence path_budgets.cycle_scoped_actionable_head_hash_failures 1 2>/dev/null || true
	fi
	return 0
}

#######################################
# Resolve the non-secret auth identity used to isolate cache entries.
#######################################
_gh_pr_check_status_cache_auth_scope() {
	printf '%s|%s' "${AIDEVOPS_GH_CHECK_STATUS_CACHE_AUTH_SCOPE:-${GH_HOST:-github.com}|${AIDEVOPS_GH_AUTH_MODE:-gh}|${AIDEVOPS_GH_AUTH_PRINCIPAL:-default}}" "${AIDEVOPS_GH_API_POOL:-default}"
	return 0
}

#######################################
# Emit the current epoch. Kept as a seam for deterministic TTL tests.
#######################################
_gh_pr_check_status_cache_now() {
	date +%s 2>/dev/null || printf '0\n'
	return 0
}

#######################################
# Validate the immutable cache identity. GitHub currently returns full
# 40-character hex OIDs; 64-character OIDs are accepted for SHA-256 repositories.
# Args: $1=repo slug, $2=full head SHA
#######################################
_gh_pr_check_status_cache_identity_valid() {
	local slug="$1"
	local sha="$2"
	[[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
	[[ "$sha" =~ ^[A-Fa-f0-9]{40}$ || "$sha" =~ ^[A-Fa-f0-9]{64}$ ]] || return 1
	return 0
}

#######################################
# Classify aggregate states for bounded expiry.
# Args: $1=PASS|FAIL|PENDING|none
# Stdout: terminal|actionable
#######################################
_gh_pr_check_status_cache_class() {
	local check_state="$1"
	case "$check_state" in
	PASS | FAIL) printf 'terminal\n' ;;
	PENDING | none) printf 'actionable\n' ;;
	*) return 1 ;;
	esac
	return 0
}

#######################################
# Resolve a validated bounded TTL. Terminal observations default to six hours
# (maximum seven days); pending/none observations default to 30 seconds
# (maximum five minutes) so actionable changes refresh promptly.
# Args: $1=terminal|actionable
#######################################
_gh_pr_check_status_cache_ttl() {
	local expiry_class="$1"
	local ttl="" default_ttl="" max_ttl=""
	case "$expiry_class" in
	terminal)
		default_ttl=21600
		max_ttl=604800
		ttl="${AIDEVOPS_GH_CHECK_STATUS_CACHE_TERMINAL_TTL:-$default_ttl}"
		;;
	actionable)
		default_ttl=30
		max_ttl=300
		ttl="${AIDEVOPS_GH_CHECK_STATUS_CACHE_ACTIONABLE_TTL:-$default_ttl}"
		;;
	*) return 1 ;;
	esac
	if [[ ! "$ttl" =~ ^[0-9]+$ || "$ttl" -le 0 || "$ttl" -gt "$max_ttl" ]]; then
		ttl="$default_ttl"
	fi
	printf '%s\n' "$ttl"
	return 0
}

#######################################
# Build a collision-resistant cache key from auth scope, repository, exact full
# head SHA, and aggregate projection version.
# Args: $1=repo slug, $2=full head SHA
#######################################
_gh_pr_check_status_cache_key() {
	local slug="$1"
	local sha="$2"
	local auth_scope="" material="" key=""
	_gh_pr_check_status_cache_identity_valid "$slug" "$sha" || return 1
	auth_scope="$(_gh_pr_check_status_cache_auth_scope)"
	material="${auth_scope}"$'\034'"${slug}"$'\034'"${sha}"$'\034'"${_GH_PR_CHECK_STATUS_PROJECTION}"
	if command -v shasum >/dev/null 2>&1; then
		key=$(printf '%s' "$material" | shasum -a 256 | awk '{print $1}')
	elif command -v openssl >/dev/null 2>&1; then
		key=$(printf '%s' "$material" | openssl dgst -sha256 | awk '{print $NF}')
	else
		return 1
	fi
	[[ -n "$key" ]] || return 1
	printf '%s\n' "$key"
	return 0
}

_gh_pr_check_status_request_key() {
	local slug="$1"
	local sha="$2"
	declare -F gh_request_state_request_key >/dev/null 2>&1 || return 1
	gh_request_state_request_key "$slug" check-suites-aggregate \
		"$_GH_PR_CHECK_STATUS_PROJECTION" "$sha" rest-core
	return $?
}

_gh_pr_check_status_invalidation_key() {
	local slug="$1"
	local sha="$2"
	declare -F gh_request_state_invalidation_key >/dev/null 2>&1 || return 1
	gh_request_state_invalidation_key "$slug" check-suites-aggregate \
		"$_GH_PR_CHECK_STATUS_PROJECTION" "$sha"
	return $?
}

_gh_pr_check_status_invalidation_generation() {
	local slug="$1"
	local sha="$2"
	local request_key=""
	if ! declare -F gh_request_state_invalidation_generation_get >/dev/null 2>&1; then
		printf '%s\n' "$_GH_PR_CHECK_STATUS_INVALIDATION_INITIAL"
		return 0
	fi
	request_key="$(_gh_pr_check_status_invalidation_key "$slug" "$sha")" || return 1
	gh_request_state_invalidation_generation_get "$request_key"
	return $?
}

_gh_pr_check_status_invalidation_generation_is_current() {
	local slug="$1"
	local sha="$2"
	local generation="$3"
	local invalidation_key=""
	invalidation_key="$(_gh_pr_check_status_invalidation_key "$slug" "$sha")" || return 1
	gh_request_state_invalidation_generation_is_current "$invalidation_key" "$generation"
	return $?
}

#######################################
# Resolve a private disposable cache path.
# Args: $1=repo slug, $2=full head SHA
#######################################
_gh_pr_check_status_cache_path() {
	local slug="$1"
	local sha="$2"
	local dir="${AIDEVOPS_GH_CHECK_STATUS_CACHE_DIR:-${HOME}/.aidevops/cache/gh-pr-check-status}"
	local key=""
	key="$(_gh_pr_check_status_cache_key "$slug" "$sha")" || return 1
	mkdir -p "$dir" 2>/dev/null || return 1
	chmod 700 "$dir" 2>/dev/null || return 1
	printf '%s/entry-%s.json\n' "$dir" "$key"
	return 0
}

#######################################
# Emit a fresh validated aggregate state from cache.
# Args: $1=repo slug, $2=full head SHA
# Returns: 0=hit, 1=miss/stale/invalid/disabled
#######################################
_gh_pr_check_status_cache_get() {
	local slug="$1"
	local sha="$2"
	if [[ "${AIDEVOPS_GH_CHECK_STATUS_CACHE_DISABLE:-0}" == "1" ]]; then
		_gh_pr_check_status_cache_record bypass-disabled
		return 1
	fi
	if ! _gh_pr_check_status_cache_identity_valid "$slug" "$sha"; then
		_gh_pr_check_status_cache_record bypass-invalid-identity
		return 1
	fi

	local path="" auth_scope="" entry="" invalidation_generation=""
	path="$(_gh_pr_check_status_cache_path "$slug" "$sha")" || {
		_gh_pr_check_status_cache_record bypass
		return 1
	}
	[[ -s "$path" ]] || {
		_gh_pr_check_status_cache_record miss
		return 1
	}
	auth_scope="$(_gh_pr_check_status_cache_auth_scope)"
	invalidation_generation="$(_gh_pr_check_status_invalidation_generation "$slug" "$sha")" || {
		_gh_pr_check_status_cache_record invalid-invalidation-marker
		return 1
	}
	entry=$(jq -er --arg schema "$_GH_PR_CHECK_STATUS_SCHEMA" \
		--arg repository "$slug" --arg head_sha "$sha" \
		--arg projection "$_GH_PR_CHECK_STATUS_PROJECTION" \
		--arg auth_scope "$auth_scope" --arg source "$_GH_PR_CHECK_STATUS_SOURCE" \
		--arg none_state "$_GH_PR_CHECK_STATUS_NONE" \
		--arg invalidation_generation "$invalidation_generation" \
		--arg invalidation_initial "$_GH_PR_CHECK_STATUS_INVALIDATION_INITIAL" '
		select(
			.schema == $schema and .repository == $repository and
			.head_sha == $head_sha and .projection == $projection and
			.auth_scope == $auth_scope and .source == $source and
			(.invalidation_generation // $invalidation_initial) == $invalidation_generation and
			.validation == "validated" and
			(.fetched_at | type == "number" and floor == .) and
			(
				((.state == "PASS" or .state == "FAIL") and .expiry_class == "terminal") or
				((.state == "PENDING" or .state == $none_state) and .expiry_class == "actionable")
			)
		) |
		[.state, (.fetched_at | tostring), .expiry_class] | @tsv' "$path" 2>/dev/null) || entry=""
	if [[ -z "$entry" ]]; then
		_gh_pr_check_status_cache_record invalid
		return 1
	fi

	local check_state="" fetched_at="" expiry_class="" ttl="" now="" age=0
	IFS=$'\t' read -r check_state fetched_at expiry_class <<<"$entry"
	ttl="$(_gh_pr_check_status_cache_ttl "$expiry_class")" || return 1
	now="$(_gh_pr_check_status_cache_now)"
	if [[ ! "$now" =~ ^[0-9]+$ || ! "$fetched_at" =~ ^[0-9]+$ ]]; then
		_gh_pr_check_status_cache_record invalid-time
		return 1
	fi
	age=$((now - fetched_at))
	if [[ "$age" -lt 0 || "$age" -gt "$ttl" ]]; then
		_gh_pr_check_status_cache_record "refresh-${expiry_class}"
		return 1
	fi
	if [[ "$check_state" == "$_GH_PR_CHECK_STATUS_NONE" ]]; then
		_gh_pr_check_status_cache_record hit-empty
	else
		_gh_pr_check_status_cache_record "hit-${expiry_class}"
	fi
	printf '%s\n' "$check_state"
	return 0
}

#######################################
# Atomically store one validated aggregate observation. Concurrent writers use
# unique temp files; last-writer-wins is safe for the same immutable identity.
# Args: $1=repo slug, $2=full head SHA, $3=aggregate state,
#       $4=request invalidation generation (optional)
#######################################
_gh_pr_check_status_cache_put() {
	local slug="$1"
	local sha="$2"
	local check_state="$3"
	local invalidation_generation="${4:-}"
	_GH_PR_CHECK_STATUS_CACHE_PUT_OK=0
	[[ "${AIDEVOPS_GH_CHECK_STATUS_CACHE_DISABLE:-0}" != "1" ]] || return 0
	_gh_pr_check_status_cache_identity_valid "$slug" "$sha" || return 0
	local expiry_class="" path="" dir="" tmp="" now="" auth_scope=""
	expiry_class="$(_gh_pr_check_status_cache_class "$check_state")" || return 0
	if [[ -z "$invalidation_generation" ]]; then
		invalidation_generation="$(_gh_pr_check_status_invalidation_generation "$slug" "$sha")" || return 0
	fi
	path="$(_gh_pr_check_status_cache_path "$slug" "$sha")" || return 0
	dir="${path%/*}"
	now="$(_gh_pr_check_status_cache_now)"
	[[ "$now" =~ ^[0-9]+$ ]] || return 0
	auth_scope="$(_gh_pr_check_status_cache_auth_scope)"
	tmp=$(mktemp "${dir}/.pr-check-status.XXXXXX" 2>/dev/null) || return 0
	chmod 600 "$tmp" 2>/dev/null || {
		rm -f "$tmp"
		return 0
	}
	if ! jq -n --arg schema "$_GH_PR_CHECK_STATUS_SCHEMA" \
		--arg repository "$slug" --arg head_sha "$sha" \
		--arg projection "$_GH_PR_CHECK_STATUS_PROJECTION" \
		--arg auth_scope "$auth_scope" --arg state "$check_state" \
		--arg expiry_class "$expiry_class" --arg source "$_GH_PR_CHECK_STATUS_SOURCE" \
		--arg invalidation_generation "$invalidation_generation" \
		--argjson fetched_at "$now" \
		'{schema:$schema,repository:$repository,head_sha:$head_sha,projection:$projection,
		auth_scope:$auth_scope,state:$state,fetched_at:$fetched_at,
		expiry_class:$expiry_class,source:$source,validation:"validated",
		invalidation_generation:$invalidation_generation}' >"$tmp"; then
		rm -f "$tmp"
		return 0
	fi
	if mv "$tmp" "$path" 2>/dev/null; then
		_GH_PR_CHECK_STATUS_CACHE_PUT_OK=1
		_gh_pr_check_status_cache_record "store-${expiry_class}"
	else
		rm -f "$tmp"
	fi
	return 0
}

#######################################
# Idempotently invalidate one repository/full-head/projection/auth entry. This
# interface is intentionally webhook-agnostic for the later invalidation phase.
# Args: $1=repo slug, $2=full head SHA
#######################################
gh_pr_check_status_cache_invalidate() {
	local slug="$1"
	local sha="$2"
	local path=""
	local request_key=""
	request_key="$(_gh_pr_check_status_invalidation_key "$slug" "$sha")" || return 1
	declare -F gh_request_state_invalidate >/dev/null 2>&1 || return 1
	gh_request_state_invalidate "$request_key" || return 1
	path="$(_gh_pr_check_status_cache_path "$slug" "$sha")" || return 0
	rm -f "$path" || return 1
	_gh_pr_check_status_cache_record invalidate
	return 0
}

#######################################
# Internal: invoke a read-only `gh api` request with a wall-clock cap.
#
# Prefer the shared `_gh_with_timeout` wrapper when this sub-library is loaded
# through shared-gh-wrappers.sh. Keep a local fallback because some tests and
# single-purpose pulse helpers source shared-gh-wrappers-checks.sh directly.
#
# Args:
#   $1 - REST API endpoint
#   $@ - remaining gh api arguments
# Returns: passthrough command exit code (124 when coreutils timeout fires)
#######################################
_gh_checks_api_read() {
	local endpoint="$1"
	shift

	if declare -f _gh_with_timeout >/dev/null 2>&1; then
		_gh_with_timeout read gh api "$endpoint" "$@"
		return $?
	fi

	local secs="${AIDEVOPS_GH_READ_TIMEOUT:-15}"
	if command -v timeout >/dev/null 2>&1; then
		timeout "$secs" gh api "$endpoint" "$@"
		return $?
	elif command -v gtimeout >/dev/null 2>&1; then
		gtimeout "$secs" gh api "$endpoint" "$@"
		return $?
	fi

	gh api "$endpoint" "$@"
	return $?
}

#######################################
# Emit a stable diagnostic for an indeterminate exact PR-check read.
# Args: $1=detail
#######################################
_gh_pr_checks_exact_error() {
	local detail="$1"
	printf 'gh_pr_checks_exact_json: %s\n' "$detail" >&2
	return 0
}

#######################################
# Preserve a cooldown classification while keeping the public exact-check
# helper contract at exit 2 for API/parse failures.
# Args: $1=operation detail, $2=read exit, $3=captured diagnostics
#######################################
_gh_pr_checks_exact_read_error() {
	local operation="$1"
	local read_exit="$2"
	local diagnostics="${3:-}"
	local expires_at="unknown"
	local line=""

	while IFS= read -r line; do
		case "$line" in
		'[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission '*)
			_gh_pr_checks_exact_error "${line} operation=${operation}"
			return 0
			;;
		esac
	done <<<"$diagnostics"

	if [[ "$read_exit" -eq 75 ]] &&
		declare -F _gh_secondary_cooldown_active >/dev/null 2>&1 &&
		_gh_secondary_cooldown_active; then
		if declare -F _gh_secondary_cooldown_expires_at >/dev/null 2>&1; then
			expires_at="$(_gh_secondary_cooldown_expires_at 2>/dev/null || printf 'unknown')"
		fi
		[[ "$expires_at" =~ ^[0-9]+$ ]] || expires_at="unknown"
		_gh_pr_checks_exact_error "error_kind=github-api-cooldown expires_at=${expires_at} operation=${operation}"
		return 0
	fi
	if [[ "$read_exit" -eq 75 ]]; then
		_gh_pr_checks_exact_error "error_kind=github-api-read-deferred attempted=false deferred_by=transport retry_at=unknown operation=${operation}"
		return 0
	fi

	_gh_pr_checks_exact_error "error_kind=github-api-failure attempted=true exit_code=${read_exit} operation=${operation}"
	return 0
}

#######################################
# Normalize and deduplicate collected status-rollup pages like gh CLI 2.96.0.
# The newest StatusContext wins by context name. The newest CheckRun wins by
# name/workflow/event. Deduplication happens before required-only filtering.
#
# Args: $1=required|all, $2=JSON-lines file containing one nodes array per page
# Stdout: normalized JSON array
# Returns: 0=valid, 1=invalid response shape
#######################################
_gh_pr_checks_exact_aggregate() {
	local mode="$1"
	local pages_file="$2"
	local array_type='array'
	local required_mode='required'

	jq -cs --arg mode "$mode" --arg array_type "$array_type" \
		--arg required_mode "$required_mode" '
		def bucket_for($state):
			if $state == "SUCCESS" then "pass"
			elif ($state == "SKIPPED" or $state == "NEUTRAL") then "skipping"
			elif ($state == "ERROR" or $state == "FAILURE" or $state == "TIMED_OUT" or $state == "ACTION_REQUIRED") then "fail"
			elif $state == "CANCELLED" then "cancel"
			else "pending" end;
		if all(.[]; type == $array_type) then add else error("invalid page collection") end
		| map(
			if .__typename == "StatusContext" then
				(.state // "") as $state
				| {
					_dedup_key: ("status\u0000" + .context),
					_sort_at: (.createdAt // ""),
					isRequired: .isRequired,
					name: .context,
					state: $state,
					startedAt: (.createdAt // ""),
					completedAt: "",
					link: (.targetUrl // ""),
					bucket: bucket_for($state),
					event: "",
					workflow: "",
					description: (.description // "")
				}
			elif .__typename == "CheckRun" then
				(.checkSuite.workflowRun.workflow.name // "") as $workflow
				| (.checkSuite.workflowRun.event // "") as $event
				| (if .status == "COMPLETED" then (.conclusion // "") else (.status // "") end) as $state
				| {
					_dedup_key: ("check\u0000" + .name + "\u0000" + $workflow + "\u0000" + $event),
					# IDs retain creation order even when a queued run has no startedAt.
					_sort_id: (.databaseId // 0),
					_sort_at: (.startedAt // ""),
					isRequired: .isRequired,
					name: .name,
					state: $state,
					startedAt: (.startedAt // ""),
					completedAt: (.completedAt // ""),
					link: (.detailsUrl // ""),
					bucket: bucket_for($state),
					event: $event,
					workflow: $workflow,
					description: ""
				}
			else error("unsupported check context") end
		)
		| sort_by(._sort_id // 0, ._sort_at) | reverse
		| reduce .[] as $item (
			{seen: {}, items: []};
			if .seen[$item._dedup_key] then .
			else .seen[$item._dedup_key] = true | .items += [$item] end
		)
		| .items
		| if $mode == $required_mode then map(select(.isRequired == true)) else . end
		| map(del(._dedup_key, ._sort_id, ._sort_at, .isRequired))
	' "$pages_file" 2>/dev/null
	return $?
}

#######################################
# Resolve and validate the immutable identity needed for an exact PR-check read.
# Args: $1=repo slug, $2=numeric PR
# Stdout: PR node ID, head ref, and head SHA as TSV
# Returns: 0=valid identity, 2=API/parse failure
#######################################
_gh_pr_checks_exact_identity() {
	local slug="$1"
	local pr_number="$2"
	local identity_json="" identity=""
	local identity_exit=0 diagnostics_file="" diagnostics=""
	local object_type='object'
	local string_type='string'

	diagnostics_file=$(mktemp "${AIDEVOPS_TEMP_DIR:-${TMPDIR:-/tmp}}/aidevops-gh-pr-identity.XXXXXX" 2>/dev/null) || {
		_gh_pr_checks_exact_error "pull-request identity diagnostic capture was unavailable"
		return 2
	}
	identity_json=$(AIDEVOPS_GH_QUOTA_COST=1 \
		AIDEVOPS_GH_ROUTE_DECISION="gh-pr-checks-identity-rest" \
		_gh_checks_api_read "repos/${slug}/pulls/${pr_number}" 2>"$diagnostics_file") || identity_exit=$?
	diagnostics=$(<"$diagnostics_file")
	rm -f "$diagnostics_file"
	if [[ "$identity_exit" -ne 0 ]]; then
		_gh_pr_checks_exact_read_error "pull-request-identity-read" "$identity_exit" "$diagnostics"
		return 2
	fi
	identity=$(printf '%s' "$identity_json" | jq -er --argjson expected "$pr_number" \
		--arg object_type "$object_type" --arg string_type "$string_type" '
		select(type == $object_type and .number == $expected)
		| select((.node_id | type) == $string_type and (.node_id | length) > 0)
		| select((.head.ref | type) == $string_type and (.head.ref | length) > 0)
		| select((.head.sha | type) == $string_type and (.head.sha | test("^[0-9A-Fa-f]{40}$|^[0-9A-Fa-f]{64}$")))
		| [.node_id, .head.ref, .head.sha] | @tsv
	' 2>/dev/null) || identity=""
	if [[ -z "$identity" ]]; then
		_gh_pr_checks_exact_error "pull-request identity response was malformed"
		return 2
	fi
	printf '%s\n' "$identity"
	return 0
}

#######################################
# Emit the bounded status-rollup query used by exact PR-check reads.
# Stdout: GraphQL query
#######################################
_gh_pr_checks_exact_query() {
	# CheckRun.event is part of GitHub CLI's duplicate identity on hosts that
	# support it. A host returning a field error fails closed rather than silently
	# collapsing distinct workflow events into one check.
	# shellcheck disable=SC2016
	printf '%s\n' 'query PullRequestStatusChecks($id: ID!, $endCursor: String) {
		node(id: $id) {
			__typename
			... on PullRequest {
				statusCheckRollup: commits(last: 1) {
					nodes {
						commit {
							statusCheckRollup {
								contexts(first: 100, after: $endCursor) {
									nodes {
										__typename
										... on StatusContext {
											context state targetUrl createdAt description
											isRequired(pullRequestId: $id)
										}
										... on CheckRun {
											databaseId name status conclusion startedAt completedAt detailsUrl
											checkSuite { workflowRun { event workflow { name } } }
											isRequired(pullRequestId: $id)
										}
									}
									pageInfo { hasNextPage endCursor }
								}
							}
						}
					}
				}
			}
		}
		rateLimit { cost }
	}'
	return 0
}

#######################################
# Validate one status-rollup page and return its pagination metadata.
# GitHub returns `commit.statusCheckRollup: null` when the head commit has no
# check runs or status contexts (GH#40059). That is a complete, valid empty
# page ("absent"), not a partial response; every other shape stays fail-closed.
# Args: $1=GraphQL response JSON
# Stdout: hasNextPage, rollup presence (present|absent), and endCursor as TSV
#         (the possibly-empty cursor stays last so `read` cannot shift fields)
# Returns: 0=valid page, 1=partial or malformed page
#######################################
_gh_pr_checks_exact_page_meta() {
	local response="$1"
	local object_type='object'
	local array_type='array'
	local string_type='string'
	local boolean_type='boolean'

	printf '%s' "$response" | jq -er --arg object_type "$object_type" \
		--arg array_type "$array_type" --arg string_type "$string_type" \
		--arg boolean_type "$boolean_type" '
		select(type == $object_type)
		| select(((.errors // []) | type) == $array_type and ((.errors // []) | length) == 0)
		| select((.data.rateLimit.cost | type) == "number" and .data.rateLimit.cost > 0 and (.data.rateLimit.cost | floor) == .data.rateLimit.cost)
		| select(.data.node.__typename == "PullRequest")
		| .data.node.statusCheckRollup.nodes as $commits
		| select(($commits | type) == $array_type and ($commits | length) == 1)
		| select(($commits[0].commit | type) == $object_type and ($commits[0].commit | has("statusCheckRollup")))
		| $commits[0].commit.statusCheckRollup as $rollup
		| if $rollup == null then
			[false, "absent", ""] | @tsv
		else
			$rollup.contexts as $contexts
			| select(($contexts | type) == $object_type)
			| select(($contexts.nodes | type) == $array_type)
			| select(all($contexts.nodes[];
				(.__typename == "StatusContext" and (.context | type) == $string_type and (.context | length) > 0 and (.state | type) == $string_type and (.isRequired | type) == $boolean_type)
				or
				(.__typename == "CheckRun" and (.name | type) == $string_type and (.name | length) > 0 and (.status | type) == $string_type and (.isRequired | type) == $boolean_type)
			))
			| select(($contexts.pageInfo.hasNextPage | type) == $boolean_type)
			| select(($contexts.pageInfo.hasNextPage == false) or (($contexts.pageInfo.endCursor | type) == $string_type and ($contexts.pageInfo.endCursor | length) > 0))
			| [$contexts.pageInfo.hasNextPage, "present", ($contexts.pageInfo.endCursor // "")] | @tsv
		end
	' 2>/dev/null
	return $?
}

#######################################
# Collect every bounded status-rollup page into a JSON-lines file.
# Args: $1=PR node ID, $2=GraphQL query, $3=page file, $4=max pages
# Returns: 0=complete collection, 2=API/parse/pagination failure
#######################################
_gh_pr_checks_exact_collect_pages() {
	local node_id="$1"
	local query="$2"
	local pages_file="$3"
	local max_pages="$4"
	local page_number=0 cursor="" next_cursor="" has_next="" page_meta="" rollup_state=""
	local response="" nodes_json="" seen_cursors=$'\n' cursor_flag="" cursor_field=""
	local diagnostics_file="" diagnostics=""
	local false_text='false'
	local absent_rollup='absent'

	while true; do
		page_number=$((page_number + 1))
		if [[ "$page_number" -gt "$max_pages" ]]; then
			rm -f "$pages_file"
			_gh_pr_checks_exact_error "status-rollup pagination exceeded ${max_pages} pages"
			return 2
		fi
		if [[ -n "$cursor" ]]; then
			cursor_flag="-f"
			cursor_field="endCursor=${cursor}"
		else
			cursor_flag="-F"
			cursor_field="endCursor=null"
		fi
		local response_exit=0
		diagnostics_file=$(mktemp "${AIDEVOPS_TEMP_DIR:-${TMPDIR:-/tmp}}/aidevops-gh-pr-rollup.XXXXXX" 2>/dev/null) || {
			rm -f "$pages_file"
			_gh_pr_checks_exact_error "status-rollup diagnostic capture was unavailable"
			return 2
		}
		response=$(AIDEVOPS_GH_GRAPHQL_COST_FROM_RESPONSE=1 \
			AIDEVOPS_GH_ROUTE_DECISION="gh-pr-checks-status-rollup-exact-cost" \
			_gh_checks_api_read graphql -f id="$node_id" "$cursor_flag" "$cursor_field" -f query="$query" 2>"$diagnostics_file") || response_exit=$?
		diagnostics=$(<"$diagnostics_file")
		rm -f "$diagnostics_file"
		if [[ "$response_exit" -ne 0 ]]; then
			rm -f "$pages_file"
			_gh_pr_checks_exact_read_error "status-rollup-page-${page_number}-read" "$response_exit" "$diagnostics"
			return 2
		fi
		page_meta=$(_gh_pr_checks_exact_page_meta "$response") || page_meta=""
		if [[ -z "$page_meta" ]]; then
			_gh_pr_checks_exact_error "status-rollup page ${page_number} response was partial or malformed"
			return 2
		fi
		IFS=$'\t' read -r has_next rollup_state next_cursor <<<"$page_meta"
		if [[ "$rollup_state" == "$absent_rollup" ]]; then
			# A rollup that vanishes after page 1 means the head changed mid-read.
			if [[ "$page_number" -ne 1 ]]; then
				_gh_pr_checks_exact_error "status-rollup page ${page_number} lost its rollup during pagination (partial)"
				return 2
			fi
			nodes_json='[]'
		else
			nodes_json=$(printf '%s' "$response" | jq -c '.data.node.statusCheckRollup.nodes[0].commit.statusCheckRollup.contexts.nodes' 2>/dev/null) || nodes_json=""
		fi
		if [[ -z "$nodes_json" ]]; then
			_gh_pr_checks_exact_error "status-rollup page ${page_number} contexts were unavailable"
			return 2
		fi
		printf '%s\n' "$nodes_json" >>"$pages_file" || {
			_gh_pr_checks_exact_error "status-rollup page collection failed"
			return 2
		}
		if [[ "$has_next" == "$false_text" ]]; then
			return 0
		fi
		if [[ -z "$next_cursor" || "$seen_cursors" == *$'\n'"$next_cursor"$'\n'* ]]; then
			_gh_pr_checks_exact_error "status-rollup pagination cursor was incomplete or repeated"
			return 2
		fi
		seen_cursors="${seen_cursors}${next_cursor}"$'\n'
		cursor="$next_cursor"
	done
	return 0
}

#######################################
# Aggregate collected pages, emit JSON, and map check buckets to CLI exits.
# Args: $1=required|all, $2=head ref, $3=JSON-lines page file
# Returns: 0=pass, 1=terminal failure/no checks, 8=pending, 2=parse failure
#######################################
_gh_pr_checks_exact_emit_result() {
	local mode="$1"
	local head_ref="$2"
	local pages_file="$3"
	local checks_json="" check_count="" result_flags="" has_failure="" has_pending=""
	local required_mode='required'
	local fail_bucket='fail'
	local pending_bucket='pending'
	local true_text='true'
	local false_text='false'

	checks_json=$(_gh_pr_checks_exact_aggregate "$mode" "$pages_file") || checks_json=""
	if [[ -z "$checks_json" ]]; then
		_gh_pr_checks_exact_error "status-rollup aggregation failed"
		return 2
	fi
	check_count=$(printf '%s' "$checks_json" | jq -r 'length' 2>/dev/null) || check_count=""
	if [[ ! "$check_count" =~ ^[0-9]+$ ]]; then
		_gh_pr_checks_exact_error "status-rollup aggregate was malformed"
		return 2
	fi
	if [[ "$check_count" -eq 0 ]]; then
		if [[ "$mode" == "$required_mode" ]]; then
			printf "no required checks reported on the '%s' branch\n" "$head_ref" >&2
		else
			printf "no checks reported on the '%s' branch\n" "$head_ref" >&2
		fi
		return 1
	fi

	result_flags=$(printf '%s' "$checks_json" | jq -r --arg fail_bucket "$fail_bucket" \
		--arg pending_bucket "$pending_bucket" \
		'[any(.[]; .bucket == $fail_bucket), any(.[]; .bucket == $pending_bucket)] | @tsv' 2>/dev/null) || result_flags=""
	IFS=$'\t' read -r has_failure has_pending <<<"$result_flags"
	if [[ "$has_failure" != "$true_text" && "$has_failure" != "$false_text" ]] || \
		[[ "$has_pending" != "$true_text" && "$has_pending" != "$false_text" ]]; then
		_gh_pr_checks_exact_error "status-rollup outcome was malformed"
		return 2
	fi
	printf '%s\n' "$checks_json"
	if [[ "$has_failure" == "$true_text" ]]; then
		return 1
	fi
	if [[ "$has_pending" == "$true_text" ]]; then
		return 8
	fi
	return 0
}

#######################################
# Read one PR's checks through a bounded status-rollup GraphQL query whose every
# page carries its own rateLimit.cost. This intentionally covers only the JSON
# surface used by framework internals; it is not a replacement for interactive
# `gh pr checks` modes such as --watch, --web, or templates.
#
# Args: $1=repo slug, $2=numeric PR, $3=required|all,
#       $4=optional expected full head SHA
# Stdout: JSON array with name/state/bucket/link/workflow plus CLI-compatible
#         event, description, startedAt, and completedAt fields
# Returns: 0=no failing or pending checks, 1=terminal failure/no matching checks,
#          8=pending checks, 2=API/parse/partial-page failure
#######################################
gh_pr_checks_exact_json() {
	local slug="$1"
	local pr_number="$2"
	local mode="$3"
	local expected_head_sha="${4:-}"
	local max_pages="${AIDEVOPS_GH_PR_CHECKS_MAX_PAGES:-20}"
	local identity="" identity_exit=0 node_id="" head_ref="" head_sha=""
	local pages_file="" temp_root="${AIDEVOPS_TEMP_DIR:-${TMPDIR:-/tmp}}"
	local query="" collect_exit=0 result_exit=0
	local required_mode='required'
	local all_mode='all'

	if [[ ! "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ || ! "$pr_number" =~ ^[1-9][0-9]*$ ]]; then
		_gh_pr_checks_exact_error "repository and numeric PR are required"
		return 2
	fi
	if [[ "$mode" != "$required_mode" && "$mode" != "$all_mode" ]]; then
		_gh_pr_checks_exact_error "mode must be required or all"
		return 2
	fi
	if [[ ! "$max_pages" =~ ^[1-9][0-9]*$ || "$max_pages" -gt 100 ]]; then
		max_pages=20
	fi

	identity=$(_gh_pr_checks_exact_identity "$slug" "$pr_number") || identity_exit=$?
	[[ "$identity_exit" -eq 0 ]] || return "$identity_exit"
	IFS=$'\t' read -r node_id head_ref head_sha <<<"$identity"
	if [[ -z "$node_id" || -z "$head_ref" || -z "$head_sha" ]]; then
		_gh_pr_checks_exact_error "pull-request identity response was incomplete"
		return 2
	fi
	if [[ -n "$expected_head_sha" && "$head_sha" != "$expected_head_sha" ]]; then
		_gh_pr_checks_exact_error "error_kind=github-api-malformed attempted=true operation=pull-request-head-changed"
		return 2
	fi

	pages_file=$(mktemp "${temp_root}/aidevops-gh-pr-checks.XXXXXX" 2>/dev/null) || {
		_gh_pr_checks_exact_error "temporary page collection unavailable"
		return 2
	}
	query=$(_gh_pr_checks_exact_query)
	_gh_pr_checks_exact_collect_pages "$node_id" "$query" "$pages_file" "$max_pages" || collect_exit=$?
	if [[ "$collect_exit" -ne 0 ]]; then
		rm -f "$pages_file"
		return "$collect_exit"
	fi

	_gh_pr_checks_exact_emit_result "$mode" "$head_ref" "$pages_file" || result_exit=$?
	rm -f "$pages_file"
	return "$result_exit"
}

_gh_pr_checks_observation_identity_valid() {
	local slug="$1" pr_number="$2" mode="$3" head_sha="$4"
	_gh_pr_check_status_cache_identity_valid "$slug" "$head_sha" || return 1
	[[ "$pr_number" =~ ^[1-9][0-9]*$ ]] || return 1
	[[ "$mode" == "required" || "$mode" == "all" ]] || return 1
	return 0
}

_gh_pr_checks_observation_identity() {
	local pr_number="$1" mode="$2" head_sha="$3"
	local normalized_sha=""
	normalized_sha=$(printf '%s' "$head_sha" | tr '[:upper:]' '[:lower:]')
	printf '%s\034%s\034%s\n' "$pr_number" "$mode" "$normalized_sha"
	return 0
}

_gh_pr_checks_observation_request_key() {
	local slug="$1" pr_number="$2" mode="$3" head_sha="$4" identity=""
	_gh_pr_checks_observation_identity_valid "$slug" "$pr_number" "$mode" "$head_sha" || return 1
	declare -F gh_request_state_request_key >/dev/null 2>&1 || return 1
	identity="$(_gh_pr_checks_observation_identity "$pr_number" "$mode" "$head_sha")" || return 1
	gh_request_state_request_key "$slug" status-rollup-exact \
		"$_GH_PR_CHECKS_OBSERVATION_PROJECTION" "$identity" graphql
	return $?
}

_gh_pr_checks_observation_invalidation_key() {
	local slug="$1" pr_number="$2" mode="$3" head_sha="$4" identity=""
	_gh_pr_checks_observation_identity_valid "$slug" "$pr_number" "$mode" "$head_sha" || return 1
	declare -F gh_request_state_invalidation_key >/dev/null 2>&1 || return 1
	identity="$(_gh_pr_checks_observation_identity "$pr_number" "$mode" "$head_sha")" || return 1
	gh_request_state_invalidation_key "$slug" status-rollup-exact \
		"$_GH_PR_CHECKS_OBSERVATION_PROJECTION" "$identity"
	return $?
}

_gh_pr_checks_observation_invalidation_generation() {
	local invalidation_key=""
	invalidation_key="$(_gh_pr_checks_observation_invalidation_key "$@")" || return 1
	gh_request_state_invalidation_generation_get "$invalidation_key"
	return $?
}

_gh_pr_checks_observation_invalidation_is_current() {
	local slug="$1" pr_number="$2" mode="$3" head_sha="$4" generation="$5"
	local invalidation_key=""
	invalidation_key="$(_gh_pr_checks_observation_invalidation_key "$slug" "$pr_number" "$mode" "$head_sha")" || return 1
	gh_request_state_invalidation_generation_is_current "$invalidation_key" "$generation"
	return $?
}

_gh_pr_checks_observation_cache_path() {
	local request_key="$1"
	local work_dir="${AIDEVOPS_WORK_DIR:-${HOME:+${HOME}/.aidevops/.agent-workspace/work}}"
	local cache_dir="${AIDEVOPS_GH_CHECKS_OBSERVATION_CACHE_DIR:-${work_dir:+${work_dir}/gh-pr-checks-observations}}"
	[[ "$request_key" =~ ^[A-Fa-f0-9]{64}$ && -n "$cache_dir" ]] || return 1
	(umask 077 && mkdir -p "$cache_dir") 2>/dev/null || return 1
	chmod 700 "$cache_dir" 2>/dev/null || return 1
	printf '%s/entry-%s.json\n' "$cache_dir" "$request_key"
	return 0
}

_gh_pr_checks_observation_ttl() {
	local ttl="${AIDEVOPS_GH_CHECKS_OBSERVATION_TTL_SECONDS:-5}"
	[[ "$ttl" =~ ^[1-9][0-9]*$ && "$ttl" -le 30 ]] || ttl=5
	printf '%s\n' "$ttl"
	return 0
}

_gh_pr_checks_observation_emit() {
	local result_code="$1" checks="$2" diagnostic="$3"
	[[ -z "$diagnostic" ]] || printf '%s\n' "$diagnostic" >&2
	if [[ ! ("$result_code" -eq 1 && "$checks" == '[]' && "$diagnostic" =~ ^no\ (required\ )?checks\ reported) ]]; then
		[[ -z "$checks" ]] || printf '%s\n' "$checks"
	fi
	return "$result_code"
}

_gh_pr_checks_observation_cache_get() {
	local slug="$1" pr_number="$2" mode="$3" head_sha="$4"
	local request_key=""
	local path=""
	local invalidation_generation=""
	local entry=""
	local now=""
	local ttl=""
	local result_code=""
	local checks=""
	local diagnostic=""
	local fetched_at=""
	local normalized_sha=""
	local file_perms=""
	_GH_PR_CHECKS_OBSERVATION_CACHE_HIT=0
	normalized_sha=$(printf '%s' "$head_sha" | tr '[:upper:]' '[:lower:]')
	request_key="$(_gh_pr_checks_observation_request_key "$slug" "$pr_number" "$mode" "$head_sha")" || return 1
	path="$(_gh_pr_checks_observation_cache_path "$request_key")" || return 1
	[[ -s "$path" && -f "$path" && ! -L "$path" ]] || return 1
	declare -F _file_perms >/dev/null 2>&1 || return 1
	file_perms="$(_file_perms "$path")" || return 1
	[[ "$file_perms" == 600 ]] || return 1
	invalidation_generation="$(_gh_pr_checks_observation_invalidation_generation "$slug" "$pr_number" "$mode" "$head_sha")" || return 1
	entry=$(jq -cer --arg schema "$_GH_PR_CHECKS_OBSERVATION_SCHEMA" \
		--arg repository "$slug" --argjson pr_number "$pr_number" --arg mode "$mode" \
		--arg head_sha "$normalized_sha" --arg projection "$_GH_PR_CHECKS_OBSERVATION_PROJECTION" \
		--arg source "$_GH_PR_CHECKS_OBSERVATION_SOURCE" --arg generation "$invalidation_generation" \
		--arg array_type "$_GH_PR_CHECKS_JSON_ARRAY_TYPE" --arg number_type "$_GH_PR_CHECKS_JSON_NUMBER_TYPE" \
		--arg validation_status "$_GH_PR_CHECKS_VALIDATION_STATUS" '
		select(.schema == $schema and .repository == $repository and .pr_number == $pr_number and
			.mode == $mode and .head_sha == $head_sha and .projection == $projection and
			.source == $source and .validation == $validation_status and
			.invalidation_generation == $generation and
			(.result_code == 0 or .result_code == 1 or .result_code == 8) and
			(.checks | type) == $array_type and (.diagnostic | type) == "string" and
			(.fetched_at | type) == $number_type and (.fetched_at | floor) == .fetched_at)
		| [.result_code, .checks, .diagnostic, .fetched_at]' "$path" 2>/dev/null) || entry=""
	[[ -n "$entry" ]] || return 1
	result_code=$(printf '%s' "$entry" | jq -r '.[0]')
	checks=$(printf '%s' "$entry" | jq -c '.[1]')
	diagnostic=$(printf '%s' "$entry" | jq -r '.[2]')
	fetched_at=$(printf '%s' "$entry" | jq -r '.[3]')
	now=$(date +%s 2>/dev/null || printf '0')
	ttl="$(_gh_pr_checks_observation_ttl)"
	[[ "$now" =~ ^[0-9]+$ && "$fetched_at" =~ ^[0-9]+$ && "$now" -ge "$fetched_at" && $((now - fetched_at)) -le "$ttl" ]] || return 1
	_GH_PR_CHECKS_OBSERVATION_CACHE_HIT=1
	_gh_pr_checks_observation_emit "$result_code" "$checks" "$diagnostic"
	return $?
}

_gh_pr_checks_observation_cache_put() {
	local slug="$1" pr_number="$2" mode="$3" head_sha="$4" result_code="$5"
	local checks="$6" diagnostic="$7" invalidation_generation="$8" request_key="$9"
	local lease_generation="${10}"
	local path=""
	local dir=""
	local tmp=""
	local now=""
	local normalized_sha=""
	_GH_PR_CHECKS_OBSERVATION_PUT_OK=0
	[[ "$result_code" == 0 || "$result_code" == 1 || "$result_code" == 8 ]] || return 1
	printf '%s' "$checks" | jq -e 'type == "array"' >/dev/null 2>&1 || return 1
	normalized_sha=$(printf '%s' "$head_sha" | tr '[:upper:]' '[:lower:]')
	path="$(_gh_pr_checks_observation_cache_path "$request_key")" || return 1
	dir="${path%/*}"
	now=$(date +%s 2>/dev/null || printf '0')
	[[ "$now" =~ ^[0-9]+$ && "$now" -gt 0 ]] || return 1
	tmp=$(mktemp "${dir}/.exact-observation.XXXXXX" 2>/dev/null) || return 1
	chmod 600 "$tmp" 2>/dev/null || {
		rm -f "$tmp"
		return 1
	}
	if ! jq -n --arg schema "$_GH_PR_CHECKS_OBSERVATION_SCHEMA" \
		--arg repository "$slug" --argjson pr_number "$pr_number" --arg mode "$mode" \
		--arg head_sha "$normalized_sha" --arg projection "$_GH_PR_CHECKS_OBSERVATION_PROJECTION" \
		--arg source "$_GH_PR_CHECKS_OBSERVATION_SOURCE" --arg diagnostic "$diagnostic" \
		--arg generation "$invalidation_generation" --argjson result_code "$result_code" \
		--argjson checks "$checks" --argjson fetched_at "$now" \
		--arg validation_status "$_GH_PR_CHECKS_VALIDATION_STATUS" \
		'{schema:$schema,repository:$repository,pr_number:$pr_number,mode:$mode,
		head_sha:$head_sha,projection:$projection,source:$source,validation:$validation_status,
		result_code:$result_code,checks:$checks,diagnostic:$diagnostic,
		fetched_at:$fetched_at,invalidation_generation:$generation}' >"$tmp"; then
		rm -f "$tmp"
		return 1
	fi
	if ! gh_request_state_singleflight_is_owner "$request_key" "$lease_generation" ||
		! _gh_pr_checks_observation_invalidation_is_current "$slug" "$pr_number" "$mode" "$head_sha" "$invalidation_generation"; then
		rm -f "$tmp"
		return 1
	fi
	if mv "$tmp" "$path" 2>/dev/null; then
		_GH_PR_CHECKS_OBSERVATION_PUT_OK=1
		return 0
	fi
	rm -f "$tmp"
	return 1
}

_gh_pr_checks_observation_fetch_and_cache() {
	local slug="$1" pr_number="$2" mode="$3" head_sha="$4" request_key="$5" generation="$6"
	local invalidation_generation="$7"
	local checks=""
	local diagnostic=""
	local result_code=0
	local diagnostic_file=""
	diagnostic_file=$(mktemp "${AIDEVOPS_TEMP_DIR:-${TMPDIR:-/tmp}}/aidevops-gh-pr-observation.XXXXXX" 2>/dev/null) || return 2
	checks=$(gh_pr_checks_exact_json "$slug" "$pr_number" "$mode" "$head_sha" 2>"$diagnostic_file") || result_code=$?
	diagnostic=$(<"$diagnostic_file")
	rm -f "$diagnostic_file"
	[[ "$result_code" == 0 || "$result_code" == 1 || "$result_code" == 8 ]] || {
		_gh_pr_checks_observation_emit "$result_code" "$checks" "$diagnostic"
		return $?
	}
	if [[ -z "$checks" ]]; then
		if [[ "$result_code" -eq 1 && "$diagnostic" =~ ^no\ (required\ )?checks\ reported\ on\ the\ \'[^\']+\'\ branch$ ]]; then
			checks='[]'
		else
			_gh_pr_checks_exact_error "error_kind=github-api-malformed attempted=true operation=exact-observation-empty-result"
			return 2
		fi
	fi
	printf '%s' "$checks" | jq -e --arg array_type "$_GH_PR_CHECKS_JSON_ARRAY_TYPE" 'type == $array_type' >/dev/null 2>&1 || {
		_gh_pr_checks_exact_error "error_kind=github-api-malformed attempted=true operation=exact-observation-result"
		return 2
	}
	gh_request_state_singleflight_is_owner "$request_key" "$generation" || return "$_GH_PR_CHECKS_OBSERVATION_COORDINATION_EXIT"
	_gh_pr_checks_observation_invalidation_is_current "$slug" "$pr_number" "$mode" "$head_sha" "$invalidation_generation" || return "$_GH_PR_CHECKS_OBSERVATION_COORDINATION_EXIT"
	_gh_pr_checks_observation_cache_put "$slug" "$pr_number" "$mode" "$head_sha" "$result_code" \
		"$checks" "$diagnostic" "$invalidation_generation" "$request_key" "$generation" || return "$_GH_PR_CHECKS_OBSERVATION_COORDINATION_EXIT"
	[[ "$_GH_PR_CHECKS_OBSERVATION_PUT_OK" == 1 ]] || return "$_GH_PR_CHECKS_OBSERVATION_COORDINATION_EXIT"
	_gh_pr_checks_observation_invalidation_is_current "$slug" "$pr_number" "$mode" "$head_sha" "$invalidation_generation" || return "$_GH_PR_CHECKS_OBSERVATION_COORDINATION_EXIT"
	_gh_pr_checks_observation_emit "$result_code" "$checks" "$diagnostic"
	return $?
}

gh_pr_checks_observed_json() {
	local slug="$1" pr_number="$2" mode="$3" head_sha="$4"
	local request_key=""
	local generation=""
	local invalidation_generation=""
	local attempts=0
	local result_code=0
	_gh_pr_checks_observation_identity_valid "$slug" "$pr_number" "$mode" "$head_sha" || {
		_gh_pr_checks_exact_error "error_kind=github-api-malformed attempted=false operation=exact-observation-identity"
		return 2
	}
	request_key="$(_gh_pr_checks_observation_request_key "$slug" "$pr_number" "$mode" "$head_sha")" || {
		gh_pr_checks_exact_json "$slug" "$pr_number" "$mode" "$head_sha"
		return $?
	}
	result_code=0
	_gh_pr_checks_observation_cache_get "$slug" "$pr_number" "$mode" "$head_sha" || result_code=$?
	[[ "$_GH_PR_CHECKS_OBSERVATION_CACHE_HIT" == 0 ]] || return "$result_code"
	while [[ "$attempts" -lt 2 ]]; do
		attempts=$((attempts + 1))
		if ! gh_request_state_singleflight_begin "$request_key"; then
			gh_pr_checks_exact_json "$slug" "$pr_number" "$mode" "$head_sha"
			return $?
		fi
		generation="$_GHRS_BEGIN_GENERATION"
		case "$_GHRS_BEGIN_ROLE" in
		leader)
			result_code=0
			_gh_pr_checks_observation_cache_get "$slug" "$pr_number" "$mode" "$head_sha" || result_code=$?
			if [[ "$_GH_PR_CHECKS_OBSERVATION_CACHE_HIT" == 1 ]]; then
				gh_request_state_singleflight_finish "$request_key" "$generation" success || true
				return "$result_code"
			fi
			invalidation_generation="$(_gh_pr_checks_observation_invalidation_generation "$slug" "$pr_number" "$mode" "$head_sha")" || invalidation_generation=""
			if [[ -z "$invalidation_generation" ]]; then
				gh_request_state_singleflight_finish "$request_key" "$generation" failure || true
				gh_pr_checks_exact_json "$slug" "$pr_number" "$mode" "$head_sha"
				return $?
			fi
			result_code=0
			_gh_pr_checks_observation_fetch_and_cache "$slug" "$pr_number" "$mode" "$head_sha" \
				"$request_key" "$generation" "$invalidation_generation" || result_code=$?
			if [[ "$result_code" -eq 0 || "$result_code" -eq 1 || "$result_code" -eq 8 ]]; then
				gh_request_state_singleflight_finish "$request_key" "$generation" success || true
				return "$result_code"
			fi
			gh_request_state_singleflight_finish "$request_key" "$generation" failure || true
			if [[ "$result_code" -eq "$_GH_PR_CHECKS_OBSERVATION_COORDINATION_EXIT" ]]; then
				gh_pr_checks_exact_json "$slug" "$pr_number" "$mode" "$head_sha"
				return $?
			fi
			return 2
			;;
		follower-success)
			result_code=0
			_gh_pr_checks_observation_cache_get "$slug" "$pr_number" "$mode" "$head_sha" || result_code=$?
			[[ "$_GH_PR_CHECKS_OBSERVATION_CACHE_HIT" == 0 ]] || return "$result_code"
			[[ "$attempts" -lt 2 ]] || return 2
			;;
		follower-failure | timeout)
			_gh_pr_checks_exact_error "error_kind=github-api-read-deferred attempted=false deferred_by=singleflight retry_at=unknown operation=exact-observation"
			return 2
			;;
		bypass)
			gh_pr_checks_exact_json "$slug" "$pr_number" "$mode" "$head_sha"
			return $?
			;;
		*)
			gh_pr_checks_exact_json "$slug" "$pr_number" "$mode" "$head_sha"
			return $?
			;;
		esac
	done
	return 2
}

gh_pr_checks_observation_invalidate() {
	local slug="$1" pr_number="$2" mode="$3" head_sha="$4"
	local invalidation_key=""
	local request_key=""
	local path=""
	invalidation_key="$(_gh_pr_checks_observation_invalidation_key "$slug" "$pr_number" "$mode" "$head_sha")" || return 1
	request_key="$(_gh_pr_checks_observation_request_key "$slug" "$pr_number" "$mode" "$head_sha")" || return 1
	gh_request_state_invalidate "$invalidation_key" || return 1
	path="$(_gh_pr_checks_observation_cache_path "$request_key")" || return 0
	rm -f "$path"
	return $?
}

#######################################
# Aggregate PR check status via REST `/commits/{sha}/check-suites`.
#
# REST check-suites is ~15x smaller than GraphQL statusCheckRollup
# (~1.3KB vs ~21KB per PR) and uses the separate REST budget pool.
#
# Args:
#   $1 - repo slug (owner/repo)
#   $2 - commit SHA (PR's headRefOid)
#
# Output (stdout): one of "PASS", "FAIL", "PENDING", "none". Valid aggregate
# observations are cached by repository/auth/full-head/projection identity.
# Returns: 0 always (returns "none" on missing args / API error — fail-open
#          since callers treat "none" as "no checks recorded yet")
#######################################
_gh_pr_check_status_rest_fetch() {
	local slug="$1"
	local sha="$2"
	# NOTE: variable is `_check_state` not `status` — zsh treats `status` as a
	# read-only special variable, which would silently fail under zsh-sourced
	# interactive use even though the script declares `#!/usr/bin/env bash`.
	local _check_state=""
	# shellcheck disable=SC2016 # jq program uses $active as a jq variable.
	if ! _check_state=$(_gh_checks_api_read "repos/${slug}/commits/${sha}/check-suites" --jq "${_GH_PR_CHECK_VERDICT_JQ}"'
		((.check_suites // []) | map(select(.conclusion != null or .status != "queued"))) as $active |
		if ($active | length) == 0 then "none"
		else ($active | check_verdict("CANCELLED"))
		end' 2>/dev/null); then
		return 1
	fi
	# GH#40660: cancelled suites (and no real failure) need named check runs.
	if [[ "$_check_state" == CANCELLED ]]; then
		_check_state="$(_gh_pr_check_status_resolve_cancelled "$slug" "$sha")"
	fi
	_gh_pr_check_status_cache_class "$_check_state" >/dev/null || return 1
	printf '%s\n' "$_check_state"
	return 0
}

#######################################
# GH#40660: decide whether cancelled check suites were superseded.
#
# A check-suite payload carries no workflow or check name, and every GitHub
# Actions workflow shares one app, so suites alone cannot tell a
# concurrency-cancelled run with a later same-check success from a real
# cancellation. Only for that ambiguous case, read the named check runs, keep
# the newest run per check name, and classify those.
#
# Args: $1=repo slug, $2=commit SHA
# Output (stdout): PASS | PENDING | FAIL. Any read or parse failure, or no
#   named runs, keeps FAIL so this path can never be less safe than before.
# Returns: 0 always
#######################################
_gh_pr_check_status_resolve_cancelled() {
	local slug="$1"
	local sha="$2"
	local pages="" resolved=""
	if ! pages=$(_gh_checks_api_read "repos/${slug}/commits/${sha}/check-runs?per_page=100" --paginate \
		--jq '[.check_runs[]? | {id, app: (.app.id // ""), name, conclusion, started_at, completed_at}]' 2>/dev/null) || [[ -z "$pages" ]]; then
		printf 'FAIL\n'
		return 0
	fi
	# --paginate applies --jq per page; merge the page arrays before grouping.
	# A newest run that is still cancelled is a real cancellation: FAIL.
	# Group by app and name so another app's same-name run cannot hide it.
	# GH#41669: newest means highest creation id. A superseded run that
	# completes after its rerun must not win; timestamps only break id ties.
	# shellcheck disable=SC2016 # jq program uses $fail as a jq variable.
	if ! resolved=$(printf '%s\n' "$pages" | jq -rs --arg fail FAIL "${_GH_PR_CHECK_VERDICT_JQ}"'
		(add // []) | group_by([(.app | tostring), (.name // "")]) |
		map(max_by([(.id // 0), (if .conclusion == null then "9999-12-31T23:59:59Z"
			else (.completed_at // .started_at // "") end)])) |
		if length == 0 then $fail else check_verdict($fail) end' 2>/dev/null) || [[ -z "$resolved" ]]; then
		printf 'FAIL\n'
		return 0
	fi
	printf '%s\n' "$resolved"
	return 0
}

#######################################
# Fetch and publish one aggregate observation. A coordinated leader must still
# own its generation immediately before the cache write.
# Args: $1=repo slug, $2=full head SHA, $3=request key (optional),
#       $4=lease generation (optional), $5=invalidation generation (optional)
#######################################
_gh_pr_check_status_fetch_and_cache() {
	local slug="$1"
	local sha="$2"
	local request_key="${3:-}"
	local generation="${4:-}"
	local invalidation_generation="${5:-}"
	local check_state=""
	_GH_PR_CHECK_STATUS_FETCH_INVALIDATED=0
	if [[ -z "$request_key" ]]; then
		request_key="$(_gh_pr_check_status_request_key "$slug" "$sha")" || return 1
	fi
	if [[ -z "$invalidation_generation" ]]; then
		invalidation_generation=$(_gh_pr_check_status_invalidation_generation "$slug" "$sha") || return 1
	fi
	_gh_pr_check_status_cache_record fetch
	if ! check_state="$(_gh_pr_check_status_rest_fetch "$slug" "$sha")"; then
		_gh_pr_check_status_cache_record fetch-failed
		return 1
	fi
	if [[ -n "$request_key" && -n "$generation" ]] && ! gh_request_state_singleflight_is_owner "$request_key" "$generation"; then
		_gh_pr_check_status_cache_record publish-fenced
		return 1
	fi
	if ! _gh_pr_check_status_invalidation_generation_is_current "$slug" "$sha" "$invalidation_generation"; then
		_GH_PR_CHECK_STATUS_FETCH_INVALIDATED=1
		_gh_pr_check_status_cache_record publish-invalidated
		return 1
	fi
	if [[ "${AIDEVOPS_GH_CHECK_STATUS_CACHE_DISABLE:-0}" == "1" ]]; then
		printf '%s\n' "$check_state"
		return 0
	fi
	_gh_pr_check_status_cache_put "$slug" "$sha" "$check_state" "$invalidation_generation"
	if [[ -n "$request_key" && "$_GH_PR_CHECK_STATUS_CACHE_PUT_OK" != "1" ]]; then
		_gh_pr_check_status_cache_record publish-failed
		return 1
	fi
	if ! _gh_pr_check_status_invalidation_generation_is_current "$slug" "$sha" "$invalidation_generation"; then
		_GH_PR_CHECK_STATUS_FETCH_INVALIDATED=1
		_gh_pr_check_status_cache_record publish-invalidated
		return 1
	fi
	printf '%s\n' "$check_state"
	return 0
}

#######################################
# Coordinate only the exact-SHA aggregate check-suites cache miss. Named check
# runs remain deliberately outside this path because they have different output
# and freshness semantics.
# Args: $1=repo slug, $2=full head SHA
#######################################
_gh_pr_check_status_singleflight() {
	local slug="$1"
	local sha="$2"
	local request_key=""
	local generation=""
	local invalidation_generation=""
	local check_state=""
	local attempts=0
	if [[ "${AIDEVOPS_GH_CHECK_STATUS_CACHE_DISABLE:-0}" == "1" ]] || ! declare -F gh_request_state_singleflight_begin >/dev/null 2>&1; then
		_gh_pr_check_status_fetch_and_cache "$slug" "$sha" || printf 'none\n'
		return 0
	fi
	request_key="$(_gh_pr_check_status_request_key "$slug" "$sha")" || {
		_gh_pr_check_status_fetch_and_cache "$slug" "$sha" || printf 'none\n'
		return 0
	}
	while [[ "$attempts" -lt 2 ]]; do
		attempts=$((attempts + 1))
		gh_request_state_singleflight_begin "$request_key"
		generation="$_GHRS_BEGIN_GENERATION"
		case "$_GHRS_BEGIN_ROLE" in
	leader)
		if check_state="$(_gh_pr_check_status_cache_get "$slug" "$sha")"; then
			gh_request_state_singleflight_finish "$request_key" "$generation" success || true
			printf '%s\n' "$check_state"
			return 0
		fi
		invalidation_generation=$(_gh_pr_check_status_invalidation_generation "$slug" "$sha") || invalidation_generation=""
		if [[ -n "$invalidation_generation" ]] && \
			_gh_pr_check_status_fetch_and_cache "$slug" "$sha" "$request_key" "$generation" "$invalidation_generation"; then
			gh_request_state_singleflight_finish "$request_key" "$generation" success || true
			return 0
		fi
		gh_request_state_singleflight_finish "$request_key" "$generation" failure || true
		if [[ "$_GH_PR_CHECK_STATUS_FETCH_INVALIDATED" == "1" && "$attempts" -lt 2 ]]; then
			continue
		fi
		printf 'none\n'
		return 0
		;;
	follower-success)
		_gh_pr_check_status_cache_record coalesced
		if _gh_pr_check_status_cache_get "$slug" "$sha"; then
			return 0
		fi
		[[ "$attempts" -lt 2 ]] && continue
		printf 'none\n'
		return 0
		;;
	follower-failure | timeout)
		_gh_pr_check_status_cache_record "coalesced-${_GHRS_BEGIN_ROLE}"
		printf 'none\n'
		return 0
		;;
	bypass)
		_gh_pr_check_status_fetch_and_cache "$slug" "$sha" || printf 'none\n'
		return 0
		;;
		esac
	done
	printf 'none\n'
	return 0
}

gh_pr_check_status_rest() {
	local slug="$1"
	local sha="$2"

	if [[ -z "$slug" || -z "$sha" ]]; then
		printf 'none\n'
		return 0
	fi

	local _check_state=""
	if _check_state="$(_gh_pr_check_status_cache_get "$slug" "$sha")"; then
		printf '%s\n' "$_check_state"
		return 0
	fi

	_gh_pr_check_status_singleflight "$slug" "$sha"
	return $?
}

#######################################
# Fetch all PR check states (check-runs + legacy status contexts) for a PR
# via REST `/commits/{sha}/check-runs` and `/commits/{sha}/status`.
#
# Heavier than check-suites (~111KB/PR) but returns per-context .name and
# .conclusion fields needed for name-based matching. Use ONLY in single-PR
# paths that need name-based filtering (required-status-check matching,
# named-check exclusions).
#
# Combines two endpoints because GitHub branch-protection required_status_checks
# can list either type:
#   - check-runs (GitHub Actions, Apps): `.name`, `.conclusion`, `.status`
#   - status contexts (legacy CI, repo statuses): `.context`, `.state`
# Status contexts are normalised to look like check-runs so consumers can
# match uniformly on `.name` and `.conclusion`.
#
# Args:
#   $1 - repo slug (owner/repo)
#   $2 - commit SHA
#
# Output (stdout): JSON array of normalised check entries:
#   [{"id":N,"name":"...","conclusion":"success|failure|null","status":"..."}, ...]
#   Check runs come first in creation (id) order, so the newest run per name
#   is the last match (GH#41669); legacy status contexts follow, one per
#   context, without an id.
#   Empty array "[]" on missing args or when no checks are recorded.
# Returns: 0=usable JSON, 75=read deferred, 124=read timed out,
#          other non-zero=API/parse failure
#######################################
gh_pr_check_runs_rest() {
	local slug="$1"
	local sha="$2"

	if [[ -z "$slug" || -z "$sha" ]]; then
		echo "[]"
		return 0
	fi

	# 1. Modern check-runs (GitHub Actions / GitHub Apps) — AUTHORITATIVE.
	# Almost all check signal in modern repos lives here. If this endpoint
	# fails, preserve the typed failure so callers can fail closed while
	# distinguishing retryable admission deferrals/timeouts; /status alone is
	# insufficient signal for branch-protection gating.
	local runs="" runs_rc=0
	# GH#38234: a conclusion with completed_at is terminal even when GitHub
	# still reports a stale status=in_progress after an Actions incident.
	runs=$(_gh_checks_api_read "repos/${slug}/commits/${sha}/check-runs?per_page=100" --paginate \
		--jq '[.check_runs[]? | {id, name, conclusion,
			status: (if .conclusion != null and .completed_at != null then "completed" else .status end)}]' 2>/dev/null) || runs_rc=$?
	[[ "$runs_rc" -eq 0 ]] || return "$runs_rc"

	if [[ -z "$runs" ]]; then
		# A successful API read must emit JSON. Empty stdout is indeterminate,
		# never equivalent to the valid no-checks payload `[]`.
		return 1
	fi

	# GH#41669: the REST API lists newest runs first, while every consumer
	# takes `map(select(.name == $ctx)) | last`. Merge the pages and sort by
	# creation id so the newest run per name is last (stable for missing ids).
	local sorted_runs="" sort_rc=0
	sorted_runs=$(printf '%s\n' "$runs" | jq -cs '(add // []) | sort_by(.id // 0)' 2>/dev/null) || sort_rc=$?
	[[ "$sort_rc" -eq 0 && -n "$sorted_runs" ]] || return 1
	runs="$sorted_runs"

	# 2. Legacy combined status (third-party CI services, repo statuses) —
	# SUPPLEMENT only. Normalise each entry to the check-run shape so
	# consumers see a uniform `.name`/`.conclusion`/`.status` triple
	# regardless of source. state mapping: success→success,
	# failure/error→failure, pending→null + status="in_progress".
	local statuses=""
	# Normalise each status entry to the check-run shape.  jq variables
	# ($ok/$fail) avoid repeating "success"/"failure" literals three times
	# each across the file (string-literal ratchet gate).
	# shellcheck disable=SC2016  # $ok/$fail are jq variables, not bash expansions
	statuses=$(_gh_checks_api_read "repos/${slug}/commits/${sha}/status?per_page=100" --paginate \
		--jq '[.statuses[]? |
			"success" as $ok | "failure" as $fail |
			{
				name: .context,
				conclusion: (
					if .state == $ok
					then $ok
					elif .state == $fail or .state == "error"
					then $fail
					else null
					end
				),
				status: (
					if .state == "pending"
					then "in_progress"
					else "completed"
					end
				)
			}
		]' 2>/dev/null) || statuses=""

	# Concatenate possibly-multi-page check-runs and status output, then merge the
	# normalised statuses. `jq -s 'add'` flattens into a single array.
	# /status failure here is non-fatal: /check-runs already succeeded.
	local merged="" merge_rc=0
	if [[ -n "$statuses" ]]; then
		merged=$(printf '%s\n%s' "$runs" "$statuses" | jq -s 'add // []' 2>/dev/null) || merge_rc=$?
	else
		merged=$(printf '%s' "$runs" | jq -s 'add // []' 2>/dev/null) || merge_rc=$?
	fi
	[[ "$merge_rc" -eq 0 && -n "$merged" ]] || return 1

	printf '%s\n' "$merged"
	return 0
}

#######################################
# Batch-enrich a PR list with aggregated REST check status.
#
# Resolves each unique full head SHA once, reusing fresh aggregate cache entries
# and fetching only missing/expired/actionable identities. It then fans the
# state back out to every input PR in original order.
#
# Args:
#   $1 - repo slug (owner/repo)
#   $2 - JSON array of PR objects with at least .number and .headRefOid
#
# Output (stdout): JSON array `[{"number":N,"status":"PASS|FAIL|PENDING|none"}, ...]`
#   Empty array "[]" on missing args / empty input / parse error.
# Returns: 0 always
#######################################
gh_pr_check_status_rest_batch() {
	local slug="$1"
	local pr_json="$2"

	if [[ -z "$slug" || -z "$pr_json" || "$pr_json" == "null" || "$pr_json" == "[]" ]]; then
		echo "[]"
		return 0
	fi

	# Extract (number, sha) pairs as TSV; one PR per line.
	local pairs=""
	pairs=$(printf '%s' "$pr_json" | jq -r '.[] | select(.number and .headRefOid) | [.number, .headRefOid] | @tsv' 2>/dev/null) || pairs=""

	if [[ -z "$pairs" ]]; then
		echo "[]"
		return 0
	fi

	local unique_shas=""
	unique_shas=$(printf '%s\n' "$pairs" | awk -F '\t' 'NF >= 2 && !seen[$2]++ {print $2}')
	[[ -n "$unique_shas" ]] || {
		printf '[]\n'
		return 0
	}

	# Build one SHA→state map. A tmpfile avoids bash 3.2 pipeline-subshell
	# variable loss while keeping duplicate identities transport-free.
	local tmp=""
	tmp=$(mktemp 2>/dev/null) || {
		printf '[]\n'
		return 0
	}
	# NOTE: see gh_pr_check_status_rest above — `status` is read-only in zsh.
	local pr_sha="" _check_state=""
	while IFS= read -r pr_sha; do
		[[ -n "$pr_sha" ]] || continue
		_gh_pr_check_status_record_actionable_head "$slug" "$pr_sha"
		_check_state=$(gh_pr_check_status_rest "$slug" "$pr_sha")
		printf '%s\t%s\n' "$pr_sha" "$_check_state" >>"$tmp"
	done <<<"$unique_shas"

	local result=""
	result=$(jq -n --argjson prs "$pr_json" --rawfile states "$tmp" \
		--arg none_state "$_GH_PR_CHECK_STATUS_NONE" '
		($states | split("\n") |
			map(select(length > 0) | split("\t") | select(length == 2) | {(.[0]): .[1]}) |
			add // {}) as $state_map |
		[$prs[] | select(.number and .headRefOid) |
			{number: .number, status: ($state_map[.headRefOid] // $none_state)}]' 2>/dev/null) || result="[]"
	rm -f "$tmp"
	[[ -n "$result" && "$result" != "null" ]] || result="[]"

	echo "$result"
	return 0
}
