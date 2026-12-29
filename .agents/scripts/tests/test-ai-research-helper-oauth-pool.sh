#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression test for GH#23594:
# - ai-research-helper.sh keeps OAuth pool credential resolution available for
#   explicit Anthropic calls while the default auto provider prefers OpenCode.
# - pulse-fix-the-fixer-detector.sh treats ai-research-helper rc=2 as an auth
#   class signal even when stderr prose does not match API error substrings.

set -euo pipefail

TEST_ROOT=""
TESTS_RUN=0
TESTS_FAILED=0

record_result() {
	local name="$1"
	local failed="$2"
	local detail="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$failed" -eq 0 ]]; then
		printf 'PASS %s\n' "$name"
		return 0
	fi
	printf 'FAIL %s\n' "$name"
	[[ -n "$detail" ]] && printf '       %s\n' "$detail"
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

setup_sandbox() {
	TEST_ROOT=$(mktemp -d)
	export TEST_ROOT
	export HOME="${TEST_ROOT}/home"
	# A live V2 host exports absolute credential paths that changing HOME
	# alone cannot isolate. Never inspect or print an operator credential.
	unset AIDEVOPS_OAUTH_POOL_FILE AIDEVOPS_OPENCODE_PROFILE OPENCODE_BIN OPENCODE_AUTH_FILE
	unset AIDEVOPS_OPENCODE_V2_ROOT AIDEVOPS_OPENCODE_V2_DATA_HOME OPENCODE_CONFIG OPENCODE_CONFIG_DIR
	unset XDG_DATA_HOME XDG_CONFIG_HOME XDG_STATE_HOME
	export AIDEVOPS_MODEL_ROUTING_TABLE="${REPO_ROOT}/.agents/configs/model-routing-table.json"
	export AIDEVOPS_AI_RESEARCH_OPENCODE_DIR="$TEST_ROOT"
	export AIDEVOPS_HEADLESS_RUNTIME_DIR="${TEST_ROOT}/runtime"
	mkdir -p "${HOME}/.aidevops/cache" "${TEST_ROOT}/bin"
	unset ANTHROPIC_API_KEY OPENAI_API_KEY AIDEVOPS_AI_RESEARCH_OPENCODE_MODEL || true
	printf '#!/usr/bin/env bash\nexit 1\n' >"${TEST_ROOT}/bin/gopass"
	chmod +x "${TEST_ROOT}/bin/gopass"
	export PATH="${TEST_ROOT}/bin:${PATH}"
	return 0
}

write_curl_capture_stub() {
	cat >"${TEST_ROOT}/bin/curl" <<'STUB'
#!/usr/bin/env bash
: >"${TEST_ROOT}/curl.args"
for arg in "$@"; do
	printf '%s\n' "$arg" >>"${TEST_ROOT}/curl.args"
done
printf '{"content":[{"type":"text","text":"OK"}]}\n'
exit 0
STUB
	chmod +x "${TEST_ROOT}/bin/curl"
	return 0
}

teardown_sandbox() {
	[[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]] && rm -rf "$TEST_ROOT"
	return 0
}

write_pool() {
	local provider="anthropic"
	local token="$1"
	local expires_ms="$2"
	local status="${3:-active}"
	local cooldown="${4:-null}"
	local pool_file="${HOME}/.aidevops/oauth-pool.json"
	cat >"$pool_file" <<EOF
{
  "${provider}": [
    {
      "email": "test@example.com",
      "access": "${token}",
      "refresh": "rt_test",
      "expires": ${expires_ms},
      "status": "${status}",
      "cooldownUntil": ${cooldown}
    }
  ]
}
EOF
	chmod 600 "$pool_file"
	return 0
}

