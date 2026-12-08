#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Regression tests for REST-core worker reserve on background helpers and
# deferrable classification of redirect_spam_sweep (GH#42055).

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="$(cd "${TEST_DIR}/.." && pwd)" || exit 1

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

TESTS_RUN=0
TESTS_FAILED=0

pass() {
	local name="$1"
	TESTS_RUN=$((TESTS_RUN + 1))
	printf 'PASS: %s\n' "$name"
	return 0
}

fail() {
	local name="$1"
	local detail="${2:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf 'FAIL: %s\n' "$name" >&2
	if [[ -n "$detail" ]]; then
		printf '  %s\n' "$detail" >&2
	fi
	return 0
}

assert_eq() {
	local name="$1"
	local expected="$2"
	local actual="$3"
	if [[ "$actual" == "$expected" ]]; then
		pass "$name"
	else
		fail "$name" "expected='${expected}' actual='${actual}'"
	fi
	return 0
}

assert_contains() {
	local name="$1"
	local needle="$2"
	local haystack="$3"
	case "$haystack" in
	*"$needle"*) pass "$name" ;;
	*) fail "$name" "missing '${needle}' in output: ${haystack}" ;;
	esac
	return 0
}

assert_not_contains() {
	local name="$1"
	local needle="$2"
	local haystack="$3"
	case "$haystack" in
	*"$needle"*) fail "$name" "unexpected '${needle}' in output: ${haystack}" ;;
	*) pass "$name" ;;
	esac
	return 0
}

# Isolate from live host state and inherited quota overrides.
unset AIDEVOPS_IGNORE_WORKER_RESERVE \
	AIDEVOPS_SKIP_PULSE_CIRCUIT_BREAKER \
	AIDEVOPS_PULSE_WORKER_RESERVE_PERCENT \
	AIDEVOPS_PULSE_REST_CORE_RESERVE \
	AIDEVOPS_PULSE_REST_CORE_HARD_FLOOR \
	AIDEVOPS_PULSE_REST_CORE_BUDGET_REMAINING \
	AIDEVOPS_PULSE_REST_CORE_BUDGET_LIMIT \
	AIDEVOPS_PULSE_REST_CORE_BUDGET_CLASS \
	AIDEVOPS_REMOTE_BRANCH_CLEANUP_SKIP_GH \
	AIDEVOPS_MACOS_CHECKS_HOST \
	ROUTINE_COMMENT_SELF_LOGIN

export HOME="${TEST_ROOT}/home"
export AIDEVOPS_GH_TRANSPORT_STATE_DIR="${TEST_ROOT}/gh-transport"
export AIDEVOPS_PULSE_REST_CORE_CACHE="${TEST_ROOT}/cache/pulse-rest-core.json"
export AIDEVOPS_REPOS_FILE="${TEST_ROOT}/repos.json"
export AIDEVOPS_REPOS_CONFIG="${TEST_ROOT}/repos.json"
export ROUTINE_COMMENT_STATE_DIR="${TEST_ROOT}/routine-comments"
export ROUTINE_COMMENT_LOGFILE="${TEST_ROOT}/routine-comments/responder.log"
export GH_CALL_LOG="${TEST_ROOT}/gh-calls.log"
mkdir -p "${HOME}/.aidevops/cache" "${HOME}/.aidevops/logs" "${TEST_ROOT}/cache" "${ROUTINE_COMMENT_STATE_DIR}"

STUB_BIN="${TEST_ROOT}/bin"
DARWIN_BIN="${TEST_ROOT}/darwin-bin"
mkdir -p "$STUB_BIN" "$DARWIN_BIN"

cat >"${STUB_BIN}/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${GH_CALL_LOG:?}"
case "${1:-} ${2:-}" in
"auth status")
	exit 0
	;;
"api user")
	printf 'maintainer\n'
	exit 0
	;;
"api notifications"*)
	printf '[]\n'
	exit 0
	;;
"api repos/owner/app")
	printf 'true\n'
	exit 0
	;;
