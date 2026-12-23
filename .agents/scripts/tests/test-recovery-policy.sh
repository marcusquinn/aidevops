#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# GH#35129: repo-declared queue recovery policy loader, cross-runner circuit
# intake and supervisor prompt contract. GitHub is mocked; no network writes.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d)"
TESTS_RUN=0
TESTS_FAILED=0
FIX_SHA='0123456789abcdef0123456789abcdef01234567'
GH_LOG="${TEST_ROOT}/gh-calls.log"
# GH#35310: never let the recovery queue default to the live ~/.aidevops root.
export AIDEVOPS_BLOCKER_RECOVERY_DIR="${TEST_ROOT}/default-recovery-queue"

cleanup() {
	rm -rf "$TEST_ROOT"
	return 0
}
trap cleanup EXIT

print_result() {
	local name="$1"
	local status="$2"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$status" -eq 0 ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s\n' "$name"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

# shellcheck source=../recovery-policy-helper.sh
source "${SCRIPT_DIR}/recovery-policy-helper.sh"
# shellcheck source=../terminal-blocker-circuit.sh
source "${SCRIPT_DIR}/terminal-blocker-circuit.sh"
# shellcheck source=../terminal-blocker-recovery-helper.sh
source "${SCRIPT_DIR}/terminal-blocker-recovery-helper.sh"

# Contents API shape, base64 wrapped at 60 columns like GitHub returns it.
_fixture_content() {
	local text="$1"
	local encoded=""
	encoded=$(printf '%s' "$text" | base64 | tr -d '\n' | fold -w 60)
	jq -nc --arg c "$encoded" '{type:"file",encoding:"base64",size:1024,content:($c + "\n")}'
	return 0
}

# Fixture state: FIX_PUSH (true|false), FIX_CONFIG (JSON text or 404),
# FIX_DOC (Markdown text or 404), FIX_CONVENTIONAL (Markdown text or 404).
FIX_CONVENTIONAL=404
gh() {
	printf '%s\n' "$*" >>"$GH_LOG"
	if [[ "${1:-}" == repo && "${2:-}" == view ]]; then
		[[ -n "${FIX_VIEWER:-}" ]] || return 1
		printf '%s\n' "$FIX_VIEWER"
		return 0
	fi
	[[ "${1:-}" == api ]] || return 1
	case "$*" in
	"api repos/owner/repo")
		jq -nc --argjson push "$FIX_PUSH" '{default_branch:"main",permissions:{admin:false,maintain:false,push:$push}}'
		;;
	"api -X GET repos/owner/repo/commits -f sha=main -f per_page=1 --jq .[0].sha")
		printf '%s\n' "$FIX_SHA"
		;;
	"api -X GET repos/owner/repo/contents/.aidevops.json -f ref=${FIX_SHA}")
		[[ "$FIX_CONFIG" != 404 ]] || {
			printf 'gh: Not Found (HTTP 404)\n' >&2
			return 1
		}
		_fixture_content "$FIX_CONFIG"
		;;
	"api -X GET repos/owner/repo/contents/docs/ops.md -f ref=${FIX_SHA}")
		[[ "$FIX_DOC" != 404 ]] || {
			printf 'gh: Not Found (HTTP 404)\n' >&2
			return 1
		}
		_fixture_content "$FIX_DOC"
		;;
	"api -X GET repos/owner/repo/contents/.agents/recovery-policy.md -f ref=${FIX_SHA}")
		[[ "$FIX_CONVENTIONAL" != 404 ]] || {
			printf 'gh: Not Found (HTTP 404)\n' >&2
			return 1
		}
		_fixture_content "$FIX_CONVENTIONAL"
		;;
	*) return 1 ;;
	esac
	return 0
}

POLICY_CONFIG='{"recovery_policy":"docs/ops.md#Queue recovery"}'
OUTLIER_ACTION='{"conditions":["Approved browser capture and approved provider both failed with source-backed evidence"],"issue_template":"Exhausted outlier: evidence, held chain, reopen conditions.","labels":["hold-for-review"]}'

# Build a policy document whose section holds one JSON block.
_policy_doc() {
	local actions_json="$1"
	local fence='```'
	# A fenced "# Queue recovery" comment precedes the real heading.
	printf '# Operations\n\nIntro.\n\n%sbash\n# Queue recovery\necho not-a-heading\n%s\n\n' "$fence" "$fence"
	printf '## Queue recovery\n\nPolicy for the pulse supervisor.\n\n%sjson\n{"actions": %s}\n%s\n\n' \
		"$fence" "$actions_json" "$fence"
	printf '## Other section\n\n%sjson\n{"actions": {}}\n%s\n' "$fence" "$fence"
	return 0
}