probe_resolver() {
	local env_token="${1:-}"
	(
		set +e
		[[ -n "$env_token" ]] && export ANTHROPIC_API_KEY="$env_token"
		# shellcheck source=/dev/null
		source "${REPO_ROOT}/.agents/scripts/ai-research-helper.sh" 2>/dev/null
		local actual=""
		actual=$(resolve_api_key 2>/dev/null)
		local rc=$?
		printf 'rc=%s\ntoken=%s\n' "$rc" "$actual"
	) >"${TEST_ROOT}/probe.out" 2>/dev/null || true
	return 0
}

probe_value() {
	local key="$1"
	grep "^${key}=" "${TEST_ROOT}/probe.out" 2>/dev/null | head -1 | cut -d= -f2- || true
	return 0
}

assert_probe() {
	local name="$1"
	local expected_rc="$2"
	local expected_token="$3"
	local actual_rc actual_token
	actual_rc=$(probe_value rc)
	actual_token=$(probe_value token)
	if [[ "$actual_rc" == "$expected_rc" && "$actual_token" == "$expected_token" ]]; then
		record_result "$name" 0
		return 0
	fi
	record_result "$name" 1 "rc=${actual_rc}; credential mismatch (values withheld)"
	return 0
}

test_oauth_pool_fallbacks() {
	local pool_token="[redacted-pool-token]"
	local env_token="[redacted-env-token]"
	local future_ms=$((($(date +%s) + 3600) * 1000))

	write_pool "$pool_token" "$future_ms"
	probe_resolver
	assert_probe "OAuth pool token is returned when static sources miss" 0 "$pool_token"

	write_pool "$pool_token" 1
	probe_resolver
	assert_probe "expired OAuth pool entries are skipped" 1 ""

	write_pool "$pool_token" "$future_ms"
	probe_resolver "$env_token"
	assert_probe "env var wins over OAuth pool" 0 "$env_token"

	return 0
}

probe_anthropic_request() {
	local kind="$1"
	local credential="$2"
	local future_ms=$((($(date +%s) + 3600) * 1000))
	local rc=0
	write_curl_capture_stub
	if [[ "$kind" == "oauth-pool" ]]; then
		unset ANTHROPIC_API_KEY || true
		write_pool "$credential" "$future_ms"
	else
		export ANTHROPIC_API_KEY="$credential"
		rm -f "${HOME}/.aidevops/oauth-pool.json"
	fi
	set +e
	(
		# shellcheck source=/dev/null
		source "${REPO_ROOT}/.agents/scripts/ai-research-helper.sh"
		call_anthropic "ping" simple 5
	) >"${TEST_ROOT}/anthropic-call.out" 2>"${TEST_ROOT}/anthropic-call.err"
	rc=$?
	set -e
	unset ANTHROPIC_API_KEY || true
	printf '%s\n' "$rc" >"${TEST_ROOT}/anthropic-call.rc"
	return 0
}

test_anthropic_credential_header_shapes() {
	local pool_token="[redacted-pool-token]"
	local api_key="[redacted-api-key]"
	local rc=""

	probe_anthropic_request oauth-pool "$pool_token"
	rc=$(<"${TEST_ROOT}/anthropic-call.rc")
	if [[ "$rc" == "0" ]] &&
		grep -Fxq "Authorization: Bearer ${pool_token}" "${TEST_ROOT}/curl.args" &&
		grep -Fxq 'anthropic-beta: oauth-2025-04-20' "${TEST_ROOT}/curl.args" &&
		! grep -Fq 'x-api-key:' "${TEST_ROOT}/curl.args"; then
		record_result "OAuth pool credential uses Bearer and OAuth beta headers only" 0
	else
		record_result "OAuth pool credential uses Bearer and OAuth beta headers only" 1 "rc=${rc}"
	fi
	if ! grep -Fq "$pool_token" "${TEST_ROOT}/anthropic-call.out" "${TEST_ROOT}/anthropic-call.err"; then
		record_result "OAuth pool credential is absent from helper output and diagnostics" 0
	else
		record_result "OAuth pool credential is absent from helper output and diagnostics" 1
	fi

	probe_anthropic_request api-key "$api_key"
	rc=$(<"${TEST_ROOT}/anthropic-call.rc")
	if [[ "$rc" == "0" ]] &&
		grep -Fxq "x-api-key: ${api_key}" "${TEST_ROOT}/curl.args" &&
		! grep -Fq 'Authorization: Bearer' "${TEST_ROOT}/curl.args" &&
		! grep -Fq 'anthropic-beta: oauth-2025-04-20' "${TEST_ROOT}/curl.args"; then
		record_result "static API key keeps x-api-key authentication only" 0
	else
		record_result "static API key keeps x-api-key authentication only" 1 "rc=${rc}"
	fi
	if ! grep -Fq "$api_key" "${TEST_ROOT}/anthropic-call.out" "${TEST_ROOT}/anthropic-call.err"; then
		record_result "static API key is absent from helper output and diagnostics" 0
	else
		record_result "static API key is absent from helper output and diagnostics" 1
	fi
	return 0
}

