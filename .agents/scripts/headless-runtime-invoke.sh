#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Headless Runtime OpenCode Invocation Helpers
# =============================================================================
# Focused phases used by headless-runtime-helper.sh::_invoke_opencode. The
# public orchestrator remains in the original file to preserve its complexity
# identity key; these helpers rely on Bash's established caller-scoped locals.
#
# Usage: source "${SCRIPT_DIR}/headless-runtime-invoke.sh"
# Part of aidevops framework: https://aidevops.sh

# These phases intentionally use caller-scoped orchestration locals.
# shellcheck disable=SC2154

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_HEADLESS_RUNTIME_INVOKE_LOADED:-}" ]] && return 0
_HEADLESS_RUNTIME_INVOKE_LOADED=1

if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_invoke_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_invoke_lib_path" == "${BASH_SOURCE[0]}" ]] && _invoke_lib_path="."
	SCRIPT_DIR="$(cd "$_invoke_lib_path" && pwd)"
	unset _invoke_lib_path
fi

# Record a non-secret exit-86 prelaunch/invocation guard cause into the excerpt,
# exit-code sentinel, and prelaunch reason so failures are classified instead of
# emitting classification=pending / local_runtime_error (GH#42428).
_invoke_opencode_fail_guard() {
	local guard_cause="$1"
	local message="$2"
	local excerpt_detail="${3:-$message}"
	local code="${4:-86}"
	print_error "$message"
	_WORKER_PRELAUNCH_FAILURE_REASON="$guard_cause"
	if [[ -n "${exit_code_file:-}" ]]; then
		printf '%s' "$code" >"$exit_code_file"
		printf '%s' "$guard_cause" >"${exit_code_file}.prelaunch_guard" 2>/dev/null || true
	fi
	if [[ -n "${output_file:-}" ]]; then
		printf '\n[WORKER_EXIT_DIAGNOSTICS] prelaunch_guard=%s exit_code=%s detail=%s\n' \
			"$guard_cause" "$code" "$excerpt_detail" >>"$output_file" 2>/dev/null || true
	fi
	return 0
}

# Resolve and validate the OpenCode executable against the effective profile
# from the worker's intended launch directory so relative paths like ./opencode
# cannot validate one file in the caller cwd and execute another in _invoke_work_dir.
_invoke_opencode_validate_binary_profile() {
	local _invoke_profile="v1"
	_headless_opencode_profile_is_v2 && _invoke_profile="v2"
	local _invoke_bin="${HEADLESS_OPENCODE_BIN:-${OPENCODE_BIN_DEFAULT:-}}"
	if [[ -n "${cmd[0]+x}" && -n "${cmd[0]}" ]]; then
		_invoke_bin="${cmd[0]}"
	fi
	if [[ -n "$_invoke_bin" && "$_invoke_bin" == */* && "$_invoke_bin" != /* ]]; then
		local _invoke_launch_dir="$PWD"
		if [[ "$_invoke_profile" == "v2" && -n "${_invoke_work_dir:-}" && -d "$_invoke_work_dir" ]]; then
			_invoke_launch_dir="$_invoke_work_dir"
		fi
		local _invoke_bin_dir=""
		local _invoke_bin_base="${_invoke_bin##*/}"
		if _invoke_bin_dir=$(cd "$_invoke_launch_dir" 2>/dev/null && cd -- "${_invoke_bin%/*}" 2>/dev/null && pwd -P); then
			_invoke_bin="${_invoke_bin_dir}/${_invoke_bin_base}"
		else
			_invoke_bin="${_invoke_launch_dir%/}/${_invoke_bin}"
		fi
	fi
	local _mismatch_detail=""
	# Native lifecycle callers can supply only _oc_cmd and no profile helper.
	# An empty OpenCode selection is fatal when rejected or checked by the matcher.
	if [[ -z "$_invoke_bin" && "${_HEADLESS_OPENCODE_BIN_MISMATCHED:-0}" == "1" ]]; then
		_mismatch_detail="No compatible OpenCode binary found for effective profile '${_invoke_profile}'"
	elif declare -F _headless_opencode_binary_matches_profile >/dev/null 2>&1; then
		local _invoke_bin_rc=0
		_headless_opencode_binary_matches_profile "$_invoke_bin" "$_invoke_profile" || _invoke_bin_rc=$?
		case "$_invoke_bin_rc" in
		0 | 2)
			# Bind the file probed here before the sandbox changes PATH or cwd.
			_invoke_bin="$_HEADLESS_OPENCODE_BIN_PATH"
			;;
		1) _mismatch_detail="OpenCode version '${_HEADLESS_OPENCODE_BIN_VERSION:-unknown}' does not match effective profile '${_invoke_profile}'" ;;
		*) _mismatch_detail="OpenCode executable unavailable for profile '${_invoke_profile}'; check the selected binary and installation" ;;
		esac
	fi
	# Preserve the launch-directory resolution even for rejected relative argv.
	if [[ -n "${cmd[0]:-}" ]]; then
		cmd[0]="$_invoke_bin"
	fi
	if [[ -n "$_mismatch_detail" ]]; then
		rm -f "${STATE_DIR:-${HOME}/.aidevops/.agent-workspace/headless-runtime}/canary-last-pass" 2>/dev/null || true
		_invoke_opencode_fail_guard "runtime_binary_profile_mismatch" \
			"$_mismatch_detail"
		return 1
	fi
	HEADLESS_OPENCODE_BIN="$_invoke_bin"
	# Pin the validated profile for the rest of this invocation so exporting
	# isolated XDG_DATA_HOME cannot re-probe V2 readiness and flip V1 -> V2
	# mid-launch (GH#42546).
	# shellcheck disable=SC2034 # Read by _headless_resolve_effective_opencode_profile in caller scope.
	_HEADLESS_INVOCATION_PINNED_PROFILE="$_invoke_profile"
	return 0
}

