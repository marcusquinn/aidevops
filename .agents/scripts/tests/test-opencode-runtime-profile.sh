#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/../../.." && pwd)
HELPER="$REPO_ROOT/.agents/scripts/opencode-runtime-profile.py"

assert_eq() {
	local label="$1"
	local expected="$2"
	local actual="$3"
	if [[ "$expected" != "$actual" ]]; then
		printf 'FAIL: %s: expected %s, got %s\n' "$label" "$expected" "$actual" >&2
		exit 1
	fi
}

test_file_mode() {
	local path="$1"
	if [[ "$(uname -s)" == "Darwin" ]]; then
		stat -f %Lp "$path"
	else
		stat -c %a "$path"
	fi
	return 0
}

assert_eq "default promoted to v2 after passing all 6 promotion gates (GH#35902)" "v2" "$(python3 "$HELPER" default)"
assert_eq "V1 package" "opencode-ai" "$(python3 "$HELPER" get v1 package)"
assert_eq "V2 package" "@opencode/cli" "$(python3 "$HELPER" get v2 package)"
assert_eq "V2 plugin entry" "v2.mjs" "$(python3 "$HELPER" get v2 pluginEntry)"
assert_eq "V2 config plugin target" "v2-plugin" "$(python3 "$HELPER" get v2 pluginConfigTarget)"
assert_eq "V2 detection" "v2" "$(python3 "$HELPER" detect 'OpenCode 2.0.3')"
assert_eq "explicit rollback selection" "v1" "$(AIDEVOPS_OPENCODE_PROFILE=v1 python3 "$HELPER" selected)"

SANDBOX=$(mktemp -d -t aidevops-opencode-profile.XXXXXX)
trap 'rm -rf "$SANDBOX"' EXIT
mkdir -p "$SANDBOX/bin"
cat >"$SANDBOX/bin/npm" <<'SHIM'
#!/usr/bin/env bash
[[ "${1:-}" == "view" && "${2:-}" == "@opencode/cli" ]] || exit 1
printf '2.0.3\n'
SHIM
cat >"$SANDBOX/bin/opencode2" <<'SHIM'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] || exit 1
printf '2.0.3\n'
SHIM
chmod +x "$SANDBOX/bin/npm" "$SANDBOX/bin/opencode2"

# GH#38922: one installed-major detector for every setup/config path.
fake_version_bin() {
	local name="$1"
	local output="$2"
	printf '#!/usr/bin/env bash\nprintf "%%s\\n" "%s"\n' "$output" >"$SANDBOX/bin/$name"
	chmod +x "$SANDBOX/bin/$name"
	printf '%s\n' "$SANDBOX/bin/$name"
	return 0
}
assert_eq "installed: real V2 output" "v2" "$(python3 "$HELPER" installed "$(fake_version_bin oc-v2 'opencode v2.3.0')")"
assert_eq "installed: bare V2 output" "v2" "$(python3 "$HELPER" installed "$(fake_version_bin oc-v2-bare '2.3.0')")"
assert_eq "installed: V1 output" "v1" "$(python3 "$HELPER" installed "$(fake_version_bin oc-v1 '1.19.6')")"
assert_eq "installed: newer major uses newest contract" "v2" "$(python3 "$HELPER" installed "$(fake_version_bin oc-v9 'opencode v9.0.0')")"
assert_eq "installed: shadowing Claude CLI" "" "$(python3 "$HELPER" installed "$(fake_version_bin oc-claude '2.1.0 (Claude Code)')")"
assert_eq "installed: unparseable output" "" "$(python3 "$HELPER" installed "$(fake_version_bin oc-bad 'nonsense')")"
assert_eq "installed: missing binary" "" "$(python3 "$HELPER" installed "$SANDBOX/bin/absent")"
mkdir -p "$SANDBOX/global-v2" "$SANDBOX/global-v1"
ln -s "$SANDBOX/bin/oc-v2" "$SANDBOX/global-v2/opencode"
ln -s "$SANDBOX/bin/oc-v1" "$SANDBOX/global-v1/opencode"
assert_eq "shared: installed V2 without override" "v2" \
	"$(env -u AIDEVOPS_OPENCODE_PROFILE -u OPENCODE_CONFIG -u OPENCODE_CONFIG_DIR -u XDG_CONFIG_HOME PATH="$SANDBOX/global-v2:$PATH" python3 "$HELPER" shared)"
