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
_HEADLESS_V2_HELPER_INCOMPATIBLE=0
_HEADLESS_EFFECTIVE_OPENCODE_PROFILE=""
_HEADLESS_EFFECTIVE_OPENCODE_PROFILE_KEY=""
_HEADLESS_OPENCODE_BIN_VERSION=""
_HEADLESS_OPENCODE_BIN_PATH=""
_HEADLESS_RESOLVED_OPENCODE_BIN=""
_HEADLESS_OPENCODE_BIN_MISMATCHED=0

# Locate opencode-runtime-profile.py without overriding caller SCRIPT_DIR.
# Prefer the co-located sibling script so a newer launcher never invokes an
# older deployed helper across CLI/agents version skew (GH#42556).
_headless_opencode_profile_helper_path() {
	if [[ -n "${AIDEVOPS_OPENCODE_PROFILE_HELPER:-}" && -f "${AIDEVOPS_OPENCODE_PROFILE_HELPER}" ]]; then
		printf '%s\n' "$AIDEVOPS_OPENCODE_PROFILE_HELPER"
		return 0
	fi
	if [[ -f "${_HRP_PROFILE_SCRIPT_DIR}/opencode-runtime-profile.py" ]]; then
		printf '%s\n' "${_HRP_PROFILE_SCRIPT_DIR}/opencode-runtime-profile.py"
		return 0
	fi
	local candidate="${AIDEVOPS_AGENTS_DIR:-}/scripts/opencode-runtime-profile.py"
	if [[ -n "${AIDEVOPS_AGENTS_DIR:-}" && -f "$candidate" ]]; then
		printf '%s\n' "$candidate"
		return 0
	fi
	candidate="${HOME}/.aidevops/agents/scripts/opencode-runtime-profile.py"
	if [[ -f "$candidate" ]]; then
		printf '%s\n' "$candidate"
		return 0
	fi
	return 1
}

# Detect usage/CLI-contract or interpreter failures from opencode-runtime-profile.py
# so version skew fails closed instead of falling back to V1 (GH#42556).
_headless_v2_readiness_output_is_helper_error() {
	local text="${1:-}"
	case "$text" in
	*"Usage: opencode-runtime-profile.py"* | *"Traceback (most recent call last)"* | \
		*"SyntaxError:"* | *"ImportError:"* | *"ModuleNotFoundError:"* | \
		*"can't open file"* | *"OpenCode runtime profile document not found"* | \
		*"Unknown OpenCode runtime profile:"* | *"OpenCode V2 readiness helper not found:"*)
		return 0
		;;
	esac
	return 1
}

# Resolve the effective provider allowlist for V2 readiness checks.
# #aidevops:trust-boundary: applies AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST ONLY for
# public triage (role=triage without --private-workload); never widens
# --private-workload, worker, pulse, or model-replay runs.
_headless_v2_effective_provider_allowlist() {
	# shellcheck disable=SC2154 # Caller-scoped role/private_workload locals when invoked inside run/invoke.
	local active_role="${1:-${runtime_role:-${_invoke_role:-${role:-}}}}"
	# shellcheck disable=SC2154
	if [[ -n "${AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST:-}" && "$active_role" == "${HEADLESS_ROLE_TRIAGE:-triage}" ]] &&
		! { declare -F _headless_private_workload_enabled >/dev/null 2>&1 && _headless_private_workload_enabled; } &&
		[[ "${AIDEVOPS_PRIVATE_WORKLOAD:-0}" != "1" && "${private_workload:-0}" != "1" ]]; then
		printf '%s' "$AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST"
		return 0
	fi
	printf '%s' "${AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST:-}"
	return 0
}