# Validate the invocation boundary and classify its trust mode.
# Uses caller-scoped output_file, exit_code_file, runtime_role, and mode flags.
_invoke_opencode_validate_context() {
	_HEADLESS_INVOCATION_PINNED_PROFILE=""
	if [[ -z "${_invoke_work_dir:-}" ]]; then
		print_error "Worker launch requires an explicit work directory"
		printf '%s' "75" >"$exit_code_file"
		return 1
	fi
	if _headless_opencode_profile_is_v2 &&
		declare -F _headless_v2_readiness_check >/dev/null 2>&1; then
		local _v2_ready_rc=0
		_headless_v2_readiness_check || _v2_ready_rc=$?
		if [[ "$_v2_ready_rc" -eq 2 ]]; then
			_invoke_opencode_fail_guard "runtime_profile_helper_incompatible" \
				"OpenCode runtime-profile helper is incompatible with this launcher (${_HEADLESS_V2_NOT_READY_REASON:-helper usage error})" \
				"opencode-runtime-profile.py rejected launcher flags (CLI/agents version skew)"
			return 1
		elif [[ "$_v2_ready_rc" -ne 0 ]]; then
			_invoke_opencode_fail_guard "runtime_profile_unconfigured" \
				"OpenCode V2 runtime profile is unconfigured (${_HEADLESS_V2_NOT_READY_REASON:-missing V2 auth or model})"
			return 1
		fi
	fi
	_invoke_opencode_validate_binary_profile || return 1
	if _headless_private_workload_enabled; then
		private_workload=1
		if [[ ! -f "$PRIVATE_OUTPUT_FILTER" ]] || ! command -v python3 >/dev/null 2>&1; then
			_invoke_opencode_fail_guard "private_output_filter_unavailable" \
				"Private workload output filter is unavailable"
			return 1
		fi
		if [[ ! -x "$SANDBOX_EXEC_HELPER" || "${AIDEVOPS_HEADLESS_SANDBOX_DISABLED:-}" == "1" ]]; then
			_invoke_opencode_fail_guard "private_sandbox_unavailable" \
				"Private workloads require the sandbox launcher"
			return 1
		fi
	fi
	if [[ "$runtime_role" == "$HEADLESS_ROLE_TRIAGE" ||
		"$runtime_role" == "$HEADLESS_ROLE_MODEL_REPLAY" ]] && [[ "$private_workload" -ne 1 ]]; then
		public_triage=1
	fi
	_WORKER_EXIT_CODE_FILE="$exit_code_file"
	# Finalization clears the active invocation pointer, but a later EXIT trap
	# still needs the completed attempt's wait-status and kill-site sentinels.
	_WORKER_LAST_EXIT_CODE_FILE="$exit_code_file"
	return 0
}

# Create and register the isolated OpenCode data directory.
_invoke_opencode_create_isolated_data() {
	[[ "${AIDEVOPS_HEADLESS_AUTH_ISOLATION:-1}" == "1" ]] || return 0
	if [[ "${runtime_role:-}" == "${HEADLESS_ROLE_MODEL_REPLAY:-model-replay}" &&
		-n "${AIDEVOPS_WORKER_PREWARM_DIR:-}" ]]; then
		_invoke_opencode_fail_guard "model_replay_prewarm_rejected" \
			"Model replay rejects inherited or pre-warmed runtime state"
		return 1
	fi
	if [[ -n "${AIDEVOPS_WORKER_PREWARM_DIR:-}" && -d "${AIDEVOPS_WORKER_PREWARM_DIR:-}" ]]; then
		isolated_data_dir="$AIDEVOPS_WORKER_PREWARM_DIR"
		isolated_data_precreated=1
		print_info "[lifecycle] opencode_warm_done dir=$isolated_data_dir (reusing pre-warmed dir) pid=$$"
	else
		isolated_data_dir=$(_create_headless_runtime_temp_dir "auth")
	fi
	if [[ -z "$isolated_data_dir" ]]; then
		_invoke_opencode_fail_guard "auth_isolation_storage_failed" \
			"Headless auth isolation could not create crash-resilient storage"
		return 1
	fi
	if [[ "$isolated_data_precreated" -eq 1 ]]; then
		_register_headless_runtime_temp_path "$isolated_data_dir"
	elif ! _register_headless_runtime_sensitive_temp_path "$isolated_data_dir"; then
		_invoke_opencode_fail_guard "auth_isolation_cleanup_failed" \
			"Headless auth isolation could not register crash-resilient cleanup"
		return 1
	fi
	mkdir -p "${isolated_data_dir}/opencode"
	return 0
}

# Copy only the selected credential into the isolated data directory.
_invoke_opencode_copy_isolated_auth() {
	[[ -n "$isolated_data_dir" ]] || return 0
	local source_auth_file="$OPENCODE_AUTH_FILE"
	if declare -F _headless_shared_opencode_auth_file >/dev/null 2>&1; then
		source_auth_file=$(_headless_shared_opencode_auth_file)
	fi
	if [[ -f "$source_auth_file" ]]; then
		if ! copy_scoped_opencode_auth "$source_auth_file" \
			"${isolated_data_dir}/opencode/auth.json" "${_invoke_provider:-}" \
			"$([[ "$public_triage" -eq 1 ]] && printf true || printf false)"; then
			_invoke_opencode_fail_guard "public_triage_auth_isolation_failed" \
				"Public triage could not isolate the selected provider credential"
			return 1
		fi
		if [[ "$public_triage" -eq 1 && -n "${_invoke_provider:-}" ]] &&
			jq -e --arg provider "$_invoke_provider" 'has($provider)' \
				"${isolated_data_dir}/opencode/auth.json" >/dev/null 2>&1; then
			public_triage_auth_ready=1
		fi
		# aidevops:trust-boundary — pure public triage cannot load the plugin
		# which implements Anthropic OAuth. Never treat a copied entry as usable
		# auth or silently fall back to an ambient credential for this entry.
		if [[ "$public_triage" -eq 1 && "${_invoke_provider:-}" == "anthropic" ]] &&
			jq -e '.anthropic.type == "oauth"' \
				"${isolated_data_dir}/opencode/auth.json" >/dev/null 2>&1; then
			_invoke_opencode_fail_guard "public_triage_anthropic_oauth_unsupported" \
				"Public triage provider authentication unavailable: Anthropic OAuth requires the plugin disabled by OPENCODE_PURE (Model not found)"
			return 1
		fi
	fi
	return 0
}

# Export isolated runtime paths and prepare continuation state.
_invoke_opencode_discard_failed_continuation() {
	local arg=""
	local skip_session_value=0
	local -a fresh_cmd=()

	for arg in "${cmd[@]}"; do
		if [[ "$skip_session_value" -eq 1 ]]; then
			skip_session_value=0
			continue
		fi
		case "$arg" in
		--session)
			skip_session_value=1
			;;
		--continue) ;;
		*)
			fresh_cmd+=("$arg")
			;;
		esac
	done
	cmd=("${fresh_cmd[@]}")
	clear_session_id "${_invoke_provider:-}" "${_invoke_session_key:-}"
	persisted_session=""
	_invoke_persisted_session=""
	_WORKER_PERSISTED_SESSION_ID=""
	return 0
}

