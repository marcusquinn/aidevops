#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# ai-research-helper.sh — Lightweight multi-provider API wrapper for AI judgments
# Provides cheap simple-tier AI calls for threshold decisions, classification,
# and short-form reasoning tasks.
#
# Part of the Intelligence Over Determinism principle: use AI judgment where
# fixed thresholds would fail on outliers.
#
# Usage:
#   ai-research-helper.sh --prompt "Is this conversation idle?" [--provider auto|anthropic|opencode] [--model simple|standard|thinking] [--max-tokens 100]
#   echo "prompt text" | ai-research-helper.sh --stdin [--provider opencode] [--model simple]
#
# Environment:
#   AIDEVOPS_AI_RESEARCH_PROVIDER — auto (default), anthropic, or opencode
#   AIDEVOPS_AI_RESEARCH_OPENCODE_MODEL — OpenCode model for default runtime path
#   ANTHROPIC_API_KEY — env, gopass, credentials.sh, or OAuth pool
#
# Exit codes: 0=success (response on stdout), 1=error, 2=no usable provider credentials

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
# shellcheck source=shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"
# shellcheck source=vault-data-policy-helper.sh
source "${SCRIPT_DIR}/vault-data-policy-helper.sh"
# Reuse the runtime's static/OpenCode auth and pool-health checks without loading
# the headless launcher (which initializes signing and worker state).
# shellcheck source=headless-runtime-provider.sh
source "${SCRIPT_DIR}/headless-runtime-provider.sh"
# shellcheck source=headless-runtime-profile.sh
source "${SCRIPT_DIR}/headless-runtime-profile.sh"

set -euo pipefail

# Track explicit caller overrides before profile-aware OpenCode defaults run.
_AI_RESEARCH_EXPLICIT_AUTH_FILE=""
[[ -n "${OPENCODE_AUTH_FILE:-}" ]] && _AI_RESEARCH_EXPLICIT_AUTH_FILE="$OPENCODE_AUTH_FILE"
_AI_RESEARCH_EXPLICIT_BIN_DEFAULT=""
[[ -n "${OPENCODE_BIN_DEFAULT:-}" ]] && _AI_RESEARCH_EXPLICIT_BIN_DEFAULT="$OPENCODE_BIN_DEFAULT"
_AI_RESEARCH_OPENCODE_PROFILE="v1"
_AI_RESEARCH_OPENCODE_BIN=""

_ai_research_auth_file_for_profile() {
	local profile="${1:-v1}"
	if [[ "$profile" == "v2" ]]; then
		local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
		local v2_data="${AIDEVOPS_OPENCODE_V2_DATA_HOME:-${v2_root}/data}"
		printf '%s/opencode/auth.json\n' "$v2_data"
		return 0
	fi
	printf '%s/opencode/auth.json\n' "${XDG_DATA_HOME:-${HOME}/.local/share}"
	return 0
}

