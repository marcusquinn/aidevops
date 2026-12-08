#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Regression tests for GH#42083: pulse-stale-queued-runs.sh worker-reserve
# gating and SQ_DENIED=1 short-circuit propagation across _sq_scan_orphans,
# _sq_scan_queued, _sq_scan_repo, and the outer multi-repo scan loop.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
TARGET_SH="${SCRIPT_DIR}/pulse-stale-queued-runs.sh"

PASS_COUNT=0
FAIL_COUNT=0

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/aidevops-sq-42083.XXXXXX")" || exit 1
trap 'rm -rf "$TEST_ROOT"' EXIT

assert_eq() {
	local expected="$1"
	local actual="$2"
	local label="$3"
	if [[ "$expected" == "$actual" ]]; then
		PASS_COUNT=$((PASS_COUNT + 1))
		printf 'PASS: %s\n' "$label"
	else
		FAIL_COUNT=$((FAIL_COUNT + 1))
		printf 'FAIL: %s (expected=%q actual=%q)\n' "$label" "$expected" "$actual" >&2
	fi
	return 0
}

make_repos_json() {
	local path="$1"
	mkdir -p "$(dirname "$path")"
	cat >"$path" <<'EOF'
{
  "initialized_repos": [
    {"slug": "owner/repo-one", "pulse": true, "maintenance": true, "role": "maintainer"},
    {"slug": "owner/repo-two", "pulse": true, "maintenance": true, "role": "maintainer"}
  ]
}
EOF
	return 0
}

# 1. Worker-reserve startup deferral makes zero gh calls and preserves last-scan cadence.
test_worker_reserve_startup_deferral() {
	local iso_home="${TEST_ROOT}/home-reserve"
	local repos_json="${iso_home}/.config/aidevops/repos.json"
	local calls_log="${TEST_ROOT}/calls-reserve.log"
	make_repos_json "$repos_json"
	: >"$calls_log"

	local rc=0
	HOME="$iso_home" REPOS_JSON="$repos_json" CALLS_LOG="$calls_log" \
		bash -c '
			set -euo pipefail
			gh() { printf "%s\n" "$*" >>"$CALLS_LOG"; return 0; }
			pulse_rest_core_priority_allows_next() { return 0; }
			gh_budget_worker_reserve_allows() { return 1; }
			export -f gh pulse_rest_core_priority_allows_next gh_budget_worker_reserve_allows
			source "$1"
			pulse_stale_queued_runs_scan
		' _ "$TARGET_SH" >/dev/null 2>&1 || rc=$?

	assert_eq "0" "$rc" "startup worker-reserve deferral exits 0"
	assert_eq "0" "$(wc -l <"$calls_log" | tr -d ' ')" "startup worker-reserve deferral makes 0 gh calls"
	assert_eq "no" "$([[ -f "${iso_home}/.aidevops/.agent-workspace/pulse/stale-queued-runs/owner/repo-one/last-scan" ]] && echo yes || echo no)" \
		"startup worker-reserve deferral does not consume last-scan cadence"
	return 0
}

# 2. AIDEVOPS_IGNORE_WORKER_RESERVE=1 bypasses worker-reserve deferral.
test_worker_reserve_override() {
	local iso_home="${TEST_ROOT}/home-override"
	local repos_json="${iso_home}/.config/aidevops/repos.json"
	local calls_log="${TEST_ROOT}/calls-override.log"
	make_repos_json "$repos_json"
	: >"$calls_log"

	local rc=0
	HOME="$iso_home" REPOS_JSON="$repos_json" CALLS_LOG="$calls_log" \
		AIDEVOPS_IGNORE_WORKER_RESERVE=1 \
		bash -c '
			set -euo pipefail
			gh() {
				printf "%s\n" "$*" >>"$CALLS_LOG"
				printf "%s\n" "{\"permissions\":{\"push\":false}}"
				return 0
			}
			pulse_rest_core_priority_allows_next() { return 0; }
			gh_budget_worker_reserve_allows() { return 1; }
			export -f gh pulse_rest_core_priority_allows_next gh_budget_worker_reserve_allows
			source "$1"
			pulse_stale_queued_runs_scan
		' _ "$TARGET_SH" >/dev/null 2>&1 || rc=$?

	assert_eq "0" "$rc" "override scan exits 0"
	assert_eq "2" "$(wc -l <"$calls_log" | tr -d ' ')" "AIDEVOPS_IGNORE_WORKER_RESERVE=1 scans both configured repos"
	return 0
}

