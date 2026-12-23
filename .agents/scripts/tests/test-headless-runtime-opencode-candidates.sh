#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression tests for platform-aware headless OpenCode fallback candidates.

set -uo pipefail

TEST_SCRIPTS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEST_REPO_ROOT="$(cd "$TEST_SCRIPTS_DIR/../.." && pwd)"
TEST_RED=$'\033[0;31m'
TEST_GREEN=$'\033[0;32m'
TEST_RESET=$'\033[0m'

TESTS_RUN=0
TESTS_FAILED=0

print_result() {
	local name="$1" rc="$2" extra="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$rc" -eq 0 ]]; then
		printf '%sPASS%s %s\n' "$TEST_GREEN" "$TEST_RESET" "$name"
	else
		printf '%sFAIL%s %s %s\n' "$TEST_RED" "$TEST_RESET" "$name" "$extra"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

run_candidate_list_for_platform() {
	local platform="$1"
	local profile="${2:-v1}"
	(
		export AIDEVOPS_TEST_UNAME_S="$platform"
		export AIDEVOPS_OPENCODE_PROFILE="$profile"
		# shellcheck disable=SC1091
		source "$TEST_REPO_ROOT/.agents/scripts/headless-runtime-lib.sh"
		_opencode_fixed_candidate_paths
	)
	return 0
}

run_warning_dirs_for_platform() {
	local platform="$1"
	(
		export AIDEVOPS_TEST_UNAME_S="$platform"
		# shellcheck disable=SC1091
		source "$TEST_REPO_ROOT/.agents/scripts/headless-runtime-lib.sh"
		_opencode_fixed_candidate_dirs_for_warning
	)
	return 0
}

write_version_binary() {
	local path="$1"
	local output="$2"
	mkdir -p "$(dirname "$path")"
	printf '#!/usr/bin/env bash\nprintf '\''%%s\\n'\'' '\''%s'\''\n' "$output" >"$path"
	chmod +x "$path"
	return 0
}

resolve_fixture_binary() {
	local fixture_root="$1"
	local expected_version="$2"
	local fixture_path="${3:-$PATH}"
	(
		export AIDEVOPS_TEST_UNAME_M="x86_64"
		export AIDEVOPS_OPENCODE_PROFILE="v1"
		export PATH="$fixture_path"
		# shellcheck disable=SC1091
		source "$TEST_REPO_ROOT/.agents/scripts/headless-runtime-lib.sh"
		_resolve_headless_opencode_install_binary "$fixture_root" "$expected_version"
	)
}

# Darwin must not include Linux-only Snap paths.
darwin_candidates=$(run_candidate_list_for_platform "Darwin")
if [[ "$darwin_candidates" != *"/snap/bin/opencode"* ]]; then
	print_result "Darwin candidate list excludes /snap/bin/opencode" 0
else
	print_result "Darwin candidate list excludes /snap/bin/opencode" 1 "$darwin_candidates"
fi

darwin_warning=$(run_warning_dirs_for_platform "Darwin")
if [[ "$darwin_warning" != *"/snap/bin"* ]]; then
	print_result "Darwin warning text excludes /snap/bin" 0
else
	print_result "Darwin warning text excludes /snap/bin" 1 "$darwin_warning"
fi

# Linux keeps Snap-installed OpenCode discoverable.
linux_candidates=$(run_candidate_list_for_platform "Linux")
if [[ "$linux_candidates" == *"/snap/bin/opencode"* ]]; then
	print_result "Linux candidate list includes /snap/bin/opencode" 0
else
	print_result "Linux candidate list includes /snap/bin/opencode" 1 "$linux_candidates"
fi

linux_warning=$(run_warning_dirs_for_platform "Linux")
if [[ "$linux_warning" == *"/snap/bin"* ]]; then
	print_result "Linux warning text includes /snap/bin" 0
else
	print_result "Linux warning text includes /snap/bin" 1 "$linux_warning"
fi

v2_linux_candidates=$(run_candidate_list_for_platform "Linux" "v2")
if [[ "$v2_linux_candidates" == *"/snap/bin/opencode2"* ]] && \
	[[ "$v2_linux_candidates" == *"/.local/bin/opencode2"* ]] && \
	[[ "$v2_linux_candidates" != *"/snap/bin/opencode"$'\n'* ]] && \
	[[ "$v2_linux_candidates" != *"/.local/bin/opencode"$'\n'* ]]; then
	print_result "V2 candidate list selects opencode2" 0
else
	print_result "V2 candidate list selects opencode2" 1 "$v2_linux_candidates"
fi

fixture_root=$(mktemp -d "${TMPDIR:-/tmp}/opencode-candidates.XXXXXX")
trap 'rm -rf "$fixture_root"' EXIT INT TERM
write_version_binary "$fixture_root/node_modules/.bin/opencode" "Error: opencode-ai's postinstall script was not run."
write_version_binary "$fixture_root/node_modules/opencode-linux-x64/bin/opencode" "1.18.29"
resolved_fixture=$(resolve_fixture_binary "$fixture_root" "1.18.29" || true)
if [[ "$resolved_fixture" == "$fixture_root/node_modules/opencode-linux-x64/bin/opencode" ]]; then
	print_result "failing npm placeholder falls back to exact-version native binary" 0
else
	print_result "failing npm placeholder falls back to exact-version native binary" 1 "$resolved_fixture"
fi

write_version_binary "$fixture_root/node_modules/opencode-linux-x64/bin/opencode" "1.18.28"
resolved_fixture=$(resolve_fixture_binary "$fixture_root" "1.18.29" || true)
if [[ -z "$resolved_fixture" ]]; then
	print_result "resolver rejects placeholder and wrong-version native binary" 0
