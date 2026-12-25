#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# pulse-events-tickle.sh — L1 events ETag tickle layer (t2830, GH#20868)
# =============================================================================
# Provides events_tickle <owner> — a cheap conditional GET against
# /users/{owner}/events or /orgs/{owner}/events using the REST core rate-limit
# pool (5000/h, independent of GraphQL). Sends a stored ETag via
# If-None-Match; a 304 Not Modified response costs 0 rate-limit points.
#
# Position in the cache hierarchy:
#   L1: Events ETag tickle (THIS)     — 0 points on 304 (ETag match)
#   L2: State fingerprint (t2041)     — 0 API calls, local hash comparison
#   L3: Idle skip (t2098)             — 0 API calls, reads L4 cache
#   L4: Batch prefetch (GH#19963)     — 2 calls per owner via Search API
#   L5: Delta prefetch (GH#15286)     — 2 calls per repo for changes
#   L6: Per-PR enrichment             — 1 call per repo with open PRs (GraphQL)
#
# Exit codes (when sourced and called as events_tickle):
#   0 — fresh (304): ETag unchanged, batch search calls can be skipped
#   1 — stale (200): events changed, caller must run batch search calls
#   2 — unknown (error / disabled): fail-open, treat as stale
#
# Module-level counters (caller-visible globals after sourcing):
#   _PULSE_EVENTS_TICKLE_FRESH — owners skipped this cycle (304 hits)
#   _PULSE_EVENTS_TICKLE_STALE — owners with changed events this cycle
#   _PULSE_EVENTS_TICKLE_LAST_REASON — why the last call returned 0:
#     "etag" (304) or "cooldown" (rate-limit protection). Empty otherwise.
#
# Limitation (GH#33074): /orgs/{org}/events lists public events only, so a 304
# for an org with private repos does not prove its issues/PRs are unchanged.
# Callers must bound how long an "etag" skip may keep a snapshot unrefreshed.
#
# Feature flag: PULSE_EVENTS_TICKLE_ENABLED (default: 1; set in
#   .agents/configs/pulse-rate-limit.conf or as an env var override)
#
# ETag cache: ~/.aidevops/cache/pulse-events-etag/{owner}.json
#   Schema: {"etag":"…","owner_type":"users|orgs","last_check":"ISO-8601"}
#
# Standalone CLI usage (executed directly, not sourced):
#   pulse-events-tickle.sh <owner>
#   Prints "fresh", "stale", or "unknown"; exits 0/1/2 accordingly.
#   Useful for manual verification:
#     ~/.aidevops/agents/scripts/pulse-events-tickle.sh marcusquinn
#
# Part of aidevops framework: https://aidevops.sh
# =============================================================================

# Include guard — safe to source multiple times from the same process.
[[ -n "${_PULSE_EVENTS_TICKLE_LOADED:-}" ]] && return 0
_PULSE_EVENTS_TICKLE_LOADED=1

_PULSE_EVENTS_TICKLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || _PULSE_EVENTS_TICKLE_DIR=""
if [[ -n "$_PULSE_EVENTS_TICKLE_DIR" && -f "$_PULSE_EVENTS_TICKLE_DIR/shared-gh-secondary-cooldown.sh" ]]; then
	# shellcheck source=shared-gh-secondary-cooldown.sh
	source "$_PULSE_EVENTS_TICKLE_DIR/shared-gh-secondary-cooldown.sh"
fi

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
# Feature flag — overridable via env or pulse-rate-limit.conf (sourced by
# pulse-wrapper.sh before this script is sourced).
PULSE_EVENTS_TICKLE_ENABLED="${PULSE_EVENTS_TICKLE_ENABLED:-1}"

# ETag cache directory — created on first run if absent.
_EVENTS_TICKLE_CACHE_DIR="${HOME}/.aidevops/cache/pulse-events-etag"

# Module-level counters — reset to 0 on first load; pulse-batch-prefetch-helper.sh
# reads these after its per-owner loop to populate the refresh summary output.
_PULSE_EVENTS_TICKLE_FRESH="${_PULSE_EVENTS_TICKLE_FRESH:-0}"
_PULSE_EVENTS_TICKLE_STALE="${_PULSE_EVENTS_TICKLE_STALE:-0}"
_PULSE_EVENTS_TICKLE_LAST_REASON=""
_EVENTS_TICKLE_REASON_ETAG="etag"
_EVENTS_TICKLE_REASON_COOLDOWN="cooldown"

# Logfile — inherit from caller if set, otherwise default.
_EVENTS_TICKLE_LOGFILE="${LOGFILE:-${HOME}/.aidevops/logs/pulse-wrapper.log}"

# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