"api repos/owner/app/issues"*)
	printf '[]\n'
	exit 0
	;;
"api repos/owner/app/pulls/"*)
	printf '{"head":{"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","repo":{"full_name":"owner/app"}},"base":{"ref":"main","repo":{"full_name":"owner/app"}},"state":"closed","draft":false,"labels":[],"auto_merge":null}\n'
	exit 0
	;;
"api repos/owner/repo/pulls"*)
	printf '[]\n'
	exit 0
	;;
"api repos/owner/repo/issues/42/comments/201")
	printf '{"body":"question","user":{"login":"maintainer"}}\n'
	exit 0
	;;
"api repos/owner/repo/collaborators/"*)
	printf '{"permission":"write"}\n'
	exit 0
	;;
"issue list")
	exit 0
	;;
"pr list")
	printf '[]\n'
	exit 0
	;;
*)
	printf '[]\n'
	exit 0
	;;
esac
STUB
chmod +x "${STUB_BIN}/gh"

cat >"${DARWIN_BIN}/uname" <<'STUB'
#!/usr/bin/env bash
printf 'Darwin\n'
STUB
chmod +x "${DARWIN_BIN}/uname"

# Minimal git repository fixture for remote-branch-cleanup and macOS cycle tests.
FIXTURE_REPO="${TEST_ROOT}/repo"
mkdir -p "$FIXTURE_REPO"
git init -q "$FIXTURE_REPO"
git -C "$FIXTURE_REPO" config user.email "test@example.invalid"
git -C "$FIXTURE_REPO" config user.name "Worker Reserve Test"
printf 'base\n' >"${FIXTURE_REPO}/README.md"
git -C "$FIXTURE_REPO" add README.md
git -C "$FIXTURE_REPO" -c commit.gpgsign=false commit -qm "init"
git -C "$FIXTURE_REPO" branch -M main
git -C "$FIXTURE_REPO" remote add origin "https://github.com/owner/repo.git"
head_sha=$(git -C "$FIXTURE_REPO" rev-parse HEAD)
git -C "$FIXTURE_REPO" update-ref refs/remotes/origin/main "$head_sha"
git -C "$FIXTURE_REPO" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main

cat >"${AIDEVOPS_REPOS_FILE}" <<JSON
{
  "initialized_repos": [
    {
      "slug": "owner/app",
      "app_type": "cloudron-package",
      "maintenance": true
    },
    {
      "slug": "owner/repo",
      "path": "${FIXTURE_REPO}",
      "pulse": true,
      "maintenance": true,
      "local_only": false,
      "maintainer": "maintainer"
    }
  ]
}
JSON

write_rest_core_cache() {
	local remaining="$1"
	local limit="$2"
	local now=0
	local reset=0
	now=$(date +%s)
	reset=$((now + 3600))
	printf '{"observed":%s,"remaining":%s,"limit":%s,"reset":%s,"resource":"core"}\n' \
		"$now" "$remaining" "$limit" "$reset" >"$AIDEVOPS_PULSE_REST_CORE_CACHE"
	return 0
}

reset_gh_log() {
	: >"$GH_CALL_LOG"
	return 0
}

gh_call_count() {
	local count=0
	if [[ -f "$GH_CALL_LOG" ]]; then
		count=$(wc -l <"$GH_CALL_LOG" | tr -d ' ')
	fi
	printf '%s\n' "$count"
	return 0
}

# =============================================================================
# 1. pulse-budget-priority.sh: redirect_spam_sweep classification & deferral
# =============================================================================
priority_result=$(
	# shellcheck source=../pulse-rate-limit-circuit-breaker.sh
	source "${SCRIPTS_DIR}/pulse-rate-limit-circuit-breaker.sh"
	# shellcheck source=../pulse-budget-priority.sh
	source "${SCRIPTS_DIR}/pulse-budget-priority.sh"
	_pulse_stage_priority_class "redirect_spam_sweep"
)
assert_eq "redirect_spam_sweep priority class is deferrable" "deferrable" "$priority_result"

