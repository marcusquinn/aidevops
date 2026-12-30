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

# GH#41726: 200 GiB soft / 250 GiB hard; df still reports 100 GiB free.
# Grace 9999999999 is a running grace period; quota-less hosts are covered
# by the "no behaviour change" cases further below.
SOFT_OVER_ROW="${QUOTA_HEADER}      /dev/test 256901120* 209715200 262144000 9999999999 10 0 0 0\n"
run_soft_check() {
	local description="$1"
	local policy="$2"
	local quota_output="$3"
	local expected_rc="$4"
	local expected_reason="$5"
	local rc=0
	AIDEVOPS_DISK_QUOTA_SOFT_POLICY="$policy" QUOTA_OUTPUT="$quota_output" QUOTA_RC=1 \
		DF_TOTAL_KB=209715200 DF_AVAILABLE_KB=104857600 PATH="$TEST_ROOT/bin:$(dirname "$REAL_AWK"):/usr/bin:/bin" \
		aidevops_worktree_capacity_check "$TEST_ROOT/existing" || rc=$?
	if [[ "$rc" -eq "$expected_rc" && "$AIDEVOPS_DISK_CAPACITY_REASON" == "$expected_reason" ]]; then
		pass "$description"
		return 0
	fi
	fail "$description" "rc=$rc reason=$AIDEVOPS_DISK_CAPACITY_REASON policy=$AIDEVOPS_DISK_QUOTA_SOFT_POLICY_EFFECTIVE soft=$AIDEVOPS_DISK_QUOTA_SOFT_EXCEEDED"
	return 0
}
run_soft_check "soft limit exceeded with grace running blocks" block "$SOFT_OVER_ROW" 1 quota-soft-exceeded
if [[ "$AIDEVOPS_DISK_QUOTA_STATE" == limited && "$AIDEVOPS_DISK_QUOTA_SOFT_EXCEEDED" -eq 1 &&
	"$AIDEVOPS_DISK_QUOTA_HEADROOM_KB" -eq 5242880 && "$AIDEVOPS_DISK_QUOTA_SOFT_LIMIT_KB" -eq 209715200 ]]; then
	pass "soft-exceeded state keeps hard headroom evidence"
else
	fail "soft-exceeded state keeps hard headroom evidence" "state=$AIDEVOPS_DISK_QUOTA_STATE soft=$AIDEVOPS_DISK_QUOTA_SOFT_EXCEEDED hard=$AIDEVOPS_DISK_QUOTA_HEADROOM_KB"
fi
run_soft_check "warn policy admits soft overrun on hard headroom" warn "$SOFT_OVER_ROW" 0 available
if [[ "$AIDEVOPS_DISK_CAPACITY_WARNING" == quota-soft-exceeded ]] &&
	AIDEVOPS_WORKTREE_CLEANUP_FREE_KB=1 AIDEVOPS_WORKTREE_CLEANUP_FREE_PERCENT=0 aidevops_worktree_cleanup_headroom_low; then
	pass "warn policy records the soft overrun as cleanup pressure"
else
	fail "warn policy records the soft overrun as cleanup pressure" "warning=$AIDEVOPS_DISK_CAPACITY_WARNING"
fi
run_soft_check "off policy restores hard-limit-only admission" off "$SOFT_OVER_ROW" 0 available
if AIDEVOPS_WORKTREE_CLEANUP_FREE_KB=1 AIDEVOPS_WORKTREE_CLEANUP_FREE_PERCENT=0 aidevops_worktree_cleanup_headroom_low; then
	fail "off policy reports no soft-overrun cleanup pressure" "warning=${AIDEVOPS_DISK_CAPACITY_WARNING:-}"
else
	pass "off policy reports no soft-overrun cleanup pressure"
