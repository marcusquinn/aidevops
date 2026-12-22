#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
INTAKE_SCRIPT="${SCRIPT_DIR}/../pulse-dependabot-intake.sh"
TEST_ROOT=""
OPEN_ISSUES_JSON="[]"
CLOSED_ISSUES_JSON="[]"
CLOSED_ISSUE_LIST_FAIL=0
AUTHENTIC=1
AUTH_FAILURE_REASON="snapshot-unavailable"
PR_LABELS=""
PR_FINAL_JSON='{"state":"OPEN","headRefOid":"head-current","baseRefOid":"base-current","baseRefName":"main","labels":[{"name":"needs-maintainer-review"}]}'
PR_SCOPE_JSON='{"headRefOid":"head-current","files":[{"path":"package.json"},{"path":"bun.lock"}]}'
PR_COVERAGE_JSON='{"headRefOid":"head-current","baseRefOid":"base-current","baseRefName":"main","changedFiles":2,"files":[{"path":"package.json","changeType":"MODIFIED"},{"path":"bun.lock","changeType":"MODIFIED"}]}'
SOURCE_TREE_JSON='{"truncated":false,"tree":[{"path":"package.json","type":"blob","mode":"100644","sha":"manifest-updated"},{"path":"bun.lock","type":"blob","mode":"100644","sha":"lock-updated"}]}'
BASE_TREE_JSON='{"truncated":false,"tree":[{"path":"package.json","type":"blob","mode":"100644","sha":"manifest-updated"},{"path":"bun.lock","type":"blob","mode":"100644","sha":"lock-updated"}]}'
DEFAULT_BRANCH="main"
TREE_READ_FAIL=0
PR_VIEW_FAIL=0
SUPERSEDING_PR=""
PULSE_DEPENDABOT_RECONCILE_DELAY_SECONDS=0

setup_test_env() {
	TEST_ROOT=$(mktemp -d)
	export AIDEVOPS_TEMP_DIR="${TEST_ROOT}/tmp"
	export LOGFILE="${TEST_ROOT}/pulse.log"
	mkdir -p "$AIDEVOPS_TEMP_DIR"
	: >"$LOGFILE"
	export TEST_ROOT
	return 0
}

teardown_test_env() {
	[[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]] && rm -rf "$TEST_ROOT"
	return 0
}

_is_authentic_dependabot_pr() {
	local pr_number="$1"
	local repo_slug="$2"
	local pr_author="$3"
	local expected_head_sha="$4"
	if [[ "$AUTHENTIC" -eq 1 && "$pr_number" == "30038" && "$repo_slug" == "owner/repo" &&
		"$pr_author" == "app/dependabot" && "$expected_head_sha" == "head-current" ]]; then
		_TRUSTED_DEPENDABOT_AUTH_FAILURE_REASON=""
		return 0
	fi
	_TRUSTED_DEPENDABOT_AUTH_FAILURE_REASON="$AUTH_FAILURE_REASON"
	return 1
}

gh_issue_list() {
	local args=" $* "
	printf '%s\n' "$*" >>"${TEST_ROOT}/issue-list-args"
	if [[ "$args" == *" --state closed "* ]]; then
		[[ "$CLOSED_ISSUE_LIST_FAIL" -eq 0 ]] || return 1
		printf '%s\n' "$CLOSED_ISSUES_JSON"
	else
		printf '%s\n' "$OPEN_ISSUES_JSON"
	fi
	return 0
}

gh_pr_view() {
	[[ "$PR_VIEW_FAIL" -eq 0 ]] || return 1
	if [[ " $* " == *" --json headRefOid,baseRefOid,baseRefName,changedFiles,files "* ]]; then
		printf '%s\n' "$PR_COVERAGE_JSON"
	elif [[ " $* " == *" --json headRefOid,files "* ]]; then
		printf '%s\n' "$PR_SCOPE_JSON"
	elif [[ " $* " == *" --json state,headRefOid,baseRefOid,baseRefName,labels "* ]]; then
		printf '%s\n' "$PR_FINAL_JSON"
	elif [[ "$1" == "99" && " $* " == *" --json state,changedFiles "* ]]; then
		printf '%s\n' '{"state":"MERGED","changedFiles":0}'
	else
		printf '%s\n' "$PR_LABELS"
	fi
	return 0
}

gh() {
	if [[ "$1 $2 $3" == "issue view 42" ]]; then
		printf '%s\n' '{"state":"CLOSED","closedByPullRequestsReferences":[{"number":99,"repository":{"owner":{"login":"owner"},"name":"repo"}}]}'
		return 0
	fi
	if [[ "$1" == "issue" && "$2" == "close" ]]; then
		printf '%s\n' "$*" >>"${TEST_ROOT}/issue-close-calls"
		return 0
	fi
	[[ "$1" == "api" && "$TREE_READ_FAIL" -eq 0 ]] || return 1
	case " $* " in
	*"/git/trees/head-current "*) printf '%s\n' "$SOURCE_TREE_JSON" ;;
	*"/git/trees/base-current "*) printf '%s\n' "$BASE_TREE_JSON" ;;
	*" repos/owner/repo --jq "*) printf '%s\n' "$DEFAULT_BRANCH" ;;
	*) return 1 ;;
	esac
	return 0
}

_psh_find_merged_closer_for_closed_issue() {
	local repo_slug="$1"
	local issue_number="$2"
	local current_pr="$3"
	[[ "$repo_slug" == "owner/repo" && "$issue_number" == "42" && "$current_pr" == "30038" ]] || return 1
	[[ "$SUPERSEDING_PR" =~ ^[0-9]+$ ]] || return 1
	printf '%s\n' "$SUPERSEDING_PR"
	return 0
}

gh_pr_close_safe() {
	printf '%s\n' "$@" >"${TEST_ROOT}/pr-close-args"
	return 0
}

gh_pr_edit_safe() {
	printf '%s\n' "$*" >>"${TEST_ROOT}/edit-calls"
	printf '%s\n' "$@" >"${TEST_ROOT}/pr-edit-args"
	return 0
}

_gh_idempotent_comment() {
	printf '%s\n' "$3" >>"${TEST_ROOT}/comment-calls"
	printf '%s\n' "$@" >"${TEST_ROOT}/idempotent-comment-args"
	return 0
}

gh_create_issue() {
	local arg=""
	local body_file=""
	local args_file="${TEST_ROOT}/create-args"
	printf '%s\n' "$@" >"$args_file"
	while [[ "$#" -gt 0 ]]; do
		arg="$1"
		shift
		if [[ "$arg" == "--body-file" && "$#" -gt 0 ]]; then
			body_file="$1"
			shift
		fi
	done
	[[ -n "$body_file" && -f "$body_file" ]] || return 1
	if [[ "$CREATE_ISSUE_FAIL" -eq 1 ]]; then
		printf '  [INFO] auto-dispatch label present; skipping self-assignment per t2157\n'
		printf 'could not add label: tier:standard not found\n\n'
		printf '  [INFO] wrapper cleanup complete\n'
		return 1
	fi
	cp "$body_file" "${TEST_ROOT}/created-body"
	printf 'https://github.com/owner/repo/issues/42\n'
	return 0
}