assert_eq "shared: explicit V1 rollback wins" "v1" \
	"$(env -u OPENCODE_CONFIG -u OPENCODE_CONFIG_DIR -u XDG_CONFIG_HOME AIDEVOPS_OPENCODE_PROFILE=v1 PATH="$SANDBOX/global-v2:$PATH" python3 "$HELPER" shared)"
assert_eq "shared: isolated V2 session override ignored" "v1" \
	"$(AIDEVOPS_OPENCODE_PROFILE=v2 OPENCODE_CONFIG="$SANDBOX/isolated.json" PATH="$SANDBOX/global-v1:$PATH" \
		python3 "$HELPER" shared 2>/dev/null)"

# GH#42542: shared config must fail safe to v1 when global opencode is missing
# or V1, skip isolated V2 runtime bins on PATH, and ignore bare/isolated V2
# profile overrides against a global V1 binary.
PYTHON_BIN=$(command -v python3)
mkdir -p "$SANDBOX/empty-bin" "$SANDBOX/sys-bin" "$SANDBOX/fake-home/.aidevops/runtimes/opencode-v2/runtime/node_modules/.bin"
ln -s "$(command -v bash)" "$SANDBOX/sys-bin/bash"
ln -s "$(command -v env)" "$SANDBOX/sys-bin/env"
ln -s "$SANDBOX/bin/oc-v2" "$SANDBOX/fake-home/.aidevops/runtimes/opencode-v2/runtime/node_modules/.bin/opencode"
v2_bin_dir="$SANDBOX/fake-home/.aidevops/runtimes/opencode-v2/runtime/node_modules/.bin"
assert_eq "installed: skips isolated V2 bin and finds later global V1" "v1" \
	"$(HOME="$SANDBOX/fake-home" PATH="$v2_bin_dir:$SANDBOX/global-v1:$SANDBOX/sys-bin" "$PYTHON_BIN" "$HELPER" installed)"
assert_eq "installed: skips isolated V2 bin when no global opencode exists" "" \
	"$(HOME="$SANDBOX/fake-home" PATH="$v2_bin_dir:$SANDBOX/empty-bin:$SANDBOX/sys-bin" "$PYTHON_BIN" "$HELPER" installed)"
assert_eq "shared: missing global opencode fails safe to v1 despite default=v2" "v1" \
	"$(env -u AIDEVOPS_OPENCODE_PROFILE -u AIDEVOPS_OPENCODE_GLOBAL_V2 -u OPENCODE_CONFIG -u OPENCODE_CONFIG_DIR -u XDG_CONFIG_HOME \
		HOME="$SANDBOX/fake-home" PATH="$v2_bin_dir:$SANDBOX/empty-bin:$SANDBOX/sys-bin" "$PYTHON_BIN" "$HELPER" shared 2>/dev/null)"
assert_eq "shared: bare AIDEVOPS_OPENCODE_PROFILE=v2 refused when global opencode is V1" "v1" \
	"$(env -u OPENCODE_CONFIG -u OPENCODE_CONFIG_DIR -u XDG_CONFIG_HOME -u AIDEVOPS_OPENCODE_GLOBAL_V2 \
		AIDEVOPS_OPENCODE_PROFILE=v2 PATH="$SANDBOX/global-v1:$SANDBOX/sys-bin" "$PYTHON_BIN" "$HELPER" shared 2>/dev/null)"
assert_eq "shared: AIDEVOPS_OPENCODE_GLOBAL_V2=1 still refused when global opencode is V1" "v1" \
	"$(env -u OPENCODE_CONFIG -u OPENCODE_CONFIG_DIR -u XDG_CONFIG_HOME \
		AIDEVOPS_OPENCODE_PROFILE=v2 AIDEVOPS_OPENCODE_GLOBAL_V2=1 PATH="$SANDBOX/global-v1:$SANDBOX/sys-bin" "$PYTHON_BIN" "$HELPER" shared 2>/dev/null)"
