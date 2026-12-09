#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-worker-output-classification.sh — Regression tests for
# `_worker_produced_output` in headless-runtime-helper.sh (t2899).
#
# Background: workers were misclassified as `worker_branch_orphan` when their
# final HEAD ended up on the default branch (main). Signal 2 of the
# classifier ("branch pushed to remote") ALWAYS matched on main because main
# exists on origin — so any worker that exited on main with no feature
# branch and no PR got reclassified as an orphan and its output discarded.
#
# This test pins the four canonical classification outcomes against the
# default-branch guard so the next regression in this hot path is caught
# before it reaches production.
#
# Cases (all share: session_key=issue-NNN, work_dir is a synthetic git repo
# with origin set, gh stubbed):
#
#   1. branch=main, ahead=0, no PR → noop
#      (Worker exited on main with nothing to ship.)
#
#   2. branch=main, ahead=N, no PR → noop  [default-branch guard, t2899]
#      (Worker landed on main with local commits but no feature branch.
#      Pre-fix behaviour: branch_orphan. Post-fix: noop, because there is
#      no orphan branch — Signal 2 must NOT fire on the default branch.)
#
#   3. branch=feature/tNNN-foo, ahead=N, no PR → branch_orphan
#      (Legitimate orphan: feature branch pushed but no PR opened. This is
#      the case the orphan-recovery PR machinery was designed for and must
#      survive the t2899 guard untouched.)
#
#   4. branch=feature/tNNN-foo, ahead=N, PR exists → pr_exists
#      (Normal worker completion. Signal 3 short-circuits to pr_exists.)
#
#   5. branch=main, ahead=N, PR exists → continued failure
#      (Failure recovery must not treat a PR match on the default branch as
#      recoverable worker output.)
#
#   6. branch=feature/tNNN-foo, no origin/HEAD/main/master, no PR → branch_orphan
#      (The default-branch resolver must not fall back to the current checkout
#      and mistake the feature branch for the default branch.)
#
#   10-13. default=develop, zero/real commits, local/pushed → expected lifecycle
#      (Commit detection must compare against origin/develop. Comparing against
#      origin/main invents output for zero-diff branches and starts an orphan loop.)
#
# `gh` is stubbed via PATH to return a controllable PR-list count without
# touching the network. `git` is real — each case spins up its own
# disposable origin+clone pair so the classifier sees authentic refs.

set -uo pipefail

# Bypass the aidevops git policy shim for disposable repositories created under
# this test's isolated temporary HOME.
git() {
	command -p git "$@"
	return $?
}

TEST_SCRIPTS_DIR="$(cd "$(dirname "$0")/.." && pwd)" || exit 1
HELPER_SCRIPT="${TEST_SCRIPTS_DIR}/headless-runtime-helper.sh"

TEST_RED=$'\033[0;31m'
TEST_GREEN=$'\033[0;32m'
TEST_RESET=$'\033[0m'

TESTS_RUN=0
TESTS_FAILED=0

print_result() {
	local name="$1"
	local rc="$2"
	local extra="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$rc" -eq 0 ]]; then
		printf '%sPASS%s %s\n' "$TEST_GREEN" "$TEST_RESET" "$name"
	else
		printf '%sFAIL%s %s%s\n' "$TEST_RED" "$TEST_RESET" "$name" "${extra:+ — $extra}"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

# -----------------------------------------------------------------------------
# Sandbox setup
# -----------------------------------------------------------------------------

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

ORIGINAL_HOME="$HOME"
export HOME="${TEST_ROOT}/home"
# Synthetic issue keys in this suite must not inherit a live headless worker's
# exact-issue guard from the surrounding runner.
unset WORKER_ISSUE_NUMBER
mkdir -p "${HOME}/.aidevops/logs"

# Stub `gh`. The classifier's Signal 3 calls:
#   gh pr list --repo <slug> --search <issue> --json number --jq 'length'
# We control the returned count via STUB_PR_COUNT (default 0).
GH_STUB_DIR="${TEST_ROOT}/stubs"
mkdir -p "$GH_STUB_DIR"
cat >"${GH_STUB_DIR}/gh" <<'STUB'
#!/usr/bin/env bash
# Minimal stub: `gh pr list ... --jq 'length'` returns ${STUB_PR_COUNT:-0}.
# `_worker_external_terminal_complete` uses `gh issue view ... --jq state` and
# `gh pr list ... --jq '.[].number'`; those are controlled by STUB_* env vars.
# Other invocations exit 0 silently so source-time `gh api user` calls
# from sourced helpers don't crash the test.
if [[ -n "${STUB_GH_LOG:-}" ]]; then
	printf '%s\n' "$*" >>"$STUB_GH_LOG"
fi
case "${1:-}" in
	issue)
		case "${2:-}" in
			view) printf '%s\n' "${STUB_ISSUE_STATE:-OPEN}" ;;
			edit) exit "${STUB_LABEL_RC:-0}" ;;
			*) ;;
		esac
		;;
	pr)
		case "${2:-}" in
			list)
				case " $* " in
					*"--state all --json number --jq length"*) printf '%s\n' "${STUB_BRANCH_PR_COUNT:-0}" ;;
					*".[].number"*) printf '%s\n' "${STUB_PR_NUMBERS:-}" ;;
					*"number,state,isDraft,mergedAt,headRefOid,labels,statusCheckRollup"*) printf '%s\n' "${STUB_PR_JSON:-[]}" ;;
					*"--json number "*) printf '%s\n' "${STUB_SEARCH_JSON:-[]}" ;;
					*) printf '%s\n' "${STUB_PR_COUNT:-0}" ;;
				esac
				;;
			*) ;;
		esac
		;;
	api)
		if [[ "$*" == *"/pulls/77"* ]]; then
			printf 'Resolves #1004\n'
		elif [[ "$*" == *"/pulls"* ]]; then
			if [[ "${STUB_PR_COUNT:-0}" == "1" ]]; then
				jq -c '[.[] | {number, state:"open", draft:.isDraft, head:{sha:.headRefOid}, labels}]' <<<"${STUB_PR_JSON:-[]}"
			else
				printf '[]\n'
			fi
		elif [[ "$*" == *"/issues/123/comments"* ]]; then
			printf '%s\n' "${STUB_DATA_COMMENTS:-[]}"
		elif [[ "$*" == *"/issues/123"* ]]; then
			printf '%s\n' "${STUB_DATA_ISSUE:-"{}"}"
		elif [[ "$*" == *"/issues/88"* ]]; then
			printf '%s\n' "${STUB_PARENT_ISSUE:-"{}"}"
		elif [[ "$*" == *"/issues/99"* ]]; then
			printf '%s\n' "${STUB_SUCCESSOR_ISSUE:-"{}"}"
		# `_gh_wrapper_auto_sig` and friends call `gh api user --jq .login`.
		# Emit a merge summary for the ready-PR fixture and a JSON object for
		# source-time identity probes.
		elif [[ "$*" == *"/issues/77/comments"* ]]; then
			printf '%s\n' '[[{"body":"<!-- MERGE_SUMMARY -->"}]]'
		else
			printf '{}\n'
		fi
		;;
	*) ;;