# Resolve effective OpenCode profile, binary, and auth file (GH#43294).
# Honors explicit AIDEVOPS_OPENCODE_PROFILE and OPENCODE_BIN overrides; falls
# back cleanly from implicit default V2 to V1 when V2 is unconfigured or its
# binary is not installed on PATH.
_ai_research_resolve_opencode_runtime() {
	local profile="" bin_rc=0 candidate=""
	_headless_resolve_effective_opencode_profile
	profile="${_HEADLESS_EFFECTIVE_OPENCODE_PROFILE:-v1}"
	_headless_resolve_profile_opencode_bin "$profile" "${OPENCODE_BIN:-}" "path" || bin_rc=$?
	candidate="${_HEADLESS_RESOLVED_OPENCODE_BIN:-}"
	if [[ "$bin_rc" -ne 0 ]] || ! command -v "$candidate" &>/dev/null; then
		candidate=""
		if [[ "$profile" == "v2" && -z "${AIDEVOPS_OPENCODE_PROFILE:-}" ]]; then
			bin_rc=0
			_headless_resolve_profile_opencode_bin "v1" "${OPENCODE_BIN:-}" "path" || bin_rc=$?
			if [[ "$bin_rc" -eq 0 ]] && command -v "${_HEADLESS_RESOLVED_OPENCODE_BIN:-}" &>/dev/null; then
				profile="v1"
				candidate="$_HEADLESS_RESOLVED_OPENCODE_BIN"
			fi
		fi
	fi
	_AI_RESEARCH_OPENCODE_PROFILE="$profile"
	_AI_RESEARCH_OPENCODE_BIN="$candidate"
	if [[ -z "$_AI_RESEARCH_EXPLICIT_AUTH_FILE" ]]; then
		OPENCODE_AUTH_FILE="$(_ai_research_auth_file_for_profile "$profile")"
	else
		OPENCODE_AUTH_FILE="$_AI_RESEARCH_EXPLICIT_AUTH_FILE"
	fi
	if [[ -z "$_AI_RESEARCH_EXPLICIT_BIN_DEFAULT" ]]; then
		if [[ -n "$candidate" ]]; then
			OPENCODE_BIN_DEFAULT="$candidate"
		elif [[ "$profile" == "v2" ]]; then
			OPENCODE_BIN_DEFAULT="opencode2"
		else
			OPENCODE_BIN_DEFAULT="opencode"
		fi
	else
		OPENCODE_BIN_DEFAULT="$_AI_RESEARCH_EXPLICIT_BIN_DEFAULT"
	fi
	[[ -n "$candidate" ]]
	return $?
}

# Provider helpers expect these runtime constants; default them when the
# headless launcher is not loaded (nounset-safe).
OPENCODE_AUTH_FILE="${OPENCODE_AUTH_FILE:-${HOME}/.local/share/opencode/auth.json}"
OPENCODE_BIN_DEFAULT="${OPENCODE_BIN_DEFAULT:-${OPENCODE_BIN:-opencode}}"
_ai_research_resolve_opencode_runtime 2>/dev/null || true

LOG_PREFIX="AI-RESEARCH"
HAIKU_MODEL_ID="claude-haiku-5-5"
TEXT_BLOCK_TYPE="text"

