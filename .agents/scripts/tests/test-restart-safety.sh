#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# End-to-end tests for GH#43690 restart safety:
#   1. Background shells shown in session presence & caught by restart-check (live PTY/child + event)
#   2. All three restart paths (TUI restart helper, agent-deploy, V2 runtime upgrade) skip/defer
#   3. Restart holds: set, block, clear, stale on dead PID, expired TTL, symlink refusal
#   4. Missing or aged (>900s) heartbeat fails closed as unknown (exit 3)
#   5. Clean idle host + verified loopback V2 API passes (exit 0) and restart-guard runs command
#   6. Headless workers (dispatch ledger) and imminent scheduled automations block; pulse poller does not

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${SCRIPTS_DIR}/../.." && pwd)"
RS_HELPER="${SCRIPTS_DIR}/restart-safety-helper.sh"
TUI_HELPER="${SCRIPTS_DIR}/opencode-session-restart-helper.sh"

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
SANDBOX=$(mktemp -d "${TEMP_BASE}/test-restart-safety-XXXXXX")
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
FAKE_BIN="${SANDBOX}/bin"
HOLDS_DIR="${SANDBOX}/holds"
ACTIVITY_DIR="${SANDBOX}/activity"
BUS_DIR="${SANDBOX}/bus"
V2_ROOT="${FAKE_HOME}/.aidevops/runtimes/opencode-v2"
V2_STATE="${V2_ROOT}/state"
LEDGER_DIR="${SANDBOX}/ledger"
SCHED_DIR="${SANDBOX}/scheduled"
LAUNCHD_DIR="${SANDBOX}/launchd"
SYSTEMD_DIR="${SANDBOX}/systemd"
PS_PIDS_FILE="${SANDBOX}/ps-pids"

mkdir -p "$FAKE_HOME/.local/bin" "$FAKE_HOME/.aidevops" "$FAKE_BIN" "$HOLDS_DIR" \
	"$ACTIVITY_DIR" "$BUS_DIR/presence" "$V2_STATE/opencode/pty" "$LEDGER_DIR" \
	"$SCHED_DIR/jobs" "$LAUNCHD_DIR" "$SYSTEMD_DIR"
: >"$PS_PIDS_FILE"

REAL_PS=$(command -v ps)

# Filtered ps wrapper so host workers/sessions outside our sandbox never leak into tests.
cat >"${FAKE_BIN}/ps" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "-axo" || "\${1:-}" == "-eo" ]]; then
	fmt="\${2:-pid=,ppid=,stat=,args=}"
	[[ -s "\${RS_TEST_PS_PIDS_FILE:-}" ]] || exit 0
	pids=\$(tr '\n' ',' <"\$RS_TEST_PS_PIDS_FILE" | sed 's/,\$//')
	[[ -n "\$pids" ]] || exit 0
	exec "${REAL_PS}" -o "\$fmt" -p "\$pids"
fi
exec "${REAL_PS}" "\$@"
EOF
chmod +x "${FAKE_BIN}/ps"

_file_perm() {
	python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$1"
	return $?
}

_wait_child_pid() {
	local parent="$1" child=""
	for _ in $(seq 1 20); do
		child=$("$REAL_PS" -axo pid=,ppid= | awk -v p="$parent" '$2 == p && !found { print $1; found=1 }')
		if [[ -n "$child" ]]; then
			printf '%s\n' "$child"
			return 0
		fi
		sleep 0.1
	done
	return 0
}

_track_ps_pid() {
	printf '%s\n' "$1" >>"$PS_PIDS_FILE"
	return 0
}

_start_idle_proc() {
	local var="$1"
	local fifo="${SANDBOX}/proc-${RANDOM}-${RANDOM}.fifo"
	mkfifo "$fifo"
	bash -c 'trap "exit 0" TERM; exec 3<>"$1"; while :; do read -r -t 1 _ <&3 || true; done' _ "$fifo" &
	local pid=$!
	PIDS_TO_KILL+=("$pid")
	printf -v "$var" '%s' "$pid"
	return 0
}

