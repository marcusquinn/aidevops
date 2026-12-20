#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Auto-Update Deploy Refusal Latch Sub-Library (GH#43134)
# =============================================================================
# Shared by auto-update-helper.sh and auto-update-helper-check.sh.
# Latches non-retryable exit-78 deploy refusals (e.g. source-access broker
# mismatch) keyed to a deterministic fingerprint so auto-update stops
# re-running setup.sh every tick until the broker, candidate, or active
# runtime actually changes.
#
# Usage: source "${SCRIPT_DIR}/auto-update-refusal-lib.sh"

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_AUTO_UPDATE_REFUSAL_LIB_LOADED:-}" ]] && return 0
_AUTO_UPDATE_REFUSAL_LIB_LOADED=1
[[ -z "${STATUS_DEPLOY_REFUSED+x}" ]] && readonly STATUS_DEPLOY_REFUSED="deploy_refused"
[[ -z "${STATUS_SUCCESS+x}" ]] && readonly STATUS_SUCCESS="success"
[[ -z "${STATUS_UP_TO_DATE+x}" ]] && readonly STATUS_UP_TO_DATE="up_to_date"
[[ -z "${_REFUSAL_KIND_BROKER+x}" ]] && readonly _REFUSAL_KIND_BROKER="broker"
[[ -z "${_REFUSAL_KIND_DEPLOY+x}" ]] && readonly _REFUSAL_KIND_DEPLOY="deploy"
[[ -z "${_REFUSAL_NONE+x}" ]] && readonly _REFUSAL_NONE="none"
[[ -z "${_REFUSAL_ACTION_UPDATE+x}" ]] && readonly _REFUSAL_ACTION_UPDATE="update"
[[ -z "${_REFUSAL_REMEDIATION_BROKER+x}" ]] && readonly _REFUSAL_REMEDIATION_BROKER="aidevops setup --scope source-access"

_deploy_refusal_sha256_file() {
	local file_path="$1"
	[[ -f "$file_path" && ! -L "$file_path" && -r "$file_path" ]] || {
		printf 'missing'
		return 0
	}
	if command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "$file_path" 2>/dev/null | awk '{print $1}'
	elif command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$file_path" 2>/dev/null | awk '{print $1}'
	elif command -v openssl >/dev/null 2>&1; then
		openssl dgst -sha256 "$file_path" 2>/dev/null | awk '{print $NF}'
	else
		printf 'unhashable'
	fi
	return 0
}

_deploy_refusal_hash_string() {
	local text="$1"
	if command -v shasum >/dev/null 2>&1; then
		printf '%s' "$text" | shasum -a 256 2>/dev/null | awk '{print $1}'
	elif command -v sha256sum >/dev/null 2>&1; then
		printf '%s' "$text" | sha256sum 2>/dev/null | awk '{print $1}'
	elif command -v openssl >/dev/null 2>&1; then
		printf '%s' "$text" | openssl dgst -sha256 2>/dev/null | awk '{print $NF}'
	else
		printf '%s' "$text"
	fi
	return 0
}

_deploy_refusal_broker_dir_hash() {
	local dir="$1"
	if [[ -L "$dir" ]]; then
		printf 'symlink'
		return 0
	fi
	if [[ ! -e "$dir" ]]; then
		printf 'absent'
		return 0
	fi
	if [[ ! -d "$dir" ]]; then
		printf 'not-dir'
		return 0
	fi
	local name="" digest="" payload=""
	for name in source-access-helper.py source_access_core.py source_access_documents.py; do
		digest=$(_deploy_refusal_sha256_file "${dir}/${name}")
		payload+="${name}=${digest};"
	done
	_deploy_refusal_hash_string "$payload"
	return 0
}

_deploy_refusal_remediation() {
	local reason="${1:-}"
	local lower=""
	lower=$(printf '%s' "$reason" | tr '[:upper:]' '[:lower:]')
	if [[ "$lower" == *source-access* || "$lower" == *broker* ]]; then
		printf '%s' "$_REFUSAL_REMEDIATION_BROKER"
	elif [[ "$lower" == *rollback* ]]; then
		printf 'aidevops runtime-bundle rollback --help'
	else
		printf 'aidevops auto-update status'
	fi
	return 0
}

_deploy_refusal_kind() {
	local reason="${1:-}"
	local lower=""
	local broker_dir="${AIDEVOPS_SOURCE_ACCESS_BROKER_DIR:-/etc/aidevops/source-access}"
	lower=$(printf '%s' "$reason" | tr '[:upper:]' '[:lower:]')
	if [[ "$lower" == *source-access* || "$lower" == *broker* ]] &&
		[[ -f "${INSTALL_DIR:-}/.agents/scripts/source-access-helper.py" ]] &&
		[[ -e "$broker_dir" || -L "$broker_dir" ]]; then
		printf '%s' "$_REFUSAL_KIND_BROKER"
	else
		printf '%s' "$_REFUSAL_KIND_DEPLOY"
	fi
	return 0
}

