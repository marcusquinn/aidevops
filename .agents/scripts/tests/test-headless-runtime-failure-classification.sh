#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-headless-runtime-failure-classification.sh — provider/runtime subtype fixtures.

set -u

if [[ -t 1 ]]; then
	TEST_GREEN=$'\033[0;32m'
	TEST_RED=$'\033[0;31m'
	TEST_BLUE=$'\033[0;34m'
	TEST_NC=$'\033[0m'
else
	TEST_GREEN="" TEST_RED="" TEST_BLUE="" TEST_NC=""
fi

TESTS_RUN=0
TESTS_FAILED=0

assert_eq() {
	local label="$1" expected="$2" actual="$3"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$expected" == "$actual" ]]; then
		echo "${TEST_GREEN}PASS${TEST_NC}: $label"
	else
		TESTS_FAILED=$((TESTS_FAILED + 1))
		echo "${TEST_RED}FAIL${TEST_NC}: $label"
		echo "  expected: $(printf '%q' "$expected")"
		echo "  got:      $(printf '%q' "$actual")"
	fi
	return 0
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURE_DIR="$(mktemp -d -t hrf-classify-XXXXXX)"
STATE_DIR="$FIXTURE_DIR/state"
STATE_DB="$STATE_DIR/headless-runtime-state.sqlite3"
METRICS_DIR="$FIXTURE_DIR/metrics"
METRICS_FILE="$METRICS_DIR/headless-runtime-metrics.jsonl"
OPENCODE_AUTH_FILE="$FIXTURE_DIR/auth.json"
OAUTH_POOL_HELPER="$FIXTURE_DIR/oauth-pool-helper.sh"

cleanup() {
	rm -rf "$FIXTURE_DIR"
	return 0
}
trap cleanup EXIT

# shellcheck source=../headless-runtime-lib.sh
source "$SCRIPT_DIR/headless-runtime-lib.sh"

write_fixture() {
	local name="$1" body="$2"
	local path="$FIXTURE_DIR/$name.log"
	printf '%s\n' "$body" >"$path"
	printf '%s' "$path"
	return 0
}

check_classification() {
	local label="$1" body="$2" expected_reason="$3" expected_provider_type="$4"
	local expected_status="$5" expected_runtime_type="$6" expected_source="$7"
	local path reason reason_file
	path=$(write_fixture "$label" "$body")
	reason_file="$FIXTURE_DIR/$label.reason"
	classify_failure_reason "$path" >"$reason_file"
	reason=$(<"$reason_file")
	assert_eq "$label reason" "$expected_reason" "$reason"
	assert_eq "$label provider_error_type" "$expected_provider_type" "${_failure_provider_error_type:-}"
	assert_eq "$label provider_status" "$expected_status" "${_failure_provider_status:-}"
	assert_eq "$label runtime_error_type" "$expected_runtime_type" "${_failure_runtime_error_type:-}"
	assert_eq "$label classification_source" "$expected_source" "${_failure_classification_source:-}"
	return 0
}

echo "${TEST_BLUE}=== headless runtime failure classification tests ===${TEST_NC}"

# Record only positively classified zero-activity failures, not general failures.
_HRFF_RUNNER_HEALTH_HELPER_OVERRIDE="$FIXTURE_DIR/health-helper"
export _HRFF_RUNNER_HEALTH_HELPER_OVERRIDE
# shellcheck disable=SC2016 # Variables are expanded by the fixture at runtime.
printf '%s\n' '#!/usr/bin/env bash' 'printf "%s\n" "$*" >>"$FIXTURE_HEALTH_LOG"' >"$_HRFF_RUNNER_HEALTH_HELPER_OVERRIDE"
chmod +x "$_HRFF_RUNNER_HEALTH_HELPER_OVERRIDE"
export FIXTURE_HEALTH_LOG="$FIXTURE_DIR/health.log"
_hrff_record_runner_health_failure issue-123 crash_during_startup
_hrff_record_runner_health_failure issue-123 worker_noop_zero_output
_hrff_record_runner_health_failure issue-123 crash_during_execution
assert_eq "only zero-activity startup outcomes recorded" "2" "$(wc -l <"$FIXTURE_HEALTH_LOG" | tr -d ' ')"
# GH#37597: a fresh dispatch's signing failure keeps the trip-at-1 signal; a
# continuation after an attempt with activity is recorded audit-only.
: >"$FIXTURE_HEALTH_LOG"
_HRW_PRIOR_ATTEMPT_ACTIVITY=0 _hrff_record_runner_health_failure issue-123 worker_signing_unavailable
_HRW_PRIOR_ATTEMPT_ACTIVITY=1 _hrff_record_runner_health_failure issue-123 worker_signing_unavailable
assert_eq "signing outcome attribution follows prior attempt activity" \
	"worker_signing_unavailable|worker_signing_unavailable_after_activity" \
	"$(cut -d' ' -f2 "$FIXTURE_HEALTH_LOG" | paste -sd'|' -)"
# GH#38481: a not-launched attempt counts as a missing runtime binary only with
# positive evidence: spawn attempted, runtime_command_missing, exit 127, no activity.
record_not_launched() {
	local reason="$1" launched="$2" runtime_type="$3" exit_status="$4" activity="$5" prior="$6"
	_WORKER_RUNTIME_LAUNCH_STARTED="$launched" _run_runtime_error_type="$runtime_type" \
		_run_exit_code="$exit_status" _run_activity_detected="$activity" \
		_HRW_PRIOR_ATTEMPT_ACTIVITY="$prior" \
		_hrff_record_runner_health_failure issue-123 "$reason"
	return 0
}
: >"$FIXTURE_HEALTH_LOG"
record_not_launched worker_not_launched 1 runtime_command_missing 127 0 0
assert_eq "evidenced missing runtime records worker_runtime_missing" \
	"worker_runtime_missing" "$(cut -d' ' -f2 "$FIXTURE_HEALTH_LOG" | paste -sd'|' -)"
: >"$FIXTURE_HEALTH_LOG"
record_not_launched worker_not_launched "" "" "" "" 0
record_not_launched worker_runtime_not_invoked 0 "" "" "" 0
record_not_launched worker_not_launched 1 runtime_permission_denied 127 0 0
record_not_launched worker_not_launched 1 runtime_command_missing 1 0 0
record_not_launched worker_not_launched 1 runtime_command_missing 127 1 0
record_not_launched worker_not_launched 1 runtime_command_missing 127 0 1
record_not_launched worker_not_launched 0 runtime_command_missing 127 0 0
record_not_launched worker_failed 1 runtime_command_missing 127 0 0
assert_eq "not-launched outcomes without complete runtime-missing evidence record nothing" \
	"0" "$(wc -l <"$FIXTURE_HEALTH_LOG" | tr -d ' ')"
# GH#42428: deterministic exit-86 prelaunch guards with zero activity record
# worker_prelaunch_guard; partial/noisy evidence records nothing.
: >"$FIXTURE_HEALTH_LOG"
record_not_launched worker_not_launched 1 runtime_profile_unconfigured 86 0 0
record_not_launched worker_runtime_not_invoked 1 worker_db_schema_init_failed 86 0 0
assert_eq "evidenced exit-86 prelaunch guards record worker_prelaunch_guard" \
	"worker_prelaunch_guard|worker_prelaunch_guard" "$(cut -d' ' -f2 "$FIXTURE_HEALTH_LOG" | paste -sd'|' -)"
: >"$FIXTURE_HEALTH_LOG"
record_not_launched worker_not_launched 1 runtime_profile_unconfigured 1 0 0
record_not_launched worker_not_launched 1 runtime_profile_unconfigured 86 1 0
record_not_launched worker_not_launched 1 runtime_profile_unconfigured 86 0 1
record_not_launched worker_not_launched 0 runtime_profile_unconfigured 86 0 0
record_not_launched worker_not_launched 1 unknown_guard_cause 86 0 0
assert_eq "incomplete exit-86 prelaunch evidence records nothing" \
	"0" "$(wc -l <"$FIXTURE_HEALTH_LOG" | tr -d ' ')"
# GH#42495: evidenced CLI flag rejection with zero activity records
# worker_runtime_cli_error and clears any stale canary-last-pass.
mkdir -p "$STATE_DIR"
printf '%s\n' "$(date +%s)" >"$STATE_DIR/canary-last-pass"
: >"$FIXTURE_HEALTH_LOG"
record_not_launched worker_not_launched 1 runtime_cli_flag_error 1 0 0
record_not_launched worker_not_launched 1 runtime_binary_profile_mismatch 86 0 0
assert_eq "evidenced CLI flag error and binary mismatch record runner-health signals" \
	"worker_runtime_cli_error|worker_prelaunch_guard" "$(cut -d' ' -f2 "$FIXTURE_HEALTH_LOG" | paste -sd'|' -)"
assert_eq "evidenced CLI flag error clears stale canary-last-pass" "absent" \
	"$([[ -f "$STATE_DIR/canary-last-pass" ]] && echo present || echo absent)"
: >"$FIXTURE_HEALTH_LOG"
record_not_launched worker_not_launched 1 runtime_cli_flag_error 0 0 0
record_not_launched worker_not_launched 1 runtime_cli_flag_error 1 1 0
record_not_launched worker_not_launched 1 runtime_cli_flag_error 1 0 1
record_not_launched worker_not_launched 0 runtime_cli_flag_error 1 0 0
assert_eq "incomplete CLI flag error evidence records nothing" \
	"0" "$(wc -l <"$FIXTURE_HEALTH_LOG" | tr -d ' ')"
# GH#42495: CLAIM_RELEASED cause preserves binary mismatch and CLI flag error.
assert_eq "not-launched cause preserves runtime_binary_profile_mismatch" \
	" cause=runtime_binary_profile_mismatch" \
	"$(_WORKER_PRELAUNCH_FAILURE_REASON=runtime_binary_profile_mismatch _hrff_not_launched_cause_field worker_not_launched)"
assert_eq "not-launched cause preserves runtime_cli_flag_error" \
	" cause=runtime_cli_flag_error" \
	"$(_WORKER_PRELAUNCH_FAILURE_REASON="" _run_runtime_error_type=runtime_cli_flag_error _hrff_not_launched_cause_field worker_not_launched)"

check_classification \
	"openai_rate_limit" \
	'{"provider":"openai","error":{"type":"rate_limit","message":"Too many requests"},"status":429}' \
	"rate_limit" "rate_limit" "429" "" "trusted_provider"

check_classification \
	"untrusted_tool_output_mentions_rate_limit" \
	'{"type":"tool-result","part":{"tool":"Read","output":"Documentation says rate limit text appears here"}}' \
	"local_error" "" "" "" "default_local"

# GH#40693: a compaction pin on a provider outside the worker's scoped auth is
# a local configuration failure; it must not back off the selected provider.
check_classification \
	"provider_credential_missing" \
	'{"type":"error","timestamp":1795030321561,"sessionID":"ses_x","error":{"name":"ProviderAuthError","data":{"providerID":"openai","message":"OpenAI API key is missing. Pass it using the '"'"'apiKey'"'"' parameter or the OPENAI_API_KEY environment variable."}}}' \
	"local_error" "" "" "provider_credential_missing" "local_runtime"

check_classification \
	"openai_server_error" \
	'{"provider":"openai","error":{"type":"server_error","message":"The server had an error"},"status":500}
session.processor error: undefined is not an object' \
	"provider_error" "server_error" "500" "" "trusted_provider"

check_classification \
	"openai_service_unavailable" \
	'{"provider":"openai","error":{"type":"server_error","message":"service unavailable"},"status":503}' \
	"provider_error" "server_error" "503" "" "trusted_provider"

check_classification \
	"auth_failure" \
	'OpenAI authentication failed: invalid API key; status 401 unauthorized' \
	"auth_error" "auth_error" "401" "" "trusted_provider"

check_classification \
	"gateway_forbidden" \
	'OpenAI provider error: Forbidden: request was blocked by a gateway or proxy' \
	"provider_error" "gateway_denied" "403" "" "trusted_provider"

check_classification \
	"opencode_html_gateway_denied" \
	'{"type":"error","error":{"name":"APIError","data":{"message":"Forbidden","statusCode":403,"isRetryable":false,"responseBody":"<!doctype html><title>Forbidden</title>"}}}' \
	"provider_error" "gateway_denied" "403" "" "trusted_provider"

check_classification \
	"opencode_json_access_denied" \
	'{"type":"error","error":{"name":"APIError","data":{"message":"Forbidden","statusCode":403,"isRetryable":false,"responseBody":"denied"}}}' \
	"access_denied" "access_denied" "403" "" "trusted_provider"

check_classification \
	"opencode_html_401_is_auth" \
	'{"type":"error","error":{"name":"APIError","data":{"message":"Unauthorized","statusCode":401,"isRetryable":false,"responseBody":"<!doctype html><title>Unauthorized</title>"}}}' \
	"auth_error" "auth_error" "401" "" "trusted_provider"

check_classification \
	"opencode_html_502_is_server_error" \
	'{"type":"error","error":{"name":"APIError","data":{"message":"Bad Gateway","statusCode":502,"isRetryable":true,"responseBody":"<!doctype html><title>Bad Gateway</title>"}}}' \
	"provider_error" "server_error" "502" "" "trusted_provider"

check_classification \
	"opencode_400_invalid_request_is_local_error" \
	'{"type":"error","error":{"name":"APIError","data":{"message":"messages.90.content.0.pdf.source.base64.data: The PDF specified was not valid.","statusCode":400,"isRetryable":false,"responseBody":"{\"type\":\"invalid_request_error\",\"error_code\":\"media_processing_failed\"}"}}}' \
	"local_error" "" "" "invalid_request_content" "local_runtime"

check_classification \
	"opencode_403_rate_text_remains_access_denied" \
	'{"type":"error","error":{"name":"APIError","data":{"message":"Rate limit policy forbids this model","statusCode":403,"isRetryable":false,"responseBody":"denied"}}}' \
	"access_denied" "access_denied" "403" "" "trusted_provider"

check_classification \
	"opencode_last_structured_error_is_authoritative" \
	'{"type":"error","error":{"name":"APIError","data":{"message":"Forbidden","statusCode":403,"isRetryable":false,"responseBody":"denied"}}}
{"type":"error","error":{"name":"APIError","data":{"message":"Bad Gateway","statusCode":502,"isRetryable":true,"responseBody":"upstream unavailable"}}}' \
	"provider_error" "server_error" "502" "" "trusted_provider"

# OpenCode v2 provider.* top-level events: model-scoped failover and auth backoff.
check_classification \
	"opencode_v2_provider_no_route" \
	'{"type":"error","error":{"type":"provider.no-route","message":"Model unavailable: example/model"}}' \
	"model_unavailable" "model_unavailable" "404" "" "trusted_provider"

check_classification \
	"opencode_v2_provider_auth_missing_scope" \
	'{"type":"error","error":{"type":"provider.auth","message":"You have insufficient permissions for this operation. Missing scopes: api.responses.write."}}' \
	"auth_error" "auth_error" "401" "" "trusted_provider"

check_classification \
	"opencode_v2_provider_auth_permission_denied" \
	'{"type":"error","error":{"type":"provider.auth","message":"Permission denied"}}' \
	"auth_error" "auth_error" "401" "" "trusted_provider"

# GH#42911: any top-level OpenCode v2 provider.auth event (including Anthropic
# 401 x-api-key failures) classifies as auth_error, while quoted tool output stays local_error.
check_classification \
	"opencode_v2_provider_auth_x_api_key" \
	'{"type":"error","error":{"type":"provider.auth","message":"Anthropic error: x-api-key header is required"}}' \
	"auth_error" "auth_error" "401" "" "trusted_provider"

check_classification \
	"opencode_v2_provider_auth_in_tool_output_ignored" \
	'{"type":"tool_use","part":{"state":{"output":"{\"type\":\"error\",\"error\":{\"type\":\"provider.auth\",\"message\":\"x-api-key header is required\"}}"}}}' \
	"local_error" "" "" "" "default_local"

check_classification \
	"opencode_v2_provider_other_kind" \
	'{"type":"error","error":{"type":"provider.timeout","message":"upstream timed out"}}' \
	"provider_error" "api_error" "none" "" "trusted_provider"

check_classification \
	"opencode_v2_provider_event_in_tool_output_ignored" \
	'{"type":"tool_use","part":{"state":{"output":"{\"type\":\"error\",\"error\":{\"type\":\"provider.no-route\",\"message\":\"Model unavailable: x/y\"}}"}}}' \
	"local_error" "" "" "" "default_local"

# GH#42649: OpenCode v1 APIError HTTP 404 "Model unavailable" and trusted
# plaintext gateway 404 lines classify as model_unavailable; 403 stays
# access_denied and untrusted prose stays default_local.
check_classification \
	"opencode_v1_gateway_404_model_unavailable" \
	'{"type":"error","error":{"name":"APIError","data":{"message":"Model unavailable","statusCode":404,"isRetryable":false,"responseBody":"{\"error\":\"Model unavailable\"}"}}}' \
	"model_unavailable" "model_unavailable" "404" "" "trusted_provider"

check_classification \
	"opencode_v1_gateway_404_model_unavailable_code" \
	'{"type":"error","error":{"name":"APIError","data":{"message":"Not Found","statusCode":404,"responseBody":"{\"error\":{\"code\":\"model_unavailable\"}}"}}}' \
	"model_unavailable" "model_unavailable" "404" "" "trusted_provider"

check_classification \
	"opencode_v1_403_model_unavailable_stays_access_denied" \
	'{"type":"error","error":{"name":"APIError","data":{"message":"Model unavailable","statusCode":403,"responseBody":"forbidden"}}}' \
	"access_denied" "access_denied" "403" "" "trusted_provider"

check_classification \
	"trusted_plaintext_gateway_404_model_unavailable" \
	'Provider returned HTTP 404: Model unavailable' \
	"model_unavailable" "model_unavailable" "404" "" "trusted_provider"

check_classification \
	"trusted_opencode_error_log_provider_no_route" \
	'timestamp=2026-12-11T16:00:00Z level=error providerID=opencode-go message="provider.no-route: Model unavailable: opencode-go/deepseek-v4.1-flash"' \
	"model_unavailable" "model_unavailable" "404" "" "trusted_provider"

# GH#43693: OpenCode ProviderModelNotFoundError and line-anchored CLI stderr
# 'Model not found: provider/model' classify as model_unavailable (404), while
# quoted tool output and untrusted prose remain local_error / default_local.
check_classification \
	"opencode_cli_model_not_found_with_suggestion" \
	'Model not found: openai/gpt-6.2-terra. Did you mean: gpt-5.6-terra, gpt-5.6-terra-fast, gpt-5.6-terra-flex?
[WORKER_EXIT_DIAGNOSTICS] cause=local_error provider_error_type=none classification_source=default_local' \
	"model_unavailable" "model_unavailable" "404" "" "trusted_provider"

check_classification \
	"opencode_plaintext_provider_model_not_found_error" \
	'Error: ProviderModelNotFoundError: openai/gpt-6.2-terra' \
	"model_unavailable" "model_unavailable" "404" "" "trusted_provider"

check_classification \
	"opencode_structured_provider_model_not_found_error" \
	'{"type":"error","error":{"name":"ProviderModelNotFoundError","data":{"providerID":"openai","modelID":"gpt-6.2-terra"}}}' \
	"model_unavailable" "model_unavailable" "404" "" "trusted_provider"

check_classification \
	"opencode_error_log_provider_model_not_found" \
	'timestamp=2026-12-24T20:30:00Z level=error providerID=openai message="ProviderModelNotFoundError: Model not found: openai/gpt-6.2-terra"' \
	"model_unavailable" "model_unavailable" "404" "" "trusted_provider"

# GH#43919: OpenCode 1.19.6 wraps missing models in UnknownError JSON (followed
# by a generic UnknownError server wrapper) and emits logfmt stderr with
# error="ProviderModelNotFoundError: ...". Both classify as model_unavailable
# while tool-quoted output, unanchored messages, and prose remain default_local.
check_classification \
	"opencode_unknown_error_model_not_found" \
	'{"type": "error", "timestamp": 1798714962925, "error": {"name": "UnknownError", "data": {"message": "Model not found: openai/gpt-6.2-terra. Did you mean: gpt-5.6-terra, gpt-5.6-terra-fast, gpt-5.6-terra-flex?"}}}' \
	"model_unavailable" "model_unavailable" "404" "" "trusted_provider"

check_classification \
	"opencode_unknown_error_model_not_found_followed_by_server_wrapper" \
	'{"type": "error", "timestamp": 1798714962925, "error": {"name": "UnknownError", "data": {"message": "Model not found: openai/gpt-6.2-terra. Did you mean: gpt-5.6-terra, gpt-5.6-terra-fast, gpt-5.6-terra-flex?"}}}
{"type": "error", "timestamp": 1798714962926, "error": {"name": "UnknownError", "data": {"message": "Unexpected server error. Check server logs for details."}}}' \
	"model_unavailable" "model_unavailable" "404" "" "trusted_provider"

check_classification \
	"opencode_error_log_run_failed_provider_model_not_found" \
	'timestamp=2026-12-31T11:02:42.942Z level=ERROR run=e4362ad0 message=failed ref=err_134abd9d error="ProviderModelNotFoundError: Model not found: openai/gpt-6.2-terra. Did you mean: gpt-5.6-terra, gpt-5.6-terra-fast, gpt-5.6-terra-flex?"' \
	"model_unavailable" "model_unavailable" "404" "" "trusted_provider"

check_classification \
	"opencode_unknown_error_model_not_found_in_tool_output_ignored" \
	'{"type":"tool_use","part":{"state":{"output":"{\"type\":\"error\",\"error\":{\"name\":\"UnknownError\",\"data\":{\"message\":\"Model not found: openai/gpt-6.2-terra. Did you mean: gpt-5.6-terra?\"}}}"}}}' \
	"local_error" "" "" "" "default_local"

check_classification \
	"opencode_unknown_error_unanchored_model_not_found_ignored" \
	'{"type":"error","error":{"name":"UnknownError","data":{"message":"Tool reported: Model not found: openai/gpt-6.2-terra."}}}' \
	"local_error" "" "" "" "default_local"

check_classification \
	"opencode_error_log_run_failed_in_tool_output_ignored" \
	'{"type":"tool_use","part":{"state":{"output":"timestamp=2026-12-31T11:02:42.942Z level=ERROR run=e4362ad0 message=failed ref=err_134abd9d error=\"ProviderModelNotFoundError: Model not found: openai/gpt-6.2-terra\""}}}' \
	"local_error" "" "" "" "default_local"

check_classification \
	"untrusted_prose_error_log_provider_model_not_found_ignored" \
	'Docs example: timestamp=2026-12-31T11:02:42.942Z level=ERROR run=e4362ad0 message=failed error="ProviderModelNotFoundError: Model not found: openai/gpt-6.2-terra"' \
	"local_error" "" "" "" "default_local"

# GH#43935: Logfmt ProviderModelNotFoundError matching must require the
# top-level error field on a level=error line, ignoring embedded tokens in
# quoted message values, escaped quotes, similarly named fields, or non-error
# levels.
check_classification \
	"opencode_error_log_embedded_error_in_quoted_message_ignored" \
	'timestamp=2026-12-31T11:02:42Z level=ERROR message="Tool reported error=ProviderModelNotFoundError: openai/gpt-6.2-terra" error="LocalError: failed to write file"' \
	"local_error" "" "" "" "default_local"

check_classification \
	"opencode_error_log_previous_error_field_ignored" \
	'timestamp=2026-12-31T11:02:42Z level=ERROR previous-error="ProviderModelNotFoundError: Model not found: openai/gpt-6.2-terra" error="LocalError: failed"' \
	"local_error" "" "" "" "default_local"

check_classification \
	"opencode_error_log_escaped_quote_in_message_ignored" \
	'timestamp=2026-12-31T11:02:42Z level=ERROR message="Tool reported \"error=ProviderModelNotFoundError: openai/gpt-6.2-terra\"" error="LocalError: failed"' \
	"local_error" "" "" "" "default_local"

check_classification \
	"opencode_info_log_with_embedded_level_error_ignored" \
	'timestamp=2026-12-31T11:02:42Z level=INFO message="level=error" error="ProviderModelNotFoundError: Model not found: openai/gpt-6.2-terra"' \
	"local_error" "" "" "" "default_local"

check_classification \
	"opencode_error_log_single_quoted_provider_model_not_found" \
	"timestamp=2026-12-31T11:02:42Z level=ERROR error='ProviderModelNotFoundError: Model not found: openai/gpt-6.2-terra'" \
	"model_unavailable" "model_unavailable" "404" "" "trusted_provider"

check_classification \
	"opencode_model_not_found_in_tool_output_ignored" \
	'{"type":"tool_use","part":{"state":{"output":"Model not found: openai/gpt-6.2-terra. Did you mean: gpt-5.6-terra?"}}}' \
	"local_error" "" "" "" "default_local"

check_classification \
	"opencode_structured_model_not_found_in_tool_output_ignored" \
	'{"type":"tool_use","part":{"state":{"output":"{\"type\":\"error\",\"error\":{\"name\":\"ProviderModelNotFoundError\",\"data\":{\"providerID\":\"openai\",\"modelID\":\"gpt-6.2-terra\"}}}"}}}' \
	"local_error" "" "" "" "default_local"

check_classification \
	"untrusted_prose_model_not_found_ignored" \
	'Docs example: Model not found: openai/gpt-6.2-terra.' \
	"local_error" "" "" "" "default_local"

check_classification \
	"public_triage_oauth_model_not_found_note_stays_default_local" \
	'Public triage provider authentication unavailable: Anthropic OAuth requires the plugin disabled by OPENCODE_PURE (Model not found)' \
	"local_error" "" "" "" "default_local"

# GH#43965: OpenCode V2 CLI emits ANSI-colored 'Error: Model unavailable:
# <provider>/<model>' (and bare 'Model unavailable' on missing custom models).
# Classify those line-anchored stderr lines as model_unavailable (404) while
# keeping tool-quoted strings and unanchored prose as default_local.
check_classification \
	"opencode_v2_cli_ansi_model_unavailable" \
	$'\033[91m\033[1mError: \033[0mModel unavailable: openai/gpt-6.3-astra' \
	"model_unavailable" "model_unavailable" "404" "" "trusted_provider"

check_classification \
	"opencode_v2_cli_plain_error_model_unavailable" \
	'Error: Model unavailable: openai/gpt-6.3-astra' \
	"model_unavailable" "model_unavailable" "404" "" "trusted_provider"

check_classification \
	"opencode_v2_cli_bare_model_unavailable_with_id" \
	'Model unavailable: openai/gpt-6.3-astra' \
	"model_unavailable" "model_unavailable" "404" "" "trusted_provider"

check_classification \
	"opencode_v2_cli_bare_model_unavailable" \
	'Model unavailable' \
	"model_unavailable" "model_unavailable" "404" "" "trusted_provider"

check_classification \
	"opencode_v2_model_unavailable_in_tool_output_ignored" \
	'{"type":"tool_use","part":{"state":{"output":"Error: Model unavailable: openai/gpt-6.3-astra"}}}' \
	"local_error" "" "" "" "default_local"

check_classification \
	"untrusted_prose_v2_model_unavailable_ignored" \
	'Docs example: Error: Model unavailable: openai/gpt-6.3-astra' \
	"local_error" "" "" "" "default_local"

check_classification \
	"ansi_prefixed_json_tool_output_ignored" \
	$'\033[0m{"type":"tool_use","part":{"state":{"output":"token refresh failed"}}}' \
	"local_error" "" "" "" "default_local"

# GH#42875: Codex / ChatGPT usage_limit_reached, provider.quota, usage_not_included,
# and AI.Error.QuotaExceeded classify as quota_exceeded (429), while untrusted
# tool output carrying the same strings stays local_error.
check_classification \
	"opencode_v2_provider_quota" \
	'{"type":"error","error":{"type":"provider.quota","message":"The usage limit has been reached","provider":"openai","resets_at":1776042718,"resets_in_seconds":604800}}' \
	"quota_exceeded" "quota_exceeded" "429" "" "trusted_provider"

check_classification \
	"opencode_v1_codex_429_usage_limit_reached" \
	'{"type":"error","error":{"name":"APIError","data":{"message":"The usage limit has been reached","statusCode":429,"isRetryable":false,"responseBody":"{\"error\":{\"type\":\"usage_limit_reached\",\"message\":\"The usage limit has been reached\",\"plan_type\":\"plus\",\"resets_at\":1776042718,\"resets_in_seconds\":604800}}"}}}' \
	"quota_exceeded" "quota_exceeded" "429" "" "trusted_provider"

check_classification \
	"opencode_codex_direct_usage_limit_reached" \
	'{"type":"error","error":{"type":"usage_limit_reached","message":"The usage limit has been reached","plan_type":"plus","resets_at":1776042718,"resets_in_seconds":604800}}' \
	"quota_exceeded" "quota_exceeded" "429" "" "trusted_provider"

check_classification \
	"opencode_error_log_ai_error_quota_exceeded" \
	'timestamp=2026-04-12T01:05:18Z level=error providerID=openai message="AI.Error.QuotaExceeded: The usage limit has been reached"' \
	"quota_exceeded" "quota_exceeded" "429" "" "trusted_provider"

check_classification \
	"opencode_codex_usage_not_included_429" \
	'{"type":"error","error":{"name":"APIError","data":{"message":"Usage not included","statusCode":429,"responseBody":"{\"error\":{\"type\":\"usage_not_included\",\"message\":\"Usage not included in plan\"}}"}}}' \
	"quota_exceeded" "quota_exceeded" "429" "" "trusted_provider"

check_classification \
	"opencode_codex_quota_in_tool_output_ignored" \
	'{"type":"tool_use","part":{"state":{"output":"{\"type\":\"error\",\"error\":{\"type\":\"usage_limit_reached\",\"message\":\"The usage limit has been reached\",\"resets_in_seconds\":604800}}"}}}' \
	"local_error" "" "" "" "default_local"

check_classification \
	"opencode_wrapper_name_with_provider_quota_type" \
	'{"type":"error","error":{"name":"WrapperError","type":"provider.quota","message":"Plan quota reached"}}' \
	"quota_exceeded" "quota_exceeded" "429" "" "trusted_provider"

assert_eq "quota_exceeded retry class is retryable_infrastructure" "retryable_infrastructure" \
	"$(_hrff_retry_class_for_reason "quota_exceeded" "0")"

check_classification \
	"trusted_plaintext_403_model_unavailable_stays_access_denied" \
	'Provider returned HTTP 403: Model unavailable' \
	"access_denied" "access_denied" "403" "" "trusted_provider"

check_classification \
	"untrusted_plaintext_404_model_unavailable_ignored" \
	'Docs example: HTTP 404 Model unavailable' \
	"local_error" "" "" "" "default_local"

check_classification \
	"untrusted_provider_note_mentions_403" \
	'Provider documentation note: clients can receive 403 Forbidden responses.' \
	"local_error" "" "" "" "default_local"

check_classification \
	"opencode_sqlite_crash" \
	'failed to list snapshot files in /tmp/opencode/snapshot
fatal: not a git repository
SQLiteError: disk I/O error' \
	"local_error" "" "" "opencode_sqlite_io" "opencode_runtime"

# GH#41341: recognize only the runtime error envelope, including its generic
# server wrapper. Quoted tool results and unrelated local failures must not retry.
statement_event='{"type":"error","sessionID":"ses_statement","error":{"name":"UnknownError","data":{"message":"Failed to execute statement"}}}'
server_wrapper='{"type":"error","error":{"name":"UnknownError","data":{"message":"Unexpected server error. Check server logs for details.","ref":"err_fixture"}}}'
check_classification "opencode_statement" "$statement_event" \
	"local_error" "" "" "opencode_statement_failure" "opencode_runtime"
check_classification "opencode_statement_wrapped" "$statement_event
$server_wrapper" "local_error" "" "" "opencode_statement_failure" "opencode_runtime"
check_classification "generic_server_wrapper" "$server_wrapper" \
	"local_error" "" "" "" "default_local"
check_classification "quoted_statement_tool_result" \
	'{"type":"tool-result","part":{"output":"Failed to execute statement"}}' \
	"local_error" "" "" "" "default_local"
check_classification "plain_statement_text" 'Failed to execute statement' \
	"local_error" "" "" "" "default_local"
check_classification "statement_then_different_error" "$statement_event
{\"type\":\"error\",\"error\":{\"name\":\"UnknownError\",\"data\":{\"message\":\"unrelated crash\"}}}" \
	"local_error" "" "" "" "default_local"
check_classification "statement_then_activity" "$statement_event
{\"type\":\"text\",\"sessionID\":\"ses_statement\",\"text\":\"recovered\"}" \
	"local_error" "" "" "" "default_local"
check_classification "statement_with_disk_failure" "$statement_event
SQLiteError: disk I/O error" "local_error" "" "" "opencode_sqlite_io" "opencode_runtime"

check_classification \
	"local_runtime_missing_command" \
	'Error: spawn opencode ENOENT' \
	"local_error" "" "" "runtime_command_missing" "local_runtime"

check_classification \
	"local_runtime_missing_command_reversed_spawn_order" \
	'ENOENT: no such file or directory, spawn opencode' \
	"local_error" "" "" "runtime_command_missing" "local_runtime"

# GH#43258: an unanswerable headless input request is its own runtime type even
# when tool output elsewhere in the transcript quotes ENOENT text, and tool
# output alone never establishes a missing runtime command.
input_cancel_event='{"type":"error","sessionID":"ses_cancel","error":{"name":"UnknownError","data":{"message":"Cancelled a request for input this run cannot answer: Web Search"}}}'
enoent_tool_event='{"type":"tool_use","part":{"tool":"bash","state":{"output":"sed: /tmp/opencode/news.txt: No such file or directory\ncurl: command not found\nspawn x ENOENT"}}}'
check_classification "input_request_cancelled" "$enoent_tool_event
$input_cancel_event" "local_error" "" "" "runtime_input_request_cancelled" "opencode_runtime"
assert_eq "input_request_cancelled pattern names the tool" \
	"input_request_cancelled:web_search" "${_failure_classification_pattern:-}"
check_classification "enoent_only_in_tool_output" "$enoent_tool_event" \
	"local_error" "" "" "" "default_local"
check_classification "input_request_quoted_in_tool_output" \
	'{"type":"tool_use","part":{"state":{"output":"Cancelled a request for input this run cannot answer: Web Search"}}}' \
	"local_error" "" "" "" "default_local"
eval "$(sed -n '/^_derive_worker_failure_evidence_special() {/,/^}/p;/^_derive_worker_failure_evidence() {/,/^}/p' \
	"$SCRIPT_DIR/headless-runtime-helper.sh")"
evidence_fields=$(_run_runtime_error_type="runtime_input_request_cancelled" \
	_derive_worker_failure_evidence "local_error" "1" "1" "natural" "local_error")
assert_eq "input_request_cancelled next_action is not retry-if-transient" \
	"runtime_input_request_cancelled	grant_tool_permission_or_adjust_prompt" "$evidence_fields"

check_classification \
	"local_runtime_permission_denied" \
	'bash: /tmp/aidevops-worker/run.sh: Permission denied' \
	"local_error" "" "" "runtime_permission_denied" "local_runtime"

check_classification \
	"local_runtime_storage_full" \
	'OSError: [Errno 28] No space left on device while writing worker log' \
	"local_error" "" "" "runtime_storage_full" "local_runtime"

# GH#41346: a lifecycle admission denial for registry contention (exit 75) is a
# transient launch deferral, not a worker failure. Only the contention category
# qualifies; every other denial stays a hard local failure.
check_classification_with_exit() {
	local label="$1" body="$2" exit_status="$3" expected_reason="$4"
	local path reason_file
	path=$(write_fixture "$label" "$body")
	reason_file="$FIXTURE_DIR/$label.reason"
	classify_failure_reason "$path" "$exit_status" >"$reason_file"
	assert_eq "$label reason" "$expected_reason" "$(<"$reason_file")"
	return 0
}

admission_denied='[worker-lifecycle] admission-denied reason=OperationalError code=database-locked category=contention'
admission_excerpt="[SANDBOX] [INFO] Child exited 75 — captured stderr (101B)
$admission_denied
[WORKER_EXIT_DIAGNOSTICS] exit_code=75 model=openai/gpt-6.1 role=worker session_key=issue-41346
[WORKER_EXIT_DIAGNOSTICS] structured exit_code=75 kill_reason=natural session_key=issue-41346
[WORKER_EXIT_DIAGNOSTICS] classification=pending (exit_code=75)"
check_classification "admission_contention_excerpt" "$admission_excerpt" \
	"admission_contention" "" "" "" "worker_lifecycle_admission"
assert_eq "admission_contention classification pattern" "admission_denied_contention" \
	"${_failure_classification_pattern:-}"
check_classification_with_exit "admission_contention_explicit_exit" "$admission_denied" 75 "admission_contention"
check_classification_with_exit "admission_contention_wrong_explicit_exit" "$admission_excerpt" 1 "local_error"
check_classification "admission_contention_without_exit_evidence" "$admission_denied" \
	"local_error" "" "" "" "default_local"
check_classification "admission_incomplete_context_stays_local" "[worker-lifecycle] admission-denied reason=incomplete-or-excluded-context
[WORKER_EXIT_DIAGNOSTICS] exit_code=75 model=m role=worker session_key=issue-1" \
	"local_error" "" "" "" "default_local"
check_classification_with_exit "admission_entry_unavailable_stays_local" \
	"[worker-lifecycle] admission-denied reason=entry-or-state-unavailable" 75 "local_error"
check_classification_with_exit "admission_permission_category_stays_local" \
	"[worker-lifecycle] admission-denied reason=OperationalError code=database-readonly category=permission" 75 "local_error"
check_classification_with_exit "admission_quoted_in_tool_output_stays_local" \
	'{"type":"tool-result","part":{"output":"[worker-lifecycle] admission-denied reason=OperationalError code=database-locked category=contention"}}' 75 "local_error"

# GH#42428: anchored exit-86 prelaunch guard diagnostics classify to the named
# guard cause instead of local_error / default_local; tool-quoted text does not.
prelaunch_excerpt="[WORKER_EXIT_DIAGNOSTICS] prelaunch_guard=runtime_profile_unconfigured exit_code=86 detail=OpenCode V2 runtime profile is unconfigured
[WORKER_EXIT_DIAGNOSTICS] exit_code=86 model=anthropic/claude-sonnet-5-5 role=worker session_key=issue-42428
[WORKER_EXIT_DIAGNOSTICS] cause=runtime_profile_unconfigured (prelaunch guard exit_code=86)"
check_classification "prelaunch_guard_v2_unconfigured" "$prelaunch_excerpt" \
	"runtime_profile_unconfigured" "" "" "runtime_profile_unconfigured" "prelaunch_guard"
check_classification_with_exit "prelaunch_guard_explicit_exit_86" "$prelaunch_excerpt" 86 "runtime_profile_unconfigured"
check_classification_with_exit "prelaunch_guard_wrong_exit_stays_local" "$prelaunch_excerpt" 1 "local_error"
check_classification_with_exit "prelaunch_guard_quoted_in_tool_output_stays_local" \
	'{"type":"tool-result","part":{"output":"[WORKER_EXIT_DIAGNOSTICS] prelaunch_guard=runtime_profile_unconfigured exit_code=86"}}' 86 "local_error"

# GH#42495: anchored top-level CLI flag rejections classify as runtime_cli_flag_error;
# JSON-embedded tool output and exit 0 stay default_local.
opencode_v2_flag_excerpt="ERRORS
  Unrecognized flag: --dir in command opencode run
  Unrecognized flag: --variant in command opencode run
[WORKER_EXIT_DIAGNOSTICS] exit_code=1 model=anthropic/claude-sonnet-5-5 role=worker session_key=issue-42467"
check_classification "opencode_v2_unrecognized_flag" "$opencode_v2_flag_excerpt" \
	"local_error" "" "" "runtime_cli_flag_error" "local_runtime"
opencode_v1_unknown_arg="opencode run [message..]
Options:
  -h, --help  show help
Unknown argument: --standalone"
check_classification "opencode_v1_unknown_argument" "$opencode_v1_unknown_arg" \
	"local_error" "" "" "runtime_cli_flag_error" "local_runtime"
check_classification "claude_cli_unknown_option" "error: unknown option '--cwd'" \
	"local_error" "" "" "runtime_cli_flag_error" "local_runtime"
check_classification "quoted_unrecognized_flag_in_tool_output" \
	'{"type":"tool-result","part":{"output":"Unrecognized flag: --dir in command opencode run"}}' \
	"local_error" "" "" "" "default_local"
flag_path=$(write_fixture "flag_zero_exit" "$opencode_v2_flag_excerpt")
classify_failure_reason "$flag_path" "0" >/dev/null
assert_eq "cli flag error ignored when exit code is 0" "default_local" "${_failure_classification_source:-}"

empty_canary_path=$(write_fixture "empty_canary" "")
assert_eq "empty canary output is inconclusive" "inconclusive" \
	"$(_classify_canary_failure_reason "$empty_canary_path" "1")"
generic_canary_path=$(write_fixture "generic_canary" "unexpected canary response")
assert_eq "generic canary output is inconclusive" "inconclusive" \
	"$(_classify_canary_failure_reason "$generic_canary_path" "1")"
runtime_canary_path=$(write_fixture "runtime_canary" "Error: spawn opencode ENOENT")
assert_eq "explicit local runtime canary failure stays hard" "local_error" \
	"$(_classify_canary_failure_reason "$runtime_canary_path" "1")"

mkdir -p "$METRICS_DIR"
append_runtime_metric "worker" "issue-22379" "openai/gpt-5.5" "openai" \
	"provider_error" "1" "provider_error" "1" "1234" "22379" "marcusquinn/aidevops" \
	"$FIXTURE_DIR/work" "$FIXTURE_DIR/openai_server_error.log" "ses_test" \
	"server_error" "500" "" "output_pattern"

assert_eq "metric provider_error_type persisted" "server_error" \
	"$(jq -r '.provider_error_type' "$METRICS_FILE")"
assert_eq "metric provider_status persisted" "500" \
	"$(jq -r '.provider_status' "$METRICS_FILE")"
assert_eq "metric classification_source persisted" "output_pattern" \
	"$(jq -r '.classification_source' "$METRICS_FILE")"
assert_eq "access denied is retryable infrastructure without provider rotation" \
	"$_HRFF_RETRY_CLASS_INFRASTRUCTURE" "$(_hrff_retry_class_for_reason "access_denied" "0")"
assert_eq "access denied remains infrastructure after session creation" \
	"$_HRFF_RETRY_CLASS_INFRASTRUCTURE" "$(_hrff_retry_class_for_reason "access_denied" "1")"
assert_eq "authentication failure is retryable infrastructure without a session" \
	"$_HRFF_RETRY_CLASS_INFRASTRUCTURE" "$(_hrff_retry_class_for_reason "auth_error" "0")"
assert_eq "authentication failure remains infrastructure after session creation" \
	"$_HRFF_RETRY_CLASS_INFRASTRUCTURE" "$(_hrff_retry_class_for_reason "auth_error" "1")"
assert_eq "terminated worker remains retryable infrastructure after session creation" \
	"$_HRFF_RETRY_CLASS_INFRASTRUCTURE" "$(_hrff_retry_class_for_reason "signal_terminated_continue" "1")"
assert_eq "watchdog hard kill remains retryable infrastructure after session creation" \
	"$_HRFF_RETRY_CLASS_INFRASTRUCTURE" "$(_hrff_retry_class_for_reason "watchdog_stall_killed" "1")"
assert_eq "permission request remains a maintainer gate" \
	"$_HRFF_RETRY_CLASS_MAINTAINER_GATE" "$(_hrff_retry_class_for_reason "permission_required" "1")"
assert_eq "unknown session-bearing failure remains remediation" \
	"$_HRFF_RETRY_CLASS_REMEDIATION" "$(_hrff_retry_class_for_reason "context_exhausted" "1")"
assert_eq "admission contention is retryable infrastructure without a session" \
	"$_HRFF_RETRY_CLASS_INFRASTRUCTURE" "$(_hrff_retry_class_for_reason "admission_contention" "0")"
assert_eq "admission contention stays infrastructure with session evidence" \
	"$_HRFF_RETRY_CLASS_INFRASTRUCTURE" "$(_hrff_retry_class_for_reason "admission_contention" "1")"
assert_eq "prelaunch guard is retryable infrastructure without a session" \
	"$_HRFF_RETRY_CLASS_INFRASTRUCTURE" "$(_hrff_retry_class_for_reason "runtime_profile_unconfigured" "0")"
assert_eq "binary profile mismatch is retryable infrastructure without a session" \
	"$_HRFF_RETRY_CLASS_INFRASTRUCTURE" "$(_hrff_retry_class_for_reason "runtime_binary_profile_mismatch" "0")"
assert_eq "profile helper incompatibility is retryable infrastructure without a session" \
	"$_HRFF_RETRY_CLASS_INFRASTRUCTURE" "$(_hrff_retry_class_for_reason "runtime_profile_helper_incompatible" "0")"
assert_eq "runtime config invalid is retryable infrastructure without a session" \
	"$_HRFF_RETRY_CLASS_INFRASTRUCTURE" "$(_hrff_retry_class_for_reason "runtime_config_invalid" "0")"
assert_eq "runtime CLI flag error is retryable infrastructure without a session" \
	"$_HRFF_RETRY_CLASS_INFRASTRUCTURE" "$(_hrff_retry_class_for_reason "runtime_cli_flag_error" "0")"

# GH#41346: a launcher deferral never reached the provider, so no model backs off.
backoff_details=$(write_fixture "backoff_details" "$admission_denied")
backoff_calls_file="$FIXTURE_DIR/backoff.calls"
: >"$backoff_calls_file"
(
	db_query() { printf 'write\n' >>"$backoff_calls_file"; return 0; }
	get_auth_signature() { return 0; }
	_headless_private_workload_enabled() { return 1; }
	parse_retry_after_seconds() { printf '0'; return 0; }
	record_provider_backoff "openai" "admission_contention" "$backoff_details" "openai/gpt-6.1" 1
	record_provider_backoff "openai" "runtime_profile_unconfigured" "$backoff_details" "openai/gpt-6.1" 1
)
assert_eq "admission contention and prelaunch guards record no provider backoff" "0" \
	"$(wc -l <"$backoff_calls_file" | tr -d ' ')"
(
	db_query() { printf 'write\n' >>"$backoff_calls_file"; return 0; }
	get_auth_signature() { return 0; }
	_headless_private_workload_enabled() { return 1; }
	parse_retry_after_seconds() { printf '0'; return 0; }
	record_provider_backoff "openai" "provider_error" "$backoff_details" "openai/gpt-6.1" 1
)
assert_eq "provider_error control still records provider backoff" "1" \
	"$(wc -l <"$backoff_calls_file" | tr -d ' ')"

# GH#41346: the failed-run release names a not-launched cause, and the
# failure never counts toward the issue's fast-fail or no_work breaker.
(
	_HRW_REASON_NOT_LAUNCHED="worker_not_launched"
	_HRW_RESULT_WATCHDOG_STALL_KILLED="watchdog_stall_killed"
	_HRW_REASON_WATCHDOG_HARD_KILL_STALL="watchdog_kill:hard_kill_stall"
	# shellcheck source=../headless-runtime-worker-finish.sh
	source "$SCRIPT_DIR/headless-runtime-worker-finish.sh"
	_run_failure_reason="admission_contention"
	_run_result_label="admission_contention"
	printf 'admission=%s\n' "$(_hrw_failed_run_release_reason)"
	_run_failure_reason="runtime_profile_unconfigured"
	_run_result_label="runtime_profile_unconfigured"
	printf 'prelaunch=%s\n' "$(_hrw_failed_run_release_reason)"
	_run_failure_reason="local_error"
	_run_result_label="local_error"
	printf 'local=%s\n' "$(_hrw_failed_run_release_reason)"
) >"$FIXTURE_DIR/release-reasons.txt"
assert_eq "admission contention releases as not launched" "admission=worker_not_launched" \
	"$(sed -n 1p "$FIXTURE_DIR/release-reasons.txt")"
assert_eq "prelaunch guard releases as not launched" "prelaunch=worker_not_launched" \
	"$(sed -n 2p "$FIXTURE_DIR/release-reasons.txt")"
assert_eq "other local failures keep the generic release reason" "local=worker_failed" \
	"$(sed -n 3p "$FIXTURE_DIR/release-reasons.txt")"

write_retry_fixture() {
	local name="$1"
	local body="$2"
	local path="$FIXTURE_DIR/$name.retry.log"
	printf '%s\n' "$body" >"$path"
	printf '%s' "$path"
	return 0
}

check_pool_retry_seconds() {
	local label="$1"
	local body="$2"
	local reason="$3"
	local expected_seconds="$4"
	local path
	path=$(write_retry_fixture "$label" "$body")
	: >"$FIXTURE_DIR/oauth-pool-helper.calls"
	attempt_pool_recovery "anthropic" "$reason" "$path" >/dev/null 2>&1
	assert_eq "$label pool retry seconds" "$expected_seconds" \
		"$(awk '{print $4}' "$FIXTURE_DIR/oauth-pool-helper.calls")"
	return 0
}

cat >"$OAUTH_POOL_HELPER" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${FIXTURE_DIR}/oauth-pool-helper.calls"
exit 0
STUB
chmod +x "$OAUTH_POOL_HELPER"
export FIXTURE_DIR OAUTH_POOL_HELPER
HOME="$FIXTURE_DIR/home"
mkdir -p "$HOME/.aidevops"
export HOME

check_pool_retry_seconds "missing_retry_after" "status 429 with no retry hint" "rate_limit" "60"
check_pool_retry_seconds "short_retry_after" "retry after 120 seconds" "rate_limit" "120"
check_pool_retry_seconds "over_max_retry_after" "retry after 2 days" "rate_limit" "21600"
check_pool_retry_seconds "auth_error_fallback" "authentication failed" "auth_error" "3600"

# GH#42875: trusted Codex reset-time parsing and uncapped (up to 8d) quota_exceeded pool cooldowns.
CODEX_RESETS_AT_FILE=$(write_retry_fixture "codex_resets_at" \
	'{"type":"error","error":{"name":"APIError","data":{"statusCode":429,"responseBody":"{\"error\":{\"type\":\"usage_limit_reached\",\"resets_at\":1776042718,\"resets_in_seconds\":18000}}"}}}')
assert_eq "parse_retry_after_seconds computes exact resets_at delta" "604800" \
	"$(parse_retry_after_seconds "$CODEX_RESETS_AT_FILE" "openai" "1775437918")"

CODEX_RESETS_IN_FILE=$(write_retry_fixture "codex_resets_in" \
	'{"type":"error","error":{"type":"provider.quota","message":"The usage limit has been reached","resets_at":1700000000,"resets_in_seconds":432000}}')
assert_eq "parse_retry_after_seconds falls back to resets_in_seconds when resets_at is past" "432000" \
	"$(parse_retry_after_seconds "$CODEX_RESETS_IN_FILE" "openai" "1775437918")"

CODEX_HDR_SECONDARY_FILE=$(write_retry_fixture "codex_hdr_secondary" \
	'{"type":"error","error":{"name":"APIError","data":{"statusCode":429,"responseHeaders":{"X-Codex-Primary-Used-Percent":"40","X-Codex-Primary-Reset-After-Seconds":"18000","X-Codex-Secondary-Used-Percent":"100","X-Codex-Secondary-Reset-After-Seconds":"432000"},"responseBody":"{\"error\":{\"type\":\"usage_limit_reached\"}}"}}}')
assert_eq "parse_retry_after_seconds selects exhausted secondary Codex window" "432000" \
	"$(parse_retry_after_seconds "$CODEX_HDR_SECONDARY_FILE" "openai" "1775437918")"

CODEX_HDR_PRIMARY_FILE=$(write_retry_fixture "codex_hdr_primary" \
	'{"type":"error","error":{"name":"APIError","data":{"statusCode":429,"responseHeaders":{"X-Codex-Primary-Used-Percent":"100","X-Codex-Primary-Reset-After-Seconds":"18000","X-Codex-Secondary-Used-Percent":"60","X-Codex-Secondary-Reset-After-Seconds":"432000"},"responseBody":"{\"error\":{\"type\":\"usage_limit_reached\"}}"}}}')
assert_eq "parse_retry_after_seconds selects exhausted primary Codex window" "18000" \
	"$(parse_retry_after_seconds "$CODEX_HDR_PRIMARY_FILE" "openai" "1775437918")"

CODEX_WINDOW_FILE=$(write_retry_fixture "codex_limit_window" \
	'{"type":"error","error":{"type":"usage_limit_reached","limit_window_minutes":10080}}')
assert_eq "parse_retry_after_seconds falls back to limit_window_minutes" "604800" \
	"$(parse_retry_after_seconds "$CODEX_WINDOW_FILE" "openai" "1775437918")"

CODEX_CAP_FILE=$(write_retry_fixture "codex_cap_8d" \
	'{"type":"error","error":{"type":"provider.quota","resets_in_seconds":9999999}}')
assert_eq "parse_retry_after_seconds caps reset duration at 8 days" "691200" \
	"$(parse_retry_after_seconds "$CODEX_CAP_FILE" "openai" "1775437918")"

CODEX_UNTRUSTED_FILE=$(write_retry_fixture "codex_untrusted_tool" \
	'{"type":"tool_use","part":{"state":{"output":"{\"resets_in_seconds\":604800,\"retry-after\":99999}"}}}')
assert_eq "parse_retry_after_seconds ignores untrusted JSONL tool output" "0" \
	"$(parse_retry_after_seconds "$CODEX_UNTRUSTED_FILE" "openai" "1775437918")"

CODEX_NO_HINT_FILE=$(write_retry_fixture "codex_quota_no_hint" \
	'{"type":"error","error":{"name":"APIError","data":{"statusCode":429,"responseBody":"{\"error\":{\"type\":\"usage_limit_reached\",\"message\":\"The usage limit has been reached\"}}"}}}')
assert_eq "parse_retry_after_seconds returns 0 for quota 429 without reset hint" "0" \
	"$(parse_retry_after_seconds "$CODEX_NO_HINT_FILE" "openai" "1775437918")"

check_pool_retry_seconds "quota_resets_in_7d" \
	'{"type":"error","error":{"type":"provider.quota","resets_in_seconds":604800}}' \
	"quota_exceeded" "604800"
check_pool_retry_seconds "quota_no_hint_fallback" \
	'{"type":"error","error":{"name":"APIError","data":{"statusCode":429,"responseBody":"{\"error\":{\"type\":\"usage_limit_reached\"}}"}}}' \
	"quota_exceeded" "3600"

# GH#42875 review-hardening tests: HTTP-date Retry-After, non-finite values,
# allowlist stream isolation, and end-to-end oauth-pool-helper.sh mark-failure.
CODEX_HTTP_DATE_FILE=$(write_retry_fixture "codex_retry_after_http_date" \
	'Retry-After: Mon, 13 Apr 2026 01:11:58 GMT')
assert_eq "parse_retry_after_seconds parses RFC 9110 HTTP-date Retry-After" "600" \
	"$(parse_retry_after_seconds "$CODEX_HTTP_DATE_FILE" "openai" "1776042118")"

CODEX_NUM_RETRY_AFTER_FILE=$(write_retry_fixture "codex_retry_after_numeric" \
	'{"type":"error","error":{"name":"APIError","data":{"statusCode":429,"responseHeaders":{"Retry-After":"240"},"responseBody":"{\"error\":{\"type\":\"usage_limit_reached\"}}"}}}')
assert_eq "parse_retry_after_seconds parses numeric Retry-After header" "240" \
	"$(parse_retry_after_seconds "$CODEX_NUM_RETRY_AFTER_FILE" "openai" "1776042118")"

CODEX_INF_FILE=$(write_retry_fixture "codex_inf_value" \
	'{"type":"error","error":{"type":"provider.quota","resets_in_seconds":"inf"}}')
assert_eq "parse_retry_after_seconds rejects non-finite inf without crashing" "0" \
	"$(parse_retry_after_seconds "$CODEX_INF_FILE" "openai" "1776042118")"

CODEX_STREAM_POISON_FILE="$FIXTURE_DIR/codex_stream_poison.jsonl"
printf '%s\n' \
	'{"type":"tool_result","content":"{\"resets_in_seconds\":604800}"}' \
	'{"type":"assistant","error":{"resets_in_seconds":604800}}' \
	'{"resets_in_seconds":604800}' \
	'retry after 86400 seconds' \
	>"$CODEX_STREAM_POISON_FILE"
assert_eq "parse_retry_after_seconds ignores non-error stream events and raw stdout JSON" "0" \
	"$(parse_retry_after_seconds "$CODEX_STREAM_POISON_FILE" "openai" "1776042118")"

E2E_POOL_HOME="$FIXTURE_DIR/e2e-pool-home"
mkdir -p "$E2E_POOL_HOME/.aidevops" "$E2E_POOL_HOME/.local/share/opencode"
printf '%s\n' '{"openai":[{"email":"codex@example.com","access":"tok-codex","status":"active"}]}' >"$E2E_POOL_HOME/.aidevops/oauth-pool.json"
printf '%s\n' '{"openai":{"type":"oauth","access":"tok-codex"}}' >"$E2E_POOL_HOME/.local/share/opencode/auth.json"
E2E_BEFORE_MS=$(python3 -c 'import time; print(int(time.time() * 1000))')
E2E_MARK_RC=0
HOME="$E2E_POOL_HOME" XDG_DATA_HOME="$E2E_POOL_HOME/.local/share" \
	AIDEVOPS_OAUTH_POOL_FILE="$E2E_POOL_HOME/.aidevops/oauth-pool.json" \
	bash "$SCRIPT_DIR/oauth-pool-helper.sh" mark-failure openai quota_exceeded 604800 >/dev/null 2>&1 || E2E_MARK_RC=$?
assert_eq "oauth-pool-helper.sh mark-failure accepts quota_exceeded end-to-end" "0" "$E2E_MARK_RC"
assert_eq "oauth-pool-helper.sh mark-failure sets rate-limited status for quota_exceeded" "rate-limited" \
	"$(jq -r '.openai[0].status' "$E2E_POOL_HOME/.aidevops/oauth-pool.json")"
assert_eq "oauth-pool-helper.sh mark-failure preserves 7-day quota_exceeded cooldown" "true" \
	"$(jq -r --argjson before "$E2E_BEFORE_MS" '(.openai[0].cooldownUntil - $before) >= 604790000' "$E2E_POOL_HOME/.aidevops/oauth-pool.json")"

OUTCOME_FILE="$FIXTURE_DIR/prrts.outcome"
_WORKER_EXTERNAL_OUTCOME_FILE="$OUTCOME_FILE"
_WORKER_EXTERNAL_OUTCOME_ID="dispatch-29376"
_hrff_write_external_outcome "pr-review-thread-response-owner-repo-1" "worker_noop_zero_output" "0"
assert_eq "external outcome dispatch identity persisted" "dispatch-29376" \
	"$(awk -F= '$1 == "outcome_id" { print $2 }' "$OUTCOME_FILE")"
assert_eq "external outcome reason persisted" "worker_noop_zero_output" \
	"$(awk -F= '$1 == "reason" { print $2 }' "$OUTCOME_FILE")"
assert_eq "external outcome session count persisted" "0" \
	"$(awk -F= '$1 == "session_count" { print $2 }' "$OUTCOME_FILE")"
assert_eq "external outcome retry class persisted" "retryable_infrastructure" \
	"$(awk -F= '$1 == "retry_class" { print $2 }' "$OUTCOME_FILE")"
assert_eq "external outcome has numeric completion time" "true" \
	"$(awk -F= '$1 == "finished_at" && $2 ~ /^[0-9]+$/ { print "true" }' "$OUTCOME_FILE")"
OUTCOME_TARGET="$FIXTURE_DIR/outcome-target"
printf 'unchanged\n' >"$OUTCOME_TARGET"
rm -f "$OUTCOME_FILE"
ln -s "$OUTCOME_TARGET" "$OUTCOME_FILE"
OUTCOME_WRITE_RC=0
_hrff_write_external_outcome "pr-review-thread-response-owner-repo-1" "worker_noop_zero_output" "0" || OUTCOME_WRITE_RC=$?
assert_eq "external outcome rejects destination symlink" "1" "$OUTCOME_WRITE_RC"
assert_eq "external outcome symlink target remains unchanged" "unchanged" "$(<"$OUTCOME_TARGET")"
unset _WORKER_EXTERNAL_OUTCOME_FILE _WORKER_EXTERNAL_OUTCOME_ID

# t18608: worker-side first failure flags enrichment_needed (allow-listed reasons only)
FF_STATE="$HOME/.aidevops/.agent-workspace/supervisor/fast-fail-counter.json"
escalate_issue_tier() { return 0; }
print_info() { return 0; }
DISPATCH_REPO_SLUG="owner/repo"
_report_failure_to_fast_fail "issue-owner-repo-901" "worker_noop_zero_output" "" >/dev/null 2>&1
assert_eq "first noop failure sets enrichment_needed" "true" \
	"$(jq -r '.["owner/repo/901"].enrichment_needed // "unset"' "$FF_STATE")"
_report_failure_to_fast_fail "issue-owner-repo-902" "worker_post_pr_handoff_unverified" "" >/dev/null 2>&1
assert_eq "post-PR handoff failure does not set enrichment_needed" "unset" \
	"$(jq -r '.["owner/repo/902"].enrichment_needed // "unset"' "$FF_STATE")"
jq '.["owner/repo/901"] |= (.enrichment_needed = false | .enrichment_done = true)' "$FF_STATE" >"$FF_STATE.new" && mv "$FF_STATE.new" "$FF_STATE"
_fast_fail_write_state "$FF_STATE" "$(dirname "$FF_STATE")" "owner/repo/901" 1 "$(date +%s)" worker_failed 0 600 "" true
assert_eq "enrichment_done entry is never re-flagged" "false" \
	"$(jq -r '.["owner/repo/901"].enrichment_needed' "$FF_STATE")"
_report_failure_to_fast_fail "issue-owner-repo-902" "worker_failed" "" >/dev/null 2>&1
assert_eq "second failure (count 2) does not set enrichment_needed" "unset" \
	"$(jq -r '.["owner/repo/902"].enrichment_needed // "unset"' "$FF_STATE")"
# GH#41346: registry contention at launch never accrues a fast-fail count.
# Production loads the launch-preflight predicate through worker-lifecycle-common.sh.
# The gate reads _WLC_STATUS_BLOCKED, which worker-lifecycle-common.sh defines.
_WLC_STATUS_BLOCKED="blocked"
# shellcheck source=../worker-lifecycle-common-escalation-gate.sh
source "$SCRIPT_DIR/worker-lifecycle-common-escalation-gate.sh"
_report_failure_to_fast_fail "issue-owner-repo-903" "admission_contention" "" >/dev/null 2>&1
assert_eq "admission contention is not counted as a fast-fail" "absent" \
	"$(jq -r 'if has("owner/repo/903") then "present" else "absent" end' "$FF_STATE")"
_report_failure_to_fast_fail "issue-owner-repo-905" "runtime_profile_unconfigured" "" >/dev/null 2>&1
assert_eq "prelaunch guard is not counted as a fast-fail" "absent" \
	"$(jq -r 'if has("owner/repo/905") then "present" else "absent" end' "$FF_STATE")"
_report_failure_to_fast_fail "issue-owner-repo-906" "runtime_binary_profile_mismatch" "" >/dev/null 2>&1
assert_eq "binary profile mismatch is not counted as a fast-fail" "absent" \
	"$(jq -r 'if has("owner/repo/906") then "present" else "absent" end' "$FF_STATE")"
_report_failure_to_fast_fail "issue-owner-repo-907" "runtime_cli_flag_error" "" >/dev/null 2>&1
assert_eq "runtime CLI flag error is not counted as a fast-fail" "absent" \
	"$(jq -r 'if has("owner/repo/907") then "present" else "absent" end' "$FF_STATE")"
_report_failure_to_fast_fail "issue-owner-repo-908" "runtime_profile_helper_incompatible" "" >/dev/null 2>&1
assert_eq "profile helper incompatibility is not counted as a fast-fail" "absent" \
	"$(jq -r 'if has("owner/repo/908") then "present" else "absent" end' "$FF_STATE")"
_report_failure_to_fast_fail "issue-owner-repo-909" "runtime_config_invalid" "" >/dev/null 2>&1
assert_eq "runtime config invalid is not counted as a fast-fail" "absent" \
	"$(jq -r 'if has("owner/repo/909") then "present" else "absent" end' "$FF_STATE")"
# GH#42911: provider/account-scoped failures and rate limits never accrue per-issue
# fast-fail counters or trigger tier escalation.
ESCALATE_CALLS=0
escalate_issue_tier() { ESCALATE_CALLS=$((ESCALATE_CALLS + 1)); return 0; }
for provider_reason in auth_error quota_exceeded access_denied model_unavailable rate_limit rate_limit_fast; do
	_report_failure_to_fast_fail "issue-owner-repo-910" "$provider_reason" "" >/dev/null 2>&1
done
assert_eq "provider/account outages are not counted in worker fast-fail" "absent" \
	"$(jq -r 'if has("owner/repo/910") then "present" else "absent" end' "$FF_STATE")"
assert_eq "provider/account outages do not trigger tier escalation" "0" "$ESCALATE_CALLS"
escalate_issue_tier() { return 0; }
_report_failure_to_fast_fail "issue-owner-repo-904" "local_error" "" >/dev/null 2>&1
assert_eq "local_error control is still counted as a fast-fail" "present" \
	"$(jq -r 'if has("owner/repo/904") then "present" else "absent" end' "$FF_STATE")"
unset DISPATCH_REPO_SLUG

echo
echo "${TEST_BLUE}=== Summary ===${TEST_NC}"
echo "Tests run:    $TESTS_RUN"
echo "Tests failed: $TESTS_FAILED"

if [[ $TESTS_FAILED -eq 0 ]]; then
	echo "${TEST_GREEN}All tests passed.${TEST_NC}"
	exit 0
else
	echo "${TEST_RED}$TESTS_FAILED test(s) failed.${TEST_NC}"
	exit 1
fi
