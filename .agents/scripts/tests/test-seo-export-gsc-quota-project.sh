#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression coverage for GSC quota-project propagation with user ADC.

set -euo pipefail

TEST_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
GSC_SCRIPT="${TEST_SCRIPT_DIR}/../seo-export-gsc.sh"
TMP_HOME=$(mktemp -d)
trap 'rm -rf "$TMP_HOME"' EXIT

export HOME="$TMP_HOME"
export GOOGLE_APPLICATION_CREDENTIALS="${TMP_HOME}/adc.json"
export REQUEST_LOG="${TMP_HOME}/requests.log"
export OUTPUT_LOG="${TMP_HOME}/output.log"
export GCLOUD_LOG="${TMP_HOME}/gcloud.log"
export GCLOUD_TOKEN="test-adc-token"
export CURL_EXIT_CODE=0
mkdir -p "${HOME}/.config/aidevops"

PASS=0
FAIL=0

gcloud() {
	printf 'credentials=%s args=%s\n' "${GOOGLE_APPLICATION_CREDENTIALS:-}" "$*" >>"$GCLOUD_LOG"
	printf '%s\n' "$GCLOUD_TOKEN"
	return 0
}

curl() {
	printf '%s\n' "$*" >>"$REQUEST_LOG"
	# Drain the piped header like real curl -H @- so the writer never races SIGPIPE.
	[[ -t 0 ]] || cat >/dev/null
	if [[ "$CURL_EXIT_CODE" -ne 0 ]]; then
		printf 'simulated curl failure\n' >&2
		return "$CURL_EXIT_CODE"
	fi
	printf '%s\n' '{"rows":[{"keys":["quota test","https://example.com/"],"clicks":1,"impressions":2,"ctr":0.5,"position":1}]}'
	return 0
}

export -f gcloud curl

assert_contains() {
	local name="$1"
	local file="$2"
	local expected="$3"
	if grep -Fq -- "$expected" "$file"; then
		printf 'PASS: %s\n' "$name"
		PASS=$((PASS + 1))
	else
		printf 'FAIL: %s - missing %s\n' "$name" "$expected"
		FAIL=$((FAIL + 1))
	fi
	return 0
}

assert_not_contains() {
	local name="$1"
	local file="$2"
	local unexpected="$3"
	if grep -Fq -- "$unexpected" "$file"; then
		printf 'FAIL: %s - found %s\n' "$name" "$unexpected"
		FAIL=$((FAIL + 1))
	else
		printf 'PASS: %s\n' "$name"
		PASS=$((PASS + 1))
	fi
	return 0
}

assert_occurrence_count() {
	local name="$1"
	local file="$2"
	local needle="$3"
	local expected="$4"
	local actual
	actual=$(grep -Fc -- "$needle" "$file" || true)
	if [[ "$actual" == "$expected" ]]; then
		printf 'PASS: %s\n' "$name"
		PASS=$((PASS + 1))
	else
		printf 'FAIL: %s - expected %s occurrences, got %s\n' "$name" "$expected" "$actual"
		FAIL=$((FAIL + 1))
	fi
	return 0
}

reset_case() {
	: >"$REQUEST_LOG"
	: >"$OUTPUT_LOG"
	: >"$GCLOUD_LOG"
	: >"${HOME}/.config/aidevops/credentials.sh"
	unset GSC_ACCESS_TOKEN GSC_QUOTA_PROJECT
	CURL_EXIT_CODE=0
	return 0
}

run_export() {
	"$GSC_SCRIPT" example.com --days 1 >"$OUTPUT_LOG" 2>&1
}

reset_case
printf '%s\n' '{"type":"authorized_user","quota_project_id":"quota-project-123"}' >"$GOOGLE_APPLICATION_CREDENTIALS"
run_export
assert_contains "user ADC sends quota project" "$REQUEST_LOG" "x-goog-user-project: quota-project-123"
assert_contains "ADC token requests GSC scope" "$GCLOUD_LOG" "--scopes=https://www.googleapis.com/auth/webmasters.readonly"
assert_not_contains "bearer token stays out of curl argv" "$REQUEST_LOG" "Authorization: Bearer"

reset_case
unset GOOGLE_APPLICATION_CREDENTIALS
printf '%s\n' '{"type":"authorized_user","quota_project_id":"default-project"}' >"${HOME}/.config/aidevops/gsc-credentials.json"
run_export
assert_contains "default ADC path used for token" "$GCLOUD_LOG" "credentials=${HOME}/.config/aidevops/gsc-credentials.json"
assert_contains "default ADC quota project sent" "$REQUEST_LOG" "x-goog-user-project: default-project"
assert_contains "default ADC token scoped" "$GCLOUD_LOG" "--scopes=https://www.googleapis.com/auth/webmasters.readonly"
assert_not_contains "token omitted from exporter output" "$OUTPUT_LOG" "$GCLOUD_TOKEN"
export GOOGLE_APPLICATION_CREDENTIALS="${TMP_HOME}/adc.json"

reset_case
printf '%s\n' '{"type":"service_account"}' >"${HOME}/.config/aidevops/gsc-credentials.json"
printf '%s\n' '{"type":"authorized_user","quota_project_id":"explicit-adc-project"}' >"$GOOGLE_APPLICATION_CREDENTIALS"
run_export
assert_contains "explicit ADC path takes precedence" "$GCLOUD_LOG" "credentials=$GOOGLE_APPLICATION_CREDENTIALS"
assert_contains "explicit ADC quota project takes precedence" "$REQUEST_LOG" "x-goog-user-project: explicit-adc-project"

