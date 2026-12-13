#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression tests for GH#42529: V1->V2 provider credential parity and guided API-key migration.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGENTS_SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
MIGRATE_PY="${AGENTS_SCRIPTS_DIR}/opencode_v2_credential_migrate.py"
SWITCH_HELPER="${AGENTS_SCRIPTS_DIR}/opencode-runtime-switch-helper.sh"

PASS=0
FAIL=0

pass() {
	local msg="$1"
	printf '  PASS: %s\n' "$msg"
	PASS=$((PASS + 1))
	return 0
}

fail() {
	local msg="$1"
	printf '  FAIL: %s\n' "$msg" >&2
	FAIL=$((FAIL + 1))
	return 0
}

TMP_DIR="$(mktemp -d)"
SERVER_PID=""
cleanup() {
	if [[ -n "$SERVER_PID" ]]; then
		kill "$SERVER_PID" 2>/dev/null || true
		wait "$SERVER_PID" 2>/dev/null || true
	fi
	rm -rf "$TMP_DIR"
	return 0
}
trap cleanup EXIT

HOME_DIR="${TMP_DIR}/home"
V1_AUTH="${HOME_DIR}/.local/share/opencode/auth.json"
V1_CFG="${HOME_DIR}/.config/opencode/opencode.json"
V2_ROOT="${HOME_DIR}/.aidevops/runtimes/opencode-v2"
V2_CFG="${V2_ROOT}/config/opencode/opencode.json"
V2_POOL="${V2_ROOT}/auth/oauth-pool.json"
V2_SVC="${V2_ROOT}/state/opencode/service.json"
mkdir -p "$(dirname "$V1_AUTH")" "$(dirname "$V1_CFG")" "$(dirname "$V2_CFG")" \
	"$(dirname "$V2_POOL")" "$(dirname "$V2_SVC")" "${HOME_DIR}/.local/bin"

cat >"$V1_AUTH" <<'JSON'
{
  "anthropic": {"type": "oauth", "access": "oauth-secret-anthropic-do-not-leak"},
  "openai": {"type": "oauth", "access": "oauth-secret-openai-do-not-leak"},
  "google": {"type": "oauth", "access": "oauth-secret-google-do-not-leak"},
  "opencode": {"type": "api", "key": "dummy-opencode-key-already-present"},
  "openrouter": {"type": "api", "key": "dummy-or-test-key-42529"}
}
JSON
chmod 600 "$V1_AUTH"

cat >"$V1_CFG" <<'JSON'
{
  "provider": {
    "deepseek": {
      "options": {"setCacheKey": true}
    },
    "local-ollama": {
      "npm": "@ai-sdk/openai-compatible",
      "options": {"baseURL": "http://127.0.0.1:11434/v1"}
    }
  }
}
JSON

cat >"$V2_CFG" <<'JSON'
{
  "model": "anthropic/claude-opus-4-6",
  "providers": {}
}
JSON

cat >"$V2_POOL" <<'JSON'
{
  "providers": {
    "anthropic": {
      "accounts": [
        {"name": "acct1", "enabled": true, "status": "active"}
      ]
    }
  }
}
JSON
chmod 600 "$V2_POOL"

# ---------------------------------------------------------------------------
# Test 1: Offline V2 degrades cleanly without failing status
# ---------------------------------------------------------------------------
printf 'Test 1: Offline V2 service handling\n'
offline_json=$(python3 "$MIGRATE_PY" --v1-auth "$V1_AUTH" --v1-config "$V1_CFG" \
	--v2-config "$V2_CFG" --v2-pool "$V2_POOL" --service-json "$V2_SVC" audit --format json)
if python3 - "$offline_json" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
assert data["service_online"] is False, data
assert data["v1_api_providers"] == ["opencode", "openrouter"], data
assert "anthropic" in data["v2_connected_providers"], data
assert "local-ollama" in data["missing_custom_providers"], data
PY
then
	pass "Offline audit degrades cleanly and preserves V2 OAuth pool + custom provider detection"
