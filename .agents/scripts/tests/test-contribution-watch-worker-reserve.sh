#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Regression tests for contribution-watch-helper.sh REST-core worker-reserve
# startup deferral, AIDEVOPS_IGNORE_WORKER_RESERVE=1 override, and mid-loop
# backfill break preserving last_backfill.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
HELPER_SH="${SCRIPT_DIR}/contribution-watch-helper.sh"

PASS_COUNT=0
FAIL_COUNT=0

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/aidevops-contrib-reserve.XXXXXX")" || exit 1
trap 'rm -rf "$TEST_ROOT"' EXIT

# Isolate from live host state and inherited quota overrides.
unset AIDEVOPS_IGNORE_WORKER_RESERVE \
	AIDEVOPS_SKIP_PULSE_CIRCUIT_BREAKER \
	AIDEVOPS_PULSE_WORKER_RESERVE_PERCENT \
	AIDEVOPS_PULSE_REST_CORE_RESERVE \
	AIDEVOPS_PULSE_REST_CORE_HARD_FLOOR \
	AIDEVOPS_PULSE_REST_CORE_BUDGET_REMAINING \
	AIDEVOPS_PULSE_REST_CORE_BUDGET_LIMIT \
	AIDEVOPS_PULSE_REST_CORE_BUDGET_CLASS \
	AIDEVOPS_PULSE_REST_CORE_CACHE \
	AIDEVOPS_GH_TRANSPORT_STATE_DIR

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

setup_fixture() {
	local home_dir="$1"
	local bin_dir="$2"
	mkdir -p "${home_dir}/.aidevops/cache" "${home_dir}/.aidevops/logs" "${home_dir}/.aidevops/.pid" "${home_dir}/.config/aidevops" "$bin_dir"
	printf '{"initialized_repos":[]}\n' >"${home_dir}/.config/aidevops/repos.json"
	cat >"${home_dir}/.aidevops/cache/contribution-watch.json" <<'EOF'
{
  "version": 2,
  "last_scan": "2026-12-07T00:00:00Z",
  "last_backfill": "2026-12-01T00:00:00Z",
  "items": {
    "extorg/repo-one#1": {"type": "issue", "role": "participant", "title": "First", "last_our_comment": "2026-12-01T00:00:00Z", "last_any_comment": "2026-12-01T00:00:00Z", "last_notified": "", "hot_until": ""},
    "extorg/repo-two#2": {"type": "issue", "role": "participant", "title": "Second", "last_our_comment": "2026-12-01T00:00:00Z", "last_any_comment": "2026-12-01T00:00:00Z", "last_notified": "", "hot_until": ""}
  }
}
EOF
	cat >"${bin_dir}/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${CW_GH_LOG:-/dev/null}"
if [[ "${1:-}" == "auth" && "${2:-}" == "status" ]]; then
	[[ "${CW_AUTH_FAIL:-0}" != "1" ]] && exit 0
	exit 1
fi
if [[ "${1:-}" == "api" && "${2:-}" == "-i" && "${3:-}" == "user" ]]; then
	rem="${CW_REST_REMAINING:-4000}"
	lim="${CW_REST_LIMIT:-5000}"
	if [[ -n "${CW_DYNAMIC_REMAINING_FILE:-}" && -f "${CW_DYNAMIC_REMAINING_FILE}" ]]; then
		read -r rem <"${CW_DYNAMIC_REMAINING_FILE}"
	fi
	reset_ts=$(( $(date -u +%s) + 3600 ))
	printf 'HTTP/2 200 \r\nx-ratelimit-remaining: %s\r\nx-ratelimit-limit: %s\r\nx-ratelimit-reset: %s\r\nx-ratelimit-resource: core\r\n\r\n{"login":"selfbot"}\n' "$rem" "$lim" "$reset_ts"
	exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == "user" ]]; then
	printf 'selfbot\n'
	exit 0
fi
if [[ "$*" == *"notifications?"* ]]; then
	printf '[]\n'
	exit 0
fi
if [[ "$*" == *"extorg/repo-one/issues/1/comments"* ]]; then
	if [[ -n "${CW_DROP_AFTER_FIRST_ITEM:-}" ]]; then
		printf '500\n' >"${CW_DYNAMIC_REMAINING_FILE}"
		rm -f "${AIDEVOPS_PULSE_REST_CORE_CACHE:-${HOME}/.aidevops/cache/pulse-rest-core.json}"
	fi
	printf '[]\n'
	exit 0
fi
printf '[]\n'
exit 0
GH
	chmod +x "${bin_dir}/gh"
	return 0
}

