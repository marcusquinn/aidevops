#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
set -euo pipefail

TEST_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="${TEST_SCRIPT_DIR%/tests}"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
RG_BIN=$(command -v rg || true)
GREP_BIN=$(command -v grep)
BASH_BIN="$BASH"
ORIGINAL_PATH="$PATH"
# shellcheck source=../js-runtime-lib.sh
source "${SCRIPTS_DIR}/js-runtime-lib.sh"

assert_equal() {
	local expected="$1" actual="$2"
	if [[ "$expected" != "$actual" ]]; then
		printf 'FAIL: expected <%s>, got <%s>\n' "$expected" "$actual" >&2
		return 1
	fi
	return 0
}

fixture() {
	local tools="$1" tool
	PATH="$ORIGINAL_PATH"
	mkdir -p "$TEST_ROOT/bin space" "$TEST_ROOT/home" "$TEST_ROOT/empty"
	rm -f "$TEST_ROOT/bin space/"* "$TEST_ROOT/home/.bun/bin/bun"
	for tool in $tools; do
		# shellcheck disable=SC2016 # Expansions belong to the generated executable.
		printf '#!%s\nprintf "%%s\\n" "${0##*/}" "$@"\nexit "${JS_TEST_EXIT:-0}"\n' "$BASH_BIN" >"$TEST_ROOT/bin space/$tool"
		chmod +x "$TEST_ROOT/bin space/$tool"
	done
	HOME="$TEST_ROOT/home"
	PATH="$TEST_ROOT/bin space"
	unset _AIDEVOPS_JS_DETECTED AIDEVOPS_JS_PM AIDEVOPS_JS_RUNTIME AIDEVOPS_JS_RUNNER JS_TEST_EXIT
	return 0
}

test_preferences() {
	fixture 'bun node npm npx'
	js_runner_argv
	assert_equal "$PATH/bun" "${JS_RUNNER_ARGV[0]}"
	assert_equal x "${JS_RUNNER_ARGV[1]}"
	assert_equal "$PATH/bun" "$(js_runtime_bin)"
	assert_equal "$PATH/bun" "$(require_bun)"
	assert_equal $'npm\ninstall\n-g\n--ignore-scripts\npackage with spaces' "$(js_global_install 'package with spaces')"
	# A failed npm install must not run Bun, even when it is available.
	export JS_TEST_EXIT=7
	local status=0
	js_global_install example >"$TEST_ROOT/failed-install" || status=$?
	assert_equal 7 "$status"
	local output
	output=$(<"$TEST_ROOT/failed-install")
	assert_equal $'npm\ninstall\n-g\n--ignore-scripts\nexample' "$output"
	unset JS_TEST_EXIT
	js_runner_argv install
	assert_equal add "${JS_RUNNER_ARGV[1]}"
	js_runner_argv install-project
	assert_equal install "${JS_RUNNER_ARGV[1]}"
	js_runner_argv init
	assert_equal init "${JS_RUNNER_ARGV[1]}"
	fixture 'node npm npx'
	js_runner_argv
	assert_equal "$PATH/npx" "${JS_RUNNER_ARGV[0]}"
	assert_equal 1 "${#JS_RUNNER_ARGV[@]}"
	assert_equal "$PATH/node" "$(js_runtime_bin)"
	js_runner_argv install
	assert_equal "$PATH/npm" "${JS_RUNNER_ARGV[0]}"
	assert_equal install "${JS_RUNNER_ARGV[1]}"
	fixture bun
	assert_equal $'bun\ninstall\n-g\n--ignore-scripts\nexample' "$(js_global_install example)"
	return 0
}