esac
exit 0
STUB
chmod +x "${GH_STUB_DIR}/gh"
export PATH="${GH_STUB_DIR}:${PATH}"

# Source the helper. set -e is disabled while sourcing so transient command
# failures (auth checks, optional helper presence) don't abort the test.
set +e
# shellcheck source=/dev/null
source "$HELPER_SCRIPT" >/dev/null 2>&1
SOURCE_RC=$?
set -e
if [[ "$SOURCE_RC" -ne 0 ]]; then
	# Soft-fail: many test machines lack the runtime deps the helper sources.
	# The function under test is self-contained — try to source again with
	# errors visible if the function itself is unreachable.
	if ! declare -F _worker_produced_output >/dev/null 2>&1; then
		printf '%sFAIL%s sourcing %s — _worker_produced_output not defined\n' \
			"$TEST_RED" "$TEST_RESET" "$HELPER_SCRIPT"
		exit 1
	fi
fi

# Confirm function is now reachable.
if ! declare -F _worker_produced_output >/dev/null 2>&1; then
	printf '%sFAIL%s _worker_produced_output not defined after source\n' \
		"$TEST_RED" "$TEST_RESET"
	exit 1
fi

# -----------------------------------------------------------------------------
# Synthetic git fixture
# -----------------------------------------------------------------------------

# make_repo_pair <label>
# Creates ORIGIN_DIR (non-bare repo serving as origin) and WORK_DIR (a clone
# of origin) with one initial commit on `main`. Sets ORIGIN_DIR / WORK_DIR
# globals so callers can manipulate them.
make_repo_pair() {
	local label="$1"
	ORIGIN_DIR="${TEST_ROOT}/origin-${label}"
	WORK_DIR="${TEST_ROOT}/work-${label}"
	rm -rf "$ORIGIN_DIR" "$WORK_DIR"
	mkdir -p "$ORIGIN_DIR"
	(
		cd "$ORIGIN_DIR" || exit 1
		git init -q -b main
		git config user.email "test@example.com"
		git config user.name "Test"
		git commit --allow-empty -q -m "init"
	) || return 1
	git clone -q "$ORIGIN_DIR" "$WORK_DIR" || return 1
	git -C "$WORK_DIR" config user.email "test@example.com"
	git -C "$WORK_DIR" config user.name "Test"
	# Push origin/HEAD so symbolic-ref refs/remotes/origin/HEAD resolves.
	git -C "$WORK_DIR" remote set-head origin main >/dev/null 2>&1 || true
	return 0
}

# make_develop_repo_pair <label>
# Creates a repository where develop is the remote default and is one commit
# ahead of main. This reproduces the cross-base false positive from GH#27606.
make_develop_repo_pair() {
	local label="$1"
	ORIGIN_DIR="${TEST_ROOT}/origin-${label}"
	WORK_DIR="${TEST_ROOT}/work-${label}"
	rm -rf "$ORIGIN_DIR" "$WORK_DIR"
	mkdir -p "$ORIGIN_DIR"
	(
		cd "$ORIGIN_DIR" || exit 1
		git init -q -b main
		git config user.email "test@example.com"
		git config user.name "Test"
		git commit --allow-empty -q -m "main init"
		git checkout -q -b develop
		printf '%s\n' "develop base" >develop.txt
		git add develop.txt
		git commit -q -m "develop base"
	) || return 1
	git clone -q --branch develop "$ORIGIN_DIR" "$WORK_DIR" || return 1
	git -C "$WORK_DIR" config user.email "test@example.com"
	git -C "$WORK_DIR" config user.name "Test"
	git -C "$WORK_DIR" remote set-head origin develop >/dev/null 2>&1 || return 1
	return 0
}

# -----------------------------------------------------------------------------
# Tests
# -----------------------------------------------------------------------------

# Always set DISPATCH_REPO_SLUG so Signal 3 fires (without it the function
# fail-opens to pr_exists).
export DISPATCH_REPO_SLUG="owner/repo"

test_main_no_commits_no_pr_returns_noop() {
	make_repo_pair "case1" || {
		print_result "case 1: branch=main, ahead=0, no PR → noop" 1 "fixture setup failed"
		return 0
	}
	export STUB_PR_COUNT=0
	export STUB_PR_JSON='[]' STUB_SEARCH_JSON='[]'
	local got
	got=$(_worker_produced_output "issue-1001" "$WORK_DIR")
	if [[ "$got" == "noop" ]]; then
		print_result "case 1: branch=main, ahead=0, no PR → noop" 0
	else
		print_result "case 1: branch=main, ahead=0, no PR → noop" 1 "got: $got"
	fi
	return 0
}

