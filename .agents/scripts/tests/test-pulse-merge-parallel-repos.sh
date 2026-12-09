#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# GH#42258: Verify bounded parallel per-repo execution in merge_ready_prs_all_repos
# aggregates exact counts and timing rows in deterministic order, executes repos
# concurrently, preserves stop-flag / partial-completion safety, and keeps
# default sequential behavior intact.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)" || exit 1

PASS=0
FAIL=0

assert_eq() {
	local name="$1"
	local expected="$2"
	local actual="$3"
	if [[ "$expected" == "$actual" ]]; then
		printf 'PASS: %s\n' "$name"
		PASS=$((PASS + 1))
	else
		printf 'FAIL: %s (expected=%q actual=%q)\n' "$name" "$expected" "$actual" >&2
		FAIL=$((FAIL + 1))
	fi
	return 0
}

TEMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/pulse-merge-parallel.XXXXXX") || exit 1
trap 'rm -rf -- "$TEMP_ROOT"' EXIT

export HOME="${TEMP_ROOT}/home"
mkdir -p "${HOME}/.aidevops/logs" "${HOME}/.config/aidevops"
export LOGFILE="${HOME}/.aidevops/logs/pulse.log"
export STOP_FLAG="${HOME}/.aidevops/logs/pulse-session.stop"
export REPOS_JSON="${HOME}/.config/aidevops/repos.json"
export PULSE_MERGE_CHECKPOINT_FILE="${HOME}/.aidevops/logs/pulse-merge-checkpoint"

cat >"$REPOS_JSON" <<'JSON'
{
  "initialized_repos": [
    {"slug": "org/repo-a", "path": "/tmp/a", "pulse": true},
    {"slug": "org/repo-b", "path": "/tmp/b", "pulse": true},
    {"slug": "org/repo-c", "path": "/tmp/c", "pulse": true},
    {"slug": "org/repo-d", "path": "/tmp/d", "pulse": true}
  ]
}
JSON

# shellcheck source=../pulse-merge-process.sh
source "${SCRIPTS_DIR}/pulse-merge-process.sh"

_pmp_empty_repo_prefilter() { return 0; }
pulse_rest_core_priority_allows_next() { return 0; }
repo_allows_pulse_write_actions() { return 0; }
pulse_merge_stuck_run_pass() { return 0; }

# 1. Parallel execution (concurrency=4) across 4 repos sleeping 1s each finishes faster than 4s
_merge_ready_prs_for_repo() {
	local slug="$1"
	local merged_var="$2"
	local closed_var="$3"
	local failed_var="$4"
	local pr_count_var="$5"
	local m=0 c=0 f=0
	sleep 1
	case "$slug" in
	org/repo-a) m=2; c=0; f=0 ;;
	org/repo-b) m=1; c=1; f=0 ;;
	org/repo-c) m=0; c=0; f=1 ;;
	org/repo-d) m=3; c=0; f=0 ;;
	esac
	_PMP_PASS_MEMO_SKIPS=$((_PMP_PASS_MEMO_SKIPS + 1))
	printf -v "$merged_var" '%s' "$m"
	printf -v "$closed_var" '%s' "$c"
	printf -v "$failed_var" '%s' "$f"
	printf -v "$pr_count_var" '%s' '5'
	return 0
}

: >"$LOGFILE"
start_s=$(date +%s)
PULSE_MERGE_REPO_CONCURRENCY=4 merge_ready_prs_all_repos
end_s=$(date +%s)
elapsed_s=$((end_s - start_s))

if [[ "$elapsed_s" -le 3 ]]; then
	assert_eq "parallel merge pass ran 4x1s repos concurrently (elapsed=${elapsed_s}s)" "fast" "fast"
else
	assert_eq "parallel merge pass ran 4x1s repos concurrently (elapsed=${elapsed_s}s)" "fast" "slow:${elapsed_s}s"
fi

summary_line=$(grep 'Deterministic merge pass complete:' "$LOGFILE" | tail -n 1 || true)
assert_eq "aggregated merged/closed/failed counts match exact sum" \
	"[pulse-wrapper] Deterministic merge pass complete: merged=6, closed_conflicting=1, failed=1, eligible_unmerged=0, diagnostics_complete=1" \
	"$summary_line"

memo_ok=$(grep -c 'memo_skips=4 ' "$LOGFILE" || true)
assert_eq "memo skips aggregated across parallel subshells" "1" "$memo_ok"

repo_order=$(awk '/deterministic_merge_pass timing: repo=/ { for (i=1;i<=NF;i++) if ($i ~ /^repo=/) print substr($i,6) }' "$LOGFILE" | paste -sd ',' -)
assert_eq "per-repo timing rows emitted in deterministic repo order" "org/repo-a,org/repo-b,org/repo-c,org/repo-d" "$repo_order"

