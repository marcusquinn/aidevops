#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# sandbox-exec-helper.sh — Lightweight execution sandbox for tool/command isolation
# Commands: run | audit | config | help
#
# Wraps command execution with environment clearing, timeout enforcement,
# temp directory isolation, optional network restriction, and network tiering.
# Inspired by OpenFang's WASM sandbox — adapted for shell-native use.
#
# Network tiering (t1412.3): recognized direct network clients have target
# domains classified into tiers (1-5). Tier 5 and direct DNS-exfiltration
# commands are blocked before execution. Tier 4 domains are allowed but flagged.
# Arbitrary interpreter scripts/custom binaries require a lower-layer egress
# backend; command classification is not whole-process network containment.
# See network-tier-helper.sh for the full tier model.
#
# Usage:
#   sandbox-exec-helper.sh run command [args...]
#   sandbox-exec-helper.sh run --timeout 60 --no-network curl example.com
#   sandbox-exec-helper.sh run --network-tiering --worker-id w123 curl example.com
#   sandbox-exec-helper.sh run --allow-secret-io gopass show path  # explicit override
#   sandbox-exec-helper.sh run --passthrough "GITHUB_TOKEN,NPM_TOKEN" npm publish
#   sandbox-exec-helper.sh audit [--last N]
#   sandbox-exec-helper.sh config --show
#   sandbox-exec-helper.sh help
#
# Note: command and its arguments are passed as separate shell words (not a
# single quoted string). This avoids bash -c eval and correctly handles
# arguments containing spaces.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
# shellcheck source=shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"
# shellcheck source=process-safety-lib.sh
source "${SCRIPT_DIR}/process-safety-lib.sh"
set -euo pipefail

LOG_PREFIX="SANDBOX"

# =============================================================================
# Constants
# =============================================================================

readonly SANDBOX_DIR="${HOME}/.aidevops/.agent-workspace/sandbox"
readonly SANDBOX_LOG="${SANDBOX_DIR}/executions.jsonl"
readonly SANDBOX_TMP_BASE="${SANDBOX_DIR}/tmp"
readonly SANDBOX_DEFAULT_TIMEOUT=120
readonly SANDBOX_MAX_TIMEOUT=21600
readonly SANDBOX_MAX_OUTPUT_BYTES=10485760 # 10MB per stream
readonly SECRET_IO_GUARD_DEFAULT="true"
readonly SANDBOX_ERROR_LEVEL="ERROR"
readonly SANDBOX_ATTEMPT_UNKNOWN="unknown"

# Minimal environment passthrough — only what's needed for basic operation.
# __NIXOS_SET_ENVIRONMENT_DONE (GH#41900): NixOS /etc/zshenv re-sources
# set-environment when this marker is absent, and that replaces PATH, so a
# worker's `$SHELL -c` lost nvm node and ~/.local/bin that the parent PATH had.
# It is passed only when the parent set it; other platforms never do.
readonly DEFAULT_PASSTHROUGH="PATH HOME USER LANG TERM SHELL __NIXOS_SET_ENVIRONMENT_DONE"

# Runtime-neutral shell-command policy helper
readonly COMMAND_POLICY_HELPER="${AIDEVOPS_COMMAND_POLICY_HELPER:-${SCRIPT_DIR}/command-policy-helper.py}"
readonly NETWORK_TIER_HELPER="${AIDEVOPS_NETWORK_TIER_HELPER:-${SCRIPT_DIR}/network-tier-helper.sh}"

# shellcheck source=./sandbox-exec-log.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/sandbox-exec-log.sh"
# shellcheck source=./sandbox-exec-snapshot.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/sandbox-exec-snapshot.sh"
# shellcheck source=./sandbox-exec-process.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/sandbox-exec-process.sh"
# shellcheck source=./sandbox-exec-env.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/sandbox-exec-env.sh"
# shellcheck source=./sandbox-exec-run.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/sandbox-exec-run.sh"

# =============================================================================
# Helpers
# =============================================================================

