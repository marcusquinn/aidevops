#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# GH#43085: dispatch dedup layers share one issue comment-thread snapshot per
# candidate attempt, and a spent shared scan budget fails closed with
# reason=comment_thread_too_large (held as a maintainer gate once recurring).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/.."
export AIDEVOPS_TEST_MODE=1 AIDEVOPS_REPO_STATE_GUARD_TEST_BYPASS=1

TESTS_RUN=0
TESTS_FAILED=0
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

pass() {
	local name="$1"
	TESTS_RUN=$((TESTS_RUN + 1))
	printf 'PASS %s\n' "$name"
	return 0
}

fail() {
	local name="$1" detail="${2:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf 'FAIL %s %s\n' "$name" "$detail"
	return 0
}

check() {
	local name="$1"
	shift
	if "$@"; then
		pass "$name"
	else
		fail "$name"
	fi
	return 0
}

# A gh stub on PATH so child helper processes see it too. It logs every call
# and serves 1039 comments (11 pages at per_page=100) for comment endpoints.
STUB_BIN="${TMP_DIR}/bin"
mkdir -p "$STUB_BIN"
export GH_STUB_CALLS="${TMP_DIR}/gh-calls.log"
export GH_STUB_PAGES="${TMP_DIR}/pages.json"
export GH_STUB_SLEEP=0
jq -nc '[range(0; 11) as $p | [range($p * 100; ([($p + 1) * 100, 1039] | min)) |
	{id: (. + 1), body: ("comment " + tostring), created_at: "2026-12-16T00:00:00Z",
	 author_association: "MEMBER", user: {login: "maintainer"}}]]' >"$GH_STUB_PAGES"
cat >"${STUB_BIN}/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_STUB_CALLS"
if [[ "${GH_STUB_SLEEP:-0}" != 0 ]]; then
	sleep "$GH_STUB_SLEEP"
fi
case "$*" in
*graphql*) printf '[]\n'; exit 1 ;;
*/comments*) cat "$GH_STUB_PAGES"; exit 0 ;;
esac
exit 1
STUB
chmod +x "${STUB_BIN}/gh"
export PATH="${STUB_BIN}:${PATH}"
export AIDEVOPS_TEMP_DIR="${TMP_DIR}/tmp"
export AIDEVOPS_DISPATCH_COMMENT_THREAD_STATE_DIR="${TMP_DIR}/state"
mkdir -p "$AIDEVOPS_TEMP_DIR"

gh_calls() {
	local count=0
	[[ -f "$GH_STUB_CALLS" ]] && count=$(wc -l <"$GH_STUB_CALLS" | tr -d '[:space:]')
	printf '%s\n' "$count"
	return 0
}

reset_calls() {
	: >"$GH_STUB_CALLS"
	return 0
}

# shellcheck source=../dispatch-comment-thread.sh
source "${LIB_DIR}/dispatch-comment-thread.sh"
# shellcheck source=../terminal-blocker-github.sh
source "${LIB_DIR}/terminal-blocker-github.sh"
# shellcheck source=../dispatch-dedup-cost.sh
source "${LIB_DIR}/dispatch-dedup-cost.sh"

comment_count() {
	local json="$1"
	jq '[.[][]] | length' <<<"$json"
	return 0
}

# 1. Without a scope every read is a direct paginated read.
reset_calls
out=$(dispatch_comment_thread_fetch owner/repo 42)
out=$(dispatch_comment_thread_fetch owner/repo 42)
check "no scope reads directly each time" test "$(gh_calls)" -eq 2
check "direct read returns the whole thread" test "$(comment_count "$out")" -eq 1039
check "direct read uses per_page=100" grep -q 'comments --method GET -f per_page=100 --paginate --slurp' "$GH_STUB_CALLS"

# 2. Inside a scope: one pagination shared by in-process layers and child helpers.
reset_calls
dispatch_comment_thread_begin owner/repo 42
out=$(dispatch_comment_thread_fetch owner/repo 42)
child_out=$(bash -c 'source "$1/dispatch-comment-thread.sh"; dispatch_comment_thread_fetch owner/repo 42' _ "$LIB_DIR")
tb_out=$(terminal_blocker_fetch_comments owner/repo 42)
cost_out=$(_sum_issue_token_spend_uncached 42 owner/repo || true)
check "scope paginates the comment thread once across layers" test "$(grep -c "/comments" "$GH_STUB_CALLS")" -eq 1
check "child helper process reuses the snapshot" test "$(comment_count "$child_out")" -eq 1039
check "terminal-blocker reader reuses the snapshot" test "$(comment_count "$tb_out")" -eq 1039
check "cost reader ran against the snapshot" test -n "${cost_out:-0}"
summary=$(dispatch_comment_thread_summary)
check "summary reports one fetch and shared hits" test "$summary" == "fetches=1 hits=3 exceeded=0"

