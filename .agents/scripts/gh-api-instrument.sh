#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#41125: bash names a sourced file in BASH_SOURCE; zsh names it in $0.
_GH_API_INSTRUMENT_SELF="${BASH_SOURCE[0]:-$0}"
# shellcheck source=mkdir-exclusive.sh
source "${_GH_API_INSTRUMENT_SELF%/*}/mkdir-exclusive.sh"
unset _GH_API_INSTRUMENT_SELF

# =============================================================================
# gh-api-instrument.sh -- Lightweight gh API call instrumentation (t2902)
# =============================================================================
# Records logical routing/cache events separately from native gh transport
# attempts. Attempts include stable logical/attempt identities, retry/page
# metadata, outcome, elapsed time, and known quota cost without recording argv,
# request bodies, headers, tokens, or query values. Aggregation produces
# a JSON report at ~/.aidevops/logs/gh-api-calls-by-stage.json so heavy
# GraphQL consumers can be identified and routed through the separate REST
# core pool (t2574, t2689) or the Search API bucket where applicable.
#
# Why this exists (t2902):
#   The pulse circuit breaker fires repeatedly even though REST fallback
#   covers writes (t2574) and reads (t2689). Something is still draining
#   GraphQL between resets. Without per-call-site visibility, the heavy
#   consumer is invisible. This file is a minimum-overhead recorder; it
#   adds one bounded append to a tab-separated log per event or attempt.
#
# Usage from a sourced shell script:
#
#     source "${SCRIPT_DIR}/gh-api-instrument.sh"
#     # Before calling a GraphQL-backed gh command:
#     gh_record_call graphql
#     gh issue create ...
#     # After falling back to REST:
#     gh_record_call rest
#     gh api /repos/.../issues
#
# CLI usage:
#
#     gh-api-instrument.sh record <path> [caller] [auth] [pool] [decision] [budget]
#     gh-api-instrument.sh report [out_path]        # aggregate to JSON
#     gh-api-instrument.sh trim                     # rotate log if oversize
#     gh-api-instrument.sh clear                    # wipe log + report
#
# Path values (fixed enum):
#   graphql        — gh CLI command that internally hits the GraphQL endpoint
#   rest           — gh api or REST translator that hits the core REST pool
#   search-graphql — gh search issues/prs/code/repos (GraphQL Search API)
#   search-rest    — REST per-repo iteration replacing a search call
#   other          — anything not covered above (counted but not partitioned)
#
# Legacy log format (TSV, still readable):
#   <unix_ts>\t<caller_basename>\t<path>\t<auth_mode>\t<api_pool>\t<route_decision>\t<budget_remaining>
# Version 2 appends these privacy-safe fields after the legacy prefix:
#   v2\t<event_kind>\t<logical_id>\t<attempt_id>\t<page>\t<retry>\t<outcome>\t<http_status>\t<elapsed_ms>\t<quota_cost>[\t<auth_reason>]
# auth_reason (optional, from AIDEVOPS_GH_AUTH_REASON) is the Pulse auth route:
# app | write | local | account | unclassified | unscoped | not-configured |
# other-host | absolute-url | explicit-auth | verbose. Empty = not routed.
# Fields 19-21 are auth_consumer, auth_fingerprint (SHA-256 of host + token),
# and rate-limit reset epoch. Unknown values stay empty; old rows remain valid.
# Field 22 is the response's cumulative x-ratelimit-used counter, not call cost.
# rest_core_attribution reports independent (pool, fingerprint, reset) series.
# Residuals are upper bounds: unknown costs, other tokens sharing a user quota,
# other machines and filtered-out callers cannot be distinguished from bypasses.
# same_login_external_cost independently sums max(used_delta - local_attempt_cost,
# 0) between response-owned used samples in a credential/reset series. It never
# reduces residuals or unknown costs. Attribution is an upper bound until matching
# windows on both devices confirm it; compare digest, reset and used counters.
# other_devices stays unknown: the local dispatch ledger has device IDs but no
# credential-digest-to-login mapping; reporting must not fetch one via the API.
# Minutes own the interval-ending sample; multi-frame samples use command
# completion under the credential lock, not exact per-response wall-clock time.
#
# Override env vars:
#   AIDEVOPS_GH_API_LOG          — path to the log file (default
#                                   ~/.aidevops/logs/gh-api-calls.log)
#   AIDEVOPS_GH_API_REPORT       — path to the JSON report (default
#                                   ~/.aidevops/logs/gh-api-calls-by-stage.json)
#   AIDEVOPS_GH_API_EVIDENCE     — path to the digest-bound evidence sidecar
#                                   (default ~/.aidevops/logs/gh-api-efficiency-evidence.json)
#   AIDEVOPS_GH_API_EVIDENCE_DISABLE=1 — skip automatic sidecar generation
#   AIDEVOPS_GH_API_LOG_MAX_LINES — when set and exceeded, trim() retains
#                                   the newest bounded records (default 1000000)
#   AIDEVOPS_GH_API_LOG_MAX_BYTES — maximum retained log bytes (default 128 MiB)
#   AIDEVOPS_GH_API_RETENTION_SECONDS — maximum record age (default 172800)
#   AIDEVOPS_GH_API_EMPTY_LOCK_GRACE_TRIES — 10ms waits before reclaiming an
#                                   empty lock directory (default 100)
#   AIDEVOPS_GH_API_LEGACY_SCRATCH_MIN_AGE_SECONDS — minimum age before exact
#                                   legacy .source/.tmp/.trim files are reaped
#                                   (default 3600)
#   AIDEVOPS_GH_TEMP_SWEEP_MIN_AGE_MINUTES — age before orphaned per-invocation
#                                   shim scratch is reaped (default 1440)
#   AIDEVOPS_GH_TEMP_SWEEP_INTERVAL_SECONDS — minimum gap between sweeps run
#                                   from trim() (default 3600)
#   AIDEVOPS_GH_API_INSTRUMENT_DISABLE=1 — make all calls no-ops
#
# Part of aidevops framework: https://aidevops.sh
# =============================================================================

# Include guard — safe to source multiple times.
[[ -n "${_GH_API_INSTRUMENT_LOADED:-}" ]] && return 0
_GH_API_INSTRUMENT_LOADED=1

# Apply strict mode only when executed directly (not when sourced).
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Legacy scratch cleanup needs portable file timestamps, but this helper is
# also sourced standalone by the gh shim. Load only the focused stat library;
# sourcing shared-constants.sh here would create a circular dependency through
# shared-gh-wrappers.sh.
_GH_API_INSTRUMENT_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_GH_API_INSTRUMENT_DIR" == "${BASH_SOURCE[0]}" ]] && _GH_API_INSTRUMENT_DIR="."
if ! command -v _file_mtime_epoch >/dev/null 2>&1 &&
	[[ -f "${_GH_API_INSTRUMENT_DIR}/portable-stat.sh" ]]; then
	# shellcheck source=portable-stat.sh
	source "${_GH_API_INSTRUMENT_DIR}/portable-stat.sh"
fi

# --- Configuration --------------------------------------------------------
_GH_API_HOME="${HOME:-}"
if [[ -z "$_GH_API_HOME" ]]; then
	_GH_API_UID="${UID:-}"
	[[ -z "$_GH_API_UID" ]] && _GH_API_UID="$(id -u)"
	if command -v getent >/dev/null 2>&1; then
		_GH_API_HOME="$(getent passwd "$_GH_API_UID" | cut -d: -f6 || true)"
	fi
	_GH_API_HOME="${_GH_API_HOME:-${TMPDIR:-/tmp}/aidevops-${USER:-${_GH_API_UID:-shared}}}"
fi

