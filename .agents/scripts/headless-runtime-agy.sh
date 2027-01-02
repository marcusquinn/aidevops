#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Headless Runtime Antigravity (agy) Helpers
# =============================================================================
# Quota-aware model preflight, command assembly, and isolated invocation for
# `--runtime agy` (alias `antigravity`) and opt-in OpenCode exhaustion fallback
# (`AIDEVOPS_HEADLESS_AGY_FALLBACK=1`). OpenCode remains the default runtime.
#
# Usage: source "${SCRIPT_DIR}/headless-runtime-agy.sh"
# Part of aidevops framework: https://aidevops.sh

# Caller-scoped orchestrator locals are intentionally shared with
# headless-runtime-attempt.sh and headless-runtime-run.sh.
# shellcheck disable=SC2154

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_HEADLESS_RUNTIME_AGY_LOADED:-}" ]] && return 0
_HEADLESS_RUNTIME_AGY_LOADED=1
_HEADLESS_AGY_CLI_MISSING_REASON="worker_runtime_cli_missing"
_HEADLESS_AGY_GROUP_3P="third_party"
_HEADLESS_AGY_GROUP_GEMINI="gemini"
_HEADLESS_AGY_REASON_MODEL_UNAVAILABLE="model_unavailable"

if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_agy_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_agy_lib_path" == "${BASH_SOURCE[0]}" ]] && _agy_lib_path="."
	SCRIPT_DIR="$(cd "$_agy_lib_path" && pwd)"
	unset _agy_lib_path
fi

_headless_runtime_is_agy() {
	local runtime_name="${1:-${headless_runtime:-}}"
	case "$runtime_name" in
	agy | antigravity) return 0 ;;
	*) return 1 ;;
	esac
}

_headless_agy_provider_is_agy() {
	local provider="${1:-}"
	case "$provider" in
	agy | antigravity | agy-3p | agy-gemini) return 0 ;;
	*) return 1 ;;
	esac
}

_headless_agy_provider_group_for_model() {
	local raw_model="${1:-}"
	case "$raw_model" in
	agy-3p | agy-3p/*) printf '%s' "$_HEADLESS_AGY_GROUP_3P" ;;
	agy-gemini | agy-gemini/*) printf '%s' "$_HEADLESS_AGY_GROUP_GEMINI" ;;
	agy/claude-* | agy/gpt-* | antigravity/claude-* | antigravity/gpt-* | claude-* | gpt-*)
		printf '%s' "$_HEADLESS_AGY_GROUP_3P"
		;;
	agy/gemini-* | antigravity/gemini-* | gemini-*)
		printf '%s' "$_HEADLESS_AGY_GROUP_GEMINI"
		;;
	*) printf '%s' "${AIDEVOPS_AGY_PROVIDER_GROUP:-auto}" ;;
	esac
	return 0
}

_headless_agy_cache_file_path() {
	if [[ -n "${AIDEVOPS_AGY_CACHE_FILE:-}" ]]; then
		printf '%s' "$AIDEVOPS_AGY_CACHE_FILE"
		return 0
	fi
	if [[ -n "${AIDEVOPS_AGY_STATUS_CACHE:-}" ]]; then
		printf '%s' "$AIDEVOPS_AGY_STATUS_CACHE"
		return 0
	fi
	local tmp_root="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	printf '%s' "${tmp_root}/agy-consultant-status.json"
	return 0
}

_headless_agy_invalidate_cache() {
	local cache_file=""
	cache_file=$(_headless_agy_cache_file_path)
	[[ -n "$cache_file" && -f "$cache_file" ]] || return 0
	rm -f "$cache_file" 2>/dev/null || true
	return 0
}

# Sync caller-scoped headless_runtime with selected_model when --runtime was not
# explicitly pinned by the caller. Allows first-class agy-3p/* / agy-gemini/* /
# agy/* models in model-routing-table.json to execute via agy and fail over
# cleanly to/from OpenCode providers on retry or escalation.
_headless_agy_sync_runtime_for_model() {
	local model="${1:-}"
	local provider=""
	[[ "$model" == */* ]] && provider="${model%%/*}"
	if _headless_agy_provider_is_agy "$provider"; then
		if [[ "${_headless_runtime_explicit:-0}" != "1" ]]; then
			headless_runtime="agy"
		fi
		return 0
	fi
	if [[ "${_headless_runtime_explicit:-0}" != "1" ]] && _headless_runtime_is_agy "${headless_runtime:-}"; then
		headless_runtime="opencode"
	fi
	return 0
}

