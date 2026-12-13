#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-model-availability-oauth-token.sh — t2392 regression guard.
#
# Asserts that the OpenCode OAuth auth path no longer misroutes OAuth
# access tokens as Anthropic static API keys. Three assertions:
#
#   1. resolve_api_key for a provider whose auth.json entry has
#      `type == "oauth"` and a FUTURE `expires` returns the synthetic
#      marker `oauth-refresh-available` — NOT the raw OAuth access
#      token. Pre-t2392 behaviour returned the raw token, which caused
#      HTTP 401 bad-key against /v1/models and starved opus/sonnet
#      tier dispatch in the pulse.
#
#   2. resolve_api_key for an OAuth entry with PAST `expires` still
#      returns `oauth-refresh-available` (pre-existing t1927 behaviour
#      must be preserved across the t2392 refactor).
#
#   3. _probe_resolve_and_validate_key, when given an OAuth-prefix
#      access token (`sk-ant-oat01-...`) via ANTHROPIC_API_KEY env
#      var, returns exit code 100 (healthy-skip) — the defensive
#      belt-and-braces for users who export auth.json tokens directly
#      into env vars.
#
# Failure history motivating this test: 2026-04-19 pulse dispatch
# drought — 34 open issues, 16+ clearly dispatchable, but
# `issues_dispatched: 0`. Root cause: `resolve_api_key` returned
# `sk-ant-oat01-...` when auth.json had `type == "oauth"` and the
# access token was not yet expired. `_probe_build_request` sent it as
# `x-api-key`, Anthropic rejected it (OAuth requires Authorization:
# Bearer), provider marked unhealthy, `resolve_tier opus` failed,
# deterministic-fill-floor enumerated candidates but dispatched zero.

# NOTE: not using `set -e` — assertion 3 captures a non-zero exit
# (return 100 from _probe_resolve_and_validate_key) and must not kill
# the test runner.
set -uo pipefail

TEST_SCRIPTS_DIR="$(cd "$(dirname "$0")/.." && pwd)"

# NOT readonly — shared-constants.sh (transitively sourced) declares
# `readonly RED/GREEN/RESET` and a collision under set -e would silently
# kill the test shell.
TEST_RED=$'\033[0;31m'
TEST_GREEN=$'\033[0;32m'
TEST_RESET=$'\033[0m'

TESTS_RUN=0
TESTS_FAILED=0

print_result() {
	local name="$1" rc="$2" extra="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$rc" -eq 0 ]]; then
		printf '%sPASS%s %s\n' "$TEST_GREEN" "$TEST_RESET" "$name"
	else
		printf '%sFAIL%s %s %s\n' "$TEST_RED" "$TEST_RESET" "$name" "$extra"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

# Sandbox HOME so sourcing cannot touch real auth.json / availability DB.
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
export HOME="${TEST_ROOT}/home"
mkdir -p "${HOME}/.local/share/opencode" "${HOME}/.aidevops/.agent-workspace/availability"

AUTH_FILE="${HOME}/.local/share/opencode/auth.json"

# Unset env vars that might leak real credentials into the test.
unset ANTHROPIC_API_KEY OPENAI_API_KEY GEMINI_API_KEY GOOGLE_API_KEY 2>/dev/null || true

# Source the helper. It prints a help banner on no-args — redirect stdout
# so the test output stays clean. The `main "$@"` at EOF defaults to help.
# shellcheck source=/dev/null
source "${TEST_SCRIPTS_DIR}/model-availability-helper.sh" >/dev/null 2>&1

# Sourced `set -euo pipefail` is live — turn -e off so negative tests
# don't silently kill us. -u + -o pipefail stay on.
set +e

# =============================================================================
# Assertion 1 — OAuth-typed entry with FUTURE expires
# =============================================================================
# Pre-t2392: returned raw $access_token (bug). Post-t2392: returns
# oauth-refresh-available regardless of expiry.

future_ms=$(($(date +%s) * 1000 + 3600000)) # 1h in future
cat >"$AUTH_FILE" <<JSON
{
  "anthropic": {
    "type": "oauth",
    "access": "sk-ant-oat01-FAKE-FUTURE-TOKEN",
    "refresh": "fake-refresh-future",
    "expires": ${future_ms}
  }
}
JSON

result=$(resolve_api_key anthropic 2>/dev/null)
rc=$?
if [[ "$rc" -eq 0 && "$result" == "oauth-refresh-available" ]]; then
	print_result "oauth+future: resolve_api_key returns oauth-refresh-available" 0
else
	print_result "oauth+future: resolve_api_key returns oauth-refresh-available" 1 \
		"(got rc=$rc, result='$result' — expected rc=0, result='oauth-refresh-available')"
fi

# =============================================================================
# Assertion 2 — OAuth-typed entry with PAST expires (t1927 regression guard)
# =============================================================================
# Pre-existing behaviour: expired OAuth with a refresh token returned
# oauth-refresh-available. t2392 must preserve this — the refactor must
# not regress expired-token handling.

past_ms=$(($(date +%s) * 1000 - 3600000)) # 1h in past
cat >"$AUTH_FILE" <<JSON
{
  "anthropic": {
    "type": "oauth",
    "access": "sk-ant-oat01-FAKE-EXPIRED-TOKEN",
    "refresh": "fake-refresh-past",
    "expires": ${past_ms}
  }
}
JSON

result=$(resolve_api_key anthropic 2>/dev/null)
rc=$?
if [[ "$rc" -eq 0 && "$result" == "oauth-refresh-available" ]]; then
	print_result "oauth+expired: resolve_api_key returns oauth-refresh-available (t1927 preserved)" 0