# If HOME cannot be resolved and we must fall back under a shared temporary
# parent, create/lock down a user-owned root before any nested log path exists.
# Otherwise a pre-created /tmp/aidevops-* tree can contain symlinks that make the
# later append follow attacker-controlled paths.
case "$_GH_API_HOME" in
"${TMPDIR:-/tmp}"/* | /tmp/*)
	if [[ -L "$_GH_API_HOME" ]]; then
		AIDEVOPS_GH_API_INSTRUMENT_DISABLE=1
	elif [[ ! -e "$_GH_API_HOME" ]]; then
		mkdir -p "$_GH_API_HOME" 2>/dev/null || AIDEVOPS_GH_API_INSTRUMENT_DISABLE=1
	fi
	if [[ -e "$_GH_API_HOME" && "${AIDEVOPS_GH_API_INSTRUMENT_DISABLE:-0}" != "1" ]]; then
		if [[ ! -O "$_GH_API_HOME" || -L "$_GH_API_HOME" ]]; then
			AIDEVOPS_GH_API_INSTRUMENT_DISABLE=1
		else
			chmod 0700 "$_GH_API_HOME" || true
		fi
	fi
	;;
esac
GH_API_LOG="${AIDEVOPS_GH_API_LOG:-${_GH_API_HOME}/.aidevops/logs/gh-api-calls.log}"
GH_API_REPORT="${AIDEVOPS_GH_API_REPORT:-${_GH_API_HOME}/.aidevops/logs/gh-api-calls-by-stage.json}"
GH_API_EVIDENCE="${AIDEVOPS_GH_API_EVIDENCE:-${_GH_API_HOME}/.aidevops/logs/gh-api-efficiency-evidence.json}"
_GH_API_DEFAULT_LOG_MAX_LINES=1000000
_GH_API_DEFAULT_LOG_MAX_BYTES=134217728
_GH_API_DEFAULT_RETENTION_SECONDS=172800
GH_API_LOG_MAX_LINES="${AIDEVOPS_GH_API_LOG_MAX_LINES:-$_GH_API_DEFAULT_LOG_MAX_LINES}"
GH_API_LOG_MAX_BYTES="${AIDEVOPS_GH_API_LOG_MAX_BYTES:-$_GH_API_DEFAULT_LOG_MAX_BYTES}"
GH_API_RETENTION_SECONDS="${AIDEVOPS_GH_API_RETENTION_SECONDS:-$_GH_API_DEFAULT_RETENTION_SECONDS}"
GH_API_ERROR_KEY="error"
_GH_API_EMPTY_LOCK_GRACE_TRIES="${AIDEVOPS_GH_API_EMPTY_LOCK_GRACE_TRIES:-100}"
[[ "$_GH_API_EMPTY_LOCK_GRACE_TRIES" =~ ^[0-9]+$ ]] || _GH_API_EMPTY_LOCK_GRACE_TRIES=100
_GH_API_LEGACY_SCRATCH_MIN_AGE_SECONDS="${AIDEVOPS_GH_API_LEGACY_SCRATCH_MIN_AGE_SECONDS:-3600}"
[[ "$_GH_API_LEGACY_SCRATCH_MIN_AGE_SECONDS" =~ ^[0-9]+$ ]] || _GH_API_LEGACY_SCRATCH_MIN_AGE_SECONDS=3600
_GH_API_SCRATCH_DIR=""

_gh_now_seconds() {
	local now=""
	printf -v now '%(%s)T' -1 2>/dev/null || now=$(date +%s 2>/dev/null) || return 1
	printf '%s\n' "$now"
	return 0
}

# Assign epoch milliseconds to the named variable. Bash 5 EPOCHREALTIME avoids
# a perl/python exec on every timed gh request (GH#39187); its decimal mark is
# locale-dependent, so accept '.' or ',' with exactly six microsecond digits.
# Older shells keep the original perl -> python3 -> whole-second chain.
_gh_now_ms_into() {
	local _gnm_var="$1"
	local _gnm_now=""
	local _gnm_epoch="${EPOCHREALTIME:-}"
	if [[ -n "${BASH_VERSION:-}" && "$_gnm_epoch" =~ ^[1-9][0-9]*[.,][0-9]{6}$ ]]; then
		_gnm_epoch="${_gnm_epoch//[.,]/}"
		_gnm_now=$(((_gnm_epoch + 500) / 1000))
	elif command -v perl >/dev/null 2>&1; then
		_gnm_now=$(perl -MTime::HiRes=time -e 'printf "%.0f\n", time * 1000' 2>/dev/null || true)
	elif command -v python3 >/dev/null 2>&1; then
		_gnm_now=$(python3 -c 'import time; print(round(time.time() * 1000))' 2>/dev/null || true)
	fi
	if [[ ! "$_gnm_now" =~ ^[0-9]+$ ]]; then
		_gnm_now=$(_gh_now_seconds) || return 1
		_gnm_now=$((_gnm_now * 1000))
	fi
	printf -v "$_gnm_var" '%s' "$_gnm_now"
	return 0
}

_gh_now_ms() {
	local now=""
	_gh_now_ms_into now || return 1
	printf '%s\n' "$now"
	return 0
}

_gh_managed_scratch_owner_pid() {
	local basename="$1"
	if [[ "$basename" =~ ^(report|source|trim)\.([1-9][0-9]*)\.[[:alnum:]]{6}$ ]]; then
		printf '%s\n' "${BASH_REMATCH[2]}"
		return 0
	fi
	return 1
}

# Remove only framework-owned scratch files whose filename carries a dead
# creator PID. The private directory and exact basename grammar keep unrelated
# files and symlinks outside the deletion boundary.
_gh_cleanup_managed_scratch() {
	local scratch_dir="$1"
	local candidate=""
	local basename=""
	local owner_pid=""
	[[ -d "$scratch_dir" && ! -L "$scratch_dir" && -O "$scratch_dir" ]] || return 1
	for candidate in \
		"$scratch_dir"/report.*.* \
		"$scratch_dir"/source.*.* \
		"$scratch_dir"/trim.*.*; do
		[[ -f "$candidate" && ! -L "$candidate" && -O "$candidate" ]] || continue
		basename="${candidate##*/}"
		owner_pid=$(_gh_managed_scratch_owner_pid "$basename") || continue
		if ! kill -0 "$owner_pid" 2>/dev/null; then
			rm -f "$candidate" 2>/dev/null || true
		fi
	done
	return 0
}

# Scratch files that must be renamed atomically live in a private child of the
# destination directory. This preserves same-filesystem rename semantics while
# keeping transient files out of the durable log namespace.
_gh_prepare_scratch_dir() {
	local target="$1"
	local target_dir="."
	local scratch_dir=""
	[[ -n "$target" ]] || return 1
	if [[ "$target" == */* ]]; then
		target_dir="${target%/*}"
		[[ -n "$target_dir" ]] || target_dir="/"
	fi
	[[ -d "$target_dir" && ! -L "$target_dir" && -O "$target_dir" ]] || return 1
	scratch_dir="${target_dir%/}/.gh-api-instrument-scratch"
	[[ -n "$scratch_dir" ]] || return 1
	if [[ ! -e "$scratch_dir" && ! -L "$scratch_dir" ]]; then
		if ! (umask 077 && mkdir "$scratch_dir" 2>/dev/null); then
			[[ -d "$scratch_dir" && ! -L "$scratch_dir" ]] || return 1
		fi
	fi
	[[ -d "$scratch_dir" && ! -L "$scratch_dir" && -O "$scratch_dir" ]] || return 1
	chmod 0700 "$scratch_dir" 2>/dev/null || return 1
	_GH_API_SCRATCH_DIR="$scratch_dir"
	_gh_cleanup_managed_scratch "$scratch_dir" || return 1
	return 0
}

# Migrate exact pre-owner scratch names left by older releases. These files do
# not encode a PID, so deletion is restricted to regular user-owned files under
# configured output prefixes and a conservative age floor.
_gh_cleanup_legacy_scratch() {
	local candidate=""
	local candidate_dir="."
	local legacy_prefix=""
	local legacy_suffix=""
	local modified=""
	local now=""
	local age=0
	command -v _file_mtime_epoch >/dev/null 2>&1 || return 0
	now=$(_gh_now_seconds) || return 0
	for candidate in \
		"${GH_API_REPORT}.source."* \
		"${GH_API_REPORT}.tmp."* \
		"${GH_API_LOG}.trim."*; do
		[[ -f "$candidate" && ! -L "$candidate" && -O "$candidate" ]] || continue
		case "$candidate" in
		"${GH_API_REPORT}.source."*) legacy_prefix="${GH_API_REPORT}.source." ;;
		"${GH_API_REPORT}.tmp."*) legacy_prefix="${GH_API_REPORT}.tmp." ;;
		"${GH_API_LOG}.trim."*) legacy_prefix="${GH_API_LOG}.trim." ;;
		*) continue ;;
		esac
		legacy_suffix="${candidate#"$legacy_prefix"}"
		[[ "$legacy_suffix" =~ ^[[:alnum:]]{6}$ ]] || continue
		if [[ "$candidate" == */* ]]; then
			candidate_dir="${candidate%/*}"
			[[ -n "$candidate_dir" ]] || candidate_dir="/"
		else
			candidate_dir="."
		fi
		[[ -d "$candidate_dir" && ! -L "$candidate_dir" && -O "$candidate_dir" ]] || continue
		modified=$(_file_mtime_epoch "$candidate") || continue
		[[ "$now" -ge "$modified" ]] || continue
		age=$((now - modified))
		[[ "$age" -ge "$_GH_API_LEGACY_SCRATCH_MIN_AGE_SECONDS" ]] || continue
		rm -f "$candidate" 2>/dev/null || true
	done
	return 0
}

# The *_into helpers assign the named caller variable with printf -v instead of
# printing for $(...) capture: every record sanitises ~20 fields, and a
# command-substitution fork per field dominated shim cost (GH#39187). Helper
# locals carry unique prefixes so dynamic scoping never shadows the target.
_gh_safe_text_into() {
	local _gst_var="$1"
	local _gst_value="$2"
	local _gst_fallback="$3"
	_gst_value="${_gst_value##*/}"
	if [[ "$_gst_value" =~ ^[A-Za-z0-9_.:+-]+$ ]]; then
		printf -v "$_gst_var" '%s' "$_gst_value"
	else
		printf -v "$_gst_var" '%s' "$_gst_fallback"
	fi
	return 0
}

