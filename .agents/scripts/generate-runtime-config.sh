#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Unified Runtime Config Generator
# =============================================================================
# Single entry point for generating agent, command, and MCP configurations
# for all installed AI coding assistant runtimes.
#
# Replaces:
#   - generate-opencode-agents.sh   (924 lines)
#   - generate-claude-agents.sh     (879 lines)
#   - generate-opencode-commands.sh (1,439 lines)
#   - generate-claude-commands.sh   (860 lines)
#
# Architecture:
#   Phase 1: Load shared content definitions (agents, commands, MCPs)
#   Phase 2: For each installed runtime, generate config using adapters
#   Phase 3: Verify output integrity
#
# Sub-libraries (sourced below):
#   - generate-runtime-config-agents.sh   -- agent discovery & generation
#   - generate-runtime-config-commands.sh -- slash command deployment
#   - generate-runtime-config-mcp.sh      -- MCP registration, prompts, parity
#
# Dependencies:
#   - runtime-registry.sh (t1665.1) -- runtime detection and properties
#   - mcp-config-adapter.sh (t1665.2) -- MCP config transforms
#   - prompt-injection-adapter.sh (t1665.3) -- system prompt deployment
#
# Usage:
#   generate-runtime-config.sh [subcommand] [options]
#
# Subcommands:
#   all              Generate everything for all installed runtimes (default)
#   agents           Generate agent configs only
#   commands         Generate slash commands only
#   mcp              Register MCP servers only
#   prompts          Deploy system prompts only
#   --verify-parity  Compare output with old generators (regression test)
#   --runtime <id>   Generate for a specific runtime only
#   --dry-run        Show what would be generated without writing
#
# Part of t1665 (Runtime abstraction layer), subtask t1665.4.
# Bash 3.2 compatible.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1

# Source shared constants for print_info/print_warning/print_success/print_error
# shellcheck source=shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"

# Source runtime registry for detection and property lookups
# shellcheck source=runtime-registry.sh
source "${SCRIPT_DIR}/runtime-registry.sh"

# Source MCP config adapter (library mode)
# shellcheck source=mcp-config-adapter.sh
source "${SCRIPT_DIR}/mcp-config-adapter.sh"

# Source prompt injection adapter (library mode)
# shellcheck source=prompt-injection-adapter.sh
source "${SCRIPT_DIR}/prompt-injection-adapter.sh"

# --- Sub-libraries ---
# shellcheck source=./generate-runtime-config-agents.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/generate-runtime-config-agents.sh"

# shellcheck source=./generate-runtime-config-commands.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/generate-runtime-config-commands.sh"

# shellcheck source=./generate-runtime-config-mcp.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/generate-runtime-config-mcp.sh"

# =============================================================================
# Constants
# =============================================================================

AGENTS_DIR="${AIDEVOPS_AGENTS_DIR:-${HOME}/.aidevops/agents}"
# Bypass flag: set to true when --verify-parity is active so the cache is
# skipped and fresh outputs are generated for regression comparison.
# --dry-run is handled by main() before any generation call, so it never
# reaches _generate_for_runtime() and does not need a flag here.
_SKIP_CACHE=false
_MAIN_RUNTIME_SOURCE_HASH=""

# =============================================================================
# Cache check -- skip generation if source files haven't changed
# =============================================================================
# One hash file per runtime: ${AGENTS_DIR}/.runtime-config-source-hash-<id>
# Independent caches ensure an opencode-only change doesn't invalidate
# the claude-code cache, and vice versa.

RUNTIME_CACHE_HASH_FILE_PREFIX="${AGENTS_DIR}/.runtime-config-source-hash"
_RUNTIME_CACHE_HASH_DEFAULT_PREFIX="$RUNTIME_CACHE_HASH_FILE_PREFIX"

_runtime_file_content_hash() {
	local file_path="$1"
	local digest=""
	[[ -f "$file_path" ]] || return 1
	if command -v sha256sum >/dev/null 2>&1; then
		digest=$(sha256sum "$file_path" 2>/dev/null | awk '{print $1}') || return 1
	else
		digest=$(shasum -a 256 "$file_path" 2>/dev/null | awk '{print $1}') || return 1
	fi
	[[ -n "$digest" ]] || return 1
	printf 'content:%s\n' "$digest"
	return 0
}