else
	print_result "oauth+expired: resolve_api_key returns oauth-refresh-available (t1927 preserved)" 1 \
		"(got rc=$rc, result='$result' — expected rc=0, result='oauth-refresh-available')"
fi

# =============================================================================
# Assertion 3 — ANTHROPIC_API_KEY env var with OAuth-prefix token
# =============================================================================
# Defensive: user may have exported their auth.json access token directly
# as ANTHROPIC_API_KEY. _probe_resolve_and_validate_key must detect the
# `sk-ant-oat01-` prefix and return 100 (healthy-skip), not proceed to the
# HTTP probe which would 401.

# Remove the auth.json fixture to force the env-var source path.
rm -f "$AUTH_FILE"
export ANTHROPIC_API_KEY="sk-ant-oat01-FAKE-ENV-TOKEN"

# _probe_resolve_and_validate_key writes to the availability DB via
# _record_health. init_db must succeed first — call it explicitly (main()
# skipped init when sourced with no args / help default).
init_db >/dev/null 2>&1 || {
	print_result "assertion 3 precondition: init_db" 1 "(init_db failed)"
	# Keep going so the summary still reports useful state.
}

OPENAI_OAUTH_STUB_DIR="${TEST_ROOT}/openai-oauth-curl-stub"
OPENAI_OAUTH_CURL_LOG="${TEST_ROOT}/openai-oauth-curl.log"
mkdir -p "$OPENAI_OAUTH_STUB_DIR"
cat >"${OPENAI_OAUTH_STUB_DIR}/curl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${OPENAI_OAUTH_CURL_LOG:?}"
# GH#37627: Codex-backend probe returns only the HTTP code (default: rejected).
case "$*" in
	*backend-api/codex*)
		printf '%s' "${OPENAI_OAUTH_STUB_CODEX_CODE:-401}"
		exit 0
		;;
esac
case "${OPENAI_OAUTH_STUB_MODE:-success}" in
	success)
		printf 'HTTP/2 200\n\n{"data":[{"id":"gpt-5.5"}]}\n0.001\n200\n'
		;;
	quota)
		printf 'HTTP/2 403\n\n{"error":{"message":"You exceeded your current quota, please check your plan and billing details.","type":"insufficient_quota","code":"insufficient_quota"}}\n0.001\n403\n'
		;;
	auth)
		printf 'HTTP/2 401\n\n{"error":{"message":"Invalid API key","type":"invalid_request_error","code":"invalid_api_key"}}\n0.001\n401\n'
		;;
	network)
		exit 7
		;;
	*)
		exit 2
		;;
esac
SH
chmod +x "${OPENAI_OAUTH_STUB_DIR}/curl"

# Call the validator with quiet=true to suppress the print_success line.
# Discard stdout (it echoes the api_key on success, which we don't want
# printed even masked). Capture only the exit code.
_probe_resolve_and_validate_key anthropic true >/dev/null 2>&1
rc=$?
if [[ "$rc" -eq 100 ]]; then
	print_result "env+oauth-prefix: _probe_resolve_and_validate_key returns 100 (healthy-skip)" 0
else
	print_result "env+oauth-prefix: _probe_resolve_and_validate_key returns 100 (healthy-skip)" 1 \
		"(got rc=$rc — expected 100; bug: probe would attempt x-api-key with OAuth token and 401)"
fi

unset ANTHROPIC_API_KEY

# =============================================================================
# Assertion 4 — rejected OPENAI_API_KEY + OpenAI OAuth in auth.json (t3555)
# =============================================================================
# The failure mode: OPENAI_API_KEY=invalid is set and auth.json has a valid
# OpenAI OAuth entry. OpenCode's built-in openai provider still routes the run
# through @ai-sdk/openai using the env key, so _probe_check_oauth_fallback must
# NOT report provider health just because OAuth exists.
#
# We cannot invoke probe_provider directly (it makes HTTP calls), but we CAN
# test _probe_check_oauth_fallback in isolation — it reads auth.json and calls
# _record_health. This is the testable unit for the t3555 fix.

export OPENAI_API_KEY="sk-invalid-stale-key-from-old-account"

cat >"$AUTH_FILE" <<JSON
{
  "openai": {
    "type": "oauth",
    "access": "fake-openai-access-token",
    "refresh": "fake-openai-refresh-token"
  }
}
JSON

# init_db may already be done from assertion 3 — reinit is idempotent.
init_db >/dev/null 2>&1 || {
	print_result "assertion 4 precondition: init_db" 1 "(init_db failed)"
}

# _probe_check_oauth_fallback must reject the fallback while OPENAI_API_KEY is
# present because the selected runtime path would reuse the rejected env key.
_probe_check_oauth_fallback openai true "env:OPENAI_API_KEY"
rc=$?
if [[ "$rc" -eq 3 ]]; then
	print_result "rejected-env-key+openai-oauth: _probe_check_oauth_fallback returns 3 (t3555)" 0
else
	print_result "rejected-env-key+openai-oauth: _probe_check_oauth_fallback returns 3 (t3555)" 1 \
		"(got rc=$rc — expected 3; built-in openai would reuse the rejected env key)"
fi

