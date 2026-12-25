#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# End-to-end tests for GH#43709 OpenCode V2 service restart recovery:
#   1. Pre-restart snapshot captures busy, background-shell, permission, API-active,
#      and keepalive sessions while excluding idle/finished, subagent, remote, and headless.
#   2. Post-restart health verification passes against live loopback /api/info and clears
#      prior failure advisories; fails and emits V2 TUI toast + durable advisory on error.
#   3. Unconsumed snapshot cleanup on failed service stop.
#   4. Symlink refusal (#aidevops:trust-boundary) on snapshot, toast spool, and advisory.
#   5. Managed callers (agent-deploy, deferred bundle restart) wire snapshot + health checks.
#   6. settings-helper.sh exposes runtime.opencode.auto_resume_interrupted (default false).

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="${SCRIPT_DIR}/.."

if ! command -v jq >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
	echo "SKIP: jq and python3 are required"
	exit 0
fi

PASS=0
FAIL=0

_pass() {
	PASS=$((PASS + 1))
	printf '  PASS: %s\n' "$1"
	return 0
}

_fail() {
	FAIL=$((FAIL + 1))
	printf '  FAIL: %s\n' "$1" >&2
	return 0
}

TEMP_BASE="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
mkdir -p "$TEMP_BASE"
SANDBOX=$(mktemp -d "${TEMP_BASE}/test-v2-restart-recovery-XXXXXX")
PIDS_TO_KILL=()

_cleanup() {
	local p
	for p in ${PIDS_TO_KILL[@]+"${PIDS_TO_KILL[@]}"}; do
		kill "$p" 2>/dev/null || true
		wait "$p" 2>/dev/null || true
	done
	rm -rf "$SANDBOX"
	return 0
}
trap _cleanup EXIT

FAKE_HOME="${SANDBOX}/home"
V2_ROOT="${FAKE_HOME}/.aidevops/runtimes/opencode-v2"
V2_STATE="${V2_ROOT}/state"
BUS_DIR="${SANDBOX}/bus"
TOAST_DIR="${SANDBOX}/toasts"
ADV_DIR="${SANDBOX}/advisories"
mkdir -p "${FAKE_HOME}/.local/bin" "${FAKE_HOME}/.aidevops" "${V2_STATE}/opencode" \
	"${BUS_DIR}/presence" "${BUS_DIR}/keepalive" "$TOAST_DIR" "$ADV_DIR"

_file_perm() {
	python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$1"
	return $?
}

# Start a real authenticated loopback HTTP fixture representing a V2 service.
PORT_FILE="${SANDBOX}/mock-v2.port"
TEST_AUTH_TOKEN="loopback-fixture-token"
python3 - "$PORT_FILE" "$TEST_AUTH_TOKEN" <<'PY' &
import base64
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import sys

port_file = sys.argv[1]
auth_token = sys.argv[2]
pid = os.getpid()
expected_auth = "Basic " + base64.b64encode(f"opencode:{auth_token}".encode("utf-8")).decode("ascii")

class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return
    def do_GET(self):
        if self.headers.get("Authorization") != expected_auth:
            self.send_response(401)
            self.end_headers()
            return
        if self.path == "/api/info":
            body = {"pid": pid}
        elif self.path == "/api/session/active":
            body = {
                "data": {
                    "ses_apiActive1": {"id": "ses_apiActive1"},
                    "ses_apiChild1": {"id": "ses_apiChild1", "parentID": "ses_apiActive1"},
                    "ses_remote1": {"id": "ses_remote1"},
                }
            }
        elif self.path == "/api/shell":
            body = {
                "data": [
                    {"id": "sh_run", "sessionID": "ses_apiShell1", "status": "running"},
                    {"id": "sh_done", "sessionID": "ses_finished1", "status": "exited"},
                ]
            }
        else:
            self.send_response(404)
            self.end_headers()
            return
        raw = json.dumps(body).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w", encoding="utf-8") as fh:
    fh.write(str(server.server_address[1]))
