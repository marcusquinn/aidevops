#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Ownership, claim and hold tests
# Sourced by test-consolidation-dispatch.sh (not run directly).

fixture_live_interactive_claim() {
	local claim_time
	claim_time=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
	jq -n --arg timestamp "$claim_time" '[{
		"created_at": $timestamp,
		"user": {"login": "interactive-owner", "type": "User"},
		"body": "<!-- aidevops-interactive-claim/v1 -->\n<!-- ops:start -->\n> Interactive session claimed by @interactive-owner.\n<!-- ops:end -->"
	}]'
	return 0
}

test_live_interactive_claim_blocks_classification_and_clears_stale_label() {
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,needs-consolidation,status:in-review"
	GH_ISSUE_META_JSON=$(jq -n '{state: "OPEN", labels: [{name: "status:claimed"}], assignees: [{login: "interactive-owner"}]}')
	GH_API_COMMENTS_JSON=$(fixture_live_interactive_claim)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	export GH_ISSUE_VIEW_LABELS GH_ISSUE_META_JSON GH_API_COMMENTS_JSON GH_ISSUE_LIST_CHILD_JSON

	if _issue_needs_consolidation 30461 "marcusquinn/aidevops"; then
		print_result "live interactive claim blocks consolidation classification" 1
	elif grep -qE 'issue edit .* --remove-label needs-consolidation' "$GH_LOG" 2>/dev/null; then
		print_result "live interactive claim blocks consolidation classification and clears stale label" 0
	else
		print_result "live interactive claim blocks consolidation classification and clears stale label" 1 \
			"expected stale needs-consolidation cleanup"
	fi

	teardown_gh_stub
	return 0
}

test_active_headless_ownership_blocks_classification_and_clears_stale_label() {
	setup_gh_stub
	GH_ISSUE_VIEW_LABELS="bug,needs-consolidation,status:in-progress"
	GH_ISSUE_META_JSON=$(jq -n '{state:"OPEN",labels:[{name:"status:in-progress"}],assignees:[{login:"worker-owner"}]}')
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	export GH_ISSUE_VIEW_LABELS GH_ISSUE_META_JSON GH_API_COMMENTS_JSON GH_ISSUE_LIST_CHILD_JSON

	if _issue_needs_consolidation 31838 "marcusquinn/aidevops"; then
		print_result "GH#31844: active headless ownership blocks consolidation classification" 1
	elif grep -qE 'issue edit .* --remove-label needs-consolidation' "$GH_LOG" 2>/dev/null; then
		print_result "GH#31844: active headless ownership clears stale consolidation label" 0
	else
		print_result "GH#31844: active headless ownership clears stale consolidation label" 1
	fi

	teardown_gh_stub
	return 0
}

test_active_label_without_assignee_does_not_hold_consolidation() {
	setup_gh_stub
	local metadata
	metadata=$(jq -n '{state:"OPEN",labels:[{name:"status:in-progress"}],assignees:[]}')
	if _consolidation_metadata_has_active_ownership "$metadata"; then
		print_result "GH#31844: active label without assignee is not ownership" 1
	else
		print_result "GH#31844: active label without assignee is not ownership" 0
	fi
	teardown_gh_stub
	return 0
}

test_unreadable_ownership_blocks_classification() {
	setup_gh_stub
	GH_ISSUE_META_JSON=$(jq -n '{state:"OPEN",labels:null,assignees:[]}')
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	export GH_ISSUE_META_JSON GH_API_COMMENTS_JSON GH_ISSUE_LIST_CHILD_JSON

	if _issue_needs_consolidation 31838 "marcusquinn/aidevops"; then
		print_result "GH#31844: unreadable ownership fails closed during classification" 1
	else
		print_result "GH#31844: unreadable ownership fails closed during classification" 0
	fi

	teardown_gh_stub
	return 0
}

test_live_interactive_claim_uses_newest_paginated_record() {
	setup_gh_stub
	local stale_time claim_time stale_page current_page
	stale_time="2020-01-01T00:00:00Z"
	claim_time=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
	stale_page=$(jq -nc --arg timestamp "$stale_time" '[{
		created_at:$timestamp,user:{login:"former-owner",type:"User"},
		body:"<!-- aidevops-interactive-claim/v1 --> old"
	}]')
	current_page=$(jq -nc --arg timestamp "$claim_time" '[{
		created_at:$timestamp,user:{login:"interactive-owner",type:"User"},
		body:"<!-- aidevops-interactive-claim/v1 --> current"
	}]')
	GH_API_COMMENTS_JSON="${stale_page}
