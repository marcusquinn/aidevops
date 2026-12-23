#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Fleet, recovery-fallback and owner-scoped discovery cases for the terminal-blocker circuit.
# Sourced by test-terminal-blocker-circuit.sh (shares its fixtures, print_result
# and TEST_* state); not executable standalone.

if [[ -n "${_TBC_DISCOVERY_TESTS_LOADED:-}" ]]; then
	return 0 2>/dev/null || exit 0
fi
_TBC_DISCOVERY_TESTS_LOADED=1

# Deterministic clock checks complement the real CLI passes below: even when
# queue, seed and holds consume their entire shares, unclassified gets time.
_intake_budget_checks() {
	if ! (
		# Unsetting SECONDS removes its ticking special property in this
		# isolated subshell, so scheduler assertions cannot cross a clock tick.
		unset SECONDS
		SECONDS=0
		local TBR_DEADLINE=$((SECONDS + 22)) TBR_QUEUE_DEADLINE="$SECONDS"
		local TBR_INTAKE_DEADLINE=$((SECONDS + 7))
		local TBR_BUDGET_SECONDS=45 TBR_STAGE_SECONDS=8 TBR_DISCOVERY_SECONDS=15
		local stage="" calls="" rc=0 donate=0
		# Exercise the real stage wrapper with a fake timeout, without API calls.
		timeout_sec() {
			local cap="$1"
			printf '%s\n' "$cap" >"${TEST_ROOT}/intake-cap"
			return 0
		}
		# Entries can exceed the eight-second stage cap, but not the queue share.
		TBR_DEADLINE=$((SECONDS + 45))
		TBR_QUEUE_DEADLINE=$((SECONDS + 23))
		_tbr_run_stage entry unused || exit 1
		[[ "$(<"${TEST_ROOT}/intake-cap")" -eq 23 ]] || exit 1
		TBR_DEADLINE=$((SECONDS + 22))
		TBR_QUEUE_DEADLINE="$SECONDS"
		for stage in seed holds unclassified; do
			TBR_INTAKE_DEADLINE=$((SECONDS + 7))
			_tbr_run_stage "$stage" unused || exit 1
			[[ "$(<"${TEST_ROOT}/intake-cap")" -eq 7 ]] || exit 1
		done
		# An intake deadline must never extend the overall pass deadline.
		TBR_DEADLINE=$((SECONDS + 3))
		_tbr_run_stage holds unused || exit 1
		[[ "$(<"${TEST_ROOT}/intake-cap")" -eq 3 ]] || exit 1
		# Exercise the real scheduler with stages that spend their whole share.
		_tbr_run_stage() {
			local stage="$1" share=$((TBR_INTAKE_DEADLINE - SECONDS))
			[[ "$share" -gt 0 && "$TBR_INTAKE_DEADLINE" -le "$TBR_DEADLINE" ]] || return 2
			calls="${calls}${stage}:${share};"
			if [[ "$donate" -eq 0 ]]; then SECONDS="$TBR_INTAKE_DEADLINE"; fi
			[[ "$stage" == unclassified ]] || return 2
			return 0
		}
		TBR_DEADLINE=$((SECONDS + 22))
		_tbr_pending_discovery_stages || rc=$?
		[[ "$rc" -eq 1 && "$calls" == 'seed:7;holds:7;unclassified:8;' ]] || {
			printf 'FAIL intake shares rc=%s calls=%s\n' "$rc" "$calls" >&2
			exit 1
		}
		# Early completion donates time rather than holding it idle.
		donate=1 calls="" rc=0
		TBR_DEADLINE=$((SECONDS + 22))
		_tbr_pending_discovery_stages || rc=$?
		[[ "$rc" -eq 1 && "$calls" == 'seed:7;holds:11;unclassified:22;' ]] || {
			printf 'FAIL intake donation rc=%s calls=%s\n' "$rc" "$calls" >&2
			exit 1
		}
	); then
		return 1
	fi
	return 0
}

_supervisor_budget_progress_checks() {
	local issue=0 pass=0 out="" rc=0 stage=""
	# Match the command delivered to the supervisor, not just helper defaults.
	local profile='env BLOCKER_RECOVERY_BUDGET_SECONDS=300 BLOCKER_RECOVERY_STAGE_SECONDS=40 BLOCKER_RECOVERY_DISCOVERY_SECONDS=60 bash'
	rg -Fq "$profile" "${SCRIPT_DIR}/pulse-wrapper-cycle-supervisor.sh" || return 1
	TBR_ROOT="${TEST_ROOT}/supervisor-budget"
	export AIDEVOPS_BLOCKER_RECOVERY_DIR="$TBR_ROOT"
	_tbr_init_dirs || return 1
	date +%s >"${TBR_ROOT}/last_seed_epoch"
	for issue in {100..154}; do
		tbr_enqueue owner/repo "$issue" files_scope_excluded || return 1
	done
	# Reuse the virtual entry costs below with the real production queue loop.
	# Each pass must emit actionable evidence, and all reserved intakes finish
	# even with more than fifty queued entries, without repeating real sleeps.
	for pass in 1 2; do
		rc=0
		out=$(TBR_BUDGET_SECONDS=300 TBR_STAGE_SECONDS=40 TBR_DISCOVERY_SECONDS=60 \
			tbr_pending 2>"${TBR_ROOT}/err") || rc=$?
		[[ "$rc" -eq 0 ]] || { _budget_progress_fail "supervisor pass=${pass} rc=${rc}"; return 1; }
		jq -es 'any(.[]; .issue > 109 and .repo == "owner/repo")' <<<"$out" >/dev/null ||
			{ _budget_progress_fail "supervisor pass=${pass} emitted no actionable entry"; return 1; }
		for stage in seed holds unclassified; do
			[[ "$(<"${TBR_ROOT}/err")" == *"completed stage=${stage}"* ]] ||
				{ _budget_progress_fail "supervisor pass=${pass} intake=${stage} incomplete"; return 1; }
		done
	done
	return 0
}

# GH#40745: name the failing assertion and keep the helper's diagnostics.
_budget_progress_fail() {
	local reason="$1"
	printf 'FAIL budget progress: %s diagnostics=%s\n' "$reason" "$(cat "${TBR_ROOT}/err" 2>/dev/null)" >&2
	return 0
}

_default_budget_progress_checks() {
	local issue=0 rc=0 stage=""
	_intake_budget_checks || return 1
	# Reload defaults after removing the small budgets used by the real timeout
	# cases: these in-process passes must use the same values as a fresh CLI.
	unset BLOCKER_RECOVERY_BUDGET_SECONDS BLOCKER_RECOVERY_STAGE_SECONDS BLOCKER_RECOVERY_DISCOVERY_SECONDS
	# shellcheck source=../terminal-blocker-recovery-helper.sh
	source "${SCRIPT_DIR}/terminal-blocker-recovery-helper.sh"
	# Virtualise only stage I/O and elapsed entry costs; keep the real pending
	# queue, cursor, registration, reservation and intake scheduler. The bounded
	# intake cases still exercise real CLI timeouts against stalled gh fixtures.
	unset SECONDS
	SECONDS=0
	_tbr_pending_prefetch() { return 0; }
	_tbr_run_stage() {
		local stage="$1" action="$2" file="${3:-}" number=""
		[[ -n "$action" ]] || return 1
		case "$stage" in
		entry)
			number="${file##*--}"
			number="${number%.json}"
			if [[ "$number" -le 109 ]]; then
				if [[ "$number" -eq 100 ]]; then SECONDS=$((SECONDS + 9)); else SECONDS=$((SECONDS + 2)); fi
				rm -f "$file"
				return 1
			fi
			printf '{"repo":"owner/repo","issue":%s}\n' "$number"
			;;
		seed | holds | unclassified) printf 'blocker-recovery: completed stage=%s\n' "$stage" >&2 ;;
		*) return 1 ;;
		esac
		return 0
	}
	TBR_ROOT="${TEST_ROOT}/default-budget"
	export AIDEVOPS_BLOCKER_RECOVERY_DIR="$TBR_ROOT"
	_tbr_init_dirs || return 1
	date +%s >"${TBR_ROOT}/last_seed_epoch"
	for issue in {100..154}; do
		tbr_enqueue owner/repo "$issue" files_scope_excluded || return 1
	done
	# A legacy fixture must be retired even when it sorts beyond the budget.
	printf '{"repo":"zz-fixture/repo","issue":42}\n' >"${TBR_ROOT}/queue/zz-fixture--repo--42.json"
	printf '{}\n' >"${TBR_ROOT}/decisions/zz-fixture--repo--42.json"
	tbr_enqueue zz-fixture/repo 42 && return 1
	tbr_pending >"${TBR_ROOT}/first" 2>"${TBR_ROOT}/err" || rc=$?
	[[ "$rc" -eq 2 && -s "${TBR_ROOT}/pending_cursor" ]] || {
		printf 'FAIL default pending rc=%s diagnostics=%s\n' "$rc" "$(<"${TBR_ROOT}/err")" >&2
		return 1
	}
	for stage in seed holds unclassified; do
		[[ "$(<"${TBR_ROOT}/err")" == *"completed stage=${stage}"* ]] || {
			printf 'FAIL default intake=%s diagnostics=%s\n' "$stage" "$(<"${TBR_ROOT}/err")" >&2
			return 1
		}
	done
	# A simulated nine-second entry must advance the real queue cursor.
	[[ ! -f "${TBR_ROOT}/queue/owner--repo--100.json" ]] ||
		{ _budget_progress_fail "nine-second entry 100 still queued"; return 1; }
	[[ ! -f "${TBR_ROOT}/queue/zz-fixture--repo--42.json" && ! -f "${TBR_ROOT}/decisions/zz-fixture--repo--42.json" ]] ||
		{ _budget_progress_fail "legacy fixture not retired"; return 1; }
	rc=0
	tbr_pending >"${TBR_ROOT}/second" 2>"${TBR_ROOT}/err" || rc=$?
	[[ "$rc" -eq 0 || "$rc" -eq 2 ]] || { _budget_progress_fail "second default pass rc=${rc}"; return 1; }
	jq -es 'any(.[]; .issue > 109 and .repo == "owner/repo")' "${TBR_ROOT}/first" "${TBR_ROOT}/second" >/dev/null ||
		{ _budget_progress_fail "default passes emitted no actionable entry"; return 1; }
	# Missing registry preserves queued evidence instead of treating it as stale.
	TBR_REPOS_JSON="${TEST_ROOT}/missing-registry.json"
	rc=0
	_tbr_check_entry "${TBR_ROOT}/queue/owner--repo--111.json" >/dev/null || rc=$?
	[[ "$rc" -eq 2 && -f "${TBR_ROOT}/queue/owner--repo--111.json" ]] ||
		{ _budget_progress_fail "missing registry rc=${rc} dropped queued entry 111"; return 1; }
	# The supervisor profile must not change the helper's non-supervisor defaults.
	[[ "$TBR_BUDGET_SECONDS" -eq 45 && "$TBR_STAGE_SECONDS" -eq 8 ]] ||
		{ _budget_progress_fail "defaults budget=${TBR_BUDGET_SECONDS} stage=${TBR_STAGE_SECONDS}"; return 1; }
	TBR_REPOS_JSON="$REPOS_JSON"
	_supervisor_budget_progress_checks || return 1
	return 0
}

