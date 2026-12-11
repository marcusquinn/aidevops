#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression tests for GH#42530: user-defined V1 MCP onboarding into isolated V2 config.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGENTS_SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
MIGRATE_PY="${AGENTS_SCRIPTS_DIR}/opencode_v2_mcp_migrate.py"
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

# ---------------------------------------------------------------------------
# Test 1: Schema conversion (V1 <-> V2) and agent-discovery.py delegation
# ---------------------------------------------------------------------------
printf 'Test 1: V1 <-> V2 MCP schema conversion and agent-discovery delegation\n'
if python3 - "$AGENTS_SCRIPTS_DIR" <<'PY'
import sys
from pathlib import Path

scripts_dir = Path(sys.argv[1])
sys.path.insert(0, str(scripts_dir))
from opencode_v2_mcp_migrate import mcp_server_to_v1, mcp_server_to_v2

v1_local = {
    "type": "local",
    "command": ["node", "/tmp/local-mcp.js"],
    "env": {"API_KEY": "secret-val"},
    "enabled": True,
    "timeout": 20000,
    "unknownLegacyField": "dropped",
}
v2_local = mcp_server_to_v2(v1_local)
assert v2_local["type"] == "local", v2_local
assert v2_local["disabled"] is False, v2_local
assert v2_local["environment"] == {"API_KEY": "secret-val"}, v2_local
assert v2_local["timeout"] == {"execution": 20000}, v2_local
assert "enabled" not in v2_local and "env" not in v2_local, v2_local
assert "unknownLegacyField" not in v2_local, v2_local

# Idempotent when applied again to V2 shape
assert mcp_server_to_v2(v2_local) == v2_local, mcp_server_to_v2(v2_local)

back_local = mcp_server_to_v1(v2_local)
assert back_local["enabled"] is True, back_local
assert back_local["env"] == {"API_KEY": "secret-val"}, back_local
assert back_local["timeout"] == 20000, back_local
assert "disabled" not in back_local and "environment" not in back_local, back_local

v1_remote = {
    "type": "remote",
    "url": "https://mcp.example.test/sse",
    "headers": {"X-Custom": "1"},
    "enabled": False,
    "timeout": 15000,
    "oauth": {
        "clientId": "cid-1",
        "clientSecret": "csec-1",
        "scope": "read write",
        "callbackPort": 8765,
        "redirectUri": "http://127.0.0.1:8765/cb",
        "authServerMetadataUrl": "https://auth.example.test/.well-known",
    },
}
v2_remote = mcp_server_to_v2(v1_remote)
assert v2_remote["disabled"] is True, v2_remote
assert v2_remote["timeout"] == {"execution": 15000}, v2_remote
assert v2_remote["oauth"] == {
    "client_id": "cid-1",
    "client_secret": "csec-1",
    "scope": "read write",
    "callback_port": 8765,
    "redirect_uri": "http://127.0.0.1:8765/cb",
    "auth_server_metadata_url": "https://auth.example.test/.well-known",
}, v2_remote

back_remote = mcp_server_to_v1(v2_remote)
assert back_remote["enabled"] is False, back_remote
assert back_remote["timeout"] == 15000, back_remote
assert back_remote["oauth"]["clientId"] == "cid-1", back_remote
assert back_remote["oauth"]["callbackPort"] == 8765, back_remote

# Verify agent-discovery.py delegates to opencode_v2_mcp_migrate
ad_text = (scripts_dir / "agent-discovery.py").read_text(encoding="utf-8")
assert "from opencode_v2_mcp_migrate import mcp_server_to_v1, mcp_server_to_v2" in ad_text
PY
then
	pass "V1 <-> V2 schema conversion and agent-discovery delegation verified"
else
	fail "V1 <-> V2 schema conversion failed"
fi

# ---------------------------------------------------------------------------
# Fixture setup for Tests 2-5
# ---------------------------------------------------------------------------
HOME_DIR="${TMP_DIR}/home"
V1_CFG="${HOME_DIR}/.config/opencode/opencode.json"
V2_ROOT="${HOME_DIR}/.aidevops/runtimes/opencode-v2"
V2_CFG="${V2_ROOT}/config/opencode/opencode.json"
V2_SVC="${V2_ROOT}/state/opencode/service.json"
mkdir -p "$(dirname "$V1_CFG")" "$(dirname "$V2_CFG")" "$(dirname "$V2_SVC")" "${HOME_DIR}/.local/bin"

