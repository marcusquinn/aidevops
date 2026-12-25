#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Offline unit tests for Pulse TODO sync pre-publication deferral guard and
# per-repo skip directives (GH#43714).

set -euo pipefail

TEST_NATIVE_GIT=$(command -p -v git) || {
	printf '%s\n' 'Native Git is unavailable on the system PATH' >&2
	exit 1
}
export TEST_NATIVE_GIT

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="${TEST_DIR}/.."
TMP_BASE="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
mkdir -p "$TMP_BASE"
TMP="$(mktemp -d "${TMP_BASE}/test-pulse-todo-defer-XXXXXX")"
cleanup() {
	rm -rf "$TMP" 2>/dev/null || true
	return 0
}
trap cleanup EXIT

export HOME="${TMP}/home"
export AIDEVOPS_TEMP_DIR="${TMP}/tmp"
export AIDEVOPS_PULSE_TODO_SYNC_DEFER_DIR="${TMP}/defer-state"
export AIDEVOPS_REPOS_JSON="${TMP}/repos.json"
export REPOS_JSON="$AIDEVOPS_REPOS_JSON"
export WRAPPER_LOGFILE="${TMP}/pulse-wrapper.log"
export LOGFILE="$WRAPPER_LOGFILE"
mkdir -p "$HOME" "$AIDEVOPS_TEMP_DIR" "$AIDEVOPS_PULSE_TODO_SYNC_DEFER_DIR"
: >"$WRAPPER_LOGFILE"
printf '{"initialized_repos":[]}\n' >"$AIDEVOPS_REPOS_JSON"

# shellcheck source=../pulse-todo-publication.sh
source "${SCRIPTS_DIR}/pulse-todo-publication.sh"

PASS=0
FAIL=0
pass() {
	PASS=$((PASS + 1))
	printf 'PASS %s\n' "$1"
	return 0
}
fail() {
	FAIL=$((FAIL + 1))
	printf 'FAIL %s: %s\n' "$1" "$2" >&2
	return 0
}

# Build a disposable local workspace with a 30-line TODO.md and a local edit
# on line 10 so both check-run and patch-overlap cases exercise real git diffs.
WORK="${TMP}/work"
mkdir -p "$WORK"
"$TEST_NATIVE_GIT" -C "$WORK" init -q --initial-branch=main
"$TEST_NATIVE_GIT" -C "$WORK" config user.email test@example.com
"$TEST_NATIVE_GIT" -C "$WORK" config user.name Test
{
	printf '# TODO\n\n'
	for n in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25; do
		printf -- '- [ ] t%d task item %d\n' "$n" "$n"
	done
} >"${WORK}/TODO.md"
"$TEST_NATIVE_GIT" -C "$WORK" add TODO.md
"$TEST_NATIVE_GIT" -C "$WORK" commit -q -m "init todo"

# Local sync edits line 12 (t10).
sed -i.bak 's/^- \[ \] t10 task item 10$/- [ ] t10 task item 10 ref:GH#510/' "${WORK}/TODO.md"
rm -f "${WORK}/TODO.md.bak"

# Mock state globals controlled by each test case.
MOCK_OPEN_PRS='[]'
MOCK_OPEN_PRS_RC=0
MOCK_CLASSIC_PROT='{"strict":false,"contexts":[]}'
MOCK_CLASSIC_PROT_RC=0
MOCK_RULES='[]'
MOCK_RULES_RC=0
MOCK_CHECK_RUNS='{"check_runs":[]}'
MOCK_CHECK_RUNS_RC=0
MOCK_STATUS='{"statuses":[]}'
MOCK_STATUS_RC=0
MOCK_PR_FILES='[]'
MOCK_PR_FILES_RC=0
MOCK_GH_LOG="${TMP}/gh-calls.log"
: >"$MOCK_GH_LOG"

