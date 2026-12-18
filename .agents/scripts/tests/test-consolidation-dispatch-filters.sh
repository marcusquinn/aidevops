#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Comment filter, protection and backfill tests (t2144)
# Sourced by test-consolidation-dispatch.sh (not run directly).

# ----------------------------------------------------------------------
# t2144 regression tests — consolidation cascade fix
#
# Reference evidence: GH#19347 (investigation), cascades observed on
# 2026-04-16 where #19321 → #19341 + #19367 and #19275 → #19277 + #19359.
# ----------------------------------------------------------------------

# Fixture: two WORKER_SUPERSEDED comments of the exact length and shape
# seen in production (#19321). Before t2144 these passed the filter
# because the `^(\*\*)?Stale assignment recovered` anchor was a no-op —
# bodies start with the `<!-- WORKER_SUPERSEDED ...` HTML marker.
fixture_two_worker_superseded_comments() {
	local pad='x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x'
	local body1="<!-- WORKER_SUPERSEDED runners=marcusquinn ts=2026-04-16T17:06:24Z -->
**Stale assignment recovered** — prior worker exited without updating status. ${pad}"
	local body2="<!-- WORKER_SUPERSEDED runners=alex-solovyev ts=2026-04-16T17:35:29Z -->
**Stale assignment recovered** — prior worker exited without updating status. ${pad}"
	jq -n --arg b1 "$body1" --arg b2 "$body2" '
		[
			{"user": {"login": "marcusquinn", "type": "User"}, "created_at": "2026-04-16T17:06:25Z", "body": $b1},
			{"user": {"login": "marcusquinn", "type": "User"}, "created_at": "2026-04-16T17:35:30Z", "body": $b2}
		]
	'
	return 0
}

# Fixture: TWO stale-recovery-tick comments — both must be filtered.
# CodeRabbit flagged (PR #19411): a single-comment fixture is vacuous
# against THRESHOLD=2 — the test would pass even without the filter fix
# because 1 comment never meets the threshold. Two comments that clear
# min_chars BUT are filtered by the ^<!-- stale-recovery-tick prefix
# exercise the filter directly: pre-t2144 they'd have counted as
# substantive (substantive_count=2 == threshold=2 → dispatch); post-t2144
# they're filtered out (substantive_count=0 < threshold → no dispatch).
fixture_stale_recovery_tick_comments() {
	cat <<'JSON'
[
  {"user": {"login": "marcusquinn", "type": "User"}, "created_at": "2026-04-16T17:06:16Z", "body": "<!-- stale-recovery-tick:1 -->\nStale recovery tick 1/2 (t2008). This padding exists only so the body length clears the test-harness threshold of 50 chars without adding any real scope change."},
  {"user": {"login": "marcusquinn", "type": "User"}, "created_at": "2026-04-16T17:21:30Z", "body": "<!-- stale-recovery-tick:2 -->\nStale recovery tick 2/2 (t2008). This padding exists only so the body length clears the test-harness threshold of 50 chars without adding any real scope change."}
]
JSON
	return 0
}

# Fixture: TWO cost-circuit-breaker comments — both must be filtered. These are
# operational diagnostics and must not trigger or leak into issue consolidation.
fixture_cost_circuit_breaker_comments() {
	cat <<'JSON'
[
  {"user": {"login": "marcusquinn", "type": "User"}, "created_at": "2026-05-02T19:27:10Z", "body": "<!-- cost-circuit-breaker:fired tier=standard spent=248726 budget=100000 -->\nCost circuit breaker fired. This diagnostic comment is intentionally long enough to clear the consolidation min-char threshold."},
  {"user": {"login": "marcusquinn", "type": "User"}, "created_at": "2026-05-02T19:42:10Z", "body": "<!-- cost-circuit-breaker:fired tier=standard spent=350000 budget=100000 -->\nCost circuit breaker fired again. This diagnostic comment is intentionally long enough to clear the consolidation min-char threshold."}
]
JSON
	return 0
}

# GH#32905: a missing-scope brief hold followed by its repair note (shapes from
# GH#32849) is operational lifecycle, not scope discussion.
fixture_brief_hold_and_repair_comments() {
	cat <<'JSON'
[
  {"user": {"login": "maintainer-one", "type": "User"}, "created_at": "2026-09-28T18:50:00Z", "body": "<!-- aidevops:brief-hold reason=missing_files_scope body=f92f02a1d7ecbc037cccab11 -->\nBrief hold: reason=missing_files_scope. This operational body is intentionally long enough to clear the consolidation threshold."},
  {"user": {"login": "maintainer-one", "type": "User"}, "created_at": "2026-09-28T21:01:00Z", "body": "Brief repaired: added a canonical Files Scope so the pre-claim scope gate passes. This operational body is intentionally long enough to clear the consolidation threshold."}
]
JSON
	return 0
}