_gh_safe_text() {
	local raw="$1"
	local fallback="$2"
	local value=""
	_gh_safe_text_into value "$raw" "$fallback"
	printf '%s' "$value"
	return 0
}

_gh_safe_number_into() {
	local _gsn_var="$1"
	local _gsn_value="$2"
	[[ "$_gsn_value" =~ ^[0-9]+$ ]] || _gsn_value=""
	printf -v "$_gsn_var" '%s' "$_gsn_value"
	return 0
}

_gh_safe_number() {
	local raw="$1"
	local value=""
	_gh_safe_number_into value "$raw"
	printf '%s' "$value"
	return 0
}

_gh_default_pool_into() {
	local _gdp_var="$1"
	local _gdp_path="${2:-}"
	local _gdp_pool=""
	case "$_gdp_path" in
	graphql | search-graphql) _gdp_pool='graphql' ;;
	rest) _gdp_pool='rest-core' ;;
	search-rest) _gdp_pool='rest-search' ;;
	*) _gdp_pool='other' ;;
	esac
	printf -v "$_gdp_var" '%s' "$_gdp_pool"
	return 0
}

_gh_default_pool() {
	local path="$1"
	local api_pool=""
	_gh_default_pool_into api_pool "$path"
	printf '%s' "$api_pool"
	return 0
}

_gh_default_auth_into() {
	local _gda_var="$1"
	local _gda_pool="${2:-}"
	local _gda_auth='gh-pat'
	case "$_gda_pool" in
	rest-core | rest-search)
		# The GitHub App probe keeps its historical subshell isolation; it only
		# runs when the app helper is loaded, which the gh shim does not do.
		if command -v github_app_is_configured >/dev/null 2>&1 && (github_app_is_configured); then
			_gda_auth='github-app'
		fi
		;;
	esac
	printf -v "$_gda_var" '%s' "$_gda_auth"
	return 0
}

_gh_default_auth() {
	local api_pool="$1"
	local auth_mode=""
	_gh_default_auth_into auth_mode "$api_pool"
	printf '%s' "$auth_mode"
	return 0
}