_rs_env() {
	env HOME="$FAKE_HOME" \
		AIDEVOPS_RESTART_HOLDS_DIR="$HOLDS_DIR" \
		OPENCODE_DB_ACTIVITY_DIR="$ACTIVITY_DIR" \
		AIDEVOPS_SESSION_BUS_DIR="$BUS_DIR" \
		AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT" \
		AIDEVOPS_OPENCODE_V2_STATE_HOME="$V2_STATE" \
		AIDEVOPS_DISPATCH_LEDGER_DIR="$LEDGER_DIR" \
		AIDEVOPS_DEFERRED_JOB_DIR="$SCHED_DIR" \
		AIDEVOPS_RESTART_CHECK_LAUNCHD_DIR="$LAUNCHD_DIR" \
		AIDEVOPS_RESTART_CHECK_SYSTEMD_DIR="$SYSTEMD_DIR" \
		AIDEVOPS_RESTART_CHECK_CRONTAB_FILE="none" \
		AIDEVOPS_RESTART_SAFETY_PS="${FAKE_BIN}/ps" \
		PATH="${FAKE_BIN}:${PATH}" \
		RS_TEST_PS_PIDS_FILE="$PS_PIDS_FILE" \
		"$@"
	return $?
}

# ---------------------------------------------------------------------------
# Verification 5 (baseline): Nothing running -> check passes & guard executes
# ---------------------------------------------------------------------------
echo "Test 1: clean host passes restart-check and allows restart-guard"
rc=0
out=$(_rs_env bash "$RS_HELPER" check --json 2>&1) || rc=$?
if [[ "$rc" -eq 0 ]] && jq -e '.safe == true and .exit_code == 0 and (.blockers | length) == 0 and (.unknowns | length) == 0' <<<"$out" >/dev/null; then
	_pass "clean host returns exit 0 and safe=true JSON"
else
	_fail "clean host check failed: rc=$rc out=$out"
fi

guard_out=$(_rs_env bash "$RS_HELPER" guard --quiet -- printf 'GUARD_RAN\n' 2>&1)
if [[ "$guard_out" == "GUARD_RAN" ]]; then
	_pass "restart-guard executes command when host is safe"
else
	_fail "restart-guard failed when safe: out='$guard_out'"
fi

# ---------------------------------------------------------------------------
# Verification 3: Restart holds (set, block, guard refuse, clear, stale, expired, symlink)
# ---------------------------------------------------------------------------
echo "Test 2: restart holds lifecycle and trust boundaries"
_start_idle_proc HOLDER_PID
hold_id=$(_rs_env bash "$RS_HELPER" hold set --reason "production deploy" --ttl 1h --pid "$HOLDER_PID" --session "ses_deploy1")
if [[ -n "$hold_id" && -f "${HOLDS_DIR}/${hold_id}.json" ]]; then
	_pass "restart-hold set creates hold file with ID ${hold_id}"
else
	_fail "restart-hold set failed: id='$hold_id'"
fi

# Check permissions (0700 dir, 0600 file).
dir_perm=$(_file_perm "$HOLDS_DIR")
file_perm=$(_file_perm "${HOLDS_DIR}/${hold_id}.json")
if [[ "$dir_perm" == "700" && "$file_perm" == "600" ]]; then
	_pass "restart-hold enforces 0700 dir and 0600 file permissions"
else
	_fail "restart-hold permissions mismatch: dir=$dir_perm file=$file_perm"
fi

rc=0
out=$(_rs_env bash "$RS_HELPER" check 2>&1) || rc=$?
if [[ "$rc" -eq 2 && "$out" == *"production deploy"* && "$out" == *"$hold_id"* ]]; then
	_pass "active hold blocks restart-check (exit 2) and reports reason"
else
	_fail "active hold check mismatch: rc=$rc out='$out'"
fi

rc=0
guard_blocked=$(_rs_env bash "$RS_HELPER" guard -- printf 'SHOULD_NOT_RUN\n' 2>&1) || rc=$?
if [[ "$rc" -eq 2 && "$guard_blocked" != *"SHOULD_NOT_RUN"* ]]; then
	_pass "restart-guard refuses command while active hold exists"
