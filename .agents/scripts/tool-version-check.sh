#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Tool Version Check
# Checks versions of key tools and flags outdated ones
#
# Usage:
#   tool-version-check.sh              # Check all tools
#   tool-version-check.sh --update     # Check and update outdated tools
#   tool-version-check.sh --category npm  # Check only npm tools
#   tool-version-check.sh --json       # Output as JSON
#
# Categories: npm, brew, pip, custom, all (default)

# shellcheck disable=SC1091
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
source "${SCRIPT_DIR}/shared-constants.sh"

set -euo pipefail

[[ -z "${BOLD+x}" ]] && BOLD='\033[1m'

# Parse arguments
AUTO_UPDATE=false
CATEGORY="all"
JSON_OUTPUT=false
QUIET=false
INVENTORY=false

while [[ $# -gt 0 ]]; do
	case "$1" in
	--update | -u)
		AUTO_UPDATE=true
		shift
		;;
	--category | -c)
		if [[ -z "${2:-}" ]]; then
			echo "Error: --category requires a value (npm, brew, pip, custom, all)"
			exit 1
		fi
		CATEGORY="$2"
		shift 2
		;;
	--json | -j)
		JSON_OUTPUT=true
		shift
		;;
	--quiet | -q)
		QUIET=true
		shift
		;;
	--inventory)
		INVENTORY=true
		shift
		;;
	--help | -h)
		echo "Usage: tool-version-check.sh [OPTIONS]"
		echo ""
		echo "Options:"
		echo "  --update, -u       Automatically update outdated tools"
		echo "  --category, -c     Check only specific category (npm, brew, pip, custom, all)"
		echo "  --json, -j         Output results as JSON"
		echo "  --quiet, -q        Only show outdated tools"
		echo "  --inventory        List managed tools (name, category, command, package; tab-separated)"
		echo "                     without version or network calls"
		echo "  --help, -h         Show this help"
		exit 0
		;;
	*)
		echo "Unknown option: $1"
		exit 1
		;;
	esac
done

# The OpenCode compatibility pin is enforced only by Linux headless dispatch.
# Routine interactive/global tool updates continue to track the registry.

# Detect how OpenCode was installed — build the right upgrade command.
# update_cmd is executed via `bash -c` so it must be a self-contained string.
# Homebrew ownership must be checked before the npm fallback against the exact
# opencode formula prefix; npm-managed binaries can also live under brew's root.
# Bun-installed binaries still use the direct path heuristic because they live
# under ~/.bun/bin/ and macOS lacks GNU `readlink -f` by default.
# $1 = OpenCode package version to install with bun/npm when not Homebrew-owned.
_opencode_upgrade_cmd() {
	local pkg_version="$1"
	if ! aidevops_opencode_upgrade_command "$pkg_version" "v1"; then
		return 1
	fi
	return 0
}

# GH#43393: detect retired OpenCode V1 (via config/env or the managed
# ~/.local/bin/opencode -> opencode2 shim marker) without scanning large binaries.
_opencode_is_retired_v1_shim_file() {
	local file_path="${1:-}"
	[[ -n "$file_path" && -f "$file_path" && -r "$file_path" ]] || return 1
	LC_ALL=C head -c 512 "$file_path" 2>/dev/null | LC_ALL=C grep -aF '# aidevops-opencode-v1-retired-shim' >/dev/null 2>&1
	return $?
}

_opencode_v1_is_retired_or_shimmed() {
	if declare -F aidevops_opencode_v1_is_retired >/dev/null 2>&1 && aidevops_opencode_v1_is_retired; then
		return 0
	fi
	local selected=""
	selected=$(command -v opencode 2>/dev/null || true)
	if [[ -n "$selected" ]]; then
		_opencode_is_retired_v1_shim_file "$selected"
		return $?
	fi
	_opencode_is_retired_v1_shim_file "${HOME}/.local/bin/opencode"
	return $?
}

# GH#34252: the release channel must match the package manager that owns the
# resolved binary, decided by the same probe that selects the upgrade route.
# Homebrew-owned OpenCode is compared against its installed formula (which may
# be tap-qualified, e.g. anomalyco/tap/opencode, and lag the npm registry).
_opencode_brew_formula_name() {
	local formulae="" formula=""
	formulae=$(brew list --formula --full-name 2>/dev/null || true)
	while IFS= read -r formula; do
		if [[ "$formula" == opencode || "$formula" == */opencode ]]; then
			printf '%s\n' "$formula"
			return 0
		fi
	done <<<"$formulae"
	printf '%s\n' opencode
	return 0
}

_oc_upgrade_cmd=""
_oc_npm_tool_spec=""
_oc_brew_tool_spec=""
if ! _opencode_v1_is_retired_or_shimmed; then
	_oc_upgrade_cmd=$(_opencode_upgrade_cmd "latest")
	_oc_npm_tool_spec="npm|OpenCode|opencode|--version|opencode-ai|${_oc_upgrade_cmd}"
	if [[ "$(aidevops_opencode_install_owner v1 2>/dev/null || true)" == brew ]]; then
		_oc_brew_tool_spec="brew|OpenCode|opencode|--version|$(_opencode_brew_formula_name)|${_oc_upgrade_cmd}"
		_oc_npm_tool_spec=""
	fi
fi

# GH#35942: Claude Code follows the same owner-decides-channel rule. Casks are
# checked against the cask catalogue; the native installer self-updates.
_cc_npm_tool_spec="npm|Claude Code CLI|claude|--version|@anthropic-ai/claude-code|npm install -g @anthropic-ai/claude-code@latest"
_cc_brew_tool_spec=""
_cc_self_tool_spec=""
_cc_owner=$(aidevops_claude_code_install_owner 2>/dev/null || true)
case "$_cc_owner" in
brew-cask:?*)
	_cc_brew_tool_spec="brew|Claude Code CLI|claude|--version|cask:${_cc_owner#brew-cask:}|brew upgrade --cask ${_cc_owner#brew-cask:}"
	_cc_npm_tool_spec=""
	;;
native)
	_cc_self_tool_spec="self|Claude Code CLI|claude|--version|claude-code|claude update"
	_cc_npm_tool_spec=""
	;;
esac

# Platform-aware brew package upgrade command.
# On macOS (or any system with brew), upgrade installed formulas and install
# selected formulas supplied by another package manager.
# On Debian/Ubuntu (apt), use apt-get install --only-upgrade.
# On Fedora/RHEL/CentOS (dnf/yum), use dnf upgrade.
# Fails explicitly if no supported system package manager is detected.
# $1 = brew formula name (e.g. "gh", "jq", "shellcheck")
# $2 = apt/dnf package name if different from brew name (optional; defaults to $1)
# The returned string is a self-contained bash -c payload (no expansion at definition time).
# shellcheck disable=SC2016  # Single quotes intentional: bash -c payload
_brew_upgrade_cmd() {
	local brew_pkg="$1"
	local sys_pkg="${2:-$1}"
	# Return a self-contained bash -c string that detects the package manager at runtime.
	# Uses single quotes so variables are NOT expanded now — they expand inside bash -c.
	printf '%s' 'if command -v brew >/dev/null 2>&1; then if brew list --formula '"${brew_pkg}"' >/dev/null 2>&1; then brew upgrade '"${brew_pkg}"'; else brew install '"${brew_pkg}"'; fi; elif command -v apt-get >/dev/null 2>&1; then sudo apt-get install --only-upgrade -y '"${sys_pkg}"'; elif command -v dnf >/dev/null 2>&1; then sudo dnf upgrade -y '"${sys_pkg}"'; elif command -v yum >/dev/null 2>&1; then sudo yum upgrade -y '"${sys_pkg}"'; else echo "No supported package manager found (brew/apt-get/dnf/yum)" >&2; exit 1; fi'
}

# GH#42063: Worktrunk graduated from a third-party tap to homebrew-core
# (`worktrunk`). If the legacy tap formula is installed, unlink it before
# installing or upgrading `worktrunk` so `bin/wt` links cleanly, and restore
# the legacy link if installation fails.
# shellcheck disable=SC2016  # Single quotes intentional: bash -c payload
_worktrunk_brew_upgrade_cmd() {
	printf '%s' 'if command -v brew >/dev/null 2>&1; then _wt_legacy=$(brew list --formula --full-name | awk "/\/worktrunk\/wt\$/ { if (!found) { print; found = 1 } }" || :); if [[ -n "$_wt_legacy" ]]; then brew unlink "$_wt_legacy" || :; if brew list --formula worktrunk >/dev/null 2>&1; then if brew upgrade worktrunk && brew link --overwrite worktrunk; then brew uninstall "$_wt_legacy" || :; else brew link "$_wt_legacy" || :; exit 1; fi; elif brew install worktrunk; then brew uninstall "$_wt_legacy" || :; else brew link "$_wt_legacy" || :; exit 1; fi; elif brew list --formula worktrunk >/dev/null 2>&1; then brew upgrade worktrunk; else brew install worktrunk; fi; else echo "Worktrunk automatic upgrades require Homebrew" >&2; exit 1; fi'
	return 0
}

