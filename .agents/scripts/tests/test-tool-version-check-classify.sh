#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression coverage for GH#25970: _classify_tool_status must update caller
# by-reference variables even when the caller's latest variable is passed as
# latest_ref.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TOOL_VERSION_CHECK="$REPO_ROOT/.agents/scripts/tool-version-check.sh"

if [[ ! -f "$TOOL_VERSION_CHECK" ]]; then
	printf 'FAIL: cannot find %s\n' "$TOOL_VERSION_CHECK" >&2
	exit 1
fi

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/t25970-XXXXXX")"
trap 'rm -rf "$SANDBOX"' EXIT

extract_function() {
	awk '
		/^_classify_tool_status\(\)/, /^}$/ { print; next }
		/^get_apt_candidate\(\)/, /^}$/ { print; next }
		/^_tool_normalize_version\(\)/, /^}$/ { print; next }
		/^_tool_latest_version\(\)/, /^}$/ { print; next }
		/^_playwriter_approved_version\(\)/, /^}$/ { print; next }
		/^_tool_is_nix_managed\(\)/, /^}$/ { print; next }
		/^_opencode_hold_major\(\)/, /^}$/ { print; next }
		/^check_tool\(\)/, /^}$/ { print; next }
		/^_run_outdated_tool_updates\(\)/, /^}$/ { print; next }
		/^_output_summary_and_updates\(\)/, /^}$/ { print; next }
	' "$TOOL_VERSION_CHECK" >"$SANDBOX/extract.sh"
	if ! grep -q '^_classify_tool_status()' "$SANDBOX/extract.sh"; then
		printf 'FAIL: extraction did not capture _classify_tool_status\n' >&2
		exit 1
	fi
	return 0
}

source_extracted() {
	GREEN="green"
	RED="red"
	YELLOW="yellow"
	NC=""
	BLUE=""
	BOLD=""
	AIDEVOPS_GH_MIN_SLURP_VERSION="2.67.0"
	INSTALLED_COUNT=0
	EXTERNALLY_MANAGED_COUNT=0
	HELD_MAJOR_COUNT=0
	OUTDATED_COUNT=0
	NOT_INSTALLED_COUNT=0
	TIMEOUT_COUNT=0
	UNKNOWN_COUNT=0
	OUTDATED_PACKAGES=()
	OUTDATED_TOOL_SPECS=()
	JSON_RESULTS=()
	JSON_OUTPUT=true
	AUTO_UPDATE=false
	version_lt() {
		local left="$1"
		local right="$2"
		if [[ "$left" < "$right" ]]; then
			return 0
		fi
		return 1
	}
	aidevops_gh_slurp_supported() {
		return 0
	}
	# shellcheck source=/dev/null
	source "$SANDBOX/extract.sh"
	return 0
}

extract_function
source_extracted

PKG_QUERY_TIMEOUT=3
timeout_sec() { shift; "$@"; }
apt-cache() {
	printf 'Installed: %s\nCandidate: %s\n' "${TEST_APT_INSTALLED:-2.100.0-1}" "${TEST_APT_CANDIDATE:-2.100.0-1}"
}
get_npm_latest() { printf '%s\n' 0.7.0; }
get_brew_latest() { printf '%s\n' jq-1.8.2; }
command() {
	if [[ "${1:-}" == -v && "${2:-}" == brew ]]; then return 1; fi
	if [[ "${1:-}" == -v && "${2:-}" == apt-get ]]; then return 0; fi
	builtin command "$@"
}

[[ "$(get_apt_candidate gh)" == channel_current ]]
TEST_APT_CANDIDATE=2.101.0-1
[[ "$(_tool_normalize_version "$(get_apt_candidate gh)")" == 2.101.0 ]]
[[ "$(_tool_normalize_version jq-1.8.2)" == 1.8.2 ]]
[[ "$(_tool_normalize_version '')" == unknown ]]
# GH#35515: the update target is the reviewed pin from mcp_config.py.
SCRIPT_DIR="$REPO_ROOT/.agents/scripts"
expected_pin=$(sed -nE "s/^PLAYWRITER_MCP_PACKAGE = 'playwriter@([0-9.]+)'$/\1/p" "$SCRIPT_DIR/lib/mcp_config.py")
[[ -n "$expected_pin" && "$(_tool_latest_version npm playwriter 0.5.0)" == "$expected_pin" ]]
TEST_APT_CANDIDATE=2.100.0-1
[[ "$(_tool_latest_version brew gh 2.100.0)" == channel_current ]] || {
	printf 'FAIL: apt-installed tool incorrectly compared to upstream release\n' >&2
	exit 1
}

