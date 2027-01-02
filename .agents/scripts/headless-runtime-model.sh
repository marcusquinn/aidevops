#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# aidevops Headless Runtime Model — Model Choice & Cmd Builders (GH#19699)
# =============================================================================
# Model selection, session management, and CLI command construction functions
# extracted from headless-runtime-lib.sh to reduce file size.
#
# Covers two functional areas:
#   1. Model Choice  — configured model list derivation, ordered failover,
#                       tier downgrade, explicit model validation, session ID mgmt
#   2. Cmd Builders  — headless variant resolution, OpenCode server detection,
#                       opencode/claude CLI command assembly, completion signal
#                       detection in worker output
#
# Usage: source "${SCRIPT_DIR}/headless-runtime-model.sh"
#
# Dependencies:
#   - shared-constants.sh (print_error, print_info, print_warning)
#   - headless-runtime-lib.sh Section 1 functions (db_query, sql_escape, trim_spaces)
#   - headless-runtime-provider.sh (extract_provider, provider_auth_available,
#     provider_oauth_pool_available, model_backoff_active)
#   - worker-lifecycle-common.sh (resolve_model_tier)
#   - Constants from headless-runtime-helper.sh (OPENCODE_BIN_DEFAULT,
#     DEFAULT_HEADLESS_MODELS, SCRIPT_DIR)
#   - bash 3.2+, python3, jq, curl (optional)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_HEADLESS_RUNTIME_MODEL_LOADED:-}" ]] && return 0
readonly _HEADLESS_RUNTIME_MODEL_LOADED=1

# --- Model Choice ---

_normalize_headless_tier() {
	local tier="${1:-standard}"
	case "$tier" in
	simple | standard | thinking) printf '%s' "$tier" ;;
	*) printf '%s' "$tier" ;;
	esac
	return 0
}

# #aidevops:trust-boundary: AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST applies ONLY to
# public triage (role=triage without --private-workload). Private workloads,
# workers, pulse, and model-replay stay strictly governed by
# AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST.
_effective_provider_allowlist() {
	local selection_role="${1:-}"
	if [[ -n "${AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST:-}" ]] && _headless_public_triage_role "$selection_role"; then
		printf '%s' "$AIDEVOPS_TRIAGE_PROVIDER_ALLOWLIST"
		return 0
	fi
	printf '%s' "${AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST:-}"
	return 0
}

