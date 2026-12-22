#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../worktree-helper.sh"
ADD_HELPER="${SCRIPT_DIR}/../worktree-helper-add.sh"
REAL_GIT=$(command -v git)
ROOT=$(mktemp -d)
# macOS returns a temp path under the /var symlink. The helper resolves
# worktree paths to their physical form, and cleanup receipts are matched by
# path string, so the fixture must use the physical form throughout.
ROOT=$(cd "$ROOT" && pwd -P)
trap 'rm -rf "$ROOT"' EXIT

REMOTE="${ROOT}/remote.git"
CANONICAL="${ROOT}/canonical"
UPDATER="${ROOT}/updater"
WORKTREES="${ROOT}/worktrees"
HOME="${ROOT}/home"
export HOME AIDEVOPS_WORKTREE_BASE_DIR="$WORKTREES"
export AIDEVOPS_FULL_LOOP_CLEANUP_DIR="${ROOT}/cleanup-receipts"
# Never register fixture worktrees in the invoking session's lifecycle state.
unset AIDEVOPS_WORKSPACE_DIR AIDEVOPS_LIFECYCLE_STATE_DIR
unset AIDEVOPS_LIFECYCLE_RUNTIME_PID AIDEVOPS_LIFECYCLE_SESSION_ID
REGISTRY_DB="${HOME}/.aidevops/.agent-workspace/worktree-registry.db"

git init -q --bare "$REMOTE"
git clone -q "$REMOTE" "$CANONICAL"
git -C "$CANONICAL" switch -q -c main
git -C "$CANONICAL" config user.name Test
git -C "$CANONICAL" config user.email test@example.invalid
git -C "$CANONICAL" commit -q --allow-empty -m seed
git -C "$CANONICAL" push -q -u origin main
git -C "$CANONICAL" remote set-head origin main

git clone -q "$REMOTE" "$UPDATER"
git -C "$UPDATER" switch -q main
git -C "$UPDATER" config user.name Test
git -C "$UPDATER" config user.email test@example.invalid
printf 'remote tip\n' >"${UPDATER}/remote.txt"
git -C "$UPDATER" add remote.txt
git -C "$UPDATER" commit -q -m remote-tip
git -C "$UPDATER" push -q origin main
REMOTE_SHA=$(git -C "$UPDATER" rev-parse HEAD)

# Simulate a remote branch that has not been fetched into the canonical repo.
# The bootstrap worktree must not depend on the missing remote-tracking ref.
git -C "$CANONICAL" update-ref -d refs/remotes/origin/main
if git -C "$CANONICAL" show-ref --verify --quiet refs/remotes/origin/main; then
	printf 'FAIL origin/main still exists before bootstrap test\n'
	exit 1
fi

# Optional integration mode: prepend the repository Git shim after fixture
# setup so worktree creation exercises the canonical guard without blocking
# the fixture's intentional canonical branch/bootstrap mutations.
if [[ -n "${AIDEVOPS_TEST_GIT_SHIM:-}" ]]; then
	PATH="$(dirname "$AIDEVOPS_TEST_GIT_SHIM"):${PATH}"
	export PATH
fi

(cd "$CANONICAL" && "$HELPER" add test/fresh-base >/dev/null)
FRESH_PATH="${WORKTREES}/canonical-test-fresh-base"
[[ "$(git -C "$FRESH_PATH" rev-parse HEAD)" == "$REMOTE_SHA" ]] || {
	printf 'FAIL worktree did not start at freshly fetched origin/main\n'
	exit 1
}
printf 'PASS worktree starts at freshly fetched origin/main\n'
if [[ -n "${CODEX_THREAD_ID:-}" && -z "${OPENCODE_SESSION_ID:-}${CLAUDE_SESSION_ID:-}" ]]; then
	if [[ "$("$HELPER" registry verify-owner "$FRESH_PATH" "$CODEX_THREAD_ID")" != VERIFIED ]]; then
		printf 'FAIL Codex thread ownership did not verify after creation\n'
		exit 1
	fi
	if env CODEX_THREAD_ID=fixture-other "$HELPER" registry verify-owner "$FRESH_PATH" "$CODEX_THREAD_ID" >/dev/null 2>&1; then
		printf 'FAIL another Codex thread verified the owner\n'
		exit 1
	fi
	printf 'PASS created worktree verifies the Codex thread owner\n'
fi
if compgen -G "${WORKTREES}/.canonical-fetch-*" >/dev/null; then
	printf 'FAIL temporary fetch worktree was not removed\n'
	exit 1
fi
printf 'PASS canonical-guard bootstrap fetch worktree is removed\n'

