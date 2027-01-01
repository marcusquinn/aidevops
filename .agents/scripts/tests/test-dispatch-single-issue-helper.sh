#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Tests for dispatch-single-issue-helper.sh — focused on the t3000
# fail-closed dispatch ceremony which mirrors the canonical pulse
# `_dlw_assign_and_label` ownership-claim sequence.
#
# Background: the manual single-issue dispatch CLI was previously launching
# workers without applying the pre-launch ceremony (status:queued +
# assignee normalize) that the pulse always applies. This
# created a race window where the next pulse cycle could see the issue in
# its prior state and dispatch a duplicate worker on top of the running one.
#
# The tests exercise the helper in isolation by sourcing the script (the
# `if [[ "${BASH_SOURCE[0]}" == "${0}" ]]` guard prevents main() from
# running) and overriding `set_issue_status` with a mock that captures
# every flag for assertion.

# Generated child scripts intentionally defer these expressions until runtime.
# shellcheck disable=SC2016

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
HELPER_PATH="${SCRIPT_DIR}/../dispatch-single-issue-helper.sh"
ASKPASS_PATH="${SCRIPT_DIR}/../github-auth-askpass.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0
SET_ISSUE_STATUS_LOG=""
SET_ORIGIN_LABEL_LOG=""
REGISTER_WORKTREE_LOG=""
MOCK_WORKTREE_HELPER_LOG=""
MOCK_GH_ISSUE_STATE="OPEN"
MOCK_GH_LABELS_JSON="[]"
MOCK_GH_FAIL="0"
MOCK_GH_TARGET_IS_PR="0"
MOCK_GH_AUTHOR_ASSOCIATION="OWNER"
MOCK_GH_AUTHOR_LOGIN="fixture-owner"
MOCK_GH_AUTHOR_TYPE="User"
MOCK_GH_PERMISSION_EVENTS_JSON='[[]]'
MOCK_GH_REST_LOGIN_MODE="success"
MOCK_GH_GRAPHQL_LOGIN_MODE="success"
MOCK_GH_CALL_LOG=""
MOCK_PS_LINES=""
MOCK_LIVE_PIDS=""
MOCK_LEDGER_RECORD=""
MOCK_GIT_WORKTREE_LIST="0"
MOCK_REPO_PATH=""
MOCK_WORKTREE_PATH=""
MOCK_WORKTREE_BRANCH=""
MOCK_DATE_UTC=""

print_result() {
	local test_name="$1"
	local passed="$2"
	local message="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))

	if [[ "$passed" -eq 0 ]]; then
		printf '%bPASS%b %s\n' "$TEST_GREEN" "$TEST_RESET" "$test_name"
		return 0
	fi

	printf '%bFAIL%b %s\n' "$TEST_RED" "$TEST_RESET" "$test_name"
	if [[ -n "$message" ]]; then
		printf '       %s\n' "$message"
	fi
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

# Source the helper so its functions become available in this shell.
# The main() guard means executing the test does NOT re-enter the dispatch
# CLI — only the function definitions land in scope.
# shellcheck source=../dispatch-single-issue-helper.sh
# shellcheck disable=SC1091
source "$HELPER_PATH"

# Override set_issue_status (defined by shared-gh-wrappers.sh which the
# helper sourced) with a mock that logs every flag to SET_ISSUE_STATUS_LOG.
# This is what the ceremony function calls; we never actually touch GitHub.
#
# Mode comes from the global $MOCK_SET_ISSUE_STATUS_MODE — NOT a local of
# the installer function. A nested function definition does not capture the
# enclosing function's locals (bash has no closures); after the installer
# returns, those locals are gone and `set -u` would tank the mock body.
MOCK_SET_ISSUE_STATUS_MODE="success"

# shellcheck disable=SC2317
set_issue_status() {
	printf 'set_issue_status %s\n' "$*" >>"$SET_ISSUE_STATUS_LOG"
	case "$MOCK_SET_ISSUE_STATUS_MODE" in
	success) return 0 ;;
	failure) return 1 ;;
	*) return 0 ;;
	esac
}

_install_mock_set_issue_status() {
	MOCK_SET_ISSUE_STATUS_MODE="${1:-success}"
	return 0
}

# Override set_origin_label (also from shared-gh-wrappers.sh) with a mock that
# logs every call to SET_ORIGIN_LABEL_LOG. Dispatch ceremony should not call it:
# origin:* labels are immutable creation provenance, not worker-claim state.
MOCK_SET_ORIGIN_LABEL_MODE="success"

# shellcheck disable=SC2317
set_origin_label() {
	printf 'set_origin_label %s\n' "$*" >>"$SET_ORIGIN_LABEL_LOG"
	case "$MOCK_SET_ORIGIN_LABEL_MODE" in
	success) return 0 ;;
	failure) return 1 ;;
	*) return 0 ;;
	esac
}

_install_mock_set_origin_label() {
	MOCK_SET_ORIGIN_LABEL_MODE="${1:-success}"
	return 0
}

# shellcheck disable=SC2317
register_worktree() {
	if [[ -z "${REGISTER_WORKTREE_LOG:-}" ]]; then
		return 0
	fi
	printf 'register_worktree %s\n' "$*" >>"$REGISTER_WORKTREE_LOG"
	return $?
}

# shellcheck disable=SC2317
date() {
	local date_first="${1:-}"
	local date_format="${2:-}"
	if [[ -n "$MOCK_DATE_UTC" && "$date_first" == "-u" && "$date_format" == "+%Y%m%d-%H%M%S" ]]; then
		printf '%s\n' "$MOCK_DATE_UTC"
		return 0
	fi
	command date "$@"
	return $?
}

# shellcheck disable=SC2317
git() {
	local git_first="${1:-}"
	local git_repo="${2:-}"
	local git_command="${3:-}"
	local git_subcommand="${4:-}"
	local git_format="${5:-}"
	if [[ "$MOCK_GIT_WORKTREE_LIST" == "1" && "$git_first" == "-C" && "$git_repo" == "$MOCK_REPO_PATH" &&
		"$git_command" == "worktree" && "$git_subcommand" == "list" && "$git_format" == "--porcelain" ]]; then
		printf 'worktree %s\nHEAD 0000000000000000000000000000000000000000\nbranch refs/heads/%s\n\n' \
			"$MOCK_WORKTREE_PATH" "$MOCK_WORKTREE_BRANCH"
		return 0
	fi
	command git "$@"
	return $?
}

