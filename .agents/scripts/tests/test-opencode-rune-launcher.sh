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

_pass() { local msg="$1"; printf '  PASS: %s\n' "$msg"; pass_count=$((pass_count + 1)); return 0; }
_fail() { local msg="$1"; printf '  FAIL: %s\n' "$msg" >&2; fail_count=$((fail_count + 1)); return 0; }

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
	local rc=0
	shift
	HOME="${fx}/home" AIDEVOPS_OPENCODE_V2_ROOT="${fx}/v2" OPENCODE_V2_BIN="${fx}/bin/opencode2" \
		AIDEVOPS_OPENCODE_RUNE_BINARY="${fx}/bin/rune" FAKE_RUNE_OUT="${fx}/rune.out" \
		AIDEVOPS_OPENCODE_RUNE_START_TIMEOUT=3 AIDEVOPS_OPENCODE_RUNE_UNAME=Linux \
		bash "$LAUNCHER" "$@" || rc=$?
	return "$rc"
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
	OPENCODE_SERVER_PASSWORD="$CANARY" run_launcher "$fx" launch --native-service-file --dir "$fx" >/dev/null 2>&1
	out=$(<"${fx}/rune.out")
	if [[ "$out" == *"URL=http://127.0.0.1:4567 PW= ARGS="* && "$out" != *"$CANARY"* ]]; then
		_pass "Desktop 2 receives the loopback URL but no password in argv or environment"
	else
		_fail "Desktop native credential lookup was not isolated"
	fi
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

	# Specific mesh IP (CGNAT) is still refused with actionable guidance.
	fx=$(setup_fixture mesh "http://100.64.0.5:4567")
	rc=0
	printf '{"url":"http://100.64.0.5:4567","password":"%s","pid":%s,"version":"1"}' "$CANARY" "$$" >"${fx}/v2/state/opencode/service.json"
	out=$(run_launcher "$fx" launch --dir "$fx" 2>&1) || rc=$?
	if ((rc != 0)) && [[ ! -f "${fx}/rune.out" && "$out" != *"$CANARY"* && "$out" == *"opencode2 service unset hostname"* ]]; then
		_pass "mesh IP url rejected with actionable guidance"
	else
		_fail "mesh IP rc=${rc} out=${out}"
	fi
	out=$(run_launcher "$fx" status 2>&1) || true
	if [[ "$out" == *"service: unsafe (non-loopback url refused"* && "$out" != *"$CANARY"* ]]; then
		_pass "status reports mesh IP bind as unsafe without password"
	else
		_fail "mesh status: ${out}"
	fi
	return 0
}

