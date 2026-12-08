#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Regression tests for GH#42084:
#   - Refuse sudo in aidevops update, aidevops setup, and setup.sh
#   - Surface actionable recovery when ~/.aidevops/agents is unreadable
#   - Keep aidevops setup, verify_location, set_permissions, setup_safety_hooks,
#     and install-macos-app.sh independent of caller $PWD

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)" || exit 1
AIDEVOPS_SH="${REPO_ROOT}/aidevops.sh"
SETUP_SH="${REPO_ROOT}/setup.sh"
CORE_SH="${REPO_ROOT}/.agents/scripts/setup/modules/core.sh"
CONFIG_SH="${REPO_ROOT}/.agents/scripts/setup/modules/config.sh"
MACOS_INSTALLER="${REPO_ROOT}/packages/gui-desktop/scripts/install-macos-app.sh"

TESTS_RUN=0
TESTS_FAILED=0

TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/aidevops-42084-test.XXXXXX")" || exit 1
UNREADABLE_DIR=""
cleanup() {
	if [[ -n "$UNREADABLE_DIR" && -d "$UNREADABLE_DIR" ]]; then
		chmod 700 "$UNREADABLE_DIR" 2>/dev/null || true
	fi
	rm -rf "$TEST_TMP"
	return 0
}
trap cleanup EXIT

pass() {
	local name="$1"
	TESTS_RUN=$((TESTS_RUN + 1))
	printf 'PASS: %s\n' "$name"
	return 0
}

fail() {
	local name="$1"
	local detail="${2:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf 'FAIL: %s\n' "$name" >&2
	if [[ -n "$detail" ]]; then
		printf '  %s\n' "$detail" >&2
	fi
	return 0
}

extract_function() {
	local fn="$1"
	local source_file="$2"
	local out_file="$3"
	awk -v fn="$fn" '
		$0 ~ "^" fn "\\(\\)[[:space:]]*\\{" { cap = 1 }
		cap {
			print
			line = $0
			o = gsub(/\{/, "", line)
			line = $0
			c = gsub(/\}/, "", line)
			depth += o - c
			if (depth == 0) exit
		}
	' "$source_file" >"$out_file"
	[[ -s "$out_file" ]]
	return $?
}

assert_contains() {
	local name="$1"
	local haystack="$2"
	local needle="$3"
	if [[ "$haystack" == *"$needle"* ]]; then
		pass "$name"
	else
		fail "$name" "expected substring: $needle"
	fi
	return 0
}

assert_not_contains() {
	local name="$1"
	local haystack="$2"
	local needle="$3"
	if [[ "$haystack" != *"$needle"* ]]; then
		pass "$name"
	else
		fail "$name" "unexpected substring: $needle"
	fi
	return 0
}

# Build fake `id` binary that returns 0 (root) for `id -u`.
FAKE_ROOT_BIN="${TEST_TMP}/fake-root-bin"
mkdir -p "$FAKE_ROOT_BIN"
cat >"${FAKE_ROOT_BIN}/id" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" ]]; then
	printf '0\n'
	exit 0
fi
exec /usr/bin/id "$@"
EOF
chmod +x "${FAKE_ROOT_BIN}/id"