${current_page}"
	GH_ISSUE_META_JSON=$(jq -n '{state:"OPEN",labels:[{name:"status:claimed"}],assignees:[{login:"interactive-owner"}]}')
	export GH_API_COMMENTS_JSON GH_ISSUE_META_JSON

	if _consolidation_live_interactive_claim 31690 "marcusquinn/aidevops"; then
		print_result "GH#31705: newest claim is selected across paginated comments" 0
	else
		print_result "GH#31705: newest claim is selected across paginated comments" 1
	fi

	teardown_gh_stub
	return 0
}

test_claim_comment_is_not_substantive_without_live_metadata() {
	setup_gh_stub
	local scope_body claim_body
	scope_body=$(printf 'One genuine contextual clarification. %.0s' {1..3})
	claim_body=$(printf '<!-- aidevops-interactive-claim/v1 -->\n<!-- ops:start -->\n> Interactive session claimed by @interactive-owner. %.0s' {1..4})
	GH_ISSUE_VIEW_LABELS="bug,tier:standard"
	GH_ISSUE_META_JSON=$(jq -n '{state:"OPEN",labels:[],assignees:[]}')
	GH_API_COMMENTS_JSON=$(jq -n --arg scope "$scope_body" --arg claim "$claim_body" '[
		{user:{login:"reporter",type:"User"},created_at:"2026-09-09T22:07:47Z",body:$scope},
		{user:{login:"interactive-owner",type:"User"},created_at:"2026-09-09T23:59:09Z",body:$claim}
	]')
	GH_ISSUE_LIST_CHILD_JSON="[]"
	export GH_ISSUE_VIEW_LABELS GH_ISSUE_META_JSON GH_API_COMMENTS_JSON GH_ISSUE_LIST_CHILD_JSON

	local filtered_count=0
	filtered_count=$(_consolidation_substantive_comments 31690 "marcusquinn/aidevops" | jq -r 'length') || filtered_count=0
	if _issue_needs_consolidation 31690 "marcusquinn/aidevops"; then
		print_result "GH#31705: one contextual comment plus an operational claim does not trigger consolidation" 1
	elif [[ "$filtered_count" -ne 1 ]]; then
		print_result "GH#31705: shared significance filter excludes operational claim" 1 \
			"expected one retained comment, got ${filtered_count}"
	else
		print_result "GH#31705: claim is excluded consistently from classification and child content" 0
	fi

	teardown_gh_stub
	return 0
}

test_signature_footer_does_not_make_short_comment_substantive() {
	setup_gh_stub
	local body
	body="Short clarification.
<!-- aidevops:origin:interactive -->
<!-- aidevops:sig -->
$(printf 'audit metadata %.0s' {1..12})"
	GH_API_COMMENTS_JSON=$(jq -n --arg body "$body" '[{user:{login:"reporter",type:"User"},body:$body}]')
	export GH_API_COMMENTS_JSON

	local filtered_count=0
	filtered_count=$(_consolidation_substantive_comments 31690 "marcusquinn/aidevops" | jq -r 'length') || filtered_count=0
	if [[ "$filtered_count" -eq 0 ]]; then
		print_result "GH#31705: provenance footer length is excluded from significance" 0
	else
		print_result "GH#31705: provenance footer length is excluded from significance" 1 \
			"expected zero retained comments, got ${filtered_count}"
	fi

	teardown_gh_stub
	return 0
}

test_live_interactive_claim_appearing_after_classification_blocks_dispatch() {
	setup_gh_stub
	GH_ISSUE_META_JSON=$(jq -n '{state: "OPEN", labels: [{name: "status:in-review"}], assignees: [{login: "interactive-owner"}]}')
	GH_API_COMMENTS_JSON=$(fixture_live_interactive_claim)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	export GH_ISSUE_META_JSON GH_API_COMMENTS_JSON GH_ISSUE_LIST_CHILD_JSON

	_dispatch_issue_consolidation 30461 "marcusquinn/aidevops" "/tmp/fake-path" || true

	if grep -qE 'issue (create|edit|comment)' "$GH_LOG" 2>/dev/null; then
		print_result "late live interactive claim blocks dispatch without mutation" 1 \
			"dispatch emitted a visible issue mutation"
	else
		print_result "late live interactive claim blocks dispatch without mutation" 0
	fi

	teardown_gh_stub
	return 0
}

