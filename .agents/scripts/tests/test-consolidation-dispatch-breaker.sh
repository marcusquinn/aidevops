#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Resolving-PR, bot-comment and terminal-breaker tests (t2152, t2161)
# Sourced by test-consolidation-dispatch.sh (not run directly).

# ----------------------------------------------------------------------
# t2161 regression tests — in-flight PR skip safety net
#
# Reference evidence: GH#19448 → #19469 → #19471 cascade on 2026-04-17.
# A contributor runner on pre-t2144 code falsely tripped consolidation
# on #19448 (THRESHOLD=2 satisfied by two ~530-char WORKER_SUPERSEDED
# bodies that bypassed the stale `^(\*\*)?Stale assignment recovered`
# anchor) while PR #19466 was already mergeable. Result: #19469 created;
# the consolidation worker then created #19471 — 5 seconds AFTER #19466
# merged. t2144 fixed the filter; t2161 adds defence-in-depth so the
# cascade is blocked even if version drift re-introduces the regression.
# ----------------------------------------------------------------------

# Helper: PR list payload with one open PR whose body resolves the parent.
fixture_open_pr_resolving() {
	local parent_num="$1"
	jq -n --arg n "$parent_num" '
		[
			{
				"number": 19466,
				"body": ("## Summary\n\nFix the thing.\n\nResolves #" + $n + "\n\n## Testing\n...")
			}
		]
	'
}

# Helper: PR list payload with one open PR that only MENTIONS the parent
# (bare `#N`, or a keyword pointing at a longer issue number).
fixture_open_pr_non_closing() {
	local parent_num="$1"
	jq -n --arg n "$parent_num" '
		[
			{
				"number": 19467,
				"body": ("## Summary\n\nDocs-only follow-up that mentions #" + $n + " for context.\n\nFor #" + $n + "1\n\n## Testing\n...")
			}
		]
	'
}

# Helper: PR list payload with one open PR that references the parent with a
# non-closing in-flight keyword (GH#33284: `For #N` / `Ref #N`).
fixture_open_pr_inflight_keyword() {
	local parent_num="$1"
	local keyword="$2"
	jq -n --arg n "$parent_num" --arg k "$keyword" '
		[
			{
				"number": 19468,
				"body": ("## Summary\n\nData for a held parent.\n\n" + $k + " #" + $n + "\n\n## Testing\n...")
			}
		]
	'
}

# t2161 A1 regression: helper returns 0 when an open PR has Resolves #N.
test_resolving_pr_helper_detects_closing_keyword() {
	setup_gh_stub
	GH_PR_LIST_RESOLVING_JSON=$(fixture_open_pr_resolving 19448)
	export GH_PR_LIST_RESOLVING_JSON

	if _consolidation_resolving_pr_exists 19448 "marcusquinn/aidevops"; then
		print_result "t2161: helper detects open PR with Resolves keyword" 0
	else
		print_result "t2161: helper detects open PR with Resolves keyword" 1 \
			"_consolidation_resolving_pr_exists returned 1 with closing keyword present"
	fi

	teardown_gh_stub
	return 0
}

# t2161 A1 regression: helper returns 1 when only bare mentions exist.
# Bare `#N` and `For #N1` (a different issue) must NOT count as in-flight.
test_resolving_pr_helper_ignores_non_closing_reference() {
	setup_gh_stub
	GH_PR_LIST_RESOLVING_JSON=$(fixture_open_pr_non_closing 19448)
	export GH_PR_LIST_RESOLVING_JSON

	if _consolidation_resolving_pr_exists 19448 "marcusquinn/aidevops"; then
		print_result "t2161: helper ignores bare '#N' and 'For #N1' references" 1 \
			"_consolidation_resolving_pr_exists returned 0 for a bare mention"
	else
		print_result "t2161: helper ignores bare '#N' and 'For #N1' references" 0
	fi

	teardown_gh_stub
	return 0
}

# GH#33284: `For #N` / `Ref #N` open PRs are in-flight work on a held parent.
test_resolving_pr_helper_detects_for_ref_keywords() {
	local keyword="" result=0
	for keyword in "For" "Ref" "for"; do
		setup_gh_stub
		GH_PR_LIST_RESOLVING_JSON=$(fixture_open_pr_inflight_keyword 19448 "$keyword")
		export GH_PR_LIST_RESOLVING_JSON
		_consolidation_resolving_pr_exists 19448 "marcusquinn/aidevops" || result=1
		teardown_gh_stub
	done
	print_result "GH#33284: helper treats open 'For #N' / 'Ref #N' PRs as in-flight" "$result"
	return 0
}