defer_matrix=$(
	# shellcheck source=../pulse-budget-priority.sh
	source "${SCRIPTS_DIR}/pulse-budget-priority.sh"
	unset -f pulse_rest_core_priority_snapshot 2>/dev/null || true
	unset -f _cb_rest_core_priority_decision_allows 2>/dev/null || true
	export AIDEVOPS_PULSE_REST_CORE_BUDGET_REMAINING=4000
	export AIDEVOPS_PULSE_REST_CORE_BUDGET_LIMIT=5000
	export AIDEVOPS_PULSE_REST_CORE_BUDGET_CLASS=reserve
	r_reserve=0
	_pulse_rest_core_budget_defers_priority deferrable || r_reserve=$?
	export AIDEVOPS_PULSE_REST_CORE_BUDGET_CLASS=emergency
	r_emergency=0
	_pulse_rest_core_budget_defers_priority deferrable || r_emergency=$?
	export AIDEVOPS_PULSE_REST_CORE_BUDGET_CLASS=normal
	r_normal=0
	_pulse_rest_core_budget_defers_priority deferrable || r_normal=$?
	export AIDEVOPS_PULSE_REST_CORE_BUDGET_REMAINING=500
	r_worker_reserve=0
	_pulse_rest_core_budget_defers_priority deferrable 2>/dev/null || r_worker_reserve=$?
	printf 'reserve=%s emergency=%s normal=%s worker_reserve=%s\n' \
		"$r_reserve" "$r_emergency" "$r_normal" "$r_worker_reserve"
)
assert_eq "redirect_spam_sweep deferrable class defers in reserve/emergency/worker-reserve and allows in normal" \
	"reserve=0 emergency=0 normal=1 worker_reserve=0" "$defer_matrix"

stage_defer_result=$(
	write_rest_core_cache 500 5000
	# shellcheck source=../pulse-rate-limit-circuit-breaker.sh
	source "${SCRIPTS_DIR}/pulse-rate-limit-circuit-breaker.sh"
	# shellcheck source=../pulse-budget-priority.sh
	source "${SCRIPTS_DIR}/pulse-budget-priority.sh"
	_pulse_gh_rate_limit_json() {
		printf '{"resources":{"graphql":{"remaining":4000,"limit":5000,"reset":%s}}}\n' "$(($(date +%s) + 3600))"
		return 0
	}
	low_rc=0
	_pulse_should_defer_budget_priority_stage "redirect_spam_sweep" 2>/dev/null || low_rc=$?
	write_rest_core_cache 4000 5000
	high_rc=0
	_pulse_should_defer_budget_priority_stage "redirect_spam_sweep" 2>/dev/null || high_rc=$?
	printf 'low=%s high=%s\n' "$low_rc" "$high_rc"
)
assert_eq "_pulse_should_defer_budget_priority_stage defers redirect_spam_sweep at 500/5000 and allows at 4000/5000" \
	"low=0 high=1" "$stage_defer_result"

# =============================================================================
# 2. Low REST-core reserve (500/5000): all 5 background helpers defer cleanly
# =============================================================================
write_rest_core_cache 500 5000

assert_helper_defers() {
	local label="$1"
	local path_override="$2"
	local expect_stderr="$3"
	local require_empty_stdout="$4"
	shift 4

	local out_file="${TEST_ROOT}/out.txt"
	local err_file="${TEST_ROOT}/err.txt"
	local rc=0
	local stdout_text=""
	local stderr_text=""
	local calls=0

	reset_gh_log
	PATH="$path_override" "$@" >"$out_file" 2>"$err_file" || rc=$?
	stdout_text=$(cat "$out_file")
	stderr_text=$(cat "$err_file")
	calls=$(gh_call_count)

	assert_eq "${label}: exits 0 on worker reserve" "0" "$rc"
	assert_eq "${label}: zero gh calls on worker reserve" "0" "$calls"
	assert_contains "${label}: emits deferral message" "$expect_stderr" "$stderr_text"
	if [[ "$require_empty_stdout" == "1" ]]; then
		assert_eq "${label}: stdout stays empty on deferral" "" "$stdout_text"
	fi
	return 0
}

