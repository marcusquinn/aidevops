#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
TEST_ROOT="$(mktemp -d -t disk-capacity.XXXXXX)"
REAL_AWK="$(command -v awk)"
TESTS_RUN=0
TESTS_FAILED=0

cleanup() {
	rm -rf "$TEST_ROOT"
	return 0
}
trap cleanup EXIT

mkdir -p "$TEST_ROOT/bin" "$TEST_ROOT/existing"
cat >"$TEST_ROOT/bin/df" <<'EOF'
#!/usr/bin/env bash
if [[ "${DF_FAIL:-0}" == "1" ]]; then
	exit 1
fi
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/test %s 1 %s 1%% /test\n' "${DF_TOTAL_KB}" "${DF_AVAILABLE_KB}"
exit 0
EOF
chmod +x "$TEST_ROOT/bin/df"
# GH#37922: deterministic quota and timeout stubs; never reads host quotas.
cat >"$TEST_ROOT/bin/quota" <<'EOF'
#!/usr/bin/env bash
[[ -z "${QUOTA_ARGS_LOG:-}" ]] || printf '%s\n' "$*" >"$QUOTA_ARGS_LOG"
printf '%b' "${QUOTA_OUTPUT:-Disk quotas for user test (uid 1000): none\n}"
exit "${QUOTA_RC:-0}"
EOF
cat >"$TEST_ROOT/bin/timeout" <<'EOF'
#!/usr/bin/env bash
shift
exec "$@"
EOF
chmod +x "$TEST_ROOT/bin/quota" "$TEST_ROOT/bin/timeout"
# GH#40266: uname/osascript stubs keep macOS hosts from probing real APFS
# important-usage capacity; every case defaults to a non-Darwin host.
cat >"$TEST_ROOT/bin/uname" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${UNAME_S:-Linux}"
EOF
cat >"$TEST_ROOT/bin/osascript" <<'EOF'
#!/usr/bin/env bash
[[ -z "${OSASCRIPT_ARGS_LOG:-}" ]] || printf '%s\n' "${@: -1}" >"$OSASCRIPT_ARGS_LOG"
printf '%s\n' "${IMPORTANT_BYTES:-}"
exit "${OSASCRIPT_RC:-0}"
EOF
chmod +x "$TEST_ROOT/bin/uname" "$TEST_ROOT/bin/osascript"
QUOTA_HEADER='Disk quotas for user test (uid 1000):\n     Filesystem  blocks   quota   limit   grace   files   quota   limit   grace\n'

pass() {
	local description="$1"
	TESTS_RUN=$((TESTS_RUN + 1))
	printf 'PASS %s\n' "$description"
	return 0
}

fail() {
	local description="$1"
	local detail="${2:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf 'FAIL %s%s\n' "$description" "${detail:+ — $detail}"
	return 0
}

# shellcheck source=../disk-capacity-lib.sh
source "$SCRIPT_DIR/../disk-capacity-lib.sh"

run_check() {
	local total_kb="$1"
	local available_kb="$2"
	local expected_rc="$3"
	local expected_reason="$4"
	local rc=0
	DF_TOTAL_KB="$total_kb" DF_AVAILABLE_KB="$available_kb" PATH="$TEST_ROOT/bin:$(dirname "$REAL_AWK"):/usr/bin:/bin" \
		aidevops_worktree_capacity_check "$TEST_ROOT/existing/new/path" || rc=$?
	if [[ "$rc" -eq "$expected_rc" && "$AIDEVOPS_DISK_CAPACITY_REASON" == "$expected_reason" ]]; then
		pass "$expected_reason"
		return 0
	fi
	fail "$expected_reason" "rc=$rc reason=$AIDEVOPS_DISK_CAPACITY_REASON"
	return 0
}

run_check 209715200 20971520 0 available
run_check 209715200 4194304 1 below-minimum-kb
run_check 1048576000 41943040 1 below-minimum-percent
run_check 104857600 5242880 0 available
# GH#38026: on 2000 GiB the 5% floor is capped at 50 GiB: 80 GiB admits,
# 40 GiB still blocks.
run_check 2097152000 83886080 0 available
run_check 2097152000 41943040 1 below-minimum-percent

capacity_rc=0
DF_FAIL=1 PATH="$TEST_ROOT/bin:$(dirname "$REAL_AWK"):/usr/bin:/bin" \
	aidevops_worktree_capacity_check "$TEST_ROOT/existing" || capacity_rc=$?
if [[ "$capacity_rc" -eq 2 && "$AIDEVOPS_DISK_CAPACITY_REASON" == "capacity-unknown" ]]; then
	pass "capacity-unknown"