# Spawn the secondary watchdog as a background process with a distinct process
# name (GH#6538). Using "( exec bash -c '...' sandbox-watchdog )" replaces the
# forked subshell's process image so ps shows "bash -c ... sandbox-watchdog"
# instead of inheriting the parent's execve() command line
# ("sandbox-exec-helper.sh run ... -- opencode run ... /full-loop ...").
#
# Without this, list_active_worker_processes() in pulse-wrapper.sh matches the
# watchdog on /full-loop + opencode and counts it as a second active worker for
# the same issue — causing duplicate dispatch, git conflicts, and inflated
# struggle ratios (GH#6538).
#
# The watchdog body is sourced from the parent script so all helper functions
# (_sandbox_get_proc_starttime, log_sandbox, etc.) are available in the child.
# BASH_SOURCE[0] is the canonical path to this script file.
#
# Arguments: same as _sandbox_spawn_watchdog ($1-$5)
# Returns: 0 always (background job; caller captures PID via $!)
_sandbox_spawn_watchdog_bg() {
	local bg_timeout="$1"
	local bg_pid="$2"
	local bg_pgid="$3"
	local bg_start_token="$4"
	local bg_marker="$5"
	local bg_script="${BASH_SOURCE[0]}"

	# exec replaces the subshell's process image. The resulting process shows
	# as "bash -c <body> sandbox-watchdog <args>" in ps — no sandbox-exec-helper.sh,
	# no opencode, no /full-loop — so worker-counting filters skip it.
	(
		exec bash --norc --noprofile -c '
			script="$1"; shift
			# shellcheck source=/dev/null
			source "$script" 2>/dev/null || true
			_sandbox_spawn_watchdog "$@"
		' sandbox-watchdog "$bg_script" "$bg_timeout" "$bg_pid" "$bg_pgid" "$bg_start_token" "$bg_marker"
	) &
	return 0
}

# Parse sandbox_run flags into caller-scoped variables (bash dynamic scoping).
# Caller must declare all target variables as local before calling this function:
#   timeout_secs, block_network, network_tiering, allow_secret_io,
#   worker_id, extra_passthrough, stream_stdout, egress_mode,
#   egress_policy_profile, home_override, cmd_args (array).
# Returns 0 on success, 1 if no command was provided after flag parsing.
_sandbox_run_parse_args() {
	while [[ $# -gt 0 ]]; do
		case $1 in
		--timeout)
			timeout_secs="$2"
			if ((timeout_secs > SANDBOX_MAX_TIMEOUT)); then
				log_sandbox "WARN" "Timeout capped at ${SANDBOX_MAX_TIMEOUT}s (requested ${timeout_secs}s)"
				timeout_secs=$SANDBOX_MAX_TIMEOUT
			fi
			shift 2
			;;
		--no-network)
			block_network=true
			shift
			;;
		--network-tiering)
			network_tiering=true
			shift
			;;
		--egress-mode)
			egress_mode="$2"
			shift 2
			;;
		--egress-policy-profile)
			egress_policy_profile="$2"
			shift 2
			;;
		--home-dir)
			home_override="$2"
			shift 2
			;;
		--allow-secret-io)
			allow_secret_io=true
			shift
			;;
		--worker-id)
			worker_id="$2"
			shift 2
			;;
		--passthrough)
			extra_passthrough="$2"
			shift 2
			;;
		--stream-stdout)
			stream_stdout=true
			shift
			;;
		--private-output)
			private_output=true
			stream_stdout=true
			shift
			;;
		--)
			shift
			cmd_args=("$@")
			return 0
			;;
		*)
			cmd_args=("$@")
			return 0
			;;
		esac
	done
	return 0
}

_sandbox_validate_private_output_mode() {
	local private_output_value="$1"
	if [[ "$private_output_value" == "true" && "${AIDEVOPS_PRIVATE_WORKLOAD:-0}" != "1" ]]; then
		log_sandbox "$SANDBOX_ERROR_LEVEL" "Private output requires an active private workload"
		return 2
	fi
	return 0
}