# Run the loader; sets LOAD_OUT and LOAD_RC.
_load() {
	LOAD_RC=0
	: >"$GH_LOG"
	LOAD_OUT=$(recovery_policy_load owner/repo 2>/dev/null) || LOAD_RC=$?
	return 0
}

test_no_policy_is_distinct_and_unchanged() {
	FIX_PUSH=true FIX_CONFIG=404 FIX_DOC=404
	_load
	local status=1
	[[ "$LOAD_RC" -eq 3 && -z "$LOAD_OUT" ]] && status=0
	print_result "no .aidevops.json returns 3 (no policy) with no output" "$status"

	FIX_CONFIG='{"validator_timeout_seconds":600}'
	_load
	status=1
	[[ "$LOAD_RC" -eq 3 && -z "$LOAD_OUT" ]] && status=0
	print_result "config without recovery_policy returns 3" "$status"

	FIX_CONFIG="$POLICY_CONFIG" FIX_DOC=404
	_load
	status=1
	[[ "$LOAD_RC" -eq 1 ]] && status=0
	print_result "declared but missing policy document fails closed (1)" "$status"
	return 0
}

# t19065 (GH#38636): the untrack migration removes .aidevops.json from the
# default branch, so the conventional tracked document carries the policy.
_conventional_doc() {
	local actions_json="$1"
	local fence='```'
	printf '# Recovery policy\n\nDelegated queue recovery.\n\n%sjson\n{"actions": %s}\n%s\n' \
		"$fence" "$actions_json" "$fence"
	return 0
}

test_conventional_fallback() {
	local status=1
	FIX_PUSH=true FIX_CONFIG=404 FIX_DOC=404
	FIX_CONVENTIONAL=$(_conventional_doc "{\"outlier_hold\": ${OUTLIER_ACTION}}")
	_load
	if [[ "$LOAD_RC" -eq 0 ]] &&
		printf '%s' "$LOAD_OUT" | jq -e --arg sha "$FIX_SHA" '
			.revision == $sha and .path == ".agents/recovery-policy.md" and
			.heading == "Recovery policy" and (.actions | keys) == ["outlier_hold"]' >/dev/null &&
		[[ "$(grep -c -- "ref=${FIX_SHA}" "$GH_LOG")" -eq 2 ]]; then
		status=0
	fi
	print_result "untracked .aidevops.json falls back to pinned .agents/recovery-policy.md" "$status"

	FIX_CONFIG='{"validator_timeout_seconds":600}'
	_load
	status=1
	[[ "$LOAD_RC" -eq 0 ]] && printf '%s' "$LOAD_OUT" | jq -e '.path == ".agents/recovery-policy.md"' >/dev/null && status=0
	print_result "config without recovery_policy uses the conventional document" "$status"

	FIX_CONVENTIONAL=$(_conventional_doc "{\"auto_merge\": ${OUTLIER_ACTION}}")
	_load
	status=1
	[[ "$LOAD_RC" -eq 1 && -z "$LOAD_OUT" ]] && status=0
	print_result "fails closed: invalid conventional document" "$status"

	FIX_CONFIG="$POLICY_CONFIG"
	FIX_DOC=$(_policy_doc '{}')
	FIX_CONVENTIONAL=$(_conventional_doc "{\"outlier_hold\": ${OUTLIER_ACTION}}")
	_load
	status=1
	[[ "$LOAD_RC" -eq 0 ]] && printf '%s' "$LOAD_OUT" | jq -e '.path == "docs/ops.md" and .actions == {}' >/dev/null &&
		! grep -q -- 'recovery-policy.md' "$GH_LOG" && status=0
	print_result "declared .aidevops.json pointer takes precedence over the conventional document" "$status"

	FIX_PUSH=false FIX_CONFIG=404
	_load
	status=1
	[[ "$LOAD_RC" -eq 1 ]] && ! grep -q -- '/contents/' "$GH_LOG" && status=0
	print_result "read-only access fails closed before reading the conventional document" "$status"

	FIX_PUSH=false FIX_VIEWER=ADMIN FIX_CONFIG=404
	_load
	status=1
	[[ "$LOAD_RC" -eq 0 ]] && status=0
	print_result "viewerPermission ADMIN authorises when REST permissions are all false" "$status"

	FIX_PUSH=false FIX_VIEWER=READ FIX_CONFIG=404
	_load
	status=1
	[[ "$LOAD_RC" -eq 1 ]] && status=0
	print_result "viewerPermission READ fails closed" "$status"
	FIX_VIEWER=
	FIX_PUSH=true FIX_CONVENTIONAL=404
	return 0
}

