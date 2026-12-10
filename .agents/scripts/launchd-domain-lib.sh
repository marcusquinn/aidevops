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
		"Headless alternative (opt-in, needs sudo): install the schedulers as system LaunchDaemons that run" \
		"as this user: AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=1 aidevops update (or answer yes when prompted)."
	return 0
}

# =============================================================================
# Headless system-domain LaunchDaemon twins (GH#41252)
# =============================================================================
# When gui/<uid> is unavailable, an opted-in operator gets each scheduler as a
# system-domain LaunchDaemon with an account-scoped label (<label>.<user>) and
# UserName=<user>, written root-owned to /Library/LaunchDaemons. The daemon
# "twin" replaces the LaunchAgent: while a twin is installed no LaunchAgent
# plist is kept, so a job can never run twice, and multiple macOS accounts on
# the same host never collide. sudo is only ever invoked after explicit opt-in:
#   AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=1   explicit non-interactive opt-in
#   AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=0   explicit refusal (no prompt)
#   unset + interactive terminal          one confirmation prompt per run
# Other overrides (tests): AIDEVOPS_LAUNCHD_DAEMON_DIR, AIDEVOPS_LAUNCHD_DAEMON_USER.

_LAUNCHD_HEADLESS_OPTIN=""
LAUNCHD_DAEMON_LAST_ERROR=""

# Print a message through the setup print_* helpers when loaded, else stderr.
_launchd_daemon_say() {
	local level="$1"
	local message="$2"
	if declare -F "print_${level}" >/dev/null 2>&1; then
		"print_${level}" "$message"
	else
		printf '%s\n' "$message" >&2
	fi
	return 0
}

# Directory holding system LaunchDaemon plists.
launchd_daemon_dir() {
	printf '%s\n' "${AIDEVOPS_LAUNCHD_DAEMON_DIR:-/Library/LaunchDaemons}"
	return 0
}

# Print the account the daemon twin runs as.
launchd_daemon_user() {
	local user="${AIDEVOPS_LAUNCHD_DAEMON_USER:-}"
	if [[ -z "$user" ]]; then
		user=$(id -un 2>/dev/null) || user=""
	fi
	printf '%s\n' "$user"
	return 0
}

# Print the account-scoped daemon twin label for <label> (<label>.<user>).
# Scoping by account prevents multiple macOS accounts on the same host from
# colliding on /Library/LaunchDaemons plists or system/<label> targets.
launchd_daemon_label() {
	local label="$1"
	local user="" slug=""
	[[ -n "$label" ]] || return 1
	user=$(launchd_daemon_user)
	[[ -n "$user" ]] || return 1
	slug=$(printf '%s' "$user" | tr -cs 'A-Za-z0-9._-' '-' | sed -e 's/^-//' -e 's/-$//')
	[[ -n "$slug" ]] || return 1
	printf '%s.%s\n' "$label" "$slug"
	return 0
}

# Print the daemon twin plist path for <label>.
launchd_daemon_plist_path() {
	local label="$1"
	local daemon_label=""
	daemon_label=$(launchd_daemon_label "$label") || return 1
	printf '%s/%s.plist\n' "$(launchd_daemon_dir)" "$daemon_label"
	return 0
}

# Print the account recorded in an installed daemon twin plist.
launchd_daemon_twin_user() {
	local label="$1"
	local plist content rest
	plist=$(launchd_daemon_plist_path "$label") || return 1
	[[ -r "$plist" ]] || return 1
	content=$(<"$plist") || return 1
	[[ "$content" == *"<key>UserName</key>"* ]] || return 1
	rest="${content#*<key>UserName</key>}"
	rest="${rest#*<string>}"
	printf '%s\n' "${rest%%</string>*}"
	return 0
}

# Return 0 when the daemon twin plist for <label> exists and belongs to the
# current account (<key>UserName</key> matches launchd_daemon_user).
launchd_daemon_twin_owned() {
	local label="$1"
	local expected_user="" actual_user=""
	[[ -n "$label" ]] || return 1
	expected_user=$(launchd_daemon_user)
	[[ -n "$expected_user" ]] || return 1
	actual_user=$(launchd_daemon_twin_user "$label") || return 1
	[[ "$actual_user" == "$expected_user" ]]
	return $?
}