fi
AIDEVOPS_HEADLESS=true run_soft_check "auto policy blocks headless soft overrun" auto "$SOFT_OVER_ROW" 1 quota-soft-exceeded
interactive_result=$(
	unset AIDEVOPS_HEADLESS FULL_LOOP_HEADLESS OPENCODE_HEADLESS CLAUDE_HEADLESS HEADLESS GITHUB_ACTIONS \
		WORKER_ISSUE_NUMBER WORKER_TASK_NUMBER WORKER_WORKTREE_PATH AIDEVOPS_WORKTREE_PULSE_CREATE
	rc=0
	AIDEVOPS_DISK_QUOTA_SOFT_POLICY=auto QUOTA_OUTPUT="$SOFT_OVER_ROW" QUOTA_RC=1 \
		DF_TOTAL_KB=209715200 DF_AVAILABLE_KB=104857600 PATH="$TEST_ROOT/bin:$(dirname "$REAL_AWK"):/usr/bin:/bin" \
		aidevops_worktree_capacity_check "$TEST_ROOT/existing" || rc=$?
	printf '%s %s %s\n' "$rc" "$AIDEVOPS_DISK_CAPACITY_REASON" "$AIDEVOPS_DISK_CAPACITY_WARNING"
)
if [[ "$interactive_result" == "0 available quota-soft-exceeded" ]]; then
	pass "auto policy warns but admits interactive soft overrun"
else
	fail "auto policy warns but admits interactive soft overrun" "$interactive_result"
fi
run_soft_check "headroom below the soft limit is measured to soft" block \
	"${QUOTA_HEADER}      /dev/test 200000000 209715200 262144000 0 10 0 0 0\n" 0 available
if [[ "$AIDEVOPS_DISK_CAPACITY_SOURCE" == quota && "$AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB" -eq 9715200 &&
	"$AIDEVOPS_DISK_QUOTA_ADMISSION_HEADROOM_KB" -eq 9715200 ]]; then
	pass "effective capacity uses soft headroom"
else
	fail "effective capacity uses soft headroom" "source=$AIDEVOPS_DISK_CAPACITY_SOURCE available=$AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB"
fi
run_soft_check "soft headroom below the absolute floor blocks" block \
	"${QUOTA_HEADER}      /dev/test 206569472 209715200 262144000 0 10 0 0 0\n" 1 quota-below-minimum-kb
run_soft_check "file-only soft overrun with grace running blocks" block \
	"${QUOTA_HEADER}      /dev/test 1000 0 0 0 101* 100 0 9999999999\n" 1 quota-soft-exceeded
if [[ "$AIDEVOPS_DISK_QUOTA_STATE" == none && "$AIDEVOPS_DISK_QUOTA_SOFT_EXCEEDED" -eq 1 ]]; then
	pass "file-only soft overrun keeps its evidence"
else
	fail "file-only soft overrun keeps its evidence" "state=$AIDEVOPS_DISK_QUOTA_STATE soft=$AIDEVOPS_DISK_QUOTA_SOFT_EXCEEDED"
fi
# User quota: 4 GiB hard headroom; group quota: 40 GiB soft headroom.
run_soft_check "looser soft headroom never replaces tighter hard headroom" block \
	"${QUOTA_HEADER}      /dev/test 257949696 0 262144000 0 10 0 0 0\n      /dev/test 1000 41944040 0 0 10 0 0 0\n" 1 quota-below-minimum-kb
if [[ "$AIDEVOPS_DISK_QUOTA_ADMISSION_HEADROOM_KB" -eq 4194304 ]]; then
	pass "admission headroom keeps the tightest constraint"
else
	fail "admission headroom keeps the tightest constraint" "admission=$AIDEVOPS_DISK_QUOTA_ADMISSION_HEADROOM_KB"
fi