LABEL_SNAPSHOT="origin:worker"
LABEL_CREATE_FAIL=0
CREATE_ISSUE_FAIL=0

_gh_managed_label_names_snapshot() {
	printf '%s\n' "$LABEL_SNAPSHOT"
	return 0
}

_gh_managed_label_create_runner() {
	printf '%s\n' "$*" >>"${TEST_ROOT}/label-create-calls"
	[[ "$LABEL_CREATE_FAIL" -eq 0 ]] || return 1
	return 0
}

assert_file_contains() {
	local description="$1"
	local file_path="$2"
	local expected="$3"
	if grep -qF -- "$expected" "$file_path"; then
		printf 'PASS %s\n' "$description"
		return 0
	fi
	printf 'FAIL %s\n' "$description" >&2
	return 1
}

test_creates_worker_ready_issue() {
	rm -f "${TEST_ROOT}/create-args" "${TEST_ROOT}/created-body"
	OPEN_ISSUES_JSON="[]"
	CLOSED_ISSUES_JSON="[]"
	AUTHENTIC=1
	PR_LABELS=""
	PR_VIEW_FAIL=0
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible"
	[[ -f "${TEST_ROOT}/create-args" ]] || return 1
	assert_file_contains "worker issue has auto-dispatch ownership" "${TEST_ROOT}/create-args" "auto-dispatch,origin:worker,tier:standard,dependencies"
	assert_file_contains "worker issue cites source PR" "${TEST_ROOT}/created-body" "Source PR: https://github.com/owner/repo/pull/30038"
	assert_file_contains "worker issue has canonical Files Scope" "${TEST_ROOT}/created-body" "### Files Scope"
	# shellcheck disable=SC2016 # Literal Markdown scope declarations.
	assert_file_contains "worker issue scopes the exact source diff" "${TEST_ROOT}/created-body" '- EDIT: `package.json`'
	if grep -qF '.agents/' "${TEST_ROOT}/created-body"; then
		printf 'FAIL project intake references framework-only paths\n' >&2
		return 1
	fi
	assert_file_contains "worker issue carries idempotency marker" "${TEST_ROOT}/created-body" "aidevops:dependabot-pr-intake repo=owner/repo pr=30038"
	return 0
}

test_framework_scope_and_approval_reason() {
	local scope_lines=""
	local body=""

	scope_lines=$(_pulse_dependabot_intake_scope_lines "30038" "marcusquinn/aidevops" "head-current" "policy-ineligible")
	# shellcheck disable=SC2016 # Literal Markdown scope declaration.
	[[ "$scope_lines" == *'- EDIT: `.agents/configs/trusted-dependabot-updates.conf`'* ]] || return 1
	# GH#36704: approval-only intakes must not claim the shared allowlist footprint.
	body=$(_pulse_dependabot_intake_scope_lines "30038" "marcusquinn/aidevops" "head-current" "approval-required")
	[[ "$body" != *'trusted-dependabot-updates.conf'* && "$body" == *'package.json'* ]] || {
		printf 'FAIL approval-only scope omits the shared allowlist\n' >&2
		return 1
	}
	printf 'PASS approval-only scope omits the shared allowlist\n'
	body=$(_pulse_dependabot_intake_body "30038" "marcusquinn/aidevops" "head-current" "policy-ineligible" "marker" "$scope_lines")
	[[ "$body" == *'.agents/scripts/trusted-dependabot-lib.sh'* ]] || return 1
	[[ "$body" == *'update the narrow policy with evidence'* ]] || return 1
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "approval-required"
	assert_file_contains "approval-only gate has distinct reason" "${TEST_ROOT}/created-body" '**approval-required**'
	assert_file_contains "approval-only gate preserves allowlist" "${TEST_ROOT}/created-body" 'Do not change the allowlist'
	assert_file_contains "approval-only gate names maintainer approval" "${TEST_ROOT}/created-body" 'sudo aidevops approve pr 30038 owner/repo'
	assert_file_contains "approval-only gate names identical replacement" "${TEST_ROOT}/created-body" 'maintainer-authored replacement PR with the identical diff'
	assert_file_contains "approval-only gate leaves supersession to pulse" "${TEST_ROOT}/created-body" 'Pulse closes the bot PR as superseded after the replacement merges'
	# shellcheck disable=SC2016 # Literal Markdown code span.
	assert_file_contains "intake forbids closing keywords for the source PR" "${TEST_ROOT}/created-body" 'refer to the source PR only as `Supersedes #30038`'
	return 0
}

test_provisions_missing_dependencies_label() {
	rm -f "${TEST_ROOT}/create-args" "${TEST_ROOT}/label-create-calls"
	OPEN_ISSUES_JSON="[]"
	CLOSED_ISSUES_JSON="[]"
	AUTHENTIC=1
	LABEL_SNAPSHOT=""
	LABEL_CREATE_FAIL=0
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible"
	[[ -f "${TEST_ROOT}/create-args" ]] || return 1
	assert_file_contains "missing dependencies label is created once" "${TEST_ROOT}/label-create-calls" "owner/repo dependencies"
	assert_file_contains "missing standard tier uses canonical colour" "${TEST_ROOT}/label-create-calls" "owner/repo tier:standard Standard workload: implementation, bug fixes, refactors 1D76DB"
	assert_file_contains "missing dispatch label is created" "${TEST_ROOT}/label-create-calls" "owner/repo auto-dispatch"
	assert_file_contains "missing worker origin is created" "${TEST_ROOT}/label-create-calls" "owner/repo origin:worker"
	[[ "$(wc -l <"${TEST_ROOT}/label-create-calls" | tr -d ' ')" == "4" ]] || return 1
	return 0
}

test_existing_dependencies_label_skips_create() {
	rm -f "${TEST_ROOT}/create-args" "${TEST_ROOT}/label-create-calls"
	LABEL_SNAPSHOT=$'origin:worker\ndependencies\nauto-dispatch\ntier:standard'
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible"
	[[ -f "${TEST_ROOT}/create-args" && ! -e "${TEST_ROOT}/label-create-calls" ]]
	return $?
}

test_label_provisioning_failure_creates_no_issue() {
	local route_rc=0
	rm -f "${TEST_ROOT}/create-args" "${TEST_ROOT}/label-create-calls"
	: >"$LOGFILE"
	LABEL_SNAPSHOT="origin:worker"
	LABEL_CREATE_FAIL=1
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	LABEL_CREATE_FAIL=0
	[[ "$route_rc" -eq 1 && ! -e "${TEST_ROOT}/create-args" ]] || return 1
	assert_file_contains "label failure is logged" "$LOGFILE" "intake labels unavailable"
	# Lock must be released: a subsequent route succeeds.
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible"
	[[ -f "${TEST_ROOT}/create-args" ]]
	return $?
}