resolve_model_id() {
	local name="${1:-simple}"
	case "$name" in
	simple) echo "$HAIKU_MODEL_ID" ;;
	standard) echo "claude-sonnet-5-5" ;;
	thinking) echo "claude-opus-4-6" ;;
	anthropic/*) echo "${name#anthropic/}" ;;
	*) echo "$HAIKU_MODEL_ID" ;;
	esac
	return 0
}

resolve_opencode_model_id() {
	local name="${1:-simple}"
	case "$name" in
	simple | standard | thinking) model_tier_candidate_for_provider "$name" openai || return 1 ;;
	local) echo "openai/gpt-5.4-mini" ;;
	openai/* | anthropic/* | google/*) echo "$name" ;;
	*) echo "$name" ;;
	esac
	return 0
}

resolve_opencode_variant() {
	local name="${1:-simple}"
	local model="${2:-}"
	[[ -n "$model" ]] || model=$(resolve_opencode_model_id "$name") || return 1
	case "$name" in
	simple | standard | thinking) model_tier_variant "$name" "$model" || true ;;
	*) echo "" ;;
	esac
	return 0
}

research_auth_backoff_active() {
	local provider="$1"
	local model="$2"
	local backoffs="${3:-}"
	local key="" reason="" retry_after="" updated_at="" stored_sig="" current_sig="" now=""
	if [[ $# -lt 3 ]]; then
		backoffs=$("${SCRIPT_DIR}/headless-runtime-helper.sh" backoff status 2>/dev/null) || backoffs=""
	fi
	now=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
	while IFS='|' read -r key reason retry_after updated_at stored_sig; do
		if [[ ( "$key" == "$provider" || "$key" == "$model" ) && "$reason" == "auth_error" ]] &&
			[[ -z "$retry_after" || "$retry_after" > "$now" ]]; then
			# Credentials changed since the backoff was recorded: treat as recovered.
			if [[ -n "$stored_sig" ]]; then
				current_sig=$(get_auth_signature "$provider" 2>/dev/null) || current_sig=""
				if [[ -n "$current_sig" && "$current_sig" != "$stored_sig" ]]; then
					continue
				fi
			fi
			return 0
		fi
	done <<<"$backoffs"
	return 1
}

# Auto tiers follow routing-table order, but only among usable providers.
# Explicit models/overrides retain their requested identity; explicit runtime
# providers continue to use resolve_opencode_model_id without auto selection.
resolve_auto_opencode_model_id() {
	local name="${1:-simple}"
	if [[ -n "${AIDEVOPS_AI_RESEARCH_OPENCODE_MODEL:-}" ]]; then
		printf '%s\n' "$AIDEVOPS_AI_RESEARCH_OPENCODE_MODEL"
		return 0
	fi
	case "$name" in
	simple | standard | thinking) ;;
	*) resolve_opencode_model_id "$name"; return $? ;;
	esac
	local backoffs="" candidate="" provider=""
	backoffs=$("${SCRIPT_DIR}/headless-runtime-helper.sh" backoff status 2>/dev/null) || backoffs=""
	while IFS= read -r candidate; do
		provider="${candidate%%/*}"
		research_auth_backoff_active "$provider" "$candidate" "$backoffs" && continue
		provider_oauth_pool_available "$provider" || continue
		if provider_auth_available "$provider" || resolve_oauth_pool_token "$provider" >/dev/null; then
			model_tier_candidate_for_provider "$name" "$provider"
			return $?
		fi
	done < <(model_tier_candidates "$name")
	return 1
}

provider_key_var() {
	local provider="$1"
	case "$provider" in
	anthropic) printf 'ANTHROPIC_API_KEY\n' ;;
	*) return 1 ;;
	esac
	return 0
}

provider_gopass_secret() {
	local provider="$1"
	case "$provider" in
	anthropic) printf 'aidevops/anthropic-api-key\n' ;;
	*) return 1 ;;
	esac
	return 0
}

now_ms() {
	local value
	value=$(date +%s%3N 2>/dev/null) || value="0"
	[[ "$value" =~ ^[0-9]+$ ]] || value="0"
	if [[ "${#value}" -lt 10 ]]; then
		value=$(($(date +%s) * 1000))
	fi
	printf '%s\n' "$value"
	return 0
}

resolve_oauth_pool_token() {
	local provider="${1:-anthropic}"
	local pool_file="${AIDEVOPS_OAUTH_POOL_FILE:-${HOME}/.aidevops/oauth-pool.json}"
	if [[ "${_AI_RESEARCH_OPENCODE_PROFILE:-v1}" == "v2" && -n "${AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE:-}" ]]; then
		pool_file="$AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE"
	fi
	[[ -f "$pool_file" ]] || return 1
	command -v jq &>/dev/null || return 1

	local current_ms
	current_ms=$(now_ms)

	local token
	token=$(jq -r --arg provider "$provider" --argjson now "$current_ms" '
		(.[$provider] // [])
		| map(select(
			(.access // "") != ""
			and ((.status // "") == "active" or (.status // "") == "idle")
			and ((.expires // 0) > $now)
			and ((.cooldownUntil // 0) <= $now)
		))
		| .[0].access // ""
	' "$pool_file" 2>/dev/null) || return 1

	[[ -n "$token" ]] || return 1
	printf '%s\n' "$token"
	return 0
}

_AI_RESEARCH_CREDENTIAL_KIND=""
_AI_RESEARCH_CREDENTIAL_VALUE=""
_AI_RESEARCH_CREDENTIAL_KIND_API_KEY="api-key"

resolve_provider_credential_typed() {
	local provider="${1:-anthropic}"
	local key_var=""
	local secret_path=""
	local credential=""
	local oauth_token=""
	_AI_RESEARCH_CREDENTIAL_KIND=""
	_AI_RESEARCH_CREDENTIAL_VALUE=""
	key_var=$(provider_key_var "$provider") || return 1

	if [[ -n "${!key_var:-}" ]]; then
		_AI_RESEARCH_CREDENTIAL_KIND="$_AI_RESEARCH_CREDENTIAL_KIND_API_KEY"
		_AI_RESEARCH_CREDENTIAL_VALUE="${!key_var}"
		return 0
	fi

	if command -v gopass &>/dev/null; then
		secret_path=$(provider_gopass_secret "$provider") || secret_path=""
		if [[ -n "$secret_path" ]]; then
			credential=$(gopass show -o "$secret_path" 2>/dev/null) || true
			if [[ -n "$credential" ]]; then
				_AI_RESEARCH_CREDENTIAL_KIND="$_AI_RESEARCH_CREDENTIAL_KIND_API_KEY"
				_AI_RESEARCH_CREDENTIAL_VALUE="$credential"
				return 0
			fi
		fi
	fi

	local creds_file="${HOME}/.config/aidevops/credentials.sh"
	if [[ -f "$creds_file" ]]; then
		credential=$(grep -E "^${key_var}=" "$creds_file" 2>/dev/null | cut -d= -f2- | tr -d "'\"" || true)
		if [[ -n "$credential" ]]; then
			_AI_RESEARCH_CREDENTIAL_KIND="$_AI_RESEARCH_CREDENTIAL_KIND_API_KEY"
			_AI_RESEARCH_CREDENTIAL_VALUE="$credential"
			return 0
		fi
	fi

	if oauth_token=$(resolve_oauth_pool_token "$provider"); then
		_AI_RESEARCH_CREDENTIAL_KIND="oauth-pool"
		_AI_RESEARCH_CREDENTIAL_VALUE="$oauth_token"
		return 0
	fi

	return 1
}

resolve_provider_credential() {
	local provider="${1:-anthropic}"
	local credential_value=""
	resolve_provider_credential_typed "$provider" || return 1
	credential_value="$_AI_RESEARCH_CREDENTIAL_VALUE"
	_AI_RESEARCH_CREDENTIAL_KIND=""
	_AI_RESEARCH_CREDENTIAL_VALUE=""
	printf '%s\n' "$credential_value"
	return 0
}

# Backwards-compatible Anthropic resolver used by existing sourced tests/callers.
resolve_api_key() {
	local provider="${1:-anthropic}"
	resolve_provider_credential "$provider"
	return $?
}

json_payload() {
	local provider="$1"
	if [[ "$provider" != "anthropic" ]]; then
		return 1
	fi
	local prompt="$2"
	local model_id="$3"
	local max_tokens="$4"
	HAIKU_MODEL_ID="$HAIKU_MODEL_ID" PROVIDER="$provider" PROMPT_TEXT="$prompt" MODEL_ID="$model_id" MAX_TOKENS="$max_tokens" python3 - <<'PY'
import json, os
provider = os.environ["PROVIDER"]
prompt = os.environ["PROMPT_TEXT"]
model = os.environ["MODEL_ID"]
max_tokens = int(os.environ["MAX_TOKENS"])
payload = {
    "model": model,
    "max_tokens": max_tokens,
    "messages": [{"role": "user", "content": prompt}],
}
# Haiku 5.5 uses adaptive thinking by default and thinking tokens count toward
# max_tokens. This helper runs short classifications, so use effort "low"
# (an intentional exception to the "medium" background floor) and keep a
# 1024 token floor so thinking cannot consume the whole budget.
# Never send temperature/top_p/top_k or assistant prefill: they return 400.
if model.startswith(os.environ["HAIKU_MODEL_ID"]):
    payload["output_config"] = {"effort": "low"}
    payload["max_tokens"] = max(max_tokens, 1024)
print(json.dumps(payload))
PY
	return $?
}

extract_anthropic_text() {
	local response="$1"
	if command -v jq &>/dev/null; then
		printf '%s' "$response" | jq -r --arg t "$TEXT_BLOCK_TYPE" '[.content[]? | select(.type == $t) | .text] | first // empty' 2>/dev/null
		return $?
	fi
	printf '%s' "$response" | python3 -c 'import sys,json; t=sys.argv[1]; data=json.load(sys.stdin); print(next(b[t] for b in data["content"] if t in b))' "$TEXT_BLOCK_TYPE" 2>/dev/null
	return $?
}

extract_error_message() {
	local response="$1"
	if command -v jq &>/dev/null; then
		printf '%s' "$response" | jq -r '.error.message // empty' 2>/dev/null || true
	else
		printf ''
	fi
	return 0
}

strip_ansi() {
	python3 -c 'import re,sys; print(re.sub(r"\x1b\[[0-9;?]*[ -/]*[@-~]", "", sys.stdin.read()), end="")'
	return $?
}

extract_opencode_text() {
	local raw_output="$1"
	printf '%s' "$raw_output" | strip_ansi | python3 -c '
import json, sys
lines = [line.strip() for line in sys.stdin.read().splitlines()]
json_texts = []
filtered = []
text_key = "text"
for line in lines:
    if not line:
        continue
    try:
        event = json.loads(line)
        part = event.get("part") or {}
        if part.get("type") == text_key and part.get(text_key):
            json_texts.append(str(part[text_key]).strip())
        continue
    except Exception:
        pass
    if line.startswith("> "):
        continue
    if line.startswith("!") and "agent" in line and "Falling back" in line:
        continue
    filtered.append(line)
if json_texts:
    print(json_texts[-1])
elif filtered:
    print(filtered[-1])
'
	return $?
}

# Print the provider error from `opencode run --format json` output on one line.
# Precedence: last JSON error event message, last plain line mentioning an
# error, then the last plain line.
extract_opencode_error() {
	local raw_output="$1"
	printf '%s' "$raw_output" | strip_ansi | python3 -c '
import json, sys
error_key = "error"
error_detail = ""
plain_error = ""
plain_detail = ""
for line in sys.stdin.read().splitlines():
    line = line.strip()
    if not line or line.startswith("> "):
        continue
    try:
        event = json.loads(line)
    except Exception:
        event = None
    if isinstance(event, dict):
        if event.get("type") == error_key:
            error = event.get(error_key)
            detail = ""
            if isinstance(error, dict):
                data = error.get("data") if isinstance(error.get("data"), dict) else {}
                detail = data.get("message") or error.get("message") or error.get("name") or ""
            elif error:
                detail = error
            if detail:
                error_detail = str(detail)
        continue
    plain_detail = line
    if error_key in line.lower():
        plain_error = line
print(" ".join((error_detail or plain_error or plain_detail).split()))
'
	return $?
}

# Log an OpenCode failure with the resolved model and a bounded,
# credential-scrubbed provider error so stderr consumers can attribute it.
_log_opencode_failure() {
	local summary="$1"
	local model_id="$2"
	local raw_output="$3"
	local detail=""
	detail=$(extract_opencode_error "$raw_output" 2>/dev/null) || detail=""
	detail=$(scrub_credentials "$detail")
	detail="${detail:0:120}"
	if [[ -n "$detail" ]]; then
		log_error "${summary} (model=${model_id}): ${detail}"
	else
		log_error "${summary} (model=${model_id})"
	fi
	return 0
}

# Only credential failures authorize auto's one direct-API retry. In particular,
# vault denials, timeouts, rate limits and general runtime errors do not.
opencode_auth_failure() {
	local raw_output="$1"
	local detail=""
	detail=$(extract_opencode_error "$raw_output" | tr '[:upper:]' '[:lower:]') || return 1
	case "$detail" in
	*"api key is missing"* | *"missing api key"* | *"no api key"* | *"invalid api key"* | *"invalid x-api-key"* | *"authenticationerror"* | *"authentication_error"* | *"unauthorized"* | *"invalid access token"* | *"token expired"* | *"token has expired"* | *"providerautherror"*) return 0 ;;
	esac
	return 1
}

call_anthropic() {
	local prompt="$1"
	local model_name="${2:-simple}"
	local max_tokens="${3:-150}"

	local credential_kind=""
	local credential_value=""
	local -a auth_headers=()
	# GH#34125: direct API egress bypasses the plugin's chat.params gate.
	vault_runtime_policy_check "anthropic/$(resolve_model_id "$model_name")" || return 1
	if ! resolve_provider_credential_typed anthropic; then
		log_error "No Anthropic API key found (env, gopass, credentials.sh, or OAuth pool)"
		return 2
	fi
	credential_kind="$_AI_RESEARCH_CREDENTIAL_KIND"
	credential_value="$_AI_RESEARCH_CREDENTIAL_VALUE"
	_AI_RESEARCH_CREDENTIAL_KIND=""
	_AI_RESEARCH_CREDENTIAL_VALUE=""
	case "$credential_kind" in
	"$_AI_RESEARCH_CREDENTIAL_KIND_API_KEY") auth_headers=(-H "x-api-key: ${credential_value}") ;;
	oauth-pool)
		auth_headers=(-H "Authorization: Bearer ${credential_value}" -H "anthropic-beta: oauth-2025-04-20")
		;;
	*)
		log_error "Unsupported Anthropic credential kind"
		return 2
		;;
	esac

	local model_id payload response text
	model_id=$(resolve_model_id "$model_name")
	payload=$(json_payload anthropic "$prompt" "$model_id" "$max_tokens") || return 1
	response=$(curl -sS --max-time 30 \
		"${auth_headers[@]}" \
		-H "anthropic-version: 2023-06-01" \
		-H "${CONTENT_TYPE_JSON}" \
		-d "$payload" \
		"https://api.anthropic.com/v1/messages" 2>/dev/null) || {
		log_error "Anthropic API call failed"
		return 1
	}

	text=$(extract_anthropic_text "$response") || text=""
	if [[ -z "$text" ]]; then
		local error_msg
		error_msg=$(extract_error_message "$response")
		[[ -n "$error_msg" ]] && log_error "Anthropic API error: $error_msg" || log_error "Empty response from Anthropic API"
		return 1
	fi

	printf '%s\n' "$text"
	return 0
}

call_opencode() {
	local prompt="$1"
	local model_name="${2:-simple}"
	local max_tokens="${3:-150}"
	: "$max_tokens"

	if ! _ai_research_resolve_opencode_runtime; then
		log_error "OpenCode CLI not found for AI research runtime provider (profile=${_AI_RESEARCH_OPENCODE_PROFILE:-v1})"
		return 2
	fi
	local opencode_bin="$_AI_RESEARCH_OPENCODE_BIN"
	local effective_profile="$_AI_RESEARCH_OPENCODE_PROFILE"

	local model_id variant_id raw text timeout_cmd wrapped_prompt
	local -a variant_args=()
	local run_dir="${AIDEVOPS_AI_RESEARCH_OPENCODE_DIR:-/tmp/opencode}"
	model_id="${AIDEVOPS_AI_RESEARCH_OPENCODE_MODEL:-}"
	if [[ -z "$model_id" ]]; then
		model_id=$(resolve_opencode_model_id "$model_name") || return 2
	fi
	# GH#34125: deny before spawning; the nested plugin gate is defence in depth.
	vault_runtime_policy_check "$model_id" || return 1
	variant_id=$(resolve_opencode_variant "$model_name" "$model_id")
	if [[ -n "$variant_id" ]]; then
		variant_args=(--variant "$variant_id")
	fi
	timeout_cmd=""
	if command -v timeout &>/dev/null; then
		timeout_cmd="timeout 90"
	elif command -v gtimeout &>/dev/null; then
		timeout_cmd="gtimeout 90"
	fi
	mkdir -p "$run_dir" 2>/dev/null || run_dir="/tmp"
	wrapped_prompt="You are a non-interactive AI research helper. Do not use tools. Do not ask follow-up questions. Do not greet. Return only the requested answer text, with no preamble or markdown. Task:\n${prompt}"

	# GH#43832: correlate a *new* root without trusting mixed provider output
	# or using --session (which could resume an existing conversation).
	local title="" run_rc=0 archive_helper="${SCRIPT_DIR}/opencode_archive_research.py"
	if [[ "$effective_profile" == v2 && "${AIDEVOPS_HEADLESS_ARCHIVE_ON_COMPLETE:-}" != 0 && -f "$archive_helper" ]]; then
		title=$(python3 -EsB "$archive_helper" prepare 2>/dev/null) || title=""
		[[ -z "$title" ]] || variant_args+=(--title "$title")
	fi
	# shellcheck disable=SC2086 # optional, fixed timeout command and 90s argument
	raw=$(cd "$run_dir" && AIDEVOPS_HEADLESS=1 AIDEVOPS_OPENCODE_PROFILE="$effective_profile" $timeout_cmd "$opencode_bin" run --format json -m "$model_id" "${variant_args[@]}" "$wrapped_prompt" 2>&1) || run_rc=$?
	if [[ -n "$title" && "$run_rc" -lt 124 ]]; then
		python3 -EsB "$archive_helper" finish "$title" "$run_dir" >/dev/null 2>&1 || true
	fi
	if [[ "$run_rc" -ne 0 ]]; then
		_log_opencode_failure "OpenCode AI research call failed" "$model_id" "$raw"
		opencode_auth_failure "$raw" && return 2
		return 1
	fi

	text=$(extract_opencode_text "$raw") || text=""
	if [[ -z "$text" ]]; then
		_log_opencode_failure "Empty response from OpenCode AI research provider" "$model_id" "$raw"
		opencode_auth_failure "$raw" && return 2
		return 1
	fi

	printf '%s\n' "$text"
	return 0
}

call_ai() {
	local provider="$1"
	local prompt="$2"
	local model="$3"
	local max_tokens="$4"

	case "$provider" in
	anthropic)
		call_anthropic "$prompt" "$model" "$max_tokens"
		return $?
		;;
	opencode | openai)
		call_opencode "$prompt" "$model" "$max_tokens"
		return $?
		;;
	auto)
		if _ai_research_resolve_opencode_runtime; then
			local auto_model="" rc=0
			if auto_model=$(resolve_auto_opencode_model_id "$model"); then
				AIDEVOPS_AI_RESEARCH_OPENCODE_MODEL="$auto_model" call_opencode "$prompt" "$model" "$max_tokens" || rc=$?
				[[ "$rc" -eq 0 ]] && return 0
				[[ "$rc" -eq 2 ]] || return "$rc"
			fi
		fi
		if research_auth_backoff_active anthropic "anthropic/$(resolve_model_id "$model")"; then
			log_error "Anthropic research fallback is in auth-error backoff"
			return 2
		fi
		call_anthropic "$prompt" "$model" "$max_tokens"
		return $?
		;;
	*)
		log_error "Unsupported provider: $provider"
		return 1
		;;
	esac
}

main() {
	local prompt=""
	local model="simple"
	local max_tokens="150"
	local provider="${AIDEVOPS_AI_RESEARCH_PROVIDER:-auto}"
	local use_stdin=false

	while [[ $# -gt 0 ]]; do
		local arg="$1"
		local value="${2:-}"
		case "$arg" in
		--prompt)
			prompt="$value"
			shift 2
			;;
		--model)
			model="$value"
			shift 2
			;;
		--max-tokens)
			max_tokens="$value"
			shift 2
			;;
		--provider)
			provider="$value"
			shift 2
			;;
		--stdin)
			use_stdin=true
			shift
			;;
		--help | -h)
			echo "Usage: ai-research-helper.sh --prompt \"PROMPT\" [--provider auto|anthropic|opencode] [--model simple|standard|thinking] [--max-tokens 150]"
			echo "       printf '%s' \"PROMPT\" | ai-research-helper.sh --stdin [--provider opencode] [--model simple]"
			echo ""
			echo "Lightweight multi-provider API wrapper for AI threshold judgments."
			echo "Default provider: auto (OpenCode runtime first, then Anthropic direct API)."
			return 0
			;;
		*)
			shift
			;;
		esac
	done

	if [[ "$use_stdin" == true ]]; then
		prompt=$(cat)
	fi

	if [[ -z "$prompt" ]]; then
		log_error "No prompt provided. Use --prompt \"PROMPT\" or --stdin"
		return 1
	fi

	call_ai "$provider" "$prompt" "$model" "$max_tokens"
	return $?
}

if [[ "${BASH_SOURCE[0]:-$0}" == "${0}" ]]; then
	main "$@"
fi
