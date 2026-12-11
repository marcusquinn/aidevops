#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Regression tests for date-gated review:YYYY-MM-DD hold labels (GH#42612).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

print_result() {
	local name="$1" rc="$2" detail="${3:-}"
	if [[ "$rc" -eq 0 ]]; then
		PASS=$((PASS + 1))
		printf 'PASS: %s\n' "$name"
	else
		FAIL=$((FAIL + 1))
		printf 'FAIL: %s%s\n' "$name" "${detail:+ ($detail)}"
	fi
	return 0
}

assert_eq() {
	local name="$1" expected="$2" actual="$3"
	if [[ "$expected" == "$actual" ]]; then
		print_result "$name" 0
	else
		print_result "$name" 1 "expected='${expected}' actual='${actual}'"
	fi
	return 0
}

test_hold_marker_lib() {
	# shellcheck source=../issue-hold-marker-lib.sh
	source "${SCRIPT_DIR}/issue-hold-marker-lib.sh"
	local now=1768435200 # 2026-01-15T00:00:00Z
	local state="" rc=0

	issue_labels_csv_have_review_date ",auto-dispatch,review:2026-12-15," && rc=0 || rc=$?
	assert_eq "csv detects review:YYYY-MM-DD" 0 "$rc"
	issue_labels_csv_have_human_hold ",auto-dispatch,review:2026-12-15," && rc=0 || rc=$?
	assert_eq "csv counts review:YYYY-MM-DD as human hold" 0 "$rc"
	issue_labels_csv_have_review_date ",review:approve,review:feedback,review:decline," && rc=0 || rc=$?
	assert_eq "csv ignores triage review:approve/feedback/decline" 1 "$rc"

	state=$(issue_review_date_state '["enhancement","review:approve"]' "$now")
	assert_eq "state ignores non-date review labels" "none" "$state"
	state=$(issue_review_date_state '[{"name":"hold-for-review"},{"name":"review:2026-01-20"}]' "$now")
	assert_eq "state reports pending for future date" "pending 1768867200 2026-01-20" "$state"
	state=$(issue_review_date_state '["review:2026-01-15"]' "$now")
	assert_eq "state reports due on exact UTC date" "due 1768435200 2026-01-15" "$state"
	state=$(issue_review_date_state '["review:2026-01-10","review:2026-01-25"]' "$now")
	assert_eq "state selects latest date when multiple review labels exist" "pending 1769299200 2026-01-25" "$state"
	state=$(issue_review_date_state '["review:2024-02-29"]' "$now")
	assert_eq "state accepts valid leap day" "due 1709164800 2024-02-29" "$state"
	state=$(issue_review_date_state '["review:2026-02-30"]' "$now")
	assert_eq "state fails closed on impossible calendar date (Feb 30)" "invalid 0 -" "$state"
	state=$(issue_review_date_state '["review:2026-02-29"]' "$now")
	assert_eq "state fails closed on non-leap Feb 29" "invalid 0 -" "$state"
	rc=0
	issue_review_date_state 'not-json' "$now" >/dev/null 2>&1 || rc=$?
	assert_eq "state returns 2 on unreadable JSON" 2 "$rc"
	return 0
}

