#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="${SCRIPT_DIR}/.."
# shellcheck source=../dependency-event-reconciler.sh
source "${SCRIPTS_DIR}/dependency-event-reconciler.sh"
_REAL_HOLD_ACTIVE_DEF=$(declare -f terminal_blocker_observation_hold_active)

# GH#40775: default circuit stubs report "hold definitely inactive" so the
# fail-closed fetch path is not triggered by unstubbed network calls.
terminal_blocker_observation_hold_active() {
	return 1
}
terminal_blocker_fetch_issue() {
	printf '{"body":"x"}\n'
	return 0
}
terminal_blocker_fetch_trusted_comments() {
	printf '[]\n'
	return 0
}

PASS=0
FAIL=0
EDIT_COUNT=0
REREAD_LABELS="status:blocked"
COMMENTS='[[]]'
EVENTS=""
SEARCH_EXTRA_LABEL=""
NATIVE_STATE="CLOSED"
NATIVE_REPO="owner/repo"
NATIVE_HAS_NEXT_PAGE=false
NATIVE_NULL_NODE=false
NATIVE_EXTRA_STATE=""
NATIVE_EXTRA_REPO=""
NATIVE_EXTRA_FOR=""
NATIVE_DIRECT=true
SEARCH_AMBIGUOUS=false
EXPLICIT_LABEL=true
EXTRA_DEPENDANT=false
STALE_HOLD_LABEL=""
STALE_DEP_LABEL="blocked-by:#10"
BODY20="Blocked by #10"
CLOSED_TITLE="t10: blocker"
CONTEXT_REPO="owner/repo"
CONTEXT_STATE="CLOSED"
CONTEXT_HAS_NEXT_PAGE=false
CLOSED_LIVE_STATE="CLOSED"
NATIVE_REASON=""
NATIVE_EMPTY=false
LIVE_REASON=""
SUCCESSOR_STATE="OPEN"
SUCCESSOR_REASON=""
BLOCKER_RECONCILE_FAIL=false
BLOCKER_RECONCILE_LOG=$(mktemp)
DER_STALE_BLOCKED_CURSOR_DIR=$(mktemp -d)
DER_RETRY_DIR="${DER_STALE_BLOCKED_CURSOR_DIR}/retries"
HOME="${DER_STALE_BLOCKED_CURSOR_DIR}/home"
trap 'rm -f "$BLOCKER_RECONCILE_LOG"; rm -rf "$DER_STALE_BLOCKED_CURSOR_DIR"' EXIT

pass() {
	printf 'PASS: %s\n' "$1"
	PASS=$((PASS + 1))
	return 0
}
fail() {
	printf 'FAIL: %s\n' "$1"
	FAIL=$((FAIL + 1))
	return 0
}
assert_eq() {
	local expected="$1"
	local actual="$2"
	local name="$3"
	[[ "$expected" == "$actual" ]] && pass "$name" || fail "$name (expected $expected, got $actual)"
	return 0
}

assert_hold() {
	local expected="$1"
	local body="$2"
	local comments="$3"
	local labels="$4"
	local name="$5"
	local actual=0
	_der_has_hold "$body" "$comments" "$labels" && actual=1
	assert_eq "$expected" "$actual" "$name"
	return 0
}

candidate() {
	local number="$1"
	local state="$2"
	local title="$3"
	local body="$4"
	local labels="$5"
	local repo="${6:-owner/repo}"
	printf '%s' "$labels" | jq -Rsc --argjson number "$number" --arg state "$state" --arg title "$title" --arg body "$body" --arg repo "$repo" '
      split("\n") | map(select(length > 0) | {name:.})
      | {__typename:"Issue",number:$number,state:$state,title:$title,body:$body,
          repository:{nameWithOwner:$repo},labels:{nodes:.,pageInfo:{hasNextPage:false}}}'
	return 0
}

_der_fetch_closed_context() {
	local native='[]'
	if [[ "$NATIVE_DIRECT" == "true" ]]; then
		native=$(candidate 20 OPEN "t20: direct" "$BODY20" $'status:blocked\nblocked-by:#10' "${NATIVE_CANDIDATE_REPO:-owner/repo}" | jq -sc '.')
	fi
	jq -cn --arg title "$CLOSED_TITLE" --arg repo "$CONTEXT_REPO" \
		--arg state "$CONTEXT_STATE" --argjson native "$native" \
		--argjson has_next_page "$CONTEXT_HAS_NEXT_PAGE" '
      {data:{repository:{nameWithOwner:$repo,issue:{number:10,state:$state,title:$title,
        blocking:{nodes:$native,pageInfo:{hasNextPage:$has_next_page}}}}}}'
	return 0
}

_der_reconcile_terminal_worker_blockers() {
	local repo="$1"
	local issue_number="$2"
	printf '%s#%s\n' "$repo" "$issue_number" >>"$BLOCKER_RECONCILE_LOG"
	if [[ "$BLOCKER_RECONCILE_FAIL" == "true" ]]; then
		return 1
	fi
	return 0
}

reset_blocker_reconcile_log() {
	: >"$BLOCKER_RECONCILE_LOG"
	return 0
}

blocker_reconcile_count() {
	local count=0
	count=$(wc -l <"$BLOCKER_RECONCILE_LOG")
	printf '%s\n' "${count//[[:space:]]/}"
	return 0
}

# Exercise the production GraphQL argument shape before replacing the search
# helper with deterministic candidate fixtures. The deployed gh wrapper rejects
# reusing `query` for both the document and a GraphQL variable.
gh() {
	local command="$1"
	local flag=""
	local value=""
	local document_seen=false
	local search_query_seen=false
	shift
	[[ "$command" == "api" && "${1:-}" == "graphql" ]] || return 1
	shift
	while [[ $# -gt 1 ]]; do
		flag="$1"
		value="$2"
		shift 2
		case "$flag" in
		-f)
			[[ "$value" == query=* ]] && document_seen=true
			;;
		-F)
			[[ "$value" == query=* ]] && return 1
			[[ "$value" == searchQuery=* ]] && search_query_seen=true
			;;
		esac
	done
	[[ "$document_seen" == "true" && "$search_query_seen" == "true" ]] || return 1
	jq -cn '{data:{search:{issueCount:0,pageInfo:{hasNextPage:false},nodes:[]}}}'
	return 0
}

search_transport_status=0
search_transport_result=$(_der_search_issues "owner/repo" "repo:owner/repo is:issue is:open") || search_transport_status=$?
assert_eq 0 "$search_transport_status" "search GraphQL document and variable use distinct form fields"
assert_eq '[]' "$search_transport_result" "search transport preserves parsed empty candidate results"

_der_search_issues() {
	local repo="$1"
	local query="$2"
	local labels="status:blocked"
	[[ "$EXPLICIT_LABEL" == "true" ]] && labels=$'status:blocked\nblocked-by:#10'
	[[ -n "$SEARCH_EXTRA_LABEL" ]] && labels+=$'\n'"$SEARCH_EXTRA_LABEL"
	[[ "$repo" == "owner/repo" ]] || return 1
	[[ "$SEARCH_AMBIGUOUS" == "false" ]] || return 1
	if [[ "$query" == *"in:title"* ]]; then
		candidate 10 CLOSED "$CLOSED_TITLE" "" "" | jq -sc '.'
	elif [[ "$query" == *"#10"* || "$query" == *"t10"* ]]; then
		{
			candidate 20 OPEN "t20: direct" "$BODY20" "$labels"
			if [[ "$EXTRA_DEPENDANT" == "true" ]]; then
				candidate 21 OPEN "t21: second" "Blocked by #10" $'status:blocked\nblocked-by:#10'
			fi
		} | jq -sc '.'
	else
		printf '[]\n'
	fi
	return 0
}

# GH#34341: blocker #10 was closed as superseded by #12 (state from env).
supersession_fixture() {
	local arg="" number=""
	for arg in "$@"; do
		[[ "$arg" == number=* ]] && number="${arg#number=}"
	done
	if [[ "$number" == 10 && -n "${MARKER_PERMISSION:-}" ]]; then
		[[ "$*" == *'author { login }'* ]] || return 1
		jq -cn '{data:{repository:{issueOrPullRequest:{state:"CLOSED",stateReason:"DUPLICATE",
			comments:{nodes:[
				{authorAssociation:"CONTRIBUTOR",author:{login:"Writer"},body:"Superseded by #12"},
				{authorAssociation:"CONTRIBUTOR",author:{login:"writer"},body:"Dependants: proceed"},
				{authorAssociation:"NONE",author:{login:"writer"},body:"Superseded by #99"},
				{authorAssociation:"CONTRIBUTOR",author:null,body:"Superseded by #98"}
			]}}},rateLimit:{cost:1}}}'
		return 0
	fi
	if [[ "$number" == 10 && "${NO_SUCCESSOR:-false}" == "true" ]]; then
		jq -cn '{data:{repository:{issueOrPullRequest:{__typename:"Issue",state:"CLOSED",stateReason:"NOT_PLANNED",
			comments:{nodes:[{authorAssociation:"OWNER",body:"Publish nothing to this record."}]}}},rateLimit:{cost:1}}}'
		return 0
	fi
	if [[ "$number" == 10 ]]; then
		jq -cn '{data:{repository:{issueOrPullRequest:{__typename:"Issue",state:"CLOSED",stateReason:"NOT_PLANNED",
			comments:{nodes:[{authorAssociation:"OWNER",body:"Superseded by #12. Continue there."}]}}},rateLimit:{cost:1}}}'
		return 0
	fi
	jq -cn --arg state "$SUCCESSOR_STATE" --arg reason "$SUCCESSOR_REASON" '
      {data:{repository:{issueOrPullRequest:{__typename:"Issue",state:$state,
        stateReason:(if $reason == "" then null else $reason end),comments:{nodes:[]}}},rateLimit:{cost:1}}}'
	return 0
}

