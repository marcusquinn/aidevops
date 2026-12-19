#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# test-headless-runtime-agy.sh - Unit tests for headless --runtime agy support

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)" || exit 1

PASS_COUNT=0
FAIL_COUNT=0
TEST_TMP=""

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

setup_env() {
	TEST_TMP=$(mktemp -d "${TMPDIR:-/tmp}/test-headless-agy-XXXXXX")
	export HOME="${TEST_TMP}/home"
	export AIDEVOPS_TEMP_DIR="${TEST_TMP}/tmp"
	export AIDEVOPS_HEADLESS_RUNTIME_DIR="${TEST_TMP}/state"
	export AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_TMP}/metrics.jsonl"
	export AIDEVOPS_RESOURCE_METRICS_FILE="${TEST_TMP}/resource.jsonl"
	export AIDEVOPS_AGY_CACHE_FILE="${TEST_TMP}/agy-cache.json"
	mkdir -p "$HOME" "$AIDEVOPS_TEMP_DIR" "$AIDEVOPS_HEADLESS_RUNTIME_DIR"

	# Create a plugin fixture with one mainAgent and one subagent-only agent.
	export AIDEVOPS_AGY_PLUGIN_DIR="${TEST_TMP}/plugin"
	mkdir -p "${AIDEVOPS_AGY_PLUGIN_DIR}/agents"
	cat >"${AIDEVOPS_AGY_PLUGIN_DIR}/agents/aidevops-build-plus.md" <<'EOF'
---
name: aidevops-build-plus
mainAgent: true
---
EOF
	cat >"${AIDEVOPS_AGY_PLUGIN_DIR}/agents/aidevops-research.md" <<'EOF'
---
name: aidevops-research
mainAgent: false
---
EOF

	# Source the headless runtime libraries cleanly (suppressing help output).
	export SCRIPT_DIR="$REPO_SCRIPTS_DIR"
	# shellcheck source=../headless-runtime-helper.sh
	# shellcheck disable=SC1091
	source "${REPO_SCRIPTS_DIR}/headless-runtime-helper.sh" help >/dev/null
	return 0
}

cleanup_env() {
	if [[ -n "$TEST_TMP" && -d "$TEST_TMP" ]]; then
		rm -rf "$TEST_TMP"
	fi
	return 0
}