test_fleet_capability_hold() {
	local status=0
	if ! (
		local brief='{"title":"Check tools","body":"### Files Scope\n- tool.sh"}'
		local revision="" fingerprint="" comments="" changed="" ready=1 updates=0
		revision=$(terminal_blocker_task_revision "$brief" owner/repo 42 "$TEST_ROOT" runner_capability_unmet)
		fingerprint=$(_terminal_blocker_hash 'v2:runner_capability_unmet')
		comments=$(jq -nc --arg r "$revision" --arg f "$fingerprint" '
			["alpha","beta"] | to_entries | map({id:(.key+1),author:.value,author_association:"MEMBER",
			created_at:"2026-10-27T10:00:00Z",body:("CLAIM_RELEASED reason=blocked runner="+.value+" ts=now\n<!-- aidevops:terminal-blocker-observation revision="+$r+" blocker="+$f+" -->")})')
		_terminal_blocker_fleet_ready() { return "$ready"; }
		_terminal_blocker_fleet_dashboard() { printf '99\n'; return 0; }
		terminal_blocker_fetch_trusted_comments() { printf '[]\n'; return 0; }
		gh() { return 1; }
		_terminal_blocker_fleet_update() { updates=$((updates + 1)); return 0; }
		terminal_blocker_fleet_hold_active "$comments" "$brief" owner/repo 42 "$TEST_ROOT" >/dev/null || exit 1
		[[ "$updates" -eq 1 ]] || exit 1
		# Same author twice, spoofed runner field, outsider and old revision do not hold.
		changed=$(jq -c '.[1].author="alpha" | .[1].body=.[0].body' <<<"$comments")
		terminal_blocker_fleet_hold_active "$changed" "$brief" owner/repo 42 "$TEST_ROOT" >/dev/null && exit 1
		changed=$(jq -c '.[1].author="mallory"' <<<"$comments")
		terminal_blocker_fleet_hold_active "$changed" "$brief" owner/repo 42 "$TEST_ROOT" >/dev/null && exit 1
		changed=$(jq -c '.[1].author_association="CONTRIBUTOR"' <<<"$comments")
		terminal_blocker_fleet_hold_active "$changed" "$brief" owner/repo 42 "$TEST_ROOT" >/dev/null && exit 1
		terminal_blocker_fleet_hold_active "$comments" '{"title":"Changed","body":"new brief"}' owner/repo 42 "$TEST_ROOT" >/dev/null && exit 1
		ready=0
		terminal_blocker_fleet_hold_active "$comments" "$brief" owner/repo 42 "$TEST_ROOT" >/dev/null && exit 1
		[[ "$updates" -eq 2 ]] || exit 1
		# A receipt wakes only its exact observed checkpoint; a new failure,
		# even in the same second, must be probed again.
		local checkpoint="" receipt=""
		checkpoint=$(_terminal_blocker_hash "${revision}:$(_terminal_blocker_fleet_observations "$comments" "$revision" "$fingerprint")")
		receipt=$(jq -nc --arg key "$checkpoint" '{id:123,body:("Ready checkpoints: "+$key)}')
		_terminal_blocker_fleet_existing() { printf '%s\n' "$receipt"; return 0; }
		ready=1
		terminal_blocker_fleet_hold_active "$comments" "$brief" owner/repo 42 "$TEST_ROOT" >/dev/null && exit 1
		changed=$(jq -c '.[1].id=3' <<<"$comments")
		terminal_blocker_fleet_hold_active "$changed" "$brief" owner/repo 42 "$TEST_ROOT" >/dev/null || exit 1
		[[ "$updates" -eq 3 ]] || exit 1
		# GH#36417: a failure after the hold formed falsifies readiness. Only an
		# OWNER/MEMBER retry posted after it, or a brief revision, wakes the hold.
		local falsified="" retried=""
		ready=0
		falsified=$(jq -c '. + [(.[0] | .id=4 | .created_at="2026-10-27T11:00:00Z")]' <<<"$comments")
		terminal_blocker_fleet_hold_active "$falsified" "$brief" owner/repo 42 "$TEST_ROOT" | rg -q 'probe=falsified' || exit 1
		retried=$(jq -c '. + [{id:5,author:"owner",author_association:"OWNER",created_at:"2026-10-27T12:00:00Z",body:"terminal-blocker-circuit:retry"}]' <<<"$falsified")
		terminal_blocker_fleet_hold_active "$retried" "$brief" owner/repo 42 "$TEST_ROOT" >/dev/null && exit 1
		retried=$(jq -c '.[-1].author_association="COLLABORATOR"' <<<"$retried")
		terminal_blocker_fleet_hold_active "$retried" "$brief" owner/repo 42 "$TEST_ROOT" >/dev/null || exit 1
		terminal_blocker_fleet_hold_active "$falsified" '{"title":"Changed","body":"requires-secrets: TOKEN"}' owner/repo 42 "$TEST_ROOT" >/dev/null && exit 1
		[[ "$updates" -eq 3 ]] || exit 1
		exit 0
	); then status=1; fi
	print_result "fleet hold requires distinct authenticated runners and a current revision; readiness wakes it until a post-hold failure falsifies it" "$status"
	return 0
}

test_fleet_escalation_upsert() {
	local status=0
	if ! (
		local existing='{}' calls="${TEST_ROOT}/fleet-calls" captured_body="" fingerprint=""
		local fixture_comments='[]' reconciled=""
		fingerprint=$(_terminal_blocker_hash 'v2:runner_capability_unmet')
		gh() {
			local endpoint="$2" method="$4" payload="${6:-}"
			printf '%s --method %s\n' "$endpoint" "$method" >>"$calls"
			captured_body="${payload#body=}"
			if [[ "$method" == PATCH ]]; then
				fixture_comments=$(jq -c --arg body "$captured_body" 'map(if .id == 123 then .body=$body else . end)' <<<"$fixture_comments")
			elif [[ "$method" == DELETE ]]; then
				fixture_comments=$(jq -c 'map(select(.id != 124))' <<<"$fixture_comments")
			fi
			return 0
		}
		_terminal_blocker_fleet_update owner/repo 99 "$fingerprint" 42 held "$existing" || exit 1
		[[ "$captured_body" == *'Held issues: 42'* && "$captured_body" == *'approve <worktree>'* ]] || exit 1
		existing=$(jq -nc --arg body "$captured_body" '{id:123,body:$body}')
		_terminal_blocker_fleet_update owner/repo 99 "$fingerprint" 43 held "$existing" || exit 1
		[[ "$captured_body" == *'Held issues: 42,43'* ]] || exit 1
		existing=$(jq -nc --arg body "$captured_body" '{id:123,body:$body}')
		_terminal_blocker_fleet_update owner/repo 99 "$fingerprint" 43 held "$existing" || exit 1
		[[ "$(wc -l <"$calls" | tr -d ' ')" -eq 2 ]] || exit 1
		rg -q 'comments/123 --method PATCH' "$calls" || exit 1
		# Two simultaneous creators converge without losing either issue list
		# or exact-checkpoint readiness evidence.
		fixture_comments=$(jq -nc --arg marker "<!-- ${_TBC_FLEET_MARKER}${fingerprint} -->" '
			[{id:123,author_association:"MEMBER",body:($marker+"\nHeld issues: 42\nReady checkpoints: aaaaaaaaaaaaaaaaaaaaaaaa")},
			 {id:124,author_association:"MEMBER",body:($marker+"\nHeld issues: 43\nReady checkpoints: bbbbbbbbbbbbbbbbbbbbbbbb")}]')
		terminal_blocker_fetch_trusted_comments() { printf '%s\n' "$fixture_comments"; return 0; }
		reconciled=$(_terminal_blocker_fleet_existing owner/repo 99 "$fingerprint") || exit 1
		[[ "$reconciled" == *'Held issues: 42,43'* && "$reconciled" == *'aaaaaaaaaaaaaaaaaaaaaaaa,bbbbbbbbbbbbbbbbbbbbbbbb'* ]] || exit 1
		rg -q 'comments/124 --method DELETE' "$calls" || exit 1
		exit 0
	); then status=1; fi
	print_result "fleet escalation creates once, edits the held issue list and skips unchanged writes" "$status"
	return 0
}

test_capability_checkpoint_attention() {
	local status=0
	if ! (
		# shellcheck source=../pr-checkpoint-continuation-helper.sh
		source "${SCRIPT_DIR}/pr-checkpoint-continuation-helper.sh"
		local attention_body="" fixture_reason="runner_capability_unmet"
		# GH#35932: production `gh api --paginate --slurp` returns an array of
		# pages; a flat fixture hid a capability check that never matched.
		_pcc_issue_comments() {
			jq -nc --arg reason "$fixture_reason" '[[{id:10,body:("Terminal blocker: reason="+$reason+" owner=runner-recovery")}]]'
			return 0
		}
		_pr_checkpoint_trusted_logins() { printf '["runner"]\n'; return 0; }
		_pcc_blocked_release_evidence() { printf '10\tattempt:x\tfalse\t-\n'; return 0; }
		gh() {
			local kind="$1" endpoint="${2:-}" payload="${6:-}"
			if [[ "$kind" == pr ]]; then
				printf '{"state":"OPEN","isDraft":true,"headRefOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","author":{"login":"runner"}}\n'
			elif [[ "$kind" == api && "$endpoint" == */comments ]]; then
				attention_body="${payload#body=}"
			else return 1; fi
			return 0
		}
		_pcc_blocked_attention owner/repo 42 100 >/dev/null || exit 1
		[[ "$attention_body" == *'No brief change'* && "$attention_body" == *'approve <worktree>'* &&
			"$attention_body" != *'Next action for the brief owner'* && "$attention_body" != *'approval-template'* ]] || exit 1
		fixture_reason=files_scope_excluded
		_pcc_blocked_attention owner/repo 42 100 >/dev/null || exit 1
		[[ "$attention_body" == *'approval-template'* ]] || exit 1
		exit 0
	); then status=1; fi
	print_result "capability checkpoint attention names runner remediation, not a brief revision" "$status"
	return 0
}

test_recovery_graphql_fallback() {
	local status=0
	if ! (
		# shellcheck source=../terminal-blocker-recovery-helper.sh
		source "${SCRIPT_DIR}/terminal-blocker-recovery-helper.sh"
		local api_mode=rest graphql_reply='' result='' rc=0 valid_comments='' id=''
		local calls="${TEST_ROOT}/fallback-calls" entry="${TEST_ROOT}/fallback-entry.json"
		gh() {
			local kind="$1" endpoint="${2:-}"
			printf '%s\n' "$*" >>"$calls"
			[[ "$kind" == api ]] || return 1
			if [[ "$api_mode" == rest ]]; then
				[[ "$endpoint" != graphql ]] || return 1
				printf '[[{"id":7,"user":{"login":"runner"},"author_association":"NONE","body":"hold","created_at":"2026-10-30T01:00:00Z"}]]\n'
			elif [[ "$api_mode" == failed || "$endpoint" != graphql ]]; then
				return 1
			else
				printf '%s\n' "$graphql_reply"
			fi
			return 0
		}
		result=$(terminal_blocker_fetch_trusted_comments 42 owner/repo runner) || exit 1
		[[ "$(jq -r '.[0].id' <<<"$result")" == 7 ]] || exit 1
		! rg -q graphql "$calls" || exit 1
		api_mode=graphql
		# Two pages include same-second IDs, an untrusted comment and this
		# runner's own NONE comment. REST-shaped trust filtering stays intact.
		graphql_reply=$(jq -nc '[
			{data:{repository:{issue:{comments:{nodes:[
				{fullDatabaseId:"8",author:{login:"owner"},authorAssociation:"OWNER",body:"retry",createdAt:"2026-10-30T01:00:00Z"},
				{fullDatabaseId:"9",author:{login:"outsider"},authorAssociation:"NONE",body:"spoof",createdAt:"2026-10-30T01:00:00Z"}],
				pageInfo:{hasNextPage:true,endCursor:"next"}}}}}},
			{data:{repository:{issue:{comments:{nodes:[
				{fullDatabaseId:"10",author:{login:"runner"},authorAssociation:"NONE",body:"hold",createdAt:"2026-10-30T01:00:00Z"}],
				pageInfo:{hasNextPage:false,endCursor:null}}}}}}]')
		result=$(terminal_blocker_fetch_trusted_comments 42 owner/repo runner) || exit 1
		[[ "$(jq -c 'map(.id)' <<<"$result")" == '[8,10]' ]] || exit 1
		[[ "$(jq -r '.[1].created_at' <<<"$result")" == '2026-10-30T01:00:00Z' ]] || exit 1
		rg -q -- '--paginate --slurp.*endCursor' "$calls" || exit 1
		rg -q -- 'nodes\{fullDatabaseId ' "$calls" || exit 1
		valid_comments="$graphql_reply"
		for id in '"9007199254740991"' 9007199254740991; do
			graphql_reply=$(printf '%s' "$valid_comments" | jq -c --argjson id "$id" '.[-1].data.repository.issue.comments.nodes[0].fullDatabaseId=$id')
			result=$(terminal_blocker_fetch_comments owner/repo 42) || exit 1
			[[ "$(printf '%s' "$result" | jq -r '.[-1].id')" == 9007199254740991 ]] || exit 1
		done
		# Invalid IDs on a later page invalidate all evidence, not just that node.
		for id in null true '{}' '[]' '"bad"' '""' 0 -1 1.5 '"1.5"' '"1e2"' '"9007199254740992"' 9007199254740992 '"90071992547409910"'; do
			graphql_reply=$(printf '%s' "$valid_comments" | jq -c --argjson id "$id" '.[-1].data.repository.issue.comments.nodes[0].fullDatabaseId=$id')
			result=$(terminal_blocker_fetch_comments owner/repo 42) && exit 1
			[[ -z "$result" ]] || exit 1
		done
		graphql_reply=$(printf '%s' "$valid_comments" | jq -c 'del(.[-1].data.repository.issue.comments.nodes[0].fullDatabaseId)')
		result=$(terminal_blocker_fetch_comments owner/repo 42) && exit 1
		[[ -z "$result" ]] || exit 1
		graphql_reply="$valid_comments"
		# Truncated, null and partial-error responses are not empty evidence.
		graphql_reply=$(jq -c '.[-1].data.repository.issue.comments.pageInfo.hasNextPage=true' <<<"$graphql_reply")
		terminal_blocker_fetch_comments owner/repo 42 >/dev/null && exit 1
		graphql_reply='[{"data":{"repository":{"issue":null}}}]'
		terminal_blocker_fetch_comments owner/repo 42 >/dev/null && exit 1
		graphql_reply='[{"errors":[{"message":"unavailable"}],"data":{"repository":{"issue":{"comments":{"nodes":[],"pageInfo":{"hasNextPage":false}}}}}}]'
		terminal_blocker_fetch_comments owner/repo 42 >/dev/null && exit 1
		graphql_reply='{"data":{"repository":{"issue":{"number":42,"title":"Brief","body":"scope","state":"OPEN","updatedAt":"now","labels":{"nodes":[{"name":"status:blocked"}],"pageInfo":{"hasNextPage":false}}}}}}'
		result=$(terminal_blocker_fetch_issue owner/repo 42) || exit 1
		jq -e '.state == "open" and .updated_at == "now" and .labels[0].name == "status:blocked"' <<<"$result" >/dev/null || exit 1
		graphql_reply=$(jq -c '.data.repository.issue.labels.pageInfo.hasNextPage=true' <<<"$graphql_reply")
		terminal_blocker_fetch_issue owner/repo 42 >/dev/null && exit 1
		graphql_reply='[{"data":{"search":{"nodes":[{"number":42}],"pageInfo":{"hasNextPage":false}}}}]'
		[[ "$(_tbr_seed_candidates owner/repo)" == 42 ]] || exit 1
		graphql_reply='[{"data":{"search":{"nodes":[],"pageInfo":{"hasNextPage":false}}}}]'
		[[ -z "$(_tbr_seed_candidates owner/repo)" ]] || exit 1
		unset WORKER_GITHUB_LOGIN AIDEVOPS_WORKER_GITHUB_LOGIN
		graphql_reply=runner
		[[ "$(_tbr_self_login)" == runner ]] || exit 1
		api_mode=failed
		_tbr_self_login >/dev/null && exit 1
		terminal_blocker_fetch_trusted_comments 42 owner/repo runner >/dev/null && exit 1
		terminal_blocker_search_issues 'repo:owner/repo is:issue' >/dev/null && exit 1
		printf '{"repo":"owner/repo","issue":42,"reason":"unknown"}\n' >"$entry"
		_tbr_check_entry "$entry" rearm >/dev/null 2>&1 || rc=$?
		[[ "$rc" -eq 2 && -f "$entry" ]] || exit 1
		exit 0
	); then status=1; fi
	print_result "recovery falls back to paginated GraphQL without weakening trust or retiring incomplete evidence" "$status"
	return 0
}

# GH#36114 fixtures. Emulate `gh api --paginate --jq` by applying the caller's
# production filter to every fixture page (incomplete_results included).
_discovery_search_pages() {
	local filter="" prev="" arg="" page=""
	for arg in "$@"; do
		[[ "$prev" != --jq ]] || filter="$arg"
		prev="$arg"
	done
	[[ -n "$filter" ]] || return 1
	for page in "${TB_DISCOVERY_FIXTURE}"/search-page-*.json; do
		[[ -f "$page" ]] || continue
		jq -r "$filter" "$page" 2>/dev/null || return 1
	done
	return 0
}

_discovery_gh() {
	local args="$*" path="${2:-}" file="" key=""
	printf '%s\n' "$args" >>"${TB_DISCOVERY_FIXTURE}/requests"
	case "$args" in
	"api -X GET search/issues --paginate "*)
		[[ "$args" == *"-f per_page=100"* ]] || return 1
		_discovery_search_pages "$@"
		return $?
		;;
	"api repos/owner/repo") printf '{"permissions":{"push":true},"default_branch":"main"}\n' ;;
	"api -X GET repos/owner/repo/commits"*) printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n' ;;
	"api -X GET repos/owner/repo/contents/.aidevops.json"*) printf 'HTTP 404\n' >&2; return 1 ;;
	# t19065: no policy means the conventional document is absent too.
	"api -X GET repos/owner/repo/contents/.agents/recovery-policy.md"*) printf 'HTTP 404\n' >&2; return 1 ;;
	"api repos/"*"/comments --method GET -f per_page=100 --paginate --slurp")
		[[ "$path" =~ ^repos/([^/]+)/([^/]+)/issues/([0-9]+)/comments ]] || return 1
		key="${BASH_REMATCH[1]}--${BASH_REMATCH[2]}--${BASH_REMATCH[3]}"
		file="${TB_DISCOVERY_FIXTURE}/comments-${key}.json"
		printf '%s\n' "$key" >>"${TB_DISCOVERY_FIXTURE}/comment-reads"
		[[ ! -f "${file%.json}.slow" ]] || sleep 5
		[[ -f "$file" ]] || return 1
		jq -c . "$file"
		;;
	"api repos/owner/repo/issues/42") jq -c . "${TB_DISCOVERY_FIXTURE}/issue-42.json" ;;
	*) return 1 ;;
	esac
	return 0
}

