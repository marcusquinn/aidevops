#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#41083: an open worker PR with zero changed files whose head is tied to the
# base is closed with one superseded comment, whether or not its linked issue is
# completed; any non-empty, protected, draft or unverifiable PR stays open.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
TARGET="${SCRIPT_DIR}/pulse-merge-process-worker-briefed.sh"
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/empty-diff-retire.XXXXXX") || exit 1
trap 'rm -rf "$TEST_ROOT"' EXIT
export LOGFILE="${TEST_ROOT}/log"

eval "$(awk '
	/^_worker_briefed_find_merged_pr_for_issue\(\) \{/,/^\}$/ { print }
	/^_worker_briefed_empty_diff_labels_eligible\(\) \{/,/^\}$/ { print }
	/^_worker_briefed_retire_empty_base_merged_pr\(\) \{/,/^\}$/ { print }
' "$TARGET")"

H1="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
H2="cccccccccccccccccccccccccccccccccccccccc"
PR_TSV=""
PR_BODY=""
FILES_LEN="0"
COMPARE_TSV=""
MERGED_LIST=""
CLOSES=0
CLOSE_COMMENT=""
HEAD_READS=0

# Stub gh: dispatch on the endpoint and the jq program, as the real calls do.
gh() {
	local endpoint="${2:-}" arg="" jq_prog=""
	for arg in "$@"; do jq_prog="$arg"; done
	case "$1 $endpoint" in
	"api repos/test/repo/pulls/9")
		case "$jq_prog" in
		*changed_files*) printf '%s\n' "$PR_TSV" ;;
		'.body // ""') printf '%s\n' "$PR_BODY" ;;
		*) # head re-read: the last read may report a moved head
			HEAD_READS=$((HEAD_READS + 1))
			printf '%s\n' "${HEAD_NOW:-$H1}"
			;;
		esac
		;;
	"api repos/test/repo/pulls/9/files?per_page=1") printf '%s\n' "$FILES_LEN" ;;
	"api repos/test/repo/compare/main...${H1}") printf '%s\n' "$COMPARE_TSV" ;;
	"pr list") printf '%s\n' "$MERGED_LIST" ;;
	"pr close")
		CLOSES=$((CLOSES + 1))
		while [[ "$#" -gt 0 ]]; do
			[[ "$1" == "--comment" ]] && CLOSE_COMMENT="$2"
			shift
		done
		;;
	*) return 1 ;;
	esac
	return 0
}

fail() { printf 'FAIL %s\n' "$1"; exit 1; }

reset_case() {
	LIVE_LABELS="origin:worker-takeover"
	PR_TSV=$'open\tfalse\t0\t'"${H1}"$'\tmain\ttrue\t'"${LIVE_LABELS}"
	PR_BODY=$'Orphan recovery.\n\nFor #77\n\n<!-- aidevops:orphan-recovery worker_local_branch_unpushed session=x -->'
	FILES_LEN="0"
	COMPARE_TSV=$'0\t3'
	MERGED_LIST='[{"number":50,"body":"Recovered the prior spec from PR #9\n\nFor #77","mergedAt":"2026-12-02T06:06:00Z"},{"number":9,"body":"For #77","mergedAt":"2026-12-02T05:00:00Z"}]'
	HEAD_NOW="$H1"
	CLOSES=0
	CLOSE_COMMENT=""
	return 0
}

LABELS="origin:worker-takeover"

reset_case
_worker_briefed_retire_empty_base_merged_pr 9 test/repo "$LABELS" "$H1" || fail "empty-diff recovery PR must close"
[[ "$CLOSES" -eq 1 ]] || fail "close count ${CLOSES}"
[[ "$CLOSE_COMMENT" == *"empty-diff"* && "$CLOSE_COMMENT" == *"PR #50 for issue #77"* ]] || fail "comment must name merged PR #50: ${CLOSE_COMMENT}"
printf 'PASS empty-diff recovery PR closed, naming the merged carrier PR\n'

