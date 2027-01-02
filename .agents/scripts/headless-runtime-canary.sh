#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# aidevops Headless Runtime Canary Library -- Isolated Health Probes (GH#33448)
# =============================================================================
# Sourced by headless-runtime-lib.sh before the model library. The caller supplies
# shared-constants.sh, runtime helpers and canary constants; this library does not
# change shell options when sourced or initialize runtime state.
#
# Usage: source "${SCRIPT_DIR}/headless-runtime-canary.sh"

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_HEADLESS_RUNTIME_CANARY_LOADED:-}" ]] && return 0
_HEADLESS_RUNTIME_CANARY_LOADED=1

# Resolve sibling paths when sourced without the normal caller.
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

# Provide _model_routing_tables fallback before sourcing model-availability-custom-lib.sh
# so canary isolation shares the exact custom-provider schema and validation from GH#42627.
if ! declare -F _model_routing_tables >/dev/null 2>&1; then
	_model_routing_tables() {
		local active="" framework="${SCRIPT_DIR}/../configs/model-routing-table.json"
		if declare -F model_routing_table_path >/dev/null 2>&1; then
			active=$(model_routing_table_path 2>/dev/null) || active=""
		fi
		if [[ -n "$active" && -r "$active" ]]; then
			printf '%s\n' "$active"
		fi
		[[ "$framework" == "$active" || ! -r "$framework" ]] || printf '%s\n' "$framework"
		return 0
	}
fi
if [[ -f "${SCRIPT_DIR}/model-availability-custom-lib.sh" ]]; then
	# shellcheck source=./model-availability-custom-lib.sh
	# shellcheck disable=SC1091
	source "${SCRIPT_DIR}/model-availability-custom-lib.sh"
fi

# t3549/t3558: CPU/load/saturation must never gate dispatch. Load average
# inflates under uninterruptible IO waits, and CPU spikes are often caused by
# the pulse/runners themselves. The canary now always runs (modulo the
# existing negative cache and binary-validity checks) and timeout-class
# failures stay `timeout`; RAM/disk/provider/runtime checks are responsible
# for real launch blocking.
#
# This stub is retained for one release so existing callers and tests that
# invoke `_check_system_overload` continue to compile. It always returns
# success (0 = system OK, proceed). Remove in the release after t3549 ships.
_check_system_overload() {
	return 0
}

# t3558 (GH#22634): CPU saturation is advisory-only. Timeout-class canary
# exits classify as `timeout` regardless of load/CPU state so pulse/runner
# CPU spikes cannot lengthen dispatch backoff.
_classify_canary_failure_reason() {
	local output_file="$1"
	local exit_code="$2"
	local reason
	reason=$(classify_failure_reason "$output_file")
	case "$reason" in
		access_denied | auth_error | quota_exceeded | rate_limit | provider_error | model_unavailable)
			printf '%s' "$reason"
			return 0
			;;
	esac
	case "$exit_code" in
		124 | 137 | 142)
			printf '%s' "timeout"
			return 0
			;;
		126 | 127)
			printf '%s' "runtime_error"
			return 0
			;;
	esac
	if [[ "$reason" == "local_error" ]]; then
		local lowered=""
		lowered=$(_read_failure_output_lowercase "$output_file")
		if ! _classify_local_runtime_failure "$lowered" >/dev/null; then
			printf '%s' "inconclusive"
			return 0
		fi
	fi
	printf '%s' "local_error"
	return 0
}

_record_canary_provider_backoff() {
	local canary_model="$1"
	local canary_reason="$2"
	local canary_output="$3"
	case "$canary_reason" in
	# GH#36698: model_unavailable (entitlement rejection) backs off only the
	# probed model; record_provider_backoff keys it by model, not provider.
	access_denied | auth_error | quota_exceeded | rate_limit | provider_error | model_unavailable)
		local canary_provider
		canary_provider=$(extract_provider "$canary_model" 2>/dev/null || printf '%s' "")
		if [[ -n "$canary_provider" ]]; then
			record_provider_backoff "$canary_provider" "$canary_reason" "$canary_output" "$canary_model" || true
		fi
		;;
	*) ;;
	esac
	return 0
}