_invoke_opencode_export_isolation() {
	[[ -n "$isolated_data_dir" ]] || return 0
	# GH#38587 / GH#43139: trusted workers keep uv tools/Python and caller
	# gopass locations; untrusted public triage and private workloads stay
	# fully inside their isolated roots.
	if [[ "$public_triage" -ne 1 && "$private_workload" -ne 1 ]] && command -v aidevops_export_user_tool_dirs >/dev/null 2>&1; then
		aidevops_export_user_tool_dirs
	fi
	export XDG_DATA_HOME="$isolated_data_dir"
	if [[ "$public_triage" -eq 1 ]]; then
		isolated_home_dir="${isolated_data_dir}/home"
		export XDG_CACHE_HOME="${isolated_data_dir}/cache"
		export XDG_CONFIG_HOME="${isolated_data_dir}/config"
		export XDG_STATE_HOME="${isolated_data_dir}/state"
		export OPENCODE_PURE=1
		export OPENCODE_DISABLE_EXTERNAL_SKILLS=1
		export OPENCODE_DISABLE_CLAUDE_CODE_SKILLS=1
		# #aidevops:trust-boundary: scope V2 route-policy allowlist to public triage only
		# (never widens --private-workload, worker, pulse, or model-replay runs).
		if [[ "$runtime_role" == "${HEADLESS_ROLE_TRIAGE:-triage}" && "$private_workload" -ne 1 && -n "${AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST:-}" ]]; then
			export AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="$AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST"
		fi
		mkdir -p "$isolated_home_dir" "$XDG_CACHE_HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME"
		chmod 700 "$isolated_home_dir" "$XDG_CACHE_HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME"
	fi
	if [[ "$private_workload" -eq 1 ]]; then
		export XDG_CACHE_HOME="${isolated_data_dir}/cache"
		export XDG_CONFIG_HOME="${isolated_data_dir}/config"
		export XDG_STATE_HOME="${isolated_data_dir}/state"
		if _headless_opencode_profile_is_v2; then
			export OPENCODE_PURE=1
			export OPENCODE_DISABLE_DEFAULT_PLUGINS=1
			export OPENCODE_DISABLE_EXTERNAL_SKILLS=1
			export OPENCODE_DISABLE_CLAUDE_CODE_SKILLS=1
		fi
		mkdir -p "$XDG_CACHE_HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME"
		chmod 700 "$XDG_CACHE_HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME"
	fi
	_WORKER_ISOLATED_DB_PATH="${isolated_data_dir}/opencode/opencode.db"
	print_info "[lifecycle] db_isolated dir=$isolated_data_dir pid=$$"
	if ! _headless_run_is_ephemeral "$runtime_role" && [[ ! -f "$_WORKER_ISOLATED_DB_PATH" ]]; then
		local shared_db=""
		shared_db=$(_headless_shared_opencode_db)
		if _headless_opencode_profile_is_v2 && ! _shared_opencode_db_has_schema "$shared_db" &&
			! _seed_worker_db_from_schema_template "$_WORKER_ISOLATED_DB_PATH"; then
			local skip_reason="v2_shared_db_absent"
			[[ -f "$shared_db" ]] && skip_reason="v2_shared_db_uninitialized"
			print_info "[lifecycle] db_schema_init_skipped reason=${skip_reason} dir=$isolated_data_dir pid=$$"
		elif [[ ! -f "$_WORKER_ISOLATED_DB_PATH" ]] &&
			! _initialize_worker_db_from_shared_schema "$_WORKER_ISOLATED_DB_PATH" "$shared_db"; then
			_invoke_opencode_fail_guard "worker_db_schema_init_failed" \
				"Worker database could not initialise from the shared OpenCode schema"
			return 1
		else
			print_info "[lifecycle] db_schema_initialized dir=$isolated_data_dir pid=$$"
		fi
	else
		_sync_worker_db_migration_metadata "$isolated_data_dir"
	fi
	if [[ -n "${_invoke_persisted_session:-}" ]]; then
		if _seed_worker_db_session_context "$isolated_data_dir" "$_invoke_persisted_session" "${_invoke_work_dir:-}"; then
			print_info "[lifecycle] db_seeded session=$_invoke_persisted_session pid=$$"
		else
			print_warning "[lifecycle] db_seed_failed session=$_invoke_persisted_session pid=$$"
			_invoke_opencode_discard_failed_continuation
			print_info "[lifecycle] db_seed_failed_fresh_session pid=$$"
		fi
	fi
	if [[ "$runtime_role" != "${HEADLESS_ROLE_MODEL_REPLAY:-model-replay}" &&
		-f "${isolated_data_dir}/opencode/auth.json" ]]; then
		_maybe_rotate_isolated_auth "${isolated_data_dir}/opencode/auth.json" "${_invoke_provider:-anthropic}"
		if [[ -n "${_invoke_provider:-}" && "${_invoke_provider:-}" != "anthropic" && "$public_triage" -ne 1 ]] && _headless_opencode_profile_is_v2; then
			_prepare_worker_v2_auth_import "$isolated_data_dir" "${_invoke_provider}" || {
				_invoke_opencode_fail_guard "worker_db_auth_import_failed" "Could not prepare isolated ${_invoke_provider} authentication"
				return 1
			}
		fi
	fi
	return 0
}

_invoke_opencode_prepare_isolation() {
	_invoke_opencode_create_isolated_data || return 1
	_invoke_opencode_copy_isolated_auth || return 1
	_invoke_opencode_export_isolation || return 1
	return 0
}

# GH#38491: OpenCode snapshot tracking stores full before/after file contents in
# each message's summary.diffs and re-emits them on every message.updated
# event. After a base merge one worker wrote 68 x 152 MiB events (10 GiB) to the
# shared DB. Workers never use undo/revert, so merge snapshot=false into the
# child's inline config (the private profile already sets it). Runs inside the
# launch subshell, so only the worker child sees it.
# Opt out with AIDEVOPS_WORKER_OPENCODE_SNAPSHOT=1.
_invoke_opencode_disable_snapshots() {
	local merged=""
	[[ "$private_workload" -ne 1 ]] || return 0
	[[ "${AIDEVOPS_WORKER_OPENCODE_SNAPSHOT:-0}" != "1" ]] || return 0
	if [[ -z "${OPENCODE_CONFIG_CONTENT:-}" ]]; then
		export OPENCODE_CONFIG_CONTENT='{"snapshot":false}'
		return 0
	fi
	if merged=$(jq -c '. + {snapshot: false}' <<<"$OPENCODE_CONFIG_CONTENT" 2>/dev/null) && [[ -n "$merged" ]]; then
		export OPENCODE_CONFIG_CONTENT="$merged"
		return 0
	fi
	print_warning "[lifecycle] snapshot_disable_skipped reason=unparseable_inline_config pid=$$"
	return 0
}

# t19376: OpenCode's native fff file index keeps a background watcher that
# re-runs a libgit2 status pass over the whole index on every file-event batch.
# In a ~50k-file worktree, installs and builds kept a worker at 0.7-0.9 cores
# with nothing but that loop on-CPU. Its grep also stops after a 1.5 s time
# budget, so a saturated host can silently truncate a worker's results.
# OPENCODE_DISABLE_FFF selects OpenCode's ripgrep backend instead: glob and
# grep run live on every call, and only the TUI fuzzy picker (unused headless)
# reads a startup file list. Runs inside the launch subshell like the snapshot
# switch above; the worker/pulse sandbox passes OPENCODE_* through. Private,
# triage and model-replay runs are skipped: build_sandbox_passthrough_csv keeps
# their reviewed allowlists, which would drop the flag. A value the caller
# already set wins. Opt out with AIDEVOPS_WORKER_OPENCODE_FFF=1.
_invoke_opencode_disable_fff() {
	[[ "$private_workload" -ne 1 && "$public_triage" -ne 1 ]] || return 0
	[[ "${AIDEVOPS_WORKER_OPENCODE_FFF:-0}" != "1" ]] || return 0
	[[ -z "${OPENCODE_DISABLE_FFF+x}" ]] || return 0
	export OPENCODE_DISABLE_FFF=1
	return 0
}

