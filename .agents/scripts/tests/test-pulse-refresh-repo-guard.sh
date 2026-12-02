#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression tests for pulse preflight repo refresh guard (GH#23542).

set -euo pipefail

TEST_SCRIPTS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEST_ROOT=""
TESTS_RUN=0
TESTS_FAILED=0

print_result() {
	local name="$1"
	local rc="$2"
	local extra="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$rc" -eq 0 ]]; then
		printf 'PASS %s\n' "$name"
		return 0
	fi
	printf 'FAIL %s %s\n' "$name" "$extra"
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

setup_sandbox() {
	TEST_ROOT=$(mktemp -d)
	export HOME="${TEST_ROOT}/home"
	mkdir -p "${HOME}/.aidevops/logs" "${HOME}/.aidevops/.agent-workspace"
	export LOGFILE="${TEST_ROOT}/pulse.log"
	export SCRIPT_DIR="$TEST_SCRIPTS_DIR"
	touch "$LOGFILE"
	git config --global commit.gpgsign false >/dev/null 2>&1 || true
	git config --global tag.gpgsign false >/dev/null 2>&1 || true
	git config --global init.defaultBranch main >/dev/null 2>&1 || true
	export GIT_CONFIG_NOSYSTEM=1
	export GIT_AUTHOR_NAME="Test"
	export GIT_AUTHOR_EMAIL="test@example.com"
	export GIT_COMMITTER_NAME="Test"
	export GIT_COMMITTER_EMAIL="test@example.com"
	return 0
}

teardown_sandbox() {
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	return 0
}

setup_deleted_upstream_repo() {
	local bare_dir="${TEST_ROOT}/origin.git"
	local clone_dir="${TEST_ROOT}/repo"
	git init --bare "$bare_dir" >/dev/null 2>&1
	git clone "$bare_dir" "$clone_dir" >/dev/null 2>&1
	(
		cd "$clone_dir" || exit 1
		git checkout -b main >/dev/null 2>&1
		printf 'initial\n' >file.txt
		git add file.txt
		git commit -m "initial" >/dev/null 2>&1
		git push -u origin main >/dev/null 2>&1
		git checkout -b deleted-branch >/dev/null 2>&1
		printf 'feature\n' >feature.txt
		git add feature.txt
		git commit -m "feature" >/dev/null 2>&1
		git push -u origin deleted-branch >/dev/null 2>&1
		git push origin --delete deleted-branch >/dev/null 2>&1
		git remote set-head origin main >/dev/null 2>&1
	)
	git --git-dir="$bare_dir" symbolic-ref HEAD refs/heads/main >/dev/null 2>&1
	printf '%s\n' "$clone_dir"
	return 0
}

setup_missing_default_upstream_repo() {
	local bare_dir="${TEST_ROOT}/missing-default-origin.git"
	local clone_dir="${TEST_ROOT}/missing-default-repo"
	git init --bare "$bare_dir" >/dev/null 2>&1
	git clone "$bare_dir" "$clone_dir" >/dev/null 2>&1
	(
		cd "$clone_dir" || exit 1
		git checkout -b main >/dev/null 2>&1
		printf 'initial\n' >file.txt
		git add file.txt
		git commit -m "initial" >/dev/null 2>&1
		git push -u origin main >/dev/null 2>&1
		git remote set-head origin main >/dev/null 2>&1
	)
	git --git-dir="$bare_dir" update-ref -d refs/heads/main >/dev/null 2>&1
	printf '%s\n' "$clone_dir"
	return 0
}

setup_drifted_canonical_repo() {
	local bare_dir="${TEST_ROOT}/canonical-origin.git"
	local clone_dir="${TEST_ROOT}/canonical-repo"
	git init --bare "$bare_dir" >/dev/null 2>&1
	git clone "$bare_dir" "$clone_dir" >/dev/null 2>&1
	(
		cd "$clone_dir" || exit 1
		git checkout -b main >/dev/null 2>&1
		printf 'initial\n' >file.txt
		git add file.txt
		git commit -m "initial" >/dev/null 2>&1
		printf 'remote update\n' >>file.txt
		git add file.txt
		git commit -m "remote update" >/dev/null 2>&1
		git push -u origin main >/dev/null 2>&1
		git remote set-head origin main >/dev/null 2>&1
		git reset --hard HEAD^ >/dev/null 2>&1
	)
	git --git-dir="$bare_dir" symbolic-ref HEAD refs/heads/main >/dev/null 2>&1
	printf '%s\n' "$clone_dir"
	return 0
}

test_refresh_skips_deleted_noncanonical_upstream() {
	local clone_dir=""
	clone_dir=$(setup_deleted_upstream_repo)
	true >"$LOGFILE"
	_pulse_refresh_repo "$clone_dir"

	if grep -Fq "refresh skipped: noncanonical or missing upstream" "$LOGFILE" && \
	   ! grep -Fq "attempting canonical-recovery" "$LOGFILE" && \
	   ! grep -Fq "git pull --ff-only failed" "$LOGFILE"; then
		print_result "deleted upstream refresh is skipped without recovery" 0
		return 0
	fi
	print_result "deleted upstream refresh is skipped without recovery" 1 "$(tr '\n' ' ' <"$LOGFILE")"
	return 0
}