else
	fail "capacity-unknown" "rc=$capacity_rc reason=$AIDEVOPS_DISK_CAPACITY_REASON"
fi

# GH#37922: df reports 100 GiB free on 200 GiB; only quota evidence differs.
run_quota_check() {
	local description="$1"
	local quota_output="$2"
	local quota_rc="$3"
	local expected_rc="$4"
	local expected_reason="$5"
	local expected_state="$6"
	local rc=0
	QUOTA_OUTPUT="$quota_output" QUOTA_RC="$quota_rc" DF_TOTAL_KB=209715200 DF_AVAILABLE_KB=104857600 \
		PATH="$TEST_ROOT/bin:$(dirname "$REAL_AWK"):/usr/bin:/bin" \
		aidevops_worktree_capacity_check "$TEST_ROOT/existing" || rc=$?
	if [[ "$rc" -eq "$expected_rc" && "$AIDEVOPS_DISK_CAPACITY_REASON" == "$expected_reason" &&
		"$AIDEVOPS_DISK_QUOTA_STATE" == "$expected_state" ]]; then
		pass "$description"
		return 0
	fi
	fail "$description" "rc=$rc reason=$AIDEVOPS_DISK_CAPACITY_REASON state=$AIDEVOPS_DISK_QUOTA_STATE"
	return 0
}

run_quota_check "no quota limits" "" 0 0 available none
run_quota_check "quota block hard limit reached" \
	"${QUOTA_HEADER}      /dev/test 262144000* 250000000 262144000 1 10 0 0 0\n" 1 1 quota-exhausted exhausted
run_quota_check "quota file hard limit reached" \
	"${QUOTA_HEADER}      /dev/test 1000 0 0 0 500* 0 500 0\n" 1 1 quota-exhausted exhausted
run_quota_check "quota soft grace expired" \
	"${QUOTA_HEADER}      /dev/test 2000* 1000 0 1 10 0 0 0\n" 1 1 quota-exhausted exhausted
run_quota_check "quota headroom below minimum" \
	"${QUOTA_HEADER}      /dev/test 259000000 0 262144000 0 10 0 0 0\n" 0 1 quota-below-minimum-kb limited
run_quota_check "ample quota headroom" \
	"${QUOTA_HEADER}      /dev/test 1000 0 62914560 0 10 0 0 0\n" 0 0 available limited
if [[ "$AIDEVOPS_DISK_CAPACITY_SOURCE" == quota && "$AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB" -eq 62913560 ]]; then
	pass "effective capacity uses quota headroom"
else
	fail "effective capacity uses quota headroom" "source=$AIDEVOPS_DISK_CAPACITY_SOURCE available=$AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB"
fi
run_quota_check "quota report without rows is unavailable" \
	"quota: Mountpoint (or device) /test not found or has no quota enabled.\n" 1 0 available unavailable
run_quota_check "unparseable quota row is unavailable" \
	"${QUOTA_HEADER}      /dev/test lots 0 limit 0 10 0 0 0\n" 1 0 available unavailable

quota_rc=0
AIDEVOPS_DISK_QUOTA_COMMAND=aidevops-missing-quota DF_TOTAL_KB=209715200 DF_AVAILABLE_KB=104857600 \
	PATH="$TEST_ROOT/bin:$(dirname "$REAL_AWK"):/usr/bin:/bin" \
	aidevops_worktree_capacity_check "$TEST_ROOT/existing" || quota_rc=$?
if [[ "$quota_rc" -eq 0 && "$AIDEVOPS_DISK_QUOTA_STATE" == unsupported ]]; then
	pass "missing quota tool is unsupported"
else
	fail "missing quota tool is unsupported" "rc=$quota_rc state=$AIDEVOPS_DISK_QUOTA_STATE"
fi

QUOTA_ARGS_LOG="$TEST_ROOT/quota-args" DF_TOTAL_KB=209715200 DF_AVAILABLE_KB=104857600 \
	PATH="$TEST_ROOT/bin:$(dirname "$REAL_AWK"):/usr/bin:/bin" \
	aidevops_worktree_capacity_check "$TEST_ROOT/existing" || true
if [[ "$(cat "$TEST_ROOT/quota-args" 2>/dev/null)" == "-w -p -u -g -f /test" ]]; then
	pass "quota probe targets the df mount point"
else
	fail "quota probe targets the df mount point" "args=$(cat "$TEST_ROOT/quota-args" 2>/dev/null)"
fi

