#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# test-headless-runtime-custom-provider-canary.sh — GH#42647 regression suite.
#
# Verifies that _prepare_canary_isolation / _run_canary_test project only the
# selected declared custom provider's non-secret definition into isolated V1/V2
# opencode.json, pass against a synthetic local HTTP fixture, never leak
# unrelated providers/credentials/interactive settings, fail closed on
# undeclared providers, malformed endpoints, or missing keyed credentials, and
# leave built-in provider canaries unchanged.

set -uo pipefail

TEST_SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="${TEST_SCRIPTS_DIR}/headless-runtime-helper.sh"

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

# Synthetic local OpenAI-compatible HTTP backend on an ephemeral loopback port.
PORT_FILE="${TEST_ROOT}/server-port"
cat >"${TEST_ROOT}/mock_llm.py" <<'PY'
import http.server
import json
import os
import signal
import sys

signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
port_file = sys.argv[1]


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return

    def _send(self, code, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or "0")
        raw = self.rfile.read(length) if length > 0 else b"{}"
        try:
            req = json.loads(raw.decode("utf-8"))
        except ValueError:
            req = {}
        if self.path == "/v1/chat/completions":
            self._send(200, {
                "id": "chatcmpl-canary",
                "model": req.get("model", ""),
                "choices": [{"message": {"role": "assistant", "content": "Four"}}],
            })
            return
        if self.path == "/keyed/v1/chat/completions":
            if self.headers.get("Authorization") == "Bearer test-gw-secret":
                self._send(200, {
                    "id": "chatcmpl-keyed",
                    "model": req.get("model", ""),
                    "choices": [{"message": {"role": "assistant", "content": "Four"}}],
                })
            else:
                self._send(401, {"error": "unauthorized"})
            return
        self._send(404, {"error": "not_found"})


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
with open(port_file, "w", encoding="utf-8") as fh:
    fh.write(str(server.server_address[1]))
server.serve_forever()
PY

python3 "${TEST_ROOT}/mock_llm.py" "$PORT_FILE" &
SERVER_PID=$!
for _ in $(seq 1 50); do
	[[ -s "$PORT_FILE" ]] && break
	sleep 0.1
done
PORT=$(cat "$PORT_FILE")
if [[ -z "$PORT" ]]; then
	printf 'ERROR: mock local LLM server did not start\n' >&2
	exit 1
fi

# Fake OpenCode binary that validates isolated opencode.json and calls the
# configured baseURL for non-builtin providers (reproducing GH#42647).
FAKE_BIN_DIR="${TEST_ROOT}/bin"
mkdir -p "$FAKE_BIN_DIR"
cat >"${FAKE_BIN_DIR}/opencode" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "--version" ]]; then
	printf '%s\n' "${FAKE_OPENCODE_VERSION:-1.19.6}"
	exit 0
fi
model=""
prev=""
for arg in "$@"; do
	if [[ "$prev" == "-m" ]]; then
		model="$arg"
		break
	fi
	prev="$arg"
done
cfg_file="${XDG_CONFIG_HOME}/opencode/opencode.json"
auth_file="${XDG_DATA_HOME}/opencode/auth.json"
if [[ -n "${CAPTURE_CONFIG_FILE:-}" && -f "$cfg_file" ]]; then
	cp "$cfg_file" "$CAPTURE_CONFIG_FILE"
fi
if [[ -n "${CAPTURE_AUTH_FILE:-}" && -f "$auth_file" ]]; then
	cp "$auth_file" "$CAPTURE_AUTH_FILE"
fi
if [[ -n "${CAPTURE_DB_MIGRATIONS:-}" ]]; then
	db_file="${XDG_DATA_HOME}/opencode/opencode.db"
	if [[ -f "$db_file" ]]; then
		python3 - "$db_file" "$CAPTURE_DB_MIGRATIONS" <<'PY' || true
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
rows = [r[0] for r in con.execute("SELECT id FROM migration")]
open(sys.argv[2], "w").write("\n".join(rows) + "\n")
PY
	fi