test_wildcard_normalized_to_loopback() {
	local fx out
	fx=$(setup_fixture wildcard4)
	printf '{"url":"http://0.0.0.0:4567","password":"%s","pid":%s,"version":"2.4.6"}' "$CANARY" "$$" >"${fx}/v2/state/opencode/service.json"
	run_launcher "$fx" launch --dir "$fx" >/dev/null 2>&1 || true
	if [[ ! -f "${fx}/start.log" ]] && grep -q 'URL=http://127.0.0.1:4567' "${fx}/rune.out" && grep -q "PW=${CANARY}" "${fx}/rune.out"; then
		_pass "0.0.0.0 wildcard url normalized to 127.0.0.1"
	else
		_fail "0.0.0.0 wildcard handling: $(cat "${fx}/rune.out" 2>/dev/null || true)"
	fi
	out=$(run_launcher "$fx" status 2>&1) || true
	if [[ "$out" == *"url=http://127.0.0.1:4567"* && "$out" != *"$CANARY"* ]]; then
		_pass "status reports normalized 127.0.0.1 for 0.0.0.0 bind"
	else
		_fail "wildcard4 status: ${out}"
	fi

	fx=$(setup_fixture wildcard6)
	printf '{"url":"http://[::]:4567","password":"%s","pid":%s,"version":"2.4.6"}' "$CANARY" "$$" >"${fx}/v2/state/opencode/service.json"
	run_launcher "$fx" launch --dir "$fx" >/dev/null 2>&1 || true
	if [[ ! -f "${fx}/start.log" ]] && grep -q 'URL=http://\[::1\]:4567' "${fx}/rune.out"; then
		_pass "[::] wildcard url normalized to [::1]"
	else
		_fail "[::] wildcard handling: $(cat "${fx}/rune.out" 2>/dev/null || true)"
	fi

	# Symlinked service.json is refused (#aidevops:trust-boundary).
	fx=$(setup_fixture symlink)
	printf '{"url":"http://127.0.0.1:4567","password":"%s","pid":%s,"version":"2.4.6"}' "$CANARY" "$$" >"${fx}/real-service.json"
	ln -s "${fx}/real-service.json" "${fx}/v2/state/opencode/service.json"
	out=$(run_launcher "$fx" status 2>&1) || true
	if [[ "$out" == *"service: not running"* && "$out" != *"$CANARY"* ]]; then
		_pass "symlinked service.json refused"
	else
		_fail "symlink status: ${out}"
	fi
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
	if rg -q 'opencode-rune \| oc-rune\) _exec_helper "opencode-rune-launcher\.sh"' "${REPO_ROOT}/aidevops.sh" \
		&& rg -q 'opencode-desktop \| oc-desktop\) _exec_helper "opencode-launcher-helper\.sh" desktop' "${REPO_ROOT}/aidevops.sh"; then
		_pass "aidevops.sh exec-dispatches opencode-rune and opencode-desktop"
	else
		_fail "aidevops.sh exec wiring"
	fi
	return 0
}