# Page fixture; each ref is "owner/repo number updated_at".
_discovery_page() {
	local page="$1" incomplete="$2"
	shift 2
	printf '%s\n' "$@" | jq -Rn --argjson incomplete "$incomplete" '
		{incomplete_results: $incomplete, items: [inputs | split(" ") |
			{repository_url: ("https://ghe.invalid/api/v3/repos/" + .[0]), number: (.[1] | tonumber), updated_at: .[2]}]}' \
		>"${TB_DISCOVERY_FIXTURE}/search-page-${page}.json"
	return 0
}

_discovery_comments() {
	local key="$1" login="$2" association="$3" body="$4"
	jq -nc --arg login "$login" --arg association "$association" --arg body "$body" \
		'[[{id:10,user:{login:$login},author_association:$association,created_at:"2026-10-30T00:00:00Z",body:$body}]]' \
		>"${TB_DISCOVERY_FIXTURE}/comments-${key}.json"
	return 0
}

# Interrupted discovery keeps its cursor and window; the next real CLI pass
# resumes after the stalled candidate and completes.
_discovery_timeout_checks() {
	local observation="$1" rc=0
	TBR_ROOT="${TEST_ROOT}/discovery-timeout"
	TBR_REPOS_JSON="${TEST_ROOT}/discovery-repos.json"
	export AIDEVOPS_BLOCKER_RECOVERY_DIR="$TBR_ROOT" REPOS_JSON="$TBR_REPOS_JSON"
	export BLOCKER_RECOVERY_BUDGET_SECONDS=6 BLOCKER_RECOVERY_STAGE_SECONDS=2
	_tbr_init_dirs || return 1
	rm -f "${TB_DISCOVERY_FIXTURE}"/search-page-*.json
	_discovery_page 1 false 'owner/repo 50 2026-10-30T01:00:00Z' 'owner/repo 51 2026-10-30T01:00:00Z'
	_discovery_comments owner--repo--50 other-runner MEMBER "$observation"
	_discovery_comments owner--repo--51 other-runner MEMBER "$observation"
	: >"${TB_DISCOVERY_FIXTURE}/comments-owner--repo--50.slow"
	export -f gh _discovery_gh _discovery_search_pages
	bash "${SCRIPT_DIR}/terminal-blocker-recovery-helper.sh" discover 2>/dev/null || rc=$?
	[[ "$rc" -eq 2 && "$(cut -f2 "${TBR_ROOT}/discovery_cursor")" == 50 ]] || return 1
	[[ ! -f "${TBR_ROOT}/last_discovery_epoch" && ! -f "${TBR_ROOT}/queue/owner--repo--51.json" ]] || return 1
	rm -f "${TB_DISCOVERY_FIXTURE}/comments-owner--repo--50.slow"
	: >"${TB_DISCOVERY_FIXTURE}/comment-reads"
	bash "${SCRIPT_DIR}/terminal-blocker-recovery-helper.sh" discover 2>/dev/null || return 1
	[[ "$(head -1 "${TB_DISCOVERY_FIXTURE}/comment-reads")" == owner--repo--51 ]] || return 1
	[[ -s "${TBR_ROOT}/last_discovery_epoch" && ! -f "${TBR_ROOT}/discovery_cursor" ]] || return 1
	[[ -f "${TBR_ROOT}/queue/owner--repo--50.json" && -f "${TBR_ROOT}/queue/owner--repo--51.json" ]] || return 1
	return 0
}

