#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# aidevops:suite-timeout=900

set -euo pipefail

TEST_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="$(cd "${TEST_SCRIPT_DIR}/.." && pwd)/pr-checkpoint-continuation-helper.sh"
TEST_ROOT="$(mktemp -d)"
TESTS_RUN=0
TESTS_FAILED=0
trap 'rm -rf "$TEST_ROOT"' EXIT

export HOME="${TEST_ROOT}/home"
export AIDEVOPS_PR_CHECKPOINT_CONTINUATION_STATE_DIR="${TEST_ROOT}/state"
# The stub gh binary switches logins dynamically via STUB_AUTH_LOGIN without
# rotating real GH_TOKEN/hosts.yml credentials, so disable the file cache here.
export DISPATCH_CLAIM_RUNNER_IDENTITY_TTL=0
mkdir -p "${HOME}" "${TEST_ROOT}/bin" "${TEST_ROOT}/repo" "$AIDEVOPS_PR_CHECKPOINT_CONTINUATION_STATE_DIR"

print_result() {
	local name="$1"
	local passed="$2"
	local detail="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$passed" -eq 0 ]]; then
		printf 'PASS %s\n' "$name"
		return 0
	fi
	printf 'FAIL %s%s\n' "$name" "${detail:+ — $detail}"
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

cat >"${TEST_ROOT}/bin/gh" <<'GH_STUB'
#!/usr/bin/env bash
if [[ "$1" == "pr" && "$2" == "view" ]]; then
	[[ "${STUB_METADATA_FAILURE:-}" != pr || "${7:-}" == author ]] || exit 1
	printf '%s\n' "${STUB_PR_JSON:-}"
	exit 0
fi
if [[ "$1 $2 $3 $4" == "api --paginate --slurp repos/owner/repo/pulls/42/commits?per_page=100" ]]; then
	[[ "${STUB_METADATA_FAILURE:-}" != commits ]] || exit 1
	# GH#38185: mirror real gh, which rejects --slurp with --jq/--template.
	for arg in "$@"; do
		if [[ "$arg" == --jq* || "$arg" == --template* ]]; then
			printf 'the `--slurp` option is not supported with `--jq` or `--template`\n' >&2
			exit 1
		fi
	done
	printf '%s\n' "${STUB_COMMITS_JSON:-[]}"
	exit 0
