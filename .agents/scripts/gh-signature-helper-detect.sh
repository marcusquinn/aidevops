#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# gh-signature-helper-detect.sh -- Runtime & CLI Detection
# =============================================================================
# Provides CLI-to-URL mapping, OpenCode version detection, runtime identification,
# Claude Code model detection, and multi-runtime CLI auto-detection.
#
# Usage: source "${SCRIPT_DIR}/gh-signature-helper-detect.sh"
#
# Dependencies:
#   - shared-constants.sh (print_error, print_info, etc.) -- optional
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_GH_SIG_DETECT_LIB_LOADED:-}" ]] && return 0
_GH_SIG_DETECT_LIB_LOADED=1

# Canonical harness identifier constants
_GH_SIG_HARNESS_OPENCODE="opencode"
_GH_SIG_HARNESS_ANTIGRAVITY="antigravity"
_GH_SIG_HARNESS_ANTIGRAVITY_CLI="antigravity-cli"
_GH_SIG_HARNESS_CLAUDE_CODE="claude-code"
_GH_SIG_HARNESS_CODEX="codex"
_GH_SIG_HARNESS_GEMINI_CLI="gemini-cli"

# Defensive SCRIPT_DIR fallback (test harnesses / direct sourcing)
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

# =============================================================================
# CLI-to-URL mapping
# =============================================================================
# Maps CLI display names to their canonical repo/website URLs.
# Add new runtimes here as they become supported.

_cli_url() {
	local cli_name="$1"
	# Bash 3.2 compat: no ${var,,} -- use tr for case conversion
	local cli_lower
	cli_lower=$(printf '%s' "$cli_name" | tr '[:upper:]' '[:lower:]')

	case "$cli_lower" in
	*opencode*) echo "https://opencode.ai" ;;
	*antigravity* | agy | *"(agy)"*) echo "https://antigravity.google" ;;
	*claude*code*) echo "https://claude.ai/code" ;;
	*codex*) echo "https://github.com/openai/codex" ;;
	*gemini*cli*) echo "https://geminicli.com" ;;
	*cursor*) echo "https://cursor.com" ;;
	*windsurf*) echo "https://windsurf.com" ;;
	*kiro*) echo "https://kiro.dev" ;;
	*aider*) echo "https://aider.chat" ;;
	*continue*) echo "https://continue.dev" ;;
	*copilot*) echo "https://github.com/features/copilot" ;;
	*cody*) echo "https://sourcegraph.com/cody" ;;
	*kilo*code*) echo "https://kilocode.ai" ;;
	*augment*) echo "https://augmentcode.com" ;;
	*factory* | *droid*) echo "https://factory.ai" ;;
	*amp*) echo "https://ampcode.com" ;;
	*kimi*) echo "https://moonshotai.github.io/kimi-cli/" ;;
	*warp*) echo "https://warp.dev" ;;
	*) echo "" ;;
	esac
	return 0
}

_gh_sig_detect_truthy() {
	case "${1:-}" in
	1 | true | TRUE | yes | YES) return 0 ;;
	*) return 1 ;;
	esac
}

_gh_sig_detect_falsy() {
	case "${1:-}" in
	0 | false | FALSE | no | NO) return 0 ;;
	*) return 1 ;;
	esac
}

_gh_sig_extract_semver() {
	local raw="${1:-}"
	if [[ "$raw" =~ ([0-9]+\.[0-9]+\.[0-9]+) ]]; then
		printf '%s\n' "${BASH_REMATCH[1]}"
	fi
	return 0
}

_gh_sig_cmd_semver() {
	local cmd_bin="$1"
	local raw=""
	raw=$("$cmd_bin" --version 2>/dev/null || true)
	_gh_sig_extract_semver "${raw%%$'\n'*}"
	return 0
}

# =============================================================================
# OpenCode version detection (cross-platform, V1 + V2)
# =============================================================================
# Tries multiple methods to find the OpenCode version. Install paths vary
# across macOS (Homebrew, npm -g, bun, isolated V2 runtime) and Linux.
# Returns version string (e.g., "1.3.5" or "2.4.6") or empty.

_opencode_v2_runtime_present() {
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	[[ -r "${v2_root}/runtime/node_modules/@opencode/cli/package.json" ]] && return 0
	[[ -x "${v2_root}/runtime/node_modules/.bin/opencode2" ]] && return 0
	[[ -r "${v2_root}/data/opencode/opencode.db" ]] && return 0
	[[ -n "${AIDEVOPS_OPENCODE_V2_DATA_HOME:-}" && -r "${AIDEVOPS_OPENCODE_V2_DATA_HOME}/opencode/opencode.db" ]] && return 0
	return 1
}

