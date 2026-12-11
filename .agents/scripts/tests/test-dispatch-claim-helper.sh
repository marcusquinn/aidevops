#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# test-dispatch-claim-helper.sh — Tests for dispatch-claim-helper.sh (t1686)
#
# Tests the offline/unit-testable parts of the claim helper:
# - Nonce generation
# - ISO timestamp generation
# - Help output
# - Argument validation
#
# Note: The claim/release/check commands require live GitHub API access
# and are tested via integration tests, not unit tests. This file tests
# the deterministic, offline-safe parts of the helper.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
CLAIM_HELPER="${SCRIPT_DIR}/../dispatch-claim-helper.sh"
DEDUP_HELPER="${SCRIPT_DIR}/../dispatch-dedup-helper.sh"
LEASE_CLAIMS_JQ="${SCRIPT_DIR}/../dispatch-lease-claims.jq"
export AIDEVOPS_TEST_MODE=1
export AIDEVOPS_REPO_STATE_GUARD_TEST_BYPASS=1

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0

#######################################
# Run a helper command without triggering set -e on failure.
# Captures exit status so test bodies can check it explicitly.
# Usage: run_helper [args...]; LAST_EXIT=$?
#######################################
run_helper() {
	set +e
	"$@"
	LAST_EXIT=$?
	set -e
	return 0
}

parse_lease_claims() {
	local claims_json="$1"
	local comments_json="$2"
	local now_epoch="$3"

	printf '%s\n%s\n' "$claims_json" "$comments_json" | jq -nc \
		--argjson now "$now_epoch" --argjson max_age 600 --argjson include_terminal false \
		-f "$LEASE_CLAIMS_JQ"
	return $?
}

#######################################
# Generate an ISO 8601 UTC timestamp N seconds ago.
# Args: $1 = seconds ago
# Returns: timestamp via stdout
#######################################
iso_seconds_ago() {
	local seconds_ago="$1"
	python3 - "$seconds_ago" <<'PY'
import datetime
import sys

seconds = int(sys.argv[1])
ts = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(seconds=seconds)
print(ts.strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
	return 0
}

# shellcheck source=test-dispatch-claim-mocks.sh
source "${SCRIPT_DIR}/test-dispatch-claim-mocks.sh"

# shellcheck source=test-dispatch-claim-handoff.sh
source "${SCRIPT_DIR}/test-dispatch-claim-handoff.sh"

#######################################
# Test: ops-wrapped dispatch comments still annotate stale takeover (t355x)
#######################################
test_claim_marks_stale_worker_takeover_for_ops_wrapped_dispatch_comment() {
	local tmp_dir
	tmp_dir="$(mktemp -d)"
	local mock_path
	mock_path="$(create_stale_worker_mock_gh "$tmp_dir")"

	local dispatch_created_at claim_created_at output exit_code dispatch_body
	dispatch_created_at="$(iso_seconds_ago 120)"
	claim_created_at="$(iso_seconds_ago 1)"
	dispatch_body=$'<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->\nDispatching worker (deterministic).'

	set +e
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_DISPATCH_CREATED_AT="$dispatch_created_at" \
		MOCK_DISPATCH_BODY="$dispatch_body" \
		MOCK_CLAIM_CREATED_AT="$claim_created_at" \
		DISPATCH_CLAIM_WINDOW=0 \
		DISPATCH_CLAIM_MAX_AGE=300 \
		DISPATCH_ACTIVE_WORKER_MAX_AGE=60 \
		OPENCODE_VERSION=1.14.33 \
		"$CLAIM_HELPER" claim 42 owner/repo mockrunner 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 0 ]]; then
		print_result "ops-wrapped stale worker takeover claim exits 0" 0
	else
		print_result "ops-wrapped stale worker takeover claim exits 0" 1 "got exit $exit_code output: $output"
	fi

	local post_body=""
	if [[ -f "${tmp_dir}/post_body.txt" ]]; then
		post_body=$(<"${tmp_dir}/post_body.txt")
	fi
	if grep -q 'reason=stale_worker_takeover' <<<"$post_body"; then
		print_result "ops-wrapped stale worker takeover claim includes reason" 0
	else
		print_result "ops-wrapped stale worker takeover claim includes reason" 1 "body: ${post_body:-none}"
	fi
	if grep -q '<!-- ops:start' <<<"$post_body" && grep -q '<!-- ops:end -->' <<<"$post_body"; then
		print_result "claim comments are ops-wrapped" 0
	else
		print_result "claim comments are ops-wrapped" 1 "body: ${post_body:-none}"
	fi

	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test: transient claim comment POST failures are retried before failing.
#######################################
test_claim_retries_transient_post_failure() {
	local tmp_dir mock_path old_created_at claim_created_at output exit_code attempts
	tmp_dir=$(mktemp -d)
	mock_path=$(create_mock_gh "$tmp_dir")
	old_created_at="$(iso_seconds_ago 600)"
	claim_created_at="$(iso_seconds_ago 1)"

	set +e
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_OLD_CLAIM_CREATED_AT="$old_created_at" \
		MOCK_NEW_CLAIM_CREATED_AT="$claim_created_at" \
		MOCK_OLD_CLAIM_RUNNER="other-runner" \
		MOCK_POST_FAILS=1 \
		DISPATCH_CLAIM_WINDOW=0 \
		DISPATCH_CLAIM_MAX_AGE=300 \
		DISPATCH_CLAIM_POST_ATTEMPTS=2 \
		DISPATCH_CLAIM_POST_RETRY_DELAY=0 \
		OPENCODE_VERSION=1.14.33 \
		"$CLAIM_HELPER" claim 42 owner/repo mockrunner 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 0 ]]; then
		print_result "claim retries transient POST failure" 0
	else
		print_result "claim retries transient POST failure" 1 "got exit $exit_code output: $output"
	fi

	attempts=0
	if [[ -f "${tmp_dir}/post_attempts.txt" ]]; then
		attempts=$(<"${tmp_dir}/post_attempts.txt")
	fi
	if [[ "$attempts" -eq 2 ]]; then
		print_result "claim POST retry count recorded" 0
	else
		print_result "claim POST retry count recorded" 1 "attempts=${attempts} output: $output"
	fi

	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Run one claim with read-after-write lag simulation (GH#34922).
# Args: $1 state dir, $2 old claim age seconds, $3 hidden reads
# Sets: _VIS_OUTPUT, _VIS_RC
#######################################
_run_claim_with_hidden_reads() {
	local tmp_dir="$1"
	local old_age="$2"
	local hidden_reads="$3"
	local mock_path=""
	mock_path=$(create_mock_gh "$tmp_dir")
	_VIS_RC=0
	_VIS_OUTPUT=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_OLD_CLAIM_CREATED_AT="$(iso_seconds_ago "$old_age")" \
		MOCK_NEW_CLAIM_CREATED_AT="$(iso_seconds_ago 1)" \
		MOCK_OLD_CLAIM_RUNNER="other-runner" \
		MOCK_HIDE_NEW_CLAIM_READS="$hidden_reads" \
		DISPATCH_CLAIM_WINDOW=0 \
		DISPATCH_CLAIM_MAX_AGE=300 \
		DISPATCH_CLAIM_VISIBILITY_RETRY_DELAY=0 \
		OPENCODE_VERSION=1.14.33 \
		"$CLAIM_HELPER" claim 42 owner/repo mockrunner 2>&1) || _VIS_RC=$?
	return 0
}

#######################################
# Test: GH#34922 own claim not yet visible is re-read, not reported as lost;
# a genuine older competing claim still loses and names the winner.
#######################################
test_claim_rereads_until_own_claim_visible() {
	local tmp_dir=""

	tmp_dir=$(mktemp -d)
	_run_claim_with_hidden_reads "$tmp_dir" 600 2
	if [[ "$_VIS_RC" -eq 0 && "$_VIS_OUTPUT" == *"CLAIM_WON:"* && "$(<"${tmp_dir}/hidden_reads.txt")" == "2" ]]; then
		print_result "lagging own claim is re-read and wins" 0
	else
		print_result "lagging own claim is re-read and wins" 1 "rc=$_VIS_RC output: $_VIS_OUTPUT"
	fi
	rm -rf "$tmp_dir"

	tmp_dir=$(mktemp -d)
	_run_claim_with_hidden_reads "$tmp_dir" 600 9
	if [[ "$_VIS_RC" -eq 2 && "$_VIS_OUTPUT" == *"own_claim_not_visible"* && "$_VIS_OUTPUT" != *"CLAIM_WON:"* ]]; then
		print_result "never-visible own claim fails closed with own_claim_not_visible" 0
	else
		print_result "never-visible own claim fails closed with own_claim_not_visible" 1 "rc=$_VIS_RC output: $_VIS_OUTPUT"
	fi
	rm -rf "$tmp_dir"

	tmp_dir=$(mktemp -d)
	_run_claim_with_hidden_reads "$tmp_dir" 10 1
	if [[ "$_VIS_RC" -eq 1 && "$_VIS_OUTPUT" == *"CLAIM_LOST: runner=mockrunner lost to other-runner"*"winner_claim_ts="* ]]; then
		print_result "older competing claim still loses and names the winner" 0
	else
		print_result "older competing claim still loses and names the winner" 1 "rc=$_VIS_RC output: $_VIS_OUTPUT"
	fi
	rm -rf "$tmp_dir"
	return 0
}

write_fallback_chmod_stub() {
	local mock_path="$1"
	cat >"${mock_path}/chmod" <<'EOF'
#!/usr/bin/env bash
if [[ "${2:-}" != *"/.aidevops-claim-post-error."* ]]; then
	command -p chmod "$@"
	exit $?
fi
printf '%s\t%s\n' "${1:-}" "${2:-}" >>"${MOCK_CHMOD_LOG:?}"
if [[ -e "${2:-}" ]]; then
	python3 -c 'import os, stat, sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode))[2:])' "${2:-}" >>"${MOCK_CHMOD_LOG:?}.pre" || true
fi
command -p chmod "$@"
EOF
	chmod +x "${mock_path}/chmod"
	return 0
}

#######################################
# Test: claim POST stderr fallback avoids predictable /tmp paths when mktemp fails.
#######################################
test_claim_post_error_fallback_avoids_tmp() {
	local tmp_dir mock_path old_created_at claim_created_at output exit_code attempts test_home chmod_log chmod_mode chmod_path pre_chmod_mode suppressed_creation_pattern
	tmp_dir=$(mktemp -d)
	mock_path=$(create_mock_gh "$tmp_dir")
	test_home="${tmp_dir}/home"
	mkdir -p "$test_home"
	old_created_at="$(iso_seconds_ago 600)"
	claim_created_at="$(iso_seconds_ago 1)"

	cat >"${mock_path}/mktemp" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
	chmod +x "${mock_path}/mktemp"
	chmod_log="${tmp_dir}/chmod.log"
	write_fallback_chmod_stub "$mock_path"
	set +e
	output=$(PATH="${mock_path}:$PATH" \
		HOME="${test_home}/" \
		MOCK_CHMOD_LOG="$chmod_log" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_OLD_CLAIM_CREATED_AT="$old_created_at" \
		MOCK_NEW_CLAIM_CREATED_AT="$claim_created_at" \
		MOCK_OLD_CLAIM_RUNNER="other-runner" \
		MOCK_POST_FAILS=1 \
		DISPATCH_CLAIM_WINDOW=0 \
		DISPATCH_CLAIM_MAX_AGE=300 \
		DISPATCH_CLAIM_POST_ATTEMPTS=2 \
		DISPATCH_CLAIM_POST_RETRY_DELAY=0 \
		OPENCODE_VERSION=1.14.33 \
		"$CLAIM_HELPER" claim 42 owner/repo mockrunner 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 0 ]]; then
		print_result "claim POST fallback works when mktemp fails" 0
	else
		print_result "claim POST fallback works when mktemp fails" 1 "got exit $exit_code output: $output"
	fi

	attempts=0
	if [[ -f "${tmp_dir}/post_attempts.txt" ]]; then
		attempts=$(<"${tmp_dir}/post_attempts.txt")
	fi
	if [[ "$attempts" -eq 2 ]]; then
		print_result "claim POST fallback preserves retry stderr capture" 0
	else
		print_result "claim POST fallback preserves retry stderr capture" 1 "attempts=${attempts} output: $output"
	fi

	if grep -q '/tmp/aidevops-claim-post-error' "$CLAIM_HELPER"; then
		print_result "claim POST fallback avoids predictable tmp path" 1 "predictable /tmp fallback remains"
	else
		print_result "claim POST fallback avoids predictable tmp path" 0
	fi

	if [[ -f "$chmod_log" ]]; then
		IFS=$'\t' read -r chmod_mode chmod_path <"$chmod_log" || true
	fi
	if [[ "$chmod_mode" == "600" && "$chmod_path" == "${test_home}/.aidevops-claim-post-error."* ]]; then
		print_result "claim POST fallback pre-creates private stderr file" 0
	else
		print_result "claim POST fallback pre-creates private stderr file" 1 "chmod_mode=${chmod_mode:-missing} chmod_path=${chmod_path:-missing} output: $output"
	fi
	if [[ -n "${chmod_log:-}" && -f "${chmod_log}.pre" ]]; then
		IFS= read -r pre_chmod_mode <"${chmod_log}.pre" || true
	fi
	if [[ "$pre_chmod_mode" == "600" ]]; then
		print_result "claim POST fallback creates file under restrictive umask" 0
	else
		print_result "claim POST fallback creates file under restrictive umask" 1 "pre_chmod_mode=${pre_chmod_mode:-missing} output: $output"
	fi
	if grep -q "set -C" "$CLAIM_HELPER"; then
		print_result "claim POST fallback uses exclusive creation" 0
	else
		print_result "claim POST fallback uses exclusive creation" 1 "set -C not found in helper"
	fi
	suppressed_creation_pattern=": >\"\$path\") 2>/dev/null"
	if grep -Fq "$suppressed_creation_pattern" "$CLAIM_HELPER"; then
		print_result "claim POST fallback does not suppress creation stderr" 1 "fallback creation still suppresses stderr"
	else
		print_result "claim POST fallback does not suppress creation stderr" 0
	fi
	if [[ "$chmod_path" == *"//.aidevops-claim-post-error."* ]]; then
		print_result "claim POST fallback strips trailing HOME slash" 1 "chmod_path=${chmod_path}"
	else
		print_result "claim POST fallback strips trailing HOME slash" 0
	fi

	rm -rf "$tmp_dir"
	return 0
}

