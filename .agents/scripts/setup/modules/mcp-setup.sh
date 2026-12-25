#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# MCP setup functions: install_mcp_packages, resolve_mcp_binary, localwp, seo, analytics, quickfile, browser-tools, opencode-plugins
# Part of aidevops setup.sh modularization (t316.3)

# Shell safety baseline
set -Eeuo pipefail
IFS=$'\n\t'
# shellcheck disable=SC2154  # rc is assigned by $? in the trap string
trap 'rc=$?; echo "[ERROR] ${BASH_SOURCE[0]}:${LINENO} exit $rc" >&2' ERR
shopt -s inherit_errexit 2>/dev/null || true

# shellcheck source=../_opencode_config_paths.sh
source "${BASH_SOURCE[0]%/*}/../_opencode_config_paths.sh"

# GH#38922: prefer the runtime-profile helper from this source tree.
_SETUP_MCP_OPENCODE_PROFILE_HELPER="${BASH_SOURCE[0]%/*}/../../opencode-runtime-profile.py"
_SETUP_MCP_OPENCODE_V2_SEED_HELPER="${BASH_SOURCE[0]%/*}/../_opencode_v2_seed.py"
_SETUP_MCP_OPENCODE_V2_OAUTH_POOL_MIGRATE_HELPER="${BASH_SOURCE[0]%/*}/../_opencode_v2_oauth_pool_migrate.py"
_SETUP_MCP_OPENCODE_V2_MCP_MIGRATE_HELPER="${BASH_SOURCE[0]%/*}/../../opencode_v2_mcp_migrate.py"
_SETUP_MCP_OPENCODE_V2_CRED_MIGRATE_HELPER="${BASH_SOURCE[0]%/*}/../../opencode_v2_credential_migrate.py"

_SETUP_GOOGLE_ANALYTICS_MCP_KEY="google-analytics-mcp"
_SETUP_GOOGLE_ANALYTICS_MCP_LABEL="Google Analytics MCP"

_mcp_package_supported_on_platform() {
	local package="$1"
	local platform="${2:-}"
	if [[ -z "$platform" ]]; then
		platform=$(uname -s 2>/dev/null || printf '%s' "unknown")
	fi
	if [[ "$package" == "@steipete/macos-automator-mcp" && "$platform" != "Darwin" ]]; then
		return 1
	fi
	return 0
}

_install_mcp_packages_node() {
	# Install/update Node.js MCP packages globally.
	# Security note: MCP servers run as persistent processes with access to conversation
	# context, credentials, and network. The packages below are from known/vetted sources.
	# Before adding new MCP packages to this list, verify the source repository and scan
	# dependencies with: npx @socketsecurity/cli npm info <package>
	# See: .agents/tools/mcp-toolkit/mcporter.md "Security Considerations"
	local -a node_mcps=(
		"chrome-devtools-mcp"
		"mcp-server-gsc"
		"@steipete/macos-automator-mcp"
		"@steipete/claude-code-mcp"
	)

	local installer="npm"
	if ! command -v npm &>/dev/null; then
		installer="bun"
	fi
	print_info "Using $installer to install/update Node.js MCP packages..."

	# Install reviewed pins where required; keep other MCPs current.
	local updated=0
	local failed=0
	local pkg
	for pkg in "${node_mcps[@]}"; do
		_mcp_package_supported_on_platform "$pkg" || continue
		local short_name="${pkg##*/}" # Strip @scope/ prefix for display
		local package_spec="${pkg}@latest"
		if run_with_spinner "Installing $short_name" npm_global_install "$package_spec"; then
			((++updated))
		else
			((++failed))
			print_warning "Failed to install/update $pkg"
		fi
	done

	if [[ $updated -gt 0 ]]; then
		print_success "$updated Node.js MCP packages installed/updated via $installer"
	fi
	if [[ $failed -gt 0 ]]; then
		print_warning "$failed packages failed (check network or package names)"
	fi
	return 0
}

# outscraper-mcp-server 0.1.2 imports mcp.server.fastmcp, removed in mcp 2.x,
# and does not constrain mcp itself (GH#34620). Drop the pin once upstream
# supports mcp 2.x.
OUTSCRAPER_MCP_CONSTRAINT='mcp<2'

_install_outscraper_mcp_server() {
	# Install with the constraint recorded in the uv receipt. Re-running install
	# is a no-op for a pinned tool and migrates an existing unpinned install;
	# the subsequent upgrade keeps the receipt constraint.
	print_info "Installing/updating outscraper-mcp-server via uv..."
	if ! uv tool install --with "$OUTSCRAPER_MCP_CONSTRAINT" outscraper-mcp-server >/dev/null 2>&1; then
		print_warning "Failed to install outscraper-mcp-server"
		return 0
	fi
	uv tool upgrade outscraper-mcp-server >/dev/null 2>&1 || true

	local tool_dir tool_python
	tool_dir=$(uv tool dir 2>/dev/null) || tool_dir=""
	tool_python="${tool_dir}/outscraper-mcp-server/bin/python"
	if [[ -n "$tool_dir" && -x "$tool_python" ]] &&
		! "$tool_python" -c "import outscraper_mcp_server" >/dev/null 2>&1; then
		print_warning "outscraper-mcp-server is installed but fails to import; reinstall with: uv tool install --force --with '${OUTSCRAPER_MCP_CONSTRAINT}' outscraper-mcp-server"
	fi
	return 0
}

_install_mcp_packages_python() {
	# Install/update Python MCP packages via pipx and uv.
	if command -v pipx &>/dev/null; then
		print_info "Installing/updating analytics-mcp via pipx..."
		if command -v analytics-mcp &>/dev/null; then
			pipx upgrade analytics-mcp >/dev/null 2>&1 || true
		else
			pipx install analytics-mcp >/dev/null 2>&1 || print_warning "Failed to install analytics-mcp"
		fi
	fi

	if command -v uv &>/dev/null && uv tool --help &>/dev/null; then
		_install_outscraper_mcp_server
	elif command -v uv &>/dev/null; then
		print_warning "uv is installed but too old to support 'tool' subcommand — skipping outscraper-mcp-server"
		print_info "Update uv with: curl -LsSf https://astral.sh/uv/install.sh | sh"
	fi
	return 0
}

install_mcp_packages() {
	# Check prerequisites before announcing setup (GH#5240)
	if ! command -v bun &>/dev/null && ! command -v npm &>/dev/null; then
		print_skip "MCP packages" "neither bun nor npm found" "Install bun: brew install oven-sh/bun/bun (or npm via Node.js)"
		setup_track_deferred "MCP packages" "Install bun or npm"
		return 0
	fi

	print_info "Installing MCP server packages globally (eliminates npx startup delay)..."

	_install_mcp_packages_node
	_install_mcp_packages_python

	# Update opencode.json with resolved full paths for all MCP binaries
	update_mcp_paths_in_opencode

	print_info "MCP servers will start instantly (no registry lookups on each launch)"
	return 0
}

