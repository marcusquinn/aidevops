#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# t2891: Smoke test for the active setup_opencode_cli function in
# .agents/scripts/setup/modules/tool-install.sh — the function that's actually sourced
# by setup.sh (line 753), as opposed to the orphan stub in
# .agents/scripts/setup/_services.sh that t2888 fixed.
#
# Strategy: source tool-install.sh in a sandbox, stub print_*, setup_prompt,
# run_with_spinner, npm_global_install. Verify the validator + force-heal
# logic without actually installing global packages.
#
# This complements .agents/scripts/tests/test-setup-opencode-cli.sh (t2888),
# which tests the orphan _services.sh stub. Both must keep their validator
# semantics in lockstep with t2887's headless-runtime-lib.sh::_validate_opencode_binary.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TOOL_INSTALL="$REPO_ROOT/.agents/scripts/setup/modules/tool-install.sh"
SETUP_COMMON="$REPO_ROOT/.agents/scripts/setup/_common.sh"

if [[ ! -f "$TOOL_INSTALL" ]]; then
	echo "FAIL: cannot find $TOOL_INSTALL" >&2
	exit 1
fi
if [[ ! -f "$SETUP_COMMON" ]]; then
	echo "FAIL: cannot find $SETUP_COMMON" >&2
	exit 1
fi

SANDBOX="$(mktemp -d -t t2891-XXXXXX)"
trap 'rm -rf "$SANDBOX"' EXIT

mkdir -p "$SANDBOX/home" "$SANDBOX/bin" "$SANDBOX/npm-stub"
export HOME="$SANDBOX/home"
# Start from the sandbox defaults even inside a V2 session. The V2 cases
# select their own profile and expect a pool relative to the fixture HOME.
unset AIDEVOPS_OPENCODE_PROFILE AIDEVOPS_OAUTH_POOL_FILE

PASS=0
FAIL=0

assert_eq() {
	local desc="$1" expected="$2" actual="$3"
	if [[ "$expected" == "$actual" ]]; then
		echo "  PASS: $desc"
		PASS=$((PASS + 1))
		return 0
	fi
	echo "  FAIL: $desc -- expected '$expected', got '$actual'" >&2
	FAIL=$((FAIL + 1))
	return 1
}

# Source tool-install.sh in a subshell with stubs. tool-install.sh is large
# (~1900 lines) so we extract just the three relevant functions to avoid
# pulling in unrelated dependencies.
extract_functions() {
	# Use a single state-machine pass so macOS BSD awk never hits its 50-range limit.
	awk '
		BEGIN {
			fn_list = \
				"_setup_opencode_profile_id _setup_opencode_profile_value " \
				"_setup_opencode_install_package _setup_maybe_upgrade_opencode_v2 " \
				"_setup_opencode_timeout_cmd _setup_opencode_version_output " \
				"_setup_opencode_help_output _setup_opencode_help_identifies_opencode " \
				"_setup_opencode_first_line _setup_opencode_homebrew_owner_action " \
				"_setup_opencode_print_manual_install_hint _setup_opencode_v2_install_root " \
				"_setup_opencode_v2_install_binary _setup_install_opencode_package " \
				"_setup_opencode_installer _setup_opencode_print_missing_installer " \
				"_setup_opencode_node_path_for_binary _setup_opencode_fallback_path_for_binary " \
				"_setup_opencode_binary_is_ephemeral _setup_clear_canary_negative_cache " \
				"_setup_opencode_has_shim_marker _setup_opencode_is_retired_v1_shim " \
				"_setup_opencode_is_any_managed_shim _setup_opencode_v1_is_retired " \
				"_setup_opencode_managed_shim_target _setup_opencode_target_is_safe " \
				"_setup_opencode_unwrap_managed_shim _setup_opencode_quote_value " \
				"_setup_opencode_v2_shim_version_marker _setup_append_opencode_v2_session_guard " \
				"_setup_append_opencode_v2_tabby_recovery _setup_append_opencode_v2_recursion_guard " \
				"_setup_write_opencode_v2_shim _setup_write_opencode_v1_retired_shim " \
				"_setup_write_opencode_v1_shim _setup_opencode_shim_is_current " \
				"_setup_opencode_resolve_non_shim_target _setup_ensure_opencode_stable_shim " \
				"_setup_record_opencode_binary_path _setup_opencode_v2_preview_enabled " \
				"_setup_find_valid_opencode_binary _setup_find_existing_v1_for_opencode1 " \
				"_setup_reconcile_opencode1_shim _setup_reconcile_retired_opencode_v1_shims " \
				"_setup_find_post_install_opencode_binary _setup_record_valid_opencode_binary " \
				"_setup_record_current_opencode_binary _setup_find_valid_opencode_alternative " \
				"_setup_validate_opencode_binary _setup_opencode_force_heal " \
				"_setup_opencode_first_time_install setup_opencode_cli setup_opencode_runtimes"
			n = split(fn_list, names, " ")
			for (i = 1; i <= n; i++) want[names[i]] = 1
			in_fn = 0
		}
		!in_fn && /^[A-Za-z0-9_]+\(\)/ {
			fn = $0
			sub(/\(\).*/, "", fn)
			if (fn in want) {
				in_fn = 1
				print
				next
			}
		}
		in_fn {
			print
			if (/^}$/) in_fn = 0
		}
	' "$TOOL_INSTALL" >"$SANDBOX/extract.sh"
	# Verify extraction worked
	if ! grep -q "^_setup_validate_opencode_binary()" "$SANDBOX/extract.sh"; then
		echo "FAIL: extraction did not capture _setup_validate_opencode_binary" >&2
		exit 1
	fi
	return 0
}
extract_functions

extract_common_npm_global_install() {
	awk '
		/^_npm_global_prefix_needs_sudo\(\)/, /^}$/ { print; next }
		/^_npm_global_install_via_npm\(\)/, /^}$/ { print; next }
		/^npm_global_install\(\)/, /^}$/ { print; next }
	' "$SETUP_COMMON" >"$SANDBOX/common-extract.sh"
	if ! grep -q "^_npm_global_prefix_needs_sudo()" "$SANDBOX/common-extract.sh" || \
		! grep -q "^_npm_global_install_via_npm()" "$SANDBOX/common-extract.sh" || \
		! grep -q "^npm_global_install()" "$SANDBOX/common-extract.sh"; then
		echo "FAIL: extraction did not capture npm_global_install" >&2
		exit 1
	fi
	return 0
}
extract_common_npm_global_install

source_extracted() {
	# shellcheck disable=SC2317
	print_info() { echo "INFO: $*"; return 0; }
	# shellcheck disable=SC2317
	print_success() { echo "OK: $*"; return 0; }
	# shellcheck disable=SC2317
	print_warning() { echo "WARN: $*"; return 0; }
	# shellcheck disable=SC2317
	setup_prompt() {
		local _var="$1"
		local _prompt="$2"
		local _default="$3"
		: "$_prompt"
		printf -v "$_var" '%s' "$_default"
		return $?
	}
	# shellcheck disable=SC2317
	run_with_spinner() { shift; "$@"; return $?; }
	# shellcheck disable=SC2317
	npm_global_install() {
		# Simulate install: drop a fake 'opencode' shim into the sandbox PATH
		# that returns a real-shaped opencode version.
		echo "[npm_global_install stub] $*" >&2
		cat >"$SANDBOX/bin/opencode" <<'INNER_EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && echo "1.14.25"
[[ "${1:-}" == "--help" ]] && echo "opencode run [message..]     run opencode with a message"
exit 0
INNER_EOF
		chmod +x "$SANDBOX/bin/opencode"
		return 0
	}
	export -f print_info print_success print_warning setup_prompt run_with_spinner npm_global_install 2>/dev/null || true
	# shellcheck disable=SC1090
	source "$SANDBOX/extract.sh"
	export INSTALL_DIR="$REPO_ROOT"
	# shellcheck source=../opencode-v2-runtime-upgrade-lib.sh
	source "$REPO_ROOT/.agents/scripts/opencode-v2-runtime-upgrade-lib.sh"
	return 0
}