test_main_with_local_commits_no_pr_returns_noop_t2899() {
	make_repo_pair "case2" || {
		print_result "case 2: branch=main, ahead=N, no PR → noop (default-branch guard)" 1 "fixture setup failed"
		return 0
	}
	# Add local commits on main WITHOUT pushing — pre-fix this misclassified
	# as branch_orphan because Signal 2 (origin has main) always matched.
	(
		cd "$WORK_DIR" || exit 1
		echo "local change" > local.txt
		git add local.txt
		git commit -q -m "local commit on main"
		echo "local change 2" > local2.txt
		git add local2.txt
		git commit -q -m "another local commit on main"
	) || {
		print_result "case 2: branch=main, ahead=N, no PR → noop (default-branch guard)" 1 "commit setup failed"
		return 0
	}
	export STUB_PR_COUNT=0
	export STUB_PR_JSON='[]' STUB_SEARCH_JSON='[]'
	local got
	got=$(_worker_produced_output "issue-1002" "$WORK_DIR")
	if [[ "$got" == "noop" ]]; then
		print_result "case 2: branch=main, ahead=N, no PR → noop (default-branch guard)" 0
	else
		print_result "case 2: branch=main, ahead=N, no PR → noop (default-branch guard)" 1 "got: $got (expected noop — default-branch guard)"
	fi
	return 0
}

test_feature_branch_pushed_no_pr_returns_branch_orphan() {
	make_repo_pair "case3" || {
		print_result "case 3: branch=feature/tNNN-foo, ahead=N, no PR → branch_orphan" 1 "fixture setup failed"
		return 0
	}
	# Create a feature branch, commit, push.
	(
		cd "$WORK_DIR" || exit 1
		git checkout -q -b feature/t9999-orphan
		echo "feature change" > feature.txt
		git add feature.txt
		git commit -q -m "feature commit"
		git push -q origin feature/t9999-orphan
	) || {
		print_result "case 3: branch=feature/tNNN-foo, ahead=N, no PR → branch_orphan" 1 "feature branch setup failed"
		return 0
	}
	export STUB_PR_COUNT=0
	export STUB_PR_JSON='[]' STUB_SEARCH_JSON='[]'
	local got
	got=$(_worker_produced_output "issue-1003" "$WORK_DIR")
	if [[ "$got" == "branch_orphan" ]]; then
		print_result "case 3: branch=feature/tNNN-foo, ahead=N, no PR → branch_orphan" 0
	else
		print_result "case 3: branch=feature/tNNN-foo, ahead=N, no PR → branch_orphan" 1 "got: $got"
	fi
	return 0
}

test_feature_branch_with_pr_returns_pr_exists() {
	make_repo_pair "case4" || {
		print_result "case 4: branch=feature/tNNN-foo, ahead=N, PR exists → pr_exists" 1 "fixture setup failed"
		return 0
	}
	(
		cd "$WORK_DIR" || exit 1
		git checkout -q -b feature/t9999-with-pr
		echo "feature change" > feature.txt
		git add feature.txt
		git commit -q -m "feature commit"
		git push -q origin feature/t9999-with-pr
	) || {
		print_result "case 4: branch=feature/tNNN-foo, ahead=N, PR exists → pr_exists" 1 "feature branch setup failed"
		return 0
	}
	export STUB_PR_COUNT=1
	local expected_head
	expected_head=$(git -C "$WORK_DIR" rev-parse HEAD)
	STUB_PR_JSON=$(printf '[{"number":77,"state":"OPEN","isDraft":false,"mergedAt":null,"headRefOid":"%s","labels":[{"name":"origin:worker"}],"statusCheckRollup":[]}]' "$expected_head")
	export STUB_PR_JSON STUB_SEARCH_JSON='[]'
	local got
	got=$(_worker_produced_output "issue-1004" "$WORK_DIR")
	if [[ "$got" == "pr_exists" ]]; then
		print_result "case 4: branch=feature/tNNN-foo, ahead=N, PR exists → pr_exists" 0
	else
		print_result "case 4: branch=feature/tNNN-foo, ahead=N, PR exists → pr_exists" 1 "got: $got"
	fi
	return 0
}

test_failure_recovery_ignores_default_branch_pr_match() {
	make_repo_pair "case5" || {
		print_result "case 5: failure recovery ignores default branch PR match" 1 "fixture setup failed"
		return 0
	}
	(
		cd "$WORK_DIR" || exit 1
		printf '%s\n' "local change" > local.txt
		git add local.txt
		git commit -q -m "local commit on main"
	) || {
		print_result "case 5: failure recovery ignores default branch PR match" 1 "commit setup failed"
		return 0
	}
	export STUB_PR_COUNT=1
	export STUB_PR_JSON='[{"number":77,"state":"OPEN","isDraft":false,"mergedAt":null,"labels":[{"name":"origin:worker"}],"statusCheckRollup":[]}]' STUB_SEARCH_JSON='[]'
	local got="recovered"
	if _recover_worker_output_on_failure "issue-1005" "$WORK_DIR" >/dev/null 2>&1; then
		got="recovered"
	else
		got="continued_failure"
	fi
	if [[ "$got" == "continued_failure" ]]; then
		print_result "case 5: failure recovery ignores default branch PR match" 0
	else
		print_result "case 5: failure recovery ignores default branch PR match" 1 "got: $got (expected continued_failure)"
	fi
	return 0
}

test_feature_branch_without_default_ref_returns_branch_orphan() {
	ORIGIN_DIR="${TEST_ROOT}/origin-case6"
	WORK_DIR="${TEST_ROOT}/work-case6"
	rm -rf "$ORIGIN_DIR" "$WORK_DIR"
	mkdir -p "$ORIGIN_DIR"
	(
		cd "$ORIGIN_DIR" || exit 1
		git init -q -b develop
		git config user.email "test@example.com"
		git config user.name "Test"
		git commit --allow-empty -q -m "init"
	) || {
		print_result "case 6: branch=feature, no default ref, no PR → branch_orphan" 1 "origin setup failed"
		return 0
	}
	git clone -q "$ORIGIN_DIR" "$WORK_DIR" || {
		print_result "case 6: branch=feature, no default ref, no PR → branch_orphan" 1 "clone failed"
		return 0
	}
	git -C "$WORK_DIR" config user.email "test@example.com"
	git -C "$WORK_DIR" config user.name "Test"
	git -C "$WORK_DIR" remote set-head origin --delete >/dev/null 2>&1 || true
	(
		cd "$WORK_DIR" || exit 1
		git checkout -q -b feature/t9999-no-default-ref
		printf '%s\n' "feature change" > feature.txt
		git add feature.txt
		git commit -q -m "feature commit"
		git push -q origin feature/t9999-no-default-ref
	) || {
		print_result "case 6: branch=feature, no default ref, no PR → branch_orphan" 1 "feature branch setup failed"
		return 0
	}
	export STUB_PR_COUNT=0
	export STUB_PR_JSON='[]' STUB_SEARCH_JSON='[]'
	local got
	got=$(_worker_produced_output "issue-1006" "$WORK_DIR")
	if [[ "$got" == "branch_orphan" ]]; then
		print_result "case 6: branch=feature, no default ref, no PR → branch_orphan" 0
	else
		print_result "case 6: branch=feature, no default ref, no PR → branch_orphan" 1 "got: $got"
	fi
	return 0
}