print_result() {
	local test_name="$1"
	local passed="$2"
	local message="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))

	if [[ "$passed" -eq 0 ]]; then
		printf '%bPASS%b %s\n' "$TEST_GREEN" "$TEST_RESET" "$test_name"
		return 0
	fi

	printf '%bFAIL%b %s\n' "$TEST_RED" "$TEST_RESET" "$test_name"
	if [[ -n "$message" ]]; then
		printf '       %s\n' "$message"
	fi
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

#######################################
# Test: help command exits 0 and produces output
#######################################
test_help_exits_zero() {
	local output
	run_helper "$CLAIM_HELPER" help
	output=$("$CLAIM_HELPER" help 2>&1)
	local has_usage=1
	if grep -q "dispatch-claim-helper.sh" <<<"$output"; then
		has_usage=0
	fi
	print_result "help exits 0" "$LAST_EXIT"
	print_result "help contains script name" "$has_usage"
	return 0
}

#######################################
# Test: claim with missing args returns exit 2
#######################################
test_claim_missing_args() {
	run_helper "$CLAIM_HELPER" claim
	if [[ "$LAST_EXIT" -eq 2 ]]; then
		print_result "claim with no args returns exit 2" 0
	else
		print_result "claim with no args returns exit 2" 1 "got exit $LAST_EXIT"
	fi

	run_helper "$CLAIM_HELPER" claim 42
	if [[ "$LAST_EXIT" -eq 2 ]]; then
		print_result "claim with one arg returns exit 2" 0
	else
		print_result "claim with one arg returns exit 2" 1 "got exit $LAST_EXIT"
	fi
	return 0
}

#######################################
# Test: claim with non-numeric issue returns exit 2
#######################################
test_claim_non_numeric_issue() {
	run_helper "$CLAIM_HELPER" claim "abc" "owner/repo"
	if [[ "$LAST_EXIT" -eq 2 ]]; then
		print_result "claim with non-numeric issue returns exit 2" 0
	else
		print_result "claim with non-numeric issue returns exit 2" 1 "got exit $LAST_EXIT"
	fi
	return 0
}

#######################################
# Test: check with missing args returns exit 2
#######################################
test_check_missing_args() {
	run_helper "$CLAIM_HELPER" check
	if [[ "$LAST_EXIT" -eq 2 ]]; then
		print_result "check with no args returns exit 2" 0
	else
		print_result "check with no args returns exit 2" 1 "got exit $LAST_EXIT"
	fi
	return 0
}

#######################################
# Test: unknown command returns exit 1
#######################################
test_unknown_command() {
	run_helper "$CLAIM_HELPER" foobar
	if [[ "$LAST_EXIT" -eq 1 ]]; then
		print_result "unknown command returns exit 1" 0
	else
		print_result "unknown command returns exit 1" 1 "got exit $LAST_EXIT"
	fi
	return 0
}

#######################################
# Test: dispatch-dedup-helper.sh claim subcommand routes correctly
#######################################
test_dedup_claim_routing() {
	# With missing args, should return exit 1 (from dedup helper's arg check)
	run_helper "$DEDUP_HELPER" claim
	if [[ "$LAST_EXIT" -eq 1 ]]; then
		print_result "dedup claim with no args returns exit 1" 0
	else
		print_result "dedup claim with no args returns exit 1" 1 "got exit $LAST_EXIT"
	fi

	local tmp_dir="" mock_bin_dir="" output="" exit_code=0
	tmp_dir="$(mktemp -d)"
	mock_bin_dir="${tmp_dir}/bin"
	mkdir -p "$mock_bin_dir"
	cat >"${mock_bin_dir}/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == "issue" && "${2:-}" == "view" ]]; then
	printf '%s\n' '{"state":"OPEN","assignees":[{"login":"other-runner"}],"labels":[{"name":"status:queued"},{"name":"auto-dispatch"}],"createdAt":"2026-06-02T00:00:00Z"}'
	exit 0
fi

if [[ "${1:-}" == "api" && ("${2:-}" == /repos/*/issues/* || "${2:-}" == repos/*/issues/*) ]]; then
	endpoint="${2:-}"
	shift 2
	if [[ "$endpoint" == */comments* ]]; then
		recent_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
		printf '[{"created_at":"%s","author":"other-runner","body_start":"Dispatching worker (PID 12345)","body":"Dispatching worker (PID 12345)"}]\n' "$recent_ts"
		exit 0
	fi
	printf '%s\n' '{"state":"OPEN","assignees":[{"login":"other-runner"}],"labels":[{"name":"status:queued"},{"name":"auto-dispatch"}],"created_at":"2026-06-02T00:00:00Z"}'
	exit 0
fi

if [[ "${1:-}" == "api" && "${2:-}" == "user" ]]; then
	printf 'self-runner\n'
	exit 0
fi

if [[ "${1:-}" == "api" && "${2:-}" == repos/*/issues/*/comments* ]]; then
	if [[ "$*" == *"--method POST"* ]]; then
		printf 'unexpected claim post\n' >"${MOCK_POST_FILE:?}"
		printf '999\n'
		exit 0
	fi
	printf '%s\n' '[]'
	exit 0
fi

printf 'unsupported gh invocation in claim guard stub: %s\n' "$*" >&2
exit 1
EOF
	chmod +x "${mock_bin_dir}/gh"

	set +e
	output=$(PATH="${mock_bin_dir}:$PATH" MOCK_POST_FILE="${tmp_dir}/post_body.txt" \
		DISPATCH_CLAIM_WINDOW=0 "$DEDUP_HELPER" claim 42 owner/repo self-runner 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 1 && "$output" == *"CLAIM_BLOCKED: active_assignment"* ]]; then
		print_result "queued non-self assignee blocks dedup claim before post" 0
	else
		print_result "queued non-self assignee blocks dedup claim before post" 1 "exit=${exit_code} output=${output}"
	fi
	if [[ ! -f "${tmp_dir}/post_body.txt" ]]; then
		print_result "blocked dedup claim does not post DISPATCH_CLAIM" 0
	else
		print_result "blocked dedup claim does not post DISPATCH_CLAIM" 1 "post file exists"
	fi
	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test: an interactive takeover after DISPATCH_CLAIM consensus revokes the
# winning lease before queued ownership can be published.
#######################################
test_claim_revoked_after_consensus_takeover() {
	local tmp_dir=""
	tmp_dir=$(mktemp -d)
	local mock_path=""
	mock_path=$(create_mock_gh "$tmp_dir")
	local guard_helper="${tmp_dir}/assignment-guard.sh"
	cat >"$guard_helper" <<'EOF'
#!/usr/bin/env bash
count=0
[[ -f "${MOCK_GUARD_COUNT_FILE:?}" ]] && count=$(<"$MOCK_GUARD_COUNT_FILE")
count=$((count + 1))
printf '%s' "$count" >"$MOCK_GUARD_COUNT_FILE"
if [[ "$count" -eq 1 && "${1:-}" == "is-assigned" ]]; then
	exit 1
fi
printf 'ASSIGNED: interactive takeover\n'
exit 0
EOF
	chmod +x "$guard_helper"
	local old_ts=""
	local new_ts=""
	old_ts=$(iso_seconds_ago 300)
	new_ts=$(iso_seconds_ago 0)
	local output=""
	local exit_code=0

	set +e
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_OLD_CLAIM_CREATED_AT="$old_ts" \
		MOCK_NEW_CLAIM_CREATED_AT="$new_ts" \
		MOCK_OLD_CLAIM_RUNNER="other-runner" \
		MOCK_GUARD_COUNT_FILE="${tmp_dir}/guard-count" \
		DISPATCH_ASSIGNMENT_GUARD_HELPER="$guard_helper" \
		AIDEVOPS_FORCE_CLAIM_ASSIGNMENT_GUARD=1 \
		DISPATCH_CLAIM_WINDOW=0 \
		DISPATCH_CLAIM_MAX_AGE=120 \
		"$CLAIM_HELPER" claim 42 owner/repo mockrunner 2>&1)
	exit_code=$?
	set -e

	local guard_count=""
	guard_count=$(<"${tmp_dir}/guard-count")
	if [[ "$exit_code" -eq 1 && "$guard_count" == "2" && "$output" == *"CLAIM_REVOKED: interactive_or_active_assignment_after_consensus"* ]]; then
		print_result "interactive takeover after consensus revokes winning claim" 0
	else
		print_result "interactive takeover after consensus revokes winning claim" 1 \
			"exit=${exit_code} guards=${guard_count} output=${output}"
	fi
	if grep -Fxq '999' "${tmp_dir}/delete_ids.log" 2>/dev/null; then
		print_result "revoked post-consensus claim deletes its lease comment" 0
	else
		print_result "revoked post-consensus claim deletes its lease comment" 1 "delete log missing claim 999"
	fi
	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test (GH#41242): a blocking interactive-ownership fence stops the claim
# before any DISPATCH_CLAIM is posted, so no post/revoke churn occurs.
#######################################
test_claim_fence_blocks_before_post() {
	local tmp_dir=""
	tmp_dir=$(mktemp -d)
	local mock_path=""
	mock_path=$(create_mock_gh "$tmp_dir")
	local guard_helper="${tmp_dir}/assignment-guard.sh"
	printf '#!/usr/bin/env bash\nexit 1\n' >"$guard_helper"
	chmod +x "$guard_helper"
	mkdir -p "${tmp_dir}/claims"
	# A stamp whose worktree is missing cannot be disproved: the fence blocks.
	jq -n '{issue:42,slug:"owner/repo",worktree_path:"/nonexistent/gh41242",pid:4242}' \
		>"${tmp_dir}/claims/owner-repo-42.json"
	local output=""
	local exit_code=0

	set +e
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		CLAIM_STAMP_DIR="${tmp_dir}/claims" \
		DISPATCH_ASSIGNMENT_GUARD_HELPER="$guard_helper" \
		AIDEVOPS_FORCE_CLAIM_ASSIGNMENT_GUARD=1 \
		DISPATCH_CLAIM_WINDOW=0 \
		"$CLAIM_HELPER" claim 42 owner/repo mockrunner 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 1 && "$output" == *"CLAIM_BLOCKED: live_interactive_owner"* &&
		"$output" != *"CLAIM_REVOKED"* && ! -f "${tmp_dir}/post_attempts.txt" ]]; then
		print_result "interactive fence blocks before a claim is posted" 0
	else
		print_result "interactive fence blocks before a claim is posted" 1 \
			"exit=${exit_code} posted=$([[ -f "${tmp_dir}/post_attempts.txt" ]] && printf yes || printf no) output=${output}"
	fi
	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test: runtime ownership verification accepts only the expected worker state
# and fails closed after an interactive takeover or metadata failure.
#######################################
test_worker_runtime_ownership_verification() {
	local tmp_dir=""
	tmp_dir=$(mktemp -d)
	mkdir -p "${tmp_dir}/bin"
	cat >"${tmp_dir}/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${MOCK_WORKER_GH_CALLS:?}"
if [[ "${1:-}" == "issue" && "${2:-}" == "view" ]]; then
	[[ "${MOCK_WORKER_GH_RC:-0}" -eq 0 ]] || exit "$MOCK_WORKER_GH_RC"
	printf '%s\n' "${MOCK_WORKER_ISSUE_JSON:?}"
	exit 0
fi
exit 1
EOF
	chmod +x "${tmp_dir}/bin/gh"
	local calls_file="${tmp_dir}/gh-calls"
	local output=""
	local status=0

	output=$(PATH="${tmp_dir}/bin:$PATH" \
		MOCK_WORKER_GH_CALLS="$calls_file" \
		MOCK_WORKER_ISSUE_JSON='{"state":"OPEN","labels":[{"name":"status:queued"}],"assignees":[{"login":"mockrunner"}]}' \
		"$CLAIM_HELPER" verify-worker-ownership 42 owner/repo mockrunner 2>&1) || status=$?
	if [[ "$status" -eq 0 && "$output" == *"WORKER_OWNERSHIP_VALID"* ]]; then
		print_result "runtime ownership accepts sole expected queued worker" 0
	else
		print_result "runtime ownership accepts sole expected queued worker" 1 "status=$status output=$output"
	fi

	status=0
	output=$(PATH="${tmp_dir}/bin:$PATH" \
		MOCK_WORKER_GH_CALLS="$calls_file" \
		MOCK_WORKER_ISSUE_JSON='{"state":"OPEN","labels":[{"name":"status:in-review"},{"name":"no-auto-dispatch"}],"assignees":[{"login":"mockrunner"}]}' \
		"$CLAIM_HELPER" verify-worker-ownership 42 owner/repo mockrunner 2>&1) || status=$?
	if [[ "$status" -eq 1 && "$output" == *"WORKER_OWNERSHIP_LOST"* ]]; then
		print_result "runtime ownership rejects interactive takeover state" 0
	else
		print_result "runtime ownership rejects interactive takeover state" 1 "status=$status output=$output"
	fi

	status=0
	output=$(PATH="${tmp_dir}/bin:$PATH" \
		MOCK_WORKER_GH_CALLS="$calls_file" \
		MOCK_WORKER_GH_RC=1 \
		MOCK_WORKER_ISSUE_JSON='{}' \
		"$CLAIM_HELPER" verify-worker-ownership 42 owner/repo mockrunner 2>&1) || status=$?
	if [[ "$status" -eq 2 && "$output" == *"WORKER_OWNERSHIP_UNKNOWN"* ]]; then
		print_result "runtime ownership metadata failure fails closed" 0
	else
		print_result "runtime ownership metadata failure fails closed" 1 "status=$status output=$output"
	fi

	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Assert the optional linked-issue contract using the direct-target fixture.
# Args: mock directory, gh call log, expected head SHA
#######################################
_assert_linked_issue_pr_repair_target() {
	local tmp_dir="$1"
	local calls_file="$2"
	local expected_sha="$3"
	local linked_pr=""
	local output=""
	local status=0
	linked_pr="{\"state\":\"OPEN\",\"headRefName\":\"feature/review\",\"headRefOid\":\"${expected_sha}\",\"isCrossRepository\":false,\"closingIssuesReferences\":[{\"number\":42,\"repository\":{\"name\":\"repo\",\"owner\":{\"login\":\"owner\"}}}]}"
	output=$(PATH="${tmp_dir}/bin:$PATH" \
		MOCK_PR_GH_CALLS="$calls_file" MOCK_PR_JSON="$linked_pr" \
		"$CLAIM_HELPER" verify-pr-repair-target 77 owner/repo "$expected_sha" feature/review 42 2>&1) || status=$?
	if [[ "$status" -eq 0 && "$output" == *"PR_REPAIR_TARGET_VALID"* ]] &&
		grep -Fxq 'pr view 77 --repo owner/repo --json state,headRefName,headRefOid,isCrossRepository,closingIssuesReferences,title,body' "$calls_file"; then
		print_result "linked-issue PR target binds exact closing identity" 0
	else
		print_result "linked-issue PR target binds exact closing identity" 1 "status=$status output=$output"
	fi

	status=0
	output=$(PATH="${tmp_dir}/bin:$PATH" \
		MOCK_PR_GH_CALLS="$calls_file" MOCK_PR_JSON="$linked_pr" \
		"$CLAIM_HELPER" verify-pr-repair-target 77 owner/repo "$expected_sha" feature/review 43 2>&1) || status=$?
	if [[ "$status" -eq 1 && "$output" == *"reason=closing_link_changed"* ]]; then
		print_result "linked-issue PR target rejects unrelated issue ownership" 0
	else
		print_result "linked-issue PR target rejects unrelated issue ownership" 1 "status=$status output=$output"
	fi

	# GH#41681: the fence accepts the router's non-closing identity classes.
	local closes_43='[{"number":43,"repository":{"name":"repo","owner":{"login":"owner"}}}]'
	_assert_repair_identity "$tmp_dir" "$calls_file" "$expected_sha" \
		"linked-issue PR target accepts a sole For identity without closing refs" 0 VALID \
		"t42: partial delivery" $'Partial delivery.\n\nFor #42\n' '[]'
	_assert_repair_identity "$tmp_dir" "$calls_file" "$expected_sha" \
		"linked-issue PR target accepts a corroborated title target" 0 VALID \
		"GH#42: partial delivery" $'## Related\n\nContinues the work for #42.\n' '[]'
	_assert_repair_identity "$tmp_dir" "$calls_file" "$expected_sha" \
		"linked-issue PR target rejects For identity beside a closing link elsewhere" 1 closing_link_changed \
		"t42: partial delivery" $'For #42\n\nResolves #43\n' "$closes_43"
	_assert_repair_identity "$tmp_dir" "$calls_file" "$expected_sha" \
		"linked-issue PR target rejects two explicit identities" 1 ambiguous_link \
		"t42: partial delivery" $'For #42\nRef #44\n' '[]'
	_assert_repair_identity "$tmp_dir" "$calls_file" "$expected_sha" \
		"linked-issue PR target rejects an uncorroborated title" 1 closing_link_changed \
		"GH#42: partial delivery" $'Partial delivery with no identity line.\n' '[]'
	_assert_repair_identity "$tmp_dir" "$calls_file" "$expected_sha" \
		"linked-issue PR target rejects a For identity for another issue" 1 closing_link_changed \
		"GH#42: partial delivery" $'For #45\n' '[]'
	return 0
}

#######################################
# Assert one GH#41681 linked-issue identity case for verify-pr-repair-target.
# Args: mock dir, gh call log, head SHA, description, expected status,
#       expected output token, PR title, PR body, closingIssuesReferences JSON
#######################################
_assert_repair_identity() {
	local tmp_dir="$1" calls_file="$2" expected_sha="$3" description="$4"
	local expected_status="$5" expected_token="$6" title="$7" body="$8" closing="$9"
	local pr_json="" output="" status=0
	pr_json=$(jq -cn --arg sha "$expected_sha" --arg title "$title" --arg body "$body" \
		--argjson closing "$closing" '{state: "OPEN", headRefName: "feature/review",
		headRefOid: $sha, isCrossRepository: false, closingIssuesReferences: $closing,
		title: $title, body: $body}')
	output=$(PATH="${tmp_dir}/bin:$PATH" \
		MOCK_PR_GH_CALLS="$calls_file" MOCK_PR_JSON="$pr_json" \
		"$CLAIM_HELPER" verify-pr-repair-target 77 owner/repo "$expected_sha" feature/review 42 2>&1) || status=$?
	if [[ "$status" -eq "$expected_status" && "$output" == *"$expected_token"* ]]; then
		print_result "$description" 0
	else
		print_result "$description" 1 "status=$status output=$output"
	fi
	return 0
}

#######################################
# Test: direct PR-repair verification accepts only the exact open head and
# fails closed when the PR closes, its head drifts, or metadata is unavailable.
#######################################
test_pr_repair_target_verification() {
	local tmp_dir=""
	tmp_dir=$(mktemp -d)
	mkdir -p "${tmp_dir}/bin"
	cat >"${tmp_dir}/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${MOCK_PR_GH_CALLS:?}"
if [[ "${1:-}" == "pr" && "${2:-}" == "view" ]]; then
	[[ "${MOCK_PR_GH_RC:-0}" -eq 0 ]] || exit "$MOCK_PR_GH_RC"
	printf '%s\n' "${MOCK_PR_JSON:?}"
	exit 0
fi
exit 1
EOF
	chmod +x "${tmp_dir}/bin/gh"
	local calls_file="${tmp_dir}/gh-calls"
	local expected_sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	local drifted_sha="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	local output=""
	local status=0

	output=$(PATH="${tmp_dir}/bin:$PATH" \
		MOCK_PR_GH_CALLS="$calls_file" \
		MOCK_PR_JSON="{\"state\":\"OPEN\",\"headRefName\":\"feature/review\",\"headRefOid\":\"${expected_sha}\",\"isCrossRepository\":false}" \
		"$CLAIM_HELPER" verify-pr-repair-target 77 owner/repo "$expected_sha" feature/review 2>&1) || status=$?
	if [[ "$status" -eq 0 && "$output" == *"PR_REPAIR_TARGET_VALID"* ]] && \
		grep -Fxq 'pr view 77 --repo owner/repo --json state,headRefName,headRefOid,isCrossRepository' "$calls_file"; then
		print_result "direct PR target accepts exact open head" 0
	else
		print_result "direct PR target accepts exact open head" 1 "status=$status output=$output"
	fi

	status=0
	output=$(PATH="${tmp_dir}/bin:$PATH" \
		MOCK_PR_GH_CALLS="$calls_file" \
		MOCK_PR_JSON="{\"state\":\"CLOSED\",\"headRefName\":\"feature/review\",\"headRefOid\":\"${expected_sha}\",\"isCrossRepository\":false}" \
		"$CLAIM_HELPER" verify-pr-repair-target 77 owner/repo "$expected_sha" feature/review 2>&1) || status=$?
	if [[ "$status" -eq 1 && "$output" == *"PR_REPAIR_TARGET_LOST"* && "$output" == *'"state":"CLOSED"'* ]]; then
		print_result "direct PR target rejects closed PR" 0
	else
		print_result "direct PR target rejects closed PR" 1 "status=$status output=$output"
	fi

	status=0
	output=$(PATH="${tmp_dir}/bin:$PATH" \
		MOCK_PR_GH_CALLS="$calls_file" \
		MOCK_PR_JSON="{\"state\":\"OPEN\",\"headRefName\":\"feature/review\",\"headRefOid\":\"${drifted_sha}\",\"isCrossRepository\":false}" \
		"$CLAIM_HELPER" verify-pr-repair-target 77 owner/repo "$expected_sha" feature/review 2>&1) || status=$?
	if [[ "$status" -eq 1 && "$output" == *"PR_REPAIR_TARGET_LOST"* && "$output" == *"${drifted_sha}"* ]]; then
		print_result "direct PR target rejects head drift" 0
	else
		print_result "direct PR target rejects head drift" 1 "status=$status output=$output"
	fi

	status=0
	output=$(PATH="${tmp_dir}/bin:$PATH" \
		MOCK_PR_GH_CALLS="$calls_file" \
		MOCK_PR_JSON="{\"state\":\"OPEN\",\"headRefName\":\"feature/review\",\"headRefOid\":\"${expected_sha}\",\"isCrossRepository\":true}" \
		"$CLAIM_HELPER" verify-pr-repair-target 77 owner/repo "$expected_sha" feature/review 2>&1) || status=$?
	if [[ "$status" -eq 1 && "$output" == *"PR_REPAIR_TARGET_LOST"* && "$output" == *'"is_cross_repository":true'* ]]; then
		print_result "direct PR target rejects cross-repository head" 0
	else
		print_result "direct PR target rejects cross-repository head" 1 "status=$status output=$output"
	fi

	_assert_linked_issue_pr_repair_target "$tmp_dir" "$calls_file" "$expected_sha"

	status=0
	output=$(PATH="${tmp_dir}/bin:$PATH" \
		MOCK_PR_GH_CALLS="$calls_file" \
		MOCK_PR_GH_RC=1 \
		MOCK_PR_JSON='{}' \
		"$CLAIM_HELPER" verify-pr-repair-target 77 owner/repo "$expected_sha" feature/review 2>&1) || status=$?
	if [[ "$status" -eq 2 && "$output" == *"PR_REPAIR_TARGET_UNKNOWN"* && "$output" == *"metadata_unavailable"* ]]; then
		print_result "direct PR target metadata failure fails closed" 0
	else
		print_result "direct PR target metadata failure fails closed" 1 "status=$status output=$output"
	fi

	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Assert interactive-provenance checkpoint release and ownership fencing.
#######################################
_assert_pr_checkpoint_interactive_provenance() {
	local tmp_dir="$1"
	local calls_file="$2"
	local expected_sha="$3"
	local valid_pr="$4"
	local interactive_issue='{"number":42,"state":"open","labels":[{"name":"status:in-review"},{"name":"origin:interactive"}],"assignees":[{"login":"mockrunner"}]}'
	local checkpoint_comments='[[{"id":10,"created_at":"2026-08-04T22:29:37Z","author_association":"COLLABORATOR","body":"CLAIM_RELEASED reason=worker_draft_checkpoint runner=mockrunner ts=2026-08-04T22:29:36Z"}]]'
	local later_human_claim='[[{"id":10,"created_at":"2026-08-04T22:29:37Z","author_association":"COLLABORATOR","body":"CLAIM_RELEASED reason=worker_draft_checkpoint runner=mockrunner ts=2026-08-04T22:29:36Z"},{"id":11,"created_at":"2026-08-04T22:30:37Z","author_association":"MEMBER","body":"Interactive session claimed this issue"}]]'
	local foreign_pr=""
	local output=""
	local status=0

	output=$(PATH="${tmp_dir}/bin:$PATH" MOCK_CHECKPOINT_GH_CALLS="$calls_file" \
		MOCK_CHECKPOINT_PR_JSON="$valid_pr" MOCK_CHECKPOINT_ISSUE_JSON="$interactive_issue" \
		MOCK_CHECKPOINT_COMMENTS_JSON="$checkpoint_comments" \
		"$CLAIM_HELPER" verify-pr-checkpoint-target 77 owner/repo "$expected_sha" feature/review 42 mockrunner 2>&1) || status=$?
	[[ "$status" -eq 0 && "$output" == *"PR_CHECKPOINT_TARGET_VALID"* ]] \
		&& print_result "PR checkpoint target accepts trusted interactive-provenance release" 0 \
		|| print_result "PR checkpoint target accepts trusted interactive-provenance release" 1 "status=$status output=$output"

	status=0
	output=$(PATH="${tmp_dir}/bin:$PATH" MOCK_CHECKPOINT_GH_CALLS="$calls_file" \
		MOCK_CHECKPOINT_PR_JSON="$valid_pr" MOCK_CHECKPOINT_ISSUE_JSON="$interactive_issue" \
		MOCK_CHECKPOINT_COMMENTS_JSON="$later_human_claim" \
		"$CLAIM_HELPER" verify-pr-checkpoint-target 77 owner/repo "$expected_sha" feature/review 42 mockrunner 2>&1) || status=$?
	[[ "$status" -eq 1 && "$output" == *"PR_CHECKPOINT_TARGET_LOST"* ]] \
		&& print_result "PR checkpoint target rejects release superseded by human claim" 0 \
		|| print_result "PR checkpoint target rejects release superseded by human claim" 1 "status=$status output=$output"

	status=0
	foreign_pr=$(printf '%s' "$valid_pr" | jq -c '.author.login = "foreign-runner"')
	output=$(PATH="${tmp_dir}/bin:$PATH" MOCK_CHECKPOINT_GH_CALLS="$calls_file" \
		MOCK_CHECKPOINT_PR_JSON="$foreign_pr" MOCK_CHECKPOINT_ISSUE_JSON="$interactive_issue" \
		MOCK_CHECKPOINT_COMMENTS_JSON="$checkpoint_comments" \
		"$CLAIM_HELPER" verify-pr-checkpoint-target 77 owner/repo "$expected_sha" feature/review 42 mockrunner 2>&1) || status=$?
	[[ "$status" -eq 1 && "$output" == *"PR_CHECKPOINT_TARGET_LOST"* ]] \
		&& print_result "PR checkpoint target rejects foreign checkpoint author" 0 \
		|| print_result "PR checkpoint target rejects foreign checkpoint author" 1 "status=$status output=$output"
	return 0
}

#######################################
# Test: stale draft continuation revalidates draft mode, authoritative closing
# linkage, protected PR labels, and the linked issue lifecycle envelope.
#######################################
test_pr_checkpoint_target_verification() {
	local tmp_dir=""
	tmp_dir=$(mktemp -d)
	mkdir -p "${tmp_dir}/bin"
	cat >"${tmp_dir}/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${MOCK_CHECKPOINT_GH_CALLS:?}"
if [[ "${1:-}" == "pr" && "${2:-}" == "view" ]]; then
	printf '%s\n' "${MOCK_CHECKPOINT_PR_JSON:?}"
	exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == "repos/owner/repo/issues/42" ]]; then
	printf '%s\n' "${MOCK_CHECKPOINT_ISSUE_JSON:?}"
	exit 0
fi
if [[ "${1:-}" == "api" && "${2:-}" == "repos/owner/repo/issues/42/comments?per_page=100" ]]; then
	printf '%s\n' "${MOCK_CHECKPOINT_COMMENTS_JSON:-[]}"
	exit 0
fi
exit 1
EOF
	chmod +x "${tmp_dir}/bin/gh"
	local calls_file="${tmp_dir}/gh-calls"
	local expected_sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	local valid_pr=""
	local valid_issue='{"number":42,"state":"open","labels":[{"name":"status:in-review"}],"assignees":[{"login":"mockrunner"}]}'
	local output=""
	local status=0
	valid_pr="{\"number\":77,\"state\":\"OPEN\",\"closingIssuesReferences\":[{\"number\":42,\"repository\":{\"name\":\"repo\",\"owner\":{\"login\":\"owner\"}}}],\"isDraft\":true,\"isCrossRepository\":false,\"labels\":[{\"name\":\"origin:worker\"}],\"headRefName\":\"feature/review\",\"headRefOid\":\"${expected_sha}\",\"author\":{\"login\":\"mockrunner\"}}"

	output=$(PATH="${tmp_dir}/bin:$PATH" MOCK_CHECKPOINT_GH_CALLS="$calls_file" \
		MOCK_CHECKPOINT_PR_JSON="$valid_pr" MOCK_CHECKPOINT_ISSUE_JSON="$valid_issue" \
		"$CLAIM_HELPER" verify-pr-checkpoint-target 77 owner/repo "$expected_sha" feature/review 42 mockrunner 2>&1) || status=$?
	if [[ "$status" -eq 0 && "$output" == *"PR_CHECKPOINT_TARGET_VALID"* ]] &&
		grep -q '^pr view 77 ' "$calls_file" && grep -q '^api repos/owner/repo/issues/42$' "$calls_file"; then
		print_result "PR checkpoint target accepts exact runnable worker draft" 0
	else
		print_result "PR checkpoint target accepts exact runnable worker draft" 1 "status=$status output=$output"
	fi

	status=0
	output=$(PATH="${tmp_dir}/bin:$PATH" MOCK_CHECKPOINT_GH_CALLS="$calls_file" \
		MOCK_CHECKPOINT_PR_JSON="${valid_pr/\"isDraft\":true/\"isDraft\":false}" \
		MOCK_CHECKPOINT_ISSUE_JSON="$valid_issue" \
		"$CLAIM_HELPER" verify-pr-checkpoint-target 77 owner/repo "$expected_sha" feature/review 42 mockrunner 2>&1) || status=$?
	[[ "$status" -eq 1 && "$output" == *"PR_CHECKPOINT_TARGET_LOST"* ]] \
		&& print_result "PR checkpoint target rejects ready-state transition" 0 \
		|| print_result "PR checkpoint target rejects ready-state transition" 1 "status=$status output=$output"

	status=0
	output=$(PATH="${tmp_dir}/bin:$PATH" MOCK_CHECKPOINT_GH_CALLS="$calls_file" \
		MOCK_CHECKPOINT_PR_JSON="${valid_pr/\"isCrossRepository\":false/\"isCrossRepository\":true}" \
		MOCK_CHECKPOINT_ISSUE_JSON="$valid_issue" \
		"$CLAIM_HELPER" verify-pr-checkpoint-target 77 owner/repo "$expected_sha" feature/review 42 mockrunner 2>&1) || status=$?
	[[ "$status" -eq 1 && "$output" == *"PR_CHECKPOINT_TARGET_LOST"* ]] \
		&& print_result "PR checkpoint target rejects cross-repository head" 0 \
		|| print_result "PR checkpoint target rejects cross-repository head" 1 "status=$status output=$output"

	status=0
	output=$(PATH="${tmp_dir}/bin:$PATH" MOCK_CHECKPOINT_GH_CALLS="$calls_file" \
		MOCK_CHECKPOINT_PR_JSON="${valid_pr/\[\{\"number\":42,\"repository\":\{\"name\":\"repo\",\"owner\":\{\"login\":\"owner\"\}\}\}\]/[]}" \
		MOCK_CHECKPOINT_ISSUE_JSON="$valid_issue" \
		"$CLAIM_HELPER" verify-pr-checkpoint-target 77 owner/repo "$expected_sha" feature/review 42 mockrunner 2>&1) || status=$?
	[[ "$status" -eq 1 && "$output" == *"PR_CHECKPOINT_TARGET_LOST"* ]] \
		&& print_result "PR checkpoint target rejects bare issue linkage" 0 \
		|| print_result "PR checkpoint target rejects bare issue linkage" 1 "status=$status output=$output"

	status=0
	local held_issue='{"number":42,"state":"open","labels":[{"name":"status:in-review"},{"name":"needs-maintainer-review"}],"assignees":[{"login":"mockrunner"}]}'
	output=$(PATH="${tmp_dir}/bin:$PATH" MOCK_CHECKPOINT_GH_CALLS="$calls_file" \
		MOCK_CHECKPOINT_PR_JSON="$valid_pr" MOCK_CHECKPOINT_ISSUE_JSON="$held_issue" \
		"$CLAIM_HELPER" verify-pr-checkpoint-target 77 owner/repo "$expected_sha" feature/review 42 mockrunner 2>&1) || status=$?
	[[ "$status" -eq 1 && "$output" == *"PR_CHECKPOINT_TARGET_LOST"* ]] \
		&& print_result "PR checkpoint target rejects linked issue hold" 0 \
		|| print_result "PR checkpoint target rejects linked issue hold" 1 "status=$status output=$output"

	status=0
	local contradictory_issue='{"number":42,"state":"open","labels":[{"name":"status:in-review"},{"name":"status:done"}],"assignees":[{"login":"mockrunner"}]}'
	output=$(PATH="${tmp_dir}/bin:$PATH" MOCK_CHECKPOINT_GH_CALLS="$calls_file" \
		MOCK_CHECKPOINT_PR_JSON="$valid_pr" MOCK_CHECKPOINT_ISSUE_JSON="$contradictory_issue" \
		"$CLAIM_HELPER" verify-pr-checkpoint-target 77 owner/repo "$expected_sha" feature/review 42 mockrunner 2>&1) || status=$?
	[[ "$status" -eq 1 && "$output" == *"PR_CHECKPOINT_TARGET_LOST"* ]] \
		&& print_result "PR checkpoint target rejects contradictory lifecycle statuses" 0 \
		|| print_result "PR checkpoint target rejects contradictory lifecycle statuses" 1 "status=$status output=$output"

	status=0
	local reassigned_issue='{"number":42,"state":"open","labels":[{"name":"status:in-review"}],"assignees":[{"login":"replacement-owner"}]}'
	output=$(PATH="${tmp_dir}/bin:$PATH" MOCK_CHECKPOINT_GH_CALLS="$calls_file" \
		MOCK_CHECKPOINT_PR_JSON="$valid_pr" MOCK_CHECKPOINT_ISSUE_JSON="$reassigned_issue" \
		"$CLAIM_HELPER" verify-pr-checkpoint-target 77 owner/repo "$expected_sha" feature/review 42 mockrunner 2>&1) || status=$?
	[[ "$status" -eq 1 && "$output" == *"PR_CHECKPOINT_TARGET_LOST"* ]] \
		&& print_result "PR checkpoint target rejects one-for-one reassignment" 0 \
		|| print_result "PR checkpoint target rejects one-for-one reassignment" 1 "status=$status output=$output"

	_assert_pr_checkpoint_interactive_provenance "$tmp_dir" "$calls_file" "$expected_sha" "$valid_pr"

	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test: DISPATCH_CLAIM_WINDOW env var is respected
#######################################
test_env_var_defaults() {
	# Source the helper to check defaults (without executing main)
	local output
	output=$(DISPATCH_CLAIM_WINDOW=15 DISPATCH_CLAIM_MAX_AGE=300 DISPATCH_CLAIM_SELF_RECLAIM_AGE=45 \
		bash -c 'source "'"$CLAIM_HELPER"'" 2>/dev/null; echo "window=$DISPATCH_CLAIM_WINDOW max_age=$DISPATCH_CLAIM_MAX_AGE self_reclaim=$DISPATCH_CLAIM_SELF_RECLAIM_AGE"' 2>/dev/null || true)

	if grep -q "window=15" <<<"$output"; then
		print_result "DISPATCH_CLAIM_WINDOW env var respected" 0
	else
		print_result "DISPATCH_CLAIM_WINDOW env var respected" 1 "got: $output"
	fi

	if grep -q "max_age=300" <<<"$output"; then
		print_result "DISPATCH_CLAIM_MAX_AGE env var respected" 0
	else
		print_result "DISPATCH_CLAIM_MAX_AGE env var respected" 1 "got: $output"
	fi

	if grep -q "self_reclaim=45" <<<"$output"; then
		print_result "DISPATCH_CLAIM_SELF_RECLAIM_AGE env var respected" 0
	else
		print_result "DISPATCH_CLAIM_SELF_RECLAIM_AGE env var respected" 1 "got: $output"
	fi
	return 0
}

#######################################
# Test: claim-only orphan older than grace no longer blocks dispatch.
#######################################
test_check_releases_claim_only_orphan() {
	local tmp_dir=""
	tmp_dir="$(mktemp -d)"
	local mock_path=""
	mock_path="$(create_claim_orphan_mock_gh "$tmp_dir")"
	local claim_created_at="" output="" exit_code=0 release_body=""
	claim_created_at="$(iso_seconds_ago 300)"

	set +e
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_CLAIM_CREATED_AT="$claim_created_at" \
		AIDEVOPS_DEVICE_ID=orphan-device \
		MOCK_ASSIGNEE_COUNT=0 \
		DISPATCH_CLAIM_MAX_AGE=600 \
		DISPATCH_CLAIM_ORPHAN_GRACE=120 \
		"$CLAIM_HELPER" check 42 owner/repo 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 1 ]]; then
		print_result "claim-only orphan check returns no active claim" 0
	else
		print_result "claim-only orphan check returns no active claim" 1 "exit=${exit_code} output=${output}"
	fi
	if [[ -f "${tmp_dir}/release_body.txt" ]]; then
		release_body=$(<"${tmp_dir}/release_body.txt")
	fi
	if grep -q 'CLAIM_RELEASED reason=claim_only_no_worker' <<<"$release_body"; then
		print_result "claim-only orphan posts release marker" 0
	else
		print_result "claim-only orphan posts release marker" 1 "body=${release_body:-none}"
	fi
	rm -rf "$tmp_dir"
	return 0
}

test_sweep_checkpoint_orphan() {
	local result=0
	(
		# shellcheck source=../dispatch-claim-helper.sh
		source "$CLAIM_HELPER"
		local tmp_dir fixture scenario expected live
		tmp_dir=$(mktemp -d)
		_resolve_runner() { printf '%s' runner; return 0; }
		_resolve_device_id() { printf '%s' device; return 0; }
		aidevops_can_manage_repo_issue_state() { return 0; }
		_dch_session_has_live_executor() { [[ "$live" == yes ]] && return 0; return 1; }
		_fetch_claim_marker_comments() {
			if [[ "$scenario" == drift && -f "${tmp_dir}/read" ]]; then
				jq -c '. + [.[0] | .id=11 | .body="DISPATCH_LEASE phase=ready lease_token=token device=device session=pr-session expires_at=4102444800"]' <<<"$fixture"
			else
				: >"${tmp_dir}/read"
				printf '%s' "$fixture"
			fi
			return 0
		}
		gh() { printf '%s' posted >"${tmp_dir}/posted"; return 0; }
		for scenario in expired live other_device other_runner no_approval ready released edited executor drift; do
			fixture='[{"id":10,"author":"runner","author_association":"MEMBER","created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-01T00:00:00Z","body":"DISPATCH_CLAIM nonce=token runner=runner phase=prelaunch lease_token=token device=device session=pr-session expires_at=1 checkpoint_mode=revision checkpoint_approval=22"}]'
			expected=no
			live=no
			case "$scenario" in
			expired) expected=yes ;;
			live) fixture=${fixture/expires_at=1/expires_at=4102444800} ;;
			other_device) fixture=${fixture/device=device/device=other} ;;
			other_runner) fixture=${fixture/\"author\":\"runner\"/\"author\":\"other\"} ;;
			no_approval) fixture=${fixture/checkpoint_approval=22/checkpoint_approval=} ;;
			ready) fixture=${fixture/phase=prelaunch/phase=ready} ;;
			released) fixture=$(jq -c '. + [.[0] | .id=11 | .body="CLAIM_RELEASED nonce=token"]' <<<"$fixture") ;;
			edited) fixture=${fixture/updated_at\":\"2026-01-01/updated_at\":\"2026-01-02} ;;
			executor) live=yes ;;
			esac
			rm -f "${tmp_dir}/posted" "${tmp_dir}/read"
			cmd_sweep_pr_checkpoint_claim 42 owner/repo || return 1
			if [[ "$expected" == yes ]]; then
				[[ -f "${tmp_dir}/posted" ]] || return 1
			else
				[[ ! -f "${tmp_dir}/posted" ]] || return 1
			fi
		done
		rm -rf "$tmp_dir"
		return 0
	) || result=1
	print_result "checkpoint sweep releases only expired owned unlaunched claims" "$result"
	return 0
}