_deploy_refusal_fingerprint() {
	local kind="${1:-$_REFUSAL_KIND_DEPLOY}"
	local target_version="${2:-}"
	local broker_dir="${AIDEVOPS_SOURCE_ACCESS_BROKER_DIR:-/etc/aidevops/source-access}"
	local candidate_scripts="${INSTALL_DIR:-}/.agents/scripts"
	local active_scripts="${HOME}/.aidevops/agents/scripts"
	local broker_h="" candidate_h="" active_h=""

	broker_h=$(_deploy_refusal_broker_dir_hash "$broker_dir")
	candidate_h=$(_deploy_refusal_broker_dir_hash "$candidate_scripts")
	active_h=$(_deploy_refusal_broker_dir_hash "$active_scripts")
	if [[ "$kind" == "$_REFUSAL_KIND_BROKER" ]]; then
		printf '%s:%s:%s:%s' "$_REFUSAL_KIND_BROKER" "$broker_h" "$candidate_h" "$active_h"
		return 0
	fi

	local head_sha="$_REFUSAL_NONE" deployed_sha="$_REFUSAL_NONE" deployed_ver="$_REFUSAL_NONE"
	if [[ -n "${INSTALL_DIR:-}" && -d "${INSTALL_DIR}/.git" ]]; then
		head_sha=$(git -C "$INSTALL_DIR" rev-parse HEAD 2>/dev/null || printf '%s' "$_REFUSAL_NONE")
	fi
	if [[ -f "${HOME}/.aidevops/.deployed-sha" ]]; then
		deployed_sha=$(tr -d '[:space:]' <"${HOME}/.aidevops/.deployed-sha" 2>/dev/null || printf '%s' "$_REFUSAL_NONE")
	fi
	if [[ -f "${HOME}/.aidevops/agents/VERSION" ]]; then
		deployed_ver=$(tr -d '[:space:]' <"${HOME}/.aidevops/agents/VERSION" 2>/dev/null || printf '%s' "$_REFUSAL_NONE")
	fi
	printf '%s:%s:%s:%s:%s:%s' "$_REFUSAL_KIND_DEPLOY" "${target_version:-$_REFUSAL_NONE}" \
		"$head_sha" "$deployed_ver" "$deployed_sha" "$broker_h"
	return 0
}

_deploy_refusal_advisory_path() {
	if [[ -n "${AIDEVOPS_ADVISORIES_DIR:-}" ]]; then
		printf '%s/deploy-refused.advisory' "$AIDEVOPS_ADVISORIES_DIR"
		return 0
	fi
	# Write under $HOME/.aidevops/advisories only when STATE_FILE is scoped to
	# $HOME/.aidevops/, keeping tests that redirect STATE_FILE alone isolated.
	case "${STATE_FILE:-}" in
	"${HOME}/.aidevops/"*)
		printf '%s/.aidevops/advisories/deploy-refused.advisory' "$HOME"
		return 0
		;;
	esac
	return 1
}

_deploy_refusal_write_advisory() {
	local reason="${1:-}"
	local advisory_file="" advisories_dir="" tmp_file=""
	advisory_file=$(_deploy_refusal_advisory_path) || return 0
	advisories_dir="${advisory_file%/*}"
	[[ -n "$advisories_dir" && ! -L "$advisories_dir" ]] || return 0
	mkdir -p "$advisories_dir" 2>/dev/null || return 0
	[[ ! -L "$advisory_file" ]] || return 0
	local default_reason="Auto-update deployment was refused (exit 78); run '${_REFUSAL_REMEDIATION_BROKER}' in an attached terminal"
	reason="${reason:-$default_reason}"
	tmp_file=$(mktemp "${advisories_dir}/.deploy-refused.XXXXXX" 2>/dev/null) || return 0
	printf '[advisory:deploy-refused]\n[WARN] Auto-update deployment refused (exit 78): %s\n' "$reason" >"$tmp_file"
	mv -f "$tmp_file" "$advisory_file" 2>/dev/null || rm -f "$tmp_file" 2>/dev/null || true
	return 0
}

_deploy_refusal_clear_advisory() {
	local advisory_file=""
	advisory_file=$(_deploy_refusal_advisory_path) || return 0
	if [[ -f "$advisory_file" && ! -L "$advisory_file" ]]; then
		rm -f "$advisory_file" 2>/dev/null || true
	fi
	return 0
}

# GH#43395: path for scheduler-tick liveness, stored separately from STATE_FILE
# so lock-free concurrent skips can never race with or overwrite an active
# updater's state (including GH#43134 deploy_refused latches).
_auto_update_scheduler_tick_file() {
	[[ -n "${STATE_FILE:-}" ]] || return 1
	printf '%s-scheduler-tick.json\n' "${STATE_FILE%.json}"
	return 0
}