else
	_fail "restart-guard did not block on active hold: rc=$rc out='$guard_blocked'"
fi

_rs_env bash "$RS_HELPER" hold clear "$hold_id" >/dev/null
rc=0
_rs_env bash "$RS_HELPER" check --quiet || rc=$?
if [[ "$rc" -eq 0 ]]; then
	_pass "clearing hold restores restart-check exit 0"
else
	_fail "restart-check failed after clearing hold: rc=$rc"
fi

# Kill holder without clearing -> stale hold reported, does NOT deadlock.
_start_idle_proc DEAD_HOLDER_PID
stale_id=$(_rs_env bash "$RS_HELPER" hold set --name "deploy-crashed" --reason "crashed deploy" --ttl 1h --pid "$DEAD_HOLDER_PID")
kill "$DEAD_HOLDER_PID" 2>/dev/null || true
wait "$DEAD_HOLDER_PID" 2>/dev/null || true
list_out=$(_rs_env bash "$RS_HELPER" hold list)
rc=0
check_stale=$(_rs_env bash "$RS_HELPER" check 2>&1) || rc=$?
if [[ "$rc" -eq 0 && "$list_out" == *"[stale] ${stale_id}"* && "$list_out" == *"process_dead"* && "$check_stale" == *"stale hold ${stale_id}"* ]]; then
	_pass "dead holder is reported as stale and does not deadlock restart-check"
else
	_fail "stale hold mismatch: rc=$rc list='$list_out' check='$check_stale'"
fi

_rs_env bash "$RS_HELPER" hold clear --all-stale >/dev/null
if [[ ! -e "${HOLDS_DIR}/${stale_id}.json" ]]; then
	_pass "restart-hold clear --all-stale cleans stale hold file"
else
	_fail "clear --all-stale left stale hold behind"
fi

# Expired hold does not block.
exp_id=$(_rs_env AIDEVOPS_RESTART_SAFETY_NOW_EPOCH=1700000000 bash "$RS_HELPER" hold set --name "short-hold" --reason "brief migration" --ttl 60s --pid "$HOLDER_PID")
rc=0
exp_list=$(_rs_env AIDEVOPS_RESTART_SAFETY_NOW_EPOCH=1700000120 bash "$RS_HELPER" hold list)
_rs_env AIDEVOPS_RESTART_SAFETY_NOW_EPOCH=1700000120 bash "$RS_HELPER" check --quiet || rc=$?
if [[ "$rc" -eq 0 && "$exp_list" == *"[expired] ${exp_id}"* ]]; then
	_pass "expired hold reports [expired] and does not block"
else
	_fail "expired hold mismatch: rc=$rc list='$exp_list'"
fi
_rs_env AIDEVOPS_RESTART_SAFETY_NOW_EPOCH=1700000120 bash "$RS_HELPER" hold clear --all-stale >/dev/null

# Symlinked hold file fails closed (exit 3 unknown) and is never followed.
printf '{"id":"evil","reason":"x","pid":%s,"expires_epoch":9999999999}\n' "$HOLDER_PID" >"${SANDBOX}/outside-hold.json"
ln -s "${SANDBOX}/outside-hold.json" "${HOLDS_DIR}/evil-link.json"
rc=0
sym_out=$(_rs_env bash "$RS_HELPER" check 2>&1) || rc=$?
if [[ "$rc" -eq 3 && "$sym_out" == *"symlink_refused"* ]]; then
	_pass "symlinked hold file fails closed as unknown (exit 3)"
else
	_fail "symlinked hold check mismatch: rc=$rc out='$sym_out'"
fi
rm -f "${HOLDS_DIR}/evil-link.json"