_gh_resolve_caller_into() {
	local _grc_var="$1"
	local _grc_caller="${2:-}"
	local _grc_i=1
	local _grc_src=""
	if [[ -z "$_grc_caller" ]]; then
		while [[ $_grc_i -lt ${#BASH_SOURCE[@]} ]]; do
			_grc_src="${BASH_SOURCE[$_grc_i]}"
			if [[ -n "$_grc_src" && "${_grc_src##*/}" != "gh-api-instrument.sh" ]]; then
				_grc_caller="${_grc_src##*/}"
				break
			fi
			_grc_i=$((_grc_i + 1))
		done
		[[ -z "$_grc_caller" ]] && _grc_caller="${0##*/}"
	fi
	case "$_grc_caller" in
	"" | -bash | bash) _grc_caller="unknown" ;;
	esac
	_gh_safe_text_into "$_grc_var" "$_grc_caller" unknown
	return 0
}

_gh_resolve_caller() {
	local requested="${1:-}"
	local caller=""
	_gh_resolve_caller_into caller "$requested"
	printf '%s' "$caller"
	return 0
}

_gh_log_lock_reclaim() {
	local lock_dir="$1"
	local tries="$2"
	local pid_path="${lock_dir}/pid"
	local owner=""
	[[ -d "$lock_dir" && ! -L "$lock_dir" ]] || return 1
	if [[ -f "$pid_path" && ! -L "$pid_path" ]]; then
		if ! IFS= read -r owner 2>/dev/null <"$pid_path"; then
			owner=""
		fi
		if [[ -n "$owner" ]]; then
			if [[ "$owner" =~ ^[0-9]+$ ]] && kill -0 "$owner" 2>/dev/null; then
				return 1
			fi
			rm -f "$pid_path" 2>/dev/null || return 1
			rmdir "$lock_dir" 2>/dev/null || return 1
			return 0
		fi
	fi
	# mkdir and PID publication are separate operations. Give a live owner one
	# second to publish an empty PID, then reclaim it if its owner was killed
	# inside that gap. Malformed and dead PIDs are reclaimed immediately.
	# rmdir still fails closed if unexpected files exist.
	[[ "$tries" -ge "${_GH_API_EMPTY_LOCK_GRACE_TRIES:-100}" ]] || return 1
	[[ ! -L "$pid_path" ]] || return 1
	rm -f "$pid_path" 2>/dev/null || return 1
	rmdir "$lock_dir" 2>/dev/null || return 1
	return 0
}

_gh_log_lock_acquire() {
	local lock_dir="${GH_API_LOG}.lock"
	local tries=0
	local owner_pid="${BASHPID:-$$}"
	command -v mkdir >/dev/null 2>&1 || return 1
	while ! mkdir "$lock_dir" 2>/dev/null; do
		if _gh_log_lock_reclaim "$lock_dir" "$tries"; then
			tries=0
			continue
		fi
		tries=$((tries + 1))
		[[ $tries -ge 200 ]] && return 1
		command -v sleep >/dev/null 2>&1 || return 1
		sleep 0.01
	done
	if ! printf '%s\n' "$owner_pid" >"$lock_dir/pid" 2>/dev/null; then
		rmdir "$lock_dir" 2>/dev/null || true
		return 1
	fi
	return 0
}

_gh_log_lock_release() {
	local lock_dir="${GH_API_LOG}.lock"
	rm -f "$lock_dir/pid" 2>/dev/null || true
	rmdir "$lock_dir" 2>/dev/null || true
	return 0
}

_gh_append_record() {
	local record="$1"
	[[ ${#record} -le 4000 ]] || return 0
	[[ "$GH_API_LOG" == */* ]] && mkdir -p "${GH_API_LOG%/*}" 2>/dev/null || true
	_gh_log_lock_acquire || return 0
	if declare -F _shim_timing >/dev/null 2>&1; then _shim_timing log_lock_acquire; fi
	printf '%s\n' "$record" >>"$GH_API_LOG" 2>/dev/null || true
	_gh_log_lock_release
	if declare -F _shim_timing >/dev/null 2>&1; then _shim_timing log_append_release; fi
	return 0
}

gh_new_logical_id() {
	local ts=""
	ts=$(_gh_now_seconds) || ts=0
	printf 'l%s-%s-%s\n' "$ts" "${BASHPID:-$$}" "${RANDOM:-0}"
	return 0
}

gh_new_attempt_id() {
	local logical_id="$1"
	_GH_API_ATTEMPT_SEQUENCE=$((${_GH_API_ATTEMPT_SEQUENCE:-0} + 1))
	printf '%s-a%s-%s-%s\n' "$logical_id" "${BASHPID:-$$}" "$_GH_API_ATTEMPT_SEQUENCE" "${RANDOM:-0}"
	return 0
}

_GH_API_REQUEST_LOGICAL_ID=""
_GH_API_REQUEST_ATTEMPT_COUNT=0
_GH_API_REQUEST_HTTP_FAILURE=0
_GH_API_REQUEST_ATTEMPT_STATE_OWNER=0

_gh_request_attempt_state_temp_dir_into() {
	local _gat_var="$1"
	local _gat_dir="${AIDEVOPS_TEMP_DIR:-${_GH_API_HOME}/.aidevops/.agent-workspace/tmp}"
	if [[ ! -e "$_gat_dir" ]]; then
		(umask 077 && mkdir -p "$_gat_dir") 2>/dev/null || return 1
	fi
	[[ -d "$_gat_dir" && ! -L "$_gat_dir" && -O "$_gat_dir" ]] || return 1
	printf -v "$_gat_var" '%s' "${_gat_dir%/}"
	return 0
}

_gh_request_attempt_state_temp_dir() {
	local temp_dir=""
	_gh_request_attempt_state_temp_dir_into temp_dir || return 1
	printf '%s\n' "$temp_dir"
	return 0
}

_gh_request_attempt_state_file_valid() {
	local state_file="$1"
	local temp_dir=""
	local basename=""
	_gh_request_attempt_state_temp_dir_into temp_dir || return 1
	case "$state_file" in
	"${temp_dir}"/gh-request-attempts.*) ;;
	*) return 1 ;;
	esac
	basename="${state_file##*/}"
	[[ "$basename" =~ ^gh-request-attempts\.[[:alnum:]]{6}$ ]] || return 1
	[[ -f "$state_file" && ! -L "$state_file" && -O "$state_file" ]] || return 1
	return 0
}

gh_request_attempt_state_begin() {
	local logical_id="$1"
	local state_file="${AIDEVOPS_GH_REQUEST_ATTEMPT_STATE_FILE:-}"
	local state_logical_id="${AIDEVOPS_GH_REQUEST_ATTEMPT_STATE_LOGICAL_ID:-}"
	local temp_dir=""
	[[ -n "$logical_id" ]] || return 1
	_GH_API_REQUEST_LOGICAL_ID="$logical_id"
	_GH_API_REQUEST_ATTEMPT_COUNT=0
	_GH_API_REQUEST_HTTP_FAILURE=0
	_GH_API_REQUEST_ATTEMPT_STATE_OWNER=0
	if [[ "$state_logical_id" == "$logical_id" ]] &&
		_gh_request_attempt_state_file_valid "$state_file"; then
		return 0
	fi
	unset AIDEVOPS_GH_REQUEST_ATTEMPT_STATE_FILE
	unset AIDEVOPS_GH_REQUEST_ATTEMPT_STATE_LOGICAL_ID
	_gh_request_attempt_state_temp_dir_into temp_dir || return 1
	state_file=$(mktemp "${temp_dir}/gh-request-attempts.XXXXXX" 2>/dev/null) || return 1
	chmod 0600 "$state_file" 2>/dev/null || {
		rm -f "$state_file" 2>/dev/null || true
		return 1
	}
	AIDEVOPS_GH_REQUEST_ATTEMPT_STATE_FILE="$state_file"
	AIDEVOPS_GH_REQUEST_ATTEMPT_STATE_LOGICAL_ID="$logical_id"
	export AIDEVOPS_GH_REQUEST_ATTEMPT_STATE_FILE
	export AIDEVOPS_GH_REQUEST_ATTEMPT_STATE_LOGICAL_ID
	_GH_API_REQUEST_ATTEMPT_STATE_OWNER=1
	return 0
}

gh_request_attempt_state_cleanup() {
	local state_file="${AIDEVOPS_GH_REQUEST_ATTEMPT_STATE_FILE:-}"
	if [[ "${_GH_API_REQUEST_ATTEMPT_STATE_OWNER:-0}" == "1" ]] &&
		_gh_request_attempt_state_file_valid "$state_file"; then
		rm -f "$state_file" 2>/dev/null || true
	fi
	_GH_API_REQUEST_ATTEMPT_STATE_OWNER=0
	unset AIDEVOPS_GH_REQUEST_ATTEMPT_STATE_FILE
	unset AIDEVOPS_GH_REQUEST_ATTEMPT_STATE_LOGICAL_ID
	return 0
}

_gh_request_attempt_state_record() {
	local logical_id="$1"
	local http_status="$2"
	local outcome="${3:-}"
	local state_file="${AIDEVOPS_GH_REQUEST_ATTEMPT_STATE_FILE:-}"
	[[ -n "${_GH_API_REQUEST_LOGICAL_ID:-}" &&
		"$logical_id" == "$_GH_API_REQUEST_LOGICAL_ID" ]] || return 0
	[[ "${_GH_API_REQUEST_ATTEMPT_COUNT:-}" =~ ^[0-9]+$ ]] || _GH_API_REQUEST_ATTEMPT_COUNT=0
	_GH_API_REQUEST_ATTEMPT_COUNT=$((_GH_API_REQUEST_ATTEMPT_COUNT + 1))
	# Keep the private two-column wire compatible. Non-HTTP execution errors
	# stop alternate transports too; public telemetry retains the actual status.
	# A successful HTTP response can still fail gh's local --jq projection;
	# preserve the existing equivalent-read fallback for that distinct case.
	if [[ "$outcome" == error && ! "$http_status" =~ ^[1-5][0-9][0-9]$ ]]; then
		http_status=transport-error
	fi
	if [[ "$http_status" =~ ^[45][0-9][0-9]$ || "$http_status" == transport-error ]]; then
		_GH_API_REQUEST_HTTP_FAILURE=1
	fi
	if _gh_request_attempt_state_file_valid "$state_file"; then
		printf '%s\t%s\n' "$logical_id" "$http_status" >>"$state_file" 2>/dev/null || true
	fi
	return 0
}

gh_attempt_count_for_logical() {
	local logical_id="$1"
	local state_file="${AIDEVOPS_GH_REQUEST_ATTEMPT_STATE_FILE:-}"
	local recorded_logical_id=""
	local ignored_http_status=""
	local count=0
	if [[ "$logical_id" == "${AIDEVOPS_GH_REQUEST_ATTEMPT_STATE_LOGICAL_ID:-}" ]] &&
		_gh_request_attempt_state_file_valid "$state_file"; then
		while IFS=$'\t' read -r recorded_logical_id ignored_http_status; do
			[[ "$recorded_logical_id" == "$logical_id" ]] || continue
			count=$((count + 1))
		done <"$state_file"
	elif [[ -n "${_GH_API_REQUEST_LOGICAL_ID:-}" &&
		"$logical_id" == "$_GH_API_REQUEST_LOGICAL_ID" &&
		"${_GH_API_REQUEST_ATTEMPT_COUNT:-}" =~ ^[0-9]+$ ]]; then
		count="$_GH_API_REQUEST_ATTEMPT_COUNT"
	fi
	printf '%s\n' "$count"
	return 0
}

gh_request_has_http_failure() {
	local logical_id="$1"
	local state_file="${AIDEVOPS_GH_REQUEST_ATTEMPT_STATE_FILE:-}"
	local recorded_logical_id=""
	local http_status=""
	if [[ "$logical_id" == "${AIDEVOPS_GH_REQUEST_ATTEMPT_STATE_LOGICAL_ID:-}" ]] &&
		_gh_request_attempt_state_file_valid "$state_file"; then
		while IFS=$'\t' read -r recorded_logical_id http_status; do
			if [[ "$recorded_logical_id" == "$logical_id" && ( "$http_status" =~ ^[45][0-9][0-9]$ || "$http_status" == transport-error ) ]]; then
				return 0
			fi
		done <"$state_file"
	elif [[ -n "${_GH_API_REQUEST_LOGICAL_ID:-}" &&
		"$logical_id" == "$_GH_API_REQUEST_LOGICAL_ID" &&
		"${_GH_API_REQUEST_HTTP_FAILURE:-0}" == "1" ]]; then
		return 0
	fi
	return 1
}

_gh_append_v2() {
	local event_kind="$1"
	shift
	local caller="$1"
	shift
	local path="$1"
	shift
	local auth_mode="$1"
	shift
	local api_pool="$1"
	shift
	local route_decision="$1"
	shift
	local budget_remaining="$1"
	shift
	local logical_id="$1"
	shift
	local attempt_id="$1"
	shift
	local page="$1"
	shift
	local retry="$1"
	shift
	local outcome="$1"
	shift
	local http_status="$1"
	shift
	local elapsed_ms="$1"
	shift
	local quota_cost="$1"
	shift
	local recorded_at="${1:-}"
	local auth_fingerprint="${2:-}"
	local reset_epoch="${3:-}"
	local quota_used="${4:-}"
	local request_method="${5:-unknown}"
	local endpoint_class="${6:-unknown}"
	local endpoint_family="${7:-unknown}"
	local ts=""
	local record=""
	local auth_reason=""
	if [[ -n "$recorded_at" ]]; then
		[[ "$recorded_at" =~ ^[1-9][0-9]*$ ]] || return 1
		ts="$recorded_at"
	else
		ts=$(_gh_now_seconds) || return 0
	fi
	_gh_resolve_caller_into caller "$caller"
	_gh_safe_text_into path "$path" other
	_gh_safe_text_into auth_mode "$auth_mode" unknown
	_gh_safe_text_into api_pool "$api_pool" other
	_gh_safe_text_into route_decision "$route_decision" unspecified
	_gh_safe_text_into event_kind "$event_kind" logical
	_gh_safe_text_into logical_id "$logical_id" unknown
	_gh_safe_text_into attempt_id "$attempt_id" unknown
	_gh_safe_text_into outcome "$outcome" unknown
	_gh_safe_number_into budget_remaining "$budget_remaining"
	_gh_safe_number_into page "$page"
	_gh_safe_number_into retry "$retry"
	_gh_safe_number_into http_status "$http_status"
	_gh_safe_number_into elapsed_ms "$elapsed_ms"
	_gh_safe_number_into quota_cost "$quota_cost"
	# The Pulse auth resolver labels its child gh process; other callers leave
	# the reason empty ("unrouted" in reports).
	_gh_safe_text_into auth_reason "${AIDEVOPS_GH_AUTH_REASON:-}" ""
	local auth_consumer=""
	_gh_safe_text_into auth_consumer "${AIDEVOPS_GITHUB_AUTH_CONSUMER:-}" ""
	# Only accept the digest format produced by _ghqa_auth_fingerprint, never
	# arbitrary auth text (which might accidentally contain a credential).
	[[ "$auth_fingerprint" =~ ^[a-f0-9]{64}$ ]] || auth_fingerprint=""
	_gh_safe_number_into reset_epoch "$reset_epoch"
	_gh_safe_number_into quota_used "$quota_used"
	# These fields are strict enums, not generic text: reject URLs/argv even if a
	# caller bypasses the debug filter. Existing v2 columns remain unchanged.
	case "$request_method" in GET | HEAD | POST | PUT | PATCH | DELETE | OPTIONS) ;; *) request_method=unknown ;; esac
	case "$endpoint_class" in
	rate-limit | graphql | search | users | orgs | notifications | installation | other | repos-issues | repos-pulls | repos-actions | repos-commits | repos-git | repos-contents | repos-releases | repos-checks | repos-statuses | repos-other) ;;
	*) endpoint_class=unknown ;;
	esac
	# Static allowlist only: no URL, repository, user, query or arbitrary argv.
	case "$endpoint_family" in
	user|rate-limit|graphql|search|users|orgs|notifications|installation|other|repos-other|repos/:o/:r/collaborators/:u/permission) ;;
	*)
		if [[ ! "$endpoint_family" =~ ^repos/:o/:r/(issues|pulls|actions|commits|git|contents|releases|check-runs|check-suites|statuses)(/:id)?(/(reviews|comments|commits|files|checks|runs))?$ ]]; then
			endpoint_family=unknown
		fi
		;;
	esac
	printf -v record '%s\t%s\t%s\t%s\t%s\t%s\t%s\tv2\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
		"$ts" "$caller" "$path" "$auth_mode" "$api_pool" "$route_decision" "$budget_remaining" \
		"$event_kind" "$logical_id" "$attempt_id" "$page" "$retry" "$outcome" "$http_status" "$elapsed_ms" "$quota_cost" \
		"$auth_reason" "$auth_consumer" "$auth_fingerprint" "$reset_epoch" "$quota_used" "$request_method" "$endpoint_class" "$endpoint_family"
	_gh_append_record "$record"
	return 0
}