test_auto_provider_prefers_opencode() {
	rm -f "${HOME}/.aidevops/oauth-pool.json"
	cat >"${TEST_ROOT}/bin/opencode" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && exit 0
if [[ "${AIDEVOPS_HEADLESS:-}" != "1" ]]; then
	printf 'missing AIDEVOPS_HEADLESS=1\n' >&2
	exit 43
fi
for arg in "$@"; do
	if [[ "$arg" == "--pure" ]]; then
		printf 'unexpected --pure flag\n' >&2
		exit 44
	fi
done
printf '%s\n' '> Build+ · gpt-5.4-mini'
printf '%s\n' 'VERDICT: YES - opencode primary works'
exit 0
STUB
	chmod +x "${TEST_ROOT}/bin/opencode"
	cp "${TEST_ROOT}/bin/opencode" "${TEST_ROOT}/bin/opencode2"
	cat >"${TEST_ROOT}/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf 'unexpected direct Anthropic call in auto provider\n' >&2
exit 42
STUB
	chmod +x "${TEST_ROOT}/bin/curl"
	trap 'rm -f "${TEST_ROOT}/bin/curl"' RETURN

	local output rc
	set +e
	export ANTHROPIC_API_KEY="[redacted-env-token]"
	output=$("${REPO_ROOT}/.agents/scripts/ai-research-helper.sh" --prompt "ping" --max-tokens 5 2>"${TEST_ROOT}/auto-provider.err")
	rc=$?
	unset ANTHROPIC_API_KEY
	set -e
	if [[ "$rc" -eq 0 && "$output" == "VERDICT: YES - opencode primary works" ]]; then
		record_result "auto provider uses OpenCode headless without pure mode" 0
		return 0
	fi
	record_result "auto provider uses OpenCode headless without pure mode" 1 \
		"rc=${rc} output=${output} err=$(tr '\n' ' ' <"${TEST_ROOT}/auto-provider.err")"
	return 0
}

test_opencode_tier_models() {
	local standard_model=""
	local standard_variant=""
	local thinking_model=""
	# shellcheck source=/dev/null
	source "${REPO_ROOT}/.agents/scripts/ai-research-helper.sh"
	standard_model=$(resolve_opencode_model_id standard)
	standard_variant=$(resolve_opencode_variant standard)
	thinking_model=$(resolve_opencode_model_id thinking)
	if [[ "$standard_model" == "openai/gpt-6.3-astra" && "$standard_variant" == "medium" && "$thinking_model" == "openai/gpt-6.3-astra" ]] &&
		[[ "$(resolve_opencode_variant thinking)" == "high" ]] &&
		[[ -z "$(resolve_opencode_variant thinking openai/unmapped-model)" ]]; then
		record_result "OpenCode research tiers follow canonical model and effort defaults" 0
		return 0
	fi
	record_result "OpenCode research tiers follow canonical model and effort defaults" 1 \
		"standard=${standard_model:-<empty>} variant=${standard_variant:-<empty>} thinking=${thinking_model:-<empty>}"
	return 0
}

