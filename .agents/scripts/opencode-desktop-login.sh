# shellcheck shell=bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Sourced only by OpenCode Desktop's framed login-shell probe. No global XDG
# changes and no shared service.json link: Desktop replaces mismatched daemons.
_aidevops_desktop_roots() {
	local root="$HOME/.aidevops/runtimes/opencode-v2"
	local app="/Applications/OpenCode.app/Contents"
	local registration="$root/state/opencode/service.json"
	local package="$root/runtime/node_modules/@opencode/cli/package.json"
	local version="" file="" endpoint=""
	[[ "${AIDEVOPS_OPENCODE_DESKTOP_AUTO_CONNECT:-1}" == 1 && "${AIDEVOPS_OPENCODE_PROFILE:-v2}" == v2 ]] || return 1
	[[ -z "${RUNE_DIRS_ROOT:-}${OPENCODE_SERVER_URL:-}${OPENCODE_DESKTOP_SERVER_CHANNEL:-}" ]] || return 1
	[[ -z "${OPENCODE_CONFIG_DIR:-}${OPENCODE_CONFIG:-}${OPENCODE_SERVER_PASSWORD:-}" ]] || return 1
	[[ "${AIDEVOPS_OPENCODE_V2_ROOT:-$root}" == "$root" ]] || return 1
	[[ "${XDG_STATE_HOME:-$HOME/.local/state}" == "$HOME/.local/state" ]] || return 1
	[[ "${XDG_CONFIG_HOME:-$HOME/.config}" == "$HOME/.config" && "${XDG_DATA_HOME:-$HOME/.local/share}" == "$HOME/.local/share" ]] || return 1
	[[ "${XDG_CACHE_HOME:-$HOME/.cache}" == "$HOME/.cache" ]] || return 1
	for file in "$HOME/.local/state/opencode/service.json" "$HOME/.config/opencode/service.json"; do
		[[ ! -e "$file" && ! -L "$file" ]] || return 1
	done
	[[ "$(/bin/ps -p "$PPID" -o comm=)" == "$app/MacOS/OpenCode" ]] || return 1
	[[ ! -e "$root/desktop.disabled" && ! -L "$root/desktop.disabled" ]] || return 1
	for file in "$root" "$root/state" "$root/state/opencode" "$root/config" "$root/config/opencode" "$root/data" "$root/cache"; do
		[[ -d "$file" && -O "$file" && ! -L "$file" ]] || return 1
	done
	[[ -x "$root/runtime/node_modules/.bin/opencode2" && -f "$root/config/opencode/service.json" ]] || return 1
	[[ ! -L "$registration" && ! -L "$root/config/opencode/service.json" ]] || return 1
	[[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$app/Info.plist")" == ai.opencode.desktop ]] || return 1
	version=$(<"$app/Resources/opencode-cli.version") || return 1
	[[ "$version" == 2.* && "$(/usr/bin/plutil -extract version raw -o - "$package")" == "$version" ]] || return 1
	if [[ -e "$registration" ]]; then
		[[ -f "$registration" && "$(/usr/bin/plutil -extract version raw -o - "$registration")" == "$version" ]] || return 1
		endpoint=$(/usr/bin/plutil -extract url raw -o - "$registration") || return 1
		[[ "$endpoint" =~ ^http://127\.0\.0\.1:[0-9]+/?$ ]] || return 1
	fi
	# On cold start use the same service config, database and port as opencode2.
	export GH_CONFIG_DIR="${GH_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/gh}"
	export GOPASS_HOMEDIR="${GOPASS_HOMEDIR:-$HOME}"
	export AIDEVOPS_CALLER_XDG_CONFIG_HOME="${AIDEVOPS_CALLER_XDG_CONFIG_HOME:-$HOME/.config}"
	export AIDEVOPS_CALLER_XDG_DATA_HOME="${AIDEVOPS_CALLER_XDG_DATA_HOME:-$HOME/.local/share}"
	export XDG_CONFIG_HOME="$root/config" XDG_DATA_HOME="$root/data"
	export XDG_STATE_HOME="$root/state" XDG_CACHE_HOME="$root/cache"
	export TMPDIR="$root/tmp" TMP="$root/tmp" TEMP="$root/tmp"
	export AIDEVOPS_OPENCODE_PROFILE=v2 OPENCODE_DISABLE_AUTOUPDATE=1
	return 0
}
_aidevops_desktop_roots 2>/dev/null || :
unset -f _aidevops_desktop_roots