server.serve_forever()
PY
SRV_PID=$!
PIDS_TO_KILL+=("$SRV_PID")

for _ in $(seq 1 40); do
	[[ -s "$PORT_FILE" ]] && break
	sleep 0.1
done
SRV_PORT=$(<"$PORT_FILE")
if [[ -z "$SRV_PORT" ]]; then
	_fail "mock loopback V2 HTTP server failed to start"
	exit 1
fi

jq -n --argjson pid "$SRV_PID" --arg url "http://127.0.0.1:${SRV_PORT}" --arg pw "$TEST_AUTH_TOKEN" \
	'{pid: $pid, url: $url, password: $pw}' >"${V2_STATE}/opencode/service.json"

now_s=$(date +%s)
future_ms=$(((now_s + 3600) * 1000))
WORK_DIR="${SANDBOX}/w"

# Populate session-bus presence + keepalive fixtures.
jq -n --argjson pid "$SRV_PID" --argjson now "$now_s" --arg dir "$WORK_DIR" \
	'{v:1,session_id:"ses_busy1",handle:"repo-busy1",pid:$pid,kind:"serve",status:"busy",background_jobs:0,directory:$dir,last_activity_epoch:$now}' \
	>"${BUS_DIR}/presence/ses_busy1.json"
jq -n --argjson pid "$SRV_PID" --argjson now "$now_s" --arg dir "$WORK_DIR" \
	'{v:1,session_id:"ses_bg1",handle:"repo-bg1",pid:$pid,kind:"serve",status:"idle",background_jobs:2,directory:$dir,last_activity_epoch:$now}' \
	>"${BUS_DIR}/presence/ses_bg1.json"
jq -n --argjson pid "$SRV_PID" --argjson now "$now_s" --arg dir "$WORK_DIR" \
	'{v:1,session_id:"ses_perm1",handle:"repo-perm1",pid:$pid,kind:"serve",status:"permission",background_jobs:0,directory:$dir,last_activity_epoch:$now}' \
	>"${BUS_DIR}/presence/ses_perm1.json"
jq -n --argjson pid "$SRV_PID" --argjson now "$now_s" --arg dir "$WORK_DIR" \
	'{v:1,session_id:"ses_idleKa1",handle:"repo-ka1",pid:$pid,kind:"serve",status:"idle",background_jobs:0,directory:$dir,last_activity_epoch:$now}' \
	>"${BUS_DIR}/presence/ses_idleKa1.json"
jq -n --argjson pid "$SRV_PID" --argjson now "$now_s" --arg dir "$WORK_DIR" \
	'{v:1,session_id:"ses_idlePlain1",handle:"repo-idle1",pid:$pid,kind:"serve",status:"idle",background_jobs:0,directory:$dir,last_activity_epoch:$now}' \
	>"${BUS_DIR}/presence/ses_idlePlain1.json"
jq -n --argjson pid "$SRV_PID" --argjson now "$now_s" --arg dir "$WORK_DIR" \
	'{v:1,session_id:"ses_remote1",handle:"repo-rem1",pid:$pid,kind:"serve",interface:"matrix",status:"busy",background_jobs:0,directory:$dir,last_activity_epoch:$now}' \
	>"${BUS_DIR}/presence/ses_remote1.json"
jq -n --argjson pid "$SRV_PID" --argjson now "$now_s" --arg dir "$WORK_DIR" \
	'{v:1,session_id:"ses_headless1",handle:"repo-worker",pid:$pid,kind:"headless",status:"busy",background_jobs:0,directory:$dir,last_activity_epoch:$now}' \
	>"${BUS_DIR}/presence/ses_headless1.json"
jq -n --argjson exp "$future_ms" '{v:1,on:true,expires_at:$exp}' >"${BUS_DIR}/keepalive/ses_idleKa1.json"