else
	print_result "resolver rejects placeholder and wrong-version native binary" 1 "$resolved_fixture"
fi

mkdir -p "$fixture_root/tools"
# shellcheck disable=SC2016 # The generated stub must inspect its own positional parameters.
printf '#!/usr/bin/env bash\nif [[ "${*: -1}" == "/proc/cpuinfo" ]]; then exit 1; fi\nexec /usr/bin/grep "$@"\n' \
	>"$fixture_root/tools/grep"
printf '#!/usr/bin/env bash\nprintf "musl libc\\n"\n' >"$fixture_root/tools/ldd"
chmod +x "$fixture_root/tools/grep" "$fixture_root/tools/ldd"
write_version_binary "$fixture_root/node_modules/opencode-linux-x64-musl/bin/opencode" "1.18.29"
write_version_binary "$fixture_root/node_modules/opencode-linux-x64-baseline-musl/bin/opencode" "1.18.29"
resolved_fixture=$(resolve_fixture_binary "$fixture_root" "1.18.29" "$fixture_root/tools:$PATH" || true)
if [[ "$resolved_fixture" == "$fixture_root/node_modules/opencode-linux-x64-baseline-musl/bin/opencode" ]]; then
	print_result "non-AVX2 musl resolution prefers baseline native binary" 0
else
	print_result "non-AVX2 musl resolution prefers baseline native binary" 1 "$resolved_fixture"
fi

# GH#43651: the detached user manager cannot see the caller's shim directory.
# Keep discovery inside the fixture even on hosts with a system-wide OpenCode.
run_detached_checks() {
	local root="$1"
	local shim="$root/.local/bin/opencode2" pin="$root/pinned/opencode2"
	local candidate cmd=() output_file="$root/output" exit_code_file="$root/exit"
	export HOME="$root" STATE_DIR="$root" AIDEVOPS_OPENCODE_PROFILE=v2
	# shellcheck disable=SC1091
	source "$TEST_SCRIPTS_DIR/headless-runtime-profile.sh"
	# shellcheck disable=SC1091
	source "$TEST_SCRIPTS_DIR/headless-runtime-lib.sh"
	# shellcheck disable=SC1091
	source "$TEST_SCRIPTS_DIR/headless-runtime-invoke.sh"
	local fixture_candidates=()
	while IFS= read -r candidate; do
		[[ "$candidate" == "$root/"* ]] && fixture_candidates+=("$candidate")
	done < <(_opencode_fixed_candidate_paths)
	_opencode_fixed_candidate_paths() {
		printf '%s\n' "${fixture_candidates[@]}"
		return 0
	}
	mkdir -p "$root/bin"
	ln -s "$(command -v bash)" "$root/bin/bash"
	ln -s "$(command -v rm)" "$root/bin/rm"
	ln -s "$(command -v sleep)" "$root/bin/sleep"
	write_version_binary "$shim" "opencode v2.6.7"
	write_version_binary "$pin" "opencode v2.6.6"
	write_version_binary "$root/bin/custom" "unknown"
	local PATH="$root/bin"
	_headless_resolve_profile_opencode_bin v2 opencode2 name || return 1
	local OPENCODE_BIN_DEFAULT="$_HEADLESS_RESOLVED_OPENCODE_BIN"
	_enforce_opencode_version_pin || return 1
	_headless_heal_opencode_binary_for_profile || return 1
	cmd=("$HEADLESS_OPENCODE_BIN" --version)
	_invoke_opencode_validate_binary_profile || return 1
	[[ "${cmd[0]}" == "$shim" && "${cmd[1]}" == --version && "$("${cmd[@]}")" == "opencode v2.6.7" ]] || return 1

	# An inherited executable without semver is not a missing default. Even
	# a bare argv supplied directly at invocation must bind its actual file.
	_headless_resolve_profile_opencode_bin v2 custom name || return 1
	cmd=("$_HEADLESS_RESOLVED_OPENCODE_BIN" --version)
	_invoke_opencode_validate_binary_profile || return 1
	[[ "${cmd[0]}" == "$root/bin/custom" && -z "$_HEADLESS_OPENCODE_BIN_VERSION" ]] || return 1

	# A pin bound before healing must win over the discoverable default.
	HEADLESS_OPENCODE_BIN="$pin"
	_headless_heal_opencode_binary_for_profile || return 1
	cmd=("$HEADLESS_OPENCODE_BIN" --version)
	_invoke_opencode_validate_binary_profile || return 1
	[[ "${cmd[0]}" == "$pin" && "$("${cmd[@]}")" == "opencode v2.6.6" ]] || return 1
	rm "$pin"
	if _headless_heal_opencode_binary_for_profile; then return 1; fi
	if _invoke_opencode_validate_binary_profile; then return 1; fi
	[[ "$(<"$exit_code_file")" == 86 && "$(<"${exit_code_file}.prelaunch_guard")" == runtime_binary_profile_mismatch ]] || return 1

	printf '#!/usr/bin/env bash\nprintf "1.19.6\\n"\n' >"$shim"
	HEADLESS_OPENCODE_BIN=opencode2
	if _headless_heal_opencode_binary_for_profile; then return 1; fi
	return 0
}

(run_detached_checks "$fixture_root/detached")
print_result "detached V2 resolves a missing default, retains pins and rejects absent or incompatible binaries" "$?"

echo ""
echo "Tests run: $TESTS_RUN"
echo "Failed:    $TESTS_FAILED"

if [[ "$TESTS_FAILED" -eq 0 ]]; then
	exit 0
fi
exit 1