gh() {
	local command="$1"
	local nodes="" live_state="" arg="" issue_arg="" extra_state="$NATIVE_EXTRA_STATE"
	shift
	case "$command $1" in
	"api repos/owner/repo/collaborators/writer/permission")
		printf '%s\n' "$MARKER_PERMISSION" >>"$MARKER_CALLS"
		[[ "$MARKER_PERMISSION" != "error" ]] || return 1
		printf '%s\n' "$MARKER_PERMISSION"
		return 0
		;;
	"issue view")
		if [[ "$*" == *"--json state"* ]]; then
			live_state="$CLOSED_LIVE_STATE"
			[[ "$*" == "view 11 "* ]] && live_state="OPEN"
			if [[ "$*" == *"stateReason"* && -n "$LIVE_REASON" ]]; then
				printf '%s:%s\n' "$live_state" "$LIVE_REASON"
			else
				printf '%s\n' "$live_state"
			fi
		else
			printf '%s\n' "$REREAD_LABELS"
		fi
		return 0
		;;
	"issue edit")
		EDIT_COUNT=$((EDIT_COUNT + 1))
		REREAD_LABELS="status:available"
		return 0
		;;
	"api graphql")
		if [[ "$*" == *'issues(states:OPEN'* ]]; then
			jq -cn --arg dep "$STALE_DEP_LABEL" --arg hold "$STALE_HOLD_LABEL" '
				[{data:{repository:{issues:{pageInfo:{hasNextPage:false},nodes:[{number:20,updatedAt:"v1",
				labels:{pageInfo:{hasNextPage:false},nodes:([{name:"status:blocked"}] + (if $dep == "" then [] else [{name:$dep}] end) + (if $hold == "" then [] else [{name:$hold}] end))},
				blockedBy:{totalCount:0,nodes:[]}}]}}}}]'
			return 0
		fi
		if [[ "$*" == *issueOrPullRequest* ]]; then
			supersession_fixture "$@"
			return 0
		fi
		# NATIVE_EXTRA_FOR limits the extra native blocker #11 to one dependant.
		for arg in "$@"; do
			[[ "$arg" == n=* ]] && issue_arg="${arg#n=}"
		done
		[[ -z "$NATIVE_EXTRA_FOR" || "$issue_arg" == "$NATIVE_EXTRA_FOR" ]] || extra_state=""
		if [[ "$NATIVE_NULL_NODE" == "true" ]]; then
			nodes='[null]'
		elif [[ "$NATIVE_EMPTY" == "true" ]]; then
			nodes='[]'
		else
			nodes=$(jq -cn --arg state "$NATIVE_STATE" --arg reason "$NATIVE_REASON" --arg repo "$NATIVE_REPO" \
				--arg extra_state "$extra_state" --arg extra_repo "$NATIVE_EXTRA_REPO" '
              [{number:10,state:$state,stateReason:(if $reason == "" then null else $reason end),repository:{nameWithOwner:$repo}}]
              + (if $extra_state == "" then [] else
                  [{number:11,state:$extra_state,repository:{nameWithOwner:$extra_repo}}]
                end)') || return 1
		fi
		jq -cn --argjson nodes "$nodes" --argjson has_next_page "$NATIVE_HAS_NEXT_PAGE" \
			'{data:{repository:{issue:{blockedBy:{nodes:$nodes,pageInfo:{hasNextPage:$has_next_page}}}}}}'
		return 0
		;;
	"api --paginate")
		if [[ "$*" == *"/issues?state=open"* ]]; then
			jq -cn --arg body "$BODY20" --arg dep "$STALE_DEP_LABEL" --arg hold "$STALE_HOLD_LABEL" '[[{number:20,state:"open",title:"t20: direct",body:$body,labels:([{name:"status:blocked"}] + (if $dep == "" then [] else [{name:$dep}] end) + (if $hold == "" then [] else [{name:$hold}] end))}]]'
		elif [[ "$*" == *"/issues/20/events"* ]]; then
			[[ -n "$EVENTS" ]] || return 1
			printf '%s\n' "$EVENTS"
		else
			printf '%s\n' "$COMMENTS"
		fi
		return 0
		;;
	"api repos/owner/repo/issues/20")
		jq -cn --arg body "$BODY20" --arg assoc "${ISSUE_ASSOC:-}" '{body:$body} + (if $assoc == "" then {} else {author_association:$assoc} end)'
		return 0
		;;
	"api repos/owner/repo/issues/20/comments")
		[[ "$*" == *"--method POST"* ]] || return 1
		printf '%s\n' "$*" >>"${RECEIPT_LOG:-/dev/null}"
		return 0
		;;
	esac
	return 1
}

run_reconcile() {
	local before="$EDIT_COUNT"
	reconcile_dependants_after_verified_closure "owner/repo" 10 >/dev/null 2>&1 || true
	printf '%s\n' "$((EDIT_COUNT - before))"
	return 0
}

reset_blocker_reconcile_log
assert_eq 1 "$(run_reconcile)" "repository with 27000 unrelated issues still reconciles targeted child"
assert_eq 1 "$(blocker_reconcile_count)" "verified terminal issue reconciles its worker blocker identities"
assert_eq "owner/repo#10" "$(cat "$BLOCKER_RECONCILE_LOG")" "worker blocker reconciliation preserves exact issue identity"

EDIT_COUNT=0 REREAD_LABELS="status:blocked" CONTEXT_HAS_NEXT_PAGE=true
reset_blocker_reconcile_log
assert_eq 0 "$(run_reconcile)" "incomplete closure context blocks dependant mutation"
assert_eq 0 "$(blocker_reconcile_count)" "incomplete closure context cannot resolve worker blockers"
CONTEXT_HAS_NEXT_PAGE=false

EDIT_COUNT=0 REREAD_LABELS="status:blocked" CONTEXT_REPO="other/repo"
reset_blocker_reconcile_log
assert_eq 0 "$(run_reconcile)" "closure context repository mismatch blocks dependant mutation"
assert_eq 0 "$(blocker_reconcile_count)" "repository mismatch cannot resolve worker blockers"
CONTEXT_REPO="owner/repo"

EDIT_COUNT=0 REREAD_LABELS="status:blocked" CLOSED_LIVE_STATE="OPEN"
reset_blocker_reconcile_log
assert_eq 0 "$(run_reconcile)" "non-terminal live state blocks dependant mutation"
assert_eq 0 "$(blocker_reconcile_count)" "non-terminal live state cannot resolve worker blockers"
CLOSED_LIVE_STATE="CLOSED"

EDIT_COUNT=0 REREAD_LABELS="status:blocked" BLOCKER_RECONCILE_FAIL=true
reset_blocker_reconcile_log
assert_eq 1 "$(run_reconcile)" "blocker logger failure remains fail-open for dependency reconciliation"
assert_eq 1 "$(blocker_reconcile_count)" "fail-open dependency reconciliation attempts blocker resolution once"
BLOCKER_RECONCILE_FAIL=false

EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20="Blocked by #10 and #11"
assert_eq 1 "$(run_reconcile)" "complete closed native relationships override stale body issue numbers"

EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20="Blocked by #10" SEARCH_AMBIGUOUS=true
assert_eq 0 "$(run_reconcile)" "targeted search count or pagination ambiguity fails closed"

EDIT_COUNT=0 REREAD_LABELS="status:blocked" SEARCH_AMBIGUOUS=false BODY20=$'Blocked by: **#10**\nOn hold for maintainer'
assert_eq 0 "$(run_reconcile)" "markdown dependency variant is found while non-dependency hold is preserved"

assert_hold 1 "On hold for maintainer" "" "status:blocked" "direct classifier preserves an explicit operational hold"
assert_hold 1 "- **Defer until security review**" "" "status:blocked" "direct classifier preserves a prefixed defer directive"
assert_hold 1 "### On hold for maintainer" "" "status:blocked" "direct classifier preserves an operational hold heading"
assert_hold 1 "Do-not-dispatch: migration active" "" "status:blocked" "direct classifier preserves a do-not-dispatch directive"
assert_hold 1 "Hold for release approval" "" "status:blocked" "direct classifier preserves a hold-for directive"
assert_hold 1 "On hold for maintainer | release manager" "" "status:blocked" "direct classifier preserves an operational hold containing one pipe"
assert_hold 1 "" "Worker result: **BLOCKED** and cannot proceed safely" "status:blocked" "direct classifier preserves worker escalation comments"
assert_hold 1 "" "Worker Watchdog Kill" "status:blocked" "direct classifier preserves watchdog escalation comments"
assert_hold 1 "" "Terminal blocker detected" "status:blocked" "direct classifier preserves terminal blocker comments"
assert_hold 1 "" "CLAIM_RELEASED reason=blocked runner=maintainer ts=2026-10-13T04:15:00Z" "status:blocked" "structured blocked release is a hold without prose"
assert_hold 1 "" "ACTION REQUIRED" "status:blocked" "direct classifier preserves action-required comments"
assert_hold 1 "" "HUMAN_UNBLOCK_REQUIRED" "status:blocked" "direct classifier preserves human-unblock markers"
assert_hold 1 "The labels are mentioned descriptively." "" "status:blocked,hold-for-review" "direct classifier preserves exact hold-for-review labels"
assert_hold 1 "" "" "status:blocked,needs-maintainer-review" "direct classifier preserves exact maintainer-review labels"
assert_hold 1 "" "" "status:blocked,needs-maintainer-permissions" "direct classifier preserves exact maintainer-permission labels"
assert_hold 1 "" "" "status:blocked,no-auto-dispatch" "direct classifier preserves exact no-auto-dispatch labels"
assert_hold 0 "The hold-for-review label is documented here." "" "status:blocked" "direct classifier ignores management-label names in prose"
assert_hold 0 $'| Outcome | Action |\n| unknown_review | Hold for bounded review; no implementation issue |' "" "status:blocked" "direct classifier ignores hold phrases in Markdown tables"
assert_hold 0 $'Example:\n```text\nDo not dispatch\n```' "" "status:blocked" "direct classifier ignores hold phrases in fenced examples"
assert_hold 0 $'Example:\n~~~text\nOn hold for demonstration\n~~~' "" "status:blocked" "direct classifier ignores hold phrases in tilde-fenced examples"
assert_hold 1 $'Example:\n```text\n<!--\nDo not dispatch\n```\nOn hold for maintainer' "" "status:blocked" "fenced comment syntax cannot hide a later operational hold"
assert_hold 1 $'<!--\n```text\n-->\nOn hold for maintainer' "" "status:blocked" "commented fence syntax cannot hide a later operational hold"
assert_hold 0 $'```text\nDo not dispatch\n~~~\nOn hold in the same example\n```' "" "status:blocked" "mismatched fence delimiters cannot expose example holds"
assert_hold 0 $'````text\nDo not dispatch\n```\nOn hold in the same example\n````' "" "status:blocked" "short fence delimiters cannot close longer examples"
assert_hold 1 $'```text\nACTION REQUIRED in generated worker output\n```' "" "status:blocked" "strong machine markers remain authoritative inside examples"
assert_hold 0 "This reference explains why an issue may be on hold for review." "" "status:blocked" "direct classifier ignores explanatory hold prose"
assert_hold 0 $'<!--\nPaused: example only\n-->' "" "status:blocked" "direct classifier ignores hold phrases in HTML comments"

