#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-stdout-narration-hygiene.sh — GH#20212 regression tests
#
# Verifies that "data-returning" functions do not emit ANSI colour codes or
# banner narration to stdout. Root cause: worktree-helper.sh cmd_clean and
# pre-commit-hook.sh main_pre_push/main_pre_commit wrote coloured banners to
# stdout, poisoning callers that used $(…) command substitution.
#
# Two concrete failures from GH#20212:
#   1. pulse-canonical-maintenance.sh:334 — sweep_count=$((sweep_count + removed))
#      where removed=$(_stale_worktree_sweep_single_repo …) → called
#      worktree-helper.sh clean --auto → banner "[1mChecking for worktrees..."
#      leaked into $removed → arithmetic crash.
#   2. claim-task-id.sh:792 — first_id=$((first_id + i)) where first_id was
#      captured via $(allocate_online …) → allocate_online ran git push → hook
#      emitted "${BLUE}Pre-push Quality Validation" to stdout → arithmetic crash.
#
# Tests cover:
#   1. worktree-helper.sh clean --auto: stdout empty
#   2. worktree-helper.sh clean --auto: no ANSI on stdout
#   3. worktree-helper.sh clean --auto: arithmetic-safe in $(( ))
#   4. pre-commit-hook.sh main_pre_push: no ANSI on stdout
#   5. pre-commit-hook.sh main_pre_commit: no ANSI on stdout

set -u

SCRIPT_DIR_TEST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="${SCRIPT_DIR_TEST}/.."
WORKTREE_HELPER="${SCRIPTS_DIR}/worktree-helper.sh"
PRE_COMMIT_HOOK="${SCRIPTS_DIR}/pre-commit-hook.sh"

if [[ -t 1 ]]; then
	TEST_GREEN=$'\033[0;32m'
	TEST_RED=$'\033[0;31m'
	TEST_BLUE=$'\033[0;34m'
	TEST_NC=$'\033[0m'
else
	TEST_GREEN="" TEST_RED="" TEST_BLUE="" TEST_NC=""
fi

PASS=0
FAIL=0
ERRORS=""

pass() {
	local name="${1:-}"
	printf '  %sPASS%s %s\n' "$TEST_GREEN" "$TEST_NC" "$name"
	PASS=$((PASS + 1))
	return 0
}

fail() {
	local name="${1:-}"
	local detail="${2:-}"
	printf '  %sFAIL%s %s\n' "$TEST_RED" "$TEST_NC" "$name"
	[[ -n "$detail" ]] && printf '       %s\n' "$detail"
	FAIL=$((FAIL + 1))
	ERRORS="${ERRORS}\n  - ${name}: ${detail}"
	return 0
}

# Returns 0 (true) if $1 contains an ANSI ESC sequence (\033[).
# Uses bash pattern matching — portable, no grep -P required.
_contains_ansi() {
	local str="$1"
	[[ "$str" == *$'\033'* ]]
	return $?
}

