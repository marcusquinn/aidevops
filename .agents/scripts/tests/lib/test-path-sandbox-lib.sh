#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# PATH sandbox for "tool absent" and "minimal daemon PATH" test fixtures
# =============================================================================
# Tests that need a command to be absent used to restrict PATH to a list of
# system directories such as `/usr/bin:/bin`. That only works on FHS layouts:
# on NixOS coreutils, bash, fd, rg, jq and gh share one profile directory
# (`/run/current-system/sw/bin`), so the restricted PATH removes mkdir, rm,
# sort and dirname along with the tool under test, while on macOS the same
# list happens to omit fd only because Homebrew installs it elsewhere.
# Extending the directory list per platform has already failed once
# (27841e483b added /usr/local/bin:/opt/homebrew/bin after a Homebrew break).
#
# Contract
# --------
# - `test_path_sandbox <dir> <tool>...` creates <dir> and links each named
#   tool to the executable that the current PATH resolves (`type -P`). Use
#   <dir> as the whole PATH: every named tool is present and every unnamed
#   tool is absent, on any OS and filesystem layout.
# - Call it before restricting PATH. A named tool that the host cannot
#   resolve is a fixture error: it prints `FAIL:` and returns 1, so a missing
#   prerequisite is never mistaken for the absence the test asserts.
# - Builtins, functions and aliases are never linked; only files on PATH.
#
# Usage
# -----
#     # shellcheck source=./lib/test-path-sandbox-lib.sh
#     source "${SCRIPT_DIR}/lib/test-path-sandbox-lib.sh"
#     SANDBOX_BIN="${TEST_ROOT}/sandbox-bin"
#     test_path_sandbox "$SANDBOX_BIN" bash mkdir rm || exit 1
#     state=$(PATH="$SANDBOX_BIN" command_under_test)
# =============================================================================

if [[ -n "${_TEST_PATH_SANDBOX_LIB_LOADED:-}" ]]; then
	return 0 2>/dev/null || exit 0
fi
_TEST_PATH_SANDBOX_LIB_LOADED=1

# -----------------------------------------------------------------------------
# test_path_sandbox <dir> <tool>...
# -----------------------------------------------------------------------------
# Arguments:
#   $1 — sandbox directory; created when absent
#   Remaining arguments — command names to expose
#
# Returns:
#   0 when every named tool is linked, 1 otherwise (with FAIL: on stderr).
# -----------------------------------------------------------------------------
test_path_sandbox() {
	local sandbox_dir="$1"
	shift
	local tool=""
	local tool_path=""

	if [[ -z "$sandbox_dir" ]]; then
		printf 'FAIL: test_path_sandbox requires a sandbox directory\n' >&2
		return 1
	fi
	if ! mkdir -p "$sandbox_dir"; then
		printf 'FAIL: test_path_sandbox could not create %s\n' "$sandbox_dir" >&2
		return 1
	fi
	for tool in "$@"; do
		tool_path=$(type -P "$tool" 2>/dev/null || true)
		if [[ "$tool_path" != /* ]]; then
			printf 'FAIL: test_path_sandbox: %s is not available on the host PATH\n' "$tool" >&2
			return 1
		fi
		if ! ln -sfn "$tool_path" "${sandbox_dir}/${tool}"; then
			printf 'FAIL: test_path_sandbox could not link %s\n' "$tool" >&2
			return 1
		fi
	done
	return 0
}