_canary_pass_cache_is_fresh() {
	local cache_file="$1"
	if [[ ! -f "$cache_file" ]]; then
		return 1
	fi
	local last_pass
	last_pass=$(cat "$cache_file" 2>/dev/null || echo "0")
	local now
	now=$(date +%s)
	local age=$((now - last_pass))
	if [[ "$age" -lt "$CANARY_CACHE_TTL_SECONDS" ]]; then
		return 0
	fi
	return 1
}

# Extract a bounded single-line, ANSI-stripped summary of the last non-empty
# canary output line for negative-cache diagnostics (GH#43965).
_canary_extract_failure_detail() {
	local canary_output="$1"
	local canary_model="${2:-}"
	local esc=$'\033'
	local line=""
	if [[ -f "$canary_output" ]]; then
		line=$(tr -d '\r' <"$canary_output" 2>/dev/null |
			LC_ALL=C sed -E "s/${esc}\[[0-9;?]*[[:alpha:]]//g" |
			tr '\t' ' ' |
			awk 'NF { last = $0 } END { print last }' 2>/dev/null || true)
	fi
	line=$(printf '%s' "$line" | LC_ALL=C tr -cd '[:print:]' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/[[:space:]]+/ /g')
	if [[ "${#line}" -gt 160 ]]; then
		line="${line:0:157}..."
	fi
	if [[ -n "$canary_model" && -n "$line" ]]; then
		printf 'model=%s, detail=%s' "$canary_model" "$line"
	elif [[ -n "$canary_model" ]]; then
		printf 'model=%s' "$canary_model"
	elif [[ -n "$line" ]]; then
		printf 'detail=%s' "$line"
	fi
	return 0
}

_canary_negative_cache_is_active() {
	local fail_cache_file="$1"
	local fail_reason_file="$2"
	local fail_detail_file="${fail_cache_file}.detail"
	if [[ "${AIDEVOPS_SKIP_CANARY_NEG_CACHE:-0}" == "1" ]] || [[ ! -f "$fail_cache_file" ]]; then
		return 1
	fi
	local last_fail
	local neg_now
	local neg_age
	local active_ttl
	local fail_reason
	local fail_detail=""
	last_fail=$(cat "$fail_cache_file" 2>/dev/null || echo "0")
	neg_now=$(date +%s)
	neg_age=$((neg_now - last_fail))
	fail_reason=$(cat "$fail_reason_file" 2>/dev/null || echo "transient")
	if [[ -f "$fail_detail_file" ]]; then
		fail_detail=$(head -n 1 "$fail_detail_file" 2>/dev/null || true)
	fi
	# GH#40765: model_unavailable is model-scoped and already backs off the
	# rejected model (selection skips it). A shared fail-fast would also fail
	# the canary of the same-tier fallback model that selection moved to.
	if [[ "$fail_reason" == "model_unavailable" ]]; then
		return 1
	fi
	# t2887/t3558: Structural failures retain a longer negative-cache TTL;
	# CPU/load overload is intentionally not a distinct TTL class.
	case "$fail_reason" in
	config_error) active_ttl="$CANARY_CONFIG_ERROR_TTL_SECONDS" ;;
	*) active_ttl="$CANARY_NEGATIVE_TTL_SECONDS" ;;
	esac
	if [[ "$last_fail" =~ ^[0-9]+$ ]] && [[ "$neg_age" -ge 0 ]] && [[ "$neg_age" -lt "$active_ttl" ]]; then
		if [[ -n "$fail_detail" ]]; then
			print_warning "Canary negative cache active (age=${neg_age}s, ttl=${active_ttl}s, reason=${fail_reason}, ${fail_detail}) — failing fast (t2814/t2887/t3210)"
		else
			print_warning "Canary negative cache active (age=${neg_age}s, ttl=${active_ttl}s, reason=${fail_reason}) — failing fast (t2814/t2887/t3210)"
		fi
		return 0
	fi
	return 1
}