fi
if [[ "$1" == "api" && "$2" == repos/owner/repo/commits/* ]]; then
	[[ "${STUB_METADATA_FAILURE:-}" != head_commit && -n "${STUB_HEAD_COMMIT_DATE:-}" ]] || exit 1
	if [[ "${3:-}" == "--jq" ]]; then
		jq -n --arg d "${STUB_HEAD_COMMIT_DATE}" '{commit:{committer:{date:$d}}}' | jq -r "$4"
		exit $?
	fi
	jq -n --arg d "${STUB_HEAD_COMMIT_DATE}" '{commit:{committer:{date:$d}}}'
	exit 0
fi
if [[ "$1" == "api" && "$2" == "repos/owner/repo/issues/42/comments?per_page=100" ]]; then
	[[ "${STUB_METADATA_FAILURE:-}" != pr_comments ]] || exit 1
	printf '%s\n' "${STUB_PR_COMMENTS_JSON:-[]}"
	exit 0
fi
if [[ "$1" == "api" && "$2" == "repos/owner/repo/issues/123" ]]; then
	[[ "${STUB_METADATA_FAILURE:-}" != issue ]] || exit 1
	if [[ "${3:-}" == "--jq" ]]; then
		printf '%s\n' "${STUB_ISSUE_JSON:-}" | jq -r "$4"
		exit $?
	fi
	printf '%s\n' "${STUB_ISSUE_JSON:-}"
	exit 0
fi
if [[ "$1" == "api" && "$2" == "repos/owner/repo/issues/123/comments?per_page=100" ]]; then
	[[ "${STUB_METADATA_FAILURE:-}" != comments ]] || exit 1
	if [[ -n "${STUB_CLAIM_FILE:-}" ]]; then
		own='[]'
		if [[ -r "${STUB_CLAIM_FILE}.base" && "$(<"${STUB_CLAIM_FILE}.base")" == "${STUB_COMMENTS_JSON:-[]}" ]]; then
			own="$(<"$STUB_CLAIM_FILE")"
		fi
		jq -nc --argjson base "${STUB_COMMENTS_JSON:-[]}" --argjson own "$own" '
			[($base | flatten) + $own | map(.node_id //= ("fixture-" + (.id | tostring)))]'
		exit $?
	fi
	printf '%s\n' "${STUB_COMMENTS_JSON:-[]}"
	exit 0
fi
if [[ -n "${STUB_CLAIM_FILE:-}" ]]; then
	if [[ "$1 $2" == "api user" ]]; then
		printf '%s\n' "$STUB_AUTH_LOGIN"
		exit 0
	fi
	if [[ "$1 $2" == "api graphql" ]]; then
		for arg in "$@"; do
			[[ "$arg" != ids\[\]=* ]] || printf '%s\n' "${arg#ids\[\]=}"
		done | jq -Rsc '{data:{nodes:(split("\n") | map(select(length > 0) | {id:.,lastEditedAt:null}))}}'
		exit 0
	fi
	if [[ "$1" == api && "$2" == repos/owner/repo/collaborators/*/permission ]]; then
		printf 'write\n'
		exit 0
	fi
	if [[ "$1 $2 $3 $4" == "api repos/owner/repo/issues/123/comments --method POST" &&
		( "$6" == body=DISPATCH_* || "$6" == *$'\n'DISPATCH_* ) ]]; then
		if [[ ! -r "${STUB_CLAIM_FILE}.base" || "$(<"${STUB_CLAIM_FILE}.base")" != "${STUB_COMMENTS_JSON:-[]}" ]]; then
			printf '[]' >"$STUB_CLAIM_FILE"
			printf '%s' "${STUB_COMMENTS_JSON:-[]}" >"${STUB_CLAIM_FILE}.base"
		fi
		jq --arg body "${6#body=}" --arg actor "$STUB_AUTH_LOGIN" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
			((map(.id) + [1000000]) | max + 1) as $id |
			. + [{id:$id,node_id:("fixture-" + ($id | tostring)),body:$body,user:{login:$actor},
			author_association:"MEMBER",created_at:$now}]' "$STUB_CLAIM_FILE" >"${STUB_CLAIM_FILE}.next"
		mv "${STUB_CLAIM_FILE}.next" "$STUB_CLAIM_FILE"
		# Claims request .id; lease transitions verify the same POST's .created_at.
		jq 'last' "$STUB_CLAIM_FILE" | jq -r "${8:-.id}"
		exit 0
	fi
fi
if [[ "$1" == "api" && "$2" == "repos/owner/repo/issues/123/comments" && "$3" == "--method" && "$4" == "POST" ]]; then
	[[ -n "${STUB_POST_DIR:-}" ]] || exit 1
	post_count=$(find "$STUB_POST_DIR" -type f | wc -l | tr -d ' ')
	printf '%s' "${6#body=}" >"${STUB_POST_DIR}/post-$((post_count + 1))"
	exit 0
fi
exit 1
GH_STUB
chmod +x "${TEST_ROOT}/bin/gh"
export PATH="${TEST_ROOT}/bin:${PATH}"
# GH#39936: model selection before a continuation claim; fixtures select by default.
cat >"${TEST_ROOT}/bin/headless-runtime-helper.sh" <<'SELECT_STUB'
#!/usr/bin/env bash
exit "${STUB_MODEL_SELECT_RC:-0}"
SELECT_STUB
chmod +x "${TEST_ROOT}/bin/headless-runtime-helper.sh"
export PCC_HEADLESS_RUNTIME_HELPER="${TEST_ROOT}/bin/headless-runtime-helper.sh"

# shellcheck source=../pr-checkpoint-continuation-helper.sh
source "$HELPER"
# GH#40722: the permission-hold guard reads live labels and event history, which
# this suite's fake gh does not serve (and which fails closed by design). The
# real guard is covered by test-permission-grant-verification.sh; fixtures pass
# it by default and STUB_PERMISSION_HOLD=1 exercises the refusal path.
_permission_hold_blocks_issue() {
	[[ "${STUB_PERMISSION_HOLD:-0}" == 1 ]] || return 1
	_DISPATCH_PERMISSION_VERIFY_RESULT="NO_APPROVAL"
	return 0
}
# Fixture comments carry fixed historical dates, so keep the attention re-arm
# window closed except in the tests that exercise it.
ATTENTION_REARM_CLOSED=3153600000
_PCC_ATTENTION_REARM_SECONDS="$ATTENTION_REARM_CLOSED"

