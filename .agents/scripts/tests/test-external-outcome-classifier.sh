#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Tests for external-outcome-classifier.sh and PR 1 call-site routing (t19517)
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="${SCRIPT_DIR}/.."
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

PASS=0
FAIL=0

C_TERMINAL="terminal"
C_RETRYABLE="retryable"
C_DEFERRED="deferred"
C_UNKNOWN="unknown"
H_CAPABILITY="runner_capability_unmet"
H_VERIFY_DEFERRED="verification_deferred"

# shellcheck source=../external-outcome-classifier.sh
source "${SCRIPTS_DIR}/external-outcome-classifier.sh"

assert_eq() {
	local label="$1" expected="$2" actual="$3"
	if [[ "$expected" == "$actual" ]]; then
		PASS=$((PASS + 1))
		printf 'PASS: %s\n' "$label"
		return 0
	fi
	FAIL=$((FAIL + 1))
	printf 'FAIL: %s (expected=%s actual=%s)\n' "$label" "$expected" "$actual" >&2
	return 0
}

assert_rc() {
	local label="$1" expected_rc="$2" actual_rc="$3"
	if [[ "$expected_rc" -eq "$actual_rc" ]]; then
		PASS=$((PASS + 1))
		printf 'PASS: %s\n' "$label"
		return 0
	fi
	FAIL=$((FAIL + 1))
	printf 'FAIL: %s (expected_rc=%s actual_rc=%s)\n' "$label" "$expected_rc" "$actual_rc" >&2
	return 0
}

test_outcome_taxonomy() {
	local line="" cls="" reason="" evidence="" trigger=""

	line=$(eoc_classify_external_call 75 "" "" "0")
	IFS=$'\t' read -r cls reason evidence trigger <<<"$line"
	assert_eq "rc=75 classifies as deferred" "$C_DEFERRED" "$cls"
	assert_eq "rc=75 evidence tag" "exit_code_75" "$evidence"
	assert_eq "rc=75 clearing trigger" "rate_limit_reset" "$trigger"

	line=$(eoc_classify_external_call 1 "HTTP 403: API rate limit exceeded for installation" "403" "0")
	IFS=$'\t' read -r cls reason evidence trigger <<<"$line"
	assert_eq "HTTP 403 rate limit classifies as deferred (not terminal)" "$C_DEFERRED" "$cls"

	line=$(eoc_classify_external_call 1 "You have exceeded a secondary rate limit" "" "0")
	IFS=$'\t' read -r cls reason evidence trigger <<<"$line"
	assert_eq "secondary rate limit classifies as deferred" "$C_DEFERRED" "$cls"

	line=$(eoc_classify_external_call 1 "" "429" "0")
	IFS=$'\t' read -r cls reason evidence trigger <<<"$line"
	assert_eq "HTTP 429 classifies as deferred" "$C_DEFERRED" "$cls"

	line=$(eoc_classify_external_call 1 "runner_capability_unmet reason=source_cooldown" "" "0")
	IFS=$'\t' read -r cls reason evidence trigger <<<"$line"
	assert_eq "source_cooldown classifies as deferred" "$C_DEFERRED" "$cls"
	assert_eq "source_cooldown clearing trigger" "time_expiry" "$trigger"

	line=$(eoc_classify_external_call 1 "error: failed" "" "1")
	IFS=$'\t' read -r cls reason evidence trigger <<<"$line"
	assert_eq "explicit active cooldown classifies as deferred" "$C_DEFERRED" "$cls"

	line=$(eoc_classify_external_call 1 "gh: connect ETIMEDOUT api.github.com" "" "0")
	IFS=$'\t' read -r cls reason evidence trigger <<<"$line"
	assert_eq "ETIMEDOUT classifies as retryable" "$C_RETRYABLE" "$cls"

	line=$(eoc_classify_external_call 1 "HTTP 503 Service Unavailable" "503" "0")
	IFS=$'\t' read -r cls reason evidence trigger <<<"$line"
	assert_eq "HTTP 503 classifies as retryable" "$C_RETRYABLE" "$cls"

	line=$(eoc_classify_external_call 1 "privacy-guard: repo visibility could not be verified" "" "0")
	IFS=$'\t' read -r cls reason evidence trigger <<<"$line"
	assert_eq "unverifiable visibility probe classifies as retryable" "$C_RETRYABLE" "$cls"

	# Negative: genuine terminal failures are NEVER downgraded to retryable or deferred.
	line=$(eoc_classify_external_call 1 "HTTP 404: Not Found" "404" "0")
	IFS=$'\t' read -r cls reason evidence trigger <<<"$line"
	assert_eq "HTTP 404 classifies as terminal" "$C_TERMINAL" "$cls"

	line=$(eoc_classify_external_call 1 "HTTP 403: Resource not accessible by integration" "403" "0")
	IFS=$'\t' read -r cls reason evidence trigger <<<"$line"
	assert_eq "HTTP 403 non-rate-limit classifies as terminal" "$C_TERMINAL" "$cls"

	line=$(eoc_classify_external_call 1 "HTTP 422: Unprocessable Entity" "422" "0")
	IFS=$'\t' read -r cls reason evidence trigger <<<"$line"
	assert_eq "HTTP 422 classifies as terminal" "$C_TERMINAL" "$cls"

	line=$(eoc_classify_external_call 1 "contract_violation: missing required field" "" "0")
	IFS=$'\t' read -r cls reason evidence trigger <<<"$line"
	assert_eq "contract_violation classifies as terminal" "$C_TERMINAL" "$cls"

	# Negative: unknown NEVER maps to terminal.
	line=$(eoc_classify_external_call 1 "" "" "0")
	IFS=$'\t' read -r cls reason evidence trigger <<<"$line"
	assert_eq "empty error without positive evidence classifies as unknown" "$C_UNKNOWN" "$cls"

	line=$(eoc_classify_external_call 2 "unexpected EOF while reading stream" "" "0")
	IFS=$'\t' read -r cls reason evidence trigger <<<"$line"
	assert_eq "unclassified error never maps to terminal" "$C_UNKNOWN" "$cls"
	return 0
}

