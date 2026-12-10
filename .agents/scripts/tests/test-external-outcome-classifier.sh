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

test_pr2_deferred_and_source_clearing() {
	local p2_home="${TEST_ROOT}/p2-home"
	local deferred_dir="${TEST_ROOT}/p2-deferred"
	local dummy_wt="${TEST_ROOT}/p2-wt"
	local rc=0 marker="" schema="" trigger="" now=""

	mkdir -p "$p2_home" "$deferred_dir" "$dummy_wt"
	git -C "$dummy_wt" init -q
	git -C "$dummy_wt" config user.email "test@example.com"
	git -C "$dummy_wt" config user.name "Test"
	printf 'ok\n' >"${dummy_wt}/README.md"
	git -C "$dummy_wt" add README.md
	git -C "$dummy_wt" commit -qm "init"

	# 1. _hrw_record_verification_deferred embeds clearing_condition with retention bound.
	(
		export HOME="$p2_home"
		export AIDEVOPS_VERIFICATION_DEFERRED_DIR="$deferred_dir"
		export DISPATCH_REPO_SLUG="owner/repo"
		export AIDEVOPS_ATTEMPT_ID="att-1"
		# shellcheck source=../headless-runtime-worker-terminal.sh
		source "${SCRIPTS_DIR}/headless-runtime-worker-terminal.sh"
		_hrw_issue_number_for_session() {
			printf '101\n'
			return 0
		}
		_hrw_record_verification_deferred "issue-101" "$dummy_wt"
	)
	marker="${deferred_dir}/owner_repo-issue-101-att-1.json"
	schema=$(jq -r '.clearing_condition.schema // ""' "$marker")
	trigger=$(jq -r '.clearing_condition.trigger // ""' "$marker")
	assert_eq "verification-deferred marker records clearing schema" "aidevops-hold-clearing/v1" "$schema"
	assert_eq "verification-deferred marker records rate_limit_reset trigger" "rate_limit_reset" "$trigger"

	# 2. _hrv_prune_stale_marker preserves fresh verified markers and prunes expired stale markers.
	(
		export AIDEVOPS_VERIFICATION_DEFERRED_RETENTION_SECONDS=60
		# shellcheck source=../headless-runtime-verification-retry.sh
		source "${SCRIPTS_DIR}/headless-runtime-verification-retry.sh"
		now=$(date +%s)
		jq -c '. + {verified:true}' "$marker" >"${marker}.fresh"
		if _hrv_prune_stale_marker "${marker}.fresh" "$now"; then
			exit 1
		fi
		[[ -f "${marker}.fresh" ]] || exit 2
		if ! _hrv_prune_stale_marker "${marker}.fresh" "$((now + 200000))"; then
			exit 3
		fi
		[[ ! -f "${marker}.fresh" ]] || exit 4
	) || rc=$?
	assert_rc "verification-deferred retention preserves fresh and prunes stale markers" 0 "$rc"

	# 3. runner-source-cooldown-helper.sh embeds clearing_condition while preserving check stdout.
	rc=0
	(
		export HOME="$p2_home"
		export WORKER_REPO_SLUG="owner/repo"
		export WORKER_ISSUE_NUMBER="202"
		bash "${SCRIPTS_DIR}/runner-source-cooldown-helper.sh" record owner/repo 202 example.com 429 300 >/dev/null
		out=$(bash "${SCRIPTS_DIR}/runner-source-cooldown-helper.sh" check owner/repo 202)
		[[ "$out" == "runner_capability_unmet reason=source_cooldown until="* ]] || exit 1
		local cd_file=""
		cd_file=$(find "${p2_home}/.aidevops/logs/dispatch-source-cooldown" -name '*.json' | awk 'NR==1 {print}')
		[[ -n "$cd_file" ]] || exit 2
		[[ "$(jq -r '.clearing_condition.schema' "$cd_file")" == "aidevops-hold-clearing/v1" ]] || exit 3
		[[ "$(jq -r '.clearing_condition.trigger' "$cd_file")" == "time_expiry" ]] || exit 4
		[[ "$(jq -r '.clearing_condition.automated' "$cd_file")" == "true" ]] || exit 5
	) || rc=$?
	assert_rc "runner-source-cooldown-helper embeds clearing_condition with stable stdout" 0 "$rc"
	return 0
}