# A background service can retain an obsolete SSH_ASKPASS path after the
# provider application is upgraded. The fresh-base fetch must retain its SSH
# first attempt, then use a process-scoped HTTPS rewrite with gh credentials
# rather than mutating the configured GitHub SSH remote.
GITHUB_AUTH_RETRY_LOG="${ROOT}/github-auth-retry.log"
if ! (
	cd "$CANONICAL" || exit 1
	SCRIPT_DIR="$(cd "$(dirname "$ADD_HELPER")" && pwd)"
	# shellcheck source=../worktree-helper-add.sh
	source "$ADD_HELPER"
	git() {
		local git_args="$*"
		case "$git_args" in
		*" remote get-url origin"*)
			printf '%s\n' 'git@github.com:example/repository.git'
			return 0
			;;
		*"credential.helper=!gh auth git-credential"*" fetch "*)
			printf '%s\n' "$git_args" >"$GITHUB_AUTH_RETRY_LOG"
			return 0
			;;
		*" fetch "*)
			printf '%s\n' 'ssh_askpass: exec(/missing/ssh-askpass): No such file or directory' >&2
			return 128
			;;
		esac
		"$REAL_GIT" "$@"
		return $?
	}
	gh() {
		return 0
	}
	_worktree_fetch_origin_branch "$CANONICAL" main
); then
	printf 'FAIL GitHub SSH askpass failure did not retry through gh HTTPS auth\n'
	exit 1
fi
if ! grep -qF 'credential.helper=!gh auth git-credential' "$GITHUB_AUTH_RETRY_LOG" ||
	! grep -qF 'url.https://github.com/.insteadOf=git@github.com:' "$GITHUB_AUTH_RETRY_LOG"; then
	printf 'FAIL GitHub SSH retry omitted the transient gh HTTPS configuration\n'
	exit 1
fi
printf 'PASS GitHub SSH askpass failure retries through transient gh HTTPS auth\n'

# GH#40016: a configured gh helper can disappear after Nix store GC. Only a
# GitHub HTTPS helper execution failure warrants one process-scoped retry.
HTTPS_FETCH_LOG="${ROOT}/https-fetch.log"
HTTPS_FETCH_STDERR="${ROOT}/https-fetch.stderr"
# Args: remote URL, initial error, retry exit code, gh auth status
https_helper_case() {
	local fixture_remote_url="$1"
	local message="$2"
	local retry_rc="$3"
	local auth_rc="$4"
	local case_rc=0
	: >"$HTTPS_FETCH_LOG"
	(
		SCRIPT_DIR="$(cd "$(dirname "$ADD_HELPER")" && pwd)"
		# shellcheck source=../worktree-helper-add.sh
		source "$ADD_HELPER"
		git() {
			local git_args="$*"
			case "$git_args" in
			*" remote get-url origin"*)
				printf '%s\n' "$fixture_remote_url"
				return 0
				;;
			*" fetch "*)
				printf '%s\n' "$git_args" >>"$HTTPS_FETCH_LOG"
				if [[ "$git_args" == *"-c credential.helper= -c credential.helper=!gh auth git-credential fetch"* ]]; then
					return "$retry_rc"
				fi
				printf '%s\n' "$message" >&2
				return 128
				;;
			esac
			return 99
		}
		gh() { return "$auth_rc"; }
		_worktree_fetch_origin_branch "$CANONICAL" main
	) 2>"$HTTPS_FETCH_STDERR" || case_rc=$?
	HTTPS_FETCH_ATTEMPTS=$(wc -l <"$HTTPS_FETCH_LOG" | tr -d ' ')
	return "$case_rc"
}
STALE_HELPER_ERROR='/nix/store/old-gh/bin/.gh-wrapped auth git-credential get: line 1: /nix/store/x/.gh-wrapped: No such file or directory'
if ! https_helper_case 'https://github.com/example/repository.git' "$STALE_HELPER_ERROR" 0 0 ||
	[[ "$HTTPS_FETCH_ATTEMPTS" != 2 ]] ||
	! grep -qF "$STALE_HELPER_ERROR" "$HTTPS_FETCH_STDERR" ||
	! grep -qF 'Repair the stale credential.helper configuration' "$HTTPS_FETCH_STDERR" ||
	grep -qF 'insteadOf' "$HTTPS_FETCH_LOG"; then
	printf 'FAIL missing HTTPS helper did not retry once with a diagnostic and no URL rewrite\n'
	exit 1
fi
if ! https_helper_case 'https://github.com/example/repository.git' 'credential helper old-gh not found' 0 0 ||
	[[ "$HTTPS_FETCH_ATTEMPTS" != 2 ]]; then
	printf 'FAIL generic missing credential helper did not retry\n'
	exit 1
fi
HTTPS_FAILURE_RC=0
https_helper_case 'https://github.com/example/repository.git' "$STALE_HELPER_ERROR" 42 0 || HTTPS_FAILURE_RC=$?
if [[ "$HTTPS_FAILURE_RC" != 42 || "$HTTPS_FETCH_ATTEMPTS" != 2 ]]; then
	printf 'FAIL HTTPS helper retry did not preserve failure status or retry bound\n'
	exit 1
fi
if https_helper_case 'https://github.com.example.invalid/repository.git' "$STALE_HELPER_ERROR" 0 0 ||
	[[ "$HTTPS_FETCH_ATTEMPTS" != 1 ]] ||
	https_helper_case 'https://github.com/example/repository.git' 'fatal: Authentication failed' 0 0 ||
	[[ "$HTTPS_FETCH_ATTEMPTS" != 1 ]] ||
	https_helper_case 'https://github.com/example/repository.git' "$STALE_HELPER_ERROR" 0 1 ||
	[[ "$HTTPS_FETCH_ATTEMPTS" != 1 ]]; then
	printf 'FAIL unrelated remote, authentication failure, or unavailable gh auth triggered a retry\n'
	exit 1
