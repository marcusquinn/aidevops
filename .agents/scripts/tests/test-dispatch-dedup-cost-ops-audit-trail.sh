#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-dispatch-dedup-cost-ops-audit-trail.sh — GH#43526 regression guard.
#
# Root cause: _cost_spend_from_comments (dispatch-dedup-cost.sh) counted the
# signature footer of ops audit-trail comments (interactive claims, runtime
# verification, hold scopes) as worker attempts. Those footers describe
# whichever session posted the bookkeeping, often a long maintainer session
# misdetected as "headless worker", so one interactive-scale footer (125.3M
# tokens, attempts=1) tripped the t2007 breaker against a 40M tier:standard
# budget before any real worker spend.
#
# Asserts: ops audit-trail footers never count as spend or attempts, but still
# seed a resumed-session baseline; genuine worker footers and inline mentions of
# the ops marker stay counted.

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
mkdir -p "${HOME}/.aidevops/logs" "${HOME}/.aidevops/.agent-workspace/supervisor"

STUB_DIR="${TEST_ROOT}/bin"
mkdir -p "$STUB_DIR"
FIXTURE_COMMENTS_JSON="${TEST_ROOT}/fixture-comments.json"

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
		printf '[[]]'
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

# Args: "<kind>|<tokens>|<created_at>|<duration>"; duration defaults to 33m.
write_comments() {
	local item kind tokens ts dur body first=1 json=""
	for item in "$@"; do
		IFS='|' read -r kind tokens ts dur <<<"$item"
		dur="${dur:-33m}"
		case "$kind" in
		worker) body="Worker run." ;;
		claim) body="<!-- aidevops-interactive-claim/v1 -->\\n<!-- ops:start -->\\n> Interactive session claimed by @maintainer.\\n<!-- ops:end -->" ;;
		hold) body="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->\\n<!-- aidevops:hold-scope scopes=runtime-pending -->\\nhold scope\\n<!-- ops:end -->" ;;
		marked) body="<!-- aidevops:ops kind=cost-circuit-breaker -->\\n<!-- ops:start — workers: skip this comment -->\\nbreaker\\n<!-- ops:end -->" ;;
		quote) body="Worker report quoting \`<!-- ops:start\` inline.\\n<!-- ops:start appears mid-report -->" ;;
		*) return 1 ;;
		esac
		body+="\\n\\n<!-- aidevops:sig -->\\n---\\n[aidevops.sh](https://aidevops.sh) v3.39.466 plugin for [OpenCode](https://opencode.ai) v2.6.7 with claude-opus-5-5 spent ${dur} and ${tokens} tokens on this as a headless worker. Usage includes cache and reasoning. <!-- aidevops:usage:full-v1 -->"
		[[ "$first" -eq 0 ]] && json+=","
		first=0
		json+="{\"body\":\"${body}\",\"created_at\":\"${ts}\",\"user\":{\"login\":\"w\"}}"
	done
	printf '[%s]' "$json" >"$FIXTURE_COMMENTS_JSON"
	return 0
}

run_sum() {
	local issue="$1"
	"$DEDUP_HELPER" sum-issue-token-spend "$issue" "owner/repo" 2>/dev/null || return 1
	return 0
}

assert_sum() {
	local name="$1" issue="$2" expected="$3" out
	out=$(run_sum "$issue")
	if [[ "$out" == "$expected" ]]; then
		print_result "$name (→ $expected)" 0
	else
		print_result "$name (→ $expected)" 1 "(got: '$out')"
	fi
	return 0
}

# 1. GH#43526 shape: one interactive-scale footer on an interactive claim.
write_comments "claim|125,312,512|2026-12-22T13:00:00Z|16h"
assert_sum "interactive claim footer is not an attempt" 43526 "0|0"

# 2. Hold-scope and marker-prefixed ops comments are excluded; workers counted.
write_comments \
	"hold|613,475|2026-12-22T10:00:00Z|3h" \
	"worker|9,000,000|2026-12-22T11:00:00Z" \
	"marked|50,000,000|2026-12-22T11:30:00Z|2d 12h" \
	"worker|7,000,000|2026-12-22T12:30:00Z"
assert_sum "ops comments excluded, worker footers counted" 43527 "16000000|2"

# 3. An ops footer from the same worker session seeds a baseline only.
#    Session started ~12:00; hold at 12:03 (1M), report at 12:20 (4M) → +3M.
write_comments \
	"hold|1,000,000|2026-12-22T12:03:00Z|3m" \
	"worker|4,000,000|2026-12-22T12:20:00Z|20m"
assert_sum "ops footer seeds resumed-session baseline" 43528 "3000000|1"

# 4. A worker report mentioning the marker inline (not as its opener) counts.
write_comments "quote|30000|2026-12-22T01:00:00Z"
assert_sum "inline ops marker mention still counted" 43529 "30000|1"

export PATH="$OLD_PATH"
echo
if [[ "$TESTS_FAILED" -eq 0 ]]; then
	printf '%sAll %d tests passed%s\n' "$TEST_GREEN" "$TESTS_RUN" "$TEST_RESET"
	exit 0
fi
printf '%s%d / %d tests failed%s\n' "$TEST_RED" "$TESTS_FAILED" "$TESTS_RUN" "$TEST_RESET"
exit 1