# t18662: terminal-blocker vocabulary is hold evidence only in trusted comments;
# issue bodies document the worker protocol rather than record a blocker.
TB_PROTOCOL=$'On exit 1, emit `TERMINAL_BLOCKER_REASON=runner_capability_unmet` and stop.\nDo not set `status:blocked`: the terminal-blocker circuit keeps this issue `status:available`.'
assert_hold 0 "$TB_PROTOCOL" "" "status:blocked" "direct classifier ignores terminal-blocker protocol documented in the body"
assert_hold 0 "Terminal blocker detected" "" "status:blocked" "direct classifier ignores terminal-blocker vocabulary in the body"
assert_hold 1 "" "Terminal blocker: reason=target_code_blocker owner=target-maintainer task=77" "status:blocked" "direct classifier preserves terminal-blocker observations in trusted comments"
assert_hold 1 "$TB_PROTOCOL" "TERMINAL_BLOCKER_CIRCUIT active=true observations=2" "status:blocked" "direct classifier preserves terminal-blocker circuit comments beside body protocol text"
assert_hold 1 "HUMAN_UNBLOCK_REQUIRED" "" "status:blocked" "direct classifier preserves human-unblock markers in the body"
assert_hold 1 "ACTION REQUIRED: rotate the deploy key" "" "status:blocked" "direct classifier preserves action-required markers in the body"
assert_hold 0 $'## Complexity Impact\n- **Action required:** None.' "" "status:blocked" "brief-template Action required: None is not a hold (GH#39397)"
assert_hold 1 "" "ACTION REQUIRED: refresh token" "status:blocked" "direct classifier preserves action-required supervisor comments"

EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20=$'Blocked by #10\n\n| Outcome | Action |\n|---|---|\n| unknown_review | Hold for bounded review; no implementation issue |'
assert_eq 1 "$(run_reconcile)" "classification table prose does not suppress close-event reconciliation"

EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20=$'Blocked by #10\n\nThis reference explains why an issue may be on hold for review.'
assert_eq 1 "$(run_reconcile)" "explanatory prose does not suppress close-event reconciliation"

EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20=$'Blocked by #10\n\n'"$TB_PROTOCOL"
assert_eq 1 "$(run_reconcile)" "terminal-blocker protocol in the body does not suppress close-event reconciliation"

# GH#38866: a terminal-blocker observation older than the conversion to
# needs-dependency is superseded; a newer one still holds.
TB_OLD='[[{"author_association":"OWNER","created_at":"2026-11-10T10:00:00Z","body":"CLAIM_RELEASED reason=blocked runner=x\nTerminal blocker: reason=target_code_blocker"}]]'
TB_NEW='[[{"author_association":"OWNER","created_at":"2026-11-12T10:00:00Z","body":"Terminal blocker: reason=target_code_blocker"}]]'
CONVERT_EVENTS='[[{"event":"labeled","created_at":"2026-11-11T10:00:00Z","label":{"name":"needs-dependency"}}]]'
EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-dependency" SEARCH_EXTRA_LABEL="needs-dependency" COMMENTS="$TB_OLD" EVENTS="$CONVERT_EVENTS"
assert_eq 1 "$(run_reconcile)" "terminal blocker older than needs-dependency conversion does not hold"
EDIT_COUNT=0 COMMENTS='[[{"author_association":"OWNER","created_at":"2026-11-10T10:00:00Z","body":"Terminal blocker: reason=target_code_blocker\nWorker result: **BLOCKED** and cannot proceed safely"}]]'
assert_eq 0 "$(run_reconcile)" "superseded terminal blocker preserves an independent BLOCKED escalation"
EDIT_COUNT=0 COMMENTS='[[{"author_association":"OWNER","created_at":"2026-11-10T10:00:00Z","body":"Terminal blocker: reason=target_code_blocker\nOn hold for maintainer"}]]'
assert_eq 0 "$(run_reconcile)" "superseded terminal blocker preserves an operational hold in the same comment"
EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-dependency" COMMENTS="$TB_NEW" EVENTS="$CONVERT_EVENTS"
assert_eq 0 "$(run_reconcile)" "terminal blocker newer than needs-dependency conversion still holds"
EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-dependency" COMMENTS="$TB_OLD" EVENTS=""
assert_eq 0 "$(run_reconcile)" "unreadable label history keeps the terminal-blocker hold"
# t19195: the release's own needs-dependency companion label must not supersede
# an external_trigger_pending observation, even with closed native blockers.
TB_ETP='[[{"author_association":"OWNER","created_at":"2026-11-10T10:00:00Z","body":"CLAIM_RELEASED reason=blocked runner=x\nTerminal blocker: reason=external_trigger_pending"}]]'
EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-dependency" SEARCH_EXTRA_LABEL="needs-dependency" COMMENTS="$TB_ETP" EVENTS="$CONVERT_EVENTS"
assert_eq 0 "$(run_reconcile)" "external_trigger_pending observation is not superseded by the companion needs-dependency label"
# GH#40068: the circuit comment carries only the hashed fingerprint, so the hash
# is the external_trigger_pending provenance that keeps the hold stable.
ETP_FP=$(_terminal_blocker_hash "v2:external_trigger_pending")
TB_ETP_CIRCUIT='[[{"author_association":"OWNER","created_at":"2026-11-10T10:00:00Z","body":"TERMINAL_BLOCKER_CIRCUIT active=true observations=2 task_revision=r1 blocker='"$ETP_FP"'"}]]'
EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-dependency" SEARCH_EXTRA_LABEL="needs-dependency" COMMENTS="$TB_ETP_CIRCUIT" EVENTS="$CONVERT_EVENTS"
assert_eq 0 "$(run_reconcile)" "external_trigger_pending circuit comment holds despite a later needs-dependency label event"

# GH#39979: an authoritative retry supersedes post-conversion observations, but
# neither grants trigger completion nor clears independent holds or labels.
TB_RETRY='{"author_association":"OWNER","created_at":"2026-11-13T10:00:00Z","body":"terminal-blocker-circuit:retry"}'
COMMENTS=$(jq -c --argjson retry "$TB_RETRY" '.[0] += [$retry]' <<<"$TB_NEW")
EDIT_COUNT=0 BODY20="Blocked by #10"
_der_try_unblock "owner/repo" 20 "$(candidate 20 OPEN 't20: direct' "$BODY20" $'status:blocked\nneeds-dependency')"
assert_eq unblocked "$_DER_RESULT" "OWNER retry after post-conversion terminal blocker releases closed native dependency"
assert_eq 1 "$EDIT_COUNT" "retry uses normal dependency label transition"
REREAD_LABELS="status:blocked,needs-dependency"
for retry_association in MEMBER COLLABORATOR CONTRIBUTOR; do
	COMMENTS=$(jq -c --argjson retry "$TB_RETRY" --arg association "$retry_association" '.[0] += [$retry | .author_association = $association]' <<<"$TB_NEW")
	EDIT_COUNT=0
	if [[ "$retry_association" == MEMBER ]]; then
		assert_eq 1 "$(run_reconcile)" "MEMBER retry releases a post-conversion terminal blocker"
	else
		assert_eq 0 "$(run_reconcile)" "$retry_association retry cannot authorize release"
	fi
done
for retry_body in 'Use terminal-blocker-circuit:retry to retry' $'<!-- aidevops:terminal-blocker-circuit -->\nterminal-blocker-circuit:retry'; do
	COMMENTS=$(jq -c --argjson retry "$TB_RETRY" --arg body "$retry_body" '.[0] += [$retry | .body = $body]' <<<"$TB_NEW")
	assert_eq 0 "$(run_reconcile)" "quoted directive or circuit packet cannot authorize retry"
done
COMMENTS=$(jq -c --argjson retry "$TB_RETRY" '.[0] += [$retry | .created_at = "invalid"]' <<<"$TB_NEW")
assert_eq 0 "$(run_reconcile)" "retry without valid timestamp cannot authorize release"
COMMENTS=$(jq -c --argjson retry "$TB_RETRY" '.[0] += [$retry | .created_at = "2026-11-11T11:00:00Z"]' <<<"$TB_NEW")
assert_eq 0 "$(run_reconcile)" "observation after latest retry still holds"
COMMENTS=$(jq -c --argjson retry "$TB_RETRY" '.[0] += [$retry | .created_at = "2026-11-12T10:00:00Z"]' <<<"$TB_NEW")
assert_eq 0 "$(run_reconcile)" "same-time observation is not older than retry"
for independent_hold in 'ACTION REQUIRED: maintainer decision' 'On hold for maintainer' 'Worker result: **BLOCKED** and cannot proceed safely'; do
	COMMENTS=$(jq -c --argjson retry "$TB_RETRY" --arg hold "$independent_hold" '.[0][0].body += "\n" + $hold | .[0] += [$retry]' <<<"$TB_NEW")
	assert_eq 0 "$(run_reconcile)" "retry preserves independent hold: $independent_hold"
done
COMMENTS=$(jq -c --argjson retry "$TB_RETRY" '.[0] += [$retry | .body += "\nTerminal blocker: a new observation"]' <<<"$TB_NEW")
assert_eq 0 "$(run_reconcile)" "retry comment preserves its own new terminal observation"
COMMENTS=$(jq -c --argjson retry "$TB_RETRY" '.[0] += [$retry]' <<<"$TB_NEW")
for hold_label in hold-for-review needs-maintainer-input; do
	SEARCH_EXTRA_LABEL=$'needs-dependency\n'"$hold_label"
	assert_eq 0 "$(run_reconcile)" "retry preserves $hold_label label"
done
SEARCH_EXTRA_LABEL="needs-dependency"
COMMENTS=$(jq -c --argjson retry "$TB_RETRY" '.[0] += [$retry]' <<<"$TB_ETP")
assert_eq 0 "$(run_reconcile)" "generic retry does not satisfy external_trigger_pending"
COMMENTS=$(jq -c --argjson retry "$TB_RETRY" '.[0] += [$retry | .body += "\n<!-- aidevops:trigger-revisit decision=trigger_met -->"]' <<<"$TB_ETP")
assert_eq 1 "$(run_reconcile)" "trusted trigger-met retry supersedes external trigger observation"
# GH#40775: a closed referenced issue must not release a hold the circuit (the
# authority terminal-blocker-trigger-revisit.sh restores from) still reports as
# an active external_trigger_pending hold; run twice to prove no label churn.
TEST_CIRCUIT_ETP=0
_etp_saved_defs=$(declare -f terminal_blocker_observation_hold_active terminal_blocker_fetch_issue terminal_blocker_fetch_trusted_comments)
terminal_blocker_observation_hold_active() {
	[[ "$TEST_CIRCUIT_ETP" != 2 ]] || return 2
	if [[ "$TEST_CIRCUIT_ETP" == 3 ]]; then
		printf 'TERMINAL_BLOCKER_DATED_HOLD recheck_after_epoch=4102444800\n'
		return 0
	fi
	[[ "$TEST_CIRCUIT_ETP" == 1 ]] || return 1
	printf 'TERMINAL_BLOCKER_OBSERVATION_HOLD reason=external_trigger_pending task_revision=r1\n'
	return 0
}
terminal_blocker_fetch_issue() {
	printf '{"body":"x"}\n'
	return 0
}
terminal_blocker_fetch_trusted_comments() {
	if [[ "$TEST_CIRCUIT_ETP" == 3 ]]; then
		jq -nc --arg f "$ETP_FP" '[{id:1,author_association:"OWNER",created_at:"2026-11-10T10:00:00Z",body:("<!-- aidevops:terminal-blocker-observation revision=aaaaaaaaaaaaaaaaaaaaaaaa blocker=" + $f + " -->")}]'
		return 0
	fi
	printf '[]\n'
	return 0
}
SEARCH_EXTRA_LABEL="needs-dependency" COMMENTS='[[]]' EVENTS=""
for _etp_pass in 1 2; do
	EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-dependency" TEST_CIRCUIT_ETP=1
	assert_eq 0 "$(run_reconcile)" "active circuit external_trigger_pending hold is not released by a closed reference (pass $_etp_pass)"