# t2161 A2 regression: _issue_needs_consolidation must skip dispatch when
# an in-flight PR resolves the parent — even when the substantive-comment
# count would otherwise meet the threshold. This is the GH#19448 cascade
# scenario: pre-t2144 filter was satisfied (two WORKER_SUPERSEDED bodies
# passed it), PR #19466 was open with `Resolves #19448` — t2161 must
# block consolidation.
test_needs_consolidation_skips_with_inflight_resolving_pr() {
	setup_gh_stub
	# Threshold-meeting fixture (would trip pre-t2144 filter), but t2161's
	# in-flight PR check should fire first and override.
	export ISSUE_CONSOLIDATION_COMMENT_MIN_CHARS=200
	GH_ISSUE_VIEW_LABELS="bug,tier:standard"
	GH_API_COMMENTS_JSON=$(fixture_two_worker_superseded_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	GH_PR_LIST_RESOLVING_JSON=$(fixture_open_pr_resolving 19448)
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON
	export GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON
	export GH_PR_LIST_RESOLVING_JSON

	if _issue_needs_consolidation 19448 "marcusquinn/aidevops"; then
		print_result "t2161: needs_consolidation skips when in-flight PR resolves parent" 1 \
			"_issue_needs_consolidation returned 0 despite open PR with Resolves keyword"
	else
		print_result "t2161: needs_consolidation skips when in-flight PR resolves parent" 0
	fi

	teardown_gh_stub
	return 0
}

# t2152 regression: a single github-actions[bot] comment (type: "Bot", 216 chars)
# at near-creation time must NOT trigger consolidation. Reproduces GH#19415
# (issue #19275 was falsely labeled needs-consolidation with only one bot
# comment). Root cause: pre-t2142 code had no defensive defaults on
# ISSUE_CONSOLIDATION_COMMENT_THRESHOLD — on Bash 5.x, [[ 0 -ge "" ]]
# evaluates TRUE, silently opening the gate for ALL issues.
# This test verifies the current code filters the bot comment correctly
# via both .user.type != "Bot" AND body length < min_chars.
fixture_single_bot_comment_near_creation() {
	cat <<'JSON'
[
  {"user": {"login": "github-actions[bot]", "type": "Bot"}, "created_at": "2026-04-16T11:36:26Z", "body": "<!-- origin-worker-protection-notice -->\nThe `origin:worker` label was removed automatically. This label is reserved for issues created by the automation pipeline and cannot be applied by non-maintainer contributors."}
]
JSON
}

test_single_bot_comment_does_not_trigger_consolidation() {
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,tier:standard,review-followup"
	GH_API_COMMENTS_JSON=$(fixture_single_bot_comment_near_creation)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	GH_PR_LIST_RESOLVING_JSON="[]"
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON
	export GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON
	export GH_PR_LIST_RESOLVING_JSON

	# The single 216-char github-actions[bot] comment (type: Bot) must be
	# excluded by the .user.type != "Bot" filter. substantive_count should
	# be 0, well below threshold=2 → function must return 1.
	if _issue_needs_consolidation 19275 "marcusquinn/aidevops"; then
		print_result "t2152: single bot comment at near-creation time does not trigger consolidation (GH#19415)" 1 \
			"_issue_needs_consolidation returned 0 despite only a single github-actions[bot] comment"
	else
		print_result "t2152: single bot comment at near-creation time does not trigger consolidation (GH#19415)" 0
	fi

	teardown_gh_stub
	return 0
}

# GH#27853: terminal retry breakers with a substantive comment must delegate
# to the existing dispatcher. Existing child/lock tests cover idempotency.
test_terminal_breaker_bridge_delegates_to_dispatcher() {
	setup_gh_stub
	GH_ISSUE_VIEW_TITLE="test: terminal breaker parent"
	GH_ISSUE_VIEW_BODY="Original terminal breaker parent body."
	GH_ISSUE_VIEW_LABELS="bug,tier:standard,needs-maintainer-review"
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments | jq '[.[0]]')
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	GH_PR_LIST_RESOLVING_JSON="[]"
	GH_ISSUE_CREATE_URL="https://github.com/owner/repo/issues/9002"
	export GH_ISSUE_VIEW_TITLE GH_ISSUE_VIEW_BODY GH_ISSUE_VIEW_LABELS
	export GH_API_COMMENTS_JSON GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON
	export GH_PR_LIST_RESOLVING_JSON GH_ISSUE_CREATE_URL

	local rc=0
	_route_terminal_breaker_to_consolidation \
		123 "owner/repo" "fast-fail-hard-stop" "reason=runtime" || rc=$?

	if [[ "$rc" -eq 0 ]] && grep -q 'issue create' "$GH_LOG" 2>/dev/null; then
		print_result "GH#27853: terminal breaker bridge delegates to idempotent dispatcher" 0
	else
		print_result "GH#27853: terminal breaker bridge delegates to idempotent dispatcher" 1 \
			"rc=${rc}; expected gh issue create through _dispatch_issue_consolidation"
	fi

	teardown_gh_stub
	return 0
}