resolve_mcp_binary_path() {
	local bin_name
	bin_name="$1"
	local resolved=""

	# Match the owner used by setup and the updater, even with Bun first on PATH.
	local npm_prefix="" path
	if command -v npm &>/dev/null; then
		npm_prefix=$(npm prefix -g 2>/dev/null) || npm_prefix=""
	fi
	if [[ "$npm_prefix" == /* && -x "$npm_prefix/bin/$bin_name" ]]; then
		printf '%s\n' "$npm_prefix/bin/$bin_name"
		return 0
	fi
	local search_paths=(
		"/opt/homebrew/bin/$bin_name"
		"/usr/local/bin/$bin_name"
		"$HOME/.npm-global/bin/$bin_name"
		"$HOME/.local/bin/$bin_name"
		"$HOME/.bun/bin/$bin_name"
	)

	for path in "${search_paths[@]}"; do
		if [[ -x "$path" ]]; then
			# #aidevops:trust-boundary (GH#43708): skip Homebrew binaries owned by another user.
			if declare -F aidevops_is_homebrew_prefix_path >/dev/null 2>&1 &&
				aidevops_is_homebrew_prefix_path "$path"; then
				aidevops_executable_is_self_or_root_trusted "$path" || continue
			fi
			resolved="$path"
			break
		fi
	done

	# Fallback: use command -v if in PATH (portable, POSIX-compliant)
	if [[ -z "$resolved" ]]; then
		resolved=$(command -v "$bin_name" 2>/dev/null || true)
	fi

	echo "$resolved"
	return 0
}

_update_mcp_paths_resolve_local_cmds() {
	# Resolve local MCP command binaries to full paths. Prints update count.
	local tmp_config="$1"
	local updated=0

	local mcp_keys
	mcp_keys=$(jq -r '.mcp | to_entries[] | select(.value.type == "local") | select(.value.command != null) | .key' "$tmp_config" 2>/dev/null)

	while IFS= read -r mcp_key; do
		[[ -z "$mcp_key" ]] && continue

		local current_cmd
		current_cmd=$(jq -r --arg k "$mcp_key" '.mcp[$k].command[0]' "$tmp_config" 2>/dev/null)

		# Skip if already a full path
		if [[ "$current_cmd" == /* ]]; then
			# Verify the path still exists; resolve stale paths
			if [[ ! -x "$current_cmd" || "$current_cmd" == "$HOME/.bun/bin/"* ]]; then
				local bin_name
				bin_name=$(basename "$current_cmd")
				local new_path
				new_path=$(resolve_mcp_binary_path "$bin_name")
				if [[ -n "$new_path" && "$new_path" != "$current_cmd" ]]; then
					jq --arg k "$mcp_key" --arg p "$new_path" '.mcp[$k].command[0] = $p' "$tmp_config" >"${tmp_config}.new" && mv "${tmp_config}.new" "$tmp_config"
					((++updated))
				fi
			fi
			continue
		fi

		# Skip docker (container runtime) and node (resolved separately)
		case "$current_cmd" in
		docker | node) continue ;;
		esac

		local full_path
		full_path=$(resolve_mcp_binary_path "$current_cmd")

		if [[ -n "$full_path" && "$full_path" != "$current_cmd" ]]; then
			jq --arg k "$mcp_key" --arg p "$full_path" '.mcp[$k].command[0] = $p' "$tmp_config" >"${tmp_config}.new" && mv "${tmp_config}.new" "$tmp_config"
			((++updated))
		fi
	done <<<"$mcp_keys"

	echo "$updated"
	return 0
}

_update_mcp_paths_resolve_node_cmds() {
	# Resolve 'node' commands to full path (e.g., quickfile, amazon-order-history).
	# These use ["node", "/path/to/index.js"] — node itself should be resolved.
	# Prints update count.
	local tmp_config="$1"
	local updated=0

	local node_path
	node_path=$(resolve_mcp_binary_path "node")
	if [[ -n "$node_path" ]]; then
		local node_mcp_keys
		node_mcp_keys=$(jq -r '.mcp | to_entries[] | select(.value.type == "local") | select(.value.command != null) | select(.value.command[0] == "node") | .key' "$tmp_config" 2>/dev/null)
		local mcp_key
		while IFS= read -r mcp_key; do
			[[ -z "$mcp_key" ]] && continue
			jq --arg k "$mcp_key" --arg p "$node_path" '.mcp[$k].command[0] = $p' "$tmp_config" >"${tmp_config}.new" && mv "${tmp_config}.new" "$tmp_config"
			((++updated))
		done <<<"$node_mcp_keys"
	fi

	echo "$updated"
	return 0
}

update_mcp_paths_in_opencode() {
	local opencode_config
	opencode_config=$(find_opencode_config) || return 0

	if [[ ! -f "$opencode_config" ]]; then
		return 0
	fi

	if ! command -v jq &>/dev/null; then
		return 0
	fi

	local tmp_config
	tmp_config=$(mktemp)
	trap 'rm -f "${tmp_config:-}"' RETURN
	cp "$opencode_config" "$tmp_config"

	local updated=0
	local local_count node_count
	local_count=$(_update_mcp_paths_resolve_local_cmds "$tmp_config")
	node_count=$(_update_mcp_paths_resolve_node_cmds "$tmp_config")
	updated=$((local_count + node_count))

	if [[ $updated -gt 0 ]]; then
		create_backup_with_rotation "$opencode_config" "opencode"
		mv "$tmp_config" "$opencode_config"
		print_success "Updated $updated MCP commands to use full binary paths in opencode.json"
	else
		rm -f "$tmp_config"
	fi

	return 0
}

setup_localwp_mcp() {
	# Check prerequisites before announcing setup (GH#5240)
	local localwp_found=false
	if [[ -d "/Applications/Local.app" ]] || [[ -d "$HOME/Applications/Local.app" ]]; then
		localwp_found=true
	fi

	if [[ "$localwp_found" != "true" ]]; then
		print_skip "LocalWP MCP" "LocalWP not installed" "Install from https://localwp.com/ then re-run setup"
		setup_track_skipped "LocalWP MCP" "LocalWP not installed"
		return 0
	fi

	if ! command -v npm &>/dev/null; then
		print_skip "LocalWP MCP" "npm not found" "Install Node.js and npm first"
		setup_track_deferred "LocalWP MCP" "Install Node.js/npm, then re-run setup"
		return 0
	fi

	# Prerequisites met — proceed with setup
	print_info "Setting up LocalWP MCP server..."

	if command -v mcp-local-wp &>/dev/null; then
		print_success "LocalWP MCP server already installed"
		setup_track_configured "LocalWP MCP"
		return 0
	fi

	print_info "LocalWP MCP server enables AI assistants to query WordPress databases"
	local install_mcp
	setup_prompt install_mcp "Install LocalWP MCP server (@verygoodplugins/mcp-local-wp)? [Y/n]: " "Y"

	if [[ "$install_mcp" =~ ^[Yy]?$ ]]; then
		if run_with_spinner "Installing LocalWP MCP server" npm_global_install "@verygoodplugins/mcp-local-wp"; then
			print_info "Start with: ~/.aidevops/agents/scripts/localhost-helper.sh start-mcp"
			print_info "Or configure in OpenCode MCP settings for auto-start"
			setup_track_configured "LocalWP MCP"
		else
			print_info "Try manually: sudo npm install -g @verygoodplugins/mcp-local-wp"
		fi
	else
		print_info "Skipped LocalWP MCP server installation"
		print_info "Install later: npm install -g @verygoodplugins/mcp-local-wp"
	fi

	return 0
}

_setup_browser_tools_dev_browser() {
	local tool="dev-browser"
	# An installed release binary needs neither Node nor npm at runtime.
	if ! command -v dev-browser &>/dev/null && ! command -v npm &>/dev/null; then
		print_skip "$tool" "npm is unavailable" "Install Node.js with npm, then rerun setup"
		setup_track_deferred "$tool" "Install Node.js with npm, then run dev-browser-helper.sh setup"
		return 0
	fi

	print_info "Installing dev-browser (stateful browser automation)..."
	local helper="${INSTALL_DIR:-.}/.agents/scripts/dev-browser-helper.sh"
	[[ -f "$helper" ]] || helper="$HOME/.aidevops/agents/scripts/dev-browser-helper.sh"
	local dev_browser_output
	if dev_browser_output=$(bash "$helper" setup 2>&1); then
		printf '%s\n' "$dev_browser_output"
		setup_track_configured "dev-browser v1 CLI"
	else
		print_warning "dev-browser setup failed:"
		printf '%s\n' "$dev_browser_output"
		setup_track_deferred "$tool" "Run dev-browser-helper.sh setup; check npm global PATH and npm rebuild -g dev-browser"
	fi
	return 0
}

_setup_browser_tools_playwright() {
	# Install the framework-owned Playwright package and browsers (chromium,
	# firefox, webkit) into ~/.aidevops/runtimes/playwright (GH#32589).
	# playwright-runtime.mjs owns the version pin and resolves this prefix
	# without npx, whose --no-install cache reuse goes stale on every release.
	print_info "Setting up Playwright..."

	local runtime_script="${INSTALL_DIR:-.}/.agents/scripts/playwright-runtime.mjs"
	[[ -f "$runtime_script" ]] || runtime_script="$HOME/.aidevops/agents/scripts/playwright-runtime.mjs"
	local install_command="node ~/.aidevops/agents/scripts/playwright-runtime.mjs install chromium firefox webkit"

	# runtime-check prints its JSON status on stdout even when not ready. It
	# accepts a valid AIDEVOPS_PLAYWRIGHT_EXECUTABLE in place of bundled Chromium
	# and reports it as configuredExecutable (GH#36181).
	local runtime_status=""
	if runtime_status=$(node "$runtime_script" runtime-check 2>/dev/null); then
		print_success "Framework Playwright runtime already installed"
		if [[ "$runtime_status" == *'"chromiumExecutable":null'* && "$runtime_status" == *'"configuredExecutable":"'* ]]; then
			print_info "Using configured Playwright browser; bundled Chromium is not required"
		fi
		print_info "Playwright MCP runs via: bash ~/.aidevops/agents/scripts/browser-mcp-launcher.sh playwright npx -y @playwright/mcp@0.0.79 --headless --isolated"
		return 0
	fi

	# A valid AIDEVOPS_PLAYWRIGHT_EXECUTABLE replaces bundled Chromium, so a pin
	# bump must not re-download the build the operator retired (GH#36190).
	# Array, not a string: this module sets IFS=$'\n\t', which breaks word splitting.
	local -a install_browsers=(chromium firefox webkit)
	if [[ "$runtime_status" == *'"configuredExecutable":"'* ]]; then
		install_browsers=(firefox webkit)
		print_info "Using configured Playwright browser; skipping bundled Chromium download"
	fi
	local browser_list
	browser_list=$(
		IFS=' '
		echo "${install_browsers[*]}"
	)
	install_command="node ~/.aidevops/agents/scripts/playwright-runtime.mjs install ${browser_list}"

	local install_playwright
	setup_prompt install_playwright "Install Playwright with browsers (${browser_list})? [Y/n]: " "Y"

	if [[ "$install_playwright" =~ ^[Yy]?$ ]]; then
		print_info "Installing framework Playwright runtime and browsers..."
		if node "$runtime_script" install "${install_browsers[@]}"; then
			print_success "Playwright runtime and browsers installed"
		else
			print_warning "Playwright installation failed"
			print_info "Run manually: ${install_command}"
		fi
	else
		print_info "Skipped Playwright installation"
		print_info "Install later with: ${install_command}"
	fi

	print_info "Playwright MCP runs via: bash ~/.aidevops/agents/scripts/browser-mcp-launcher.sh playwright npx -y @playwright/mcp@0.0.79 --headless --isolated"
	return 0
}

# OpenCode browse (GH#37155): drives the user's own Chromium-family browser via
# the browse extension. Installs only when missing and a supported browser is
# present; browse self-updates afterwards, so updates never reopen pairing.
setup_opencode_browse() {
	local helper="${INSTALL_DIR:-.}/.agents/scripts/opencode-browse-helper.sh"
	[[ -f "$helper" ]] || helper="$HOME/.aidevops/agents/scripts/opencode-browse-helper.sh"
	[[ -f "$helper" ]] || return 0
	local helper_command=""
	printf -v helper_command 'bash %q' "$helper"

	if [[ "${AIDEVOPS_OPENCODE_BROWSE:-1}" == "0" ]]; then
		print_info "OpenCode browse: skipped (AIDEVOPS_OPENCODE_BROWSE=0)"
		return 0
	fi
	if bash "$helper" installed; then
		# Keep %q quoting literal; setup print helpers interpret backslash escapes.
		printf '%b[SUCCESS]%b %s\n' "$GREEN" "$NC" "OpenCode browse installed (self-updating; status: $helper_command status; pair: $helper_command pair)"
		# GH#43209: reconcile any direct `browse install` MCP overrides in V1/V2 configs.
		bash "$helper" reconcile --auto-safe || true
		return 0
	fi
	if [[ "${CI:-}" == "true" || "${GITHUB_ACTIONS:-}" == "true" ]]; then
		return 0
	fi

	local browsers=""
	if ! browsers=$(bash "$helper" detect 2>/dev/null); then
		print_info "OpenCode browse: no supported Chromium-family browser found; skipping"
		return 0
	fi
	browsers=$(printf '%s\n' "$browsers" | cut -f1 | paste -sd ',' - | sed 's/,/, /g')
	print_info "OpenCode browse lets agents use your own browser tabs (found: ${browsers})"

	local install_browse=""
	setup_prompt install_browse "Install OpenCode browse CLI? [Y/n]: " "Y"
	if [[ ! "$install_browse" =~ ^[Yy]?$ ]]; then
		printf '%b[INFO]%b %s\n' "$BLUE" "$NC" "Skipped OpenCode browse. Install later: $helper_command install"
		return 0
	fi

	local -a browse_args=()
	if [[ "${NON_INTERACTIVE:-false}" == "true" ]] || [[ ! -t 0 ]]; then
		browse_args=(--no-wait)
	fi
	if ! bash "$helper" install ${browse_args[@]+"${browse_args[@]}"}; then
		print_warning "OpenCode browse installation failed"
		printf '%b[INFO]%b %s\n' "$BLUE" "$NC" "Run manually: $helper_command install"
	fi
	return 0
}

setup_browser_tools() {
	print_info "Setting up browser automation tools..."

	local has_node=false

	# Check Node.js (for Playwright)
	if command -v node &>/dev/null; then
		has_node=true
	fi

	# dev-browser embeds its runtime; defer cleanly without an install manager.
	_setup_browser_tools_dev_browser

	# Playwright MCP (cross-browser testing automation)
	[[ "$has_node" == "true" ]] && _setup_browser_tools_playwright

	# OpenCode browse (the user's own browser, extension-paired)
	setup_opencode_browse

	if [[ "$has_node" == "true" ]]; then
		print_info "Interactive-only existing tabs: https://chromewebstore.google.com/detail/playwright-extension/mmlmfjhmonkocbjadbfplnigmagldckm"
		print_info "Store its profile token: aidevops secret set PLAYWRIGHT_MCP_EXTENSION_TOKEN"
		print_info "Launch interactively: PLAYWRIGHT_MCP_EXTENSION=1 aidevops secret PLAYWRIGHT_MCP_EXTENSION_TOKEN -- opencode"
		print_info "Browser tools: standalone Playwright (Brave preferred), dev-browser (stateful), Stagehand (AI)"
	else
		print_info "Browser tools: dev-browser (stateful), Stagehand (AI)"
	fi
	return 0
}

_setup_opencode_plugins_remove_cursor_oauth() {
	# Remove the broken opencode-cursor-oauth plugin if present.
	# The opencode-cursor-oauth npm plugin crashes during startup and
	# silently prevents ALL plugins from loading (including ours).
	# Filed: https://github.com/ephraimduncan/opencode-cursor/issues/15
	# Re-enable when the upstream fix is released.
	local opencode_config="$1"
	local cursor_plugin="opencode-cursor-oauth"

	local cursor_present
	cursor_present=$(jq --arg p "$cursor_plugin" \
		'[((.plugin // []) + (.plugins // []))[] | select(. == $p)] | length' \
		"$opencode_config" 2>/dev/null || echo "0")
	if [[ "$cursor_present" -gt 0 ]]; then
		local tmp_cursor="${opencode_config}.tmp.$$"
		if jq --arg p "$cursor_plugin" \
			'.plugin = [(.plugin // [])[] | select(. != $p)]
			| .plugins = [(.plugins // [])[] | select(. != $p)]' \
			"$opencode_config" >"$tmp_cursor" 2>/dev/null; then
			mv "$tmp_cursor" "$opencode_config"
			print_warning "Removed opencode-cursor-oauth plugin (crashes all plugin loading)"
			print_info "  Filed: https://github.com/ephraimduncan/opencode-cursor/issues/15"
		else
			rm -f "$tmp_cursor"
			print_warning "Failed to remove opencode-cursor-oauth plugin from opencode.json (file: $opencode_config)"
		fi
	fi
	return 0
}

_setup_opencode_plugins_register_file_url() {
	# Mechanism 1: register aidevops plugin via file:// URL in opencode.json.
	# Also removes the broken opencode-cursor-oauth plugin if present.
	# Prints only "true" or "false" on stdout (callers capture it); progress
	# messages go to stderr so they cannot corrupt the captured status.
	local opencode_config="$1"
	local aidevops_plugin_entrypoint="$2"
	local plugin_key="${3:-plugin}"
	local other_plugin_key="plugin"
	[[ "$plugin_key" == "plugin" ]] && other_plugin_key="plugins"
	local plugin_url="file://${aidevops_plugin_entrypoint}"

	if ! command -v jq &>/dev/null; then
		print_info "jq not installed — cannot update opencode.json plugin array" >&2
		echo "false"
		return 0
	fi

	# Reconcile both keys even when the desired URL is already present: an old
	# managed entry may still coexist with it after an interrupted migration.
	local already_registered
	local managed_prefix="file://${HOME}/.aidevops/agents/plugins/opencode-aidevops/"
	local stable_prefix="file://${HOME}/.aidevops/plugins/opencode-aidevops/"
	already_registered=$(jq --arg url "$plugin_url" --arg key "$plugin_key" --arg other "$other_plugin_key" \
		--arg prefix "$managed_prefix" --arg stable "$stable_prefix" --arg kind string \
		'(has($other) | not) and ([(.[$key] // [])[] | select(type == $kind and (startswith($prefix) or startswith($stable)))] == [$url])' \
		"$opencode_config" || echo "0")

	if [[ "$already_registered" != "true" ]]; then
		local tmp_config="${opencode_config}.tmp.$$"
		if jq --arg url "$plugin_url" --arg key "$plugin_key" --arg other "$other_plugin_key" \
			--arg prefix "$managed_prefix" --arg stable "$stable_prefix" \
			'.[$key] = (((.[$key] // []) + (.[$other] // []))
			| map(select((type != "string") or ((startswith($prefix) or startswith($stable)) | not)))
			+ [$url] | unique) | del(.[$other])' \
			"$opencode_config" >"$tmp_config"; then
			mv "$tmp_config" "$opencode_config"
			print_success "aidevops plugin registered in opencode.json" >&2
		else
			rm -f "$tmp_config"
			print_warning "Failed to update opencode.json plugin array (file: $opencode_config)" >&2
			echo "false"
			return 0
		fi
	else
		print_success "aidevops plugin already registered in opencode.json" >&2
	fi

	[[ "$other_plugin_key" == plugin ]] || _setup_opencode_plugins_remove_cursor_oauth "$opencode_config" >&2

	echo "true"
	return 0
}

_setup_opencode_v1_register_tui_plugin() {
	# OpenCode 1.x loads TUI plugins from tui.json, not opencode.json. Register
	# the aidevops TUI entry and disable the built-ins it replaces (MCP sidebar
	# section that starts collapsed; sidebar footer with the AIDevOps version).
	# Existing plugin_enabled values win so a user override is never reverted.
	local opencode_config_dir="$1"
	local tui_entrypoint="$2"
	local tui_config="${opencode_config_dir}/tui.json"
	local plugin_url="file://${tui_entrypoint}"
	local tmp_config=""

	[[ -f "$tui_entrypoint" ]] || return 0
	if ! command -v jq &>/dev/null; then
		print_info "jq not installed — cannot register the aidevops OpenCode TUI plugin"
		return 0
	fi
	if [[ ! -e "$tui_config" && -e "${opencode_config_dir}/tui.jsonc" ]]; then
		print_info "tui.jsonc found — add the aidevops TUI plugin manually: $plugin_url"
		return 0
	fi
	mkdir -p "$opencode_config_dir" || return 0
	[[ -e "$tui_config" ]] || printf '{}\n' >"$tui_config" || return 0

	tmp_config="${tui_config}.tmp.$$"
	if ! jq --arg url "$plugin_url" \
		'.plugin = (((.plugin // [])
			| map(select((type != "string") or (contains("/plugins/opencode-aidevops/") | not))))
			+ [$url])
		| .plugin_enabled = ({"internal:sidebar-mcp": false, "internal:sidebar-footer": false}
			+ (.plugin_enabled // {}))' \
		"$tui_config" >"$tmp_config" 2>/dev/null; then
		rm -f "$tmp_config"
		print_warning "Failed to register the aidevops TUI plugin (file: $tui_config)"
		return 0
	fi
	if cmp -s "$tmp_config" "$tui_config"; then
		rm -f "$tmp_config"
		print_success "aidevops TUI plugin already registered in tui.json"
		return 0
	fi
	mv "$tmp_config" "$tui_config"
	print_success "aidevops TUI plugin registered in tui.json"
	return 0
}

_setup_opencode_plugins_register_symlink() {
	# Mechanism 2: symlink in ~/.config/opencode/plugins/ (belt-and-suspenders).
	local plugins_dir="$1"
	local aidevops_plugin_src="$2"
	local aidevops_plugin_dst="$3"

	mkdir -p "$plugins_dir"
	if [[ -L "$aidevops_plugin_dst" ]]; then
		if [[ ! -e "$aidevops_plugin_dst" ]]; then
			print_warning "Broken aidevops plugin symlink detected; recreating"
			ln -sfn "$aidevops_plugin_src" "$aidevops_plugin_dst"
		fi
	elif [[ ! -d "$aidevops_plugin_dst" ]]; then
		ln -sfn "$aidevops_plugin_src" "$aidevops_plugin_dst"
	fi
	return 0
}

_setup_opencode_plugins_remove_managed_symlink() {
	# OpenCode V2 rejects a second plugin with the same ID ("Duplicate plugin
	# ID: aidevops"), so the auto-discovered symlink must not coexist with the
	# config entry. Remove only symlinks that setup created; never user files.
	local aidevops_plugin_dst="$1"
	local link_target=""

	[[ -L "$aidevops_plugin_dst" ]] || return 0
	link_target=$(readlink "$aidevops_plugin_dst" 2>/dev/null || true)
	case "$link_target" in
	"$HOME/.aidevops/agents/plugins/opencode-aidevops" | "$HOME/.aidevops/agents/plugins/opencode-aidevops/"* | \
		"$HOME/.aidevops/plugins/opencode-aidevops" | "$HOME/.aidevops/plugins/opencode-aidevops/"*) ;;
	*) return 0 ;;
	esac
	if rm -f "$aidevops_plugin_dst"; then
		print_info "Removed duplicate aidevops plugin symlink: $aidevops_plugin_dst"
	else
		print_warning "Could not remove duplicate aidevops plugin symlink: $aidevops_plugin_dst"
	fi
	return 0
}

_setup_opencode_plugins_print_pool_guidance() {
	# Print OAuth pool authentication instructions for OpenCode v1.2.30+.
	local pool_plugin_registered="$1"
	local binary_name="${2:-opencode}"

	if [[ "$pool_plugin_registered" == "true" ]]; then
		print_info "Use the aidevops OAuth pool (provided by the aidevops plugin above):"
		print_info "  1. Run: $binary_name auth login"
		print_info "  2. Select: 'Anthropic Pool' (added by aidevops plugin)"
		print_info "  3. Enter your Claude account email"
		print_info "  4. Complete the OAuth flow in your browser"
		print_info "  5. Repeat to add more accounts for automatic rotation"
		print_info "  6. Switch to 'Anthropic' provider and select a model to start chatting"
		print_info ""
		print_info "For Cursor Pro accounts:"
		print_info "  Run: $binary_name auth login --provider cursor"
		print_info ""
		print_info "  Health check: /models-pool-check"
		print_info "  Manage accounts: /model-accounts-pool list|status|remove"
	else
		print_warning "aidevops OpenCode plugin was not registered; 'Anthropic Pool' may be unavailable"
		print_info "Re-run aidevops setup to register the plugin, then run: $binary_name auth login"
	fi
	return 0
}

_setup_opencode_plugins_resolve_binary() {
	local binary_name="${1:-opencode}"
	local profile="${2:-v1}"
	local resolved=""
	local receipt_value=""
	local receipt="${HOME}/.aidevops/.opencode-${profile}-bin-resolved"

	resolved=$(command -v "$binary_name" 2>/dev/null || true)
	if [[ -r "$receipt" ]]; then
		IFS= read -r receipt_value <"$receipt" || receipt_value=""
	fi

	local candidate=""
	for candidate in \
		"$resolved" \
		"$receipt_value" \
		"${HOME}/.local/bin/${binary_name}" \
		"/opt/homebrew/bin/${binary_name}" \
		"/usr/local/bin/${binary_name}" \
		"${HOME}/.npm-global/bin/${binary_name}" \
		"${HOME}/.bun/bin/${binary_name}"; do
		[[ -n "$candidate" && -x "$candidate" ]] || continue
		# #aidevops:trust-boundary (GH#43708): skip Homebrew binaries owned by another user.
		if declare -F aidevops_is_homebrew_prefix_path >/dev/null 2>&1 &&
			aidevops_is_homebrew_prefix_path "$candidate"; then
			aidevops_executable_is_self_or_root_trusted "$candidate" || continue
		fi
		printf '%s\n' "$candidate"
		return 0
	done

	return 1
}

_setup_opencode_plugins_auth_guidance() {
	# Print version-appropriate authentication instructions.
	# Note: opencode-anthropic-auth is built into OpenCode v1.1.36+
	# Adding it as an external plugin causes TypeError due to double-loading.
	# Removed in v2.90.0 - see PR #230.
	local pool_plugin_registered="$1"
	local binary_path="${2:-opencode}"
	local binary_name="${3:-$binary_path}"

	# Detect OpenCode version to give appropriate auth guidance (t1546, GH#5312)
	# v1.2.30+ removes the built-in anthropic-auth plugin entirely.
	local oc_raw_version
	oc_raw_version=$("$binary_path" --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || echo "0.0.0")

	local oc_major oc_minor oc_patch
	IFS='.' read -r oc_major oc_minor oc_patch <<<"$oc_raw_version"
	oc_major="${oc_major:-0}"
	oc_minor="${oc_minor:-0}"
	oc_patch="${oc_patch:-0}"

	# Compare against 1.2.30 (where built-in anthropic-auth was removed)
	local builtin_auth_removed="false"
	if [[ "$oc_major" -gt 1 ]] ||
		[[ "$oc_major" -eq 1 && "$oc_minor" -gt 2 ]] ||
		[[ "$oc_major" -eq 1 && "$oc_minor" -eq 2 && "$oc_patch" -ge 30 ]]; then
		builtin_auth_removed="true"
	fi

	if [[ "$builtin_auth_removed" == "true" ]]; then
		print_info "OpenCode v${oc_raw_version}: built-in Anthropic OAuth removed in v1.2.30"
		_setup_opencode_plugins_print_pool_guidance "$pool_plugin_registered" "$binary_name"
	else
		print_info "After setup, authenticate with: $binary_name auth login"
		print_info "  - For Claude OAuth (v1.1.36-v1.2.29): Select 'Anthropic' -> 'Claude Pro/Max' (built-in)"
		print_info "  - Or use the aidevops OAuth pool: Select 'Anthropic Pool' for multi-account rotation"
	fi
	return 0
}

_setup_opencode_v2_file_sha256() {
	local file="$1"
	if command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "$file" 2>/dev/null | awk '{print $1}'
	elif command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$file" 2>/dev/null | awk '{print $1}'
	else
		return 1
	fi
	return 0
}

_setup_opencode_v2_write_guide_atomic() {
	local src="$1" dst="$2" hash_file="$3" src_sha="$4"
	local dst_dir="${dst%/*}" tmp_file="" tmp_hash=""
	tmp_file=$(mktemp "$dst_dir/.AGENTS.md.XXXXXX") || return 1
	if ! cp "$src" "$tmp_file" || ! chmod 644 "$tmp_file" || ! mv -f "$tmp_file" "$dst"; then
		rm -f "$tmp_file"
		return 1
	fi
	if [[ -n "$src_sha" ]]; then
		tmp_hash=$(mktemp "$dst_dir/.AGENTS.md.sha256.XXXXXX") || return 0
		if printf '%s\n' "$src_sha" >"$tmp_hash" && chmod 644 "$tmp_hash" && mv -f "$tmp_hash" "$hash_file"; then
			:
		else
			rm -f "$tmp_hash"
		fi
	fi
	return 0
}

# OpenCode V1 loads the framework guide through the "instructions" entry that
# prompt-injection-adapter.sh writes to ~/.config/opencode/opencode.json. The
# isolated V2 config has no such entry, but V2 loads <config>/opencode/AGENTS.md,
# so sync the guide there for V1/V2 parity (GH#32498).
# GH#42862: keep <config>/opencode/AGENTS.md as a regular non-symlink file and
# rewrite it only when its content changes, so runtime-bundle swaps with
# identical AGENTS.md keep a stable realpath/inode and never re-inject the full
# guide into live V2 sessions. A user-authored or user-edited file, or a symlink
# the user pointed elsewhere, is never replaced.
_setup_opencode_v2_link_framework_guide() {
	local opencode_config_dir="$1"
	local guide_src="${2:-$HOME/.aidevops/agents/AGENTS.md}"
	local guide_dst="$opencode_config_dir/AGENTS.md"
	local hash_file="$opencode_config_dir/.AGENTS.md.aidevops-sha256"
	local current_target="" src_sha="" dst_sha="" recorded_sha=""

	[[ -f "$guide_src" && -d "$opencode_config_dir" ]] || return 0
	src_sha=$(_setup_opencode_v2_file_sha256 "$guide_src" || true)
	if [[ -L "$guide_dst" ]]; then
		current_target=$(readlink "$guide_dst" 2>/dev/null || true)
		if [[ "$current_target" != "$HOME/.aidevops/"* ]]; then
			print_info "Keeping user-managed OpenCode V2 AGENTS.md link: $guide_dst"
			return 0
		fi
	elif [[ -e "$guide_dst" ]]; then
		[[ -f "$guide_dst" ]] || return 0
		if cmp -s "$guide_src" "$guide_dst"; then
			return 0
		fi
		if [[ -f "$hash_file" && ! -L "$hash_file" ]]; then
			IFS= read -r recorded_sha <"$hash_file" || recorded_sha=""
		fi
		dst_sha=$(_setup_opencode_v2_file_sha256 "$guide_dst" || true)
		if [[ -z "$recorded_sha" || -z "$dst_sha" || "$dst_sha" != "$recorded_sha" ]]; then
			print_info "Keeping user-authored OpenCode V2 AGENTS.md: $guide_dst"
			return 0
		fi
	fi
	if ! _setup_opencode_v2_write_guide_atomic "$guide_src" "$guide_dst" "$hash_file" "$src_sha"; then
		print_warning "Could not sync the aidevops framework guide into OpenCode V2: $guide_dst"
	fi
	return 0
}

# The opencode2 shim exports OPENCODE_CONFIG, OPENCODE_CONFIG_DIR and
# XDG_CONFIG_HOME for its isolated runtime, so setup (or a setup test) started
# from an opencode2 shell inherits them. A V1 pass must never treat those as V1
# locations: writing the V1 plugin entry into the live V2 config unloads the
# aidevops V2 plugin, its agents and its OAuth pool request hooks, and V2 then
# fails with "API key is invalid" (GH#32738). Prints the path unchanged, or
# nothing when it belongs to an aidevops-managed V2 runtime.
# find_opencode_config additionally rejects ambient OPENCODE_CONFIG /
# OPENCODE_CONFIG_DIR paths owned by other programs (GH#33046).
_setup_opencode_v1_ambient_path() {
	local candidate="$1"
	[[ -n "$candidate" ]] || return 0
	opencode_config_path_is_v2_owned "$candidate" && return 0
	printf '%s\n' "$candidate"
	return 0
}

# Resolve the V1 opencode.json while ignoring V2-owned ambient config paths.
_setup_opencode_v1_find_config() {
	local ambient_config=""
	local ambient_config_dir=""
	local ambient_config_home=""
	ambient_config=$(_setup_opencode_v1_ambient_path "${OPENCODE_CONFIG:-}")
	ambient_config_dir=$(_setup_opencode_v1_ambient_path "${OPENCODE_CONFIG_DIR:-}")
	ambient_config_home=$(_setup_opencode_v1_ambient_path "${XDG_CONFIG_HOME:-}")
	OPENCODE_CONFIG="$ambient_config" OPENCODE_CONFIG_DIR="$ambient_config_dir" \
		XDG_CONFIG_HOME="$ambient_config_home" find_opencode_config
	return $?
}

# GH#42406 / GH#42535: seed non-secret V1 user preferences (model,
# default_agent, and per-agent variant/model mapped to V2 `agents`, falling
# back to V1 state/opencode/model.json when V1 opencode.json omits `model`)
# into isolated V2 opencode.json when absent. Never copies credentials/provider
# keys or overwrites existing V2 settings.
_setup_opencode_v2_seed_from_v1() {
	local v2_config="$1" v2_config_dir="${2:-}"
	[[ "${AIDEVOPS_OPENCODE_GLOBAL_V2:-0}" != "1" ]] || return 0
	[[ -f "$v2_config" && ! -L "$v2_config" ]] || return 0
	[[ -f "$_SETUP_MCP_OPENCODE_V2_SEED_HELPER" ]] || return 0
	command -v python3 >/dev/null 2>&1 || return 0

	local v1_config=""
	v1_config=$(_setup_opencode_v1_find_config 2>/dev/null || true)
	if [[ -z "$v1_config" ]]; then
		if [[ -f "${HOME}/.config/opencode/opencode.json" ]]; then
			v1_config="${HOME}/.config/opencode/opencode.json"
		elif [[ -f "${HOME}/.config/opencode/opencode.jsonc" ]]; then
			v1_config="${HOME}/.config/opencode/opencode.jsonc"
		fi
	fi
	if [[ -n "$v1_config" && ("$v1_config" -ef "$v2_config" || -L "$v1_config" || ! -f "$v1_config") ]]; then
		v1_config=""
	fi

	local v1_state_home=""
	v1_state_home=$(_setup_opencode_v1_ambient_path "${XDG_STATE_HOME:-}")
	v1_state_home="${v1_state_home:-${HOME}/.local/state}"
	local v1_state_model="${v1_state_home}/opencode/model.json"
	local v2_state_home="${AIDEVOPS_OPENCODE_V2_STATE_HOME:-${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}/state}"
	local v2_state_model="${v2_state_home}/opencode/model.json"

	# Fresh V2-only installs also need the compaction buffer (GH#42812).
	python3 "$_SETUP_MCP_OPENCODE_V2_SEED_HELPER" \
		"$v1_config" "$v2_config" "$v1_state_model" "$v2_state_model" "${v2_config_dir:+$v2_config_dir/service.json}" 2>/dev/null ||
		print_warning "OpenCode V2 seeding failed to write one or more config files (best-effort; continuing)"
	return 0
}

# GH#42530: read-only notice during setup when user-defined V1 MCP servers are
# absent from the isolated V2 opencode.json. Never copies credentials or mutates
# V2 config during setup; points operators to opt-in migrate-mcp.
_setup_opencode_v2_report_missing_user_mcps() {
	local v2_config="$1"
	[[ "${AIDEVOPS_OPENCODE_GLOBAL_V2:-0}" != 1 ]] || return 0
	[[ -f "$v2_config" && ! -L "$v2_config" ]] || return 0
	[[ -f "$_SETUP_MCP_OPENCODE_V2_MCP_MIGRATE_HELPER" ]] || return 0
	command -v python3 >/dev/null 2>&1 || return 0

	local v1_config=""
	v1_config=$(_setup_opencode_v1_find_config 2>/dev/null || true)
	if [[ -z "$v1_config" ]]; then
		if [[ -f "${HOME}/.config/opencode/opencode.json" ]]; then
			v1_config="${HOME}/.config/opencode/opencode.json"
		elif [[ -f "${HOME}/.config/opencode/opencode.jsonc" ]]; then
			v1_config="${HOME}/.config/opencode/opencode.jsonc"
		fi
	fi
	if [[ -z "$v1_config" || "$v1_config" -ef "$v2_config" || -L "$v1_config" || ! -f "$v1_config" ]]; then
		return 0
	fi

	local summary=""
	summary=$(python3 "$_SETUP_MCP_OPENCODE_V2_MCP_MIGRATE_HELPER" \
		--v1-config "$v1_config" --v2-config "$v2_config" \
		audit --format summary 2>/dev/null || true)
	if [[ -n "$summary" ]]; then
		local line=""
		while IFS= read -r line; do
			[[ -n "$line" ]] || continue
			print_warning "OpenCode V2 MCP parity: $line"
		done <<<"$summary"
	fi
	return 0
}

# GH#42570: merge any legacy isolated V2 preview OAuth pool into the single
# .lock.d-locked ~/.aidevops/oauth-pool.json and archive the legacy copy so V1,
# V2, and fleet remote-sync coordinate through one pool file.
_setup_opencode_v2_migrate_oauth_pool() {
	[[ "${AIDEVOPS_OPENCODE_GLOBAL_V2:-0}" != "1" ]] || return 0
	[[ -z "${AIDEVOPS_OPENCODE_V2_ROOT:-}" && -z "${AIDEVOPS_OPENCODE_V2_OAUTH_POOL_FILE:-}" ]] || return 0
	[[ -f "$_SETUP_MCP_OPENCODE_V2_OAUTH_POOL_MIGRATE_HELPER" ]] || return 0
	command -v python3 >/dev/null 2>&1 || return 0
	local legacy_pool="${HOME}/.aidevops/runtimes/opencode-v2/auth/oauth-pool.json"
	local unified_pool="${AIDEVOPS_OAUTH_POOL_FILE:-${HOME}/.aidevops/oauth-pool.json}"
	local v2_state_home="${AIDEVOPS_OPENCODE_V2_STATE_HOME:-${HOME}/.aidevops/runtimes/opencode-v2/state}"
	local service_json="${v2_state_home}/opencode/service.json"
	[[ -f "$legacy_pool" && ! -L "$legacy_pool" ]] || return 0
	local summary=""
	summary=$(python3 "$_SETUP_MCP_OPENCODE_V2_OAUTH_POOL_MIGRATE_HELPER" \
		--service-json "$service_json" "$legacy_pool" "$unified_pool" 2>/dev/null || true)
	if [[ "$summary" == *"deferred_archive=1"* ]]; then
		print_warning "OpenCode V2 service still uses the legacy OAuth pool; merged into ~/.aidevops/oauth-pool.json and retained legacy file until 'opencode2 service restart' ($summary)"
	elif [[ -n "$summary" ]]; then
		print_info "OpenCode V2 OAuth pool unified into ~/.aidevops/oauth-pool.json ($summary)"
	fi
	return 0
}

# GH#42570: automatically migrate missing static V1 type:api keys into a live
# loopback V2 service during setup / auto-update (opt-out: AIDEVOPS_OPENCODE_V2_AUTO_MIGRATE_API_KEYS=0).
# Never copies OAuth tokens or prints secret values; skips silently when V2 is offline.
_setup_opencode_v2_migrate_api_keys() {
	local v2_config="$1"
	[[ "${AIDEVOPS_OPENCODE_GLOBAL_V2:-0}" != "1" ]] || return 0
	[[ "${AIDEVOPS_OPENCODE_V2_AUTO_MIGRATE_API_KEYS:-1}" != "0" ]] || return 0
	[[ -f "$_SETUP_MCP_OPENCODE_V2_CRED_MIGRATE_HELPER" ]] || return 0
	command -v python3 >/dev/null 2>&1 || return 0
	local v1_auth="${HOME}/.local/share/opencode/auth.json"
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local v2_state_home="${AIDEVOPS_OPENCODE_V2_STATE_HOME:-${v2_root}/state}"
	local service_json="${v2_state_home}/opencode/service.json"
	[[ -f "$v1_auth" && ! -L "$v1_auth" && -f "$service_json" && ! -L "$service_json" ]] || return 0
	local out=""
	out=$(python3 "$_SETUP_MCP_OPENCODE_V2_CRED_MIGRATE_HELPER" \
		--v1-auth "$v1_auth" --v2-config "$v2_config" --service-json "$service_json" \
		migrate --yes 2>/dev/null || true)
	if [[ "$out" == *"Verified connected in V2 /api/integration:"* ]]; then
		local verified_line=""
		verified_line=$(grep -m1 'Verified connected in V2 /api/integration:' <<<"$out" || true)
		[[ -n "$verified_line" ]] && print_info "OpenCode V2 API-key auto-migration: $verified_line"
	fi
	return 0
}

_setup_opencode_v2_prepare_config() {
	local config_home="$1" opencode_config_dir="$2" opencode_config="$3"
	local opencode_config_parent="" dir=""
	local managed_root="${HOME}/.aidevops/runtimes/opencode-v2"
	opencode_config_parent=$(dirname "$opencode_config")
	mkdir -p "$opencode_config_dir" "$opencode_config_parent" || return 1
	if [[ "${AIDEVOPS_OPENCODE_GLOBAL_V2:-0}" != "1" ]]; then
		for dir in "$config_home" "$opencode_config_dir" "$opencode_config_parent"; do
			case "$dir" in "$managed_root"/*) chmod 700 "$dir" 2>/dev/null || true ;; esac
		done
	fi
	if [[ ! -e "$opencode_config" ]]; then
		(umask 077 && printf '{}\n' >"$opencode_config") || return 1
	fi
	_setup_opencode_v2_migrate_oauth_pool
	_setup_opencode_v2_seed_from_v1 "$opencode_config" "$opencode_config_dir"
	_setup_opencode_v2_migrate_api_keys "$opencode_config"
	_setup_opencode_v2_report_missing_user_mcps "$opencode_config"
	_setup_opencode_v2_link_framework_guide "$opencode_config_dir"
	return 0
}

# A fresh V1 install has no opencode.json until update_opencode_config writes
# one later in setup, so plugin registration used to warn that the plugin was
# missing and then "re-register" it (GH#38389). Create the minimal config now,
# as the V2 path does. The directory comes from the V2-filtered XDG path; a
# user-authored opencode.jsonc is never shadowed. Prints the config path.
_setup_opencode_v1_ensure_config() {
	local opencode_config_dir="$1"
	local opencode_config="${opencode_config_dir}/opencode.json"
	[[ -n "$opencode_config_dir" ]] || return 1
	[[ -e "${opencode_config_dir}/opencode.jsonc" ]] && return 1
	if [[ ! -e "$opencode_config" ]]; then
		mkdir -p "$opencode_config_dir" || return 1
		(umask 077 && printf '{\n  "%s": "%s"\n}\n' "\$schema" "https://opencode.ai/config.json" >"$opencode_config") || return 1
		print_info "Created OpenCode config: $opencode_config" >&2
	fi
	printf '%s\n' "$opencode_config"
	return 0
}

_setup_opencode_v2_resolve_entrypoint() {
	local aidevops_plugin_src="$1"
	local default_entrypoint="$2"
	local stable_v2_dir="$HOME/.aidevops/plugins/opencode-aidevops/v2-plugin"

	if declare -F _deploy_stable_opencode_v2_plugin >/dev/null 2>&1 && [[ -f "$aidevops_plugin_src/v2.mjs" ]]; then
		_deploy_stable_opencode_v2_plugin "$HOME/.aidevops/agents" || true
	fi
	if [[ -f "$stable_v2_dir/index.mjs" ]]; then
		printf '%s\n' "$stable_v2_dir"
	else
		printf '%s\n' "$default_entrypoint"
	fi
	return 0
}

setup_opencode_plugins() {
	local profile="${AIDEVOPS_OPENCODE_PROFILE:-v1}"
	local binary_name="opencode"
	local plugin_entry="index.mjs"
	local plugin_key="plugin"
	local config_home=""
	local opencode_config_dir=""
	local opencode_config=""
	local binary_path=""
	if declare -F aidevops_opencode_profile_id >/dev/null 2>&1; then
		profile=$(aidevops_opencode_profile_id)
	fi
	if [[ "$profile" == "v2" ]]; then
		binary_name="opencode2"
		plugin_entry="v2-plugin"
		plugin_key="plugins"
		local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
		config_home="${AIDEVOPS_OPENCODE_V2_CONFIG_HOME:-${v2_root}/config}"
		opencode_config_dir="${AIDEVOPS_OPENCODE_V2_CONFIG_DIR:-${config_home}/opencode}"
		opencode_config="${AIDEVOPS_OPENCODE_V2_CONFIG:-${opencode_config_dir}/opencode.json}"
		if [[ "${AIDEVOPS_OPENCODE_GLOBAL_V2:-0}" == "1" ]]; then
			binary_name="opencode"
			config_home=$(_setup_opencode_v1_ambient_path "${XDG_CONFIG_HOME:-}")
			config_home="${config_home:-$HOME/.config}"
			opencode_config_dir="${config_home}/opencode"
			opencode_config=$(_setup_opencode_v1_find_config) || opencode_config="${opencode_config_dir}/opencode.json"
		fi
	else
		config_home=$(_setup_opencode_v1_ambient_path "${XDG_CONFIG_HOME:-}")
		config_home="${config_home:-$HOME/.config}"
		opencode_config_dir="${config_home}/opencode"
	fi
	# Check prerequisites before announcing setup (GH#5240)
	if ! binary_path=$(_setup_opencode_plugins_resolve_binary "$binary_name" "$profile"); then
		print_skip "OpenCode plugins" "OpenCode not installed" "Install from https://opencode.ai"
		setup_track_skipped "OpenCode plugins" "OpenCode not installed"
		return 0
	fi

	# Prerequisites met — proceed with setup
	print_info "Setting up OpenCode plugins..."

	# Register aidevops plugin using two complementary mechanisms:
	#   1. file:// URL in opencode.json "plugin" array (works on all tested versions)
	#   2. Symlink in ~/.config/opencode/plugins/ (newer OpenCode convention)
	# V1 tolerates both. V2 rejects duplicate plugin IDs, so it uses exactly one.
	local plugins_dir="${opencode_config_dir}/plugins"
	local aidevops_plugin_src="$HOME/.aidevops/agents/plugins/opencode-aidevops"
	local aidevops_plugin_dst="$plugins_dir/opencode-aidevops"
	local aidevops_plugin_entrypoint="$aidevops_plugin_src/$plugin_entry"
	local aidevops_plugin_symlink_src="$aidevops_plugin_src"
	if [[ "$profile" == "v2" ]]; then
		aidevops_plugin_dst="$plugins_dir/aidevops-v2"
		aidevops_plugin_entrypoint=$(_setup_opencode_v2_resolve_entrypoint "$aidevops_plugin_src" "$aidevops_plugin_entrypoint")
		aidevops_plugin_symlink_src="$aidevops_plugin_entrypoint"
	fi

	if [[ ! -e "$aidevops_plugin_entrypoint" ]]; then
		print_skip "OpenCode plugins" "aidevops plugin entry point not found: $aidevops_plugin_entrypoint"
		setup_track_deferred "OpenCode plugins" "Install/restore aidevops plugin at $aidevops_plugin_entrypoint"
		return 0
	fi

	# Mechanism 1: file:// URL in opencode.json
	local pool_plugin_registered=""
	if [[ "$profile" == "v2" ]]; then
		_setup_opencode_v2_prepare_config "$config_home" "$opencode_config_dir" "$opencode_config" || return 1
	fi
	if [[ -n "$opencode_config" ]] || opencode_config=$(_setup_opencode_v1_find_config) ||
		{ [[ "$profile" != "v2" ]] && opencode_config=$(_setup_opencode_v1_ensure_config "$opencode_config_dir"); }; then
		pool_plugin_registered=$(_setup_opencode_plugins_register_file_url "$opencode_config" "$aidevops_plugin_entrypoint" "$plugin_key")
	else
		print_info "opencode.json not found — run 'opencode' once to create it, then re-run setup"
	fi

	# Mechanism 2: symlink in plugins directory. V2 plugin IDs are unique, so
	# V2 uses the symlink only when the config entry could not be written.
	if [[ "$profile" == "v2" && "$pool_plugin_registered" == "true" ]]; then
		_setup_opencode_plugins_remove_managed_symlink "$aidevops_plugin_dst"
	else
		_setup_opencode_plugins_register_symlink "$plugins_dir" "$aidevops_plugin_symlink_src" "$aidevops_plugin_dst"
	fi
	# A V1 directory link left in the V2 plugins dir duplicates the plugin ID or
	# loads the V1 entry; remove it so a redeploy repairs GH#32738 residue.
	if [[ "$profile" == "v2" ]]; then
		_setup_opencode_plugins_remove_managed_symlink "$plugins_dir/opencode-aidevops"
	else
		_setup_opencode_v1_register_tui_plugin "$opencode_config_dir" "$aidevops_plugin_src/v1-tui/tui.tsx"
	fi

	setup_track_configured "OpenCode plugins"

	# Version-appropriate auth guidance
	if [[ "${AIDEVOPS_OPENCODE_SKIP_VERSION_GUIDANCE:-0}" != 1 ]]; then
		_setup_opencode_plugins_auth_guidance "$pool_plugin_registered" "$binary_path" "$binary_name"
	fi

	return 0
}

setup_opencode_v2_preview_plugins() {
	case "${AIDEVOPS_INSTALL_OPENCODE2_PREVIEW:-1}" in
	0 | false | FALSE | no | NO) return 0 ;;
	esac
	AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_plugins
	return $?
}

_setup_mcp_opencode_v1_is_retired() {
	if declare -F aidevops_opencode_v1_is_retired >/dev/null 2>&1; then
		aidevops_opencode_v1_is_retired
		return $?
	fi
	if [[ -n "${AIDEVOPS_OPENCODE_V1+x}" && -n "${AIDEVOPS_OPENCODE_V1}" ]]; then
		case "${AIDEVOPS_OPENCODE_V1}" in
		retired | RETIRED) return 0 ;;
		*) return 1 ;;
		esac
	fi
	local settings_file="${AIDEVOPS_SETTINGS_FILE:-${HOME}/.config/aidevops/settings.json}"
	[[ -f "$settings_file" && ! -L "$settings_file" ]] || return 1
	local value=""
	if command -v jq >/dev/null 2>&1; then
		value=$(jq -r '.opencode.v1 // empty' "$settings_file" 2>/dev/null || true)
	fi
	[[ "$value" == "retired" ]]
	return $?
}

setup_opencode_runtime_plugins() {
	local selected_profile="v1"
	if declare -F aidevops_opencode_profile_id >/dev/null 2>&1; then
		selected_profile=$(aidevops_opencode_profile_id)
	fi
	# GH#43206: when V1 is retired (and explicit V1 rollback is not requested),
	# skip V1 plugin/config generation and reconcile only isolated V2.
	if [[ "${AIDEVOPS_OPENCODE_PROFILE:-}" != "v1" ]] && _setup_mcp_opencode_v1_is_retired; then
		AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_plugins
		return $?
	fi
	if [[ -z "${AIDEVOPS_OPENCODE_PROFILE:-}" ]]; then
		local installed="" helper="${_SETUP_MCP_OPENCODE_PROFILE_HELPER:-}"
		[[ -f "$helper" ]] || helper="${AIDEVOPS_AGENTS_DIR:-${HOME}/.aidevops/agents}/scripts/opencode-runtime-profile.py"
		if [[ -f "$helper" ]] && command -v python3 >/dev/null 2>&1; then
			# GH#38922: the shared detector accepts `opencode v2.3.0` and bare `1.19.6`.
			installed=$(python3 "$helper" installed 2>/dev/null || true)
		fi
		if [[ "$installed" == "v2" ]]; then
			AIDEVOPS_OPENCODE_GLOBAL_V2=1 AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_plugins || return $?
			setup_opencode_v2_preview_plugins
			return $?
		elif [[ -z "$installed" ]]; then
			print_info "OpenCode version unavailable or unparseable; using V1 plugin contract"
			AIDEVOPS_OPENCODE_SKIP_VERSION_GUIDANCE=1 AIDEVOPS_OPENCODE_PROFILE=v1 setup_opencode_plugins || return $?
			setup_opencode_v2_preview_plugins
			return $?
		fi
	fi
	if [[ "$selected_profile" == "v2" ]]; then
		(
			unset OPENCODE_CONFIG OPENCODE_CONFIG_DIR XDG_CONFIG_HOME
			AIDEVOPS_OPENCODE_PROFILE=v1 setup_opencode_plugins
		) ||
			print_warning "OpenCode V1 rollback plugin setup encountered issues"
		AIDEVOPS_OPENCODE_PROFILE=v2 setup_opencode_plugins
		return $?
	fi
	AIDEVOPS_OPENCODE_PROFILE=v1 setup_opencode_plugins || return $?
	setup_opencode_v2_preview_plugins
	return $?
}

setup_seo_mcps() {
	print_info "Setting up SEO integrations..."

	# SEO services use curl-based subagents (no MCP needed)
	# Subagents: serper.md, dataforseo.md, ahrefs.md, google-search-console.md
	print_info "SEO uses curl-based subagents (zero context cost until invoked)"

	# Resolve DataForSEO independently of the other providers' config file.
	# shellcheck source=../../dataforseo-credentials.sh
	source "${INSTALL_DIR}/.agents/scripts/dataforseo-credentials.sh"
	if dataforseo_load_credentials; then
		print_success "DataForSEO credentials configured"
	else
		print_info "DataForSEO: aidevops secret set DATAFORSEO_API_LOGIN and DATAFORSEO_API_PASSWORD"
	fi

	# Check other SEO providers' credentials: env, credentials.sh, or gopass
	# aidevops/NAME. Presence only; nothing is decrypted (GH#34892).
	# shellcheck source=../../secret-resolver.sh
	source "${INSTALL_DIR}/.agents/scripts/secret-resolver.sh"
	if aidevops_secret_available SERPER_API_KEY; then
		print_success "Serper API key configured"
	else
		print_info "Serper: aidevops secret set SERPER_API_KEY"
	fi

	if aidevops_secret_available AHREFS_API_KEY; then
		print_success "Ahrefs API key configured"
	else
		print_info "Ahrefs: aidevops secret set AHREFS_API_KEY"
	fi

	# GSC uses MCP (OAuth2 complexity warrants it)
	# shellcheck source=../../gsc-auth-lib.sh
	source "${INSTALL_DIR}/.agents/scripts/gsc-auth-lib.sh"
	local gsc_creds
	gsc_creds=$(gsc_adc_credential_file)
	if [[ -f "$gsc_creds" ]]; then
		print_success "Google Search Console credentials configured"
	else
		print_info "GSC: Configure keyless ADC: gcloud auth application-default login --impersonate-service-account=SERVICE_ACCOUNT_EMAIL"
		print_info "  Or provide service account JSON via GOOGLE_APPLICATION_CREDENTIALS or ~/.config/aidevops/gsc-credentials.json"
		print_info "  See: ~/.aidevops/agents/seo/google-search-console.md"
	fi

	print_info "SEO documentation: ~/.aidevops/agents/seo/"
	return 0
}

_setup_google_analytics_mcp_detect_creds() {
	# Detect GSC credentials and print three lines: creds_path, project_id, enable_mcp.
	local gsc_creds="$1"
	local creds_path=""
	local project_id=""
	local enable_mcp="false"

	if [[ -f "$gsc_creds" ]]; then
		creds_path="$gsc_creds"
		project_id=$(jq -r '.project_id // .quota_project_id // empty' "$gsc_creds" 2>/dev/null)
		print_success "Found GSC credentials - sharing with Google Analytics MCP" >&2
		# Authorized-user ADC files do not record granted scopes, so warn rather than verify.
		if [[ "$(jq -r '.type // empty' "$gsc_creds" 2>/dev/null)" == "authorized_user" ]]; then
			print_warning "User ADC may lack the Analytics scope; if calls fail, re-run: gcloud auth application-default login --scopes=https://www.googleapis.com/auth/analytics.readonly,https://www.googleapis.com/auth/cloud-platform" >&2
		fi
		if [[ -n "$project_id" ]]; then
			enable_mcp="true"
			print_info "Project: $project_id" >&2
		else
			print_info "Set GOOGLE_PROJECT_ID in opencode.json, then enable Google Analytics MCP" >&2
		fi
	fi

	printf '%s\n%s\n%s\n' "$creds_path" "$project_id" "$enable_mcp"
	return 0
}

_setup_google_analytics_mcp_update_existing() {
	# Update an existing google-analytics-mcp entry in opencode.json.
	local opencode_config="$1"
	local creds_path="$2"
	local project_id="$3"
	local enable_mcp="$4"

	if [[ "$enable_mcp" == "true" ]]; then
		local tmp_config
		tmp_config=$(mktemp)
		trap 'rm -f "${tmp_config:-}"' RETURN
		if jq --arg creds "$creds_path" --arg proj "$project_id" --arg mcp_key "$_SETUP_GOOGLE_ANALYTICS_MCP_KEY" \
			'.mcp[$mcp_key].environment.GOOGLE_APPLICATION_CREDENTIALS = $creds |
			 .mcp[$mcp_key].environment.GOOGLE_PROJECT_ID = $proj |
			 .mcp[$mcp_key].enabled = true' \
			"$opencode_config" >"$tmp_config" 2>/dev/null; then
			mv "$tmp_config" "$opencode_config"
			print_success "Updated Google Analytics MCP with GSC credentials (enabled)"
		else
			rm -f "$tmp_config"
			print_warning "Failed to update Google Analytics MCP config"
		fi
	else
		# Refresh a stale credential path without changing other settings.
		if [[ -n "$creds_path" ]]; then
			local current_creds
			current_creds=$(jq -r --arg mcp_key "$_SETUP_GOOGLE_ANALYTICS_MCP_KEY" \
				'.mcp[$mcp_key].environment.GOOGLE_APPLICATION_CREDENTIALS // empty' "$opencode_config" 2>/dev/null)
			if [[ "$current_creds" != "$creds_path" ]]; then
				local tmp_config
				tmp_config=$(mktemp)
				trap 'rm -f "${tmp_config:-}"' RETURN
				if jq --arg creds "$creds_path" --arg mcp_key "$_SETUP_GOOGLE_ANALYTICS_MCP_KEY" \
					'.mcp[$mcp_key].environment.GOOGLE_APPLICATION_CREDENTIALS = $creds' \
					"$opencode_config" >"$tmp_config" 2>/dev/null; then
					mv "$tmp_config" "$opencode_config"
					print_success "Updated Google Analytics MCP credential path to detected ADC"
					return 0
				fi
				rm -f "$tmp_config"
				print_warning "Failed to refresh Google Analytics MCP credential path"
			fi
		fi
		print_info "Google Analytics MCP already configured in OpenCode"
	fi
	return 0
}

_setup_google_analytics_mcp_add_new() {
	# Add a new google-analytics-mcp entry to opencode.json.
	local opencode_config="$1"
	local creds_path="$2"
	local project_id="$3"
	local enable_mcp="$4"
	local gsc_creds="$5"

	local tmp_config
	tmp_config=$(mktemp)
	trap 'rm -f "${tmp_config:-}"' RETURN

	if jq --arg creds "$creds_path" --arg proj "$project_id" --argjson enabled "$enable_mcp" \
		--arg mcp_key "$_SETUP_GOOGLE_ANALYTICS_MCP_KEY" \
		'.mcp[$mcp_key] = {
		"type": "local",
		"command": ["analytics-mcp"],
		"environment": {
			"GOOGLE_APPLICATION_CREDENTIALS": $creds,
			"GOOGLE_PROJECT_ID": $proj
		},
		"enabled": $enabled
	}' "$opencode_config" >"$tmp_config" 2>/dev/null; then
		mv "$tmp_config" "$opencode_config"
		if [[ "$enable_mcp" == "true" ]]; then
			print_success "Added Google Analytics MCP to OpenCode (enabled with GSC credentials)"
		elif [[ -n "$creds_path" ]]; then
			print_success "Added Google Analytics MCP to OpenCode (disabled - set GOOGLE_PROJECT_ID to enable)"
		else
			print_success "Added Google Analytics MCP to OpenCode (disabled - no credentials found)"
			print_info "To enable: gcloud auth application-default login --impersonate-service-account=SERVICE_ACCOUNT_EMAIL"
			print_info "Or provide service account JSON at ${gsc_creds:-$HOME/.config/aidevops/gsc-credentials.json}"
		fi
		print_info "Or use the google-analytics subagent which enables it automatically"
	else
		rm -f "$tmp_config"
		print_warning "Failed to add Google Analytics MCP to config"
	fi
	return 0
}

_setup_google_analytics_mcp_write_config() {
	# Update or add the google-analytics-mcp entry in opencode.json.
	local opencode_config="$1"
	local creds_path="$2"
	local project_id="$3"
	local enable_mcp="$4"
	local gsc_creds="$5"

	# Update existing entry if present
	if jq -e --arg mcp_key "$_SETUP_GOOGLE_ANALYTICS_MCP_KEY" '.mcp[$mcp_key]' "$opencode_config" >/dev/null 2>&1; then
		_setup_google_analytics_mcp_update_existing "$opencode_config" "$creds_path" "$project_id" "$enable_mcp"
		return 0
	fi

	# Add new entry
	_setup_google_analytics_mcp_add_new "$opencode_config" "$creds_path" "$project_id" "$enable_mcp" "$gsc_creds"
	return 0
}

setup_google_analytics_mcp() {
	# shellcheck source=../../gsc-auth-lib.sh
	source "${INSTALL_DIR}/.agents/scripts/gsc-auth-lib.sh"
	local gsc_creds
	gsc_creds=$(gsc_adc_credential_file)

	# Check prerequisites before announcing setup (GH#5240)
	local opencode_config
	if ! opencode_config=$(find_opencode_config); then
		print_skip "$_SETUP_GOOGLE_ANALYTICS_MCP_LABEL" "OpenCode config not found" "Run 'opencode' once to create config, then re-run setup"
		setup_track_skipped "$_SETUP_GOOGLE_ANALYTICS_MCP_LABEL" "OpenCode config not found"
		return 0
	fi

	if ! command -v jq &>/dev/null; then
		print_skip "$_SETUP_GOOGLE_ANALYTICS_MCP_LABEL" "jq not installed" "Install jq: brew install jq (macOS) or apt install jq"
		setup_track_deferred "$_SETUP_GOOGLE_ANALYTICS_MCP_LABEL" "Install jq"
		return 0
	fi

	if ! command -v pipx &>/dev/null; then
		print_skip "$_SETUP_GOOGLE_ANALYTICS_MCP_LABEL" "pipx not installed" "Install pipx: brew install pipx (macOS) or pip install pipx"
		setup_track_deferred "$_SETUP_GOOGLE_ANALYTICS_MCP_LABEL" "Install pipx"
		return 0
	fi

	# Prerequisites met — proceed with setup
	print_info "Setting up Google Analytics MCP..."

	# Auto-detect shared GSC credentials, including gcloud keyless ADC
	local creds_output
	creds_output=$(_setup_google_analytics_mcp_detect_creds "$gsc_creds")
	local creds_path project_id enable_mcp
	creds_path=$(printf '%s\n' "$creds_output" | sed -n '1p')
	project_id=$(printf '%s\n' "$creds_output" | sed -n '2p')
	enable_mcp=$(printf '%s\n' "$creds_output" | sed -n '3p')

	# Update or add config entry
	_setup_google_analytics_mcp_write_config "$opencode_config" "$creds_path" "$project_id" "$enable_mcp" "$gsc_creds"

	# Show setup instructions
	print_info "Google Analytics MCP setup:"
	print_info "  1. Enable Google Analytics Admin & Data APIs in Google Cloud Console"
	print_info "  2. Configure keyless ADC: gcloud auth application-default login --impersonate-service-account=SERVICE_ACCOUNT_EMAIL --scopes https://www.googleapis.com/auth/analytics.readonly,https://www.googleapis.com/auth/cloud-platform"
	print_info "  3. Update GOOGLE_APPLICATION_CREDENTIALS path in opencode.json"
	print_info "  4. Set GOOGLE_PROJECT_ID in opencode.json"
	print_info "Documentation: ~/.aidevops/agents/services/analytics/google-analytics.md"

	return 0
}

_setup_quickfile_mcp_runtime_ready() {
	local quickfile_dir="$1"
	local required_node=""
	local current_node=""

	if [[ ! -f "$quickfile_dir/.nvmrc" ]]; then
		print_warning "QuickFile MCP runtime contract missing: $quickfile_dir/.nvmrc"
		return 1
	fi
	required_node="$(<"$quickfile_dir/.nvmrc")"
	required_node="${required_node#v}"
	current_node="$(node --version)" || {
		print_warning "Unable to determine the active Node.js version"
		return 1
	}
	current_node="${current_node#v}"
	if [[ "$current_node" != "$required_node" ]]; then
		print_warning "QuickFile MCP requires Node.js $required_node; active version is $current_node"
		print_info "Run: cd $quickfile_dir && nvm install && nvm use"
		return 1
	fi
	return 0
}

_setup_quickfile_mcp_clone_and_build() {
	# Clone and build the QuickFile MCP server. Returns 1 if user skips or build fails.
	local quickfile_dir="$1"
	local package_manager=""
	local -a npm_command=()

	if [[ -f "$quickfile_dir/dist/index.js" ]]; then
		_setup_quickfile_mcp_runtime_ready "$quickfile_dir" || return 1
		print_success "QuickFile MCP already installed at $quickfile_dir"
		return 0
	fi

	print_info "QuickFile MCP provides AI access to UK accounting (invoices, clients, reports)"
	local install_qf
	setup_prompt install_qf "Clone and build QuickFile MCP server? [Y/n]: " "Y"

	if [[ ! "$install_qf" =~ ^[Yy]?$ ]]; then
		print_info "Skipped QuickFile MCP installation"
		print_info "Install later: mkdir -p ~/Git/mcp && git clone https://github.com/marcusquinn/quickfile-mcp.git ~/Git/mcp/quickfile-mcp"
		return 1
	fi

	if [[ ! -d "$quickfile_dir" ]]; then
		mkdir -p "$(dirname "$quickfile_dir")"
		if ! run_with_spinner "Cloning quickfile-mcp" git clone https://github.com/marcusquinn/quickfile-mcp.git "$quickfile_dir"; then
			print_warning "Failed to clone quickfile-mcp"
			return 1
		fi
		print_success "Cloned quickfile-mcp"
	fi

	_setup_quickfile_mcp_runtime_ready "$quickfile_dir" || return 1
	package_manager=$(node -p 'JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).packageManager || ""' "$quickfile_dir/package.json") || {
		print_warning "Unable to read QuickFile MCP's packageManager contract"
		return 1
	}
	if [[ "$package_manager" != npm@* ]]; then
		print_warning "QuickFile MCP requires an explicit npm packageManager version"
		return 1
	fi
	if ! command -v corepack >/dev/null 2>&1; then
		print_warning "QuickFile MCP requires Corepack to select $package_manager"
		print_info "Install or enable Corepack after selecting the declared Node.js version"
		return 1
	fi
	npm_command=(corepack "$package_manager")
	if ! run_with_spinner "Installing dependencies" "${npm_command[@]}" ci --prefix "$quickfile_dir"; then
		print_warning "npm ci failed - try manually after selecting the versions declared by quickfile-mcp"
		return 1
	fi

	if ! run_with_spinner "Building QuickFile MCP" "${npm_command[@]}" run build --prefix "$quickfile_dir"; then
		print_warning "Build failed - try manually: cd $quickfile_dir && npm run build"
		return 1
	fi

	print_success "QuickFile MCP built successfully"
	return 0
}

_setup_quickfile_mcp_check_tokens() {
	# Check QuickFile bearer-token names without exposing their values or aliases.
	local inventory=""
	local token_count=0
	if command -v aidevops >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
		inventory=$(aidevops secret inventory 2>/dev/null) || inventory=""
		if [[ -n "$inventory" ]]; then
			token_count=$(printf '%s' "$inventory" | jq '[.secrets[]
				| select(.status == "configured")
				| .name
				| select(test("^QUICKFILE_([A-Z0-9_]+_)?(API_KEY|API_TOKEN|BEARER_TOKEN)$"))]
				| unique | length')
		fi
	fi

	if [[ "$token_count" -gt 0 ]]; then
		print_success "QuickFile bearer tokens configured for ${token_count} account(s)"
	else
		print_info "No QuickFile REST bearer tokens found"
		print_info "Create a personal token from the QuickFile Developer Dashboard in the account menu"
		print_info "Store one alias at a time: aidevops secret set QUICKFILE_BUSINESS_API_KEY"
	fi
	return 0
}

_setup_quickfile_mcp_update_opencode() {
	# Migrate QuickFile MCP to the least-privilege secret launcher.

	local opencode_config
	if ! opencode_config=$(find_opencode_config); then
		return 0
	fi

	print_info "Configuring QuickFile MCP with account-specific secret injection..."
	local launcher_path="$HOME/.aidevops/agents/scripts/quickfile-mcp-launcher.sh"

	local tmp_config
	tmp_config=$(mktemp)
	trap 'rm -f "${tmp_config:-}"' RETURN

	if jq --arg lp "$launcher_path" \
		'.mcp.quickfile = {"type": "local", "command": [$lp], "enabled": false}' \
		"$opencode_config" >"$tmp_config" 2>/dev/null; then
		create_backup_with_rotation "$opencode_config" "opencode"
		mv "$tmp_config" "$opencode_config"
		print_success "QuickFile MCP configured with least-privilege bearer-token injection"
	else
		rm -f "$tmp_config"
		print_warning "Failed to update OpenCode config - add manually"
	fi
	return 0
}

setup_quickfile_mcp() {
	local canonical_quickfile_dir="$HOME/Git/mcp/quickfile-mcp"
	local legacy_quickfile_dir="$HOME/Git/quickfile-mcp"
	local quickfile_dir="$canonical_quickfile_dir"

	if [[ ! -e "$canonical_quickfile_dir" && -f "$legacy_quickfile_dir/package.json" ]]; then
		quickfile_dir="$legacy_quickfile_dir"
		print_info "Using the existing legacy QuickFile MCP path: $legacy_quickfile_dir"
	fi

	# Check prerequisites before announcing setup (GH#5240)
	if ! command -v node &>/dev/null; then
		print_skip "QuickFile MCP" "Node.js not installed" "Install nvm; setup enforces quickfile-mcp's exact .nvmrc version"
		setup_track_deferred "QuickFile MCP" "Install the Node.js version declared by quickfile-mcp"
		return 0
	fi

	# Prerequisites met — proceed with setup
	print_info "Setting up QuickFile MCP server..."

	# Clone and build (returns 1 if skipped or failed)
	if ! _setup_quickfile_mcp_clone_and_build "$quickfile_dir"; then
		return 0
	fi

	_setup_quickfile_mcp_check_tokens
	_setup_quickfile_mcp_update_opencode

	print_info "Documentation: ~/.aidevops/agents/services/accounting/quickfile.md"
	return 0
}