echo "Nix regression: logical profiles, aliases, quoting, and safe replacement"
(
	source_extracted
	# Discovery probes /opt/homebrew/bin before PATH; treat host binaries
	# outside the sandbox (logical or physical path) as ephemeral so a
	# Homebrew OpenCode cannot win.
	sandbox_physical=$(cd "$SANDBOX" && pwd -P)
	_setup_opencode_binary_is_ephemeral() {
		local bin="$1"
		[[ "$bin" == "$SANDBOX/"* || "$bin" == "$sandbox_physical/"* ]] && return 1
		return 0
	}
	export HOME="$SANDBOX/nix home"
	store="$HOME/store generation \$literal \"quoted\""
	profile="$HOME/.nix-profile/bin/opencode"
	shim="$HOME/.local/bin/opencode"
	mkdir -p "$store/bin" "$HOME/.local/bin"
	cat >"$store/bin/opencode" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
--version) printf '1.14.25\n' ;;
--help) printf 'opencode run [message..]\n' ;;
args) shift; printf '<%s>\n' "$@"; exit 23 ;;
path) printf '%s\n' "$PATH" ;;
esac
exit 0
EOF
	chmod +x "$store/bin/opencode"
	ln -s "$store" "$HOME/.nix-profile"
	_setup_write_opencode_v1_shim "$shim" "/missing/opencode" ""
	chmod +x "$shim"
	# Profile dirs are found only because they are on PATH: no built-in roots.
	export PATH="$HOME/.local/bin:/usr/bin:/bin"
	printf 'no-path-profile=%s\n' "$(_setup_find_valid_opencode_binary 2>/dev/null || true)"
	export PATH="$HOME/.local/bin:$HOME/.nix-profile/bin:/usr/bin:/bin"
	printf 'discovered=%s\n' "$(_setup_find_valid_opencode_binary)"
	rm "$HOME/.nix-profile"
	mkdir -p "$HOME/.local/state/nix"
	ln -s "$store" "$HOME/.local/state/nix/profile"
	export PATH="$HOME/.local/bin:$HOME/.local/state/nix/profile/bin:/usr/bin:/bin"
	printf 'modern=%s\n' "$(_setup_find_valid_opencode_binary)"
	rm "$HOME/.local/state/nix/profile"
	export PATH="$HOME/.local/bin:$store/bin:/usr/bin:/bin"
	printf 'store-path=%s\n' "$(_setup_find_valid_opencode_binary)"
	export PATH="$HOME/.local/bin:$HOME/.nix-profile/bin:/usr/bin:/bin"
	ln -s "$store" "$HOME/.nix-profile"
	_setup_ensure_opencode_stable_shim "$profile" >/dev/null
	printf 'target=%s\n' "$(_setup_opencode_managed_shim_target "$shim")"
	printf 'daemon=%s\n' "$(env -i HOME="$HOME" PATH=/usr/bin:/bin "$shim" --version)"
	checksum=$(cksum "$shim")
	_setup_ensure_opencode_stable_shim "$profile" >/dev/null
	[[ "$checksum" == "$(cksum "$shim")" ]] && printf 'idempotent=yes\n'
	ln -s "$shim" "$HOME/alias"
	printf 'alias-discovery=%s\n' "$(_setup_find_valid_opencode_binary "$HOME/alias")"
	_setup_ensure_opencode_stable_shim "$HOME/alias" >/dev/null
	printf 'alias-target=%s\n' "$(_setup_opencode_managed_shim_target "$shim")"
	# The launcher follows an upgraded profile rather than pinning its store.
	mkdir -p "$HOME/next/bin"
	cp "$store/bin/opencode" "$HOME/next/bin/opencode"
	rm "$HOME/.nix-profile"
	ln -s "$HOME/next" "$HOME/.nix-profile"
	rm -rf "$store"
	printf 'upgraded=%s\n' "$("$shim" --version)"
	# Exercise shell-special target paths too, not only spaces in HOME.
	special="$HOME/next/bin/opencode \$literal \"quoted\" \`tick\` \\slash"
	cp "$HOME/next/bin/opencode" "$special"
	_setup_ensure_opencode_stable_shim "$special" >/dev/null
	[[ "$(_setup_opencode_managed_shim_target "$shim")" == "$special" ]] && printf 'quoted-target=yes\n'
	rc=0
	# shellcheck disable=SC2016 # Deliberately forward literal shell syntax.
	"$shim" args 'a b' '\$not-expanded' '"quoted"' >"$SANDBOX/nix-args" || rc=$?
	printf 'exit=%s\n' "$rc"
	checksum=$(cksum "$shim")
	_setup_ensure_opencode_stable_shim "$HOME/missing" >/dev/null 2>&1 && exit 1
	[[ "$checksum" == "$(cksum "$shim")" ]] && printf 'missing-preserved=yes\n'
	# Reject a managed chain that reaches its own symlink alias before probing.
	_setup_write_opencode_v1_shim "$HOME/cycle" "$HOME/cycle-alias" ""
	chmod +x "$HOME/cycle"
	ln -s "$HOME/cycle" "$HOME/cycle-alias"
	SECONDS=0
	rc=0
	_setup_validate_opencode_binary "$HOME/cycle" || rc=$?
	printf 'cycle=%s\n' "$rc"
	[[ "$SECONDS" -lt 3 ]] && printf 'cycle-bounded=yes\n'
	# A generated-launcher failure must not replace a functioning launcher.
	_setup_validate_opencode_binary() {
		local bin="$1"
		[[ "$bin" == *.tmp.* ]] && return 1
		return 0
	}
	_setup_ensure_opencode_stable_shim "$profile" >/dev/null 2>&1 && exit 1
	[[ "$checksum" == "$(cksum "$shim")" ]] && printf 'failed-generation-preserved=yes\n'
) >"$SANDBOX/nix-results"
case "$(grep '^no-path-profile=' "$SANDBOX/nix-results")" in
*"/.nix-profile/"* | *"/nix/profile/"*) assert_eq "profile not on PATH is ignored" "ignored" "discovered" ;;
*) assert_eq "profile not on PATH is ignored" "ignored" "ignored" ;;
esac
assert_eq "Nix profile discovered behind local shim" "discovered=$SANDBOX/nix home/.nix-profile/bin/opencode" "$(grep '^discovered=' "$SANDBOX/nix-results")"
assert_eq "modern Nix profile discovered" "modern=$SANDBOX/nix home/.local/state/nix/profile/bin/opencode" "$(grep '^modern=' "$SANDBOX/nix-results")"
assert_eq "later store PATH candidate discovered" "store-path=$SANDBOX/nix home/store generation \$literal \"quoted\"/bin/opencode" "$(grep '^store-path=' "$SANDBOX/nix-results")"
assert_eq "profile path remains logical" "target=$SANDBOX/nix home/.nix-profile/bin/opencode" "$(grep '^target=' "$SANDBOX/nix-results")"
assert_eq "clean daemon executes generated shim" "daemon=1.14.25" "$(grep '^daemon=' "$SANDBOX/nix-results")"
assert_eq "repeated setup is idempotent" "idempotent=yes" "$(grep '^idempotent=' "$SANDBOX/nix-results")"
assert_eq "discovery rejects shim symlink alias" "alias-discovery=$SANDBOX/nix home/.nix-profile/bin/opencode" "$(grep '^alias-discovery=' "$SANDBOX/nix-results")"
assert_eq "alias input unwraps to real target" "alias-target=$SANDBOX/nix home/.nix-profile/bin/opencode" "$(grep '^alias-target=' "$SANDBOX/nix-results")"
assert_eq "profile upgrade survives old store removal" "upgraded=1.14.25" "$(grep '^upgraded=' "$SANDBOX/nix-results")"
assert_eq "shell-special target round trips" "quoted-target=yes" "$(grep '^quoted-target=' "$SANDBOX/nix-results")"
assert_eq "argument boundaries and literal text preserved" $'<a b>\n<\\$not-expanded>\n<"quoted">' "$(<"$SANDBOX/nix-args")"
assert_eq "underlying exit status preserved" "exit=23" "$(grep '^exit=' "$SANDBOX/nix-results")"
assert_eq "missing target preserves launcher" "missing-preserved=yes" "$(grep '^missing-preserved=' "$SANDBOX/nix-results")"
assert_eq "recursive alias rejected" "cycle=2" "$(grep '^cycle=' "$SANDBOX/nix-results")"
assert_eq "recursive alias rejected without execution" "cycle-bounded=yes" "$(grep '^cycle-bounded=' "$SANDBOX/nix-results")"
assert_eq "failed generated launcher preserves original" "failed-generation-preserved=yes" "$(grep '^failed-generation-preserved=' "$SANDBOX/nix-results")"

# --- Test 1: validator on real opencode ------------------------------------
echo "Test 1: _setup_validate_opencode_binary on real opencode shim"
cat >"$SANDBOX/bin/opencode-real" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && echo "1.14.25"
[[ "${1:-}" == "--help" ]] && echo "opencode run [message..]     run opencode with a message"
exit 0
EOF
chmod +x "$SANDBOX/bin/opencode-real"
(
	source_extracted
	rc=0
	_setup_validate_opencode_binary "$SANDBOX/bin/opencode-real" || rc=$?
	echo "$rc"
) >"$SANDBOX/out1" 2>&1
assert_eq "real opencode -> rc=0" "0" "$(tail -1 "$SANDBOX/out1")"

# --- Test 1b: validator accepts equivalent help formatting ------------------
echo "Test 1b: _setup_validate_opencode_binary accepts flexible help format"
cat >"$SANDBOX/bin/opencode-flex-help" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && echo "1.14.25"
[[ "${1:-}" == "--help" ]] && printf '%s\n' "Usage: opencode run <message>" "Commands:" "  run  Execute a prompt"
exit 0
EOF
chmod +x "$SANDBOX/bin/opencode-flex-help"
(
	source_extracted
	rc=0
	_setup_validate_opencode_binary "$SANDBOX/bin/opencode-flex-help" || rc=$?
	echo "$rc"
) >"$SANDBOX/out1b" 2>&1
assert_eq "flex help opencode -> rc=0" "0" "$(tail -1 "$SANDBOX/out1b")"

# --- Test 1c: PATH helpers reject relative bin dirs and empty PATH colons ----
echo "Test 1c: _setup_opencode_node_path_for_binary avoids relative PATH entries"
(
	source_extracted
	_setup_opencode_node_path_for_binary "opencode"
) >"$SANDBOX/out1c" 2>&1
relative_path_value=$(tail -1 "$SANDBOX/out1c")
case "$relative_path_value" in
	.* | *:.:* | *:.) assert_eq "relative bin dir omitted from PATH" "no-relative" "relative" ;;
	*) assert_eq "relative bin dir omitted from PATH" "no-relative" "no-relative" ;;
esac

echo "Test 1d: _setup_opencode_help_output avoids trailing colon with empty PATH"
cat >"$SANDBOX/bin/opencode-path-check" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--help" ]]; then
	[[ "$PATH" == *: ]] && exit 42
	echo "opencode run [message..]     run opencode with a message"
	exit 0
fi
exit 0
EOF
chmod +x "$SANDBOX/bin/opencode-path-check"
(
	source_extracted
	PATH="" _setup_opencode_help_output "$SANDBOX/bin/opencode-path-check"
) >"$SANDBOX/out1d" 2>&1 || rc1d=$?
assert_eq "empty PATH expansion has no trailing colon" "0" "${rc1d:-0}"

echo "Test 1e: validator accepts OpenCode help emitted on stderr"
cat >"$SANDBOX/bin/opencode-stderr-help" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && echo "1.18.31"
[[ "${1:-}" == "--help" ]] && echo "opencode run [message..]     run opencode with a message" >&2
exit 0
EOF
chmod +x "$SANDBOX/bin/opencode-stderr-help"
(
	source_extracted
	rc=0
	_setup_validate_opencode_binary "$SANDBOX/bin/opencode-stderr-help" || rc=$?
	echo "$rc"
) >"$SANDBOX/out1e" 2>&1
assert_eq "stderr help opencode -> rc=0" "0" "$(tail -1 "$SANDBOX/out1e")"

# --- Test 2: validator on claude CLI shim ----------------------------------
echo "Test 2: _setup_validate_opencode_binary on claude CLI shim"
cat >"$SANDBOX/bin/opencode-claude" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && echo "2.1.119 (Claude Code)"
[[ "${1:-}" == "--help" ]] && echo "Claude Code"
EOF
chmod +x "$SANDBOX/bin/opencode-claude"
(
	source_extracted
	rc=0
	_setup_validate_opencode_binary "$SANDBOX/bin/opencode-claude" || rc=$?
	echo "$rc"
) >"$SANDBOX/out2" 2>&1
assert_eq "claude shim -> rc=1" "1" "$(tail -1 "$SANDBOX/out2")"

echo "Test 2d: V2 profile accepts only a V2 OpenCode binary"
cat >"$SANDBOX/bin/opencode-v2" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && echo "opencode v2.0.3"
[[ "${1:-}" == "--help" ]] && printf 'OpenCode command line interface\nrun  Run OpenCode with a message\n'
[[ "$*" == *auth-env* ]] && printf '%s|%s\n' "${XDG_CONFIG_HOME:-}" "${GH_CONFIG_DIR:-}"
exit 0
EOF
chmod +x "$SANDBOX/bin/opencode-v2"
(
	source_extracted
	AIDEVOPS_OPENCODE_PROFILE=v2 _setup_validate_opencode_binary "$SANDBOX/bin/opencode-v2"
) >"$SANDBOX/out2d" 2>&1
assert_eq "V2 profile accepts V2 binary" "0" "$?"
(
	source_extracted
	rc=0
	AIDEVOPS_OPENCODE_PROFILE=v2 _setup_validate_opencode_binary "$SANDBOX/bin/opencode-real" || rc=$?
	echo "$rc"
) >"$SANDBOX/out2e" 2>&1
assert_eq "V2 profile rejects V1 binary" "1" "$(tail -1 "$SANDBOX/out2e")"

# Exercise the generated shim even on hosts whose unrelated V1 install tests
# encounter a pre-existing system OpenCode binary.
(
	source_extracted
	_setup_write_opencode_v2_shim "$SANDBOX/v2-auth-shim" "$SANDBOX/bin/opencode-v2" ""
)
chmod +x "$SANDBOX/v2-auth-shim"
assert_eq "V2 shim forwards the default gh config to tool shells" \
	"$HOME/.aidevops/runtimes/opencode-v2/config|$HOME/.config/gh" \
	"$(env -u GH_CONFIG_DIR -u XDG_CONFIG_HOME AIDEVOPS_TABBY_V2_RECOVERY=0 "$SANDBOX/v2-auth-shim" auth-env)"
assert_eq "V2 service forwards the caller's XDG gh config" \
	"$HOME/.aidevops/runtimes/opencode-v2/config|$HOME/caller-config/gh" \
	"$(env -u GH_CONFIG_DIR XDG_CONFIG_HOME="$HOME/caller-config" AIDEVOPS_TABBY_V2_RECOVERY=0 "$SANDBOX/v2-auth-shim" serve auth-env)"
assert_eq "V2 service retains an explicit gh config override" \
	"$HOME/.aidevops/runtimes/opencode-v2/config|$HOME/custom-gh" \
	"$(GH_CONFIG_DIR="$HOME/custom-gh" AIDEVOPS_TABBY_V2_RECOVERY=0 "$SANDBOX/v2-auth-shim" service auth-env)"

# --- Test 2b: validator rejects multi-digit non-opencode majors ------------
echo "Test 2b: _setup_validate_opencode_binary rejects major >=10"
cat >"$SANDBOX/bin/opencode-major10" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && echo "10.0.0"
[[ "${1:-}" == "--help" ]] && echo "opencode run [message..]     run opencode with a message"
EOF
chmod +x "$SANDBOX/bin/opencode-major10"
(
	source_extracted
	rc=0
	_setup_validate_opencode_binary "$SANDBOX/bin/opencode-major10" || rc=$?
	echo "$rc"
) >"$SANDBOX/out2b" 2>&1
assert_eq "major 10 shim -> rc=1" "1" "$(tail -1 "$SANDBOX/out2b")"