echo "Test 1: pre-restart snapshot captures interrupted & keepalive sessions and enforces 0600 permissions"
SNAP_FILE="${V2_STATE}/opencode/restart-recovery.json"
restart_id=$(
	HOME="$FAKE_HOME" AIDEVOPS_SESSION_BUS_DIR="$BUS_DIR" bash -c '
		set -euo pipefail
		source "'"${SCRIPTS_DIR}"'/opencode-v2-restart-recovery-lib.sh"
		opencode_v2_restart_capture_snapshot "'"$SRV_PID"'" "agent_deploy" "'"$V2_STATE"'"
	'
)
if [[ -n "$restart_id" && -f "$SNAP_FILE" && "$(_file_perm "$SNAP_FILE")" == "600" ]] &&
	jq -e --arg rid "$restart_id" --argjson pid "$SRV_PID" '
		.version == 1
		and .restart_id == $rid
		and .old_pid == $pid
		and .reason == "agent_deploy"
		and .consumed_by == null
		and ([.interrupted_sessions[].session_id] | sort == ["ses_apiActive1","ses_apiShell1","ses_bg1","ses_busy1","ses_perm1"])
		and (.interrupted_sessions[] | select(.session_id == "ses_perm1") | .was_permission == true)
		and (.keepalive_sessions == ["ses_idleKa1"])
	' "$SNAP_FILE" >/dev/null; then
	_pass "snapshot captures busy/bg/perm/API-active/API-shell and keepalive with 0600 mode, excluding idle/child/remote/headless"
else
	_fail "snapshot contents or permissions mismatch: rid='$restart_id' json='$(cat "$SNAP_FILE" 2>/dev/null || true)'"
fi

echo "Test 2: clear-snapshot only clears matching restart_id"
HOME="$FAKE_HOME" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/opencode-v2-restart-recovery-lib.sh"
	opencode_v2_restart_clear_snapshot "rst_wrong_id" "'"$V2_STATE"'"
'
if [[ -f "$SNAP_FILE" ]]; then
	_pass "clear-snapshot preserves snapshot when restart_id does not match"
else
	_fail "clear-snapshot deleted snapshot with mismatched restart_id"
fi
HOME="$FAKE_HOME" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/opencode-v2-restart-recovery-lib.sh"
	opencode_v2_restart_clear_snapshot "'"$restart_id"'" "'"$V2_STATE"'"
'
if [[ ! -e "$SNAP_FILE" ]]; then
	_pass "clear-snapshot removes unconsumed snapshot on matching restart_id"
else
	_fail "clear-snapshot did not remove matching snapshot"
fi

echo "Test 3: verify-health emits toast + advisory on failure and clears advisory on healthy restart"
fail_rc=0
HOME="$FAKE_HOME" AIDEVOPS_V2_TOAST_DIR="$TOAST_DIR" AIDEVOPS_ADVISORIES_DIR="$ADV_DIR" \
	AIDEVOPS_OPENCODE_V2_HEALTH_TIMEOUT_SECONDS="0.2" bash -c '
		set -euo pipefail
		source "'"${SCRIPTS_DIR}"'/opencode-v2-restart-recovery-lib.sh"
		opencode_v2_restart_verify_health "'"$V2_STATE"'" 1 "agent_deploy"
	' || fail_rc=$?
ADV_FILE="${ADV_DIR}/opencode-v2-restart-failed.advisory"
if [[ "$fail_rc" -ne 0 && -f "$ADV_FILE" && "$(_file_perm "$ADV_FILE")" == "600" && -f "${TOAST_DIR}/toasts.jsonl" ]] &&
	grep -Fq "[OPENCODE V2 RESTART FAILED]" "$ADV_FILE" &&
	jq -e '.toast.variant == "error" and (.toast.message | contains("opencode2 service restart"))' "${TOAST_DIR}/toasts.jsonl" >/dev/null; then
	_pass "verify-health emits error V2 TUI toast and 0600 failure advisory when restart exits non-zero"