test_dispatch_and_merge_blocks() {
	local out="" rc=0
	out=$(
		# shellcheck source=../dispatch-dedup-assignment.sh
		source "${SCRIPT_DIR}/dispatch-dedup-assignment.sh"
		_is_assigned_check_hold_for_review '{"labels":[{"name":"auto-dispatch"},{"name":"review:2026-12-15"}]}' 42 owner/repo
	) || rc=$?
	assert_eq "dispatch blocks standalone future review:YYYY-MM-DD" "0|HOLD_FOR_REVIEW_BLOCKED (label=review:2026-12-15)" "${rc}|${out}"

	rc=0
	out=$(
		# shellcheck source=../dispatch-dedup-assignment.sh
		source "${SCRIPT_DIR}/dispatch-dedup-assignment.sh"
		_is_assigned_check_hold_for_review '{"labels":[{"name":"auto-dispatch"},{"name":"review:2020-01-01"}]}' 42 owner/repo
	) || rc=$?
	assert_eq "dispatch still blocks past review:YYYY-MM-DD until reviewed" "0|HOLD_FOR_REVIEW_BLOCKED (label=review:2020-01-01)" "${rc}|${out}"

	rc=0
	out=$(
		# shellcheck source=../dispatch-dedup-assignment.sh
		source "${SCRIPT_DIR}/dispatch-dedup-assignment.sh"
		_is_assigned_check_hold_for_review '{"labels":[{"name":"auto-dispatch"},{"name":"review:approve"},{"name":"review:feedback"}]}' 42 owner/repo
	) || rc=$?
	assert_eq "dispatch allows triage review:approve and review:feedback" "1|" "${rc}|${out}"

	rc=0
	out=$(
		# shellcheck source=../dispatch-dedup-assignment.sh
		source "${SCRIPT_DIR}/dispatch-dedup-assignment.sh"
		_is_assigned_check_hold_for_review 'invalid-json' 42 owner/repo
	) || rc=$?
	if [[ "$rc" -eq 0 && "$out" == GUARD_UNCERTAIN* ]]; then
		print_result "dispatch fails closed on malformed JSON" 0
	else
		print_result "dispatch fails closed on malformed JSON" 1 "rc=${rc} out=${out}"
	fi

	rc=0
	(
		LOGFILE="/dev/null"
		# shellcheck source=../pulse-dispatch-large-file-gate.sh
		source "${SCRIPT_DIR}/pulse-dispatch-large-file-gate.sh"
		gh_issue_view() { printf '{"labels":[{"name":"file-size-debt"},{"name":"review:2026-12-15"}]}\n'; }
		_large_file_gate_open_debt_preserves_state 99 owner/repo
	) || rc=$?
	assert_eq "large-file gate preserves open debt issue with review:YYYY-MM-DD" 0 "$rc"

	rc=0
	(
		LOGFILE="/dev/null"
		# shellcheck source=../pulse-merge.sh
		source "${SCRIPT_DIR}/pulse-merge.sh"
		_pm_labels_have_review_date "origin:worker,review:2026-12-15" || exit 1
		_pm_pr_labels_mark_intentional_followup "origin:worker,review:2026-12-15" || exit 1
		! _pm_labels_have_review_date "origin:worker,review:approve,review:decline" || exit 1
	) || rc=$?
	assert_eq "pulse-merge recognises review:YYYY-MM-DD and ignores triage labels" 0 "$rc"
	return 0
}

