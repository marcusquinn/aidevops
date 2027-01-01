#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

# headless-runtime-helper.sh - Model-aware OpenCode wrapper for pulse/workers
#
# Features:
#   - Alternates between configured headless providers/models
#   - Persists OpenCode session IDs per provider + session key
#   - Records backoff state per model (rate limits) or per provider (auth errors)
#   - Clears backoff automatically when auth changes or retry windows expire
#   - NOTE: opencode/* gateway models are NOT used (per-token billing, too expensive)
#
# Stable utility functions (state DB, provider auth, backoff, output parsing,
# metrics, sandbox, contract, watchdog, model choice, cmd builders) live in
# headless-runtime-lib.sh — sourced below. This file is the thin orchestrator.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)" || exit
# shellcheck source=./runtime-bundle-lease.sh
source "${SCRIPT_DIR}/runtime-bundle-lease.sh"
if ! aidevops_runtime_bundle_lease_acquire "${SCRIPT_DIR%/scripts}"; then
	printf "[headless-runtime] FATAL: could not acquire runtime bundle lease for %s\n" "${SCRIPT_DIR%/scripts}" >&2
	exit 1
fi
trap 'aidevops_runtime_bundle_lease_release' EXIT
# shellcheck source-path=SCRIPTDIR
# shellcheck source=./shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"
# shellcheck source=./worker-lifecycle-common.sh
source "${SCRIPT_DIR}/worker-lifecycle-common.sh"
# Worker failure excerpts own their capped write and duplicate-evidence
# retention contract in a focused module.
# shellcheck source=./worker-failure-evidence.sh
source "${SCRIPT_DIR}/worker-failure-evidence.sh"

# SSH agent integration for commit signing (t1882)
# Source persisted agent.env so workers can sign commits without passphrase
# prompts. GH#36493: restart the agent when agent.env outlived it (reboot).
# shellcheck source=./headless-ssh-agent-lib.sh
source "${SCRIPT_DIR}/headless-ssh-agent-lib.sh"
headless_ssh_agent_ensure "${SCRIPT_DIR}/signing-setup.sh" || true

# Absolute fallback when both pool and routing table are unavailable (GH#17769)
readonly DEFAULT_HEADLESS_MODELS="anthropic/claude-sonnet-5-5"
readonly STATE_DIR="${AIDEVOPS_HEADLESS_RUNTIME_DIR:-${HOME}/.aidevops/.agent-workspace/headless-runtime}"
readonly STATE_DB="${STATE_DIR}/state.db"
# Shared OpenCode V2 readiness fallback and exit-86 prelaunch guard helpers (GH#42428, GH#42495).
# shellcheck source=./headless-runtime-profile.sh
source "${SCRIPT_DIR}/headless-runtime-profile.sh"
_headless_resolve_effective_opencode_profile
# GH#43294: propagate the resolved runtime profile to child helpers (claim,
# transition, release, signature detection) without altering explicit
# AIDEVOPS_OPENCODE_PROFILE override semantics.
export AIDEVOPS_EFFECTIVE_OPENCODE_PROFILE="${_HEADLESS_EFFECTIVE_OPENCODE_PROFILE:-v1}"
_headless_bin_resolve_rc=0
_headless_resolve_profile_opencode_bin "${_HEADLESS_EFFECTIVE_OPENCODE_PROFILE:-v1}" "${OPENCODE_BIN:-}" "name" || _headless_bin_resolve_rc=$?
if [[ "$_headless_bin_resolve_rc" -eq 0 ]]; then
	readonly OPENCODE_BIN_DEFAULT="$_HEADLESS_RESOLVED_OPENCODE_BIN"
	if [[ "${_HEADLESS_OPENCODE_BIN_MISMATCHED:-0}" == "1" ]]; then
		export OPENCODE_BIN="$OPENCODE_BIN_DEFAULT"
	fi
else
	# Confirmed incompatible fallback on PATH: do not bind or export the
	# rejected executable; downstream heal/invocation guards will recover a
	# compatible alternative or fail closed with runtime_binary_profile_mismatch.
	unset OPENCODE_BIN
	readonly OPENCODE_BIN_DEFAULT=""
fi
unset _headless_bin_resolve_rc
# Linux headless dispatch may bind this to an aidevops-managed exact-version
# runtime without mutating the general/interactive OpenCode installation.
HEADLESS_OPENCODE_BIN="$OPENCODE_BIN_DEFAULT"
readonly SANDBOX_EXEC_HELPER="${SCRIPT_DIR}/sandbox-exec-helper.sh"
readonly DISPATCH_LEDGER_HELPER="${SCRIPT_DIR}/dispatch-ledger-helper.sh"
readonly OAUTH_POOL_HELPER="${SCRIPT_DIR}/oauth-pool-helper.sh"
# Full-loop workers checkpoint after 120 minutes. The three-hour default leaves
# one hour for a graceful handoff, while the six-hour cap stays aligned with the
# detached lifecycle observer's final safety fuse.
readonly HEADLESS_SANDBOX_TIMEOUT_BASE_DEFAULT=10800
readonly HEADLESS_SANDBOX_TIMEOUT_MAX=21600
_headless_sandbox_timeout_resolved="${AIDEVOPS_HEADLESS_SANDBOX_TIMEOUT:-$HEADLESS_SANDBOX_TIMEOUT_BASE_DEFAULT}"
if [[ ! "$_headless_sandbox_timeout_resolved" =~ ^[1-9][0-9]*$ ]]; then
	_headless_sandbox_timeout_resolved="$HEADLESS_SANDBOX_TIMEOUT_BASE_DEFAULT"
elif ((_headless_sandbox_timeout_resolved > HEADLESS_SANDBOX_TIMEOUT_MAX)); then
	_headless_sandbox_timeout_resolved="$HEADLESS_SANDBOX_TIMEOUT_MAX"
fi
readonly HEADLESS_SANDBOX_TIMEOUT_DEFAULT="$_headless_sandbox_timeout_resolved"
unset _headless_sandbox_timeout_resolved
readonly OPENCODE_AUTH_FILE="${HOME}/.local/share/opencode/auth.json"
readonly LOCK_DIR="${STATE_DIR}/locks"
readonly METRICS_DIR="${HOME}/.aidevops/logs"
readonly METRICS_FILE="${AIDEVOPS_HEADLESS_METRICS_FILE:-${METRICS_DIR}/headless-runtime-metrics.jsonl}"
readonly RESOURCE_METRICS_HELPER="${SCRIPT_DIR}/resource-metrics-helper.sh"
readonly RESOURCE_METRICS_FILE="${AIDEVOPS_RESOURCE_METRICS_FILE:-${METRICS_DIR}/resource-metrics.jsonl}"
readonly PRIVATE_OUTPUT_FILTER="${SCRIPT_DIR}/headless-private-output-filter.py"
readonly HEADLESS_ROLE_WORKER="worker"
readonly HEADLESS_ROLE_TRIAGE="triage"
readonly HEADLESS_ROLE_MODEL_REPLAY="model-replay"
readonly HEADLESS_EGRESS_MODE_AUTO="auto"
readonly HEADLESS_EGRESS_MODE_REQUIRED="required"

# Shared session-key lock ownership and stale-state reconciliation.
# shellcheck source=./headless-session-locks.sh
source "${SCRIPT_DIR}/headless-session-locks.sh"

# Resolve the public-triage whole-process egress posture. Triage always uses at
# least auto mode: a configured backend becomes fail-closed required mode, while
# an absent backend retains the no-tools, isolated-runtime boundary. Operators
# can require a backend globally with AIDEVOPS_WORKER_EGRESS_MODE=required;
# setting the generic mode to off never disables triage's capability probe.
# Arguments: $1=requested mode, $2=configured backend path (possibly empty).
# Output: auto|required. Returns 1 for an invalid requested mode.
_resolve_public_triage_egress_mode() {
	local requested_mode="$1"
	local configured_backend="$2"

	case "$requested_mode" in
	required)
		printf '%s' "$HEADLESS_EGRESS_MODE_REQUIRED"
		return 0
		;;
	auto | off)
		if [[ -n "$configured_backend" ]]; then
			printf '%s' "$HEADLESS_EGRESS_MODE_REQUIRED"
		else
			printf '%s' "$HEADLESS_EGRESS_MODE_AUTO"
		fi
		return 0
		;;
	*) return 1 ;;
	esac
}