_resolve_canary_opencode_binary() {
	local fail_cache_file="$1"
	local fail_reason_file="$2"
	_CANARY_EFFECTIVE_OPENCODE_BIN="${HEADLESS_OPENCODE_BIN:-$OPENCODE_BIN_DEFAULT}"
	local validate_rc=0
	_validate_opencode_binary "$_CANARY_EFFECTIVE_OPENCODE_BIN" || validate_rc=$?
	if [[ "$validate_rc" -eq 0 ]]; then
		return 0
	fi

	# GH#21003: reuse the version captured by binary validation.
	local wrong_version="${_VALIDATE_OC_VERSION:-<missing>}"
	local alt_bin=""
	if alt_bin=$(_find_alternative_opencode_binary); then
		print_warning "Canary: headless OpenCode binary='${_CANARY_EFFECTIVE_OPENCODE_BIN}' is invalid (version='${wrong_version}', rc=${validate_rc}) — falling back to '${alt_bin}' (t2887)"
		_CANARY_EFFECTIVE_OPENCODE_BIN="$alt_bin"
		HEADLESS_OPENCODE_BIN="$alt_bin"
		export OPENCODE_BIN="$alt_bin"
		return 0
	fi

	# Structural failure: stamp config_error so later attempts fail fast.
	print_warning "Canary: headless OpenCode binary='${_CANARY_EFFECTIVE_OPENCODE_BIN}' returns '${wrong_version}' (rc=${validate_rc}) — not anomalyco/opencode."
	print_warning "Canary: searched $(_opencode_fixed_candidate_dirs_for_warning) — no valid binary found."
	local package="opencode-ai"
	_headless_opencode_profile_is_v2 && package="@opencode/cli"
	print_warning "Canary: install with 'npm install -g ${package}' or set OPENCODE_BIN to a valid binary (t2887)."
	mkdir -p "${STATE_DIR}" 2>/dev/null || true
	date +%s >"$fail_cache_file" 2>/dev/null || true
	printf 'config_error\n' >"$fail_reason_file" 2>/dev/null || true
	printf 'detail=invalid opencode binary (%s, version=%s)\n' "$_CANARY_EFFECTIVE_OPENCODE_BIN" "$wrong_version" >"${fail_cache_file}.detail" 2>/dev/null || true
	return 1
}

_select_canary_model() {
	local canary_model="$1"
	if [[ -z "$canary_model" ]]; then
		while IFS= read -r canary_model; do
			[[ -n "$canary_model" ]] && break
		done < <(get_configured_models)
	fi
	if [[ -z "$canary_model" ]]; then
		canary_model="$DEFAULT_HEADLESS_MODELS"
	fi
	printf '%s' "$canary_model"
	return 0
}

# Confirm a keyed custom provider has a credential available in either the
# scoped auth.json or one of the declared routing-table key_env variables.
# #aidevops:trust-boundary — missing keyed credentials fail closed (GH#42647).
_canary_custom_provider_has_keyed_credential() {
	local provider="$1"
	local scoped_auth_file="$2"
	local key_vars="" var_name=""
	key_vars=$(_custom_provider_key_vars "$provider") || return 1
	[[ -n "$key_vars" ]] || return 1
	if [[ -f "$scoped_auth_file" ]] && command -v jq >/dev/null 2>&1 &&
		jq -e --arg p "$provider" 'has($p)' "$scoped_auth_file" >/dev/null 2>&1; then
		return 0
	fi
	local old_ifs="$IFS"
	IFS=','
	for var_name in $key_vars; do
		IFS="$old_ifs"
		if [[ -n "$var_name" && -n "${!var_name:-}" ]]; then
			return 0
		fi
	done
	IFS="$old_ifs"
	return 1
}

