#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Headless Runtime Attempt Helpers
# =============================================================================
# Focused setup, retry, diagnostics, and metric phases used by
# headless-runtime-helper.sh::_execute_run_attempt.
#
# Usage: source "${SCRIPT_DIR}/headless-runtime-attempt.sh"
# Part of aidevops framework: https://aidevops.sh

# Attempt phases intentionally share the orchestrator's locals and arrays.
# shellcheck disable=SC2154

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_HEADLESS_RUNTIME_ATTEMPT_LOADED:-}" ]] && return 0
_HEADLESS_RUNTIME_ATTEMPT_LOADED=1
_HEADLESS_SIGNING_TRUE="true"
_HEADLESS_RUNTIME_OPENCODE="opencode"

if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_attempt_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_attempt_lib_path" == "${BASH_SOURCE[0]}" ]] && _attempt_lib_path="."
	SCRIPT_DIR="$(cd "$_attempt_lib_path" && pwd)"
	unset _attempt_lib_path
fi
# Shared probe, process-scoped config and agent heal (GH#36491).
_attempt_module_dir="${BASH_SOURCE[0]%/*}"
[[ "$_attempt_module_dir" == "${BASH_SOURCE[0]}" ]] && _attempt_module_dir="."
# shellcheck source=./headless-signing-lib.sh
source "${_attempt_module_dir}/headless-signing-lib.sh" || return 1
unset _attempt_module_dir

# Preserve a machine-readable exit-trap reason while identifying the exact
# prelaunch helper that failed in the worker log.
_report_run_attempt_prelaunch_failure() {
	local failure_site="$1"
	local failure_status="$2"
	local failure_reason="$3"
	_WORKER_PRELAUNCH_FAILURE_REASON="$failure_reason"
	_run_failure_reason="$failure_reason"
	print_error "[lifecycle] ${failure_site} failed rc=${failure_status} session=${session_key}"
	return 0
}

# Mirror the launch decision in headless-runtime-invoke.sh and
# headless-runtime-worker.sh: the runtime runs inside the clean sandbox unless
# the helper is missing or the audited bypass is set.
_headless_worker_runs_sandboxed() {
	[[ -x "${SANDBOX_EXEC_HELPER:-}" && "${AIDEVOPS_HEADLESS_SANDBOX_DISABLED:-}" != "1" ]] || return 1
	return 0
}

# Verify that a worker can create a signed commit without prompting before any
# model tokens are spent. commit-tree -S exercises Git's effective signing config
# without moving refs or changing the worktree (GH#36515: commit-tree ignores
# commit.gpgsign, so the shared probe passes -S whenever signing is required).
#
# GH#33064: the sandbox never receives SSH_AUTH_SOCK (passing it would expose
# every key in the user's agent to the model process). Probe without the
# launcher's agent whenever the worker will be sandboxed, so an agent-only
# signer fails pre-launch instead of at the worker's first commit.
#
# GH#37336: LLM routines run with --dir set to a canonical checkout rather than
# a dispatcher-created linked worktree. The shared probe signs in a private
# bare repository there, because the canonical Git guard rejects commit-tree.
_headless_worker_signing_commit_probe() {
	local work_dir="$1"
	local drop_agent=0
	_headless_worker_runs_sandboxed && drop_agent=1
	_HEADLESS_SIGNING_PROBE_FAILURE=""
	headless_signing_commit_probe "$work_dir" "$drop_agent" && return 0
	_HEADLESS_SIGNING_PROBE_FAILURE=$(_headless_worker_signing_probe_failure_kind "$work_dir" "$drop_agent")
	return 1
}

# GH#37597: name why the prompt-free probe failed so a post-merge continuation
# failure is diagnosable from durable metrics. Read-only Git queries only.
# Args: $1 = worktree, $2 = drop_agent flag used by the probe
# Stdout: one constant token
_headless_worker_signing_probe_failure_kind() {
	local work_dir="$1"
	local drop_agent="$2"
	if [[ ! -d "$work_dir" ]]; then
		printf 'worktree_missing\n'
	elif headless_signing_is_main_worktree "$work_dir" || headless_signing_is_non_git_dir "$work_dir"; then
		printf 'isolated_sign_failed\n'
	elif ! git -C "$work_dir" rev-parse --verify --quiet 'HEAD^{tree}' >/dev/null 2>&1; then
		printf 'head_tree_unresolved\n'
	elif [[ "$drop_agent" == "1" ]]; then
		printf 'sign_failed_without_agent\n'
	else
		printf 'sign_failed\n'
	fi
	return 0
}

# Record the failing signing preflight stage (configure, prepare, heal) with
# the probe failure kind, e.g. "probe_after_heal:sign_failed".
# Args: $1 = stage token
_headless_worker_signing_failure_stage() {
	local stage="$1"
	_HEADLESS_SIGNING_FAILURE_STAGE="${stage}${_HEADLESS_SIGNING_PROBE_FAILURE:+:${_HEADLESS_SIGNING_PROBE_FAILURE}}"
	return 0
}

_append_headless_worker_git_config_env() {
	local config_key="$1"
	local config_value="$2"
	headless_signing_append_git_config_env "$config_key" "$config_value" || return 1
	return 0
}