# Check whether isolated OpenCode V2 has usable auth using the shared
# opencode-runtime-profile.py v2-readiness --headless helper (GH#42406,
# GH#42428, GH#42535, GH#42556).
# Returns:
#   0 = V2 ready (or helper/python3 unavailable)
#   1 = V2 genuinely unconfigured (safe for implicit V1 fallback)
#   2 = Helper usage/contract error (must fail closed, never fall back to V1)
_headless_v2_readiness_check() {
	_HEADLESS_V2_NOT_READY_REASON=""
	_HEADLESS_V2_HELPER_INCOMPATIBLE=0
	local helper=""
	if ! helper=$(_headless_opencode_profile_helper_path) || ! command -v python3 >/dev/null 2>&1; then
		return 0
	fi
	local effective_allowlist=""
	effective_allowlist=$(_headless_v2_effective_provider_allowlist "${1:-}")
	local readiness_out="" readiness_rc=0
	if [[ -n "$effective_allowlist" ]]; then
		if readiness_out=$(AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="$effective_allowlist" python3 "$helper" v2-readiness --headless 2>&1); then
			return 0
		else
			readiness_rc=$?
		fi
	elif readiness_out=$(python3 "$helper" v2-readiness --headless 2>&1); then
		return 0
	else
		readiness_rc=$?
	fi
	readiness_out="${readiness_out//$'\r'/ }"
	readiness_out="${readiness_out//$'\n'/; }"
	if [[ "$readiness_rc" -ge 2 ]] || _headless_v2_readiness_output_is_helper_error "$readiness_out"; then
		_HEADLESS_V2_HELPER_INCOMPATIBLE=1
		_HEADLESS_V2_NOT_READY_REASON="${readiness_out:-opencode-runtime-profile.py exited ${readiness_rc}}"
		return 2
	fi
	_HEADLESS_V2_NOT_READY_REASON="${readiness_out:-V2 runtime not configured}"
	return 1
}

# Resolve the effective headless OpenCode profile (v1|v2) in the caller's shell
# so the cache and once-per-process fallback notice persist across calls.
# - Explicit AIDEVOPS_OPENCODE_PROFILE always wins (explicit v2 fails closed at
#   prelaunch instead of silently falling back to v1).
# - Implicit default v2 checks v2-readiness --headless; when V2 has no usable
#   auth, falls back cleanly to v1 with one stderr lifecycle notice.
_headless_resolve_effective_opencode_profile() {
	if [[ -n "${_HEADLESS_INVOCATION_PINNED_PROFILE:-}" ]]; then
		case "$_HEADLESS_INVOCATION_PINNED_PROFILE" in
		v2) _HEADLESS_EFFECTIVE_OPENCODE_PROFILE="v2" ;;
		*) _HEADLESS_EFFECTIVE_OPENCODE_PROFILE="v1" ;;
		esac
		return 0
	fi
	if [[ -n "${AIDEVOPS_OPENCODE_PROFILE:-}" ]]; then
		case "$AIDEVOPS_OPENCODE_PROFILE" in
		v2) _HEADLESS_EFFECTIVE_OPENCODE_PROFILE="v2" ;;
		*) _HEADLESS_EFFECTIVE_OPENCODE_PROFILE="v1" ;;
		esac
		_HEADLESS_EFFECTIVE_OPENCODE_PROFILE_KEY=""
		return 0
	fi
	local effective_allowlist=""
	effective_allowlist=$(_headless_v2_effective_provider_allowlist)
	local cache_key=""
	cache_key="${HOME:-}|${XDG_CONFIG_HOME:-}|${XDG_DATA_HOME:-}|${AIDEVOPS_AGENTS_DIR:-}|${AIDEVOPS_OPENCODE_PROFILE_HELPER:-}|${AIDEVOPS_OPENCODE_V2_ROOT:-}|${AIDEVOPS_OPENCODE_V2_CONFIG:-}|${AIDEVOPS_OPENCODE_V2_CONFIG_HOME:-}|${AIDEVOPS_OPENCODE_V2_CONFIG_DIR:-}|${AIDEVOPS_OPENCODE_V2_DATA_HOME:-}|${AIDEVOPS_OPENCODE_V2_STATE_HOME:-}|${AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE:-}|${AIDEVOPS_PROVIDER_ALLOWLIST:-}|${AIDEVOPS_MODEL_ALLOWLIST:-}|${effective_allowlist}|${ANTHROPIC_API_KEY:+1}|${OPENAI_API_KEY:+1}|${OPENROUTER_API_KEY:+1}|${GEMINI_API_KEY:+1}|${GOOGLE_GENERATIVE_AI_API_KEY:+1}|${XAI_API_KEY:+1}|${DEEPSEEK_API_KEY:+1}"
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
		local v2_readiness_rc=0
		_headless_v2_readiness_check || v2_readiness_rc=$?
		if [[ "$v2_readiness_rc" -eq 0 ]]; then
			effective="v2"
		elif [[ "$v2_readiness_rc" -eq 2 ]]; then
			# GH#42556: helper usage/contract skew must never silently downgrade to V1.
			effective="v2"
			printf '[lifecycle] opencode_v2_helper_incompatible reason=%s\n' \
				"${_HEADLESS_V2_NOT_READY_REASON:-runtime_profile_helper_incompatible}" >&2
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