# PEP 668-safe pip upgrade command.
# Ubuntu 24.04+, Fedora 38+, and modern Debian mark the system Python as
# "externally managed" — bare `pip install` is blocked with an error.
# Safe upgrade order: pipx (isolated venv) → uv tool (isolated venv).
# Never user-scope (--user) or system-scope pip installs.
# $1 = pip package name (e.g. "analytics-mcp")
# shellcheck disable=SC2016  # Single quotes intentional: bash -c payload
_pip_upgrade_cmd() {
	local pkg="$1"
	printf '%s' 'if command -v pipx >/dev/null 2>&1 && pipx list --short 2>/dev/null | grep -i '"^${pkg}"' >/dev/null; then pipx upgrade '"${pkg}"'; elif command -v uv >/dev/null 2>&1; then uv tool install --upgrade '"${pkg}"'; else echo "Neither pipx nor uv found. Install uv: curl -LsSf https://astral.sh/uv/install.sh | sh" >&2; exit 1; fi'
}

# GH#35515: the reviewed Playwriter pin has one source of truth, the MCP
# generator policy. Prints the approved version, or "unknown" (fail closed:
# classification then reports unknown instead of queueing an unreviewed pin).
_playwriter_approved_version() {
	local policy_file="${SCRIPT_DIR}/lib/mcp_config.py"
	local version=""
	if [[ -f "$policy_file" ]]; then
		# sed quits at the first match itself; no early-exit pipe reader under pipefail.
		version=$(sed -nE "/^PLAYWRITER_MCP_PACKAGE = 'playwriter@[0-9]+\.[0-9]+\.[0-9]+'$/{s/^PLAYWRITER_MCP_PACKAGE = 'playwriter@([0-9]+\.[0-9]+\.[0-9]+)'$/\1/p;q;}" "$policy_file")
	fi
	printf '%s\n' "${version:-unknown}"
	return 0
}

# GH#35515: report the aidevops-generated package-runner Playwriter entry
# (npx/bun x playwriter@X.Y.Z, usually disabled for on-demand activation).
# Reads configuration only — never launches the runner or a relay — and
# prints the configured package version. Returns 1 when no generated entry
# exists. Custom commands are not recognised here and keep PATH semantics.
_playwriter_managed_mcp_version() {
	local config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
	python3 - "${SCRIPT_DIR}/lib" \
		"${config_home}/opencode/opencode.json" \
		"$HOME/.claude.json" \
		"${config_home}/Claude/Claude.json" \
		"$HOME/Library/Application Support/Claude/claude_desktop_config.json" <<'PYEOF' 2>/dev/null
import json
import re
import sys

sys.path.insert(0, sys.argv[1])
from mcp_config import _is_generated_playwriter_command

for path in sys.argv[2:]:
    try:
        with open(path) as stream:
            config = json.load(stream)
        servers = config.get('mcp') or config.get('mcpServers') or {}
        command = servers.get('playwriter', {}).get('command')
        if not isinstance(command, list) or not command or not isinstance(command[-1], str):
            continue
        match = re.fullmatch(r'playwriter@([0-9]+\.[0-9]+\.[0-9]+)', command[-1])
        if match and _is_generated_playwriter_command(command, (command[-1],)):
            print(match.group(1))
            sys.exit(0)
    except (OSError, ValueError, AttributeError):
        continue
sys.exit(1)
PYEOF
	return $?
}

PLAYWRITER_APPROVED_VERSION=$(_playwriter_approved_version)

# Tool definitions
# Format: category|display_name|cli_command|version_flag|package_name|update_command

NPM_TOOLS=(
	"npm|Codex CLI|codex|--version|@openai/codex|npm install -g @openai/codex@latest"
	"npm|LocalWP MCP|mcp-local-wp|--version|@verygoodplugins/mcp-local-wp|npm install -g @verygoodplugins/mcp-local-wp@latest"
	"npm|Chrome DevTools MCP|chrome-devtools-mcp|--version|chrome-devtools-mcp|npm install -g chrome-devtools-mcp@latest"
	"npm|GSC MCP|mcp-server-gsc|--version|mcp-server-gsc|npm install -g mcp-server-gsc@latest"
	"npm|Playwriter MCP|playwriter|--version|playwriter|npm install -g playwriter@${PLAYWRITER_APPROVED_VERSION}"
	"npm|macOS Automator MCP|macos-automator-mcp|--version|@steipete/macos-automator-mcp|npm install -g @steipete/macos-automator-mcp@latest"
	"npm|Claude Code MCP|claude-code-mcp|--version|@steipete/claude-code-mcp|npm install -g @steipete/claude-code-mcp@latest"
	"npm|Google Workspace CLI|gws|--version|@googleworkspace/cli|npm install -g @googleworkspace/cli@latest"
	"npm|Cloudflare cf CLI|cf|--version|cf|npm install -g cf@latest"
	"npm|Cloudron CLI|cloudron|--version|cloudron|npm install -g cloudron@latest"
)

BREW_TOOLS=(
	"brew|GitHub CLI|gh|--version|gh|$(_brew_upgrade_cmd gh)"
	"brew|GitLab CLI|glab|--version|glab|$(_brew_upgrade_cmd glab)"
	"brew|Worktrunk|wt|--version|worktrunk|$(_worktrunk_brew_upgrade_cmd)"
	"brew|jq|jq|--version|jq|$(_brew_upgrade_cmd jq)"
	"brew|ripgrep|rg|--version|ripgrep|$(_brew_upgrade_cmd ripgrep)"
	"brew|ShellCheck|shellcheck|--version|shellcheck|$(_brew_upgrade_cmd shellcheck)"
)

# OpenCode, then Claude Code, lead whichever category owns them.
if [[ -n "$_cc_npm_tool_spec" ]]; then
	NPM_TOOLS=("$_cc_npm_tool_spec" "${NPM_TOOLS[@]}")
fi
if [[ -n "$_cc_brew_tool_spec" ]]; then
	BREW_TOOLS=("$_cc_brew_tool_spec" "${BREW_TOOLS[@]}")
fi
if [[ -n "$_oc_npm_tool_spec" ]]; then
	NPM_TOOLS=("$_oc_npm_tool_spec" "${NPM_TOOLS[@]}")
fi
if [[ -n "$_oc_brew_tool_spec" ]]; then
	BREW_TOOLS=("$_oc_brew_tool_spec" "${BREW_TOOLS[@]}")
fi

PIP_TOOLS=(
	"pip|Analytics MCP|analytics-mcp|--version|analytics-mcp|pipx upgrade analytics-mcp"
	"pip|Outscraper MCP|outscraper-mcp-server|--version|outscraper-mcp-server|uv tool upgrade outscraper-mcp-server"
)
# Library dependencies (e.g. crawl4ai) are intentionally excluded from
# PIP_TOOLS. They are project-level dependencies managed inside project venvs via
# pyproject.toml / requirements.txt — not global CLI tools. Auto-updating them
# here installs redundant global copies that diverge from pinned project versions.
# See: https://github.com/marcusquinn/aidevops/issues/6763

