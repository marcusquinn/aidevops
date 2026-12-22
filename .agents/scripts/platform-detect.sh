#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# platform-detect.sh — OS/platform detection and abstraction layer
#
# Usage (source this file):
#   source "$(dirname "${BASH_SOURCE[0]}")/platform-detect.sh"
#   echo "$AIDEVOPS_PLATFORM"   # macos | linux | wsl2 | windows-native
#   echo "$AIDEVOPS_SCHEDULER"  # launchd | systemd | cron
#
# Exported variables:
#   AIDEVOPS_PLATFORM         — macos | linux | wsl2 | windows-native
#   AIDEVOPS_SCHEDULER        — launchd | systemd | cron (effective backend)
#   AIDEVOPS_SCHEDULER_DETECTED — backend detected from the host, ignoring any override
#   AIDEVOPS_CLIPBOARD_COPY   — command to copy stdin to clipboard
#   AIDEVOPS_CLIPBOARD_PASTE  — command to paste clipboard to stdout
#   AIDEVOPS_OPEN_CMD         — command to open a URL or file
#   AIDEVOPS_FILE_SEARCH      — preferred file search command
#   AIDEVOPS_PKG_INSTALL      — package install command prefix (e.g. "brew install")
#
# Function available to sourcing callers:
#   aidevops_systemd_host     — returns 0 when the host's init system is systemd
#                               (/run/systemd/system exists; same check as sd_booted)
#   aidevops_scheduler_backend — prints the effective backend (honours AIDEVOPS_SCHEDULER)
#   aidevops_use_systemd      — returns 0 when the effective backend is systemd
#   aidevops_host_fact_resolve_shellcheck — prints the real compiled shellcheck path (read-only)
#   aidevops_host_fact_resolve_node       — prints a usable host/project node path (read-only)
#   aidevops_host_fact_resolve_native     — prints the first PATH candidate for <cmd> that is not an aidevops shim
#   aidevops_host_fact_is_nix_managed     — returns 0 when <cmd> resolves into /nix/store/
#   aidevops_host_fact_list               — prints the owned host-fact identifiers
#
# AIDEVOPS_SCHEDULER override (Linux): an explicit value set before sourcing
# survives detection. "cron" is honoured on a systemd host; "systemd" on a
# non-systemd host and unknown values are refused with a stderr diagnostic and the
# host backend is used. Other platforms have one backend and ignore the override
# with a diagnostic. See reference/platform-support.md "Scheduler override".
# Set AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 when sourcing to load functions without
# running detection or overwriting the caller's AIDEVOPS_* variables/overrides.
#
# Part of t1748: Linux/WSL2 platform support

# Shell safety baseline (guard against sourcing in strict-mode scripts)
# shellcheck disable=SC2034  # Variables are used by callers

_detect_linux_platform() {
	# Distinguish WSL2 from native Linux
	if grep -qi 'microsoft\|wsl' /proc/version 2>/dev/null; then
		AIDEVOPS_PLATFORM="wsl2"
	else
		AIDEVOPS_PLATFORM="linux"
	fi
	return 0
}

# Return 0 when this host runs systemd as its init system.
# Mirrors sd_booted(3): checks that /run/systemd/system exists (created very
# early in boot). Deliberately NOT `systemctl --user status` — its exit code is
# unstable (observed SIGPIPE/141 on a healthy user manager) and one failure must
# not switch the backend to cron, which may not exist on the host. Also NOT
# `systemctl is-system-running`, which returns non-zero when any unit failed.
aidevops_systemd_host() {
	[[ "$(uname -s 2>/dev/null)" == "Linux" ]] || return 1
	[[ -d /run/systemd/system ]] || return 1
	return 0
}

_detect_linux_scheduler() {
	# Scheduler: systemd user services on a systemd host; cron only without one.
	# This is pure host detection; an operator override is applied afterwards by
	# _aidevops_apply_scheduler_override (and aidevops_scheduler_backend).
	if aidevops_systemd_host; then
		AIDEVOPS_SCHEDULER="systemd"
	else
		AIDEVOPS_SCHEDULER="cron"
	fi
	return 0
}