test_create_failure_logs_reason() {
	local route_rc=0
	: >"$LOGFILE"
	LABEL_SNAPSHOT=$'origin:worker\ndependencies'
	CREATE_ISSUE_FAIL=1
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	CREATE_ISSUE_FAIL=0
	[[ "$route_rc" -ne 0 ]] || return 1
	assert_file_contains "create failure log has gh error instead of INFO" "$LOGFILE" "worker issue creation failed: could not add label: tier:standard not found"
	if grep -qF "[INFO]" "$LOGFILE"; then
		return 1
	fi
	return 0
}

test_scope_read_fails_closed_on_head_drift() {
	local route_rc=0

	rm -f "${TEST_ROOT}/create-args"
	OPEN_ISSUES_JSON="[]"
	AUTHENTIC=1
	PR_LABELS=""
	PR_SCOPE_JSON='{"headRefOid":"head-new","files":[{"path":"package.json"}]}'
	_pulse_route_dependabot_pr_to_worker_issue \
		"30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 1 ]] || return 1
	[[ ! -e "${TEST_ROOT}/create-args" ]] || return 1
	assert_file_contains "head drift blocks intake creation" "$LOGFILE" "exact-head Files Scope unavailable"
	PR_SCOPE_JSON='{"headRefOid":"head-current","files":[{"path":"package.json"},{"path":"bun.lock"}]}'
	return 0
}

test_scope_read_rejects_unsafe_markdown_path() {
	local scope_output=""

	PR_SCOPE_JSON='{"headRefOid":"head-current","files":[{"path":"docs/unsafe`path.md"}]}'
	if scope_output=$(_pulse_dependabot_intake_scope_lines "30038" "owner/repo" "head-current"); then
		printf 'FAIL unsafe Markdown path was accepted: %s\n' "$scope_output" >&2
		return 1
	fi
	PR_SCOPE_JSON='{"headRefOid":"head-current","files":[{"path":"package.json"},{"path":"bun.lock"}]}'
	printf 'PASS unsafe Markdown path fails closed\n'
	return 0
}

test_reuses_existing_issue() {
	rm -f "${TEST_ROOT}/create-args" "${TEST_ROOT}/issue-list-args"
	OPEN_ISSUES_JSON='[{"number":42,"url":"https://github.com/owner/repo/issues/42","body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","labels":[{"name":"origin:worker"},{"name":"dependencies"}]}]'
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "terminal-ci-failure"
	[[ ! -e "${TEST_ROOT}/create-args" ]]
	if grep -q -- '--search' "${TEST_ROOT}/issue-list-args"; then
		return 1
	fi
	assert_file_contains "intake lookup uses authoritative labeled issue list" \
		"${TEST_ROOT}/issue-list-args" "--label dependencies --limit 501"
	return $?
}

test_existing_issue_election_matches_dispatch_owner() {
	local existing_url=""
	local marker='<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->'

	# GitHub commonly returns newest-first. Intake and dispatch must still elect
	# the same oldest idle issue rather than alternating between #43 and #42.
	OPEN_ISSUES_JSON='[{"number":43,"url":"https://github.com/owner/repo/issues/43","body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","assignees":[],"labels":[{"name":"origin:worker"},{"name":"dependencies"},{"name":"status:available"}]},{"number":42,"url":"https://github.com/owner/repo/issues/42","body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","assignees":[],"labels":[{"name":"origin:worker"},{"name":"dependencies"},{"name":"status:available"}]}]'
	existing_url=$(_pulse_dependabot_existing_intake_issue "30038" "owner/repo" "$marker")
	[[ "$existing_url" == "https://github.com/owner/repo/issues/42" ]]
}

test_reconciles_idle_cross_runner_duplicate() {
	local marker='<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->'

	rm -f "${TEST_ROOT}/issue-close-calls" "${TEST_ROOT}/idempotent-comment-args"
	OPEN_ISSUES_JSON='[{"number":43,"url":"https://github.com/owner/repo/issues/43","body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","assignees":[],"labels":[{"name":"origin:worker"},{"name":"dependencies"},{"name":"status:available"}]},{"number":42,"url":"https://github.com/owner/repo/issues/42","body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","assignees":[],"labels":[{"name":"origin:worker"},{"name":"dependencies"},{"name":"status:available"}]}]'
	_pulse_dependabot_reconcile_duplicate_intakes "30038" "owner/repo" "$marker"
	assert_file_contains "later idle duplicate is closed" "${TEST_ROOT}/issue-close-calls" "issue close 43"
	assert_file_contains "duplicate rationale names canonical intake" "${TEST_ROOT}/idempotent-comment-args" "canonical=42"
}

test_reconciliation_preserves_active_newer_owner() {
	local existing_url=""
	local marker='<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->'

	rm -f "${TEST_ROOT}/issue-close-calls" "${TEST_ROOT}/idempotent-comment-args"
	OPEN_ISSUES_JSON='[{"number":43,"url":"https://github.com/owner/repo/issues/43","body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","assignees":[{"login":"runner"}],"labels":[{"name":"origin:worker"},{"name":"dependencies"},{"name":"status:in-progress"}]},{"number":42,"url":"https://github.com/owner/repo/issues/42","body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","assignees":[],"labels":[{"name":"origin:worker"},{"name":"dependencies"},{"name":"status:available"}]}]'
	existing_url=$(_pulse_dependabot_existing_intake_issue "30038" "owner/repo" "$marker")
	[[ "$existing_url" == "https://github.com/owner/repo/issues/43" ]] || return 1
	_pulse_dependabot_reconcile_duplicate_intakes "30038" "owner/repo" "$marker"
	assert_file_contains "idle older duplicate closes around active owner" "${TEST_ROOT}/issue-close-calls" "issue close 42"
	if grep -qF "issue close 43" "${TEST_ROOT}/issue-close-calls"; then
		return 1
	fi
	return 0
}

test_target_level_dispatch_dedup() {
	local marker='<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->'
	local current_body="$marker"

	OPEN_ISSUES_JSON='[{"number":42,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","assignees":[{"login":"runner"}],"labels":[{"name":"origin:worker"},{"name":"dependencies"},{"name":"status:in-progress"}]},{"number":43,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","assignees":[],"labels":[{"name":"origin:worker"},{"name":"dependencies"},{"name":"status:available"}]}]'
	_dedup_dependabot_intake_target "43" "owner/repo" "$current_body"
	if _dedup_dependabot_intake_target "42" "owner/repo" "$current_body"; then
		return 1
	fi

	OPEN_ISSUES_JSON='[{"number":43,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30039 -->","assignees":[],"labels":[{"name":"origin:worker"},{"name":"dependencies"},{"name":"status:available"}]}]'
	if _dedup_dependabot_intake_target "43" "owner/repo" '<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30039 -->'; then
		return 1
	fi
	return 0
}

test_untrusted_marker_does_not_own_target() {
	OPEN_ISSUES_JSON='[{"number":41,"url":"https://github.com/owner/repo/issues/41","body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","assignees":[{"login":"runner"}],"labels":[{"name":"dependencies"},{"name":"status:in-progress"}]},{"number":42,"url":"https://github.com/owner/repo/issues/42","body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","assignees":[],"labels":[{"name":"origin:worker"},{"name":"dependencies"},{"name":"status:available"}]}]'
	if _dedup_dependabot_intake_target "42" "owner/repo" \
		'<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->'; then
		return 1
	fi
	return 0
}

