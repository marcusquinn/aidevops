#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# test-opencode-rune-launcher.sh — OpenCode (Rune) explicit-server launcher tests.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)" || exit
LAUNCHER="${REPO_ROOT}/.agents/scripts/opencode-rune-launcher.sh"
HELPER="${REPO_ROOT}/.agents/scripts/opencode-launcher-helper.sh"

readonly CANARY="s3cret-canary-4242"

pass_count=0
fail_count=0

_pass() { printf '  PASS: %s\n' "$1"; pass_count=$((pass_count + 1)); return 0; }
_fail() { printf '  FAIL: %s\n' "$1" >&2; fail_count=$((fail_count + 1)); return 0; }

TMP_ROOT="$(mktemp -d)" || exit 1
trap 'rm -rf "${TMP_ROOT}"' EXIT

# Fixture: HOME, V2 root, fake Rune, fake opencode2 (service start writes service.json).
setup_fixture() {
	local name="$1"
	local url="${2:-http://127.0.0.1:4567}"
	local fx="${TMP_ROOT}/${name}"
	mkdir -p "${fx}/home" "${fx}/bin" "${fx}/v2/state/opencode"
	cat >"${fx}/bin/rune" <<'SH'
#!/usr/bin/env bash
printf 'URL=%s PW=%s ARGS=%s PWD=%s\n' "${OPENCODE_SERVER_URL:-}" "${OPENCODE_SERVER_PASSWORD:-}" "$*" "$PWD" >"${FAKE_RUNE_OUT}"
SH
	cat >"${fx}/bin/opencode2" <<SH
#!/usr/bin/env bash
if [[ "\$1 \$2" == "service start" ]]; then
  printf 'started\n' >>"${fx}/start.log"
  printf '{"id":"x","url":"${url}","password":"${CANARY}","pid":%s,"version":"9.9.9"}' "\$PPID" >"${fx}/v2/state/opencode/service.json"
  exit 0
fi
exit 1
SH
	chmod +x "${fx}/bin/rune" "${fx}/bin/opencode2"
	printf '%s\n' "$fx"
	return 0
}

run_launcher() {
	local fx="$1"
	shift
	if HOME="${fx}/home" AIDEVOPS_OPENCODE_V2_ROOT="${fx}/v2" OPENCODE_V2_BIN="${fx}/bin/opencode2" \
		AIDEVOPS_OPENCODE_RUNE_BINARY="${fx}/bin/rune" FAKE_RUNE_OUT="${fx}/rune.out" \
		AIDEVOPS_OPENCODE_RUNE_START_TIMEOUT=3 AIDEVOPS_OPENCODE_RUNE_UNAME=Linux \
		bash "$LAUNCHER" "$@"; then
		return 0
	fi
	return 1
}

test_missing_rune() {
	local fx out rc=0
	fx=$(setup_fixture missing_rune)
	out=$(HOME="${fx}/home" AIDEVOPS_OPENCODE_V2_ROOT="${fx}/v2" OPENCODE_V2_BIN="${fx}/bin/opencode2" \
		AIDEVOPS_OPENCODE_RUNE_BINARY="${fx}/nope" bash "$LAUNCHER" launch 2>&1) || rc=$?
	if ((rc != 0)) && [[ "$out" == *"Rune"*"not found"* ]]; then _pass "missing Rune binary fails cleanly"; else _fail "missing Rune binary: rc=${rc} out=${out}"; fi
	return 0
}

test_autostart_and_env() {
	local fx out
	fx=$(setup_fixture autostart)
	run_launcher "$fx" launch --dir "$fx" -- --flag one >/dev/null 2>&1 || true
	out=$(cat "${fx}/rune.out" 2>/dev/null || true)
	if [[ -f "${fx}/start.log" ]]; then _pass "missing service.json triggers opencode2 service start"; else _fail "service start not invoked"; fi
	if [[ "$out" == *"URL=http://127.0.0.1:4567 PW=${CANARY} "* ]]; then _pass "Rune receives URL and password in env"; else _fail "env missing: ${out}"; fi
	if [[ "$out" == *"ARGS=--flag one"* && "$out" != *"ARGS="*"${CANARY}"* ]]; then _pass "password not in argv, passthrough args kept"; else _fail "argv check: ${out}"; fi
	return 0
}

test_live_service_not_restarted() {
	local fx
	fx=$(setup_fixture live)
	printf '{"url":"http://localhost:5000","password":"%s","pid":%s,"version":"1"}' "$CANARY" "$$" >"${fx}/v2/state/opencode/service.json"
	run_launcher "$fx" launch --dir "$fx" >/dev/null 2>&1 || true
	if [[ ! -f "${fx}/start.log" ]] && grep -q 'URL=http://localhost:5000' "${fx}/rune.out"; then _pass "live service reused without restart"; else _fail "live service handling"; fi
	return 0
}