write_detector_stubs() {
	cat >"${TEST_ROOT}/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
# The detector lists title/body with candidates (GH#38673) and checks the
# label directly (GH#36535).
case "${1:-} ${2:-}" in
"issue list") printf '[{"number":1,"title":"fix dispatch path","body":"Touches pulse-wrapper.sh dispatch behaviour.","labels":[{"name":"auto-dispatch"}]}]\n' ;;
"api repos/example/repo/labels/fix-the-fixer") printf '{"name":"fix-the-fixer"}\n' ;;
"issue view") printf '{"title":"fix dispatch path","body":"Touches pulse-wrapper.sh dispatch behaviour.","labels":[{"name":"auto-dispatch"}],"state":"OPEN"}\n' ;;
*) printf 'unexpected gh invocation: %s\n' "$*" >&2; exit 1 ;;
esac
STUB
	chmod +x "${TEST_ROOT}/bin/gh"

	mkdir -p "${TEST_ROOT}/helper-shim"
	cat >"${TEST_ROOT}/helper-shim/ai-research-helper.sh" <<'STUB'
#!/usr/bin/env bash
printf '[AI-RESEARCH] No Anthropic API key found (env, gopass, credentials.sh, or OAuth pool)\n' >&2
exit 2
STUB
	chmod +x "${TEST_ROOT}/helper-shim/ai-research-helper.sh"
	return 0
}

test_detector_rc2_records_cooldown() {
	write_detector_stubs
	(
		set +e
		export PULSE_AI_RESEARCH_HELPER_OVERRIDE="${TEST_ROOT}/helper-shim/ai-research-helper.sh"
		export AIDEVOPS_FIX_THE_FIXER_DETECTOR_AUTH_COOLDOWN_SECONDS=3600
		"${REPO_ROOT}/.agents/scripts/pulse-fix-the-fixer-detector.sh" run \
			--repo example/repo --limit 1 >"${TEST_ROOT}/detector.log" 2>&1
	)

	local cooldown_file="${HOME}/.aidevops/cache/fix-the-fixer-detector-auth.cooldown"
	if [[ -f "$cooldown_file" ]]; then
		record_result "rc=2 records auth cooldown state file" 0
	else
		record_result "rc=2 records auth cooldown state file" 1 \
			"cooldown file missing; log=$(tr '\n' ' ' <"${TEST_ROOT}/detector.log" | head -c 400)"
	fi
	if grep -q 'skipped:auth-error=1' "${TEST_ROOT}/detector.log"; then
		record_result "rc=2 surfaces as skipped:auth-error in run summary" 0
	else
		record_result "rc=2 surfaces as skipped:auth-error in run summary" 1 \
			"summary missing; log=$(tr '\n' ' ' <"${TEST_ROOT}/detector.log" | tail -c 400)"
	fi
	return 0
}

test_auto_routing_and_fallback() {
	local future_ms=$((($(date +%s) + 3600) * 1000))
	local output="" rc=0 expected=""
	write_pool "test-routing-token" "$future_ms"
	write_curl_capture_stub
	cat >"${TEST_ROOT}/bin/opencode" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == "auth" ]] && { printf "%s\n" "stub-auth-status"; exit 0; }