# Project only the selected declared custom provider's non-secret definition
# into the isolated canary opencode.json (GH#42647).
# Built-in providers and undeclared providers leave opencode.json untouched.
# Declared custom providers with malformed endpoints or missing keyed
# credentials fail closed (return 1).
_canary_merge_custom_provider_config() {
	local canary_model="$1"
	local provider="$2"
	local config_dir="$3"
	local data_dir="$4"

	declare -F _is_builtin_provider >/dev/null 2>&1 || return 0
	_is_builtin_provider "$provider" && return 0
	declare -F _custom_provider_config_json >/dev/null 2>&1 || return 0

	local entry=""
	if ! entry=$(_custom_provider_config_json "$provider"); then
		# Undeclared provider: never copy operator opencode.json entries.
		return 0
	fi

	local raw_endpoint="" validated_endpoint=""
	raw_endpoint=$(jq -r '(.endpoint | strings) // ""' <<<"$entry" 2>/dev/null || true)
	if ! validated_endpoint=$(_custom_provider_resolve_probe_url "$raw_endpoint"); then
		print_warning "Canary: declared custom provider '${provider}' has missing or invalid endpoint — failing closed (GH#42647)"
		return 1
	fi

	if ! _custom_provider_is_no_key "$provider"; then
		if ! _canary_custom_provider_has_keyed_credential "$provider" "${data_dir}/opencode/auth.json"; then
			print_warning "Canary: declared keyed custom provider '${provider}' has no available credential — failing closed (GH#42647)"
			return 1
		fi
	fi

	local model_id="${canary_model#*/}"
	if [[ -z "$model_id" || "$model_id" == "$canary_model" ]]; then
		print_warning "Canary: custom provider model '${canary_model}' lacks provider/model format — failing closed (GH#42647)"
		return 1
	fi

	local profile="v1"
	_headless_opencode_profile_is_v2 && profile="v2"
	local helper_py="${SCRIPT_DIR}/lib/canary_custom_provider_config.py"
	if [[ ! -f "$helper_py" ]]; then
		print_warning "Canary: custom provider config helper missing (${helper_py}) — failing closed (GH#42647)"
		return 1
	fi
	if ! python3 "$helper_py" \
		--profile "$profile" \
		--provider "$provider" \
		--model "$model_id" \
		--endpoint "$validated_endpoint" \
		--target "${config_dir}/opencode/opencode.json" 2>/dev/null; then
		print_warning "Canary: failed to project custom provider '${provider}' into isolated config — failing closed (GH#42647)"
		return 1
	fi
	return 0
}

#######################################
# Return 0 when a V2 canary DB already records OpenCode's one-time legacy
# auth.json import. Template validation accepts any non-empty migration
# ledger, so a seeded DB alone does not prove this (GH#43450).
# Args: $1 = DB path.
#######################################
_canary_db_has_legacy_import_marker() {
	local db="$1"
	local found=""
	declare -F _opencode_db_has_table >/dev/null 2>&1 || return 1
	declare -F sqlite3_readonly_with_timeout >/dev/null 2>&1 || return 1
	_opencode_db_has_table "$db" migration || return 1
	found=$(sqlite3_readonly_with_timeout "$db" \
		"${_HEADLESS_SQL_SELECT:-SELECT} 1 FROM main.migration WHERE id = '20260805200742_import_legacy_credentials' LIMIT 1;" 2>/dev/null) || return 1
	[[ "$found" == "1" ]] && return 0
	return 1
}