reset_case
printf '%s\n' '{"type":"authorized_user"}' >"$GOOGLE_APPLICATION_CREDENTIALS"
if run_export; then
	printf 'FAIL: user ADC without quota project should fail\n'
	FAIL=$((FAIL + 1))
else
	printf 'PASS: user ADC without quota project fails\n'
	PASS=$((PASS + 1))
fi
assert_contains "missing quota project is actionable" "$OUTPUT_LOG" "gcloud auth application-default set-quota-project <project>"
assert_not_contains "missing quota project prevents request" "$REQUEST_LOG" "searchconsole.googleapis.com"

reset_case
printf '%s\n' '{"type":"service_account","project_id":"service-project"}' >"$GOOGLE_APPLICATION_CREDENTIALS"
run_export
assert_not_contains "service account omits user quota header" "$REQUEST_LOG" "x-goog-user-project"

reset_case
printf '%s\n' 'GSC_ACCESS_TOKEN="static-test-token"' >"${HOME}/.config/aidevops/credentials.sh"
printf '%s\n' '{"type":"authorized_user","quota_project_id":"ignored-project"}' >"$GOOGLE_APPLICATION_CREDENTIALS"
run_export
assert_not_contains "static token does not inherit ADC quota project" "$REQUEST_LOG" "x-goog-user-project"
assert_not_contains "static token skips gcloud" "$GCLOUD_LOG" "print-access-token"

reset_case
printf '%s\n' 'GSC_ACCESS_TOKEN="static-test-token"' 'GSC_QUOTA_PROJECT="explicit-project"' >"${HOME}/.config/aidevops/credentials.sh"
printf '%s\n' '{"type":"service_account","project_id":"service-project"}' >"$GOOGLE_APPLICATION_CREDENTIALS"
run_export
assert_contains "explicit quota project overrides credential mode" "$REQUEST_LOG" "x-goog-user-project: explicit-project"

reset_case
printf '%s\n' '{"type":"service_account","project_id":"service-project"}' >"$GOOGLE_APPLICATION_CREDENTIALS"
CURL_EXIT_CODE=7
if run_export; then
	printf 'FAIL: curl transport failure should propagate\n'
	FAIL=$((FAIL + 1))
else
	printf 'PASS: curl transport failure propagates\n'
	PASS=$((PASS + 1))
fi
assert_occurrence_count "transport failure does not retry alternate property" "$REQUEST_LOG" "searchconsole.googleapis.com" "1"
assert_contains "transport diagnostic is retained" "$OUTPUT_LOG" "simulated curl failure"

# gcloud default ADC fallback (GH#36898): keyless impersonated ADC written by
# `gcloud auth application-default login --impersonate-service-account=<sa>`,
# with no explicit path and no gsc-credentials.json.
reset_case
unset GOOGLE_APPLICATION_CREDENTIALS
rm -f "${HOME}/.config/aidevops/gsc-credentials.json"
export CLOUDSDK_CONFIG="${TMP_HOME}/gcloud-config"
mkdir -p "$CLOUDSDK_CONFIG"
printf '%s\n' '{"type":"impersonated_service_account","source_credentials":{"type":"authorized_user"}}' >"${CLOUDSDK_CONFIG}/application_default_credentials.json"
run_export
assert_contains "gcloud default ADC used when nothing else is configured" "$GCLOUD_LOG" "credentials=${CLOUDSDK_CONFIG}/application_default_credentials.json"
assert_contains "gcloud default ADC token scoped" "$GCLOUD_LOG" "--scopes=https://www.googleapis.com/auth/webmasters.readonly"
assert_not_contains "impersonated ADC omits user quota header" "$REQUEST_LOG" "x-goog-user-project"
assert_contains "gcloud default ADC export reaches the API" "$REQUEST_LOG" "searchconsole.googleapis.com"

reset_case
SAVED_GCLOUD_OUTPUT="$GCLOUD_TOKEN"
export GCLOUD_TOKEN=""
if run_export; then
	printf 'FAIL: ADC refresh failure should fail\n'
	FAIL=$((FAIL + 1))
else
	printf 'PASS: ADC refresh failure fails\n'
	PASS=$((PASS + 1))
fi
assert_contains "refresh failure points at gcloud login" "$OUTPUT_LOG" "gcloud auth application-default login"
assert_not_contains "refresh failure is not reported as unconfigured" "$OUTPUT_LOG" "GSC credentials not configured"
export GCLOUD_TOKEN="$SAVED_GCLOUD_OUTPUT"

reset_case
rm -f "${CLOUDSDK_CONFIG}/application_default_credentials.json"
if run_export; then
	printf 'FAIL: missing credentials should fail\n'
	FAIL=$((FAIL + 1))
else
	printf 'PASS: missing credentials fail\n'
	PASS=$((PASS + 1))
fi
assert_contains "no credentials reports not configured" "$OUTPUT_LOG" "GSC credentials not configured"
assert_not_contains "no credentials skips gcloud" "$GCLOUD_LOG" "print-access-token"

printf '\nResults: %s passed, %s failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