# ---------------------------------------------------------------------------
# Verification 1 & 2: Background shell (presence + live child + PTY daemon)
# blocks restart-check and all three restart paths
# ---------------------------------------------------------------------------
echo "Test 3: background shell in idle session blocks restart-check and all restart paths"
# Spawn a fake idle TUI that owns a real background `sleep 30` child.
TUI_BG_FIFO="${SANDBOX}/tui-bg.fifo"
mkfifo "$TUI_BG_FIFO"
bash -c 'exec -a opencode bash -c "trap \"exit 0\" TERM; sleep 30 & exec 3<>\"\$1\"; while :; do read -r -t 1 _ <&3 || true; done" _ "$1"' _ "$TUI_BG_FIFO" &
TUI_WITH_BG_PID=$!
PIDS_TO_KILL+=("$TUI_WITH_BG_PID")
BG_CHILD_PID=$(_wait_child_pid "$TUI_WITH_BG_PID")
[[ -n "$BG_CHILD_PID" ]] && PIDS_TO_KILL+=("$BG_CHILD_PID")
_track_ps_pid "$TUI_WITH_BG_PID"
[[ -n "$BG_CHILD_PID" ]] && _track_ps_pid "$BG_CHILD_PID"

tok_tui="ps:$(LC_ALL=C TZ=UTC "$REAL_PS" -o lstart= -p "$TUI_WITH_BG_PID" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
now_s=$(date +%s)
jq -nc --argjson pid "$TUI_WITH_BG_PID" --arg tok "$tok_tui" --argjson last "$((now_s - 1000))" \
	'{v: 1, session_id: "ses_bg_deploy", handle: "proj-deploy", pid: $pid, start_token: $tok,
	  kind: "tui", messageable: true, directory: "/tmp", status: "idle", background_jobs: 1,
	  last_activity_epoch: $last, updated_epoch: $last}' >"${BUS_DIR}/presence/ses_bg_deploy.json"

rc=0
bg_check=$(_rs_env bash "$RS_HELPER" check 2>&1) || rc=$?
if [[ "$rc" -eq 2 && "$bg_check" == *"1 background job(s)"* && "$bg_check" == *"ses_bg_deploy"* && "$bg_check" == *"sleep"* ]]; then
	_pass "restart-check fails (exit 2) and names both presence background_jobs and live child sleep"
else
	_fail "background shell restart-check mismatch: rc=$rc out='$bg_check'"
fi

# opencode-session-restart-helper.sh must classify this TUI as busy and refuse to stop it.
TUI_CONF="${SANDBOX}/tui-host.conf"
printf 'allow_unattended=true\n' >"$TUI_CONF"
inv_bg=$(_rs_env OPENCODE_DB_PATH="${SANDBOX}/no.db" OPENCODE_RESTART_STATE_DIR="${SANDBOX}/tui-state" \
	OPENCODE_RESTART_PS="${FAKE_BIN}/ps" OPENCODE_RESTART_HOST_CONF="$TUI_CONF" \
	bash "$TUI_HELPER" inventory --json </dev/null)
rc=0
_rs_env OPENCODE_DB_PATH="${SANDBOX}/no.db" OPENCODE_RESTART_STATE_DIR="${SANDBOX}/tui-state" \
	OPENCODE_RESTART_PS="${FAKE_BIN}/ps" OPENCODE_RESTART_HOST_CONF="$TUI_CONF" \
	OPENCODE_RESTART_WAIT_TIMEOUT=1 OPENCODE_RESTART_POLL=1 \
	bash "$TUI_HELPER" stop --yes --all </dev/null >/dev/null 2>&1 || rc=$?
if [[ "$rc" -eq 2 ]] && [[ "$(jq -r '.[0].status' <<<"$inv_bg")" == "busy" ]] && kill -0 "$TUI_WITH_BG_PID" 2>/dev/null; then
	_pass "opencode-session-restart-helper marks background-shell TUI busy and skips stopping it"
else
	_fail "TUI restart helper did not skip background-shell TUI: rc=$rc inv='$inv_bg'"
fi

rm -f "${BUS_DIR}/presence/ses_bg_deploy.json"
kill "$BG_CHILD_PID" "$TUI_WITH_BG_PID" 2>/dev/null || true
wait "$BG_CHILD_PID" "$TUI_WITH_BG_PID" 2>/dev/null || true
: >"$PS_PIDS_FILE"