test_overrides() {
	fixture 'bun node npm npx'
	AIDEVOPS_JS_RUNTIME=node
	assert_equal "$PATH/node" "$(js_runtime_bin)"
	AIDEVOPS_JS_RUNTIME=bun
	assert_equal "$PATH/bun" "$(js_runtime_bin)"
	AIDEVOPS_JS_PM=npm
	js_runner_argv
	assert_equal "$PATH/npx" "${JS_RUNNER_ARGV[0]}"
	js_runner_argv install
	assert_equal "$PATH/npm" "${JS_RUNNER_ARGV[0]}"
	AIDEVOPS_JS_PM=bun
	js_runner_argv install
	assert_equal "$PATH/bun" "${JS_RUNNER_ARGV[0]}"
	assert_equal $'npm\ninstall\n-g\n--ignore-scripts\nexample' "$(js_global_install example)"
	AIDEVOPS_JS_RUNNER=npx
	js_runner_argv
	assert_equal "$PATH/npx" "${JS_RUNNER_ARGV[0]}"
	AIDEVOPS_JS_RUNNER=bun
	js_runner_argv
	assert_equal "$PATH/bun" "${JS_RUNNER_ARGV[0]}"
	AIDEVOPS_JS_RUNTIME=invalid
	if js_runtime_bin; then return 1; fi
	AIDEVOPS_JS_RUNNER=invalid
	if js_runner_argv; then return 1; fi
	assert_equal 0 "${#JS_RUNNER_ARGV[@]}"
	AIDEVOPS_JS_PM=invalid
	if js_runner_argv install; then return 1; fi
	if js_runner_argv invalid; then return 1; fi
	return 0
}

test_missing() {
	fixture ''
	if js_runtime_bin || js_runner_argv || js_global_install example || require_bun; then return 1; fi
	assert_equal 0 "${#JS_RUNNER_ARGV[@]}"
	fixture 'node npm npx'
	AIDEVOPS_JS_RUNTIME=bun
	if js_runtime_bin || require_bun; then return 1; fi
	AIDEVOPS_JS_RUNNER=bun
	if js_runner_argv; then return 1; fi
	AIDEVOPS_JS_PM=bun
	if js_runner_argv install; then return 1; fi
	fixture bun
	AIDEVOPS_JS_RUNTIME=node
	if js_runtime_bin; then return 1; fi
	AIDEVOPS_JS_RUNNER=npx
	if js_runner_argv; then return 1; fi
	AIDEVOPS_JS_PM=npm
	if js_runner_argv install; then return 1; fi
	return 0
}

test_lazy_and_fallback() {
	fixture 'bun node npm npx'
	# Sourcing twice must neither probe commands nor initialise the cache.
	unset _AIDEVOPS_JS_RUNTIME_LIB_LOADED
	command() {
		printf 'unexpected detection\n' >&2
		return 1
	}
	source "${SCRIPTS_DIR}/js-runtime-lib.sh"
	source "${SCRIPTS_DIR}/js-runtime-lib.sh"
	[[ -z "${_AIDEVOPS_JS_DETECTED+x}" ]]
	unset -f command
	js_runner_argv
	local selected="${JS_RUNNER_ARGV[0]}"
	# shellcheck disable=SC2123 # Deliberately empty search directory tests caching.
	PATH="$TEST_ROOT/empty"
	js_runner_argv
	assert_equal "$selected" "${JS_RUNNER_ARGV[0]}"
	PATH="$ORIGINAL_PATH"
	mkdir -p "$TEST_ROOT/home/.bun/bin"
	cp "$TEST_ROOT/bin space/bun" "$TEST_ROOT/home/.bun/bin/bun"
	# shellcheck disable=SC2123 # Bun must be discovered outside the search path.
	PATH="$TEST_ROOT/empty"
	unset _AIDEVOPS_JS_DETECTED
	js_runner_argv
	assert_equal "$HOME/.bun/bin/bun" "${JS_RUNNER_ARGV[0]}"
	assert_equal "$HOME/.bun/bin/bun" "$(require_bun)"
	assert_equal "$HOME/.bun/bin/bun" "$(js_runtime_bin)"
	assert_equal $'bun\nx\nargument with spaces' "$("${JS_RUNNER_ARGV[@]}" 'argument with spaces')"
	return 0
}