assert_eq "shared: V2 XDG_CONFIG_HOME marks isolated session without OPENCODE_CONFIG" "v1" \
	"$(env -u OPENCODE_CONFIG -u OPENCODE_CONFIG_DIR \
		HOME="$SANDBOX/fake-home" XDG_CONFIG_HOME="$SANDBOX/fake-home/.aidevops/runtimes/opencode-v2/config" \
		AIDEVOPS_OPENCODE_PROFILE=v2 PATH="$SANDBOX/global-v1:$SANDBOX/sys-bin" "$PYTHON_BIN" "$HELPER" shared 2>/dev/null)"
assert_eq "shared: explicit AIDEVOPS_OPENCODE_GLOBAL_V2=1 succeeds when global opencode absent" "v2" \
	"$(env -u OPENCODE_CONFIG -u OPENCODE_CONFIG_DIR -u XDG_CONFIG_HOME \
		AIDEVOPS_OPENCODE_PROFILE=v2 AIDEVOPS_OPENCODE_GLOBAL_V2=1 PATH="$SANDBOX/empty-bin:$SANDBOX/sys-bin" "$PYTHON_BIN" "$HELPER" shared 2>/dev/null)"

status_json=$(PATH="$SANDBOX/bin:$PATH" AIDEVOPS_AGENTS_DIR="$REPO_ROOT/.agents" \
	AIDEVOPS_OPENCODE_PROFILE=v2 "$REPO_ROOT/.agents/scripts/opencode-pin-canary.sh" status --json)
assert_eq "V2 canary profile" "v2" "$(jq -r '.profile' <<<"$status_json")"
assert_eq "V2 canary package registry" "2.0.3" "$(jq -r '.registry_latest' <<<"$status_json")"
assert_eq "V2 canary metadata" "$(python3 "$HELPER" get v2 lastCanaryResult)" "$(jq -r '.last_canary_result' <<<"$status_json")"

# Exercise the actual setup entry point in an isolated home, never the live config.
export HOME="$SANDBOX/home" AIDEVOPS_AGENTS_DIR="$REPO_ROOT/.agents"
unset AIDEVOPS_OPENCODE_PROFILE OPENCODE_CONFIG OPENCODE_CONFIG_DIR XDG_CONFIG_HOME
unset AIDEVOPS_OPENCODE_V2_ROOT AIDEVOPS_OPENCODE_V2_CONFIG_HOME AIDEVOPS_OPENCODE_V2_CONFIG_DIR AIDEVOPS_OPENCODE_V2_CONFIG
unset AIDEVOPS_OAUTH_POOL_FILE AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE AIDEVOPS_OPENCODE_V2_DATA_HOME AIDEVOPS_OPENCODE_V2_STATE_HOME
unset AIDEVOPS_PROVIDER_ALLOWLIST AIDEVOPS_MODEL_ALLOWLIST AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST
export PATH="$SANDBOX/bin:$PATH"
mkdir -p "$HOME/.config/opencode/plugins" "$HOME/.aidevops/agents/plugins/opencode-aidevops/v2-plugin"
touch "$HOME/.aidevops/agents/plugins/opencode-aidevops/index.mjs"
# The real OpenCode 2 binary prints `opencode vX.Y.Z` (GH#38922).
cat >"$SANDBOX/bin/opencode" <<'SHIM'
#!/usr/bin/env bash
printf '%s\n' "${TEST_OPENCODE_VERSION:-opencode v2.2.6}"
SHIM
chmod +x "$SANDBOX/bin/opencode"
print_info() { return 0; }
print_success() { return 0; }
print_warning() { return 0; }
print_skip() { return 0; }
setup_track_skipped() { return 0; }
setup_track_deferred() { return 0; }
setup_track_configured() { return 0; }
opencode_config_path_is_v2_owned() { return 1; }
find_opencode_config() {
	printf '%s\n' "$HOME/.config/opencode/opencode.json"
	return 0
}
aidevops_opencode_profile_id() {
	printf '%s\n' "${AIDEVOPS_OPENCODE_PROFILE:-v1}"
	return 0
}
# shellcheck source=/dev/null
source "$REPO_ROOT/.agents/scripts/setup/modules/mcp-setup.sh"
config="$HOME/.config/opencode/opencode.json"
managed="$HOME/.aidevops/agents/plugins/opencode-aidevops"
jq -n --arg old "file://$managed/index.mjs" --arg current "file://$managed/v2-plugin" \
	'{plugin:[$old,"file:///foreign/plugins/opencode-aidevops/index.mjs"],plugins:[$current,"other-plugin"]}' >"$config"
