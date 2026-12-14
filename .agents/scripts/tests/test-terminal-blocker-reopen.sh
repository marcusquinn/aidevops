#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# GH#40206: production-path replay, isolated from providers and GitHub writes.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
export AIDEVOPS_BLOCKER_RECOVERY_DIR="$ROOT/recovery"
export AIDEVOPS_WORKER_BLOCKER_LOG_FILE="$ROOT/captured.jsonl"
export TERMINAL_BLOCKER_SELF_LOGIN=runner-b TERMINAL_BLOCKER_NOW_EPOCH=1795521600
unset WORKER_ISSUE_NUMBER DISPATCH_REPO_SLUG
# shellcheck source=../terminal-blocker-circuit.sh
source "$SCRIPT_DIR/terminal-blocker-circuit.sh"
# shellcheck source=../terminal-blocker-recovery-helper.sh
source "$SCRIPT_DIR/terminal-blocker-recovery-helper.sh"

_terminal_blocker_triage_unknown() { return 1; }

report='BLOCKED: source_exhausted; official API returned HTTP 500. Recheck after 24 h.'
jq -nc --arg text "$report" '{type:"text",text:$text}' >"$ROOT/output"
terminal_blocker_capture_output "$ROOT/output"
[[ "$(_terminal_blocker_reason "$AIDEVOPS_TERMINAL_BLOCKER_FINGERPRINT")" == external_trigger_pending ]]
[[ "$AIDEVOPS_TERMINAL_BLOCKER_RECHECK_AFTER" == 2026-11-25T12:00:00Z ]]
fragment=$(terminal_blocker_observation_fragment aaaaaaaaaaaaaaaaaaaaaaaa "$AIDEVOPS_TERMINAL_BLOCKER_FINGERPRINT" first status:blocked)
[[ "$fragment" == *'Recheck after: 2026-11-25T12:00:00Z'* ]]
comments=$(jq -nc --arg body "$fragment" '[{id:1,author:"runner_a",author_association:"MEMBER",created_at:"2026-11-24T12:00:00Z",body:$body}]')
terminal_blocker_dated_hold_active "$comments"
terminal_blocker_task_revision() {
	printf 'bbbbbbbbbbbbbbbbbbbbbbbb\n'
	return 0
}
terminal_blocker_observation_hold_active "$comments" '{"body":"changed brief"}' owner/repo 42 ''
terminal_blocker_circuit_active "$comments" '{}' owner/repo 42 ''
rc=0
_tbr_release_circuit_hold owner/repo 42 '{"labels":[{"name":"status:blocked"}]}' "$comments" || rc=$?
[[ "$rc" != 0 ]]
printf 'PASS final exit capture, public timestamp, cross-runner hold and release guard\n'

captured=$(jq -nc '{detail:"BLOCKED: source_exhausted; recheck after 2026-11-27"}')
[[ "$(_terminal_blocker_recheck_after "$captured")" == 2026-11-27T00:00:00Z ]]
captured=$(jq -nc '{detail:"BLOCKED: recheck after 2026-02-30"}')
[[ -z "$(_terminal_blocker_recheck_after "$captured")" ]]
for reason in permission_required input_required runner_capability_unmet; do
	jq -nc --arg text "$report"$'\n'"TERMINAL_BLOCKER_REASON=$reason"$'\nTERMINAL_BLOCKER_INPUT_OWNER=maintainer' '{type:"text",text:$text}' >"$ROOT/output"
	terminal_blocker_capture_output "$ROOT/output"
	[[ -z "$AIDEVOPS_TERMINAL_BLOCKER_RECHECK_AFTER" ]]
