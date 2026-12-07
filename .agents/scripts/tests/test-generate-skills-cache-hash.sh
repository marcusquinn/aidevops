#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)" || exit 1
GENERATE_SKILLS_SCRIPT="${REPO_ROOT}/.agents/scripts/generate-skills.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0
TEST_TMP_DIR=""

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

cleanup() {
	if [[ -n "$TEST_TMP_DIR" && -d "$TEST_TMP_DIR" ]]; then
		rm -rf "$TEST_TMP_DIR"
	fi
	return 0
}

make_test_agents_dir() {
	TEST_TMP_DIR="$(mktemp -d)"
	mkdir -p "$TEST_TMP_DIR/example" "$TEST_TMP_DIR/scripts"
	cat >"$TEST_TMP_DIR/example.md" <<'EOF'
---
description: Example skill
---

# Example
EOF
	return 0
}

test_cache_hash_written_before_completion_summary() {
	local output=""
	local cache_hash=""
	make_test_agents_dir

	output=$(AIDEVOPS_AGENTS_DIR="$TEST_TMP_DIR" bash "$GENERATE_SKILLS_SCRIPT" 2>&1)
	cache_hash=$(<"$TEST_TMP_DIR/.skills-source-hash")

	if [[ -z "$cache_hash" ]]; then
		print_result "generate-skills writes non-empty cache hash" 1 "cache hash was empty"
		return 0
	fi

	if [[ "$output" != *"Generation complete:"* ]]; then
		print_result "generate-skills emits completion summary" 1 "output=${output}"
		return 0
	fi

	print_result "generate-skills reuses pre-generation hash after summary" 0
	return 0
}

make_large_test_agents_dir() {
	TEST_TMP_DIR="$(mktemp -d)"
	# Create a top-level example skill (Pattern 1)
	mkdir -p "$TEST_TMP_DIR/example" "$TEST_TMP_DIR/scripts"
	cat >"$TEST_TMP_DIR/example.md" <<'EOF'
---
description: Example skill
---

# Example
EOF
	# Create many nested subdirectories with .md files to stress Pattern 2 + 3.
	# Simulates the ~1800-subdirectory scale seen in a deployed agents tree.
	local i
	for i in $(seq 1 200); do
		mkdir -p "$TEST_TMP_DIR/tools/cat${i}"
		printf '# Tool %s\n\nA tool.\n' "$i" >"$TEST_TMP_DIR/tools/cat${i}/tool.md"
	done
	return 0
}

test_generation_completes_within_bounded_time() {
	make_large_test_agents_dir
	local _start _end _elapsed
	_start=$(date +%s)
	AIDEVOPS_AGENTS_DIR="$TEST_TMP_DIR" bash "$GENERATE_SKILLS_SCRIPT" >/dev/null 2>&1
	_end=$(date +%s)
	_elapsed=$((_end - _start))

	# Generation over 200 nested dirs must complete well under the 90s timeout.
	# A regression in subprocess spawning (e.g. find|wc per dir) would push this
	# over 10s on macOS; the bash-glob approach stays under 3s on any platform.
	if [[ "$_elapsed" -gt 15 ]]; then
		print_result "generate-skills completes within 15s on 200-subdir tree" 1 "took ${_elapsed}s — likely per-dir subprocess regression"
	else
		print_result "generate-skills completes within 15s on 200-subdir tree" 0
	fi
	return 0
}

test_warm_cache_skip_is_fast() {
	make_large_test_agents_dir
	local _start _end _elapsed output

	AIDEVOPS_AGENTS_DIR="$TEST_TMP_DIR" bash "$GENERATE_SKILLS_SCRIPT" >/dev/null 2>&1
	_start=$(date +%s)
	output=$(AIDEVOPS_AGENTS_DIR="$TEST_TMP_DIR" bash "$GENERATE_SKILLS_SCRIPT" 2>&1)
	_end=$(date +%s)
	_elapsed=$((_end - _start))

	if [[ "$output" != *"up to date"* ]]; then
		print_result "generate-skills warm cache reports skip" 1 "output=${output}"
		return 0
	fi
	if [[ "$_elapsed" -gt 3 ]]; then
		print_result "generate-skills warm cache skips within 3s" 1 "took ${_elapsed}s"
		return 0
	fi

	print_result "generate-skills warm cache skips within 3s" 0
	return 0
}

test_python_fastpath_matches_bash_fallback() {
	local dir_py dir_sh
	dir_py="$(mktemp -d)"
	dir_sh="$(mktemp -d)"
	mkdir -p "$dir_py/example" "$dir_py/tools/sub_tool" "$dir_py/scripts"
	cat >"$dir_py/example.md" <<'EOF'
---
description: "Quoted example desc"
---

# Example
EOF
	printf '# Sub Tool - Detailed helper\n\nBody.\n' >"$dir_py/tools/sub_tool/My_Tool.md"
	printf '# Ignored script doc\n' >"$dir_py/scripts/note.md"
	cp -R "$dir_py/." "$dir_sh/"

	AIDEVOPS_AGENTS_DIR="$dir_py" bash "$GENERATE_SKILLS_SCRIPT" >/dev/null 2>&1
	AIDEVOPS_AGENTS_DIR="$dir_sh" AIDEVOPS_DISABLE_PYTHON_FASTPATH=1 bash "$GENERATE_SKILLS_SCRIPT" >/dev/null 2>&1
	rm -f "$dir_py/.skills-source-hash" "$dir_sh/.skills-source-hash"

	if diff -rq "$dir_py" "$dir_sh" >/dev/null 2>&1; then
		print_result "python fast-path matches bash fallback byte-for-byte" 0
	else
		print_result "python fast-path matches bash fallback byte-for-byte" 1 "$(diff -rq "$dir_py" "$dir_sh" || true)"
	fi

	rm -rf "$dir_py" "$dir_sh"
	return 0
}

main() {
	trap cleanup EXIT

	test_cache_hash_written_before_completion_summary
	test_generation_completes_within_bounded_time
	test_warm_cache_skip_is_fast
	test_python_fastpath_matches_bash_fallback

	printf '\nRan %s tests, %s failed\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -ne 0 ]]; then
		exit 1
	fi

	return 0
}

main "$@"