# --- Test 2c: validator rejects Qwen Code semver-compatible output ----------
echo "Test 2c: _setup_validate_opencode_binary rejects qwen CLI shim"
cat >"$SANDBOX/bin/opencode-qwen" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && echo "0.2.1"
[[ "${1:-}" == "--help" ]] && echo "Qwen Code - Launch an interactive CLI"
EOF
chmod +x "$SANDBOX/bin/opencode-qwen"
(
	source_extracted
	rc=0
	_setup_validate_opencode_binary "$SANDBOX/bin/opencode-qwen" || rc=$?
	echo "$rc"
) >"$SANDBOX/out2c" 2>&1
assert_eq "qwen shim -> rc=1" "1" "$(tail -1 "$SANDBOX/out2c")"

# --- Test 3: validator on missing path -------------------------------------
echo "Test 3: _setup_validate_opencode_binary on missing path"
(
	source_extracted
	rc=0
	_setup_validate_opencode_binary "$SANDBOX/bin/does-not-exist" || rc=$?
	echo "$rc"
) >"$SANDBOX/out3" 2>&1
assert_eq "missing path -> rc=2" "2" "$(tail -1 "$SANDBOX/out3")"

# --- Test 3b: validator bounds hanging --version ---------------------------
echo "Test 3b: _setup_validate_opencode_binary bounds hanging --version"
cat >"$SANDBOX/bin/opencode-slow" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
	sleep 5
	echo "1.14.25"
fi
[[ "${1:-}" == "--help" ]] && echo "opencode run [message..]     run opencode with a message"
EOF
chmod +x "$SANDBOX/bin/opencode-slow"
(
	source_extracted
	export AIDEVOPS_OPENCODE_VERSION_TIMEOUT=1
	SECONDS=0
	rc=0
	_setup_validate_opencode_binary "$SANDBOX/bin/opencode-slow" || rc=$?
	printf 'rc=%s elapsed=%s\n' "$rc" "$SECONDS"
) >"$SANDBOX/out3b" 2>&1
rc3b=$(grep '^rc=' "$SANDBOX/out3b" | tail -1)
elapsed3b="${rc3b##*elapsed=}"
rc3b="${rc3b%% elapsed=*}"
assert_eq "hanging version -> rc=2" "rc=2" "$rc3b"
if [[ "$elapsed3b" =~ ^[0-9]+$ ]] && [[ "$elapsed3b" -le 3 ]]; then
	assert_eq "hanging version returns within bound" "bounded" "bounded"
else
	assert_eq "hanging version returns within bound" "elapsed<=3" "elapsed=${elapsed3b}"
fi

# --- Test 4: setup_opencode_cli skip when valid + persists path ------------
echo "Test 4: setup_opencode_cli skip-when-valid path"
rm -f "$HOME/.aidevops/.opencode-bin-resolved"
cp "$SANDBOX/bin/opencode-real" "$SANDBOX/bin/opencode"
(
	source_extracted
	_setup_opencode_binary_is_ephemeral() {
		local bin="$1"
		[[ "$bin" == "$SANDBOX/bin/"* ]] && return 1
		return 0
	}
	export PATH="$SANDBOX/bin:$PATH"
	rc=0
	setup_opencode_cli || rc=$?
	echo "rc=$rc"
	cat "$HOME/.aidevops/.opencode-bin-resolved" 2>/dev/null || echo "MISSING"
) >"$SANDBOX/out4" 2>&1
rc4=$(grep '^rc=' "$SANDBOX/out4" | tail -1)
resolved4=$(tail -1 "$SANDBOX/out4")
assert_eq "skip-when-valid rc" "rc=0" "$rc4"
assert_eq "skip-when-valid resolved-path file" "$HOME/.local/bin/opencode" "$resolved4"

# --- Test 4b: setup_opencode_cli accepts valid Homebrew opencode ------------
echo "Test 4b: setup_opencode_cli accepts valid Homebrew opencode"
rm -f "$HOME/.aidevops/.opencode-bin-resolved"
mkdir -p "$SANDBOX/homebrew/bin"
cp "$SANDBOX/bin/opencode-real" "$SANDBOX/homebrew/bin/opencode"
(
	source_extracted
	export PATH="$SANDBOX/homebrew/bin:$PATH"
	npm_global_install() {
		printf '%s\n' "unexpected npm_global_install $*" >&2
		return 1
	}
	export -f npm_global_install 2>/dev/null || true
	rc=0
	setup_opencode_cli || rc=$?
	echo "rc=$rc"
	cat "$HOME/.aidevops/.opencode-bin-resolved" 2>/dev/null || echo "MISSING"
) >"$SANDBOX/out4b" 2>&1
rc4b=$(grep '^rc=' "$SANDBOX/out4b" | tail -1)
resolved4b=$(tail -1 "$SANDBOX/out4b")
homebrew_install_invoked=$(grep -c "unexpected npm_global_install" "$SANDBOX/out4b" || true)
homebrew_sudo_hint=$(grep -c "sudo npm install" "$SANDBOX/out4b" || true)
assert_eq "valid Homebrew opencode rc" "rc=0" "$rc4b"
assert_eq "valid Homebrew opencode resolved" "$HOME/.local/bin/opencode" "$resolved4b"
assert_eq "valid Homebrew opencode avoids installer" "0" "$homebrew_install_invoked"
assert_eq "valid Homebrew opencode avoids sudo npm hint" "0" "$homebrew_sudo_hint"

# --- Test 5: setup_opencode_cli auto-heal on wrong package -----------------
# Critical t2891 path: when 'opencode' resolves to claude CLI (rc=1),
# the function MUST trigger force-heal (calls npm_global_install) and
# NOT return early like the pre-fix code did.
echo "Test 5: setup_opencode_cli force-heal on claude CLI shim"
rm -f "$HOME/.aidevops/.opencode-bin-resolved"
rm -f "$HOME/.local/bin/opencode"
cp "$SANDBOX/bin/opencode-claude" "$SANDBOX/bin/opencode"
(
	source_extracted
	_setup_opencode_binary_is_ephemeral() {
		local bin="$1"
		[[ "$bin" == "$SANDBOX/bin/"* ]] && return 1
		return 0
	}
	# Keep this force-heal case isolated from any valid host-level OpenCode.
	_setup_find_valid_opencode_alternative() { return 1; }
	export PATH="$SANDBOX/bin:$PATH"
	rc=0
	setup_opencode_cli || rc=$?
	echo "rc=$rc"
) >"$SANDBOX/out5" 2>&1
rc5=$(grep '^rc=' "$SANDBOX/out5" | tail -1)
heal_warned=$(grep -c "wrong package" "$SANDBOX/out5" || true)
heal_invoked=$(grep -c "npm_global_install stub" "$SANDBOX/out5" || true)
post_heal_success=$(grep -c "OpenCode CLI:.*1\.14\.25" "$SANDBOX/out5" || true)
assert_eq "force-heal rc" "rc=0" "$rc5"
assert_eq "force-heal warned about wrong package" "1" "$heal_warned"
assert_eq "force-heal invoked installer" "1" "$heal_invoked"
assert_eq "post-heal validation success" "1" "$post_heal_success"

# --- Test 6: post-heal persists resolved path ------------------------------
echo "Test 6: post-heal persisted resolved path"
[[ -f "$HOME/.aidevops/.opencode-bin-resolved" ]] && resolved6=$(cat "$HOME/.aidevops/.opencode-bin-resolved") || resolved6="MISSING"
assert_eq "post-heal resolved-path file populated" "$HOME/.local/bin/opencode" "$resolved6"

# --- Test 6b: bad stable shim is rewritten from another valid install -------
echo "Test 6b: setup_opencode_cli rewrites qwen stable shim from valid bun install"
rm -f "$HOME/.aidevops/.opencode-bin-resolved"
mkdir -p "$HOME/.local/bin" "$HOME/.bun/bin"
cp "$SANDBOX/bin/opencode-qwen" "$HOME/.local/bin/opencode"
cp "$SANDBOX/bin/opencode-real" "$HOME/.bun/bin/opencode"
(
	source_extracted
	export PATH="$HOME/.local/bin:$HOME/.bun/bin:$PATH"
	rc=0
	setup_opencode_cli || rc=$?
	echo "rc=$rc"
	cat "$HOME/.aidevops/.opencode-bin-resolved" 2>/dev/null || echo "MISSING"
) >"$SANDBOX/out6b" 2>&1
rc6b=$(grep '^rc=' "$SANDBOX/out6b" | tail -1)
resolved6b=$(tail -1 "$SANDBOX/out6b")
assert_eq "qwen stable shim heal rc" "rc=0" "$rc6b"
assert_eq "qwen stable shim rewritten" "$HOME/.local/bin/opencode" "$resolved6b"
shim_help6b=""
if shim_help6b=$("$HOME/.local/bin/opencode" --help 2>&1) && grep -q 'opencode run \[message\.\.\]' <<<"$shim_help6b"; then
	assert_eq "qwen shim now points to valid opencode" "rewritten" "rewritten"
else
	assert_eq "qwen shim now points to valid opencode" "rewritten" "not-rewritten"
fi

# --- Test 7: auto-heal bounds hanging installer ----------------------------
echo "Test 7: setup_opencode_cli bounds hanging auto-heal installer"
rm -f "$HOME/.aidevops/.opencode-bin-resolved"
rm -f "$HOME/.bun/bin/opencode"
cp "$SANDBOX/bin/opencode-claude" "$SANDBOX/bin/opencode"
(
	source_extracted
	# Discovery probes /opt/homebrew/bin before PATH. Keep the whole sandbox,
	# including HOME, persistent so host binaries stay ephemeral and are
	# skipped; otherwise a host OpenCode wins and its load-dependent startup
	# replaces the hanging installer this test bounds.
	sandbox_physical=$(cd "$SANDBOX" && pwd -P)
	_setup_opencode_binary_is_ephemeral() {
		local bin="$1"
		[[ "$bin" == "$SANDBOX/"* || "$bin" == "$sandbox_physical/"* ]] && return 1
		return 0
	}
	# Hang far beyond the bound below so an unbounded installer cannot pass;
	# one-second steps leave at most a one-second orphan once timed out.
	npm_global_install() {
		local waited=0
		while [[ "$waited" -lt 60 ]]; do
			sleep 1
			waited=$((waited + 1))
		done
		return 0
	}
	export -f npm_global_install 2>/dev/null || true
	export PATH="$SANDBOX/bin:$PATH"
	export AIDEVOPS_OPENCODE_VERSION_TIMEOUT=1
	export AIDEVOPS_OPENCODE_INSTALL_TIMEOUT=1
	SECONDS=0
	rc=0
	setup_opencode_cli || rc=$?
	printf 'rc=%s elapsed=%s\n' "$rc" "$SECONDS"
) >"$SANDBOX/out7" 2>&1
rc7=$(grep '^rc=' "$SANDBOX/out7" | tail -1)
elapsed7="${rc7##*elapsed=}"
rc7="${rc7%% elapsed=*}"
heal_warned7=$(grep -c "wrong package" "$SANDBOX/out7" || true)
assert_eq "hanging auto-heal fail-opens" "rc=0" "$rc7"
assert_eq "hanging auto-heal exercises the heal installer" "1" "$heal_warned7"
# The installer hangs 60s; 30s leaves headroom for a heavily loaded host.
if [[ "$elapsed7" =~ ^[0-9]+$ ]] && [[ "$elapsed7" -le 30 ]]; then
	assert_eq "hanging auto-heal returns within bound" "bounded" "bounded"
else
	assert_eq "hanging auto-heal returns within bound" "elapsed<=30" "elapsed=${elapsed7}"
fi