_runtime_cache_hash_file() {
	local runtime_id="$1"
	if [[ -f "${AGENTS_DIR}/.bundle-manifest" ]] &&
		[[ "$RUNTIME_CACHE_HASH_FILE_PREFIX" == "$_RUNTIME_CACHE_HASH_DEFAULT_PREFIX" ||
			"$RUNTIME_CACHE_HASH_FILE_PREFIX" == "${AGENTS_DIR}/.runtime-config-source-hash" ]]; then
		printf '%s\n' "${HOME}/.aidevops/cache/runtime-config-source-hash-${runtime_id}"
		return 0
	fi
	printf '%s\n' "${RUNTIME_CACHE_HASH_FILE_PREFIX}-${runtime_id}"
	return 0
}

# Compute a stable hash of all files the generator reads.
# Includes: the script itself + source .md/.toml/.json files and generator
# .sh/.py libraries under AGENTS_DIR.
# For immutable runtime bundles (.bundle-manifest), hashes deterministic
# manifest fields (excluding volatile bundle_id) plus mutable custom/ and
# draft/ tiers so hashing traverses symlinked AGENTS_DIR accurately in ~10ms
# and stays stable across re-deploys of the same commit.
# Portable: uses _stat_translate_fmt from portable-stat.sh.
# If metadata collection fails entirely, returns a unique no-cache sentinel so
# the cache is safely bypassed rather than producing a stale constant hash.
compute_runtime_source_hash() {
	if [[ -n "${AIDEVOPS_RUNTIME_SOURCE_HASH:-}" && "${AIDEVOPS_RUNTIME_SOURCE_HASH}" != no-cache-* ]]; then
		printf '%s\n' "$AIDEVOPS_RUNTIME_SOURCE_HASH"
		return 0
	fi
	local metadata=""
	local mutable_dir=""
	_stat_translate_fmt '%n %s %Y' || { echo "no-cache-${RANDOM}"; return 0; }
	if [[ -f "${AGENTS_DIR}/.bundle-manifest" ]]; then
		metadata=$({
			_runtime_file_content_hash "${BASH_SOURCE[0]}" 2>/dev/null || true
			grep -v '^bundle_id=' "${AGENTS_DIR}/.bundle-manifest" 2>/dev/null || true
			for mutable_dir in "${AGENTS_DIR}/custom" "${AGENTS_DIR}/draft"; do
				[[ -d "$mutable_dir" ]] || continue
				find -H "$mutable_dir" -path "*/node_modules" -prune -o \
					-type f \( -name "*.md" -o -name "*.toml" -o -name "*.json" -o -name "*.sh" -o -name "*.py" \) \
					-print0 2>/dev/null | xargs -0 stat "$_STAT_FLAG" "$_STAT_FMT" 2>/dev/null || true
			done
		})
	else
		metadata=$({
			_runtime_file_content_hash "${BASH_SOURCE[0]}" 2>/dev/null || true
			find -H "$AGENTS_DIR" -path "*/node_modules" -prune -o \
				-type f \( -name "*.md" -o -name "*.toml" -o -name "*.json" -o -name "*.sh" -o -name "*.py" \) \
				-print0 2>/dev/null | xargs -0 stat "$_STAT_FLAG" "$_STAT_FMT" 2>/dev/null || true
		})
	fi

	# If metadata collection failed entirely, return a unique sentinel so the
	# cache is bypassed rather than storing a false constant-hash cache hit.
	[[ -z "$metadata" ]] && { echo "no-cache-${RANDOM}"; return 0; }

	echo "$metadata" | LC_ALL=C sort | shasum -a 256 | cut -d' ' -f1
	return 0
}

# GH#38922: the profile that agent-discovery.py used for the shared config
# (explicit non-isolated override, then the installed global binary, then the
# document default). The verifier must check that profile's keys.
_opencode_shared_profile_id() {
	local helper="$AGENTS_DIR/scripts/opencode-runtime-profile.py"
	local profile=""
	[[ -f "$helper" ]] && profile=$(python3 "$helper" shared 2>/dev/null)
	case "$profile" in
	v2) printf 'v2\n' ;;
	*) printf 'v1\n' ;;
	esac
	return 0
}