fi
provider="${model%%/*}"
model_id="${model#*/}"
if [[ "$provider" == "anthropic" ]]; then
	printf 'Four\n'
	exit 0
fi
profile="v1"
[[ "${FAKE_OPENCODE_VERSION:-1.19.6}" == 2.* ]] && profile="v2"
base_url=$(python3 - "$cfg_file" "$profile" "$provider" "$model_id" <<'PY'
import json, sys
cfg_path, profile, provider, model_id = sys.argv[1:5]
with open(cfg_path, encoding="utf-8") as fh:
    cfg = json.load(fh)
top_key = "providers" if profile == "v2" else "provider"
settings_key = "settings" if profile == "v2" else "options"
p_obj = (cfg.get(top_key) or {}).get(provider)
if not isinstance(p_obj, dict):
    print("Model unavailable" if profile == "v2" else "UnknownError: Unexpected server error", file=sys.stderr)
    sys.exit(1)
models = p_obj.get("models") or {}
if model_id not in models:
    print("Model unavailable", file=sys.stderr)
    sys.exit(1)
base_url = (p_obj.get(settings_key) or {}).get("baseURL", "")
if not base_url:
    print("UnknownError: Missing baseURL", file=sys.stderr)
    sys.exit(1)
print(base_url)
PY
)
auth_header=""
if [[ -n "${CUSTOM_GW_KEY:-}" ]]; then
	auth_header="Bearer ${CUSTOM_GW_KEY}"
fi
python3 - "$base_url" "$model_id" "$auth_header" <<'PY'
import json, sys
from urllib.request import Request, urlopen
base_url, model_id, auth = sys.argv[1:4]
headers = {"Content-Type": "application/json"}
if auth:
    headers["Authorization"] = auth
req = Request(
    f"{base_url.rstrip('/')}/chat/completions",
    data=json.dumps({"model": model_id, "messages": [{"role": "user", "content": "2+2"}]}).encode("utf-8"),
    headers=headers,
    method="POST",
)
with urlopen(req, timeout=5) as resp:
    data = json.loads(resp.read().decode("utf-8"))
print(data["choices"][0]["message"]["content"])
PY
EOF
chmod +x "${FAKE_BIN_DIR}/opencode"

# Create routing table with keyless, keyed, and malformed custom providers.
ROUTING_TABLE="${TEST_ROOT}/routing-table.json"
cat >"$ROUTING_TABLE" <<JSON
{
  "tiers": {
    "standard": {
      "models": ["studio-glm/studio-glm-5.3-flash"]
    }
  },
  "providers": {
    "studio-glm": {
      "endpoint": "http://127.0.0.1:${PORT}/v1/chat/completions",
      "key_env": null,
      "probe_path": "/v1/models"
    },
    "keyed-gw": {
      "endpoint": "http://127.0.0.1:${PORT}/keyed/v1",
      "key_env": "CUSTOM_GW_KEY",
      "probe_path": "/keyed/v1/models"
    },
    "bad-endpoint": {
      "endpoint": "ftp://127.0.0.1:${PORT}/v1",
      "key_env": null
    },
    "missing-endpoint": {
      "key_env": null
    }
  }
}
JSON

