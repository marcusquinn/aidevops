#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#40782: Linux Secret Service guard and token-once decisions in
# background-keychain-helper.sh. Fake uname/busctl/gh on PATH stand in for a
# Linux session bus; the real-daemon prompt behaviour needs gnome-keyring and
# D-Bus, so this covers the decision table, the backoff marker, the bounded
# busctl flags and the token-once process boundary.

# shellcheck disable=SC2016 # inner bash -c programs expand $1 in the child, by design

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../background-keychain-helper.sh"

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""

cleanup() {
	if [[ -n "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	return 0
}
trap cleanup EXIT

check() {
	local name="$1"
	local expected="$2"
	local actual="$3"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$expected" == "$actual" ]]; then
		printf 'PASS %s\n' "$name"
		return 0
	fi
	printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$name" "$expected" "$actual"
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

setup_fakes() {
	TEST_ROOT=$(mktemp -d)
	mkdir -p "${TEST_ROOT}/bin" "${TEST_ROOT}/home" "${TEST_ROOT}/config/gh"
	printf 'github.com:\n    user: example\n    git_protocol: https\n' >"${TEST_ROOT}/config/gh/hosts.yml"
	cat >"${TEST_ROOT}/bin/uname" <<'FAKE_UNAME'
#!/usr/bin/env bash
printf 'Linux\n'
FAKE_UNAME
	cat >"${TEST_ROOT}/bin/busctl" <<'FAKE_BUSCTL'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${FAKE_ROOT}/busctl.log"
mode="${FAKE_BUS_MODE:-unlocked}"
# An unreachable bus fails every query, like busctl on a stale address.
[[ "$mode" == "unreachable" ]] && exit 1
case "$*" in
*" GetId"*)
	printf 's "0123456789abcdef"\n' ;;
*" NameHasOwner "*)
	[[ "$mode" == "ownerfail" ]] && exit 1
	case "$mode" in
	activatable | absent) printf 'b false\n' ;;
	*) printf 'b true\n' ;;
	esac ;;
*" ListActivatableNames"*)
	if [[ "$mode" == "activatable" ]]; then
		printf 'as 2 "org.freedesktop.DBus" "org.freedesktop.secrets"\n'
	else
		printf 'as 1 "org.freedesktop.DBus"\n'
	fi ;;
*" org.freedesktop.DBus.Properties GetAll s org.freedesktop.Secret.Collection"*)
	case "$mode" in
	locked) printf 'a{sv} 2 "Label" s "Login" "Locked" b true\n' ;;
	unreadable) exit 1 ;;
	# GH#40814: the daemon's registration race drops Locked from GetAll.
	nolocked) printf 'a{sv} 1 "Label" s "Login"\n' ;;
	# login exists but loses Locked; the default alias reports unlocked.
	loginnolocked)
		case "$*" in
		*"/collection/login "*) printf 'a{sv} 1 "Label" s "Login"\n' ;;
		*) printf 'a{sv} 2 "Label" s "Other" "Locked" b false\n' ;;
		esac ;;
	# no login collection: gh falls back to the default alias.
	nologin)
		case "$*" in
		*"/collection/login "*) exit 1 ;;
		*) printf 'a{sv} 2 "Label" s "Default" "Locked" b false\n' ;;
		esac ;;
	*) printf 'a{sv} 2 "Label" s "Login" "Locked" b false\n' ;;
	esac ;;
*) exit 1 ;;
esac
exit 0
FAKE_BUSCTL
	cat >"${TEST_ROOT}/bin/gh" <<'FAKE_GH'
#!/usr/bin/env bash
if [[ "$1 $2" == "auth token" ]]; then
	printf 'auth-token-read\n' >>"${FAKE_ROOT}/gh.log"
	printf 'placeholder-not-a-credential\n'
	exit 0
fi
if [[ "${GH_TOKEN:-}" == "placeholder-not-a-credential" ]]; then
	printf 'call injected\n' >>"${FAKE_ROOT}/gh.log"
elif [[ -n "${GH_TOKEN:-}" ]]; then
	printf 'call override\n' >>"${FAKE_ROOT}/gh.log"
else
	printf 'call plain\n' >>"${FAKE_ROOT}/gh.log"
fi
exit 0
FAKE_GH
	chmod +x "${TEST_ROOT}/bin/uname" "${TEST_ROOT}/bin/busctl" "${TEST_ROOT}/bin/gh"
	return 0
}