_tool_package_supported_on_platform() {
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

# Tools installed via curl/custom installers (not in brew/npm/pip registries)
# Latest version cannot be checked via registry — use "self" category
# which skips latest-version lookup and just reports installed version
CUSTOM_TOOLS=(
	"self|Cursor CLI|agent|--version|cursor-agent|agent update"
	"self|Droid CLI|droid|--version|droid|curl -fsSL https://app.factory.ai/cli | sh"
)
if [[ -n "$_cc_self_tool_spec" ]]; then
	CUSTOM_TOOLS=("$_cc_self_tool_spec" "${CUSTOM_TOOLS[@]}")
fi

# Counters
OUTDATED_COUNT=0
INSTALLED_COUNT=0
EXTERNALLY_MANAGED_COUNT=0
HELD_MAJOR_COUNT=0
NOT_INSTALLED_COUNT=0
TIMEOUT_COUNT=0
UNKNOWN_COUNT=0
SUDO_SKIP_COUNT=0
UPDATE_FAILURE_COUNT=0
UPDATE_NOOP_COUNT=0
declare -a OUTDATED_PACKAGES=()
declare -a OUTDATED_TOOL_SPECS=()
declare -a JSON_RESULTS=()

# Bounded concurrency for per-category version/registry prefetch (GH#42063).
readonly _TOOL_CHECK_MAX_JOBS=8
_PREFETCHED_INSTALLED_SET=0
_PREFETCHED_INSTALLED=""
_PREFETCHED_LATEST_SET=0
_PREFETCHED_LATEST=""
_PW_PREFETCHED_UPSTREAM=""

# Timeout for local --version calls (seconds).
# A well-behaved --version should return in <1s. 10s is generous enough for
# slow interpreters (Python, Ruby) while still catching hung MCP servers.
readonly VERSION_TIMEOUT=10

# Get installed version from pipx isolated environments.
# pipx installs each package in its own venv — pip show cannot see them.
get_pipx_installed_version() {
	local pkg="$1"
	local version=""
	if command -v pipx &>/dev/null; then
		version=$(pipx list --short 2>/dev/null | grep -i "^${pkg}" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1)
	fi
	if [[ -n "$version" ]]; then
		echo "$version"
		return 0
	fi
	echo "not installed"
	return 0
}

# Get installed version from uv tool isolated environments.
# uv tool installs each package in its own managed venv — pip show cannot see them.
get_uv_installed_version() {
	local pkg="$1"
	local version=""
	if command -v uv &>/dev/null; then
		version=$(uv tool list 2>/dev/null | grep -i "^${pkg}" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1)
	fi
	if [[ -n "$version" ]]; then
		echo "$version"
		return 0
	fi
	echo "not installed"
	return 0
}

# Get installed version for Python packages across all install methods.
# Tries pip show first (standard pip installs), then pipx (isolated tools like
# analytics-mcp), then uv tool (isolated tools like outscraper-mcp-server).
# pip-only libraries (e.g. crawl4ai) have no CLI binary so command -v
# always fails — this function handles all three installation methods.
get_python_installed_version() {
	local pkg="$1"
	local version

	# 1. Try pip show (standard pip installs and library packages)
	version=$(pip show "$pkg" 2>/dev/null | grep -i '^Version:' | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1)
	if [[ -n "$version" ]]; then
		echo "$version"
		return 0
	fi

	# 2. Try pipx (packages installed in isolated pipx environments)
	version=$(get_pipx_installed_version "$pkg")
	if [[ "$version" != "not installed" ]]; then
		echo "$version"
		return 0
	fi

	# 3. Try uv tool (packages installed via uv tool install)
	version=$(get_uv_installed_version "$pkg")
	if [[ "$version" != "not installed" ]]; then
		echo "$version"
		return 0
	fi

	echo "not installed"
	return 0
}

# npm versions are semver, so a hyphen suffix is a prerelease. Other package
# channels (apt revisions such as 1.7.1-1) must keep using the plain pattern.
readonly _NPM_SEMVER_PATTERN='[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?'

# Get installed version from npm global package.json
# Fallback for tools where --version starts a server instead of printing a version
get_npm_pkg_version() {
	local pkg="$1"
	local npm_root
	npm_root="$(npm root -g 2>/dev/null)" || return 1
	[[ -n "$npm_root" ]] || return 1
	local pkg_json="${npm_root}/${pkg}/package.json"
	if [[ -f "$pkg_json" ]]; then
		# Keep semver prereleases (1.0.0-beta.5) so they compare against the
		# npm registry version instead of a truncated 1.0.0.
		grep -oE '"version"[[:space:]]*:[[:space:]]*"[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?"' "$pkg_json" |
			grep -oE "$_NPM_SEMVER_PATTERN" | head -1
		return 0
	fi
	return 1
}

# Read-only checks never recommend deleting a binary still used by a config.
_warn_bun_global_duplicate() {
	local pkg="$1"
	local bun_dir="${HOME:-}/.bun/install/global/node_modules/${pkg}"
	[[ -n "${HOME:-}" && -d "$bun_dir" ]] || return 0
	local npm_root
	npm_root="$(npm root -g 2>/dev/null)" || return 0
	[[ -f "${npm_root}/${pkg}/package.json" ]] || return 0
	printf '  ⚠ %s has a Bun copy; update mode repairs managed references before consolidating (AIDEVOPS_KEEP_BUN_DUPLICATES=1 opts out).\n' "$pkg" >&2
	return 0
}

# Only called for a matching npm row, never for arbitrary Bun globals. Keep
# reporting/JSON read-only. All config repairs must succeed before removal.
_consolidate_bun_global_duplicate() {
	local pkg="$1"
	local bin="$2"
	local spec category name row_bin flag row_pkg rest managed=false
	for spec in "${NPM_TOOLS[@]}"; do
		IFS='|' read -r category name row_bin flag row_pkg rest <<<"$spec"
		[[ "$row_pkg" == "$pkg" && "$row_bin" == "$bin" ]] && managed=true
	done
	[[ "$managed" == true && "${AIDEVOPS_KEEP_BUN_DUPLICATES:-0}" != 1 ]] || return 0
	[[ -d "$HOME/.bun/install/global/node_modules/$pkg" ]] || return 0
	local prefix="" root=""
	prefix=$(npm prefix -g 2>/dev/null) || prefix=""
	root=$(npm root -g 2>/dev/null) || root=""
	if [[ "$prefix" != /* || -z "$root" || ! -f "$root/$pkg/package.json" || ! -x "$prefix/bin/$bin" ]] ||
		[[ "$prefix/bin/$bin" -ef "$HOME/.bun/bin/$bin" ]] ||
		! command -v bun &>/dev/null || ! command -v python3 &>/dev/null; then
		printf '  ⚠ Keeping Bun %s: independent executable npm copy or repair tooling unavailable (%s/bin/%s).\n' "$pkg" "$prefix" "$bin" >&2
		return 0
	fi
	# Include every application handled by cleanup_deprecated_mcps, both OpenCode
	# config forms, and explicitly relocated user configs. Never edit project configs.
	if ! python3 - "$HOME/.bun/bin/$bin" "$prefix/bin/$bin" "$HOME/.bun/install/global/node_modules/$pkg/package.json" <<'PY'
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile

old, new, metadata = sys.argv[1:]
home = Path.home()
roots = [Path(os.environ.get('XDG_CONFIG_HOME', home / '.config')) / 'opencode',
         home / '.config/opencode', home / '.opencode',
         home / 'Library/Application Support/opencode']
paths = [root / name for root in roots for name in ('opencode.json', 'opencode.jsonc')]
opt = os.environ.get('AIDEVOPS_OPENCODE_USER_CONFIG')
if opt:
    p = Path(opt)
    paths.extend([p / 'opencode.json', p / 'opencode.jsonc'] if p.is_dir() else [p])
paths.extend(home / p for p in ('.claude.json', '.cursor/mcp.json',
    '.codeium/windsurf/mcp_config.json', '.gemini/settings.json', '.kilo/mcp.json',
    '.kiro/settings/mcp.json', '.amp/settings.json', '.continue/config.json',
    '.codex/config.toml', '.aider.conf.yml'))
paths.extend([Path(os.environ.get('XDG_CONFIG_HOME', home / '.config')) / 'Claude/Claude.json',
              home / 'Library/Application Support/Claude/claude_desktop_config.json'])
try:
    package = json.loads(Path(metadata).read_text())
    bins = package.get('bin', {})
    if isinstance(bins, str):
        bins = {package.get('name', '').rsplit('/', 1)[-1]: bins}
    if not isinstance(bins, dict) or set(bins) != {Path(old).name}:
        raise ValueError(f'unverified additional package binaries in {metadata}')
    if Path(new).resolve().is_relative_to(home / '.bun'):
        raise ValueError(f'npm binary still depends on Bun: {new}')
    for path in dict.fromkeys(paths):
        if not path.exists() and not path.is_symlink():
            continue
        text = path.read_text()
        # Replace only complete quoted paths, preserving JSONC/TOML/YAML
        # comments and formatting. Escaped JSON paths are supported as well.
        repaired = text
        for before, after in ((old, new), (json.dumps(old)[1:-1], json.dumps(new)[1:-1]),
                              (old.replace('/', '\\/'), new.replace('/', '\\/'))):
            repaired = re.sub(r'([\"\x27])' + re.escape(before) + r'\1',
                              lambda m: m[1] + after + m[1], repaired)
        if repaired != text:
            # Atomic replacement, preserving permissions and symlink targets.
            target = path.resolve(strict=True)
            mode = stat.S_IMODE(target.stat().st_mode)
            temporary = None
            try:
                with tempfile.NamedTemporaryFile(mode='w', dir=target.parent, delete=False) as out:
                    temporary = out.name
                    os.chmod(temporary, mode)
                    out.write(repaired)
                os.replace(temporary, target)
            finally:
                if temporary and os.path.exists(temporary):
                    os.unlink(temporary)
        verified = path.read_text()
        if any(value in verified for value in (old, json.dumps(old)[1:-1], old.replace('/', '\\/'))):
            raise ValueError(f'remaining reference in {path}')
except (OSError, UnicodeError, ValueError) as exc:
    print(f'  Keeping Bun copy: config repair/verification failed: {exc}', file=sys.stderr)
    sys.exit(1)
PY
	then
		return 0
	fi
	# Bind deletion to the inspected scope, overriding relocated Bun globals and
	# bunfig settings. Removing a duplicate must not run package lifecycle scripts.
	if BUN_INSTALL_GLOBAL_DIR="$HOME/.bun/install/global" BUN_INSTALL_BIN="$HOME/.bun/bin" \
		bun remove -g --ignore-scripts "$pkg" >&2; then
		printf '  Removed duplicate Bun package %s after repairing and verifying managed references.\n' "$pkg" >&2
	else
		printf '  ⚠ Bun removal failed for %s; managed references now use npm.\n' "$pkg" >&2
	fi
	return 0
}

# Get installed version
get_installed_version() {
	local cmd="$1"
	local ver_flag="$2"
	local pkg="${3:-}"

	if command -v "$cmd" &>/dev/null; then
		local version
		# Timeout version checks — some tools (MCP servers) start a blocking
		# server process when given --version instead of printing a version.
		# Without a timeout, the subshell hangs forever.
		# NOTE: Do NOT pipe timeout_sec to head/grep — on macOS the background
		# process fallback may not close the pipe write end on kill, causing
		# head to block forever. Use a temp file instead.
		local _ver_log="" _ver_err=""
		if ! _ver_log=$(mktemp "${TMPDIR:-/tmp}/tool-ver.XXXXXX") ||
			! _ver_err=$(mktemp "${TMPDIR:-/tmp}/tool-ver-err.XXXXXX"); then
			rm -f "$_ver_log"
			echo "unknown"
			return 0
		fi
		local _ver_rc=0
		# shellcheck disable=SC2086
		timeout_sec "$VERSION_TIMEOUT" "$cmd" $ver_flag >"$_ver_log" 2>"$_ver_err" || _ver_rc=$?

		if [[ "$_ver_rc" -eq 124 ]]; then
			# timeout_sec killed the process — command hung (MCP server started)
			rm -f "$_ver_log" "$_ver_err"
			# Fallback: read version from npm package.json
			if [[ -n "$pkg" ]]; then
				version=$(get_npm_pkg_version "$pkg")
				if [[ -n "$version" ]]; then
					echo "$version"
					return 0
				fi
			fi
			echo "timeout"
			return 0
		fi

		local ver_output ver_rest
		ver_output=$(head -1 "$_ver_log")
		# GH#38587: some tools (ShellCheck: "version: 0.11.0") print the
		# version after a banner line; consulted only when line 1 has none.
		ver_rest=$(tail -n +2 "$_ver_log")
		# GH#42063: some tools (e.g. wt --version) print their version to stderr on exit 0.
		if [[ "$_ver_rc" -eq 0 && -s "$_ver_err" ]]; then
			ver_rest="${ver_rest:+${ver_rest}$'\n'}$(cat "$_ver_err")"
		fi
		rm -f "$_ver_log" "$_ver_err"
		if [[ -n "$pkg" ]]; then
			version=$(echo "$ver_output" | grep -oE "$_NPM_SEMVER_PATTERN" | head -1)
		else
			version=$(echo "$ver_output" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
		fi
		if [[ -z "$version" ]]; then
			version=$(echo "$ver_output" | grep -oE '[0-9]+\.[0-9]+' | head -1)
		fi

		# If --version produced no parseable version, try npm package.json fallback
		if [[ -z "$version" ]] && [[ -n "$pkg" ]]; then
			local pkg_version
			pkg_version=$(get_npm_pkg_version "$pkg")
			if [[ -n "$pkg_version" ]]; then
				echo "$pkg_version"
				return 0
			fi
		fi

		if [[ -z "$version" && -n "$ver_rest" ]]; then
			# Here-string + first-line expansion: no early-exit reader under pipefail.
			local rest_matches
			rest_matches=$(grep -oE '[0-9]+\.[0-9]+\.[0-9]+' <<<"$ver_rest") ||
				rest_matches=$(grep -oE '[0-9]+\.[0-9]+' <<<"$ver_rest") || rest_matches=""
			version="${rest_matches%%$'\n'*}"
		fi

		echo "${version:-unknown}"
	else
		echo "not installed"
	fi
	return 0
}

# timeout_sec() is now provided by shared-constants.sh (sourced above).
# Moved there in t1504 so all scripts get portable timeout support.

# Timeout for external package manager queries (seconds)
readonly PKG_QUERY_TIMEOUT=30

get_public_release_tag() {
	local repo="$1"
	local tag=""
	tag=$(timeout_sec "$PKG_QUERY_TIMEOUT" curl -fsSL "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null |
		grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"v?[^"]+"' |
		head -1 |
		sed -E 's/.*"v?([^"]+)"/\1/' || true)
	echo "$tag"
	return 0
}

# Get latest npm version
get_npm_latest() {
	local pkg="$1"
	# Use timeout to prevent hanging on npm view
	timeout_sec "$PKG_QUERY_TIMEOUT" npm view "$pkg" version 2>/dev/null || echo "unknown"
	return 0
}

# Get latest brew version.
# When brew is available, use `brew info` (works on macOS and Linux with brew).
# When brew is absent (common on Linux), fall back to the GitHub Releases API
# for tools with known repos. This keeps version detection cross-platform even
# when the update path uses apt/dnf instead of brew.
get_brew_latest() {
	local pkg="$1"
	local brew_bin=""
	brew_bin=$(command -v brew 2>/dev/null || true)
	if [[ -n "$brew_bin" && -x "$brew_bin" && "$pkg" == cask:?* ]]; then
		# GH#35942: casks (cask:<name>) publish .casks[0].version, not formulae.
		local cask_version=""
		cask_version=$(timeout_sec "$PKG_QUERY_TIMEOUT" "$brew_bin" info --cask --json=v2 "${pkg#cask:}" 2>/dev/null |
			jq -r '.casks[0].version // empty' 2>/dev/null) || cask_version=""
		printf '%s\n' "${cask_version:-unknown}"
	elif [[ -n "$brew_bin" && -x "$brew_bin" ]]; then
		local stable=""
		stable=$(timeout_sec "$PKG_QUERY_TIMEOUT" "$brew_bin" info --json=v2 "$pkg" 2>/dev/null |
			jq -r '.formulae[0].versions.stable // empty' 2>/dev/null) || stable=""
		printf '%s\n' "${stable:-unknown}"
	else
		# No brew — fall back to GitHub Releases API for known tools.
		# Tap-qualified formulas never reach here without brew (see
		# _tool_latest_version): no system package manager can update them.
		case "$pkg" in
		gh) get_public_release_tag "cli/cli" ;;
		glab) get_public_release_tag "gitlab-org/cli" ;;
		jq) get_public_release_tag "jqlang/jq" ;;
		ripgrep) get_public_release_tag "BurntSushi/ripgrep" ;;
		shellcheck) get_public_release_tag "koalaman/shellcheck" ;;
		*) echo "unknown" ;;
		esac
	fi
	return 0
}

# Apt is the selected upgrade channel when Homebrew is absent. An upstream
# release does not imply that the configured apt repository can install it.
get_apt_candidate() {
	local pkg="$1"
	local policy installed candidate
	policy=$(timeout_sec "$PKG_QUERY_TIMEOUT" apt-cache policy "$pkg" 2>/dev/null) || { printf '%s\n' unknown; return 0; }
	installed=$(printf '%s\n' "$policy" | awk '$1 == "Installed:" {print $2; exit}')
	candidate=$(printf '%s\n' "$policy" | awk '$1 == "Candidate:" {print $2; exit}')
	if [[ -z "$candidate" || "$candidate" == "(none)" ]]; then
		printf '%s\n' unknown
	elif [[ "$installed" == "$candidate" ]]; then
		printf '%s\n' channel_current
	else
		printf '%s\n' "$candidate"
	fi
	return 0
}

_tool_normalize_version() {
	local version="$1"
	# Accept v1.2.3, jq-1.8.2, and Debian epoch/revision suffixes, but
	# never turn an empty or failed probe into an actionable update.
	if [[ "$version" =~ (^|[^0-9])([0-9]+\.[0-9]+(\.[0-9]+)?)($|[^0-9]) ]]; then
		printf '%s\n' "${BASH_REMATCH[2]}"
	else
		printf '%s\n' unknown
	fi
	return 0
}

# Return the sudo command selected on this host, if the update needs one.
# Platform-dispatch commands contain dormant sudo fallbacks even on Homebrew
# hosts, so scanning the whole command would incorrectly skip safe brew updates.
_tool_selected_sudo_command() {
	local update_cmd="$1"
	local manager=""
	if [[ "$update_cmd" == if\ command\ -v\ brew* ]]; then
		command -v brew >/dev/null 2>&1 && return 1
		if command -v apt-get >/dev/null 2>&1; then
			manager="apt-get"
		elif command -v dnf >/dev/null 2>&1; then
			manager="dnf"
		elif command -v yum >/dev/null 2>&1; then
			manager="yum"
		else
			return 1
		fi
		grep -oE "sudo ${manager}[^;]+" <<<"$update_cmd" | head -1
		return $?
	fi
	grep -oE 'sudo [^;]+' <<<"$update_cmd" | head -1
	return $?
}

# Get latest pip version
get_pip_latest() {
	local pkg="$1"
	timeout_sec "$PKG_QUERY_TIMEOUT" pip index versions "$pkg" 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || echo "unknown"
	return 0
}

# Compare versions (returns 0 if v1 < v2)
version_lt() {
	local v1="$1"
	local v2="$2"

	if [[ "$v1" == "$v2" ]]; then
		return 1
	fi

	# Semver: a release ranks above its own prereleases (1.0.0-beta.5 < 1.0.0),
	# which sort -V orders the other way round.
	local base1="${v1%%-*}" base2="${v2%%-*}"
	if [[ "$base1" == "$base2" ]]; then
		if [[ "$v1" == *-* && "$v2" != *-* ]]; then
			return 0
		fi
		if [[ "$v1" != *-* && "$v2" == *-* ]]; then
			return 1
		fi
	fi

	# Use sort -V for version comparison
	local lowest
	lowest=$(printf '%s\n%s' "$v1" "$v2" | sort -V | head -1)
	[[ "$lowest" == "$v1" ]]
}

# Return 0 when the `cf` on PATH is the Cloud Foundry CLI ("cf version 8.x"),
# not Cloudflare's npm `cf` package. Uses a temp file rather than a pipe for
# the same macOS timeout reason documented in get_installed_version.
_cf_binary_is_cloud_foundry() {
	command -v cf &>/dev/null || return 1
	local ver_log="" first_line=""
	ver_log=$(mktemp "${TMPDIR:-/tmp}/tool-ver.XXXXXX") || return 1
	timeout_sec "$VERSION_TIMEOUT" cf --version >"$ver_log" 2>/dev/null || true
	first_line=$(head -1 "$ver_log")
	rm -f "$ver_log"
	[[ "$first_line" == "cf version "* ]] && return 0
	return 1
}

# Detect the installed version for a tool specification.
_tool_installed_version() {
	local category="$1"
	local cmd="$2"
	local ver_flag="$3"
	local pkg="$4"

	case "$category" in
	pip)
		get_python_installed_version "$pkg"
		;;
	npm)
		# The Cloud Foundry CLI also installs a `cf` binary ("cf version 8.x");
		# never report it as the Cloudflare npm package or offer to replace it.
		if [[ "$pkg" == cf ]] && _cf_binary_is_cloud_foundry; then
			echo "not installed"
			return 0
		fi
		# Read the npm copy that `npm install -g` updates, not whichever binary
		# is first on PATH (a stale Bun-global copy can shadow it).
		# GH#38605: OpenCode is the exception. Users run it through the managed
		# launcher, its upgrade channel follows the selected binary
		# (_opencode_upgrade_cmd), and a current npm copy behind a stale launcher
		# must stay visible so the GH#35461 launcher repair runs.
		if [[ "$pkg" == opencode-ai ]]; then
			get_installed_version "$cmd" "$ver_flag" "$pkg"
			return 0
		fi
		local npm_version=""
		_warn_bun_global_duplicate "$pkg"
		npm_version=$(get_npm_pkg_version "$pkg" 2>/dev/null || true)
		if [[ -n "$npm_version" ]]; then
			echo "$npm_version"
			return 0
		fi
		get_installed_version "$cmd" "$ver_flag" "$pkg"
		;;
	*)
		get_installed_version "$cmd" "$ver_flag"
		;;
	esac
	return 0
}

# Detect the latest available version for a tool category.
_tool_latest_version() {
	local category="$1"
	local pkg="$2"
	local installed="$3"

	case "$category" in
	npm)
		# Playwriter updates target the reviewed pin, not the registry head.
		if [[ "$pkg" == playwriter ]]; then _playwriter_approved_version; else get_npm_latest "$pkg"; fi ;;
	brew)
		if ! command -v brew >/dev/null 2>&1 && [[ "$pkg" == */* || "$pkg" == cask:* ]]; then
			# Tap-qualified formulas (owner/tap/formula) exist only in Homebrew.
			# apt/dnf/yum cannot upgrade them, and a same-named distro package
			# can be an unrelated tool (e.g. apt "bd" is not Beads), so report
			# unknown rather than queue an update that cannot succeed.
			printf '%s\n' unknown
		elif ! command -v brew >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
			get_apt_candidate "$pkg"
		else
			get_brew_latest "$pkg"
		fi ;;
	pip) get_pip_latest "$pkg" ;;
	self) printf '%s\n' "$installed" ;; # Self-updating tools — no registry to check
	*) printf '%s\n' "unknown" ;;
	esac
	return 0
}