BASE_TEST_PATH="${STUB_BIN}:${PATH}"
DARWIN_TEST_PATH="${DARWIN_BIN}:${STUB_BIN}:${PATH}"

assert_helper_defers "gh-failure-miner collect" "$BASE_TEST_PATH" \
	"[gh-failure-miner] Deferring collect: REST-core worker reserve active" 1 \
	bash "${SCRIPTS_DIR}/gh-failure-miner-helper.sh" collect --since-hours 1 --repos owner/repo

assert_helper_defers "gh-failure-miner prefetch" "$BASE_TEST_PATH" \
	"[gh-failure-miner] Deferring prefetch: REST-core worker reserve active" 1 \
	bash "${SCRIPTS_DIR}/gh-failure-miner-helper.sh" prefetch --since-hours 1 --repos owner/repo

assert_helper_defers "gh-failure-miner create-issues" "$BASE_TEST_PATH" \
	"[gh-failure-miner] Deferring create-issues: REST-core worker reserve active" 1 \
	bash "${SCRIPTS_DIR}/gh-failure-miner-helper.sh" create-issues --since-hours 1 --repos owner/repo --dry-run

assert_helper_defers "remote-branch-cleanup" "$BASE_TEST_PATH" \
	"[remote-branch-cleanup] Deferring remote branch scan: REST-core worker reserve active" 1 \
	bash "${SCRIPTS_DIR}/remote-branch-cleanup-helper.sh" --repo "$FIXTURE_REPO" --skip-fetch

assert_helper_defers "pulse-macos-verification run" "$DARWIN_TEST_PATH" \
	"[pulse-macos-verification] Deferring macOS verification scan: REST-core worker reserve active" 1 \
	bash "${SCRIPTS_DIR}/pulse-macos-verification.sh" run

MACOS_STATE="${TEST_ROOT}/macos-state"
mkdir -p "$MACOS_STATE"
assert_helper_defers "pulse-macos-verification cycle" "$DARWIN_TEST_PATH" \
	"[pulse-macos-verification] Deferring macOS verification scan: REST-core worker reserve active" 1 \
	bash "${SCRIPTS_DIR}/pulse-macos-verification.sh" cycle "$MACOS_STATE"

assert_helper_defers "cloudron-release-approval process" "$BASE_TEST_PATH" \
	"[cloudron-release-approval] Deferring background release scan: REST-core worker reserve active" 1 \
	bash "${SCRIPTS_DIR}/cloudron-release-approval-helper.sh" process

assert_helper_defers "cloudron-release-approval process --apply" "$BASE_TEST_PATH" \
	"[cloudron-release-approval] Deferring background release scan: REST-core worker reserve active" 1 \
	bash "${SCRIPTS_DIR}/cloudron-release-approval-helper.sh" process --apply

: >"$ROUTINE_COMMENT_LOGFILE"
assert_helper_defers "routine-comment-responder scan" "$BASE_TEST_PATH" \
	"[routine-comment-responder] Deferring scan for owner/repo: REST-core worker reserve active" 1 \
	bash "${SCRIPTS_DIR}/routine-comment-responder.sh" scan owner/repo "$FIXTURE_REPO"
assert_contains "routine-comment-responder logs deferral to responder.log" \
	"scan: deferring owner/repo — REST-core worker reserve active" "$(cat "$ROUTINE_COMMENT_LOGFILE")"

# =============================================================================
# 3. Non-background / interactive / help subcommands stay unaffected at 500/5000
# =============================================================================
write_rest_core_cache 500 5000

