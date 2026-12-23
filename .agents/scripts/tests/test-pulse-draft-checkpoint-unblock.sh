#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-pulse-draft-checkpoint-unblock.sh — GH#36028 regression guard.
#
# Runners before v3.39.89 projected status:blocked after a clean or
# worker_complete release while the worker's draft PR stayed open, so the
# draft was never continued. The pass must restore status:available only when
# trusted release and label-timeline evidence prove that projection, and must
# leave every terminal, protected, ambiguous or unreadable case unchanged.

set -euo pipefail

SCRIPT_DIR_TEST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
MODULE_FILE="${SCRIPT_DIR_TEST}/../pulse-draft-checkpoint-unblock.sh"
CYCLE_FILE="${SCRIPT_DIR_TEST}/../pulse-wrapper-cycle.sh"

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""
SLUG="owner/repo"
RELEASE_TS="2026-10-29T19:32:03Z"

pass() {
	local name="$1"
	TESTS_RUN=$((TESTS_RUN + 1))
	printf 'PASS %s\n' "$name"
	return 0
}

fail() {
	local name="$1"
	local detail="${2:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf 'FAIL %s\n' "$name"
	[[ -z "$detail" ]] || printf '     %s\n' "$detail"
	return 0
}

# --- fixtures ---
# Args: $1=labels CSV, $2=assignees CSV
issue_json() {
	local labels="$1"
	local assignees="$2"
	jq -cn --arg labels "$labels" --arg assignees "$assignees" '{
		number: 501, state: "open",
		labels: ($labels | split(",") | map(select(length > 0) | {name: .})),
		assignees: ($assignees | split(",") | map(select(length > 0) | {login: .}))
	}'
	return 0
}

# Args: $1=number, $2=draft, $3=labels CSV, $4=body
pr_json() {
	local number="$1"
	local draft="$2"
	local labels="$3"
	local body="$4"
	jq -cn --argjson number "$number" --argjson draft "$draft" --arg labels "$labels" --arg body "$body" '{
		number: $number, draft: $draft, state: "open", body: $body,
		head: {sha: ("sha" + ($number | tostring))},
		base: {ref: "main", repo: {default_branch: "main"}},
		labels: ($labels | split(",") | map(select(length > 0) | {name: .}))
	}'
	return 0
}

# Args: $1=id, $2=created_at, $3=author_association, $4=login, $5=body line
comment() {
	local comment_id="$1"
	local created_at="$2"
	local association="$3"
	local login="$4"
	local body="$5"
	jq -cn --argjson id "$comment_id" --arg at "$created_at" --arg assoc "$association" \
		--arg login "$login" --arg body "$body" '{
		id: $id, created_at: $at, author_association: $assoc, user: {login: $login},
		body: ("<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->\n"
			+ $body + "\n<!-- ops:end -->")
	}'
	return 0
}

# Args: $1=created_at, $2=actor, $3=label, [$4=event]
label_event() {
	local created_at="$1"
	local actor="$2"
	local label="$3"
	local event="${4:-labeled}"
	jq -cn --arg at "$created_at" --arg actor "$actor" --arg label "$label" --arg event "$event" '{
		event: $event, created_at: $at, actor: {login: $actor}, label: {name: $label}
	}'
	return 0
}

# Wrap objects as one `gh api --paginate --slurp` page.
pages() {
	local joined=""
	joined=$(printf '%s\n' "$@" | jq -cs '.')
	printf '[%s]' "$joined"
	return 0
}

release_comment() {
	local reason="${1:-worker_complete}"
	comment 6506414392 "$RELEASE_TS" COLLABORATOR runner1 \
		"CLAIM_RELEASED reason=${reason} runner=runner1 ts=${RELEASE_TS} aidevops_version=3.39.85"
	return 0
}

setup_test_env() {
	TEST_ROOT=$(mktemp -d)
	# The pass persists a rotation cursor under $HOME; keep it in the sandbox.
	export HOME="${TEST_ROOT}/home"
	mkdir -p "$HOME"
	export LOGFILE="${TEST_ROOT}/pulse.log"
	STATUS_LOG="${TEST_ROOT}/status.log"
	COMMENT_LOG="${TEST_ROOT}/comments.log"
	COMMENT_ATTEMPTS="${TEST_ROOT}/comment-attempts.log"
	API_LOG="${TEST_ROOT}/api.log"
	CLOCK_FILE="${TEST_ROOT}/clock"
	return 0
}

teardown_test_env() {
	[[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]] && rm -rf "$TEST_ROOT"
	return 0
}

reset_case() {
	rm -rf "${HOME}/.aidevops/cache/draft-checkpoint-unblock-cursor"
	rm -f "$CLOCK_FILE"
	TEST_ISSUES_ADVANCE=0
	TEST_STAGE_RC=0
	STAGED=""
	: >"$LOGFILE"
	: >"$STATUS_LOG"
	: >"$COMMENT_LOG"
	: >"$COMMENT_ATTEMPTS"
	: >"$API_LOG"
	TEST_NOW=1793330000
	TEST_DEADLINE=1793339999
	# Default: `--paginate --slurp` pages; cases that override use one page.
	TEST_ISSUES=$(pages "$(issue_json "auto-dispatch,status:blocked,origin:worker,tier:standard" "runner1")")
	TEST_ISSUES_RC=0
	TEST_REVIEW_ISSUES='[]'
	TEST_LIVE_ISSUE='{}'
	TEST_LIVE_PR='{}'
	TEST_LATE_COMMENTS=''
	TEST_PRS=$(pages "$(pr_json 900 true "origin:worker" $'Draft checkpoint.\n\nResolves #501')")
	TEST_PRS_RC=0
	TEST_COMMENTS=$(pages \
		"$(comment 6505537575 2026-10-29T18:50:45Z COLLABORATOR runner0 "Dispatching worker (deterministic).")" \
		"$(comment 6505704032 2026-10-29T18:58:19Z COLLABORATOR runner0 "CLAIM_RELEASED reason=blocked runner=runner0 ts=2026-10-29T18:58:12Z")" \
		"$(comment 6505811913 2026-10-29T19:03:05Z COLLABORATOR runner2 "<!-- aidevops:blocked-checkpoint-attention pr=900 head=sha900 release=6505704032 -->")" \
		"$(release_comment)")
	TEST_COMMENTS_RC=0
	TEST_COMMENTS_AFTER_ATTEMPT=""
	TEST_TIMELINE=$(pages \
		"$(label_event 2026-10-29T18:58:36Z runner0 status:available)" \
		"$(label_event 2026-10-29T19:27:24Z runner1 status:in-progress)" \
		"$(label_event 2026-10-29T19:32:10Z runner1 status:blocked)")
	TEST_TIMELINE_RC=0
	TEST_TIMELINE_ADVANCE=0
	TEST_STATUS_RC=0
	TEST_COMMENT_RC=0
	unset PULSE_DRAFT_UNBLOCK_MAX_PER_PR PULSE_DRAFT_UNBLOCK_WINDOW_AFTER_SECONDS
	return 0
}