TMP=$(mktemp -d -t "narration-hygiene.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT

# Keep registry cleanup away from real session state and global Git hooks.
TMP=$(cd "$TMP" && pwd -P)
export HOME="${TMP}/home"
export XDG_CONFIG_HOME="${TMP}/config"
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_SYSTEM=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export AIDEVOPS_LIFECYCLE_STATE_DIR="${TMP}/registry"
export AIDEVOPS_WORKTREE_ARCHIVE_ROOT="${TMP}/archives"
mkdir -p "$HOME/.config/aidevops"
python3 -B "${WORKTREE_HELPER%/*}/../worker-lifecycle/worker-registry.py" \
	--state-dir "$AIDEVOPS_LIFECYCLE_STATE_DIR" init >/dev/null || exit 1

# Keep fixture commands offline, including cleanup's receipt reconciliation and
# the pre-push hook's advisory SonarCloud lookup. Never use the runner's gh auth.
mkdir -p "${TMP}/bin"
printf '#!/usr/bin/env bash\nexit 1\n' >"${TMP}/bin/gh"
printf '#!/usr/bin/env bash\nexit 1\n' >"${TMP}/bin/curl"
chmod +x "${TMP}/bin/gh" "${TMP}/bin/curl"

# Create a minimal git repo in $1 with one empty commit.
_setup_git_repo() {
	local dir="$1"
	git -C "$dir" init -q 2>/dev/null
	git -C "$dir" config user.email "test@test.invalid" 2>/dev/null
	git -C "$dir" config user.name "Test" 2>/dev/null
	# Disable inherited/template hooks only here; tests invoke real hooks below.
	git -c core.hooksPath=/dev/null -C "$dir" commit --allow-empty -m "init" -q 2>/dev/null
	jq -n --arg path "$dir" '{initialized_repos:[{slug:"test/hygiene",path:$path}]}' >"$HOME/.config/aidevops/repos.json"
	return 0
}

# ---------------------------------------------------------------------------
# Test 1: worktree-helper.sh clean --auto produces empty stdout
# ---------------------------------------------------------------------------
test_worktree_clean_auto_stdout_empty() {
	local name="worktree-helper.sh clean --auto: stdout is empty (no narration leaked)"
	local repo="${TMP}/repo-t1"
	mkdir -p "$repo"
	_setup_git_repo "$repo"

	local captured_stdout
	captured_stdout=$(cd "$repo" && PATH="${TMP}/bin:${PATH}" bash "$WORKTREE_HELPER" clean --auto 2>/dev/null) || {
		fail "$name" "cleanup command failed"
		return 0
	}

	if [[ -n "$captured_stdout" ]]; then
		fail "$name" "expected empty stdout, got: $(printf '%q' "$captured_stdout")"
	else
		pass "$name"
	fi
	return 0
}

# ---------------------------------------------------------------------------
# Test 2: worktree-helper.sh clean --auto stdout contains no ANSI codes
# (Covers the case where a plain-text message might slip through even if
# the empty-stdout check above relaxes in future.)
# ---------------------------------------------------------------------------
test_worktree_clean_auto_no_ansi_stdout() {
	local name="worktree-helper.sh clean --auto: no ANSI escape codes on stdout"
	local repo="${TMP}/repo-t2"
	mkdir -p "$repo"
	_setup_git_repo "$repo"

	local captured_stdout
	captured_stdout=$(cd "$repo" && PATH="${TMP}/bin:${PATH}" bash "$WORKTREE_HELPER" clean --auto 2>/dev/null) || {
		fail "$name" "cleanup command failed"
		return 0
	}

	if _contains_ansi "$captured_stdout"; then
		fail "$name" "stdout contains ANSI: $(printf '%q' "$captured_stdout")"
	else
		pass "$name"
	fi
	return 0
}

# ---------------------------------------------------------------------------
# Test 3: worktree-helper.sh clean --auto stdout is arithmetic-safe
# Reproduces the exact pattern from pulse-canonical-maintenance.sh:
#   removed=$(_stale_worktree_sweep_single_repo …)
#   sweep_count=$((sweep_count + removed))
# ---------------------------------------------------------------------------
test_worktree_clean_auto_arithmetic_safe() {
	local name="worktree-helper.sh clean --auto: captured stdout is arithmetic-safe in \$(( ))"
	local repo="${TMP}/repo-t3"
	mkdir -p "$repo"
	_setup_git_repo "$repo"

	local captured_stdout
	captured_stdout=$(cd "$repo" && PATH="${TMP}/bin:${PATH}" bash "$WORKTREE_HELPER" clean --auto 2>/dev/null) || {
		fail "$name" "cleanup command failed"
		return 0
	}

	# Simulate: sweep_count=$((0 + captured_stdout))
	local arith_result=0
	if ! arith_result=$(( 0 + ${captured_stdout:-0} )) 2>/dev/null; then
		fail "$name" "arithmetic failed with captured stdout: $(printf '%q' "$captured_stdout")"
	else
		pass "$name"
		# arith_result is intentionally unused — we only test that arithmetic doesn't crash
		: "$arith_result"
	fi
	return 0
}

# ---------------------------------------------------------------------------
# Test 4: pre-commit-hook.sh main_pre_push stdout has no ANSI codes
# Runs the real entrypoint in an empty fixture repo, with advisory network
# commands stubbed. Sourcing the hook would execute main before any stubs.
# ---------------------------------------------------------------------------
test_pre_push_banner_no_ansi_stdout() {
	local name="pre-commit-hook.sh main_pre_push: banner written to stderr, not stdout"

	local repo="${TMP}/repo-t4"
	mkdir -p "$repo"
	_setup_git_repo "$repo"
	local stderr_file="${TMP}/pre-push.stderr"
	local captured_stdout
	captured_stdout=$(cd "$repo" && PATH="${TMP}/bin:${PATH}" HOOK_MODE=pre-push \
		AIDEVOPS_SKIP_CODERABBIT_CLI_REVIEW=1 bash "$PRE_COMMIT_HOOK" 2>"$stderr_file") || {
		fail "$name" "pre-push command failed"
		return 0
	}

	if ! grep -q 'Pre-push Quality Validation' "$stderr_file"; then
		fail "$name" "expected pre-push banner on stderr"
	elif _contains_ansi "$captured_stdout"; then
		fail "$name" "stdout contains ANSI: $(printf '%q' "$captured_stdout")"
	else
		pass "$name"
	fi
	return 0
}

# ---------------------------------------------------------------------------
# Test 5: pre-commit-hook.sh main_pre_commit stdout has no ANSI codes
# Tests the "no shell files modified" early-exit path (most common).
# ---------------------------------------------------------------------------
test_pre_commit_banner_no_ansi_stdout() {
	local name="pre-commit-hook.sh main_pre_commit: banner written to stderr, not stdout"

	local repo="${TMP}/repo-t5"
	mkdir -p "$repo"
	_setup_git_repo "$repo"
	local stderr_file="${TMP}/pre-commit.stderr"
	local captured_stdout
	captured_stdout=$(cd "$repo" && PATH="${TMP}/bin:${PATH}" HOOK_MODE=pre-commit \
		bash "$PRE_COMMIT_HOOK" 2>"$stderr_file") || {
		fail "$name" "pre-commit command failed"
		return 0
	}

	if ! grep -q 'Pre-commit Quality Validation' "$stderr_file"; then
		fail "$name" "expected pre-commit banner on stderr"
	elif _contains_ansi "$captured_stdout"; then
		fail "$name" "stdout contains ANSI: $(printf '%q' "$captured_stdout")"
	else
		pass "$name"
	fi
	return 0
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
	printf '%stest-stdout-narration-hygiene.sh — GH#20212 regression%s\n' \
		"$TEST_BLUE" "$TEST_NC"
	printf '==========================================================\n\n'

	test_worktree_clean_auto_stdout_empty
	test_worktree_clean_auto_no_ansi_stdout
	test_worktree_clean_auto_arithmetic_safe
	test_pre_push_banner_no_ansi_stdout
	test_pre_commit_banner_no_ansi_stdout

	printf '\n'
	printf 'Results: %d passed, %d failed\n' "$PASS" "$FAIL"
	if [[ "$FAIL" -gt 0 ]]; then
		printf '\nFailed tests:%b\n' "$ERRORS"
		return 1
	fi
	return 0
}

main "$@"