_sandbox_validate_run_options() {
	local private_output_value="$1"
	local egress_mode_value="$2"
	local policy_profile="$3"
	local home_override_value="$4"

	_sandbox_validate_private_output_mode "$private_output_value" || return $?
	case "$egress_mode_value" in
	off | auto | required) ;;
	*)
		log_sandbox "$SANDBOX_ERROR_LEVEL" "Invalid worker egress mode '${egress_mode_value}' (expected off, auto, or required)"
		return 2
		;;
	esac
	if [[ "$policy_profile" != "default" &&
		! "$policy_profile" =~ ^provider:[A-Za-z0-9._-]+$ ]]; then
		log_sandbox "$SANDBOX_ERROR_LEVEL" "Invalid worker egress policy profile '${policy_profile}'"
		return 2
	fi
	if [[ -n "$home_override_value" &&
		("$home_override_value" != /* || ! -d "$home_override_value" || -L "$home_override_value") ]]; then
		log_sandbox "$SANDBOX_ERROR_LEVEL" "Isolated HOME must be an existing absolute non-symlink directory"
		return 2
	fi
	return 0
}

sandbox_run() {
	local timeout_secs="$SANDBOX_DEFAULT_TIMEOUT"
	local block_network=false
	local network_tiering=true
	local allow_secret_io=false
	local worker_id="sandbox-$$"
	local extra_passthrough=""
	local egress_mode="${AIDEVOPS_WORKER_EGRESS_MODE:-auto}"
	local egress_state="command-policy-only"
	local egress_backend=""
	local egress_backend_id="none"
	local egress_policy_profile="default"
	local home_override=""
	local secret_io_guard="${AIDEVOPS_BLOCK_SECRET_IO:-$SECRET_IO_GUARD_DEFAULT}"
	# Stream stdout mode (GH#15180 bug #4): when true, child stdout flows to
	# the caller's stdout in real-time instead of being captured to a file and
	# replayed after exit. This allows external watchdogs (e.g., the headless
	# activity watchdog) to monitor output as it's produced. Stderr is still
	# captured. Post-exec stdout emission is skipped (already streamed).
	local stream_stdout=false
	# Private output mode streams both stdout and stderr to the caller without
	# writing either stream to the sandbox temp directory. The caller must apply
	# a non-content filter before persistence.
	local private_output=false
	# cmd_args is an array — preserves spaces, avoids bash -c eval risks
	local -a cmd_args=()

	_sandbox_run_parse_args "$@"

	if [[ ${#cmd_args[@]} -eq 0 ]]; then
		log_sandbox "$SANDBOX_ERROR_LEVEL" "No command provided"
		return 1
	fi
	_sandbox_validate_run_options \
		"$private_output" "$egress_mode" "$egress_policy_profile" "$home_override" || return $?

	local argv_json=""
	argv_json="$(_sandbox_argv_json "${cmd_args[@]}")" || return 126
	local cmd_str=""
	cmd_str="$(_sandbox_argv_display "${cmd_args[@]}")" || return 126
	local audit_cmd_str="$cmd_str"
	if [[ "$private_output" == "true" ]]; then
		audit_cmd_str="[private workload command suppressed]"
	fi
	local heuristic_text=""
	heuristic_text="$(_sandbox_argv_heuristic_text "${cmd_args[@]}")" || return 126

	_sandbox_run_check_secret_guard \
		"$secret_io_guard" "$allow_secret_io" "$heuristic_text" \
		"$timeout_secs" "$block_network" "$extra_passthrough" "$audit_cmd_str" || return $?
	if ! _sandbox_check_command_policy "$argv_json" "$worker_id" "$allow_secret_io"; then
		log_execution "$audit_cmd_str" 126 0 "$timeout_secs" "$block_network" "$extra_passthrough"
		return 126
	fi

	# Create isolated temp directory
	local exec_tmpdir child_tmpdir
	exec_tmpdir="${SANDBOX_TMP_BASE}/$(date +%s)-$$"
	mkdir -p "$exec_tmpdir"
	# Short child TMPDIR so Unix socket paths fit sun_path (GH#35571).
	child_tmpdir="$(_sandbox_resolve_child_tmpdir "$exec_tmpdir")"

	local -a env_args=()
	_sandbox_build_env_args "$child_tmpdir" "$extra_passthrough" "$home_override"
	local egress_policy_file="${exec_tmpdir}/egress-policy.json"
	if ! _sandbox_prepare_worker_egress "$egress_mode" "$egress_policy_file" "$worker_id" "$egress_policy_profile"; then
		log_execution "$audit_cmd_str" 126 0 "$timeout_secs" "$block_network" "$extra_passthrough" "unavailable" "none"
		rm -rf "$exec_tmpdir"
		_sandbox_cleanup_short_tmpdir "$child_tmpdir" "$exec_tmpdir"
		return 126
	fi

	local stdout_file="${exec_tmpdir}/stdout"
	local stderr_file="${exec_tmpdir}/stderr"
	local command_tainted
	command_tainted="$(_sandbox_run_pre_exec \
		"$audit_cmd_str" "$timeout_secs" "$block_network" "$network_tiering" "$heuristic_text" \
		"$egress_state" "$egress_backend_id")"

	local start_time exit_code=0
	start_time="$(date +%s)"

	_sandbox_run_dispatch \
		"$block_network" "$timeout_secs" "$stdout_file" "$stderr_file" \
		"$egress_backend" "$egress_policy_file" "$worker_id" \
		"${env_args[@]}" "--" "${cmd_args[@]}" || exit_code=$?
	rm -f "$egress_policy_file"
	_sandbox_cleanup_short_tmpdir "$child_tmpdir" "$exec_tmpdir"

	local end_time duration
	end_time="$(date +%s)"
	duration=$((end_time - start_time))

	_sandbox_run_post_exec \
		"$exit_code" "$timeout_secs" "$stdout_file" "$stderr_file" \
		"$command_tainted" "$audit_cmd_str" "$duration" "$block_network" "$extra_passthrough" \
		"$egress_state" "$egress_backend_id"

	return "$exit_code"
}

# =============================================================================
# Audit
# =============================================================================

sandbox_audit() {
	local last_n=20

	while [[ $# -gt 0 ]]; do
		case $1 in
		--last)
			last_n="$2"
			shift 2
			;;
		*) shift ;;
		esac
	done

	if [[ ! -f "$SANDBOX_LOG" ]]; then
		echo "No sandbox executions logged yet."
		return 0
	fi

	echo "Last ${last_n} sandboxed executions:"
	echo "---"
	# Single jq call per line extracts all four fields at once via @tsv,
	# replacing four separate jq invocations and significantly reducing overhead
	# for large log files.
	tail -n "$last_n" "$SANDBOX_LOG" | while IFS= read -r line; do
		local ts cmd exit_code duration
		IFS=$'\t' read -r ts cmd exit_code duration < <(
			printf '%s' "$line" | jq -r '[.ts, .cmd, .exit, .duration_s] | map(. // "?") | @tsv'
		)
		# Truncate command display to 80 chars
		cmd="${cmd:0:80}"
		printf '%s  exit=%s  %ss  %s\n' "$ts" "$exit_code" "$duration" "$cmd"
	done
	return 0
}

# =============================================================================
# Config
# =============================================================================

sandbox_config() {
	echo "Sandbox configuration:"
	echo "  Log:          ${SANDBOX_LOG}"
	echo "  Tmp base:     ${SANDBOX_TMP_BASE}"
	echo "  Timeout:      ${SANDBOX_DEFAULT_TIMEOUT}s (max ${SANDBOX_MAX_TIMEOUT}s)"
	echo "  Max output:   $((SANDBOX_MAX_OUTPUT_BYTES / 1048576))MB per stream"
	echo "  Secret guard: ${AIDEVOPS_BLOCK_SECRET_IO:-$SECRET_IO_GUARD_DEFAULT}"
	echo "  Passthrough:  ${DEFAULT_PASSTHROUGH}"
	echo "  Net tiering:  enforced by shared worker command policy"
	echo "  Egress mode:  ${AIDEVOPS_WORKER_EGRESS_MODE:-auto}"
	echo "  Egress backend: $([[ -n "${AIDEVOPS_WORKER_EGRESS_BACKEND:-}" ]] && echo configured || echo none)"
	echo ""
	if [[ -f "$SANDBOX_LOG" ]]; then
		local count
		count="$(wc -l <"$SANDBOX_LOG" | xargs)"
		echo "  Executions logged: ${count}"
	else
		echo "  Executions logged: 0"
	fi
	return 0
}

# GH#42474: secret-readability parity with sandbox_worker_shell_which. Runs
# `aidevops secret check NAME` through the same cleared worker environment and
# `$SHELL -c`, so a gopass store invisible to workers is detected before claim.
# Output is discarded: only the exit status is reported, never values.
# Returns 0 readable, 1 missing/unreadable in the worker env, 2 probe failure.
sandbox_worker_shell_secret_check() {
	local name="${1:-}"
	local -a env_args=()
	local shell_bin="${SHELL:-}" rc=0
	[[ "$name" =~ ^[A-Z][A-Z0-9_]{0,127}$ ]] || return 2
	case "${shell_bin##*/}" in
	'' | fish | nu) shell_bin=$(command -v bash 2>/dev/null) || return 2 ;;
	esac
	[[ -x "$shell_bin" ]] || return 2
	_sandbox_build_env_args "${TMPDIR:-/tmp}" ""
	# shellcheck disable=SC2016 # expanded by the probed shell.
	local probe='c=$(command -v aidevops 2>/dev/null) || c="$HOME/.local/bin/aidevops"; [ -x "$c" ] || exit 127; exec "$c" secret check "$1"'
	if command -v timeout >/dev/null 2>&1; then
		timeout 20 "${env_args[@]}" "$shell_bin" -c "$probe" sh "$name" </dev/null >/dev/null 2>&1 || rc=$?
	else
		"${env_args[@]}" "$shell_bin" -c "$probe" sh "$name" </dev/null >/dev/null 2>&1 || rc=$?
	fi
	case "$rc" in
	0) return 0 ;;
	1 | 3) return 1 ;;
	esac
	return 2
}