# --- gh_record_call <path> [caller] [auth] [pool] [decision] [budget] [kind]
# Append a logical routing or cache event. Existing six-argument callers remain
# compatible; known cache decisions are classified automatically.
# Failure is silent — instrumentation must never break the host script.
#
# Args:
#   $1 path   — one of: graphql | rest | search-graphql | search-rest | other
#   $2 caller — optional; defaults to BASH_SOURCE[1] basename. Pass an
#               explicit caller when wrapping is multiple frames deep.
#   $3 auth   — optional auth mode: github-app | gh-pat | unknown.
#   $4 pool   — optional API pool: graphql | rest-core | rest-search | other.
#   $5 route  — optional route decision string.
#   $6 budget — optional remaining budget for the route's limiting pool.
#
# Returns: 0 always.
gh_record_call() {
	[[ "${AIDEVOPS_GH_API_INSTRUMENT_DISABLE:-0}" == "1" ]] && return 0
	local path="${1:-other}"
	local caller="${2:-}"
	local auth_mode="${3:-${AIDEVOPS_GH_AUTH_MODE:-}}"
	local api_pool="${4:-${AIDEVOPS_GH_API_POOL:-}}"
	local route_decision="${5:-${AIDEVOPS_GH_ROUTE_DECISION:-}}"
	local budget_remaining="${6:-${AIDEVOPS_GH_BUDGET_REMAINING:-${_GH_LAST_GRAPHQL_REMAINING:-}}}"
	local event_kind="${7:-logical}"
	local logical_id="${AIDEVOPS_GH_LOGICAL_ID:-}"
	_gh_resolve_caller_into caller "$caller"
	if [[ -z "$api_pool" ]]; then
		_gh_default_pool_into api_pool "$path"
	fi
	if [[ -z "$auth_mode" ]]; then
		_gh_default_auth_into auth_mode "$api_pool"
	fi
	[[ -z "$route_decision" ]] && route_decision="${api_pool}-selected"
	case "$route_decision" in
	hit | miss | store | stale | invalid-json | bypass | bypass-disabled) event_kind="cache" ;;
	esac
	[[ -n "$logical_id" ]] || logical_id=$(gh_new_logical_id)
	_gh_append_v2 "$event_kind" "$caller" "$path" "$auth_mode" "$api_pool" "$route_decision" \
		"$budget_remaining" "$logical_id" "" "" "" "" "" "" ""
	return 0
}

# --- gh_record_efficiency_evidence <name> [value] [recorded_at] ---------
# Append a typed, privacy-safe benchmark evidence event. Names and values are
# restricted to bounded identifiers; repository names, URLs, payloads, and
# credentials are never accepted. The optional epoch aligns a completed-cycle
# boundary's record timestamp with its already-captured inclusive cutoff and is
# rejected if it is in the future. Returns 1 for an invalid event.
gh_record_efficiency_evidence() {
	[[ "${AIDEVOPS_GH_API_INSTRUMENT_DISABLE:-0}" == "1" ]] && return 0
	local name="$1"
	local value="${2:-1}"
	local recorded_at="${3:-}"
	local current_now=""
	local decision=""
	if [[ ! "$name" =~ ^[a-z][a-z0-9_.-]{0,95}$ ]]; then
		return 1
	fi
	if [[ ! "$value" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$ ]]; then
		return 1
	fi
	if [[ -n "$recorded_at" ]]; then
		[[ "$recorded_at" =~ ^[1-9][0-9]*$ ]] || return 1
		current_now=$(_gh_now_seconds) || return 1
		[[ "$recorded_at" -le "$current_now" ]] || return 1
	fi
	decision="evidence:${name}:${value}"
	_gh_append_v2 evidence github-api-efficiency other unknown other "$decision" \
		"" "" "" "" "" "" "" "" "" "$recorded_at"
	return $?
}

# --- gh_record_attempt ---------------------------------------------------
# Record one completed native transport try/page. Arguments are metadata only;
# command argv never enters the record.
gh_record_attempt() {
	local path="$1"
	shift
	local caller="$1"
	shift
	local logical_id="$1"
	shift
	local attempt_id="$1"
	shift
	local page="$1"
	shift
	local retry="$1"
	shift
	local outcome="$1"
	shift
	local http_status="$1"
	shift
	local elapsed_ms="$1"
	shift
	local quota_cost="$1"
	shift
	local auth_mode="$1"
	shift
	local api_pool="$1"
	shift
	local route_decision="$1"
	shift
	local budget_remaining="$1"
	local auth_fingerprint="${2-${AIDEVOPS_GH_AUTH_FINGERPRINT:-}}"
	local reset_epoch="${3:-}"
	local recorded_at="${4:-}"
	local quota_used="${5:-}"
	local request_method="${6:-unknown}"
	local endpoint_class="${7:-unknown}"
	local endpoint_family="${8:-unknown}"
	[[ -n "$logical_id" ]] || logical_id=$(gh_new_logical_id)
	[[ -n "$attempt_id" ]] || attempt_id=$(gh_new_attempt_id "$logical_id")
	[[ -n "$page" ]] || page=1
	[[ -n "$retry" ]] || retry=0
	[[ -n "$api_pool" ]] || _gh_default_pool_into api_pool "$path"
	if [[ -z "$auth_mode" ]]; then
		auth_mode="${AIDEVOPS_GH_AUTH_MODE:-}"
		[[ -n "$auth_mode" ]] || _gh_default_auth_into auth_mode "$api_pool"
	fi
	[[ -n "$route_decision" ]] || route_decision="${AIDEVOPS_GH_ROUTE_DECISION:-${api_pool}-selected}"
	# Only the native boundary can attest a transport execution error. Legacy
	# logical adapters may fail a local projection after a successful request.
	_gh_request_attempt_state_record "$logical_id" "$http_status" "${AIDEVOPS_GH_NATIVE_EXECUTION_OUTCOME:-}" || true
	[[ "${AIDEVOPS_GH_API_INSTRUMENT_DISABLE:-0}" == "1" ]] && return 0
	_gh_append_v2 attempt "$caller" "$path" "$auth_mode" "$api_pool" "$route_decision" \
		"$budget_remaining" "$logical_id" "$attempt_id" "$page" "$retry" "$outcome" \
		"$http_status" "$elapsed_ms" "$quota_cost" "$recorded_at" "$auth_fingerprint" "$reset_epoch" "$quota_used" "$request_method" "$endpoint_class" "$endpoint_family"
	return 0
}

# --- gh_record_timeout <path> <caller> <elapsed_ms> <operation_class> ----
# Record one parent-owned timeout terminal event. This is deliberately not an
# attempt row: the child transport may already have emitted an attempt during
# shutdown, and the timeout-owning parent cannot prove an additional request.
# Arguments are bounded metadata only; command argv and request values are
# never accepted by this interface.
gh_record_timeout() {
	[[ "${AIDEVOPS_GH_API_INSTRUMENT_DISABLE:-0}" == "1" ]] && return 0
	local path="$1"
	local caller="$2"
	local elapsed_ms="$3"
	local operation_class="${4:-read}"
	local api_pool="${AIDEVOPS_GH_API_POOL:-}"
	local auth_mode="${AIDEVOPS_GH_AUTH_MODE:-}"
	local route_decision="${AIDEVOPS_GH_ROUTE_DECISION:-bounded-${operation_class}}"
	local budget_remaining="${AIDEVOPS_GH_BUDGET_REMAINING:-${_GH_LAST_GRAPHQL_REMAINING:-}}"
	local logical_id="${AIDEVOPS_GH_LOGICAL_ID:-}"
	[[ "$elapsed_ms" =~ ^[0-9]+$ ]] || elapsed_ms=0
	[[ -n "$api_pool" ]] || _gh_default_pool_into api_pool "$path"
	[[ -n "$auth_mode" ]] || _gh_default_auth_into auth_mode "$api_pool"
	[[ -n "$logical_id" ]] || logical_id=$(gh_new_logical_id)
	_gh_append_v2 timeout "$caller" "$path" "$auth_mode" "$api_pool" "$route_decision" \
		"$budget_remaining" "$logical_id" "" "" "" timeout "" "$elapsed_ms" ""
	return 0
}