done
EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-dependency" TEST_CIRCUIT_ETP=0
assert_eq 1 "$(run_reconcile)" "inactive circuit hold still releases a closed reference"
EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-dependency" TEST_CIRCUIT_ETP=2
assert_eq 0 "$(run_reconcile)" "indeterminate circuit revision keeps the hold instead of releasing"
EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-dependency" TEST_CIRCUIT_ETP=3
assert_eq 0 "$(run_reconcile)" "dated external_trigger_pending hold is identified from the observation and keeps the hold"
# Restore the production definitions replaced by the fixtures above.
eval "$_etp_saved_defs"
unset _etp_saved_defs
# GH#41836: production hold predicate, expired dated observation, unchanged
# revision, no native blocker: the hold persists (expiry never dispatches).
_etp_saved_defs=$(declare -f terminal_blocker_observation_hold_active terminal_blocker_fetch_issue terminal_blocker_fetch_trusted_comments)
# The default stubs above shadow the production predicate; reload it.
eval "$_REAL_HOLD_ACTIVE_DEF"
terminal_blocker_fetch_issue() {
	printf '{"body":"x"}\n'
	return 0
}
terminal_blocker_fetch_trusted_comments() {
	jq -nc --arg f "$ETP_FP" '[{id:1,author_association:"OWNER",created_at:"2026-11-10T10:00:00Z",body:("<!-- aidevops:terminal-blocker-observation revision=aaaaaaaaaaaaaaaaaaaaaaaa blocker=" + $f + " -->\nRecheck after: 2026-11-11T00:00:00Z")}]'
	return 0
}
terminal_blocker_task_revision() {
	printf 'aaaaaaaaaaaaaaaaaaaaaaaa\n'
	return 0
}
SEARCH_EXTRA_LABEL="needs-dependency" COMMENTS='[[]]' EVENTS=""
EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-dependency"
assert_eq 0 "$(run_reconcile)" "expired dated external_trigger_pending hold with unchanged revision is not released"
eval "$_etp_saved_defs"
unset _etp_saved_defs
SEARCH_EXTRA_LABEL="" COMMENTS='[[]]' EVENTS=""

# t18662: a dependant still waiting on another open blocker must not stop the
# close event from releasing the remaining dependants.
EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20="Blocked by #10" EXTRA_DEPENDANT=true \
	NATIVE_EXTRA_STATE="OPEN" NATIVE_EXTRA_REPO="owner/repo" NATIVE_EXTRA_FOR=20
assert_eq 1 "$(run_reconcile)" "close event releases a later dependant after one still waiting on another blocker"
EXTRA_DEPENDANT=false NATIVE_EXTRA_STATE="" NATIVE_EXTRA_REPO="" NATIVE_EXTRA_FOR=""

EDIT_COUNT=0 REREAD_LABELS="status:done,status:blocked" BODY20="Blocked by #10"
assert_eq 0 "$(run_reconcile)" "status done is preserved"

EDIT_COUNT=0 REREAD_LABELS="status:available"
assert_eq 0 "$(run_reconcile)" "already reconciled state is idempotent"

EDIT_COUNT=0 REREAD_LABELS="status:blocked" COMMENTS='not-json'
assert_eq 0 "$(run_reconcile)" "comment API ambiguity fails closed"

COMMENTS='[[]]' EDIT_COUNT=0 REREAD_LABELS="status:blocked" NATIVE_DIRECT=false EXPLICIT_LABEL=false BODY20="Reference #10 without a dependency declaration"
assert_eq 0 "$(run_reconcile)" "search hit without dependency ownership is not mutated"

EXPLICIT_LABEL=true
namespaced="to01j2abc3def4gh5jkm6npq7rst-42.3"
assert_eq "$namespaced" "$(_der_task_refs "Blocked by: ${namespaced}")" "namespaced hierarchical task ID uses canonical codec"

# GH#33881: the shared value grammar drops negation-led values and trailing prose.
assert_eq "" "$(_der_issue_refs '- **Blocked by:** none (#10 merged).')" "negation-led blocker value declares no issue refs"
assert_eq "" "$(_der_task_refs '- **Blocked by:** nothing. The tasks (t139–t149) are independent.')" "negation-led blocker value declares no task refs"
assert_eq $'10\n11' "$(_der_issue_refs 'Blocked by #10 and #11 (see #99 for context)')" "blocker list stops before trailing prose"
assert_eq "owner/repo#10" "$(_der_issue_refs 'Blocked by owner/repo #10')" "spaced repository reference preserves repo qualifier"
assert_eq $'other/repo#7\nthis/repo#10' "$(_der_issue_refs 'Blocked by: #10, other/repo#7' 'this/repo')" "default_repo qualifies bare refs while keeping cross-repo refs"
assert_eq $'31685\nt18418' "$(_der_issue_refs 'Blocked by: native relationship to t18418 / #31685')"$'\n'"$(_der_task_refs 'Blocked by: native relationship to t18418 / #31685')" "prose-led blocker value fails closed"

NATIVE_DIRECT=true CLOSED_TITLE="${namespaced}: blocker" BODY20="blocked-by:${namespaced}" EDIT_COUNT=0 REREAD_LABELS="status:blocked"
assert_eq 1 "$(run_reconcile)" "namespaced task declaration resolves through exact title lookup"

NATIVE_STATE="CLOSED" CLOSED_TITLE="t10: blocker"
completion_status=0
_der_completion_blockers_closed "owner/repo" 20 "- [ ] t20 delivered blocked-by:t10" || completion_status=$?
assert_eq 0 "$completion_status" "completion accepts a positively closed task dependency"

NATIVE_REPO="other/repo" NATIVE_EXTRA_STATE="CLOSED" NATIVE_EXTRA_REPO="owner/repo"
completion_status=0
_der_completion_blockers_closed "owner/repo" 20 "- [ ] t20 delivered blocked-by:t10" || completion_status=$?
assert_eq 0 "$completion_status" "completion accepts closed local and cross-repository native blockers"

NATIVE_EXTRA_STATE="OPEN"
completion_status=0
_der_completion_blockers_closed "owner/repo" 20 "- [ ] t20 delivered blocked-by:t10" || completion_status=$?
assert_eq "$DER_NOT_READY" "$completion_status" "completion preserves an open cross-repository native blocker"
NATIVE_REPO="owner/repo" NATIVE_EXTRA_STATE="" NATIVE_EXTRA_REPO=""

EDIT_COUNT=0 REREAD_LABELS="status:blocked" NATIVE_DIRECT=true NATIVE_CANDIDATE_REPO="other/repo" BODY20="Blocked by owner/repo #10"
assert_eq 1 "$(run_reconcile)" "close-event reconciliation mutates a native cross-repository dependant in its own repository"
NATIVE_CANDIDATE_REPO="owner/repo"

completion_status=0
_der_completion_blockers_closed "owner/repo" 20 "- [ ] t20 delivered blocked-by:#10,#11" || completion_status=$?
assert_eq 0 "$completion_status" "completion ignores stale text when native relationships are complete and closed"

completion_status=0
_der_completion_blockers_closed "owner/repo" 20 "- [ ] t20 delivered blocked-by:t10,not-a-task" || completion_status=$?
assert_eq 1 "$completion_status" "completion fails closed on malformed dependency tokens"

NATIVE_STATE="OPEN"
completion_status=0
_der_completion_blockers_closed "owner/repo" 20 "- [ ] t20 delivered blocked-by:t10" || completion_status=$?
assert_eq "$DER_NOT_READY" "$completion_status" "completion preserves an open native dependency"
NATIVE_STATE="CLOSED"

NATIVE_REPO=""
completion_status=0
_der_completion_blockers_closed "owner/repo" 20 "- [ ] t20 delivered blocked-by:t10" || completion_status=$?
assert_eq 1 "$completion_status" "completion fails closed on a missing native blocker repository"
NATIVE_REPO="owner/repo" NATIVE_STATE="UNKNOWN"
completion_status=0
_der_completion_blockers_closed "owner/repo" 20 "- [ ] t20 delivered blocked-by:t10" || completion_status=$?
assert_eq 1 "$completion_status" "completion fails closed on an unknown native blocker state"
NATIVE_STATE="CLOSED" NATIVE_HAS_NEXT_PAGE=true
completion_status=0
_der_completion_blockers_closed "owner/repo" 20 "- [ ] t20 delivered blocked-by:t10" || completion_status=$?
assert_eq 1 "$completion_status" "completion fails closed on paginated native blockers"
NATIVE_HAS_NEXT_PAGE=false NATIVE_NULL_NODE=true
completion_status=0
_der_completion_blockers_closed "owner/repo" 20 "- [ ] t20 delivered blocked-by:t10" || completion_status=$?
assert_eq 1 "$completion_status" "completion fails closed on null native blocker nodes"
NATIVE_NULL_NODE=false

# These independent scenarios change the mocked body and labels between passes.
rm -rf "$DER_RETRY_DIR"
DER_STALE_BLOCKED_SKIP_TTL_SECONDS=0
EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20="Blocked by #10" COMMENTS='[[]]'
reconcile_stale_blocked_issues owner/repo >/dev/null 2>&1 || true
assert_eq 1 "$EDIT_COUNT" "periodic stale sweep releases issue after missed close event"

EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-maintainer-permissions" BODY20="No dependency blockers" STALE_HOLD_LABEL="needs-maintainer-permissions"
reconcile_stale_blocked_issues owner/repo >/dev/null 2>&1 || true
assert_eq 0 "$EDIT_COUNT" "periodic stale sweep preserves maintainer-permission holds"
STALE_HOLD_LABEL=""

EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20=$'Blocked by #10\n\nExample:\n```text\nDo not dispatch\n```'
reconcile_stale_blocked_issues owner/repo >/dev/null 2>&1 || true
assert_eq 1 "$EDIT_COUNT" "periodic stale sweep ignores fenced hold examples"

EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20=$'Blocked by #10\n\n> **Paused: awaiting maintainer**'
reconcile_stale_blocked_issues owner/repo >/dev/null 2>&1 || true
assert_eq 0 "$EDIT_COUNT" "periodic stale sweep preserves prefixed operational hold lines"

EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20="Blocked by #10 and #11"
stale_sweep_status=0
reconcile_stale_blocked_issues owner/repo >/dev/null 2>&1 || stale_sweep_status=$?
assert_eq 1 "$EDIT_COUNT" "periodic stale sweep ignores stale body blockers after complete native closure"
assert_eq 0 "$stale_sweep_status" "periodic stale sweep treats complete native closure as healthy"

EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20="Blocked by #10" COMMENTS='not-json'
stale_sweep_status=0
reconcile_stale_blocked_issues owner/repo >/dev/null 2>&1 || stale_sweep_status=$?
assert_eq 1 "$stale_sweep_status" "periodic stale sweep still reports API ambiguity"
COMMENTS='[[]]'

# t18662: body protocol text no longer pins a resolved dependant; trusted
# terminal-blocker comments still do.
EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20=$'Blocked by #10\n\n'"$TB_PROTOCOL"
reconcile_stale_blocked_issues owner/repo >/dev/null 2>&1 || true
assert_eq 1 "$EDIT_COUNT" "periodic stale sweep releases a resolved dependant whose body documents the terminal-blocker protocol"
EDIT_COUNT=0 REREAD_LABELS="status:blocked" COMMENTS='[[{"author_association":"OWNER","body":"**Terminal blocker detected** (GH#5141) — skipping dispatch."}]]'
reconcile_stale_blocked_issues owner/repo >/dev/null 2>&1 || true
assert_eq 0 "$EDIT_COUNT" "periodic stale sweep preserves trusted terminal-blocker comments"
COMMENTS='[[]]'

# t18662: without a native edge, a declared ref or a blocked-by: label, the
# block belongs to another mechanism and is left for it to release.
EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20="Cost circuit breaker tripped for this task." STALE_DEP_LABEL="" NATIVE_EMPTY=true
stale_sweep_status=0
reconcile_stale_blocked_issues owner/repo >/dev/null 2>&1 || stale_sweep_status=$?
assert_eq 0 "$EDIT_COUNT" "periodic stale sweep leaves a block without dependency evidence unchanged"
assert_eq 0 "$stale_sweep_status" "periodic stale sweep counts a block without dependency evidence as checked"
STALE_DEP_LABEL="blocked-by:#10"
EDIT_COUNT=0 REREAD_LABELS="status:blocked"
reconcile_stale_blocked_issues owner/repo >/dev/null 2>&1 || true
assert_eq 1 "$EDIT_COUNT" "periodic stale sweep releases a label-declared dependant without a native edge"
NATIVE_EMPTY=false

# GH#34341: a blocker closed as superseded keeps dependants blocked while its
# successor is open; completion checks keep closed-is-done.
NATIVE_REASON="NOT_PLANNED" SUCCESSOR_STATE="OPEN" SUCCESSOR_REASON=""
# GH#42773: private org writers may appear as contributors. Both markers
# share one permission lookup; an unrelated association cannot reuse it.
MARKER_CALLS=$(mktemp)
for MARKER_PERMISSION in admin maintain write; do
	assert_eq 'CLOSED|DUPLICATE|12|1' "$(_dep_supersession_fetch owner/repo 10)" "contributor with $MARKER_PERMISSION can redirect and release"
done
for MARKER_PERMISSION in read triage error; do
	assert_eq 'CLOSED|DUPLICATE||0' "$(_dep_supersession_fetch owner/repo 10)" "contributor with $MARKER_PERMISSION cannot redirect or release"
done
assert_eq 6 "$(grep -c . "$MARKER_CALLS")" "one permission request per login per pass, including failures"
rm -f "$MARKER_CALLS"
unset MARKER_PERMISSION MARKER_CALLS
EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20="Blocked by #10"
LOGFILE=$(mktemp)
assert_eq 0 "$(run_reconcile)" "superseded native blocker with an open successor keeps the dependant blocked"
grep -q 'owner/repo#20 blocker owner/repo#10 closed NOT_PLANNED but successor #12 of #10 is open' "$LOGFILE" &&
	pass "open successor is the logged reason for keeping the dependant blocked" ||
	fail "open successor is the logged reason for keeping the dependant blocked ($(cat "$LOGFILE"))"
rm -f "$LOGFILE"
unset LOGFILE
EDIT_COUNT=0 REREAD_LABELS="status:blocked"
reconcile_stale_blocked_issues owner/repo >/dev/null 2>&1 || true
assert_eq 0 "$EDIT_COUNT" "stale sweep keeps a dependant of an open successor blocked"
completion_status=0
_der_completion_blockers_closed "owner/repo" 20 "- [ ] t20 delivered blocked-by:t10" || completion_status=$?
assert_eq 0 "$completion_status" "completion keeps closed-is-done for superseded blockers"
SUCCESSOR_STATE="CLOSED" SUCCESSOR_REASON="COMPLETED"
EDIT_COUNT=0 REREAD_LABELS="status:blocked"
assert_eq 1 "$(run_reconcile)" "completed successor releases the superseded dependency"
EDIT_COUNT=0 REREAD_LABELS="status:blocked"
reconcile_stale_blocked_issues owner/repo >/dev/null 2>&1 || true
assert_eq 1 "$EDIT_COUNT" "stale sweep makes a dependant of a completed successor ready"
NATIVE_EMPTY=true LIVE_REASON="NOT_PLANNED" SUCCESSOR_STATE="OPEN" SUCCESSOR_REASON=""
EDIT_COUNT=0 REREAD_LABELS="status:blocked"
assert_eq 0 "$(run_reconcile)" "declared superseded blocker with an open successor keeps the dependant blocked"
LIVE_REASON="COMPLETED"
EDIT_COUNT=0 REREAD_LABELS="status:blocked"
assert_eq 1 "$(run_reconcile)" "declared completed blocker still releases the dependant"
# GH#39500: a blocker closed not planned with no successor holds the dependant
# and routes it to AI recovery instead of unblocking it.
NATIVE_REASON="NOT_PLANNED" NO_SUCCESSOR=true NATIVE_EMPTY=false
EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20="Blocked by #10"
abandoned_summary=$(reconcile_dependants_after_verified_closure "owner/repo" 10 2>&1 >/dev/null || true)
[[ "$abandoned_summary" == *"unblocked=0"* && "$abandoned_summary" == *"held=1"* ]] &&
	pass "not-planned blocker without a successor is held, not unblocked" ||
	fail "not-planned blocker without a successor is held, not unblocked ($abandoned_summary)"
EDIT_COUNT=0 REREAD_LABELS="status:blocked"
assert_eq 1 "$(run_reconcile)" "held dependant receives only the AI-recovery label edit"
NATIVE_EMPTY=true LIVE_REASON="NOT_PLANNED"
EDIT_COUNT=0 REREAD_LABELS="status:blocked"
abandoned_summary=$(reconcile_dependants_after_verified_closure "owner/repo" 10 2>&1 >/dev/null || true)
[[ "$abandoned_summary" == *"unblocked=0"* && "$abandoned_summary" == *"held=1"* ]] &&
	pass "declared not-planned blocker without a successor is held" ||
	fail "declared not-planned blocker without a successor is held ($abandoned_summary)"
NO_SUCCESSOR=false
unset DER_STALE_BLOCKED_SKIP_TTL_SECONDS
NATIVE_EMPTY=false LIVE_REASON="" NATIVE_REASON=""

# GH#39856: aidevops:not-before time gate. An unexpired marker holds through
# both passes; an expired trusted marker releases a dependency-less
# needs-dependency hold exactly once, with one receipt comment.
NB_FUTURE='<!-- aidevops:not-before at=2999-01-01T00:00:00Z reason=external_event_date -->'
NB_PAST='<!-- aidevops:not-before at=2026-11-12T07:00:00Z reason=external_event_date -->'
NB_OBSERVATION='{"author_association":"OWNER","created_at":"2026-11-10T10:00:00Z","body":"CLAIM_RELEASED reason=blocked runner=x\nTerminal blocker: reason=external_trigger_pending owner=dependency-owner task=20"}'
nb_comment() {
	local association="$1" created="$2" body="$3"
	jq -cn --arg a "$association" --arg c "$created" --arg b "$body" '{author_association:$a,created_at:$c,body:$b}'
	return 0
}
nb_sweep() {
	local before="$EDIT_COUNT"
	reconcile_stale_blocked_issues owner/repo >/dev/null 2>&1 || true
	printf '%s\n' "$((EDIT_COUNT - before))"
	return 0
}
RECEIPT_LOG=$(mktemp)
DER_STALE_BLOCKED_SKIP_TTL_SECONDS=0
EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20="Blocked by #10" COMMENTS="[[$(nb_comment MEMBER 2026-11-01T00:00:00Z "$NB_FUTURE")]]"
assert_eq 0 "$(run_reconcile)" "unexpired trusted not-before keeps a resolved dependant blocked on close events"
EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20=$'Blocked by #10\n'"$NB_FUTURE" COMMENTS='[[]]'
assert_eq 0 "$(nb_sweep)" "unexpired body not-before keeps the stale sweep from releasing"
EDIT_COUNT=0 REREAD_LABELS="status:blocked" BODY20="Blocked by #10" COMMENTS="[[$(nb_comment NONE 2026-11-01T00:00:00Z "$NB_FUTURE")]]"
assert_eq 1 "$(nb_sweep)" "untrusted not-before comments cannot hold"
# The looping shape: external_trigger_pending release + needs-dependency, no
# native edges and no declared blockers.
NATIVE_EMPTY=true STALE_DEP_LABEL="" STALE_HOLD_LABEL="needs-dependency"
EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-dependency" BODY20="Results announced on the event date." COMMENTS="[[${NB_OBSERVATION}]]"
assert_eq 0 "$(nb_sweep)" "external trigger hold without a time gate stays blocked"
: >"$RECEIPT_LOG"
EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-dependency" COMMENTS="[[${NB_OBSERVATION},$(nb_comment OWNER 2026-11-10T10:05:00Z "$NB_PAST")]]"
assert_eq 1 "$(nb_sweep)" "expired trusted not-before releases a dependency-less needs-dependency hold"
assert_eq 1 "$(grep -c 'aidevops:not-before-released at=2026-11-12T07:00:00Z' "$RECEIPT_LOG")" "expired not-before release posts one receipt"
EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-dependency" \
	COMMENTS="[[${NB_OBSERVATION},$(nb_comment OWNER 2026-11-10T10:05:00Z "$NB_PAST"),$(nb_comment COLLABORATOR 2026-11-12T08:00:00Z '<!-- aidevops:not-before-released at=2026-11-12T07:00:00Z -->')]]"
