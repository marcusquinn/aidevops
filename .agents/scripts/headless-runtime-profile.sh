#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Headless Runtime OpenCode Profile Readiness & Exit-86 Guard Classification
# =============================================================================
# Resolves the effective headless OpenCode profile (falling back from implicit
# default V2 to V1 when V2 has no usable auth/model while honouring explicit
# AIDEVOPS_OPENCODE_PROFILE=v2, GH#42428) and classifies structured exit-86
# prelaunch guard diagnostics written by headless-runtime-invoke.sh.
#
# Usage: source "${SCRIPT_DIR}/headless-runtime-profile.sh"
# Dependencies: opencode-runtime-profile.py (optional), python3 (optional).
# Part of aidevops framework: https://aidevops.sh

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_HEADLESS_RUNTIME_PROFILE_LOADED:-}" ]] && return 0
_HEADLESS_RUNTIME_PROFILE_LOADED=1

_HRP_PROFILE_SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_HRP_PROFILE_SCRIPT_DIR" == "${BASH_SOURCE[0]}" ]] && _HRP_PROFILE_SCRIPT_DIR="."
_HRP_PROFILE_SCRIPT_DIR="$(cd "$_HRP_PROFILE_SCRIPT_DIR" && pwd)"

_HEADLESS_V2_NOT_READY_REASON=""
_HEADLESS_V2_FALLBACK_REASON=""
_HEADLESS_EFFECTIVE_OPENCODE_PROFILE=""
_HEADLESS_EFFECTIVE_OPENCODE_PROFILE_KEY=""

# Locate opencode-runtime-profile.py without overriding caller SCRIPT_DIR.
_headless_opencode_profile_helper_path() {
	local candidate="${AIDEVOPS_AGENTS_DIR:-}/scripts/opencode-runtime-profile.py"
	if [[ -n "${AIDEVOPS_AGENTS_DIR:-}" && -f "$candidate" ]]; then
		printf '%s\n' "$candidate"
		return 0
	fi
	if [[ -f "${_HRP_PROFILE_SCRIPT_DIR}/opencode-runtime-profile.py" ]]; then
		printf '%s\n' "${_HRP_PROFILE_SCRIPT_DIR}/opencode-runtime-profile.py"
		return 0
	fi
	candidate="${HOME}/.aidevops/agents/scripts/opencode-runtime-profile.py"
	if [[ -f "$candidate" ]]; then
		printf '%s\n' "$candidate"
		return 0
	fi
	return 1
}

# Check whether isolated OpenCode V2 has usable auth and a configured model
# using the shared opencode-runtime-profile.py v2-readiness helper (GH#42406,
# GH#42428). Sets _HEADLESS_V2_NOT_READY_REASON on failure.
_headless_v2_readiness_check() {
	_HEADLESS_V2_NOT_READY_REASON=""
	local helper=""
	if ! helper=$(_headless_opencode_profile_helper_path) || ! command -v python3 >/dev/null 2>&1; then
		return 0
	fi
	local readiness_out=""
	if readiness_out=$(python3 "$helper" v2-readiness 2>&1); then
		return 0
	fi
	readiness_out="${readiness_out//$'\r'/ }"
	readiness_out="${readiness_out//$'\n'/; }"
	_HEADLESS_V2_NOT_READY_REASON="${readiness_out:-V2 runtime not configured}"
	return 1
}

