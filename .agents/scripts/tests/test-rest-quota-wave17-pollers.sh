#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# test-rest-quota-wave17-pollers.sh — GH#42193 regression tests.
#
# Verifies:
# 1. gh-failure-miner-events.sh single-page unfiltered fast-path (1 call instead
#    of 5 when total_count <= 100), busy-repo 5-event fallback (>100), and 24h
#    default_branch file cache.
# 2. gh-failure-miner-helper.sh cmd_prefetch short-TTL file cache and key
#    invalidation on parameter change.
# 3. pulse-prefetch-orchestration.sh invokes failure-miner prefetch once
#    (no duplicate prefetch_ci_failures + prefetch_gh_failure_notifications).
# 4. dashboard-freshness-check.sh clean-dashboard open-issue pagination skip,
#    stale-state stamp clearing, recovery close, and fail-closed list error.
# 5. auto-decomposer-scanner.sh worker-reserve gate, batched parent body read,
#    and single-pass source:auto-decomposer dedup list lookup.

set -euo pipefail

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

PASS=0
FAIL=0

assert_eq() {
	local label="$1" expected="$2" actual="$3"
	if [[ "$actual" == "$expected" ]]; then
		printf 'PASS: %s\n' "$label"
		PASS=$((PASS + 1))
	else
		printf 'FAIL: %s (expected=%s actual=%s)\n' "$label" "$expected" "$actual" >&2
		FAIL=$((FAIL + 1))
	fi
	return 0
}

assert_contains() {
	local label="$1" needle="$2" haystack="$3"
	if [[ "$haystack" == *"$needle"* ]]; then
		printf 'PASS: %s\n' "$label"
		PASS=$((PASS + 1))
	else
		printf 'FAIL: %s (missing %s)\n' "$label" "$needle" >&2
		FAIL=$((FAIL + 1))
	fi
	return 0
}

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

export HOME="${TEST_ROOT}/home"
export AIDEVOPS_CACHE_DIR="${TEST_ROOT}/cache"
export AIDEVOPS_PULSE_REST_CORE_CACHE="${TEST_ROOT}/rest-core-cache.json"
mkdir -p "$HOME/.aidevops/logs" "$HOME/.aidevops/cache/dashboard-freshness" "$HOME/.config/aidevops" "$AIDEVOPS_CACHE_DIR"

write_rest_cache() {
	local remaining="$1"
	local now=0 reset=0
	now=$(date +%s)
	reset=$((now + 3600))
	printf '{"observed":%s,"remaining":%s,"limit":5000,"reset":%s,"resource":"core"}\n' \
		"$now" "$remaining" "$reset" >"$AIDEVOPS_PULSE_REST_CORE_CACHE"
	return 0
}

# =============================================================================
# 1. gh-failure-miner-events.sh: single-page fast-path, busy fallback, branch cache
# =============================================================================
GFM_BIN="${TEST_ROOT}/gfm-bin"
GFM_LOG="${TEST_ROOT}/gfm-gh.log"
mkdir -p "$GFM_BIN"
: >"$GFM_LOG"

cat >"${GFM_BIN}/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$GFM_LOG"
case "${1:-}" in
auth)
	exit 0
	;;
api)
	endpoint="${2:-}"
	if [[ "$endpoint" == "notifications?"* ]]; then
		printf '[]\n'
		exit 0
	fi
	if [[ "$endpoint" == "repos/owner/quiet" || "$endpoint" == "repos/owner/busy" ]]; then
		printf '%s\n' "${GFM_DEFAULT_BRANCH:-main}"
		exit 0
	fi
	if [[ "$endpoint" == "repos/owner/quiet/actions/runs?created="* && "$endpoint" != *"event="* ]]; then
		printf '%s\n' '{"total_count":4,"workflow_runs":[{"id":1,"event":"push","head_branch":"main","conclusion":"failure"},{"id":2,"event":"push","head_branch":"feature/x","conclusion":"failure"},{"id":3,"event":"schedule","head_branch":"main","conclusion":"failure"},{"id":4,"event":"pull_request","head_branch":"pr-branch","conclusion":"failure"}]}'
		exit 0
	fi
	if [[ "$endpoint" == "repos/owner/busy/actions/runs?created="* && "$endpoint" != *"event="* ]]; then
		printf '%s\n' '{"total_count":150,"workflow_runs":[{"id":10,"event":"pull_request","head_branch":"pr-1","conclusion":"failure"}]}'
		exit 0
	fi
	if [[ "$endpoint" == "repos/owner/busy/actions/runs?"*"event=push"* ]]; then
		printf '%s\n' '{"total_count":1,"workflow_runs":[{"id":20,"event":"push","head_branch":"main","conclusion":"failure"}]}'
		exit 0
	fi
	if [[ "$endpoint" == "repos/owner/busy/actions/runs?"*"event="* ]]; then
		printf '%s\n' '{"total_count":0,"workflow_runs":[]}'
		exit 0
	fi
	printf '{}\n'
	exit 0
	;;