#######################################
# Seed the V2 canary database like a worker launch. The seeded DB is
# data-empty but carries the worker migration ledger, so OpenCode does not
# natively import a copied Anthropic OAuth entry (which the plugin would not
# shape as a Claude Code request). Args: $1 = data dir, $2 = provider.
#######################################
_seed_canary_v2_db() {
	local data_dir="$1"
	local provider="$2"
	local db="${data_dir}/opencode/opencode.db"
	local auth="${data_dir}/opencode/auth.json"
	local anthropic_provider="anthropic"
	local shared_db="" incomplete="no_template_or_shared_schema"
	if declare -F _seed_worker_db_from_schema_template >/dev/null 2>&1 &&
		_seed_worker_db_from_schema_template "$db"; then
		incomplete=""
	elif declare -F _shared_opencode_db_has_schema >/dev/null 2>&1 &&
		declare -F _headless_shared_opencode_db >/dev/null 2>&1 &&
		declare -F _initialize_worker_db_from_shared_schema_once >/dev/null 2>&1; then
		shared_db=$(_headless_shared_opencode_db)
		# One read-only pass over the shared DB. Unlike a worker launch, a
		# health probe never stores the worker schema template.
		if _shared_opencode_db_has_schema "$shared_db" &&
			_initialize_worker_db_from_shared_schema_once "$db" "$shared_db"; then
			incomplete=""
		else
			rm -f "$db" "${db}-wal" "${db}-shm" "${db}.init-err" 2>/dev/null || true
		fi
	fi
	if [[ -z "$incomplete" ]] && ! _canary_db_has_legacy_import_marker "$db"; then
		incomplete="missing_legacy_import_marker"
	fi
	if [[ -z "$incomplete" ]]; then
		if [[ -n "$provider" && "$provider" != "$anthropic_provider" ]]; then
			if declare -F _prepare_worker_v2_auth_import >/dev/null 2>&1; then
				_prepare_worker_v2_auth_import "$data_dir" "$provider" || true
			elif [[ "$provider" == "openai" ]] && declare -F _prepare_worker_openai_import >/dev/null 2>&1; then
				_prepare_worker_openai_import "$data_dir" || true
			fi
		fi
		return 0
	fi
	# OpenCode will run the import: never let it natively import Anthropic OAuth.
	if [[ "$provider" == "$anthropic_provider" && -f "$auth" ]] &&
		jq -e '.anthropic.type == "oauth"' "$auth" >/dev/null 2>&1; then
		rm -f "$auth"
	fi
	print_info "[lifecycle] canary_db_seed_incomplete reason=${incomplete} provider=${provider}"
	return 0
}

_prepare_canary_isolation() {
	local canary_model="$1"
	# A fresh data-empty DB (seeded below on V2 to mirror the worker migration
	# ledger) avoids opening a large shared opencode.db during the probe.
	local _canary_data_dir=""
	_canary_data_dir=$(mktemp -d "${TMPDIR:-/tmp}/aidevops-canary-db.XXXXXX")
	mkdir -p "${_canary_data_dir}/opencode"
	# Isolated config avoids stale global default_agent validation. Include the
	# aidevops plugin when present so OAuth follows the worker auth path.
	local _canary_config_dir=""
	_canary_config_dir=$(mktemp -d "${TMPDIR:-/tmp}/aidevops-canary-config.XXXXXX")
	mkdir -p "${_canary_config_dir}/opencode"
	local _canary_plugin_path
	local _canary_plugin_entry="index.mjs"
	local _canary_plugin_key="plugin"
	if _headless_opencode_profile_is_v2; then
		_canary_plugin_entry="v2-plugin"
		_canary_plugin_key="plugins"
	fi
	_canary_plugin_path="${AIDEVOPS_PLUGIN_INDEX:-${HOME}/.aidevops/agents/plugins/opencode-aidevops/${_canary_plugin_entry}}"
	local _canary_plugin_url=""
	if [[ -e "$_canary_plugin_path" ]]; then
		_canary_plugin_url=$(python3 -c 'import pathlib, sys; print(pathlib.Path(sys.argv[1]).absolute().as_uri())' "$_canary_plugin_path" 2>/dev/null || printf 'file://%s' "$_canary_plugin_path")
	fi
	jq -n --arg plugin_url "$_canary_plugin_url" --arg plugin_key "$_canary_plugin_key" \
		'{"$schema":"https://opencode.ai/config.json"} + (if $plugin_url == "" then {} else {($plugin_key): [$plugin_url]} end)' \
		>"${_canary_config_dir}/opencode/opencode.json"
	chmod 600 "${_canary_config_dir}/opencode/opencode.json" 2>/dev/null || true

	local _canary_default_provider="anthropic"
	local _canary_provider
	_canary_provider=$(extract_provider "$canary_model" 2>/dev/null || printf '%s' "$_canary_default_provider")
	[[ -n "$_canary_provider" ]] || _canary_provider="$_canary_default_provider"
	local _oc_auth=""
	if declare -F _headless_shared_opencode_auth_file >/dev/null 2>&1; then
		_oc_auth=$(_headless_shared_opencode_auth_file)
	else
		_oc_auth="${XDG_DATA_HOME:-$HOME/.local/share}/opencode/auth.json"
	fi
	if [[ -f "$_oc_auth" ]]; then
		copy_scoped_opencode_auth "$_oc_auth" "${_canary_data_dir}/opencode/auth.json" "$_canary_provider"
	fi
	# Mirror worker OAuth rotation before invoking OpenCode (t3362).
	if [[ -f "${_canary_data_dir}/opencode/auth.json" ]] && declare -F _maybe_rotate_isolated_auth >/dev/null 2>&1; then
		XDG_DATA_HOME="$_canary_data_dir" _maybe_rotate_isolated_auth \
			"${_canary_data_dir}/opencode/auth.json" "$_canary_provider" || true
	fi
	if _headless_opencode_profile_is_v2; then
		_seed_canary_v2_db "$_canary_data_dir" "$_canary_provider"
	fi

	_CANARY_DATA_DIR="$_canary_data_dir"
	_CANARY_CONFIG_DIR="$_canary_config_dir"
	# GH#42647: merge only the selected declared custom provider's non-secret
	# config after scoped auth is ready; fail closed on invalid/missing config.
	if ! _canary_merge_custom_provider_config "$canary_model" "$_canary_provider" \
		"$_canary_config_dir" "$_canary_data_dir"; then
		return 1
	fi
	return 0
}