# Assertion 4b — OAuth still wins when the rejected helper key is not from env,
# but only after a successful OpenAI API verification with the OAuth access
# token (GH#24694).
unset OPENAI_API_KEY
future_ms=$(($(date +%s) * 1000 + 3600000))
cat >"$AUTH_FILE" <<JSON
{
  "openai": {
    "type": "oauth",
    "access": "fake-openai-live-access-token",
    "refresh": "fake-openai-refresh-token",
    "expires": ${future_ms}
  }
}
JSON
rc=$(
	OPENAI_OAUTH_STUB_MODE=success \
		OPENAI_OAUTH_CURL_LOG="$OPENAI_OAUTH_CURL_LOG" \
		PATH="${OPENAI_OAUTH_STUB_DIR}:${PATH}" \
		_probe_check_oauth_fallback openai true "gopass:OPENAI_API_KEY" >/dev/null
	printf '%s\n' "$?"
)
if [[ "$rc" -eq 0 ]]; then
	print_result "rejected-non-env-key+openai-oauth: verified API fallback returns 0" 0
else
	print_result "rejected-non-env-key+openai-oauth: verified API fallback returns 0" 1 \
		"(got rc=$rc — expected 0; successful OAuth API verification should record healthy)"
fi

health_row=$(db_query "SELECT response_ms || ':' || models_count FROM provider_health WHERE provider = 'openai';")
if [[ "$health_row" == "1:1" ]]; then
	print_result "rejected-non-env-key+openai-oauth: preserves live probe health metrics" 0
else
	print_result "rejected-non-env-key+openai-oauth: preserves live probe health metrics" 1 \
		"(got '$health_row' — expected response_ms:models_count of 1:1 from the live OAuth probe)"
fi

# Assertion 4b.1 — Sourced credentials.sh-style variables are not process env.
# resolve_api_key sources credentials.sh into the helper process, leaving an
# OPENAI_API_KEY shell variable behind even though key_source is credentials:*.
# That variable must not be mistaken for an exported runtime env key.
OPENAI_API_KEY="[redacted-credential]"
rc=$(
	OPENAI_OAUTH_STUB_MODE=success \
		OPENAI_OAUTH_CURL_LOG="$OPENAI_OAUTH_CURL_LOG" \
		PATH="${OPENAI_OAUTH_STUB_DIR}:${PATH}" \
		_probe_check_oauth_fallback openai true "credentials:OPENAI_API_KEY" >/dev/null
	printf '%s\n' "$?"
)
if [[ "$rc" -eq 0 ]]; then
	print_result "rejected-credentials-key+openai-oauth: sourced variable does not block OAuth fallback" 0
else
	print_result "rejected-credentials-key+openai-oauth: sourced variable does not block OAuth fallback" 1 \
		"(got rc=$rc — expected 0; sourced credentials variable should not mask OAuth)"
fi
unset OPENAI_API_KEY

# Assertion 4b.2 — OpenAI OAuth fallback must not mark healthy from type alone.
# GH#24636: after a rejected static key, openai.type == "oauth" in auth.json is
# insufficient unless the runtime has a refresh token or currently-live access.
cat >"$AUTH_FILE" <<JSON
{
  "openai": {
    "type": "oauth"
  }
}
JSON
_probe_check_oauth_fallback openai true "gopass:OPENAI_API_KEY"
rc=$?
if [[ "$rc" -eq 3 ]]; then
	print_result "openai-oauth-type-only: fallback fails closed (GH#24636)" 0
else
	print_result "openai-oauth-type-only: fallback fails closed (GH#24636)" 1 \
		"(got rc=$rc — expected 3; type-only auth.json must not record healthy)"
fi

# Assertion 4b.3 — A currently-live OpenAI OAuth access token is usable even
# without refresh, but only when the OpenAI API verification succeeds.
future_ms=$(($(date +%s) * 1000 + 3600000))
cat >"$AUTH_FILE" <<JSON
{
  "openai": {
    "type": "oauth",
    "access": "fake-openai-live-access-token",
    "expires": ${future_ms}
  }
}
JSON
rc=$(
	OPENAI_OAUTH_STUB_MODE=success \
		OPENAI_OAUTH_CURL_LOG="$OPENAI_OAUTH_CURL_LOG" \
		PATH="${OPENAI_OAUTH_STUB_DIR}:${PATH}" \
		_probe_check_oauth_fallback openai true "gopass:OPENAI_API_KEY" >/dev/null
	printf '%s\n' "$?"
)
if [[ "$rc" -eq 0 ]]; then
	print_result "openai-oauth-live-access: verified fallback remains healthy" 0
else
	print_result "openai-oauth-live-access: verified fallback remains healthy" 1 \
		"(got rc=$rc — expected 0; live OAuth access with successful API verification should remain eligible)"
fi

# Assertion 4b.3a — Refresh-token existence alone no longer proves health.
cat >"$AUTH_FILE" <<JSON
{
  "openai": {
    "type": "oauth",
    "refresh": "fake-openai-refresh-token"
  }
}
JSON
rm -f "$OPENAI_OAUTH_CURL_LOG"
rc=$(
	OPENAI_OAUTH_STUB_MODE=success \
		OPENAI_OAUTH_CURL_LOG="$OPENAI_OAUTH_CURL_LOG" \
		PATH="${OPENAI_OAUTH_STUB_DIR}:${PATH}" \
		_probe_check_oauth_fallback openai true "gopass:OPENAI_API_KEY" >/dev/null
	printf '%s\n' "$?"
)
if [[ "$rc" -eq 3 && ! -f "$OPENAI_OAUTH_CURL_LOG" ]]; then
	print_result "openai-oauth-refresh-only: fallback fails closed without API verification" 0
else
	print_result "openai-oauth-refresh-only: fallback fails closed without API verification" 1 \
		"(got rc=$rc, curl_log_exists=$([[ -f "$OPENAI_OAUTH_CURL_LOG" ]] && printf yes || printf no) — expected rc=3 and no curl call)"
fi