# shellcheck disable=SC2317
gh() {
	local gh_subcommand="${1:-}"
	local gh_resource="${2:-}"
	if [[ -n "$MOCK_GH_CALL_LOG" ]]; then
		printf '%s\n' "$*" >>"$MOCK_GH_CALL_LOG"
	fi
	if [[ "$MOCK_GH_FAIL" == "1" ]]; then
		return 1
	fi

	if [[ "$gh_subcommand" == "issue" && "$gh_resource" == "view" ]]; then
		printf '{"number":%s,"title":"Mock issue","state":"%s","labels":%s,"assignees":[],"url":"https://example.invalid/issues/%s"}\n' \
			"$3" "$MOCK_GH_ISSUE_STATE" "$MOCK_GH_LABELS_JSON" "$3"
		return 0
	fi

	if [[ "$gh_subcommand" == "api" && "$gh_resource" == "user" ]]; then
		case "$MOCK_GH_REST_LOGIN_MODE" in
		success)
			printf '%s\n' 'runner-self'
			return 0
			;;
		invalid)
			printf '%s\n' 'invalid login!'
			return 0
			;;
		*) return 1 ;;
		esac
	fi

	if [[ "$gh_subcommand" == "api" && "$gh_resource" == "graphql" ]]; then
		case "$MOCK_GH_GRAPHQL_LOGIN_MODE" in
		success)
			printf '%s\n' 'fallback-runner'
			return 0
			;;
		invalid)
			printf '%s\n' 'fallback;injection'
			return 0
			;;
		*) return 1 ;;
		esac
	fi
	if [[ "$gh_subcommand" == "api" && "$gh_resource" == */events\?* ]]; then
		printf '%s\n' "$MOCK_GH_PERMISSION_EVENTS_JSON"
		return 0
	fi

	if [[ "$gh_subcommand" == "api" && "$gh_resource" == repos/*/issues/* ]]; then
		case "$MOCK_GH_TARGET_IS_PR" in
		1) printf '{"number":123,"author_association":"%s","user":{"login":"%s","type":"%s"},"pull_request":{"url":"https://api.example.invalid/pulls/123"}}\n' "$MOCK_GH_AUTHOR_ASSOCIATION" "$MOCK_GH_AUTHOR_LOGIN" "$MOCK_GH_AUTHOR_TYPE" ;;
		api_fail) return 1 ;;
		*) printf '{"number":123,"author_association":"%s","user":{"login":"%s","type":"%s"}}\n' "$MOCK_GH_AUTHOR_ASSOCIATION" "$MOCK_GH_AUTHOR_LOGIN" "$MOCK_GH_AUTHOR_TYPE" ;;
		esac
		return 0
	fi

	printf 'unexpected gh call: %s\n' "$*" >&2
	return 1
}


# shellcheck disable=SC2317
_dsi_ps_worker_lines() {
	printf '%s\n' "$MOCK_PS_LINES"
	return 0
}

# shellcheck disable=SC2317
_dsi_pid_is_live() {
	local pid="$1"
	local live_pid=""
	for live_pid in $MOCK_LIVE_PIDS; do
		[[ "$pid" == "$live_pid" ]] && return 0
	done
	return 1
}

# shellcheck disable=SC2317
_dsi_repo_slug_for_worktree() {
	local worktree_path="$1"
	case "$worktree_path" in
	/tmp/aidevops-existing | /tmp/aidevops-recovery) printf '%s\n' "owner/repo" ;;
	*) printf '\n' ;;
	esac
	return 0
}

# shellcheck disable=SC2317
_dsi_repo_path_for_slug() {
	local repo_slug="$1"
	if [[ "$repo_slug" == "owner/repo" && -n "$MOCK_REPO_PATH" ]]; then
		printf '%s\n' "$MOCK_REPO_PATH"
		return 0
	fi
	return 1
}

# shellcheck disable=SC2317
_dsi_find_ledger_dispatch() {
	local issue_number="$1"
	local repo_slug="$2"
	if [[ -n "$MOCK_LEDGER_RECORD" && "$issue_number" == "12345" && "$repo_slug" == "owner/repo" ]]; then
		printf '%s\n' "$MOCK_LEDGER_RECORD"
		return 0
	fi
	return 1
}

reset_test_state() {
	: >"$SET_ISSUE_STATUS_LOG"
	: >"$SET_ORIGIN_LABEL_LOG"
	return 0
}

# -----------------------------------------------------------------------------
# Test cases
# -----------------------------------------------------------------------------

# shellcheck source=./test-dispatch-single-issue-ceremony.sh
# shellcheck disable=SC1091
source "${BASH_SOURCE[0]%/*}/test-dispatch-single-issue-ceremony.sh"

# shellcheck source=./test-dispatch-single-issue-policy.sh
# shellcheck disable=SC1091
source "${BASH_SOURCE[0]%/*}/test-dispatch-single-issue-policy.sh"

# shellcheck source=./test-dispatch-single-issue-prelaunch.sh
# shellcheck disable=SC1091
source "${BASH_SOURCE[0]%/*}/test-dispatch-single-issue-prelaunch.sh"

test_launch_worker_forwards_agent() {
	local failed=1
	if grep -Fq "cmd+=(--agent \"\$agent_name\")" "$HELPER_PATH"; then
		failed=0
	fi
	print_result "worker launch forwards --agent to headless runtime" "$failed"
	return 0
}

test_launch_worker_forwards_repo_contract() {
	local failed=1
	if grep -Fq "WORKER_REPO_SLUG=\"\$repo_slug\"" "$HELPER_PATH" &&
		grep -Fq "GITHUB_REPOSITORY=\"\$repo_slug\"" "$HELPER_PATH"; then
		failed=0
	fi
	print_result "worker launch forwards target repo contract" "$failed"
	return 0
}

test_launch_worker_forwards_github_login() {
	local failed=1
	if grep -Fq "WORKER_GITHUB_LOGIN=\"\$self_login\"" "$HELPER_PATH" &&
		grep -Fq "_dsi_launch_and_report \"\$issue_number\" \"\$repo_slug\" \"\$self_login\" \"\$session_key\"" "$HELPER_PATH"; then
		failed=0
	fi
	print_result "worker launch forwards dispatching GitHub login" "$failed"
	return 0
}

test_launch_worker_forwards_auto_merge_policy() {
	local root="" result=0
	root=$(mktemp -d)
	root=$(cd "$root" && pwd -P)
	mkdir -p "$root/home/.config/aidevops" "$root/wt" "$root/logs"
	cat >"$root/home/.config/aidevops/credentials.sh" <<'CREDEOF'
export AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0
export UNRELATED_SECRET="do-not-export-to-worker"
export BAD_LINE=foo >"${HOME}/cred-exec-sentinel"
CREDEOF
	chmod 600 "$root/home/.config/aidevops/credentials.sh"
	cat >"$root/runtime" <<'FIXTURE'
#!/usr/bin/env bash
if [[ "${AIDEVOPS_GIT_AUTH_PREFLIGHT_ONLY:-0}" == "1" ]]; then
	exit 0
fi
printf 'FLAG=%s\nSECRET=%s\n' "${AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE:-<unset>}" "${UNRELATED_SECRET:-<unset>}" >"${CAPTURE_ENV_FILE}"
exit 0
FIXTURE
	chmod 700 "$root/runtime"
	(
		export HOME="$root/home"
		_DSI_HEADLESS="$root/runtime"
		_DSI_LOG_DIR="$root/logs"
		_DSI_GIT_AUTH_TOKEN_FILE=""
		_DSI_MANAGED_WORKTREE=0
		# 1. Unset in caller env -> forwards 0 from credentials.sh without leaking secrets or executing bad lines
		unset AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE UNRELATED_SECRET
		export CAPTURE_ENV_FILE="$root/from-creds.env"
		pid=$(_dsi_launch_worker "manual-cli-43332-1" "$root/wt" title prompt standard "" Build+ "$root/launch1.log" 43332 owner/repo me) || exit 1
		[[ "$pid" =~ ^[0-9]+$ ]] || exit 1
		for ((i = 0; i < 40; i++)); do [[ -f "$CAPTURE_ENV_FILE" ]] && break; sleep 0.05; done
		grep -Fxq 'FLAG=0' "$CAPTURE_ENV_FILE" || exit 1
		grep -Fxq 'SECRET=<unset>' "$CAPTURE_ENV_FILE" || exit 1
		[[ ! -e "$root/home/cred-exec-sentinel" ]] || exit 1
		# 2. Explicit caller env =1 overrides credentials.sh =0
		export AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=1
		export CAPTURE_ENV_FILE="$root/from-env.env"
		pid=$(_dsi_launch_worker "manual-cli-43332-2" "$root/wt" title prompt standard "" Build+ "$root/launch2.log" 43332 owner/repo me) || exit 1
		[[ "$pid" =~ ^[0-9]+$ ]] || exit 1
		for ((i = 0; i < 40; i++)); do [[ -f "$CAPTURE_ENV_FILE" ]] && break; sleep 0.05; done
		grep -Fxq 'FLAG=1' "$CAPTURE_ENV_FILE" || exit 1
		grep -Fxq 'SECRET=<unset>' "$CAPTURE_ENV_FILE" || exit 1
	) || result=1
	rm -rf "$root"
	print_result "worker launch forwards AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE safely from credentials.sh or env (GH#43332)" "$result"
	return 0
}

test_launch_worker_strips_inherited_oauth_pool_keys() {
	local root="" result=0
	root=$(mktemp -d)
	mkdir -p "$root/home" "$root/wt" "$root/logs"
	cat >"$root/runtime" <<'FIXTURE'
#!/usr/bin/env bash
if [[ "${AIDEVOPS_GIT_AUTH_PREFLIGHT_ONLY:-0}" == "1" ]]; then
	exit 0
fi
printf 'ANT=%s\nANT_SRC=%s\nOAI=%s\nOAI_SRC=%s\nXAI=%s\nXAI_SRC=%s\n' \
	"${ANTHROPIC_API_KEY:-<unset>}" "${AIDEVOPS_ANTHROPIC_API_KEY_SOURCE:-<unset>}" \
	"${OPENAI_API_KEY:-<unset>}" "${AIDEVOPS_OPENAI_API_KEY_SOURCE:-<unset>}" \
	"${XAI_API_KEY:-<unset>}" "${AIDEVOPS_XAI_API_KEY_SOURCE:-<unset>}" >"${CAPTURE_ENV_FILE}"
exit 0
FIXTURE
	chmod 700 "$root/runtime"
	(
		export HOME="$root/home"
		_DSI_HEADLESS="$root/runtime"
		_DSI_LOG_DIR="$root/logs"
		_DSI_GIT_AUTH_TOKEN_FILE=""
		_DSI_MANAGED_WORKTREE=0
		# 1. Pool-injected V1 keys are stripped; explicit static keys survive.
		export ANTHROPIC_API_KEY="v1-anthropic-oauth-fixture"
		export AIDEVOPS_ANTHROPIC_API_KEY_SOURCE="oauth-pool"
		export OPENAI_API_KEY="v1-openai-oauth-fixture"
		export AIDEVOPS_OPENAI_API_KEY_SOURCE="oauth-pool"
		export XAI_API_KEY="explicit-static-xai-fixture"
		unset AIDEVOPS_XAI_API_KEY_SOURCE
		export CAPTURE_ENV_FILE="$root/pool-stripped.env"
		pid=$(_dsi_launch_worker "manual-cli-43943-1" "$root/wt" title prompt standard "" Build+ "$root/launch1.log" 43943 owner/repo me) || exit 1
		[[ "$pid" =~ ^[0-9]+$ ]] || exit 1
		for ((i = 0; i < 40; i++)); do [[ -f "$CAPTURE_ENV_FILE" ]] && break; sleep 0.05; done
		grep -Fxq 'ANT=<unset>' "$CAPTURE_ENV_FILE" || exit 1
		grep -Fxq 'ANT_SRC=<unset>' "$CAPTURE_ENV_FILE" || exit 1
		grep -Fxq 'OAI=<unset>' "$CAPTURE_ENV_FILE" || exit 1
		grep -Fxq 'OAI_SRC=<unset>' "$CAPTURE_ENV_FILE" || exit 1
		grep -Fxq 'XAI=explicit-static-xai-fixture' "$CAPTURE_ENV_FILE" || exit 1
		grep -Fxq 'XAI_SRC=<unset>' "$CAPTURE_ENV_FILE" || exit 1
		# 2. Explicit static ANTHROPIC_API_KEY without oauth-pool source is preserved.
		export ANTHROPIC_API_KEY="explicit-static-anthropic-fixture"
		unset AIDEVOPS_ANTHROPIC_API_KEY_SOURCE OPENAI_API_KEY AIDEVOPS_OPENAI_API_KEY_SOURCE
		export CAPTURE_ENV_FILE="$root/static-preserved.env"
		pid=$(_dsi_launch_worker "manual-cli-43943-2" "$root/wt" title prompt standard "" Build+ "$root/launch2.log" 43943 owner/repo me) || exit 1
		[[ "$pid" =~ ^[0-9]+$ ]] || exit 1
		for ((i = 0; i < 40; i++)); do [[ -f "$CAPTURE_ENV_FILE" ]] && break; sleep 0.05; done
		grep -Fxq 'ANT=explicit-static-anthropic-fixture' "$CAPTURE_ENV_FILE" || exit 1
	) || result=1
	rm -rf "$root"
	print_result "worker launch strips inherited oauth-pool provider keys while preserving static keys (GH#43943)" "$result"
	return 0
}

test_launch_worker_forwards_bounded_git_auth() {
	# shellcheck source=./test-headless-runtime-contract-tests.sh
	source "${BASH_SOURCE[0]%/*}/test-headless-runtime-contract-tests.sh"
	test_repository_bound_git_auth_contract
	test_detached_git_auth_envelope
	local failed=1
	if grep -Fq 'AIDEVOPS_GIT_AUTH_TOKEN_FILE="$_DSI_GIT_AUTH_TOKEN_FILE"' "$HELPER_PATH" &&
		grep -Fq 'AIDEVOPS_GIT_AUTH_EXPECTED_ORIGIN="$_DSI_GIT_AUTH_EXPECTED_ORIGIN"' "$HELPER_PATH" &&
		grep -Fq 'GIT_ASKPASS="$_DSI_ASKPASS_HELPER"' "$HELPER_PATH" &&
		grep -Fq 'GIT_AUTHOR_NAME="$_DSI_GIT_AUTHOR_NAME"' "$HELPER_PATH" &&
		! grep -Eq 'GH_TOKEN=.*(<|cat|read_token)' "$HELPER_PATH"; then
		failed=0
	fi
	print_result "worker launch forwards bounded Git auth without token argv" "$failed"
	return 0
}

test_detached_git_auth_envelope() {
	local root="" result=0
	root=$(mktemp -d)
	root=$(cd "$root" && pwd -P)
	_test_git_auth_token_fixture "$root/home"
	cat >"$root/token-helper" <<'FIXTURE'
#!/usr/bin/env bash
case "$1" in
create) printf '%s' "$HOME/.aidevops/.agent-workspace/tokens/worker-fixture.token" ;;
validate) exec "$FIXTURE_SCRIPTS/worker-token-helper.sh" "$@" --local-only ;;
revoke) exec "$FIXTURE_SCRIPTS/worker-token-helper.sh" "$@" ;;
*) exit 1 ;;
esac
FIXTURE
	cat >"$root/runtime" <<'FIXTURE'
#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$FIXTURE_SCRIPTS"
source "$SCRIPT_DIR/headless-runtime-lib.sh"
source "$SCRIPT_DIR/headless-runtime-run.sh"
source "$SCRIPT_DIR/headless-runtime-worker-prepare.sh"
source "$SCRIPT_DIR/shared-temp-workspace.sh"
# Only unrelated worker setup is stubbed; authentication, temp-root setup,
# detach, and cleanup are production functions, executed in fresh processes
# with the real envelope.
_hrff_capture_external_outcome_contract() { return 0; }
_ensure_valid_launch_cwd() { return 0; }
_validate_issue_worker_env_contract() { return 0; }
_recover_deleted_cwd_before_launch() { return 0; }
role=worker private_workload=0 detach=0
session_key="$FIXTURE_SESSION" work_dir="$WORKER_WORKTREE_PATH" title=fixture prompt=fixture
_cmd_run_stop=0
for arg in "$@"; do [[ "$arg" != --detach ]] || detach=1; done
shift
[[ "$AIDEVOPS_SESSION_ORIGIN" == worker && "$AIDEVOPS_HEADLESS" == true ]] || exit 1
_prepare_cmd_run_environment "$@" || exit 1
[[ "$_cmd_run_stop" != 1 ]] || exit 0
[[ -f "$AIDEVOPS_GIT_AUTH_TOKEN_FILE" ]] || exit 1
_headless_git_auth_sandbox_env_is_normalized || exit 1
printf '%s\n' ready >"$FIXTURE_ROOT/ready"
cleanup_headless_git_auth
printf '%s\n' cleaned >"$FIXTURE_ROOT/cleaned"
FIXTURE
	chmod 700 "$root/runtime" "$root/token-helper"
	(
		export HOME="$root/home" FIXTURE_ROOT="$root"
		export FIXTURE_SCRIPTS="$_DSI_SCRIPT_DIR" FIXTURE_SESSION="git-auth-fixture-$$"
		# GH#33402: interactive caller metadata must not leak into the worker,
		# including the re-executed detached child and synchronous preflight.
		export AIDEVOPS_SESSION_ORIGIN=interactive AIDEVOPS_HEADLESS=false
		# GH#34556: the detached log lands in this approved root (with a space).
		export AIDEVOPS_WORKSPACE_DIR="$root/approved workspace"
		local log_root="$root/approved workspace/tmp" runtime_log=""
		_DSI_HEADLESS="$root/runtime"
		_DSI_TOKEN_HELPER="$root/token-helper"
		_DSI_ASKPASS_HELPER="$_DSI_SCRIPT_DIR/../scripts/github-auth-askpass.sh"
		_DSI_LOG_DIR="$root/logs"
		mkdir -p "$root/repo"
		command git -C "$root/repo" init -q
		command git -C "$root/repo" remote add origin https://github.com/owner/repo.git
		_dsi_prepare_worker_git_auth owner/repo "$root/repo" fixture || exit 1
		[[ -n "$_DSI_GIT_AUTH_TOKEN_FILE" ]] || exit 1
		# Exercise the real cmd_run/import path too, stopping before any model or
		# worktree ownership side effects. Preflight must not revoke the token.
		env AIDEVOPS_GIT_AUTH_PREFLIGHT_ONLY=1 WORKER_REPO_SLUG=owner/repo \
			AIDEVOPS_GIT_AUTH_TOKEN_FILE="$_DSI_GIT_AUTH_TOKEN_FILE" \
			AIDEVOPS_GIT_AUTH_EXPECTED_ORIGIN="$_DSI_GIT_AUTH_EXPECTED_ORIGIN" \
			GIT_ASKPASS="$_DSI_ASKPASS_HELPER" GIT_TERMINAL_PROMPT=0 \
			GIT_AUTHOR_NAME="$_DSI_GIT_AUTHOR_NAME" GIT_AUTHOR_EMAIL="$_DSI_GIT_AUTHOR_EMAIL" \
			GIT_COMMITTER_NAME="$_DSI_GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$_DSI_GIT_AUTHOR_EMAIL" \
			"$FIXTURE_SCRIPTS/headless-runtime-helper.sh" run --role worker \
			--session-key "$FIXTURE_SESSION" --dir "$root/repo" --title fixture \
			--prompt fixture --detach >"$root/preflight.log" 2>&1 || exit 1
		[[ -f "$_DSI_GIT_AUTH_TOKEN_FILE" ]] || exit 1
		[[ -z "$(find "$root" -name "worker-${FIXTURE_SESSION}.log.*" -print -quit)" ]] || exit 1
		local pid="" attempt=0
		pid=$(_dsi_launch_worker "$FIXTURE_SESSION" "$root/repo" fixture fixture standard '' '' "$root/launch.log" 1 owner/repo fixture) || exit 1
		[[ "$pid" =~ ^[0-9]+$ ]] || exit 1
		for ((attempt = 0; attempt < 50; attempt++)); do
			[[ ! -f "$root/cleaned" ]] || break
			sleep 0.1
		done
		[[ -f "$root/ready" && -f "$root/cleaned" && ! -e "$_DSI_GIT_AUTH_TOKEN_FILE" ]] || exit 1
		runtime_log=$(_dsi_detached_runtime_log "$root/launch.log") || exit 1
		[[ "$runtime_log" == "$log_root"/"worker-${FIXTURE_SESSION}.log."* && -f "$runtime_log" ]] || exit 1
		[[ ! -e "/tmp/worker-${FIXTURE_SESSION}.log" ]] || exit 1
		rm -f "$root/ready" "$root/cleaned"
		_test_git_auth_token_fixture "$HOME"
		_dsi_prepare_worker_git_auth owner/repo "$root/repo" fixture || exit 1
		_DSI_GIT_AUTH_EXPECTED_ORIGIN=https://github.com/owner/other
		for attempt in 1 2; do
			if _dsi_launch_worker "$FIXTURE_SESSION" "$root/repo" fixture fixture standard '' '' "$root/rejected.log" 1 owner/repo fixture; then exit 1; fi
		done
		[[ ! -f "$root/ready" && "$(find "$root" -name "worker-${FIXTURE_SESSION}.log.*" | wc -l | tr -d ' ')" == 1 ]] || exit 1
		[[ -f "$_DSI_GIT_AUTH_TOKEN_FILE" ]] || exit 1
		[[ "$(grep -c 'reason=repository_mismatch' "$root/rejected.log")" == 2 ]] || exit 1
		! grep -q 'fixture-only-not-a-credential' "$root/launch.log" "$root/rejected.log" || exit 1
		_dsi_revoke_worker_git_auth
		[[ ! -f "$HOME/.aidevops/.agent-workspace/tokens/worker-fixture.token" && -f "$root/rejected.log" ]] || exit 1
	) || result=1
	rm -rf "$root"
	print_result "producer envelope survives detached readiness; cleanup follows readiness and repeated local failures never detach" "$result"
	return 0
}

_test_setup_slow_detach_fixtures() {
	local root="$1"
	mkdir -p "$root/bin" "$root/home" "$root/repo" "$root/logs"
	cat >"$root/bin/gh" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "auth" && "${2:-}" == "token" ]]; then
	printf '%s\n' 'fixture-delegated-token-not-real'
	exit 0
fi
exit 0
STUB
	cat >"$root/bin/curl" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
for arg in "$@"; do
	if [[ "$arg" == '%{http_code}' ]]; then
		printf '200'
		exit 0
	fi
done
printf '{}'
exit 0
STUB
	cat >"$root/slow-runtime" <<'FIXTURE'
#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$FIXTURE_SCRIPTS"
source "$SCRIPT_DIR/headless-runtime-lib.sh"
source "$SCRIPT_DIR/headless-runtime-run.sh"
source "$SCRIPT_DIR/headless-runtime-worker-prepare.sh"
source "$SCRIPT_DIR/shared-temp-workspace.sh"
_hrff_capture_external_outcome_contract() { return 0; }
_ensure_valid_launch_cwd() { return 0; }
_validate_issue_worker_env_contract() { return 0; }
_recover_deleted_cwd_before_launch() { return 0; }
role=worker private_workload=0 detach=0
session_key="$FIXTURE_SESSION" work_dir="$WORKER_WORKTREE_PATH" title=fixture prompt=fixture
_cmd_run_stop=0
for arg in "$@"; do [[ "$arg" != --detach ]] || detach=1; done
shift
# Simulate a slow outer --detach launcher (>3s) without slowing preflight.
if [[ "$detach" -eq 1 && "${AIDEVOPS_GIT_AUTH_PREFLIGHT_ONLY:-0}" != "1" ]]; then
	sleep 3.3
fi
_prepare_cmd_run_environment "$@" || exit 1
[[ "$_cmd_run_stop" != 1 ]] || exit 0
# Detached child: token must still exist and validate cleanly after slow detach.
[[ -f "$AIDEVOPS_GIT_AUTH_TOKEN_FILE" ]] || exit 1
_headless_git_auth_sandbox_env_is_normalized || exit 1
printf '%s\n' "$$" >"$FIXTURE_ROOT/child.pid"
printf '[lifecycle] worker_started session=%s\n' "$session_key"
for ((tick = 0; tick < 80; tick++)); do
	[[ ! -f "$FIXTURE_ROOT/release-child" ]] || break
	sleep 0.1
done
cleanup_headless_git_auth
printf '%s\n' cleaned >"$FIXTURE_ROOT/cleaned"
FIXTURE
	chmod 700 "$root/bin/gh" "$root/bin/curl" "$root/slow-runtime"
	return 0
}

# GH#43694: exercise real worker-token-helper.sh create (delegated strategy) +
# --local-only validation across a slow outer --detach wrapper (>3s) so neither
# create/validate drift nor premature PID-resolution revocation can regress.
test_delegated_token_create_validate_and_slow_detach_contract() {
	local root="" result=0
	root=$(mktemp -d)
	root=$(cd "$root" && pwd -P)
	_test_setup_slow_detach_fixtures "$root"
	(
		export HOME="$root/home" PATH="$root/bin:$PATH"
		export GH_TOKEN="fixture-delegated-token-not-real"
		export FIXTURE_ROOT="$root" FIXTURE_SCRIPTS="$_DSI_SCRIPT_DIR"
		export FIXTURE_SESSION="slow-detach-43694-$$"
		export AIDEVOPS_WORKSPACE_DIR="$root/workspace"
		export AIDEVOPS_DSI_READY_TIMEOUT_SECONDS=15
		export AIDEVOPS_DSI_STARTUP_STABILITY_TENTHS=3
		export AIDEVOPS_DSI_PID_RESOLVE_TIMEOUT_SECONDS=10
		command git -C "$root/repo" init -q
		command git -C "$root/repo" remote add origin https://github.com/owner/repo.git
		_DSI_TOKEN_HELPER="$_DSI_SCRIPT_DIR/worker-token-helper.sh"
		_DSI_ASKPASS_HELPER="$_DSI_SCRIPT_DIR/github-auth-askpass.sh"
		_DSI_HEADLESS="$root/slow-runtime"
		_DSI_LOG_DIR="$root/logs"
		_DSI_WORKTREE_PATH="$root/repo"
		_DSI_ISSUE_URL="https://github.com/owner/repo/issues/43694"
		_DSI_ISSUE_TITLE="GH#43694 slow detach fixture"
		_DSI_TIER="thinking"
		_DSI_SELECTED_MODEL=""
		_DSI_ARG_AGENT="Build+"
		_DSI_MANAGED_WORKTREE=0
		_DSI_DISPATCH_BASE_BRANCH="main"
		_dsi_register_ledger() {
			printf '%s\n' "$4" >"$root/ledger.pid"
			return 0
		}
		_dsi_prepare_worker_git_auth owner/repo "$root/repo" fixture >/dev/null 2>&1 || exit 1
		local created_token="$_DSI_GIT_AUTH_TOKEN_FILE"
		[[ -f "$created_token" && -f "${created_token%.token}.meta" ]] || exit 1
		[[ "$(jq -r '.strategy' "${created_token%.token}.meta")" == "delegated" ]] || exit 1
		# Direct --local-only validation against the real created token must pass with empty stdout.
		local local_out=""
		local_out=$("$_DSI_TOKEN_HELPER" validate --token-file "$created_token" --repo owner/repo --local-only 2>/dev/null) || exit 1
		[[ -z "$local_out" ]] || exit 1
		# Full _dsi_launch_and_report must wait out the >3s detach without revoking the token.
		_dsi_launch_and_report 43694 owner/repo fixture "$FIXTURE_SESSION" >/dev/null 2>&1 || exit 1
		[[ -f "$root/child.pid" && -f "$root/ledger.pid" ]] || exit 1
		local child_pid="" ledger_pid=""
		child_pid=$(<"$root/child.pid")
		ledger_pid=$(<"$root/ledger.pid")
		[[ "$child_pid" =~ ^[0-9]+$ && "$ledger_pid" == "$child_pid" ]] || exit 1
		[[ -f "$created_token" ]] || exit 1
		: >"$root/release-child"
		local wait_tick=0
		for ((wait_tick = 0; wait_tick < 50; wait_tick++)); do
			[[ ! -f "$root/cleaned" ]] || break
			sleep 0.1
		done
		[[ -f "$root/cleaned" && ! -e "$created_token" ]] || exit 1
	) || result=1
	if [[ -f "$root/child.pid" ]]; then
		local leftover_pid=""
		leftover_pid=$(<"$root/child.pid")
		kill "$leftover_pid" 2>/dev/null || true
	fi
	rm -rf "$root"
	print_result "real delegated token create+validate survives >3s outer detach without premature revocation (GH#43694)" "$result"
	return 0
}

test_askpass_rejects_changed_origin() {
	local test_dir="" home_dir="" repo_dir="" token_dir="" token_file=""
	test_dir=$(mktemp -d)
	test_dir=$(cd "$test_dir" && pwd -P)
	home_dir="${test_dir}/home"
	repo_dir="${test_dir}/repo"
	token_dir="${home_dir}/.aidevops/.agent-workspace/tokens"
	token_file="${token_dir}/worker-fixture.token"
	mkdir -p "$repo_dir" "$token_dir"
	chmod 700 "$token_dir"
	printf '%s' 'fixture-token-value' >"$token_file"
	printf '%s\n' '{"token_id":"worker-fixture","repo":"owner/repo","strategy":"github-app","expires_at":"2099-01-01T00:00:00Z","created_at":"2026-01-01T00:00:00Z","pid":1,"app_slug":"fixture-app"}' >"${token_file%.token}.meta"
	chmod 600 "$token_file" "${token_file%.token}.meta"
	command git -C "$repo_dir" init -q
	command git -C "$repo_dir" remote add origin https://github.com/owner/repo.git

	local username="" password="" changed_output="" changed_status=0
	username=$(HOME="$home_dir" WORKER_REPO_SLUG=owner/repo WORKER_WORKTREE_PATH="$repo_dir" \
		AIDEVOPS_GIT_AUTH_EXPECTED_ORIGIN=https://github.com/owner/repo \
		AIDEVOPS_GIT_AUTH_TOKEN_FILE="$token_file" \
		"$ASKPASS_PATH" "Username for 'https://github.com':")
	password=$(HOME="$home_dir" WORKER_REPO_SLUG=owner/repo WORKER_WORKTREE_PATH="$repo_dir" \
		AIDEVOPS_GIT_AUTH_EXPECTED_ORIGIN=https://github.com/owner/repo \
		AIDEVOPS_GIT_AUTH_TOKEN_FILE="$token_file" \
		"$ASKPASS_PATH" "Password for 'https://github.com':")
	command git -C "$repo_dir" remote set-url origin https://github.com/owner/other.git
	changed_output=$(HOME="$home_dir" WORKER_REPO_SLUG=owner/repo WORKER_WORKTREE_PATH="$repo_dir" \
		AIDEVOPS_GIT_AUTH_EXPECTED_ORIGIN=https://github.com/owner/repo \
		AIDEVOPS_GIT_AUTH_TOKEN_FILE="$token_file" \
		"$ASKPASS_PATH" "Password for 'https://github.com':" 2>/dev/null) || changed_status=$?

	local failed=1
	if [[ "$username" == "x-access-token" && "$password" == "fixture-token-value" &&
		"$changed_status" -ne 0 && -z "$changed_output" ]]; then
		failed=0
	fi
	rm -rf "$test_dir"
	print_result "AskPass serves only the prevalidated exact repository origin" "$failed" "changed_status=$changed_status"
	return 0
}

# GH#33629: verified same-ID transfer drift is a distinct pre-claim prerequisite
# with an explicit compare-and-swap repair; unknown origins still fail closed.
test_origin_identity_drift_prerequisite_and_repair() {
	local root="" result=0
	root=$(mktemp -d)
	root=$(cd "$root" && pwd -P)
	(
		# owner/repo is the transferred (current) name; old/repo redirects to it.
		gh() {
			case "$2" in
			repos/old/repo | repos/owner/repo) printf '42\towner/repo\n' ;;
			repos/other/repo) printf '99\tother/repo\n' ;;
			*) return 1 ;;
			esac
			return 0
		}
		_DSI_TOKEN_HELPER=$(type -P true)
		_DSI_ASKPASS_HELPER=$(type -P true)
		MOCK_REPO_PATH="$root/repo"
		local repo="$root/repo"
		command git -C "$root" init -q repo
		command git -C "$repo" remote add origin https://github.com/owner/repo.git
		command git -C "$repo" remote add upstream https://github.com/up/repo.git
		_dsi_runner_local_prerequisite "$repo" owner/repo >/dev/null || exit 1
		command git -C "$repo" remote set-url origin https://github.com/old/repo.git
		[[ "$(_dsi_runner_local_prerequisite "$repo" owner/repo)" == repository_identity_drift ]] || exit 1
		[[ "$(_dsi_origin_identity_hint repository_identity_drift owner/repo)" != *old/* ]] || exit 1
		command git -C "$repo" remote set-url origin https://github.com/other/repo.git
		[[ "$(_dsi_runner_local_prerequisite "$repo" owner/repo)" == repository_origin_mismatch ]] || exit 1
		command git -C "$repo" remote set-url origin https://github.com/gone/repo.git
		[[ "$(_dsi_runner_local_prerequisite "$repo" owner/repo)" == repository_origin_mismatch ]] || exit 1
		# Unknown identity is never rewritten, with or without --apply.
		if cmd_repair_origin owner/repo --apply 2>/dev/null; then exit 1; fi
		[[ "$(command git -C "$repo" remote get-url origin)" == https://github.com/gone/repo.git ]] || exit 1
		# Verified drift: plan-only by default, then transport-preserving CAS.
		command git -C "$repo" remote set-url origin git@github.com:old/repo.git
		cmd_repair_origin owner/repo >/dev/null 2>&1 || exit 1
		[[ "$(command git -C "$repo" remote get-url origin)" == git@github.com:old/repo.git ]] || exit 1
		command git -C "$repo" config remote.origin.pushurl git@github.com:old/repo.git
		if cmd_repair_origin owner/repo --apply 2>/dev/null; then exit 1; fi
		command git -C "$repo" config --unset remote.origin.pushurl
		cmd_repair_origin owner/repo --apply >/dev/null 2>&1 || exit 1
		[[ "$(command git -C "$repo" remote get-url origin)" == git@github.com:owner/repo.git ]] || exit 1
		[[ "$(command git -C "$repo" remote get-url upstream)" == https://github.com/up/repo.git ]] || exit 1
		command git -C "$repo" remote set-url origin https://github.com/old/repo.git
		cmd_repair_origin owner/repo --apply >/dev/null 2>&1 || exit 1
		[[ "$(command git -C "$repo" remote get-url origin)" == https://github.com/owner/repo.git ]] || exit 1
		_dsi_runner_local_prerequisite "$repo" owner/repo >/dev/null || exit 1
		# Scoped tokens disabled: the auth gate does not apply, so neither does this.
		command git -C "$repo" remote set-url origin https://github.com/other/repo.git
		WORKER_SCOPED_TOKENS=false _dsi_runner_local_prerequisite "$repo" owner/repo >/dev/null || exit 1
	) || result=1
	rm -rf "$root"
	print_result "verified transfer drift is a pre-claim prerequisite with a fail-closed CAS repair" "$result"
	return 0
}

# shellcheck source=./test-dispatch-single-issue-tracking.sh
# shellcheck disable=SC1091
source "${BASH_SOURCE[0]%/*}/test-dispatch-single-issue-tracking.sh"

test_live_dispatch_detects_issue_repo() {
	MOCK_LEDGER_RECORD=""
	MOCK_PS_LINES='700 S bash /Users/test/.aidevops/agents/scripts/headless-runtime-helper.sh run --role worker --session-key manual-cli-12345-999 --dir /tmp/aidevops-existing --title Issue #12345 --prompt-file /tmp/prompt'

	local record="" rc=0
	record=$(_dsi_find_live_dispatch 12345 owner/repo "") || rc=$?

	local found=1
	[[ "$rc" -eq 0 && "$record" == process$'\t'700$'\t'*$'\t'/tmp/aidevops-existing$'\t'manual-cli-12345-999 ]] && found=0
	print_result "live process evidence detects active issue/repo worker" "$found" "rc=$rc record=$record"
	return 0
}

test_guard_blocks_ledger_duplicate() {
	MOCK_PS_LINES=""
	MOCK_LEDGER_RECORD=$'ledger\t888\t/tmp/manual.log\t/tmp/aidevops-existing\tmanual-cli-12345-1'

	local out="" rc=0
	out=$(_dsi_guard_no_existing_dispatch 12345 owner/repo 2>&1) || rc=$?

	local blocked=1
	[[ "$rc" -eq 1 && "$out" == *"Existing PID:"* && "$out" == *"888"* && "$out" == *"Existing worktree:"* ]] && blocked=0
	print_result "duplicate guard blocks active ledger dispatch" "$blocked" "rc=$rc output=$out"
	return 0
}

test_guard_blocks_live_worktree_duplicate() {
	MOCK_LEDGER_RECORD=""
	MOCK_PS_LINES='701 S opencode run --dir /tmp/aidevops-recovery --title Issue #9999 "/full-loop Implement issue #9999"'

	local out="" rc=0
	out=$(_dsi_guard_no_existing_dispatch 12345 owner/repo /tmp/aidevops-recovery 2>&1) || rc=$?

	local blocked=1
	[[ "$rc" -eq 1 && "$out" == *"701"* && "$out" == *"/tmp/aidevops-recovery"* ]] && blocked=0
	print_result "duplicate guard blocks active worktree owner" "$blocked" "rc=$rc output=$out"
	return 0
}



test_status_reports_live_process_without_ledger() {
	MOCK_LEDGER_RECORD=""
	MOCK_PS_LINES='702 S bash /Users/test/.aidevops/agents/scripts/headless-runtime-helper.sh run --role worker --session-key manual-cli-12345-777 --dir /tmp/aidevops-existing --title Issue #12345 --prompt-file /tmp/prompt'

	local out="" rc=0
	out=$(cmd_status 12345 owner/repo 2>&1) || rc=$?

	local active=1
	[[ "$rc" -eq 0 && "$out" == *"Active dispatch"* && "$out" == *"live process evidence"* && "$out" == *"702"* ]] && active=0
	print_result "status reports live process when ledger is missing" "$active" "rc=$rc output=$out"
	return 0
}

test_status_rejects_dead_or_reused_ledger_pid() {
	MOCK_LEDGER_RECORD=$'ledger\t888\t/tmp/manual.log\t/tmp/aidevops-existing\tmanual-cli-12345-1'
	MOCK_LIVE_PIDS=""
	MOCK_PS_LINES=""

	local out="" rc=0
	out=$(cmd_status 12345 owner/repo 2>&1) || rc=$?
	local dead_rejected=1
	[[ "$rc" -eq 0 && "$out" == *"No active dispatch"* && "$out" != *"Active dispatch"* ]] && dead_rejected=0
	print_result "status rejects a dead ledger PID despite active lease evidence" "$dead_rejected" "rc=$rc output=$out"

	MOCK_LIVE_PIDS="888"
	MOCK_PS_LINES='888 S bash /tmp/unrelated-process --session-key unrelated --dir /tmp/aidevops-existing'
	rc=0
	out=$(cmd_status 12345 owner/repo 2>&1) || rc=$?
	local reused_rejected=1
	[[ "$rc" -eq 0 && "$out" == *"No active dispatch"* && "$out" != *"Active dispatch"* ]] && reused_rejected=0
	print_result "status rejects a reused PID with mismatched worker identity" "$reused_rejected" "rc=$rc output=$out"

	MOCK_LEDGER_RECORD=""
	MOCK_LIVE_PIDS=""
	MOCK_PS_LINES=""
	return 0
}

test_status_accepts_live_identity_matched_ledger_pid() {
	MOCK_LEDGER_RECORD=$'ledger\t888\t/tmp/manual.log\t/tmp/aidevops-existing\tmanual-cli-12345-1'
	MOCK_LIVE_PIDS="888"
	MOCK_PS_LINES='888 S bash /Users/test/.aidevops/agents/scripts/headless-runtime-helper.sh run --role worker --session-key manual-cli-12345-1 --dir /tmp/aidevops-existing --title Issue #12345'

	local out="" rc=0
	out=$(cmd_status 12345 owner/repo 2>&1) || rc=$?
	local active=1
	[[ "$rc" -eq 0 && "$out" == *"Active dispatch"* && "$out" == *"Existing session: manual-cli-12345-1"* ]] && active=0
	print_result "status accepts a live identity-matched ledger PID" "$active" "rc=$rc output=$out"

	MOCK_LEDGER_RECORD=""
	MOCK_LIVE_PIDS=""
	MOCK_PS_LINES=""
	return 0
}

# GH#33916: real `ps` right-aligns PIDs and pads STAT; PIDs below 10000 on
# macOS carry leading spaces and must not be dropped by either evidence path.
# A live but unobservable ledger PID is unresolved, never confidently inactive.
test_status_handles_padded_ps_rows_and_unresolved_identity() {
	local worker='bash /Users/test/.aidevops/agents/scripts/headless-runtime-helper.sh run --role worker --session-key manual-cli-12345-1 --dir /tmp/aidevops-existing --title Issue #12345'
	local out="" rc=0

	MOCK_LEDGER_RECORD=$'ledger\t888\t/tmp/manual.log\t/tmp/aidevops-existing\tmanual-cli-12345-1'
	MOCK_LIVE_PIDS="888"
	MOCK_PS_LINES="  888 Ss   ${worker}"
	out=$(cmd_status 12345 owner/repo 2>&1) || rc=$?
	local ledger_ok=1
	[[ "$rc" -eq 0 && "$out" == *"Active dispatch for #12345 (owner/repo):"* && "$out" == *"888"* ]] && ledger_ok=0
	print_result "status verifies a padded ledger PID row" "$ledger_ok" "rc=$rc output=$out"

	MOCK_LEDGER_RECORD=""
	MOCK_PS_LINES="  703 S+   ${worker}"
	rc=0
	out=$(cmd_status 12345 owner/repo 2>&1) || rc=$?
	local process_ok=1
	[[ "$rc" -eq 0 && "$out" == *"live process evidence"* && "$out" == *"703"* ]] && process_ok=0
	print_result "status detects a padded live worker row without ledger evidence" "$process_ok" "rc=$rc output=$out"

	MOCK_LEDGER_RECORD=$'ledger\t888\t/tmp/manual.log\t/tmp/aidevops-existing\tmanual-cli-12345-1'
	MOCK_PS_LINES=""
	rc=0
	out=$(cmd_status 12345 owner/repo 2>&1) || rc=$?
	local unresolved_ok=1
	[[ "$rc" -eq 0 && "$out" == *"Unresolved dispatch"* && "$out" != *"No active dispatch"* ]] && unresolved_ok=0
	print_result "status reports a live unobservable ledger PID as unresolved" "$unresolved_ok" "rc=$rc output=$out"

	MOCK_LEDGER_RECORD=""
	MOCK_LIVE_PIDS=""
	MOCK_PS_LINES=""
	return 0
}

# -----------------------------------------------------------------------------
# Runner
# -----------------------------------------------------------------------------
test_fresh_runner_capability_before_manual_claim() {
	local result=0
	python3 - "$HELPER_PATH" <<'PY' || result=1
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

# Use the production dispatch/resume path and capability validator. All external
# effects are isolated spies, including the secret backend (never live secrets).
invocation = r'''
source "$HELPER"
_dsi_validate_dispatch_target() {
    _DSI_ISSUE_LABELS=""
    _DSI_ISSUE_META_JSON='{"body":"requires-secrets: FIXTURE_A"}'
    if [[ "$_DSI_RESUME_MODE" == 1 ]]; then
        _dsi_resolve_permission_resume || return 1
    fi
    return 0
}
_dsi_resolve_permission_resume() {
    _DSI_WORKTREE_PATH="$FIXTURE_ROOT"
    _DSI_WORKTREE_BRANCH=feature/preserved
    _DSI_RESUME_SESSION=manual-cli-123-100
    _DSI_RESUME_REQUEST=perm-0000000000000000
    return 0
}
_dsi_repo_path_for_slug() { printf '%s' "$REPO_PATH"; return 0; }
_dsi_resolve_runner_login() { printf runner; return 0; }
_dsi_run_dedup_check() {
    _DSI_DEDUP_STATE=clear _DSI_DEDUP_RC=1 _DSI_DEDUP_RESULT=clear
    return 0
}
_dsi_guard_no_existing_dispatch() { return 0; }
# PR-evidence ownership is exercised by its own fixture; keep this one hermetic.
_dsi_run_pr_evidence_check() {
    _DSI_PR_EVIDENCE_STATE=clear _DSI_PR_EVIDENCE_RC=1 _DSI_PR_EVIDENCE_RESULT=""
    return 0
}
gh() {
    [[ "$*" == *'repos/owner/repo/issues/123'* ]] || return 1
    [[ "$FETCH_RC" == 0 ]] || return 1
    printf '%s' "$FRESH_META"
    return 0
}
_dsi_acquire_consensus_claim() { printf 'claim\n' >>"$EVENTS"; return 0; }
_dsi_run_required_predispatch_validator() { return 0; }
_dsi_apply_prelaunch_ceremony_if_enabled() { printf 'ceremony\n' >>"$EVENTS"; return 0; }
_dsi_create_worktree() {
    printf 'worktree\n' >>"$EVENTS"
    _DSI_WORKTREE_PATH="$FIXTURE_ROOT"
    return 0
}
_dsi_prepare_worker_git_auth() { printf 'auth\n' >>"$EVENTS"; return 0; }
lock_issue_for_worker() { printf 'lock\n' >>"$EVENTS"; return 0; }
_dsi_launch_and_report() { printf 'launch\n' >>"$EVENTS"; return 0; }
_dsi_bind_worktree_lifetime() { return 0; }
unset AIDEVOPS_DISPATCH_BASE_REF AIDEVOPS_WORKTREE_BASE
"$@"
'''
names = ['FIXTURE_A', 'FIXTURE_B', 'FIXTURE_C', 'FIXTURE_D', 'FIXTURE_E']
issue = dict(number=123, state='open', labels=[],
             body='requires-secrets: ' + ', '.join(names))
with tempfile.TemporaryDirectory(prefix='manual-capability-') as temp:
    root = Path(temp)
    (root / 'aidevops').write_text('''#!/usr/bin/env python3
import os, sys
assert sys.argv[1:3] == ['secret', 'check']
sys.exit(0 if sys.argv[3] in os.environ['AVAILABLE'].split(',') else 1)
''')
    (root / 'aidevops').chmod(0o700)
    events = root / 'events'
    env = dict(os.environ, HELPER=sys.argv[1], FIXTURE_ROOT=temp,
               REPO_PATH=temp, EVENTS=str(events),
               PATH=temp + os.pathsep + os.environ['PATH'])
    cases = [
        ('five names, two absent', issue, 0, names[:3], False),
        ('requirements edited after prefetch', issue, 0, names[:1], False),
        ('failed fresh read', issue, 1, names, False),
        ('invalid fresh metadata', {}, 0, names, False),
        ('closed fresh issue', dict(issue, state='closed'), 0, names, False),
        ('wrong fresh issue', dict(issue, number=124), 0, names, False),
        ('invalid requirement', dict(issue, body='requires-secrets: invalid'), 0, names, False),
        ('all names present', issue, 0, names, True),
    ]
    for command in (['cmd_dispatch', '123', 'owner/repo'],
                    ['cmd_dispatch', '123', 'owner/repo', '--no-ceremony'],
                    ['cmd_resume', '123', 'owner/repo']):
        for label, fresh, fetch_rc, available, admitted in cases:
            events.write_text('')
            fixture_env = dict(env, FRESH_META=json.dumps(fresh),
                               FETCH_RC=str(fetch_rc), AVAILABLE=','.join(available),
                               AIDEVOPS_RUNNER_CAPABILITY_WORKER_SHELL='0')
            result = subprocess.run(['bash', '-c', invocation, 'fixture', *command],
                                    env=fixture_env, capture_output=True, text=True)
            evidence = (command, label, result.returncode, result.stdout, result.stderr)
            assert (result.returncode == 0) == admitted, evidence
            effects = events.read_text().splitlines()
            if admitted:
                expected = ['claim', 'ceremony', 'auth', 'lock', 'launch']
                if command[0] != 'cmd_resume':
                    expected.insert(2, 'worktree')
                assert effects == expected, (evidence, effects)
                assert 'source=fresh requirements=5' in result.stderr, evidence
            else:
                assert not effects, (evidence, effects)
                assert 'runner_capability_unmet' in result.stderr, evidence
                if label == 'failed fresh read':
                    # GH#34003: metadata_unreadable belongs only to the fresh read.
                    assert 'metadata_unreadable' in result.stderr, evidence
                    assert 'reason=repo_' not in result.stderr, evidence
            # Requirement names are public diagnostics only as the missing-secret
            # reason (name=NAME), matching test-runner-capability.sh.
            output = result.stdout + result.stderr
            for name in names:
                output = output.replace('reason=secret_missing name=' + name, '')
            assert not any(name in output for name in names), evidence
    # A missing registered repository must not silently check the caller's cwd.
    # GH#34003: unregistered and moved checkouts get distinct, actionable reasons
    # (never metadata_unreadable), and dry-run discloses the same refusal.
    missing = str(root / 'moved-away')
    # The stubbed target validation leaves display-only metadata unset.
    dryrun_env = dict(fixture_env, _DSI_ISSUE_TITLE='fixture', _DSI_TIER='standard',
                      _DSI_ISSUE_URL='https://github.com/owner/repo/issues/123')
    for repo_path, reason in (('', 'repo_unregistered'), (missing, 'repo_path_missing')):
        for extra in ([], ['--dry-run']):
            events.write_text('')
            command = ['cmd_dispatch', '123', 'owner/repo', *extra]
            result = subprocess.run(['bash', '-c', invocation, 'fixture', *command],
                                    env=dict(dryrun_env, REPO_PATH=repo_path),
                                    capture_output=True, text=True)
            evidence = (command, reason, result.returncode, result.stdout, result.stderr)
            assert result.returncode == 1 and not events.read_text(), evidence
            assert 'reason=' + reason in result.stderr, evidence
            assert 'metadata_unreadable' not in result.stderr, evidence
            assert 'Dry-run complete' not in result.stdout, evidence
    # A registered path still yields a clean, non-mutating dry-run.
    events.write_text('')
    result = subprocess.run(['bash', '-c', invocation, 'fixture', 'cmd_dispatch', '123', 'owner/repo', '--dry-run'],
                            env=dryrun_env, capture_output=True, text=True)
    assert result.returncode == 0 and not events.read_text(), result
    assert 'Dry-run complete' in result.stdout and 'reason=repo_' not in result.stderr, result
print('PASS 29 isolated normal/no-ceremony/resume capability admission fixtures')
PY
	print_result "fresh runner capabilities block manual claims and checkpoint resume without secret disclosure" "$result"
	return 0
}

# GH#35616: ordinary manual dispatch must honour preserved PR ownership. The
# fixture helper runs the real shared has_open_pr aggregation and sibling
# linkage policy from dispatch-dedup-pr.sh; only its GitHub reads are replaced.
# Claim, ceremony, worktree, auth, lock and launch are spies: no worker runs.
_write_pr_evidence_fixture_helper() {
	local helper="$1"
	cat >"$helper" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FIX_PR_CALLS"
[[ "${1:-}" == has-open-pr ]] || exit 2
case "$FIX_PR_MODE" in
helper_error) printf 'fixture helper crashed\n'; exit 2 ;;
empty_evidence) exit 0 ;;
esac
# shellcheck source=/dev/null
source "$FIX_SCRIPT_DIR/dispatch-dedup-pr.sh"
_ddpr_graphql_open_siblings() {
	local calls=0
	calls=$(wc -l <"$FIX_PR_CALLS")
	case "$FIX_PR_MODE" in
	lookup_fail) return 124 ;;
	malformed) return 13 ;;
	late) [[ "$calls" -ge 2 ]] || { printf '[]'; return 0; } ;;
	esac
	printf '%s' "$FIX_SIBLINGS"
	return 0
}
_has_open_pr_check_open_commits() { return 1; }
_has_open_pr_check_open_body_keyword() { return 1; }
_has_open_pr_check_merged_keywords() { return 1; }
_has_open_pr_check_task_id_title() { return 1; }
_has_open_pr_check_superseded_issue_pr() { return 1; }
has_open_pr "$2" "$3" "${4:-}"
EOF
	chmod +x "$helper"
	return 0
}

# Args: label mode siblings_json want_rc want_events want_text command...
_pr_evidence_fixture_case() {
	local label="$1"
	local mode="$2"
	local siblings="$3"
	local want_rc="$4"
	local want_events="$5"
	local want_text="$6"
	shift 6
	local out="" rc=0 events=""
	: >"$EVENTS"
	: >"$FIX_PR_CALLS"
	FIX_PR_MODE="$mode"
	FIX_SIBLINGS="$siblings"
	out=$("$@" 2>&1) || rc=$?
	events=$(paste -sd, "$EVENTS")
	if [[ "$rc" != "$want_rc" || "$events" != "$want_events" || "$out" != *"$want_text"* ]]; then
		printf 'case=%s rc=%s events=%s output=%s\n' "$label" "$rc" "$events" "$out"
		return 1
	fi
	return 0
}

# shellcheck disable=SC2317
test_manual_dispatch_refuses_preserved_pr_ownership() {
	local result=0 test_dir="" failures=""
	test_dir=$(mktemp -d)
	_write_pr_evidence_fixture_helper "${test_dir}/dedup-helper.sh"
	failures=$(
		_DSI_DEDUP_HELPER="${test_dir}/dedup-helper.sh"
		export FIX_PR_CALLS="${test_dir}/pr-calls" FIX_SCRIPT_DIR="$_DSI_SCRIPT_DIR" FIX_PR_MODE="" FIX_SIBLINGS="[]"
		export AIDEVOPS_DSI_CHECKPOINT_DIR="${test_dir}/checkpoints"
		EVENTS="${test_dir}/events"
		unset AIDEVOPS_DISPATCH_BASE_REF
		_dsi_validate_dispatch_target() {
			_DSI_ISSUE_LABELS="auto-dispatch,tier:standard"
			_DSI_ISSUE_TITLE="Fixture issue"
			_DSI_ISSUE_URL="https://example.invalid/issues/123"
			_DSI_TIER="standard"
			_DSI_ISSUE_META_JSON='{}'
			if [[ "$_DSI_RESUME_MODE" -eq 1 ]]; then
				_dsi_resolve_permission_resume || return 1
			fi
			return 0
		}
		_dsi_resolve_permission_resume() {
			_DSI_WORKTREE_PATH=/tmp/aidevops-recovery
			_DSI_WORKTREE_BRANCH=feature/preserved
			_DSI_RESUME_SESSION=manual-cli-123-100
			_DSI_RESUME_REQUEST=perm-0000000000000000
			return 0
		}
		_dsi_resolve_runner_login() { printf 'runner-self'; return 0; }
		_dsi_run_dedup_check() {
			_DSI_DEDUP_STATE=clear _DSI_DEDUP_RC=1 _DSI_DEDUP_RESULT=clear _DSI_DEDUP_ATTEMPTS=1
			return 0
		}
		_dsi_guard_no_existing_dispatch() { return 0; }
		_dsi_resolve_model() { _DSI_SELECTED_MODEL=""; return 0; }
		_dsi_check_runner_capability() { return 0; }
		_dsi_runner_local_prerequisite() { return 0; }
		_dsi_dispatch_base_ref() { printf 'origin/main'; return 0; }
		_dlw_select_worker_backend() { printf 'legacy'; return 0; }
		_dsi_run_required_predispatch_validator() { return 0; }
		_dsi_acquire_consensus_claim() { printf 'claim\n' >>"$EVENTS"; return 0; }
		_dsi_release_consensus_claim() { printf 'release:%s\n' "$4" >>"$EVENTS"; return 0; }
		_dsi_apply_prelaunch_ceremony_if_enabled() { printf 'ceremony\n' >>"$EVENTS"; return 0; }
		_dsi_create_worktree() {
			printf 'worktree\n' >>"$EVENTS"
			_DSI_WORKTREE_PATH=/tmp/aidevops-fixture
			return 0
		}
		_dsi_set_launch_provenance() { return 0; }
		_dsi_bind_worktree_lifetime() { return 0; }
		_dsi_prepare_worker_git_auth() { printf 'auth\n' >>"$EVENTS"; return 0; }
		_dsi_revoke_worker_git_auth() { return 0; }
		lock_issue_for_worker() { printf 'lock\n' >>"$EVENTS"; return 0; }
		_dsi_launch_and_report() { printf 'launch\n' >>"$EVENTS"; return 0; }

		launched="claim,ceremony,worktree,auth,lock,launch"
		# GH#38124: the real sibling query returns linkage fields; a worker draft
		# blocks as a checkpoint only in the shape continuation can adopt.
		worker='[{"number":901,"isDraft":true,"title":"checkpoint for #123","body":"For #123","isCrossRepository":false,"headRefName":"feature/auto-20261113-000000-gh123","closingIssuesReferences":[],"labels":[{"name":"origin:worker"}]}]'
		protected='[{"number":902,"isDraft":true,"title":"GH#123: interactive wip","body":"","labels":[{"name":"origin:worker"},{"name":"hold-for-review"}]}]'
		seed='[{"number":903,"isDraft":true,"title":"seed for #123","body":"<!-- aidevops:seed-pr issue=123 -->","labels":[{"name":"seed-pr"}]}]'
		prose='[{"number":904,"isDraft":true,"title":"unrelated cleanup","body":"Context: see #123 discussion","labels":[{"name":"origin:worker"}]}]'
		dispatch=(cmd_dispatch 123 owner/repo)
		dryrun=(cmd_dispatch 123 owner/repo --dry-run)

		_pr_evidence_fixture_case "worker draft" fixture "$worker" 1 "" "WORKER_DRAFT_CHECKPOINT: draft PR #901" "${dispatch[@]}"
		grep -Fxq 'has-open-pr 123 owner/repo Fixture issue' "$FIX_PR_CALLS" || printf 'case=worker draft: shared interface not called with title\n'
		_pr_evidence_fixture_case "worker draft no-ceremony" fixture "$worker" 1 "" "Pulse checkpoint recovery" "${dispatch[@]}" --no-ceremony
		_pr_evidence_fixture_case "protected draft" fixture "$protected" 1 "" "Protected drafts" "${dispatch[@]}"
		_pr_evidence_fixture_case "lookup uncertain" lookup_fail "[]" 75 "" "PR_LOOKUP_RESULT=uncertain reason=timeout" "${dispatch[@]}"
		[[ -f "${AIDEVOPS_DSI_CHECKPOINT_DIR}/owner-repo-123.json" ]] || printf 'case=lookup uncertain: no recovery checkpoint\n'
		_pr_evidence_fixture_case "malformed response" malformed "[]" 75 "" "reason=response_validation_failed" "${dispatch[@]}"
		_pr_evidence_fixture_case "helper failure" helper_error "[]" 1 "" "PR evidence check failed (exit 2)" "${dispatch[@]}"
		_pr_evidence_fixture_case "evidence without detail" empty_evidence "[]" 1 "" "no detail returned" "${dispatch[@]}"
		_pr_evidence_fixture_case "late draft after claim" late "$worker" 1 "claim,release:pr_evidence_after_claim" "WORKER_DRAFT_CHECKPOINT" "${dispatch[@]}"
		[[ "$(wc -l <"$FIX_PR_CALLS")" -eq 2 ]] || printf 'case=late draft: expected exactly one bounded re-read\n'
		_pr_evidence_fixture_case "no PR evidence" fixture "[]" 0 "$launched" "" "${dispatch[@]}"
		[[ "$(wc -l <"$FIX_PR_CALLS")" -eq 2 ]] || printf 'case=no PR evidence: expected pre-claim and post-claim reads\n'
		_pr_evidence_fixture_case "seed draft exception" fixture "$seed" 0 "$launched" "" "${dispatch[@]}"
		_pr_evidence_fixture_case "bare prose mention" fixture "$prose" 0 "$launched" "" "${dispatch[@]}"
		_pr_evidence_fixture_case "signed resume keeps its binding" fixture "$worker" 0 "claim,ceremony,auth,lock,launch" "" cmd_resume 123 owner/repo
		[[ ! -s "$FIX_PR_CALLS" ]] || printf 'case=signed resume: fresh-worker PR guard must not apply\n'
		_pr_evidence_fixture_case "dry-run worker draft" fixture "$worker" 1 "" "PR evidence:  WOULD BLOCK — WORKER_DRAFT_CHECKPOINT" "${dryrun[@]}"
		_pr_evidence_fixture_case "dry-run protected draft" fixture "$protected" 1 "" "real dispatch would refuse on PR evidence" "${dryrun[@]}"
		_pr_evidence_fixture_case "dry-run uncertain" lookup_fail "[]" 75 "" "PR evidence:  UNCERTAIN" "${dryrun[@]}"
		_pr_evidence_fixture_case "dry-run helper failure" helper_error "[]" 1 "" "PR evidence:  ERROR (exit 2)" "${dryrun[@]}"
		_pr_evidence_fixture_case "dry-run clear" fixture "[]" 0 "" "Dry-run complete" "${dryrun[@]}"
		exit 0
	) || failures="${failures}subshell_failed "
	[[ -z "$failures" ]] || result=1
	rm -rf "$test_dir"
	print_result "manual dispatch refuses preserved worker/protected PR ownership before claims; fails closed on uncertainty" "$result" "$failures"
	return 0
}

# IMPORTANT: the helper script we source defines `main()` for its CLI entry.
# We renamed our runner to `_run_tests` to avoid shadowing the helper's main
# (which is itself sourced but guarded behind BASH_SOURCE check). Sourcing
# re-defines main() in this shell, so a test runner named main would simply
# silently replace the helper's main and may collide with future helpers.

_run_tests() {
	SET_ISSUE_STATUS_LOG=$(mktemp)
	SET_ORIGIN_LABEL_LOG=$(mktemp)
	trap 'rm -f "$SET_ISSUE_STATUS_LOG" "$SET_ORIGIN_LABEL_LOG"' EXIT

	test_ceremony_applies_default
	test_ceremony_skip_when_self_assigned
	test_ceremony_handles_empty_assignees
	test_ceremony_handles_empty_self_login
	test_ceremony_handles_set_issue_status_failure
	test_ceremony_failure_blocks_launch_and_releases_claim
	test_conversation_lock_failure_blocks_manual_launch
	test_no_ceremony_flag_parses_correctly
	test_model_override_guidance_is_provider_neutral
	test_load_issue_meta_accepts_lowercase_open
	test_load_issue_meta_blocks_lowercase_closed
	test_pr_target_guard_detects_pull_request
	test_pr_target_guard_allows_plain_issue
	test_pr_target_guard_fails_closed_on_api_error
	test_interactive_hold_guard_blocks_review_label_without_handoff
	test_interactive_hold_guard_blocks_origin_interactive_without_handoff
	test_interactive_hold_guard_allows_auto_dispatch_handoff
	test_interactive_hold_guard_allows_auto_dispatch_review_handoff
	test_maintainer_review_guard_blocks_manual_dispatch
	test_issue_author_guard_blocks_missing_label_bypass
	test_maintainer_permission_guard_blocks_manual_dispatch
	test_permission_history_guard_requires_current_grant
	test_fresh_runner_capability_before_manual_claim
	test_manual_dispatch_refuses_preserved_pr_ownership
	test_manual_resume_reuses_dispatch_lifecycle
	test_supervisor_dispatch_refuses_before_side_effects
	test_cmd_dispatch_blocks_needs_maintainer_review_before_dedup
	test_runner_login_transport_security
	test_dedup_receives_prefetched_issue_metadata
	test_transient_dedup_retries_are_bounded
	test_persistent_uncertainty_does_not_retry_and_checkpoints_dryrun
	test_unexpected_dedup_exit_remains_error
	test_manual_consensus_claim_outcomes
	test_review_followup_validator_uncertainty_blocks_manual_dispatch
	test_agent_flag_parses_with_default
	test_launch_worker_forwards_agent
	test_launch_worker_forwards_repo_contract
	test_launch_worker_forwards_github_login
	test_launch_worker_forwards_auto_merge_policy
	test_launch_worker_strips_inherited_oauth_pool_keys
	test_launch_worker_forwards_bounded_git_auth
	test_delegated_token_create_validate_and_slow_detach_contract
	test_askpass_rejects_changed_origin
	test_origin_identity_drift_prerequisite_and_repair
	test_create_worktree_uses_target_repo_path
	test_create_worktree_registers_dispatch_owner
	test_manual_lifetime_binding_and_managed_launch
	test_dispatch_base_ref_prefers_repo_configured_pr_base
	test_dispatch_base_ref_prefers_explicit_env_ref
	test_create_worktree_registration_fails_closed
	test_readiness_timeout_tracks_canary_budget
	test_readiness_accepts_worker_started_marker
	test_readiness_rejects_live_child_without_ready_signal
	test_readiness_rejects_ledger_without_worker_started
	test_launch_report_waits_before_success_message
	test_runtime_profile_helper_guard_blocks_skewed_helper
	test_readiness_rejects_post_marker_startup_crash_with_excerpt
	test_resolve_worker_pid_waits_for_live_launcher_and_rechecks_on_exit
	test_readiness_rechecks_dispatched_pid_when_launcher_exits_late
	test_prelaunch_reset_preserves_token_while_detached_worker_alive
	test_prelaunch_signal_trap_resets_and_disarms
	test_live_dispatch_detects_issue_repo
	test_guard_blocks_ledger_duplicate
	test_guard_blocks_live_worktree_duplicate
	test_status_reports_live_process_without_ledger
	test_status_rejects_dead_or_reused_ledger_pid
	test_status_accepts_live_identity_matched_ledger_pid
	test_status_handles_padded_ps_rows_and_unresolved_identity

	echo
	echo "======================================"
	echo "Tests run:    $TESTS_RUN"
	echo "Tests passed: $((TESTS_RUN - TESTS_FAILED))"
	echo "Tests failed: $TESTS_FAILED"
	echo "======================================"

	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

_run_tests "$@"