_opencode_managed_config_matches_source() {
	local profile=""
	profile=$(_opencode_shared_profile_id)
	python3 - "$profile" <<'PY'
import json
import os
import sys

config_path = os.path.expanduser("~/.config/opencode/opencode.json")

try:
    with open(config_path, "r", encoding="utf-8") as handle:
        config = json.load(handle)
except Exception:
    sys.exit(1)

def _has_anthropic_set_cache_key(cfg):
    for section, keys in (("providers", ("settings", "options")), ("provider", ("options", "settings"))):
        entries = cfg.get(section)
        if not isinstance(entries, dict):
            continue
        anthropic = entries.get("anthropic")
        if not isinstance(anthropic, dict):
            continue
        for key in keys:
            bucket = anthropic.get(key)
            if isinstance(bucket, dict) and "setCacheKey" in bucket:
                return True
        models = anthropic.get("models")
        if isinstance(models, dict):
            for model in models.values():
                if not isinstance(model, dict):
                    continue
                for key in keys:
                    bucket = model.get(key)
                    if isinstance(bucket, dict) and "setCacheKey" in bucket:
                        return True
    return False

if sys.argv[1] == "v2":
    ok = config.get("update") == "disable" and not _has_anthropic_set_cache_key(config)
    sys.exit(0 if ok else 1)
sys.exit(0 if config.get("autoupdate") is False else 1)
PY
	return $?
}

_opencode_agent_output_matches_source() {
	local agent_key="agent"
	[[ "$(_opencode_shared_profile_id)" == "v2" ]] && agent_key="agents"
	python3 - "$agent_key" <<'PY'
import json
import os
import sys

agents_dir = os.path.expanduser("~/.aidevops/agents")
config_path = os.path.expanduser("~/.config/opencode/opencode.json")
script_dir = os.path.expanduser("~/.aidevops/agents/scripts/lib")

sys.path.insert(0, script_dir)

try:
    from agent_config import discover_primary_agents
    from interactive_profiles import recorded_profiles
except Exception:
    sys.exit(1)

try:
    _primary_agents, sorted_agents, _filtered = discover_primary_agents(agents_dir)
except Exception:
    sys.exit(1)

try:
    with open(config_path, "r", encoding="utf-8") as handle:
        config = json.load(handle)
except Exception:
    sys.exit(1)

configured = config.get(sys.argv[1], {})
if not isinstance(configured, dict):
    sys.exit(1)

expected = set(sorted_agents.keys())
actual = {name for name, value in configured.items() if not (isinstance(value, dict) and value.get("disable") is True)}

# A previous install can have all the right names but the wrong selector.
# Skip operator overrides, including changes to the visibility flag alone.
managed = recorded_profiles(config_path)
for name, generated in sorted_agents.items():
    profile = configured.get(name)
    expected_hidden = generated.get("hidden")
    if not isinstance(profile, dict) or expected_hidden is None:
        continue
    if name in managed and profile != managed[name]:
        continue
    if generated["prompt"] != (profile.get("system") or profile.get("prompt")):
        continue
    if bool(profile.get("hidden")) != expected_hidden:
        sys.exit(1)
sys.exit(0 if expected <= actual else 1)
PY
	return $?
}