valid_pr_json() {
	local body="${1:-Resolves #123}"
	local labels="${2:-}"
	local closing_refs="${3:-}"
	local author="${4:-worker-bot}"
	[[ -n "$labels" ]] || labels='[{"name":"origin:worker"}]'
	[[ -n "$closing_refs" ]] || closing_refs='[{"number":123,"repository":{"name":"repo","owner":{"login":"owner"}}}]'
	printf '{"number":42,"state":"OPEN","title":"Continue existing work","body":"%s","closingIssuesReferences":%s,"isDraft":true,"isCrossRepository":false,"labels":%s,"headRefName":"worker/issue-123","headRefOid":"1111111111111111111111111111111111111111","author":{"login":"%s"}}\n' \
		"$body" "$closing_refs" "$labels" "$author"
	return 0
}

valid_issue_json() {
	local labels="${1:-}"
	local assignee="${2:-worker-bot}"
	[[ -n "$labels" ]] || labels='[{"name":"status:in-review"}]'
	printf '{"number":123,"body":"Preserve checkpoint scope","state":"open","labels":%s,"assignees":[{"login":"%s"}]}\n' "$labels" "$assignee"
	return 0
}

valid_checkpoint_comments() {
	local runner="worker-bot"
	printf '[[{"id":10,"created_at":"2026-08-04T22:29:37Z","author_association":"COLLABORATOR","body":"CLAIM_RELEASED reason=worker_draft_checkpoint runner=%s ts=2026-08-04T22:29:36Z"}]]\n' "$runner"
	return 0
}

STUB_PR_JSON="$(valid_pr_json 'Resolves #123')"
STUB_ISSUE_JSON="$(valid_issue_json '[{"name":"status:in-review"}]')"
STUB_COMMENTS_JSON='[]'
export STUB_PR_JSON STUB_ISSUE_JSON STUB_COMMENTS_JSON

# Test groups live in sibling modules sourced in order (shared fixtures/state).
# shellcheck source=test-pr-checkpoint-continuation-dispatch.sh
source "${TEST_SCRIPT_DIR}/test-pr-checkpoint-continuation-dispatch.sh"
# shellcheck source=test-pr-checkpoint-continuation-selfhold.sh
source "${TEST_SCRIPT_DIR}/test-pr-checkpoint-continuation-selfhold.sh"
# shellcheck source=test-pr-checkpoint-continuation-attention.sh
source "${TEST_SCRIPT_DIR}/test-pr-checkpoint-continuation-attention.sh"
# shellcheck source=test-pr-checkpoint-continuation-fuse.sh
source "${TEST_SCRIPT_DIR}/test-pr-checkpoint-continuation-fuse.sh"
# shellcheck source=test-pr-checkpoint-tier-escalation.sh
source "${TEST_SCRIPT_DIR}/test-pr-checkpoint-tier-escalation.sh"

# A never-ready successor must not borrow the earlier attempt as its own.
episode_comments='[{"id":1,"created_at":"2026-09-30T01:00:00Z","author_association":"MEMBER","user":{"login":"a"},"body":"DISPATCH_LEASE phase=ready attempt_id=attempt:original"},{"id":2,"created_at":"2026-09-30T02:00:00Z","author_association":"MEMBER","user":{"login":"a"},"body":"CLAIM_RELEASED reason=worker_draft_checkpoint runner=a"},{"id":3,"created_at":"2026-09-30T03:00:00Z","author_association":"MEMBER","user":{"login":"b"},"body":"DISPATCH_CLAIM runner=b"},{"id":4,"created_at":"2026-09-30T04:00:00Z","author_association":"MEMBER","user":{"login":"b"},"body":"CLAIM_RELEASED reason=stale_assignment_reset runner=b"}]'
episode_result=$(_pcc_stall_release_evidence "$episode_comments" "2026-09-30T00:00:00Z" key)
if [[ "$episode_result" == *$'\tattempt:original\t2' ]]; then
	print_result 'stall approval selects checkpoint episode' 0