# GH#41726: footprint floor and concurrent reservations (hard limit only).
# Footprint 6.6 GiB = 6920601 KB; the 5 GiB absolute floor alone admits 6 GiB.
FOOTPRINT_KB=6920601
quota_row_with_headroom() {
	local headroom_kb="$1"
	printf '%s      /dev/test %s 0 262144000 0 10 0 0 0\\n' "$QUOTA_HEADER" "$((262144000 - headroom_kb))"
	return 0
}
run_footprint_check() {
	local description="$1"
	local headroom_kb="$2"
	local repo_path="$3"
	local reserved_kb="$4"
	local expected_rc="$5"
	local expected_reason="$6"
	local rc=0
	AIDEVOPS_DISK_STATE_DIR="$TEST_ROOT/state" AIDEVOPS_WORKTREE_FOOTPRINT_KB="$FOOTPRINT_KB" \
		QUOTA_OUTPUT="$(quota_row_with_headroom "$headroom_kb")" DF_TOTAL_KB=209715200 DF_AVAILABLE_KB=104857600 \
		PATH="$TEST_ROOT/bin:$(dirname "$REAL_AWK"):/usr/bin:/bin" \
		aidevops_worktree_capacity_check "$TEST_ROOT/existing" "$repo_path" "$reserved_kb" || rc=$?
	if [[ "$rc" -eq "$expected_rc" && "$AIDEVOPS_DISK_CAPACITY_REASON" == "$expected_reason" ]]; then
		pass "$description"
		return 0
	fi
	fail "$description" "rc=$rc reason=$AIDEVOPS_DISK_CAPACITY_REASON floor=$AIDEVOPS_DISK_FOOTPRINT_FLOOR_KB"
	return 0
}
run_footprint_check "headroom above 5 GiB but below the footprint blocks" 6291456 "$TEST_ROOT/existing" 0 1 quota-below-footprint
run_footprint_check "callers without a repo keep the absolute floor" 6291456 "" 0 0 available
run_footprint_check "headroom covering the footprint admits" 31457280 "$TEST_ROOT/existing" 0 0 available
run_footprint_check "reservations consume the shared headroom" 31457280 "$TEST_ROOT/existing" $((FOOTPRINT_KB * 4)) 1 quota-below-footprint
AIDEVOPS_WORKTREE_FOOTPRINT_MULTIPLIER=2 run_footprint_check "footprint multiplier raises the floor" 12582912 "$TEST_ROOT/existing" 0 1 quota-below-footprint

# Locked admission re-reads the (stubbed) quota. Args: state dir, quota
# headroom KB at admission time, label. Called directly so globals persist.
run_admit() {
	local state_dir="$1"
	local headroom_kb="$2"
	local label="$3"
	AIDEVOPS_DISK_STATE_DIR="$state_dir" QUOTA_OUTPUT="$(quota_row_with_headroom "$headroom_kb")" \
		PATH="$TEST_ROOT/bin:$(dirname "$REAL_AWK"):/usr/bin:/bin" \
		aidevops_disk_reservation_admit "$label" || return $?
	return 0
}

# N admissions reserve N x footprint through the ledger; the (N+1)th is refused.
admitted=0
refused_reason=""
first_epoch=""
for _attempt in 1 2 3 4 5 6; do
	reserved_now=$(AIDEVOPS_DISK_STATE_DIR="$TEST_ROOT/state" aidevops_disk_reservation_total_kb)
	run_footprint_check "ledger candidate ${_attempt} passes the pre-check" 31457280 "$TEST_ROOT/existing" "$reserved_now" "$([[ "$_attempt" -le 4 ]] && printf 0 || printf 1)" \
		"$([[ "$_attempt" -le 4 ]] && printf available || printf quota-below-footprint)"
	[[ "$AIDEVOPS_DISK_CAPACITY_REASON" == available ]] || {
		refused_reason="$AIDEVOPS_DISK_CAPACITY_REASON"
		break
	}
	if run_admit "$TEST_ROOT/state" 31457280 "owner/repo#${_attempt}" &&
		[[ -n "$AIDEVOPS_DISK_RESERVATION_EPOCH" ]]; then
		admitted=$((admitted + 1))
		[[ -n "$first_epoch" ]] || first_epoch="$AIDEVOPS_DISK_RESERVATION_EPOCH"
	fi
done
if [[ "$admitted" -eq 4 && "$refused_reason" == quota-below-footprint &&
	"$(AIDEVOPS_DISK_STATE_DIR="$TEST_ROOT/state" aidevops_disk_reservation_total_kb)" -eq $((FOOTPRINT_KB * 4)) ]]; then
	pass "four admissions reserve 4 x footprint and the fifth is refused"
else
	fail "four admissions reserve 4 x footprint and the fifth is refused" "admitted=$admitted refused=$refused_reason"
fi
# A stale pre-check cannot bypass the ledger: admit re-checks under the lock.
run_footprint_check "stale pre-check admits before the ledger re-check" 31457280 "$TEST_ROOT/existing" 0 0 available
admit_rc=0
run_admit "$TEST_ROOT/state" 31457280 "owner/repo#stale" || admit_rc=$?
if [[ "$admit_rc" -eq 1 && "$AIDEVOPS_DISK_CAPACITY_REASON" == quota-below-footprint ]]; then
	pass "ledger re-check refuses a stale concurrent admission"