test_startup_deferral() {
	local home_dir="${TEST_ROOT}/home-defer"
	local bin_dir="${TEST_ROOT}/bin-defer"
	local gh_log="${TEST_ROOT}/gh-defer.log"
	local err_file="${TEST_ROOT}/err-defer.log"
	setup_fixture "$home_dir" "$bin_dir"
	: >"$gh_log"

	local cache_file="${home_dir}/.aidevops/cache/pulse-rest-core.json"
	local state_dir="${home_dir}/.aidevops/gh-transport"
	local rc=0
	HOME="$home_dir" PATH="${bin_dir}:${PATH}" CW_GH_LOG="$gh_log" \
		AIDEVOPS_PULSE_REST_CORE_CACHE="$cache_file" AIDEVOPS_GH_TRANSPORT_STATE_DIR="$state_dir" \
		CW_REST_REMAINING=500 CW_REST_LIMIT=5000 \
		bash "$HELPER_SH" scan >/dev/null 2>"$err_file" || rc=$?
	local notif_calls=0
	notif_calls=$(grep -c 'notifications?' "$gh_log" 2>/dev/null || true)
	assert_eq "0" "$rc" "scan under worker reserve exits 0"
	assert_eq "0" "$notif_calls" "scan under worker reserve makes 0 notifications API calls"
	assert_eq "yes" "$(grep -q 'Deferring scan: REST-core worker reserve active' "$err_file" && echo yes || echo no)" "scan emits worker-reserve deferral message"

	rm -f "$cache_file"
	rc=0
	HOME="$home_dir" PATH="${bin_dir}:${PATH}" CW_GH_LOG="$gh_log" \
		AIDEVOPS_PULSE_REST_CORE_CACHE="$cache_file" AIDEVOPS_GH_TRANSPORT_STATE_DIR="$state_dir" \
		CW_REST_REMAINING=500 CW_REST_LIMIT=5000 \
		bash "$HELPER_SH" seed --dry-run >/dev/null 2>"$err_file" || rc=$?
	assert_eq "0" "$rc" "seed under worker reserve exits 0"
	assert_eq "yes" "$(grep -q 'Deferring seed: REST-core worker reserve active' "$err_file" && echo yes || echo no)" "seed emits worker-reserve deferral message"

	rm -f "$cache_file"
	rc=0
	HOME="$home_dir" PATH="${bin_dir}:${PATH}" CW_GH_LOG="$gh_log" CW_AUTH_FAIL=1 \
		AIDEVOPS_PULSE_REST_CORE_CACHE="$cache_file" AIDEVOPS_GH_TRANSPORT_STATE_DIR="$state_dir" \
		CW_REST_REMAINING=500 CW_REST_LIMIT=5000 \
		bash "$HELPER_SH" scan >/dev/null 2>"$err_file" || rc=$?
	assert_eq "1" "$rc" "unauthenticated scan still fails with exit 1 instead of masking as reserve deferral"
	return 0
}

test_override_and_mid_loop_backfill() {
	local home_dir="${TEST_ROOT}/home-override"
	local bin_dir="${TEST_ROOT}/bin-override"
	local gh_log="${TEST_ROOT}/gh-override.log"
	setup_fixture "$home_dir" "$bin_dir"
	: >"$gh_log"

	local rc=0
	HOME="$home_dir" PATH="${bin_dir}:${PATH}" CW_GH_LOG="$gh_log" \
		AIDEVOPS_PULSE_REST_CORE_CACHE="${home_dir}/.aidevops/cache/pulse-rest-core.json" \
		AIDEVOPS_GH_TRANSPORT_STATE_DIR="${home_dir}/.aidevops/gh-transport" \
		CW_REST_REMAINING=500 CW_REST_LIMIT=5000 AIDEVOPS_IGNORE_WORKER_RESERVE=1 \
		bash "$HELPER_SH" scan >/dev/null 2>&1 || rc=$?
	local notif_calls=0
	notif_calls=$(grep -c 'notifications?' "$gh_log" 2>/dev/null || true)
	assert_eq "0" "$rc" "override scan exits 0"
	assert_eq "1" "$notif_calls" "AIDEVOPS_IGNORE_WORKER_RESERVE=1 proceeds to notifications API"

	local mid_home="${TEST_ROOT}/home-mid"
	local mid_bin="${TEST_ROOT}/bin-mid"
	local mid_log="${TEST_ROOT}/gh-mid.log"
	local rem_file="${TEST_ROOT}/rem-mid.txt"
	setup_fixture "$mid_home" "$mid_bin"
	: >"$mid_log"
	printf '4000\n' >"$rem_file"

	rc=0
	HOME="$mid_home" PATH="${mid_bin}:${PATH}" CW_GH_LOG="$mid_log" \
		AIDEVOPS_PULSE_REST_CORE_CACHE="${mid_home}/.aidevops/cache/pulse-rest-core.json" \
		AIDEVOPS_GH_TRANSPORT_STATE_DIR="${mid_home}/.aidevops/gh-transport" \
		CW_DYNAMIC_REMAINING_FILE="$rem_file" CW_DROP_AFTER_FIRST_ITEM=1 \
		bash "$HELPER_SH" scan --backfill >/dev/null 2>&1 || rc=$?
	local repo2_calls=0
	repo2_calls=$(grep -c 'extorg/repo-two' "$mid_log" 2>/dev/null || true)
	local last_backfill=""
	last_backfill=$(jq -r '.last_backfill' "${mid_home}/.aidevops/cache/contribution-watch.json")
	assert_eq "0" "$rc" "mid-loop backfill reserve drop exits 0"
	assert_eq "0" "$repo2_calls" "mid-loop backfill reserve drop skips second tracked item"
	assert_eq "2026-12-01T00:00:00Z" "$last_backfill" "mid-loop backfill deferral preserves last_backfill timestamp"
	return 0
}

main() {
	test_startup_deferral
	test_override_and_mid_loop_backfill
	printf 'Summary: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
	if [[ "$FAIL_COUNT" -ne 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