# 3. A different issue (for example a parent) is never served from the snapshot.
reset_calls
dispatch_comment_thread_fetch owner/repo 7 >/dev/null
check "other issue bypasses the snapshot" test "$(gh_calls)" -eq 1

# 4. Fresh pre-mutation rechecks bypass and refresh the snapshot.
reset_calls
dispatch_comment_thread_fetch_fresh owner/repo 42 >/dev/null
dispatch_comment_thread_fetch owner/repo 42 >/dev/null
check "fresh read bypasses the snapshot once" test "$(gh_calls)" -eq 1
dispatch_comment_thread_end
check "end removes the scope" test -z "${AIDEVOPS_DISPATCH_COMMENT_THREAD_DIR:-}"
check "end removes the snapshot directory" test -z "$(find "$AIDEVOPS_TEMP_DIR" -mindepth 1 -maxdepth 1 -name 'dispatch-comment-thread.*')"

# 5. A spent shared budget fails closed and later readers do not re-paginate.
reset_calls
export DISPATCH_COMMENT_SCAN_BUDGET_SECONDS=1 GH_STUB_SLEEP=3
dispatch_comment_thread_begin owner/repo 42
rc=0
dispatch_comment_thread_fetch owner/repo 42 >/dev/null || rc=$?
check "slow pagination stops at the shared deadline" test "$rc" -eq 124
check "scope is marked exceeded" dispatch_comment_thread_exceeded
rc=0
dispatch_comment_thread_fetch owner/repo 42 >/dev/null || rc=$?
check "later reader fails fast" test "$rc" -eq 124
rc=0
terminal_blocker_fetch_comments owner/repo 42 >/dev/null || rc=$?
check "terminal-blocker reader fails closed without GraphQL fallback" test "$rc" -eq 1
check "only the first reader paginated" test "$(gh_calls)" -eq 1
export GH_STUB_SLEEP=0
unset DISPATCH_COMMENT_SCAN_BUDGET_SECONDS

# 6. The pulse closes the scope with a distinct block reason; recurrence
#    recommends a split/consolidation and becomes a held maintainer gate.
helper_src=$(awk '
	/^_dispatch_comment_thread_close\(\) \{/,/^}$/ { print }
' "${LIB_DIR}/pulse-dispatch-core.sh")
gate_src=$(awk '
	/^_dispatch_maintainer_gate_from_lines\(\) \{/,/^}$/ { print }
	/^_dispatch_maintainer_gate_reason\(\) \{/,/^}$/ { print }
' "${LIB_DIR}/pulse-dispatch-lib-negative-cache.sh")
eval "$helper_src"
eval "$gate_src"
LOGFILE="${TMP_DIR}/pulse.log"
: >"$LOGFILE"
rc=0
_dispatch_comment_thread_close 42 owner/repo || rc=$?
check "first exceeded attempt blocks dispatch" test "$rc" -eq 1
check "first block names comment_thread_too_large" grep -q 'DISPATCH_BLOCK_REASON reason=comment_thread_too_large signal=budget_exceeded ' "$LOGFILE"
check "first block is not a held gate" test -z "$(_dispatch_maintainer_gate_from_lines "$(cat "$LOGFILE")" || true)"
check "close ends the scope" test -z "${AIDEVOPS_DISPATCH_COMMENT_THREAD_DIR:-}"

: >"$LOGFILE"
dispatch_comment_thread_begin owner/repo 42
printf 'fetch_timeout\n' >"${AIDEVOPS_DISPATCH_COMMENT_THREAD_DIR}/exceeded"
rc=0
_dispatch_comment_thread_close 42 owner/repo || rc=$?
check "recurring attempt blocks dispatch" test "$rc" -eq 1
check "recurrence surfaces a split/consolidation recommendation" grep -q 'DISPATCH_RECOMMENDATION reason=comment_thread_too_large action=session_cap_split_or_consolidation' "$LOGFILE"
check "recurring block is held as a maintainer gate" test "$(_dispatch_maintainer_gate_from_lines "$(cat "$LOGFILE")")" == comment_thread_too_large
check "held reason is a maintainer gate" _dispatch_maintainer_gate_reason comment_thread_too_large

: >"$LOGFILE"
dispatch_comment_thread_begin owner/repo 42
dispatch_comment_thread_fetch owner/repo 42 >/dev/null
rc=0
_dispatch_comment_thread_close 42 owner/repo || rc=$?
check "within-budget attempt passes" test "$rc" -eq 0
check "within-budget attempt logs a single pagination" grep -q 'comment_thread issue=#42 repo=owner/repo fetches=1 hits=0 exceeded=0' "$LOGFILE"
check "within-budget attempt clears recurrence" test ! -e "${AIDEVOPS_DISPATCH_COMMENT_THREAD_STATE_DIR}/owner--repo--42"

printf '\n%s run, %s failed\n' "$TESTS_RUN" "$TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]]