# Assertion 4b.3b — Quota-exhausted OAuth verification is unhealthy, not healthy.
cat >"$AUTH_FILE" <<JSON
{
  "openai": {
    "type": "oauth",
    "access": "fake-openai-quota-access-token",
    "refresh": "fake-openai-refresh-token",
    "expires": ${future_ms}
  }
}
JSON
rc=$(
	OPENAI_OAUTH_STUB_MODE=quota \
		OPENAI_OAUTH_CURL_LOG="$OPENAI_OAUTH_CURL_LOG" \
		PATH="${OPENAI_OAUTH_STUB_DIR}:${PATH}" \
		_probe_check_oauth_fallback openai true "gopass:OPENAI_API_KEY" >/dev/null
	printf '%s\n' "$?"
)
if [[ "$rc" -eq 1 ]]; then
	print_result "openai-oauth-quota: verification returns unhealthy instead of healthy" 0
else
	print_result "openai-oauth-quota: verification returns unhealthy instead of healthy" 1 \
		"(got rc=$rc — expected 1; insufficient quota must not record healthy)"
fi

# Assertion 4b.3c — Generic OAuth auth failure remains key-invalid.
rc=$(
	OPENAI_OAUTH_STUB_MODE=auth \
		OPENAI_OAUTH_CURL_LOG="$OPENAI_OAUTH_CURL_LOG" \
		PATH="${OPENAI_OAUTH_STUB_DIR}:${PATH}" \
		_probe_check_oauth_fallback openai true "gopass:OPENAI_API_KEY" >/dev/null
	printf '%s\n' "$?"
)
if [[ "$rc" -eq 3 ]]; then
	print_result "openai-oauth-auth-failure: verification returns key-invalid" 0
else
	print_result "openai-oauth-auth-failure: verification returns key-invalid" 1 \
		"(got rc=$rc — expected 3; invalid OAuth token must not record healthy)"
fi

# Assertion 4b.3c.1 — GH#37627: ChatGPT-only account rejected by the platform
# API but accepted by the Codex backend is healthy; Codex rejection is not.
rc=$(
	OPENAI_OAUTH_STUB_MODE=auth OPENAI_OAUTH_STUB_CODEX_CODE=200 \
		OPENAI_OAUTH_CURL_LOG="$OPENAI_OAUTH_CURL_LOG" \
		PATH="${OPENAI_OAUTH_STUB_DIR}:${PATH}" \
		_probe_check_oauth_fallback openai true "gopass:OPENAI_API_KEY" >/dev/null
	printf '%s\n' "$?"
)
if [[ "$rc" -eq 0 ]]; then
	print_result "openai-oauth-chatgpt-only: Codex backend success returns healthy (GH#37627)" 0
else
	print_result "openai-oauth-chatgpt-only: Codex backend success returns healthy (GH#37627)" 1 \
		"(got rc=$rc — expected 0)"
fi
rc=$(
	OPENAI_OAUTH_STUB_MODE=auth OPENAI_OAUTH_STUB_CODEX_CODE=403 \
		OPENAI_OAUTH_CURL_LOG="$OPENAI_OAUTH_CURL_LOG" \
		PATH="${OPENAI_OAUTH_STUB_DIR}:${PATH}" \
		_probe_check_oauth_fallback openai true "gopass:OPENAI_API_KEY" >/dev/null
	printf '%s\n' "$?"
)
if [[ "$rc" -eq 3 ]]; then
	print_result "openai-oauth-chatgpt-only: Codex backend rejection stays key-invalid" 0
else
	print_result "openai-oauth-chatgpt-only: Codex backend rejection stays key-invalid" 1 \
		"(got rc=$rc — expected 3)"
fi

# Assertion 4b.3d — Network failure while verifying OAuth fails closed.
rc=$(
	OPENAI_OAUTH_STUB_MODE=network \
		OPENAI_OAUTH_CURL_LOG="$OPENAI_OAUTH_CURL_LOG" \
		PATH="${OPENAI_OAUTH_STUB_DIR}:${PATH}" \
		_probe_check_oauth_fallback openai true "gopass:OPENAI_API_KEY" >/dev/null
	printf '%s\n' "$?"
)
if [[ "$rc" -eq 1 ]]; then
	print_result "openai-oauth-network-failure: verification fails closed" 0
else
	print_result "openai-oauth-network-failure: verification fails closed" 1 \
		"(got rc=$rc — expected 1; network failure must not record healthy)"
fi

# Assertion 4b.3e — Probe output must not expose OAuth access tokens.
oauth_output=$(
	OPENAI_OAUTH_STUB_MODE=quota \
		OPENAI_OAUTH_CURL_LOG="$OPENAI_OAUTH_CURL_LOG" \
		PATH="${OPENAI_OAUTH_STUB_DIR}:${PATH}" \
		_probe_check_oauth_fallback openai false "gopass:OPENAI_API_KEY" 2>&1
)
rc=$?
if [[ "$rc" -eq 1 && "$oauth_output" != *"fake-openai-quota-access-token"* ]]; then
	print_result "openai-oauth-token-logging: output does not expose access token" 0
else
	print_result "openai-oauth-token-logging: output does not expose access token" 1 \
		"(got rc=$rc; output must not contain OAuth access token)"
fi

# Assertion 4b.4 — date failures fail closed instead of producing arithmetic
# syntax errors while checking a live OpenAI OAuth access token.
cat >"$AUTH_FILE" <<JSON
{
  "openai": {
    "type": "oauth",
    "access": "fake-openai-live-access-token",
    "expires": ${future_ms}
  }
}
JSON
DATE_STUB_DIR="${TEST_ROOT}/date-stub"
mkdir -p "$DATE_STUB_DIR"
cat >"${DATE_STUB_DIR}/date" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod +x "${DATE_STUB_DIR}/date"
rc=$(
	PATH="${DATE_STUB_DIR}:${PATH}"
	_probe_check_oauth_fallback openai true "gopass:OPENAI_API_KEY" >/dev/null
	printf '%s\n' "$?"
)
if [[ "$rc" -eq 3 ]]; then
	print_result "openai-oauth-live-access: date failure fails closed" 0