else
	fail "Offline audit JSON unexpected: $offline_json"
fi

if python3 "$MIGRATE_PY" --v1-auth "$V1_AUTH" --v1-config "$V1_CFG" \
	--v2-config "$V2_CFG" --v2-pool "$V2_POOL" --service-json "$V2_SVC" migrate --yes >/dev/null 2>&1; then
	fail "Offline migrate unexpectedly succeeded"
else
	pass "Offline migrate refuses cleanly when V2 service is unavailable"
fi

# ---------------------------------------------------------------------------
# Start mock loopback V2 integration server
# ---------------------------------------------------------------------------
REQ_LOG="${TMP_DIR}/requests.log"
STATE_FILE="${TMP_DIR}/state.json"
PORT_FILE="${TMP_DIR}/port.txt"
printf '%s\n' '{"connected": ["opencode"], "received_keys": {}}' >"$STATE_FILE"

python3 - "$PORT_FILE" "$REQ_LOG" "$STATE_FILE" <<'PY' &
import base64, http.server, json, sys
from pathlib import Path

port_file = Path(sys.argv[1])
req_log = Path(sys.argv[2])
state_file = Path(sys.argv[3])
expected_auth = "Basic " + base64.b64encode(b"opencode:test-pw-42529").decode("ascii")

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def _auth_ok(self):
        if self.headers.get("Authorization") != expected_auth:
            self.send_response(401)
            self.end_headers()
            return False
        return True
    def do_GET(self):
        if not self._auth_ok():
            return
        with req_log.open("a", encoding="utf-8") as fh:
            fh.write(f"GET {self.path}\n")
        if self.path == "/api/integration":
            state = json.loads(state_file.read_text(encoding="utf-8"))
            connected = set(state["connected"])
            data = [
                {
                    "id": "opencode",
                    "name": "OpenCode",
                    "methods": [{"type": "key"}],
                    "connections": [{"type": "credential"}] if "opencode" in connected else [],
                },
                {
                    "id": "openrouter",
                    "name": "OpenRouter",
                    "methods": [{"type": "key"}, {"type": "env", "names": ["OPENROUTER_API_KEY"]}],
                    "connections": [{"type": "credential"}] if "openrouter" in connected else [],
                },
                {
                    "id": "anthropic",
                    "name": "Anthropic",
                    "methods": [{"type": "key"}],
                    "connections": [],
                },
            ]
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps({"location": {"directory": "/tmp"}, "data": data}).encode("utf-8"))
            return
        self.send_response(404)
        self.end_headers()
    def do_POST(self):
        if not self._auth_ok():
            return
        with req_log.open("a", encoding="utf-8") as fh:
            fh.write(f"POST {self.path}\n")
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length).decode("utf-8")) if length else {}
        if self.path.startswith("/api/integration/") and self.path.endswith("/connect/key"):
            pid = self.path[len("/api/integration/"):-len("/connect/key")]
            state = json.loads(state_file.read_text(encoding="utf-8"))
            if pid not in state["connected"]:
                state["connected"].append(pid)
            state["received_keys"][pid] = body.get("key")
            state_file.write_text(json.dumps(state), encoding="utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"ok":true}')
            return
        self.send_response(404)
        self.end_headers()

server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
port_file.write_text(str(server.server_address[1]), encoding="utf-8")
server.serve_forever()
PY
SERVER_PID=$!

for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	[[ -s "$PORT_FILE" ]] && break
	sleep 0.1
done
PORT="$(cat "$PORT_FILE")"
cat >"$V2_SVC" <<JSON
{
  "url": "http://127.0.0.1:${PORT}",
  "password": "test-pw-42529",
  "pid": ${SERVER_PID},
  "version": "2.4.6"
}
JSON
chmod 600 "$V2_SVC"

# ---------------------------------------------------------------------------
# Test 2: Online audit uses /api/integration only (never /api/credential)
# ---------------------------------------------------------------------------
printf 'Test 2: Online parity audit and secret-free contract\n'
audit_json=$(python3 "$MIGRATE_PY" --v1-auth "$V1_AUTH" --v1-config "$V1_CFG" \
	--v2-config "$V2_CFG" --v2-pool "$V2_POOL" --service-json "$V2_SVC" audit --format json)
if python3 - "$audit_json" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
assert data["service_online"] is True, data
assert [x["id"] for x in data["missing_api"]] == ["openrouter"], data
assert data["missing_api"][0]["supports_key"] is True, data
assert [x["id"] for x in data["missing_oauth"]] == ["google", "openai"], data
assert "AIDEVOPS_OPENAI_ADD_MODE=callback" in next(x["hint"] for x in data["missing_oauth"] if x["id"] == "openai")
assert data["missing_custom_providers"] == ["local-ollama"], data
PY
then
	pass "Online audit flags openrouter [api], google/openai [oauth], local-ollama [custom]"
else
	fail "Online audit JSON unexpected: $audit_json"
fi

if grep -Eq 'dummy-or-test-key-42529|dummy-opencode-key-already-present|oauth-secret-|test-pw-42529' <<<"$audit_json"; then
	fail "Online audit leaked secret value"
else
	pass "Online audit leaks zero secret values"
fi

# ---------------------------------------------------------------------------
# Test 3: OAuth refusal and API-key --dry-run + live migration
# ---------------------------------------------------------------------------
printf 'Test 3: OAuth refusal, --dry-run, and guided API-key migration\n'
oauth_out=$(python3 "$MIGRATE_PY" --v1-auth "$V1_AUTH" --v1-config "$V1_CFG" \
	--v2-config "$V2_CFG" --v2-pool "$V2_POOL" --service-json "$V2_SVC" \
	migrate --provider openai --yes 2>&1 || true)
if grep -q 'Refusing to copy OAuth tokens' <<<"$oauth_out" && grep -q 'AIDEVOPS_OPENAI_ADD_MODE=callback' <<<"$oauth_out"; then
	pass "OAuth migration refused with callback pool enrolment command"
else
	fail "OAuth refusal output unexpected: $oauth_out"
fi

dry_out=$(python3 "$MIGRATE_PY" --v1-auth "$V1_AUTH" --v1-config "$V1_CFG" \
	--v2-config "$V2_CFG" --v2-pool "$V2_POOL" --service-json "$V2_SVC" migrate --dry-run 2>&1)
if grep -q 'openrouter \[api\] (ready)' <<<"$dry_out" && ! grep -q 'POST ' "$REQ_LOG"; then
	pass "--dry-run previews openrouter without POSTing"
else
	fail "--dry-run unexpected: $dry_out"
fi

mig_out=$(python3 "$MIGRATE_PY" --v1-auth "$V1_AUTH" --v1-config "$V1_CFG" \
	--v2-config "$V2_CFG" --v2-pool "$V2_POOL" --service-json "$V2_SVC" \
	migrate --provider openrouter --yes 2>&1)
if grep -q 'openrouter: migrated' <<<"$mig_out" && grep -q 'Verified connected in V2 /api/integration: openrouter' <<<"$mig_out"; then
	pass "openrouter API key migrated and verified via /api/integration"
else
	fail "Live migration output unexpected: $mig_out"
fi

if grep -Eq 'dummy-or-test-key-42529|test-pw-42529|oauth-secret-' <<<"$mig_out"; then
	fail "Live migration leaked secret value"
else
	pass "Live migration prints zero secret values"
fi

if python3 - "$STATE_FILE" "$REQ_LOG" <<'PY'
import json, sys
from pathlib import Path
state = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
assert state["received_keys"].get("openrouter") == "dummy-or-test-key-42529", state
reqs = Path(sys.argv[2]).read_text(encoding="utf-8").splitlines()
assert not any("/api/credential" in line for line in reqs), reqs
assert "POST /api/integration/openrouter/connect/key" in reqs, reqs
PY
then
	pass "Mock V2 server received openrouter key via POST /connect/key and NEVER saw /api/credential"
else
	fail "Server state or request log assertions failed"
fi

# ---------------------------------------------------------------------------
# Test 4: Trust-boundary checks (symlink auth.json and non-loopback URL rejected)
# ---------------------------------------------------------------------------
printf 'Test 4: Symlink and non-loopback URL rejection\n'
SYMLINK_AUTH="${TMP_DIR}/symlink-auth.json"
ln -s "$V1_AUTH" "$SYMLINK_AUTH"
if python3 "$MIGRATE_PY" --v1-auth "$SYMLINK_AUTH" --service-json "$V2_SVC" migrate --yes >/dev/null 2>&1; then
	fail "Symlink V1 auth.json was not rejected"
else
	pass "Symlink V1 auth.json rejected"
fi

NON_LOOPBACK_SVC="${TMP_DIR}/non-loopback-service.json"
cat >"$NON_LOOPBACK_SVC" <<'JSON'
{"url": "http://192.0.2.10:4096", "password": "remote-password"}
JSON
non_loopback_out=$(python3 "$MIGRATE_PY" --v1-auth "$V1_AUTH" --service-json "$NON_LOOPBACK_SVC" migrate --yes 2>&1) && fail "Non-loopback service.json was not rejected" || {
	if grep -q 'opencode2 service unset hostname' <<<"$non_loopback_out"; then
		pass "Non-loopback service.json rejected with actionable guidance"
	else
		fail "Non-loopback rejection lacked actionable guidance: $non_loopback_out"
	fi
}

# Wildcard binds (0.0.0.0 / [::]) normalize to loopback; mesh IP & userinfo stay refused.
if python3 - "${AGENTS_SCRIPTS_DIR}/lib" "$TMP_DIR" <<'PY'
import json, sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
from opencode_v2_credential_io import describe_loopback_service_error, load_loopback_service
from opencode_v2_mcp_audit import load_loopback_service as mcp_load_loopback_service

assert load_loopback_service is mcp_load_loopback_service, "load_loopback_service should be shared"
tmp = Path(sys.argv[2])

svc_v4 = tmp / "wildcard-v4.json"
svc_v4.write_text(json.dumps({"url": "http://0.0.0.0:4096/", "password": "pw"}), encoding="utf-8")
res_v4 = load_loopback_service(svc_v4)
assert res_v4 is not None and res_v4[0] == "http://127.0.0.1:4096", res_v4

svc_v6 = tmp / "wildcard-v6.json"
svc_v6.write_text(json.dumps({"url": "http://[::]:4096", "password": "pw"}), encoding="utf-8")
res_v6 = load_loopback_service(svc_v6)
assert res_v6 is not None and res_v6[0] == "http://[::1]:4096", res_v6

svc_mesh = tmp / "mesh.json"
svc_mesh.write_text(json.dumps({"url": "http://100.64.0.5:4096", "password": "pw"}), encoding="utf-8")
assert load_loopback_service(svc_mesh) is None
err = describe_loopback_service_error(svc_mesh, "migrating history")
assert "100.64.0.5" in err and "opencode2 service unset hostname" in err, err

svc_userinfo = tmp / "userinfo.json"
userinfo_url = "http://" + "alice" + "@0.0.0.0:4096"
svc_userinfo.write_text(json.dumps({"url": userinfo_url, "password": "pw"}), encoding="utf-8")
assert load_loopback_service(svc_userinfo) is None
PY
then
	pass "Shared load_loopback_service normalizes 0.0.0.0/[::] and refuses mesh IP and userinfo"
else
	fail "Wildcard normalization / mesh refusal unit assertions failed"
fi

# ---------------------------------------------------------------------------
# Test 5: opencode-runtime-switch-helper.sh status and migrate-credentials
# ---------------------------------------------------------------------------
printf 'Test 5: opencode-runtime status and migrate-credentials CLI\n'
cat >"${HOME_DIR}/.local/bin/opencode2" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "${HOME_DIR}/.local/bin/opencode2"

# Reset openrouter in mock server so status reports it missing
printf '%s\n' '{"connected": ["opencode"], "received_keys": {}}' >"$STATE_FILE"
status_out=$(HOME="$HOME_DIR" XDG_CONFIG_HOME="${HOME_DIR}/.config" AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT" \
	OPENCODE_V2_BIN="${HOME_DIR}/.local/bin/opencode2" \
	bash "$SWITCH_HELPER" status 2>&1)
if grep -q 'V2 providers:' <<<"$status_out" && grep -q 'openrouter' <<<"$status_out" && grep -q 'migrate-credentials --dry-run' <<<"$status_out"; then
	pass "opencode-runtime status reports V2 provider parity and hint"
else
	fail "opencode-runtime status output unexpected: $status_out"
fi

cli_dry=$(HOME="$HOME_DIR" XDG_CONFIG_HOME="${HOME_DIR}/.config" AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT" \
	bash "$SWITCH_HELPER" migrate-credentials --dry-run 2>&1)
if grep -q 'openrouter \[api\]' <<<"$cli_dry"; then
	pass "opencode-runtime migrate-credentials --dry-run works via helper"
else
	fail "opencode-runtime migrate-credentials --dry-run unexpected: $cli_dry"
fi

# ---------------------------------------------------------------------------
# Test 6: GH#42570 automatic static V1 API-key migration during setup/auto-update
# ---------------------------------------------------------------------------
printf 'Test 6: setup _setup_opencode_v2_migrate_api_keys auto-migrates static API keys\n'
printf '%s\n' '{"connected": ["opencode"], "received_keys": {}}' >"$STATE_FILE"
# Opt-out must skip migration cleanly.
HOME="$HOME_DIR" AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT" AIDEVOPS_OPENCODE_V2_AUTO_MIGRATE_API_KEYS=0 bash -c '
	set -euo pipefail
	print_info() { printf "%s\n" "$1"; }
	source "'"${AGENTS_SCRIPTS_DIR}"'/setup/modules/mcp-setup.sh"
	_setup_opencode_v2_migrate_api_keys "'"${V2_CFG}"'"
' >/dev/null 2>&1
if jq -e '(.connected | index("openrouter")) == null' "$STATE_FILE" >/dev/null; then
	pass "AIDEVOPS_OPENCODE_V2_AUTO_MIGRATE_API_KEYS=0 skips auto-migration"
else
	fail "Auto-migration ran despite opt-out"
fi
auto_out=$(HOME="$HOME_DIR" AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT" bash -c '
	set -euo pipefail
	print_info() { printf "%s\n" "$1"; }
	source "'"${AGENTS_SCRIPTS_DIR}"'/setup/modules/mcp-setup.sh"
	_setup_opencode_v2_migrate_api_keys "'"${V2_CFG}"'"
' 2>&1)
if jq -e '(.connected | index("openrouter")) != null and .received_keys.openrouter == "dummy-or-test-key-42529"' "$STATE_FILE" >/dev/null &&
	[[ "$auto_out" != *"dummy-or-test-key-42529"* ]] &&
	[[ "$auto_out" == *"Verified connected in V2 /api/integration: openrouter"* ]]; then
	pass "setup auto-migrates static V1 API key into live V2 without logging secrets"
else
	fail "setup API-key auto-migration mismatch: out=$auto_out state=$(cat "$STATE_FILE")"
fi

# ---------------------------------------------------------------------------
# Test 7: GH#42590 V1 opencode.jsonc discovery, JSONC parsing, dry-run custom
# providers, and online-unlisted vs service-offline distinction
# ---------------------------------------------------------------------------
printf 'Test 7: GH#42590 opencode.jsonc custom providers and online-unlisted dry-run\n'
JSONC_HOME="${TMP_DIR}/jsonc-home"
mkdir -p "${JSONC_HOME}/.config/opencode" "${JSONC_HOME}/.local/share/opencode"
cat >"${JSONC_HOME}/.config/opencode/opencode.jsonc" <<'JSONC'
{
  // Top-level comment; URL string below must not be truncated at //
  "model": "custom-gw/my-model",
  /* Block comment */
  "provider": {
    "custom-gw": {
      "npm": "@ai-sdk/openai-compatible",
      "options": {
        "baseURL": "https://gateway.example.com/v1", // inline comment
        "timeout": 30000,
      },
    },
  },
}
JSONC
cat >"${JSONC_HOME}/.local/share/opencode/auth.json" <<'JSON'
{
  "openrouter": { "type": "api", "key": "dummy-or-key-42590" },
  "custom-gw": { "type": "api", "key": "dummy-gw-key-42590" }
}
JSON
chmod 600 "${JSONC_HOME}/.local/share/opencode/auth.json"
printf '%s\n' '{"connected": ["opencode"], "received_keys": {}}' >"$STATE_FILE"

jsonc_dry=$(HOME="$JSONC_HOME" AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT" \
	python3 "$MIGRATE_PY" --v2-config "$V2_CFG" --service-json "$V2_SVC" migrate --dry-run 2>&1)
if grep -q 'custom-gw \[custom-config\]' <<<"$jsonc_dry" &&
	grep -q 'custom-gw \[api\] (unlisted-in-v2)' <<<"$jsonc_dry" &&
	! grep -q 'custom-gw \[api\] (service-offline)' <<<"$jsonc_dry"; then
	pass "opencode.jsonc custom providers and online-unlisted status reported in migrate --dry-run"
else
	fail "opencode.jsonc dry-run output unexpected: $jsonc_dry"
fi

# Symlinked opencode.jsonc must still be refused (#aidevops:trust-boundary).
JSONC_SYM_HOME="${TMP_DIR}/jsonc-sym-home"
mkdir -p "${JSONC_SYM_HOME}/.config/opencode" "${JSONC_SYM_HOME}/.local/share/opencode"
ln -s "${JSONC_HOME}/.config/opencode/opencode.jsonc" "${JSONC_SYM_HOME}/.config/opencode/opencode.jsonc"
printf '{}\n' >"${JSONC_SYM_HOME}/.local/share/opencode/auth.json"
sym_audit=$(HOME="$JSONC_SYM_HOME" AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT" \
	python3 "$MIGRATE_PY" --v2-config "$V2_CFG" --service-json "$V2_SVC" audit --format json 2>&1)
if jq -e '.missing_custom_providers == []' <<<"$sym_audit" >/dev/null 2>&1; then
	pass "symlinked opencode.jsonc is refused by read_regular_jsonc"
else
	fail "symlinked opencode.jsonc was not refused: $sym_audit"
fi

# Sibling _opencode_v2_seed.py parses V1 opencode.jsonc cleanly.
SEED_V2_CFG="${TMP_DIR}/seed-v2-opencode.json"
printf '{}\n' >"$SEED_V2_CFG"
python3 "${AGENTS_SCRIPTS_DIR}/setup/_opencode_v2_seed.py" \
	"${JSONC_HOME}/.config/opencode/opencode.jsonc" "$SEED_V2_CFG" \
	"${TMP_DIR}/missing-v1-state.json" "${TMP_DIR}/missing-v2-state.json"
if jq -e '.model == "custom-gw/my-model"' "$SEED_V2_CFG" >/dev/null 2>&1; then
	pass "_opencode_v2_seed.py seeds model from V1 opencode.jsonc"
else
	fail "_opencode_v2_seed.py failed on opencode.jsonc: $(cat "$SEED_V2_CFG")"
fi

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