# GH#43395: record scheduler liveness when a scheduled check skips because
# another update or lock holder is active, writing atomically to a dedicated
# tick file so STATE_FILE (and any concurrent deploy_refused write) is untouched.
_auto_update_record_scheduler_tick() {
	local skip_reason="${1:-concurrent_update_running}"
	local tick_file=""
	tick_file=$(_auto_update_scheduler_tick_file) || return 0
	# #aidevops:trust-boundary: never follow a symlinked tick file.
	[[ ! -L "$tick_file" ]] || return 0
	command -v jq >/dev/null 2>&1 || return 0
	local tick_dir="${tick_file%/*}"
	[[ "$tick_dir" != "$tick_file" ]] && mkdir -p "$tick_dir" 2>/dev/null || true
	local ts="" tmp_tick=""
	ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	tmp_tick=$(mktemp "${tick_dir}/.scheduler-tick.XXXXXX" 2>/dev/null) || return 0
	if jq -n --arg ts "$ts" --arg reason "$skip_reason" \
		'{last_scheduler_tick: $ts, last_skip_reason: $reason}' \
		>"$tmp_tick" 2>/dev/null && [[ -s "$tmp_tick" ]]; then
		mv -f "$tmp_tick" "$tick_file" 2>/dev/null || rm -f "$tmp_tick"
	else
		rm -f "$tmp_tick"
	fi
	return 0
}

# GH#43395: clear a stale daemon-disabled.advisory once a healthy check (or
# concurrent-skip tick) runs while the scheduler daemon is loaded.
_auto_update_clear_daemon_disabled_advisory() {
	if declare -F _daemon_is_loaded >/dev/null 2>&1 && ! _daemon_is_loaded; then
		return 0
	fi
	local advisories_dir="${AIDEVOPS_ADVISORIES_DIR:-$HOME/.aidevops/advisories}"
	local advisory_file="${advisories_dir}/daemon-disabled.advisory"
	# #aidevops:trust-boundary: never follow or delete a symlinked advisory.
	if [[ -f "$advisory_file" && ! -L "$advisory_file" ]]; then
		rm -f "$advisory_file" 2>/dev/null || true
	fi
	return 0
}