test_active_headless_ownership_appearing_after_classification_blocks_dispatch() {
	setup_gh_stub
	GH_ISSUE_META_JSON=$(jq -n '{state:"OPEN",labels:[{name:"status:in-progress"}],assignees:[{login:"worker-owner"}]}')
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	export GH_ISSUE_META_JSON GH_API_COMMENTS_JSON GH_ISSUE_LIST_CHILD_JSON

	_dispatch_issue_consolidation 31838 "marcusquinn/aidevops" "/tmp/fake-path" || true

	if grep -qE 'issue (create|edit|comment)' "$GH_LOG" 2>/dev/null; then
		print_result "GH#31844: late headless ownership blocks dispatch without mutation" 1
	else
		print_result "GH#31844: late headless ownership blocks dispatch without mutation" 0
	fi

	teardown_gh_stub
	return 0
}

test_active_headless_ownership_appearing_before_lock_blocks_lock_mutation() {
	setup_gh_stub
	GH_ISSUE_META_JSON=$(jq -n '{state:"OPEN",labels:[],assignees:[]}')
	GH_API_COMMENTS_JSON=$(fixture_two_substantive_comments)
	GH_ISSUE_LIST_CHILD_JSON="[]"
	export GH_ISSUE_META_JSON GH_API_COMMENTS_JSON GH_ISSUE_LIST_CHILD_JSON

	(
		_consolidation_child_exists() {
			export GH_ISSUE_META_JSON='{"state":"OPEN","labels":[{"name":"status:in-progress"}],"assignees":[{"login":"worker-owner"}]}'
			return 1
		}
		_consolidation_lock_acquire() {
			printf 'lock-acquired\n' >>"$GH_LOG"
			return 0
		}
		_dispatch_issue_consolidation 31838 "marcusquinn/aidevops" "/tmp/fake-path"
	)

	if grep -q 'lock-acquired' "$GH_LOG" 2>/dev/null; then
		print_result "GH#31844: headless ownership before lock blocks lock mutation" 1
	else
		print_result "GH#31844: headless ownership before lock blocks lock mutation" 0
	fi

	teardown_gh_stub
	return 0
}

test_manual_hold_blocks_direct_consolidation() {
	local label=""
	for label in no-auto-dispatch hold-for-review no-takeover 'on hold'; do
		setup_gh_stub
		GH_ISSUE_META_JSON=$(jq -nc --arg label "$label" '{state:"OPEN",labels:[{name:$label}]}')
		export GH_ISSUE_META_JSON
		_route_terminal_breaker_to_consolidation 31359 owner/repo test held || true
		if grep -qE 'issue (create|edit|comment)|label create' "$GH_LOG"; then
			print_result "manual $label blocks direct breaker consolidation without mutation" 1
		else
			print_result "manual $label blocks direct breaker consolidation without mutation" 0
		fi
		teardown_gh_stub
	done
	return 0
}

test_consolidation_hold_reads_fail_closed() {
	local metadata=""
	for metadata in null '{"state":"OPEN","labels":null}' '{"state":"CLOSED","labels":[]}'; do
		setup_gh_stub
		export GH_ISSUE_META_JSON="$metadata"
		_dispatch_issue_consolidation 31359 owner/repo '' || true
		if grep -qE 'issue (create|edit|comment)|label create' "$GH_LOG"; then
			print_result "invalid or closed parent fails closed: $metadata" 1
		else
			print_result "invalid or closed parent fails closed: $metadata" 0
		fi
		teardown_gh_stub
	done
	setup_gh_stub
	export GH_ISSUE_META_FAIL=1
	_dispatch_issue_consolidation 31359 owner/repo '' || true
	if grep -qE 'issue (create|edit|comment)|label create' "$GH_LOG"; then
		print_result "parent API failure blocks consolidation without mutation" 1
	else
		print_result "parent API failure blocks consolidation without mutation" 0
	fi
	teardown_gh_stub
	return 0
}