else
	fail "ledger re-check refuses a stale concurrent admission" "rc=$admit_rc reason=$AIDEVOPS_DISK_CAPACITY_REASON"
fi
AIDEVOPS_DISK_STATE_DIR="$TEST_ROOT/state" aidevops_disk_reservation_release "$first_epoch" "$FOOTPRINT_KB" "owner/repo#1"
if [[ "$(AIDEVOPS_DISK_STATE_DIR="$TEST_ROOT/state" aidevops_disk_reservation_total_kb)" -eq $((FOOTPRINT_KB * 3)) ]]; then
	pass "releasing an unlaunched admission returns its footprint"
else
	fail "releasing an unlaunched admission returns its footprint"
fi
printf '%s %s old\n' "$(($(date +%s) - 1000))" "$FOOTPRINT_KB" >>"$TEST_ROOT/state/reservations"
if [[ "$(AIDEVOPS_DISK_STATE_DIR="$TEST_ROOT/state" aidevops_disk_reservation_total_kb)" -eq $((FOOTPRINT_KB * 3)) ]]; then
	pass "expired reservations no longer count"
else
	fail "expired reservations no longer count"
fi

# Locked admission uses headroom measured now, not the earlier pre-check
# (e.g. a failed candidate left its worktree on disk after releasing).
run_footprint_check "pre-check sees ample headroom" 31457280 "$TEST_ROOT/existing" 0 0 available
admit_rc=0
run_admit "$TEST_ROOT/state-fresh" 6291456 "owner/repo#fresh" || admit_rc=$?
if [[ "$admit_rc" -eq 1 && "$AIDEVOPS_DISK_CAPACITY_REASON" == quota-below-footprint && ! -s "$TEST_ROOT/state-fresh/reservations" ]]; then
	pass "locked admission re-reads quota headroom"
else
	fail "locked admission re-reads quota headroom" "rc=$admit_rc reason=$AIDEVOPS_DISK_CAPACITY_REASON"
fi

# An unknown footprint reserves the floor instead of skipping the ledger.
AIDEVOPS_DISK_STATE_DIR="$TEST_ROOT/state-unknown" QUOTA_OUTPUT="$(quota_row_with_headroom 31457280)" \
	DF_TOTAL_KB=209715200 DF_AVAILABLE_KB=104857600 PATH="$TEST_ROOT/bin:$(dirname "$REAL_AWK"):/usr/bin:/bin" \
	aidevops_worktree_capacity_check "$TEST_ROOT/existing" "$TEST_ROOT/no-such-repo" 0 || true
admit_rc=0
run_admit "$TEST_ROOT/state-unknown" 31457280 "owner/repo#unknown" || admit_rc=$?
if [[ "$admit_rc" -eq 0 && "$AIDEVOPS_DISK_FOOTPRINT_KB" -eq 0 && -n "$AIDEVOPS_DISK_RESERVATION_EPOCH" &&
	"$AIDEVOPS_DISK_RESERVATION_KB" -eq 5242880 &&
	"$(AIDEVOPS_DISK_STATE_DIR="$TEST_ROOT/state-unknown" aidevops_disk_reservation_total_kb)" -eq 5242880 ]]; then
	pass "unknown footprint reserves the absolute floor"
else
	fail "unknown footprint reserves the absolute floor" "rc=$admit_rc reserved=$AIDEVOPS_DISK_RESERVATION_KB epoch=$AIDEVOPS_DISK_RESERVATION_EPOCH"
fi

# An existing ledger that cannot be read fails closed (skipped as root).
chmod 000 "$TEST_ROOT/state-unknown/reservations"
if [[ -r "$TEST_ROOT/state-unknown/reservations" ]]; then
	pass "unreadable ledger fails closed (skipped: running as root)"
else
	admit_rc=0
	run_admit "$TEST_ROOT/state-unknown" 31457280 "owner/repo#unreadable" || admit_rc=$?
	if [[ "$admit_rc" -eq 2 && -z "$AIDEVOPS_DISK_RESERVATION_EPOCH" ]]; then
		pass "unreadable ledger fails closed"
	else
		fail "unreadable ledger fails closed" "rc=$admit_rc epoch=$AIDEVOPS_DISK_RESERVATION_EPOCH"
	fi
fi
chmod 600 "$TEST_ROOT/state-unknown/reservations"