for help_cmd in \
	"gh-failure-miner-helper.sh" \
	"remote-branch-cleanup-helper.sh" \
	"cloudron-release-approval-helper.sh"; do
	reset_gh_log
	help_out=""
	help_rc=0
	help_out=$(PATH="$BASE_TEST_PATH" bash "${SCRIPTS_DIR}/${help_cmd}" --help 2>&1) || help_rc=$?
	assert_eq "${help_cmd} --help exits 0 under reserve" "0" "$help_rc"
	assert_not_contains "${help_cmd} --help does not defer" "worker reserve" "$help_out"
	assert_eq "${help_cmd} --help makes zero gh calls" "0" "$(gh_call_count)"
done

# Interactive single-target cloudron request is never gated by worker reserve.
reset_gh_log
req_err=""
req_rc=0
req_err=$(PATH="$BASE_TEST_PATH" bash "${SCRIPTS_DIR}/cloudron-release-approval-helper.sh" request owner/app 7 2>&1) || req_rc=$?
assert_not_contains "cloudron request is not blocked by worker reserve" "worker reserve" "$req_err"
if [[ "$(gh_call_count)" -gt 0 ]]; then
	pass "cloudron request proceeds to GitHub API under low reserve"
else
	fail "cloudron request proceeds to GitHub API under low reserve" "expected gh calls > 0, got 0 (output: ${req_err})"
fi

# Targeted single-issue cloudron process (--issue N) stays unblocked for operator use.
reset_gh_log
single_err=""
single_rc=0
single_err=$(PATH="$BASE_TEST_PATH" bash "${SCRIPTS_DIR}/cloudron-release-approval-helper.sh" process --repo owner/app --issue 12 2>&1) || single_rc=$?
assert_eq "cloudron targeted process --issue exits 0 under low reserve" "0" "$single_rc"
assert_not_contains "cloudron targeted process --issue does not defer" "worker reserve" "$single_err"
if [[ "$(gh_call_count)" -gt 0 ]]; then
	pass "cloudron targeted process --issue proceeds to GitHub API"
else
	fail "cloudron targeted process --issue proceeds to GitHub API" "expected gh calls > 0, got 0"
fi

# Targeted single-comment routine-comment-responder dispatch stays unblocked.
reset_gh_log
disp_err=""
disp_rc=0
disp_err=$(PATH="$BASE_TEST_PATH" bash "${SCRIPTS_DIR}/routine-comment-responder.sh" dispatch owner/repo "$FIXTURE_REPO" 42 201 2>&1) || disp_rc=$?
assert_not_contains "routine-comment-responder dispatch is not blocked by worker reserve" "worker reserve" "$disp_err"
if [[ "$(gh_call_count)" -gt 0 ]]; then
	pass "routine-comment-responder dispatch proceeds to GitHub API under low reserve"
else
	fail "routine-comment-responder dispatch proceeds to GitHub API under low reserve" "expected gh calls > 0, got 0"
fi

# =============================================================================
# 4. Healthy headroom (4000/5000) and AIDEVOPS_IGNORE_WORKER_RESERVE=1 permit run
# =============================================================================
assert_helper_proceeds() {
	local label="$1"
	local path_override="$2"
	local ignore_flag="$3"
	shift 3

	local err_file="${TEST_ROOT}/proceed-err.txt"
	local rc=0
	local stderr_text=""
	local calls=0
	local gh_log_text=""

	reset_gh_log
	rm -f "${ROUTINE_COMMENT_STATE_DIR}/owner_repo_empty.stamp"
	if [[ "$ignore_flag" == "1" ]]; then
		AIDEVOPS_IGNORE_WORKER_RESERVE=1 PATH="$path_override" "$@" >/dev/null 2>"$err_file" || rc=$?
	else
		PATH="$path_override" "$@" >/dev/null 2>"$err_file" || rc=$?
	fi
	stderr_text=$(cat "$err_file")
	calls=$(gh_call_count)
	gh_log_text=$(cat "$GH_CALL_LOG")

	assert_eq "${label}: exits 0" "0" "$rc"
	assert_not_contains "${label}: no worker reserve deferral" "worker reserve" "$stderr_text"
	assert_not_contains "${label}: does not make uncached rate_limit probe" "api rate_limit" "$gh_log_text"
	assert_not_contains "${label}: does not make uncached api -i user probe" "api -i user" "$gh_log_text"
	if [[ "$calls" -gt 0 ]]; then
		pass "${label}: proceeded past reserve gate into GitHub scan"
	else
		fail "${label}: proceeded past reserve gate into GitHub scan" "expected gh calls > 0, got 0 (stderr: ${stderr_text})"
	fi
	return 0
}