# run_gate MODE [extra env...] — prints "rc=<n> warn=<n> marker=<present|absent>".
run_gate() {
	local mode="$1"
	shift
	local rc=0 err="${TEST_ROOT}/stderr"
	env -i PATH="${TEST_ROOT}/bin:/usr/bin:/bin" HOME="${TEST_ROOT}/home" \
		XDG_CONFIG_HOME="${TEST_ROOT}/config" FAKE_ROOT="$TEST_ROOT" FAKE_BUS_MODE="$mode" \
		DBUS_SESSION_BUS_ADDRESS="unix:path=${TEST_ROOT}/bus" \
		AIDEVOPS_KEYCHAIN_MARKER_FILE="${TEST_ROOT}/marker" "$@" \
		bash -c 'source "$1"; background_keyring_cycle_ready test-gate' _ "$HELPER" 2>"$err" || rc=$?
	printf 'rc=%s warn=%s marker=%s' "$rc" "$(grep -c 'Linux Secret Service keyring is locked' "$err" || true)" \
		"$([[ -f "${TEST_ROOT}/marker" ]] && echo present || echo absent)"
	return 0
}

reset_state() {
	rm -f "${TEST_ROOT}/marker" "${TEST_ROOT}/busctl.log" "${TEST_ROOT}/gh.log"
	return 0
}

test_gate_decisions() {
	reset_state
	check "unlocked collection passes" "rc=0 warn=0 marker=absent" "$(run_gate unlocked)"
	reset_state
	check "locked collection skips with one WARN and sets the marker" "rc=1 warn=1 marker=present" "$(run_gate locked)"
	rm -f "${TEST_ROOT}/busctl.log"
	check "inside the backoff window: skip, no WARN, no bus query" "rc=1 warn=0 marker=present|0" \
		"$(run_gate locked)|$(grep -c . "${TEST_ROOT}/busctl.log" 2>/dev/null || printf '0')"
	rm -f "${TEST_ROOT}/busctl.log"
	check "after unlock and backoff expiry the marker clears" "rc=0 warn=0 marker=absent" \
		"$(run_gate unlocked AIDEVOPS_KEYCHAIN_BACKOFF_SECS=0)"
	reset_state
	check "stopped but activatable service fails closed" "rc=1 warn=1 marker=present" "$(run_gate activatable)"
	reset_state
	check "no Secret Service and none activatable passes" "rc=0 warn=0 marker=absent" "$(run_gate absent)"
	reset_state
	check "unreachable session bus passes" "rc=0 warn=0 marker=absent" "$(run_gate unreachable)"
	reset_state
	check "failed owner query on a reachable bus fails closed" "rc=1 warn=1 marker=present" "$(run_gate ownerfail)"
	reset_state
	check "unreadable Locked property fails closed" "rc=1 warn=1 marker=present" "$(run_gate unreadable)"
	reset_state
	check "GetAll reply without Locked retries once, then fails closed" "rc=1 warn=1 marker=present|2" \
		"$(run_gate nolocked)|$(grep -c 'GetAll' "${TEST_ROOT}/busctl.log" || true)"
	reset_state
	check "login without Locked is not judged by the default alias" "rc=1 warn=1 marker=present|0" \
		"$(run_gate loginnolocked)|$(grep -c 'aliases/default' "${TEST_ROOT}/busctl.log" || true)"
	reset_state
	check "missing login collection falls back to the default alias" "rc=0 warn=0 marker=absent" \
		"$(run_gate nologin)"
	reset_state
	run_gate unlocked >/dev/null
	check "the probe never sends Properties.Get" "0" \
		"$(grep -c -e 'get-property' -e 'Properties Get ' "${TEST_ROOT}/busctl.log" || true)"
	reset_state
	check "env token skips the keyring probe" "rc=0 warn=0 marker=absent|0" \
		"$(run_gate locked GH_TOKEN=placeholder-env-value)|$(grep -c . "${TEST_ROOT}/busctl.log" 2>/dev/null || printf '0')"
	reset_state
	printf '    oauth_token: placeholder-file-value\n' >>"${TEST_ROOT}/config/gh/hosts.yml"
	check "file-backed token skips the keyring probe" "rc=0 warn=0 marker=absent|0" \
		"$(run_gate locked)|$(grep -c . "${TEST_ROOT}/busctl.log" 2>/dev/null || printf '0')"
	printf 'github.com:\n    user: example\n    git_protocol: https\n' >"${TEST_ROOT}/config/gh/hosts.yml"
	reset_state
	local rc=0
	env -i PATH="${TEST_ROOT}/bin:/usr/bin:/bin" HOME="${TEST_ROOT}/home" \
		XDG_CONFIG_HOME="${TEST_ROOT}/config" FAKE_ROOT="$TEST_ROOT" FAKE_BUS_MODE=locked \
		AIDEVOPS_KEYCHAIN_MARKER_FILE="${TEST_ROOT}/marker" \
		bash -c 'source "$1"; background_keyring_cycle_ready test-gate' _ "$HELPER" 2>/dev/null || rc=$?
	check "no session bus passes" "0" "$rc"
	reset_state
	run_gate locked >/dev/null
	local unbounded
	unbounded=$(grep -v -c -- '--auto-start=no --allow-interactive-authorization=no' "${TEST_ROOT}/busctl.log" || true)
	check "every bus query disables auto-start and interactive authorization" "0" "$unbounded"
	return 0
}

