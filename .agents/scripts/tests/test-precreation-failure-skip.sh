#!/usr/bin/env bash
# shellcheck disable=SC2218  # Functions defined via dynamic source
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-precreation-failure-skip.sh — t2981 / GH#21353 regression guard.
#
# Asserts that worktree pre-creation failures are observable:
#   1. _dlw_precreate_worktree returns 1 when path extraction fails
#   2. _dlw_precreate_worktree marks fresh worktree creation as non-reused
#   3. helper creation receives task identity and headless ownership context
#   4. _dlw_precreate_worktree marks existing issue worktree reuse
#   5. incomplete continuation snapshots fall through to an atomic claim
#   6. _dlw_check_worker_branch_orphan_loop skips fresh branches
#   7. _dlw_check_worker_branch_orphan_loop still checks reused branches
#   8. _dispatch_launch_worker skips dispatch (no setsid) when pre-creation fails
#   9. worktree_precreation_failed_count counter is incremented on failure
#  10. --dir argument no longer contains repo_path fallback
#
# Stub strategy: stub worktree-helper.sh, git, and dependent functions
# to isolate _dlw_precreate_worktree and _dispatch_launch_worker.

set -uo pipefail

# These mocked trees have no Git identity or lifecycle registry. Exercise the
# detached compatibility route; native managed creation has its own real fixture.
export AIDEVOPS_WORKER_BACKEND=detached

SCRIPT_DIR_TEST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="$(cd "${SCRIPT_DIR_TEST}/.." && pwd)" || exit 1

if [[ -t 1 ]]; then
	TEST_GREEN=$'\033[0;32m'
	TEST_RED=$'\033[0;31m'
	TEST_NC=$'\033[0m'
else
	TEST_GREEN="" TEST_RED="" TEST_NC=""
fi

TESTS_RUN=0
TESTS_FAILED=0

pass() {
	TESTS_RUN=$((TESTS_RUN + 1))
	printf '  %sPASS%s %s\n' "$TEST_GREEN" "$TEST_NC" "$1"
	return 0
}

fail() {
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf '  %sFAIL%s %s\n' "$TEST_RED" "$TEST_NC" "$1"
	if [[ -n "${2:-}" ]]; then
		printf '       %s\n' "$2"
	fi
	return 0
}

# =============================================================================
# Sandbox
# =============================================================================
TMP=$(mktemp -d -t t2981.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
# The managed-lifetime CLI requires canonical paths; macOS temp dirs sit
# behind the /var -> /private/var symlink (GH#35781).
TMP=$(cd "$TMP" && pwd -P)

# Sourced launch helpers reclaim Pulse scratch space. Never scan/reclaim the
# operator's real workspace (or recursively size it) from an offline fixture.
export AIDEVOPS_TEMP_DIR="${TMP}/agent-tmp"
mkdir -p "$AIDEVOPS_TEMP_DIR"

export LOGFILE="${TMP}/test-pulse.log"
# GH#41374: repeated-failure streaks stay in the fixture, never the operator's logs.
export AIDEVOPS_DISPATCH_PRECREATE_STREAK_DIR="${TMP}/precreate-streaks"
export SCRIPT_DIR="$TMP"
export PULSE_STATS_FILE="${TMP}/pulse-stats.json"
# Fake legacy trees must not read the operator's lifecycle registry/config.
export AIDEVOPS_LIFECYCLE_STATE_DIR="${TMP}/absent-lifecycle"
# These legacy fixtures have a readable registry with no managed enrollment.
export WORKTREE_REGISTRY_DB="${TMP}/registry.db"
python3 -c 'import sqlite3, sys; db = sqlite3.connect(sys.argv[1]); db.execute("CREATE TABLE worktree_owners (worktree_path TEXT PRIMARY KEY, task_id TEXT, owner_session TEXT)"); db.close()' "$WORKTREE_REGISTRY_DB"
# Python resolves the linked helper's real sibling modules. A partial module
# copy silently breaks imports whenever the helper gains another dependency.
ln -s "${SCRIPTS_DIR}/worktree-managed-lifetime.py" "${TMP}/worktree-managed-lifetime.py"

# Seed pulse-stats.json with minimal valid structure
printf '{"counters":{}}\n' >"$PULSE_STATS_FILE"

# Create a fake repo_path directory
FAKE_REPO="${TMP}/fake-repo"
mkdir -p "$FAKE_REPO"

# The pre-claim gate sources runner-capability-helper.sh from SCRIPT_DIR
# (GH#33404). Use the real helper so its fresh issue-state read stays covered.
cp "${SCRIPTS_DIR}/runner-capability-helper.sh" "${TMP}/runner-capability-helper.sh"
# Keep its bounded-read dependencies in the isolated helper tree (GH#42756).
cp "${SCRIPTS_DIR}/dispatch-preflight-read.sh" "${TMP}/dispatch-preflight-read.sh"
cp "${SCRIPTS_DIR}/dispatch-claim-runtime.sh" "${TMP}/dispatch-claim-runtime.sh"

# =============================================================================
# Stub: worktree-helper.sh that emits configurable output
# =============================================================================
STUB_WT_HELPER="${TMP}/worktree-helper.sh"
STUB_WT_ARGS_FILE="${TMP}/worktree-helper-args.txt"
STUB_WT_ENV_FILE="${TMP}/worktree-helper-env.txt"
export STUB_WT_ARGS_FILE STUB_WT_ENV_FILE
cat >"$STUB_WT_HELPER" <<'STUB_EOF'
#!/usr/bin/env bash
# Stub worktree-helper.sh — output depends on STUB_WT_MODE
printf '%s\n' "$*" >"${STUB_WT_ARGS_FILE:?}"
printf '%s|%s\n' "${AIDEVOPS_SESSION_ORIGIN:-}" "${AIDEVOPS_SKIP_AUTO_CLAIM:-}" >"${STUB_WT_ENV_FILE:?}"
case "${STUB_WT_MODE:-fail}" in
	fail)
		echo "Error: something went wrong, no path here"
		exit 1
		;;
	success)
		# Emit output with a parseable path. Tests intentionally use both
		# /Git/ and non-/Git/ paths to guard path-root assumptions.
		echo "Created worktree at ${STUB_WT_SUCCESS_PATH}"
		exit 0
		;;
esac
STUB_EOF
chmod +x "$STUB_WT_HELPER"

# =============================================================================
# Stub: git (for worktree list — returns empty by default)
# =============================================================================
git() {
	# For worktree list, return configured worktrees or nothing.
	if [[ "${1:-}" == "-C" && "${3:-}" == "worktree" && "${4:-}" == "list" ]]; then
		if [[ "${5:-}" == "--porcelain" && -n "${STUB_PORCELAIN_WORKTREE_PATH:-}" && -n "${STUB_PORCELAIN_WORKTREE_BRANCH:-}" ]]; then
			printf 'worktree %s\n' "$STUB_PORCELAIN_WORKTREE_PATH"
			printf 'HEAD abcdef0123456789\n'
			printf 'branch refs/heads/%s\n' "$STUB_PORCELAIN_WORKTREE_BRANCH"
			return 0
		fi
		# GH#36132: reuse selection reads porcelain; render "<path> <sha> [<branch>]".
		if [[ "${5:-}" == "--porcelain" && -n "${STUB_EXISTING_WORKTREE_LINE:-}" ]]; then
			local _stub_path="${STUB_EXISTING_WORKTREE_LINE%% *}" _stub_branch="${STUB_EXISTING_WORKTREE_LINE##*[}"
			printf 'worktree %s\nHEAD abcdef\nbranch refs/heads/%s\n\n' "$_stub_path" "${_stub_branch%]}"
			return 0
		fi
		if [[ -n "${STUB_EXISTING_WORKTREE_LINE:-}" ]]; then
			printf '%s\n' "$STUB_EXISTING_WORKTREE_LINE"
		fi
		return 0
	fi
	# For symbolic-ref, return main
	if [[ "${1:-}" == "-C" && "${3:-}" == "symbolic-ref" ]]; then
		echo "refs/remotes/origin/main"
		return 0
	fi
	# Fallback: bypass the policy shim for disposable repositories under $TMP.
	command -p git "$@"
	return $?
}
export -f git

# =============================================================================
# Stub dependent functions that _dlw_precreate_worktree calls
# =============================================================================
_dlw_restore_worktree_deps() { return 0; }
REGISTERED_WORKTREE_ARGS=""

# =============================================================================
# Source pulse-stats-helper.sh for pulse_stats_increment
# =============================================================================
# shellcheck source=../pulse-stats-helper.sh
source "${SCRIPTS_DIR}/pulse-stats-helper.sh"

# Disable errexit — sourced modules may set -e; we check return codes explicitly
set +e

# =============================================================================
# Source the module under test
# =============================================================================
# Unset the load guard so we can source it.
unset _PULSE_DISPATCH_WORKER_LAUNCH_LOADED

# Stub functions that the module depends on but we don't test here
lock_issue_for_worker() { return 0; }
_dlw_assign_and_label() { return 0; }
_dlw_setup_worker_log() { echo "${TMP}/worker.log"; return 0; }
_dlw_resolve_tier_and_model() {
	_DLW_DISPATCH_TIER="standard"
	_DLW_DISPATCH_MODEL_TIER="standard"
	_DLW_SELECTED_MODEL=""
	return 0
}
_dlw_prewarm_opencode_db() { _DLW_PREWARM_DIR=""; return 0; }
_dlw_exec_detached() {
	# Record that setsid would have been called
	echo "SETSID_CALLED" >>"${TMP}/setsid-calls.txt"
	printf '%s\n' "$@" >"${TMP}/launch-args.txt"
	echo "12345"  # fake PID
	return 0
}
_dlw_post_launch_hooks() { return 0; }
HEADLESS_RUNTIME_HELPER="${TMP}/fake-headless-runtime"

# shellcheck source=../pulse-dispatch-worker-launch.sh
source "${SCRIPTS_DIR}/pulse-dispatch-worker-launch.sh"

# Restore SCRIPT_DIR to point to our stub directory (sourced modules may
# overwrite it). _dlw_precreate_worktree uses SCRIPT_DIR to find
# worktree-helper.sh.
SCRIPT_DIR="$TMP"

# Re-stub register_worktree after sourcing; shared helper libraries may define
# the real registry function, but this test only needs to assert transferable
# ownership metadata passed by _dlw_precreate_worktree.
register_worktree() {
	local wt_path="$1"
	local branch="$2"
	shift 2
	local task="" session="" owner_pid=""
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--task)
			task="${2:-}"
			shift 2
			;;
		--session)
			session="${2:-}"
			shift 2
			;;
		--owner-pid)
			owner_pid="${2:-}"
			shift 2
			;;
		*) shift ;;
		esac
	done
	REGISTERED_WORKTREE_ARGS="${wt_path}|${branch}|${task}|${session}|${owner_pid}"
	return 0
}
STUB_OWNER_INFO=""
STUB_OWNER_READ_RC=0
check_worktree_owner_snapshot() {
	local wt_path="$1"
	[[ "$STUB_OWNER_READ_RC" -eq 0 ]] || return "$STUB_OWNER_READ_RC"
	[[ -n "$wt_path" && -n "$STUB_OWNER_INFO" ]] || return 1
	printf '%s\n' "$STUB_OWNER_INFO"
	return 0
}
CLAIMED_WORKTREE_ARGS=""
STUB_CLAIM_WORKTREE_RC=0
claim_worktree_ownership() {
	local wt_path="$1"
	local branch="$2"
	shift 2
	local task="" session="" owner_pid=""
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--task)
			task="${2:-}"
			shift 2
			;;
		--session)
			session="${2:-}"
			shift 2
			;;
		--owner-pid)
			owner_pid="${2:-}"
			shift 2
			;;
		*) shift ;;
		esac
	done
	CLAIMED_WORKTREE_ARGS="${wt_path}|${branch}|${task}|${session}|${owner_pid}"
	[[ "$STUB_CLAIM_WORKTREE_RC" -eq 0 ]] || return 1
	return 0
}

# Re-stub launch-orchestrator dependencies after sourcing; the module defines
# real implementations when loaded, but this test isolates precreation failure.
_ds_now_ns() { printf '0\n'; return 0; }
_ds_stage_start() { return 0; }
_ds_record() { return 0; }
_dlw_resolve_tier_and_model() {
	_DLW_DISPATCH_TIER="standard"
	_DLW_DISPATCH_MODEL_TIER="standard"
	_DLW_SELECTED_MODEL=""
	return 0
}
_dlw_canary_preflight() { return 0; }
_dlw_prebootstrap_gates() { return 0; }
_dlw_assign_and_label() { return 0; }
_dlw_prepare_opencode_db() { _DLW_PREWARM_DIR=""; return 0; }
_dlw_min_worker_floor_active() { return 1; }
_dlw_bundle_agent_name() { return 1; }
_worker_attempt_start_marker() { printf '123\n'; return 0; }
_dlw_exec_detached() {
	[[ -z "${ORCHESTRATOR_CALLS_FILE:-}" ]] || printf 'spawn\n' >>"$ORCHESTRATOR_CALLS_FILE"
	echo "SETSID_CALLED" >>"${TMP}/setsid-calls.txt"
	printf '%s\n' "$@" >"${TMP}/launch-args.txt"
	echo "12345"
	return 0
}
STUB_REFRESH_STATE="OPEN"