# Return 0 when the current account's daemon twin plist for <label> is installed.
launchd_daemon_twin_installed() {
	local label="$1"
	[[ -n "$label" ]] || return 1
	launchd_daemon_twin_owned "$label"
	return $?
}

# Print the system-domain launchd target for <label>.
launchd_daemon_target() {
	local label="$1"
	local daemon_label=""
	daemon_label=$(launchd_daemon_label "$label") || return 1
	printf 'system/%s\n' "$daemon_label"
	return 0
}

# Return 0 when the current account's daemon twin for <label> is registered in
# the system launchd domain.
launchd_daemon_registered() {
	local label="$1"
	local target="" plist=""
	[[ -n "$label" ]] || return 1
	command -v launchctl >/dev/null 2>&1 || return 1
	target=$(launchd_daemon_target "$label") || return 1
	plist=$(launchd_daemon_plist_path "$label") || return 1
	if [[ -f "$plist" ]] && ! launchd_daemon_twin_owned "$label"; then
		return 1
	fi
	if launchctl print "$target" >/dev/null 2>&1; then
		return 0
	fi
	return 1
}

# Return 0 when <label> runs in the GUI domain or as a system daemon twin.
launchd_label_active() {
	local label="$1"
	launchd_label_registered "$label" && return 0
	launchd_daemon_registered "$label" && return 0
	return 1
}

# Print the status-line text for a registered daemon twin.
launchd_daemon_status_text() {
	local label="$1"
	local user=""
	user=$(launchd_daemon_twin_user "$label") || user=""
	printf 'running (system LaunchDaemon as %s)\n' "${user:-unknown}"
	return 0
}

# Return 0 when the operator opted in to headless system LaunchDaemons.
# Asks at most once per process, and only on an interactive terminal.
launchd_headless_daemons_enabled() {
	case "${AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS:-}" in
	1 | true | yes) return 0 ;;
	0 | false | no) return 1 ;;
	esac
	case "$_LAUNCHD_HEADLESS_OPTIN" in
	1) return 0 ;;
	0) return 1 ;;
	esac
	if [[ "${NON_INTERACTIVE:-}" == "true" ]] || [[ ! -t 0 ]] || [[ ! -t 1 ]]; then
		_LAUNCHD_HEADLESS_OPTIN=0
		return 1
	fi
	local user answer=""
	user=$(launchd_daemon_user)
	printf '\n%s\n' "This Mac account has no GUI login session, so LaunchAgents cannot run." >&2
	printf '%s\n' "aidevops can install its schedulers as system LaunchDaemons that run as '${user}'." >&2
	printf '%s\n' "This writes root-owned plists to $(launchd_daemon_dir) and requires sudo." >&2
	if declare -F setup_prompt >/dev/null 2>&1; then
		setup_prompt answer "Install headless system LaunchDaemons? [y/N]: " "N"
	else
		read -r -p "Install headless system LaunchDaemons? [y/N]: " answer || answer=""
	fi
	# Export the answer so scheduler helper subprocesses (repo-sync, DB
	# maintenance) started by this setup run follow the same decision.
	if [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]; then
		_LAUNCHD_HEADLESS_OPTIN=1
		export AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=1
		return 0
	fi
	_LAUNCHD_HEADLESS_OPTIN=0
	export AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=0
	return 1
}

# Return 0 when removing a daemon twin may call sudo: an explicit opt-in flag,
# or an operator running the disable command at a terminal. Never otherwise.
launchd_daemon_sudo_permitted() {
	case "${AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS:-}" in
	1 | true | yes) return 0 ;;
	0 | false | no) return 1 ;;
	esac
	[[ "${NON_INTERACTIVE:-}" != "true" ]] && [[ -t 0 ]] && [[ -t 1 ]]
	return $?
}

# Run a command as root. Without a terminal use `sudo -n` so a missing
# credential fails fast instead of hanging.
_launchd_daemon_sudo() {
	if [[ -t 0 ]]; then
		sudo "$@"
	else
		sudo -n "$@"
	fi
	return $?
}

# Return 0 when <label> should be managed as a daemon twin: a twin is already
# installed, or the GUI domain is missing and the operator opted in.
launchd_daemon_mode() {
	local label="$1"
	[[ "$(uname -s 2>/dev/null)" == "Darwin" || -n "${AIDEVOPS_LAUNCHD_DAEMON_DIR:-}" ]] || return 1
	if launchd_daemon_twin_installed "$label"; then
		return 0
	fi
	launchd_domain_available && return 1
	launchd_headless_daemons_enabled
	return $?
}