# GH#40266: 2000 GiB volume, 50 GiB capped floor. Args: description, uname,
# important bytes, osascript rc, purgeable opt-in, df available KB, expected
# rc, reason and important-usage state.
run_important_check() {
	local description="$1"
	local uname_s="$2"
	local important_bytes="$3"
	local osascript_rc="$4"
	local count_purgeable="$5"
	local available_kb="$6"
	local expected_rc="$7"
	local expected_reason="$8"
	local expected_state="$9"
	local rc=0
	UNAME_S="$uname_s" IMPORTANT_BYTES="$important_bytes" OSASCRIPT_RC="$osascript_rc" \
		AIDEVOPS_DISK_COUNT_PURGEABLE="$count_purgeable" DF_TOTAL_KB=2097152000 DF_AVAILABLE_KB="$available_kb" \
		OSASCRIPT_ARGS_LOG="$TEST_ROOT/osascript-args" PATH="$TEST_ROOT/bin:$(dirname "$REAL_AWK"):/usr/bin:/bin" \
		aidevops_worktree_capacity_check "$TEST_ROOT/existing" || rc=$?
	if [[ "$rc" -eq "$expected_rc" && "$AIDEVOPS_DISK_CAPACITY_REASON" == "$expected_reason" &&
		"$AIDEVOPS_DISK_IMPORTANT_STATE" == "$expected_state" ]]; then
		pass "$description"
		return 0
	fi
	fail "$description" "rc=$rc reason=$AIDEVOPS_DISK_CAPACITY_REASON state=$AIDEVOPS_DISK_IMPORTANT_STATE"
	return 0
}

# 40 GiB df headroom is below the 50 GiB floor; 600 GiB important-usage covers it.
run_important_check "purgeable capacity satisfies the percentage floor" Darwin 644245094400 0 1 41943040 0 available measured
if [[ "$AIDEVOPS_DISK_IMPORTANT_AVAILABLE_KB" -eq 629145600 && "$(cat "$TEST_ROOT/osascript-args" 2>/dev/null)" == "$TEST_ROOT/existing" ]]; then
	pass "important-usage probe receives the probe path as argv"
else
	fail "important-usage probe receives the probe path as argv" "kb=$AIDEVOPS_DISK_IMPORTANT_AVAILABLE_KB args=$(cat "$TEST_ROOT/osascript-args" 2>/dev/null)"
fi
run_important_check "insufficient purgeable capacity still blocks" Darwin 48318382080 0 1 41943040 1 below-minimum-percent measured
run_important_check "purgeable opt-out keeps the raw floor" Darwin 644245094400 0 0 41943040 1 below-minimum-percent disabled
run_important_check "absolute minimum stays on raw df" Darwin 644245094400 0 1 4194304 1 below-minimum-kb unavailable
run_important_check "failed important-usage probe fails closed" Darwin 644245094400 1 1 41943040 1 below-minimum-percent unavailable
run_important_check "non-numeric important-usage reply fails closed" Darwin "error" 0 1 41943040 1 below-minimum-percent unavailable
run_important_check "non-Darwin host has no purgeable credit" Linux 644245094400 0 1 41943040 1 below-minimum-percent unsupported
rm -f "$TEST_ROOT/osascript-args"
run_important_check "headroom above the floor never probes" Darwin 644245094400 0 1 83886080 0 available unavailable
if [[ ! -e "$TEST_ROOT/osascript-args" ]]; then
	pass "important-usage probe skipped when df meets the floor"
else
	fail "important-usage probe skipped when df meets the floor"
fi

# GH#41330: advisory-only figures on an absolute-minimum refusal; the gate
# decision and reason token stay unchanged. The tmutil stub lists one snapshot.
cat >"$TEST_ROOT/bin/tmutil" <<'EOF'
#!/usr/bin/env bash
printf 'Snapshot dates for volume:\ncom.apple.TimeMachine.2026-12-04-010101.local\n'
EOF
chmod +x "$TEST_ROOT/bin/tmutil"
run_hint() {
	local important_bytes="$1"
	HINT_OUT=$(UNAME_S=Darwin IMPORTANT_BYTES="$important_bytes" OSASCRIPT_RC=0 \
		DF_TOTAL_KB=2097152000 DF_AVAILABLE_KB=4194304 PATH="$TEST_ROOT/bin:$(dirname "$REAL_AWK"):/usr/bin:/bin" \
		bash -c 'source "$1"; rc=0; aidevops_worktree_capacity_check "$2" || rc=$?; printf "RC=%s REASON=%s\n" "$rc" "$AIDEVOPS_DISK_CAPACITY_REASON"; aidevops_disk_capacity_reclaim_hint' _ "$SCRIPT_DIR/../disk-capacity-lib.sh" "$TEST_ROOT/existing")
	return 0
}
run_hint 644245094400
if [[ "$HINT_OUT" == *"RC=1 REASON=below-minimum-kb"* && "$HINT_OUT" == *"raw df available 4.0G"* &&
	"$HINT_OUT" == *"(df plus purgeable) 600.0G"* && "$HINT_OUT" == *"1 Time Machine local snapshot(s)"* &&
	"$HINT_OUT" == *"blocked on raw df by design"* && "$HINT_OUT" == *"never deletes backups"* ]]; then
	pass "absolute-minimum refusal reports raw df, measured important usage and snapshots"
