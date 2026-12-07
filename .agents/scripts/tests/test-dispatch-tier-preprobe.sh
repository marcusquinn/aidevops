#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Unit tests for GH#42012: local pre-wave tier availability probe and wave short-circuit.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS_COUNT=0
FAIL_COUNT=0

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

assert_eq() {
	local expected="$1" actual="$2" label="$3"
	if [[ "$expected" == "$actual" ]]; then
		PASS_COUNT=$((PASS_COUNT + 1))
		printf 'PASS: %s\n' "$label"
	else
		FAIL_COUNT=$((FAIL_COUNT + 1))
		printf 'FAIL: %s (expected=%q actual=%q)\n' "$label" "$expected" "$actual" >&2
	fi
	return 0
}

export HOME="${TEST_ROOT}/home"
mkdir -p "$HOME"
LOGFILE="${TEST_ROOT}/pulse.log"
: >"$LOGFILE"
AIDEVOPS_HEADLESS_RUNTIME_DIR="${TEST_ROOT}/runtime-state"
export AIDEVOPS_HEADLESS_RUNTIME_DIR

# shellcheck source=../pulse-dispatch-worker-gates.sh
source "${SCRIPT_DIR}/pulse-dispatch-worker-gates.sh"

# Helper to build a controllable fake select helper.
SELECT_LOG="${TEST_ROOT}/select-calls.log"
FAKE_HELPER="${TEST_ROOT}/fake-headless.sh"
MODE_FILE="${TEST_ROOT}/mode"
cat >"$FAKE_HELPER" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${SELECT_LOG}"
mode=\$(<"${MODE_FILE}")
case "\${mode}|\$*" in
all_exhausted*"select --role worker --tier "*)
	tier="\${*##* }"
	printf '[WARNING] tier_selection_unavailable tier=%s reasons=a/%s=oauth_pool_exhausted\n' "\$tier" "\$tier" >&2
	exit 75
	;;
thinking_only*"select --role worker --tier thinking")
	printf '[WARNING] tier_selection_unavailable tier=thinking reasons=a/think=oauth_pool_exhausted\n' >&2
	exit 75
	;;
thinking_only*"select --role worker --tier standard")
	printf 'a/std\n'
	exit 0
	;;
healthy*"select --role worker --tier thinking")
	printf 'a/think\n'
	exit 0
	;;
esac
exit 0
EOF
chmod +x "$FAKE_HELPER"
HEADLESS_RUNTIME_HELPER="$FAKE_HELPER"

CANDS_PLAIN="${TEST_ROOT}/cands-plain.jsonl"
printf '{"number":101,"repo_slug":"owner/repo"}\n{"number":102,"repo_slug":"owner/repo"}\n' >"$CANDS_PLAIN"
CANDS_OVERRIDE="${TEST_ROOT}/cands-override.jsonl"
printf '{"number":103,"repo_slug":"owner/repo","model_override":"custom/model"}\n' >"$CANDS_OVERRIDE"

# 1. All 3 tiers exhausted -> preprobe returns 0 (short-circuit wave) and writes all 3 markers.
rm -rf "${AIDEVOPS_HEADLESS_RUNTIME_DIR}/tier-unavailable"
: >"$SELECT_LOG"
printf 'all_exhausted\n' >"$MODE_FILE"
rc=0
_dlw_tier_unavailable_preprobe_wave "$CANDS_PLAIN" || rc=$?
assert_eq "0" "$rc" "all tiers exhausted short-circuits wave"
assert_eq "3" "$(wc -l <"$SELECT_LOG" | tr -d ' ')" "probed thinking, standard, simple once each"
assert_eq "1" "$([[ -f "${AIDEVOPS_HEADLESS_RUNTIME_DIR}/tier-unavailable/thinking" ]] && printf 1 || printf 0)" "thinking marker recorded"
assert_eq "1" "$([[ -f "${AIDEVOPS_HEADLESS_RUNTIME_DIR}/tier-unavailable/standard" ]] && printf 1 || printf 0)" "standard marker recorded"
assert_eq "1" "$([[ -f "${AIDEVOPS_HEADLESS_RUNTIME_DIR}/tier-unavailable/simple" ]] && printf 1 || printf 0)" "simple marker recorded"
assert_eq "1" "$(grep -q 'skipping wave — all worker tiers currently unselectable' "$LOGFILE" && printf 1 || printf 0)" "wave-skip log emitted"

# Second call while markers are fresh makes zero additional select calls and still short-circuits.
: >"$SELECT_LOG"
rc=0
_dlw_tier_unavailable_preprobe_wave "$CANDS_PLAIN" || rc=$?
assert_eq "0" "$rc" "fresh markers keep short-circuiting wave"
assert_eq "0" "$(wc -l <"$SELECT_LOG" | tr -d ' ')" "fresh markers incur zero extra select calls"

# 2. Candidate with model_override prevents wave short-circuit so per-candidate pin check runs.
rc=0
_dlw_tier_unavailable_preprobe_wave "$CANDS_OVERRIDE" || rc=$?
assert_eq "1" "$rc" "candidate with model_override bypasses wave short-circuit"

# 3. TTL=0 disables pre-probing and returns 1 (proceed).
: >"$SELECT_LOG"
rc=0
PULSE_TIER_UNAVAILABLE_TTL_SECONDS=0 _dlw_tier_unavailable_preprobe_wave "$CANDS_PLAIN" || rc=$?
assert_eq "1" "$rc" "TTL=0 disables wave pre-probe"
assert_eq "0" "$(wc -l <"$SELECT_LOG" | tr -d ' ')" "TTL=0 makes zero select calls"

# 4. Partial exhaustion (thinking=75, standard=0): returns 1 (proceed), records thinking, clears standard, skips simple probe.
rm -rf "${AIDEVOPS_HEADLESS_RUNTIME_DIR}/tier-unavailable"
: >"$SELECT_LOG"
printf 'thinking_only\n' >"$MODE_FILE"
rc=0
_dlw_tier_unavailable_preprobe_wave "$CANDS_PLAIN" || rc=$?
assert_eq "1" "$rc" "partial exhaustion (standard selectable) allows wave to proceed"
assert_eq "2" "$(wc -l <"$SELECT_LOG" | tr -d ' ')" "partial exhaustion probes thinking and standard only"
assert_eq "1" "$([[ -f "${AIDEVOPS_HEADLESS_RUNTIME_DIR}/tier-unavailable/thinking" ]] && printf 1 || printf 0)" "thinking marker recorded on partial exhaustion"
assert_eq "0" "$([[ -f "${AIDEVOPS_HEADLESS_RUNTIME_DIR}/tier-unavailable/standard" ]] && printf 1 || printf 0)" "standard marker absent when selectable"

# 5. Healthy runner (thinking=0): single local probe and proceeds immediately.
rm -rf "${AIDEVOPS_HEADLESS_RUNTIME_DIR}/tier-unavailable"
: >"$SELECT_LOG"
printf 'healthy\n' >"$MODE_FILE"
rc=0
_dlw_tier_unavailable_preprobe_wave "$CANDS_PLAIN" || rc=$?
assert_eq "1" "$rc" "healthy runner proceeds"
assert_eq "1" "$(wc -l <"$SELECT_LOG" | tr -d ' ')" "healthy runner runs only 1 local select probe (thinking)"

printf 'Summary: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
[[ "$FAIL_COUNT" -eq 0 ]]