run_canary_case() {
	local case_dir="$1"
	local model="$2"
	local extra_env_profile="${3:-v1}"
	local extra_env_key="${4:-}"
	local capture_cfg="${case_dir}/captured-opencode.json"
	local capture_auth="${case_dir}/captured-auth.json"
	local fake_ver="1.19.6"
	[[ "$extra_env_profile" == "v2" ]] && fake_ver="2.0.12"
	mkdir -p "${case_dir}/runtime" "${case_dir}/home/.local/share/opencode" "${case_dir}/home/.config/opencode"
	# The invoking V2 session can export explicit paths that override fixture XDG.
	if env -u OPENCODE_CONFIG -u OPENCODE_CONFIG_DIR \
		HOME="${case_dir}/home" \
		XDG_CONFIG_HOME="${case_dir}/home/.config" \
		XDG_DATA_HOME="${case_dir}/home/.local/share" \
		PATH="${FAKE_BIN_DIR}:${PATH}" \
		OPENCODE_BIN="${FAKE_BIN_DIR}/opencode" \
		FAKE_OPENCODE_VERSION="$fake_ver" \
		AIDEVOPS_OPENCODE_PROFILE="$extra_env_profile" \
		AIDEVOPS_OPENCODE_V2_ROOT="${case_dir}/home/.aidevops/runtimes/opencode-v2" \
		AIDEVOPS_MODEL_ROUTING_TABLE="$ROUTING_TABLE" \
		AIDEVOPS_HEADLESS_RUNTIME_DIR="${case_dir}/runtime" \
		AIDEVOPS_SKIP_CANARY_NEG_CACHE=1 \
		CANARY_CACHE_TTL_SECONDS=0 \
		CANARY_TIMEOUT_SECONDS=10 \
		CAPTURE_CONFIG_FILE="$capture_cfg" \
		CAPTURE_AUTH_FILE="$capture_auth" \
		CAPTURE_DB_MIGRATIONS="${case_dir}/captured-migrations.txt" \
		CUSTOM_GW_KEY="$extra_env_key" \
		bash -c 'source "$1" help >/dev/null 2>&1; _run_canary_test "$2"' _ "$HELPER" "$model" \
		>"${case_dir}/canary.out" 2>&1; then
		return 0
	fi
	return 1
}

# Case 1: Declared keyless custom provider (routing-table only) passes V1 canary
c1="${TEST_ROOT}/case1"
if run_canary_case "$c1" "studio-glm/studio-glm-5.3-flash" "v1" &&
	jq -e '.provider["studio-glm"].options.baseURL == "http://127.0.0.1:'"$PORT"'/v1" and .provider["studio-glm"].models["studio-glm-5.3-flash"].name == "studio-glm-5.3-flash" and (.provider | keys == ["studio-glm"]) and ((.provider["studio-glm"].options | has("apiKey")) | not)' "${c1}/captured-opencode.json" >/dev/null 2>&1; then
	print_result "1: declared keyless custom provider passes V1 canary with routing-table baseURL" 0
else
	print_result "1: declared keyless custom provider passes V1 canary with routing-table baseURL" 1 "$(cat "${c1}/canary.out" 2>/dev/null || true)"
fi

# Case 2: Operator V1 opencode.json with unrelated providers, default_agent, and inline secrets
c2="${TEST_ROOT}/case2"
mkdir -p "${c2}/home/.config/opencode"
cat >"${c2}/home/.config/opencode/opencode.json" <<JSON
{
  "default_agent": "custom-broken-agent",
  "mcp": {"private-mcp": {"type": "local"}},
  "provider": {
    "studio-glm": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "Studio GLM",
      "options": {
        "baseURL": "http://127.0.0.1:${PORT}/v1",
        "apiKey": "must-not-copy-inline-secret",
        "headers": {"Authorization": "Bearer leak"}
      },
      "models": {
        "studio-glm-5.3-flash": {"name": "GLM 5.3 Flash"}
      }
    },
    "unrelated-provider": {
      "npm": "@ai-sdk/openai-compatible",
      "options": {"baseURL": "http://127.0.0.1:9999/v1", "apiKey": "other-secret"}
    }
  }
}
JSON
if run_canary_case "$c2" "studio-glm/studio-glm-5.3-flash" "v1" &&
	jq -e '
		(.provider | keys == ["studio-glm"])
		and .provider["studio-glm"].name == "Studio GLM"
		and .provider["studio-glm"].options.baseURL == "http://127.0.0.1:'"$PORT"'/v1"
		and ((.provider["studio-glm"].options | has("apiKey")) | not)
		and ((.provider["studio-glm"].options | has("headers")) | not)
		and ((has("default_agent")) | not)
		and ((has("mcp")) | not)
	' "${c2}/captured-opencode.json" >/dev/null 2>&1 &&
	! grep -q "must-not-copy-inline-secret\|other-secret\|unrelated-provider" "${c2}/captured-opencode.json"; then
	print_result "2: operator V1 config copies only selected provider and strips secrets/unrelated config" 0
