#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# MCP Connection Failure Diagnostics
# Usage: mcp-diagnose.sh <mcp-name>
#        mcp-diagnose.sh check-all
#
# Diagnoses common MCP connection issues:
# - Command availability
# - Version mismatches
# - Configuration errors
# - Known breaking changes
#
# check-all: scans all enabled MCP servers and reports which are unavailable,
# helping identify dead tool schemas that waste context tokens (t1682).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
source "${SCRIPT_DIR}/shared-constants.sh"

set -euo pipefail

PLAYWRIGHT_MCP_PACKAGE="@playwright/mcp"
PLAYWRIGHT_MCP_NAME="playwright"
PLAYWRIGHT_MCP_SPEC="${PLAYWRIGHT_MCP_PACKAGE}@0.0.79"
PLAYWRIGHT_MCP_RUN="npx -y ${PLAYWRIGHT_MCP_SPEC}"
PLAYWRITER_MCP_NAME="playwriter"

show_usage() {
	echo "Usage: mcp-diagnose.sh <mcp-name>"
	echo "       mcp-diagnose.sh check-all"
	echo ""
	echo "Examples:"
	echo "  mcp-diagnose.sh context7"
	echo "  mcp-diagnose.sh check-all"
	return 0
}

MCP_NAME="${1:-}"

case "$MCP_NAME" in
help | --help | -h)
	show_usage
	exit 0
	;;
"")
	show_usage
	exit 1
	;;
esac

# =============================================================================
# check-all: scan all enabled MCP servers for connection errors (t1682)
# Identifies servers whose tool schemas are in context but can't execute.
#
# Decomposed into helpers (GH#8516):
#   _resolve_mcp_config   — find the MCP config file
#   _extract_server_list  — parse config into tab-separated server list
#   _print_remediation    — display fix instructions for errored servers
#   _check_all_mcps       — orchestrator
# =============================================================================

# Resolve the MCP config file path.
# Tries the runtime registry first (for all detected runtimes), then falls back
# to platform-aware candidate paths in priority order:
#   1. Claude Code CLI:     ~/.config/Claude/Claude.json
#   2. Claude Desktop macOS: ~/Library/Application Support/Claude/claude_desktop_config.json
#   3. OpenCode:            ~/.config/opencode/opencode.json
# Echoes the resolved path on stdout.
# Returns: 0 if a valid config file was found, 1 otherwise.
_resolve_mcp_config() {
	local config_file=""

	# Try runtime registry for all detected runtimes (preferred — registry-driven)
	if type rt_detect_configured &>/dev/null; then
		local _rt_id
		while IFS= read -r _rt_id; do
			local _cfg
			_cfg=$(rt_config_path "$_rt_id" 2>/dev/null) || continue
			if [[ -n "$_cfg" && -f "$_cfg" ]]; then
				config_file="$_cfg"
				break
			fi
		done < <(rt_detect_configured 2>/dev/null)
	fi

	# Fallback: platform-aware candidate paths in priority order
	if [[ -z "$config_file" || ! -f "$config_file" ]]; then
		local _candidates=(
			"$HOME/.claude.json"
			"$HOME/.config/Claude/Claude.json"
			"$HOME/Library/Application Support/Claude/claude_desktop_config.json"
			"$HOME/.config/opencode/opencode.json"
		)
		local _c
		for _c in "${_candidates[@]}"; do
			if [[ -f "$_c" ]]; then
				config_file="$_c"
				break
			fi
		done
	fi

	if [[ -z "$config_file" || ! -f "$config_file" ]]; then
		echo -e "${RED}✗ No MCP config file found. Checked:${NC}" >&2
		echo -e "${RED}  ~/.claude.json${NC}" >&2
		echo -e "${RED}  ~/.config/Claude/Claude.json${NC}" >&2
		echo -e "${RED}  ~/Library/Application Support/Claude/claude_desktop_config.json${NC}" >&2
		echo -e "${RED}  ~/.config/opencode/opencode.json${NC}" >&2
		return 1
	fi

	echo "$config_file"
	return 0
}

# Extract enabled MCP server names and their commands from a config file.
# Arguments:
#   $1 - config file path (required)
# Output: tab-separated lines: name\tserver_type\tcmd_path
# Returns: 0 on success, 1 on parse failure.
_extract_server_list() {
	local config_file="$1"

	python3 - "$config_file" <<'PYEOF'
import json, sys

config_file = sys.argv[1]
with open(config_file) as f:
    cfg = json.load(f)

# Support both 'mcp' (opencode) and 'mcpServers' (Claude Code / other runtimes)
mcp_section = cfg.get('mcp', cfg.get('mcpServers', {}))

for name, server in mcp_section.items():
    enabled = server.get('enabled', True)
    if not enabled:
        continue
    server_type = server.get('type', 'stdio')
    # 'remote' and 'sse' are network-based MCPs — skip connectivity check
    if server_type in ('remote', 'sse'):
        print(f"{name}\tremote\t")
        continue
    cmd = server.get('command', [])
    if isinstance(cmd, list) and len(cmd) > 0:
        print(f"{name}\tlocal\t{cmd[0]}")
    elif isinstance(cmd, str):
        print(f"{name}\tlocal\t{cmd}")
    else:
        print(f"{name}\tlocal\t")
PYEOF
	return $?
}

# Print remediation advice for errored MCP servers.
# Arguments:
#   $1 - config file path
#   $2..N - errored server names
# Returns: 0 always.
_print_remediation() {
	local config_file="$1"
	shift
	# Remaining args are errored server names

	echo ""
	echo -e "${YELLOW}=== Errored Servers — Dead Tool Schemas in Context ===${NC}"
	echo ""
	echo "These servers have tool schemas registered but cannot execute."
	echo "Each errored server wastes context tokens on unusable tools."
	echo ""
	echo "Remediation options:"
	echo ""
	echo "  Option A — Fix the connection (preferred):"
	local name
	for name in "$@"; do
		echo "    mcp-diagnose.sh $name"
	done
	echo ""
	echo "  Option B — Disable until fixed (removes schemas from context):"
	echo "    Edit $config_file"
	for name in "$@"; do
		echo "    Set \"$name\": { ..., \"enabled\": false }"
	done
	echo ""
	echo "  Option C — Remove registration entirely:"
	for name in "$@"; do
		echo "    Delete the \"$name\" entry from $config_file"
	done
	echo ""
	echo -e "${BLUE}Tip:${NC} After fixing, restart your AI runtime to reload tool schemas."
	return 0
}