test_tbr_verdict() {
	local status=0
	if ! (
		# shellcheck source=../terminal-blocker-recovery-helper.sh
		source "${SCRIPT_DIR}/terminal-blocker-recovery-helper.sh"
		TBR_ROOT="${TEST_ROOT}/tbr-verdict"
		TBR_REPOS_JSON="${TEST_ROOT}/repos-verdict.json"
		export TERMINAL_BLOCKER_SELF_LOGIN=maint
		_tbr_start_budget || exit 1
		_tbr_init_dirs || exit 1

		local now_before=1768435200 # 2026-01-15T00:00:00Z
		local now_due=1768867200    # 2026-01-20T00:00:00Z
		local now_plus_24h=1768953600 # 2026-01-21T00:00:00Z
		local events_paired="" events_other="" events_invalid="" events_multi=""
		local comments_empty='[[]]' comments_reply="" comments_receipt="" comments_untrusted=""
		local out=""

		events_paired='[[{"event":"labeled","label":{"name":"hold-for-review"},"actor":{"login":"maint"},"created_at":"2026-01-10T00:00:00Z"},{"event":"labeled","label":{"name":"review:2026-01-20"},"actor":{"login":"maint"},"created_at":"2026-01-10T00:01:00Z"}]]'
		events_other='[[{"event":"labeled","label":{"name":"review:2026-01-20"},"actor":{"login":"peer"},"created_at":"2026-01-10T00:01:00Z"}]]'
		events_invalid='[[{"event":"labeled","label":{"name":"hold-for-review"},"actor":{"login":"maint"},"created_at":"2026-01-10T00:00:00Z"},{"event":"labeled","label":{"name":"review:2026-02-30"},"actor":{"login":"maint"},"created_at":"2026-01-10T00:01:00Z"}]]'
		events_multi='[[{"event":"labeled","label":{"name":"review:2026-01-14"},"actor":{"login":"maint"},"created_at":"2026-01-10T00:01:00Z"},{"event":"labeled","label":{"name":"review:2026-01-20"},"actor":{"login":"maint"},"created_at":"2026-01-10T00:02:00Z"}]]'

		# 1. Future date suppresses unexplained_hold and returns due epoch for memo.
		out=$(_tbr_hold_verdict "$events_paired" "$comments_empty" maint 0 "$now_before" '["hold-for-review","review:2026-01-20"]' maint)
		[[ "$out" == $'none\t0\t1768867200' ]] || { printf 'future failed: %s\n' "$out" >&2; exit 1; }

		# 2. Early maintainer human reply still wakes immediately via answered_hold.
		comments_reply='[[{"id":901,"user":{"login":"maint"},"author_association":"OWNER","created_at":"2026-01-12T00:00:00Z","body":"Reviewing early: proceed."}]]'
		out=$(_tbr_hold_verdict "$events_paired" "$comments_reply" maint 0 "$now_before" '["hold-for-review","review:2026-01-20"]' maint)
		[[ "$out" == $'answered\t901\t0' ]] || { printf 'early reply failed: %s\n' "$out" >&2; exit 1; }

		# 3. Due date wakes review_date_due for the labeling actor.
		out=$(_tbr_hold_verdict "$events_paired" "$comments_empty" maint 0 "$now_due" '["hold-for-review","review:2026-01-20"]' maint)
		[[ "$out" == $'review_date_due\t0\t0\t2026-01-20' ]] || { printf 'due failed: %s\n' "$out" >&2; exit 1; }

		# 4. Trusted receipt after label event suppresses repeat queueing.
		comments_receipt='[[{"id":902,"user":{"login":"maint"},"author_association":"OWNER","created_at":"2026-01-20T01:00:00Z","body":"<!-- aidevops:review-date-checked:2026-01-20 -->\nChecked."}]]'
		out=$(_tbr_hold_verdict "$events_paired" "$comments_receipt" maint 0 "$now_due" '["hold-for-review","review:2026-01-20"]' maint)
		[[ "$out" == $'none\t0\t0' ]] || { printf 'receipt suppression failed: %s\n' "$out" >&2; exit 1; }

		# 5. Untrusted fake receipt cannot suppress due review (#aidevops:trust-boundary).
		comments_untrusted='[[{"id":903,"user":{"login":"outsider"},"author_association":"NONE","created_at":"2026-01-20T01:00:00Z","body":"<!-- aidevops:review-date-checked:2026-01-20 -->"}]]'
		out=$(_tbr_hold_verdict "$events_paired" "$comments_untrusted" maint 0 "$now_due" '["hold-for-review","review:2026-01-20"]' maint)
		[[ "$out" == $'review_date_due\t0\t0\t2026-01-20' ]] || { printf 'untrusted receipt bypass: %s\n' "$out" >&2; exit 1; }

		# 6. Peer-applied standalone review:YYYY-MM-DD: repo owner waits 24h fallback, then wakes.
		out=$(_tbr_hold_verdict "$events_other" "$comments_empty" maint 0 "$now_due" '["review:2026-01-20"]' maint)
		[[ "$out" == $'none\t0\t1768953600' ]] || { printf 'owner fallback wait failed: %s\n' "$out" >&2; exit 1; }
		out=$(_tbr_hold_verdict "$events_other" "$comments_empty" maint 0 "$now_plus_24h" '["review:2026-01-20"]' maint)
		[[ "$out" == $'review_date_due\t0\t0\t2026-01-20' ]] || { printf 'owner fallback wake failed: %s\n' "$out" >&2; exit 1; }
		out=$(_tbr_hold_verdict "$events_other" "$comments_empty" thirdparty 0 "$now_plus_24h" '["review:2026-01-20"]' maint)
		[[ "$out" == $'none\t0\t0' ]] || { printf 'unrelated runner woke: %s\n' "$out" >&2; exit 1; }

		# 7. Impossible calendar date fails closed (falls through to unexplained_hold when aged).
		out=$(_tbr_hold_verdict "$events_invalid" "$comments_empty" maint 0 "$now_before" '["hold-for-review","review:2026-02-30"]' maint)
		[[ "$out" == $'unexplained\t0\t0' ]] || { printf 'invalid date did not fall through: %s\n' "$out" >&2; exit 1; }

		# 8. Multiple valid dates use the latest date.
		out=$(_tbr_hold_verdict "$events_multi" "$comments_empty" maint 0 "$now_before" '["review:2026-01-14","review:2026-01-20"]' maint)
		[[ "$out" == $'none\t0\t1768867200' ]] || { printf 'multi date failed: %s\n' "$out" >&2; exit 1; }
		exit 0
	); then
		status=1
	fi
	print_result "terminal-blocker-recovery verdicts handle review:YYYY-MM-DD park, wake, receipts, fallback, and invalid dates" "$status"
	return 0
}