# The clean environment and isolated HOME remain mandatory for public triage
# even when whole-process egress runs in capability-aware auto mode.
# Arguments: $1=runtime role, $2=private-workload flag, $3=egress mode.
# Returns 0 when the sandbox launcher is mandatory, 1 otherwise.
_headless_opencode_sandbox_required() {
	local runtime_role="$1"
	local private_workload="$2"
	local egress_mode="$3"

	if [[ "$private_workload" -eq 1 || "$runtime_role" == "$HEADLESS_ROLE_TRIAGE" ||
		"$runtime_role" == "$HEADLESS_ROLE_MODEL_REPLAY" ||
		"$egress_mode" == "$HEADLESS_EGRESS_MODE_REQUIRED" ]]; then
		return 0
	fi
	return 1
}

# Launch preparation helpers (prompt transport, argument parsing, worker-env
# validation, deleted-cwd recovery, and recoverable OpenCode startup errors).
# shellcheck source=./headless-runtime-launch.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/headless-runtime-launch.sh"

# Source the stable utility library (t2013 split).
# All state DB, provider auth, backoff, output parsing, metrics, sandbox,
# worker contract, watchdog, DB merge, dispatch ledger, failure reporting,
# canary, model choice, and cmd builder functions live here.
# shellcheck source=./headless-runtime-lib.sh
source "${SCRIPT_DIR}/headless-runtime-lib.sh"

# CLI subcommand handlers (cmd_select, cmd_backoff, cmd_session, cmd_metrics).
# Extracted to reduce orchestrator line count below the file-size-debt threshold.
# shellcheck source=./headless-runtime-helper-cmds.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/headless-runtime-helper-cmds.sh"

# Orphan-recovery helpers: _attempt_orphan_recovery_pr used by _handle_worker_branch_orphan
# shellcheck source=./shared-claim-lifecycle.sh
source "${SCRIPT_DIR}/shared-claim-lifecycle.sh"

# Worker lifecycle helpers (auth rotation, rate-limit monitor, Claude invocation,
# output preservation, orphan recovery, run prepare/finish, detach, stall cap).
# Extracted to keep this orchestrator below the file-size-debt threshold.
# shellcheck source=./headless-runtime-worker.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/headless-runtime-worker.sh"
# shellcheck source=./vault-data-policy-helper.sh
source "${SCRIPT_DIR}/vault-data-policy-helper.sh"

# Focused OpenCode invocation phases used by _invoke_opencode below.
# shellcheck source=./headless-runtime-invoke.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/headless-runtime-invoke.sh"

# Focused result-classification phases used by _handle_run_result below.
# shellcheck source=./headless-runtime-result.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/headless-runtime-result.sh"

# Focused setup, retry, diagnostics, and metric phases for run attempts.
# shellcheck source=./headless-runtime-attempt.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/headless-runtime-attempt.sh"

# Focused environment, dispatch, continuation, and retry phases for cmd_run.
# shellcheck source=./headless-runtime-run.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/headless-runtime-run.sh"

# Quota-aware Antigravity (agy) headless runtime and opt-in fallback helpers.
# shellcheck source=./headless-runtime-agy.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/headless-runtime-agy.sh"

# Activity watchdog timeout — used by _invoke_opencode and the inline watchdog fallback.
# Keep this aligned with worker-activity-watchdog.sh and headless-runtime-lib.sh.
# OpenAI/GPT-5.x workers can spend several minutes reasoning without emitting
# additional JSON/log output; 300s caused false no-output kills before workers
# reached implementation/PR creation (GH#22248).
HEADLESS_ACTIVITY_TIMEOUT_SECONDS="${HEADLESS_ACTIVITY_TIMEOUT_SECONDS:-600}"

# =============================================================================
# Runtime invocation — OpenCode and Claude CLI
# =============================================================================

# Finalize one isolated OpenCode data directory. Public triage and protected
# private workloads discard the complete session graph; ordinary workers keep
# the established verified merge/recovery lifecycle.
_finalize_isolated_runtime_data() {
	local isolated_data_dir="$1"
	local runtime_role="$2"
	local ephemeral_run=0
	[[ -n "$isolated_data_dir" && -d "$isolated_data_dir" ]] || return 0
	# GH#37527: count attempt activity before merge/discard so exit
	# classification cannot read a false zero from the shared DB.
	if declare -F _hrff_snapshot_attempt_activity >/dev/null 2>&1; then
		_hrff_snapshot_attempt_activity "${isolated_data_dir}/opencode/opencode.db"
	fi
	if _headless_run_is_ephemeral "$runtime_role"; then
		ephemeral_run=1
		print_info "[lifecycle] ephemeral_db_discarded role=$runtime_role pid=$$"
	else
		if ! _replay_preserved_worker_dbs; then
			print_warning "[lifecycle] db_merge_recovery_replay_incomplete pid=$$"
		fi
		if _merge_worker_db "$isolated_data_dir"; then
			print_info "[lifecycle] db_merged dir=$isolated_data_dir pid=$$"
		else
			print_warning "[lifecycle] db_merge_failed dir=$isolated_data_dir pid=$$"
			if ! _preserve_failed_worker_db "$isolated_data_dir"; then
				print_warning "[lifecycle] db_merge_recovery_failed dir=$isolated_data_dir pid=$$"
			fi
		fi
	fi
	local cleanup_failed=0
	rm -rf "$isolated_data_dir" 2>/dev/null || cleanup_failed=1
	[[ ! -e "$isolated_data_dir" ]] || cleanup_failed=1
	unset XDG_DATA_HOME
	if [[ "$ephemeral_run" -eq 1 ]]; then
		unset XDG_CACHE_HOME XDG_CONFIG_HOME XDG_STATE_HOME
		unset OPENCODE_DISABLE_DEFAULT_PLUGINS OPENCODE_PURE
		unset OPENCODE_DISABLE_EXTERNAL_SKILLS
		unset OPENCODE_DISABLE_CLAUDE_CODE_SKILLS
	fi
	_WORKER_ISOLATED_DB_PATH=""
	if [[ "$cleanup_failed" -ne 0 ]]; then
		print_warning "[lifecycle] db_cleanup_failed dir=$isolated_data_dir pid=$$ guardian=retained"
		return 1
	fi
	print_info "[lifecycle] db_cleanup dir=$isolated_data_dir pid=$$"
	return 0
}

# _invoke_opencode: run the opencode command (with or without sandbox) and capture output.
# Args: output_file exit_code_file cmd_args (null-delimited, read from stdin via process sub)
# Caller passes the cmd array elements as positional args after the two file args.
# Returns: 0 always (exit code written to exit_code_file).
#
# Includes an activity watchdog. The timeout is a recovery backstop, not a
# success/failure policy: output-active, CPU-active, and CI-wait states are
# allowed to continue; the hard elapsed threshold applies only after a confirmed
# output stall. Explicit provider failures still recover promptly. Default is
# 600s because OpenAI/GPT-5.x
# workers can spend several minutes reasoning before emitting more JSON/log
# output; 300s caused false no-output kills before implementation/PR creation.
_invoke_opencode() {
	local output_file="$1"
	local exit_code_file="$2"
	shift 2
	_WORKER_USAGE_TOKENS_TOTAL=0
	local -a cmd=("$@")
	local private_workload=0
	local runtime_role="${_invoke_role:-worker}"
	local public_triage=0
	local public_triage_auth_ready=0
	local isolated_data_dir=""
	local isolated_home_dir=""
	local isolated_data_precreated=0
	local _HEADLESS_INVOCATION_PINNED_PROFILE=""
	_invoke_opencode_validate_context || return 0
	_invoke_opencode_prepare_isolation || return 0

	local worker_pid=""
	local watchdog_pid=""
	local _rl_monitor_pid=""
	local _lease_renew_pid=""
	_invoke_opencode_launch_worker
	_invoke_opencode_start_monitors
	print_info "[lifecycle] waiting_for_worker pid=$worker_pid watchdog=$watchdog_pid"
	local _wait_status=0
	wait "$worker_pid" 2>/dev/null || _wait_status=$?
	if [[ -n "${exit_code_file:-}" ]]; then
		printf '%s' "$_wait_status" >"${exit_code_file}.wait_status" 2>/dev/null || true
	fi
	local _kill_reason
	_kill_reason=$(classify_worker_kill_reason "$exit_code_file" "$_wait_status")
	print_info "[lifecycle] worker_exited pid=$worker_pid wait_status=$_wait_status kill_reason=$_kill_reason"
	_invoke_opencode_cleanup_monitors
	_invoke_opencode_finalize_data
	return 0
}