test_enabled_action_loads_pinned() {
	FIX_PUSH=true FIX_CONFIG="$POLICY_CONFIG"
	FIX_DOC=$(_policy_doc "{\"outlier_hold\": ${OUTLIER_ACTION}}")
	_load
	local status=1
	if [[ "$LOAD_RC" -eq 0 ]] &&
		printf '%s' "$LOAD_OUT" | jq -e --arg sha "$FIX_SHA" '
			.repo == "owner/repo" and .revision == $sha and .path == "docs/ops.md" and
			.heading == "Queue recovery" and (.actions | keys) == ["outlier_hold"] and
			(.actions.outlier_hold.labels | index("hold-for-review")) != null' >/dev/null; then
		status=0
	fi
	print_result "enabled outlier_hold loads from wrapped base64, fenced pseudo-heading ignored" "$status"

	status=1
	# Every file read is pinned to the one resolved default-branch commit.
	if [[ "$(grep -c -- '/contents/' "$GH_LOG")" -eq 2 && "$(grep -c -- "ref=${FIX_SHA}" "$GH_LOG")" -eq 2 ]]; then
		status=0
	fi
	print_result "config and document reads are pinned to the same revision" "$status"

	status=1
	printf '%s' "$LOAD_OUT" | jq -e '.actions | has("session_cap_split") or has("brief_authority") | not' >/dev/null && status=0
	print_result "actions not listed in the policy are not returned (not authorized)" "$status"

	# t19120: scope_acceptance loads only with its own never-accept boundary.
	FIX_DOC=$(_policy_doc '{"scope_acceptance": {"conditions":["paths exhausted, partial PR merged"],"excluded_asks":["publication","record merge"],"issue_template":"t","labels":["accepted-with-holds"]}}')
	_load
	status=1
	[[ "$LOAD_RC" -eq 0 ]] &&
		printf '%s' "$LOAD_OUT" | jq -e '(.actions | keys) == ["scope_acceptance"] and
			.actions.scope_acceptance.excluded_asks == ["publication","record merge"]' >/dev/null && status=0
	print_result "enabled scope_acceptance with excluded_asks loads" "$status"
	return 0
}

test_fail_closed_cases() {
	local status=0 name="" actions=""
	FIX_CONFIG="$POLICY_CONFIG"

	FIX_PUSH=false FIX_DOC=$(_policy_doc "{\"outlier_hold\": ${OUTLIER_ACTION}}")
	_load
	if [[ "$LOAD_RC" -ne 1 ]] || grep -q -- '/contents/' "$GH_LOG"; then
		status=1
	fi
	print_result "read-only access fails closed before reading policy" "$status"

	FIX_PUSH=true
	while IFS='|' read -r name actions; do
		FIX_DOC=$(_policy_doc "$actions")
		_load
		status=1
		[[ "$LOAD_RC" -eq 1 && -z "$LOAD_OUT" ]] && status=0
		print_result "fails closed: ${name}" "$status"
	done <<EOF
unknown action|{"auto_merge": ${OUTLIER_ACTION}}
outlier_hold without hold-for-review|{"outlier_hold": {"conditions":["x"],"issue_template":"t","labels":["blocked"]}}
protected lifecycle label|{"brief_authority": {"conditions":["x"],"issue_template":"t","labels":["status:available"]}}
protected trust label|{"brief_authority": {"conditions":["x"],"issue_template":"t","labels":["ai-approved"]}}
mixed-case protected label|{"brief_authority": {"conditions":["x"],"issue_template":"t","labels":["AI-Approved"]}}
mixed-case protected prefix|{"brief_authority": {"conditions":["x"],"issue_template":"t","labels":["Status:Available"]}}
missing conditions|{"brief_authority": {"conditions":[],"issue_template":"t","labels":["auto-dispatch"]}}
split without session budget|{"session_cap_split": {"conditions":["x"],"issue_template":"t","labels":["auto-dispatch"],"split_pattern":"p"}}
scope_acceptance without excluded_asks|{"scope_acceptance": {"conditions":["x"],"issue_template":"t","labels":["accepted-with-holds"]}}
scope_acceptance with empty excluded_asks|{"scope_acceptance": {"conditions":["x"],"excluded_asks":[],"issue_template":"t","labels":["accepted-with-holds"]}}
scope_acceptance with blank excluded ask|{"scope_acceptance": {"conditions":["x"],"excluded_asks":[" "],"issue_template":"t","labels":["accepted-with-holds"]}}
scope_acceptance with protected label|{"scope_acceptance": {"conditions":["x"],"excluded_asks":["publication"],"issue_template":"t","labels":["Status:Done"]}}
scope_acceptance without template|{"scope_acceptance": {"conditions":["x"],"excluded_asks":["publication"],"labels":["accepted-with-holds"]}}
invalid JSON|{"outlier_hold": 
EOF

	FIX_DOC=$(printf '## Queue recovery\n\nA\n\n## Queue recovery\n\nB\n')
	_load
	status=1
	[[ "$LOAD_RC" -eq 1 ]] && status=0
	print_result "fails closed: duplicate heading" "$status"

	local fence='```'
	FIX_DOC=$(printf '## Queue recovery\n\n%sjson\n{"actions":{}}\n%s\n\n%sjson\n{"actions":{}}\n%s\n' \
		"$fence" "$fence" "$fence" "$fence")
	_load
	status=1
	[[ "$LOAD_RC" -eq 1 ]] && status=0
	print_result "fails closed: two JSON blocks in one section" "$status"

	# A json fence quoted as an example inside a longer or tilde fence is
	# content, never an enabled policy.
	local outer=""
	for outer in '````' '~~~'; do
		FIX_DOC=$(printf '## Queue recovery\n\n%stext\n%sjson\n{"actions": {"outlier_hold": %s}}\n%s\n%s\n' \
			"$outer" "$fence" "$OUTLIER_ACTION" "$fence" "$outer")
		_load
		status=1
		[[ "$LOAD_RC" -eq 1 && -z "$LOAD_OUT" ]] && status=0
		print_result "fails closed: json example nested in ${outer} fence" "$status"
	done

	FIX_CONFIG='{"recovery_policy":"../secrets.md#Queue recovery"}'
	_load
	status=1
	[[ "$LOAD_RC" -eq 1 ]] && ! grep -q -- 'secrets' "$GH_LOG" && status=0
	print_result "fails closed: path traversal never fetched" "$status"

	FIX_CONFIG="$POLICY_CONFIG"
	FIX_DOC=$(_policy_doc '{}')
	_load
	status=1
	[[ "$LOAD_RC" -eq 0 ]] && printf '%s' "$LOAD_OUT" | jq -e '.actions == {}' >/dev/null && status=0
	print_result "empty actions object loads and enables nothing" "$status"
	return 0
}

_circuit_comments() {
	local login="$1"
	local association="$2"
	jq -nc --arg login "$login" --arg assoc "$association" '[[
		{id:1,user:{login:$login},author_association:$assoc,created_at:"2026-10-19T10:00:00Z",
		 body:"Terminal blocker: reason=source_access_blocked owner=brief-author"},
		{id:2,user:{login:$login},author_association:$assoc,created_at:"2026-10-19T11:00:00Z",
		 body:"<!-- aidevops:terminal-blocker-circuit -->\nTERMINAL_BLOCKER_CIRCUIT active=true observations=2"}
	]]'
	return 0
}