_tool_installed_version() { printf '%s\n' "${TEST_CLI_VERSION:-0.1.0}"; }
get_npm_pkg_version() { printf '%s\n' "${TEST_PACKAGE_VERSION:-0.3.10}"; }
_append_tool_json_result() { JSON_RESULTS+=("$5"); }
_tool_selected_sudo_command() { return 1; }

# A newer installed package with a stale CLI version is diagnostic, not an
# endless npm reinstall. Empty probes also must never enqueue an update.
TEST_CLI_VERSION=0.1.0
TEST_PACKAGE_VERSION=0.3.10
get_npm_latest() { printf '%s\n' 0.3.10; }
check_tool npm Example example-cli --version example-cli 'true'
[[ "${JSON_RESULTS[0]}" == metadata_mismatch && ${#OUTDATED_PACKAGES[@]} -eq 0 ]]
get_npm_latest() { printf '\n'; }
check_tool npm Unknown unknown --version unknown 'true'
[[ "${JSON_RESULTS[1]}" == unknown && ${#OUTDATED_PACKAGES[@]} -eq 0 ]]

# A successful command that changes neither binary nor package is not updated.
OUTDATED_PACKAGES=('true')
OUTDATED_TOOL_SPECS=('npm|example|--version|example|0.1.0|0.3.10')
TEST_PACKAGE_VERSION=0.1.0
UPDATE_NOOP_COUNT=0
UPDATE_FAILURE_COUNT=0
SUDO_SKIP_COUNT=0
result=$(_run_outdated_tool_updates)
[[ "$result" == *'No verified update'* && "$result" != *'Updated and verified'* ]]

# Summary language must distinguish verified convergence from unknown,
# deferred, or no-op maintenance outcomes.
QUIET=false
AUTO_UPDATE=true
OUTDATED_COUNT=0
UNKNOWN_COUNT=2
summary_output=$(_output_summary_and_updates)
[[ "$summary_output" == *'2 installed tool(s) could not be verified'* ]]
[[ "$summary_output" != *'All installed tools are up to date!'* ]]

OUTDATED_COUNT=1
UNKNOWN_COUNT=0
OUTDATED_PACKAGES=('true')
_run_outdated_tool_updates() {
	UPDATE_FAILURE_COUNT=0
	UPDATE_NOOP_COUNT=0
	SUDO_SKIP_COUNT=0
	return 0
}
summary_output=$(_output_summary_and_updates)
[[ "$summary_output" == *'Tool updates applied and verified.'* ]]
[[ "$summary_output" != *'Re-run to verify'* ]]

_run_outdated_tool_updates() {
	UPDATE_FAILURE_COUNT=0
	UPDATE_NOOP_COUNT=1
	SUDO_SKIP_COUNT=0
	return 0
}
set +e
summary_output=$(_output_summary_and_updates)
summary_rc=$?
set -e
[[ "$summary_rc" -ne 0 && "$summary_output" == *'Tool maintenance incomplete:'* ]]

status=""
icon=""
color=""
latest="1.2.3"

_classify_tool_status "example" "1.0.0" "unknown" "upgrade example" status icon color latest

if [[ "$status" != "unknown" ]]; then
	printf 'FAIL: expected status unknown, got %s\n' "$status" >&2
	exit 1
fi

if [[ "$latest" != "unknown" ]]; then
	printf 'FAIL: latest_ref was not updated; expected unknown, got %s\n' "$latest" >&2
	exit 1
fi

printf 'PASS: _classify_tool_status updates caller latest_ref\n'

# Ownership controls maintenance even when Nix coexists with another manager.
command() {
	local flag="$1"
	local cmd="${2:-}"
	if [[ "$flag" == -v ]]; then
		case "$cmd" in
		nix-direct) printf '%s\n' /nix/store/test-tool/bin/tool; return 0 ;;
		nix-profile) printf '%s\n' /example-profile/bin/tool; return 0 ;;
		non-nix) printf '%s\n' /example-local/bin/tool; return 0 ;;
		missing-tool) return 1 ;;
		esac
	fi
	if ! builtin command "$@"; then
		return 1
	fi
	return 0
}
readlink() {
	local flag="$1"
	local path="$2"
	if [[ "$flag" == -f && "$path" == /example-profile/bin/tool ]]; then
		printf '%s\n' /nix/store/test-tool/bin/tool
		return 0
	fi
	if ! builtin command readlink "$@"; then
		return 1
	fi
	return 0
}
_tool_is_nix_managed nix-direct
_tool_is_nix_managed nix-profile
if _tool_is_nix_managed non-nix || _tool_is_nix_managed missing-tool; then
	printf 'FAIL: non-Nix or missing tool incorrectly classified as Nix-managed\n' >&2
	exit 1
fi

# Any latest-version lookup here is a failure: Nix tools must exit before it.
_tool_latest_version() { return 1; }
OUTDATED_COUNT=0
UNKNOWN_COUNT=0
OUTDATED_PACKAGES=()
OUTDATED_TOOL_SPECS=()
JSON_RESULTS=()
check_tool brew Example nix-profile --version example 'false'
[[ "${JSON_RESULTS[0]}" == externally_managed && $EXTERNALLY_MANAGED_COUNT -eq 1 ]]
[[ ${#OUTDATED_PACKAGES[@]} -eq 0 && ${#OUTDATED_TOOL_SPECS[@]} -eq 0 ]]
summary_output=$(_output_summary_and_updates)
[[ "$summary_output" == *'Nix-managed tools were skipped'* ]]
[[ "$summary_output" != *'All installed tools are up to date!'* ]]
printf 'PASS: Nix ownership skips registry lookups and automatic update queues\n'

# Shim-aware native resolution: an aidevops shim ahead of a native binary must
# be skipped (the shim dir holds platform-detect.sh), and Nix ownership is
# judged on the native binary.
(
	unset -f command readlink
	repo_scripts="${TOOL_VERSION_CHECK%/*}"
	shim_dir="$SANDBOX/shim-bundle"
	native_dir="$SANDBOX/native-bin"
	plain_dir="$SANDBOX/plain-bin"
	mkdir -p "$shim_dir" "$native_dir" "$plain_dir"
	cp "$repo_scripts/platform-detect.sh" "$shim_dir/platform-detect.sh"
	cp "$repo_scripts/gh" "$shim_dir/gh"
	printf '#!/bin/sh\nexit 0\n' >"$native_dir/gh"
	printf '#!/bin/sh\nexit 0\n' >"$plain_dir/plainrg"
	chmod +x "$shim_dir/gh" "$native_dir/gh" "$plain_dir/plainrg"
	# shellcheck source=/dev/null
	AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 source "$repo_scripts/platform-detect.sh"
	PATH="$shim_dir:$native_dir:$plain_dir:$PATH"
	got=$(aidevops_host_fact_resolve_native gh)
	[[ "$got" == "$(readlink -f "$native_dir/gh")" ]] || { printf 'FAIL: native gh not resolved past shim: %s\n' "$got" >&2; exit 1; }
	got=$(aidevops_host_fact_resolve_native plainrg)
	[[ "$got" == "$(readlink -f "$plain_dir/plainrg")" ]] || { printf 'FAIL: shim-free command changed: %s\n' "$got" >&2; exit 1; }
	if aidevops_host_fact_is_nix_managed gh; then
		printf 'FAIL: non-Nix native gh classified as Nix-managed\n' >&2
		exit 1
	fi
	# Native gh symlinked into a fake /nix/store-like target is not testable
	# without root; a shim-only PATH must not report Nix ownership.
	PATH="$shim_dir:/usr/bin:/bin"
	if aidevops_host_fact_is_nix_managed gh; then
		printf 'FAIL: shim-only gh classified as Nix-managed\n' >&2
		exit 1
	fi
) || exit 1
printf 'PASS: native resolver skips aidevops shims\n'
exit 0