# Keep the user's passphrase-protected interactive key as the global Git
# default. Worker processes prefer the dedicated signing-only key through
# process-scoped Git config inherited by the runtime and exit-trap Git commands.
# During migration, an existing effective signing configuration remains valid
# only when the same noninteractive signed-commit probe succeeds (GH#29902).
# The agent heal in _prepare_headless_worker_signing needs the dedicated key,
# so this migration path fails closed with setup guidance instead (GH#36515).
_configure_headless_worker_signing_env() {
	local work_dir="$1"
	_HEADLESS_SIGNING_FAILURE_STAGE="" _HEADLESS_SIGNING_PROBE_FAILURE=""
	[[ "${_AIDEVOPS_HEADLESS_SIGNING_ENV_CONFIGURED:-0}" == "1" ]] && return 0
	local signing_required=""
	signing_required=$(git -C "$work_dir" config --bool commit.gpgsign 2>/dev/null || true)
	[[ "$signing_required" == "$_HEADLESS_SIGNING_TRUE" ]] || return 0
	local signing_public_key="${AIDEVOPS_HEADLESS_SIGNING_PUBLIC_KEY:-${HOME}/.ssh/id_ed25519_signing.pub}"
	if [[ ! -r "$signing_public_key" ]]; then
		if ! _headless_worker_signing_commit_probe "$work_dir"; then
			_headless_worker_signing_failure_stage "configure_probe_no_dedicated_key"
			print_error "[lifecycle] existing commit signing cannot sign without a prompt and no dedicated headless signing key exists; run 'aidevops signing headless-setup' directly in a terminal"
			return 1
		fi
		export _AIDEVOPS_HEADLESS_SIGNING_ENV_CONFIGURED=1
		return 0
	fi
	export _AIDEVOPS_HEADLESS_SIGNING_GIT_CONFIG_START="${GIT_CONFIG_COUNT:-0}"
	_HEADLESS_SIGNING_FAILURE_STAGE="configure_git_config_env"
	_append_headless_worker_git_config_env "gpg.format" "ssh" || return 1
	_append_headless_worker_git_config_env "user.signingkey" "$signing_public_key" || return 1
	_append_headless_worker_git_config_env "commit.gpgsign" "$_HEADLESS_SIGNING_TRUE" || return 1
	_HEADLESS_SIGNING_FAILURE_STAGE=""
	export _AIDEVOPS_HEADLESS_SIGNING_ENV_CONFIGURED=1
	return 0
}

# Self-heal a stopped headless ssh-agent when its dedicated key already exists,
# then fail closed with an operator-actionable reason if signing still cannot
# run noninteractively. Signing setup/key generation remains terminal-only.
_prepare_headless_worker_signing() {
	local work_dir="$1"
	local signing_required=""
	_HEADLESS_SIGNING_FAILURE_STAGE="" _HEADLESS_SIGNING_PROBE_FAILURE=""

	signing_required=$(git -C "$work_dir" config --bool commit.gpgsign 2>/dev/null || true)
	[[ "$signing_required" == "$_HEADLESS_SIGNING_TRUE" ]] || return 0
	if [[ "${_AIDEVOPS_HEADLESS_SIGNING_ENV_CONFIGURED:-0}" != "1" ]]; then
		_headless_worker_signing_failure_stage "prepare_env_unconfigured"
		print_error "[lifecycle] dedicated headless signing configuration is unavailable; run 'aidevops signing headless-setup' directly in a terminal"
		return 1
	fi
	_headless_worker_signing_commit_probe "$work_dir" && return 0

	if headless_signing_heal_agent; then
		_headless_worker_signing_commit_probe "$work_dir" && return 0
		_headless_worker_signing_failure_stage "probe_after_heal"
	else
		_headless_worker_signing_failure_stage "heal_unavailable"
	fi

	print_error "[lifecycle] headless commit signing is unavailable stage=${_HEADLESS_SIGNING_FAILURE_STAGE}; run 'aidevops signing headless-setup' directly in a terminal, then 'aidevops signing agent-start'"
	return 1
}