# GH#43493: one-shot headless OpenCode V2 runs use an immutable bundle and exit
# after one task; disabling file watchers avoids ~350 bundle watcher
# registrations per run and macOS fseventsd pressure (mirrors Buzz ACP GH#43457).
# Interactive shared-service TUIs are unaffected; any caller value wins.
_invoke_opencode_disable_filewatcher() {
	_headless_opencode_profile_is_v2 || return 0
	[[ -z "${OPENCODE_DISABLE_FILEWATCHER+x}" ]] || return 0
	export OPENCODE_DISABLE_FILEWATCHER=1
	return 0
}

# Linux pins execute the package binary directly, bypassing the opencode2 shim.
# Mirror its config and pool selection here, never the interactive data root.
# GH#42902: like the shim (tool-install.sh GH_CONFIG_DIR pin), keep native gh
# on the caller's auth location before XDG_CONFIG_HOME moves to the V2 root.
# Only worker/supervisor launches reach this; triage and private stay isolated.
_invoke_opencode_export_v2_profile() {
	local root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local pool="${AIDEVOPS_OAUTH_POOL_FILE:-${HOME}/.aidevops/oauth-pool.json}"
	local caller_config_home="${AIDEVOPS_CALLER_XDG_CONFIG_HOME:-${XDG_CONFIG_HOME:-${HOME}/.config}}"
	export GH_CONFIG_DIR="${GH_CONFIG_DIR:-${caller_config_home%/}/gh}"
	export XDG_CONFIG_HOME="${AIDEVOPS_OPENCODE_V2_CONFIG_HOME:-${root}/config}"
	export OPENCODE_CONFIG_DIR="${AIDEVOPS_OPENCODE_V2_CONFIG_DIR:-${XDG_CONFIG_HOME}/opencode}"
	export OPENCODE_CONFIG="${AIDEVOPS_OPENCODE_V2_CONFIG:-${OPENCODE_CONFIG_DIR}/opencode.json}"
	if [[ -n "${AIDEVOPS_OPENCODE_V2_ROOT:-}" || (! -f "$pool" && -f "${root}/auth/oauth-pool.json") ]]; then
		pool="${root}/auth/oauth-pool.json"
	fi
	export AIDEVOPS_OAUTH_POOL_FILE="${AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE:-$pool}"
	return 0
}

# Propagate isolated XDG paths to V2 shim overrides inside the launch subshell
# without mutating the parent shell's shared V2 DB resolution (GH#35902).
_invoke_opencode_export_v2_child_isolation() {
	_headless_opencode_profile_is_v2 || return 0
	if [[ "$public_triage" -ne 1 && "$private_workload" -ne 1 ]]; then
		_invoke_opencode_export_v2_profile
	fi
	[[ -n "${isolated_data_dir:-}" ]] || return 0
	export AIDEVOPS_OPENCODE_V2_DATA_HOME="$isolated_data_dir"
	if [[ "$public_triage" -eq 1 || "$private_workload" -eq 1 ]]; then
		export AIDEVOPS_OPENCODE_V2_CACHE_HOME="${isolated_data_dir}/cache"
		export AIDEVOPS_OPENCODE_V2_CONFIG_HOME="${isolated_data_dir}/config"
		export AIDEVOPS_OPENCODE_V2_STATE_HOME="${isolated_data_dir}/state"
		unset AIDEVOPS_OPENCODE_V2_CONFIG_DIR AIDEVOPS_OPENCODE_V2_CONFIG
	fi
	return 0
}

# GH#43214: OpenCode 2 has no `--pure` CLI flag on `opencode2 run` (fails with
# "Unrecognized flag: --pure"). Translate `--pure` on the V2 profile into the
# equivalent environment isolation (OPENCODE_PURE=1 + no default plugins/external
# skills) and strip `--pure` from argv; _invoke_opencode_ensure_v2_standalone
# then guarantees `--standalone` on `opencode2 run`.
_invoke_opencode_translate_v2_pure_flag() {
	_headless_opencode_profile_is_v2 || return 0
	local -a filtered=()
	local saw_pure=0
	local arg=""
	for arg in "${_oc_cmd[@]}"; do
		if [[ "$arg" == "--pure" ]]; then
			saw_pure=1
			continue
		fi
		filtered+=("$arg")
	done
	if [[ "$saw_pure" -eq 1 ]]; then
		_oc_cmd=("${filtered[@]}")
		export OPENCODE_PURE=1
		export OPENCODE_DISABLE_DEFAULT_PLUGINS=1
		export OPENCODE_DISABLE_EXTERNAL_SKILLS=1
		export OPENCODE_DISABLE_CLAUDE_CODE_SKILLS=1
	fi
	return 0
}

# Ensure headless V2 `opencode2 run` invocations always use a private standalone
# stdio server instead of attaching to the interactive background service.
_invoke_opencode_ensure_v2_standalone() {
	_headless_opencode_profile_is_v2 || return 0
	local arg=""
	for arg in "${_oc_cmd[@]}"; do
		case "$arg" in
		--standalone | --server | --server=*) return 0 ;;
		esac
	done
	local -a standalone_cmd=()
	local inserted=0
	for arg in "${_oc_cmd[@]}"; do
		standalone_cmd+=("$arg")
		if [[ "$arg" == "run" && "$inserted" -eq 0 ]]; then
			standalone_cmd+=("--standalone")
			inserted=1
		fi
	done
	_oc_cmd=("${standalone_cmd[@]}")
	return 0
}