# =============================================================================
# Result handling and run execution
# =============================================================================

# _handle_run_result: process output_file after opencode exits.
# Args: exit_code output_file role provider session_key selected_model
# Sets caller variable _run_failure_reason on failure.
# Returns: 0 success, 75 no-activity backoff, 77 premature exit, non-zero on failure.
_store_headless_session_if_allowed() {
	local provider="$1"
	local session_key="$2"
	local session_id="$3"
	local selected_model="$4"
	local role="$5"
	if _headless_run_is_ephemeral "$role" ||
		_headless_session_key_is_fresh_per_run "$session_key"; then
		return 0
	fi
	# GH#38982: bind the session to the head this attempt ended at (the
	# caller's dynamic work_dir), so a later dispatch can tell delivered work.
	local head_sha="" head_branch=""
	if [[ "$session_key" == issue-* && -n "${work_dir:-}" && -d "${work_dir:-}" ]]; then
		head_sha=$(git -C "$work_dir" rev-parse HEAD 2>/dev/null) || head_sha=""
		head_branch=$(git -C "$work_dir" branch --show-current 2>/dev/null) || head_branch=""
		[[ "$head_sha" =~ ^[0-9a-f]{40}$ && -n "$head_branch" ]] || {
			head_sha=""
			head_branch=""
		}
	fi
	store_session_id "$provider" "$session_key" "$session_id" "$selected_model" "$head_sha" "$head_branch"
	return $?
}

_private_output_has_task_complete() {
	local output_file="$1"
	_output_has_exact_model_text_line "$output_file" "TASK_COMPLETE"
	return $?
}

_private_workload_exit_trap() {
	local session_key="$1"
	local workload_lock_key="${2:-}"
	local cleanup_status=0
	if declare -F _cleanup_headless_runtime_temp_paths >/dev/null 2>&1; then
		_cleanup_headless_runtime_temp_paths || cleanup_status=$?
	fi
	_release_session_lock "$session_key" || true
	if [[ -n "$workload_lock_key" ]]; then
		_release_private_workload_lock "$workload_lock_key" || true
	fi
	_PRIVATE_WORKLOAD_LOCK_KEY=""
	if declare -F aidevops_runtime_bundle_lease_release >/dev/null 2>&1; then
		aidevops_runtime_bundle_lease_release || true
	fi
	trap - EXIT
	return "$cleanup_status"
}

_handle_run_result() {
	local exit_code="$1"
	local output_file="$2"
	local role="$3"
	local provider="$4"
	local session_key="$5"
	local selected_model="$6"
	local work_dir="${7:-${_WORKER_WORKTREE_PATH:-}}"
	local suppress_persistent_output=0
	if _headless_run_is_ephemeral "$role"; then
		suppress_persistent_output=1
	fi
	local discovered_session="" activity_detected=""
	_initialize_run_result
	local result_status=0
	if _run_result_has_permission_event; then
		_handle_run_result_permission_event || result_status=$?
		return "$result_status"
	fi
	if [[ "$exit_code" == "0" ]]; then
		if [[ "$activity_detected" != "1" ]]; then
			_handle_run_result_no_activity || result_status=$?
		else
			_handle_run_result_success_output || result_status=$?
		fi
		return "$result_status"
	fi

	local failure_reason=""
	local _run_result_handled_exit=""
	if [[ "$exit_code" == "124" ]]; then
		_classify_watchdog_run_result
	else
		_classify_signal_run_result
	fi
	[[ -z "$_run_result_handled_exit" ]] || return "$_run_result_handled_exit"
	_copy_run_failure_classification
	_handle_transient_run_result
	[[ -z "$_run_result_handled_exit" ]] || return "$_run_result_handled_exit"
	_finish_failed_run_result || result_status=$?
	return "$result_status"
}

# t3077: module-level marker — set to "1" by
# _t3077_setup_fix_the_fixer_observability when the linked issue carries the
# `fix-the-fixer` label. Read by the worker_started lifecycle emit so the
# checkpoint records whether extra observability was applied for this run.
_T3077_FIX_THE_FIXER="${_T3077_FIX_THE_FIXER:-0}"

#######################################
# t3077 — _t3077_setup_fix_the_fixer_observability
#
# Detect the `fix-the-fixer` label on the linked issue and, when present,
# enable extra observability for this worker dispatch:
#   - AIDEVOPS_VERBOSE_LIFECYCLE=1     — extra checkpoint emits in worker log
#   - AIDEVOPS_WORKER_PREFLIGHT_SENTINEL=1 — fail-fast preflight check
#   - HEADLESS_ACTIVITY_TIMEOUT_SECONDS=180 — tighter watchdog (vs 600s)
#
# Detection runs once at worker start (one extra REST hit, ~50ms). Fail-open
# everywhere — missing args / API failure / unlabeled issue all fall through
# without modifying the worker's environment. The deterministic t2819
# detector (tier:thinking elevation) remains the primary safety net.
#
# Args:
#   $1 - issue number (from WORKER_ISSUE_NUMBER env, may be empty)
#   $2 - repo slug (from DISPATCH_REPO_SLUG env, may be empty)
# Returns: 0 always (fail-open contract)
#######################################
_t3077_setup_fix_the_fixer_observability() {
	local issue_number="$1"
	local repo_slug="$2"

	# Fail-open guard: missing args = no detection, no observability changes.
	if [[ -z "$issue_number" || -z "$repo_slug" ]]; then
		return 0
	fi
	if [[ ! "$issue_number" =~ ^[0-9]+$ ]]; then
		return 0
	fi

	# Best-effort label probe via dispatch-dedup-helper.sh (defined above).
	# The helper itself is fail-conservative — its stdout is `labeled` on a
	# match and any other token (or empty) on miss / API failure. We compare
	# only against the positive token to keep the literal usage minimal
	# (codebase ratchet flags repeated string literals).
	local _t3077_match_token="labeled"
	local label_state=""
	if command -v dispatch-dedup-helper.sh >/dev/null 2>&1; then
		label_state=$(dispatch-dedup-helper.sh has-fix-the-fixer-label \
			"$issue_number" "$repo_slug" 2>/dev/null) || label_state=""
	elif [[ -x "${SCRIPT_DIR}/dispatch-dedup-helper.sh" ]]; then
		label_state=$("${SCRIPT_DIR}/dispatch-dedup-helper.sh" has-fix-the-fixer-label \
			"$issue_number" "$repo_slug" 2>/dev/null) || label_state=""
	fi

	if [[ "$label_state" != "$_t3077_match_token" ]]; then
		return 0
	fi

	# Label present — apply the observability triple.
	export AIDEVOPS_VERBOSE_LIFECYCLE=1
	export AIDEVOPS_WORKER_PREFLIGHT_SENTINEL=1
	export HEADLESS_ACTIVITY_TIMEOUT_SECONDS=180
	_T3077_FIX_THE_FIXER=1

	print_info "[lifecycle] fix_the_fixer_observability_enabled issue=#${issue_number} repo=${repo_slug} watchdog=180s pid=$$"
	return 0
}

#######################################
# t3077 — _t3077_write_preflight_sentinel
#
# When AIDEVOPS_WORKER_PREFLIGHT_SENTINEL=1, write a sentinel file before
# the model is invoked. Verifies that the worker's filesystem is writable —
# a sandbox/FD-broken environment that fails this write would otherwise
# burn tokens on a session that cannot persist work.
#
# Sentinel path: ~/.aidevops/cache/worker-preflight/<pid>.txt
# On write failure, returns 1 — caller aborts dispatch with exit code 11.
# When AIDEVOPS_WORKER_PREFLIGHT_SENTINEL is unset/empty, returns 0 (no-op).
#
# Returns: 0 success or no-op, 1 on write failure (caller aborts)
#######################################
_t3077_write_preflight_sentinel() {
	if [[ "${AIDEVOPS_WORKER_PREFLIGHT_SENTINEL:-}" != "1" ]]; then
		return 0
	fi

	local sentinel_dir="${HOME}/.aidevops/cache/worker-preflight"
	local sentinel_path="${sentinel_dir}/$$.txt"

	if ! mkdir -p "$sentinel_dir" 2>/dev/null; then
		return 1
	fi

	if ! printf 'pid=%s\nstarted_at=%s\nissue=%s\nrepo=%s\n' \
		"$$" \
		"$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf 'unknown')" \
		"${WORKER_ISSUE_NUMBER:-unknown}" \
		"${DISPATCH_REPO_SLUG:-unknown}" \
		>"$sentinel_path" 2>/dev/null; then
		return 1
	fi

	# Verify the write actually persisted (catches silent FD failures).
	[[ -s "$sentinel_path" ]] || return 1
	return 0
}