done
# Neither tool output nor an earlier assistant part may introduce a deadline.
jq -nc --arg text "$report" '{type:"tool_result",text:$text},{type:"text",text:"BLOCKED: unspecified"}' >"$ROOT/output"
terminal_blocker_capture_output "$ROOT/output"
[[ -z "$AIDEVOPS_TERMINAL_BLOCKER_RECHECK_AFTER" ]]
TERMINAL_BLOCKER_NOW_EPOCH=1795608000
if terminal_blocker_dated_hold_active "$comments"; then exit 1; fi
newer=$(jq -nc --arg body "<!-- aidevops:terminal-blocker-circuit revision=bbbbbbbbbbbbbbbbbbbbbbbb blocker=8880b4ae29849cb3e2493be9 -->" '{id:2,author_association:"MEMBER",created_at:"2026-11-24T13:00:00Z",body:$body}')
variant=$(jq -c --argjson newer "$newer" '. + [$newer]' <<<"$comments")
if _terminal_blocker_observed_recheck_after "$variant"; then exit 1; fi
variant=$(jq -c '.[1].body += "\nRecheck after: 2026-11-26T12:00:00Z"' <<<"$variant")
[[ "$(_terminal_blocker_observed_recheck_after "$variant")" == 2026-11-26T12:00:00Z ]]
printf 'PASS date validation, class isolation, final-only evidence and expiry\n'

# GH#41836: expired observation date, then a newer trusted renewal marker.
renewal=$(jq -nc '{id:3,author_association:"MEMBER",created_at:"2026-11-25T13:00:00Z",body:"<!-- aidevops:terminal-blocker-renewal -->\nRecheck after: 2026-11-30T00:00:00Z"}')
renewed=$(jq -c --argjson r "$renewal" '. + [$r]' <<<"$comments")
[[ "$(_terminal_blocker_observed_recheck_after "$renewed")" == 2026-11-30T00:00:00Z ]]
terminal_blocker_dated_hold_active "$renewed"
# Renewal is untrusted when authored by an outsider.
outsider=$(jq -c '.[-1].author_association = "NONE"' <<<"$renewed")
if terminal_blocker_dated_hold_active "$outsider"; then exit 1; fi
# Once the renewed date passes, the hold lapses.
TERMINAL_BLOCKER_NOW_EPOCH=1796000000
if terminal_blocker_dated_hold_active "$renewed"; then exit 1; fi
TERMINAL_BLOCKER_NOW_EPOCH=1795608000
printf 'PASS trusted renewal extends an expired dated hold\n'

# GH#42943: a runner-local failure cannot cancel a peer's future renewal,
# even if the worker has already projected status:available.
capability=$(terminal_blocker_observation_fragment aaaaaaaaaaaaaaaaaaaaaaaa \
	"$(_terminal_blocker_hash v2:runner_capability_unmet)" first status:available)
peer_history=$(jq -c --arg body "$capability" '.[-1].author_association = "COLLABORATOR"
	| . + [{id:4,author_association:"MEMBER",created_at:"2026-11-25T13:10:00Z",body:$body}]' <<<"$renewed")
available='{"title":"phase","body":"original","labels":[{"name":"status:available"}]}'
TERMINAL_BLOCKER_NOW_EPOCH=1795996799
terminal_blocker_circuit_active "$peer_history" "$available" owner/repo 42 ''
rc=0
_tbr_release_circuit_hold owner/repo 42 "$available" "$peer_history" || rc=$?
[[ "$rc" == 2 ]]
malformed=$(jq -c '. + [(.[] | select(.id==3) | .id=5 | .created_at="2026-11-25T13:15:00Z"
	| .body |= sub("11-30";"11-31"))]' <<<"$peer_history")
terminal_blocker_dated_hold_active "$malformed"
retry_history=$(jq -c '. + [{id:5,author_association:"OWNER",created_at:"2026-11-25T13:20:00Z",body:"terminal-blocker-circuit:retry"}]' <<<"$peer_history")
if terminal_blocker_dated_hold_active "$retry_history"; then exit 1; fi
terminal_blocker_dated_hold_active "$(jq -c '.[-1].author_association="COLLABORATOR"' <<<"$retry_history")"
TERMINAL_BLOCKER_NOW_EPOCH=1795996800
if terminal_blocker_circuit_active "$peer_history" "$available" owner/repo 42 ''; then exit 1; fi
TERMINAL_BLOCKER_NOW_EPOCH=1795608000
printf 'PASS later capability release cannot override a trusted renewal before retry or expiry\n'