test_external_terminal_complete_uses_trailing_issue_digits() {
	make_repo_pair "case7" || {
		print_result "case 7: external terminal complete uses trailing issue digits" 1 "fixture setup failed"
		return 0
	}
	(
		cd "$WORK_DIR" || exit 1
		git checkout -q -b feature/t24153-suffix
	) || {
		print_result "case 7: external terminal complete uses trailing issue digits" 1 "branch setup failed"
		return 0
	}
	export STUB_ISSUE_STATE="CLOSED"
	export STUB_PR_NUMBERS="77"
	export STUB_GH_LOG="${TEST_ROOT}/case7-gh.log"
	: >"$STUB_GH_LOG"
	local got="not_complete"
	if _worker_external_terminal_complete "issue-24153-123" "$WORK_DIR" >/dev/null 2>&1; then
		got="complete"
	fi
	local issue_view_call=""
	issue_view_call=$(grep -E '^issue view ' "$STUB_GH_LOG" || true)
	unset STUB_ISSUE_STATE STUB_PR_NUMBERS STUB_GH_LOG
	if [[ "$got" == "complete" && "$issue_view_call" == *"issue view 123 "* ]]; then
		print_result "case 7: external terminal complete uses trailing issue digits" 0
	else
		print_result "case 7: external terminal complete uses trailing issue digits" 1 "got: $got; issue call: ${issue_view_call:-<none>}"
	fi
	return 0
}

test_external_terminal_complete_guards_before_github_calls() {
	export STUB_GH_LOG="${TEST_ROOT}/case8-gh.log"
	: >"$STUB_GH_LOG"

	if _worker_external_terminal_complete "session-24153-123" "" >/dev/null 2>&1; then
		print_result "case 8: external terminal complete guards before GitHub calls" 1 "non-issue session returned complete"
		unset STUB_GH_LOG
		return 0
	fi

	local gh_calls=""
	gh_calls=$(grep -E '^(issue|pr) ' "$STUB_GH_LOG" || true)
	unset STUB_GH_LOG
	if [[ -z "$gh_calls" ]]; then
		print_result "case 8: external terminal complete guards before GitHub calls" 0
	else
		print_result "case 8: external terminal complete guards before GitHub calls" 1 "unexpected gh calls: $gh_calls"
	fi
	return 0
}

test_data_only_completion_requires_receipt_and_clean_branch() {
	make_repo_pair "data-only" || {
		print_result "data-only completion fixture" 1
		return 0
	}
	git -C "$WORK_DIR" checkout -q -b feature/data-only || return 1
	export STUB_ISSUE_STATE=CLOSED STUB_PR_NUMBERS=''
	export STUB_DATA_ISSUE='{"state":"closed","author_association":"OWNER","body":"<!-- aidevops:completion-contract:data-only/v1 -->"}'
	export STUB_DATA_COMMENTS='[{"author_association":"MEMBER","body":"<!-- aidevops:data-only-completion:v1 -->\n{\"repository\":\"owner/repo\",\"issue\":123,\"status\":\"published\",\"verified\":true,\"evidence_url\":\"https://example.org/result\"}"}]'
	local result=""
	if ( _worker_external_terminal_complete "issue-123" "$WORK_DIR" ) >/dev/null 2>&1; then result="complete"; fi
	[[ "$result" == "complete" ]] && \
		print_result "trusted data-only receipt and clean branch complete without PR" 0 || \
		print_result "trusted data-only receipt and clean branch complete without PR" 1
	STUB_DATA_COMMENTS='[]'
	if _worker_external_terminal_complete "issue-123" "$WORK_DIR" >/dev/null 2>&1; then
		print_result "closed issue without receipt is not completion" 1
	else
		print_result "closed issue without receipt is not completion" 0
	fi
	STUB_DATA_COMMENTS='[{"author_association":"MEMBER","body":"<!-- aidevops:data-only-completion:v1 -->\n{\"repository\":\"owner/repo\",\"issue\":123,\"status\":\"published\",\"verified\":true,\"evidence_url\":\"https://example.org/result\"}"}]'
	STUB_DATA_ISSUE='{"state":"closed","author_association":"CONTRIBUTOR","body":"<!-- aidevops:completion-contract:data-only/v1 -->"}'
	if _worker_external_terminal_complete "issue-123" "$WORK_DIR" >/dev/null 2>&1; then
		print_result "untrusted issue opt-in cannot waive PR" 1
	else
		print_result "untrusted issue opt-in cannot waive PR" 0
	fi
	STUB_DATA_ISSUE='{"state":"closed","author_association":"OWNER","body":"<!-- aidevops:completion-contract:data-only/v1 -->"}'
	printf '%s\n' 'unfinished' >"${WORK_DIR}/uncommitted.txt"
	if _worker_external_terminal_complete "issue-123" "$WORK_DIR" >/dev/null 2>&1; then
		print_result "closed issue with dirty worktree is not completion" 1
	else
		print_result "closed issue with dirty worktree is not completion" 0
	fi
	rm "${WORK_DIR}/uncommitted.txt"
	git -C "$WORK_DIR" commit --allow-empty -q -m orphan
	git -C "$WORK_DIR" push -q origin feature/data-only
	if _worker_external_terminal_complete "issue-123" "$WORK_DIR" >/dev/null 2>&1; then
		print_result "closed issue with pushed orphan commit is not completion" 1
	else
		print_result "closed issue with pushed orphan commit is not completion" 0
	fi
	unset STUB_DATA_ISSUE STUB_DATA_COMMENTS STUB_ISSUE_STATE STUB_PR_NUMBERS
	return 0
}