# GH#32979: a consolidation-task child inlines the parent's marker verbatim but
# never works the Dependabot PR; the parent's ownership must not block it.
test_consolidation_child_not_blocked_by_parent_target() {
	local child_body=$'## Consolidation target: #171\n\n## Parent body (verbatim)\n\n<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->'
	local child_meta='{"labels":[{"name":"consolidation-task"},{"name":"auto-dispatch"},{"name":"origin:worker"}]}'
	OPEN_ISSUES_JSON='[{"number":171,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","assignees":[],"labels":[{"name":"origin:worker"},{"name":"dependencies"},{"name":"needs-consolidation"}]}]'
	if _dedup_dependabot_intake_target "181" "owner/repo" "$child_body" "$child_meta"; then
		return 1
	fi
	# Without the label evidence the same body is still blocked by the owner.
	_dedup_dependabot_intake_target "181" "owner/repo" "$child_body" || return 1
	[[ "$_DEDUP_DEPENDABOT_BLOCK" == "owned" ]]
	return $?
}

test_target_lookup_failure_blocks_dispatch() {
	gh_issue_list() { return 1; }
	_dedup_dependabot_intake_target "43" "owner/repo" \
		'<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->'
	return $?
}

test_saturated_target_lookup_blocks_dispatch() {
	gh_issue_list() {
		jq -nc '[range(501) | {number: ., body: "", labels: [], assignees: []}]'
		return 0
	}
	_dedup_dependabot_intake_target "43" "owner/repo" \
		'<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->'
	return $?
}

test_rejects_unverified_author() {
	rm -f "${TEST_ROOT}/create-args" "${TEST_ROOT}/pr-edit-args" "${TEST_ROOT}/idempotent-comment-args"
	OPEN_ISSUES_JSON="[]"
	AUTHENTIC=0
	AUTH_FAILURE_REASON="snapshot-unavailable"
	if _pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible"; then
		return 1
	fi
	[[ ! -e "${TEST_ROOT}/create-args" && ! -e "${TEST_ROOT}/pr-edit-args" &&
		! -e "${TEST_ROOT}/idempotent-comment-args" ]]
	return $?
}

# GH#39280 stubs: the real resolver and exact-head verifier live in
# trusted-dependabot-lib.sh and are covered by test-pulse-merge-trusted-dependabot.sh.
_trusted_dependency_bot_for_author() {
	[[ "$1" == "app/acme-renovate" && "$2" == "owner/repo" ]] || return 1
	printf 'acme-renovate\n'
	return 0
}

_is_authentic_dependency_bot_pr() {
	if [[ "$AUTHENTIC" -eq 1 && "$1" == "30038" && "$2" == "owner/repo" &&
		"$3" == "app/acme-renovate" && "$4" == "head-current" && "$5" == "acme-renovate" ]]; then
		_TRUSTED_DEPENDABOT_AUTH_FAILURE_REASON=""
		return 0
	fi
	_TRUSTED_DEPENDABOT_AUTH_FAILURE_REASON="$AUTH_FAILURE_REASON"
	return 1
}

test_configured_dependency_bot_routes_only_repairs() {
	local route_rc=0

	rm -f "${TEST_ROOT}/create-args" "${TEST_ROOT}/created-body" "${TEST_ROOT}/pr-edit-args"
	OPEN_ISSUES_JSON="[]"
	CLOSED_ISSUES_JSON="[]"
	AUTHENTIC=1
	PR_LABELS=""
	LABEL_SNAPSHOT=$'origin:worker\ndependencies\nauto-dispatch\ntier:standard'
	_pulse_route_dependabot_pr_to_worker_issue \
		"30038" "owner/repo" "app/acme-renovate" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 1 && ! -e "${TEST_ROOT}/create-args" ]] || return 1
	printf 'PASS configured dependency bot gets no policy or approval intake\n'
	route_rc=0
	_pulse_route_dependabot_pr_to_worker_issue \
		"30038" "owner/repo" "app/other-renovate" "head-current" "terminal-ci-failure" || route_rc=$?
	[[ "$route_rc" -eq 1 && ! -e "${TEST_ROOT}/create-args" ]] || return 1
	printf 'PASS unconfigured dependency bot is not routed\n'
	_pulse_route_dependabot_pr_to_worker_issue \
		"30038" "owner/repo" "app/acme-renovate" "head-current" "terminal-ci-failure" || return 1
	assert_file_contains "configured dependency bot intake names the bot" \
		"${TEST_ROOT}/create-args" "Dependency bot acme-renovate PR #30038 requires worker resolution"
	assert_file_contains "configured dependency bot intake records exact-head proof" \
		"${TEST_ROOT}/created-body" "live Dependency bot acme-renovate Bot identity"
	assert_file_contains "configured dependency bot intake routes terminal CI" \
		"${TEST_ROOT}/created-body" "**terminal-ci-failure**"
	rm -f "${TEST_ROOT}/create-args"
	route_rc=0
	AUTHENTIC=0
	AUTH_FAILURE_REASON="commit-author-mismatch"
	_pulse_route_dependabot_pr_to_worker_issue \
		"30038" "owner/repo" "app/acme-renovate" "head-current" "merge-conflict" || route_rc=$?
	AUTHENTIC=1
	AUTH_FAILURE_REASON="snapshot-unavailable"
	[[ "$route_rc" -eq 1 && ! -e "${TEST_ROOT}/create-args" && ! -e "${TEST_ROOT}/pr-edit-args" ]] || return 1
	printf 'PASS modified configured-bot branch fails closed without writes\n'
	return 0
}

test_classifies_human_modified_bot_branch() {
	local route_rc=0

	rm -f "${TEST_ROOT}/create-args" "${TEST_ROOT}/pr-edit-args" "${TEST_ROOT}/idempotent-comment-args"
	OPEN_ISSUES_JSON="[]"
	AUTHENTIC=0
	AUTH_FAILURE_REASON="commit-author-mismatch"
	_pulse_route_dependabot_pr_to_worker_issue \
		"30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 5 ]] || return 1
	[[ ! -e "${TEST_ROOT}/create-args" ]] || return 1
	assert_file_contains "modified bot branch receives maintainer hold" \
		"${TEST_ROOT}/pr-edit-args" "needs-maintainer-review"
	assert_file_contains "modified bot branch receives actionable explanation" \
		"${TEST_ROOT}/idempotent-comment-args" "non-Dependabot commit authorship"
	AUTHENTIC=1
	AUTH_FAILURE_REASON="snapshot-unavailable"
	return 0
}

test_preserves_explicit_maintainer_hold() {
	local route_rc=0

	rm -f "${TEST_ROOT}/create-args"
	OPEN_ISSUES_JSON="[]"
	CLOSED_ISSUES_JSON="[]"
	AUTHENTIC=1
	PR_LABELS="needs-maintainer-review"
	PR_VIEW_FAIL=0
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 3 ]] || return 1
	[[ ! -e "${TEST_ROOT}/create-args" ]] || return 1
	assert_file_contains "explicit hold is preserved" "$LOGFILE" "preserving explicit needs-maintainer-review hold; no worker issue created"
	PR_LABELS=""
	return 0
}