(
	# Replay projection after the receipt, including a renewal published
	# between the worker's first read and claim cleanup.
	# shellcheck source=../headless-runtime-failure.sh
	source "$SCRIPT_DIR/headless-runtime-failure.sh"
	AIDEVOPS_TERMINAL_BLOCKER_FINGERPRINT=$(_terminal_blocker_hash v2:runner_capability_unmet)
	AIDEVOPS_TERMINAL_BLOCKER_MISSING_SECRETS=""
	gh_issue_edit_safe() { return 0; }
	terminal_blocker_fetch_trusted_comments() { printf '%s\n' "$peer_history"; return 0; }
	terminal_blocker_fetch_issue() { printf '%s\n' "$available"; return 0; }
	_hrff_project_blocked_exit() { projected=blocked; return 0; }
	_unlock_issue_after_dispatch_release() { return 0; }
	clear_active_status_on_release() { projected="${4:-}"; return 0; }
	projected=""
	_hrff_project_post_release_state 42 owner/repo runner-b blocked
	[[ "$projected" == blocked ]]
	TERMINAL_BLOCKER_NOW_EPOCH=1795996800
	_hrff_project_post_release_state 42 owner/repo runner-b blocked
	[[ "$projected" == available ]]
)
printf 'PASS capability release projects blocked during renewal and available at expiry\n'

(
	# Exercise the real record path with isolated GitHub reads and writes.
	WORKER_GITHUB_LOGIN=runner-b
	_tbr_policy_load() { _TBR_POLICY_STATE=none:absent; return 0; }
	gh() {
		local endpoint="${2:-}"
		case "$endpoint" in
		*/comments*) printf '[]\n' ;;
		*/issues/42) jq -c '. + {state:"open",assignees:[]}' <<<"$available" ;;
		*) return 1 ;;
		esac
		return 0
	}
	bash() {
		local script="$1"
		[[ "$script" == */gh-write-helper.sh ]] || return 1
		jq -Rs '.' >"$ROOT/published.json"
		return 0
	}
	blocked_needs_label_for_reason() { printf 'needs-dependency\n'; return 0; }
	set_issue_status() { projected="${3:-}"; return 0; }
	projected=""
	tbr_record owner/repo 42 <<<'{"wake":"external_trigger","next_action":"recheck","evidence":"private","recheck_after":"2099-01-01T00:00:00Z"}'
	[[ "$projected" == blocked ]]
	terminal_blocker_dated_hold_active '[]' "$available" owner/repo 42
	revised=$(jq -c '.body="repaired"' <<<"$available")
	if terminal_blocker_dated_hold_active '[]' "$revised" owner/repo 42; then exit 1; fi
	public=$(jq -c '[{id:7,created_at:"2026-11-25T13:00:00Z",author_association:"MEMBER",body:.}]' "$ROOT/published.json")
	[[ "$public" != *private* ]]
	terminal_blocker_dated_hold_active "$public" "$available"
	if terminal_blocker_dated_hold_active "$public" "$revised"; then exit 1; fi
)
printf 'PASS recording repairs a stale label and binds private and public deadlines to the brief\n'