# _events_tickle_log <msg>
# Write a timestamped log line to the shared pulse log.
_events_tickle_log() {
	local msg="$1"
	local ts
	ts=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf 'unknown')
	printf '[%s] [pulse-events-tickle] %s\n' "$ts" "$msg" >>"$_EVENTS_TICKLE_LOGFILE" 2>/dev/null || true
	return 0
}

# _events_tickle_detect_owner_type <owner>
# Determine whether <owner> is a user or an organization via the GitHub REST
# API. Output: "users" or "orgs". Fail-open: returns "users" on any error
# so a follow-up call to /users/{owner}/events is the safe default.
# Cost: one REST call per first-time owner (result is cached in the ETag file).
_events_tickle_detect_owner_type() {
	local owner="$1"
	local api_type
	declare -F gh_record_call >/dev/null 2>&1 && gh_record_call rest events_tickle_owner_type || true
	api_type=$(gh api "/users/${owner}" --jq '.type' 2>/dev/null) || api_type=""
	if [[ "$api_type" == "Organization" ]]; then
		printf 'orgs'
	else
		printf 'users'
	fi
	return 0
}

# _events_tickle_write_cache <cache_file> <etag> <owner_type>
# Atomically write the ETag cache file.
_events_tickle_write_cache() {
	local cache_file="$1"
	local etag="$2"
	local owner_type="$3"
	local ts
	ts=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf 'unknown')
	# Use printf with %s for each substitution to avoid escaping issues with
	# special characters in ETags (e.g. W/"abc" weak ETags contain quotes).
	printf '{"etag":"%s","owner_type":"%s","last_check":"%s"}\n' \
		"$etag" "$owner_type" "$ts" >"$cache_file" 2>/dev/null || true
	return 0
}

# _events_tickle_parse_status <response_headers_and_body>
# Extract the HTTP status code from gh api -i output.
# Output: HTTP status integer string (e.g. "200", "304").
# Note: HTTP headers use CRLF line endings; tr -d '\r' strips the carriage
# return so the status code matches case branches cleanly.
_events_tickle_parse_status() {
	local raw="$1"
	# gh 2.102 reports non-2xx statuses on stderr without response headers.
	printf '%s' "$raw" | sed -E 's/^gh: HTTP ([0-9]{3})([[:space:]].*)?$/HTTP\/2 \1/' | \
		grep '^HTTP/' | sed -n '1p' | awk '{print $2}' | tr -d '\r' 2>/dev/null || printf ''
	return 0
}

# _events_tickle_parse_etag <response_headers_and_body>
# Extract the ETag header value from gh api -i output.
# Strips surrounding quotes and carriage returns (GitHub sends W/"value").
# Output: raw ETag string without quotes (empty if not found).
_events_tickle_parse_etag() {
	local raw="$1"
	printf '%s' "$raw" | grep -i "^[Ee][Tt][Aa][Gg]:" | \
		awk '{print $2}' | tr -d '\r"' | sed -n '1p' 2>/dev/null || printf ''
	return 0
}

_events_tickle_record_rate_limit_response() {
	local rc="$1"
	local response="$2"
	local endpoint="${3:-}"
	local operation="${4:-events_tickle}"
	if declare -F _gh_secondary_cooldown_record_response_if_needed >/dev/null 2>&1; then
		_gh_secondary_cooldown_record_response_if_needed "$rc" "$response" "GET" "$endpoint" "" "$operation" "pulse-events-tickle" "events-tickle"
	fi
	return 0
}

_events_tickle_rate_limited_response() {
	local response="$1"
	local http_status="$2"
	local remaining=""
	case "$http_status" in
	403|429) return 0 ;;
	esac
	if declare -F _gh_secondary_cooldown_header_value >/dev/null 2>&1; then
		remaining="$(_gh_secondary_cooldown_header_value "$response" "x-ratelimit-remaining")"
		[[ "$remaining" =~ ^[0-9]+$ && "$remaining" -eq 0 ]] && return 0
	fi
	return 1
}