# Resolve the effective headless OpenCode profile (v1|v2) in the caller's shell
# so the cache and once-per-process fallback notice persist across calls.
# - Explicit AIDEVOPS_OPENCODE_PROFILE always wins (explicit v2 fails closed at
#   prelaunch instead of silently falling back to v1).
# - Implicit default v2 checks v2-readiness; when V2 has no usable auth or
#   model, falls back cleanly to v1 with one stderr lifecycle notice.
_headless_resolve_effective_opencode_profile() {
	if [[ -n "${AIDEVOPS_OPENCODE_PROFILE:-}" ]]; then
		case "$AIDEVOPS_OPENCODE_PROFILE" in
		v2) _HEADLESS_EFFECTIVE_OPENCODE_PROFILE="v2" ;;
		*) _HEADLESS_EFFECTIVE_OPENCODE_PROFILE="v1" ;;
		esac
		_HEADLESS_EFFECTIVE_OPENCODE_PROFILE_KEY=""
		return 0
	fi
	local cache_key=""
	cache_key="${HOME:-}|${XDG_CONFIG_HOME:-}|${XDG_DATA_HOME:-}|${AIDEVOPS_AGENTS_DIR:-}|${AIDEVOPS_OPENCODE_V2_ROOT:-}|${AIDEVOPS_OPENCODE_V2_CONFIG:-}|${AIDEVOPS_OPENCODE_V2_CONFIG_HOME:-}|${AIDEVOPS_OPENCODE_V2_CONFIG_DIR:-}|${AIDEVOPS_OPENCODE_V2_DATA_HOME:-}|${AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE:-}|${ANTHROPIC_API_KEY:+1}|${OPENAI_API_KEY:+1}|${OPENROUTER_API_KEY:+1}|${GEMINI_API_KEY:+1}|${GOOGLE_GENERATIVE_AI_API_KEY:+1}|${XAI_API_KEY:+1}|${DEEPSEEK_API_KEY:+1}"
	if [[ -n "$_HEADLESS_EFFECTIVE_OPENCODE_PROFILE" && "$_HEADLESS_EFFECTIVE_OPENCODE_PROFILE_KEY" == "$cache_key" ]]; then
		return 0
	fi
	local requested="v1"
	if declare -F aidevops_opencode_profile_id >/dev/null 2>&1; then
		requested=$(aidevops_opencode_profile_id 2>/dev/null) || requested="v1"
	fi
	local effective="v1"
	_HEADLESS_V2_FALLBACK_REASON=""
	if [[ "$requested" == "v2" ]]; then
		if _headless_v2_readiness_check; then
			effective="v2"
		else
			effective="v1"
			_HEADLESS_V2_FALLBACK_REASON="${_HEADLESS_V2_NOT_READY_REASON:-V2 runtime not configured}"
			printf '[lifecycle] opencode_v2_fallback_to_v1 reason=%s\n' "$_HEADLESS_V2_FALLBACK_REASON" >&2
		fi
	fi
	_HEADLESS_EFFECTIVE_OPENCODE_PROFILE="$effective"
	_HEADLESS_EFFECTIVE_OPENCODE_PROFILE_KEY="$cache_key"
	return 0
}

# Print only "v1" or "v2" on stdout for command-substitution callers.
_headless_effective_opencode_profile() {
	_headless_resolve_effective_opencode_profile
	printf '%s\n' "${_HEADLESS_EFFECTIVE_OPENCODE_PROFILE:-v1}"
	return 0
}

# Fixed allowlist of structured non-secret exit-86 prelaunch/invocation guard
# causes emitted by _invoke_opencode_fail_guard (GH#42428).
_headless_prelaunch_guard_is_known() {
	case "${1:-}" in
	runtime_profile_unconfigured | worker_db_schema_init_failed | v2_launch_dir_unavailable | \
		private_output_filter_unavailable | private_output_filter_failed | private_sandbox_unavailable | \
		model_replay_prewarm_rejected | auth_isolation_storage_failed | auth_isolation_cleanup_failed | \
		public_triage_auth_isolation_failed | public_triage_anthropic_oauth_unsupported | \
		ephemeral_cleanup_failed)
		return 0
		;;
	esac
	return 1
}

# Classify anchored `[WORKER_EXIT_DIAGNOSTICS] prelaunch_guard=<cause> exit_code=86`
# lines emitted by headless-runtime-invoke.sh. Matches only top-level diagnostic
# lines (never JSON-embedded tool output) so metrics and excerpts report the
# exact guard cause instead of local_error / local_runtime_error (GH#42428).
# Args: $1=lowercased output, $2=exit code (optional)
_classify_prelaunch_guard_failure() {
	local lowered="$1"
	local exit_code="${2:-}"
	if [[ -n "$exit_code" ]]; then
		[[ "$exit_code" == "86" ]] || return 1
	else
		grep -Eq '^\[worker_exit_diagnostics\] (prelaunch_guard=[a-z][a-z0-9_]{1,63} )?exit_code=86( |$)' <<<"$lowered" || return 1
	fi
	local guard_line="" guard_cause=""
	guard_line=$(grep -Em1 '^\[worker_exit_diagnostics\] prelaunch_guard=[a-z][a-z0-9_]{1,63} exit_code=86( |$)' <<<"$lowered" || true)
	[[ -n "$guard_line" ]] || return 1
	guard_cause="${guard_line#\[worker_exit_diagnostics\] prelaunch_guard=}"
	guard_cause="${guard_cause%% *}"
	_headless_prelaunch_guard_is_known "$guard_cause" || return 1
	_failure_reason="$guard_cause"
	_failure_runtime_error_type="$guard_cause"
	_failure_classification_source="prelaunch_guard"
	_failure_classification_pattern="$guard_cause"
	printf '%s' "$guard_cause"
	return 0
}