# Runtime profile probes (--version) are not spawns: do not record them as one.
[[ "${1:-}" == "--version" ]] && exit 0
printf '%s\n' "$@" >"${TEST_ROOT}/opencode.args"
case "${TEST_OPENCODE_RESULT:-ok}" in
auth) printf '%s\n' '{"type":"error","error":{"data":{"message":"OpenAI API key is missing"}}}'; exit 1 ;;
auth-zero) printf '%s\n' '{"type":"error","error":{"name":"AuthenticationError"}}'; exit 0 ;;
error) printf '%s\n' '{"type":"error","error":{"data":{"message":"rate limit exceeded"}}}'; exit 1 ;;
esac
printf '%s\n' '{"type":"text","part":{"type":"text","text":"OK"}}'
STUB
	chmod +x "${TEST_ROOT}/bin/opencode"
	cp "${TEST_ROOT}/bin/opencode" "${TEST_ROOT}/bin/opencode2"
	output=$(call_ai auto "Reply OK" simple 5) || rc=$?
	expected=$(model_tier_candidate_for_provider simple anthropic)
	if [[ "$rc" -eq 0 && "$output" == "OK" ]] && grep -Fxq "$expected" "${TEST_ROOT}/opencode.args"; then
		record_result "auto selects routing-table Anthropic model with Anthropic-only pool" 0
	else
		record_result "auto selects routing-table Anthropic model with Anthropic-only pool" 1
	fi

	export OPENAI_API_KEY="test-routing-key"
	"${REPO_ROOT}/.agents/scripts/headless-runtime-helper.sh" backoff set anthropic auth_error 3600
	rc=0
	output=$(call_ai auto "Reply OK" simple 5) || rc=$?
	expected=$(model_tier_candidate_for_provider simple openai)
	if [[ "$rc" -eq 0 && "$output" == "OK" ]] && grep -Fxq "$expected" "${TEST_ROOT}/opencode.args"; then
		record_result "auto skips provider in auth-error backoff" 0
	else
		record_result "auto skips provider in auth-error backoff" 1
	fi
	unset OPENAI_API_KEY
	rm -f "${TEST_ROOT}/opencode.args" "${TEST_ROOT}/curl.args"
	rc=0
	output=$(call_ai auto "Reply OK" simple 5 2>/dev/null) || rc=$?
	if [[ "$rc" -eq 2 && ! -f "${TEST_ROOT}/opencode.args" && ! -f "${TEST_ROOT}/curl.args" ]]; then
		record_result "exhausted auto routing does not bypass Anthropic auth backoff" 0
	else
		record_result "exhausted auto routing does not bypass Anthropic auth backoff" 1
	fi
	"${REPO_ROOT}/.agents/scripts/headless-runtime-helper.sh" backoff clear anthropic
	if research_auth_backoff_active anthropic "$expected" 'anthropic|auth_error|2000-01-01T00:00:00Z|'; then
		record_result "expired auth backoff permits retry" 1
	else
		record_result "expired auth backoff permits retry" 0
	fi

	local result="" provider=""
	for result in auth auth-zero error; do
		for provider in auto opencode openai; do
			rm -f "${TEST_ROOT}/curl.args"
			rc=0
			output=$(TEST_OPENCODE_RESULT="$result" call_ai "$provider" "Reply OK" simple 5 2>/dev/null) || rc=$?
			if [[ "$provider" == auto && "$result" != error ]]; then
				if [[ "$rc" -eq 0 && "$output" == OK && -f "${TEST_ROOT}/curl.args" ]]; then
					record_result "auto retries Anthropic after $result credential failure" 0
				else
					record_result "auto retries Anthropic after $result credential failure" 1 "rc=$rc"
				fi
			elif [[ "$rc" -ne 0 && ! -f "${TEST_ROOT}/curl.args" ]]; then
				record_result "$provider does not retry $result failure" 0
			else
				record_result "$provider does not retry $result failure" 1 "rc=$rc"
			fi
		done
	done

	# Exercise the real caller and both transport gates without an external call.
	# Denying either the primary or retry model must prevent that transport spawn.
	local deny=""
	for deny in primary fallback; do
		rm -f "${TEST_ROOT}/opencode.args" "${TEST_ROOT}/curl.args" "${TEST_ROOT}/vault.calls"
		rc=0
		(
			vault_runtime_policy_check() {
				local model="$1"
				printf '%s\n' "$model" >>"${TEST_ROOT}/vault.calls"
				[[ "$deny" == fallback && ! -f "${TEST_ROOT}/opencode.args" ]] && return 0
				return 1
			}
			TEST_OPENCODE_RESULT=auth call_ai auto "Reply OK" simple 5
		) >/dev/null 2>&1 || rc=$?
		if [[ "$rc" -ne 0 && ! -f "${TEST_ROOT}/curl.args" ]] &&
			[[ "$deny" == fallback || ! -f "${TEST_ROOT}/opencode.args" ]]; then
			record_result "vault denial blocks $deny spawn without bypass" 0
		else
			record_result "vault denial blocks $deny spawn without bypass" 1
		fi
	done
	return 0
}