# ---------------------------------------------------------------------------
# Verification 4 & 5: V2 service heartbeat missing/stale -> unknown (exit 3),
# live loopback HTTP V2 API probe (idle vs active shell vs child process)
# ---------------------------------------------------------------------------
echo "Test 4: V2 service fail-closed unknown heartbeat + real loopback HTTP service_idle()"
PORT_FILE="${SANDBOX}/v2-api.port"
MODE_FILE="${SANDBOX}/v2-api.mode"
printf 'idle\n' >"$MODE_FILE"

python3 - "$PORT_FILE" "$MODE_FILE" <<'PY' &
import base64, http.server, json, os, sys
port_file, mode_file = sys.argv[1], sys.argv[2]
expected_auth = "Basic " + base64.b64encode(b"opencode:secret123").decode("ascii")
my_pid = os.getpid()

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_GET(self):
        if self.headers.get("Authorization") != expected_auth:
            self.send_response(401)
            self.end_headers()
            return
        mode = open(mode_file, "r", encoding="utf-8").read().strip()
        if self.path == "/api/info":
            body = {"pid": my_pid}
        elif self.path == "/api/session/active":
            body = {"data": {"ses_self": True} if mode == "self_active" else {}}
        elif self.path == "/api/experimental/job":
            body = {"data": [{"id": "j1", "status": "running"}] if mode == "job_running" else []}
        elif self.path == "/api/shell":
            body = {"data": [{"id": "sh1", "status": "running"}] if mode == "shell_running" else []}
        else:
            self.send_response(404)
            self.end_headers()
            return
        payload = json.dumps(body).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

srv = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w", encoding="utf-8") as fh:
    fh.write(str(srv.server_address[1]))
srv.serve_forever()
PY
V2_HTTP_PID=$!
PIDS_TO_KILL+=("$V2_HTTP_PID")
for _ in $(seq 1 40); do
	[[ -s "$PORT_FILE" ]] && break
	sleep 0.1
done
V2_HTTP_PORT=$(<"$PORT_FILE")
_track_ps_pid "$V2_HTTP_PID"
printf '{"pid":%s,"url":"http://127.0.0.1:%s","password":"secret123"}\n' "$V2_HTTP_PID" "$V2_HTTP_PORT" >"${V2_STATE}/opencode/service.json"

# 4a. Missing heartbeat -> exit 3 (UNKNOWN).
rc=0
miss_out=$(_rs_env bash "$RS_HELPER" check 2>&1) || rc=$?
if [[ "$rc" -eq 3 && "$miss_out" == *"UNKNOWN"* && "$miss_out" == *"no fresh activity heartbeat"* ]]; then
	_pass "missing heartbeat for live V2 service reports UNKNOWN (exit 3)"
else
	_fail "missing heartbeat mismatch: rc=$rc out='$miss_out'"
fi

# 4b. Aged (>900s) heartbeat -> exit 3 (UNKNOWN) + upgrade lib returns unknown.
now_s=$(date +%s)
printf '{"pid":%s,"busy_sessions":0,"background_jobs":0,"last_activity_epoch":%s,"updated_epoch":%s}\n' \
	"$V2_HTTP_PID" "$((now_s - 2000))" "$((now_s - 1200))" >"${ACTIVITY_DIR}/${V2_HTTP_PID}-svc.json"
rc=0
stale_hb_out=$(_rs_env bash "$RS_HELPER" check 2>&1) || rc=$?
if [[ "$rc" -eq 3 && "$stale_hb_out" == *"stale"* ]]; then
	_pass "aged (>900s) heartbeat reports UNKNOWN (exit 3)"
else
	_fail "aged heartbeat mismatch: rc=$rc out='$stale_hb_out'"
fi

busy_rc=0
busy_val=$(_rs_env bash -c 'source "'"${SCRIPTS_DIR}"'/opencode-v2-runtime-upgrade-lib.sh"; _opencode_v2_upgrade_busy_sessions "'"$V2_HTTP_PID"'"') || busy_rc=$?
if [[ "$busy_rc" -ne 0 && "$busy_val" == "unknown" ]]; then
	_pass "_opencode_v2_upgrade_busy_sessions prints unknown and returns non-zero on stale heartbeat"
else
	_fail "_opencode_v2_upgrade_busy_sessions mismatch: rc=$busy_rc val='$busy_val'"