test_report_only_completion() {
	make_repo_pair report-only || return 1
	git -C "$WORK_DIR" checkout -q -b feature/report-only || return 1
	local issue='{"state":"closed","state_reason":"completed","author_association":"OWNER","closed_by":{"login":"auditor"},"labels":[{"name":"auto-dispatch"},{"name":"status:in-progress"},{"name":"audit"}],"body":"<!-- aidevops:completion-contract:report-only/v1 -->"}'
	local comments='[{"id":456,"html_url":"https://github.com/owner/repo/issues/123#issuecomment-456","user":{"login":"auditor"},"author_association":"MEMBER","body":"<!-- aidevops:report-only-completion:v1 -->\n{\"repository\":\"owner/repo\",\"issue\":123,\"status\":\"reported\",\"verified\":true,\"evidence_url\":\"https://github.com/owner/repo/issues/123#issuecomment-456\"}\n\nAudit report."}]'
	local peer_issue="" peer_comments=""
	peer_issue=$(jq '.author_association = "COLLABORATOR" | .user.login = "auditor"
		| .title = "GH Audit Anomaly Alert: test" | .labels += [{"name":"monitoring"}]
		| .body += "\n<!-- gh-audit-anomaly-scanner:test -->"' <<<"$issue")
	peer_comments=$(jq '.[0].author_association = "COLLABORATOR"' <<<"$comments")
	local shape="" result="" expected="" log=""
	export STUB_ISSUE_STATE=CLOSED STUB_PR_NUMBERS=''
	export STUB_GH_LOG="${TEST_ROOT}/report-gh.log"
	for shape in valid missing-marker untrusted-issue untrusted-receipt untrusted-closer wrong-url wrong-issue wrong-repo unverified published missing-receipt open not-completed dirty branch-pr label-failure; do
		export STUB_DATA_ISSUE="$issue" STUB_DATA_COMMENTS="$comments"
		export STUB_BRANCH_PR_COUNT=0 STUB_LABEL_RC=0
		case "$shape" in
			missing-marker) STUB_DATA_ISSUE=$(jq '.body = "Audit"' <<<"$issue") ;;
			untrusted-issue) STUB_DATA_ISSUE=$(jq '.author_association = "COLLABORATOR"' <<<"$issue") ;;
			untrusted-receipt) STUB_DATA_COMMENTS=$(jq '.[0].author_association = "COLLABORATOR"' <<<"$comments") ;;
			untrusted-closer) STUB_DATA_ISSUE=$(jq '.closed_by.login = "outsider"' <<<"$issue") ;;
			wrong-url) STUB_DATA_COMMENTS=$(jq '.[0].body |= sub("issuecomment-456"; "issuecomment-457")' <<<"$comments") ;;
			wrong-issue) STUB_DATA_COMMENTS=$(jq '.[0].body |= sub("123"; "124")' <<<"$comments") ;;
			wrong-repo) STUB_DATA_COMMENTS=$(jq '.[0].body |= sub("owner/repo"; "other/repo")' <<<"$comments") ;;
			unverified) STUB_DATA_COMMENTS=$(jq '.[0].body |= sub("true"; "false")' <<<"$comments") ;;
			published) STUB_DATA_COMMENTS=$(jq '.[0].body |= sub("reported"; "published")' <<<"$comments") ;;
			missing-receipt) STUB_DATA_COMMENTS='[]' ;;
			open) STUB_DATA_ISSUE=$(jq '.state = "open"' <<<"$issue") ;;
			not-completed) STUB_DATA_ISSUE=$(jq '.state_reason = "not_planned"' <<<"$issue") ;;
			dirty) printf 'unfinished\n' >"${WORK_DIR}/unfinished" ;;
			branch-pr) STUB_BRANCH_PR_COUNT=1 ;;
			label-failure) STUB_LABEL_RC=1 ;;
		esac
		: >"$STUB_GH_LOG"
		# Isolate the attempt-local evidence cache between synthetic replays.
		result=$(_worker_external_terminal_complete issue-123 "$WORK_DIR" 2>/dev/null && printf 'accepted') || true
		expected=""
		[[ "$shape" != valid ]] || expected=accepted
		if [[ "$result" == *"$expected" && ( -n "$expected" || "$result" != *accepted* ) ]]; then
			print_result "report-only replay: ${shape}" 0
		else
			print_result "report-only replay: ${shape}" 1 "$result"
		fi
		log=$(<"$STUB_GH_LOG")
		if [[ "$shape" == valid ]]; then
			if [[ "$log" == *'issue edit 123 --repo owner/repo --add-label status:done --remove-label auto-dispatch --remove-label status:in-progress'* && "$log" != *'--remove-label audit'* ]]; then
				print_result "report-only normalizes lifecycle labels only" 0
			else
				print_result "report-only normalizes lifecycle labels only" 1 "$log"
			fi
		elif [[ "$shape" != label-failure && "$log" == *'issue edit '* ]]; then
			print_result "rejected report must not change labels: ${shape}" 1
		fi
		[[ "$shape" != dirty ]] || rm "${WORK_DIR}/unfinished"
	done
	for shape in valid integrity member-default non-alert missing-scanner missing-monitoring missing-opt-in different-closer different-receipt owner-receipt-other-login missing-author none contributor untrusted-receipt wrong-url wrong-issue wrong-repo unverified published missing-receipt open not-completed dirty branch-pr; do
		export STUB_DATA_ISSUE="$peer_issue" STUB_DATA_COMMENTS="$peer_comments"
		export STUB_BRANCH_PR_COUNT=0 STUB_LABEL_RC=0
		case "$shape" in
			integrity) STUB_DATA_ISSUE=$(jq '.title = "GH Audit Log Integrity Alert: test"' <<<"$peer_issue") ;;
			member-default) STUB_DATA_ISSUE=$(jq '.author_association = "MEMBER"' <<<"$issue"); STUB_DATA_COMMENTS="$comments" ;;
			non-alert) STUB_DATA_ISSUE=$(jq '.title = "Unrelated audit"' <<<"$peer_issue") ;;
			missing-scanner) STUB_DATA_ISSUE=$(jq --arg body "$(jq -r .body <<<"$issue")" '.body = $body' <<<"$peer_issue") ;;
			missing-monitoring) STUB_DATA_ISSUE=$(jq '.labels |= map(select(.name != "monitoring"))' <<<"$peer_issue") ;;
			missing-opt-in) STUB_DATA_ISSUE=$(jq '.body = "<!-- gh-audit-anomaly-scanner:test -->"' <<<"$peer_issue") ;;
			different-closer) STUB_DATA_ISSUE=$(jq '.closed_by.login = "other"' <<<"$peer_issue") ;;
			different-receipt) STUB_DATA_COMMENTS=$(jq '.[0].user.login = "other"' <<<"$peer_comments") ;;
			owner-receipt-other-login) STUB_DATA_COMMENTS=$(jq '. + [.[0] | .user.login = "other" | .author_association = "OWNER"] | .[0].body = "Closer proof only"' <<<"$peer_comments") ;;
			missing-author) STUB_DATA_ISSUE=$(jq 'del(.user)' <<<"$peer_issue") ;;
			none) STUB_DATA_ISSUE=$(jq '.author_association = "NONE"' <<<"$peer_issue") ;;
			contributor) STUB_DATA_ISSUE=$(jq '.author_association = "CONTRIBUTOR"' <<<"$peer_issue") ;;
			untrusted-receipt) STUB_DATA_COMMENTS=$(jq '.[0].author_association = "NONE"' <<<"$peer_comments") ;;
			wrong-url) STUB_DATA_COMMENTS=$(jq '.[0].body |= sub("issuecomment-456"; "issuecomment-457")' <<<"$peer_comments") ;;
			wrong-issue) STUB_DATA_COMMENTS=$(jq '.[0].body |= sub("123"; "124")' <<<"$peer_comments") ;;
			wrong-repo) STUB_DATA_COMMENTS=$(jq '.[0].body |= sub("owner/repo"; "other/repo")' <<<"$peer_comments") ;;
			unverified) STUB_DATA_COMMENTS=$(jq '.[0].body |= sub("true"; "false")' <<<"$peer_comments") ;;
			published) STUB_DATA_COMMENTS=$(jq '.[0].body |= sub("reported"; "published")' <<<"$peer_comments") ;;
			missing-receipt) STUB_DATA_COMMENTS='[]' ;;
			open) STUB_DATA_ISSUE=$(jq '.state = "open"' <<<"$peer_issue") ;;
			not-completed) STUB_DATA_ISSUE=$(jq '.state_reason = "not_planned"' <<<"$peer_issue") ;;
			dirty) printf 'unfinished\n' >"${WORK_DIR}/unfinished" ;;
			branch-pr) STUB_BRANCH_PR_COUNT=1 ;;
		esac
		: >"$STUB_GH_LOG"
		result=$(_worker_external_terminal_complete issue-123 "$WORK_DIR" 2>/dev/null && printf 'accepted') || true
		expected=""
		case "$shape" in valid | integrity | member-default) expected=accepted ;; esac
		if [[ "$result" == *"$expected" && ( -n "$expected" || "$result" != *accepted* ) ]]; then
			print_result "scanner report-only replay: ${shape}" 0
		else
			print_result "scanner report-only replay: ${shape}" 1 "$result"
		fi
		log=$(<"$STUB_GH_LOG")
		if [[ -z "$expected" && "$log" == *'issue edit '* ]]; then
			print_result "rejected scanner report must not change labels: ${shape}" 1
		fi
		[[ "$shape" != dirty ]] || rm "${WORK_DIR}/unfinished"
	done
	unset STUB_DATA_ISSUE STUB_DATA_COMMENTS STUB_ISSUE_STATE STUB_PR_NUMBERS STUB_GH_LOG STUB_BRANCH_PR_COUNT STUB_LABEL_RC
	return 0
}