test_owner_scoped_discovery() {
	local status=0
	if ! (
		# shellcheck source=../terminal-blocker-recovery-helper.sh
		source "${SCRIPT_DIR}/terminal-blocker-recovery-helper.sh"
		TBR_ROOT="${TEST_ROOT}/discovery"
		TBR_REPOS_JSON="${TEST_ROOT}/discovery-repos.json"
		export TB_DISCOVERY_FIXTURE="${TEST_ROOT}/discovery-fixture" TERMINAL_BLOCKER_SELF_LOGIN=runner-one
		mkdir -p "$TB_DISCOVERY_FIXTURE" || exit 1
		# Load shared runtime functions before installing write stubs.
		_tbr_start_budget || exit 1
		_tbr_init_dirs || exit 1
		jq -nc '{initialized_repos:[{slug:"owner/repo",pulse:true},{slug:"other/repo2",pulse:true},
			{slug:"owner/local",pulse:true,local_only:true},{slug:"third/quiet",pulse:false}]}' >"$TBR_REPOS_JSON"
		local issue_json='{"state":"open","title":"Fix helper","body":"original","labels":[{"name":"status:blocked"}]}'
		local revision="" fingerprint="" observation="" rc=0 projected=0 receipts=0
		revision=$(terminal_blocker_task_revision "$issue_json" owner/repo 42 "$TEST_ROOT" permission_required) || exit 1
		fingerprint=$(_terminal_blocker_hash v2:permission_required)
		observation="Terminal blocker: reason=permission_required owner=maintainer