fi
printf 'PASS missing GitHub HTTPS helper retries once; unrelated failures remain closed\n'

# GH#38060: concurrent fetches of one remote-tracking ref make Git reject all
# but one ref update. That is not a stale base. The fetch is repeated a bounded
# number of times; any other failure is still returned after one attempt.
RACE_FETCH_LOG="${ROOT}/race-fetch.log"
# Args: $1 - fetches that fail before one succeeds, $2 - git error text
race_fetch_case() {
	local failures="$1"
	local message="$2"
	local case_rc=0
	: >"$RACE_FETCH_LOG"
	(
		cd "$CANONICAL" || exit 1
		SCRIPT_DIR="$(cd "$(dirname "$ADD_HELPER")" && pwd)"
		# shellcheck source=../worktree-helper-add.sh
		source "$ADD_HELPER"
		sleep() { return 0; }
		git() {
			local git_args="$*"
			local attempts=0
			case "$git_args" in
			*" fetch "*)
				printf 'fetch\n' >>"$RACE_FETCH_LOG"
				attempts=$(wc -l <"$RACE_FETCH_LOG" | tr -d ' ')
				[[ "$attempts" -le "$failures" ]] || return 0
				printf 'error: fetching ref refs/remotes/origin/main failed: %s\n' "$message" >&2
				return 1
				;;
			esac
			"$REAL_GIT" "$@"
			return $?
		}
		_worktree_fetch_origin_branch "$CANONICAL" main 2>/dev/null
	) || case_rc=$?
	RACE_FETCH_ATTEMPTS=$(wc -l <"$RACE_FETCH_LOG" | tr -d ' ')
	return "$case_rc"
}
if ! race_fetch_case 1 'incorrect old value provided' || [[ "$RACE_FETCH_ATTEMPTS" != 2 ]]; then
	printf 'FAIL lost ref-update race was not recovered by one repeat fetch: attempts=%s\n' "$RACE_FETCH_ATTEMPTS"
	exit 1
fi
if race_fetch_case 9 'incorrect old value provided' || [[ "$RACE_FETCH_ATTEMPTS" != 3 ]]; then
	printf 'FAIL persistent ref-update rejection was not bounded to two repeats: attempts=%s\n' "$RACE_FETCH_ATTEMPTS"
	exit 1
fi
if race_fetch_case 1 'unrelated transport failure' || [[ "$RACE_FETCH_ATTEMPTS" != 1 ]]; then
	printf 'FAIL unrelated fetch failure was retried as a ref-update race: attempts=%s\n' "$RACE_FETCH_ATTEMPTS"
	exit 1
fi
# GH#39663: Git 2.43 reports the same race as "is at X but expected Y".
if ! race_fetch_case 1 "cannot lock ref 'refs/remotes/origin/develop': is at a but expected b" || [[ "$RACE_FETCH_ATTEMPTS" != 2 ]]; then
	printf 'FAIL git 2.43 cannot-lock-ref race was not recovered by one repeat fetch: attempts=%s\n' "$RACE_FETCH_ATTEMPTS"
	exit 1
fi
if race_fetch_case 1 "cannot lock ref 'refs/remotes/origin/develop': Unable to create '/x/develop.lock': File exists." || [[ "$RACE_FETCH_ATTEMPTS" != 1 ]]; then
	printf 'FAIL stale-lock cannot-lock-ref failure was retried: attempts=%s\n' "$RACE_FETCH_ATTEMPTS"
	exit 1
fi
if race_fetch_case 1 "cannot lock ref 'refs/remotes/origin/develop': Unable to create '/x but expected y/develop.lock': File exists." || [[ "$RACE_FETCH_ATTEMPTS" != 1 ]]; then
	printf 'FAIL stale-lock with "but expected" in path was retried: attempts=%s\n' "$RACE_FETCH_ATTEMPTS"
	exit 1
fi
printf 'PASS lost ref-update race repeats the fetch at most twice; other failures are not retried\n'

# A registered sibling can exist while its index is unreadable. The fetch
# selector must skip that candidate and use the bootstrap path instead of
# allowing one unhealthy worktree to block all new worktree creation.
UNHEALTHY_FETCH_MARKER="${ROOT}/unhealthy-fetch-attempted"
UNHEALTHY_AUDIT_MARKER="${ROOT}/unhealthy-fetch-audit"
if ! (
	cd "$CANONICAL" || exit 1
	SCRIPT_DIR="$(cd "$(dirname "$ADD_HELPER")" && pwd)"
	# shellcheck source=../worktree-helper-add.sh
	source "$ADD_HELPER"
	log_worktree_removal_event() {
		printf '%s\n' "$*" >>"$UNHEALTHY_AUDIT_MARKER"
		return 0
	}
	git() {
		local first_arg="${1:-}"
		local second_arg="${2:-}"
		local third_arg="${3:-}"
		if [[ "$first_arg" == "-C" && "$third_arg" == "status" ]]; then
			return 128
		fi
		if [[ "$first_arg" == "-C" && "$second_arg" == "$FRESH_PATH" && "$third_arg" == "fetch" ]]; then
			: >"$UNHEALTHY_FETCH_MARKER"
			return 97
		fi
		"$REAL_GIT" "$@"
		return $?
	}
	_worktree_refresh_origin_branch main
); then
	printf 'FAIL unhealthy sibling prevented bootstrap fetch fallback\n'
	exit 1