test_cross_runner_seed_reason() {
	local member="" collaborator="" status=1
	member=$(_circuit_comments other-runner MEMBER)
	collaborator=$(_circuit_comments other-runner COLLABORATOR)
	! _tbr_seed_reason "$member" runner-one false >/dev/null && status=0
	print_result "without policy another runner's circuit is not seeded (unchanged)" "$status"

	status=1
	[[ "$(_tbr_seed_reason "$member" runner-one true)" == source_access_blocked ]] && status=0
	print_result "with enabled policy an OWNER/MEMBER foreign circuit is seeded" "$status"

	status=1
	! _tbr_seed_reason "$collaborator" runner-one true >/dev/null && status=0
	print_result "a foreign bare-COLLABORATOR circuit is never seeded" "$status"

	status=1
	[[ "$(_tbr_seed_reason "$(_circuit_comments runner-one COLLABORATOR)" runner-one false)" == source_access_blocked ]] && status=0
	print_result "own circuit still seeds without policy" "$status"
	return 0
}

# End-to-end seed + pending with mocked GitHub and policy loader.
test_cross_runner_seed_and_pending() {
	local status=0
	if ! (
		TBR_ROOT="${TEST_ROOT}/tbr"
		TBR_REPOS_JSON="${TEST_ROOT}/repos.json"
		TBR_EXCERPT_DIR="${TEST_ROOT}/excerpts"
		export WORKER_GITHUB_LOGIN=runner-one TERMINAL_BLOCKER_SELF_LOGIN=runner-one
		mkdir -p "$TBR_EXCERPT_DIR"
		# GH#42879: bind paths before limiting to three. A same-number PR,
		# foreign worker, conflicting binding and symlink are not evidence.
		export AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/metrics.jsonl"
		local prefix="${TBR_EXCERPT_DIR}/issue-77-20261019T010101Z" id
		for id in 1 2 3 4 5 6; do
			printf 'protected\n' >"${prefix}-${id}.log"
		done
		ln -s "${prefix}-1.log" "${prefix}-7.log" || exit 1
		touch "${TBR_EXCERPT_DIR}/pr-checkpoint-continuation-owner-other-77-20261019T010101Z-8.log"
		jq -nc --arg p "$prefix" 'range(1;8) as $i |
			{role:"worker",session_key:"issue-77",issue_number:"77",ts:$i,
			 repo_slug:"Owner/Repo", output_file:($p+"-"+($i|tostring)+".log")} |
			if $i == 5 then .repo_slug="owner/other" elif $i == 6 then ., (.repo_slug="owner/other") else . end' >"$AIDEVOPS_HEADLESS_METRICS_FILE"
		jq -nc '{initialized_repos:[{slug:"owner/repo",pulse:true,path:""}]}' >"$TBR_REPOS_JSON"
		POLICY_ON=0
		_tbr_policy_enabled() { [[ "$POLICY_ON" -eq 1 ]] || return 1; return 0; }
		gh() {
			case "$*" in
			"api -X GET search/issues"*) printf '77\n' ;;
			"api repos/owner/repo/issues/77/comments --method GET -f per_page=100 --paginate --slurp") _circuit_comments other-runner MEMBER ;;
			"api repos/owner/repo/issues/77") jq -nc '{state:"open",title:"Award chain",body:"b",labels:[{name:"status:blocked"}]}' ;;
			*) return 1 ;;
			esac
			return 0
		}
		terminal_blocker_fetch_trusted_comments() { _circuit_comments other-runner MEMBER | jq -c '.[0]'; return 0; }
		terminal_blocker_circuit_active() { return 0; }
		queue="${TBR_ROOT}/queue/owner--repo--77.json"

		tbr_seed --force || exit 1
		[[ ! -f "$queue" ]] || exit 1

		POLICY_ON=1
		tbr_seed --force || exit 1
		[[ "$(jq -r '.intake' "$queue")" == policy_remote && "$(jq -r '.reason' "$queue")" == source_access_blocked ]] || exit 1

		out=$(_tbr_check_entry "$queue") || exit 1
		printf '%s' "$out" | jq -e '.intake == "policy_remote" and .local_excerpts == [] and .issue == 77' >/dev/null || exit 1

		# Policy withdrawn: the remote entry retires instead of lingering.
		POLICY_ON=0
		_tbr_check_entry "$queue" >/dev/null && exit 1
		[[ ! -f "$queue" ]] || exit 1

		# GH#36114: another runner's observation found by discovery is
		# public-only too, independent of repo policy.
		tbr_enqueue owner/repo 77 source_access_blocked remote_observation || exit 1
		out=$(_tbr_check_entry "$queue") || exit 1
		printf '%s' "$out" | jq -e '.intake == "remote_observation" and .local_excerpts == []' >/dev/null || exit 1

		# Local intake uses the same per-pass metric index as pending.
		tbr_enqueue owner/repo 77 source_access_blocked || exit 1
		TBR_EXCERPT_INDEX="${TEST_ROOT}/excerpt-index"
		python3 "${_TBR_SCRIPT_DIR}/terminal-blocker-excerpts.py" "$TBR_EXCERPT_DIR" >"$TBR_EXCERPT_INDEX" || exit 1
		out=$(_tbr_check_entry "$queue") || exit 1
		jq -e --arg p "$prefix" '.intake == "local" and .local_excerpts == [$p+"-2.log",$p+"-3.log",$p+"-4.log"]' <<<"$out" >/dev/null || exit 1
		unset TBR_EXCERPT_INDEX
		AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing"
		out=$(_tbr_check_entry "$queue") || exit 1
		jq -e '.intake == "local" and .local_excerpts == []' <<<"$out" >/dev/null || exit 1
		exit 0
	); then
		status=1
	fi
	print_result "policy-gated cross-runner intake: seeded remote, public-only, retired when policy withdrawn" "$status"
	return 0
}