<!-- ${_TBC_OBSERVATION_MARKER} revision=${revision} blocker=${fingerprint} -->"
		# Another trusted runner's observation is eligible; an untrusted author's is not.
		_discovery_comments owner--repo--42 other-runner MEMBER "$observation"
		_discovery_comments owner--repo--43 outsider NONE "$observation"
		_discovery_comments other--repo2--7 maintainer OWNER "$observation"
		_discovery_page 1 false 'owner/repo 42 2026-10-30T01:00:00Z' 'owner/repo 43 2026-10-30T01:00:00Z' \
			'owner/repo 44 2026-10-30T01:00:00Z'
		_discovery_page 2 false 'Other/Repo2 7 2026-10-30T01:00:00Z' 'owner/local 9 2026-10-30T01:00:00Z' \
			'stranger/repo 5 2026-10-30T01:00:00Z'
		gh() { _discovery_gh "$@"; return $?; }
		_tbr_policy_enabled() { return 1; }
		# Every page is read; the REST path no longer stops at the first page.
		[[ "$(terminal_blocker_search_issues q | wc -l | tr -d ' ')" == 6 ]] || exit 1
		tbr_enqueue owner/repo 44 permission_required || exit 1
		: >"${TB_DISCOVERY_FIXTURE}/requests"
		tbr_discover 2>/dev/null || exit 1
		# Only another runner observed it: public evidence only (excerpt
		# gating is covered in test-recovery-policy.sh).
		[[ "$(jq -r '.reason + " " + .intake' "${TBR_ROOT}/queue/owner--repo--42.json")" == "permission_required remote_observation" ]] || exit 1
		[[ -f "${TBR_ROOT}/queue/other--repo2--7.json" && ! -f "${TBR_ROOT}/queue/owner--repo--43.json" ]] || exit 1
		[[ ! -f "${TBR_ROOT}/queue/owner--local--9.json" && ! -f "${TBR_ROOT}/queue/stranger--repo--5.json" ]] || exit 1
		# Queued and unregistered refs are never read.
		[[ "$(sort "${TB_DISCOVERY_FIXTURE}/comment-reads" | tr '\n' ' ')" == 'other--repo2--7 owner--repo--42 owner--repo--43 ' ]] || exit 1
		[[ -s "${TBR_ROOT}/last_discovery_epoch" && ! -f "${TBR_ROOT}/discovery_cursor" ]] || exit 1
		# One owner-scoped search for both pulse owners, no window on backfill.
		[[ "$(rg -c 'search/issues' "${TB_DISCOVERY_FIXTURE}/requests")" == 1 ]] || exit 1
		rg -q -F 'in:comments user:other user:owner -f per_page=100' "${TB_DISCOVERY_FIXTURE}/requests" || exit 1
		! rg -q -e 'user:third' -e 'updated:' "${TB_DISCOVERY_FIXTURE}/requests" || exit 1
		# Unchanged evaluated issues are not re-read or re-queued after the queue
		# retires them; an updated one is evaluated again inside the window.
		rm -f "${TBR_ROOT}/queue/owner--repo--42.json"
		: >"${TB_DISCOVERY_FIXTURE}/comment-reads"
		: >"${TB_DISCOVERY_FIXTURE}/requests"
		_discovery_page 1 false 'owner/repo 42 2026-10-30T01:00:00Z' 'owner/repo 43 2026-10-30T03:00:00Z' \
			'owner/repo 44 2026-10-30T01:00:00Z'
		tbr_discover 2>/dev/null || exit 1
		[[ "$(<"${TB_DISCOVERY_FIXTURE}/comment-reads")" == owner--repo--43 && ! -f "${TBR_ROOT}/queue/owner--repo--42.json" ]] || exit 1
		rg -q -F 'in:comments updated:>=' "${TB_DISCOVERY_FIXTURE}/requests" || exit 1
		# incomplete_results is a failed read: no GraphQL answer means incomplete,
		# and the window does not advance.
		printf '1000\n' >"${TBR_ROOT}/last_discovery_epoch"
		_discovery_page 2 true 'Other/Repo2 7 2026-10-30T01:00:00Z'
		terminal_blocker_search_issues q >/dev/null && exit 1
		tbr_discover 2>/dev/null || rc=$?
		[[ "$rc" -eq 2 && "$(<"${TBR_ROOT}/last_discovery_epoch")" == 1000 ]] || exit 1
		# rearm: discovery queues a hold no runner had queued, and the queue pass
		# applies its later trusted retry in the same run.
		TBR_ROOT="${TEST_ROOT}/discovery-rearm"
		_tbr_init_dirs || exit 1
		rm -f "${TB_DISCOVERY_FIXTURE}"/search-page-*.json
		_discovery_page 1 false 'owner/repo 42 2026-10-30T02:00:00Z'
		jq -c '.[0] += [{id:11,user:{login:"maintainer"},author_association:"OWNER",created_at:"2026-10-30T01:30:00Z",body:"terminal-blocker-circuit:retry"}]' \
			"${TB_DISCOVERY_FIXTURE}/comments-owner--repo--42.json" >"${TB_DISCOVERY_FIXTURE}/retry.json" || exit 1
		mv -f "${TB_DISCOVERY_FIXTURE}/retry.json" "${TB_DISCOVERY_FIXTURE}/comments-owner--repo--42.json" || exit 1
		jq -c '. + {updated_at:"2026-10-30T02:00:00Z"}' <<<"$issue_json" >"${TB_DISCOVERY_FIXTURE}/issue-42.json" || exit 1
		_tbr_run_stage() { shift; "$@"; return $?; }
		tbr_seed() { exit 1; }
		_tbr_decision_active() { exit 1; }
		terminal_blocker_fetch_trusted_comments() { jq -c flatten "${TB_DISCOVERY_FIXTURE}/comments-owner--repo--42.json"; return 0; }
		set_issue_status() { projected=$((projected + 1)); return 0; }
		_tbr_post_rearm_receipt() { receipts=$((receipts + 1)); return 0; }
		tbr_main rearm >"${TBR_ROOT}/out" 2>/dev/null || exit 1
		[[ "$projected" -eq 1 && "$receipts" -eq 1 && ! -f "${TBR_ROOT}/queue/owner--repo--42.json" ]] || exit 1
		[[ -s "${TBR_ROOT}/last_discovery_epoch" && -f "${TBR_ROOT}/discovered/owner--repo--42" ]] || exit 1
		# CLI subprocesses re-source the helper; in-process stubs do not leak.
		_discovery_timeout_checks "$observation" || exit 1
		exit 0
	); then status=1; fi
	print_result "owner-scoped discovery paginates, queues unqueued trusted holds once, resumes interrupted passes, and lets rearm apply retries" "$status"
	return 0
}

# GH#37978 fixtures: one listing page from "number|updatedAt|labels|blockers"
# specs (comma-separated label names and blocker states).
_unclassified_listing_page() {
	printf '%s\n' "$@" | jq -Rn '[inputs | split("|") |
		{number: (.[0] | tonumber), updatedAt: .[1],
		 labels: {nodes: (.[2] | split(",") | map({name: .})), pageInfo: {hasNextPage: false}},
		 blockedBy: {nodes: (.[3] | split(",") | map(select(length > 0) | {state: .})), pageInfo: {hasNextPage: false}}}] |
		[{data: {repository: {issues: {nodes: ., pageInfo: {hasNextPage: false, endCursor: null}}}}}]' \
		>"${TB_UNCLASSIFIED_FIXTURE}/listing.json"
	return 0
}

_unclassified_issue() {
	local issue="$1" state="$2" updated="$3" labels="$4"
	jq -nc --arg state "$state" --arg updated "$updated" --arg labels "$labels" \
		'{state:$state, title:"Held task", body:"", updated_at:$updated,
		  labels:($labels | split(",") | map(select(length > 0) | {name: .}))}' \
		>"${TB_UNCLASSIFIED_FIXTURE}/issue-${issue}.json"
	return 0
}

_unclassified_gh() {
	local args="$*" path="${2:-}" issue=""
	printf '%s\n' "$args" >>"${TB_UNCLASSIFIED_FIXTURE}/requests"
	case "$args" in
	"api graphql --paginate --slurp -f owner=owner -f name=repo -f label=status:blocked "*)
		[[ ! -f "${TB_UNCLASSIFIED_FIXTURE}/listing.fail" ]] || return 1
		jq -c . "${TB_UNCLASSIFIED_FIXTURE}/listing.json"
		;;
	"api repos/owner/repo/issues/"*"/comments --method GET -f per_page=100 --paginate --slurp")
		[[ "$path" =~ /issues/([0-9]+)/comments ]] || return 1
		issue="${BASH_REMATCH[1]}"
		if [[ -f "${TB_UNCLASSIFIED_FIXTURE}/comments-${issue}.json" ]]; then
			jq -c . "${TB_UNCLASSIFIED_FIXTURE}/comments-${issue}.json"
		else
			printf '[[]]\n'
		fi
		;;
	"api repos/owner/repo/issues/"*)
		issue="${path##*/}"
		[[ -f "${TB_UNCLASSIFIED_FIXTURE}/issue-${issue}.json" ]] || return 1
		jq -c . "${TB_UNCLASSIFIED_FIXTURE}/issue-${issue}.json"
		;;
	*) return 1 ;;
	esac
	return 0
}

