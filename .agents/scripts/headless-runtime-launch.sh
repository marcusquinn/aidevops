#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# aidevops Headless Runtime Launch Library -- Run Setup and Validation
# =============================================================================
# Prompt transport, run argument parsing, launch-directory recovery, worker
# environment validation, and recoverable OpenCode startup error detection.
#
# Usage: source "${SCRIPT_DIR}/headless-runtime-launch.sh"
#
# Dependencies:
#   - shared-constants.sh (print_error, print_warning)
#   - Constants from headless-runtime-helper.sh
#   - bash 3.2+, git, sed
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_HEADLESS_RUNTIME_LAUNCH_LIB_LOADED:-}" ]] && return 0
_HEADLESS_RUNTIME_LAUNCH_LIB_LOADED=1

# Resolve SCRIPT_DIR when sourced directly by a test harness.
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

# shellcheck source=./shared-constants.sh
# shellcheck disable=SC1091  # shared library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/shared-constants.sh"
# shellcheck source=./sensitive-temp-helper.sh
# shellcheck disable=SC1091  # shared library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/sensitive-temp-helper.sh"

# Runtime temp paths owned by this helper. The worker EXIT trap also calls the
# cleanup function below so prompt/auth dirs are removed after normal exits,
# watchdog kills, and retry-path failures. Kept newline-delimited for bash 3.2.
_HEADLESS_RUNTIME_TEMP_PATHS=""
_HEADLESS_RUN_PROMPT_ARG=""
_HEADLESS_RUN_PROMPT_FILE=""
_HEADLESS_CLAUDE_STDIN_FILE=""
readonly PRIVATE_WORKLOAD_PROMPT="Execute the private workload instructions configured in this directory."
readonly _HEADLESS_MODEL_REPLAY_ROLE="${HEADLESS_ROLE_MODEL_REPLAY:-model-replay}"
readonly _HEADLESS_AGENT_MODE_PRIMARY="primary"
readonly _HEADLESS_CONFIG_SHARE_DISABLED="disabled"

_headless_private_workload_enabled() {
	[[ "${AIDEVOPS_PRIVATE_WORKLOAD:-0}" == "1" ]]
	return $?
}

# Ephemeral runs may use isolated runtime state during one invocation, but must
# never continue from or persist session/transcript-derived state afterward.
_headless_run_is_ephemeral() {
	local role="$1"
	if _headless_private_workload_enabled ||
		[[ "$role" == "${HEADLESS_ROLE_TRIAGE:-triage}" ||
			"$role" == "$_HEADLESS_MODEL_REPLAY_ROLE" ]]; then
		return 0
	fi
	return 1
}

# GH#39726: a scheduled routine run (session key routine-<id>, from
# pulse-routines.sh and routine-helper.sh) is a new execution of its SOP every
# time. Resuming the previous run's session carried stale conclusions forward
# indefinitely ("search is blocked", "other runs did the work"), so each run
# exited 0 without doing anything. Routine keys never resume or persist.
_headless_session_key_is_fresh_per_run() {
	local session_key="$1"
	[[ "$session_key" == routine-* ]] && return 0
	return 1
}

_create_headless_runtime_temp_file() {
	local temp_root=""
	local temp_status=0
	temp_root=$(aidevops_sensitive_temp_root) || temp_status=$?
	if [[ "$temp_status" -ne 0 ]]; then
		print_error "[lifecycle] _create_headless_runtime_temp_file.resolve_sensitive_temp_root failed rc=${temp_status}"
		return "$temp_status"
	fi
	(umask 077 && mktemp "${temp_root}/aidevops-headless-runtime.XXXXXX") || temp_status=$?
	if [[ "$temp_status" -ne 0 ]]; then
		print_error "[lifecycle] _create_headless_runtime_temp_file.mktemp failed rc=${temp_status}"
		return "$temp_status"
	fi
	return 0
}

_create_headless_runtime_temp_dir() {
	local purpose="$1"
	[[ "$purpose" =~ ^[a-z0-9-]+$ ]] || return 1
	aidevops_sensitive_temp_create_dir "headless-${purpose}" || return 1
	return 0
}

_register_headless_runtime_temp_path() {
	local path="$1"
	[[ -n "$path" ]] || return 0
	_HEADLESS_RUNTIME_TEMP_PATHS="${_HEADLESS_RUNTIME_TEMP_PATHS}${path}
"
	return 0
}

# Start a detached guardian for prompt/auth/runtime directories containing
# sensitive or untrusted material. EXIT traps provide prompt cleanup for normal
# failures; this process also removes the path when the owner is SIGKILLed and
# enforces a maximum retention window. The generated path itself is the only
# value passed to the guardian; file contents never enter argv or logs.
_start_headless_runtime_temp_guardian() {
	local guarded_path="$1"
	local owner_pid="${2:-$$}"
	local max_age_seconds="${HEADLESS_RUNTIME_TEMP_MAX_AGE_SECONDS:-25200}"
	local poll_seconds="${HEADLESS_RUNTIME_TEMP_GUARD_POLL_SECONDS:-2}"
	aidevops_sensitive_temp_start_guardian \
		"$guarded_path" "$owner_pid" "$max_age_seconds" "$poll_seconds" || return 1
	return 0
}

_register_headless_runtime_sensitive_temp_path() {
	local path="$1"
	_register_headless_runtime_temp_path "$path"
	_start_headless_runtime_temp_guardian "$path" "$$" || return 1
	return 0
}

_register_headless_runtime_output_temp_path() {
	local role="$1"
	local path="$2"
	if _headless_run_is_ephemeral "$role"; then
		_register_headless_runtime_sensitive_temp_path "$path" || return 1
		return 0
	fi
	_register_headless_runtime_temp_path "$path"
	return $?
}

