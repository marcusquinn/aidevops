#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# gh-signature-helper.sh — Generate signature footer for GitHub comments
# =============================================================================
#
# Orchestrator that sources focused sub-libraries and provides the CLI entry
# points (generate, footer, record-child, help).
#
# Produces a one-line signature footer for issues, PRs, and comments created
# by aidevops agents. Format:
#
#   ---
#   [OpenCode CLI](https://opencode.ai) v1.3.3, [aidevops.sh](https://aidevops.sh) v3.5.6, anthropic/opus-4-6, 1,234 tokens
#
# Usage:
#   gh-signature-helper.sh generate      [OPTIONS]
#   gh-signature-helper.sh footer        [OPTIONS]
#   gh-signature-helper.sh record-child  --child SESSION_ID [--parent ID] [--tokens N]
#   gh-signature-helper.sh help
#
# The "generate" command outputs just the signature line (no leading ---).
# The "footer" command outputs the full footer block (--- + newline + signature).
#
# Environment variables (override auto-detection):
#   AIDEVOPS_SIG_CLI            CLI name (e.g., "OpenCode CLI")
#   AIDEVOPS_SIG_CLI_VERSION    CLI version (e.g., "1.3.3")
#   AIDEVOPS_SIG_MODEL          Model ID (e.g., "anthropic/opus-4-6")
#   AIDEVOPS_SIG_TOKENS         Token count (e.g., "1234")
#   AIDEVOPS_SIG_CACHE_HIT_RATE Prompt cache hit rate percentage (e.g., "92.6")
#
# Runtime-aware: OpenCode DB queries gated behind _is_opencode_runtime() (GH#17689).
# Dependencies: lib/version.sh (aidevops version), aidevops-update-check.sh (CLI detection)
#
# Sub-libraries (sourced below):
#   gh-signature-helper-detect.sh  — CLI/runtime detection (_cli_url, _detect_cli, etc.)
#   gh-signature-helper-session.sh — Session discovery & token/time metrics

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)" || exit

# shellcheck source=lib/version.sh
source "${SCRIPT_DIR}/lib/version.sh"

# --- Source sub-libraries (dependency order: detect first, session depends on detect) ---

# shellcheck source=./gh-signature-helper-detect.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/gh-signature-helper-detect.sh"

# shellcheck source=./gh-signature-helper-session.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/gh-signature-helper-session.sh"

_GH_SIG_HARNESS_NONE="none"
_GH_SIG_SESSION_TYPE_WORKER="worker"

# =============================================================================
# _parse_generate_args — parse CLI args for cmd_generate
# =============================================================================
# Outputs pipe-separated: model|tokens|cli_name|cli_version|issue_ref|issue_created|solved|no_session|session_type_override|time_secs|cache_hit_rate

_parse_generate_args() {
	local model="${AIDEVOPS_SIG_MODEL:-}"
	local tokens="${AIDEVOPS_SIG_TOKENS:-}"
	local cli_name="${AIDEVOPS_SIG_CLI:-}"
	local cli_version="${AIDEVOPS_SIG_CLI_VERSION:-}"
	local issue_ref="" issue_created="" solved="false" no_session="false"
	local session_type_override="" time_secs=""
	local cache_hit_rate="${AIDEVOPS_SIG_CACHE_HIT_RATE:-}"

	while [[ $# -gt 0 ]]; do
		local opt="$1"
		local val="${2:-}"
		case "$opt" in
		--model)
			model="$val"
			shift 2
			;;
		--tokens)
			tokens="$val"
			shift 2
			;;
		--cli)
			cli_name="$val"
			shift 2
			;;
		--cli-version)
			cli_version="$val"
			shift 2
			;;
		--issue)
			issue_ref="$val"
			shift 2
			;;
		--issue-created)
			issue_created="$val"
			shift 2
			;;
		--solved)
			solved="true"
			shift
			;;
		--no-session)
			no_session="true"
			shift
			;;
		--session-type)
			session_type_override="$val"
			shift 2
			;;
		--time)
			time_secs="$val"
			shift 2
			;;
		--cache-hit-rate)
			cache_hit_rate="$val"
			shift 2
			;;
		*) shift ;;
		esac
	done

	cache_hit_rate="${cache_hit_rate//|/}"
	printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
		"$model" "$tokens" "$cli_name" "$cli_version" \
		"$issue_ref" "$issue_created" "$solved" "$no_session" \
		"$session_type_override" "$time_secs" "$cache_hit_rate"
	return 0
}

