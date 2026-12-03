#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# launchd domain resolver (GH#41204)
# =============================================================================
# Single source of truth for the launchd domain that aidevops LaunchAgents are
# bootstrapped into. On a desktop login this is gui/<uid>. On a headless Mac
# (SSH-only account, no Aqua login) gui/<uid> does not exist: legacy
# `launchctl load` can still exit 0 while no job is registered in any live
# domain, so callers must probe availability and verify registration instead
# of trusting load exit codes.
#
# Usage: source "${SCRIPT_DIR}/launchd-domain-lib.sh"
#
# Environment overrides (tests, diagnostics):
#   AIDEVOPS_LAUNCHD_UID               uid used to build the domain (default id -u)
#   AIDEVOPS_LAUNCHD_DOMAIN_AVAILABLE  1/0 forces the availability probe result
#
# Part of aidevops framework: https://aidevops.sh

# Include guard
[[ -n "${_AIDEVOPS_LAUNCHD_DOMAIN_LIB_LOADED:-}" ]] && return 0
_AIDEVOPS_LAUNCHD_DOMAIN_LIB_LOADED=1

# Print the uid whose GUI domain aidevops LaunchAgents target.
launchd_domain_uid() {
	local uid="${AIDEVOPS_LAUNCHD_UID:-}"
	if [[ ! "$uid" =~ ^[0-9]+$ ]]; then
		uid=$(id -u 2>/dev/null) || uid=""
	fi
	printf '%s\n' "$uid"
	return 0
}

# Print the launchd domain target for aidevops LaunchAgents (gui/<uid>).
launchd_domain() {
	local uid
	uid=$(launchd_domain_uid)
	printf 'gui/%s\n' "$uid"
	return 0
}

# Return 0 when the GUI domain exists and can receive bootstrap requests.
launchd_domain_available() {
	case "${AIDEVOPS_LAUNCHD_DOMAIN_AVAILABLE:-}" in
	1 | true) return 0 ;;
	0 | false) return 1 ;;
	esac
	command -v launchctl >/dev/null 2>&1 || return 1
	local domain
	domain=$(launchd_domain)
	if launchctl print "$domain" >/dev/null 2>&1; then
		return 0
	fi
	return 1
}

# Return 0 when <label> is registered in the live GUI domain.
launchd_label_registered() {
	local label="$1"
	[[ -n "$label" ]] || return 1
	launchd_domain_available || return 1
	local domain
	domain=$(launchd_domain)
	if launchctl print "${domain}/${label}" >/dev/null 2>&1; then
		return 0
	fi
	return 1
}

# Run `launchctl <args...>` in the current shell, keeping its stderr in
# LAUNCHD_LAST_STDERR so callers can surface the real launchd error. Avoids a
# $(...) subshell so the command runs exactly as an uncaptured call would.
LAUNCHD_LAST_STDERR=""
launchd_run_capture() {
	local err_file="" rc=0
	LAUNCHD_LAST_STDERR=""
	err_file=$(mktemp "${TMPDIR:-/tmp}/aidevops-launchctl.XXXXXX" 2>/dev/null) || err_file=""
	if [[ -z "$err_file" ]]; then
		launchctl "$@" 2>/dev/null || rc=$?
		return "$rc"
	fi
	launchctl "$@" 2>"$err_file" || rc=$?
	LAUNCHD_LAST_STDERR=$(<"$err_file") || LAUNCHD_LAST_STDERR=""
	rm -f "$err_file"
	return "$rc"
}

# One-line reason used by status output when the GUI domain is missing.
launchd_domain_unavailable_reason() {
	local uid
	uid=$(launchd_domain_uid)
	printf 'no launchd GUI domain for uid %s\n' "$uid"
	return 0
}

# Multi-line operator advisory, parallel to the Linux linger advisory.
launchd_domain_advisory() {
	local domain
	domain=$(launchd_domain)
	printf '%s\n' \
		"launchd domain ${domain} is unavailable: this macOS account has no GUI (Aqua) login session." \
		"aidevops LaunchAgents (auto-update, repo sync, pulse, DB maintenance) cannot run until it exists." \
		"Fix: log in to this account once at the console or via Screen Sharing (enable automatic login" \
		"for an always-on headless Mac), then re-run: aidevops update" \
		"Headless system-domain LaunchDaemon support is tracked separately (GH#41204 follow-up)."
	return 0
}