_headless_agy_resolve_bin() {
	local candidate="${AIDEVOPS_AGY_BIN:-agy}"
	if [[ "$candidate" == */* ]]; then
		[[ -x "$candidate" ]] || return 1
		printf '%s' "$candidate"
		return 0
	fi
	type -P "$candidate" 2>/dev/null || return 1
	return 0
}

# #aidevops:trust-boundary: agy always executes cloud-hosted models, so refuse
# invocation before any CLI probe whenever local-only policy or private-workload
# isolation is active.
_headless_agy_assert_cloud_allowed() {
	if declare -F _headless_private_workload_enabled >/dev/null 2>&1 && _headless_private_workload_enabled; then
		print_error "agy runtime cannot be used for --private-workload runs (cloud runtime)"
		return 64
	fi
	if declare -F vault_runtime_policy_bound >/dev/null 2>&1 && vault_runtime_policy_bound; then
		print_error "agy runtime blocked by AIDEVOPS_RUNTIME_POLICY (cloud models are disallowed under local-only policy)"
		return 64
	fi
	return 0
}

# Normalize a model slug for agy CLI: strip agy/ / agy-3p/ / agy-gemini/ /
# antigravity/ prefixes, preserve bare slugs, and ignore foreign OpenCode prefixes.
_headless_agy_strip_model_prefix() {
	local raw_model="${1:-}"
	case "$raw_model" in
	"") printf '%s' "" ;;
	agy/*) printf '%s' "${raw_model#agy/}" ;;
	agy-3p/*) printf '%s' "${raw_model#agy-3p/}" ;;
	agy-gemini/*) printf '%s' "${raw_model#agy-gemini/}" ;;
	antigravity/*) printf '%s' "${raw_model#antigravity/}" ;;
	*/*) printf '%s' "" ;;
	*) printf '%s' "$raw_model" ;;
	esac
	return 0
}

_headless_agy_model_has_effort_suffix() {
	case "${1:-}" in
	*-low | *-medium | *-high | *-xhigh | *-max) return 0 ;;
	*) return 1 ;;
	esac
}

_headless_agy_effort_for_tier() {
	local tier="${1:-standard}"
	local variant="${2:-}"
	case "$variant" in
	low | medium | high | xhigh | max)
		printf '%s' "$variant"
		return 0
		;;
	esac
	case "$tier" in
	simple) printf '%s' "low" ;;
	thinking) printf '%s' "high" ;;
	*) printf '%s' "medium" ;;
	esac
	return 0
}

# Resolve an agy mainAgent name safely. Only pass --agent when a plugin
# mainAgent exists; omit for default/subagent names so agy keeps built-in
# subagents (research, image-generator) and plugin rules without failing.
_headless_agy_resolve_agent() {
	local requested="${1:-}"
	if [[ "${AIDEVOPS_AGY_DEFAULT_AGENT:-0}" == "1" ]]; then
		return 0
	fi
	local plugin_dir="${AIDEVOPS_AGY_PLUGIN_DIR:-${HOME}/.gemini/config/plugins/aidevops}"
	local candidate=""
	case "$requested" in
	"" | "default") return 0 ;;
	"Build+" | "build+" | "build-plus" | "aidevops-build-plus")
		candidate="aidevops-build-plus"
		;;
	aidevops-*)
		candidate="$requested"
		;;
	*) return 0 ;;
	esac
	local agent_file="${plugin_dir}/agents/${candidate}.md"
	if [[ -f "$agent_file" ]] && grep -Eq '^[[:space:]]*mainAgent:[[:space:]]*true([[:space:]]|$)' "$agent_file" 2>/dev/null; then
		printf '%s' "$candidate"
	fi
	return 0
}

