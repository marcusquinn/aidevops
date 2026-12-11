#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Model Availability Custom Provider Library — Routing-table provider discovery
# =============================================================================
# Discovers and probes custom providers declared in the active/framework
# model-routing-table.json `providers` section (GH#42627) while keeping
# hardcoded built-in providers and undeclared providers unchanged (fail-closed).
#
# Usage: source "${SCRIPT_DIR}/model-availability-custom-lib.sh"
#
# Dependencies:
#   - shared-constants.sh (print_error, print_info, print_success, print_warning)
#   - model-availability-probe-lib.sh (_model_routing_tables,
#     _probe_resolve_and_validate_key, _probe_parse_http_response,
#     _parse_rate_limits, _record_health, _probe_log_and_prune)
#   - model-availability-helper.sh (KNOWN_PROVIDERS, PROBE_TIMEOUT)
#   - curl, jq, awk
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_MODEL_AVAILABILITY_CUSTOM_LIB_LOADED:-}" ]] && return 0
_MODEL_AVAILABILITY_CUSTOM_LIB_LOADED=1

# SCRIPT_DIR fallback -- needed when sourced from a non-standard location
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_custom_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_custom_lib_path" == "${BASH_SOURCE[0]}" ]] && _custom_lib_path="."
	SCRIPT_DIR="$(cd "$_custom_lib_path" && pwd)"
	unset _custom_lib_path
fi
# shellcheck source=./shared-constants.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/shared-constants.sh"

# Built-in provider names retain their dedicated hardcoded handlers and never
# route through the custom routing-table provider fallback.
_is_builtin_provider() {
	local provider="$1"
	case "$provider" in
	anthropic | openai | google | openrouter | groq | deepseek | opencode | zai-coding-plan | opencode-go | local | ollama)
		return 0
		;;
	*)
		return 1
		;;
	esac
}