test_checkpoint_sweep_rotation() {
	local result=0
	(
		# shellcheck source=../pulse-draft-checkpoint-unblock.sh
		source "${SCRIPT_DIR}/../pulse-draft-checkpoint-unblock.sh"
		local tmp_dir
		tmp_dir=$(mktemp -d)
		local SCRIPT_DIR="$tmp_dir" HOME="$tmp_dir" LOGFILE="${tmp_dir}/log"
		export MOCK_SWEEP_LOG="${tmp_dir}/visits"
		cat >"${tmp_dir}/dispatch-claim-helper.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$2" >>"$MOCK_SWEEP_LOG"
EOF
		chmod +x "${tmp_dir}/dispatch-claim-helper.sh"
		_pdcu_draft_closing_refs() { printf '1\t11\thead\n2\t12\thead\n3\t13\thead\n'; return 0; }
		PULSE_CHECKPOINT_CLAIM_SWEEP_LIMIT=2 _pdcu_sweep_expired_claims owner/repo || return 1
		PULSE_CHECKPOINT_CLAIM_SWEEP_LIMIT=2 _pdcu_sweep_expired_claims owner/repo || return 1
		[[ "$(<"$MOCK_SWEEP_LOG")" == $'1\n2\n3\n1' ]] || return 1
		rm -rf "$tmp_dir"
		return 0
	) || result=1
	print_result "checkpoint sweep bounds visits and rotates across cycles" "$result"
	return 0
}