else
	fail "absolute-minimum refusal reports raw df, measured important usage and snapshots" "$HINT_OUT"
fi
run_hint "error"
if [[ "$HINT_OUT" == *"RC=1 REASON=below-minimum-kb"* && "$HINT_OUT" == *"(df plus purgeable) unavailable"* ]]; then
	pass "failed probe prints unavailable without an invented figure"
else
	fail "failed probe prints unavailable without an invented figure" "$HINT_OUT"
fi

# GH#41417: name large toolchain caches on the blocked mount, largest first,
# without deleting them. Stubs report fixture cache dirs; the df stub places
# every path on /test, matching the blocked mount.
mkdir -p "$TEST_ROOT/gocache" "$TEST_ROOT/uvcache"
head -c 65536 /dev/zero >"$TEST_ROOT/gocache/blob"
head -c 16384 /dev/zero >"$TEST_ROOT/uvcache/blob"
cat >"$TEST_ROOT/bin/go" <<EOF
#!/usr/bin/env bash
[[ "\$*" == "env GOCACHE" ]] && printf '%s\n' "$TEST_ROOT/gocache"
exit 0
EOF
cat >"$TEST_ROOT/bin/uv" <<EOF
#!/usr/bin/env bash
[[ "\$*" == "cache dir" ]] && printf '%s\n' "$TEST_ROOT/uvcache"
[[ "\$1" == cache && "\$2" != dir ]] && touch "$TEST_ROOT/uvcache/CLEANED"
exit 0
EOF
chmod +x "$TEST_ROOT/bin/go" "$TEST_ROOT/bin/uv"
run_cache_hint() {
	local available_kb="$1"
	local min_kb="$2"
	HINT_OUT=$(AIDEVOPS_DISK_CACHE_HINT_MIN_KB="$min_kb" DF_TOTAL_KB=209715200 DF_AVAILABLE_KB="$available_kb" \
		PATH="$TEST_ROOT/bin:$(dirname "$REAL_AWK"):/usr/bin:/bin" \
		bash -c 'source "$1"; rc=0; aidevops_worktree_capacity_check "$2" || rc=$?; printf "RC=%s REASON=%s\n" "$rc" "$AIDEVOPS_DISK_CAPACITY_REASON"; aidevops_disk_capacity_reclaim_hint' _ "$SCRIPT_DIR/../disk-capacity-lib.sh" "$TEST_ROOT/existing")
	return 0
}
run_cache_hint 4194304 1
if [[ "$HINT_OUT" == *"RC=1 REASON=below-minimum-kb"* && "$HINT_OUT" == *"regenerable toolchain caches on /test: Go build cache"*"(go clean -cache), uv cache"*"(uv cache prune)"* &&
	"$HINT_OUT" == *"never cleans them automatically"* && -f "$TEST_ROOT/gocache/blob" && ! -e "$TEST_ROOT/uvcache/CLEANED" ]]; then
	pass "below-minimum refusal names toolchain caches largest first without cleaning them"
else
	fail "below-minimum refusal names toolchain caches largest first without cleaning them" "$HINT_OUT"
fi
run_cache_hint 4194304 1048576
if [[ "$HINT_OUT" == *"RC=1 REASON=below-minimum-kb"* && "$HINT_OUT" != *"toolchain caches"* ]]; then
	pass "caches below the size threshold are not reported"
else
	fail "caches below the size threshold are not reported" "$HINT_OUT"
fi
run_cache_hint 20971520 1
if [[ "$HINT_OUT" == *"RC=0 REASON=available"* && "$HINT_OUT" != *"toolchain caches"* ]]; then
	pass "no cache advisory when capacity is available"
else
	fail "no cache advisory when capacity is available" "$HINT_OUT"
fi

printf 'Results: %s passed, %s failed\n' "$((TESTS_RUN - TESTS_FAILED))" "$TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]]