# Resolve the Linux scheduler backend from an optional operator request.
# Single resolution point for AIDEVOPS_SCHEDULER (GH#41262):
#   - empty or equal to the host's backend: the host backend
#   - "cron" on a systemd host: honoured (cron may be absent; installers must
#     say so — this never installs or probes anything)
#   - "systemd" on a non-systemd host, or any other value: refused with a reason,
#     the host backend is used
# Sets _AIDEVOPS_SCHEDULER_RESOLVED (systemd|cron) and _AIDEVOPS_SCHEDULER_REFUSAL
# (empty unless a request was refused). Never touches AIDEVOPS_* variables.
# Args: $1=requested backend (may be empty)
_aidevops_resolve_linux_scheduler() {
	local requested="${1:-}"
	local detected=cron
	aidevops_systemd_host && detected=systemd
	_AIDEVOPS_SCHEDULER_RESOLVED="$detected"
	_AIDEVOPS_SCHEDULER_REFUSAL=""
	case "$requested" in
	"" | "$detected") ;;
	cron)
		_AIDEVOPS_SCHEDULER_RESOLVED=cron
		;;
	systemd)
		_AIDEVOPS_SCHEDULER_REFUSAL="AIDEVOPS_SCHEDULER=systemd ignored: this host is not booted with systemd (/run/systemd/system is missing); using ${detected}"
		;;
	*)
		_AIDEVOPS_SCHEDULER_REFUSAL="AIDEVOPS_SCHEDULER=${requested} ignored: unsupported on Linux (use systemd or cron); using ${detected}"
		;;
	esac
	return 0
}

# Print a refused-override diagnostic once per process (stderr).
_aidevops_warn_scheduler_refusal() {
	[[ -n "${_AIDEVOPS_SCHEDULER_REFUSAL:-}" ]] || return 0
	[[ "${_AIDEVOPS_SCHEDULER_REFUSAL_WARNED:-}" != "$_AIDEVOPS_SCHEDULER_REFUSAL" ]] || return 0
	_AIDEVOPS_SCHEDULER_REFUSAL_WARNED="$_AIDEVOPS_SCHEDULER_REFUSAL"
	printf '[platform-detect] %s\n' "$_AIDEVOPS_SCHEDULER_REFUSAL" >&2
	return 0
}

# Effective scheduler backend for install/enable decisions.
# Prints launchd (macOS), systemd|cron (Linux, honouring AIDEVOPS_SCHEDULER per
# _aidevops_resolve_linux_scheduler), or cron (other platforms).
aidevops_scheduler_backend() {
	case "$(uname -s 2>/dev/null)" in
	Darwin)
		printf 'launchd\n'
		;;
	Linux)
		_aidevops_resolve_linux_scheduler "${AIDEVOPS_SCHEDULER:-}"
		_aidevops_warn_scheduler_refusal
		printf '%s\n' "$_AIDEVOPS_SCHEDULER_RESOLVED"
		;;
	*)
		printf 'cron\n'
		;;
	esac
	return 0
}

# Return 0 when the effective backend is systemd user timers. Unlike
# aidevops_systemd_host this honours an explicit AIDEVOPS_SCHEDULER=cron, so use
# it for install/enable decisions and use aidevops_systemd_host for removal and
# migration work that must follow what the host actually runs.
aidevops_use_systemd() {
	[[ "$(uname -s 2>/dev/null)" == "Linux" ]] || return 1
	_aidevops_resolve_linux_scheduler "${AIDEVOPS_SCHEDULER:-}"
	_aidevops_warn_scheduler_refusal
	[[ "$_AIDEVOPS_SCHEDULER_RESOLVED" == systemd ]] || return 1
	return 0
}