test_human_authority_holds_excluded() {
	local hold="" rc=0 out="" forged=""
	forged='{"schema":"aidevops-hold-clearing/v1","automated":true,"trigger":"time_expiry","value":"v1","recorded_at":1,"expires_at":2}'
	for hold in hold-for-review needs-maintainer-review no-auto-dispatch permission_required input_required source_access_blocked; do
		rc=0
		eoc_is_human_authority_hold "$hold" || rc=$?
		assert_rc "${hold} recognized as human-authority hold" 0 "$rc"

		rc=0
		eoc_is_automated_hold "$hold" || rc=$?
		assert_rc "${hold} rejected as automated hold" 1 "$rc"

		rc=0
		eoc_build_clearing_condition "$hold" "time_expiry" "v1" 10 >/dev/null || rc=$?
		assert_rc "${hold} refused clearing-condition creation" 1 "$rc"

		rc=0
		out=$(eoc_should_rearm "$hold" "$forged" "v2" 9999999999) || rc=$?
		assert_rc "${hold} never re-arms even with forged expired condition" 1 "$rc"
		assert_eq "${hold} re-arm refusal reason" "human_authority_hold_excluded" "$out"
	done
	return 0
}

test_automated_clearing_and_rearm() {
	local cond="" rc=0 out=""
	cond=$(eoc_build_clearing_condition "$H_CAPABILITY" "deploy_version_or_capability_change" "v3.39.385|fp1" 2000 1000)
	assert_eq "clearing condition schema" "aidevops-hold-clearing/v1" "$(jq -r '.schema' <<<"$cond")"
	assert_eq "clearing condition automated flag" "true" "$(jq -r '.automated' <<<"$cond")"

	rc=0
	out=$(eoc_should_rearm "$H_CAPABILITY" "$cond" "v3.39.385|fp1" 1500) || rc=$?
	assert_rc "unchanged deploy/fp before expiry stays held" 1 "$rc"
	assert_eq "unchanged deploy/fp reason" "clearing_condition_still_held" "$out"

	rc=0
	out=$(eoc_should_rearm "$H_CAPABILITY" "$cond" "v3.39.386|fp1" 1500) || rc=$?
	assert_rc "deploy version change re-arms capability hold" 0 "$rc"
	assert_eq "deploy change reason" "clearing_condition_value_changed" "$out"

	rc=0
	out=$(eoc_should_rearm "$H_CAPABILITY" "$cond" "v3.39.385|fp1" 2500) || rc=$?
	assert_rc "elapsed expiry re-arms capability hold" 0 "$rc"
	assert_eq "expiry reason" "clearing_condition_expired" "$out"

	# Migration invariant: existing automated hold with no clearing condition re-evaluates on next sweep.
	rc=0
	out=$(eoc_should_rearm "$H_CAPABILITY" "" "" 1500) || rc=$?
	assert_rc "legacy automated hold with missing condition re-arms" 0 "$rc"
	assert_eq "legacy missing condition reason" "legacy_missing_clearing_condition" "$out"

	# Deferred verification rate_limit_reset trigger.
	cond=$(eoc_build_clearing_condition "$H_VERIFY_DEFERRED" "rate_limit_reset" "core" 2000 1000)
	rc=0
	out=$(eoc_should_rearm "$H_VERIFY_DEFERRED" "$cond" "reset" 1500) || rc=$?
	assert_rc "rate_limit_reset re-arms on explicit reset" 0 "$rc"
	assert_eq "rate_limit_reset reason" "rate_limit_reset_cleared" "$out"
	return 0
}