gh() {
	local sub="${1:-}" endpoint="${2:-}"
	printf '%s %s\n' "$sub" "$endpoint" >>"$MOCK_GH_LOG"
	[[ "$sub" == "api" ]] || return 1
	case "$endpoint" in
	repos/*/pulls\?state=open*)
		[[ "$MOCK_OPEN_PRS_RC" -eq 0 ]] || return "$MOCK_OPEN_PRS_RC"
		printf '%s\n' "$MOCK_OPEN_PRS"
		return 0 ;;
	repos/*/branches/*/protection/required_status_checks)
		printf '%s\n' "$MOCK_CLASSIC_PROT"
		return "$MOCK_CLASSIC_PROT_RC" ;;
	repos/*/rules/branches/*)
		printf '%s\n' "$MOCK_RULES"
		return "$MOCK_RULES_RC" ;;
	repos/*/commits/*/check-runs*)
		[[ "$MOCK_CHECK_RUNS_RC" -eq 0 ]] || return "$MOCK_CHECK_RUNS_RC"
		printf '%s\n' "$MOCK_CHECK_RUNS"
		return 0 ;;
	repos/*/commits/*/status)
		[[ "$MOCK_STATUS_RC" -eq 0 ]] || return "$MOCK_STATUS_RC"
		printf '%s\n' "$MOCK_STATUS"
		return 0 ;;
	repos/*/pulls/*/files*)
		[[ "$MOCK_PR_FILES_RC" -eq 0 ]] || return "$MOCK_PR_FILES_RC"
		printf '%s\n' "$MOCK_PR_FILES"
		return 0 ;;
	esac
	return 1
}

reset_mocks() {
	MOCK_OPEN_PRS='[]'
	MOCK_OPEN_PRS_RC=0
	MOCK_CLASSIC_PROT='{"strict":false,"contexts":[]}'
	MOCK_CLASSIC_PROT_RC=0
	MOCK_RULES='[]'
	MOCK_RULES_RC=0
	MOCK_CHECK_RUNS='{"check_runs":[]}'
	MOCK_CHECK_RUNS_RC=0
	MOCK_STATUS='{"statuses":[]}'
	MOCK_STATUS_RC=0
	MOCK_PR_FILES='[]'
	MOCK_PR_FILES_RC=0
	: >"$MOCK_GH_LOG"
	rm -rf "${AIDEVOPS_PULSE_TODO_SYNC_DEFER_DIR:?}"/*
	return 0
}

# 1. Strict classic protection + in_progress required check -> defers (rc=5)
reset_mocks
MOCK_OPEN_PRS='[{"number":42,"head":{"ref":"release/v2","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}]'
MOCK_CLASSIC_PROT='{"strict":true,"contexts":["ci/build","ci/e2e"]}'
MOCK_CHECK_RUNS='{"check_runs":[{"id":10,"name":"ci/e2e","status":"in_progress","conclusion":null,"completed_at":null}]}'
rc=0
pulse_todo_check_publication_deferral "$WORK" "owner/strict-repo" "main" "TODO.md" || rc=$?
if [[ "$rc" -eq 5 && "$_PULSE_TODO_DEFER_REASON" == "strict_required_checks_in_flight" && "$_PULSE_TODO_DEFER_DETAIL" == "pr=#42 check=ci/e2e" ]]; then
	pass "strict classic protection + in_progress required check defers"
else
	fail "strict classic protection + in_progress required check defers" "rc=$rc reason=$_PULSE_TODO_DEFER_REASON detail=$_PULSE_TODO_DEFER_DETAIL"
fi

# 2. Strict ruleset + queued required check -> defers (rc=5)
reset_mocks
MOCK_OPEN_PRS='[{"number":43,"head":{"ref":"feat/x","sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}]'
MOCK_CLASSIC_PROT='Branch not protected (HTTP 404)'
MOCK_CLASSIC_PROT_RC=1
MOCK_RULES='[{"type":"required_status_checks","parameters":{"strict_required_status_checks_policy":true,"required_status_checks":[{"context":"ci/unit"}]}}]'
MOCK_CHECK_RUNS='{"check_runs":[{"id":1,"name":"ci/unit","status":"queued","conclusion":null,"completed_at":null}]}'
rc=0
pulse_todo_check_publication_deferral "$WORK" "owner/ruleset-repo" "main" "TODO.md" || rc=$?
if [[ "$rc" -eq 5 && "$_PULSE_TODO_DEFER_REASON" == "strict_required_checks_in_flight" && "$_PULSE_TODO_DEFER_DETAIL" == "pr=#43 check=ci/unit" ]]; then
	pass "strict ruleset + queued required check defers"
else
	fail "strict ruleset + queued required check defers" "rc=$rc reason=$_PULSE_TODO_DEFER_REASON detail=$_PULSE_TODO_DEFER_DETAIL"
fi

# 3. Strict classic protection + pending commit status -> defers (rc=5)
reset_mocks
MOCK_OPEN_PRS='[{"number":44,"head":{"ref":"feat/status","sha":"cccccccccccccccccccccccccccccccccccccccc"}}]'
MOCK_CLASSIC_PROT='{"strict":true,"checks":[{"context":"external/verify"}]}'
MOCK_STATUS='{"statuses":[{"context":"external/verify","state":"pending"}]}'
rc=0
pulse_todo_check_publication_deferral "$WORK" "owner/status-repo" "main" "TODO.md" || rc=$?
if [[ "$rc" -eq 5 && "$_PULSE_TODO_DEFER_REASON" == "strict_required_checks_in_flight" && "$_PULSE_TODO_DEFER_DETAIL" == "pr=#44 check=external/verify" ]]; then
	pass "strict protection + pending commit status defers"
else
	fail "strict protection + pending commit status defers" "rc=$rc reason=$_PULSE_TODO_DEFER_REASON detail=$_PULSE_TODO_DEFER_DETAIL"
fi

# 4. Strict protection + completed required check + non-required in_progress -> pushes (rc=0)
reset_mocks
MOCK_OPEN_PRS='[{"number":45,"head":{"ref":"feat/done","sha":"dddddddddddddddddddddddddddddddddddddddd"}}]'
MOCK_CLASSIC_PROT='{"strict":true,"contexts":["ci/build"]}'
MOCK_CHECK_RUNS='{"check_runs":[{"id":5,"name":"ci/build","status":"completed","conclusion":"success","completed_at":"2026-12-25T16:00:00Z"},{"id":6,"name":"advisory/lint","status":"in_progress","conclusion":null,"completed_at":null}]}'
rc=0
pulse_todo_check_publication_deferral "$WORK" "owner/completed-repo" "main" "TODO.md" || rc=$?
if [[ "$rc" -eq 0 && -z "$_PULSE_TODO_DEFER_REASON" ]]; then
	pass "completed required check with unrelated in_progress check allows push"
else
	fail "completed required check with unrelated in_progress check allows push" "rc=$rc reason=$_PULSE_TODO_DEFER_REASON"
fi

# 5. GH#38234 stale check-run (in_progress + conclusion + completed_at) -> pushes (rc=0)
reset_mocks
MOCK_OPEN_PRS='[{"number":46,"head":{"ref":"feat/stale","sha":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"}}]'
MOCK_CLASSIC_PROT='{"strict":true,"contexts":["ci/build"]}'
MOCK_CHECK_RUNS='{"check_runs":[{"id":9,"name":"ci/build","status":"in_progress","conclusion":"success","completed_at":"2026-12-25T16:10:00Z"}]}'
rc=0
pulse_todo_check_publication_deferral "$WORK" "owner/gh38234-repo" "main" "TODO.md" || rc=$?
if [[ "$rc" -eq 0 ]]; then
	pass "GH#38234 completed check reported as in_progress does not false-defer"
else
	fail "GH#38234 completed check reported as in_progress does not false-defer" "rc=$rc reason=$_PULSE_TODO_DEFER_REASON"
fi

# 6. Non-strict branch (404 unprotected + private-plan 403) skips check-run polling and pushes (rc=0)
reset_mocks
MOCK_OPEN_PRS='[{"number":47,"head":{"ref":"feat/nonstrict","sha":"ffffffffffffffffffffffffffffffffffffffff"}}]'
MOCK_CLASSIC_PROT='HTTP 403: Upgrade to GitHub Pro or make this repository public to enable this feature.'
MOCK_CLASSIC_PROT_RC=1
MOCK_RULES='HTTP 403: Upgrade to GitHub Pro or make this repository public to enable this feature.'
MOCK_RULES_RC=1
MOCK_PR_FILES='[{"filename":"src/app.ts","patch":"@@ -1,1 +1,1 @@\n-a\n+b"}]'
rc=0
pulse_todo_check_publication_deferral "$WORK" "owner/private-free" "main" "TODO.md" || rc=$?
if [[ "$rc" -eq 0 ]] && ! grep -F "check-runs" "$MOCK_GH_LOG" >/dev/null; then
	pass "non-strict private-free repo skips check-run polling and allows push"
else
	fail "non-strict private-free repo skips check-run polling and allows push" "rc=$rc log=$(cat "$MOCK_GH_LOG")"
fi

# 7. Open PR touching overlapping TODO.md line range (within +-3 context) -> defers (rc=5)
reset_mocks
MOCK_OPEN_PRS='[{"number":48,"head":{"ref":"feat/todo-overlap","sha":"1111111111111111111111111111111111111111"}}]'
MOCK_PR_FILES='[{"filename":"TODO.md","patch":"@@ -13,1 +13,1 @@\n-- [ ] t11 task item 11\n+- [x] t11 task item 11"}]'
rc=0
pulse_todo_check_publication_deferral "$WORK" "owner/conflict-repo" "main" "TODO.md" || rc=$?
if [[ "$rc" -eq 5 && "$_PULSE_TODO_DEFER_REASON" == "open_pr_todo_conflict" && "$_PULSE_TODO_DEFER_DETAIL" == "pr=#48 file=TODO.md" ]]; then
	pass "overlapping TODO.md hunk within 3-line context defers"
else
	fail "overlapping TODO.md hunk within 3-line context defers" "rc=$rc reason=$_PULSE_TODO_DEFER_REASON detail=$_PULSE_TODO_DEFER_DETAIL"
fi

# 8. Open PR touching disjoint TODO.md section -> allows push (rc=0)
reset_mocks
MOCK_OPEN_PRS='[{"number":49,"head":{"ref":"feat/todo-disjoint","sha":"2222222222222222222222222222222222222222"}}]'
MOCK_PR_FILES='[{"filename":"TODO.md","patch":"@@ -25,1 +25,1 @@\n-- [ ] t23 task item 23\n+- [x] t23 task item 23"}]'
rc=0
pulse_todo_check_publication_deferral "$WORK" "owner/disjoint-repo" "main" "TODO.md" || rc=$?
if [[ "$rc" -eq 0 ]]; then
	pass "disjoint TODO.md hunk allows push on non-strict branch"
else
	fail "disjoint TODO.md hunk allows push on non-strict branch" "rc=$rc reason=$_PULSE_TODO_DEFER_REASON"
fi

# 9. Open PR touching same task ID (t10) at shifted line number -> defers (rc=5)
reset_mocks
MOCK_OPEN_PRS='[{"number":50,"head":{"ref":"feat/todo-shifted","sha":"3333333333333333333333333333333333333333"}}]'
MOCK_PR_FILES='[{"filename":"TODO.md","patch":"@@ -90,1 +90,1 @@\n-- [ ] t10 task item 10\n+- [x] t10 task item 10 completed:2026-12-25"}]'
rc=0
pulse_todo_check_publication_deferral "$WORK" "owner/shifted-repo" "main" "TODO.md" || rc=$?
if [[ "$rc" -eq 5 && "$_PULSE_TODO_DEFER_REASON" == "open_pr_todo_conflict" ]]; then
	pass "same task ID in shifted PR patch defers"
else
	fail "same task ID in shifted PR patch defers" "rc=$rc reason=$_PULSE_TODO_DEFER_REASON"
fi

# 10. Open PR touching TODO.md with truncated/omitted patch -> fail-safe defers (rc=5)
reset_mocks
MOCK_OPEN_PRS='[{"number":51,"head":{"ref":"feat/todo-huge","sha":"4444444444444444444444444444444444444444"}}]'
MOCK_PR_FILES='[{"filename":"TODO.md","patch":null}]'
rc=0
pulse_todo_check_publication_deferral "$WORK" "owner/truncated-repo" "main" "TODO.md" || rc=$?
if [[ "$rc" -eq 5 && "$_PULSE_TODO_DEFER_REASON" == "open_pr_todo_conflict" ]]; then
	pass "truncated PR TODO.md patch fails safe to defer"
else
	fail "truncated PR TODO.md patch fails safe to defer" "rc=$rc reason=$_PULSE_TODO_DEFER_REASON"
fi

# 10b. Paginated (--slurp) PR files and check-runs pages detect TODO.md on page 2 and active check on page 2
reset_mocks
MOCK_OPEN_PRS='[[{"number":510,"head":{"ref":"release/big","sha":"4444444444444444444444444444444444444445"}}]]'
MOCK_PR_FILES='[[{"filename":"a.txt","patch":"@@ -1,1 +1,1 @@\n-a\n+b"}],[{"filename":"TODO.md","patch":"@@ -12,1 +12,1 @@\n-- [ ] t10 task item 10\n+- [x] t10 task item 10"}]]'
rc=0
pulse_todo_check_publication_deferral "$WORK" "owner/paginated-files" "main" "TODO.md" || rc=$?
if [[ "$rc" -eq 5 && "$_PULSE_TODO_DEFER_REASON" == "open_pr_todo_conflict" ]]; then
	pass "paginated PR files detect overlapping TODO.md edit on page 2"
else
	fail "paginated PR files detect overlapping TODO.md edit on page 2" "rc=$rc reason=$_PULSE_TODO_DEFER_REASON"
fi

reset_mocks
MOCK_OPEN_PRS='[[{"number":511,"head":{"ref":"release/matrix","sha":"4444444444444444444444444444444444444446"}}]]'
MOCK_CLASSIC_PROT='{"strict":true,"contexts":["ci/page2-job"]}'
MOCK_CHECK_RUNS='[{"check_runs":[{"id":1,"name":"ci/other","status":"completed","conclusion":"success","completed_at":"2026-12-25T16:00:00Z"}]},{"check_runs":[{"id":2,"name":"ci/page2-job","status":"in_progress","conclusion":null,"completed_at":null}]}]'
rc=0
pulse_todo_check_publication_deferral "$WORK" "owner/paginated-checks" "main" "TODO.md" || rc=$?
if [[ "$rc" -eq 5 && "$_PULSE_TODO_DEFER_REASON" == "strict_required_checks_in_flight" && "$_PULSE_TODO_DEFER_DETAIL" == "pr=#511 check=ci/page2-job" ]]; then
	pass "paginated check-runs detect active required check on page 2"
else
	fail "paginated check-runs detect active required check on page 2" "rc=$rc reason=$_PULSE_TODO_DEFER_REASON detail=$_PULSE_TODO_DEFER_DETAIL"
fi

# 11. Self-owned handoff PRs (aidevops/pulse-todo-* and aidevops/issue-sync-todo) never self-defer
reset_mocks
MOCK_OPEN_PRS='[{"number":52,"head":{"ref":"aidevops/pulse-todo-0123456789abcdef","sha":"5555555555555555555555555555555555555555"}},{"number":53,"head":{"ref":"aidevops/issue-sync-todo","sha":"6666666666666666666666666666666666666666"}}]'
MOCK_CLASSIC_PROT='{"strict":true,"contexts":["ci/build"]}'
MOCK_CHECK_RUNS='{"check_runs":[{"id":1,"name":"ci/build","status":"in_progress","conclusion":null,"completed_at":null}]}'
rc=0
pulse_todo_check_publication_deferral "$WORK" "owner/self-handoff" "main" "TODO.md" || rc=$?
if [[ "$rc" -eq 0 ]] && ! grep -F "protection" "$MOCK_GH_LOG" >/dev/null; then
	pass "self-owned handoff PRs are filtered out and short-circuit with zero extra calls"
else
	fail "self-owned handoff PRs are filtered out and short-circuit with zero extra calls" "rc=$rc log=$(cat "$MOCK_GH_LOG")"
fi

# 12. Deferral cap: defers within cap, then sets cap-exceeded after expiry; 0 waits indefinitely; false opts out
reset_mocks
MOCK_OPEN_PRS='[{"number":54,"head":{"ref":"release/v3","sha":"7777777777777777777777777777777777777777"}}]'
MOCK_CLASSIC_PROT='{"strict":true,"contexts":["ci/e2e"]}'
MOCK_CHECK_RUNS='{"check_runs":[{"id":1,"name":"ci/e2e","status":"in_progress","conclusion":null,"completed_at":null}]}'
cap_repo_dir="${TMP}/cap-repo"
mkdir -p "$cap_repo_dir"
printf '{"todo_sync_defer_max_seconds":120}\n' >"${cap_repo_dir}/.aidevops.json"
TEST_EPOCH=1000
date() {
	if [[ "${1:-}" == "+%s" ]]; then
		printf '%s\n' "$TEST_EPOCH"
		return 0
	fi
	command date "$@"
	return $?
}
rc1=0
pulse_todo_check_publication_deferral "$WORK" "owner/cap-repo" "main" "TODO.md" "$cap_repo_dir" || rc1=$?
TEST_EPOCH=1060
rc2=0
pulse_todo_check_publication_deferral "$WORK" "owner/cap-repo" "main" "TODO.md" "$cap_repo_dir" || rc2=$?
TEST_EPOCH=1120
rc3=0
pulse_todo_check_publication_deferral "$WORK" "owner/cap-repo" "main" "TODO.md" "$cap_repo_dir" || rc3=$?
cap_flag="$_PULSE_TODO_DEFER_CAP_EXCEEDED"
# Unbounded cap (0) keeps deferring even after long elapsed time.
printf '{"todo_sync_defer_max_seconds":0}\n' >"${cap_repo_dir}/.aidevops.json"
TEST_EPOCH=999999
rc_unbounded=0
pulse_todo_check_publication_deferral "$WORK" "owner/cap-repo" "main" "TODO.md" "$cap_repo_dir" || rc_unbounded=$?
# Explicit opt-out disables deferral immediately.
printf '{"todo_sync_defer_on_active_checks":false}\n' >"${cap_repo_dir}/.aidevops.json"
rc_optout=0
pulse_todo_check_publication_deferral "$WORK" "owner/cap-repo" "main" "TODO.md" "$cap_repo_dir" || rc_optout=$?
unset -f date
if [[ "$rc1" -eq 5 && "$rc2" -eq 5 && "$rc3" -eq 0 && "$cap_flag" -eq 1 && "$rc_unbounded" -eq 5 && "$rc_optout" -eq 0 ]]; then
	pass "deferral cap enforces window, proceeds on expiry, supports 0=unbounded and false=opt-out"
else
	fail "deferral cap enforces window, proceeds on expiry, supports 0=unbounded and false=opt-out" \
		"rc1=$rc1 rc2=$rc2 rc3=$rc3 cap_flag=$cap_flag rc_unbounded=$rc_unbounded rc_optout=$rc_optout"
fi

# 13. End-to-end sync_todo_refs_for_repo: defers while check runs, pushes with custom skip phrase once check finishes
reset_mocks
fixture_scripts="${TMP}/e2e-scripts"
mkdir -p "$fixture_scripts"
cp "$SCRIPTS_DIR/pulse-wrapper-cycle.sh" "$fixture_scripts/"
cp "$SCRIPTS_DIR"/pulse-wrapper-cycle-*.sh "$fixture_scripts/"
cp "$SCRIPTS_DIR/ci-skip-directive-lib.sh" "$fixture_scripts/"
cp "$SCRIPTS_DIR/planning-publisher.sh" "$fixture_scripts/"
cp "$SCRIPTS_DIR/pulse-todo-publication.sh" "$fixture_scripts/"
cp "$SCRIPTS_DIR/pulse-todo-sync-workspace.sh" "$fixture_scripts/"
cat >"${fixture_scripts}/issue-sync-helper.sh" <<'FAKE_SYNC'
#!/usr/bin/env bash
set -euo pipefail
stage="${1:-}"; shift || true
project_root=""
while [[ $# -gt 0 ]]; do
	case "$1" in
	--project-root) project_root="${2:-}"; shift 2 ;;
	*) shift ;;
	esac
done
if [[ "$stage" == "pull" && -n "$project_root" ]]; then
	printf -- '- [ ] t99 synced task ref:GH#99\n' >>"${project_root}/TODO.md"
fi
exit 0
FAKE_SYNC
chmod +x "${fixture_scripts}/issue-sync-helper.sh"

e2e_remote="${TMP}/e2e-remote.git"
e2e_repo="${TMP}/e2e-repo"
"$TEST_NATIVE_GIT" init --bare -q --initial-branch=main "$e2e_remote"
"$TEST_NATIVE_GIT" clone -q "$e2e_remote" "$e2e_repo" 2>/dev/null
"$TEST_NATIVE_GIT" -C "$e2e_repo" config user.email test@example.com
"$TEST_NATIVE_GIT" -C "$e2e_repo" config user.name Test
printf '# TODO\n- [ ] t1 initial\n' >"${e2e_repo}/TODO.md"
"$TEST_NATIVE_GIT" -C "$e2e_repo" add TODO.md
"$TEST_NATIVE_GIT" -C "$e2e_repo" commit -q -m "initial"
"$TEST_NATIVE_GIT" -C "$e2e_repo" push -q origin main
# Local gitignored .aidevops.json adds a host-specific skip directive.
printf '{"planning_skip_directives":["[skip netlify]"]}\n' >"${e2e_repo}/.aidevops.json"

e2e_before_sha=$("$TEST_NATIVE_GIT" --git-dir="$e2e_remote" rev-parse main)
export SCRIPT_DIR="$fixture_scripts"
export AIDEVOPS_PLANNING_GIT_BIN="$TEST_NATIVE_GIT"
export AIDEVOPS_PLANNING_VALIDATOR
AIDEVOPS_PLANNING_VALIDATOR=$(type -P true)
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.com
git() {
	"$TEST_NATIVE_GIT" "$@"
	return $?
}
unset _PULSE_WRAPPER_CYCLE_LIB_LOADED _CI_SKIP_DIRECTIVE_LIB_LOADED _PLANNING_PUBLISHER_LOADED _PULSE_WRAPPER_CYCLE_TODO_SYNC_LIB_LOADED
# shellcheck source=/dev/null
source "${fixture_scripts}/pulse-wrapper-cycle.sh"
# shellcheck source=/dev/null
source "${fixture_scripts}/planning-publisher.sh"

gh() {
	local sub="${1:-}" endpoint="${2:-}"
	if [[ "$sub $endpoint" == "pr list" ]]; then
		printf '[]\n'
		return 0
	fi
	[[ "$sub" == "api" ]] || return 1
	case "$endpoint" in
	repos/*/pulls\?state=open*) printf '%s\n' "$MOCK_OPEN_PRS"; return 0 ;;
	repos/*/branches/*/protection/required_status_checks) printf '%s\n' "$MOCK_CLASSIC_PROT"; return "$MOCK_CLASSIC_PROT_RC" ;;
	repos/*/rules/branches/*) printf '%s\n' "$MOCK_RULES"; return "$MOCK_RULES_RC" ;;
	repos/*/commits/*/check-runs*) printf '%s\n' "$MOCK_CHECK_RUNS"; return 0 ;;
	repos/*/commits/*/status) printf '%s\n' "$MOCK_STATUS"; return 0 ;;
	repos/*/pulls/*/files*) printf '%s\n' "$MOCK_PR_FILES"; return 0 ;;
	esac
	return 1
}

MOCK_OPEN_PRS='[{"number":77,"head":{"ref":"release/v9","sha":"8888888888888888888888888888888888888888"}}]'
MOCK_CLASSIC_PROT='{"strict":true,"contexts":["ci/long-suite"]}'
MOCK_CHECK_RUNS='{"check_runs":[{"id":1,"name":"ci/long-suite","status":"in_progress","conclusion":null,"completed_at":null}]}'
e2e_defer_rc=0
sync_todo_refs_for_repo "owner/e2e-repo" "$e2e_repo" || e2e_defer_rc=$?
e2e_after_defer_sha=$("$TEST_NATIVE_GIT" --git-dir="$e2e_remote" rev-parse main)

MOCK_CHECK_RUNS='{"check_runs":[{"id":1,"name":"ci/long-suite","status":"completed","conclusion":"success","completed_at":"2026-12-25T17:00:00Z"}]}'
e2e_push_rc=0
sync_todo_refs_for_repo "owner/e2e-repo" "$e2e_repo" || e2e_push_rc=$?
e2e_after_push_sha=$("$TEST_NATIVE_GIT" --git-dir="$e2e_remote" rev-parse main)
e2e_subject=$("$TEST_NATIVE_GIT" --git-dir="$e2e_remote" log -1 --pretty=%s main)

if [[ "$e2e_defer_rc" -eq 5 && "$e2e_after_defer_sha" == "$e2e_before_sha" &&
	"$e2e_push_rc" -eq 0 && "$e2e_after_push_sha" != "$e2e_before_sha" &&
	"$e2e_subject" == "chore: sync GitHub issue refs to TODO.md [skip ci] [skip render] [skip netlify]" ]] &&
	grep -F 'status=deferred reason=strict_required_checks_in_flight repo=owner/e2e-repo pr=#77 check=ci/long-suite' "$WRAPPER_LOGFILE" >/dev/null; then
	pass "end-to-end sync_todo_refs_for_repo defers on active strict check and publishes with per-repo skip token after completion"
else
	fail "end-to-end sync_todo_refs_for_repo defers on active strict check and publishes with per-repo skip token after completion" \
		"defer_rc=$e2e_defer_rc push_rc=$e2e_push_rc subject=${e2e_subject} log=$(cat "$WRAPPER_LOGFILE")"
fi

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