# =============================================================================
# _resolve_cli_inputs — auto-detect CLI name/version if not provided
# =============================================================================
# Outputs pipe-separated: cli_name|cli_version

_resolve_cli_inputs() {
	local cli_name="$1"
	local cli_version="$2"

	if [[ -z "$cli_name" ]]; then
		local detected
		detected=$(_detect_cli)
		cli_name="${detected%%|*}"
		if [[ -z "$cli_version" ]]; then
			cli_version="${detected#*|}"
			# If no pipe separator was present, cli_version == cli_name
			if [[ "$cli_version" == "$cli_name" ]]; then
				cli_version=""
			fi
		fi
	elif [[ -z "$cli_version" ]]; then
		local harness_id
		harness_id=$(_cli_name_to_harness_id "$cli_name")
		if [[ -n "$harness_id" ]]; then
			cli_version=$(_detect_harness_version "$harness_id")
		fi
	fi

	printf '%s|%s\n' "$cli_name" "$cli_version"
	return 0
}

_resolve_effective_harness() {
	local explicit_cli_name="$1"
	if [[ -z "$explicit_cli_name" ]]; then
		_detect_harness_id
		return 0
	fi
	local req_id
	req_id=$(_cli_name_to_harness_id "$explicit_cli_name")
	if [[ -n "$req_id" ]] && _harness_is_active "$req_id"; then
		echo "$req_id"
		return 0
	fi
	echo "$_GH_SIG_HARNESS_NONE"
	return 0
}

# =============================================================================
# _collect_time_metrics — gather session and total time strings
# =============================================================================
# Outputs pipe-separated: session_time_str|total_time_str

_collect_time_metrics() {
	local issue_ref="$1"
	local issue_created="$2"
	local since_ms="${3:-}"

	local session_time_str="" total_time_str=""

	local session_secs
	session_secs=$(_detect_session_time "$since_ms")

	if [[ -n "$session_secs" ]] && [[ "$session_secs" -gt 0 ]] 2>/dev/null; then
		session_time_str=$(_format_duration "$session_secs")
	fi

	if [[ -n "$issue_ref" ]] || [[ -n "$issue_created" ]]; then
		local total_secs
		total_secs=$(_detect_total_time "$issue_ref" "$issue_created")
		if [[ -n "$total_secs" ]] && [[ "$total_secs" -gt 0 ]] 2>/dev/null; then
			total_time_str=$(_format_duration "$total_secs")
		fi
	fi

	printf '%s|%s\n' "$session_time_str" "$total_time_str"
	return 0
}

_format_session_type_suffix() {
	local session_type="$1"
	case "$session_type" in
	interactive) echo "on this with the user in an interactive session." ;;
	"$_GH_SIG_SESSION_TYPE_WORKER") echo "on this as a headless worker." ;;
	routine) echo "on this as a headless bash routine." ;;
	*) echo "on this." ;;
	esac
	return 0
}

# =============================================================================
# _build_signature — assemble the natural-language signature string
# =============================================================================
# Deliberately kept in the orchestrator to preserve the (file, fname) identity
# key for the function-complexity scanner. Moving it to a sub-library would
# register a new violation (see reference/large-file-split.md section 3).
#
# Args: model cli_name cli_version tokens session_time_str total_time_str solved issue_total_tokens session_type cache_hit_clause