fi

# 4c. Fresh idle heartbeat + idle V2 HTTP API -> exit 0 (SAFE).
hb_start=""
if [[ -r "/proc/${V2_HTTP_PID}/stat" ]]; then
	hb_start=$(python3 -c 'import sys; print(open(sys.argv[1]).read().rsplit(")", 1)[1].split()[19])' "/proc/${V2_HTTP_PID}/stat")
fi
printf '{"pid":%s,"process_start_token":"%s","busy_sessions":0,"background_jobs":0,"last_activity_epoch":%s,"updated_epoch":%s}\n' \
	"$V2_HTTP_PID" "$hb_start" "$((now_s - 300))" "$now_s" >"${ACTIVITY_DIR}/${V2_HTTP_PID}-svc.json"
rc=0
idle_v2_out=$(_rs_env bash "$RS_HELPER" check 2>&1) || rc=$?
if [[ "$rc" -eq 0 && "$idle_v2_out" == *"SAFE"* ]]; then
	_pass "fresh idle heartbeat + idle V2 loopback API passes restart-check (exit 0)"
else
	_fail "idle V2 check mismatch: rc=$rc out='$idle_v2_out'"
fi

# 4d. /api/shell running shell blocks service_idle() and restart-check (exit 2).
printf 'shell_running\n' >"$MODE_FILE"
rc=0
shell_out=$(_rs_env bash "$RS_HELPER" check 2>&1) || rc=$?
if [[ "$rc" -eq 2 && "$shell_out" == *"v2_service_active"* ]]; then
	_pass "running /api/shell blocks service_idle() and restart-check (exit 2)"
else
	_fail "/api/shell check mismatch: rc=$rc out='$shell_out'"
fi

# 4e. /api/experimental/job running job blocks service_idle().
printf 'job_running\n' >"$MODE_FILE"
rc=0
_rs_env bash "$RS_HELPER" check --quiet || rc=$?
if [[ "$rc" -eq 2 ]]; then
	_pass "running /api/experimental/job blocks restart-check (exit 2)"
else
	_fail "/api/experimental/job check mismatch: rc=$rc"
fi

# 4f. --exclude-self ignores only caller's active model turn, not other work.
printf 'self_active\n' >"$MODE_FILE"
rc=0
_rs_env OPENCODE_SESSION_ID="ses_self" bash "$RS_HELPER" check --quiet || rc=$?
rc_excl=0
_rs_env OPENCODE_SESSION_ID="ses_self" bash "$RS_HELPER" check --quiet --exclude-self || rc_excl=$?
if [[ "$rc" -eq 2 && "$rc_excl" -eq 0 ]]; then
	_pass "--exclude-self allows only caller's own active model turn while default check blocks"
else
	_fail "--exclude-self mismatch: default_rc=$rc excl_rc=$rc_excl"
fi

# 4g. Live opencode-pty daemon child (even with 0 connected clients & idle API) blocks restart-check and V2 upgrade guard.
printf 'idle\n' >"$MODE_FILE"
PTY_FIFO="${SANDBOX}/pty-daemon.fifo"
mkfifo "$PTY_FIFO"
bash -c 'exec -a opencode-pty bash -c "trap \"exit 0\" TERM; sleep 30 & exec 3<>\"\$1\"; while :; do read -r -t 1 _ <&3 || true; done" _ "$@"' _ "$PTY_FIFO" daemon --runtime-dir "${V2_STATE}/opencode/pty" --name test-pty &
FAKE_PTY_PID=$!
PIDS_TO_KILL+=("$FAKE_PTY_PID")
FAKE_PTY_CHILD=$(_wait_child_pid "$FAKE_PTY_PID")
[[ -n "$FAKE_PTY_CHILD" ]] && PIDS_TO_KILL+=("$FAKE_PTY_CHILD")
_track_ps_pid "$FAKE_PTY_PID"
[[ -n "$FAKE_PTY_CHILD" ]] && _track_ps_pid "$FAKE_PTY_CHILD"
rc=0
pty_out=$(_rs_env bash "$RS_HELPER" check 2>&1) || rc=$?
if [[ "$rc" -eq 2 && "$pty_out" == *"pty_child"* && "$pty_out" == *"sleep"* ]]; then
	_pass "opencode-pty daemon child background shell blocks restart-check (exit 2) even when API is idle"