else
	print_result 'stall approval selects checkpoint episode' 1 "$episode_result"
fi

# Stall observers may differ from the sole ready-lease owner. Exercise the
# attention publisher too: an ambiguous episode must not offer a command.
test_stall_observer_pairing() (
	local STUB_POST_DIR="${TEST_ROOT}/posts-stall-observer" comments="" evidence="" status=0
	local release="" reason="" stalls="" posted="" count="" fuse="" attention="" epoch="" attempt=""
	export STUB_POST_DIR
	mkdir -p "$STUB_POST_DIR"
	_pcc_approval_template() {
		local repo="$1" pr="$2" issue="$3" release_id="$4" attempt_id="$5"
		[[ "$repo/$pr/$issue/$release_id/$attempt_id" == owner/repo/42/123/3/attempt:original ]] || return 1
		return 0
	}
	comments='[{"id":1,"created_at":"2026-09-30T01:00:00Z","author_association":"MEMBER","user":{"login":"a"},"body":"DISPATCH_CLAIM runner=a"},{"id":2,"created_at":"2026-09-30T02:00:00Z","author_association":"MEMBER","user":{"login":"a"},"body":"DISPATCH_LEASE phase=ready attempt_id=attempt:original"},{"id":3,"created_at":"2026-09-30T03:00:00Z","author_association":"MEMBER","user":{"login":"b"},"body":"CLAIM_RELEASED reason=stale_assignment_reset runner=b"}]'
	evidence=$(_pcc_stall_release_evidence "$comments" "2026-09-30T00:00:00Z" key)
	IFS=$'\t' read -r release reason stalls posted count fuse attention epoch attempt <<<"$evidence"
	[[ "$attempt" == attempt:original ]] || status=1
	_pcc_post_stall_attention owner/repo 123 42 head "$release" "$reason" "$stalls" key false "" "$attempt" >/dev/null
	grep -Fq 'approval-template owner/repo 42 123 3 attempt:original' "${STUB_POST_DIR}/post-1" || status=1
	comments=$(jq '. + [.[1] | .id = 2.5 | .user.login = "b"]' <<<"$comments")
	evidence=$(_pcc_stall_release_evidence "$comments" "2026-09-30T00:00:00Z" key)
	IFS=$'\t' read -r release reason stalls posted count fuse attention epoch attempt <<<"$evidence"
	[[ "$attempt" == - ]] || status=1
	_pcc_post_stall_attention owner/repo 123 42 head "$release" "$reason" "$stalls" key false "" "$attempt" >/dev/null
	if grep -Fq 'approval-template owner/repo' "${STUB_POST_DIR}/post-2"; then status=1; fi
	[[ "$status" == 0 ]] || return 1
	return 0
)
if test_stall_observer_pairing; then
	print_result 'stall observer uses sole lease owner and refuses ambiguous owners' 0
else
	print_result 'stall observer uses sole lease owner and refuses ambiguous owners' 1
fi

