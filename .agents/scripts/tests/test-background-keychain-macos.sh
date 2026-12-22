#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#43472: macOS keychain item-name detection in background-keychain-helper.sh.
# Verifies legacy (gh:github.com) and gh 2.108+ refreshable
# (gh:_refreshable:github.com) service lookups, fail-closed behaviour when
# neither item exists, AIDEVOPS_KEYCHAIN_FORCE_STATE overrides, and that
# production lookups stay attributes-only (no -w/-g).

# shellcheck disable=SC2016 # inner bash -c programs expand positional args in child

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

run_case() {
	local present_services="$1"
	shift
	local rc=0 err="${TEST_ROOT}/stderr" log="${TEST_ROOT}/services.log"
	rm -f "$err" "$log"
	env -i PATH="/usr/bin:/bin" HOME="${TEST_ROOT}/home" \
		AIDEVOPS_KEYCHAIN_MARKER_FILE="${TEST_ROOT}/marker" \
		FAKE_PRESENT_SERVICES="$present_services" \
		FAKE_SERVICE_LOG="$log" "$@" \
		bash -c '
			source "$1"
			_bkc_uname() { printf "Darwin\n"; }
			_bkc_probe() {
				[[ "${AIDEVOPS_KEYCHAIN_FORCE_STATE:-}" == "locked" ]] && return 1
				return 0
			}
			_bkc_security_find_service() {
				local svc="$1"
				printf "%s\n" "$svc" >>"$FAKE_SERVICE_LOG"
				case ",${FAKE_PRESENT_SERVICES}," in
				*",${svc},"*) return 0 ;;
				*) return 1 ;;
				esac
			}
			background_keychain_gh_ready test-macos
		' _ "$HELPER" 2>"$err" || rc=$?
	local looked_up=""
	if [[ -f "$log" ]]; then
		looked_up=$(tr '\n' ',' <"$log")
		looked_up="${looked_up%,}"
	fi
	printf 'rc=%s warn=%s marker=%s services=%s' \
		"$rc" \
		"$(grep -c 'WARN' "$err" || true)" \
		"$([[ -f "${TEST_ROOT}/marker" ]] && echo present || echo absent)" \
		"$looked_up"
	return 0
}

main() {
	TEST_ROOT=$(mktemp -d)
	mkdir -p "${TEST_ROOT}/home"

	rm -f "${TEST_ROOT}/marker"
	check "legacy gh:github.com passes on first lookup" \
		"rc=0 warn=0 marker=absent services=gh:github.com" \
		"$(run_case 'gh:github.com')"

	rm -f "${TEST_ROOT}/marker"
	check "gh 2.108+ refreshable service passes when legacy is absent" \
		"rc=0 warn=0 marker=absent services=gh:github.com,gh:_refreshable:github.com" \
		"$(run_case 'gh:_refreshable:github.com')"

	# Stale marker clears after backoff expiry once refreshable service is recognized.
	: >"${TEST_ROOT}/marker"
	check "refreshable service clears stale marker when backoff expires" \
		"rc=0 warn=0 marker=absent services=gh:github.com,gh:_refreshable:github.com" \
		"$(run_case 'gh:_refreshable:github.com' AIDEVOPS_KEYCHAIN_BACKOFF_SECS=0)"

	rm -f "${TEST_ROOT}/marker"
	check "missing both services fails closed and writes marker" \
		"rc=1 warn=1 marker=present services=gh:github.com,gh:_refreshable:github.com" \
		"$(run_case '')"

	rm -f "${TEST_ROOT}/marker"
	check "AIDEVOPS_KEYCHAIN_FORCE_STATE=unlocked bypasses item lookup" \
		"rc=0 warn=0 marker=absent services=" \
		"$(run_case '' AIDEVOPS_KEYCHAIN_FORCE_STATE=unlocked)"

	rm -f "${TEST_ROOT}/marker"
	check "AIDEVOPS_KEYCHAIN_FORCE_STATE=locked still fails closed" \
		"rc=1 warn=1 marker=present services=" \
		"$(run_case 'gh:_refreshable:github.com' AIDEVOPS_KEYCHAIN_FORCE_STATE=locked)"

	rm -f "${TEST_ROOT}/marker"
	check "GH_TOKEN in env bypasses keychain entirely" \
		"rc=0 warn=0 marker=absent services=" \
		"$(run_case '' GH_TOKEN=placeholder-env-value)"

	# Verify production security lookup never requests secret material (-w or -g).
	local sec_line=""
	sec_line=$(grep -E '/usr/bin/security[[:space:]]+find-generic-password' "$HELPER" || true)
	local safe_flags="ok"
	if [[ -z "$sec_line" ]] || grep -qE '(^|[[:space:]])-[a-zA-Z]*[wg]' <<<"$sec_line"; then
		safe_flags="unsafe"
	fi
	check "production security lookup stays attributes-only (no -w/-g)" "ok" "$safe_flags"

	printf '\n%s/%s macOS keychain guard tests passed.\n' "$((TESTS_RUN - TESTS_FAILED))" "$TESTS_RUN"
	[[ "$TESTS_FAILED" -eq 0 ]] || return 1
	return 0
}

main "$@"
