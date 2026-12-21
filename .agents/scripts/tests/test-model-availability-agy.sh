#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-model-availability-agy.sh — GH#43424 regression suite.
#
# Verifies zero-token availability probing, model checking, tier resolution,
# and local-only/private trust-boundary fail-closed behavior for agy,
# antigravity, agy-3p, and agy-gemini virtual providers.

set -uo pipefail

TEST_SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="${TEST_SCRIPTS_DIR}/model-availability-helper.sh"

TESTS_RUN=0
TESTS_FAILED=0

print_result() {
	local name="$1" rc="$2" extra="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$rc" -eq 0 ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s %s\n' "$name" "$extra"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

TEST_ROOT=$(mktemp -d)
cleanup() {
	rm -rf "$TEST_ROOT"
	return 0
}
trap cleanup EXIT

export HOME="${TEST_ROOT}/home"
mkdir -p "${HOME}/.local/share/opencode" "${HOME}/.aidevops/.agent-workspace" "${HOME}/.config/aidevops"

NO_GOPASS_BIN="${TEST_ROOT}/bin"
mkdir -p "$NO_GOPASS_BIN"
printf '%s\n' '#!/usr/bin/env bash' 'exit 1' >"${NO_GOPASS_BIN}/gopass"
chmod +x "${NO_GOPASS_BIN}/gopass"
export PATH="${NO_GOPASS_BIN}:${PATH}"
unset ANTHROPIC_API_KEY OPENAI_API_KEY GOOGLE_API_KEY GEMINI_API_KEY AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST AIDEVOPS_RUNTIME_POLICY AIDEVOPS_PRIVATE_WORKLOAD 2>/dev/null || true
export JSONC_DEFAULTS="${TEST_SCRIPTS_DIR}/../configs/aidevops.defaults.jsonc"

create_mock_agy_bin() {
	local target_path="$1"
	local usage_json="$2"
	local models_text="$3"
	cat >"$target_path" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in
usage)
	cat <<'JSON'
${usage_json}
JSON
	exit 0
	;;
models)
	cat <<'MODELS'
${models_text}
MODELS
	exit 0
	;;
*)
	exit 0
	;;
esac
EOF
	chmod +x "$target_path"
	return 0
}

MODELS_TEXT=$(
	cat <<'EOF'
claude-sonnet-5-5-medium  Claude Sonnet 5.5 (Medium)
claude-opus-5-5-high      Claude Opus 5.5 (High)
gemini-helium-xhigh       Gemini Helium (XHigh)
gemini-4-neon-medium      Gemini Neon (Medium)
gemini-4-neon-xhigh       Gemini Neon (XHigh)
EOF
)