write_rest_core_cache 4000 5000
assert_helper_proceeds "healthy 4000/5000 gh-failure-miner collect" "$BASE_TEST_PATH" 0 \
	bash "${SCRIPTS_DIR}/gh-failure-miner-helper.sh" collect --since-hours 1 --repos owner/repo
assert_helper_proceeds "healthy 4000/5000 remote-branch-cleanup" "$BASE_TEST_PATH" 0 \
	bash "${SCRIPTS_DIR}/remote-branch-cleanup-helper.sh" --repo "$FIXTURE_REPO" --skip-fetch
assert_helper_proceeds "healthy 4000/5000 pulse-macos-verification cycle" "$DARWIN_TEST_PATH" 0 \
	bash "${SCRIPTS_DIR}/pulse-macos-verification.sh" cycle "$MACOS_STATE"
assert_helper_proceeds "healthy 4000/5000 cloudron-release-approval process" "$BASE_TEST_PATH" 0 \
	bash "${SCRIPTS_DIR}/cloudron-release-approval-helper.sh" process
assert_helper_proceeds "healthy 4000/5000 routine-comment-responder scan" "$BASE_TEST_PATH" 0 \
	bash "${SCRIPTS_DIR}/routine-comment-responder.sh" scan owner/repo "$FIXTURE_REPO"

write_rest_core_cache 500 5000
assert_helper_proceeds "ignore-reserve 500/5000 gh-failure-miner collect" "$BASE_TEST_PATH" 1 \
	bash "${SCRIPTS_DIR}/gh-failure-miner-helper.sh" collect --since-hours 1 --repos owner/repo
assert_helper_proceeds "ignore-reserve 500/5000 remote-branch-cleanup" "$BASE_TEST_PATH" 1 \
	bash "${SCRIPTS_DIR}/remote-branch-cleanup-helper.sh" --repo "$FIXTURE_REPO" --skip-fetch
assert_helper_proceeds "ignore-reserve 500/5000 pulse-macos-verification cycle" "$DARWIN_TEST_PATH" 1 \
	env AIDEVOPS_PULSE_MACOS_EMPTY_TTL_SECONDS=0 AIDEVOPS_PULSE_MACOS_LOGIN_TTL_SECONDS=0 \
	bash "${SCRIPTS_DIR}/pulse-macos-verification.sh" cycle "$MACOS_STATE"
assert_helper_proceeds "ignore-reserve 500/5000 cloudron-release-approval process" "$BASE_TEST_PATH" 1 \
	bash "${SCRIPTS_DIR}/cloudron-release-approval-helper.sh" process
assert_helper_proceeds "ignore-reserve 500/5000 routine-comment-responder scan" "$BASE_TEST_PATH" 1 \
	env ROUTINE_COMMENT_EMPTY_TTL_SECONDS=0 \
	bash "${SCRIPTS_DIR}/routine-comment-responder.sh" scan owner/repo "$FIXTURE_REPO"

