#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Child-issue dispatch and dedup tests (t1982)
# Sourced by test-consolidation-dispatch.sh (not run directly).

fixture_two_substantive_comments() {
	# Two substantive comments from alice and bob plus one bot noise.
	# Each comment body is ~60 chars to clear min_chars=50.
	cat <<'JSON'
[
  {"user": {"login": "alice", "type": "User"}, "created_at": "2026-04-12T10:00:00Z", "body": "I think we need to add a third failure case for the offline path when the cache is cold."},
  {"user": {"login": "bob", "type": "User"}, "created_at": "2026-04-12T11:30:00Z", "body": "Agree with alice and also the retry policy should back off exponentially rather than linearly."},
  {"user": {"login": "github-actions", "type": "Bot"}, "created_at": "2026-04-12T12:00:00Z", "body": "Dispatching worker for issue #123 at 2026-04-12T12:00:00Z via /full-loop Implement it"}
]
JSON
	return 0
}

test_dispatch_creates_child_issue() {
	setup_gh_stub
	GH_ISSUE_VIEW_TITLE="test: example parent issue"
	GH_ISSUE_VIEW_BODY="Original parent body describing the problem in detail."
	GH_ISSUE_VIEW_LABELS="bug,tier:standard"
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_ISSUE_CREATE_URL="https://github.com/owner/repo/issues/9001"
	export GH_ISSUE_VIEW_TITLE GH_ISSUE_VIEW_BODY GH_ISSUE_VIEW_LABELS
	export GH_API_COMMENTS_JSON GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_CREATE_URL

	local rc=0
	_dispatch_issue_consolidation 123 "owner/repo" "/tmp/fake-path" || rc=$?

	if [[ "$rc" -eq 0 ]] && grep -q 'issue create' "$GH_LOG" 2>/dev/null; then
		print_result "dispatch creates consolidation-task child issue" 0
	elif [[ "$rc" -ne 0 ]]; then
		print_result "dispatch creates consolidation-task child issue" 1 \
			"_dispatch_issue_consolidation returned $rc"
	else
		print_result "dispatch creates consolidation-task child issue" 1 \
			"gh issue create was not invoked"
	fi

	teardown_gh_stub
	return 0
}

