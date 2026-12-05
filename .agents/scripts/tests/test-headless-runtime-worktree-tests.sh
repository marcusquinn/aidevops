#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Worker worktree ownership, continuation, and launch-path tests.

# This file is sourced by test-headless-runtime-harness.sh after the shared test
# harness and headless runtime helper have been initialized.
[[ -n "${_TEST_HEADLESS_RUNTIME_WORKTREE_TESTS_LOADED:-}" ]] && return 0
_TEST_HEADLESS_RUNTIME_WORKTREE_TESTS_LOADED=1

# Match the harness directory when sourced without an initialized SCRIPT_DIR.
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

# GH#41376: the ownership fence re-reads unknown/lost results with a backoff;
# keep the pause out of these tests (the fence cases drive the retries directly).
export AIDEVOPS_OWNERSHIP_FENCE_RETRY_DELAY=0

# shellcheck source=./test-headless-runtime-worktree-tests-claims.sh
# shellcheck disable=SC1091  # test module resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/test-headless-runtime-worktree-tests-claims.sh"

# shellcheck source=./test-headless-runtime-worktree-tests-continuation.sh
# shellcheck disable=SC1091  # test module resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/test-headless-runtime-worktree-tests-continuation.sh"

# shellcheck source=./test-headless-runtime-worktree-tests-lockfile.sh
# shellcheck disable=SC1091  # test module resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/test-headless-runtime-worktree-tests-lockfile.sh"

# shellcheck source=./test-headless-runtime-worktree-tests-authority.sh
# shellcheck disable=SC1091  # test module resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/test-headless-runtime-worktree-tests-authority.sh"

# shellcheck source=./test-headless-runtime-worktree-tests-launch.sh
# shellcheck disable=SC1091  # test module resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/test-headless-runtime-worktree-tests-launch.sh"