_events_tickle_retry_org_endpoint() {
	local owner="$1"
	local cache_file="$2"
	local org_response=""
	local org_exit=0
	local org_status=""
	local new_etag=""

	declare -F gh_record_call >/dev/null 2>&1 && gh_record_call rest events_tickle_org_retry || true
	org_response=$(gh api -i "/orgs/${owner}/events?per_page=1" 2>&1) || org_exit=$?
	org_status=$(_events_tickle_parse_status "$org_response")
	_events_tickle_record_rate_limit_response "$org_exit" "$org_response" "/orgs/${owner}/events?per_page=1" "events_tickle_org_retry"
	if _events_tickle_rate_limited_response "$org_response" "$org_status"; then
		_events_tickle_log "cooldown recorded for owner=${owner} (org retry status=${org_status:-none} exit=${org_exit}); skipping search fanout"
		_PULSE_EVENTS_TICKLE_FRESH=$((_PULSE_EVENTS_TICKLE_FRESH + 1))
		_PULSE_EVENTS_TICKLE_LAST_REASON="$_EVENTS_TICKLE_REASON_COOLDOWN"
		return 0
	fi
	if [[ "$org_status" == "200" ]]; then
		new_etag=$(_events_tickle_parse_etag "$org_response")
		if [[ -n "$new_etag" ]]; then
			_events_tickle_write_cache "$cache_file" "$new_etag" "orgs"
		fi
		_events_tickle_log "stale for owner=${owner} (org endpoint, 200 on retry)"
		_PULSE_EVENTS_TICKLE_STALE=$((_PULSE_EVENTS_TICKLE_STALE + 1))
		return 1
	fi
	_events_tickle_log "unknown for owner=${owner} (404 on both user/org endpoints)"
	_PULSE_EVENTS_TICKLE_STALE=$((_PULSE_EVENTS_TICKLE_STALE + 1))
	return 2
}

# ---------------------------------------------------------------------------
# Public function: events_tickle
# ---------------------------------------------------------------------------

# events_tickle <owner>
# Check whether the owner's GitHub events have changed since the last poll.
#
# Algorithm:
#   1. Load ETag and owner_type from cache.
#   2. Send conditional GET to /{owner_type}/{owner}/events?per_page=1
#      with If-None-Match: "<stored_etag>".
#   3. 304 → return 0 (fresh): batch search can be skipped.
#   4. 200 → update cache with new ETag, return 1 (stale): search must run.
#   5. 404 → retry with the other endpoint type (user ↔ org), update cache.
#   6. Rate-limit headers/status → record shared cooldown and skip fanout.
#   7. Other errors → return 2 (unknown): fail-open, treat as stale.
#
# Returns:
#   0 — fresh (304 Not Modified) or rate-limited cooldown skip
#   1 — stale (200 OK, events present or ETag changed)
#   2 — unknown (error, rate-limit, network failure, or feature disabled)
events_tickle() {
	local owner="$1"
	_PULSE_EVENTS_TICKLE_LAST_REASON=""

	# Feature flag gate — disabled means we cannot skip batch search.
	if [[ "${PULSE_EVENTS_TICKLE_ENABLED:-1}" != "1" ]]; then
		return 2
	fi
	if declare -F _gh_secondary_cooldown_preflight >/dev/null 2>&1; then
		if ! _gh_secondary_cooldown_preflight read >/dev/null 2>&1; then
			_events_tickle_log "cooldown active for owner=${owner}; skipping search fanout"
			_PULSE_EVENTS_TICKLE_FRESH=$((_PULSE_EVENTS_TICKLE_FRESH + 1))
			_PULSE_EVENTS_TICKLE_LAST_REASON="$_EVENTS_TICKLE_REASON_COOLDOWN"
			return 0
		fi
	fi

	# Ensure the ETag cache directory exists.
	mkdir -p "$_EVENTS_TICKLE_CACHE_DIR" 2>/dev/null || true

	local cache_file="${_EVENTS_TICKLE_CACHE_DIR}/${owner}.json"
	local stored_etag="" owner_type=""

	# Load previously cached ETag and owner type.
	if [[ -f "$cache_file" ]]; then
		stored_etag=$(jq -r '.etag // ""' "$cache_file" 2>/dev/null) || stored_etag=""
		owner_type=$(jq -r '.owner_type // ""' "$cache_file" 2>/dev/null) || owner_type=""
	fi

	# Detect owner type on first run (one extra REST call, then cached).
	if [[ -z "$owner_type" ]]; then
		owner_type=$(_events_tickle_detect_owner_type "$owner")
	fi

	local api_path="/${owner_type}/${owner}/events?per_page=1"

	# Send conditional GET. gh api -i includes response headers so we can
	# detect the 304 status code and extract the ETag from the headers.
	# gh exits non-zero for non-2xx responses including 304.
	local response="" exit_code=0
	declare -F gh_record_call >/dev/null 2>&1 && gh_record_call rest events_tickle_events || true
	if [[ -n "$stored_etag" ]]; then
		response=$(gh api -i "$api_path" -H "If-None-Match: \"${stored_etag}\"" 2>&1) || exit_code=$?
	else
		response=$(gh api -i "$api_path" 2>&1) || exit_code=$?
	fi
	_events_tickle_record_rate_limit_response "$exit_code" "$response" "$api_path" "events_tickle_events"

	local http_status
	http_status=$(_events_tickle_parse_status "$response")
	# A 304 can prove freshness only when we actually sent If-None-Match.
	[[ "$http_status" == "304" && -z "$stored_etag" ]] && http_status=""
	if _events_tickle_rate_limited_response "$response" "$http_status"; then
		_events_tickle_log "cooldown recorded for owner=${owner} (status=${http_status:-none} exit=${exit_code}); skipping search fanout"
		_PULSE_EVENTS_TICKLE_FRESH=$((_PULSE_EVENTS_TICKLE_FRESH + 1))
		_PULSE_EVENTS_TICKLE_LAST_REASON="$_EVENTS_TICKLE_REASON_COOLDOWN"
		return 0
	fi

	case "$http_status" in

	304)
		# ETag unchanged — nothing new for this owner.
		_events_tickle_log "fresh for owner=${owner} (304 ETag match)"
		_PULSE_EVENTS_TICKLE_FRESH=$((_PULSE_EVENTS_TICKLE_FRESH + 1))
		_PULSE_EVENTS_TICKLE_LAST_REASON="$_EVENTS_TICKLE_REASON_ETAG"
		return 0
		;;

	200)
		# Events changed (or first call). Extract the new ETag and cache it.
		local new_etag
		new_etag=$(_events_tickle_parse_etag "$response")
		if [[ -n "$new_etag" ]]; then
			_events_tickle_write_cache "$cache_file" "$new_etag" "$owner_type"
		fi
		_events_tickle_log "stale for owner=${owner} (200 events changed)"
		_PULSE_EVENTS_TICKLE_STALE=$((_PULSE_EVENTS_TICKLE_STALE + 1))
		return 1
		;;

	404)
		if [[ "$owner_type" == "users" ]]; then
			_events_tickle_retry_org_endpoint "$owner" "$cache_file"
			return $?
		fi
		_events_tickle_log "unknown for owner=${owner} (404 on both user/org endpoints)"
		_PULSE_EVENTS_TICKLE_STALE=$((_PULSE_EVENTS_TICKLE_STALE + 1))
		return 2
		;;

	*)
		# Rate-limit (403/429), network error, or unrecognised status.
		# Fail-open: treat as stale so batch search still runs.
		_events_tickle_log "unknown for owner=${owner} (status=${http_status:-none} exit=${exit_code})"
		_PULSE_EVENTS_TICKLE_STALE=$((_PULSE_EVENTS_TICKLE_STALE + 1))
		return 2
		;;

	esac
}