# Quota-less hosts: no soft, footprint or reservation behaviour change.
nq_rc=0
AIDEVOPS_DISK_STATE_DIR="$TEST_ROOT/state-noquota" AIDEVOPS_WORKTREE_FOOTPRINT_KB=$((FOOTPRINT_KB * 100)) \
	AIDEVOPS_DISK_QUOTA_SOFT_POLICY=block DF_TOTAL_KB=209715200 DF_AVAILABLE_KB=20971520 \
	PATH="$TEST_ROOT/bin:$(dirname "$REAL_AWK"):/usr/bin:/bin" \
	aidevops_worktree_capacity_check "$TEST_ROOT/existing" "$TEST_ROOT/existing" 999999999 || nq_rc=$?
AIDEVOPS_DISK_STATE_DIR="$TEST_ROOT/state-noquota" aidevops_disk_reservation_admit "owner/repo#nq" || nq_rc=$?
nq_epoch="$AIDEVOPS_DISK_RESERVATION_EPOCH"
if [[ "$nq_rc" -eq 0 && "$AIDEVOPS_DISK_CAPACITY_REASON" == available && -z "$nq_epoch" &&
	"$AIDEVOPS_DISK_FOOTPRINT_KB" -eq 0 && ! -e "$TEST_ROOT/state-noquota" ]]; then
	pass "quota-less host ignores footprint, reservations and soft policy"
else
	fail "quota-less host ignores footprint, reservations and soft policy" "rc=$nq_rc reason=$AIDEVOPS_DISK_CAPACITY_REASON epoch=$nq_epoch"
fi

# Footprint estimate: max(HEAD checkout size, newest linked worktree size),
# cached per repo. Fixture repo only; commit signing is irrelevant here.
# Random data: Linux git checks out zero-filled blobs as sparse files, which
# du (correctly) measures as almost nothing.
FP_REPO="$TEST_ROOT/fp-repo"
mkdir -p "$FP_REPO"
git -C "$FP_REPO" init -q
dd if=/dev/urandom of="$FP_REPO/tracked.bin" bs=1024 count=2048 2>/dev/null
git -C "$FP_REPO" add tracked.bin
git -C "$FP_REPO" -c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false commit -qm base
git -C "$FP_REPO" worktree add -q "$TEST_ROOT/fp-wt" 2>/dev/null
dd if=/dev/urandom of="$TEST_ROOT/fp-wt/deps.bin" bs=1024 count=4096 2>/dev/null
fp_kb=$(AIDEVOPS_DISK_STATE_DIR="$TEST_ROOT/state" PATH="$TEST_ROOT/bin:$PATH" aidevops_worktree_footprint_kb "$FP_REPO")
if [[ "$fp_kb" =~ ^[0-9]+$ && "$fp_kb" -ge 6000 ]]; then
	pass "footprint includes the newest linked worktree contents"
else
	fail "footprint includes the newest linked worktree contents" "kb=$fp_kb"
fi
rm -f "$TEST_ROOT/fp-wt/deps.bin"
fp_cached=$(AIDEVOPS_DISK_STATE_DIR="$TEST_ROOT/state" PATH="$TEST_ROOT/bin:$PATH" aidevops_worktree_footprint_kb "$FP_REPO")
fp_fresh=$(AIDEVOPS_WORKTREE_FOOTPRINT_CACHE_SECONDS=0 AIDEVOPS_DISK_STATE_DIR="$TEST_ROOT/state" PATH="$TEST_ROOT/bin:$PATH" \
	aidevops_worktree_footprint_kb "$FP_REPO")
if [[ "$fp_cached" == "$fp_kb" && "$fp_fresh" =~ ^[0-9]+$ && "$fp_fresh" -ge 2000 && "$fp_fresh" -lt "$fp_kb" ]]; then
	pass "footprint estimate is cached and falls back to the checkout size"
else
	fail "footprint estimate is cached and falls back to the checkout size" "cached=$fp_cached fresh=$fp_fresh first=$fp_kb"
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

