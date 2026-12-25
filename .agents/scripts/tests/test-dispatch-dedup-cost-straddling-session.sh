#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-dispatch-dedup-cost-straddling-session.sh — GH#43703 regression guard.
#
# Root cause: _cost_spend_from_comments (dispatch-dedup-cost.sh) opened a new
# spend window at each verified merged checkpoint, but charged every later
# footer in full. Footers posted after the merge by the session that delivered
# the checkpoint (the worker's post-merge report, the merge pass's closing
# comment that copies the PR summary footer) carry that whole session's usage,
# so the delivered attempt was re-charged as new-window "attempts". The
# GH#34510/GH#39969 receipt baselines only cover marked receipts posted within
# 120s of the merge. Exact copies posted by another login also never chained
# (chains require the same poster), so one session counted twice.
#
# Asserts: a session whose implied start precedes the reset is charged only its
# post-reset time share; exact timed footer copies add nothing; genuinely new
# post-checkpoint attempts and untimed legacy footers keep their full charge.

set -uo pipefail

TEST_SCRIPTS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DEDUP_HELPER="${TEST_SCRIPTS_DIR}/dispatch-dedup-helper.sh"

TEST_RED=$'\033[0;31m'
TEST_GREEN=$'\033[0;32m'
TEST_RESET=$'\033[0m'
TESTS_RUN=0
TESTS_FAILED=0

print_result() {
	local name="$1" rc="$2" extra="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$rc" -eq 0 ]]; then
		printf '%sPASS%s %s\n' "$TEST_GREEN" "$TEST_RESET" "$name"
	else
		printf '%sFAIL%s %s %s\n' "$TEST_RED" "$TEST_RESET" "$name" "$extra"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
export HOME="${TEST_ROOT}/home"
export AIDEVOPS_STATE_DIR="${TEST_ROOT}/state"
mkdir -p "${HOME}/.aidevops/logs" "${HOME}/.aidevops/.agent-workspace/supervisor"

STUB_DIR="${TEST_ROOT}/bin"
mkdir -p "$STUB_DIR"
FIXTURE_COMMENTS_JSON="${TEST_ROOT}/fixture-comments.json"
FIXTURE_TIMELINE_JSON="${TEST_ROOT}/fixture-timeline.json"

cat >"${STUB_DIR}/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == "api" ]]; then
	if [[ "\$2" == "repos/"*"/issues/"*"/comments" ]]; then
		if [[ " \$* " == *" --slurp "* ]]; then
			jq -s '.' "${FIXTURE_COMMENTS_JSON}" || exit 1
			exit 0
		fi
		cat "${FIXTURE_COMMENTS_JSON}" 2>/dev/null || echo '[]'
		exit 0
	fi
	if [[ "\$2" == "repos/"*"/issues/"*"/timeline" ]]; then
		cat "${FIXTURE_TIMELINE_JSON}" 2>/dev/null || printf '[[]]'
		exit 0
	fi
	echo '{}'
	exit 0
fi
exit 0
STUB
chmod +x "${STUB_DIR}/gh"
OLD_PATH="$PATH"
export PATH="${STUB_DIR}:${PATH}"

# Args: issue number, merged_at (empty = no checkpoint).
write_timeline() {
	local issue="$1" merged_at="${2:-}"
	if [[ -z "$merged_at" ]]; then
		printf '[[]]' >"$FIXTURE_TIMELINE_JSON"
		return 0
	fi
	jq -n --arg issue "$issue" --arg merged "$merged_at" '[[{
		event: "cross-referenced",
		source: {issue: {
			number: 9001,
			repository: {full_name: "owner/repo"},
			title: "Partial delivery",
			body: ("For #" + $issue),
			pull_request: {merged_at: $merged}
		}}
	}]]' >"$FIXTURE_TIMELINE_JSON"
	return 0
}