# Remove a systemd user timer/service pair when its unit files exist; no-op
# otherwise. Call after installing a cron entry so a timer left by an earlier
# backend choice cannot run beside it (one active backend, GH#41262).
# Args: $1=unit name without .timer/.service suffix
aidevops_systemd_timer_remove() {
	local unit="$1"
	local unit_dir="${HOME}/.config/systemd/user"
	[[ -e "${unit_dir}/${unit}.timer" || -e "${unit_dir}/${unit}.service" ]] || return 0
	if aidevops_systemd_host && command -v systemctl >/dev/null 2>&1; then
		systemctl --user disable --now "${unit}.timer" >/dev/null 2>&1 || true
	fi
	rm -f "${unit_dir}/${unit}.timer" "${unit_dir}/${unit}.service"
	if aidevops_systemd_host && command -v systemctl >/dev/null 2>&1; then
		systemctl --user daemon-reload >/dev/null 2>&1 || true
	fi
	return 0
}

# Restart a systemd user timer that is active but has no future trigger
# (SubState=elapsed, `Trigger: n/a`). A past OnBootSec plus an OnUnitActiveSec
# with no service activation in the current manager leaves it idle forever;
# restarting re-arms OnActiveSec (GH#41903). Waiting/running timers are left
# alone, so this is safe to call after every install or unit refresh.
# Args: $1=timer unit name including the .timer suffix
aidevops_systemd_rearm_timer() {
	local timer="$1"
	local sub_state=""
	sub_state=$(systemctl --user show "$timer" --property=SubState --value 2>/dev/null) || return 0
	[[ "$sub_state" == elapsed ]] || return 0
	systemctl --user restart "$timer" >/dev/null 2>&1 || return 1
	return 0
}

# Apply an explicit AIDEVOPS_SCHEDULER captured before detection ran, so that
# sourcing never discards the operator's choice. Detection is still reported in
# AIDEVOPS_SCHEDULER_DETECTED. Platforms other than Linux have one backend and
# keep their detected value (the request is reported, not applied).
# Args: $1=requested backend (may be empty)
_aidevops_apply_scheduler_override() {
	local requested="${1:-}"
	[[ -n "$requested" && "$requested" != "$AIDEVOPS_SCHEDULER" ]] || return 0
	if [[ "$AIDEVOPS_PLATFORM" == "linux" || "$AIDEVOPS_PLATFORM" == "wsl2" ]]; then
		_aidevops_resolve_linux_scheduler "$requested"
		AIDEVOPS_SCHEDULER="$_AIDEVOPS_SCHEDULER_RESOLVED"
		_aidevops_warn_scheduler_refusal
		return 0
	fi
	printf '[platform-detect] AIDEVOPS_SCHEDULER=%s ignored: only Linux hosts support a scheduler override; using %s\n' \
		"$requested" "$AIDEVOPS_SCHEDULER" >&2
	return 0
}

_detect_linux_clipboard() {
	# Clipboard: prefer xclip, then xsel, then wl-copy (Wayland), then clip.exe (WSL2)
	# Uses early-return pattern to avoid elif chains (reduces awk nesting depth count)
	AIDEVOPS_CLIPBOARD_COPY=""
	AIDEVOPS_CLIPBOARD_PASTE=""
	if command -v xclip >/dev/null 2>&1; then
		AIDEVOPS_CLIPBOARD_COPY="xclip -selection clipboard"
		AIDEVOPS_CLIPBOARD_PASTE="xclip -selection clipboard -o"
		return 0
	fi
	if command -v xsel >/dev/null 2>&1; then
		AIDEVOPS_CLIPBOARD_COPY="xsel --clipboard --input"
		AIDEVOPS_CLIPBOARD_PASTE="xsel --clipboard --output"
		return 0
	fi
	if command -v wl-copy >/dev/null 2>&1; then
		AIDEVOPS_CLIPBOARD_COPY="wl-copy"
		AIDEVOPS_CLIPBOARD_PASTE="wl-paste"
		return 0
	fi
	if [[ "$AIDEVOPS_PLATFORM" == "wsl2" ]] && command -v clip.exe >/dev/null 2>&1; then
		AIDEVOPS_CLIPBOARD_COPY="clip.exe"
		AIDEVOPS_CLIPBOARD_PASTE="powershell.exe -c Get-Clipboard"
		return 0
	fi
	return 0
}