# Build the child command and public-triage egress policy inside the subprocess.
_invoke_opencode_prepare_child_command() {
	if [[ "$public_triage" -eq 1 ]]; then
		if [[ -z "${_invoke_provider:-}" || -z "$isolated_home_dir" ]]; then
			print_error "Public triage requires a selected provider and isolated HOME"
			printf '%s' "126" >"$exit_code_file"
			return 126
		fi
		local requested_egress_mode="$egress_mode"
		if ! egress_mode="$(_resolve_public_triage_egress_mode \
			"$requested_egress_mode" "${AIDEVOPS_WORKER_EGRESS_BACKEND:-}")"; then
			print_error "Invalid public triage egress mode '${requested_egress_mode}'"
			printf '%s' "126" >"$exit_code_file"
			return 126
		fi
		if [[ "$requested_egress_mode" == "off" ]]; then
			print_warning "Public triage ignores egress mode off; effective mode=${egress_mode}"
		elif [[ "$egress_mode" == "$HEADLESS_EGRESS_MODE_AUTO" ]]; then
			if [[ "$runtime_role" == "${HEADLESS_ROLE_MODEL_REPLAY:-model-replay}" ]]; then
				print_warning "Model replay is using the explicit trusted-local posture without process-tree egress enforcement"
			else
				print_warning "Public triage whole-process egress backend unavailable; continuing with the no-tools isolated runtime (egress=logical-isolation)"
			fi
		fi
		egress_policy_profile="provider:${_invoke_provider}"
		sandbox_home_args=(--home-dir "$isolated_home_dir")
	fi
	_invoke_opencode_export_v2_child_isolation
	_invoke_opencode_disable_snapshots
	_invoke_opencode_disable_fff
	_invoke_opencode_disable_filewatcher
	if declare -F _configure_opencode_models_path >/dev/null 2>&1; then
		_configure_opencode_models_path
	fi
	_oc_cmd=("${cmd[@]}")
	_invoke_opencode_translate_v2_pure_flag
	_invoke_opencode_ensure_v2_standalone
	if [[ "${HEADLESS:-}" == "1" && "$private_workload" -ne 1 ]]; then
		local -a new_cmd=()
		local inserted=0
		local arg=""
		# OpenCode V1 accepts only uppercase levels; V2 accepts only lowercase.
		local log_level="WARN"
		if _headless_opencode_profile_is_v2; then
			log_level="warn"
		fi
		for arg in "${_oc_cmd[@]}"; do
			new_cmd+=("$arg")
			if [[ "$arg" == "run" && "$inserted" -eq 0 ]]; then
				new_cmd+=("--print-logs" "--log-level" "$log_level")
				inserted=1
			fi
		done
		_oc_cmd=("${new_cmd[@]}")
	fi
	return 0
}

# Execute one sandboxed command while preserving the child's pipeline status.
_invoke_opencode_run_sandboxed() {
	local passthrough_csv=""
	# This launcher-only hint is NOT added to the child's environment allowlist.
	# Protected workloads remain unobserved, but cannot bypass managed admission.
	local AIDEVOPS_LIFECYCLE_WORKTREE="${_invoke_work_dir:-}"
	export AIDEVOPS_LIFECYCLE_WORKTREE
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
	passthrough_csv="$(build_sandbox_passthrough_csv \
		"${_invoke_provider:-}" "$runtime_role" "$public_triage_auth_ready")"
	local -a sandbox_args=(run --timeout "$HEADLESS_SANDBOX_TIMEOUT_DEFAULT" --allow-secret-io)
	if [[ "$private_workload" -eq 1 ]]; then
		sandbox_args+=(--private-output)
	else
		sandbox_args+=(--stream-stdout)
	fi
	sandbox_args+=(--egress-mode "$egress_mode" --egress-policy-profile "$egress_policy_profile" --worker-id "$egress_worker_id")
	sandbox_args+=("${sandbox_home_args[@]}")
	[[ -z "$passthrough_csv" ]] || sandbox_args+=(--passthrough "$passthrough_csv")
	sandbox_args+=(-- "${_oc_cmd[@]}")
	if [[ "$private_workload" -eq 1 ]]; then
		run_without_opencode_session_env "$SANDBOX_EXEC_HELPER" "${sandbox_args[@]}" 2>&1 |
			python3 "$PRIVATE_OUTPUT_FILTER" >"$output_file" 2>/dev/null
		local -a private_pipeline_status=("${PIPESTATUS[@]}")
		if [[ "${private_pipeline_status[1]:-1}" -ne 0 ]]; then
			_invoke_opencode_fail_guard "private_output_filter_failed" \
				"Private workload output filter exited non-zero"
		else
			printf '%s' "${private_pipeline_status[0]:-1}" >"$exit_code_file"
		fi
	else
		run_without_opencode_session_env "$SANDBOX_EXEC_HELPER" "${sandbox_args[@]}" 2>&1 | tee "$output_file"
		printf '%s' "${PIPESTATUS[0]}" >"$exit_code_file"
	fi
	return 0
}

# Execute without privilege isolation only when the policy permits it.
_invoke_opencode_run_bare() {
	if [[ "$private_workload" -eq 1 ]]; then
		_invoke_opencode_fail_guard "private_sandbox_unavailable" \
			"Private workload sandbox became unavailable before launch"
		return 86
	fi
	if _headless_opencode_sandbox_required "$runtime_role" "$private_workload" "$egress_mode"; then
		if [[ "$public_triage" -eq 1 ]]; then
			print_error "Public triage requires the sandbox launcher for its isolated runtime"
		else
			print_error "Whole-process worker egress is required, but the sandbox launcher is disabled or unavailable"
		fi
		printf '%s' "126" >"$exit_code_file"
		return 126
	fi
	if [[ "${AIDEVOPS_HEADLESS_SANDBOX_DISABLED:-}" == "1" ]]; then
		print_info "AIDEVOPS_HEADLESS_SANDBOX_DISABLED=1 — using bare timeout (no privilege isolation) (GH#20146 audit)"
	fi
	# Observe only AFTER existing sandbox policy permits bare
	# execution. Never disable isolation to enable observation. The exec shim
	# records its own identity, not worker_pid (which belongs to a shell).
	# An absent worktree must not be interpreted as the current directory.
	if [[ -n "${_invoke_work_dir:-}" || -n "${AIDEVOPS_LIFECYCLE_GENERATION_ID:-}" || -n "${AIDEVOPS_LIFECYCLE_RUN_ID:-}" ]]; then
		local lifecycle_entry="${SCRIPT_DIR}/../worker-lifecycle/worker-launch.py"
		# shellcheck source=worker-lifecycle-state.sh
		source "${SCRIPT_DIR}/worker-lifecycle-state.sh"
		local lifecycle_status=0
		worker_lifecycle_prepare_launch "${_invoke_work_dir:-}" "$lifecycle_entry" "$private_workload" || lifecycle_status=$?
		if [[ "$lifecycle_status" -ne 0 ]]; then
			printf '%s' "$lifecycle_status" >"$exit_code_file"
			return "$lifecycle_status"
		fi
		_oc_cmd=(${WORKER_LIFECYCLE_PREFIX[@]+"${WORKER_LIFECYCLE_PREFIX[@]}"} "${_oc_cmd[@]}")
	fi
	run_without_opencode_session_env timeout "$HEADLESS_SANDBOX_TIMEOUT_DEFAULT" "${_oc_cmd[@]}" 2>&1 | tee "$output_file"
	printf '%s' "${PIPESTATUS[0]}" >"$exit_code_file"
	return 0
}

# Start the runtime subprocess and publish its PID to the caller scope.
_invoke_opencode_set_working_directory() {
	_headless_opencode_profile_is_v2 || return 0
	if [[ -z "${_invoke_work_dir:-}" || ! -d "$_invoke_work_dir" ]]; then
		_invoke_opencode_fail_guard "v2_launch_dir_unavailable" \
			"OpenCode V2 launch directory is unavailable: ${_invoke_work_dir:-<unset>}" \
			"OpenCode V2 launch directory is unavailable"
		return 86
	fi
	if ! cd "$_invoke_work_dir"; then
		_invoke_opencode_fail_guard "v2_launch_dir_unavailable" \
			"OpenCode V2 could not enter launch directory: $_invoke_work_dir" \
			"OpenCode V2 could not enter launch directory"
		return 86
	fi
	return 0
}