test_terminal_breaker_skips_automation_only_thread() {
	setup_gh_stub
	GH_API_COMMENTS_JSON=$(jq -n --arg body '<!-- triage-escalation --> Automated terminal breaker notice with lots of details and no scope discussion.' \
		'[{user:{login:"maintainer",type:"User"},body:$body}]')
	export GH_API_COMMENTS_JSON

	local rc=0
	_route_terminal_breaker_to_consolidation 123 owner/repo fast-fail-hard-stop || rc=$?
	if [[ "$rc" -eq 0 ]] && ! grep -q 'issue create\|issue edit\|issue comment' "$GH_LOG" &&
		grep -q 'terminal breaker consolidation skipped: no substantive comments' "$LOGFILE"; then
		print_result "GH#33255: automation-only breaker preserves blocked issue without child" 0
	else
		print_result "GH#33255: automation-only breaker preserves blocked issue without child" 1 \
			"rc=${rc}; unexpected issue write or missing skip log"
	fi
	teardown_gh_stub
	return 0
}

test_terminal_breaker_skips_permission_boundary() {
	setup_gh_stub
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments | jq '[.[0]]')
	export GH_API_COMMENTS_JSON

	local rc=0
	_route_terminal_breaker_to_consolidation 123 owner/repo fast-fail-hard-stop "reason=permission_required count=3" || rc=$?
	if [[ "$rc" -eq 0 ]] && ! grep -q 'issue create\|issue edit\|issue comment' "$GH_LOG" &&
		grep -q 'human-owned boundary (permission_required)' "$LOGFILE"; then
		print_result "GH#33940: permission_required breaker never consolidates" 0
	else
		print_result "GH#33940: permission_required breaker never consolidates" 1 \
			"rc=${rc}; unexpected issue write or missing skip log"
	fi
	teardown_gh_stub
	return 0
}

# GH#40722: unavailable permission-hold evidence must leave the caller's routed
# marker unset (nonzero), while a confirmed hold is a completed skip (zero).
test_terminal_breaker_retries_unavailable_permission_evidence() {
	local evidence="" rc=0 result=0
	for evidence in "$_CONSOLIDATION_EVIDENCE_UNAVAILABLE" held; do
		setup_gh_stub
		GH_ISSUE_VIEW_LABELS="bug,tier:standard"
		GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments | jq '[.[0]]')
		export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON
		TEST_PERMISSION_EVIDENCE="$evidence"
		_consolidation_defers_for_permission_hold() {
			_CONSOLIDATION_PERMISSION_EVIDENCE="$TEST_PERMISSION_EVIDENCE"
			return 0
		}
		rc=0
		_route_terminal_breaker_to_consolidation 123 owner/repo fast-fail-hard-stop "reason=runtime" || rc=$?
		if grep -q 'issue create' "$GH_LOG" 2>/dev/null; then
			result=1
		elif [[ "$evidence" != held && "$rc" -eq 0 ]] || [[ "$evidence" == held && "$rc" -ne 0 ]]; then
			result=1
		fi
		teardown_gh_stub
	done
	_consolidation_defers_for_permission_hold() { return 1; }
	print_result "GH#40722: unavailable permission evidence retries the terminal route; a held issue does not" "$result" \
		"unexpected child creation or routed result"
	return 0
}

# GH#40676: the terminal-breaker route applies the ordinary-triage protection
# guards and never takes the consolidation lock for protected issues.
_assert_breaker_skipped() {
	local name="$1"
	local rc="$2"
	local expected_log="$3"
	if [[ "$rc" -eq 0 ]] && ! grep -qE 'issue (create|edit|comment)|label create|lock-acquired' "$GH_LOG" &&
		grep -q "terminal breaker consolidation skipped: ${expected_log}" "$LOGFILE"; then
		print_result "$name" 0
	else
		print_result "$name" 1 "rc=${rc}; unexpected write or missing skip log: $(cat "$LOGFILE")"
	fi
	return 0
}