# GH#41836: a renewal bounds only the marker it follows. A superseded
# observation date must not outlive the newer circuit, and the renewal must
# not shorten the followed marker's date.
obs=$(jq -nc '{id:20,author_association:"MEMBER",created_at:"2026-11-24T12:00:00Z",body:"<!-- aidevops:terminal-blocker-observation revision=aaaaaaaaaaaaaaaaaaaaaaaa blocker=8880b4ae29849cb3e2493be9 -->\nRecheck after: 2026-11-25T12:00:00Z"}')
circuit_late=$(jq -nc '{id:21,author_association:"MEMBER",created_at:"2026-11-24T13:00:00Z",body:"<!-- aidevops:terminal-blocker-circuit revision=aaaaaaaaaaaaaaaaaaaaaaaa blocker=8880b4ae29849cb3e2493be9 -->\nRecheck after: 2026-11-25T08:00:00Z"}')
renewal_short=$(jq -nc '{id:22,author_association:"MEMBER",created_at:"2026-11-24T14:00:00Z",body:"<!-- aidevops:terminal-blocker-renewal -->\nRecheck after: 2026-11-25T10:00:00Z"}')
history=$(jq -nc --argjson o "$obs" --argjson c "$circuit_late" --argjson r "$renewal_short" '[$o,$c,$r]')
# Renewed 10:00, followed circuit 08:00; the superseded 12:00 observation
# must not keep the hold at 11:00.
TERMINAL_BLOCKER_NOW_EPOCH=1795604400
if terminal_blocker_dated_hold_active "$history"; then exit 1; fi
# The followed circuit (08:00) still bounds a shorter 07:00 renewal at 07:30.
renewal_short=$(jq -c '.body = "<!-- aidevops:terminal-blocker-renewal -->\nRecheck after: 2026-11-25T07:00:00Z"' <<<"$renewal_short")
history=$(jq -nc --argjson o "$obs" --argjson c "$circuit_late" --argjson r "$renewal_short" '[$o,$c,$r]')
TERMINAL_BLOCKER_NOW_EPOCH=1795591800
terminal_blocker_dated_hold_active "$history"
TERMINAL_BLOCKER_NOW_EPOCH=1795608000
printf 'PASS renewal bounds only the followed marker, not a superseded observation date\n'
# A (promoted) renewal dated before the observation must never shorten the hold.
early=$(jq -c '.[-1].body = "<!-- aidevops:terminal-blocker-renewal -->\nRecheck after: 2026-11-25T06:00:00Z"' <<<"$renewed")
[[ "$(_terminal_blocker_observed_recheck_after "$early")" == 2026-11-25T12:00:00Z ]]
printf 'PASS earlier-dated renewal cannot shorten a dated hold\n'

TEST_TIMELINE='[{"event":"cross-referenced","source":{"issue":{"number":101,"repository_url":"https://api.github.com/repos/Owner/Repo","pull_request":{}}}},{"event":"cross-referenced","source":{"issue":{"number":102,"repository_url":"https://api.github.com/repos/owner/repo","pull_request":{}}}},{"event":"cross-referenced","source":{"issue":{"number":101,"repository_url":"https://api.github.com/repos/owner/repo","pull_request":{}}}}]'
TEST_MERGED=true
TEST_API_FAILURE=none TEST_PR_JSON=""
gh() {
	local command="$1" path="${2:-}"
	[[ "$command" == api ]] || return 1
	if [[ "$path" == "repos/owner/repo/issues/42/dependencies/blocked_by" ]]; then
		printf '%s\n' "${TEST_EDGES:-[]}"
		return 0
	fi
	if [[ "$path" == --paginate ]]; then
		[[ "$TEST_API_FAILURE" != timeline ]] || return 1
		printf '%s\n' "$TEST_TIMELINE"
	else
		[[ "$TEST_API_FAILURE" != pr ]] || return 1
		if [[ -n "$TEST_PR_JSON" ]]; then
			printf '%s\n' "$TEST_PR_JSON"
			return 0
		fi
		jq -nc --argjson merged "$TEST_MERGED" '{merged:$merged,merged_at:(if $merged then "2026-11-24T11:00:00Z" else null end),body:"Partial implementation. For #42"}'
	fi
	return 0
}
cap_issue='{"body":"Maximum: two-session cap. Remaining ledger: source consent pending."}'
cap_hold=$(terminal_blocker_session_cap_hold_active "$cap_issue" owner/repo 42)
[[ "$cap_hold" == *'budget=2 merged_prs=101,102 next_action=session_cap_split'* ]]
TEST_MERGED=false
if terminal_blocker_session_cap_hold_active "$cap_issue" owner/repo 42; then exit 1; fi
TEST_MERGED=true
TEST_TIMELINE=$(jq -c '.[0:1]' <<<"$TEST_TIMELINE")
if terminal_blocker_session_cap_hold_active "$cap_issue" owner/repo 42; then exit 1; fi
printf 'PASS cap exhaustion, REST source shape, distinct merged partial PRs and unspent budget\n'