# GH#38982 defence in depth: return 0 only when the head recorded with the
# persisted issue session is the exact head of a merged PR on its branch.
# Squash merges leave no ancestry, so ask GitHub for exact-head PR state. A
# head with no PR (interrupted before the first commit), an open PR, or any
# unknown/API failure keeps the existing resume behaviour.
_persisted_session_head_merged() {
	local provider="$1"
	local session_key="$2"
	local repo_slug="${DISPATCH_REPO_SLUG:-${WORKER_REPO_SLUG:-}}"
	local issue_number="" recorded="" head_sha="" head_branch="" handoff=""
	[[ "$session_key" =~ ^issue-([1-9][0-9]*)$ && "$repo_slug" == */* ]] || return 1
	issue_number="${BASH_REMATCH[1]}"
	declare -F _pr_handoff_state_for_branch_or_issue >/dev/null 2>&1 || return 1
	recorded=$(get_session_head "$provider" "$session_key") || return 1
	head_sha="${recorded%%$'\t'*}"
	head_branch="${recorded#*$'\t'}"
	[[ "$head_sha" =~ ^[0-9a-f]{40}$ && -n "$head_branch" && "$head_branch" != "$recorded" ]] || return 1
	handoff=$(_pr_handoff_state_for_branch_or_issue "$head_branch" "$issue_number" \
		"$repo_slug" head-only "$head_sha" 0) || return 1
	[[ "$handoff" =~ ^merged\|[1-9][0-9]*$ ]] || return 1
	return 0
}

# GH#42455: an OpenCode V2 standalone run resolves `--session` only from its
# isolated store, which is seeded from the shared V2 DB. Print why a persisted
# session cannot be resumed there and return 0; return 1 (no output) when the
# session is resumable or the profile is not V2. An unknown store state counts
# as unresumable, because a failed V2 resume exits 1 before any model call.
_v2_persisted_session_unresumable_reason() {
	local session_id="$1"
	local shared_db=""
	local session_status=0
	[[ -n "$session_id" ]] || return 1
	declare -F _headless_opencode_profile_is_v2 >/dev/null 2>&1 || return 1
	_headless_opencode_profile_is_v2 || return 1
	if ! declare -F _headless_shared_opencode_db >/dev/null 2>&1 ||
		! declare -F _ensure_shared_session_active >/dev/null 2>&1 ||
		! command -v sqlite3 >/dev/null 2>&1; then
		printf '%s' "v2_store_uncheckable"
		return 0
	fi
	shared_db=$(_headless_shared_opencode_db) || shared_db=""
	# A missing or 0-byte shared DB cannot hold the session (GH#42433).
	if [[ -z "$shared_db" || ! -s "$shared_db" ]]; then
		printf '%s' "v2_store_absent"
		return 0
	fi
	_ensure_shared_session_active "$shared_db" "$session_id" >/dev/null 2>&1 || session_status=$?
	if [[ "$session_status" -ne 0 ]]; then
		# Status 1 means absent after the archive restore; confirm with a direct read-only query.
		if [[ "$session_status" -eq 1 ]] && _v2_session_confirmed_absent "$shared_db" "$session_id"; then
			printf '%s' "v2_session_not_in_store"
		else
			printf '%s' "v2_store_uncheckable"
		fi
		return 0
	fi
	return 1
}

# Succeed only when a successful SQLite query confirms the session row is absent.
_v2_session_confirmed_absent() {
	local shared_db="$1"
	local session_id="${2//\'/\'\'}"
	local count="" table=""
	# Read-only open avoids creating WAL/SHM files beside the shared DB (GH#42433).
	for table in session_v2 session; do
		count=$(sqlite3 -readonly -cmd ".timeout ${AIDEVOPS_SQLITE_TIMEOUT_MS:-5000}" "$shared_db" \
			"SELECT COUNT(*) FROM ${table} WHERE id = '${session_id}';" 2>/dev/null) || continue
		[[ "$count" == "0" ]] && return 0
		return 1
	done
	return 1
}

# GH#42455: succeed when a V2 run that resumed a persisted session exited 1
# with no model activity and no other recorded cause (prelaunch guard, fast
# rate limit, watchdog kill or permission event). Uses caller-scoped attempt
# state from _execute_run_attempt.
_v2_resumed_session_failed_without_activity() {
	[[ "${exit_code:-}" == "1" && -n "${persisted_session:-}" ]] || return 1
	declare -F _headless_opencode_profile_is_v2 >/dev/null 2>&1 || return 1
	_headless_opencode_profile_is_v2 || return 1
	[[ "${_run_watchdog_hard_killed:-0}" == "0" ]] || return 1
	[[ -z "${_rl_fast_sentinel:-}" || ! -f "$_rl_fast_sentinel" ]] || return 1
	[[ -z "${exit_code_file:-}" || ! -f "${exit_code_file}.prelaunch_guard" ]] || return 1
	[[ -z "${permission_request_file:-}" || ! -f "$permission_request_file" ]] || return 1
	declare -F output_has_activity >/dev/null 2>&1 || return 1
	[[ "$(output_has_activity "$output_file" 2>/dev/null || printf '%s' "1")" == "0" ]] || return 1
	declare -F classify_failure_reason >/dev/null 2>&1 || return 1
	# Preserve identified provider/runtime errors for the normal result handler.
	# Isolate classifier globals so this eligibility probe cannot alter feedback.
	if ! (
		classify_failure_reason "$output_file" "$exit_code" >/dev/null || exit 1
		[[ "${_failure_classification_source:-}" == "default_local" ]]
	); then
		return 1
	fi
	return 0
}

# Assemble the runtime-specific command tokens for _prepare_run_attempt_command.
_build_attempt_runtime_command() {
	case "$runtime" in
	claude)
		if ! type -P claude >/dev/null 2>&1; then
			_report_run_attempt_prelaunch_failure \
				"_prepare_run_attempt_command.resolve_claude_cli" 1 \
				"worker_runtime_cli_missing"
			return 1
		fi
		while IFS= read -r -d '' arg; do cmd+=("$arg"); done < <(
			_build_claude_cmd "$selected_model" "$work_dir" "$prompt_arg" "$title" \
				"$agent_name" "${extra_args[@]+"${extra_args[@]}"}"
		)
		;;
	agy | antigravity)
		_prepare_agy_attempt_command || return $?
		;;
	opencode | *)
		local resume_skip_reason=""
		if [[ -n "$persisted_session" ]] &&
			resume_skip_reason=$(_v2_persisted_session_unresumable_reason "$persisted_session"); then
			# GH#42455: start fresh instead of exiting 1 on an unresumable V2 session.
			print_info "[lifecycle] session_resume_skipped session=${session_key} reason=${resume_skip_reason}"
			clear_session_id "$provider" "$session_key"
			persisted_session=""
		fi
		while IFS= read -r -d '' arg; do cmd+=("$arg"); done < <(
			_build_run_cmd "$selected_model" "$work_dir" "$prompt_arg" "$title" \
				"$variant_override" "$agent_name" "$persisted_session" "${extra_args[@]+"${extra_args[@]}"}"
		)
		;;
	esac
	return 0
}

# Resolve prompt transport, provider/session state, and the runtime command.
_prepare_run_attempt_command() {
	local prepare_status=0
	_recover_deleted_cwd_before_launch "$work_dir" "execute_run_attempt" || prepare_status=$?
	if [[ "$prepare_status" -ne 0 ]]; then
		_report_run_attempt_prelaunch_failure \
			"_prepare_run_attempt_command.recover_deleted_cwd" "$prepare_status" \
			"worker_cwd_recovery_failed"
		return "$prepare_status"
	fi
	runtime="${headless_runtime:-opencode}"
	if [[ "$role" == "$HEADLESS_ROLE_MODEL_REPLAY" ]]; then
		_MODEL_REPLAY_OBSERVED_MODEL=""
		_MODEL_REPLAY_OBSERVED_VARIANT=""
		_MODEL_REPLAY_REQUEST_COUNT=""
		_MODEL_REPLAY_USAGE_COUNT=""
		_MODEL_REPLAY_TOKENS_TOTAL=""
		_MODEL_REPLAY_COST_COUNT=""
		_MODEL_REPLAY_COST_USD=""
	fi
	if [[ "$role" == "$HEADLESS_ROLE_TRIAGE" || "$role" == "$HEADLESS_ROLE_MODEL_REPLAY" ]] &&
		[[ "$runtime" != "$_HEADLESS_RUNTIME_OPENCODE" ]] && ! _headless_private_workload_enabled; then
		_report_run_attempt_prelaunch_failure \
			"_prepare_run_attempt_command.validate_runtime" 126 \
			"worker_runtime_unsupported"
		return 126
	fi
	if [[ "$role" == "$HEADLESS_ROLE_TRIAGE" || "$role" == "$HEADLESS_ROLE_MODEL_REPLAY" ]] &&
		! _headless_private_workload_enabled; then
		force_file_transport=1
	fi
	if ! _prepare_runtime_prompt_transport "$runtime" "$prompt" "$force_file_transport"; then
		_report_run_attempt_prelaunch_failure \
			"_prepare_run_attempt_command.prepare_prompt_transport" 126 \
			"worker_prompt_transport_failed"
		return 126
	fi
	prompt_arg="$_HEADLESS_RUN_PROMPT_ARG"
	prompt_file_arg="$_HEADLESS_RUN_PROMPT_FILE"
	claude_stdin_file="$_HEADLESS_CLAUDE_STDIN_FILE"
	[[ -z "$prompt_file_arg" ]] || extra_args+=(--file "$prompt_file_arg")
	_HEADLESS_CLAUDE_STDIN_FILE="$claude_stdin_file"
	provider=$(extract_provider "$selected_model")
	metric_work_dir="$work_dir"
	if _headless_run_is_ephemeral "$role"; then
		metric_work_dir=""
		if [[ "$role" != "$HEADLESS_ROLE_MODEL_REPLAY" ]]; then
			clear_session_id "$provider" "$session_key"
		fi
	elif [[ "$role" == "pulse" ]]; then
		clear_session_id "$provider" "$session_key"
	elif _headless_session_key_is_fresh_per_run "$session_key"; then
		# GH#39726: every routine run starts fresh; drop any legacy row.
		clear_session_id "$provider" "$session_key"
	else
		persisted_session=$(get_session_id "$provider" "$session_key")
		local continuation_branch="${AIDEVOPS_PARTIAL_CONTINUATION_BRANCH:-}" recorded_head=""
		if [[ -n "$persisted_session" && -n "$continuation_branch" ]]; then
			recorded_head=$(get_session_head "$provider" "$session_key") || recorded_head=""
			if [[ "${recorded_head#*$'\t'}" != "$continuation_branch" ]]; then
				print_info "[lifecycle] persisted_session_skipped session=${session_key} reason=merged_partial_continuation branch=${continuation_branch}"
				clear_session_id "$provider" "$session_key"
				persisted_session=""
			fi
		fi
		if [[ -n "$persisted_session" ]] && _persisted_session_head_merged "$provider" "$session_key"; then
			print_info "[lifecycle] persisted_session_skipped session=${session_key} reason=prior_head_merged"
			clear_session_id "$provider" "$session_key"
			persisted_session=""
		fi
	fi
	_build_attempt_runtime_command || return $?
	return 0
}

# Create and register all per-attempt files before arming the runtime boundary.
_create_run_attempt_files() {
	local file_status=0
	start_ms=$(python3 -c 'import time; print(int(time.time() * 1000))' 2>/dev/null || printf '%s' "0")
	output_file=$(_create_headless_runtime_temp_file) || file_status=$?
	if [[ "$file_status" -ne 0 ]]; then
		_report_run_attempt_prelaunch_failure \
			"_create_run_attempt_files.create_output_file" "$file_status" \
			"worker_output_temp_file_creation_failed"
		return "$file_status"
	fi
	file_status=0
	_register_headless_runtime_output_temp_path "$role" "$output_file" || file_status=$?
	if [[ "$file_status" -ne 0 ]]; then
		rm -f "$output_file" 2>/dev/null || true
		_report_run_attempt_prelaunch_failure \
			"_create_run_attempt_files.register_output_file" "$file_status" \
			"worker_output_temp_registration_failed"
		return "$file_status"
	fi
	file_status=0
	permission_request_file=$(_create_headless_runtime_temp_file) || file_status=$?
	if [[ "$file_status" -ne 0 ]]; then
		rm -f "$output_file"
		_report_run_attempt_prelaunch_failure \
			"_create_run_attempt_files.create_permission_request_file" "$file_status" \
			"worker_permission_temp_file_creation_failed"
		return "$file_status"
	fi
	_register_headless_runtime_temp_path "$permission_request_file"
	rm -f "$permission_request_file" 2>/dev/null || true
	export AIDEVOPS_PERMISSION_REQUEST_FILE="$permission_request_file"
	_run_permission_request_file="$permission_request_file"
	file_status=0
	exit_code_file=$(_create_headless_runtime_temp_file) || file_status=$?
	if [[ "$file_status" -ne 0 ]]; then
		rm -f "$output_file" "$permission_request_file"
		_report_run_attempt_prelaunch_failure \
			"_create_run_attempt_files.create_exit_code_file" "$file_status" \
			"worker_exit_code_temp_file_creation_failed"
		return "$file_status"
	fi
	_register_headless_runtime_temp_path "$exit_code_file"
	file_status=0
	resource_stop_file=$(_create_headless_runtime_temp_file) || file_status=$?
	if [[ "$file_status" -ne 0 ]]; then
		rm -f "$output_file" "$exit_code_file"
		_report_run_attempt_prelaunch_failure \
			"_create_run_attempt_files.create_resource_stop_file" "$file_status" \
			"worker_resource_stop_temp_file_creation_failed"
		return "$file_status"
	fi
	_register_headless_runtime_temp_path "$resource_stop_file"
	file_status=0
	resource_result_file=$(_create_headless_runtime_temp_file) || file_status=$?
	if [[ "$file_status" -ne 0 ]]; then
		rm -f "$output_file" "$exit_code_file" "$resource_stop_file"
		_report_run_attempt_prelaunch_failure \
			"_create_run_attempt_files.create_resource_result_file" "$file_status" \
			"worker_resource_result_temp_file_creation_failed"
		return "$file_status"
	fi
	_register_headless_runtime_temp_path "$resource_result_file"
	rm -f "$resource_stop_file" "$resource_result_file" 2>/dev/null || true
	exit_code=0
	return 0
}

# Publish invocation globals and run the fix-the-fixer preflight.
_configure_run_attempt_context() {
	_invoke_session_key="$session_key"
	_invoke_provider="$provider"
	_invoke_role="$role"
	_invoke_persisted_session="$persisted_session"
	_WORKER_PERSISTED_SESSION_ID="$persisted_session"
	_invoke_work_dir="$work_dir"
	export WORKER_SESSION_KEY="$session_key"
	_t3077_setup_fix_the_fixer_observability "${WORKER_ISSUE_NUMBER:-}" "${DISPATCH_REPO_SLUG:-}" || true
	if ! _t3077_write_preflight_sentinel; then
		_report_run_attempt_prelaunch_failure \
			"_configure_run_attempt_context.write_preflight_sentinel" 11 \
			"worker_preflight_sentinel_write_failed"
		printf '11' >"$exit_code_file" 2>/dev/null || true
		exit_code=11
		return 11
	fi
	if [[ "$role" == "worker" ]]; then
		_WORKER_SIGNING_FAILURE_DETAIL=""
		if ! _configure_headless_worker_signing_env "$work_dir"; then
			# GH#37597: keep the failing stage for the durable exit metric.
			_WORKER_SIGNING_FAILURE_DETAIL="worker_signing_${_HEADLESS_SIGNING_FAILURE_STAGE:-configure_unknown}"
			_report_run_attempt_prelaunch_failure \
				"_configure_run_attempt_context.configure_headless_signing" 87 \
				"worker_signing_unavailable"
			print_error "[lifecycle] worker_signing_failure_detail=${_WORKER_SIGNING_FAILURE_DETAIL} session=${session_key}"
			printf '87' >"$exit_code_file" 2>/dev/null || true
			exit_code=87
			return 87
		fi
		if ! _prepare_headless_worker_signing "$work_dir"; then
			_WORKER_SIGNING_FAILURE_DETAIL="worker_signing_${_HEADLESS_SIGNING_FAILURE_STAGE:-prepare_unknown}"
			_report_run_attempt_prelaunch_failure \
				"_configure_run_attempt_context.prepare_headless_signing" 87 \
				"worker_signing_unavailable"
			print_error "[lifecycle] worker_signing_failure_detail=${_WORKER_SIGNING_FAILURE_DETAIL} session=${session_key}"
			printf '87' >"$exit_code_file" 2>/dev/null || true
			exit_code=87
			return 87
		fi
	fi
	return 0
}

# Start resource and verbose-lifecycle observers after ownership is verified.
_start_run_attempt_observers() {
	if [[ -x "$RESOURCE_METRICS_HELPER" ]]; then
		"$RESOURCE_METRICS_HELPER" sample \
			--pid "$$" --role "$role" --session-key "$session_key" \
			--repo "${DISPATCH_REPO_SLUG:-}" --issue "${WORKER_ISSUE_NUMBER:-}" \
			--result-file "$resource_result_file" --out "$RESOURCE_METRICS_FILE" \
			--stop-file "$resource_stop_file" \
			--interval "${AIDEVOPS_RESOURCE_SAMPLE_INTERVAL_SECONDS:-30}" >/dev/null 2>&1 &
		resource_sampler_pid="$!"
	fi
	_t3077_watcher_pid=$(_start_verbose_lifecycle_watcher "$output_file" "$$" 2>/dev/null) || true
	if [[ -n "$_t3077_watcher_pid" ]]; then
		print_info "[lifecycle] verbose_watcher_started pid=${_t3077_watcher_pid} worker=$$ log=${output_file}"
	fi
	return 0
}

# Read and normalize the first runtime process result.
_complete_run_attempt_invocation() {
	_cleanup_verbose_lifecycle_watcher "$$" 2>/dev/null || true
	print_info "[lifecycle] invoke_returned session=$session_key pid=$$ exit_code_file_exists=$(test -f "$exit_code_file" && echo yes || echo no)"
	exit_code=$(cat "$exit_code_file" 2>/dev/null) || exit_code=1
	print_info "[lifecycle] exit_code_read session=$session_key exit_code=$exit_code"
	_normalized_exit_info=$(_normalize_worker_exit_code_and_kill_reason "$exit_code_file" "$exit_code")
	IFS=$'\t' read -r exit_code _metric_kill_reason <<<"$_normalized_exit_info"
	_run_watchdog_hard_killed=0
	_stall_killed_marker="${exit_code_file}.watchdog_stall_killed"
	if [[ -f "$_stall_killed_marker" ]]; then
		_run_watchdog_hard_killed=1
		rm -f "$_stall_killed_marker"
	fi
	_rl_fast_sentinel="${exit_code_file}.rate_limit_fast"
	rm -f "$exit_code_file"
	return 0
}

# Retry a corrupt prewarmed OpenCode database once with fresh scratch state.
_retry_run_attempt_fresh_database() {
	if [[ "$runtime" != "$_HEADLESS_RUNTIME_OPENCODE" ]] || ! _opencode_project_table_migration_replay_detected "$exit_code" "$output_file"; then
		return 0
	fi
	print_warning "OpenCode worker DB migration replay detected for ${session_key}; retrying once with fresh isolated DB (GH#25541)"
	unset AIDEVOPS_WORKER_PREWARM_DIR
	rm -f "$output_file" 2>/dev/null || true
	output_file=$(_create_headless_runtime_temp_file) || return 1
	_register_headless_runtime_output_temp_path "$role" "$output_file" || return 1
	exit_code_file=$(_create_headless_runtime_temp_file) || {
		rm -f "$output_file"
		return 1
	}
	_register_headless_runtime_temp_path "$exit_code_file"
	exit_code=0
	_begin_worker_runtime_run
	_invoke_opencode "$output_file" "$exit_code_file" "${cmd[@]}"
	if ! read -r exit_code <"$exit_code_file" 2>/dev/null; then exit_code=1; fi
	_normalized_exit_info=$(_normalize_worker_exit_code_and_kill_reason "$exit_code_file" "$exit_code")
	IFS=$'\t' read -r exit_code _metric_kill_reason <<<"$_normalized_exit_info"
	local retry_stall_marker="${exit_code_file}.watchdog_stall_killed"
	if [[ -f "$retry_stall_marker" ]]; then
		_run_watchdog_hard_killed=1
		rm -f "$retry_stall_marker"
	fi
	_rl_fast_sentinel="${exit_code_file}.rate_limit_fast"
	rm -f "$exit_code_file"
	return 0
}

# Retry once without a stale persisted OpenCode session ID. Clearing
# persisted_session below bounds this to one fresh retry per attempt.
_retry_run_attempt_without_stale_session() {
	[[ "$exit_code" != "0" && "$runtime" == "$_HEADLESS_RUNTIME_OPENCODE" && -n "$persisted_session" ]] || return 0
	local output_text=""
	output_text=$(cat "$output_file" 2>/dev/null || true)
	if [[ "$output_text" == *"Session not found"* ]]; then
		print_warning "Stale session ID detected for ${session_key} — clearing and retrying without --session (GH#16978)"
	elif _v2_resumed_session_failed_without_activity; then
		# GH#42455: V2 standalone can exit 1 on resume without naming the
		# cause. Classify it, drop the session and retry fresh in this attempt
		# rather than releasing the issue for redispatch into the same session.
		print_warning "[lifecycle] session_resume_failed session=${session_key} exit_code=${exit_code} activity=false profile=v2 action=clear_and_retry_fresh"
	else
		return 0
	fi
	clear_session_id "$provider" "$session_key"
	persisted_session=""
	_invoke_persisted_session=""
	_WORKER_PERSISTED_SESSION_ID=""
	rm -f "$output_file"
	output_file=$(_create_headless_runtime_temp_file) || return 1
	_register_headless_runtime_output_temp_path "$role" "$output_file" || return 1
	exit_code_file=$(_create_headless_runtime_temp_file) || {
		rm -f "$output_file"
		return 1
	}
	_register_headless_runtime_temp_path "$exit_code_file"
	_rl_fast_sentinel="${exit_code_file}.rate_limit_fast"
	exit_code=0
	cmd=()
	while IFS= read -r -d '' arg; do cmd+=("$arg"); done < <(
		_build_run_cmd "$selected_model" "$work_dir" "$prompt_arg" "$title" \
			"$variant_override" "$agent_name" "$persisted_session" "${extra_args[@]+"${extra_args[@]}"}"
	)
	_begin_worker_runtime_run
	_invoke_opencode "$output_file" "$exit_code_file" "${cmd[@]}"
	exit_code=$(cat "$exit_code_file" 2>/dev/null) || exit_code=1
	_normalized_exit_info=$(_normalize_worker_exit_code_and_kill_reason "$exit_code_file" "$exit_code")
	IFS=$'\t' read -r exit_code _metric_kill_reason <<<"$_normalized_exit_info"
	local retry_stall_marker="${exit_code_file}.watchdog_stall_killed"
	if [[ -f "$retry_stall_marker" ]]; then
		_run_watchdog_hard_killed=1
		rm -f "$retry_stall_marker"
	fi
	_run_watchdog_survivors=""
	local survivors_marker="${exit_code_file}.watchdog_survivors"
	if [[ -f "$survivors_marker" ]]; then
		_run_watchdog_survivors=$(tr '\n' ' ' <"$survivors_marker" 2>/dev/null | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//') || _run_watchdog_survivors=""
		rm -f "$survivors_marker"
	fi
	_rl_fast_sentinel="${exit_code_file}.rate_limit_fast"
	rm -f "$exit_code_file"
	return 0
}

# Record the fast rate-limit sentinel as a terminal attempt metric.
_finish_run_attempt_rate_limit_fast() {
	local metric_output_file="" metric_session_id=""
	if [[ -f "$output_file" ]] && ! _headless_run_is_ephemeral "$role"; then
		metric_session_id=$(extract_session_id_from_output "$output_file" 2>/dev/null || true)
		metric_output_file=$(_metric_failure_excerpt_path "$output_file" "$session_key")
	fi
	_run_result_label="rate_limit_fast"
	local suppress_backoff_details=0
	_headless_run_is_ephemeral "$role" && suppress_backoff_details=1
	local quota_reason="quota_exceeded"
	local fast_backoff_reason="rate_limit" fast_provider_type="rate_limit" fast_provider_status="429"
	local fast_launch_cause="provider_rate_limited"
	if [[ -f "$output_file" ]] && declare -F _classify_trusted_provider_failure >/dev/null 2>&1; then
		local fast_classification="" fast_reason="" fast_type="" fast_status="" _fast_src="" _fast_pat=""
		fast_classification=$(_classify_trusted_provider_failure "$output_file" 2>/dev/null) || fast_classification=""
		if [[ -n "$fast_classification" ]]; then
			IFS=$'\t' read -r fast_reason fast_type fast_status _fast_src _fast_pat <<<"$fast_classification"
			if [[ "$fast_reason" == "$quota_reason" ]]; then
				fast_backoff_reason="$quota_reason"
				fast_provider_type="${fast_type:-$quota_reason}"
				fast_provider_status="${fast_status:-429}"
				fast_launch_cause="provider_quota_exceeded"
			fi
		fi
	fi
	if [[ "$role" != "$HEADLESS_ROLE_MODEL_REPLAY" ]]; then
		if [[ "$fast_backoff_reason" == "$quota_reason" ]] && declare -F attempt_pool_recovery >/dev/null 2>&1; then
			attempt_pool_recovery "$provider" "$fast_backoff_reason" "$output_file" || true
		fi
		record_provider_backoff "$provider" "$fast_backoff_reason" "$output_file" "$selected_model" "$suppress_backoff_details" || true
	fi
	_hrw_reconcile_session_permission_blockers "$session_key" "$_run_result_label"
	rm -f "$_rl_fast_sentinel" "$output_file" "$permission_request_file" 2>/dev/null || true
	_run_permission_request_file=""
	unset AIDEVOPS_PERMISSION_REQUEST_FILE
	_run_failure_reason="$_run_result_label"
	_run_provider_error_type="$fast_provider_type"
	_run_provider_status="$fast_provider_status"
	_run_runtime_error_type=""
	_run_classification_source="rate_limit_fast_monitor"
	_run_classification_pattern="rate_limit_fast_sentinel"
	local rate_limit_end_ms
	rate_limit_end_ms=$(python3 -c 'import time; print(int(time.time() * 1000))' 2>/dev/null || printf '%s' "0")
	local rate_limit_duration_ms=0
	if [[ "$rate_limit_end_ms" =~ ^[0-9]+$ && "$start_ms" =~ ^[0-9]+$ && "$rate_limit_end_ms" -ge "$start_ms" ]]; then
		rate_limit_duration_ms=$((rate_limit_end_ms - start_ms))
	fi
	print_info "[lifecycle] rate_limit_fast_exit session=$session_key model=$selected_model duration_ms=${rate_limit_duration_ms}"
	_stop_run_attempt_resource_sampler "$_run_result_label"
	append_runtime_metric "$role" "$session_key" "$selected_model" "$provider" "$_run_result_label" "0" "$_run_failure_reason" "0" "$rate_limit_duration_ms" \
		"${WORKER_ISSUE_NUMBER:-}" "${DISPATCH_REPO_SLUG:-}" "$metric_work_dir" "$metric_output_file" "$metric_session_id" \
		"${_run_provider_error_type:-}" "${_run_provider_status:-}" "${_run_runtime_error_type:-}" "${_run_classification_source:-}" "${_run_classification_pattern:-}" \
		"$fast_launch_cause" "${_metric_kill_reason}" "rotate_provider_or_wait_for_reset"
	return 80
}

_stop_run_attempt_resource_sampler() {
	local result_label="$1"
	if [[ -n "$resource_sampler_pid" ]]; then
		printf '%s\n' "$result_label" >"$resource_result_file" 2>/dev/null || true
		printf 'done\n' >"$resource_stop_file" 2>/dev/null || true
		wait "$resource_sampler_pid" 2>/dev/null || true
		rm -f "$resource_stop_file" "$resource_result_file" 2>/dev/null || true
	fi
	return 0
}

# Add process diagnostics and capture metric evidence paths before classification.
_append_run_attempt_diagnostics() {
	local diag_session_id="" diag_incomplete_msgs="0"
	if [[ -f "$output_file" ]] && ! _headless_run_is_ephemeral "$role"; then
		_metric_session_id=$(extract_session_id_from_output "$output_file" 2>/dev/null || true)
	fi
	if [[ "$exit_code" == "0" && -n "$_metric_session_id" ]]; then
		diag_session_id="$_metric_session_id"
		local diag_db=""
		if declare -F _headless_shared_opencode_db >/dev/null 2>&1; then
			diag_db=$(_headless_shared_opencode_db)
		else
			diag_db="${HOME}/.local/share/opencode/opencode.db"
		fi
		if [[ -f "$diag_db" ]]; then
			if [[ "$(sqlite3 -readonly "$diag_db" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='session_message' LIMIT 1;" 2>/dev/null || true)" == "1" ]]; then
				diag_incomplete_msgs=$(sqlite3 -readonly "$diag_db" \
					"SELECT count(*) FROM session_message WHERE session_id='${diag_session_id}' AND type='assistant' AND json_extract(data, '\$.time.completed') IS NULL" 2>/dev/null || echo "0")
			fi
			if [[ "${diag_incomplete_msgs:-0}" == "0" && "$(sqlite3 -readonly "$diag_db" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='message' LIMIT 1;" 2>/dev/null || true)" == "1" ]]; then
				diag_incomplete_msgs=$(sqlite3 -readonly "$diag_db" \
					"SELECT count(*) FROM message WHERE session_id='${diag_session_id}' AND json_extract(data, '\$.role')='assistant' AND json_extract(data, '\$.time.completed') IS NULL" 2>/dev/null || echo "0")
			fi
		fi
	fi
	local _prelaunch_guard=""
	if [[ -n "${exit_code_file:-}" && -f "${exit_code_file}.prelaunch_guard" ]]; then
		_prelaunch_guard=$(<"${exit_code_file}.prelaunch_guard") || _prelaunch_guard=""
		rm -f "${exit_code_file}.prelaunch_guard" 2>/dev/null || true
		if [[ -n "$_prelaunch_guard" && -z "${_WORKER_PRELAUNCH_FAILURE_REASON:-}" ]]; then
			_WORKER_PRELAUNCH_FAILURE_REASON="$_prelaunch_guard"
		fi
	fi
	{
		printf '\n[WORKER_EXIT_DIAGNOSTICS] exit_code=%s model=%s role=%s session_key=%s\n' "$exit_code" "$selected_model" "$role" "$session_key"
		printf '[WORKER_EXIT_DIAGNOSTICS] structured exit_code=%s kill_reason=%s session_key=%s\n' "$exit_code" "${_metric_kill_reason:-unknown}" "$session_key"
		if [[ -n "${_run_watchdog_survivors:-}" ]]; then
			printf '[WORKER_EXIT_DIAGNOSTICS] watchdog_tree_survivors=%s\n' "$_run_watchdog_survivors"
		fi
		case "$exit_code" in
		124) printf '[WORKER_EXIT_DIAGNOSTICS] cause=watchdog_kill (no LLM activity within timeout)\n' ;;
		137) printf '[WORKER_EXIT_DIAGNOSTICS] cause=SIGKILL (OOM or external kill)\n' ;;
		143) printf '[WORKER_EXIT_DIAGNOSTICS] cause=SIGTERM (graceful termination)\n' ;;
		86)
			if [[ -n "$_prelaunch_guard" ]]; then
				printf '[WORKER_EXIT_DIAGNOSTICS] cause=%s (prelaunch guard exit_code=86)\n' "$_prelaunch_guard"
			else
				printf '[WORKER_EXIT_DIAGNOSTICS] classification=pending (exit_code=%s)\n' "$exit_code"
			fi
			;;
		0) [[ "$diag_incomplete_msgs" -le 0 ]] || printf '[WORKER_EXIT_DIAGNOSTICS] cause=mid_turn_death (session %s has %s incomplete assistant messages — API likely dropped)\n' "$diag_session_id" "$diag_incomplete_msgs" ;;
		*) printf '[WORKER_EXIT_DIAGNOSTICS] classification=pending (exit_code=%s)\n' "$exit_code" ;;
		esac
	} >>"$output_file" 2>/dev/null || true
	print_info "[lifecycle] calling_handle_run_result session=$session_key exit_code=$exit_code output_size=$(wc -c <"$output_file" 2>/dev/null || echo 0)"
	if ! _headless_run_is_ephemeral "$role"; then
		_metric_excerpt_candidate=$(_metric_failure_excerpt_candidate_path "$output_file" "$session_key")
	fi
	return 0
}

# Classify the output, clean transient files, and append the terminal metric.
_finish_run_attempt_result() {
	local handle_exit=0
	if _handle_run_result "$exit_code" "$output_file" "$role" "$provider" "$session_key" "$selected_model" "$work_dir"; then
		handle_exit=0
	else
		handle_exit=$?
	fi
	if [[ "$handle_exit" -ne 84 ]]; then
		_hrw_reconcile_session_permission_blockers "$session_key" "${_run_result_label:-headless_session_exit}"
		rm -f "$permission_request_file" 2>/dev/null || true
		_run_permission_request_file=""
		unset AIDEVOPS_PERMISSION_REQUEST_FILE
	fi
	if _headless_run_is_ephemeral "$role"; then
		rm -f "$output_file" "$permission_request_file" 2>/dev/null || true
		_metric_output_file=""
		_metric_session_id=""
	fi
	print_info "[lifecycle] handle_run_result_returned session=$session_key handle_exit=$handle_exit result_label=${_run_result_label:-unknown}"
	end_ms=$(python3 -c 'import time; print(int(time.time() * 1000))' 2>/dev/null || printf '%s' "0")
	if [[ "$end_ms" =~ ^[0-9]+$ && "$start_ms" =~ ^[0-9]+$ && "$end_ms" -ge "$start_ms" ]]; then
		duration_ms=$((end_ms - start_ms))
	else
		duration_ms=0
	fi
	_run_attempt_duration_s=$((duration_ms / 1000))
	_stop_run_attempt_resource_sampler "${_run_result_label:-failed}"
	local metric_result_label="${_run_result_label:-failed}"
	if ! _headless_run_is_ephemeral "$role"; then
		# The handler removes raw output. Reconcile the preserved candidate with
		# the final classification, not a guess made from the process exit code.
		if [[ -n "$_metric_excerpt_candidate" && -f "$_metric_excerpt_candidate" ]]; then
			printf '\n[WORKER_EXIT_DIAGNOSTICS] cause=%s provider_error_type=%s provider_status=%s classification_source=%s classification_pattern=%s\n' \
				"${_run_failure_reason:-$metric_result_label}" "${_run_provider_error_type:-none}" \
				"${_run_provider_status:-none}" "${_run_classification_source:-none}" \
				"${_run_classification_pattern:-none}" >>"$_metric_excerpt_candidate" 2>/dev/null || true
		fi
		_metric_output_file=$(_metric_failure_excerpt_for_result "$metric_result_label" "$_metric_excerpt_candidate" "$session_key")
	fi
	[[ -z "$_metric_excerpt_candidate" ]] || rm -f "$_metric_excerpt_candidate"
	_run_metric_output_file="$_metric_output_file"
	_run_metric_session_id="$_metric_session_id"
	local launch_failure_cause="" next_action="" evidence_fields=""
	evidence_fields=$(_derive_worker_failure_evidence "$metric_result_label" "$exit_code" \
		"${_run_activity_detected:-0}" "${_metric_kill_reason:-}" "${_run_failure_reason:-}")
	launch_failure_cause="${evidence_fields%%$'\t'*}"
	next_action="${evidence_fields#*$'\t'}"
	if [[ "$metric_result_label" == "watchdog_stall_killed" &&
		"${_HRW_RECOVERY_CLASSIFICATION:-}" == "$_HRW_REASON_WORKER_COMPLETE" ]] &&
		_worker_post_pr_handoff_confirmed "$session_key" "$work_dir"; then
		launch_failure_cause="post_pr_pending_ci_handoff"
		next_action="monitor_open_pr"
	fi
	print_info "[lifecycle] worker_failure_evidence session=$session_key result=$metric_result_label exit_code=$exit_code kill_reason=${_metric_kill_reason:-unknown} launch_failure_cause=${launch_failure_cause:-none} next_action=${next_action:-none}"
	append_runtime_metric "$role" "$session_key" "$selected_model" "$provider" "$metric_result_label" "$handle_exit" "${_run_failure_reason:-}" "${_run_activity_detected:-0}" "$duration_ms" \
		"${WORKER_ISSUE_NUMBER:-}" "${DISPATCH_REPO_SLUG:-}" "$metric_work_dir" "$_metric_output_file" "$_metric_session_id" \
		"${_run_provider_error_type:-}" "${_run_provider_status:-}" "${_run_runtime_error_type:-}" "${_run_classification_source:-}" "${_run_classification_pattern:-}" \
		"$launch_failure_cause" "${_metric_kill_reason:-}" "$next_action"
	return "$handle_exit"
}