_detect_linux_open_cmd() {
	# Open URL/file: prefer xdg-open, then wslview (WSL2 bridge)
	AIDEVOPS_OPEN_CMD=""
	if command -v xdg-open >/dev/null 2>&1; then
		AIDEVOPS_OPEN_CMD="xdg-open"
		return 0
	fi
	if [[ "$AIDEVOPS_PLATFORM" == "wsl2" ]] && command -v wslview >/dev/null 2>&1; then
		AIDEVOPS_OPEN_CMD="wslview"
		return 0
	fi
	return 0
}

_detect_linux_file_search() {
	# File search: prefer fd, then locate, then find
	AIDEVOPS_FILE_SEARCH="find"
	if command -v fd >/dev/null 2>&1; then
		AIDEVOPS_FILE_SEARCH="fd"
		return 0
	fi
	if command -v locate >/dev/null 2>&1; then
		AIDEVOPS_FILE_SEARCH="locate"
		return 0
	fi
	return 0
}

_detect_linux_pkg_manager() {
	# Package manager — early-return pattern to avoid elif chains
	AIDEVOPS_PKG_INSTALL=""
	if command -v apt-get >/dev/null 2>&1; then
		AIDEVOPS_PKG_INSTALL="sudo apt-get install -y"
		return 0
	fi
	if command -v brew >/dev/null 2>&1; then
		AIDEVOPS_PKG_INSTALL="brew install"
		return 0
	fi
	if command -v dnf >/dev/null 2>&1; then
		AIDEVOPS_PKG_INSTALL="sudo dnf install -y"
		return 0
	fi
	if command -v pacman >/dev/null 2>&1; then
		AIDEVOPS_PKG_INSTALL="sudo pacman -S --noconfirm"
		return 0
	fi
	if command -v apk >/dev/null 2>&1; then
		AIDEVOPS_PKG_INSTALL="sudo apk add"
		return 0
	fi
	return 0
}

_detect_macos() {
	AIDEVOPS_PLATFORM="macos"
	AIDEVOPS_SCHEDULER="launchd"
	AIDEVOPS_CLIPBOARD_COPY="pbcopy"
	AIDEVOPS_CLIPBOARD_PASTE="pbpaste"
	AIDEVOPS_OPEN_CMD="open"
	AIDEVOPS_FILE_SEARCH="mdfind"
	AIDEVOPS_PKG_INSTALL="brew install"
	return 0
}

_detect_windows() {
	AIDEVOPS_PLATFORM="windows-native"
	AIDEVOPS_SCHEDULER="cron"
	AIDEVOPS_CLIPBOARD_COPY="clip"
	AIDEVOPS_CLIPBOARD_PASTE="powershell -c Get-Clipboard"
	AIDEVOPS_OPEN_CMD="start"
	AIDEVOPS_FILE_SEARCH="find"
	AIDEVOPS_PKG_INSTALL=""
	return 0
}

_detect_unknown() {
	AIDEVOPS_PLATFORM="unknown"
	AIDEVOPS_SCHEDULER="cron"
	AIDEVOPS_CLIPBOARD_COPY=""
	AIDEVOPS_CLIPBOARD_PASTE=""
	AIDEVOPS_OPEN_CMD=""
	AIDEVOPS_FILE_SEARCH="find"
	AIDEVOPS_PKG_INSTALL=""
	return 0
}