_is_opencode_v2_profile() {
	case "${AIDEVOPS_OPENCODE_PROFILE:-}" in
	v2) return 0 ;;
	v1) return 1 ;;
	esac
	case "${AIDEVOPS_EFFECTIVE_OPENCODE_PROFILE:-}" in
	v2) return 0 ;;
	v1) return 1 ;;
	esac
	case "${OPENCODE_VERSION:-}" in
	2.* | v2.*) return 0 ;;
	1.* | v1.*) return 1 ;;
	esac
	case "${OPENCODE_CONFIG:-}:${XDG_DATA_HOME:-}" in
	*opencode-v2*) return 0 ;;
	esac
	local ancestor_v2
	ancestor_v2=$(_detect_opencode_v2_ancestor)
	if [[ -n "$ancestor_v2" ]]; then
		return 0
	fi
	# GH#43294: non-session callers (e.g. Pulse launchd daemons calling
	# dispatch-claim-helper.sh or headless-runtime-failure.sh) have no opencode2
	# ancestor or AIDEVOPS_OPENCODE_PROFILE env var. Honor the configured
	# profile when V2 is installed or V1 is retired, keeping V1-only sandboxes
	# on the V1 probe path.
	local configured_profile=""
	if declare -F aidevops_opencode_profile_id >/dev/null 2>&1; then
		configured_profile=$(aidevops_opencode_profile_id 2>/dev/null || true)
	elif [[ -n "${SCRIPT_DIR:-}" && -f "${SCRIPT_DIR}/opencode-runtime-profile.py" ]] && command -v python3 >/dev/null 2>&1; then
		configured_profile=$(python3 "${SCRIPT_DIR}/opencode-runtime-profile.py" default 2>/dev/null || true)
	fi
	if [[ "$configured_profile" == "v2" ]]; then
		if (declare -F aidevops_opencode_v1_is_retired >/dev/null 2>&1 && aidevops_opencode_v1_is_retired) ||
			_opencode_v2_runtime_present; then
			return 0
		fi
	fi
	return 1
}

_detect_opencode_v2_ancestor() {
	local walk_pid="${PPID:-0}"
	local walk_depth=0
	while [[ "$walk_pid" -gt 1 ]] && [[ "$walk_depth" -lt 10 ]] 2>/dev/null; do
		local line="" next_pid="" proc_rest="" proc_lower=""
		line=$(ps -o ppid=,comm=,args= -p "$walk_pid" 2>/dev/null || echo "")
		[[ -n "$line" ]] || break
		read -r next_pid proc_rest <<<"$line"
		proc_lower=$(printf '%s' "$proc_rest" | tr '[:upper:]' '[:lower:]')
		case "$proc_lower" in
		*opencode-v2* | *opencode2*)
			echo "v2"
			return 0
			;;
		esac
		walk_pid="${next_pid:-0}"
		walk_depth=$((walk_depth + 1))
	done
	echo ""
	return 0
}

_read_json_version_field() {
	local json_file="$1"
	[[ -r "$json_file" ]] || return 0
	local ver=""
	if command -v jq &>/dev/null; then
		ver=$(jq -r '.version // empty' "$json_file" 2>/dev/null || echo "")
	else
		local raw_sed=""
		raw_sed=$(sed -nE 's/.*"version"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' "$json_file" 2>/dev/null || echo "")
		ver="${raw_sed%%$'\n'*}"
	fi
	_gh_sig_extract_semver "$ver"
	return 0
}

_opencode_host_version() {
	local host_binary=""
	if [[ "${OPENCODE_PID:-}" =~ ^[0-9]+$ ]] && kill -0 "$OPENCODE_PID" 2>/dev/null; then
		host_binary=$(readlink "/proc/${OPENCODE_PID}/exe" 2>/dev/null || true)
		if [[ "${host_binary##*/}" == opencode* ]] && [[ -x "$host_binary" ]]; then
			"$host_binary" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true
		fi
	fi
	return 0
}

_opencode_profile_cache_version() {
	local profile_cache="session-greeting-opencode.txt"
	_is_opencode_v2_profile && profile_cache="session-greeting-opencode-v2.txt"
	local greeting_file="${HOME}/.aidevops/cache/${profile_cache}"
	local framework_version=""
	[[ -r "${SCRIPT_DIR}/../../VERSION" ]] && IFS= read -r framework_version <"${SCRIPT_DIR}/../../VERSION"
	if [[ -n "$framework_version" ]] && [[ -r "$greeting_file" ]] &&
		grep -qF "aidevops v${framework_version} running in OpenCode v" "$greeting_file"; then
		grep -oE 'OpenCode v[0-9]+\.[0-9]+\.[0-9]+' "$greeting_file" 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' || true
	fi
	return 0
}

_opencode_v2_db_version() {
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local db_path=""
	if [[ -n "${XDG_DATA_HOME:-}" && -r "${XDG_DATA_HOME}/opencode/opencode.db" ]]; then
		db_path="${XDG_DATA_HOME}/opencode/opencode.db"
	elif [[ -n "${AIDEVOPS_OPENCODE_V2_DATA_HOME:-}" && -r "${AIDEVOPS_OPENCODE_V2_DATA_HOME}/opencode/opencode.db" ]]; then
		db_path="${AIDEVOPS_OPENCODE_V2_DATA_HOME}/opencode/opencode.db"
	elif [[ -r "${v2_root}/data/opencode/opencode.db" ]]; then
		db_path="${v2_root}/data/opencode/opencode.db"
	fi
	[[ -n "$db_path" ]] && command -v sqlite3 &>/dev/null || return 0
	local ver=""
	ver=$(sqlite3 "$db_path" "SELECT version FROM session_v2 WHERE version IS NOT NULL AND version != '' ORDER BY time_updated DESC LIMIT 1;" 2>/dev/null || echo "")
	_gh_sig_extract_semver "$ver"
	return 0
}