test_checkpoint_sweep_cycle_and_refs() {
	local result=0
	(
		# shellcheck source=../pulse-draft-checkpoint-unblock.sh
		source "${SCRIPT_DIR}/../pulse-draft-checkpoint-unblock.sh"
		# shellcheck source=../pulse-wrapper-cycle.sh
		source "${SCRIPT_DIR}/../pulse-wrapper-cycle.sh"
		local tmp_dir refs keyword visits="" HOME REPOS_JSON
		tmp_dir=$(mktemp -d)
		HOME="$tmp_dir" REPOS_JSON="${tmp_dir}/repos.json"
		_pmpc_gh_read() {
			jq -nc --arg body "$keyword #42" '[{number:7, state:"open", draft:true,
				labels:[{name:"origin:worker"}], body:$body, head:{sha:"head"},
				base:{ref:"main", repo:{default_branch:"main"}}}]'
			return 0
		}
		for keyword in For Ref Refs; do
			refs=$(_pdcu_draft_closing_refs owner/repo true) || return 1
			[[ "$refs" == $'42\t7\thead' ]] || return 1
			refs=$(_pdcu_draft_closing_refs owner/repo) || return 1
			[[ -z "$refs" ]] || return 1
		done
		mkdir -p "${HOME}/.aidevops/cache"
		printf '%s\n' '{"initialized_repos":[{"slug":"owner/repo","pulse":true},{"slug":"owner/local","pulse":true,"local_only":true}]}' >"$REPOS_JSON"
		touch "${HOME}/.aidevops/cache/pulse-stale-blocked-reconcile-last-run"
		_file_mtime_epoch() { date +%s; return 0; }
		_pulse_stale_blocked_sweep_deadline() { printf '%s\n' "$(($(date +%s) + 60))"; return 0; }
		_pdcu_sweep_expired_claims() { visits="${visits}${1} "; return 0; }
		_pulse_reconcile_stale_blocked_if_due || return 1
		_pulse_reconcile_stale_blocked_if_due || return 1
		[[ "$visits" == 'owner/repo owner/repo ' ]] || return 1
		rm -rf "$tmp_dir"
		return 0
	) || result=1
	print_result "checkpoint sweep recognizes For/Ref/Refs and runs every cycle despite fresh cadence" "$result"
	return 0
}