esac
exit 1
STUB
chmod +x "${GFM_BIN}/gh"

run_gfm_events_test() {
	(
		export PATH="${GFM_BIN}:${PATH}"
		export GFM_LOG="$GFM_LOG"
		# shellcheck source=../portable-stat.sh
		source "${SCRIPTS_DIR}/portable-stat.sh"
		# shellcheck source=../gh-failure-miner-events.sh
		source "${SCRIPTS_DIR}/gh-failure-miner-events.sh"
		"$@"
	)
	return 0
}

: >"$GFM_LOG"
quiet_json=$(run_gfm_events_test fetch_repo_level_runs_json "owner/quiet" "2026-12-08T00:00:00Z" "main")
quiet_ids=$(printf '%s' "$quiet_json" | jq -c '[.workflow_runs[].id] | sort')
assert_eq "gfm quiet repo uses 1 unfiltered REST call instead of 5" "1" "$(wc -l <"$GFM_LOG" | tr -d '[:space:]')"
assert_eq "gfm quiet repo keeps default-branch push + schedule and filters PR/feature push" "[1,3]" "$quiet_ids"

: >"$GFM_LOG"
busy_json=$(run_gfm_events_test fetch_repo_level_runs_json "owner/busy" "2026-12-08T00:00:00Z" "main")
busy_ids=$(printf '%s' "$busy_json" | jq -c '[.workflow_runs[].id]')
assert_eq "gfm busy repo (>100 runs) falls back to 5 event queries (1 probe + 5 event calls)" "6" "$(wc -l <"$GFM_LOG" | tr -d '[:space:]')"
assert_eq "gfm busy repo preserves default-branch push run" "[20]" "$busy_ids"

: >"$GFM_LOG"
b1=$(run_gfm_events_test _gfm_resolve_default_branch "owner/quiet")
b2=$(run_gfm_events_test _gfm_resolve_default_branch "owner/quiet")
assert_eq "gfm default_branch first lookup resolves main" "main" "$b1"
assert_eq "gfm default_branch second lookup hits cache" "main" "$b2"
assert_eq "gfm default_branch cache avoids second repos/ call" "1" "$(wc -l <"$GFM_LOG" | tr -d '[:space:]')"
b3=$(GH_FAILURE_MINER_DEFAULT_BRANCH_TTL_SECONDS=0 run_gfm_events_test _gfm_resolve_default_branch "owner/quiet")
assert_eq "gfm default_branch TTL=0 bypasses cache" "main" "$b3"
assert_eq "gfm default_branch TTL=0 triggers fresh call" "2" "$(wc -l <"$GFM_LOG" | tr -d '[:space:]')"

# =============================================================================
# 2. gh-failure-miner-helper.sh: cmd_prefetch TTL cache
# =============================================================================
write_rest_cache 4000
: >"$GFM_LOG"
p1=$(PATH="${GFM_BIN}:${PATH}" GFM_LOG="$GFM_LOG" AIDEVOPS_IGNORE_WORKER_RESERVE=1 \
	bash "${SCRIPTS_DIR}/gh-failure-miner-helper.sh" prefetch --since-hours 12 --repos owner/quiet --no-log-signatures)
calls_after_p1=$(wc -l <"$GFM_LOG" | tr -d '[:space:]')
p2=$(PATH="${GFM_BIN}:${PATH}" GFM_LOG="$GFM_LOG" AIDEVOPS_IGNORE_WORKER_RESERVE=1 \
	bash "${SCRIPTS_DIR}/gh-failure-miner-helper.sh" prefetch --since-hours 12 --repos owner/quiet --no-log-signatures)
calls_after_p2=$(wc -l <"$GFM_LOG" | tr -d '[:space:]')
assert_contains "gfm prefetch renders summary heading" "## GH Failed Notifications" "$p1"
assert_eq "gfm second identical prefetch returns identical cached summary" "$p1" "$p2"
assert_eq "gfm second prefetch within TTL makes 0 additional gh calls" "$calls_after_p1" "$calls_after_p2"

p3=$(PATH="${GFM_BIN}:${PATH}" GFM_LOG="$GFM_LOG" AIDEVOPS_IGNORE_WORKER_RESERVE=1 \
	bash "${SCRIPTS_DIR}/gh-failure-miner-helper.sh" prefetch --since-hours 24 --repos owner/quiet --no-log-signatures)