# --- Test 7b: first install chooses npm when npm and bun are both present ----
echo "Test 7b: setup_opencode_cli first install prompt prefers npm over bun"
rm -f "$HOME/.aidevops/.opencode-bin-resolved" "$SANDBOX/bin/opencode"
cat >"$SANDBOX/bin/npm" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$SANDBOX/bin/bun" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$SANDBOX/bin/npm" "$SANDBOX/bin/bun"
(
	source_extracted
	_setup_find_valid_opencode_alternative() { return 1; }
	setup_prompt() {
		local _var="$1"
		local _prompt="$2"
		local _default="$3"
		printf '%s\n' "$_prompt"
		printf -v "$_var" '%s' "$_default"
		return $?
	}
	export -f setup_prompt 2>/dev/null || true
	export PATH="$SANDBOX/bin:/usr/bin:/bin"
	rc=0
	setup_opencode_cli || rc=$?
	echo "rc=$rc"
) >"$SANDBOX/out7b" 2>&1
rc7b=$(grep '^rc=' "$SANDBOX/out7b" | tail -1)
npm_prompt7b=$(grep -c "Install OpenCode via npm" "$SANDBOX/out7b" || true)
bun_prompt7b=$(grep -c "Install OpenCode via bun" "$SANDBOX/out7b" || true)
assert_eq "first install npm+bun rc" "rc=0" "$rc7b"
assert_eq "first install prompt uses npm" "1" "$npm_prompt7b"
assert_eq "first install prompt avoids bun" "0" "$bun_prompt7b"

# --- Test 8: install failure hint matches selected installer -----------------
echo "Test 8: setup_opencode_cli install failure omits hard-coded sudo npm hint"
rm -f "$HOME/.aidevops/.opencode-bin-resolved" "$SANDBOX/bin/opencode" "$SANDBOX/bin/bun"
cat >"$SANDBOX/bin/npm" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$SANDBOX/bin/npm"
(
	source_extracted
	_setup_find_valid_opencode_alternative() { return 1; }
	npm_global_install() {
		printf '%s\n' "installer failed: permission denied" >&2
		return 1
	}
	export -f npm_global_install 2>/dev/null || true
	export PATH="$SANDBOX/bin:/usr/bin:/bin"
	rc=0
	setup_opencode_cli || rc=$?
	echo "rc=$rc"
) >"$SANDBOX/out8" 2>&1
rc8=$(grep '^rc=' "$SANDBOX/out8" | tail -1)
sudo_hint8=$(grep -c "sudo npm install" "$SANDBOX/out8" || true)
npm_hint8=$(grep -c "Try manually: npm install -g opencode-ai" "$SANDBOX/out8" || true)
assert_eq "install failure rc" "rc=0" "$rc8"
assert_eq "install failure has no sudo npm hint" "0" "$sudo_hint8"
assert_eq "install failure uses npm hint" "1" "$npm_hint8"

# --- Test 9: first identity probes can time out after installation -----------
echo "Test 9: setup retries transient post-install OpenCode validation"
rm -f "$HOME/.aidevops/.opencode-bin-resolved" "$HOME/.local/bin/opencode" "$SANDBOX/bin/opencode" "$SANDBOX/transient-probes"
(
	source_extracted
	_setup_opencode_binary_is_ephemeral() {
		local bin="$1"
		[[ "$bin" == "$SANDBOX/bin/"* ]] && return 1
		return 0
	}
	_setup_find_valid_opencode_binary() {
		local preferred_bin="${1:-}"
		[[ -n "$preferred_bin" ]] || return 1
		_setup_validate_opencode_binary "$preferred_bin" || return 1
		printf '%s\n' "$preferred_bin"
	}
	npm_global_install() {
		cat >"$SANDBOX/bin/opencode" <<'INNER_EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
	probe_file="$(dirname "$0")/../transient-probes"
	probe_count=0
	[[ -f "$probe_file" ]] && probe_count=$(cat "$probe_file")
	probe_count=$((probe_count + 1))
	printf '%s\n' "$probe_count" >"$probe_file"
	if [[ "$probe_count" -le 2 ]]; then
		sleep 5
	fi
	echo "1.14.25"
fi
[[ "${1:-}" == "--help" ]] && echo "opencode run [message..]     run opencode with a message"
exit 0
INNER_EOF
		chmod +x "$SANDBOX/bin/opencode"
		return 0
	}
	export -f npm_global_install 2>/dev/null || true
	export PATH="$SANDBOX/bin:/usr/bin:/bin"
	export AIDEVOPS_OPENCODE_VERSION_TIMEOUT=1
	export AIDEVOPS_OPENCODE_POST_INSTALL_ATTEMPTS=3
	export AIDEVOPS_OPENCODE_POST_INSTALL_RETRY_DELAY=0
	rc=0
	setup_opencode_cli || rc=$?
	echo "rc=$rc"
	cat "$HOME/.aidevops/.opencode-bin-resolved" 2>/dev/null || echo "MISSING"
) >"$SANDBOX/out9" 2>&1
rc9=$(grep '^rc=' "$SANDBOX/out9" | tail -1)
resolved9=$(tail -1 "$SANDBOX/out9")
install_count9=$(grep -c "OpenCode installed" "$SANDBOX/out9" || true)
probe_count9=$(cat "$SANDBOX/transient-probes" 2>/dev/null || printf '0')
assert_eq "transient post-install validation rc" "rc=0" "$rc9"
assert_eq "transient post-install validation records stable shim" "$HOME/.local/bin/opencode" "$resolved9"
assert_eq "transient post-install validation installs once" "1" "$install_count9"
if [[ "$probe_count9" -ge 3 ]]; then
	assert_eq "transient post-install validation retries" "retried" "retried"
else
	assert_eq "transient post-install validation retries" "retried" "probes=$probe_count9"
fi

# --- Test 10: Homebrew-owned invalid binary gets brew remediation -----------
echo "Test 10: setup_opencode_cli failure hint respects Homebrew ownership"
rm -f "$HOME/.aidevops/.opencode-bin-resolved" "$SANDBOX/bin/opencode"
mkdir -p "$SANDBOX/homebrew/bin" "$SANDBOX/homebrew/Cellar/opencode/1.0.0/bin"
cat >"$SANDBOX/homebrew/bin/opencode" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && echo "not-a-version"
[[ "${1:-}" == "--help" ]] && echo "not opencode"
exit 0
EOF
chmod +x "$SANDBOX/homebrew/bin/opencode"
cat >"$SANDBOX/bin/brew" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "--prefix" && "\${2:-}" == "opencode" ]]; then
	printf '%s\n' "$SANDBOX/homebrew"
	exit 0
fi
if [[ "\${1:-}" == "--prefix" ]]; then
	printf '%s\n' "$SANDBOX/homebrew"
	exit 0
fi
exit 1
EOF
chmod +x "$SANDBOX/bin/brew"
(
	source_extracted
	_setup_find_valid_opencode_alternative() { return 1; }
	_setup_opencode_binary_is_ephemeral() {
		local bin="$1"
		case "$bin" in
		"$SANDBOX/bin/"*|"$SANDBOX/homebrew/bin/"*) return 1 ;;
		*) return 0 ;;
		esac
	}
	npm_global_install() { return 1; }
	export -f npm_global_install 2>/dev/null || true
	export PATH="$SANDBOX/homebrew/bin:$SANDBOX/bin:/usr/bin:/bin"
	rc=0
	setup_opencode_cli || rc=$?
	echo "rc=$rc"
) >"$SANDBOX/out9" 2>&1
rc9=$(grep '^rc=' "$SANDBOX/out9" | tail -1)
brew_hint9=$(grep -c "brew reinstall opencode" "$SANDBOX/out9" || true)
sudo_hint9=$(grep -c "sudo npm install" "$SANDBOX/out9" || true)
assert_eq "homebrew remediation rc" "rc=0" "$rc9"
assert_eq "homebrew remediation uses brew" "1" "$brew_hint9"
assert_eq "homebrew remediation has no sudo npm hint" "0" "$sudo_hint9"

# --- Test 11: shared installer policy uses npm first for OpenCode -----------
echo "Test 10: npm_global_install prefers npm for opencode-ai when bun also exists"
# The user prefix deliberately has no lib/ yet: npm creates it, so a writable
# prefix must not fall back to sudo (GH#38399).
mkdir -p "$SANDBOX/install-policy/bin" "$SANDBOX/install-policy/prefix"
cat >"$SANDBOX/install-policy/bin/npm" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "config" && "\${2:-}" == "get" && "\${3:-}" == "prefix" ]]; then
	printf '%s\n' "$SANDBOX/install-policy/prefix"
	exit 0
fi
printf 'npm %s\n' "\$*" >>"$SANDBOX/install-policy/calls"
exit 0
EOF
cat >"$SANDBOX/install-policy/bin/bun" <<EOF
#!/usr/bin/env bash
printf 'bun %s\n' "\$*" >>"$SANDBOX/install-policy/calls"
exit 0
EOF
chmod +x "$SANDBOX/install-policy/bin/npm" "$SANDBOX/install-policy/bin/bun"
(
	# shellcheck source=/dev/null
	source "$SANDBOX/common-extract.sh"
	export PATH="$SANDBOX/install-policy/bin:/usr/bin:/bin"
	npm_global_install opencode-ai@latest
) >"$SANDBOX/out10" 2>&1
assert_eq "opencode-ai with npm+bun uses npm" "npm install -g opencode-ai@latest" "$(cat "$SANDBOX/install-policy/calls")"

echo "Test 10b: npm_global_install keeps bun-first policy for other packages"
rm -f "$SANDBOX/install-policy/calls"
(
	# shellcheck source=/dev/null
	source "$SANDBOX/common-extract.sh"
	export PATH="$SANDBOX/install-policy/bin:/usr/bin:/bin"
	npm_global_install serve-sim@latest
) >"$SANDBOX/out10b" 2>&1
assert_eq "generic packages still use bun first" "bun install -g serve-sim@latest" "$(cat "$SANDBOX/install-policy/calls")"

echo "Test 10c: npm_global_install falls back to bun for opencode-ai without npm"
rm -f "$SANDBOX/install-policy/calls" "$SANDBOX/install-policy/bin/npm"
ln -sf /bin/bash "$SANDBOX/install-policy/bin/bash"
(
	# shellcheck source=/dev/null
	source "$SANDBOX/common-extract.sh"
	export PATH="$SANDBOX/install-policy/bin"
	npm_global_install opencode-ai@latest
) >"$SANDBOX/out10c" 2>&1
assert_eq "opencode-ai bun-only fallback" "bun install -g opencode-ai@latest" "$(cat "$SANDBOX/install-policy/calls")"

