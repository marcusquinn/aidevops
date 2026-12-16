#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Sourced by test-pr-checkpoint-continuation-helper.sh; relies on its fixtures.
# shellcheck disable=SC2154  # fixtures and variables are defined by sibling modules

# The parent suite sources checkpoint libraries, not shared-constants.sh.
# Its fake gh ref/label reservations must use the production primitive too.
# shellcheck source=../mkdir-exclusive.sh
source "${TEST_SCRIPT_DIR}/../mkdir-exclusive.sh"

# Decision-policy fixtures exercise the actual inference parser and publication
# tail. External GitHub/model operations are replaced, never the trust checks.
decision_fixture() {
	local root="$1"
	mkdir -p "$root"
	export DECISION_ROOT="$root"
	export DECISION_MUTATION=''
	DECISION_STAMP=$(date -u -d "1 hour ago" "+%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date -u -v-1H "+%Y-%m-%dT%H:%M:%SZ") || return 1
	export DECISION_STAMP
	SCRIPT_DIR="$root"
	AIDEVOPS_REPOS_JSON="${root}/repos.json"
	printf '%s\n' '{"initialized_repos":[{"slug":"owner/repo","checkpoint_policy":{"auto_resolve_decisions":true,"configured_by":"maintainer"}}]}' >"$AIDEVOPS_REPOS_JSON"
	valid_issue_json '[{"name":"auto-dispatch"},{"name":"status:blocked"}]' |
		jq --arg stamp "$DECISION_STAMP" '.assignees=[] | .user={login:"issue-author"} | .updated_at=$stamp | .body="Original brief\n\n"' >"${root}/issue.json"
	jq -nc --arg head "$head" --arg stamp "$DECISION_STAMP" '
		[{id:19,user:{login:"worker-bot"},body:"DISPATCH_LEASE phase=ready lease_token=fixture session=issue-123 attempt_id=attempt:old"},
		 {id:20,user:{login:"worker-bot"},body:"CLAIM_RELEASED reason=blocked runner=worker-bot lease_token=fixture"},
		 {id:21,user:{login:"finding-author"},body:("CONTINUATION_BLOCKER_FINDING pr=42 head="+$head+" blocked_by=decision\n- Details: helper.sh choose a reversible default")}] |
		map(. + {author_association:"MEMBER",created_at:$stamp})' >"${root}/comments.json"
	printf '%s\n' '{"action":"decide","confidence":"high","decision_record":"Choose the existing reversible default; preserve all scope and security boundaries."}' >"${root}/result.json"
	cat >"${root}/ai-research-helper.sh" <<'DECISION_MODEL'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${DECISION_ROOT}/inferences"
python3 -c 'import sys,os; open(os.environ["DECISION_ROOT"]+"/prompt","w").write(sys.stdin.read())'
python3 -c 'import json,os
root=os.environ["DECISION_ROOT"]; mode=os.environ.get("DECISION_MUTATION","")
if mode:
 path=root+("/repos.json" if mode=="policy" else "/comments.json" if mode=="finding" else "/issue.json")
 with open(path) as f: data=json.load(f)
 if mode=="policy": data["initialized_repos"]=[]
 elif mode=="finding": data[-1]["body"]+=chr(10)+"Reason: already_landed"
 else: data["body"]+=chr(10)+"Concurrent brief correction"
 with open(path,"w") as f: json.dump(data,f)'
[[ "${DECISION_MODEL_STATUS:-0}" == 0 ]] || exit "$DECISION_MODEL_STATUS"
jq -c . "${DECISION_ROOT}/result.json"
DECISION_MODEL
	cat >"${root}/gh-write-helper.sh" <<'DECISION_WRITE'
#!/usr/bin/env bash
python3 -c 'import sys,json,os
root=os.environ["DECISION_ROOT"]; body=sys.stdin.read()
with open(root+"/writes","a") as f: f.write(sys.argv[1]+"\n")
if sys.argv[1]=="edit":
 with open(root+"/issue.json") as f: issue=json.load(f)
 issue["body"]=body+os.environ.get("DECISION_CORRUPTION","")
 tmp=root+"/issue.json.%d" % os.getpid()
 with open(tmp,"w") as f: json.dump(issue,f)
 os.replace(tmp,root+"/issue.json")
else:
 with open(root+"/published","a") as f: f.write(body+"\n")' "$2"
DECISION_WRITE
	chmod +x "${root}/ai-research-helper.sh" "${root}/gh-write-helper.sh"
	gh() {
		local args="$*" ref=''
		case "$args" in
		'api repos/owner/repo/issues/123') jq . "${root}/issue.json" ;;
		pr\ view*) valid_pr_json ;;
		'api user --jq .login') printf 'maintainer\n' ;;
		api\ repos/owner/repo/collaborators/*)
			if [[ "$args" == *"/${denied_actor:-nobody}/"* ]]; then printf 'read\n'; else printf 'write\n'; fi ;;
		'api repos/owner/repo/pulls/42/files?per_page=100') printf '[{"filename":"helper.sh","additions":1,"deletions":0,"patch":"+default=existing"}]' ;;
		'api repos/owner/repo/pulls/42 --jq .head.sha') printf '%s\n' "$head" ;;
		'api repos/owner/repo/git/refs --method POST'*)
			ref="${args#*ref=}"; ref="${ref%% *}"; mkdir "${root}/${ref//\//_}" ;;
		'api repos/owner/repo/git/ref/'*) ref="refs/${args#*git/ref/}"; test -d "${root}/${ref//\//_}" ;;
		*) return 1 ;;
		esac
		local rc=$?
		# GH#40529: per-process ref trace for the concurrent-decision diagnostic.
		# BASHPID is Bash 4+; on 3.2 the fallback records the parent PID.
		[[ -z "$ref" ]] || printf '%s t=%s root=%s %s rc=%s\n' "${BASHPID:-$$}" "${EPOCHREALTIME:-}" "$root" "${args%% -f sha=*}" "$rc" >>"${DECISION_ROOT}/gh.log"
		return "$rc"
	}
	_pcc_issue_comments() { jq . "${root}/comments.json"; return 0; }
	_pcc_approval_template() {
		jq -nc --argjson pr "$(valid_pr_json)" --argjson issue "$(jq . "${root}/issue.json")" \
			--argjson comments "$(jq . "${root}/comments.json")" \
			'{repo:"owner/repo",pr:$pr,issue:$issue,comments:$comments,release_id:20,attempt:"attempt:old"}' |
			python3 "$_PR_CHECKPOINT_REVISION_VALIDATOR" template
		return $?
	}
	_pr_checkpoint_revised_target() { return 1; }
	return 0
}

test_decision_policy_decide() (
	local root="${TEST_ROOT}/decision-decide" head="1111111111111111111111111111111111111111" comments=''
	local denied_actor='outsider'
	decision_fixture "$root" || return 1
	comments=$(_pcc_issue_comments)
	comments=$(jq --arg head "$head" --arg stamp "$DECISION_STAMP" '. + [{id:22,user:{login:"outsider"},created_at:$stamp,body:("<!-- aidevops:decision-resolution pr=42 head="+$head+" finding=21 -->\nDECISION_ESCALATION head="+$head+" class=authority")}]' <<<"$comments")
	_pcc_resolve_decision owner/repo 123 42 "$head" worker-bot 20 attempt:old "$comments" || return 1
	jq -e '.body | startswith("Original brief\n\n\n\n### Decision record (AI brief owner, ")' "${root}/issue.json" >/dev/null || return 1
	# Numeric -eq: BSD wc -l pads its count, so string == fails on macOS (t19040).
	[[ "$(wc -l <"${root}/writes")" -eq 2 && "$(wc -l <"${root}/inferences")" -eq 1 ]] || return 1
	jq -eRs 'contains("CHECKPOINT_CONTINUATION_APPROVED")' "${root}/published" >/dev/null || return 1
	jq -eRs 'contains("--model thinking")' "${root}/inferences" >/dev/null || return 1
	jq -eRs 'contains("+default=existing") and contains("UNTRUSTED")' "${root}/prompt" >/dev/null || return 1
	# dispatch-approved uses this same revision validator. Validate the published
	# full envelope against the newly appended body, not the original brief SHA.
	jq -nc --argjson pr "$(valid_pr_json)" --argjson issue "$(jq . "${root}/issue.json")" \
		--argjson comments "$(jq . "${root}/comments.json")" --arg approval "$(<"${root}/published")" \
		--arg now "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
		'{repo:"owner/repo",pr:$pr,issue:$issue,assignee:"worker-bot",comments:($comments +
		 [{id:30,body:$approval,user:{login:"maintainer"},author_association:"OWNER",created_at:$now}])}' |
		python3 "$_PR_CHECKPOINT_REVISION_VALIDATOR" >/dev/null || return 1
	_pcc_resolve_decision owner/repo 123 42 "$head" worker-bot 20 attempt:old "$comments" || return 1
	[[ "$(wc -l <"${root}/inferences")" -eq 1 ]] || return 1
	return 0
)

test_decision_policy_escalate() (
	local head="1111111111111111111111111111111111111111" root='' comments='' mode=''
	for mode in medium low invalid timeout escalate corrupt; do
		root="${TEST_ROOT}/decision-${mode}"
		decision_fixture "$root" || return 1
		comments=$(_pcc_issue_comments)
		export DECISION_MODEL_STATUS=0 DECISION_CORRUPTION=''
		case "$mode" in
		medium | low) printf '{"action":"decide","confidence":"%s","decision_record":"choose"}' "$mode" >"${root}/result.json" ;;
		invalid) printf '[]' >"${root}/result.json" ;;
		timeout) DECISION_MODEL_STATUS=124 ;;
		escalate) printf '{"action":"escalate","class":"consent","why":"Needs consent; retain the hold."}' >"${root}/result.json" ;;
		corrupt) DECISION_CORRUPTION='unexpected wrapper mutation' ;;
		esac
		if [[ "$mode" == corrupt ]]; then
			! _pcc_resolve_decision owner/repo 123 42 "$head" worker-bot 20 attempt:old "$comments" || return 1
			[[ ! -f "${root}/published" ]] || return 1
			continue
		fi
		_pcc_resolve_decision owner/repo 123 42 "$head" worker-bot 20 attempt:old "$comments" || return 1
		_pcc_resolve_decision owner/repo 123 42 "$head" worker-bot 20 attempt:old "$comments" || return 1
		[[ "$(wc -l <"${root}/inferences")" -eq 1 && "$(wc -l <"${root}/writes")" -eq 1 ]] || return 1
		jq -eRs 'contains("DECISION_ESCALATION") and (contains("CHECKPOINT_CONTINUATION_APPROVED") | not)' "${root}/published" >/dev/null || return 1
	done
	return 0
)

test_decision_policy_trust_and_bounds() (
	local head="1111111111111111111111111111111111111111" root='' comments='' mode='' denied_actor=''
	for mode in off hold owner issue-author finding-author worker-bot maintainer landed; do
		root="${TEST_ROOT}/decision-trust-${mode}"
		decision_fixture "$root" || return 1
		comments=$(_pcc_issue_comments)
		case "$mode" in
		off) printf '{"initialized_repos":[]}' >"$AIDEVOPS_REPOS_JSON" ;;
		hold) jq '.labels += [{name:"hold-for-review"}]' "${root}/issue.json" >"${root}/next"; mv "${root}/next" "${root}/issue.json" ;;
		owner) jq '.assignees=[{login:"maintainer"}]' "${root}/issue.json" >"${root}/next"; mv "${root}/next" "${root}/issue.json" ;;
		landed) comments=$(jq '.[-1].body += "\nReason: already_landed"' <<<"$comments") ;;
		*) denied_actor="$mode" ;;
		esac
		! _pcc_resolve_decision owner/repo 123 42 "$head" worker-bot 20 attempt:old "$comments" || return 1
		[[ ! -f "${root}/inferences" && ! -f "${root}/writes" ]] || return 1
		denied_actor=''
	done
	root="${TEST_ROOT}/decision-slots"
	decision_fixture "$root" || return 1
	_pcc_decision_reserve owner/repo 123 42 "$head" 21 || return 1
	! _pcc_decision_reserve owner/repo 123 42 "$head" 21 || return 1
	_pcc_decision_reserve owner/repo 123 42 "$head" 22 || return 1
	! _pcc_decision_reserve owner/repo 123 42 "$head" 23 || return 1
	return 0
)

test_decision_policy_races() (
	local head="1111111111111111111111111111111111111111" root='' comments='' mode='' first='' second=''
	for mode in policy finding brief; do
		root="${TEST_ROOT}/decision-race-${mode}"
		decision_fixture "$root" || return 1
		comments=$(_pcc_issue_comments)
		DECISION_MUTATION="$mode"
		! _pcc_resolve_decision owner/repo 123 42 "$head" worker-bot 20 attempt:old "$comments" || return 1
		[[ ! -f "${root}/writes" ]] || return 1
	done
	root="${TEST_ROOT}/decision-concurrent"
	decision_fixture "$root" || return 1
	comments=$(_pcc_issue_comments)
	_pcc_resolve_decision owner/repo 123 42 "$head" worker-bot 20 attempt:old "$comments" &
	first=$!
	_pcc_resolve_decision owner/repo 123 42 "$head" worker-bot 20 attempt:old "$comments" &
	second=$!
	local first_rc=0 second_rc=0 inferences=0 writes=0
	wait "$first" || first_rc=$?
	wait "$second" || second_rc=$?
	[[ -f "${root}/inferences" ]] && inferences=$(wc -l <"${root}/inferences")
	[[ -f "${root}/writes" ]] && writes=$(wc -l <"${root}/writes")
	if [[ "$first_rc" -ne 0 || "$second_rc" -ne 0 || "$inferences" -ne 1 || "$writes" -ne 2 ]]; then
		# GH#40529: this fails only on loaded CI runners; report the observed state.
		printf 'FAIL concurrent decision: rc=%s,%s inferences=%s writes=%s [%s] refs=[%s]\n' \
			"$first_rc" "$second_rc" "${inferences// /}" "${writes// /}" \
			"$(tr '\n' ',' <"${root}/writes" 2>/dev/null)" \
			"$(find "$root" -maxdepth 1 -name 'refs_*' -exec basename {} \; | tr '\n' ',')" >&2
		# The FAIL prefix keeps these lines in the health artifact's early-failure excerpt.
		sed 's/^/FAIL trace gh-ref: /' "${root}/gh.log" >&2 2>/dev/null || true
		return 1
	fi
	return 0
)

for decision_test in test_decision_policy_decide test_decision_policy_escalate test_decision_policy_trust_and_bounds test_decision_policy_races; do
	if "$decision_test"; then print_result "$decision_test" 0; else print_result "$decision_test" 1; fi
done

test_diagnostic_tooling_profile() (
	local repo="${TEST_ROOT}/tooling-repo" commit="" prompt_file="" content="" row="" status=0
	local AIDEVOPS_HEADLESS_APPEND_CONTRACT=1
	git init --quiet "$repo" || return 1
	git -C "$repo" -c user.name=Fixture -c user.email=fixture@example.invalid \
		commit --quiet --allow-empty -m fixture || return 1
	commit=$(git -C "$repo" rev-parse HEAD) || return 1
	_pcc_validate_diagnostic_tooling "$repo" "$commit" || return 1
	_pcc_validate_diagnostic_tooling "$repo" "" || return 1
	! _pcc_validate_diagnostic_tooling "$repo" main || return 1
	! _pcc_validate_diagnostic_tooling "$repo" "${commit:0:12}" || return 1
	! _pcc_validate_diagnostic_tooling "$repo" "ffffffffffffffffffffffffffffffffffffffff" || return 1
	PCC_DIAGNOSTIC_TOOLING_COMMIT="$commit"
	PCC_REVISION_APPROVAL=500
	PCC_LINKED_ISSUE=123
	[[ "$(_prrts_append_headless_contract)" == 0 ]] || return 1
	prompt_file=$(_prrts_write_prompt_file owner/repo "$repo" 42 title 0 fingerprint preview) || return 1
	content=$(<"$prompt_file")
	[[ "$content" == *"--base ${commit}"* && "$content" == *"separately owned"* &&
		"$content" == *"Do not reuse"* && "$content" == *"NO hosted access"* &&
		"$content" == *"Do not use mark-complete"* && "$content" != *"Commit the continuation"* ]] || return 1
	PCC_REVISION_APPROVAL=0
	! _prrts_write_prompt_file owner/repo "$repo" 42 title 0 fingerprint preview || return 1
	PCC_DIAGNOSTIC_TOOLING_COMMIT=""
	[[ "$(_prrts_append_headless_contract)" == 1 ]] || return 1
	prompt_file=$(_prrts_write_prompt_file owner/repo "$repo" 42 title 0 fingerprint preview) || return 1
	[[ "$(<"$prompt_file")" == *"Work only in the supplied linked worktree"* ]] || return 1
	# GH#41051: the recovery bundle must sit under the worker-writable temp root.
	[[ "$(<"$prompt_file")" == *"Recovery bundle for this repository and attempt: ${HOME}/.aidevops/.agent-workspace/tmp/pr-checkpoint-continuation/"* ]] || return 1
	STUB_PR_JSON=$(valid_pr_json)
	STUB_ISSUE_JSON=$(valid_issue_json '[{"name":"status:available"}]')
	_pr_checkpoint_revised_target() {
		printf '{"issue":123,"pr":42,"runner":"worker-bot","approval_id":500,"diagnostic_tooling_commit":"%s"}' "$commit"
		return 0
	}
	row=$(_pcc_target_row owner/repo 42 123 worker-bot worker-bot) || return 1
	[[ "$row" == *$'\t'"$commit" ]] || return 1
	_pcc_live_checkpoint_author() {
		printf 'worker-bot'
		return 0
	}
	_prrts_retry_continuation_blocker() { return 0; }
	_prrts_dispatch_guarded() {
		printf 'unexpected worker launch\n' >&2
		return 99
	}
	_pcc_target_row() {
		printf 'title\tworker/123\t%s\tworker-bot\tavailable\tworker-bot\t500\tclosing\t0\t%s\n' \
			"$commit" "ffffffffffffffffffffffffffffffffffffffff"
		return 0
	}
	_pcc_dispatch owner/repo "$repo" 42 123 worker-bot worker-bot >/dev/null 2>&1 || status=$?
	[[ "$status" == 1 ]] || return 1
	return 0
)

if test_diagnostic_tooling_profile; then
	print_result "approval-bound diagnostic tooling preserves default scope and refuses missing source before launch" 0
else
	print_result "approval-bound diagnostic tooling preserves default scope and refuses missing source before launch" 1
fi

test_unknown_pending_policy() (
	local root="${TEST_ROOT}/unknown-policy" head="1111111111111111111111111111111111111111"
	local comments="" body_hash="" status=0 test_permission="write" metadata="" brief="" STUB_TEMPLATE_FAIL=false
	mkdir -p "$root"
	local SCRIPT_DIR="$root" AIDEVOPS_REPOS_JSON="${root}/repos.json"
	export STUB_APPROVAL_FILE="${root}/approval"
	# shellcheck disable=SC2016 # Expand in the generated fixture, not its writer.
	printf '%s\n' '#!/usr/bin/env bash' 'tee "$STUB_APPROVAL_FILE" >/dev/null' >"${root}/gh-write-helper.sh"
	chmod +x "${root}/gh-write-helper.sh"
	metadata=$(valid_issue_json '[{"name":"auto-dispatch"},{"name":"status:blocked"}]' | jq '.assignees=[] | .body="### Files Scope\n- helper.sh"')
	body_hash=$(jq -r '.body' <<<"$metadata" | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()[:-1]).hexdigest())')
	brief="$body_hash"
	comments=$(jq -nc --arg head "$head" --arg brief "$brief" '[{id:20,created_at:"2026-11-02T00:00:00Z",user:{login:"worker-bot"},body:("Terminal blocker: reason=unknown owner=worker-triage task=123\nCHECKPOINT_UNKNOWN_TRIAGE pending_work brief="+$brief+" head="+$head)}]')
	gh() {
		local command="$*"
		case "$command" in
		'api repos/owner/repo/issues/123') printf '%s\n' "$metadata" ;;
		pr\ view*) valid_pr_json ;;
		'api user --jq .login') printf 'maintainer\n' ;;
		api\ repos/owner/repo/collaborators/*) printf '%s\n' "$test_permission" ;;
		*) return 1 ;;
		esac
		return 0
	}
	_pcc_approval_template() {
		[[ "$STUB_TEMPLATE_FAIL" == false ]] || return 1
		printf 'CHECKPOINT_CONTINUATION_APPROVED {"head":"%s","brief_sha256":"%s","release_id":20}\n' "$head" "$body_hash"
		return 0
	}
	_pcc_unknown_digest() { printf 'digest\n' >"${root}/digest"; return 0; }
	printf '{"initialized_repos":[]}\n' >"$AIDEVOPS_REPOS_JSON"
	_pcc_unknown_pending_work owner/repo 123 42 "$head" worker-bot 20 attempt:old "$comments" || status=1
	[[ -f "${root}/digest" && ! -f "$STUB_APPROVAL_FILE" ]] || status=1
	printf '%s\n' '{"initialized_repos":[{"slug":"owner/repo","checkpoint_policy":{"auto_continue_unknown_pending_work":true,"configured_by":"maintainer"}}]}' >"$AIDEVOPS_REPOS_JSON"
	_pcc_unknown_pending_work owner/repo 123 42 "$head" worker-bot 20 attempt:old "$comments" || status=1
	[[ -s "$STUB_APPROVAL_FILE" ]] || status=1
	rm -f "$STUB_APPROVAL_FILE"
	test_permission='read'
	if _pcc_unknown_pending_work owner/repo 123 42 "$head" worker-bot 20 attempt:old "$comments"; then status=1; fi
	test_permission='write'
	if _pcc_unknown_pending_work owner/repo 123 42 "2222222222222222222222222222222222222222" worker-bot 20 attempt:old "$comments"; then status=1; fi
	metadata=$(jq '.labels += [{name:"no-auto-dispatch"}]' <<<"$metadata")
	if _pcc_unknown_pending_work owner/repo 123 42 "$head" worker-bot 20 attempt:old "$comments"; then status=1; fi
	metadata=$(jq '.labels=[{name:"auto-dispatch"}] | .assignees=[{login:"new-owner"}]' <<<"$metadata")
	if _pcc_unknown_pending_work owner/repo 123 42 "$head" worker-bot 20 attempt:old "$comments"; then status=1; fi
	metadata=$(jq '.assignees=[]' <<<"$metadata")
	STUB_TEMPLATE_FAIL=true
	if _pcc_unknown_pending_work owner/repo 123 42 "$head" worker-bot 20 attempt:old "$comments"; then status=1; fi
	[[ ! -f "$STUB_APPROVAL_FILE" && "$status" == 0 ]] || return 1
	return 0
)
if test_unknown_pending_policy; then
	print_result "unknown pending policy routes off-policy digest and guarded approval; holds, owner, moved head and permissions reject" 0
else
	print_result "unknown pending policy routes off-policy digest and guarded approval; holds, owner, moved head and permissions reject" 1
fi

# t19115: comments for a blocked release (20), an optional maintainer retry (25)
# and a terminal-blocker re-arm receipt. Args: reason receipt_id poster [retry_association]
rearm_fixture_comments() {
	local reason="$1" receipt_id="$2" poster="$3" association="${4:-OWNER}"
	jq -nc --arg reason "$reason" --argjson receipt "$receipt_id" --arg poster "$poster" --arg association "$association" '
		[{id:20,user:{login:"worker-bot"},author_association:"MEMBER",body:"CLAIM_RELEASED reason=blocked runner=worker-bot"},
		 {id:25,user:{login:"maintainer"},author_association:$association,body:"terminal-blocker-circuit:retry"},
		 {id:$receipt,user:{login:$poster},author_association:"MEMBER",
		  body:("<!-- aidevops:terminal-blocker-rearmed key=0123456789abcdef01234567 -->\n<!-- aidevops:terminal-blocker-rearm-reason reason="+$reason+" observed_rev=a current_rev=b -->")}] |
		map(. + {created_at:"2026-11-16T17:00:00Z"})'
	return 0
}

test_rearmed_checkpoint_route() (
	local root="${TEST_ROOT}/rearmed-route" head="1111111111111111111111111111111111111111"
	local metadata="" body_hash="" status=0 denied_actor="nobody" template_head="" existing_approval=false comments=""
	mkdir -p "$root"
	local SCRIPT_DIR="$root" AIDEVOPS_REPOS_JSON="${root}/repos.json"
	export STUB_APPROVAL_FILE="${root}/approval"
	# shellcheck disable=SC2016 # Expand in the generated fixture, not its writer.
	printf '%s\n' '#!/usr/bin/env bash' 'cat >>"$STUB_APPROVAL_FILE"' >"${root}/gh-write-helper.sh"
	chmod +x "${root}/gh-write-helper.sh"
	printf '{"initialized_repos":[]}\n' >"$AIDEVOPS_REPOS_JSON"
	metadata=$(valid_issue_json '[{"name":"auto-dispatch"},{"name":"status:available"}]' |
		jq '.assignees=[] | .user={login:"issue-author"} | .body="### Files Scope\n- helper.sh"')
	body_hash=$(jq -r '.body' <<<"$metadata" | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()[:-1]).hexdigest())')
	template_head="$head"
	gh() {
		local command="$*" ref=''
		case "$command" in
		'api repos/owner/repo/issues/123') printf '%s\n' "$metadata" ;;
		pr\ view*) valid_pr_json ;;
		'api user --jq .login') printf 'maintainer\n' ;;
		api\ repos/owner/repo/collaborators/*)
			if [[ "$command" == *"/${denied_actor}/"* ]]; then printf 'read\n'; else printf 'write\n'; fi ;;
		'api repos/owner/repo/git/refs --method POST'*)
			ref="${command#*ref=}"; ref="${ref%% *}"; mkdir "${root}/${ref//\//_}" 2>/dev/null ;;
		*) return 1 ;;
		esac
		return $?
	}
	_pcc_approval_template() {
		printf 'CHECKPOINT_CONTINUATION_APPROVED {"head":"%s","brief_sha256":"%s","release_id":20}\n' "$template_head" "$body_hash"
		return 0
	}
	_pr_checkpoint_revised_target() { [[ "$existing_approval" == true ]]; }
	approvals() { [[ -f "$STUB_APPROVAL_FILE" ]] && grep -c '^CHECKPOINT_CONTINUATION_APPROVED ' "$STUB_APPROVAL_FILE" || printf '0\n'; }
	route() { _pcc_rearmed_checkpoint_route owner/repo 123 42 "$head" worker-bot 20 attempt:old "$1"; }

	# A maintainer retry publishes exactly once without any checkpoint policy.
	comments=$(rearm_fixture_comments trusted_retry 30 fleet-runner)
	[[ "$(route "$comments")" == "REARMED_CHECKPOINT_APPROVED pr=42 head=${head} release=20 reason=trusted_retry receipt=30" ]] || status=1
	[[ "$(approvals)" -eq 1 ]] || status=1
	# Another runner loses the atomic reservation; a valid approval short-circuits.
	if route "$comments" >/dev/null; then status=1; fi
	existing_approval=true
	route "$comments" >/dev/null || status=1
	existing_approval=false
	[[ "$(approvals)" -eq 1 ]] || status=1
	# A brief revision by a write-authorised issue author publishes too.
	route "$(rearm_fixture_comments revision_changed 31 fleet-runner)" >/dev/null || status=1
	[[ "$(approvals)" -eq 2 ]] || status=1

	# Every rejection below leaves the approval count unchanged.
	denied_actor="issue-author"
	if route "$(rearm_fixture_comments revision_changed 32 fleet-runner)" >/dev/null; then status=1; fi
	denied_actor="fleet-runner"
	if route "$(rearm_fixture_comments trusted_retry 33 fleet-runner)" >/dev/null; then status=1; fi
	denied_actor="maintainer"
	if route "$(rearm_fixture_comments trusted_retry 34 fleet-runner)" >/dev/null; then status=1; fi
	denied_actor="nobody"
	if route "$(rearm_fixture_comments trusted_retry 35 fleet-runner COLLABORATOR)" >/dev/null; then status=1; fi
	if route "$(rearm_fixture_comments trusted_retry 36 fleet-runner | jq '(.[] | select(.id == 25)) |= . + {updated_at:"2026-11-16T18:00:00Z"}')" >/dev/null; then status=1; fi
	if route "$(rearm_fixture_comments trusted_retry 15 fleet-runner)" >/dev/null; then status=1; fi
	if route "$(rearm_fixture_comments unevidenced_permission_window 37 fleet-runner)" >/dev/null; then status=1; fi
	if route "$(rearm_fixture_comments lifecycle_recovered 38 fleet-runner)" >/dev/null; then status=1; fi
	if route "$(rearm_fixture_comments trusted_retry 39 fleet-runner | jq '(.[] | select(.id == 39)) |= . + {updated_at:"2026-11-16T18:00:00Z"}')" >/dev/null; then status=1; fi
	template_head="2222222222222222222222222222222222222222"
	if route "$(rearm_fixture_comments trusted_retry 40 fleet-runner)" >/dev/null; then status=1; fi
	template_head="$head"
	metadata=$(jq '.assignees=[{login:"new-owner"}]' <<<"$metadata")
	if route "$(rearm_fixture_comments trusted_retry 41 fleet-runner)" >/dev/null; then status=1; fi
	metadata=$(jq '.assignees=[] | .labels += [{name:"hold-for-review"}]' <<<"$metadata")
	if route "$(rearm_fixture_comments trusted_retry 42 fleet-runner)" >/dev/null; then status=1; fi
	# GH#42946: a refusal logs a named reason line.
	[[ "$(route "$(rearm_fixture_comments trusted_retry 46 fleet-runner)")" == *"REARMED_CHECKPOINT_REFUSED"*"reason=issue_hold_label"* ]] || status=1
	# GH#42946: no auto-dispatch label is not a refusal; the approval publishes.
	metadata=$(jq '.labels=[{name:"status:available"}]' <<<"$metadata")
	[[ "$(route "$(rearm_fixture_comments trusted_retry 47 fleet-runner)")" == "REARMED_CHECKPOINT_APPROVED pr=42 head=${head} release=20 reason=trusted_retry receipt=47" ]] || status=1
	[[ "$(approvals)" -eq 3 ]] || status=1
	metadata=$(jq '.labels=[{name:"auto-dispatch"},{name:"status:available"}]' <<<"$metadata")
	printf '%s\n' '{"initialized_repos":[{"slug":"owner/repo","checkpoint_policy":{"auto_continue_rearmed":false}}]}' >"$AIDEVOPS_REPOS_JSON"
	if route "$(rearm_fixture_comments trusted_retry 43 fleet-runner)" >/dev/null; then status=1; fi
	printf '{"initialized_repos":[]}\n' >"$AIDEVOPS_REPOS_JSON"
	[[ "$(approvals)" -eq 3 ]] || status=1

	# The policy route prefers the re-arm over release-time unknown triage.
	_pcc_resolve_decision() { return 1; }
	_pcc_unknown_pending_work() { : >"${root}/unknown-called"; return 0; }
	_pcc_policy_route owner/repo 123 42 "$head" worker-bot 20 attempt:old "$(rearm_fixture_comments trusted_retry 44 fleet-runner)" >/dev/null || status=1
	[[ "$(approvals)" -eq 4 && ! -e "${root}/unknown-called" ]] || status=1
	_pcc_policy_route owner/repo 123 42 "$head" worker-bot 20 attempt:old "$(rearm_fixture_comments lifecycle_recovered 45 fleet-runner)" >/dev/null || status=1
	[[ -e "${root}/unknown-called" && "$(approvals)" -eq 4 ]] || status=1
	return "$status"
)
if test_rearmed_checkpoint_route; then
	print_result "t19115 re-armed checkpoint: trusted retry and trusted revision publish one approval; untrusted, stale, edited, held, moved and opted-out receipts reject" 0
else
	print_result "t19115 re-armed checkpoint: trusted retry and trusted revision publish one approval; untrusted, stale, edited, held, moved and opted-out receipts reject" 1
fi

# GH#42946: re-arm route aligns with Pulse dispatchability (no auto-dispatch
# label required, full non-dispatchable hold & consolidated checks) and logs
# REARMED_CHECKPOINT_REFUSED reason=... on every post-receipt refusal branch.
test_rearmed_checkpoint_dispatch_alignment_and_refusals() (
	local root="${TEST_ROOT}/rearmed-alignment" head="1111111111111111111111111111111111111111"
	local metadata="" body_hash="" status=0 denied_actor="nobody" template_head="$head" out=""
	local receipt=100 fail_pr_view=false
	mkdir -p "$root"
	local SCRIPT_DIR="$root" AIDEVOPS_REPOS_JSON="${root}/repos.json"
	export STUB_APPROVAL_FILE="${root}/approval"
	# shellcheck disable=SC2016 # Expand in the generated fixture, not its writer.
	printf '%s\n' '#!/usr/bin/env bash' 'cat >>"$STUB_APPROVAL_FILE"' >"${root}/gh-write-helper.sh"
	chmod +x "${root}/gh-write-helper.sh"
	printf '{"initialized_repos":[]}\n' >"$AIDEVOPS_REPOS_JSON"
	set_meta() {
		metadata=$(valid_issue_json "$1" | jq --arg body "${2:-### Files Scope\n- helper.sh}" '.assignees=[] | .user={login:"issue-author"} | .body=$body')
		body_hash=$(jq -r '.body' <<<"$metadata" | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()[:-1]).hexdigest())')
	}
	gh() {
		local command="$*" ref=''
		case "$command" in
		'api repos/owner/repo/issues/123') printf '%s\n' "$metadata" ;;
		pr\ view*) [[ "$fail_pr_view" == false ]] && valid_pr_json ;;
		'api user --jq .login') printf 'maintainer\n' ;;
		api\ repos/owner/repo/collaborators/*)
			if [[ "$command" == *"/${denied_actor}/"* ]]; then printf 'read\n'; else printf 'write\n'; fi ;;
		'api repos/owner/repo/git/refs --method POST'*)
			ref="${command#*ref=}"; ref="${ref%% *}"; mkdir "${root}/${ref//\//_}" 2>/dev/null ;;
		*) return 1 ;;
		esac
		return $?
	}
	_pcc_approval_template() {
		printf 'CHECKPOINT_CONTINUATION_APPROVED {"head":"%s","brief_sha256":"%s","release_id":20}\n' "$template_head" "$body_hash"
		return 0
	}
	_pr_checkpoint_revised_target() { return 1; }
	expect_approve() {
		local reason="$1"
		receipt=$((receipt + 1))
		_pcc_rearmed_checkpoint_route owner/repo 123 42 "$head" worker-bot 20 attempt:old \
			"$(rearm_fixture_comments "$reason" "$receipt" fleet-runner)" >"${root}/out" || { status=1; return 0; }
		[[ "$(<"${root}/out")" == "REARMED_CHECKPOINT_APPROVED pr=42 head=${head} release=20 reason=${reason} receipt=${receipt}" ]] || status=1
	}
	expect_refuse() {
		local expected="$1" reason="${2:-trusted_retry}" assoc="${3:-OWNER}" reuse_id="${4:-}"
		[[ -n "$reuse_id" ]] || receipt=$((receipt + 1))
		if _pcc_rearmed_checkpoint_route owner/repo 123 42 "$head" worker-bot 20 attempt:old \
			"$(rearm_fixture_comments "$reason" "${reuse_id:-$receipt}" fleet-runner "$assoc")" >"${root}/out"; then
			status=1; return 0
		fi
		[[ "$(<"${root}/out")" == "REARMED_CHECKPOINT_REFUSED pr=42 issue=123 head=${head} release=20 reason=${expected} "* ]] || status=1
	}

	# Allowed without auto-dispatch: status:available + tier, needs-secret:*, plain infrastructure, dispatchable consolidated spec, handed-over interactive.
	set_meta '[{"name":"status:available"},{"name":"tier:thinking"}]'
	expect_approve trusted_retry
	expect_refuse "audit_ref_reserved" trusted_retry OWNER "$receipt"
	expect_approve revision_changed
	set_meta '[{"name":"status:available"},{"name":"needs-secret:OPENAI_API_KEY"},{"name":"infrastructure"}]'
	expect_approve trusted_retry
	set_meta '[{"name":"auto-dispatch"},{"name":"consolidated"},{"name":"status:available"}]' $'_Supersedes #99 — this issue is the consolidated spec._\n\nBody'
	expect_approve trusted_retry
	set_meta '[{"name":"origin:interactive"},{"name":"auto-dispatch"},{"name":"status:available"}]'
	expect_approve trusted_retry

	# Non-dispatchable holds, interactive without auto-dispatch, consolidated without marker, and PR targets log named refusals.
	local hold_labels=''
	for hold_labels in \
		'[{"name":"status:blocked"}]' '[{"name":"status:in-review"}]' '[{"name":"status:needs-info"}]' \
		'[{"name":"status:resolved"}]' '[{"name":"publication:pending"}]' '[{"name":"meta"}]' \
		'[{"name":"needs-dependency"}]' '[{"name":"supervisor"}]' '[{"name":"review:2026-12-20"}]' \
		'[{"name":"infrastructure"},{"name":"source:ci-failure-miner"}]'; do
		set_meta "$hold_labels"; expect_refuse "issue_hold_label"
	done
	set_meta '[{"name":"origin:interactive"},{"name":"status:available"}]'; expect_refuse "issue_interactive_hold"
	set_meta '[{"name":"consolidated"},{"name":"status:available"}]'; expect_refuse "issue_consolidated_non_dispatchable"
	metadata=$(jq '.pull_request={url:"https://api.github.com/repos/owner/repo/pulls/123"}' <<<"$metadata"); expect_refuse "issue_is_pull_request"

	# Non-label post-receipt refusal branches log named reasons too; no-receipt stays silent.
	set_meta '[{"name":"status:available"}]'
	out=$(_pcc_rearmed_checkpoint_route owner/repo 123 42 "$head" worker-bot 20 attempt:old '[]' || true)
	[[ -z "$out" ]] || status=1
	expect_refuse "unsupported_rearm_reason" lifecycle_recovered
	expect_refuse "retry_author_missing" trusted_retry COLLABORATOR
	denied_actor="fleet-runner"; expect_refuse "actor_write_denied"; denied_actor="nobody"
	fail_pr_view=true; expect_refuse "pr_fetch_failed"; fail_pr_view=false
	template_head="2222222222222222222222222222222222222222"; expect_refuse "approval_binding_mismatch"; template_head="$head"
	printf '%s\n' '{"initialized_repos":[{"slug":"owner/repo","checkpoint_policy":{"auto_continue_rearmed":false}}]}' >"$AIDEVOPS_REPOS_JSON"
	expect_refuse "policy_opted_out"
	printf '{"initialized_repos":[]}\n' >"$AIDEVOPS_REPOS_JSON"
	[[ "$(grep -c '^CHECKPOINT_CONTINUATION_APPROVED ' "$STUB_APPROVAL_FILE")" -eq 5 ]] || status=1
	return "$status"
)
if test_rearmed_checkpoint_dispatch_alignment_and_refusals; then
	print_result "GH#42946 re-arm route aligns with Pulse dispatchability and logs named refusals on every branch" 0
else
	print_result "GH#42946 re-arm route aligns with Pulse dispatchability and logs named refusals on every branch" 1
fi

# t19293 (GH#39919): the trusted re-arm receipt (created 17:00) also answers
# the runner's own earlier hold-for-review on its draft; every other hold,
# a PR-only contract, an automation hold or unreadable history still rejects.
test_rearmed_self_held_route() (
	local root="${TEST_ROOT}/rearmed-self-held" head="1111111111111111111111111111111111111111"
	local metadata="" body_hash="" status=0 pr_labels="" hold_actor="worker-bot" hold_at="2026-11-16T16:00:00Z"
	local events_fail=false receipt=50
	mkdir -p "$root"
	local SCRIPT_DIR="$root" AIDEVOPS_REPOS_JSON="${root}/repos.json"
	export STUB_APPROVAL_FILE="${root}/approval"
	# shellcheck disable=SC2016 # Expand in the generated fixture, not its writer.
	printf '%s\n' '#!/usr/bin/env bash' 'cat >>"$STUB_APPROVAL_FILE"' >"${root}/gh-write-helper.sh"
	chmod +x "${root}/gh-write-helper.sh"
	printf '{"initialized_repos":[]}\n' >"$AIDEVOPS_REPOS_JSON"
	metadata=$(valid_issue_json '[{"name":"auto-dispatch"},{"name":"status:available"}]' |
		jq '.assignees=[] | .user={login:"issue-author"} | .body="### Files Scope\n- helper.sh"')
	body_hash=$(jq -r '.body' <<<"$metadata" | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()[:-1]).hexdigest())')
	pr_labels='[{"name":"origin:worker"},{"name":"hold-for-review"}]'
	gh() {
		local command="$*" ref=''
		case "$command" in
		'api repos/owner/repo/issues/123') printf '%s\n' "$metadata" ;;
		pr\ view*) valid_pr_json "" "$pr_labels" ;;
		'api repos/owner/repo/issues/42/events?per_page=100 --paginate --slurp')
			[[ "$events_fail" == false ]] || return 1
			jq -nc --arg actor "$hold_actor" --arg at "$hold_at" \
				'[[{event:"labeled",label:{name:"hold-for-review"},actor:{login:$actor},created_at:$at}]]' ;;
		'api user --jq .login') printf 'maintainer\n' ;;
		api\ repos/owner/repo/collaborators/*) printf 'write\n' ;;
		'api repos/owner/repo/git/refs --method POST'*)
			ref="${command#*ref=}"; ref="${ref%% *}"; mkdir "${root}/${ref//\//_}" 2>/dev/null ;;
		*) return 1 ;;
		esac
		return $?
	}
	_pcc_approval_template() {
		printf 'CHECKPOINT_CONTINUATION_APPROVED {"head":"%s","brief_sha256":"%s","release_id":20}\n' "$head" "$body_hash"
		return 0
	}
	_pr_checkpoint_revised_target() { return 1; }
	approvals() { [[ -f "$STUB_APPROVAL_FILE" ]] && grep -c '^CHECKPOINT_CONTINUATION_APPROVED ' "$STUB_APPROVAL_FILE" || printf '0\n'; }
	route() {
		receipt=$((receipt + 1))
		_pcc_rearmed_checkpoint_route owner/repo 123 42 "$head" worker-bot 20 attempt:old \
			"$(rearm_fixture_comments trusted_retry "$receipt" fleet-runner | jq -c "${1:-.}")"
	}

	# The runner's own hold from before the receipt publishes one approval.
	# Calls stay in this shell so each one gets a fresh receipt (and audit ref):
	# a rejection below must come from the hold rule, not a used reservation.
	route >"${root}/published" || status=1
	[[ "$(<"${root}/published")" == "REARMED_CHECKPOINT_APPROVED pr=42 head=${head} release=20 reason=trusted_retry receipt=51" ]] || status=1
	[[ "$(approvals)" -eq 1 ]] || status=1
	# Every rejection below leaves the approval count unchanged.
	hold_actor="maintainer"
	if route >/dev/null; then status=1; fi
	hold_actor="worker-bot" hold_at="2026-11-16T17:30:00Z"
	if route >/dev/null; then status=1; fi
	hold_at="2026-11-16T16:00:00Z" events_fail=true
	if route >/dev/null; then status=1; fi
	events_fail=false
	if route '. + [{id:46,user:{login:"maintainer"},author_association:"OWNER",created_at:"2026-11-16T17:00:00Z",body:"feedback-route:automation-hold:ci:PR42:x"}]' >/dev/null; then status=1; fi
	for pr_labels in '[{"name":"origin:worker"},{"name":"hold-for-review"},{"name":"release-approval-required"}]' \
		'[{"name":"origin:worker"},{"name":"hold-for-review"},{"name":"no-auto-dispatch"}]' \
		'[{"name":"hold-for-review"}]'; do
		if route >/dev/null; then status=1; fi
	done
	pr_labels='[{"name":"origin:worker"},{"name":"hold-for-review"}]'
	metadata=$(jq '.body += "\n<!-- aidevops:completion-contract:pr-only/v1 -->"' <<<"$metadata")
	body_hash=$(jq -r '.body' <<<"$metadata" | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()[:-1]).hexdigest())')
	if route >/dev/null; then status=1; fi
	[[ "$(approvals)" -eq 1 ]] || status=1
	# Control: the same fixture without any hold label still publishes.
	pr_labels='[{"name":"origin:worker"}]'
	route >/dev/null || status=1
	[[ "$(approvals)" -eq 2 ]] || status=1
	return "$status"
)
if test_rearmed_self_held_route; then
	print_result "t19293 re-armed checkpoint answers only the runner's own pre-receipt draft hold" 0
else
	print_result "t19293 re-armed checkpoint answers only the runner's own pre-receipt draft hold" 1
fi

# t19293: rearm-held runs only the re-arm route for the current blocked release.
test_rearm_held_entry() (
	# The stub reads stub_evidence: _pcc_rearm_held's own `local evidence`
	# would shadow a same-named fixture through bash dynamic scoping.
	local routed="" status=0 rc=0 stub_evidence=$'20\tattempt:old\tfalse\t-'
	gh() { printf '{"state":"OPEN","isDraft":true,"headRefOid":"1111111111111111111111111111111111111111","author":{"login":"worker-bot"}}\n'; return 0; }
	_pcc_issue_comments() { printf '[]\n'; return 0; }
	_pr_checkpoint_trusted_logins() { printf '[]\n'; return 0; }
	_pcc_blocked_release_evidence() { printf '%s\n' "$stub_evidence"; return 0; }
	_pcc_rearmed_checkpoint_route() { routed="$*"; printf 'ROUTED %s\n' "$*"; return 0; }
	_pcc_resolve_decision() { return 99; }
	_pcc_unknown_pending_work() { return 99; }
	[[ "$(_pcc_rearm_held owner/repo 123 42)" == "ROUTED owner/repo 123 42 1111111111111111111111111111111111111111 worker-bot 20 attempt:old []" ]] || status=1
	stub_evidence=$'20\tattempt:old\tfalse\t31'
	if _pcc_rearm_held owner/repo 123 42 >/dev/null; then status=1; fi
	stub_evidence=$'20\t-\tfalse\t-'
	if _pcc_rearm_held owner/repo 123 42 >/dev/null; then status=1; fi
	[[ -z "$routed" ]] || status=1
	_pcc_rearm_held 'bad repo' 123 42 >/dev/null || rc=$?
	[[ "$rc" -eq 2 && -z "$routed" ]] || status=1
	return "$status"
)
if test_rearm_held_entry; then
	print_result "t19293 rearm-held routes only the current blocked release through the re-arm route" 0
else
	print_result "t19293 rearm-held routes only the current blocked release through the re-arm route" 1
fi

test_unknown_daily_digest() (
	local root="${TEST_ROOT}/daily-digest" head="1111111111111111111111111111111111111111" first='' second=''
	mkdir -p "$root"
	local SCRIPT_DIR="$root"
	export STUB_DIGEST_BODY="${root}/body" STUB_DIGEST_CALLS="${root}/calls"
	# shellcheck disable=SC2016 # Expand in the generated fixture, not its writer.
	printf '%s\n' '#!/usr/bin/env bash' 'tee "$STUB_DIGEST_BODY" >/dev/null' 'printf "POST\n" >>"$STUB_DIGEST_CALLS"' >"${root}/gh-write-helper.sh"
	chmod +x "${root}/gh-write-helper.sh"
	gh() {
		local args="$*"
		case "$args" in
		'api repos/owner/repo/labels --method POST'*) mkdir "${root}/reservation" ;;
		'api repos/owner/repo/labels/checkpoint-digest:'*) test -d "${root}/reservation" ;;
		*) return 1 ;;
		esac
		return $?
	}
	_pcc_unknown_digest_snapshot() {
		_pcc_unknown_digest_entry owner/repo 123 42 "$head" 20 attempt:old
		_pcc_unknown_digest_entry owner/repo 456 43 "$head" 30 attempt:other
		return 0
	}
	_pcc_unknown_digest owner/repo 123 42 "$head" 20 attempt:old &
	first=$!
	_pcc_unknown_digest owner/repo 456 43 "$head" 30 attempt:other &
	second=$!
	wait "$first" || return 1
	wait "$second" || return 1
	_pcc_unknown_digest owner/repo 123 42 "$head" 20 attempt:old || return 1
	[[ "$(wc -l <"$STUB_DIGEST_CALLS")" -eq 1 ]] || return 1
	jq -eRs 'contains("PR #42") and contains("PR #43") and (contains("CHECKPOINT_CONTINUATION_APPROVED") | not)' "$STUB_DIGEST_BODY" >/dev/null || return 1
	return 0
)
if test_unknown_daily_digest; then
	print_result "concurrent daily digest writers publish one immutable snapshot without approval or lost entries" 0
else
	print_result "concurrent daily digest writers publish one immutable snapshot without approval or lost entries" 1
fi

# GH#36529: a hygiene-hidden (minimized) but never-edited claim bumps REST
# updated_at; only a real body edit (or unreadable GraphQL state) may fence it.
test_hidden_unedited_fence() (
	local pages="" out="" mode="" status=0
	pages='[[{"id":1,"node_id":"IC_hidden","created_at":"2026-11-02T00:00:00Z","updated_at":"2026-11-02T00:02:00Z","body":"DISPATCH_CLAIM x"},{"id":2,"node_id":"IC_edited","created_at":"2026-11-02T00:00:00Z","updated_at":"2026-11-02T00:02:00Z","body":"DISPATCH_CLAIM y"},{"id":3,"node_id":"IC_plain","created_at":"2026-11-02T00:00:00Z","updated_at":"2026-11-02T00:00:00Z","body":"z"}]]'
	gh() {
		[[ "$mode" != fail ]] || return 1
		if [[ "$mode" == missing_field ]]; then
			printf '{"data":{"nodes":[{"id":"IC_hidden"}]}}\n'
		else
			printf '{"data":{"nodes":[{"id":"IC_hidden","lastEditedAt":null},{"id":"IC_edited","lastEditedAt":"2026-11-02T00:02:00Z"}]}}\n'
		fi
		return 0
	}
	mode=ok
	out=$(_pr_checkpoint_normalise_hidden_unedited "$pages")
	jq -e "${_PCC_JQ_RELEASE_DEFS}"'
		[flatten[] | select(unedited) | .id] == [1,3]' <<<"$out" >/dev/null || status=1
	# The shared predicate also accepts flat metadata snapshots.
	out=$(_pr_checkpoint_normalise_hidden_unedited "$(jq -c 'flatten' <<<"$pages")")
	jq -e '[.[] | select(.updated_at == .created_at) | .id] == [1,3]' <<<"$out" >/dev/null || status=1
	for mode in fail missing_field; do
		out=$(_pr_checkpoint_normalise_hidden_unedited "$pages")
		jq -e "${_PCC_JQ_RELEASE_DEFS}"'
			[flatten[] | select(unedited) | .id] == [3]' <<<"$out" >/dev/null || status=1
	done
	[[ "$status" == 0 ]] || return 1
	return 0
)
if test_hidden_unedited_fence; then
	print_result "hidden unedited comments count as unedited; edited or unreadable GraphQL state fails closed" 0
else
	print_result "hidden unedited comments count as unedited; edited or unreadable GraphQL state fails closed" 1
fi

# A trusted approval must not turn an API outage into a consumed-approval
# diagnosis. Exercise the real dispatch-to-target error propagation.
for metadata_failure in pr issue comments; do
	export STUB_METADATA_FAILURE="$metadata_failure"
	metadata_rc=0
	_pcc_dispatch "owner/repo" "${TEST_ROOT}/repo" 42 123 worker-bot worker-bot || metadata_rc=$?
	if [[ "$metadata_rc" -eq 1 && "$PCC_TARGET_REJECTED" -eq 2 ]]; then
		print_result "${metadata_failure} API failure is not approval rejection" 0
	else
		print_result "${metadata_failure} API failure is not approval rejection" 1
	fi
done
unset STUB_METADATA_FAILURE
if row=$(_pcc_target_row "owner/repo" "42" "123") && \
	[[ "$row" == $'Continue existing work\tworker/issue-123\t1111111111111111111111111111111111111111\tworker-bot\tin-review\tworker-bot\t0\tclosing\t0' ]]; then
	print_result "accepts exact open worker draft linked to issue" 0
else
	print_result "accepts exact open worker draft linked to issue" 1 "row=${row:-missing}"
fi

for metadata_failure in pr issue comments; do
	export STUB_METADATA_FAILURE="$metadata_failure"
	# Force revision validation (and its comments read) for the comments case.
	STUB_ISSUE_JSON="$(valid_issue_json '[{"name":"status:blocked"}]')"
	target_rc=0
	_pcc_target_row owner/repo 42 123 worker-bot worker-bot >/dev/null || target_rc=$?
	dispatch_rc=0
	_pcc_dispatch owner/repo "$TEST_ROOT/repo" 42 123 worker-bot worker-bot >/dev/null || dispatch_rc=$?
	if [[ "$target_rc" == 2 && "$dispatch_rc" == 1 && "$PCC_TARGET_REJECTED" == 2 ]]; then
		print_result "$metadata_failure API failure remains metadata-unavailable through dispatch" 0
	else
		print_result "$metadata_failure API failure remains metadata-unavailable through dispatch" 1
	fi
done
unset STUB_METADATA_FAILURE
STUB_ISSUE_JSON="$(valid_issue_json)"

# GH#36887: keep revision scheduling fenced, but never promise that a push or
# the attention age will bypass a historical approval. Full exact-envelope
# validation of current approvals is exercised by test-pr-checkpoint-revision.py.
test_revision_attention_guidance() (
	local approval_case="$1"
	local head="1111111111111111111111111111111111111111"
	local approval_head="$head" created_at="" comments="" body=""
	local post_file="${TEST_ROOT}/revision-attention-${approval_case}"
	created_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	case "$approval_case" in
	older_head) approval_head="2222222222222222222222222222222222222222" ;;
	expired_older_head)
		approval_head="2222222222222222222222222222222222222222"
		created_at="2020-01-01T00:00:00Z"
		;;
	esac
	comments=$(jq -nc --arg head "$approval_head" --arg created "$created_at" '[{
		id:77,author_association:"OWNER",user:{login:"maintainer"},created_at:$created,updated_at:$created,
		body:("CHECKPOINT_CONTINUATION_APPROVED " + ({repo:"owner/repo",issue:123,pr:42,head:$head} | tojson))
	}]')
	if [[ "$approval_case" == expired_older_head ]]; then
		# GH#37779: an expired approval can never launch, so it no longer
		# fences the legacy route, its re-arm windows or the per-PR fuse.
		_pcc_comments_have_revision_approval "$comments" '["maintainer"]' && return 1
		_pr_checkpoint_issue_metadata_is_eligible "$STUB_ISSUE_JSON" 123 worker-bot "$comments" worker-bot || return 1
		return 0
	fi
	_pcc_comments_have_revision_approval "$comments" '["maintainer"]' || return 1
	# The real metadata predicate must still reject legacy scheduling, including
	# an unexpired current-head approval; dispatch-approved owns that route.
	if _pr_checkpoint_issue_metadata_is_eligible "$STUB_ISSUE_JSON" 123 worker-bot "$comments" worker-bot; then
		return 1
	fi
	# Capture an attention POST without contacting GitHub.
	# Args: api, endpoint, --method, POST, -f, body=<attention record>.
	# Output: write the body to the enclosing test's post_file for assertions.
	# Returns: 1 for an unexpected call shape, 0 after capturing the body.
	gh() {
		[[ "$1" == api && "$3" == --method && "$4" == POST ]] || return 1
		printf '%s' "${6#body=}" >"$post_file"
		return 0
	}
	_pcc_approved_revision_attention owner/repo 123 42 "$head" 31 clean 0 key false >/dev/null || return 1
	body="$(<"$post_file")"
	[[ "$body" == *'approval-template'* && "$body" == *'publish the generated approval as a new issue comment'* &&
		"$body" == *'Retry when those checks are available'* &&
		"$body" == *'does not prove that the approval was consumed'* &&
		"$body" != *'Push a corrected commit'* && "$body" != *'a new head re-arms'* &&
		"$body" != *'each runner that has not tried this head gets one'* ]] || return 1
	# Ordinary, approval-free attention retains its useful automatic recovery.
	_pcc_approval_template() { return 0; }
	_pcc_post_stall_attention owner/repo 123 42 "$head" 31 clean 2 key false "" attempt:a1 >/dev/null || return 1
	body="$(<"$post_file")"
	[[ "$body" == *'a new head re-arms one automatic continuation'* &&
		"$body" == *'once every runner has tried it Pulse continues it once per window'* &&
		"$body" == *'approval-template owner/repo 42 123 31 attempt:a1`'* ]] || return 1
	# No command is offered when the attempt is unknown, including at the fuse.
	_pcc_post_stall_attention owner/repo 123 42 "$head" 31 clean 6 key true >/dev/null || return 1
	body="$(<"$post_file")"
	[[ "$body" == *'per-PR automatic continuation limit'* &&
		"$body" != *'approval-template owner/repo 42 123 31'* ]] || return 1
	return 0
)
for approval_case in older_head expired_older_head current_head; do
	if test_revision_attention_guidance "$approval_case"; then
		print_result "$approval_case revision attention offers fresh approval without automatic re-arm promises" 0
	else
		print_result "$approval_case revision attention offers fresh approval without automatic re-arm promises" 1
	fi
done

test_consumed_revision_approval() (
	local now="" comments="" variant="" expected=""
	now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	for variant in consumed edited_claim edited_release untrusted_claim untrusted_release wrong_claim wrong_nonce newer_approval; do
		comments=$(jq -nc --arg now "$now" --arg variant "$variant" '
			[{id:77,author_association:"OWNER",created_at:$now,updated_at:$now,body:"CHECKPOINT_CONTINUATION_APPROVED {}"},
			 {id:78,author_association:(if $variant == "untrusted_claim" then "NONE" else "MEMBER" end),created_at:$now,updated_at:(if $variant == "edited_claim" then "changed" else $now end),body:"DISPATCH_CLAIM nonce=abc checkpoint_approval=77"},
			 {id:79,author_association:(if $variant == "untrusted_release" then "NONE" else "MEMBER" end),created_at:$now,updated_at:(if $variant == "edited_release" then "changed" else $now end),body:("CLAIM_RELEASED reason=worker_complete claim_id=" + (if $variant == "wrong_claim" then "80" else "78" end) + " nonce=" + (if $variant == "wrong_nonce" then "wrong" else "abc" end))}] +
			(if $variant == "newer_approval" then [{id:80,author_association:"OWNER",created_at:$now,updated_at:$now,body:"CHECKPOINT_CONTINUATION_APPROVED {}"}] else [] end)')
		expected=blocked
		[[ "$variant" != consumed ]] || expected=eligible
		if [[ "$expected" == eligible ]]; then
			! _pcc_comments_have_revision_approval "$comments" '[]' || return 1
			_pr_checkpoint_issue_metadata_is_eligible "$STUB_ISSUE_JSON" 123 worker-bot "$comments" worker-bot || return 1
		else
			_pcc_comments_have_revision_approval "$comments" '[]' || return 1
			! _pr_checkpoint_issue_metadata_is_eligible "$STUB_ISSUE_JSON" 123 worker-bot "$comments" worker-bot || return 1
		fi
	done
	return 0
)
if test_consumed_revision_approval; then
	print_result "only trusted unedited matching released approval claims stop fencing" 0
else
	print_result "only trusted unedited matching released approval claims stop fencing" 1
fi

if [[ "$_PCC_APPROVAL_VALIDATION_NOTE" == *'does not prove that the approval was consumed'* &&
	"$_PCC_APPROVAL_VALIDATION_NOTE" == *'Retry when those checks are available'* ]]; then
	print_result "revision attention does not diagnose consumption from validation failure" 0
else
	print_result "revision attention does not diagnose consumption from validation failure" 1
fi

STUB_PR_JSON="$(valid_pr_json 'Resolves #1234' '' '[{"number":1234,"repository":{"name":"repo","owner":{"login":"owner"}}}]')"
if ! _pcc_target_row "owner/repo" "42" "123" >/dev/null; then
	print_result "rejects issue-number prefix collisions" 0
else
	print_result "rejects issue-number prefix collisions" 1
fi

STUB_PR_JSON="$(valid_pr_json 'unresolved #123' '' '[]')"
if ! _pcc_target_row "owner/repo" "42" "123" >/dev/null; then
	print_result "rejects bare issue references" 0
else
	print_result "rejects bare issue references" 1
fi

STUB_PR_JSON="$(valid_pr_json 'Resolves #123 and resolves #456' '' '[{"number":123,"repository":{"name":"repo","owner":{"login":"owner"}}},{"number":456,"repository":{"name":"repo","owner":{"login":"owner"}}}]')"
if ! _pcc_target_row "owner/repo" "42" "123" >/dev/null; then
	print_result "rejects ambiguous closing identities" 0
else
	print_result "rejects ambiguous closing identities" 1
fi

STUB_PR_JSON="$(valid_pr_json 'Resolves other/repo#123' '' '[{"number":123,"repository":{"name":"repo","owner":{"login":"other"}}}]')"
if ! _pcc_target_row "owner/repo" "42" "123" >/dev/null; then
	print_result "rejects cross-repository closing identities" 0
else
	print_result "rejects cross-repository closing identities" 1
fi

STUB_PR_JSON="$(valid_pr_json)"
STUB_PR_JSON="${STUB_PR_JSON/\"isCrossRepository\":false/\"isCrossRepository\":true}"
if ! _pcc_target_row "owner/repo" "42" "123" >/dev/null; then
	print_result "rejects cross-repository checkpoint heads" 0
else
	print_result "rejects cross-repository checkpoint heads" 1
fi

STUB_PR_JSON="$(valid_pr_json 'Resolves #123' '[{"name":"origin:worker"},{"name":"needs-maintainer-review"}]')"
if ! _pcc_target_row "owner/repo" "42" "123" >/dev/null; then
	print_result "rejects held worker drafts" 0
else
	print_result "rejects held worker drafts" 1
fi

STUB_PR_JSON="$(valid_pr_json)"
STUB_ISSUE_JSON="$(valid_issue_json '[{"name":"status:in-review"},{"name":"needs-maintainer-review"}]')"
if ! _pcc_target_row "owner/repo" "42" "123" >/dev/null; then
	print_result "rejects continuation after linked issue hold" 0
else
	print_result "rejects continuation after linked issue hold" 1
fi

for conflicting_status in status:blocked status:done status:in-progress; do
	STUB_ISSUE_JSON="$(valid_issue_json "[{\"name\":\"status:in-review\"},{\"name\":\"${conflicting_status}\"}]")"
	if ! _pcc_target_row "owner/repo" "42" "123" >/dev/null; then
		print_result "rejects contradictory linked issue lifecycle ${conflicting_status}" 0
	else
		print_result "rejects contradictory linked issue lifecycle ${conflicting_status}" 1
	fi
done

STUB_ISSUE_JSON="$(valid_issue_json '[{"name":"status:in-review"},{"name":"origin:interactive"}]')"
STUB_COMMENTS_JSON="$(valid_checkpoint_comments)"
if _pcc_target_row "owner/repo" "42" "123" "worker-bot" "worker-bot" >/dev/null; then
	print_result "accepts interactive-provenance issue with current trusted checkpoint release" 0
else
	print_result "accepts interactive-provenance issue with current trusted checkpoint release" 1
fi

STUB_COMMENTS_JSON='[]'
if ! _pcc_target_row "owner/repo" "42" "123" "worker-bot" "worker-bot" >/dev/null; then
	print_result "rejects interactive-provenance issue without checkpoint release" 0
else
	print_result "rejects interactive-provenance issue without checkpoint release" 1
fi

STUB_COMMENTS_JSON='[[
  {"id":10,"created_at":"2026-08-04T22:29:37Z","author_association":"COLLABORATOR","body":"CLAIM_RELEASED reason=worker_draft_checkpoint runner=worker-bot ts=2026-08-04T22:29:36Z"},
  {"id":11,"created_at":"2026-08-04T22:30:37Z","author_association":"MEMBER","body":"Interactive session claimed this issue"}
]]'
if ! _pcc_target_row "owner/repo" "42" "123" "worker-bot" "worker-bot" >/dev/null; then
	print_result "rejects replayed checkpoint release after a newer human claim" 0
else
	print_result "rejects replayed checkpoint release after a newer human claim" 1
fi

STUB_COMMENTS_JSON="$(valid_checkpoint_comments)"
STUB_PR_JSON="$(valid_pr_json 'Resolves #123' '' '' 'foreign-runner')"
if ! _pcc_target_row "owner/repo" "42" "123" "worker-bot" "worker-bot" >/dev/null; then
	print_result "rejects foreign-authored worker checkpoint" 0
else
	print_result "rejects foreign-authored worker checkpoint" 1
fi

# GH#35883: auto-dispatch authorizes worker pickup of interactive-provenance
# issues, so a capability-released worker draft stays continuable on a capable
# runner, unless a newer trusted interactive claim owns the issue.
interactive_capability_comments() {
	local extra="${1:-}"
	printf '[[{"id":12,"created_at":"2026-08-04T22:40:00Z","author_association":"COLLABORATOR","user":{"login":"worker-bot"},"body":"CLAIM_RELEASED reason=blocked runner=worker-bot ts=2026-08-04T22:40:00Z\\n\\nTerminal blocker: reason=runner_capability_unmet owner=runner-recovery task=123 attempt=a1."}%s]]\n' "$extra"
	return 0
}
STUB_PR_JSON="$(valid_pr_json)"
STUB_ISSUE_JSON="$(jq -nc '{number:123,state:"open",labels:[{name:"status:available"},{name:"auto-dispatch"},{name:"origin:interactive"}],assignees:[]}')"
STUB_COMMENTS_JSON="$(interactive_capability_comments)"
PCC_ALLOW_RELEASED=true
if row=$(_pcc_target_row "owner/repo" "42" "123" "worker-bot" "worker-bot" 2>/dev/null) &&
	[[ "$row" == *$'\tavailable\tworker-bot\t0\tclosing\t0' ]]; then
	print_result "accepts capability-released draft on auto-dispatch interactive-provenance issue" 0
else
	print_result "accepts capability-released draft on auto-dispatch interactive-provenance issue" 1 "row=${row:-missing}"
fi
STUB_COMMENTS_JSON="$(interactive_capability_comments ',{"id":13,"created_at":"2026-08-04T22:50:00Z","author_association":"MEMBER","user":{"login":"maintainer"},"body":"Interactive session claimed this issue"}')"
if ! _pcc_target_row "owner/repo" "42" "123" "worker-bot" "worker-bot" >/dev/null 2>&1; then
	print_result "rejects auto-dispatch interactive-provenance draft after a newer interactive claim" 0
else
	print_result "rejects auto-dispatch interactive-provenance draft after a newer interactive claim" 1
fi
STUB_ISSUE_JSON="$(jq -nc '{number:123,state:"open",labels:[{name:"status:available"},{name:"origin:interactive"}],assignees:[]}')"
STUB_COMMENTS_JSON="$(interactive_capability_comments)"
if ! _pcc_target_row "owner/repo" "42" "123" "worker-bot" "worker-bot" >/dev/null 2>&1; then
	print_result "keeps interactive-provenance hold without auto-dispatch" 0
else
	print_result "keeps interactive-provenance hold without auto-dispatch" 1
fi
PCC_ALLOW_RELEASED=false
STUB_ISSUE_JSON="$(valid_issue_json)"
STUB_COMMENTS_JSON='[]'

# GH#34008: the pulse's own orphan-recovery draft links its issue only through
# a non-closing `For #N` line. The shared rule accepts exactly that shape.
TAKEOVER_LABELS='[{"name":"origin:worker-takeover"}]'
STUB_ISSUE_JSON="$(valid_issue_json)"
STUB_COMMENTS_JSON='[]'
STUB_PR_JSON="$(valid_pr_json 'Recovered dirty worktree.\nFor #123' "$TAKEOVER_LABELS" '[]')"
if row=$(_pcc_target_row "owner/repo" "42" "123" "worker-bot" "worker-bot") &&
	[[ "$row" == *$'\tworker-bot\t0\tfor\t0' ]]; then
	print_result "accepts For #N origin:worker-takeover recovery draft" 0
else
	print_result "accepts For #N origin:worker-takeover recovery draft" 1 "row=${row:-missing}"
fi

for_reject_case() {
	local name="$1" body="$2" labels="$3" closing="$4" mutate="${5:-}"
	STUB_PR_JSON="$(valid_pr_json "$body" "$labels" "$closing")"
	case "$mutate" in
	ready) STUB_PR_JSON="${STUB_PR_JSON/\"isDraft\":true/\"isDraft\":false}" ;;
	cross) STUB_PR_JSON="${STUB_PR_JSON/\"isCrossRepository\":false/\"isCrossRepository\":true}" ;;
	esac
	if ! _pcc_target_row "owner/repo" "42" "123" "worker-bot" "worker-bot" >/dev/null 2>&1; then
		print_result "rejects For #N draft: ${name}" 0
	else
		print_result "rejects For #N draft: ${name}" 1
	fi
	return 0
}
# Worker checkpoint drafts keep `For #N`/`Ref #N` on incomplete work (GH#33374)
# and has-open-pr already holds the issue for them, so continuation must accept
# the same exact single-target shape.
WORKER_LABELS='[{"name":"origin:worker"}]'
# The last body is the canonical commit-and-pr shape (GH#36864): one standalone
# For line plus the parent under ## Related; For keeps precedence (GH#38111).
for worker_body in 'For #123' 'Ref #123. Incomplete checkpoint.' 'Notes\nRefs #123' 'For #123. Done part.\nRef #900' 'For #123\n\n## Related\n\nRef #900'; do
	STUB_PR_JSON="$(valid_pr_json "$worker_body" "$WORKER_LABELS" '[]')"
	if row=$(_pcc_target_row "owner/repo" "42" "123" "worker-bot" "worker-bot") &&
		[[ "$row" == *$'\tworker-bot\t0\tfor\t0' ]]; then
		print_result "accepts origin:worker non-closing checkpoint: ${worker_body}" 0
	else
		print_result "accepts origin:worker non-closing checkpoint: ${worker_body}" 1 "row=${row:-missing}"
	fi
done
for_reject_case "worker draft naming two For issues" 'For #123\nFor #456' "$WORKER_LABELS" '[]'
for_reject_case "worker draft whose For line names another issue" 'For #456\nRef #123' "$WORKER_LABELS" '[]'
for_reject_case "worker draft with Ref mid-line only" 'Batch for #77. Ref #123 later' "$WORKER_LABELS" '[]'
for_reject_case "worker draft with interactive label" 'Ref #123' '[{"name":"origin:worker"},{"name":"origin:interactive"}]' '[]'
for_reject_case "unlabelled draft" 'For #123' '[{"name":"bug"}]' '[]'
for_reject_case "ready PR" 'For #123' "$TAKEOVER_LABELS" '[]' ready
for_reject_case "cross-repository head" 'For #123' "$TAKEOVER_LABELS" '[]' cross
for_reject_case "protected label" 'For #123' '[{"name":"origin:worker-takeover"},{"name":"hold-for-review"}]' '[]'
# GH#38111: an inline "for #N" is an explicit reference since GH#37915.
for_reject_case "bare #N mention" 'Recovered work on #123' "$TAKEOVER_LABELS" '[]'
for_reject_case "issue-number prefix collision" 'For #1234' "$TAKEOVER_LABELS" '[]'
for_reject_case "closing link to another issue" 'For #123\nResolves #456' "$TAKEOVER_LABELS" \
	'[{"number":456,"repository":{"name":"repo","owner":{"login":"owner"}}}]'

STUB_PR_JSON="$(valid_pr_json)"
STUB_ISSUE_JSON="$(valid_issue_json)"
STUB_COMMENTS_JSON='[]'

DISPATCH_ARGS=""
DISPATCH_RESULT=0
export STUB_CLAIM_FILE="${TEST_ROOT}/claims.json" STUB_AUTH_LOGIN=worker-bot
export DISPATCH_CLAIM_WINDOW=0 AIDEVOPS_TEST_MODE=1 AIDEVOPS_REPO_STATE_GUARD_TEST_BYPASS=1
export AIDEVOPS_DEVICE_ID=checkpoint-fixture-device
printf '[]' >"$STUB_CLAIM_FILE"
_prrts_dispatch_guarded() {
	local repo_slug="$1"
	local pr_number="$3"
	local head_ref="${11}"
	local head_oid="${12}"
	DISPATCH_ARGS="$*"
	if [[ "$DISPATCH_RESULT" == "$PRRTS_RC_DISPATCH_DEFERRED" || "$DISPATCH_RESULT" == "$PRRTS_RC_MAINTAINER_ATTENTION" ]]; then
		return "$DISPATCH_RESULT"
	fi
	printf '[]' >"$STUB_CLAIM_FILE"
	export STUB_AUTH_LOGIN="$PCC_AUTHENTICATED_LOGIN"
	_prrts_prelaunch_target_fence "$repo_slug" "$pr_number" "$head_ref" "$head_oid" || return 1
	return "$DISPATCH_RESULT"
}

STATUS_CALLS=""
set_issue_status() {
	local issue_number="$1"
	local repo_slug="$2"
	local status="$3"
	local add_assignee=""
	local flag=""
	shift 3
	STATUS_CALLS="${STATUS_CALLS}${STATUS_CALLS:+$'\n'}${issue_number} ${repo_slug} ${status} $*"
	while [[ $# -gt 0 ]]; do
		flag="$1"
		case "$flag" in
		--add-assignee)
			add_assignee="${2:-}"
			shift 2
			;;
		--remove-assignee)
			shift 2
			;;
		*)
			shift
			;;
		esac
	done
	[[ -n "$add_assignee" ]] || return 1
	STUB_ISSUE_JSON="$(valid_issue_json "[{\"name\":\"status:${status}\"}]" "$add_assignee")"
	export STUB_ISSUE_JSON
	return 0
}

STUB_PR_JSON="$(valid_pr_json)"
output_file="${TEST_ROOT}/dispatch-output"
if _pcc_dispatch "owner/repo" "${TEST_ROOT}/repo" "42" "123" "worker-bot" >"$output_file"; then
	output="$(<"$output_file")"
else
	output="$(<"$output_file")"
fi
if [[ "$output" == *PR_CHECKPOINT_CONTINUATION_DISPATCHED* ]] && \
	[[ "$DISPATCH_ARGS" == *"draft-checkpoint:1111111111111111111111111111111111111111:contract-4:0"* ]] && \
	[[ "$DISPATCH_ARGS" == *"continue-pr worker/issue-123 1111111111111111111111111111111111111111 worker-bot"* ]]; then
	print_result "dispatch binds continuation to exact PR branch and head" 0
else
	print_result "dispatch binds continuation to exact PR branch and head" 1 "output=${output:-missing} args=${DISPATCH_ARGS:-missing}"
fi

# GH#39936: an exhausted runner (75) or one with no configured candidate
# (select rc 1, reported as 78) writes no claim. Run in this shell so a
# guarded dispatch would be visible in DISPATCH_ARGS.
for select_case in 75:75 1:78; do
	DISPATCH_ARGS=""
	export STUB_MODEL_SELECT_RC="${select_case%%:*}"
	gate_rc=0
	_pcc_dispatch "owner/repo" "${TEST_ROOT}/repo" "42" "123" "worker-bot" >"${TEST_ROOT}/model-gate.out" || gate_rc=$?
	output=$(<"${TEST_ROOT}/model-gate.out")
	if [[ "$gate_rc" -ne 0 && "$output" == *"PR_CHECKPOINT_CONTINUATION_DEFERRED"*"reason=model_unavailable rc=${select_case##*:}"* && -z "$DISPATCH_ARGS" ]]; then
		print_result "no selectable model (select rc ${STUB_MODEL_SELECT_RC}) defers the continuation before any claim" 0
	else
		print_result "no selectable model (select rc ${STUB_MODEL_SELECT_RC}) defers the continuation before any claim" 1 "rc=${gate_rc} output=${output:-missing} args=${DISPATCH_ARGS:-none}"
	fi
done
unset STUB_MODEL_SELECT_RC

# GH#40722: an unreleased worker-permission hold on the linked issue refuses
# the continuation before any claim, and is not a confirmed approval rejection.
DISPATCH_ARGS=""
gate_rc=0
STUB_PERMISSION_HOLD=1 _pcc_dispatch "owner/repo" "${TEST_ROOT}/repo" "42" "123" "worker-bot" >"${TEST_ROOT}/hold-gate.out" || gate_rc=$?
output=$(<"${TEST_ROOT}/hold-gate.out")
if [[ "$gate_rc" -eq 1 && "$PCC_TARGET_REJECTED" -eq 2 && -z "$DISPATCH_ARGS" &&
	"$output" == *"PR_CHECKPOINT_CONTINUATION_BLOCKED"*"reason=permission_grant_unverified signal=NO_APPROVAL issue=#123"* ]]; then
	print_result "unreleased permission hold refuses the continuation before any claim" 0
else
	print_result "unreleased permission hold refuses the continuation before any claim" 1 "rc=${gate_rc} output=${output:-missing} args=${DISPATCH_ARGS:-none}"
fi

DISPATCH_RESULT="$PRRTS_RC_DISPATCH_DEFERRED"
if output=$(_pcc_dispatch "owner/repo" "${TEST_ROOT}/repo" "42" "123" "worker-bot") &&
	[[ "$output" == *PR_CHECKPOINT_CONTINUATION_DEDUPLICATED* ]]; then
	print_result "active exact-head continuation is deduplicated as handled" 0
else
	print_result "active exact-head continuation is deduplicated as handled" 1 "output=${output:-missing}"
fi

DISPATCH_RESULT="$PRRTS_RC_MAINTAINER_ATTENTION"
if ! output=$(_pcc_dispatch "owner/repo" "${TEST_ROOT}/repo" "42" "123" "worker-bot") &&
	[[ "$output" == *PR_CHECKPOINT_CONTINUATION_EXHAUSTED* ]]; then
	print_result "bounded retry exhaustion is explicit" 0
else
	print_result "bounded retry exhaustion is explicit" 1 "output=${output:-missing}"
fi

# GH#43075: a persisted diverged worktree state returns maintainer attention on
# the next cycle and propagates existing_review_worktree_diverged to attention.
diverged_out=$(
	_pcc_post_continuation_attention() {
		printf 'attention_reason=%s\n' "$5"
		return 0
	}
	_pcc_exhausted_terminal() { return 0; }
	_prrts_worker_active() { return 1; }
	PRRTS_WORKTREE_FAILURE_REASON="review_worktree_preparation_failed"
	now_epoch=$(date +%s)
	head_oid="0123456789abcdef0123456789abcdef01234567"
	fp="draft-checkpoint:${head_oid}:contract-4:0"
	_prrts_write_state "owner/repo" "42" "$fp" "0" "$now_epoch" "1" "false" "$head_oid" "" "0"
	_prrts_write_analysis_state "owner/repo" "42" "true" "code" "true" "existing_review_worktree_diverged"
	rc=0
	_prrts_should_dispatch "owner/repo" "42" "$fp" "$((now_epoch + 10))" "$head_oid" || rc=$?
	printf 'should_rc=%s\n' "$rc"
	if [[ "$rc" -eq "$PRRTS_RC_MAINTAINER_ATTENTION" ]]; then
		_pcc_exhausted_attention "owner/repo" "123" "42" "$head_oid"
	fi
) || true
if [[ "$diverged_out" == *"should_rc=${PRRTS_RC_MAINTAINER_ATTENTION}"* &&
	"$diverged_out" == *"PR_CHECKPOINT_CONTINUATION_EXHAUSTED"* &&
	"$diverged_out" == *"attention_reason=existing_review_worktree_diverged"* ]]; then
	print_result "persisted diverged worktree state escalates with exact blocker_reason (GH#43075)" 0
else
	print_result "persisted diverged worktree state escalates with exact blocker_reason (GH#43075)" 1 "output=${diverged_out:-missing}"
fi

# GH#42639: an aged continuation-attention record reaches the guarded terminal
# action; a fresh one does not. Subshell keeps the stubs local.
for aged_case in aged:1 fresh:0; do
	age_hours="${aged_case##*:}"
	terminal_out=$(
		_pcc_post_continuation_attention() { return 0; }
		_pr_checkpoint_trusted_logins() { printf '[]\n'; return 0; }
		_pcc_terminal_checkpoint_action() {
			printf 'terminal_action=%s release=%s cause=%s\n' "$3" "$5" "$6"
			return 0
		}
		_PCC_TERMINAL_ACTION_SECONDS=3600
		stamp=$(date -u -d "${age_hours} hours ago" "+%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date -u -v-"${age_hours}"H "+%Y-%m-%dT%H:%M:%SZ")
		[[ "$age_hours" != 0 ]] || stamp=$(date -u "+%Y-%m-%dT%H:%M:%SZ")
		_pcc_issue_comments() {
			jq -nc --arg stamp "$stamp" '[[
				{id:5,user:{login:"worker-bot"},author_association:"MEMBER",created_at:$stamp,updated_at:$stamp,body:"CLAIM_RELEASED reason=worker_failed runner=worker-bot"},
				{id:6,user:{login:"pulse"},author_association:"MEMBER",created_at:$stamp,updated_at:$stamp,body:"<!-- aidevops:checkpoint-continuation-attention pr=42 head=0123456789abcdef0123456789abcdef01234567 -->"}]]'
			return 0
		}
		_pcc_exhausted_attention "owner/repo" "123" "42" "0123456789abcdef0123456789abcdef01234567"
	) || true
	if [[ "${aged_case%%:*}" == aged && "$terminal_out" == *"terminal_action=42 release=5 cause=exhausted_attention"* ]] ||
		[[ "${aged_case%%:*}" == fresh && "$terminal_out" != *terminal_action=* ]]; then
		print_result "exhausted continuation attention terminal action (${aged_case%%:*} record)" 0
	else
		print_result "exhausted continuation attention terminal action (${aged_case%%:*} record)" 1 "output=${terminal_out:-missing}"
	fi
done

STUB_PR_JSON="$(valid_pr_json 'Resolves #123' '' '' 'stale-runner')"
STUB_ISSUE_JSON="$(valid_issue_json '' 'stale-runner')"
STATUS_CALLS=""
DISPATCH_RESULT=0
if _pcc_dispatch "owner/repo" "${TEST_ROOT}/repo" "42" "123" "stale-runner" "current-runner" >/dev/null &&
	[[ "$STATUS_CALLS" == '123 owner/repo in-progress --add-assignee current-runner --remove-assignee stale-runner' ]] &&
	[[ "$PCC_ISSUE_ASSIGNEE" == "current-runner" ]] &&
	[[ "$(_prrts_worker_login 42)" == "current-runner" ]]; then
	print_result "cross-runner continuation transfers exact issue ownership before launch" 0
else
	print_result "cross-runner continuation transfers exact issue ownership before launch" 1 \
		"calls=${STATUS_CALLS:-missing} assignee=${PCC_ISSUE_ASSIGNEE:-missing}"
fi

STUB_ISSUE_JSON="$(valid_issue_json '[{"name":"status:queued"}]' 'stale-runner')"
STATUS_CALLS=""
DISPATCH_RESULT=1
if ! _pcc_dispatch "owner/repo" "${TEST_ROOT}/repo" "42" "123" "stale-runner" "current-runner" >/dev/null &&
	[[ "$STATUS_CALLS" == $'123 owner/repo in-progress --add-assignee current-runner --remove-assignee stale-runner\n123 owner/repo queued --add-assignee stale-runner --remove-assignee current-runner' ]] &&
	[[ "$PCC_ISSUE_ASSIGNEE" == "stale-runner" && "$PCC_OWNERSHIP_TRANSFERRED" -eq 0 ]] &&
	printf '%s' "$STUB_ISSUE_JSON" | jq -e '
		.assignees[0].login == "stale-runner" and
		([.labels[].name] | index("status:queued") != null)
	' >/dev/null; then
	print_result "failed cross-runner launch restores prior assignee and lifecycle" 0
else
	print_result "failed cross-runner launch restores prior assignee and lifecycle" 1 \
		"calls=${STATUS_CALLS:-missing} assignee=${PCC_ISSUE_ASSIGNEE:-missing}"
fi
DISPATCH_RESULT=0

# GH#42947: worker_failed releases at one head whose failure_class names a
# provider/account outage are not stalls: no attention, no re-arm block, no
# tier escalation. Unclassed or task-caused releases keep the stall pause, and
# the total-release ceiling still bounds an outage loop. Production dispatch.
test_provider_outage_releases() (
	local class="$1" count="$2" expected="$3" ceiling="${4:-}"
	local output_file="${TEST_ROOT}/outage-${class:-none}-${count}.out" output="" field=""
	local STUB_POST_DIR="${TEST_ROOT}/posts-outage-${class:-none}-${count}"
	export STUB_POST_DIR
	mkdir -p "$STUB_POST_DIR"
	[[ -z "$class" ]] || field=" failure_class=${class}"
	STUB_COMMENTS_JSON=$(jq -nc --argjson n "$count" --arg field "$field" '
		def at($i; $s): "2026-09-30T" + ($i + 1 | tostring | if length == 1 then "0" + . else . end) + ":" + $s + ":00Z";
		[[range(0; $n) as $i |
			{id:($i*2+1),created_at:at($i; "00"),updated_at:at($i; "00"),author_association:"OWNER",user:{login:"pulse-runner"},
			 body:("DISPATCH_LEASE phase=ready lease_token=outage-" + ($i|tostring))},
			{id:($i*2+2),created_at:at($i; "30"),updated_at:at($i; "30"),author_association:"OWNER",user:{login:"pulse-runner"},
			 body:("CLAIM_RELEASED reason=worker_failed runner=pulse-runner" + $field)}]]')
	STUB_COMMITS_JSON='[]'
	STUB_ISSUE_JSON=$(jq -nc '{number:123,body:"Preserve checkpoint scope",state:"open",labels:[{name:"status:available"}],assignees:[]}')
	STUB_PR_JSON=$(valid_pr_json 'Resolves #123' '' '' | jq -c '. + {createdAt:"2026-09-29T23:00:00Z",
		commits:[{oid:.headRefOid,committedDate:"2026-09-30T00:00:10Z"}]}')
	export STUB_COMMITS_JSON STUB_COMMENTS_JSON STUB_ISSUE_JSON STUB_PR_JSON
	[[ -z "$ceiling" ]] || _PCC_MAX_PR_PROGRESS_RELEASES="$ceiling"
	_PCC_TERMINAL_ACTION_SECONDS=0
	DISPATCH_ARGS=""
	PCC_ALLOW_RELEASED=false
	printf '[]' >"$STUB_CLAIM_FILE"
	_pcc_dispatch_stalled owner/repo "${TEST_ROOT}/repo" 123 42 current-runner >"$output_file" || true
	output="$(<"$output_file")"
	if [[ "$expected" == dispatch ]]; then
		[[ "$output" == *"STALE_PR_CONTINUATION:"*"reason=worker_failed"* &&
			"$output" == *PR_CHECKPOINT_CONTINUATION_DISPATCHED* && -n "$DISPATCH_ARGS" &&
			"$output" != *STALLED_CHECKPOINT_ATTENTION* && "$output" != *STALLED_CHECKPOINT_REARM_BLOCKED* &&
			"$output" != *STALLED_CHECKPOINT_TIER_* ]] || { printf '%s\n' "$output" >&2; return 1; }
	else
		[[ "$output" == *STALLED_CHECKPOINT_ATTENTION_POSTED* && -z "$DISPATCH_ARGS" ]] || { printf '%s\n' "$output" >&2; return 1; }
	fi
	return 0
)
for outage_case in auth_error:3:dispatch model_unavailable:3:dispatch rate_limit:3:dispatch \
	:3:attention premature_exit:3:attention auth_error:4:attention:4; do
	IFS=: read -r outage_class outage_count outage_expected outage_ceiling <<<"$outage_case"
	outage_label="${outage_count} worker_failed releases failure_class=${outage_class:-none}${outage_ceiling:+ ceiling=${outage_ceiling}}"
	if test_provider_outage_releases "$outage_class" "$outage_count" "$outage_expected" "$outage_ceiling" 2>"${TEST_ROOT}/outage.err"; then
		print_result "${outage_label} -> ${outage_expected}" 0
	else
		print_result "${outage_label} -> ${outage_expected}" 1 "$(<"${TEST_ROOT}/outage.err")"
	fi
done

# Edited or ambiguous outage release lines fail closed and count as stalls.
outage_comments=$(jq -nc '[[
	{id:1,created_at:"2026-09-30T01:00:00Z",author_association:"OWNER",user:{login:"a"},body:"CLAIM_RELEASED reason=worker_failed runner=a failure_class=auth_error"},
	{id:2,created_at:"2026-09-30T02:00:00Z",updated_at:"2026-09-30T03:00:00Z",author_association:"OWNER",user:{login:"a"},body:"CLAIM_RELEASED reason=worker_failed runner=a failure_class=auth_error"},
	{id:3,created_at:"2026-09-30T04:00:00Z",author_association:"OWNER",user:{login:"a"},body:"CLAIM_RELEASED reason=worker_failed runner=a failure_class=auth_error failure_class=premature_exit"},
	{id:4,created_at:"2026-09-30T05:00:00Z",author_association:"NONE",user:{login:"x"},body:"CLAIM_RELEASED reason=worker_failed runner=x failure_class=auth_error"},
	{id:5,created_at:"2026-09-30T06:00:00Z",author_association:"OWNER",user:{login:"a"},body:"CLAIM_RELEASED reason=worker_failed runner=a failure_class=quota_exceeded"}]]')
if [[ "$(_pcc_provider_outage_evidence "$outage_comments" "2026-09-30T00:00:00Z" '[]' 5)" == $'2\ttrue' &&
	"$(_pcc_provider_outage_evidence "$outage_comments" "2026-09-30T00:00:00Z" '[]' 3)" == $'2\tfalse' &&
	"$(_pcc_release_totals "$outage_comments" "2026-09-30T00:00:00Z" '[]' 2 1 3)" == $'6\tfalse' ]]; then
	print_result "only trusted, unedited, single-class outage releases are transparent but stay in the total" 0
else
	print_result "only trusted, unedited, single-class outage releases are transparent but stay in the total" 1
fi

# An outage release never escalates the tier; it keeps the release's own tier.
outage_tier_out=$(
	_pcc_next_stalled_tier() {
		[[ "${5:-next}" == same ]] && printf 'standard\tfixture/same\tdefault\n' && return 0
		printf 'thinking\tfixture/higher\thigh\n'
		return 0
	}
	_pcc_prepare_stall_escalation owner/repo 42 head 34 2 2 3 '[]' '[]' true
	printf 'tier=%s model=%s\n' "$PCC_ESCALATION_TIER" "$PCC_ESCALATION_MODEL"
	_pcc_next_stalled_tier() { [[ "${5:-next}" != same ]] && printf 'thinking\tfixture/higher\thigh\n'; return 1; }
	PCC_ESCALATION_TIER=""
	_pcc_prepare_stall_escalation owner/repo 42 head 34 2 2 3 '[]' '[]' true || printf 'paused tier=%s\n' "${PCC_ESCALATION_TIER:-none}"
)
if [[ "$outage_tier_out" == *"STALLED_CHECKPOINT_TIER_RETAINED"*"tier=standard reason=provider_outage"* &&
	"$outage_tier_out" == *"tier=standard model=fixture/same"* &&
	"$outage_tier_out" == *"STALLED_CHECKPOINT_TIER_UNCHANGED"*"paused tier=none"* &&
	"$outage_tier_out" != *ESCALATED* ]]; then
	print_result "provider outage release retains the tier instead of escalating" 0
else
	print_result "provider outage release retains the tier instead of escalating" 1 "output=${outage_tier_out:-missing}"
fi