calls_after_p3=$(wc -l <"$GFM_LOG" | tr -d '[:space:]')
assert_contains "gfm prefetch with changed --since-hours renders summary" "## GH Failed Notifications" "$p3"
if [[ "$calls_after_p3" -gt "$calls_after_p2" ]]; then
	printf 'PASS: %s\n' "gfm prefetch parameter change invalidates cache"
	PASS=$((PASS + 1))
else
	printf 'FAIL: %s (before=%s after=%s)\n' "gfm prefetch parameter change invalidates cache" "$calls_after_p2" "$calls_after_p3" >&2
	FAIL=$((FAIL + 1))
fi

# =============================================================================
# 3. pulse-prefetch-orchestration.sh: no duplicate failure-miner prefetch
# =============================================================================
# shellcheck disable=SC2016
notif_count=$(grep -c '_run_prefetch_step 30 "$STATE_FILE" "prefetch_gh_failure_notifications" prefetch_gh_failure_notifications' "${SCRIPTS_DIR}/pulse-prefetch-orchestration.sh" || true)
assert_eq "pulse-prefetch-orchestration has no active _run_prefetch_step for prefetch_ci_failures" "0" "$(grep -c '_run_prefetch_step.*prefetch_ci_failures' "${SCRIPTS_DIR}/pulse-prefetch-orchestration.sh" || true)"
assert_eq "pulse-prefetch-orchestration retains single prefetch_gh_failure_notifications step" "1" "$notif_count"
assert_eq "pulse-prefetch-orchestration documents single-pass dedup" "1" "$(grep -c 'GH#42193' "${SCRIPTS_DIR}/pulse-prefetch-orchestration.sh" || true)"

# =============================================================================
# 4. dashboard-freshness-check.sh: clean-stamp open-issue pagination skip
# =============================================================================
DFC_BIN="${TEST_ROOT}/dfc-bin"
DFC_LOG="${TEST_ROOT}/dfc-gh.log"
mkdir -p "$DFC_BIN"
: >"$DFC_LOG"

NOW_ISO=$(date -u +%Y-%m-%dT%H:%M:%SZ)
STALE_ISO="2026-04-01T00:00:00Z"
cat >"${HOME}/.config/aidevops/repos.json" <<'JSON'
{"initialized_repos":[{"slug":"test/repo","pulse":true}],"git_parent_dirs":[]}
JSON
printf '42\n' >"${HOME}/.aidevops/logs/health-issue-operator-test-repo"

cat >"${DFC_BIN}/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$DFC_LOG"
case "${1:-}" in
auth)
	exit 0
	;;
api)
	if [[ "$*" == *"user --jq .login"* ]]; then
		printf 'testrunner\n'
		exit 0
	fi
	if [[ "$*" == *"labels=source%3Ahealth-dashboard"* ]]; then
		printf '42\n'
		exit 0
	fi
	if [[ "$*" == *"repos/test/repo/issues/42"* ]]; then
		jq -n --arg ts "${DFC_REFRESH_ISO}" \
			'{state:"OPEN",title:"[Supervisor:testrunner] ok",labels:[{name:"supervisor"},{name:"operator:testrunner"}],body:("<!-- aidevops:dashboard-freshness -->\nlast_refresh: " + $ts + "\n")}'
		exit 0
	fi
	if [[ "$*" == *"repos/test/repo/issues?state=open&per_page=100"* ]]; then
		if [[ "${DFC_LIST_FAIL:-0}" == "1" ]]; then
			exit 1
		fi
		if [[ "${DFC_ALERT_OPEN:-0}" == "1" ]]; then
			printf '{"number":99,"title":"Supervisor health dashboard stale: test/repo (#42)"}\n'
		fi
		exit 0
	fi
	if [[ "$*" == *"search/issues"* ]]; then
		exit 0
	fi
	exit 0
	;;
issue)
	exit 0
	;;
esac
exit 1
STUB
chmod +x "${DFC_BIN}/gh"

run_dfc_scan() {
	rm -f "${HOME}/.aidevops/cache/dashboard-freshness/last-scan"
	PATH="${DFC_BIN}:${PATH}" DFC_LOG="$DFC_LOG" AIDEVOPS_IGNORE_WORKER_RESERVE=1 \
		REPOS_JSON="${HOME}/.config/aidevops/repos.json" \
		DASHBOARD_FRESHNESS_SCAN_INTERVAL=1 \
		DASHBOARD_FRESHNESS_RECOVERY_RECONCILE_INTERVAL=21600 \
		bash "${SCRIPTS_DIR}/dashboard-freshness-check.sh" scan
	return 0
}