test_stale_pid_restarts() {
	local fx
	fx=$(setup_fixture stale)
	printf '{"url":"http://127.0.0.1:1","password":"old","pid":999999999,"version":"1"}' >"${fx}/v2/state/opencode/service.json"
	run_launcher "$fx" launch --dir "$fx" >/dev/null 2>&1 || true
	if [[ -f "${fx}/start.log" ]] && grep -q "PW=${CANARY}" "${fx}/rune.out"; then _pass "stale pid triggers start and fresh credentials"; else _fail "stale pid handling"; fi
	return 0
}

test_no_start() {
	local fx rc=0
	fx=$(setup_fixture nostart)
	run_launcher "$fx" launch --no-start >/dev/null 2>&1 || rc=$?
	if ((rc != 0)) && [[ ! -f "${fx}/start.log" ]]; then _pass "--no-start refuses without starting"; else _fail "--no-start rc=${rc}"; fi
	return 0
}

test_non_loopback_rejected() {
	local fx rc=0 out
	fx=$(setup_fixture remote "http://evil.example.com:4567")
	printf '{"url":"http://evil.example.com:4567","password":"%s","pid":%s,"version":"1"}' "$CANARY" "$$" >"${fx}/v2/state/opencode/service.json"
	out=$(run_launcher "$fx" launch --dir "$fx" 2>&1) || rc=$?
	if ((rc != 0)) && [[ ! -f "${fx}/rune.out" && "$out" != *"$CANARY"* ]]; then _pass "non-loopback url rejected"; else _fail "non-loopback rc=${rc}"; fi
	return 0
}

test_dry_run_redacts() {
	local fx out
	fx=$(setup_fixture dry)
	out=$(run_launcher "$fx" launch --dry-run 2>&1) || true
	if [[ ! -f "${fx}/start.log" && "$out" != *"$CANARY"* && "$out" == *"OPENCODE_SERVER_PASSWORD=<redacted>"* ]]; then _pass "dry-run does not start service and has no secret"; else _fail "dry-run: ${out}"; fi
	printf '{"url":"http://127.0.0.1:7","password":"%s","pid":%s,"version":"1"}' "$CANARY" "$$" >"${fx}/v2/state/opencode/service.json"
	out=$(run_launcher "$fx" launch --dry-run 2>&1) || true
	if [[ "$out" != *"$CANARY"* && "$out" == *"OPENCODE_SERVER_URL=http://127.0.0.1:7"* ]]; then _pass "dry-run with live service redacts password"; else _fail "dry-run live: ${out}"; fi
	return 0
}

test_status() {
	local fx out
	fx=$(setup_fixture status)
	printf '{"url":"http://127.0.0.1:7","password":"%s","pid":%s,"version":"3.2.1"}' "$CANARY" "$$" >"${fx}/v2/state/opencode/service.json"
	out=$(run_launcher "$fx" status 2>&1) || true
	if [[ "$out" != *"$CANARY"* && "$out" == *"url=http://127.0.0.1:7"* && "$out" == *"version=3.2.1"* ]]; then _pass "status reports endpoint without password"; else _fail "status: ${out}"; fi
	return 0
}

test_shortcut() {
	local fx out app
	fx=$(setup_fixture shortcut)
	app="${fx}/apps"
	out=$(HOME="${fx}/home" AIDEVOPS_OPENCODE_RUNE_UNAME=Darwin bash "$LAUNCHER" install-shortcut --app-dir "$app" 2>&1) || true
	if [[ -x "${app}/OpenCode Rune AIDevOps.app/Contents/MacOS/opencode-rune-aidevops" ]] \
		&& grep -q 'sh.aidevops.opencode.rune' "${app}/OpenCode Rune AIDevOps.app/Contents/Info.plist" \
		&& grep -q 'launch --from-app' "${app}/OpenCode Rune AIDevOps.app/Contents/MacOS/opencode-rune-aidevops"; then
		_pass "macOS shortcut bundle created"
	else
		_fail "shortcut: ${out}"
	fi
	app="${fx}/apps-linux"
	HOME="${fx}/home" AIDEVOPS_OPENCODE_RUNE_UNAME=Linux bash "$LAUNCHER" install-shortcut --app-dir "$app" >/dev/null 2>&1 || true
	if [[ ! -d "$app" ]]; then _pass "shortcut is a no-op on non-macOS"; else _fail "shortcut created on Linux"; fi
	return 0
}

test_dispatch() {
	local out
	out=$(bash "$HELPER" rune --help 2>&1) || true
	if [[ "$out" == *"Launch OpenCode (Rune)"* ]]; then _pass "opencode-launcher-helper.sh rune delegates"; else _fail "helper dispatch: ${out}"; fi
	if rg -q 'opencode-rune \| oc-rune' "${REPO_ROOT}/aidevops.sh"; then _pass "aidevops.sh wires opencode-rune/oc-rune"; else _fail "aidevops.sh wiring"; fi
	return 0
}

main() {
	test_missing_rune
	test_autostart_and_env
	test_live_service_not_restarted
	test_stale_pid_restarts
	test_no_start
	test_non_loopback_rejected
	test_dry_run_redacts
	test_status
	test_shortcut
	test_dispatch
	printf '\n%d passed, %d failed\n' "$pass_count" "$fail_count"
	if ((fail_count == 0)); then
		return 0
	fi
	return 1
}

main "$@"
