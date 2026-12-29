#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# Regression tests for OpenCode 2 launcher/Tabby handoff, idle-deferred V2
# service restart, and V2 OAuth pool readiness UX (GH#35902).

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="${SCRIPT_DIR}/.."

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

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

FAKE_HOME="${SANDBOX}/home"
FAKE_BIN="${SANDBOX}/bin"
PROJECT_DIR="${SANDBOX}/project"
mkdir -p "${FAKE_HOME}/.local/bin" "${FAKE_BIN}" "${PROJECT_DIR}"

cat >"${FAKE_BIN}/opencode" <<'SH'
#!/usr/bin/env bash
echo "1.19.6"
exit 0
SH
cat >"${FAKE_HOME}/.local/bin/opencode2" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == "service" && "${2:-}" == "restart" ]]; then
	printf 'restarted\n' >>"${V2_RESTART_LOG:-/dev/null}"
	exit 0
fi
echo "opencode v2.4.6"
exit 0
SH
chmod +x "${FAKE_BIN}/opencode" "${FAKE_HOME}/.local/bin/opencode2"

V2_ROOT="${FAKE_HOME}/.aidevops/runtimes/opencode-v2"

# 1a. GH#42406: default V2 profile with unconfigured V2 auth/model falls back to V1
#     instead of launching opencode2 with a free default model.
out_fallback=$(env -u AIDEVOPS_OPENCODE_PROFILE \
	-u ANTHROPIC_API_KEY -u OPENAI_API_KEY -u OPENROUTER_API_KEY \
	-u GEMINI_API_KEY -u GOOGLE_GENERATIVE_AI_API_KEY -u XAI_API_KEY -u DEEPSEEK_API_KEY \
	HOME="$FAKE_HOME" PATH="${FAKE_HOME}/.local/bin:${FAKE_BIN}:${PATH}" \
	bash "${SCRIPTS_DIR}/opencode-launcher-helper.sh" --dir "$PROJECT_DIR" --dry-run 2>&1)
if [[ "$out_fallback" == *"AIDEVOPS_OPENCODE_ISOLATED_DB=1"* && "$out_fallback" != *"${FAKE_HOME}/.local/bin/opencode2"* && "$out_fallback" == *"OpenCode V2 not ready"* ]]; then
	_pass "launcher --dry-run falls back to V1 with notice when default V2 has no auth/model"
else
	_fail "launcher unconfigured V2 fallback mismatch: $out_fallback"
fi

# 1b. Explicit AIDEVOPS_OPENCODE_PROFILE=v2 still launches opencode2 even before configuration
out_explicit_v2=$(env -u ANTHROPIC_API_KEY -u OPENAI_API_KEY -u OPENROUTER_API_KEY \
	-u GEMINI_API_KEY -u GOOGLE_GENERATIVE_AI_API_KEY -u XAI_API_KEY -u DEEPSEEK_API_KEY \
	AIDEVOPS_OPENCODE_PROFILE="v2" HOME="$FAKE_HOME" PATH="${FAKE_HOME}/.local/bin:${FAKE_BIN}:${PATH}" \
	bash "${SCRIPTS_DIR}/opencode-launcher-helper.sh" --dir "$PROJECT_DIR" --dry-run 2>&1)
if [[ "$out_explicit_v2" == *"opencode2"* && "$out_explicit_v2" != *"AIDEVOPS_OPENCODE_ISOLATED_DB=1"* ]]; then
	_pass "launcher --dry-run honors explicit AIDEVOPS_OPENCODE_PROFILE=v2 even when unconfigured"
else
	_fail "launcher explicit V2 override mismatch: $out_explicit_v2"
fi

# 1c. Launcher dry-run under default (v2) profile hands off to opencode2 once V2 auth + model exist,
#     even when a legacy V1 opencode-service.json exists with route_new=true
mkdir -p "${FAKE_HOME}/.config/aidevops" "${V2_ROOT}/auth" "${V2_ROOT}/config/opencode"
printf '{"providers":{"anthropic":{"accounts":[{"email":"a@example.com","enabled":true}]}}}\n' >"${V2_ROOT}/auth/oauth-pool.json"
printf '{"model":"anthropic/claude-opus-5-5"}\n' >"${V2_ROOT}/config/opencode/opencode.json"
printf '{"enabled":true,"route_new":true,"port":49036}\n' >"${FAKE_HOME}/.config/aidevops/opencode-service.json"
out_v2=$(env -u AIDEVOPS_OPENCODE_PROFILE HOME="$FAKE_HOME" PATH="${FAKE_HOME}/.local/bin:${FAKE_BIN}:${PATH}" \
	bash "${SCRIPTS_DIR}/opencode-launcher-helper.sh" --dir "$PROJECT_DIR" --dry-run 2>&1)
if [[ "$out_v2" == *"opencode2"* && "$out_v2" != *"AIDEVOPS_OPENCODE_ISOLATED_DB=1"* && "$out_v2" != *"opencode attach"* ]]; then
	_pass "launcher --dry-run hands off to opencode2 by default once V2 auth and model are configured"
else
	_fail "launcher default V2 dry-run mismatch: $out_v2"
fi

out_tabby=$(env -u AIDEVOPS_OPENCODE_PROFILE HOME="$FAKE_HOME" PATH="${FAKE_HOME}/.local/bin:${FAKE_BIN}:${PATH}" \
	AIDEVOPS_TABBY_LOGIN_SHELL="/bin/bash" SHELL="/bin/bash" \
	bash "${SCRIPTS_DIR}/opencode-launcher-helper.sh" --dir "$PROJECT_DIR" --tabby-shell --dry-run -- --auto --agent Build+ 2>&1)
if [[ "$out_tabby" == *"AIDEVOPS_TABBY_V2_RECOVERY=1"* && "$out_tabby" == *"opencode2"* && "$out_tabby" == *"--auto"* && "$out_tabby" != *"--agent"* && "$out_tabby" != *"Build+"* && "$out_tabby" == *"exec /bin/bash -l"* ]]; then
	_pass "launcher --tabby-shell --dry-run preserves Tabby V2 recovery, strips V1 --agent, and keeps --auto"
else
	_fail "launcher V2 Tabby dry-run mismatch: $out_tabby"
fi

# 2. Launcher dry-run under explicit V1 rollback keeps isolated V1 storage
rm -f "${FAKE_HOME}/.config/aidevops/opencode-service.json" "${V2_ROOT}/auth/oauth-pool.json" "${V2_ROOT}/config/opencode/opencode.json"
out_v1=$(HOME="$FAKE_HOME" PATH="${FAKE_HOME}/.local/bin:${FAKE_BIN}:${PATH}" \
	AIDEVOPS_OPENCODE_PROFILE="v1" \
	bash "${SCRIPTS_DIR}/opencode-launcher-helper.sh" --dir "$PROJECT_DIR" --dry-run 2>&1)
if [[ "$out_v1" == *"AIDEVOPS_OPENCODE_ISOLATED_DB=1"* && "$out_v1" != *"opencode2"* ]]; then
	_pass "launcher --dry-run preserves V1 isolated DB when profile is v1"
else
	_fail "launcher V1 dry-run mismatch: $out_v1"
fi