else
	_fail "opencode-pty child check mismatch: rc=$rc out='$pty_out'"
fi

upg_rc=0
_rs_env bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/opencode-v2-runtime-upgrade-lib.sh"
	_opencode_v2_upgrade_check_safety 1 "'"$V2_HTTP_PID"'" "'"${V2_STATE}"'/opencode/service.json" "'"${SANDBOX}"'/no.db" "2.6.6" "2.6.7" ""
' >/dev/null 2>&1 || upg_rc=$?
if [[ "$upg_rc" -eq 2 ]]; then
	_pass "_opencode_v2_upgrade_check_safety defers (exit 2) when opencode-pty owns a live background shell"
else
	_fail "_opencode_v2_upgrade_check_safety did not defer on opencode-pty child: rc=$upg_rc"
fi
kill "$FAKE_PTY_CHILD" "$FAKE_PTY_PID" 2>/dev/null || true
wait "$FAKE_PTY_CHILD" "$FAKE_PTY_PID" 2>/dev/null || true

# 4h. Active restart hold blocks V2 upgrade check_safety and agent-deploy restart.
v2_hold_id=$(_rs_env bash "$RS_HELPER" hold set --reason "db migration" --ttl 1h --pid "$HOLDER_PID")
upg_hold_rc=0
_rs_env bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/opencode-v2-runtime-upgrade-lib.sh"
	_opencode_v2_upgrade_check_safety 1 "'"$V2_HTTP_PID"'" "'"${V2_STATE}"'/opencode/service.json" "'"${SANDBOX}"'/no.db" "2.6.6" "2.6.7" ""