# --- stubs for shared wrapper dependencies ---
gh() {
	printf '%s\n' "$*" >>"$API_LOG"
	[[ "${1:-}" == "api" ]] || return 1
	case "${2:-}" in
	"repos/${SLUG}/issues?state=open&labels=status%3Ablocked"*)
		[[ "$TEST_ISSUES_RC" -eq 0 ]] || return "$TEST_ISSUES_RC"
		[[ "$TEST_ISSUES_ADVANCE" -eq 0 ]] || printf '%s\n' "$((TEST_NOW + TEST_ISSUES_ADVANCE))" >"$CLOCK_FILE"
		printf '%s' "$TEST_ISSUES"
		;;
	"repos/${SLUG}/issues?state=open&labels=status%3Ain-review"*)
		printf '%s' "$TEST_REVIEW_ISSUES"
		;;
	"repos/${SLUG}/issues/501")
		printf '%s' "$TEST_LIVE_ISSUE"
		;;
	"repos/${SLUG}/pulls/900")
		printf '%s' "$TEST_LIVE_PR"
		;;
	"repos/${SLUG}/pulls?state=open"*)
		[[ "$TEST_PRS_RC" -eq 0 ]] || return "$TEST_PRS_RC"
		printf '%s' "$TEST_PRS"
		;;
	"repos/${SLUG}/issues/501/comments"*)
		[[ "$TEST_COMMENTS_RC" -eq 0 ]] || return "$TEST_COMMENTS_RC"
		if [[ -n "$TEST_LATE_COMMENTS" ]] && grep -q '/issues/501$' "$API_LOG"; then
			printf '%s' "$TEST_LATE_COMMENTS"
			return 0
		fi
		if [[ -n "$TEST_COMMENTS_AFTER_ATTEMPT" && -s "$COMMENT_ATTEMPTS" ]]; then
			printf '%s' "$TEST_COMMENTS_AFTER_ATTEMPT"
			return 0
		fi
		printf '%s' "$TEST_COMMENTS"
		;;
	"repos/${SLUG}/issues/501/timeline"*)
		[[ "$TEST_TIMELINE_RC" -eq 0 ]] || return "$TEST_TIMELINE_RC"
		[[ "$TEST_TIMELINE_ADVANCE" -eq 0 ]] || printf '%s\n' "$((TEST_NOW + TEST_TIMELINE_ADVANCE))" >"$CLOCK_FILE"
		printf '%s' "$TEST_TIMELINE"
		;;
	*) return 1 ;;
	esac
	return 0
}

date() {
	if [[ "${1:-}" == "+%s" ]]; then
		if [[ -s "$CLOCK_FILE" ]]; then
			cat "$CLOCK_FILE"
		else
			printf '%s\n' "$TEST_NOW"
		fi
		return 0
	fi
	command date "$@"
	return $?
}

ensure_status_labels_exist() {
	[[ "$1" == "$SLUG" ]] || return 1
	return 0
}

_rest_issue_edit_preserving_deltas() {
	local number="$1" source="$5"
	[[ "$*" == "$number --repo $SLUG --require-label $source --add-label status:available" ]] || return 1
	[[ "$TEST_STAGE_RC" -eq 0 ]] || return 1
	STAGED="$source"
	return 0
}

set_issue_status() {
	[[ -n "$STAGED" ]] || return 1
	[[ "$TEST_STATUS_RC" -eq 0 ]] || return "$TEST_STATUS_RC"
	printf '%s\n' "$*" >>"$STATUS_LOG"
	return 0
}

gh_issue_comment() {
	printf '%s\n' "attempt" >>"$COMMENT_ATTEMPTS"
	[[ "$TEST_COMMENT_RC" -eq 0 ]] || return "$TEST_COMMENT_RC"
	printf '%s\n' "$*" >>"$COMMENT_LOG"
	return 0
}

# --- assertions ---
run_pass() {
	PASS_RC=0
	_pm_reconcile_draft_checkpoint_blocks "$SLUG" "$TEST_DEADLINE" || PASS_RC=$?
	return 0
}

assert_restored() {
	local expected="$1"
	local name="$2"
	local release_id="${3:-6506414392}"
	local actual=""
	actual=$(cat "$STATUS_LOG")
	if [[ "$PASS_RC" -eq 0 && "$actual" == "$expected" ]] &&
		grep -Fq "kind=draft-checkpoint-unblock pr=900 release=${release_id} " "$COMMENT_LOG"; then
		pass "$name"
	else
		fail "$name" "rc=${PASS_RC} status=[${actual}] comment=[$(tr '\n' ' ' <"$COMMENT_LOG")]"
	fi
	return 0
}

assert_no_write() {
	local name="$1"
	local expected_rc="${2:-0}"
	if [[ "$PASS_RC" -eq "$expected_rc" && ! -s "$STATUS_LOG" && ! -s "$COMMENT_LOG" ]]; then
		pass "$name"
	else
		fail "$name" "rc=${PASS_RC} (want ${expected_rc}) writes: $(tr '\n' ' ' <"$STATUS_LOG") $(tr '\n' ' ' <"$COMMENT_LOG")"
	fi
	return 0
}

# --- cases ---
test_restores_worker_complete_projection() {
	reset_case
	run_pass
	assert_restored "501 ${SLUG} available --remove-assignee runner1" \
		"worker_complete release + same-runner blocked label restores available and releases runner"
	return 0
}

test_restores_clean_release_unassigned() {
	reset_case
	TEST_ISSUES="[$(issue_json "auto-dispatch,status:blocked" "")]"
	TEST_COMMENTS=$(pages "$(release_comment clean)")
	run_pass
	assert_restored "501 ${SLUG} available" "clean release on an unassigned issue restores available"
	return 0
}