reset_case
MERGED_LIST='[]'
_worker_briefed_retire_empty_base_merged_pr 9 test/repo "origin:worker" "$H1" || fail "close without carrier must still work"
[[ "$CLOSES" -eq 1 && "$CLOSE_COMMENT" != *"carries that content"* ]] || fail "no carrier must omit the PR name"
printf 'PASS closes without a named PR when none is found\n'

reset_case
COMPARE_TSV=$'4\t0'
_worker_briefed_retire_empty_base_merged_pr 9 test/repo "$LABELS" "$H1" || fail "head contained in base must close"
printf 'PASS head already contained in base closes\n'

reset_case
PR_TSV=$'open\tfalse\t2\t'"${H1}"$'\tmain\ttrue\t'"${LIVE_LABELS}"
_worker_briefed_retire_empty_base_merged_pr 9 test/repo "$LABELS" "$H1" && fail "non-empty diff must stay open"
[[ "$CLOSES" -eq 0 ]] || fail "non-empty diff closed"
printf 'PASS non-empty diff unaffected\n'

reset_case
PR_TSV=$'open\tfalse\tnull\t'"${H1}"$'\tmain\ttrue\t'"${LIVE_LABELS}"
_worker_briefed_retire_empty_base_merged_pr 9 test/repo "$LABELS" "$H1" && fail "unknown change count must stay open"
printf 'PASS unknown change count kept open\n'

reset_case
FILES_LEN="1"
_worker_briefed_retire_empty_base_merged_pr 9 test/repo "$LABELS" "$H1" && fail "non-empty file list must stay open"
printf 'PASS non-empty file list kept open\n'

reset_case
COMPARE_TSV=$'2\t5'
_worker_briefed_retire_empty_base_merged_pr 9 test/repo "$LABELS" "$H1" && fail "head not tied to base must stay open"
printf 'PASS head unrelated to base kept open\n'

reset_case
PR_TSV=$'open\ttrue\t0\t'"${H1}"$'\tmain\ttrue\t'"${LIVE_LABELS}"
_worker_briefed_retire_empty_base_merged_pr 9 test/repo "$LABELS" "$H1" && fail "draft must stay open"
printf 'PASS draft kept open\n'

reset_case
_worker_briefed_retire_empty_base_merged_pr 9 test/repo "origin:worker,hold-for-review" "$H1" && fail "held PR must stay open"
_worker_briefed_retire_empty_base_merged_pr 9 test/repo "origin:interactive" "$H1" && fail "interactive PR must stay open"
_worker_briefed_retire_empty_base_merged_pr 9 test/repo "" "$H1" && fail "unlabelled PR must stay open"
[[ "$CLOSES" -eq 0 ]] || fail "protected PR closed"
printf 'PASS held, interactive and non-worker PRs kept open\n'

reset_case
# A hold added after the merge-pass snapshot is read from the live PR and wins.
LIVE_LABELS="origin:worker-takeover,hold-for-review"
PR_TSV=$'open\tfalse\t0\t'"${H1}"$'\tmain\ttrue\t'"${LIVE_LABELS}"
_worker_briefed_retire_empty_base_merged_pr 9 test/repo "$LABELS" "$H1" && fail "live hold must keep the PR open"
[[ "$CLOSES" -eq 0 ]] || fail "live-held PR closed"
printf 'PASS hold added after the snapshot keeps the PR open\n'

reset_case
_worker_briefed_retire_empty_base_merged_pr 9 test/repo "$LABELS" "$H2" && fail "head differing from pinned head must stay open"
printf 'PASS pinned head mismatch kept open\n'

reset_case
HEAD_NOW="$H2"
_worker_briefed_retire_empty_base_merged_pr 9 test/repo "$LABELS" "$H1" && fail "head moved before close must stay open"
[[ "$CLOSES" -eq 0 ]] || fail "moved head closed"
printf 'PASS head moved before close kept open\n'

reset_case
DRY_RUN=1
_worker_briefed_retire_empty_base_merged_pr 9 test/repo "$LABELS" "$H1" && fail "dry run must not close"
DRY_RUN=0
printf 'PASS dry run does not close\n'