else
	print_result "openai-oauth-live-access: date failure fails closed" 1 \
		"(got rc=$rc — expected 3; invalid date output must not mark OAuth healthy)"
fi

# Assertion 4c — no OAuth in auth.json → fallback returns 3 (no override).
rm -f "$AUTH_FILE"
_probe_check_oauth_fallback openai true
rc=$?
if [[ "$rc" -eq 3 ]]; then
	print_result "stale-env-key+no-oauth: _probe_check_oauth_fallback returns 3 (no override)" 0
else
	print_result "stale-env-key+no-oauth: _probe_check_oauth_fallback returns 3 (no override)" 1 \
		"(got rc=$rc — expected 3; no auth.json OAuth should not produce a false healthy)"
fi

# Assertion 4d — OpenAI quota-specific 403 is unavailable, not auth fallback.
# GH#24595: OpenAI returns HTTP 403 for insufficient billing quota. The parser
# must classify that as quota_exceeded with a non-3 exit code so probe_provider
# cannot convert it to healthy via auth.json OAuth fallback.
quota_body='{"error":{"message":"You exceeded your current quota, please check your plan and billing details.","type":"insufficient_quota","code":"insufficient_quota"}}'
parsed=$(_probe_parse_http_response openai 403 "$quota_body" true)
status=$(printf '%s\n' "$parsed" | sed -n '1p')
error_msg=$(printf '%s\n' "$parsed" | sed -n '2p')
exit_code=$(printf '%s\n' "$parsed" | sed -n '4p')
if [[ "$status" == "quota_exceeded" && "$error_msg" == "Quota exceeded (HTTP 403)" && "$exit_code" == "1" ]]; then
	print_result "openai-quota-403: parser returns quota_exceeded without OAuth fallback exit" 0
else
	print_result "openai-quota-403: parser returns quota_exceeded without OAuth fallback exit" 1 \
		"(got status='$status', error='$error_msg', exit=$exit_code — expected quota_exceeded / Quota exceeded / exit 1)"
fi

# Assertion 4e — generic 403 remains key_invalid and preserves existing t3229
# fallback eligibility for stale non-env keys.
auth_body='{"error":{"message":"Invalid API key","type":"invalid_request_error","code":"invalid_api_key"}}'
parsed=$(_probe_parse_http_response openai 403 "$auth_body" true)
status=$(printf '%s\n' "$parsed" | sed -n '1p')
exit_code=$(printf '%s\n' "$parsed" | sed -n '4p')
if [[ "$status" == "key_invalid" && "$exit_code" == "3" ]]; then
	print_result "openai-auth-403: parser preserves key_invalid fallback exit" 0
else
	print_result "openai-auth-403: parser preserves key_invalid fallback exit" 1 \
		"(got status='$status', exit=$exit_code — expected key_invalid / exit 3)"
fi

# Assertion 4f — GH#42875: Codex HTTP 429 usage_limit_reached classifies as quota_exceeded.
codex_429_quota='{"error":{"type":"usage_limit_reached","message":"The usage limit has been reached","plan_type":"plus","resets_in_seconds":604800}}'
parsed=$(_probe_parse_http_response openai 429 "$codex_429_quota" true)
status=$(printf '%s\n' "$parsed" | sed -n '1p')
error_msg=$(printf '%s\n' "$parsed" | sed -n '2p')
exit_code=$(printf '%s\n' "$parsed" | sed -n '4p')
if [[ "$status" == "quota_exceeded" && "$error_msg" == "Quota exceeded (HTTP 429)" && "$exit_code" == "1" ]]; then
	print_result "openai-codex-quota-429: parser returns quota_exceeded for usage_limit_reached" 0
else
	print_result "openai-codex-quota-429: parser returns quota_exceeded for usage_limit_reached" 1 \
		"(got status='$status', error='$error_msg', exit=$exit_code — expected quota_exceeded / Quota exceeded (HTTP 429) / exit 1)"
fi

# Assertion 4g — GH#42875: HTTP 403 usage_not_included classifies as quota_exceeded.
codex_403_quota='{"error":{"type":"usage_not_included","message":"Usage not included"}}'
parsed=$(_probe_parse_http_response openai 403 "$codex_403_quota" true)
status=$(printf '%s\n' "$parsed" | sed -n '1p')
exit_code=$(printf '%s\n' "$parsed" | sed -n '4p')
if [[ "$status" == "quota_exceeded" && "$exit_code" == "1" ]]; then
	print_result "openai-codex-quota-403: parser returns quota_exceeded for usage_not_included" 0
else
	print_result "openai-codex-quota-403: parser returns quota_exceeded for usage_not_included" 1 \
		"(got status='$status', exit=$exit_code — expected quota_exceeded / exit 1)"
fi

# Assertion 4h — generic HTTP 429 remains rate_limited (exit 2).
generic_429='{"error":{"type":"rate_limit_exceeded","message":"Rate limit reached"}}'
parsed=$(_probe_parse_http_response openai 429 "$generic_429" true)
status=$(printf '%s\n' "$parsed" | sed -n '1p')
exit_code=$(printf '%s\n' "$parsed" | sed -n '4p')
if [[ "$status" == "rate_limited" && "$exit_code" == "2" ]]; then
	print_result "openai-generic-429: parser preserves rate_limited exit" 0
