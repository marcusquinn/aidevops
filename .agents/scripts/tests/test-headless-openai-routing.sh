#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER_SCRIPT="${SCRIPT_DIR}/../headless-runtime-helper.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""
ORIGINAL_HOME="${HOME}"

print_result() {
	local test_name="$1"
	local passed="$2"
	local message="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))

	if [[ "$passed" -eq 0 ]]; then
		printf '%bPASS%b %s\n' "$TEST_GREEN" "$TEST_RESET" "$test_name"
		return 0
	fi

	printf '%bFAIL%b %s\n' "$TEST_RED" "$TEST_RESET" "$test_name"
	if [[ -n "$message" ]]; then
		printf '       %s\n' "$message"
	fi
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

setup_test_env() {
	TEST_ROOT=$(mktemp -d)
	export HOME="${TEST_ROOT}/home"
	mkdir -p "${HOME}/.local/share/opencode" "${HOME}/.aidevops/logs"
	export OPENCODE_AUTH_FILE="${HOME}/.local/share/opencode/auth.json"
	export AIDEVOPS_OAUTH_POOL_FILE="${HOME}/.aidevops/oauth-pool.json"
	export AIDEVOPS_MODEL_ROUTING_TABLE="${SCRIPT_DIR}/../../configs/model-routing-table.json"
	unset OPENAI_API_KEY ANTHROPIC_API_KEY
	# API-key OpenAI auth: the ChatGPT OAuth denylist (GH#38901) does not apply.
	printf '{"openai":{"type":"api","key":"test-openai-key"},"anthropic":{"type":"oauth","access":"test-anthropic-access"}}\n' >"${HOME}/.local/share/opencode/auth.json"
	return 0
}

teardown_test_env() {
	export HOME="$ORIGINAL_HOME"
	unset OPENCODE_AUTH_FILE
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	return 0
}

select_model() {
	local tier="$1"
	AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST=openai \
		AIDEVOPS_SKIP_CANARY_NEG_CACHE=1 \
		bash "$HELPER_SCRIPT" select --role worker --tier "$tier"
	return $?
}

test_openai_allowlist_selects_standard_tier_model() {
	local selected=""
	selected=$(select_model standard)
	if [[ "$selected" == "openai/gpt-6.3-astra" ]]; then
		print_result "OpenAI allowlist selects standard tier from routing table" 0
		return 0
	fi
	print_result "OpenAI allowlist selects standard tier from routing table" 1 "Expected openai/gpt-6.3-astra, got ${selected:-<empty>}"
	return 0
}

test_openai_allowlist_selects_simple_tier_model() {
	local selected=""
	selected=$(select_model simple)
	if [[ "$selected" == "openai/gpt-6-luna" ]]; then
		print_result "OpenAI allowlist selects simple tier from routing table" 0
		return 0
	fi
	print_result "OpenAI allowlist selects simple tier from routing table" 1 "Expected openai/gpt-6-luna, got ${selected:-<empty>}"
	return 0
}

test_openai_allowlist_selects_thinking_tier_model() {
	local selected=""
	selected=$(select_model thinking)
	if [[ "$selected" == "openai/gpt-6.3-astra" ]]; then
		print_result "OpenAI allowlist selects thinking tier from routing table" 0
		return 0
	fi
	print_result "OpenAI allowlist selects thinking tier from routing table" 1 "Expected openai/gpt-6.3-astra, got ${selected:-<empty>}"
	return 0
}

# GH#38901: under ChatGPT OAuth, worker selection skips models the routing
# table lists in chatgpt_oauth_restrictions.openai_unsupported, matching the
# dispatch-side resolver, instead of spending an attempt on a known rejection.
# Put the old denied candidates ahead of Astra to exercise filtering rather
# than accidentally passing because the caller's pool is exhausted.
test_chatgpt_oauth_skips_unsupported_models() {
	local table="${TEST_ROOT}/oauth-routing.json"
	jq '.tiers.standard.models |= ["openai/gpt-6.1-sol"] + . |
		.tiers.thinking.models |= ["openai/gpt-6.1-terra"] + .' "$AIDEVOPS_MODEL_ROUTING_TABLE" >"$table"
	printf '{"openai":{"type":"oauth","access":"test-openai-access"}}\n' >"${HOME}/.local/share/opencode/auth.json"
	local standard="" standard_status=0 thinking="" thinking_status=0
	standard=$(AIDEVOPS_MODEL_ROUTING_TABLE="$table" select_model standard 2>/dev/null) || standard_status=$?
	thinking=$(AIDEVOPS_MODEL_ROUTING_TABLE="$table" select_model thinking 2>/dev/null) || thinking_status=$?
	printf '{"openai":{"type":"api","key":"test-openai-key"}}\n' >"${HOME}/.local/share/opencode/auth.json"
	if [[ "$standard" == "openai/gpt-6.3-astra" && "$standard_status" -eq 0 && "$thinking" == "$standard" && "$thinking_status" -eq 0 ]]; then
		print_result "ChatGPT OAuth skips denylisted OpenAI models" 0
		return 0
	fi
	print_result "ChatGPT OAuth skips denylisted OpenAI models" 1 \
		"standard=${standard:-<empty>} standard_status=${standard_status} thinking=${thinking:-<empty>} thinking_status=${thinking_status}"
	return 0
}

test_openai_allowlist_requires_openai_auth_entry() {
	printf '{"anthropic":{"type":"oauth","access":"test-anthropic-access"}}\n' >"${HOME}/.local/share/opencode/auth.json"
	local selected=""
	selected=$(select_model standard 2>/dev/null || true)
	if [[ -z "$selected" ]]; then
		print_result "OpenAI allowlist requires provider-specific auth entry" 0
		return 0
	fi
	print_result "OpenAI allowlist requires provider-specific auth entry" 1 "Expected no OpenAI model without openai auth entry, got ${selected}"
	return 0
}

test_standard_alternatives_are_scoped() {
	local routing_table="${SCRIPT_DIR}/../../configs/model-routing-table.json"
	local models=""
	models=$(jq -r '.tiers.standard.models[]' "$routing_table")
	if ! grep -q '^zai' <<<"$models"; then
		print_result "Standard tier ships no Z.AI GLM candidate" 0
		return 0
	fi
	print_result "Standard tier ships no Z.AI GLM candidate" 1
	return 0
}

test_entitlement_rejections_classify_as_model_unavailable() {
	local classifier="${SCRIPT_DIR}/../headless-runtime-provider-classifier.py"
	local structured="${TEST_ROOT}/entitlement-structured.jsonl"
	local codex="${TEST_ROOT}/entitlement-codex.jsonl"
	local plaintext="${TEST_ROOT}/entitlement-plaintext.log"
	local permission="${TEST_ROOT}/permission.jsonl"
	printf '%s\n' '{"type":"error","error":{"name":"APIError","data":{"statusCode":404,"responseBody":"{\"error\":{\"code\":\"model_not_found\"}}"}}}' >"$structured"
	printf '%s\n' '{"type":"error","error":{"name":"APIError","data":{"statusCode":400,"responseBody":"{\"detail\":\"The '"'"'gpt-6-sol'"'"' model is not supported when using Codex with a ChatGPT account.\"}"}}}' >"$codex"
	printf '%s\n' "[provider_error] The 'gpt-6-sol' model is not supported when using Codex with a ChatGPT account." >"$plaintext"
	printf '%s\n' '{"type":"error","error":{"name":"APIError","data":{"statusCode":403,"responseBody":"{\"error\":{\"code\":\"model_not_found\"}}"}}}' >"$permission"
	local structured_reason codex_reason plaintext_reason permission_reason
	structured_reason=$(python3 "$classifier" "$structured" | cut -f1)
	codex_reason=$(python3 "$classifier" "$codex" | cut -f1)
	plaintext_reason=$(python3 "$classifier" "$plaintext" | cut -f1)
	permission_reason=$(python3 "$classifier" "$permission" | cut -f1)
	if [[ "$structured_reason" == "model_unavailable" && "$codex_reason" == "model_unavailable" &&
		"$plaintext_reason" == "model_unavailable" && "$permission_reason" == "access_denied" ]]; then
		print_result "Entitlement rejections classify as model_unavailable only" 0
		return 0
	fi
	print_result "Entitlement rejections classify as model_unavailable only" 1 \
		"structured=${structured_reason} codex=${codex_reason} plaintext=${plaintext_reason} permission=${permission_reason}"
	return 0
}

test_entitlement_backoff_is_model_scoped() {
	# API-key auth keeps Astra eligible, so only the learned backoff can skip it.
	# GH#42711: Astra is the only OpenAI standard candidate, so its backoff leaves
	# no OpenAI standard route (exit 75) while simple-tier Luna stays usable.
	printf '{"openai":{"type":"api","key":"test-openai-key"}}\n' >"${HOME}/.local/share/opencode/auth.json"
	local status="" standard="" standard_rc=0 simple=""
	bash "$HELPER_SCRIPT" backoff set openai/gpt-6.3-astra model_unavailable 3600
	status=$(bash "$HELPER_SCRIPT" backoff status)
	standard=$(select_model standard 2>/dev/null) || standard_rc=$?
	simple=$(select_model simple)
	bash "$HELPER_SCRIPT" backoff clear openai/gpt-6.3-astra >/dev/null 2>&1 || true
	if [[ "$status" == *"openai/gpt-6.3-astra|model_unavailable|"* && -z "$standard" && "$standard_rc" -eq 75 && "$simple" == "openai/gpt-6-luna" ]]; then
		print_result "Entitlement rejection backs off only the rejected model" 0
		return 0
	fi
	print_result "Entitlement rejection backs off only the rejected model" 1 \
		"status=${status:-<empty>} standard=${standard:-<empty>} standard_rc=${standard_rc} simple=${simple:-<empty>}"
	return 0
}

test_entitlement_backoff_stops_dispatch_when_tier_has_no_fallback() {
	# GH#40765: once every same-tier candidate is rejected, selection and the
	# dispatcher's canary exit 75 (before any claim) instead of re-picking the
	# rejected model. The row goes through record_provider_backoff, the writer
	# the canary uses for a model_unavailable probe.
	printf '{"openai":{"type":"api","key":"test-openai-key"}}\n' >"${HOME}/.local/share/opencode/auth.json"
	local select_rc=0 canary_rc=0
	bash "$HELPER_SCRIPT" backoff set openai/gpt-6.3-astra model_unavailable 3600
	select_model standard >/dev/null 2>&1 || select_rc=$?
	AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST=openai AIDEVOPS_SKIP_CANARY_NEG_CACHE=1 \
		bash "$HELPER_SCRIPT" canary --role worker --tier standard --initial-model openai/gpt-6.3-astra >/dev/null 2>&1 || canary_rc=$?
	bash "$HELPER_SCRIPT" backoff clear openai/gpt-6.3-astra >/dev/null 2>&1 || true
	if [[ "$select_rc" -eq 75 && "$canary_rc" -eq 75 ]]; then
		print_result "Rejected same-tier models stop selection and canary with exit 75" 0
		return 0
	fi
	print_result "Rejected same-tier models stop selection and canary with exit 75" 1 \
		"select_rc=${select_rc} canary_rc=${canary_rc}"
	return 0
}

test_entitlement_backoff_clears_on_auth_change() {
	printf '{"openai":{"type":"api","key":"test-openai-key"}}\n' >"${HOME}/.local/share/opencode/auth.json"
	local before="" after=""
	bash "$HELPER_SCRIPT" backoff set openai/gpt-6.3-astra model_unavailable 3600
	before=$(select_model standard 2>/dev/null || true)
	# A re-login (new credential) changes the auth signature and clears the record.
	printf '{"openai":{"type":"api","key":"test-openai-key-relogin"}}\n' >"${HOME}/.local/share/opencode/auth.json"
	# The signature uses whole-second mtime; force a distinct one so a rewrite in
	# the same second cannot leave the signature unchanged (flaky on fast runs).
	touch -d '2 minutes' "${HOME}/.local/share/opencode/auth.json" 2>/dev/null ||
		touch -t "$(date -v+2M +%Y%m%d%H%M.%S 2>/dev/null)" "${HOME}/.local/share/opencode/auth.json" 2>/dev/null || true
	after=$(select_model standard)
	bash "$HELPER_SCRIPT" backoff clear openai/gpt-6.3-astra >/dev/null 2>&1 || true
	if [[ -z "$before" && "$after" == "openai/gpt-6.3-astra" ]]; then
		print_result "Model backoff clears when the OpenAI auth changes" 0
		return 0
	fi
	print_result "Model backoff clears when the OpenAI auth changes" 1 "before=${before:-<empty>} after=${after:-<empty>}"
	return 0
}

main_test() {
	setup_test_env
	test_openai_allowlist_selects_standard_tier_model
	test_openai_allowlist_selects_simple_tier_model
	test_openai_allowlist_selects_thinking_tier_model
	test_chatgpt_oauth_skips_unsupported_models
	test_openai_allowlist_requires_openai_auth_entry
	test_standard_alternatives_are_scoped
	test_entitlement_rejections_classify_as_model_unavailable
	test_entitlement_backoff_is_model_scoped
	test_entitlement_backoff_stops_dispatch_when_tier_has_no_fallback
	test_entitlement_backoff_clears_on_auth_change
	teardown_test_env

	printf '\nRan %s tests, %s failed.\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main_test "$@"