# --- gh_run_transport_attempt <path> <caller> <logical> <page> <retry> -- cmd
# Execute one native transport command with unmodified stdout and status. Normal
# mode appends one process-level attempt; exact capture may append one record per
# response frame or none for a proven local-only command. Telemetry failures
# remain fail-open.
gh_run_transport_attempt() {
	local path="$1"
	shift
	local caller="$1"
	shift
	local logical_id="$1"
	shift
	local page="$1"
	shift
	local retry="$1"
	shift
	[[ "${1:-}" == "--" ]] && shift
	local start_ms=""
	local end_ms=""
	local elapsed_ms=""
	local rc=0
	local capture_rc=0
	local outcome="success"
	local quota_cost="${AIDEVOPS_GH_QUOTA_COST:-}"
	local success_quota_cost="${AIDEVOPS_GH_QUOTA_COST_ON_SUCCESS:-}"
	if declare -F _ghqa_run_transport_attempt >/dev/null 2>&1 \
		&& [[ "${AIDEVOPS_GH_EXACT_QUOTA_CAPTURE:-0}" == "1" ]]; then
		_GHQA_TRANSPORT_HANDLED=0
		if _ghqa_run_transport_attempt "$path" "$caller" "$logical_id" "$page" "$retry" -- "$@"; then
			capture_rc=0
		else
			capture_rc=$?
		fi
		if [[ "${_GHQA_TRANSPORT_HANDLED:-0}" == "1" ]]; then
			return "$capture_rc"
		fi
	fi
	local auth_fingerprint="" host="" executable="${1:-}"
	if [[ "${executable##*/}" == gh ]] && declare -F _ghqa_auth_fingerprint >/dev/null 2>&1; then
		host=$(_ghqa_target_host "${@:2}" 2>/dev/null || true)
		if [[ -n "$host" ]]; then
			auth_fingerprint=$(_ghqa_auth_fingerprint "$executable" "$host" 2>/dev/null || true)
		fi
	fi
	_gh_now_ms_into start_ms || start_ms=""
	_GH_TRANSPORT_ERROR_HTTP_STATUS=""
	local -a transport_command=("$@")
	if declare -F _gh_transport_capture_errors >/dev/null 2>&1; then
		transport_command=(_gh_transport_capture_errors "$@")
	fi
	if "${transport_command[@]}"; then
		rc=0
		if [[ -z "$quota_cost" && -n "$success_quota_cost" ]]; then
			quota_cost="$success_quota_cost"
		fi
	else
		rc=$?
		outcome="$GH_API_ERROR_KEY"
	fi
	_gh_now_ms_into end_ms || end_ms=""
	if [[ "$start_ms" =~ ^[0-9]+$ && "$end_ms" =~ ^[0-9]+$ && "$end_ms" -ge "$start_ms" ]]; then
		elapsed_ms=$((end_ms - start_ms))
	fi
	# GH#38327: label normal-mode rows from argv; exact capture uses wire frames.
	if [[ "${executable##*/}" == gh ]]; then
		_gh_static_request_labels "${@:2}"
	else
		_gh_static_request_labels
	fi
	gh_record_attempt "$path" "$caller" "$logical_id" "" "$page" "$retry" "$outcome" \
		"${AIDEVOPS_GH_HTTP_STATUS:-${_GH_TRANSPORT_ERROR_HTTP_STATUS:-}}" "$elapsed_ms" "$quota_cost" \
		"${AIDEVOPS_GH_AUTH_MODE:-}" "${AIDEVOPS_GH_API_POOL:-}" "${AIDEVOPS_GH_ROUTE_DECISION:-}" \
		"${AIDEVOPS_GH_BUDGET_REMAINING:-${_GH_LAST_GRAPHQL_REMAINING:-}}" "$auth_fingerprint" \
		"" "" "" "$_GH_REQ_METHOD" "$_GH_REQ_CLASS" "$_GH_REQ_FAMILY"
	return "$rc"
}

# --- _gh_static_request_argv api [api-args...] ----------------------------
# Parse `gh api` argv into the raw method operand, the endpoint and whether
# fields imply POST (_GH_REQ_ARGV_METHOD/_TARGET/_POST). Returns 1 for shapes
# the native flag parser rejects (a value flag missing its operand) or that
# this parser cannot prove, so callers keep the labels unknown.
_gh_static_request_argv() {
	_GH_REQ_ARGV_METHOD=""
	_GH_REQ_ARGV_TARGET=""
	_GH_REQ_ARGV_POST=0
	local -a argv=("$@")
	local arg="" method="" target="" implied_post=0 index=1 count="${#argv[@]}" flag="" operand=""
	while [[ "$index" -lt "$count" ]]; do
		arg="${argv[$index]}"
		index=$((index + 1))
		case "$arg" in
		-X | --method)
			# A value flag without its operand is rejected natively: stay unknown.
			[[ "$index" -lt "$count" ]] || return 1
			method="${argv[$index]}"
			index=$((index + 1))
			;;
		--method=*) method="${arg#--method=}" ;;
		-X?*) method="${arg#-X}" ;;
		-f | -F | --field | --raw-field | --input)
			[[ "$index" -lt "$count" ]] || return 1
			implied_post=1
			index=$((index + 1))
			;;
		--field=* | --raw-field=* | --input=* | -f?* | -F?*) implied_post=1 ;;
		-H | --header | -q | --jq | -t | --template | --cache | --hostname | -p | --preview)
			[[ "$index" -lt "$count" ]] || return 1
			index=$((index + 1))
			;;
		-i?*)
			# Shorthand cluster (e.g. -iX PATCH): boolean -i flags, then at most
			# one value flag whose operand is the cluster rest or the next arg.
			flag="${arg#-}"
			while [[ "$flag" == i* ]]; do flag="${flag#i}"; done
			[[ -n "$flag" ]] || continue
			operand="${flag:1}"
			flag="${flag:0:1}"
			case "$flag" in
			X | f | F | H | q | t | p) ;;
			*) return 1 ;;
			esac
			if [[ -z "$operand" ]]; then
				[[ "$index" -lt "$count" ]] || return 1
				operand="${argv[$index]}"
				index=$((index + 1))
			fi
			case "$flag" in
			X) method="$operand" ;;
			f | F) implied_post=1 ;;
			esac
			;;
		--)
			[[ -n "$target" ]] || target="${argv[$index]:-}"
			break
			;;
		-*) ;;
		*) [[ -n "$target" ]] || target="$arg" ;;
		esac
	done
	_GH_REQ_ARGV_METHOD="$method"
	_GH_REQ_ARGV_TARGET="$target"
	_GH_REQ_ARGV_POST="$implied_post"
	return 0
}

