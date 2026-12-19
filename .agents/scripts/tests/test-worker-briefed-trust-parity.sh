#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# GH#36769: exercise both real merge entry points with local GitHub fixtures.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"
# shellcheck source=../full-loop-helper-merge.sh
source "${SCRIPT_DIR}/full-loop-helper-merge.sh"
# Match the full-loop entrypoint's readonly directory before cold-loading Pulse.
readonly SCRIPT_DIR
# shellcheck source=../pulse-merge.sh
source "${SCRIPT_DIR}/pulse-merge.sh"

TEST_ROOT=$(mktemp -d)
# Name the failing line when set -e aborts without an explicit FAIL assertion.
_suite_cleanup() {
	local rc=$?
	if [[ "$rc" -ne 0 ]]; then
		printf 'FAIL %s exited rc=%s near line %s (no assertion reported)\n' "$(basename "${BASH_SOURCE[0]}")" "$rc" "${_SUITE_LAST_LINE:-unknown}" >&2
	fi
	rm -rf "$TEST_ROOT"
	return "$rc"
}
trap '_SUITE_LAST_LINE=$LINENO' ERR
trap _suite_cleanup EXIT
LOGFILE="${TEST_ROOT}/pulse.log"
export TMPDIR="$TEST_ROOT"
export PULSE_T2449_BLOCK_STATE_DIR="${TEST_ROOT}/t2449-blocks"
AIDEVOPS_TRUSTED_AUTHORS_CONF="${TEST_ROOT}/no-allowlist"
unset AIDEVOPS_HEADLESS Claude_HEADLESS GITHUB_ACTIONS WORKER_SESSION_KEY
FULL_LOOP_HEADLESS=true
AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=1
ISSUE_ASSOC=CONTRIBUTOR
ISSUE_LOGIN=outsider
ISSUE_PERMISSION="read"
ISSUE_STATE=open
ISSUE_LABELS='[]'
ISSUE_TYPE=User
ISSUE_TITLE='Generated service sync'
ISSUE_BODY=''
PR_BODY='Resolves #42'
PR_LABELS='[{"name":"origin:worker"}]'
CRYPTO_APPROVED=0
USER_API_FAIL=0
PR_API_FAIL=0
PR_BODY_ONLY_FAIL=0
WRITER_LOGIN=runner
SYNC_HEAD=""
PR_FILES='[{"filename":".agents/scripts/example.sh","status":"modified"}]'
PR_FILES_API_FAIL=0
SERVICES_HEAD_AFTER=""
ROUTINE_META=""
ROUTINE_HEAD_CONTENT=""
ROUTINE_BASE_CONTENT=""
ROUTINE_TEMPLATE_CONTENT=""
REPOS_JSON="${TEST_ROOT}/repos.json"
ROUTINE_TREE_MODE=100644
ROUTINE_TREE_TRUNCATED=false
ROUTINE_REF_STATUS=ahead
ROUTINE_PIN_BASE=""
ROUTINE_PIN_HEAD=""
ROUTINE_PIN_STATUS=ahead
ROUTINE_HEAD=1111111111111111111111111111111111111111
ROUTINE_BASE=2222222222222222222222222222222222222222
ROUTINE_MERGE_BASE="$ROUTINE_BASE"

# Recursive tree fixture: one entry per changed path. README/workflow entries
# point at the fixture blob for that commit; other outputs get a stable ID.
routine_tree_fixture() {
	local content="$1" files="$2" sha=""
	[[ -z "$content" ]] || sha=$(jq -r '.sha' <<<"$content")
	jq -n --argjson files "$files" --arg sha "${sha:-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}" \
		--arg mode "$ROUTINE_TREE_MODE" --argjson truncated "$ROUTINE_TREE_TRUNCATED" \
		'{truncated:$truncated,tree:[$files[] | {path:.filename,type:"blob",mode:$mode,
		 sha:(if .filename == "README.md" or .filename == "docs/assets/star-history.svg" or (.filename | startswith(".github/workflows/") and endswith(".yml") and . != ".github/workflows/evil.yml")
		  then $sha else "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" end)}]}'
	return 0
}