# 3. Idle-deferred V2 service restart in agent-deploy.sh
ACTIVITY_DIR="${SANDBOX}/activity"
RESTART_LOG="${SANDBOX}/restarts.log"
PROBE_IDLE="${SANDBOX}/probe-idle-basic.sh"
printf '#!/usr/bin/env bash\nexit 0\n' >"$PROBE_IDLE"
chmod +x "$PROBE_IDLE"
mkdir -p "${V2_ROOT}/state/opencode" "$ACTIVITY_DIR"
sleep 30 &
DUMMY_PID=$!
trap 'kill "$DUMMY_PID" 2>/dev/null || true; rm -rf "$SANDBOX"' EXIT
printf '{"pid":%s}\n' "$DUMMY_PID" >"${V2_ROOT}/state/opencode/service.json"
now_s=$(date +%s)
printf '{"pid":%s,"busy_sessions":2,"updated_epoch":%s}\n' "$DUMMY_PID" "$now_s" >"${ACTIVITY_DIR}/${DUMMY_PID}-svc.json"

out_busy=$(HOME="$FAKE_HOME" OPENCODE_DB_ACTIVITY_DIR="$ACTIVITY_DIR" V2_RESTART_LOG="$RESTART_LOG" bash -c '
	set -euo pipefail
	print_warning() { printf "WARN: %s\n" "$1"; return 0; }
	print_success() { printf "OK: %s\n" "$1"; return 0; }
	source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
	_restart_opencode_v2_service_after_deploy
')
if [[ "$out_busy" == *"has 2 busy session(s); deferring restart"* && ! -s "$RESTART_LOG" ]]; then
	_pass "agent-deploy defers V2 service restart when busy_sessions > 0"
else
	_fail "agent-deploy busy deferral mismatch: out='$out_busy' log='$(cat "$RESTART_LOG" 2>/dev/null || true)'"
fi

# Force override restarts even while busy
out_force=$(HOME="$FAKE_HOME" OPENCODE_DB_ACTIVITY_DIR="$ACTIVITY_DIR" \
	OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$PROBE_IDLE" V2_RESTART_LOG="$RESTART_LOG" \
	AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1 bash -c '
	set -euo pipefail
	print_warning() { printf "WARN: %s\n" "$1"; return 0; }
	print_success() { printf "OK: %s\n" "$1"; return 0; }
	source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
	_restart_opencode_v2_service_after_deploy
')
if [[ "$out_force" == *"Restarted OpenCode V2 background service"* && "$(wc -l <"$RESTART_LOG" | tr -d ' ')" == "1" ]]; then
	_pass "agent-deploy honours AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1"
else
	_fail "agent-deploy force restart mismatch: out='$out_force'"
fi

# Missing or stale heartbeat fails closed even when zero clients are connected (GH#43690)
out_missing_hb=$(HOME="$FAKE_HOME" OPENCODE_DB_ACTIVITY_DIR="${SANDBOX}/missing-activity" \
	OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$PROBE_IDLE" V2_RESTART_LOG="$RESTART_LOG" bash -c '
	set -euo pipefail
	print_warning() { printf "WARN: %s\n" "$1"; return 0; }
	print_success() { printf "OK: %s\n" "$1"; return 0; }
	source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
	_restart_opencode_v2_service_after_deploy
')
if [[ "$out_missing_hb" == *"heartbeat is unknown"* && "$(wc -l <"$RESTART_LOG" | tr -d ' ')" == "1" ]]; then
	_pass "agent-deploy fails closed when heartbeat directory is missing (GH#43690)"
else
	_fail "agent-deploy missing-heartbeat deferral mismatch: out='$out_missing_hb'"
fi

printf '{"pid":%s,"busy_sessions":0,"background_jobs":1,"updated_epoch":%s}\n' "$DUMMY_PID" "$now_s" >"${ACTIVITY_DIR}/${DUMMY_PID}-svc.json"
out_bg_job=$(HOME="$FAKE_HOME" OPENCODE_DB_ACTIVITY_DIR="$ACTIVITY_DIR" \
	OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$PROBE_IDLE" V2_RESTART_LOG="$RESTART_LOG" bash -c '
	set -euo pipefail
	print_warning() { printf "WARN: %s\n" "$1"; return 0; }
	print_success() { printf "OK: %s\n" "$1"; return 0; }
	source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
	_restart_opencode_v2_service_after_deploy
')
if [[ "$out_bg_job" == *"1 background job(s); deferring restart"* && "$(wc -l <"$RESTART_LOG" | tr -d ' ')" == "1" ]]; then
	_pass "agent-deploy defers V2 service restart when background_jobs > 0 (GH#43690)"
else
	_fail "agent-deploy background_jobs deferral mismatch: out='$out_bg_job'"
fi

# Idle heartbeat with verified idle API probe allows automatic restart
printf '{"pid":%s,"busy_sessions":0,"background_jobs":0,"updated_epoch":%s}\n' "$DUMMY_PID" "$now_s" >"${ACTIVITY_DIR}/${DUMMY_PID}-svc.json"
out_idle=$(HOME="$FAKE_HOME" OPENCODE_DB_ACTIVITY_DIR="$ACTIVITY_DIR" \
	OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$PROBE_IDLE" V2_RESTART_LOG="$RESTART_LOG" bash -c '
	set -euo pipefail
	print_warning() { printf "WARN: %s\n" "$1"; return 0; }
	print_success() { printf "OK: %s\n" "$1"; return 0; }
	source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
	_restart_opencode_v2_service_after_deploy
')
if [[ "$out_idle" == *"Restarted OpenCode V2 background service"* && "$(wc -l <"$RESTART_LOG" | tr -d ' ')" == "2" ]]; then
	_pass "agent-deploy restarts V2 service automatically when idle"
else
	_fail "agent-deploy idle restart mismatch: out='$out_idle'"
fi
kill "$DUMMY_PID" 2>/dev/null || true

# Connected interactive client defers automatic restart even when busy_sessions=0
if command -v python3 >/dev/null 2>&1 && { command -v lsof >/dev/null 2>&1 || command -v ss >/dev/null 2>&1; }; then
	SOCK_PORT_FILE="${SANDBOX}/sock.port"
	python3 -c '
import socket, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.bind(("127.0.0.1", 0))
s.listen(5)
with open(sys.argv[1], "w") as f:
    f.write(str(s.getsockname()[1]))
conn, _ = s.accept()
time.sleep(20)
' "$SOCK_PORT_FILE" &
	SRV_PID=$!
	for _ in $(seq 1 30); do
		[[ -s "$SOCK_PORT_FILE" ]] && break
		sleep 0.1
	done
	SRV_PORT=$(<"$SOCK_PORT_FILE")
	python3 -c '
import socket, sys, time
c = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=5)
time.sleep(20)
' "$SRV_PORT" &
	CLI_PID=$!
	sleep 0.3
	printf '{"pid":%s,"url":"http://127.0.0.1:%s"}\n' "$SRV_PID" "$SRV_PORT" >"${V2_ROOT}/state/opencode/service.json"
	printf '{"pid":%s,"busy_sessions":0,"updated_epoch":%s}\n' "$SRV_PID" "$now_s" >"${ACTIVITY_DIR}/${SRV_PID}-svc.json"
	out_conn=$(HOME="$FAKE_HOME" OPENCODE_DB_ACTIVITY_DIR="$ACTIVITY_DIR" V2_RESTART_LOG="$RESTART_LOG" bash -c '
		set -euo pipefail
		print_warning() { printf "WARN: %s\n" "$1"; return 0; }
		print_success() { printf "OK: %s\n" "$1"; return 0; }
		source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
		_restart_opencode_v2_service_after_deploy
	')
	if [[ "$out_conn" == *"connected client(s); deferring restart"* && "$(wc -l <"$RESTART_LOG" | tr -d ' ')" == "2" ]]; then
		_pass "agent-deploy defers V2 service restart when a client is connected"
	else
		_fail "agent-deploy connected-client deferral mismatch: out='$out_conn' count='$(wc -l <"$RESTART_LOG" | tr -d ' ')'"
	fi
	kill "$CLI_PID" "$SRV_PID" 2>/dev/null || true
	wait "$CLI_PID" "$SRV_PID" 2>/dev/null || true
fi

# 4. opencode-runtime-switch-helper.sh status reports V2 OAuth pool readiness,
#    finds ~/.local/bin/opencode2 even when ~/.local/bin is not on PATH, and notes V1 fallback (GH#42406)
mkdir -p "${FAKE_HOME}/.aidevops" "${V2_ROOT}/auth"
printf '{"providers":{"google":{"accounts":[{"email":"g@example.com","enabled":true}]},"cursor":{"accounts":[{"email":"c@example.com","enabled":true}]}}}\n' >"${FAKE_HOME}/.aidevops/oauth-pool.json"
out_missing_pool=$(env -u AIDEVOPS_OPENCODE_PROFILE \
	-u ANTHROPIC_API_KEY -u OPENAI_API_KEY -u OPENROUTER_API_KEY \
	-u GEMINI_API_KEY -u GOOGLE_GENERATIVE_AI_API_KEY -u XAI_API_KEY -u DEEPSEEK_API_KEY \
	HOME="$FAKE_HOME" PATH="${FAKE_BIN}:${PATH}" \
	bash "${SCRIPTS_DIR}/opencode-runtime-switch-helper.sh" status 2>&1)
if [[ "$out_missing_pool" == *"Preview:         ${FAKE_HOME}/.local/bin/opencode2"* && "$out_missing_pool" == *"Effective TUI:   v1 fallback"* && "$out_missing_pool" == *"V2 OAuth pool:   not configured"* && "$out_missing_pool" == *"cursor, google"* ]]; then
	_pass "opencode-runtime status finds off-PATH ~/.local/bin/opencode2, reports V1 fallback, and warns on unconfigured V2 OAuth pool"
else
	_fail "opencode-runtime missing pool status mismatch: $out_missing_pool"
fi

printf '{"providers":{"anthropic":{"accounts":[{"email":"a@example.com","enabled":true}]},"openai":{"accounts":[{"email":"o@example.com","enabled":true}]}}}\n' >"${V2_ROOT}/auth/oauth-pool.json"
printf '{"model":"anthropic/claude-opus-5-5"}\n' >"${V2_ROOT}/config/opencode/opencode.json"
# Select the legacy pool explicitly: the shim does not combine it with the
# unrelated unified pool above, and readiness must check the same file.
out_ready_pool=$(env -u AIDEVOPS_OPENCODE_PROFILE HOME="$FAKE_HOME" PATH="${FAKE_HOME}/.local/bin:${FAKE_BIN}:${PATH}" \
	AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE="${V2_ROOT}/auth/oauth-pool.json" \
	bash "${SCRIPTS_DIR}/opencode-runtime-switch-helper.sh" status 2>&1)
if [[ "$out_ready_pool" == *"V2 OAuth pool:   ready (anthropic=1, openai=1)"* && "$out_ready_pool" == *"Active profile:  v2"* && "$out_ready_pool" != *"Effective TUI:   v1 fallback"* ]]; then
	_pass "opencode-runtime status reports ready V2 OAuth pool counts and active v2 profile without fallback"
else
	_fail "opencode-runtime ready pool status mismatch: $out_ready_pool"
fi

# 5. oauth-pool-diagnose.sh V2 pool check reports PASS + Google/Cursor WARN
out_diag=$(HOME="$FAKE_HOME" PATH="${FAKE_HOME}/.local/bin:${FAKE_BIN}:${PATH}" bash -c '
	set -euo pipefail
	POOL_FILE="'"${FAKE_HOME}"'/.aidevops/oauth-pool.json"
	source "'"${SCRIPTS_DIR}"'/oauth-pool-diagnose.sh"
	_diag_check_v2_pool_readiness
')
if [[ "$out_diag" == *"OpenCode V2 OAuth pool"* && "$out_diag" == *"2 usable anthropic/openai"* && "$out_diag" == *"V1 pool holds google, cursor"* ]]; then
	_pass "oauth-pool-diagnose reports V2 pool readiness and unbridged V1 providers"
else
	_fail "oauth-pool-diagnose V2 check mismatch: $out_diag"
fi

# 6. _deploy_stable_opencode_v2_plugin creates non-symlink wrapper targeting active bundle realpath and migrates V2 opencode.json
STABLE_HOME="${SANDBOX}/stable-home"
B1="${STABLE_HOME}/.aidevops/runtime-bundles/bundle-1/agents"
B2="${STABLE_HOME}/.aidevops/runtime-bundles/bundle-2/agents"
mkdir -p "${B1}/plugins/opencode-aidevops/v2-plugin" "${B2}/plugins/opencode-aidevops/v2-plugin" \
	"${STABLE_HOME}/.aidevops/runtimes/opencode-v2/config/opencode"
printf 'export default { id: "aidevops", ver: 1 };\n' >"${B1}/plugins/opencode-aidevops/v2.mjs"
printf 'export default { id: "aidevops-tui", ver: 1 };\n' >"${B1}/plugins/opencode-aidevops/v2-plugin/tui.mjs"
printf '{"type":"module","main":"./index.mjs","exports":"./index.mjs"}\n' >"${B1}/plugins/opencode-aidevops/v2-plugin/package.json"
printf 'export default { id: "aidevops", ver: 2 };\n' >"${B2}/plugins/opencode-aidevops/v2.mjs"
printf 'export default { id: "aidevops-tui", ver: 2 };\n' >"${B2}/plugins/opencode-aidevops/v2-plugin/tui.mjs"
printf '{"type":"module","main":"./index.mjs","exports":"./index.mjs"}\n' >"${B2}/plugins/opencode-aidevops/v2-plugin/package.json"
ln -sfn "$B1" "${STABLE_HOME}/.aidevops/agents"

V2_CFG_STABLE="${STABLE_HOME}/.aidevops/runtimes/opencode-v2/config/opencode/opencode.json"
jq -n --arg legacy "file://${STABLE_HOME}/.aidevops/agents/plugins/opencode-aidevops/v2-plugin" \
	'{plugins:[$legacy, "file:///custom/keep.mjs"]}' >"$V2_CFG_STABLE"

HOME="$STABLE_HOME" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
	_deploy_stable_opencode_v2_plugin "$HOME/.aidevops/agents"
'
STABLE_WRAPPER="${STABLE_HOME}/.aidevops/plugins/opencode-aidevops/v2-plugin"
B1_REAL=$(cd -P "${B1}/plugins/opencode-aidevops" && pwd -P)
B2_REAL=$(cd -P "${B2}/plugins/opencode-aidevops" && pwd -P)
if [[ -d "$STABLE_WRAPPER" && ! -L "$STABLE_WRAPPER" && ! -L "${STABLE_WRAPPER%/*}" ]] &&
	grep -Fq "\"${B1_REAL}/v2.mjs\"" "${STABLE_WRAPPER}/index.mjs" &&
	grep -Fq "\"${B1_REAL}/v2-plugin/tui.mjs\"" "${STABLE_WRAPPER}/tui.mjs" &&
	jq -e --arg stable "file://${STABLE_WRAPPER}" \
		'.plugins == [$stable, "file:///custom/keep.mjs"] or .plugins == ["file:///custom/keep.mjs", $stable]' \
		"$V2_CFG_STABLE" >/dev/null; then
	_pass "stable V2 wrapper targets bundle-1 realpath and migrates V2 opencode.json"
else
	_fail "stable V2 wrapper bundle-1 creation/migration failed"
fi

# Unchanged target inodes alone would miss the temporary create/unlink pair.
touch -t 200101010000 "$STABLE_WRAPPER"
touch -t 200101010001 "$STABLE_HOME/before-repeat"
HOME="$STABLE_HOME" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
	_deploy_stable_opencode_v2_plugin "$HOME/.aidevops/agents"
'
if [[ "$STABLE_WRAPPER" -ot "$STABLE_HOME/before-repeat" ]]; then
	_pass "identical V2 setup leaves watched directory untouched"
else
	_fail "identical V2 setup caused watcher churn"
fi

# 7. Bundle swap updates stable wrapper atomically to bundle-2 realpath without symlinking wrapper dir
ln -sfn "$B2" "${STABLE_HOME}/.aidevops/agents"
HOME="$STABLE_HOME" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
	_deploy_stable_opencode_v2_plugin "$HOME/.aidevops/agents"
'
if [[ -d "$STABLE_WRAPPER" && ! -L "$STABLE_WRAPPER" ]] &&
	grep -Fq "\"${B2_REAL}/v2.mjs\"" "${STABLE_WRAPPER}/index.mjs" &&
	grep -Fq "\"${B2_REAL}/v2-plugin/tui.mjs\"" "${STABLE_WRAPPER}/tui.mjs"; then
	_pass "stable V2 wrapper updates to bundle-2 realpath across symlink swap"
else
	_fail "stable V2 wrapper did not update to bundle-2 realpath"
fi

# 8. setup_opencode_plugins prefers stable wrapper and deduplicates legacy symlinked entry
jq -n --arg legacy "file://${STABLE_HOME}/.aidevops/agents/plugins/opencode-aidevops/v2-plugin" \
	'{plugins:[$legacy, "file:///custom/keep.mjs"]}' >"$V2_CFG_STABLE"
HOME="$STABLE_HOME" PATH="${FAKE_HOME}/.local/bin:${FAKE_BIN}:${PATH}" bash -c '
	set -euo pipefail
	print_info() { :; }
	print_success() { :; }
	print_warning() { :; }
	print_skip() { :; }
	setup_track_skipped() { :; }
	setup_track_deferred() { :; }
	setup_track_configured() { :; }
	source "'"${SCRIPTS_DIR}"'/setup/modules/mcp-setup.sh"
	AIDEVOPS_OPENCODE_PROFILE=v2 AIDEVOPS_OPENCODE_SKIP_VERSION_GUIDANCE=1 setup_opencode_plugins
'
if jq -e --arg stable "file://${STABLE_WRAPPER}" \
	'([.plugins[] | select(contains("/plugins/opencode-aidevops/"))] == [$stable]) and ((.plugins | index("file:///custom/keep.mjs")) != null)' \
	"$V2_CFG_STABLE" >/dev/null; then
	_pass "setup_opencode_plugins registers stable V2 wrapper and deduplicates legacy entry"
else
	_fail "setup_opencode_plugins stable V2 registration mismatch: $(<"$V2_CFG_STABLE")"
fi

# 9. runtime-bundle-rollback-helper refreshes stable V2 wrapper back to bundle-1 realpath
HOME="$STABLE_HOME" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/runtime-bundle-rollback-helper.sh"
	_runtime_bundle_refresh_stable_opencode_v2_plugin "'"${B1}"'"
'
if grep -Fq "\"${B1_REAL}/v2.mjs\"" "${STABLE_WRAPPER}/index.mjs" &&
	grep -Fq "\"${B1_REAL}/v2-plugin/tui.mjs\"" "${STABLE_WRAPPER}/tui.mjs"; then
	_pass "runtime-bundle-rollback refreshes stable V2 wrapper back to rolled-back bundle"
else
	_fail "runtime-bundle-rollback did not refresh stable V2 wrapper"
fi

# 10. agent-discovery.py prefers stable V2 wrapper when present
mkdir -p "${STABLE_HOME}/.config/opencode" "${STABLE_HOME}/global-v2-bin"
cat >"${STABLE_HOME}/global-v2-bin/opencode" <<'SHIM'
#!/usr/bin/env bash
printf 'opencode v2.4.6\n'
SHIM
chmod +x "${STABLE_HOME}/global-v2-bin/opencode"
printf '{"plugins":["file:///legacy/plugins/opencode-aidevops/v2-plugin","file:///custom/other.mjs"]}\n' \
	>"${STABLE_HOME}/.config/opencode/opencode.json"
HOME="$STABLE_HOME" PATH="${STABLE_HOME}/global-v2-bin:${PATH}" AIDEVOPS_OPENCODE_PROFILE=v2 \
	python3 "${SCRIPTS_DIR}/agent-discovery.py" dummy opencode-json >/dev/null 2>&1
if jq -e --arg expected "file://${STABLE_WRAPPER}" \
	'(.plugins | index($expected)) != null and (.plugins | index("file:///custom/other.mjs")) != null and ([.plugins[] | select(contains("/plugins/opencode-aidevops/"))] == [$expected])' \
	"${STABLE_HOME}/.config/opencode/opencode.json" >/dev/null; then
	_pass "agent-discovery.py prefers stable V2 wrapper when deployed"
else
	_fail "agent-discovery.py stable V2 wrapper check failed: $(<"${STABLE_HOME}/.config/opencode/opencode.json")"
fi

# 11. GH#42535: launcher hands off to opencode2 when V2 model lives in state/opencode/model.json
#     even though V2 opencode.json omits `model`.
STATE_MODEL_HOME="${SANDBOX}/state-model-home"
mkdir -p "${STATE_MODEL_HOME}/.local/bin" "${STATE_MODEL_HOME}/.aidevops/runtimes/opencode-v2/auth" \
	"${STATE_MODEL_HOME}/.aidevops/runtimes/opencode-v2/config/opencode" \
	"${STATE_MODEL_HOME}/.aidevops/runtimes/opencode-v2/state/opencode"
cp "${FAKE_HOME}/.local/bin/opencode2" "${STATE_MODEL_HOME}/.local/bin/opencode2"
chmod +x "${STATE_MODEL_HOME}/.local/bin/opencode2"
printf '{"providers":{"anthropic":{"accounts":[{"email":"a@example.com","enabled":true}]}}}\n' \
	>"${STATE_MODEL_HOME}/.aidevops/runtimes/opencode-v2/auth/oauth-pool.json"
printf '{"plugins":["file://existing"],"default_agent":"Build+"}\n' \
	>"${STATE_MODEL_HOME}/.aidevops/runtimes/opencode-v2/config/opencode/opencode.json"
printf '{"recent":[{"providerID":"anthropic","modelID":"claude-opus-5-5"}]}\n' \
	>"${STATE_MODEL_HOME}/.aidevops/runtimes/opencode-v2/state/opencode/model.json"
out_state_model=$(env -u AIDEVOPS_OPENCODE_PROFILE \
	-u ANTHROPIC_API_KEY -u OPENAI_API_KEY -u OPENROUTER_API_KEY \
	-u GEMINI_API_KEY -u GOOGLE_GENERATIVE_AI_API_KEY -u XAI_API_KEY -u DEEPSEEK_API_KEY \
	HOME="$STATE_MODEL_HOME" PATH="${STATE_MODEL_HOME}/.local/bin:${FAKE_BIN}:${PATH}" \
	AIDEVOPS_TABBY_LOGIN_SHELL="/bin/bash" SHELL="/bin/bash" \
	bash "${SCRIPTS_DIR}/opencode-launcher-helper.sh" --dir "$PROJECT_DIR" --tabby-shell --dry-run -- --auto 2>&1)
if [[ "$out_state_model" == *"${STATE_MODEL_HOME}/.local/bin/opencode2"* && "$out_state_model" != *"AIDEVOPS_OPENCODE_ISOLATED_DB=1"* && "$out_state_model" != *"falling back to V1"* ]]; then
	_pass "launcher routes Tabby launch to opencode2 when model is in state/opencode/model.json"
else
	_fail "launcher state/opencode/model.json routing mismatch: $out_state_model"
fi

# 12. GH#42862: _deploy_stable_opencode_v2_framework_guide + rollback keep
#     <v2-config>/opencode/AGENTS.md as a regular non-symlink file that skips
#     rewrites when bundle swaps keep identical AGENTS.md content.
printf '# Framework Guide v1\n' >"${B1}/AGENTS.md"
printf '# Framework Guide v1\n' >"${B2}/AGENTS.md"
V2_GUIDE_STABLE="${STABLE_HOME}/.aidevops/runtimes/opencode-v2/config/opencode/AGENTS.md"
ln -sfn "${STABLE_HOME}/.aidevops/agents/AGENTS.md" "$V2_GUIDE_STABLE"
ln -sfn "$B1" "${STABLE_HOME}/.aidevops/agents"
HOME="$STABLE_HOME" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
	_deploy_stable_opencode_v2_framework_guide "$HOME/.aidevops/agents"
'
V2_GUIDE_INO_1=$(python3 -c 'import os, sys; print(os.stat(sys.argv[1]).st_ino)' "$V2_GUIDE_STABLE")
# Swap to bundle-2 with identical AGENTS.md -> inode must stay unchanged.
ln -sfn "$B2" "${STABLE_HOME}/.aidevops/agents"
HOME="$STABLE_HOME" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
	_deploy_stable_opencode_v2_framework_guide "$HOME/.aidevops/agents"
'
V2_GUIDE_INO_2=$(python3 -c 'import os, sys; print(os.stat(sys.argv[1]).st_ino)' "$V2_GUIDE_STABLE")
if [[ -f "$V2_GUIDE_STABLE" && ! -L "$V2_GUIDE_STABLE" && "$V2_GUIDE_INO_1" == "$V2_GUIDE_INO_2" ]] &&
	cmp -s "${B2}/AGENTS.md" "$V2_GUIDE_STABLE"; then
	_pass "stable V2 AGENTS.md migrates legacy symlink and keeps inode across identical bundle swap (GH#42862)"
else
	_fail "stable V2 AGENTS.md identical bundle swap check failed"
fi
# Changing AGENTS.md in bundle-2 updates the managed file; rollback restores bundle-1.
printf '# Framework Guide v2\n' >"${B2}/AGENTS.md"
HOME="$STABLE_HOME" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
	_deploy_stable_opencode_v2_framework_guide "$HOME/.aidevops/agents"
'
if cmp -s "${B2}/AGENTS.md" "$V2_GUIDE_STABLE"; then
	HOME="$STABLE_HOME" bash -c '
		set -euo pipefail
		source "'"${SCRIPTS_DIR}"'/runtime-bundle-rollback-helper.sh"
		_runtime_bundle_refresh_stable_opencode_v2_framework_guide "'"${B1}"'"
	'
fi
if [[ -f "$V2_GUIDE_STABLE" && ! -L "$V2_GUIDE_STABLE" ]] && cmp -s "${B1}/AGENTS.md" "$V2_GUIDE_STABLE"; then
	_pass "stable V2 AGENTS.md updates on content change and restores on bundle rollback (GH#42862)"
else
	_fail "stable V2 AGENTS.md update or rollback failed"
fi

# 13. GH#43392: deferred V2 bundle restart persists state, surfaces in status,
#     probes connected clients fail-closed, applies opportunistically when idle,
#     auto-clears on PID change, and refuses symlinked deferral state.
DEF_HOME="${SANDBOX}/deferral-home"
DEF_V2_ROOT="${DEF_HOME}/.aidevops/runtimes/opencode-v2"
DEF_STATE="${DEF_V2_ROOT}/state"
DEF_FILE="${DEF_STATE}/opencode/bundle-restart-deferral.json"
DEF_ACTIVITY="${SANDBOX}/def-activity"
DEF_RESTART_LOG="${SANDBOX}/def-restarts.log"
mkdir -p "${DEF_HOME}/.local/bin" "${DEF_HOME}/.aidevops/agents" "${DEF_STATE}/opencode" "$DEF_ACTIVITY"
printf '3.39.453\n' >"${DEF_HOME}/.aidevops/agents/VERSION"
cp "${FAKE_HOME}/.local/bin/opencode2" "${DEF_HOME}/.local/bin/opencode2"
chmod +x "${DEF_HOME}/.local/bin/opencode2"

sleep 30 &
DEF_PID1=$!
sleep 30 &
DEF_PID2=$!
trap 'kill "$DEF_PID1" "$DEF_PID2" 2>/dev/null || true; rm -rf "$SANDBOX"' EXIT
printf '{"pid":%s}\n' "$DEF_PID1" >"${DEF_STATE}/opencode/service.json"
def_now=$(date +%s)
printf '{"pid":%s,"busy_sessions":1,"last_activity_epoch":%s,"updated_epoch":%s}\n' "$DEF_PID1" "$def_now" "$def_now" >"${DEF_ACTIVITY}/${DEF_PID1}-svc.json"

# 13a. Busy deferral persists bundle-restart-deferral.json and surfaces in status summary.
HOME="$DEF_HOME" OPENCODE_DB_ACTIVITY_DIR="$DEF_ACTIVITY" V2_RESTART_LOG="$DEF_RESTART_LOG" bash -c '
	set -euo pipefail
	print_warning() { :; }
	print_success() { :; }
	source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
	_restart_opencode_v2_service_after_deploy
'
def_summary=$(HOME="$DEF_HOME" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/opencode-v2-runtime-upgrade-lib.sh"
	opencode_v2_bundle_deferral_summary
' 2>/dev/null || true)
if [[ -f "$DEF_FILE" && ! -L "$DEF_FILE" ]] &&
	jq -e --argjson pid "$DEF_PID1" '.service_pid == $pid and .reason == "busy_sessions" and .deferral_count == 1' "$DEF_FILE" >/dev/null &&
	[[ "$def_summary" == *"opencode2 bundle restart pending"* && "$def_summary" == *"busy_sessions"* ]]; then
	_pass "GH#43392 busy bundle restart persists deferral state and surfaces in status summary"
else
	_fail "GH#43392 busy bundle deferral persistence/summary failed: summary='$def_summary'"
fi

# 13b. Opportunistic deferred apply restarts once idle and clears deferral file.
DEF_PROBE_IDLE="${SANDBOX}/probe-idle.sh"
printf '#!/usr/bin/env bash\nexit 0\n' >"$DEF_PROBE_IDLE"
chmod +x "$DEF_PROBE_IDLE"
printf '{"pid":%s,"busy_sessions":0,"last_activity_epoch":%s,"updated_epoch":%s}\n' "$DEF_PID1" "$((def_now - 600))" "$def_now" >"${DEF_ACTIVITY}/${DEF_PID1}-svc.json"
HOME="$DEF_HOME" OPENCODE_DB_ACTIVITY_DIR="$DEF_ACTIVITY" V2_RESTART_LOG="$DEF_RESTART_LOG" \
	OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$DEF_PROBE_IDLE" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/opencode-v2-runtime-upgrade-lib.sh"
	opencode_v2_apply_deferred_bundle_restart >/dev/null 2>&1
'
if [[ ! -e "$DEF_FILE" && "$(wc -l <"$DEF_RESTART_LOG" | tr -d ' ')" == "1" ]]; then
	_pass "GH#43392 opportunistic deferred apply restarts idle V2 service and clears deferral state"
else
	_fail "GH#43392 opportunistic deferred apply failed: exists=$([[ -e "$DEF_FILE" ]] && echo yes || echo no) count=$(wc -l <"$DEF_RESTART_LOG" 2>/dev/null || echo 0)"
fi

# 13c. Connected-client bundle restarts coalesce behind default 4h grace + 15m quiet; grace=0 keeps deferring (GH#43392, GH#43459).
if command -v python3 >/dev/null 2>&1 && { command -v lsof >/dev/null 2>&1 || command -v ss >/dev/null 2>&1; }; then
	DEF_PORT_FILE="${SANDBOX}/def-sock.port"
	python3 -c '
import socket, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.bind(("127.0.0.1", 0))
s.listen(5)
with open(sys.argv[1], "w") as f:
    f.write(str(s.getsockname()[1]))
conn, _ = s.accept()
time.sleep(20)
' "$DEF_PORT_FILE" &
	DEF_SRV_PID=$!
	for _ in $(seq 1 30); do
		[[ -s "$DEF_PORT_FILE" ]] && break
		sleep 0.1
	done
	DEF_SRV_PORT=$(<"$DEF_PORT_FILE")
	python3 -c '
import socket, sys, time
c = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=5)
time.sleep(20)
' "$DEF_SRV_PORT" &
	DEF_CLI_PID=$!
	sleep 0.3
	printf '{"pid":%s,"url":"http://127.0.0.1:%s"}\n' "$DEF_SRV_PID" "$DEF_SRV_PORT" >"${DEF_STATE}/opencode/service.json"
	printf '{"pid":%s,"busy_sessions":0,"last_activity_epoch":%s,"updated_epoch":%s}\n' "$DEF_SRV_PID" "$((def_now - 1200))" "$def_now" >"${DEF_ACTIVITY}/${DEF_SRV_PID}-svc.json"

	# Explicit grace=0 opt-out still defers and persists deferral even when probe is idle.
	HOME="$DEF_HOME" OPENCODE_DB_ACTIVITY_DIR="$DEF_ACTIVITY" V2_RESTART_LOG="$DEF_RESTART_LOG" \
		OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$DEF_PROBE_IDLE" \
		OPENCODE_V2_UPGRADE_NOW_EPOCH="$def_now" \
		AIDEVOPS_OPENCODE_V2_BUNDLE_RESTART_IDLE_GRACE_SECONDS=0 bash -c '
		set -euo pipefail
		print_warning() { :; }
		print_success() { :; }
		source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
		_restart_opencode_v2_service_after_deploy
	'
	if [[ -f "$DEF_FILE" && "$(wc -l <"$DEF_RESTART_LOG" | tr -d ' ')" == "1" ]]; then
		_pass "GH#43392 grace=0 opt-out keeps deferring connected-client bundle restart"
	else
		_fail "GH#43392 grace=0 opt-out check failed"
	fi

	# Default 4h coalesce grace defers a second bundle activation 10m later without restarting.
	HOME="$DEF_HOME" OPENCODE_DB_ACTIVITY_DIR="$DEF_ACTIVITY" V2_RESTART_LOG="$DEF_RESTART_LOG" \
		OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$DEF_PROBE_IDLE" \
		OPENCODE_V2_UPGRADE_NOW_EPOCH="$((def_now + 600))" bash -c '
		set -euo pipefail
		print_warning() { :; }
		print_success() { :; }
		source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
		_restart_opencode_v2_service_after_deploy
	'
	if [[ -f "$DEF_FILE" && "$(wc -l <"$DEF_RESTART_LOG" | tr -d ' ')" == "1" ]] &&
		jq -e --argjson first "$def_now" '.first_deferred_epoch == $first and .deferral_count == 2' "$DEF_FILE" >/dev/null; then
		_pass "GH#43459 connected-client bundle activations coalesce within default 4h grace window"
	else
		_fail "GH#43459 bundle coalescing check failed"
	fi

	# Even after 4h grace elapses, default 15m quiet threshold blocks restart when activity was 5m ago.
	def_post_grace=$((def_now + 15000))
	printf '{"pid":%s,"busy_sessions":0,"last_activity_epoch":%s,"updated_epoch":%s}\n' "$DEF_SRV_PID" "$((def_post_grace - 300))" "$def_post_grace" >"${DEF_ACTIVITY}/${DEF_SRV_PID}-svc.json"
	HOME="$DEF_HOME" OPENCODE_DB_ACTIVITY_DIR="$DEF_ACTIVITY" V2_RESTART_LOG="$DEF_RESTART_LOG" \
		OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$DEF_PROBE_IDLE" \
		OPENCODE_V2_UPGRADE_NOW_EPOCH="$def_post_grace" bash -c '
		set -euo pipefail
		print_warning() { :; }
		print_success() { :; }
		source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
		_restart_opencode_v2_service_after_deploy
	'
	if [[ -f "$DEF_FILE" && "$(wc -l <"$DEF_RESTART_LOG" | tr -d ' ')" == "1" ]]; then
		_pass "GH#43459 post-grace restart waits for default 15m heartbeat quiet period"
	else
		_fail "GH#43459 15m quiet threshold check failed"
	fi

	# Once both 4h grace and 15m quiet period have elapsed (and probe is empty), restart once and clear deferral.
	printf '{"pid":%s,"busy_sessions":0,"last_activity_epoch":%s,"updated_epoch":%s}\n' "$DEF_SRV_PID" "$((def_post_grace - 1200))" "$def_post_grace" >"${DEF_ACTIVITY}/${DEF_SRV_PID}-svc.json"
	HOME="$DEF_HOME" OPENCODE_DB_ACTIVITY_DIR="$DEF_ACTIVITY" V2_RESTART_LOG="$DEF_RESTART_LOG" \
		OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$DEF_PROBE_IDLE" \
		OPENCODE_V2_UPGRADE_NOW_EPOCH="$def_post_grace" bash -c '
		set -euo pipefail
		print_warning() { :; }
		print_success() { :; }
		source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
		_restart_opencode_v2_service_after_deploy
	'
	if [[ ! -e "$DEF_FILE" && "$(wc -l <"$DEF_RESTART_LOG" | tr -d ' ')" == "2" ]]; then
		_pass "GH#43392/GH#43459 post-grace verified idle connected client restarts once and clears deferral"
	else
		_fail "GH#43392/GH#43459 post-grace verified idle connected client restart failed"
	fi
	kill "$DEF_CLI_PID" "$DEF_SRV_PID" 2>/dev/null || true
	wait "$DEF_CLI_PID" "$DEF_SRV_PID" 2>/dev/null || true
fi

# 13d. Same-run aidevops update guard keeps setup.sh deferral final (GH#43459).
printf '{"pid":%s}\n' "$DEF_PID1" >"${DEF_STATE}/opencode/service.json"
printf '{"pid":%s,"busy_sessions":0,"last_activity_epoch":%s,"updated_epoch":%s}\n' "$DEF_PID1" "$((def_now - 1200))" "$def_now" >"${DEF_ACTIVITY}/${DEF_PID1}-svc.json"
HOME="$DEF_HOME" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/opencode-v2-runtime-upgrade-lib.sh"
	opencode_v2_bundle_record_deferral "'"$DEF_PID1"'" "connected_clients" 1 0
'
same_run_before=$(wc -l <"$DEF_RESTART_LOG" | tr -d ' ')
HOME="$DEF_HOME" PATH="${DEF_HOME}/.local/bin:${PATH}" AGENTS_DIR="${SCRIPTS_DIR}/.." \
	OPENCODE_DB_ACTIVITY_DIR="$DEF_ACTIVITY" V2_RESTART_LOG="$DEF_RESTART_LOG" bash -c '
	set -euo pipefail
	print_warning() { :; }
	print_info() { :; }
	source "'"${SCRIPTS_DIR}"'/opencode-v2-runtime-upgrade-lib.sh"
	source "'"${SCRIPTS_DIR}"'/aidevops-cli/aidevops-update-lib.sh"
	opencode_v2_upgrade_isolated_runtime() { return 0; }
	_update_converge_opencode_v2 v2 opencode2 true
'
same_run_after=$(wc -l <"$DEF_RESTART_LOG" | tr -d ' ')
if [[ -f "$DEF_FILE" && "$same_run_after" == "$same_run_before" ]]; then
	_pass "GH#43459 same-run _update_converge_opencode_v2 does not override setup.sh deferral"
else
	_fail "GH#43459 same-run update guard failed: exists=$([[ -f "$DEF_FILE" ]] && echo yes || echo no) before=$same_run_before after=$same_run_after"
fi
HOME="$DEF_HOME" PATH="${DEF_HOME}/.local/bin:${PATH}" AGENTS_DIR="${SCRIPTS_DIR}/.." \
	OPENCODE_DB_ACTIVITY_DIR="$DEF_ACTIVITY" V2_RESTART_LOG="$DEF_RESTART_LOG" \
	OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD="$DEF_PROBE_IDLE" bash -c '
	set -euo pipefail
	print_warning() { :; }
	print_info() { :; }
	source "'"${SCRIPTS_DIR}"'/opencode-v2-runtime-upgrade-lib.sh"
	source "'"${SCRIPTS_DIR}"'/aidevops-cli/aidevops-update-lib.sh"
	opencode_v2_upgrade_isolated_runtime() { return 0; }
	_update_converge_opencode_v2 v2 opencode2 false
' >/dev/null 2>&1
if [[ ! -e "$DEF_FILE" && "$(wc -l <"$DEF_RESTART_LOG" | tr -d ' ')" == "$((same_run_before + 1))" ]]; then
	_pass "GH#43459 subsequent update run without setup.sh still applies pending deferred restart"
else
	_fail "GH#43459 subsequent deferred apply failed"
fi

# 13e. PID change (manual restart) auto-clears stale deferral state in status summary.
printf '{"pid":%s}\n' "$DEF_PID1" >"${DEF_STATE}/opencode/service.json"
HOME="$DEF_HOME" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/opencode-v2-runtime-upgrade-lib.sh"
	opencode_v2_bundle_record_deferral "'"$DEF_PID1"'" "connected_clients" 1 0
'
printf '{"pid":%s}\n' "$DEF_PID2" >"${DEF_STATE}/opencode/service.json"
stale_rc=0
HOME="$DEF_HOME" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/opencode-v2-runtime-upgrade-lib.sh"
	opencode_v2_bundle_deferral_summary
' >/dev/null 2>&1 || stale_rc=$?
if [[ "$stale_rc" -ne 0 && ! -e "$DEF_FILE" ]]; then
	_pass "GH#43392 PID change auto-clears stale bundle-restart deferral"
else
	_fail "GH#43392 PID change auto-clear failed: rc=$stale_rc exists=$([[ -e "$DEF_FILE" ]] && echo yes || echo no)"
fi

# 13f. Symlinked bundle-restart-deferral.json is refused (never read, written, or unlinked).
printf '{"sentinel":true}\n' >"${SANDBOX}/victim.json"
ln -s "${SANDBOX}/victim.json" "$DEF_FILE"
HOME="$DEF_HOME" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/opencode-v2-runtime-upgrade-lib.sh"
	opencode_v2_bundle_record_deferral "'"$DEF_PID2"'" "connected_clients" 1 0
	opencode_v2_bundle_clear_deferral
'
if [[ -L "$DEF_FILE" ]] && grep -Fq '"sentinel":true' "${SANDBOX}/victim.json"; then
	_pass "GH#43392 symlinked bundle-restart-deferral.json is never followed or removed"
else
	_fail "GH#43392 symlink trust-boundary check failed"
fi
kill "$DEF_PID1" "$DEF_PID2" 2>/dev/null || true

# 14. GH#43689: Linux systemd --user transient-scope detachment for opencode2 start/restart
SCOPE_HOME="${SANDBOX}/scope-home"
SCOPE_BIN="${SANDBOX}/scope-bin"
SCOPE_STATE="${SCOPE_HOME}/.aidevops/runtimes/opencode-v2/state"
SCOPE_RUN_LOG="${SANDBOX}/systemd-run.log"
SCOPE_SVC_LOG="${SANDBOX}/scope-service.log"
mkdir -p "${SCOPE_HOME}/.local/bin" "$SCOPE_BIN" "${SCOPE_STATE}/opencode"

cat >"${SCOPE_BIN}/systemd-run" <<'SH'
#!/usr/bin/env bash
printf '%s|caller_xdg_cfg=%s\n' "$*" "${XDG_CONFIG_HOME:-}" >>"${SCOPE_RUN_LOG}"
while [[ $# -gt 0 ]]; do
	if [[ "$1" == "--" ]]; then
		shift
		break
	fi
	shift
done
"$@"
exit $?
SH
cat >"${SCOPE_HOME}/.local/bin/opencode2" <<'SH'
#!/usr/bin/env bash
fd7_state="closed"
if ( : >&7 ) 2>/dev/null; then
	fd7_state="open"
fi
printf '%s|xdg_state=%s|xdg_data=%s|xdg_cfg=%s|fd7=%s\n' \
	"$*" "${XDG_STATE_HOME:-}" "${XDG_DATA_HOME:-}" "${XDG_CONFIG_HOME:-}" "$fd7_state" >>"${SCOPE_SVC_LOG}"
exit "${FAKE_OPENCODE2_RC:-0}"
SH
chmod +x "${SCOPE_BIN}/systemd-run" "${SCOPE_HOME}/.local/bin/opencode2"

# 14a. _opencode_v2_upgrade_service_cmd wraps start/restart in transient scope, skips stop, closes FD 7, never retries.
: >"$SCOPE_RUN_LOG"
: >"$SCOPE_SVC_LOG"
HOME="$SCOPE_HOME" PATH="${SCOPE_BIN}:${PATH}" SCOPE_RUN_LOG="$SCOPE_RUN_LOG" SCOPE_SVC_LOG="$SCOPE_SVC_LOG" \
	XDG_CONFIG_HOME="${SANDBOX}/caller-xdg-cfg" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/opencode-v2-runtime-upgrade-lib.sh"
	systemd_scope_available() { return 0; }
	exec 7>"'"${SANDBOX}"'/caller-lock.fd"
	_opencode_v2_upgrade_service_cmd "'"${SCOPE_HOME}"'/.local/bin/opencode2" start \
		"'"${SANDBOX}"'/v2-state" "'"${SANDBOX}"'/v2-data" "'"${SANDBOX}"'/v2-cfg"
	_opencode_v2_upgrade_service_cmd "'"${SCOPE_HOME}"'/.local/bin/opencode2" restart
	_opencode_v2_upgrade_service_cmd "'"${SCOPE_HOME}"'/.local/bin/opencode2" stop \
		"'"${SANDBOX}"'/v2-state" "'"${SANDBOX}"'/v2-data" "'"${SANDBOX}"'/v2-cfg"
	fail_rc=0
	FAKE_OPENCODE2_RC=42 _opencode_v2_upgrade_service_cmd "'"${SCOPE_HOME}"'/.local/bin/opencode2" restart || fail_rc=$?
	[[ "$fail_rc" -eq 42 ]]
'
scope_run_count=$(wc -l <"$SCOPE_RUN_LOG" | tr -d ' ')
scope_svc_count=$(wc -l <"$SCOPE_SVC_LOG" | tr -d ' ')
scope_run_1=$(sed -n '1p' "$SCOPE_RUN_LOG")
scope_run_2=$(sed -n '2p' "$SCOPE_RUN_LOG")
scope_run_3=$(sed -n '3p' "$SCOPE_RUN_LOG")
scope_svc_1=$(sed -n '1p' "$SCOPE_SVC_LOG")
scope_svc_2=$(sed -n '2p' "$SCOPE_SVC_LOG")
scope_svc_3=$(sed -n '3p' "$SCOPE_SVC_LOG")
scope_unit_1=$(grep -oE -- '--unit=[^ ]+' <<<"$scope_run_1" || true)
scope_unit_2=$(grep -oE -- '--unit=[^ ]+' <<<"$scope_run_2" || true)
scope_unit_3=$(grep -oE -- '--unit=[^ ]+' <<<"$scope_run_3" || true)
if [[ "$scope_run_count" == "3" && "$scope_svc_count" == "4" ]] &&
	[[ "$scope_unit_1" == --unit=aidevops-opencode2-service-start-* ]] &&
	[[ "$scope_unit_2" == --unit=aidevops-opencode2-service-restart-* ]] &&
	[[ "$scope_unit_3" == --unit=aidevops-opencode2-service-restart-* ]] &&
	[[ "$scope_unit_2" != "$scope_unit_3" ]] &&
	[[ "$scope_run_1" == *"--user --scope --collect --quiet"* ]] &&
	[[ "$scope_run_1" == *"-- env XDG_STATE_HOME=${SANDBOX}/v2-state XDG_DATA_HOME=${SANDBOX}/v2-data XDG_CONFIG_HOME=${SANDBOX}/v2-cfg"* ]] &&
	[[ "$scope_run_1" == *"|caller_xdg_cfg=${SANDBOX}/caller-xdg-cfg"* ]] &&
	[[ "$scope_svc_1" == *"service start|xdg_state=${SANDBOX}/v2-state|xdg_data=${SANDBOX}/v2-data|xdg_cfg=${SANDBOX}/v2-cfg|fd7=closed"* ]] &&
	[[ "$scope_svc_2" == *"service restart|xdg_state=|xdg_data=|xdg_cfg=${SANDBOX}/caller-xdg-cfg|fd7=closed"* ]] &&
	[[ "$scope_svc_3" == *"service stop|xdg_state=${SANDBOX}/v2-state|xdg_data=${SANDBOX}/v2-data|xdg_cfg=${SANDBOX}/v2-cfg|"* ]]; then
	_pass "GH#43689 _opencode_v2_upgrade_service_cmd scopes start/restart with unique units, FD hygiene, XDG preservation, skips stop, and does not retry"
else
	_fail "GH#43689 _opencode_v2_upgrade_service_cmd scope check failed: run_count=$scope_run_count svc_count=$scope_svc_count run_log='$(cat "$SCOPE_RUN_LOG")' svc_log='$(cat "$SCOPE_SVC_LOG")'"
fi

# 14b. Both opencode_v2_apply_deferred_bundle_restart and _restart_opencode_v2_service_after_deploy use transient scope on Linux systemd.
: >"$SCOPE_RUN_LOG"
: >"$SCOPE_SVC_LOG"
sleep 30 &
SCOPE_SVC_PID=$!
trap 'kill "$SCOPE_SVC_PID" 2>/dev/null || true; rm -rf "$SANDBOX"' EXIT
printf '{"pid":%s}\n' "$SCOPE_SVC_PID" >"${SCOPE_STATE}/opencode/service.json"
HOME="$SCOPE_HOME" PATH="${SCOPE_BIN}:${PATH}" SCOPE_RUN_LOG="$SCOPE_RUN_LOG" SCOPE_SVC_LOG="$SCOPE_SVC_LOG" \
	XDG_CONFIG_HOME="${SANDBOX}/caller-xdg-cfg" bash -c '
	set -euo pipefail
	print_warning() { :; }
	print_success() { :; }
	source "'"${SCRIPTS_DIR}"'/opencode-v2-runtime-upgrade-lib.sh"
	source "'"${SCRIPTS_DIR}"'/setup/modules/agent-deploy.sh"
	systemd_scope_available() { return 0; }
	opencode_v2_bundle_record_deferral "'"$SCOPE_SVC_PID"'" "busy_sessions" 0 1
	AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1 opencode_v2_apply_deferred_bundle_restart >/dev/null 2>&1
	AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1 _restart_opencode_v2_service_after_deploy
'
if [[ "$(wc -l <"$SCOPE_RUN_LOG" | tr -d ' ')" == "2" && "$(wc -l <"$SCOPE_SVC_LOG" | tr -d ' ')" == "2" ]] &&
	grep -Fq -- "--unit=aidevops-opencode2-service-restart-" "$SCOPE_RUN_LOG" &&
	! grep -Fq -- "-- env " "$SCOPE_RUN_LOG" &&
	grep -Fq "service restart|xdg_state=|xdg_data=|xdg_cfg=${SANDBOX}/caller-xdg-cfg|fd7=closed" "$SCOPE_SVC_LOG"; then
	_pass "GH#43689 deferred bundle restart and post-deploy restart both use transient scope and preserve caller XDG"
else
	_fail "GH#43689 bundle/deploy caller scope check failed: run_log='$(cat "$SCOPE_RUN_LOG")' svc_log='$(cat "$SCOPE_SVC_LOG")'"
fi

# 14c. Non-systemd hosts fall back directly without invoking systemd-run.
: >"$SCOPE_RUN_LOG"
: >"$SCOPE_SVC_LOG"
HOME="$SCOPE_HOME" PATH="${SCOPE_BIN}:${PATH}" SCOPE_RUN_LOG="$SCOPE_RUN_LOG" SCOPE_SVC_LOG="$SCOPE_SVC_LOG" \
	XDG_CONFIG_HOME="${SANDBOX}/caller-xdg-cfg" bash -c '
	set -euo pipefail
	source "'"${SCRIPTS_DIR}"'/opencode-v2-runtime-upgrade-lib.sh"
	systemd_scope_available() { return 1; }
	_opencode_v2_upgrade_service_cmd "'"${SCOPE_HOME}"'/.local/bin/opencode2" restart
'
if [[ ! -s "$SCOPE_RUN_LOG" ]] &&
	grep -Fq "service restart|xdg_state=|xdg_data=|xdg_cfg=${SANDBOX}/caller-xdg-cfg|" "$SCOPE_SVC_LOG"; then
	_pass "GH#43689 non-systemd hosts execute opencode2 service restart directly without systemd-run"
else
	_fail "GH#43689 non-systemd fallback check failed: run_log='$(cat "$SCOPE_RUN_LOG")' svc_log='$(cat "$SCOPE_SVC_LOG")'"
fi
kill "$SCOPE_SVC_PID" 2>/dev/null || true
wait "$SCOPE_SVC_PID" 2>/dev/null || true

# 14d. Regression guard: scheduled oneshot units retain KillMode=control-group.
if grep -Fq 'KillMode=control-group' "${SCRIPTS_DIR}/auto-update-helper-scheduler.sh" &&
	grep -Fq 'KillMode=control-group' "${SCRIPTS_DIR}/setup/modules/schedulers-linux.sh"; then
	_pass "GH#43689 auto-update, process-guard, and supervisor-pulse units retain KillMode=control-group"
else
	_fail "GH#43689 KillMode=control-group regression guard failed"
fi

printf '\nV2 launcher/restart/OAuth tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
