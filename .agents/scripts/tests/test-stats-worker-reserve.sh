#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Regression tests for REST-core worker reserve gating on stats-health-dashboard.sh
# and stats-quality-sweep.sh (GH#42064).

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="$(cd "${TEST_DIR}/.." && pwd)" || exit 1

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

TESTS_RUN=0
TESTS_FAILED=0

pass() {
	local name="$1"
	TESTS_RUN=$((TESTS_RUN + 1))
	printf 'PASS: %s\n' "$name"
	return 0
}

fail() {
	local name="$1"
	local detail="${2:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf 'FAIL: %s\n' "$name" >&2
	if [[ -n "$detail" ]]; then
		printf '  %s\n' "$detail" >&2
	fi
	return 0
}

assert_eq() {
	local name="$1"
	local expected="$2"
	local actual="$3"
	if [[ "$actual" == "$expected" ]]; then
		pass "$name"
	else
		fail "$name" "expected='${expected}' actual='${actual}'"
	fi
	return 0
}

assert_contains() {
	local name="$1"
	local needle="$2"
	local haystack="$3"
	case "$haystack" in
	*"$needle"*) pass "$name" ;;
	*) fail "$name" "missing '${needle}' in output: ${haystack}" ;;
	esac
	return 0
}

assert_not_contains() {
	local name="$1"
	local needle="$2"
	local haystack="$3"
	case "$haystack" in
	*"$needle"*) fail "$name" "unexpected '${needle}' in output: ${haystack}" ;;
	*) pass "$name" ;;
	esac
	return 0
}

# Isolate from live host state and inherited quota overrides.
unset AIDEVOPS_IGNORE_WORKER_RESERVE \
	AIDEVOPS_SKIP_PULSE_CIRCUIT_BREAKER \
	AIDEVOPS_PULSE_WORKER_RESERVE_PERCENT \
	AIDEVOPS_PULSE_REST_CORE_RESERVE \
	AIDEVOPS_PULSE_REST_CORE_HARD_FLOOR \
	AIDEVOPS_PULSE_REST_CORE_BUDGET_REMAINING \
	AIDEVOPS_PULSE_REST_CORE_BUDGET_LIMIT \
	AIDEVOPS_PULSE_REST_CORE_BUDGET_CLASS \
	STATS_DRY_RUN

export HOME="${TEST_ROOT}/home"
export AIDEVOPS_GH_TRANSPORT_STATE_DIR="${TEST_ROOT}/gh-transport"
export AIDEVOPS_PULSE_REST_CORE_CACHE="${TEST_ROOT}/cache/pulse-rest-core.json"
export REPOS_JSON="${TEST_ROOT}/repos.json"
export LOGFILE="${TEST_ROOT}/logs/stats.log"
export QUALITY_SWEEP_INTERVAL=0
export QUALITY_SWEEP_OFFPEAK=0
export QUALITY_SWEEP_LAST_RUN="${TEST_ROOT}/logs/quality-sweep-last-run"
export PERSON_STATS_LAST_RUN="${TEST_ROOT}/logs/person-stats-last-run"
export PERSON_STATS_CACHE_DIR="${TEST_ROOT}/logs"
export QUALITY_SWEEP_STATE_DIR="${TEST_ROOT}/logs/quality-sweep-state"
export STATS_OPTIONAL_WORK_RESERVE_SECONDS=0
export QUALITY_SWEEP_CLEANUP_RESERVE_SECONDS=0
export GH_CALL_LOG="${TEST_ROOT}/gh-calls.log"
export HEALTH_RAN_FILE="${TEST_ROOT}/health-ran.log"
export SWEEP_RAN_FILE="${TEST_ROOT}/sweep-ran.log"

FIXTURE_REPO="${TEST_ROOT}/repo"
STUB_BIN="${TEST_ROOT}/bin"
mkdir -p \
	"${HOME}/.aidevops/cache" \
	"${HOME}/.aidevops/logs" \
	"${TEST_ROOT}/cache" \
	"${TEST_ROOT}/logs" \
	"${QUALITY_SWEEP_STATE_DIR}" \
	"${FIXTURE_REPO}" \
	"${STUB_BIN}"