_opencode_command_output_matches_source() {
	local command_dir="$HOME/.config/opencode/command"
	local helper="${SCRIPT_DIR}/lib/runtime_commands.py"
	local source_file=""
	local command_name=""
	local deployed_file=""
	local expected_file=""

	[[ -d "$command_dir" ]] || return 1
	for command_name in $_HARDCODED_COMMAND_NAMES; do
		[[ -s "$command_dir/$command_name.md" ]] || return 1
	done
	_opencode_v2_commands verify "$command_dir" || return 1
	if [[ "${AIDEVOPS_COMMANDS_FORCE_BASH:-0}" != "1" && -f "$helper" ]] && command -v python3 >/dev/null 2>&1; then
		python3 "$helper" verify-opencode "$AGENTS_DIR" "$command_dir" "${_HARDCODED_COMMAND_NAMES:-}"
		return $?
	fi
	expected_file=$(mktemp) || return 1
	for source_file in "$AGENTS_DIR/commands"/*.md; do
		[[ -e "$source_file" ]] || continue
		command_name=$(basename "$source_file")
		deployed_file="$command_dir/$command_name"
		if [[ ! -f "$deployed_file" ]] || ! _copy_cmd_for_opencode "$source_file" "$expected_file" || ! cmp -s "$expected_file" "$deployed_file"; then
			rm -f "$expected_file"
			return 1
		fi
	done
	for source_file in "$AGENTS_DIR/scripts/commands"/*.md; do
		[[ -f "$source_file" ]] || continue
		command_name=$(basename "$source_file" .md)
		[[ "$command_name" == "SKILL" ]] && continue
		deployed_file="$command_dir/aidevops-$command_name.md"
		if [[ ! -f "$deployed_file" ]] || ! _copy_cmd_for_opencode "$source_file" "$expected_file" || ! cmp -s "$expected_file" "$deployed_file"; then
			rm -f "$expected_file"
			return 1
		fi
		# Bare alias (GH#33484). Main-agent/hardcoded names and user-kept
		# symlinks or non-regular entries are intentionally not alias-owned.
		_bare_command_alias_allowed "$command_name" "$AGENTS_DIR/commands" || continue
		deployed_file="$command_dir/$command_name.md"
		[[ -L "$deployed_file" ]] && continue
		[[ -e "$deployed_file" && ! -f "$deployed_file" ]] && continue
		if [[ ! -f "$deployed_file" ]] || ! cmp -s "$expected_file" "$deployed_file"; then
			rm -f "$expected_file"
			return 1
		fi
	done
	rm -f "$expected_file"
	return 0
}

_antigravity_output_matches_source() {
	local plugin_dir="${ANTIGRAVITY_CONFIG_DIR:-$HOME/.gemini/config}/plugins/aidevops"
	[[ -f "$plugin_dir/plugin.json" ]] || return 1
	local agents_flag commands_flag has_agents=0 has_skills=0
	agents_flag=$(rt_feature_agents antigravity 2>/dev/null || echo yes)
	commands_flag=$(rt_feature_commands antigravity 2>/dev/null || echo yes)
	compgen -G "$plugin_dir/agents/aidevops-*.md" >/dev/null 2>&1 && has_agents=1
	compgen -G "$plugin_dir/skills/aidevops-*/SKILL.md" >/dev/null 2>&1 && has_skills=1
	[[ "$agents_flag" == "yes" && "$has_agents" -eq 0 ]] && return 1
	[[ "$agents_flag" == "no" && "$has_agents" -eq 1 ]] && return 1
	[[ "$commands_flag" == "yes" && "$has_skills" -eq 0 ]] && return 1
	[[ "$commands_flag" == "no" && "$has_skills" -eq 1 ]] && return 1
	return 0
}

_runtime_output_matches_source() {
	local runtime_id="$1"
	local scope="${2:-all}"
	case "$runtime_id" in
	opencode)
		case "$scope" in
		all | verify | agents | mcp | prompts)
			_opencode_managed_config_matches_source || return 1
			;;
		esac
		case "$scope" in
		all | verify | agents)
			if [[ "$(rt_feature_agents "$runtime_id" 2>/dev/null || echo yes)" == "yes" ]]; then
				_opencode_agent_output_matches_source || return 1
			fi
			;;
		esac
		case "$scope" in
		all | verify | commands)
			if [[ "$(rt_feature_commands "$runtime_id" 2>/dev/null || echo yes)" == "yes" ]]; then
				_opencode_command_output_matches_source || return 1
			fi
			;;
		esac
		return 0
		;;
	antigravity)
		_antigravity_output_matches_source
		return $?
		;;
	*)
		return 0
		;;
	esac
}

_verify_runtime_output() {
	local runtime_id="$1"
	local display_name=""
	display_name=$(rt_display_name "$runtime_id") || display_name="$runtime_id"
	if _runtime_output_matches_source "$runtime_id"; then
		print_success "$display_name runtime configuration matches installed sources"
		return 0
	fi
	print_warning "$display_name runtime configuration is stale or incomplete"
	print_info "Run: aidevops setup --scope runtime-config"
	return 1
}