_opencode_v2_package_version() {
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local ver=""

	ver=$(_read_json_version_field "${v2_root}/runtime/node_modules/@opencode/cli/package.json")
	if [[ -n "$ver" ]]; then
		echo "$ver"
		return 0
	fi

	local v2_bin="${v2_root}/runtime/node_modules/.bin/opencode2"
	if [[ -x "$v2_bin" ]]; then
		ver=$(_gh_sig_cmd_semver "$v2_bin")
		if [[ -n "$ver" ]]; then
			echo "$ver"
			return 0
		fi
	fi

	ver=$(_opencode_v2_db_version)
	if [[ -n "$ver" ]]; then
		echo "$ver"
		return 0
	fi

	# Only probe opencode2 on PATH when the caller did not isolate AIDEVOPS_OPENCODE_V2_ROOT.
	if [[ -z "${AIDEVOPS_OPENCODE_V2_ROOT:-}" ]] && command -v opencode2 &>/dev/null; then
		ver=$(_gh_sig_cmd_semver opencode2)
		if [[ -n "$ver" ]]; then
			echo "$ver"
			return 0
		fi
	fi

	echo ""
	return 0
}

_detect_opencode_version() {
	local ver=""

	# Explicit override for non-interactive wrappers and CI jobs.
	if [[ -n "${AIDEVOPS_SIG_CLI_VERSION:-}" ]]; then
		echo "$AIDEVOPS_SIG_CLI_VERSION"
		return 0
	fi
	if [[ -n "${OPENCODE_VERSION:-}" ]]; then
		ver=$(_gh_sig_extract_semver "$OPENCODE_VERSION")
		echo "${ver:-$OPENCODE_VERSION}"
		return 0
	fi

	# On Linux the running host executable is authoritative, unlike PATH (which
	# may point at OC1 even when the session is hosted by OC2). Reject dead PIDs.
	ver=$(_opencode_host_version)
	if [[ -n "$ver" ]]; then
		echo "$ver"
		return 0
	fi

	# Only a profile-specific greeting from this deployed framework revision is
	# usable. A shared greeting is last-writer-wins across OC1 and OC2.
	ver=$(_opencode_profile_cache_version)
	if [[ -n "$ver" ]]; then
		echo "$ver"
		return 0
	fi

	# Under OpenCode V2, probe the isolated V2 package/binary/DB instead of
	# falling through to V1 PATH/global probes that can point to OC1.
	if _is_opencode_v2_profile; then
		_opencode_v2_package_version
		return 0
	fi

	# Method 1: opencode --version (if in PATH)
	ver=$(opencode --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || echo "")
	if [[ -n "$ver" ]]; then
		echo "$ver"
		return 0
	fi

	# Method 2: npm global (works on both macOS and Linux)
	ver=$(npm list -g opencode-ai --json 2>/dev/null | jq -r '.dependencies["opencode-ai"].version // empty' 2>/dev/null || echo "")
	if [[ -n "$ver" ]]; then
		echo "$ver"
		return 0
	fi

	# Method 3: bun global -- check multiple known paths
	local bun_paths=(
		"${HOME}/.bun/install/global/node_modules/opencode-ai/package.json"
		"${HOME}/.bun/install/global/node_modules/.cache/opencode-ai/package.json"
	)
	local bp
	for bp in "${bun_paths[@]}"; do
		ver=$(_read_json_version_field "$bp")
		if [[ -n "$ver" ]]; then
			echo "$ver"
			return 0
		fi
	done

	# Method 4: resolve the binary path and find package.json nearby
	local bin_path
	bin_path=$(command -v opencode 2>/dev/null || echo "")
	if [[ -n "$bin_path" ]]; then
		# Follow symlinks to the real path
		local real_path
		real_path=$(readlink -f "$bin_path" 2>/dev/null || readlink "$bin_path" 2>/dev/null || echo "$bin_path")
		# Walk up to find package.json (typically ../package.json or ../../package.json)
		local dir
		dir=$(dirname "$real_path" 2>/dev/null || echo "")
		local depth=0
		while [[ -n "$dir" ]] && [[ "$dir" != "/" ]] && [[ $depth -lt 4 ]]; do
			if [[ -f "${dir}/package.json" ]]; then
				ver=$(_read_json_version_field "${dir}/package.json")
				if [[ -n "$ver" ]]; then
					echo "$ver"
					return 0
				fi
			fi
			dir=$(dirname "$dir" 2>/dev/null || echo "")
			depth=$((depth + 1))
		done
	fi

	echo ""
	return 0
}

# =============================================================================
# Process-tree harness classification (executable tokens only)
# =============================================================================
# Matches process comm and first two argv tokens (never full script arguments)
# so worktree paths or branch names cannot spoof a harness.