# Run zero-token agy status probe via agy_consultant.py and resolve the
# quota-checked model slug for the requested tier/provider_group.
# Outputs `agy/<model>` on stdout. Returns:
#   0  - ready
#   64 - blocked by local-only / private trust boundary
#   75 - unauthenticated or quota below floor (recoverable)
#   127 - agy CLI or consultant script missing
_headless_agy_select_model_and_preflight() {
	local tier="${1:-standard}"
	local model_override="${2:-}"
	_headless_agy_assert_cloud_allowed || return $?

	local agy_bin=""
	if ! agy_bin=$(_headless_agy_resolve_bin); then
		_WORKER_PRELAUNCH_FAILURE_REASON="$_HEADLESS_AGY_CLI_MISSING_REASON"
		print_error "agy CLI not found (set AIDEVOPS_AGY_BIN or install agy)"
		return 127
	fi

	local consultant_py="${AIDEVOPS_AGY_CONSULTANT_SCRIPT:-${SCRIPT_DIR}/agy_consultant.py}"
	if [[ ! -f "$consultant_py" ]]; then
		_WORKER_PRELAUNCH_FAILURE_REASON="$_HEADLESS_AGY_CLI_MISSING_REASON"
		print_error "agy consultant helper not found: ${consultant_py}"
		return 127
	fi

	local explicit_model=""
	explicit_model=$(_headless_agy_strip_model_prefix "$model_override")
	local provider_prefix="agy"
	case "$model_override" in
	agy-3p/*) provider_prefix="agy-3p" ;;
	agy-gemini/*) provider_prefix="agy-gemini" ;;
	esac
	local provider_group=""
	provider_group=$(_headless_agy_provider_group_for_model "$model_override")
	local force_quota="${AIDEVOPS_AGY_FORCE_QUOTA:-0}"
	local selected="" py_rc=0

	selected=$(
		python3 - "$consultant_py" "$agy_bin" "$tier" "$explicit_model" "$provider_group" "$force_quota" "$provider_prefix" <<'PY'
import os
from pathlib import Path
import sys

script_path, agy_bin, tier, explicit_model, provider_group, force_quota, provider_prefix = sys.argv[1:8]
scripts_dir = str(Path(script_path).resolve().parent)
if scripts_dir not in sys.path:
    sys.path.insert(0, scripts_dir)

from _agy_headless_preflight import PreflightOptions, headless_preflight

cache_env = os.environ.get("AIDEVOPS_AGY_CACHE_FILE", "").strip()
rc, model_id, err = headless_preflight(PreflightOptions(
    agy_bin=agy_bin,
    tier=tier,
    explicit_model=explicit_model,
    provider_group=provider_group,
    force_quota=(force_quota == "1"),
    provider_prefix=provider_prefix,
    cache_path=Path(cache_env) if cache_env else None,
))
if rc != 0:
    sys.stderr.write(f"[agy-preflight] {err}\n")
    sys.exit(rc)
print(model_id)
PY
	) || py_rc=$?

	if [[ "$py_rc" -ne 0 || -z "$selected" ]]; then
		_WORKER_PRELAUNCH_FAILURE_REASON="model_unavailable"
		return "${py_rc:-75}"
	fi
	printf '%s' "$selected"
	return 0
}

# Zero-token availability check for agy / agy-3p / agy-gemini providers used by
# headless-runtime-provider.sh::provider_auth_available.
# #aidevops:trust-boundary: fails closed under local-only policy or private workloads.
_headless_agy_provider_available() {
	local provider="${1:-agy}"
	_headless_agy_assert_cloud_allowed 2>/dev/null || return 1
	local agy_bin=""
	agy_bin=$(_headless_agy_resolve_bin 2>/dev/null) || return 1
	local consultant_py="${AIDEVOPS_AGY_CONSULTANT_SCRIPT:-${SCRIPT_DIR}/agy_consultant.py}"
	[[ -f "$consultant_py" ]] || return 1
	local group_pref=""
	group_pref=$(_headless_agy_provider_group_for_model "$provider")
	local force_quota="${AIDEVOPS_AGY_FORCE_QUOTA:-0}"
	python3 - "$consultant_py" "$agy_bin" "$group_pref" "$force_quota" <<'PY' >/dev/null 2>&1
import os
from pathlib import Path
import sys

script_path, agy_bin, group_pref, force_quota = sys.argv[1:5]
scripts_dir = str(Path(script_path).resolve().parent)
if scripts_dir not in sys.path:
    sys.path.insert(0, scripts_dir)

from _agy_headless_preflight import headless_pool_available

cache_env = os.environ.get("AIDEVOPS_AGY_CACHE_FILE", "").strip()
ok = headless_pool_available(
    agy_bin=agy_bin,
    provider_group=group_pref,
    force_quota=(force_quota == "1"),
    cache_path=Path(cache_env) if cache_env else None,
)
sys.exit(0 if ok else 1)
PY
	return $?
}

# Zero-token canary preflight for agy / agy-3p / agy-gemini models.
# Validates trust boundary, CLI presence, authentication, pool quota floor, and
# model catalogue membership without spending LLM tokens.
_headless_agy_canary() {
	local model="${1:-}"
	local tier="${2:-standard}"
	local preflight_rc=0 preflight_err="" preflight_tmp=""
	preflight_tmp=$(mktemp)
	_headless_agy_select_model_and_preflight "$tier" "$model" >/dev/null 2>"$preflight_tmp" || preflight_rc=$?
	if [[ "$preflight_rc" -eq 0 ]]; then
		rm -f "$preflight_tmp" 2>/dev/null || true
		return 0
	fi
	preflight_err=$(cat "$preflight_tmp" 2>/dev/null || printf '%s' "")
	_headless_agy_invalidate_cache
	if [[ "$preflight_err" == *"$_HEADLESS_AGY_REASON_MODEL_UNAVAILABLE"* ]] && [[ -n "${STATE_DIR:-}" ]]; then
		mkdir -p "$STATE_DIR" 2>/dev/null || true
		date +%s >"${STATE_DIR}/canary-last-fail" 2>/dev/null || true
		printf '%s\n' "$_HEADLESS_AGY_REASON_MODEL_UNAVAILABLE" >"${STATE_DIR}/canary-last-fail.reason" 2>/dev/null || true
		if declare -F _canary_extract_failure_detail >/dev/null 2>&1; then
			local agy_detail=""
			agy_detail=$(_canary_extract_failure_detail "$preflight_tmp" "$model")
			if [[ -n "$agy_detail" ]]; then
				printf '%s\n' "$agy_detail" >"${STATE_DIR}/canary-last-fail.detail" 2>/dev/null || true
			else
				rm -f "${STATE_DIR}/canary-last-fail.detail" 2>/dev/null || true
			fi
		else
			rm -f "${STATE_DIR}/canary-last-fail.detail" 2>/dev/null || true
		fi
		if declare -F _record_canary_provider_backoff >/dev/null 2>&1; then
			_record_canary_provider_backoff "$model" "$_HEADLESS_AGY_REASON_MODEL_UNAVAILABLE" "$preflight_tmp"
		fi
	fi
	rm -f "$preflight_tmp" 2>/dev/null || true
	return 1
}

# Caller-scoped model selection for `--runtime agy` invoked by _select_cmd_run_model.
_select_cmd_run_agy_model() {
	local agy_rc=0
	selected_model=$(_headless_agy_select_model_and_preflight "$tier_override" "$model_override") || agy_rc=$?
	if [[ "$agy_rc" -ne 0 ]]; then
		local outcome_reason="model_selection_failed"
		local retry_class="$_HRFF_RETRY_CLASS_INFRASTRUCTURE"
		if [[ "$agy_rc" -eq 64 ]]; then
			outcome_reason="protected_data_policy_blocked"
			retry_class="$_HRFF_RETRY_CLASS_MAINTAINER_GATE"
		elif [[ "$agy_rc" -eq 75 ]]; then
			_WORKER_PRELAUNCH_FAILURE_REASON="$_HEADLESS_AGY_REASON_MODEL_UNAVAILABLE"
		fi
		_hrff_write_external_outcome "$session_key" "$outcome_reason" "0" "$retry_class" || true
		_cmd_run_finish "$session_key" "$_HRW_STATUS_FAIL"
		return "$agy_rc"
	fi
	print_info "[lifecycle] post_model_select session=$session_key model=$selected_model runtime=agy pid=$$"
	if ! vault_data_policy_check "$selected_model" "$title" "$prompt"; then
		_hrff_write_external_outcome "$session_key" "protected_data_policy_blocked" "0" "$_HRFF_RETRY_CLASS_MAINTAINER_GATE" || true
		_cmd_run_finish "$session_key" "$_HRW_STATUS_FAIL"
		return 64
	fi
	return 0
}

# Opt-in OpenCode exhaustion fallback: only engages when explicitly enabled via
# AIDEVOPS_HEADLESS_AGY_FALLBACK=1, OpenCode returned exit 75, and the run is
# neither triage/model-replay nor local-only/private.
# Sets caller-scoped selected_model and headless_runtime="agy" on success.
_headless_agy_try_fallback_on_exhaustion() {
	local role_name="$1"
	local tier="${2:-standard}"
	local run_title="${3:-}"
	local run_prompt="${4:-}"
	[[ "${AIDEVOPS_HEADLESS_AGY_FALLBACK:-0}" == "1" ]] || return 1
	[[ "${headless_runtime:-opencode}" == "opencode" ]] || return 1
	[[ "$role_name" != "${HEADLESS_ROLE_TRIAGE:-triage}" && "$role_name" != "${HEADLESS_ROLE_MODEL_REPLAY:-model-replay}" ]] || return 1
	_headless_agy_assert_cloud_allowed 2>/dev/null || return 1

	local fallback_model=""
	fallback_model=$(_headless_agy_select_model_and_preflight "$tier" "") || return 1
	if declare -F vault_data_policy_check >/dev/null 2>&1; then
		vault_data_policy_check "$fallback_model" "$run_title" "$run_prompt" || return 64
	fi
	headless_runtime="agy"
	selected_model="$fallback_model"
	print_warning "[routing] OpenCode providers exhausted (exit 75); falling back to headless agy runtime (${fallback_model})"
	return 0
}

# Build the agy CLI headless command as null-delimited tokens.
# Args: selected_model prompt agent_name persisted_session role [extra_args...]
_build_agy_cmd() {
	local selected_model="$1"
	local prompt_text="$2"
	local requested_agent="$3"
	local persisted_session="$4"
	local role_name="$5"
	shift 5

	local agy_bin=""
	agy_bin=$(_headless_agy_resolve_bin 2>/dev/null) || agy_bin="${AIDEVOPS_AGY_BIN:-agy}"
	printf '%s\0' "$agy_bin" "--output-format" "stream-json"

	case "$role_name" in
	worker | pulse)
		if [[ "${AIDEVOPS_AGY_NO_SERVER:-1}" == "1" ]]; then
			printf '%s\0' "--no-server"
		fi
		printf '%s\0' "--dangerously-skip-permissions"
		;;
	*)
		printf '%s\0' "--mode" "plan"
		;;
	esac

	local agy_model=""
	agy_model=$(_headless_agy_strip_model_prefix "$selected_model")
	if [[ -n "$agy_model" ]]; then
		printf '%s\0' "--model" "$agy_model"
	fi
	if [[ -n "${_HEADLESS_AGY_EFFORT:-}" ]] && ! _headless_agy_model_has_effort_suffix "$agy_model"; then
		printf '%s\0' "--effort" "$_HEADLESS_AGY_EFFORT"
	fi

	local resolved_agent=""
	resolved_agent=$(_headless_agy_resolve_agent "$requested_agent")
	if [[ -n "$resolved_agent" ]]; then
		printf '%s\0' "--agent" "$resolved_agent"
	fi
	if [[ -n "$persisted_session" ]]; then
		printf '%s\0' "--resume" "$persisted_session"
	fi
	if [[ -n "${_HEADLESS_AGY_PROMPT_DIR:-}" ]]; then
		printf '%s\0' "--add-dir" "$_HEADLESS_AGY_PROMPT_DIR"
	fi
	if [[ $# -gt 0 ]]; then
		printf '%s\0' "$@"
	fi
	printf '%s\0' "--print=${prompt_text}"
	return 0
}

# Caller-scoped attempt command builder called by _prepare_run_attempt_command.
_prepare_agy_attempt_command() {
	if ! _headless_agy_resolve_bin >/dev/null 2>&1; then
		_report_run_attempt_prelaunch_failure \
			"_prepare_run_attempt_command.resolve_agy_cli" 1 \
			"$_HEADLESS_AGY_CLI_MISSING_REASON"
		return 1
	fi
	_HEADLESS_AGY_EFFORT=$(_headless_agy_effort_for_tier "${tier_override:-standard}" "${variant_override:-}")
	local arg=""
	while IFS= read -r -d '' arg; do cmd+=("$arg"); done < <(
		_build_agy_cmd "$selected_model" "$prompt_arg" "$agent_name" "$persisted_session" "$role" \
			"${extra_args[@]+"${extra_args[@]}"}"
	)
	return 0
}

_invoke_agy_sandboxed() {
	local output_file="$1"
	local exit_code_file="$2"
	local egress_mode="$3"
	local egress_worker_id="$4"
	shift 4
	local -a cmd=("$@")
	local runtime_role="${_invoke_role:-worker}"

	if ! prepare_headless_signing_sandbox_env "$runtime_role"; then
		print_error "Headless signing configuration could not be safely isolated for the sandbox"
		printf '%s' "87" >"$exit_code_file"
		return 87
	fi
	if ! prepare_headless_git_auth_sandbox_env "$runtime_role"; then
		print_error "Repository-bound worker Git authentication could not be safely isolated for the sandbox"
		printf '%s' "88" >"$exit_code_file"
		return 88
	fi
	local passthrough_csv=""
	passthrough_csv="$(build_sandbox_passthrough_csv "${_invoke_provider:-}" "$runtime_role")"
	if [[ -n "$passthrough_csv" ]]; then
		"$SANDBOX_EXEC_HELPER" run --timeout "$HEADLESS_SANDBOX_TIMEOUT_DEFAULT" \
			--allow-secret-io --egress-mode "$egress_mode" --worker-id "$egress_worker_id" \
			--passthrough "$passthrough_csv" -- "${cmd[@]}" 2>&1 | tee "$output_file"
	else
		"$SANDBOX_EXEC_HELPER" run --timeout "$HEADLESS_SANDBOX_TIMEOUT_DEFAULT" \
			--allow-secret-io --egress-mode "$egress_mode" --worker-id "$egress_worker_id" \
			-- "${cmd[@]}" 2>&1 | tee "$output_file"
	fi
	printf '%s' "${PIPESTATUS[0]}" >"$exit_code_file"
	return 0
}

_invoke_agy_bare() {
	local output_file="$1"
	local exit_code_file="$2"
	local egress_mode="$3"
	shift 3
	local -a cmd=("$@")

	if [[ "$egress_mode" == "required" ]]; then
		print_error "Whole-process worker egress is required, but the sandbox launcher is disabled or unavailable"
		printf '%s' "126" >"$exit_code_file"
		return 126
	fi
	if [[ "${AIDEVOPS_HEADLESS_SANDBOX_DISABLED:-}" == "1" ]]; then
		print_info "AIDEVOPS_HEADLESS_SANDBOX_DISABLED=1 — using bare timeout for agy (no privilege isolation)"
	fi
	cmd=(${WORKER_LIFECYCLE_PREFIX[@]+"${WORKER_LIFECYCLE_PREFIX[@]}"} "${cmd[@]}")
	timeout "$HEADLESS_SANDBOX_TIMEOUT_DEFAULT" "${cmd[@]}" 2>&1 | tee "$output_file"
	printf '%s' "${PIPESTATUS[0]}" >"$exit_code_file"
	return 0
}

# Run the agy CLI command in a subshell with work_dir as cwd, isolated from
# interactive session-bus/OpenCode state, and capture streamed JSON output.
# Args: output_file exit_code_file work_dir cmd_args...
_invoke_agy() {
	local output_file="$1"
	local exit_code_file="$2"
	local work_dir="$3"
	shift 3
	local -a cmd=("$@")
	if [[ -z "$work_dir" ]]; then
		print_error "Worker launch requires an explicit work directory"
		printf '%s' "75" >"$exit_code_file"
		return 0
	fi

	(
		set +e
		export AIDEVOPS_SESSION_BUS_DISABLE=1
		unset AIDEVOPS_OPENCODE_SESSION_ID OPENCODE_SESSION_ID OPENCODE_PID OPENCODE_RUN_ID
		local egress_mode="${AIDEVOPS_WORKER_EGRESS_MODE:-auto}"
		local egress_worker_id="${AIDEVOPS_WORKER_ID:-${_invoke_session_key:-headless}}"
		local lifecycle_status=0 private_workload=0
		local lifecycle_worktree="$work_dir"
		if [[ "$lifecycle_worktree" != /* ]]; then
			lifecycle_worktree="${PWD%/}/$lifecycle_worktree"
		fi
		if _headless_private_workload_enabled; then
			private_workload=1
		fi
		# shellcheck source=worker-lifecycle-state.sh
		source "${SCRIPT_DIR}/worker-lifecycle-state.sh"
		worker_lifecycle_prepare_launch "$lifecycle_worktree" "${SCRIPT_DIR}/../worker-lifecycle/worker-launch.py" "$private_workload" || lifecycle_status=$?
		if [[ "$lifecycle_status" -ne 0 ]]; then
			printf '%s' "$lifecycle_status" >"$exit_code_file"
			exit "$lifecycle_status"
		fi
		if ! cd "$work_dir"; then
			print_error "_invoke_agy: cd '${work_dir}' failed"
			printf '%s' "1" >"$exit_code_file"
			exit 1
		fi
		if [[ -x "${SANDBOX_EXEC_HELPER:-}" && "${AIDEVOPS_HEADLESS_SANDBOX_DISABLED:-}" != "1" ]]; then
			export AIDEVOPS_LIFECYCLE_WORKTREE="$lifecycle_worktree"
			export AIDEVOPS_PRIVATE_WORKLOAD="$private_workload"
			_invoke_agy_sandboxed "$output_file" "$exit_code_file" "$egress_mode" "$egress_worker_id" "${cmd[@]}" || exit $?
		else
			_invoke_agy_bare "$output_file" "$exit_code_file" "$egress_mode" "${cmd[@]}" || exit $?
		fi
	) || true
	return 0
}