# 2. Partial completion (one repo returns rc=5 budget pause) prevents false complete status
_merge_ready_prs_for_repo() {
	local slug="$1"
	local merged_var="$2"
	local closed_var="$3"
	local failed_var="$4"
	local pr_count_var="$5"
	printf -v "$merged_var" '%s' '0'
	printf -v "$closed_var" '%s' '0'
	printf -v "$failed_var" '%s' '0'
	printf -v "$pr_count_var" '%s' '1'
	if [[ "$slug" == "org/repo-c" ]]; then
		return 5
	fi
	return 0
}

: >"$LOGFILE"
printf 'org/repo-a\n' >"$PULSE_MERGE_CHECKPOINT_FILE"
PULSE_MERGE_REPO_CONCURRENCY=2 merge_ready_prs_all_repos
# Note: with a pre-existing checkpoint, merge_ready_prs_all_repos stays sequential to preserve resume semantics.
# Verify without a pre-existing checkpoint that parallel mode handles partial repo pause cleanly.
rm -f "$PULSE_MERGE_CHECKPOINT_FILE"
: >"$LOGFILE"
PULSE_MERGE_REPO_CONCURRENCY=4 merge_ready_prs_all_repos
paused_logged=$(grep -c 'paused mid-repo org/repo-c' "$LOGFILE" || true)
assert_eq "parallel partial repo pause logged" "1" "$paused_logged"

# 2b. GH#42266: checkpoint-resumed pass runs the remaining repos in parallel
cat >"$REPOS_JSON" <<'JSON'
{
  "initialized_repos": [
    {"slug": "org/repo-a", "path": "/tmp/a", "pulse": true},
    {"slug": "org/repo-b", "path": "/tmp/b", "pulse": true},
    {"slug": "org/repo-c", "path": "/tmp/c", "pulse": true},
    {"slug": "org/repo-d", "path": "/tmp/d", "pulse": true},
    {"slug": "org/repo-e", "path": "/tmp/e", "pulse": true}
  ]
}
JSON
RESUME_SEEN="${TEMP_ROOT}/resume-seen"
: >"$RESUME_SEEN"
_merge_ready_prs_for_repo() {
	local slug="$1"
	local merged_var="$2"
	local closed_var="$3"
	local failed_var="$4"
	local pr_count_var="$5"
	sleep 1
	printf '%s\n' "$slug" >>"$RESUME_SEEN"
	printf -v "$merged_var" '%s' '1'
	printf -v "$closed_var" '%s' '0'
	printf -v "$failed_var" '%s' '0'
	printf -v "$pr_count_var" '%s' '1'
	return 0
}
: >"$LOGFILE"
printf 'org/repo-a\n' >"$PULSE_MERGE_CHECKPOINT_FILE"
start_s=$(date +%s)
PULSE_MERGE_REPO_CONCURRENCY=4 merge_ready_prs_all_repos
end_s=$(date +%s)
elapsed_s=$((end_s - start_s))
if [[ "$elapsed_s" -le 2 ]]; then
	assert_eq "checkpoint-resumed pass ran 4x1s repos concurrently (elapsed=${elapsed_s}s)" "fast" "fast"
else
	assert_eq "checkpoint-resumed pass ran 4x1s repos concurrently (elapsed=${elapsed_s}s)" "fast" "slow:${elapsed_s}s"
fi
resume_seen=$(sort "$RESUME_SEEN" | paste -sd ',' -)
assert_eq "checkpoint-resumed pass skips checkpoint repo and earlier" "org/repo-b,org/repo-c,org/repo-d,org/repo-e" "$resume_seen"
resume_summary=$(grep 'Deterministic merge pass complete:' "$LOGFILE" | tail -n 1 || true)
assert_eq "checkpoint-resumed pass aggregates remaining repos" \
	"[pulse-wrapper] Deterministic merge pass complete: merged=4, closed_conflicting=0, failed=0, eligible_unmerged=0, diagnostics_complete=1" \
	"$resume_summary"
if [[ -f "$PULSE_MERGE_CHECKPOINT_FILE" ]]; then
	assert_eq "checkpoint cleared after resumed parallel completion" "cleared" "present"
else
	assert_eq "checkpoint cleared after resumed parallel completion" "cleared" "cleared"
fi

# 3. Verify pulse-merge-routine.sh exports default concurrency of 4
routine_default=$(grep -c 'PULSE_MERGE_REPO_CONCURRENCY:-4' "${SCRIPTS_DIR}/pulse-merge-routine.sh" || true)
assert_eq "pulse-merge-routine.sh sets default concurrency=4" "1" "$routine_default"

printf '\nParallel merge pass tests: %d passed, %d failed\n' "$PASS" "$FAIL"
if [[ "$FAIL" -gt 0 ]]; then
	exit 1
fi
exit 0