# 3. Mid-scan SQ_DENIED=1 in _sq_scan_orphans stops PR check-runs loop AND stops outer repo loop.
test_orphan_scan_short_circuits_on_denial() {
	local iso_home="${TEST_ROOT}/home-orphan-deny"
	local repos_json="${iso_home}/.config/aidevops/repos.json"
	local calls_log="${TEST_ROOT}/calls-orphan-deny.log"
	local gate_count_file="${TEST_ROOT}/gate-orphan.count"
	make_repos_json "$repos_json"
	: >"$calls_log"
	printf '0\n' >"$gate_count_file"

	local rc=0
	HOME="$iso_home" REPOS_JSON="$repos_json" CALLS_LOG="$calls_log" GATE_COUNT_FILE="$gate_count_file" \
		bash -c '
			set -euo pipefail
			gh_budget_worker_reserve_allows() { return 0; }
			# Allow: (1) repos/owner/repo-one, (2) actions/runs, (3) pulls?state=open;
			# Deny on (4) first PR check-runs read.
			pulse_rest_core_priority_allows_next() {
				local n
				read -r n <"$GATE_COUNT_FILE"
				n=$((n + 1))
				printf "%s\n" "$n" >"$GATE_COUNT_FILE"
				[[ "$n" -le 3 ]] && return 0
				return 1
			}
			gh() {
				printf "%s\n" "$*" >>"$CALLS_LOG"
				case "$*" in
				*"repos/owner/repo-one/actions/runs"*)
					printf "%s\n" "{\"workflow_runs\":[]}"
					;;
				*"repos/owner/repo-one/pulls?state=open"*)
					printf "%s\n" "[{\"number\":101,\"head\":{\"sha\":\"1111111111111111111111111111111111111111\"}},{\"number\":102,\"head\":{\"sha\":\"2222222222222222222222222222222222222222\"}},{\"number\":103,\"head\":{\"sha\":\"3333333333333333333333333333333333333333\"}}]"
					;;
				*"repos/owner/repo-one"*)
					printf "%s\n" "{\"permissions\":{\"push\":true}}"
					;;
				*)
					printf "%s\n" "{}"
					;;
				esac
				return 0
			}
			export -f gh pulse_rest_core_priority_allows_next gh_budget_worker_reserve_allows
			source "$1"
			pulse_stale_queued_runs_scan
		' _ "$TARGET_SH" >/dev/null 2>&1 || rc=$?

	local gate_calls repo2_calls
	read -r gate_calls <"$gate_count_file"
	repo2_calls=$(grep -c 'owner/repo-two' "$calls_log" 2>/dev/null || true)
	[[ "$repo2_calls" =~ ^[0-9]+$ ]] || repo2_calls=0

	assert_eq "0" "$rc" "orphan scan short-circuit exits 0 (not treated as error)"
	assert_eq "4" "$gate_calls" "orphan scan stops immediately on first denied PR check-run (does not loop PR #102/#103)"
	assert_eq "0" "$repo2_calls" "outer multi-repo loop stops without scanning repo-two after SQ_DENIED=1"
	return 0
}

# 4. Mid-scan SQ_DENIED=1 in _sq_scan_queued skips _sq_scan_orphans and repo-two.
test_queued_scan_short_circuits_on_denial() {
	local iso_home="${TEST_ROOT}/home-queued-deny"
	local repos_json="${iso_home}/.config/aidevops/repos.json"
	local calls_log="${TEST_ROOT}/calls-queued-deny.log"
	local gate_count_file="${TEST_ROOT}/gate-queued.count"
	make_repos_json "$repos_json"
	: >"$calls_log"
	printf '0\n' >"$gate_count_file"

	local rc=0
	HOME="$iso_home" REPOS_JSON="$repos_json" CALLS_LOG="$calls_log" GATE_COUNT_FILE="$gate_count_file" \
		bash -c '
			set -euo pipefail
			gh_budget_worker_reserve_allows() { return 0; }
			# Allow only (1) repos/owner/repo-one; deny (2) actions/runs.
			pulse_rest_core_priority_allows_next() {
				local n
				read -r n <"$GATE_COUNT_FILE"
				n=$((n + 1))
				printf "%s\n" "$n" >"$GATE_COUNT_FILE"
				[[ "$n" -le 1 ]] && return 0
				return 1
			}
			gh() {
				printf "%s\n" "$*" >>"$CALLS_LOG"
				printf "%s\n" "{\"permissions\":{\"push\":true}}"
				return 0
			}
			export -f gh pulse_rest_core_priority_allows_next gh_budget_worker_reserve_allows
			source "$1"
			pulse_stale_queued_runs_scan
		' _ "$TARGET_SH" >/dev/null 2>&1 || rc=$?

	local gate_calls pulls_calls repo2_calls
	read -r gate_calls <"$gate_count_file"
	pulls_calls=$(grep -c 'pulls?state=open' "$calls_log" 2>/dev/null || true)
	repo2_calls=$(grep -c 'owner/repo-two' "$calls_log" 2>/dev/null || true)
	[[ "$pulls_calls" =~ ^[0-9]+$ ]] || pulls_calls=0
	[[ "$repo2_calls" =~ ^[0-9]+$ ]] || repo2_calls=0

	assert_eq "0" "$rc" "queued scan short-circuit exits 0"
	assert_eq "2" "$gate_calls" "queued scan stops on denial without probing orphan scan"
	assert_eq "0" "$pulls_calls" "orphan PR list skipped after queued scan denial"
	assert_eq "0" "$repo2_calls" "repo-two skipped after queued scan denial"
	return 0
}

main() {
	test_worker_reserve_startup_deferral
	test_worker_reserve_override
	test_orphan_scan_short_circuits_on_denial
	test_queued_scan_short_circuits_on_denial

	printf 'Summary: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
	[[ "$FAIL_COUNT" -eq 0 ]]
}

main "$@"