# ---------------------------------------------------------------------------
# 1. setup.sh refuses sudo invocation before mutating anything
# ---------------------------------------------------------------------------
test_setup_sh_refuses_sudo() {
	local iso_home="${TEST_TMP}/home-sudo-setup"
	mkdir -p "$iso_home"
	local out="" rc=0
	out="$(HOME="$iso_home" SUDO_USER="operator" PATH="${FAKE_ROOT_BIN}:${PATH}" \
		bash "$SETUP_SH" --non-interactive 2>&1)" || rc=$?
	if [[ "$rc" -ne 0 ]]; then
		pass "setup.sh exits non-zero under sudo"
	else
		fail "setup.sh exits non-zero under sudo" "rc=$rc out=$out"
	fi
	assert_contains "setup.sh explains why sudo is refused" "$out" "Refusing to run setup.sh under sudo"
	assert_contains "setup.sh advises re-running without sudo" "$out" "without sudo"
	if [[ ! -e "${iso_home}/.aidevops" ]]; then
		pass "setup.sh does not create ~/.aidevops when refused under sudo"
	else
		fail "setup.sh does not create ~/.aidevops when refused under sudo"
	fi

	# --help remains allowed even under sudo.
	rc=0
	out="$(HOME="$iso_home" SUDO_USER="operator" PATH="${FAKE_ROOT_BIN}:${PATH}" \
		bash "$SETUP_SH" --help 2>&1)" || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		pass "setup.sh --help stays usable under sudo"
	else
		fail "setup.sh --help stays usable under sudo" "rc=$rc"
	fi
	return 0
}

# ---------------------------------------------------------------------------
# 2. setup.sh reports actionable recovery for unreadable AGENTS_DIR
# ---------------------------------------------------------------------------
test_setup_sh_unreadable_agents_dir() {
	if [[ "$(id -u)" -eq 0 ]]; then
		pass "setup.sh unreadable AGENTS_DIR check skipped under real root"
		return 0
	fi
	local iso_home="${TEST_TMP}/home-unreadable"
	UNREADABLE_DIR="${iso_home}/.aidevops/runtime-bundles/root-owned"
	mkdir -p "$UNREADABLE_DIR"
	ln -s "$UNREADABLE_DIR" "${iso_home}/.aidevops/agents"
	chmod 000 "$UNREADABLE_DIR"

	local out="" rc=0
	out="$(HOME="$iso_home" AIDEVOPS_AGENTS_DIR="${iso_home}/.aidevops/agents" \
		bash "$SETUP_SH" --non-interactive 2>&1)" || rc=$?
	chmod 700 "$UNREADABLE_DIR"

	if [[ "$rc" -ne 0 ]]; then
		pass "setup.sh exits non-zero when AGENTS_DIR target is unreadable"
	else
		fail "setup.sh exits non-zero when AGENTS_DIR target is unreadable" "rc=$rc out=$out"
	fi
	assert_contains "setup.sh prints unreadable agents diagnostic" "$out" "Deployed agents directory is unreadable"
	assert_contains "setup.sh prints chown recovery hint" "$out" "sudo chown -R"
	return 0
}

# ---------------------------------------------------------------------------
# 3. aidevops.sh rejects sudo in cmd_update and cmd_setup, allows root-without-SUDO_USER
# ---------------------------------------------------------------------------
prepare_cli_fn_fixtures() {
	local fn_dir="$1"
	local stub_install="$2"
	mkdir -p "$fn_dir" "$stub_install"
	local fn
	for fn in _reject_sudo_invocation _check_unreadable_agents_runtime cmd_update cmd_setup _cmd_setup_help; do
		if ! extract_function "$fn" "$AIDEVOPS_SH" "${fn_dir}/${fn}.sh"; then
			fail "extracted ${fn} from aidevops.sh"
			return 1
		fi
	done
	cat >"${stub_install}/setup.sh" <<'EOF'
#!/usr/bin/env bash
printf 'STUB_SETUP_PWD=%s STUB_SETUP_ARGS=%s\n' "$(pwd -P)" "$*"
EOF
	chmod +x "${stub_install}/setup.sh"
	return 0
}