test_pr2_capability_clearing_and_storm_bound() {
	local p2_home="${TEST_ROOT}/p2-home-cap"
	local rc=0 count=0
	mkdir -p "$p2_home"

	# 4. Capability cooldown sidecar + negative-cache storm bound + human-hold exclusion.
	(
		export HOME="$p2_home"
		export LOGFILE="${TEST_ROOT}/p2-pulse.log"
		export AIDEVOPS_REARM_MAX_PER_WINDOW=2
		export AIDEVOPS_REARM_WINDOW_SECONDS=600
		_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS=3600
		_DISPATCH_CAPABILITY_FIELDS_JQ='[.number, .updatedAt, ""] | @tsv'
		_dispatch_stats_increment() {
			printf '%s\n' "$1" >>"${TEST_ROOT}/p2-stats.log"
			return 0
		}
		# shellcheck source=../pulse-dispatch-lib-candidates-capability.sh
		source "${SCRIPTS_DIR}/pulse-dispatch-lib-candidates-capability.sh"
		# shellcheck source=../pulse-dispatch-lib-candidates-state.sh
		source "${SCRIPTS_DIR}/pulse-dispatch-lib-candidates-state.sh"

		local cand='{"number":303,"repo_slug":"owner/repo","repo_path":"","updatedAt":"2026-12-10T00:00:00Z","labels":[]}'
		_dispatch_capability_cooldown_record "$cand" 'DISPATCH_BLOCK_REASON reason=runner_capability_unmet signal=missing_secret cooldown=eligible' 1000
		local sidecar="${p2_home}/.aidevops/logs/dispatch-capability-cooldown/owner--repo--303.clearing.json"
		[[ -f "$sidecar" ]] || exit 1
		[[ "$(jq -r '.schema' "$sidecar")" == "aidevops-hold-clearing/v1" ]] || exit 2
		[[ "$(jq -r '.hold_kind' "$sidecar")" == "$H_CAPABILITY" ]] || exit 3

		# Storm bound: max 2 re-arms allowed in window, 3rd blocked by negative cache, window rollover allows again.
		local cond=""
		cond=$(<"$sidecar")
		_dispatch_automated_hold_clearing_check owner/repo 303 "$H_CAPABILITY" "$cond" "changed-fp" 1100 || exit 4
		_dispatch_automated_hold_clearing_check owner/repo 303 "$H_CAPABILITY" "$cond" "changed-fp" 1101 || exit 5
		if _dispatch_automated_hold_clearing_check owner/repo 303 "$H_CAPABILITY" "$cond" "changed-fp" 1102; then
			exit 6
		fi
		count=$(grep -c '^dispatch_rearm_storm_bounded$' "${TEST_ROOT}/p2-stats.log" || true)
		[[ "$count" -eq 1 ]] || exit 7
		_dispatch_automated_hold_clearing_check owner/repo 303 "$H_CAPABILITY" "$cond" "changed-fp" 2000 || exit 8

		# Human-authority holds are strictly excluded in pulse sweep check.
		if _dispatch_automated_hold_clearing_check owner/repo 303 "hold-for-review" "$cond" "changed-fp" 2001; then
			exit 9
		fi
		if _dispatch_automated_hold_clearing_check owner/repo 303 "needs-maintainer-review" "$cond" "changed-fp" 2001; then
			exit 10
		fi
		if _dispatch_automated_hold_clearing_check owner/repo 303 "no-auto-dispatch" "$cond" "changed-fp" 2001; then
			exit 11
		fi
	) || rc=$?
	assert_rc "capability clearing sidecar, negative-cache storm bound, and human-hold exclusion" 0 "$rc"
	return 0
}