_match_primary_process_harness() {
	local comm_lower="$1" argv0_lower="$2" argv1_lower="$3"
	local base0="${argv0_lower##*/}" base1="${argv1_lower##*/}"

	case "$comm_lower:$base0:$base1:$argv0_lower:$argv1_lower" in
	*opencode*:*:*:*:* | *:opencode*:*:*:* | *:.opencode*:*:*:* | *:*:opencode*:*:* | *:*:*:*/@opencode/*:* | *:*:*:*:*/@opencode/*)
		echo "$_GH_SIG_HARNESS_OPENCODE"
		return 0
		;;
	agy:*:*:*:* | *:agy:*:*:* | *:*:*:*/antigravity-cli/*:*)
		echo "$_GH_SIG_HARNESS_ANTIGRAVITY_CLI"
		return 0
		;;
	*antigravity*:*:*:*:* | *:*:*:*antigravity.app/*:* | *:*:*:*/.gemini/antigravity/*:*)
		echo "$_GH_SIG_HARNESS_ANTIGRAVITY"
		return 0
		;;
	claude*:*:*:*:* | *:claude:*:*:* | *:*:claude:*:* | *:*:*:*:*claude-code*)
		echo "$_GH_SIG_HARNESS_CLAUDE_CODE"
		return 0
		;;
	codex*:*:*:*:* | *:codex:*:*:* | *:*:codex:*:* | *:*:*:*:*/codex*)
		echo "$_GH_SIG_HARNESS_CODEX"
		return 0
		;;
	gemini:*:*:*:* | *:gemini:*:*:* | *:*:*:*:*gemini-cli*)
		echo "$_GH_SIG_HARNESS_GEMINI_CLI"
		return 0
		;;
	esac
	echo ""
	return 0
}

_match_process_harness() {
	local comm_lower="$1"
	local argv0_lower="$2"
	local argv1_lower="$3"
	local primary=""
	primary=$(_match_primary_process_harness "$comm_lower" "$argv0_lower" "$argv1_lower")
	if [[ -n "$primary" ]]; then
		echo "$primary"
		return 0
	fi
	local base0="${argv0_lower##*/}"
	case "$comm_lower:$base0" in
	*cursor*:* | *:cursor) echo "cursor" ;;
	*windsurf*:* | *:windsurf) echo "windsurf" ;;
	*kiro*:* | *:kiro) echo "kiro" ;;
	*aider*:* | *:aider) echo "aider" ;;
	*droid*:* | *:droid) echo "droid" ;;
	*kilo*:* | *:kilo) echo "kilo" ;;
	*amp*:* | *:amp) echo "amp" ;;
	*) echo "" ;;
	esac
	return 0
}

_detect_harness_from_ancestors() {
	local allowed_filter="${1:-}"
	local walk_pid="${PPID:-0}"
	local walk_depth=0
	while [[ "$walk_pid" -gt 1 ]] && [[ "$walk_depth" -lt 10 ]] 2>/dev/null; do
		local line="" next_pid="" comm="" argv0="" argv1="" _rest=""
		line=$(ps -o ppid=,comm=,args= -p "$walk_pid" 2>/dev/null || echo "")
		[[ -n "$line" ]] || break
		read -r next_pid comm argv0 argv1 _rest <<<"$line"
		local comm_l argv0_l argv1_l matched=""
		comm_l=$(printf '%s' "$comm" | tr '[:upper:]' '[:lower:]')
		argv0_l=$(printf '%s' "$argv0" | tr '[:upper:]' '[:lower:]')
		argv1_l=$(printf '%s' "$argv1" | tr '[:upper:]' '[:lower:]')
		matched=$(_match_process_harness "$comm_l" "$argv0_l" "$argv1_l")
		if [[ -n "$matched" ]] && ! _harness_env_explicitly_disabled "$matched"; then
			if [[ -z "$allowed_filter" ]] || [[ "$allowed_filter" == *"|${matched}|"* ]]; then
				echo "$matched"
				return 0
			fi
		fi
		walk_pid="${next_pid:-0}"
		walk_depth=$((walk_depth + 1))
	done
	echo ""
	return 0
}

# =============================================================================
# Runtime guards (per harness)
# =============================================================================

_harness_env_explicitly_disabled() {
	local harness_id="$1"
	case "$harness_id" in
	opencode) _gh_sig_detect_falsy "${OPENCODE:-}" ;;
	antigravity | antigravity-cli | antigravity-ide) _gh_sig_detect_falsy "${ANTIGRAVITY_AGENT:-}" ;;
	claude-code)
		! _gh_sig_detect_truthy "${CLAUDE_CODE:-}" && ! _gh_sig_detect_truthy "${CLAUDECODE:-}" &&
			{ _gh_sig_detect_falsy "${CLAUDE_CODE:-}" || _gh_sig_detect_falsy "${CLAUDECODE:-}"; }
		;;
	codex) _gh_sig_detect_falsy "${CODEX_CLI:-}" ;;
	gemini-cli) _gh_sig_detect_falsy "${GEMINI_CLI:-}" ;;
	*) return 1 ;;
	esac
	return $?
}