ln -s "$managed" "$HOME/.config/opencode/plugins/opencode-aidevops"
chmod 755 "$HOME/.config" "$HOME/.config/opencode"
AIDEVOPS_INSTALL_OPENCODE2_PREVIEW=0 setup_opencode_runtime_plugins
jq -e --arg url "file://$managed/v2-plugin" \
	'(.plugins | index($url)) != null and (.plugins | index("other-plugin")) != null and (.plugins | index("file:///foreign/plugins/opencode-aidevops/index.mjs")) != null and (has("plugin") | not)' "$config" >/dev/null
[[ ! -L "$HOME/.config/opencode/plugins/opencode-aidevops" ]]
assert_eq "global config mode unchanged" "755" "$(test_file_mode "$HOME/.config/opencode")"
before=$(<"$config")
AIDEVOPS_INSTALL_OPENCODE2_PREVIEW=0 setup_opencode_runtime_plugins
assert_eq "v2 registration is idempotent" "$before" "$(<"$config")"
AIDEVOPS_OPENCODE_PROFILE=v1 AIDEVOPS_INSTALL_OPENCODE2_PREVIEW=0 setup_opencode_runtime_plugins
jq -e --arg url "file://$managed/index.mjs" '(.plugin | index($url)) != null and (has("plugins") | not)' "$config" >/dev/null
[[ -L "$HOME/.config/opencode/plugins/opencode-aidevops" ]]
TEST_OPENCODE_VERSION=1.19.5 AIDEVOPS_INSTALL_OPENCODE2_PREVIEW=1 setup_opencode_runtime_plugins
jq -e 'has("plugin") and (has("plugins") | not)' "$config" >/dev/null
TEST_OPENCODE_VERSION=nonsense AIDEVOPS_INSTALL_OPENCODE2_PREVIEW=0 setup_opencode_runtime_plugins
jq -e 'has("plugin") and (has("plugins") | not)' "$config" >/dev/null
AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_runtime_plugins
jq -e 'has("plugins")' "$HOME/.aidevops/runtimes/opencode-v2/config/opencode/opencode.json" >/dev/null

# GH#42406: isolated V2 setup seeds non-secret V1 preferences (model, default_agent,
# agent.<name>.variant -> agents.<name>.variant) without copying provider credentials
# or overwriting existing V2 settings.
v2_config="$HOME/.aidevops/runtimes/opencode-v2/config/opencode/opencode.json"
jq -n '{
  model: "anthropic/claude-opus-5-5",
  default_agent: "Build+",
  agent: {"Build+": {variant: "high", model: "anthropic/claude-opus-5-5"}},
  provider: {anthropic: {options: {apiKey: "secret-must-not-copy"}}}
}' >"$config"
printf '{"plugins":["file://existing"]}\n' >"$v2_config"
AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_runtime_plugins
jq -e '.model == "anthropic/claude-opus-5-5" and .default_agent == "Build+" and .agents["Build+"].variant == "high" and (has("provider") | not)' "$v2_config" >/dev/null
# Existing V2 user override must never be clobbered on rerun.
jq '.model = "openai/gpt-5.4" | .agents["Build+"].variant = "medium"' "$v2_config" >"${v2_config}.tmp" && mv "${v2_config}.tmp" "$v2_config"
AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_runtime_plugins
jq -e '.model == "openai/gpt-5.4" and .agents["Build+"].variant == "medium"' "$v2_config" >/dev/null