# =============================================================================
# Help
# =============================================================================

sandbox_help() {
	cat <<'HELP'
sandbox-exec-helper.sh — Lightweight execution sandbox

Commands:
  run command [args...]      Execute command in sandboxed environment
  dispatch-sandbox-needed    Exit 0 if dispatch would apply Seatbelt, 1 otherwise
  worker-shell-which [name...]
                             Exit 1 and print the first name this PATH resolves
                             but a sandboxed worker's $SHELL -c cannot (default:
                             node aidevops git gh); 0 parity, 2 probe failure
  worker-shell-secret-check NAME
                             Run `aidevops secret check NAME` in the worker's
                             sandbox environment; never prints values. Exit 0
                             readable, 1 not readable there, 2 probe failure
  audit [--last N]           Show recent sandboxed executions
  config --show              Show sandbox configuration
  help                       Show this help

Run options:
HELP
	printf '  --timeout N                Timeout in seconds (default: %ss, max: %ss)\n' \
		"$SANDBOX_DEFAULT_TIMEOUT" "$SANDBOX_MAX_TIMEOUT"
	cat <<'HELP'
  --no-network               Block network access (macOS only, uses seatbelt)
  --network-tiering          Compatibility flag; enforcement is enabled by default
  --egress-mode MODE         Whole-process backend mode: off|auto|required
  --egress-policy-profile P  Policy profile: default|provider:NAME
  --home-dir PATH            Override HOME inside the clean environment
  --allow-secret-io          Bypass secret-output guard for this command only
  --worker-id ID             Worker identifier for network tier logs
  --passthrough "VAR1,VAR2"  Additional env vars to pass through

  Command and its arguments are passed as separate shell words — not a single
  quoted string. This correctly handles arguments containing spaces and avoids
  shell injection via bash -c evaluation.