_invoke_opencode_launch_worker() {
	(
		set +e
		local egress_mode="${AIDEVOPS_WORKER_EGRESS_MODE:-auto}"
		local egress_worker_id="${AIDEVOPS_WORKER_ID:-${_invoke_session_key:-headless}}"
		local egress_policy_profile="default"
		local -a sandbox_home_args=()
		local -a _oc_cmd=()
		local prepare_status=0
		_invoke_opencode_set_working_directory || prepare_status=$?
		[[ "$prepare_status" -eq 0 ]] || exit "$prepare_status"
		_invoke_opencode_prepare_child_command || prepare_status=$?
		[[ "$prepare_status" -eq 0 ]] || exit "$prepare_status"
		if [[ -x "$SANDBOX_EXEC_HELPER" && "${AIDEVOPS_HEADLESS_SANDBOX_DISABLED:-}" != "1" ]]; then
			_invoke_opencode_run_sandboxed
		else
			local bare_status=0
			_invoke_opencode_run_bare || bare_status=$?
			[[ "$bare_status" -eq 0 ]] || exit "$bare_status"
		fi
		exit 0
	) &
	worker_pid=$!
	return 0
}

# Start the standalone activity watchdog and fast rate-limit monitor.
_invoke_opencode_start_monitors() {
	local watchdog_script="${SCRIPT_DIR}/worker-activity-watchdog.sh"
	local stall_timeout="${HEADLESS_ACTIVITY_TIMEOUT_SECONDS:-600}"
	[[ "$stall_timeout" =~ ^[0-9]+$ ]] || stall_timeout=600
	local phase1_timeout="${HEADLESS_PHASE1_TIMEOUT_SECONDS:-180}"
	[[ "$phase1_timeout" =~ ^[0-9]+$ ]] || phase1_timeout=180
	# GH#36700: report the effective backstop and where deferral decisions are
	# recorded, so an external per-attempt timeout can be compared with it.
	local hard_kill_seconds="${WORKER_STALL_HARD_KILL_SECONDS:-1500}"
	[[ "$hard_kill_seconds" =~ ^[0-9]+$ ]] || hard_kill_seconds=1500
	local active_cap_seconds="${WORKER_STALL_HARD_KILL_ACTIVE_SECONDS:-3000}"
	[[ "$active_cap_seconds" =~ ^[0-9]+$ ]] || active_cap_seconds=3000
	if [[ "$active_cap_seconds" -lt "$hard_kill_seconds" || "$active_cap_seconds" -eq 0 ]]; then
		active_cap_seconds="$hard_kill_seconds"
	fi
	local lifecycle_log="${WORKER_LIFECYCLE_LOG:-${HOME}/.aidevops/logs/pulse-dispatch.log}"
	if [[ -x "$watchdog_script" ]]; then
		nohup "$watchdog_script" \
			--output-file "$output_file" --worker-pid "$worker_pid" \
			--exit-code-file "$exit_code_file" --session-key "${_invoke_session_key:-}" \
			--repo-slug "${DISPATCH_REPO_SLUG:-}" --worktree-path "${_WORKER_WORKTREE_PATH:-}" \
			--stall-timeout "$stall_timeout" --phase1-timeout "$phase1_timeout" \
			--worker-db "${_WORKER_ISOLATED_DB_PATH:-}" \
			</dev/null >/dev/null 2>&1 &
		watchdog_pid=$!
		print_info "[lifecycle] activity_watchdog_started pid=$watchdog_pid worker=$worker_pid stall_timeout=${stall_timeout}s phase1=${phase1_timeout}s hard_kill=${hard_kill_seconds}s active_cap=${active_cap_seconds}s events=${exit_code_file}.watchdog_events lifecycle_log=${lifecycle_log}"
	else
		print_warning "[lifecycle] standalone watchdog not found at $watchdog_script — falling back to inline"
		_run_activity_watchdog "$output_file" "$worker_pid" "$exit_code_file" "$_invoke_session_key" &
		watchdog_pid=$!
	fi
	local rate_limit_window="${HEADLESS_RATE_LIMIT_DETECT_SECONDS:-30}"
	if [[ "$rate_limit_window" =~ ^[0-9]+$ && "$rate_limit_window" -gt 0 ]]; then
		_rl_monitor_pid=$(_launch_rate_limit_fast_monitor "$output_file" "$worker_pid" "$exit_code_file" "$rate_limit_window")
		print_info "[lifecycle] rate_limit_fast_monitor_started pid=${_rl_monitor_pid:-none} worker=$worker_pid window=${rate_limit_window}s"
	fi
	_invoke_opencode_start_lease_renewer
	return 0
}

# GH#41626: the local ready ledger lease expires after the ready TTL, but a
# healthy worker may run longer; check-issue, cmd_expire and the orphan reaper
# then treat it as gone and the reaper kills it. Renew it about every TTL/2
# while this worker PID lives. The ledger only extends an active lease for the
# same token, so a dead, terminal or replaced owner is never revived. The
# GitHub DISPATCH_LEASE comment is intentionally not renewed (no API writes).
_invoke_opencode_start_lease_renewer() {
	local session_key="${_invoke_session_key:-}"
	local ledger_helper="${SCRIPT_DIR}/dispatch-ledger-helper.sh"
	[[ -n "${AIDEVOPS_DISPATCH_LEASE_TOKEN:-}" && -n "${WORKER_ISSUE_NUMBER:-}" ]] || return 0
	[[ -n "$session_key" && "$worker_pid" =~ ^[0-9]+$ && -x "$ledger_helper" ]] || return 0
	local ttl="${AIDEVOPS_DISPATCH_READY_LEASE_TTL:-7200}"
	[[ "$ttl" =~ ^[0-9]+$ && "$ttl" -ge 60 ]] || ttl=7200
	local interval=$((ttl / 2))
	(
		set +e
		local waited=0 poll=15
		while kill -0 "$worker_pid" 2>/dev/null; do
			sleep "$poll"
			waited=$((waited + poll))
			[[ "$waited" -ge "$interval" ]] || continue
			waited=0
			kill -0 "$worker_pid" 2>/dev/null || break
			"$ledger_helper" renew --session-key "$session_key" \
				--lease-token "$AIDEVOPS_DISPATCH_LEASE_TOKEN" --lease-ttl "$ttl" >/dev/null 2>&1 || true
		done
		exit 0
	) &
	_lease_renew_pid=$!
	print_info "[lifecycle] ready_lease_renewer_started pid=${_lease_renew_pid} worker=${worker_pid} interval=${interval}s"
	return 0
}