_build_signature() {
	local model="$1" cli_name="$2" cli_version="$3" tokens="$4"
	local session_time_str="$5" total_time_str="$6" solved="$7"
	local issue_total_tokens="${8:-}" session_type="${9:-}" cache_hit_clause="${10:-}"
	local aidevops_version
	aidevops_version=$(aidevops_find_version)

	# Strip provider prefix from model (anthropic/claude-opus-4-6 → claude-opus-4-6)
	local display_model="${model##*/}"

	local sig="[aidevops.sh](https://aidevops.sh) v${aidevops_version}"
	if [[ -n "$cli_name" ]]; then
		local url
		url=$(_cli_url "$cli_name")
		if [[ -n "$url" ]]; then
			sig="${sig} plugin for [${cli_name}](${url})"
		else
			sig="${sig} plugin for ${cli_name}"
		fi
		[[ -n "$cli_version" ]] && sig="${sig} v${cli_version}"
	fi
	[[ -n "$display_model" ]] && sig="${sig} with ${display_model}"

	# "spent Xm and N tokens on this." — time first, tokens second
	local has_time="" has_tokens=""
	[[ -n "$session_time_str" ]] && has_time="true"
	[[ -n "$tokens" && "$tokens" != "0" ]] && has_tokens="true"

	if [[ -n "$has_time" ]] || [[ -n "$has_tokens" ]]; then
		sig="${sig} spent"
		[[ -n "$has_time" ]] && sig="${sig} ${session_time_str}"
		[[ -n "$has_time" && -n "$has_tokens" ]] && sig="${sig} and"
		if [[ -n "$has_tokens" ]]; then
			local formatted
			formatted=$(_format_number "$tokens")
			sig="${sig} ${formatted} tokens"
		fi
		sig="${sig} $(_format_session_type_suffix "$session_type")"
	fi

	[[ -n "$cache_hit_clause" ]] && sig="${sig} ${cache_hit_clause}"

	local has_stats=""
	if [[ -n "$has_time" ]] || [[ -n "$has_tokens" ]] || [[ -n "$total_time_str" ]] || [[ -n "$cache_hit_clause" ]]; then
		has_stats="true"
	fi

	# Total time as a separate sentence
	if [[ -n "$total_time_str" ]]; then
		if [[ "$solved" == "true" ]]; then
			sig="${sig} Solved in ${total_time_str}."
		else
			sig="${sig} Overall, ${total_time_str} since this issue was created."
		fi
	fi

	# Issue total tokens (cumulative across all sessions on this issue)
	if [[ -n "$issue_total_tokens" ]] && [[ "$issue_total_tokens" != "0" ]]; then
		local formatted_total
		formatted_total=$(_format_number "$issue_total_tokens")
		sig="${sig} ${formatted_total} total tokens on this issue."
	fi
	# Version the accounting unit without changing the historical footer grammar.
	if [[ -n "$has_tokens" ]]; then
		sig="${sig} Usage includes cache and reasoning. <!-- aidevops:usage:full-v1 -->"
	fi

	# If signature is just the version (no CLI, model, tokens, or time),
	# append "automated scan" so it reads naturally on non-LLM issues
	if [[ -z "$cli_name" ]] && [[ -z "$display_model" ]] && [[ -z "$has_stats" ]] && [[ -z "$issue_total_tokens" ]]; then
		sig="${sig} automated scan."
	fi

	echo "$sig"
	return 0
}

# =============================================================================
# generate — produce the signature line
# =============================================================================