Examples:
  sandbox-exec-helper.sh run ls -la /tmp
  sandbox-exec-helper.sh run --timeout 60 npm test
  sandbox-exec-helper.sh run --no-network python3 script.py
  sandbox-exec-helper.sh run --network-tiering --worker-id w123 curl https://api.github.com/repos
  sandbox-exec-helper.sh run --allow-secret-io gopass show aidevops/EXAMPLE
  sandbox-exec-helper.sh run --passthrough "GITHUB_TOKEN" gh pr list
  sandbox-exec-helper.sh audit --last 10

Security model:
  - Environment cleared (env -i) with minimal passthrough
  - Each execution gets isolated TMPDIR
  - Configurable timeout with hard kill
  - Secret-output command guard blocks likely credential leakage patterns
  - Optional network blocking (macOS seatbelt)
  - Recognized direct network clients block Tier 5 and DNS-exfiltration targets
  - Configured backends wrap the complete process tree before command execution
  - required mode fails closed when no verified process-tree backend is ready
  - auto mode reports command-policy-only when containment is unavailable
  - All executions logged to JSONL audit trail (jq-safe JSON, injection-proof)
  - Output capped at 10MB per stream

Backend contract:
  Set AIDEVOPS_WORKER_EGRESS_BACKEND to an absolute executable path. The backend
  must implement `probe --policy FILE` and `run --policy FILE --worker-id ID --
  COMMAND...` using the v1 JSON contracts documented in this script.
HELP
	return 0
}

# =============================================================================
# Main
# =============================================================================

main() {
	local cmd="${1:-help}"
	local status=0
	shift || true

	case "$cmd" in
	run) sandbox_run "$@" || status=$? ;;
	dispatch-sandbox-needed) _sandbox_dispatch_uses_seatbelt || status=$? ;;
	worker-shell-which) sandbox_worker_shell_which "$@" || status=$? ;;
	worker-shell-secret-check) sandbox_worker_shell_secret_check "$@" || status=$? ;;
	audit) sandbox_audit "$@" || status=$? ;;
	config) sandbox_config "$@" || status=$? ;;
	help) sandbox_help || status=$? ;;
	*)
		log_sandbox "$SANDBOX_ERROR_LEVEL" "Unknown command: ${cmd}"
		sandbox_help
		return 1
		;;
	esac
	return "$status"
}

# Source guard: only call main() when executed directly, not when sourced.
# This prevents the secondary watchdog (_sandbox_spawn_watchdog_bg) from
# triggering help output when it sources this script to load helper functions.
# Without this guard, sourcing the script would call main() with the watchdog's
# positional args (e.g., a numeric timeout), which falls through to the *)
# case in main() → sandbox_help() → help text printed to the sandbox's stdout
# pipe → contaminating the opencode output file → output_has_activity() returns
# "0" → headless-runtime-helper.sh records a backoff and never launches the
# worker. This was the root cause of GH#6617. (GH#6550)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	main "$@"
fi