# Operational workflow comments reproduced from GH#28564-#28566. Both are
# user-authored and exceed the production length threshold, but neither changes
# issue scope and neither belongs in consolidation decisions or child bodies.
fixture_operational_review_comments() {
	cat <<'JSON'
[
  {"user": {"login": "maintainer-one", "type": "User"}, "created_at": "2026-07-24T10:00:00Z", "body": "<!-- triage-escalation -->\nAutomated triage escalation metadata and decision context. This operational body is intentionally long enough to clear the consolidation threshold without representing human scope discussion."},
  {"user": {"login": "maintainer-one", "type": "User"}, "created_at": "2026-07-24T10:05:00Z", "body": "## Review: Recommendation: Approve\n\nStructured maintainer review evidence. This canonical workflow body is intentionally long enough to clear the consolidation threshold without representing human scope discussion."}
]
JSON
	return 0
}

fixture_review_feedback_supersession_comments() {
	cat <<'JSON'
[
  {"user": {"login": "alice", "type": "User"}, "created_at": "2026-07-24T11:00:00Z", "body": "A genuine scope-changing comment with enough implementation detail to clear the configured consolidation threshold."},
  {"user": {"login": "maintainer-one", "type": "User"}, "created_at": "2026-07-24T11:05:00Z", "body": "<!-- review-feedback-supersession-ambiguous -->\n## Possible review-feedback supersession\nThis pulse-generated operational comment is intentionally long enough to clear the consolidation threshold."}
]
JSON
	return 0
}

fixture_one_substantive_comment() {
	cat <<'JSON'
{"user": {"login": "alice", "type": "User"}, "created_at": "2026-07-24T11:00:00Z", "body": "A genuine scope-changing comment with enough implementation detail to clear the configured consolidation threshold."}
JSON
	return 0
}

# Fixture: gh api --paginate --jq '.' emits one JSON array per page. The
# consolidation filter must slurp and combine those pages before counting.
fixture_paginated_substantive_comments() {
	cat <<'JSON'
[
  {"user": {"login": "maintainer-one", "type": "User"}, "created_at": "2026-05-03T19:00:00Z", "body": "First substantive maintainer comment with enough detail to clear the configured consolidation threshold."}
]
[
  {"user": {"login": "maintainer-two", "type": "User"}, "created_at": "2026-05-03T19:05:00Z", "body": "Second substantive maintainer comment with enough detail to clear the configured consolidation threshold."}
]
JSON
	return 0
}