# Populate metrics for non-OpenCode transcript-backed harnesses (Antigravity,
# Claude Code, Codex CLI, Gemini CLI) in a single read-only Python pass.
_resolve_external_harness_metrics() {
	local harness_id="$1" issue_ref="$2" issue_created="$3" interactive_since_ms="$4"
	local issue_created_epoch="" effective_since_ms=""
	if [[ -n "$issue_ref" ]] || [[ -n "$issue_created" ]]; then
		issue_created_epoch=$(_resolve_issue_created_epoch "$issue_ref" "$issue_created")
	fi
	effective_since_ms=$(_gh_sig_effective_since_ms "$issue_created_epoch" "$interactive_since_ms")

	local -a py_args=()
	[[ -n "${AIDEVOPS_SIG_SESSION_ID:-}" ]] && py_args+=(--session-id "$AIDEVOPS_SIG_SESSION_ID")
	[[ -n "$effective_since_ms" ]] && py_args+=(--since-ms "$effective_since_ms")

	local raw_metrics="" line="" key="" val=""
	local ext_model="" ext_tokens="" ext_start_ms="" ext_latest_ms="" ext_cli_ver="" ext_type=""
	local ext_cache_read="" ext_cache_write="" ext_prompt_tokens="" ext_has_cache=""
	raw_metrics=$(_harness_metrics_python_call "$harness_id" ${py_args[@]+"${py_args[@]}"})
	while IFS= read -r line; do
		key="${line%%=*}"
		val="${line#*=}"
		case "$key" in
		model) ext_model="$val" ;;
		tokens) ext_tokens="$val" ;;
		session_start_ms) ext_start_ms="$val" ;;
		latest_event_ms) ext_latest_ms="$val" ;;
		cli_version) ext_cli_ver="$val" ;;
		session_type) ext_type="$val" ;;
		cache_read_tokens) ext_cache_read="$val" ;;
		cache_write_tokens) ext_cache_write="$val" ;;
		prompt_tokens) ext_prompt_tokens="$val" ;;
		has_cache_data) ext_has_cache="$val" ;;
		esac
	done <<<"$raw_metrics"

	[[ -z "$model" ]] && model="${ext_model:-$(_detect_env_model "$harness_id")}"
	if [[ -z "$tokens" ]]; then
		tokens="$ext_tokens"
		if [[ "$ext_has_cache" == "1" ]] && [[ "$ext_prompt_tokens" =~ ^[1-9][0-9]*$ ]]; then
			cache_read_tokens="${ext_cache_read:-0}"
			cache_write_tokens="${ext_cache_write:-0}"
			prompt_tokens="$ext_prompt_tokens"
			has_cache_data="1"
		fi
	fi
	if [[ -n "$ext_cli_ver" ]]; then
		local env_ver_override=""
		case "$harness_id" in
		claude-code) env_ver_override="${CLAUDE_VERSION:-}" ;;
		codex) env_ver_override="${CODEX_VERSION:-}" ;;
		gemini-cli) env_ver_override="${GEMINI_CLI_VERSION:-}" ;;
		antigravity | antigravity-ide) env_ver_override="${ANTIGRAVITY_VERSION:-}" ;;
		antigravity-cli) env_ver_override="${AGY_VERSION:-${ANTIGRAVITY_VERSION:-}}" ;;
		esac
		if [[ -z "${explicit_cli_version:-}" && -z "${AIDEVOPS_SIG_CLI_VERSION:-}" && -z "$env_ver_override" ]] || [[ -z "$cli_version" ]]; then
			cli_version="$ext_cli_ver"
		fi
	fi
	external_latest_ms="$ext_latest_ms"
	if [[ -z "${AIDEVOPS_SESSION_ORIGIN:-}" && "$ext_type" == "$_GH_SIG_SESSION_TYPE_WORKER" ]]; then
		session_type="$_GH_SIG_SESSION_TYPE_WORKER"
	elif [[ -z "$session_type" && -n "$ext_type" ]]; then
		session_type="$ext_type"
	fi

	local duration_start_ms="$ext_start_ms"
	if [[ -n "$effective_since_ms" ]] && { [[ -z "$duration_start_ms" ]] || [[ "$effective_since_ms" -gt "$duration_start_ms" ]]; }; then
		duration_start_ms="$effective_since_ms"
	fi
	if [[ "$duration_start_ms" =~ ^[1-9][0-9]*$ ]]; then
		local now_ms session_secs
		now_ms=$(($(date +%s) * 1000))
		session_secs=$(((now_ms - duration_start_ms) / 1000))
		if [[ "$session_secs" -gt 0 ]] 2>/dev/null; then
			session_time_str=$(_format_duration "$session_secs")
		fi
	fi
	if [[ -n "$issue_ref" ]] || [[ -n "$issue_created" ]]; then
		local total_secs
		total_secs=$(_detect_total_time "$issue_ref" "$issue_created")
		if [[ -n "$total_secs" ]] && [[ "$total_secs" -gt 0 ]] 2>/dev/null; then
			total_time_str=$(_format_duration "$total_secs")
		fi
	fi
	return 0
}

# Apply OpenCode DB session usage (tokens + cache stats) into caller variables.
_apply_opencode_session_usage() {
	local issue_ref="$1" issue_created="$2" interactive_since_ms="$3"
	local usage_metrics=""
	if [[ -n "$issue_ref" ]] || [[ -n "$issue_created" ]]; then
		usage_metrics=$(_detect_issue_scoped_usage "$issue_ref" "$issue_created")
	fi
	[[ -z "$usage_metrics" ]] && usage_metrics=$(_detect_session_usage_with_since "" "$interactive_since_ms")
	if [[ -n "$usage_metrics" ]]; then
		IFS='|' read -r tokens cache_read_tokens cache_write_tokens prompt_tokens has_cache_data <<<"$usage_metrics"
	fi
	return 0
}