else
	print_result "openai-generic-429: parser preserves rate_limited exit" 1 \
		"(got status='$status', exit=$exit_code — expected rate_limited / exit 2)"
fi
# =============================================================================
# Assertion 5 — ChatGPT OAuth denylist blocks known-unsupported pro models
# (GH#21990)
# =============================================================================
# _chatgpt_oauth_denylist_check must return 0 (denied) for known-unsupported
# pro models when auth.json shows openai.type == "oauth".
# It must return 1 (allowed) for supported models like gpt-5.5 even with OAuth.
# And it must return 1 (allowed) for any model when no OAuth is configured.

# Set up auth.json with OpenAI ChatGPT OAuth to trigger the denylist path.
cat >"$AUTH_FILE" <<JSON
{
  "openai": {
    "type": "oauth",
    "access": "fake-openai-chatgpt-access-token",
    "refresh": "fake-openai-chatgpt-refresh-token"
  }
}
JSON

# 5a — gpt-5.5-pro denied under ChatGPT OAuth
_chatgpt_oauth_denylist_check openai gpt-5.5-pro
rc=$?
if [[ "$rc" -eq 0 ]]; then
	print_result "chatgpt-oauth-denylist: gpt-5.5-pro denied (rc=0)" 0
else
	print_result "chatgpt-oauth-denylist: gpt-5.5-pro denied (rc=0)" 1 \
		"(got rc=$rc — expected 0; gpt-5.5-pro should be blocked under ChatGPT OAuth)"
fi

# 5b — gpt-5.4-pro denied under ChatGPT OAuth
_chatgpt_oauth_denylist_check openai gpt-5.4-pro
rc=$?
if [[ "$rc" -eq 0 ]]; then
	print_result "chatgpt-oauth-denylist: gpt-5.4-pro denied (rc=0)" 0
else
	print_result "chatgpt-oauth-denylist: gpt-5.4-pro denied (rc=0)" 1 \
		"(got rc=$rc — expected 0; gpt-5.4-pro should be blocked under ChatGPT OAuth)"
fi

# 5c — dated snapshots of denied models are denied under ChatGPT OAuth
_chatgpt_oauth_denylist_check openai gpt-5.5-pro-2026-01-15
rc=$?
if [[ "$rc" -eq 0 ]]; then
	print_result "chatgpt-oauth-denylist: dated gpt-5.5-pro snapshot denied (rc=0)" 0
else
	print_result "chatgpt-oauth-denylist: dated gpt-5.5-pro snapshot denied (rc=0)" 1 \
		"(got rc=$rc — expected 0; dated snapshots of denied models must be blocked)"
fi

# 5d — supported and prefix-only model IDs remain allowed under ChatGPT OAuth
_chatgpt_oauth_denylist_check openai gpt-5.5
rc=$?
if [[ "$rc" -ne 0 ]]; then
	print_result "chatgpt-oauth-denylist: gpt-5.5 allowed (rc=1)" 0
else
	print_result "chatgpt-oauth-denylist: gpt-5.5 allowed (rc=1)" 1 \
		"(got rc=$rc — expected 1; gpt-5.5 is supported and must not be blocked)"
fi

_chatgpt_oauth_denylist_check openai gpt-5.6-sol-pro
rc=$?
if [[ "$rc" -ne 0 ]]; then
	print_result "chatgpt-oauth-denylist: unrelated gpt-5.6-sol-pro allowed (rc=1)" 0
else
	print_result "chatgpt-oauth-denylist: unrelated gpt-5.6-sol-pro allowed (rc=1)" 1 \
		"(got rc=$rc — expected 1; unrelated Pro models must not be blocked)"
fi

_chatgpt_oauth_denylist_check openai gpt-5.5-pro-max
rc=$?
if [[ "$rc" -ne 0 ]]; then
	print_result "chatgpt-oauth-denylist: prefix-only gpt-5.5-pro-max allowed (rc=1)" 0
else
	print_result "chatgpt-oauth-denylist: prefix-only gpt-5.5-pro-max allowed (rc=1)" 1 \
		"(got rc=$rc — expected 1; prefix-only matches must not be blocked)"
fi

# 5e — denylist no-ops when no OAuth is present (API key auth)
rm -f "$AUTH_FILE"
_chatgpt_oauth_denylist_check openai gpt-5.5-pro
rc=$?
if [[ "$rc" -ne 0 ]]; then
	print_result "chatgpt-oauth-denylist: no-op without OAuth (rc=1)" 0
else
	print_result "chatgpt-oauth-denylist: no-op without OAuth (rc=1)" 1 \
		"(got rc=$rc — expected 1; denylist must not fire when auth.json has no OpenAI OAuth)"
fi

# 5f — denylist no-ops for non-openai provider
cat >"$AUTH_FILE" <<JSON
{
  "openai": {
    "type": "oauth",
    "access": "fake-openai-chatgpt-access-token",
    "refresh": "fake-openai-chatgpt-refresh-token"
  }
}
JSON
_chatgpt_oauth_denylist_check anthropic gpt-5.5-pro
rc=$?
if [[ "$rc" -ne 0 ]]; then
	print_result "chatgpt-oauth-denylist: no-op for non-openai provider (rc=1)" 0
else
	print_result "chatgpt-oauth-denylist: no-op for non-openai provider (rc=1)" 1 \
		"(got rc=$rc — expected 1; denylist only applies to openai provider)"
fi