check_ratchet() {
	local root="$1" matches="" path count total=0
	# Re-measure with rg -c -F 'command -v '"bun" .agents/scripts/,
	# excluding js-runtime-lib.sh, dev-browser-helper.sh and setup/ below.
	local baseline=5
	local pattern='command -v '"bun"
	local status=0
	if [[ -n "$RG_BIN" ]]; then
		matches=$("$RG_BIN" -c -F "$pattern" "$root" -g '*.sh' \
			-g '!js-runtime-lib.sh' -g '!dev-browser-helper.sh' -g '!**/setup/**') || status=$?
	else
		# Minimal hosted runners need not install ripgrep to run shell suites.
		matches=$("$GREP_BIN" -R -c -F --include='*.sh' --exclude=js-runtime-lib.sh \
			--exclude=dev-browser-helper.sh --exclude-dir=setup "$pattern" "$root") || status=$?
	fi
	[[ "$status" -le 1 ]] || return 1
	while IFS=: read -r path count; do
		[[ -n "$path" ]] || continue
		[[ "$count" -gt 0 ]] || continue
		# Each grandfathered script has one match; agno's is generated code only.
		case "${path#"$root"/}" in
		worktree-helper-add.sh | tool-version-check.sh | agno-setup.sh | opencode-runtime-switch-helper.sh | generate-runtime-config.sh)
			[[ "$count" -le 1 ]] || return 1
			;;
		*)
			printf 'New ad-hoc Bun detection: %s\n' "$path" >&2
			return 1
			;;
		esac
		total=$((total + count))
	done <<<"$matches"
	[[ "$total" -le "$baseline" ]] || return 1
	return 0
}

test_ratchet() {
	check_ratchet "$SCRIPTS_DIR"
	RG_BIN='' check_ratchet "$SCRIPTS_DIR"
	PATH="$ORIGINAL_PATH"
	mkdir -p "$TEST_ROOT/ratchet"
	printf '%s\n' 'if command -v '"bun; then :; fi" >"$TEST_ROOT/ratchet/injected.sh"
	if check_ratchet "$TEST_ROOT/ratchet"; then return 1; fi
	if RG_BIN='' check_ratchet "$TEST_ROOT/ratchet"; then return 1; fi
	return 0
}

test_shared_constants() {
	source "${SCRIPTS_DIR}/shared-constants.sh"
	source "${SCRIPTS_DIR}/shared-constants.sh"
	[[ -z "${_AIDEVOPS_JS_DETECTED+x}" ]]
	fixture 'bun node npm npx'
	js_runner_argv
	[[ -x "${JS_RUNNER_ARGV[0]}" ]]
	AIDEVOPS_JS_RUNNER=npx js_runner_argv
	[[ "${JS_RUNNER_ARGV[0]}" == */npx ]]
	return 0
}

test_toon_caller() {
	# Existing main needs padded optional arguments under nounset, even for help.
	source "${SCRIPTS_DIR}/toon-helper.sh" --help '' '' '' '' >"$TEST_ROOT/toon-help"
	fixture 'bun node npm npx'
	check_toon
	assert_equal "$PATH/bun" "${JS_RUNNER_ARGV[0]}"
	AIDEVOPS_JS_RUNNER=npx
	check_toon
	assert_equal "$PATH/npx" "${JS_RUNNER_ARGV[0]}"
	fixture ''
	if check_toon; then return 1; fi
	return 0
}

test_pdf_caller() {
	source "${SCRIPTS_DIR}/pdf-helper.sh" --help >"$TEST_ROOT/pdf-help"
	fixture 'bun node npm npx'
	assert_equal $'bun\n-e\nconsole.log(1)' "$(run_script 'console.log(1)')"
	AIDEVOPS_JS_RUNTIME=node
	assert_equal $'node\n--input-type=module\n-e\nconsole.log(1)' "$(run_script 'console.log(1)')"
	fixture ''
	if run_script 'console.log(1)'; then return 1; fi
	return 0
}

for test_case in test_preferences test_overrides test_missing test_lazy_and_fallback test_ratchet \
	test_shared_constants test_toon_caller test_pdf_caller; do
	# Each case keeps strict mode and its stubbed PATH inside a separate shell.
	("$test_case")
	printf 'PASS %s\n' "$test_case"
done
printf 'All JavaScript runtime selection tests passed\n'