test_checkpoint_consensus_failure_recovers() {
	local result=0
	(
		# shellcheck source=../dispatch-claim-helper.sh
		source "$CLAIM_HELPER"
		local swept=no rc=0
		_resolve_runner() { printf runner; return 0; }
		aidevops_can_manage_repo_issue_state() { return 0; }
		_interactive_claim_fence_blocks_dispatch() { return 1; }
		_dch_checkpoint_snapshot() { printf '{"approval_id":22}'; return 0; }
		_generate_nonce() { printf token; return 0; }
		_post_claim() { printf 10; return 0; }
		sleep() { return 0; }
		_fetch_claims() { return 1; }
		cmd_sweep_pr_checkpoint_claim() { swept=yes; return 0; }
		cmd_claim_pr_checkpoint 42 owner/repo 7 0123456789012345678901234567890123456789 branch runner pr-session 2>/dev/null || rc=$?
		[[ "$rc" == 1 && "$swept" == yes ]] || return 1
		return 0
	) || result=1
	print_result "checkpoint consensus read failure attempts safe recovery" "$result"
	return 0
}

test_checkpoint_sweep_cli() {
	local tmp_dir result=0
	tmp_dir=$(mktemp -d)
	mkdir -p "${tmp_dir}/bin"
	cat >"${tmp_dir}/bin/gh" <<'EOF'
#!/usr/bin/env bash
if [[ "${2:-}" == user ]]; then
	printf 'mockrunner\n'
elif [[ " $* " == *' --method POST '* ]]; then
	printf '%s\n' "$*" >"${MOCK_SWEEP_DIR}/posted"
else
	printf '%s\n' '[[{"id":10,"user":{"login":"mockrunner"},"author_association":"MEMBER","created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-01T00:00:00Z","body":"DISPATCH_CLAIM nonce=token runner=mockrunner phase=prelaunch lease_token=token device=fixture-device session=fixture-session expires_at=1 checkpoint_mode=revision checkpoint_approval=22"}]]'
fi
EOF
	chmod +x "${tmp_dir}/bin/gh"
	PATH="${tmp_dir}/bin:$PATH" MOCK_SWEEP_DIR="$tmp_dir" AIDEVOPS_DEVICE_ID=fixture-device \
		"$CLAIM_HELPER" sweep-pr-checkpoint-claim 42 owner/repo || result=1
	if [[ -f "${tmp_dir}/posted" ]] && grep -q 'CLAIM_RELEASED reason=claim_only_no_worker' "${tmp_dir}/posted"; then
		:
	else
		result=1
	fi
	print_result "checkpoint sweep CLI posts an expired claim release against fixture GitHub" "$result"
	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test: fresh claim-only marker stays active during the grace window.
#######################################
test_check_preserves_fresh_claim_only_marker() {
	local tmp_dir=""
	tmp_dir="$(mktemp -d)"
	local mock_path=""
	mock_path="$(create_claim_orphan_mock_gh "$tmp_dir")"
	local claim_created_at="" output="" exit_code=0
	claim_created_at="$(iso_seconds_ago 30)"

	set +e
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_CLAIM_CREATED_AT="$claim_created_at" \
		MOCK_ASSIGNEE_COUNT=0 \
		DISPATCH_CLAIM_MAX_AGE=600 \
		DISPATCH_CLAIM_ORPHAN_GRACE=120 \
		"$CLAIM_HELPER" check 42 owner/repo 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 0 ]] && grep -q 'ACTIVE_CLAIM' <<<"$output"; then
		print_result "fresh claim-only marker remains active" 0
	else
		print_result "fresh claim-only marker remains active" 1 "exit=${exit_code} output=${output}"
	fi
	if [[ ! -f "${tmp_dir}/release_body.txt" ]]; then
		print_result "fresh claim-only marker does not post release" 0
	else
		print_result "fresh claim-only marker does not post release" 1 "body=$(<"${tmp_dir}/release_body.txt")"
	fi
	if [[ ! -f "${tmp_dir}/issue_calls.txt" ]]; then
		print_result "fresh claim-only marker skips issue details fetch" 0
	else
		print_result "fresh claim-only marker skips issue details fetch" 1 "calls=$(<"${tmp_dir}/issue_calls.txt")"
	fi
	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test: uncorrelated dispatch prose cannot prolong an orphaned claim.