# =============================================================================
# Custom routing table restrictions (dispatch/worker parity)
# =============================================================================
# Dispatch-side resolution must follow the same field-aware precedence as
# headless-runtime-model.sh: first table with a valid restriction array wins;
# a missing or malformed field inherits the shipped framework list.

_oauth_reset_caches() {
	_CHATGPT_OAUTH_UNSUPPORTED_MODELS_CACHE=""
	_OPENAI_OAUTH_AUTH_FILE_CACHE=""
	_OPENAI_OAUTH_AUTH_TYPE_CACHE=""
	return 0
}

# Prints "<model>=<denied|allowed>" for dispatch and worker side per table.
_oauth_dispatch_verdict() {
	local table="$1" model="$2"
	_oauth_reset_caches
	if AIDEVOPS_MODEL_ROUTING_TABLE="$table" _chatgpt_oauth_denylist_check openai "$model"; then
		printf 'denied'
	else
		printf 'allowed'
	fi
	return 0
}

_oauth_worker_verdict() {
	local table="$1" model="$2" verdict
	verdict=$(
		export AIDEVOPS_MODEL_ROUTING_TABLE="$table" OPENCODE_AUTH_FILE="$AUTH_FILE"
		# shellcheck source=/dev/null
		source "${TEST_SCRIPTS_DIR}/headless-runtime-model.sh" >/dev/null 2>&1
		ids=$(_headless_chatgpt_oauth_unsupported_ids 2>/dev/null)
		if _headless_model_id_denied "$model" "$ids"; then
			printf 'denied'
		else
			printf 'allowed'
		fi
	)
	printf '%s' "$verdict"
	return 0
}

cat >"$AUTH_FILE" <<JSON
{"openai": {"type": "oauth", "access": "fake", "refresh": "fake"}}
JSON

custom_dir="${TEST_ROOT}/custom-routing"
mkdir -p "$custom_dir"
printf '{"chatgpt_oauth_restrictions":{"openai_unsupported":["gpt-6.1-terra"]}}' >"${custom_dir}/narrow.json"
printf '{"tiers":{"standard":["openai/gpt-6.1-sol"]}}' >"${custom_dir}/tiers-only.json"
printf '{"chatgpt_oauth_restrictions":{"openai_unsupported":[]}}' >"${custom_dir}/empty.json"
printf '{"chatgpt_oauth_restrictions":{"openai_unsupported":"gpt-6.1-sol"}}' >"${custom_dir}/malformed.json"
printf '{"providers":{"openai":{"oauth_auth_file":"%s"}}}' "${custom_dir}/alt-auth.json" >"${custom_dir}/auth-file.json"

# Narrow custom list: Sol permitted, Terra denied; dispatch == worker.
for pair in "narrow.json gpt-6.1-sol allowed" "narrow.json gpt-6.1-terra denied" \
	"narrow.json gpt-6.1-terra-2026-01-15 denied" "narrow.json gpt-6.1-terra-pro allowed" \
	"empty.json gpt-6.1-terra allowed" "tiers-only.json gpt-6.1-sol denied" \
	"tiers-only.json gpt-5.5-pro denied" "malformed.json gpt-6.1-sol denied"; do
	read -r tbl mdl expected <<<"$pair"
	dispatch=$(_oauth_dispatch_verdict "${custom_dir}/${tbl}" "$mdl")
	worker=$(_oauth_worker_verdict "${custom_dir}/${tbl}" "$mdl")
	if [[ "$dispatch" == "$expected" && "$worker" == "$expected" ]]; then
		print_result "custom-restrictions: ${tbl} ${mdl} ${expected} (dispatch+worker agree)" 0
	else
		print_result "custom-restrictions: ${tbl} ${mdl} ${expected} (dispatch+worker agree)" 1 \
			"(dispatch=$dispatch worker=$worker)"
	fi
done

# Provider auth-file setting: custom value wins; omission inherits framework default.
_oauth_reset_caches
resolved=$(AIDEVOPS_MODEL_ROUTING_TABLE="${custom_dir}/auth-file.json" _openai_oauth_auth_file)
if [[ "$resolved" == "${custom_dir}/alt-auth.json" ]]; then
	print_result "custom-restrictions: custom provider auth file honoured" 0
else
	print_result "custom-restrictions: custom provider auth file honoured" 1 "(got '$resolved')"
fi
_oauth_reset_caches
resolved=$(AIDEVOPS_MODEL_ROUTING_TABLE="${custom_dir}/tiers-only.json" _openai_oauth_auth_file)
if [[ "$resolved" == "${HOME}/.local/share/opencode/auth.json" ]]; then
	print_result "custom-restrictions: omitted auth file inherits framework default" 0
else
	print_result "custom-restrictions: omitted auth file inherits framework default" 1 "(got '$resolved')"
fi

# API-key auth stays unrestricted regardless of custom table.
printf '{"openai": {"type": "api", "key": "fake"}}' >"$AUTH_FILE"
_oauth_reset_caches
if AIDEVOPS_MODEL_ROUTING_TABLE="${custom_dir}/tiers-only.json" _chatgpt_oauth_denylist_check openai gpt-6.1-sol; then
	print_result "custom-restrictions: API-key auth not restricted" 1
else
	print_result "custom-restrictions: API-key auth not restricted" 0
fi
_oauth_reset_caches

rm -f "$AUTH_FILE"