else
	_fail "verify-health failure reporting mismatch: rc=$fail_rc adv='$(cat "$ADV_FILE" 2>/dev/null || true)'"
fi

# Healthy loopback /api/info passes and clears the previous failure advisory.
ok_rc=0
HOME="$FAKE_HOME" AIDEVOPS_V2_TOAST_DIR="$TOAST_DIR" AIDEVOPS_ADVISORIES_DIR="$ADV_DIR" \
	AIDEVOPS_OPENCODE_V2_HEALTH_TIMEOUT_SECONDS="1" bash -c '
		set -euo pipefail
		source "'"${SCRIPTS_DIR}"'/opencode-v2-restart-recovery-lib.sh"
		opencode_v2_restart_verify_health "'"$V2_STATE"'" 0 "agent_deploy"
	' || ok_rc=$?
if [[ "$ok_rc" -eq 0 && ! -e "$ADV_FILE" ]]; then
	_pass "verify-health verifies loopback /api/info PID match and clears prior failure advisory"
else
	_fail "verify-health healthy check failed: rc=$ok_rc adv_exists=$([[ -e "$ADV_FILE" ]] && echo yes || echo no)"
fi

# Missing URL in service.json is treated as unhealthy (never clears failure advisory on PID-only stub).
mv "${V2_STATE}/opencode/service.json" "${V2_STATE}/opencode/service.json.bak"
jq -n --argjson pid "$SRV_PID" '{pid: $pid}' >"${V2_STATE}/opencode/service.json"
no_url_rc=0
HOME="$FAKE_HOME" AIDEVOPS_V2_TOAST_DIR="$TOAST_DIR" AIDEVOPS_ADVISORIES_DIR="$ADV_DIR" \
	AIDEVOPS_OPENCODE_V2_HEALTH_TIMEOUT_SECONDS="0.2" bash -c '
		set -euo pipefail
		source "'"${SCRIPTS_DIR}"'/opencode-v2-restart-recovery-lib.sh"
		opencode_v2_restart_verify_health "'"$V2_STATE"'" 0 "agent_deploy"
	' || no_url_rc=$?
mv "${V2_STATE}/opencode/service.json.bak" "${V2_STATE}/opencode/service.json"
if [[ "$no_url_rc" -ne 0 && -f "$ADV_FILE" ]] && grep -Fq "missing loopback URL" "$ADV_FILE"; then
	_pass "verify-health rejects PID-only service.json without loopback URL"
else
	_fail "verify-health missing-URL rejection failed: rc=$no_url_rc adv='$(cat "$ADV_FILE" 2>/dev/null || true)'"
fi
rm -f "$ADV_FILE"

echo "Test 4: symlink refusal (#aidevops:trust-boundary)"
VICTIM="${SANDBOX}/victim.txt"
printf 'keep-untouched\n' >"$VICTIM"
ln -sf "$VICTIM" "$SNAP_FILE"
ln -sf "$VICTIM" "$ADV_FILE"
HOME="$FAKE_HOME" AIDEVOPS_SESSION_BUS_DIR="$BUS_DIR" AIDEVOPS_ADVISORIES_DIR="$ADV_DIR" \
	AIDEVOPS_V2_TOAST_DIR="$TOAST_DIR" bash -c '
		set -euo pipefail
		source "'"${SCRIPTS_DIR}"'/opencode-v2-restart-recovery-lib.sh"
		opencode_v2_restart_capture_snapshot "'"$SRV_PID"'" "agent_deploy" "'"$V2_STATE"'" >/dev/null
		opencode_v2_restart_record_failure "agent_deploy" "should not overwrite symlink"
	'
if [[ -L "$SNAP_FILE" && -L "$ADV_FILE" && "$(<"$VICTIM")" == "keep-untouched" ]]; then
	_pass "symlinked recovery snapshot and advisory targets are never followed or overwritten"
else
	_fail "symlink trust-boundary violated: victim='$(cat "$VICTIM")'"
fi
rm -f "$SNAP_FILE" "$ADV_FILE"