test_pr2_rearm_accounting_and_fingerprint_bound() {
	local p2_home="${TEST_ROOT}/p2-home-fp"
	local ro_home="${TEST_ROOT}/p2-home-ro"
	local rc=0 now=""
	mkdir -p "$p2_home" "${ro_home}/.aidevops/logs"
	# Make dispatch-negative-cache a regular file so mkdir/mktemp fails deterministically.
	printf 'blocked\n' >"${ro_home}/.aidevops/logs/dispatch-negative-cache"

	# 1. Unwritable dispatch-negative-cache rejects re-arm and retains the hold.
	(
		export HOME="$ro_home"
		export LOGFILE="${TEST_ROOT}/p2-ro-pulse.log"
		export AIDEVOPS_REARM_MAX_PER_WINDOW=3
		_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS=3600
		_dispatch_stats_increment() {
			printf '%s\n' "$1" >>"${TEST_ROOT}/p2-ro-stats.log"
			return 0
		}
		# shellcheck source=../pulse-dispatch-lib-candidates-capability.sh
		source "${SCRIPTS_DIR}/pulse-dispatch-lib-candidates-capability.sh"
		now=$(date +%s)
		if _dispatch_rearm_storm_allow owner/repo 404 "$H_CAPABILITY" "$now"; then
			exit 1
		fi
		grep -q '^dispatch_rearm_storm_accounting_failed$' "${TEST_ROOT}/p2-ro-stats.log" || exit 2
	) || rc=$?
	assert_rc "unwritable negative-cache fails closed and retains hold" 0 "$rc"

	# 2. Capability-fingerprint releases consume and enforce the re-arm storm budget.
	rc=0
	(
		export HOME="$p2_home"
		export LOGFILE="${TEST_ROOT}/p2-fp-pulse.log"
		export AIDEVOPS_REARM_MAX_PER_WINDOW=1
		export AIDEVOPS_REARM_WINDOW_SECONDS=3600
		_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS=3600
		_DISPATCH_CAPABILITY_FIELDS_JQ='[.number, .updatedAt, ""] | @tsv'
		_dispatch_stats_increment() {
			printf '%s\n' "$1" >>"${TEST_ROOT}/p2-fp-stats.log"
			return 0
		}
		# shellcheck source=../pulse-dispatch-lib-candidates-capability.sh
		source "${SCRIPTS_DIR}/pulse-dispatch-lib-candidates-capability.sh"
		now=$(date +%s)
		local cand='{"number":405,"repo_slug":"owner/repo","repo_path":"","updatedAt":"2026-12-10T00:00:00Z","labels":[]}'
		_dispatch_capability_cooldown_record "$cand" 'DISPATCH_BLOCK_REASON reason=runner_capability_unmet signal=missing_secret cooldown=eligible' "$now"
		# First fingerprint change is within budget (max=1) and releases immediately.
		if _dispatch_capability_cooldown_active 405 owner/repo "fp-changed-1"; then
			exit 1
		fi
		# Re-record cooldown; second fingerprint change in same window is storm-bounded and stays held.
		_dispatch_capability_cooldown_record "$cand" 'DISPATCH_BLOCK_REASON reason=runner_capability_unmet signal=missing_secret cooldown=eligible' "$now"
		if ! _dispatch_capability_cooldown_active 405 owner/repo "fp-changed-2"; then
			exit 2
		fi
		grep -q '^dispatch_rearm_storm_bounded$' "${TEST_ROOT}/p2-fp-stats.log" || exit 3
	) || rc=$?
	assert_rc "capability-fingerprint releases enforce negative-cache storm budget" 0 "$rc"
	return 0
}

test_outcome_taxonomy
test_human_authority_holds_excluded
test_automated_clearing_and_rearm
test_call_site_integration
test_pr2_deferred_and_source_clearing
test_pr2_capability_clearing_and_storm_bound
test_pr2_rearm_accounting_and_fingerprint_bound

printf '\nSummary: %d passed, %d failed\n' "$PASS" "$FAIL"
if [[ "$FAIL" -gt 0 ]]; then
	exit 1
fi
exit 0