# =============================================================================
# Static-auth presence must never execute credential configuration.
# All files and values below belong to this suite's synthetic HOME.
# =============================================================================
unset ANTHROPIC_API_KEY OPENAI_API_KEY GOOGLE_API_KEY GEMINI_API_KEY
mkdir -p "${HOME}/.config/aidevops"
static_auth_credentials="${HOME}/.config/aidevops/credentials.sh"
static_auth_expected=1
command -v node >/dev/null 2>&1 && static_auth_expected=0
cat >"$static_auth_credentials" <<'SH'
export OPENAI_API_KEY='synthetic-static-key'
printf unsafe >"${HOME}/static-auth-command-marker"
SH
output=$(
	gopass() { return 1; }
	_probe_has_static_auth_for_provider openai 2>/dev/null
)
rc=$?
if [[ "$rc" -eq "$static_auth_expected" && -z "$output" && ! -e "${HOME}/static-auth-command-marker" ]]; then
	print_result "static-auth: parses a literal without executing commands or printing the value" 0
else
	print_result "static-auth: parses a literal without executing commands or printing the value" 1
fi

cat >"$static_auth_credentials" <<'SH'
OPENAI_API_KEY=synthetic-static-key 2>"${HOME}/static-auth-redirection-marker"
SH
output=$(
	gopass() { return 1; }
	_probe_has_static_auth_for_provider openai 2>/dev/null
)
rc=$?
if [[ "$rc" -eq "$static_auth_expected" && -z "$output" && ! -e "${HOME}/static-auth-redirection-marker" ]]; then
	print_result "static-auth: treats redirections as data without executing them" 0
else
	print_result "static-auth: treats redirections as data without executing them" 1
fi

printf '%s\n' "OPENAI_API_KEY='synthetic-static-key'" >"$static_auth_credentials"
output=$(
	gopass() { return 1; }
	timeout_sec() {
		printf '%s' 'synthetic-partial-value'
		return 124
	}
	_probe_has_static_auth_for_provider openai 2>/dev/null
)
rc=$?
if [[ "$rc" -eq 1 && -z "$output" ]]; then
	print_result "static-auth: discards partial parser output on timeout" 0
else
	print_result "static-auth: discards partial parser output on timeout" 1
fi

output=$(
	export OPENAI_API_KEY=synthetic-env-key
	gopass() { return 1; }
	timeout_sec() { return 124; }
	_probe_has_static_auth_for_provider openai 2>/dev/null
)
rc=$?
if [[ "$rc" -eq 0 && -z "$output" ]]; then
	print_result "static-auth: environment presence does not depend on the file parser" 0
else
	print_result "static-auth: environment presence does not depend on the file parser" 1
fi

# =============================================================================
# GH#39475 — Source 5 shares the runtime pool resolver and usability allowlist
# =============================================================================
rm -f "$AUTH_FILE"
POOL_DIR="${TEST_ROOT}/pool"
mkdir -p "$POOL_DIR"
future_pool_ms=$(($(date +%s) * 1000 + 3600000))

printf '{"anthropic":[{"status":"active"}]}' >"${POOL_DIR}/active.json"
printf '{"anthropic":[{"status":"billing-error","cooldownUntil":%s},{"status":"billing-error"}]}' \
	"$future_pool_ms" >"${POOL_DIR}/billing.json"

result=$(AIDEVOPS_OPENCODE_PROFILE=v1 AIDEVOPS_OAUTH_POOL_FILE="${POOL_DIR}/active.json" resolve_api_key anthropic 2>/dev/null)
rc=$?
if [[ "$rc" -eq 0 && "$result" == "oauth-refresh-available" ]]; then
	print_result "pool: AIDEVOPS_OAUTH_POOL_FILE with active account is healthy" 0
else
	print_result "pool: AIDEVOPS_OAUTH_POOL_FILE with active account is healthy" 1 "(rc=$rc)"
fi

result=$(AIDEVOPS_OPENCODE_PROFILE=v1 AIDEVOPS_OAUTH_POOL_FILE="${POOL_DIR}/billing.json" resolve_api_key anthropic 2>/dev/null)
rc=$?
if [[ "$rc" -ne 0 && -z "$result" ]]; then
	print_result "pool: billing-error-only pool is not healthy" 0
else
	print_result "pool: billing-error-only pool is not healthy" 1 "(rc=$rc)"
fi

mkdir -p "${POOL_DIR}/v2root/auth"
cp "${POOL_DIR}/active.json" "${POOL_DIR}/v2root/auth/oauth-pool.json"
resolved=$(AIDEVOPS_OPENCODE_PROFILE=v2 AIDEVOPS_OPENCODE_V2_ROOT="${POOL_DIR}/v2root" oauth_pool_runtime_file)
if [[ "$resolved" == "${POOL_DIR}/v2root/auth/oauth-pool.json" ]]; then
	print_result "pool: v2 profile resolves AIDEVOPS_OPENCODE_V2_ROOT pool" 0
else
	print_result "pool: v2 profile resolves AIDEVOPS_OPENCODE_V2_ROOT pool" 1 "(got '$resolved')"
fi

# Source 5 is never consulted when auth.json exists (even without a usable entry).
printf '{}' >"$AUTH_FILE"
result=$(AIDEVOPS_OPENCODE_PROFILE=v1 AIDEVOPS_OAUTH_POOL_FILE="${POOL_DIR}/active.json" resolve_api_key anthropic 2>/dev/null)
rc=$?
if [[ "$rc" -ne 0 && -z "$result" ]]; then
	print_result "pool: Source 5 skipped when auth.json exists" 0
else
	print_result "pool: Source 5 skipped when auth.json exists" 1 "(rc=$rc)"
fi
rm -f "$AUTH_FILE"

# =============================================================================
# Summary
# =============================================================================
printf '\n%d test(s) run, %d failed\n' "$TESTS_RUN" "$TESTS_FAILED"
if [[ "$TESTS_FAILED" -eq 0 ]]; then
	exit 0
fi
exit 1