test_closes_policy_held_source_after_verified_replacement() {
	local route_rc=0

	rm -f "${TEST_ROOT}/create-args" "${TEST_ROOT}/pr-close-args"
	OPEN_ISSUES_JSON="[]"
	CLOSED_ISSUES_JSON='[{"number":42,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","labels":[{"name":"origin:worker"},{"name":"status:done"},{"name":"solved:worker"}]}]'
	AUTHENTIC=1
	PR_LABELS=""
	PR_FINAL_JSON='{"state":"OPEN","headRefOid":"head-current","baseRefOid":"base-current","baseRefName":"main","labels":[]}'
	PR_VIEW_FAIL=0
	SUPERSEDING_PR="99"
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 4 ]] || return 1
	assert_file_contains "superseded source PR is closed" "${TEST_ROOT}/pr-close-args" "30038"
	assert_file_contains "source close names verified replacement" "${TEST_ROOT}/pr-close-args" "verified merged replacement PR #99"
	assert_file_contains "source close is diagnosed" "$LOGFILE" "closed as superseded by merged PR #99 for completed intake #42"
	CLOSED_ISSUES_JSON="[]"
	PR_LABELS=""
	SUPERSEDING_PR=""
	return 0
}

test_policy_only_replacement_preserves_source() {
	local route_rc=0

	rm -f "${TEST_ROOT}/create-args" "${TEST_ROOT}/pr-close-args"
	OPEN_ISSUES_JSON="[]"
	CLOSED_ISSUES_JSON='[{"number":42,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->\n<!-- aidevops:dependabot-intake-head head=head-current -->","labels":[{"name":"origin:worker"},{"name":"status:done"},{"name":"solved:worker"}]}]'
	AUTHENTIC=1
	PR_LABELS=""
	PR_FINAL_JSON='{"state":"OPEN","headRefOid":"head-current","baseRefOid":"base-current","baseRefName":"main","labels":[]}'
	BASE_TREE_JSON='{"truncated":false,"tree":[{"path":"package.json","type":"blob","mode":"100644","sha":"manifest-old"},{"path":"bun.lock","type":"blob","mode":"100644","sha":"lock-old"}]}'
	SUPERSEDING_PR="99"
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 6 && ! -e "${TEST_ROOT}/pr-close-args" ]] || return 1
	assert_file_contains "policy-only replacement holds source" "${TEST_ROOT}/pr-edit-args" "hold-for-review"
	BASE_TREE_JSON='{"truncated":false,"tree":[{"path":"package.json","type":"blob","mode":"100644","sha":"manifest-updated"},{"path":"bun.lock","type":"blob","mode":"100644","sha":"lock-updated"}]}'
	CLOSED_ISSUES_JSON="[]"
	SUPERSEDING_PR=""
	return 0
}

test_retargeted_head_creates_fresh_intake_once() {
	local route_rc=0
	local create_count=0

	rm -f "${TEST_ROOT}/create-args" "${TEST_ROOT}/pr-close-args" "${TEST_ROOT}/created-body"
	OPEN_ISSUES_JSON="[]"
	CLOSED_ISSUES_JSON='[{"number":42,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->\n<!-- aidevops:dependabot-intake-head head=head-old -->","labels":[{"name":"origin:worker"},{"name":"status:done"},{"name":"solved:worker"}]}]'
	AUTHENTIC=1
	PR_LABELS=""
	PR_FINAL_JSON='{"state":"OPEN","headRefOid":"head-current","baseRefOid":"base-current","baseRefName":"main","labels":[]}'
	BASE_TREE_JSON='{"truncated":false,"tree":[{"path":"package.json","type":"blob","mode":"100644","sha":"manifest-old"},{"path":"bun.lock","type":"blob","mode":"100644","sha":"lock-old"}]}'
	SUPERSEDING_PR="99"
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 0 && -e "${TEST_ROOT}/create-args" && ! -e "${TEST_ROOT}/pr-close-args" ]] || return 1
	assert_file_contains "fresh intake binds the new head" "${TEST_ROOT}/created-body" \
		"<!-- aidevops:dependabot-intake-head head=head-current -->"
	assert_file_contains "retarget is diagnosed" "$LOGFILE" "was for head head-old, not current head head-current; creating fresh intake"
	# Next pass: the open intake owns the head, so no second intake is created.
	rm -f "${TEST_ROOT}/create-args"
	OPEN_ISSUES_JSON='[{"number":43,"url":"https://github.com/owner/repo/issues/43","body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","labels":[{"name":"origin:worker"},{"name":"dependencies"}],"assignees":[]}]'
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ ! -e "${TEST_ROOT}/create-args" ]] || create_count=1
	[[ "$create_count" -eq 0 ]] || return 1
	BASE_TREE_JSON='{"truncated":false,"tree":[{"path":"package.json","type":"blob","mode":"100644","sha":"manifest-updated"},{"path":"bun.lock","type":"blob","mode":"100644","sha":"lock-updated"}]}'
	CLOSED_ISSUES_JSON="[]"
	OPEN_ISSUES_JSON="[]"
	SUPERSEDING_PR=""
	return 0
}

test_unavailable_coverage_evidence_preserves_source() {
	local route_rc=0

	rm -f "${TEST_ROOT}/pr-close-args"
	CLOSED_ISSUES_JSON='[{"number":42,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","labels":[{"name":"origin:worker"},{"name":"status:done"},{"name":"solved:worker"}]}]'
	TREE_READ_FAIL=1
	SUPERSEDING_PR="99"
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 6 && ! -e "${TEST_ROOT}/pr-close-args" ]] || return 1
	assert_file_contains "unavailable coverage evidence preserves source" "$LOGFILE" \
		"lacks exact source-content coverage (evidence-unavailable); preserving source"
	TREE_READ_FAIL=0
	CLOSED_ISSUES_JSON="[]"
	SUPERSEDING_PR=""
	return 0
}

test_malformed_coverage_snapshot_preserves_source() {
	local route_rc=0

	rm -f "${TEST_ROOT}/pr-close-args"
	CLOSED_ISSUES_JSON='[{"number":42,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","labels":[{"name":"origin:worker"},{"name":"status:done"},{"name":"solved:worker"}]}]'
	PR_COVERAGE_JSON='{"headRefOid":"head-current","baseRefOid":"base-current","baseRefName":"main","changedFiles":2,"files":[{"path":"package.json","changeType":"MODIFIED"}]}'
	SUPERSEDING_PR="99"
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 6 && ! -e "${TEST_ROOT}/pr-close-args" ]] || return 1
	PR_COVERAGE_JSON='{"headRefOid":"head-current","baseRefOid":"base-current","baseRefName":"main","changedFiles":2,"files":[{"path":"package.json","changeType":"MODIFIED"},{"path":"bun.lock","changeType":"MODIFIED"}]}'
	CLOSED_ISSUES_JSON="[]"
	SUPERSEDING_PR=""
	return 0
}