echo "Test 11: stable shim rejects ephemeral target for persistent HOME"
mkdir -p "$SANDBOX/ephemeral/bin" "$SANDBOX/persistent-home"
cat >"$SANDBOX/ephemeral/bin/opencode" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
--version) printf '1.18.9\n' ;;
--help) printf 'opencode run [message]\n' ;;
*) printf 'stub\n' ;;
esac
EOF
chmod +x "$SANDBOX/ephemeral/bin/opencode"
shim_rc=0
(
	source_extracted
	export HOME="$SANDBOX/persistent-home"
	_setup_opencode_binary_is_ephemeral() {
		local bin="$1"
		case "$bin" in
		"$SANDBOX/ephemeral"/*) return 0 ;;
		"$SANDBOX/persistent-home/.aidevops-home") return 1 ;;
		*) return 1 ;;
		esac
	}
	_setup_ensure_opencode_stable_shim "$SANDBOX/ephemeral/bin/opencode"
) >"$SANDBOX/ephemeral/stdout" 2>"$SANDBOX/ephemeral/stderr" || shim_rc=$?
assert_eq "ephemeral target rejected" "1" "$shim_rc"
if [[ -e "$SANDBOX/persistent-home/.local/bin/opencode" ]]; then
	assert_eq "ephemeral rejection avoids shim write" "absent" "present"
else
	assert_eq "ephemeral rejection avoids shim write" "absent" "absent"
fi

echo "Test 12: stable shim repairs terminal-title ownership and preserves overrides"
shim_home="$SANDBOX/shim-home"
real_dir="$SANDBOX/stable-opencode/bin"
shim_path="$shim_home/.local/bin/opencode"
mkdir -p "$real_dir" "$(dirname "$shim_path")"
cat >"$real_dir/opencode" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
--version) printf '1.18.9\n' ;;
--help) printf 'opencode run [message]\n' ;;
env-check) printf '%s|%s\n' "${AIDEVOPS_TERMINAL_TITLE_OWNER:-}" "${OPENCODE_DISABLE_TERMINAL_TITLE:-}" ;;
esac
EOF
chmod +x "$real_dir/opencode"
cat >"$shim_path" <<EOF
#!/usr/bin/env bash
# Generated by aidevops setup: daemon-safe OpenCode shim.
exec "$real_dir/opencode" "\$@"
EOF
chmod +x "$shim_path"
(
	source_extracted
	export HOME="$shim_home"
	export PATH="$real_dir:$PATH"
	_setup_opencode_binary_is_ephemeral() { return 1; }
	_setup_ensure_opencode_stable_shim "$real_dir/opencode"
) >"$SANDBOX/out12" 2>&1
assert_eq "old managed shim is repaired" "$shim_path" "$(tail -1 "$SANDBOX/out12")"
if grep -Fq '# aidevops:terminal-title-owner' "$shim_path"; then
	assert_eq "repaired shim records title ownership" "present" "present"
else
	assert_eq "repaired shim records title ownership" "present" "absent"
fi
assert_eq "repaired shim defaults to aidevops ownership" "aidevops|1" "$(env -u AIDEVOPS_TERMINAL_TITLE_OWNER -u OPENCODE_DISABLE_TERMINAL_TITLE "$shim_path" env-check)"
assert_eq "repaired shim preserves explicit OpenCode title flag" "aidevops|false" "$(OPENCODE_DISABLE_TERMINAL_TITLE=false "$shim_path" env-check)"
assert_eq "native owner leaves OpenCode title writer enabled" "native|" "$(env -u OPENCODE_DISABLE_TERMINAL_TITLE AIDEVOPS_TERMINAL_TITLE_OWNER=native "$shim_path" env-check)"
shim_checksum=$(cksum "$shim_path")
(
	source_extracted
	export HOME="$shim_home"
	export PATH="$real_dir:$PATH"
	_setup_opencode_binary_is_ephemeral() { return 1; }
	_setup_ensure_opencode_stable_shim "$real_dir/opencode"
) >/dev/null 2>&1
assert_eq "title-owning shim regeneration is idempotent" "$shim_checksum" "$(cksum "$shim_path")"

echo "Test 13: setup repairs a broken marked shim from a persistent candidate"
repair_home="$SANDBOX/repair-home"
repair_bin="$repair_home/.bun/bin"
repair_shim="$repair_home/.local/bin/opencode"
mkdir -p "$repair_bin" "$(dirname "$repair_shim")"
cp "$SANDBOX/bin/opencode-real" "$repair_bin/opencode"
cat >"$repair_shim" <<'EOF'
#!/usr/bin/env bash
# Generated by aidevops setup: daemon-safe OpenCode shim.
# aidevops:terminal-title-owner
exec "/var/folders/deleted/T/opencode" "$@"
EOF
chmod +x "$repair_shim"
(
	source_extracted
	export HOME="$repair_home"
	export PATH="$repair_home/.local/bin:$repair_bin:$PATH"
	_setup_find_valid_opencode_alternative() { printf '%s\n' "$repair_bin/opencode"; }
	rc=0
	setup_opencode_cli || rc=$?
	printf 'rc=%s\n' "$rc"
) >"$SANDBOX/out13" 2>&1
assert_eq "broken marked shim repair rc" "rc=0" "$(tail -1 "$SANDBOX/out13")"
repair_version13=""
if repair_version13=$("$repair_shim" --version 2>/dev/null) && grep -q '^1\.14\.25$' <<<"$repair_version13" && grep -Fq "$repair_bin/opencode" "$repair_shim"; then
	assert_eq "broken marked shim targets persistent candidate" "repaired" "repaired"
else
	assert_eq "broken marked shim targets persistent candidate" "repaired" "not-repaired"
fi
repair_checksum=$(cksum "$repair_shim")
(
	source_extracted
	export HOME="$repair_home"
	export PATH="$repair_home/.local/bin:$repair_bin:$PATH"
	setup_opencode_cli
) >/dev/null 2>&1
assert_eq "broken marked shim repair is idempotent" "$repair_checksum" "$(cksum "$repair_shim")"

echo "Test 14: V2 stable shim isolates runtime state and defaults the server port"
v2_home="$SANDBOX/v2-home"
v2_real_dir="$v2_home/.bun/bin"
v2_shim="$v2_home/.local/bin/opencode2"
mkdir -p "$v2_real_dir"
cat >"$v2_real_dir/opencode2" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
--version) printf 'opencode v2.0.3\n' ;;
--help) printf 'OpenCode command line interface\nrun  Run OpenCode with a message\n' ;;
env-check)
	printf '%s|%s|%s|%s|%s|%s|%s|%s\n' \
		"${AIDEVOPS_OPENCODE_PROFILE:-}" "${XDG_CONFIG_HOME:-}" \
		"${XDG_DATA_HOME:-}" "${XDG_CACHE_HOME:-}" "${XDG_STATE_HOME:-}" \
		"${TMPDIR:-}" "${OPENCODE_CONFIG:-}" "${AIDEVOPS_OAUTH_POOL_FILE:-}"
	;;
auth-env) printf '%s|%s\n' "${XDG_CONFIG_HOME:-}" "${GH_CONFIG_DIR:-}" ;;
gopass-env)
	printf '%s|%s|%s\n' "${GOPASS_HOMEDIR:-}" "${AIDEVOPS_CALLER_XDG_CONFIG_HOME:-}" "${AIDEVOPS_CALLER_XDG_DATA_HOME:-}"
	;;
pnpm-env) printf '%s|%s\n' "${PNPM_HOME:-unset}" "${npm_config_store_dir:-unset}" ;;
"") printf 'pwd=%s\n' "$PWD" ;;
--session) printf 'session=%s pwd=%s\n' "${2:-}" "$PWD" ;;
*)
	if [[ "$*" == *auth-env* ]]; then
		printf '%s|%s\n' "${XDG_CONFIG_HOME:-}" "${GH_CONFIG_DIR:-}"
	elif [[ "$*" == *gopass-env* ]]; then
		printf '%s|%s|%s\n' "${GOPASS_HOMEDIR:-}" "${AIDEVOPS_CALLER_XDG_CONFIG_HOME:-}" "${AIDEVOPS_CALLER_XDG_DATA_HOME:-}"
	elif [[ "$*" == *session-env* ]]; then
		printf '%s|%s|%s|%s|%s|%s\n' "${AIDEVOPS_HEADLESS:-}" "${OPENCODE_PID:-}" \
			"${AIDEVOPS_SESSION_ORIGIN:-}" "${AIDEVOPS_AGENTS_DIR:-}" "${GITHUB_ACTIONS:-}" "${OPENAI_API_KEY:-}"
	else
		printf '%s\n' "$*"
	fi
	;;
esac
EOF
chmod +x "$v2_real_dir/opencode2"
(
	source_extracted
	export HOME="$v2_home"
	_setup_opencode_binary_is_ephemeral() { return 1; }
	AIDEVOPS_OPENCODE_PROFILE=v2 _setup_ensure_opencode_stable_shim "$v2_real_dir/opencode2"
) >"$SANDBOX/out14" 2>&1
assert_eq "V2 isolation shim path" "$v2_shim" "$(tail -1 "$SANDBOX/out14")"
v2_root="$v2_home/.aidevops/runtimes/opencode-v2"
assert_eq "V2 shim exports isolated roots and unified OAuth pool" \
	"v2|$v2_root/config|$v2_root/data|$v2_root/cache|$v2_root/state|$v2_root/tmp|$v2_root/config/opencode/opencode.json|$v2_home/.aidevops/oauth-pool.json" \
	"$(HOME="$v2_home" "$v2_shim" env-check)"
custom_v2_root="$v2_home/custom-v2-root"
assert_eq "V2 shim honors a custom isolation root" \
	"v2|$custom_v2_root/config|$custom_v2_root/data|$custom_v2_root/cache|$custom_v2_root/state|$custom_v2_root/tmp|$custom_v2_root/config/opencode/opencode.json|$custom_v2_root/auth/oauth-pool.json" \
	"$(HOME="$v2_home" AIDEVOPS_OPENCODE_V2_ROOT="$custom_v2_root" "$v2_shim" env-check)"
assert_eq "V2 tool shells use caller's default gh config, not isolated OpenCode config" \
	"$v2_root/config|$v2_home/.config/gh" \
	"$(env -u GH_CONFIG_DIR -u XDG_CONFIG_HOME HOME="$v2_home" "$v2_shim" auth-env)"
assert_eq "V2 shared service preserves caller's XDG gh config" \
	"$v2_root/config|$v2_home/caller-config/gh" \
	"$(env -u GH_CONFIG_DIR HOME="$v2_home" XDG_CONFIG_HOME="$v2_home/caller-config" "$v2_shim" serve auth-env)"
assert_eq "V2 shared service honors explicit GH_CONFIG_DIR" \
	"$v2_root/config|$v2_home/custom-gh" \
	"$(HOME="$v2_home" XDG_CONFIG_HOME="$v2_home/caller-config" GH_CONFIG_DIR="$v2_home/custom-gh" "$v2_shim" service auth-env)"
assert_eq "V2 shim exports GOPASS_HOMEDIR and caller XDG defaults for default XDG" \
	"$v2_home|$v2_home/.config|$v2_home/.local/share" \
	"$(env -u GOPASS_HOMEDIR -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u AIDEVOPS_CALLER_XDG_CONFIG_HOME -u AIDEVOPS_CALLER_XDG_DATA_HOME HOME="$v2_home" "$v2_shim" gopass-env)"
assert_eq "V2 shim preserves custom caller XDG without forcing GOPASS_HOMEDIR to HOME" \
	"|$v2_home/custom-cfg|$v2_home/custom-data" \
	"$(env -u GOPASS_HOMEDIR -u AIDEVOPS_CALLER_XDG_CONFIG_HOME -u AIDEVOPS_CALLER_XDG_DATA_HOME HOME="$v2_home" XDG_CONFIG_HOME="$v2_home/custom-cfg" XDG_DATA_HOME="$v2_home/custom-data" "$v2_shim" serve gopass-env)"
assert_eq "V2 shim preserves explicit GOPASS_HOMEDIR" \
	"$v2_home/custom-gopass|$v2_home/.config|$v2_home/.local/share" \
	"$(env -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u AIDEVOPS_CALLER_XDG_CONFIG_HOME -u AIDEVOPS_CALLER_XDG_DATA_HOME HOME="$v2_home" GOPASS_HOMEDIR="$v2_home/custom-gopass" "$v2_shim" service gopass-env)"
assert_eq "V2 shim does not export host gopass env under OPENCODE_PURE=1" \
	"||" \
	"$(env -u GOPASS_HOMEDIR -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u AIDEVOPS_CALLER_XDG_CONFIG_HOME -u AIDEVOPS_CALLER_XDG_DATA_HOME HOME="$v2_home" OPENCODE_PURE=1 "$v2_shim" run --standalone gopass-env)"
v2_pnpm_want="$v2_home/.local/share/pnpm"
[[ "$(uname -s)" == "Darwin" ]] && v2_pnpm_want="$v2_home/Library/pnpm"
v2_pnpm_clean=(-u PNPM_HOME -u npm_config_store_dir -u XDG_DATA_HOME -u AIDEVOPS_CALLER_XDG_DATA_HOME -u OPENCODE_PURE -u AIDEVOPS_SANDBOXED -u AIDEVOPS_PRIVATE_WORKLOAD)
assert_eq "V2 shim exports shared pnpm store from caller data home (GH#43202)" \
	"$v2_pnpm_want|$v2_pnpm_want/store" \
	"$(env "${v2_pnpm_clean[@]}" HOME="$v2_home" "$v2_shim" pnpm-env)"
assert_eq "V2 shim preserves explicit pnpm store vars" \
	"/x|/y" \
	"$(env "${v2_pnpm_clean[@]}" HOME="$v2_home" PNPM_HOME=/x npm_config_store_dir=/y "$v2_shim" pnpm-env)"
assert_eq "V2 shim does not export pnpm store under pure/sandboxed/private launches" \
	"unset|unset;unset|unset;unset|unset;" \
	"$(for v2_pv in OPENCODE_PURE=1 AIDEVOPS_SANDBOXED=true AIDEVOPS_PRIVATE_WORKLOAD=1; do printf '%s;' "$(env "${v2_pnpm_clean[@]}" HOME="$v2_home" "$v2_pv" "$v2_shim" pnpm-env)"; done)"
assert_eq "V2 serve gets isolated default port" "serve --port 4097 --hostname 127.0.0.1" \
	"$(HOME="$v2_home" "$v2_shim" serve --hostname 127.0.0.1)"
assert_eq "V2 serve preserves explicit port" "serve --port 4999" "$(HOME="$v2_home" "$v2_shim" serve --port 4999)"
assert_eq "V2 serve supports configured default port" "serve --port 4555" \
	"$(HOME="$v2_home" AIDEVOPS_OPENCODE_V2_PORT=4555 "$v2_shim" serve)"
assert_eq "V2 serve after a boolean global option gets the isolated port" \
	"--print-logs serve --port 4097" "$(HOME="$v2_home" "$v2_shim" --print-logs serve)"
assert_eq "V2 serve after a valued global option gets the isolated port" \
	"--log-level DEBUG serve --port 4097" "$(HOME="$v2_home" "$v2_shim" --log-level DEBUG serve)"
assert_eq "V2 leading global option preserves an explicit port" \
	"--print-logs serve --port 4999" "$(HOME="$v2_home" "$v2_shim" --print-logs serve --port 4999)"
assert_eq "V2 does not treat a run message as the serve subcommand" \
	"run serve" "$(HOME="$v2_home" "$v2_shim" run serve)"
v2_caller_env=(AIDEVOPS_HEADLESS=1 OPENCODE_PID=4242 AIDEVOPS_SESSION_ORIGIN=worker
	AIDEVOPS_AGENTS_DIR=/stale/bundle GITHUB_ACTIONS=true OPENAI_API_KEY=placeholder-key)
assert_eq "V2 shared-service commands drop caller session and headless env" "||||true|placeholder-key" \
	"$(env "${v2_caller_env[@]}" HOME="$v2_home" "$v2_shim" service session-env)"
assert_eq "V2 standalone commands keep the caller env" \
	"1|4242|worker|/stale/bundle|true|placeholder-key" \
	"$(env "${v2_caller_env[@]}" HOME="$v2_home" "$v2_shim" run --standalone session-env)"
v2_marker_root="$v2_home/.aidevops/.agent-workspace/work/opencode-tabby-recovery"
v2_marker_dir="$v2_marker_root/ses_abcdef123456"
v2_project_dir="$v2_home/project"
v2_resolver_dir="$v2_home/.aidevops/agents/plugins/opencode-aidevops"
mkdir -p "$v2_marker_dir" "$v2_project_dir" "$v2_resolver_dir"
v2_project_dir=$(cd "$v2_project_dir" && pwd -P)
printf 'process.stdout.write(%s + "\\t/data\\tses_abcdef123456\\n");\n' "\"$v2_project_dir\"" \
	>"$v2_resolver_dir/session-recovery-marker.mjs"
assert_eq "V2 TUI resumes the marked session from its project directory" \
	"session=ses_abcdef123456 pwd=$v2_project_dir" \
	"$(cd "$v2_marker_dir" && HOME="$v2_home" "$v2_shim" 2>/dev/null)"
printf 'process.exitCode = 1;\n' >"$v2_resolver_dir/session-recovery-marker.mjs"
assert_eq "V2 TUI falls back to HOME for an unresolvable recovery marker" "pwd=$v2_home" \
	"$(cd "$v2_marker_dir" && HOME="$v2_home" "$v2_shim" 2>/dev/null)"
assert_eq "V2 TUI outside a recovery marker keeps its directory" "pwd=$v2_project_dir" \
	"$(cd "$v2_project_dir" && HOME="$v2_home" "$v2_shim" 2>/dev/null)"
for isolated_dir in config data cache state tmp; do
	if [[ -d "$v2_root/$isolated_dir" ]]; then
		assert_eq "V2 shim creates isolated $isolated_dir directory" "present" "present"
	else
		assert_eq "V2 shim creates isolated $isolated_dir directory" "present" "absent"
	fi
done
if [[ -d "$custom_v2_root/auth" ]]; then
	assert_eq "V2 shim creates isolated auth directory for custom root" "present" "present"
else
	assert_eq "V2 shim creates isolated auth directory for custom root" "present" "absent"
fi

echo "Test 15: dual-runtime setup preserves V1 and fail-opens the V2 preview"
(
	source_extracted
	setup_opencode_cli() {
		printf '%s:%s\n' "${AIDEVOPS_OPENCODE_PROFILE:-v1}" "${AIDEVOPS_OPENCODE_PRESERVE_PRIMARY_RECEIPT:-0}"
		[[ "${AIDEVOPS_OPENCODE_PROFILE:-v1}" != "v2" ]]
	}
	AIDEVOPS_OPENCODE_PROFILE=v1 setup_opencode_runtimes
) >"$SANDBOX/out15" 2>&1
assert_eq "default setup installs V1 then isolated V2" $'v1:0\nv2:1' "$(grep -E '^v[12]:' "$SANDBOX/out15")"
if grep -Fq 'V1 remains available' "$SANDBOX/out15"; then
	assert_eq "V2 setup failure is explicitly non-disruptive" "warned" "warned"
else
	assert_eq "V2 setup failure is explicitly non-disruptive" "warned" "missing"
fi
(
	source_extracted
	setup_opencode_cli() { printf '%s\n' "${AIDEVOPS_OPENCODE_PROFILE:-v1}"; }
	AIDEVOPS_OPENCODE_PROFILE=v1 AIDEVOPS_INSTALL_OPENCODE2_PREVIEW=0 setup_opencode_runtimes
) >"$SANDBOX/out15b" 2>&1
assert_eq "preview opt-out leaves V1 setup enabled" "v1" "$(grep -E '^v[12]$' "$SANDBOX/out15b")"
(
	source_extracted
	setup_opencode_cli() {
		printf '%s:%s\n' "${AIDEVOPS_OPENCODE_PROFILE:-v1}" "${AIDEVOPS_OPENCODE_PRESERVE_PRIMARY_RECEIPT:-0}"
	}
	AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_runtimes
) >"$SANDBOX/out15c" 2>&1
assert_eq "V2-primary setup keeps V1 as rollback" $'v1:1\nv2:0' "$(grep -E '^v[12]:' "$SANDBOX/out15c")"

echo "Test 16: V2 setup installs under its isolated runtime root"
v2_install_home="$SANDBOX/v2-install-home"
v2_install_bin="$SANDBOX/v2-install-bin"
v2_install_root="$v2_install_home/.aidevops/runtimes/opencode-v2/runtime"
mkdir -p "$v2_install_home" "$v2_install_bin"
cat >"$v2_install_bin/npm" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == view ]]; then printf '2.6.1\n'; exit 0; fi
printf '%s\n' "$*" >"$HOME/npm-install-args"
prefix=""
while [[ $# -gt 0 ]]; do
	if [[ "$1" == "--prefix" ]]; then
		prefix="$2"
		shift 2
		continue
	fi
	shift
done
mkdir -p "$prefix/node_modules/.bin"
cat >"$prefix/node_modules/.bin/opencode2" <<'SHIM'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && printf 'opencode v2.0.3\n'
[[ "${1:-}" == "--help" ]] && printf 'OpenCode command line interface\nrun  Run OpenCode with a message\n'
exit 0
SHIM
chmod +x "$prefix/node_modules/.bin/opencode2"
EOF
chmod +x "$v2_install_bin/npm"
(
	source_extracted
	export HOME="$v2_install_home"
	export PATH="$v2_install_bin:/usr/bin:/bin"
	AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_cli
	printf 'resolved=%s\n' "$(<"$HOME/.aidevops/.opencode-v2-bin-resolved")"
) >"$SANDBOX/out16" 2>&1
v2_latest_version=2.6.1
assert_eq "V2 isolated install records the stable shim" \
	"resolved=$v2_install_home/.local/bin/opencode2" "$(tail -1 "$SANDBOX/out16")"
assert_eq "V2 install resolves stable latest to an exact V2 package under the private prefix" \
	"install --no-audit --no-fund --prefix $v2_install_root @opencode/cli@${v2_latest_version}" \
	"$(<"$v2_install_home/npm-install-args")"
v2_install_exec=$(grep '^exec "' "$v2_install_home/.local/bin/opencode2")
# The shim keeps the logical path by design (see _setup_ensure_opencode_stable_shim);
# on macOS mktemp returns /var/..., whose physical form is /private/var/...
assert_eq "V2 stable shim targets the private package binary" \
	"exec \"$v2_install_root/node_modules/.bin/opencode2\" \"\$@\"" "$v2_install_exec"

echo "Test 17: stale isolated V2 runtime upgrades to stable with DB backup and service stop/start"
v2_up_home="$SANDBOX/v2-upgrade-home"
v2_up_bin="$SANDBOX/v2-upgrade-bin"
v2_up_root="$v2_up_home/.aidevops/runtimes/opencode-v2/runtime"
v2_up_state="$v2_up_home/.aidevops/runtimes/opencode-v2/state/opencode"
v2_up_data="$v2_up_home/.aidevops/runtimes/opencode-v2/data/opencode"
mkdir -p "$v2_up_home/.local/bin" "$v2_up_bin" "$v2_up_root/node_modules/.bin" "$v2_up_state" "$v2_up_data"
printf '2.0.3\n' >"$v2_up_root/version"
cat >"$v2_up_root/node_modules/.bin/opencode2" <<'SHIM'
#!/usr/bin/env bash
if [[ "${1:-}" == "service" ]]; then
	printf '%s\n' "$*" >>"$HOME/service-calls"
	exit 0
fi
if [[ "${1:-}" == "--version" ]]; then
	printf 'opencode v%s\n' "$(<"${0%/*}/../../version")"
	exit 0
fi
[[ "${1:-}" == "--help" ]] && printf 'OpenCode command line interface\nrun  Run OpenCode with a message\n'
exit 0
SHIM
chmod +x "$v2_up_root/node_modules/.bin/opencode2"
cat >"$v2_up_home/.local/bin/opencode2" <<EOF
#!/usr/bin/env bash
# aidevops-opencode-shim
exec "$v2_up_root/node_modules/.bin/opencode2" "\$@"
EOF
chmod +x "$v2_up_home/.local/bin/opencode2"
# Create a real SQLite DB if sqlite3 is available, else a non-empty placeholder with a stub sqlite3.
if command -v sqlite3 >/dev/null 2>&1; then
	sqlite3 "$v2_up_data/opencode.db" "CREATE TABLE t(id INTEGER); INSERT INTO t VALUES(1);"
else
	printf 'sqlite-placeholder\n' >"$v2_up_data/opencode.db"
	cat >"$v2_up_bin/sqlite3" <<'EOF'
#!/usr/bin/env bash
if [[ "${2:-}" =~ \.backup\ \'([^\']+)\' ]]; then
	cp "$1" "${BASH_REMATCH[1]}"
	exit 0
fi
exit 1
EOF
	chmod +x "$v2_up_bin/sqlite3"
fi
# Stub lsof: no connected clients and no non-service DB holders.
cat >"$v2_up_bin/lsof" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$v2_up_bin/lsof"
# Keep the running package and the candidate independently executable.
cat >"$v2_up_bin/npm" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == view ]]; then printf '%s\n' "${REGISTRY_VERSION:-2.6.1}"; exit 0; fi
printf '%s\n' "$*" >>"$HOME/npm-upgrade-calls"
prefix="$5"
mkdir -p "$prefix/node_modules/.bin"
cp "$HOME/.aidevops/runtimes/opencode-v2/runtime/node_modules/.bin/opencode2" "$prefix/node_modules/.bin/opencode2"
for arg in "$@"; do
	if [[ "$arg" == @opencode/cli@* ]]; then
		printf '%s\n' "${arg#@opencode/cli@}" >"$prefix/version"
	fi
done
exit 0
EOF
chmod +x "$v2_up_bin/npm"
# Start a dummy idle sleep process to represent the running V2 background service.
sleep 30 &
v2_dummy_svc_pid=$!
printf '{"pid":%s,"url":"http://127.0.0.1:49991"}\n' "$v2_dummy_svc_pid" >"$v2_up_state/service.json"
mkdir -p "$v2_up_home/activity"
v2_test17_now=$(date +%s)
printf '{"pid":%s,"busy_sessions":0,"background_jobs":0,"last_activity_epoch":%s,"updated_epoch":%s}\n' \
	"$v2_dummy_svc_pid" "$((v2_test17_now - 600))" "$v2_test17_now" >"$v2_up_home/activity/${v2_dummy_svc_pid}-svc.json"
(
	source_extracted
	export HOME="$v2_up_home"
	jq_dir=$(dirname "$(command -v jq 2>/dev/null || printf '/usr/bin/true')")
	sqlite_dir=$(dirname "$(command -v sqlite3 2>/dev/null || printf '/usr/bin/true')")
	PATH="$v2_up_home/.local/bin:$v2_up_bin:$jq_dir:$sqlite_dir:/usr/bin:/bin"
	export PATH
	export OPENCODE_DB_ACTIVITY_DIR="$v2_up_home/activity"
	export OPENCODE_V2_UPGRADE_LSOF_CMD="$v2_up_bin/lsof"
	export OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD=/usr/bin/true
	AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_cli
) >"$SANDBOX/out17" 2>&1
kill "$v2_dummy_svc_pid" 2>/dev/null || true
wait "$v2_dummy_svc_pid" 2>/dev/null || true
assert_eq "stale V2 runtime stages exact npm release outside live installation" \
	"install --no-audit --no-fund --prefix $v2_up_root.stage @opencode/cli@${v2_latest_version}" \
	"$(sed -E 's|/[.]stage-[^/]+/prefix |/runtime.stage |' "$v2_up_home/npm-upgrade-calls")"
assert_eq "stale V2 upgrade stops then restarts running service" \
	$'service stop\nservice start' "$(<"$v2_up_home/service-calls")"
v2_backup_count=$(find "$v2_up_data/backups" -name "opencode.db.pre-2.0.3-to-${v2_latest_version}-*.bak" -size +0c 2>/dev/null | wc -l | tr -d ' ')
assert_eq "minor-version V2 upgrade creates non-empty sqlite backup" "1" "$v2_backup_count"
assert_eq "V2 binary reports stable release after upgrade" "$v2_latest_version" "$(<"$v2_up_root/version")"
assert_eq "V2 prior runtime retained" "2.0.3" "$(<"$v2_up_root.previous/version")"

# Already at latest -> no reinstall.
rm -f "$v2_up_home/npm-upgrade-calls" "$v2_up_home/service-calls"
(
	source_extracted
	export HOME="$v2_up_home"
	export PATH="$v2_up_home/.local/bin:$v2_up_bin:/usr/bin:/bin"
	export OPENCODE_V2_UPGRADE_LSOF_CMD="$v2_up_bin/lsof"
	AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_cli
) >"$SANDBOX/out17b" 2>&1
assert_eq "current V2 runtime triggers no npm install" "absent" "$([[ -f "$v2_up_home/npm-upgrade-calls" ]] && printf 'present' || printf 'absent')"

# Newer than latest -> no downgrade/reinstall.
printf '2.99.0\n' >"$v2_up_root/version"
(
	source_extracted
	export HOME="$v2_up_home"
	export PATH="$v2_up_home/.local/bin:$v2_up_bin:/usr/bin:/bin"
	export OPENCODE_V2_UPGRADE_LSOF_CMD="$v2_up_bin/lsof"
	AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_cli
) >"$SANDBOX/out17c" 2>&1
assert_eq "newer V2 runtime triggers no downgrade" "absent" "$([[ -f "$v2_up_home/npm-upgrade-calls" ]] && printf 'present' || printf 'absent')"

echo "Test 18: V2 runtime upgrade defers when DB holder, busy session, or connected client is active"
printf '2.0.3\n' >"$v2_up_root/version"
# Case 18a: live non-service DB holder defers upgrade.
cat >"$v2_up_bin/lsof-holder" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-t" ]]; then
	printf '987654\n'
	exit 0
fi
exit 1
EOF
chmod +x "$v2_up_bin/lsof-holder"
rm -f "$v2_up_home/npm-upgrade-calls" "$v2_up_home/service-calls" "$v2_up_state/service.json"
(
	source_extracted
	export HOME="$v2_up_home"
	export PATH="$v2_up_home/.local/bin:$v2_up_bin:/usr/bin:/bin"
	export OPENCODE_V2_UPGRADE_LSOF_CMD="$v2_up_bin/lsof-holder"
	AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_cli
) >"$SANDBOX/out18a" 2>&1
assert_eq "external DB holder leaves live runtime untouched" "2.0.3" "$(<"$v2_up_root/version")"
assert_eq "candidate ready for next scheduled retry" "$v2_latest_version" "$(<"$v2_up_root.next/version")"
rm -f "$v2_up_home/npm-upgrade-calls"
assert_eq "external DB holder logs deferral warning" "1" "$(grep -c 'non-service holder' "$SANDBOX/out18a" || true)"

# Case 18b: connected client on V2 service port defers upgrade without stopping service.
rm -f "$v2_up_state/upgrade-deferral.json" "$v2_up_home/activity"/*.json
sleep 30 &
v2_busy_svc_pid=$!
printf '{"pid":%s,"url":"http://127.0.0.1:49992"}\n' "$v2_busy_svc_pid" >"$v2_up_state/service.json"
printf '{"pid":%s,"busy_sessions":0,"background_jobs":0,"last_activity_epoch":1699990000,"updated_epoch":1699999900}\n' \
	"$v2_busy_svc_pid" >"$v2_up_home/activity/${v2_busy_svc_pid}-svc.json"
cat >"$v2_up_bin/lsof-client" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-nP" ]]; then
	printf 'p55555\n'
	exit 0
fi
exit 1
EOF
chmod +x "$v2_up_bin/lsof-client"
(
	source_extracted
	export HOME="$v2_up_home"
	jq_dir=$(dirname "$(command -v jq 2>/dev/null || printf '/usr/bin/true')")
	PATH="$v2_up_home/.local/bin:$v2_up_bin:$jq_dir:/usr/bin:/bin"
	export PATH
	export OPENCODE_DB_ACTIVITY_DIR="$v2_up_home/activity"
	export OPENCODE_V2_UPGRADE_LSOF_CMD="$v2_up_bin/lsof-client"
	export AIDEVOPS_OPENCODE_V2_UPGRADE_IDLE_GRACE_SECONDS=86400
	export OPENCODE_V2_UPGRADE_NOW_EPOCH=1700000000
	AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_cli
) >"$SANDBOX/out18b" 2>&1
kill "$v2_busy_svc_pid" 2>/dev/null || true
wait "$v2_busy_svc_pid" 2>/dev/null || true
assert_eq "connected client defers V2 upgrade without npm install" "absent" "$([[ -f "$v2_up_home/npm-upgrade-calls" ]] && printf 'present' || printf 'absent')"
assert_eq "connected client does not stop V2 service" "absent" "$([[ -f "$v2_up_home/service-calls" ]] && printf 'present' || printf 'absent')"
assert_eq "connected client logs deferral warning" "1" "$(grep -c 'connected client' "$SANDBOX/out18b" || true)"

# Case 18c: deferral state is persisted and surfaced by summary helper (GH#43199).
assert_eq "connected client deferral persists state file" "present" "$([[ -f "$v2_up_state/upgrade-deferral.json" ]] && printf 'present' || printf 'absent')"
assert_eq "persisted deferral records count 1 and reason" "1 connected_clients" "$(jq -r '[.deferral_count, .reason] | join(" ")' "$v2_up_state/upgrade-deferral.json" 2>/dev/null || true)"
v2_defer_summary=$(
	# shellcheck source=../opencode-v2-runtime-upgrade-lib.sh
	source "$REPO_ROOT/.agents/scripts/opencode-v2-runtime-upgrade-lib.sh"
	HOME="$v2_up_home" OPENCODE_V2_UPGRADE_NOW_EPOCH=1700090000 opencode_v2_upgrade_deferral_summary "$v2_up_home/.aidevops/runtimes/opencode-v2/state"
)
assert_eq "deferral summary surfaces pending upgrade and force command" "1" "$(grep -c "AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1 aidevops update" <<<"$v2_defer_summary" || true)"

# Case 18d: post-grace connected client still fails closed when /api/session/active reports busy, and emits V2 TUI toast.
cat >"$v2_up_bin/probe-busy" <<'EOF'
#!/usr/bin/env bash
printf 'ses_active_1\n'
exit 0
EOF
cat >"$v2_up_bin/probe-fail" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
cat >"$v2_up_bin/probe-idle" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$v2_up_bin/probe-busy" "$v2_up_bin/probe-fail" "$v2_up_bin/probe-idle"
sleep 30 &
v2_busy_svc_pid=$!
printf '{"pid":%s,"url":"http://127.0.0.1:49992"}\n' "$v2_busy_svc_pid" >"$v2_up_state/service.json"
rm -f "$v2_up_home/activity"/*.json
printf '{"pid":%s,"busy_sessions":0,"background_jobs":0,"last_activity_epoch":1700080000,"updated_epoch":1700089900}\n' \
	"$v2_busy_svc_pid" >"$v2_up_home/activity/${v2_busy_svc_pid}-svc.json"
(
	source_extracted
	export HOME="$v2_up_home"
	jq_dir=$(dirname "$(command -v jq 2>/dev/null || printf '/usr/bin/true')")
	PATH="$v2_up_home/.local/bin:$v2_up_bin:$jq_dir:/usr/bin:/bin"
	export PATH
	export OPENCODE_DB_ACTIVITY_DIR="$v2_up_home/activity"
	export OPENCODE_V2_UPGRADE_LSOF_CMD="$v2_up_bin/lsof-client"
	export OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$v2_up_bin/probe-busy"
	export OPENCODE_V2_UPGRADE_NOW_EPOCH=1700090000
	export AIDEVOPS_V2_TOAST_DIR="$v2_up_home/v2-toasts"
	AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_cli
) >"$SANDBOX/out18d" 2>&1
assert_eq "post-grace busy API session still defers upgrade" "absent" "$([[ -f "$v2_up_home/npm-upgrade-calls" ]] && printf 'present' || printf 'absent')"
assert_eq "post-grace busy deferral increments count and records unverified reason" "2 connected_clients_unverified_idle" "$(jq -r '[.deferral_count, .reason] | join(" ")' "$v2_up_state/upgrade-deferral.json" 2>/dev/null || true)"
assert_eq "repeated deferral emits V2 TUI toast entry" "1" "$(grep -c 'OpenCode V2 upgrade pending' "$v2_up_home/v2-toasts/toasts.jsonl" 2>/dev/null || true)"

# Case 18e: post-grace probe failure and grace=0 opt-out both keep deferring (fail closed).
(
	source_extracted
	export HOME="$v2_up_home"
	jq_dir=$(dirname "$(command -v jq 2>/dev/null || printf '/usr/bin/true')")
	PATH="$v2_up_home/.local/bin:$v2_up_bin:$jq_dir:/usr/bin:/bin"
	export PATH
	export OPENCODE_DB_ACTIVITY_DIR="$v2_up_home/activity"
	export OPENCODE_V2_UPGRADE_LSOF_CMD="$v2_up_bin/lsof-client"
	export OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$v2_up_bin/probe-fail"
	export OPENCODE_V2_UPGRADE_NOW_EPOCH=1700090100
	export AIDEVOPS_V2_TOAST_DIR="$v2_up_home/v2-toasts"
	AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_cli
) >"$SANDBOX/out18e1" 2>&1
assert_eq "post-grace probe failure fails closed" "absent" "$([[ -f "$v2_up_home/npm-upgrade-calls" ]] && printf 'present' || printf 'absent')"
assert_eq "toast throttle prevents duplicate toasts inside 24h window" "1" "$(wc -l <"$v2_up_home/v2-toasts/toasts.jsonl" | tr -d ' ')"

(
	source_extracted
	export HOME="$v2_up_home"
	jq_dir=$(dirname "$(command -v jq 2>/dev/null || printf '/usr/bin/true')")
	PATH="$v2_up_home/.local/bin:$v2_up_bin:$jq_dir:/usr/bin:/bin"
	export PATH
	export OPENCODE_DB_ACTIVITY_DIR="$v2_up_home/activity"
	export OPENCODE_V2_UPGRADE_LSOF_CMD="$v2_up_bin/lsof-client"
	export OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$v2_up_bin/probe-idle"
	export OPENCODE_V2_UPGRADE_NOW_EPOCH=1700090200
	export AIDEVOPS_OPENCODE_V2_UPGRADE_IDLE_GRACE_SECONDS=0
	AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_cli
) >"$SANDBOX/out18e2" 2>&1
assert_eq "idle grace=0 opt-out keeps deferring even when probe is idle" "absent" "$([[ -f "$v2_up_home/npm-upgrade-calls" ]] && printf 'present' || printf 'absent')"

# Case 18f: post-grace idle connected client with quiet heartbeat and empty /api/session/active upgrades and clears state.
mkdir -p "$v2_up_home/activity"
printf '{"pid":%s,"busy_sessions":0,"last_activity_epoch":1700080000,"updated_epoch":1700089900}\n' \
	"$v2_busy_svc_pid" >"$v2_up_home/activity/${v2_busy_svc_pid}-svc.json"
(
	source_extracted
	export HOME="$v2_up_home"
	jq_dir=$(dirname "$(command -v jq 2>/dev/null || printf '/usr/bin/true')")
	sqlite_dir=$(dirname "$(command -v sqlite3 2>/dev/null || printf '/usr/bin/true')")
	PATH="$v2_up_home/.local/bin:$v2_up_bin:$jq_dir:$sqlite_dir:/usr/bin:/bin"
	export PATH
	export OPENCODE_V2_UPGRADE_LSOF_CMD="$v2_up_bin/lsof-client"
	export OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$v2_up_bin/probe-idle"
	export OPENCODE_DB_ACTIVITY_DIR="$v2_up_home/activity"
	export OPENCODE_V2_UPGRADE_NOW_EPOCH=1700090300
	AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_cli
) >"$SANDBOX/out18f" 2>&1
kill "$v2_busy_svc_pid" 2>/dev/null || true
wait "$v2_busy_svc_pid" 2>/dev/null || true
assert_eq "idle client reuses staged package without a second npm install" "absent" "$([[ -f "$v2_up_home/npm-upgrade-calls" ]] && printf 'present' || printf 'absent')"
assert_eq "idle client activates the staged version" "$v2_latest_version" "$(<"$v2_up_root/version")"
assert_eq "post-grace idle client stops then restarts V2 service" \
	$'service stop\nservice start' "$(<"$v2_up_home/service-calls")"
assert_eq "successful upgrade clears persisted deferral state" "absent" "$([[ -f "$v2_up_state/upgrade-deferral.json" ]] && printf 'present' || printf 'absent')"

echo "Test 19: V2 shim preserves Buzz remote-interface env for acp while scrubbing TUI"
v2_acp_shim_home="$SANDBOX/v2-acp-shim-home"
v2_acp_real_bin="$v2_acp_shim_home/real-opencode2"
mkdir -p "$v2_acp_shim_home/.local/bin"
cat >"$v2_acp_real_bin" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == acp ]]; then
	[[ "${AIDEVOPS_OPENCODE_ISOLATED_DB:-}" == 1 && "$XDG_DATA_HOME" == "$HOME/.aidevops/runtimes/opencode-v2/data" ]] || exit 1
	[[ -z "${OPENCODE_CONFIG:-}${OPENCODE_CONFIG_DIR:-}" ]] || exit 1
fi
printf 'REMOTE=%s OVERLAY=%s ORIGIN=%s WORKER=%s\n' \
	"${AIDEVOPS_REMOTE_INTERFACE:-}" "${AIDEVOPS_TEAM_INTERFACE_OVERLAY:-}" \
	"${AIDEVOPS_SESSION_ORIGIN:-}" "${AIDEVOPS_WORKER_ID:-}"
EOF
chmod +x "$v2_acp_real_bin"
(
	source_extracted
	export HOME="$v2_acp_shim_home"
	_setup_write_opencode_v2_shim "$v2_acp_shim_home/.local/bin/opencode2" "$v2_acp_real_bin" ""
)
chmod +x "$v2_acp_shim_home/.local/bin/opencode2"
v2_acp_out=$(HOME="$v2_acp_shim_home" AIDEVOPS_REMOTE_INTERFACE=1 \
	AIDEVOPS_TEAM_INTERFACE_OVERLAY="/tmp/buzz-overlay.json" \
	AIDEVOPS_SESSION_ORIGIN=interactive AIDEVOPS_WORKER_ID=stale-worker \
	"$v2_acp_shim_home/.local/bin/opencode2" acp)
assert_eq "V2 shim preserves Buzz remote-interface context on acp and drops worker id" \
	"REMOTE=1 OVERLAY=/tmp/buzz-overlay.json ORIGIN=interactive WORKER=" "$v2_acp_out"
v2_tui_out=$(HOME="$v2_acp_shim_home" AIDEVOPS_REMOTE_INTERFACE=1 \
	AIDEVOPS_TEAM_INTERFACE_OVERLAY="/tmp/buzz-overlay.json" \
	AIDEVOPS_SESSION_ORIGIN=interactive AIDEVOPS_WORKER_ID=stale-worker \
	"$v2_acp_shim_home/.local/bin/opencode2")
assert_eq "V2 shim still scrubs remote-interface context on normal TUI launch" \
	"REMOTE= OVERLAY= ORIGIN= WORKER=" "$v2_tui_out"

# GH#43391: V2 opencode2 shim must never target the retired-V1 opencode shim
# (which execs opencode2 -> infinite loop / process exhaustion), and runtime
# recursion guards must fail fast on both exec and Tabby-recovery loops while
# allowing legitimate nested opencode2 calls.
echo "GH#43391: retired-V1 shim cycle prevention and V2 runtime recursion guard"
(
	source_extracted
	loop_home="$SANDBOX/gh43391-home"
	loop_runtime="$loop_home/.aidevops/runtimes/opencode-v2/runtime/node_modules/.bin"
	mkdir -p "$loop_home/.local/bin" "$loop_runtime"
	cat >"$loop_runtime/opencode2" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
--version) printf 'opencode v2.6.6\n' ;;
--help) printf 'OpenCode command line interface\nrun  Run OpenCode with a message\n' ;;
nested-check) "$HOME/.local/bin/opencode2" --version ;;
esac
exit 0
EOF
	chmod +x "$loop_runtime/opencode2"
	export HOME="$loop_home"
	export AIDEVOPS_OPENCODE_PROFILE=v2
	export AIDEVOPS_OPENCODE_V2_ROOT="$loop_home/.aidevops/runtimes/opencode-v2"
	_setup_opencode_binary_is_ephemeral() { return 1; }
	# Build valid V2 shim and retired-V1 shim (~/.local/bin/opencode -> ~/.local/bin/opencode2).
	_setup_ensure_opencode_stable_shim "$loop_runtime/opencode2" >/dev/null
	_setup_write_opencode_v1_retired_shim "$loop_home/.local/bin/opencode" "$loop_home/.local/bin/opencode2"
	chmod +x "$loop_home/.local/bin/opencode"
	# Cycle guard must reject retired-V1 shim as a target for opencode2.
	if _setup_opencode_target_is_safe "$loop_home/.local/bin/opencode" "$loop_home/.local/bin/opencode2"; then
		printf 'safe-check=accepted-cycle\n'
	else
		printf 'safe-check=rejected-cycle\n'
	fi
	# Calling _setup_ensure_opencode_stable_shim with the retired-V1 shim must
	# unwrap to the real runtime binary rather than creating opencode2 -> opencode.
	_setup_ensure_opencode_stable_shim "$loop_home/.local/bin/opencode" >/dev/null
	printf 'v2-target=%s\n' "$(_setup_opencode_managed_shim_target "$loop_home/.local/bin/opencode2")"
	printf 'normal-ver=%s\n' "$("$loop_home/.local/bin/opencode2" --version)"
	printf 'tabby-ver=%s\n' "$(AIDEVOPS_TABBY_V2_RECOVERY=1 "$loop_home/.local/bin/opencode2" --version)"
	printf 'nested-ver=%s\n' "$("$loop_home/.local/bin/opencode2" nested-check)"
	# Even if a shim is artificially forced to target the retired-V1 shim, runtime
	# recursion guards must fail fast (exit 126) on both exec and Tabby branches.
	_setup_write_opencode_v2_shim "$loop_home/.local/bin/opencode2" "$loop_home/.local/bin/opencode" ""
	chmod +x "$loop_home/.local/bin/opencode2"
	rc_exec=0
	"$loop_home/.local/bin/opencode2" --version >/dev/null 2>&1 || rc_exec=$?
	rc_tabby=0
	AIDEVOPS_TABBY_V2_RECOVERY=1 "$loop_home/.local/bin/opencode2" --version >/dev/null 2>&1 || rc_tabby=$?
	printf 'exec-loop-rc=%s\n' "$rc_exec"
	printf 'tabby-loop-rc=%s\n' "$rc_tabby"
	# Self-heal: re-running _setup_ensure_opencode_stable_shim against the broken
	# cycle must recover via _setup_find_valid_opencode_binary to the runtime binary.
	_setup_ensure_opencode_stable_shim "$loop_home/.local/bin/opencode" >/dev/null
	printf 'healed-target=%s\n' "$(_setup_opencode_managed_shim_target "$loop_home/.local/bin/opencode2")"
) >"$SANDBOX/gh43391-results"
assert_eq "GH#43391: target_is_safe rejects retired-V1 -> opencode2 cycle" \
	"safe-check=rejected-cycle" "$(grep '^safe-check=' "$SANDBOX/gh43391-results")"
assert_eq "GH#43391: opencode2 shim keeps runtime binary target when given retired-V1 shim" \
	"v2-target=$SANDBOX/gh43391-home/.aidevops/runtimes/opencode-v2/runtime/node_modules/.bin/opencode2" \
	"$(grep '^v2-target=' "$SANDBOX/gh43391-results")"
assert_eq "GH#43391: opencode2 --version works normally" \
	"normal-ver=opencode v2.6.6" "$(grep '^normal-ver=' "$SANDBOX/gh43391-results")"
assert_eq "GH#43391: opencode2 --version works with AIDEVOPS_TABBY_V2_RECOVERY=1" \
	"tabby-ver=opencode v2.6.6" "$(grep '^tabby-ver=' "$SANDBOX/gh43391-results")"
assert_eq "GH#43391: nested opencode2 --version succeeds inside opencode2" \
	"nested-ver=opencode v2.6.6" "$(grep '^nested-ver=' "$SANDBOX/gh43391-results")"
assert_eq "GH#43391: runtime guard catches exec cycle with exit 126" \
	"exec-loop-rc=126" "$(grep '^exec-loop-rc=' "$SANDBOX/gh43391-results")"
assert_eq "GH#43391: runtime guard catches Tabby child cycle with exit 126" \
	"tabby-loop-rc=126" "$(grep '^tabby-loop-rc=' "$SANDBOX/gh43391-results")"
assert_eq "GH#43391: setup self-heals a broken cyclic opencode2 shim" \
	"healed-target=$SANDBOX/gh43391-home/.aidevops/runtimes/opencode-v2/runtime/node_modules/.bin/opencode2" \
	"$(grep '^healed-target=' "$SANDBOX/gh43391-results")"

echo ""
echo "===== Results: $PASS passed, $FAIL failed ====="
[[ $FAIL -eq 0 ]] || exit 1
exit 0