test_terminal_breaker_skips_protected_issues() {
	local rc=0
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,consolidated"
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON
	_route_terminal_breaker_to_consolidation 123 owner/repo fast-fail-hard-stop || rc=$?
	_assert_breaker_skipped "GH#40676: consolidated issue is skipped by breaker route" "$rc" "already consolidated"
	teardown_gh_stub

	rc=0
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,no-consolidation"
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON
	_route_terminal_breaker_to_consolidation 123 owner/repo fast-fail-hard-stop || rc=$?
	_assert_breaker_skipped "GH#40676: exempt issue is skipped by breaker route" "$rc" "protected from consolidation: exemption label"
	teardown_gh_stub

	rc=0
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug"
	GH_OPEN_ISSUES_JSON=$(printf '%s' '[{"number":200,"body":"Blocked by: #123"}]')
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
	export GH_ISSUE_VIEW_LABELS GH_OPEN_ISSUES_JSON GH_API_COMMENTS_JSON
	_route_terminal_breaker_to_consolidation 123 owner/repo fast-fail-hard-stop || rc=$?
	_assert_breaker_skipped "GH#40676: dependency target is skipped by breaker route" "$rc" "protected from consolidation: dependency target"
	teardown_gh_stub
	return 0
}

test_terminal_breaker_stale_progress_skips() {
	local rc=0 source_name=""
	for source_name in stale-recovery-threshold stale-pr-checkpoint; do
		rc=0
		setup_gh_stub
		GH_ISSUE_VIEW_LABELS="bug"
		GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
		export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON
		_stale_recovery_fetch_comments_pages() { printf '[[]]'; return 0; }
		_stale_recovery_latest_dispatch_ts_from_pages() { printf '2026-01-01T00:00:00Z'; return 0; }
		_stale_recovery_find_merged_pr_since() { printf '77'; return 0; }
		_stale_recovery_launch_failure_runner_from_pages() { return 0; }
		_route_terminal_breaker_to_consolidation 123 owner/repo "$source_name" "STALE_ESCALATED: x" || rc=$?
		_assert_breaker_skipped "GH#40676: ${source_name} with merged PR after claim is skipped" "$rc" "merged PR #77 after latest claim"
		unset -f _stale_recovery_fetch_comments_pages _stale_recovery_latest_dispatch_ts_from_pages \
			_stale_recovery_find_merged_pr_since _stale_recovery_launch_failure_runner_from_pages
		teardown_gh_stub
	done

	rc=0
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug"
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON
	_stale_recovery_fetch_comments_pages() { printf '[[]]'; return 0; }
	_stale_recovery_latest_dispatch_ts_from_pages() { printf '2026-01-01T00:00:00Z'; return 0; }
	_stale_recovery_find_merged_pr_since() { return 0; }
	_stale_recovery_launch_failure_runner_from_pages() { printf 'runner-a'; return 0; }
	_route_terminal_breaker_to_consolidation 123 owner/repo stale-recovery-threshold \
		"STALE_ESCALATED: issue #123 in owner/repo — unassigned runner-a, applied status:blocked (threshold 2)" || rc=$?
	_assert_breaker_skipped "GH#40676: stale breaker after launch failure is skipped" "$rc" "latest claim by runner-a never reached phase=ready"
	unset -f _stale_recovery_fetch_comments_pages _stale_recovery_latest_dispatch_ts_from_pages \
		_stale_recovery_find_merged_pr_since _stale_recovery_launch_failure_runner_from_pages
	teardown_gh_stub

	# No durable progress and no launch failure: consolidation still runs.
	rc=0
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,tier:standard"
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments | jq '[.[0]]')
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	GH_PR_LIST_RESOLVING_JSON="[]"
	GH_ISSUE_CREATE_URL="https://github.com/owner/repo/issues/9003"
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON GH_ISSUE_LIST_CHILD_JSON
	export GH_ISSUE_LIST_CHILD_CLOSED_JSON GH_PR_LIST_RESOLVING_JSON GH_ISSUE_CREATE_URL
	_stale_recovery_fetch_comments_pages() { printf '[[]]'; return 0; }
	_stale_recovery_latest_dispatch_ts_from_pages() { printf '2026-01-01T00:00:00Z'; return 0; }
	_stale_recovery_find_merged_pr_since() { return 0; }
	_stale_recovery_launch_failure_runner_from_pages() { return 0; }
	_route_terminal_breaker_to_consolidation 123 owner/repo stale-recovery-threshold "STALE_ESCALATED: x" || rc=$?
	if [[ "$rc" -eq 0 ]] && grep -q 'issue create' "$GH_LOG" 2>/dev/null; then
		print_result "GH#40676: stale breaker without progress still consolidates" 0
	else
		print_result "GH#40676: stale breaker without progress still consolidates" 1 "rc=${rc}"
	fi
	unset -f _stale_recovery_fetch_comments_pages _stale_recovery_latest_dispatch_ts_from_pages \
		_stale_recovery_find_merged_pr_since _stale_recovery_launch_failure_runner_from_pages
	teardown_gh_stub
	return 0
}