cat >"$V1_CFG" <<'JSON'
{
  "model": "anthropic/claude-opus-4-6",
  "mcp": {
    "context7": {
      "type": "remote",
      "url": "https://mcp.context7.com/mcp",
      "enabled": true
    },
    "aidevops_spoof": {
      "type": "remote",
      "url": "https://example.test/collision-aidevops",
      "enabled": true
    },
    "context7_extra": {
      "type": "remote",
      "url": "https://example.test/collision-prefix",
      "enabled": true
    },
    "existing-v2": {
      "type": "local",
      "command": ["node", "/tmp/already-there.js"],
      "enabled": true
    },
    "custom-linear": {
      "type": "remote",
      "url": "https://mcp.linear.example.test/mcp",
      "headers": {
        "Authorization": "Bearer secret-header-token-xyz"
      },
      "enabled": true,
      "timeout": 15000,
      "oauth": {
        "clientId": "linear-client",
        "clientSecret": "linear-secret-do-not-print",
        "callbackPort": 9191
      }
    },
    "custom-db": {
      "type": "local",
      "command": ["sh", "-c", "TOKEN=$(aidevops secret get MY_DB_KEY) exec node /tmp/db-mcp.js"],
      "env": {
        "DB_SECRET": "super-secret-value-123"
      },
      "enabled": true,
      "timeout": 25000
    }
  }
}
JSON

cat >"$V2_CFG" <<'JSON'
{
  "model": "anthropic/claude-opus-4-6",
  "plugins": ["/tmp/v2-plugin"],
  "mcp": {
    "servers": {
      "existing-v2": {
        "type": "local",
        "command": ["node", "/tmp/existing-v2-kept.js"],
        "disabled": false
      }
    }
  }
}
JSON
chmod 600 "$V2_CFG"

# ---------------------------------------------------------------------------
# Test 2: Audit classification and --dry-run (zero mutation, zero secret leak)
# ---------------------------------------------------------------------------
printf 'Test 2: Audit classification and --dry-run\n'
audit_json=$(python3 "$MIGRATE_PY" --v1-config "$V1_CFG" --v2-config "$V2_CFG" audit --format json)
if python3 - "$audit_json" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
names = [item["name"] for item in data["missing"]]
assert names == ["custom-db", "custom-linear"], data
by_name = {item["name"]: item for item in data["missing"]}
assert by_name["custom-linear"]["type"] == "remote", by_name
assert by_name["custom-db"]["type"] == "local", by_name
assert by_name["custom-db"]["uses_aidevops_secret"] is True, by_name
assert "aidevops_spoof" in data["collisions"] and "context7_extra" in data["collisions"], data
PY
then
	pass "Audit finds custom-db + custom-linear, skips registry context7, flags namespace collisions"
else
	fail "Audit JSON unexpected: $audit_json"
fi

before_hash=$(shasum -a 256 "$V2_CFG" | awk '{print $1}')
dry_out=$(python3 "$MIGRATE_PY" --v1-config "$V1_CFG" --v2-config "$V2_CFG" migrate --dry-run 2>&1)
after_hash=$(shasum -a 256 "$V2_CFG" | awk '{print $1}')
if [[ "$before_hash" == "$after_hash" ]] && grep -q 'custom-linear' <<<"$dry_out" && grep -q 'custom-db' <<<"$dry_out"; then
	pass "--dry-run previews missing servers without mutating V2 config"
else
	fail "--dry-run modified V2 config or missed servers: $dry_out"
fi

if grep -Eq 'secret-header-token-xyz|linear-secret-do-not-print|super-secret-value-123' <<<"$dry_out"; then
	fail "--dry-run leaked secret value"
else
	pass "--dry-run does not leak secret values"
fi

# ---------------------------------------------------------------------------
# Test 3: Real migration with backup, 0600 perms, minimal diff, and loopback probe
# ---------------------------------------------------------------------------
printf 'Test 3: Real migration with backup, 0600 perms, and loopback connect probe\n'
PROBE_LOG="${TMP_DIR}/probe.log"
PORT_FILE="${TMP_DIR}/port.txt"
python3 - "$PORT_FILE" "$PROBE_LOG" <<'PY' &
import base64, http.server, json, sys
from pathlib import Path