echo "Test 5: managed restart callers (agent-deploy + deferred bundle) capture snapshot and report failures"
cat >"${FAKE_HOME}/.local/bin/opencode2" <<'SH'
#!/usr/bin/env bash
exit "${FAKE_OPENCODE2_RC:-0}"
SH
chmod +x "${FAKE_HOME}/.local/bin/opencode2"

# Forced post-deploy restart captures snapshot and writes toast+advisory when opencode2 fails.
rm -f "$SNAP_FILE" "$ADV_FILE" "${TOAST_DIR}/toasts.jsonl"
out_deploy_fail=$(
	HOME="$FAKE_HOME" AIDEVOPS_SESSION_BUS_DIR="$BUS_DIR" AIDEVOPS_V2_TOAST_DIR="$TOAST_DIR" \
		AIDEVOPS_ADVISORIES_DIR="$ADV_DIR" AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1 \
		FAKE_OPENCODE2_RC=1 bash -c '
			set -euo pipefail
			print_warning() { printf "WARN: %s\n" "$1"; return 0; }
			print_success() { printf "OK: %s\n" "$1"; return 0; }
			source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
			_restart_opencode_v2_service_after_deploy
		'
)
if [[ -f "$SNAP_FILE" && -f "$ADV_FILE" && -f "${TOAST_DIR}/toasts.jsonl" && "$out_deploy_fail" == *"restart failed"* ]]; then
	_pass "agent-deploy captures pre-restart snapshot and emits toast+advisory on restart failure"
else
	_fail "agent-deploy failure wiring mismatch: out='$out_deploy_fail'"
fi

# Subsequent healthy deferred bundle restart clears advisory and refreshes snapshot.
rm -f "$SNAP_FILE"
HOME="$FAKE_HOME" AIDEVOPS_SESSION_BUS_DIR="$BUS_DIR" AIDEVOPS_V2_TOAST_DIR="$TOAST_DIR" \
	AIDEVOPS_ADVISORIES_DIR="$ADV_DIR" AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1 \
	FAKE_OPENCODE2_RC=0 bash -c '
		set -euo pipefail
		source "'"${SCRIPTS_DIR}"'/opencode-v2-runtime-upgrade-lib.sh"
		opencode_v2_bundle_record_deferral "'"$SRV_PID"'" "busy_sessions" 0 1 "'"$V2_STATE"'"
		opencode_v2_apply_deferred_bundle_restart "'"$V2_STATE"'" >/dev/null
	'
if [[ -f "$SNAP_FILE" && ! -e "$ADV_FILE" ]] && jq -e '.reason == "deferred_bundle_restart"' "$SNAP_FILE" >/dev/null; then
	_pass "deferred bundle restart captures snapshot and clears prior failure advisory when healthy"
else
	_fail "deferred bundle restart wiring mismatch"
fi

echo "Test 6: settings-helper.sh exposes runtime.opencode.auto_resume_interrupted"
SETTINGS_HOME="${SANDBOX}/settings-home"
mkdir -p "${SETTINGS_HOME}/.config/aidevops"
def_val=$(HOME="$SETTINGS_HOME" env -u AIDEVOPS_OPENCODE_V2_AUTO_RESUME_INTERRUPTED bash "${SCRIPTS_DIR}/settings-helper.sh" get runtime.opencode.auto_resume_interrupted)
env_val=$(HOME="$SETTINGS_HOME" AIDEVOPS_OPENCODE_V2_AUTO_RESUME_INTERRUPTED=true bash "${SCRIPTS_DIR}/settings-helper.sh" get runtime.opencode.auto_resume_interrupted)
if [[ "$def_val" == "false" && "$env_val" == "true" ]]; then
	_pass "settings-helper.sh defaults runtime.opencode.auto_resume_interrupted=false and honours env override"
else
	_fail "settings-helper.sh mismatch: def='$def_val' env='$env_val'"
fi

printf '\nOpenCode V2 restart recovery tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