test_mode_mismatch_preserves_source() {
	local route_rc=0

	rm -f "${TEST_ROOT}/pr-close-args"
	CLOSED_ISSUES_JSON='[{"number":42,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->\n<!-- aidevops:dependabot-intake-head head=head-current -->","labels":[{"name":"origin:worker"},{"name":"status:done"},{"name":"solved:worker"}]}]'
	BASE_TREE_JSON='{"truncated":false,"tree":[{"path":"package.json","type":"blob","mode":"100755","sha":"manifest-updated"},{"path":"bun.lock","type":"blob","mode":"100644","sha":"lock-updated"}]}'
	SUPERSEDING_PR="99"
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 6 && ! -e "${TEST_ROOT}/pr-close-args" ]] || return 1
	BASE_TREE_JSON='{"truncated":false,"tree":[{"path":"package.json","type":"blob","mode":"100644","sha":"manifest-updated"},{"path":"bun.lock","type":"blob","mode":"100644","sha":"lock-updated"}]}'
	CLOSED_ISSUES_JSON="[]"
	SUPERSEDING_PR=""
	return 0
}

test_duplicate_diff_path_preserves_source() {
	local route_rc=0

	rm -f "${TEST_ROOT}/pr-close-args"
	CLOSED_ISSUES_JSON='[{"number":42,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","labels":[{"name":"origin:worker"},{"name":"status:done"},{"name":"solved:worker"}]}]'
	PR_COVERAGE_JSON='{"headRefOid":"head-current","baseRefOid":"base-current","baseRefName":"main","changedFiles":2,"files":[{"path":"package.json","changeType":"MODIFIED"},{"path":"package.json","changeType":"MODIFIED"}]}'
	SUPERSEDING_PR="99"
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 6 && ! -e "${TEST_ROOT}/pr-close-args" ]] || return 1
	PR_COVERAGE_JSON='{"headRefOid":"head-current","baseRefOid":"base-current","baseRefName":"main","changedFiles":2,"files":[{"path":"package.json","changeType":"MODIFIED"},{"path":"bun.lock","changeType":"MODIFIED"}]}'
	CLOSED_ISSUES_JSON="[]"
	SUPERSEDING_PR=""
	return 0
}

test_non_default_base_ref_preserves_source() {
	local route_rc=0

	rm -f "${TEST_ROOT}/pr-close-args"
	CLOSED_ISSUES_JSON='[{"number":42,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","labels":[{"name":"origin:worker"},{"name":"status:done"},{"name":"solved:worker"}]}]'
	PR_COVERAGE_JSON='{"headRefOid":"head-current","baseRefOid":"base-current","baseRefName":"release","changedFiles":2,"files":[{"path":"package.json","changeType":"MODIFIED"},{"path":"bun.lock","changeType":"MODIFIED"}]}'
	SUPERSEDING_PR="99"
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 6 && ! -e "${TEST_ROOT}/pr-close-args" ]] || return 1
	PR_COVERAGE_JSON='{"headRefOid":"head-current","baseRefOid":"base-current","baseRefName":"main","changedFiles":2,"files":[{"path":"package.json","changeType":"MODIFIED"},{"path":"bun.lock","changeType":"MODIFIED"}]}'
	CLOSED_ISSUES_JSON="[]"
	SUPERSEDING_PR=""
	return 0
}

test_completed_intake_without_replacement_does_not_duplicate() {
	local route_rc=0

	rm -f "${TEST_ROOT}/edit-calls" "${TEST_ROOT}/comment-calls"
	rm -f "${TEST_ROOT}/create-args" "${TEST_ROOT}/pr-close-args"
	OPEN_ISSUES_JSON="[]"
	CLOSED_ISSUES_JSON='[{"number":42,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","labels":[{"name":"origin:worker"},{"name":"status:done"},{"name":"solved:worker"}]}]'
	AUTHENTIC=1
	PR_LABELS=""
	PR_FINAL_JSON='{"state":"OPEN","headRefOid":"head-current","baseRefOid":"base-current","baseRefName":"main","labels":[]}'
	SUPERSEDING_PR=""
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 6 ]] || return 1
	[[ ! -e "${TEST_ROOT}/create-args" && ! -e "${TEST_ROOT}/pr-close-args" ]] || return 1
	assert_file_contains "evidence names zero-diff PR" "${TEST_ROOT}/idempotent-comment-args" "PR #99 merged with zero changed files"
	PR_FINAL_JSON=$(jq '.labels = [{"name":"hold-for-review"}]' <<<"$PR_FINAL_JSON")
	local before
	before=$(wc -l <"$LOGFILE")
	route_rc=0
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 6 && ! -e "${TEST_ROOT}/create-args" && ! -e "${TEST_ROOT}/pr-close-args" ]] || return 1
	[[ "$(<"${TEST_ROOT}/edit-calls")" == "30038 --repo owner/repo --add-label hold-for-review" ]] || return 1
	[[ "$(<"${TEST_ROOT}/comment-calls")" == "<!-- aidevops:dependabot-source-deferred intake=42 replacement=99 -->" ]] || return 1
	[[ "$(wc -l <"$LOGFILE")" == "$before" ]] || return 1
	PR_FINAL_JSON=$(jq '.labels = []' <<<"$PR_FINAL_JSON")
	printf 'PASS zero-diff closing reference yields one comment and one hold across two passes\n'
	CLOSED_ISSUES_JSON="[]"
	return 0
}

test_unavailable_completion_lookup_does_not_duplicate() {
	local route_rc=0

	rm -f "${TEST_ROOT}/create-args"
	OPEN_ISSUES_JSON="[]"
	CLOSED_ISSUE_LIST_FAIL=1
	AUTHENTIC=1
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 6 ]] || return 1
	[[ ! -e "${TEST_ROOT}/create-args" ]] || return 1
	assert_file_contains "unavailable completion evidence fails closed" \
		"$LOGFILE" "completed-intake reconciliation evidence unavailable; preserving source without duplicate intake"
	CLOSED_ISSUE_LIST_FAIL=0
	return 0
}

test_preserves_hold_when_terminal_issue_has_no_merged_replacement() {
	local route_rc=0

	rm -f "${TEST_ROOT}/pr-close-args"
	OPEN_ISSUES_JSON="[]"
	CLOSED_ISSUES_JSON='[{"number":42,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","labels":[{"name":"origin:worker"},{"name":"status:done"},{"name":"solved:worker"}]}]'
	AUTHENTIC=1
	PR_LABELS="needs-maintainer-review"
	SUPERSEDING_PR=""
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 6 ]] || return 1
	[[ ! -e "${TEST_ROOT}/pr-close-args" ]] || return 1
	CLOSED_ISSUES_JSON="[]"
	PR_LABELS=""
	return 0
}