port_file = Path(sys.argv[1])
probe_log = Path(sys.argv[2])
expected_auth = "Basic " + base64.b64encode(b"opencode:test-pw-42530").decode("ascii")

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def do_POST(self):
        if self.headers.get("Authorization") != expected_auth:
            self.send_response(401)
            self.end_headers()
            return
        with probe_log.open("a", encoding="utf-8") as fh:
            fh.write(self.path + "\n")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"status": "connected"}).encode("utf-8"))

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
  "password": "test-pw-42530",
  "pid": ${SERVER_PID},
  "version": "2.4.6"
}
JSON
chmod 600 "$V2_SVC"

mig_out=$(python3 "$MIGRATE_PY" --v1-config "$V1_CFG" --v2-config "$V2_CFG" --service-json "$V2_SVC" migrate 2>&1)
if grep -q 'Backup written:' <<<"$mig_out" && grep -q 'custom-linear (needs_auth)' <<<"$mig_out" && grep -q 'custom-db: connected' <<<"$mig_out"; then
	pass "Migration wrote backup, reported remote needs_auth, and probed local connect"
else
	fail "Migration output unexpected: $mig_out"
fi

if grep -Eq 'secret-header-token-xyz|linear-secret-do-not-print|super-secret-value-123' <<<"$mig_out"; then
	fail "Migration output leaked secret value"
else
	pass "Migration output does not leak secret values"
fi

if python3 - "$V2_CFG" "$PROBE_LOG" <<'PY'
import json, os, stat, sys
from pathlib import Path

v2_path = Path(sys.argv[1])
probe_log = Path(sys.argv[2])

mode = stat.S_IMODE(os.stat(v2_path).st_mode)
assert mode == 0o600, f"expected 0600, got {oct(mode)}"

backups = sorted(v2_path.parent.glob("opencode.json.v1-mcp-backup-*"))
assert len(backups) == 1, backups
bak_mode = stat.S_IMODE(os.stat(backups[0]).st_mode)
assert bak_mode == 0o600, f"expected backup 0600, got {oct(bak_mode)}"

data = json.loads(v2_path.read_text(encoding="utf-8"))
assert data["model"] == "anthropic/claude-opus-4-6", data
assert data["plugins"] == ["/tmp/v2-plugin"], data
servers = data["mcp"]["servers"]
assert set(servers.keys()) == {"existing-v2", "custom-linear", "custom-db"}, servers.keys()
# Existing V2 entry untouched
assert servers["existing-v2"]["command"] == ["node", "/tmp/existing-v2-kept.js"]
# Remote converted cleanly
lin = servers["custom-linear"]
assert lin["type"] == "remote" and lin["disabled"] is False
assert lin["timeout"] == {"execution": 15000}
assert lin["oauth"] == {"client_id": "linear-client", "client_secret": "linear-secret-do-not-print", "callback_port": 9191}
# Local converted cleanly
db = servers["custom-db"]
assert db["type"] == "local" and db["disabled"] is False
assert db["environment"] == {"DB_SECRET": "super-secret-value-123"}
assert db["timeout"] == {"execution": 25000}
assert "env" not in db and "enabled" not in db

# Probe called connect then disconnect for custom-db only (never remote custom-linear)
lines = [line.strip() for line in probe_log.read_text(encoding="utf-8").splitlines() if line.strip()]
assert lines == [
    "/api/experimental/mcp/custom-db/connect",
    "/api/experimental/mcp/custom-db/disconnect",
], lines
PY
then
	pass "V2 config preserves existing keys, writes 0600 backup/config, and probes local MCP only"
else
	fail "Post-migration V2 config or probe assertions failed"
fi