create_mock_agy_bin() {
	local target_path="$1"
	local usage_json="$2"
	local models_text="$3"
	local log_file="${4:-}"
	cat >"$target_path" <<EOF
#!/usr/bin/env bash
if [[ -n "${log_file}" ]]; then
	printf '%s\n' "\$*" >>"${log_file}"
fi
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

test_runtime_and_prefix_helpers() {
	if _headless_runtime_is_agy "agy" && _headless_runtime_is_agy "antigravity"; then
		pass "recognizes agy and antigravity runtime aliases"
	else
		fail "recognizes agy and antigravity runtime aliases"
	fi
	if ! _headless_runtime_is_agy "opencode" && ! _headless_runtime_is_agy "claude"; then
		pass "rejects non-agy runtime names"
	else
		fail "rejects non-agy runtime names"
	fi

	assert_eq "gemini-4-neon" "$(_headless_agy_strip_model_prefix "agy/gemini-4-neon")" "strips agy/ prefix"
	assert_eq "claude-sonnet-5-5" "$(_headless_agy_strip_model_prefix "antigravity/claude-sonnet-5-5")" "strips antigravity/ prefix"
	assert_eq "gemini-4-carbon" "$(_headless_agy_strip_model_prefix "gemini-4-carbon")" "keeps bare agy model slug"
	assert_eq "" "$(_headless_agy_strip_model_prefix "anthropic/claude-sonnet-5-5")" "ignores foreign provider/model slug"

	assert_eq "low" "$(_headless_agy_effort_for_tier "simple" "")" "maps simple tier to low effort"
	assert_eq "medium" "$(_headless_agy_effort_for_tier "standard" "")" "maps standard tier to medium effort"
	assert_eq "high" "$(_headless_agy_effort_for_tier "thinking" "")" "maps thinking tier to high effort"
	assert_eq "xhigh" "$(_headless_agy_effort_for_tier "standard" "xhigh")" "preserves valid explicit effort variant"
	return 0
}

test_agent_resolution_and_cmd_builder() {
	assert_eq "aidevops-build-plus" "$(_headless_agy_resolve_agent "Build+")" "maps Build+ to installed mainAgent"
	assert_eq "" "$(_headless_agy_resolve_agent "aidevops-research")" "omits --agent for non-mainAgent"
	assert_eq "" "$(_headless_agy_resolve_agent "default")" "omits --agent for default"
	assert_eq "" "$(AIDEVOPS_AGY_DEFAULT_AGENT=1 _headless_agy_resolve_agent "Build+")" "respects AIDEVOPS_AGY_DEFAULT_AGENT=1"

	local -a tokens=()
	local tok=""
	_HEADLESS_AGY_EFFORT="high"
	_HEADLESS_AGY_PROMPT_DIR="${TEST_TMP}/prompt-dir"
	AIDEVOPS_AGY_BIN="/usr/local/bin/agy"
	while IFS= read -r -d '' tok; do tokens+=("$tok"); done < <(
		_build_agy_cmd "agy/gemini-4-neon" "--leading-dash prompt" "Build+" "conv-123" "worker" "--sandbox"
	)
	local joined="${tokens[*]}"
	assert_eq \
		"/usr/local/bin/agy --output-format stream-json --no-server --dangerously-skip-permissions --model gemini-4-neon --effort high --agent aidevops-build-plus --resume conv-123 --add-dir ${TEST_TMP}/prompt-dir --sandbox --print=--leading-dash prompt" \
		"$joined" \
		"builds complete worker agy command with --no-server and attached --print"

	tokens=()
	_HEADLESS_AGY_EFFORT="low"
	_HEADLESS_AGY_PROMPT_DIR=""
	while IFS= read -r -d '' tok; do tokens+=("$tok"); done < <(
		_build_agy_cmd "claude-sonnet-5-5" "Audit repo" "default" "" "advisory"
	)
	joined="${tokens[*]}"
	assert_eq \
		"/usr/local/bin/agy --output-format stream-json --mode plan --model claude-sonnet-5-5 --effort low --print=Audit repo" \
		"$joined" \
		"uses --mode plan and omits --agent for advisory default run"

	# Effort-suffixed model slugs from `agy models` must omit --effort to avoid CLI conflict.
	tokens=()
	_HEADLESS_AGY_EFFORT="medium"
	while IFS= read -r -d '' tok; do tokens+=("$tok"); done < <(
		_build_agy_cmd "agy/gemini-4-carbon-high" "Run task" "default" "" "worker"
	)
	joined="${tokens[*]}"
	assert_eq \
		"/usr/local/bin/agy --output-format stream-json --no-server --dangerously-skip-permissions --model gemini-4-carbon-high --print=Run task" \
		"$joined" \
		"omits --effort when agy model slug already includes an effort suffix"

	tokens=()
	_HEADLESS_AGY_EFFORT="medium"
	while IFS= read -r -d '' tok; do tokens+=("$tok"); done < <(
		AIDEVOPS_AGY_NO_SERVER=0 _build_agy_cmd "agy-3p/claude-sonnet-5-5-medium" "Run task" "default" "" "worker"
	)
	joined="${tokens[*]}"
	assert_eq \
		"/usr/local/bin/agy --output-format stream-json --dangerously-skip-permissions --model claude-sonnet-5-5-medium --print=Run task" \
		"$joined" \
		"strips agy-3p/ prefix and respects AIDEVOPS_AGY_NO_SERVER=0"
	unset _HEADLESS_AGY_EFFORT _HEADLESS_AGY_PROMPT_DIR AIDEVOPS_AGY_BIN
	return 0
}

test_preflight_dual_pool_quota_and_trust_boundary() {
	local mock_bin="${TEST_TMP}/mock-agy"
	local call_log="${TEST_TMP}/agy-calls.log"
	local healthy_usage='{"conversation_id":"","status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"g-weekly","window":"weekly","remaining_fraction":0.30},{"id":"g-5h","window":"5h","remaining_fraction":0.90}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":0.97},{"id":"3p-5h","window":"5h","remaining_fraction":1.0}]}]}}}'
	local models_list=$'gemini-4-neon-xhigh   Gemini 4 Neon (XHigh)\ngemini-4-carbon-high   Gemini 4 Carbon (High)\ngemini-4-hydrogen-medium   Gemini 4 Hydrogen (Medium)\nclaude-opus-5-5-high   Claude Opus 5.5 (High)\nclaude-sonnet-5-5-high   Claude Sonnet 5.5 (High)\nclaude-sonnet-5-5-low   Claude Sonnet 5.5 (Low)\n'
	create_mock_agy_bin "$mock_bin" "$healthy_usage" "$models_list" "$call_log"

	# #aidevops:trust-boundary: local-only policy must refuse before invoking agy.
	local rc=0
	rm -f "$call_log" "$AIDEVOPS_AGY_CACHE_FILE"
	AIDEVOPS_AGY_BIN="$mock_bin" AIDEVOPS_RUNTIME_POLICY="local-only" \
		_headless_agy_select_model_and_preflight "standard" "" >/dev/null 2>&1 || rc=$?
	assert_eq "64" "$rc" "blocks agy preflight under AIDEVOPS_RUNTIME_POLICY=local-only"
	if [[ ! -f "$call_log" ]]; then
		pass "local-only refusal exits before invoking agy CLI"
	else
		fail "local-only refusal exits before invoking agy CLI" "agy was invoked"
	fi

	# Healthy dual-pool auto chooses third_party (97% > 30% Gemini).
	rm -f "$AIDEVOPS_AGY_CACHE_FILE"
	local selected=""
	selected=$(AIDEVOPS_AGY_BIN="$mock_bin" AIDEVOPS_AGY_PROVIDER_GROUP="auto" \
		_headless_agy_select_model_and_preflight "standard" "")
	assert_eq "agy/claude-sonnet-5-5-high" "$selected" "dual-pool auto selects higher-headroom third_party pool"

	# Explicit gemini provider group picks Gemini model.
	selected=$(AIDEVOPS_AGY_BIN="$mock_bin" AIDEVOPS_AGY_PROVIDER_GROUP="gemini" \
		_headless_agy_select_model_and_preflight "thinking" "")
	assert_eq "agy/gemini-4-neon-xhigh" "$selected" "explicit gemini provider group selects Gemini thinking model"

	# Exhausted quota fails with exit 75 unless AIDEVOPS_AGY_FORCE_QUOTA=1.
	local low_usage='{"conversation_id":"","status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"g-weekly","window":"weekly","remaining_fraction":0.02}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":0.01}]}]}}}'
	create_mock_agy_bin "$mock_bin" "$low_usage" "$models_list" ""
	rm -f "$AIDEVOPS_AGY_CACHE_FILE"
	rc=0
	AIDEVOPS_AGY_BIN="$mock_bin" AIDEVOPS_AGY_PROVIDER_GROUP="auto" \
		_headless_agy_select_model_and_preflight "standard" "" >/dev/null 2>&1 || rc=$?
	assert_eq "75" "$rc" "refuses agy preflight with exit 75 when both quota pools are below floor"

	selected=$(AIDEVOPS_AGY_BIN="$mock_bin" AIDEVOPS_AGY_PROVIDER_GROUP="gemini" AIDEVOPS_AGY_FORCE_QUOTA="1" \
		_headless_agy_select_model_and_preflight "simple" "")
	assert_eq "agy/gemini-4-hydrogen-medium" "$selected" "allows quota override when AIDEVOPS_AGY_FORCE_QUOTA=1"

	# Unauthenticated agy fails with exit 75.
	local unauth_usage='{"conversation_id":"","status":"ERROR","error":"not signed in"}'
	create_mock_agy_bin "$mock_bin" "$unauth_usage" "$models_list" ""
	rm -f "$AIDEVOPS_AGY_CACHE_FILE"
	rc=0
	AIDEVOPS_AGY_BIN="$mock_bin" _headless_agy_select_model_and_preflight "standard" "" >/dev/null 2>&1 || rc=$?
	assert_eq "75" "$rc" "refuses unauthenticated agy with exit 75"
	return 0
}

test_opt_in_exhaustion_fallback() {
	local mock_bin="${TEST_TMP}/mock-agy-fallback"
	local healthy_usage='{"conversation_id":"","status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"g-weekly","window":"weekly","remaining_fraction":0.85}]}]}}}'
	local models_list=$'gemini-4-neon-xhigh   Gemini 4 Neon (XHigh)\ngemini-4-carbon-high   Gemini 4 Carbon (High)\ngemini-4-hydrogen-medium   Gemini 4 Hydrogen (Medium)\n'
	create_mock_agy_bin "$mock_bin" "$healthy_usage" "$models_list" ""
	rm -f "$AIDEVOPS_AGY_CACHE_FILE"

	# Default (flag unset): must NOT fall back.
	local headless_runtime="opencode" selected_model="" rc=0
	AIDEVOPS_AGY_BIN="$mock_bin" AIDEVOPS_HEADLESS_AGY_FALLBACK="0" \
		_headless_agy_try_fallback_on_exhaustion "worker" "standard" "Fix bug" "Implement fix" || rc=$?
	assert_eq "1" "$rc" "disables agy fallback by default when AIDEVOPS_HEADLESS_AGY_FALLBACK=0"
	assert_eq "opencode" "$headless_runtime" "preserves opencode runtime when fallback is disabled"

	# Opt-in enabled for worker role: switches runtime to agy and resolves model.
	rc=0
	AIDEVOPS_AGY_BIN="$mock_bin" AIDEVOPS_HEADLESS_AGY_FALLBACK="1" \
		_headless_agy_try_fallback_on_exhaustion "worker" "standard" "Fix bug" "Implement fix" || rc=$?
	assert_eq "0" "$rc" "engages opt-in agy fallback on exit 75 for worker role"
	assert_eq "agy" "$headless_runtime" "switches headless_runtime to agy on fallback"
	assert_eq "agy/gemini-4-carbon-high" "$selected_model" "sets selected_model on fallback"

	# Opt-in enabled for triage role: refused.
	headless_runtime="opencode"
	selected_model=""
	rc=0
	AIDEVOPS_AGY_BIN="$mock_bin" AIDEVOPS_HEADLESS_AGY_FALLBACK="1" \
		_headless_agy_try_fallback_on_exhaustion "triage" "standard" "Triage issue" "Triage body" || rc=$?
	assert_eq "1" "$rc" "refuses agy fallback for triage role"
	assert_eq "opencode" "$headless_runtime" "keeps opencode runtime on refused triage fallback"

	# Opt-in enabled with local-only vault metadata in prompt: refused (exit 64).
	headless_runtime="opencode"
	selected_model=""
	rc=0
	AIDEVOPS_AGY_BIN="$mock_bin" AIDEVOPS_HEADLESS_AGY_FALLBACK="1" \
		_headless_agy_try_fallback_on_exhaustion "worker" "standard" "Vault task" "runtime_policy: local-only" >/dev/null 2>&1 || rc=$?
	assert_eq "64" "$rc" "refuses agy fallback when prompt declares runtime_policy: local-only"
	assert_eq "opencode" "$headless_runtime" "keeps opencode runtime on vault policy refusal"
	return 0
}

test_stream_json_parsing_and_prompt_transport() {
	local stream_file="${TEST_TMP}/agy-stream.jsonl"
	cat >"$stream_file" <<'EOF'
{"event":"init","conversation_id":"conv-stream-99","init":{"model":"gemini-4-carbon"}}
{"event":"step_update","step_update":{"conversation_id":"conv-stream-99","step_index":0,"state":"DONE","step_type":"user_input"}}
{"event":"step_update","step_update":{"conversation_id":"conv-stream-99","step_index":2,"state":"DONE","step_type":"agent_response","text_delta":"Done.\nFULL_LOOP_COMPLETE\n"}}
{"event":"result","result":{"conversation_id":"conv-stream-99","status":"SUCCESS","response":"Done.\nFULL_LOOP_COMPLETE\n","num_turns":1}}
EOF
	assert_eq "conv-stream-99" "$(extract_session_id_from_output "$stream_file")" "extracts conversation_id from agy stream-json"
	assert_eq "1" "$(output_has_activity "$stream_file")" "detects activity in agy stream-json"
	if output_has_completion_signal "$stream_file"; then
		pass "detects FULL_LOOP_COMPLETE in agy stream-json"
	else
		fail "detects FULL_LOOP_COMPLETE in agy stream-json"
	fi

	# Negative activity check: init + user_input only has no model activity.
	local idle_file="${TEST_TMP}/agy-idle.jsonl"
	cat >"$idle_file" <<'EOF'
{"event":"init","conversation_id":"conv-idle-1","init":{"model":"gemini-4-carbon"}}
{"event":"step_update","step_update":{"conversation_id":"conv-idle-1","step_index":0,"state":"DONE","step_type":"user_input"}}
EOF
	assert_eq "0" "$(output_has_activity "$idle_file")" "reports zero activity when only init/user_input emitted"

	# POST_PR_HANDOFF and BLOCKED signals in agy json / delta-only stream-json.
	local handoff_file="${TEST_TMP}/agy-handoff.json"
	printf '{"conversation_id":"conv-h-1","status":"SUCCESS","response":"PR opened.\\nPOST_PR_HANDOFF\\n"}\n' >"$handoff_file"
	assert_eq "conv-h-1" "$(extract_session_id_from_output "$handoff_file")" "extracts conversation_id from agy json"
	assert_eq "1" "$(output_has_activity "$handoff_file")" "detects activity in agy json"
	if output_has_post_pr_handoff_signal "$handoff_file"; then
		pass "detects POST_PR_HANDOFF in agy json"
	else
		fail "detects POST_PR_HANDOFF in agy json"
	fi

	local blocked_file="${TEST_TMP}/agy-blocked.jsonl"
	cat >"$blocked_file" <<'EOF'
{"event":"init","conversation_id":"conv-b-1","init":{"model":"gemini-4-carbon"}}
{"event":"step_update","step_update":{"conversation_id":"conv-b-1","step_index":2,"state":"ACTIVE","step_type":"agent_response","text_delta":"BLOCKED: capability limit - needs thinking model\n"}}
EOF
	if output_has_blocked_signal "$blocked_file" && output_has_capability_blocked_signal "$blocked_file"; then
		pass "detects BLOCKED and capability limit in agy stream-json deltas"
	else
		fail "detects BLOCKED and capability limit in agy stream-json deltas"
	fi

	# _validate_run_agent_is_primary skips OpenCode-only subagent guard for agy.
	local headless_runtime="agy" agent_name="research"
	if _validate_run_agent_is_primary; then
		pass "_validate_run_agent_is_primary allows agy runtime without OpenCode subagent rejection"
	else
		fail "_validate_run_agent_is_primary allows agy runtime without OpenCode subagent rejection"
	fi

	# Prompt transport stages seed-prompt.md into _HEADLESS_AGY_PROMPT_DIR without OpenCode --file.
	local role="worker"
	_prepare_runtime_prompt_transport "agy" "Full large seed body" 1
	assert_eq "" "$_HEADLESS_RUN_PROMPT_FILE" "does not set OpenCode --file prompt path for agy"
	if [[ -n "$_HEADLESS_AGY_PROMPT_DIR" && -f "${_HEADLESS_AGY_PROMPT_DIR}/seed-prompt.md" ]]; then
		pass "stages large seed prompt into _HEADLESS_AGY_PROMPT_DIR for agy --add-dir"
	else
		fail "stages large seed prompt into _HEADLESS_AGY_PROMPT_DIR for agy --add-dir"
	fi
	_cleanup_headless_runtime_temp_paths || true
	return 0
}

test_virtual_providers_canary_and_classifier() {
	local mock_bin="${TEST_TMP}/mock-agy-vp"
	local usage='{"conversation_id":"","status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"g-w","window":"weekly","remaining_fraction":0.45},{"id":"g-5","window":"5h","remaining_fraction":0.95}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-w","window":"weekly","remaining_fraction":1.0},{"id":"3p-5","window":"5h","remaining_fraction":1.0}]}]}}}'
	local models=$'gemini-helium-medium   Gemini Helium (Medium)\ngemini-4-carbon-high   Gemini 4 Carbon (High)\nclaude-sonnet-5-5-medium   Claude Sonnet 5.5 (Medium)\n'
	create_mock_agy_bin "$mock_bin" "$usage" "$models"
	rm -f "$AIDEVOPS_AGY_CACHE_FILE"

	assert_eq "third_party" "$(_headless_agy_provider_group_for_model "agy-3p/claude-sonnet-5-5-medium")" "maps agy-3p/ to third_party group"
	assert_eq "gemini" "$(_headless_agy_provider_group_for_model "agy-gemini/gemini-helium-medium")" "maps agy-gemini/ to gemini group"
	assert_eq "gemini-helium-medium" "$(_headless_agy_strip_model_prefix "agy-gemini/gemini-helium-medium")" "strips agy-gemini/ prefix"

	if AIDEVOPS_AGY_BIN="$mock_bin" provider_auth_available "agy-3p" &&
		AIDEVOPS_AGY_BIN="$mock_bin" provider_auth_available "agy-gemini"; then
		pass "provider_auth_available succeeds for healthy agy-3p and agy-gemini"
	else
		fail "provider_auth_available succeeds for healthy agy-3p and agy-gemini"
	fi

	if AIDEVOPS_AGY_BIN="$mock_bin" _headless_agy_canary "agy-3p/claude-sonnet-5-5-medium" "standard" &&
		AIDEVOPS_AGY_BIN="$mock_bin" _headless_agy_canary "agy-gemini/gemini-helium-medium" "simple"; then
		pass "zero-token _headless_agy_canary passes for valid agy-3p and agy-gemini models"
	else
		fail "zero-token _headless_agy_canary passes for valid agy-3p and agy-gemini models"
	fi

	assert_eq "agy_role_unsupported" "$(_headless_agy_exclusion_reason "triage" "agy-3p")" "blocks agy-3p for triage role"
	assert_eq "agy_cloud_blocked" "$(AIDEVOPS_RUNTIME_POLICY=local-only _headless_agy_exclusion_reason "worker" "agy-gemini")" "blocks agy-gemini under local-only policy"

	# Verify agy stream-json error classification
	local err_file="${TEST_TMP}/agy-err.ndjson"
	printf '%s\n' '{"event":"result","result":{"status":"ERROR","error":{"code":"RESOURCE_EXHAUSTED","message":"Quota exceeded for third_party pool"}}}' >"$err_file"
	local classified=""
	classified=$(python3 "${REPO_SCRIPTS_DIR}/headless-runtime-provider-classifier.py" "$err_file")
	if [[ "$classified" == quota_exceeded$'\t'* ]]; then
		pass "classifies agy stream-json RESOURCE_EXHAUSTED as quota_exceeded"
	else
		fail "classifies agy stream-json RESOURCE_EXHAUSTED as quota_exceeded" "got='${classified}'"
	fi
	return 0
}

main() {
	trap cleanup_env EXIT
	setup_env
	test_runtime_and_prefix_helpers
	test_agent_resolution_and_cmd_builder
	test_preflight_dual_pool_quota_and_trust_boundary
	test_opt_in_exhaustion_fallback
	test_stream_json_parsing_and_prompt_transport
	test_virtual_providers_canary_and_classifier
	printf 'Summary: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
	if [[ "$FAIL_COUNT" -ne 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