# Merge child-session tokens and DB-backed cache stats into caller variables.
_merge_child_session_usage() {
	local child_usage="$1" merge_cache="$2"
	[[ -n "$child_usage" ]] || return 0
	local c_tok="" c_cr="" c_cw="" c_pt="" c_hc=""
	IFS='|' read -r c_tok c_cr c_cw c_pt c_hc <<<"$child_usage"
	if [[ -n "$c_tok" ]] && [[ "$c_tok" -gt 0 ]] 2>/dev/null; then
		local parent_tokens="${tokens:-0}"
		parent_tokens=$(printf '%s' "$parent_tokens" | tr -cd '0-9')
		tokens=$((${parent_tokens:-0} + c_tok))
	fi
	if [[ "$merge_cache" == "1" ]] && [[ "$c_pt" =~ ^[1-9][0-9]*$ ]] && [[ "$has_cache_data" == "1" || "$c_hc" == "1" ]]; then
		cache_read_tokens=$((${cache_read_tokens:-0} + ${c_cr:-0}))
		cache_write_tokens=$((${cache_write_tokens:-0} + ${c_cw:-0}))
		prompt_tokens=$((${prompt_tokens:-0} + c_pt))
		has_cache_data="1"
	fi
	return 0
}

# Populate session-derived metrics (model, tokens, cache, time, issue totals, type)
# for cmd_generate, including interactive new-artifact boundary scoping (GH#42168).
_resolve_session_signature_metrics() {
	local issue_ref="$1" issue_created="$2" session_type_override="$3" active_harness="${4:-}"
	local merge_cache="0"
	[[ -z "$tokens" ]] && merge_cache="1"
	session_type=$(_detect_session_type "$active_harness")
	local effective_session_type="${session_type_override:-$session_type}"
	local interactive_session_id="" interactive_since_ms="" external_latest_ms=""
	local interactive_locked="" ledger_cursor="" ledger_snapshot=""
	if [[ "${_GH_SIG_INTERACTIVE_NEW_ARTIFACT_SCOPE:-0}" == "1" && "$effective_session_type" == "interactive" && -z "$issue_ref" && -z "$issue_created" && "$active_harness" != "$_GH_SIG_HARNESS_NONE" ]]; then
		interactive_session_id=$(_resolve_active_session_id "$active_harness")
		if [[ -n "$interactive_session_id" ]]; then
			# Serialize read -> collect -> advance (GH#42215); released below.
			if _interactive_sig_lock_acquire "$interactive_session_id"; then
				interactive_locked="1"
			fi
			interactive_since_ms=$(_interactive_sig_boundary_read_ms "$interactive_session_id")
			[[ -z "$interactive_since_ms" ]] || ledger_cursor=$(_interactive_sig_cursor_read "$interactive_session_id")
			ledger_snapshot=$(_child_ledger_line_count "$interactive_session_id")
		fi
	fi
	if _harness_supports_session_metrics "$active_harness"; then
		_resolve_external_harness_metrics "$active_harness" "$issue_ref" "$issue_created" "$interactive_since_ms"
	else
		[[ -z "$model" ]] && [[ "$active_harness" != "$_GH_SIG_HARNESS_NONE" ]] && model=$(_detect_session_model)
		if [[ -z "$tokens" && "$active_harness" != "$_GH_SIG_HARNESS_NONE" ]]; then
			_apply_opencode_session_usage "$issue_ref" "$issue_created" "$interactive_since_ms"
		fi
		local time_metrics
		time_metrics=$(_collect_time_metrics "$issue_ref" "$issue_created" "$interactive_since_ms")
		IFS='|' read -r session_time_str total_time_str <<<"$time_metrics"
	fi
	local child_usage=""
	if [[ "$active_harness" != "$_GH_SIG_HARNESS_NONE" ]]; then
		local ledger_parent="$interactive_session_id"
		[[ -n "$ledger_parent" ]] || ledger_parent=$(_resolve_active_session_id "$active_harness")
		child_usage=$(_sum_child_usage "$ledger_parent" "$interactive_since_ms" "$ledger_cursor" "$ledger_snapshot")
	fi
	_merge_child_session_usage "$child_usage" "$merge_cache"
	if [[ -n "$interactive_session_id" ]]; then
		_interactive_sig_boundary_advance "$interactive_session_id" "$ledger_snapshot" "$external_latest_ms"
		[[ -z "$interactive_locked" ]] || _interactive_sig_lock_release "$interactive_session_id"
	fi
	if [[ -n "$issue_ref" ]]; then
		local prior_tokens
		prior_tokens=$(_sum_issue_tokens "$issue_ref")
		if [[ -n "$prior_tokens" ]] && [[ "$prior_tokens" -gt 0 ]] 2>/dev/null; then
			local current_tokens="${tokens:-0}"
			current_tokens=$(printf '%s' "$current_tokens" | tr -cd '0-9')
			issue_total_tokens=$((prior_tokens + ${current_tokens:-0}))
		fi
	fi
	return 0
}