# Stop and reap both monitoring processes without allowing a stuck watchdog to
# hold the worker wrapper indefinitely.
_invoke_opencode_cleanup_monitors() {
	if [[ -n "$watchdog_pid" ]]; then
		kill "$watchdog_pid" 2>/dev/null || true
		local watchdog_wait_start watchdog_wait_elapsed
		watchdog_wait_start=$(date +%s)
		while kill -0 "$watchdog_pid" 2>/dev/null; do
			watchdog_wait_elapsed=$(($(date +%s) - watchdog_wait_start))
			if [[ "$watchdog_wait_elapsed" -gt 30 ]]; then
				print_warning "[lifecycle] watchdog_wait_timeout pid=$watchdog_pid elapsed=${watchdog_wait_elapsed}s — sending SIGKILL"
				kill -9 "$watchdog_pid" 2>/dev/null || true
				break
			fi
			sleep 1
		done
		wait "$watchdog_pid" 2>/dev/null || true
	fi
	print_info "[lifecycle] watchdog_cleaned pid=$watchdog_pid"
	_invoke_opencode_report_watchdog_events "${exit_code_file:-}"
	if [[ -n "${_rl_monitor_pid:-}" ]]; then
		kill "$_rl_monitor_pid" 2>/dev/null || true
		wait "$_rl_monitor_pid" 2>/dev/null || true
	fi
	if [[ -n "${_lease_renew_pid:-}" ]]; then
		kill "$_lease_renew_pid" 2>/dev/null || true
		wait "$_lease_renew_pid" 2>/dev/null || true
	fi
	return 0
}

# GH#36700: summarise the standalone watchdog's per-attempt decisions in the
# wrapper log once the watchdog has been reaped. Deferral reasons otherwise
# exist only in the shared lifecycle log. Reporting only; never changes the
# worker result.
_invoke_opencode_report_watchdog_events() {
	local exit_file="$1"
	local events_file="${exit_file}.watchdog_events"
	[[ -n "$exit_file" && -f "$events_file" ]] || return 0
	local deferrals="0" last_event=""
	deferrals=$(grep -c 'worker_stall_deferred' "$events_file" 2>/dev/null) || deferrals="0"
	last_event=$(tail -n 1 "$events_file" 2>/dev/null) || last_event=""
	print_info "[lifecycle] watchdog_summary deferrals=${deferrals} last_event=${last_event:-none}"
	return 0
}

readonly _HRI_TABLE_MESSAGE="message"
readonly _HRI_TABLE_SESSION_MESSAGE="session_message"