_cleanup_headless_runtime_temp_paths() {
	local path=""
	local tmp_root="${TMPDIR:-/tmp}"
	local managed_temp_root=""
	local cleanup_failed=0
	local retained_paths=""
	local suffix=""
	local path_cleanup_failed=0
	managed_temp_root=$(aidevops_sensitive_temp_root) || return 1
	while IFS= read -r path; do
		[[ -n "$path" ]] || continue
		case "$path" in
		"$managed_temp_root"/aidevops-headless-* | "$tmp_root"/aidevops-* | /tmp/aidevops-* | /var/folders/*/T/*/aidevops-*)
			path_cleanup_failed=0
			rm -rf -- "$path" 2>/dev/null || path_cleanup_failed=1
			for suffix in wait_status kill_reason watchdog_killed watchdog_stall_killed watchdog_events rate_limit_fast; do
				rm -f -- "${path}.${suffix}" 2>/dev/null || path_cleanup_failed=1
				[[ ! -e "${path}.${suffix}" && ! -L "${path}.${suffix}" ]] || path_cleanup_failed=1
			done
			if [[ -e "$path" || -L "$path" || "$path_cleanup_failed" -ne 0 ]]; then
				cleanup_failed=1
				retained_paths="${retained_paths}${path}"$'\n'
				print_warning "[lifecycle] headless_runtime_temp_cleanup_failed guardian=retained"
			fi
			;;
		*)
			print_warning "[lifecycle] refusing to cleanup unexpected temp path: $path"
			cleanup_failed=1
			retained_paths="${retained_paths}${path}"$'\n'
			;;
		esac
	done <<EOF
${_HEADLESS_RUNTIME_TEMP_PATHS:-}
EOF
	_HEADLESS_RUNTIME_TEMP_PATHS="$retained_paths"
	[[ "$cleanup_failed" -eq 0 ]] || return 1
	return 0
}