cmd_generate() {
	# Parse arguments
	local parsed
	parsed=$(_parse_generate_args "$@")
	local model tokens cli_name cli_version issue_ref issue_created solved no_session
	local session_type_override time_secs cache_hit_rate
	IFS='|' read -r model tokens cli_name cli_version issue_ref issue_created solved no_session \
		session_type_override time_secs cache_hit_rate <<<"$parsed"
	local explicit_cli_name="$cli_name"
	local explicit_cli_version="$cli_version"

	# Auto-detect CLI name/version
	local cli_resolved
	cli_resolved=$(_resolve_cli_inputs "$cli_name" "$cli_version")
	cli_name="${cli_resolved%%|*}"
	cli_version="${cli_resolved##*|}"
	if [[ -z "$cli_name" && -n "$issue_ref" ]]; then
		local issue_cli_context
		issue_cli_context=$(_detect_issue_cli_context "$issue_ref")
		if [[ -n "$issue_cli_context" ]]; then
			cli_name="${issue_cli_context%%|*}"
			cli_version="${issue_cli_context##*|}"
		fi
	fi

	# Resolve active harness for session telemetry (avoids scraping an unrelated
	# ambient runtime when an explicit --cli override targets another tool).
	local active_harness=""
	active_harness=$(_resolve_effective_harness "$explicit_cli_name")

	# Skip session DB detection when --no-session is set (GH#13046).
	# Used by callers running outside OpenCode (e.g., pulse-wrapper via launchd)
	# where session DB lookups would return misleading data from unrelated sessions.
	local session_time_str="" total_time_str="" issue_total_tokens="" session_type=""
	local cache_read_tokens="" cache_write_tokens="" prompt_tokens="" has_cache_data=""

	if [[ "$no_session" != "true" ]]; then
		_resolve_session_signature_metrics "$issue_ref" "$issue_created" "$session_type_override" "$active_harness"
	fi

	# Apply explicit overrides (--time and --session-type take precedence)
	if [[ -n "$time_secs" ]] && [[ "$time_secs" -gt 0 ]] 2>/dev/null; then
		session_time_str=$(_format_duration "$time_secs")
	fi
	if [[ -n "$session_type_override" ]]; then
		session_type="$session_type_override"
	fi

	local cache_hit_clause=""
	cache_hit_clause=$(_format_cache_hit_clause \
		"$cache_hit_rate" "$cache_read_tokens" "$cache_write_tokens" "$prompt_tokens" "$has_cache_data")

	# Build and emit the signature
	_build_signature \
		"$model" "$cli_name" "$cli_version" "$tokens" \
		"$session_time_str" "$total_time_str" "$solved" "$issue_total_tokens" "$session_type" \
		"$cache_hit_clause"
	return 0
}

# =============================================================================
# footer — produce the full footer block (--- + signature)
# =============================================================================

_gh_sig_has_rendered_footer() {
	LC_ALL=C awk '{ sub(/\r$/, ""); if (s == 2) { if (index($0, "[aidevops.sh](https://aidevops.sh)") == 1) { ok = 1; exit 0 } s = 0 } if (s == 1) { if ($0 == "---") { s = 2; next } s = 0 } if ($0 == "<!-- aidevops:sig -->") { s = 1 } } END { exit(ok ? 0 : 1) }' 2>/dev/null
	return $?
}