# GH#41663: an orphan-reaper kill must leave a stall release that continuation
# accepts. The comment comes from the real reaper; a surviving PID releases nothing.
test_orphan_reaper_kill_release() (
	local body_file="${TEST_ROOT}/reaper-body" body="" comments="" evidence=""
	local release="" reason="" stalls="" posted="" count="" fuse="" attention="" epoch="" attempt=""
	# shellcheck source=../orphan-worker-reaper.sh
	source "${TEST_SCRIPT_DIR}/../orphan-worker-reaper.sh"
	_kill_tree() { return 0; }
	_reaper_runner_login() { printf 'a'; return 0; }
	gh() {
		local arg=""
		for arg in "$@"; do
			[[ "$arg" != body=* ]] || printf '%s' "${arg#body=}" >"$body_file"
		done
		return 0
	}
	_reaper_pid_gone() { return 1; }
	_reaper_kill_stuck_orphan 999999 123 owner/repo 7279
	body=$(<"$body_file")
	[[ "$body" == *ORPHAN_STUCK_KILLED* && "$body" != *CLAIM_RELEASED* ]] || return 1
	_reaper_pid_gone() { return 0; }
	_reaper_kill_stuck_orphan 999999 123 owner/repo 7279
	body=$(<"$body_file")
	[[ "$body" == *$'\nCLAIM_RELEASED reason=watchdog_kill:orphan_stuck runner=a ts='* ]] || return 1
	comments=$(jq -nc --arg body "$body" '[
		{id:1,created_at:"2026-09-30T01:00:00Z",author_association:"MEMBER",user:{login:"a"},body:"DISPATCH_CLAIM runner=a"},
		{id:2,created_at:"2026-09-30T02:00:00Z",author_association:"MEMBER",user:{login:"a"},body:"DISPATCH_LEASE phase=ready attempt_id=attempt:original"},
		{id:3,created_at:"2026-09-30T03:00:00Z",author_association:"MEMBER",user:{login:"a"},body:$body}]')
	evidence=$(_pcc_stall_release_evidence "$comments" "2026-09-30T00:00:00Z" key) || return 1
	IFS=$'\t' read -r release reason stalls posted count fuse attention epoch attempt <<<"$evidence"
	[[ "$release/$reason/$attempt" == 3/watchdog_kill:orphan_stuck/attempt:original ]] || return 1
	return 0
)
if test_orphan_reaper_kill_release; then
	print_result 'orphan reaper kill posts a stall release continuation accepts' 0
else
	print_result 'orphan reaper kill posts a stall release continuation accepts' 1
fi

# GH#42288: drafts with >100 commits omit headRefOid from gh pr view's capped
# commits projection. Resolve head_date via the direct commit endpoint so
# interactive-handover admission succeeds, and emit an explicit skip diagnostic
# when the head commit date is genuinely unreadable.
test_capped_commits_head_date_admission() (
	local output_file="${TEST_ROOT}/capped-commits-admit.out"
	local head_sha="3333333333333333333333333333333333333333"
	local capped_commits=""
	capped_commits=$(jq -nc '[range(0; 100) as $i | {oid:("0000000000000000000000000000000000000" + (($i + 100) | tostring)), committedDate:"2026-09-29T23:00:00Z"}]')
	STUB_PR_JSON=$(valid_pr_json 'Resolves #123' '[{"name":"origin:interactive"},{"name":"origin:worker-takeover"}]' '' 'worker-bot' |
		jq -c --arg head "$head_sha" --argjson commits "$capped_commits" '.headRefOid = $head | .createdAt = "2026-09-29T22:00:00Z" | .commits = $commits')
	STUB_ISSUE_JSON=$(jq -nc '{number:123,body:"Preserve checkpoint scope",state:"open",labels:[{name:"status:available"}],assignees:[]}')
	STUB_COMMENTS_JSON='[[]]'
	STUB_PR_COMMENTS_JSON=$(jq -nc '[[{id:901,node_id:"fixture-901",created_at:"2026-09-30T01:00:00Z",updated_at:"2026-09-30T01:00:00Z",author_association:"MEMBER",user:{login:"pulse-runner"},body:"<!-- pulse-interactive-handover -->\nHanded over stale interactive draft to worker pipeline."}]]')
	STUB_HEAD_COMMIT_DATE="2026-09-30T00:30:00Z"
	export STUB_PR_JSON STUB_ISSUE_JSON STUB_COMMENTS_JSON STUB_PR_COMMENTS_JSON STUB_HEAD_COMMIT_DATE
	DISPATCH_ARGS=""
	printf '[]' >"$STUB_CLAIM_FILE"
	_pcc_dispatch_stalled owner/repo "${TEST_ROOT}/repo" 123 42 current-runner >"$output_file" || return 1
	local output=""
	output="$(<"$output_file")"
	[[ "$output" == *'STALE_PR_CONTINUATION:'*'reason=interactive_handover'* &&
		"$output" == *'PR_CHECKPOINT_CONTINUATION_DISPATCHED'* &&
		"$DISPATCH_ARGS" == *"${head_sha}"* ]] || return 1
	return 0
)
if test_capped_commits_head_date_admission; then
	print_result 'interactive handover admits >100-commit draft via direct head commit date fallback (GH#42288)' 0
else
	print_result 'interactive handover admits >100-commit draft via direct head commit date fallback (GH#42288)' 1
fi