cat >"${STUB_BIN}/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${GH_CALL_LOG:?}"
case "${1:-} ${2:-}" in
"auth status")
	exit 0
	;;
"api user")
	printf 'maintainer\n'
	exit 0
	;;
"api repos/owner/repo/collaborators/maintainer/permission")
	printf 'maintain\n'
	exit 0
	;;
*)
	printf '[]\n'
	exit 0
	;;
esac
STUB
chmod +x "${STUB_BIN}/gh"

cat >"${REPOS_JSON}" <<JSON
{
  "initialized_repos": [
    {
      "slug": "owner/repo",
      "path": "${FIXTURE_REPO}",
      "pulse": true,
      "maintenance": true,
      "local_only": false
    }
  ]
}
JSON

export PATH="${STUB_BIN}:${PATH}"

write_rest_core_cache() {
	local remaining="$1"
	local limit="$2"
	local now=0
	local reset=0
	now=$(date +%s)
	reset=$((now + 3600))
	printf '{"observed":%s,"remaining":%s,"limit":%s,"reset":%s,"resource":"core"}\n' \
		"$now" "$remaining" "$limit" "$reset" >"$AIDEVOPS_PULSE_REST_CORE_CACHE"
	return 0
}

reset_cycle_state() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	: >"$HEALTH_RAN_FILE"
	: >"$SWEEP_RAN_FILE"
	rm -f "$QUALITY_SWEEP_LAST_RUN" "${QUALITY_SWEEP_STATE_DIR}/cursor.json"
	return 0
}

gh_call_count() {
	local count=0
	if [[ -f "$GH_CALL_LOG" ]]; then
		count=$(wc -l <"$GH_CALL_LOG" | tr -d ' ')
	fi
	printf '%s\n' "$count"
	return 0
}

run_stats_entry() {
	local entry_fn="$1"
	local ignore_flag="$2"
	local dry_run_flag="${3:-0}"
	local err_file="${TEST_ROOT}/stderr.txt"
	local rc=0

	(
		if [[ "$ignore_flag" == "1" ]]; then
			export AIDEVOPS_IGNORE_WORKER_RESERVE=1
		else
			unset AIDEVOPS_IGNORE_WORKER_RESERVE
		fi
		if [[ "$dry_run_flag" == "1" ]]; then
			export STATS_DRY_RUN=1
		else
			unset STATS_DRY_RUN
		fi
		export AIDEVOPS_GH_DEADLINE_EPOCH=$(($(date +%s) + 120))
		SCRIPT_DIR="$SCRIPTS_DIR"
		# shellcheck source=../shared-constants.sh
		source "${SCRIPTS_DIR}/shared-constants.sh"
		# shellcheck source=../worker-lifecycle-common.sh
		source "${SCRIPTS_DIR}/worker-lifecycle-common.sh"
		# shellcheck source=../stats-functions.sh
		source "${SCRIPTS_DIR}/stats-functions.sh"
		# Stub downstream work so allowed-path tests verify gate passage without
		# invoking full per-repo collectors or external tools.
		_update_health_issue_for_repo() {
			printf '%s\n' "$1" >>"$HEALTH_RAN_FILE"
			return 0
		}
		_refresh_worker_success_rates_cache() { return 0; }
		_refresh_person_stats_cache() { return 0; }
		_health_summaries_json() {
			printf '{"activity":"","sessions":"","people":""}\n'
			return 0
		}
		_quality_sweep_for_repo() {
			printf '%s\n' "$1" >>"$SWEEP_RAN_FILE"
			return 0
		}
		"$entry_fn"
	) >/dev/null 2>"$err_file" || rc=$?
	return "$rc"
}