# Prose cap wording: one merged partial PR exhausts a cap of 1; two do not.
TEST_TIMELINE=$(jq -c '.[0:1]' <<<"$TEST_TIMELINE")
for wording in 'at most one session' 'One worker session at most'; do
	prose_hold=$(terminal_blocker_session_cap_hold_active "$(jq -nc --arg b "An issue gets $wording." '{body:$b}')" owner/repo 42) || exit 1
	[[ "$prose_hold" == *'budget=1 '* ]]
done
if terminal_blocker_session_cap_hold_active '{"body":"No session count here."}' owner/repo 42; then exit 1; fi
if terminal_blocker_session_cap_hold_active '{"body":"An issue gets at most two sessions."}' owner/repo 42; then exit 1; fi
# Two distinct merged partial PRs exhaust a prose cap of two.
TEST_TIMELINE=$(jq -c '. + [{"event":"cross-referenced","source":{"issue":{"number":102,"repository_url":"https://api.github.com/repos/owner/repo","pull_request":{}}}}]' <<<"$TEST_TIMELINE")
prose_two=$(terminal_blocker_session_cap_hold_active '{"body":"An issue gets at most two sessions."}' owner/repo 42) || exit 1
[[ "$prose_two" == *'budget=2 '* ]]
printf 'PASS prose session-cap wording\n'