test_hold_after_lock_prevents_successor() {
	local mode=""
	for mode in manual interactive headless; do
		setup_gh_stub
		(
			_consolidation_lock_acquire() {
				if [[ "$mode" == manual ]]; then
					export GH_ISSUE_META_JSON='{"state":"OPEN","labels":[{"name":"hold-for-review"}]}'
				elif [[ "$mode" == interactive ]]; then
					export GH_ISSUE_META_JSON='{"state":"OPEN","labels":[{"name":"status:in-review"}],"assignees":[{"login":"interactive-owner"}]}'
					GH_API_COMMENTS_JSON=$(fixture_live_interactive_claim)
					export GH_API_COMMENTS_JSON
				else
					export GH_ISSUE_META_JSON='{"state":"OPEN","labels":[{"name":"status:in-progress"}],"assignees":[{"login":"worker-owner"}]}'
				fi
				return 0
			}
			_consolidation_lock_self_login() {
				printf 'fixture\n'
				return 0
			}
			_consolidation_lock_release() {
				printf 'lock-released\n' >>"$GH_LOG"
				return 0
			}
			_dispatch_issue_consolidation 31359 owner/repo ''
		)
		if ! grep -q 'issue create' "$GH_LOG" && grep -q 'lock-released' "$GH_LOG"; then
			print_result "$mode hold arriving after lock blocks child and releases own lock" 0
		else
			print_result "$mode hold arriving after lock blocks child and releases own lock" 1
		fi
		teardown_gh_stub
	done
	return 0
}

test_non_consolidating_comment_call_budget() {
	setup_gh_stub
	GH_API_COMMENTS_JSON='[]'
	export GH_API_COMMENTS_JSON
	local rc=0 calls=0
	_issue_needs_consolidation 123 owner/repo '{"labels":[]}' || rc=$?
	# BSD wc pads the count with spaces; strip them so macOS matches GNU (GH#34861).
	calls=$(wc -l <"$GH_LOG" | tr -d '[:space:]')
	if [[ "$rc" == 1 && "$calls" == 1 ]] &&
		grep -qE '^api repos/owner/repo/issues/123/comments(\?per_page=100)? ' "$GH_LOG"; then
		print_result "ordinary empty thread uses one live comment read, no child/ownership/PR ceremony" 0
	else
		print_result "ordinary empty thread uses one live comment read, no child/ownership/PR ceremony" 1 "rc=$rc calls=$calls"
	fi
	teardown_gh_stub
	return 0
}