_run_verify_subcommand() {
	local target_runtime="$1"
	local verify_runtime=""
	local verify_failed=0

	if [[ -n "$target_runtime" ]]; then
		if ! rt_binary "$target_runtime" >/dev/null 2>&1; then
			print_error "Unknown runtime: $target_runtime"
			return 1
		fi
		_verify_runtime_output "$target_runtime"
		return $?
	fi
	while IFS= read -r verify_runtime; do
		[[ -z "$verify_runtime" ]] && continue
		_verify_runtime_output "$verify_runtime" || verify_failed=1
	done < <(rt_detect_installed)
	return "$verify_failed"
}

# =============================================================================
# Shared MCP Definitions -- defined once, consumed by all runtimes
# =============================================================================
# Universal JSON format: {"command":"...","args":[...],"env":{...}}
# These are registered via mcp-config-adapter.sh for each runtime.

# MCP loading policy categories
# Eager: start at runtime launch (used by all main agents)
# Lazy: start on-demand via subagents (default)

# Helper: get the package runner (bun x or npx)
_get_pkg_runner() {
	local bun_path
	bun_path=$(command -v bun 2>/dev/null || echo "")
	if [[ -n "$bun_path" ]]; then
		echo "bun"
	else
		echo "npx"
	fi
	return 0
}

# =============================================================================
# Main Orchestrator
# =============================================================================

_verify_generated_runtime_output() {
	local runtime_id="$1"
	local subcommand="$2"
	local display_name="$3"

	case "$subcommand" in
	all)
		_runtime_output_matches_source "$runtime_id" || {
			print_error "$display_name runtime output failed post-generation parity verification"
			return 1
		}
		;;
	commands)
		if [[ "$runtime_id" == "opencode" && "$(rt_feature_commands "$runtime_id" 2>/dev/null || echo yes)" == "yes" ]]; then
			_opencode_command_output_matches_source || {
				print_error "$display_name command output failed post-generation parity verification"
				return 1
			}
		fi
		;;
	esac
	if [[ "$runtime_id" == "opencode" && ( "$subcommand" == "all" || "$subcommand" == "commands" ) ]]; then
		print_info "OpenCode 2 reloads commands automatically; use /reload if needed"
	fi
	return 0
}

_runtime_cache_is_current() {
	local runtime_id="$1"
	local subcommand="$2"
	local display_name="$3"
	local current_hash="$4"
	local cache_hash_file="$5"
	local legacy_hash_file="${RUNTIME_CACHE_HASH_FILE_PREFIX}-${runtime_id}"
	local active_hash_file="$cache_hash_file"
	if [[ ! -f "$active_hash_file" && -f "$legacy_hash_file" ]]; then
		active_hash_file="$legacy_hash_file"
	fi
	[[ -f "$active_hash_file" ]] || return 1
	local stored_hash=""
	stored_hash=$(cat "$active_hash_file" 2>/dev/null || echo "")
	[[ "$current_hash" == "$stored_hash" ]] || return 1

	# Paranoia check: verify at least one expected output artefact exists before
	# declaring a cache hit -- handles deleted outputs after hash persistence.
	local output_ok=false
	case "$runtime_id" in
	opencode)
		[[ -f "$HOME/.config/opencode/AGENTS.md" ]] && output_ok=true
		;;
	claude-code)
		[[ -f "$HOME/.config/Claude/AGENTS.md" ]] && output_ok=true
		;;
	antigravity)
		[[ -f "${ANTIGRAVITY_CONFIG_DIR:-$HOME/.gemini/config}/plugins/aidevops/plugin.json" ]] && output_ok=true
		;;
	*)
		output_ok=true
		;;
	esac
	if [[ "$output_ok" == true ]] && _runtime_output_matches_source "$runtime_id" "$subcommand"; then
		print_info "$display_name config up to date (source unchanged) -- skipping generation"
		return 0
	fi
	if [[ "$output_ok" == true ]]; then
		print_info "$display_name config output is stale relative to source -- regenerating"
	fi
	return 1
}