# =============================================================================
# 1. Sourcing hygiene: no set -e leak and no caller SCRIPT_DIR clobber
# =============================================================================
write_rest_core_cache 500 5000
hygiene_out=$(
	set +e
	SENTINEL_DIR="${TEST_ROOT}/caller-script-dir"
	SCRIPT_DIR="$SCRIPTS_DIR"
	# shellcheck source=../shared-constants.sh
	source "${SCRIPTS_DIR}/shared-constants.sh"
	# shellcheck source=../worker-lifecycle-common.sh
	source "${SCRIPTS_DIR}/worker-lifecycle-common.sh"
	# shellcheck source=../stats-functions.sh
	source "${SCRIPTS_DIR}/stats-functions.sh"
	SCRIPT_DIR="$SENTINEL_DIR"
	_health_dashboard_worker_reserve_allows 2>/dev/null
	health_rc=$?
	_quality_sweep_worker_reserve_allows 2>/dev/null
	sweep_rc=$?
	has_e="no"
	if [[ "$-" == *e* ]]; then
		has_e="yes"
	fi
	printf 'health_rc=%s sweep_rc=%s has_e=%s script_dir_preserved=%s\n' \
		"$health_rc" "$sweep_rc" "$has_e" "$([[ "$SCRIPT_DIR" == "$SENTINEL_DIR" ]] && printf yes || printf no)"
)
assert_eq "worker reserve check does not leak set -e or clobber caller SCRIPT_DIR" \
	"health_rc=1 sweep_rc=1 has_e=no script_dir_preserved=yes" "$hygiene_out"

# =============================================================================
# 2. Low REST-core reserve (500/5000): both entrypoints defer cleanly
# =============================================================================
write_rest_core_cache 500 5000

reset_cycle_state
rc=0
run_stats_entry update_health_issues 0 || rc=$?
assert_eq "low reserve 500/5000 update_health_issues exits 0" "0" "$rc"
assert_eq "low reserve 500/5000 update_health_issues makes zero gh calls" "0" "$(gh_call_count)"
assert_eq "low reserve 500/5000 update_health_issues skips repo updates" "" "$(cat "$HEALTH_RAN_FILE")"
assert_contains "low reserve 500/5000 update_health_issues logs deferral to LOGFILE" \
	"[stats] Health dashboard deferred: REST-core worker reserve active" "$(cat "$LOGFILE")"

reset_cycle_state
sentinel_cursor='{"version":1,"runner":"maintainer","visited":["owner/other|/tmp/other"],"complete":false,"remaining":1}'
printf '%s\n' "$sentinel_cursor" >"${QUALITY_SWEEP_STATE_DIR}/cursor.json"
rc=0
run_stats_entry run_daily_quality_sweep 0 || rc=$?
assert_eq "low reserve 500/5000 run_daily_quality_sweep exits 0" "0" "$rc"
assert_eq "low reserve 500/5000 run_daily_quality_sweep makes zero gh calls" "0" "$(gh_call_count)"
assert_eq "low reserve 500/5000 run_daily_quality_sweep skips repo sweeps" "" "$(cat "$SWEEP_RAN_FILE")"
assert_contains "low reserve 500/5000 run_daily_quality_sweep logs deferral to LOGFILE" \
	"[stats] Quality sweep deferred: REST-core worker reserve active; cursor unchanged" "$(cat "$LOGFILE")"
assert_eq "low reserve 500/5000 run_daily_quality_sweep leaves cursor.json unchanged" \
	"$sentinel_cursor" "$(cat "${QUALITY_SWEEP_STATE_DIR}/cursor.json")"
assert_eq "low reserve 500/5000 run_daily_quality_sweep does not write last-run stamp" \
	"absent" "$([[ -e "$QUALITY_SWEEP_LAST_RUN" ]] && printf present || printf absent)"

# =============================================================================
# 3. Healthy REST-core headroom (4000/5000): both entrypoints proceed cleanly
# =============================================================================
write_rest_core_cache 4000 5000

reset_cycle_state
rc=0
run_stats_entry update_health_issues 0 || rc=$?
gh_log_text=$(cat "$GH_CALL_LOG")
assert_eq "healthy 4000/5000 update_health_issues exits 0" "0" "$rc"
assert_not_contains "healthy 4000/5000 update_health_issues does not log reserve deferral" \
	"worker reserve" "$(cat "$LOGFILE")"
assert_not_contains "healthy 4000/5000 update_health_issues avoids uncached rate_limit probe" \
	"api rate_limit" "$gh_log_text"
assert_not_contains "healthy 4000/5000 update_health_issues avoids uncached api -i user probe" \
	"api -i user" "$gh_log_text"