test_unreadable_head_date_emits_skip_diagnostic() (
	local output_file="${TEST_ROOT}/capped-commits-skip.out"
	local head_sha="3333333333333333333333333333333333333333"
	STUB_PR_JSON=$(valid_pr_json 'Resolves #123' '[{"name":"origin:interactive"},{"name":"origin:worker-takeover"}]' '' 'worker-bot' |
		jq -c --arg head "$head_sha" '.headRefOid = $head | .createdAt = "2026-09-29T22:00:00Z" | .commits = [{oid:"0000000000000000000000000000000000000001",committedDate:"2026-09-29T23:00:00Z"}]')
	STUB_METADATA_FAILURE="head_commit"
	STUB_HEAD_COMMIT_DATE=""
	export STUB_PR_JSON STUB_METADATA_FAILURE STUB_HEAD_COMMIT_DATE
	DISPATCH_ARGS=""
	local rc=0
	_pcc_dispatch_stalled owner/repo "${TEST_ROOT}/repo" 123 42 current-runner >"$output_file" || rc=$?
	local output=""
	output="$(<"$output_file")"
	[[ "$rc" -ne 0 && -z "$DISPATCH_ARGS" &&
		"$output" == *'STALLED_CHECKPOINT_CONTINUATION_SKIPPED: PR #42 in owner/repo — head commit date unavailable issue=#123'* ]] || return 1
	return 0
)
if test_unreadable_head_date_emits_skip_diagnostic; then
	print_result 'unreadable head commit date emits STALLED_CHECKPOINT_CONTINUATION_SKIPPED instead of silent return (GH#42288)' 0
else
	print_result 'unreadable head commit date emits STALLED_CHECKPOINT_CONTINUATION_SKIPPED instead of silent return (GH#42288)' 1
fi

# GH#43740: _pcc_stall_release_evidence passes commits on stdin instead of argv
# so >128 KiB PR commit histories never hit Linux MAX_ARG_STRLEN (E2BIG).
test_large_commit_payload_stall_evidence() (
	local comments="" small_commits="" large_commits="" small_out="" large_out="" projected="" proj_out=""
	comments='[
		{"id":1,"created_at":"2026-09-30T01:00:00Z","author_association":"OWNER","user":{"login":"owner-runner"},"body":"DISPATCH_CLAIM runner=owner-runner"},
		{"id":2,"created_at":"2026-09-30T01:05:00Z","author_association":"OWNER","user":{"login":"owner-runner"},"body":"DISPATCH_LEASE phase=ready lease_token=tok-big-pr attempt_id=attempt:big-pr"},
		{"id":3,"created_at":"2026-09-30T02:00:00Z","author_association":"OWNER","user":{"login":"owner-runner"},"body":"CLAIM_RELEASED reason=watchdog_kill:hard_kill_stall runner=owner-runner"}
	]'
	small_commits='[
		{"parents":[{"sha":"aaa"}],"commit":{"author":{"date":"2026-09-30T01:30:00Z"},"committer":{"date":"2026-09-30T01:35:00Z"}},"author":{"login":"owner-runner"}}
	]'
	# Build a >150 KiB REST commits payload (exceeding Linux 128 KiB MAX_ARG_STRLEN).
	large_commits=$(jq -nc '
		("x" * 2048) as $pad |
		[range(0; 80) | {
			sha: ("000000000000000000000000000000000000" + (1000 + . | tostring)),
			parents: [{sha: "p1"}, {sha: "p2"}],
			commit: {
				message: $pad,
				author: {date: "2026-09-30T00:10:00Z"},
				committer: {date: "2026-09-30T00:10:00Z"}
			},
			author: null
		}] + [{
			sha: "1111111111111111111111111111111111111111",
			parents: [{sha: "aaa"}],
			commit: {
				message: $pad,
				author: {date: "2026-09-30T01:30:00Z"},
				committer: {date: "2026-09-30T01:35:00Z"}
			},
			author: {login: "owner-runner", avatar_url: "https://example.test/avatar"}
		}]')
	[[ "${#large_commits}" -gt 131072 ]] || return 1
	small_out=$(_pcc_stall_release_evidence "$comments" "2026-09-30T00:00:00Z" key '[]' "2026-09-29T23:00:00Z" "" "" "$small_commits") || return 1
	large_out=$(_pcc_stall_release_evidence "$comments" "2026-09-30T00:00:00Z" key '[]' "2026-09-29T23:00:00Z" "" "" "$large_commits") || return 1
	[[ "$small_out" == "$large_out" && "$large_out" == *$'\t1\t0' ]] || return 1

	# Verify _pcc_pr_rest_commits projects large commit pages while preserving window_progress.
	gh() {
		printf '[%s]\n' "$large_commits"
		return 0
	}
	projected=$(_pcc_pr_rest_commits owner/repo 42) || return 1
	[[ "${#projected}" -lt 20000 ]] || return 1
	proj_out=$(_pcc_stall_release_evidence "$comments" "2026-09-30T00:00:00Z" key '[]' "2026-09-29T23:00:00Z" "" "" "$projected") || return 1
	[[ "$proj_out" == "$small_out" ]] || return 1
	return 0
)
if test_large_commit_payload_stall_evidence; then
	print_result 'stall release evidence handles >128 KiB commit payloads on stdin and projects REST commits (GH#43740)' 0