# Print routing-table tier candidates that pass the optional provider allowlist,
# before dispatch-time auth/OAuth-pool availability filtering. Callers use this
# to distinguish "configured but temporarily unavailable" from "not configured".
_allowlisted_tier_candidates() {
	local tier_name="$1"
	local selection_role="${2:-}"
	local allowlist_raw=""
	allowlist_raw=$(_effective_provider_allowlist "$selection_role")
	local -a allowlist=()
	local provider="" model="" allowed_provider="" allowed=false
	if [[ -n "$allowlist_raw" ]]; then
		IFS=',' read -r -a allowlist <<<"$allowlist_raw"
	fi
	while IFS= read -r model; do
		[[ -n "$model" ]] || continue
		provider=$(extract_provider "$model" 2>/dev/null || printf '%s' "")
		[[ -n "$provider" ]] || continue
		if [[ ${#allowlist[@]} -gt 0 ]]; then
			allowed=false
			for allowed_provider in "${allowlist[@]}"; do
				allowed_provider=$(trim_spaces "$allowed_provider")
				if [[ "$allowed_provider" == "$provider" ]]; then
					allowed=true
					break
				fi
			done
			[[ "$allowed" == "true" ]] || continue
		fi
		printf '%s\n' "$model"
	done < <(model_tier_candidates "$tier_name" 2>/dev/null || true)
	return 0
}

# Return success when the tier has allowlisted candidates, even if every one is
# currently filtered by auth/OAuth-pool availability (GH#35684).
_tier_has_allowlisted_candidates() {
	local tier_name=""
	tier_name=$(_normalize_headless_tier "${1:-standard}")
	local selection_role="${2:-}"
	[[ -n "$(_allowlisted_tier_candidates "$tier_name" "$selection_role")" ]] && return 0
	return 1
}

# GH#38901: print OpenAI model IDs that ChatGPT OAuth (Codex) auth rejects, one
# per line, only when OpenCode records OpenAI auth as OAuth. Mirrors
# model-availability-probe-lib.sh _chatgpt_oauth_denylist_check so worker
# same-tier fallback skips the models dispatch-time resolution already skips.
# The first routing table that defines the list wins (custom, then framework).
_headless_chatgpt_oauth_unsupported_ids() {
	local auth_file="${OPENCODE_AUTH_FILE:-${HOME}/.local/share/opencode/auth.json}"
	local table=""
	[[ -f "$auth_file" ]] || return 0
	command -v jq >/dev/null 2>&1 || return 0
	jq -e '.openai.type == "oauth"' "$auth_file" >/dev/null 2>&1 || return 0
	for table in "$(model_routing_table_path 2>/dev/null)" "$(model_routing_framework_table_path 2>/dev/null)"; do
		[[ -n "$table" && -r "$table" ]] || continue
		if jq -e '(.chatgpt_oauth_restrictions.openai_unsupported | type) == "array"' "$table" >/dev/null 2>&1; then
			jq -r '.chatgpt_oauth_restrictions.openai_unsupported[] | strings' "$table" 2>/dev/null || true
			return 0
		fi
	done
	return 0
}

# Return success when model_id matches a denied ID exactly or as a dated
# snapshot (<id>-YYYY-MM-DD).
_headless_model_id_denied() {
	local model_id="$1"
	local denied_ids="$2"
	local denied="" snapshot_pattern=""
	while IFS= read -r denied; do
		[[ -n "$denied" ]] || continue
		[[ "$model_id" != "$denied" ]] || return 0
		snapshot_pattern="^${denied//./\\.}-[0-9]{4}-[0-9]{2}-[0-9]{2}$"
		[[ ! "$model_id" =~ $snapshot_pattern ]] || return 0
	done <<<"$denied_ids"
	return 1
}

# GH#40416: public triage is role triage without --private-workload. The role
# comes from the selection call arguments, never from an inherited variable;
# only the runtime-owned private-workload switch is consulted, exactly as the
# launch path does.
_headless_public_triage_role() {
	local role="${1:-}"
	[[ "$role" == "triage" ]] || return 1
	if declare -F _headless_private_workload_enabled >/dev/null 2>&1 &&
		_headless_private_workload_enabled; then
		return 1
	fi
	return 0
}

# GH#40416: succeed when a candidate of <provider> cannot be authenticated by
# public triage. Pure public triage (OPENCODE_PURE=1) cannot load the plugin
# that implements Anthropic OAuth, so an Anthropic OAuth credential is a
# structural exclusion, like chatgpt_oauth_unsupported. Uses the same
# `.anthropic.type == "oauth"` test as _invoke_opencode_copy_isolated_auth in
# headless-runtime-invoke.sh, which stays as defence-in-depth
# (#aidevops:trust-boundary). Unreadable auth is not excluded here; the invoke
# guard still refuses it.
_headless_public_triage_oauth_unsupported() {
	local role="${1:-}"
	local provider="${2:-}"
	local auth_file="${OPENCODE_AUTH_FILE:-${HOME}/.local/share/opencode/auth.json}"
	[[ "$provider" == "anthropic" ]] || return 1
	_headless_public_triage_role "$role" || return 1
	[[ -f "$auth_file" ]] || return 1
	command -v jq >/dev/null 2>&1 || return 1
	jq -e '.anthropic.type == "oauth"' "$auth_file" >/dev/null 2>&1 || return 1
	return 0
}

# #aidevops:trust-boundary: agy* providers are cloud-hosted and unsupported for
# public triage, model-replay, private workloads, and local-only runtime policy.
# Prints the exclusion reason on stdout and returns 0 when blocked; returns 1 otherwise.
_headless_agy_exclusion_reason() {
	local role="${1:-}"
	local provider="${2:-}"
	if ! declare -F _headless_agy_provider_is_agy >/dev/null 2>&1 ||
		! _headless_agy_provider_is_agy "$provider"; then
		return 1
	fi
	if [[ "${_headless_runtime_explicit:-0}" == "1" ]] &&
		! _headless_runtime_is_agy "${headless_runtime:-}"; then
		printf '%s' "agy_runtime_pinned"
		return 0
	fi
	if [[ "$role" == "${HEADLESS_ROLE_TRIAGE:-triage}" || "$role" == "${HEADLESS_ROLE_MODEL_REPLAY:-model-replay}" ]]; then
		printf '%s' "agy_role_unsupported"
		return 0
	fi
	if declare -F _headless_private_workload_enabled >/dev/null 2>&1 &&
		_headless_private_workload_enabled; then
		printf '%s' "agy_cloud_blocked"
		return 0
	fi
	if declare -F vault_runtime_policy_bound >/dev/null 2>&1 &&
		vault_runtime_policy_bound; then
		printf '%s' "agy_cloud_blocked"
		return 0
	fi
	return 1
}

# Derive the headless model list from the routing table (GH#17769).
# Flow: routing table standard tier -> optional provider allowlist -> providers with
# usable auth at dispatch time -> ChatGPT OAuth denylist (GH#38901). This eliminates AIDEVOPS_HEADLESS_MODELS as a
# user-configurable env var while allowing temporary provider pinning via
# AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST.
# Optional $2 is the selection role: public triage also drops candidates it
# cannot authenticate (GH#40416).
get_configured_models() {
	local requested_tier="${1:-standard}"
	local selection_role="${2:-}"
	local tier_name
	tier_name=$(_normalize_headless_tier "$requested_tier")
	local -a models=()
	local provider model
	local oauth_denied_ids="" oauth_denied_loaded=false

	# Backward compatibility: if legacy env var is still set, log deprecation
	# warning but respect it as an override for one release cycle.
	if [[ -n "${AIDEVOPS_HEADLESS_MODELS:-}" ]]; then
		print_warning "AIDEVOPS_HEADLESS_MODELS is deprecated (v3.7+). Model routing is now automatic via pool + routing table. Remove this export from credentials.sh. Respecting override for this release cycle."
		local -a raw_models=()
		IFS=',' read -r -a raw_models <<<"$AIDEVOPS_HEADLESS_MODELS"
		for item in "${raw_models[@]}"; do
			item=$(trim_spaces "$item")
			[[ -z "$item" ]] && continue
			provider=$(extract_provider "$item" 2>/dev/null || printf '%s' "")
			[[ -z "$provider" ]] && continue
			if _headless_public_triage_oauth_unsupported "$selection_role" "$provider"; then
				continue
			fi
			if _headless_agy_exclusion_reason "$selection_role" "$provider" >/dev/null; then
				continue
			fi
			models+=("$item")
		done
		if [[ ${#models[@]} -gt 0 ]]; then
			printf '%s\n' "${models[@]}"
			return 0
		fi
	fi

	while IFS= read -r model; do
			[[ -z "$model" ]] && continue
			provider=$(extract_provider "$model" 2>/dev/null || printf '%s' "")
			[[ -z "$provider" ]] && continue

			if ! provider_auth_available "$provider"; then
				continue
			fi
			if ! provider_oauth_pool_available "$provider"; then
				continue
			fi
			if [[ "$provider" == "openai" ]]; then
				if [[ "$oauth_denied_loaded" == false ]]; then
					oauth_denied_ids=$(_headless_chatgpt_oauth_unsupported_ids)
					oauth_denied_loaded=true
				fi
				if [[ -n "$oauth_denied_ids" ]] && _headless_model_id_denied "${model#*/}" "$oauth_denied_ids"; then
					continue
				fi
			fi
			# GH#40416: public triage cannot authenticate Anthropic OAuth.
			if _headless_public_triage_oauth_unsupported "$selection_role" "$provider"; then
				continue
			fi
			# #aidevops:trust-boundary: agy* excluded for triage/model-replay/private/local-only.
			if _headless_agy_exclusion_reason "$selection_role" "$provider" >/dev/null; then
				continue
			fi

			models+=("$model")
	done < <(_allowlisted_tier_candidates "$tier_name" "$selection_role")

	# Local is a privacy boundary: an empty local tier means unavailable, never
	# permission to use the historical cloud fallback.
	if [[ "$tier_name" == "local" ]]; then
		return 0
	fi

	printf '%s\n' "${models[@]}"
	return 0
}

# GH#40140: classify every routing-table candidate of a tier with the filters
# selection applies, in the same order, so an unselectable tier names why
# instead of only "All configured models are currently backed off". Prints
# "<model>=<reason>" lines. Structural reasons persist until configuration
# changes: excluded_by_provider_allowlist, no_provider_auth,
# chatgpt_oauth_unsupported, public_triage_oauth_unsupported (GH#40416; only
# when the optional role $2 is public triage). Transient reasons clear on
# their own: oauth_pool_exhausted, backed_off. Otherwise: selectable.
# Read-only; the deprecated AIDEVOPS_HEADLESS_MODELS override is not classified.
tier_candidate_exclusion_reasons() {
	local tier_name=""
	tier_name=$(_normalize_headless_tier "${1:-standard}")
	local selection_role="${2:-}"
	local allowlisted="" model="" provider="" reason="" in_allowlist=false
	local agy_block_reason=""
	local oauth_denied_ids="" oauth_denied_loaded=false
	allowlisted=$'\n'"$(_allowlisted_tier_candidates "$tier_name" "$selection_role")"$'\n'
	while IFS= read -r model; do
		[[ -n "$model" ]] || continue
		provider=$(extract_provider "$model" 2>/dev/null || printf '%s' "")
		[[ -n "$provider" ]] || continue
		reason="selectable"
		# In-shell membership: no early-exit pipe reader under pipefail.
		in_allowlist=false
		[[ "$allowlisted" != *$'\n'"$model"$'\n'* ]] || in_allowlist=true
		if [[ "$in_allowlist" == false ]]; then
			reason="excluded_by_provider_allowlist"
		elif agy_block_reason=$(_headless_agy_exclusion_reason "$selection_role" "$provider"); then
			reason="$agy_block_reason"
		elif ! provider_auth_available "$provider"; then
			reason="no_provider_auth"
		elif ! provider_oauth_pool_available "$provider"; then
			reason="oauth_pool_exhausted"
		else
			# The ChatGPT OAuth denylist applies to the OpenAI provider only.
			if [[ "$provider" == "openai" ]]; then
				if [[ "$oauth_denied_loaded" == false ]]; then
					oauth_denied_ids=$(_headless_chatgpt_oauth_unsupported_ids)
					oauth_denied_loaded=true
				fi
				if [[ -n "$oauth_denied_ids" ]] &&
					_headless_model_id_denied "${model#*/}" "$oauth_denied_ids"; then
					reason="chatgpt_oauth_unsupported"
				fi
			fi
			if _headless_public_triage_oauth_unsupported "$selection_role" "$provider"; then
				reason="public_triage_oauth_unsupported"
			fi
			if [[ "$reason" == "selectable" ]] && model_backoff_active "$model" "$selection_role"; then
				reason="backed_off"
			fi
		fi
		printf '%s=%s\n' "$model" "$reason"
	done < <(model_tier_candidates "$tier_name" 2>/dev/null || true)
	return 0
}

# GH#40140: one parseable log line for an unselectable tier:
#   tier_selection_unavailable tier=<t> reasons=<model>=<reason>;...[ hint=...]
# The hint names configured candidates the provider allowlist excludes, the
# silent single-provider failure mode a stale allowlist creates.
tier_selection_unavailable_line() {
	local tier_name=""
	tier_name=$(_normalize_headless_tier "${1:-standard}")
	local selection_role="${2:-}"
	local line="" reasons="" excluded=""
	while IFS= read -r line; do
		[[ -n "$line" ]] || continue
		reasons+="${reasons:+;}${line}"
		if [[ "$line" == *=excluded_by_provider_allowlist ]]; then
			excluded+="${excluded:+,}${line%=*}"
		fi
	done < <(tier_candidate_exclusion_reasons "$tier_name" "$selection_role")
	local out="tier_selection_unavailable tier=${tier_name} reasons=${reasons:-none}"
	[[ -z "$excluded" ]] || out+=" hint=provider_allowlist_excludes:${excluded}"
	printf '%s\n' "$out"
	return 0
}

get_last_provider() {
	local role="$1"
	db_query "SELECT last_provider FROM provider_rotation WHERE role = '$(sql_escape "$role")';"
	return 0
}

set_last_provider() {
	local role="$1"
	local provider="$2"
	db_query "
INSERT INTO provider_rotation (role, last_provider, updated_at)
VALUES ('$(sql_escape "$role")', '$(sql_escape "$provider")', strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
ON CONFLICT(role) DO UPDATE SET
    last_provider = excluded.last_provider,
    updated_at = excluded.updated_at;
" >/dev/null
	return 0
}

_provider_session_repo_slug() {
	local repo_slug="${WORKER_REPO_SLUG:-${DISPATCH_REPO_SLUG:-${GITHUB_REPOSITORY:-}}}"
	repo_slug="${repo_slug#https://github.com/}"
	repo_slug="${repo_slug#git@github.com:}"
	repo_slug="${repo_slug%.git}"
	repo_slug=$(printf '%s' "$repo_slug" | tr '[:upper:]' '[:lower:]')
	case "$repo_slug" in
	*/*) printf '%s' "$repo_slug" ;;
	*) printf '%s' "" ;;
	esac
	return 0
}

scoped_provider_session_key() {
	local session_key="$1"
	local repo_slug=""
	repo_slug=$(_provider_session_repo_slug)
	if [[ "$session_key" == issue-* && -n "$repo_slug" ]]; then
		printf '%s#%s' "$repo_slug" "$session_key"
		return 0
	fi
	printf '%s' "$session_key"
	return 0
}

get_session_id() {
	local provider="$1"
	local session_key="$2"
	local scoped_key=""
	scoped_key=$(scoped_provider_session_key "$session_key")
	db_query "SELECT session_id FROM provider_sessions WHERE provider = '$(sql_escape "$provider")' AND session_key = '$(sql_escape "$scoped_key")';"
	return 0
}

clear_session_id() {
	local provider="$1"
	local session_key="$2"
	local scoped_key=""
	scoped_key=$(scoped_provider_session_key "$session_key")
	db_query "DELETE FROM provider_sessions WHERE provider = '$(sql_escape "$provider")' AND session_key IN ('$(sql_escape "$scoped_key")', '$(sql_escape "$session_key")');" >/dev/null
	return 0
}

# GH#38982: a release that ends the delivery does not know which provider ran
# the attempt, so drop the issue's persisted session for every provider.
clear_session_id_all_providers() {
	local session_key="$1"
	local scoped_key=""
	scoped_key=$(scoped_provider_session_key "$session_key")
	db_query "DELETE FROM provider_sessions WHERE session_key IN ('$(sql_escape "$scoped_key")', '$(sql_escape "$session_key")');" >/dev/null
	return 0
}

# Args: provider session_key session_id model [head_sha] [head_branch]
# The optional head/branch record the worktree state the attempt ended at
# (GH#38982), so a later dispatch can refuse to resume a delivered session.
store_session_id() {
	local provider="$1"
	local session_key="$2"
	local session_id="$3"
	local model="$4"
	local head_sha="${5:-}"
	local head_branch="${6:-}"
	local scoped_key=""
	scoped_key=$(scoped_provider_session_key "$session_key")
	if [[ "$scoped_key" != "$session_key" ]]; then
		db_query "DELETE FROM provider_sessions WHERE provider = '$(sql_escape "$provider")' AND session_key = '$(sql_escape "$session_key")';" >/dev/null
	fi
	db_query "
INSERT INTO provider_sessions (provider, session_key, session_id, model, updated_at, head_sha, head_branch)
VALUES (
    '$(sql_escape "$provider")',
    '$(sql_escape "$scoped_key")',
    '$(sql_escape "$session_id")',
    '$(sql_escape "$model")',
    strftime('%Y-%m-%dT%H:%M:%SZ', 'now'),
    '$(sql_escape "$head_sha")',
    '$(sql_escape "$head_branch")'
)
ON CONFLICT(provider, session_key) DO UPDATE SET
    session_id = excluded.session_id,
    model = excluded.model,
    updated_at = excluded.updated_at,
    head_sha = excluded.head_sha,
    head_branch = excluded.head_branch;
" >/dev/null
	return 0
}

# Print "<head_sha>\t<head_branch>" recorded with the persisted session, or
# nothing. Git ref names cannot contain a tab, so the separator is unambiguous.
get_session_head() {
	local provider="$1"
	local session_key="$2"
	local scoped_key=""
	scoped_key=$(scoped_provider_session_key "$session_key")
	db_query "SELECT head_sha || char(9) || head_branch FROM provider_sessions WHERE provider = '$(sql_escape "$provider")' AND session_key = '$(sql_escape "$scoped_key")' AND head_sha != '';"
	return 0
}

# _choose_model_explicit: validate and return an explicitly-requested model.
# Returns 0 on success (prints model), 1 on bad format, 75 if backed off.
_choose_model_explicit() {
	local explicit_model="$1"
	local role="${2:-}"
	local provider
	provider=$(extract_provider "$explicit_model" 2>/dev/null || printf '%s' "")
	if [[ -z "$provider" ]]; then
		print_error "Model must use provider/model format: $explicit_model"
		return 1
	fi
	if _headless_agy_exclusion_reason "$role" "$provider" >/dev/null; then
		print_warning "$explicit_model is excluded for role=${role:-default} or active runtime policy"
		return 75
	fi
	if [[ "$role" != "${HEADLESS_ROLE_MODEL_REPLAY:-model-replay}" ]] && model_backoff_active "$explicit_model" "$role"; then
		local backoff_detail=""
		if [[ -n "${_HRP_LAST_BACKOFF_REASON:-}" && -n "${_HRP_LAST_BACKOFF_RETRY_AFTER:-}" ]]; then
			backoff_detail=" (reason=${_HRP_LAST_BACKOFF_REASON}, until=${_HRP_LAST_BACKOFF_RETRY_AFTER})"
		elif [[ -n "${_HRP_LAST_BACKOFF_REASON:-}" ]]; then
			backoff_detail=" (reason=${_HRP_LAST_BACKOFF_REASON})"
		fi
		if [[ "${_HRP_LAST_BACKOFF_REASON:-}" == "${_HRP_REASON_MODEL_UNAVAILABLE:-model_unavailable}" ]]; then
			print_warning "$explicit_model is currently backed off${backoff_detail} — verify model catalogue/entitlement or choose another model"
		else
			print_warning "$explicit_model is currently backed off${backoff_detail}"
		fi
		return 75
	fi
	# GH#39936: a pin cannot run when every pool account for its provider is
	# exhausted; report it as backed off rather than launch a doomed worker.
	if [[ "$role" != "${HEADLESS_ROLE_MODEL_REPLAY:-model-replay}" ]] && ! provider_oauth_pool_available "$provider"; then
		print_warning "$explicit_model provider ${provider} has no usable OAuth pool account"
		return 75
	fi
	printf '%s' "$explicit_model"
	return 0
}

_first_healthy_configured_model() {
	local tier_name="${1:-standard}"
	local selection_mode="${2:-adaptive}"
	local preferred_model="${3:-}"
	# GH#32929: capability escalation excludes the route that just failed so a
	# tier sharing that model can offer its next distinct healthy candidate.
	local excluded_model="${4:-}"
	# GH#40416: selection role (call argument, never inherited) so public
	# triage skips candidates it cannot authenticate.
	local selection_role="${5:-}"
	local current_model="" current_provider="" configured_count=0 fallback_model=""
	while IFS= read -r current_model; do
		[[ -n "$current_model" ]] || continue
		[[ -z "$excluded_model" || "$current_model" != "$excluded_model" ]] || continue
		if [[ "$selection_mode" == "exact-tier" ]] &&
			! model_tier_candidate_index "$tier_name" "$current_model" >/dev/null 2>&1; then
			continue
		fi
		configured_count=$((configured_count + 1))
		current_provider=$(extract_provider "$current_model" 2>/dev/null || true)
		[[ -n "$current_provider" ]] || continue
		provider_auth_available "$current_provider" || continue
		provider_oauth_pool_available "$current_provider" || continue
		model_backoff_active "$current_model" "$selection_role" && continue
		if [[ -z "$preferred_model" || "$current_model" == "$preferred_model" ]]; then
			printf '%s' "$current_model"
			return 0
		fi
		# Search the filtered configured list for the preference, retaining the
		# first healthy fallback. Preferences cannot bypass provider allowlists.
		[[ -n "$fallback_model" ]] || fallback_model="$current_model"
	done < <(get_configured_models "$tier_name" "$selection_role")
	if [[ -n "$fallback_model" ]]; then
		printf '%s' "$fallback_model"
		return 0
	fi
	[[ "$configured_count" -gt 0 ]] && return 75
	return 1
}

# Atomically reserve the next healthy provider for an independent worker
# dispatch. A per-tier key prevents a simple task from moving the standard tier
# slot; BEGIN IMMEDIATE serializes concurrent selectors on the same state DB.
_reserve_worker_provider() {
	local tier_name="$1"
	shift
	local -a providers=("$@")
	local rotation_role=""
	local selected_provider=""
	local cases="" index=0 next=0
	for ((index = 0; index < ${#providers[@]}; index++)); do
		next=$(((index + 1) % ${#providers[@]}))
		cases+=" WHEN '$(sql_escape "${providers[$index]}")' THEN '$(sql_escape "${providers[$next]}")'"
	done
	rotation_role=$(sql_escape "worker:${tier_name}")
	selected_provider=$(db_query "
BEGIN IMMEDIATE;
INSERT OR IGNORE INTO provider_rotation (role, last_provider)
VALUES ('${rotation_role}', '$(sql_escape "${providers[${#providers[@]} - 1]}")');
UPDATE provider_rotation SET
  last_provider = CASE last_provider ${cases} ELSE '$(sql_escape "${providers[0]}")' END,
  updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
WHERE role = '${rotation_role}';
SELECT last_provider FROM provider_rotation WHERE role = '${rotation_role}';
COMMIT;
") || return 1
	printf '%s' "$selected_provider"
	return 0
}

# Round-robin only across distinct, healthy same-tier providers. Preserve the
# first model per provider and the existing preference/retry path unchanged.
_choose_worker_round_robin_model() {
	local tier_name="$1"
	local model="" provider="" selected_provider="" existing="" found=false index=0
	local -a models=() providers=()
	while IFS= read -r model; do
		[[ -n "$model" ]] || continue
		provider=$(extract_provider "$model" 2>/dev/null || true)
		[[ -n "$provider" ]] || continue
		provider_auth_available "$provider" || continue
		provider_oauth_pool_available "$provider" || continue
		model_backoff_active "$model" && continue
		found=false
		for existing in "${providers[@]}"; do
			[[ "$existing" != "$provider" ]] || found=true
		done
		[[ "$found" == false ]] || continue
		models+=("$model")
		providers+=("$provider")
	done < <(get_configured_models "$tier_name")
	[[ ${#models[@]} -gt 0 ]] || return 1
	if [[ ${#models[@]} -eq 1 ]]; then
		printf '%s' "${models[0]}"
		return 0
	fi
	selected_provider=$(_reserve_worker_provider "$tier_name" "${providers[@]}") || return 75
	for ((index = 0; index < ${#providers[@]}; index++)); do
		if [[ "$selected_provider" == "${providers[$index]}" ]]; then
			printf '%s' "${models[$index]}"
			return 0
		fi
	done
	return 75
}

# Select the highest budget-paced healthy same-tier candidate using live/cached
# dual-window quotas, interactive affinity reserve floors, empirical worker
# efficiency, and anti-herding spread. Fails open to priority order on error.
_choose_worker_budget_paced_model() {
	local tier_name="$1"
	local selection_role="${2:-worker}"
	local cand_provider=""
	local cand_model=""
	local csv=""
	local selected=""
	local existing=""
	local -a models=()
	while IFS= read -r cand_model; do
		[[ -n "$cand_model" ]] || continue
		cand_provider=$(extract_provider "$cand_model" 2>/dev/null || true)
		[[ -n "$cand_provider" ]] || continue
		provider_auth_available "$cand_provider" || continue
		provider_oauth_pool_available "$cand_provider" || continue
		model_backoff_active "$cand_model" "$selection_role" && continue
		models+=("$cand_model")
		csv+="${csv:+,}${cand_model}"
	done < <(get_configured_models "$tier_name" "$selection_role")
	[[ ${#models[@]} -gt 0 ]] || return 1
	if [[ ${#models[@]} -eq 1 ]]; then
		printf '%s' "${models[0]}"
		return 0
	fi
	local pacing_py="${SCRIPT_DIR:-${BASH_SOURCE[0]%/*}}/provider_quota_pacing.py"
	if [[ -f "$pacing_py" ]] && command -v python3 >/dev/null 2>&1; then
		selected=$(python3 "$pacing_py" select \
			--tier "$tier_name" \
			--role "$selection_role" \
			--candidates "$csv" \
			--state-db "${STATE_DB:-}" 2>/dev/null || true)
		for existing in "${models[@]}"; do
			if [[ "$existing" == "$selected" ]]; then
				cand_provider=$(extract_provider "$selected" 2>/dev/null || true)
				[[ -z "$cand_provider" ]] || set_last_provider "${selection_role}:${tier_name}" "$cand_provider"
				printf '%s' "$selected"
				return 0
			fi
		done
	fi
	printf '%s' "${models[0]}"
	return 0
}

# _choose_model_auto: select the best available model per configured policy
# (budget_paced, round_robin, or priority). Skips backed-off or unauthed models.
# Returns 75 if all are backed off.
_choose_model_auto() {
	local role="$1"
	local tier_name="${2:-standard}"
	local selection_mode="${3:-adaptive}"
	local preferred_model="${4:-}"
	local current_model="" select_status=0
	local rotated=false
	local selection_policy="priority"
	if [[ "$selection_mode" == "adaptive" && -z "$preferred_model" ]]; then
		if declare -F model_tier_selection_policy >/dev/null; then
			selection_policy=$(model_tier_selection_policy "$tier_name" 2>/dev/null || printf 'priority')
		elif declare -F model_tier_round_robin_enabled >/dev/null && model_tier_round_robin_enabled "$tier_name"; then
			selection_policy="round_robin"
		fi
	fi
	if [[ "$selection_policy" == "budget_paced" && ("$role" == "worker" || "$role" == "pulse") ]]; then
		current_model=$(_choose_worker_budget_paced_model "$tier_name" "$role") || select_status=$?
		[[ "$select_status" -ne 0 ]] || rotated=true
	elif [[ "$selection_policy" == "round_robin" && "$role" == "worker" ]]; then
		current_model=$(_choose_worker_round_robin_model "$tier_name") || select_status=$?
		[[ "$select_status" -ne 0 ]] || rotated=true
	else
		current_model=$(_first_healthy_configured_model "$tier_name" "$selection_mode" "$preferred_model" "" "$role") || select_status=$?
	fi
	# GH#35684: get_configured_models drops providers whose auth or OAuth pool
	# is unavailable, so a transient cooldown of every configured provider
	# looks like "nothing configured". Classify it as backoff (75) instead of a
	# permanent configuration failure (1).
	if [[ "$select_status" -eq 1 ]] && _tier_has_allowlisted_candidates "$tier_name" "$role"; then
		select_status=75
	fi
	if [[ "$select_status" -eq 1 ]]; then
		print_error "No direct provider models configured for headless runtime"
		return 1
	fi
	if [[ "$select_status" -eq 75 || -z "$current_model" ]]; then
		print_warning "All configured models are currently backed off"
		# GH#40140: name each candidate's exclusion; failure path only.
		print_warning "$(tier_selection_unavailable_line "$tier_name" "$role")"
		return 75
	fi

	case "$selection_mode" in
	adaptive | exact-tier) ;;
	*)
		print_error "Unknown model selection mode: $selection_mode"
		return 1
		;;
	esac
	local current_provider=""
	current_provider=$(extract_provider "$current_model")
	# The opt-in slot is reserved atomically above. Legacy role-level telemetry
	# remains for ordinary priority and explicit-preference selection.
	if [[ "$rotated" == false ]]; then
		set_last_provider "$role" "$current_provider"
	fi
	printf '%s' "$current_model"
	return 0
}

choose_model() {
	local role="$1"
	local explicit_model="${2:-}"
	local tier_name="${3:-standard}"
	local selection_mode="${4:-adaptive}"
	local initial_model="${5:-}"

	if [[ -n "$explicit_model" ]]; then
		_choose_model_explicit "$explicit_model" "$role"
		return $?
	fi

	if [[ -n "$initial_model" ]]; then
		# A stale/unavailable dispatcher preference is not an explicit pin. Keep
		# fallback inside the requested tier, without adaptive tier downgrades.
		selection_mode="exact-tier"
	fi

	_choose_model_auto "$role" "$tier_name" "$selection_mode" "$initial_model"
	return $?
}

# --- Cmd Builders ---

_headless_tier_variant() {
	local requested_tier="$1"
	local canonical_tier="$2"
	local requested_upper canonical_upper
	requested_upper=$(printf '%s' "$requested_tier" | tr '[:lower:]-' '[:upper:]_')
	canonical_upper=$(printf '%s' "$canonical_tier" | tr '[:lower:]-' '[:upper:]_')
	local env_name value=""
	for env_name in \
		"AIDEVOPS_HEADLESS_VARIANT_${canonical_upper}" \
		"AIDEVOPS_HEADLESS_VARIANT_${requested_upper}"; do
		value="${!env_name:-}"
		if [[ -n "$value" ]]; then
			printf '%s' "$value"
			return 0
		fi
	done
	return 0
}

_headless_routed_variant() {
	local tier="$1"
	local selected_model="$2"
	model_tier_variant "$tier" "$selected_model" 2>/dev/null || true
	return 0
}

resolve_headless_variant() {
	local role="$1"
	local tier="${2:-}"
	local selected_model="${3:-}"
	local variant="${AIDEVOPS_HEADLESS_VARIANT:-}"
	local canonical_tier=""
	# Replay cells with requested effort "default" must not inherit ambient or
	# routed effort. Explicit --variant values bypass this resolver.
	if [[ "$role" == "${HEADLESS_ROLE_MODEL_REPLAY:-model-replay}" ]]; then
		return 0
	fi

	if [[ -n "$tier" ]]; then
		canonical_tier=$(_normalize_headless_tier "$tier")
		local tier_variant
		tier_variant=$(_headless_tier_variant "$tier" "$canonical_tier")
		[[ -n "$tier_variant" ]] && variant="$tier_variant"
	fi

	case "$role" in
	pulse)
		if [[ -n "${AIDEVOPS_HEADLESS_PULSE_VARIANT:-}" ]]; then
			variant="${AIDEVOPS_HEADLESS_PULSE_VARIANT}"
		fi
		;;
	worker)
		if [[ -n "${AIDEVOPS_HEADLESS_WORKER_VARIANT:-}" ]]; then
			variant="${AIDEVOPS_HEADLESS_WORKER_VARIANT}"
		fi
		;;
	esac

	if [[ -n "$tier" ]]; then
		local tier_variant
		tier_variant=$(_headless_tier_variant "$tier" "$canonical_tier")
		[[ -n "$tier_variant" ]] && variant="$tier_variant"
	fi

	if [[ -z "$variant" && -n "$canonical_tier" ]]; then
		variant=$(_headless_routed_variant "$canonical_tier" "$selected_model")
	fi

	# Unknown models without a configured variant keep their provider default.
	# Explicit effort below the framework floor is raised, never silently omitted.
	case "$variant" in
	low | minimal | none)
		local configured_variant=""
		configured_variant=$(_headless_routed_variant "$canonical_tier" "$selected_model")
		if [[ -z "$configured_variant" ]]; then
			printf 'Warning: headless reasoning %s is below minimum; unknown model uses provider default\n' "$variant" >&2
			variant=""
		else
			printf 'Warning: headless reasoning %s is below minimum; using %s\n' "$variant" "$configured_variant" >&2
			variant="$configured_variant"
		fi
		;;
	esac

	printf '%s' "$variant"
	return 0
}

# _detect_opencode_server: check if an opencode server is already listening.
# GH#17829: When `opencode serve` is running, `opencode run` without --attach
# fails with "Session not found". Detect the running server and return its URL.
#
# Detection strategy (does NOT rely on OPENCODE_PID -- that's intentionally
# excluded from worker envs per GH#6668):
#   1. Check OPENCODE_SERVER_PASSWORD is set (indicates a server context)
#   2. Verify a server is actually listening on the expected port
#
# Outputs two lines to stdout: URL then password (empty if no server found).
# Returns: 0 if a server is detected, 1 otherwise.
_detect_opencode_server() {
	local password="${OPENCODE_SERVER_PASSWORD:-}"
	if [[ -z "$password" ]]; then
		return 1
	fi

	local port="${OPENCODE_PORT:-4096}"
	local url="http://localhost:${port}"

	# Verify the server is actually listening (timeout 2s, silent).
	# Use /api/session/list as a lightweight endpoint -- it returns 401 without
	# auth but proves the server is up (vs connection refused).
	local http_code
	http_code=$(curl -s --max-time 2 -o /dev/null -w '%{http_code}' "${url}/api/session/list" 2>/dev/null)
	if [[ "$http_code" == "200" || "$http_code" == "401" ]]; then
		printf '%s\n%s\n' "$url" "$password"
		return 0
	fi

	# Fallback: check if anything is listening on the port (no curl endpoint needed)
	if command -v lsof >/dev/null 2>&1; then
		if lsof -iTCP:"$port" -sTCP:LISTEN -P -n >/dev/null 2>&1; then
			printf '%s\n%s\n' "$url" "$password"
			return 0
		fi
	fi

	return 1
}

# _build_run_cmd: build the opencode command array for a run attempt.
# Args: selected_model work_dir prompt title variant_override agent_name persisted_session
#       extra_args (remaining positional args)
# Outputs: space-separated command (caller must eval or use array assignment).
# Returns: 0 always.
_build_run_cmd() {
	local selected_model="$1"
	local work_dir="$2"
	local prompt="$3"
	local title="$4"
	local variant_override="$5"
	local agent_name="$6"
	local persisted_session="$7"
	shift 7
	local opencode_profile="${AIDEVOPS_OPENCODE_PROFILE:-v1}"
	if declare -F _headless_opencode_profile_is_v2 >/dev/null 2>&1; then
		opencode_profile="v1"
		if _headless_opencode_profile_is_v2; then
			opencode_profile="v2"
		fi
	fi
	local command_model="$selected_model"
	if [[ "$opencode_profile" == "v2" && -n "$variant_override" ]]; then
		command_model="${selected_model}#${variant_override}"
	fi

	# Emit base command args as null-delimited tokens (bash 3.2 compat: no local -a in subshell)
	printf '%s\0' "${HEADLESS_OPENCODE_BIN:-$OPENCODE_BIN_DEFAULT}" run "$prompt" -m "$command_model" --title "$title" --format json
	if [[ "$opencode_profile" == "v2" ]]; then
		# OpenCode V2 removed `run --dir` and defaults to its shared background
		# service. The invocation layer sets cwd before launch; standalone keeps
		# each headless run inside its existing isolated runtime boundary.
		printf '%s\0' --standalone
	else
		printf '%s\0' --dir "$work_dir"
	fi
	if [[ -n "$agent_name" ]]; then
		printf '%s\0' --agent "$agent_name"
	fi
	# V1 and V2 share this resume form. On V2, _prepare_run_attempt_command
	# drops sessions the standalone store cannot resolve (GH#42455).
	if [[ -n "$persisted_session" ]]; then
		printf '%s\0' --session "$persisted_session" --continue
	fi
	if [[ -n "$variant_override" && "$opencode_profile" != "v2" ]]; then
		printf '%s\0' --variant "$variant_override"
	fi
	# GH#17829: Preserve ambient-server compatibility only when auth isolation
	# is disabled. Isolated runs must use their own database and provider auth;
	# ephemeral roles and v2 always retain their standalone runtime boundary.
	local _server_info=""
	if [[ "$opencode_profile" != "v2" && "${AIDEVOPS_HEADLESS_AUTH_ISOLATION:-1}" != "1" ]] && ! _headless_run_is_ephemeral "${role:-}" && _server_info=$(_detect_opencode_server); then
		local _server_url _server_pass
		_server_url=$(echo "$_server_info" | head -1)
		_server_pass=$(echo "$_server_info" | tail -1)
		printf '%s\0' --attach "$_server_url" --password "$_server_pass"
	fi
	# Emit any extra args passed as positional parameters.
	# Use "$@" rather than a shift loop so the pre-commit positional-param
	# check (which flags $1-$9 usage) stays quiet while behaviour is identical.
	if [[ $# -gt 0 ]]; then
		printf '%s\0' "$@"
	fi
	return 0
}

# _build_claude_cmd: build the claude CLI headless command as null-delimited tokens.
# Used when --runtime claude is explicitly specified. OpenCode remains the default.
# Args: selected_model work_dir prompt title agent_name [extra_args...]
_build_claude_cmd() {
	local selected_model="$1"
	local work_dir="$2"
	local prompt="$3"
	local title="$4"
	local agent_name="$5"
	shift 5

	# claude -p runs headless and prints output. --output-format stream-json
	# gives structured output compatible with our result parsing.
	#
	# GH#21886 (supersedes GH#16978): Claude CLI has NO flag for setting cwd.
	# `claude --help` (verified against 2.1.123) lists --add-dir for granting
	# tool access to additional dirs and -w/--worktree for git worktree
	# creation, but neither sets the working directory. The earlier GH#16978
	# fix replaced --directory with --cwd, but `claude --cwd <dir>` errors
	# with `unknown option '--cwd'` exactly like --directory did.
	#
	# Correct mechanism: caller (_invoke_claude) cd's into $work_dir before
	# exec. We deliberately do NOT emit work_dir here; it is consumed by the
	# invocation site as a separate argument. work_dir is referenced via the
	# default-assign below so static analysis does not flag it unused (the
	# function signature is shared with _build_run_cmd for interchangeability).
	: "${work_dir:=}"
	printf '%s\0' "claude" "-p"
	if [[ -n "$prompt" ]]; then
		printf '%s\0' "$prompt"
	fi
	printf '%s\0' "--output-format" "stream-json" "--verbose"
	if [[ -n "$agent_name" ]]; then
		printf '%s\0' "--agent" "$agent_name"
	elif type -P claude >/dev/null 2>&1; then
		# Default to build-plus agent when none specified, if it exists in
		# the agent directory. This gives headless Claude sessions the same
		# aidevops agent behaviour as interactive sessions.
		local claude_agent_dir="$HOME/.claude/agents"
		if [[ -f "$claude_agent_dir/build-plus.md" ]]; then
			printf '%s\0' "--agent" "build-plus"
		fi
	fi
	# Model override: claude CLI uses --model flag
	if [[ -n "$selected_model" ]]; then
		# Strip provider prefix (anthropic/) -- claude CLI doesn't need it
		local claude_model="${selected_model#*/}"
		printf '%s\0' "--model" "$claude_model"
	fi
	# Max turns for safety
	printf '%s\0' "--max-turns" "50"
	# Permission mode: allow all tools in headless
	printf '%s\0' "--permission-mode" "bypassPermissions"
	# Emit any extra args.
	# Use "$@" rather than a shift loop so the pre-commit positional-param
	# check (which flags $1-$9 usage) stays quiet while behaviour is identical.
	if [[ $# -gt 0 ]]; then
		printf '%s\0' "$@"
	fi
	return 0
}

# GH#33274: terminal BLOCKED must start a model-text line, optionally after
# blockquote or emphasis markup (`BLOCKED:`, `**BLOCKED**`, `> BLOCKED -`).
# Quoted instructions such as "stop only at `FULL_LOOP_COMPLETE` or `BLOCKED`"
# are prose mentions, not a terminal state.
# shellcheck disable=SC2016 # literal backticks are Python regex syntax, not expansion
_HEADLESS_BLOCKED_LINE_PATTERN='^[ \t]*(?:>[ \t]*)?(?:(?:\*\*|__)?(?:Outcome|Status|Result)(?:[ \t]*:(?:\*\*|__)?|(?:\*\*|__)[ \t]*:)[ \t]*)?(?:\*\*|__|`)?BLOCKED(?:\*\*|__|`)?(?=$|[ \t:.,;!\-])(?![ \t]*(?:[:-][ \t]*)?(?i:none|n/a|no|nothing)(?=$|[ \t]*$|[.,;!?]+(?:[ \t"]|$)|"))'
# The trailing negative lookahead excludes negated statuses ("BLOCKED: none") at a
# standalone boundary, so "no.json" and "none available" still count as blockers.

# GH#38596: POST_PR_HANDOFF must also lead a model-text line, with the same
# optional quote, label and emphasis markup as BLOCKED, plus the `State:` and
# `FULL_LOOP:` labels workers emit. Only end of line or a `:`/`.`/`;`/dash
# separator may follow, so mid-sentence mentions ("POST_PR_HANDOFF is not valid
# here") and negations ("POST_PR_HANDOFF: not yet") stay rejected. The marker
# only routes into the exact-head handoff gate, which verifies the PR itself.
# shellcheck disable=SC2016 # literal backticks are Python regex syntax, not expansion
_HEADLESS_POST_PR_HANDOFF_LINE_PATTERN='^[ \t]*(?:>[ \t]*)?(?:(?:\*\*|__)?(?:Outcome|Status|Result|State|FULL_LOOP)(?:[ \t]*:(?:\*\*|__)?|(?:\*\*|__)[ \t]*:)[ \t]*)?(?:\*\*|__|`)?POST_PR_HANDOFF(?:\*\*|__|`)?(?=[ \t]*(?:$|[:.;]|-[ \t]|—|–))(?![ \t]*(?:[:—–-][ \t]*)?(?i:not\b|(?:none|n/a|no)(?=[ \t]*$|[.,;!?])))'

# output_has_completion_signal: check if a worker run produced a meaningful
# completion signal (FULL_LOOP_COMPLETE, line-leading POST_PR_HANDOFF, anchored
# BLOCKED, or PR creation).
# Workers that produce tool calls but exit without these signals stopped
# prematurely -- typically after investigation/setup but before implementation.
#
# Args: $1 = output file path
# Extract model-authored text from OpenCode or Antigravity (agy) JSON output.
# Prints "1" or "0" on line 1 indicating whether any JSON event object was seen,
# followed by the extracted model text lines.
# Args: $1=file_path $2=include_tools(0|1) $3=skip_synthetic(0|1)
_headless_extract_json_model_text() {
	local file_path="$1"
	local include_tools="${2:-0}"
	local skip_synthetic="${3:-1}"
	python3 - "$file_path" "$include_tools" "$skip_synthetic" <<'PY'
import json, sys
from pathlib import Path

raw = Path(sys.argv[1]).read_text(errors="ignore")
include_tools = sys.argv[2] == "1"
skip_synthetic = sys.argv[3] == "1"
parts, agy_deltas = [], []
json_seen = False
agy_has_result = False
for line in raw.splitlines():
    line = line.strip()
    if not line.startswith("{"):
        continue
    try:
        obj = json.loads(line)
    except (json.JSONDecodeError, ValueError):
        continue
    if not isinstance(obj, dict):
        continue
    json_seen = True
    event_type = obj.get("type", "")
    if event_type == "text":
        part = obj.get("part", {})
        if skip_synthetic and isinstance(part, dict) and part.get("synthetic") is True:
            continue
        text = obj.get("text") or (part.get("text") if isinstance(part, dict) else "") or ""
        if text:
            parts.append(text)
    elif include_tools and event_type == "tool_use":
        part = obj.get("part", {})
        state = part.get("state", {}) if isinstance(part, dict) else {}
        inp = obj.get("input") or (part.get("input") if isinstance(part, dict) else None) or (state.get("input") if isinstance(state, dict) else None) or {}
        cmd = inp.get("command", "") if isinstance(inp, dict) else ""
        if isinstance(cmd, (list, tuple)):
            cmd = " ".join(map(str, cmd))
        if isinstance(cmd, str) and cmd:
            parts.append(cmd)
    elif obj.get("event") == "result":
        res = obj.get("result") or {}
        if isinstance(res, dict) and isinstance(res.get("response"), str) and res["response"]:
            parts.append(res["response"])
            agy_has_result = True
    elif obj.get("event") == "step_update":
        step = obj.get("step_update") or {}
        if isinstance(step, dict) and step.get("step_type") == "agent_response" and isinstance(step.get("text_delta"), str):
            agy_deltas.append(step["text_delta"])
    elif isinstance(obj.get("response"), str) and obj["response"] and ("conversation_id" in obj or "status" in obj):
        parts.append(obj["response"])
        agy_has_result = True

if not agy_has_result and agy_deltas:
    parts.append("".join(agy_deltas))
print("1" if json_seen else "0")
if parts:
    print("\n".join(parts))
PY
	return 0
}

# Returns: 0 if completion signal found, 1 if premature exit
output_has_completion_signal() {
	local file_path="$1"
	[[ -f "$file_path" ]] || return 1
	local extracted=""
	extracted=$(_headless_extract_json_model_text "$file_path" 1 1)
	local model_text="${extracted#*$'\n'}"
	[[ "$extracted" == *$'\n'* ]] || model_text=""
	python3 - "$file_path" "$model_text" "$_HEADLESS_BLOCKED_LINE_PATTERN" "$_HEADLESS_POST_PR_HANDOFF_LINE_PATTERN" <<'PY'
import re, sys
from pathlib import Path

raw = Path(sys.argv[1]).read_text(errors="ignore")
model_text = sys.argv[2]
blocked_line = re.compile(sys.argv[3], re.MULTILINE)
handoff_line = re.compile(sys.argv[4] if len(sys.argv) > 4 and sys.argv[4] else r"^[ \t]*POST_PR_HANDOFF[ \t]*$", re.MULTILINE)
completion_marker = re.compile(r"(?<![`'\"\w])(?:FULL_LOOP_COMPLETE|TASK_COMPLETE)(?![`'\"\w])")

if model_text.strip():
    if handoff_line.search(model_text) or blocked_line.search(model_text) or completion_marker.search(model_text):
        sys.exit(0)
    if "gh pr create" in model_text and ("pull/" in raw or "created pull request" in raw.lower()):
        sys.exit(0)
    if "gh pr merge" in model_text and "merged" in raw.lower():
        sys.exit(0)
    if "git push" in model_text and ("-> " in raw or "branch " in raw):
        sys.exit(0)
    sys.exit(1)

raw_lines = re.sub(r'\\n|"(?:text|result)":\s*"', "\n", raw)
if handoff_line.search(raw_lines) or blocked_line.search(raw_lines) or completion_marker.search(raw):
    sys.exit(0)
if "gh pr create" in raw and ("pull/" in raw or "Created pull request" in raw.lower()):
    sys.exit(0)
if "gh pr merge" in raw and ("Merged" in raw or "merged" in raw):
    sys.exit(0)
if "git push" in raw and ("-> " in raw or "branch " in raw):
    sys.exit(0)
sys.exit(1)
PY
	return $?
}

# Match a model-authored text line: exactly equal to $2, or, when $3 is set,
# matching that multiline Python regex instead (GH#38596).
_output_has_exact_model_text_line() {
	local file_path="$1"
	local marker="$2"
	local line_pattern="${3:-}"
	[[ -f "$file_path" ]] || return 1
	local extracted=""
	extracted=$(_headless_extract_json_model_text "$file_path" 0 0)
	local json_seen="${extracted%%$'\n'*}"
	local model_text="${extracted#*$'\n'}"
	[[ "$extracted" == *$'\n'* ]] || model_text=""
	python3 - "$file_path" "$json_seen" "$model_text" "$marker" "$line_pattern" <<'PY'
import re, sys
from pathlib import Path

raw = Path(sys.argv[1]).read_text(errors="ignore")
candidate = sys.argv[3] if sys.argv[2] == "1" else raw
marker = sys.argv[4]
line_pattern = re.compile(sys.argv[5], re.MULTILINE) if sys.argv[5] else None
if line_pattern is not None:
    sys.exit(0 if line_pattern.search(candidate) else 1)
sys.exit(0 if any(line.strip() == marker for line in candidate.splitlines()) else 1)
PY
	return $?
}

output_has_post_pr_handoff_signal() {
	local file_path="$1"
	_output_has_exact_model_text_line "$file_path" "POST_PR_HANDOFF" "$_HEADLESS_POST_PR_HANDOFF_LINE_PATTERN"
	return $?
}

# output_has_blocked_signal: check if the model explicitly ended with BLOCKED.
# This is a valid terminal state for unattended workers, but it is not a
# successful implementation and must not inflate PR-throughput success metrics.
#
# Args: $1 = output file path
# Returns: 0 if a non-synthetic model-text line starts with BLOCKED, 1 otherwise
output_has_blocked_signal() {
	local file_path="$1"
	[[ -f "$file_path" ]] || return 1
	local extracted=""
	extracted=$(_headless_extract_json_model_text "$file_path" 0 1)
	local model_text="${extracted#*$'\n'}"
	[[ "$extracted" == *$'\n'* ]] || model_text=""
	python3 - "$file_path" "$model_text" "$_HEADLESS_BLOCKED_LINE_PATTERN" <<'PY'
import re, sys
from pathlib import Path

raw = Path(sys.argv[1]).read_text(errors="ignore")
model_text = sys.argv[2]
blocked_line = re.compile(sys.argv[3], re.MULTILINE)
candidate = model_text if model_text.strip() else re.sub(r'\\n|"(?:text|result)":\s*"', "\n", raw)
sys.exit(0 if blocked_line.search(candidate) else 1)
PY
	return $?
}

# output_has_capability_blocked_signal: check for the exact structured marker
# that authorizes a capability-tier escalation. Generic BLOCKED outcomes remain
# terminal so permission, authentication, policy, trust, and secret boundaries
# cannot be bypassed by selecting a more capable model.
#
# Args: $1 = output file path
# Returns: 0 if the model emitted "BLOCKED: capability limit - <evidence>", 1 otherwise
output_has_capability_blocked_signal() {
	local file_path="$1"
	[[ -f "$file_path" ]] || return 1
	local extracted=""
	extracted=$(_headless_extract_json_model_text "$file_path" 0 0)
	local json_seen="${extracted%%$'\n'*}"
	local model_text="${extracted#*$'\n'}"
	[[ "$extracted" == *$'\n'* ]] || model_text=""
	python3 - "$file_path" "$json_seen" "$model_text" <<'PY'
import re, sys
from pathlib import Path

raw = Path(sys.argv[1]).read_text(errors="ignore")
json_seen, model_text = sys.argv[2], sys.argv[3]
if model_text.strip():
    candidate = model_text
elif json_seen != "1":
    candidate = raw
else:
    sys.exit(1)
marker = re.compile(
    r"^\s*BLOCKED:\s*capability limit\s*-\s*\S(?:.*\S)?\s*$",
    re.IGNORECASE | re.MULTILINE,
)
sys.exit(0 if marker.search(candidate) else 1)
PY
	return $?
}

# output_has_missing_context_blocked_signal: check if the model explicitly
# blocked because implementation context was missing.
#
# Args: $1 = output file path
# Returns: 0 if the model emitted a missing-context blocker, 1 otherwise
output_has_missing_context_blocked_signal() {
	local file_path="$1"
	[[ -f "$file_path" ]] || return 1
	local extracted=""
	extracted=$(_headless_extract_json_model_text "$file_path" 0 1)
	local model_text="${extracted#*$'\n'}"
	[[ "$extracted" == *$'\n'* ]] || model_text=""
	python3 - "$file_path" "$model_text" "$_HEADLESS_BLOCKED_LINE_PATTERN" <<'PY'
import re, sys
from pathlib import Path

raw = Path(sys.argv[1]).read_text(errors="ignore")
model_text = sys.argv[2]
blocked_line = re.compile(sys.argv[3], re.MULTILINE)
text = model_text if model_text.strip() else raw
has_blocked = blocked_line.search(text) is not None
has_missing_context = re.search(r"missing[ -]implementation[ -]context", text, re.IGNORECASE) is not None
sys.exit(0 if has_blocked and has_missing_context else 1)
PY
	return $?
}