# GH#43883: below-minimum refusal surfaces linked worktrees whose canonical repo
# is outside repos.json cleanup scope with the --sync-only registration hint,
# and clears once that repository is registered.
mkdir -p "$TEST_ROOT/unreg-repo/.git/worktrees/aidevops-release-control-999" "$TEST_ROOT/unreg-wt-base/aidevops-release-control-999"
printf 'gitdir: %s\n' "$TEST_ROOT/unreg-repo/.git/worktrees/aidevops-release-control-999" >"$TEST_ROOT/unreg-wt-base/aidevops-release-control-999/.git"
printf '{"initialized_repos":[]}\n' >"$TEST_ROOT/unreg-repos.json"
UNREG_HINT_OUT=$(AIDEVOPS_WORKTREE_BASE_DIR="$TEST_ROOT/unreg-wt-base" AIDEVOPS_REPOS_JSON="$TEST_ROOT/unreg-repos.json" \
	AIDEVOPS_DISK_CACHE_HINT=0 DF_TOTAL_KB=209715200 DF_AVAILABLE_KB=4194304 \
	PATH="$TEST_ROOT/bin:$(dirname "$REAL_AWK"):/usr/bin:/bin" \
	bash -c 'source "$1"; rc=0; aidevops_worktree_capacity_check "$2" || rc=$?; printf "RC=%s REASON=%s\n" "$rc" "$AIDEVOPS_DISK_CAPACITY_REASON"; aidevops_disk_capacity_reclaim_hint' _ "$SCRIPT_DIR/../disk-capacity-lib.sh" "$TEST_ROOT/existing")
UNREG_REAL_REPO=$(cd "$TEST_ROOT/unreg-repo" && pwd -P)
if [[ "$UNREG_HINT_OUT" == *"RC=1 REASON=below-minimum-kb"* &&
	"$UNREG_HINT_OUT" == *"1 linked worktree(s) in ${TEST_ROOT}/unreg-wt-base"* &&
	"$UNREG_HINT_OUT" == *"aidevops repos add ${UNREG_REAL_REPO} --sync-only"* ]]; then
	pass "below-minimum refusal surfaces unregistered worktrees with --sync-only hint (GH#43883)"
else
	fail "below-minimum refusal surfaces unregistered worktrees with --sync-only hint (GH#43883)" "$UNREG_HINT_OUT"
fi
printf '{"initialized_repos":[{"slug":"test/unreg","path":"%s","pulse":false,"maintenance":false,"local_only":false}]}\n' "$UNREG_REAL_REPO" >"$TEST_ROOT/unreg-repos.json"
REG_HINT_OUT=$(AIDEVOPS_WORKTREE_BASE_DIR="$TEST_ROOT/unreg-wt-base" AIDEVOPS_REPOS_JSON="$TEST_ROOT/unreg-repos.json" \
	AIDEVOPS_DISK_CACHE_HINT=0 DF_TOTAL_KB=209715200 DF_AVAILABLE_KB=4194304 \
	PATH="$TEST_ROOT/bin:$(dirname "$REAL_AWK"):/usr/bin:/bin" \
	bash -c 'source "$1"; rc=0; aidevops_worktree_capacity_check "$2" || rc=$?; printf "RC=%s REASON=%s\n" "$rc" "$AIDEVOPS_DISK_CAPACITY_REASON"; aidevops_disk_capacity_reclaim_hint' _ "$SCRIPT_DIR/../disk-capacity-lib.sh" "$TEST_ROOT/existing")
if [[ "$REG_HINT_OUT" == *"RC=1 REASON=below-minimum-kb"* && "$REG_HINT_OUT" != *"outside ${TEST_ROOT}/unreg-repos.json cleanup scope"* ]]; then
	pass "registered --sync-only repository is omitted from unregistered worktree advisory (GH#43883)"
else
	fail "registered --sync-only repository is omitted from unregistered worktree advisory (GH#43883)" "$REG_HINT_OUT"
fi