test_child_body_contains_parent_content_and_authors() {
	setup_gh_stub
	GH_ISSUE_VIEW_TITLE="test: parent title"
	GH_ISSUE_VIEW_BODY="VERBATIM_PARENT_BODY_MARKER"
	GH_ISSUE_VIEW_LABELS="bug"
	local fixture
	fixture=$(fixture_two_substantive_comments)
	local authors
	authors=$(printf '%s' "$fixture" | jq -r '[.[] | select(.user.type != "Bot") | .user.login] | unique | map("@" + .) | join(" ")')

	local body
	body=$(_compose_consolidation_child_body \
		123 "owner/repo" "test: parent title" "VERBATIM_PARENT_BODY_MARKER" \
		"$(printf '%s' "$fixture" | jq '[.[] | select(.user.type != "Bot") | {login: .user.login, created_at: .created_at, body: .body}]')" \
		"$authors" "bug")

	local failures=0
	local failmsg=""

	if ! printf '%s' "$body" | grep -q 'Consolidation target: #123'; then
		failures=$((failures + 1))
		failmsg="${failmsg} | missing consolidation-target marker"
	fi
	if ! printf '%s' "$body" | grep -q 'VERBATIM_PARENT_BODY_MARKER'; then
		failures=$((failures + 1))
		failmsg="${failmsg} | parent body not inlined verbatim"
	fi
	if ! printf '%s' "$body" | grep -q '@alice'; then
		failures=$((failures + 1))
		failmsg="${failmsg} | @alice not mentioned"
	fi
	if ! printf '%s' "$body" | grep -q '@bob'; then
		failures=$((failures + 1))
		failmsg="${failmsg} | @bob not mentioned"
	fi
	if ! grep -qF 'Fetch omitted references before consolidating' <<<"$body"; then
		failures=$((failures + 1))
		failmsg="${failmsg} | missing omitted-source instructions"
	fi
	if ! printf '%s' "$body" | grep -qF -- '--label "consolidated,origin:worker,auto-dispatch,status:available,<copy relevant labels from parent, excluding all status:* labels, needs-consolidation, consolidation-task, and origin:interactive>"'; then
		failures=$((failures + 1))
		failmsg="${failmsg} | consolidated successor instructions omit available handoff or parent status exclusion"
	fi
	if ! printf '%s' "$body" | grep -qF -- 'gh-write-helper.sh issue create --repo "owner/repo"' ||
		! grep -qF -- '--body-file consolidation-successor.md' <<<"$body" ||
		! grep -qF -- 'rm -f consolidation-parent-123.md consolidation-successor.md' <<<"$body"; then
		failures=$((failures + 1))
		failmsg="${failmsg} | successor creation omits signed wrapper, body-file, or scratch cleanup"
	fi
	# GH#40663: fenced bash blocks must pass the headless command policy:
	# no home-path commands, no shell-variable expansion, and one complete
	# command per line (no continuations or comment lines).
	local bash_blocks
	bash_blocks=$(printf '%s\n' "$body" | awk '/^```bash$/{inb=1; next} /^```$/{inb=0} inb')
	if [[ -z "$bash_blocks" ]] || grep -qE '[~]/|\$[A-Za-z_{(]|\\$|^[[:space:]]*#' <<<"$bash_blocks"; then
		failures=$((failures + 1))
		failmsg="${failmsg} | brief bash block uses a home path, shell variable, or multi-line command"
	fi
	if ! printf '%s' "$body" | grep -qF -- "Use \`EDIT:\` when the path already exists on the default branch" ||
		! printf '%s' "$body" | grep -qF -- 'A stale checkout or failed API lookup is not proof of absence.'; then
		failures=$((failures + 1))
		failmsg="${failmsg} | scope instructions omit default-branch existence verification"
	fi
	if ! printf '%s' "$body" | grep -qF -- "copy verbatim every line matching \`^requires-secrets:\`" ||
		! printf '%s' "$body" | grep -qF -- 'Preserve every wildcard scope entry verbatim from every superseded issue' ||
		! printf '%s' "$body" | grep -qF -- 'consolidation-contract-validator.py' ||
		! grep -qF -- 'for each additional superseded issue:' <<<"$body"; then
		failures=$((failures + 1))
		failmsg="${failmsg} | successor contract preservation or pre-publication validation missing"
	fi
	if printf '%s' "$body" | grep -q 'github-actions'; then
		failures=$((failures + 1))
		failmsg="${failmsg} | bot comment leaked into child body"
	fi

	if [[ $failures -eq 0 ]]; then
		print_result "child body contains parent content + @-mentions + no bot leakage" 0
	else
		print_result "child body contains parent content + @-mentions + no bot leakage" 1 "$failmsg"
	fi

	teardown_gh_stub
	return 0
}

# GH#38827: inlined parent requires-* directives must not gate the
# consolidation task itself; the worker is told to restore them.
test_child_body_neutralises_inlined_directives() {
	local parent_body=$'Intro\nrequires-secrets: A B\n<!-- aidevops:needs-secrets C -->\nrequires-device: d1'
	local comments='[{"login":"alice","created_at":"2026-01-01T00:00:00Z","body":"note\nrequires-ssh: host"}]'
	local body
	body=$(_compose_consolidation_child_body 123 "owner/repo" "t" "$parent_body" "$comments" "@alice" "bug")

	local failmsg=""
	if grep -Eq '^[[:space:]]*requires-(secrets|ssh|tools|loopback-health|device):' <<<"$body"; then
		failmsg="${failmsg} | requires-* line still at line start"
	fi
	if grep -Eq '<!-- aidevops:needs-secrets [A-Za-z_0-9 ]+ -->' <<<"$body"; then
		failmsg="${failmsg} | needs-secrets marker still intact"
	fi
	if ! grep -qF -- '> requires-secrets: A B' <<<"$body" ||
		! grep -qF -- '> requires-ssh: host' <<<"$body"; then
		failmsg="${failmsg} | directives not quoted"
	fi
	if ! grep -qF -- 'Restore each one in the merged spec unquoted' <<<"$body"; then
		failmsg="${failmsg} | restore instruction missing"
	fi

	if [[ -z "$failmsg" ]]; then
		print_result "inlined requires-* directives are neutralised with restore instruction" 0
	else
		print_result "inlined requires-* directives are neutralised with restore instruction" 1 "$failmsg"
	fi
	return 0
}