test_aidevops_cli_sudo_guards() {
	local fn_dir="${TEST_TMP}/cli-fns"
	local stub_install="${TEST_TMP}/fake-install"
	prepare_cli_fn_fixtures "$fn_dir" "$stub_install" || return 0

	local out="" rc=0
	out="$(
		PATH="${FAKE_ROOT_BIN}:${PATH}" SUDO_USER="operator" \
		INSTALL_DIR="$stub_install" AGENTS_DIR="${TEST_TMP}/nonexistent-agents" \
		bash -c '
			set -euo pipefail
			print_error() { printf "ERROR %s\n" "$1"; }
			print_info() { printf "INFO %s\n" "$1"; }
			print_header() { printf "HEADER %s\n" "$1"; }
			_update_install_framework() { printf "MUTATED_UPDATE\n"; }
			source "$1/_reject_sudo_invocation.sh"
			source "$1/_check_unreadable_agents_runtime.sh"
			source "$1/cmd_update.sh"
			cmd_update
		' _ "$fn_dir" 2>&1
	)" || rc=$?
	if [[ "$rc" -ne 0 ]]; then
		pass "cmd_update exits non-zero under sudo"
	else
		fail "cmd_update exits non-zero under sudo" "rc=$rc out=$out"
	fi
	assert_contains "cmd_update names refused sudo update" "$out" "Refusing to run 'aidevops update' under sudo"
	assert_not_contains "cmd_update does not invoke update framework when sudo refused" "$out" "MUTATED_UPDATE"

	# cmd_setup refuses sudo before invoking setup.sh.
	rc=0
	out="$(
		PATH="${FAKE_ROOT_BIN}:${PATH}" SUDO_USER="operator" \
		INSTALL_DIR="$stub_install" AGENTS_DIR="${TEST_TMP}/nonexistent-agents" \
		bash -c '
			set -euo pipefail
			print_error() { printf "ERROR %s\n" "$1"; }
			print_info() { printf "INFO %s\n" "$1"; }
			source "$1/_reject_sudo_invocation.sh"
			source "$1/_check_unreadable_agents_runtime.sh"
			source "$1/_cmd_setup_help.sh"
			source "$1/cmd_setup.sh"
			cmd_setup --scope full
		' _ "$fn_dir" 2>&1
	)" || rc=$?
	if [[ "$rc" -ne 0 ]]; then
		pass "cmd_setup exits non-zero under sudo"
	else
		fail "cmd_setup exits non-zero under sudo" "rc=$rc out=$out"
	fi
	assert_contains "cmd_setup names refused sudo setup" "$out" "Refusing to run 'aidevops setup' under sudo"
	assert_not_contains "cmd_setup does not run setup.sh under sudo" "$out" "STUB_SETUP_PWD="
	return 0
}