# Classify a detected tool and update aggregate counters.
_classify_tool_status() {
	local cmd="$1"
	local installed="$2"
	local latest_val="$3"
	local update_cmd="$4"
	local status_ref="$5"
	local icon_ref="$6"
	local color_ref="$7"
	local latest_ref="$8"

	local class_status="up_to_date"
	local class_icon="✓"
	local class_color="$GREEN"
	local effective_latest="$latest_val"
	local approved_version="$latest_val"
	local enforce_exact_version=false

	if [[ "$cmd" == "gh" && "$installed" != "not installed" ]] && ! aidevops_gh_slurp_supported; then
		class_status="minimum_required"
		class_icon="!"
		class_color="$RED"
		effective_latest=">=${AIDEVOPS_GH_MIN_SLURP_VERSION}"
		((++OUTDATED_COUNT))
		# An unmet CLI prerequisite is real, but apt cannot fix it when the
		# configured channel has no newer candidate.
		[[ "$approved_version" != "$installed" && "$approved_version" != unknown ]] && OUTDATED_PACKAGES+=("$update_cmd")
	elif [[ "$installed" == "not installed" ]]; then
		class_status="not_installed"
		class_icon="○"
		class_color="$YELLOW"
		((++NOT_INSTALLED_COUNT))
	elif [[ "$installed" == "timeout" ]]; then
		class_status="timeout"
		class_icon="⏱"
		class_color="$RED"
		((++TIMEOUT_COUNT))
	elif [[ "$installed" == "unknown" || -z "$approved_version" || "$approved_version" == "unknown" ]]; then
		class_status="unknown"
		class_icon="?"
		class_color="$YELLOW"
		((++UNKNOWN_COUNT))
	elif [[ "$installed" != "$approved_version" ]] &&
		{ [[ "$enforce_exact_version" == "true" ]] || version_lt "$installed" "$approved_version"; }; then
		class_status="outdated"
		class_icon="⬆"
		class_color="$RED"
		effective_latest="$approved_version"
		((++OUTDATED_COUNT))
		OUTDATED_PACKAGES+=("$update_cmd")
	else
		((++INSTALLED_COUNT))
	fi

	printf -v "$status_ref" '%s' "$class_status"
	printf -v "$icon_ref" '%s' "$class_icon"
	printf -v "$color_ref" '%s' "$class_color"
	printf -v "$latest_ref" '%s' "$effective_latest"
	return 0
}

