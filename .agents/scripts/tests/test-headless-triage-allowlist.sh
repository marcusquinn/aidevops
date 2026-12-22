#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-headless-triage-allowlist.sh — GH#43425 regression suite.
#
# Verifies AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST applies exclusively to public
# triage (role=triage without --private-workload) and never widens worker,
# pulse, model-replay, or --private-workload provider selection.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)" || exit 1

PASS_COUNT=0
FAIL_COUNT=0

pass() {
	PASS_COUNT=$((PASS_COUNT + 1))
	printf 'PASS %s\n' "$1"
	return 0
}

fail() {
	FAIL_COUNT=$((FAIL_COUNT + 1))
	printf 'FAIL %s: %s\n' "$1" "${2:-}" >&2
	return 0
}

assert_eq() {
	local expected="$1"
	local actual="$2"
	local label="$3"
	if [[ "$expected" == "$actual" ]]; then
		pass "$label"
	else
		fail "$label" "expected='${expected}' actual='${actual}'"
	fi
	return 0
}

TEST_TMP=$(mktemp -d "${TMPDIR:-/tmp}/test-triage-allowlist-XXXXXX")
cleanup() {
	rm -rf "$TEST_TMP"
	return 0
}
trap cleanup EXIT

export HOME="${TEST_TMP}/home"
export AIDEVOPS_TEMP_DIR="${TEST_TMP}/tmp"
export AIDEVOPS_HEADLESS_RUNTIME_DIR="${TEST_TMP}/state"
export OPENCODE_AUTH_FILE="${HOME}/.local/share/opencode/auth.json"
export AIDEVOPS_OAUTH_POOL_FILE="${TEST_TMP}/oauth-pool.json"
export AIDEVOPS_MODEL_ROUTING_TABLE="${TEST_TMP}/routing.json"
export AIDEVOPS_AGY_BIN="${TEST_TMP}/missing-agy"
mkdir -p "${HOME}/.local/share/opencode" "$AIDEVOPS_TEMP_DIR" "$AIDEVOPS_HEADLESS_RUNTIME_DIR"

cat >"$OPENCODE_AUTH_FILE" <<'JSON'
{
  "anthropic": {"type": "oauth", "refresh": "test-oauth"},
  "opencode-go": {"type": "api", "key": "test-key"},
  "openai": {"type": "oauth", "refresh": "test-openai"}
}
JSON

cat >"$AIDEVOPS_OAUTH_POOL_FILE" <<'JSON'
{
  "anthropic": [{"email": "a@example.com", "status": "active"}],
  "openai": [{"email": "o@example.com", "status": "active"}]
}
JSON

cat >"$AIDEVOPS_MODEL_ROUTING_TABLE" <<'JSON'
{
  "tiers": {
    "standard": {
      "models": [
        "anthropic/claude-sonnet-5-5",
        "opencode-go/deepseek-v4.1-flash",
        "openai/gpt-6.3-astra"
      ],
      "selection_policy": "priority"
    },
    "thinking": {
      "models": [
        "anthropic/claude-opus-5-5",
        "opencode-go/deepseek-v4-pro",
        "openai/gpt-6.3-astra"
      ],
      "selection_policy": "priority"
    }
  }
}
JSON

HELPER="${REPO_SCRIPTS_DIR}/headless-runtime-helper.sh"

# 1. Public triage uses AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST when set
sel_triage=$(AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="anthropic" \
	AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST="opencode-go" \
	bash "$HELPER" select --role triage --tier standard 2>/dev/null || true)
assert_eq "opencode-go/deepseek-v4.1-flash" "$sel_triage" \
	"public triage selects from AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST"

# 2. Worker and pulse ignore AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST
sel_worker=$(AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="anthropic" \
	AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST="opencode-go" \
	bash "$HELPER" select --role worker --tier standard 2>/dev/null || true)
assert_eq "anthropic/claude-sonnet-5-5" "$sel_worker" \
	"worker ignores AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST"

sel_pulse=$(AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="anthropic" \
	AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST="opencode-go" \
	bash "$HELPER" select --role pulse --tier standard 2>/dev/null || true)
assert_eq "anthropic/claude-sonnet-5-5" "$sel_pulse" \
	"pulse ignores AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST"

# 3. Public triage falls back to AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST when unset
sel_fallback=$(AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="openai" \
	AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST="" \
	bash "$HELPER" select --role triage --tier standard 2>/dev/null || true)
assert_eq "openai/gpt-6.3-astra" "$sel_fallback" \
	"public triage falls back to AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST when triage allowlist unset"

# 4. tier-coverage --role triage reflects AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST
cov_triage=$(AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="anthropic" \
	AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST="opencode-go" \
	bash "$HELPER" tier-coverage --role triage --tier standard 2>/dev/null || true)
if grep -q $'^standard\topencode-go/deepseek-v4.1-flash\tselectable$' <<<"$cov_triage" &&
	grep -q $'^standard\tanthropic/claude-sonnet-5-5\texcluded_by_provider_allowlist$' <<<"$cov_triage"; then
	pass "tier-coverage --role triage applies AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST"
else
	fail "tier-coverage --role triage applies AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST" "$cov_triage"