_assert_consolidation_terminal() {
	local name="$1"
	local expected_rc="$2"
	local rc=0
	( _worker_external_terminal_complete "issue-123" "$WORK_DIR" ) >/dev/null 2>&1 || rc=1
	if [[ "$rc" -eq "$expected_rc" ]]; then
		print_result "$name" 0
	else
		print_result "$name" 1 "rc=${rc}"
	fi
	return 0
}

# GH#32984: consolidation children complete without a PR. Every evidence link
# (child, trusted comment, closed parent, successor) must agree.
test_consolidation_completion_requires_linked_evidence() {
	make_repo_pair "consolidation" || {
		print_result "consolidation completion fixture" 1
		return 0
	}
	git -C "$WORK_DIR" checkout -q -b feature/consolidation || return 1
	local done_comment='[{"author_association":"OWNER","body":"Consolidation complete. Parent: #88 → New: #99. Contributors @-mentioned: @a."}]'
	local parent_closed='{"state":"closed","labels":[{"name":"consolidated"}]}'
	local successor_ok='{"author_association":"OWNER","labels":[],"body":"_Supersedes #88 — this issue is the consolidated spec._"}'
	export STUB_ISSUE_STATE=CLOSED STUB_PR_NUMBERS=''
	export STUB_DATA_ISSUE='{"state":"closed","state_reason":"completed","author_association":"COLLABORATOR","labels":[{"name":"consolidation-task"}],"body":"## Consolidation target: #88\n\n## Parent body (verbatim)"}'
	export STUB_DATA_COMMENTS="$done_comment" STUB_PARENT_ISSUE="$parent_closed" STUB_SUCCESSOR_ISSUE="$successor_ok"
	_assert_consolidation_terminal "linked consolidation evidence completes without PR" 0
	STUB_DATA_COMMENTS='[{"author_association":"CONTRIBUTOR","body":"Consolidation complete. Parent: #88 → New: #99."}]'
	_assert_consolidation_terminal "untrusted consolidation comment is not completion" 1
	STUB_DATA_COMMENTS='[{"author_association":"OWNER","body":"Consolidation complete. Parent: #87 → New: #99."}]'
	_assert_consolidation_terminal "consolidation comment for another parent is not completion" 1
	STUB_DATA_COMMENTS="$done_comment"
	STUB_PARENT_ISSUE='{"state":"open","labels":[{"name":"consolidated"}]}'
	_assert_consolidation_terminal "open consolidation parent is not completion" 1
	STUB_PARENT_ISSUE="$parent_closed"
	STUB_SUCCESSOR_ISSUE='{"author_association":"OWNER","labels":[],"body":"_Supersedes #880 — another spec._"}'
	_assert_consolidation_terminal "successor superseding another issue is not completion" 1
	STUB_SUCCESSOR_ISSUE="$successor_ok"
	printf '%s\n' 'unfinished' >"${WORK_DIR}/uncommitted.txt"
	_assert_consolidation_terminal "consolidation with dirty worktree is not completion" 1
	# GH#42322: a consolidation task quoting a data-only parent must still be
	# classified as consolidation (and report unpublished_worktree_changes when
	# dirty, never data_only_receipt_missing or already_satisfied_receipt_missing).
	STUB_DATA_ISSUE='{"state":"closed","state_reason":"completed","author_association":"COLLABORATOR","labels":[{"name":"consolidation-task"}],"body":"## Consolidation target: #88\n\n<!-- aidevops:completion-contract:data-only/v1 -->"}'
	local dirty_rej=""
	dirty_rej=$(
		_hrw_pr_less_terminal_complete "issue-123" "$WORK_DIR" 123 "owner/repo" >/dev/null 2>&1 || true
		printf '%s' "${_HRW_PR_LESS_REJECTION:-}"
	)
	if [[ "$dirty_rej" == "unpublished_worktree_changes" ]]; then
		print_result "GH#42322: dirty consolidation quoting data-only reports unpublished_worktree_changes" 0
	else
		print_result "GH#42322: dirty consolidation quoting data-only reports unpublished_worktree_changes" 1 "got=${dirty_rej}"
	fi
	rm "${WORK_DIR}/uncommitted.txt"
	_assert_consolidation_terminal "GH#42322: clean consolidation quoting data-only completes without PR" 0
	unset STUB_DATA_ISSUE STUB_DATA_COMMENTS STUB_PARENT_ISSUE STUB_SUCCESSOR_ISSUE STUB_ISSUE_STATE STUB_PR_NUMBERS
	return 0
}