fi
if [[ -e "$UNHEALTHY_FETCH_MARKER" ]]; then
	printf 'FAIL fetch was attempted through an unhealthy sibling worktree\n'
	exit 1
fi
if ! grep -q "unreadable-git-state.*operation=fresh-base-fetch.*target_branch=main" "$UNHEALTHY_AUDIT_MARKER"; then
	printf 'FAIL unhealthy sibling skip was not audited\n'
	exit 1
fi
printf 'PASS unhealthy sibling is skipped for bootstrap fetch fallback\n'

# GH#41503: a relocated private retirement tree is still registered with Git,
# but no fresh-base fetch (FETCH_HEAD, auto-gc) may run inside it. Only that
# tree is healthy here, so selecting it would be the only way to skip bootstrap.
PRIVATE_TREE="${WORKTREES}/.lifecycle-retire-test0001/tree"
PRIVATE_TOUCH_MARKER="${ROOT}/private-tree-touched"
mkdir -p "${PRIVATE_TREE%/tree}"
"$REAL_GIT" -C "$CANONICAL" worktree add -q -b test/private-retire "$PRIVATE_TREE" main
if ! (
	cd "$CANONICAL" || exit 1
	SCRIPT_DIR="$(cd "$(dirname "$ADD_HELPER")" && pwd)"
	# shellcheck source=../worktree-helper-add.sh
	source "$ADD_HELPER"
	log_worktree_removal_event() { return 0; }
	git() {
		local first_arg="${1:-}"
		local second_arg="${2:-}"
		local third_arg="${3:-}"
		if [[ "$first_arg" == "-C" && "$second_arg" == "$PRIVATE_TREE" ]]; then
			printf '%s\n' "$third_arg" >>"$PRIVATE_TOUCH_MARKER"
		elif [[ "$first_arg" == "-C" && "$third_arg" == "status" ]]; then
			return 128
		fi
		"$REAL_GIT" "$@"
		return $?
	}
	_worktree_refresh_origin_branch main
); then
	printf 'FAIL private retirement sibling prevented bootstrap fetch fallback\n'
	exit 1
fi
if [[ -e "$PRIVATE_TOUCH_MARKER" ]]; then
	printf 'FAIL fresh-base fetch ran git inside a private retirement tree: %s\n' "$(tr '\n' ' ' <"$PRIVATE_TOUCH_MARKER")"
	exit 1
fi
"$REAL_GIT" -C "$CANONICAL" worktree remove --force "$PRIVATE_TREE"
rmdir "${PRIVATE_TREE%/tree}"
printf 'PASS private retirement tree is never used for fresh-base fetch\n'

"$REAL_GIT" -C "$CANONICAL" remote set-url origin "${ROOT}/missing.git"
if (cd "$CANONICAL" && "$HELPER" add test/fetch-failure >/dev/null 2>&1); then
	printf 'FAIL worktree creation accepted an unrefreshable remote base\n'
	exit 1
fi
printf 'PASS worktree creation fails closed when origin/main cannot refresh\n'

PINNED_SHA=$(git -C "$CANONICAL" rev-parse main)
(cd "$CANONICAL" && "$HELPER" add test/pinned-base --base "$PINNED_SHA" >/dev/null)
PINNED_PATH="${WORKTREES}/canonical-test-pinned-base"
[[ "$(git -C "$PINNED_PATH" rev-parse HEAD)" == "$PINNED_SHA" ]] || {
	printf 'FAIL immutable explicit base was not preserved\n'
	exit 1
}
printf 'PASS immutable explicit base permits audited offline recovery\n'

# Recreating a manually retained branch at a path whose prior lifecycle is
# terminal must preserve the old receipt while superseding it as active truth.
# shellcheck source=../full-loop-cleanup-receipt.sh
source "${SCRIPT_DIR}/../full-loop-cleanup-receipt.sh"
RECREATED_BRANCH="test/recreated-cleaned-path"
RECREATED_PATH="${WORKTREES}/canonical-test-recreated-cleaned-path"
git -C "$CANONICAL" branch "$RECREATED_BRANCH" "$PINNED_SHA"
RECREATED_RECEIPT=$(full_loop_write_cleanup_deferred example/repository 777 \
	"$RECREATED_PATH" "$RECREATED_BRANCH" "$$" test-session not-requested)