#######################################
test_check_releases_claim_with_uncorrelated_launch_text() {
	local tmp_dir=""
	tmp_dir="$(mktemp -d)"
	local mock_path=""
	mock_path="$(create_claim_orphan_mock_gh "$tmp_dir")"
	local claim_created_at="" dispatch_created_at="" output="" exit_code=0
	claim_created_at="$(iso_seconds_ago 300)"
	dispatch_created_at="$(iso_seconds_ago 250)"

	set +e
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_CLAIM_CREATED_AT="$claim_created_at" \
		MOCK_DISPATCH_CREATED_AT="$dispatch_created_at" \
		AIDEVOPS_DEVICE_ID=orphan-device \
		MOCK_INCLUDE_DISPATCH=true \
		MOCK_ASSIGNEE_COUNT=0 \
		DISPATCH_CLAIM_MAX_AGE=600 \
		DISPATCH_CLAIM_ORPHAN_GRACE=120 \
		"$CLAIM_HELPER" check 42 owner/repo 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 1 ]]; then
		print_result "uncorrelated launch text does not keep orphan active" 0
	else
		print_result "uncorrelated launch text does not keep orphan active" 1 "exit=${exit_code} output=${output}"
	fi
	if [[ -f "${tmp_dir}/release_body.txt" ]] && grep -q 'claim_id=999 nonce=claim-only' "${tmp_dir}/release_body.txt"; then
		print_result "orphan release binds the snapshot claim identity" 0
	else
		print_result "orphan release binds the snapshot claim identity" 1 "missing or incorrectly bound release marker"
	fi
	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test (GH#42556): an expired prelaunch-only orphan that left this runner as
# sole assignee in status:queued is released AND unqueued/unassigned; active
# status:in-progress or foreign assignees stay protected.
#######################################
test_check_releases_stranded_queued_prelaunch_orphan() {
	local tmp_dir="" mock_path="" output="" exit_code=0 claim_created_at=""
	claim_created_at="$(iso_seconds_ago 300)"

	tmp_dir="$(mktemp -d)"
	mock_path="$(create_claim_orphan_mock_gh "$tmp_dir")"
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_CLAIM_CREATED_AT="$claim_created_at" \
		MOCK_ISSUE_STATE_JSON='{"count":1,"sole":"mockrunner","queued_only":true}' \
		AIDEVOPS_DEVICE_ID=orphan-device \
		DISPATCH_CLAIM_MAX_AGE=600 \
		DISPATCH_CLAIM_ORPHAN_GRACE=120 \
		"$CLAIM_HELPER" check 42 owner/repo 2>&1) || exit_code=$?
	if [[ "$exit_code" -eq 1 && -f "${tmp_dir}/release_body.txt" && -f "${tmp_dir}/issue_edits.log" ]] &&
		grep -Fq -- '--remove-assignee mockrunner --remove-label status:queued --add-label status:available' "${tmp_dir}/issue_edits.log"; then
		print_result "stranded self-assigned status:queued prelaunch orphan is released and unqueued" 0
	else
		print_result "stranded self-assigned status:queued prelaunch orphan is released and unqueued" 1 \
			"exit=${exit_code} output=${output} edits=$(cat "${tmp_dir}/issue_edits.log" 2>/dev/null || printf none)"
	fi
	rm -rf "$tmp_dir"

	# Active status:in-progress or a foreign sole assignee must never be released.
	local case_label="" state_json=""
	for case_label in in_progress foreign_assignee; do
		if [[ "$case_label" == "in_progress" ]]; then
			state_json='{"count":1,"sole":"mockrunner","queued_only":false}'
		else
			state_json='{"count":1,"sole":"other-runner","queued_only":true}'
		fi
		tmp_dir="$(mktemp -d)"
		mock_path="$(create_claim_orphan_mock_gh "$tmp_dir")"
		exit_code=0
		output=$(PATH="${mock_path}:$PATH" \
			MOCK_GH_STATE_DIR="$tmp_dir" \
			MOCK_CLAIM_CREATED_AT="$claim_created_at" \
			MOCK_ISSUE_STATE_JSON="$state_json" \
			AIDEVOPS_DEVICE_ID=orphan-device \
			DISPATCH_CLAIM_MAX_AGE=600 \
			DISPATCH_CLAIM_ORPHAN_GRACE=120 \
			"$CLAIM_HELPER" check 42 owner/repo 2>&1) || exit_code=$?
		if [[ ! -f "${tmp_dir}/release_body.txt" && ! -f "${tmp_dir}/issue_edits.log" ]]; then
			print_result "stranded queued orphan recovery refuses ${case_label}" 0
		else
			print_result "stranded queued orphan recovery refuses ${case_label}" 1 \
				"exit=${exit_code} output=${output}"
		fi
		rm -rf "$tmp_dir"
	done
	return 0
}

#######################################
# Automatic release fails closed on uncertain ownership, expiry or live events.
#######################################
test_orphan_release_revalidation() {
	local scenario="" tmp_dir="" mock_path="" output="" status=0 expected=0 expiry="" device="" session="" event="" fail=""
	for scenario in missing zero malformed negative device session renewal ready launch refresh_failure; do
		tmp_dir=$(mktemp -d)
		mock_path=$(create_claim_orphan_mock_gh "$tmp_dir")
		expiry=$(date +%s)
		expiry=$((expiry - 120))
		device=orphan-device session=issue-42 event="" fail=false expected=0
		case "$scenario" in
		missing) expiry=missing ;;
		zero) expiry=0 ;;
		malformed) expiry=invalid ;;
		negative) expiry=-1 ;;
		device) device=another-device expected=1 ;;
		session) session=another-session expected=1 ;;
		renewal) event="DISPATCH_LEASE phase=prelaunch lease_token=claim-only device=orphan-device session=issue-42 expires_at=4102444800" ;;
		ready) event="DISPATCH_LEASE phase=ready lease_token=claim-only device=orphan-device session=issue-42 expires_at=4102444800" ;;
		launch) event="Dispatching worker lease_token=claim-only device=orphan-device session=issue-42 claim_id=999"; expected=1 ;;
		refresh_failure) fail=true expected=2 ;;
		esac
		status=0
		output=$(PATH="${mock_path}:$PATH" MOCK_GH_STATE_DIR="$tmp_dir" \
			MOCK_CLAIM_CREATED_AT="$(iso_seconds_ago 300)" MOCK_CLAIM_EXPIRY="$expiry" \
			MOCK_CLAIM_DEVICE="$device" MOCK_CLAIM_SESSION="$session" MOCK_NEW_EVENT="$event" MOCK_REFRESH_FAIL="$fail" \
			AIDEVOPS_DEVICE_ID=orphan-device AIDEVOPS_PR_CHECKPOINT_SESSION=issue-42 \
			DISPATCH_CLAIM_MAX_AGE=600 DISPATCH_CLAIM_ORPHAN_GRACE=120 \
			"$CLAIM_HELPER" check 42 owner/repo 2>&1) || status=$?
		if [[ "$status" -eq "$expected" && ! -f "${tmp_dir}/release_body.txt" ]] &&
			{ [[ "$expected" -ne 0 ]] || [[ "$output" == *ACTIVE_CLAIM* ]]; }; then
			print_result "orphan release is suppressed on $scenario" 0
		else
			print_result "orphan release is suppressed on $scenario" 1 "status=$status expected=$expected output=$output"
		fi
		rm -rf "$tmp_dir"
	done
	# Retaining an uncertain orphan in consensus must not let transition revive
	# an already expired claim while assignment prevents automatic release.
	tmp_dir=$(mktemp -d)
	mock_path=$(create_claim_orphan_mock_gh "$tmp_dir")
	status=0
	output=$(PATH="${mock_path}:$PATH" MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_CLAIM_CREATED_AT="$(iso_seconds_ago 300)" MOCK_ASSIGNEE_COUNT=1 \
		AIDEVOPS_DEVICE_ID=orphan-device DISPATCH_CLAIM_MAX_AGE=600 \
		"$CLAIM_HELPER" transition ready 42 owner/repo claim-only issue-42 600 2>&1) || status=$?
	if [[ "$status" -eq 1 && "$output" == *reason=lease_unmatched* && ! -f "${tmp_dir}/release_body.txt" ]]; then
		print_result "retained expired orphan cannot authorize a lease transition" 0
	else
		print_result "retained expired orphan cannot authorize a lease transition" 1 "status=$status output=$output"
	fi
	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test: lease consumption uses authenticated exact-generation evidence only.
#######################################
test_lease_parser_binds_authenticated_generations() {
	local claims_json='[{"id":10,"body":"DISPATCH_CLAIM nonce=nonce-a runner=runner-a ts=2026-09-05T00:00:00Z lease_token=lease-a device=device-a session=issue-42 expires_at=1788567060","created_at":"2026-09-05T00:00:00Z","user":{"login":"runner-a"},"author_association":"MEMBER"},{"id":20,"body":"DISPATCH_CLAIM nonce=nonce-b runner=runner-a ts=2026-09-05T00:00:00Z lease_token=lease-b device=device-a session=issue-42 expires_at=1788567060","created_at":"2026-09-05T00:00:00Z","user":{"login":"runner-a"},"author_association":"MEMBER"}]'
	local comments_json='[{"id":10,"body":"DISPATCH_CLAIM nonce=nonce-a runner=runner-a ts=2026-09-05T00:00:00Z lease_token=lease-a device=device-a session=issue-42 expires_at=1788567060","created_at":"2026-09-05T00:00:00Z","user":{"login":"runner-a"},"author_association":"MEMBER"},{"id":11,"body":"DISPATCH_LEASE phase=terminal lease_token=lease-a device=device-a session=issue-42 expires_at=0","created_at":"2026-09-05T00:00:00Z","user":{"login":"runner-a"},"author_association":"NONE"},{"id":12,"body":"DISPATCH_LEASE phase=terminal lease_token=lease-a device=device-other session=issue-42 expires_at=0","created_at":"2026-09-05T00:00:00Z","user":{"login":"runner-a"},"author_association":"MEMBER"},{"id":15,"body":"CLAIM_RELEASED runner=runner-a claim_id=10 nonce=nonce-a","created_at":"2026-09-05T00:00:00Z","user":{"login":"runner-a"},"author_association":"MEMBER"},{"id":20,"body":"DISPATCH_CLAIM nonce=nonce-b runner=runner-a ts=2026-09-05T00:00:00Z lease_token=lease-b device=device-a session=issue-42 expires_at=1788567060","created_at":"2026-09-05T00:00:00Z","user":{"login":"runner-a"},"author_association":"MEMBER"}]'
	local parsed=""
	parsed=$(parse_lease_claims "$claims_json" "$comments_json" 1788566460) || parsed=""
	if printf '%s' "$parsed" | jq -e 'length == 1 and .[0].id == 20 and .[0].lease_phase == "prelaunch"' >/dev/null 2>&1; then
		print_result "lease parser rejects untrusted and mismatched transitions" 0
		print_result "exact release retires only its same-device equal-second generation" 0
	else
		print_result "lease parser rejects untrusted and mismatched transitions" 1 "parsed=${parsed:-none}"
		print_result "exact release retires only its same-device equal-second generation" 1 "parsed=${parsed:-none}"
	fi

	comments_json='[{"id":10,"body":"DISPATCH_CLAIM nonce=nonce-a runner=runner-a ts=2026-09-05T00:00:00Z lease_token=lease-a device=device-a session=issue-42 expires_at=1788567060","created_at":"2026-09-05T00:00:00Z","user":{"login":"runner-a"},"author_association":"MEMBER"},{"id":15,"body":"CLAIM_RELEASED runner=runner-a claim_id=10 nonce=nonce-a","created_at":"2026-09-05T00:00:00Z","user":{"login":"runner-a"},"author_association":"MEMBER"},{"id":20,"body":"DISPATCH_CLAIM nonce=nonce-b runner=runner-a ts=2026-09-05T00:00:00Z lease_token=lease-b device=device-a session=issue-42 expires_at=1788567060","created_at":"2026-09-05T00:00:00Z","user":{"login":"runner-a"},"author_association":"MEMBER"},{"id":21,"body":"CLAIM_RELEASED runner=runner-a claim_id=20 nonce=nonce-b","created_at":"2026-09-05T00:00:01Z","user":{"login":"runner-a"},"author_association":"MEMBER"}]'
	parsed=$(parse_lease_claims "$claims_json" "$comments_json" 1788566460) || parsed=""
	if [[ "$parsed" == "[]" ]]; then
		print_result "bound release retires its exact new generation" 0
	else
		print_result "bound release retires its exact new generation" 1 "parsed=${parsed:-none}"
	fi

	local legacy_claim='[{"id":10,"body":"DISPATCH_CLAIM nonce=legacy runner=runner-a ts=2026-09-05T00:00:00Z","created_at":"2026-09-05T00:00:00Z","user":{"login":"runner-a"},"author_association":"MEMBER"}]'
	local legacy_release='[{"id":11,"body":"CLAIM_RELEASED runner=runner-a claim_id=10 nonce=legacy","created_at":"2026-09-05T00:00:00Z","user":{"login":"runner-a"},"author_association":"MEMBER"}]'
	parsed=$(parse_lease_claims "$legacy_claim" "$legacy_release" 1788566460) || parsed=""
	if [[ "$parsed" == "[]" ]]; then
		print_result "exact legacy release works without a lease expiry field" 0
	else
		print_result "exact legacy release works without a lease expiry field" 1 "parsed=${parsed:-none}"
	fi

	local invalid_claims=""
	invalid_claims=$(printf '%s' "$legacy_claim" | jq '[.[0] | .author_association="NONE"], [.[0] | del(.author_association)], [.[0] | .user.login="other-runner"]' | jq -sc 'add')
	parsed=$(parse_lease_claims "$invalid_claims" '[]' 1788566460) || parsed=""
	if [[ "$parsed" == "[]" ]]; then
		print_result "untrusted missing-association and mismatched claims are rejected" 0
	else
		print_result "untrusted missing-association and mismatched claims are rejected" 1 "parsed=${parsed:-none}"
	fi
	return 0
}