' >/dev/null 2>&1 || upg_hold_rc=$?
deploy_hold_out=$(_rs_env bash -c '
	set -euo pipefail
	print_warning() { printf "WARN: %s\n" "$1"; return 0; }
	print_success() { printf "OK: %s\n" "$1"; return 0; }
	source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
	_restart_opencode_v2_service_after_deploy
')
if [[ "$upg_hold_rc" -eq 2 && "$deploy_hold_out" == *"db migration"* && "$deploy_hold_out" == *"deferring"* ]]; then
	_pass "active restart hold defers both V2 upgrade and agent-deploy restart paths"
else
	_fail "active hold deferral mismatch: upg_rc=$upg_hold_rc deploy='$deploy_hold_out'"
fi
_rs_env bash "$RS_HELPER" hold clear "$v2_hold_id" >/dev/null

# Clean up V2 service fixture for Test 5.
printf 'idle\n' >"$MODE_FILE"
rm -f "${V2_STATE}/opencode/service.json" "${ACTIVITY_DIR}/${V2_HTTP_PID}-svc.json"
kill "$V2_HTTP_PID" 2>/dev/null || true
wait "$V2_HTTP_PID" 2>/dev/null || true
: >"$PS_PIDS_FILE"

# ---------------------------------------------------------------------------
# Test 5: Headless workers (dispatch ledger) + imminent scheduled automations
# ---------------------------------------------------------------------------
echo "Test 5: headless workers and imminent scheduled automations block; pulse poller does not"
_start_idle_proc WORKER_PID
tok_worker=$(
	# shellcheck source=../shared-constants.sh
	source "${RS_HELPER%/*}/shared-constants.sh"
	_process_start_token "$WORKER_PID"
)
jq -nc --argjson pid "$WORKER_PID" --arg tok "$tok_worker" --argjson exp "$((now_s + 3600))" \
	'{session_key:"issue-999",repo_slug:"owner/repo",issue_number:"999",pid:$pid,owner_process_start:$tok,status:"in-flight",lease_phase:"ready",lease_expires_at:$exp}' \
	>"${LEDGER_DIR}/dispatch-ledger.jsonl"
rc=0
wk_out=$(_rs_env bash "$RS_HELPER" check 2>&1) || rc=$?
if [[ "$rc" -eq 2 && "$wk_out" == *"headless_worker"* && "$wk_out" == *"issue-999"* ]]; then
	_pass "live in-flight headless worker in dispatch ledger blocks restart-check"
else
	_fail "headless worker check mismatch: rc=$rc out='$wk_out'"
fi
rm -f "${LEDGER_DIR}/dispatch-ledger.jsonl"

# Deferred one-shot job due in 5 minutes blocks (real queued/due_epoch schema).
jq -nc --argjson due_epoch "$((now_s + 300))" \
	'{id:"job-deploy",name:"nightly-deploy",status:"queued",due_epoch:$due_epoch}' \
	>"${SCHED_DIR}/jobs/job-deploy.json"
rc=0
auto_out=$(_rs_env AIDEVOPS_RESTART_SAFETY_NOW_EPOCH="$now_s" bash "$RS_HELPER" check --window 15 2>&1) || rc=$?
if [[ "$rc" -eq 2 && "$auto_out" == *"automation_due"* && "$auto_out" == *"nightly-deploy"* ]]; then
	_pass "imminent deferred job due within window blocks restart-check"
else
	_fail "imminent deferred job mismatch: rc=$rc out='$auto_out'"
fi
rm -f "${SCHED_DIR}/jobs/job-deploy.json"

# High-frequency pulse launchd plist must NOT false-block; calendar routine due soon MUST block.
cat >"${LAUNCHD_DIR}/sh.aidevops.pulse.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>sh.aidevops.pulse</string>
  <key>StartInterval</key><integer>120</integer>
</dict></plist>
EOF
rc=0
_rs_env AIDEVOPS_RESTART_SAFETY_NOW_EPOCH="$now_s" bash "$RS_HELPER" check --quiet --window 15 || rc=$?
if [[ "$rc" -eq 0 ]]; then
	_pass "high-frequency sh.aidevops.pulse poller does not false-block restart-check"
else
	_fail "pulse poller unexpectedly blocked restart-check: rc=$rc"
fi

# Calendar routine scheduled 5 minutes from fixed epoch (2026-12-24 12:00 local).
due_parts=$(python3 -c 'import datetime; dt=datetime.datetime(2026,12,24,12,0,0); print(int(dt.timestamp()), dt.month, dt.day, dt.hour, 5)')
read -r fixed_now cal_mon cal_day cal_hr cal_min <<<"$due_parts"
cat >"${LAUNCHD_DIR}/sh.aidevops.routine-backup.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>sh.aidevops.routine-backup</string>
  <key>StartCalendarInterval</key><dict>
    <key>Month</key><integer>${cal_mon}</integer>
    <key>Day</key><integer>${cal_day}</integer>
    <key>Hour</key><integer>${cal_hr}</integer>
    <key>Minute</key><integer>${cal_min}</integer>
  </dict>
</dict></plist>
EOF
rc=0
cal_out=$(_rs_env AIDEVOPS_RESTART_SAFETY_NOW_EPOCH="$fixed_now" bash "$RS_HELPER" check --window 15 2>&1) || rc=$?
if [[ "$rc" -eq 2 && "$cal_out" == *"sh.aidevops.routine-backup"* ]]; then
	_pass "calendar-scheduled launchd routine due within window blocks restart-check"
else
	_fail "calendar launchd routine check mismatch: rc=$rc out='$cal_out'"
fi
rm -f "${LAUNCHD_DIR}/sh.aidevops.routine-backup.plist"

# ---------------------------------------------------------------------------
# Test 6: aidevops.sh CLI dispatch wiring
# ---------------------------------------------------------------------------
echo "Test 6: aidevops.sh dispatches restart-check and restart-hold"
cli_out=$(_rs_env AIDEVOPS_AGENTS_DIR="${REPO_ROOT}/.agents" bash "${REPO_ROOT}/aidevops.sh" restart-check 2>&1)
if [[ "$cli_out" == *"SAFE: host restart check passed"* ]]; then
	_pass "aidevops.sh restart-check dispatches cleanly"
else
	_fail "aidevops.sh restart-check mismatch: out='$cli_out'"
fi

echo ""
echo "Restart safety tests: ${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
