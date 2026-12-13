#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-model-availability-custom-provider.sh — GH#42627 regression suite.
#
# Verifies that custom providers declared in the active model routing table's
# `providers` section are discoverable, safely probeable (no-key and keyed),
# selectable by `resolve <tier>` / `resolve_dispatch_model_for_labels`, and
# fail-closed when unreachable, misconfigured, or undeclared.

set -uo pipefail

TEST_SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="${TEST_SCRIPTS_DIR}/model-availability-helper.sh"

TEST_RED=$'\033[0;31m'
TEST_GREEN=$'\033[0;32m'
TEST_RESET=$'\033[0m'

TESTS_RUN=0
TESTS_FAILED=0

print_result() {
	local name="$1" rc="$2" extra="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$rc" -eq 0 ]]; then
		printf '%sPASS%s %s\n' "$TEST_GREEN" "$TEST_RESET" "$name"
	else
		printf '%sFAIL%s %s %s\n' "$TEST_RED" "$TEST_RESET" "$name" "$extra"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

TEST_ROOT=$(mktemp -d)
SERVER_PID=""
cleanup() {
	if [[ -n "$SERVER_PID" ]]; then
		kill "$SERVER_PID" >/dev/null 2>&1 || true
		wait "$SERVER_PID" >/dev/null 2>&1 || true
	fi
	rm -rf "$TEST_ROOT"
	return 0
}
trap cleanup EXIT

export HOME="${TEST_ROOT}/home"
mkdir -p "${HOME}/.local/share/opencode" "${HOME}/.aidevops/.agent-workspace" "${HOME}/.config/aidevops"

# Isolate from host credentials/gopass
NO_GOPASS_BIN="${TEST_ROOT}/bin"
mkdir -p "$NO_GOPASS_BIN"
printf '%s\n' '#!/usr/bin/env bash' 'exit 1' >"${NO_GOPASS_BIN}/gopass"
chmod +x "${NO_GOPASS_BIN}/gopass"
export PATH="${NO_GOPASS_BIN}:${PATH}"
unset ANTHROPIC_API_KEY OPENAI_API_KEY GOOGLE_API_KEY GEMINI_API_KEY CUSTOM_GW_KEY AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST 2>/dev/null || true
export JSONC_DEFAULTS="${TEST_SCRIPTS_DIR}/../configs/aidevops.defaults.jsonc"

# Start local loopback mock HTTP server on an ephemeral port and reserve one closed port.
PORT_FILE="${TEST_ROOT}/server-port"
CLOSED_PORT_FILE="${TEST_ROOT}/closed-port"
cat >"${TEST_ROOT}/mock_server.py" <<'PY'
import http.server
import json
import os
import signal
import socket
import sys
import time

signal.signal(signal.SIGTERM, lambda *_: os._exit(0))

port_file, closed_port_file = sys.argv[1], sys.argv[2]