else
	print_result "2: operator V1 config copies only selected provider and strips secrets/unrelated config" 1 "$(cat "${c2}/captured-opencode.json" 2>/dev/null || true)"
fi

# Case 3: Declared keyless custom provider passes V2 canary (providers + settings.baseURL)
c3="${TEST_ROOT}/case3"
mkdir -p "${c3}/home/.aidevops/runtimes/opencode-v2/config/opencode"
cat >"${c3}/home/.aidevops/runtimes/opencode-v2/config/opencode/opencode.json" <<JSON
{
  "providers": {
    "studio-glm": {
      "package": "@ai-sdk/openai-compatible",
      "name": "Studio V2",
      "settings": {
        "baseURL": "http://127.0.0.1:${PORT}/v1",
        "apiKey": "v2-inline-secret"
      },
      "models": {
        "studio-glm-5.3-flash": {"name": "GLM V2"}
      }
    },
    "other-v2": {
      "settings": {"baseURL": "http://127.0.0.1:9999/v1"}
    }
  }
}
JSON
if run_canary_case "$c3" "studio-glm/studio-glm-5.3-flash" "v2" &&
	jq -e '
		(.providers | keys == ["studio-glm"])
		and .providers["studio-glm"].package == "@ai-sdk/openai-compatible"
		and .providers["studio-glm"].settings.baseURL == "http://127.0.0.1:'"$PORT"'/v1"
		and ((.providers["studio-glm"].settings | has("apiKey")) | not)
	' "${c3}/captured-opencode.json" >/dev/null 2>&1; then
	print_result "3: declared keyless custom provider passes V2 canary without leaking secrets" 0
else
	print_result "3: declared keyless custom provider passes V2 canary without leaking secrets" 1 "$(cat "${c3}/canary.out" 2>/dev/null || true)"
fi

# Case 4: Declared keyed custom provider succeeds when key_env is set (key stays out of opencode.json)
c4="${TEST_ROOT}/case4"
if run_canary_case "$c4" "keyed-gw/gw-m1" "v1" "test-gw-secret" &&
	jq -e '.provider["keyed-gw"].options.baseURL == "http://127.0.0.1:'"$PORT"'/keyed/v1"' "${c4}/captured-opencode.json" >/dev/null 2>&1 &&
	! grep -q "test-gw-secret" "${c4}/captured-opencode.json"; then
	print_result "4: declared keyed custom provider passes with env key without writing key to config" 0
else
	print_result "4: declared keyed custom provider passes with env key without writing key to config" 1 "$(cat "${c4}/canary.out" 2>/dev/null || true)"
fi

# Case 5: Declared keyed custom provider with missing credential fails closed
c5="${TEST_ROOT}/case5"
if ! run_canary_case "$c5" "keyed-gw/gw-m1" "v1" "" &&
	[[ ! -f "${c5}/captured-opencode.json" ]]; then
	print_result "5: declared keyed custom provider with missing credential fails closed" 0
else
	print_result "5: declared keyed custom provider with missing credential fails closed" 1 "$(cat "${c5}/canary.out" 2>/dev/null || true)"
fi

# Case 6: Declared custom provider with malformed endpoint fails closed
c6="${TEST_ROOT}/case6"
if ! run_canary_case "$c6" "bad-endpoint/m1" "v1" &&
	[[ ! -f "${c6}/captured-opencode.json" ]]; then
	print_result "6: declared custom provider with malformed endpoint fails closed" 0