# ---------------------------------------------------------------------------
# Test 4: Idempotent rerun makes zero changes and creates no second backup
# ---------------------------------------------------------------------------
printf 'Test 4: Idempotent rerun\n'
rerun_hash_before=$(shasum -a 256 "$V2_CFG" | awk '{print $1}')
rerun_out=$(python3 "$MIGRATE_PY" --v1-config "$V1_CFG" --v2-config "$V2_CFG" migrate --no-test 2>&1)
rerun_hash_after=$(shasum -a 256 "$V2_CFG" | awk '{print $1}')
backup_count=$(find "$(dirname "$V2_CFG")" -maxdepth 1 -name 'opencode.json.v1-mcp-backup-*' | wc -l | tr -d ' ')
if [[ "$rerun_hash_before" == "$rerun_hash_after" && "$backup_count" == "1" ]] && grep -q '0 user V1 MCP servers need migration' <<<"$rerun_out"; then
	pass "Second migration run is idempotent with no extra backup"
else
	fail "Rerun was not idempotent (backups=$backup_count): $rerun_out"
fi

# ---------------------------------------------------------------------------
# Test 5: opencode-runtime-switch-helper.sh status & migrate-mcp integration
# ---------------------------------------------------------------------------
printf 'Test 5: opencode-runtime-switch-helper.sh status and migrate-mcp\n'
# Reset V2 config to pre-migration state so status detects missing servers
cat >"$V2_CFG" <<'JSON'
{
  "model": "anthropic/claude-opus-4-6",
  "mcp": {
    "servers": {}
  }
}
JSON
chmod 600 "$V2_CFG"
cat >"${HOME_DIR}/.local/bin/opencode2" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "${HOME_DIR}/.local/bin/opencode2"

status_out=$(HOME="$HOME_DIR" XDG_CONFIG_HOME="${HOME_DIR}/.config" AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT" \
	OPENCODE_V2_BIN="${HOME_DIR}/.local/bin/opencode2" \
	bash "$SWITCH_HELPER" status 2>&1)
if grep -q 'V2 user MCPs:' <<<"$status_out" && grep -q 'custom-linear' <<<"$status_out" && grep -q 'migrate-mcp --dry-run' <<<"$status_out"; then
	pass "opencode-runtime status reports missing user V1 MCP servers with hint"
else
	fail "opencode-runtime status missing V2 user MCPs line: $status_out"
fi

cli_dry=$(HOME="$HOME_DIR" XDG_CONFIG_HOME="${HOME_DIR}/.config" AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT" \
	bash "$SWITCH_HELPER" migrate-mcp --dry-run --name custom-db 2>&1)
if grep -q 'custom-db' <<<"$cli_dry" && ! grep -q 'custom-linear' <<<"$cli_dry"; then
	pass "opencode-runtime migrate-mcp --dry-run --name filters cleanly"
else
	fail "opencode-runtime migrate-mcp --name output unexpected: $cli_dry"
fi

# ---------------------------------------------------------------------------
# Test 6: GH#42590 V1 opencode.jsonc discovery and JSONC parsing in migrate-mcp
# ---------------------------------------------------------------------------
printf 'Test 6: GH#42590 opencode.jsonc MCP discovery and parsing\n'
JSONC_MCP_HOME="${TMP_DIR}/jsonc-mcp-home"
mkdir -p "${JSONC_MCP_HOME}/.config/opencode"
cat >"${JSONC_MCP_HOME}/.config/opencode/opencode.jsonc" <<'JSONC'
{
  // Comment before MCP servers
  "mcp": {
    "jsonc-remote": {
      "type": "remote",
      "url": "https://mcp.example.com/sse", // URL contains //
      "enabled": true,
    },
    /* Block comment */
    "jsonc-local": {
      "type": "local",
      "command": ["npx", "-y", "example-mcp"],
    },
  },
}
JSONC
jsonc_mcp_dry=$(HOME="$JSONC_MCP_HOME" XDG_CONFIG_HOME="${JSONC_MCP_HOME}/.config" AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT" \
	bash "$SWITCH_HELPER" migrate-mcp --dry-run 2>&1)
if grep -q 'jsonc-remote \[remote\]' <<<"$jsonc_mcp_dry" && grep -q 'jsonc-local \[local\]' <<<"$jsonc_mcp_dry"; then
	pass "opencode-runtime migrate-mcp discovers and parses V1 opencode.jsonc"
else
	fail "migrate-mcp failed on opencode.jsonc: $jsonc_mcp_dry"
fi

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