# GH#42322: _hrw_gh_api_read waits out short attempted=false local_admission
# pacing deferrals within budget, while primary cooldowns and out-of-budget
# deferrals fail immediately with _HRW_VERIFICATION_DEFERRED=1.
test_terminal_read_local_admission_deferral() {
	local out="" rc=0 calls_file="${TEST_ROOT}/defer-calls"
	printf '0\n' >"$calls_file"
	out=$(
		(
			local slept=0 now=""
			now=$(date +%s)
			sleep() { slept=$((slept + ${1:-0})); return 0; }
			gh() {
				local n
				n=$(<"$calls_file")
				n=$((n + 1))
				printf '%s\n' "$n" >"$calls_file"
				if [[ "$n" -eq 1 ]]; then
					printf '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=%s.250 reason="local primary pacing"\n' "$((now + 2))" >&2
					return 75
				fi
				printf '{"state":"closed"}\n'
				return 0
			}
			_HRW_VERIFICATION_DEFERRED=""
			AIDEVOPS_TERMINAL_VERIFY_DEFER_BUDGET_SECONDS=30 _hrw_gh_api_read "repos/owner/repo/issues/1"
			printf 'ok calls=%s slept=%s def=%s out=%s\n' "$(<"$calls_file")" "$slept" "${_HRW_VERIFICATION_DEFERRED:-}" "${_HRW_GH_READ_OUT:-}"
		)
	) || rc=$?
	if [[ "$rc" -eq 0 && "$out" == *'ok calls=2 '* && "$out" == *' def= out={"state":"closed"}'* ]]; then
		print_result "GH#42322: terminal API read waits out short local_admission deferral" 0
	else
		print_result "GH#42322: terminal API read waits out short local_admission deferral" 1 "rc=${rc} out=${out}"
	fi

	# Primary cooldown and out-of-budget retry_at must never sleep and must defer.
	local mode="" mode_out=""
	for mode in primary_cooldown far_retry; do
		printf '0\n' >"$calls_file"
		mode_out=$(
			(
				local slept=0 now="" r=0
				now=$(date +%s)
				sleep() { slept=$((slept + ${1:-0})); return 0; }
				gh() {
					local n
					n=$(<"$calls_file")
					n=$((n + 1))
					printf '%s\n' "$n" >"$calls_file"
					if [[ "$mode" == "primary_cooldown" ]]; then
						printf '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=primary_cooldown retry_at=%s resource=core\n' "$((now + 2))" >&2
					else
						printf '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=%s reason="pacing"\n' "$((now + 300))" >&2
					fi
					return 75
				}
				_HRW_VERIFICATION_DEFERRED=""
				AIDEVOPS_TERMINAL_VERIFY_DEFER_BUDGET_SECONDS=30 _hrw_gh_api_read "repos/owner/repo/issues/1" || r=$?
				printf 'rc=%s calls=%s slept=%s def=%s\n' "$r" "$(<"$calls_file")" "$slept" "${_HRW_VERIFICATION_DEFERRED:-}"
			)
		)
		if [[ "$mode_out" == "rc=75 calls=1 slept=0 def=1" ]]; then
			print_result "GH#42322: terminal API read defers immediately on ${mode}" 0
		else
			print_result "GH#42322: terminal API read defers immediately on ${mode}" 1 "out=${mode_out}"
		fi
	done
	return 0
}