full_loop_transition_cleanup_receipt "$RECREATED_RECEIPT" "$_FULL_LOOP_CLEANUP_CLEANED"
RECREATED_OUTPUT=$(
	cd "$CANONICAL" || exit 1
	AIDEVOPS_SKIP_AUTO_CLAIM=1 "$HELPER" add "$RECREATED_BRANCH" "$RECREATED_PATH" 2>&1
)
[[ -d "$RECREATED_PATH" ]] || {
	printf 'FAIL terminal receipt reconciliation removed the valid recreated worktree\n'
	exit 1
}
RECREATED_OWNER=$(sqlite3 -separator '|' "$REGISTRY_DB" \
	"SELECT owner_pid, owner_session, branch, task_id FROM worktree_owners WHERE branch = '${RECREATED_BRANCH}';")
IFS='|' read -r RECREATED_OWNER_PID RECREATED_OWNER_SESSION RECREATED_OWNER_BRANCH RECREATED_OWNER_TASK <<<"$RECREATED_OWNER"
if [[ ! "$RECREATED_OWNER_PID" =~ ^[0-9]+$ || "$RECREATED_OWNER_BRANCH" != "$RECREATED_BRANCH" ||
	-n "$RECREATED_OWNER_TASK" ]]; then
	printf 'FAIL recreated path lacks verified ownership registration: %s\n' "${RECREATED_OWNER:-<missing>}"
	exit 1
fi
jq -e --arg branch "$RECREATED_BRANCH" --arg head "$PINNED_SHA" \
	--argjson owner_pid "$RECREATED_OWNER_PID" --arg owner_session "$RECREATED_OWNER_SESSION" '
	.resource_cleanup_state == "CLEANED"
	and .receipt_disposition.state == "SUPERSEDED_BY_PATH_RECREATION"
	and .receipt_disposition.reason == "worktree-path-recreated"
	and .receipt_disposition.replacement_generation.branch == $branch
	and .receipt_disposition.replacement_generation.head == $head
	and .receipt_disposition.replacement_generation.owner.pid == $owner_pid
	and .receipt_disposition.replacement_generation.owner.session == $owner_session
' "$RECREATED_RECEIPT" >/dev/null || {
	printf 'FAIL recreated path did not preserve registered-generation receipt evidence\n'
	exit 1
}
if full_loop_cleanup_receipt_for_worktree "$RECREATED_PATH" >/dev/null 2>&1; then
	printf 'FAIL superseded terminal receipt remained selectable for the recreated path\n'
	exit 1
fi
if [[ "$RECREATED_OUTPUT" != *"AIDEVOPS_WORKTREE_LIFECYCLE_DISPOSITION=PATH_RECREATED_AFTER_CLEANUP"* ||
	"$RECREATED_OUTPUT" != *"prior_pr=777"* ]]; then
	printf 'FAIL recreated path omitted explicit lifecycle disposition: %s\n' "$RECREATED_OUTPUT"
	exit 1
fi
printf 'PASS recreated path supersedes terminal receipt with explicit lifecycle disposition\n'

REGISTRATION_FAILURE_BRANCH="test/recreated-registration-failure"
REGISTRATION_FAILURE_PATH="${WORKTREES}/canonical-test-recreated-registration-failure"
git -C "$CANONICAL" branch "$REGISTRATION_FAILURE_BRANCH" "$PINNED_SHA"
REGISTRATION_FAILURE_RECEIPT=$(full_loop_write_cleanup_deferred example/repository 779 \
	"$REGISTRATION_FAILURE_PATH" "$REGISTRATION_FAILURE_BRANCH" "$$" registration-failure-session not-requested)
full_loop_transition_cleanup_receipt "$REGISTRATION_FAILURE_RECEIPT" "$_FULL_LOOP_CLEANUP_CLEANED"
BROKEN_HOME="${ROOT}/broken-registry-home"
mkdir -p "${BROKEN_HOME}/.aidevops/.agent-workspace/worktree-registry.db"
REGISTRATION_FAILURE_OUTPUT=""
REGISTRATION_FAILURE_RC=0
REGISTRATION_FAILURE_OUTPUT=$(
	cd "$CANONICAL" || exit 1
	HOME="$BROKEN_HOME" AIDEVOPS_SKIP_AUTO_CLAIM=1 \
		"$HELPER" add "$REGISTRATION_FAILURE_BRANCH" "$REGISTRATION_FAILURE_PATH" 2>&1
) || REGISTRATION_FAILURE_RC=$?
if [[ "$REGISTRATION_FAILURE_RC" -eq 0 || -e "$REGISTRATION_FAILURE_PATH" ||
	"$REGISTRATION_FAILURE_OUTPUT" != *"WORKTREE_OWNERSHIP_ERROR_STAGE=lifecycle:begin-create"* ]]; then
	printf 'FAIL unavailable registry did not prevent worktree creation: rc=%s output=%s\n' \
		"$REGISTRATION_FAILURE_RC" "$REGISTRATION_FAILURE_OUTPUT"
	exit 1
fi
jq -e '
	.resource_cleanup_state == "CLEANED"
	and (.receipt_disposition == null)