fi

cov_worker=$(AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="anthropic" \
	AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST="opencode-go" \
	bash "$HELPER" tier-coverage --role worker --tier standard 2>/dev/null || true)
if grep -q $'^standard\tanthropic/claude-sonnet-5-5\tselectable$' <<<"$cov_worker" &&
	grep -q $'^standard\topencode-go/deepseek-v4.1-flash\texcluded_by_provider_allowlist$' <<<"$cov_worker"; then
	pass "tier-coverage --role worker keeps AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST"
else
	fail "tier-coverage --role worker keeps AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST" "$cov_worker"
fi

# 5. Trust boundary: --private-workload ignores AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST
priv_eff=$(
	export SCRIPT_DIR="$REPO_SCRIPTS_DIR"
	# shellcheck source=../headless-runtime-helper.sh
	# shellcheck disable=SC1091
	source "$HELPER" help >/dev/null
	_headless_private_workload_enabled() { return 0; }
	AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="anthropic" \
		AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST="opencode-go" \
		_effective_provider_allowlist "triage"
)
assert_eq "anthropic" "$priv_eff" \
	"private-workload ignores AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST"

# 6. _invoke_opencode_export_isolation scopes V2 allowlist for public triage only
iso_public=$(
	export SCRIPT_DIR="$REPO_SCRIPTS_DIR"
	# shellcheck source=../headless-runtime-helper.sh
	# shellcheck disable=SC1091
	source "$HELPER" help >/dev/null
	isolated_data_dir="${TEST_TMP}/iso-pub"
	mkdir -p "$isolated_data_dir"
	public_triage=1
	private_workload=0
	runtime_role="triage"
	_headless_run_is_ephemeral() { return 0; }
	_sync_worker_db_migration_metadata() { return 0; }
	export AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="anthropic"
	export AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST="opencode-go"
	_invoke_opencode_export_isolation >/dev/null 2>&1
	printf '%s' "$AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST"
)
assert_eq "opencode-go" "$iso_public" \
	"public triage isolation exports triage allowlist for V2 route policy"

iso_private=$(
	export SCRIPT_DIR="$REPO_SCRIPTS_DIR"
	# shellcheck source=../headless-runtime-helper.sh
	# shellcheck disable=SC1091
	source "$HELPER" help >/dev/null
	isolated_data_dir="${TEST_TMP}/iso-priv"
	mkdir -p "$isolated_data_dir"
	public_triage=0
	private_workload=1
	runtime_role="triage"
	_headless_run_is_ephemeral() { return 0; }
	_sync_worker_db_migration_metadata() { return 0; }
	export AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="anthropic"
	export AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST="opencode-go"
	_invoke_opencode_export_isolation >/dev/null 2>&1
	printf '%s' "$AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST"
)
assert_eq "anthropic" "$iso_private" \
	"private-workload isolation preserves AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST"

iso_replay=$(
	export SCRIPT_DIR="$REPO_SCRIPTS_DIR"
	# shellcheck source=../headless-runtime-helper.sh
	# shellcheck disable=SC1091
	source "$HELPER" help >/dev/null
	isolated_data_dir="${TEST_TMP}/iso-replay"
	mkdir -p "$isolated_data_dir"
	public_triage=1
	private_workload=0
	runtime_role="model-replay"
	_headless_run_is_ephemeral() { return 0; }
	_sync_worker_db_migration_metadata() { return 0; }
	export AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="openai"
	export AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST="opencode-go"
	_invoke_opencode_export_isolation >/dev/null 2>&1
	printf '%s' "$AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST"
)
assert_eq "openai" "$iso_replay" \
	"model-replay isolation keeps AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST (not triage override)"

# 7. pulse-ancillary-dispatch _triage_resolve_model_and_tier passes triage allowlist
MOCK_AVAIL="${TEST_TMP}/mock-avail.sh"
cat >"$MOCK_AVAIL" <<'EOF'
#!/usr/bin/env bash
if [[ "${AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST:-}" == "opencode-go" && "${2:-}" == "thinking" ]]; then
	printf '%s\n' "opencode-go/deepseek-v4-pro"
	exit 0
fi
exit 1
EOF
chmod +x "$MOCK_AVAIL"

triage_res=$(
	export SCRIPT_DIR="$REPO_SCRIPTS_DIR"
	LOGFILE="${TEST_TMP}/pulse.log"
	MODEL_AVAILABILITY_HELPER="$MOCK_AVAIL"
	HEADLESS_RUNTIME_HELPER=""
	# shellcheck source=../pulse-ancillary-dispatch.sh
	# shellcheck disable=SC1091
	source "${REPO_SCRIPTS_DIR}/pulse-ancillary-dispatch.sh"
	AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="anthropic" \
		AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST="opencode-go" \
		_triage_resolve_model_and_tier
)
assert_eq "thinking|opencode-go/deepseek-v4-pro" "$triage_res" \
	"_triage_resolve_model_and_tier forwards AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST"