_headless_runtime_has_table() {
	local db_path="$1"
	local table_name="$2"
	local found=""
	found=$(sqlite3 "$db_path" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='${table_name}' LIMIT 1;" 2>/dev/null || true)
	[[ "$found" == "1" ]]
	return $?
}

_query_model_replay_runtime_evidence() {
	local runtime_db="$1"
	local msg_table="$_HRI_TABLE_MESSAGE"
	local role_clause="json_extract(data, '\$.role') = 'assistant'"
	if _headless_runtime_has_table "$runtime_db" "$_HRI_TABLE_SESSION_MESSAGE" && ! _headless_runtime_has_table "$runtime_db" "$_HRI_TABLE_MESSAGE"; then
		msg_table="$_HRI_TABLE_SESSION_MESSAGE"
		role_clause="type = 'assistant'"
	elif _headless_runtime_has_table "$runtime_db" "$_HRI_TABLE_SESSION_MESSAGE"; then
		local v2_rows=""
		v2_rows=$(sqlite3 "$runtime_db" "SELECT 1 FROM session_message WHERE type = 'assistant' LIMIT 1;" 2>/dev/null || true)
		if [[ "$v2_rows" == "1" ]]; then
			msg_table="$_HRI_TABLE_SESSION_MESSAGE"
			role_clause="type = 'assistant'"
		fi
	fi
	sqlite3 -separator $'\t' "$runtime_db" 2>/dev/null <<SQL
WITH observed AS (
  SELECT
    COALESCE(json_extract(data, '\$.providerID'),
             json_extract(data, '\$.model.providerID')) AS provider,
    COALESCE(json_extract(data, '\$.modelID'),
             json_extract(data, '\$.model.id'),
             json_extract(data, '\$.model.modelID')) AS model,
    COALESCE(json_extract(data, '\$.variant'),
             json_extract(data, '\$.model.variant'), '') AS variant,
    data,
    rowid AS sequence
  FROM ${msg_table}
  WHERE ${role_clause}
    AND COALESCE(json_extract(data, '\$.providerID'),
                 json_extract(data, '\$.model.providerID')) IS NOT NULL
    AND COALESCE(json_extract(data, '\$.modelID'),
                 json_extract(data, '\$.model.id'),
                 json_extract(data, '\$.model.modelID')) IS NOT NULL
), identities AS (
  SELECT DISTINCT provider || '/' || model AS identity
  FROM observed
  ORDER BY identity
), variants AS (
  SELECT DISTINCT variant
  FROM (
    SELECT COALESCE(json_extract(data, '\$.variant'),
                    json_extract(data, '\$.model.variant')) AS variant
    FROM observed
  )
  WHERE variant IS NOT NULL AND variant != ''
  ORDER BY variant
), usage AS (
  SELECT
    SUM(CASE WHEN json_type(data, '\$.tokens') = 'object' THEN 1 ELSE 0 END) AS usage_count,
    SUM(CASE WHEN json_type(data, '\$.tokens') = 'object' THEN
      CAST(COALESCE(
        json_extract(data, '\$.tokens.total'),
        COALESCE(json_extract(data, '\$.tokens.input'), 0)
          + COALESCE(json_extract(data, '\$.tokens.output'), 0)
          + COALESCE(json_extract(data, '\$.tokens.reasoning'), 0)
          + COALESCE(json_extract(data, '\$.tokens.cache.read'), 0)
          + COALESCE(json_extract(data, '\$.tokens.cache.write'), 0)
      ) AS INTEGER)
    ELSE 0 END) AS tokens_total,
    SUM(CASE
      WHEN json_type(data, '\$.cost') IN ('integer', 'real') THEN 1
      WHEN json_type(data, '\$.cost_usd') IN ('integer', 'real') THEN 1
      ELSE 0
    END) AS cost_count,
    SUM(CASE
      WHEN json_type(data, '\$.cost') IN ('integer', 'real') THEN json_extract(data, '\$.cost')
      WHEN json_type(data, '\$.cost_usd') IN ('integer', 'real') THEN json_extract(data, '\$.cost_usd')
      ELSE 0
    END) AS cost_usd
  FROM observed
)
SELECT (SELECT GROUP_CONCAT(identity, ',') FROM identities),
       COALESCE((SELECT GROUP_CONCAT(variant, ',') FROM variants), ''),
       (SELECT COUNT(*) FROM observed),
       COALESCE((SELECT usage_count FROM usage), 0),
       COALESCE((SELECT tokens_total FROM usage), 0),
       COALESCE((SELECT cost_count FROM usage), 0),
       COALESCE((SELECT cost_usd FROM usage), 0);
SQL
	return $?
}

# Capture request identity and complete usage before ephemeral state cleanup.
_capture_model_replay_runtime_evidence() {
	local isolated_dir="$1"
	local runtime_db="${isolated_dir}/opencode/opencode.db"
	local evidence=""
	local observed_model=""
	local observed_variant=""
	local request_count=""
	local usage_count=""
	local tokens_total=""
	local cost_count=""
	local cost_usd=""
	local model_list_pattern='^[a-z0-9][a-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._:/-]*(,[a-z0-9][a-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._:/-]*)*$'
	local variant_list_pattern='^$|^[a-z0-9][a-z0-9-]*(,[a-z0-9][a-z0-9-]*)*$'
	local decimal_pattern='^[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?$'

	_MODEL_REPLAY_OBSERVED_MODEL=""
	_MODEL_REPLAY_OBSERVED_VARIANT=""
	_MODEL_REPLAY_REQUEST_COUNT=""
	_MODEL_REPLAY_USAGE_COUNT=""
	_MODEL_REPLAY_TOKENS_TOTAL=""
	_MODEL_REPLAY_COST_COUNT=""
	_MODEL_REPLAY_COST_USD=""
	[[ "${runtime_role:-}" == "${HEADLESS_ROLE_MODEL_REPLAY:-model-replay}" ]] || return 0
	[[ -f "$runtime_db" && ! -L "$runtime_db" ]] || return 1
	command -v sqlite3 >/dev/null 2>&1 || return 1

	evidence=$(_query_model_replay_runtime_evidence "$runtime_db") || return 1
	IFS=$'\t' read -r observed_model observed_variant request_count usage_count \
		tokens_total cost_count cost_usd <<<"$evidence"
	if [[ ! "$observed_model" =~ $model_list_pattern ||
		! "$observed_variant" =~ $variant_list_pattern ||
		! "$request_count" =~ ^[1-9][0-9]*$ ||
		! "$usage_count" =~ ^[0-9]+$ ||
		! "$tokens_total" =~ ^[0-9]+$ ||
		! "$cost_count" =~ ^[0-9]+$ ||
		! "$cost_usd" =~ $decimal_pattern ||
		"$usage_count" -gt "$request_count" || "$cost_count" -gt "$request_count" ]]; then
		return 1
	fi
	_MODEL_REPLAY_OBSERVED_MODEL="$observed_model"
	_MODEL_REPLAY_OBSERVED_VARIANT="$observed_variant"
	_MODEL_REPLAY_REQUEST_COUNT="$request_count"
	_MODEL_REPLAY_USAGE_COUNT="$usage_count"
	[[ "$usage_count" -eq 0 ]] || _MODEL_REPLAY_TOKENS_TOTAL="$tokens_total"
	_MODEL_REPLAY_COST_COUNT="$cost_count"
	[[ "$cost_count" -eq 0 ]] || _MODEL_REPLAY_COST_USD="$cost_usd"
	return 0
}

# Capture worker usage before the isolated DB is merged/removed. Count each
# session once (including children), bounded to this attempt, using footer SQL.
_capture_worker_usage_tokens() {
	local isolated_dir="$1"
	local runtime_db="${isolated_dir}/opencode/opencode.db"
	_WORKER_USAGE_TOKENS_TOTAL=0
	[[ "${runtime_role:-}" == "${HEADLESS_ROLE_WORKER:-worker}" ]] || return 0
	[[ -f "$runtime_db" && ! -L "$runtime_db" ]] || return 0
	command -v sqlite3 >/dev/null 2>&1 || return 0
	local total sessions since_ms session_id
	# shellcheck source=gh-signature-helper-session.sh
	source "${SCRIPT_DIR}/gh-signature-helper-session.sh"
	since_ms=$(_worker_attempt_start_ms)
	if [[ -z "$since_ms" ]]; then
		print_warning "Worker usage capture skipped: attempt start boundary unavailable"
		return 0
	fi
	local msg_table="$_HRI_TABLE_MESSAGE"
	if _headless_runtime_has_table "$runtime_db" "$_HRI_TABLE_SESSION_MESSAGE" && ! _headless_runtime_has_table "$runtime_db" "$_HRI_TABLE_MESSAGE"; then
		msg_table="$_HRI_TABLE_SESSION_MESSAGE"
	fi
	if ! sessions=$(sqlite3 "$runtime_db" "SELECT DISTINCT session_id FROM ${msg_table};" 2>/dev/null); then
		print_warning "Worker usage capture failed: sqlite3 query error (attempt_start_ms=${since_ms:-unknown})"
		return 0
	fi
	if [[ "$msg_table" == "$_HRI_TABLE_SESSION_MESSAGE" ]]; then
		local since_filter=""
		[[ "$since_ms" =~ ^[0-9]+$ && "$since_ms" -gt 0 ]] && since_filter="AND time_created >= ${since_ms}"
		total=$(sqlite3 "$runtime_db" "
			SELECT COALESCE(SUM(COALESCE(
				NULLIF(json_extract(data, '\$.tokens.total'), 0),
				COALESCE(json_extract(data, '\$.tokens.input'), 0)
				+ COALESCE(json_extract(data, '\$.tokens.output'), 0)
				+ COALESCE(json_extract(data, '\$.tokens.reasoning'), 0)
				+ COALESCE(json_extract(data, '\$.tokens.cache.read'), 0)
				+ COALESCE(json_extract(data, '\$.tokens.cache.write'), 0)
			)), 0)
			FROM session_message
			WHERE json_type(data, '\$.tokens') = 'object' ${since_filter};
		" 2>/dev/null) || total=""
	else
		total=$(
			while IFS= read -r session_id; do
				[[ -n "$session_id" ]] || continue
				_sum_session_tokens_for_session "$runtime_db" "$session_id" "$since_ms"
			done <<<"$sessions" | jq -s 'add // 0' 2>/dev/null
		) || total=""
	fi
	if [[ "$total" =~ ^[0-9]+$ ]]; then
		_WORKER_USAGE_TOKENS_TOTAL="$total"
	else
		print_warning "Worker usage capture failed: non-numeric total (attempt_start_ms=${since_ms:-unknown})"
	fi
	return 0
}

_invoke_opencode_finalize_data() {
	_capture_worker_usage_tokens "${isolated_data_dir:-}"
	if [[ -n "$isolated_data_dir" && -d "$isolated_data_dir" ]]; then
		if [[ "$runtime_role" == "$HEADLESS_ROLE_MODEL_REPLAY" ]] &&
			! _capture_model_replay_runtime_evidence "$isolated_data_dir"; then
			print_warning "Model replay could not capture concrete runtime request evidence"
		fi
		if ! _finalize_isolated_runtime_data "$isolated_data_dir" "$runtime_role"; then
			if _headless_run_is_ephemeral "$runtime_role"; then
				_invoke_opencode_fail_guard "ephemeral_cleanup_failed" \
					"Isolated runtime data cleanup failed for role=$runtime_role"
			else
				print_error "Isolated runtime data cleanup failed for role=$runtime_role"
			fi
		fi
	fi
	_WORKER_EXIT_CODE_FILE=""
	print_info "[lifecycle] invoke_opencode_returning pid=$$"
	return 0
}