_aidevops_detect_platform() {
	local _kernel
	_kernel="$(uname -s 2>/dev/null || echo "unknown")"
	# Capture an explicit operator choice before detection assigns the variable
	local _requested_scheduler="${AIDEVOPS_SCHEDULER:-}"

	case "$_kernel" in
	Darwin)
		_detect_macos
		;;
	Linux)
		_detect_linux_platform
		_detect_linux_scheduler
		_detect_linux_clipboard
		_detect_linux_open_cmd
		_detect_linux_file_search
		_detect_linux_pkg_manager
		;;
	MINGW* | MSYS* | CYGWIN*)
		_detect_windows
		;;
	*)
		_detect_unknown
		;;
	esac

	# Record the detected value so consumers can tell detection from an explicit
	# override, then re-apply the operator's choice (GH#41262)
	AIDEVOPS_SCHEDULER_DETECTED="$AIDEVOPS_SCHEDULER"
	_aidevops_apply_scheduler_override "$_requested_scheduler"
	export AIDEVOPS_PLATFORM AIDEVOPS_SCHEDULER AIDEVOPS_SCHEDULER_DETECTED
	export AIDEVOPS_CLIPBOARD_COPY AIDEVOPS_CLIPBOARD_PASTE
	export AIDEVOPS_OPEN_CMD AIDEVOPS_FILE_SEARCH AIDEVOPS_PKG_INSTALL
	return 0
}

# Run detection immediately unless the caller only needs the shared functions.
if [[ "${AIDEVOPS_PLATFORM_LIBRARY_ONLY:-0}" != "1" ]]; then
	_aidevops_detect_platform
fi

# Clipboard helper: copy stdin to clipboard (platform-agnostic)
# Usage: echo "text" | aidevops_clipboard_copy
# Returns 0 on success, 1 if no clipboard tool available
aidevops_clipboard_copy() {
	if [[ -z "$AIDEVOPS_CLIPBOARD_COPY" ]]; then
		return 1
	fi
	# shellcheck disable=SC2086  # intentional word splitting for multi-word commands
	$AIDEVOPS_CLIPBOARD_COPY
	return $?
}

# Clipboard helper: paste clipboard to stdout (platform-agnostic)
# Usage: aidevops_clipboard_paste
# Returns 0 on success, 1 if no clipboard tool available
aidevops_clipboard_paste() {
	if [[ -z "$AIDEVOPS_CLIPBOARD_PASTE" ]]; then
		return 1
	fi
	# shellcheck disable=SC2086  # intentional word splitting for multi-word commands
	$AIDEVOPS_CLIPBOARD_PASTE
	return $?
}

# Open a URL or file (platform-agnostic)
# Usage: aidevops_open "https://example.com"
# Returns 0 on success, 1 if no open command available
aidevops_open() {
	local target="$1"
	if [[ -z "$AIDEVOPS_OPEN_CMD" ]]; then
		return 1
	fi
	# shellcheck disable=SC2086  # intentional word splitting for multi-word commands
	$AIDEVOPS_OPEN_CMD "$target"
	return $?
}

# ---------------------------------------------------------------------------
# Host facts — read-only binary & ownership resolvers (GH#41327 / t19515)
# ---------------------------------------------------------------------------
# platform-detect.sh owns read-only host facts: platform, scheduler backend,
# systemd host gate, and host binary resolution for shellcheck and node.
# Never installs, upgrades, or repairs; emits a named refusal on stderr when a
# requested fact cannot be resolved instead of falling back silently.

_aidevops_host_fact_canonical_path() {
	local target="$1"
	[[ -n "$target" ]] || return 1
	readlink -f "$target" 2>/dev/null || realpath "$target" 2>/dev/null || printf '%s\n' "$target"
	return 0
}

_aidevops_host_fact_is_script() {
	local candidate="$1"
	local header=""
	[[ -r "$candidate" ]] || return 1
	IFS= read -r -n 2 header <"$candidate" 2>/dev/null || [[ -n "$header" ]] || return 1
	[[ "$header" == "#!" ]]
	return $?
}