' "$REGISTRATION_FAILURE_RECEIPT" >/dev/null || {
	printf 'FAIL registration failure superseded terminal receipt before ownership was durable\n'
	exit 1
}
[[ "$(full_loop_cleanup_receipt_for_worktree "$REGISTRATION_FAILURE_PATH")" == "$REGISTRATION_FAILURE_RECEIPT" ]] || {
	printf 'FAIL registration failure retired selectable terminal receipt evidence\n'
	exit 1
}
printf 'PASS unavailable registry prevents creation and preserves terminal receipt\n'

# GH#38685: a retired worker leaves an unsealed Pulse lifetime row for a path
# that no longer exists. Unprovable completion must fail with the named cause
# and remediation, not a bare ValueError; provable completion seals the stale
# generation into history and lets the replacement creation proceed.
# Args: $1 - path, $2 - lifetime record JSON
seed_stale_lifetime() {
	local seed_path="$1"
	local seed_record="$2"
	sqlite3 "$REGISTRY_DB" \
		"CREATE TABLE IF NOT EXISTS worktree_managed_lifetimes (path TEXT PRIMARY KEY, record TEXT NOT NULL);
		 INSERT INTO worktree_managed_lifetimes VALUES ('${seed_path}', '${seed_record}');"
	return 0
}
STALE_BRANCH="test/stale-lifetime-unproven"
STALE_PATH="${WORKTREES}/canonical-test-stale-lifetime-unproven"
git -C "$CANONICAL" branch "$STALE_BRANCH" "$PINNED_SHA"
# An invalid recorded boot identity can never be proven drained.
STALE_RECORD='{"schema":1,"manager":"pulse","generation":"'"$(printf 'a%.0s' {1..32})"'","state":"running","identity":{"path":"'"$STALE_PATH"'","source_inode":"1:2"},"launches":[{"unit":"aidevops-worker-gh38685","invocation":"'"$(printf 'b%.0s' {1..32})"'","boot_id":"unknown","cgroup":"/fixture"}],"created_at":1}'
seed_stale_lifetime "$STALE_PATH" "$STALE_RECORD"
STALE_RC=0
STALE_OUTPUT=$(
	cd "$CANONICAL" || exit 1
	AIDEVOPS_SKIP_AUTO_CLAIM=1 "$HELPER" add "$STALE_BRANCH" "$STALE_PATH" 2>&1
) || STALE_RC=$?
if [[ "$STALE_RC" -eq 0 || -e "$STALE_PATH" ||
	"$STALE_OUTPUT" != *"WORKTREE_OWNERSHIP_ERROR_STAGE=lifecycle:begin-create"* ||
	"$STALE_OUTPUT" != *"WORKTREE_OWNERSHIP_ERROR_REASON=stale-lifetime-record"* ||
	"$STALE_OUTPUT" != *"no sealed generation"* ||
	"$STALE_OUTPUT" != *"pass an explicit alternate path"* ]]; then
	printf 'FAIL unprovable stale lifetime record did not fail with cause and remediation: rc=%s output=%s\n' \
		"$STALE_RC" "$STALE_OUTPUT"
	exit 1
fi
[[ "$(sqlite3 "$REGISTRY_DB" "SELECT record FROM worktree_managed_lifetimes WHERE path = '${STALE_PATH}';")" == "$STALE_RECORD" ]] || {
	printf 'FAIL refused stale lifetime record was mutated or deleted\n'
	exit 1
}
printf 'PASS unprovable stale lifetime record fails with explicit cause and remediation\n'