# No network calls: any unexpected gh request fails rather than reaching GitHub.
gh() {
	local endpoint="" filter="" arg="" previous="" payload=""
	for arg in "$@"; do
		[[ "$previous" != "--jq" ]] || filter="$arg"
		case "$arg" in repos/* | user) endpoint="$arg" ;; esac
		previous="$arg"
	done
	case "$endpoint" in
	user)
		[[ "$USER_API_FAIL" == 0 ]] || return 1
		payload='{"login":"runner"}'
		;;
	*/comments*)
		payload=$(jq -s '.' "${TEST_ROOT}/comments.jsonl")
		payload="[$payload]"
		;;
	*/collaborators/*/permission) payload=$(jq -n --arg p "$ISSUE_PERMISSION" '{permission:$p}') ;;
	repos/owner/repo/pulls/100/files*)
		[[ "$PR_FILES_API_FAIL" == 0 ]] || return 1
		if [[ -n "$SERVICES_HEAD_AFTER" ]]; then touch "${TEST_ROOT}/services-files-read"; fi
		payload="$PR_FILES"
		;;
	repos/owner/repo/pulls/100)
		[[ "${SERVICES_HEAD_FAIL:-0}" == 0 ]] || return 1
		payload="$ROUTINE_META"
		[[ -n "$payload" ]] || payload='{"head":{"sha":"0123456789abcdef0123456789abcdef01234567"},"base":{"sha":"2222222222222222222222222222222222222222"}}'
		if [[ -n "$SERVICES_HEAD_AFTER" && -f "${TEST_ROOT}/services-files-read" ]]; then
			payload=$(jq -n --arg sha "$SERVICES_HEAD_AFTER" '{head:{sha:$sha}}')
		fi
		if [[ "${SERVICES_HEAD_RACE:-0}" == 1 ]]; then
			local reads=0
			[[ ! -f "${TEST_ROOT}/head-reads" ]] || read -r reads <"${TEST_ROOT}/head-reads"
			reads=$((reads + 1))
			printf '%s\n' "$reads" >"${TEST_ROOT}/head-reads"
			if [[ "$((reads % 2))" == 0 ]]; then
				payload='{"head":{"sha":"3333333333333333333333333333333333333333"}}'
			fi
		fi
		;;
	# Only SHA-pinned reads are answered: an unpinned diff read fails the test.
	repos/owner/repo/compare/2222222222222222222222222222222222222222...0123456789abcdef0123456789abcdef01234567'?per_page=1')
		[[ "$PR_FILES_API_FAIL" == 0 ]] || return 1
		if [[ -n "$SERVICES_HEAD_AFTER" ]]; then touch "${TEST_ROOT}/services-files-read"; fi
		payload=$(jq -n --argjson files "${SERVICES_PINNED_FILES:-$PR_FILES}" '{files:$files}')
		;;
	repos/owner/repo/compare/"${ROUTINE_BASE}...${ROUTINE_HEAD}?per_page=1")
		[[ "$PR_FILES_API_FAIL" == 0 ]] || return 1
		payload=$(jq -n --argjson files "$PR_FILES" --arg mb "$ROUTINE_MERGE_BASE" \
			'{merge_base_commit:{sha:$mb},files:$files}')
		;;
	repos/owner/repo/git/blobs/*)
		payload="$ROUTINE_BASE_CONTENT"
		[[ "$endpoint" != */"$(jq -r .sha <<<"$ROUTINE_HEAD_CONTENT")" ]] || payload="$ROUTINE_HEAD_CONTENT"
		;;
	repos/marcusquinn/aidevops/compare/*...main)
		payload=$(jq -n --arg status "$ROUTINE_REF_STATUS" '{status:$status}')
		;;
	# GH#39830: only the base-pin...head-pin direction is answered.
	repos/marcusquinn/aidevops/compare/"${ROUTINE_PIN_BASE}...${ROUTINE_PIN_HEAD}")
		[[ -n "$ROUTINE_PIN_BASE" ]] || return 1
		payload=$(jq -n --arg status "$ROUTINE_PIN_STATUS" '{status:$status}')
		;;
	repos/owner/repo/git/trees/"$ROUTINE_HEAD"'?recursive=1')
		payload=$(routine_tree_fixture "$ROUTINE_HEAD_CONTENT" "$PR_FILES")
		;;
	repos/owner/repo/git/trees/"$ROUTINE_MERGE_BASE"'?recursive=1')
		payload=$(routine_tree_fixture "$ROUTINE_BASE_CONTENT" \
			'[{"filename":"README.md"},{"filename":".github/workflows/loc-badge.yml"},{"filename":".github/workflows/review-bot-gate.yml"}]')
		;;
	repos/owner/repo/issues/42)
		payload=$(jq -n --arg assoc "$ISSUE_ASSOC" --arg login "$ISSUE_LOGIN" --arg state "$ISSUE_STATE" \
			--argjson labels "$ISSUE_LABELS" \
			--arg type "$ISSUE_TYPE" --arg title "$ISSUE_TITLE" --arg body "$ISSUE_BODY" \
			'{number:42,author_association:$assoc,user:{login:$login,type:$type},state:$state,labels:$labels,title:$title,body:$body}')
		;;
	repos/marcusquinn/aidevops/contents/.agents/templates/workflows/*) payload="$ROUTINE_TEMPLATE_CONTENT" ;;
	repos/owner/repo) payload='{"permissions":{"push":true},"default_branch":"main"}' ;;
	*) printf 'Unexpected gh call: %s\n' "$*" >&2; return 1 ;;
	esac
	if [[ -n "$filter" ]]; then jq -r "$filter" <<<"$payload"; else printf '%s\n' "$payload"; fi
	return 0
}

gh_pr_view() {
	local arg="" previous="" filter="" payload="" body="$PR_BODY"
	[[ "$PR_API_FAIL" == 0 ]] || return 1
	if [[ "${TEST_STALE_CACHE:-0}" == 1 && "${AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE:-0}" != 1 ]]; then
		body=$'Resolves #42\nResolves #43'
	fi
	for arg in "$@"; do
		[[ "$previous" != "--jq" ]] || filter="$arg"
		previous="$arg"
	done
	[[ "$PR_BODY_ONLY_FAIL" != 1 || -z "$filter" ]] || return 1
	payload=$(jq -n --arg body "$body" --argjson labels "$PR_LABELS" '{body:$body,labels:$labels,isDraft:false,headRefOid:"fixture-head"}')
	if [[ -n "$filter" ]]; then jq -r "$filter" <<<"$payload"; else printf '%s\n' "$payload"; fi
	return 0
}

gh_issue_comment() {
	local arg="" previous="" body_file=""
	for arg in "$@"; do
		[[ "$previous" != "--body-file" ]] || body_file="$arg"
		previous="$arg"
	done
	jq -n --rawfile body "$body_file" --arg login "$WRITER_LOGIN" '{user:{login:$login},body:$body}' >>"${TEST_ROOT}/comments.jsonl"
	return 0
}

_issue_has_verified_crypto_approval() {
	[[ "$CRYPTO_APPROVED" == 1 ]] && return 0
	return 1
}

_pulse_is_trusted_issue_sync_pr() {
	local head_sha="$3"
	[[ "$SYNC_HEAD" == "$head_sha" ]] && return 0
	return 1
}

expect_parity() {
	local expected="$1" name="$2" deterministic=0 full_loop=0
	local linked_issue="${3-42}"
	rm -f "${TEST_ROOT}/services-files-read"
	_attempt_worker_briefed_auto_merge 100 owner/repo origin:worker false "$linked_issue" || deterministic=$?
	rm -f "${TEST_ROOT}/services-files-read"
	_merge_worker_briefed_trust_gate 100 owner/repo 1 || full_loop=$?
	[[ "$deterministic" == "$expected" && "$full_loop" == "$expected" ]] || {
		printf 'FAIL %s: deterministic=%s full-loop=%s\n' "$name" "$deterministic" "$full_loop" >&2
		return 1
	}
	printf 'PASS %s\n' "$name"
	return 0
}

: >"${TEST_ROOT}/comments.jsonl"
expect_parity 1 'external issue denied even with headless --admin'
WORKER_SESSION_KEY=supervisor-pulse
FULL_LOOP_HEADLESS=false
expect_parity 1 'supervisor denied even with --admin and no headless flag'
unset WORKER_SESSION_KEY
FULL_LOOP_HEADLESS=true
ISSUE_ASSOC=OWNER
expect_parity 0 'owner issue allowed'
TEST_STALE_CACHE=1
[[ "$(worker_briefed_trust_verdict 100 owner/repo)" == deny:* ]]
_merge_worker_briefed_trust_gate 100 owner/repo 0
unset TEST_STALE_CACHE
printf 'PASS full-loop trust gate bypasses stale ambiguous PR body\n'
PR_BODY_ONLY_FAIL=1
[[ "$(worker_briefed_trust_verdict 100 owner/repo)" == allow ]]
PR_BODY='For #42'
[[ "$(worker_briefed_trust_verdict 100 owner/repo)" == allow ]]
printf 'PASS closing and explicit references use the same metadata body without a second body read\n'
PR_BODY_ONLY_FAIL=0
PR_BODY='Resolves #42'
# GH#42648: origin:worker-takeover honors AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0
# across both worker_briefed_trust_verdict and _merge_worker_briefed_trust_gate,
# while preserving flag-on allow behavior.
PR_LABELS='[{"name":"origin:worker-takeover"},{"name":"status:in-review"}]'
PR_BODY='For #42'
AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0
takeover_verdict=""
takeover_rc=0
takeover_verdict=$(worker_briefed_trust_verdict 100 owner/repo) || takeover_rc=$?
[[ "$takeover_rc" -ne 0 && "$takeover_verdict" == "deny:AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0 (t2449)" ]]
if _merge_worker_briefed_trust_gate 100 owner/repo 1 >"${TEST_ROOT}/takeover-flag-off.log" 2>&1; then
	printf 'FAIL origin:worker-takeover allowed in full-loop when AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0\n' >&2
	exit 1
fi
grep -q 'AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0' "${TEST_ROOT}/takeover-flag-off.log"
AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=1
[[ "$(worker_briefed_trust_verdict 100 owner/repo)" == allow ]]
_merge_worker_briefed_trust_gate 100 owner/repo 1
PR_LABELS='[{"name":"origin:worker"}]'
PR_BODY='Resolves #42'
printf 'PASS origin:worker-takeover respects AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0 across Pulse and full-loop (GH#42648)\n'
# GH#43332: when AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE is unset in process env,
# Pulse and full-loop must both honor AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0 set
# in ~/.config/aidevops/credentials.sh (including multi-tenant loaders) via safe
# non-executing parsing, without invoking gopass, while explicit env still wins.
(
	gh43332_home="${TEST_ROOT}/gh43332-home"
	gh43332_bin="${TEST_ROOT}/gh43332-bin"
	mkdir -p "${gh43332_home}/.config/aidevops" "${gh43332_bin}"
	cat >"${gh43332_bin}/gopass" <<'GOPASSEOF'
#!/usr/bin/env bash
printf 'gopass-invoked\n' >"${GOPASS_SENTINEL_FILE}"
exit 1
GOPASSEOF
	chmod +x "${gh43332_bin}/gopass"
	export HOME="$gh43332_home"
	export PATH="${gh43332_bin}:${PATH}"
	export GOPASS_SENTINEL_FILE="${TEST_ROOT}/gh43332-gopass-called"
	unset AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE
	cat >"${gh43332_home}/.config/aidevops/credentials.sh" <<'CREDEOF'
export AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0
export UNRELATED_SECRET="do-not-leak"
export MALFORMED_LINE=bad >"${HOME}/should-not-exist"
CREDEOF
	chmod 600 "${gh43332_home}/.config/aidevops/credentials.sh"
	# 1. origin:worker denied across both Pulse and full-loop when env is unset
	PR_LABELS='[{"name":"origin:worker"}]'
	PR_BODY='Resolves #42'
	expect_parity 1 'credentials.sh AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0 denies origin:worker when env unset (GH#43332)'
	if _merge_worker_briefed_trust_gate 100 owner/repo 1 >"${TEST_ROOT}/gh43332-worker.log" 2>&1; then
		printf 'FAIL credentials.sh flag=0 allowed origin:worker in full-loop\n' >&2
		exit 1
	fi
	grep -q 'Merge blocked by t2449: AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0 (t2449)' "${TEST_ROOT}/gh43332-worker.log"
	# 2. origin:worker-takeover also denied when env is unset
	PR_LABELS='[{"name":"origin:worker-takeover"}]'
	PR_BODY='For #42'
	gh43332_verdict=""
	gh43332_rc=0
	gh43332_verdict=$(worker_briefed_trust_verdict 100 owner/repo) || gh43332_rc=$?
	[[ "$gh43332_rc" -ne 0 && "$gh43332_verdict" == "deny:AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0 (t2449)" ]]
	if _merge_worker_briefed_trust_gate 100 owner/repo 1 >"${TEST_ROOT}/gh43332-takeover.log" 2>&1; then
		printf 'FAIL credentials.sh flag=0 allowed origin:worker-takeover in full-loop\n' >&2
		exit 1
	fi
	grep -q 'AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0' "${TEST_ROOT}/gh43332-takeover.log"
	# Malformed line must not have been executed, unrelated secret must not leak into shell
	[[ ! -e "${gh43332_home}/should-not-exist" ]]
	[[ -z "${UNRELATED_SECRET:-}" ]]
	# 3. Explicit process env =1 overrides credentials.sh =0
	PR_LABELS='[{"name":"origin:worker"}]'
	PR_BODY='Resolves #42'
	AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=1 expect_parity 0 'explicit env =1 overrides credentials.sh =0 (GH#43332)'
	# 4. Multi-tenant loader credentials.sh also honored without execution
	mkdir -p "${gh43332_home}/.config/aidevops/tenants/default"
	printf 'export AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE="0"\n' >"${gh43332_home}/.config/aidevops/tenants/default/credentials.sh"
	printf 'source "%s/.config/aidevops/tenants/default/credentials.sh"\n' "$gh43332_home" >"${gh43332_home}/.config/aidevops/credentials.sh"
	expect_parity 1 'multi-tenant credentials.sh =0 denies origin:worker when env unset (GH#43332)'
	# 5. Unset in both env and credentials.sh defaults to 1 without calling gopass
	: >"${gh43332_home}/.config/aidevops/credentials.sh"
	expect_parity 0 'unset in env and credentials.sh defaults to allow without gopass (GH#43332)'
	[[ ! -e "${GOPASS_SENTINEL_FILE}" ]]
) || exit 1
printf 'PASS credentials.sh fallback and precedence verified across Pulse and full-loop (GH#43332)\n'
ISSUE_ASSOC=COLLABORATOR
ISSUE_PERMISSION="write"
expect_parity 0 'live write authority allowed'
ISSUE_PERMISSION="read"
CRYPTO_APPROVED=1
expect_parity 0 'verified crypto approval allowed'
CRYPTO_APPROVED=0
ISSUE_ASSOC=OWNER
PR_BODY='For #42'
expect_parity 0 'open non-parent For reference allowed'
ISSUE_STATE=closed
expect_parity 1 'closed non-closing reference denied'
ISSUE_STATE=open
ISSUE_LABELS='[{"name":"parent-task"}]'
expect_parity 1 'non-closing parent reference denied'
_merge_worker_briefed_trust_gate 100 owner/repo 0 >"${TEST_ROOT}/parent-code.log" 2>&1 || true
grep -q 'only eligible for a planning checkpoint' "${TEST_ROOT}/parent-code.log"
printf 'PASS parent code diff refusal names the planning-checkpoint policy\n'
# GH#36922: planning checkpoints for an open parent use the same guarded route.
PR_FILES='[{"filename":"TODO.md","status":"modified"},{"filename":"todo/tasks/t1-brief.md","status":"added"}]'
expect_parity 0 'trusted parent planning checkpoint allowed'
ISSUE_ASSOC=CONTRIBUTOR
expect_parity 1 'untrusted parent planning checkpoint denied'
ISSUE_ASSOC=OWNER
PR_FILES_API_FAIL=1
expect_parity 1 'parent planning file metadata failure denied'
_merge_worker_briefed_trust_gate 100 owner/repo 0 >"${TEST_ROOT}/parent-meta.log" 2>&1 || true
grep -q 'linked issue metadata unavailable: PR #100 file list' "${TEST_ROOT}/parent-meta.log"
printf 'PASS metadata failure is distinct from parent-link policy refusal\n'
PR_FILES_API_FAIL=0
PR_FILES='[{"filename":".agents/scripts/example.sh","status":"modified"}]'
ISSUE_LABELS='[]'
PR_BODY=$'Routine r004 scheduled content update\n\nRef #42'
ISSUE_LABELS='[{"name":"routine-tracking"},{"name":"persistent"},{"name":"no-auto-dispatch"}]'
expect_parity 0 'routine without a task issue allowed through maintainer tracking anchor'
ISSUE_ASSOC=CONTRIBUTOR
expect_parity 1 'routine tracking labels cannot authorize an untrusted anchor author'
ISSUE_ASSOC=OWNER
PR_BODY='Routine r004 scheduled content update; TODO.md SOP only'
expect_parity 1 'routine entry without an anchor reference is not merge authority' ''
ISSUE_LABELS='[]'
PR_BODY='Resolves #42'
ISSUE_ASSOC=CONTRIBUTOR
ISSUE_LOGIN='github-actions[bot]'
expect_parity 1 'workflow bot remains denied and gets a decision'
expect_parity 1 'repeated workflow-bot denial does not duplicate comment'
[[ "$(jq -s 'length' "${TEST_ROOT}/comments.jsonl")" == 1 ]]
jq -es '.[0].body | contains("aidevops approve issue 42")' "${TEST_ROOT}/comments.jsonl" >/dev/null
printf 'PASS exactly one workflow-bot decision with the approval command\n'

# GH#40239: the scoped services-sync brief is admitted identically by Pulse and
# full-loop; any deviation in issue shape or diff scope keeps the bot denied.
ISSUE_TYPE=Bot
ISSUE_TITLE='Sync site services list with upstream aidevops (a1b2c3d)'
ISSUE_LABELS='[{"name":"origin:worker"},{"name":"auto-dispatch"}]'
ISSUE_BODY=$'Sync the list.\n\n<!-- aidevops:generator=services-sync-check -->'
WORKER_BRIEFED_EXPECTED_HEAD=0123456789abcdef0123456789abcdef01234567
FULL_LOOP_EXPECTED_PR_HEAD_SHA="$WORKER_BRIEFED_EXPECTED_HEAD"
PR_FILES='[{"filename":"data/services-sync.json","status":"modified"}]'
expect_parity 0 'services-sync brief with json-only diff allowed on both paths'
SERVICES_PINNED_FILES='[{"filename":"outside.html","status":"modified"}]'
expect_parity 1 'services-sync A-B-A live head cannot substitute in-scope files for pinned diff'
unset SERVICES_PINNED_FILES
unset WORKER_BRIEFED_EXPECTED_HEAD
expect_parity 0 'services-sync full-loop pin alone binds scope on both paths'
FULL_LOOP_EXPECTED_PR_HEAD_SHA=3333333333333333333333333333333333333333
expect_parity 1 'services-sync full-loop pin mismatch denied on both paths'
WORKER_BRIEFED_EXPECTED_HEAD="$FULL_LOOP_EXPECTED_PR_HEAD_SHA"
expect_parity 1 'services-sync Pulse pin mismatch denied on both paths'
unset WORKER_BRIEFED_EXPECTED_HEAD FULL_LOOP_EXPECTED_PR_HEAD_SHA
expect_parity 1 'services-sync missing pin denied on both paths'
# GH#41322: the merge pass holds the pin only in a dynamic-scope local.
merge_pass_verdict() {
	local expected_head_sha="$1" rc=0
	_attempt_worker_briefed_auto_merge 100 owner/repo origin:worker false 42 || rc=$?
	return "$rc"
}
merge_pass_rc=0
merge_pass_verdict 0123456789abcdef0123456789abcdef01234567 || merge_pass_rc=$?
[[ "$merge_pass_rc" == 0 ]] || {
	printf 'FAIL services-sync merge-pass local pin allowed (rc=%s)\n' "$merge_pass_rc" >&2
	exit 1
}
printf 'PASS services-sync merge-pass local pin allowed\n'
merge_pass_rc=0
merge_pass_verdict "" || merge_pass_rc=$?
[[ "$merge_pass_rc" == 1 ]] || {
	printf 'FAIL services-sync merge-pass empty pin must deny (rc=%s)\n' "$merge_pass_rc" >&2
	exit 1
}
printf 'PASS services-sync merge-pass empty pin denied\n'
_merge_worker_briefed_gate_pinned 100 owner/repo 1
[[ "$FULL_LOOP_EXPECTED_PR_HEAD_SHA" == 0123456789abcdef0123456789abcdef01234567 ]]
printf 'PASS services-sync scope publishes the verified head as the full-loop merge pin\n'
WORKER_BRIEFED_EXPECTED_HEAD=0123456789abcdef0123456789abcdef01234567
FULL_LOOP_EXPECTED_PR_HEAD_SHA="$WORKER_BRIEFED_EXPECTED_HEAD"
SERVICES_HEAD_RACE=1
expect_parity 1 'services-sync head changes during scope read denied on both paths'
SERVICES_HEAD_RACE=0
SERVICES_HEAD_FAIL=1
expect_parity 1 'services-sync head read failure denied on both paths'
SERVICES_HEAD_FAIL=0
PR_FILES='[{"filename":"index.html\ndata/services-sync.json","status":"modified"}]'
expect_parity 1 'services-sync newline-containing filename denied on both paths'
PR_FILES='[{"filename":"data/services-sync.json","status":"modified"},{"filename":"index.html","status":"modified"}]'
expect_parity 0 'services-sync brief with index.html and json diff allowed on both paths'
SERVICES_HEAD_AFTER=malformed
expect_parity 1 'services-sync malformed head after file read denied'
SERVICES_HEAD_AFTER=""
PR_FILES='[{"filename":"data/services-sync.json","status":"modified"},{"filename":".agents/scripts/example.sh","status":"modified"}]'
expect_parity 1 'services-sync brief with an out-of-scope file denied on both paths'
PR_FILES='[{"filename":"data/services-sync.json","status":"renamed","previous_filename":"x.json"}]'
expect_parity 1 'services-sync brief with a rename denied on both paths'
PR_FILES='[{"filename":"data/services-sync.json","status":"modified"}]'
PR_FILES_API_FAIL=1
expect_parity 1 'services-sync file list API failure denied on both paths'
PR_FILES_API_FAIL=0
ISSUE_TYPE=User
expect_parity 1 'services-sync shape from a non-bot account denied on both paths'
ISSUE_TYPE=Bot
ISSUE_LOGIN=outsider
expect_parity 1 'services-sync shape from a different login denied on both paths'
ISSUE_LOGIN='github-actions[bot]'
ISSUE_BODY='Sync the list without the generator marker'
expect_parity 1 'services-sync shape without the generator marker denied on both paths'
ISSUE_TYPE=User
ISSUE_TITLE='Generated service sync'
ISSUE_LABELS='[]'
ISSUE_BODY=''
PR_FILES='[{"filename":".agents/scripts/example.sh","status":"modified"}]'
printf 'PASS services-sync scoped trust has Pulse and full-loop parity\n'
unset WORKER_BRIEFED_EXPECTED_HEAD FULL_LOOP_EXPECTED_PR_HEAD_SHA

: >"${TEST_ROOT}/comments.jsonl"
USER_API_FAIL=1
WRITER_LOGIN='github-actions[bot]'
expect_parity 1 'installation token without user endpoint records bot decision'
expect_parity 1 'installation token deduplicates its bot decision'
[[ "$(jq -s 'length' "${TEST_ROOT}/comments.jsonl")" == 1 ]]
USER_API_FAIL=0
WRITER_LOGIN=runner
PR_API_FAIL=1
if _merge_worker_briefed_trust_gate 100 owner/repo 1 >/dev/null 2>&1; then
	printf 'FAIL missing PR metadata allowed merge\n' >&2
	exit 1
fi
PR_API_FAIL=0
PR_LABELS=null
if _merge_worker_briefed_trust_gate 100 owner/repo 1 >/dev/null 2>&1; then
	printf 'FAIL malformed PR labels allowed merge\n' >&2
	exit 1
fi
PR_LABELS='[{"name":"origin:worker"}]'
printf 'PASS missing/malformed PR metadata fails closed\n'

# Prove cmd_merge exits before pre-merge/native/admin transport on denial.
_merge_handle_already_merged_provenance() { return 2; }
_merge_check_closing_guards() { return 0; }
_merge_pre_merge_gate_with_admission_retry() { printf 'unexpected gate\n' >>"${TEST_ROOT}/transport"; return 0; }
_merge_execute() { printf 'unexpected merge\n' >>"${TEST_ROOT}/transport"; return 1; }
if cmd_merge 100 owner/repo --admin >"${TEST_ROOT}/command.log" 2>&1; then
	printf 'FAIL cmd_merge accepted untrusted issue\n' >&2
	exit 1
fi
if [[ -e "${TEST_ROOT}/transport" ]]; then
	printf 'FAIL cmd_merge reached merge transport before the t2449 denial\n' >&2
	exit 1
fi
if ! grep -q 't2449/t3052' "${TEST_ROOT}/command.log"; then
	printf 'FAIL cmd_merge denial lacked t2449/t3052 reason; log: %s\n' "$(tr '\n' ' ' <"${TEST_ROOT}/command.log")" >&2
	exit 1
fi
printf 'PASS cmd_merge denies with t2449 reason before any merge/admin fallback\n'

FULL_LOOP_HEADLESS=false
_merge_worker_briefed_trust_gate 100 owner/repo 1 >"${TEST_ROOT}/override.log" 2>&1
grep -q 'Explicit interactive --admin overrides t2449' "${TEST_ROOT}/override.log"
if _merge_worker_briefed_trust_gate 100 owner/repo 0 >/dev/null 2>&1; then
	printf 'FAIL implicit interactive override\n' >&2
	exit 1
fi
printf 'PASS interactive override requires explicit --admin and is logged\n'

FULL_LOOP_HEADLESS=true
PR_BODY='Generated Issue Sync PR without a linked issue'
SYNC_HEAD=fixture-head
_merge_worker_briefed_trust_gate 100 owner/repo 0
SYNC_HEAD=stale-head
if _merge_worker_briefed_trust_gate 100 owner/repo 0 >/dev/null 2>&1; then
	printf 'FAIL stale Issue Sync trust evidence bypassed linked issue gate\n' >&2
	exit 1
fi
printf 'PASS existing exact-head Issue Sync exception retained; stale head denied\n'

# Exercise the actual anchor creation path in a fresh shell (SCRIPT_DIR above is
# readonly). Fixtures deny unexpected network calls, including label failures.
bash -s -- "$SCRIPT_DIR" "$TEST_ROOT" <<'ANCHOR_TEST'
set -euo pipefail
source "$1/routine-log-helper.sh"
export FIXTURE_ROOT="$2"
CRON_BASE="$FIXTURE_ROOT/cron"
gh() {
	local command="$1" endpoint="${2:-}"
	case "$command:$endpoint" in
	api:repos/owner/repo/labels/*) return 1 ;;
	label:create) printf '%s\n' "$3" >>"$FIXTURE_ROOT/labels" ;;
	*) printf 'Unexpected gh call: %s\n' "$*" >&2; return 1 ;;
	esac
	return 0
}
# Missing labels are created by a label-sync-helper.sh subprocess; export the
# fixture so that child cannot reach the real gh CLI.
export -f gh
gh_create_issue() {
	local args="$*" arg="" previous="" body_file=""
	for arg in "$@"; do
		[[ "$previous" != --body-file ]] || body_file="$arg"
		previous="$arg"
	done
	[[ -f "$body_file" ]] || return 1
	[[ "$args" == *'--label persistent'* && "$args" == *'--label no-auto-dispatch'* ]] || return 1
	grep -q 'persistent tracking anchor' "$body_file" || return 1
	printf 'https://github.com/owner/repo/issues/42\n'
	return 0
}
cmd_create_issue r004 --repo owner/repo --title 'r004: Content update' >/dev/null
[[ "$(_get_state_field r004 issue_number)" == 42 ]]
[[ "$(wc -l <"$FIXTURE_ROOT/labels")" -eq 4 ]]
printf 'PASS routine setup provisions labels and creates a persistent non-dispatchable anchor\n'
gh() { return 1; }
export -f gh
if _create_github_issue owner/repo 'r004: Content update' body >/dev/null 2>&1; then
	printf 'FAIL label provisioning failure allowed issue creation\n' >&2
	exit 1
fi
printf 'PASS label provisioning failure prevents anchor creation\n'
ANCHOR_TEST

# GH#39785: exercise the actual shared scope predicate through both merge paths.
PR_BODY='<!-- aidevops:routine-pr:badges-sync -->'
ISSUE_PERMISSION="write"
PR_FILES='[{"filename":"docs/metrics/repo-metrics.json","status":"modified"}]'
ROUTINE_META=$(jq -n --arg body "$PR_BODY" '{state:"open",draft:false,body:$body,
 labels:[{name:"origin:worker"}],user:{login:"runner"},changed_files:1,
 head:{ref:"chore/badges-sync-123",sha:"1111111111111111111111111111111111111111",repo:{full_name:"owner/repo"}},
 base:{sha:"2222222222222222222222222222222222222222",repo:{full_name:"owner/repo"}}}')
valid_meta="$ROUTINE_META"
expect_parity 0 'badges marker with verified scope and no anchor admitted' ''
# The verdict binds the merge to the admitted head on both paths.
WORKER_BRIEFED_EXPECTED_HEAD=3333333333333333333333333333333333333333 \
	expect_parity 1 'routine verdict for a different Pulse-pinned head denied' ''
unset FULL_LOOP_EXPECTED_PR_HEAD_SHA
_merge_worker_briefed_gate_pinned 100 owner/repo 0
[[ "$FULL_LOOP_EXPECTED_PR_HEAD_SHA" == "$ROUTINE_HEAD" ]]
FULL_LOOP_EXPECTED_PR_HEAD_SHA=3333333333333333333333333333333333333333
if _merge_worker_briefed_gate_pinned 100 owner/repo 0 2>/dev/null; then exit 1; fi
unset FULL_LOOP_EXPECTED_PR_HEAD_SHA
printf 'PASS routine admission publishes the admitted head as the full-loop merge pin\n'
for mutation in '.head.repo.full_name="outsider/fork"' '.head.ref="feature/forged"' \
	'.changed_files=100' '.changed_files=2' '.head.sha="missing"' \
	'.labels += [{name:"hold-for-review"}]' '.draft=true' \
	'.body += "\n<!-- aidevops:routine-pr:unknown\n -->"'; do
	ROUTINE_META=$(jq "$mutation" <<<"$valid_meta")
	expect_parity 1 "routine metadata denied: $mutation" ''
done
ROUTINE_META="$valid_meta"
ISSUE_PERMISSION="read"
expect_parity 1 'read-only routine author denied' ''
ISSUE_PERMISSION="write"
PR_FILES_API_FAIL=1
expect_parity 1 'routine file API failure denied' ''
PR_FILES_API_FAIL=0
for path in .github/workflows/evil.yml src/evil.sh; do
	PR_FILES=$(jq -n --arg path "$path" '[{filename:$path,status:"modified"}]')
	expect_parity 1 "out-of-scope routine path denied: $path" ''
done
PR_FILES='[{"filename":"docs/metrics/x","status":"renamed","previous_filename":"src/x"}]'
expect_parity 1 'routine rename denied' ''
PR_FILES='[{"filename":"README.md\nREADME.md","status":"added"}]'
expect_parity 1 'newline filename denied before line conversion' ''
PR_FILES='[{"filename":"docs/metrics/x","status":"modified"}]'
ROUTINE_TREE_MODE=120000
expect_parity 1 'symlinked metrics output denied by pinned head tree' ''
ROUTINE_TREE_MODE=100644
PR_BODY='<!-- aidevops:routine-pr:unknown -->'
ROUTINE_META=$(jq --arg body "$PR_BODY" '.body=$body' <<<"$valid_meta")
expect_parity 1 'unknown routine marker denied' ''
PR_BODY='<!-- aidevops:routine-pr:badges-sync -->'
ROUTINE_META="$valid_meta"

content_fixture() {
	local text="$1" data="" sha=""
	data=$(printf '%s' "$text" | base64 | tr -d '\n')
	sha=$(printf '%s' "$text" | git hash-object --stdin)
	jq -n --arg data "$data" --arg sha "$sha" --argjson size "$(printf '%s' "$text" | wc -c)" \
		'{type:"file",encoding:"base64",content:$data,sha:$sha,size:$size}'
	return 0
}
PR_FILES='[{"filename":"README.md","status":"modified"}]'
ROUTINE_BASE_CONTENT=$(content_fixture $'intro\n<!-- aidevops:badges:start -->old<!-- aidevops:badges:end -->\nend\n')
ROUTINE_HEAD_CONTENT=$(content_fixture $'intro\n<!-- aidevops:badges:start -->new<!-- aidevops:badges:end -->\nend\n')
expect_parity 0 'README badge-only edit admitted' ''
# The base tip advanced past the merge base: prose is compared at the merge base.
ROUTINE_MERGE_BASE=3333333333333333333333333333333333333333
expect_parity 0 'README badge-only edit admitted against merge base after base advanced' ''
ROUTINE_MERGE_BASE="$ROUTINE_BASE"
ROUTINE_TREE_MODE=120000
expect_parity 1 'README symlink denied by pinned head tree' ''
ROUTINE_TREE_MODE=100644
ROUTINE_TREE_TRUNCATED=true
expect_parity 1 'truncated tree evidence denied' ''
ROUTINE_TREE_TRUNCATED=false
ROUTINE_HEAD_CONTENT=$(content_fixture $'evil\n<!-- aidevops:badges:start -->new<!-- aidevops:badges:end -->\nend\n')
expect_parity 1 'README edit outside badge block denied' ''
ROUTINE_HEAD_CONTENT=$(content_fixture $'intro\n<!-- aidevops:badges:start -->new\nend\n')
expect_parity 1 'README missing end marker denied' ''
ROUTINE_HEAD_CONTENT=$(jq '.size=9999' <<<"$ROUTINE_BASE_CONTENT")
expect_parity 1 'truncated content denied' ''
ROUTINE_BASE_CONTENT=$(content_fixture $'# Project\n\nOriginal prose\n')
ROUTINE_HEAD_CONTENT=$(content_fixture $'# Project\n\n<!-- aidevops:badges:start -->new<!-- aidevops:badges:end -->\n\nOriginal prose\n')
expect_parity 0 'deterministic first badge block insertion admitted' ''
PR_FILES='[{"filename":".github/workflows/loc-badge.yml","status":"added"}]'
workflow=$(sed -E 's/@main$/@1111111111111111111111111111111111111111/; s/^(      aidevops_ref:).*$/\1 1111111111111111111111111111111111111111/' "$SCRIPT_DIR/../templates/workflows/loc-badge-caller.yml")
ROUTINE_HEAD_CONTENT=$(content_fixture "$workflow"$'\n')
expect_parity 0 'exact pinned workflow template admitted' ''
ROUTINE_REF_STATUS=diverged
expect_parity 1 'workflow ref not reachable from framework main denied' ''
ROUTINE_REF_STATUS=ahead
ROUTINE_HEAD_CONTENT=$(content_fixture "$workflow"$'\n# unexpected workflow content\n')
expect_parity 1 'modified workflow template denied' ''

# GH#39793: sync-workflows marker admission by exact trusted-ref re-rendering.
SYNC_SHA=1111111111111111111111111111111111111111
sync_render() {
	local name="$1" sha="$2" repo="${3:-marcusquinn/aidevops}"
	sed -E -e 's|^([[:space:]]*uses:[[:space:]]*)marcusquinn/aidevops(/\.github/workflows/[^@[:space:]]+)@[^[:space:]]+|\1'"$repo"'\2@'"$sha"'|' \
		-e 's|marcusquinn/aidevops(/\.github/workflows/[^[:space:]]+)|'"$repo"'\1|g' \
		-e 's|^(      aidevops_ref:).*$|\1 '"$sha"'|' "$SCRIPT_DIR/../templates/workflows/${name}-caller.yml"
	return 0
}
sync_template() {
	content_fixture "$(<"$SCRIPT_DIR/../templates/workflows/${1}-caller.yml")"$'\n'
	return 0
}
PR_BODY='<!-- aidevops:routine-pr:sync-workflows -->'
sync_meta=$(jq -n --arg body "$PR_BODY" '{state:"open",draft:false,body:$body,
 labels:[{name:"origin:worker"}],user:{login:"runner"},changed_files:1,
 head:{ref:"chore/workflow-sync-20261122",sha:"1111111111111111111111111111111111111111",repo:{full_name:"owner/repo"}},
 base:{ref:"main",sha:"2222222222222222222222222222222222222222",repo:{full_name:"owner/repo"}}}')
ROUTINE_META="$sync_meta"
rm -f "$REPOS_JSON"
PR_FILES='[{"filename":".github/workflows/review-bot-gate.yml","status":"added"}]'
ROUTINE_TEMPLATE_CONTENT=$(sync_template review-bot-gate)
ROUTINE_HEAD_CONTENT=$(content_fixture "$(sync_render review-bot-gate "$SYNC_SHA")"$'\n')
expect_parity 0 'sync-workflows exact trusted-ref render admitted without an anchor' ''
for mutation in '.head.repo.full_name="outsider/fork"' '.head.ref="chore/badges-sync-1"' \
	'.base.ref="develop"' '.changed_files=2' '.labels += [{name:"hold-for-review"}]' \
	'.body="<!-- aidevops:routine-pr:badges-sync -->"'; do
	ROUTINE_META=$(jq "$mutation" <<<"$sync_meta")
	expect_parity 1 "sync-workflows metadata denied: $mutation" ''
done
ROUTINE_META="$sync_meta"
ISSUE_PERMISSION="read"
expect_parity 1 'read-only sync-workflows author denied' ''
ISSUE_PERMISSION="write"
ROUTINE_REF_STATUS=diverged
expect_parity 1 'sync-workflows ref not reachable from framework main denied' ''
ROUTINE_REF_STATUS=ahead
ROUTINE_HEAD_CONTENT=$(content_fixture "$(sync_render review-bot-gate "$SYNC_SHA")"$'\n      malicious: true\n')
expect_parity 1 'sync-workflows caller with extra content denied' ''
ROUTINE_HEAD_CONTENT=$(content_fixture "$(sync_render review-bot-gate main)"$'\n')
expect_parity 1 'sync-workflows floating ref denied' ''
ROUTINE_HEAD_CONTENT=$(content_fixture "$(sync_render review-bot-gate "$SYNC_SHA")"$'\n')
ROUTINE_HEAD_CONTENT=$(jq '.size=9999' <<<"$ROUTINE_HEAD_CONTENT")
expect_parity 1 'sync-workflows truncated blob denied' ''
ROUTINE_HEAD_CONTENT=$(content_fixture "$(sync_render review-bot-gate "$SYNC_SHA")"$'\n')
ROUTINE_TREE_TRUNCATED=true
expect_parity 1 'sync-workflows truncated tree denied' ''
ROUTINE_TREE_TRUNCATED=false
for path in .github/workflows/evil.yml .github/workflows/release-verify.yml \
	.github/workflows/linked-issue-check.yml CONTRIBUTING.md; do
	PR_FILES=$(jq -n --arg path "$path" '[{filename:$path,status:"added"}]')
	expect_parity 1 "sync-workflows unmanaged path denied: $path" ''
done
PR_FILES='[{"filename":".github/workflows/review-bot-gate.yml","status":"added"},{"filename":"src/evil.sh","status":"added"}]'
ROUTINE_META=$(jq '.changed_files=2' <<<"$sync_meta")
expect_parity 1 'sync-workflows out-of-scope companion file denied' ''
ROUTINE_META="$sync_meta"
# Modified caller: the base file is compared at the merge base and its runner kept.
PR_FILES='[{"filename":".github/workflows/review-bot-gate.yml","status":"modified"}]'
ROUTINE_BASE_CONTENT=$(sync_template review-bot-gate)
expect_parity 0 'sync-workflows modified caller admitted against merge base' ''
awk '{print} /^    with:$/ {print "      runner: custom-label"}' "$SCRIPT_DIR/../templates/workflows/review-bot-gate-caller.yml" >"${TEST_ROOT}/base-runner.yml"
ROUTINE_BASE_CONTENT=$(content_fixture "$(<"${TEST_ROOT}/base-runner.yml")"$'\n')
expect_parity 1 'sync-workflows drops an existing runner label: denied' ''
ROUTINE_HEAD_CONTENT=$(content_fixture "$(sync_render review-bot-gate "$SYNC_SHA" | awk '{print} /^    with:$/ {print "      runner: custom-label"}')"$'\n')
expect_parity 0 'sync-workflows preserves the base file runner label' ''
ROUTINE_BASE_CONTENT=$(sync_template review-bot-gate)
expect_parity 1 'sync-workflows invents a runner label absent from policy: denied' ''
# Declared per-repo policy from the registry: runner override and mirror repo.
printf '{"initialized_repos":[{"slug":"owner/repo","runner":"ubuntu-24.04"}]}\n' >"$REPOS_JSON"
expect_parity 1 'sync-workflows registry runner missing from head denied' ''
ROUTINE_HEAD_CONTENT=$(content_fixture "$(sync_render review-bot-gate "$SYNC_SHA" | awk '{print} /^    with:$/ {print "      runner: ubuntu-24.04"}')"$'\n')
expect_parity 0 'sync-workflows registry runner override admitted' ''
PR_FILES='[{"filename":".github/workflows/maintainer-gate.yml","status":"added"}]'
ROUTINE_TEMPLATE_CONTENT=$(sync_template maintainer-gate)
printf '{"initialized_repos":[{"slug":"owner/repo","workflow_reusable_repo":"mirror/aidevops"}]}\n' >"$REPOS_JSON"
ROUTINE_HEAD_CONTENT=$(content_fixture "$(sync_render maintainer-gate "$SYNC_SHA")"$'\n')
expect_parity 1 'sync-workflows default repo caller denied when the registry declares a mirror' ''
ROUTINE_HEAD_CONTENT=$(content_fixture "$(sync_render maintainer-gate "$SYNC_SHA" mirror/aidevops)"$'\n')
expect_parity 0 'sync-workflows declared mirror caller admitted' ''
printf '{"initialized_repos":[{"slug":"owner/repo","workflow_reusable_repo":"evil/aidevops"}]}\n' >"$REPOS_JSON"
expect_parity 1 'sync-workflows mirror absent from registry policy denied' ''
rm -f "$REPOS_JSON"
PR_FILES='[{"filename":".github/workflows/maintainer-gate.yml","status":"added"}]'
ROUTINE_HEAD_CONTENT=$(content_fixture "$(sync_render maintainer-gate "$SYNC_SHA" mirror/aidevops)"$'\n')
expect_parity 1 'sync-workflows mirror without any registry policy denied' ''
# GH#39830: a sync preserves or advances the base caller's pin, never downgrades it.
PR_FILES='[{"filename":".github/workflows/review-bot-gate.yml","status":"modified"}]'
ROUTINE_TEMPLATE_CONTENT=$(sync_template review-bot-gate)
ROUTINE_HEAD_CONTENT=$(content_fixture "$(sync_render review-bot-gate "$SYNC_SHA")"$'\n')
ROUTINE_BASE_CONTENT="$ROUTINE_HEAD_CONTENT"
expect_parity 0 'sync-workflows preserved base pin admitted' ''
SYNC_OTHER_PIN=3333333333333333333333333333333333333333
ROUTINE_BASE_CONTENT=$(content_fixture "$(sync_render review-bot-gate "$SYNC_OTHER_PIN")"$'\n')
expect_parity 1 'sync-workflows pin change without lineage evidence denied' ''
ROUTINE_PIN_BASE="$SYNC_OTHER_PIN"
ROUTINE_PIN_HEAD="$SYNC_SHA"
ROUTINE_PIN_STATUS=ahead
expect_parity 0 'sync-workflows advanced pin admitted' ''
ROUTINE_PIN_STATUS=behind
expect_parity 1 'sync-workflows pin downgrade denied' ''
ROUTINE_PIN_STATUS=diverged
expect_parity 1 'sync-workflows pin outside the base pin lineage denied' ''
ROUTINE_PIN_BASE=""
ROUTINE_PIN_HEAD=""
ROUTINE_PIN_STATUS=ahead

# GH#42162: star-history marker admission by verified diff scope and SVG structure.
PR_BODY=$'<!-- aidevops:routine-pr:star-history -->\n## Summary\n- Refresh only `docs/assets/star-history.svg`.'
star_meta=$(jq -n --arg body "$PR_BODY" '{state:"open",draft:false,body:$body,
 labels:[{name:"origin:worker"}],user:{login:"runner"},changed_files:1,
 head:{ref:"automation/star-history-12345-1",sha:"1111111111111111111111111111111111111111",repo:{full_name:"owner/repo"}},
 base:{ref:"main",sha:"2222222222222222222222222222222222222222",repo:{full_name:"owner/repo"}}}')
ROUTINE_META="$star_meta"
PR_FILES='[{"filename":"docs/assets/star-history.svg","status":"modified"}]'
printf '["2025-11-10T06:57:07Z","2025-11-10T13:06:08Z","2026-01-15T09:30:00Z","2026-07-23T12:00:00Z"]\n' >"${TEST_ROOT}/stars.json"
bash "${SCRIPT_DIR}/star-history-helper.sh" render --repo owner/repo --input "${TEST_ROOT}/stars.json" --output "${TEST_ROOT}/star-history.svg" >/dev/null 2>&1
star_svg=$(cat "${TEST_ROOT}/star-history.svg")$'\n'
ROUTINE_HEAD_CONTENT=$(content_fixture "$star_svg")
expect_parity 0 'star-history rendered chart admitted without a persistent tracking issue' ''
bash "${SCRIPT_DIR}/star-history-helper.sh" seed --repo owner/repo --output "${TEST_ROOT}/star-history-empty.svg" >/dev/null 2>&1
ROUTINE_HEAD_CONTENT=$(content_fixture "$(cat "${TEST_ROOT}/star-history-empty.svg")"$'\n')
expect_parity 0 'star-history empty placeholder admitted' ''
printf '["2026-07-23T12:00:00Z"]\n' >"${TEST_ROOT}/stars-one.json"
bash "${SCRIPT_DIR}/star-history-helper.sh" render --repo owner/repo --input "${TEST_ROOT}/stars-one.json" --output "${TEST_ROOT}/star-history-one.svg" >/dev/null 2>&1
ROUTINE_HEAD_CONTENT=$(content_fixture "$(cat "${TEST_ROOT}/star-history-one.svg")"$'\n')
expect_parity 0 'star-history single-star chart admitted' ''
ROUTINE_HEAD_CONTENT=$(content_fixture "$star_svg")
for mutation in '.head.repo.full_name="outsider/fork"' '.head.ref="feature/star-history-1"' \
	'.head.ref="chore/badges-sync-1"' '.base.ref="develop"' '.changed_files=2' \
	'.labels += [{name:"hold-for-review"}]' '.draft=true' \
	'.body="<!-- aidevops:routine-pr:badges-sync -->"'; do
	ROUTINE_META=$(jq "$mutation" <<<"$star_meta")
	expect_parity 1 "star-history metadata denied: $mutation" ''
done
ROUTINE_META="$star_meta"
ISSUE_PERMISSION="read"
expect_parity 1 'read-only star-history author denied' ''
ISSUE_PERMISSION="write"
WORKER_BRIEFED_EXPECTED_HEAD=3333333333333333333333333333333333333333 \
	expect_parity 1 'star-history mismatched Pulse head pin denied' ''
PR_FILES='[{"filename":"docs/assets/star-history.svg","status":"modified"},{"filename":"README.md","status":"modified"}]'
ROUTINE_META=$(jq '.changed_files=2' <<<"$star_meta")
expect_parity 1 'star-history companion file denied' ''
ROUTINE_META="$star_meta"
PR_FILES='[{"filename":"src/evil.sh","status":"added"}]'
expect_parity 1 'star-history out-of-scope file denied' ''
PR_FILES='[{"filename":"docs/assets/star-history.svg","status":"modified"}]'
ROUTINE_TREE_MODE=120000
expect_parity 1 'star-history symlink denied' ''
ROUTINE_TREE_MODE=100644
ROUTINE_TREE_TRUNCATED=true
expect_parity 1 'star-history truncated tree denied' ''
ROUTINE_TREE_TRUNCATED=false
ROUTINE_HEAD_CONTENT=$(jq '.size=9999' <<<"$(content_fixture "$star_svg")")
expect_parity 1 'star-history truncated blob denied' ''
ROUTINE_HEAD_CONTENT=$(content_fixture "${star_svg//<\/svg>/<script>alert(1)<\/script><\/svg>}")
expect_parity 1 'star-history SVG script injection denied' ''
bash "${SCRIPT_DIR}/star-history-helper.sh" render --repo other/repo --input "${TEST_ROOT}/stars.json" --output "${TEST_ROOT}/star-history-other.svg" >/dev/null 2>&1
ROUTINE_HEAD_CONTENT=$(content_fixture "$(cat "${TEST_ROOT}/star-history-other.svg")"$'\n')
expect_parity 1 'star-history SVG for wrong repository slug denied' ''
ROUTINE_HEAD_CONTENT=$(content_fixture "${star_svg//#238636/#ff0000}")
expect_parity 1 'star-history modified SVG style denied' ''
ROUTINE_HEAD_CONTENT=$(content_fixture "${star_svg//966.0,164.4/966.0,450.0}")
expect_parity 1 'star-history tampered polyline endpoint denied' ''

_GH_PR_IDENTITY_ORIGIN=origin:worker
_gh_validate_pr_worker_identity '<!-- aidevops:routine-pr:badges-sync -->' --repo owner/repo
_gh_validate_pr_worker_identity '<!-- aidevops:routine-pr:sync-workflows -->' --repo owner/repo
_gh_validate_pr_worker_identity '<!-- aidevops:routine-pr:star-history -->' --repo owner/repo
_gh_validate_pr_worker_identity $'<!-- aidevops:routine-pr:repository-metrics -->\n## Repository metrics publication' --repo owner/repo
for body in '<!-- aidevops:routine-pr:unknown -->' '<!-- aidevops:routine-pr:sync-workflows -->
<!-- aidevops:routine-pr:badges-sync -->' \
	$'<!-- aidevops:routine-pr:star-history -->\n<!-- aidevops:routine-pr:badges-sync -->' \
	$'<!-- aidevops:routine-pr:badges-sync -->\n<!-- aidevops:routine-pr:unknown -->' \
	$'<!-- aidevops:routine-pr:repository-metrics -->\n<!-- aidevops:routine-pr:badges-sync -->' \
	'<!-- aidevops:repository-metrics-pr -->' \
	'<!-- aidevops:routine-pr:badges-sync --><!-- aidevops:routine-pr:unknown -->'; do
	if _gh_validate_pr_worker_identity "$body" --repo owner/repo; then exit 1; fi
done
# GH#41769: a non-framework archive handoff carries one exact marker and no issue.
ARCHIVE_ID=0123456789abcdef0123456789abcdef01234567
_gh_validate_pr_worker_identity $'<!-- aidevops:pulse-todo-archive id='"$ARCHIVE_ID"$' -->\n## Pulse TODO archive' --repo owner/repo
for body in '<!-- aidevops:pulse-todo-archive id=0123 -->' \
	$'<!-- aidevops:pulse-todo-archive id='"$ARCHIVE_ID"$' -->\n<!-- aidevops:pulse-todo-archive id='"$ARCHIVE_ID"' -->' \
	$'<!-- aidevops:pulse-todo-archive id='"$ARCHIVE_ID"$' -->\n<!-- aidevops:routine-pr:unknown -->'; do
	if _gh_validate_pr_worker_identity "$body" --repo owner/repo; then exit 1; fi
done
unset _GH_PR_IDENTITY_ORIGIN
printf 'PASS worker identity accepts the badges/sync-workflows/star-history/repository-metrics/archive markers only, not unknown or multiple policies\n'

# Retirement uses the existing helper, with no GitHub writes or new harness.
bash -s -- "$SCRIPT_DIR" "$TEST_ROOT" <<'RETIRE_TEST'
	set -euo pipefail
	source "$1/routine-log-helper.sh"
	TEST_ROOT="$2"
	RETIRE_PRS='[{"body":"Ref #77"}]'
	RETIRE_MARKED='[]'
	RETIRE_OPEN='[{"number":77,"state":"OPEN","body":"<!-- aidevops:routine-anchor:badges-sync -->"},{"number":78,"state":"OPEN","body":"<!-- aidevops:routine-anchor:sync-workflows -->"},{"number":79,"state":"OPEN","body":"<!-- aidevops:routine-anchor:star-history -->"}]'
	RETIRE_REOPEN_FAIL=0
	RETIRE_CALLS="$TEST_ROOT/retirement-calls"
	# Live issue state, independent of the listing snapshot.
	RETIRE_LIVE="$TEST_ROOT/retirement-live-state"
	RETIRE_LABEL="$TEST_ROOT/retirement-label"
	printf 'OPEN\n' >"$RETIRE_LIVE"
	: >"$RETIRE_CALLS"
	gh() {
		local command="$1" action="${2:-}"
		case "$command:$action" in
		issue:list)
			if [[ "$*" == *'--label routine-anchor-retiring'* ]]; then
				printf '%s\n' "$RETIRE_MARKED"
			else
				printf '%s\n' "$RETIRE_OPEN"
			fi
			;;
		pr:list)
			# Simulate a legacy writer adding Ref #77 while the close is in flight.
			if [[ -n "${RETIRE_PRS_AFTER_CLOSE:-}" ]] && grep -q 'issue close 77' "$RETIRE_CALLS"; then
				printf '%s\n' "$RETIRE_PRS_AFTER_CLOSE"
			else
				printf '%s\n' "$RETIRE_PRS"
			fi
			;;
		api:repos/owner/repo/labels/routine-anchor-retiring)
			# A fresh repository returns 404 until the real ensure command creates it.
			[[ -f "$RETIRE_LABEL" ]] || return 1
			;;
		label:create)
			[[ "$*" == 'label create routine-anchor-retiring --repo owner/repo --color FFF59D --description Routine anchor retirement in progress — not a task --force' ]] || return 1
			printf 'created\n' >"$RETIRE_LABEL"
			;;
		issue:view) cat "$RETIRE_LIVE" ;;
		issue:reopen)
			printf '%s\n' "$*" >>"$RETIRE_CALLS"
			[[ "$RETIRE_REOPEN_FAIL" == 0 ]] || return 1
			printf 'OPEN\n' >"$RETIRE_LIVE"
			;;
		issue:close)
			printf '%s\n' "$*" >>"$RETIRE_CALLS"
			printf 'CLOSED\n' >"$RETIRE_LIVE"
			;;
		issue:edit) printf '%s\n' "$*" >>"$RETIRE_CALLS" ;;
		*) return 1 ;;
		esac
		return 0
	}
	# label-sync-helper.sh ensure runs in a child shell; only gh is stubbed.
	export -f gh
	export RETIRE_LABEL
	gh_issue_comment() {
		local body=""
		body=$(cat)
		[[ ("$*" == '77 --repo owner/repo --body-file -' || "$*" == '79 --repo owner/repo --body-file -') && "$body" == *'verified diff scope'* ]] || return 1
		printf 'comment %s\n' "$1" >>"$RETIRE_CALLS"
		return 0
	}
	cmd_retire_anchor badges-sync --repo owner/repo
	[[ ! -s "$RETIRE_CALLS" ]]
	# Every supported reference form keeps the anchor, not only `Ref #N`.
	for body in 'For #77' 'Resolves owner/repo#77' 'see GH#77.'; do
		RETIRE_PRS=$(jq -n --arg body "$body" '[{body:$body}]')
		cmd_retire_anchor badges-sync --repo owner/repo
		[[ ! -s "$RETIRE_CALLS" ]]
	done
	RETIRE_PRS='null'
	if cmd_retire_anchor badges-sync --repo owner/repo; then exit 1; fi
	[[ ! -s "$RETIRE_CALLS" ]]
	RETIRE_PRS=$(jq -n '[range(1000) | {body:""}]')
	if cmd_retire_anchor badges-sync --repo owner/repo; then exit 1; fi
	[[ ! -s "$RETIRE_CALLS" ]]
	RETIRE_PRS='[{"body":"Ref #777"}]'
	cmd_retire_anchor badges-sync --repo owner/repo
	[[ -s "$RETIRE_LABEL" ]]
	# The marker is recorded before the first destructive step and cleared last.
	[[ "$(sed -n '1p' "$RETIRE_CALLS")" == *'issue edit 77 --repo owner/repo --add-label routine-anchor-retiring'* ]]
	grep -q 'issue edit 77 .*--remove-label persistent' "$RETIRE_CALLS"
	grep -q 'issue close 77 .*--reason not planned' "$RETIRE_CALLS"
	[[ "$(sed -n '$p' "$RETIRE_CALLS")" == *'issue edit 77 --repo owner/repo --remove-label routine-anchor-retiring'* ]]
	if grep -q 'issue close 78' "$RETIRE_CALLS"; then exit 1; fi
	if grep -q 'issue reopen' "$RETIRE_CALLS"; then exit 1; fi
	if cmd_retire_anchor other-routine --repo owner/repo; then exit 1; fi
	# GH#39793: the sync-workflows key is accepted, still keeping a referenced legacy anchor.
	: >"$RETIRE_CALLS"
	RETIRE_PRS='[{"body":"Ref #78"}]'
	cmd_retire_anchor sync-workflows --repo owner/repo
	[[ ! -s "$RETIRE_CALLS" ]]
	# GH#42162: star-history key keeps a referenced anchor and retires an unreferenced one.
	RETIRE_PRS='[{"body":"For #79"}]'
	cmd_retire_anchor star-history --repo owner/repo
	[[ ! -s "$RETIRE_CALLS" ]]
	RETIRE_PRS='[{"body":"Ref #777"}]'
	cmd_retire_anchor star-history --repo owner/repo
	grep -q 'issue edit 79 .*--remove-label persistent' "$RETIRE_CALLS"
	grep -q 'issue close 79 .*--reason not planned' "$RETIRE_CALLS"
	[[ "$(sed -n '$p' "$RETIRE_CALLS")" == *'issue edit 79 --repo owner/repo --remove-label routine-anchor-retiring'* ]]
	printf 'PASS retirement keeps referenced anchor, retires unreferenced badge and star-history anchors\n'
	: >"$RETIRE_CALLS"
	RETIRE_PRS_AFTER_CLOSE='[{"body":"For #77"}]'
	cmd_retire_anchor badges-sync --repo owner/repo 2>/dev/null
	grep -q 'issue reopen 77 --repo owner/repo' "$RETIRE_CALLS"
	grep -q 'issue edit 77 .*--add-label persistent' "$RETIRE_CALLS"
	[[ "$(sed -n '$p' "$RETIRE_CALLS")" == *'--remove-label routine-anchor-retiring'* ]]
	printf 'PASS reference added during close reopens the anchor with persistent restored\n'
	# A failed reopen leaves the marker; the next run restores the closed anchor.
	: >"$RETIRE_CALLS"
	RETIRE_REOPEN_FAIL=1
	if cmd_retire_anchor badges-sync --repo owner/repo 2>/dev/null; then exit 1; fi
	if grep -q -- '--remove-label routine-anchor-retiring' "$RETIRE_CALLS"; then exit 1; fi
	: >"$RETIRE_CALLS"
	RETIRE_REOPEN_FAIL=0
	unset RETIRE_PRS_AFTER_CLOSE
	RETIRE_PRS='[{"body":"For #77"}]'
	RETIRE_MARKED='[{"number":77,"state":"CLOSED","body":"<!-- aidevops:routine-anchor:badges-sync -->"}]'
	RETIRE_OPEN=$(jq '[.[] | select(.number != 77)]' <<<"$RETIRE_OPEN")
	cmd_retire_anchor badges-sync --repo owner/repo 2>/dev/null
	grep -q 'issue reopen 77 --repo owner/repo' "$RETIRE_CALLS"
	grep -q 'issue edit 77 .*--add-label persistent' "$RETIRE_CALLS"
	[[ "$(sed -n '$p' "$RETIRE_CALLS")" == *'--remove-label routine-anchor-retiring'* ]]
	if grep -q 'issue close' "$RETIRE_CALLS"; then exit 1; fi
	# A marked, closed and still unreferenced anchor stays retired.
	: >"$RETIRE_CALLS"
	RETIRE_PRS='[]'
	cmd_retire_anchor badges-sync --repo owner/repo
	[[ "$(cat "$RETIRE_CALLS")" == 'issue edit 77 --repo owner/repo --remove-label routine-anchor-retiring' ]]
	printf 'PASS failed restoration stays marked and is retried while the anchor is closed\n'
	# A stale open snapshot cannot skip the reopen: restore reads live state.
	: >"$RETIRE_CALLS"
	printf 'CLOSED\n' >"$RETIRE_LIVE"
	RETIRE_PRS='[{"body":"For #77"}]'
	RETIRE_MARKED='[{"number":77,"state":"OPEN","body":"<!-- aidevops:routine-anchor:badges-sync -->"}]'
	cmd_retire_anchor badges-sync --repo owner/repo 2>/dev/null
	grep -q 'issue reopen 77 --repo owner/repo' "$RETIRE_CALLS"
	[[ "$(sed -n '$p' "$RETIRE_CALLS")" == *'--remove-label routine-anchor-retiring'* ]]
	printf 'PASS restoration reopens from live state, not a stale open snapshot\n'
RETIRE_TEST