test_call_site_integration() {
	local err_file="${TEST_ROOT}/err.txt"
	local metrics_file="${TEST_ROOT}/metrics.jsonl"
	local evidence_file="${TEST_ROOT}/evidence.jsonl"
	local now="" health_out="" rc=0

	# 1. headless-runtime-worker-terminal.sh routes _hrw_gh_read_classify_failure through shared classifier.
	(
		# shellcheck source=../headless-runtime-worker-terminal.sh
		source "${SCRIPTS_DIR}/headless-runtime-worker-terminal.sh"
		_gh_primary_cooldown_active() { return 1; }
		_gh_secondary_cooldown_active() { return 1; }
		printf 'HTTP 403: secondary rate limit exceeded\n' >"$err_file"
		_HRW_VERIFICATION_DEFERRED=""
		_hrw_gh_read_classify_failure 1 "$err_file"
		[[ "${_HRW_VERIFICATION_DEFERRED:-}" == "1" ]] || exit 1

		printf 'HTTP 404: Not Found\n' >"$err_file"
		_HRW_VERIFICATION_DEFERRED=""
		_hrw_gh_read_classify_failure 1 "$err_file"
		[[ -z "${_HRW_VERIFICATION_DEFERRED:-}" ]] || exit 2

		# Secondary cooldown active must also defer via shared classifier.
		_gh_secondary_cooldown_active() { return 0; }
		printf 'generic error\n' >"$err_file"
		_HRW_VERIFICATION_DEFERRED=""
		_hrw_gh_read_classify_failure 1 "$err_file"
		[[ "${_HRW_VERIFICATION_DEFERRED:-}" == "1" ]] || exit 3
	) || rc=$?
	assert_rc "headless-runtime-worker-terminal routes rc/rate-limit/secondary-cooldown through classifier" 0 "$rc"

	# 2. worker-terminal-health.py treats verification_deferred and outcome_class=deferred as no-op.
	now=$(date +%s)
	: >"$evidence_file"
	printf '{"ts":%s,"role":"worker","result":"verification_deferred","exit_code":0,"repo_slug":"owner/repo","issue_number":101}\n' "$now" >"$metrics_file"
	printf '{"ts":%s,"role":"worker","result":"premature_exit","outcome_class":"deferred","exit_code":0,"repo_slug":"owner/repo","issue_number":102}\n' "$now" >>"$metrics_file"
	health_out=$(python3 "${SCRIPTS_DIR}/worker-terminal-health.py" "$metrics_file" "$evidence_file" 3600 100)
	assert_eq "worker-terminal-health counts deferred rows as zero failures" "0 0 0 0 0 0" "$health_out"

	printf '{"ts":%s,"role":"worker","result":"premature_exit","exit_code":77,"repo_slug":"owner/repo","issue_number":103}\n' "$now" >>"$metrics_file"
	health_out=$(python3 "${SCRIPTS_DIR}/worker-terminal-health.py" "$metrics_file" "$evidence_file" 3600 100)
	assert_eq "worker-terminal-health still counts genuine premature_exit failure" "0 1 0 0 0 0" "$health_out"

	# 3. worker-lifecycle-common-escalation.sh never escalates deferred reasons.
	rc=0
	(
		# shellcheck source=../worker-lifecycle-common-escalation.sh
		source "${SCRIPTS_DIR}/worker-lifecycle-common-escalation.sh"
		_no_work_streak_reset() { exit 99; }
		gh() { exit 98; }
		escalate_issue_tier 101 owner/repo 5 "$H_VERIFY_DEFERRED" ""
		escalate_issue_tier 101 owner/repo 5 "github_rate_limit_deferral" ""
	) || rc=$?
	assert_rc "escalate_issue_tier short-circuits on deferred reasons" 0 "$rc"

	# 4. CLI mode works directly.
	rc=0
	out=$(bash "${SCRIPTS_DIR}/external-outcome-classifier.sh" classify 75 "" "" "0") || rc=$?
	assert_rc "CLI classify exits 0" 0 "$rc"
	assert_eq "CLI classify rc=75 starts with deferred" "$C_DEFERRED" "${out%%$'\t'*}"
	return 0
}

test_outcome_taxonomy
test_human_authority_holds_excluded
test_automated_clearing_and_rearm
test_call_site_integration

printf '\nSummary: %d passed, %d failed\n' "$PASS" "$FAIL"
if [[ "$FAIL" -gt 0 ]]; then
	exit 1
fi
exit 0