test_record_wake_values() {
	local status=0
	if ! (
		TBR_ROOT="${TEST_ROOT}/record"
		export WORKER_GITHUB_LOGIN=runner-one
		_tbr_policy_read() { return 3; }
		printf '%s' '{"wake":"human_decision","next_action":"held outlier chain","evidence":"decision comment"}' |
			tbr_record owner/repo 77 || exit 1
		printf '%s' '{"wake":"dependency_change","next_action":"split task filed","evidence":"split link"}' |
			tbr_record owner/repo 78 || exit 1
		jq -e '.wake == "human_decision" and .actor == "runner-one"' "${TBR_ROOT}/decisions/owner--repo--77.json" >/dev/null || exit 1
		exit 0
	); then
		status=1
	fi
	print_result "policy outcomes record with human_decision/dependency_change wakes" "$status"
	return 0
}

# t19068: a human_decision is stamped with the policy it was made under; a
# restored, edited or newly readable-and-different policy ends its suppression,
# while an unchanged or unreadable policy keeps it. Other wakes are unaffected.
test_policy_change_ends_decision_suppression() {
	local status=0
	if ! (
		TBR_ROOT="${TEST_ROOT}/policy-change"
		export WORKER_GITHUB_LOGIN=runner-one
		POLICY_RC=3 POLICY_EXTRA=""
		_tbr_policy_read() {
			[[ "$POLICY_RC" -ne 0 ]] || printf '{"actions":{"outlier_hold":%s%s}}\n' "$OUTLIER_ACTION" "$POLICY_EXTRA"
			return "$POLICY_RC"
		}
		file="${TBR_ROOT}/decisions/owner--repo--80.json"
		decision='{"wake":"human_decision","next_action":"maintainer picks a source","evidence":"packet"}'
		printf '%s' "$decision" | tbr_record owner/repo 80 || exit 1
		jq -e '.policy_fingerprint == "none"' "$file" >/dev/null || exit 1
		_tbr_decision_active owner--repo--80 || exit 1
		_tbr_policy_enabled owner/repo && exit 1
		# Restored policy: the decision made without delegated authority wakes.
		_TBR_POLICY_CACHE="" POLICY_RC=0
		_tbr_policy_enabled owner/repo || exit 1
		_tbr_decision_active owner--repo--80 && exit 1
		# Re-recorded under the current policy: suppressed until TTL or reply.
		printf '%s' "$decision" | tbr_record owner/repo 80 || exit 1
		jq -e '.policy_fingerprint | test("^[a-f0-9]{24}$")' "$file" >/dev/null || exit 1
		_tbr_decision_active owner--repo--80 || exit 1
		# An edited policy wakes it again.
		_TBR_POLICY_CACHE="" POLICY_EXTRA=',"session_cap_split":{"enabled":true}'
		_tbr_decision_active owner--repo--80 && exit 1
		# A legacy record without a stamp counts as "none".
		jq -c 'del(.policy_fingerprint)' "$file" >"${file}.tmp" && mv "${file}.tmp" "$file"
		_tbr_decision_active owner--repo--80 && exit 1
		# Unreadable policy keeps the suppression (fail closed).
		_TBR_POLICY_CACHE="" POLICY_RC=1
		_tbr_decision_active owner--repo--80 || exit 1
		rc=0
		_tbr_policy_enabled owner/repo || rc=$?
		[[ "$rc" -eq 2 ]] || exit 1
		# Other wakes ignore policy changes.
		printf '%s' '{"wake":"dependency_change","next_action":"split filed","evidence":"link"}' |
			tbr_record owner/repo 80 || exit 1
		jq -e 'has("policy_fingerprint") | not' "$file" >/dev/null || exit 1
		_TBR_POLICY_CACHE="" POLICY_RC=0
		_tbr_decision_active owner--repo--80 || exit 1
		exit 0
	); then
		status=1
	fi
	print_result "a changed recovery policy ends human_decision suppression; unchanged or unreadable keeps it" "$status"
	return 0
}