test_preserves_hold_without_worker_solution_attribution() {
	local route_rc=0

	rm -f "${TEST_ROOT}/pr-close-args"
	OPEN_ISSUES_JSON="[]"
	CLOSED_ISSUES_JSON='[{"number":42,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","labels":[{"name":"origin:worker"},{"name":"status:done"},{"name":"solved:interactive"}]}]'
	AUTHENTIC=1
	PR_LABELS="needs-maintainer-review"
	SUPERSEDING_PR="99"
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 3 ]] || return 1
	[[ ! -e "${TEST_ROOT}/pr-close-args" ]] || return 1
	CLOSED_ISSUES_JSON="[]"
	PR_LABELS=""
	SUPERSEDING_PR=""
	return 0
}

test_unattributed_completed_intake_closes_superseded_source() {
	local route_rc=0

	rm -f "${TEST_ROOT}/create-args" "${TEST_ROOT}/pr-close-args"
	OPEN_ISSUES_JSON="[]"
	CLOSED_ISSUES_JSON='[{"number":42,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->\n<!-- aidevops:dependabot-intake-head head=head-current -->","labels":[{"name":"origin:worker"},{"name":"status:done"}]}]'
	AUTHENTIC=1
	PR_LABELS=""
	PR_FINAL_JSON='{"state":"OPEN","headRefOid":"head-current","baseRefOid":"base-current","baseRefName":"main","labels":[]}'
	BASE_TREE_JSON='{"truncated":false,"tree":[{"path":"package.json","type":"blob","mode":"100644","sha":"manifest-updated"},{"path":"bun.lock","type":"blob","mode":"100644","sha":"lock-updated"}]}'
	SUPERSEDING_PR="99"
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 4 ]] || return 1
	[[ ! -e "${TEST_ROOT}/create-args" ]] || return 1
	[[ -f "${TEST_ROOT}/pr-close-args" ]] || return 1
	printf 'PASS unattributed status:done intake with verified merged closer closes superseded source (GH#43221)\n'
	CLOSED_ISSUES_JSON="[]"
	SUPERSEDING_PR=""
	return 0
}

test_unattributed_completed_intake_mismatch_does_not_duplicate() {
	local route_rc=0

	rm -f "${TEST_ROOT}/create-args" "${TEST_ROOT}/pr-close-args"
	OPEN_ISSUES_JSON="[]"
	CLOSED_ISSUES_JSON='[{"number":42,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->\n<!-- aidevops:dependabot-intake-head head=head-current -->","labels":[{"name":"origin:worker"},{"name":"status:done"}]}]'
	AUTHENTIC=1
	PR_LABELS=""
	PR_FINAL_JSON='{"state":"OPEN","headRefOid":"head-current","baseRefOid":"base-current","baseRefName":"main","labels":[]}'
	BASE_TREE_JSON='{"truncated":false,"tree":[{"path":"package.json","type":"blob","mode":"100644","sha":"manifest-updated"},{"path":"bun.lock","type":"blob","mode":"100644","sha":"lock-sibling-updated"}]}'
	SUPERSEDING_PR="99"
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 6 ]] || return 1
	[[ ! -e "${TEST_ROOT}/create-args" && ! -e "${TEST_ROOT}/pr-close-args" ]] || return 1
	printf 'PASS unattributed status:done intake on same head does not create duplicate on base mismatch (GH#43221)\n'
	BASE_TREE_JSON='{"truncated":false,"tree":[{"path":"package.json","type":"blob","mode":"100644","sha":"manifest-updated"},{"path":"bun.lock","type":"blob","mode":"100644","sha":"lock-updated"}]}'
	CLOSED_ISSUES_JSON="[]"
	SUPERSEDING_PR=""
	return 0
}

test_preserves_hold_when_source_head_drifted() {
	local route_rc=0

	rm -f "${TEST_ROOT}/pr-close-args"
	OPEN_ISSUES_JSON="[]"
	CLOSED_ISSUES_JSON='[{"number":42,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","labels":[{"name":"origin:worker"},{"name":"status:done"},{"name":"solved:worker"}]}]'
	AUTHENTIC=1
	PR_LABELS="needs-maintainer-review"
	PR_FINAL_JSON='{"state":"OPEN","headRefOid":"head-changed","baseRefOid":"base-current","baseRefName":"main","labels":[{"name":"needs-maintainer-review"}]}'
	SUPERSEDING_PR="99"
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 6 ]] || return 1
	[[ ! -e "${TEST_ROOT}/pr-close-args" ]] || return 1
	CLOSED_ISSUES_JSON="[]"
	PR_FINAL_JSON='{"state":"OPEN","headRefOid":"head-current","baseRefOid":"base-current","baseRefName":"main","labels":[{"name":"needs-maintainer-review"}]}'
	PR_LABELS=""
	SUPERSEDING_PR=""
	return 0
}

test_preserves_source_when_base_drifts_after_coverage() {
	local route_rc=0

	rm -f "${TEST_ROOT}/pr-close-args"
	CLOSED_ISSUES_JSON='[{"number":42,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","labels":[{"name":"origin:worker"},{"name":"status:done"},{"name":"solved:worker"}]}]'
	PR_FINAL_JSON='{"state":"OPEN","headRefOid":"head-current","baseRefOid":"base-changed","baseRefName":"main","labels":[]}'
	SUPERSEDING_PR="99"
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 6 && ! -e "${TEST_ROOT}/pr-close-args" ]] || return 1
	PR_FINAL_JSON='{"state":"OPEN","headRefOid":"head-current","baseRefOid":"base-current","baseRefName":"main","labels":[{"name":"needs-maintainer-review"}]}'
	CLOSED_ISSUES_JSON="[]"
	SUPERSEDING_PR=""
	return 0
}

test_dry_run_reports_supersession_without_close() {
	local route_rc=0

	rm -f "${TEST_ROOT}/pr-close-args"
	OPEN_ISSUES_JSON="[]"
	CLOSED_ISSUES_JSON='[{"number":42,"body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","labels":[{"name":"origin:worker"},{"name":"status:done"},{"name":"solved:worker"}]}]'
	AUTHENTIC=1
	PR_LABELS="needs-maintainer-review"
	SUPERSEDING_PR="99"
	DRY_RUN=1 _pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 4 ]] || return 1
	[[ ! -e "${TEST_ROOT}/pr-close-args" ]] || return 1
	assert_file_contains "dry-run reports verified source supersession" "$LOGFILE" "would close as superseded by merged PR #99"
	CLOSED_ISSUES_JSON="[]"
	PR_LABELS=""
	SUPERSEDING_PR=""
	return 0
}

test_fails_closed_when_hold_state_is_unavailable() {
	local route_rc=0

	rm -f "${TEST_ROOT}/create-args"
	OPEN_ISSUES_JSON="[]"
	CLOSED_ISSUES_JSON="[]"
	AUTHENTIC=1
	PR_LABELS=""
	PR_VIEW_FAIL=1
	_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible" || route_rc=$?
	[[ "$route_rc" -eq 1 ]] || return 1
	[[ ! -e "${TEST_ROOT}/create-args" ]] || return 1
	assert_file_contains "unavailable hold state fails closed" "$LOGFILE" "live maintainer-review hold state unavailable; failing closed"
	PR_VIEW_FAIL=0
	return 0
}