# Resolve the real compiled shellcheck binary, skipping wrapper copies and
# shims (GH#41235, GH#41249, GH#41327). Read-only: prints path or refuses with
# a diagnostic on stderr and returns 1.
aidevops_host_fact_resolve_shellcheck() {
	local candidate="" resolved="" dir=""
	local real_env="${SHELLCHECK_REAL_PATH:-}"
	if [[ -n "$real_env" && -x "$real_env" ]]; then
		_aidevops_host_fact_canonical_path "$real_env"
		return 0
	fi
	# If PATH's shellcheck is the aidevops shim/wrapper, ask it first so
	# shim-adjacent shellcheck.real is honoured consistently.
	local path_sc=""
	path_sc=$(command -v shellcheck 2>/dev/null || true)
	if [[ -n "$path_sc" && -x "$path_sc" ]]; then
		resolved=$(_aidevops_host_fact_canonical_path "$path_sc")
		if [[ "$resolved" == */shellcheck-wrapper.sh && -f "$resolved" ]]; then
			candidate=$(bash "$path_sc" --print-real-path 2>/dev/null || true)
			if [[ -n "$candidate" && -x "$candidate" ]]; then
				_aidevops_host_fact_canonical_path "$candidate"
				return 0
			fi
		elif ! _aidevops_host_fact_is_script "$path_sc"; then
			printf '%s\n' "$resolved"
			return 0
		fi
	fi
	if [[ "${AIDEVOPS_HOST_FACT_NO_FALLBACK_PATHS:-0}" != "1" ]]; then
		for candidate in /opt/homebrew/bin/shellcheck.real /usr/local/bin/shellcheck.real /usr/bin/shellcheck.real; do
			if [[ -x "$candidate" ]] && ! _aidevops_host_fact_is_script "$candidate"; then
				_aidevops_host_fact_canonical_path "$candidate"
				return 0
			fi
		done
	fi
	while IFS= read -r -d ':' dir || [[ -n "$dir" ]]; do
		dir="${dir%$'\n'}"
		[[ -n "$dir" ]] || continue
		candidate="${dir}/shellcheck"
		if [[ -x "$candidate" ]] && ! _aidevops_host_fact_is_script "$candidate"; then
			_aidevops_host_fact_canonical_path "$candidate"
			return 0
		fi
	done <<<"${PATH:-}"
	if [[ "${AIDEVOPS_HOST_FACT_NO_FALLBACK_PATHS:-0}" != "1" ]]; then
		for candidate in /opt/homebrew/bin/shellcheck /usr/local/bin/shellcheck /usr/bin/shellcheck \
			/opt/homebrew/opt/shellcheck/bin/shellcheck /usr/local/opt/shellcheck/bin/shellcheck; do
			if [[ -x "$candidate" ]] && ! _aidevops_host_fact_is_script "$candidate"; then
				_aidevops_host_fact_canonical_path "$candidate"
				return 0
			fi
		done
	fi
	printf '[platform-detect] host-fact binary:shellcheck unresolved: no compiled shellcheck binary found in SHELLCHECK_REAL_PATH, PATH, or standard Homebrew/system locations\n' >&2
	return 1
}