# Validate provider identifier before querying JSON or writing DB rows.
_is_valid_custom_provider_name() {
	local provider="$1"
	[[ -n "$provider" && "$provider" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]
	return $?
}

# Print the first routing table JSON object for a non-builtin custom provider.
# Precedence matches _model_routing_tables (active custom table, then framework).
# Returns 0 with compact JSON on stdout when declared; 1 otherwise.
_custom_provider_config_json() {
	local provider="$1"
	_is_valid_custom_provider_name "$provider" || return 1
	_is_builtin_provider "$provider" && return 1
	command -v jq >/dev/null 2>&1 || return 1

	local routing_table="" entry=""
	while IFS= read -r routing_table; do
		[[ -r "$routing_table" ]] || continue
		entry=$(jq -c --arg p "$provider" '
			(.providers | objects | .[$p] | objects) // empty
		' "$routing_table" 2>/dev/null || true)
		if [[ -n "$entry" ]]; then
			printf '%s\n' "$entry"
			return 0
		fi
	done < <(_model_routing_tables)

	return 1
}

# Return 0 when provider is a non-builtin provider declared under .providers.
_custom_provider_is_declared() {
	local provider="$1"
	_custom_provider_config_json "$provider" >/dev/null 2>&1
	return $?
}

# Print built-in KNOWN_PROVIDERS followed by unique custom provider names
# declared in the active/framework routing tables (space-separated).
_all_known_providers() {
	local result="$KNOWN_PROVIDERS"
	if ! command -v jq >/dev/null 2>&1; then
		printf '%s\n' "$result"
		return 0
	fi

	local routing_table="" candidate=""
	while IFS= read -r routing_table; do
		[[ -r "$routing_table" ]] || continue
		while IFS= read -r candidate; do
			_is_valid_custom_provider_name "$candidate" || continue
			_is_builtin_provider "$candidate" && continue
			case " ${result} " in
			*" ${candidate} "*) continue ;;
			esac
			result="${result} ${candidate}"
		done < <(jq -r '(.providers | objects | keys[]) // empty' "$routing_table" 2>/dev/null || true)
	done < <(_model_routing_tables)

	printf '%s\n' "$result"
	return 0
}

# Resolve a validated http:// or https:// probe URL from endpoint + probe_path.
# Supports both full chat endpoints (http://localhost:8080/v1/chat/completions +
# /v1/models) and base URLs (http://127.0.0.1:18081/v1 + /v1/models) via
# RFC 3986 origin-relative resolution when probe_path begins with '/'.
# Rejects non-http(s) schemes, whitespace, control characters, and host-override paths.
_custom_provider_resolve_probe_url() {
	local endpoint="$1"
	local probe_path="${2:-}"

	# Validate endpoint scheme and character safety (fail closed).
	if [[ -z "$endpoint" || "$endpoint" == *[[:space:][:cntrl:]]* ]]; then
		return 1
	fi
	if [[ ! "$endpoint" =~ ^https?://[^/[:space:][:cntrl:]]+(/.*)?$ ]]; then
		return 1
	fi

	local resolved="$endpoint"
	if [[ -n "$probe_path" ]]; then
		if [[ "$probe_path" == *[[:space:][:cntrl:]]* || "$probe_path" == *"://"* || "$probe_path" == //* ]]; then
			return 1
		fi
		if [[ "$probe_path" == /* ]]; then
			local scheme="${endpoint%%://*}"
			local rest="${endpoint#*://}"
			local authority="${rest%%/*}"
			authority="${authority%%[?#]*}"
			[[ -n "$authority" ]] || return 1
			resolved="${scheme}://${authority}${probe_path}"
		else
			resolved="${endpoint%/}/${probe_path}"
		fi
	fi

	if [[ ! "$resolved" =~ ^https?://[^/[:space:][:cntrl:]]+(/.*)?$ ]]; then
		return 1
	fi

	printf '%s\n' "$resolved"
	return 0
}

# Print the validated probe URL for a declared custom provider.
_custom_provider_endpoint() {
	local provider="$1"
	local entry=""
	entry=$(_custom_provider_config_json "$provider") || return 1

	local endpoint="" probe_path=""
	endpoint=$(jq -r '(.endpoint | strings) // ""' <<<"$entry" 2>/dev/null || true)
	probe_path=$(jq -r '(.probe_path | strings) // ""' <<<"$entry" 2>/dev/null || true)

	_custom_provider_resolve_probe_url "$endpoint" "$probe_path"
	return $?
}

# Return 0 ONLY when a declared custom provider explicitly sets `"key_env": null`.
# Omitted or malformed key_env stays fail-closed (requires key resolution).
_custom_provider_is_no_key() {
	local provider="$1"
	local entry=""
	entry=$(_custom_provider_config_json "$provider") || return 1
	jq -e 'has("key_env") and (.key_env == null)' <<<"$entry" >/dev/null 2>&1
	return $?
}

# Print key env var name(s) for a declared custom provider.
# Returns 0 with empty string for explicit key_env:null; returns 0 with the
# validated env var list for a string key_env; returns 1 otherwise.
_custom_provider_key_vars() {
	local provider="$1"
	local entry=""
	entry=$(_custom_provider_config_json "$provider") || return 1

	if jq -e 'has("key_env") and (.key_env == null)' <<<"$entry" >/dev/null 2>&1; then
		printf '\n'
		return 0
	fi

	local key_env=""
	key_env=$(jq -r '(.key_env | strings) // ""' <<<"$entry" 2>/dev/null || true)
	if [[ -n "$key_env" && "$key_env" =~ ^[A-Za-z_][A-Za-z0-9_]*(,[A-Za-z_][A-Za-z0-9_]*)*$ ]]; then
		printf '%s\n' "$key_env"
		return 0
	fi

	return 1
}

# Print positive integer probe timeout in seconds (falls back to PROBE_TIMEOUT).
_custom_provider_timeout() {
	local provider="$1"
	local entry="" timeout_val=""
	if entry=$(_custom_provider_config_json "$provider"); then
		timeout_val=$(jq -r '
			if (.probe_timeout_seconds | type) == "number" and (.probe_timeout_seconds == (.probe_timeout_seconds | floor)) and .probe_timeout_seconds > 0 then
				(.probe_timeout_seconds | tostring)
			else
				""
			end
		' <<<"$entry" 2>/dev/null || true)
	fi
	if [[ "$timeout_val" =~ ^[1-9][0-9]*$ ]]; then
		printf '%s\n' "$timeout_val"
	else
		printf '%s\n' "$PROBE_TIMEOUT"
	fi
	return 0
}

# Probe a custom provider declared in the active/framework routing table.
# Uses array-based curl invocation (never eval) and validates http(s) URLs.
# Returns: 0=healthy, 1=unhealthy/unreachable, 2=rate-limited, 3=key-invalid/no-key
_probe_custom_provider() {
	local provider="$1"
	local quiet="${2:-false}"

	local probe_url=""
	if ! probe_url=$(_custom_provider_endpoint "$provider"); then
		_record_health "$provider" "unhealthy" 0 0 "Custom provider endpoint invalid or not configured" 0
		[[ "$quiet" != true ]] && print_warning "$provider: invalid or missing endpoint in routing table"
		return 1
	fi

	local timeout_s=""
	timeout_s=$(_custom_provider_timeout "$provider")

	local -a curl_args=(-s -w '\n%{time_total}\n%{http_code}' --max-time "$timeout_s" -D -)
	local api_key=""
	local use_bearer_auth=0
	if ! _custom_provider_is_no_key "$provider"; then
		local key_exit=0
		api_key=$(_probe_resolve_and_validate_key "$provider" "$quiet") || key_exit=$?
		if [[ "$key_exit" -eq 100 ]]; then
			return 0
		elif [[ "$key_exit" -ne 0 ]]; then
			return "$key_exit"
		fi
		use_bearer_auth=1
	fi

	local response=""
	if [[ "$use_bearer_auth" -eq 1 ]]; then
		response=$(printf 'Authorization: Bearer %s\n' "$api_key" | curl "${curl_args[@]}" -H @- -- "$probe_url" 2>/dev/null) || true
	else
		response=$(curl "${curl_args[@]}" -- "$probe_url" 2>/dev/null) || true
	fi

	local http_code="" without_code="" time_total_s="" payload=""
	http_code="${response##*$'\n'}"
	without_code="${response%$'\n'*}"
	[[ "$without_code" != "$response" ]] || without_code=""
	time_total_s="${without_code##*$'\n'}"
	if [[ "$without_code" == *$'\n'* ]]; then
		payload="${without_code%$'\n'*}"
	fi

	local duration_ms=0
	if [[ -n "$time_total_s" && "$time_total_s" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
		duration_ms=$(awk -v t="$time_total_s" 'BEGIN { printf "%d", t * 1000 }' 2>/dev/null || echo "0")
	fi

	if [[ -z "$http_code" || "$http_code" == "000" ]]; then
		_record_health "$provider" "unreachable" 0 "$duration_ms" "Custom provider not reachable at $probe_url" 0
		_probe_log_and_prune "$provider" "unreachable" 0 "$duration_ms" 0
		[[ "$quiet" != true ]] && print_warning "$provider: server not available at $probe_url (HTTP ${http_code:-none})"
		return 1
	fi

	local normalized_payload="${payload//$'\r'/}"
	local headers="" body=""
	headers=$(awk 'BEGIN{p=1} /^$/{p=0} p{print}' <<<"$normalized_payload")
	body=$(awk 'BEGIN{p=0} p{print} /^$/{p=1}' <<<"$normalized_payload")

	_parse_rate_limits "$provider" "$headers"

	local parsed="" status="" error_msg="" models_count=0 exit_code=1
	local parse_quiet="$quiet"
	[[ "$http_code" == "200" ]] && parse_quiet=true
	parsed=$(_probe_parse_http_response "$provider" "$http_code" "$body" "$parse_quiet")
	status=$(sed -n '1p' <<<"$parsed")
	error_msg=$(sed -n '2p' <<<"$parsed")
	models_count=$(sed -n '3p' <<<"$parsed")
	exit_code=$(sed -n '4p' <<<"$parsed")

	# Support Ollama-style {"models":[...]} responses alongside OpenAI {"data":[...]}.
	if [[ "$http_code" == "200" && "${models_count:-0}" == "0" ]] && command -v jq >/dev/null 2>&1; then
		models_count=$(jq -r '(.data // .models // []) | if type == "array" then length else 0 end' <<<"$body" 2>/dev/null || echo "0")
	fi
	[[ "$models_count" =~ ^[0-9]+$ ]] || models_count=0
	if [[ "$http_code" == "200" && "$quiet" != true ]]; then
		print_success "$provider: healthy (${models_count} models)"
	fi

	local db_http_code=0
	[[ "$http_code" =~ ^[0-9]+$ ]] && db_http_code="$http_code"

	_record_health "$provider" "$status" "$db_http_code" "$duration_ms" "$error_msg" "$models_count"
	_probe_log_and_prune "$provider" "$status" "$db_http_code" "$duration_ms" "$models_count"
	return "$exit_code"
}