test_supervisor_prompt_contract() {
	local cycle="${SCRIPT_DIR}/pulse-wrapper-cycle-supervisor.sh" status=0 needle=""
	for needle in 'recovery-policy-helper.sh <repo>' 'reference/recovery-policy.md' \
		'outlier_hold, session_cap_split, brief_authority, scope_acceptance' 'Exit 3 or 1 means no policy authority' \
		'intake policy_remote' 'wake=human_decision' 'scope acceptances with wake=dependency_change' 'wake=brief_revision' \
		'Policy never grants credentials, permissions, spending, data imports, record merges or publication.'; do
		grep -qF -- "$needle" "$cycle" || status=1
	done
	print_result "supervisor prompt loads policy, limits authority to enabled actions, maps wakes" "$status"
	return 0
}

# GH#42618: apply-split with a stateful GitHub mock. State lives in files so
# subshell calls (command substitution, pipes) share it.
SPLIT_DIR="${TEST_ROOT}/split"
SPLIT_ACTION='{"session_budget":2,"conditions":["Budget spent"],"split_pattern":"One task per partition","issue_template":"Name remaining units.","labels":["auto-dispatch"]}'

eval "$(declare -f gh | sed '1s/^gh /_policy_gh /')"

gh() {
	if [[ "${1:-}" == api ]]; then
		case "$*" in
		"api repos/owner/repo/issues/7")
			jq -nc '{state:"open",assignees:[],number:7}'
			return 0
			;;
		"api repos/owner/repo/issues/7 --jq .body // \"\"")
			cat "${SPLIT_DIR}/parent-body" 2>/dev/null || true
			return 0
			;;
		"api --paginate repos/owner/repo/issues/7/comments?per_page=100")
			jq -s '.' "${SPLIT_DIR}/comments.jsonl"
			return 0
			;;
		"api repos/owner/repo/issues/7/dependencies/blocked_by")
			jq -s '.' "${SPLIT_DIR}/edges.jsonl"
			return 0
			;;
		"api repos/owner/repo/issues/7/dependencies/blocked_by --jq .[].id")
			jq -r '.id' "${SPLIT_DIR}/edges.jsonl"
			return 0
			;;
		"api -X POST repos/owner/repo/issues/7/dependencies/blocked_by -F issue_id="*)
			local all="$*"; jq -nc --argjson id "${all##*issue_id=}" '{id:$id,number:50,body:"<!-- aidevops:recovery-policy:session_cap_split:7 -->\nbody"}' >>"${SPLIT_DIR}/edges.jsonl"
			return 0
			;;
		"api repos/owner/repo/issues/50 --jq .id")
			printf '9050\n'
			return 0
			;;
		"api repos/owner/repo/issues/51 --jq .id")
			printf '9051\n'
			return 0
			;;
		"api repos/owner/repo/issues/"*" --jq .state")
			local all="$*" num=""
			num="${all#api repos/owner/repo/issues/}"
			num="${num%% *}"
			cat "${SPLIT_DIR}/state-${num}" 2>/dev/null || printf 'open\n'
			return 0
			;;
		"api -X GET search/issues"*)
			jq -nc '{items:[]}'
			return 0
			;;
		esac
	fi
	_policy_gh "$@"
	return $?
}