test_token_once() {
	reset_state
	local out
	out=$(env -i PATH="${TEST_ROOT}/bin:/usr/bin:/bin" HOME="${TEST_ROOT}/home" \
		XDG_CONFIG_HOME="${TEST_ROOT}/config" FAKE_ROOT="$TEST_ROOT" FAKE_BUS_MODE=unlocked \
		bash -c '
			source "$1"
			background_gh_token_once
			gh api /a; gh api /b; gh api /c
			GH_TOKEN=per-call-value gh api /d
			set -a
			child=$(bash -c "declare -F gh >/dev/null && echo fn; env | grep -c -e _BKC_GH_TOKEN -e placeholder-not-a-credential || true")
			printf "child=%s\n" "$child" | tr "\n" " "
		' _ "$HELPER")
	check "token resolved once for the shell" "1" "$(grep -c 'auth-token-read' "${TEST_ROOT}/gh.log")"
	check "own gh calls reuse the token" "3" "$(grep -c 'call injected' "${TEST_ROOT}/gh.log")"
	check "per-call GH_TOKEN wins" "1" "$(grep -c 'call override' "${TEST_ROOT}/gh.log")"
	check "child gets neither the gh function nor the token, even under set -a" "child=0" "${out% }"
	reset_state
	env -i PATH="${TEST_ROOT}/bin:/usr/bin:/bin" HOME="${TEST_ROOT}/home" \
		XDG_CONFIG_HOME="${TEST_ROOT}/config" FAKE_ROOT="$TEST_ROOT" \
		bash -c 'source "$1"; set -x; background_gh_token_once; set +x; gh api /a' _ "$HELPER" 2>/dev/null
	check "xtrace keeps the per-call keyring path" "0|1" \
		"$(grep -c 'auth-token-read' "${TEST_ROOT}/gh.log" || true)|$(grep -c 'call plain' "${TEST_ROOT}/gh.log")"
	reset_state
	env -i PATH="${TEST_ROOT}/bin:/usr/bin:/bin" HOME="${TEST_ROOT}/home" \
		XDG_CONFIG_HOME="${TEST_ROOT}/config" FAKE_ROOT="$TEST_ROOT" \
		bash -c '
			source "$1"
			background_gh_token_once
			gh pr list -R owner/repo; gh api --hostname=github.com /a
			GH_HOST=example.ghe.com gh api /b
			gh api --hostname example.ghe.com /c
			gh pr list -R example.ghe.com/owner/repo
			gh pr list --repo=https://example.ghe.com/owner/repo
		' _ "$HELPER" 2>/dev/null
	check "only github.com calls get the cached token" "2|4" \
		"$(grep -c 'call injected' "${TEST_ROOT}/gh.log" || true)|$(grep -c 'call plain' "${TEST_ROOT}/gh.log" || true)"
	reset_state
	printf 'example.ghe.com:\n    user: example\n' >>"${TEST_ROOT}/config/gh/hosts.yml"
	env -i PATH="${TEST_ROOT}/bin:/usr/bin:/bin" HOME="${TEST_ROOT}/home" \
		XDG_CONFIG_HOME="${TEST_ROOT}/config" FAKE_ROOT="$TEST_ROOT" \
		bash -c 'source "$1"; background_gh_token_once; gh api /a' _ "$HELPER" 2>/dev/null
	check "a second gh host login skips the token cache" "0|1" \
		"$(grep -c 'auth-token-read' "${TEST_ROOT}/gh.log" || true)|$(grep -c 'call plain' "${TEST_ROOT}/gh.log" || true)"
	printf 'github.com:\n    user: example\n    git_protocol: https\n' >"${TEST_ROOT}/config/gh/hosts.yml"
	return 0
}

main() {
	setup_fakes
	test_gate_decisions
	test_token_once
	printf '\n%s/%s Linux keyring guard tests passed.\n' "$((TESTS_RUN - TESTS_FAILED))" "$TESTS_RUN"
	[[ "$TESTS_FAILED" -eq 0 ]] || return 1
	return 0
}

main "$@"