test_dry_run_has_no_write() {
	rm -f "${TEST_ROOT}/create-args"
	OPEN_ISSUES_JSON="[]"
	CLOSED_ISSUES_JSON="[]"
	AUTHENTIC=1
	DRY_RUN=1 _pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "merge-conflict"
	[[ ! -e "${TEST_ROOT}/create-args" ]]
	return $?
}

test_concurrent_routes_create_once() {
	local worker_script="${TEST_ROOT}/concurrent-worker.sh"
	local shared_state="${TEST_ROOT}/concurrent-state"
	local create_count="${TEST_ROOT}/concurrent-create-count"
	local worker_one=""
	local worker_two=""

	mkdir -p "$shared_state"
	cat >"$worker_script" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

INTAKE_SCRIPT="$1"
TEST_ROOT="$2"
SHARED_STATE="$3"
CREATE_COUNT="$4"
export AIDEVOPS_TEMP_DIR="${TEST_ROOT}/concurrent-tmp"
export LOGFILE="${TEST_ROOT}/concurrent-pulse.log"
mkdir -p "$AIDEVOPS_TEMP_DIR"

_is_authentic_dependabot_pr() {
	local pr_number="$1"
	local repo_slug="$2"
	local pr_author="$3"
	local expected_head_sha="$4"
	[[ "$pr_number" == "30038" && "$repo_slug" == "owner/repo" \
		&& "$pr_author" == "app/dependabot" && "$expected_head_sha" == "head-current" ]]
	return $?
}

gh_issue_list() {
	if [[ -f "${SHARED_STATE}/created" ]]; then
		printf '%s\n' '[{"number":42,"url":"https://github.com/owner/repo/issues/42","body":"<!-- aidevops:dependabot-pr-intake repo=owner/repo pr=30038 -->","labels":[{"name":"origin:worker"},{"name":"dependencies"}]}]'
	else
		printf '%s\n' '[]'
	fi
	return 0
}

_gh_managed_label_names_snapshot() {
	printf '%s\n' 'dependencies'
	return 0
}

_gh_managed_label_create_runner() {
	return 0
}

gh_create_issue() {
	printf '%s\n' "$$" >>"$CREATE_COUNT"
	sleep 1
	: >"${SHARED_STATE}/created"
	printf '%s\n' 'https://github.com/owner/repo/issues/42'
	return 0
}

gh_pr_view() {
	if [[ " $* " == *" --json headRefOid,files "* ]]; then
		printf '%s\n' '{"headRefOid":"head-current","files":[{"path":"package.json"}]}'
	else
		printf '%s\n' ''
	fi
	return 0
}

# shellcheck source=../managed-label-provisioning-lib.sh
source "$(dirname "$INTAKE_SCRIPT")/managed-label-provisioning-lib.sh"
# shellcheck source=../pulse-dependabot-intake.sh
source "$INTAKE_SCRIPT"
_pulse_route_dependabot_pr_to_worker_issue "30038" "owner/repo" "app/dependabot" "head-current" "policy-ineligible"
exit 0
EOF
	chmod 700 "$worker_script"
	"$worker_script" "$INTAKE_SCRIPT" "$TEST_ROOT" "$shared_state" "$create_count" &
	worker_one=$!
	"$worker_script" "$INTAKE_SCRIPT" "$TEST_ROOT" "$shared_state" "$create_count" &
	worker_two=$!
	wait "$worker_one"
	wait "$worker_two"
	[[ "$(wc -l <"$create_count" | tr -d ' ')" == "1" ]]
	return $?
}

main() {
	setup_test_env
	trap teardown_test_env EXIT
	# shellcheck source=../managed-label-provisioning-lib.sh
	source "${SCRIPT_DIR}/../managed-label-provisioning-lib.sh"
	# shellcheck source=../pulse-dependabot-intake.sh
	source "$INTAKE_SCRIPT"
	# shellcheck source=../pulse-dispatch-dedup-layers.sh
	source "${SCRIPT_DIR}/../pulse-dispatch-dedup-layers.sh"
	test_creates_worker_ready_issue
	test_framework_scope_and_approval_reason
	test_provisions_missing_dependencies_label
	printf 'PASS missing dependencies label is provisioned once\n'
	test_existing_dependencies_label_skips_create
	printf 'PASS existing dependencies label skips create\n'
	test_label_provisioning_failure_creates_no_issue
	printf 'PASS label provisioning failure creates no issue\n'
	test_create_failure_logs_reason
	test_scope_read_fails_closed_on_head_drift
	test_scope_read_rejects_unsafe_markdown_path
	test_reuses_existing_issue
	printf 'PASS existing intake is idempotent\n'
	test_existing_issue_election_matches_dispatch_owner
	printf 'PASS intake lookup matches dispatch owner election\n'
	test_reconciles_idle_cross_runner_duplicate
	printf 'PASS idle cross-runner duplicate is reconciled\n'
	test_reconciliation_preserves_active_newer_owner
	printf 'PASS active newer intake remains canonical during reconciliation\n'
	test_rejects_unverified_author
	printf 'PASS unverified authors fail closed\n'
	test_classifies_human_modified_bot_branch
	test_configured_dependency_bot_routes_only_repairs
	test_preserves_explicit_maintainer_hold
	test_closes_policy_held_source_after_verified_replacement
	test_policy_only_replacement_preserves_source
	test_retargeted_head_creates_fresh_intake_once
	test_unavailable_coverage_evidence_preserves_source
	test_malformed_coverage_snapshot_preserves_source
	test_mode_mismatch_preserves_source
	test_duplicate_diff_path_preserves_source
	test_non_default_base_ref_preserves_source
	test_completed_intake_without_replacement_does_not_duplicate
	test_unavailable_completion_lookup_does_not_duplicate
	test_preserves_hold_when_terminal_issue_has_no_merged_replacement
	test_preserves_hold_without_worker_solution_attribution
	test_unattributed_completed_intake_closes_superseded_source
	test_unattributed_completed_intake_mismatch_does_not_duplicate
	test_preserves_hold_when_source_head_drifted
	test_preserves_source_when_base_drifts_after_coverage
	test_dry_run_reports_supersession_without_close
	test_fails_closed_when_hold_state_is_unavailable
	test_dry_run_has_no_write
	printf 'PASS dry-run performs no GitHub write\n'
	test_concurrent_routes_create_once
	printf 'PASS concurrent routes converge on one issue\n'
	test_target_level_dispatch_dedup
	printf 'PASS same-target intake dispatch elects one live owner\n'
	test_untrusted_marker_does_not_own_target
	printf 'PASS untrusted marker cannot own an intake target\n'
	test_consolidation_child_not_blocked_by_parent_target
	printf 'PASS consolidation child is not blocked by its parent target owner\n'
	test_target_lookup_failure_blocks_dispatch
	printf 'PASS unknown target lookup fails closed\n'
	test_saturated_target_lookup_blocks_dispatch
	printf 'PASS saturated target lookup fails closed\n'
	return 0
}

main "$@"