# --- _gh_static_request_labels [gh-args...] -------------------------------
# Derive the allowlisted method/class/family of one native `gh api` request
# from its argv, mirroring gh_quota_debug_request.py, without forking. Sets
# _GH_REQ_METHOD/_GH_REQ_CLASS/_GH_REQ_FAMILY; only static labels are kept and
# the writer re-validates them. Non-api commands and unparseable shapes (for
# example full URLs) remain unknown rather than guessed.
_gh_static_request_labels() {
	_GH_REQ_METHOD=unknown
	_GH_REQ_CLASS=unknown
	_GH_REQ_FAMILY=unknown
	local subcommand="${1:-}"
	[[ "$subcommand" == api ]] || return 0
	_gh_static_request_argv "$@" || return 0
	local method="$_GH_REQ_ARGV_METHOD" target="$_GH_REQ_ARGV_TARGET" implied_post="$_GH_REQ_ARGV_POST"
	[[ -n "$target" && "$target" != *://* ]] || return 0
	case "$method" in
	"")
		method=GET
		if [[ "$implied_post" -ne 0 ]]; then method=POST; fi
		;;
	[Gg][Ee][Tt]) method=GET ;;
	[Hh][Ee][Aa][Dd]) method=HEAD ;;
	[Pp][Oo][Ss][Tt]) method=POST ;;
	[Pp][Uu][Tt]) method=PUT ;;
	[Pp][Aa][Tt][Cc][Hh]) method=PATCH ;;
	[Dd][Ee][Ll][Ee][Tt][Ee]) method=DELETE ;;
	[Oo][Pp][Tt][Ii][Oo][Nn][Ss]) method=OPTIONS ;;
	*) method=unknown ;;
	esac
	target="${target%%\?*}"
	target="${target%%#*}"
	while [[ "$target" == /* ]]; do target="${target#/}"; done
	while [[ "$target" == */ ]]; do target="${target%/}"; done
	local class="" family="" repo_classes="issues|pulls|actions|commits|git|contents|releases|check-runs|check-suites|statuses"
	if [[ "$target" != repos && "$target" != repos/* ]]; then
		case "${target%%/*}" in
		rate_limit) class=rate-limit ;;
		graphql | search | users | orgs | notifications | installation) class="${target%%/*}" ;;
		user) class=users ;;
		*) class=other ;;
		esac
	elif [[ "$target" =~ ^repos/[^/]+/[^/]+/([^/]+) ]]; then
		case "${BASH_REMATCH[1]}" in
		issues | pulls | actions | commits | git | contents | releases | statuses) class="repos-${BASH_REMATCH[1]}" ;;
		check-runs | check-suites) class=repos-checks ;;
		*) class=repos-other ;;
		esac
	else
		class=repos-other
	fi
	family="$class"
	if [[ "$target" == user ]]; then
		family=user
	elif [[ "$target" =~ ^repos/[^/]+/[^/]+/collaborators/[^/]+/permission$ ]]; then
		family="repos/:o/:r/collaborators/:u/permission"
	elif [[ "$target" =~ ^repos/[^/]+/[^/]+/(${repo_classes})($|(/[^/]+)(/(reviews|comments|commits|files|checks|runs)(/|$))?) ]]; then
		family="repos/:o/:r/${BASH_REMATCH[1]}"
		[[ -z "${BASH_REMATCH[3]}" ]] || family="${family}/:id"
		[[ -z "${BASH_REMATCH[5]}" ]] || family="${family}/${BASH_REMATCH[5]}"
	fi
	_GH_REQ_METHOD="$method"
	_GH_REQ_CLASS="$class"
	_GH_REQ_FAMILY="$family"
	return 0
}

# Generate a digest-bound sidecar for the production aggregate. Evidence build
# failures remain fail-open for the host process and fail-closed for comparison.
_gh_write_efficiency_sidecar() {
	local report="$1"
	local output="${2:-$GH_API_EVIDENCE}"
	local script_dir="${BASH_SOURCE[0]%/*}"
	local producer="${script_dir}/github-api-efficiency-evidence.sh"
	[[ "${AIDEVOPS_GH_API_EVIDENCE_DISABLE:-0}" != "1" ]] || return 0
	[[ -f "$report" && -x "$producer" ]] || return 0
	if ! "$producer" build --transport-report "$report" --output "$output" >/dev/null 2>&1; then
		rm -f "$output" 2>/dev/null || true
	fi
	return 0
}

# Copy one stable input while holding the same short-lived lock as appenders.
# Aggregation then reads the private snapshot without chasing a growing log.
_gh_snapshot_log() {
	local destination="$1"
	_gh_log_lock_acquire || return 1
	if ! cp "$GH_API_LOG" "$destination" 2>/dev/null; then
		_gh_log_lock_release
		return 1
	fi
	_gh_log_lock_release
	chmod 0600 "$destination" 2>/dev/null || true
	return 0
}

# --- gh_aggregate_calls [out_path] [window_secs] [end_ts] ----------------
# Snapshot the active log and atomically publish a deterministic JSON report.
# An explicit end timestamp creates a completed-cycle cutoff even while other
# processes keep appending. Successful production reports automatically receive
# a SHA-256-bound evidence sidecar.
gh_aggregate_calls() {
	[[ "${AIDEVOPS_GH_API_INSTRUMENT_DISABLE:-0}" == "1" ]] && return 0
	local out="${1:-$GH_API_REPORT}"
	local window="${2:-86400}"
	local requested_end="${3:-}"
	local current_now=""
	local now=""
	local cutoff=0
	local out_dir="."
	local tmp=""
	local snapshot=""
	local awk_script=""
	local owner_pid="${BASHPID:-$$}"
	[[ "$window" =~ ^[1-9][0-9]*$ ]] || window=86400
	[[ "$owner_pid" =~ ^[1-9][0-9]*$ ]] || return 1
	current_now=$(_gh_now_seconds) || return 1
	now="$current_now"
	if [[ -n "$requested_end" ]]; then
		[[ "$requested_end" =~ ^[1-9][0-9]*$ && "$requested_end" -le "$current_now" ]] || return 1
		now="$requested_end"
	fi
	cutoff=$((now - window))
	if [[ "$out" == */* ]]; then
		out_dir="${out%/*}"
	fi
	mkdir -p "$out_dir" 2>/dev/null || return 1
	_gh_cleanup_legacy_scratch || true
	_gh_prepare_scratch_dir "$out" || return 1
	tmp=$(mktemp "${_GH_API_SCRATCH_DIR}/report.${owner_pid}.XXXXXX" 2>/dev/null) || return 1
	chmod 600 "$tmp" 2>/dev/null || {
		rm -f "$tmp"
		return 1
	}
	if [[ ! -f "$GH_API_LOG" ]]; then
		printf '{"_meta":{"%s":"no-log","schema_version":2,"requested_window_seconds":%d,"window_seconds":%d},"by_caller":{}}\n' \
			"$GH_API_ERROR_KEY" "$window" "$window" >"$tmp" 2>/dev/null || {
			rm -f "$tmp"
			return 1
		}
		mv "$tmp" "$out" 2>/dev/null || {
			rm -f "$tmp"
			return 1
		}
		return 1
	fi
	awk_script="${BASH_SOURCE[0]%/*}/gh-api-aggregate.awk"
	if [[ ! -f "$awk_script" ]]; then
		printf '{"_meta":{"%s":"missing-awk-script","path":"%s"},"by_caller":{}}\n' \
			"$GH_API_ERROR_KEY" "$awk_script" >"$tmp" 2>/dev/null || true
		mv "$tmp" "$out" 2>/dev/null || rm -f "$tmp"
		return 1
	fi
	snapshot=$(mktemp "${_GH_API_SCRATCH_DIR}/source.${owner_pid}.XXXXXX" 2>/dev/null) || {
		rm -f "$tmp"
		return 1
	}
	chmod 0600 "$snapshot" 2>/dev/null || true
	if ! _gh_snapshot_log "$snapshot"; then
		rm -f "$tmp" "$snapshot"
		return 1
	fi
	local foreign_hint=""
	foreign_hint=$(python3 "${BASH_SOURCE[0]%/*}/gh_quota_foreign_device.py" \
		"${AIDEVOPS_QUOTA_CLAIM_EVIDENCE_FILE:-}" "${AIDEVOPS_QUOTA_SELF_LOGIN:-}" 2>/dev/null) || foreign_hint=""
	[[ "$foreign_hint" =~ ^(same_login_foreign_device|none|unknown)$ ]] || foreign_hint=unknown
	if ! awk -F'\t' -v now="$now" -v cutoff="$cutoff" -v window="$window" -v foreign_hint="$foreign_hint" \
		-f "$awk_script" "$snapshot" >"$tmp" 2>/dev/null; then
		rm -f "$tmp" "$snapshot"
		return 1
	fi
	rm -f "$snapshot"
	if ! mv "$tmp" "$out" 2>/dev/null; then
		rm -f "$tmp"
		return 1
	fi
	if [[ "$out" == "$GH_API_REPORT" ]]; then
		_gh_write_efficiency_sidecar "$out" "$GH_API_EVIDENCE"
	fi
	return 0
}