# Append a JSON result for a checked tool.
_append_tool_json_result() {
	local category="$1"
	local name="$2"
	local installed="$3"
	local latest="$4"
	local status="$5"
	local update_cmd="$6"
	# Optional pre-built, internally generated JSON members (no user input).
	local extra_members="${7:-}"

	local json_name="${name//\\/\\\\}"
	json_name="${json_name//\"/\\\"}"
	local json_update="${update_cmd//\\/\\\\}"
	json_update="${json_update//\"/\\\"}"
	JSON_RESULTS+=("{\"name\": \"$json_name\", \"category\": \"$category\", \"installed\": \"$installed\", \"latest\": \"$latest\", \"status\": \"$status\", \"update_cmd\": \"$json_update\"${extra_members}}")
	return 0
}

# GH#35515: Playwriter's "latest" is the reviewed pin. Expose the registry
# head separately so the pin is never presented as the newest upstream.
# Sets _PW_EXTRA_JSON and prints an indented console note (unless quiet/json).
# Args: approved_version
_playwriter_version_policy_note() {
	local approved="$1"
	local upstream=""
	if [[ -n "${_PW_PREFETCHED_UPSTREAM:-}" ]]; then
		upstream="$_PW_PREFETCHED_UPSTREAM"
	else
		upstream=$(get_npm_latest playwriter 2>/dev/null || true)
	fi
	[[ "$upstream" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] || upstream="unknown"
	_PW_EXTRA_JSON=", \"version_policy\": \"approved_pin\", \"approved\": \"${approved}\", \"upstream_latest\": \"${upstream}\""
	if [[ "$JSON_OUTPUT" != "true" && "$QUIET" != "true" ]]; then
		echo "   Approved pin: ${approved} (registry latest: ${upstream}; adoption requires review)"
	fi
	return 0
}

# GH#35515: a generated package-runner Playwriter entry is the supported
# install path; a missing global CLI does not mean the MCP is absent.
# Config presence is not live health, so point to the live diagnostic.
# Args: name, category, configured_version, approved_version
_report_managed_playwriter() {
	local name="$1"
	local category="$2"
	local configured="$3"
	local approved="$4"
	local status="managed_mcp" icon="✓" color="$GREEN"
	if [[ "$configured" == "$approved" ]]; then
		((++INSTALLED_COUNT))
	else
		status="managed_mcp_mismatch"
		icon="!"
		color="$YELLOW"
		((++UNKNOWN_COUNT))
	fi
	if [[ "$JSON_OUTPUT" == "true" ]]; then
		_playwriter_version_policy_note "$approved"
		_append_tool_json_result "$category" "$name" "$configured" "$approved" "$status" "" \
			", \"install\": \"managed_package_runner\", \"global_cli\": \"absent\", \"live_health\": \"not_checked\"${_PW_EXTRA_JSON}"
		return 0
	fi
	if [[ "$QUIET" == "true" && "$status" == managed_mcp ]]; then
		return 0
	fi
	echo -e "${color}${icon}  $name: $configured (aidevops-managed on-demand MCP; no global CLI needed)${NC}"
	if [[ "$status" == managed_mcp_mismatch ]]; then
		echo "   Generated entry pins $configured; approved is $approved. Re-run setup (aidevops update) to migrate it."
	fi
	if [[ "$QUIET" != "true" ]]; then
		_playwriter_version_policy_note "$approved"
		echo "   Live health is not checked here: mcp-diagnose.sh playwriter"
	fi
	return 0
}

# Print console output for a checked tool.
_print_tool_status() {
	local name="$1"
	local installed="$2"
	local latest="$3"
	local status="$4"
	local icon="$5"
	local color="$6"

	if [[ "$QUIET" == "true" && "$status" != "outdated" && "$status" != "timeout" && "$status" != "externally_managed" && "$status" != "held_major" ]]; then
		return 0
	fi

	case "$status" in
	externally_managed)
		echo -e "${color}${icon}  $name: $installed (Nix-managed; automatic update skipped)${NC}"
		echo "   Update through the Nix configuration or profile that owns this tool (NixOS, Home Manager, or nix profile)."
		;;
	held_major)
		echo -e "${color}${icon}  $name: $installed (held: Homebrew now ships OpenCode 2 (preview in aidevops); formula latest $latest)${NC}"
		echo "   Move to the stable npm channel: ${AIDEVOPS_OPENCODE_BREW_MIGRATION_CMD}"
		;;
	not_installed)
		echo -e "${color}${icon}  $name: not installed${NC}"
		if [[ "$QUIET" != "true" ]]; then
			echo "   Latest: $latest"
		fi
		;;
	outdated)
		echo -e "${color}${icon}  $name: $installed → $latest (UPDATE AVAILABLE)${NC}"
		;;
	timeout)
		echo -e "${color}${icon}  $name: --version hung (killed after ${VERSION_TIMEOUT}s)${NC}"
		;;
	unknown)
		echo -e "${color}${icon}  $name: $installed (could not check latest)${NC}"
		;;
	channel_current)
		echo -e "${color}${icon}  $name: $installed (no newer candidate in selected channel)${NC}"
		;;
	metadata_mismatch)
		echo -e "${color}${icon}  $name: CLI $installed; installed package $latest (version mismatch, not reinstalling)${NC}"
		;;
	minimum_required)
		echo -e "${color}${icon}  $name: $installed (requires >= ${AIDEVOPS_GH_MIN_SLURP_VERSION} for gh api --paginate --slurp)${NC}"
		;;
	up_to_date)
		echo -e "${color}${icon}  $name: $installed${NC}"
		;;
	*)
		echo -e "${color}${icon}  $name: $installed (status: $status)${NC}"
		;;
	esac
	return 0
}