#######################################
# GH#39151: sectioned-write steering shared by resume prompts. OpenCode caps
# each response at 32K output tokens; a finish of "length" aborts the in-flight
# tool call, so nothing is written and a generic resume repeats the failure.
#######################################
_HEADLESS_OUTPUT_CLAMP_INSTRUCTION="Your previous response hit the 32K output-token limit and its tool call was discarded; nothing was written. Write large files in sections of under ~120 lines (Write, then Edit appends)."

#######################################
# Succeed when the session's last assistant message finished with "length".
#
# Args:
#   $1 - OpenCode session id
# Reads the worker-isolated DB when present, then the shared DB.
# Returns: 0 when the last assistant finish is length, 1 otherwise or on
#          missing sqlite3/DB/session (fail-open: no steering added).
#######################################
_session_hit_output_clamp() {
	local session_id="$1"
	local db_path="" finish="" json_finish="\$.finish" json_role="\$.role"
	local shared_db="${HOME}/.local/share/opencode/opencode.db"
	local v2_db="${HOME}/.aidevops/runtimes/opencode-v2/data/opencode/opencode.db"
	[[ -n "${AIDEVOPS_OPENCODE_V2_DATA_HOME:-}" ]] && v2_db="${AIDEVOPS_OPENCODE_V2_DATA_HOME}/opencode/opencode.db"
	[[ -z "${AIDEVOPS_OPENCODE_V2_DATA_HOME:-}" && -n "${AIDEVOPS_OPENCODE_V2_ROOT:-}" ]] && v2_db="${AIDEVOPS_OPENCODE_V2_ROOT}/data/opencode/opencode.db"
	[[ "$session_id" =~ ^[A-Za-z0-9_-]+$ ]] || return 1
	command -v sqlite3 >/dev/null 2>&1 || return 1
	for db_path in "${_WORKER_ISOLATED_DB_PATH:-}" "$v2_db" "$shared_db"; do
		[[ -n "$db_path" && -f "$db_path" ]] || continue
		finish=""
		if [[ "$(sqlite3 -readonly -cmd ".timeout 5000" "$db_path" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='session_message' LIMIT 1;" 2>/dev/null || true)" == "1" ]]; then
			finish=$(sqlite3 -readonly -cmd ".timeout 5000" "$db_path" \
				"SELECT json_extract(data, '${json_finish}') FROM session_message WHERE session_id='${session_id}' AND type='assistant' ORDER BY time_created DESC, seq DESC, id DESC LIMIT 1" 2>/dev/null) || finish=""
		fi
		if [[ -z "$finish" && "$(sqlite3 -readonly -cmd ".timeout 5000" "$db_path" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='message' LIMIT 1;" 2>/dev/null || true)" == "1" ]]; then
			finish=$(sqlite3 -readonly -cmd ".timeout 5000" "$db_path" \
				"SELECT json_extract(data, '${json_finish}') FROM message WHERE session_id='${session_id}' AND json_extract(data, '${json_role}')='assistant' ORDER BY time_created DESC, id DESC LIMIT 1" 2>/dev/null) || finish=""
		fi
		[[ -n "$finish" ]] || continue
		[[ "$finish" == "length" ]] && return 0
		return 1
	done
	return 1
}

#######################################
# Derive structured, secret-free worker failure evidence fields.
#
# Args:
#   $1 - result label
#   $2 - exit code
#   $3 - activity flag (1/0)
#   $4 - kill reason
#   $5 - failure reason
# stdout: tab-delimited launch_failure_cause and next_action
# Returns: 0 always
#######################################
_derive_worker_failure_evidence_special() {
	local result_label="$1"
	local failure_reason="$2"
	if declare -F _worker_failure_reason_is_completion_infrastructure >/dev/null 2>&1 &&
		_worker_failure_reason_is_completion_infrastructure "$failure_reason"; then
		printf '%s\t%s' "$failure_reason" "resume_session_with_completion_contract"
		return 0
	fi
	if declare -F _headless_prelaunch_guard_is_known >/dev/null 2>&1 &&
		_headless_prelaunch_guard_is_known "$result_label"; then
		printf '%s\t%s' "$result_label" "inspect_prelaunch_guard_and_runtime_profile"
		return 0
	fi
	# GH#43258: an unanswerable permission/input prompt repeats on every
	# retry; it needs a run-profile grant or a prompt that avoids the tool.
	if [[ "$failure_reason" == "local_error" &&
		"${_run_runtime_error_type:-}" == "runtime_input_request_cancelled" ]]; then
		printf '%s\t%s' "runtime_input_request_cancelled" "grant_tool_permission_or_adjust_prompt"
		return 0
	fi
	if [[ "$result_label" == "auth_error" ]]; then
		printf '%s\t%s' "provider_auth_failed" "reauth_provider_or_switch_provider"
		return 0
	fi
	return 1
}

_derive_worker_failure_evidence() {
	local result_label="$1"
	local exit_code="$2"
	local activity="$3"
	local kill_reason="$4"
	local failure_reason="$5"
	local launch_failure_cause=""
	local next_action="inspect_failure_excerpt"

	if _derive_worker_failure_evidence_special "$result_label" "$failure_reason"; then
		return 0
	fi

	case "$result_label" in
	no_activity | watchdog_startup_continue)
		launch_failure_cause="startup_no_model_activity"
		next_action="retry_fresh_or_inspect_local_runtime"
		;;
	premature_exit)
		launch_failure_cause="model_stopped_before_completion"
		next_action="resume_session_with_completion_contract"
		if _session_hit_output_clamp "${_run_metric_session_id:-}"; then
			launch_failure_cause="output_clamp"
			next_action="resume_session_with_sectioned_writes"
		fi
		;;
	watchdog_stall_continue | service_interruption_continue | service_interruption_exhausted | signal_killed_continue)
		launch_failure_cause="mid_session_interruption"
		next_action="resume_existing_session"
		;;
	local_kill)
		launch_failure_cause="local_kill"
		next_action="inspect_local_kill_source"
		;;
	signal_terminated_continue)
		launch_failure_cause="signal_terminated"
		next_action="resume_existing_session"
		;;
	watchdog_stall_killed)
		# GH#34068: a cap kill after recent liveness evidence is not a stall.
		if [[ "$kill_reason" == "hard_kill_cap_active" ]]; then
			launch_failure_cause="elapsed_cap_while_active"
		else
			launch_failure_cause="stall_hard_killed"
		fi
		next_action="redispatch_worker"
		;;
	rate_limit | rate_limit_fast)
		launch_failure_cause="provider_rate_limited"
		next_action="rotate_provider_or_wait_for_reset"
		;;
	quota_exceeded)
		launch_failure_cause="provider_quota_exceeded"
		next_action="rotate_provider_or_wait_for_reset"
		;;
	access_denied)
		launch_failure_cause="provider_access_denied"
		next_action="switch_provider_or_check_access"
		;;
	admission_contention)
		# GH#41346: transient lifecycle-registry contention at launch; not a local error.
		launch_failure_cause="admission_contention"
		next_action="requeue_after_registry_contention"
		;;
	blocked | brief_recovery)
		launch_failure_cause="model_reported_blocker"
		next_action="recover_brief_or_escalate_with_evidence"
		;;
	success)
		launch_failure_cause=""
		next_action="none"
		;;
	*)
		if [[ "${exit_code:-}" == "124" ]]; then
			launch_failure_cause="watchdog_timeout"
			next_action="inspect_watchdog_and_runtime_logs"
		elif [[ "${exit_code:-}" == "137" || "${exit_code:-}" == "143" ]]; then
			launch_failure_cause="signal_terminated"
			next_action="inspect_host_or_watchdog_kill_source"
		elif [[ "${exit_code:-}" != "0" ]]; then
			launch_failure_cause="local_runtime_error"
			next_action="inspect_failure_excerpt_and_retry_if_transient"
		fi
		;;
	esac

	if [[ -n "$kill_reason" && "$kill_reason" != "natural" && "$kill_reason" != "unknown" ]]; then
		launch_failure_cause="${launch_failure_cause:-$kill_reason}"
	fi
	if [[ -z "$launch_failure_cause" && -n "$failure_reason" ]]; then
		launch_failure_cause="$failure_reason"
	fi
	if [[ "$activity" != "1" && -z "$launch_failure_cause" && "$result_label" != "success" ]]; then
		launch_failure_cause="no_activity_before_exit"
	fi

	printf '%s\t%s' "$launch_failure_cause" "$next_action"
	return 0
}