test_unclassified_hold_intake() {
	local status=0
	if ! (
		# shellcheck source=../terminal-blocker-recovery-helper.sh
		source "${SCRIPT_DIR}/terminal-blocker-recovery-helper.sh"
		TBR_ROOT="${TEST_ROOT}/unclassified"
		TBR_REPOS_JSON="${TEST_ROOT}/unclassified-repos.json"
		TBR_UNCLASSIFIED_MAX=2
		export TB_UNCLASSIFIED_FIXTURE="${TEST_ROOT}/unclassified-fixture" TERMINAL_BLOCKER_SELF_LOGIN=runner-one
		mkdir -p "$TB_UNCLASSIFIED_FIXTURE" || exit 1
		_tbr_start_budget || exit 1
		_tbr_init_dirs || exit 1
		jq -nc '{initialized_repos:[{slug:"owner/repo",pulse:true}]}' >"$TBR_REPOS_JSON"
		local old="2026-01-01T00:00:00Z" recent="" issue="" out="" rc=0 writes=0
		recent=$(date -u +%Y-%m-%dT%H:%M:%SZ)
		# 60/66/67 qualify; 61 has an open native blocker, 62 another hold
		# label, 63 a terminal-blocker comment, 64 a recent update, 65 an open
		# text dependency.
		_unclassified_listing_page "60|${old}|status:blocked|CLOSED" "61|${old}|status:blocked|OPEN" \
			"62|${old}|status:blocked,hold-for-review|" "63|${old}|status:blocked|" \
			"64|${recent}|status:blocked|" "65|${old}|status:blocked|" \
			"66|${old}|status:blocked|" "67|${old}|status:blocked,enhancement|"
		for issue in 60 61 62 63 64 65 66 67; do
			_unclassified_issue "$issue" open "$old" status:blocked
		done
		jq -nc '[[{id:10,user:{login:"outsider"},author_association:"NONE",created_at:"2026-01-01T00:00:00Z",
			body:"Terminal blocker: reason=input_required owner=maintainer"}]]' >"${TB_UNCLASSIFIED_FIXTURE}/comments-63.json"
		gh() { _unclassified_gh "$@"; return $?; }
		_tbr_dependency_unresolved() { [[ "$2" == 65 ]]; return $?; }
		# The pending pass runs stages in-process; seed is out of scope here.
		_tbr_run_stage() { shift; "$@"; return $?; }
		tbr_seed() { return 0; }
		tbr_discover() { return 0; }
		tbr_discover_holds() { return 0; }
		# Regression guard: no issue write from the stage or the queue pass.
		set_issue_status() { writes=$((writes + 1)); return 0; }
		_tbr_post_rearm_receipt() { writes=$((writes + 1)); return 0; }
		# Unknown intake values still coerce to local; existing ones survive.
		tbr_enqueue owner/repo 90 unknown bogus || exit 1
		tbr_enqueue owner/repo 91 permission_required remote_observation || exit 1
		[[ "$(jq -r .intake "${TBR_ROOT}/queue/owner--repo--90.json")" == local ]] || exit 1
		[[ "$(jq -r .intake "${TBR_ROOT}/queue/owner--repo--91.json")" == remote_observation ]] || exit 1
		rm -f "${TBR_ROOT}"/queue/*.json
		# Pass 1: an empty queue prints nothing; the stage queues two (the cap),
		# which this pass has not observed (partial, rc 2).
		out=$(tbr_pending 2>/dev/null) || rc=$?
		[[ "$rc" -eq 2 && -z "$out" ]] || exit 1
		[[ "$(find "${TBR_ROOT}/queue" -name '*.json' | wc -l | tr -d ' ')" == 2 ]] || exit 1
		[[ "$(jq -r '.reason + " " + .intake' "${TBR_ROOT}/queue/owner--repo--60.json")" == "unknown unclassified_hold" ]] || exit 1
		[[ -f "${TBR_ROOT}/queue/owner--repo--66.json" && ! -f "${TBR_ROOT}/queue/owner--repo--67.json" ]] || exit 1
		for issue in 61 62 63 64 65; do
			[[ ! -f "${TBR_ROOT}/queue/owner--repo--${issue}.json" ]] || exit 1
		done
		# Listing filters drop 61, 62 and 64 without any per-issue read.
		! rg -q 'issues/(61|62|64)' "${TB_UNCLASSIFIED_FIXTURE}/requests" || exit 1
		[[ -s "${TBR_ROOT}/unclassified/owner--repo.list" && ! -f "${TBR_ROOT}/unclassified/owner--repo.epoch" ]] || exit 1
		# Pass 2 prints both entries, then resumes after the cap without
		# listing again; 67 is queued after the queue pass (partial, rc 2).
		: >"${TB_UNCLASSIFIED_FIXTURE}/requests"
		rc=0
		out=$(tbr_pending 2>/dev/null) || rc=$?
		[[ "$rc" -eq 2 ]] || exit 1
		[[ "$(jq -sc 'map(.issue)' <<<"$out")" == '[60,66]' ]] || exit 1
		jq -se 'all(.[]; .intake == "unclassified_hold" and .local_excerpts == [] and .reason == "unknown")' <<<"$out" >/dev/null || exit 1
		! rg -q 'graphql' "${TB_UNCLASSIFIED_FIXTURE}/requests" || exit 1
		[[ -f "${TBR_ROOT}/queue/owner--repo--67.json" && -s "${TBR_ROOT}/unclassified/owner--repo.epoch" ]] || exit 1
		[[ ! -f "${TBR_ROOT}/unclassified/owner--repo.list" ]] || exit 1
		# The stamped repo is not listed again inside the interval.
		: >"${TB_UNCLASSIFIED_FIXTURE}/requests"
		tbr_discover_unclassified 2>/dev/null || exit 1
		[[ ! -s "${TB_UNCLASSIFIED_FIXTURE}/requests" ]] || exit 1
		_unclassified_lifecycle_checks "$old" || exit 1
		[[ "$writes" -eq 0 ]] || exit 1
		_discovery_assert_read_only "${TB_UNCLASSIFIED_FIXTURE}/requests" || exit 1
		exit 0
	); then status=1; fi
	print_result "unclassified status:blocked holds are queued under the per-pass cap, reported to the supervisor, retired when owned elsewhere, and never written" "$status"
	test_inherited_consolidation_hold_intake
	return 0
}

# GH#42779: a consolidated successor created already holding its parent's
# status:blocked + needs-ai-recovery fuse has no record of its own; it is
# reported once after the short inherited-hold age, not the unclassified day.
test_inherited_consolidation_hold_intake() {
	local status=0
	if ! (
		# shellcheck source=../terminal-blocker-recovery-helper.sh
		source "${SCRIPT_DIR}/terminal-blocker-recovery-helper.sh"
		TBR_ROOT="${TEST_ROOT}/inherited"
		TBR_REPOS_JSON="${TEST_ROOT}/inherited-repos.json"
		export TB_UNCLASSIFIED_FIXTURE="${TEST_ROOT}/inherited-fixture" TERMINAL_BLOCKER_SELF_LOGIN=runner-one
		mkdir -p "$TB_UNCLASSIFIED_FIXTURE" || exit 1
		_tbr_start_budget || exit 1
		_tbr_init_dirs || exit 1
		jq -nc '{initialized_repos:[{slug:"owner/repo",pulse:true}]}' >"$TBR_REPOS_JSON"
		local two_hours="" fresh="" issue="" out="" rc=0 held=status:blocked,needs-ai-recovery,consolidated,auto-dispatch
		local successor_body=$'_Supersedes #69 — this issue is the consolidated spec._\n\n## What\nmerged'
		two_hours=$(date -u -d '@'"$(($(date +%s) - 7200))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) ||
			two_hours=$(date -u -r "$(($(date +%s) - 7200))" +%Y-%m-%dT%H:%M:%SZ) || exit 1
		fresh=$(date -u +%Y-%m-%dT%H:%M:%SZ)
		# 70 is the inherited hold; 71 carries the label without the successor
		# line; 72 is too fresh; 73 is ordinary; 74 lacks the AI companion.
		_unclassified_listing_page "70|${two_hours}|${held}|CLOSED" "71|${two_hours}|${held}|" \
			"72|${fresh}|${held}|" "73|${two_hours}|status:blocked,needs-ai-recovery|" \
			"74|${two_hours}|status:blocked,consolidated|"
		for issue in 70 71 72 73; do
			_unclassified_issue "$issue" open "$two_hours" "$held"
		done
		_unclassified_issue 72 open "$fresh" "$held"
		_unclassified_issue 73 open "$two_hours" status:blocked,needs-ai-recovery
		jq -c --arg body "$successor_body" '.body = $body' "${TB_UNCLASSIFIED_FIXTURE}/issue-70.json" >"${TB_UNCLASSIFIED_FIXTURE}/issue-70.tmp" &&
			mv "${TB_UNCLASSIFIED_FIXTURE}/issue-70.tmp" "${TB_UNCLASSIFIED_FIXTURE}/issue-70.json" || exit 1
		gh() { _unclassified_gh "$@"; return $?; }
		_tbr_dependency_unresolved() { return 1; }
		_tbr_run_stage() { shift; "$@"; return $?; }
		tbr_seed() { return 0; }
		tbr_discover() { return 0; }
		tbr_discover_holds() { return 0; }
		set_issue_status() { exit 1; }
		tbr_discover_unclassified 2>/dev/null || exit 1
		[[ "$(find "${TBR_ROOT}/queue" -name '*.json' | wc -l | tr -d ' ')" == 1 ]] || exit 1
		[[ "$(jq -r '.reason + " " + .intake' "${TBR_ROOT}/queue/owner--repo--70.json")" == "unknown unclassified_hold" ]] || exit 1
		# Listing filters drop the fresh and ordinary holds without a read.
		! rg -q 'issues/(72|73|74)' "${TB_UNCLASSIFIED_FIXTURE}/requests" || exit 1
		out=$(tbr_pending 2>/dev/null) || rc=$?
		[[ "$rc" -le 2 && "$(jq -sc 'map(.issue)' <<<"$out")" == '[70]' ]] || exit 1
		exit 0
	); then status=1; fi
	print_result "consolidated successor's inherited needs-ai-recovery hold is reported once after the short inherited-hold age (GH#42779)" "$status"
	return 0
}

# Queued-entry lifecycle for test_unclassified_hold_intake; runs inside its
# subshell, so the helper, fixtures and stubs are already loaded.
_unclassified_lifecycle_checks() {
	local old="$1" issue="" out="" rc=0
	# A recorded decision suppresses the line but keeps the entry.
	printf '{"recorded_epoch":%s}\n' "$(date +%s)" >"${TBR_ROOT}/decisions/owner--repo--66.json"
	_tbr_check_entry "${TBR_ROOT}/queue/owner--repo--66.json" >/dev/null 2>&1 || rc=$?
	[[ "$rc" -eq 1 && -f "${TBR_ROOT}/queue/owner--repo--66.json" ]] || return 1
	# rearm: no stage, no read, no output, no write.
	: >"${TB_UNCLASSIFIED_FIXTURE}/requests"
	rm -f "${TBR_ROOT}/unclassified/owner--repo.epoch"
	out=$(tbr_main rearm 2>/dev/null) || return 1
	[[ -z "$out" && ! -s "${TB_UNCLASSIFIED_FIXTURE}/requests" ]] || return 1
	[[ ! -f "${TBR_ROOT}/unclassified/owner--repo.list" ]] || return 1
	# A held text dependency keeps the entry silently.
	tbr_enqueue owner/repo 65 unknown unclassified_hold || return 1
	rc=0
	out=$(_tbr_check_entry "${TBR_ROOT}/queue/owner--repo--65.json" 2>/dev/null) || rc=$?
	[[ "$rc" -eq 1 && -z "$out" && -f "${TBR_ROOT}/queue/owner--repo--65.json" ]] || return 1
	# Retire on close, on losing status:blocked, on another hold label and
	# on a terminal-blocker record (normal intake then owns it).
	tbr_enqueue owner/repo 63 unknown unclassified_hold || return 1
	_unclassified_issue 60 closed "$old" status:blocked
	_unclassified_issue 66 open "$old" status:available
	_unclassified_issue 67 open "$old" status:blocked,no-auto-dispatch
	for issue in 60 66 67 63; do
		rc=0
		_tbr_check_entry "${TBR_ROOT}/queue/owner--repo--${issue}.json" >/dev/null 2>&1 || rc=$?
		[[ "$rc" -eq 1 && ! -f "${TBR_ROOT}/queue/owner--repo--${issue}.json" ]] || return 1
	done
	[[ ! -f "${TBR_ROOT}/decisions/owner--repo--66.json" ]] || return 1
	# A retired, unchanged issue is not queued again; a failed listing is
	# incomplete and leaves the repo unstamped.
	_unclassified_issue 67 open "$old" status:blocked
	tbr_discover_unclassified 2>/dev/null || return 1
	[[ ! -f "${TBR_ROOT}/queue/owner--repo--60.json" && ! -f "${TBR_ROOT}/queue/owner--repo--67.json" ]] || return 1
	rm -f "${TBR_ROOT}/unclassified/owner--repo.epoch"
	: >"${TB_UNCLASSIFIED_FIXTURE}/listing.fail"
	rc=0
	tbr_discover_unclassified 2>/dev/null || rc=$?
	[[ "$rc" -eq 2 && ! -f "${TBR_ROOT}/unclassified/owner--repo.epoch" ]] || return 1
	return 0
}

_discovery_assert_read_only() {
	local requests="$1"
	# The shared thread reader explicitly sets GET when supplying per_page.
	# Strip only that exact method, rejecting other methods and scan errors.
	awk '{gsub(/ --method GET /, " ")}
		/--method|-X (POST|PUT|PATCH|DELETE)|issue (edit|comment)/ {exit 1}' "$requests" || return 1
	return 0
}

# GH#38311 fixtures. Listing from "number|updatedAt|labels" specs; events and
# comments are REST-paginated pages; a comment spec is "id|login|assoc|at|body".
_holds_listing() {
	printf '%s\n' "$@" | jq -Rn '[inputs | split("|") |
		{number: (.[0] | tonumber), updatedAt: .[1],
		 labels: {nodes: (.[2] | split(",") | map({name: .})), pageInfo: {hasNextPage: false}}}] |
		[{data: {repository: {issues: {nodes: ., pageInfo: {hasNextPage: false, endCursor: null}}}}}]' \
		>"${TB_HOLDS_FIXTURE}/listing.json"
	return 0
}

_holds_issue() {
	local issue="$1" labeler="$2" labels="$3"
	shift 3
	jq -nc --arg labels "$labels" '{state:"open", title:"Held decision", body:"", updated_at:"2026-02-01T00:00:00Z",
		labels:($labels | split(",") | map({name: .}))}' >"${TB_HOLDS_FIXTURE}/issue-${issue}.json"
	jq -nc --arg actor "$labeler" '[[{event:"labeled", label:{name:"hold-for-review"}, actor:{login:$actor},
		created_at:"2026-01-10T00:00:00Z"}]]' >"${TB_HOLDS_FIXTURE}/events-${issue}.json"
	printf '%s\n' "$@" | jq -Rn '[[inputs | select(length > 0) | split("|") |
		{id: (.[0] | tonumber), user: {login: .[1]}, author_association: .[2], created_at: .[3],
		 body: (.[4] | gsub("\\\\n"; "\n"))}]]' >"${TB_HOLDS_FIXTURE}/comments-${issue}.json"
	return 0
}

_holds_gh() {
	local args="$*" path="${2:-}" issue=""
	printf '%s\n' "$args" >>"${TB_HOLDS_FIXTURE}/requests"
	[[ "$path" =~ /issues/([0-9]+) ]] && issue="${BASH_REMATCH[1]}"
	case "$args" in
	"api graphql --paginate --slurp -f owner=owner -f name=repo -f label=hold-for-review "*)
		[[ ! -f "${TB_HOLDS_FIXTURE}/listing.fail" ]] || return 1
		jq -c . "${TB_HOLDS_FIXTURE}/listing.json"
		;;
	"api repos/owner/repo/issues/"*"/events?per_page=100 --paginate --slurp") jq -c . "${TB_HOLDS_FIXTURE}/events-${issue}.json" ;;
	"api repos/owner/repo/issues/"*"/comments --method GET -f per_page=100 --paginate --slurp") jq -c . "${TB_HOLDS_FIXTURE}/comments-${issue}.json" ;;
	"api repos/owner/repo/issues/"*) jq -c . "${TB_HOLDS_FIXTURE}/issue-${issue}.json" ;;
	*) return 1 ;;
	esac
	return 0
}

test_hold_for_review_intake() {
	local status=0
	if ! (
		# shellcheck source=../terminal-blocker-recovery-helper.sh
		source "${SCRIPT_DIR}/terminal-blocker-recovery-helper.sh"
		TBR_ROOT="${TEST_ROOT}/holds"
		TBR_REPOS_JSON="${TEST_ROOT}/holds-repos.json"
		export TB_HOLDS_FIXTURE="${TEST_ROOT}/holds-fixture" TERMINAL_BLOCKER_SELF_LOGIN=maint
		mkdir -p "$TB_HOLDS_FIXTURE" || exit 1
		_tbr_start_budget || exit 1
		_tbr_init_dirs || exit 1
		jq -nc '{initialized_repos:[{slug:"owner/repo",pulse:true}]}' >"$TBR_REPOS_JSON"
		local hold=hold-for-review at="2026-02-01T00:00:00Z" out="" rc=0 issue=""
		# 70 answered; 71 signed note; 72 claimed (listing drops it); 73 own
		# unexplained hold; 74 another login's; 75 receipted; 76 note before hold.
		_holds_listing "70|${at}|${hold}" "71|${at}|${hold}" "72|${at}|${hold},status:claimed" \
			"73|${at}|${hold}" "74|${at}|${hold}" "75|${at}|${hold}" "76|${at}|${hold}"
		_holds_issue 70 bot "$hold" "701|maint|OWNER|2026-01-11T00:00:00Z|Go with B."
		_holds_issue 71 bot "$hold" "711|maint|OWNER|2026-01-11T00:00:00Z|Note\\n<!-- aidevops:sig -->"
		_holds_issue 72 bot "$hold,status:claimed" "721|maint|OWNER|2026-01-11T00:00:00Z|Go."
		_holds_issue 73 maint "$hold"
		_holds_issue 74 other "$hold"
		_holds_issue 75 bot "$hold" "751|maint|OWNER|2026-01-11T00:00:00Z|Use C." \
			"752|maint|OWNER|2026-01-12T00:00:00Z|<!-- aidevops:hold-reply:751 -->"
		_holds_issue 76 bot "$hold" "761|maint|OWNER|2026-01-09T00:00:00Z|Before the hold."
		gh() { _holds_gh "$@"; return $?; }
		_tbr_run_stage() { shift; "$@"; return $?; }
		tbr_discover() { return 0; }
		# Intake: two entries, the listing filter skips 72 without a read.
		tbr_discover_holds 2>/dev/null || exit 1
		[[ "$(jq -r '.intake + " " + (.reply_comment_id | tostring)' "${TBR_ROOT}/queue/owner--repo--70.json")" == "answered_hold 701" ]] || exit 1
		[[ "$(jq -r .intake "${TBR_ROOT}/queue/owner--repo--73.json")" == unexplained_hold ]] || exit 1
		[[ "$(find "${TBR_ROOT}/queue" -name '*.json' | wc -l | tr -d ' ')" == 2 ]] || exit 1
		! rg -q 'issues/72' "${TB_HOLDS_FIXTURE}/requests" || exit 1
		# A stamped repo is not listed again inside the interval; rearm never
		# reads or reports hold intakes.
		: >"${TB_HOLDS_FIXTURE}/requests"
		tbr_discover_holds 2>/dev/null || exit 1
		out=$(tbr_main rearm 2>/dev/null) || exit 1
		[[ -z "$out" && ! -s "${TB_HOLDS_FIXTURE}/requests" ]] || exit 1
		# The supervisor pass reports both with public evidence only.
		out=$(_tbr_check_entry "${TBR_ROOT}/queue/owner--repo--70.json" 2>/dev/null) || exit 1
		jq -e '.intake == "answered_hold" and .reply_comment_id == 701 and .local_excerpts == []' <<<"$out" >/dev/null || exit 1
		out=$(_tbr_check_entry "${TBR_ROOT}/queue/owner--repo--73.json" 2>/dev/null) || exit 1
		jq -e '.intake == "unexplained_hold" and (has("reply_comment_id") | not)' <<<"$out" >/dev/null || exit 1
		_holds_lifecycle_checks || exit 1
		_holds_resume_checks || exit 1
		_discovery_assert_read_only "${TB_HOLDS_FIXTURE}/requests" || exit 1
		exit 0
	); then status=1; fi
	print_result "hold-for-review replies and unexplained holds are queued for the replying or labelling runner, retired once decided, wake recorded decisions, and never written" "$status"
	return 0
}

# Lifecycle for test_hold_for_review_intake; runs inside its subshell.
_holds_lifecycle_checks() {
	local hold=hold-for-review rc=0 now="" trusted=""
	# A decision recorded after queueing retires the entry; the same reply is
	# not queued again even when the issue changes, a newer reply is.
	printf '{"wake":"human_decision","recorded_epoch":%s}\n' "$(date +%s)" >"${TBR_ROOT}/decisions/owner--repo--70.json"
	_tbr_check_entry "${TBR_ROOT}/queue/owner--repo--70.json" >/dev/null 2>&1 || rc=$?
	[[ "$rc" -eq 1 && ! -f "${TBR_ROOT}/queue/owner--repo--70.json" ]] || return 1
	rm -f "${TBR_ROOT}/holds/owner--repo.epoch"
	_holds_listing "70|2026-03-01T00:00:00Z|${hold}"
	tbr_discover_holds 2>/dev/null || return 1
	[[ ! -f "${TBR_ROOT}/queue/owner--repo--70.json" ]] || return 1
	rm -f "${TBR_ROOT}/holds/owner--repo.epoch"
	_holds_listing "70|2026-03-02T00:00:00Z|${hold}"
	_holds_issue 70 bot "$hold" "701|maint|OWNER|2026-01-11T00:00:00Z|Go with B." "702|maint|OWNER|2026-03-02T00:00:00Z|Actually C."
	tbr_discover_holds 2>/dev/null || return 1
	[[ "$(jq -r .reply_comment_id "${TBR_ROOT}/queue/owner--repo--70.json")" == 702 ]] || return 1
	# Losing the hold label, or gaining a trust-gate label, retires the entry.
	_holds_issue 73 maint status:available
	rc=0
	_tbr_check_entry "${TBR_ROOT}/queue/owner--repo--73.json" >/dev/null 2>&1 || rc=$?
	[[ "$rc" -eq 1 && ! -f "${TBR_ROOT}/queue/owner--repo--73.json" ]] || return 1
	# A maintainer reply newer than a human_decision ends its suppression;
	# a signed or older comment does not.
	now=$(date +%s)
	printf '{"wake":"human_decision","recorded_epoch":%s}\n' "$((now - 60))" >"${TBR_ROOT}/decisions/owner--repo--99.json"
	trusted=$(jq -nc --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '[{id:1,author:"maint",author_association:"OWNER",created_at:$at,body:"Use B."}]')
	_tbr_decision_active owner--repo--99 "$trusted" && return 1
	trusted=$(jq -c '.[0].body = "Done\n<!-- aidevops:sig -->"' <<<"$trusted")
	_tbr_decision_active owner--repo--99 "$trusted" || return 1
	_tbr_decision_active owner--repo--99 || return 1
	# A failed listing is incomplete and leaves the repo unstamped.
	rm -f "${TBR_ROOT}/holds/owner--repo.epoch"
	: >"${TB_HOLDS_FIXTURE}/listing.fail"
	rc=0
	tbr_discover_holds 2>/dev/null || rc=$?
	[[ "$rc" -eq 2 && ! -f "${TBR_ROOT}/holds/owner--repo.epoch" ]] || return 1
	return 0
}

# Run the actual stage in a child and interrupt its first issue read. The next
# child must reuse the saved listing, advance past that issue, then retry it.
_holds_resume_checks() {
	local TBR_ROOT="${TEST_ROOT}/holds-resume" rc=0
	local hold=hold-for-review at="2026-02-01T00:00:00Z"
	_tbr_init_dirs || return 1
	rm -f "${TB_HOLDS_FIXTURE}/listing.fail"
	_holds_listing "70|${at}|${hold}" "71|${at}|${hold}"
	_holds_issue 70 bot "$hold" "701|maint|OWNER|2026-01-11T00:00:00Z|Go with B."
	_holds_issue 71 bot "$hold" "711|maint|OWNER|2026-01-11T00:00:00Z|Go with C."
	: >"${TB_HOLDS_FIXTURE}/slow"
	gh() {
		local endpoint="${2:-}"
		if [[ "$endpoint" == 'repos/owner/repo/issues/70/events?per_page=100' && -f "${TB_HOLDS_FIXTURE}/slow" ]]; then
			sleep 10
		fi
		_holds_gh "$@"
		return $?
	}
	export -f gh _holds_gh
	AIDEVOPS_BLOCKER_RECOVERY_DIR="$TBR_ROOT" REPOS_JSON="$TBR_REPOS_JSON" \
		timeout_sec 3 bash "${SCRIPT_DIR}/terminal-blocker-recovery-helper.sh" _stage tbr_discover_holds \
		2>"${TBR_ROOT}/first.err" || rc=$?
	[[ "$rc" -eq 124 && -s "${TBR_ROOT}/holds/owner--repo.list" &&
		"$(<"${TBR_ROOT}/holds/owner--repo.cursor")" == "70"$'\t'"$at" &&
		! -f "${TBR_ROOT}/holds/owner--repo.epoch" ]] || return 1
	# A new listing would now fail: successful resumption proves reuse.
	: >"${TB_HOLDS_FIXTURE}/listing.fail"
	rm -f "${TB_HOLDS_FIXTURE}/slow"
	: >"${TB_HOLDS_FIXTURE}/requests"
	AIDEVOPS_BLOCKER_RECOVERY_DIR="$TBR_ROOT" REPOS_JSON="$TBR_REPOS_JSON" \
		bash "${SCRIPT_DIR}/terminal-blocker-recovery-helper.sh" holds 2>"${TBR_ROOT}/second.err" || return 1
	[[ -f "${TBR_ROOT}/queue/owner--repo--70.json" && -f "${TBR_ROOT}/queue/owner--repo--71.json" &&
		-s "${TBR_ROOT}/holds/owner--repo.epoch" && ! -f "${TBR_ROOT}/holds/owner--repo.list" &&
		! -f "${TBR_ROOT}/holds/owner--repo.cursor" ]] || return 1
	[[ "$(rg '^api repos/owner/repo/issues/[0-9]+/events' "${TB_HOLDS_FIXTURE}/requests")" == \
		$'api repos/owner/repo/issues/71/events?per_page=100 --paginate --slurp\napi repos/owner/repo/issues/70/events?per_page=100 --paginate --slurp' ]] || return 1
	return 0
}