test_opencode_v2_profile_routing() {
	local v2_home="${TEST_ROOT}/v2-home"
	local v2_bin="${TEST_ROOT}/v2-bin"
	local v2_root="${v2_home}/.aidevops/runtimes/opencode-v2"
	mkdir -p "${v2_root}/config/opencode" "${v2_root}/data/opencode" "${v2_home}/.aidevops/cache" "${v2_bin}"
	printf '{"model":"openai/gpt-5.4-mini"}\n' >"${v2_root}/config/opencode/opencode.json"
	printf '{"openai":{"key":"sk-test-v2"}}\n' >"${v2_root}/data/opencode/auth.json"
	chmod 600 "${v2_root}/data/opencode/auth.json"

	cat >"${v2_bin}/opencode" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && { printf '1.19.6\n'; exit 0; }
[[ "${1:-}" == "auth" ]] && { printf 'v1-auth\n'; exit 0; }
printf '%s|%s\n' "v1" "${AIDEVOPS_OPENCODE_PROFILE:-}" >"${TEST_ROOT}/v2-route.called"
printf '{"type":"text","part":{"type":"text","text":"V1_OK"}}\n'
STUB
	cat >"${v2_bin}/opencode2" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && { printf 'opencode v2.6.4\n'; exit 0; }
[[ "${1:-}" == "auth" ]] && { printf 'v2-auth\n'; exit 0; }
printf '%s|%s\n' "v2" "${AIDEVOPS_OPENCODE_PROFILE:-}" >"${TEST_ROOT}/v2-route.called"
printf '{"type":"text","part":{"type":"text","text":"V2_OK"}}\n'
STUB
	chmod +x "${v2_bin}/opencode" "${v2_bin}/opencode2"

	# 1. Default V2 profile with ready V2 runtime selects opencode2 and V2 auth.json.
	local output="" rc=0 called="" auth_path=""
	rm -f "${TEST_ROOT}/v2-route.called"
	output=$(HOME="$v2_home" PATH="${v2_bin}:${PATH}" AIDEVOPS_OPENCODE_V2_ROOT="$v2_root" \
		unset_check=1 bash -c 'unset AIDEVOPS_OPENCODE_PROFILE OPENCODE_BIN OPENCODE_AUTH_FILE; "$1" --provider auto --prompt "ping" --max-tokens 5' _ \
		"${REPO_ROOT}/.agents/scripts/ai-research-helper.sh" 2>"${TEST_ROOT}/v2-route.err") || rc=$?
	called=$(cat "${TEST_ROOT}/v2-route.called" 2>/dev/null || true)
	auth_path=$(HOME="$v2_home" PATH="${v2_bin}:${PATH}" AIDEVOPS_OPENCODE_V2_ROOT="$v2_root" \
		bash -c 'unset AIDEVOPS_OPENCODE_PROFILE OPENCODE_BIN OPENCODE_AUTH_FILE; source "$1"; printf "%s\n" "$OPENCODE_AUTH_FILE"' _ \
		"${REPO_ROOT}/.agents/scripts/ai-research-helper.sh" 2>/dev/null || true)
	if [[ "$rc" -eq 0 && "$output" == "V2_OK" && "$called" == "v2|v2" && "$auth_path" == "${v2_root}/data/opencode/auth.json" ]]; then
		record_result "V2 profile routes ai-research-helper to opencode2 and V2 auth.json (GH#43294)" 0
	else
		record_result "V2 profile routes ai-research-helper to opencode2 and V2 auth.json (GH#43294)" 1 \
			"rc=${rc} output=${output} called=${called} auth=${auth_path} err=$(tr '\n' ' ' <"${TEST_ROOT}/v2-route.err")"
	fi

	# 2. Explicit AIDEVOPS_OPENCODE_PROFILE=v1 routes to V1 opencode.
	rc=0
	rm -f "${TEST_ROOT}/v2-route.called"
	output=$(HOME="$v2_home" PATH="${v2_bin}:${PATH}" AIDEVOPS_OPENCODE_V2_ROOT="$v2_root" AIDEVOPS_OPENCODE_PROFILE=v1 \
		bash -c 'unset OPENCODE_BIN OPENCODE_AUTH_FILE; "$1" --provider opencode --prompt "ping" --max-tokens 5' _ \
		"${REPO_ROOT}/.agents/scripts/ai-research-helper.sh" 2>"${TEST_ROOT}/v2-route.err") || rc=$?
	called=$(cat "${TEST_ROOT}/v2-route.called" 2>/dev/null || true)
	if [[ "$rc" -eq 0 && "$output" == "V1_OK" && "$called" == "v1|v1" ]]; then
		record_result "explicit AIDEVOPS_OPENCODE_PROFILE=v1 keeps V1 opencode path (GH#43294)" 0
	else
		record_result "explicit AIDEVOPS_OPENCODE_PROFILE=v1 keeps V1 opencode path (GH#43294)" 1 \
			"rc=${rc} output=${output} called=${called}"
	fi

	# 3. Explicit AIDEVOPS_OPENCODE_PROFILE=v2 without opencode2 fails closed with rc=2.
	local v1_only_bin="${TEST_ROOT}/v1-only-bin"
	mkdir -p "$v1_only_bin"
	cp "${v2_bin}/opencode" "${v1_only_bin}/opencode"
	rc=0
	rm -f "${TEST_ROOT}/v2-route.called"
	output=$(HOME="$v2_home" PATH="${v1_only_bin}:/usr/bin:/bin" AIDEVOPS_OPENCODE_V2_ROOT="$v2_root" AIDEVOPS_OPENCODE_PROFILE=v2 \
		bash -c 'unset OPENCODE_BIN OPENCODE_AUTH_FILE; "$1" --provider opencode --prompt "ping" --max-tokens 5' _ \
		"${REPO_ROOT}/.agents/scripts/ai-research-helper.sh" 2>"${TEST_ROOT}/v2-route.err") || rc=$?
	if [[ "$rc" -eq 2 && ! -f "${TEST_ROOT}/v2-route.called" ]]; then
		record_result "explicit AIDEVOPS_OPENCODE_PROFILE=v2 fails closed when opencode2 missing (GH#43294)" 0
	else
		record_result "explicit AIDEVOPS_OPENCODE_PROFILE=v2 fails closed when opencode2 missing (GH#43294)" 1 \
			"rc=${rc} output=${output} called=$(cat "${TEST_ROOT}/v2-route.called" 2>/dev/null || true)"
	fi
	return 0
}

main() {
	REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
	setup_sandbox
	trap teardown_sandbox EXIT
	test_oauth_pool_fallbacks
	test_anthropic_credential_header_shapes
	test_auto_provider_prefers_opencode
	test_opencode_tier_models
	test_auto_routing_and_fallback
	test_opencode_v2_profile_routing
	test_detector_rc2_records_cooldown
	printf '\nTests run: %d, failed: %d\n' "$TESTS_RUN" "$TESTS_FAILED"
	[[ "$TESTS_FAILED" -eq 0 ]]
	return $?
}

main "$@"