cmd_footer() {
	# Check for --body flag to enable dedup (skip if body already has signature)
	local args=() body_to_check="" explicit_cli="" explicit_session_type=""
	while [[ $# -gt 0 ]]; do
		local opt="$1"
		local val="${2:-}"
		case "$opt" in
		--body)
			body_to_check="$val"
			shift 2
			;;
		--cli)
			explicit_cli="$val"
			args+=("$opt" "$val")
			shift 2
			;;
		--session-type)
			explicit_session_type="$val"
			args+=("$opt" "$val")
			shift 2
			;;
		*)
			args+=("$opt")
			shift
			;;
		esac
	done

	# GH#43543: dedup only on a complete rendered signature footer block matching
	# issue-triage-gate-reusable.yml (marker, ---, and [aidevops.sh] link). Bare
	# markers inside reproduction code blocks or drafts must still be signed.
	if [[ -n "$body_to_check" ]] && _gh_sig_has_rendered_footer <<<"$body_to_check"; then
		return 0
	fi

	local sig
	# ${args[@]+"${args[@]}"} handles empty array under set -u (Bash 3.2 compat)
	sig=$(_GH_SIG_INTERACTIVE_NEW_ARTIFACT_SCOPE=1 cmd_generate ${args[@]+"${args[@]}"})
	local active_harness="" session_type=""
	active_harness=$(_resolve_effective_harness "${explicit_cli:-${AIDEVOPS_SIG_CLI:-}}")
	session_type="${explicit_session_type:-$(_detect_session_type "$active_harness")}"
	local origin_marker=""
	case "$session_type" in
	interactive) origin_marker=$'<!-- aidevops:origin:interactive -->\n' ;;
	worker | routine) origin_marker=$'<!-- aidevops:origin:worker -->\n' ;;
	esac
	# HTML comment marker lets workers/tooling identify and skip signature blocks
	# (see AGENTS.md — signature footer skip when reading). The adjacent origin
	# marker lets repository-side automation restore provenance when a contributor
	# can create an issue but lacks permission to apply labels.
	printf '\n%s<!-- aidevops:sig -->\n---\n%s\n' "$origin_marker" "$sig"
	return 0
}

# =============================================================================
# record-child — log a subagent's token usage to the parent session's ledger
# =============================================================================
# Called after a Task tool call completes. The task_id returned by the Task tool
# IS the child's session ID (verified for OpenCode; other runtimes pass --tokens).
#
# Usage:
#   gh-signature-helper.sh record-child --child SESSION_ID [--parent SESSION_ID] [--tokens N]
#
# If --parent is omitted, auto-detected from the runtime session DB.
# If --tokens is omitted, queried from the runtime DB using the child session ID.
# Idempotent: recording the same child twice is a no-op.

cmd_record_child() {
	local parent_session_id="" child_session_id="" child_tokens=""

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--parent)
			parent_session_id="$2"
			shift 2
			;;
		--child)
			child_session_id="$2"
			shift 2
			;;
		--tokens)
			child_tokens="$2"
			shift 2
			;;
		*) shift ;;
		esac
	done

	if [[ -z "$child_session_id" ]]; then
		echo "Error: --child SESSION_ID is required" >&2
		return 1
	fi

	local active_harness=""
	active_harness=$(_detect_harness_id)

	# Auto-detect parent session from active harness store (OpenCode DB or
	# transcript-backed harnesses such as Antigravity, Claude Code, Codex, Gemini CLI).
	if [[ -z "$parent_session_id" ]]; then
		parent_session_id=$(_resolve_active_session_id "$active_harness")
	fi

	if [[ -z "$parent_session_id" ]]; then
		echo "Error: could not determine parent session ID (pass --parent explicitly)" >&2
		return 1
	fi

	# Auto-detect child tokens from active runtime store if not provided
	if [[ -z "$child_tokens" ]]; then
		if [[ "$active_harness" == "opencode" ]] || _is_opencode_runtime; then
			local db_path
			db_path=$(_opencode_db_path)
			if [[ -r "$db_path" ]] && command -v sqlite3 &>/dev/null; then
				child_tokens=$(_sum_session_tokens_for_session "$db_path" "$child_session_id" "")
			fi
		elif _harness_supports_session_metrics "$active_harness"; then
			child_tokens=$(_harness_metrics_python_call "$active_harness" --child-tokens --session-id "$child_session_id")
		fi
	fi

	# Default to 0 if detection failed (graceful degradation for non-OpenCode runtimes)
	if [[ -z "$child_tokens" ]] || ! [[ "$child_tokens" =~ ^[0-9]+$ ]]; then
		child_tokens="0"
	fi

	# Ensure ledger directory exists
	local ledger_dir
	ledger_dir=$(_child_token_ledger_dir)
	mkdir -p "$ledger_dir"

	local ledger_path
	ledger_path=$(_child_token_ledger_path "$parent_session_id")

	# Idempotent: skip if child already recorded
	if [[ -r "$ledger_path" ]] && grep -q "^${child_session_id}	" "$ledger_path" 2>/dev/null; then
		return 0
	fi

	# Append to ledger
	printf '%s\t%s\t%s\n' "$child_session_id" "$child_tokens" "$(date +%s)" >>"$ledger_path"
	return 0
}