_launchd_xml_escape() {
	local value="$1"
	printf '%s' "$value" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
	return 0
}

# Render a LaunchAgent plist file as its daemon twin on stdout: optional
# account-scoped Label rewrite, plus UserName, a full service PATH and HOME.
# Args: $1=agent plist file, $2=user, $3=home dir, $4=service PATH, $5=daemon label (optional)
launchd_daemon_render_plist() {
	local src="$1"
	local user="$2"
	local home="$3"
	local svc_path="$4"
	local daemon_label="${5:-}"
	[[ -r "$src" && -n "$user" && -n "$home" && -n "$svc_path" ]] || return 1
	if grep -qF '<key>UserName</key>' "$src"; then
		return 1
	fi
	local has_env=0 has_path=0 has_home=0
	grep -qF '<key>EnvironmentVariables</key>' "$src" && has_env=1
	grep -qF '<key>PATH</key>' "$src" && has_path=1
	grep -qF '<key>HOME</key>' "$src" && has_home=1
	LD_USER=$(_launchd_xml_escape "$user") LD_HOME=$(_launchd_xml_escape "$home") \
		LD_PATH=$(_launchd_xml_escape "$svc_path") \
		LD_LABEL=$(_launchd_xml_escape "$daemon_label") \
		LD_HAS_ENV="$has_env" LD_HAS_PATH="$has_path" LD_HAS_HOME="$has_home" \
		awk '
		function sval(v) { return s_open v s_close }
		function path_lines() { return "\t\t<key>PATH</key>\n\t\t" sval(svc) }
		function home_lines() { return "\t\t<key>HOME</key>\n\t\t" sval(home) }
		function env_block() {
			return "\t<key>EnvironmentVariables</key>\n\t" dict_open "\n" path_lines() "\n" home_lines() "\n\t</dict>"
		}
		BEGIN {
			user = ENVIRON["LD_USER"]; home = ENVIRON["LD_HOME"]; svc = ENVIRON["LD_PATH"]
			dlabel = ENVIRON["LD_LABEL"]
			has_env = ENVIRON["LD_HAS_ENV"] + 0; has_path = ENVIRON["LD_HAS_PATH"] + 0
			has_home = ENVIRON["LD_HAS_HOME"] + 0
			top_done = 0; env_pending = 0; path_pending = 0; label_pending = 0
			dict_open = "<dict>"; s_open = "<string>"; s_close = "</string>"
		}
		{
			line = $0
			if (label_pending && index(line, s_open) > 0) {
				label_pending = 0
				s_idx = index(line, s_open)
				e_idx = index(line, s_close)
				if (e_idx > s_idx) {
					print substr(line, 1, s_idx - 1) sval(dlabel) substr(line, e_idx + length(s_close))
				} else {
					print "\t" sval(dlabel)
				}
				next
			}
			if (dlabel != "" && index(line, "<key>Label</key>") > 0) {
				k_idx = index(line, "<key>Label</key>")
				after = substr(line, k_idx + 16)
				s_idx = index(after, s_open)
				e_idx = index(after, s_close)
				if (s_idx > 0 && e_idx > s_idx) {
					print substr(line, 1, k_idx + 15) substr(after, 1, s_idx - 1) sval(dlabel) substr(after, e_idx + length(s_close))
					next
				}
				label_pending = 1
				print line
				next
			}
			if (path_pending && index(line, s_open) > 0) {
				print "\t\t" sval(svc)
				path_pending = 0
				next
			}
			if (!top_done && index(line, dict_open) > 0) {
				top_done = 1
				ins = "\t<key>UserName</key>\n\t" sval(user)
				if (!has_env) ins = ins "\n" env_block()
				if (line ~ /^[[:space:]]*<dict>[[:space:]]*$/) {
					print line
					print ins
				} else {
					gsub(/[\n\t]/, "", ins)
					i = index(line, dict_open)
					print substr(line, 1, i + 5) ins substr(line, i + 6)
				}
				next
			}
			if (has_env && index(line, "<key>EnvironmentVariables</key>") > 0) {
				env_pending = 1; print line; next
			}
			if (env_pending && index(line, dict_open) > 0) {
				env_pending = 0; print line
				if (!has_path) print path_lines()
				if (!has_home) print home_lines()
				next
			}
			if (index(line, "<key>PATH</key>") > 0) {
				path_pending = 1; print line; next
			}
			print line
		}
		END { if (!top_done) exit 1 }' "$src"
	return $?
}