test_tbr_discovery_and_intake() {
	local status=0
	if ! (
		# shellcheck source=../terminal-blocker-recovery-helper.sh
		source "${SCRIPT_DIR}/terminal-blocker-recovery-helper.sh"
		TBR_ROOT="${TEST_ROOT}/tbr-disc"
		TBR_REPOS_JSON="${TEST_ROOT}/repos-disc.json"
		export TERMINAL_BLOCKER_SELF_LOGIN=maint
		_tbr_start_budget || exit 1
		_tbr_init_dirs || exit 1
		jq -nc '{initialized_repos:[{slug:"maint/repo",pulse:true}]}' >"$TBR_REPOS_JSON"

		local fix="${TEST_ROOT}/disc-fix" out="" rc=0
		mkdir -p "$fix"
		jq -nc '[{"data":{"repository":{"issues":{"nodes":[],"pageInfo":{"hasNextPage":false,"endCursor":null}},"reviewLabels":{"nodes":[
			{"name":"review:approve","issues":{"nodes":[{"number":50,"updatedAt":"2026-01-10T00:00:00Z","labels":{"nodes":[{"name":"review:approve"}],"pageInfo":{"hasNextPage":false}}}],"pageInfo":{"hasNextPage":false}}},
			{"name":"review:2026-01-20","issues":{"nodes":[{"number":80,"updatedAt":"2026-01-10T00:00:00Z","labels":{"nodes":[{"name":"review:2026-01-20"}],"pageInfo":{"hasNextPage":false}}}],"pageInfo":{"hasNextPage":false}}}
		],"pageInfo":{"hasNextPage":false}}}}}]' >"${fix}/holds.json"
		jq -nc '{"state":"open","title":"Standalone review date","body":"","updated_at":"2026-01-10T00:00:00Z","labels":[{"name":"review:2026-01-20"}]}' >"${fix}/issue-80.json"
		jq -nc '[[{"event":"labeled","label":{"name":"review:2026-01-20"},"actor":{"login":"maint"},"created_at":"2026-01-10T00:00:00Z"}]]' >"${fix}/events-80.json"
		printf '[[]]\n' >"${fix}/comments-80.json"
		gh() {
			case "$*" in
			*"label=hold-for-review"*) jq -c . "${fix}/holds.json" ;;
			*"/issues/80/events"*) jq -c . "${fix}/events-80.json" ;;
			*"/issues/80/comments"*) jq -c . "${fix}/comments-80.json" ;;
			*"/issues/80"*) jq -c . "${fix}/issue-80.json" ;;
			*) return 1 ;;
			esac
		}
		_tbr_run_stage() { shift; "$@"; return $?; }
		tbr_discover() { return 0; }
		tbr_discover_holds 2>/dev/null || exit 1
		[[ ! -f "${TBR_ROOT}/queue/maint--repo--50.json" ]] || { printf 'review:approve was queued\n' >&2; exit 1; }
		[[ "$(jq -r '.intake + " " + .review_date' "${TBR_ROOT}/queue/maint--repo--80.json")" == "review_date_due 2026-01-20" ]] || exit 1
		# Rearm skips review_date_due completely.
		out=$(tbr_main rearm 2>/dev/null) || exit 1
		[[ -z "$out" ]] || exit 1
		# Supervisor check prints review_date_due with review_date and empty local_excerpts.
		out=$(_tbr_check_entry "${TBR_ROOT}/queue/maint--repo--80.json" 2>/dev/null) || exit 1
		jq -e '.intake == "review_date_due" and .review_date == "2026-01-20" and .local_excerpts == []' <<<"$out" >/dev/null || exit 1
		# Removing review:2026-01-20 retires the queue entry.
		jq -nc '{"state":"open","title":"Standalone review date","body":"","updated_at":"2026-01-20T02:00:00Z","labels":[{"name":"status:available"}]}' >"${fix}/issue-80.json"
		_tbr_check_entry "${TBR_ROOT}/queue/maint--repo--80.json" >/dev/null 2>&1 || rc=$?
		[[ "$rc" -eq 1 && ! -f "${TBR_ROOT}/queue/maint--repo--80.json" ]] || exit 1
		# _TBR_OTHER_HOLDS_JQ protects review:YYYY-MM-DD from unclassified/rearm release.
		jq -e --arg blocked status:blocked "${_TBR_OTHER_HOLDS_JQ}"'(["status:blocked","review:2026-12-15"] | other_holds($blocked) | length) == 1' <<<'null' >/dev/null || exit 1
		jq -e --arg blocked status:blocked "${_TBR_OTHER_HOLDS_JQ}"'(["status:blocked","review:approve"] | other_holds($blocked) | length) == 0' <<<'null' >/dev/null || exit 1
		exit 0
	); then
		status=1
	fi
	print_result "terminal-blocker-recovery discovery queues review_date_due, skips rearm, and retires on removal" "$status"
	return 0
}