RETIRED_BRANCH="test/stale-lifetime-retired"
RETIRED_PATH="${WORKTREES}/canonical-test-stale-lifetime-retired"
RETIRED_GENERATION=$(printf 'c%.0s' {1..32})
git -C "$CANONICAL" branch "$RETIRED_BRANCH" "$PINNED_SHA"
# A never-admitted generation is provably complete: sealing cancels admission.
seed_stale_lifetime "$RETIRED_PATH" '{"schema":1,"manager":"pulse","generation":"'"$RETIRED_GENERATION"'","state":"created","identity":{"path":"'"$RETIRED_PATH"'","source_inode":"1:3"},"launches":[],"created_at":1}'
RETIRED_RC=0
RETIRED_OUTPUT=$(
	cd "$CANONICAL" || exit 1
	AIDEVOPS_SKIP_AUTO_CLAIM=1 "$HELPER" add "$RETIRED_BRANCH" "$RETIRED_PATH" 2>&1
) || RETIRED_RC=$?
RETIRED_HISTORY=$(sqlite3 "$REGISTRY_DB" \
	"SELECT json_extract(record, '\$.state') || '|' || json_extract(record, '\$.admission_cancelled')
	 FROM worktree_lifetime_history WHERE path = '${RETIRED_PATH}' AND generation = '${RETIRED_GENERATION}';")
RETIRED_ACTIVE=$(sqlite3 "$REGISTRY_DB" \
	"SELECT COUNT(*) FROM worktree_managed_lifetimes WHERE path = '${RETIRED_PATH}'
	 AND json_extract(record, '\$.generation') = '${RETIRED_GENERATION}';")
if [[ "$RETIRED_RC" -ne 0 || ! -d "$RETIRED_PATH" || "$RETIRED_HISTORY" != "sealed|1" || "$RETIRED_ACTIVE" != 0 ]]; then
	printf 'FAIL provably retired stale lifetime record blocked creation: rc=%s history=%s active=%s output=%s\n' \
		"$RETIRED_RC" "$RETIRED_HISTORY" "$RETIRED_ACTIVE" "$RETIRED_OUTPUT"
	exit 1
fi
printf 'PASS provably retired stale lifetime record is sealed into history and creation proceeds\n'

# A sealed Pulse row is still refused while a live owner lease names the path:
# Pulse proofs never inspect owner leases, so begin-create must.
LEASED_BRANCH="test/stale-lifetime-leased"
LEASED_PATH="${WORKTREES}/canonical-test-stale-lifetime-leased"
LEASED_RECORD='{"schema":1,"manager":"pulse","generation":"'"$(printf 'd%.0s' {1..32})"'","state":"sealed","sealed_at":1,"admission_cancelled":true,"identity":{"path":"'"$LEASED_PATH"'","source_inode":"1:4"},"launches":[],"created_at":1}'
git -C "$CANONICAL" branch "$LEASED_BRANCH" "$PINNED_SHA"
sqlite3 "$REGISTRY_DB" "INSERT INTO worktree_owners (worktree_path, branch, owner_pid, owner_session, owner_batch, task_id, owner_comm, owner_process_start, owner_dead_seen_at)
	VALUES ('${LEASED_PATH}', '${LEASED_BRANCH}', $$, 'leased-session', '', '', 'bash', '', '');"
seed_stale_lifetime "$LEASED_PATH" "$LEASED_RECORD"
LEASED_RC=0
LEASED_OUTPUT=$(
	cd "$CANONICAL" || exit 1
	AIDEVOPS_SKIP_AUTO_CLAIM=1 "$HELPER" add "$LEASED_BRANCH" "$LEASED_PATH" 2>&1
) || LEASED_RC=$?
if [[ "$LEASED_RC" -eq 0 || -e "$LEASED_PATH" ||
	"$LEASED_OUTPUT" != *"WORKTREE_OWNERSHIP_ERROR_REASON=stale-lifetime-record"* ]] ||
	[[ "$(sqlite3 "$REGISTRY_DB" "SELECT record FROM worktree_managed_lifetimes WHERE path = '${LEASED_PATH}';")" != "$LEASED_RECORD" ]]; then
	printf 'FAIL live owner lease did not refuse replacement of a sealed Pulse record: rc=%s output=%s\n' \
		"$LEASED_RC" "$LEASED_OUTPUT"
	exit 1
fi
sqlite3 "$REGISTRY_DB" "DELETE FROM worktree_owners WHERE worktree_path = '${LEASED_PATH}';"
printf 'PASS live owner lease refuses replacement of a sealed Pulse record without mutating it\n'

ACTIVE_RECEIPT_BRANCH="test/recreated-active-path"
ACTIVE_RECEIPT_PATH="${WORKTREES}/canonical-test-recreated-active-path"
git -C "$CANONICAL" branch "$ACTIVE_RECEIPT_BRANCH" "$PINNED_SHA"
ACTIVE_RECEIPT=$(full_loop_write_cleanup_deferred example/repository 778 \
	"$ACTIVE_RECEIPT_PATH" "$ACTIVE_RECEIPT_BRANCH" "$$" active-session not-requested)
ACTIVE_OUTPUT=""
ACTIVE_RC=0
ACTIVE_OUTPUT=$(
	cd "$CANONICAL" || exit 1
	AIDEVOPS_SKIP_AUTO_CLAIM=1 "$HELPER" add "$ACTIVE_RECEIPT_BRANCH" "$ACTIVE_RECEIPT_PATH" 2>&1
) || ACTIVE_RC=$?
if [[ "$ACTIVE_RC" -eq 0 || -d "$ACTIVE_RECEIPT_PATH" ||
	"$ACTIVE_OUTPUT" != *"AIDEVOPS_WORKTREE_LIFECYCLE_DISPOSITION=RECONCILIATION_FAILED"* ||
	"$ACTIVE_OUTPUT" != *"Cleanup-receipt reconciliation refused: a receipt for"*"is not CLEANED"* ]]; then
	printf 'FAIL active cleanup receipt did not roll back path recreation: rc=%s output=%s\n' \
		"$ACTIVE_RC" "$ACTIVE_OUTPUT"
	exit 1
fi
jq -e '
	.resource_cleanup_state == "CLEANUP_DEFERRED"
	and (.receipt_disposition == null)
' "$ACTIVE_RECEIPT" >/dev/null || {
	printf 'FAIL active cleanup receipt was mutated during rejected path recreation\n'
	exit 1
}
printf 'PASS active cleanup receipt blocks and rolls back path recreation\n'
ACTIVE_OWNER_COUNT=$(sqlite3 "$REGISTRY_DB" \
	"SELECT COUNT(*) FROM worktree_owners WHERE branch = '${ACTIVE_RECEIPT_BRANCH}';")
[[ "$ACTIVE_OWNER_COUNT" == "0" ]] || {
	printf 'FAIL rejected path recreation retained a stale ownership registration\n'
	exit 1
}
printf 'PASS receipt reconciliation rollback retires ownership registration\n'

PINNED_OWNER=$(sqlite3 -separator '|' "$REGISTRY_DB" \
	"SELECT branch, task_id FROM worktree_owners WHERE branch = 'test/pinned-base';")
[[ "$PINNED_OWNER" == "test/pinned-base|" ]] || {
	printf 'FAIL worktree without --issue registered unexpected owner row %s\n' "${PINNED_OWNER:-<missing>}"
	exit 1
}
printf 'PASS worktree without --issue retains an empty registry task ID\n'

(cd "$CANONICAL" && AIDEVOPS_SKIP_AUTO_CLAIM=1 "$HELPER" add test/issue-task \
	--issue 123 --base "$PINNED_SHA" >/dev/null)
ISSUE_OWNER=$(sqlite3 -separator '|' "$REGISTRY_DB" \
	"SELECT branch, task_id FROM worktree_owners WHERE branch = 'test/issue-task';")
[[ "$ISSUE_OWNER" == "test/issue-task|123" ]] || {
	printf 'FAIL explicit --issue registered unexpected owner row %s\n' "${ISSUE_OWNER:-<missing>}"
	exit 1
}
printf 'PASS explicit --issue propagates into the registry task ID\n'

git -C "$CANONICAL" branch test/race-guard "$PINNED_SHA"
RACE_OUTPUT=""
RACE_RC=0
RACE_OUTPUT=$(
	cd "$CANONICAL" || exit 1
	SCRIPT_DIR="$(cd "$(dirname "$ADD_HELPER")" && pwd)"
	# shellcheck source=../worktree-helper-add.sh
	source "$ADD_HELPER"
	_ADD_FRESH_ON_COLLISION=1
	_ADD_COLLISION_EXPECTED_SHA="$REMOTE_SHA"
	_ADD_COLLISION_TARGET_SHA="$REMOTE_SHA"
	_ADD_COLLISION_AHEAD=0
	_ADD_COLLISION_BEHIND=1
	_cmd_add_assert_collision_ref_unchanged test/race-guard 2>&1
) || RACE_RC=$?
if [[ "$RACE_RC" -eq 1 && "$RACE_OUTPUT" == *"WORKTREE_COLLISION=branch_changed_during_creation"* ]]; then
	printf 'PASS collision ref changes are rejected at mutation time\n'
else
	printf 'FAIL collision ref change was not rejected: rc=%s output=%s\n' "$RACE_RC" "$RACE_OUTPUT"
	exit 1
fi

RACE_BRANCH=test/race-e2e
RACE_PATH="${WORKTREES}/canonical-test-race-e2e"
RACE_MUTATED_SHA=$(printf 'race mutation\n' | git -C "$CANONICAL" commit-tree \
	"$(git -C "$CANONICAL" rev-parse "${REMOTE_SHA}^{tree}")" -p "$REMOTE_SHA")
git -C "$CANONICAL" branch "$RACE_BRANCH" "$REMOTE_SHA"
RACE_OUTPUT=""
RACE_RC=0
RACE_OUTPUT=$(
	cd "$CANONICAL" || exit 1
	SCRIPT_DIR="$(cd "$(dirname "$ADD_HELPER")" && pwd)"
	# shellcheck source=../worktree-helper-add.sh
	source "$ADD_HELPER"
	RED=""
	NC=""
	BLUE=""
	GREEN=""
	YELLOW=""
	BOLD=""
	get_repo_root() {
		git rev-parse --show-toplevel 2>/dev/null
		return $?
	}
	aidevops_worktree_capacity_check() { return 0; }
	eval "$(declare -f _cmd_add_create_worktree | sed '1s/_cmd_add_create_worktree/_cmd_add_create_worktree_original/')"
	_cmd_add_create_worktree() {
		local branch="$1"
		local path="$2"
		local explicit_base="$3"
		git update-ref "refs/heads/${branch}" "$RACE_MUTATED_SHA" || return 1
		_cmd_add_create_worktree_original "$branch" "$path" "$explicit_base"
		return $?
	}
	AIDEVOPS_SKIP_AUTO_CLAIM=1 cmd_add "$RACE_BRANCH" "$RACE_PATH" \
		--issue 456 --base "$REMOTE_SHA" --fresh-on-collision 2>&1
) || RACE_RC=$?
RACE_BRANCH_AFTER=$(git -C "$CANONICAL" rev-parse "refs/heads/${RACE_BRANCH}")
if [[ "$RACE_RC" -eq 1 && "$RACE_BRANCH_AFTER" == "$RACE_MUTATED_SHA" && ! -d "$RACE_PATH" &&
	"$RACE_OUTPUT" == *"WORKTREE_COLLISION=branch_changed_during_creation"* ]]; then
	printf 'PASS post-creation race guard preserves ref and removes wrong-tip worktree\n'
else
	printf 'FAIL post-creation race guard: rc=%s branch=%s path=%s output=%s\n' \
		"$RACE_RC" "$RACE_BRANCH_AFTER" "$RACE_PATH" "$RACE_OUTPUT"
	exit 1
fi

exit 0