#######################################
# Return success when a worker already handed off a durable PR.
#
# This guards worker-failure metrics before the later claim-release recovery path
# runs. A watchdog hard-kill after PR creation is a monitoring handoff when the
# canonical lifecycle classifier confirms the exact-head durable PR. CI state
# determines later monitoring/repair; it does not redefine handoff existence.
#
# Args:
#   $1 - session key
#   $2 - work dir
# Returns: 0 for an exact-head, linked, summarised ready PR, or a merged PR
#          with the same evidence whose issue is confirmed closed.
# Sets _WORKER_POST_PR_HANDOFF_STATE to the observed exact-head state so a
# caller can separate unreadable GitHub state (`unknown`,
# `merged_issue_unreadable`) from a definitive rejection (GH#36171).
# `rejected` means the identity or local preconditions failed.
#######################################
_worker_post_pr_handoff_confirmed() {
	local session_key="$1"
	local work_dir="$2"
	local repo_slug="${DISPATCH_REPO_SLUG:-}"
	local branch_name=""
	local local_head=""
	local issue_number=""
	_WORKER_POST_PR_HANDOFF_STATE="rejected"

	# aidevops:trust-boundary — accept only launcher-defined identities. Manual
	# sessions must bind to trusted dispatch metadata, never digits in prompt text.
	if [[ "$session_key" =~ ^issue-([1-9][0-9]*)$ ]]; then
		issue_number="${BASH_REMATCH[1]}"
	elif [[ "$session_key" =~ ^manual-cli-([1-9][0-9]*)-[0-9]+$ ]]; then
		issue_number="${BASH_REMATCH[1]}"
		[[ "${WORKER_ISSUE_NUMBER:-}" == "$issue_number" ]] || return 1
	else
		return 1
	fi
	[[ "${WORKER_ISSUE_NUMBER:-$issue_number}" == "$issue_number" ]] || return 1
	[[ "$repo_slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
	[[ "${WORKER_REPO_SLUG:-$repo_slug}" == "$repo_slug" ]] || return 1
	command -v gh >/dev/null 2>&1 || return 1
	if [[ -n "$work_dir" && -d "$work_dir" ]]; then
		branch_name=$(git -C "$work_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
		local_head=$(git -C "$work_dir" rev-parse HEAD 2>/dev/null || true)
		[[ "$branch_name" == "HEAD" ]] && branch_name=""
	fi

	[[ -n "$branch_name" && -n "$local_head" ]] || return 1
	local handoff_state=""
	handoff_state=$(_pr_handoff_state_for_branch_or_issue \
		"$branch_name" "$issue_number" "$repo_slug" "head-only" "$local_head" "1") || return 1
	_WORKER_POST_PR_HANDOFF_STATE="${handoff_state%%|*}"
	[[ -n "$_WORKER_POST_PR_HANDOFF_STATE" ]] || _WORKER_POST_PR_HANDOFF_STATE="unknown"
	case "$_WORKER_POST_PR_HANDOFF_STATE" in
	ready) return 0 ;;
	merged | merged_missing_summary)
		# t19196: a missing summary gates nothing after merge (linkage was verified).
		# GH#34931: a worker may merge its own PR before emitting POST_PR_HANDOFF.
		# Reopened/open issues remain merged checkpoints, never completion.
		local issue_state=""
		if ! issue_state=$(gh api "repos/${repo_slug}/issues/${issue_number}" \
			--jq '.state | ascii_downcase' 2>/dev/null); then
			_WORKER_POST_PR_HANDOFF_STATE="merged_issue_unreadable"
			return 1
		fi
		if [[ "$issue_state" != "closed" ]]; then
			_WORKER_POST_PR_HANDOFF_STATE="merged_issue_open"
			return 1
		fi
		return 0
		;;
	esac
	return 1
}

#######################################
# Append a context-rich metric when service-interruption continuation budget is exhausted.
#
# Args:
#   $1 - role
#   $2 - session key
#   $3 - selected model
#   $4 - work dir
#   $5 - failure reason
#   $6 - output excerpt path
#   $7 - session id
# Returns: 0 always (observability must fail open)
#######################################
_append_service_interruption_exhausted_metric() {
	local role="$1"
	local session_key="$2"
	local selected_model="$3"
	local work_dir="$4"
	local failure_reason="$5"
	local output_file="$6"
	local session_id="$7"
	local result_label="service_interruption_exhausted"
	local provider
	provider=$(extract_provider "$selected_model")
	local evidence_fields launch_failure_cause next_action
	evidence_fields=$(_derive_worker_failure_evidence "$result_label" "81" "1" "" "$failure_reason")
	launch_failure_cause="${evidence_fields%%$'\t'*}"
	next_action="${evidence_fields#*$'\t'}"
	append_runtime_metric "$role" "$session_key" "$selected_model" \
		"$provider" \
		"$result_label" "81" "${failure_reason:-provider_error}" "1" "0" \
		"${WORKER_ISSUE_NUMBER:-}" "${DISPATCH_REPO_SLUG:-}" "$work_dir" "$output_file" "$session_id" \
		"${_run_provider_error_type:-}" "${_run_provider_status:-}" "${_run_runtime_error_type:-}" "${_run_classification_source:-}" "${_run_classification_pattern:-}" \
		"$launch_failure_cause" "${_metric_kill_reason:-}" "$next_action"
	return 0
}

#######################################
# Normalize a worker exit code and its metric kill reason.
#
# Args:
#   $1 - exit code file path
#   $2 - exit code read from the runtime process
# stdout: tab-delimited normalized exit code and kill reason
# Returns: 0 always (diagnostics must fail open)
#######################################
_normalize_worker_exit_code_and_kill_reason() {
	local exit_code_file="$1"
	local exit_code="$2"
	local metric_kill_reason=""
	if [[ ! "${exit_code:-}" =~ ^[0-9]+$ ]]; then
		exit_code=1
	fi

	metric_kill_reason=$(classify_worker_kill_reason "$exit_code_file" "$exit_code" 2>/dev/null || true)
	if [[ -f "${exit_code_file}.watchdog_killed" ]]; then
		exit_code=124
		rm -f "${exit_code_file}.watchdog_killed"
	fi
	if [[ "${exit_code:-}" == "0" && "$metric_kill_reason" != "natural" ]]; then
		exit_code=124
	fi

	printf '%s\t%s' "$exit_code" "$metric_kill_reason"
	return 0
}

# Keep prelaunch stages in the owning shell as well as the optional durable
# PRRTS trace. Ordinary issue workers do not have an attempt state file.
_record_run_attempt_stage() {
	local stage="$1"
	_WORKER_PRELAUNCH_LAST_STAGE="$stage"
	case "$stage" in
	post_*) _WORKER_PRELAUNCH_LAST_COMPLETED_STAGE="$stage" ;;
	esac
	print_info "[lifecycle] ${stage} session=${session_key} pid=$$"
	return 0
}