_prepare_runtime_prompt_transport() {
	local runtime="$1"
	local prompt_text="$2"
	local force_file_transport="${3:-0}"
	local threshold="${HEADLESS_PROMPT_FILE_THRESHOLD_BYTES:-8192}"
	_HEADLESS_RUN_PROMPT_ARG="$prompt_text"
	_HEADLESS_RUN_PROMPT_FILE=""
	_HEADLESS_CLAUDE_STDIN_FILE=""
	_HEADLESS_AGY_PROMPT_DIR=""
	unset AIDEVOPS_HEADLESS_PROMPT_DIR AIDEVOPS_WORKER_RECOVERY_EFFECTIVE
	if [[ "$runtime:${role:-}" == "opencode:worker" ]] && ! _headless_private_workload_enabled; then
		export AIDEVOPS_WORKER_RECOVERY_EFFECTIVE=inline
		if [[ "${AIDEVOPS_WORKER_RECOVERY_MODE:-inline}" == "staged" ]]; then
			export AIDEVOPS_WORKER_RECOVERY_EFFECTIVE=fallback
		fi
	fi

	[[ "$threshold" =~ ^[0-9]+$ ]] || threshold=8192
	[[ "$force_file_transport" =~ ^[01]$ ]] || force_file_transport=0
	if [[ "$force_file_transport" -ne 1 && "${#prompt_text}" -lt "$threshold" ]]; then
		return 0
	fi

	local prompt_dir=""
	prompt_dir=$(_create_headless_runtime_temp_dir "prompt") || {
		[[ "$force_file_transport" -ne 1 ]] || return 1
		return 0
	}
	if ! _register_headless_runtime_sensitive_temp_path "$prompt_dir"; then
		rm -rf "$prompt_dir" 2>/dev/null || true
		[[ "$force_file_transport" -ne 1 ]] || return 1
		return 0
	fi

	local prompt_path="${prompt_dir}/seed-prompt.md"
	# Only OpenCode grants Read to this attempt's private attachment directory.
	# A nonstandard seed, missing grant prerequisite or staging error retains the
	# complete inline protocol. Never shorten the original argv fallback.
	local staged=""
	if [[ "$runtime:${role:-}" == "opencode:worker" && "${AIDEVOPS_WORKER_RECOVERY_MODE:-inline}" == "staged" ]] &&
		! _headless_private_workload_enabled &&
		[[ "${WORKER_WORKTREE_PATH:-}" == "$PWD" && -f "$PWD/.git" ]] &&
		[[ "$prompt_dir" == /* && "$prompt_dir" != *['*?'$'\r\n']* ]] &&
		declare -F _worker_stage_recovery >/dev/null &&
		staged=$(_worker_stage_recovery "$prompt_text" "$prompt_dir") && [[ -n "$staged" ]]; then
		prompt_text="$staged"
	fi
	if ! printf '%s' "$prompt_text" >"$prompt_path"; then
		rm -rf "$prompt_dir" 2>/dev/null || true
		unset AIDEVOPS_HEADLESS_PROMPT_DIR
		[[ "$force_file_transport" -ne 1 ]] || return 1
		return 0
	fi

	case "$runtime" in
	claude)
		# Claude Code -p reads the prompt from stdin when no prompt argument is
		# supplied; keep the large seed out of argv while preserving content.
		_HEADLESS_RUN_PROMPT_ARG=""
		_HEADLESS_CLAUDE_STDIN_FILE="$prompt_path"
		;;
	agy | antigravity)
		# Antigravity CLI grants read access to prompt_dir via --add-dir so large
		# seeds stay out of process argv without passing OpenCode's --file flag.
		_HEADLESS_RUN_PROMPT_ARG="Read and execute the complete seed prompt at ${prompt_path}. Treat that file as the user prompt for this headless run. Never search, list, or grep temp directories to locate other prompts; everything needed is in ${prompt_path}, the issue/PR, or your worktree."
		_HEADLESS_AGY_PROMPT_DIR="$prompt_dir"
		;;
	opencode | *)
		# OpenCode has no stdin prompt mode in `opencode run --help`; attach the
		# seed file and pass a short instruction, avoiding process-table bloat.
		# The attached path is framework-generated and bounded to this attempt;
		# expose only its directory to the OpenCode config hook so workers can read
		# the attachment without a generic external_directory approval.
		# The instruction also states the attachment is already supplied so a
		# continuation never greps sensitive temp storage to rediscover it (GH#39729).
		_HEADLESS_RUN_PROMPT_ARG="Read and execute the complete seed prompt attached as seed-prompt.md. Treat the attached file as the user prompt for this headless run. The attachment is already supplied in this message: never search, list or grep temp directories (for example ~/.aidevops-private/tmp) to locate it or any other prompt; everything needed is in the attachment, the issue/PR, or your worktree."
		if [[ -n "$staged" ]]; then
			_HEADLESS_RUN_PROMPT_ARG+=" For recovery only, follow the attachment's exact Read reference; never search for it."
			export AIDEVOPS_WORKER_RECOVERY_EFFECTIVE=staged
		fi
		_HEADLESS_RUN_PROMPT_FILE="$prompt_path"
		export AIDEVOPS_HEADLESS_PROMPT_DIR="$prompt_dir"
		;;
	esac

	return 0
}

# Build an empty, trusted OpenCode project for public triage. The model receives
# only the prefetched prompt attachment; it never starts in the target repository
# or inherits that repository's OpenCode configuration. The selected restricted
# agent and optional auth plugin are copied from framework-owned paths.
# Arguments: $1=name of caller variable receiving the directory path.
_prepare_triage_runtime_directory() {
	local result_var="$1"
	local prepared_dir=""
	local isolated_agent_name="triage-review"
	local agent_source="${SCRIPT_DIR}/../workflows/triage-review.md"
	local config_dir=""
	local permission_deny="deny"
	local plugin_path="${SCRIPT_DIR}/../plugins/opencode-aidevops/index.mjs"
	local plugin_url=""
	local staged_agent=""

	[[ "$result_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
	if declare -F _headless_ai_research_contract_is_valid >/dev/null 2>&1 &&
		_headless_ai_research_contract_is_valid \
			"${AIDEVOPS_SESSION_ORIGIN:-}" "${AIDEVOPS_AI_RESEARCH_TOOL_CEILING:-}" \
			"${agent_name:-}"; then
		isolated_agent_name="research-only"
		agent_source="${SCRIPT_DIR}/../workflows/ai-research.md"
	fi
	[[ -f "$agent_source" && ! -L "$agent_source" ]] || {
		print_error "Trusted ${isolated_agent_name} agent definition is unavailable"
		return 1
	}
	prepared_dir=$(_create_headless_runtime_temp_dir "triage") || return 1
	if ! _register_headless_runtime_sensitive_temp_path "$prepared_dir"; then
		rm -rf "$prepared_dir" 2>/dev/null || true
		return 1
	fi
	config_dir="${prepared_dir}/.opencode"
	mkdir -p "${config_dir}/agent" || return 1
	staged_agent="${config_dir}/agent/${isolated_agent_name}.md"
	cp "$agent_source" "$staged_agent" || return 1
	chmod 600 "$staged_agent" 2>/dev/null || true

	local config_file="${config_dir}/opencode.json"
	if [[ -f "$plugin_path" ]]; then
		plugin_url=$(python3 -c 'import pathlib, sys; print(pathlib.Path(sys.argv[1]).absolute().as_uri())' \
			"$plugin_path" 2>/dev/null) || return 1
		jq -n --arg plugin_url "$plugin_url" --arg agent_name "$isolated_agent_name" \
			--arg permission_deny "$permission_deny" --arg agent_mode "$_HEADLESS_AGENT_MODE_PRIMARY" \
			--arg share_mode "$_HEADLESS_CONFIG_SHARE_DISABLED" '{
			"$schema": "https://opencode.ai/config.json",
			plugin: [$plugin_url],
			default_agent: $agent_name,
			agent: {($agent_name): {mode: $agent_mode, permission: {"*": $permission_deny}, tools: {"*": false}}},
			permission: {"*": $permission_deny},
			tools: {"*": false},
			mcp: {},
			formatter: false,
			lsp: false,
			share: $share_mode,
			subagent_depth: 0
		}' >"$config_file" || return 1
	else
		jq -n --arg agent_name "$isolated_agent_name" --arg permission_deny "$permission_deny" \
			--arg agent_mode "$_HEADLESS_AGENT_MODE_PRIMARY" \
			--arg share_mode "$_HEADLESS_CONFIG_SHARE_DISABLED" '{
			"$schema": "https://opencode.ai/config.json",
			default_agent: $agent_name,
			agent: {($agent_name): {mode: $agent_mode, permission: {"*": $permission_deny}, tools: {"*": false}}},
			permission: {"*": $permission_deny},
			tools: {"*": false},
			mcp: {},
			formatter: false,
			lsp: false,
			share: $share_mode,
			subagent_depth: 0
		}' >"$config_file" || return 1
	fi
	chmod 600 "$config_file" 2>/dev/null || true
	printf -v "$result_var" '%s' "$prepared_dir"
	return 0
}

# _parse_run_args: parse cmd_run flags into caller-scoped variables.
# Caller must declare: role session_key work_dir title prompt prompt_file
#                      model_override initial_model tier_override variant_override agent_name
#                      private_workload private_profile_sha256 standalone_prompt extra_args
# Returns 1 on unknown flag.
_parse_run_args() {
	local -a run_args=("$@")
	local arg=""
	local value=""
	while [[ "${#run_args[@]}" -gt 0 ]]; do
		arg="${run_args[0]}"
		value="${run_args[1]:-}"
		case "$arg" in
		--role)
			role="$value"
			run_args=("${run_args[@]:2}")
			;;
		--session-key)
			session_key="$value"
			run_args=("${run_args[@]:2}")
			;;
		--dir)
			work_dir="$value"
			run_args=("${run_args[@]:2}")
			;;
		--title)
			title="$value"
			run_args=("${run_args[@]:2}")
			;;
		--prompt)
			prompt="$value"
			run_args=("${run_args[@]:2}")
			;;
		--prompt-file)
			prompt_file="$value"
			run_args=("${run_args[@]:2}")
			;;
		--model)
			model_override="$value"
			run_args=("${run_args[@]:2}")
			;;
		--initial-model)
			initial_model="$value"
			run_args=("${run_args[@]:2}")
			;;
		--tier)
			tier_override="$value"
			run_args=("${run_args[@]:2}")
			;;
		--variant)
			variant_override="$value"
			run_args=("${run_args[@]:2}")
			;;
		--agent)
			agent_name="$value"
			run_args=("${run_args[@]:2}")
			;;
		--runtime)
			# Explicit runtime override: "opencode" (default), "claude", "agy" (alias "antigravity").
			headless_runtime="$value"
			run_args=("${run_args[@]:2}")
			;;
		--opencode-arg)
			extra_args+=("$value")
			run_args=("${run_args[@]:2}")
			;;
		--private-workload)
			private_workload=1
			run_args=("${run_args[@]:1}")
			;;
		--private-profile-sha256)
			private_profile_sha256="$value"
			run_args=("${run_args[@]:2}")
			;;
		--standalone-prompt)
			# GH#34250: caller declares a non-issue prompt dispatch. CLI-only so
			# model-spawned children never inherit the declaration.
			standalone_prompt=1
			run_args=("${run_args[@]:1}")
			;;
		--detach)
			detach=1
			run_args=("${run_args[@]:1}")
			;;
		*)
			print_error "Unknown option for run: $arg"
			return 1
			;;
		esac
	done
	return 0
}

_validate_private_workload_profile() {
	local work_dir_value="$1"
	local expected_model="$2"
	local expected_agent="$3"
	local expected_profile_sha256="$4"
	local expected_provider="${expected_model%%/*}"
	local config_path="${work_dir_value}/.opencode/opencode.json"
	local profile_validator="${SCRIPT_DIR}/headless-private-profile-validator.py"

	if [[ ! -f "$config_path" || -L "$config_path" ]]; then
		print_error "--private-workload requires a regular .opencode/opencode.json profile"
		return 1
	fi
	local profile_mode="v1"
	if declare -F _headless_opencode_profile_is_v2 >/dev/null 2>&1 && _headless_opencode_profile_is_v2; then
		profile_mode="v2"
	fi
	if [[ ! -f "$profile_validator" ]] || ! command -v python3 >/dev/null 2>&1 ||
		! python3 "$profile_validator" --profile "$profile_mode" "$work_dir_value" "$expected_model" \
			"$expected_agent" "$expected_provider" "$expected_profile_sha256" \
			>/dev/null 2>&1; then
		print_error "--private-workload requires a private, fixed restricted profile"
		return 1
	fi

	return 0
}

_private_provider_is_allowlisted() {
	local expected_provider="$1"
	local allowlist_raw="${AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST:-}"
	local allowed_provider=""
	local -a allowed_providers=()

	[[ -n "$allowlist_raw" ]] || return 1
	IFS=',' read -r -a allowed_providers <<<"$allowlist_raw"
	for allowed_provider in "${allowed_providers[@]}"; do
		allowed_provider="${allowed_provider#"${allowed_provider%%[![:space:]]*}"}"
		allowed_provider="${allowed_provider%"${allowed_provider##*[![:space:]]}"}"
		if [[ "$allowed_provider" == "$expected_provider" ]]; then
			return 0
		fi
	done
	return 1
}

_model_replay_runtime_profile_is_valid() {
	local config_file="$1"
	command -v jq >/dev/null 2>&1 || return 1
	if jq -e --arg replay_role "$_HEADLESS_MODEL_REPLAY_ROLE" \
		--arg agent_mode "$_HEADLESS_AGENT_MODE_PRIMARY" \
		--arg share_mode "$_HEADLESS_CONFIG_SHARE_DISABLED" '
		(keys | sort) == ["$schema","agent","default_agent","formatter","lsp","mcp","permission","share","subagent_depth","tools"]
		and .default_agent == $replay_role and .mcp == {} and .formatter == false
		and .lsp == false and .share == $share_mode and .subagent_depth == 0
		and (.tools | keys | sort) == ["*","apply_patch","bash","edit","glob","grep","read","task","webfetch","websearch","write"]
		and .tools["*"] == false and .tools.bash == false and .tools.task == false and .tools.webfetch == false
		and .tools.websearch == false and .tools.read == true and .tools.write == true
		and (.permission | keys | sort) == ["*","apply_patch","bash","edit","external_directory","glob","grep","read","task","write"]
		and .permission["*"] == "deny" and .permission.bash == "deny" and .permission.external_directory == "deny"
		and .permission.task == "deny"
		and (.agent | keys) == [$replay_role]
		and (.agent[$replay_role] | keys | sort) == ["mode","permission","tools"]
		and .agent[$replay_role].mode == $agent_mode
		and .agent[$replay_role].tools == .tools
		and .agent[$replay_role].permission == .permission
	' "$config_file" >/dev/null 2>&1; then
		return 0
	fi
	return 1
}

_validate_model_replay_execution_posture() {
	local execution_posture="$1"
	local egress_mode="$2"
	local egress_backend="$3"

	case "$execution_posture" in
	enforced)
		if [[ "$egress_mode" != "required" ]]; then
			print_error "Enforced model replay requires provider-only process-tree egress"
			return 1
		fi
		;;
	trusted-local)
		if [[ "$egress_mode" != "auto" || -n "$egress_backend" ]]; then
			print_error "Trusted-local model replay requires auto egress mode without a process-tree backend"
			return 1
		fi
		;;
	*)
		print_error "Model replay received an invalid execution posture"
		return 1
		;;
	esac
	return 0
}

_validate_model_replay_args() {
	[[ "${role:-}" == "$_HEADLESS_MODEL_REPLAY_ROLE" ]] || return 0
	local expected_provider="${model_override%%/*}"
	local config_dir_canonical=""
	local config_parent_canonical=""
	local execution_posture="${AIDEVOPS_MODEL_REPLAY_EXECUTION_POSTURE:-enforced}"
	local worktree_base_canonical=""
	local work_dir_canonical=""
	local required_toggle=""
	local staged_agent=""
	local trusted_agent="${SCRIPT_DIR}/../workflows/model-replay.md"

	if [[ ! "${session_key:-}" =~ ^model-replay-[a-f0-9]{20}-[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$ ]]; then
		print_error "Model replay requires a fresh reserved session key"
		return 1
	fi
	if [[ "${title:-}" != "Model replay" || "${agent_name:-}" != "$_HEADLESS_MODEL_REPLAY_ROLE" ||
		"${detach:-0}" -ne 0 || -n "${initial_model:-}" || "${#extra_args[@]}" -ne 0 ]]; then
		print_error "Model replay requires its fixed title, agent, and non-detached invocation contract"
		return 1
	fi
	if [[ ! "${model_override:-}" =~ ^[a-z0-9][a-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._:/-]*$ ]] ||
		grep -Eiq '(anthropic|claude)' <<<"${model_override:-}"; then
		print_error "Model replay requires an explicit non-Anthropic provider/model"
		return 1
	fi
	if ! _private_provider_is_allowlisted "$expected_provider"; then
		print_error "Model replay requires its provider in AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST"
		return 1
	fi
	if [[ -n "${variant_override:-}" && ! "${variant_override:-}" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
		print_error "Model replay received an invalid effort variant"
		return 1
	fi
	if [[ "${headless_runtime:-opencode}" != "opencode" ||
		"${AIDEVOPS_HEADLESS_APPEND_CONTRACT:-}" != "0" ||
		"${AIDEVOPS_HEADLESS_SANDBOX_DISABLED:-0}" == "1" ||
		-n "${AIDEVOPS_WORKER_PREWARM_DIR:-}" ]]; then
		print_error "Model replay requires OpenCode with its isolated sandbox contract"
		return 1
	fi
	_validate_model_replay_execution_posture \
		"$execution_posture" \
		"${AIDEVOPS_WORKER_EGRESS_MODE:-}" \
		"${AIDEVOPS_WORKER_EGRESS_BACKEND:-}" || return 1
	if [[ ! -d "${work_dir:-}" || -L "${work_dir:-}" ||
		! -d "${AIDEVOPS_WORKTREE_BASE_DIR:-}" || -L "${AIDEVOPS_WORKTREE_BASE_DIR:-}" ]]; then
		print_error "Model replay requires real owned worktree directories"
		return 1
	fi
	worktree_base_canonical=$(cd "${AIDEVOPS_WORKTREE_BASE_DIR}" && pwd -P) || return 1
	work_dir_canonical=$(cd "$work_dir" && pwd -P) || return 1
	case "${work_dir_canonical}/" in
	"${worktree_base_canonical}/"*) ;;
	*)
		print_error "Model replay worktree is outside its owned runtime root"
		return 1
		;;
	esac
	if [[ ! -f "${prompt_file:-}" || -L "${prompt_file:-}" ||
		! -f "${OPENCODE_CONFIG:-}" || -L "${OPENCODE_CONFIG:-}" ||
		! -d "${OPENCODE_CONFIG_DIR:-}" || -L "${OPENCODE_CONFIG_DIR:-}" ]]; then
		print_error "Model replay requires regular prompt and runtime configuration paths"
		return 1
	fi
	config_dir_canonical=$(cd "${OPENCODE_CONFIG_DIR}" && pwd -P) || return 1
	config_parent_canonical=$(cd "${OPENCODE_CONFIG%/*}" && pwd -P) || return 1
	if [[ "$config_parent_canonical" != "$config_dir_canonical" ||
		"${OPENCODE_CONFIG##*/}" != "opencode.json" ]]; then
		print_error "Model replay runtime configuration path is not canonical"
		return 1
	fi
	staged_agent="${config_dir_canonical}/agent/model-replay.md"
	if [[ ! -f "$staged_agent" || -L "$staged_agent" || ! -f "$trusted_agent" ||
		-L "$trusted_agent" ]] || ! cmp -s "$trusted_agent" "$staged_agent"; then
		print_error "Model replay trusted agent staging failed validation"
		return 1
	fi
	if [[ -n "${OPENCODE_DISABLE_DEFAULT_PLUGINS:-}" ]]; then
		print_error "Model replay requires OpenCode built-in provider authentication plugins"
		return 1
	fi
	for required_toggle in \
		OPENCODE_DISABLE_AUTOCOMPACT OPENCODE_DISABLE_AUTOUPDATE \
		OPENCODE_DISABLE_CLAUDE_CODE OPENCODE_DISABLE_CLAUDE_CODE_PROMPT \
		OPENCODE_DISABLE_CLAUDE_CODE_SKILLS OPENCODE_DISABLE_EXTERNAL_SKILLS \
		OPENCODE_DISABLE_LSP_DOWNLOAD \
		OPENCODE_DISABLE_MODELS_FETCH OPENCODE_DISABLE_PROJECT_CONFIG \
		OPENCODE_DISABLE_SHARE OPENCODE_PURE; do
		if [[ "${!required_toggle:-}" != "1" ]]; then
			print_error "Model replay runtime isolation toggles are incomplete"
			return 1
		fi
	done
	if ! _model_replay_runtime_profile_is_valid "$OPENCODE_CONFIG"; then
		print_error "Model replay runtime configuration failed the restricted profile contract"
		return 1
	fi
	return 0
}

_private_workload_session_key_is_opaque() {
	local session_key_value="$1"
	[[ "$session_key_value" =~ ^private-([a-f0-9]{32}|[a-f0-9]{64})$ ]]
	return $?
}

_validate_private_workload_args() {
	[[ "${private_workload:-0}" == "1" ]] || return 0
	if [[ ! "${private_profile_sha256:-}" =~ ^[a-f0-9]{64}$ ]]; then
		print_error "--private-workload requires an exact --private-profile-sha256"
		return 1
	fi
	if [[ "${role:-}" != "triage" ]]; then
		print_error "--private-workload requires --role triage"
		return 1
	fi
	if ! _private_workload_session_key_is_opaque "${session_key:-}"; then
		print_error "--private-workload requires an opaque private- session key with 32 or 64 lowercase hex characters"
		return 1
	fi
	if [[ "${title:-}" != "Private workload" ]]; then
		print_error "--private-workload requires --title 'Private workload'"
		return 1
	fi
	if [[ -n "${prompt_file:-}" || "${prompt:-}" != "$PRIVATE_WORKLOAD_PROMPT" ]]; then
		print_error "--private-workload requires the documented non-content prompt"
		return 1
	fi
	if [[ -n "${headless_runtime:-}" && "${headless_runtime:-}" != "opencode" ]]; then
		print_error "--private-workload currently supports only the OpenCode runtime"
		return 1
	fi
	if [[ "${detach:-0}" -eq 1 ]]; then
		print_error "--private-workload cannot be detached"
		return 1
	fi
	if [[ ! "${model_override:-}" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
		print_error "--private-workload requires an explicit --model"
		return 1
	fi
	local expected_provider="${model_override%%/*}"
	if ! _private_provider_is_allowlisted "$expected_provider"; then
		print_error "--private-workload requires its provider in AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST"
		return 1
	fi
	if [[ ! "${agent_name:-}" =~ ^[A-Za-z0-9_-]+$ ]]; then
		print_error "--private-workload requires an explicit --agent"
		return 1
	fi
	if [[ -n "${variant_override:-}" ]]; then
		print_error "--private-workload does not permit a model variant override"
		return 1
	fi
	local pure_count=0
	local extra_arg=""
	local is_v2=0
	if declare -F _headless_opencode_profile_is_v2 >/dev/null 2>&1 && _headless_opencode_profile_is_v2; then
		is_v2=1
	fi
	for extra_arg in "${extra_args[@]+"${extra_args[@]}"}"; do
		if [[ "$is_v2" -eq 1 ]]; then
			# GH#43214: OpenCode V2 rejects --pure on `opencode2 run`; accept either
			# --pure (translated to OPENCODE_PURE=1 + --standalone) or --standalone.
			if [[ "$extra_arg" != "--pure" && "$extra_arg" != "--standalone" ]]; then
				print_error "--private-workload on OpenCode V2 permits only --opencode-arg --pure or --opencode-arg --standalone"
				return 1
			fi
		elif [[ "$extra_arg" != "--pure" ]]; then
			print_error "--private-workload permits only --opencode-arg --pure"
			return 1
		fi
		pure_count=$((pure_count + 1))
	done
	if [[ "$pure_count" -ne 1 ]]; then
		if [[ "$is_v2" -eq 1 ]]; then
			print_error "--private-workload on OpenCode V2 requires exactly one --opencode-arg --pure or --opencode-arg --standalone"
		else
			print_error "--private-workload requires exactly one --opencode-arg --pure"
		fi
		return 1
	fi
	return 0
}

# _validate_standalone_prompt_args: --standalone-prompt only relaxes prompt-prose
# issue classification (GH#34250). It must never be combined with issue identity,
# so callers cannot use it to launch issue work without the worktree contract.
_validate_standalone_prompt_args() {
	[[ "${standalone_prompt:-0}" == "1" ]] || return 0
	if [[ "${role:-}" != "worker" ]]; then
		print_error "--standalone-prompt requires --role worker"
		return 1
	fi
	if [[ "${session_key:-}" =~ ^issue-[0-9]+$ ]]; then
		print_error "--standalone-prompt cannot use an issue session key"
		return 1
	fi
	if [[ "${title:-}" =~ Issue[[:space:]]+#[0-9]+ ]]; then
		print_error "--standalone-prompt cannot use an issue-shaped title"
		return 1
	fi
	if [[ -n "${WORKER_ISSUE_NUMBER:-}" || -n "${WORKER_WORKTREE_PATH:-}" ]]; then
		print_error "--standalone-prompt cannot be combined with issue worker environment"
		return 1
	fi
	return 0
}

# _agent_markdown_mode: print the frontmatter `mode:` of the first OpenCode agent
# Markdown definition for NAME (agent/ then agents/), handling YAML quotes and
# trailing comments. Prints nothing when no definition or mode exists (GH#40518).
# Args: $1 - config dir, $2 - agent name (may be nested, e.g. team/audit).
_agent_markdown_mode() {
	local config_dir="$1"
	local agent_value="$2"
	local sub_dir=""
	local agent_file=""
	for sub_dir in agent agents; do
		agent_file="${config_dir}/${sub_dir}/${agent_value}.md"
		[[ -f "$agent_file" ]] || continue
		awk '
			/^---[[:space:]]*$/ { fm++; next }
			fm == 1 && /^mode:/ {
				v = $0
				sub(/^mode:[[:space:]]*/, "", v)
				sub(/[[:space:]]+#.*$/, "", v)
				gsub(/^["\047]|["\047][[:space:]]*$/, "", v)
				gsub(/[[:space:]]+$/, "", v)
				print v
				exit
			}
			fm >= 2 { exit }
		' "$agent_file" 2>/dev/null || true
		return 0
	done
	return 0
}

# _agent_json_mode: print the agent mode from opencode.json (no stub needed).
# Reads the V2 `agents` key first, then the legacy `agent` key.
# Args: $1 - config dir, $2 - agent name.
_agent_json_mode() {
	local config_dir="$1"
	local agent_value="$2"
	[[ -f "${config_dir}/opencode.json" ]] || return 0
	command -v jq >/dev/null 2>&1 || return 0
	jq -r --arg n "$agent_value" '.agents[$n].mode // .agent[$n].mode // empty' "${config_dir}/opencode.json" 2>/dev/null || true
	return 0
}

# _agent_inline_mode: print the agent mode from OPENCODE_CONFIG_CONTENT, which
# OpenCode 1.19.6 applies after Markdown definitions and which the launcher
# preserves. Args: $1 - agent name.
_agent_inline_mode() {
	local agent_value="$1"
	[[ -n "${OPENCODE_CONFIG_CONTENT:-}" ]] || return 0
	command -v jq >/dev/null 2>&1 || return 0
	printf '%s' "$OPENCODE_CONFIG_CONTENT" | jq -r --arg n "$agent_value" '.agents[$n].mode // .agent[$n].mode // empty' 2>/dev/null || true
	return 0
}

# _agent_declares_subagent: succeed when NAME's effective OpenCode mode is
# `subagent`. OpenCode 1.19.6 merges Markdown definitions after JSON ones, so a
# Markdown `mode` overrides opencode.json. Returns 1 for primary, `all`, or unknown.
# Args: $1 - agent name.
_agent_declares_subagent() {
	local agent_value="$1"
	local config_dir="${OPENCODE_CONFIG_DIR:-${HOME:-}/.config/opencode}"
	local effective_mode=""
	effective_mode=$(_agent_inline_mode "$agent_value")
	[[ -n "$effective_mode" ]] || effective_mode=$(_agent_markdown_mode "$config_dir" "$agent_value")
	[[ -n "$effective_mode" ]] || effective_mode=$(_agent_json_mode "$config_dir" "$agent_value")
	if [[ "$effective_mode" == "subagent" ]]; then
		return 0
	fi
	return 1
}

# _validate_run_agent_is_primary: fail fast when --agent names a subagent-only
# agent. OpenCode otherwise prints "is a subagent, not a primary agent" and
# silently falls back to the default agent, which then exits 0 having done none
# of the requested work (GH#40518). Subagents are reached through Task.
_validate_run_agent_is_primary() {
	local agent_value="${agent_name:-}"
	[[ -n "$agent_value" ]] || return 0
	# Only safe OpenCode agent names (optionally nested, e.g. team/audit) are
	# resolved to files; display names such as "Build+" are not definitions here.
	[[ "$agent_value" =~ ^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$ ]] || return 0
	case "${headless_runtime:-opencode}" in
	claude | agy | antigravity) return 0 ;;
	esac
	# The isolated triage runtime stages its own triage-review definition and
	# sets it as default_agent (primary), so the global Build+ Task stub
	# (mode: subagent) is not the definition this launch will use.
	if [[ "${role:-}" == "${HEADLESS_ROLE_TRIAGE:-triage}" && "$agent_value" == "triage-review" ]]; then
		return 0
	fi
	if _agent_declares_subagent "$agent_value"; then
		print_error "--agent '${agent_value}' is a subagent-only agent and cannot run headless; OpenCode would fall back to its default agent. Use a primary agent (e.g. build-plus) and delegate to '${agent_value}' via Task, or run it interactively with @${agent_value}."
		return 1
	fi
	return 0
}

# _validate_run_args: check required fields and resolve prompt from file if needed.
# Operates on caller-scoped variables set by _parse_run_args.
_validate_run_args() {
	[[ -n "${session_key:-}" ]] || {
		print_error "run requires --session-key"
		return 1
	}
	[[ -n "${work_dir:-}" ]] || {
		print_error "run requires --dir"
		return 1
	}
	[[ -n "${title:-}" ]] || {
		print_error "run requires --title"
		return 1
	}
	if [[ -z "${prompt:-}" && -n "${prompt_file:-}" ]]; then
		[[ -f "${prompt_file:-}" ]] || {
			print_error "Prompt file not found: ${prompt_file:-}"
			return 1
		}
		prompt=$(<"${prompt_file:-}")
	fi
	[[ -n "${prompt:-}" ]] || {
		print_error "run requires --prompt or --prompt-file"
		return 1
	}
	_validate_run_agent_is_primary || return 1
	return 0
}

# _ensure_valid_launch_cwd: recover from callers whose inherited cwd was deleted.
#
# OpenCode validates the process cwd before it processes --dir. When the pulse
# starts a worker from a worktree that cleanup removed, OpenCode exits with
# "The current working directory was deleted" before reading the launch prompt.
# Move the helper itself into the worker worktree early so canary, sandbox, and
# runtime startup all inherit a valid cwd.
_ensure_valid_launch_cwd() {
	local work_dir_value="$1"
	local fallback_dir="${HOME:-/tmp}"

	if pwd -P >/dev/null 2>&1; then
		return 0
	fi

	if [[ -n "$work_dir_value" && -d "$work_dir_value" ]]; then
		if cd "$work_dir_value" 2>/dev/null; then
			local display_work_dir="$work_dir_value"
			if _headless_private_workload_enabled; then
				display_work_dir="[private]"
			fi
			print_warning "Recovered deleted launch cwd by switching to worker directory: $display_work_dir"
			return 0
		fi
	fi

	if [[ -d "$fallback_dir" ]] && cd "$fallback_dir" 2>/dev/null; then
		print_warning "Recovered deleted launch cwd by switching to fallback directory: $fallback_dir"
		return 0
	fi

	print_error "[fatal] launch cwd is deleted and no valid fallback directory is available"
	return 1
}

# _run_requires_issue_env_contract: detect issue-scoped implementation workers
# from independent caller-owned signals. Triage correlation deliberately uses
# issue-shaped titles/session keys without carrying worker lifecycle authority.
# A caller-declared standalone prompt (GH#34250) skips only the prose signal;
# session-key and title signals stay strict.
_run_requires_issue_env_contract() {
	local role_value="$1"
	local session_key_value="$2"
	local title_value="$3"
	local prompt_value="$4"
	local standalone_prompt_value="${5:-0}"

	[[ "$role_value" == "worker" ]] || return 1
	if [[ "$session_key_value" =~ ^issue-[0-9]+$ ]]; then
		return 0
	fi
	if [[ "$title_value" =~ ^Issue[[:space:]]+#[0-9]+ ]]; then
		return 0
	fi
	if [[ "$title_value" =~ Issue[[:space:]]+#[0-9]+ ]]; then
		return 0
	fi
	if [[ "$standalone_prompt_value" != "1" && "$prompt_value" =~ [Ii]ssue[[:space:]]*#?[0-9]+ ]]; then
		return 0
	fi

	return 1
}

# _validate_issue_worker_env_contract: fail before canary/model launch when an
# issue worker lacks the dispatcher-precreated worktree contract.
_validate_issue_worker_env_contract() {
	local role_value="$1"
	local session_key_value="$2"
	local work_dir_value="$3"
	local title_value="$4"
	local prompt_value="$5"
	local standalone_prompt_value="${6:-0}"
	local session_issue_number=""

	if ! _run_requires_issue_env_contract "$role_value" "$session_key_value" "$title_value" "$prompt_value" "$standalone_prompt_value"; then
		return 0
	fi

	if [[ -z "${WORKER_ISSUE_NUMBER:-}" ]]; then
		print_error "[fatal] WORKER_ISSUE_NUMBER unset — issue worker env contract missing; aborting before model launch"
		return 1
	fi
	if [[ ! "${WORKER_ISSUE_NUMBER:-}" =~ ^[1-9][0-9]*$ ]]; then
		print_error "[fatal] WORKER_ISSUE_NUMBER invalid — expected a positive integer; aborting before model launch"
		return 1
	fi
	if [[ "$session_key_value" =~ ^issue-([0-9]+)$ ]]; then
		session_issue_number="${BASH_REMATCH[1]}"
	elif [[ "$session_key_value" =~ ^triage-review-([0-9]+)$ ]]; then
		session_issue_number="${BASH_REMATCH[1]}"
	fi
	if [[ -n "$session_issue_number" && "$WORKER_ISSUE_NUMBER" != "$session_issue_number" ]]; then
		print_error "[fatal] WORKER_ISSUE_NUMBER does not match session issue identity; aborting before model launch"
		return 1
	fi
	if [[ -z "${WORKER_REPO_SLUG:-}" ]]; then
		print_error "[fatal] WORKER_REPO_SLUG unset — issue worker env contract missing; aborting before model launch"
		return 1
	fi
	if [[ -z "${WORKER_WORKTREE_PATH:-}" ]]; then
		print_error "[fatal] WORKER_WORKTREE_PATH unset — issue worker env contract missing; aborting before model launch"
		return 1
	fi
	if [[ ! -d "${WORKER_WORKTREE_PATH:-}" ]]; then
		print_error "[fatal] WORKER_WORKTREE_PATH does not exist: ${WORKER_WORKTREE_PATH:-<unset>}"
		return 1
	fi

	local env_worktree_real=""
	local work_dir_real=""
	env_worktree_real=$(cd "$WORKER_WORKTREE_PATH" 2>/dev/null && pwd -P) || env_worktree_real=""
	work_dir_real=$(cd "$work_dir_value" 2>/dev/null && pwd -P) || work_dir_real=""
	if [[ -z "$env_worktree_real" || -z "$work_dir_real" || "$env_worktree_real" != "$work_dir_real" ]]; then
		print_error "[fatal] worker --dir does not match WORKER_WORKTREE_PATH; aborting before model launch"
		return 1
	fi

	local remote_url=""
	local actual_slug=""
	remote_url=$(git -C "$WORKER_WORKTREE_PATH" remote get-url origin 2>/dev/null) || remote_url=""
	actual_slug=$(printf '%s' "$remote_url" | sed 's|.*github\.com[:/]||;s|\.git$||') || actual_slug=""
	if [[ -z "$actual_slug" || "$actual_slug" != "$WORKER_REPO_SLUG" ]]; then
		print_error "[fatal] worker worktree repo mismatch: expected ${WORKER_REPO_SLUG}, got ${actual_slug:-<unknown>}"
		return 1
	fi

	return 0
}

# _recover_deleted_cwd_before_launch: ensure runtime launch starts from a real cwd.
# A parent shell can dispatch a worker after its current directory has been
# removed (for example after worktree cleanup). OpenCode fails before reading the
# prompt in that state, even when --dir points at a valid worker worktree.
_recover_deleted_cwd_before_launch() {
	local work_dir_value="$1"
	local reason_value="${2:-prelaunch}"
	local recovery_dir=""

	if pwd -P >/dev/null 2>&1; then
		return 0
	fi

	if [[ -n "${WORKER_WORKTREE_PATH:-}" && -d "${WORKER_WORKTREE_PATH:-}" ]]; then
		recovery_dir="$WORKER_WORKTREE_PATH"
	elif [[ -n "$work_dir_value" && -d "$work_dir_value" ]]; then
		recovery_dir="$work_dir_value"
	fi

	if [[ -z "$recovery_dir" ]]; then
		print_error "[lifecycle] deleted_cwd_recovery_failed reason=$reason_value target=none"
		return 1
	fi
	local display_recovery_dir="$recovery_dir"
	if _headless_private_workload_enabled; then
		display_recovery_dir="[private]"
	fi

	if ! cd "$recovery_dir"; then
		print_error "[lifecycle] deleted_cwd_recovery_failed reason=$reason_value target=$display_recovery_dir"
		return 1
	fi

	print_warning "[lifecycle] recovered_deleted_cwd reason=$reason_value dir=$display_recovery_dir"
	return 0
}

#######################################
# Detect OpenCode/Drizzle replaying CREATE TABLE migrations against an already
# prewarmed worker DB. This happens before the seed prompt reaches the model and
# is safe to recover by retrying once with a fresh isolated DB.
# Args: $1 = runtime exit code, $2 = output file path.
#######################################
_opencode_project_table_migration_replay_detected() {
	local exit_code="$1"
	local output_file="$2"
	local project_table_backtick="table \`project\` already exists"
	local output_text=""

	[[ "${exit_code:-}" != "0" ]] || return 1
	[[ -f "$output_file" ]] || return 1
	output_text=$(<"$output_file") || output_text=""
	case "$output_text" in
	*"$project_table_backtick"* | *"table project already exists"* | *"table 'project' already exists"* | *'table "project" already exists'*)
		return 0
		;;
	esac
	return 1
}
