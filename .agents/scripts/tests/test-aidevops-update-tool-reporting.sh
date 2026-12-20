#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression coverage for GH#32137: the default aidevops update path maintains
# installed tools without prompting, then reports any unresolved drift.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
UPDATE_LIB="$REPO_ROOT/.agents/scripts/aidevops-cli/aidevops-update-lib.sh"
TEST_TMP_PARENT="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
mkdir -p "$TEST_TMP_PARENT"
SANDBOX="$(mktemp -d "${TEST_TMP_PARENT}/gh29712-XXXXXX")"
trap 'rm -rf "$SANDBOX"' EXIT

SYSTEM_PATH="$PATH"
PASS_COUNT=0
FAIL_COUNT=0
REPORT_OUTPUT=""
REPORT_RC=0
MUTATION_LOG="$SANDBOX/state/mutation-calls"

pass() {
	local name="$1"
	printf 'PASS: %s\n' "$name"
	PASS_COUNT=$((PASS_COUNT + 1))
	return 0
}

fail() {
	local name="$1"
	local detail="$2"
	printf 'FAIL: %s — %s\n' "$name" "$detail" >&2
	FAIL_COUNT=$((FAIL_COUNT + 1))
	return 0
}

assert_eq() {
	local name="$1"
	local expected="$2"
	local actual="$3"
	if [[ "$actual" == "$expected" ]]; then
		pass "$name"
	else
		fail "$name" "expected ${expected}, got ${actual}"
	fi
	return 0
}

assert_contains() {
	local name="$1"
	local needle="$2"
	local haystack="$3"
	if [[ "$haystack" == *"$needle"* ]]; then
		pass "$name"
	else
		fail "$name" "missing ${needle}"
	fi
	return 0
}

assert_not_contains() {
	local name="$1"
	local needle="$2"
	local haystack="$3"
	if [[ "$haystack" == *"$needle"* ]]; then
		fail "$name" "unexpected ${needle}"
	else
		pass "$name"
	fi
	return 0
}