test_worker_checkpoint_not_substantive() {
	local checkpoint_body="Implementation checkpoint: updated the helper, pushed a branch and verified the focused cases. Remaining work is the final regression run and PR handoff for this issue. <!-- aidevops:origin:worker -->"
	local comments count
	comments=$(jq -n --arg body "$checkpoint_body" '[{user:{login:"maintainer",type:"User"},created_at:"2026-01-01T00:00:00Z",body:$body}]')
	count=$(_consolidation_filter_substantive_comments "$comments" | jq 'length')
	if [[ "$count" -eq 0 ]]; then
		print_result "GH#33940: worker checkpoint comment is not substantive" 0
	else
		print_result "GH#33940: worker checkpoint comment is not substantive" 1 "count=${count}"
	fi
	return 0
}

# GH#34851: operational notices must not turn one scope comment into two.
test_checkpoint_variants_preserve_scope_threshold() {
	setup_gh_stub
	local prefix comments count
	for prefix in 'Implementation checkpoint:' '## Implementation checkpoint — verification blocked' \
		'# Implementation checkpoint' '###### Implementation checkpoint:' 'Brief repaired:'; do
		comments=$(fixture_two_substantive_comments | jq --arg prefix "$prefix" \
			'.[1].body = ($prefix + "\nUpdated the helper and synced the implementation details into the issue body. Verification and handoff remain operational progress, not a new scope requirement.")')
		count=$(_consolidation_filter_substantive_comments "$comments" | jq 'length')
		GH_API_COMMENTS_JSON="$comments"
		export GH_API_COMMENTS_JSON
		if [[ "$count" -eq 1 ]] && ! _issue_needs_consolidation 123 owner/repo; then
			print_result "GH#34851: one scope comment plus $prefix stays below threshold" 0
		else
			print_result "GH#34851: one scope comment plus $prefix stays below threshold" 1 "count=${count}"
		fi
	done

	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
	export GH_API_COMMENTS_JSON
	if _issue_needs_consolidation 123 owner/repo; then
		print_result "GH#34851: two genuine scope comments still trigger consolidation" 0
	else
		print_result "GH#34851: two genuine scope comments still trigger consolidation" 1
	fi
	# A longer word sharing the prefix is not an operational checkpoint.
	comments=$(fixture_two_substantive_comments | jq '.[1].body = ("Implementation checkpoints need a new persistence format and recovery contract. " + .[1].body)')
	count=$(_consolidation_filter_substantive_comments "$comments" | jq 'length')
	if [[ "$count" -eq 2 ]]; then
		print_result "GH#34851: checkpoint word boundary preserves genuine discussion" 0
	else
		print_result "GH#34851: checkpoint word boundary preserves genuine discussion" 1 "count=${count}"
	fi
	teardown_gh_stub
	return 0
}

# t2161 A2 regression: _dispatch_issue_consolidation must short-circuit
# when an in-flight PR resolves the parent — even when no consolidation
# child exists yet. Covers the path where _backfill_stale_consolidation_labels
# bypasses the gate and reaches dispatch directly.
test_dispatch_skips_with_inflight_resolving_pr() {
	setup_gh_stub
	GH_ISSUE_VIEW_TITLE="test: parent with mergeable fix in flight"
	GH_ISSUE_VIEW_BODY="Original parent body."
	GH_ISSUE_VIEW_LABELS="bug,tier:standard,needs-consolidation"
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	GH_PR_LIST_RESOLVING_JSON=$(fixture_open_pr_resolving 19448)
	GH_ISSUE_CREATE_URL="https://github.com/owner/repo/issues/SHOULD_NOT_BE_CALLED"
	export GH_ISSUE_VIEW_TITLE GH_ISSUE_VIEW_BODY GH_ISSUE_VIEW_LABELS
	export GH_API_COMMENTS_JSON GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON
	export GH_PR_LIST_RESOLVING_JSON GH_ISSUE_CREATE_URL

	_dispatch_issue_consolidation 19448 "marcusquinn/aidevops" "/tmp/fake-path" || true

	if grep -q 'issue create' "$GH_LOG" 2>/dev/null; then
		print_result "t2161: dispatch skips child creation when in-flight PR resolves parent" 1 \
			"gh issue create was invoked despite open PR with Resolves keyword"
	else
		print_result "t2161: dispatch skips child creation when in-flight PR resolves parent" 0
	fi

	teardown_gh_stub
	return 0
}