test_aidevops_cli_sudo_overrides_and_cwd() {
	local fn_dir="${TEST_TMP}/cli-fns"
	local stub_install="${TEST_TMP}/fake-install"
	local caller_cwd="${TEST_TMP}/outside-cwd"
	mkdir -p "$caller_cwd"

	# Legitimate root container without SUDO_USER is still allowed.
	local out="" rc=0
	out="$(
		PATH="${FAKE_ROOT_BIN}:${PATH}" SUDO_USER="" \
		bash -c '
			set -euo pipefail
			print_error() { printf "ERROR %s\n" "$1"; }
			print_info() { printf "INFO %s\n" "$1"; }
			source "$1/_reject_sudo_invocation.sh"
			_reject_sudo_invocation "update"
		' _ "$fn_dir" 2>&1
	)" || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		pass "root without SUDO_USER (container install) is allowed"
	else
		fail "root without SUDO_USER (container install) is allowed" "rc=$rc out=$out"
	fi

	# AIDEVOPS_ALLOW_ROOT_SETUP=1 explicit override is allowed.
	rc=0
	out="$(
		PATH="${FAKE_ROOT_BIN}:${PATH}" SUDO_USER="operator" AIDEVOPS_ALLOW_ROOT_SETUP=1 \
		bash -c '
			set -euo pipefail
			print_error() { printf "ERROR %s\n" "$1"; }
			print_info() { printf "INFO %s\n" "$1"; }
			source "$1/_reject_sudo_invocation.sh"
			_reject_sudo_invocation "update"
		' _ "$fn_dir" 2>&1
	)" || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		pass "AIDEVOPS_ALLOW_ROOT_SETUP=1 bypasses sudo guard"
	else
		fail "AIDEVOPS_ALLOW_ROOT_SETUP=1 bypasses sudo guard" "rc=$rc out=$out"
	fi

	# cmd_setup invoked from outside INSTALL_DIR runs setup.sh from INSTALL_DIR.
	local expected_install_real=""
	expected_install_real="$(cd "$stub_install" && pwd -P)"
	rc=0
	out="$(
		cd "$caller_cwd" &&
			INSTALL_DIR="$stub_install" AGENTS_DIR="${TEST_TMP}/nonexistent-agents" \
			bash -c '
				set -euo pipefail
				print_error() { printf "ERROR %s\n" "$1"; }
				print_info() { printf "INFO %s\n" "$1"; }
				source "$1/_reject_sudo_invocation.sh"
				source "$1/_check_unreadable_agents_runtime.sh"
				source "$1/_cmd_setup_help.sh"
				source "$1/cmd_setup.sh"
				cmd_setup --scope full
				cmd_setup --scope gui-desktop
			' _ "$fn_dir" 2>&1
	)" || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		pass "cmd_setup succeeds from non-repo caller CWD"
	else
		fail "cmd_setup succeeds from non-repo caller CWD" "rc=$rc out=$out"
	fi
	assert_contains "cmd_setup --scope full runs setup.sh in INSTALL_DIR" "$out" "STUB_SETUP_PWD=${expected_install_real} STUB_SETUP_ARGS=--non-interactive"
	assert_contains "cmd_setup --scope gui-desktop runs setup.sh in INSTALL_DIR" "$out" "STUB_SETUP_PWD=${expected_install_real} STUB_SETUP_ARGS=--stage gui-desktop"
	return 0
}

# ---------------------------------------------------------------------------
# 4. core.sh verify_location & set_permissions + config.sh setup_safety_hooks
# ---------------------------------------------------------------------------
test_setup_modules_cwd_independence() {
	local fn_dir="${TEST_TMP}/mod-fns"
	mkdir -p "$fn_dir"
	extract_function verify_location "$CORE_SH" "${fn_dir}/verify_location.sh" || {
		fail "extracted verify_location"
		return 0
	}
	extract_function set_permissions "$CORE_SH" "${fn_dir}/set_permissions.sh" || {
		fail "extracted set_permissions"
		return 0
	}
	extract_function setup_safety_hooks "$CONFIG_SH" "${fn_dir}/setup_safety_hooks.sh" || {
		fail "extracted setup_safety_hooks"
		return 0
	}

	local iso_home="${TEST_TMP}/home-cwd"
	local fake_repo="${iso_home}/Git/aidevops"
	local outside_dir="${iso_home}/Git"
	mkdir -p "${fake_repo}/configs" "${fake_repo}/.git" "${fake_repo}/.agents/scripts" \
		"${iso_home}/.aidevops/agents/scripts" "${iso_home}/.config/aidevops"
	printf '{"k":"v"}\n' >"${fake_repo}/configs/sample.json"
	chmod 644 "${fake_repo}/configs/sample.json"
	cat >"${fake_repo}/.agents/scripts/install-hooks-helper.sh" <<'EOF'
#!/usr/bin/env bash
printf 'HOOKS_HELPER_PWD=%s HOOKS_HELPER_ARGS=%s\n' "$(pwd -P)" "$*"
EOF
	chmod +x "${fake_repo}/.agents/scripts/install-hooks-helper.sh"

	local expected_repo_real=""
	expected_repo_real="$(cd "$fake_repo" && pwd -P)"

	local out="" rc=0
	out="$(
		cd "$outside_dir" &&
			HOME="$iso_home" INSTALL_DIR="$fake_repo" \
			bash -c '
				set -euo pipefail
				print_info() { printf "INFO %s\n" "$1"; }
				print_success() { printf "OK %s\n" "$1"; }
				print_warning() { printf "WARN %s\n" "$1"; }
				source "$1/verify_location.sh"
				source "$1/set_permissions.sh"
				source "$1/setup_safety_hooks.sh"
				verify_location
				set_permissions
				setup_safety_hooks
			' _ "$fn_dir" 2>&1
	)" || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		pass "setup module functions succeed from parent directory CWD"
	else
		fail "setup module functions succeed from parent directory CWD" "rc=$rc out=$out"
	fi
	assert_contains "verify_location checks INSTALL_DIR instead of caller PWD" "$out" "Repository is in the recommended location: ${fake_repo}"
	assert_not_contains "verify_location does not emit false mv warning" "$out" "consider moving this repository"
	assert_contains "setup_safety_hooks invokes install-hooks-helper from INSTALL_DIR" "$out" "HOOKS_HELPER_PWD=${expected_repo_real} HOOKS_HELPER_ARGS=install"

	local perms=""
	if stat -f %Lp "${fake_repo}/configs/sample.json" >/dev/null 2>&1; then
		perms="$(stat -f %Lp "${fake_repo}/configs/sample.json")"
	else
		perms="$(stat -c %a "${fake_repo}/configs/sample.json")"
	fi
	if [[ "$perms" == "600" ]]; then
		pass "set_permissions secures INSTALL_DIR/configs/*.json from outside CWD"
	else
		fail "set_permissions secures INSTALL_DIR/configs/*.json from outside CWD" "got mode=$perms"
	fi
	return 0
}