# =============================================================================
# help
# =============================================================================

show_help() {
	cat <<'EOF'
gh-signature-helper.sh — Generate signature footer for GitHub comments

Usage:
  gh-signature-helper.sh generate      [OPTIONS]
  gh-signature-helper.sh footer        [OPTIONS]
  gh-signature-helper.sh record-child  --child SESSION_ID [--parent ID] [--tokens N]
  gh-signature-helper.sh help

Commands:
  generate      Output the signature line (no leading ---)
  footer        Output the full footer block (--- + newline + signature),
                including the <!-- aidevops:origin:* --> and <!-- aidevops:sig -->
                markers; do not add them to the body by hand
  record-child  Log a subagent's token usage to the parent session's ledger
  help          Show this help

Options (generate/footer):
  --model MODEL             Model ID (e.g., anthropic/claude-opus-4-6)
  --tokens N                Token count (auto-detected from OpenCode DB if omitted)
  --cli NAME                CLI name override (e.g., "OpenCode CLI")
  --cli-version VER         CLI version override (e.g., "1.3.3")
  --issue OWNER/REPO#NUM    GitHub issue ref for total time and token summing
  --issue-created ISO       Issue creation timestamp for total time
  --solved                  Use "Solved in Xm." instead of "Xm since this issue was created."
  --no-session              Skip session DB detection (for non-session automation)
  --session-type TYPE       Override session type (interactive, worker, routine)
  --time SECONDS            Override reported session duration in seconds
  --cache-hit-rate PCT      Override prompt cache hit rate percentage (0-100)

Options (record-child):
  --child SESSION_ID        Child session ID (task_id from Task tool) — required
  --parent SESSION_ID       Parent session ID (auto-detected if omitted)
  --tokens N                Child token count (auto-detected from DB if omitted)

Auto-detected fields (OpenCode 1.x/2.x, Antigravity App/CLI, Claude Code, Codex CLI, Gemini CLI):
  - Harness CLI name, URL, and version (including OpenCode V2 isolated installs)
  - Model ID (from OpenCode DB, transcript metadata, or runtime env vars)
  - Full token usage (input, output, cache and reasoning, plus child sessions)
  - Prompt cache hit rate (cache reads / all prompt tokens, plus cache writes when present)
  - Child subagent tokens (from ledger written by record-child)
  - Session time (duration since session start, interactive boundary, or worker attempt start)
  - Session type (interactive, worker, routine)
  - Issue total tokens (sum of all signature footers by the authenticated
    GitHub user on the issue's comments, plus current session tokens).
    Lower bound — workers killed before commenting are not counted.
  - Note: OpenCode DB is NOT queried in non-OpenCode runtimes (GH#17689).

Environment variables (override auto-detection):
  AIDEVOPS_SIG_CLI            CLI name
  AIDEVOPS_SIG_CLI_VERSION    CLI version
  AIDEVOPS_SIG_MODEL          Model ID
  AIDEVOPS_SIG_TOKENS         Token count
  AIDEVOPS_SIG_CACHE_HIT_RATE Prompt cache hit rate percentage (0-100)

Examples:
  # Auto-detect everything, just specify model
  gh-signature-helper.sh generate --model anthropic/claude-opus-4-6

  # Record a subagent's tokens after Task tool returns task_id
  gh-signature-helper.sh record-child --child ses_abc123

  # With explicit tokens (non-OpenCode runtimes)
  gh-signature-helper.sh record-child --child ses_abc123 --tokens 1500

  # With issue ref for total time (queries GitHub API)
  gh-signature-helper.sh footer --model anthropic/claude-sonnet-5-5 --issue owner/repo#42

  # Use in a gh issue comment
  FOOTER=$(gh-signature-helper.sh footer --model anthropic/claude-sonnet-5-5 --issue owner/repo#42)
  gh issue comment 42 --repo owner/repo --body "Comment body${FOOTER}"
EOF
	return 0
}

# =============================================================================
# main
# =============================================================================

main() {
	local command="${1:-help}"
	shift || true

	case "$command" in
	generate) cmd_generate "$@" ;;
	footer) cmd_footer "$@" ;;
	record-child) cmd_record_child "$@" ;;
	help | --help | -h) show_help ;;
	*)
		echo "Error: Unknown command: $command" >&2
		show_help >&2
		return 1
		;;
	esac
}

main "$@"