# List error must NOT mark clean stamp (fail closed).
: >"$DFC_LOG"
DFC_REFRESH_ISO="$NOW_ISO" DFC_LIST_FAIL=1 DFC_ALERT_OPEN=0 run_dfc_scan
assert_eq "dfc failed open-issue list does not write clean stamp" "0" "$( [[ -f "${HOME}/.aidevops/cache/dashboard-freshness/clean-test_repo-42" ]] && printf '1' || printf '0' )"

# First clean fresh scan lists open issues once and marks clean stamp.
: >"$DFC_LOG"
DFC_REFRESH_ISO="$NOW_ISO" DFC_LIST_FAIL=0 DFC_ALERT_OPEN=0 run_dfc_scan
assert_eq "dfc first clean fresh scan paginates open issues once" "1" "$(grep -c 'issues?state=open&per_page=100' "$DFC_LOG" || true)"
assert_eq "dfc clean fresh scan writes clean stamp" "1" "$( [[ -f "${HOME}/.aidevops/cache/dashboard-freshness/clean-test_repo-42" ]] && printf '1' || printf '0' )"

# Second non-forced fresh scan within reconcile interval skips full open-issue pagination.
: >"$DFC_LOG"
DFC_REFRESH_ISO="$NOW_ISO" DFC_LIST_FAIL=0 DFC_ALERT_OPEN=0 run_dfc_scan
assert_eq "dfc second non-forced fresh scan skips open-issue pagination (0 calls)" "0" "$(grep -c 'issues?state=open&per_page=100' "$DFC_LOG" || true)"

# Stale observation clears clean stamp; next fresh scan immediately closes recovered alert.
: >"$DFC_LOG"
DFC_REFRESH_ISO="$STALE_ISO" DFC_LIST_FAIL=0 DFC_ALERT_OPEN=1 run_dfc_scan
assert_eq "dfc stale scan clears clean stamp" "0" "$( [[ -f "${HOME}/.aidevops/cache/dashboard-freshness/clean-test_repo-42" ]] && printf '1' || printf '0' )"
: >"$DFC_LOG"
DFC_REFRESH_ISO="$NOW_ISO" DFC_LIST_FAIL=0 DFC_ALERT_OPEN=1 run_dfc_scan
assert_eq "dfc recovery scan after stale checks open issues and closes alert" "1" "$(grep -c '^issue close 99 ' "$DFC_LOG" || true)"

# =============================================================================
# 5. auto-decomposer-scanner.sh: worker reserve, batched body, single dedup list
# =============================================================================
ADS_BIN="${TEST_ROOT}/ads-bin"
ADS_LOG="${TEST_ROOT}/ads-gh.log"
mkdir -p "$ADS_BIN"
: >"$ADS_LOG"

cat >"${ADS_BIN}/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$ADS_LOG"
if [[ "${1:-}" == "issue" && "${2:-}" == "list" && "$*" == *"--label parent-task"* ]]; then
	printf '%s\n' '[{"number":10,"title":"Parent A","body":"## Children\n- #11\n"},{"number":12,"title":"Parent B","body":"## Children\n- #13\n"}]'
	exit 0
fi
if [[ "${1:-}" == "issue" && "${2:-}" == "list" && "$*" == *"--label source:auto-decomposer"* ]]; then
	printf '[]\n'
	exit 0
fi
printf 'unexpected gh call: %s\n' "$*" >&2
exit 1
STUB
chmod +x "${ADS_BIN}/gh"

write_rest_cache 500
: >"$ADS_LOG"
ads_defer_err=$(PATH="${ADS_BIN}:${PATH}" ADS_LOG="$ADS_LOG" \
	bash "${SCRIPTS_DIR}/auto-decomposer-scanner.sh" dry-run owner/repo 2>&1 || true)
assert_eq "ads defers under worker reserve with 0 gh calls" "0" "$(wc -l <"$ADS_LOG" | tr -d '[:space:]')"
assert_contains "ads logs worker-reserve deferral" "REST-core worker reserve active" "$ads_defer_err"

write_rest_cache 4000
: >"$ADS_LOG"
PATH="${ADS_BIN}:${PATH}" ADS_LOG="$ADS_LOG" \
	bash "${SCRIPTS_DIR}/auto-decomposer-scanner.sh" dry-run owner/repo >/dev/null 2>&1
assert_eq "ads fetches parent-task list once with body field" "1" "$(grep -c -- '--json number,title,body' "$ADS_LOG" || true)"
assert_eq "ads fetches source:auto-decomposer dedup list once across multiple parents" "1" "$(grep -c -- '--label source:auto-decomposer' "$ADS_LOG" || true)"
assert_eq "ads makes zero per-parent gh api issues/<n> calls when body is present" "0" "$(grep -c '^api repos/owner/repo/issues/' "$ADS_LOG" || true)"

printf '\nSummary: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