test_oversized_consolidation_packet() {
	setup_gh_stub
	local comments body huge_parent filtered authors
	comments=$(jq -n '[range(1; 5) | {id: ., html_url: ("https://github.com/owner/repo/issues/123#issuecomment-" + tostring), user: {login: "alice", type: "User"}, created_at: "2026-10-23T00:00:00Z", body: (if . == 1 then "界" * 40000 else "x" * 20000 end)}]')
	filtered=$(_consolidation_filter_substantive_comments "$comments")
	body=$(_compose_consolidation_child_body 123 owner/repo title VERBATIM_PARENT_BODY_MARKER "$filtered" @alice bug)
	if [[ ${#body} -le 64000 && "$body" == *VERBATIM_PARENT_BODY_MARKER* &&
		"$body" == *"Omitted comments"* && "$body" == *"Comment ID 1: https://github.com/owner/repo/issues/123#issuecomment-1"* &&
		"$body" == *"## What to do"* ]]; then
		print_result "100k-character thread fits packet budget with parent, instructions and omitted IDs/URLs" 0
	else
		print_result "100k-character thread fits packet budget with parent, instructions and omitted IDs/URLs" 1 "characters=${#body}"
	fi
	huge_parent=$(jq -nr '"界" * 65000')
	body=$(_compose_consolidation_child_body 123 owner/repo title "$huge_parent" '[]' @alice bug)
	if [[ ${#body} -le 64000 && "$body" == *"Parent body omitted (size limit)"* && "$body" == *"## What to do"* ]]; then
		print_result "near-limit parent uses an explicit verbatim-fetch reference rather than overflow" 0
	else
		print_result "near-limit parent uses an explicit verbatim-fetch reference rather than overflow" 1
	fi
	authors=$(jq -nr '"@contributor " * 6000')
	body=$(_compose_consolidation_child_body 123 owner/repo title parent '[]' "$authors" bug)
	if [[ ${#body} -le 64000 && "$body" == *"Contributor list omitted (size limit)"* ]]; then
		print_result "oversized contributor list uses a fetch reference without overflowing instructions" 0
	else
		print_result "oversized contributor list uses a fetch reference without overflowing instructions" 1
	fi
	teardown_gh_stub
	return 0
}

test_creation_failure_retry_receipt() {
	setup_gh_stub
	local original_comments receipt body initial_fingerprint error
	original_comments='[{"id":1,"user":{"login":"alice","type":"User"},"body":"Original source comment with substantive scope constraints that must be preserved in the merged brief."}]'
	export GH_API_COMMENTS_JSON="$original_comments"
	_consolidation_creation_retry_allowed 123 owner/repo
	initial_fingerprint="$_CONSOLIDATION_SOURCE_FINGERPRINT"
	for error in 'GraphQL: Body is too long (maximum is 65536 characters) PRIVATE_DETAIL' 'HTTP 422: Validation Failed PRIVATE_DETAIL'; do
		GH_ISSUE_CREATE_ERROR="$error"
		export GH_ISSUE_CREATE_ERROR
		body=$(_create_consolidation_child_issue owner/repo 123 packet)
		receipt=$(<"${GH_LOG}.receipt")
		if [[ -z "$body" && "$receipt" == *"consolidation-create-failure:${initial_fingerprint}"* ]] &&
			grep -Eq 'body is too long|validation error' "$LOGFILE" && ! grep -q PRIVATE_DETAIL "$LOGFILE"; then
			print_result "deterministic error produces sanitized log and fingerprinted receipt: ${error%% PRIVATE*}" 0
		else
			print_result "deterministic error produces sanitized log and fingerprinted receipt" 1
		fi
	done
	# Model a second runner observing the receipt plus an ephemeral lock on a
	# later API page. Neither automation comment must invalidate the fingerprint.
	GH_API_COMMENTS_JSON=$(printf '%s' "$original_comments" | jq --arg receipt "$receipt" '. + [{id:2,body:$receipt},{id:3,body:"<!-- consolidation-lock:runner=other ts=now -->"},{id:4,body:"<!-- aidevops:ops --> Routine automated status with a long signature that is not a source change."}]')
	export GH_API_COMMENTS_JSON
	: >"$GH_LOG"
	if ! _consolidation_lock_acquire 123 owner/repo && ! grep -Eq 'issue (edit|comment|create)' "$GH_LOG"; then
		print_result "second runner suppresses unchanged failure before any lock writes" 0
	else
		print_result "second runner suppresses unchanged failure before any lock writes" 1
	fi
	body=$(_create_consolidation_child_issue owner/repo 123 packet)
	if ! grep -q 'issue comment' "$GH_LOG"; then
		print_result "repeated deterministic creation failure does not duplicate its receipt" 0
	else
		print_result "repeated deterministic creation failure does not duplicate its receipt" 1
	fi
	GH_ISSUE_VIEW_BODY="changed parent body"
	export GH_ISSUE_VIEW_BODY
	if _consolidation_creation_retry_allowed 123 owner/repo; then
		print_result "parent body edit re-arms deterministic creation failure" 0
	else
		print_result "parent body edit re-arms deterministic creation failure" 1
	fi
	unset GH_ISSUE_VIEW_BODY
	GH_API_COMMENTS_JSON=$(printf '%s' "$GH_API_COMMENTS_JSON" | jq '.[0].body += " Edited source constraint."')
	export GH_API_COMMENTS_JSON
	if _consolidation_creation_retry_allowed 123 owner/repo; then
		print_result "source comment edit re-arms deterministic creation failure" 0
	else
		print_result "source comment edit re-arms deterministic creation failure" 1
	fi
	: >"${GH_LOG}.receipt"
	GH_ISSUE_CREATE_ERROR='HTTP 503: temporarily unavailable PRIVATE_DETAIL'
	export GH_ISSUE_CREATE_ERROR
	body=$(_create_consolidation_child_issue owner/repo 123 packet)
	if [[ -z "$body" && ! -s "${GH_LOG}.receipt" ]] && ! grep -q PRIVATE_DETAIL "$LOGFILE"; then
		print_result "transient failure is sanitized without a permanent suppression receipt" 0
	else
		print_result "transient failure is sanitized without a permanent suppression receipt" 1
	fi
	teardown_gh_stub
	return 0
}
