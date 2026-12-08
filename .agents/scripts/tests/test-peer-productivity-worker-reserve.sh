#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Regression tests for GH#42099: peer-productivity-monitor.sh worker-reserve
# deferral at startup, AIDEVOPS_IGNORE_WORKER_RESERVE=1 override, and mid-loop
# deferral preserving existing peer state and dispatch-override.conf.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
MONITOR_SH="${SCRIPT_DIR}/peer-productivity-monitor.sh"

PASS_COUNT=0
FAIL_COUNT=0

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/aidevops-peer-reserve.XXXXXX")" || exit 1
trap 'rm -rf "$TEST_ROOT"' EXIT

# Isolate from live host state and inherited quota overrides.
unset AIDEVOPS_IGNORE_WORKER_RESERVE \
	AIDEVOPS_SKIP_PULSE_CIRCUIT_BREAKER \
	AIDEVOPS_PULSE_WORKER_RESERVE_PERCENT \
	AIDEVOPS_PULSE_REST_CORE_RESERVE \
	AIDEVOPS_PULSE_REST_CORE_HARD_FLOOR \
	AIDEVOPS_PULSE_REST_CORE_BUDGET_REMAINING \
	AIDEVOPS_PULSE_REST_CORE_BUDGET_LIMIT \
	AIDEVOPS_PULSE_REST_CORE_BUDGET_CLASS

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

setup_peer_fixture() {
	local home_dir="$1"
	local bin_dir="$2"
	mkdir -p "${home_dir}/.config/aidevops" "${home_dir}/.aidevops/state" "${home_dir}/.aidevops/logs" "${home_dir}/.aidevops/cache" "$bin_dir"
	cat >"${home_dir}/.config/aidevops/repos.json" <<'EOF'
{
  "initialized_repos": [
    {"slug": "owner/repo-one", "pulse": true},
    {"slug": "owner/repo-two", "pulse": true}
  ]
}
EOF
	printf '{"peer1":{"current_action":"ignore","vote_history":["ignore","ignore","ignore"],"last_observed":"2026-12-07T00:00:00Z"}}\n' >"${home_dir}/.aidevops/state/peer-productivity-state.json"
	printf '# manual pin\nDISPATCH_OVERRIDE_PEER1="ignore"\n' >"${home_dir}/.config/aidevops/dispatch-override.conf"

	cat >"${bin_dir}/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${PEER_GH_LOG:-/dev/null}"
if [[ "${1:-}" == "api" && "${2:-}" == "-i" && "${3:-}" == "user" ]]; then
	rem="${PEER_REST_REMAINING:-4000}"
	lim="${PEER_REST_LIMIT:-5000}"
	if [[ -n "${PEER_DYNAMIC_REMAINING_FILE:-}" && -f "${PEER_DYNAMIC_REMAINING_FILE}" ]]; then
		read -r rem <"${PEER_DYNAMIC_REMAINING_FILE}"
	fi
	reset_ts=$(( $(date -u +%s) + 3600 ))
	printf 'HTTP/2 200 \r\nx-ratelimit-remaining: %s\r\nx-ratelimit-limit: %s\r\nx-ratelimit-reset: %s\r\nx-ratelimit-resource: core\r\n\r\n{"login":"selfbot"}\n' "$rem" "$lim" "$reset_ts"
	exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == "user" ]]; then
	printf 'selfbot\n'
	exit 0
fi
if [[ "${1:-}" == "issue" && "${2:-}" == "list" ]]; then
	if [[ -n "${PEER_DROP_AFTER_FIRST_REPO:-}" && "$*" == *"owner/repo-one"* ]]; then
		printf '500\n' >"${PEER_DYNAMIC_REMAINING_FILE}"
		rm -f "${HOME}/.aidevops/cache/pulse-rest-core.json"
	fi
	printf '[]\n'
	exit 0
fi
if [[ "${1:-}" == "pr" && "${2:-}" == "list" ]]; then
	printf '[]\n'
	exit 0
fi
exit 0
GH
	chmod +x "${bin_dir}/gh"
	return 0
}