#######################################
# Test: stale same-runner oldest claim is cleaned up and rejected (GH#15317)
#
# Previously this tested self-reclaim (CLAIM_RECLAIMED, exit 0). After
# GH#15317, same-runner stale claims are treated as lost to prevent
# dispatch loops. The stale claim and fresh claim are both deleted.
#######################################
test_claim_rejects_stale_same_runner_claim() {
	local tmp_dir
	tmp_dir="$(mktemp -d)"
	local mock_path
	mock_path="$(create_mock_gh "$tmp_dir")"

	local old_created_at new_created_at output exit_code
	old_created_at="$(iso_seconds_ago 45)"
	new_created_at="$(iso_seconds_ago 1)"

	set +e
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_OLD_CLAIM_CREATED_AT="$old_created_at" \
		MOCK_NEW_CLAIM_CREATED_AT="$new_created_at" \
		MOCK_OLD_CLAIM_RUNNER="marcusquinn" \
		DISPATCH_CLAIM_WINDOW=0 \
		DISPATCH_CLAIM_SELF_RECLAIM_AGE=30 \
		"$CLAIM_HELPER" claim 42 owner/repo marcusquinn 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 1 ]]; then
		print_result "stale same-runner claim exits 1 (rejected)" 0
	else
		print_result "stale same-runner claim exits 1 (rejected)" 1 "got exit $exit_code output: $output"
	fi

	if grep -q "CLAIM_STALE_SELF:" <<<"$output"; then
		print_result "stale same-runner claim emits CLAIM_STALE_SELF" 0
	else
		print_result "stale same-runner claim emits CLAIM_STALE_SELF" 1 "output: $output"
	fi

	# Keep only the winning/oldest claim; the fresh losing claim is noise.
	if [[ -f "${tmp_dir}/delete_ids.log" ]] && grep -qx '999' "${tmp_dir}/delete_ids.log"; then
		print_result "stale self-claim removes fresh losing comment" 0
	else
		local delete_log=""
		if [[ -f "${tmp_dir}/delete_ids.log" ]]; then
			delete_log=$(<"${tmp_dir}/delete_ids.log")
		fi
		print_result "stale self-claim removes fresh losing comment" 1 "deleted: ${delete_log:-none}"
	fi

	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test: fresh same-runner oldest claim is also rejected (GH#15317)
#
# After GH#15317, ALL same-runner duplicate claims (fresh or stale)
# are rejected with CLAIM_STALE_SELF. Both the stale and fresh claims
# are deleted. This prevents dispatch loops where the same runner
# keeps reclaiming its own stale claims.
#######################################
test_claim_rejects_fresh_same_runner_claim() {
	local tmp_dir
	tmp_dir="$(mktemp -d)"
	local mock_path
	mock_path="$(create_mock_gh "$tmp_dir")"

	local old_created_at new_created_at output exit_code
	old_created_at="$(iso_seconds_ago 10)"
	new_created_at="$(iso_seconds_ago 1)"

	set +e
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_OLD_CLAIM_CREATED_AT="$old_created_at" \
		MOCK_NEW_CLAIM_CREATED_AT="$new_created_at" \
		MOCK_OLD_CLAIM_RUNNER="marcusquinn" \
		DISPATCH_CLAIM_WINDOW=0 \
		DISPATCH_CLAIM_SELF_RECLAIM_AGE=30 \
		"$CLAIM_HELPER" claim 42 owner/repo marcusquinn 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 1 ]]; then
		print_result "fresh same-runner claim exits 1 (rejected)" 0
	else
		print_result "fresh same-runner claim exits 1 (rejected)" 1 "got exit $exit_code output: $output"
	fi

	if grep -q "CLAIM_STALE_SELF:" <<<"$output"; then
		print_result "fresh same-runner claim emits CLAIM_STALE_SELF" 0
	else
		print_result "fresh same-runner claim emits CLAIM_STALE_SELF" 1 "output: $output"
	fi

	if [[ -f "${tmp_dir}/delete_ids.log" ]] && grep -qx '999' "${tmp_dir}/delete_ids.log"; then
		print_result "fresh same-runner removes duplicate losing comment" 0
	else
		local delete_log=""
		if [[ -f "${tmp_dir}/delete_ids.log" ]]; then
			delete_log=$(<"${tmp_dir}/delete_ids.log")
		fi
		print_result "fresh same-runner removes duplicate losing comment" 1 "deleted: ${delete_log:-none}"
	fi
	return 0
}

test_claim_allows_same_login_on_different_device_after_expiry_protocol() {
	local tmp_dir mock_path old_created_at new_created_at output exit_code
	tmp_dir=$(mktemp -d)
	mock_path=$(create_mock_gh "$tmp_dir")
	old_created_at="$(iso_seconds_ago 10)"
	new_created_at="$(iso_seconds_ago 1)"
	set +e
	output=$(PATH="${mock_path}:$PATH" MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_OLD_CLAIM_CREATED_AT="$old_created_at" MOCK_NEW_CLAIM_CREATED_AT="$new_created_at" \
		MOCK_OLD_CLAIM_RUNNER="shared-login" MOCK_OLD_CLAIM_DEVICE="device-b" \
		AIDEVOPS_DEVICE_ID="device-a" DISPATCH_CLAIM_WINDOW=0 \
		"$CLAIM_HELPER" claim 42 owner/repo shared-login 2>&1)
	exit_code=$?
	set -e
	if [[ "$exit_code" -eq 1 && "$output" != *"CLAIM_STALE_SELF"* ]]; then
		print_result "same-login different devices are distinguished" 0
	else
		print_result "same-login different devices are distinguished" 1 "exit=${exit_code} output=${output}"
	fi
	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test: long issue threads still see active claims beyond the first REST page.
#######################################
test_claim_reads_paginated_comment_tail() {
	local tmp_dir
	tmp_dir="$(mktemp -d)"
	local mock_path
	mock_path="$(create_paginated_mock_gh "$tmp_dir")"

	local old_created_at new_created_at output exit_code
	old_created_at="$(iso_seconds_ago 10)"
	new_created_at="$(iso_seconds_ago 1)"

	set +e
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_OLD_CLAIM_CREATED_AT="$old_created_at" \
		MOCK_NEW_CLAIM_CREATED_AT="$new_created_at" \
		DISPATCH_CLAIM_WINDOW=0 \
		DISPATCH_CLAIM_MAX_AGE=300 \
		"$CLAIM_HELPER" claim 42 owner/repo mockrunner 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 1 ]]; then
		print_result "paginated comments find prior same-runner claim" 0
	else
		print_result "paginated comments find prior same-runner claim" 1 "got exit $exit_code output: $output"
	fi

	if grep -q "CLAIM_STALE_SELF:" <<<"$output"; then
		print_result "paginated prior claim emits CLAIM_STALE_SELF" 0
	else
		print_result "paginated prior claim emits CLAIM_STALE_SELF" 1 "output: $output"
	fi

	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test: claim marker detection is literal and case-insensitive.
#######################################
test_claim_reads_lowercase_paginated_claim_marker() {
	local tmp_dir
	tmp_dir="$(mktemp -d)"
	local mock_path
	mock_path="$(create_paginated_mock_gh "$tmp_dir")"

	local old_created_at new_created_at output exit_code
	old_created_at="$(iso_seconds_ago 10)"
	new_created_at="$(iso_seconds_ago 1)"

	set +e
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_OLD_CLAIM_CREATED_AT="$old_created_at" \
		MOCK_NEW_CLAIM_CREATED_AT="$new_created_at" \
		MOCK_OLD_CLAIM_MARKER="dispatch_claim" \
		DISPATCH_CLAIM_WINDOW=0 \
		DISPATCH_CLAIM_MAX_AGE=300 \
		"$CLAIM_HELPER" claim 42 owner/repo mockrunner 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 1 ]]; then
		print_result "lowercase paginated claim marker is detected" 0
	else
		print_result "lowercase paginated claim marker is detected" 1 "got exit $exit_code output: $output"
	fi

	if grep -q "CLAIM_STALE_SELF:" <<<"$output"; then
		print_result "lowercase claim marker remains authoritative" 0
	else
		print_result "lowercase claim marker remains authoritative" 1 "output: $output"
	fi

	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test: override filters are peer-only and preserve this runner's own claim.
#######################################
test_claim_ignore_filter_preserves_self_claim() {
	local tmp_dir
	tmp_dir="$(mktemp -d)"
	local mock_path
	mock_path="$(create_mock_gh "$tmp_dir")"

	local old_created_at new_created_at output exit_code
	old_created_at="$(iso_seconds_ago 10)"
	new_created_at="$(iso_seconds_ago 1)"

	set +e
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_OLD_CLAIM_CREATED_AT="$old_created_at" \
		MOCK_NEW_CLAIM_CREATED_AT="$new_created_at" \
		MOCK_OLD_CLAIM_RUNNER="mockrunner" \
		DISPATCH_CLAIM_WINDOW=0 \
		DISPATCH_CLAIM_MAX_AGE=300 \
		DISPATCH_CLAIM_IGNORE_RUNNERS="mockrunner" \
		"$CLAIM_HELPER" claim 42 owner/repo mockrunner 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 1 ]]; then
		print_result "legacy ignore filter preserves self claim" 0
	else
		print_result "legacy ignore filter preserves self claim" 1 "got exit $exit_code output: $output"
	fi

	if grep -q "CLAIM_STALE_SELF:" <<<"$output"; then
		print_result "self-preserved ignored claim remains authoritative" 0
	else
		print_result "self-preserved ignored claim remains authoritative" 1 "output: $output"
	fi

	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test: structured dispatch overrides are peer-only for this runner's claim.