# Install (or refresh) the daemon twin of <label> from an agent plist file.
# No sudo when the installed twin already matches and is registered.
# Args: $1=label, $2=agent plist file
# Returns: 0 installed/unchanged, 1 failed (LAUNCHD_DAEMON_LAST_ERROR set)
launchd_daemon_install() {
	local label="$1"
	local src="$2"
	LAUNCHD_DAEMON_LAST_ERROR=""
	local user home svc_path daemon_label target existing_user="" rendered=""
	user=$(launchd_daemon_user)
	home="${HOME:-}"
	if [[ -z "$user" || "$user" == "root" ]]; then
		LAUNCHD_DAEMON_LAST_ERROR="refusing a daemon twin that runs as '${user:-unknown}'; run setup as the account that owns the schedulers"
		return 1
	fi
	daemon_label=$(launchd_daemon_label "$label") || {
		LAUNCHD_DAEMON_LAST_ERROR="could not derive account-scoped daemon label for ${label}"
		return 1
	}
	svc_path="${PATH:-}"
	if declare -F aidevops_service_path >/dev/null 2>&1; then
		svc_path=$(aidevops_service_path "$svc_path")
	fi
	target=$(launchd_daemon_plist_path "$label") || {
		LAUNCHD_DAEMON_LAST_ERROR="could not derive daemon plist path for ${label}"
		return 1
	}
	if [[ -f "$target" ]]; then
		existing_user=$(launchd_daemon_twin_user "$label" 2>/dev/null) || existing_user=""
		if [[ -n "$existing_user" && "$existing_user" != "$user" ]]; then
			LAUNCHD_DAEMON_LAST_ERROR="refusing to overwrite LaunchDaemon ${target} owned by '${existing_user}' (current user '${user}')"
			return 1
		fi
	fi
	rendered=$(mktemp "${TMPDIR:-/tmp}/aidevops-daemon-twin.XXXXXX") || {
		LAUNCHD_DAEMON_LAST_ERROR="mktemp failed"
		return 1
	}
	if ! launchd_daemon_render_plist "$src" "$user" "$home" "$svc_path" "$daemon_label" >"$rendered" || [[ ! -s "$rendered" ]]; then
		rm -f "$rendered"
		LAUNCHD_DAEMON_LAST_ERROR="could not render daemon twin for ${daemon_label} from ${src}"
		return 1
	fi
	if [[ -f "$target" ]] && cmp -s "$rendered" "$target" && launchd_daemon_registered "$label"; then
		rm -f "$rendered"
		return 0
	fi
	if ! launchd_headless_daemons_enabled; then
		rm -f "$rendered"
		LAUNCHD_DAEMON_LAST_ERROR="daemon twin ${target} needs a refresh but headless LaunchDaemons are not enabled; re-run with AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=1"
		return 1
	fi
	if ! _launchd_daemon_sudo install -o root -g wheel -m 644 "$rendered" "$target"; then
		rm -f "$rendered"
		LAUNCHD_DAEMON_LAST_ERROR="sudo install of ${target} failed"
		return 1
	fi
	rm -f "$rendered"
	local sys_ref
	sys_ref=$(launchd_daemon_target "$label")
	if ! command -v launchctl >/dev/null 2>&1; then
		LAUNCHD_DAEMON_LAST_ERROR="launchctl is not available on this host"
		return 1
	fi
	_launchd_daemon_sudo launchctl bootout "$sys_ref" >/dev/null 2>&1 || true
	_launchd_daemon_sudo launchctl enable "$sys_ref" >/dev/null 2>&1 || true
	# shell-portability: ignore next — guarded by command -v launchctl above
	if ! _launchd_daemon_sudo launchctl bootstrap system "$target"; then
		LAUNCHD_DAEMON_LAST_ERROR="launchctl bootstrap system ${target} failed"
		return 1
	fi
	if ! launchd_daemon_registered "$label"; then
		# shell-portability: ignore next — diagnostic text, not command execution
		LAUNCHD_DAEMON_LAST_ERROR="${daemon_label} is not registered in the system domain after bootstrap (launchctl print ${sys_ref})"
		return 1
	fi
	_launchd_daemon_say info "LaunchDaemon ${daemon_label} installed (system domain, runs as ${user})"
	return 0
}