_split_reset() {
	rm -rf "$SPLIT_DIR"
	mkdir -p "$SPLIT_DIR"
	: >"${SPLIT_DIR}/comments.jsonl"
	: >"${SPLIT_DIR}/edges.jsonl"
	: >"${SPLIT_DIR}/calls.log"
	printf '## Remaining ledger rows\n- row 3\n' >"${SPLIT_DIR}/remaining.md"
	cat >"${SPLIT_DIR}/write.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${SPLIT_DIR}/calls.log"
if [[ "\$1 \$2" == "issue create" ]]; then
	printf 'https://github.com/owner/repo/issues/%s\n' "\$(cat "${SPLIT_DIR}/next-issue" 2>/dev/null || printf 50)"
elif [[ "\$1 \$2" == "issue comment" ]]; then
	while [[ \$# -gt 0 ]]; do
		[[ "\$1" == --body-file ]] && jq -nc --rawfile b "\$2" '{body:\$b}' >>"${SPLIT_DIR}/comments.jsonl"
		shift
	done
fi
exit 0
EOF
	cat >"${SPLIT_DIR}/record.sh" <<EOF
#!/usr/bin/env bash
printf 'record %s %s %s\n' "\$2" "\$3" "\$(cat)" >>"${SPLIT_DIR}/records.log"
exit 0
EOF
	: >"${SPLIT_DIR}/records.log"
	FIX_PUSH=true FIX_CONFIG="$POLICY_CONFIG"
	FIX_DOC=$(_policy_doc "{\"session_cap_split\": ${SPLIT_ACTION}}")
	return 0
}

_apply_split() {
	RP_GH_WRITE_HELPER="${SPLIT_DIR}/write.sh" RP_RECORD_HELPER="${SPLIT_DIR}/record.sh" \
		recovery_policy_apply_split owner/repo 7 --title "Split" --remaining-file "${SPLIT_DIR}/remaining.md" --merged-prs "11,12" >/dev/null
	return $?
}

_count() {
	grep -c -- "$1" "$2" || true
	return 0
}

test_apply_split() {
	local status=1
	_split_reset
	if _apply_split &&
		[[ "$(_count '^issue create' "${SPLIT_DIR}/calls.log")" -eq 1 ]] &&
		grep -q -- '--label tier:standard --label auto-dispatch' "${SPLIT_DIR}/calls.log" &&
		[[ "$(wc -l <"${SPLIT_DIR}/edges.jsonl")" -eq 1 ]] &&
		[[ "$(wc -l <"${SPLIT_DIR}/comments.jsonl")" -eq 1 ]] &&
		jq -e '.body | startswith("<!-- aidevops:recovery-policy:session_cap_split:7 -->\nSplit task: #50")' "${SPLIT_DIR}/comments.jsonl" >/dev/null &&
		grep -q 'dependency_change' "${SPLIT_DIR}/records.log"; then
		status=0
	fi
	print_result "apply-split creates split, edge, receipt and record" "$status"

	status=1
	if _apply_split &&
		[[ "$(_count '^issue create' "${SPLIT_DIR}/calls.log")" -eq 1 ]] &&
		[[ "$(wc -l <"${SPLIT_DIR}/edges.jsonl")" -eq 1 ]] &&
		[[ "$(wc -l <"${SPLIT_DIR}/comments.jsonl")" -eq 1 ]]; then
		status=0
	fi
	print_result "apply-split rerun skips the existing split (one split, edge, receipt)" "$status"

	# Partial run: split exists with its edge but no receipt and no record.
	status=1
	_split_reset
	jq -nc '{id:9050,number:50,body:"<!-- aidevops:recovery-policy:session_cap_split:7 -->\nbody"}' >"${SPLIT_DIR}/edges.jsonl"
	if _apply_split &&
		[[ "$(_count '^issue create' "${SPLIT_DIR}/calls.log")" -eq 0 ]] &&
		[[ "$(wc -l <"${SPLIT_DIR}/edges.jsonl")" -eq 1 ]] &&
		[[ "$(wc -l <"${SPLIT_DIR}/comments.jsonl")" -eq 1 ]] &&
		grep -q 'dependency_change' "${SPLIT_DIR}/records.log"; then
		status=0
	fi
	print_result "apply-split repairs missing receipt and record without duplicating the split" "$status"

	# GH#42652: a closed first split starts round 2 instead of being reused.
	status=1
	_split_reset
	jq -nc '{id:9050,number:50,body:"<!-- aidevops:recovery-policy:session_cap_split:7 -->\nbody"}' >"${SPLIT_DIR}/edges.jsonl"
	jq -nc '{body:"<!-- aidevops:recovery-policy:session_cap_split:7 -->\nSplit task: #50\n"}' >"${SPLIT_DIR}/comments.jsonl"
	printf 'closed\n' >"${SPLIT_DIR}/state-50"
	printf '51\n' >"${SPLIT_DIR}/next-issue"
	if _apply_split &&
		[[ "$(_count '^issue create' "${SPLIT_DIR}/calls.log")" -eq 1 ]] &&
		jq -e 'select(.body | startswith("<!-- aidevops:recovery-policy:session_cap_split:7:r2 -->\nSplit task: #51"))' "${SPLIT_DIR}/comments.jsonl" >/dev/null; then
		status=0
	fi
	print_result "apply-split ignores a closed split and files a round-2 split" "$status"

	# GH#42846: legacy split (brief-owner section + open edge, no marker) is reused.
	status=1
	_split_reset
	printf 'Intro\n<!-- aidevops:brief-owner-section id=session-cap-split-7 -->\nContinuation parts: #50\n<!-- /aidevops:brief-owner-section -->\nTrailing unrelated ref #40\n' >"${SPLIT_DIR}/parent-body"
	jq -nc '{id:9050,number:50,state:"open",body:"continuation"}' >"${SPLIT_DIR}/edges.jsonl"
	if _apply_split &&
		[[ "$(_count '^issue create' "${SPLIT_DIR}/calls.log")" -eq 0 ]] &&
		[[ "$(wc -l <"${SPLIT_DIR}/edges.jsonl")" -eq 1 ]] &&
		[[ "$(wc -l <"${SPLIT_DIR}/comments.jsonl")" -eq 1 ]] &&
		jq -e '.body | startswith("<!-- aidevops:recovery-policy:session_cap_split:7 -->\nSplit task: #50")' "${SPLIT_DIR}/comments.jsonl" >/dev/null; then
		status=0
	fi
	print_result "apply-split reuses a legacy unmarked split and posts only the receipt" "$status"

	# GH#42846: legacy lookup stops at closing brief-owner-section marker (ignores trailing #40).
	status=1
	_split_reset
	printf 'Intro\n<!-- aidevops:brief-owner-section id=session-cap-split-7 -->\nContinuation parts: #50\n<!-- /aidevops:brief-owner-section -->\nUnrelated open blocker #40\n' >"${SPLIT_DIR}/parent-body"
	printf '%s\n%s\n' \
		'{"id":9050,"number":50,"state":"closed","body":"continuation"}' \
		'{"id":9040,"number":40,"state":"open","body":"unrelated"}' >"${SPLIT_DIR}/edges.jsonl"
	printf '51\n' >"${SPLIT_DIR}/next-issue"
	if _apply_split &&
		[[ "$(_count '^issue create' "${SPLIT_DIR}/calls.log")" -eq 1 ]] &&
		jq -e '.body | startswith("<!-- aidevops:recovery-policy:session_cap_split:7 -->\nSplit task: #51")' "${SPLIT_DIR}/comments.jsonl" >/dev/null; then
		status=0
	fi
	print_result "apply-split ignores trailing open blockers outside closed legacy section" "$status"

	status=1
	_split_reset
	FIX_DOC=$(_policy_doc "{\"outlier_hold\": ${OUTLIER_ACTION}}")
	if ! _apply_split && [[ "$(_count '^issue create' "${SPLIT_DIR}/calls.log")" -eq 0 ]]; then
		status=0
	fi
	print_result "apply-split refuses when session_cap_split is not enabled" "$status"
	return 0
}

test_no_policy_is_distinct_and_unchanged
test_apply_split
test_conventional_fallback
test_enabled_action_loads_pinned
test_fail_closed_cases
test_cross_runner_seed_reason
test_cross_runner_seed_and_pending
test_record_wake_values
test_policy_change_ends_decision_suppression
test_supervisor_prompt_contract

printf '\n%d run, %d failed\n' "$TESTS_RUN" "$TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]] || exit 1
exit 0