test_dirty_feature_worktree_preserved() {
	make_repo_pair "case9" || {
		print_result "case 9: dirty feature worktree is preserved" 1 "fixture setup failed"
		return 0
	}
	(
		cd "$WORK_DIR" || exit 1
		git checkout -q -b feature/t9999-dirty
		printf '%s\n' "uncommitted worker edit" > dirty.txt
	) || {
		print_result "case 9: dirty feature worktree is preserved" 1 "dirty setup failed"
		return 0
	}
	export STUB_PR_COUNT=0
	export STUB_PR_JSON='[]' STUB_SEARCH_JSON='[]'
	local got
	got=$(_worker_produced_output "issue-1009" "$WORK_DIR")
	if [[ "$got" == "dirty_worktree" ]]; then
		print_result "case 9: dirty feature worktree is preserved" 0
	else
		print_result "case 9: dirty feature worktree is preserved" 1 "got: $got"
	fi
	return 0
}

test_develop_zero_diff_local_branch_returns_noop() {
	make_develop_repo_pair "case10" || {
		print_result "case 10: develop zero-diff local branch → noop" 1 "fixture setup failed"
		return 0
	}
	git -C "$WORK_DIR" checkout -q -b feature/t1010-zero-local || {
		print_result "case 10: develop zero-diff local branch → noop" 1 "branch setup failed"
		return 0
	}
	export STUB_PR_JSON='[]' STUB_SEARCH_JSON='[]'
	local got
	got=$(_worker_produced_output "issue-1010" "$WORK_DIR")
	if [[ "$got" == "noop" ]]; then
		print_result "case 10: develop zero-diff local branch → noop" 0
	else
		print_result "case 10: develop zero-diff local branch → noop" 1 "got: $got"
	fi
	return 0
}

test_develop_zero_diff_pushed_branch_returns_noop() {
	make_develop_repo_pair "case11" || {
		print_result "case 11: develop zero-diff pushed branch → noop" 1 "fixture setup failed"
		return 0
	}
	(
		cd "$WORK_DIR" || exit 1
		git checkout -q -b feature/t1011-zero-pushed
		git push -q origin feature/t1011-zero-pushed
	) || {
		print_result "case 11: develop zero-diff pushed branch → noop" 1 "branch setup failed"
		return 0
	}
	export STUB_PR_JSON='[]' STUB_SEARCH_JSON='[]'
	local got
	got=$(_worker_produced_output "issue-1011" "$WORK_DIR")
	if [[ "$got" == "noop" ]]; then
		print_result "case 11: develop zero-diff pushed branch → noop" 0
	else
		print_result "case 11: develop zero-diff pushed branch → noop" 1 "got: $got"
	fi
	return 0
}

test_develop_real_commit_local_branch_remains_unpushed() {
	make_develop_repo_pair "case12" || {
		print_result "case 12: develop real local commit → local_branch_unpushed" 1 "fixture setup failed"
		return 0
	}
	(
		cd "$WORK_DIR" || exit 1
		git checkout -q -b feature/t1012-real-local
		printf '%s\n' "worker output" >worker.txt
		git add worker.txt
		git commit -q -m "worker output"
	) || {
		print_result "case 12: develop real local commit → local_branch_unpushed" 1 "commit setup failed"
		return 0
	}
	export STUB_PR_JSON='[]' STUB_SEARCH_JSON='[]'
	local got
	got=$(_worker_produced_output "issue-1012" "$WORK_DIR")
	if [[ "$got" == "local_branch_unpushed" ]]; then
		print_result "case 12: develop real local commit → local_branch_unpushed" 0
	else
		print_result "case 12: develop real local commit → local_branch_unpushed" 1 "got: $got"
	fi
	return 0
}

test_develop_real_commit_pushed_branch_remains_orphan() {
	make_develop_repo_pair "case13" || {
		print_result "case 13: develop real pushed commit → branch_orphan" 1 "fixture setup failed"
		return 0
	}
	(
		cd "$WORK_DIR" || exit 1
		git checkout -q -b feature/t1013-real-pushed
		printf '%s\n' "worker output" >worker.txt
		git add worker.txt
		git commit -q -m "worker output"
		git push -q origin feature/t1013-real-pushed
	) || {
		print_result "case 13: develop real pushed commit → branch_orphan" 1 "commit setup failed"
		return 0
	}
	export STUB_PR_JSON='[]' STUB_SEARCH_JSON='[]'
	local got
	got=$(_worker_produced_output "issue-1013" "$WORK_DIR")
	if [[ "$got" == "branch_orphan" ]]; then
		print_result "case 13: develop real pushed commit → branch_orphan" 0
	else
		print_result "case 13: develop real pushed commit → branch_orphan" 1 "got: $got"
	fi
	return 0
}

# -----------------------------------------------------------------------------
# Run
# -----------------------------------------------------------------------------

test_main_no_commits_no_pr_returns_noop
test_main_with_local_commits_no_pr_returns_noop_t2899
test_feature_branch_pushed_no_pr_returns_branch_orphan
test_feature_branch_with_pr_returns_pr_exists
test_failure_recovery_ignores_default_branch_pr_match
test_feature_branch_without_default_ref_returns_branch_orphan
test_external_terminal_complete_uses_trailing_issue_digits
test_external_terminal_complete_guards_before_github_calls
test_data_only_completion_requires_receipt_and_clean_branch
test_report_only_completion
test_consolidation_completion_requires_linked_evidence
test_terminal_read_local_admission_deferral
test_dirty_feature_worktree_preserved
test_develop_zero_diff_local_branch_returns_noop
test_develop_zero_diff_pushed_branch_returns_noop
test_develop_real_commit_local_branch_remains_unpushed
test_develop_real_commit_pushed_branch_remains_orphan

printf '\nRan %d test(s), %d failed\n' "$TESTS_RUN" "$TESTS_FAILED"

# Restore original HOME for any post-trap cleanup.
export HOME="$ORIGINAL_HOME"

if [[ "$TESTS_FAILED" -gt 0 ]]; then
	exit 1
fi
exit 0