# Resolve a usable host or project Node binary without installing or mutating
# anything (GH#41327). Optional $1=project_dir delegates to project-node-runtime.sh
# when available so repo version pins (.nvmrc/.node-version/engines.node) are
# honoured; otherwise checks PATH and standard Homebrew/nvm/volta/fnm locations.
aidevops_host_fact_resolve_node() {
	local project_dir="${1:-}"
	local candidate="" bin_dir="" self_dir=""
	if [[ -n "$project_dir" && -d "$project_dir" ]]; then
		self_dir="${BASH_SOURCE[0]%/*}"
		[[ "$self_dir" == "${BASH_SOURCE[0]}" ]] && self_dir="."
		if [[ -r "${self_dir}/project-node-runtime.sh" ]]; then
			# shellcheck source=project-node-runtime.sh
			source "${self_dir}/project-node-runtime.sh"
			if declare -F _project_node_bin >/dev/null 2>&1; then
				if bin_dir=$(AIDEVOPS_NODE_INSTALL=none _project_node_bin "$project_dir" 2>/dev/null) && [[ -n "$bin_dir" && -x "${bin_dir}/node" ]]; then
					printf '%s\n' "${bin_dir}/node"
					return 0
				fi
			fi
		fi
	fi
	candidate=$(command -v node 2>/dev/null || true)
	if [[ -n "$candidate" && -x "$candidate" ]]; then
		_aidevops_host_fact_canonical_path "$candidate"
		return 0
	fi
	if [[ "${AIDEVOPS_HOST_FACT_NO_FALLBACK_PATHS:-0}" != "1" ]]; then
		for candidate in /opt/homebrew/bin/node /usr/local/bin/node /usr/bin/node \
			/opt/homebrew/opt/node/bin/node /usr/local/opt/node/bin/node \
			"${HOME:-}/.volta/bin/node" "${HOME:-}/.local/share/fnm/current/bin/node"; do
			if [[ -x "$candidate" ]]; then
				_aidevops_host_fact_canonical_path "$candidate"
				return 0
			fi
		done
		if [[ -d "${HOME:-}/.nvm/versions/node" ]]; then
			candidate=$(find "${HOME}/.nvm/versions/node" -maxdepth 3 -path '*/bin/node' -type f 2>/dev/null | sort -r | head -n 1 || true)
			if [[ -n "$candidate" && -x "$candidate" ]]; then
				_aidevops_host_fact_canonical_path "$candidate"
				return 0
			fi
		fi
	fi
	printf '[platform-detect] host-fact binary:node unresolved: no node binary found in PATH or standard Homebrew/nvm/volta/fnm locations\n' >&2
	return 1
}

# Print the first canonical PATH candidate for <cmd> that is not an aidevops
# PATH shim. A shim is any executable whose canonical directory also holds
# platform-detect.sh (deployed runtime bundles and older hot-deploy generations).
# Read-only; returns 1 when no native candidate exists.
aidevops_host_fact_resolve_native() {
	local cmd="$1"
	local path_dir="" candidate="" real="" real_dir=""
	[[ -n "$cmd" ]] || return 1
	local IFS=:
	for path_dir in $PATH; do
		[[ -n "$path_dir" ]] || path_dir="."
		candidate="${path_dir}/${cmd}"
		[[ -f "$candidate" && -x "$candidate" ]] || continue
		real=$(_aidevops_host_fact_canonical_path "$candidate") || continue
		[[ "$real" == /* ]] || continue
		real_dir="${real%/*}"
		[[ -f "${real_dir}/platform-detect.sh" ]] && continue
		printf '%s\n' "$real"
		return 0
	done
	return 1
}

# Return 0 when <cmd> resolves into /nix/store/ (including through the aidevops
# ShellCheck shim, GH#41249 / GH#41327). Read-only host fact.
aidevops_host_fact_is_nix_managed() {
	local cmd="$1"
	local resolved=""
	[[ -n "$cmd" ]] || return 1
	if [[ "$cmd" == "shellcheck" ]]; then
		resolved=$(aidevops_host_fact_resolve_shellcheck 2>/dev/null) || return 1
	else
		resolved=$(aidevops_host_fact_resolve_native "$cmd") || return 1
	fi
	[[ "$resolved" == /nix/store/* ]]
	return $?
}

# Print the canonical list of host facts owned by platform-detect.sh.
aidevops_host_fact_list() {
	printf '%s\n' platform scheduler_backend systemd_host binary:node binary:shellcheck
	return 0
}

# When run directly (not sourced), print detected platform info
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	echo "AIDEVOPS_PLATFORM=$AIDEVOPS_PLATFORM"
	echo "AIDEVOPS_SCHEDULER=$AIDEVOPS_SCHEDULER"
	echo "AIDEVOPS_CLIPBOARD_COPY=$AIDEVOPS_CLIPBOARD_COPY"
	echo "AIDEVOPS_CLIPBOARD_PASTE=$AIDEVOPS_CLIPBOARD_PASTE"
	echo "AIDEVOPS_OPEN_CMD=$AIDEVOPS_OPEN_CMD"
	echo "AIDEVOPS_FILE_SEARCH=$AIDEVOPS_FILE_SEARCH"
	echo "AIDEVOPS_PKG_INSTALL=$AIDEVOPS_PKG_INSTALL"
fi