# GH#42406: v2-readiness requires both auth and model.
if env -u ANTHROPIC_API_KEY -u OPENAI_API_KEY -u OPENROUTER_API_KEY -u GEMINI_API_KEY -u GOOGLE_GENERATIVE_AI_API_KEY -u XAI_API_KEY -u DEEPSEEK_API_KEY \
	python3 "$HELPER" v2-readiness >/dev/null 2>&1; then
	printf 'FAIL: v2-readiness should fail without V2 auth\n' >&2
	exit 1
fi
if env -u ANTHROPIC_API_KEY -u OPENAI_API_KEY -u OPENROUTER_API_KEY -u GEMINI_API_KEY -u GOOGLE_GENERATIVE_AI_API_KEY -u XAI_API_KEY -u DEEPSEEK_API_KEY \
	python3 "$HELPER" v2-readiness --headless >/dev/null 2>&1; then
	printf 'FAIL: v2-readiness --headless should still fail without V2 auth\n' >&2
	exit 1
fi
# GH#42786: even an authenticated aggregator cannot authorize a direct route.
printf '{"model":"anthropic/claude-opus-5-5","default_agent":"Build+"}\n' >"$v2_config"
mkdir -p "$HOME/.aidevops/runtimes/opencode-v2/data/opencode"
auth_file="$HOME/.aidevops/runtimes/opencode-v2/data/opencode/auth.json"
printf '{"openrouter":{"type":"api","key":"fixture"}}\n' >"$auth_file"
for mode in '' --headless --acp; do
	if reason=$(env -u ANTHROPIC_API_KEY python3 "$HELPER" v2-readiness ${mode:+"$mode"}); then
		printf 'FAIL: unrelated credential accepted for Anthropic (%s)\n' "$mode" >&2
		exit 1
	fi
	assert_eq "V2 missing provider $mode" "no V2 auth configured for anthropic" "$reason"
done
rm -f "$auth_file"
mkdir -p "$HOME/.aidevops/runtimes/opencode-v2/auth"
printf '{"providers":{"anthropic":{"accounts":[{"email":"a@example.com","enabled":true}]}}}\n' >"$HOME/.aidevops/runtimes/opencode-v2/auth/oauth-pool.json"
assert_eq "v2-readiness with pool + model" "ready" "$(env -u ANTHROPIC_API_KEY -u OPENAI_API_KEY python3 "$HELPER" v2-readiness)"

# GH#42798: a per-member pin replaces the shared model and passes the same checks.
assert_eq "pinned ACP route" '{"agent": "Build+", "model": "anthropic/claude-sonnet-5-5"}' \
	"$(python3 "$HELPER" v2-readiness --acp --model anthropic/claude-sonnet-5-5)"
if reason=$(env -u OPENAI_API_KEY python3 "$HELPER" v2-readiness --acp --model openai/gpt-6.3-astra); then
	printf 'FAIL: pin to an unauthenticated provider accepted\n' >&2
	exit 1
fi
assert_eq "unauthenticated pin refused" "no V2 auth configured for openai" "$reason"
if reason=$(python3 "$HELPER" v2-readiness --acp --model openrouter/openai/example); then
	printf 'FAIL: pin to an aggregator accepted without opt-in\n' >&2
	exit 1
fi
assert_eq "aggregator pin refused" "V2 provider/model not allowed: openrouter/openai/example" "$reason"
if python3 "$HELPER" v2-readiness --headless --model anthropic/claude-sonnet-5-5 >/dev/null 2>&1; then
	printf 'FAIL: --model accepted outside --acp\n' >&2
	exit 1
fi
# An operator-declared endpoint (local OpenAI-compatible server) is routable,
# still subject to the provider policy.
printf '{"model":"anthropic/claude-opus-5-5","default_agent":"Build+","provider":{"lmstudio":{"npm":"@ai-sdk/openai-compatible","options":{"baseURL":"http://127.0.0.1:1234/v1"}}}}\n' >"$v2_config"
assert_eq "endpoint provider pin" '{"agent": "Build+", "model": "lmstudio/qwen3-8b"}' \
	"$(python3 "$HELPER" v2-readiness --acp --model lmstudio/qwen3-8b)"