# --- gh_sweep_orphan_temps ------------------------------------------------
# Producer-owned reaper for per-invocation shim scratch (t19021). The shim
# removes these on exit; only SIGKILL or a crash leaves them behind. Scope:
# exact mktemp names, top level of the agent temp root, owned by this user,
# older than the age floor (well past any live gh invocation). One find per
# kind, never a per-file stat loop: the leaked backlog reached ~93k entries
# and every glob over the shared root paid for it (dispatch setup_worker_log).
# Pass --force to skip the interval throttle. Sets _GH_TEMP_SWEEP_REMOVED.
_GH_TEMP_SWEEP_REMOVED=0
gh_sweep_orphan_temps() {
	local force="${1:-}"
	local temp_dir="" stamp="" now="" last="" uid="" files="" dirs="" usage_dirs=""
	local min_age="${AIDEVOPS_GH_TEMP_SWEEP_MIN_AGE_MINUTES:-1440}"
	local interval="${AIDEVOPS_GH_TEMP_SWEEP_INTERVAL_SECONDS:-3600}"
	_GH_TEMP_SWEEP_REMOVED=0
	[[ "$min_age" =~ ^[1-9][0-9]*$ ]] || min_age=1440
	[[ "$interval" =~ ^[0-9]+$ ]] || interval=3600
	temp_dir=$(_gh_request_attempt_state_temp_dir) || return 0
	uid=$(id -u 2>/dev/null) || return 0
	[[ "$uid" =~ ^[0-9]+$ ]] || return 0
	now=$(_gh_now_seconds) || return 0
	stamp="${GH_API_LOG}.temp-sweep"
	[[ -d "${stamp%/*}" && ! -L "$stamp" ]] || return 0
	if [[ "$force" != "--force" && -f "$stamp" ]]; then
		read -r last <"$stamp" 2>/dev/null || last=""
		if [[ "$last" =~ ^[0-9]+$ && "$now" -ge "$last" && $((now - last)) -lt "$interval" ]]; then
			return 0
		fi
	fi
	# Stamp first so concurrent cycle ends do not repeat the same scan.
	printf '%s\n' "$now" >"$stamp" 2>/dev/null || return 0
	files=$({ find "$temp_dir" -mindepth 1 -maxdepth 1 \
		\( -name 'gh-request-attempts.??????' -o -name 'gh-transport-error.??????' \
		-o -name 'gh-transport-meta.??????' \
		-o -name 'aidevops-gh-response.??????' -o -name 'aidevops-gh-secondary.??????' \
		-o -name 'gh-collab-err.??????' \) \
		-type f -uid "$uid" -mmin "+${min_age}" -print -delete 2>/dev/null || true; } | wc -l)
	dirs=$({ find "$temp_dir" -mindepth 1 -maxdepth 1 \
		\( -name 'gh-identity.??????' \
		-o -name 'aidevops-pulse-pr-list-cache-[0-9]*' \
		-o -name 'aidevops-pulse-pr-list-provider-[0-9]*' \
		-o -name 'aidevops-pulse-pr-list-provider-cache-[0-9]*' \
		-o -name 'aidevops-pulse-allow-auto-merge-[0-9]*' \) \
		! -name "*-$$" \
		-type d -uid "$uid" -mmin "+${min_age}" -print -exec rm -rf -- {} + 2>/dev/null || true; } | wc -l)
	files="${files//[[:space:]]/}"
	dirs="${dirs//[[:space:]]/}"
	[[ "$files" =~ ^[0-9]+$ ]] || files=0
	[[ "$dirs" =~ ^[0-9]+$ ]] || dirs=0
	usage_dirs=$(_gh_sweep_auth_usage_dirs "$uid") || usage_dirs=0
	[[ "$usage_dirs" =~ ^[0-9]+$ ]] || usage_dirs=0
	_GH_TEMP_SWEEP_REMOVED=$((files + dirs + usage_dirs))
	return 0
}

# GH#41100: an advise run killed before Python could clean up (releases before
# this fix) leaves its TemporaryDirectory holding a full gh-api-calls.log
# snapshot, which on tmpfs /tmp pins RAM until reboot. The report subprocess
# times out at 120s, so a directory untouched for the age floor has no live
# owner. Exact Python mkdtemp names, this user only, never symlinks.
_gh_sweep_auth_usage_dirs() {
	local uid="$1"
	local usage_age="${AIDEVOPS_GH_AUTH_USAGE_SWEEP_MIN_AGE_MINUTES:-60}"
	local root="" seen="|" removed="" count=0
	[[ "$uid" =~ ^[0-9]+$ ]] || return 1
	[[ "$usage_age" =~ ^[1-9][0-9]*$ ]] || usage_age=60
	for root in "${TMPDIR:-/tmp}" /tmp; do
		root="${root%/}"
		[[ -n "$root" && -d "$root" && ! -L "$root" ]] || continue
		[[ "$seen" != *"|${root}|"* ]] || continue
		seen="${seen}${root}|"
		removed=$({ find "$root" -mindepth 1 -maxdepth 1 -name 'pulse-auth-usage-????????' \
			-type d -uid "$uid" -mmin "+${usage_age}" -print -exec rm -rf -- {} + 2>/dev/null || true; } | wc -l)
		removed="${removed//[[:space:]]/}"
		[[ "$removed" =~ ^[0-9]+$ ]] || removed=0
		count=$((count + removed))
	done
	printf '%s\n' "$count"
	return 0
}

# --- gh_trim_log ----------------------------------------------------------
# Atomically retain only valid records within the configured age, line, and byte
# bounds. Appenders share the same short-lived lock so replacement cannot lose
# a concurrent record. The original remains untouched if filtering fails.
gh_trim_log() {
	local now=""
	local cutoff=0
	local tmp=""
	local owner_pid="${BASHPID:-$$}"
	_gh_cleanup_legacy_scratch || true
	gh_sweep_orphan_temps || true
	[[ -f "$GH_API_LOG" ]] || return 0
	[[ "$owner_pid" =~ ^[1-9][0-9]*$ ]] || return 0
	[[ "$GH_API_LOG_MAX_LINES" =~ ^[0-9]+$ && "$GH_API_LOG_MAX_LINES" -gt 0 ]] || GH_API_LOG_MAX_LINES="$_GH_API_DEFAULT_LOG_MAX_LINES"
	[[ "$GH_API_LOG_MAX_BYTES" =~ ^[0-9]+$ && "$GH_API_LOG_MAX_BYTES" -gt 0 ]] || GH_API_LOG_MAX_BYTES="$_GH_API_DEFAULT_LOG_MAX_BYTES"
	[[ "$GH_API_RETENTION_SECONDS" =~ ^[0-9]+$ && "$GH_API_RETENTION_SECONDS" -gt 0 ]] || GH_API_RETENTION_SECONDS="$_GH_API_DEFAULT_RETENTION_SECONDS"
	now=$(_gh_now_seconds) || return 0
	cutoff=$((now - GH_API_RETENTION_SECONDS))
	_gh_prepare_scratch_dir "$GH_API_LOG" || return 0
	_gh_log_lock_acquire || return 0
	tmp=$(mktemp "${_GH_API_SCRATCH_DIR}/trim.${owner_pid}.XXXXXX") || {
		_gh_log_lock_release
		return 0
	}
	chmod 0600 "$tmp" 2>/dev/null || {
		rm -f "$tmp" 2>/dev/null || true
		_gh_log_lock_release
		return 0
	}
	if LC_ALL=C awk -F'\t' -v cutoff="$cutoff" -v max_lines="$GH_API_LOG_MAX_LINES" -v max_bytes="$GH_API_LOG_MAX_BYTES" '
		$1 ~ /^[0-9]+$/ && $1 >= cutoff {
			last++
			rows[last] = $0
			row_bytes[last] = length($0) + 1
			bytes += row_bytes[last]
			while (first < last && ((last - first) > max_lines || bytes > max_bytes)) {
				first++
				bytes -= row_bytes[first]
				delete rows[first]
				delete row_bytes[first]
			}
		}
		END {
			for (i = first + 1; i <= last; i++) {
				if (i in rows) print rows[i]
			}
		}
	' "$GH_API_LOG" >"$tmp" 2>/dev/null && mv "$tmp" "$GH_API_LOG" 2>/dev/null; then
		:
	else
		rm -f "$tmp" 2>/dev/null || true
	fi
	_gh_log_lock_release
	return 0
}

# --- gh_clear_log ---------------------------------------------------------
# Remove the log + report. Used by tests and by the `clear` subcommand.
gh_clear_log() {
	rm -f "$GH_API_LOG" "$GH_API_REPORT" "$GH_API_EVIDENCE" 2>/dev/null
	return 0
}

# --- CLI dispatch ---------------------------------------------------------
# Only runs when executed directly (not when sourced).
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	cmd="${1:-help}"
	shift || true
	case "$cmd" in
	record)
		gh_record_call "$@"
		;;
	evidence)
		gh_record_efficiency_evidence "$@"
		;;
	report | aggregate)
		# An ad-hoc report is not a completed-cycle publication. Keep it away
		# from the canonical report/sidecar pair unless a target is explicit.
		if [[ $# -eq 0 ]]; then
			set -- "${AIDEVOPS_GH_API_LIVE_REPORT:-${GH_API_REPORT%.json}-live.json}"
		fi
		gh_aggregate_calls "$@"
		printf 'Wrote %s\n' "$1" >&2
		;;
	trim)
		gh_trim_log
		;;
	sweep-temp)
		gh_sweep_orphan_temps --force
		printf 'removed=%s\n' "$_GH_TEMP_SWEEP_REMOVED"
		;;
	clear)
		gh_clear_log
		;;
	help | --help | -h)
		cat <<EOF
gh-api-instrument.sh — gh API call instrumentation (t2902)

Subcommands:
  record <path> [caller] [auth] [pool] [decision] [budget]
                          Append one routing/cache record
  evidence <name> [value] Append one typed benchmark evidence record
  report [out] [window_s] [end_ts]
                          Aggregate a fixed-cutoff JSON window
                          (default ${GH_API_REPORT##*/}, 24h, current time)
  trim                     Atomically apply age, line, and byte retention bounds
  sweep-temp               Reap orphaned shim scratch now (age floor still applies)
  clear                    Remove log + report

Path values:
  graphql | rest | search-graphql | search-rest | other

See header comments for full env-var reference.
EOF
		;;
	*)
		printf 'Unknown subcommand: %s\n' "$cmd" >&2
		printf 'Run "%s help" for usage.\n' "${0##*/}" >&2
		exit 2
		;;
	esac
fi