test_restores_url_closing_reference() {
	reset_case
	TEST_PRS=$(pages "$(pr_json 900 true "origin:worker" "Closes: https://github.com/Owner/Repo/issues/501")")
	run_pass
	assert_restored "501 ${SLUG} available --remove-assignee runner1" "issue-URL closing reference matches case-insensitively"
	return 0
}

test_terminal_lease_after_release_is_not_owner() {
	reset_case
	TEST_COMMENTS=$(pages "$(release_comment)" \
		"$(comment 6506414999 2026-10-29T19:32:30Z COLLABORATOR runner1 "DISPATCH_LEASE phase=terminal lease_token=x")")
	run_pass
	assert_restored "501 ${SLUG} available --remove-assignee runner1" "a terminal lease after the release does not keep ownership"
	return 0
}

test_terminal_blocker_release_stays_blocked() {
	local reason=""
	for reason in blocked push_policy_timeout worker_ownership_lost runner_capability_unmet; do
		reset_case
		TEST_COMMENTS=$(pages "$(release_comment "$reason")")
		run_pass
		assert_no_write "release reason ${reason} stays blocked"
	done
	return 0
}

test_later_owner_event_stays_blocked() {
	local event=""
	for event in "DISPATCH_CLAIM nonce=1 runner=runner3" "DISPATCH_LEASE phase=ready expires_at=1793339999" \
		"Dispatching worker (deterministic)." "Interactive session claimed this task."; do
		reset_case
		TEST_COMMENTS=$(pages "$(release_comment)" \
			"$(comment 6506415000 2026-10-29T19:40:00Z MEMBER runner3 "$event")")
		run_pass
		assert_no_write "owner event after release keeps blocked: ${event%% *}"
	done
	return 0
}

test_untrusted_release_stays_blocked() {
	reset_case
	TEST_COMMENTS=$(pages "$(comment 6506414392 "$RELEASE_TS" NONE runner1 \
		"CLAIM_RELEASED reason=worker_complete runner=runner1 ts=${RELEASE_TS}")")
	run_pass
	assert_no_write "release from a non-collaborator is not evidence"
	reset_case
	TEST_COMMENTS=$(pages "$(release_comment | jq -c '.updated_at = "2026-10-29T20:00:00Z"')")
	run_pass
	assert_no_write "an edited release is not evidence"
	reset_case
	TEST_COMMENTS=$(pages "$(release_comment | jq -c '.user.login = "runner9"')")
	run_pass
	assert_no_write "a release whose poster is not the named runner is not evidence"
	return 0
}

# Linux caps one argv string at 131072 bytes (MAX_ARG_STRLEN); evidence must be
# piped, never passed with --arg/--argjson. #35592's timeline was 149244 bytes.
test_large_timeline_is_read_from_stdin() {
	local -a events=()
	local index=0 padding=""
	padding=$(printf '%*s' 1400 '' | tr ' ' 'x')
	for ((index = 0; index < 120; index++)); do
		events+=("$(label_event 2026-10-29T19:00:00Z runner0 "noise-${index}-${padding}")")
	done
	reset_case
	TEST_TIMELINE=$(pages "${events[@]}" "$(label_event 2026-10-29T19:32:10Z runner1 status:blocked)")
	if [[ "${#TEST_TIMELINE}" -le 131072 ]]; then
		fail "large timeline fixture exceeds MAX_ARG_STRLEN" "size=${#TEST_TIMELINE}"
		return 0
	fi
	run_pass
	assert_restored "501 ${SLUG} available --remove-assignee runner1" \
		"a timeline larger than Linux MAX_ARG_STRLEN (${#TEST_TIMELINE} bytes) is still evaluated"
	return 0
}

test_label_actor_or_window_mismatch_stays_blocked() {
	reset_case
	TEST_TIMELINE=$(pages "$(label_event 2026-10-29T19:32:10Z maintainer status:blocked)")
	run_pass
	assert_no_write "status:blocked applied by another actor stays blocked"
	reset_case
	TEST_TIMELINE=$(pages "$(label_event 2026-10-29T21:00:00Z runner1 status:blocked)")
	run_pass
	assert_no_write "status:blocked applied outside the release window stays blocked"
	reset_case
	TEST_TIMELINE=$(pages "$(label_event 2026-10-29T19:32:10Z runner1 status:blocked)" \
		"$(label_event 2026-10-29T20:10:00Z maintainer status:blocked)")
	run_pass
	assert_no_write "a newer maintainer re-block wins over the release projection"
	return 0
}

test_protected_or_ineligible_issue_stays_blocked() {
	local labels=""
	for labels in "auto-dispatch,status:blocked,hold-for-review" "auto-dispatch,status:blocked,needs-maintainer-review" \
		"auto-dispatch,status:blocked,parent-task" "status:blocked,origin:worker" "auto-dispatch,status:blocked,status:in-review"; do
		reset_case
		TEST_ISSUES="[$(issue_json "$labels" "runner1")]"
		run_pass
		assert_no_write "issue labels [${labels}] stay unchanged"
	done
	reset_case
	TEST_ISSUES="[$(issue_json "auto-dispatch,status:blocked" "runner1,human")]"
	run_pass
	assert_no_write "a foreign assignee stays blocked"
	return 0
}

test_pr_shape_mismatch_stays_blocked() {
	reset_case
	TEST_PRS=$(pages "$(pr_json 900 false "origin:worker" "Resolves #501")")
	run_pass
	assert_no_write "a ready (non-draft) PR is not a stranded checkpoint"
	reset_case
	TEST_PRS=$(pages "$(pr_json 900 true "origin:interactive" "Resolves #501")")
	run_pass
	assert_no_write "a non-worker draft is not a stranded checkpoint"
	reset_case
	TEST_PRS=$(pages "$(pr_json 900 true "origin:worker" "For #501")")
	run_pass
	assert_no_write "a non-closing reference is not a checkpoint for the issue"
	reset_case
	TEST_PRS=$(pages "$(pr_json 900 true "origin:worker" "Resolves #5011")")
	run_pass
	assert_no_write "a longer issue number does not match"
	reset_case
	TEST_PRS=$(pages "$(pr_json 900 true "origin:worker" "Resolves #501")" \
		"$(pr_json 901 true "origin:worker" "Fixes #501")")
	run_pass
	assert_no_write "two drafts closing one issue are ambiguous"
	return 0
}

test_pr_target_branch_guard() {
	local branch_filter=""
	for branch_filter in '.base.ref = "feature"' 'del(.base.ref)' \
		'del(.base.repo.default_branch)' '.base.repo.default_branch = ""'; do
		reset_case
		TEST_PRS=$(pages "$(pr_json 900 true "origin:worker" "Closes #501" | jq -c "$branch_filter")")
		run_pass
		assert_no_write "non-default or missing target metadata stays blocked: ${branch_filter}"
	done
	reset_case
	TEST_PRS=$(pages "$(pr_json 900 true "origin:worker" "Closes #501" |
		jq -c '.base.ref = "trunk" | .base.repo.default_branch = "trunk"')")
	run_pass
	assert_restored "501 ${SLUG} available --remove-assignee runner1" "a custom repository default branch permits closing references"
	return 0
}

test_idempotent_and_capped() {
	local marker="<!-- aidevops:ops kind=draft-checkpoint-unblock pr=900 release=6506414392 -->"
	reset_case
	TEST_COMMENTS=$(pages "$(release_comment)" \
		"$(comment 6506415100 2026-10-29T19:45:00Z MEMBER pulse "$marker")")
	run_pass
	assert_no_write "an existing marker for the same release prevents a second restore"
	reset_case
	PULSE_DRAFT_UNBLOCK_MAX_PER_PR=2
	TEST_COMMENTS=$(pages \
		"$(comment 6500000001 2026-10-28T10:00:00Z MEMBER pulse "<!-- aidevops:ops kind=draft-checkpoint-unblock pr=900 release=6400000001 -->")" \
		"$(comment 6500000002 2026-10-28T12:00:00Z MEMBER pulse "<!-- aidevops:ops kind=draft-checkpoint-unblock pr=900 release=6400000002 -->")" \
		"$(release_comment)")
	run_pass
	assert_no_write "the per-PR restore cap stops repeated restores"
	return 0
}

assert_logged() {
	local name="$1" stage="$2"
	if grep -qF -- "$stage" "$LOGFILE"; then
		pass "$name"
	else
		fail "$name" "log missing [${stage}]"
	fi
	return 0
}

test_unreadable_reads_fail_closed() {
	reset_case
	TEST_ISSUES_RC=1
	run_pass
	assert_no_write "unreadable blocked-issue listing fails the pass" 1
	assert_logged "an unreadable issue listing names its stage" "blocked-issue listing unreadable"
	reset_case
	TEST_PRS_RC=1
	run_pass
	assert_no_write "unreadable PR listing fails the pass" 1
	assert_logged "an unreadable PR listing names its stage" "open PR listing unreadable"
	reset_case
	TEST_COMMENTS_RC=1
	run_pass
	assert_no_write "unreadable comments make no write"
	assert_logged "unreadable comments name their stage" "#501 draft PR #900 in ${SLUG} — kept blocked: comments unreadable"
	reset_case
	TEST_TIMELINE_RC=1
	run_pass
	assert_no_write "unreadable timeline makes no write"
	assert_logged "an unreadable timeline names its stage" "kept blocked: timeline unreadable"
	reset_case
	TEST_COMMENTS='[[{"id":1,"author_association":"MEMBER","user":{"login":"runner1"}}]]'
	run_pass
	assert_no_write "a comment without readable fields makes no write"
	return 0
}

test_deadline_and_listing_cost() {
	local reads=""
	reset_case
	TEST_DEADLINE="$TEST_NOW"
	run_pass
	assert_no_write "an expired deadline stops before per-issue reads" 3
	# GH#36041: a deferral used to be silent, hiding a pass that never ran.
	if [[ ! -s "$API_LOG" ]] &&
		grep -qF "${SLUG} — deadline reached before the blocked-issue listing: visited=0 restored=0" "$LOGFILE"; then
		pass "an expired hard stop spends no listing read and logs the deferral"
	else
		fail "an expired hard stop spends no listing read and logs the deferral" \
			"api=[$(tr '\n' ' ' <"$API_LOG")] log=[$(tr '\n' ' ' <"$LOGFILE")]"
	fi
	reset_case
	# The hard stop passes during the blocked-issue listing: no PR listing read.
	# The listing runs in a subshell, so the clock advances through a file.
	TEST_ISSUES_ADVANCE=10
	PASS_RC=0
	_pm_reconcile_draft_checkpoint_blocks "$SLUG" "$((TEST_NOW + 5))" "$((TEST_NOW + 5))" || PASS_RC=$?
	if [[ "$PASS_RC" -eq 3 && "$(wc -l <"$API_LOG" | tr -d ' ')" == "1" ]] &&
		grep -qF "${SLUG} — deadline reached before the open PR listing" "$LOGFILE"; then
		pass "a hard stop reached during the issue listing skips the PR listing"
	else
		fail "a hard stop reached during the issue listing skips the PR listing" \
			"rc=${PASS_RC} api=[$(tr '\n' ' ' <"$API_LOG")] log=[$(tr '\n' ' ' <"$LOGFILE")]"
	fi
	reset_case
	TEST_ISSUES="[]"
	run_pass
	reads=$(wc -l <"$API_LOG" | tr -d ' ')
	if [[ "$PASS_RC" -eq 0 && "$reads" == "2" ]]; then
		pass "no stranded issue costs two status listing reads"
	else
		fail "no stranded issue costs two status listing reads" "rc=${PASS_RC} reads=${reads}"
	fi
	if [[ ! -s "$LOGFILE" ]]; then
		pass "a repo without candidates logs nothing"
	else
		fail "a repo without candidates logs nothing" "log=[$(tr '\n' ' ' <"$LOGFILE")]"
	fi
	return 0
}

test_hard_stop_during_last_candidate() {
	local cursor="" last_issue=""
	reset_case
	TEST_TIMELINE_ADVANCE=10
	TEST_DEADLINE=$((TEST_NOW + 5))
	run_pass
	assert_no_write "a hard stop during the final timeline read returns partial without writes" 3
	cursor=$(_pdcu_cursor_file "$SLUG")
	if [[ -r "$cursor" ]]; then
		IFS= read -r last_issue <"$cursor" || last_issue=""
	fi
	if [[ "$last_issue" == 501 ]] &&
		grep -qF "deadline reached before restoring #501; the rest resume next sweep: visited=1 restored=0" "$LOGFILE" &&
		! grep -qF "— complete:" "$LOGFILE"; then
		pass "the final-candidate hard stop saves the cursor without reporting completion"
	else
		fail "the final-candidate hard stop saves the cursor without reporting completion" "cursor=${last_issue}"
	fi
	return 0
}

test_pass_summary_logged() {
	reset_case
	run_pass
	assert_logged "a visited pass logs its summary" "${SLUG} — complete: visited=1 restored=1"
	reset_case
	TEST_TIMELINE_RC=1
	run_pass
	assert_logged "a kept-blocked candidate counts as visited, not restored" "${SLUG} — complete: visited=1 restored=0"
	return 0
}

# GH#36041: kept-blocked candidates stay listed, so visiting from the top every
# sweep let them consume each share and starve later candidates. The pass
# rotates from a cursor and always visits one candidate before the sweep stop.
test_rotation_resumes_after_cursor() {
	local stop=""
	reset_case
	TEST_ISSUES=$(pages \
		"$(issue_json "auto-dispatch,status:blocked,origin:worker" "runner1" | jq -c '.number = 502')" \
		"$(issue_json "auto-dispatch,status:blocked,origin:worker" "runner1")")
	TEST_PRS=$(pages \
		"$(pr_json 900 true "origin:worker" 'Resolves #501')" \
		"$(pr_json 901 true "origin:worker" 'Resolves #502')")
	stop=$((TEST_NOW + 100))
	PASS_RC=0
	_pm_reconcile_draft_checkpoint_blocks "$SLUG" "$TEST_NOW" "$stop" || PASS_RC=$?
	if [[ "$PASS_RC" -eq 3 && -s "$STATUS_LOG" ]] &&
		grep -qF "deadline reached before #502; the rest resume next sweep: visited=1 restored=1" "$LOGFILE"; then
		pass "an expired share still visits the lowest candidate before the sweep stop"
	else
		fail "an expired share still visits the lowest candidate before the sweep stop" \
			"rc=${PASS_RC} log=[$(tr '\n' ' ' <"$LOGFILE")]"
	fi
	: >"$LOGFILE"
	: >"$API_LOG"
	PASS_RC=0
	_pm_reconcile_draft_checkpoint_blocks "$SLUG" "$TEST_NOW" "$stop" || PASS_RC=$?
	if [[ "$PASS_RC" -eq 3 ]] && ! grep -q 'issues/501/' "$API_LOG" &&
		grep -qF "#502 draft PR #901 in ${SLUG} — kept blocked: comments unreadable" "$LOGFILE" &&
		grep -qF "deadline reached before #501" "$LOGFILE"; then
		pass "the next sweep resumes after the cursor instead of revisiting the first candidate"
	else
		fail "the next sweep resumes after the cursor instead of revisiting the first candidate" \
			"rc=${PASS_RC} api=[$(tr '\n' ' ' <"$API_LOG")] log=[$(tr '\n' ' ' <"$LOGFILE")]"
	fi
	return 0
}

test_status_and_comment_failures() {
	reset_case
	TEST_STAGE_RC=1
	TEST_COMMENTS=$(pages "$(release_comment hard_kill_cap_active)")
	run_pass
	assert_no_write "failed target staging never removes the source or audits success"
	TEST_STAGE_RC=0
	TEST_ISSUES=$(pages "$(issue_json 'auto-dispatch,status:available,status:blocked' runner1)")
	TEST_TIMELINE=$(pages "$(label_event 2026-10-29T19:32:10Z runner1 status:blocked)" \
		"$(label_event 2026-10-29T19:50:00Z pulse status:available)")
	run_pass
	assert_restored "501 ${SLUG} available --remove-assignee runner1" "interrupted hard-cap handoff resumes from overlap"
	reset_case
	TEST_STATUS_RC=1
	run_pass
	assert_no_write "a failed status transition posts no audit comment"
	reset_case
	TEST_COMMENT_RC=1
	TEST_COMMENTS_AFTER_ATTEMPT=$(pages "$(release_comment)" \
		"$(comment 6506415200 2026-10-29T19:50:00Z MEMBER pulse "<!-- aidevops:ops kind=draft-checkpoint-unblock pr=900 release=6506414392 -->")")
	run_pass
	if [[ "$(wc -l <"$COMMENT_ATTEMPTS" | tr -d ' ')" == "1" && -s "$STATUS_LOG" ]]; then
		pass "a comment that landed despite a client error is not retried"
	else
		fail "a comment that landed despite a client error is not retried" "attempts=$(wc -l <"$COMMENT_ATTEMPTS" | tr -d ' ')"
	fi
	return 0
}

# From PR #36031: keep the reason set aligned with the continuation helper
# without sourcing its CLI. Ownership loss and capability blockers stay held.
test_release_pattern_tracks_continuation_helper() {
	local pcc_pattern=""
	pcc_pattern=$(awk -F "'" '/^_PCC_STALL_RELEASE_PATTERN=/{print $2}' "${SCRIPT_DIR_TEST}/../pr-checkpoint-continuation-helper.sh")
	# GH#38236: orphaned_terminal_lease is synthesized by the continuation
	# helper from comment history; no CLAIM_RELEASED ever carries it.
	pcc_pattern="${pcc_pattern/orphaned_terminal_lease|/}"
	pcc_pattern="${pcc_pattern/worker_ownership_lost|/}"
	pcc_pattern="${pcc_pattern/capability_limit|/}"
	if [[ -n "$pcc_pattern" && "$pcc_pattern" == "$_PDCU_RELEASE_REASON_PATTERN" ]]; then
		pass "release reasons match continuation reasons minus ownership and capability holds"
	else
		fail "release reasons match continuation reasons minus ownership and capability holds" "pcc=[${pcc_pattern}]"
	fi
	return 0
}

# GH#40005: exercise the actual scheduled pass, not a new dispatch route.
setup_review_case() {
	reset_case
	TEST_ISSUES='[]'
	TEST_LIVE_ISSUE=$(issue_json 'status:in-review,origin:worker' runner1)
	TEST_REVIEW_ISSUES=$(pages "$TEST_LIVE_ISSUE")
	TEST_LIVE_PR=$(pr_json 900 true origin:worker 'For #501' | jq -c '.user.login = "runner1"')
	TEST_PRS=$(pages "$TEST_LIVE_PR")
	TEST_COMMENTS=$(pages "$(release_comment worker_draft_checkpoint)" \
		"$(comment 6506414999 2026-10-29T19:32:30Z COLLABORATOR runner1 'DISPATCH_LEASE phase=terminal expires_at=0')")
	TEST_TIMELINE=$(pages "$(label_event 2026-10-29T19:32:10Z runner1 status:in-review)")
	return 0
}

test_review_overlap() {
	setup_review_case
	TEST_LIVE_ISSUE=$(issue_json 'status:in-review,origin:worker,status:available,auto-dispatch' '')
	TEST_REVIEW_ISSUES=$(pages "$TEST_LIVE_ISSUE")
	TEST_TIMELINE=$(pages "$(label_event 2026-10-29T19:32:10Z runner1 status:in-review)" \
		"$(label_event 2026-10-29T19:50:00Z pulse status:available)")
	run_pass
	assert_no_write 'unassigned overlap without runner removal evidence stays held'
	TEST_TIMELINE=$(printf '%s' "$TEST_TIMELINE" | jq -c '.[0] += [
		{event:"unassigned",actor:{login:"pulse"},assignee:{login:"runner1"}}]')
	run_pass
	assert_restored "501 ${SLUG} available --add-label auto-dispatch" 'review handoff resumes after runner removal'
	return 0
}

test_review_ready_release() {
	local ready="" reason=""
	ready=$(comment 6506414000 2026-10-29T19:00:00Z COLLABORATOR runner1 'DISPATCH_LEASE phase=ready expires_at=9999999999')
	for reason in worker_complete worker_draft_checkpoint; do
		setup_review_case
		TEST_COMMENTS=$(pages "$ready" "$(release_comment "$reason")")
		run_pass
		if [[ "$reason" == worker_complete ]]; then
			assert_no_write 'ordinary release still requires a terminal lease'
		else
			assert_restored "501 ${SLUG} available --add-label auto-dispatch --remove-assignee runner1" \
				'worker draft release ends the preceding ready lease without a terminal lease'
		fi
	done
	return 0
}

test_review_checkpoint_recovery() {
	local change="" event="" marker=""
	test_review_overlap
	test_review_ready_release
	setup_review_case
	run_pass
	assert_restored "501 ${SLUG} available --add-label auto-dispatch --remove-assignee runner1" \
		'assigned in-review checkpoint without auto-dispatch is restored for exact-head continuation'
	# Retain the stale listing deliberately: the audit and live read still prevent
	# a second transition, and no PR-ready/branch-create/dispatch command exists.
	marker='<!-- aidevops:ops kind=draft-checkpoint-unblock pr=900 release=6506414392 -->'
	TEST_COMMENTS=$(printf '%s' "$TEST_COMMENTS" | jq -c --argjson c \
		"$(comment 6506415200 2026-10-29T19:50:00Z MEMBER pulse "$marker")" '.[0] += [$c]')
	: >"$STATUS_LOG"
	: >"$COMMENT_LOG"
	run_pass
	assert_no_write 'review checkpoint is recovered exactly once even with a stale listing'
	for change in '.draft = false' '.user.login = "other"' '.head.sha = "new-head"' '.labels = []'; do
		setup_review_case
		TEST_LIVE_PR=$(printf '%s' "$TEST_LIVE_PR" | jq -c "$change")
		run_pass
		assert_no_write "changed draft is not recovered: ${change}"
	done
	for change in '.state = "closed"' '.assignees = []' '.assignees += [{login:"human"}]' \
		'.labels += [{name:"hold-for-review"}]' '.labels += [{name:"auto-dispatch"}]'; do
		setup_review_case
		TEST_LIVE_ISSUE=$(printf '%s' "$TEST_LIVE_ISSUE" | jq -c "$change")
		run_pass
		assert_no_write "changed live issue is not recovered: ${change}"
	done
	for event in 'DISPATCH_CLAIM nonce=later' 'DISPATCH_LEASE phase=ready expires_at=9999999999'; do
		setup_review_case
		TEST_COMMENTS=$(pages "$(release_comment worker_draft_checkpoint)" \
			"$(comment 6506414999 2026-10-29T19:32:30Z COLLABORATOR runner1 "$event")")
		run_pass
		assert_no_write "later owner blocks review recovery: ${event%% *}"
	done
	setup_review_case
	TEST_COMMENTS=$(pages "$(release_comment worker_draft_checkpoint)")
	run_pass
	assert_no_write 'review recovery requires runner lease evidence'
	setup_review_case
	TEST_NOW=1793302400
	run_pass
	assert_no_write 'a recent release is not recovered'
	setup_review_case
	TEST_COMMENTS=$(pages "$(release_comment blocked)" \
		"$(comment 6506414999 2026-10-29T19:32:30Z COLLABORATOR runner1 'DISPATCH_LEASE phase=terminal expires_at=0')")
	run_pass
	assert_no_write 'a terminal-blocker release remains held'
	setup_review_case
	TEST_PRS=$(pages "$TEST_LIVE_PR" "$(pr_json 901 true origin:worker 'Ref #501')")
	run_pass
	assert_no_write 'multiple linked worker drafts are ambiguous'
	setup_review_case
	TEST_TIMELINE=$(pages "$(label_event 2026-10-29T19:32:10Z human status:in-review)")
	run_pass
	assert_no_write 'a human review label is not a worker projection'
	for change in '.author_association = "NONE"' '.user.login = "other"' \
		'.updated_at = "2026-10-29T20:00:00Z"'; do
		setup_review_case
		TEST_COMMENTS=$(printf '%s' "$TEST_COMMENTS" | jq -c ".[0][1] |= ($change)")
		run_pass
		assert_no_write "terminal lease evidence must be trusted and unchanged: ${change}"
	done
	setup_review_case
	TEST_LATE_COMMENTS=$(printf '%s' "$TEST_COMMENTS" | jq -c --argjson c \
		"$(comment 6506415200 2026-10-29T19:50:00Z MEMBER runner1 'DISPATCH_CLAIM nonce=new-owner')" \
		'.[0] += [$c]')
	run_pass
	assert_no_write 'a claim arriving during the live PR/issue reads prevents restoration'
	setup_review_case
	TEST_TIMELINE_ADVANCE=10000
	run_pass
	assert_no_write 'a deadline crossed while reading review evidence prevents restoration' 3
	# Rotation is symmetric: a partial review pass yields to blocks next time.
	: >"$API_LOG"
	TEST_TIMELINE_ADVANCE=0
	rm -f "$CLOCK_FILE"
	run_pass
	if [[ "$(sed -n '1p' "$API_LOG")" == *'labels=status%3Ablocked'* ]]; then
		pass 'partial in-review pass rotates back to blocked next sweep'
	else
		fail 'partial in-review pass rotates back to blocked next sweep'
	fi
	setup_review_case
	TEST_ISSUES=$(pages "$(issue_json 'status:blocked,auto-dispatch' runner1)")
	TEST_LIVE_PR=$(printf '%s' "$TEST_LIVE_PR" | jq -c '.body = "Resolves #501"')
	TEST_PRS=$(pages "$TEST_LIVE_PR")
	TEST_TIMELINE=$(pages "$(label_event 2026-10-29T19:32:10Z runner1 status:blocked)")
	TEST_TIMELINE_ADVANCE=10000
	run_pass
	assert_no_write 'blocked backlog can exhaust the first share without a write' 3
	TEST_TIMELINE=$(pages "$(label_event 2026-10-29T19:32:10Z runner1 status:in-review)")
	TEST_TIMELINE_ADVANCE=0
	rm -f "$CLOCK_FILE"
	run_pass
	assert_restored "501 ${SLUG} available --add-label auto-dispatch --remove-assignee runner1" \
		'review recovery runs before the blocked backlog on the next sweep'
	return 0
}

# GH#42295: in-review checkpoints whose attempt ended without CLAIM_RELEASED.
setup_attempt_end_case() {
	local lease="$1" login="${2:-runner1}"
	setup_review_case
	TEST_COMMENTS=$(pages \
		"$(comment 6506414000 2026-10-29T19:20:00Z COLLABORATOR runner1 'Dispatching worker for #501')" \
		"$(comment 6506414999 2026-10-29T19:32:30Z COLLABORATOR "$login" "$lease")")
	return 0
}

test_attempt_end_recovery() {
	local want="501 ${SLUG} available --add-label auto-dispatch --remove-assignee runner1"
	setup_attempt_end_case 'DISPATCH_LEASE phase=terminal expires_at=0'
	run_pass
	assert_restored "$want" 'shape A: terminal lease without release is restored' 6506414999
	setup_attempt_end_case 'DISPATCH_LEASE phase=ready expires_at=1793000000'
	run_pass
	assert_restored "$want" 'shape B: expired ready lease without release is restored' 6506414999
	setup_attempt_end_case 'DISPATCH_LEASE phase=terminal expires_at=0' other
	run_pass
	assert_no_write 'terminal lease from a different login is not recovered'
	setup_attempt_end_case 'DISPATCH_LEASE phase=ready expires_at=9999999999'
	run_pass
	assert_no_write 'unexpired ready lease is not recovered'
	setup_attempt_end_case 'DISPATCH_LEASE phase=ready expires_at=1793329500'
	run_pass
	assert_no_write 'ready lease inside the grace period is not recovered'
	setup_attempt_end_case 'DISPATCH_LEASE phase=terminal expires_at=0'
	TEST_COMMENTS=$(printf '%s' "$TEST_COMMENTS" | jq -c --argjson c \
		"$(comment 6506415200 2026-10-29T19:40:00Z COLLABORATOR runner1 'DISPATCH_CLAIM nonce=later')" \
		'.[0] += [$c]')
	run_pass
	assert_no_write 'a claim after the terminal lease is not recovered'
	setup_attempt_end_case 'DISPATCH_LEASE phase=terminal expires_at=0'
	TEST_COMMENTS=$(printf '%s' "$TEST_COMMENTS" | jq -c --argjson c \
		"$(release_comment blocked | jq -c '.id = 6506414500 | .created_at = "2026-10-29T19:25:00Z" | .updated_at = "2026-10-29T19:26:00Z"')" \
		'.[0] += [$c]')
	run_pass
	assert_no_write 'an edited release in the current attempt is not treated as absent'
	return 0
}

# GH#42493: intentionally held/protected draft PRs must stay untouched in both
# status:in-review and status:blocked paths, including TOCTOU live PR label
# additions and multi-draft ambiguity when one draft is held.
test_protected_draft_pr_stays_untouched() {
	local label=""
	for label in hold-for-review needs-maintainer-review no-auto-dispatch no-takeover \
		persistent release-approval-required origin:interactive; do
		setup_attempt_end_case 'DISPATCH_LEASE phase=terminal expires_at=0'
		TEST_LIVE_PR=$(printf '%s' "$TEST_LIVE_PR" | jq -c --arg l "$label" '.labels += [{name: $l}]')
		TEST_PRS=$(pages "$TEST_LIVE_PR")
		run_pass
		assert_no_write "in-review attempt-end draft with PR label [${label}] stays untouched"
	done
	# status:in-review with CLAIM_RELEASED + held draft PR
	setup_review_case
	TEST_LIVE_PR=$(printf '%s' "$TEST_LIVE_PR" | jq -c '.labels += [{name: "hold-for-review"}]')
	TEST_PRS=$(pages "$TEST_LIVE_PR")
	run_pass
	assert_no_write 'in-review CLAIM_RELEASED draft with PR label [hold-for-review] stays untouched'
	# status:blocked with held draft PR
	reset_case
	TEST_PRS=$(pages "$(pr_json 900 true 'origin:worker,hold-for-review' 'Resolves #501')")
	run_pass
	assert_no_write 'status:blocked draft with PR label [hold-for-review] stays untouched'
	# TOCTOU: protective label applied to PR between list read and live re-read
	setup_attempt_end_case 'DISPATCH_LEASE phase=terminal expires_at=0'
	TEST_LIVE_PR=$(printf '%s' "$TEST_LIVE_PR" | jq -c '.labels += [{name: "hold-for-review"}]')
	run_pass
	assert_no_write 'live PR gaining [hold-for-review] before review-evidence check stays untouched'
	# Ambiguity: one held draft + one unheld draft for the same issue stay ambiguous
	setup_attempt_end_case 'DISPATCH_LEASE phase=terminal expires_at=0'
	TEST_PRS=$(pages "$TEST_LIVE_PR" "$(pr_json 901 true 'origin:worker,hold-for-review' 'Resolves #501')")
	run_pass
	assert_no_write 'held draft plus unheld draft for same issue remain ambiguous'
	# Handed-over interactive draft (origin:worker + origin:interactive + origin:worker-takeover)
	# stays eligible (matching pr-checkpoint-target-lib.sh).
	setup_attempt_end_case 'DISPATCH_LEASE phase=terminal expires_at=0'
	TEST_LIVE_PR=$(printf '%s' "$TEST_LIVE_PR" | jq -c '.labels += [{name: "origin:interactive"}, {name: "origin:worker-takeover"}]')
	TEST_PRS=$(pages "$TEST_LIVE_PR")
	run_pass
	assert_restored "501 ${SLUG} available --add-label auto-dispatch --remove-assignee runner1" \
		'handed-over interactive draft with origin:worker-takeover remains eligible' 6506414999
	return 0
}

# From PR #36031: exercise the real cadence functions. Runs last because it
# sources pulse-wrapper-cycle.sh and replaces the pass with a recorder.
test_cycle_stamp_behavior() {
	local stamp="" rc=0 now=""
	# shellcheck source=../pulse-wrapper-cycle.sh
	source "$CYCLE_FILE"
	HOME="${TEST_ROOT}/home"
	mkdir -p "${HOME}/.aidevops/cache"
	stamp="${HOME}/.aidevops/cache/draft-checkpoint-unblock-complete/owner__repo"
	_file_mtime_epoch() {
		local file="$1"
		if [[ -f "$file" ]]; then date +%s; else printf '0\n'; fi
		return 0
	}
	reconcile_stale_blocked_issues() { return 0; }
	_pm_reconcile_partial_continuations() { return 0; }
	_pm_reconcile_draft_checkpoint_blocks() {
		printf '%s\n' "$*" >>"${TEST_ROOT}/cycle"
		return "${CYCLE_RC:-0}"
	}
	now=$(date +%s)
	_pulse_stale_blocked_sweep_repo owner/repo "$((now + 60))" "$((now + 60))" 1800 "$now" || rc=$?
	[[ "$rc" -eq 0 && -f "$stamp" ]] && pass "a complete pass writes its own stamp" ||
		fail "a complete pass writes its own stamp" "rc=${rc}"
	_pulse_stale_blocked_sweep_repo owner/repo "$((now + 60))" "$((now + 60))" 1800 "$now" || true
	[[ "$(wc -l <"${TEST_ROOT}/cycle" | tr -d ' ')" == "1" ]] && pass "a fresh stamp skips the pass" ||
		fail "a fresh stamp skips the pass"
	rm -f "$stamp"
	if _pulse_stale_blocked_repo_all_fresh owner/repo 1800 "$now"; then
		fail "a missing unblock stamp keeps the repo due"
	else
		pass "a missing unblock stamp keeps the repo due"
	fi
	for CYCLE_RC in 3 1; do
		rc=0
		_pulse_stale_blocked_sweep_repo owner/repo "$((now + 60))" "$((now + 60))" 1800 "$now" || rc=$?
		[[ "$rc" -eq "$CYCLE_RC" && ! -f "$stamp" ]] && pass "pass rc ${CYCLE_RC} propagates and is not stamped" ||
			fail "pass rc ${CYCLE_RC} propagates and is not stamped" "rc=${rc}"
	done
	unset CYCLE_RC
	return 0
}

test_cycle_wiring() {
	local sweep="" all_fresh="" passes=""
	local stale_file="${SCRIPT_DIR_TEST}/../pulse-wrapper-cycle-stale-blocked.sh"
	sweep=$(awk '/^_pulse_stale_blocked_sweep_repo\(\)/,/^}/' "$stale_file")
	all_fresh=$(awk '/^_pulse_stale_blocked_repo_all_fresh\(\)/,/^}/' "$stale_file")
	passes=$(grep -E '^_PULSE_STALE_BLOCKED_OPTIONAL_PASSES=' "$stale_file")
	if [[ "$passes" == *"_pm_reconcile_draft_checkpoint_blocks:draft-checkpoint-unblock-complete"* &&
		"$sweep" == *"in \$_PULSE_STALE_BLOCKED_OPTIONAL_PASSES"* &&
		"$all_fresh" == *"draft-checkpoint-unblock-complete"* ]] &&
		grep -Eq '^source ".*/pulse-draft-checkpoint-unblock\.sh"$' "${SCRIPT_DIR_TEST}/../pulse-merge.sh"; then
		pass "the pass is sourced by pulse-merge.sh and scheduled with its own cadence stamp"
	else
		fail "the pass is sourced by pulse-merge.sh and scheduled with its own cadence stamp"
	fi
	return 0
}

main() {
	setup_test_env
	trap teardown_test_env EXIT
	# shellcheck source=../pulse-draft-checkpoint-unblock.sh
	source "$MODULE_FILE"
	test_restores_worker_complete_projection
	test_restores_clean_release_unassigned
	test_restores_url_closing_reference
	test_terminal_lease_after_release_is_not_owner
	test_terminal_blocker_release_stays_blocked
	test_later_owner_event_stays_blocked
	test_untrusted_release_stays_blocked
	test_large_timeline_is_read_from_stdin
	test_label_actor_or_window_mismatch_stays_blocked
	test_protected_or_ineligible_issue_stays_blocked
	test_pr_shape_mismatch_stays_blocked
	test_pr_target_branch_guard
	test_idempotent_and_capped
	test_unreadable_reads_fail_closed
	test_deadline_and_listing_cost
	test_hard_stop_during_last_candidate
	test_pass_summary_logged
	test_rotation_resumes_after_cursor
	test_status_and_comment_failures
	test_cycle_wiring
	test_release_pattern_tracks_continuation_helper
	test_review_checkpoint_recovery
	test_attempt_end_recovery
	test_protected_draft_pr_stays_untouched
	test_cycle_stamp_behavior
	printf '\n%d tests, %d failed\n' "$TESTS_RUN" "$TESTS_FAILED"
	[[ "$TESTS_FAILED" -eq 0 ]] || return 1
	return 0
}

main "$@"