if reason=$(AIDEVOPS_PROVIDER_ALLOWLIST=anthropic python3 "$HELPER" v2-readiness --acp --model lmstudio/qwen3-8b); then
	printf 'FAIL: provider allowlist bypassed by a pin\n' >&2
	exit 1
fi
assert_eq "allowlist applies to pins" "V2 provider/model not allowed: lmstudio/qwen3-8b" "$reason"
# A built-in provider with only a base-URL override still needs credentials.
printf '{"model":"anthropic/claude-opus-5-5","default_agent":"Build+","provider":{"openai":{"options":{"baseURL":"https://proxy.example.invalid/v1"}}}}\n' >"$v2_config"
if reason=$(env -u OPENAI_API_KEY python3 "$HELPER" v2-readiness --acp --model openai/gpt-6.3-astra); then
	printf 'FAIL: base-URL override treated as credentials\n' >&2
	exit 1
fi
assert_eq "base-URL override still needs auth" "no V2 auth configured for openai" "$reason"
printf '{"model":"anthropic/claude-opus-5-5","default_agent":"Build+"}\n' >"$v2_config"

# GH#43503: headless launches pass -m explicitly; when AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST
# excludes opencode.json's interactive default provider, v2-readiness --headless checks
# headless-allowed V2 auth instead of rejecting V2 on the interactive default model.
if reason=$(env -u ANTHROPIC_API_KEY -u OPENAI_API_KEY AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST=openai \
	python3 "$HELPER" v2-readiness --headless); then
	printf 'FAIL: headless allowlist accepted without auth for allowed provider\n' >&2
	exit 1
fi
assert_eq "headless allowlist still requires allowed V2 auth" "no V2 auth configured for an allowed provider" "$reason"
printf '{"openai":{"type":"oauth","refresh":"fixture"}}\n' >"$auth_file"
assert_eq "headless allowlist ignores excluded interactive default model" "ready" \
	"$(env -u ANTHROPIC_API_KEY -u OPENAI_API_KEY AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST=openai python3 "$HELPER" v2-readiness --headless)"
assert_eq "interactive readiness ignores headless allowlist" "ready" \
	"$(env -u ANTHROPIC_API_KEY -u OPENAI_API_KEY AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST=openai python3 "$HELPER" v2-readiness)"
if reason=$(env -u ANTHROPIC_API_KEY -u OPENAI_API_KEY AIDEVOPS_PROVIDER_ALLOWLIST=anthropic AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST=openai \
	python3 "$HELPER" v2-readiness --headless); then
	printf 'FAIL: global provider allowlist bypassed by headless allowlist\n' >&2
	exit 1
fi
assert_eq "global provider allowlist still enforced" "no V2 auth configured for an allowed provider" "$reason"
rm -f "$auth_file"

# GH#42535: v2-readiness accepts non-free V2 state/opencode/model.json entries,
# rejects free-only state entries, and --headless requires auth only.
printf '{"plugins":["file://existing"],"default_agent":"Build+"}\n' >"$v2_config"
v2_state_dir="$HOME/.aidevops/runtimes/opencode-v2/state/opencode"
mkdir -p "$v2_state_dir"
assert_eq "v2-readiness --headless with auth and no model" "ready" "$(env -u ANTHROPIC_API_KEY -u OPENAI_API_KEY python3 "$HELPER" v2-readiness --headless)"
printf '{"recent":[{"providerID":"opencode","modelID":"big-pickle"},{"providerID":"openrouter","modelID":"foo-free"}]}\n' >"${v2_state_dir}/model.json"
if env -u ANTHROPIC_API_KEY -u OPENAI_API_KEY -u OPENROUTER_API_KEY -u GEMINI_API_KEY -u GOOGLE_GENERATIVE_AI_API_KEY -u XAI_API_KEY -u DEEPSEEK_API_KEY \
	python3 "$HELPER" v2-readiness >/dev/null 2>&1; then
	printf 'FAIL: v2-readiness should reject free-only model.json entries\n' >&2
	exit 1