HEALTHY_USAGE='{
  "status": "SUCCESS",
  "command": {
    "data": {
      "groups": [
        {"name": "Claude and GPT models", "buckets": [{"id": "3p-weekly", "window": "weekly", "remaining_fraction": 0.92, "reset_time": "2026-12-28T00:00:00Z"}]},
        {"name": "Gemini Models", "buckets": [{"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.85, "reset_time": "2026-12-28T00:00:00Z"}]}
      ]
    }
  }
}'

LOW_3P_USAGE='{
  "status": "SUCCESS",
  "command": {
    "data": {
      "groups": [
        {"name": "Claude and GPT models", "buckets": [{"id": "3p-weekly", "window": "weekly", "remaining_fraction": 0.04, "reset_time": "2026-12-28T00:00:00Z"}]},
        {"name": "Gemini Models", "buckets": [{"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.85, "reset_time": "2026-12-28T00:00:00Z"}]}
      ]
    }
  }
}'

UNAUTH_USAGE='{"status": "ERROR", "message": "not authenticated"}'

MOCK_HEALTHY="${TEST_ROOT}/mock-agy-healthy"
MOCK_LOW_3P="${TEST_ROOT}/mock-agy-low-3p"
MOCK_UNAUTH="${TEST_ROOT}/mock-agy-unauth"
create_mock_agy_bin "$MOCK_HEALTHY" "$HEALTHY_USAGE" "$MODELS_TEXT"
create_mock_agy_bin "$MOCK_LOW_3P" "$LOW_3P_USAGE" "$MODELS_TEXT"
create_mock_agy_bin "$MOCK_UNAUTH" "$UNAUTH_USAGE" "$MODELS_TEXT"

ROUTING_TABLE="${TEST_ROOT}/routing.json"
cat >"$ROUTING_TABLE" <<'JSON'
{
  "tiers": {
    "simple": {
      "models": ["agy-gemini/gemini-helium-xhigh", "anthropic/claude-haiku-5-5"]
    },
    "standard": {
      "models": ["agy-3p/claude-sonnet-5-5-medium", "agy-gemini/gemini-4-neon-medium", "anthropic/claude-sonnet-5-5"]
    },
    "thinking": {
      "models": ["agy-3p/claude-opus-5-5-high", "agy-gemini/gemini-4-neon-xhigh"]
    }
  }
}
JSON

export AIDEVOPS_MODEL_ROUTING_TABLE="$ROUTING_TABLE"

# 1. Healthy agy-3p and agy-gemini pass check and resolve on agy-only host (no Anthropic auth)
CACHE_1="${TEST_ROOT}/cache-1.json"
rc=0
AIDEVOPS_AGY_BIN="$MOCK_HEALTHY" AIDEVOPS_AGY_CACHE_FILE="$CACHE_1" \
	bash "$HELPER" check agy-3p --force --quiet || rc=$?
print_result "check agy-3p succeeds when healthy" "$rc" "rc=$rc"

rc=0
AIDEVOPS_AGY_BIN="$MOCK_HEALTHY" AIDEVOPS_AGY_CACHE_FILE="$CACHE_1" \
	bash "$HELPER" check agy-gemini --force --quiet || rc=$?
print_result "check agy-gemini succeeds when healthy" "$rc" "rc=$rc"

resolved=""
resolved=$(AIDEVOPS_AGY_BIN="$MOCK_HEALTHY" AIDEVOPS_AGY_CACHE_FILE="$CACHE_1" \
	bash "$HELPER" resolve standard --force --quiet 2>/dev/null) || true
if [[ "$resolved" == "agy-3p/claude-sonnet-5-5-medium" ]]; then
	print_result "resolve standard returns agy-3p primary on agy-only host" 0
else
	print_result "resolve standard returns agy-3p primary on agy-only host" 1 "resolved='$resolved'"
fi

resolved=""
resolved=$(AIDEVOPS_AGY_BIN="$MOCK_HEALTHY" AIDEVOPS_AGY_CACHE_FILE="$CACHE_1" \
	bash "$HELPER" resolve simple --force --quiet 2>/dev/null) || true
if [[ "$resolved" == "agy-gemini/gemini-helium-xhigh" ]]; then
	print_result "resolve simple returns agy-gemini primary" 0
else
	print_result "resolve simple returns agy-gemini primary" 1 "resolved='$resolved'"
fi

# 2. Listed agy model passes check; unlisted agy model fails
rc=0
AIDEVOPS_AGY_BIN="$MOCK_HEALTHY" AIDEVOPS_AGY_CACHE_FILE="$CACHE_1" \
	bash "$HELPER" check agy-3p/claude-opus-5-5-high --force --quiet || rc=$?
print_result "check listed agy-3p model succeeds" "$rc" "rc=$rc"

rc=0
AIDEVOPS_AGY_BIN="$MOCK_HEALTHY" AIDEVOPS_AGY_CACHE_FILE="$CACHE_1" \
	bash "$HELPER" check agy-3p/nonexistent-model --force --quiet || rc=$?
if [[ "$rc" -ne 0 ]]; then
	print_result "check unlisted agy-3p model fails" 0
else
	print_result "check unlisted agy-3p model fails" 1 "rc=$rc"
fi

# 3. Low third_party quota returns exit 2 and resolve falls back to agy-gemini
CACHE_2="${TEST_ROOT}/cache-2.json"
rc=0
AIDEVOPS_AGY_BIN="$MOCK_LOW_3P" AIDEVOPS_AGY_CACHE_FILE="$CACHE_2" \
	bash "$HELPER" check agy-3p --force --quiet || rc=$?
if [[ "$rc" -eq 2 ]]; then
	print_result "check agy-3p below quota floor returns exit 2 (rate_limited)" 0
else
	print_result "check agy-3p below quota floor returns exit 2 (rate_limited)" 1 "rc=$rc"
fi

resolved=""
resolved=$(AIDEVOPS_AGY_BIN="$MOCK_LOW_3P" AIDEVOPS_AGY_CACHE_FILE="$CACHE_2" \
	bash "$HELPER" resolve standard --force --quiet 2>/dev/null) || true
if [[ "$resolved" == "agy-gemini/gemini-4-neon-medium" ]]; then
	print_result "resolve standard falls back from low agy-3p to healthy agy-gemini" 0
else
	print_result "resolve standard falls back from low agy-3p to healthy agy-gemini" 1 "resolved='$resolved'"
fi

# 4. Unauthenticated agy returns exit 3
CACHE_3="${TEST_ROOT}/cache-3.json"
rc=0
AIDEVOPS_AGY_BIN="$MOCK_UNAUTH" AIDEVOPS_AGY_CACHE_FILE="$CACHE_3" \
	bash "$HELPER" check agy-3p --force --quiet || rc=$?
if [[ "$rc" -eq 3 ]]; then
	print_result "check unauthenticated agy-3p returns exit 3 (key_invalid)" 0
else
	print_result "check unauthenticated agy-3p returns exit 3 (key_invalid)" 1 "rc=$rc"
fi

# 5. Local-only policy fails closed even after a cached healthy probe
rc=0
AIDEVOPS_AGY_BIN="$MOCK_HEALTHY" AIDEVOPS_AGY_CACHE_FILE="$CACHE_1" \
	bash "$HELPER" check agy-3p --force --quiet || rc=$?
rc_blocked=0
AIDEVOPS_AGY_BIN="$MOCK_HEALTHY" AIDEVOPS_AGY_CACHE_FILE="$CACHE_1" \
	AIDEVOPS_RUNTIME_POLICY="local-only" \
	bash "$HELPER" check agy-3p --quiet || rc_blocked=$?
if [[ "$rc" -eq 0 && "$rc_blocked" -ne 0 ]]; then
	print_result "AIDEVOPS_RUNTIME_POLICY=local-only blocks agy-3p even when cached healthy" 0
else
	print_result "AIDEVOPS_RUNTIME_POLICY=local-only blocks agy-3p even when cached healthy" 1 "rc=$rc rc_blocked=$rc_blocked"
fi

rc_priv=0
AIDEVOPS_AGY_BIN="$MOCK_HEALTHY" AIDEVOPS_AGY_CACHE_FILE="$CACHE_1" \
	AIDEVOPS_PRIVATE_WORKLOAD="1" \
	bash "$HELPER" check agy-gemini --quiet || rc_priv=$?
if [[ "$rc_priv" -ne 0 ]]; then
	print_result "AIDEVOPS_PRIVATE_WORKLOAD=1 blocks agy-gemini" 0
else
	print_result "AIDEVOPS_PRIVATE_WORKLOAD=1 blocks agy-gemini" 1 "rc_priv=$rc_priv"
fi

# 6. Uninstalled agy falls back cleanly to next credentialed provider (anthropic OAuth)
printf '%s\n' '{"anthropic":{"type":"oauth","refresh":"test-token"}}' >"${HOME}/.local/share/opencode/auth.json"
CACHE_4="${TEST_ROOT}/cache-4.json"
resolved=""
resolved=$(AIDEVOPS_AGY_BIN="${TEST_ROOT}/missing-agy" AIDEVOPS_AGY_CACHE_FILE="$CACHE_4" \
	bash "$HELPER" resolve standard --force --quiet 2>/dev/null) || true
if [[ "$resolved" == "anthropic/claude-sonnet-5-5" ]]; then
	print_result "uninstalled agy skips cleanly and falls back to anthropic" 0
else
	print_result "uninstalled agy skips cleanly and falls back to anthropic" 1 "resolved='$resolved'"
fi

printf '\nTests: %d run, %d failed\n' "$TESTS_RUN" "$TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]]