# ---------------------------------------------------------------------------
# Standalone CLI entry point
# Runs only when the script is executed directly (not sourced).
# ---------------------------------------------------------------------------
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	# Apply strict mode and re-exec under modern bash for CLI invocations.
	set -euo pipefail

	# #aidevops:trust-boundary (GH#43708): never re-exec into another user's bash.
	if [[ "${AIDEVOPS_NO_BASH_REEXEC:-0}" != "1" && "${AIDEVOPS_BASH_REEXECED:-}" != "1" && "${BASH_VERSINFO[0]:-3}" -lt 4 ]]; then
		_cli_runtime_env="${BASH_SOURCE[0]%/*}/runtime-env.sh"
		if [[ -f "$_cli_runtime_env" ]]; then
			# shellcheck source=runtime-env.sh
			AIDEVOPS_RUNTIME_ENV_LIBRARY_ONLY=1 source "$_cli_runtime_env" || true
		fi
		unset _cli_runtime_env
		if declare -F aidevops_executable_is_self_or_root_trusted >/dev/null 2>&1; then
			_cli_modern_bash=""
			for _cli_candidate in "/opt/homebrew/bin/bash" "/usr/local/bin/bash"; do
				if aidevops_executable_is_self_or_root_trusted "$_cli_candidate"; then
					_cli_modern_bash="$_cli_candidate"
					break
				fi
			done
			unset _cli_candidate
			if [[ -n "$_cli_modern_bash" ]]; then
				export AIDEVOPS_BASH_REEXECED=1
				exec "$_cli_modern_bash" "$0" "$@"
			fi
			unset _cli_modern_bash
		fi
	fi

	_cli_owner="${1:-}"
	if [[ -z "$_cli_owner" ]]; then
		printf 'Usage: pulse-events-tickle.sh <owner>\n' >&2
		printf '\nPrints "fresh", "stale", or "unknown"; exits 0/1/2.\n' >&2
		exit 1
	fi

	_cli_rc=0
	events_tickle "$_cli_owner" || _cli_rc=$?
	case "$_cli_rc" in
	0) printf 'fresh\n' ;;
	1) printf 'stale\n' ;;
	2) printf 'unknown\n' ;;
	esac
	exit "$_cli_rc"
fi