# Collect all unique MCP config files across all detected runtimes.
# Outputs one config file path per line (no duplicates).
_collect_all_configs() {
	local seen=()
	local config_file=""

	# Registry-driven: iterate all detected runtimes
	if type rt_detect_configured &>/dev/null; then
		local _rt_id
		while IFS= read -r _rt_id; do
			local _cfg
			_cfg=$(rt_config_path "$_rt_id" 2>/dev/null) || continue
			if [[ -n "$_cfg" && -f "$_cfg" ]]; then
				# Deduplicate: check if already in seen array
				local _dup=false
				if [[ ${#seen[@]} -gt 0 ]]; then
					local _s
					for _s in "${seen[@]}"; do
						[[ "$_s" == "$_cfg" ]] && _dup=true && break
					done
				fi
				if [[ "$_dup" == "false" ]]; then
					seen+=("$_cfg")
					echo "$_cfg"
				fi
			fi
		done < <(rt_detect_configured 2>/dev/null)
	fi

	# Fallback candidates not covered by registry
	local _fallback_candidates=(
		"$HOME/.claude.json"
		"$HOME/.config/Claude/Claude.json"
		"$HOME/Library/Application Support/Claude/claude_desktop_config.json"
		"$HOME/.config/opencode/opencode.json"
	)
	local _c
	for _c in "${_fallback_candidates[@]}"; do
		[[ -f "$_c" ]] || continue
		local _dup=false
		if [[ ${#seen[@]} -gt 0 ]]; then
			local _s
			for _s in "${seen[@]}"; do
				[[ "$_s" == "$_c" ]] && _dup=true && break
			done
		fi
		if [[ "$_dup" == "false" ]]; then
			seen+=("$_c")
			echo "$_c"
		fi
	done
	return 0
}

# Scan a single config file and report MCP server health.
# Arguments:
#   $1 - config file path
#   $2 - name of array variable to append errored server names to (passed by name)
# Outputs results to stdout. Increments global ok_count/error_count/skip_count.
# Parse failures are non-fatal: logs an error and returns 0 so the caller continues.
_scan_config_file() {
	local config_file="$1"
	local errored_var="$2"

	local server_list
	if ! server_list=$(_extract_server_list "$config_file" 2>/dev/null); then
		echo -e "  ${RED}✗ Failed to parse config file — skipping${NC}"
		return 0
	fi

	if [[ -z "$server_list" ]]; then
		echo -e "  ${YELLOW}(no enabled MCP servers)${NC}"
		return 0
	fi

	while IFS=$'\t' read -r name server_type cmd_path; do
		[[ -z "$name" ]] && continue

		if [[ "$server_type" == "remote" ]]; then
			echo -e "  ${CYAN}[remote]${NC} $name — skipping connectivity check (remote MCP)"
			((++skip_count))
			continue
		fi

		# For local MCPs: check if the command binary exists
		# cmd_path may be a full path (e.g. /home/user/.nvm/.../npx) or a bare name
		local cmd_ok=false
		if [[ -n "$cmd_path" ]]; then
			if [[ -x "$cmd_path" ]]; then
				cmd_ok=true
			elif command -v "$cmd_path" &>/dev/null; then
				cmd_ok=true
			fi
		fi

		if [[ "$cmd_ok" == "true" ]]; then
			echo -e "  ${GREEN}[ok]${NC}     $name"
			((++ok_count))
		else
			echo -e "  ${RED}[error]${NC}  $name — command not found: ${cmd_path:-<none>}"
			# Append to the caller-provided array variable by name
			eval "${errored_var}+=(\"$name\")"
			((++error_count))
		fi
	done <<<"$server_list"
	return 0
}

# Orchestrator: scan all enabled MCP servers across all runtime configs.
_check_all_mcps() {
	echo -e "${BLUE}=== MCP Server Health Check (t1682) ===${NC}"
	echo ""
	echo "Scanning all enabled MCP servers for connection errors..."
	echo "Errored servers inject dead tool schemas into context, wasting tokens."
	echo ""

	local all_configs=()
	while IFS= read -r _cfg; do
		all_configs+=("$_cfg")
	done < <(_collect_all_configs)

	if [[ ${#all_configs[@]} -eq 0 ]]; then
		echo -e "${RED}✗ No MCP config files found.${NC}"
		echo "  Checked: ~/.claude.json, ~/.config/Claude/Claude.json,"
		echo "           ~/Library/Application Support/Claude/claude_desktop_config.json,"
		echo "           ~/.config/opencode/opencode.json"
		return 1
	fi

	local ok_count=0
	local error_count=0
	local skip_count=0
	local any_errors=false

	local config_file
	for config_file in "${all_configs[@]}"; do
		echo "Config: $config_file"
		# Per-config errored names array — remediation points to the correct config
		local _cfg_errored=()
		_scan_config_file "$config_file" "_cfg_errored"
		echo ""
		if [[ ${#_cfg_errored[@]} -gt 0 ]]; then
			_print_remediation "$config_file" "${_cfg_errored[@]}"
			any_errors=true
		fi
	done

	echo "Summary: ${ok_count} ok, ${error_count} errored, ${skip_count} skipped (remote)"

	if [[ "$any_errors" == "true" ]]; then
		return 1
	fi

	echo ""
	echo -e "${GREEN}All enabled local MCP servers have reachable commands.${NC}"
	return 0
}

# =============================================================================
# Single-server diagnosis (original behaviour)
# =============================================================================
if [[ "$MCP_NAME" == "check-all" ]]; then
	_check_all_mcps
	exit $?
fi

echo -e "${BLUE}=== MCP Diagnosis: $MCP_NAME ===${NC}"
echo ""

# Collect runtime configurations before checking versions so a runtime's actual
# command is diagnosed rather than a same-named PATH executable.
MCP_CONFIG_SEPARATOR=:
MCP_REMOTE_TYPE=remote
_MCP_DIAG_CONFIGS=()
if type rt_detect_configured &>/dev/null; then
	while IFS= read -r _rt_id; do
		_cfg=$(rt_config_path "$_rt_id") || continue
		[[ -n "$_cfg" && -f "$_cfg" ]] && _MCP_DIAG_CONFIGS+=("${_rt_id}${MCP_CONFIG_SEPARATOR}${_cfg}")
	done < <(rt_detect_configured)
fi
# Fallback if registry is unavailable — check platform-aware candidates.
if [[ ${#_MCP_DIAG_CONFIGS[@]} -eq 0 ]]; then
	declare -a _fallback_candidates
	_fallback_candidates=(
		"claude-code${MCP_CONFIG_SEPARATOR}$HOME/.claude.json"
		"claude-code${MCP_CONFIG_SEPARATOR}$HOME/.config/Claude/Claude.json"
		"claude-code${MCP_CONFIG_SEPARATOR}$HOME/Library/Application Support/Claude/claude_desktop_config.json"
		"opencode${MCP_CONFIG_SEPARATOR}$HOME/.config/opencode/opencode.json"
	)
	_fc=""
	_fc_rt=""
	_fc_path=""
	for _fc in "${_fallback_candidates[@]}"; do
		_fc_rt="${_fc%%"${MCP_CONFIG_SEPARATOR}"*}"
		_fc_path="${_fc#*"${MCP_CONFIG_SEPARATOR}"}"
		[[ -f "$_fc_path" ]] && _MCP_DIAG_CONFIGS+=("${_fc_rt}${MCP_CONFIG_SEPARATOR}${_fc_path}")
	done
fi

# 0. Detect if this is a remote/SSE MCP by reading its type from config files.
# Config-driven: reads the 'type' field from the MCP entry rather than hardcoding names.
MCP_IS_REMOTE=false
MCP_CONFIGURED_TYPE=""
_detect_mcp_type() {
	local mcp_name="$1"
	local config_file="$2"
	python3 - "$config_file" "$mcp_name" <<'PYEOF'
import json, sys
config_file, mcp_name = sys.argv[1], sys.argv[2]
try:
    with open(config_file) as f:
        cfg = json.load(f)
    mcp_section = cfg.get('mcp', cfg.get('mcpServers', {}))
    entry = mcp_section.get(mcp_name, {})
    print(entry.get('type', ''))
except Exception:
    print('')
PYEOF
}

# GH#40451: the OpenCode plugin registry decides the runtime type for
# registry-only servers and for OpenCode entries it always overwrites (e.g.
# sentry replaces a legacy local+token config), so a remote OAuth server is
# never treated as a CLI. Other runtimes keep their configured type.
# Prints "<type> <overwrite:0|1>", or nothing when unknown.
_registry_mcp_type() {
	local mcp_name="$1"
	local registry="${SCRIPT_DIR}/../plugins/opencode-aidevops/mcp-registry.mjs"
	[[ -f "$registry" ]] && command -v node >/dev/null 2>&1 || return 0
	# shellcheck disable=SC2016 # JavaScript template literal, not shell expansion.
	node --input-type=module -e '
const [registry, name] = process.argv.slice(1);
const { getMcpRegistry } = await import(new URL(`file://${registry}`).href);
const entry = getMcpRegistry().find((mcp) => mcp.name === name);
if (typeof entry?.type === "string") process.stdout.write(`${entry.type} ${entry.alwaysOverwrite ? 1 : 0}`);
' "$registry" "$mcp_name" 2>/dev/null || true
	return 0
}
_registry_type="" _registry_overwrite=0
read -r _registry_type _registry_overwrite <<<"$(_registry_mcp_type "$MCP_NAME")" || true

# Check all config files for this MCP's type.
# Prefer 'remote' or 'sse' if found in any config (an enabled remote entry
# takes precedence over a disabled local entry in another config).
for _diag_entry in "${_MCP_DIAG_CONFIGS[@]}"; do
	if [[ "${_diag_entry%%"${MCP_CONFIG_SEPARATOR}"*}" == "opencode" && "$_registry_overwrite" == "1" && -n "$_registry_type" ]]; then
		_mcp_type="$_registry_type"
	else
		_mcp_type=$(_detect_mcp_type "$MCP_NAME" "${_diag_entry#*"${MCP_CONFIG_SEPARATOR}"}" 2>/dev/null)
	fi
	if [[ "$_mcp_type" == "$MCP_REMOTE_TYPE" || "$_mcp_type" == "sse" ]]; then
		MCP_CONFIGURED_TYPE="$_mcp_type"
		break
	elif [[ -n "$_mcp_type" && -z "$MCP_CONFIGURED_TYPE" ]]; then
		MCP_CONFIGURED_TYPE="$_mcp_type"
	fi
done
if [[ -z "$MCP_CONFIGURED_TYPE" && -n "$_registry_type" ]]; then
	MCP_CONFIGURED_TYPE="$_registry_type"
fi

if [[ "$MCP_CONFIGURED_TYPE" == "$MCP_REMOTE_TYPE" || "$MCP_CONFIGURED_TYPE" == "sse" ]]; then
	MCP_IS_REMOTE=true
fi

# 1. Check if command exists
echo "1. Checking command availability..."
# Map MCP names to their CLI commands
PINNED_NPM_SPEC=""
case "$MCP_NAME" in
context7)
	CLI_CMD="context7"
	NPM_PKG="@context7/mcp"
	;;
playwright)
	CLI_CMD="playwright-mcp"
	NPM_PKG="$PLAYWRIGHT_MCP_PACKAGE"
	PINNED_NPM_SPEC="$PLAYWRIGHT_MCP_SPEC"
	;;
*)
	CLI_CMD="$MCP_NAME"
	NPM_PKG="$MCP_NAME"
	;;
esac

# GH#35515: a disabled, aidevops-generated on-demand Playwriter entry
# (npx [-y] / bun x playwriter@X.Y.Z) is reported from its exact pin without
# launching the runner or a relay. Prints executable<TAB>version<TAB>port.
_configured_generated_playwriter_pin() {
	local config_file="$1"

	python3 - "$config_file" <<'PYEOF'
import json
import os
import re
import sys

try:
    with open(sys.argv[1]) as stream:
        config = json.load(stream)
    entry = config.get('mcp', config.get('mcpServers', {})).get('playwriter', {})
    command = entry.get('command')
    if entry.get('enabled', True) is False and isinstance(command, list) and len(command) >= 2 \
            and all(isinstance(part, str) for part in command):
        pin = re.fullmatch(r'playwriter@([0-9]+\.[0-9]+\.[0-9]+)', command[-1])
        runner = os.path.basename(command[0])
        if pin and (runner == 'npx' and command[1:] in ([command[-1]], ['-y', command[-1]])
                    or runner == 'bun' and command[1:] == ['x', command[-1]]):
            print(f'{command[0]}\t{pin.group(1)}\t19988')
except Exception:
    pass
PYEOF
	return 0
}

# Safely version-check a configured local command array. Shell strings and
# shell runners are intentionally excluded: diagnostics must not evaluate
# configuration content. Package runners are accepted only for their exact
# configured MCP package shape.
_configured_command_version() {
	local config_file="$1"
	local mcp_name="$2"
	local expected_package="$3"
	local pinned_package_spec="$4"

	python3 - "$config_file" "$mcp_name" "$expected_package" "$pinned_package_spec" <<'PYEOF'
import json
import os
import re
import subprocess
import sys

config_file, mcp_name, expected_package, pinned_package_spec = sys.argv[1:]

def allowed_package_spec(package_spec):
    if package_spec == expected_package:
        return True
    prefix = f'{expected_package}@'
    if not package_spec.startswith(prefix):
        return False
    selector = package_spec[len(prefix):]
    return re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._+-]*', selector) is not None

try:
    with open(config_file) as stream:
        config = json.load(stream)
    entry = config.get('mcp', config.get('mcpServers', {})).get(mcp_name, {})
    command = entry.get('command')
    enabled = entry.get('enabled', True)
    if (entry.get('type') in ('remote', 'sse')
            or not isinstance(command, list) or not command
            or len(command) > 24 or any(not isinstance(part, str) or not part or '\x00' in part for part in command)):
        raise ValueError('no safe configured command array')

    executable = command[0]
    runner = os.path.basename(executable)
    shell_runners = {'sh', 'bash', 'zsh', 'fish', 'cmd', 'powershell', 'pwsh'}
    if runner in shell_runners:
        package_index = next((index for index, part in enumerate(command)
            if allowed_package_spec(part)), None)
        if (mcp_name != 'playwright' or package_index is None or package_index < 2
                or command[package_index - 2] != 'npx'
                or command[package_index - 1] not in ('-y', '--yes')
                or command[package_index] != pinned_package_spec):
            raise ValueError('shell runner is not safe for diagnostics')
        invocation = ['npx', command[package_index - 1], command[package_index], '--version']
    elif runner == 'npx':
        package_args = command[1:]
        runner_args = []
        if package_args and package_args[0] in ('-y', '--yes'):
            runner_args = [package_args[0]]
            package_args = package_args[1:]
        if not package_args:
            raise ValueError('unsupported npx package invocation')
        package_spec = package_args[0]
        if (not allowed_package_spec(package_spec)
                or pinned_package_spec and package_spec != pinned_package_spec
                or enabled is False and not pinned_package_spec):
            raise ValueError('unsupported npx package invocation')
        invocation = [executable, *runner_args, package_spec, '--version']
    elif runner == 'bun':
        package_spec = command[2] if len(command) >= 3 else ''
        if (len(command) < 3 or command[1] != 'x' or not allowed_package_spec(package_spec)
                or pinned_package_spec and package_spec != pinned_package_spec
                or enabled is False and not pinned_package_spec):
            raise ValueError('unsupported bun package invocation')
        invocation = [*command[:3], '--version']
    else:
        if enabled is False:
            raise ValueError('disabled direct command is not safe for diagnostics')
        invocation = [executable, '--version']

    result = subprocess.run(
        invocation,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        timeout=3,
        check=False,
    )
    relay_port = '19988'
    for index, part in enumerate(command):
        if part == '--port' and index + 1 < len(command) and command[index + 1].isdigit():
            relay_port = command[index + 1]
        elif part.startswith('--port=') and part[7:].isdigit():
            relay_port = part[7:]
    if not 1 <= int(relay_port) <= 65535:
        relay_port = '19988'

    version = result.stdout.splitlines()[0].strip() if result.stdout else 'unknown'
    version = version.replace('\t', ' ')[:160]
    print(f'{executable}\t{version}\t{relay_port}')
except Exception:
    pass
PYEOF
	return 0
}

# Query only the configured localhost relay port; never follow URLs or print
# its environment. The endpoint's JSON version is sufficient for mismatch
# diagnosis and the one-second timeout bounds a stale relay.
_playwriter_relay_version() {
	local relay_port="$1"

	python3 - "$relay_port" <<'PYEOF'
import http.client
import json
import sys

try:
    connection = http.client.HTTPConnection('127.0.0.1', int(sys.argv[1]), timeout=1)
    connection.request('GET', '/version')
    response = connection.getresponse()
    if 200 <= response.status < 300:
        version = json.loads(response.read(1024).decode("utf-8")).get("version")
        if isinstance(version, str):
            print(version.replace('\t', ' ').replace('\n', ' ')[:160])
    connection.close()
except Exception:
    pass
PYEOF
	return 0
}

# GH#34648: classify why the Playwriter MCP can report "extension is not
# connected" while the browser shows an enabled (green) tab. Reads only the
# loopback relay endpoints and the current relay run's upstream log
# (truncated by each relay start). Prints counts and versions, never profile
# emails, tab URLs/titles or tokens, and never stops or changes a process.
_playwriter_extension_diagnosis() {
	local relay_port="$1"
	local relay_version="$2"
	local expected_version="$3"
	local package_cache="$4"

	python3 - "$relay_port" "$relay_version" "$expected_version" "$package_cache" <<'PYEOF' || return 1
import http.client
import json
import os
import re
import socket
import subprocess
import sys

port = int(sys.argv[1])
relay_version = sys.argv[2]
expected_version = sys.argv[3]
package_cache = sys.argv[4]
log_path = os.environ.get('PLAYWRITER_LOG_FILE_PATH') or os.path.join(
    os.path.expanduser('~'), '.playwriter', 'relay-server.log')

EVENTS = (
    ('connected', re.compile(r'Extension connected \(')),
    ('disconnected', re.compile(r'Extension disconnected: ')),
    ('rejected', re.compile(r'Rejecting /(extension|cdp) WebSocket')),
    ('port-conflict', re.compile(r'already bound to port|is in use by a non-relay process')),
    # Client routes only: this diagnostic's own status probe is also rejected.
    ('token-rejected', re.compile(r'Rejecting /(cdp|cli|recording)\S*: invalid or missing token')),
)

GUIDANCE = {
    'relay-down': 'No relay is listening. The MCP starts one on activation and the guarded relay stops on disconnect; rerun while the Playwriter MCP is connected, and use the relay log summary for the last run.',
    # GH#35697: a cold npx cache cannot start the relay inside its proof window.
    'relay-down (pinned package not cached)': f'No relay is listening and npx cannot run playwriter@{expected_version} without downloading it. Warm it once with: PLAYWRITER_TELEMETRY=0 DO_NOT_TRACK=1 npx -y playwriter@{expected_version} --version, then reconnect. Never run the commands the extension page suggests.',
    'relay-unresponsive': f'Port {port} is held by a process that does not answer /version. Identify it with: lsof -nP -iTCP:{port} -sTCP:LISTEN (aidevops never terminates it).',
    'relay-version-mismatch': 'A relay from another Playwriter version owns the port; stop it from the session or terminal that started it, then reconnect.',
    'relay-up-no-extension': 'The relay has no extension attached. If the user reports a green icon, report a browser/relay mismatch (another Chrome profile, a relay replaced after the extension connected, or an extension socket that has not reconnected). Do not ask the user to enable the tab again.',
    'extension-rejected': 'The relay refused the extension WebSocket (see log lines): the installed extension ID or origin is not one this relay accepts. Use the Chrome Web Store build of Playwriter.',
    'extension-connected': 'The relay sees the extension. A not-connected error now means the MCP session lost its attachment: reconnect the MCP and repeat the tab preflight.',
    'extension-state-unknown': 'The relay extension status could not be read and no relay log was found; report the state as unverified rather than asking the user to enable the tab.',
}


def clean(text, limit=200):
    return re.sub(r'[^\x20-\x7e]', '?', text)[:limit]


def port_open():
    try:
        with socket.create_connection(('127.0.0.1', port), timeout=1):
            return True
    except OSError:
        return False


def port_listeners():
    """Return 'pid:name' for port listeners. Never argv: `playwriter serve --token` carries a secret."""
    try:
        pids = subprocess.run(
            ['lsof', '-nP', f'-iTCP:{port}', '-sTCP:LISTEN', '-t'],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            text=True, timeout=3, check=False).stdout.split()
    except (OSError, subprocess.SubprocessError):
        return []
    listeners = []
    for pid in pids[:4]:
        if not pid.isdigit():
            continue
        try:
            name = subprocess.run(
                ['ps', '-o', 'comm=', '-p', pid],
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                text=True, timeout=3, check=False).stdout.strip()
        except (OSError, subprocess.SubprocessError):
            name = ''
        listeners.append(f'{pid}:{clean(os.path.basename(name), 60) or "unknown"}')
    return listeners


def extension_status():
    """Return (state, local_extensions); state is ok, token-protected or unavailable."""
    try:
        connection = http.client.HTTPConnection('127.0.0.1', port, timeout=2)
        connection.request('GET', '/extensions/status')
        response = connection.getresponse()
        body = response.read(65536)
        connection.close()
    except Exception:
        return 'unavailable', []
    if response.status in (401, 403):
        return 'token-protected', []
    if not 200 <= response.status < 300:
        return 'unavailable', []
    try:
        extensions = json.loads(body.decode('utf-8')).get('extensions')
    except Exception:
        return 'unavailable', []
    if not isinstance(extensions, list):
        return 'unavailable', []
    local = []
    for extension in extensions:
        if not isinstance(extension, dict):
            continue
        stable_key = extension.get('stableKey')
        if isinstance(stable_key, str) and stable_key.startswith('remote:'):
            continue
        targets = extension.get('activeTargets')
        version = extension.get('playwriterVersion')
        local.append((targets if isinstance(targets, int) else 0,
                      clean(version, 40) if isinstance(version, str) else 'unknown'))
    return 'ok', local


def read_log_events():
    """Return (found, ordered events, classified lines, raw tail) from the current relay log."""
    try:
        with open(log_path, 'rb') as stream:
            stream.seek(0, os.SEEK_END)
            stream.seek(max(0, stream.tell() - 262144))
            text = stream.read().decode('utf-8', 'replace')
    except OSError:
        return False, [], [], ''
    events, lines = [], []
    for line in text.splitlines():
        for name, pattern in EVENTS:
            if pattern.search(line):
                events.append(name)
                lines.append(clean(line))
                break
    return True, events, lines, text


# GH#35955: on connect the extension re-attaches tabs approved in an earlier
# session ("Successfully re-attached tab"); a click attaches a new tab id.
# Only counts are reported: tab ids and URLs are never printed.
REATTACHED_TAB = re.compile(r'Successfully re-attached tab:\s*(\d+)')
ATTACHED_TAB = re.compile(r'Debugger attached successfully to tab:\s*(\d+)')


def attachment_counts(text):
    """Return (stale re-attached, newly attached) tab counts since the latest extension connect."""
    start = max((match.end() for match in re.finditer(r'Extension connected \(', text)), default=0)
    reattached = set(REATTACHED_TAB.findall(text[start:]))
    return len(reattached), len(set(ATTACHED_TAB.findall(text[start:])) - reattached)


log_found, events, event_lines, log_text = read_log_events()
last_extension_event = next(
    (event for event in reversed(events) if event in ('connected', 'disconnected')), None)
last_connect = max((i for i, event in enumerate(events) if event == 'connected'), default=-1)
rejected_since_connect = any(event == 'rejected' for event in events[last_connect + 1:])

source = 'relay /version probe'
local_extensions = []
if not relay_version:
    verdict = 'relay-unresponsive' if port_open() else 'relay-down'
    if verdict == 'relay-down' and package_cache == 'missing':
        verdict = 'relay-down (pinned package not cached)'
elif expected_version and relay_version != expected_version:
    verdict = 'relay-version-mismatch'
else:
    source = 'relay status endpoint'
    state, local_extensions = extension_status()
    if state == 'ok':
        if local_extensions:
            verdict = 'extension-connected'
        elif rejected_since_connect:
            verdict = 'extension-rejected'
        else:
            verdict = 'relay-up-no-extension'
    elif log_found:
        # Each relay start truncates the log, so no connect event means no
        # extension has attached to the running relay.
        source = 'relay log (status endpoint is token-protected)' if state == 'token-protected' \
            else 'relay log (status endpoint unavailable)'
        if last_extension_event == 'connected':
            verdict = 'extension-connected'
        elif rejected_since_connect:
            verdict = 'extension-rejected'
        else:
            verdict = 'relay-up-no-extension'
    else:
        source = f'status endpoint {state}; no relay log'
        verdict = 'extension-state-unknown'

print(f'   Relay extension state: {verdict} (source: {source})')
if not verdict.startswith('relay-down'):
    listeners = port_listeners()
    print(f"   Port {port} listener(s): {', '.join(listeners) if listeners else 'not identified (lsof unavailable or no permission)'}")
if local_extensions:
    tabs = sum(targets for targets, _ in local_extensions)
    versions = ', '.join(sorted({version for _, version in local_extensions}))
    print(f'   Connected local extensions: {len(local_extensions)}; enabled tabs: {tabs}; extension Playwriter version(s): {versions}')
if log_found:
    counts = {name: events.count(name) for name, _ in EVENTS}
    print('   Relay log (current or last run): '
          f"{counts['connected']} extension connect(s), {counts['disconnected']} disconnect(s), "
          f"{counts['rejected']} rejected extension socket(s), {counts['port-conflict']} port conflict(s), "
          f"{counts['token-rejected']} token rejection(s); last extension event: {last_extension_event or 'none'}")
    for line in event_lines[-5:]:
        print(f'     | {line}')
    stale_tabs, fresh_tabs = attachment_counts(log_text)
    print(f'   Tab attachments since last extension connect: {stale_tabs} stale-reattached '
          f'(approved in an earlier session), {fresh_tabs} newly attached; '
          'focused-tab match: unverified (the extension does not report its focused tab)')
else:
    print('   Relay log: not found (no relay has run for this user, or PLAYWRITER_LOG_FILE_PATH differs)')
    stale_tabs = fresh_tabs = 0
print(f'   Guidance: {GUIDANCE[verdict]}')
if stale_tabs and not fresh_tabs:
    print('   Stale re-attach: tabs re-attached at connect are never a current approval. Keep waiting for a new '
          'click on the intended tab; the user can detach a stale tab by clicking its Playwriter icon or '
          'removing it from the playwriter tab group.')
PYEOF
	return 0
}

_normalize_path() {
	local path="$1"
	[[ -n "$path" ]] || return 0
	if command -v python3 >/dev/null 2>&1; then
		python3 -c 'import os, sys; print(os.path.normpath(os.path.abspath(sys.argv[1])))' "$path" 2>/dev/null && return 0
	fi
	printf '%s\n' "${path%/}"
	return 0
}

_is_opencode_v2_runtime() {
	if [[ "${AIDEVOPS_OPENCODE_PROFILE:-}" == "v2" ]]; then
		return 0
	fi
	if [[ "${AIDEVOPS_OPENCODE_PROFILE:-}" == "v1" ]]; then
		return 1
	fi
	local _profile_helper="${SCRIPT_DIR}/opencode-runtime-profile.py"
	if [[ -f "$_profile_helper" ]] && command -v python3 >/dev/null 2>&1 && command -v opencode2 >/dev/null 2>&1; then
		local _default_profile="" _v2_readiness=""
		_default_profile=$(python3 "$_profile_helper" default 2>/dev/null || true)
		_v2_readiness=$(python3 "$_profile_helper" v2-readiness 2>/dev/null || true)
		[[ "$_default_profile" == "v2" && "$_v2_readiness" == "ready" ]] && return 0
	fi
	return 1
}

_v2_data_override_prefix() {
	local default_v2_data="" configured_v2_data="" default_xdg_data="" v2_data="" norm_xdg="" norm_v2_data=""
	default_v2_data=$(_normalize_path "${HOME}/.aidevops/runtimes/opencode-v2/data")
	configured_v2_data="$default_v2_data"
	[[ -z "${AIDEVOPS_OPENCODE_V2_ROOT:-}" ]] || configured_v2_data=$(_normalize_path "${AIDEVOPS_OPENCODE_V2_ROOT}/data")
	default_xdg_data=$(_normalize_path "${HOME}/.local/share")
	v2_data="${AIDEVOPS_OPENCODE_V2_DATA_HOME:-}"
	if [[ -z "$v2_data" && "${AIDEVOPS_OPENCODE_PROFILE:-}" == "v2" && -n "${XDG_DATA_HOME:-}" ]]; then
		norm_xdg=$(_normalize_path "$XDG_DATA_HOME")
		[[ "$norm_xdg" == "$default_xdg_data" ]] || v2_data="$XDG_DATA_HOME"
	fi
	[[ -n "$v2_data" ]] || return 0
	norm_v2_data=$(_normalize_path "$v2_data")
	if ! [[ "$norm_v2_data" == "$default_v2_data" && "$norm_v2_data" == "$configured_v2_data" ]]; then
		printf 'AIDEVOPS_OPENCODE_V2_DATA_HOME=%q ' "$v2_data"
	fi
	return 0
}

if [[ "$MCP_IS_REMOTE" == "true" ]]; then
	echo -e "   ${CYAN}[remote]${NC} $MCP_NAME is a remote/SSE MCP (type: ${MCP_CONFIGURED_TYPE}) — no local command required."
	echo "   Remote MCPs connect over the network and cannot be diagnosed locally."
	if _is_opencode_v2_runtime; then
		_v2_prefix=$(_v2_data_override_prefix)
		echo "   OAuth login status (OpenCode V2): ${_v2_prefix}opencode2 mcp list"
		echo "   Log in (OpenCode V2): /mcps in OpenCode, or ${_v2_prefix}opencode2 mcp auth $(printf '%q' "$MCP_NAME")"
	else
		_store_prefix=""
		[[ -z "${XDG_DATA_HOME:-}" ]] || _store_prefix="XDG_DATA_HOME=$(printf '%q' "$XDG_DATA_HOME") "
		echo "   OAuth login status for this credential store: ${_store_prefix}opencode mcp auth list"
		echo "   Log in (same store): ${_store_prefix}opencode mcp auth $(printf '%q' "$MCP_NAME")"
	fi
	echo ""
	echo "4. Known issues for $MCP_NAME..."
	case "$MCP_NAME" in
	cloudflare-api)
		echo "   - SSE-based remote MCP (type: sse)"
		echo "   - Requires Cloudflare account and OAuth; errors if unauthenticated"
		echo "   - Use: \"type\": \"sse\", \"url\": \"https://mcp.cloudflare.com/mcp\""
		echo "   - To disable: set \"enabled\": false in your MCP config"
		;;
	openapi-search)
		echo "   - SSE-based remote MCP (type: sse)"
		echo "   - Requires network access to openapi-mcp.openapisearch.com"
		echo "   - Use: \"type\": \"sse\", \"url\": \"https://openapi-mcp.openapisearch.com/mcp\""
		echo "   - To disable: set \"enabled\": false in your MCP config"
		;;
	context7)
		echo "   - Remote MCP, no local command needed"
		echo "   - Use: \"type\": \"remote\", \"url\": \"https://mcp.context7.com/mcp\""
		;;
	*)
		echo "   - Remote/SSE MCP (type: ${MCP_CONFIGURED_TYPE}) — no local command required"
		echo "   - To disable: set \"enabled\": false in your MCP config"
		;;
	esac
	exit 0
fi

if command -v "$CLI_CMD" &>/dev/null; then
	echo -e "   ${GREEN}✓ Command found: $(which "$CLI_CMD")${NC}"
	# Capture full output first: piping to head -1 can SIGPIPE the CLI (some
	# print help after the version) and trigger the fallback under pipefail.
	_version_output=$("$CLI_CMD" --version 2>/dev/null || true)
	_version_line="${_version_output%%$'\n'*}"
	if [[ "$_version_line" =~ ([0-9]+\.[0-9]+\.[0-9]+) ]]; then
		INSTALLED_VERSION="${BASH_REMATCH[1]}"
	elif [[ -n "$_version_line" ]]; then
		INSTALLED_VERSION="$_version_line"
	else
		INSTALLED_VERSION="unknown"
	fi
	echo "   PATH version: $INSTALLED_VERSION"
else
	if [[ "$MCP_NAME" == "$PLAYWRIGHT_MCP_NAME" || "$MCP_NAME" == "$PLAYWRITER_MCP_NAME" ]]; then
		echo -e "   ${CYAN}[npx]${NC} No global command found; checking configured package runners"
	else
		echo -e "   ${RED}✗ Command not found: $CLI_CMD${NC}"
	fi
	INSTALLED_VERSION="unknown"
fi

# Check every local runtime configuration before comparing versions.
_configured_version_found=0
_playwriter_relay_port=19988
_playwriter_configured_version="unknown"
_playwriter_runner="npx"
for _diag_entry in "${_MCP_DIAG_CONFIGS[@]}"; do
	_diag_rt="${_diag_entry%%"${MCP_CONFIG_SEPARATOR}"*}"
	CONFIG_FILE="${_diag_entry#*"${MCP_CONFIG_SEPARATOR}"}"
	_diag_name="$_diag_rt"
	if type rt_display_name &>/dev/null; then
		_diag_name=$(rt_display_name "$_diag_rt") || _diag_name="$_diag_rt"
	fi
	_configured_command_info=""
	if [[ "$MCP_NAME" == "$PLAYWRITER_MCP_NAME" ]]; then
		_configured_command_info=$(_configured_generated_playwriter_pin "$CONFIG_FILE")
	fi
	if [[ -z "$_configured_command_info" ]]; then
		_configured_command_info=$(_configured_command_version "$CONFIG_FILE" "$MCP_NAME" "$NPM_PKG" "$PINNED_NPM_SPEC")
	fi
	[[ -z "$_configured_command_info" ]] && continue
	IFS=$'\t' read -r _configured_executable _configured_version _configured_relay_port <<<"$_configured_command_info"
	[[ -z "$_configured_executable" ]] && continue
	_configured_version_found=1
	if [[ "$MCP_NAME" == "$PLAYWRITER_MCP_NAME" && -n "$_configured_relay_port" ]]; then
		_playwriter_relay_port="$_configured_relay_port"
		_playwriter_configured_version="$_configured_version"
		_playwriter_runner="$_configured_executable"
	fi
	echo -e "   ${GREEN}✓ Configured command in ${_diag_name}: ${_configured_executable}${NC}"
	echo "   Configured version: $_configured_version"
	if [[ "$INSTALLED_VERSION" != "unknown" && "$_configured_version" != "unknown" && "$INSTALLED_VERSION" != "$_configured_version" ]]; then
		echo -e "   ${YELLOW}⚠️  VERSION MISMATCH - ${_diag_name} uses $_configured_version, PATH reports $INSTALLED_VERSION${NC}"
	fi
done

if [[ "$MCP_NAME" == "$PLAYWRITER_MCP_NAME" ]]; then
	_relay_version=$(_playwriter_relay_version "$_playwriter_relay_port")
	if [[ -n "$_relay_version" ]]; then
		echo "   Live local relay version: $_relay_version"
		if [[ "$INSTALLED_VERSION" != "unknown" && "$_relay_version" != "$INSTALLED_VERSION" ]]; then
			echo -e "   ${YELLOW}⚠️  VERSION MISMATCH - live relay uses $_relay_version, PATH reports $INSTALLED_VERSION${NC}"
		fi
		if [[ "$_playwriter_configured_version" != "unknown" && "$_relay_version" != "$_playwriter_configured_version" ]]; then
			echo -e "   ${YELLOW}⚠️  VERSION MISMATCH - live relay uses $_relay_version, configured command reports $_playwriter_configured_version${NC}"
		fi
	else
		echo "   Live local relay version: unavailable"
	fi
	# The configured runtime command defines the expected relay; a global PATH
	# install may legitimately differ and is already reported above. Generated
	# OpenCode entries are disabled and wrapped at runtime, so fall back to the
	# reviewed pin from the shared MCP policy instead of adding a pin site.
	_expected_relay_version="$_playwriter_configured_version"
	if [[ "$_expected_relay_version" == "unknown" ]]; then
		_expected_relay_version=$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import mcp_config; print(mcp_config.PLAYWRITER_MCP_PACKAGE.split("@", 1)[1])' "${SCRIPT_DIR}/lib" 2>/dev/null) || _expected_relay_version=""
	fi
	# GH#35697: reuse the launcher's own cache probe for the configured runner
	# (cached|missing|unknown; runners other than npx report unknown).
	_package_cache_state="unknown"
	if [[ -n "$_expected_relay_version" ]] && command -v node >/dev/null 2>&1; then
		_package_cache_state=$(node --input-type=module -e 'const [module, runner, version] = process.argv.slice(1); const { pathToFileURL } = await import("node:url"); const { pinnedPackageCached } = await import(pathToFileURL(module).href); const cached = pinnedPackageCached([runner, "playwriter@" + version], { name: "playwriter", version }); console.log(cached === null ? "unknown" : cached ? "cached" : "missing");' "${SCRIPT_DIR}/playwriter-package-cache.mjs" "$_playwriter_runner" "$_expected_relay_version" 2>/dev/null) || _package_cache_state="unknown"
	fi
	_playwriter_extension_diagnosis "$_playwriter_relay_port" "$_relay_version" "$_expected_relay_version" "$_package_cache_state" ||
		echo "   Relay extension state: diagnostic error (python3 failed)"
fi

if [[ "$INSTALLED_VERSION" == "unknown" && "$_configured_version_found" -eq 0 ]]; then
	if [[ "$MCP_NAME" == "$PLAYWRIGHT_MCP_NAME" ]]; then
		echo "   Try: $PLAYWRIGHT_MCP_RUN --version"
	else
		echo "   Try: npm install -g $NPM_PKG"
	fi
	exit 1
fi

# 2. Check latest version
echo ""
echo "2. Checking for updates..."
LATEST_VERSION=$(npm view "$NPM_PKG" version 2>/dev/null || echo "unknown")
echo "   PATH installed: $INSTALLED_VERSION"
echo "   Latest:    $LATEST_VERSION"

if [[ "$MCP_NAME" == "$PLAYWRITER_MCP_NAME" ]]; then
	# GH#35515: Playwriter tracks a reviewed pin; a newer registry release is
	# an adoption review, not an update instruction.
	_playwriter_approved=$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import mcp_config; print(mcp_config.PLAYWRITER_MCP_PACKAGE.split("@", 1)[1])' "${SCRIPT_DIR}/lib" 2>/dev/null) || _playwriter_approved="unknown"
	echo "   Approved pin: ${_playwriter_approved} (newer registry releases require review)"
elif [[ "$INSTALLED_VERSION" != "unknown" && "$INSTALLED_VERSION" != *"$LATEST_VERSION"* ]] && [[ "$LATEST_VERSION" != "unknown" ]]; then
	echo -e "   ${YELLOW}⚠️  UPDATE AVAILABLE - run: npm update -g $NPM_PKG${NC}"
fi

# 3. Check runtime configs for MCP (t1665.5 — registry-driven)
echo ""
echo "3. Checking runtime configurations..."

_mcp_found_in_any=0
for _diag_entry in "${_MCP_DIAG_CONFIGS[@]}"; do
	_diag_rt="${_diag_entry%%:*}"
	CONFIG_FILE="${_diag_entry#*:}"
	_diag_name=""
	if type rt_display_name &>/dev/null; then
		_diag_name=$(rt_display_name "$_diag_rt") || _diag_name="$_diag_rt"
	else
		_diag_name="$_diag_rt"
	fi

	if grep -q "\"$MCP_NAME\"" "$CONFIG_FILE" 2>/dev/null; then
		echo -e "   ${GREEN}✓ MCP configured in ${_diag_name} config${NC}"
		# Extract and show the command using Python
		python3 -c "
import json
with open('$CONFIG_FILE') as f:
    cfg = json.load(f)
# Try both 'mcp' (opencode) and 'mcpServers' (other runtimes) root keys
mcp = cfg.get('mcp', cfg.get('mcpServers', {})).get('$MCP_NAME', {})
cmd = mcp.get('command', 'not set')
enabled = mcp.get('enabled', 'not set')
print(f'   Command: {cmd}')
print(f'   Enabled: {enabled}')
" 2>/dev/null || echo "   (Could not parse config)"
		_mcp_found_in_any=1
	fi
done

if [[ "$_mcp_found_in_any" -eq 0 ]]; then
	if [[ ${#_MCP_DIAG_CONFIGS[@]} -eq 0 ]]; then
		echo -e "   ${RED}✗ No runtime config files found${NC}"
	else
		echo -e "   ${RED}✗ MCP '$MCP_NAME' not found in any runtime config${NC}"
	fi
fi

# 4. Check for known breaking changes
echo ""
echo "4. Known issues for $MCP_NAME..."
case "$MCP_NAME" in
context7)
	echo "   - Remote MCP, no local command needed"
	echo "   - Use: \"type\": \"remote\", \"url\": \"https://mcp.context7.com/mcp\""
	;;
cloudflare-api)
	echo "   - SSE-based remote MCP (type: sse)"
	echo "   - Requires Cloudflare account and OAuth; errors if unauthenticated"
	echo "   - Use: \"type\": \"sse\", \"url\": \"https://mcp.cloudflare.com/mcp\""
	echo "   - To disable: set \"enabled\": false in your MCP config"
	;;
openapi-search)
	echo "   - SSE-based remote MCP (type: sse)"
	echo "   - Requires network access to openapi-mcp.openapisearch.com"
	echo "   - Use: \"type\": \"sse\", \"url\": \"https://openapi-mcp.openapisearch.com/mcp\""
	echo "   - To disable: set \"enabled\": false in your MCP config"
	;;
playwright)
	echo "   - Requires Microsoft's $PLAYWRIGHT_MCP_PACKAGE package (npx -y)"
	echo "   - Needs Playwright browsers installed: npx playwright install"
	echo "   - Standalone headed/headless work prefers a separate Brave process"
	echo "   - Existing-tab mode is interactive-only and requires Playwright Extension plus --extension"
	echo "   - Aidevops requires PLAYWRIGHT_MCP_EXTENSION=1; a token alone does not switch modes"
	echo "   - To verify the package: $PLAYWRIGHT_MCP_RUN --version"
	;;
*)
	echo "   No known issues documented for this MCP"
	;;
esac

# 5. Test MCP command directly
echo ""
echo "5. Testing MCP command (5 second timeout)..."

# timeout_sec (from shared-constants.sh) handles macOS + Linux portably
case "$MCP_NAME" in
*)
	echo "   Skipping direct test (unknown command pattern)"
	;;
esac

# 6. Suggested fixes
echo ""
echo -e "${BLUE}=== Suggested Fixes ===${NC}"
if [[ "$MCP_NAME" == "$PLAYWRIGHT_MCP_NAME" ]]; then
	echo "1. Verify tool: $PLAYWRIGHT_MCP_RUN --version"
elif [[ "$MCP_NAME" == "$PLAYWRITER_MCP_NAME" ]]; then
	# GH#35515: the managed entry is the supported path; setup migrates its pin.
	echo "1. Re-run setup (aidevops update) to refresh the generated, pinned MCP entry"
else
	echo "1. Update tool: npm update -g $NPM_PKG"
fi
echo "2. Check official docs for command changes"
if [[ "$MCP_NAME" == "$PLAYWRIGHT_MCP_NAME" ]]; then
	echo "3. Run: $PLAYWRIGHT_MCP_RUN --help"
elif [[ "$MCP_NAME" == "$PLAYWRITER_MCP_NAME" && "$INSTALLED_VERSION" == "unknown" ]]; then
	echo "3. Connect the Playwriter MCP on demand, then rerun this diagnostic for live relay health"
else
	echo "3. Run: $CLI_CMD --help"
fi
echo "4. Check ~/.aidevops/agents/tools/ for updated documentation"
echo "5. Verify MCP status in your runtime's config after fixes"