extract_function() {
	local output_file="$1"
	awk '
		/^(_update_semver_lt|_update_converge_opencode_v2|_update_report_opencode_pin|_update_check_tools)\(\)[[:space:]]*\{/ { capturing = 1; depth = 0 }
		capturing {
			print
			line = $0
			open_count = gsub(/\{/, "", line)
			line = $0
			close_count = gsub(/\}/, "", line)
			depth += open_count - close_count
			if (depth == 0) capturing = 0
		}
	' "$UPDATE_LIB" >"$output_file"
	if [[ ! -s "$output_file" ]]; then
		printf 'FAIL: could not extract _update_check_tools\n' >&2
		exit 1
	fi
	return 0
}

write_executable() {
	local path="$1"
	local body="$2"
	mkdir -p "$(dirname "$path")"
	printf '%s\n' "$body" >"$path"
	chmod +x "$path"
	return 0
}

set_versions() {
	local opencode_installed="$1"
	local opencode_registry="$2"
	local gh_installed="$3"
	local gh_registry="$4"
	printf '%s\n' "$opencode_installed" >"$SANDBOX/state/opencode-installed"
	printf '%s\n' "$opencode_registry" >"$SANDBOX/state/opencode-registry"
	printf '%s\n' "$gh_installed" >"$SANDBOX/state/gh-installed"
	printf '%s\n' "$gh_registry" >"$SANDBOX/state/gh-registry"
	rm -f "$MUTATION_LOG"
	return 0
}

run_report() {
	local input="${1:-y}"
	REPORT_RC=0
	REPORT_OUTPUT=$(_update_check_tools <<<"$input" 2>&1) || REPORT_RC=$?
	return 0
}

print_header() {
	local message="$1"
	printf 'HEADER %s\n' "$message"
	return 0
}

print_info() {
	local message="$1"
	printf 'INFO %s\n' "$message"
	return 0
}

print_warning() {
	local message="$1"
	printf 'WARN %s\n' "$message"
	return 0
}

print_success() {
	local message="$1"
	printf 'OK %s\n' "$message"
	return 0
}

_timeout_cmd() {
	local timeout_seconds="$1"
	shift
	if [[ "$timeout_seconds" -lt 1 ]]; then
		return 1
	fi
	if "$@"; then
		return 0
	fi
	return 1
}

aidevops_gh_slurp_supported() {
	return 0
}

get_public_release_tag() {
	local repository="$1"
	if [[ -n "$repository" ]]; then
		return 1
	fi
	return 1
}

mkdir -p "$SANDBOX/state" "$SANDBOX/bin" "$SANDBOX/framework/scripts"
export TOOL_REPORT_STATE_DIR="$SANDBOX/state"

# shellcheck disable=SC2016 # Stub variables expand only when the generated script runs.
write_executable "$SANDBOX/bin/opencode" '#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] || exit 1
version=$(<"${TOOL_REPORT_STATE_DIR}/opencode-installed")
printf "%s\n" "$version"'

# shellcheck disable=SC2016 # Stub variables expand only when the generated script runs.
write_executable "$SANDBOX/bin/opencode2" '#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] || exit 1
version=$(<"${TOOL_REPORT_STATE_DIR}/opencode-installed")
printf "%s\n" "$version"'

# shellcheck disable=SC2016 # Stub variables expand only when the generated script runs.
write_executable "$SANDBOX/bin/gh" '#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] || exit 1
version=$(<"${TOOL_REPORT_STATE_DIR}/gh-installed")
printf "gh version %s\n" "$version"'

# shellcheck disable=SC2016 # Stub variables expand only when the generated script runs.
write_executable "$SANDBOX/bin/npm" '#!/usr/bin/env bash
[[ "${1:-}" == "view" ]] || exit 1
[[ "${2:-}" == "opencode-ai" || "${2:-}" == "@opencode/cli" ]] || exit 1
latest=$(<"${TOOL_REPORT_STATE_DIR}/opencode-registry")
[[ "$latest" != "failure" ]] || exit 1
printf "%s\n" "$latest"'

# shellcheck disable=SC2016 # Stub variables expand only when the generated script runs.
write_executable "$SANDBOX/bin/brew" '#!/usr/bin/env bash
[[ "${1:-}" == "info" && "${3:-}" == "gh" ]] || exit 1
latest=$(<"${TOOL_REPORT_STATE_DIR}/gh-registry")
[[ "$latest" != "failure" ]] || exit 1
printf "{\"formulae\":[{\"versions\":{\"stable\":\"%s\"}}]}\n" "$latest"'

# shellcheck disable=SC2016 # Stub variables expand only when the generated script runs.
write_executable "$SANDBOX/framework/scripts/tool-version-check.sh" '#!/usr/bin/env bash
printf "%s\n" "$*" >>"${TOOL_REPORT_STATE_DIR}/mutation-calls"'

EXTRACTED_FUNCTION="$SANDBOX/update-check-tools.sh"
extract_function "$EXTRACTED_FUNCTION"
# shellcheck source=/dev/null
source "$EXTRACTED_FUNCTION"
FUNCTION_SOURCE=$(<"$EXTRACTED_FUNCTION")

PATH="$SANDBOX/bin:$SYSTEM_PATH"
export PATH
AGENTS_DIR="$SANDBOX/framework"
OPENCODE_PINNED_VERSION="1.18.9"
OPENCODE_PIN_PLATFORM="Linux"
OPENCODE_PIN_RUNTIME_MODE="headless"
OPENCODE_PIN_INTRODUCED_DATE="2026-07-30"
OPENCODE_PIN_LAST_CANARY_DATE="2026-07-30"
OPENCODE_PIN_LAST_CANARY_RESULT="pass:1.18.9"
OPENCODE_PIN_REVIEW_DEADLINE="2026-08-06"
OPENCODE_PLUGIN_TESTED_VERSION="1.18.9"

assert_not_contains "source removes the interactive update prompt" \
	'read -r -p "Run full tool update check?' "$FUNCTION_SOURCE"
assert_contains "source invokes the bounded tool updater" \
	"bash \"\$tool_check_script\" --update" "$FUNCTION_SOURCE"

set_versions "1.18.9" "9.99.9" "2.99.0" "2.99.0"
run_report "y"
assert_eq "matching compatibility pin returns success" "0" "$REPORT_RC"
assert_contains "registry release remains actionable globally" "opencode (1.18.9 -> 9.99.9)" "$REPORT_OUTPUT"
assert_contains "scoped compatibility pin remains visible" "OpenCode v1 compatibility pin: installed=1.18.9, pinned=1.18.9, registry=9.99.9" "$REPORT_OUTPUT"
assert_contains "pin canary evidence remains visible" "last-canary=2026-07-30 (pass:1.18.9)" "$REPORT_OUTPUT"
assert_contains "plugin tested version remains visible" "plugin-tested=1.18.9" "$REPORT_OUTPUT"
assert_contains "matching compatibility pin invokes automatic maintenance" "--update" "$(<"$MUTATION_LOG")"

aidevops_opencode_profile_id() { printf 'v2\n'; }
aidevops_opencode_profile_value() {
	case "$1" in
		binary) printf 'opencode2\n' ;;
		package) printf '@opencode/cli\n' ;;
		headlessPin | testedVersion) printf '2.4.6\n' ;;
		introducedDate) printf '2026-09-15\n' ;;
		lastCanaryDate) printf 'not-run\n' ;;
		lastCanaryResult) printf 'pending\n' ;;
		reviewDeadline) printf '2026-09-22\n' ;;
		*) return 1 ;;
	esac
}
set_versions "2.4.6" "2.5.1" "2.99.0" "2.99.0"
run_report
assert_eq "V2 profile report returns success" "0" "$REPORT_RC"
assert_contains "V2 profile at baseline reports registry drift" "opencode2 (2.4.6 -> 2.5.1)" "$REPORT_OUTPUT"
assert_contains "V2 profile uses V2 binary and package" "OpenCode v2 stable channel: installed=2.4.6, registry=2.5.1" "$REPORT_OUTPUT"
assert_contains "V2 pending canary remains visible" "last-canary=not-run (pending)" "$REPORT_OUTPUT"