# Nix also runs on non-NixOS hosts: detect binary ownership, not the OS or
# presence of the nix CLI. Delegates to platform-detect.sh's shared host-fact
# resolver (GH#41249, GH#41327) with a local fallback when sourced standalone.
_tool_is_nix_managed() {
	local cmd="$1"
	local pd_dir="${BASH_SOURCE[0]%/*}"
	[[ "$pd_dir" == "${BASH_SOURCE[0]}" ]] && pd_dir="."
	local pd_path="${pd_dir}/platform-detect.sh"
	if ! declare -F aidevops_host_fact_is_nix_managed >/dev/null 2>&1 && [[ -r "$pd_path" ]]; then
		# shellcheck source=platform-detect.sh
		AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 source "$pd_path"
	fi
	if declare -F aidevops_host_fact_is_nix_managed >/dev/null 2>&1; then
		aidevops_host_fact_is_nix_managed "$cmd"
		return $?
	fi
	local binary="" resolved=""
	binary=$(command -v "$cmd" 2>/dev/null) || return 1
	[[ "$binary" == /* ]] || return 1
	resolved=$(readlink -f "$binary" 2>/dev/null || realpath "$binary" 2>/dev/null || printf '%s' "$binary")
	[[ "$resolved" == /nix/store/* ]]
	return $?
}

# GH#39271 / GH#43393: Homebrew-core OpenCode now ships major 2. Return 0 (held)
# when the installed Homebrew OpenCode is on the V1 major and the formula latest
# crosses majors (regardless of ambient V2 profile, matching the V1-pinned
# Homebrew spec and upgrade command). Never queue a cross-major brew upgrade.
# Args: installed latest
_opencode_brew_major_held() {
	local installed="$1"
	local latest="$2"
	local v1_major="" installed_semver="" latest_semver=""
	v1_major=$(aidevops_opencode_profile_major v1 2>/dev/null) || return 1
	installed_semver=$(aidevops_parse_semver "$installed" 2>/dev/null) || return 1
	latest_semver=$(aidevops_parse_semver "$latest" 2>/dev/null) || return 1
	[[ "${installed_semver%%.*}" == "$v1_major" && "${latest_semver%%.*}" != "$v1_major" ]] || return 1
	return 0
}

# Classify Homebrew OpenCode as held when its formula crosses the profile major.
# Held is neither outdated nor failed: never queued, so auto-update never retries.
# Sets _HOLD_JSON and the status/icon/color namerefs. Args: category cmd installed latest status_ref icon_ref color_ref
_opencode_hold_major() {
	local category="$1"
	local cmd="$2"
	local installed="$3"
	local latest="$4"
	local status_ref="$5"
	local icon_ref="$6"
	local color_ref="$7"
	[[ "$category" == brew && "$cmd" == opencode && "$installed" != "not installed" ]] || return 1
	_opencode_brew_major_held "$installed" "$latest" || return 1
	((++HELD_MAJOR_COUNT))
	_HOLD_JSON=", \"hold_reason\": \"Homebrew now ships OpenCode 2 (preview in aidevops); run: ${AIDEVOPS_OPENCODE_BREW_MIGRATION_CMD}\""
	printf -v "$status_ref" '%s' "held_major"
	printf -v "$icon_ref" '%s' "⏸"
	printf -v "$color_ref" '%s' "$YELLOW"
	return 0
}

# Check a single tool
check_tool() {
	local category="$1"
	local name="$2"
	local cmd="$3"
	local ver_flag="$4"
	local pkg="$5"
	local update_cmd="$6"

	local installed=""
	# pip detects across pip/pipx/uv; npm falls back to package.json.
	if [[ "${_PREFETCHED_INSTALLED_SET:-0}" -eq 1 ]]; then installed="${_PREFETCHED_INSTALLED:-}"; else installed=$(_tool_installed_version "$category" "$cmd" "$ver_flag" "$pkg"); fi

	# The owning Nix configuration/profile controls the update channel. Do not
	# query unrelated registries or queue commands that cannot update this binary.
	if _tool_is_nix_managed "$cmd"; then
		local managed_status="externally_managed"
		((++EXTERNALLY_MANAGED_COUNT))
		if [[ "$JSON_OUTPUT" == "true" ]]; then
			_append_tool_json_result "$category" "$name" "$installed" "unknown" "$managed_status" ""
		else
			_print_tool_status "$name" "$installed" "unknown" "$managed_status" "⊘" "$YELLOW"
		fi
		return 0
	fi

	local managed_version=""
	if [[ "$category" == npm && "$pkg" == playwriter && "$installed" == "not installed" ]] &&
		managed_version=$(_playwriter_managed_mcp_version); then
		_report_managed_playwriter "$name" "$category" "$managed_version" "$(_playwriter_approved_version)"
		return 0
	fi

	local latest="unknown"
	if [[ "${_PREFETCHED_LATEST_SET:-0}" -eq 1 ]]; then latest="${_PREFETCHED_LATEST:-}"; else latest=$(_tool_latest_version "$category" "$pkg" "$installed"); fi
	local channel_current=false
	if [[ "$latest" == channel_current ]]; then
		channel_current=true
		latest="$installed"
	elif [[ "$category" == brew ]]; then
		latest=$(_tool_normalize_version "$latest")
	fi

	local status="up_to_date"
	local icon="✓"
	local color="$GREEN"
	# Repair an earlier successful install too: otherwise metadata_mismatch
	# below deliberately suppresses reinstalling the already-current package.
	# JSON output remains a read-only report, even when combined with --update.
	if [[ "$AUTO_UPDATE" == true && "$JSON_OUTPUT" != true && "$category" == npm && "$pkg" == opencode-ai && "$installed" != "$latest" ]]; then
		local opencode_package_version=""
		opencode_package_version=$(get_npm_pkg_version "$pkg" || true)
		if [[ -n "$opencode_package_version" && "$opencode_package_version" == "$latest" ]] &&
			_opencode_reconcile_npm_shim "$opencode_package_version"; then
			installed=$(_tool_installed_version "$category" "$cmd" "$ver_flag" "$pkg")
		fi
	fi
	_HOLD_JSON=""
	if _opencode_hold_major "$category" "$cmd" "$installed" "$latest" status icon color; then
		update_cmd=""
	else
		_classify_tool_status "$cmd" "$installed" "$latest" "$update_cmd" status icon color latest
	fi
	if [[ "$channel_current" == true && "$status" == up_to_date ]]; then status=channel_current; fi
	# A package already at the approved target with a stale CLI --version is
	# a mismatch, not a reason to reinstall the same package on every pass.
	if [[ "$category" == npm && "$installed" != "not installed" ]]; then
		local package_version=""
		package_version=$(get_npm_pkg_version "$pkg" || true)
		if [[ -n "$package_version" && "$package_version" != "$installed" && "$package_version" == "$latest" ]]; then
			if [[ "$status" == outdated ]]; then
				OUTDATED_COUNT=$((OUTDATED_COUNT - 1))
				unset "OUTDATED_PACKAGES[$((${#OUTDATED_PACKAGES[@]} - 1))]"
			elif [[ "$status" == up_to_date ]]; then
				INSTALLED_COUNT=$((INSTALLED_COUNT - 1))
			fi
			status=metadata_mismatch
			icon="!"
			color="$YELLOW"
			((++UNKNOWN_COUNT))
		fi
	fi
	if [[ "$status" == outdated || ( "$status" == minimum_required && "$channel_current" != true && "$latest" != unknown ) ]]; then
		OUTDATED_TOOL_SPECS+=("$category|$cmd|$ver_flag|$pkg|$installed|$latest")
	fi

	# JSON output (escape special characters for valid JSON)
	if [[ "$JSON_OUTPUT" == "true" ]]; then
		_PW_EXTRA_JSON="$_HOLD_JSON"
		[[ "$pkg" == playwriter ]] && _playwriter_version_policy_note "$(_playwriter_approved_version)"
		_append_tool_json_result "$category" "$name" "$installed" "$latest" "$status" "$update_cmd" "$_PW_EXTRA_JSON"
	elif [[ "$pkg" == playwriter ]]; then
		_print_tool_status "$name" "$installed" "$latest (approved pin)" "$status" "$icon" "$color"
		[[ "$QUIET" == "true" ]] || _playwriter_version_policy_note "$(_playwriter_approved_version)"
	else
		_print_tool_status "$name" "$installed" "$latest" "$status" "$icon" "$color"
	fi
	return 0
}

# Probe a single tool's installed and latest versions into per-index files.
# Runs in a background subshell; parent reads results in deterministic order so
# counters, arrays, and console/JSON output stay race-free (GH#42063).
_prefetch_tool_probe() {
	local out_dir="$1"
	local idx="$2"
	local category="$3"
	local cmd="$4"
	local ver_flag="$5"
	local pkg="$6"

	local installed=""
	installed=$(_tool_installed_version "$category" "$cmd" "$ver_flag" "$pkg" 2>"${out_dir}/${idx}.err")
	printf '%s\n' "$installed" >"${out_dir}/${idx}.installed"

	if _tool_is_nix_managed "$cmd"; then
		return 0
	fi
	if [[ "$category" == npm && "$pkg" == playwriter ]]; then
		if [[ "${JSON_OUTPUT:-false}" == true || "${QUIET:-false}" != true ]]; then
			local pw_upstream=""
			pw_upstream=$(get_npm_latest playwriter) || pw_upstream=""
			printf '%s\n' "$pw_upstream" >"${out_dir}/${idx}.pw_upstream"
		fi
		if [[ "$installed" == "not installed" ]]; then
			return 0
		fi
	fi

	local latest=""
	latest=$(_tool_latest_version "$category" "$pkg" "$installed")
	printf '%s\n' "$latest" >"${out_dir}/${idx}.latest"
	return 0
}

# Prefetch version probes for a category with bounded concurrency (Bash 3.2 safe).
_prefetch_category_versions() {
	local out_dir="$1"
	shift
	[[ $# -gt 0 ]] || return 0
	local specs=("$@")
	local max_jobs="${TOOL_CHECK_MAX_JOBS:-$_TOOL_CHECK_MAX_JOBS}"
	if [[ ! "$max_jobs" =~ ^[0-9]+$ ]] || [[ "$max_jobs" -lt 1 ]]; then
		max_jobs="$_TOOL_CHECK_MAX_JOBS"
	fi

	local -a pids=()
	local idx=0
	local tool_spec="" category="" cmd="" ver_flag="" pkg=""
	for tool_spec in "${specs[@]}"; do
		IFS='|' read -r category _ cmd ver_flag pkg _ <<<"$tool_spec"
		_prefetch_tool_probe "$out_dir" "$idx" "$category" "$cmd" "$ver_flag" "$pkg" &
		pids+=("$!")
		idx=$((idx + 1))
		if [[ ${#pids[@]} -ge $max_jobs ]]; then
			wait "${pids[0]}" || :
			if [[ ${#pids[@]} -gt 1 ]]; then
				pids=("${pids[@]:1}")
			else
				pids=()
			fi
		fi
	done

	if [[ ${#pids[@]} -gt 0 ]]; then
		local pid=""
		for pid in "${pids[@]}"; do
			wait "$pid" || :
		done
	fi
	return 0
}

# Load prefetched probe results for a single tool index into module state.
_load_prefetched_tool_probe() {
	local prefetch_dir="$1"
	local idx="$2"
	if [[ -s "${prefetch_dir}/${idx}.err" ]]; then
		cat "${prefetch_dir}/${idx}.err" >&2
	fi
	if [[ -f "${prefetch_dir}/${idx}.installed" ]]; then
		IFS= read -r _PREFETCHED_INSTALLED <"${prefetch_dir}/${idx}.installed" || :
		_PREFETCHED_INSTALLED_SET=1
	fi
	if [[ -f "${prefetch_dir}/${idx}.latest" ]]; then
		IFS= read -r _PREFETCHED_LATEST <"${prefetch_dir}/${idx}.latest" || :
		_PREFETCHED_LATEST_SET=1
	fi
	if [[ -f "${prefetch_dir}/${idx}.pw_upstream" ]]; then
		IFS= read -r _PW_PREFETCHED_UPSTREAM <"${prefetch_dir}/${idx}.pw_upstream" || :
	fi
	return 0
}

# Check tools by category
check_category() {
	local cat_name="$1"
	shift
	[[ $# -gt 0 ]] || return 0
	local tools=("$@")

	if [[ "$JSON_OUTPUT" != "true" && "$QUIET" != "true" ]]; then
		echo ""
		echo -e "${BOLD}${CYAN}=== $cat_name Tools ===${NC}"
	fi

	local -a supported_specs=()
	local tool_spec="" category="" name="" cmd="" ver_flag="" pkg="" update_cmd=""
	for tool_spec in "${tools[@]}"; do
		IFS='|' read -r category name cmd ver_flag pkg update_cmd <<<"$tool_spec"
		_tool_package_supported_on_platform "$pkg" || continue
		if [[ "$category" == npm && "$JSON_OUTPUT" != true && "${AUTO_UPDATE:-false}" == true ]]; then
			_consolidate_bun_global_duplicate "$pkg" "$cmd"
		fi
		supported_specs+=("$tool_spec")
	done

	[[ ${#supported_specs[@]} -gt 0 ]] || return 0

	local prefetch_dir=""
	if [[ ${#supported_specs[@]} -gt 1 ]] && declare -F _prefetch_category_versions >/dev/null 2>&1; then
		prefetch_dir=$(mktemp -d "${TMPDIR:-/tmp}/tool-check-prefetch.XXXXXX") || prefetch_dir=""
		if [[ -n "$prefetch_dir" ]]; then
			_prefetch_category_versions "$prefetch_dir" "${supported_specs[@]}"
		fi
	fi

	local idx=0
	for tool_spec in "${supported_specs[@]}"; do
		IFS='|' read -r category name cmd ver_flag pkg update_cmd <<<"$tool_spec"
		_PREFETCHED_INSTALLED_SET=0
		_PREFETCHED_INSTALLED=""
		_PREFETCHED_LATEST_SET=0
		_PREFETCHED_LATEST=""
		_PW_PREFETCHED_UPSTREAM=""
		if [[ -n "$prefetch_dir" ]]; then
			_load_prefetched_tool_probe "$prefetch_dir" "$idx"
		fi
		check_tool "$category" "$name" "$cmd" "$ver_flag" "$pkg" "$update_cmd"
		_PREFETCHED_INSTALLED_SET=0
		_PREFETCHED_LATEST_SET=0
		_PW_PREFETCHED_UPSTREAM=""
		idx=$((idx + 1))
	done

	[[ -n "$prefetch_dir" ]] && rm -rf "$prefetch_dir"
	return 0
}

# Dispatch category checks based on CATEGORY variable
_check_all_categories() {
	case "$CATEGORY" in
	npm)
		check_category "NPM" "${NPM_TOOLS[@]}"
		;;
	brew)
		check_category "Homebrew" "${BREW_TOOLS[@]}"
		;;
	pip)
		check_category "Python/Pip" "${PIP_TOOLS[@]}"
		;;
	custom)
		check_category "Custom/Self-Updating" "${CUSTOM_TOOLS[@]}"
		;;
	all | *)
		if [[ ${#NPM_TOOLS[@]} -gt 0 ]]; then
			check_category "NPM" "${NPM_TOOLS[@]}"
		fi
		if [[ ${#BREW_TOOLS[@]} -gt 0 ]]; then
			check_category "Homebrew" "${BREW_TOOLS[@]}"
		fi
		if command -v pip &>/dev/null && [[ ${#PIP_TOOLS[@]} -gt 0 ]]; then
			check_category "Python/Pip" "${PIP_TOOLS[@]}"
		fi
		if [[ ${#CUSTOM_TOOLS[@]} -gt 0 ]]; then
			check_category "Custom/Self-Updating" "${CUSTOM_TOOLS[@]}"
		fi
		;;
	esac
	return 0
}

# Emit JSON output for all results and return
_output_json_results() {
	echo "{"
	echo "  \"summary\": {"
	echo "    \"installed\": $INSTALLED_COUNT,"
	echo "    \"outdated\": $OUTDATED_COUNT,"
	echo "    \"not_installed\": $NOT_INSTALLED_COUNT,"
	echo "    \"timeout\": $TIMEOUT_COUNT,"
	echo "    \"unknown\": $UNKNOWN_COUNT,"
	echo "    \"externally_managed\": $EXTERNALLY_MANAGED_COUNT,"
	echo "    \"held_major\": $HELD_MAJOR_COUNT"
	echo "  },"
	echo "  \"tools\": ["
	local first=true
	for result in "${JSON_RESULTS[@]}"; do
		if [[ "$first" == "true" ]]; then
			first=false
		else
			echo ","
		fi
		echo -n "    $result"
	done
	echo ""
	echo "  ]"
	echo "}"
	return 0
}

# GH#35461: npm can install into a user prefix while our stable launcher still
# executes a system-prefix binary. Reuse setup's atomic, identity-validated writer
# rather than editing exec lines or touching an unmanaged/system launcher.
_opencode_reconcile_npm_shim() {
	local expected="$1"
	local shim="${HOME}/.local/bin/opencode"
	local selected prefix candidate candidate_version owner
	selected=$(command -v opencode 2>/dev/null || true)
	# GH#43393: fail closed silently when OpenCode V1 is retired so we never
	# emit PATH-precedence advice or rewrite the retired-V1 shim.
	if _opencode_v1_is_retired_or_shimmed || _opencode_is_retired_v1_shim_file "$shim"; then
		return 1
	fi
	prefix=$(npm prefix -g 2>/dev/null) || return 1
	[[ "$prefix" == /* ]] || return 1
	candidate="${prefix%/}/bin/opencode"
	printf '  OpenCode npm prefix mismatch: selected %s; installed candidate %s (%s).\n' "$selected" "$candidate" "$expected"
	printf '  Recovery requires a writable aidevops-managed %s and a validated candidate; otherwise run setup with %s first on PATH.\n' "$shim" "${prefix%/}/bin"
	[[ "$selected" == "$shim" && -f "$shim" && ! -L "$shim" && -O "$shim" && -w "$shim" ]] || return 1
	grep -Fq '# aidevops:terminal-title-owner' "$shim" || return 1
	owner=$(AIDEVOPS_OPENCODE_BIN="$shim" aidevops_opencode_install_owner v1) || return 1
	[[ "$owner" == npm && -x "$candidate" && ! "$candidate" -ef "$shim" ]] || return 1
	candidate_version=$(timeout_sec 10 "$candidate" --version 2>/dev/null) || return 1
	[[ "$candidate_version" == "$expected" ]] || return 1
	# Sourcing setup changes shell options/IFS/traps, so isolate it from the
	# updater. The explicit candidate bypasses setup's existing-target retention.
	(
		# shellcheck source=setup/modules/tool-install.sh
		source "${SCRIPT_DIR}/setup/modules/tool-install.sh"
		export AIDEVOPS_OPENCODE_PROFILE=v1
		_setup_ensure_opencode_stable_shim "$candidate" >/dev/null || exit 1
	) || return 1
	return 0
}

# GH#42063: a PTY alone does not prove a human can answer a sudo prompt.
# Returns 0 when automated/non-human execution is detected.
_tool_check_automated_session() {
	local val=""
	for val in "${AIDEVOPS_NON_INTERACTIVE:-}" "${CI:-}" "${AIDEVOPS_HEADLESS:-}"; do
		case "$val" in
		true | 1) return 0 ;;
		esac
	done
	[[ -n "${OPENCODE:-}" || -n "${CLAUDECODE:-}" || -n "${CODEX_SANDBOX:-}" ||
		-n "${ANTIGRAVITY_AGENT:-}" || -n "${CURSOR_AGENT:-}" || -n "${GEMINI_CLI:-}" ]] && return 0
	return 1
}

# Execute queued updates and verify the selected binary after each action.
_run_outdated_tool_updates() {
	local index spec category cmd ver_flag pkg before target after package_after update_cmd
	for index in "${!OUTDATED_PACKAGES[@]}"; do
		update_cmd="${OUTDATED_PACKAGES[index]}"
		spec="${OUTDATED_TOOL_SPECS[index]}"
		IFS='|' read -r category cmd ver_flag pkg before target <<<"$spec"
		echo "  Running: $update_cmd"
		# Preserve the existing sudo gate for the selected package-manager branch.
		local _manual_cmd=""
		_manual_cmd=$(_tool_selected_sudo_command "$update_cmd" || true)
		if [[ -n "$_manual_cmd" ]] && ! sudo -n true 2>/dev/null; then
			if [[ -t 0 && -t 1 ]] && ! _tool_check_automated_session; then
				echo -e "  ${BLUE}Privilege confirmation is required for this system package update.${NC}"
				if ! sudo -v; then
					echo -e "  ${YELLOW}⊘ Blocked: privilege confirmation failed; the next interactive update will retry.${NC}"
					((++SUDO_SKIP_COUNT))
					continue
				fi
			else
				echo -e "  ${YELLOW}⊘ Deferred: privilege confirmation requires an interactive human terminal; the next interactive update will retry.${NC}"
				((++SUDO_SKIP_COUNT))
				continue
			fi
		fi
		# Commands are hardcoded in tool definitions, not external input. A
		# temporary log avoids macOS timeout fallback pipe hangs.
		local _update_log
		if ! _update_log=$(mktemp "${TMPDIR:-/tmp}/tool-update.XXXXXX"); then
			echo -e "  ${RED}✗ Failed to create temp log${NC}"
			((++UPDATE_FAILURE_COUNT))
			continue
		fi
		if timeout_sec 120 bash -c "$update_cmd" >"$_update_log" 2>&1; then
			tail -2 "$_update_log"
			after=$(_tool_installed_version "$category" "$cmd" "$ver_flag" "$pkg")
			package_after=""
			if [[ "$category" == npm ]]; then package_after=$(get_npm_pkg_version "$pkg" || true); fi
			if [[ "$pkg" == opencode-ai && "$category" == npm && "$after" != "$target" && "$package_after" == "$target" ]]; then
				if _opencode_reconcile_npm_shim "$package_after"; then
					after=$(_tool_installed_version "$category" "$cmd" "$ver_flag" "$pkg")
				fi
			fi
			if [[ "$after" != "$before" && ( "$after" == "$target" || "$target" == '>='* ) ]]; then
				echo -e "  ${GREEN}✓ Updated and verified ($after)${NC}"
			elif [[ -n "$package_after" && "$package_after" == "$target" ]]; then
				echo -e "  ${YELLOW}⊘ Package $package_after installed, but CLI reports $after; check binary ownership${NC}"
				((++UPDATE_NOOP_COUNT))
			else
				echo -e "  ${YELLOW}⊘ No verified update ($before → $after); check selected package channel${NC}"
				((++UPDATE_NOOP_COUNT))
			fi
		else
			tail -2 "$_update_log"
			echo -e "  ${RED}✗ Failed${NC}"
			((++UPDATE_FAILURE_COUNT))
		fi
		rm -f "$_update_log"
		echo ""
	done
	return 0
}

# Print summary counts and handle auto-update or update instructions
_output_summary_and_updates() {
	# Summary (skip in quiet mode if nothing outdated)
	if [[ "$QUIET" == "true" && $OUTDATED_COUNT -eq 0 ]]; then
		return 0
	fi

	if [[ "$QUIET" != "true" ]]; then
		echo ""
		echo -e "${BOLD}Summary${NC}"
		echo "  Installed & up to date: $INSTALLED_COUNT"
		echo "  Outdated: $OUTDATED_COUNT"
		echo "  Not installed: $NOT_INSTALLED_COUNT"
		if [[ $EXTERNALLY_MANAGED_COUNT -gt 0 ]]; then
			echo "  Externally managed (Nix; skipped): $EXTERNALLY_MANAGED_COUNT"
		fi
		if [[ $HELD_MAJOR_COUNT -gt 0 ]]; then
			echo "  Held (major version change; not upgraded): $HELD_MAJOR_COUNT"
		fi
		if [[ $TIMEOUT_COUNT -gt 0 ]]; then
			echo "  Timeout (version check hung): $TIMEOUT_COUNT"
		fi
		if [[ $UNKNOWN_COUNT -gt 0 ]]; then
			echo "  Unknown (could not verify): $UNKNOWN_COUNT"
		fi
		echo ""
	fi

	if [[ $OUTDATED_COUNT -gt 0 ]]; then
		if [[ ${#OUTDATED_PACKAGES[@]} -eq 0 ]]; then
			printf '%s\n' 'No upgrade is available in the selected channel; resolve any unmet minimum version separately.'
			return 0
		fi
		if [[ "$AUTO_UPDATE" == "true" ]]; then
			echo -e "${BLUE}Updating outdated tools...${NC}"
			echo ""
			_run_outdated_tool_updates
			if [[ $UPDATE_FAILURE_COUNT -gt 0 ]]; then
				echo -e "${RED}Tool maintenance failed: ${UPDATE_FAILURE_COUNT} action(s) did not complete or verify.${NC}"
				return 1
			elif [[ $SUDO_SKIP_COUNT -gt 0 || $UPDATE_NOOP_COUNT -gt 0 ]]; then
				echo -e "${YELLOW}Tool maintenance incomplete: ${SUDO_SKIP_COUNT} deferred, ${UPDATE_NOOP_COUNT} not verified as updated.${NC}"
				return 1
			else
				echo -e "${GREEN}Tool updates applied and verified.${NC}"
			fi
		else
			echo "To update all outdated tools, run:"
			echo "  tool-version-check.sh --update"
			echo ""
			echo "Or update individually:"
			for update_cmd in "${OUTDATED_PACKAGES[@]}"; do
				echo "  $update_cmd"
			done
		fi
	elif [[ $UNKNOWN_COUNT -gt 0 ]]; then
		echo -e "${YELLOW}No verified tool updates are pending; ${UNKNOWN_COUNT} installed tool(s) could not be verified.${NC}"
	elif [[ $EXTERNALLY_MANAGED_COUNT -gt 0 ]]; then
		echo -e "${YELLOW}No automatic tool updates are pending; Nix-managed tools were skipped.${NC}"
	else
		echo -e "${GREEN}All installed tools are up to date!${NC}"
	fi
	return 0
}

# GH#38587: one source of truth for "managed by aidevops update" consumers
# (install-record-helper.sh report). Reads the tool rows only: no version
# probes, registry lookups or network calls.
_output_inventory() {
	local tool_spec category name cmd ver_flag pkg update_cmd
	for tool_spec in "${NPM_TOOLS[@]}" "${BREW_TOOLS[@]}" "${PIP_TOOLS[@]}" "${CUSTOM_TOOLS[@]}"; do
		IFS='|' read -r category name cmd ver_flag pkg update_cmd <<<"$tool_spec"
		_tool_package_supported_on_platform "$pkg" || continue
		printf '%s\t%s\t%s\t%s\n' "$name" "$category" "$cmd" "$pkg"
	done
	return 0
}

# Main
main() {
	if [[ "$INVENTORY" == "true" ]]; then
		_output_inventory
		return 0
	fi
	if [[ "$JSON_OUTPUT" != "true" && "$QUIET" != "true" ]]; then
		echo -e "${BOLD}${BLUE}Tool Version Check${NC}"
		echo "=================="
	fi

	_check_all_categories

	if [[ "$JSON_OUTPUT" == "true" ]]; then
		_output_json_results
		return 0
	fi

	_output_summary_and_updates
}

main
exit $?