# 1. Below reserve at startup: defers with 0 GraphQL list calls and preserves state/override files.
test_startup_reserve_deferral() {
	local home_dir="${TEST_ROOT}/home-defer"
	local bin_dir="${TEST_ROOT}/bin-defer"
	local gh_log="${TEST_ROOT}/gh-defer.log"
	setup_peer_fixture "$home_dir" "$bin_dir"
	: >"$gh_log"

	local rc=0
	HOME="$home_dir" PATH="${bin_dir}:${PATH}" PEER_GH_LOG="$gh_log" \
		PEER_REST_REMAINING=500 PEER_REST_LIMIT=5000 \
		bash "$MONITOR_SH" observe >/dev/null 2>&1 || rc=$?

	local list_calls
	list_calls=$(grep -Ec '^(issue|pr) list ' "$gh_log" 2>/dev/null || true)
	[[ "$list_calls" =~ ^[0-9]+$ ]] || list_calls=0
	assert_eq "0" "$rc" "below-reserve observe exits 0"
	assert_eq "0" "$list_calls" "below-reserve observe makes 0 issue/pr list GraphQL calls"
	assert_eq "ignore" "$(jq -r '.peer1.current_action' "${home_dir}/.aidevops/state/peer-productivity-state.json")" \
		"below-reserve observe preserves existing peer state"
	return 0
}

# 2. AIDEVOPS_IGNORE_WORKER_RESERVE=1 overrides reserve deferral.
test_reserve_override() {
	local home_dir="${TEST_ROOT}/home-override"
	local bin_dir="${TEST_ROOT}/bin-override"
	local gh_log="${TEST_ROOT}/gh-override.log"
	setup_peer_fixture "$home_dir" "$bin_dir"
	: >"$gh_log"

	local rc=0
	HOME="$home_dir" PATH="${bin_dir}:${PATH}" PEER_GH_LOG="$gh_log" \
		PEER_REST_REMAINING=500 PEER_REST_LIMIT=5000 AIDEVOPS_IGNORE_WORKER_RESERVE=1 \
		bash "$MONITOR_SH" observe >/dev/null 2>&1 || rc=$?

	local list_calls
	list_calls=$(grep -Ec '^(issue|pr) list ' "$gh_log" 2>/dev/null || true)
	[[ "$list_calls" =~ ^[0-9]+$ ]] || list_calls=0
	assert_eq "0" "$rc" "override observe exits 0"
	assert_eq "4" "$list_calls" "AIDEVOPS_IGNORE_WORKER_RESERVE=1 scans both repos (2 calls each)"
	return 0
}

# 3. Mid-loop reserve drop after repo-one skips repo-two and preserves state/override files.
test_mid_loop_reserve_drop() {
	local home_dir="${TEST_ROOT}/home-mid"
	local bin_dir="${TEST_ROOT}/bin-mid"
	local gh_log="${TEST_ROOT}/gh-mid.log"
	local rem_file="${TEST_ROOT}/rem-mid.txt"
	setup_peer_fixture "$home_dir" "$bin_dir"
	: >"$gh_log"
	printf '4000\n' >"$rem_file"

	local before_override=""
	before_override=$(cat "${home_dir}/.config/aidevops/dispatch-override.conf")

	local rc=0
	HOME="$home_dir" PATH="${bin_dir}:${PATH}" PEER_GH_LOG="$gh_log" \
		PEER_DYNAMIC_REMAINING_FILE="$rem_file" PEER_DROP_AFTER_FIRST_REPO=1 \
		bash "$MONITOR_SH" observe >/dev/null 2>&1 || rc=$?

	local repo2_calls
	repo2_calls=$(grep -c 'owner/repo-two' "$gh_log" 2>/dev/null || true)
	[[ "$repo2_calls" =~ ^[0-9]+$ ]] || repo2_calls=0
	assert_eq "0" "$rc" "mid-loop reserve drop exits 0 cleanly"
	assert_eq "0" "$repo2_calls" "mid-loop reserve drop skips repo-two"
	assert_eq "$before_override" "$(cat "${home_dir}/.config/aidevops/dispatch-override.conf")" \
		"mid-loop reserve drop preserves dispatch-override.conf untouched"
	return 0
}

main() {
	test_startup_reserve_deferral
	test_reserve_override
	test_mid_loop_reserve_drop

	printf 'Summary: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
	if [[ "$FAIL_COUNT" -ne 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