fi
printf '{"recent":[{"providerID":"anthropic","modelID":"claude-opus-5-5"}],"variant":{"anthropic/claude-opus-5-5":"high"}}\n' >"${v2_state_dir}/model.json"
assert_eq "v2-readiness with state/opencode/model.json" "ready" "$(env -u ANTHROPIC_API_KEY -u OPENAI_API_KEY python3 "$HELPER" v2-readiness)"

# GH#42535: V1-to-V2 seeding falls back to V1 state/opencode/model.json when V1
# opencode.json omits `model`, skipping free entries and preserving existing V2 state.
v1_state_dir="$HOME/.local/state/opencode"
mkdir -p "$v1_state_dir"
jq -n '{default_agent: "Build+", agent: {"Build+": {mode: "primary"}}}' >"$config"
printf '{"recent":[{"providerID":"opencode","modelID":"flint-v1.1-free"},{"providerID":"anthropic","modelID":"claude-opus-5-5"}],"variant":{"anthropic/claude-opus-5-5":"xhigh"}}\n' >"${v1_state_dir}/model.json"
# When V2 state/opencode/model.json already holds a non-free model, do not overwrite with V1 state model.
printf '{"plugins":["file://existing"],"default_agent":"Build+"}\n' >"$v2_config"
AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_runtime_plugins
jq -e '(has("model") | not)' "$v2_config" >/dev/null
# When V2 has no state/opencode/model.json, seed model and variant from V1 state/opencode/model.json.
rm -f "${v2_state_dir}/model.json"
AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_runtime_plugins
jq -e '.model == "anthropic/claude-opus-5-5" and .agents["Build+"].variant == "xhigh"' "$v2_config" >/dev/null

# GH#42570: legacy isolated V2 OAuth pool automatically merges into unified
# ~/.aidevops/oauth-pool.json under .lock.d and archives to .migrated.
unified_pool="$HOME/.aidevops/oauth-pool.json"
legacy_v2_pool="$HOME/.aidevops/runtimes/opencode-v2/auth/oauth-pool.json"
cat >"$unified_pool" <<'JSON'
{
  "anthropic": [
    {"email": "keep@example.com", "status": "active", "expires": 2000},
    {"email": "upgrade@example.com", "status": "active", "expires": 1000}
  ]
}
JSON
cat >"$legacy_v2_pool" <<'JSON'
{
  "anthropic": [
    {"email": "keep@example.com", "status": "auth-error", "expires": 9999},
    {"email": "upgrade@example.com", "status": "active", "expires": 3000},
    {"email": "only-v2@example.com", "status": "active", "expires": 1500}
  ],
  "openai": [
    {"email": "oa@example.com", "status": "active", "expires": 2500}
  ]
}
JSON
AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_runtime_plugins
[[ ! -e "$legacy_v2_pool" && -f "${legacy_v2_pool}.migrated" ]]
jq -e '(.anthropic | length == 3)
  and (.anthropic[] | select(.email == "keep@example.com") | .status == "active" and .expires == 2000)
  and (.anthropic[] | select(.email == "upgrade@example.com") | .expires == 3000)
  and (.anthropic[] | select(.email == "only-v2@example.com") | .expires == 1500)
  and (.openai | length == 1 and .[0].email == "oa@example.com")' "$unified_pool" >/dev/null
assert_eq "v2-readiness resolves unified pool after migration" "ready" "$(env -u ANTHROPIC_API_KEY -u OPENAI_API_KEY python3 "$HELPER" v2-readiness)"