else
	print_result "6: declared custom provider with malformed endpoint fails closed" 1 "$(cat "${c6}/canary.out" 2>/dev/null || true)"
fi

# Case 7: Declared custom provider with missing endpoint fails closed
c7="${TEST_ROOT}/case7"
if ! run_canary_case "$c7" "missing-endpoint/m1" "v1" &&
	[[ ! -f "${c7}/captured-opencode.json" ]]; then
	print_result "7: declared custom provider with missing endpoint fails closed" 0
else
	print_result "7: declared custom provider with missing endpoint fails closed" 1 "$(cat "${c7}/canary.out" 2>/dev/null || true)"
fi

# Case 8: Undeclared custom provider is NOT copied from operator opencode.json and fails closed
c8="${TEST_ROOT}/case8"
mkdir -p "${c8}/home/.config/opencode"
cat >"${c8}/home/.config/opencode/opencode.json" <<JSON
{
  "provider": {
    "undeclared-local": {
      "npm": "@ai-sdk/openai-compatible",
      "options": {"baseURL": "http://127.0.0.1:${PORT}/v1"},
      "models": {"m1": {"name": "M1"}}
    }
  }
}
JSON
if ! run_canary_case "$c8" "undeclared-local/m1" "v1" &&
	jq -e '(has("provider") | not) and (has("providers") | not)' "${c8}/captured-opencode.json" >/dev/null 2>&1; then
	print_result "8: undeclared custom provider is never copied from operator config and fails closed" 0
else
	print_result "8: undeclared custom provider is never copied from operator config and fails closed" 1 "$(cat "${c8}/captured-opencode.json" 2>/dev/null || true)"
fi

# Case 9: Symlinked operator opencode.json is refused; routing-table fallback still works without following symlink
c9="${TEST_ROOT}/case9"
mkdir -p "${c9}/home/.config/opencode"
cat >"${c9}/symlink-target.json" <<JSON
{
  "provider": {
    "studio-glm": {
      "name": "SYMLINK_MARKER_SHOULD_NOT_LOAD",
      "options": {"baseURL": "http://127.0.0.1:${PORT}/v1"}
    }
  }
}
JSON
ln -s "${c9}/symlink-target.json" "${c9}/home/.config/opencode/opencode.json"
if run_canary_case "$c9" "studio-glm/studio-glm-5.3-flash" "v1" &&
	! grep -q "SYMLINK_MARKER_SHOULD_NOT_LOAD" "${c9}/captured-opencode.json"; then
	print_result "9: symlinked operator opencode.json is refused and falls back safely to routing table" 0
else
	print_result "9: symlinked operator opencode.json is refused and falls back safely to routing table" 1 "$(cat "${c9}/captured-opencode.json" 2>/dev/null || true)"
fi

# Case 10: Built-in provider canary leaves opencode.json unchanged and preserves scoped auth.json
c10="${TEST_ROOT}/case10"
mkdir -p "${c10}/home/.local/share/opencode"
cat >"${c10}/home/.local/share/opencode/auth.json" <<'JSON'
{
  "anthropic": {"type": "api", "key": "anth-test-key"},
  "openai": {"type": "api", "key": "openai-should-not-copy"}
}
JSON
if run_canary_case "$c10" "anthropic/claude-sonnet-5-5" "v1" &&
	jq -e '(has("provider") | not) and (has("providers") | not)' "${c10}/captured-opencode.json" >/dev/null 2>&1 &&
	jq -e 'has("anthropic") and (has("openai") | not)' "${c10}/captured-auth.json" >/dev/null 2>&1; then
	print_result "10: built-in provider canary config and scoped auth.json are unchanged" 0
else
	print_result "10: built-in provider canary config and scoped auth.json are unchanged" 1 "$(cat "${c10}/canary.out" 2>/dev/null || true)"
