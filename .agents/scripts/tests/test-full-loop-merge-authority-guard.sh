#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression coverage for GH#28622: every full-loop merge mode must apply the
# same live external/fork authority gate before invoking GitHub's merge API.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MERGE_SCRIPT="${SCRIPT_DIR}/../full-loop-helper-merge.sh"
# shellcheck source=../full-loop-helper-subject.sh
source "${SCRIPT_DIR}/../full-loop-helper-subject.sh"
# GH#40972: load moved subject and policy functions before extracting the rest.
# shellcheck source=../full-loop-helper-merge-message.sh
source "${SCRIPT_DIR}/../full-loop-helper-merge-message.sh"
# shellcheck source=../full-loop-helper-merge-policy.sh
source "${SCRIPT_DIR}/../full-loop-helper-merge-policy.sh"
# Authority gates moved from full-loop-helper-merge.sh to this module (GH#30748).
MERGE_AUTHORITY_SCRIPT="${SCRIPT_DIR}/../full-loop-helper-merge-authority.sh"
# REST fallback and transport revalidation moved to this module (GH#36968).
MERGE_TRANSPORT_SCRIPT="${SCRIPT_DIR}/../full-loop-helper-merge-transport.sh"
READINESS_SCRIPT="${SCRIPT_DIR}/../full-loop-helper-readiness.sh"
TEST_ROOT="$(mktemp -d -t full-loop-merge-authority.XXXXXX)"
EXTRACTED="${TEST_ROOT}/functions.sh"
CRYPTO_CALLS="${TEST_ROOT}/crypto-calls.log"
MERGE_CALLS="${TEST_ROOT}/merge-calls.log"
GUARD_CALLS="${TEST_ROOT}/guard-calls.log"
TRUSTED_CALLS="${TEST_ROOT}/trusted-calls.log"
ISSUE_SYNC_TRUST_CALLS="${TEST_ROOT}/issue-sync-trust-calls.log"
ISSUE_SYNC_HELPER="${TEST_ROOT}/review-bot-gate-helper.sh"
export ISSUE_SYNC_TRUST_CALLS
cat >"$ISSUE_SYNC_HELPER" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "check" ]]; then
	printf 'PASS\n'
	exit 0
fi
printf '%s\n' "$*" >>"${ISSUE_SYNC_TRUST_CALLS}"
[[ "${1:-}" == "is-trusted-issue-sync-pr" && -n "${4:-}" && "${FIXTURE_TRUSTED_ISSUE_SYNC:-0}" == "1" ]]
EOF
chmod +x "$ISSUE_SYNC_HELPER"
TESTS_RUN=0
TESTS_FAILED=0

cleanup() {
	rm -rf "$TEST_ROOT"
	return 0
}
trap cleanup EXIT

print_result() {
	local name="$1"
	local passed="$2"
	local detail="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$passed" -eq 0 ]]; then
		printf 'PASS %s\n' "$name"
		return 0
	fi
	printf 'FAIL %s' "$name"
	[[ -n "$detail" ]] && printf ': %s' "$detail"
	printf '\n'
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

extract_function() {
	local function_name="$1"
	awk -v fn="$function_name" '
      index($0, fn "() {") == 1 { capture = 1 }
      capture { print }
      capture && $0 == "}" { exit }
    ' "$MERGE_SCRIPT" "$MERGE_AUTHORITY_SCRIPT" "$MERGE_TRANSPORT_SCRIPT" "${SCRIPT_DIR}/../full-loop-helper.sh" "${SCRIPT_DIR}/../full-loop-helper-commit.sh" >>"$EXTRACTED"
	return 0
}

extract_readiness_function() {
	local function_name="$1"
	awk -v fn="$function_name" '
      index($0, fn "() {") == 1 { capture = 1 }
      capture { print }
      capture && $0 == "}" { exit }
    ' "$READINESS_SCRIPT" >>"$EXTRACTED"
	return 0
}

load_functions() {
	: >"$EXTRACTED"
	extract_function _merge_closing_refs_have_repository
	extract_function _merge_linked_issue_numbers
	extract_function _merge_linked_cross_repo_references
	extract_function _merge_issue_requires_maintainer_review
	extract_function _merge_author_has_write_authority
	extract_function _flm_merge_read_timeout
	extract_function _merge_is_trusted_issue_sync_pr
	extract_function _merge_is_authentic_configured_dependency_bot_pr
	extract_function _merge_collect_linked_issue_authority_gaps
	extract_function _merge_report_author_lookup_failure
	extract_function _merge_pr_label_holds_clear
	extract_function _issue_json_has_trusted_pr_only_contract
	extract_function _issue_pr_only_contract_state
	extract_function _merge_headless_pr_only_scope_clear
	extract_function _merge_parent_task_open_children_clear
	extract_function _ensure_pr_hold_label_provisioned
	extract_function _apply_pr_only_hold
	extract_function _commit_and_pr_publish
	extract_function _merge_authority_metadata_valid
	extract_function _merge_is_headless_session
	extract_function _merge_interactive_preference_clear
	extract_function _merge_closing_link_consistent
	extract_function _merge_collect_external_authority_gaps
	extract_function _merge_linked_issue_authority_clear
	extract_function _merge_guard_admin_merge_maintainer_review
	extract_function _merge_resolve_conventional_type_from_commits
	extract_function _merge_resolve_squash_subject
	extract_function _merge_resolve_subject_for_method
	extract_function _merge_describe_flags
	extract_function _merge_rest_fallback
	extract_function _merge_pr_merged_at_head
	extract_function _merge_report_already_merged_at_head
	extract_function _merge_revalidate_transport_authority
	extract_function _merge_verify_rbg_override_approval
	extract_function _merge_execute
	extract_function cmd_commit_and_pr
	extract_function _require_commit_and_pr_inputs
	extract_function _commit_and_pr_validate_title
	extract_function _parse_commit_and_pr_args
	extract_function _validate_keep_issue_open_request
	extract_function _issue_authorizes_partial_delivery
	extract_function _compose_pr_title
	extract_function _derive_pr_title_prefix
	extract_readiness_function _full_loop_rbg_override_active
	extract_readiness_function _full_loop_enforce_review_thread_gate
	extract_readiness_function cmd_pre_merge_gate
	extract_readiness_function _full_loop_report_external_authority_preflight
	# shellcheck source=/dev/null
	source "$EXTRACTED"
	# GH#39027: extracted readiness output renders its prefix via approval_cli_prefix.
	# shellcheck source=../shared-approval-cli.sh
	source "${SCRIPT_DIR}/../shared-approval-cli.sh"
	# GH#42671: keep real prefix rendering, but do not discover the runner's
	# user-local launcher (or sudo command) in canonical approval assertions.
	_approval_cli_launcher() {
		printf '/usr/bin/aidevops\n'
		return 0
	}
	# Unregistered fixture repos: the Cloudron release gate makes no API calls.
	export AIDEVOPS_REPOS_FILE="${TEST_ROOT}/no-repos.json"
	# shellcheck source=../cloudron-release-merge-guard-lib.sh
	source "${MERGE_AUTHORITY_SCRIPT%/*}/cloudron-release-merge-guard-lib.sh"
	return 0
}

FIXTURE_PR_JSON=""
FIXTURE_PERMISSION="write"
FIXTURE_PERMISSION_FAIL=0
FIXTURE_PR_LOOKUP_FAIL=0
FIXTURE_ISSUE_LABELS=""
FIXTURE_ISSUE_LOOKUP_FAIL=0
FIXTURE_CROSS_ISSUE_LABELS=""
FIXTURE_ISSUE_APPROVED=0
FIXTURE_PR_APPROVED=0
FIXTURE_GH_MODE="guard"
FIXTURE_TRUSTED_DEPENDABOT=0
FIXTURE_TRUSTED_ISSUE_SYNC=0
export FIXTURE_TRUSTED_ISSUE_SYNC
FIXTURE_ISSUE_JSON='{"author_association":"OWNER","body":"plain brief"}'
FIXTURE_ISSUE_API_FAIL=0
FIXTURE_HOLD_LABELS_CSV=""
FIXTURE_HOLD_PROVISION_FAIL=0
FIXTURE_LABEL_EDIT_FAIL=0
ISSUE_API_CALLS="${TEST_ROOT}/issue-api-calls.log"
ISSUE_VIEW_CALLS="${TEST_ROOT}/issue-view-calls.log"
HOLD_PROVISION_CALLS="${TEST_ROOT}/hold-provision-calls.log"
LABEL_EDIT_CALLS="${TEST_ROOT}/label-edit-calls.log"
PR_ONLY_MARKER='<!-- aidevops:completion-contract:pr-only/v1 -->'
AUTHORITY_GUARD_PASS=1
AUTHORITY_GUARD_FAIL_ON_CALL=0
FULL_LOOP_MERGE_SUBJECT_FLAG="--subject"
# cmd_pre_merge_gate resolves its verifier directory from the commit library.
_FULL_LOOP_COMMIT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

print_error() {
	local message="$1"
	printf 'ERROR %s\n' "$message" >&2
	return 0
}

print_warning() {
	local message="$1"
	printf 'WARNING %s\n' "$message" >&2
	return 0
}

print_info() {
	local message="$1"
	printf 'INFO %s\n' "$message" >&2
	return 0
}

print_success() {
	local message="$1"
	printf 'OK %s\n' "$message" >&2
	return 0
}

_flm_gh_write() {
	"$@"
	return $?
}

# Production reads add bounded admission retry; the stubbed gh is local.
_merge_with_admission_retry() {
	"$@"
	return $?
}

_flm_gh_read() {
	"$@"
	return $?
}

# GH#27137 thread count is covered by the lib; fixtures set the stubbed count.
FIXTURE_BOT_THREADS=0
_FULL_LOOP_BLOCKER_REVIEW_BOT="review-bot"
review_thread_gate_unresolved_bot_count() {
	printf '%s\n' "$FIXTURE_BOT_THREADS"
	return 0
}

# Actions-unavailable admin capability has separate coverage; these fixtures
# exercise the authority guard that follows it.
_merge_check_admin_capability() {
	return 0
}

_merge_run_bounded_write() {
	local pr_number="$1"
	local repo="$2"
	local expected_head_sha="$3"
	local write_rc=0
	: "$pr_number" "$repo" "$expected_head_sha"
	shift 3
	_MERGE_WRITE_OUTPUT=""
	_MERGE_WRITE_OUTPUT=$(_flm_gh_write "$@" 2>&1) || write_rc=$?
	return "$write_rc"
}