assert_contains "healthy 4000/5000 update_health_issues proceeds to repo dashboard update" \
	"owner/repo" "$(cat "$HEALTH_RAN_FILE")"
if [[ "$(gh_call_count)" -gt 0 ]]; then
	pass "healthy 4000/5000 update_health_issues issues GitHub preflight calls"
else
	fail "healthy 4000/5000 update_health_issues issues GitHub preflight calls" "expected gh calls > 0"
fi

reset_cycle_state
rc=0
run_stats_entry run_daily_quality_sweep 0 || rc=$?
gh_log_text=$(cat "$GH_CALL_LOG")
assert_eq "healthy 4000/5000 run_daily_quality_sweep exits 0" "0" "$rc"
assert_not_contains "healthy 4000/5000 run_daily_quality_sweep does not log reserve deferral" \
	"worker reserve" "$(cat "$LOGFILE")"
assert_not_contains "healthy 4000/5000 run_daily_quality_sweep avoids uncached rate_limit probe" \
	"api rate_limit" "$gh_log_text"
assert_not_contains "healthy 4000/5000 run_daily_quality_sweep avoids uncached api -i user probe" \
	"api -i user" "$gh_log_text"
assert_contains "healthy 4000/5000 run_daily_quality_sweep proceeds to repo sweep" \
	"owner/repo" "$(cat "$SWEEP_RAN_FILE")"
assert_eq "healthy 4000/5000 run_daily_quality_sweep writes last-run stamp" \
	"present" "$([[ -s "$QUALITY_SWEEP_LAST_RUN" ]] && printf present || printf absent)"

# =============================================================================
# 4. AIDEVOPS_IGNORE_WORKER_RESERVE=1 overrides low reserve (500/5000)
# =============================================================================
write_rest_core_cache 500 5000

reset_cycle_state
rc=0
run_stats_entry update_health_issues 1 || rc=$?
assert_eq "ignore-reserve 500/5000 update_health_issues exits 0" "0" "$rc"
assert_not_contains "ignore-reserve 500/5000 update_health_issues does not log reserve deferral" \
	"worker reserve" "$(cat "$LOGFILE")"
assert_contains "ignore-reserve 500/5000 update_health_issues proceeds to repo dashboard update" \
	"owner/repo" "$(cat "$HEALTH_RAN_FILE")"

reset_cycle_state
rc=0
run_stats_entry run_daily_quality_sweep 1 || rc=$?
assert_eq "ignore-reserve 500/5000 run_daily_quality_sweep exits 0" "0" "$rc"
assert_not_contains "ignore-reserve 500/5000 run_daily_quality_sweep does not log reserve deferral" \
	"worker reserve" "$(cat "$LOGFILE")"
assert_contains "ignore-reserve 500/5000 run_daily_quality_sweep proceeds to repo sweep" \
	"owner/repo" "$(cat "$SWEEP_RAN_FILE")"

# =============================================================================
# 5. STATS_DRY_RUN=1 returns dry-run early even under low reserve (500/5000)
# =============================================================================
write_rest_core_cache 500 5000

reset_cycle_state
rc=0
run_stats_entry update_health_issues 0 1 || rc=$?
assert_eq "dry-run under low reserve update_health_issues exits 0" "0" "$rc"
assert_eq "dry-run under low reserve update_health_issues makes zero gh calls" "0" "$(gh_call_count)"
assert_contains "dry-run under low reserve update_health_issues logs dry-run skip" \
	"[stats] Health dashboard skipped: dry-run" "$(cat "$LOGFILE")"

reset_cycle_state
rc=0
run_stats_entry run_daily_quality_sweep 0 1 || rc=$?
assert_eq "dry-run under low reserve run_daily_quality_sweep exits 0" "0" "$rc"
assert_eq "dry-run under low reserve run_daily_quality_sweep makes zero gh calls" "0" "$(gh_call_count)"
assert_contains "dry-run under low reserve run_daily_quality_sweep logs dry-run skip" \
	"[stats] run_daily_quality_sweep: dry-run, skipping" "$(cat "$LOGFILE")"

printf '\nSummary: %s tests run, %s failed\n' "$TESTS_RUN" "$TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]]