# ---------------------------------------------------------------------------
# 5. install-macos-app.sh resolves repo_root from BASH_SOURCE regardless of PWD
# ---------------------------------------------------------------------------
test_install_macos_app_repo_root_cwd_independent() {
	local outside_dir="${TEST_TMP}/non-git-dir"
	mkdir -p "$outside_dir"

	local check_out=""
	check_out="$(cd "$outside_dir" && bash "$MACOS_INSTALLER" --check 2>&1)" || true
	assert_not_contains "install-macos-app.sh --check from non-git CWD has no git fatal error" "$check_out" "not a git repository"
	assert_not_contains "install-macos-app.sh --check from non-git CWD finds repo package.json" "$check_out" "repo root missing package.json"
	assert_not_contains "install-macos-app.sh --check from non-git CWD finds repo VERSION" "$check_out" "repo root missing VERSION"

	# Also test the non-git package fallback layout (npm/Homebrew layout without .git).
	local pkg_root="${TEST_TMP}/pkg-snapshot"
	mkdir -p "${pkg_root}/packages/gui-desktop/scripts"
	cp "$MACOS_INSTALLER" "${pkg_root}/packages/gui-desktop/scripts/install-macos-app.sh"
	printf '{"name":"aidevops"}\n' >"${pkg_root}/package.json"
	printf '1.0.0\n' >"${pkg_root}/VERSION"
	local pkg_out=""
	pkg_out="$(cd "$outside_dir" && bash "${pkg_root}/packages/gui-desktop/scripts/install-macos-app.sh" --check 2>&1)" || true
	assert_not_contains "install-macos-app.sh non-git package fallback has no git fatal error" "$pkg_out" "not a git repository"
	assert_not_contains "install-macos-app.sh non-git package fallback finds package.json" "$pkg_out" "repo root missing package.json"
	assert_not_contains "install-macos-app.sh non-git package fallback finds VERSION" "$pkg_out" "repo root missing VERSION"
	return 0
}

main() {
	test_setup_sh_refuses_sudo
	test_setup_sh_unreadable_agents_dir
	test_aidevops_cli_sudo_guards
	test_aidevops_cli_sudo_overrides_and_cwd
	test_setup_modules_cwd_independence
	test_install_macos_app_repo_root_cwd_independent

	printf '\nRan %d tests, %d failed\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -ne 0 ]]; then
		exit 1
	fi
	return 0
}

main "$@"