# Check whether an OpenCode binary path positively matches or contradicts a
# runtime profile (GH#42495).
# Returns:
#   0 = executable returns semver matching the profile major (1 for v1, 2 for v2)
#   1 = executable positively contradicts the profile (wrong major or Claude Code)
#   2 = executable exists but version is unknown (preserves minimal test stubs)
#   3 = no executable file to pass to exec (GH#43651)
_headless_opencode_binary_matches_profile() {
	local bin="${1:-}"
	local profile="${2:-v1}"
	local expected_major=1
	[[ "$profile" == "v2" ]] && expected_major=2
	_HEADLESS_OPENCODE_BIN_VERSION=""
	_HEADLESS_OPENCODE_BIN_PATH=""
	if [[ "$bin" != */* ]]; then
		# Shell functions and relative PATH entries are not stable across the
		# sandbox's exec and working-directory change. Probe the file we bind.
		bin=$(type -P -- "$bin" 2>/dev/null) || return 3
		[[ "$bin" == /* ]] || return 3
	fi
	[[ -f "$bin" && -x "$bin" ]] || return 3
	_HEADLESS_OPENCODE_BIN_PATH="$bin"

	local version_output=""
	if declare -F timeout_sec >/dev/null 2>&1; then
		version_output=$(timeout_sec 5 "$bin" --version 2>/dev/null || true)
	else
		version_output=$("$bin" --version 2>/dev/null || true)
	fi
	[[ -n "$version_output" ]] || return 2
	[[ "$version_output" == *"(Claude Code)"* ]] && return 1

	local semantic_version=""
	if [[ "$version_output" =~ ([0-9]+\.[0-9]+\.[0-9]+) ]]; then
		semantic_version="${BASH_REMATCH[1]}"
	else
		return 2
	fi
	_HEADLESS_OPENCODE_BIN_VERSION="$semantic_version"
	local major="${semantic_version%%.*}"
	[[ "$major" =~ ^[0-9]+$ ]] || return 2
	[[ "$major" -eq "$expected_major" ]] || return 1
	return 0
}

# Resolve the OpenCode binary for an effective profile in the caller's shell,
# rejecting an inherited OPENCODE_BIN whose major version or product contradicts
# that profile (GH#42495).
# Args: $1 = effective profile (v1|v2), $2 = inherited OPENCODE_BIN (optional),
#       $3 = "path" to resolve via `command -v` when falling back (optional)
# Sets: _HEADLESS_RESOLVED_OPENCODE_BIN, _HEADLESS_OPENCODE_BIN_MISMATCHED
# Returns: 0 when resolved (or missing bare-name fallback), 1 when the fallback
#          binary on PATH is confirmed incompatible with $profile.
_headless_resolve_profile_opencode_bin() {
	local profile="${1:-v1}"
	local inherited_bin="${2:-}"
	local resolve_mode="${3:-name}"
	local expected_bin=""
	_HEADLESS_RESOLVED_OPENCODE_BIN=""
	_HEADLESS_OPENCODE_BIN_MISMATCHED=0
	if declare -F aidevops_opencode_profile_value >/dev/null 2>&1; then
		expected_bin=$(aidevops_opencode_profile_value binary "$profile" 2>/dev/null) || expected_bin=""
	fi
	if [[ -z "$expected_bin" ]]; then
		if [[ "$profile" == "v2" ]]; then
			expected_bin="opencode2"
		else
			expected_bin="opencode"
		fi
	fi
	if [[ -n "$inherited_bin" ]]; then
		local match_rc=0
		_headless_opencode_binary_matches_profile "$inherited_bin" "$profile" || match_rc=$?
		if [[ "$match_rc" -ne 1 ]]; then
			_HEADLESS_RESOLVED_OPENCODE_BIN="$inherited_bin"
			return 0
		fi
		_HEADLESS_OPENCODE_BIN_MISMATCHED=1
		printf '[lifecycle] opencode_bin_profile_mismatch inherited=%s version=%s profile=%s fallback=%s\n' \
			"$inherited_bin" "${_HEADLESS_OPENCODE_BIN_VERSION:-unknown}" "$profile" "$expected_bin" >&2
	fi
	local resolved=""
	resolved=$(command -v "$expected_bin" 2>/dev/null || true)
	if [[ -n "$resolved" ]]; then
		local resolved_rc=0
		_headless_opencode_binary_matches_profile "$resolved" "$profile" || resolved_rc=$?
		if [[ "$resolved_rc" -eq 1 ]]; then
			# GH#43206: when V1 is retired, `opencode` execs `opencode2` and
			# legacy V1 lives at `opencode1`; fall back to `opencode1` for v1.
			if [[ "$profile" == "v1" ]]; then
				local v1_alt=""
				v1_alt=$(command -v opencode1 2>/dev/null || true)
				if [[ -z "$v1_alt" && -x "${HOME}/.local/bin/opencode1" ]]; then
					v1_alt="${HOME}/.local/bin/opencode1"
				fi
				if [[ -n "$v1_alt" ]] && _headless_opencode_binary_matches_profile "$v1_alt" "v1"; then
					_HEADLESS_RESOLVED_OPENCODE_BIN=$([[ "$resolve_mode" == "path" ]] && printf '%s' "$v1_alt" || printf 'opencode1')
					return 0
				fi
			fi
			_HEADLESS_OPENCODE_BIN_MISMATCHED=1
			printf '[lifecycle] opencode_bin_expected_mismatch expected=%s resolved=%s version=%s profile=%s\n' \
				"$expected_bin" "$resolved" "${_HEADLESS_OPENCODE_BIN_VERSION:-unknown}" "$profile" >&2
			return 1
		fi
		if [[ "$resolve_mode" == "path" ]]; then
			_HEADLESS_RESOLVED_OPENCODE_BIN="$resolved"
			return 0
		fi
	fi
	_HEADLESS_RESOLVED_OPENCODE_BIN="$expected_bin"
	return 0
}

# After pin enforcement, recover a mismatched binary (GH#42495) or a default
# name missing from a detached manager's PATH (GH#43651). Never replace an
# absent explicit selection with a different install.
_headless_heal_opencode_binary_for_profile() {
	_headless_resolve_effective_opencode_profile
	local effective_profile="${_HEADLESS_EFFECTIVE_OPENCODE_PROFILE:-v1}"
	local expected_bin="opencode"
	[[ "$effective_profile" == "v2" ]] && expected_bin="opencode2"
	local current_bin="${HEADLESS_OPENCODE_BIN:-${OPENCODE_BIN_DEFAULT:-$expected_bin}}"
	local match_rc=0
	_headless_opencode_binary_matches_profile "$current_bin" "$effective_profile" || match_rc=$?
	if [[ "$match_rc" == 0 || "$match_rc" == 2 ]]; then
		HEADLESS_OPENCODE_BIN="$_HEADLESS_OPENCODE_BIN_PATH"
		return 0
	fi

	local wrong_version="${_HEADLESS_OPENCODE_BIN_VERSION:-unknown}"
	local alt_bin=""
	if [[ "$match_rc" == 1 || "$current_bin" == "$expected_bin" ]] &&
		declare -F _find_alternative_opencode_binary >/dev/null 2>&1 &&
		alt_bin=$(_find_alternative_opencode_binary) && [[ "$alt_bin" == /* && -f "$alt_bin" && -x "$alt_bin" ]]; then
		printf '[lifecycle] opencode_bin_healed from=%s version=%s to=%s profile=%s\n' \
			"$current_bin" "$wrong_version" "$alt_bin" "$effective_profile" >&2
		HEADLESS_OPENCODE_BIN="$alt_bin"
		export OPENCODE_BIN="$alt_bin"
		return 0
	fi
	if [[ "$match_rc" == 3 ]]; then
		printf '[lifecycle] opencode_bin_unavailable profile=%s: check the selected executable and profile installation\n' "$effective_profile" >&2
	fi
	rm -f "${STATE_DIR:-${HOME}/.aidevops/.agent-workspace/headless-runtime}/canary-last-pass" 2>/dev/null || true
	return 1
}

# Fixed allowlist of structured non-secret exit-86 prelaunch/invocation guard
# causes emitted by _invoke_opencode_fail_guard (GH#42428, GH#42495).
_headless_prelaunch_guard_is_known() {
	case "${1:-}" in
	runtime_profile_unconfigured | runtime_profile_helper_incompatible | runtime_binary_profile_mismatch | \
		runtime_config_invalid | worker_db_schema_init_failed | \
		v2_launch_dir_unavailable | private_output_filter_unavailable | private_output_filter_failed | \
		private_sandbox_unavailable | model_replay_prewarm_rejected | auth_isolation_storage_failed | \
		auth_isolation_cleanup_failed | public_triage_auth_isolation_failed | \
		public_triage_anthropic_oauth_unsupported | ephemeral_cleanup_failed)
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

# Classify deterministic top-level runtime CLI flag/option rejections (GH#42495).
# Matches only anchored top-level CLI stderr lines (never JSON-embedded tool
# output) with non-zero exit evidence when available so binary/flag skew is
# classified as runtime_cli_flag_error instead of opaque default_local.
# Args: $1=lowercased output, $2=exit code (optional)
_classify_runtime_cli_flag_failure() {
	local lowered="$1"
	local exit_code="${2:-}"
	if [[ -n "$exit_code" ]]; then
		[[ "$exit_code" =~ ^[1-9][0-9]*$ ]] || return 1
	fi
	local matched_pattern=""
	local opencode_flag_re='^[[:space:]]*unrecognized flag:[[:space:]]+-+[a-z0-9][a-z0-9_-]*[[:space:]]+in command opencode([[:space:]]|$)'
	local unknown_opt_re='^[[:space:]]*error:[[:space:]]+unknown option[[:space:]]+['"'"'"]-+[a-z0-9][a-z0-9_-]*['"'"'"]'
	if grep -Eq "$opencode_flag_re" <<<"$lowered"; then
		matched_pattern="opencode_unrecognized_flag"
	elif grep -Eq "$unknown_opt_re" <<<"$lowered"; then
		matched_pattern="cli_unknown_option"
	elif grep -Eq '^[[:space:]]*unknown arguments?:[[:space:]]+' <<<"$lowered" &&
		grep -Eq '^(opencode run|positionals:|options:)' <<<"$lowered"; then
		matched_pattern="opencode_unknown_argument"
	elif grep -Eq '^opencode run \[message\.\.\]([[:space:]]|$)' <<<"$lowered" &&
		grep -Eq '^options:[[:space:]]*$' <<<"$lowered" &&
		grep -Eq '^[[:space:]]+--log-level([[:space:]]|$)' <<<"$lowered" &&
		! grep -Eq '^\{[[:space:]]*"type"[[:space:]]*:' <<<"$lowered"; then
		matched_pattern="opencode_cli_usage_exit"
	else
		return 1
	fi
	# shellcheck disable=SC2034 # Caller-scoped classification fields read by classify_failure_reason callers.
	_failure_reason="local_error"
	# shellcheck disable=SC2034
	_failure_runtime_error_type="runtime_cli_flag_error"
	# shellcheck disable=SC2034
	_failure_classification_source="local_runtime"
	# shellcheck disable=SC2034
	_failure_classification_pattern="$matched_pattern"
	printf '%s' "local_error"
	return 0
}