test_refresh_distinguishes_unverifiable_upstream() {
	local clone_dir=""
	clone_dir=$(setup_deleted_upstream_repo)
	(
		cd "$clone_dir" || exit 1
		git checkout main >/dev/null 2>&1
		git remote set-url origin "${TEST_ROOT}/missing-origin.git" >/dev/null 2>&1
	)
	_PULSE_REFRESHED_THIS_CYCLE=()
	true >"$LOGFILE"
	_pulse_refresh_repo "$clone_dir"

	if grep -Fq "could not verify upstream origin/main" "$LOGFILE" && \
	   grep -Fq "git ls-remote exited" "$LOGFILE" && \
	   ! grep -Fq "upstream origin/main does not exist" "$LOGFILE" && \
	   ! grep -Fq "git pull --ff-only failed" "$LOGFILE"; then
		print_result "unverifiable upstream is not logged as missing" 0
		return 0
	fi
	print_result "unverifiable upstream is not logged as missing" 1 "$(tr '\n' ' ' <"$LOGFILE")"
	return 0
}

test_refresh_logs_missing_upstream_only_for_exit_two() {
	local clone_dir=""
	clone_dir=$(setup_missing_default_upstream_repo)
	_PULSE_REFRESHED_THIS_CYCLE=()
	true >"$LOGFILE"
	_pulse_refresh_repo "$clone_dir"

	if grep -Fq "upstream origin/main does not exist" "$LOGFILE" && \
	   ! grep -Fq "could not verify upstream origin/main" "$LOGFILE" && \
	   ! grep -Fq "git pull --ff-only failed" "$LOGFILE"; then
		print_result "missing upstream is logged only for ls-remote exit 2" 0
		return 0
	fi
	print_result "missing upstream is logged only for ls-remote exit 2" 1 "$(tr '\n' ' ' <"$LOGFILE")"
	return 0
}

test_refresh_uses_explicit_default_branch_for_drift_diagnostic() {
	local clone_dir=""
	clone_dir=$(setup_drifted_canonical_repo)
	_PULSE_REFRESHED_THIS_CYCLE=()
	true >"$LOGFILE"
	_pulse_refresh_repo "$clone_dir"

	if grep -Fq "differs from origin/main" "$LOGFILE" &&
		! grep -Fq "remote diagnostic failed" "$LOGFILE"; then
		print_result "canonical drift diagnostic uses the explicit default branch" 0
		return 0
	fi
	print_result "canonical drift diagnostic uses the explicit default branch" 1 "$(tr '\n' ' ' <"$LOGFILE")"
	return 0
}

# GH#41108: origin/HEAD outlived a remote default-branch rename.
test_refresh_reports_moved_default_once_per_ttl() {
	local clone_dir=""
	local advisory_glob_count=0
	clone_dir=$(setup_drifted_canonical_repo)
	git -C "$clone_dir" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/dev
	local advisory_dir="${HOME}/.aidevops/advisories"
	local cycle=""
	true >"$LOGFILE"
	for cycle in 1 2; do
		_PULSE_REFRESHED_THIS_CYCLE=()
		_pulse_refresh_repo "$clone_dir"
	done
	advisory_glob_count=$(find "$advisory_dir" -name 'canonical-default-moved-*.advisory' 2>/dev/null | wc -l | tr -d ' ')
	local rc=1
	if [[ "$(grep -c "canonical_default_branch_moved" "$LOGFILE")" == "1" ]] &&
		grep -Fq "follow-default --repo ${clone_dir}" "$LOGFILE" &&
		! grep -Fq "upstream is not configured" "$LOGFILE" &&
		[[ "$advisory_glob_count" == "1" ]]; then
		git -C "$clone_dir" remote set-head origin main >/dev/null 2>&1
		_PULSE_REFRESHED_THIS_CYCLE=()
		_pulse_refresh_repo "$clone_dir"
		advisory_glob_count=$(find "$advisory_dir" -name 'canonical-default-moved-*.advisory' 2>/dev/null | wc -l | tr -d ' ')
		[[ "$advisory_glob_count" == "0" ]] && rc=0
	fi
	print_result "dangling origin/HEAD is reported once per TTL and clears after follow" "$rc" "$(tr '\n' ' ' <"$LOGFILE")"
	return 0
}

main() {
	setup_sandbox
	trap teardown_sandbox EXIT
	# shellcheck source=/dev/null
	source "${TEST_SCRIPTS_DIR}/pulse-canonical-maintenance.sh"
	# shellcheck source=/dev/null
	source "${TEST_SCRIPTS_DIR}/pulse-wrapper-cycle.sh"
	declare -g -A _PULSE_REFRESHED_THIS_CYCLE=()
	test_refresh_skips_deleted_noncanonical_upstream
	test_refresh_distinguishes_unverifiable_upstream
	test_refresh_logs_missing_upstream_only_for_exit_two
	test_refresh_uses_explicit_default_branch_for_drift_diagnostic
	test_refresh_reports_moved_default_once_per_ttl
	printf 'Tests run: %d\nTests failed: %d\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