test_security_and_edge_cases() {
	local fx out rc=0 app target_dir
	fx=$(setup_fixture security)
	printf '{"url":"http://127.0.0.1:4567","password":"%s","pid":%s,"version":"1"}' "$CANARY" "$$" >"${fx}/v2/state/opencode/service.json"

	# 1. Passthrough --server / --server= rejected so password cannot leak off-loopback.
	rc=0
	out=$(run_launcher "$fx" launch --dir "$fx" -- --server http://remote.example:4000 2>&1) || rc=$?
	if ((rc != 0)) && [[ ! -f "${fx}/rune.out" && "$out" == *"Refusing passthrough"* && "$out" != *"$CANARY"* ]]; then
		_pass "passthrough --server rejected without leaking password"
	else
		_fail "passthrough --server: rc=${rc} out=${out}"
	fi
	rc=0
	out=$(run_launcher "$fx" launch --dir "$fx" -- --server=http://remote.example:4000 2>&1) || rc=$?
	if ((rc != 0)) && [[ ! -f "${fx}/rune.out" && "$out" == *"Refusing passthrough"* ]]; then
		_pass "passthrough --server= rejected"
	else
		_fail "passthrough --server=: rc=${rc} out=${out}"
	fi

	# 2. AIDEVOPS_RUNTIME_POLICY=local-only denies launch on direct and helper routes, allows status/help/install-shortcut.
	rc=0
	out=$(AIDEVOPS_RUNTIME_POLICY=local-only run_launcher "$fx" launch --dir "$fx" 2>&1) || rc=$?
	if ((rc == 64)) && [[ "$out" == *"VAULT_POLICY_DENIED"* && ! -f "${fx}/rune.out" ]]; then
		_pass "local-only policy denies opencode-rune launch (rc=64)"
	else
		_fail "local-only direct launch: rc=${rc} out=${out}"
	fi
	rc=0
	out=$(AIDEVOPS_RUNTIME_POLICY=local-only run_launcher "$fx" status 2>&1) || rc=$?
	if ((rc == 0)) && [[ "$out" == *"url=http://127.0.0.1:4567"* ]]; then
		_pass "local-only policy allows opencode-rune status"
	else
		_fail "local-only status: rc=${rc} out=${out}"
	fi
	rc=0
	out=$(AIDEVOPS_RUNTIME_POLICY=local-only bash "$HELPER" rune --help 2>&1) || rc=$?
	if ((rc == 0)) && [[ "$out" == *"Launch OpenCode (Rune)"* ]]; then
		_pass "local-only policy allows opencode-launcher-helper.sh rune --help"
	else
		_fail "local-only helper rune --help: rc=${rc} out=${out}"
	fi
	rc=0
	out=$(AIDEVOPS_RUNTIME_POLICY=local-only HOME="${fx}/home" AIDEVOPS_OPENCODE_V2_ROOT="${fx}/v2" \
		OPENCODE_V2_BIN="${fx}/bin/opencode2" AIDEVOPS_OPENCODE_RUNE_BINARY="${fx}/bin/rune" \
		bash "$HELPER" rune status 2>&1) || rc=$?
	if ((rc == 0)) && [[ "$out" == *"url=http://127.0.0.1:4567"* ]]; then
		_pass "local-only policy allows opencode-launcher-helper.sh rune status"
	else
		_fail "local-only helper rune status: rc=${rc} out=${out}"
	fi

	# 3. Relative --source-binary resolved before cd --dir.
	target_dir="${fx}/other-dir"
	mkdir -p "$target_dir"
	rc=0
	(
		cd "$fx" || exit 1
		HOME="${fx}/home" AIDEVOPS_OPENCODE_V2_ROOT="${fx}/v2" OPENCODE_V2_BIN="${fx}/bin/opencode2" \
			FAKE_RUNE_OUT="${fx}/rune.out" AIDEVOPS_OPENCODE_RUNE_UNAME=Linux \
			bash "$LAUNCHER" launch --source-binary ./bin/rune --dir "$target_dir"
	) >/dev/null 2>&1 || rc=$?
	if ((rc == 0)) && grep -q "PWD=${target_dir}" "${fx}/rune.out"; then
		_pass "relative --source-binary resolves before cd --dir"
	else
		_fail "relative --source-binary: rc=${rc} out=$(cat "${fx}/rune.out" 2>/dev/null || true)"
	fi

	# 4. XML escaping preserves literal '&' under Bash 5.2+ patsub_replacement.
	app="${fx}/apps-xml"
	HOME="${fx}/home" AIDEVOPS_OPENCODE_RUNE_UNAME=Darwin bash "$LAUNCHER" install-shortcut --app-dir "$app" --name 'Rune <dev> & test' >/dev/null 2>&1 || true
	if grep -q '<string>Rune &lt;dev&gt; &amp; test</string>' "${app}/Rune <dev> & test.app/Contents/Info.plist"; then
		_pass "Info.plist XML escaping handles <, >, & cleanly"
	else
		_fail "Info.plist XML escaping: $(cat "${app}/Rune <dev> & test.app/Contents/Info.plist" 2>/dev/null || true)"
	fi

	# 5. Generated shortcut wrapper shell-quotes helper path safely.
	if bash -n "${app}/Rune <dev> & test.app/Contents/MacOS/opencode-rune-aidevops" 2>/dev/null; then
		_pass "generated shortcut wrapper passes bash -n"
	else
		_fail "generated shortcut wrapper failed bash -n"
	fi
	return 0
}

main() {
	test_missing_rune
	test_autostart_and_env
	test_live_service_not_restarted
	test_stale_pid_restarts
	test_no_start
	test_non_loopback_rejected
	test_wildcard_normalized_to_loopback
	test_dry_run_redacts
	test_status
	test_shortcut
	test_dispatch
	test_security_and_edge_cases
	printf '\n%d passed, %d failed\n' "$pass_count" "$fail_count"
	if ((fail_count == 0)); then
		return 0
	fi
	return 1
}

main "$@"