# GH#41728: reclaim idle-window mode. Pressure needs positive evidence; an
# unmeasured capacity never shortens the windows.
run_reclaim_mode() {
	local description="$1"
	local available_kb="$2"
	local quota_output="$3"
	local policy="$4"
	local expected="$5"
	AIDEVOPS_DISK_QUOTA_SOFT_POLICY="$policy" QUOTA_OUTPUT="$quota_output" QUOTA_RC=1 \
		DF_FAIL="${RECLAIM_DF_FAIL:-0}" DF_TOTAL_KB=209715200 DF_AVAILABLE_KB="$available_kb" \
		PATH="$TEST_ROOT/bin:$(dirname "$REAL_AWK"):/usr/bin:/bin" \
		aidevops_worktree_reclaim_idle_mode "$TEST_ROOT/existing"
	local observed="${AIDEVOPS_DISK_RECLAIM_IDLE_MODE}/${AIDEVOPS_DISK_RECLAIM_PRESSURE_REASON}"
	if [[ "$observed" == "$expected" ]]; then
		pass "$description"
		return 0
	fi
	fail "$description" "observed=$observed expected=$expected"
	return 0
}
run_reclaim_mode "reclaim keeps normal windows with ample df headroom" 104857600 "" block normal/available
run_reclaim_mode "reclaim shortens windows when df headroom is low" 20971520 "" block pressure/headroom-low
run_reclaim_mode "reclaim shortens windows when df is below the minimum" 4194304 "" block pressure/below-minimum-kb
run_reclaim_mode "reclaim shortens windows on an exhausted quota" 104857600 \
	"${QUOTA_HEADER}      /dev/test 262144000* 250000000 262144000 1 10 0 0 0\n" block pressure/quota-exhausted
run_reclaim_mode "reclaim shortens windows on a blocking soft overrun" 104857600 "$SOFT_OVER_ROW" block pressure/quota-soft-exceeded
run_reclaim_mode "reclaim shortens windows on a soft overrun even when policy is off" 104857600 "$SOFT_OVER_ROW" off pressure/quota-soft-exceeded
run_reclaim_mode "reclaim keeps normal windows with ample quota headroom" 104857600 \
	"${QUOTA_HEADER}      /dev/test 1000 0 62914560 0 10 0 0 0\n" block normal/available
RECLAIM_DF_FAIL=1 run_reclaim_mode "reclaim keeps normal windows when capacity is unmeasured" 104857600 "" block unmeasured/capacity-unknown

# GH#43103: read-only `cleanup diagnose`. Fixture HOME/TMPDIR keep the scan
# off real user data; PATH holds only stubs, so missing tools are exercised.
DIAG_PY="$SCRIPT_DIR/../storage-diagnose.py"
DIAG_HELPER="$SCRIPT_DIR/../storage-cleanup-helper.sh"
PYTHON_BIN="$(command -v python3)"
DIAG_ROOT="$TEST_ROOT/diag"
mkdir -p "$DIAG_ROOT/home" "$DIAG_ROOT/tmpdir" "$DIAG_ROOT/bases" "$DIAG_ROOT/grow" "$DIAG_ROOT/sparse" \
	"$DIAG_ROOT/denied/locked" "$DIAG_ROOT/nobin" "$DIAG_ROOT/slowbin"
printf 'seed\n' >"$DIAG_ROOT/grow/active.log"
"$PYTHON_BIN" -c 'import sys; f = open(sys.argv[1], "wb"); f.seek(4 * 1024 ** 3); f.write(b"x"); f.close()' \
	"$DIAG_ROOT/sparse/vm.img"
# Resolved paths: the stub runs with PATH limited to its own directory.
cat >"$DIAG_ROOT/slowbin/docker" <<EOF
#!$(command -v bash)
$(command -v sleep) 5
EOF
chmod +x "$DIAG_ROOT/slowbin/docker"

run_diag() {
	local bin_dir="$1"
	shift
	HOME="$DIAG_ROOT/home" TMPDIR="$DIAG_ROOT/tmpdir" AIDEVOPS_DIAG_WORKTREE_BASES="$DIAG_ROOT/bases" \
		PATH="$bin_dir" PYTHONDONTWRITEBYTECODE=1 "$PYTHON_BIN" "$DIAG_PY" \
		--path "$DIAG_ROOT/grow" --path "$DIAG_ROOT/sparse" --path "$DIAG_ROOT/denied" "$@"
	return $?
}

# Evaluate one Python expression against the JSON report on stdin.
diag_assert() {
	local expression="$1"
	"$PYTHON_BIN" -c 'import json, sys
r = json.load(sys.stdin)
rows = {s["label"]: s for s in r["stores"]}
sys.exit(0 if eval(sys.argv[1]) else 1)' "$expression"
	return $?
}

diag_check() {
	local description="$1"
	local report="$2"
	local expression="$3"
	if diag_assert "$expression" <<<"$report"; then
		pass "$description"
	else
		fail "$description" "${report:0:600}"
	fi
	return 0
}