# GH#37809: a blocked parent hands status:blocked (not status:available) to its
# consolidated successor; ownership statuses are still never copied.
test_child_body_carries_blocked_status_to_successor() {
	local body
	body=$(_compose_consolidation_child_body \
		124 "owner/repo" "test: blocked parent" "Waiting on upstream schema." \
		"[]" "@alice" "bug,auto-dispatch,status:blocked")

	local failmsg=""
	grep -qF -- '--label "consolidated,origin:worker,auto-dispatch,status:blocked,<copy relevant labels from parent, excluding all status:* labels' <<<"$body" ||
		failmsg="${failmsg} | successor label list omits carried status:blocked"
	grep -qF -- 'auto-dispatch,status:available,' <<<"$body" &&
		failmsg="${failmsg} | blocked parent still hands off status:available"
	grep -qF -- 'Keep the blocker text in the merged body.' <<<"$body" ||
		failmsg="${failmsg} | blocked handoff omits blocker-text retention"

	if [[ -z "$failmsg" ]]; then
		print_result "blocked parent hands status:blocked to consolidated successor" 0
	else
		print_result "blocked parent hands status:blocked to consolidated successor" 1 "$failmsg"
	fi
	return 0
}

test_dedup_skips_when_child_exists() {
	setup_gh_stub
	GH_ISSUE_VIEW_TITLE="test: parent"
	GH_ISSUE_VIEW_BODY="body"
	GH_ISSUE_VIEW_LABELS="bug"
	GH_API_COMMENTS_JSON="[]"
	# Simulate dedup: child list returns one entry
	# shellcheck disable=SC2089
	GH_ISSUE_LIST_CHILD_JSON='[{"number": 9002}]'
	GH_ISSUE_CREATE_URL="https://github.com/owner/repo/issues/SHOULD_NOT_BE_CALLED"
	export GH_ISSUE_VIEW_TITLE GH_ISSUE_VIEW_BODY GH_ISSUE_VIEW_LABELS
	# shellcheck disable=SC2090
	export GH_API_COMMENTS_JSON GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_CREATE_URL

	_dispatch_issue_consolidation 123 "owner/repo" "/tmp/fake-path" || true

	if grep -q 'issue create' "$GH_LOG" 2>/dev/null; then
		print_result "dedup skips child creation when one already exists" 1 \
			"gh issue create was invoked despite existing child"
	else
		print_result "dedup skips child creation when one already exists" 0
	fi

	teardown_gh_stub
	return 0
}

test_consolidation_child_exists_detects_existing() {
	setup_gh_stub
	# shellcheck disable=SC2089
	GH_ISSUE_LIST_CHILD_JSON='[{"number": 9003}]'
	# shellcheck disable=SC2090
	export GH_ISSUE_LIST_CHILD_JSON

	if _consolidation_child_exists 123 "owner/repo"; then
		print_result "_consolidation_child_exists returns 0 when child present" 0
	else
		print_result "_consolidation_child_exists returns 0 when child present" 1 \
			"returned non-zero with non-empty child list"
	fi

	GH_ISSUE_LIST_CHILD_JSON="[]"
	export GH_ISSUE_LIST_CHILD_JSON
	if _consolidation_child_exists 123 "owner/repo"; then
		print_result "_consolidation_child_exists returns 1 when no child" 1 \
			"returned 0 with empty child list"
	else
		print_result "_consolidation_child_exists returns 1 when no child" 0
	fi

	teardown_gh_stub
	return 0
}

test_consolidation_child_exists_detects_parent_dispatch_comment_on_later_page() {
	setup_gh_stub
	GH_ISSUE_LIST_CHILD_JSON="[]"
	GH_API_COMMENTS_JSON=$(jq -n '[[{"body":"old operational comment"}],[{"body":"## Issue Consolidation Dispatched\n\nA consolidation task has been filed as **#9005**."}]]')
	# shellcheck disable=SC2089
	GH_ISSUE_VIEW_STATE_JSON='{"state":"OPEN","closedAt":null}'
	# shellcheck disable=SC2090
	export GH_ISSUE_LIST_CHILD_JSON GH_API_COMMENTS_JSON GH_ISSUE_VIEW_STATE_JSON

	if _consolidation_child_exists 123 "owner/repo"; then
		print_result "_consolidation_child_exists verifies paginated marker's open child" 0
	else
		print_result "_consolidation_child_exists verifies paginated marker's open child" 1 \
			"returned non-zero despite directly verified open child"
	fi

	teardown_gh_stub
	return 0
}