test_paginated_comments_are_combined_for_consolidation() {
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,tier:standard"
	GH_API_COMMENTS_JSON=$(fixture_paginated_substantive_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON
	export GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON

	if _issue_needs_consolidation 25000 "marcusquinn/aidevops"; then
		print_result "paginated comments are slurped before consolidation count" 0
	else
		print_result "paginated comments are slurped before consolidation count" 1 \
			"_issue_needs_consolidation returned 1 despite two substantive comments across pages"
	fi

	local substantive_json
	substantive_json=$(_consolidation_substantive_comments 25000 "marcusquinn/aidevops")
	local substantive_count
	substantive_count=$(printf '%s' "$substantive_json" | jq -r 'length') || substantive_count=0
	if [[ "$substantive_count" -eq 2 ]]; then
		print_result "paginated comments are slurped for consolidation body" 0
	else
		print_result "paginated comments are slurped for consolidation body" 1 \
			"(substantive_count=${substantive_count}; substantive_json=${substantive_json})"
	fi

	teardown_gh_stub
	return 0
}

# t2144 A1 regression: WORKER_SUPERSEDED comments must NOT count as substantive.
test_worker_superseded_comments_are_filtered() {
	setup_gh_stub
	# Restore production-realistic thresholds for this test. The default
	# stub sets min_chars=50; WORKER_SUPERSEDED comments are ~530 chars so
	# they'd pass the length gate at either setting. Threshold stays at 2.
	export ISSUE_CONSOLIDATION_COMMENT_MIN_CHARS=200
	GH_ISSUE_VIEW_LABELS="bug,tier:standard"
	GH_API_COMMENTS_JSON=$(fixture_two_worker_superseded_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON
	export GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON

	# Before t2144 this returned 0 (needs consolidation) because two 530-char
	# recovery comments passed the filter. After t2144 the ^<!-- WORKER_SUPERSEDED
	# pattern filters them out, substantive_count drops to 0, and the helper
	# returns 1 (no dispatch).
	if _issue_needs_consolidation 19321 "marcusquinn/aidevops"; then
		print_result "t2144: WORKER_SUPERSEDED comments are filtered (no false consolidation)" 1 \
			"_issue_needs_consolidation returned 0 despite only WORKER_SUPERSEDED noise"
	else
		print_result "t2144: WORKER_SUPERSEDED comments are filtered (no false consolidation)" 0
	fi

	teardown_gh_stub
	return 0
}

# t2144 A1 regression: stale-recovery-tick comments must NOT count.
test_stale_recovery_tick_comments_are_filtered() {
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,tier:standard"
	GH_API_COMMENTS_JSON=$(fixture_stale_recovery_tick_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON
	export GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON

	if _issue_needs_consolidation 19999 "marcusquinn/aidevops"; then
		print_result "t2144: stale-recovery-tick comments are filtered" 1 \
			"_issue_needs_consolidation returned 0 despite only stale-recovery-tick noise"
	else
		print_result "t2144: stale-recovery-tick comments are filtered" 0
	fi

	teardown_gh_stub
	return 0
}

# Cost-circuit-breaker diagnostics must not count as substantive comments and
# must not be included in the consolidation-task child body.
test_cost_circuit_breaker_comments_are_filtered() {
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,tier:standard"
	GH_API_COMMENTS_JSON=$(fixture_cost_circuit_breaker_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON
	export GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON

	if _issue_needs_consolidation 22462 "marcusquinn/aidevops"; then
		print_result "cost-circuit-breaker comments are filtered from consolidation trigger" 1 \
			"_issue_needs_consolidation returned 0 despite only cost-circuit-breaker noise"
	else
		print_result "cost-circuit-breaker comments are filtered from consolidation trigger" 0
	fi

	local substantive_json
	substantive_json=$(_consolidation_substantive_comments 22462 "marcusquinn/aidevops")
	if [[ "$substantive_json" == "[]" ]]; then
		print_result "cost-circuit-breaker comments are excluded from consolidation body input" 0
	else
		print_result "cost-circuit-breaker comments are excluded from consolidation body input" 1 \
			"(substantive_json=$substantive_json)"
	fi

	teardown_gh_stub
	return 0
}

# New automated comment kinds need no per-shape regex. Exercise the production
# 500-character gate and both classification and child composition paths.
test_structural_ops_marker_filters_unknown_comment_kind() {
	setup_gh_stub
	export ISSUE_CONSOLIDATION_COMMENT_MIN_CHARS=500
	local comments_json substantive_json section
	comments_json=$(jq -n --arg pad "$(printf '%0600d' 0)" '[range(2) | {user:{login:"maintainer",type:"User"},created_at:"2026-09-29T00:00:00Z",body:("Unrecognized lifecycle note " + $pad + "\n<!-- aidevops:ops kind=future-workflow -->")}]')
	GH_API_COMMENTS_JSON="$comments_json"
	export GH_API_COMMENTS_JSON
	if _issue_needs_consolidation 32924 "marcusquinn/aidevops"; then
		print_result "structural ops marker blocks consolidation classification" 1
	else
		print_result "structural ops marker blocks consolidation classification" 0
	fi
	substantive_json=$(_consolidation_substantive_comments 32924 "marcusquinn/aidevops")
	section=$(_format_consolidation_comments_section "$substantive_json")
	if [[ "$substantive_json" == "[]" && "$section" != *"Unrecognized lifecycle note"* ]]; then
		print_result "structural ops marker excludes child composition" 0
	else
		print_result "structural ops marker excludes child composition" 1
	fi
	teardown_gh_stub
	return 0
}

test_brief_hold_and_repair_comments_are_filtered() {
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,tier:standard"
	GH_API_COMMENTS_JSON=$(fixture_brief_hold_and_repair_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON
	export GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON

	if _issue_needs_consolidation 32849 "marcusquinn/aidevops"; then
		print_result "GH#32905: brief hold and repair comments are filtered" 1 \
			"_issue_needs_consolidation returned 0 despite only brief-hold lifecycle noise"
	else
		print_result "GH#32905: brief hold and repair comments are filtered" 0
	fi

	teardown_gh_stub
	return 0
}

# GH#40668: maintainer recovery notes are audit trail, not scope changes.
fixture_recovery_note_comments() {
	cat <<'JSON'
[
  {"user": {"login": "maintainer-one", "type": "User"}, "created_at": "2026-11-28T10:00:00Z", "body": "## Recovery decision: retry on the rate-limited host after the dependency closes.\n\nThis recovery note is intentionally long enough to clear the consolidation threshold."},
  {"user": {"login": "maintainer-one", "type": "User"}, "created_at": "2026-11-28T10:05:00Z", "body": "Brief owner reconciliation is complete; resuming the worker with the next step below.\n\nterminal-blocker-circuit:retry\n\nThis note is intentionally long enough to clear the consolidation threshold."},
  {"user": {"login": "maintainer-one", "type": "User"}, "created_at": "2026-11-28T10:10:00Z", "body": "## Recovery update: queue row reconciled.\n\nThis recovery note is intentionally long enough to clear the consolidation threshold."}
]
JSON
	return 0
}

test_recovery_note_comments_are_filtered() {
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,tier:standard"
	GH_API_COMMENTS_JSON=$(fixture_recovery_note_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON
	export GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON

	if _issue_needs_consolidation 40668 "marcusquinn/aidevops"; then
		print_result "GH#40668: recovery notes do not count toward consolidation" 1 \
			"_issue_needs_consolidation returned 0 for recovery-note-only thread"
	else
		print_result "GH#40668: recovery notes do not count toward consolidation" 0
	fi

	teardown_gh_stub
	return 0
}

fixture_framework_marker_comments() {
	cat <<'JSON'
[
  {"user": {"login": "maintainer-one", "type": "User"}, "created_at": "2026-12-18T17:52:46Z", "body": "<!-- aidevops:fix-the-fixer-detector -->\n## Fix-the-Fixer Classification Applied (t3077)\n\nThis framework comment is intentionally long enough to clear the consolidation threshold."},
  {"user": {"login": "maintainer-one", "type": "User"}, "created_at": "2026-12-18T17:55:28Z", "body": "<!-- simplification-gate-cleared:43284 -->\n## Large File Simplification Gate — CLEARED\n\nThis framework comment is intentionally long enough to clear the consolidation threshold."}
]
JSON
	return 0
}

# GH#43289: marker-first gate-cleared and fix-the-fixer comments are machine output.
test_gate_cleared_and_fix_the_fixer_comments_are_filtered() {
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,tier:standard"
	GH_API_COMMENTS_JSON=$(fixture_framework_marker_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON
	export GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON

	local failmsg=""
	if _issue_needs_consolidation 43289 "marcusquinn/aidevops"; then
		failmsg="framework-only thread flagged for consolidation"
	fi

	# Control: plain human comments of the same length still count.
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
	export GH_API_COMMENTS_JSON
	if ! _issue_needs_consolidation 43289 "marcusquinn/aidevops"; then
		failmsg="${failmsg} | human comments no longer counted"
	fi

	if [[ -z "$failmsg" ]]; then
		print_result "GH#43289: gate-cleared and fix-the-fixer comments are filtered" 0
	else
		print_result "GH#43289: gate-cleared and fix-the-fixer comments are filtered" 1 "$failmsg"
	fi

	teardown_gh_stub
	return 0
}

test_dependency_target_is_not_consolidated() {
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,tier:standard,needs-consolidation"
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
	GH_OPEN_ISSUES_JSON=$(jq -n --arg body 'Part 9. **Blocked by:** #123, #124' '[{number:77,body:$body}]')
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON
	export GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON GH_OPEN_ISSUES_JSON

	local failmsg=""
	if _issue_needs_consolidation 123 "owner/repo"; then
		failmsg="dependency target 123 was consolidated"
	fi
	if ! grep -q -- '--remove-label needs-consolidation' "$GH_LOG" 2>/dev/null; then
		failmsg="${failmsg} | stale needs-consolidation label not cleared"
	fi
	# A different number sharing a prefix must not be protected by #123.
	if _consolidation_protected_reason 12 "owner/repo" "bug" >/dev/null; then
		failmsg="${failmsg} | #12 wrongly protected by a #123 reference"
	fi
	local reason="" relation protection_rc=0
	GH_OPEN_ISSUES_JSON='[]'
	for relation in blocking blockedBy subIssues parent; do
		GH_GRAPH_JSON=$(jq -nc --arg relation "$relation" '
			{blocking:{totalCount:0}, blockedBy:{totalCount:0}, subIssues:{totalCount:0}, parent:null}
			| .[$relation] = (if $relation == "parent" then {number:42} else {totalCount:1} end)
			| {data:{repository:{issue:.}}}')
		export GH_GRAPH_JSON
		if ! _consolidation_protected_reason 123 "owner/repo" "bug" >/dev/null; then
			failmsg="${failmsg} | native $relation did not protect issue"
		fi
	done
	GH_GRAPH_FAIL=1
	export GH_GRAPH_FAIL
	reason=$(_consolidation_protected_reason 123 "owner/repo" "bug") || protection_rc=$?
	[[ "$protection_rc" -eq 2 ]] || failmsg="${failmsg} | graph failure did not defer"
	[[ "$reason" == *unavailable* ]] || failmsg="${failmsg} | missing graph failure reason"
	unset GH_GRAPH_FAIL
	GH_GRAPH_JSON=$(jq -n '{data:{repository:{issue:null}}}')
	protection_rc=0
	_consolidation_protected_reason 123 "owner/repo" "bug" >/dev/null || protection_rc=$?
	if [[ "$protection_rc" -ne 2 ]]; then
		failmsg="${failmsg} | null native response allowed consolidation"
	fi
	unset GH_GRAPH_JSON
	GH_OPEN_ISSUES_JSON='not-json'
	protection_rc=0
	_consolidation_protected_reason 123 "owner/repo" "bug" >/dev/null || protection_rc=$?
	if [[ "$protection_rc" -ne 2 ]]; then
		failmsg="${failmsg} | malformed pages allowed consolidation"
	fi
	GH_OPEN_ISSUES_FAIL=1
	export GH_OPEN_ISSUES_FAIL
	protection_rc=0
	_consolidation_protected_reason 123 "owner/repo" "bug" >/dev/null || protection_rc=$?
	if [[ "$protection_rc" -ne 2 ]]; then
		failmsg="${failmsg} | failed pagination allowed consolidation"
	fi
	unset GH_OPEN_ISSUES_FAIL
	GH_ISSUE_LIST_CHILD_JSON=$(jq -n '[{number:99}]')
	GH_ISSUE_VIEW_LABELS="bug,no-consolidation"
	if _issue_needs_consolidation 123 "owner/repo"; then
		failmsg="${failmsg} | protected parent with child consolidated"
	fi
	[[ "$_CONSOLIDATION_CHILD_PENDING" == 1 ]] || failmsg="${failmsg} | protected parent lost pending-child flag"

	if [[ -z "$failmsg" ]]; then
		print_result "GH#40668: dependency target is never consolidated" 0
	else
		print_result "GH#40668: dependency target is never consolidated" 1 "$failmsg"
	fi

	teardown_gh_stub
	return 0
}

test_no_consolidation_label_exempts_issue() {
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,no-consolidation"
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON
	export GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON

	if _issue_needs_consolidation 123 "owner/repo"; then
		print_result "GH#40668: no-consolidation label exempts issue" 1 \
			"returned 0 despite no-consolidation label"
	else
		print_result "GH#40668: no-consolidation label exempts issue" 0
	fi

	teardown_gh_stub
	return 0
}

test_protection_reads_complete_and_fail_closed() {
	setup_gh_stub
	local reason="" scenario protection_rc=0 expected_rc=0
	GH_ISSUE_VIEW_LABELS="bug,needs-consolidation"
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON GH_ISSUE_LIST_CHILD_JSON
	# Two REST pages, with the sole dependency beyond the old 500-issue cap.
	GH_OPEN_ISSUES_JSON=$(jq -n '[range(1000;1500) | {number:.,body:"unrelated"}], [{number:1500,body:"Blocked by: #123"}]')
	export GH_OPEN_ISSUES_JSON
	if reason=$(_consolidation_protected_reason 123 owner/repo bug) && [[ "$reason" == dependency* ]] && grep -q -- '--paginate' "$GH_LOG"; then
		print_result "dependency scan includes later REST pages" 0
	else
		print_result "dependency scan includes later REST pages" 1 "$reason"
	fi
	if _consolidation_protected_reason 12 owner/repo bug; then
		print_result "complete scan keeps unrelated issues eligible" 1
	else
		print_result "complete scan keeps unrelated issues eligible" 0
	fi
	GH_OPEN_ISSUES_JSON='[]'
	for scenario in blocked_by graph_failure incomplete_graph scan_failure malformed_scan empty_scan; do
		GH_GRAPH_BLOCKED_BY=0 GH_GRAPH_FAIL=0 GH_OPEN_ISSUES_FAIL=0 GH_GRAPH_JSON=""
		GH_OPEN_ISSUES_JSON='[]'
		case "$scenario" in
		blocked_by) GH_GRAPH_BLOCKED_BY=1 ;;
		graph_failure) GH_GRAPH_FAIL=1 ;;
		incomplete_graph) GH_GRAPH_JSON=$(jq -n '{data:{repository:{issue:null}}}') ;;
		scan_failure) GH_OPEN_ISSUES_FAIL=1 ;;
		malformed_scan) GH_OPEN_ISSUES_JSON='{}' ;;
		empty_scan) GH_OPEN_ISSUES_JSON=' ' ;;
		esac
		export GH_GRAPH_BLOCKED_BY GH_GRAPH_FAIL GH_OPEN_ISSUES_FAIL GH_GRAPH_JSON GH_OPEN_ISSUES_JSON
		protection_rc=0 expected_rc=2
		[[ "$scenario" == blocked_by ]] && expected_rc=0
		reason=$(_consolidation_protected_reason 123 owner/repo bug) || protection_rc=$?
		if [[ "$protection_rc" -eq "$expected_rc" && -n "$reason" ]]; then
			print_result "protection defers on $scenario" 0
		else
			print_result "protection defers on $scenario" 1
		fi
		if [[ "$expected_rc" -eq 2 ]]; then
			if _issue_needs_consolidation 123 owner/repo; then
				print_result "ordinary triage fails closed on $scenario" 1
			else
				print_result "ordinary triage fails closed on $scenario" 0
			fi
			protection_rc=0
			_route_terminal_breaker_to_consolidation 123 owner/repo fast-fail-hard-stop || protection_rc=$?
			if [[ "$protection_rc" -eq 1 ]] &&
				! grep -qE 'issue (create|edit|comment)|lock-acquired' "$GH_LOG" &&
				grep -q 'terminal breaker consolidation deferred' "$LOGFILE"; then
				print_result "terminal breaker retries on $scenario" 0
			else
				print_result "terminal breaker retries on $scenario" 1
			fi
		fi
	done
	teardown_gh_stub
	return 0
}

test_protected_parent_preserves_child_deferral() {
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,no-consolidation"
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
	GH_ISSUE_LIST_CHILD_JSON=$(jq -n '[{number:999}]')
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON GH_ISSUE_LIST_CHILD_JSON
	if _issue_needs_consolidation 123 owner/repo || [[ "$_CONSOLIDATION_CHILD_PENDING" != "1" ]]; then
		print_result "protected parent retains open child dispatch deferral" 1
	else
		print_result "protected parent retains open child dispatch deferral" 0
	fi
	teardown_gh_stub
	return 0
}

test_operational_review_comments_are_filtered() {
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,tier:standard,needs-consolidation"
	GH_API_COMMENTS_JSON=$(fixture_operational_review_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON
	export GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON

	if _issue_needs_consolidation 28564 "marcusquinn/aidevops"; then
		print_result "operational review comments do not trigger consolidation" 1 \
			"_issue_needs_consolidation returned 0 for triage escalation and canonical review noise"
	else
		print_result "operational review comments do not trigger consolidation" 0
	fi

	local substantive_json
	substantive_json=$(_consolidation_substantive_comments 28564 "marcusquinn/aidevops")
	if [[ "$substantive_json" == "[]" ]]; then
		print_result "operational review comments are excluded from consolidation body input" 0
	else
		print_result "operational review comments are excluded from consolidation body input" 1 \
			"(substantive_json=$substantive_json)"
	fi

	if grep -qE 'issue edit .* --remove-label needs-consolidation' "$GH_LOG" 2>/dev/null; then
		print_result "operational-only comments auto-clear needs-consolidation" 0
	else
		print_result "operational-only comments auto-clear needs-consolidation" 1 \
			"expected remove-label call not found in gh log"
	fi

	local operational_index
	for operational_index in 0 1; do
		GH_ISSUE_VIEW_LABELS="bug,tier:standard"
		GH_API_COMMENTS_JSON=$(jq -n \
			--argjson operational "$(fixture_operational_review_comments)" \
			--argjson substantive "$(fixture_one_substantive_comment)" \
			--argjson index "$operational_index" \
			'[$operational[$index], $substantive]')
		export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON

		if _issue_needs_consolidation 28565 "marcusquinn/aidevops"; then
			print_result "operational comment ${operational_index} is excluded individually" 1 \
				"operational comment plus one genuine comment met threshold=2"
		else
			print_result "operational comment ${operational_index} is excluded individually" 0
		fi

		substantive_json=$(_consolidation_substantive_comments 28565 "marcusquinn/aidevops")
		if [[ "$(printf '%s' "$substantive_json" | jq -r 'length')" -eq 1 ]]; then
			print_result "operational comment ${operational_index} is excluded individually from body input" 0
		else
			print_result "operational comment ${operational_index} is excluded individually from body input" 1 \
				"(substantive_json=$substantive_json)"
		fi
	done

	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
	export GH_API_COMMENTS_JSON
	if _issue_needs_consolidation 28566 "marcusquinn/aidevops"; then
		print_result "two genuine human comments still trigger consolidation" 0
	else
		print_result "two genuine human comments still trigger consolidation" 1 \
			"_issue_needs_consolidation returned 1 for two substantive comments"
	fi

	teardown_gh_stub
	return 0
}

test_review_feedback_markers_are_filtered() {
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,tier:standard,needs-consolidation"
	GH_API_COMMENTS_JSON=$(fixture_review_feedback_supersession_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON

	if _issue_needs_consolidation 30428 "marcusquinn/aidevops"; then
		print_result "review-feedback marker does not trigger consolidation" 1 \
			"one human comment plus operational marker met threshold=2"
	else
		print_result "review-feedback marker does not trigger consolidation" 0
	fi

	local substantive_json
	substantive_json=$(_consolidation_substantive_comments 30428 "marcusquinn/aidevops")
	if [[ "$(printf '%s' "$substantive_json" | jq -r 'length')" -eq 1 ]] &&
		! printf '%s' "$substantive_json" | jq -e '.[].body | contains("review-feedback-supersession")' >/dev/null; then
		print_result "review-feedback marker is excluded from consolidation body" 0
	else
		print_result "review-feedback marker is excluded from consolidation body" 1 \
			"substantive_json=${substantive_json}"
	fi

	if grep -qE 'issue edit .* --remove-label needs-consolidation' "$GH_LOG" 2>/dev/null; then
		print_result "review-feedback marker allows stale consolidation label cleanup" 0
	else
		print_result "review-feedback marker allows stale consolidation label cleanup" 1
	fi

	teardown_gh_stub
	return 0
}

test_expired_dispatch_comment_releases_parent() {
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,tier:standard,needs-consolidation"
	GH_API_COMMENTS_JSON=$(jq -n '[[{"body":"## Issue Consolidation Dispatched\n\nA consolidation task has been filed as **#9005**."}]]')
	# shellcheck disable=SC2089
	GH_ISSUE_VIEW_STATE_JSON='{"state":"CLOSED","closedAt":"2020-01-01T00:00:00Z"}'
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	# shellcheck disable=SC2090
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON GH_ISSUE_VIEW_STATE_JSON
	export GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON

	if _issue_needs_consolidation 30427 "marcusquinn/aidevops"; then
		print_result "expired dispatch comment releases parent" 1 \
			"historical marker still owned parent"
	elif grep -qE 'issue edit .* --remove-label needs-consolidation' "$GH_LOG" 2>/dev/null; then
		print_result "expired dispatch comment releases parent" 0
	else
		print_result "expired dispatch comment releases parent" 1 \
			"stale label was not cleared after ownership expired"
	fi

	teardown_gh_stub
	return 0
}

test_dispatch_comment_keeps_open_child_owner() {
	setup_gh_stub
	GH_API_COMMENTS_JSON=$(jq -n '[[{"body":"## Issue Consolidation Dispatched\n\nA consolidation task has been filed as **#9005**."}]]')
	# shellcheck disable=SC2089
	GH_ISSUE_VIEW_STATE_JSON='{"state":"OPEN","closedAt":null}'
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	# shellcheck disable=SC2090
	export GH_API_COMMENTS_JSON GH_ISSUE_VIEW_STATE_JSON GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON

	if _consolidation_child_exists 30427 "marcusquinn/aidevops"; then
		print_result "dispatch comment keeps directly verified open child owner" 0
	else
		print_result "dispatch comment keeps directly verified open child owner" 1
	fi

	teardown_gh_stub
	return 0
}

test_dispatch_comment_state_failure_fails_closed() {
	setup_gh_stub
	GH_API_COMMENTS_JSON=$(jq -n '[[{"body":"## Issue Consolidation Dispatched\n\nA consolidation task has been filed as **#9005**."}]]')
	GH_ISSUE_VIEW_STATE_FAIL=1
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	export GH_API_COMMENTS_JSON GH_ISSUE_VIEW_STATE_FAIL GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON

	if _consolidation_child_exists 30427 "marcusquinn/aidevops"; then
		print_result "dispatch comment state uncertainty fails closed" 0
	else
		print_result "dispatch comment state uncertainty fails closed" 1
	fi

	teardown_gh_stub
	return 0
}

test_active_consolidation_lock_keeps_parent_owner() {
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,tier:standard,needs-consolidation,consolidation-in-progress"
	GH_API_COMMENTS_JSON="[]"
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"
	export GH_ISSUE_VIEW_LABELS GH_API_COMMENTS_JSON GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON

	if _issue_needs_consolidation 30427 "marcusquinn/aidevops"; then
		print_result "active consolidation lock keeps parent owned" 1
	elif grep -qE 'issue edit .* --remove-label needs-consolidation' "$GH_LOG" 2>/dev/null; then
		print_result "active consolidation lock keeps parent owned" 1 \
			"active ownership cleared needs-consolidation"
	else
		print_result "active consolidation lock keeps parent owned" 0
	fi

	teardown_gh_stub
	return 0
}

# t2144 A4 regression: a recently-closed child within the grace window
# still "owns" the parent — _consolidation_child_exists must return 0.
test_recently_closed_child_blocks_redispatch_within_grace() {
	setup_gh_stub
	# Child closed "now" — well inside the 30-min default window.
	export GH_ISSUE_LIST_CHILD_JSON="[]"
	export GH_ISSUE_LIST_CHILD_CLOSED_JSON='[{"number": 19341}]'

	if _consolidation_child_exists 19321 "marcusquinn/aidevops"; then
		print_result "t2144: recently-closed child blocks re-dispatch within grace window" 0
	else
		print_result "t2144: recently-closed child blocks re-dispatch within grace window" 1 \
			"_consolidation_child_exists returned 1 despite recently-closed child"
	fi

	teardown_gh_stub
	return 0
}

# t2144 A4 regression: grace_minutes=0 disables the window — backward-compat
# check that the legacy open-only semantics are reachable (no breakage for
# callers that don't want the grace window).
test_grace_zero_restores_open_only_semantics() {
	setup_gh_stub
	export GH_ISSUE_LIST_CHILD_JSON="[]"
	export GH_ISSUE_LIST_CHILD_CLOSED_JSON='[{"number": 19341}]'

	# Third arg 0 disables grace — closed child must not count.
	if _consolidation_child_exists 19321 "marcusquinn/aidevops" 0; then
		print_result "t2144: grace_minutes=0 ignores closed children" 1 \
			"_consolidation_child_exists returned 0 with grace=0 despite only-closed child"
	else
		print_result "t2144: grace_minutes=0 ignores closed children" 0
	fi

	teardown_gh_stub
	return 0
}

# t2144 A3 regression: backfill auto-clears `needs-consolidation` when the
# parent also carries `consolidated` (race artefact) and does NOT dispatch.
test_backfill_clears_stale_label_on_consolidated_parent() {
	setup_gh_stub
	# Open issue list returns one labelled parent that ALSO has consolidated.
	export GH_ISSUE_LIST_CHILD_JSON='[{"number": 19321, "labels": [{"name": "needs-consolidation"}, {"name": "consolidated"}]}]'
	export GH_ISSUE_LIST_CHILD_CLOSED_JSON="[]"

	# repos.json with a single pulse-enabled repo pointing at our stub slug.
	cat >"${TEST_ROOT}/repos.json" <<'JSON'
{
  "initialized_repos": [
    {"slug": "marcusquinn/aidevops", "path": "/tmp/fake-path", "pulse": true}
  ]
}
JSON
	export REPOS_JSON="${TEST_ROOT}/repos.json"

	_backfill_stale_consolidation_labels || true

	# Verify: no `gh issue create` (no child dispatched).
	if grep -q 'issue create' "$GH_LOG" 2>/dev/null; then
		print_result "t2144: backfill skips dispatch on consolidated parent" 1 \
			"gh issue create was invoked despite consolidated label"
	else
		print_result "t2144: backfill skips dispatch on consolidated parent" 0
	fi

	# Verify: `gh issue edit --remove-label needs-consolidation` was called.
	if grep -qE 'issue edit .* --remove-label needs-consolidation' "$GH_LOG" 2>/dev/null; then
		print_result "t2144: backfill auto-clears stale needs-consolidation label" 0
	else
		print_result "t2144: backfill auto-clears stale needs-consolidation label" 1 \
			"expected remove-label call not found in gh log"
	fi

	teardown_gh_stub
	return 0
}