else
	print_result 'stall release evidence handles >128 KiB commit payloads on stdin and projects REST commits (GH#43740)' 1
fi

# GH#43740: evidence evaluation failures must return rc=2 and emit a distinct
# diagnostic rather than falling through to "has no current stall release".
test_stall_evidence_evaluation_failure_distinct() (
	local output_file="${TEST_ROOT}/stall-eval-fail.out"
	local rc=0 output=""
	_pcc_stall_release_evidence '[]' "2026-09-30T00:00:00Z" key >/dev/null 2>&1 || rc=$?
	[[ "$rc" -eq 1 ]] || return 1
	rc=0
	_pcc_stall_release_evidence '[]' "2026-09-30T00:00:00Z" key '[]' "" "" "" '{"not":"array"}' >/dev/null 2>&1 || rc=$?
	[[ "$rc" -eq 2 ]] || return 1
	rc=0
	_pcc_stall_release_evidence 'not-json' "2026-09-30T00:00:00Z" key >/dev/null 2>&1 || rc=$?
	[[ "$rc" -eq 2 ]] || return 1

	STUB_PR_JSON=$(valid_pr_json 'Resolves #123' '[]' '' 'worker-bot' |
		jq -c '.createdAt = "2026-09-29T22:00:00Z" | .commits = [{oid:.headRefOid,committedDate:"2026-09-30T00:00:00Z"}]')
	STUB_ISSUE_JSON=$(jq -nc '{number:123,body:"Preserve checkpoint scope",state:"open",labels:[{name:"status:available"}],assignees:[]}')
	STUB_COMMENTS_JSON=$(jq -nc '[[{id:1,created_at:"2026-09-30T01:00:00Z",author_association:"OWNER",user:{login:"owner-runner"},body:"CLAIM_RELEASED reason=watchdog_kill:hard_kill_stall runner=owner-runner"}]]')
	export STUB_PR_JSON STUB_ISSUE_JSON STUB_COMMENTS_JSON
	DISPATCH_ARGS=""
	_pcc_stall_release_evidence() { return 2; }
	rc=0
	_pcc_dispatch_stalled owner/repo "${TEST_ROOT}/repo" 123 42 current-runner >"$output_file" || rc=$?
	output="$(<"$output_file")"
	[[ "$rc" -ne 0 && -z "$DISPATCH_ARGS" &&
		"$output" == *'STALLED_CHECKPOINT_CONTINUATION_SKIPPED: PR #42 in owner/repo — stall release evidence evaluation failed (rc=2) issue=#123'* &&
		"$output" != *'has no current stall release'* ]] || return 1
	return 0
)
if test_stall_evidence_evaluation_failure_distinct; then
	print_result 'stall release evidence evaluation failure is reported distinctly from missing evidence (GH#43740)' 0
else
	print_result 'stall release evidence evaluation failure is reported distinctly from missing evidence (GH#43740)' 1
fi

if [[ "$TESTS_FAILED" -eq 0 ]]; then
	printf 'All %d tests passed\n' "$TESTS_RUN"
	exit 0
fi
printf '%d / %d tests failed\n' "$TESTS_FAILED" "$TESTS_RUN"
exit 1