_execute_canary_probe() {
	local _effective_opencode_bin="$1"
	local canary_model="$2"
	local canary_output="$3"
	local _canary_config_dir="$4"
	local _canary_data_dir="$5"
	local canary_attach_args=()
	local _canary_server_info=""
	if ! _headless_opencode_profile_is_v2 && _canary_server_info=$(_detect_opencode_server); then
		local _canary_url
		local _canary_pass
		_canary_url=$(echo "$_canary_server_info" | head -1)
		_canary_pass=$(echo "$_canary_server_info" | tail -1)
		canary_attach_args=(--attach "$_canary_url" --password "$_canary_pass")
	fi
	local -a canary_run_args=(run "What is two plus two? Answer with the single word: Four" \
		-m "$canary_model")
	if _headless_opencode_profile_is_v2; then
		# The V2 plugin replaces host `build` with its default Build+ primary;
		# without canonical agents the host default remains. Omitting --agent
		# probes whichever default primary the worker runtime actually has.
		canary_run_args+=(--standalone)
	else
		canary_run_args+=(--agent build --dir "${HOME}")
		if [[ ${#canary_attach_args[@]} -gt 0 ]]; then
			canary_run_args+=("${canary_attach_args[@]}")
		fi
	fi

	# Prefer process-group-aware coreutils timeout; perl is the last resort.
	local _canary_timeout_cmd=()
	if command -v timeout >/dev/null 2>&1; then
		_canary_timeout_cmd=(timeout --kill-after=5s "${CANARY_TIMEOUT_SECONDS}s")
	elif command -v gtimeout >/dev/null 2>&1; then
		_canary_timeout_cmd=(gtimeout --kill-after=5s "${CANARY_TIMEOUT_SECONDS}s")
	else
		_canary_timeout_cmd=(perl -e "alarm $CANARY_TIMEOUT_SECONDS; exec @ARGV" --)
	fi

	_CANARY_PROBE_EXIT=0
	local _canary_shell_dir="$PWD"
	_headless_opencode_profile_is_v2 && _canary_shell_dir="$HOME"
	(
		cd "$_canary_shell_dir" || exit 1
		if _headless_opencode_profile_is_v2; then
			export AIDEVOPS_OPENCODE_V2_CONFIG_HOME="$_canary_config_dir"
			export AIDEVOPS_OPENCODE_V2_DATA_HOME="$_canary_data_dir"
			export AIDEVOPS_OPENCODE_V2_CACHE_HOME="${_canary_data_dir}/cache"
			export AIDEVOPS_OPENCODE_V2_STATE_HOME="${_canary_data_dir}/state"
			unset AIDEVOPS_OPENCODE_V2_CONFIG_DIR AIDEVOPS_OPENCODE_V2_CONFIG
			# The pinned binary has no shim to replace inherited V1 paths.
			unset OPENCODE_CONFIG_DIR OPENCODE_CONFIG
			# GH#43493: one-shot V2 canary runs need no bundle file watchers.
			[[ -z "${OPENCODE_DISABLE_FILEWATCHER+x}" ]] && export OPENCODE_DISABLE_FILEWATCHER=1
		fi
		if declare -F _configure_opencode_models_path >/dev/null 2>&1; then
			_configure_opencode_models_path
		fi
		XDG_CONFIG_HOME="$_canary_config_dir" XDG_DATA_HOME="$_canary_data_dir" \
			AIDEVOPS_HEADLESS=1 \
			run_without_opencode_session_env "${_canary_timeout_cmd[@]}" \
			"$_effective_opencode_bin" "${canary_run_args[@]}"
	) >"$canary_output" 2>&1 || _CANARY_PROBE_EXIT=$?
	return 0
}

_cleanup_canary_isolation() {
	local canary_data_dir="$1"
	local canary_config_dir="$2"
	rm -rf "$canary_data_dir" 2>/dev/null || true
	rm -rf "$canary_config_dir" 2>/dev/null || true
	return 0
}

_canary_output_is_success() {
	local canary_output="$1"
	local cache_file="$2"
	local fail_cache_file="$3"
	local fail_reason_file="$4"
	local canary_exit="${5:-1}"
	[[ "$canary_exit" == "0" && -f "$canary_output" ]] || return 1

	# GH#43741: strip ANSI escapes, CRs, and OpenCode run header lines
	# (e.g. "> Build+ · grok-4.6") before matching so a digit in the model
	# name cannot satisfy the canary on empty or error output.
	local esc=$'\033'
	local answer_text=""
	answer_text=$(tr -d '\r' <"$canary_output" |
		sed -E "s/${esc}\[[0-9;?]*[[:alpha:]]//g" |
		grep -vE '^[[:space:]]*>[[:space:]]' || true)
	[[ -n "$answer_text" ]] || return 1

	# GH#43759: the prompt itself contains "Four". Require a complete answer
	# line, not the prompt, a diagnostic count or an arbitrary substring.
	local subject='((the[[:space:]]+)?answer|two[[:space:]]+plus[[:space:]]+two|2[[:space:]]*[+][[:space:]]*2)'
	local separator='([[:space:]]+(is|equals)[[:space:]]+|[[:space:]]*[:=][[:space:]]*)'
	local answer="[(\"'\`*]*(four|4)[)\"'\`*]*[.!]?"
	grep -Eiqx "[[:space:]]*(${subject}${separator})?${answer}[[:space:]]*" <<<"$answer_text" || return 1
	if declare -F classify_failure_reason >/dev/null 2>&1; then
		case "$(classify_failure_reason "$canary_output")" in
		access_denied | auth_error | quota_exceeded | rate_limit | provider_error | model_unavailable)
			return 1
			;;
		esac
	fi
	mkdir -p "${STATE_DIR}" 2>/dev/null || true
	date +%s >"$cache_file"
	rm -f "$fail_cache_file" 2>/dev/null || true
	rm -f "$fail_reason_file" 2>/dev/null || true
	rm -f "${fail_cache_file}.detail" 2>/dev/null || true
	rm -f "$canary_output"
	return 0
}

_record_canary_failure() {
	local canary_output="$1"
	local canary_exit="$2"
	local canary_model="$3"
	local fail_cache_file="$4"
	local fail_reason_file="$5"
	local fail_detail_file="${fail_cache_file}.detail"
	local oc_version="${_VALIDATE_OC_VERSION:-unknown}"
	print_warning "Canary test FAILED (exit=$canary_exit, model=$canary_model, opencode=$oc_version, timeout=${CANARY_TIMEOUT_SECONDS}s)"
	print_warning "Output (last 20 lines): $(tail -20 "$canary_output" 2>/dev/null || echo '<empty>')"
	local canary_reason
	canary_reason=$(_classify_canary_failure_reason "$canary_output" "$canary_exit")
	local canary_detail=""
	canary_detail=$(_canary_extract_failure_detail "$canary_output" "$canary_model")
	mkdir -p "${STATE_DIR}" 2>/dev/null || true
	date +%s >"$fail_cache_file" 2>/dev/null || true
	printf '%s\n' "$canary_reason" >"$fail_reason_file" 2>/dev/null || true
	if [[ -n "$canary_detail" ]]; then
		printf '%s\n' "$canary_detail" >"$fail_detail_file" 2>/dev/null || true
	else
		rm -f "$fail_detail_file" 2>/dev/null || true
	fi
	_record_canary_provider_backoff "$canary_model" "$canary_reason" "$canary_output"
	rm -f "$canary_output"
	return 0
}

_run_canary_test() {
	local requested_model="${1:-}"
	local requested_provider=""
	[[ "$requested_model" == */* ]] && requested_provider="${requested_model%%/*}"
	if declare -F _headless_agy_provider_is_agy >/dev/null 2>&1 && _headless_agy_provider_is_agy "$requested_provider"; then
		_headless_agy_canary "$requested_model" "${tier_override:-standard}"
		return $?
	fi
	local cache_file="${STATE_DIR}/canary-last-pass"
	local fail_cache_file="${STATE_DIR}/canary-last-fail"
	local fail_reason_file="${fail_cache_file}.reason"
	if _canary_pass_cache_is_fresh "$cache_file"; then
		return 0
	fi
	# t2814/t2887: fail fast while the reason-aware negative cache is active.
	if _canary_negative_cache_is_active "$fail_cache_file" "$fail_reason_file"; then
		return 1
	fi

	# t3558: no CPU/load/saturation preflight or sampling. This tests only
	# OpenCode/runtime/model health; other resource gates live elsewhere.
	if ! _resolve_canary_opencode_binary "$fail_cache_file" "$fail_reason_file"; then
		unset _CANARY_EFFECTIVE_OPENCODE_BIN
		return 1
	fi
	local _effective_opencode_bin="$_CANARY_EFFECTIVE_OPENCODE_BIN"
	unset _CANARY_EFFECTIVE_OPENCODE_BIN

	local canary_output
	canary_output=$(mktemp "${TMPDIR:-/tmp}/aidevops-canary.XXXXXX")
	local canary_model
	canary_model=$(_select_canary_model "$requested_model")
	if ! _prepare_canary_isolation "$canary_model"; then
		_cleanup_canary_isolation "${_CANARY_DATA_DIR:-}" "${_CANARY_CONFIG_DIR:-}"
		unset _CANARY_DATA_DIR _CANARY_CONFIG_DIR
		rm -f "$canary_output"
		return 1
	fi
	local _canary_data_dir="$_CANARY_DATA_DIR"
	local _canary_config_dir="$_CANARY_CONFIG_DIR"
	unset _CANARY_DATA_DIR _CANARY_CONFIG_DIR

	_execute_canary_probe "$_effective_opencode_bin" "$canary_model" "$canary_output" \
		"$_canary_config_dir" "$_canary_data_dir"
	local canary_exit="${_CANARY_PROBE_EXIT:-1}"
	unset _CANARY_PROBE_EXIT
	_cleanup_canary_isolation "$_canary_data_dir" "$_canary_config_dir"
	if _canary_output_is_success "$canary_output" "$cache_file" "$fail_cache_file" "$fail_reason_file" "$canary_exit"; then
		return 0
	fi

	_record_canary_failure "$canary_output" "$canary_exit" "$canary_model" \
		"$fail_cache_file" "$fail_reason_file"
	return 1
}