chmod 000 "$DIAG_ROOT/denied/locked"
SINGLE_JSON=$(run_diag "$DIAG_ROOT/nobin" --json) || SINGLE_JSON=""
diag_check "diagnose single sample reports unknown rates" "$SINGLE_JSON" \
	'r["coverage"]["samples"] == 1 and r["growth"] == [] and r["growth_state"].startswith("unknown") and r["filesystem"]["rate"]["state"] == "unknown" and rows["path-1"]["growth"]["reason"] == "single-sample"'
diag_check "diagnose flags a large sparse image by allocated versus apparent size" "$SINGLE_JSON" \
	'rows["path-2"].get("allocation_below_apparent") == "sparse-or-compressed" and rows["path-2"]["apparent_bytes"] > 4 * 1024 ** 3 > 100 * rows["path-2"]["allocated_bytes"]'
diag_check "diagnose reports a missing tool as unknown, never zero" "$SINGLE_JSON" \
	'r["containers"] == {"state": "unknown", "reason": "not-installed"} and r["read_only"] is True'
diag_check "diagnose output redacts the home directory" "$SINGLE_JSON" \
	'"'"$DIAG_ROOT/home"'" not in json.dumps(r) and any(loc.startswith("~") for s in r["stores"] for loc in s["location"])'
if [[ "$(id -u)" -eq 0 ]]; then
	pass "diagnose marks a denied directory partial (skipped: running as root)"
else
	diag_check "diagnose marks a denied directory partial and keeps other evidence" "$SINGLE_JSON" \
		'rows["path-3"]["state"] == "partial" and "permission-denied" in rows["path-3"]["partial_reasons"] and rows["path-2"]["state"] == "measured"'
fi
chmod 700 "$DIAG_ROOT/denied/locked"

HUMAN_OUT=$(run_diag "$DIAG_ROOT/nobin") || HUMAN_OUT=""
if [[ "$HUMAN_OUT" == *"unknown (single-sample)"* && "$HUMAN_OUT" == *"path-2"*"sparse-or-compressed"* &&
	"$HUMAN_OUT" == *"containers=unknown(not-installed)"* && "$HUMAN_OUT" == *"Nothing was deleted"* ]]; then
	pass "diagnose human output agrees with the JSON report"
else
	fail "diagnose human output agrees with the JSON report" "$HUMAN_OUT"
fi

SLOW_JSON=$(run_diag "$DIAG_ROOT/slowbin" --json --probe-timeout 1) || SLOW_JSON=""
diag_check "diagnose keeps store evidence when a probe times out" "$SLOW_JSON" \
	'r["containers"]["reason"] == "timeout" and rows["path-2"]["state"] == "measured" and r["coverage"]["elapsed_seconds"] < 5'

# A small growing file must outrank the large unchanged sparse image.
(
	for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
		head -c 65536 /dev/zero >>"$DIAG_ROOT/grow/active.log"
		sleep 0.1
	done
) &
GROW_PID=$!
GROWTH_JSON=$(run_diag "$DIAG_ROOT/nobin" --json --interval 2) || GROWTH_JSON=""
wait "$GROW_PID" || true
diag_check "diagnose ranks a growing small file above an unchanged sparse image" "$GROWTH_JSON" \
	'r["coverage"]["samples"] == 2 and r["growth"][0]["label"] == "path-1" and r["growth"][0]["growth"]["rate_bytes_per_second"] > 0 and rows["path-2"]["growth"]["delta_bytes"] == 0 and r["filesystem"]["rate"]["state"] == "measured" and r["units"]["rate"] == "bytes_per_second"'

APPLY_RC=0
run_diag "$DIAG_ROOT/nobin" --apply >/dev/null 2>&1 || APPLY_RC=$?
HELPER_RC=0
HOME="$DIAG_ROOT/home" bash "$DIAG_HELPER" diagnose --apply >/dev/null 2>&1 || HELPER_RC=$?
if [[ "$APPLY_RC" -eq 2 && "$HELPER_RC" -eq 2 ]]; then
	pass "diagnose refuses --apply before any probe or cleaner runs"
else
	fail "diagnose refuses --apply before any probe or cleaner runs" "python=$APPLY_RC helper=$HELPER_RC"
fi

printf 'Results: %s passed, %s failed\n' "$((TESTS_RUN - TESTS_FAILED))" "$TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]]