# _execute_run_attempt: run one headless invocation and handle the result.
# Dispatches to OpenCode (default) or Claude CLI (when --runtime claude specified).
# Args: role session_key work_dir title prompt selected_model variant_override agent_name
#       extra_args (array passed as remaining positional args after the named ones)
# Reads caller variable headless_runtime (set by _parse_run_args --runtime flag).
# Prints the discovered session ID to stdout on success (may be empty).
# Returns: 0 success, 75 no-activity backoff, non-zero on failure.
# Sets caller variable _run_failure_reason on failure.
_execute_run_attempt() {
	local role="$1"
	local session_key="$2"
	local work_dir="$3"
	local title="$4"
	local prompt="$5"
	local selected_model="$6"
	local variant_override="$7"
	local agent_name="$8"
	shift 8
	local -a extra_args=("$@")
	_WORKER_PRELAUNCH_LAST_STAGE=""
	_WORKER_PRELAUNCH_LAST_COMPLETED_STAGE=""
	_begin_worker_runtime_run
	local runtime=""
	local prompt_arg="$prompt" prompt_file_arg="" claude_stdin_file="" force_file_transport=0
	local provider="" persisted_session="" metric_work_dir=""
	local -a cmd=()
	local prepare_status=0
	_record_run_attempt_stage pre_attempt_command_prepare
	_prepare_run_attempt_command || prepare_status=$?
	[[ "$prepare_status" -eq 0 ]] || return "$prepare_status"
	_record_run_attempt_stage post_attempt_command_prepare

	# GH#17549: Claim guard — verify a DISPATCH_CLAIM exists for this runner
	# before launching a worker for an issue. This prevents pulse LLMs from
	# bypassing dispatch_with_dedup() by calling headless-runtime-helper directly.
	# GH#17549: Export repo slug for _release_dispatch_claim on failure.
	# The claim guard was removed — it checked for DISPATCH_CLAIM nonce= comments
	# but dispatch_with_dedup posts "Dispatching worker" comments instead (GH#15317).
	# The mismatch caused the guard to reject every legitimate dispatch, creating
	# a claim→reject→release→reclaim loop. dispatch_with_dedup is the authoritative
	# dedup layer; a second check here adds no safety and causes false rejections.
	# GH#20542: DISPATCH_REPO_SLUG export moved to _cmd_run_prepare. Model
	# selection runs before it, so a selection failure releases the claim
	# before the export; _release_dispatch_claim then falls back to the
	# dispatcher-supplied WORKER_REPO_SLUG (GH#35684).

	local output_file="" exit_code_file="" exit_code=0 permission_request_file=""
	local start_ms=0 end_ms=0 duration_ms=0
	local resource_stop_file="" resource_result_file="" resource_sampler_pid=""
	local _metric_kill_reason=""
	local _t3077_watcher_pid="" _normalized_exit_info=""
	local _run_watchdog_hard_killed=0 _stall_killed_marker="" _rl_fast_sentinel=""
	prepare_status=0
	_record_run_attempt_stage pre_attempt_file_create
	_create_run_attempt_files || prepare_status=$?
	[[ "$prepare_status" -eq 0 ]] || return "$prepare_status"
	_record_run_attempt_stage post_attempt_file_create
	prepare_status=0
	_record_run_attempt_stage pre_attempt_context_configure
	_configure_run_attempt_context || prepare_status=$?
	[[ "$prepare_status" -eq 0 ]] || return "$prepare_status"
	_record_run_attempt_stage post_attempt_context_configure
	_record_run_attempt_stage pre_attempt_ownership_verify
	_HRW_OWNERSHIP_FENCE_OUTCOME=""
	if [[ "$role" == "worker" ]] && ! _hrw_verify_dispatch_ownership; then
		_WORKER_PRELAUNCH_FAILURE_REASON=$(_hrw_ownership_failure_reason)
		print_error "[lifecycle] runtime ownership fence stopped session=${session_key} before model invocation"
		return 85
	fi
	_record_run_attempt_stage post_attempt_ownership_verify
	_record_run_attempt_stage pre_attempt_observers_start
	_start_run_attempt_observers
	_record_run_attempt_stage post_attempt_observers_start
	_hrw_mark_runtime_launch_started "$session_key" "$runtime"
	_emit_verbose_checkpoint worker_started \
		"model=${selected_model} runtime=${runtime} fix_the_fixer=${_T3077_FIX_THE_FIXER:-0}"
	print_info "[lifecycle] worker_start session=$session_key model=$selected_model runtime=$runtime pid=$$"
	case "$runtime" in
	claude) _invoke_claude "$output_file" "$exit_code_file" "$work_dir" "${cmd[@]}" ;;
	agy | antigravity) _invoke_agy "$output_file" "$exit_code_file" "$work_dir" "${cmd[@]}" ;;
	*) _invoke_opencode "$output_file" "$exit_code_file" "${cmd[@]}" ;;
	esac
	_complete_run_attempt_invocation

	_retry_run_attempt_fresh_database || return $?

	# One fresh-session retry: "Session not found", or a V2 resume that exited
	# 1 with no activity (session_resume_failed, GH#42455).
	_retry_run_attempt_without_stale_session || return $?

	if [[ -f "$_rl_fast_sentinel" ]]; then
		local rate_limit_status=0
		_finish_run_attempt_rate_limit_fast || rate_limit_status=$?
		return "$rate_limit_status"
	fi

	local _metric_session_id="" _metric_output_file="" _metric_excerpt_candidate=""
	_append_run_attempt_diagnostics
	local handle_status=0
	_finish_run_attempt_result || handle_status=$?
	return "$handle_status"
}

# =============================================================================
# Run lifecycle — prepare, finish, retry, detach
# =============================================================================

#######################################
# _discover_actual_worktree_dir — find the worktree a worker actually used (t2982)
#
# Scans git worktree list --porcelain from the repo root of <work_dir> for a
# worktree whose branch ref matches gh-?<issue_number>. Used to fix Mode B/C
# worker misclassification (work_dir stuck on main after worker moved to own
# worktree or merged its PR).
#
# Args: $1=work_dir  $2=issue_number
# Echoes the discovered path if found and it is a directory; nothing otherwise.
# Always returns 0 — caller falls back to work_dir on empty output.
#######################################
_discover_actual_worktree_dir() {
	local work_dir="$1"
	local issue_n="$2"
	if [[ -z "$work_dir" || -z "$issue_n" ]]; then
		return 0
	fi
	local repo_root=""
	repo_root=$(git -C "$work_dir" rev-parse --show-toplevel 2>/dev/null) || repo_root="$work_dir"
	local found_path=""
	# Single-line awk keeps $2 refs inside the single-quote on the same line,
	# preventing the positional-param ratchet from flagging awk field refs.
	# shellcheck disable=SC2016
	found_path=$(git -C "$repo_root" worktree list --porcelain 2>/dev/null |
		awk -v n="$issue_n" '/^worktree / { p=$2 } /^branch / && $2 ~ "gh-?" n { print p; exit }')
	if [[ -n "$found_path" && -d "$found_path" ]]; then
		printf '%s' "$found_path"
	fi
	return 0
}

# =============================================================================
# OpenCode runtime lockfile drift (GH#32903)
# =============================================================================
# OpenCode rewrites tracked .opencode/package-lock.json / .opencode/bun.lock
# in every checkout to match the runner's @opencode-ai/* versions. That drift
# is runtime-owned only when stripping @opencode-ai/* versions, specs and
# integrity hashes makes the worktree file identical to the committed file.
# Anything else (other packages, added dependencies, staged edits) is treated
# as a real change and is never restored.

# Normalize @opencode-ai/* versions/specs/integrity in an npm lockfile.
_opencode_lockfile_normalize_npm() {
	local file="$1"
	jq -S '
		def strip:
			if type == "object" then
				with_entries(
					if (.key | test("^(node_modules/)?@opencode-ai/[^/]+$")) then
						if (.value | type) == "object" then
							.value |= del(.version, .resolved, .integrity)
						else .value = "@opencode-ai-spec" end
					else . end)
				| map_values(strip)
			elif type == "array" then map(strip)
			else . end;
		strip' "$file"
	return $?
}

# Normalize @opencode-ai/* versions/specs/integrity in a Bun text lockfile.
_opencode_lockfile_normalize_bun() {
	local file="$1"
	sed -E \
		-e 's#(@opencode-ai/[A-Za-z0-9._-]+)@[^"]*"#\1@V"#g' \
		-e 's#("@opencode-ai/[A-Za-z0-9._-]+": )"[^"]*"#\1"V"#g' \
		-e '/^[[:space:]]*"@opencode-ai\/[A-Za-z0-9._-]+": \[/ s#"sha(256|384|512)-[A-Za-z0-9+/=]+"#"H"#g' \
		"$file"
	return $?
}

# Classify one lockfile. Prints: clean | absent | runtime-only | preserved:<reason>
_opencode_lockfile_drift_classify() {
	local repo_dir="$1"
	local rel_path="$2"
	if ! git -C "$repo_dir" ls-files --error-unmatch -- "$rel_path" >/dev/null 2>&1; then
		printf 'absent\n'
		return 0
	fi
	if git -C "$repo_dir" diff --quiet -- "$rel_path" &&
		git -C "$repo_dir" diff --cached --quiet -- "$rel_path"; then
		printf 'clean\n'
		return 0
	fi
	if ! git -C "$repo_dir" diff --cached --quiet -- "$rel_path"; then
		printf 'preserved:staged-change\n'
		return 0
	fi
	[[ -f "${repo_dir}/${rel_path}" ]] || {
		printf 'preserved:deleted\n'
		return 0
	}
	local tmp_dir="" committed="" normalizer="_opencode_lockfile_normalize_bun"
	[[ "$rel_path" == *.json ]] && normalizer="_opencode_lockfile_normalize_npm"
	tmp_dir=$(mktemp -d) || return 1
	committed="${tmp_dir}/committed"
	local verdict="preserved:non-opencode-change"
	if git -C "$repo_dir" show ":${rel_path}" >"$committed" 2>/dev/null &&
		"$normalizer" "$committed" >"${tmp_dir}/a" 2>/dev/null &&
		"$normalizer" "${repo_dir}/${rel_path}" >"${tmp_dir}/b" 2>/dev/null &&
		cmp -s "${tmp_dir}/a" "${tmp_dir}/b"; then
		verdict="runtime-only"
	fi
	rm -rf "$tmp_dir"
	printf '%s\n' "$verdict"
	return 0
}