_is_opencode_runtime() {
	# An explicit marker is authoritative. In particular, false prevents the
	# parent-process fallback from misclassifying tests and nested shells.
	if _gh_sig_detect_truthy "${OPENCODE:-}"; then
		return 0
	fi
	if _gh_sig_detect_falsy "${OPENCODE:-}"; then
		return 1
	fi
	if [[ -n "${OPENCODE_SESSION_ID:-}" || -n "${AIDEVOPS_OPENCODE_SESSION_ID:-}" ]]; then
		return 0
	fi
	case "${AIDEVOPS_OPENCODE_PROFILE:-}" in
	v1 | v2) return 0 ;;
	esac
	[[ "$(_detect_harness_from_ancestors '|opencode|')" == "$_GH_SIG_HARNESS_OPENCODE" ]]
	return $?
}

_is_antigravity_runtime() {
	if _gh_sig_detect_falsy "${ANTIGRAVITY_AGENT:-}"; then
		return 1
	fi
	if _gh_sig_detect_truthy "${ANTIGRAVITY_AGENT:-}" ||
		[[ -n "${ANTIGRAVITY_CONVERSATION_ID:-}" || -n "${ANTIGRAVITY_AGENTAPI_EXE:-}" || -n "${ANTIGRAVITY_LS_ADDRESS:-}" || -n "${AGY_SESSION_ID:-}" ]] ||
		_gh_sig_detect_truthy "${AGY_CLI:-}"; then
		return 0
	fi
	local anc
	anc=$(_detect_harness_from_ancestors '|antigravity|antigravity-cli|')
	[[ -n "$anc" ]]
	return $?
}

_is_claude_code_runtime() {
	if _gh_sig_detect_truthy "${CLAUDE_CODE:-}" || _gh_sig_detect_truthy "${CLAUDECODE:-}"; then
		return 0
	fi
	if _gh_sig_detect_falsy "${CLAUDE_CODE:-}" || _gh_sig_detect_falsy "${CLAUDECODE:-}"; then
		return 1
	fi
	if [[ -n "${CLAUDE_SESSION_ID:-}" || -n "${CLAUDE_CODE_ENTRYPOINT:-}" || -n "${CLAUDE_CODE_SSE_PORT:-}" ]] ||
		_gh_sig_detect_truthy "${CLAUDE_CODE_IS_COWORK:-}"; then
		return 0
	fi
	[[ "$(_detect_harness_from_ancestors '|claude-code|')" == "$_GH_SIG_HARNESS_CLAUDE_CODE" ]]
	return $?
}

_is_codex_runtime() {
	if _gh_sig_detect_falsy "${CODEX_CLI:-}"; then
		return 1
	fi
	if [[ -n "${CODEX_THREAD_ID:-}" || -n "${CODEX_SANDBOX:-}" ]] || _gh_sig_detect_truthy "${CODEX_CI:-}"; then
		return 0
	fi
	[[ "$(_detect_harness_from_ancestors '|codex|')" == "$_GH_SIG_HARNESS_CODEX" ]]
	return $?
}

_is_gemini_cli_runtime() {
	if _gh_sig_detect_falsy "${GEMINI_CLI:-}"; then
		return 1
	fi
	if _gh_sig_detect_truthy "${GEMINI_CLI:-}"; then
		return 0
	fi
	[[ "$(_detect_harness_from_ancestors '|gemini-cli|')" == "$_GH_SIG_HARNESS_GEMINI_CLI" ]]
	return $?
}

_harness_is_active() {
	local harness_id="$1"
	case "$harness_id" in
	opencode) _is_opencode_runtime ;;
	antigravity | antigravity-cli | antigravity-ide) _is_antigravity_runtime ;;
	claude-code) _is_claude_code_runtime ;;
	codex) _is_codex_runtime ;;
	gemini-cli) _is_gemini_cli_runtime ;;
	*) return 1 ;;
	esac
	return $?
}

# =============================================================================
# Non-OpenCode version & surface detection
# =============================================================================

