#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Sandbox Exec -- Run Dispatch and Execution Hooks
# =============================================================================
# Sandbox dispatch and pre/post exec hooks. Argument parsing and validation
# remain in sandbox-exec-helper.sh; change options in that orchestrator.
# Split verbatim from sandbox-exec-helper.sh (GH#42444).
#
# Usage: source "${SCRIPT_DIR}/sandbox-exec-run.sh"
#
# Dependencies:
#   - shared-constants.sh, process-safety-lib.sh and the constants defined in
#     sandbox-exec-helper.sh (sourced by the orchestrator)
#
# Part of aidevops framework: https://aidevops.sh

# Include guard
declare -F _sandbox_run_dispatch >/dev/null && return 0

# Dispatch the sandboxed command via _sandbox_exec_with_pgkill.
# Handles optional macOS seatbelt network blocking.
# Arguments:
#   $1 - block_network (true|false)
#   $2 - timeout_secs
#   $3 - stdout_file
#   $4 - stderr_file
#   $5 - egress backend path (empty for none)
#   $6 - normalized egress policy file
#   $7 - worker ID
# Remaining args: env_args elements followed by "--" followed by cmd_args elements.
# Caller passes: "${env_args[@]}" "--" "${cmd_args[@]}"
_sandbox_run_dispatch() {
	local block_network="$1"
	local timeout_secs="$2"
	local stdout_file="$3"
	local stderr_file="$4"
	local egress_backend_path="$5"
	local egress_policy_file="$6"
	local dispatch_worker_id="$7"
	shift 7
	local dispatch_exit=0

	# Split remaining args into env_args and cmd_args at the "--" separator
	local -a d_env_args=()
	local -a d_cmd_args=()
	local past_sep=false
	local arg
	for arg in "$@"; do
		if [[ "$past_sep" == false ]] && [[ "$arg" == "--" ]]; then
			past_sep=true
		elif [[ "$past_sep" == false ]]; then
			d_env_args+=("$arg")
		else
			d_cmd_args+=("$arg")
		fi
	done

	# Original argv has already passed command/secret/egress admission. Keep
	# the observer INSIDE env clearing, egress containment and seatbelt below.
	# Do not rewrite policy input to the Python wrapper or widen passthrough.
	# Private workloads must not emit lifecycle metadata to the observer store.
	local lifecycle_entry="${SCRIPT_DIR}/../worker-lifecycle/worker-launch.py"
	# shellcheck source=worker-lifecycle-state.sh
	source "${SCRIPT_DIR}/worker-lifecycle-state.sh"
	local lifecycle_status=0
	worker_lifecycle_prepare_launch "${AIDEVOPS_LIFECYCLE_WORKTREE:-}" "$lifecycle_entry" "${AIDEVOPS_PRIVATE_WORKLOAD:-0}" || lifecycle_status=$?
	if [[ "$lifecycle_status" -ne 0 ]]; then
		return "$lifecycle_status"
	fi
	d_cmd_args=(${WORKER_LIFECYCLE_PREFIX[@]+"${WORKER_LIFECYCLE_PREFIX[@]}"} "${d_cmd_args[@]}")

	# Marker for nested runs; trusted only after _sandbox_outer_blocks_network probes it.
	if [[ "$block_network" == true ]] && [[ "${#d_env_args[@]}" -gt 0 ]]; then
		d_env_args+=("AIDEVOPS_SANDBOX_NET_BLOCKED=1")
	fi

	local -a d_exec_args=()
	if [[ -n "$egress_backend_path" ]]; then
		d_exec_args=("$egress_backend_path" run --policy "$egress_policy_file" --worker-id "$dispatch_worker_id" -- "${d_env_args[@]}" "${d_cmd_args[@]}")
	else
		d_exec_args=("${d_env_args[@]}" "${d_cmd_args[@]}")
	fi

	if command -v sandbox-exec &>/dev/null; then
		# macOS seatbelt (GH#41037): every dispatch gets signal containment;
		# network denial is added only for --block-network. Verified profile
		# syntax on macOS 26: (deny signal)(allow signal (target same-sandbox)).
		if ! _sandbox_dispatch_uses_seatbelt; then
			# Seatbelt cannot nest (sandbox_apply: Operation not permitted).
			# Reuse outer containment; network blocking must be proven, never assumed.
			if [[ "$block_network" == true ]] && ! _sandbox_outer_blocks_network; then
				log_sandbox "$SANDBOX_ERROR_LEVEL" "Network blocking requested inside a sandbox that does not verifiably deny network"
				return 126
			fi
			_sandbox_exec_with_pgkill "$timeout_secs" "$stdout_file" "$stderr_file" \
				"${d_exec_args[@]}" || dispatch_exit=$?
			return "$dispatch_exit"
		fi
		# GH#41059: Seatbelt refuses to exec setuid binaries, and /bin/ps is
		# setuid root. The OpenCode plugin proves its runtime owner with
		# `ps -o lstart=`; without it every worker tool call fails with
		# runtime-owner-unresolved. ps only reads the process table and cannot
		# deliver signals, so running it outside the sandbox keeps containment.
		local seatbelt_profile="(version 1)(allow default)(deny signal)(allow signal (target same-sandbox))(allow process-exec (literal \"/bin/ps\") (with no-sandbox))"
		if [[ "$block_network" == true ]]; then
			seatbelt_profile="${seatbelt_profile}(deny network*)"
		fi
		_sandbox_exec_with_pgkill "$timeout_secs" "$stdout_file" "$stderr_file" \
			sandbox-exec -p "$seatbelt_profile" \
			"${d_exec_args[@]}" || dispatch_exit=$?
	else
		if [[ "$block_network" == true ]]; then
			log_sandbox "$SANDBOX_ERROR_LEVEL" "Network blocking requested but no enforcing deny-all backend is available"
			return 126
		fi
		_sandbox_exec_with_pgkill "$timeout_secs" "$stdout_file" "$stderr_file" \
			"${d_exec_args[@]}" || dispatch_exit=$?
	fi

	return "$dispatch_exit"
}