test_consolidation_child_exists_fails_closed_on_search_error() {
	setup_gh_stub
	GH_API_COMMENTS_JSON="[]"
	GH_ISSUE_LIST_FAIL=1
	export GH_API_COMMENTS_JSON GH_ISSUE_LIST_FAIL

	if _consolidation_child_exists 123 "owner/repo"; then
		print_result "_consolidation_child_exists fails closed on child search error" 0
	else
		print_result "_consolidation_child_exists fails closed on child search error" 1 \
			"returned non-zero despite child search API failure"
	fi

	teardown_gh_stub
	return 0
}

test_idempotent_comment_reads_paginated_issue_comments() {
	setup_gh_stub
	GH_API_COMMENTS_JSON=$(jq -n '[[{"body":"older page"}],[{"body":"## Issue Consolidation Dispatched\n\nA consolidation task exists."}]]')
	export GH_API_COMMENTS_JSON

	_gh_idempotent_comment 123 "owner/repo" \
		"## Issue Consolidation Dispatched" \
		"## Issue Consolidation Dispatched

Duplicate body should not post."

	if grep -q 'issue comment' "$GH_LOG" 2>/dev/null; then
		print_result "_gh_idempotent_comment skips marker on paginated issue comments" 1 \
			"gh issue comment was invoked despite marker on later page"
	else
		print_result "_gh_idempotent_comment skips marker on paginated issue comments" 0
	fi

	teardown_gh_stub
	return 0
}

test_idempotent_pr_comment_uses_paginated_rest_comments() {
	setup_gh_stub
	GH_API_COMMENTS_JSON=$(jq -n '[[{"body":"older page"}],[{"body":"## PR Gate Marker\n\nA gate comment already exists."}]]')
	export GH_API_COMMENTS_JSON

	_gh_idempotent_comment 456 "owner/repo" \
		"## PR Gate Marker" \
		"## PR Gate Marker

Duplicate body should not post." "pr"

	if grep -qF 'api repos/owner/repo/issues/456/comments?per_page=100 --paginate --slurp' "$GH_LOG" 2>/dev/null &&
		! grep -qE '^(pr view|pr comment)' "$GH_LOG" 2>/dev/null; then
		print_result "_gh_idempotent_comment reads PR conversation comments through paginated REST" 0
	else
		print_result "_gh_idempotent_comment reads PR conversation comments through paginated REST" 1 \
			"unexpected gh calls: $(cat "$GH_LOG")"
	fi

	teardown_gh_stub
	return 0
}

test_needs_consolidation_skips_with_child() {
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,tier:standard"
	# Simulate: a consolidation-task child exists
	# shellcheck disable=SC2089
	GH_ISSUE_LIST_CHILD_JSON='[{"number": 9004}]'
	# shellcheck disable=SC2090
	export GH_ISSUE_VIEW_LABELS GH_ISSUE_LIST_CHILD_JSON

	# _issue_needs_consolidation returns 1 when child already exists.
	if _issue_needs_consolidation 123 "owner/repo"; then
		print_result "_issue_needs_consolidation skips when child exists" 1 \
			"returned 0 (consolidation needed) despite existing child"
	else
		print_result "_issue_needs_consolidation skips when child exists" 0
	fi

	# #35605: a labeled parent with an in-flight child reports it, so the
	# dispatch scope gate keeps implementation workers off the parent.
	GH_ISSUE_VIEW_LABELS="bug,tier:standard,needs-consolidation"
	export GH_ISSUE_VIEW_LABELS
	if ! _issue_needs_consolidation 123 "owner/repo" &&
		[[ "${_CONSOLIDATION_CHILD_PENDING:-0}" == 1 ]]; then
		print_result "in-flight consolidation child is reported to dispatch" 0
	else
		print_result "in-flight consolidation child is reported to dispatch" 1 \
			"pending=${_CONSOLIDATION_CHILD_PENDING:-unset}"
	fi
	GH_ISSUE_LIST_CHILD_JSON='[]'
	GH_ISSUE_LIST_CHILD_CLOSED_JSON='[]'
	export GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON
	_issue_needs_consolidation 123 "owner/repo" || true
	if [[ "${_CONSOLIDATION_CHILD_PENDING:-0}" == 0 ]]; then
		print_result "no consolidation child clears the pending report" 0
	else
		print_result "no consolidation child clears the pending report" 1
	fi

	teardown_gh_stub
	return 0
}