#######################################
test_claim_structured_override_preserves_self_claim() {
	local tmp_dir
	tmp_dir="$(mktemp -d)"
	local mock_path
	mock_path="$(create_mock_gh "$tmp_dir")"

	local old_created_at new_created_at output exit_code
	old_created_at="$(iso_seconds_ago 10)"
	new_created_at="$(iso_seconds_ago 1)"

	set +e
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_OLD_CLAIM_CREATED_AT="$old_created_at" \
		MOCK_NEW_CLAIM_CREATED_AT="$new_created_at" \
		MOCK_OLD_CLAIM_RUNNER="mockrunner" \
		DISPATCH_CLAIM_WINDOW=0 \
		DISPATCH_CLAIM_MAX_AGE=300 \
		DISPATCH_OVERRIDE_MOCKRUNNER="ignore" \
		"$CLAIM_HELPER" claim 42 owner/repo mockrunner 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 1 ]]; then
		print_result "structured override preserves self claim" 0
	else
		print_result "structured override preserves self claim" 1 "got exit $exit_code output: $output"
	fi

	if grep -q "CLAIM_STALE_SELF:" <<<"$output"; then
		print_result "self-preserved structured claim remains authoritative" 0
	else
		print_result "self-preserved structured claim remains authoritative" 1 "output: $output"
	fi

	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test: stale worker takeover claims are annotated (GH#22356)
#######################################
test_claim_marks_stale_worker_takeover() {
	local tmp_dir
	tmp_dir="$(mktemp -d)"
	local mock_path
	mock_path="$(create_stale_worker_mock_gh "$tmp_dir")"

	local dispatch_created_at claim_created_at output exit_code
	dispatch_created_at="$(iso_seconds_ago 120)"
	claim_created_at="$(iso_seconds_ago 1)"

	set +e
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_DISPATCH_CREATED_AT="$dispatch_created_at" \
		MOCK_CLAIM_CREATED_AT="$claim_created_at" \
		DISPATCH_CLAIM_WINDOW=0 \
		DISPATCH_CLAIM_MAX_AGE=300 \
		DISPATCH_ACTIVE_WORKER_MAX_AGE=60 \
		OPENCODE_VERSION=1.14.33 \
		"$CLAIM_HELPER" claim 42 owner/repo mockrunner 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 0 ]]; then
		print_result "stale worker takeover claim exits 0" 0
	else
		print_result "stale worker takeover claim exits 0" 1 "got exit $exit_code output: $output"
	fi

	local post_body=""
	if [[ -f "${tmp_dir}/post_body.txt" ]]; then
		post_body=$(<"${tmp_dir}/post_body.txt")
	fi
	if grep -q 'reason=stale_worker_takeover' <<<"$post_body"; then
		print_result "stale worker takeover claim includes reason" 0
	else
		print_result "stale worker takeover claim includes reason" 1 "body: ${post_body:-none}"
	fi
	if grep -q 'version=[0-9][0-9.]*' <<<"$post_body"; then
		print_result "claim includes aidevops version" 0
	else
		print_result "claim includes aidevops version" 1 "body: ${post_body:-none}"
	fi
	if grep -q 'opencode_version=1.14.33' <<<"$post_body"; then
		print_result "claim includes OpenCode version" 0
	else
		print_result "claim includes OpenCode version" 1 "body: ${post_body:-none}"
	fi

	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test: stale takeover detection scans every paginated issue-comment page.
#######################################
test_claim_marks_paginated_stale_worker_takeover() {
	local tmp_dir
	tmp_dir="$(mktemp -d)"
	local mock_path
	mock_path="$(create_stale_worker_mock_gh "$tmp_dir")"

	local dispatch_created_at claim_created_at output exit_code
	dispatch_created_at="$(iso_seconds_ago 120)"
	claim_created_at="$(iso_seconds_ago 1)"

	set +e
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_DISPATCH_CREATED_AT="$dispatch_created_at" \
		MOCK_CLAIM_CREATED_AT="$claim_created_at" \
		MOCK_PAGINATED_COMMENTS=true \
		DISPATCH_CLAIM_WINDOW=0 \
		DISPATCH_CLAIM_MAX_AGE=300 \
		DISPATCH_ACTIVE_WORKER_MAX_AGE=60 \
		"$CLAIM_HELPER" claim 42 owner/repo mockrunner 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 0 ]]; then
		print_result "paginated stale worker takeover claim exits 0" 0
	else
		print_result "paginated stale worker takeover claim exits 0" 1 "got exit $exit_code output: $output"
	fi

	local post_body=""
	if [[ -f "${tmp_dir}/post_body.txt" ]]; then
		post_body=$(<"${tmp_dir}/post_body.txt")
	fi
	if grep -q 'reason=stale_worker_takeover' <<<"$post_body"; then
		print_result "paginated stale worker takeover includes reason" 0
	else
		print_result "paginated stale worker takeover includes reason" 1 "body: ${post_body:-none}"
	fi

	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test: terminal worker comments suppress stale takeover annotation (GH#22356)
#######################################
test_claim_skips_takeover_reason_after_terminal() {
	local paginated_comments="${1:-false}"
	local tmp_dir
	tmp_dir="$(mktemp -d)"
	local mock_path
	mock_path="$(create_stale_worker_mock_gh "$tmp_dir" "<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
CLAIM_RELEASED reason=worker_complete
<!-- ops:end -->")"

	local dispatch_created_at terminal_created_at claim_created_at output exit_code
	dispatch_created_at="$(iso_seconds_ago 120)"
	terminal_created_at="$(iso_seconds_ago 30)"
	claim_created_at="$(iso_seconds_ago 1)"

	set +e
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_DISPATCH_CREATED_AT="$dispatch_created_at" \
		MOCK_TERMINAL_CREATED_AT="$terminal_created_at" \
		MOCK_TERMINAL_BODY="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
CLAIM_RELEASED reason=worker_complete
<!-- ops:end -->" \
		MOCK_CLAIM_CREATED_AT="$claim_created_at" \
		MOCK_PAGINATED_COMMENTS="$paginated_comments" \
		DISPATCH_CLAIM_WINDOW=0 \
		DISPATCH_CLAIM_MAX_AGE=300 \
		DISPATCH_ACTIVE_WORKER_MAX_AGE=60 \
		"$CLAIM_HELPER" claim 42 owner/repo mockrunner 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 0 ]]; then
		print_result "terminal worker claim exits 0" 0
	else
		print_result "terminal worker claim exits 0" 1 "got exit $exit_code output: $output"
	fi

	local post_body=""
	if [[ -f "${tmp_dir}/post_body.txt" ]]; then
		post_body=$(<"${tmp_dir}/post_body.txt")
	fi
	if grep -q 'reason=stale_worker_takeover' <<<"$post_body"; then
		print_result "terminal worker claim omits takeover reason" 1 "body: $post_body"
	else
		print_result "terminal worker claim omits takeover reason" 0
	fi

	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Test: terminal worker marker matching is case-insensitive.
#######################################
test_claim_skips_takeover_reason_after_lowercase_terminal() {
	local tmp_dir
	tmp_dir="$(mktemp -d)"
	local mock_path
	mock_path="$(create_stale_worker_mock_gh "$tmp_dir" "<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
claim_released reason=worker_complete
<!-- ops:end -->")"

	local dispatch_created_at terminal_created_at claim_created_at output exit_code
	dispatch_created_at="$(iso_seconds_ago 120)"
	terminal_created_at="$(iso_seconds_ago 30)"
	claim_created_at="$(iso_seconds_ago 1)"

	set +e
	output=$(PATH="${mock_path}:$PATH" \
		MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_DISPATCH_CREATED_AT="$dispatch_created_at" \
		MOCK_TERMINAL_CREATED_AT="$terminal_created_at" \
		MOCK_TERMINAL_BODY="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
claim_released reason=worker_complete
<!-- ops:end -->" \
		MOCK_CLAIM_CREATED_AT="$claim_created_at" \
		DISPATCH_CLAIM_WINDOW=0 \
		DISPATCH_CLAIM_MAX_AGE=300 \
		DISPATCH_ACTIVE_WORKER_MAX_AGE=60 \
		"$CLAIM_HELPER" claim 42 owner/repo mockrunner 2>&1)
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 0 ]]; then
		print_result "lowercase terminal worker claim exits 0" 0
	else
		print_result "lowercase terminal worker claim exits 0" 1 "got exit $exit_code output: $output"
	fi

	local post_body=""
	if [[ -f "${tmp_dir}/post_body.txt" ]]; then
		post_body=$(<"${tmp_dir}/post_body.txt")
	fi
	if grep -q 'reason=stale_worker_takeover' <<<"$post_body"; then
		print_result "lowercase terminal marker omits takeover reason" 1 "body: $post_body"
	else
		print_result "lowercase terminal marker omits takeover reason" 0
	fi

	rm -rf "$tmp_dir"
	return 0
}

#######################################
# Main
#######################################
test_check_and_claim_ceremony() {
	local tmp_dir="" mock_path="" old_created_at="" new_created_at="" output="" rc=0
	tmp_dir=$(mktemp -d)
	mock_path=$(create_mock_gh "$tmp_dir")
	old_created_at=$(iso_seconds_ago 600)
	new_created_at=$(iso_seconds_ago 1)
	output=$(PATH="${mock_path}:$PATH" MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_OLD_CLAIM_CREATED_AT="$old_created_at" MOCK_NEW_CLAIM_CREATED_AT="$new_created_at" \
		MOCK_OLD_CLAIM_RUNNER=other-runner DISPATCH_CLAIM_WINDOW=0 DISPATCH_CLAIM_MAX_AGE=300 \
		AIDEVOPS_DISPATCH_CLAIM_CALL_LOG="${tmp_dir}/timing.log" \
		"$CLAIM_HELPER" check-and-claim 42 owner/repo mockrunner 2>&1) || rc=$?
	if [[ "$rc" == 0 && "$output" == *CLAIM_WON* ]] &&
		[[ $(grep -c 'stage=startup ' "${tmp_dir}/timing.log") == 1 ]] &&
		grep -q 'stage=claim_precheck ' "${tmp_dir}/timing.log" &&
		grep -q 'stage=consensus_window ' "${tmp_dir}/timing.log"; then
		print_result "combined ceremony wins with one startup and attributed stages" 0
	else
		print_result "combined ceremony wins with one startup and attributed stages" 1 "$output"
	fi
	# A second attempt sees the just-posted active lease and must not POST again.
	rc=0
	output=$(PATH="${mock_path}:$PATH" MOCK_GH_STATE_DIR="$tmp_dir" \
		MOCK_OLD_CLAIM_CREATED_AT="$old_created_at" MOCK_NEW_CLAIM_CREATED_AT="$new_created_at" \
		MOCK_OLD_CLAIM_RUNNER=other-runner DISPATCH_CLAIM_WINDOW=0 DISPATCH_CLAIM_MAX_AGE=300 \
		"$CLAIM_HELPER" check-and-claim 42 owner/repo mockrunner 2>&1) || rc=$?
	if [[ "$rc" == 1 && "$output" == *ACTIVE_CLAIM* && $(<"${tmp_dir}/post_attempts.txt") == 1 ]]; then
		print_result "combined ceremony rejects active lease without another POST" 0
	else
		print_result "combined ceremony rejects active lease without another POST" 1 "$output"
	fi
	rm -rf "$tmp_dir"
	return 0
}

main() {
	echo "=== dispatch-claim-helper.sh tests (t1686) ==="
	echo ""

	test_help_exits_zero
	test_check_and_claim_ceremony
	test_claim_winner_persisted_expiry
	test_claim_handoff_lease_after_slow_consensus
	test_claim_publishes_win_only_after_handoff
	test_claim_missing_args
	test_claim_non_numeric_issue
	test_check_missing_args
	test_unknown_command
	test_dedup_claim_routing
	test_claim_revoked_after_consensus_takeover
	test_claim_fence_blocks_before_post
	test_worker_runtime_ownership_verification
	test_pr_repair_target_verification
	test_pr_checkpoint_target_verification
	test_env_var_defaults
	test_check_releases_claim_only_orphan
	test_sweep_checkpoint_orphan
	test_checkpoint_sweep_rotation
	test_checkpoint_sweep_cycle_and_refs
	test_checkpoint_consensus_failure_recovers
	test_checkpoint_sweep_cli
	test_check_preserves_fresh_claim_only_marker
	test_check_releases_claim_with_uncorrelated_launch_text
	test_check_releases_stranded_queued_prelaunch_orphan
	test_orphan_release_revalidation
	test_lease_parser_binds_authenticated_generations
	test_claim_rejects_stale_same_runner_claim
	test_claim_rejects_fresh_same_runner_claim
	test_claim_allows_same_login_on_different_device_after_expiry_protocol
	test_claim_reads_paginated_comment_tail
	test_claim_reads_lowercase_paginated_claim_marker
	test_claim_ignore_filter_preserves_self_claim
	test_claim_structured_override_preserves_self_claim
	test_claim_retries_transient_post_failure
	test_claim_rereads_until_own_claim_visible
	test_claim_post_error_fallback_avoids_tmp
	test_claim_marks_stale_worker_takeover
	test_claim_marks_paginated_stale_worker_takeover
	test_claim_marks_stale_worker_takeover_for_ops_wrapped_dispatch_comment
	test_claim_skips_takeover_reason_after_terminal
	test_claim_skips_takeover_reason_after_terminal true
	test_claim_skips_takeover_reason_after_lowercase_terminal

	echo ""
	echo "Results: ${TESTS_RUN} tests, ${TESTS_FAILED} failed"

	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