_generate_for_runtime() {
	local runtime_id="$1"
	local subcommand="$2"
	local display_name
	display_name=$(rt_display_name "$runtime_id") || display_name="$runtime_id"
	local cache_hash_file=""
	local current_hash=""

	# Cache check -- skip regeneration when source files haven't changed.
	# Bypassed when _SKIP_CACHE=true (set by --verify-parity in main()).
	if [[ "$_SKIP_CACHE" == false ]]; then
		cache_hash_file=$(_runtime_cache_hash_file "$runtime_id")
		current_hash=$(compute_runtime_source_hash)
		_MAIN_RUNTIME_SOURCE_HASH="$current_hash"
		if _runtime_cache_is_current "$runtime_id" "$subcommand" "$display_name" "$current_hash" "$cache_hash_file"; then
			return 0
		fi
	fi

	print_info "Generating config for $display_name..."

	case "$subcommand" in
	all)
		# Agents
		case "$runtime_id" in
		opencode) _generate_agents_opencode ;;
		claude-code) _generate_agents_claude ;;
		*) print_info "No agent generation for $runtime_id" ;;
		esac

		# Commands
		_generate_commands_for_runtime "$runtime_id"

		# MCP -- always attempt generation. The mcp-config-adapter handles
		# per-runtime support detection internally (some runtimes like aider
		# use YAML config instead of a JSON config path).
		_generate_mcp_for_runtime "$runtime_id"

		# System prompts
		_generate_prompts_for_runtime "$runtime_id"
		;;
	agents)
		case "$runtime_id" in
		opencode) _generate_agents_opencode ;;
		claude-code) _generate_agents_claude ;;
		*) print_info "No agent generation for $runtime_id" ;;
		esac
		;;
	commands)
		_generate_commands_for_runtime "$runtime_id"
		;;
	mcp)
		_generate_mcp_for_runtime "$runtime_id"
		;;
	prompts)
		_generate_prompts_for_runtime "$runtime_id"
		;;
	esac

	_verify_generated_runtime_output "$runtime_id" "$subcommand" "$display_name" || return 1

	# Write the source hash after successful generation so the next invocation
	# can skip regeneration when inputs are unchanged.
	# Reuse current_hash computed at the top of this function -- avoids a
	# redundant stat scan across 1600+ files.
	if [[ "$_SKIP_CACHE" == false && -n "$cache_hash_file" && -n "$current_hash" ]]; then
		mkdir -p "$(dirname "$cache_hash_file")" 2>/dev/null || true
		printf '%s\n' "$current_hash" >"$cache_hash_file"
	fi

	return 0
}

usage() {
	local script_name
	script_name="$(basename "$0")"
	cat <<EOF
Usage: ${script_name} [subcommand] [options]

Unified runtime config generator for all AI coding assistant runtimes.

Subcommands:
  all              Generate everything for all installed runtimes (default)
  agents           Generate agent configs only
  commands         Generate slash commands only
  mcp              Register MCP servers only
  prompts          Deploy system prompts only
  verify           Verify generated runtime output matches installed sources

Options:
  --runtime <id>   Generate for a specific runtime only
  --force          Bypass the source cache without running other generators
  --verify-parity  Compare output with old generators (regression test)
  --dry-run        Show what would be generated without writing
  --help           Show this help

Supported runtimes: opencode, claude-code, codex, cursor, droid, gemini-cli,
                    windsurf, continue, kilo, kiro, aider, amp, kimi, qwen, antigravity

Examples:
  ${script_name}                          # Generate all for all installed runtimes
  ${script_name} agents                   # Generate agent configs only
  ${script_name} commands --runtime opencode  # Generate OpenCode commands only
  ${script_name} verify --runtime opencode    # Check OpenCode runtime parity
  ${script_name} --verify-parity          # Run regression test
EOF
	return 0
}

_compute_subagent_index_hash() {
	local source_hash="$1"
	local plugins_file="${HOME}/.config/aidevops/plugins.json"
	local plugin_meta="no-plugins"

	if [[ -f "$plugins_file" ]]; then
		plugin_meta=$(cat "$plugins_file" 2>/dev/null || echo "plugins-read-failed-${RANDOM}")
	fi
	printf '%s\n%s\n' "$source_hash" "$plugin_meta" | shasum -a 256 | cut -d' ' -f1
	return 0
}