# Usage: opencode-lockfile-drift [--dir PATH] [--restore]
# Exit: 0 no ambiguous drift remains, 1 a lockfile change was preserved, 2 usage.
cmd_opencode_lockfile_drift() {
	local repo_dir="$PWD" restore=0
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		local value="${2:-}"
		case "$arg" in
		--dir)
			[[ -n "$value" ]] || {
				print_error "--dir requires a path"
				return 2
			}
			repo_dir="$value"
			shift 2
			;;
		--restore)
			restore=1
			shift
			;;
		*)
			print_error "Unknown option: $arg"
			return 2
			;;
		esac
	done
	repo_dir=$(git -C "$repo_dir" rev-parse --show-toplevel 2>/dev/null) || {
		print_error "not a git worktree: ${repo_dir}"
		return 2
	}
	local rel_path="" verdict="" status=0
	for rel_path in .opencode/package-lock.json .opencode/bun.lock; do
		verdict=$(_opencode_lockfile_drift_classify "$repo_dir" "$rel_path") || return 2
		if [[ "$verdict" == "runtime-only" && "$restore" -eq 1 ]]; then
			git -C "$repo_dir" checkout -- "$rel_path" || return 2
			verdict="restored"
		fi
		[[ "$verdict" == preserved:* ]] && status=1
		printf '%s\t%s\n' "$rel_path" "$verdict"
	done
	return "$status"
}

# =============================================================================
# Stall cap helper (GH#20681)
# =============================================================================

# =============================================================================
# Main run orchestrator
# =============================================================================

_worker_canary_soft_bypass_authorized() {
	local role="$1"
	local authorized_reason="${AIDEVOPS_WORKER_CANARY_SOFT_BYPASS_REASON:-}"
	[[ "$role" == "$HEADLESS_ROLE_WORKER" ]] || return 1
	# GH#36698: model_unavailable is soft only at the dispatcher, whose canary
	# backs off the rejected model before this worker reselects. A worker whose
	# own canary model is rejected must exit rather than run on that model.
	case "$authorized_reason" in
	inconclusive | overload | provider_error | rate_limit | timeout | transient) ;;
	*) return 1 ;;
	esac

	local state_dir="${STATE_DIR:-${HOME}/.aidevops/.agent-workspace/headless-runtime}"
	local observed_reason=""
	observed_reason=$(cat "${state_dir}/canary-last-fail.reason" 2>/dev/null || printf '%s' "")
	[[ "$observed_reason" == "$authorized_reason" ]] || return 1
	print_warning "[lifecycle] worker_canary_soft_bypass reason=${observed_reason} source=dispatcher-preflight pid=$$"
	return 0
}

_run_role_safe_canary() {
	local role="$1"
	local selected_model="$2"
	if [[ "$role" == "$HEADLESS_ROLE_TRIAGE" || "$role" == "$HEADLESS_ROLE_MODEL_REPLAY" ]] &&
		! _headless_private_workload_enabled; then
		print_info "[lifecycle] generic_canary_skipped role=$role boundary=public-triage pid=$$"
		return 0
	fi
	if _run_canary_test "$selected_model"; then
		return 0
	fi
	_worker_canary_soft_bypass_authorized "$role"
	return $?
}

cmd_run() {
	local role="worker"
	local session_key=""
	local work_dir=""
	local title=""
	local prompt=""
	local prompt_file=""
	local model_override=""
	local initial_model=""
	local tier_override=""
	local variant_override=""
	local agent_name=""
	local headless_runtime=""
	local _headless_runtime_explicit=0
	local detach=0
	local private_workload="${AIDEVOPS_PRIVATE_WORKLOAD:-0}"
	local private_profile_sha256=""
	local standalone_prompt=0
	local -a extra_args=()

	_parse_run_args "$@" || return 1
	_validate_run_args || return 1
	_validate_private_workload_args || return 1
	_validate_standalone_prompt_args || return 1
	_validate_model_replay_args || return 1
	local _cmd_run_stop=0 _cmd_run_return_status=1
	_prepare_cmd_run_environment "$@" || return $?
	[[ "$_cmd_run_stop" -eq 0 ]] || return "$_cmd_run_return_status"
	# Dynamically scoped into _cmd_run_finish for role-safe cleanup.
	local _CMD_RUN_ROLE="$role"
	if [[ "$role" == "worker" ]]; then
		# GH#23520: caller-local exports survive every extracted phase without
		# leaking worker authority after cmd_run returns.
		local _worker_session_origin
		_worker_session_origin="${AIDEVOPS_SESSION_ORIGIN:-worker}"
		local AIDEVOPS_SESSION_ORIGIN
		AIDEVOPS_SESSION_ORIGIN="$_worker_session_origin"
		export AIDEVOPS_SESSION_ORIGIN
		local _worker_headless_marker
		_worker_headless_marker="${AIDEVOPS_HEADLESS:-true}"
		local AIDEVOPS_HEADLESS
		AIDEVOPS_HEADLESS="$_worker_headless_marker"
		export AIDEVOPS_HEADLESS
		# GH#41835: bounded, overridable child test/build concurrency defaults;
		# build_sandbox_passthrough_csv passes these exact names to workers.
		_headless_configure_worker_tool_concurrency "$role"
	fi
	_prepare_cmd_run_worker_identity || return $?
	local selected_model=""
	_select_cmd_run_model || return $?

	_prepare_cmd_run_dispatch || return $?
	[[ "$_cmd_run_stop" -eq 0 ]] || return "$_cmd_run_return_status"
	_cmd_run_attempt_loop
	return $?
}

cmd_canary() {
	local role="worker"
	local model_override=""
	local initial_model=""
	local tier_name="standard"

	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--role)
			role="${2:-}"
			shift 2
			;;
		--model)
			model_override="${2:-}"
			shift 2
			;;
		--initial-model)
			initial_model="${2:-}"
			shift 2
			;;
		--tier)
			tier_name="${2:-standard}"
			shift 2
			;;
		*)
			print_error "Unknown option for canary: $arg"
			return 1
			;;
		esac
	done
	if [[ "$role" == "$HEADLESS_ROLE_MODEL_REPLAY" ]]; then
		print_error "The model-replay role is supported only by the run command"
		return 1
	fi
	tier_name=$(_normalize_headless_tier "$tier_name")

	# GH#38717: select exactly as the worker will (_select_cmd_run_model):
	# requested tier, adaptive mode, dispatcher pick as a same-tier preference.
	# A selection failure is not a probe failure; report it by exit code (75 =
	# every candidate backed off, 78 = no candidate configured) and leave
	# canary-last-fail* untouched, since that shared evidence describes the
	# last real probe, not this tier.
	local selected_model="" choose_exit=0
	selected_model=$(choose_model "$role" "$model_override" "$tier_name" "adaptive" "$initial_model") || choose_exit=$?
	if [[ "$choose_exit" -ne 0 ]]; then
		[[ "$choose_exit" -eq 75 ]] || choose_exit=78
		print_warning "[lifecycle] canary_model_selection_unavailable role=$role tier=$tier_name rc=$choose_exit"
		return "$choose_exit"
	fi
	local selected_provider=""
	selected_provider=$(extract_provider "$selected_model" 2>/dev/null || true)
	if declare -F _headless_agy_provider_is_agy >/dev/null 2>&1 && _headless_agy_provider_is_agy "$selected_provider"; then
		_headless_agy_canary "$selected_model" "$tier_name"
		return $?
	fi
	_enforce_opencode_version_pin || return $?
	_run_canary_test "$selected_model"
	return $?
}

# =============================================================================
# Help and main entry point
# =============================================================================