assert_eq 0 "$(nb_sweep)" "a receipted expiry never releases the issue twice"
EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-dependency" \
	COMMENTS="[[${NB_OBSERVATION},$(nb_comment OWNER 2026-11-10T10:05:00Z "$NB_PAST"),$(nb_comment OWNER 2026-11-13T09:00:00Z 'CLAIM_RELEASED reason=blocked runner=y')]]"
assert_eq 0 "$(nb_sweep)" "a blocker observed after the gate expired still holds"
EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-dependency" \
	COMMENTS="[[${NB_OBSERVATION},$(nb_comment OWNER 2026-11-10T10:05:00Z "$NB_PAST"$'\nHUMAN_UNBLOCK_REQUIRED')]]"
assert_eq 0 "$(nb_sweep)" "an expired gate keeps independent strong hold markers"
EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-dependency" BODY20="$NB_PAST" COMMENTS="[[${NB_OBSERVATION}]]" ISSUE_ASSOC=NONE
assert_eq 0 "$(nb_sweep)" "an expired body gate by an untrusted author never releases"
EDIT_COUNT=0 REREAD_LABELS="status:blocked,needs-dependency" ISSUE_ASSOC=MEMBER
assert_eq 1 "$(nb_sweep)" "an expired body gate by a trusted author releases"
NATIVE_EMPTY=false STALE_DEP_LABEL="blocked-by:#10" STALE_HOLD_LABEL="" ISSUE_ASSOC="" BODY20="Blocked by #10" COMMENTS='[[]]'
unset DER_STALE_BLOCKED_SKIP_TTL_SECONDS
rm -f "$RECEIPT_LOG"
unset RECEIPT_LOG

# GH#33957: bounded passes resume from a per-repo cursor in ascending issue
# order until the whole blocked set is traversed. Unblock decisions are stubbed;
# only traversal is under test here.
_run_stale_cursor_pass() (
	local visited_log="$1"
	shift
	gh() {
		if [[ "$1 $2" != "api graphql" ]]; then
			# all = every read fails; a number = only that issue's read fails.
			case "${CURSOR_BODY_FETCH_FAIL:-}" in
			'') ;;
			all) return 1 ;;
			*) [[ "$2" != */"${CURSOR_BODY_FETCH_FAIL}" ]] || return 1 ;;
			esac
			printf '%s\n' '{"body":""}'
			return 0
		fi
		# CURSOR_OPEN / CURSOR_READY: issues with an open / closed native blocker.
		jq -cn --arg open "${CURSOR_OPEN:-}" --arg ready "${CURSOR_READY:-}" '
			($open | split(" ") | map(select(. != "") | tonumber)) as $o
			| ($ready | split(" ") | map(select(. != "") | tonumber)) as $r
			| [{data:{repository:{issues:{pageInfo:{hasNextPage:false},nodes:[9,3,7,5] | map(. as $n | {number:.,updatedAt:"v1",labels:{nodes:[{name:"status:blocked"}],pageInfo:{hasNextPage:false}},
				blockedBy:(if ($o | index($n)) != null then {totalCount:1,nodes:[{number:99,state:"OPEN"}]}
					elif ($r | index($n)) != null then {totalCount:1,nodes:[{number:98,state:"CLOSED"}]}
					else {totalCount:0,nodes:[]} end)})}}}}]'
		return 0
	}
	_der_try_unblock() {
		printf '%s\n' "$2" >>"$visited_log"
		return 0
	}
	local rc=0 assignment=""
	for assignment in "$@"; do
		export "${assignment?}"
	done
	reconcile_stale_blocked_issues owner/cursor >/dev/null 2>&1 || rc=$?
	return "$rc"
)
cursor_file="${DER_STALE_BLOCKED_CURSOR_DIR}/owner__cursor.cursor"
visited_log=$(mktemp)
pass_rc=0
_run_stale_cursor_pass "$visited_log" DER_STALE_BLOCKED_MAX_CANDIDATES=2 || pass_rc=$?
assert_eq "3 5" "$(paste -sd' ' "$visited_log")" "stale sweep visits blocked issues in ascending order up to the batch limit"
assert_eq "$DER_SWEEP_PARTIAL" "$pass_rc" "stale sweep reports a batch-limited pass as partial"
assert_eq 5 "$(cat "$cursor_file")" "stale sweep persists the last visited issue"
: >"$visited_log"
pass_rc=0
_run_stale_cursor_pass "$visited_log" DER_STALE_BLOCKED_MAX_CANDIDATES=2 || pass_rc=$?
assert_eq "7 9" "$(paste -sd' ' "$visited_log")" "next stale sweep resumes after the cursor"
assert_eq 0 "$pass_rc" "stale sweep reports a finished traversal as complete"
assert_eq 0 "$(cat "$cursor_file")" "finished traversal resets the cursor"
# GH#38680: an unreadable issue is handed to the retry ledger (whose drain
# re-reads it and still decides through _der_try_unblock) instead of ending
# the pass; only consecutive failures stop it, past the issues handed off.
retry_ledger="${DER_RETRY_DIR}/owner__cursor.txt"
: >"$visited_log"
pass_rc=0
_run_stale_cursor_pass "$visited_log" CURSOR_BODY_FETCH_FAIL=7 || pass_rc=$?
assert_eq "$DER_SWEEP_PARTIAL" "$pass_rc" "failed body fetch reports an incomplete traversal"
assert_eq "3 5 9" "$(paste -sd' ' "$visited_log")" "failed body fetch does not end the pass"
assert_eq "issue 7" "$(cat "$retry_ledger")" "failed body fetch queues the issue for retry"
: >"$visited_log"
pass_rc=0
_run_stale_cursor_pass "$visited_log" CURSOR_BODY_FETCH_FAIL=all DER_STALE_BLOCKED_MAX_CONSECUTIVE_FAILURES=2 || pass_rc=$?
assert_eq "$DER_SWEEP_PARTIAL" "$pass_rc" "consecutive read failures report partial"
assert_eq "" "$(paste -sd' ' "$visited_log")" "consecutive read failures visit nothing"
assert_eq 5 "$(_der_stale_cursor_read "$cursor_file")" "consecutive read failures stop after the issues handed off"
assert_eq "issue 3 issue 5" "$(paste -sd' ' "$retry_ledger")" "consecutive read failures queue each handed-off issue"
rm -rf "$DER_RETRY_DIR"
_der_stale_cursor_write "$cursor_file" 0
: >"$visited_log"
pass_rc=0
_run_stale_cursor_pass "$visited_log" DER_STALE_BLOCKED_DEADLINE_EPOCH=1 || pass_rc=$?
assert_eq "3" "$(paste -sd' ' "$visited_log")" "expired deadline still makes one visit of progress"
assert_eq "$DER_SWEEP_PARTIAL" "$pass_rc" "deadline-stopped stale sweep reports partial"
assert_eq 3 "$(cat "$cursor_file")" "deadline-stopped stale sweep keeps its cursor"
: >"$visited_log"
pass_rc=0
_run_stale_cursor_pass "$visited_log" DER_STALE_BLOCKED_STOP_EPOCH=1 || pass_rc=$?
assert_eq "" "$(paste -sd' ' "$visited_log")" "expired sweep stop makes no further visits"
assert_eq "$DER_SWEEP_PARTIAL" "$pass_rc" "stop-deadline stale sweep reports partial"
assert_eq 3 "$(cat "$cursor_file")" "stop-deadline stale sweep keeps its cursor"
: >"$visited_log"
_run_stale_cursor_pass "$visited_log" || true
assert_eq "5 7 9" "$(paste -sd' ' "$visited_log")" "unbounded pass completes the remaining traversal"
: >"$visited_log"
pass_rc=0
_run_stale_cursor_pass "$visited_log" DER_STALE_BLOCKED_MAX_CANDIDATES=2 \
	"DER_STALE_BLOCKED_CURSOR_DIR=${cursor_file}/unwritable" || pass_rc=$?
assert_eq 1 "$pass_rc" "unpersistable cursor reports failure instead of partial progress"
# GH#38680: open-blocker candidates are settled in the listing filter, so they
# no longer spend the candidate budget; a ready-only pass (the Pulse ready
# lane) visits only ready candidates and leaves the ordinary cursor alone.
_der_stale_cursor_write "$cursor_file" 0
: >"$visited_log"
_run_stale_cursor_pass "$visited_log" "CURSOR_OPEN=3 5" DER_STALE_BLOCKED_MAX_CANDIDATES=1 || true
assert_eq "7" "$(paste -sd' ' "$visited_log")" "prefiltered open-blocker candidates do not consume the candidate budget"
: >"$visited_log"
_run_stale_cursor_pass "$visited_log" CURSOR_READY=9 DER_STALE_BLOCKED_READY_ONLY=1 || true
assert_eq "9" "$(paste -sd' ' "$visited_log")" "ready-only pass visits only ready candidates"
assert_eq 7 "$(_der_stale_cursor_read "$cursor_file")" "ready-only pass leaves the ordinary cursor alone"
rm -f "$visited_log"