# Remove the GUI LaunchAgent copy of <label>: it must not run beside a daemon
# twin, and a stale ~/Library/LaunchAgents plist would load at the next login.
# Args: $1=label, $2=agent plist path (optional)
launchd_agent_retire() {
	local label="$1"
	local plist="${2:-}"
	if launchd_label_registered "$label"; then
		launchctl bootout "$(launchd_domain)/${label}" >/dev/null 2>&1 || true
	fi
	if [[ -n "$plist" && -f "$plist" ]]; then
		rm -f "$plist"
	fi
	return 0
}

# Install the daemon twin of <label> from plist <content>, then retire the
# LaunchAgent copy so exactly one scheduler runs.
# Args: $1=label, $2=plist content, $3=agent plist path (retired on success)
launchd_daemon_install_content() {
	local label="$1"
	local content="$2"
	local agent_plist="${3:-}"
	local staged="" rc=0
	staged=$(mktemp "${TMPDIR:-/tmp}/aidevops-daemon-src.XXXXXX") || return 1
	if [[ -z "$content" ]] || ! printf '%s\n' "$content" >"$staged"; then
		rm -f "$staged"
		LAUNCHD_DAEMON_LAST_ERROR="empty plist content for ${label}"
		return 1
	fi
	launchd_daemon_install "$label" "$staged" || rc=$?
	rm -f "$staged"
	if [[ "$rc" -eq 0 ]]; then
		launchd_agent_retire "$label" "$agent_plist"
	fi
	return "$rc"
}

# Boot out and delete the daemon twin of <label>. No-op when none exists.
# Verifies bootout actually unregistered the daemon before deleting its plist.
# Returns: 0 removed/absent, 1 sudo not permitted or removal failed
launchd_daemon_remove() {
	local label="$1"
	LAUNCHD_DAEMON_LAST_ERROR=""
	local daemon_label target sys_ref current_user existing_user=""
	daemon_label=$(launchd_daemon_label "$label") || {
		LAUNCHD_DAEMON_LAST_ERROR="could not derive account-scoped daemon label for ${label}"
		return 1
	}
	target=$(launchd_daemon_plist_path "$label") || {
		LAUNCHD_DAEMON_LAST_ERROR="could not derive daemon plist path for ${label}"
		return 1
	}
	sys_ref=$(launchd_daemon_target "$label")
	current_user=$(launchd_daemon_user)
	if [[ -f "$target" ]]; then
		existing_user=$(launchd_daemon_twin_user "$label" 2>/dev/null) || existing_user=""
		if [[ -n "$existing_user" && "$existing_user" != "$current_user" ]]; then
			LAUNCHD_DAEMON_LAST_ERROR="refusing to remove LaunchDaemon ${target} owned by '${existing_user}' (current user '${current_user}')"
			return 1
		fi
	fi
	if [[ ! -f "$target" ]] && ! launchd_daemon_registered "$label"; then
		return 0
	fi
	if ! launchd_daemon_sudo_permitted; then
		# shell-portability: ignore next — diagnostic text, not command execution
		LAUNCHD_DAEMON_LAST_ERROR="LaunchDaemon ${daemon_label} remains installed; remove it with: sudo launchctl bootout ${sys_ref} && sudo rm ${target}"
		return 1
	fi
	if launchd_daemon_registered "$label"; then
		_launchd_daemon_sudo launchctl bootout "$sys_ref" >/dev/null 2>&1 || true
		if launchd_daemon_registered "$label"; then
			# shell-portability: ignore next — diagnostic text, not command execution
			LAUNCHD_DAEMON_LAST_ERROR="launchctl bootout ${sys_ref} failed; daemon remains registered (retaining ${target})"
			return 1
		fi
	fi
	if [[ -f "$target" ]] && ! _launchd_daemon_sudo rm -f "$target"; then
		LAUNCHD_DAEMON_LAST_ERROR="sudo rm ${target} failed"
		return 1
	fi
	_launchd_daemon_say info "LaunchDaemon ${daemon_label} removed"
	return 0
}