show_help() {
	cat <<'EOF'
headless-runtime-helper.sh - Model-aware headless runtime (OpenCode default, Claude/Antigravity CLI opt-in)

Usage:
  headless-runtime-helper.sh select [--role pulse|worker|triage] [--model provider/model]
  headless-runtime-helper.sh tier-coverage [--role pulse|worker|triage] [--tier simple|standard|thinking]...
  headless-runtime-helper.sh canary [--role pulse|worker|triage] [--model provider/model | --initial-model provider/model] [--tier simple|standard|thinking]
  headless-runtime-helper.sh run --role pulse|worker|triage|model-replay --session-key KEY --dir PATH --title TITLE (--prompt TEXT | --prompt-file FILE) [--model provider/model | --initial-model provider/model] [--tier simple|standard|thinking] [--variant NAME] [--agent NAME] [--runtime opencode|claude|agy] [--opencode-arg ARG] [--private-workload --private-profile-sha256 HASH] [--standalone-prompt] [--detach]
  headless-runtime-helper.sh backoff [status|set MODEL-OR-PROVIDER REASON [SECONDS]|clear MODEL-OR-PROVIDER]
  headless-runtime-helper.sh session [status|clear PROVIDER SESSION_KEY]
  headless-runtime-helper.sh metrics [--role pulse|worker|triage] [--hours N] [--model SUBSTRING] [--fast-threshold N]
  headless-runtime-helper.sh opencode-lockfile-drift [--dir PATH] [--restore]
  headless-runtime-helper.sh help

OpenCode lockfile drift (GH#32903):
  Classifies tracked .opencode/package-lock.json and .opencode/bun.lock changes.
  runtime-only = the only difference is @opencode-ai/* versions, specs, or
  integrity hashes; --restore checks out just those files. Any other change is
  reported as preserved:<reason>, left untouched, and exits 1.

Runtime selection:
  Default runtime is OpenCode. Use --runtime claude to dispatch via Claude CLI,
  or --runtime agy (alias antigravity) to dispatch via quota-checked Antigravity CLI
  (auto-balances across Gemini and third-party pools via AIDEVOPS_AGY_PROVIDER_GROUP=auto).
  Set AIDEVOPS_HEADLESS_AGY_FALLBACK=1 to fall back to agy when OpenCode providers are
  exhausted (exit 75; disabled under local-only policy, triage, and --private-workload).
  Claude CLI headless uses `claude -p` with --agent build-plus (auto-detected).

Private workloads:
  --private-workload is a fail-closed OpenCode mode for provider-approved protected data.
  It requires --role triage, explicit --model and --agent values, an exact
  --private-profile-sha256, and exactly one --opencode-arg --pure (on OpenCode V2,
  --opencode-arg --pure is translated into OPENCODE_PURE=1 + OPENCODE_DISABLE_DEFAULT_PLUGINS=1
  + --standalone, or callers may pass --opencode-arg --standalone directly). The model
  provider must also appear in AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST. It forbids
  detach and variants, requires the sandbox, prevents concurrent runs in the same
  private directory, suppresses transcript streaming and diagnostic excerpts,
  sanitizes activity evidence, and discards the isolated OpenCode session database
  after exit. V2 private profiles map V1 config keys (`agent`->`agents`,
  `permission`->`permissions`, `plugin`->`plugins`=[]) and place pinned local tools
  under `.opencode/plugins/` instead of `.opencode/tool/*.ts`.

Standalone prompts:
  --standalone-prompt declares a worker prompt that is not issue work, such as a
  scheduled report or review that mentions an issue number in prose. It skips only
  prompt-prose issue classification. It requires --role worker and refuses an
  issue-N session key, an "Issue #N" title, and WORKER_ISSUE_NUMBER or
  WORKER_WORKTREE_PATH. It never grants issue claim or worktree authority.

Detached logs (GH#34556):
  --detach writes the worker log to a new private file
  $AIDEVOPS_WORKSPACE_DIR/tmp/worker-<key>.log.<random> (default workspace
  ~/.aidevops/.agent-workspace) and prints "Detaching worker (log: <path>)"
  before spawning. Set AIDEVOPS_WORKSPACE_DIR to a caller-approved directory to
  relocate it; that is not a broad filesystem grant. An unusable root fails
  before launch with no host /tmp fallback. system-cleanup.sh ages these files.

Backoff granularity:
  Rate limits and provider errors are recorded per model (e.g. anthropic/claude-sonnet-5-5).
  Auth errors are recorded per provider (e.g. anthropic) since credentials are shared.
  This allows fallback from sonnet to opus when only sonnet is rate-limited.

Dedup guard (GH#6538):
  Each 'run' invocation acquires a PID lock file keyed by --session-key.
  If a live process already holds the lock, the second invocation exits
  immediately (exit 0) without spawning a worker. Stale locks are reclaimed
  on same-key acquisition and by bounded Pulse preflight maintenance.
  Lock files: $STATE_DIR/locks/<key>.pid

Defaults:
  Model list is derived from routing table + auth availability (GH#17769).
  Fallback: anthropic/claude-sonnet-5-5 if routing resolution fails.
  AIDEVOPS_HEADLESS_MODELS is deprecated — respected as override for one release cycle.
  AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST can restrict selection to providers like: openai
  AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST optionally overrides the allowlist for public --role triage only (never --private-workload, worker, or pulse).
  tier-coverage prints "<tier>\t<model>\t<reason>" per routing-table candidate:
  selectable, excluded_by_provider_allowlist, no_provider_auth,
  chatgpt_oauth_unsupported (structural), public_triage_oauth_unsupported (structural:
  Anthropic OAuth under pure public triage; only --role triage selection),
  oauth_pool_exhausted, backed_off (transient).
  AIDEVOPS_HEADLESS_VARIANT_STANDARD / AIDEVOPS_HEADLESS_VARIANT_THINKING can set tier defaults.
  GPT-5.5 standard-tier worker dispatch omits env-derived variants so OpenCode sends no explicit thinking override.
  AIDEVOPS_HEADLESS_VARIANT sets an OpenCode model variant (for example: high, xhigh).
  AIDEVOPS_HEADLESS_PULSE_VARIANT / AIDEVOPS_HEADLESS_WORKER_VARIANT override by role.
  AIDEVOPS_HEADLESS_APPEND_CONTRACT=0 disables worker /full-loop contract injection
  AIDEVOPS_HEADLESS_ARCHIVE_ON_COMPLETE=0 disables automatic reversible archiving of finished V2 headless sessions (GH#43212)
  Public triage uses capability-aware egress: a configured backend is required;
  without one, the mandatory no-tools isolated sandbox runs with explicit degraded telemetry.
  Set AIDEVOPS_WORKER_EGRESS_MODE=required to require a backend for every triage run.
  NOTE: opencode/* gateway models are NOT used — per-token billing is too expensive.
EOF
	return 0
}

main() {
	local command="${1:-help}"
	shift || true
	if [[ "$command" == "opencode-lockfile-drift" ]]; then
		# Pure git/worktree inspection: no runtime state DB side effects.
		cmd_opencode_lockfile_drift "$@"
		return $?
	fi
	if [[ "$command" == "retry-verification" ]]; then
		# Reuse loaded terminal predicates without starting another worker.
		# shellcheck source=./headless-runtime-verification-retry.sh
		source "${SCRIPT_DIR}/headless-runtime-verification-retry.sh"
		_hrv_drain
		return $?
	fi
	init_state_db
	case "$command" in
	select)
		cmd_select "$@"
		return $?
		;;
	tier-coverage)
		cmd_tier_coverage "$@"
		return $?
		;;
	run)
		cmd_run "$@"
		return $?
		;;
	canary)
		cmd_canary "$@"
		return $?
		;;
	backoff)
		cmd_backoff "$@"
		return $?
		;;
	session)
		cmd_session "$@"
		return $?
		;;
	metrics)
		cmd_metrics "$@"
		return $?
		;;
	passthrough-csv)
		# Print the sandbox passthrough CSV to stdout. Used by tests and
		# diagnostics to verify which env vars are included/excluded.
		build_sandbox_passthrough_csv
		return 0
		;;
	archive-sweep)
		local shared_db=""
		shared_db=$(_headless_shared_opencode_db)
		python3 "${SCRIPT_DIR}/lib/headless_v2_archive.py" sweep \
			--shared-db "$shared_db" --ledger-db "${STATE_DB:-}" "$@"
		return $?
		;;
	help | --help | -h)
		show_help
		return 0
		;;
	*)
		print_error "Unknown command: $command"
		show_help
		return 1
		;;
	esac
}

main "$@"