# =============================================================================
# 5. GH#42099: mid-loop worker-reserve checks in cloudron-release-approval & gh-failure-miner
# =============================================================================
test_mid_loop_worker_reserve_breaks() {
	# 5a. cloudron-release-approval-helper.sh breaks between repos when reserve trips mid-loop.
	local mid_repos="${TEST_ROOT}/mid-loop-repos.json"
	local mid_log="${TEST_ROOT}/mid-loop-calls.log"
	cat >"$mid_repos" <<'EOF'
{
  "initialized_repos": [
    {"slug": "owner/app-one", "app_type": "cloudron-package", "maintenance": true},
    {"slug": "owner/app-two", "app_type": "cloudron-package", "maintenance": true}
  ]
}
EOF
	: >"$mid_log"
	local rc=0
	AIDEVOPS_REPOS_FILE="$mid_repos" MID_LOG="$mid_log" \
		bash -c '
			set -euo pipefail
			source "$1"
			CHECK_CALLS=0
			release_process_worker_reserve_allows() {
				CHECK_CALLS=$((CHECK_CALLS + 1))
				[[ "$CHECK_CALLS" -le 2 ]] && return 0
				return 1
			}
			release_authority() { printf "auth:%s\n" "$1" >>"$MID_LOG"; return 0; }
			release_issues() { printf "[]\n"; return 0; }
			release_reconcile_held() { return 0; }
			release_retry_interrupted() { return 0; }
			release_process false "" ""
		' _ "${SCRIPTS_DIR}/cloudron-release-approval-helper.sh" >/dev/null 2>&1 || rc=$?
	assert_eq "cloudron-release-approval mid-loop reserve break exits 0" "0" "$rc"
	assert_eq "cloudron-release-approval mid-loop processes only app-one before break" "auth:owner/app-one" "$(cat "$mid_log")"

	# 5b. gh-failure-miner-events.sh breaks mid-loop in extract_failed_events_json.
	local miner_log="${TEST_ROOT}/miner-mid-loop.log"
	: >"$miner_log"
	rc=0
	MINER_LOG="$miner_log" \
		bash -c '
			set -euo pipefail
			source "$1"
			source "$2"
			JQ_COUNT="length"
			iso_hours_ago() { printf "%s\n" "2026-12-08T00:00:00Z"; }
			repo_in_allowlist() { return 0; }
			filter_failed_check_runs() { printf "%s\n" "[]"; }
			process_failed_runs() { printf "%s" "$10"; }
			deduplicate_failed_events_json() { printf "%s\n" "$1"; }
			MINER_CHECKS=0
			check_worker_reserve() {
				MINER_CHECKS=$((MINER_CHECKS + 1))
				[[ "$MINER_CHECKS" -le 1 ]] && return 0
				return 1
			}
			fetch_notifications_json() {
				printf "%s\n" "[{\"repository\":{\"full_name\":\"owner/repo-a\"},\"subject\":{\"url\":\"https://api.github.com/repos/owner/repo-a/pulls/1\"},\"updated_at\":\"2026-12-08T00:00:00Z\"},{\"repository\":{\"full_name\":\"owner/repo-b\"},\"subject\":{\"url\":\"https://api.github.com/repos/owner/repo-b/pulls/2\"},\"updated_at\":\"2026-12-08T00:00:00Z\"}]"
			}
			resolve_source_from_subject() { printf "pr:%s\n" "$2" >>"$MINER_LOG"; printf "pr|1|https://example.invalid|1|sha1|sha1\n"; }
			gh() { printf "{\"check_runs\":[]}\n"; }
			emit_workflow_run_events() { printf "wf:%s\n" "$1" >>"$MINER_LOG"; printf "%s" "$4"; }
			extract_failed_events_json 1 50 "owner/repo-a,owner/repo-b" false 0 false >/dev/null
		' _ "${SCRIPTS_DIR}/shared-constants.sh" "${SCRIPTS_DIR}/gh-failure-miner-events.sh" >/dev/null 2>&1 || rc=$?
	assert_eq "gh-failure-miner mid-loop reserve break exits 0" "0" "$rc"
	assert_eq "gh-failure-miner mid-loop skips repo-b thread and workflow-runs loop" "pr:owner/repo-a" "$(cat "$miner_log")"
	return 0
}
test_mid_loop_worker_reserve_breaks

printf '\nSummary: %s tests run, %s failed\n' "$TESTS_RUN" "$TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]]