test_maintainer_decisions_classify() {
	local status=0
	if ! (
		# Extract MD_CLASSIFY_JQ without running main().
		local helper_lib="${TEST_ROOT}/md-lib.sh"
		sed -e "s|^SCRIPT_DIR=.*|SCRIPT_DIR=\"${SCRIPT_DIR}\"|" -e '$d' \
			"${SCRIPT_DIR}/maintainer-decisions-helper.sh" >"$helper_lib"
		# shellcheck source=/dev/null
		source "$helper_lib"
		local now=1768435200 # 2026-01-15T00:00:00Z
		local out=""

		# Future review:2026-01-20 with hold-for-review -> parked with review_date.
		out=$(jq -cn '{number:42505,title:"Start-gated child",url:"https://example.invalid/42505",createdAt:"2026-01-10T00:00:00Z",labels:[{name:"hold-for-review"},{name:"review:2026-01-20"}],comments:[]}' |
			jq -c --arg repo owner/repo --arg now "$now" --argjson local null "$MD_CLASSIFY_JQ")
		jq -e '.kind == "parked" and .review_date == "2026-01-20" and .reason == "review:2026-01-20"' <<<"$out" >/dev/null || { printf 'future parked failed: %s\n' "$out" >&2; exit 1; }

		# Past/due review:2026-01-10 -> not parked (manual), surfaces review_date.
		out=$(jq -cn '{number:42505,title:"Start-gated child",url:"https://example.invalid/42505",createdAt:"2026-01-01T00:00:00Z",labels:[{name:"hold-for-review"},{name:"review:2026-01-10"}],comments:[]}' |
			jq -c --arg repo owner/repo --arg now "$now" --argjson local null "$MD_CLASSIFY_JQ")
		jq -e '.kind == "manual" and .review_date == "2026-01-10" and .reason == "review:2026-01-10"' <<<"$out" >/dev/null || { printf 'due not-parked failed: %s\n' "$out" >&2; exit 1; }

		# Early maintainer reply on a future review:2026-01-20 with an existing ask -> replied (not hidden as parked).
		out=$(jq -cn '{number:42505,title:"Start-gated child",url:"https://example.invalid/42505",createdAt:"2026-01-01T00:00:00Z",labels:[{name:"hold-for-review"},{name:"review:2026-01-20"}],comments:[
			{author:{login:"bot"},authorAssociation:"OWNER",createdAt:"2026-01-10T00:00:00Z",body:"**Still needed (owner: maintainer)**: review early?\n<!-- aidevops:sig -->"},
			{author:{login:"maint"},authorAssociation:"OWNER",createdAt:"2026-01-12T00:00:00Z",body:"Yes, review early."}
		]}' | jq -c --arg repo owner/repo --arg now "$now" --argjson local null "$MD_CLASSIFY_JQ")
		jq -e '.kind == "replied" and .review_date == "2026-01-20"' <<<"$out" >/dev/null || { printf 'early reply classify failed: %s\n' "$out" >&2; exit 1; }
		exit 0
	); then
		status=1
	fi
	print_result "maintainer-decisions-helper parks future review:YYYY-MM-DD, surfaces due dates, and keeps early replies visible" "$status"
	return 0
}

test_hold_marker_lib
test_dispatch_and_merge_blocks
test_tbr_verdict
test_tbr_discovery_and_intake
test_maintainer_decisions_classify

printf '\nSummary: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