_detect_antigravity_surface() {
	local app_dir_lower
	app_dir_lower=$(printf '%s' "${ANTIGRAVITY_APP_DATA_DIR:-}" | tr '[:upper:]' '[:lower:]')
	case "$app_dir_lower" in
	*/antigravity-cli | */antigravity-cli/*)
		echo "$_GH_SIG_HARNESS_ANTIGRAVITY_CLI"
		return 0
		;;
	*/antigravity-ide | */antigravity-ide/*)
		echo "antigravity-ide"
		return 0
		;;
	*/antigravity | */antigravity/*)
		echo "$_GH_SIG_HARNESS_ANTIGRAVITY"
		return 0
		;;
	esac
	if [[ -n "${ANTIGRAVITY_AGENTAPI_EXE:-}" || -n "${ANTIGRAVITY_LS_ADDRESS:-}" ]]; then
		echo "$_GH_SIG_HARNESS_ANTIGRAVITY"
		return 0
	fi
	if [[ -n "${AGY_SESSION_ID:-}" ]] || _gh_sig_detect_truthy "${AGY_CLI:-}" ||
		[[ "$(_detect_harness_from_ancestors '|antigravity-cli|antigravity|')" == "$_GH_SIG_HARNESS_ANTIGRAVITY_CLI" ]]; then
		echo "$_GH_SIG_HARNESS_ANTIGRAVITY_CLI"
		return 0
	fi
	echo "$_GH_SIG_HARNESS_ANTIGRAVITY"
	return 0
}

_antigravity_plist_version() {
	local plist_path=""
	if [[ "${ANTIGRAVITY_AGENTAPI_EXE:-}" == *.app/Contents/* ]]; then
		plist_path="${ANTIGRAVITY_AGENTAPI_EXE%%/Contents/*}/Contents/Info.plist"
	elif [[ -r "/Applications/Antigravity.app/Contents/Info.plist" ]]; then
		plist_path="/Applications/Antigravity.app/Contents/Info.plist"
	fi
	[[ -n "$plist_path" && -r "$plist_path" ]] || return 0
	local ver=""
	if command -v plutil &>/dev/null; then
		ver=$(plutil -extract CFBundleShortVersionString raw -o - "$plist_path" 2>/dev/null || echo "")
	elif command -v defaults &>/dev/null; then
		ver=$(defaults read "${plist_path%.plist}" CFBundleShortVersionString 2>/dev/null || echo "")
	fi
	_gh_sig_extract_semver "$ver"
	return 0
}

_detect_antigravity_version() {
	local surface="${1:-antigravity}"
	local ver=""
	if [[ -n "${AIDEVOPS_SIG_CLI_VERSION:-}" ]]; then
		echo "$AIDEVOPS_SIG_CLI_VERSION"
		return 0
	fi
	if [[ "$surface" == "$_GH_SIG_HARNESS_ANTIGRAVITY_CLI" ]]; then
		ver=$(_gh_sig_extract_semver "${AGY_VERSION:-${ANTIGRAVITY_VERSION:-}}")
		if [[ -z "$ver" ]] && command -v agy &>/dev/null; then
			ver=$(_gh_sig_cmd_semver agy)
		fi
		if [[ -z "$ver" && -n "${ANTIGRAVITY_LS_VERSION:-}" ]]; then
			ver=$(_gh_sig_extract_semver "$ANTIGRAVITY_LS_VERSION")
		fi
		echo "$ver"
		return 0
	fi
	ver=$(_gh_sig_extract_semver "${ANTIGRAVITY_VERSION:-${ANTIGRAVITY_LS_VERSION:-}}")
	if [[ -z "$ver" ]]; then
		ver=$(_antigravity_plist_version)
	fi
	if [[ -z "$ver" ]] && command -v antigravity &>/dev/null; then
		ver=$(_gh_sig_cmd_semver antigravity)
	fi
	echo "$ver"
	return 0
}

_detect_claude_code_version() {
	local ver=""
	ver=$(_gh_sig_extract_semver "${CLAUDE_VERSION:-}")
	if [[ -z "$ver" ]] && command -v claude &>/dev/null; then
		local raw="" first_line=""
		raw=$(claude --version 2>/dev/null || echo "")
		first_line="${raw%%$'\n'*}"
		first_line="${first_line% (Claude Code)}"
		ver=$(_gh_sig_extract_semver "$first_line")
		[[ -n "$ver" ]] || ver="$first_line"
	fi
	echo "$ver"
	return 0
}

_detect_codex_version() {
	local ver=""
	ver=$(_gh_sig_extract_semver "${CODEX_VERSION:-}")
	if [[ -z "$ver" ]] && command -v codex &>/dev/null; then
		ver=$(_gh_sig_cmd_semver codex)
	fi
	echo "$ver"
	return 0
}

_detect_gemini_cli_version() {
	local ver=""
	ver=$(_gh_sig_extract_semver "${GEMINI_CLI_VERSION:-}")
	if [[ -z "$ver" ]] && command -v gemini &>/dev/null; then
		ver=$(_gh_sig_cmd_semver gemini)
	fi
	echo "$ver"
	return 0
}

_detect_harness_version() {
	local harness_id="$1"
	case "$harness_id" in
	opencode) _detect_opencode_version ;;
	antigravity | antigravity-cli | antigravity-ide) _detect_antigravity_version "$harness_id" ;;
	claude-code) _detect_claude_code_version ;;
	codex) _detect_codex_version ;;
	gemini-cli) _detect_gemini_cli_version ;;
	aider)
		local aider_raw=""
		aider_raw=$(aider --version 2>/dev/null || echo "")
		printf '%s\n' "${aider_raw%%$'\n'*}"
		;;
	droid) _gh_sig_cmd_semver droid ;;
	kilo) _gh_sig_cmd_semver kilo ;;
	amp) _gh_sig_cmd_semver amp ;;
	*) echo "" ;;
	esac
	return 0
}

# =============================================================================
# Claude Code / env model detection (GH#17689)
# =============================================================================
# Returns model from explicit runtime model env vars, or empty string.

_detect_claude_code_model() {
	if [[ -n "${ANTHROPIC_MODEL:-}" ]]; then
		echo "$ANTHROPIC_MODEL"
		return 0
	fi
	if [[ -n "${CLAUDE_MODEL:-}" ]]; then
		echo "$CLAUDE_MODEL"
		return 0
	fi

	echo ""
	return 0
}

_detect_env_model() {
	local harness_id="${1:-}"
	case "$harness_id" in
	claude-code)
		_detect_claude_code_model
		return 0
		;;
	codex)
		echo "${CODEX_MODEL:-${OPENAI_MODEL:-}}"
		return 0
		;;
	gemini-cli)
		echo "${GEMINI_MODEL:-}"
		return 0
		;;
	antigravity | antigravity-cli | antigravity-ide)
		echo "${ANTIGRAVITY_MODEL:-${AGY_MODEL:-}}"
		return 0
		;;
	esac
	_detect_claude_code_model
	return 0
}

# =============================================================================
# Harness ID <-> display name mapping
# =============================================================================

_harness_display_name() {
	local harness_id="$1"
	case "$harness_id" in
	opencode) echo "OpenCode" ;;
	antigravity) echo "Antigravity" ;;
	antigravity-cli) echo "Antigravity CLI" ;;
	antigravity-ide) echo "Antigravity IDE" ;;
	claude-code) echo "Claude Code" ;;
	codex) echo "Codex CLI" ;;
	gemini-cli) echo "Gemini CLI" ;;
	cursor) echo "Cursor" ;;
	windsurf) echo "Windsurf" ;;
	kiro) echo "Kiro" ;;
	continue) echo "Continue" ;;
	aider) echo "Aider" ;;
	droid) echo "Factory Droid" ;;
	augment) echo "Augment" ;;
	copilot) echo "GitHub Copilot" ;;
	cody) echo "Cody" ;;
	kilo) echo "Kilo Code" ;;
	amp) echo "Amp" ;;
	goose) echo "Goose" ;;
	kimi) echo "Kimi CLI" ;;
	qwen) echo "Qwen Code" ;;
	warp) echo "Warp" ;;
	*) echo "" ;;
	esac
	return 0
}

_cli_name_to_harness_id() {
	local cli_name="$1"
	local cli_lower
	cli_lower=$(printf '%s' "$cli_name" | tr '[:upper:]' '[:lower:]')
	case "$cli_lower" in
	*opencode*) echo "$_GH_SIG_HARNESS_OPENCODE" ;;
	*antigravity*cli* | agy | *"(agy)"*) echo "$_GH_SIG_HARNESS_ANTIGRAVITY_CLI" ;;
	*antigravity*ide*) echo "antigravity-ide" ;;
	*antigravity*) echo "$_GH_SIG_HARNESS_ANTIGRAVITY" ;;
	*claude*code*) echo "$_GH_SIG_HARNESS_CLAUDE_CODE" ;;
	*codex*) echo "$_GH_SIG_HARNESS_CODEX" ;;
	*gemini*cli*) echo "$_GH_SIG_HARNESS_GEMINI_CLI" ;;
	*cursor*) echo "cursor" ;;
	*windsurf*) echo "windsurf" ;;
	*kiro*) echo "kiro" ;;
	*continue*) echo "continue" ;;
	*aider*) echo "aider" ;;
	*factory* | *droid*) echo "droid" ;;
	*augment*) echo "augment" ;;
	*copilot*) echo "copilot" ;;
	*cody*) echo "cody" ;;
	*kilo*code*) echo "kilo" ;;
	*amp*) echo "amp" ;;
	*goose*) echo "goose" ;;
	*kimi*) echo "kimi" ;;
	*qwen*) echo "qwen" ;;
	*warp*) echo "warp" ;;
	*) echo "" ;;
	esac
	return 0
}

# =============================================================================
# Multi-runtime harness & CLI auto-detection
# =============================================================================

_env_signals_opencode() {
	_gh_sig_detect_falsy "${OPENCODE:-}" && return 1
	_gh_sig_detect_truthy "${OPENCODE:-}" && return 0
	[[ -n "${OPENCODE_SESSION_ID:-}${AIDEVOPS_OPENCODE_SESSION_ID:-}" ]] && return 0
	[[ "${AIDEVOPS_OPENCODE_PROFILE:-}" == "v1" || "${AIDEVOPS_OPENCODE_PROFILE:-}" == "v2" ]]
	return $?
}

_env_signals_antigravity() {
	_gh_sig_detect_falsy "${ANTIGRAVITY_AGENT:-}" && return 1
	_gh_sig_detect_truthy "${ANTIGRAVITY_AGENT:-}" && return 0
	_gh_sig_detect_truthy "${AGY_CLI:-}" && return 0
	[[ -n "${ANTIGRAVITY_CONVERSATION_ID:-}${ANTIGRAVITY_AGENTAPI_EXE:-}${ANTIGRAVITY_LS_ADDRESS:-}${AGY_SESSION_ID:-}" ]]
	return $?
}

_env_signals_claude_code() {
	if _gh_sig_detect_truthy "${CLAUDE_CODE:-}" || _gh_sig_detect_truthy "${CLAUDECODE:-}"; then
		return 0
	fi
	_gh_sig_detect_falsy "${CLAUDE_CODE:-}" && return 1
	_gh_sig_detect_falsy "${CLAUDECODE:-}" && return 1
	_gh_sig_detect_truthy "${CLAUDE_CODE_IS_COWORK:-}" && return 0
	[[ -n "${CLAUDE_SESSION_ID:-}${CLAUDE_CODE_ENTRYPOINT:-}${CLAUDE_CODE_SSE_PORT:-}" ]]
	return $?
}

_env_signals_codex() {
	_gh_sig_detect_falsy "${CODEX_CLI:-}" && return 1
	_gh_sig_detect_truthy "${CODEX_CI:-}" && return 0
	[[ -n "${CODEX_THREAD_ID:-}${CODEX_SANDBOX:-}" ]]
	return $?
}

_collect_env_harnesses() {
	local found="|"
	local count=0
	if _env_signals_opencode; then
		found="${found}opencode|"
		count=$((count + 1))
	fi
	if _env_signals_antigravity; then
		local agy_surface
		agy_surface=$(_detect_antigravity_surface)
		found="${found}${agy_surface}|"
		count=$((count + 1))
	fi
	if _env_signals_claude_code; then
		found="${found}claude-code|"
		count=$((count + 1))
	fi
	if _env_signals_codex; then
		found="${found}codex|"
		count=$((count + 1))
	fi
	if _gh_sig_detect_truthy "${GEMINI_CLI:-}"; then
		found="${found}gemini-cli|"
		count=$((count + 1))
	fi
	printf '%s\t%s\n' "$count" "$found"
	return 0
}

_detect_secondary_env_harness() {
	case "${TERM_PROGRAM:-}" in
	cursor | windsurf | kiro)
		echo "$TERM_PROGRAM"
		return 0
		;;
	esac
	local pair="" var_name="" harness_id=""
	for pair in \
		CURSOR_SESSION:cursor CURSOR_TRACE_ID:cursor CURSOR_AGENT:cursor CURSOR_EXTENSION_HOST_ROLE:cursor \
		WINDSURF_SESSION:windsurf KIRO_SESSION:kiro CONTINUE_SESSION:continue AIDER_SESSION:aider \
		FACTORY_DROID:droid DROID_SESSION:droid AUGMENT_SESSION:augment AUGMENT_AGENT:augment \
		COPILOT_SESSION:copilot COPILOT_CLI:copilot CODY_SESSION:cody KILO_SESSION:kilo \
		AMP_SESSION:amp AMP_THREAD_ID:amp GOOSE_PROVIDER:goose KIMI_SESSION:kimi QWEN_SESSION:qwen \
		WARP_SESSION:warp; do
		var_name="${pair%%:*}"
		harness_id="${pair#*:}"
		if [[ -n "${!var_name:-}" ]]; then
			echo "$harness_id"
			return 0
		fi
	done
	echo ""
	return 0
}

_detect_harness_id() {
	local primary_info="" primary_count=0 primary_list="|"
	primary_info=$(_collect_env_harnesses)
	IFS=$'\t' read -r primary_count primary_list <<<"$primary_info"

	if [[ "$primary_count" -eq 1 ]]; then
		local single="${primary_list#|}"
		echo "${single%|}"
		return 0
	fi
	if [[ "$primary_count" -gt 1 ]]; then
		# Multiple primary harnesses in env (e.g., agy consultant inside OpenCode
		# or Claude/Codex inside an Antigravity terminal): prefer the innermost
		# matching ancestor CLI process, else fall back to deterministic priority.
		local cli_filter=""
		local candidate=""
		for candidate in opencode antigravity-cli claude-code codex gemini-cli; do
			[[ "$primary_list" == *"|${candidate}|"* ]] && cli_filter="${cli_filter}|${candidate}"
		done
		if [[ -n "$cli_filter" ]]; then
			local closest
			closest=$(_detect_harness_from_ancestors "${cli_filter}|")
			if [[ -n "$closest" ]]; then
				echo "$closest"
				return 0
			fi
		fi
		for candidate in opencode antigravity-cli antigravity antigravity-ide claude-code codex gemini-cli; do
			if [[ "$primary_list" == *"|${candidate}|"* ]]; then
				echo "$candidate"
				return 0
			fi
		done
	fi

	local secondary
	secondary=$(_detect_secondary_env_harness)
	if [[ -n "$secondary" ]]; then
		echo "$secondary"
		return 0
	fi

	_detect_harness_from_ancestors
	return 0
}

_detect_cli() {
	local harness_id="" app_name="" app_version=""
	harness_id=$(_detect_harness_id)
	if [[ -n "$harness_id" ]]; then
		app_name=$(_harness_display_name "$harness_id")
		app_version=$(_detect_harness_version "$harness_id")
	fi
	echo "${app_name}|${app_version}"
	return 0
}