# Shared implementation for update_state() in both auto-update-helper.sh and
# auto-update-helper-check.sh (GH#43134: keeps .deploy_refusal schema in parity).
_auto_update_write_state() {
	local action="$1"
	local version="${2:-}"
	local status="${3:-$STATUS_SUCCESS}"
	local reason="${4:-}"
	local fingerprint="${5:-}"
	local remediation=""
	remediation=$(_deploy_refusal_remediation "$reason")
	local timestamp
	timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

	if command -v jq &>/dev/null; then
		local tmp_state
		tmp_state=$(mktemp)
		trap 'rm -f "${tmp_state:-}"' RETURN

		if [[ -f "$STATE_FILE" ]]; then
			jq --arg action "$action" \
				--arg version "$version" \
				--arg status "$status" \
				--arg reason "$reason" \
				--arg remediation "$remediation" \
				--arg fingerprint "$fingerprint" \
				--arg ts "$timestamp" \
				--arg st_success "$STATUS_SUCCESS" \
				--arg st_up_to_date "$STATUS_UP_TO_DATE" \
				--arg st_refused "$STATUS_DEPLOY_REFUSED" \
				--arg act_update "$_REFUSAL_ACTION_UPDATE" \
				'. + {
                   last_action: $action,
                   last_version: $version,
                   last_status: $status,
                   last_reason: $reason,
                   last_timestamp: $ts
               } | if ($action == $act_update and $status == $st_success) or $status == $st_up_to_date then
                   (if $action == $act_update and $status == $st_success then
                       . + {last_update: $ts, last_update_version: $version}
                   else . end) | del(.deploy_refusal)
               elif $status == $st_refused then
                   . + {deploy_refusal: {
                       first_timestamp: (.deploy_refusal.first_timestamp // $ts),
                       count: ((.deploy_refusal.count // 0) + 1),
                       target_version: $version,
                       reason: $reason,
                       remediation: $remediation,
                       fingerprint: (if $fingerprint != "" then $fingerprint else (.deploy_refusal.fingerprint // "") end)
                   }}
               else . end' "$STATE_FILE" >"$tmp_state" 2>/dev/null && mv "$tmp_state" "$STATE_FILE"
		else
			jq -n --arg action "$action" \
				--arg version "$version" \
				--arg status "$status" \
				--arg reason "$reason" \
				--arg remediation "$remediation" \
				--arg fingerprint "$fingerprint" \
				--arg ts "$timestamp" \
				--arg st_refused "$STATUS_DEPLOY_REFUSED" \
				'{
                      enabled: true,
                      last_action: $action,
                      last_version: $version,
                      last_status: $status,
                      last_reason: $reason,
                      last_timestamp: $ts,
                      last_skill_check: null,
                      skill_updates_applied: 0
                  } | if $status == $st_refused then
                      . + {deploy_refusal: {
                          first_timestamp: $ts,
                          count: 1,
                          target_version: $version,
                          reason: $reason,
                          remediation: $remediation,
                          fingerprint: $fingerprint
                      }}
                  else . end' >"$STATE_FILE"
		fi
	fi
	if [[ ("$action" == "$_REFUSAL_ACTION_UPDATE" && "$status" == "$STATUS_SUCCESS") || "$status" == "$STATUS_UP_TO_DATE" ]]; then
		_deploy_refusal_clear_advisory
	fi
	return 0
}

# Handle a VERSION mismatch between repo and deployed agents, honouring any
# active exit-78 refusal latch before invoking setup.sh.
_auto_update_redeploy_stale_version() {
	local current="$1"
	local deployed_version="$2"
	if _deploy_refusal_is_latched "$current"; then
		return 0
	fi
	log_warn "Deployed agents stale ($deployed_version), re-deploying..."
	if _run_setup_ai_session_with_fallback "$current"; then
		local redeployed_version
		redeployed_version=$(cat "$HOME/.aidevops/agents/VERSION" 2>/dev/null || printf '%s' "$_REFUSAL_NONE")
		if [[ "$current" == "$redeployed_version" ]]; then
			log_info "Agents re-deployed successfully ($deployed_version -> $redeployed_version)"
			update_state "$_REFUSAL_ACTION_UPDATE" "$current" "$STATUS_SUCCESS"
		else
			log_error "Agent re-deploy incomplete: repo=$current, deployed=$redeployed_version"
		fi
	else
		log_error "setup.sh failed during stale-agent re-deploy (exit code: $?)"
	fi
	return 0
}

# Refresh heartbeat timestamp and target version on a latched tick without
# clobbering deploy_refused status, first_timestamp, count, or fingerprint.
_deploy_refusal_touch_latched_state() {
	local target_version="${1:-}"
	[[ -f "${STATE_FILE:-}" ]] || return 0
	command -v jq >/dev/null 2>&1 || return 0
	local ts="" tmp_state=""
	ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	tmp_state=$(mktemp) || return 0
	if jq --arg ver "$target_version" --arg ts "$ts" \
		'. + {last_action: "check", last_version: $ver, last_timestamp: $ts}
		 | if (.deploy_refusal | type) == "object" then
		     .deploy_refusal.target_version = $ver
		   else . end' "$STATE_FILE" >"$tmp_state" 2>/dev/null; then
		mv -f "$tmp_state" "$STATE_FILE" 2>/dev/null || rm -f "$tmp_state"
	else
		rm -f "$tmp_state"
	fi
	return 0
}

# Return 0 when a prior exit-78 refusal still matches the current broker and
# candidate fingerprint, skipping setup.sh and logging a single awaiting line.
# Return 1 when no latch applies or the underlying mismatch has changed.
_deploy_refusal_is_latched() {
	local target_version="${1:-}"
	[[ -f "${STATE_FILE:-}" ]] || return 1
	command -v jq >/dev/null 2>&1 || return 1

	local status="" stored_fp="" remediation=""
	status=$(jq -r '.last_status // ""' "$STATE_FILE" 2>/dev/null || true)
	[[ "$status" == "$STATUS_DEPLOY_REFUSED" ]] || return 1
	stored_fp=$(jq -r '.deploy_refusal.fingerprint // ""' "$STATE_FILE" 2>/dev/null || true)
	[[ -n "$stored_fp" ]] || return 1

	local kind="${stored_fp%%:*}"
	[[ "$kind" == "$_REFUSAL_KIND_BROKER" || "$kind" == "$_REFUSAL_KIND_DEPLOY" ]] || return 1
	local current_fp=""
	current_fp=$(_deploy_refusal_fingerprint "$kind" "$target_version")
	[[ -n "$current_fp" && "$stored_fp" == "$current_fp" ]] || return 1

	remediation=$(jq -r --arg fallback "$_REFUSAL_REMEDIATION_BROKER" \
		'.deploy_refusal.remediation // $fallback' "$STATE_FILE" 2>/dev/null || true)
	remediation="${remediation:-$_REFUSAL_REMEDIATION_BROKER}"
	_deploy_refusal_touch_latched_state "$target_version"
	if declare -F log_info >/dev/null 2>&1; then
		log_info "Deploy refused (awaiting operator: ${remediation}); skipping setup.sh"
	fi
	return 0
}