gh() {
	# The final assignment fence requests the scalar REST state, not the object.
	if [[ "${1:-}" == "api" && "${2:-}" == repos/owner/repo/issues/* && "${4:-}" == '.state' ]]; then
		printf '%s\n' "$STUB_REFRESH_STATE" | tr '[:upper:]' '[:lower:]'
		return 0
	fi
	# The fresh runner-capability gate projects the REST issue object.
	if [[ "${1:-}" == "api" && "${2:-}" == repos/owner/repo/issues/* && "${4:-}" == '{number, state, body, labels}' ]]; then
		local issue_ref="${2##*/}" state_lower=""
		state_lower=$(printf '%s' "$STUB_REFRESH_STATE" | tr '[:upper:]' '[:lower:]')
		printf '{"number":%s,"state":"%s","body":"","labels":[]}\n' "$issue_ref" "$state_lower"
		return 0
	fi
	# The pre-claim refresh reads the REST issue object, not a scalar state.
	if [[ "${1:-}" == "api" && "${2:-}" == repos/owner/repo/issues/* ]]; then
		printf '{"state":"%s","body":""}\n' "$STUB_REFRESH_STATE"
		return 0
	fi

	return 0
}
CLAIM_LOCK_CALLS_FILE="${TMP}/claim-lock-calls.txt"
_dedup_layer7_claim_lock() {
	printf '%s\n' "${1:-}" >>"$CLAIM_LOCK_CALLS_FILE"
	return "${STUB_CLAIM_LOCK_RC:-1}"
}

printf '\n%s\n' "=== t2981: worktree pre-creation failure observability ==="

# Stub dispatch-dedup-helper.sh used by _dlw_check_worker_branch_orphan_loop.
STUB_DEDUP_HELPER="${TMP}/dispatch-dedup-helper.sh"
cat >"$STUB_DEDUP_HELPER" <<'STUB_DEDUP_EOF'
#!/usr/bin/env bash
printf '%s\n' "${1:-}" >>"${STUB_DEDUP_CALLS_FILE:?}"
printf 'orphan-loop-detected\n'
exit 0
STUB_DEDUP_EOF
chmod +x "$STUB_DEDUP_HELPER"
export STUB_DEDUP_CALLS_FILE="${TMP}/dedup-helper-calls.txt"

# =============================================================================
# Test 1: _dlw_precreate_worktree returns 1 when path extraction fails
# =============================================================================
export STUB_WT_MODE="fail"
: >"$LOGFILE"
_dlw_precreate_worktree "99999" "$FAKE_REPO"
rc=$?
if [[ $rc -eq 1 ]]; then
	pass "precreate returns 1 on path-extraction failure"
else
	fail "precreate returns 1 on path-extraction failure" "got rc=$rc, expected 1"
fi

# Verify the warning message was logged
if grep -q "pre-creation failed for #99999" "$LOGFILE" 2>/dev/null; then
	pass "failure log message includes issue number"
else
	fail "failure log message includes issue number" "LOGFILE: $(cat "$LOGFILE")"
fi

# Verify _DLW_WORKTREE_PATH is empty on failure
if [[ -z "$_DLW_WORKTREE_PATH" ]]; then
	pass "worktree path is empty on failure"
else
	fail "worktree path is empty on failure" "got: $_DLW_WORKTREE_PATH"
fi

# =============================================================================
# Test 2: _dlw_precreate_worktree returns 0 when creation succeeds
# =============================================================================
export STUB_WT_MODE="success"
STUB_WT_SUCCESS_PATH="${TMP}/projects/fake-repo-feature"
export STUB_WT_SUCCESS_PATH
mkdir -p "$STUB_WT_SUCCESS_PATH"
: >"$LOGFILE"
REGISTERED_WORKTREE_ARGS=""
CLAIMED_WORKTREE_ARGS=""
_dlw_precreate_worktree "88888" "$FAKE_REPO"
rc=$?
if [[ $rc -eq 0 ]]; then
	pass "precreate returns 0 on success"
else
	fail "precreate returns 0 on success" "got rc=$rc, expected 0"
fi

if [[ "$_DLW_WORKTREE_PATH" == "$STUB_WT_SUCCESS_PATH" ]]; then
	pass "worktree path is set on success"
else
	fail "worktree path is set on success" "got: '$_DLW_WORKTREE_PATH', expected: '$STUB_WT_SUCCESS_PATH'"
fi

if [[ "${_DLW_WORKTREE_REUSED:-unset}" == "0" ]]; then
	pass "freshly-created worktree is marked non-reused"
else
	fail "freshly-created worktree is marked non-reused" "got: '${_DLW_WORKTREE_REUSED:-unset}', expected: '0'"
fi

if [[ "$REGISTERED_WORKTREE_ARGS" == "${STUB_WT_SUCCESS_PATH}|${_DLW_WORKTREE_BRANCH}|88888|dispatch-precreate-88888|$$" ]]; then
	pass "fresh precreated worktree is registered as transferable"
else
	fail "fresh precreated worktree is registered as transferable" "got: '$REGISTERED_WORKTREE_ARGS'"
fi

if [[ -z "$CLAIMED_WORKTREE_ARGS" ]]; then
	pass "fresh precreated worktree does not use the reuse claim path"
else
	fail "fresh precreated worktree does not use the reuse claim path" "got: '$CLAIMED_WORKTREE_ARGS'"
fi

if [[ "$(<"$STUB_WT_ARGS_FILE")" == *"--issue 88888"* &&
	"$(<"$STUB_WT_ENV_FILE")" == "worker|1" ]]; then
	pass "fresh precreation makes the helper's first ownership write task-complete and headless"
else
	fail "fresh precreation makes the helper's first ownership write task-complete and headless" \
		"args='$(<"$STUB_WT_ARGS_FILE")' env='$(<"$STUB_WT_ENV_FILE")'"
fi

# =============================================================================
# Test 2b: _dlw_precreate_worktree prefers git porcelain path resolution
# =============================================================================
export STUB_WT_MODE="success"
STUB_WT_SUCCESS_PATH="${TMP}/helper-output-should-not-win"
STUB_PORCELAIN_WORKTREE_PATH="${TMP}/projects/fake-repo-porcelain"
STUB_PORCELAIN_WORKTREE_BRANCH="feature/auto-$(date +%Y%m%d-%H%M%S)-gh77777"
export STUB_WT_SUCCESS_PATH STUB_PORCELAIN_WORKTREE_PATH STUB_PORCELAIN_WORKTREE_BRANCH
mkdir -p "$STUB_WT_SUCCESS_PATH" "$STUB_PORCELAIN_WORKTREE_PATH"
: >"$LOGFILE"
_dlw_precreate_worktree "77777" "$FAKE_REPO"
rc=$?
unset STUB_PORCELAIN_WORKTREE_PATH STUB_PORCELAIN_WORKTREE_BRANCH

if [[ $rc -eq 0 && "$_DLW_WORKTREE_PATH" == "${TMP}/projects/fake-repo-porcelain" ]]; then
	pass "precreate resolves non-/Git/ path from git porcelain"
else
	fail "precreate resolves non-/Git/ path from git porcelain" "rc=$rc path='$_DLW_WORKTREE_PATH'"
fi

# =============================================================================
# Test 2c: rejected managed enrollment must not register ownership (GH#35828)
# =============================================================================
# Real creation/enrollment and registry in a disposable repository; only the
# post-enrollment classification is fault-injected. Keep detached stubs outside.
if (
	unset -f git register_worktree
	export HOME="$TMP/managed-home" WORKTREE_REGISTRY_DIR="$TMP/managed-registry"
	export WORKTREE_REGISTRY_DB="$WORKTREE_REGISTRY_DIR/registry.db"
	export AIDEVOPS_WORKTREE_BASE_DIR="$TMP/managed-worktrees"
	export AIDEVOPS_WORKTREE_TRASH_ROOT="$TMP/managed-recovery"
	export AIDEVOPS_CLEANUP_LOG="$TMP/managed-cleanup.log"
	export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.invalid
	export GIT_COMMITTER_NAME=Fixture GIT_COMMITTER_EMAIL=fixture@example.invalid
	# GH#36142: enrollment initializes lifecycle state under the temp HOME, so
	# its parent must exist; never inherit the host's lifecycle state location.
	unset AIDEVOPS_LIFECYCLE_STATE_DIR AIDEVOPS_WORKSPACE_DIR
	mkdir -p "$HOME/.aidevops/.agent-workspace" "$WORKTREE_REGISTRY_DIR" "$AIDEVOPS_WORKTREE_BASE_DIR"
	MANAGED_REPO="$TMP/managed-repo"
	command -p git init -q "$MANAGED_REPO" || exit 1
	command -p git -C "$MANAGED_REPO" commit -q --allow-empty -m fixture || exit 1
	_DLW_SEED_OID=$(command -p git -C "$MANAGED_REPO" rev-parse HEAD)
	unset _SHARED_WORKTREE_REGISTRY_LOADED
	# shellcheck source=../shared-worktree-registry.sh
	source "$SCRIPTS_DIR/shared-worktree-registry.sh"
	_init_registry_db || exit 1
	SCRIPT_DIR="$SCRIPTS_DIR"
	repo_slug="owner/repo"
	sqlite3 "$WORKTREE_REGISTRY_DB" "INSERT INTO worktree_owners (worktree_path, task_id, owner_session) VALUES ('$MANAGED_REPO', 'existing', 'existing');" || exit 1
	existing_row=$(sqlite3 "$WORKTREE_REGISTRY_DB" 'SELECT * FROM worktree_owners;')
	_dlw_select_issue_worktree() { return 1; }
	_dlw_managed_creation_env() {
		_DLW_MANAGED_CREATE_MODE="managed"
		_DLW_MANAGED_CREATE_ENV=(AIDEVOPS_WORKTREE_MANAGER=pulse-cgroup-v1
			"AIDEVOPS_LAUNCH_TASK=$_DLW_LAUNCH_TASK" "AIDEVOPS_LAUNCH_REPO=$repo_slug")
		return 0
	}
	_dlw_classify_reuse_candidate() {
		local wt_path="$1"
		local task="$2" repo="$3" generation=""
		# Prove the real helper registered AND enrolled before injecting refusal.
		generation=$(python3 "$SCRIPTS_DIR/worktree-managed-lifetime.py" match "$wt_path" "$task" "$repo") || return 1
		[[ -n "$(sqlite3 "$WORKTREE_REGISTRY_DB" "SELECT owner_session FROM worktree_owners WHERE worktree_path='$wt_path';")" ]] || return 1
		if [[ "$STUB_MANAGED_CLASS" == replacement ]]; then
			register_worktree "$wt_path" "$_DLW_WORKTREE_BRANCH" --task other --session replacement --owner-pid "$$" || return 1
			printf 'other-task\n'
			return 0
		fi
		[[ "$STUB_MANAGED_CLASS" != "unavailable" ]] || return 1
		if [[ "$STUB_MANAGED_CLASS" == managed ]]; then
			printf 'managed %s\n' "${generation%% *}"
		else
			printf '%s\n' "$STUB_MANAGED_CLASS"
		fi
		return 0
	}
	managed_issue=358280
	for STUB_MANAGED_CLASS in legacy other-task unavailable; do
		managed_issue=$((managed_issue + 1))
		_dlw_precreate_worktree "$managed_issue" "$MANAGED_REPO"
		rc=$?
		rows=$(sqlite3 "$WORKTREE_REGISTRY_DB" "SELECT count(*) FROM worktree_owners WHERE worktree_path='$_DLW_WORKTREE_PATH';")
		if [[ "$rc" -ne 1 || "$rows" != 0 || "$_DLW_MANAGED_WORKTREE" -ne 0 || ! -d "$_DLW_WORKTREE_PATH" ]]; then
			printf 'Rejected class %s: rc=%s ownership rows=%s\n' "$STUB_MANAGED_CLASS" "$rc" "$rows"
			exit 1
		fi
	done
	STUB_MANAGED_CLASS=replacement
	_dlw_precreate_worktree 358284 "$MANAGED_REPO"
	[[ "$?" -eq 1 ]] || exit 1
	[[ "$(sqlite3 "$WORKTREE_REGISTRY_DB" "SELECT task_id || '|' || owner_session FROM worktree_owners WHERE worktree_path='$_DLW_WORKTREE_PATH';")" == 'other|replacement' ]] || exit 1
	[[ "$(sqlite3 "$WORKTREE_REGISTRY_DB" "SELECT * FROM worktree_owners WHERE worktree_path='$MANAGED_REPO';")" == "$existing_row" ]] || exit 1
	STUB_MANAGED_CLASS=managed
	_dlw_precreate_worktree 358285 "$MANAGED_REPO" || exit 1
	[[ "$_DLW_MANAGED_WORKTREE" -eq 1 && -n "$_DLW_WORKTREE_GENERATION" ]] || exit 1
	matched_generation=$(python3 "$SCRIPTS_DIR/worktree-managed-lifetime.py" match "$_DLW_WORKTREE_PATH" 358285 "$repo_slug") || exit 1
	[[ "$_DLW_WORKTREE_GENERATION" == "${matched_generation%% *}" ]] || exit 1
	[[ "$(sqlite3 "$WORKTREE_REGISTRY_DB" "SELECT task_id || '|' || owner_session FROM worktree_owners WHERE worktree_path='$_DLW_WORKTREE_PATH';")" == '358285|dispatch-precreate-358285' ]] || exit 1
); then
	pass "real managed precreation compensates rejected ownership and preserves existing owners"
else
	fail "real managed precreation compensates rejected ownership and preserves existing owners"
fi

# =============================================================================
# Test 3: _dlw_precreate_worktree marks existing issue worktree reuse
# =============================================================================
export STUB_WT_MODE="fail"
STUB_EXISTING_PATH="${TMP}/Git/fake-repo-existing"
STUB_EXISTING_BRANCH="feature/auto-20260502-000000-gh66666"
mkdir -p "$STUB_EXISTING_PATH"
export STUB_EXISTING_WORKTREE_LINE="${STUB_EXISTING_PATH} abcdef [${STUB_EXISTING_BRANCH}]"
: >"$LOGFILE"
REGISTERED_WORKTREE_ARGS=""
CLAIMED_WORKTREE_ARGS=""
STUB_OWNER_INFO="12345|generation-7|batch-7|66666|2026-07-18T00:00:00Z|process-start-1"
_dlw_precreate_worktree "66666" "$FAKE_REPO"
rc=$?
unset STUB_EXISTING_WORKTREE_LINE

if [[ $rc -eq 0 && "$_DLW_WORKTREE_PATH" == "$STUB_EXISTING_PATH" && "$_DLW_WORKTREE_BRANCH" == "$STUB_EXISTING_BRANCH" ]]; then
	pass "existing issue worktree is reused"
else
	fail "existing issue worktree is reused" "rc=$rc path='$_DLW_WORKTREE_PATH' branch='$_DLW_WORKTREE_BRANCH'"
fi

if [[ "${_DLW_WORKTREE_REUSED:-unset}" == "1" ]]; then
	pass "reused worktree is marked reused"
else
	fail "reused worktree is marked reused" "got: '${_DLW_WORKTREE_REUSED:-unset}', expected: '1'"
fi

if [[ -z "$REGISTERED_WORKTREE_ARGS" ]]; then
	pass "reused worktree does not replace its live registry owner"
else
	fail "reused worktree does not replace its live registry owner" "got registration: '$REGISTERED_WORKTREE_ARGS'"
fi

if [[ -z "$CLAIMED_WORKTREE_ARGS" ]]; then
	pass "reused worktree with a captured owner does not use the unowned claim path"
else
	fail "reused worktree with a captured owner does not use the unowned claim path" "got: '$CLAIMED_WORKTREE_ARGS'"
fi

if [[ "${_DLW_WORKTREE_TRANSFER_MODE:-}" == "continuation" &&
	"${_DLW_WORKTREE_EXPECTED_OWNER_PID:-}" == "12345" &&
	"${_DLW_WORKTREE_EXPECTED_OWNER_SESSION:-}" == "generation-7" &&
	"${_DLW_WORKTREE_EXPECTED_OWNER_BATCH:-}" == "batch-7" &&
	"${_DLW_WORKTREE_EXPECTED_OWNER_TASK:-}" == "66666" &&
	"${_DLW_WORKTREE_EXPECTED_OWNER_CREATED_AT:-}" == "2026-07-18T00:00:00Z" &&
	"${_DLW_WORKTREE_EXPECTED_OWNER_PROCESS_START:-}" == "process-start-1" ]]; then
	pass "reused worktree captures exact continuation owner identity"
else
	fail "reused worktree captures exact continuation owner identity" \
		"mode=${_DLW_WORKTREE_TRANSFER_MODE:-unset} pid=${_DLW_WORKTREE_EXPECTED_OWNER_PID:-unset} session=${_DLW_WORKTREE_EXPECTED_OWNER_SESSION:-unset} task=${_DLW_WORKTREE_EXPECTED_OWNER_TASK:-unset}"
fi
STUB_OWNER_INFO=""

if grep -Fq "Preserving reused worktree until its expected continuation owner transfers" "$LOGFILE"; then
	pass "dispatch does not mutate a reused worktree before owner transfer"
else
	fail "dispatch does not mutate a reused worktree before owner transfer" "missing preservation log"
fi

# =============================================================================
# Test 3b: an incomplete owner snapshot falls through to an atomic claim
# =============================================================================
export STUB_EXISTING_WORKTREE_LINE="${STUB_EXISTING_PATH} abcdef [${STUB_EXISTING_BRANCH}]"
REGISTERED_WORKTREE_ARGS=""
CLAIMED_WORKTREE_ARGS=""
STUB_OWNER_INFO="12345|generation-7|batch-7||2026-07-18T00:00:00Z|process-start-1"
STUB_CLAIM_WORKTREE_RC=0
: >"$LOGFILE"
_dlw_precreate_worktree "66666" "$FAKE_REPO"
rc=$?
expected_claim="${STUB_EXISTING_PATH}|${STUB_EXISTING_BRANCH}|66666|dispatch-precreate-66666|$$"
if [[ "$rc" -eq 0 && "$CLAIMED_WORKTREE_ARGS" == "$expected_claim" &&
	-z "${_DLW_WORKTREE_TRANSFER_MODE:-}" ]] &&
	grep -Fq "Rejected incomplete or mismatched registry owner for #66666" "$LOGFILE"; then
	pass "incomplete continuation owner is never exported and uses the atomic repair path"
else
	fail "incomplete continuation owner is never exported and uses the atomic repair path" \
		"rc=$rc mode='${_DLW_WORKTREE_TRANSFER_MODE:-}' claim='$CLAIMED_WORKTREE_ARGS'"
fi
STUB_OWNER_INFO=""
unset STUB_EXISTING_WORKTREE_LINE

# =============================================================================
# Test 3c: an empty continuation batch remains an exact transferable snapshot
# =============================================================================
export STUB_EXISTING_WORKTREE_LINE="${STUB_EXISTING_PATH} abcdef [${STUB_EXISTING_BRANCH}]"
REGISTERED_WORKTREE_ARGS=""
CLAIMED_WORKTREE_ARGS=""
STUB_OWNER_INFO="12345|generation-7||66666|2026-07-18T00:00:00Z|process-start-1"
STUB_CLAIM_WORKTREE_RC=0
: >"$LOGFILE"
_dlw_precreate_worktree "66666" "$FAKE_REPO"
rc=$?
if [[ "$rc" -eq 0 && -z "$CLAIMED_WORKTREE_ARGS" &&
	"${_DLW_WORKTREE_TRANSFER_MODE:-}" == "continuation" &&
	"${_DLW_WORKTREE_EXPECTED_OWNER_PID:-}" == "12345" &&
	"${_DLW_WORKTREE_EXPECTED_OWNER_SESSION:-}" == "generation-7" &&
	-z "${_DLW_WORKTREE_EXPECTED_OWNER_BATCH:-}" &&
	"${_DLW_WORKTREE_EXPECTED_OWNER_TASK:-}" == "66666" &&
	"${_DLW_WORKTREE_EXPECTED_OWNER_CREATED_AT:-}" == "2026-07-18T00:00:00Z" &&
	"${_DLW_WORKTREE_EXPECTED_OWNER_PROCESS_START:-}" == "process-start-1" ]] &&
	grep -Fq "Preserving reused worktree until its expected continuation owner transfers" "$LOGFILE" &&
	! grep -Fq "Rejected incomplete or mismatched registry owner for #66666" "$LOGFILE"; then
	pass "empty continuation batch remains an exact transferable snapshot"
else
	fail "empty continuation batch remains an exact transferable snapshot" \
		"rc=$rc mode='${_DLW_WORKTREE_TRANSFER_MODE:-}' claim='$CLAIMED_WORKTREE_ARGS'"
fi
STUB_OWNER_INFO=""
unset STUB_EXISTING_WORKTREE_LINE

# =============================================================================
# Test 3d: an unowned reused worktree is claimed atomically before preparation
# =============================================================================
export STUB_EXISTING_WORKTREE_LINE="${STUB_EXISTING_PATH} abcdef [${STUB_EXISTING_BRANCH}]"
REGISTERED_WORKTREE_ARGS=""
CLAIMED_WORKTREE_ARGS=""
STUB_CLAIM_WORKTREE_RC=0
: >"$LOGFILE"
_dlw_precreate_worktree "66666" "$FAKE_REPO"
rc=$?
expected_claim="${STUB_EXISTING_PATH}|${STUB_EXISTING_BRANCH}|66666|dispatch-precreate-66666|$$"
if [[ "$rc" -eq 0 && "$CLAIMED_WORKTREE_ARGS" == "$expected_claim" && -z "$REGISTERED_WORKTREE_ARGS" ]]; then
	pass "unowned reused worktree uses an atomic ownership claim"
else
	fail "unowned reused worktree uses an atomic ownership claim" \
		"rc=$rc claim='$CLAIMED_WORKTREE_ARGS' registration='$REGISTERED_WORKTREE_ARGS'"
fi

REGISTERED_WORKTREE_ARGS=""
CLAIMED_WORKTREE_ARGS=""
STUB_CLAIM_WORKTREE_RC=1
if _dlw_precreate_worktree "66666" "$FAKE_REPO"; then
	rc=0
else
	rc=$?
fi
if [[ "$rc" -eq 1 && "$CLAIMED_WORKTREE_ARGS" == "$expected_claim" && -z "$REGISTERED_WORKTREE_ARGS" ]] && \
	grep -Fq "Atomic owner claim rejected for reused worktree #66666" "$LOGFILE"; then
	pass "reused worktree fails closed when its atomic ownership claim is rejected"
else
	fail "reused worktree fails closed when its atomic ownership claim is rejected" \
		"rc=$rc claim='$CLAIMED_WORKTREE_ARGS' registration='$REGISTERED_WORKTREE_ARGS'"
fi
if [[ -z "${_DLW_PRECREATE_FAILURE_REASON:-}" ]]; then
	pass "claim rejection without a live owner stays a generic precreation failure"
else
	fail "claim rejection without a live owner stays a generic precreation failure" \
		"reason='${_DLW_PRECREATE_FAILURE_REASON:-}'"
fi

# =============================================================================
# Registry read failures must not reach the atomic-claim fallback or preparation.
# A claim stub that would succeed ensures this exercises the dispatcher guard.
STUB_OWNER_READ_RC=2
STUB_CLAIM_WORKTREE_RC=0
CLAIMED_WORKTREE_ARGS=""
REGISTERED_WORKTREE_ARGS=""
if _dlw_precreate_worktree "66666" "$FAKE_REPO"; then
	rc=0
else
	rc=$?
fi
if [[ "$rc" -eq 1 && -z "$CLAIMED_WORKTREE_ARGS" && -z "$REGISTERED_WORKTREE_ARGS" &&
	"${_DLW_PRECREATE_FAILURE_REASON:-}" == "worktree_owner_unavailable" ]]; then
	pass "unavailable registry rejects reuse without attempting an ownership mutation"
else
	fail "unavailable registry rejects reuse without attempting an ownership mutation" \
		"rc=$rc claim='$CLAIMED_WORKTREE_ARGS' reason='${_DLW_PRECREATE_FAILURE_REASON:-}'"
fi
STUB_OWNER_READ_RC=0
STUB_CLAIM_WORKTREE_RC=1

# Test 3e (GH#33026): a live mismatched owner's refusal is classified and keyed
# to its process generation; the owner row is read, never removed or replaced.
# =============================================================================
STUB_LIVE_OWNER_TOKEN="Wed Sep 30 10:00:00 2026"
_wt_process_start_token_for_pid() {
	[[ "$1" == 4242 && -n "$STUB_LIVE_OWNER_TOKEN" ]] || return 1
	printf '%s' "$STUB_LIVE_OWNER_TOKEN"
	return 0
}
OWNER_ROW_MUTATIONS=""
unregister_worktree() { OWNER_ROW_MUTATIONS="${OWNER_ROW_MUTATIONS}unregister "; return 0; }
release_worktree_ownership() { OWNER_ROW_MUTATIONS="${OWNER_ROW_MUTATIONS}release "; return 0; }
live_owner_row="4242|interactive-session||t999|2026-09-29T00:00:00Z|Wed Sep 30 10:00:00 2026"
STUB_OWNER_INFO="$live_owner_row"
STUB_CLAIM_WORKTREE_RC=1
: >"$LOGFILE"
_dlw_precreate_worktree "66666" "$FAKE_REPO"
rc=$?
if [[ "$rc" -eq 1 && "${_DLW_PRECREATE_FAILURE_REASON:-}" == "worktree_live_owner_refused" &&
	"${_DLW_REFUSING_OWNER_PID:-}" == "4242" &&
	"${_DLW_REFUSING_OWNER_START:-}" == "Wed_Sep_30_10:00:00_2026" &&
	"$STUB_OWNER_INFO" == "$live_owner_row" && -z "$OWNER_ROW_MUTATIONS" ]]; then
	pass "live mismatched owner refusal is classified without touching the owner row"
else
	fail "live mismatched owner refusal is classified without touching the owner row" \
		"rc=$rc reason='${_DLW_PRECREATE_FAILURE_REASON:-}' pid='${_DLW_REFUSING_OWNER_PID:-}' start='${_DLW_REFUSING_OWNER_START:-}' mutations='$OWNER_ROW_MUTATIONS'"
fi

STUB_LIVE_OWNER_TOKEN=""
_dlw_precreate_worktree "66666" "$FAKE_REPO"
if [[ -z "${_DLW_PRECREATE_FAILURE_REASON:-}" ]]; then
	pass "dead owner refusal is not held as a live owner"
else
	fail "dead owner refusal is not held as a live owner" "reason='${_DLW_PRECREATE_FAILURE_REASON:-}'"
fi

STUB_LIVE_OWNER_TOKEN="Wed Sep 30 11:00:00 2026"
_dlw_precreate_worktree "66666" "$FAKE_REPO"
if [[ -z "${_DLW_PRECREATE_FAILURE_REASON:-}" ]]; then
	pass "reused PID with a different process generation is not held"
else
	fail "reused PID with a different process generation is not held" "reason='${_DLW_PRECREATE_FAILURE_REASON:-}'"
fi
_dlw_reset_precreated_worktree_state
STUB_OWNER_INFO=""
STUB_CLAIM_WORKTREE_RC=0
unset STUB_EXISTING_WORKTREE_LINE

# =============================================================================
# Test 4: a clean ahead worktree preserves continuation commits
# =============================================================================
AHEAD_WORKTREE="${TMP}/ahead-worktree"
mkdir -p "$AHEAD_WORKTREE"
git -C "$AHEAD_WORKTREE" init -q
git -C "$AHEAD_WORKTREE" -c user.name="aidevops-test" -c user.email="aidevops-test@example.invalid" \
	-c commit.gpgsign=false \
	commit --allow-empty -q -m "initial"
git -C "$AHEAD_WORKTREE" update-ref refs/remotes/origin/main HEAD
git -C "$AHEAD_WORKTREE" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main >/dev/null
git -C "$AHEAD_WORKTREE" -c user.name="aidevops-test" -c user.email="aidevops-test@example.invalid" \
	-c commit.gpgsign=false \
	commit --allow-empty -q -m "continuation checkpoint"
ahead_head_before=$(git -C "$AHEAD_WORKTREE" rev-parse HEAD)
_dlw_prepare_existing_worktree "$AHEAD_WORKTREE" "$AHEAD_WORKTREE"
ahead_head_after=$(git -C "$AHEAD_WORKTREE" rev-parse HEAD)
ahead_count=$(git -C "$AHEAD_WORKTREE" rev-list --count origin/main..HEAD)
if [[ "$ahead_head_after" == "$ahead_head_before" && "$ahead_count" == "1" ]]; then
	pass "clean ahead continuation preserves local commits"
else
	fail "clean ahead continuation preserves local commits" \
		"before=$ahead_head_before after=$ahead_head_after ahead=$ahead_count"
fi

# =============================================================================
# Test 5: continuation owner identity is passed through the worker launch env
# =============================================================================
self_login="testuser"
: >"${TMP}/launch-args.txt"
_DLW_WORKTREE_TRANSFER_MODE="continuation"
_DLW_WORKTREE_EXPECTED_OWNER_PID="12345"
_DLW_WORKTREE_EXPECTED_OWNER_SESSION="generation-7"
_DLW_WORKTREE_EXPECTED_OWNER_BATCH="batch-7"
_DLW_WORKTREE_EXPECTED_OWNER_TASK="66666"
_DLW_WORKTREE_EXPECTED_OWNER_CREATED_AT="2026-07-18T00:00:00Z"
_DLW_WORKTREE_EXPECTED_OWNER_PROCESS_START="process-start-1"
launch_rc=0
_dlw_nohup_launch "66666" "owner/repo" "Dispatch" "Issue" "issue-66666" \
	"${TMP}/worker.log" "/full-loop test" "$FAKE_REPO" "standard" "" \
	"$STUB_EXISTING_PATH" "$STUB_EXISTING_BRANCH" "attempt-test" "123" \
	>/dev/null || launch_rc=$?
transfer_env_ok=1
for expected_arg in \
	"AIDEVOPS_WORKTREE_OWNER_TRANSFER_MODE=continuation" \
	"AIDEVOPS_WORKTREE_EXPECTED_OWNER_PID=12345" \
	"AIDEVOPS_WORKTREE_EXPECTED_OWNER_SESSION=generation-7" \
	"AIDEVOPS_WORKTREE_EXPECTED_OWNER_BATCH=batch-7" \
	"AIDEVOPS_WORKTREE_EXPECTED_OWNER_TASK=66666" \
	"AIDEVOPS_WORKTREE_EXPECTED_OWNER_CREATED_AT=2026-07-18T00:00:00Z" \
	"AIDEVOPS_WORKTREE_EXPECTED_OWNER_PROCESS_START=process-start-1"; do
	grep -Fqx "$expected_arg" "${TMP}/launch-args.txt" || transfer_env_ok=0
done
if [[ "$launch_rc" -eq 0 && "$transfer_env_ok" -eq 1 ]] && \
	! grep -Fq "AIDEVOPS_ALLOW_WORKER_WORKTREE_OWNER_TRANSFER" "${TMP}/launch-args.txt"; then
	pass "worker launch carries exact continuation transfer contract"
else
	fail "worker launch carries exact continuation transfer contract" \
		"rc=$launch_rc args=$(tr '\n' ' ' <"${TMP}/launch-args.txt")"
fi

# =============================================================================
# Test 6: _dlw_check_worker_branch_orphan_loop skips fresh branches
# =============================================================================
: >"$STUB_DEDUP_CALLS_FILE"
if _dlw_check_worker_branch_orphan_loop "55555" "owner/repo" "feature/auto-gh55555" "0"; then
	fail "fresh branch orphan-loop check is skipped" "check returned hold for a non-reused branch"
else
	if [[ ! -s "$STUB_DEDUP_CALLS_FILE" ]]; then
		pass "fresh branch orphan-loop check is skipped"
	else
		fail "fresh branch orphan-loop check is skipped" "dedup helper was called"
	fi
fi

# =============================================================================
# Test 7: _dlw_check_worker_branch_orphan_loop still checks reused branches
# =============================================================================
: >"$STUB_DEDUP_CALLS_FILE"
if _dlw_check_worker_branch_orphan_loop "44444" "owner/repo" "feature/auto-gh44444" "1"; then
	if grep -q '^check-orphan-loop$' "$STUB_DEDUP_CALLS_FILE" 2>/dev/null; then
		pass "reused branch orphan-loop check calls dedup helper"
	else
		fail "reused branch orphan-loop check calls dedup helper" "helper call log missing check-orphan-loop"
	fi
else
	fail "reused branch orphan-loop check calls dedup helper" "check did not return hold from stub helper"
fi

# =============================================================================
# Test 6: _dispatch_launch_worker skips dispatch before claim when canary fails
# =============================================================================

_dlw_canary_preflight() { return 1; }

: >"$LOGFILE"
: >"${TMP}/setsid-calls.txt"
: >"$CLAIM_LOCK_CALLS_FILE"

launch_rc=0
_dispatch_launch_worker "77777" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-1" "" "{}" || launch_rc=$?

if [[ "$launch_rc" -eq 2 ]]; then
	pass "canary failure returns explicit no-op rc=2"
else
	fail "canary failure returns explicit no-op rc=2" "got rc=$launch_rc"
fi

if [[ ! -s "$CLAIM_LOCK_CALLS_FILE" ]]; then
	pass "canary failure does not post dispatch claim"
else
	fail "canary failure does not post dispatch claim" "claim lock calls: $(cat "$CLAIM_LOCK_CALLS_FILE")"
fi

if [[ ! -s "${TMP}/setsid-calls.txt" ]]; then
	pass "canary failure does not spawn worker"
else
	fail "canary failure does not spawn worker" "setsid was called"
fi

# =============================================================================
# Test 7: _dispatch_launch_worker refreshes state before claim
# =============================================================================
_dlw_canary_preflight() { return 0; }
STUB_REFRESH_STATE="CLOSED"

: >"$LOGFILE"
: >"${TMP}/setsid-calls.txt"
: >"$CLAIM_LOCK_CALLS_FILE"

launch_rc=0
_dispatch_launch_worker "77778" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-closed" "" \
	'{"state":"OPEN","body":""}' || launch_rc=$?

if [[ "$launch_rc" -eq 2 ]]; then
	pass "closed pre-claim refresh returns explicit no-op rc=2"
else
	fail "closed pre-claim refresh returns explicit no-op rc=2" "got rc=$launch_rc"
fi

if [[ ! -s "$CLAIM_LOCK_CALLS_FILE" ]]; then
	pass "closed pre-claim refresh does not post dispatch claim"
else
	fail "closed pre-claim refresh does not post dispatch claim" "claim lock calls: $(cat "$CLAIM_LOCK_CALLS_FILE")"
fi

if [[ ! -s "${TMP}/setsid-calls.txt" ]]; then
	pass "closed pre-claim refresh does not spawn worker"
else
	fail "closed pre-claim refresh does not spawn worker" "setsid was called"
fi

# GH#33404 moved the fresh closed-state read into the runner-capability gate.
if grep -q "#77778 deferred: runner_capability_unmet source=fresh metadata_unreadable" "$LOGFILE" 2>/dev/null; then
	pass "closed pre-claim refresh logs blocked state"
else
	fail "closed pre-claim refresh logs blocked state" "LOGFILE: $(cat "$LOGFILE")"
fi

STUB_REFRESH_STATE="OPEN"

# =============================================================================
# Tests 8-12: queued ownership starts only at the final runtime boundary
# =============================================================================
export ORCHESTRATOR_CALLS_FILE="${TMP}/orchestrator-calls.txt"
ORCHESTRATOR_WORKTREE="${TMP}/orchestrator-worktree"
mkdir -p "$ORCHESTRATOR_WORKTREE"
STUB_HOLD_RC=1
STUB_PRECREATE_RC=0
STUB_FINAL_GATES_RC=0
STUB_ASSIGN_RC=0
export STUB_FINAL_OWNERSHIP_RC=0

cat >"${TMP}/dispatch-claim-helper.sh" <<'STUB_CLAIM_EOF'
#!/usr/bin/env bash
printf 'ownership-guard\n' >>"${ORCHESTRATOR_CALLS_FILE:?}"
exit "${STUB_FINAL_OWNERSHIP_RC:-0}"
STUB_CLAIM_EOF
chmod +x "${TMP}/dispatch-claim-helper.sh"

_dlw_comment_bloat_metrics() { printf '0\t0\t0\t0\n'; return 0; }
_dlw_hold_repeated_zero_output() {
	printf 'hold\n' >>"$ORCHESTRATOR_CALLS_FILE"
	return "$STUB_HOLD_RC"
}
_dlw_precreate_worktree() {
	printf 'precreate\n' >>"$ORCHESTRATOR_CALLS_FILE"
	_DLW_WORKTREE_PATH=""
	_DLW_WORKTREE_BRANCH=""
	_DLW_WORKTREE_REUSED=0
	_DLW_PRECREATE_FAILURE_REASON=""
	if [[ "$STUB_PRECREATE_RC" -ne 0 ]]; then
		if [[ -n "${STUB_PRECREATE_LIVE_OWNER:-}" ]]; then
			_DLW_WORKTREE_PATH="$ORCHESTRATOR_WORKTREE"
			_DLW_PRECREATE_FAILURE_REASON="worktree_live_owner_refused"
			_DLW_REFUSING_OWNER_PID=4242
			_DLW_REFUSING_OWNER_START="Wed_Sep_30_10:00:00_2026"
		fi
		return "$STUB_PRECREATE_RC"
	fi
	_DLW_WORKTREE_PATH="$ORCHESTRATOR_WORKTREE"
	_DLW_WORKTREE_BRANCH="feature/auto-test"
	return 0
}
_dlw_final_worker_spawn_gates() {
	local issue_number="$1"
	local repo_slug="$2"
	printf 'final-gates\n' >>"$ORCHESTRATOR_CALLS_FILE"
	if [[ "$STUB_FINAL_GATES_RC" -ne 0 ]]; then
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "final_dependency_recheck" "$STUB_FINAL_GATES_RC" || return $?
	fi
	return 0
}
_dlw_prepare_prompt_for_launch() {
	printf 'prompt\n' >>"$ORCHESTRATOR_CALLS_FILE"
	printf 'test prompt'
	return 0
}
_dlw_assign_and_label() {
	printf 'assign\n' >>"$ORCHESTRATOR_CALLS_FILE"
	return "$STUB_ASSIGN_RC"
}
lock_issue_for_worker() {
	printf 'lock\n' >>"$ORCHESTRATOR_CALLS_FILE"
	if [[ "${STUB_LOCK_RC:-0}" -ne 0 ]]; then
		# Exercise the real summary allowlist with one known and one
		# secret-like attribution value (GH#34057).
		_PULSE_CONVERSATION_LOCK_FAILURE_REASON="verify_not_propagated"
		_PULSE_CONVERSATION_LOCK_FAILURE_DETAIL="synthetic-lock-secret-fixture"
		_PULSE_CONVERSATION_LOCK_MUTATION="accepted"
	fi
	return "${STUB_LOCK_RC:-0}"
}
_dlw_post_launch_hooks() { return 0; }

# Assignment failure occurs after deterministic gates, prompt preparation, and
# verified issue locking, but still before runtime spawn.
: >"$ORCHESTRATOR_CALLS_FILE"
: >"${TMP}/setsid-calls.txt"
STUB_ASSIGN_RC=1

assignment_failure_rc=0
_dispatch_launch_worker "77779" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-assignment-failure" "" "{}" || assignment_failure_rc=$?
if [[ "$assignment_failure_rc" -eq 2 ]]; then
	pass "assignment failure returns explicit no-op rc=2"
else
	fail "assignment failure returns explicit no-op rc=2" "got rc=$assignment_failure_rc"
fi
actual_calls=$(tr '\n' ' ' <"$ORCHESTRATOR_CALLS_FILE")
if [[ "$actual_calls" == "hold precreate final-gates prompt lock ownership-guard assign " && ! -s "${TMP}/setsid-calls.txt" ]]; then
	pass "assignment failure occurs after lock verification and before spawn"
else
	fail "assignment failure occurs after lock verification and before spawn" "calls='$actual_calls'"
fi
STUB_ASSIGN_RC=0

# A conversation-lock failure must stop before runtime spawn.
: >"$ORCHESTRATOR_CALLS_FILE"
: >"${TMP}/setsid-calls.txt"
STUB_LOCK_RC=1
# Load only the real attribution summary; the lock itself stays stubbed.
eval "$(awk '/^_PULSE_CONVERSATION_LOCK_UNCLASSIFIED=/ { print } /^(_conversation_lock_allowlisted|conversation_lock_failure_summary)\(\) \{/,/^}$/ { print }' "${SCRIPTS_DIR}/pulse-dispatch-locks.sh")"
shared_logfile="$LOGFILE"
LOGFILE="${TMP}/conversation-lock-failure.log"
lock_failure_rc=0
_dispatch_launch_worker "77781" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-lock-failure" "" "{}" || lock_failure_rc=$?
lock_failure_log="$LOGFILE"
LOGFILE="$shared_logfile"
actual_calls=$(tr '\n' ' ' <"$ORCHESTRATOR_CALLS_FILE")
if [[ "$lock_failure_rc" -eq 2 && "$actual_calls" == "hold precreate final-gates prompt lock " && ! -s "${TMP}/setsid-calls.txt" ]]; then
	pass "conversation-lock failure blocks ownership mutation and worker spawn"
else
	fail "conversation-lock failure blocks ownership mutation and worker spawn" "rc=$lock_failure_rc calls='$actual_calls'"
fi
if grep -q 'WARN conversation lock failed issue=77781 repo=owner/repo cause=verify_not_propagated detail=unclassified mutation=accepted$' "$lock_failure_log" &&
	grep -q 'PRE_RUNTIME_FAILURE issue=77781 repo=owner/repo reason=conversation_lock_failed$' "$lock_failure_log" &&
	! grep -q 'synthetic-lock-secret-fixture' "$lock_failure_log"; then
	pass "conversation-lock failure logs an allowlisted cause without raw values"
else
	fail "conversation-lock failure logs an allowlisted cause without raw values" "log=$(cat "$lock_failure_log")"
fi
STUB_LOCK_RC=0

# GH#36214: the windowed zero-attempt backoff runs before the cross-runner
# claim, so a held issue posts no DISPATCH_CLAIM/prelaunch lease (each of which
# used to become fresh orphan evidence) and returns the benign rc 3.
: >"$ORCHESTRATOR_CALLS_FILE"
: >"${TMP}/setsid-calls.txt"
: >"$CLAIM_LOCK_CALLS_FILE"
STUB_HOLD_RC=0
hold_rc=0
_dispatch_launch_worker "77780" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-hold" "" "{}" || hold_rc=$?
actual_calls=$(tr '\n' ' ' <"$ORCHESTRATOR_CALLS_FILE")
if [[ "$hold_rc" -eq 3 && "$actual_calls" == "hold " && ! -s "${TMP}/setsid-calls.txt" ]]; then
	pass "zero-attempt backoff stops before queued ownership with benign rc=3"
else
	fail "zero-attempt backoff stops before queued ownership with benign rc=3" "rc=$hold_rc calls='$actual_calls'"
fi
if [[ ! -s "$CLAIM_LOCK_CALLS_FILE" ]]; then
	pass "zero-attempt backoff posts no dispatch claim or prelaunch lease"
else
	fail "zero-attempt backoff posts no dispatch claim or prelaunch lease" "claim lock calls: $(cat "$CLAIM_LOCK_CALLS_FILE")"
fi
STUB_HOLD_RC=1

# Worktree-precreation failure must retain only the cross-runner claim.
: >"$LOGFILE"
: >"${TMP}/setsid-calls.txt"
: >"$CLAIM_LOCK_CALLS_FILE"
: >"$ORCHESTRATOR_CALLS_FILE"
STUB_PRECREATE_RC=1
# Reset stats file
printf '{"counters":{}}\n' >"$PULSE_STATS_FILE"

launch_rc=0
_dispatch_launch_worker "77777" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-1" "" "{}" || launch_rc=$?

if [[ ! -s "${TMP}/setsid-calls.txt" ]]; then
	pass "dispatch skipped (no setsid) when pre-creation fails"
else
	fail "dispatch skipped (no setsid) when pre-creation fails" "setsid was called"
fi

if [[ "$launch_rc" -eq 2 ]]; then
	pass "dispatch skip returns explicit no-op rc=2"
else
	fail "dispatch skip returns explicit no-op rc=2" "got rc=$launch_rc"
fi

actual_calls=$(tr '\n' ' ' <"$ORCHESTRATOR_CALLS_FILE")
if [[ "$actual_calls" == "hold precreate " ]]; then
	pass "pre-creation failure stops before final gates and queued ownership"
else
	fail "pre-creation failure stops before final gates and queued ownership" "calls='$actual_calls'"
fi

if [[ "${_DLW_LAST_PRE_RUNTIME_FAILURE:-}" == "worktree_precreation_failed" ]] && \
	grep -q "PRE_RUNTIME_FAILURE issue=77777 repo=owner/repo reason=worktree_precreation_failed" "$LOGFILE" 2>/dev/null; then
	pass "pre-runtime failure records issue-correlated worktree reason"
else
	fail "pre-runtime failure records issue-correlated worktree reason" "reason=${_DLW_LAST_PRE_RUNTIME_FAILURE:-unset}; log=$(cat "$LOGFILE")"
fi

if grep -q '^77777$' "$CLAIM_LOCK_CALLS_FILE" 2>/dev/null; then
	pass "pre-creation failure happens after claim lock"
else
	fail "pre-creation failure happens after claim lock" "claim lock not called"
fi

# GH#33026: a live-owner refusal emits one structured hold record and a
# distinct launch-preflight reason instead of the generic infrastructure one.
: >"$ORCHESTRATOR_CALLS_FILE"
: >"${TMP}/setsid-calls.txt"
STUB_PRECREATE_LIVE_OWNER=1
live_owner_rc=0
_dispatch_launch_worker "77784" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-live-owner" "" "{}" || live_owner_rc=$?
if [[ "$live_owner_rc" -eq 2 && ! -s "${TMP}/setsid-calls.txt" &&
	"${_DLW_LAST_PRE_RUNTIME_FAILURE:-}" == "worktree_live_owner_refused" ]] &&
	[[ "$(grep -c "WORKTREE_LIVE_OWNER_REFUSED issue=#77784 repo=owner/repo owner_pid=4242 owner_start=Wed_Sep_30_10:00:00_2026 action=hold_until_owner_exits_or_changes worktree=${ORCHESTRATOR_WORKTREE}$" "$LOGFILE")" == 1 ]] &&
	grep -q "PRE_RUNTIME_FAILURE issue=77784 repo=owner/repo reason=worktree_live_owner_refused" "$LOGFILE" &&
	! grep -q "Skipping #77784" "$LOGFILE"; then
	pass "live owner refusal records one classified hold instead of a generic failure"
else
	fail "live owner refusal records one classified hold instead of a generic failure" \
		"rc=$live_owner_rc reason=${_DLW_LAST_PRE_RUNTIME_FAILURE:-unset}"
fi
# Runners must not be penalised: the reason stays out of per-issue fast-fail.
if (
	# shellcheck source=../worker-lifecycle-common.sh
	source "${SCRIPTS_DIR}/worker-lifecycle-common.sh" >/dev/null 2>&1
	_worker_failure_reason_is_launch_preflight "worktree_live_owner_refused" &&
		_worker_failure_reason_is_launch_preflight "worker_launch_rc_2:worktree_live_owner_refused"
); then
	pass "live owner refusal is classified as launch-preflight"
else
	fail "live owner refusal is classified as launch-preflight"
fi
unset STUB_PRECREATE_LIVE_OWNER
STUB_PRECREATE_RC=0

# Final dependency/orphan gate failures likewise stop before queued ownership.
: >"$ORCHESTRATOR_CALLS_FILE"
: >"${TMP}/setsid-calls.txt"
STUB_FINAL_GATES_RC=2
final_gate_rc=0
_dispatch_launch_worker "77781" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-final-gate" "" "{}" || final_gate_rc=$?
actual_calls=$(tr '\n' ' ' <"$ORCHESTRATOR_CALLS_FILE")
if [[ "$final_gate_rc" -eq 2 && "$actual_calls" == "hold precreate final-gates " && ! -s "${TMP}/setsid-calls.txt" ]]; then
	pass "final spawn gate failure stops before queued ownership"
else
	fail "final spawn gate failure stops before queued ownership" "rc=$final_gate_rc calls='$actual_calls'"
fi
STUB_FINAL_GATES_RC=0

# An interactive takeover after worktree precreation must stop before queued
# assignment or runtime spawn, without removing the worktree. The issue is
# already frozen before the final ownership guard reads it.
: >"$ORCHESTRATOR_CALLS_FILE"
: >"${TMP}/setsid-calls.txt"
STUB_FINAL_OWNERSHIP_RC=1
ownership_fence_rc=0
_dispatch_launch_worker "77783" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-ownership-fence" "" "{}" || ownership_fence_rc=$?
actual_calls=$(tr '\n' ' ' <"$ORCHESTRATOR_CALLS_FILE")
if [[ "$ownership_fence_rc" -eq 2 && "$actual_calls" == "hold precreate final-gates prompt lock ownership-guard " && \
	! -s "${TMP}/setsid-calls.txt" && -d "$ORCHESTRATOR_WORKTREE" ]]; then
	pass "final ownership fence preserves worktree and blocks assignment and spawn"
else
	fail "final ownership fence preserves worktree and blocks assignment and spawn" \
		"rc=$ownership_fence_rc calls='$actual_calls' worktree=$([[ -d "$ORCHESTRATOR_WORKTREE" ]] && printf present || printf missing)"
fi
if [[ "${_DLW_LAST_PRE_RUNTIME_FAILURE:-}" == "final_ownership_fence" ]]; then
	pass "final ownership fence records issue-correlated pre-runtime failure"
else
	fail "final ownership fence records issue-correlated pre-runtime failure" "reason=${_DLW_LAST_PRE_RUNTIME_FAILURE:-unset}"
fi
STUB_FINAL_OWNERSHIP_RC=0

# The successful path publishes ownership and locks only immediately before spawn.
: >"$ORCHESTRATOR_CALLS_FILE"
: >"${TMP}/setsid-calls.txt"
success_rc=0
_dispatch_launch_worker "77782" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-success" "" "{}" || success_rc=$?
actual_calls=$(tr '\n' ' ' <"$ORCHESTRATOR_CALLS_FILE")
if [[ "$success_rc" -eq 0 && "$actual_calls" == "hold precreate final-gates prompt lock ownership-guard assign spawn " && -s "${TMP}/setsid-calls.txt" ]]; then
	pass "successful launch acquires queued ownership at final boundary"
else
	fail "successful launch acquires queued ownership at final boundary" "rc=$success_rc calls='$actual_calls'"
fi

test_bounded_prelaunch_handoff() (
	# Keep the real orchestrator, early/late renewal and spawn boundary; only
	# replace GitHub and worktree I/O and advance Bash elapsed time, not sleep.
	_claim_lease_token="fixture-lease"
	local preparation_delay=125 lease_rc=0
	export STUB_RENEW_RC=0
	eval "$(awk '/^_dlw_prepare_opencode_db\(\) \{/,/^}$/ { print }' "${SCRIPTS_DIR}/pulse-dispatch-worker-launch.sh")"
	# Sourcing the launcher replaced the early test stub. Keep the actual
	# renewal path, but do not start a real OpenCode database during this test.
	_dlw_prewarm_opencode_db() { _DLW_PREWARM_DIR=""; return 0; }
	cat >"${TMP}/dispatch-claim-helper.sh" <<'LEASE_STUB'
#!/usr/bin/env bash
if [[ "$1" == transition ]]; then
	[[ -n "${AIDEVOPS_ATTEMPT_ID:-}" && "$AIDEVOPS_ATTEMPT_ID" != unknown ]] || exit 1
	printf 'renew %s\n' "$7" >>"$ORCHESTRATOR_CALLS_FILE"
	if [[ "${STUB_RENEW_RC:-0}" -ne 0 ]]; then
		# Raw helper output must never reach diagnostics (GH#34057).
		printf 'stdout lease=%s\n' "$5"
		printf 'gh: synthetic-lease-secret-fixture lease=%s (HTTP 401)\n' "$5" >&2
		printf 'DISPATCH_LEASE_TRANSITION_DENIED reason=device_mismatch\n' >&2
	fi
	exit "${STUB_RENEW_RC:-0}"
fi
printf 'ownership-guard\n' >>"$ORCHESTRATOR_CALLS_FILE"
exit 0
LEASE_STUB
	_dlw_precreate_worktree() {
		printf 'precreate\n' >>"$ORCHESTRATOR_CALLS_FILE"
		SECONDS=$((SECONDS + preparation_delay))
		_DLW_WORKTREE_PATH="$ORCHESTRATOR_WORKTREE"
		_DLW_WORKTREE_BRANCH="feature/auto-test"
		_DLW_WORKTREE_REUSED=0
		return 0
	}
	local scenario="" first_line="" hold_line=""
	for scenario in slow expired renewal-failed; do
		SECONDS=0 preparation_delay=125 STUB_RENEW_RC=0 lease_rc=0
		[[ "$scenario" != expired ]] || preparation_delay=301
		[[ "$scenario" != renewal-failed ]] || STUB_RENEW_RC=1
		: >"$ORCHESTRATOR_CALLS_FILE"
		: >"${TMP}/setsid-calls.txt"
		LOGFILE="${TMP}/prelaunch-lease-${scenario}.log"
		_dispatch_launch_worker 77782 owner/repo dispatch issue testuser "$FAKE_REPO" prompt issue-77782 "" '{}' || lease_rc=$?
		# GH#36214: the zero-attempt backoff precedes the prelaunch lease; the
		# lease renewal is the first prelaunch-stage action after it.
		{ IFS= read -r hold_line && IFS= read -r first_line; } <"$ORCHESTRATOR_CALLS_FILE"
		[[ "$hold_line" == hold && "$first_line" == renew\ * ]] || return 1
		if [[ "$scenario" == slow ]]; then
			[[ "$lease_rc" == 0 && -s "${TMP}/setsid-calls.txt" ]] || return 1
			[[ "$(grep -c '^renew ' "$ORCHESTRATOR_CALLS_FILE")" == 2 ]] || return 1
			# The later renewal only covers the remaining preparation budget.
			local last_ttl=""
			last_ttl=$(awk '/^renew / { ttl=$2 } END { print ttl }' "$ORCHESTRATOR_CALLS_FILE")
			[[ "$last_ttl" -lt "${first_line#renew }" ]] || return 1
		else
			[[ "$lease_rc" == 2 && ! -s "${TMP}/setsid-calls.txt" ]] || return 1
			! grep -q '^assign$' "$ORCHESTRATOR_CALLS_FILE" || return 1
		fi
		if [[ "$scenario" == renewal-failed ]]; then
			grep -q 'prelaunch lease renewal failed issue=77782 repo=owner/repo session=issue-77782 helper_rc=1 reason=device_mismatch$' \
				"$LOGFILE" || return 1
			grep -q 'PRE_RUNTIME_FAILURE issue=77782 repo=owner/repo reason=prelaunch_lease_failed$' "$LOGFILE" || return 1
			! grep -qF -e "$_claim_lease_token" -e 'synthetic-lease-secret-fixture' -e 'HTTP 401' "$LOGFILE" || return 1
		fi
	done
	return 0
)
if test_bounded_prelaunch_handoff; then
	pass "slow prelaunch is protected early; expired budgets and failed renewals cannot assign/spawn"
else
	fail "bounded prelaunch lease handoff" "inspect renewal and preparation stage ordering"
fi

# =============================================================================
# Worktree-precreation failure observability remains intact
# =============================================================================
local_count=""
if command -v jq &>/dev/null; then
	local_count=$(jq -r '.counters.worktree_precreation_failed_count | length' "$PULSE_STATS_FILE" 2>/dev/null) || local_count="0"
fi
if [[ "$local_count" == "1" ]]; then
	pass "worktree_precreation_failed_count incremented to 1"
else
	fail "worktree_precreation_failed_count incremented to 1" "got count=$local_count (jq available: $(command -v jq &>/dev/null && echo yes || echo no))"
fi

# Verify skip message in log
if grep -q "Skipping #77777.*pre-creation failed" "$LOGFILE" 2>/dev/null; then
	pass "skip-dispatch log message present"
else
	fail "skip-dispatch log message present" "LOGFILE: $(cat "$LOGFILE")"
fi

# =============================================================================
# Test 10: --dir argument no longer contains repo_path fallback
# =============================================================================
# Grep the source file for the old pattern (single quotes intentional — literal search)
# shellcheck disable=SC2016
if grep -q ':-\$repo_path' "${SCRIPTS_DIR}/pulse-dispatch-worker-launch.sh" "${SCRIPTS_DIR}/pulse-dispatch-worker-launch-worktree.sh" 2>/dev/null; then
	fail "--dir fallback removed" "still found ':-\$repo_path' in source"
else
	pass "--dir fallback removed"
fi

# =============================================================================
# Test 11: a worktree deleted after precreation is rejected at launch boundary
# =============================================================================
: >"${TMP}/setsid-calls.txt"
missing_worktree="${TMP}/deleted-after-precreation"
_dlw_nohup_launch "88888" "owner/repo" "Dispatch" "Issue" "issue-88888" \
	"${TMP}/worker.log" "/full-loop test" "$FAKE_REPO" "standard" "" \
	"$missing_worktree" "feature/auto-88888"
launch_rc=$?
if [[ "$launch_rc" -eq 1 && ! -s "${TMP}/setsid-calls.txt" ]] && \
	grep -q "worktree unavailable for #88888" "$LOGFILE"; then
	pass "launch boundary rejects a missing worker worktree before setsid"
else
	fail "launch boundary rejects a missing worker worktree before setsid" "rc=$launch_rc"
fi

test_sealed_generation_recovery() (
	# Real Git state with only lifecycle classification, GitHub and the guarded
	# removal boundary stubbed. Never touch the runner's registries or caches.
	local sandbox="${TMP}/sealed-recovery" repo_slug="owner/repo" rc=0
	mkdir -p "$sandbox/helpers" "$sandbox/repo" || return 1
	local SCRIPT_DIR="$sandbox/helpers"
	export AIDEVOPS_DISPATCH_SEALED_HOLD_DIR="$sandbox/holds"
	local LOGFILE="$sandbox/diagnostic.log" reuse_class="sealed" removal_allowed=1
	local PATH="$SCRIPT_DIR:$PATH"
	export PATH SEALED_TEST_PRS='[[]]' SEALED_TEST_UPSTREAM_PRS='[[]]' SEALED_TEST_CLOSED='[[]]'
	# The lifecycle PR lookup invokes gh as a process, not a shell function.
	cat >"$SCRIPT_DIR/gh" <<'SEALED_GH'
#!/usr/bin/env bash
case "$*" in
"api repos/owner/repo") printf '%s\n' '{"fork":true,"parent":{"full_name":"owner/upstream"},"source":{"full_name":"owner/upstream"}}' ;;
"api --paginate --slurp repos/owner/repo/pulls?state=open&per_page=100") printf '%s\n' "$SEALED_TEST_PRS" ;;
"api --paginate --slurp repos/owner/upstream/pulls?state=open&per_page=100") printf '%s\n' "$SEALED_TEST_UPSTREAM_PRS" ;;
"api --paginate --slurp repos/owner/"*"/pulls?state=closed&head=owner:"*"&per_page=100") printf '%s\n' "$SEALED_TEST_CLOSED" ;;
*) exit 1 ;;
esac
SEALED_GH
	chmod +x "$SCRIPT_DIR/gh"
	# Earlier cases deliberately replace these functions. Restore only the
	# production entry points exercised here, following the lease fixture above.
	eval "$(awk '/^_dlw_precreate_worktree\(\) \{/,/^}$/ { print }' "${SCRIPTS_DIR}/pulse-dispatch-worker-launch-worktree.sh")"
	eval "$(awk '/^dispatch_with_dedup\(\) \{/,/^}$/ { print } /^_release_dispatch_claim_on_abort\(\) \{/,/^}$/ { print }' "${SCRIPTS_DIR}/pulse-dispatch-core.sh")"
	git() { command -p git "$@"; return $?; }
	unset _PULSE_DISPATCH_WORKER_SYSTEMD_LOADED
	source "${SCRIPTS_DIR}/pulse-dispatch-worker-systemd.sh"
	_dlw_classify_reuse_candidate() { printf '%s\n' "$reuse_class"; return 0; }
	git -C "$sandbox/repo" init -q || return 1
	local tree="" initial="" ahead=""
	tree=$(git -C "$sandbox/repo" mktree </dev/null) || return 1
	initial=$(printf 'initial\n' | GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid git -C "$sandbox/repo" commit-tree "$tree") || return 1
	git -C "$sandbox/repo" update-ref refs/remotes/origin/main "$initial" || return 1
	git -C "$sandbox/repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main || return 1
	git -C "$sandbox/repo" worktree add -q -b feature/gh37806 "$sandbox/sealed" "$initial" || return 1
	# Removal spy also emulates the helper's process/ownership safety refusal.
	export SEALED_TEST_CALLS="$sandbox/calls" SEALED_TEST_REMOVE_ALLOWED="$removal_allowed"
	cat >"$SCRIPT_DIR/worktree-helper.sh" <<'SEALED_HELPER'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$SEALED_TEST_CALLS"
if [[ "$1" == remove ]]; then
	[[ "$SEALED_TEST_REMOVE_ALLOWED" == 1 ]] || exit 1
	command -p git -C "$2" worktree remove "$2" || exit 1
	printf '{"status":"retired"}\n'
else
	mkdir -p "$STUB_WT_SUCCESS_PATH"
	printf 'Created worktree at %s\n' "$STUB_WT_SUCCESS_PATH"
fi
SEALED_HELPER
	chmod +x "$SCRIPT_DIR/worktree-helper.sh"
	# A clean empty generation is retired and fresh creation happens in the
	# same precreation invocation, rather than returning a reuse refusal.
	_dlw_restore_worktree_deps() { return 0; }
	export STUB_WT_SUCCESS_PATH="$sandbox/fresh"
	_dlw_precreate_worktree 37806 "$sandbox/repo" || return 1
	[[ ! -d "$sandbox/sealed" && "$_DLW_WORKTREE_PATH" == "$sandbox/fresh" ]] || return 1
	[[ "$(tr '\n' ' ' <"$SEALED_TEST_CALLS")" == 'remove add ' ]] || return 1
	# GH#41335: ignored OpenCode plugin artifacts are runtime noise, not work.
	# Untracked entries and any other ignored path must still hold as dirty.
	git -C "$sandbox/repo" worktree add -q -b feature/opencode-gh37806 "$sandbox/opencode" "$initial" || return 1
	mkdir -p "$sandbox/opencode/.opencode/node_modules/pkg" "$sandbox/opencode/.opencode/plugin" || return 1
	printf '*\n!plugin/\n!plugin/**\n' >"$sandbox/opencode/.opencode/.gitignore"
	printf '{}\n' >"$sandbox/opencode/.opencode/package.json"
	printf '{}\n' >"$sandbox/opencode/.opencode/package-lock.json"
	printf 'lock\n' >"$sandbox/opencode/.opencode/bun.lock"
	printf 'module\n' >"$sandbox/opencode/.opencode/node_modules/pkg/index.js"
	local opencode_status=""
	opencode_status=$(git -C "$sandbox/opencode" status --porcelain --ignored --untracked-files=all) || return 1
	[[ "$opencode_status" == *'!! .opencode/node_modules/pkg/index.js'* ]] || return 1
	: >"$SEALED_TEST_CALLS"
	printf 'work\n' >"$sandbox/opencode/.opencode/plugin/x.ts"
	_dlw_retire_empty_sealed "$sandbox/opencode" feature/opencode-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -d "$sandbox/opencode" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	rm "$sandbox/opencode/.opencode/plugin/x.ts"
	printf 'other\n' >"$sandbox/opencode/.opencode/other.txt"
	_dlw_retire_empty_sealed "$sandbox/opencode" feature/opencode-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -d "$sandbox/opencode" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	rm "$sandbox/opencode/.opencode/other.txt"
	# A bare file named node_modules is not the dependency directory, and
	# untracked entries never qualify; an empty ignored directory does.
	_dlw_is_ignored_runtime_artifact '!! .opencode/node_modules' && return 1
	_dlw_is_ignored_runtime_artifact '?? .opencode/package.json' && return 1
	_dlw_is_ignored_runtime_artifact '!! .opencode/node_modules/' || return 1
	_dlw_retire_empty_sealed "$sandbox/opencode" feature/opencode-gh37806 "$repo_slug" || return 1
	[[ ! -d "$sandbox/opencode" && "$(tr '\n' ' ' <"$SEALED_TEST_CALLS")" == 'remove ' ]] || return 1
	# GH#41350: regenerable ignored dependency/build caches are noise; untracked
	# entries, bare files and other ignored paths (.env*) stay dirty.
	local noise=""
	for noise in '!! node_modules/' '!! packages/x/node_modules/' '!! apps/web/node_modules/pkg/index.js' \
		'!! .turbo/' '!! apps/web/.next/' '!! apps/extension/.wxt/' '!! apps/web/.source/' \
		'!! apps/web/playwright-report/' '!! apps/web/test-results/' '!! .husky/_/'; do
		_dlw_is_ignored_runtime_artifact "$noise" || return 1
	done
	for noise in '?? node_modules/' '?? packages/x/node_modules/' '!! node_modules' '!! .env.local' \
		'!! src/not_node_modules/' '!! .husky/pre-commit' '!! scratch/output.txt'; do
		_dlw_is_ignored_runtime_artifact "$noise" && return 1
	done
	# A merged PR's exact HEAD is published even though a squash merge leaves
	# the branch ahead of the default. Only a provable exact match retires it.
	local merged=""
	merged=$(printf 'merged\n' | GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid git -C "$sandbox/repo" commit-tree "$tree" -p "$initial") || return 1
	git -C "$sandbox/repo" worktree add -q -b feature/merged-gh37806 "$sandbox/merged" "$merged" || return 1
	printf 'node_modules/\n.env.local\n' >>"$sandbox/repo/.git/info/exclude" || return 1
	mkdir -p "$sandbox/merged/node_modules/pkg" "$sandbox/merged/packages/x/node_modules" || return 1
	printf 'module\n' >"$sandbox/merged/node_modules/pkg/index.js"
	printf 'module\n' >"$sandbox/merged/packages/x/node_modules/index.js"
	: >"$SEALED_TEST_CALLS"
	local merged_pr="[[{\"merged_at\":\"2026-01-01T00:00:00Z\",\"head\":{\"sha\":\"$merged\",\"ref\":\"feature/merged-gh37806\",\"repo\":{\"full_name\":\"owner/repo\"}}}]]"
	# Lookup failure, no PR, unmerged closed PR, other SHA, other head repo: hold.
	SEALED_TEST_CLOSED='invalid'
	_dlw_retire_empty_sealed "$sandbox/merged" feature/merged-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == unpublished_commits && -d "$sandbox/merged" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	SEALED_TEST_CLOSED='[[]]'
	_dlw_retire_empty_sealed "$sandbox/merged" feature/merged-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == unpublished_commits && -d "$sandbox/merged" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	SEALED_TEST_CLOSED="${merged_pr/\"merged_at\":\"2026-01-01T00:00:00Z\"/\"merged_at\":null}"
	_dlw_retire_empty_sealed "$sandbox/merged" feature/merged-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == unpublished_commits && -d "$sandbox/merged" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	SEALED_TEST_CLOSED="${merged_pr/\"sha\":\"$merged\"/\"sha\":\"other\"}"
	_dlw_retire_empty_sealed "$sandbox/merged" feature/merged-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == unpublished_commits && -d "$sandbox/merged" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	SEALED_TEST_CLOSED="${merged_pr/\"full_name\":\"owner\/repo\"/\"full_name\":\"other\/repo\"}"
	_dlw_retire_empty_sealed "$sandbox/merged" feature/merged-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == unpublished_commits && -d "$sandbox/merged" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	# An ignored non-cache file keeps even a merged tree dirty.
	SEALED_TEST_CLOSED="$merged_pr"
	printf 'SECRET=x\n' >"$sandbox/merged/.env.local"
	_dlw_retire_empty_sealed "$sandbox/merged" feature/merged-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -d "$sandbox/merged" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	rm "$sandbox/merged/.env.local"
	# An open PR still protects a merged-head tree (existing check follows).
	SEALED_TEST_PRS='[[{"head":{"sha":"other","ref":"feature/merged-gh37806","repo":{"full_name":"owner/repo"}}}]]'
	_dlw_retire_empty_sealed "$sandbox/merged" feature/merged-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == open_pr && -d "$sandbox/merged" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	SEALED_TEST_PRS='[[]]'
	_dlw_retire_empty_sealed "$sandbox/merged" feature/merged-gh37806 "$repo_slug" || return 1
	[[ ! -d "$sandbox/merged" && "$(tr '\n' ' ' <"$SEALED_TEST_CALLS")" == 'remove ' ]] || return 1
	grep -q 'reason=retired_merged_head' "$LOGFILE" || return 1
	SEALED_TEST_CLOSED='[[]]'
	# Recreate a sealed checkpoint with a real unpublished commit.
	ahead=$(printf 'checkpoint\n' | GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid git -C "$sandbox/repo" commit-tree "$tree" -p "$initial") || return 1
	# Git retains missing worktrees. They must not poison another tree's hold.
	git -C "$sandbox/repo" worktree add -q -b feature/missing-gh37806 "$sandbox/missing" "$initial" || return 1
	mv "$sandbox/missing" "$sandbox/moved" || return 1
	git -C "$sandbox/repo" worktree add -q -b feature/checkpoint-gh37806 "$sandbox/checkpoint" "$ahead" || return 1
	: >"$SEALED_TEST_CALLS"
	_dlw_precreate_worktree 37806 "$sandbox/repo" && return 1
	[[ "$_DLW_PRECREATE_FAILURE_REASON" == worktree_reuse_sealed_generation && -d "$sandbox/checkpoint" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	_dlw_sealed_hold_active "$sandbox/repo" 37806 "$repo_slug" || return 1
	# Direct dispatch must skip before metadata/dedup can claim or spend a slot.
	_dispatch_load_and_validate_metadata() { return 99; }
	dispatch_with_dedup 37806 "$repo_slug" title issue user "$sandbox/repo" prompt || rc=$?
	[[ "$rc" == 1 ]] || return 1
	# The deterministic pre-publication abort releases its exact claim without
	# requiring a queued-ownership rollback that never occurred.
	local _claim_comment_id=123
	_rollback_prelaunch_ownership() { return 1; }
	gh() { printf '%s\n' "$*" >>"$sandbox/gh-calls"; return 0; }
	_release_dispatch_claim_on_abort 37806 "$repo_slug" user worker_launch_rc_2:worktree_reuse_sealed_generation || return 1
	[[ -z "$_claim_comment_id" ]] || return 1
	grep -q -- '--method DELETE' "$sandbox/gh-calls" || return 1
	# Normal default-branch traffic cannot re-arm the same ahead checkpoint.
	local unrelated=""
	unrelated=$(printf 'unrelated\n' | GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid git -C "$sandbox/repo" commit-tree "$tree" -p "$initial") || return 1
	git -C "$sandbox/repo" update-ref refs/remotes/origin/main "$unrelated" || return 1
	_dlw_sealed_hold_active "$sandbox/repo" 37806 "$repo_slug" || return 1
	# Advancing the default to include the checkpoint invalidates the hold.
	git -C "$sandbox/repo" update-ref refs/remotes/origin/main "$ahead" || return 1
	_dlw_sealed_hold_active "$sandbox/repo" 37806 "$repo_slug" && return 1
	# Dirty and ignored files are never auto-removed; only the sentinel may be
	# ignored. Clearing dirt wakes the candidate without a time-based retry.
	printf 'valuable\n' >"$sandbox/checkpoint/untracked"
	_dlw_select_issue_worktree "$sandbox/repo" 37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	_dlw_sealed_hold_active "$sandbox/repo" 37806 "$repo_slug" || return 1
	rm "$sandbox/checkpoint/untracked"
	_dlw_sealed_hold_active "$sandbox/repo" 37806 "$repo_slug" && return 1
	# A live owner/process (guard refusal) and an open PR both preserve source.
	SEALED_TEST_PRS='[[{"head":{"sha":"other","ref":"feature/checkpoint-gh37806","repo":{"full_name":"owner/repo"}}}]]'
	_dlw_retire_empty_sealed "$sandbox/checkpoint" feature/checkpoint-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == open_pr && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	SEALED_TEST_PRS='[[]]'
	SEALED_TEST_UPSTREAM_PRS="[[{\"head\":{\"sha\":\"$ahead\",\"ref\":\"another-name\"}}]]"
	_dlw_retire_empty_sealed "$sandbox/checkpoint" feature/checkpoint-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == open_pr && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	SEALED_TEST_UPSTREAM_PRS='invalid'
	_dlw_retire_empty_sealed "$sandbox/checkpoint" feature/checkpoint-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == evidence_unavailable && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	SEALED_TEST_UPSTREAM_PRS='[[]]' SEALED_TEST_REMOVE_ALLOWED=0
	_dlw_retire_empty_sealed "$sandbox/checkpoint" feature/checkpoint-gh37806 "$repo_slug" && return 1
	[[ -d "$sandbox/checkpoint" && "$_DLW_SEALED_REASON" == guarded_retirement_refused ]] || return 1
	# A silent classification failure alongside a sealed candidate still logs.
	git -C "$sandbox/repo" worktree add -q -b feature/unknown-gh37806 "$sandbox/unknown" "$initial" || return 1
	_dlw_classify_reuse_candidate() {
		local path="$1"
		[[ "$path" != "$sandbox/unknown" ]] || return 1
		printf 'sealed\n'
		return 0
	}
	_dlw_select_issue_worktree "$sandbox/repo" 37806 "$repo_slug" && return 1
	[[ "$_DLW_REUSE_REFUSAL" == worktree_reuse_evidence_unavailable ]] || return 1
	grep -q 'worktree_reuse_evidence_unavailable.*sealed=1 unavailable=1' "$LOGFILE" || return 1
	local sealed_log=""
	sealed_log=$(grep 'path_class=sealed_issue_generation' "$LOGFILE" || true)
	[[ "$sealed_log" != *"$sandbox"* ]] || return 1
	return 0
)
if test_sealed_generation_recovery; then
	pass "sealed empty generation retires and creates fresh; unpublished/dirty checkpoints hold before claim and deterministic refusal releases claim"
else
	fail "sealed generation recovery and state-aware preclaim hold"
fi

test_sealed_evidence_fences() (
	local stored_record='{"task":{"issue":"99","repo":"owner/repo"}}' python_rc=0
	local legacy_branch='feature/gh37806'
	python3() { printf '%s\n' "$stored_record"; return "$python_rc"; }
	git() { printf '%s\n' "$legacy_branch"; return 0; }
	[[ -z "$(_dlw_classify_sealed_candidate /fixture 37806 owner/repo)" ]] || return 1
	stored_record='{"task":{"issue":"37806","repo":"other/repo"}}'
	[[ -z "$(_dlw_classify_sealed_candidate /fixture 37806 owner/repo)" ]] || return 1
	stored_record='{"task":{"issue":"37806","repo":"owner/repo"}}'
	[[ "$(_dlw_classify_sealed_candidate /fixture 37806 owner/repo)" == sealed ]] || return 1
	python_rc=3
	[[ "$(_dlw_classify_sealed_candidate /fixture 37806 owner/repo)" == sealed ]] || return 1
	legacy_branch='feature/gh37806-other-task'
	[[ -z "$(_dlw_classify_sealed_candidate /fixture 37806 owner/repo)" ]] || return 1
	# A clean snapshot after a dirty refusal must not acquire a permanent hold.
	export AIDEVOPS_DISPATCH_SEALED_HOLD_DIR="${TMP}/sealed-fences"
	local LOGFILE="${TMP}/sealed-fences.log" snapshot_value=clean file=""
	_dlw_sealed_snapshot() { printf '%s\n' "$snapshot_value"; return 0; }
	_dlw_sealed_hold_record /fixture 37806 owner/repo dirty dirty && return 1
	file=$(_dlw_sealed_hold_file 37806 owner/repo)
	[[ ! -e "$file" ]] || return 1
	snapshot_value=dirty
	_dlw_sealed_hold_record /fixture 37806 owner/repo dirty dirty || return 1
	_dlw_sealed_hold_record /fixture 37806 owner/repo dirty dirty || return 1
	[[ "$(wc -l <"$LOGFILE" | tr -d ' ')" == 1 ]] || return 1
	_dlw_sealed_hold_active /fixture 37806 owner/repo || return 1
	snapshot_value=clean
	_dlw_sealed_hold_active /fixture 37806 owner/repo && return 1
	# Missing origin/HEAD is cacheable evidence, never permission for removal.
	source "${SCRIPTS_DIR}/pulse-dispatch-sealed-worktree.sh"
	git() {
		local operation="${3:-}"
		case "$operation" in
		worktree) printf 'worktree %s\nHEAD abc\nbranch refs/heads/feature/gh37806\n' "$TMP" ;;
		rev-parse) [[ "${4:-}" != --verify ]] || return 1; printf 'abc\n' ;;
		status) printf '?? valuable\n' ;;
		-c) [[ "${5:-}" == status ]] || return 1; printf '?? valuable\n' ;;
		hash-object) command -p git hash-object --stdin; return $? ;;
		*) return 1 ;;
		esac
		return 0
	}
	_dlw_classify_reuse_candidate() { printf 'sealed\n'; return 0; }
	[[ -n "$(_dlw_sealed_snapshot /fixture 37806 owner/repo)" ]] || return 1
	# A failed or partial enumeration is not proof that no generation exists.
	eval "$(awk '/^_dlw_select_issue_worktree\(\) \{/,/^}$/ { print }' "${SCRIPTS_DIR}/pulse-dispatch-worker-systemd.sh")"
	local partial_output="" selection_rc=0
	git() { printf '%s' "$partial_output"; return 1; }
	_dlw_select_issue_worktree /fixture 37806 owner/repo || selection_rc=$?
	[[ "$selection_rc" == 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_evidence_unavailable ]] || return 1
	partial_output=$'worktree /fixture\nbranch refs/heads/feature/gh37806\n'
	selection_rc=0
	_dlw_select_issue_worktree /fixture 37806 owner/repo || selection_rc=$?
	[[ "$selection_rc" == 2 && -z "$_DLW_REUSE_PATH" ]] || return 1
	return 0
)
if test_sealed_evidence_fences; then
	pass "sealed identity, refusal/snapshot race, diagnostic dedup and missing-default evidence fences"
else
	fail "sealed identity and snapshot evidence fences"
fi

test_rejected_head_reuse_fence() (
	# GH#38355: real Git state; only GitHub and lifecycle classification are stubbed.
	local sandbox="${TMP}/rejected-head" repo_slug="owner/repo" tree="" initial="" rejected="" extra=""
	local branch="feature/auto-20261010-095500-gh38355" rc=0
	local LOGFILE="$sandbox/diagnostic.log" GH_CALLS="$sandbox/gh-calls"
	mkdir -p "$sandbox/repo" || return 1
	unset -f git # the file-level git stub would hide real repository state
	unset _PULSE_DISPATCH_WORKER_SYSTEMD_LOADED
	source "${SCRIPTS_DIR}/pulse-dispatch-worker-systemd.sh"
	_dlw_classify_reuse_candidate() { printf 'legacy\n'; return 0; }
	local pr_state="closed" merged_at="null" pr_sha="" gh_rc=0
	gh() {
		printf '%s\n' "$*" >>"$GH_CALLS"
		[[ "$gh_rc" -eq 0 ]] || return "$gh_rc"
		printf '[{"number":905,"state":"%s","merged_at":%s,"head":{"ref":"%s","sha":"%s","repo":{"full_name":"owner/repo"}}}]\n' \
			"$pr_state" "$merged_at" "$branch" "$pr_sha"
		return 0
	}
	git -C "$sandbox/repo" init -q || return 1
	tree=$(git -C "$sandbox/repo" mktree </dev/null) || return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	initial=$(printf 'initial\n' | git -C "$sandbox/repo" commit-tree "$tree") || return 1
	rejected=$(printf 'rejected checkpoint\n' | git -C "$sandbox/repo" commit-tree "$tree" -p "$initial") || return 1
	git -C "$sandbox/repo" update-ref refs/remotes/origin/main "$initial" || return 1
	git -C "$sandbox/repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main || return 1
	git -C "$sandbox/repo" worktree add -q -b "$branch" "$sandbox/wt" "$rejected" || return 1
	pr_sha="$rejected"
	# A maintainer-closed, unmerged draft at the exact head is skipped, not reset.
	_dlw_select_issue_worktree "$sandbox/repo" 38355 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_PATH" ]] || return 1
	grep -q 'WORKTREE_REUSE_REJECTED_HEAD issue=#38355 pr=#905 class=legacy action=fresh_branch_from_default' "$LOGFILE" || return 1
	[[ "$(git -C "$sandbox/wt" rev-parse HEAD)" == "$rejected" ]] || return 1
	grep -q "pulls?state=all&head=owner:${branch}" "$GH_CALLS" || return 1
	# Later local commits on the rejected head are still rejected, and preserved.
	extra=$(printf 'resumed\n' | git -C "$sandbox/repo" commit-tree "$tree" -p "$rejected") || return 1
	git -C "$sandbox/wt" reset -q --hard "$extra" || return 1
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 38355 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && "$(git -C "$sandbox/wt" rev-parse HEAD)" == "$extra" ]] || return 1
	# An open PR, a merged PR, no PR or unreadable evidence keeps same-runner resume.
	local case_state="" case_merged="" case_rc=""
	for case_state in open:null:0 closed:'"2026-10-11T00:00:00Z"':0 none:null:0 closed:null:1; do
		IFS=: read -r pr_state case_merged case_rc <<<"$case_state"
		merged_at="$case_merged" gh_rc="$case_rc"
		[[ "$pr_state" != none ]] || pr_sha="0000000000000000000000000000000000000000"
		rc=0
		_dlw_select_issue_worktree "$sandbox/repo" 38355 "$repo_slug" || rc=$?
		[[ "$rc" -eq 0 && "$_DLW_REUSE_PATH" == "$sandbox/wt" ]] || return 1
	done
	grep -q 'reuse_rejected_head_unverified' "$LOGFILE" || return 1
	# Zero-ahead trees restart from the default anyway and spend no rejected-head
	# read. The exact-head delivery lookup (GH#41499) still runs: a receipt-free
	# merged zero-ahead head must start fresh (GH#41692).
	git -C "$sandbox/wt" reset -q --hard "$initial" || return 1
	: >"$GH_CALLS"
	pr_state="closed" merged_at="null" pr_sha="$initial" gh_rc=0
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 38355 "$repo_slug" || rc=$?
	[[ "$rc" -eq 0 ]] || return 1
	! grep -q 'pulls?state=all&head=' "$GH_CALLS" || return 1
	return 0
)
if test_rejected_head_reuse_fence; then
	pass "closed unmerged PR head is never resumed; open/merged/no-PR/unverified keep same-runner resume"
else
	fail "rejected-head reuse fence (GH#38355)"
fi

test_sealed_rejected_head_skips_hold() (
	# GH#42448: a sealed dirty/unpublished generation on a closed-unmerged PR head
	# must be skipped (preserved intact) so dispatch starts a fresh branch instead
	# of recording a 24h sealed hold.
	local sandbox="${TMP}/sealed-rejected-head" repo_slug="owner/repo" tree="" initial="" rejected=""
	local branch="feature/auto-20261210-054500-gh42448" rc=0 hold_file=""
	local LOGFILE="$sandbox/diagnostic.log" GH_CALLS="$sandbox/gh-calls"
	export AIDEVOPS_DISPATCH_SEALED_HOLD_DIR="$sandbox/holds"
	mkdir -p "$sandbox/repo" || return 1
	unset -f git
	unset _PULSE_DISPATCH_WORKER_SYSTEMD_LOADED
	source "${SCRIPTS_DIR}/pulse-dispatch-worker-systemd.sh"
	_dlw_classify_reuse_candidate() { printf 'sealed\n'; return 0; }
	_dlw_head_is_merged_pr() { return 1; }
	local pr_state="closed" merged_at="null" pr_sha="" gh_rc=0
	gh() {
		printf '%s\n' "$*" >>"$GH_CALLS"
		[[ "$gh_rc" -eq 0 ]] || return "$gh_rc"
		printf '[{"number":906,"state":"%s","merged_at":%s,"head":{"ref":"%s","sha":"%s","repo":{"full_name":"owner/repo"}}}]\n' \
			"$pr_state" "$merged_at" "$branch" "$pr_sha"
		return 0
	}
	git -C "$sandbox/repo" init -q || return 1
	tree=$(git -C "$sandbox/repo" mktree </dev/null) || return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	initial=$(printf 'initial\n' | git -C "$sandbox/repo" commit-tree "$tree") || return 1
	rejected=$(printf 'conflict route closed head\n' | git -C "$sandbox/repo" commit-tree "$tree" -p "$initial") || return 1
	git -C "$sandbox/repo" update-ref refs/remotes/origin/main "$initial" || return 1
	git -C "$sandbox/repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main || return 1
	git -C "$sandbox/repo" worktree add -q -b "$branch" "$sandbox/wt" "$rejected" || return 1
	pr_sha="$rejected"
	hold_file=$(_dlw_sealed_hold_file 42448 "$repo_slug") || return 1

	# 1. Sealed + dirty + closed-unmerged PR head -> skip (rc=1), preserve dirt, no hold.
	printf 'dirty artifact\n' >"$sandbox/wt/untracked-work.txt"
	_dlw_select_issue_worktree "$sandbox/repo" 42448 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_PATH" && -z "$_DLW_REUSE_REFUSAL" ]] || return 1
	[[ -f "$sandbox/wt/untracked-work.txt" && "$(git -C "$sandbox/wt" rev-parse HEAD)" == "$rejected" ]] || return 1
	[[ ! -e "$hold_file" ]] || return 1
	grep -q 'WORKTREE_REUSE_REJECTED_HEAD issue=#42448 pr=#906 class=sealed action=fresh_branch_from_default' "$LOGFILE" || return 1

	# 2. Sealed + clean unpublished commit + closed-unmerged PR head -> skip (rc=1), no hold.
	rm -f "$sandbox/wt/untracked-work.txt"
	: >"$LOGFILE"
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 42448 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_PATH" && -z "$_DLW_REUSE_REFUSAL" ]] || return 1
	[[ -d "$sandbox/wt" && "$(git -C "$sandbox/wt" rev-parse HEAD)" == "$rejected" ]] || return 1
	[[ ! -e "$hold_file" ]] || return 1
	grep -q 'WORKTREE_REUSE_REJECTED_HEAD issue=#42448 pr=#906 class=sealed action=fresh_branch_from_default' "$LOGFILE" || return 1

	# 3. Sealed + dirty + open PR on same branch -> still refuses and records hold.
	printf 'dirty artifact\n' >"$sandbox/wt/untracked-work.txt"
	pr_state="open" merged_at="null" gh_rc=0
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 42448 "$repo_slug" || rc=$?
	[[ "$rc" -eq 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_sealed_generation && -f "$hold_file" ]] || return 1
	rm -f "$hold_file"

	# 4. Sealed + dirty + unreadable PR list -> still refuses and records hold.
	pr_state="closed" merged_at="null" gh_rc=1
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 42448 "$repo_slug" || rc=$?
	[[ "$rc" -eq 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_sealed_generation && -f "$hold_file" ]] || return 1
	grep -q 'reuse_rejected_head_unverified' "$LOGFILE" || return 1
	rm -f "$hold_file"

	# 5. Sealed + dirty + zero-ahead (HEAD == initial) -> still refuses, no PR lookup.
	git -C "$sandbox/wt" reset -q --hard "$initial" || return 1
	: >"$GH_CALLS"
	pr_state="closed" merged_at="null" pr_sha="$initial" gh_rc=0
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 42448 "$repo_slug" || rc=$?
	[[ "$rc" -eq 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_sealed_generation && -f "$hold_file" ]] || return 1
	! grep -q 'pulls?state=all&head=' "$GH_CALLS" || return 1
	return 0
)
if test_sealed_rejected_head_skips_hold; then
	pass "sealed dirty/unpublished generation on closed-unmerged PR head skips hold and starts fresh; open/unverified/zero-ahead still hold (GH#42448)"
else
	fail "sealed rejected-head skip fence (GH#42448)"
fi

test_retiring_container_does_not_block_fresh_launch() (
	# GH#41374: real Git state; only lifecycle classification is stubbed.
	local sandbox="${TMP}/retiring-container" repo_slug="owner/repo" rc=0
	local branch="feature/auto-20261204-081300-gh41374"
	local LOGFILE="$sandbox/diagnostic.log" CLASSIFY_CALLS="$sandbox/classify-calls"
	mkdir -p "$sandbox/repo" "$sandbox/.lifecycle-retire-abc123" || return 1
	unset -f git # the file-level git stub would hide real repository state
	unset _PULSE_DISPATCH_WORKER_SYSTEMD_LOADED
	source "${SCRIPTS_DIR}/pulse-dispatch-worker-systemd.sh"
	local classify_mode="unavailable"
	_dlw_classify_reuse_candidate() {
		printf '%s\n' "$1" >>"$CLASSIFY_CALLS"
		case "$classify_mode" in
		unavailable) return 1 ;;
		excluded) return 0 ;;
		esac
		return 1
	}
	git -C "$sandbox/repo" init -q || return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	git -C "$sandbox/repo" commit -q --allow-empty -m initial || return 1
	git -C "$sandbox/repo" worktree add -q -b "$branch" "$sandbox/.lifecycle-retire-abc123/tree" || return 1
	: >"$CLASSIFY_CALLS"
	# The staging container is excluded before classification: no refusal, no read.
	_dlw_select_issue_worktree "$sandbox/repo" 41374 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_REFUSAL" && -z "$_DLW_REUSE_PATH" ]] || return 1
	[[ ! -s "$CLASSIFY_CALLS" ]] || return 1
	grep -q 'WORKTREE_REUSE_RETIRING_CONTAINER issue=#41374' "$LOGFILE" || return 1
	# A live tree whose evidence is unavailable still refuses; never first-match.
	git -C "$sandbox/repo" worktree add -q -b "${branch}-live" "$sandbox/live-gh41374" || return 1
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 41374 "$repo_slug" || rc=$?
	[[ "$rc" -eq 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_evidence_unavailable ]] || return 1
	# A generation-excluded tree (not open at its own path) is skipped, not refused.
	classify_mode="excluded"
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 41374 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_REFUSAL" ]] || return 1
	# A delivered merged-partial head needs no classification to be skipped.
	classify_mode="unavailable"
	_dlw_reuse_head_delivered() { [[ "$1" == "$sandbox/live-gh41374" ]]; return $?; }
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 41374 "$repo_slug" "${branch}-live"$'\t'"deadbeef" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_REFUSAL" ]] || return 1
	grep -q "WORKTREE_REUSE_MERGED_PARTIAL issue=#41374 branch=${branch}-live action=fresh_branch_from_base" "$LOGFILE" || return 1
	return 0
)
if test_retiring_container_does_not_block_fresh_launch; then
	pass "retiring container and closed generation are excluded from reuse; unclassifiable live trees still refuse"
else
	fail "retiring container / excluded generation must not block a fresh launch (GH#41374)"
fi

test_unenrolled_sealed_generation_does_not_refuse() (
	# GH#42771: a sealed generation whose readable lifecycle record has no task
	# identity is excluded from reuse (preserved), not an evidence gap.
	local sandbox="${TMP}/unenrolled-sealed" repo_slug="owner/repo" rc=0
	local LOGFILE="$sandbox/diagnostic.log" status_rc=0
	local stored_record='{"creator_run":"","manager":"owner-cgroup","launch":{"reason":"owner-descendant-evidence-unavailable"}}'
	mkdir -p "$sandbox/repo" || return 1
	unset -f git
	unset _PULSE_DISPATCH_WORKER_SYSTEMD_LOADED
	source "${SCRIPTS_DIR}/pulse-dispatch-worker-systemd.sh"
	python3() { [[ "${2:-}" == status ]] || return 1; printf '%s\n' "$stored_record"; return "$status_rc"; }
	# Mirror the reuse-status "sealed" branch without the lifecycle registry.
	_dlw_classify_reuse_candidate() { _dlw_classify_sealed_candidate "$1" "$2" "$3"; return $?; }
	git -C "$sandbox/repo" init -q || return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	git -C "$sandbox/repo" commit -q --allow-empty -m initial || return 1
	git -C "$sandbox/repo" worktree add -q -b chore/gh42771-secondary "$sandbox/secondary" || return 1
	printf 'preserved\n' >"$sandbox/secondary/untracked-work.txt" || return 1
	[[ -z "$(_dlw_classify_sealed_candidate "$sandbox/secondary" 42771 "$repo_slug")" ]] || return 1
	_dlw_select_issue_worktree "$sandbox/repo" 42771 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_REFUSAL" && -z "$_DLW_REUSE_PATH" ]] || return 1
	[[ -f "$sandbox/secondary/untracked-work.txt" ]] || return 1
	grep -q 'worktree_reuse_evidence_unavailable' "$LOGFILE" && return 1
	grep -q 'WORKTREE_REUSE_UNENROLLED_SEALED issue=#42771 action=exclude_from_reuse' "$LOGFILE" || return 1
	grep -q "$sandbox" "$LOGFILE" && return 1
	# A null task identity is the same positive evidence.
	stored_record='{"task":{"issue":null,"repo":"owner/repo"}}'
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 42771 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_REFUSAL" ]] || return 1
	# Malformed records and failed reads remain unavailable evidence.
	local bad=""
	for bad in 'not-json' '[]' '{"task":"42771"}'; do
		stored_record="$bad"
		rc=0
		_dlw_select_issue_worktree "$sandbox/repo" 42771 "$repo_slug" || rc=$?
		[[ "$rc" -eq 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_evidence_unavailable ]] || return 1
	done
	stored_record='{}'
	status_rc=1
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 42771 "$repo_slug" || rc=$?
	[[ "$rc" -eq 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_evidence_unavailable ]] || return 1
	return 0
)
if test_unenrolled_sealed_generation_does_not_refuse; then
	pass "sealed generation without task identity is excluded and preserved, not refused; malformed/failed records still refuse (GH#42771)"
else
	fail "unenrolled sealed generation must not refuse a fresh launch (GH#42771)"
fi

test_precreate_failure_streak_escalates_once() (
	# GH#41374: the same pre-creation failure repeating for one issue escalates once.
	local issue=41374 repo="owner/repo" streak_log="${TMP}/streak.log" file="" count=0
	local LOGFILE="$streak_log"
	: >"$LOGFILE"
	rm -rf "$AIDEVOPS_DISPATCH_PRECREATE_STREAK_DIR"
	_dlw_precreate_streak_record "$issue" "$repo" worktree_reuse_evidence_unavailable
	_dlw_precreate_streak_record "$issue" "$repo" worktree_reuse_evidence_unavailable
	[[ "$_DLW_PRECREATE_STREAK_COUNT" == 2 ]] || return 1
	! grep -q WORKTREE_PRECREATION_REPEATED "$LOGFILE" || return 1
	_dlw_precreate_streak_record "$issue" "$repo" worktree_reuse_evidence_unavailable
	[[ "$_DLW_PRECREATE_STREAK_COUNT" == 3 ]] || return 1
	_dlw_precreate_streak_record "$issue" "$repo" worktree_reuse_evidence_unavailable
	count=$(grep -c 'WORKTREE_PRECREATION_REPEATED issue=#41374 repo=owner/repo reason=worktree_reuse_evidence_unavailable attempts=3' "$LOGFILE") || true
	[[ "$count" == 1 && "$_DLW_PRECREATE_STREAK_COUNT" == 4 ]] || return 1
	# A different reason restarts the streak; a ready worktree clears it.
	_dlw_precreate_streak_record "$issue" "$repo" worktree_owner_unavailable
	[[ "$_DLW_PRECREATE_STREAK_COUNT" == 1 ]] || return 1
	file=$(_dlw_precreate_streak_file "$issue" "$repo") || return 1
	[[ -f "$file" ]] || return 1
	_dlw_precreate_streak_reset "$issue" "$repo"
	[[ ! -e "$file" ]] || return 1
	# Past the threshold the report names its own reason and still skips dispatch.
	_DLW_PRECREATE_FAILURE_REASON=worktree_reuse_evidence_unavailable
	_dlw_report_precreate_failure "$issue" "$repo" || true
	_dlw_report_precreate_failure "$issue" "$repo" || true
	_dlw_report_precreate_failure "$issue" "$repo" || true
	[[ "$_DLW_LAST_PRE_RUNTIME_FAILURE" == worktree_precreation_repeated ]] || return 1
	# A differently classified failure breaks the streak: later failures are not consecutive.
	_DLW_PRECREATE_FAILURE_REASON=worktree_reuse_sealed_generation
	_dlw_report_precreate_failure "$issue" "$repo" || true
	_DLW_PRECREATE_FAILURE_REASON=worktree_reuse_evidence_unavailable
	_dlw_report_precreate_failure "$issue" "$repo" || true
	[[ "$_DLW_LAST_PRE_RUNTIME_FAILURE" == worktree_precreation_failed ]] || return 1
	return 0
)
if test_precreate_failure_streak_escalates_once; then
	pass "repeated same-reason pre-creation failure escalates once and reports under its own reason"
else
	fail "repeated pre-creation failure escalation (GH#41374)"
fi

test_delivered_tree_retired_on_fresh_creation() (
	# GH#41730: a clean, delivered same-issue tree skipped by the selector is
	# retired through the guarded remove before the fresh tree is created. Real
	# Git state; only classification, GitHub and the guarded removal are stubbed.
	local sandbox="${TMP}/delivered-retire" repo_slug="owner/repo" issue=41730 rc=0
	mkdir -p "$sandbox/helpers" "$sandbox/repo" || return 1
	local SCRIPT_DIR="$sandbox/helpers"
	local LOGFILE="$sandbox/diagnostic.log" CALLS="$sandbox/calls"
	export DELIVERED_TEST_CALLS="$CALLS" DELIVERED_TEST_MODE=allow STUB_WT_SUCCESS_PATH="$sandbox/fresh"
	eval "$(awk '/^_dlw_precreate_worktree\(\) \{/,/^}$/ { print }' "${SCRIPTS_DIR}/pulse-dispatch-worker-launch-worktree.sh")"
	git() { command -p git "$@"; return $?; }
	timeout_sec() { local secs="$1"; shift; timeout "$secs" "$@"; return $?; }
	unset _PULSE_DISPATCH_WORKER_SYSTEMD_LOADED
	source "${SCRIPTS_DIR}/pulse-dispatch-worker-systemd.sh"
	_dlw_classify_reuse_candidate() { printf 'legacy\n'; return 0; }
	_dlw_restore_worktree_deps() { return 0; }
	local merged_sha=""
	gh() {
		case "$*" in
		*"/commits/"*"/pulls?"*)
			printf '[[{"merged_at":"2026-12-06T00:00:00Z","body":"Resolves #%s","head":{"sha":"%s","repo":{"full_name":"owner/repo"}},"base":{"repo":{"full_name":"owner/repo"}}}]]\n' "$issue" "$merged_sha" ;;
		*) printf '[[]]\n' ;;
		esac
		return 0
	}
	cat >"$SCRIPT_DIR/worktree-helper.sh" <<'DELIVERED_HELPER'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$DELIVERED_TEST_CALLS"
if [[ "$1" == remove ]]; then
	case "$DELIVERED_TEST_MODE" in
	refuse) printf '[worker-lifecycle] retirement-refused status=refused detail=live-owner\n' >&2; exit 1 ;;
	hang) exec sleep 10 ;;
	esac
	command -p git -C "$2" worktree remove "$2" || exit 1
	printf '{"status":"retired"}\n'
else
	mkdir -p "$STUB_WT_SUCCESS_PATH"
	printf 'Created worktree at %s\n' "$STUB_WT_SUCCESS_PATH"
fi
DELIVERED_HELPER
	chmod +x "$SCRIPT_DIR/worktree-helper.sh"
	git -C "$sandbox/repo" init -q || return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	git -C "$sandbox/repo" commit -q --allow-empty -m initial || return 1
	git -C "$sandbox/repo" commit -q --allow-empty -m delivered || return 1
	merged_sha=$(git -C "$sandbox/repo" rev-parse HEAD) || return 1
	git -C "$sandbox/repo" checkout -q -b main-base HEAD~1 || return 1
	local n=0 wt=""
	_new_delivered_tree() {
		n=$((n + 1))
		wt="$sandbox/delivered-$n"
		git -C "$sandbox/repo" worktree add -q -b "feature/auto-2026120700000${n}-gh${issue}" "$wt" "$merged_sha" || return 1
		: >"$CALLS"
		return 0
	}
	# Positive: retired first, then the fresh tree is created.
	_new_delivered_tree || return 1
	_dlw_precreate_worktree "$issue" "$sandbox/repo" || return 1
	[[ ! -d "$wt" && "$_DLW_WORKTREE_PATH" == "$sandbox/fresh" ]] || return 1
	[[ "$(tr '\n' ' ' <"$CALLS")" == 'remove add ' ]] || return 1
	grep -q "WORKTREE_DELIVERED_RETIRED issue=#${issue} " "$LOGFILE" || return 1
	# Negative: a guard refusal (live owner, no registry record) keeps the tree,
	# is logged, and never blocks the new dispatch.
	_new_delivered_tree || return 1
	DELIVERED_TEST_MODE=refuse
	_dlw_precreate_worktree "$issue" "$sandbox/repo" || return 1
	[[ -d "$wt" && "$_DLW_WORKTREE_PATH" == "$sandbox/fresh" ]] || return 1
	[[ "$(tr '\n' ' ' <"$CALLS")" == 'remove add ' ]] || return 1
	grep -q "WORKTREE_DELIVERED_RETIRE_REFUSED issue=#${issue} .*retirement-refused" "$LOGFILE" || return 1
	git -C "$sandbox/repo" worktree remove --force "$wt" || return 1
	# Negative: a hanging removal is cut off at the budget; dispatch continues.
	_new_delivered_tree || return 1
	DELIVERED_TEST_MODE=hang
	local start="$SECONDS"
	AIDEVOPS_DISPATCH_DELIVERED_RETIRE_TIMEOUT=1 _dlw_precreate_worktree "$issue" "$sandbox/repo" || return 1
	[[ $((SECONDS - start)) -lt 6 && -d "$wt" && "$_DLW_WORKTREE_PATH" == "$sandbox/fresh" ]] || return 1
	grep -q "WORKTREE_DELIVERED_RETIRE_REFUSED issue=#${issue} .*rc=124" "$LOGFILE" || return 1
	git -C "$sandbox/repo" worktree remove --force "$wt" || return 1
	# Negative: dirty or post-merge work is never recorded for retirement.
	_new_delivered_tree || return 1
	_DLW_DELIVERED_SKIPPED_TREES=""
	printf 'work\n' >"$wt/uncommitted.txt"
	_dlw_reuse_head_delivered "$wt" "feature/auto-20261207000004-gh${issue}" "" "$repo_slug" "$issue" && return 1
	[[ -z "$_DLW_DELIVERED_SKIPPED_TREES" ]] || return 1
	rm "$wt/uncommitted.txt"
	git -C "$wt" commit -q --allow-empty -m "post-merge work" || return 1
	_dlw_reuse_head_delivered "$wt" "feature/auto-20261207000004-gh${issue}" "" "$repo_slug" "$issue" && return 1
	[[ -z "$_DLW_DELIVERED_SKIPPED_TREES" ]] || return 1
	# Idempotent: an already-absent recorded path is skipped without a helper call.
	: >"$CALLS"
	_DLW_DELIVERED_SKIPPED_TREES="${sandbox}/gone"$'\t'"feature/gone-gh${issue}"$'\n'
	_dlw_retire_delivered_skipped_trees "$issue" "$sandbox/repo" || return 1
	[[ ! -s "$CALLS" ]] || return 1
	return 0
)
if test_delivered_tree_retired_on_fresh_creation; then
	pass "delivered previous tree is retired before fresh creation; refusal/timeout never block; dirty or post-merge trees are never recorded"
else
	fail "delivered previous-attempt tree retirement (GH#41730)"
fi

test_sealed_python_uv_ignored_artifacts() (
	local sandbox="" repo_slug="owner/repo" entry=""
	sandbox=$(mktemp -d) || return 1
	trap 'rm -rf "$sandbox"' EXIT
	mkdir -p "$sandbox/bin" "$sandbox/repo"
	local SCRIPT_DIR="$sandbox/bin" LOGFILE="$sandbox/pulse.log"
	local PATH="$SCRIPT_DIR:$PATH"
	export PATH SEALED_PY_CALLS="$sandbox/calls.log"
	: >"$LOGFILE"
	: >"$SEALED_PY_CALLS"
	git() { command -p git "$@"; return $?; }
	cat >"$SCRIPT_DIR/gh" <<'PY_SEALED_GH'
#!/usr/bin/env bash
case "$*" in
"api repos/owner/repo") printf '%s\n' '{"fork":false}' ;;
"api --paginate --slurp repos/owner/repo/pulls?state=open&per_page=100") printf '[[]]\n' ;;
*) exit 1 ;;
esac
PY_SEALED_GH
	chmod +x "$SCRIPT_DIR/gh"
	source "${SCRIPTS_DIR}/pulse-dispatch-sealed-worktree.sh"
	_DLW_SYSTEMD_MODULE_DIR="$SCRIPTS_DIR"
	cat >"$SCRIPT_DIR/worktree-helper.sh" <<'PY_SEALED_HELPER'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$SEALED_PY_CALLS"
command -p git -C "$2" worktree remove --force "$2" || exit 1
printf '{"status":"retired"}\n'
PY_SEALED_HELPER
	chmod +x "$SCRIPT_DIR/worktree-helper.sh"
	# Positive: ignored Python/uv caches and gitignored uv.lock at root or nested.
	for entry in '!! .venv/' '!! .venv/pyvenv.cfg' '!! services/api/.venv/bin/python' \
		'!! __pycache__/mod.cpython-312.pyc' '!! pkg/__pycache__/' \
		'!! .pytest_cache/v/cache/lastfailed' '!! services/api/.mypy_cache/3.12/mod.meta.json' \
		'!! .ruff_cache/0.8.0/files' '!! app.egg-info/PKG-INFO' '!! src/app.egg-info/PKG-INFO' \
		'!! uv.lock' '!! services/api/uv.lock'; do
		_dlw_is_ignored_runtime_artifact "$entry" || return 1
	done
	# Negative: untracked/tracked entries, bare files, empty-prefix .egg-info, non-dot venv, secrets.
	for entry in '?? .venv/' '?? uv.lock' ' M uv.lock' '!! .venv' '!! __pycache__' \
		'!! .egg-info/PKG-INFO' '!! a/.egg-info/PKG-INFO' '!! src/app.egg-info' \
		'!! uv.lock.bak' '!! my_uv.lock' '!! venv/bin/python' '!! .env.local' '!! scratch/output.txt'; do
		_dlw_is_ignored_runtime_artifact "$entry" && return 1
	done
	# End-to-end: zero-ahead sealed Python/uv worktree retires cleanly when only ignored artifacts exist.
	git -C "$sandbox/repo" init -q || return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	printf '.venv/\n__pycache__/\n.pytest_cache/\n.mypy_cache/\n.ruff_cache/\n*.egg-info/\nuv.lock\n.env.local\n' >"$sandbox/repo/.gitignore"
	git -C "$sandbox/repo" add .gitignore && git -C "$sandbox/repo" commit -q -m initial || return 1
	local head_sha=""
	head_sha=$(git -C "$sandbox/repo" rev-parse HEAD) || return 1
	git -C "$sandbox/repo" update-ref refs/remotes/origin/main "$head_sha" || return 1
	git -C "$sandbox/repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main || return 1
	git -C "$sandbox/repo" worktree add -q -b feature/auto-gh42650 "$sandbox/pywt" "$head_sha" || return 1
	mkdir -p "$sandbox/pywt/.venv/bin" "$sandbox/pywt/pkg/__pycache__" "$sandbox/pywt/.pytest_cache" "$sandbox/pywt/src/app.egg-info"
	printf 'home = /usr/bin\n' >"$sandbox/pywt/.venv/pyvenv.cfg"
	printf 'pyc\n' >"$sandbox/pywt/pkg/__pycache__/mod.cpython-312.pyc"
	printf 'cache\n' >"$sandbox/pywt/.pytest_cache/README.md"
	printf 'Name: app\n' >"$sandbox/pywt/src/app.egg-info/PKG-INFO"
	printf 'version = 1\n' >"$sandbox/pywt/uv.lock"
	# Ignored non-cache secret still blocks retirement.
	printf 'SECRET=1\n' >"$sandbox/pywt/.env.local"
	_dlw_retire_empty_sealed "$sandbox/pywt" feature/auto-gh42650 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -d "$sandbox/pywt" && ! -s "$SEALED_PY_CALLS" ]] || return 1
	rm "$sandbox/pywt/.env.local"
	_dlw_retire_empty_sealed "$sandbox/pywt" feature/auto-gh42650 "$repo_slug" || return 1
	[[ ! -d "$sandbox/pywt" && "$(tr '\n' ' ' <"$SEALED_PY_CALLS")" == 'remove ' ]] || return 1
	return 0
)
if test_sealed_python_uv_ignored_artifacts; then
	pass "sealed retirement ignores gitignored Python/uv artifacts (.venv, __pycache__, caches, egg-info, uv.lock) while preserving non-cache/untracked files (GH#42650)"
else
	fail "sealed retirement ignores gitignored Python/uv artifacts (GH#42650)"
fi

test_sealed_dead_cleanup_marker_and_cache() (
	local sandbox="" repo_slug="owner/repo" entry="" head_sha="" dead_pid=""
	sandbox=$(mktemp -d) || return 1
	trap 'rm -rf "$sandbox"' EXIT
	mkdir -p "$sandbox/bin" "$sandbox/repo"
	local SCRIPT_DIR="$sandbox/bin" LOGFILE="$sandbox/pulse.log"
	local PATH="$SCRIPT_DIR:$PATH"
	export PATH SEALED_MK_CALLS="$sandbox/calls.log"
	: >"$LOGFILE"
	: >"$SEALED_MK_CALLS"
	git() { command -p git "$@"; return $?; }
	cat >"$SCRIPT_DIR/gh" <<'MK_SEALED_GH'
#!/usr/bin/env bash
case "$*" in
"api repos/owner/repo") printf '%s\n' '{"fork":false}' ;;
"api --paginate --slurp repos/owner/repo/pulls?state=open&per_page=100") printf '[[]]\n' ;;
*) exit 1 ;;
esac
MK_SEALED_GH
	chmod +x "$SCRIPT_DIR/gh"
	source "${SCRIPTS_DIR}/pulse-dispatch-sealed-worktree.sh"
	_DLW_SYSTEMD_MODULE_DIR="$SCRIPTS_DIR"
	cat >"$SCRIPT_DIR/worktree-helper.sh" <<'MK_SEALED_HELPER'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$SEALED_MK_CALLS"
command -p git -C "$2" worktree remove --force "$2" || exit 1
printf '{"status":"retired"}\n'
MK_SEALED_HELPER
	chmod +x "$SCRIPT_DIR/worktree-helper.sh"
	# Ignored `.cache/` content is noise; untracked or bare `.cache` is not.
	for entry in '!! .cache/x.json' '!! .cache/workspace-lifecycle.json' '!! apps/web/.cache/'; do
		_dlw_is_ignored_runtime_artifact "$entry" || return 1
	done
	for entry in '?? .cache/x.json' '!! .cache' '!! not.cache/x.json' \
		'!! .agents/.full-loop-cleanup-deferred' '?? .agents/.full-loop-cleanup-deferred'; do
		_dlw_is_ignored_runtime_artifact "$entry" && return 1
	done
	git -C "$sandbox/repo" init -q || return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	printf '/.cache/\n' >"$sandbox/repo/.gitignore"
	git -C "$sandbox/repo" add .gitignore && git -C "$sandbox/repo" commit -q -m initial || return 1
	head_sha=$(git -C "$sandbox/repo" rev-parse HEAD) || return 1
	git -C "$sandbox/repo" update-ref refs/remotes/origin/main "$head_sha" || return 1
	git -C "$sandbox/repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main || return 1
	printf '/.agents/.full-loop-cleanup-deferred\n' >>"$sandbox/repo/.git/info/exclude" || return 1
	git -C "$sandbox/repo" worktree add -q -b feature/auto-gh43194 "$sandbox/mkwt" "$head_sha" || return 1
	mkdir -p "$sandbox/mkwt/.cache" "$sandbox/mkwt/.agents" || return 1
	printf '{"installedAt":1}\n' >"$sandbox/mkwt/.cache/workspace-lifecycle.json"
	# A live owner (this test shell) keeps the generation held.
	printf '%s\n' "$$" >"$sandbox/mkwt/.agents/.full-loop-cleanup-deferred"
	_dlw_retire_empty_sealed "$sandbox/mkwt" feature/auto-gh43194 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -d "$sandbox/mkwt" && ! -s "$SEALED_MK_CALLS" ]] || return 1
	# A dead owner with extra marker content is not the legacy format: held.
	sh -c 'exit 0' &
	dead_pid=$!
	wait "$dead_pid"
	printf '%s\nextra\n' "$dead_pid" >"$sandbox/mkwt/.agents/.full-loop-cleanup-deferred"
	_dlw_retire_empty_sealed "$sandbox/mkwt" feature/auto-gh43194 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -d "$sandbox/mkwt" && ! -s "$SEALED_MK_CALLS" ]] || return 1
	# Untracked `.cache` content stays dirty even beside a dead-owner marker.
	# (Only the root `/.cache/` is ignored, so `sub/.cache/` is untracked.)
	printf '%s\n' "$dead_pid" >"$sandbox/mkwt/.agents/.full-loop-cleanup-deferred"
	mkdir -p "$sandbox/mkwt/sub/.cache" && printf 'work\n' >"$sandbox/mkwt/sub/.cache/x.json"
	[[ "$(git -C "$sandbox/mkwt" status --porcelain --ignored --untracked-files=all)" == *'?? sub/.cache/x.json'* ]] || return 1
	_dlw_retire_empty_sealed "$sandbox/mkwt" feature/auto-gh43194 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -d "$sandbox/mkwt" && ! -s "$SEALED_MK_CALLS" ]] || return 1
	rm -r "$sandbox/mkwt/sub"
	# Dead-owner marker plus ignored `.cache/` only: the empty generation retires.
	_dlw_is_ignored_runtime_artifact '!! .agents/.full-loop-cleanup-deferred' "$sandbox/mkwt" || return 1
	_dlw_retire_empty_sealed "$sandbox/mkwt" feature/auto-gh43194 "$repo_slug" || return 1
	[[ ! -d "$sandbox/mkwt" && "$(tr '\n' ' ' <"$SEALED_MK_CALLS")" == 'remove ' ]] || return 1
	return 0
)
if test_sealed_dead_cleanup_marker_and_cache; then
	pass "sealed retirement treats a dead-owner full-loop-cleanup-deferred marker and ignored .cache/ files as noise while live owners and untracked .cache stay dirty (GH#43194)"
else
	fail "sealed retirement treats a dead-owner cleanup marker and ignored .cache/ files as noise (GH#43194)"
fi

test_sealed_nested_trash_verified_relocation() (
	local root="" repo_slug="owner/repo"
	root=$(mktemp -d) || return 1
	trap 'rm -rf "$root"' EXIT
	root=$(cd "$root" && pwd -P) || return 1
	local base="$root/base" recovery="$root/recovery"
	mkdir -p "$root/bin" "$base/repo" && mkdir -m 700 "$recovery" || return 1
	local SCRIPT_DIR="$root/bin" LOGFILE="$root/pulse.log"
	local PATH="$SCRIPT_DIR:$PATH"
	export PATH SEALED_NT_CALLS="$root/calls.log" AIDEVOPS_WORKTREE_BASE_DIR="$base" AIDEVOPS_NESTED_TRASH_RECOVERY_DIR="$recovery"
	: >"$LOGFILE"
	: >"$SEALED_NT_CALLS"
	git() { command -p git "$@"; return $?; }
	cat >"$SCRIPT_DIR/gh" <<'NT_SEALED_GH'
#!/usr/bin/env bash
case "$*" in
"api repos/owner/repo") printf '%s\n' '{"fork":false}' ;;
"api --paginate --slurp repos/owner/repo/pulls?state=open&per_page=100") printf '[[]]\n' ;;
*) exit 1 ;;
esac
NT_SEALED_GH
	cat >"$SCRIPT_DIR/worktree-helper.sh" <<'NT_SEALED_HELPER'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$SEALED_NT_CALLS"
command -p git -C "$2" worktree remove --force "$2" || exit 1
printf '{"status":"retired"}\n'
NT_SEALED_HELPER
	chmod +x "$SCRIPT_DIR/gh" "$SCRIPT_DIR/worktree-helper.sh"
	source "${SCRIPTS_DIR}/pulse-dispatch-sealed-worktree.sh"
	_DLW_SYSTEMD_MODULE_DIR="$SCRIPTS_DIR"
	# Only unquoted paths below a nested trash entry are named; naming is not verification.
	[[ "$(_dlw_nested_trash_entry '?? .reclaim-trash/x.0123456789ab/a/b')" == x.0123456789ab ]] || return 1
	_dlw_nested_trash_entry '?? .reclaim-trash/' && return 1
	_dlw_nested_trash_entry ' M .reclaim-trash/x/a' && return 1
	_dlw_nested_trash_entry '?? "\303.reclaim-trash/x"' && return 1
	_dlw_is_ignored_runtime_artifact '?? .reclaim-trash/x.0123456789ab/a' && return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	git -C "$base/repo" init -q && git -C "$base/repo" commit -q --allow-empty -m initial || return 1
	local head_sha="" entry=""
	head_sha=$(git -C "$base/repo" rev-parse HEAD) || return 1
	git -C "$base/repo" update-ref refs/remotes/origin/main "$head_sha" || return 1
	git -C "$base/repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main || return 1
	git -C "$base/repo" worktree add -q -b feature/auto-gh43111 "$base/outer" "$head_sha" || return 1
	# Legacy (pre-GH#43004) placement: a nested tree renamed into the outer tree.
	git -C "$base/repo" worktree add -q --detach "$base/outer/sub" "$head_sha" || return 1
	printf 'unfinished\n' >"$base/outer/sub/work.txt"
	mkdir -m 700 "$base/outer/.reclaim-trash" || return 1
	entry="$base/outer/.reclaim-trash/sub.0123456789ab"
	mv "$base/outer/sub" "$entry" || return 1
	# Unverified: its Git administration still exists, so it holds as dirty.
	_dlw_retire_empty_sealed "$base/outer" feature/auto-gh43111 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -f "$entry/work.txt" && ! -s "$SEALED_NT_CALLS" ]] || return 1
	grep -q 'reason=nested_trash_unverified refusal=nested-git-link-not-stale' "$LOGFILE" || return 1
	# Other untracked work beside verified trash also stays dirty, untouched.
	git -C "$base/repo" worktree prune || return 1
	printf 'valuable\n' >"$base/outer/untracked"
	_dlw_retire_empty_sealed "$base/outer" feature/auto-gh43111 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -f "$entry/work.txt" && ! -s "$SEALED_NT_CALLS" ]] || return 1
	rm "$base/outer/untracked"
	# Verified retired payload: relocated (never deleted), then the tree retires.
	_dlw_retire_empty_sealed "$base/outer" feature/auto-gh43111 "$repo_slug" || return 1
	[[ ! -d "$base/outer" && "$(tr '\n' ' ' <"$SEALED_NT_CALLS")" == 'remove ' ]] || return 1
	local saved=("$recovery"/nested-*/sub.0123456789ab/work.txt)
	[[ -f "${saved[0]}" && "$(cat "${saved[0]}")" == unfinished ]] || return 1
	grep -q 'reason=nested_trash_relocated relocated=1' "$LOGFILE" || return 1
	return 0
)
if test_sealed_nested_trash_verified_relocation; then
	pass "sealed retirement relocates verified pre-GH#43004 nested trash and holds unverified entries as dirty (GH#43111)"
else
	fail "sealed retirement nested trash verification (GH#43111)"
fi

test_owner_observed_continuation_never_reaches_reserve() (
	# GH#43268: a same-task owner-cgroup generation must never be handed to the
	# Pulse-only reserve(). Finished owners are sealed and routed through the
	# sealed-candidate path; live/unknown owners or refused seals defer.
	local sandbox="${TMP}/owner-observed" repo_slug="owner/repo" rc=0 calls=""
	local LOGFILE="$sandbox/diagnostic.log" CALLS="$sandbox/helper-calls"
	local fixture_manager="owner-cgroup" fixture_counts='{"active":1,"finished":0,"unknown":0}' fixture_seal_rc=0
	mkdir -p "$sandbox/repo" || return 1
	unset -f git
	unset _PULSE_DISPATCH_WORKER_SYSTEMD_LOADED
	source "${SCRIPTS_DIR}/pulse-dispatch-worker-systemd.sh"
	python3() {
		printf '%s\n' "${2:-}" >>"$CALLS"
		case "${2:-}" in
		status) printf '{"manager":"%s","task":{"issue":"43268","repo":"owner/repo"}}\n' "$fixture_manager" ;;
		reconcile-processes) printf '%s\n' "$fixture_counts" ;;
		seal) return "$fixture_seal_rc" ;;
		*) return 1 ;;
		esac
		return 0
	}
	# Bypass reuse-status/match: the exact-task match is the precondition here.
	_dlw_classify_reuse_candidate() { _dlw_classify_matched_manager "$1" gen43268; return $?; }
	_dlw_handle_sealed_candidate() { printf 'handled-sealed\n' >>"$CALLS"; return 0; }
	git -C "$sandbox/repo" init -q || return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	git -C "$sandbox/repo" commit -q --allow-empty -m initial || return 1
	git -C "$sandbox/repo" worktree add -q -b feature/auto-20261218-000000-gh43268 "$sandbox/tree" || return 1
	printf 'preserved\n' >"$sandbox/tree/untracked-work.txt" || return 1
	# Pulse generations keep exact-task reuse without any reconciliation or seal.
	fixture_manager="pulse"
	: >"$CALLS"
	_dlw_select_issue_worktree "$sandbox/repo" 43268 "$repo_slug" || rc=$?
	[[ "$rc" -eq 0 && "$_DLW_REUSE_GENERATION" == gen43268 && "$_DLW_REUSE_PATH" == "$sandbox/tree" ]] || return 1
	calls=$(paste -sd, "$CALLS")
	[[ "$calls" == status ]] || return 1
	# Live and unknown owners defer before launch; nothing is sealed.
	fixture_manager="owner-cgroup"
	for fixture_counts in '{"active":1,"finished":0,"unknown":0}' '{"active":0,"finished":0,"unknown":1}'; do
		: >"$CALLS"
		rc=0
		_dlw_select_issue_worktree "$sandbox/repo" 43268 "$repo_slug" || rc=$?
		[[ "$rc" -eq 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_owner_observed_active && -z "$_DLW_REUSE_PATH" ]] || return 1
		grep -qx seal "$CALLS" && return 1
	done
	grep -q 'WORKTREE_REUSE_OWNER_OBSERVED issue=#43268 state=active action=defer_until_owner_finishes' "$LOGFILE" || return 1
	# A finished owner whose seal is refused (for example a live descendant) defers too.
	fixture_counts='{"active":0,"finished":1,"unknown":0}'
	fixture_seal_rc=1
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 43268 "$repo_slug" || rc=$?
	[[ "$rc" -eq 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_owner_observed_active ]] || return 1
	grep -q 'state=finished action=seal_refused_defer' "$LOGFILE" || return 1
	# A provably finished owner is sealed and routed through the sealed path.
	fixture_seal_rc=0
	: >"$CALLS"
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 43268 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_REFUSAL" && -z "$_DLW_REUSE_PATH" ]] || return 1
	calls=$(paste -sd, "$CALLS")
	[[ "$calls" == status,reconcile-processes,seal,status,handled-sealed ]] || return 1
	[[ -f "$sandbox/tree/untracked-work.txt" ]] || return 1
	grep -q "$sandbox" "$LOGFILE" && return 1
	# The deferral is a non-escalating pre-runtime condition, never a launch failure.
	rm -rf "$AIDEVOPS_DISPATCH_PRECREATE_STREAK_DIR"
	local attempt=0
	for attempt in 1 2 3 4; do
		_DLW_PRECREATE_FAILURE_REASON=worktree_reuse_owner_observed_active
		rc=0
		_dlw_report_precreate_failure 43268 "$repo_slug" || rc=$?
		[[ "$rc" -eq 2 && "$_DLW_LAST_PRE_RUNTIME_FAILURE" == worktree_reuse_owner_observed_active ]] || return 1
	done
	# Defence in depth: resume refuses a non-Pulse generation before launch.
	_DLW_PRECREATE_FAILURE_REASON=""
	rc=0
	_dlw_resume_existing_worktree 43268 "$sandbox/repo" "$sandbox/tree" feature/auto-20261218-000000-gh43268 || rc=$?
	[[ "$rc" -eq 1 && "$_DLW_PRECREATE_FAILURE_REASON" == worktree_reuse_owner_observed_active ]] || return 1
	return 0
)
if test_owner_observed_continuation_never_reaches_reserve; then
	pass "owner-observed continuation is sealed when finished or deferred when live/unknown, never handed to reserve() (GH#43268)"
else
	fail "owner-observed continuation must not reach the Pulse-only reserve() (GH#43268)"
fi

# =============================================================================
# Summary
# =============================================================================
printf '\n%s\n' "--- Results: ${TESTS_RUN} tests, ${TESTS_FAILED} failed ---"
if [[ $TESTS_FAILED -gt 0 ]]; then
	exit 1
fi
exit 0