fi

# Case 11: V2 canary seeds its DB from the worker template (legacy import marked
# applied); V1 canary seeds no database; template stays unmodified.
MIGRATION_ID="20260805200742_import_legacy_credentials"
c11_template="${TEST_ROOT}/case11-template.db"
python3 - "$c11_template" "$MIGRATION_ID" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("CREATE TABLE migration (id TEXT PRIMARY KEY)")
con.execute("INSERT INTO migration VALUES (?)", (sys.argv[2],))
con.commit()
con.close()
PY
c11_sum_before=$(cksum <"$c11_template")
for c11 in "${TEST_ROOT}/case11-v2" "${TEST_ROOT}/case11-v1"; do
	mkdir -p "${c11}/home/.local/share/opencode"
	cat >"${c11}/home/.local/share/opencode/auth.json" <<'JSON'
{"anthropic": {"type": "oauth", "access": "a", "refresh": "r", "expires": 1}}
JSON
done
c11v2="${TEST_ROOT}/case11-v2"
c11v1="${TEST_ROOT}/case11-v1"
if AIDEVOPS_WORKER_DB_TEMPLATE="$c11_template" run_canary_case "$c11v2" "anthropic/claude-sonnet-5-5" "v2" &&
	grep -qx "$MIGRATION_ID" "${c11v2}/captured-migrations.txt" &&
	AIDEVOPS_WORKER_DB_TEMPLATE="$c11_template" run_canary_case "$c11v1" "anthropic/claude-sonnet-5-5" "v1" &&
	[[ ! -f "${c11v1}/captured-migrations.txt" ]] &&
	[[ "$(cksum <"$c11_template")" == "$c11_sum_before" ]]; then
	print_result "11: V2 canary DB is seeded with import marker; V1 seeds none; template untouched" 0
else
	print_result "11: V2 canary DB is seeded with import marker; V1 seeds none; template untouched" 1 "$(cat "${c11v2}/canary.out" 2>/dev/null || true)"
fi

# Case 12: with no worker template, the V2 canary seeds once from a shared
# schema whose ledger lacks the import marker. It must not publish a worker
# template and must drop the copied Anthropic OAuth before OpenCode starts.
c12="${TEST_ROOT}/case12"
c12_template="${TEST_ROOT}/case12-template.db"
c12_shared="${c12}/home/.aidevops/runtimes/opencode-v2/data/opencode/opencode.db"
mkdir -p "${c12}/home/.local/share/opencode" "${c12_shared%/*}"
python3 - "$c12_shared" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("CREATE TABLE migration (id TEXT PRIMARY KEY)")
con.execute("INSERT INTO migration VALUES ('20260101000000_older_migration')")
con.commit()
con.close()
PY
cat >"${c12}/home/.local/share/opencode/auth.json" <<'JSON'
{"anthropic": {"type": "oauth", "access": "a", "refresh": "r", "expires": 1}}
JSON
if AIDEVOPS_WORKER_DB_TEMPLATE="$c12_template" run_canary_case "$c12" "anthropic/claude-sonnet-5-5" "v2" &&
	grep -qx "20260101000000_older_migration" "${c12}/captured-migrations.txt" &&
	[[ ! -e "$c12_template" && ! -e "${c12}/captured-auth.json" ]] &&
	grep -q "reason=missing_legacy_import_marker" "${c12}/canary.out"; then
	print_result "12: unmarked shared-schema seed drops Anthropic OAuth and stores no template" 0
else
	print_result "12: unmarked shared-schema seed drops Anthropic OAuth and stores no template" 1 "$(cat "${c12}/canary.out" 2>/dev/null || true)"
fi

printf '\nResults: %d/%d passed\n' "$((TESTS_RUN - TESTS_FAILED))" "$TESTS_RUN"
[[ "$TESTS_FAILED" -eq 0 ]] || exit 1
exit 0