# Exercise the supervisor's remote-intake path without local excerpts or writes.
TEST_COMMENTS="$comments"
fixture_issue=$(jq -nc '{state:"open",body:"### Files Scope\n- helper.sh",title:"phase",updated_at:"2026-11-24T12:00:00Z",labels:[{name:"status:blocked"}]}')
_tbr_entry_registered() { return 0; }
_tbr_check_intake_entry() { return 3; }
_tbr_skip_decided_unchanged() { return 1; }
_tbr_skip_unchanged_entry() { return 1; }
_tbr_decision_active() { return 1; }
_tbr_repo_path() { return 0; }
terminal_blocker_task_revision() {
	printf 'aaaaaaaaaaaaaaaaaaaaaaaa\n'
	return 0
}
terminal_blocker_fetch_queue_issue() {
	printf '%s\n' "$fixture_issue"
	return 0
}
terminal_blocker_fetch_trusted_comments() {
	printf '%s\n' "$TEST_COMMENTS"
	return 0
}
_tbr_print_entry() {
	printf '{"intake":"remote_observation"}\n'
	return 0
}
jq -nc '{repo:"owner/repo",issue:42,reason:"external_trigger_pending",intake:"remote_observation"}' >"$ROOT/entry.json"
TERMINAL_BLOCKER_NOW_EPOCH=1795521600
rc=0
_tbr_check_entry "$ROOT/entry.json" >"$ROOT/pending" || rc=$?
[[ "$rc" == 1 && ! -s "$ROOT/pending" ]]
TERMINAL_BLOCKER_NOW_EPOCH=1795608000
_tbr_check_entry "$ROOT/entry.json" >"$ROOT/pending"
jq -e '.recheck_after == "2026-11-25T12:00:00Z" and .next_action == "recheck_external_trigger"' "$ROOT/pending"
fixture_issue=$(jq -c --arg body 'two-session cap; unfinished ledger' '.body=$body' <<<"$fixture_issue")
TEST_TIMELINE=$(jq -nc '[101,102] | map({event:"cross-referenced",source:{issue:{number:.,repository_url:"https://api.github.com/repos/owner/repo",pull_request:{}}}})')
_tbr_check_entry "$ROOT/entry.json" >"$ROOT/pending"
jq -e '.scheduling.next_action == "session_cap_split" and (.scheduling.evidence | contains("merged_prs=101,102"))' "$ROOT/pending"
# GH#42652: receipt plus all-closed blocked_by edges reconcile instead of re-splitting.
TEST_COMMENTS='[{"body":"<!-- aidevops:recovery-policy:session_cap_split:42 -->\nSplit task: #50\n"}]'
TEST_EDGES='[{"number":50,"state":"closed"},{"number":61,"state":"closed"}]'
_tbr_check_entry "$ROOT/entry.json" >"$ROOT/pending"
jq -e '.scheduling.next_action == "reconcile_split_parent" and .scheduling.closed_split == "split=50 continuations=61"' "$ROOT/pending"
TEST_EDGES='[{"number":50,"state":"closed"},{"number":61,"state":"open"}]'
_tbr_check_entry "$ROOT/entry.json" >"$ROOT/pending"
jq -e '.scheduling.next_action == "session_cap_split"' "$ROOT/pending"
# GH#42846: open receipt split, marked open edge without receipt, and legacy section open split emit await_split.
TEST_EDGES='[{"number":50,"state":"open"},{"number":61,"state":"open"}]'
_tbr_check_entry "$ROOT/entry.json" >"$ROOT/pending"
jq -e '.scheduling.next_action == "await_split" and (.scheduling.evidence | contains("open_split=50"))' "$ROOT/pending"
TEST_COMMENTS='[]'
TEST_EDGES='[{"number":55,"state":"open","body":"<!-- aidevops:recovery-policy:session_cap_split:42 -->\nSplit"}]'
_tbr_check_entry "$ROOT/entry.json" >"$ROOT/pending"
jq -e '.scheduling.next_action == "await_split" and (.scheduling.evidence | contains("open_split=55"))' "$ROOT/pending"
saved_fixture_issue="$fixture_issue"
fixture_issue=$(jq -c --arg body $'two-session cap; unfinished ledger\n<!-- aidevops:brief-owner-section id=session-cap-split-42 -->\nSplit: #50\n<!-- /aidevops:brief-owner-section -->\nUnrelated #40' '.body=$body' <<<"$fixture_issue")
TEST_EDGES='[{"number":50,"state":"open","body":"legacy"}]'
_tbr_check_entry "$ROOT/entry.json" >"$ROOT/pending"
jq -e '.scheduling.next_action == "await_split" and (.scheduling.evidence | contains("open_split=50"))' "$ROOT/pending"
TEST_EDGES='[{"number":50,"state":"closed","body":"legacy"},{"number":40,"state":"open","body":"unrelated"}]'
_tbr_check_entry "$ROOT/entry.json" >"$ROOT/pending"
jq -e '.scheduling.next_action == "session_cap_split"' "$ROOT/pending"
fixture_issue="$saved_fixture_issue"
TEST_EDGES='[]'
TEST_COMMENTS="$comments"
for TEST_API_FAILURE in timeline pr; do
	_tbr_check_entry "$ROOT/entry.json" >"$ROOT/pending"
	jq -e '.scheduling.next_action == "verify_session_cap" and .scheduling.evidence == ""' "$ROOT/pending"
done
TEST_API_FAILURE=none
for TEST_PR_JSON in '{}' null '{"merged":"false"}'; do
	_tbr_check_entry "$ROOT/entry.json" >"$ROOT/pending"
	jq -e '.scheduling.next_action == "verify_session_cap"' "$ROOT/pending"
done
TEST_PR_JSON=""
TEST_TIMELINE='[{"event":"cross-referenced","source":{"issue":{"number":null,"pull_request":{}}}}]'
_tbr_check_entry "$ROOT/entry.json" >"$ROOT/pending"
jq -e '.scheduling.next_action == "verify_session_cap"' "$ROOT/pending"
printf 'PASS future holds park remote intake; due dates and spent caps reach supervisor\n'