set_versions "2.0.3" "2.5.1" "2.99.0" "2.99.0"
run_report
assert_eq "V2 stale profile report returns success" "0" "$REPORT_RC"
assert_contains "V2 stale profile targets stable registry release" "opencode2 (2.0.3 -> 2.5.1)" "$REPORT_OUTPUT"
assert_not_contains "V2 profile does not target canary baseline" "opencode2 (2.0.3 -> 2.4.6)" "$REPORT_OUTPUT"

set_versions "2.5.0" "2.5.1" "2.99.0" "2.99.0"
run_report
assert_contains "V2 newer-than-tested install still tracks upstream" "opencode2 (2.5.0 -> 2.5.1)" "$REPORT_OUTPUT"
set_versions "2.6.0" "2.5.1" "2.99.0" "2.99.0"
run_report
assert_not_contains "V2 never suggests an automatic downgrade" "opencode2 (2.6.0 -> 2.5.1)" "$REPORT_OUTPUT"
unset -f aidevops_opencode_profile_id aidevops_opencode_profile_value

set_versions "1.18.8" "9.99.9" "2.99.0" "2.99.0"
run_report "y"
assert_eq "older compatibility drift returns success" "0" "$REPORT_RC"
assert_contains "older global install reports registry latest" "opencode (1.18.8 -> 9.99.9)" "$REPORT_OUTPUT"
assert_contains "stale report explains unresolved automatic maintenance" "Automatic maintenance did not converge" "$REPORT_OUTPUT"
assert_not_contains "stale report has no full-update prompt" "Run full tool update check?" "$REPORT_OUTPUT"
assert_contains "stale report invokes automatic maintenance" "--update" "$(<"$MUTATION_LOG")"

set_versions "1.19.0" "9.99.9" "2.99.0" "2.99.0"
run_report "y"
assert_contains "newer global install reports registry latest" "opencode (1.19.0 -> 9.99.9)" "$REPORT_OUTPUT"
assert_contains "newer compatibility drift still invokes maintenance" "--update" "$(<"$MUTATION_LOG")"

set_versions "1.18.9" "9.99.9" "2.98.0" "2.99.0"
run_report "y"
assert_contains "GitHub CLI drift remains visible" "gh (2.98.0 -> 2.99.0)" "$REPORT_OUTPUT"
assert_contains "GitHub CLI drift invokes maintenance" "--update" "$(<"$MUTATION_LOG")"