_regenerate_subagent_index_if_needed() {
	local subcommand="$1"
	local subagent_index_helper="$AGENTS_DIR/scripts/subagent-index-helper.sh"
	local index_file="$AGENTS_DIR/subagent-index.toon"
	local hash_file="${AGENTS_DIR}/.subagent-index-source-hash"

	# Only agent-producing subcommands affect subagent-index.toon.
	# Per-runtime `commands`, `mcp`, and `prompts` invocations do not alter
	# agent discovery.
	case "$subcommand" in
	all | agents) ;;
	*) return 0 ;;
	esac

	if [[ ! -x "$subagent_index_helper" ]]; then
		return 0
	fi

	local current_index_hash="" stored_index_hash=""
	if [[ "$_SKIP_CACHE" == false ]]; then
		local source_hash="${_MAIN_RUNTIME_SOURCE_HASH:-}"
		if [[ -z "$source_hash" ]]; then
			source_hash=$(compute_runtime_source_hash)
		fi
		current_index_hash=$(_compute_subagent_index_hash "$source_hash")
		if [[ -f "$index_file" && -f "$hash_file" ]]; then
			stored_index_hash=$(cat "$hash_file" 2>/dev/null || echo "")
			if [[ -n "$current_index_hash" && "$current_index_hash" == "$stored_index_hash" ]]; then
				print_info "Subagent index up to date (source unchanged) -- skipping regeneration"
				return 0
			fi
		fi
	fi

	print_info "Regenerating subagent index..."
	if "$subagent_index_helper" generate 2>/dev/null; then
		if [[ "$_SKIP_CACHE" == false && -n "$current_index_hash" ]]; then
			printf '%s\n' "$current_index_hash" >"$hash_file"
		fi
		print_success "Subagent index regenerated"
	else
		print_warning "Subagent index generation encountered issues"
	fi
	return 0
}

main() {
	local subcommand="all"
	local target_runtime=""
	local verify_parity=false
	local dry_run=false
	_MAIN_RUNTIME_SOURCE_HASH=""

	# Parse arguments
	while [[ $# -gt 0 ]]; do
		case "$1" in
		all | agents | commands | mcp | prompts | verify)
			subcommand="$1"
			;;
		--runtime)
			shift
			target_runtime="${1:-}"
			if [[ -z "$target_runtime" ]]; then
				print_error "Missing runtime ID after --runtime"
				return 1
			fi
			;;
		--verify-parity)
			verify_parity=true
			;;
		--force)
			# Recovery bypasses caches without running the legacy parity generators.
			_SKIP_CACHE=true
			;;
		--dry-run)
			dry_run=true
			;;
		--help | -h)
			usage
			return 0
			;;
		*)
			print_error "Unknown argument: $1"
			usage
			return 1
			;;
		esac
		shift
	done

	# --verify-parity must generate fresh outputs for a valid regression comparison.
	if [[ "$verify_parity" == "true" ]]; then
		_SKIP_CACHE=true
	fi

	if [[ "$dry_run" == "true" ]]; then
		print_info "[DRY RUN] Would generate: $subcommand"
		if [[ -n "$target_runtime" ]]; then
			print_info "  Target runtime: $target_runtime"
		else
			print_info "  Target runtimes: all installed"
			# rt_detect_installed returns 1 when none found -- guard against set -e
			if ! rt_detect_installed; then
				print_info "  (none detected)"
			fi
		fi
		return 0
	fi

	if [[ "$subcommand" == "verify" ]]; then
		_run_verify_subcommand "$target_runtime"
		return $?
	fi

	# Generate for target runtime(s)
	if [[ -n "$target_runtime" ]]; then
		# Validate runtime ID
		if ! rt_binary "$target_runtime" >/dev/null 2>&1; then
			print_error "Unknown runtime: $target_runtime"
			return 1
		fi
		_generate_for_runtime "$target_runtime" "$subcommand"
	else
		# Generate for all installed runtimes that we support config generation for
		# Currently: opencode and claude-code have full support
		local runtime_id
		while IFS= read -r runtime_id; do
			[[ -z "$runtime_id" ]] && continue
			_generate_for_runtime "$runtime_id" "$subcommand"
		done < <(rt_detect_installed)
	fi

	# Regenerate subagent index (shared between runtimes, includes plugin namespaces)
	_regenerate_subagent_index_if_needed "$subcommand"

	# Verify parity if requested
	if [[ "$verify_parity" == "true" ]]; then
		_verify_parity
	fi

	print_success "Runtime config generation complete"
	return 0
}

# Allow sourcing without executing main
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	main "$@"
fi