# GH#37965: exercise the production unblock path with thirty non-native held
# candidates followed by three native-ready candidates. Log every per-issue API
# call so a memo skip cannot accidentally hide a comments or labels request.
SCHEDULE_LOG="${DER_STALE_BLOCKED_CURSOR_DIR}/schedule.calls"
SCHEDULE_SUMMARY="${DER_STALE_BLOCKED_CURSOR_DIR}/schedule.summary"
_run_ready_pass() (
	local assignment="" rc=0
	for assignment in "$@"; do export "${assignment?}"; done
	dsr_repoint_if_superseded() { return 0; }
	gh() {
		local command="$1" arg="" number="" path=""
		shift
		if [[ "$command $1" == "api graphql" && "$*" == *'issues(states:OPEN'* ]]; then
			[[ "${SCHEDULE_LISTING:-ok}" != fail ]] || return 1
			jq -cn --arg mode "${SCHEDULE_LISTING:-ok}" --argjson ready "${SCHEDULE_READY:-true}" --arg updated "${SCHEDULE_UPDATED:-v1}" '
				[{data:{repository:{issues:{pageInfo:{hasNextPage:($mode == "truncated"),endCursor:"next"},nodes:[range(1;34) | {number:.,updatedAt:(if . == 1 then $updated else "v1" end),labels:{nodes:[{name:"status:blocked"}],pageInfo:{hasNextPage:false}},blockedBy:{
					totalCount:(if $mode == "partial" then 2 elif . > 30 and $ready then 1 else 0 end),
					nodes:(if . > 30 and $ready then [{number:99,state:"CLOSED"}] else [] end)}}]}}}}]'
			return 0
		fi
		if [[ "$command $1" == "api --paginate" && "$*" == *'issues?state=open'* ]]; then
			jq -cn --arg updated "${SCHEDULE_UPDATED:-v1}" --arg gate "${SCHEDULE_GATE:-}" '
				[[range(1;34) | {number:.,state:"open",title:"fixture",
					body:(if . == 1 then $gate else "" end),
					updated_at:(if . == 1 then $updated else "v1" end),labels:[{name:"status:blocked"}]}]]'
			return 0
		fi
		for arg in "$@"; do
			[[ "$arg" == repos/* ]] && path="$arg"
			[[ "$arg" == n=* ]] && number="${arg#n=}"
		done
		printf '%s %s\n' "$command" "$*" >>"$SCHEDULE_LOG"
		case "$command $1" in
		'api repos/owner/schedule/issues/'*)
			jq -cn --arg gate "${SCHEDULE_GATE:-}" --arg path "$path" '{body:(if ($path | endswith("/1")) then $gate else "" end)}'
			;;
		'api --paginate')
			printf 'visit %s\n' "${path%/comments*}" >>"$SCHEDULE_LOG"
			if [[ -n "${SCHEDULE_HOLD:-}" && "$path" == *"/${SCHEDULE_HOLD}/comments"* ]]; then
				printf '%s\n' '[[{"author_association":"OWNER","body":"Hold for review"}]]'
			else
				printf '[[]]\n'
			fi
			;;
		'api graphql')
			jq -cn --argjson n "$number" --argjson ready "${SCHEDULE_READY:-true}" '
				{data:{repository:{issue:{blockedBy:{pageInfo:{hasNextPage:false},nodes:
					(if $n > 30 and $ready then [{number:99,state:"CLOSED",stateReason:"COMPLETED",
						repository:{nameWithOwner:"owner/schedule"}}] else [] end)}}}}}'
			;;
		'issue view') printf 'status:blocked\n' ;;
		'issue edit') printf 'release %s\n' "$2" >>"$SCHEDULE_LOG" ;;
		*) return 1 ;;
		esac
		return 0
	}
	reconcile_stale_blocked_issues owner/schedule 2>"$SCHEDULE_SUMMARY" || rc=$?
	return "$rc"
)
_reset_ready_pass() {
	_der_stale_cursor_write "${DER_STALE_BLOCKED_CURSOR_DIR}/owner__schedule.cursor" 0
	_der_stale_cursor_write "${DER_STALE_BLOCKED_CURSOR_DIR}/owner__schedule.cursor.ready" 0
	_der_stale_cursor_write "${DER_STALE_BLOCKED_CURSOR_DIR}/owner__schedule.cursor.skip.json" '{}'
	: >"$SCHEDULE_LOG"
	return 0
}
_reset_ready_pass
_run_ready_pass DER_STALE_BLOCKED_DEADLINE_EPOCH=1 || true
assert_eq '31 32 33' "$(awk '/^release / {print $2}' "$SCHEDULE_LOG" | paste -sd' ' -)" "ready issues release before thirty ordinary candidates despite expired share"
assert_eq 3 "$(grep -c '^visit ' "$SCHEDULE_LOG")" "ready allowance does not spend expired share on ordinary candidates"
assert_eq 1 "$(grep -c 'ready=3 ready_visited=3 skipped_unchanged=0' "$SCHEDULE_SUMMARY")" "summary preserves ready counters"
_reset_ready_pass
_run_ready_pass DER_STALE_BLOCKED_DEADLINE_EPOCH=1 DER_STALE_BLOCKED_READY_MAX=1 SCHEDULE_HOLD=31 || true
assert_eq 0 "$(grep -c '^release ' "$SCHEDULE_LOG")" "recognized hold in ready queue never releases"
: >"$SCHEDULE_LOG"
_run_ready_pass DER_STALE_BLOCKED_DEADLINE_EPOCH=1 DER_STALE_BLOCKED_READY_MAX=1 SCHEDULE_HOLD=31 || true
assert_eq '32' "$(awk '/^release / {print $2}' "$SCHEDULE_LOG")" "ready cursor moves past a held ready candidate"
_reset_ready_pass
_run_ready_pass DER_STALE_BLOCKED_STOP_EPOCH=1 || true
assert_eq 1 "$(grep -c '^visit ' "$SCHEDULE_LOG")" "expired stop still permits one ready visit"
_reset_ready_pass
_run_ready_pass SCHEDULE_READY=false || true
assert_eq 33 "$(grep -c '^visit ' "$SCHEDULE_LOG")" "first held pass visits every candidate"
: >"$SCHEDULE_LOG"
_run_ready_pass SCHEDULE_READY=false || true
assert_eq 0 "$(wc -c <"$SCHEDULE_LOG" | tr -d ' ')" "unchanged held candidates make no per-issue API calls"
assert_eq 1 "$(grep -c 'skipped_unchanged=33' "$SCHEDULE_SUMMARY")" "summary counts memo skips"
_run_ready_pass SCHEDULE_READY=false SCHEDULE_UPDATED=v2 || true
assert_eq 1 "$(grep -c '^visit ' "$SCHEDULE_LOG")" "updated timestamp invalidates only the changed memo entry"
: >"$SCHEDULE_LOG"
_run_ready_pass SCHEDULE_READY=false DER_STALE_BLOCKED_SKIP_TTL_SECONDS=0 || true
assert_eq 33 "$(grep -c '^visit ' "$SCHEDULE_LOG")" "expired TTL visits held issues again"
: >"$SCHEDULE_LOG"
_run_ready_pass SCHEDULE_READY=false SCHEDULE_LISTING=fail || true
assert_eq 0 "$(grep -c '^visit ' "$SCHEDULE_LOG")" "failed listing fails closed"
_reset_ready_pass
_run_ready_pass SCHEDULE_LISTING=partial DER_STALE_BLOCKED_DEADLINE_EPOCH=1 || true
assert_eq 'visit repos/owner/schedule/issues/1' "$(grep '^visit ' "$SCHEDULE_LOG")" "incomplete native connection never asserts readiness"
_reset_ready_pass
_run_ready_pass SCHEDULE_READY=false 'SCHEDULE_GATE=<!-- aidevops:upstream-release-gate repo=owner/upstream commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa -->' || true
assert_eq false "$(jq 'has("1")' "${DER_STALE_BLOCKED_CURSOR_DIR}/owner__schedule.cursor.skip.json")" "upstream release gate is never memoized"
: >"$SCHEDULE_LOG"
_run_ready_pass SCHEDULE_READY=false 'SCHEDULE_GATE=<!-- aidevops:upstream-release-gate repo=owner/upstream commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa -->' || true
assert_eq 1 "$(grep -c '^visit ' "$SCHEDULE_LOG")" "upstream gate remains live while unchanged held neighbors skip"
_reset_ready_pass
_run_ready_pass DER_STALE_BLOCKED_READY_MAX=1 || true
assert_eq 0 "$(_der_stale_cursor_read "${DER_STALE_BLOCKED_CURSOR_DIR}/owner__schedule.cursor")" "ordinary traversal wraps even with ready overflow"
: >"$SCHEDULE_LOG"
_run_ready_pass DER_STALE_BLOCKED_READY_MAX=1 SCHEDULE_UPDATED=v2 || true
assert_eq 1 "$(grep -c '^visit repos/owner/schedule/issues/1$' "$SCHEDULE_LOG")" "ready overflow cannot starve changed ordinary candidates"
_reset_ready_pass
_run_ready_pass SCHEDULE_READY=false || true
: >"$SCHEDULE_LOG"
_run_ready_pass SCHEDULE_READY=false DER_STALE_BLOCKED_STOP_EPOCH=1 || true
assert_eq 0 "$(_der_stale_cursor_read "${DER_STALE_BLOCKED_CURSOR_DIR}/owner__schedule.cursor")" "hard stop prevents memo-skip cursor advancement"
_run_ready_pass SCHEDULE_READY=false DER_STALE_BLOCKED_MAX_CANDIDATES=2 || true
assert_eq 2 "$(_der_stale_cursor_read "${DER_STALE_BLOCKED_CURSOR_DIR}/owner__schedule.cursor")" "candidate limit bounds memo-skip traversal work"
_der_stale_cursor_write "${DER_STALE_BLOCKED_CURSOR_DIR}/owner__schedule.cursor" 0
: >"$SCHEDULE_LOG"
_run_ready_pass SCHEDULE_READY=false SCHEDULE_LISTING=truncated || true
assert_eq 0 "$(grep -c '^visit ' "$SCHEDULE_LOG")" "truncated listing fails closed"

# GH#35130: dependants of a superseded original are repointed at the successor.
# Stub world: #10 closed NOT_PLANNED "Superseded by #12" (open). #30 is blocked
# only by #10; #31 is blocked by #10 and an open #40 and must be left alone.
REPOINT_LOG=$(mktemp)
_run_repoint_case() (
	local dependant="$1"
	local mode="${2:-sweep}"
	gh() {
		local arg="" jq_filter="" path="" json=""
		[[ "$1" == "api" ]] || return 1
		shift
		for arg in "$@"; do
			if [[ -n "$jq_filter" && "$jq_filter" == "?" ]]; then jq_filter="$arg"; fi
			[[ "$arg" == "--jq" ]] && jq_filter="?"
			[[ "$arg" == repos/* ]] && path="$arg"
		done
		[[ "$jq_filter" == "?" ]] && jq_filter=""
		if [[ "$1" == "graphql" ]]; then
			if [[ "$*" == *issueOrPullRequest* ]]; then
				supersession_fixture "$@"
				return 0
			fi
			if [[ "$*" == *"n=31"* ]]; then
				printf '%s\n' '{"data":{"repository":{"issue":{"blockedBy":{"nodes":[{"number":10,"state":"CLOSED","stateReason":"NOT_PLANNED","repository":{"nameWithOwner":"owner/repo"}},{"number":40,"state":"OPEN","stateReason":null,"repository":{"nameWithOwner":"owner/repo"}}],"pageInfo":{"hasNextPage":false}}}}}}'
			else
				printf '%s\n' '{"data":{"repository":{"issue":{"blockedBy":{"nodes":[{"number":10,"state":"CLOSED","stateReason":"NOT_PLANNED","repository":{"nameWithOwner":"owner/repo"}}],"pageInfo":{"hasNextPage":false}}}}}}'
			fi
			return 0
		fi
		case "$path" in
		*/dependencies/blocking)
			printf '30\n'
			return 0
			;;
		*/dependencies/blocked_by)
			if [[ "$*" == *"-X POST"* ]]; then
				printf 'POST %s %s\n' "$path" "$*" >>"$REPOINT_LOG"
				return 0
			fi
			printf '10\n'
			return 0
			;;
		repos/owner/repo/issues/12)
			json=$(jq -cn --arg state "$SUCCESSOR_STATE" --arg reason "$SUCCESSOR_REASON" \
				'{id:9912,state:($state | ascii_downcase),state_reason:($reason | ascii_downcase),body:""}')
			;;
		repos/owner/repo/issues/*) json=$(jq -cn --arg body "${REPOINT_BODY:-$'Intro #10 text\nBlocked by: #10 and #7\n'}" '{id:9930,state:"open",body:$body}') ;;
		*) return 1 ;;
		esac
		if [[ -n "$jq_filter" ]]; then
			printf '%s' "$json" | jq -r "$jq_filter"
		else
			printf '%s\n' "$json"
		fi
		return 0
	}
	local stub_dir=""
	stub_dir=$(mktemp -d)
	# shellcheck disable=SC2016 # The stub script body is written literally.
	printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s"\n[[ "$2" == "--repo" ]] || [[ "$3" == "--repo" ]]; for a in "$@"; do [[ -f "$a" ]] && cat "$a" >>"%s"; done\nexit 0\n' "$REPOINT_LOG" "$REPOINT_LOG" >"${stub_dir}/write-helper"
	chmod +x "${stub_dir}/write-helper"
	DSR_GH_WRITE_HELPER="${stub_dir}/write-helper"
	local rc=0
	if [[ "$mode" == "consolidation" ]]; then
		dsr_repoint_dependants_of owner/repo 10 12 || rc=$?
	else
		dsr_repoint_if_superseded owner/repo "$dependant" || rc=$?
	fi
	rm -rf "$stub_dir"
	return "$rc"
)
SUCCESSOR_STATE="OPEN" SUCCESSOR_REASON=""
: >"$REPOINT_LOG"
_run_repoint_case 30 >/dev/null 2>&1
assert_eq 1 "$(grep -c '^POST .*issue_id=9912' "$REPOINT_LOG")" "superseded-only dependant gains a native edge to the successor"
assert_eq 1 "$(grep -c 'Blocked by: #12 and #7' "$REPOINT_LOG")" "superseded-only dependant has its Blocked-by line rewritten"
assert_eq 1 "$(grep -c 'Intro #10 text' "$REPOINT_LOG")" "non Blocked-by prose keeps the original reference"
assert_eq 1 "$(grep -c 'superseded by #12' "$REPOINT_LOG")" "superseded-only dependant gets one pointer comment"
: >"$REPOINT_LOG"
REPOINT_BODY='Decoupled <!-- aidevops:no-supersession-repoint -->' _run_repoint_case 30 >/dev/null 2>&1
assert_eq 0 "$(wc -c <"$REPOINT_LOG" | tr -d ' ')" "opted-out sweep leaves historical edges alone"
: >"$REPOINT_LOG"
REPOINT_BODY='Decoupled <!-- aidevops:no-supersession-repoint -->' _run_repoint_case 30 consolidation >/dev/null 2>&1
assert_eq 0 "$(wc -c <"$REPOINT_LOG" | tr -d ' ')" "opted-out consolidation does not mutate the dependant"
: >"$REPOINT_LOG"
_run_repoint_case 31 >/dev/null 2>&1
assert_eq 0 "$(wc -c <"$REPOINT_LOG" | tr -d ' ')" "dependant with an open blocker is left alone"
SUCCESSOR_STATE="CLOSED" SUCCESSOR_REASON="COMPLETED"
: >"$REPOINT_LOG"
_run_repoint_case 30 >/dev/null 2>&1
assert_eq 1 "$(grep -c '^POST .*issue_id=9912' "$REPOINT_LOG")" "completed successor gains the dependant's native edge"
assert_eq 1 "$(grep -c 'Blocked by: #12 and #7' "$REPOINT_LOG")" "completed successor replaces the original Blocked-by reference"
: >"$REPOINT_LOG"
_run_repoint_case 30 consolidation >/dev/null 2>&1
assert_eq 1 "$(grep -c '^POST .*issue_id=9912' "$REPOINT_LOG")" "consolidation accepts a closed completed successor"
SUCCESSOR_REASON="NOT_PLANNED"
: >"$REPOINT_LOG"
repoint_status=0
_run_repoint_case 30 consolidation >/dev/null 2>&1 || repoint_status=$?
assert_eq 1 "$repoint_status" "consolidation rejects a closed not-planned successor"
assert_eq 0 "$(wc -c <"$REPOINT_LOG" | tr -d ' ')" "unresolved successor does not mutate dependants"
rm -f "$REPOINT_LOG"

if grep -q 'issues(first:100,states:' "${SCRIPTS_DIR}/dependency-event-reconciler.sh"; then
	fail "reconciler must not enumerate latest repository issues"
else
	pass "reconciler avoids broad repository issue enumeration"
fi
if grep -q '_merge_finalize_post_merge' < <(grep -A25 'if ! _merge_verify_completed_state' "${SCRIPTS_DIR}/full-loop-helper-merge.sh") &&
	grep -q 'reconcile_dependants_after_verified_closure' < <(grep -A30 '^_merge_reconcile_closing_issues()' "${SCRIPTS_DIR}/full-loop-helper-merge.sh"); then
	pass "full-loop hook follows verified merge state"
else
	fail "full-loop hook follows verified merge state"
fi
# The post-merge close path moved from pulse-merge.sh to pulse-merge-issue-closeout.sh.
if grep -A6 'if _gh_with_timeout write gh issue close' "${SCRIPTS_DIR}/pulse-merge-issue-closeout.sh" | grep 'reconcile_dependants_after_verified_closure' >/dev/null; then
	pass "pulse hook runs only after close command success"
else
	fail "pulse hook runs only after close command success"
fi
if grep -q 'reconcile_dependants_after_verified_closure' < <(grep -A8 "if gh \"\${close_args\[\@\]}\"" "${SCRIPTS_DIR}/issue-sync-helper-close.sh"); then
	pass "managed direct-close hook runs only after close success"
else
	fail "managed direct-close hook runs only after close success"
fi

# GH#41442: cross-repo Blocked by: owner/repo#N must resolve against the
# blocker's own repository, never the dependant's repository, and fail closed
# when the cross-repo blocker is open or unreadable.
cross_cand=$(candidate 20 OPEN "t20: cross-repo" "Blocked by: other/repo#7" "status:blocked" "this/repo")
if _der_candidate_declares "$cross_cand" 7 "" "this/repo"; then
	fail "candidate declaring other/repo#7 must not match closed this/repo#7"
else
	pass "candidate declaring other/repo#7 does not match closed this/repo#7"
fi
if _der_candidate_declares "$cross_cand" 7 "" "other/repo"; then
	pass "candidate declaring other/repo#7 matches closed other/repo#7"
else
	fail "candidate declaring other/repo#7 must match closed other/repo#7"
fi
if _der_candidate_declares "$cross_cand" 7 "" "Other/Repo"; then
	pass "candidate declaring other/repo#7 matches closed Other/Repo#7 case-insensitively"
else
	fail "candidate declaring other/repo#7 must match repo slug case-insensitively"
fi

bare_cand=$(candidate 21 OPEN "t21: local" "Blocked by: #7" "status:blocked" "this/repo")
if _der_candidate_declares "$bare_cand" 7 "" "other/repo"; then
	fail "candidate declaring bare #7 in this/repo must not match closed other/repo#7"
else
	pass "candidate declaring bare #7 in this/repo does not match closed other/repo#7"
fi

_run_cross_repo_unblock_case() {
	local mode="$1"
	local cand_json="$2"
	(
		gh() {
			local cmd="$1"
			shift
			case "$cmd $1" in
			"issue view")
				if [[ "$*" == *"--json state"* ]]; then
					if [[ "$*" == *"--repo other/repo"* && "$*" == "view 7 "* ]]; then
						case "$mode" in
						open)
							printf 'OPEN:\n'
							return 0
							;;
						closed)
							printf 'CLOSED:COMPLETED\n'
							return 0
							;;
						unreadable)
							return 1
							;;
						esac
					fi
					if [[ "$*" == *"--repo this/repo"* && "$*" == "view 7 "* ]]; then
						printf 'CLOSED:COMPLETED\n'
						return 0
					fi
					return 1
				fi
				printf 'status:blocked\n'
				return 0
				;;
			"issue edit")
				[[ "$mode" == "closed" ]] && return 0
				printf 'UNEXPECTED_EDIT\n'
				return 0
				;;
			"api graphql")
				printf '{"data":{"repository":{"issue":{"blockedBy":{"nodes":[],"pageInfo":{"hasNextPage":false}}}}}}\n'
				return 0
				;;
			"api --paginate")
				printf '[[]]\n'
				return 0
				;;
			esac
			return 1
		}
		_DER_RESULT=""
		local rc=0
		_der_try_unblock "this/repo" 20 "$cand_json" >/dev/null 2>&1 || rc=$?
		printf '%s:%s\n' "$rc" "$_DER_RESULT"
	)
	return 0
}

# End-to-end _der_try_unblock with a repo-aware gh stub: this/repo#7 is CLOSED,
# other/repo#7 is OPEN -> must stay blocked (DER_NOT_READY, _DER_RESULT != unblocked).
cross_repo_status=$(_run_cross_repo_unblock_case open "$cross_cand")
assert_eq "${DER_NOT_READY}:not_ready" "$cross_repo_status" "open cross-repo blocker other/repo#7 keeps this/repo#20 blocked even when this/repo#7 is closed"

# Unreadable cross-repo blocker must fail closed (rc=1, not unblocked).
cross_unreadable_status=$(_run_cross_repo_unblock_case unreadable "$cross_cand")
assert_eq "1:not_ready" "$cross_unreadable_status" "unreadable cross-repo blocker fails closed without unblocking"

# Closed cross-repo blocker other/repo#7 unblocks this/repo#20.
cross_closed_status=$(_run_cross_repo_unblock_case closed "$cross_cand")
assert_eq "0:unblocked" "$cross_closed_status" "closed cross-repo blocker other/repo#7 unblocks this/repo#20"

# Close-event search hit in owner/repo declaring other/repo#10 must not be
# selected or mutated when owner/repo#10 closes.
EDIT_COUNT=0 REREAD_LABELS="status:blocked" NATIVE_DIRECT=false EXPLICIT_LABEL=false BODY20="Blocked by: other/repo#10"
assert_eq 0 "$(run_reconcile)" "closing owner/repo#10 ignores search candidate blocked on other/repo#10"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
exit $?