# Handle post-execution steps: timeout warning, output emission, audit log, cleanup.
# Arguments:
#   $1 - exit_code
#   $2 - timeout_secs
#   $3 - stdout_file
#   $4 - stderr_file
#   $5 - command_tainted (true|false)
#   $6 - cmd_str
#   $7 - duration (seconds)
#   $8 - block_network (true|false)
#   $9 - extra_passthrough
#   $10 - egress_state
#   $11 - egress_backend_id
_sandbox_run_post_exec() {
	local exit_code="$1"
	local timeout_secs="$2"
	local stdout_file="$3"
	local stderr_file="$4"
	local command_tainted="$5"
	local cmd_str="$6"
	local duration="$7"
	local block_network="$8"
	local extra_passthrough="$9"
	local egress_state_value="${10}"
	local egress_backend_value="${11}"

	# Handle timeout (exit code 124 from _sandbox_exec_with_pgkill)
	if [[ $exit_code -eq 124 ]]; then
		log_sandbox "WARN" "Command timed out after ${timeout_secs}s"
	fi

	# Output results with redaction and taint-aware handling.
	# In --stream-stdout mode, stdout was already sent to the caller in
	# real-time (not captured to file), so skip its emission here.
	if [[ "${stream_stdout:-false}" != "true" ]]; then
		_sandbox_emit_redacted_output "$stdout_file" "stdout" "$command_tainted"
	fi
	_sandbox_emit_redacted_output "$stderr_file" "stderr" "$command_tainted"

	# Audit log
	log_execution "$cmd_str" "$exit_code" "$duration" "$timeout_secs" "$block_network" "$extra_passthrough" "$egress_state_value" "$egress_backend_value"

	# Async cleanup of old temp dirs (older than 60 minutes).
	# stderr is not suppressed so permission errors or other persistent failures
	# remain visible for debugging rather than silently consuming disk space.
	find "$SANDBOX_TMP_BASE" -maxdepth 1 -type d -mmin +60 -exec rm -rf {} + &

	return 0
}

# Check the secret IO guard for a command string.
# Returns 0 (proceed) or 126 (blocked). Logs and records the blocked execution.
# Arguments:
#   $1 - secret_io_guard (true|false)
#   $2 - allow_secret_io (true|false)
#   $3 - cmd_str
#   $4 - timeout_secs
#   $5 - block_network (true|false)
#   $6 - extra_passthrough
#   $7 - audit-safe command text
_sandbox_run_check_secret_guard() {
	local secret_io_guard="$1"
	local allow_secret_io="$2"
	local cmd_str="$3"
	local timeout_secs="$4"
	local block_network="$5"
	local extra_passthrough="$6"
	local audit_cmd_str="${7:-$cmd_str}"

	if [[ "$secret_io_guard" == "true" ]] && [[ "$allow_secret_io" != "true" ]]; then
		local block_reason
		if block_reason="$(_sandbox_secret_block_reason "$cmd_str")"; then
			log_sandbox "$SANDBOX_ERROR_LEVEL" "Blocked command due to secret leak risk: ${block_reason}"
			log_sandbox "$SANDBOX_ERROR_LEVEL" "Use --allow-secret-io only for explicit user-approved local operations"
			log_execution "$audit_cmd_str" 126 0 "$timeout_secs" "$block_network" "$extra_passthrough"
			return 126
		fi
	fi
	return 0
}

# Log execution intent and detect secret-tainted output.
# Prints "true" or "false" to stdout to indicate whether the command is tainted.
# Arguments:
#   $1 - display command string
#   $2 - timeout_secs
#   $3 - block_network (true|false)
#   $4 - network_tiering (true|false)
#   $5 - heuristic-only command text
#   $6 - egress state
#   $7 - egress backend ID
_sandbox_run_pre_exec() {
	local cmd_str="$1"
	local timeout_secs="$2"
	local block_network="$3"
	local network_tiering="$4"
	local heuristic_text="$5"
	local egress_state_value="$6"
	local egress_backend_value="$7"

	log_sandbox "INFO" "Executing (timeout=${timeout_secs}s, network_blocked=${block_network}, tiering=${network_tiering}, egress=${egress_state_value}, backend=${egress_backend_value}): ${cmd_str:0:200}"

	local command_tainted=false
	if _sandbox_is_secret_tainted_command "$heuristic_text"; then
		command_tainted=true
	fi
	printf '%s' "$command_tainted"
	return 0
}