set_versions "1.18.9" "failure" "2.99.0" "failure"
run_report "y"
assert_eq "registry lookup failures remain non-fatal" "0" "$REPORT_RC"
assert_contains "registry lookup failure still invokes maintenance" "--update" "$(<"$MUTATION_LOG")"

# GH#43394: verify defensive V2 fallback when profile helpers are absent.
set_versions "2.5.0" "2.6.0" "2.99.0" "2.99.0"
REPORT_RC=0
REPORT_OUTPUT=$(AIDEVOPS_OPENCODE_PROFILE=v2 _update_check_tools <<<"y" 2>&1) || REPORT_RC=$?
assert_eq "V2 env fallback without profile helpers returns success" "0" "$REPORT_RC"
assert_contains "V2 env fallback checks opencode2 binary" "opencode2 (2.5.0 -> 2.6.0)" "$REPORT_OUTPUT"
assert_contains "V2 env fallback reports v2 stable channel" "OpenCode v2 stable channel: installed=2.5.0, registry=2.6.0" "$REPORT_OUTPUT"

# GH#43394: unstubbed end-to-end check proving aidevops-update-lib.sh and
# aidevops.sh load shared-constants-tooling.sh so _update_check_tools resolves
# the configured default V2 profile, invokes _update_converge_opencode_v2, and
# warns when gh is below the minimum --slurp version.
CONVERGE_LOG="$SANDBOX/state/v2-converge-calls"
# shellcheck disable=SC2016 # Stub variables expand when sourced by _update_converge_opencode_v2.
write_executable "$SANDBOX/framework/scripts/opencode-v2-runtime-upgrade-lib.sh" '#!/usr/bin/env bash
opencode_v2_upgrade_isolated_runtime() {
	printf "%s\n" "${1:-}" >>"${TOOL_REPORT_STATE_DIR}/v2-converge-calls"
	return 0
}'
rm -f "$CONVERGE_LOG"
set_versions "2.5.0" "2.6.0" "2.39.0" "2.39.0"
UNSTUBBED_RC=0
UNSTUBBED_OUT=$(
	unset AIDEVOPS_OPENCODE_PROFILE _AIDEVOPS_UPDATE_LIB_LOADED _SHARED_CONSTANTS_TOOLING_LOADED
	unset -f aidevops_opencode_profile_id aidevops_opencode_profile_value aidevops_gh_slurp_supported 2>/dev/null || true
	# shellcheck source=/dev/null
	source "$UPDATE_LIB"
	declare -F aidevops_opencode_profile_id >/dev/null || exit 91
	declare -F aidevops_gh_slurp_supported >/dev/null || exit 92
	_update_check_tools <<<"y"
) 2>&1 || UNSTUBBED_RC=$?
assert_eq "GH#43394 unstubbed aidevops-update-lib run returns success" "0" "$UNSTUBBED_RC"
assert_contains "GH#43394 unstubbed run resolves default V2 profile" "OpenCode v2 stable channel: installed=2.5.0, registry=2.6.0" "$UNSTUBBED_OUT"
assert_contains "GH#43394 unstubbed run reports opencode2 drift" "opencode2 (2.5.0 -> 2.6.0)" "$UNSTUBBED_OUT"
assert_not_contains "GH#43394 unstubbed run does not report V1 compatibility pin" "OpenCode v1 compatibility pin" "$UNSTUBBED_OUT"
assert_contains "GH#43394 unstubbed run invokes _update_converge_opencode_v2" "opencode2" "$(cat "$CONVERGE_LOG" 2>/dev/null || true)"
assert_contains "GH#43394 unstubbed run warns when gh is below minimum slurp version" "gh api --paginate --slurp" "$UNSTUBBED_OUT"

CLI_VER_RC=0
CLI_VER_OUT=$(bash "$REPO_ROOT/aidevops.sh" version 2>&1) || CLI_VER_RC=$?
assert_eq "GH#43394 aidevops.sh loads shared-constants-tooling.sh without readonly collision" "0" "$CLI_VER_RC"
assert_contains "GH#43394 aidevops.sh version executes cleanly" "aidevops" "$CLI_VER_OUT"

printf '%s passed, %s failed\n' "$PASS_COUNT" "$FAIL_COUNT"
if [[ "$FAIL_COUNT" -ne 0 ]]; then
	exit 1
fi
exit 0