# Find a closed port by binding and immediately closing it.
closed_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
closed_sock.bind(("127.0.0.1", 0))
closed_port = closed_sock.getsockname()[1]
closed_sock.close()
with open(closed_port_file, "w", encoding="utf-8") as fh:
    fh.write(str(closed_port))


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return

    def _send_json(self, code, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/v1/models":
            self._send_json(200, {"object": "list", "data": [{"id": "studio-glm-5.3-flash"}]})
            return
        if self.path == "/api/tags":
            self._send_json(200, {"models": [{"name": "local-m1"}, {"name": "local-m2"}]})
            return
        if self.path == "/proxy/v1/models":
            self._send_json(200, {"object": "list", "data": [{"id": "proxy-m1"}]})
            return
        if self.path == "/auth/v1/models":
            if self.headers.get("Authorization") == "Bearer test-custom-token":
                self._send_json(200, {"object": "list", "data": [{"id": "gw-m1"}]})
            else:
                self._send_json(401, {"error": "unauthorized"})
            return
        if self.path == "/slow/v1/models":
            time.sleep(3)
            self._send_json(200, {"object": "list", "data": [{"id": "slow-m1"}]})
            return
        if self.path == "/rate-limit/v1/models":
            self._send_json(429, {"error": "rate_limited"})
            return
        if self.path == "/server-error/v1/models":
            self._send_json(503, {"error": "unavailable"})
            return
        self._send_json(404, {"error": "not_found"})


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
with open(port_file, "w", encoding="utf-8") as fh:
    fh.write(str(server.server_address[1]))
server.serve_forever()
PY

python3 "${TEST_ROOT}/mock_server.py" "$PORT_FILE" "$CLOSED_PORT_FILE" </dev/null >/dev/null 2>&1 &
SERVER_PID=$!

for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	[[ -s "$PORT_FILE" && -s "$CLOSED_PORT_FILE" ]] && break
	sleep 0.1
done

SERVER_PORT=$(cat "$PORT_FILE" 2>/dev/null || true)
CLOSED_PORT=$(cat "$CLOSED_PORT_FILE" 2>/dev/null || true)
if [[ -z "$SERVER_PORT" || -z "$CLOSED_PORT" ]]; then
	printf '%sFAIL%s mock HTTP server did not start\n' "$TEST_RED" "$TEST_RESET"
	exit 1
fi

ROUTING_TABLE="${TEST_ROOT}/custom-routing-table.json"
cat >"$ROUTING_TABLE" <<JSON
{
  "tiers": {
    "standard": {
      "models": ["studio-glm/studio-glm-5.3-flash", "anthropic/claude-sonnet-5-5"],
      "reasoning": { "studio-glm/studio-glm-5.3-flash": "medium" }
    },
    "simple": {
      "models": ["studio-down/studio-glm-5.3-flash", "studio-glm/studio-glm-5.3-flash"]
    }
  },
  "providers": {
    "studio-glm": {
      "endpoint": "http://127.0.0.1:${SERVER_PORT}/v1",
      "key_env": null,
      "probe_path": "/v1/models",
      "probe_timeout_seconds": 3
    },
    "studio-completions": {
      "endpoint": "http://127.0.0.1:${SERVER_PORT}/v1/chat/completions",
      "key_env": null,
      "probe_path": "/v1/models",
      "probe_timeout_seconds": 3
    },
    "studio-proxy-rel": {
      "endpoint": "http://127.0.0.1:${SERVER_PORT}/proxy/v1",
      "key_env": null,
      "probe_path": "models",
      "probe_timeout_seconds": 3
    },
    "studio-ollama-shape": {
      "endpoint": "http://127.0.0.1:${SERVER_PORT}/v1/chat/completions",
      "key_env": null,
      "probe_path": "/api/tags",
      "probe_timeout_seconds": 3
    },
    "studio-down": {
      "endpoint": "http://127.0.0.1:${CLOSED_PORT}/v1",
      "key_env": null,
      "probe_path": "/v1/models",
      "probe_timeout_seconds": 2
    },
    "custom-gw": {
      "endpoint": "http://127.0.0.1:${SERVER_PORT}/auth/v1/chat/completions",
      "key_env": "CUSTOM_GW_KEY",
      "probe_path": "/auth/v1/models",
      "probe_timeout_seconds": 3
    },
    "missing-key-env": {
      "endpoint": "http://127.0.0.1:${SERVER_PORT}/v1",
      "probe_path": "/v1/models"
    },
    "bad-scheme": {
      "endpoint": "file:///etc/passwd",
      "key_env": null
    },
    "bad-probe-path": {
      "endpoint": "http://127.0.0.1:${SERVER_PORT}/v1",
      "key_env": null,
      "probe_path": "//evil.example/v1/models"
    },
    "slow-local": {
      "endpoint": "http://127.0.0.1:${SERVER_PORT}/slow/v1",
      "key_env": null,
      "probe_path": "/slow/v1/models",
      "probe_timeout_seconds": 1
    },
    "rl-local": {
      "endpoint": "http://127.0.0.1:${SERVER_PORT}/rate-limit/v1",
      "key_env": null,
      "probe_path": "/rate-limit/v1/models",
      "probe_timeout_seconds": 3
    },
    "err-local": {
      "endpoint": "http://127.0.0.1:${SERVER_PORT}/server-error/v1",
      "key_env": null,
      "probe_path": "/server-error/v1/models",
      "probe_timeout_seconds": 3
    }
  }
}
JSON

export AIDEVOPS_MODEL_ROUTING_TABLE="$ROUTING_TABLE"

# Source helper to test internal resolvers directly
# shellcheck source=/dev/null
source "$HELPER" help >/dev/null 2>&1
set +e

# 1. Endpoint resolution (base /v1, full /v1/chat/completions, relative probe_path)
ep=$(get_provider_endpoint "studio-glm" 2>/dev/null)
rc=$?
if [[ "$rc" -eq 0 && "$ep" == "http://127.0.0.1:${SERVER_PORT}/v1/models" ]]; then
	print_result "get_provider_endpoint resolves base /v1 + /v1/models without duplication" 0
else
	print_result "get_provider_endpoint resolves base /v1 + /v1/models without duplication" 1 "(rc=$rc ep='$ep')"
fi

ep=$(get_provider_endpoint "studio-completions" 2>/dev/null)
rc=$?
if [[ "$rc" -eq 0 && "$ep" == "http://127.0.0.1:${SERVER_PORT}/v1/models" ]]; then
	print_result "get_provider_endpoint resolves full /v1/chat/completions + /v1/models" 0
else
	print_result "get_provider_endpoint resolves full /v1/chat/completions + /v1/models" 1 "(rc=$rc ep='$ep')"
fi

ep=$(get_provider_endpoint "studio-proxy-rel" 2>/dev/null)
rc=$?
if [[ "$rc" -eq 0 && "$ep" == "http://127.0.0.1:${SERVER_PORT}/proxy/v1/models" ]]; then
	print_result "get_provider_endpoint resolves relative probe_path on subpath" 0
else
	print_result "get_provider_endpoint resolves relative probe_path on subpath" 1 "(rc=$rc ep='$ep')"
fi

# 2. Key vars & known provider discovery
kv=$(get_provider_key_vars "studio-glm" 2>/dev/null)
rc=$?
if [[ "$rc" -eq 0 && -z "$kv" ]]; then
	print_result "get_provider_key_vars returns empty with rc=0 for key_env:null" 0
else
	print_result "get_provider_key_vars returns empty with rc=0 for key_env:null" 1 "(rc=$rc kv='$kv')"
fi

kv=$(get_provider_key_vars "custom-gw" 2>/dev/null)
rc=$?
if [[ "$rc" -eq 0 && "$kv" == "CUSTOM_GW_KEY" ]]; then
	print_result "get_provider_key_vars returns string key_env for keyed custom provider" 0
else
	print_result "get_provider_key_vars returns string key_env for keyed custom provider" 1 "(rc=$rc kv='$kv')"
fi

if is_known_provider "studio-glm"; then
	print_result "is_known_provider recognises declared custom provider" 0
else
	print_result "is_known_provider recognises declared custom provider" 1
fi

if is_known_provider "undeclared-remote"; then
	print_result "is_known_provider rejects undeclared provider" 1 "(unexpected rc=0)"
else
	print_result "is_known_provider rejects undeclared provider" 0
fi

# 3. Built-in providers keep exact existing behaviour
ep_local=$(get_provider_endpoint "local" 2>/dev/null)
ep_anth=$(get_provider_endpoint "anthropic" 2>/dev/null)
if [[ "$ep_local" == "http://localhost:8080/v1/models" && "$ep_anth" == "https://api.anthropic.com/v1/models" ]]; then
	print_result "built-in provider endpoints remain unchanged" 0
else
	print_result "built-in provider endpoints remain unchanged" 1 "(local='$ep_local' anthropic='$ep_anth')"
fi

# 4. Security: reject non-http(s) scheme and host-override probe_path
if get_provider_endpoint "bad-scheme" >/dev/null 2>&1; then
	print_result "get_provider_endpoint rejects file:// scheme" 1 "(unexpected rc=0)"
else
	print_result "get_provider_endpoint rejects file:// scheme" 0
fi

if get_provider_endpoint "bad-probe-path" >/dev/null 2>&1; then
	print_result "get_provider_endpoint rejects // host-override probe_path" 1 "(unexpected rc=0)"
else
	print_result "get_provider_endpoint rejects // host-override probe_path" 0
fi

# 5. Healthy local no-key custom provider via CLI check and resolve
check_out=$(bash "$HELPER" check "studio-glm/studio-glm-5.3-flash" --force 2>&1)
rc=$?
if [[ "$rc" -eq 0 ]]; then
	print_result "check studio-glm/studio-glm-5.3-flash --force reports healthy" 0
else
	print_result "check studio-glm/studio-glm-5.3-flash --force reports healthy" 1 "(rc=$rc out='$check_out')"
fi

resolved=$(bash "$HELPER" resolve standard 2>"${TEST_ROOT}/resolve-standard.err")
rc=$?
if [[ "$rc" -eq 0 && "$resolved" == "studio-glm/studio-glm-5.3-flash" ]]; then
	print_result "resolve standard selects healthy custom local primary" 0
else
	print_result "resolve standard selects healthy custom local primary" 1 "(rc=$rc resolved='$resolved' err='$(cat "${TEST_ROOT}/resolve-standard.err")')"
fi

# 6. Ollama-style {"models":[...]} response count recorded cleanly
bash "$HELPER" check "studio-ollama-shape" --force --quiet >/dev/null 2>&1
rc=$?
ollama_count=$(sqlite3 "${HOME}/.aidevops/.agent-workspace/model-availability.db" \
	"SELECT models_count FROM provider_health WHERE provider='studio-ollama-shape';" 2>/dev/null || echo "0")
if [[ "$rc" -eq 0 && "$ollama_count" == "2" ]]; then
	print_result "custom provider supports Ollama-style models array count" 0
else
	print_result "custom provider supports Ollama-style models array count" 1 "(rc=$rc count='$ollama_count')"
fi

# 7. Unreachable local custom provider fails closed and resolve falls through
bash "$HELPER" check "studio-down/studio-glm-5.3-flash" --force --quiet >/dev/null 2>&1
rc=$?
if [[ "$rc" -eq 1 ]]; then
	print_result "unreachable custom provider fails closed with exit 1" 0
else
	print_result "unreachable custom provider fails closed with exit 1" 1 "(rc=$rc)"
fi

resolved_fallback=$(bash "$HELPER" resolve simple 2>"${TEST_ROOT}/resolve-simple.err")
rc=$?
if [[ "$rc" -eq 0 && "$resolved_fallback" == "studio-glm/studio-glm-5.3-flash" ]]; then
	print_result "resolve falls through from down custom provider to next healthy candidate" 0
else
	print_result "resolve falls through from down custom provider to next healthy candidate" 1 "(rc=$rc resolved='$resolved_fallback' err='$(cat "${TEST_ROOT}/resolve-simple.err")')"
fi

# 8. Keyed custom provider: missing key -> 3, invalid key -> 3, valid key -> 0
bash "$HELPER" check "custom-gw/gw-m1" --force --quiet >/dev/null 2>&1
rc=$?
if [[ "$rc" -eq 3 ]]; then
	print_result "keyed custom provider without env key fails closed (exit 3)" 0
else
	print_result "keyed custom provider without env key fails closed (exit 3)" 1 "(rc=$rc)"
fi

CUSTOM_GW_KEY="wrong-token" bash "$HELPER" check "custom-gw/gw-m1" --force --quiet >/dev/null 2>&1
rc=$?
if [[ "$rc" -eq 3 ]]; then
	print_result "keyed custom provider with rejected key returns exit 3" 0
else
	print_result "keyed custom provider with rejected key returns exit 3" 1 "(rc=$rc)"
fi

CUSTOM_GW_KEY="test-custom-token" bash "$HELPER" check "custom-gw/gw-m1" --force --quiet >/dev/null 2>&1
rc=$?
if [[ "$rc" -eq 0 ]]; then
	print_result "keyed custom provider with valid Bearer key returns healthy (exit 0)" 0
else
	print_result "keyed custom provider with valid Bearer key returns healthy (exit 0)" 1 "(rc=$rc)"
fi

# 9. Missing key_env fails closed (not treated as no-key)
bash "$HELPER" check "missing-key-env/m1" --force --quiet >/dev/null 2>&1
rc=$?
if [[ "$rc" -eq 3 ]]; then
	print_result "custom provider omitting key_env fails closed with exit 3" 0
else
	print_result "custom provider omitting key_env fails closed with exit 3" 1 "(rc=$rc)"
fi

# 10. Undeclared remote provider still fails closed
bash "$HELPER" check "undeclared-remote/m1" --force --quiet >/dev/null 2>&1
rc=$?
if [[ "$rc" -eq 3 ]]; then
	print_result "undeclared provider fails closed with exit 3" 0
else
	print_result "undeclared provider fails closed with exit 3" 1 "(rc=$rc)"
fi

# 11. Invalid scheme fails closed during probe (never healthy)
bash "$HELPER" check "bad-scheme/m1" --force --quiet >/dev/null 2>&1
rc=$?
if [[ "$rc" -eq 1 ]]; then
	print_result "custom provider with file:// endpoint fails closed with exit 1" 0
else
	print_result "custom provider with file:// endpoint fails closed with exit 1" 1 "(rc=$rc)"
fi

# 12. probe_timeout_seconds enforced + HTTP 429 / 503 status codes
bash "$HELPER" check "slow-local" --force --quiet >/dev/null 2>&1
rc=$?
if [[ "$rc" -eq 1 ]]; then
	print_result "custom provider probe_timeout_seconds=1 times out slow endpoint (exit 1)" 0
else
	print_result "custom provider probe_timeout_seconds=1 times out slow endpoint (exit 1)" 1 "(rc=$rc)"
fi

bash "$HELPER" check "rl-local" --force --quiet >/dev/null 2>&1
rc=$?
if [[ "$rc" -eq 2 ]]; then
	print_result "custom provider HTTP 429 returns rate-limited (exit 2)" 0
else
	print_result "custom provider HTTP 429 returns rate-limited (exit 2)" 1 "(rc=$rc)"
fi

bash "$HELPER" check "err-local" --force --quiet >/dev/null 2>&1
rc=$?
if [[ "$rc" -eq 1 ]]; then
	print_result "custom provider HTTP 503 returns unhealthy (exit 1)" 0
else
	print_result "custom provider HTTP 503 returns unhealthy (exit 1)" 1 "(rc=$rc)"
fi

# 13. CLI parity: probe <custom>, mark-unavailable <custom>, and pulse-model-routing.sh
if bash "$HELPER" probe "studio-glm" --force --quiet >/dev/null 2>&1; then
	print_result "probe <custom-provider> succeeds" 0
else
	print_result "probe <custom-provider> succeeds" 1
fi

bash "$HELPER" mark-unavailable "studio-glm" "runtime_test" 120 --quiet >/dev/null 2>&1
rc_mark=$?
bash "$HELPER" check "studio-glm" --quiet >/dev/null 2>&1
rc_after=$?
if [[ "$rc_mark" -eq 0 && "$rc_after" -eq 1 ]]; then
	print_result "mark-unavailable marks custom provider unavailable in cache" 0
else
	print_result "mark-unavailable marks custom provider unavailable in cache" 1 "(mark=$rc_mark after=$rc_after)"
fi

bash "$HELPER" invalidate "studio-glm" >/dev/null 2>&1

# 14. GH#42649: model-scoped mark-unavailable <provider/model> overrides cache
# for that model only without marking sibling models or the provider unavailable.
bash "$HELPER" mark-unavailable "studio-glm/studio-glm-5.3-flash" "model_unavailable" 120 --quiet >/dev/null 2>&1
rc_model_mark=$?
bash "$HELPER" check "studio-glm/studio-glm-5.3-flash" --quiet >/dev/null 2>&1
rc_marked_model=$?
bash "$HELPER" check "studio-glm/sibling-model" --quiet >/dev/null 2>&1
rc_sibling_model=$?
bash "$HELPER" check "studio-glm" --quiet >/dev/null 2>&1
rc_provider_health=$?
if [[ "$rc_model_mark" -eq 0 && "$rc_marked_model" -eq 1 && "$rc_sibling_model" -eq 0 && "$rc_provider_health" -eq 0 ]]; then
	print_result "mark-unavailable <provider/model> marks only that model unavailable while keeping provider and siblings healthy" 0
else
	print_result "mark-unavailable <provider/model> marks only that model unavailable while keeping provider and siblings healthy" 1 "(mark=$rc_model_mark model=$rc_marked_model sibling=$rc_sibling_model provider=$rc_provider_health)"
fi

bash "$HELPER" invalidate "studio-glm/studio-glm-5.3-flash" >/dev/null 2>&1
bash "$HELPER" check "studio-glm/studio-glm-5.3-flash" --quiet >/dev/null 2>&1
rc_after_model_invalidate=$?
if [[ "$rc_after_model_invalidate" -eq 0 ]]; then
	print_result "invalidate <provider/model> clears model-scoped unavailable entry" 0
else
	print_result "invalidate <provider/model> clears model-scoped unavailable entry" 1 "(rc=$rc_after_model_invalidate)"
fi

bash "$HELPER" invalidate "studio-glm" >/dev/null 2>&1
MODEL_AVAILABILITY_HELPER="$HELPER"
# shellcheck source=/dev/null
source "${TEST_SCRIPTS_DIR}/pulse-model-routing.sh"
dispatch_model=$(resolve_dispatch_model_for_labels "bug,tier:standard,auto-dispatch")
if [[ "$dispatch_model" == "studio-glm/studio-glm-5.3-flash" ]]; then
	print_result "pulse resolve_dispatch_model_for_labels selects custom local primary for tier:standard" 0
else
	print_result "pulse resolve_dispatch_model_for_labels selects custom local primary for tier:standard" 1 "(got='$dispatch_model')"
fi

printf '\nResults: %d run, %d failed\n' "$TESTS_RUN" "$TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]]