# 8. Public triage sandbox passthrough carries AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST to V2
triage_passthrough=$(
	export SCRIPT_DIR="$REPO_SCRIPTS_DIR"
	# shellcheck source=../headless-runtime-helper.sh
	# shellcheck disable=SC1091
	source "$HELPER" help >/dev/null
	AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="opencode-go" \
		build_sandbox_passthrough_csv "opencode-go" "triage" 1
)
if [[ ",${triage_passthrough}," == *",AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST,"* ]]; then
	pass "public triage sandbox passthrough carries AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST"
else
	fail "public triage sandbox passthrough carries AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST" "$triage_passthrough"
fi

private_passthrough=$(
	export SCRIPT_DIR="$REPO_SCRIPTS_DIR"
	# shellcheck source=../headless-runtime-helper.sh
	# shellcheck disable=SC1091
	source "$HELPER" help >/dev/null
	AIDEVOPS_PRIVATE_WORKLOAD=1 \
		AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="opencode-go" \
		build_sandbox_passthrough_csv "opencode-go" "triage" 1
)
if [[ ",${private_passthrough}," != *",AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST,"* ]]; then
	pass "private-workload sandbox passthrough remains strictly scoped"
else
	fail "private-workload sandbox passthrough remains strictly scoped" "$private_passthrough"
fi

# 9. V2 readiness evaluates AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST for public triage only
V2_ROOT="${TEST_TMP}/v2-root"
mkdir -p "${V2_ROOT}/data/opencode" "${V2_ROOT}/config/opencode" "${V2_ROOT}/auth"
cat >"${V2_ROOT}/data/opencode/auth.json" <<'JSON'
{
  "opencode-go": {"type": "api", "key": "test-go-key"}
}
JSON
printf '{}\n' >"${V2_ROOT}/config/opencode/opencode.json"
printf '{}\n' >"${V2_ROOT}/auth/oauth-pool.json"

v2_ready_summary=$(
	export SCRIPT_DIR="$REPO_SCRIPTS_DIR"
	export AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT"
	export AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE="${V2_ROOT}/auth/oauth-pool.json"
	export AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="anthropic"
	export AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST="opencode-go"
	unset AIDEVOPS_OPENCODE_PROFILE ANTHROPIC_API_KEY OPENAI_API_KEY OPENROUTER_API_KEY GEMINI_API_KEY GOOGLE_GENERATIVE_AI_API_KEY XAI_API_KEY DEEPSEEK_API_KEY
	# shellcheck source=../headless-runtime-helper.sh
	# shellcheck disable=SC1091
	source "$HELPER" help >/dev/null

	runtime_role="triage" private_workload=0
	rc_triage=0; _headless_v2_readiness_check || rc_triage=$?
	prof_triage=$(_headless_effective_opencode_profile 2>/dev/null)

	runtime_role="worker" private_workload=0
	rc_worker=0; _headless_v2_readiness_check || rc_worker=$?
	prof_worker=$(_headless_effective_opencode_profile 2>/dev/null)

	runtime_role="model-replay" private_workload=0
	rc_replay=0; _headless_v2_readiness_check || rc_replay=$?

	runtime_role="triage" private_workload=1
	rc_priv=0; _headless_v2_readiness_check || rc_priv=$?

	printf '%s|%s|%s|%s|%s|%s' "$rc_triage" "$prof_triage" "$rc_worker" "$prof_worker" "$rc_replay" "$rc_priv"
)
assert_eq "0|v2|1|v1|1|1" "$v2_ready_summary" \
	"V2 readiness uses AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST for public triage only"

# 10. GH#43503: public triage V2 readiness succeeds even when V2 opencode.json sets an
# interactive default model from a provider excluded by AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST.
printf '{"model":"anthropic/claude-opus-5-5","default_agent":"Build+"}\n' >"${V2_ROOT}/config/opencode/opencode.json"
v2_interactive_default_summary=$(
	export SCRIPT_DIR="$REPO_SCRIPTS_DIR"
	export AIDEVOPS_OPENCODE_V2_ROOT="$V2_ROOT"
	export AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE="${V2_ROOT}/auth/oauth-pool.json"
	export AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="anthropic"
	export AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST="opencode-go"
	unset AIDEVOPS_OPENCODE_PROFILE ANTHROPIC_API_KEY OPENAI_API_KEY OPENROUTER_API_KEY GEMINI_API_KEY GOOGLE_GENERATIVE_AI_API_KEY XAI_API_KEY DEEPSEEK_API_KEY
	# shellcheck source=../headless-runtime-helper.sh
	# shellcheck disable=SC1091
	source "$HELPER" help >/dev/null

	runtime_role="triage" private_workload=0
	rc_triage=0; _headless_v2_readiness_check || rc_triage=$?
	prof_triage=$(_headless_effective_opencode_profile 2>/dev/null)

	runtime_role="worker" private_workload=0
	rc_worker=0; _headless_v2_readiness_check || rc_worker=$?

	printf '%s|%s|%s' "$rc_triage" "$prof_triage" "$rc_worker"
)
assert_eq "0|v2|1" "$v2_interactive_default_summary" \
	"V2 triage readiness ignores excluded interactive opencode.json default model (GH#43503)"

printf '\nTests: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
[[ "$FAIL_COUNT" -eq 0 ]]