gh() {
	local command="${1:-}"
	local subcommand="${2:-}"
	if [[ "$command" == "api" && "$subcommand" == "repos/owner/repo/pulls/900/commits?per_page=100" ]]; then
		printf '%s\n' '[[{"sha":"head-current","commit":{"message":"fix: preserve exact-head merge authority"}}]]'
		return 0
	fi
	if [[ "$FIXTURE_GH_MODE" == "merge" && "$command" == "pr" && "$subcommand" == "merge" ]]; then
		printf '%s\n' "$*" >>"$MERGE_CALLS"
		printf 'merged\n'
		return 0
	fi
	if [[ "$command" == "pr" && "$subcommand" == "view" ]]; then
		[[ "$FIXTURE_PR_LOOKUP_FAIL" -eq 0 ]] || return 1
		if [[ "$*" == *"--json labels --jq"* ]]; then
			printf '%s\n' "$FIXTURE_HOLD_LABELS_CSV"
			return 0
		fi
		if [[ "$*" == *"--json title"* ]]; then
			printf '%s\n' '{"title":"GH#28622: preserve exact-head merge authority","commits":[{"messageHeadline":"fix: preserve exact-head merge authority"}]}'
			return 0
		fi
		printf '%s\n' "$FIXTURE_PR_JSON"
		return 0
	fi
	if [[ "$command" == "api" && "$*" == *"/issues/"*"/comments"* ]]; then
		printf '%s\n' "${FIXTURE_PR_COMMENTS_JSON:-[[]]}"
		return 0
	fi
	if [[ "$command" == "issue" && "$subcommand" == "view" ]]; then
		[[ "$FIXTURE_ISSUE_LOOKUP_FAIL" -eq 0 ]] || return 1
		printf '%s\n' "$*" >>"$ISSUE_VIEW_CALLS"
		if [[ "$*" == *"--repo owner/repo-b "* ]]; then
			printf '%s\n' "$FIXTURE_CROSS_ISSUE_LABELS"
			return 0
		fi
		printf '%s\n' "$FIXTURE_ISSUE_LABELS"
		return 0
	fi
	if [[ "$command" == "api" && "$subcommand" =~ ^repos/[^/]+/[^/]+/issues/[0-9]+$ ]]; then
		printf '%s\n' "$subcommand" >>"$ISSUE_API_CALLS"
		[[ "$FIXTURE_ISSUE_API_FAIL" -eq 0 ]] || return 1
		if [[ "$subcommand" == repos/owner/repo-b/issues/* && -n "${FIXTURE_CROSS_ISSUE_JSON:-}" ]]; then
			printf '%s\n' "$FIXTURE_CROSS_ISSUE_JSON"
			return 0
		fi
		printf '%s\n' "$FIXTURE_ISSUE_JSON"
		return 0
	fi
	if [[ "$command" == "api" && "$subcommand" == *"/collaborators/"*"/permission" ]]; then
		[[ "$FIXTURE_PERMISSION_FAIL" -eq 0 ]] || return 1
		printf '%s\n' "$FIXTURE_PERMISSION"
		return 0
	fi
	return 1
}

# Production full-loop loads the shared App-aware permission helper. Model its
# contract here, including the `none` verdict used for a confirmed 404.
_gh_collaborator_permission_lookup() {
	local repo="$1"
	local author="$2"
	local out_var="${3:-}"
	[[ -n "$repo" && -n "$author" ]] || return 2
	[[ "$FIXTURE_PERMISSION_FAIL" -ne 75 ]] || return 75
	[[ "$FIXTURE_PERMISSION_FAIL" -eq 0 ]] || return 2
	if [[ -n "$out_var" ]]; then
		printf -v "$out_var" '%s' "$FIXTURE_PERMISSION"
	else
		printf '%s\n' "$FIXTURE_PERMISSION"
	fi
	return 0
}

_merge_target_crypto_approved() {
	local target_type="$1"
	local target_number="$2"
	local repo="$3"
	local expected_head_sha="${4:-}"
	printf '%s %s %s %s\n' "$target_type" "$target_number" "$repo" "$expected_head_sha" >>"$CRYPTO_CALLS"
	if [[ "$target_type" == "issue" ]]; then
		[[ "$FIXTURE_ISSUE_APPROVED" -eq 1 ]]
		return $?
	fi
	[[ "$FIXTURE_PR_APPROVED" -eq 1 && -n "$expected_head_sha" ]]
	return $?
}

_is_trusted_dependabot_update_pr() {
	local pr_number="$1"
	local repo="$2"
	local author="${3:-}"
	local expected_head_sha="${4:-}"
	printf '%s %s %s %s\n' "$pr_number" "$repo" "$author" "$expected_head_sha" >>"$TRUSTED_CALLS"
	[[ "$FIXTURE_TRUSTED_DEPENDABOT" -eq 1 && "$author" == "dependabot[bot]" && -n "$expected_head_sha" ]]
	return $?
}

_full_loop_review_bot_gate_helper_path() {
	printf '%s\n' "$ISSUE_SYNC_HELPER"
	return 0
}

_full_loop_verify_pr_readiness() {
	if [[ "${FIXTURE_READINESS_RC:-0}" -ne 0 ]]; then
		FULL_LOOP_PR_CHECK_STATUS="${FIXTURE_CHECK_STATUS:-}"
		FULL_LOOP_PR_FAILURE_EVIDENCE="${FIXTURE_FAILURE_EVIDENCE:-}"
		return 1
	fi
	return 0
}

set_pr_fixture() {
	local author="$1"
	local labels_json="$2"
	local is_fork="$3"
	local issues_json="$4"
	local body="$5"
	local head_sha="${6:-head-current}"
	FIXTURE_PR_JSON=$(jq -nc \
		--arg author "$author" \
		--arg head "$head_sha" \
		--arg body "$body" \
		--argjson labels "$labels_json" \
		--argjson fork "$is_fork" \
		--argjson issues "$issues_json" \
		'($issues | map(.repository //= {owner:{login:"owner"},name:"repo"})) as $issues
		| {author:{login:$author},labels:$labels,isCrossRepository:$fork,headRefOid:$head,closingIssuesReferences:$issues,body:$body}')
	return 0
}

reset_fixture() {
	FIXTURE_PERMISSION="write"
	FIXTURE_PERMISSION_FAIL=0
	FIXTURE_PR_LOOKUP_FAIL=0
	FIXTURE_ISSUE_LABELS=""
	FIXTURE_ISSUE_LOOKUP_FAIL=0
	FIXTURE_CROSS_ISSUE_LABELS=""
	FIXTURE_ISSUE_APPROVED=0
	FIXTURE_PR_APPROVED=0
	FIXTURE_GH_MODE="guard"
	FIXTURE_TRUSTED_DEPENDABOT=0
	FIXTURE_TRUSTED_ISSUE_SYNC=0
	export FIXTURE_TRUSTED_ISSUE_SYNC
	FIXTURE_ISSUE_JSON='{"author_association":"OWNER","body":"plain brief"}'
	FIXTURE_ISSUE_API_FAIL=0
	FIXTURE_HOLD_LABELS_CSV=""
	FIXTURE_HOLD_PROVISION_FAIL=0
	FIXTURE_LABEL_EDIT_FAIL=0
	FIXTURE_READINESS_RC=0
	FIXTURE_CHECK_STATUS=""
	FIXTURE_FAILURE_EVIDENCE=""
	unset FULL_LOOP_HEADLESS AIDEVOPS_HEADLESS WORKER_ISSUE_NUMBER WORKER_REPO_SLUG
	FULL_LOOP_EXTERNAL_AUTHORITY_APPROVAL_TARGETS=()
	AUTHORITY_GUARD_PASS=1
	AUTHORITY_GUARD_FAIL_ON_CALL=0
	: >"$ISSUE_API_CALLS"
	: >"$ISSUE_VIEW_CALLS"
	: >"$HOLD_PROVISION_CALLS"
	: >"$LABEL_EDIT_CALLS"
	: >"$CRYPTO_CALLS"
	: >"$MERGE_CALLS"
	: >"$GUARD_CALLS"
	: >"$TRUSTED_CALLS"
	: >"$ISSUE_SYNC_TRUST_CALLS"
	set_pr_fixture maintainer '[]' false '[]' ''
	return 0
}

test_trusted_issue_sync_authority() {
	reset_fixture
	set_pr_fixture 'app/github-actions' '[]' false '[]' '<!-- aidevops:issue-sync-todo-pr -->'
	FIXTURE_PERMISSION="none"
	FIXTURE_TRUSTED_ISSUE_SYNC=1
	export FIXTURE_TRUSTED_ISSUE_SYNC
	expect_guard_result "exact-head repository-generated Issue Sync PR passes without linked issue or crypto" 0
	if grep -q '^is-trusted-issue-sync-pr 900 owner/repo head-current$' "$ISSUE_SYNC_TRUST_CALLS" && [[ ! -s "$CRYPTO_CALLS" ]]; then
		print_result "trusted Issue Sync authority is bound to the exact PR head" 0
	else
		print_result "trusted Issue Sync authority is bound to the exact PR head" 1 \
			"trust=$(<"$ISSUE_SYNC_TRUST_CALLS") crypto=$(<"$CRYPTO_CALLS")"
	fi

	reset_fixture
	set_pr_fixture 'app/github-actions' '[{"name":"needs-maintainer-review"}]' false '[]' '<!-- aidevops:issue-sync-todo-pr -->'
	FIXTURE_PERMISSION="none"
	FIXTURE_TRUSTED_ISSUE_SYNC=1
	export FIXTURE_TRUSTED_ISSUE_SYNC
	expect_guard_result "live PR NMR still blocks trusted Issue Sync automation" 1
	if [[ ! -s "$ISSUE_SYNC_TRUST_CALLS" ]]; then
		print_result "NMR hold is evaluated before the Issue Sync exception" 0
	else
		print_result "NMR hold is evaluated before the Issue Sync exception" 1 "unexpected trust call"
	fi

	reset_fixture
	set_pr_fixture 'app/github-actions' '[]' false '[]' '<!-- aidevops:issue-sync-todo-pr -->'
	FIXTURE_PERMISSION="none"
	expect_guard_result "unverified Actions automation remains on fail-closed external path" 1

	reset_fixture
	set_pr_fixture 'app/github-actions' '[]' false '[{"number":42}]' 'Resolves #42'
	FIXTURE_PERMISSION="none"
	FIXTURE_TRUSTED_ISSUE_SYNC=1
	export FIXTURE_TRUSTED_ISSUE_SYNC
	FIXTURE_ISSUE_LABELS="needs-maintainer-review"
	expect_guard_result "linked issue NMR still blocks trusted Issue Sync automation" 1

	reset_fixture
	set_pr_fixture 'app/github-actions' '[]' false '[]' '<!-- aidevops:issue-sync-todo-pr -->'
	FIXTURE_PERMISSION="none"
	FIXTURE_TRUSTED_ISSUE_SYNC=1
	export FIXTURE_TRUSTED_ISSUE_SYNC
	expect_guard_result "head drift blocks before Issue Sync trust reuse" 1 head-stale
	return 0
}

expect_guard_result() {
	local name="$1"
	local expected_rc="$2"
	local expected_head="${3:-head-current}"
	local actual_rc=0
	_merge_guard_admin_merge_maintainer_review 900 owner/repo "$expected_head" >/dev/null 2>&1 || actual_rc=$?
	if [[ "$actual_rc" -eq "$expected_rc" ]]; then
		print_result "$name" 0
	else
		print_result "$name" 1 "expected rc=$expected_rc, got rc=$actual_rc"
	fi
	return 0
}

test_trusted_dependabot_authority() {
	reset_fixture
	set_pr_fixture 'dependabot[bot]' '[]' false '[]' 'Dependabot dependency update'
	FIXTURE_PERMISSION="none"
	FIXTURE_TRUSTED_DEPENDABOT=1
	expect_guard_result "exact-head trusted Dependabot passes without linked issue or crypto" 0
	if grep -q '^900 owner/repo dependabot\[bot\] head-current$' "$TRUSTED_CALLS" && [[ ! -s "$CRYPTO_CALLS" ]]; then
		print_result "trusted Dependabot authority is bound to the exact PR head" 0
	else
		print_result "trusted Dependabot authority is bound to the exact PR head" 1 "trusted=$(<"$TRUSTED_CALLS") crypto=$(<"$CRYPTO_CALLS")"
	fi

	reset_fixture
	set_pr_fixture 'dependabot[bot]' '[{"name":"needs-maintainer-review"}]' false '[]' ''
	FIXTURE_PERMISSION="none"
	FIXTURE_TRUSTED_DEPENDABOT=1
	expect_guard_result "live PR NMR still blocks trusted Dependabot" 1
	if [[ ! -s "$TRUSTED_CALLS" ]]; then
		print_result "NMR hold is evaluated before the Dependabot exception" 0
	else
		print_result "NMR hold is evaluated before the Dependabot exception" 1 "unexpected trust call"
	fi

	reset_fixture
	set_pr_fixture 'dependabot[bot]' '[]' false '[]' ''
	FIXTURE_PERMISSION="none"
	expect_guard_result "unverified Dependabot remains on fail-closed external path" 1

	reset_fixture
	set_pr_fixture 'dependabot[bot]' '[]' false '[{"number":42}]' 'Resolves #42'
	FIXTURE_PERMISSION="none"
	FIXTURE_TRUSTED_DEPENDABOT=1
	FIXTURE_ISSUE_LABELS="needs-maintainer-review"
	expect_guard_result "linked issue NMR still blocks trusted Dependabot" 1
	if [[ ! -s "$CRYPTO_CALLS" ]]; then
		print_result "trusted Dependabot linked-issue NMR blocks before crypto" 0
	else
		print_result "trusted Dependabot linked-issue NMR blocks before crypto" 1 "unexpected crypto verification"
	fi
	return 0
}

test_configured_dependency_bot_authority() {
	local dep_repos="${TEST_ROOT}/dep-bot-repos.json"
	printf '%s\n' '{"initialized_repos":[{"slug":"owner/repo","trusted_dependency_bots":["acme-renovate"]}]}' >"$dep_repos"

	# Source the real repos.json allowlist resolver while stubbing only the
	# exact-head GraphQL authenticity probe so all cases remain offline.
	# shellcheck source=../trusted-dependabot-lib.sh
	source "${SCRIPT_DIR}/../trusted-dependabot-lib.sh"
	local dep_bot_authentic=0
	_is_authentic_dependency_bot_pr() {
		[[ "$dep_bot_authentic" -eq 1 && "$5" == "acme-renovate" && "$4" == "head-current" ]]
		return $?
	}
	local AIDEVOPS_REPOS_JSON="$dep_repos"
	export AIDEVOPS_REPOS_JSON

	# 1. Configured Renovate App with authentic exact-head commits and V2 PR approval
	# passes without a linked issue and never fails on collaborator permission lookup.
	reset_fixture
	set_pr_fixture 'app/acme-renovate' '[]' false '[]' 'Renovate dependency update'
	FIXTURE_PERMISSION_FAIL=1
	FIXTURE_PR_APPROVED=1
	dep_bot_authentic=1
	expect_guard_result "configured Renovate App with exact-head V2 PR approval passes without linked issue (GH#43884)" 0

	# 2. Same PR without V2 PR approval blocks merge and reports pr:900 (never permission lookup error).
	reset_fixture
	set_pr_fixture 'app/acme-renovate' '[]' false '[]' 'Renovate dependency update'
	FIXTURE_PERMISSION_FAIL=1
	FIXTURE_PR_APPROVED=0
	dep_bot_authentic=1
	local unapproved_out="" unapproved_rc=0
	unapproved_out=$(_merge_guard_admin_merge_maintainer_review 900 owner/repo head-current 2>&1) || unapproved_rc=$?
	if [[ "$unapproved_rc" -eq 1 && "$unapproved_out" == *"lacks V2 merge authority for the current head"* &&
		"$unapproved_out" != *"unable to verify live repository permission"* ]]; then
		print_result "configured Renovate App without V2 approval requires exact-head PR approval without lookup error" 0
	else
		print_result "configured Renovate App without V2 approval requires exact-head PR approval without lookup error" 1 "rc=$unapproved_rc out=$unapproved_out"
	fi

	# 3. Unlisted Renovate App stays refused (no linked issue, never bypasses).
	reset_fixture
	set_pr_fixture 'app/other-renovate' '[]' false '[]' 'Unlisted Renovate update'
	FIXTURE_PERMISSION_FAIL=1
	FIXTURE_PR_APPROVED=1
	dep_bot_authentic=1
	expect_guard_result "unlisted Renovate App remains refused without linked issue" 1

	# 4. Fork head from configured Renovate App stays refused.
	reset_fixture
	set_pr_fixture 'app/acme-renovate' '[]' true '[]' 'Fork Renovate update'
	FIXTURE_PERMISSION_FAIL=1
	FIXTURE_PR_APPROVED=1
	dep_bot_authentic=1
	expect_guard_result "fork head from configured Renovate App remains refused" 1

	# 5. Head with non-bot commit (authenticity fails) stays refused.
	reset_fixture
	set_pr_fixture 'app/acme-renovate' '[]' false '[]' 'Tampered Renovate update'
	FIXTURE_PERMISSION_FAIL=1
	FIXTURE_PR_APPROVED=1
	dep_bot_authentic=0
	expect_guard_result "configured Renovate App with non-bot commit remains refused" 1

	# 6. Live PR needs-maintainer-review still blocks configured Renovate App.
	reset_fixture
	set_pr_fixture 'app/acme-renovate' '[{"name":"needs-maintainer-review"}]' false '[]' 'Held Renovate update'
	FIXTURE_PERMISSION_FAIL=1
	FIXTURE_PR_APPROVED=1
	dep_bot_authentic=1
	expect_guard_result "live PR NMR still blocks configured Renovate App" 1

	unset -f _trusted_dependency_bot_repos_json _trusted_dependency_bot_slug _trusted_dependency_bot_for_author _is_authentic_dependency_bot_pr _is_authentic_dependabot_pr _trusted_dependabot_snapshot_is_authentic
	unset _TRUSTED_DEPENDABOT_LIB_LOADED AIDEVOPS_REPOS_JSON
	return 0
}

test_interactive_merge_preference() (
	local SCRIPT_DIR
	SCRIPT_DIR="$(cd "${BASH_SOURCE[0]%/*}/.." && pwd)"
	reset_fixture
	unset WORKER_SESSION_KEY Claude_HEADLESS GITHUB_ACTIONS
	# Isolate preferences from the runner while exercising the real Pulse policy.
	local REPOS_JSON="${TEST_ROOT}/absent-repos.json"
	local AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE=false
	set_pr_fixture maintainer '[{"name":"origin:interactive"}]' false '[]' ''
	expect_guard_result "human-owned interactive merge remains unchanged" 0
	FULL_LOOP_HEADLESS=true
	expect_guard_result "headless interactive PR requires manual merge" 1
	local output=""
	output=$(_merge_guard_admin_merge_maintainer_review 900 owner/repo head-current 2>&1) || true
	if [[ "$output" == *"Merge blocked by GH#23238 interactive manual-merge preference"* ]]; then
		print_result "manual preference refusal names GH#23238" 0
	else
		print_result "manual preference refusal names GH#23238" 1 "$output"
	fi
	unset FULL_LOOP_HEADLESS
	WORKER_SESSION_KEY=supervisor-pulse
	expect_guard_result "supervisor cannot bypass interactive preference" 1
	set_pr_fixture maintainer '[{"name":"origin:interactive"},{"name":"allow-auto-merge"}]' false '[]' ''
	expect_guard_result "explicit auto-merge label permits headless merge" 0
	set_pr_fixture maintainer '[{"name":"origin:interactive"}]' false '[]' ''
	AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE=true
	expect_guard_result "configured opt-in permits headless merge" 0
	AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE=false
	set_pr_fixture maintainer '[]' false '[]' ''
	expect_guard_result "worker-origin merge remains unchanged" 0
	# GH#43916: under default interactive preference (env unset), verified
	# origin:worker-takeover permits headless merge; unverified bare labels,
	# lockdown, cross-repo reclaim, and explicit repos.json false fail closed.
	unset AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE
	local FIXTURE_PR_COMMENTS_JSON='[[]]'
	local FIXTURE_CROSS_ISSUE_JSON=""
	set_pr_fixture maintainer '[{"name":"origin:interactive"},{"name":"origin:worker-takeover"}]' false '[]' ''
	expect_guard_result "unverified bare worker-takeover label fails closed" 1
	FIXTURE_PR_COMMENTS_JSON='[[{"user":{"login":"pulse-runner"},"body":"<!-- pulse-interactive-handover -->\n## Worker takeover"}]]'
	expect_guard_result "verified worker-takeover handover permits headless merge" 0
	set_pr_fixture maintainer '[{"name":"origin:interactive"},{"name":"origin:worker-takeover"},{"name":"no-takeover"}]' false '[]' ''
	expect_guard_result "no-takeover blocks verified worker-takeover handover" 1
	# Lockdown (status:in-review + no-auto-dispatch, no local stamp) blocks takeover
	set_pr_fixture maintainer '[{"name":"origin:interactive"},{"name":"origin:worker-takeover"}]' false '[{"number":42}]' 'Resolves #42'
	FIXTURE_ISSUE_JSON='{"state":"open","labels":[{"name":"status:in-review"},{"name":"no-auto-dispatch"}]}'
	expect_guard_result "lockdown issue without local stamp blocks verified worker-takeover" 1
	# Ordinary continuation issue (status:in-review without no-auto-dispatch) remains allowed
	FIXTURE_ISSUE_JSON='{"state":"open","labels":[{"name":"status:in-review"},{"name":"auto-dispatch"}]}'
	expect_guard_result "ordinary continuation status:in-review issue permits verified worker-takeover" 0
	# Cross-repo claimed issue blocks even when local issue is clean
	local xref_takeover='[{"number":461,"repository":{"owner":{"login":"owner"},"name":"repo-b"}}]'
	set_pr_fixture maintainer '[{"name":"origin:interactive"},{"name":"origin:worker-takeover"}]' false "$xref_takeover" 'Resolves owner/repo-b#461'
	FIXTURE_CROSS_ISSUE_JSON='{"state":"open","labels":[{"name":"status:claimed"}]}'
	expect_guard_result "cross-repo claimed issue blocks verified worker-takeover" 1
	# Explicit repos.json boolean false blocks verified takeover
	set_pr_fixture maintainer '[{"name":"origin:interactive"},{"name":"origin:worker-takeover"}]' false '[]' ''
	printf '{"initialized_repos":[{"slug":"owner/repo","interactive_pr_auto_merge":false}]}' >"${TEST_ROOT}/repo-false.json"
	REPOS_JSON="${TEST_ROOT}/repo-false.json"
	expect_guard_result "explicit repos.json boolean false blocks verified worker-takeover" 1
	REPOS_JSON="${TEST_ROOT}/absent-repos.json"
	[[ "$TESTS_FAILED" -eq 0 ]] || return 1
	return 0
)

test_authority_guard() {
	reset_fixture
	expect_guard_result "internal maintainer PR passes without crypto" 0

	reset_fixture
	set_pr_fixture external '[{"name":"needs-maintainer-review"}]' false '[]' ''
	FIXTURE_PERMISSION="none"
	expect_guard_result "live PR NMR blocks before external authority" 1

	reset_fixture
	FIXTURE_PERMISSION_FAIL=1
	expect_guard_result "author permission lookup failure blocks" 1

	reset_fixture
	FIXTURE_PERMISSION_FAIL=75
	local deferred_output="" deferred_rc=0
	deferred_output=$(_merge_collect_external_authority_gaps 900 owner/repo head-current 2>&1) || deferred_rc=$?
	if [[ "$deferred_rc" -eq 1 && "$deferred_output" == *"Merge deferred:"* &&
		"$deferred_output" != *"unable to verify live repository permission"* && ! -s "$CRYPTO_CALLS" ]]; then
		print_result "deferred author permission read fails closed without permission failure" 0
	else
		print_result "deferred author permission read fails closed without permission failure" 1 "$deferred_output"
	fi

	reset_fixture
	set_pr_fixture external '[]' false '[]' ''
	FIXTURE_PERMISSION="none"
	expect_guard_result "unlabeled external PR without linked issue blocks" 1

	reset_fixture
	set_pr_fixture maintainer '[{"name":"external-contributor"}]' false '[]' ''
	expect_guard_result "external label overrides live write permission" 1

	reset_fixture
	set_pr_fixture maintainer '[]' true '[]' ''
	expect_guard_result "fork metadata requires external authority" 1

	reset_fixture
	set_pr_fixture external '[]' false '[{"number":42}]' 'Resolves #42'
	FIXTURE_PERMISSION="none"
	FIXTURE_ISSUE_LABELS="needs-maintainer-review"
	expect_guard_result "linked issue live NMR blocks" 1

	reset_fixture
	set_pr_fixture external '[]' false '[{"number":42}]' 'Resolves #42'
	FIXTURE_PERMISSION="none"
	expect_guard_result "external linked issue without crypto blocks" 1

	reset_fixture
	set_pr_fixture external '[]' false '[{"number":42}]' 'Resolves #42'
	FIXTURE_PERMISSION="none"
	FIXTURE_ISSUE_APPROVED=1
	expect_guard_result "external PR without exact-head V2 authority blocks" 1

	reset_fixture
	set_pr_fixture external '[]' false '[{"number":42}]' 'Resolves #42'
	FIXTURE_PERMISSION="none"
	FIXTURE_ISSUE_APPROVED=1
	FIXTURE_PR_APPROVED=1
	expect_guard_result "external PR with issue and exact-head authority passes" 0
	if grep -q '^issue 42 owner/repo ' "$CRYPTO_CALLS" &&
		grep -q '^pr 900 owner/repo head-current$' "$CRYPTO_CALLS"; then
		print_result "external success verifies issue and exact PR head" 0
	else
		print_result "external success verifies issue and exact PR head" 1 "crypto calls did not bind both authorities"
	fi

	reset_fixture
	set_pr_fixture external '[]' false '[{"number":42}]' 'Resolves #42'
	FIXTURE_PERMISSION="none"
	FIXTURE_ISSUE_APPROVED=1
	FIXTURE_PR_APPROVED=1
	expect_guard_result "head drift blocks before crypto reuse" 1 head-stale

	reset_fixture
	FIXTURE_ISSUE_LOOKUP_FAIL=1
	set_pr_fixture maintainer '[]' false '[{"number":42}]' 'Resolves #42'
	expect_guard_result "linked issue metadata failure blocks" 1

	reset_fixture
	FIXTURE_PR_JSON='{"author":null}'
	expect_guard_result "malformed PR authority metadata blocks" 1

	reset_fixture
	set_pr_fixture maintainer '[]' false '[{"number":42}]' 'Resolves #42'
	expect_guard_result "internal linked issue without hold passes without crypto" 0
	if [[ ! -s "$CRYPTO_CALLS" ]]; then
		print_result "internal PR does not require external crypto" 0
	else
		print_result "internal PR does not require external crypto" 1 "unexpected crypto verification"
	fi
	return 0
}

# GH#34466: closing references bind to their own repository.
test_cross_repo_closing_references() {
	local xref='[{"number":461,"repository":{"owner":{"login":"owner"},"name":"repo-b"}}]'
	local xref_same='[{"number":207,"repository":{"owner":{"login":"owner"},"name":"repo-b"}}]'

	reset_fixture
	set_pr_fixture maintainer '[]' false "$xref" 'Resolves owner/repo-b#461'
	FIXTURE_CROSS_ISSUE_LABELS="bug"
	expect_guard_result "cross-repo closing reference absent locally does not block" 0
	if grep -q -- '--repo owner/repo-b ' "$ISSUE_VIEW_CALLS" && ! grep -q -- '--repo owner/repo ' "$ISSUE_VIEW_CALLS"; then
		print_result "cross-repo reference is checked in its own repository only" 0
	else
		print_result "cross-repo reference is checked in its own repository only" 1 "$(<"$ISSUE_VIEW_CALLS")"
	fi

	reset_fixture
	set_pr_fixture maintainer '[]' false "$xref" 'Resolves owner/repo-b#461'
	FIXTURE_ISSUE_LABELS="needs-maintainer-review"
	FIXTURE_CROSS_ISSUE_LABELS="bug"
	expect_guard_result "local NMR label is not consulted for a cross-repo reference" 0

	reset_fixture
	set_pr_fixture maintainer '[]' false "$xref" 'Resolves owner/repo-b#461'
	FIXTURE_CROSS_ISSUE_LABELS="needs-maintainer-review"
	expect_guard_result "cross-repo reference NMR in its own repository blocks" 1

	reset_fixture
	set_pr_fixture maintainer '[]' false "$xref" 'Resolves owner/repo-b#461'
	FIXTURE_ISSUE_LOOKUP_FAIL=1
	expect_guard_result "cross-repo label lookup failure blocks" 1

	reset_fixture
	set_pr_fixture maintainer '[]' false '[{"number":461,"repository":null}]' 'Resolves #461'
	FIXTURE_PR_JSON=$(jq -c '.closingIssuesReferences[0].repository = null' <<<"$FIXTURE_PR_JSON")
	expect_guard_result "closing reference without repository data fails closed" 1

	reset_fixture
	set_pr_fixture maintainer '[]' false "$xref_same" 'For #207 and Resolves owner/repo-b#207'
	expect_guard_result "For #N plus cross-repo Resolves same number is not contradictory" 0

	reset_fixture
	set_pr_fixture maintainer '[]' false '[{"number":207}]' 'For #207'
	expect_guard_result "same-repo For/Ref contradiction still blocks" 1

	reset_fixture
	set_pr_fixture maintainer '[]' false '[{"number":42}]' 'Resolves #42'
	FIXTURE_ISSUE_LABELS="needs-maintainer-review"
	expect_guard_result "same-repo closing reference with NMR still blocks" 1
	return 0
}

# GH#33775: a live PR hold-for-review label holds every merge transport.
test_hold_for_review_guard() {
	reset_fixture
	set_pr_fixture maintainer '[{"name":"hold-for-review"}]' false '[]' ''
	expect_guard_result "live PR hold-for-review blocks internal maintainer PR" 1

	reset_fixture
	set_pr_fixture 'dependabot[bot]' '[{"name":"hold-for-review"}]' false '[]' ''
	FIXTURE_PERMISSION="none"
	FIXTURE_TRUSTED_DEPENDABOT=1
	expect_guard_result "live PR hold-for-review blocks trusted Dependabot" 1
	if [[ ! -s "$TRUSTED_CALLS" && ! -s "$CRYPTO_CALLS" ]]; then
		print_result "hold-for-review is evaluated before trust exceptions and crypto" 0
	else
		print_result "hold-for-review is evaluated before trust exceptions and crypto" 1 \
			"trusted=$(<"$TRUSTED_CALLS") crypto=$(<"$CRYPTO_CALLS")"
	fi
	return 0
}

ensure_hold_for_review_label_exists() {
	printf '%s\n' "$*" >>"$HOLD_PROVISION_CALLS"
	[[ "$FIXTURE_HOLD_PROVISION_FAIL" -eq 0 ]]
	return $?
}

gh_pr_edit_safe() {
	printf '%s\n' "$*" >>"$LABEL_EDIT_CALLS"
	[[ "$FIXTURE_LABEL_EDIT_FAIL" -eq 0 ]]
	return $?
}

set_pr_only_issue() {
	local association="$1"
	local body="$2"
	FIXTURE_ISSUE_JSON=$(jq -nc --arg a "$association" --arg b "$body" '{author_association:$a,body:$b}')
	return 0
}

expect_reader_rc() {
	local name="$1"
	local expected_rc="$2"
	local actual_rc=0
	_issue_json_has_trusted_pr_only_contract "$FIXTURE_ISSUE_JSON" || actual_rc=$?
	if [[ "$actual_rc" -eq "$expected_rc" ]]; then
		print_result "$name" 0
	else
		print_result "$name" 1 "expected rc=$expected_rc, got rc=$actual_rc"
	fi
	return 0
}

# GH#34052: trusted PR-only scope is deterministic merge refusal for headless
# workers, independent of CI, author ownership or prose consumption.
test_pr_only_contract_guard() {
	reset_fixture
	set_pr_only_issue OWNER "Brief.\n${PR_ONLY_MARKER}"
	expect_reader_rc "OWNER-authored PR-only marker is trusted" 0
	set_pr_only_issue MEMBER "$PR_ONLY_MARKER"
	expect_reader_rc "MEMBER-authored PR-only marker is trusted" 0
	set_pr_only_issue CONTRIBUTOR "$PR_ONLY_MARKER"
	expect_reader_rc "CONTRIBUTOR-authored PR-only marker is ignored" 1
	set_pr_only_issue OWNER "no marker here"
	expect_reader_rc "OWNER issue without marker has no PR-only scope" 1
	FIXTURE_ISSUE_JSON='not-json'
	expect_reader_rc "malformed issue evidence is unknown, not absent" 2

	# Green-CI same-owner maintainer PR in a maintained repo: every other gate passes.
	reset_fixture
	set_pr_fixture maintainer '[]' false '[{"number":42}]' 'Resolves #42'
	set_pr_only_issue OWNER "$PR_ONLY_MARKER"
	export FULL_LOOP_HEADLESS=true
	expect_guard_result "headless merge refused for trusted PR-only linked issue" 1

	reset_fixture
	set_pr_fixture maintainer '[]' false '[]' 'no linkage'
	set_pr_only_issue OWNER "$PR_ONLY_MARKER"
	export FULL_LOOP_HEADLESS=true WORKER_ISSUE_NUMBER=42
	expect_guard_result "headless merge refused via dispatched issue when PR lacks linkage" 1
	return 0
}

test_cross_repo_pr_only_dispatch() {
	# GH#35162: dispatch scope belongs to the source repo, not the PR target.
	reset_fixture
	export FULL_LOOP_HEADLESS=true WORKER_ISSUE_NUMBER=42 WORKER_REPO_SLUG=owner/a
	expect_guard_result "cross-repo dispatched issue without PR-only scope permits merge" 0
	if [[ "$(<"$ISSUE_API_CALLS")" == "repos/owner/a/issues/42" ]]; then
		print_result "dispatched issue is queried only in its source repository" 0
	else
		print_result "dispatched issue is queried only in its source repository" 1 "$(<"$ISSUE_API_CALLS")"
	fi

	reset_fixture
	export FULL_LOOP_HEADLESS=true WORKER_ISSUE_NUMBER=42 WORKER_REPO_SLUG=owner/a
	set_pr_only_issue OWNER "$PR_ONLY_MARKER"
	expect_guard_result "cross-repo dispatched PR-only contract still blocks merge" 1

	reset_fixture
	export FULL_LOOP_HEADLESS=true WORKER_ISSUE_NUMBER=42 WORKER_REPO_SLUG=owner/a
	FIXTURE_ISSUE_API_FAIL=1
	expect_guard_result "cross-repo dispatched issue lookup failure still fails closed" 1

	reset_fixture
	export FULL_LOOP_HEADLESS=true WORKER_ISSUE_NUMBER=42
	expect_guard_result "dispatched issue without source repo falls back to PR repository" 0
	if [[ "$(<"$ISSUE_API_CALLS")" == "repos/owner/repo/issues/42" ]]; then
		print_result "legacy dispatch queries the PR repository" 0
	else
		print_result "legacy dispatch queries the PR repository" 1 "$(<"$ISSUE_API_CALLS")"
	fi

	reset_fixture
	export FULL_LOOP_HEADLESS=true WORKER_ISSUE_NUMBER=42 WORKER_REPO_SLUG=owner/a
	set_pr_fixture maintainer '[]' false '[{"number":42}]' 'Resolves #42'
	expect_guard_result "same-number linked issue remains scoped to PR repository" 0
	if [[ "$(<"$ISSUE_API_CALLS")" == $'repos/owner/a/issues/42\nrepos/owner/repo/issues/42' ]]; then
		print_result "dispatch and linked issue with same number query both repositories" 0
	else
		print_result "dispatch and linked issue with same number query both repositories" 1 "$(<"$ISSUE_API_CALLS")"
	fi
	return 0
}

test_pr_only_contract_enforcement() {
	reset_fixture
	set_pr_fixture maintainer '[]' false '[{"number":42}]' 'Resolves #42'
	set_pr_only_issue CONTRIBUTOR "$PR_ONLY_MARKER"
	export FULL_LOOP_HEADLESS=true
	expect_guard_result "untrusted PR-only marker leaves headless merge unchanged" 0

	reset_fixture
	set_pr_fixture maintainer '[]' false '[{"number":42}]' 'Resolves #42'
	export FULL_LOOP_HEADLESS=true
	expect_guard_result "no marker leaves headless merge unchanged" 0

	reset_fixture
	set_pr_fixture maintainer '[]' false '[{"number":42}]' 'Resolves #42'
	FIXTURE_ISSUE_API_FAIL=1
	export FULL_LOOP_HEADLESS=true
	expect_guard_result "missing PR-only scope evidence fails closed for headless merge" 1

	reset_fixture
	set_pr_fixture maintainer '[]' false '[{"number":42}]' 'Resolves #42'
	set_pr_only_issue OWNER "$PR_ONLY_MARKER"
	expect_guard_result "interactive maintainer merge follows live label after hold removal" 0
	if [[ ! -s "$ISSUE_API_CALLS" ]]; then
		print_result "interactive sessions do not read PR-only scope at the merge guard" 0
	else
		print_result "interactive sessions do not read PR-only scope at the merge guard" 1 "$(<"$ISSUE_API_CALLS")"
	fi

	reset_fixture
	set_pr_fixture maintainer '[{"name":"hold-for-review"}]' false '[{"number":42}]' 'Resolves #42'
	set_pr_only_issue OWNER "$PR_ONLY_MARKER"
	expect_guard_result "PR-only hold blocks interactive merge with green CI" 1

	# commit-and-pr hold application preserves the ready PR and verifies the label.
	reset_fixture
	FIXTURE_HOLD_LABELS_CSV="origin:worker,hold-for-review"
	local apply_rc=0
	_apply_pr_only_hold 900 owner/repo >/dev/null 2>&1 || apply_rc=$?
	if [[ "$apply_rc" -eq 0 ]] && grep -q '^owner/repo$' "$HOLD_PROVISION_CALLS" && grep -q -- '--add-label hold-for-review' "$LABEL_EDIT_CALLS"; then
		print_result "PR-only hold provisions hold-for-review and verifies it on the created PR" 0
	else
		print_result "PR-only hold provisions hold-for-review and verifies it on the created PR" 1 "rc=$apply_rc provision=$(<"$HOLD_PROVISION_CALLS") edits=$(<"$LABEL_EDIT_CALLS")"
	fi

	reset_fixture
	FIXTURE_HOLD_PROVISION_FAIL=1
	apply_rc=0
	_apply_pr_only_hold 900 owner/repo >/dev/null 2>&1 || apply_rc=$?
	if [[ "$apply_rc" -eq 1 && ! -s "$LABEL_EDIT_CALLS" ]]; then
		print_result "failed hold-for-review provisioning aborts before editing PR labels" 0
	else
		print_result "failed hold-for-review provisioning aborts before editing PR labels" 1 "rc=$apply_rc edits=$(<"$LABEL_EDIT_CALLS")"
	fi

	# GH#43812: _commit_and_pr_publish provisions hold-for-review before PR creation
	# and aborts before opening an unheld PR if provisioning fails.
	local publish_order="${TEST_ROOT}/publish-order.log"
	: >"$publish_order"
	apply_rc=0
	(
		branch="feature/runtime-pending" skip_hooks=0 repo="owner/repo" replacement_pr=""
		replacement_reason="" parent_issue=1 pr_only_scope=0 pr_body="runtime-pending"
		pr_title="GH#1: fix" origin_label="origin:worker" commit_message="fix: x"
		issue_number="1" extra_labels=()
		_push_branch() { return 0; }
		_full_loop_submission_checkpoint() { return 0; }
		_pr_body_declares_runtime_pending() { return 0; }
		ensure_hold_for_review_label_exists() { printf 'provision:%s\n' "$1" >>"$publish_order"; return 1; }
		_create_or_continue_pr() { printf 'create-pr\n' >>"$publish_order"; printf '901\n'; return 0; }
		_commit_and_pr_publish
	) >/dev/null 2>&1 || apply_rc=$?
	if [[ "$apply_rc" -eq 1 ]] && grep -q '^provision:owner/repo$' "$publish_order" && ! grep -q '^create-pr$' "$publish_order"; then
		print_result "runtime-pending commit-and-pr aborts before creating an unheld PR when provisioning fails" 0
	else
		print_result "runtime-pending commit-and-pr aborts before creating an unheld PR when provisioning fails" 1 "rc=$apply_rc order=$(<"$publish_order")"
	fi

	reset_fixture
	FIXTURE_HOLD_LABELS_CSV="origin:worker"
	apply_rc=0
	_apply_pr_only_hold 900 owner/repo >/dev/null 2>&1 || apply_rc=$?
	if [[ "$apply_rc" -eq 1 ]]; then
		print_result "missing hold postcondition fails commit-and-pr for retry" 0
	else
		print_result "missing hold postcondition fails commit-and-pr for retry" 1 "rc=$apply_rc"
	fi

	reset_fixture
	FIXTURE_LABEL_EDIT_FAIL=1
	apply_rc=0
	_apply_pr_only_hold 900 owner/repo >/dev/null 2>&1 || apply_rc=$?
	if [[ "$apply_rc" -eq 1 ]]; then
		print_result "failed hold label write fails commit-and-pr for retry" 0
	else
		print_result "failed hold label write fails commit-and-pr for retry" 1 "rc=$apply_rc"
	fi
	reset_fixture
	return 0
}

test_pre_merge_authority_preflight() {
	local output=""
	local actual_rc=0

	reset_fixture
	FIXTURE_BOT_THREADS=2
	output=$(cmd_pre_merge_gate 900 owner/repo 2>&1) || actual_rc=$?
	if [[ "$actual_rc" -eq 1 ]] &&
		grep -qF 'Merge blocked: 2 unresolved review-bot thread(s) (GH#27137)' <<<"$output"; then
		print_result "unresolved review-bot threads block the pre-merge gate" 0
	else
		print_result "unresolved review-bot threads block the pre-merge gate" 1 \
			"rc=$actual_rc output=$output"
	fi
	FIXTURE_BOT_THREADS=0
	actual_rc=0

	reset_fixture
	set_pr_fixture external '[]' false '[{"number":42},{"number":43}]' 'Resolves #42\nResolves #43'
	FIXTURE_PERMISSION="none"
	output=$(cmd_pre_merge_gate 900 owner/repo 2>&1) || actual_rc=$?
	if [[ "$actual_rc" -eq 1 ]] &&
		grep -qF 'sudo aidevops approve batch issue:42 issue:43 pr:900 owner/repo' <<<"$output"; then
		print_result "preflight reports all missing issue and exact-head PR authorities in one command" 0
	else
		print_result "preflight reports all missing issue and exact-head PR authorities in one command" 1 \
			"rc=$actual_rc output=$output"
	fi

	# GH#38007: a live PR needs-maintainer-review label is an approval target in
	# the preflight, while the merge transport guard stays blocked.
	reset_fixture
	set_pr_fixture external '[{"name":"needs-maintainer-review"}]' false '[{"number":42}]' 'Resolves #42'
	FIXTURE_PERMISSION="none"
	actual_rc=0
	output=$(cmd_pre_merge_gate 900 owner/repo 2>&1) || actual_rc=$?
	local merge_rc=0
	_merge_guard_admin_merge_maintainer_review 900 owner/repo >/dev/null 2>&1 || merge_rc=$?
	if [[ "$actual_rc" -eq 1 && "$merge_rc" -eq 1 ]] &&
		grep -qF 'sudo aidevops approve batch issue:42 pr:900 owner/repo' <<<"$output"; then
		print_result "PR NMR label preflight prints one batch command; merge stays blocked" 0
	else
		print_result "PR NMR label preflight prints one batch command; merge stays blocked" 1 \
			"rc=$actual_rc merge_rc=$merge_rc output=$output"
	fi

	reset_fixture
	set_pr_fixture external '[]' false '[{"number":42},{"number":43}]' 'Resolves #42\nResolves #43'
	FIXTURE_PERMISSION="none"
	FIXTURE_ISSUE_APPROVED=1
	FIXTURE_PR_APPROVED=1
	actual_rc=0
	output=$(cmd_pre_merge_gate 900 owner/repo 2>&1) || actual_rc=$?
	if [[ "$actual_rc" -eq 0 ]] &&
		grep -qF 'verified for issue:42 issue:43 pr:900 on PR #900' <<<"$output" &&
		! grep -qF 'no approval required' <<<"$output"; then
		print_result "preflight names verified external authority targets" 0
	else
		print_result "preflight names verified external authority targets" 1 \
			"rc=$actual_rc output=$output"
	fi

	reset_fixture
	actual_rc=0
	output=$(cmd_pre_merge_gate 900 owner/repo 2>&1) || actual_rc=$?
	if [[ "$actual_rc" -eq 0 ]] &&
		grep -qF 'no external authority targets for PR #900' <<<"$output"; then
		print_result "preflight distinguishes absent external authority targets" 0
	else
		print_result "preflight distinguishes absent external authority targets" 1 \
			"rc=$actual_rc output=$output"
	fi

	reset_fixture
	set_pr_fixture external '[{"name":"hold-for-review"}]' false '[{"number":42}]' 'Resolves #42'
	FIXTURE_PERMISSION="none"
	actual_rc=0
	output=$(cmd_pre_merge_gate 900 owner/repo 2>&1) || actual_rc=$?
	if [[ "$actual_rc" -eq 1 ]] && grep -qF 'hold-for-review' <<<"$output" &&
		! grep -qF 'aidevops approve' <<<"$output"; then
		print_result "held PR preflight blocks without offering an approval command" 0
	else
		print_result "held PR preflight blocks without offering an approval command" 1 \
			"rc=$actual_rc output=$output"
	fi

	reset_fixture
	set_pr_fixture external '[]' false '[{"number":42}]' 'Resolves #42'
	FIXTURE_PERMISSION_FAIL=1
	actual_rc=0
	output=$(cmd_pre_merge_gate 900 owner/repo 2>&1) || actual_rc=$?
	if [[ "$actual_rc" -eq 1 ]] && ! grep -qF 'aidevops approve batch' <<<"$output"; then
		print_result "API uncertainty emits no incomplete final approval command" 0
	else
		print_result "API uncertainty emits no incomplete final approval command" 1 \
			"rc=$actual_rc output=$output"
	fi
	return 0
}

test_pre_merge_authority_check_failure() {
	local output=""
	local actual_rc=0

	reset_fixture
	set_pr_fixture external '[]' false '[{"number":42}]' 'Resolves #42'
	FIXTURE_PERMISSION="none"
	FIXTURE_ISSUE_LABELS="needs-maintainer-review"
	FIXTURE_READINESS_RC=1
	FIXTURE_CHECK_STATUS="terminal-failure"
	FIXTURE_FAILURE_EVIDENCE='[{"name":"gate / Maintainer Review & Assignee Gate","state":"FAILURE","bucket":"fail"}]'
	actual_rc=0
	output=$(cmd_pre_merge_gate 900 owner/repo 2>&1) || actual_rc=$?
	if [[ "$actual_rc" -eq 1 ]] &&
		grep -qF 'sudo aidevops approve batch issue:42 pr:900 owner/repo' <<<"$output" &&
		! grep -qF 'Running review bot gate' <<<"$output"; then
		print_result "authority-only required failure reports approval without passing readiness" 0
	else
		print_result "authority-only required failure reports approval without passing readiness" 1 \
			"rc=$actual_rc output=$output"
	fi

	# GH#39064: branch protection reports the gate as its commit-status context.
	local failure_evidence=""
	for failure_evidence in \
		'[{"name":"maintainer-gate","state":"FAILURE","bucket":"fail"}]' \
		'[{"name":"Maintainer Review & Assignee Gate","state":"FAILURE","bucket":"fail"}]' \
		'[{"name":"maintainer-gate"},{"name":"gate / Maintainer Review & Assignee Gate"}]'; do
		FIXTURE_FAILURE_EVIDENCE="$failure_evidence"
		actual_rc=0
		output=$(cmd_pre_merge_gate 900 owner/repo 2>&1) || actual_rc=$?
		if [[ "$actual_rc" -eq 1 ]] &&
			grep -qF 'sudo aidevops approve batch issue:42 pr:900 owner/repo' <<<"$output"; then
			print_result "maintainer-gate alias failure reports approval: $failure_evidence" 0
		else
			print_result "maintainer-gate alias failure reports approval: $failure_evidence" 1 \
				"rc=$actual_rc output=$output"
		fi
	done

	for failure_evidence in \
		'[{"name":"lint","state":"FAILURE","bucket":"fail"}]' \
		'[{"name":"gate / Maintainer Review & Assignee Gate"},{"name":"lint"}]' \
		'[{"name":"maintainer-gate"},{"name":"lint"}]' \
		'[{"name":null}]' \
		'[]' 'not-json'; do
		FIXTURE_FAILURE_EVIDENCE="$failure_evidence"
		actual_rc=0
		output=$(cmd_pre_merge_gate 900 owner/repo 2>&1) || actual_rc=$?
		if [[ "$actual_rc" -eq 1 ]] && ! grep -qF 'aidevops approve batch' <<<"$output"; then
			print_result "non-authority or invalid failure evidence prints no approval: $failure_evidence" 0
		else
			print_result "non-authority or invalid failure evidence prints no approval: $failure_evidence" 1 \
				"rc=$actual_rc output=$output"
		fi
	done
	reset_fixture
	return 0
}

_merge_guard_admin_merge_maintainer_review_for_mode_test() {
	local pr_number="$1"
	local repo="$2"
	local expected_head_sha="${3:-}"
	local guard_call_count=0
	printf '%s %s %s\n' "$pr_number" "$repo" "$expected_head_sha" >>"$GUARD_CALLS"
	guard_call_count=$(wc -l <"$GUARD_CALLS")
	guard_call_count="${guard_call_count//[[:space:]]/}"
	if [[ "$AUTHORITY_GUARD_FAIL_ON_CALL" -gt 0 &&
		"$guard_call_count" -eq "$AUTHORITY_GUARD_FAIL_ON_CALL" ]]; then
		return 1
	fi
	[[ "$AUTHORITY_GUARD_PASS" -eq 1 ]]
	return $?
}

test_merge_mode() {
	local name="$1"
	local has_admin="$2"
	local has_auto="$3"
	local actual_rc=0
	: >"$GUARD_CALLS"
	: >"$MERGE_CALLS"
	FIXTURE_GH_MODE="merge"
	AUTHORITY_GUARD_PASS=1
	_merge_execute 900 owner/repo --squash "$has_admin" "$has_auto" >/dev/null 2>&1 || actual_rc=$?
	if [[ "$actual_rc" -eq 0 ]] && grep -q '^900 owner/repo head-current$' "$GUARD_CALLS" && [[ -s "$MERGE_CALLS" ]]; then
		print_result "$name" 0
	else
		print_result "$name" 1 "rc=$actual_rc guard=$(<"$GUARD_CALLS") merge=$(<"$MERGE_CALLS")"
	fi
	return 0
}

test_secondary_merge_transports_refresh_authority() {
	local transport_mode=""
	local actual_rc=0

	gh() {
		local command="${1:-}"
		local subcommand="${2:-}"
		local merge_call_count=0
		if [[ "$command" == "api" && "$subcommand" == "repos/owner/repo/pulls/900/commits?per_page=100" ]]; then
			printf '%s\n' '[[{"sha":"head-current","commit":{"message":"fix: preserve exact-head merge authority"}}]]'
			return 0
		fi
		if [[ "$command" == "pr" && "$subcommand" == "view" && "$*" == *"--json title"* ]]; then
			printf '%s\n' '{"title":"GH#28622: preserve exact-head merge authority","commits":[{"messageHeadline":"fix: preserve exact-head merge authority"}]}'
			return 0
		fi
		if [[ "$command" == "pr" && "$subcommand" == "merge" ]]; then
			printf '%s\n' "$*" >>"$MERGE_CALLS"
			merge_call_count=$(wc -l <"$MERGE_CALLS")
			if [[ "$transport_mode" == "cache" && "$merge_call_count" -eq 1 ]]; then
				printf 'HTTP 401: Bad credentials\n'
				return 1
			fi
			if [[ "$transport_mode" == "rest" ]]; then
				printf 'GraphQL: API rate limit exceeded\n'
				return 1
			fi
			printf 'merged\n'
			return 0
		fi
		if [[ "$command" == "api" && "$*" == *"/pulls/900/merge"* ]]; then
			printf 'REST %s\n' "$*" >>"$MERGE_CALLS"
			printf '{"merged":true}\n'
			return 0
		fi
		return 1
	}
	gh_merge_remediate_stale_auth_cache() {
		[[ "$transport_mode" == "cache" ]]
		return $?
	}
	_merge_output_is_graphql_rate_limit() {
		[[ "$transport_mode" == "rest" ]]
		return $?
	}

	: >"$GUARD_CALLS"
	: >"$MERGE_CALLS"
	transport_mode="cache"
	AUTHORITY_GUARD_PASS=1
	AUTHORITY_GUARD_FAIL_ON_CALL=2
	actual_rc=0
	_merge_execute 900 owner/repo --squash 0 0 >/dev/null 2>&1 || actual_rc=$?
	if [[ "$actual_rc" -eq 1 && "$(wc -l <"$GUARD_CALLS")" -eq 2 &&
	"$(wc -l <"$MERGE_CALLS")" -eq 1 ]]; then
		print_result "stale-cache retry refreshes and honors revoked authority" 0
	else
		print_result "stale-cache retry refreshes and honors revoked authority" 1 \
			"rc=$actual_rc guard=$(<"$GUARD_CALLS") merge=$(<"$MERGE_CALLS")"
	fi

	: >"$GUARD_CALLS"
	: >"$MERGE_CALLS"
	transport_mode="rest"
	AUTHORITY_GUARD_PASS=1
	AUTHORITY_GUARD_FAIL_ON_CALL=2
	actual_rc=0
	_merge_execute 900 owner/repo --squash 0 0 >/dev/null 2>&1 || actual_rc=$?
	if [[ "$actual_rc" -eq 1 && "$(wc -l <"$GUARD_CALLS")" -eq 2 &&
	"$(wc -l <"$MERGE_CALLS")" -eq 1 ]] &&
		! grep -q '^REST ' "$MERGE_CALLS"; then
		print_result "REST fallback refreshes and honors revoked authority" 0
	else
		print_result "REST fallback refreshes and honors revoked authority" 1 \
			"rc=$actual_rc guard=$(<"$GUARD_CALLS") merge=$(<"$MERGE_CALLS")"
	fi
	return 0
}

# GH#36966: the write lands but its transport reports failure, while the review
# snapshot remains OPEN and the closed issue would fail the next authority check.
test_completed_merge_before_stale_authority() (
	local scenario="" actual_rc=0 output="" expected_rc=0
	extract_function _merge_run_bounded_write
	extract_function _merge_reconcile_timed_out_write
	extract_function _merge_try_review_only_admin_fallback
	extract_function _merge_try_interactive_admin_auto_fallback
	# shellcheck source=/dev/null
	source "$EXTRACTED"
	_merge_guard_admin_merge_maintainer_review() {
		_merge_guard_admin_merge_maintainer_review_for_mode_test "$@"
		return $?
	}
	# Simulate an accepted write followed by a transport error and stale PR reads.
	# Args: gh command arguments. Records merge writes in MERGE_CALLS and emits
	# scenario-specific REST evidence; returns 1 for failed writes or unknown reads.
	gh() {
		local command="${1:-}" subcommand="${2:-}"
		if [[ "$command" == pr && "$subcommand" == merge ]]; then
			printf '%s\n' "$*" >>"$MERGE_CALLS"
			printf 'HTTP 401: Bad credentials after accepted mutation\n'
			return 1
		fi
		if [[ "$command" == pr && "$subcommand" == view ]]; then
			if [[ "$*" == *'--json title'* ]]; then
				printf '%s\n' '{"title":"fix: reconcile accepted merge"}'
			else
				printf '%s\n' '{"state":"OPEN","headRefOid":"head-current"}'
			fi
			return 0
		fi
		if [[ "$command" == api && "$subcommand" == *'/commits?per_page=100' ]]; then
			printf '%s\n' '[[{"sha":"head-current","commit":{"message":"fix: reconcile accepted merge"}}]]'
			return 0
		fi
		if [[ "$command" == api && "$subcommand" == repos/owner/repo/pulls/900 && -s "$MERGE_CALLS" ]]; then
			case "$scenario" in
			unreadable) return 1 ;;
			other-head) printf '%s\n' '{"merged":true,"merged_at":"2026-11-06","merge_commit_sha":"merged-oid","head":{"sha":"other"}}' ;;
			open | closed) printf '{"merged":false,"state":"%s","head":{"sha":"head-current"}}\n' "$scenario" ;;
			*) printf '%s\n' '{"merged":true,"merged_at":"2026-11-06","merge_commit_sha":"merged-oid","head":{"sha":"head-current"}}' ;;
			esac
			return 0
		fi
		return 1
	}
	gh_merge_remediate_stale_auth_cache() {
		return 0
	}
	AUTHORITY_GUARD_PASS=1
	AUTHORITY_GUARD_FAIL_ON_CALL=2
	for scenario in merged other-head open closed unreadable; do
		: >"$MERGE_CALLS"
		: >"$GUARD_CALLS"
		actual_rc=0
		output=$(_merge_execute 900 owner/repo --squash 0 0 2>&1) || actual_rc=$?
		expected_rc=1
		[[ "$scenario" != merged ]] || expected_rc=0
		if [[ "$actual_rc" -eq "$expected_rc" && "$(wc -l <"$MERGE_CALLS")" -eq 1 ]] &&
			{ [[ "$scenario" != merged ]] ||
				[[ "$(wc -l <"$GUARD_CALLS")" -eq 1 && "$output" == *'already merged at verified head'* ]]; }; then
			print_result "accepted write with stale OPEN review and stale linked authority: $scenario" 0
		else
			print_result "accepted write with stale OPEN review and stale linked authority: $scenario" 1 "$output"
		fi
	done
	# Exercise each secondary entry directly: a previous write has completed,
	# so even a now-revoked authority must never be consulted or replayed.
	scenario=merged
	local fallback=""
	for fallback in rest review-admin interactive-admin; do
		: >"$GUARD_CALLS"
		AUTHORITY_GUARD_PASS=0
		actual_rc=0
		case "$fallback" in
		rest) output=$(_merge_rest_fallback 900 owner/repo --squash head-current 2>&1) || actual_rc=$? ;;
		review-admin) output=$(_merge_try_review_only_admin_fallback 900 owner/repo --squash head-current '' '' 'At least 1 approving review' 2>&1) || actual_rc=$? ;;
		interactive-admin) output=$(_merge_try_interactive_admin_auto_fallback 900 owner/repo --squash 'review required' head-current 2>&1) || actual_rc=$? ;;
		esac
		if [[ "$actual_rc" -eq 0 && ! -s "$GUARD_CALLS" && "$(wc -l <"$MERGE_CALLS")" -eq 1 &&
			"$output" == *'already merged at verified head'* ]]; then
			print_result "completed exact-head merge before $fallback authority revalidation" 0
		else
			print_result "completed exact-head merge before $fallback authority revalidation" 1 "$output"
		fi
	done
	[[ "$TESTS_FAILED" -eq 0 ]] || return 1
	return 0
)

# Load the real shared read path in a subshell so authority fixtures retain their
# local stubs. Advance SECONDS rather than sleeping through a healthy slow gate.
test_slow_gate_admission_reads() {
	local scenario="" result=0
	for scenario in healthy deferred exhausted http; do
		result=0
		(
			extract_function _flm_gh_read
			extract_function _flm_merge_read_timeout
			extract_function _flm_gh_read_once
			extract_function _merge_with_admission_retry
			# shellcheck source=/dev/null
			source "$EXTRACTED"
			local calls=0 reads=0 waits=0 elapsed=0 rc=0
			# GH#38535: the sourced generic default stays present in production.
			AIDEVOPS_GH_READ_TIMEOUT=15
			unset AIDEVOPS_MERGE_GH_READ_TIMEOUT
			AIDEVOPS_MERGE_ADMISSION_BUDGET_SECONDS=60
			date() {
				printf '%s\n' "$((1000 + elapsed))"
				return 0
			}
			sleep() {
				local duration="$1"
				waits=$((waits + 1))
				elapsed=$((elapsed + duration))
				SECONDS=$((SECONDS + duration))
				return 0
			}
			_gh_with_timeout() {
				reads=$((reads + 1))
				[[ "$AIDEVOPS_GH_READ_TIMEOUT" == 60 ]] || return 1
				if [[ "$scenario" == http ]]; then
					printf 'HTTP 502: Bad Gateway\n' >&2
					return 1
				fi
				if [[ "$scenario" != healthy && ("$calls" -eq 1 || "$scenario" == exhausted) ]]; then
					printf '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=%s\n' "$((1002 + elapsed))" >&2
					return 75
				fi
				return 0
			}
			_slow_gate() {
				calls=$((calls + 1))
				SECONDS=$((SECONDS + 61))
				_flm_gh_read gh api repos/owner/repo/pulls/900
				return $?
			}
			_merge_with_admission_retry _slow_gate >/dev/null 2>&1 || rc=$?
			case "$scenario" in
			healthy) [[ "$rc" -eq 0 && "$reads" -eq 1 && "$waits" -eq 0 ]] ;;
			deferred) [[ "$rc" -eq 0 && "$reads" -eq 2 && "$waits" -eq 1 && "$elapsed" -eq 2 ]] ;;
			exhausted) [[ "$rc" -eq 75 && "$reads" -eq 2 && "$waits" -eq 1 ]] ;;
			http) [[ "$rc" -eq 1 && "$reads" -eq 1 && "$waits" -eq 0 ]] ;;
			esac
		) || result=$?
		print_result "slow healthy gate admission reads: $scenario" "$result"
	done
	return 0
}

test_all_merge_modes_use_guard() {
	_merge_guard_admin_merge_maintainer_review() {
		_merge_guard_admin_merge_maintainer_review_for_mode_test "$@"
		return $?
	}
	_merge_resolve_match_head() {
		local pr_number="$1"
		local repo="$2"
		[[ -n "$pr_number" && -n "$repo" ]] || return 1
		printf 'head-current\n'
		return 0
	}
	_merge_review_state_still_clear() {
		return 0
	}
	_merge_guard_prospective_todo() {
		return 0
	}
	gh_merge_remediate_stale_auth_cache() {
		return 1
	}

	test_merge_mode "normal merge applies exact-head authority guard" 0 0
	test_merge_mode "admin merge applies exact-head authority guard" 1 0
	test_merge_mode "auto-merge applies exact-head authority guard" 0 1

	: >"$GUARD_CALLS"
	: >"$MERGE_CALLS"
	FIXTURE_GH_MODE="merge"
	AUTHORITY_GUARD_PASS=0
	local blocked_rc=0
	_merge_execute 900 owner/repo --squash 0 0 >/dev/null 2>&1 || blocked_rc=$?
	if [[ "$blocked_rc" -eq 1 && ! -s "$MERGE_CALLS" ]]; then
		print_result "failed authority guard prevents merge API invocation" 0
	else
		print_result "failed authority guard prevents merge API invocation" 1 "rc=$blocked_rc"
	fi
	return 0
}

# The producer and consumer must reject the same titles (GH#33949).
test_squash_subject_contract() (
	local title="" actual_rc=0
	local reached_input_validation=0
	_validate_commit_and_pr_inputs() {
		reached_input_validation=1
		# Stop the real command before repository/commit/push mutations.
		return 1
	}
	for title in 'GH#1 GH#2: x' 'GH#1: fix: x' ''; do
		reached_input_validation=0
		actual_rc=0
		cmd_commit_and_pr --issue 1 --message 'fix: x' --title "$title" >/dev/null 2>&1 || actual_rc=$?
		if [[ "$actual_rc" -eq 1 &&
			( "$title" == 'GH#1 GH#2: x' && "$reached_input_validation" -eq 0 ||
				"$title" != 'GH#1 GH#2: x' && "$reached_input_validation" -eq 1 ) ]]; then
			print_result "commit-and-pr validates explicit/default title before mutations" 0
		else
			print_result "commit-and-pr validates explicit/default title before mutations" 1
		fi
	done
	for title in 'GH#1: fix: x' 't123: prose title' 'fix: x' 'fix(scope)!: x' 'plan: x'; do
		actual_rc=0
		_full_loop_valid_squash_subject "$title" || actual_rc=$?
		print_result "shared subject accepts ${title}" "$actual_rc"
	done
	for title in 'GH#1 GH#2: x' 'GH#1: WIP: x' 'GH#1:   wip(x)' 'wip: x' 'fix: ' $'fix: x\ny' $'fix: x\ry'; do
		actual_rc=0
		_full_loop_valid_squash_subject "$title" || actual_rc=$?
		if [[ "$actual_rc" -eq 1 ]]; then
			print_result "shared subject rejects invalid title" 0
		else
			print_result "shared subject rejects invalid title" 1
		fi
	done
	# Simulate a GitHub retitle after creation, using the real merge resolver.
	_flm_gh_read() {
		jq -n --arg title "$title" '{title: $title, commits: []}'
		return 0
	}
	title='GH#1 GH#2: x'
	actual_rc=0
	_merge_resolve_squash_subject 900 owner/repo >/dev/null 2>&1 || actual_rc=$?
	if [[ "$actual_rc" -eq 1 ]]; then
		print_result "merge rejects invalid live GitHub retitle" 0
	else
		print_result "merge rejects invalid live GitHub retitle" 1
	fi
	[[ "$TESTS_FAILED" -eq 0 ]] || return 1
	return 0
)

# GH#36874: commit pages travel on stdin, never through an argv-sized argument.
test_squash_subject_commit_pages() (
	local pages="" actual="" actual_rc=0
	local title='GH#36874: preserve large commit histories'
	_flm_gh_read() {
		if [[ "$*" == *'--json title'* ]]; then
			jq -n --arg title "$title" '{title: $title}'
		else
			printf '%s\n' "$pages"
		fi
		return 0
	}
	pages=$(jq -cn '
		[range(3) | [range(100) |
			{sha: (tostring), commit: {message: ("fix: large history\n" + ("x" * 8192))}}]]')
	[[ "${#pages}" -gt 2097152 ]] || return 1
	actual=$(_merge_resolve_squash_subject 900 owner/repo) || actual_rc=$?
	if [[ "$actual_rc" -eq 0 && "$actual" == 'GH#36874: fix: preserve large commit histories (#900)' ]]; then
		print_result "squash subject accepts >2 MB paginated metadata and infers type" 0
	else
		print_result "squash subject accepts >2 MB paginated metadata and infers type" 1
	fi
	for pages in '[]' '[[]]' '[{}]' 'null' \
		'[[{"commit":{"message":"fix: missing sha"}}]]' \
		'[[{"sha":"abc","commit":{}}]]' \
		'[[{"sha":"","commit":{"message":"fix: empty sha"}}]]' \
		'[[{"sha":"abc","commit":{"message":42}}]]'; do
		actual_rc=0
		actual=$(_merge_resolve_squash_subject 900 owner/repo 2>&1) || actual_rc=$?
		if [[ "$actual_rc" -eq 1 && "$actual" == *'Invalid PR #900 commit metadata for squash-subject validation'* ]]; then
			print_result "squash subject rejects malformed commit evidence: ${pages}" 0
		else
			print_result "squash subject rejects malformed commit evidence: ${pages}" 1
		fi
	done
	[[ "$TESTS_FAILED" -eq 0 ]] || return 1
	return 0
)

# t2449: a gh read deferral (rc=75) must not be reported as an author lookup
# failure; other failures keep their reason. Both still deny (return 1).
test_worker_briefed_read_deferral() (
	local fn_file="${TEST_ROOT}/worker-briefed-read-fn.sh"
	awk '
      index($0, "_worker_briefed_issue_read() {") == 1 { capture = 1 }
      capture { print }
      capture && $0 == "}" { exit }
    ' "${SCRIPT_DIR}/../pulse-merge-process-worker-briefed.sh" >"$fn_file"
	# shellcheck disable=SC1090
	source "$fn_file"
	local stub_rc=0 rc=0
	gh() {
		if [[ "$stub_rc" -eq 75 ]]; then
			printf '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=primary_cooldown retry_at=2026-12-03T00:00:00Z resource=core\n' >&2
		fi
		[[ "$stub_rc" -eq 0 ]] && printf 'MEMBER\tuser\n'
		return "$stub_rc"
	}
	local fail_reason="linked issue metadata unavailable: issue #1 author lookup failed (t2449)"

	stub_rc=75 rc=0
	_worker_briefed_issue_read "repos/o/r/issues/1" '.' "$fail_reason" || rc=$?
	if [[ "$rc" -eq 1 && "$WORKER_BRIEFED_TRUST_REASON" == *deferred* &&
		"$WORKER_BRIEFED_TRUST_REASON" == *"retry_at=2026-12-03T00:00:00Z"* &&
		"$WORKER_BRIEFED_TRUST_REASON" != *"author lookup failed"* ]]; then
		print_result "rc=75 issue read reports deferral and denies" 0
	else
		print_result "rc=75 issue read reports deferral and denies" 1 "rc=${rc} reason=${WORKER_BRIEFED_TRUST_REASON:-}"
	fi

	stub_rc=1 rc=0
	_worker_briefed_issue_read "repos/o/r/issues/1" '.' "$fail_reason" || rc=$?
	if [[ "$rc" -eq 1 && "$WORKER_BRIEFED_TRUST_REASON" == "$fail_reason" ]]; then
		print_result "rc=1 issue read keeps author lookup failure reason" 0
	else
		print_result "rc=1 issue read keeps author lookup failure reason" 1 "rc=${rc} reason=${WORKER_BRIEFED_TRUST_REASON:-}"
	fi

	stub_rc=0 rc=0
	_worker_briefed_issue_read "repos/o/r/issues/1" '.' "$fail_reason" || rc=$?
	if [[ "$rc" -eq 0 && "$WORKER_BRIEFED_READ_OUT" == $'MEMBER\tuser' ]]; then
		print_result "successful issue read returns metadata" 0
	else
		print_result "successful issue read returns metadata" 1 "rc=${rc}"
	fi
	[[ "$TESTS_FAILED" -eq 0 ]] || return 1
	return 0
)

main() {
	load_functions
	test_worker_briefed_read_deferral || return 1
	test_squash_subject_commit_pages || return 1
	test_squash_subject_contract || return 1
	test_slow_gate_admission_reads
	test_trusted_issue_sync_authority
	test_trusted_dependabot_authority
	test_configured_dependency_bot_authority
	test_interactive_merge_preference || return 1
	test_authority_guard
	test_cross_repo_closing_references
	test_hold_for_review_guard
	test_pr_only_contract_guard
	test_cross_repo_pr_only_dispatch
	test_pr_only_contract_enforcement
	test_pre_merge_authority_preflight
	test_pre_merge_authority_check_failure
	test_all_merge_modes_use_guard
	test_secondary_merge_transports_refresh_authority
	test_completed_merge_before_stale_authority || return 1
	printf '\nTests run: %d\nTests failed: %d\n' "$TESTS_RUN" "$TESTS_FAILED"
	[[ "$TESTS_FAILED" -eq 0 ]]
	return $?
}

main "$@"
