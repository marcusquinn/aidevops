#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-cleanup-worktrees-async.sh — Unit tests for cleanup-worktrees-async-helper.sh (GH#20554)
#
# Tests cover the core lifecycle behaviours from the acceptance criteria:
#   1. lock-held     — second invocation skips when lock is held by a live PID
#   2. cadence-gate  — invocation skips when last-run is within the cadence window
#   3. cold-start    — first invocation runs when no lock and no last-run file
#   4. stale-PID     — lock reclamation when the holder PID is dead
#   5. signal-exit   — TERM stops the helper and releases its singleton lock
#
# Tests do NOT call the real cleanup_worktrees (which calls gh and git across
# all repos). Instead they inject a mock via CLEANUP_WORKTREES_ASYNC_TEST_MOCK.
#
# Usage:
#   bash .agents/scripts/tests/test-cleanup-worktrees-async.sh

set -euo pipefail

# Resolve native Git once as an executable on the caller PATH (portable to
# non-FHS hosts such as NixOS); fixtures must bypass the aidevops git wrapper.
_resolve_native_git() {
	local dir candidate target
	local -a path_dirs=()
	IFS=':' read -r -a path_dirs <<<"${PATH:-}"
	for dir in "${path_dirs[@]}"; do
		[[ "$dir" == /* ]] || continue
		candidate="${dir}/git"
		[[ -f "$candidate" && -x "$candidate" ]] || continue
		# Skip the aidevops git wrapper.
		if [[ "$candidate" == *aidevops* ]] || head -c 512 "$candidate" 2>/dev/null | grep -a 'aidevops' >/dev/null; then
			continue
		fi
		while [[ -L "$candidate" ]]; do
			target=$(readlink "$candidate") || break
			[[ "$target" == /* ]] || target="$(dirname "$candidate")/${target}"
			candidate="$target"
		done
		printf '%s\n' "$candidate"
		return 0
	done
	return 1
}
TEST_NATIVE_GIT=$(_resolve_native_git) || {
	printf '%s\n' 'Native Git (non-wrapper executable) not found on PATH' >&2
	exit 1
}
export TEST_NATIVE_GIT

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="${SCRIPT_DIR}/../cleanup-worktrees-async-helper.sh"

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0
TEST_DIR=""

print_result() {
	local test_name="$1"
	local status="$2"
	local message="${3:-}"

	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$status" -eq 0 ]]; then
		echo "PASS $test_name"
		TESTS_PASSED=$((TESTS_PASSED + 1))
	else
		echo "FAIL $test_name"
		if [[ -n "$message" ]]; then
			echo "  $message"
		fi
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

setup() {
	TEST_DIR=$(mktemp -d)
	trap teardown EXIT
	return 0
}

teardown() {
	if [[ -n "$TEST_DIR" && -d "$TEST_DIR" ]]; then
		rm -rf "$TEST_DIR"
	fi
	return 0
}

# Run the helper under a test environment where:
#   - HOME is redirected to TEST_DIR so no real ~/.aidevops state is touched
#   - cleanup_worktrees is replaced with a stub that exits $MOCK_CLEANUP_EXIT (default 0)
#     and writes "MOCK_RAN" to ${TEST_DIR}/mock-ran marker
#   - CLEANUP_WORKTREES_ASYNC_CADENCE_MIN is set to 10 (default)
#
# Caller sets env vars before calling (e.g. MOCK_CLEANUP_EXIT=0 run_helper_in_isolation).
# All env vars are inherited by the subshell via env; no positional args needed.
run_helper_in_isolation() {
	# Build a thin wrapper script that:
	#   1. Stubs out sourcing of shared-constants.sh (no-op)
	#   2. Stubs out sourcing of pulse-cleanup.sh, defines a mock cleanup_worktrees
	#   3. Sources the real helper functions (_lock_acquire, _cadence_ok, main, etc.)
	#
	# We achieve this by creating stub scripts in TEST_DIR/scripts/ that the
	# helper will source instead of the real ones (SCRIPT_DIR is overridden).

	local stub_dir="${TEST_DIR}/scripts"
	mkdir -p "$stub_dir"
	cp "${SCRIPT_DIR}/../cleanup-worktrees-lock.sh" "${stub_dir}/cleanup-worktrees-lock.sh"

	# Stub shared-constants.sh — defines nothing, just marks it was sourced
	cat >"${stub_dir}/shared-constants.sh" <<'STUB'
# stub shared-constants.sh
timeout_sec() {
	local seconds="$1"
	shift
	# Recovery 90s, verify-scratch sweep 60s, prune budget 540s + 60s backstop.
	case "$seconds" in 60 | 90 | 600) ;; *) return 1 ;; esac
	"$@" || return 1
	return 0
}
config_get() {
	local key="$1"
	local fallback="$2"
	[[ "$key" == "storage.worktree_archive_retention_mode" ]] || return 1
	printf '%s\n' "${MOCK_RETENTION_CONFIG_MODE:-$fallback}"
	return 0
}
# Non-zero means the cap is under pressure (GH#37330 budget selection).
aidevops_worktree_capacity_check() {
	[[ "${MOCK_PRESSURE:-0}" == 1 ]] && return 1
	return 0
}
aidevops_worktree_cleanup_headroom_low() {
	[[ "${MOCK_HEADROOM_LOW:-0}" == 1 ]] && return 0
	return 1
}
STUB

	# Stub pulse-cleanup.sh — defines mock cleanup_worktrees.
	# Use literal return 0 / return 1 (not a variable) so the pre-commit
	# return-statement ratchet doesn't flag the heredoc-embedded function.
	local mock_ran_file="${TEST_DIR}/mock-ran"
	local lifecycle_file="${TEST_DIR}/cleanup-lifecycle"
	local registry_reconcile_file="${TEST_DIR}/registry-reconcile-ran"
	local maintenance_ran_file="${TEST_DIR}/maintenance-ran"
	local metadata_prune_ran_file="${TEST_DIR}/metadata-prune-ran"
	local maintenance_result="${MOCK_MAINTENANCE_RESULT:-{\"schema\":\"test\",\"outcome\":\"no-candidates\"}}"
	if [[ "${MOCK_CLEANUP_SKIPPED:-0}" -eq 1 ]]; then
		cat >"${stub_dir}/pulse-cleanup.sh" <<STUB
# stub pulse-cleanup.sh
cleanup_worktrees() {
	printf 'CLEANUP\n' >>"${lifecycle_file}"
	printf 'MOCK_RAN\n' >>"${mock_ran_file}"
	CLEANUP_WORKTREES_SKIPPED=1
	return 0
}
STUB
	elif [[ "${MOCK_CLEANUP_EXIT:-0}" -ne 0 ]]; then
		cat >"${stub_dir}/pulse-cleanup.sh" <<STUB
# stub pulse-cleanup.sh
_mock_cleanup_worktrees() {
	printf 'CLEANUP\n' >>"${lifecycle_file}"
	printf 'MOCK_RAN\n' >>"${mock_ran_file}"
	return 1
}
alias cleanup_worktrees='_mock_cleanup_worktrees'
cleanup_worktrees() { _mock_cleanup_worktrees; return 1; }
STUB
	else
		cat >"${stub_dir}/pulse-cleanup.sh" <<STUB
# stub pulse-cleanup.sh
cleanup_worktrees() {
	printf 'CLEANUP\n' >>"${lifecycle_file}"
	printf 'MOCK_RAN\n' >>"${mock_ran_file}"
	printf '%s\n' "\${1:-unset}" >>"${TEST_DIR}/cleanup-budget"
	[[ ! -f "${TEST_DIR}/mock-cleanup-events" ]] || cat "${TEST_DIR}/mock-cleanup-events" >>"\$LOGFILE"
	[[ ! -f "${TEST_DIR}/mock-refusal-reasons" ]] || CLEANUP_WORKTREES_REFUSAL_REASONS=\$(cat "${TEST_DIR}/mock-refusal-reasons")
	return 0
}
STUB
	fi
	cat >>"${stub_dir}/pulse-cleanup.sh" <<STUB
CLEANUP_WORKTREES_REMOVED_COUNT="${MOCK_REMOVED_COUNT:-0}"
CLEANUP_WORKTREES_ARCHIVED_COUNT="${MOCK_ARCHIVED_COUNT:-0}"
CLEANUP_WORKTREES_ARCHIVE_FAILED_COUNT="${MOCK_ARCHIVE_FAILED_COUNT:-0}"
STUB
	if [[ "${MOCK_REGISTRY_RECONCILE_EXIT:-0}" -ne 0 ]]; then
		cat >>"${stub_dir}/pulse-cleanup.sh" <<STUB
prune_worktree_registry() {
	printf 'REGISTRY_RECONCILE_RAN\n' >>"${registry_reconcile_file}"
	printf 'REGISTRY_RECONCILE\n' >>"${lifecycle_file}"
	return 1
}
STUB
	else
		cat >>"${stub_dir}/pulse-cleanup.sh" <<STUB
prune_worktree_registry() {
	printf 'REGISTRY_RECONCILE_RAN\n' >>"${registry_reconcile_file}"
	printf 'REGISTRY_RECONCILE\n' >>"${lifecycle_file}"
	return 0
}
STUB
	fi

	# Copy the helper into stub_dir so that when it runs, BASH_SOURCE[0] points
	# to stub_dir and dirname "${BASH_SOURCE[0]}" resolves to stub_dir. This
	# makes the helper source stubs instead of the real shared-constants.sh and
	# pulse-cleanup.sh (the helper re-calculates SCRIPT_DIR from BASH_SOURCE[0]
	# so injecting SCRIPT_DIR via env does not work).
	cp "$HELPER" "${stub_dir}/cleanup-worktrees-async-helper.sh"
	chmod +x "${stub_dir}/cleanup-worktrees-async-helper.sh"
	cat >"${stub_dir}/worktree-helper.sh" <<STUB
#!/usr/bin/env bash
[[ "\$*" == "clean --auto --capacity" && -d "${TEST_DIR}/.aidevops/logs/cleanup_worktrees.lock" ]] || exit 1
printf '%s %s\\n' "\$AIDEVOPS_CAPACITY_REPO_BUDGET_S" "\$PWD" >>"${TEST_DIR}/capacity-ran"
STUB
	cat >"${stub_dir}/worktree-recovery-maintenance-helper.sh" <<STUB
#!/usr/bin/env bash
printf 'MAINTENANCE_RAN\\n' >>"${maintenance_ran_file}"
printf '%s\\n' '${maintenance_result}'
STUB
	chmod +x "${stub_dir}/worktree-recovery-maintenance-helper.sh"
	cat >"${stub_dir}/dirty-worktree-backup-helper.sh" <<STUB
#!/usr/bin/env bash
printf 'DIRTY_PRUNE_RAN\n' >>"${TEST_DIR}/dirty-prune-ran"
STUB
	chmod +x "${stub_dir}/dirty-worktree-backup-helper.sh"
	cat >"${stub_dir}/worktree-archive-helper.sh" <<STUB
#!/usr/bin/env bash
printf '%s\\n' "\$*" >>"${TEST_DIR}/compact-retention-ran"
if [[ "\${1:-}" == "prune" && -n "\${MOCK_ARCHIVE_ROWS:-}" ]]; then
	printf 'dry-run\\t/x\\n'
	printf 'producer-eligible\\t/y\\tempty-delta\\n'
fi
exit "\${MOCK_ARCHIVE_RETENTION_EXIT:-0}"
STUB
	cat >"${stub_dir}/audit-worktree-removal-helper.sh" <<STUB
prune_missing_worktree_metadata() {
	local repo_arg="\$1"
	local target_arg="\$2"
	printf 'METADATA_PRUNE_RAN %s %s\\n' "\$repo_arg" "\$target_arg" >>"${metadata_prune_ran_file}"
	return 0
}
missing_worktree_prune_targets() {
	local repo_arg="\$1"
	: "\$repo_arg"
	[[ -z "${MOCK_PRUNABLE_TARGET:-}" ]] || printf '%s\\n' "${MOCK_PRUNABLE_TARGET:-}"
	return 0
}
STUB
	if [[ -n "${MOCK_PRUNABLE_TARGET:-}" ]]; then
		cat >"${stub_dir}/git" <<STUB
#!/usr/bin/env bash
if [[ "\$*" == *"rev-parse --show-toplevel"* ]]; then
	printf '%s\\n' "${TEST_DIR}/repo"
	exit 0
fi
if [[ "\$*" == *"worktree list --porcelain -z"* ]]; then
	printf 'worktree %s\\0prunable gitdir file points to non-existent location\\0\\0' "${MOCK_PRUNABLE_TARGET}"
	exit 0
fi
exec "$TEST_NATIVE_GIT" "\$@"
STUB
		chmod +x "${stub_dir}/git"
		mkdir -p "${TEST_DIR}/repo"
	fi
	local helper_path_prefix="${PATH}"
	if [[ -n "${MOCK_PRUNABLE_TARGET:-}" ]]; then
		helper_path_prefix="${stub_dir}:${PATH}"
	fi

	# Run from TEST_DIR: the pressure probe counts the current repository's
	# worktrees, and a host checkout over the cap must not bypass cadence here.
	if [[ "${RUN_HELPER_UNSET_HOME:-0}" -eq 1 ]]; then
		(cd "$TEST_DIR" && env -u HOME \
			PATH="$helper_path_prefix" \
			AIDEVOPS_LOG_DIR="${AIDEVOPS_LOG_DIR:-${TEST_DIR}/custom-logs}" \
			CLEANUP_WORKTREES_ASYNC_CADENCE_MIN="${CLEANUP_WORKTREES_ASYNC_CADENCE_MIN:-10}" \
			bash "${stub_dir}/cleanup-worktrees-async-helper.sh" "$@" 2>/dev/null) || true
	else
		(cd "$TEST_DIR" && env HOME="$TEST_DIR" \
			PATH="$helper_path_prefix" \
			CLEANUP_WORKTREES_ASYNC_CADENCE_MIN="${CLEANUP_WORKTREES_ASYNC_CADENCE_MIN:-10}" \
			bash "${stub_dir}/cleanup-worktrees-async-helper.sh" "$@" 2>/dev/null) || true
	fi
	return 0
}

# ============================================================
# TEST 1: cold-start — helper runs when no lock and no last-run
# ============================================================
test_cold_start() {
	local mock_ran="${TEST_DIR}/mock-ran"
	local registry_reconcile_ran="${TEST_DIR}/registry-reconcile-ran"
	local lifecycle_file="${TEST_DIR}/cleanup-lifecycle"
	rm -f "$mock_ran" "$registry_reconcile_ran" "$lifecycle_file"

	MOCK_CLEANUP_EXIT=0 run_helper_in_isolation || true

	if [[ -f "$mock_ran" ]] && grep -q "MOCK_RAN" "$mock_ran"; then
		print_result "cold-start: cleanup_worktrees runs on first invocation" 0
	else
		print_result "cold-start: cleanup_worktrees runs on first invocation" 1 \
			"mock-ran marker not created; cleanup_worktrees was not called"
	fi
	local lifecycle=""
	lifecycle=$(tr '\n' ' ' <"$lifecycle_file" 2>/dev/null || true)
	if [[ -f "$registry_reconcile_ran" ]] && grep -q "REGISTRY_RECONCILE_RAN" "$registry_reconcile_ran" &&
		[[ "$lifecycle" == "REGISTRY_RECONCILE CLEANUP " ]]; then
		print_result "cold-start: registry ownership reconciles before cleanup" 0
	else
		print_result "cold-start: registry ownership reconciles before cleanup" 1 \
			"registry reconciliation order was '${lifecycle}'"
	fi
	return 0
}

test_registry_reconciliation_failure_is_isolated() {
	local mock_ran="${TEST_DIR}/mock-ran"
	local last_run_file="${TEST_DIR}/.aidevops/logs/cleanup_worktrees.last-run"
	local cleanup_log="${TEST_DIR}/.aidevops/logs/cleanup_worktrees.log"
	rm -f "$mock_ran" "$last_run_file" "$cleanup_log"

	MOCK_REGISTRY_RECONCILE_EXIT=1 MOCK_CLEANUP_EXIT=0 run_helper_in_isolation || true
	if [[ -f "$mock_ran" && -f "$last_run_file" ]] &&
		grep -q "registry reconciliation failed closed; continuing guarded cleanup" "$cleanup_log" 2>/dev/null; then
		print_result "registry-reconcile: failure is logged and guarded cleanup continues" 0
	else
		print_result "registry-reconcile: failure is logged and guarded cleanup continues" 1 \
			"cleanup marker, last-run, or failure diagnostic missing"
	fi
	return 0
}

# ============================================================
# TEST 2: last-run updated after successful run
# ============================================================
test_last_run_updated() {
	local last_run_file="${TEST_DIR}/.aidevops/logs/cleanup_worktrees.last-run"
	rm -f "$last_run_file"

	MOCK_CLEANUP_EXIT=0 run_helper_in_isolation || true

	if [[ -f "$last_run_file" ]]; then
		local val
		val=$(cat "$last_run_file")
		if [[ "$val" =~ ^[0-9]+$ ]]; then
			print_result "last-run updated on success" 0
		else
			print_result "last-run updated on success" 1 "last-run file contains non-numeric: $val"
		fi
	else
		print_result "last-run updated on success" 1 "last-run file not created"
	fi
	return 0
}

# ============================================================
# TEST 3: cadence-gate — helper skips when last-run is recent
# ============================================================
test_cadence_gate() {
	local logs_dir="${TEST_DIR}/.aidevops/logs"
	mkdir -p "$logs_dir"
	local last_run_file="${logs_dir}/cleanup_worktrees.last-run"
	local mock_ran="${TEST_DIR}/mock-ran"
	rm -f "$mock_ran"

	# Write a recent last-run timestamp (30 seconds ago) — well within 10-min cadence
	local recent_epoch=$(($(date +%s) - 30))
	printf '%s\n' "$recent_epoch" >"$last_run_file"

	MOCK_CLEANUP_EXIT=0 CLEANUP_WORKTREES_ASYNC_CADENCE_MIN=10 \
		run_helper_in_isolation || true

	if [[ ! -f "$mock_ran" ]] || ! grep -q "MOCK_RAN" "$mock_ran" 2>/dev/null; then
		print_result "cadence-gate: skips when last run is recent" 0
	else
		print_result "cadence-gate: skips when last run is recent" 1 \
			"cleanup_worktrees was called despite recent last-run (cadence gate failed)"
	fi
	return 0
}

# ============================================================
# TEST 4: lock-held — second invocation skips when live lock held
# ============================================================
test_lock_held() {
	local logs_dir="${TEST_DIR}/.aidevops/logs"
	mkdir -p "$logs_dir"
	local lock_dir="${logs_dir}/cleanup_worktrees.lock"
	local pid_file="${lock_dir}/pid"
	local mock_ran="${TEST_DIR}/mock-ran"
	rm -f "$mock_ran"

	# Create a lock held by our own PID (which is alive)
	mkdir -p "$lock_dir"
	printf '%s\n' "$$" >"$pid_file"

	MOCK_CLEANUP_EXIT=0 run_helper_in_isolation || true

	# Lock dir should still exist (we didn't remove it), mock should NOT have run
	if [[ ! -f "$mock_ran" ]] || ! grep -q "MOCK_RAN" "$mock_ran" 2>/dev/null; then
		print_result "lock-held: skips when live lock is held" 0
	else
		print_result "lock-held: skips when live lock is held" 1 \
			"cleanup_worktrees was called despite live lock being held"
	fi

	# Cleanup
	rm -rf "$lock_dir" 2>/dev/null || true
	return 0
}

# ============================================================
# TEST 5: stale-PID — lock is reclaimed when holder PID is dead
# ============================================================
test_stale_pid_reclaim() {
	local logs_dir="${TEST_DIR}/.aidevops/logs"
	mkdir -p "$logs_dir"
	local lock_dir="${logs_dir}/cleanup_worktrees.lock"
	local pid_file="${lock_dir}/pid"
	local mock_ran="${TEST_DIR}/mock-ran"
	rm -f "$mock_ran"

	# Create a lock with a PID that cannot exist (PID 99999999 on most systems)
	mkdir -p "$lock_dir"
	printf '%s\n' "99999999" >"$pid_file"

	MOCK_CLEANUP_EXIT=0 run_helper_in_isolation || true

	# cleanup_worktrees SHOULD have been called (lock was reclaimed)
	if [[ -f "$mock_ran" ]] && grep -q "MOCK_RAN" "$mock_ran"; then
		print_result "stale-PID: lock reclaimed and cleanup runs" 0
	else
		print_result "stale-PID: lock reclaimed and cleanup runs" 1 \
			"cleanup_worktrees was not called after stale-PID reclaim"
	fi
	return 0
}

# ============================================================
# Ownerless locks: missing, empty and invalid owners respect the age grace.
# ============================================================
test_ownerless_lock() {
	local owner="$1"
	local freshness="$2"
	local logs_dir="${TEST_DIR}/.aidevops/logs"
	local lock_dir="${logs_dir}/cleanup_worktrees.lock"
	local mock_ran="${TEST_DIR}/mock-ran"
	local cleanup_log="${logs_dir}/cleanup_worktrees.log"
	mkdir -p "$lock_dir"
	case "$owner" in
	empty) printf '' >"${lock_dir}/pid" ;;
	invalid) printf 'not-a-pid\n' >"${lock_dir}/pid" ;;
	missing) ;;
	esac
	if [[ "$freshness" == "old" ]]; then
		# Portable touch format; no real-time waits or GNU-only date arithmetic.
		touch -t 200001010000 "$lock_dir"
	fi
	AIDEVOPS_LOCK_OWNERLESS_GRACE_SECONDS=300 MOCK_CLEANUP_EXIT=0 run_helper_in_isolation
	if [[ "$freshness" == "old" ]]; then
		if [[ -f "$mock_ran" && ! -d "$lock_dir" ]] &&
			grep -Eq 'Reclaiming ownerless lock \(age [0-9]+s\)' "$cleanup_log"; then
			print_result "ownerless-${owner}: old lock reclaimed and cleanup runs" 0
		else
			print_result "ownerless-${owner}: old lock reclaimed and cleanup runs" 1 \
				"cleanup, lock release, or age diagnostic missing"
		fi
	else
		if [[ ! -f "$mock_ran" && -d "$lock_dir" ]] &&
			grep -q 'Young ownerless lock' "$cleanup_log"; then
			print_result "ownerless-${owner}: young lock protected" 0
		else
			print_result "ownerless-${owner}: young lock protected" 1 \
				"young lock reclaimed or skip reason missing"
		fi
	fi
	return 0
}

# ============================================================
# TEST 6: failed cleanup — last-run NOT updated on non-zero exit
# ============================================================
test_failed_cleanup_no_last_run_update() {
	local logs_dir="${TEST_DIR}/.aidevops/logs"
	local last_run_file="${logs_dir}/cleanup_worktrees.last-run"
	local maintenance_ran="${TEST_DIR}/maintenance-ran"
	rm -f "$last_run_file"

	# Mock cleanup_worktrees exits non-zero
	MOCK_CLEANUP_EXIT=1 run_helper_in_isolation || true

	if [[ ! -f "$last_run_file" && ! -f "$maintenance_ran" ]]; then
		print_result "failed-cleanup: last-run and maintenance skipped on non-zero exit" 0
	else
		print_result "failed-cleanup: last-run and maintenance skipped on non-zero exit" 1 \
			"last_run=$([[ -f "$last_run_file" ]] && printf yes || printf no) maintenance=$([[ -f "$maintenance_ran" ]] && printf yes || printf no)"
	fi
	return 0
}

# ============================================================
# TEST 7: skipped cleanup — last-run NOT updated on safety skip
# ============================================================
test_skipped_cleanup_no_last_run_update() {
	local logs_dir="${TEST_DIR}/.aidevops/logs"
	local last_run_file="${logs_dir}/cleanup_worktrees.last-run"
	local maintenance_ran="${TEST_DIR}/maintenance-ran"
	rm -f "$last_run_file"

	MOCK_CLEANUP_SKIPPED=1 run_helper_in_isolation || true

	if [[ ! -f "$last_run_file" && ! -f "$maintenance_ran" ]]; then
		print_result "skipped-cleanup: last-run and maintenance skipped on safety skip" 0
	else
		print_result "skipped-cleanup: last-run and maintenance skipped on safety skip" 1 \
			"last_run=$([[ -f "$last_run_file" ]] && printf yes || printf no) maintenance=$([[ -f "$maintenance_ran" ]] && printf yes || printf no)"
	fi
	return 0
}

# ============================================================
# TEST 8: lock released on exit (no orphaned lock after run)
# ============================================================
test_lock_released_after_run() {
	local logs_dir="${TEST_DIR}/.aidevops/logs"
	local lock_dir="${logs_dir}/cleanup_worktrees.lock"
	rm -rf "$lock_dir"

	MOCK_CLEANUP_EXIT=0 run_helper_in_isolation || true

	if [[ ! -d "$lock_dir" ]]; then
		print_result "lock-cleanup: lock dir removed after successful run" 0
	else
		print_result "lock-cleanup: lock dir removed after successful run" 1 \
			"lock dir still exists after run: $lock_dir"
	fi
	return 0
}

# ============================================================
# TEST 9: TERM exits the helper instead of only releasing its lock
# ============================================================
test_term_exits_and_releases_lock() {
	local stub_dir="${TEST_DIR}/scripts"
	local logs_dir="${TEST_DIR}/.aidevops/logs"
	local lock_dir="${logs_dir}/cleanup_worktrees.lock"
	local pid_file="${lock_dir}/pid"
	local mock_ran="${TEST_DIR}/mock-ran"
	local helper_pid=""
	local attempts=0
	mkdir -p "$stub_dir"
	cp "${SCRIPT_DIR}/../cleanup-worktrees-lock.sh" "${stub_dir}/cleanup-worktrees-lock.sh"
	rm -rf "$lock_dir"
	rm -f "$mock_ran"

	cat >"${stub_dir}/shared-constants.sh" <<'STUB'
# stub shared-constants.sh
STUB
	cat >"${stub_dir}/pulse-cleanup.sh" <<STUB
# stub pulse-cleanup.sh
cleanup_worktrees() {
	printf 'MOCK_RAN\n' >>"${mock_ran}"
	while :; do
		sleep 1
	done
	return 0
}
STUB
	cp "$HELPER" "${stub_dir}/cleanup-worktrees-async-helper.sh"
	chmod +x "${stub_dir}/cleanup-worktrees-async-helper.sh"

	env HOME="$TEST_DIR" CLEANUP_WORKTREES_ASYNC_CADENCE_MIN=10 \
		bash "${stub_dir}/cleanup-worktrees-async-helper.sh" >/dev/null 2>&1 &
	helper_pid=$!
	while [[ ! -s "$pid_file" && "$attempts" -lt 50 ]]; do
		sleep 0.1
		attempts=$((attempts + 1))
	done
	if [[ ! -s "$pid_file" ]]; then
		kill -KILL "$helper_pid" 2>/dev/null || true
		wait "$helper_pid" 2>/dev/null || true
		print_result "signal-exit: helper acquires lock before TERM" 1 "lock PID file was not created"
		return 0
	fi

	kill -TERM "$helper_pid"
	attempts=0
	while kill -0 "$helper_pid" 2>/dev/null && [[ "$attempts" -lt 50 ]]; do
		sleep 0.1
		attempts=$((attempts + 1))
	done
	if kill -0 "$helper_pid" 2>/dev/null; then
		kill -KILL "$helper_pid" 2>/dev/null || true
		wait "$helper_pid" 2>/dev/null || true
		print_result "signal-exit: TERM stops helper and releases lock" 1 "helper remained alive after TERM"
		return 0
	fi
	wait "$helper_pid" 2>/dev/null || true

	if [[ ! -d "$lock_dir" ]]; then
		print_result "signal-exit: TERM stops helper and releases lock" 0
	else
		print_result "signal-exit: TERM stops helper and releases lock" 1 "lock remained after helper exited"
	fi
	return 0
}

# ============================================================
# TEST 10: sibling async lock helpers use the same terminating traps
# ============================================================
test_async_lock_helpers_install_terminating_traps() {
	local scripts_dir="${SCRIPT_DIR}/.."
	local helper_name=""
	local helper_path=""
	local invalid_helpers=""
	for helper_name in \
		cleanup-worktrees-async-helper.sh \
		cleanup-stashes-async-helper.sh \
		cleanup-remote-branches-async-helper.sh \
		opencode-db-archive-async-helper.sh; do
		helper_path="${scripts_dir}/${helper_name}"
		if [[ "$helper_name" == cleanup-worktrees-async-helper.sh ]]; then
			# shellcheck disable=SC2016 # Verify the literal shared-library source contract.
			if ! grep -Fq 'source "${SCRIPT_DIR}/cleanup-worktrees-lock.sh"' "$helper_path"; then
				invalid_helpers="${invalid_helpers}${invalid_helpers:+, }${helper_name}"
			fi
			helper_path="${scripts_dir}/cleanup-worktrees-lock.sh"
		fi
		if ! grep -Fq "trap '_lock_signal_exit 130' INT" "$helper_path" ||
			! grep -Fq "trap '_lock_signal_exit 143' TERM" "$helper_path"; then
			invalid_helpers="${invalid_helpers}${invalid_helpers:+, }${helper_name}"
		fi
	done
	if [[ -z "$invalid_helpers" ]]; then
		print_result "signal-exit: all async lock helpers install terminating traps" 0
	else
		print_result "signal-exit: all async lock helpers install terminating traps" 1 "missing terminating traps: ${invalid_helpers}"
	fi
	return 0
}

# ============================================================
# TEST 11: HOME unset — explicit log dir avoids set -u unbound errors
# ============================================================
test_home_unset_uses_explicit_log_dir() {
	local custom_log_dir="${TEST_DIR}/custom-logs"
	local last_run_file="${custom_log_dir}/cleanup_worktrees.last-run"
	local mock_ran="${TEST_DIR}/mock-ran"
	rm -rf "$custom_log_dir"
	rm -f "$mock_ran"

	RUN_HELPER_UNSET_HOME=1 AIDEVOPS_LOG_DIR="$custom_log_dir" MOCK_CLEANUP_EXIT=0 \
		run_helper_in_isolation || true

	if [[ -f "$mock_ran" && -f "$last_run_file" ]]; then
		print_result "home-unset: explicit log dir avoids unbound HOME" 0
	else
		print_result "home-unset: explicit log dir avoids unbound HOME" 1 \
			"mock or last-run file missing when HOME was unset"
	fi
	return 0
}

test_recovery_maintenance_runs_once_per_cleanup() {
	local maintenance_ran="${TEST_DIR}/maintenance-ran"
	local run_count=""
	rm -f "$maintenance_ran"

	MOCK_CLEANUP_EXIT=0 run_helper_in_isolation || true
	run_count=$(wc -l <"$maintenance_ran" | tr -d ' ') || run_count=0
	if [[ "$run_count" == "1" ]]; then
		print_result "recovery-maintenance: runs once per async cleanup, not per candidate" 0
	else
		print_result "recovery-maintenance: runs once per async cleanup, not per candidate" 1 \
			"maintenance helper invocation count was ${run_count:-0}"
	fi
	return 0
}

test_recovery_maintenance_preserves_deadline_diagnostics() {
	local cleanup_log="${TEST_DIR}/.aidevops/logs/cleanup_worktrees.log"
	local result='{"schema":"test","outcome":"no-candidates","policy":{"pressure_reason":"aggregate-size-unavailable"},"diagnostics":{"deadline_exhausted":true,"cursor_after":1}}'
	rm -f "$cleanup_log"

	MOCK_CLEANUP_EXIT=0 MOCK_MAINTENANCE_RESULT="$result" run_helper_in_isolation || true
	if grep -q '"pressure_reason":"aggregate-size-unavailable"' "$cleanup_log" 2>/dev/null &&
		grep -q '"deadline_exhausted":true' "$cleanup_log" 2>/dev/null &&
		grep -q '"cursor_after":1' "$cleanup_log" 2>/dev/null; then
		print_result "recovery-maintenance: logs pressure, deadline, and cursor diagnostics" 0
	else
		print_result "recovery-maintenance: logs pressure, deadline, and cursor diagnostics" 1 \
			"bounded maintenance diagnostics were not preserved in the async log"
	fi
	return 0
}

test_archive_outcome_summary_is_logged() {
	local cleanup_log="${TEST_DIR}/.aidevops/logs/cleanup_worktrees.log"
	rm -f "$cleanup_log"

	MOCK_CLEANUP_EXIT=0 MOCK_REMOVED_COUNT=3 MOCK_ARCHIVED_COUNT=2 \
		MOCK_ARCHIVE_FAILED_COUNT=1 run_helper_in_isolation || true
	if grep -q 'outcome=success removed=3 archived=2 archive_failed=1 refused=0 skip_reasons=none' "$cleanup_log" 2>/dev/null; then
		print_result "archive-summary: async cleanup reports archive/delete outcomes and skip reasons" 0
	else
		print_result "archive-summary: async cleanup reports archive/delete outcomes and skip reasons" 1 \
			"structured archive outcome summary missing"
	fi
	return 0
}

# GH#39034: every refusal reason is counted once per worktree, a degraded event
# without a final skip still counts, a later removal clears earlier skips, and
# a pass that only refuses is no-progress rather than success.
test_refusal_summary_counts_reasons_and_no_progress() {
	local cleanup_log="${TEST_DIR}/.aidevops/logs/cleanup_worktrees.log"
	local events="${TEST_DIR}/mock-cleanup-events"
	local ts="[2026-11-18T00:00:00Z] [worktree-helper.sh]"
	local summary=""
	rm -f "$cleanup_log"
	printf '%s\n' \
		"${ts} worktree-degraded: /wt/a — dirty-content-protect — mode=recoverable-required" \
		"${ts} worktree-skipped: /wt/a — degraded-cwd-pr-proof-required — mode=skipped — branch=a" \
		"${ts} worktree-degraded: /wt/b — dirty-content-protect — mode=recoverable-required" \
		"${ts} worktree-degraded: /wt/c — dirty-content-protect — mode=recoverable-required" \
		"${ts} worktree-skipped: /wt/d — open-pr — mode=skipped" \
		"${ts} worktree-skipped: /wt/e — grace-period — mode=skipped" \
		"${ts} worktree-skipped: /wt/e — grace-period — mode=skipped" \
		>"$events"
	MOCK_CLEANUP_EXIT=0 run_helper_in_isolation || true
	summary=$(grep -F '[cleanup-worktrees-async] outcome=' "$cleanup_log" 2>/dev/null | tail -n 1) || summary=""
	if [[ "$summary" == *"outcome=no-progress removed=0 archived=0 archive_failed=0 refused=5 skip_reasons=dirty-content-protect:2,degraded-cwd-pr-proof-required:1,grace-period:1,open-pr:1" ]]; then
		print_result "refusal-summary: counts reasons per worktree and reports no-progress" 0
	else
		print_result "refusal-summary: counts reasons per worktree and reports no-progress" 1 \
			"unexpected summary: ${summary:-<missing>}"
	fi

	rm -f "$cleanup_log"
	printf '%s\n' \
		"${ts} worktree-skipped: /wt/a — open-pr — mode=skipped" \
		"${ts} worktree-removed: /wt/a — branch-merged — mode=permanent" \
		"${ts} worktree-skipped: /wt/b — owned-skip — mode=skipped" \
		>"$events"
	CLEANUP_WORKTREES_ASYNC_CADENCE_MIN=0 MOCK_CLEANUP_EXIT=0 MOCK_REMOVED_COUNT=1 run_helper_in_isolation || true
	summary=$(grep -F '[cleanup-worktrees-async] outcome=' "$cleanup_log" 2>/dev/null | tail -n 1) || summary=""
	rm -f "$events"
	if [[ "$summary" == *"outcome=success removed=1 archived=0 archive_failed=0 refused=1 skip_reasons=owned-skip:1" ]]; then
		print_result "refusal-summary: removal clears earlier skips and progress stays success" 0
	else
		print_result "refusal-summary: removal clears earlier skips and progress stays success" 1 \
			"unexpected summary: ${summary:-<missing>}"
	fi
	return 0
}

# GH#41391: refusal decisions of the registry passes (reclaim, observation-era)
# log only summary lines, so they arrive via CLEANUP_WORKTREES_REFUSAL_REASONS
# and must be merged into refused=/skip_reasons=; malformed entries are ignored.
test_refusal_summary_includes_registry_pass_reasons() {
	local cleanup_log="${TEST_DIR}/.aidevops/logs/cleanup_worktrees.log"
	local events="${TEST_DIR}/mock-cleanup-events"
	local reasons="${TEST_DIR}/mock-refusal-reasons"
	local summary=""
	rm -f "$cleanup_log"
	printf '%s\n' "[2026-12-04T00:00:00Z] [worktree-helper.sh] worktree-skipped: /wt/d — open-pr — mode=skipped" >"$events"
	printf '%s' 'proc-observation-unavailable/inspection-not-enabled:3,open-pr:1,bad entry:2,nocount:x,:4' >"$reasons"
	MOCK_CLEANUP_EXIT=0 run_helper_in_isolation || true
	summary=$(grep -F '[cleanup-worktrees-async] outcome=' "$cleanup_log" 2>/dev/null | tail -n 1) || summary=""
	rm -f "$events" "$reasons"
	if [[ "$summary" == *"outcome=no-progress removed=0 archived=0 archive_failed=0 refused=5 skip_reasons=proc-observation-unavailable/inspection-not-enabled:3,open-pr:2" ]]; then
		print_result "refusal-summary: registry pass refusals count toward refused and no-progress" 0
	else
		print_result "refusal-summary: registry pass refusals count toward refused and no-progress" 1 \
			"unexpected summary: ${summary:-<missing>}"
	fi
	return 0
}

# GH#42338: lock-held and cadence skips emit outcome=skipped instead of letting
# storage-cleanup-helper replay a stale prior outcome=success line, while
# _sc_last_worktree_refusals preserves the last executed pass's refusal suffix.
test_skipped_outcome_lines_and_refusal_preservation() {
	local logs_dir="${TEST_DIR}/.aidevops/logs"
	local cleanup_log="${logs_dir}/cleanup_worktrees.log"
	local lock_dir="${logs_dir}/cleanup_worktrees.lock"
	local last_run_file="${logs_dir}/cleanup_worktrees.last-run"
	local storage_helper
	storage_helper="$(dirname "$HELPER")/storage-cleanup-helper.sh"
	local outcome_line="" refusal_suffix=""
	mkdir -p "$logs_dir"
	printf '%s\n' '[cleanup-worktrees-async] outcome=no-progress removed=0 archived=0 archive_failed=0 refused=3 skip_reasons=open-pr:3' >"$cleanup_log"

	mkdir -p "$lock_dir"
	printf '%s\n' "$$" >"${lock_dir}/pid"
	MOCK_CLEANUP_EXIT=0 run_helper_in_isolation || true
	rm -rf "$lock_dir" 2>/dev/null || true

	outcome_line=$(
		AIDEVOPS_LOG_DIR="$logs_dir" bash -c '
			source "$1" >/dev/null 2>&1 || true
			_sc_last_worktree_outcome
		' _ "$storage_helper" 2>/dev/null || true
	)
	if [[ "$outcome_line" == "[cleanup-worktrees-async] outcome=skipped reason=lock-held" ]]; then
		print_result "skipped-outcome: lock-held logs outcome=skipped instead of stale prior outcome (GH#42338)" 0
	else
		print_result "skipped-outcome: lock-held logs outcome=skipped instead of stale prior outcome (GH#42338)" 1 \
			"unexpected outcome: ${outcome_line:-<missing>}"
	fi

	printf '%s\n' "$(($(date +%s) - 30))" >"$last_run_file"
	MOCK_CLEANUP_EXIT=0 CLEANUP_WORKTREES_ASYNC_CADENCE_MIN=10 run_helper_in_isolation || true

	outcome_line=$(
		AIDEVOPS_LOG_DIR="$logs_dir" bash -c '
			source "$1" >/dev/null 2>&1 || true
			_sc_last_worktree_outcome
		' _ "$storage_helper" 2>/dev/null || true
	)
	if [[ "$outcome_line" == "[cleanup-worktrees-async] outcome=skipped reason=cadence" ]]; then
		print_result "skipped-outcome: cadence gate logs outcome=skipped reason=cadence (GH#42338)" 0
	else
		print_result "skipped-outcome: cadence gate logs outcome=skipped reason=cadence (GH#42338)" 1 \
			"unexpected outcome: ${outcome_line:-<missing>}"
	fi

	refusal_suffix=$(
		AIDEVOPS_LOG_DIR="$logs_dir" bash -c '
			source "$1" >/dev/null 2>&1 || true
			_sc_last_worktree_refusals
		' _ "$storage_helper" 2>/dev/null || true
	)
	if [[ "$refusal_suffix" == " (last pass: refused=3 skip_reasons=open-pr:3)" ]]; then
		print_result "skipped-outcome: _sc_last_worktree_refusals keeps last executed pass refusals (GH#42338)" 0
	else
		print_result "skipped-outcome: _sc_last_worktree_refusals keeps last executed pass refusals (GH#42338)" 1 \
			"unexpected suffix: ${refusal_suffix:-<missing>}"
	fi
	return 0
}

test_missing_metadata_prune_runs_after_success() {
	local cleanup_log="${TEST_DIR}/.aidevops/logs/cleanup_worktrees.log"
	local metadata_prune_ran="${TEST_DIR}/metadata-prune-ran"
	local prunable_target="${TEST_DIR}/missing-worktree"
	rm -f "$cleanup_log" "$metadata_prune_ran"

	MOCK_CLEANUP_EXIT=0 MOCK_PRUNABLE_TARGET="$prunable_target" run_helper_in_isolation || true
	if [[ -f "$metadata_prune_ran" ]] && grep -q "METADATA_PRUNE_RAN" "$metadata_prune_ran" 2>/dev/null &&
		grep -q "pruned missing worktree metadata repo=${TEST_DIR}/repo" "$cleanup_log" 2>/dev/null; then
		print_result "metadata-prune: async cleanup prunes stale gitdir entries after success" 0
	else
		print_result "metadata-prune: async cleanup prunes stale gitdir entries after success" 1 \
			"metadata prune marker or log entry missing"
	fi
	return 0
}

# GH#32913: the API-free prune must not depend on the GitHub-bound cleanup.
test_missing_metadata_prune_runs_when_cleanup_skipped() {
	local metadata_prune_ran="${TEST_DIR}/metadata-prune-ran"
	rm -f "$metadata_prune_ran"

	MOCK_CLEANUP_SKIPPED=1 MOCK_PRUNABLE_TARGET="${TEST_DIR}/missing-worktree" run_helper_in_isolation || true
	if grep -q "METADATA_PRUNE_RAN" "$metadata_prune_ran" 2>/dev/null; then
		print_result "metadata-prune: runs even when GitHub-bound cleanup is skipped" 0
	else
		print_result "metadata-prune: runs even when GitHub-bound cleanup is skipped" 1 \
			"metadata prune did not run on a safety-skipped cleanup cycle"
	fi
	return 0
}

test_compact_retention_policy() {
	local policy=""
	local marker=""
	for policy in dry-run apply off invalid; do
		teardown
		setup
		marker="${TEST_DIR}/compact-retention-ran"
		AIDEVOPS_WORKTREE_ARCHIVE_RETENTION_MODE="$policy" run_helper_in_isolation
		if [[ "$policy" == "dry-run" || "$policy" == "apply" ]]; then
			if grep -q -- "prune --older-than 14d --max-total-size 20G --${policy} --budget-seconds 540" "$marker"; then
				print_result "compact-retention: ${policy} forwards bounded policy" 0
			else
				print_result "compact-retention: ${policy} forwards bounded policy" 1
			fi
		elif ! grep -q '^prune' "$marker" 2>/dev/null; then
			print_result "compact-retention: ${policy} never deletes" 0
		else
			print_result "compact-retention: ${policy} never deletes" 1
		fi
		# GH#36468: dead verification scratch is reclaimed in every mode.
		if grep -qx 'sweep-scratch' "$marker" 2>/dev/null; then
			print_result "compact-retention: ${policy} reclaims dead verify scratch" 0
		else
			print_result "compact-retention: ${policy} reclaims dead verify scratch" 1
		fi
	done
	return 0
}

test_compact_retention_defaults_config_and_failure() {
	AIDEVOPS_WORKTREE_ARCHIVE_RETENTION_MODE="" run_helper_in_isolation
	if grep -q -- '--dry-run' "${TEST_DIR}/compact-retention-ran"; then
		print_result "compact-retention: default is non-destructive preview" 0
	else
		print_result "compact-retention: default is non-destructive preview" 1
	fi
	teardown
	setup
	AIDEVOPS_WORKTREE_ARCHIVE_RETENTION_MODE="" MOCK_RETENTION_CONFIG_MODE=apply run_helper_in_isolation
	if grep -q -- '--apply' "${TEST_DIR}/compact-retention-ran"; then
		print_result "compact-retention: persisted operator opt-in is read" 0
	else
		print_result "compact-retention: persisted operator opt-in is read" 1
	fi
	teardown
	setup
	MOCK_ARCHIVE_RETENTION_EXIT=1 run_helper_in_isolation
	if [[ -f "${TEST_DIR}/.aidevops/logs/cleanup_worktrees.last-run" ]] &&
		grep -q 'compact-retention mode=dry-run rc=1' "${TEST_DIR}/.aidevops/logs/cleanup_worktrees.log"; then
		print_result "compact-retention: failure is logged without blocking other cleanup" 0
	else
		print_result "compact-retention: failure is logged without blocking other cleanup" 1
	fi
	teardown
	setup
	MOCK_CLEANUP_SKIPPED=1 run_helper_in_isolation
	if ! grep -q '^prune' "${TEST_DIR}/compact-retention-ran" 2>/dev/null; then
		print_result "compact-retention: safety-skipped cleanup never applies retention" 0
	else
		print_result "compact-retention: safety-skipped cleanup never applies retention" 1
	fi
	return 0
}

test_compact_retention_dry_run_cadence() {
	local log="" runs=0
	teardown
	setup
	log="${TEST_DIR}/.aidevops/logs/cleanup_worktrees.log"
	CLEANUP_WORKTREES_ASYNC_CADENCE_MIN=0 MOCK_ARCHIVE_ROWS=1 AIDEVOPS_WORKTREE_ARCHIVE_RETENTION_MODE=dry-run run_helper_in_isolation
	CLEANUP_WORKTREES_ASYNC_CADENCE_MIN=0 MOCK_ARCHIVE_ROWS=1 AIDEVOPS_WORKTREE_ARCHIVE_RETENTION_MODE=dry-run run_helper_in_isolation
	runs=$(grep -c '^prune' "${TEST_DIR}/compact-retention-ran" 2>/dev/null || true)
	if [[ "$runs" == "1" ]] && grep -q 'compact-retention mode=dry-run skipped=cadence' "$log"; then
		print_result "compact-retention: dry-run runs once within the interval" 0
	else
		print_result "compact-retention: dry-run runs once within the interval" 1 "prune runs=${runs}"
	fi
	if grep -q 'compact-retention mode=dry-run rc=0 eligible=1 producer_eligible=1' "$log" &&
		! grep -qE $'^(dry-run|producer-eligible)\t' "$log"; then
		print_result "compact-retention: dry-run logs one summary and no per-archive rows" 0
	else
		print_result "compact-retention: dry-run logs one summary and no per-archive rows" 1
	fi
	CLEANUP_WORKTREES_ASYNC_CADENCE_MIN=0 AIDEVOPS_WORKTREE_ARCHIVE_DRY_RUN_INTERVAL_HOURS=0 AIDEVOPS_WORKTREE_ARCHIVE_RETENTION_MODE=dry-run run_helper_in_isolation
	runs=$(grep -c '^prune' "${TEST_DIR}/compact-retention-ran" 2>/dev/null || true)
	if [[ "$runs" == "2" ]]; then
		print_result "compact-retention: interval 0 runs every pass" 0
	else
		print_result "compact-retention: interval 0 runs every pass" 1 "prune runs=${runs}"
	fi
	return 0
}

# ============================================================
# MAIN
# ============================================================

test_lifecycle_only_never_expires_recovery() {
	mkdir -p "${TEST_DIR}/scripts"
	cat >"${TEST_DIR}/scripts/worktree_lifecycle_status.py" <<PY
from pathlib import Path
import sys
assert sys.argv[1:] == ["reconcile", "--max-attempts", "5"]
Path("${TEST_DIR}/receipt-reconcile-ran").touch()
print('{"completed": 0}')
PY
	AIDEVOPS_WORKTREE_ARCHIVE_RETENTION_MODE=apply run_helper_in_isolation --lifecycle-only
	if [[ -f "${TEST_DIR}/mock-ran" && -f "${TEST_DIR}/receipt-reconcile-ran" &&
		! -e "${TEST_DIR}/maintenance-ran" && ! -e "${TEST_DIR}/compact-retention-ran" &&
		! -e "${TEST_DIR}/dirty-prune-ran" ]]; then
		print_result "lifecycle-only: reconcile and cleanup run without any recovery expiry" 0
	else
		print_result "lifecycle-only: reconcile and cleanup run without any recovery expiry" 1
	fi
	return 0
}

# GH#37330: capacity pressure scales the cleanup_worktrees budget outside
# --lifecycle-only; routine runs keep 120 s and invalid overrides fall back.
_budget_after_run() {
	local budget_file="${TEST_DIR}/cleanup-budget"
	rm -f "$budget_file" "${TEST_DIR}/.aidevops/logs/cleanup_worktrees.last-run"
	run_helper_in_isolation "$@" >/dev/null
	cat "$budget_file" 2>/dev/null || printf 'missing\n'
	return 0
}

test_cleanup_budget_scales_under_pressure() {
	local log="${TEST_DIR}/.aidevops/logs/cleanup_worktrees.log"
	local routine="" pressured="" lifecycle="" invalid="" override=""
	routine=$(MOCK_PRESSURE=0 _budget_after_run)
	pressured=$(MOCK_PRESSURE=1 _budget_after_run)
	lifecycle=$(MOCK_PRESSURE=1 _budget_after_run --lifecycle-only)
	invalid=$(MOCK_PRESSURE=1 CLEANUP_WORKTREES_PRESSURE_BUDGET=abc _budget_after_run)
	override=$(MOCK_PRESSURE=1 CLEANUP_WORKTREES_PRESSURE_BUDGET=300 _budget_after_run)
	if [[ "$routine" == 120 && "$pressured" == 900 && "$lifecycle" == 120 &&
		"$invalid" == 900 && "$override" == 300 ]] &&
		grep -q 'cleanup budget=900 reason=disk-critical' "$log"; then
		print_result "budget: pressure scales cleanup_worktrees outside lifecycle-only" 0
	else
		print_result "budget: pressure scales cleanup_worktrees outside lifecycle-only" 1 \
			"routine=${routine} pressured=${pressured} lifecycle=${lifecycle} invalid=${invalid} override=${override}"
	fi
	return 0
}

test_runtime_bundle_prune_under_disk_pressure() {
	local log="${TEST_DIR}/.aidevops/logs/cleanup_worktrees.log"
	local calls="${TEST_DIR}/bundle-prune-calls"
	local lifecycle="${TEST_DIR}/cleanup-lifecycle"
	mkdir -p "${TEST_DIR}/scripts" "${TEST_DIR}/.aidevops/runtime-bundles/b1/agents"
	ln -s "${TEST_DIR}/.aidevops/runtime-bundles/b1/agents" "${TEST_DIR}/.aidevops/agents"
	cat >"${TEST_DIR}/scripts/runtime-bundle-rollback-helper.sh" <<STUB
#!/usr/bin/env bash
printf 'BUNDLE_PRUNE\n' >>"${lifecycle}"
printf '%s|%s\n' "\${AIDEVOPS_RUNTIME_TRANSITION_LOCK_WAIT_SECONDS:-}" "\$*" >>"${calls}"
[[ "\${MOCK_BUNDLE_PRUNE_FAIL:-0}" == "1" ]] && exit 7
exit 0
STUB
	chmod +x "${TEST_DIR}/scripts/runtime-bundle-rollback-helper.sh"

	# 1) disk-critical runs bundle prune BEFORE cleanup_worktrees with default --max-count 5.
	: >"$calls"
	: >"$lifecycle"
	MOCK_PRESSURE=1 run_helper_in_isolation >/dev/null
	local prune_line="" cleanup_line=""
	prune_line=$(awk '/^BUNDLE_PRUNE$/ { print NR; exit }' "$lifecycle")
	cleanup_line=$(awk '/^CLEANUP$/ { print NR; exit }' "$lifecycle")
	if [[ -n "$prune_line" && -n "$cleanup_line" && "$prune_line" -lt "$cleanup_line" ]] &&
		grep -qx '5|prune --max-count 5' "$calls"; then
		print_result "bundle-prune: disk-critical prunes runtime bundles before worktree cleanup" 0
	else
		print_result "bundle-prune: disk-critical prunes runtime bundles before worktree cleanup" 1 \
			"prune_line=${prune_line} cleanup_line=${cleanup_line} calls=$(cat "$calls")"
	fi

	# 2) disk-headroom honours AIDEVOPS_RUNTIME_BUNDLE_PRESSURE_MAX_COUNT override.
	: >"$calls"
	rm -f "${TEST_DIR}/.aidevops/logs/cleanup_worktrees.last-run"
	MOCK_HEADROOM_LOW=1 AIDEVOPS_RUNTIME_BUNDLE_PRESSURE_MAX_COUNT=3 run_helper_in_isolation >/dev/null
	if grep -qx '5|prune --max-count 3' "$calls"; then
		print_result "bundle-prune: disk-headroom honours AIDEVOPS_RUNTIME_BUNDLE_PRESSURE_MAX_COUNT" 0
	else
		print_result "bundle-prune: disk-headroom honours AIDEVOPS_RUNTIME_BUNDLE_PRESSURE_MAX_COUNT" 1 "$(cat "$calls")"
	fi

	# 3) --lifecycle-only and routine runs skip bundle pruning.
	: >"$calls"
	rm -f "${TEST_DIR}/.aidevops/logs/cleanup_worktrees.last-run"
	MOCK_PRESSURE=1 run_helper_in_isolation --lifecycle-only >/dev/null
	rm -f "${TEST_DIR}/.aidevops/logs/cleanup_worktrees.last-run"
	MOCK_PRESSURE=0 run_helper_in_isolation >/dev/null
	if [[ ! -s "$calls" ]]; then
		print_result "bundle-prune: skipped for lifecycle-only and routine runs" 0
	else
		print_result "bundle-prune: skipped for lifecycle-only and routine runs" 1 "$(cat "$calls")"
	fi

	# 4) Non-zero exit from bundle prune is non-fatal (cleanup_worktrees still runs).
	: >"$calls"
	rm -f "${TEST_DIR}/.aidevops/logs/cleanup_worktrees.last-run" "${TEST_DIR}/mock-ran"
	MOCK_PRESSURE=1 MOCK_BUNDLE_PRUNE_FAIL=1 run_helper_in_isolation >/dev/null
	if [[ -f "${TEST_DIR}/mock-ran" ]] && grep -qE 'runtime-bundle pressure prune exited rc=[1-9][0-9]* \(non-fatal\)' "$log"; then
		print_result "bundle-prune: prune failure is logged and non-fatal" 0
	else
		print_result "bundle-prune: prune failure is logged and non-fatal" 1
	fi

	# 5) Non-symlink ~/.aidevops/agents skips bundle pruning cleanly.
	: >"$calls"
	rm -f "${TEST_DIR}/.aidevops/agents" "${TEST_DIR}/.aidevops/logs/cleanup_worktrees.last-run"
	mkdir -p "${TEST_DIR}/.aidevops/agents"
	MOCK_PRESSURE=1 run_helper_in_isolation >/dev/null
	if [[ ! -s "$calls" ]]; then
		print_result "bundle-prune: skipped when ~/.aidevops/agents is not a symlink" 0
	else
		print_result "bundle-prune: skipped when ~/.aidevops/agents is not a symlink" 1 "$(cat "$calls")"
	fi
	return 0
}

test_headroom_bypasses_cadence() {
	local logs="${TEST_DIR}/.aidevops/logs"
	mkdir -p "$logs"
	date +%s >"${logs}/cleanup_worktrees.last-run"
	MOCK_HEADROOM_LOW=1 run_helper_in_isolation >/dev/null
	if [[ "$(<"${TEST_DIR}/cleanup-budget")" == 900 ]] &&
		grep -q 'cleanup budget=900 reason=disk-headroom' "${logs}/cleanup_worktrees.log"; then
		print_result "headroom: pressure bypasses cadence with distinct reason" 0
	else
		print_result "headroom: pressure bypasses cadence with distinct reason" 1
	fi
	return 0
}

test_headroom_real_snapshot() {
	# Exercise the real probe without running retirement on this host.
	source "${SCRIPT_DIR}/../disk-capacity-lib.sh"
	if aidevops_disk_capacity_snapshot "$TEST_DIR" &&
		AIDEVOPS_WORKTREE_CLEANUP_FREE_KB=0 AIDEVOPS_WORKTREE_CLEANUP_FREE_PERCENT=100 aidevops_worktree_cleanup_headroom_low &&
		! AIDEVOPS_WORKTREE_CLEANUP_FREE_KB=0 AIDEVOPS_WORKTREE_CLEANUP_FREE_PERCENT=0 aidevops_worktree_cleanup_headroom_low; then
		print_result "headroom: real snapshot honors percentage overrides" 0
	else
		print_result "headroom: real snapshot honors percentage overrides" 1
	fi
	return 0
}

test_capacity_mode_is_scoped_and_locked() {
	local logs="${TEST_DIR}/.aidevops/logs" rc=0
	git init -q "${TEST_DIR}/repo"
	mkdir -p "$logs"
	date +%s >"${logs}/cleanup_worktrees.last-run"
	AIDEVOPS_WORKTREE_ARCHIVE_RETENTION_MODE=apply run_helper_in_isolation --capacity "${TEST_DIR}/repo" 7
	if [[ "$(<"${TEST_DIR}/capacity-ran")" == "7 ${TEST_DIR}/repo" &&
		! -e "${TEST_DIR}/mock-ran" && ! -e "${TEST_DIR}/maintenance-ran" &&
		! -e "${TEST_DIR}/compact-retention-ran" && ! -e "${TEST_DIR}/registry-reconcile-ran" &&
		! -e "${TEST_DIR}/dirty-prune-ran" && ! -d "${logs}/cleanup_worktrees.lock" ]]; then
		print_result "capacity: bypass cadence but not scope, maintenance or lock release" 0
	else
		print_result "capacity: bypass cadence but not scope, maintenance or lock release" 1
	fi
	mkdir "${logs}/cleanup_worktrees.lock"
	printf '%s\n' "$$" >"${logs}/cleanup_worktrees.lock/pid"
	rm -f "${TEST_DIR}/capacity-ran"
	env HOME="$TEST_DIR" bash "${TEST_DIR}/scripts/cleanup-worktrees-async-helper.sh" --capacity "${TEST_DIR}/repo" 7 || rc=$?
	if [[ "$rc" == 75 && ! -e "${TEST_DIR}/capacity-ran" ]]; then
		print_result "capacity: async lock contention returns actionable status without cleanup" 0
	else
		print_result "capacity: async lock contention returns actionable status without cleanup" 1
	fi
	return 0
}

test_turbo_cache_prune() {
	local repo="${TEST_DIR}/turbo-repo"
	local helper="${SCRIPT_DIR}/../worktree-artefact-reclaim.sh"
	mkdir -p "$repo/.turbo/cache"
	"$TEST_NATIVE_GIT" -C "$repo" init -q
	printf '.turbo/\n' >"$repo/.gitignore"
	printf '{}\n' >"$repo/turbo.json"
	printf 'old' >"$repo/.turbo/cache/old"
	printf 'new' >"$repo/.turbo/cache/new"
	touch -t 202001010000 "$repo/.turbo/cache/old"
	ln -s "$repo/turbo.json" "$repo/.turbo/cache/link"
	AIDEVOPS_TURBO_CACHE_MAX_SIZE=20G bash "$helper" --turbo-cache "$repo" >"$TEST_DIR/turbo-log"
	if [[ ! -e "$repo/.turbo/cache/old" && -f "$repo/.turbo/cache/new" && -L "$repo/.turbo/cache/link" ]] &&
		grep -q 'removed_files=1' "$TEST_DIR/turbo-log"; then
		print_result 'turbo: age pruning preserves new files and symlinks' 0
	else
		print_result 'turbo: age pruning preserves new files and symlinks' 1
	fi
	printf 'another' >"$repo/.turbo/cache/another"
	AIDEVOPS_TURBO_CACHE_MAX_SIZE=1 bash "$helper" --turbo-cache "$repo" >"$TEST_DIR/turbo-log"
	if [[ ! -e "$repo/.turbo/cache/new" && ! -e "$repo/.turbo/cache/another" && -L "$repo/.turbo/cache/link" ]]; then
		print_result 'turbo: size cap removes oldest regular entries' 0
	else
		print_result 'turbo: size cap removes oldest regular entries' 1
	fi
	printf 'preserve' >"$repo/.turbo/cache/keep"
	printf '' >"$repo/.gitignore"
	AIDEVOPS_TURBO_CACHE_MAX_SIZE=1 bash "$helper" --turbo-cache "$repo"
	if [[ -f "$repo/.turbo/cache/keep" ]]; then
		print_result 'turbo: nonignored cache is untouched' 0
	else
		print_result 'turbo: nonignored cache is untouched' 1
	fi
	return 0
}

main() {
	echo "Running cleanup-worktrees-async-helper.sh tests"
	echo "================================================"

	if [[ ! -f "$HELPER" ]]; then
		echo "ERROR: Helper not found at $HELPER"
		exit 1
	fi

	setup

	test_turbo_cache_prune
	teardown
	setup
	test_cold_start
	teardown
	setup
	test_registry_reconciliation_failure_is_isolated
	teardown
	setup
	test_last_run_updated

	# Must re-setup between tests that share state
	teardown
	setup
	test_cadence_gate

	teardown
	setup
	test_lock_held

	teardown
	setup
	test_stale_pid_reclaim

	local owner freshness
	for owner in missing empty invalid; do
		for freshness in old young; do
			teardown
			setup
			test_ownerless_lock "$owner" "$freshness"
		done
	done

	teardown
	setup
	test_failed_cleanup_no_last_run_update

	teardown
	setup
	test_skipped_cleanup_no_last_run_update

	teardown
	setup
	test_lock_released_after_run

	teardown
	setup
	test_term_exits_and_releases_lock

	teardown
	setup
	test_async_lock_helpers_install_terminating_traps

	teardown
	setup
	test_home_unset_uses_explicit_log_dir

	teardown
	setup
	test_recovery_maintenance_runs_once_per_cleanup

	teardown
	setup
	test_recovery_maintenance_preserves_deadline_diagnostics

	teardown
	setup
	test_archive_outcome_summary_is_logged

	local test_case
	for test_case in test_refusal_summary_counts_reasons_and_no_progress \
		test_refusal_summary_includes_registry_pass_reasons test_skipped_outcome_lines_and_refusal_preservation \
		test_missing_metadata_prune_runs_after_success \
		test_missing_metadata_prune_runs_when_cleanup_skipped \
		test_compact_retention_policy test_compact_retention_defaults_config_and_failure test_compact_retention_dry_run_cadence \
		test_lifecycle_only_never_expires_recovery test_capacity_mode_is_scoped_and_locked \
		test_cleanup_budget_scales_under_pressure test_runtime_bundle_prune_under_disk_pressure test_headroom_bypasses_cadence test_headroom_real_snapshot; do
		teardown
		setup
		"$test_case"
	done

	echo ""
	echo "Results: ${TESTS_PASSED}/${TESTS_RUN} passed, ${TESTS_FAILED} failed"

	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		exit 1
	fi
	return 0
}

main "$@"