# GH#42588: when a live V2 service still pins the legacy OAuth pool in its env,
# setup merges accounts into unified_pool but retains legacy_v2_pool until restart.
rm -f "${legacy_v2_pool}.migrated"
cat >"$legacy_v2_pool" <<'JSON'
{
  "anthropic": [
    {"email": "live-svc@example.com", "status": "active", "expires": 4000}
  ]
}
JSON
AIDEVOPS_OAUTH_POOL_FILE="$legacy_v2_pool" python3 -c 'import time; time.sleep(30)' &
live_legacy_pid=$!
trap 'kill "$live_legacy_pid" 2>/dev/null || true; rm -rf "$SANDBOX"' EXIT
mkdir -p "${v2_state_dir}"
printf '{"pid": %d, "url": "http://127.0.0.1:4096"}\n' "$live_legacy_pid" >"${v2_state_dir}/service.json"
AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_runtime_plugins
[[ -f "$legacy_v2_pool" && ! -e "${legacy_v2_pool}.migrated" ]]
jq -e 'any(.anthropic[]; .email == "live-svc@example.com")' "$unified_pool" >/dev/null
kill "$live_legacy_pid" 2>/dev/null || true
wait "$live_legacy_pid" 2>/dev/null || true

# Once the restarted service uses unified_pool, setup archives legacy_v2_pool.
AIDEVOPS_OAUTH_POOL_FILE="$unified_pool" python3 -c 'import time; time.sleep(30)' &
live_unified_pid=$!
trap 'kill "$live_unified_pid" 2>/dev/null || true; rm -rf "$SANDBOX"' EXIT
printf '{"pid": %d, "url": "http://127.0.0.1:4096"}\n' "$live_unified_pid" >"${v2_state_dir}/service.json"
AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_runtime_plugins
[[ ! -e "$legacy_v2_pool" && -f "${legacy_v2_pool}.migrated" ]]
kill "$live_unified_pid" 2>/dev/null || true
wait "$live_unified_pid" 2>/dev/null || true
rm -f "${v2_state_dir}/service.json"

# GH#43206: retired-V1 opencode -> opencode2 shim must be ignored by `installed`
# and `shared` so setup never flips into the GH#38922 global-V2 shared-config path.
retired_bin_dir="$SANDBOX/retired-v1-bin"
mkdir -p "$retired_bin_dir"
cat >"$retired_bin_dir/opencode" <<'SHIM'
#!/usr/bin/env bash
# Generated by aidevops setup: OpenCode V1 retired -> isolated V2 launcher.
# aidevops-opencode-v1-retired-shim
printf 'opencode v2.5.1\n'
SHIM
chmod +x "$retired_bin_dir/opencode"
assert_eq "installed: retired-V1 shim passed explicitly returns empty" "" \
	"$("$PYTHON_BIN" "$HELPER" installed "$retired_bin_dir/opencode")"
assert_eq "installed: skips retired-V1 shim on PATH when no other global opencode exists" "" \
	"$(PATH="$retired_bin_dir:$SANDBOX/empty-bin:$SANDBOX/sys-bin" "$PYTHON_BIN" "$HELPER" installed)"
assert_eq "installed: skips retired-V1 shim and detects later real V1 on PATH" "v1" \
	"$(PATH="$retired_bin_dir:$SANDBOX/global-v1:$SANDBOX/sys-bin" "$PYTHON_BIN" "$HELPER" installed)"
assert_eq "shared: retired-V1 shim never flips shared config to global-v2" "v1" \
	"$(env -u AIDEVOPS_OPENCODE_PROFILE -u AIDEVOPS_OPENCODE_GLOBAL_V2 -u OPENCODE_CONFIG -u OPENCODE_CONFIG_DIR -u XDG_CONFIG_HOME \
		PATH="$retired_bin_dir:$SANDBOX/empty-bin:$SANDBOX/sys-bin" "$PYTHON_BIN" "$HELPER" shared 2>/dev/null)"

# GH#43206: setup_opencode_runtime_plugins skips V1 config updates when V1 is retired.
v1_sentinel="$SANDBOX/home/.config/opencode/opencode.json"
printf '{"sentinel":"v1-untouched"}\n' >"$v1_sentinel"
v1_before=$(<"$v1_sentinel")
AIDEVOPS_OPENCODE_V1=retired setup_opencode_runtime_plugins
assert_eq "retired V1 leaves shared V1 opencode.json untouched" "$v1_before" "$(<"$v1_sentinel")"

printf 'OpenCode runtime profile tests passed\n'
