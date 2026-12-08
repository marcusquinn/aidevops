#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Configuration functions: setup_configs, set_permissions, ssh, aidevops-cli, opencode-config, claude-config, safety-hooks, validate, extract-prompts, drift-check
# Part of aidevops setup.sh modularization (t316.3)

# Shell safety baseline
set -Eeuo pipefail
IFS=$'\n\t'
# shellcheck disable=SC2154  # rc is assigned by $? in the trap string
trap 'rc=$?; echo "[ERROR] ${BASH_SOURCE[0]}:${LINENO} exit $rc" >&2' ERR
shopt -s inherit_errexit 2>/dev/null || true

setup_configs() {
	print_info "Setting up configuration files..."

	# Create configs directory if it doesn't exist
	mkdir -p configs

	# Copy template configs if they don't exist
	for template in configs/*.txt; do
		if [[ -f "$template" ]]; then
			config_file="${template%.txt}"
			if [[ ! -f "$config_file" ]]; then
				cp "$template" "$config_file"
				print_success "Created $(basename "$config_file")"
				print_warning "Please edit $(basename "$config_file") with your actual credentials"
			else
				print_info "Found existing config: $(basename "$config_file") - Skipping"
			fi
		fi
	done

	return 0
}

_install_aidevops_cli_copy() {
	local cli_source="$1"
	local cli_target="$2"
	local use_sudo="${3:-false}"
	local cli_temp="${cli_target}.tmp.$$"

	if [[ "$use_sudo" == "true" ]]; then
		if sudo install -m 0755 "$cli_source" "$cli_temp" && sudo mv -f "$cli_temp" "$cli_target"; then
			return 0
		fi
		sudo rm -f "$cli_temp" 2>/dev/null || true
		return 1
	fi

	if install -m 0755 "$cli_source" "$cli_temp" && mv -f "$cli_temp" "$cli_target"; then
		return 0
	fi
	rm -f "$cli_temp" 2>/dev/null || true
	return 1
}

install_aidevops_cli() {
	print_info "Installing aidevops CLI command..."

	# Use INSTALL_DIR (repo root, exported by setup.sh) — not BASH_SOURCE[0]
	# which resolves to .agents/scripts/setup/modules/ when sourced from setup.sh.
	local cli_source="${INSTALL_DIR:?INSTALL_DIR not set}/bin/aidevops"
	local orchestrator_source="$INSTALL_DIR/aidevops.sh"
	local deployed_root=""
	if declare -F resolve_aidevops_runtime_bundle_root >/dev/null 2>&1; then
		deployed_root=$(resolve_aidevops_runtime_bundle_root "$HOME/.aidevops/agents") || deployed_root=""
	fi
	if [[ -z "$deployed_root" ]]; then
		deployed_root="${AGENTS_DIR:?AGENTS_DIR not set}"
	fi
	local deployed_cli="${deployed_root}/aidevops.sh"
	local convergence_helper="${INSTALL_DIR}/.agents/scripts/aidevops-cli-converge-helper.sh"
	local deployed_version="${deployed_root}/VERSION"

	if [[ ! -f "$cli_source" || ! -f "$orchestrator_source" || ! -x "$convergence_helper" ]]; then
		print_warning "aidevops CLI sources not found under $INSTALL_DIR - skipping CLI installation"
		return 1
	fi

	# When no global launcher exists and /usr/local/bin is not writable, the
	# helper uses ~/.local/bin. Prepare current and future shell PATHs before its
	# required command-resolution gate. Never do this to hide a stale global.
	if [[ ! -e /usr/local/bin/aidevops && ! -w /usr/local/bin && ":$PATH:" != *":$HOME/.local/bin:"* ]]; then
		add_local_bin_to_path
	fi
	AIDEVOPS_CLI_NON_INTERACTIVE="${NON_INTERACTIVE:-true}" \
		"$convergence_helper" converge "$cli_source" "$orchestrator_source" "$deployed_cli" "$deployed_version" || return 1
	print_success "Installed and verified aidevops CLI command"

	return 0
}

# Helper: check for a generator script, run it, report result consistently
_run_generator() {
	local script_path="$1"
	local info_msg="$2"
	local success_msg="$3"
	local failure_msg="$4"
	shift 4
	local script_args=("$@")

	if [[ ! -f "$script_path" ]]; then
		print_warning "Generator script not found: $script_path"
		return 0
	fi

	print_info "$info_msg"
	# Use ${arr[@]+"${arr[@]}"} pattern for safe expansion under set -u when array may be empty
	if bash "$script_path" ${script_args[@]+"${script_args[@]}"}; then
		print_success "$success_msg"
		return 0
	fi
	print_warning "$failure_msg"
	return 1
}

update_opencode_config() {
	# Respect config (env var or config file)
	if ! is_feature_enabled manage_opencode_config 2>/dev/null; then
		print_info "OpenCode config management disabled via config (integrations.manage_opencode_config)"
		return 0
	fi

	print_info "Updating OpenCode configuration..."

	# Use the unified generator (t1665.4).
	if [[ -f ".agents/scripts/generate-runtime-config.sh" ]]; then
		_run_generator ".agents/scripts/generate-runtime-config.sh" \
			"Generating OpenCode configuration (unified)..." \
			"OpenCode configuration complete (agents, commands, MCPs, prompts)" \
			"OpenCode configuration encountered issues" \
			all --runtime opencode
	fi

	return 0
}

update_claude_config() {
	# Respect config (env var or config file)
	if ! is_feature_enabled manage_claude_config 2>/dev/null; then
		print_info "Claude config management disabled via config (integrations.manage_claude_config)"
		return 0
	fi

	print_info "Updating Claude Code configuration..."

	# Use the unified generator (t1665.4).
	if [[ -f ".agents/scripts/generate-runtime-config.sh" ]]; then
		_run_generator ".agents/scripts/generate-runtime-config.sh" \
			"Generating Claude Code configuration (unified)..." \
			"Claude Code configuration complete (agents, commands, MCPs, prompts)" \
			"Claude Code configuration encountered issues" \
			all --runtime claude-code
	fi

	return 0
}

# Install/refresh Claude Code safety hooks in ~/.aidevops/hooks and their
# settings registrations. Restored after GH#34128: the only real definition
# lived in tool-beads.sh, which the Beads retirement (#33270) deleted, leaving
# a no-op placeholder that froze deployed hooks. Prefer the repo helper being
# installed so hook sources match this setup run; fall back to the deployed copy.
# Non-critical: failures warn without aborting the rest of setup.
setup_safety_hooks() {
	print_info "Setting up Claude Code safety hooks..."

	if ! command -v python3 >/dev/null 2>&1; then
		print_warning "Python 3 not found - safety hooks require Python 3"
		return 0
	fi

	local helper_script="${INSTALL_DIR:-.}/.agents/scripts/install-hooks-helper.sh"
	if [[ ! -f "$helper_script" ]]; then
		helper_script="$HOME/.aidevops/agents/scripts/install-hooks-helper.sh"
	fi
	if [[ ! -f "$helper_script" ]]; then
		print_warning "install-hooks-helper.sh not found - skipping safety hooks"
		return 0
	fi

	local hook_rc=0
	if [[ -n "${INSTALL_DIR:-}" && -e "${INSTALL_DIR}/.git" ]]; then
		(cd "$INSTALL_DIR" && bash "$helper_script" install) || hook_rc=$?
	else
		bash "$helper_script" install || hook_rc=$?
	fi
	if [[ "$hook_rc" -eq 0 ]]; then
		print_success "Claude Code safety hooks installed"
	else
		print_warning "Safety hook installation encountered issues (non-critical); run: install-hooks-helper.sh install"
	fi
	return 0
}

_config_precompute_runtime_source_hash() {
	local generator_script="$1"
	if [[ -n "${AIDEVOPS_RUNTIME_SOURCE_HASH:-}" && "${AIDEVOPS_RUNTIME_SOURCE_HASH}" != no-cache-* ]]; then
		printf '%s\n' "$AIDEVOPS_RUNTIME_SOURCE_HASH"
		return 0
	fi
	[[ -f "$generator_script" ]] || return 1
	(
		# shellcheck source=/dev/null
		source "$generator_script" >/dev/null 2>&1 || exit 1
		compute_runtime_source_hash
	) 2>/dev/null || true
	return 0
}

# Unified runtime config update (t1665.4)
# Generates config for all installed runtimes in a single pass.
# Called by setup.sh as an alternative to separate update_opencode_config + update_claude_config.
# Respects per-runtime opt-outs (manage_opencode_config, manage_claude_config).
update_runtime_configs() {
	print_info "Updating runtime configurations..."
	local generator_script="${INSTALL_DIR:-.}/.agents/scripts/generate-runtime-config.sh"

	if [[ ! -f "$generator_script" ]]; then
		# Legacy fallback — use per-runtime update functions
		print_info "Unified generator not found — falling back to per-runtime updates"
		update_opencode_config
		update_claude_config
		update_codex_config || return $?
		update_antigravity_config_noncritical
		return 0
	fi

	# Build list of runtimes to generate, respecting opt-outs
	local runtimes_to_generate=()

	if is_feature_enabled manage_opencode_config 2>/dev/null; then
		runtimes_to_generate+=("opencode")
	else
		print_info "OpenCode config management disabled via config"
	fi

	if is_feature_enabled manage_claude_config 2>/dev/null; then
		runtimes_to_generate+=("claude-code")
	else
		print_info "Claude Code config management disabled via config"
	fi

	local precomputed_hash=""
	precomputed_hash=$(_config_precompute_runtime_source_hash "$generator_script")

	# Generate for each enabled runtime
	local runtime
	for runtime in "${runtimes_to_generate[@]}"; do
		AIDEVOPS_RUNTIME_SOURCE_HASH="$precomputed_hash" _run_generator "$generator_script" \
			"Generating configuration for $runtime..." \
			"$runtime configuration updated" \
			"$runtime configuration encountered issues" \
			all --runtime "$runtime" || return $?
	done

	# The incremental ai-session update uses this path too.
	update_codex_config || return $?
	update_antigravity_config_noncritical
	return 0
}

_config_scripts_dir() {
	cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd
	return $?
}

update_codex_config() {
	local helper_dir
	helper_dir="$(_config_scripts_dir)" || return 1
	# Only run if Codex is installed or config dir exists
	if [[ ! -d "${CODEX_HOME:-$HOME/.codex}" ]] && ! command -v codex >/dev/null 2>&1; then
		return 0
	fi

	print_info "Updating Codex configuration..."

	# Fix broken MCP_DOCKER entry (P0 — OrbStack/Colima don't support docker mcp)
	if type _fix_codex_docker_mcp &>/dev/null; then
		_fix_codex_docker_mcp || return 1
	fi

	# Deploy aidevops MCP servers to Codex config.toml
	_deploy_codex_mcps || return 1
	python3 "$helper_dir/codex-setup.py" all || return 1

	print_success "Codex configuration updated"
	return 0
}

# GH#39110: print the first Python that can parse TOML (tomllib on 3.11+, or
# tomli). macOS stock /usr/bin/python3 is 3.9 without tomli, so bare python3
# aborted setup before the scheduler stages ran.
_codex_toml_python() {
	local -a candidates=()
	local candidate=""
	if declare -F find_python3 >/dev/null 2>&1; then
		candidate=$(find_python3 2>/dev/null || true)
		[[ -n "$candidate" ]] && candidates+=("$candidate")
	fi
	candidates+=(python3.13 python3.12 python3.11 python3)
	for candidate in "${candidates[@]}"; do
		command -v "$candidate" >/dev/null 2>&1 || continue
		if "$candidate" -c 'import tomllib' >/dev/null 2>&1 ||
			"$candidate" -c 'import tomli' >/dev/null 2>&1; then
			printf '%s\n' "$candidate"
			return 0
		fi
	done
	return 1
}

# Reconcile known defaults and migrations while preserving custom TOML settings.
# A missing TOML parser skips this optional migration with a remedy instead of
# failing setup; real migration errors still return 1.
_deploy_codex_mcps() {
	local helper_dir toml_python=""
	helper_dir="$(_config_scripts_dir)" || return 1
	if ! toml_python=$(_codex_toml_python); then
		print_warning "Codex MCP config skipped: needs Python 3.11+ or tomli (run: python3 -m pip install --user tomli, or install Python 3.11+)"
		return 0
	fi
	"$toml_python" "$helper_dir/codex-mcp-config.py" || return 1
	return 0
}

# GH#39110: one optional runtime's config must not abort later setup stages.
update_codex_config_noncritical() {
	update_codex_config && return 0
	print_warning "Codex configuration update failed (non-critical); continuing setup"
	return 0
}

update_antigravity_config() {
	local helper_dir agy_config_dir
	helper_dir="$(_config_scripts_dir)" || return 1
	agy_config_dir="${ANTIGRAVITY_CONFIG_DIR:-$HOME/.gemini/config}"
	# Only run if Antigravity / agy is installed or its config/app dir exists
	if [[ ! -d "$agy_config_dir" && ! -d "$HOME/.gemini/antigravity" ]] && ! command -v agy >/dev/null 2>&1; then
		return 0
	fi

	print_info "Updating Antigravity / agy plugin..."
	python3 "$helper_dir/antigravity-setup.py" all || return 1
	print_success "Antigravity / agy plugin updated"
	return 0
}

# One optional runtime's plugin sync must not abort later setup stages.
update_antigravity_config_noncritical() {
	update_antigravity_config && return 0
	print_warning "Antigravity plugin update failed (non-critical); continuing setup"
	return 0
}

update_cursor_config() {
	# Only run if Cursor is installed or config dir exists
	if [[ ! -d "$HOME/.cursor" ]] && ! command -v cursor >/dev/null 2>&1 && ! command -v agent >/dev/null 2>&1; then
		return 0
	fi

	print_info "Updating Cursor configuration..."

	# Deploy aidevops MCP servers to Cursor mcp.json
	_deploy_cursor_mcps

	print_success "Cursor configuration updated"
	return 0
}

# Deploy standard aidevops MCP servers to ~/.cursor/mcp.json
# Cursor uses JSON format: { "mcpServers": { "name": { ... } } }
_deploy_cursor_mcps() {
	local config="$HOME/.cursor/mcp.json"
	mkdir -p "$HOME/.cursor"

	# Ensure config file exists with valid JSON
	if [[ ! -f "$config" ]]; then
		echo '{}' >"$config"
	fi

	# Use the json_set_nested helper from ai-cli-config.sh if available,
	# otherwise use python3 directly
	local mcp_count=0

	# Helper: add a JSON MCP entry if not already present
	# Increments mcp_count only when a new entry is actually added.
	_add_cursor_mcp() {
		local name="$1"
		local json_value="$2"

		if ! command -v python3 >/dev/null 2>&1; then
			print_warning "python3 not found - cannot update Cursor config"
			return 0
		fi

		local py_output
		py_output=$(
			python3 - "$config" "$name" "$json_value" <<'PYEOF'
import json, sys

file_path = sys.argv[1]
name = sys.argv[2]
value_json = sys.argv[3]

try:
    with open(file_path, 'r') as f:
        cfg = json.load(f)
except (FileNotFoundError, json.JSONDecodeError):
    cfg = {}

if "mcpServers" not in cfg or not isinstance(cfg["mcpServers"], dict):
    cfg["mcpServers"] = {}

old_playwright = {"command": "npx", "args": ["-y", "@playwright/mcp@0.0.79", "--headless", "--isolated"]}
existing = cfg["mcpServers"].get(name)
migrate = name == "playwright" and (
    existing == old_playwright or existing == dict(old_playwright, env={})
)
if name in cfg["mcpServers"] and not migrate:
    print(f"SKIP  = {name} (already configured)")
else:
    cfg["mcpServers"][name] = json.loads(value_json)
    with open(file_path, 'w') as f:
        json.dump(cfg, f, indent=2)
        f.write('\n')
    print(f"MIGRATED + {name}" if migrate else f"ADDED + {name}")
PYEOF
		) || true
		echo "  ${py_output#* }"
		if [[ "$py_output" == ADDED* ]]; then
			((++mcp_count))
		fi
		return 0
	}

	# --- context7 (library docs) ---
	_add_cursor_mcp "context7" '{"command":"npx","args":["-y","@upstash/context7-mcp@latest"]}'

	# --- Playwright MCP (GH#34111: private artifact cwd via launcher) ---
	_add_cursor_mcp "playwright" "$(printf '{"command":"bash","args":["%s","playwright","npx","-y","@playwright/mcp@0.0.79","--headless","--isolated"]}' "$HOME/.aidevops/agents/scripts/browser-mcp-launcher.sh")"

	# --- shadcn UI ---
	_add_cursor_mcp "shadcn" '{"command":"npx","args":["shadcn@latest","mcp"]}'

	# --- OpenAPI Search (remote, zero install) ---
	_add_cursor_mcp "openapi-search" '{"url":"https://openapi-mcp.openapisearch.com/mcp"}'

	# --- Cloudflare API (remote) ---
	_add_cursor_mcp "cloudflare-api" '{"url":"https://mcp.cloudflare.com/mcp"}'

	echo "  Done -- $mcp_count new MCP servers added to Cursor config"
	return 0
}

_deploy_commands_parallel() {
	local generator_script="$1"
	local source_hash="$2"
	shift 2
	local -a runtimes=("$@")
	local tmpdir=""
	tmpdir=$(mktemp -d) || return 1

	local -a pids=()
	local idx=0 rt=""
	for rt in "${runtimes[@]}"; do
		AIDEVOPS_RUNTIME_SOURCE_HASH="$source_hash" bash "$generator_script" commands --runtime "$rt" \
			</dev/null >"${tmpdir}/${idx}.log" 2>&1 &
		pids+=("$!")
		idx=$((idx + 1))
	done

	local deployed=0 failed=0 rc=0 display_name=""
	for idx in "${!runtimes[@]}"; do
		rt="${runtimes[$idx]}"
		rc=0
		wait "${pids[$idx]}" || rc=$?
		[[ -s "${tmpdir}/${idx}.log" ]] && cat "${tmpdir}/${idx}.log"
		if [[ "$rc" -eq 0 ]]; then
			deployed=$((deployed + 1))
		else
			display_name=$(rt_display_name "$rt" 2>/dev/null || echo "$rt")
			print_warning "Failed to deploy commands for $display_name"
			failed=$((failed + 1))
		fi
	done
	rm -rf "$tmpdir"

	_DEPLOY_CMDS_DEPLOYED="$deployed"
	_DEPLOY_CMDS_FAILED="$failed"
	return 0
}

# Deploy slash commands to every installed runtime that supports them.
#
# Background: update_opencode_config and update_claude_config already invoke
# the unified generator (.agents/scripts/generate-runtime-config.sh) for
# their runtimes. The other per-client update_*_config functions (Codex,
# Cursor, Droid, etc.) were written before the unified generator existed
# and only handle MCP registration. This function closes that gap by
# invoking the generator for every other installed client.
#
# Gated on rt_feature_commands so users can disable command installation
# per-runtime via AIDEVOPS_FEATURE_COMMANDS_<SUFFIX>=no. Clients with no
# _RT_COMMAND_DIR (windsurf, amp, kilo, aider) are skipped automatically.
#
# Fixes GH#18106 / t15474.
deploy_commands_to_all_runtimes() {
	local registry_script="${INSTALL_DIR:-.}/.agents/scripts/runtime-registry.sh"
	local generator_script="${INSTALL_DIR:-.}/.agents/scripts/generate-runtime-config.sh"

	if [[ ! -f "$registry_script" ]]; then
		print_warning "Runtime registry not found — runtime command reconciliation failed"
		return 1
	fi
	if [[ ! -f "$generator_script" ]]; then
		print_warning "Runtime config generator not found — runtime command reconciliation failed"
		return 1
	fi

	# Source registry if not already loaded
	if [[ -z "${_RUNTIME_REGISTRY_LOADED:-}" ]]; then
		# shellcheck source=/dev/null
		source "$registry_script"
	fi

	local runtime_id cmd_dir feature_flag display_name
	local deployed_count=0 skipped_count=0 failed_count=0
	local -a target_runtimes=()

	while IFS= read -r runtime_id; do
		case "$runtime_id" in
		opencode | claude-code) continue ;;
		esac

		cmd_dir=$(rt_command_dir "$runtime_id" 2>/dev/null || echo "")
		[[ -z "$cmd_dir" ]] && continue

		feature_flag=$(rt_feature_commands "$runtime_id" 2>/dev/null || echo "yes")
		if [[ "$feature_flag" != "yes" ]]; then
			display_name=$(rt_display_name "$runtime_id" 2>/dev/null || echo "$runtime_id")
			print_info "Commands installation disabled for $display_name (feature flag)"
			skipped_count=$((skipped_count + 1))
			continue
		fi
		target_runtimes+=("$runtime_id")
	done < <(rt_detect_installed 2>/dev/null)

	if [[ ${#target_runtimes[@]} -gt 0 ]]; then
		local source_hash=""
		source_hash=$(_config_precompute_runtime_source_hash "$generator_script")
		if [[ "${AIDEVOPS_DEPLOY_COMMANDS_SERIAL:-0}" == "1" || ${#target_runtimes[@]} -eq 1 ]]; then
			for runtime_id in "${target_runtimes[@]}"; do
				if AIDEVOPS_RUNTIME_SOURCE_HASH="$source_hash" bash "$generator_script" commands --runtime "$runtime_id" </dev/null; then
					deployed_count=$((deployed_count + 1))
				else
					display_name=$(rt_display_name "$runtime_id" 2>/dev/null || echo "$runtime_id")
					print_warning "Failed to deploy commands for $display_name"
					failed_count=$((failed_count + 1))
				fi
			done
		else
			_DEPLOY_CMDS_DEPLOYED=0
			_DEPLOY_CMDS_FAILED=0
			_deploy_commands_parallel "$generator_script" "$source_hash" "${target_runtimes[@]}" || return 1
			deployed_count="$_DEPLOY_CMDS_DEPLOYED"
			failed_count="$_DEPLOY_CMDS_FAILED"
		fi
	fi

	if [[ "$failed_count" -gt 0 ]]; then
		print_warning "Runtime command reconciliation failed for $failed_count runtime(s)"
		return 1
	fi

	if [[ $deployed_count -gt 0 ]]; then
		print_success "Deployed slash commands to $deployed_count additional runtime(s)"
	elif [[ $skipped_count -gt 0 ]]; then
		print_info "All remaining runtimes had commands installation disabled via feature flags"
	else
		print_info "No additional runtimes needed command deployment"
	fi
	return 0
}