# Args: "<login>|<tokens>|<created_at>|<duration>"; empty duration = untimed.
write_comments() {
	local item login tokens ts dur spent first=1 json=""
	for item in "$@"; do
		IFS='|' read -r login tokens ts dur <<<"$item"
		spent="spent ${tokens} tokens"
		[[ -n "$dur" ]] && spent="spent ${dur} and ${tokens} tokens"
		[[ "$first" -eq 0 ]] && json+=","
		first=0
		json+="{\"body\":\"Report.\\n\\n<!-- aidevops:sig -->\\n---\\n[aidevops.sh](https://aidevops.sh) v3.39.475 with claude-opus-5-5 ${spent} on this as a headless worker. Usage includes cache and reasoning. <!-- aidevops:usage:full-v1 -->\",\"created_at\":\"${ts}\",\"author_association\":\"MEMBER\",\"user\":{\"login\":\"${login}\"}}"
	done
	printf '[%s]' "$json" >"$FIXTURE_COMMENTS_JSON"
	return 0
}

assert_sum() {
	local name="$1" issue="$2" expected="$3" out
	out=$("$DEDUP_HELPER" sum-issue-token-spend "$issue" "owner/repo" 2>/dev/null)
	if [[ "$out" == "$expected" ]]; then
		print_result "$name (→ $expected)" 0
	else
		print_result "$name (→ $expected)" 1 "(got: '$out')"
	fi
	return 0
}

# 1. GH#43703 shape: a partial checkpoint merges at 12:00. The merge pass copies
#    the PR summary footer (frozen at 11:50, 2h 50m) onto the issue at 12:00:30
#    under its own login; the delivering worker reports at 12:05 (3h 5m). Both
#    sessions began before the merge. A genuinely new attempt (13:00-14:00) adds
#    9M. Before the fix: 84M + 85.18M + 9M = 178.18M|3, tripping the 40M
#    standard budget on delivered work. After: post-merge shares only.
#    copy:   84,000,000 * 30 / 10200   = 247058
#    report: 85,176,226 * 300 / 11100  = 2302060
write_timeline 43703 "2026-12-24T12:00:00Z"
write_comments \
	"pulse-runner|84,000,000|2026-12-24T12:00:30Z|2h 50m" \
	"worker-a|85,176,226|2026-12-24T12:05:00Z|3h 5m" \
	"worker-b|9,000,000|2026-12-24T14:00:00Z|1h"
assert_sum "delivering session footers after the merge charge only their post-merge share" 43703 "11549118|3"

# 2. Exact copy of a timed footer under another login, no checkpoint: one session.
write_timeline 43704 ""
write_comments \
	"worker-a|30,000,000|2026-12-24T10:00:00Z|40m" \
	"pulse-runner|30,000,000|2026-12-24T10:45:00Z|40m"
assert_sum "exact timed footer copy from another poster is not new spend" 43704 "30000000|1"

# 3. Control: attempts that start after the checkpoint keep their full charge.
write_timeline 43705 "2026-12-24T12:00:00Z"
write_comments \
	"worker-a|25,000,000|2026-12-24T12:40:00Z|30m" \
	"worker-b|20,000,000|2026-12-24T14:00:00Z|30m"
assert_sum "post-checkpoint attempts are charged in full" 43705 "45000000|2"

# 4. A session that straddles the merge and keeps working is still charged:
#    its first post-merge footer charges the post-merge share (1h of 3h → 10M)
#    and later footers add their increments (+10M).
write_timeline 43706 "2026-12-24T12:00:00Z"
write_comments \
	"worker-a|30,000,000|2026-12-24T13:00:00Z|3h" \
	"worker-a|40,000,000|2026-12-24T14:00:00Z|4h"
assert_sum "straddling session keeps post-merge share and later increments" 43706 "20000000|2"

# 5. Untimed legacy footers with equal counts stay distinct attempts.
write_timeline 43707 ""
write_comments \
	"worker-a|450,000|2026-12-24T10:00:00Z|" \
	"worker-a|450,000|2026-12-24T11:00:00Z|"
assert_sum "untimed equal footers are not treated as copies" 43707 "900000|2"

export PATH="$OLD_PATH"
echo
if [[ "$TESTS_FAILED" -eq 0 ]]; then
	printf '%sAll %d tests passed%s\n' "$TEST_GREEN" "$TESTS_RUN" "$TEST_RESET"
	exit 0
fi
printf '%s%d / %d tests failed%s\n' "$TEST_RED" "$TESTS_FAILED" "$TESTS_RUN" "$TEST_RESET"
exit 1
