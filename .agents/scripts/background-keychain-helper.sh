#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# background-keychain-helper.sh — non-interactive credential-store readiness
# guard: macOS login keychain (GH#37232) and Linux Secret Service (GH#40782).
#
# Background (launchd/systemd/cron) routines must never trigger an interactive
# credential prompt. On macOS `gh auth token` runs /usr/bin/security, which
# opens a SecurityAgent dialog when the login keychain is locked or the item is
# missing. On Linux every keyring-backed `gh` call reads the Secret Service,
# and a locked collection answers each read with an unlock prompt that blocks
# the call. Call before such reads:
#
#   source background-keychain-helper.sh
#   background_keychain_gh_ready "label" || return 1
#
# Pulse-cycle and routine entry points call background_keyring_cycle_ready,
# which covers every native gh call of the cycle on Linux.
#
# Token-via-env setups, file-backed gh tokens (hosts.yml oauth_token), Linux
# hosts without a session bus or busctl, and other platforms always pass. On
# failure one WARN line is written to stderr, then a marker suppresses
# re-checks for 10 minutes.
#
# Env: AIDEVOPS_KEYCHAIN_BACKOFF_SECS (default 600), AIDEVOPS_KEYCHAIN_MARKER_FILE,
#      AIDEVOPS_KEYCHAIN_FORCE_STATE=locked|unlocked (test override, any platform)

_BKC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
_BKC_SS_NAME="org.freedesktop.secrets"
_BKC_SS_ADVISORY_ID="gnome-keyring-session-leak"
_BKC_GH_HOST="github.com"

_bkc_uname() {
	uname -s 2>/dev/null || printf 'unknown'
	return 0
}

_bkc_is_linux() {
	[[ "$(_bkc_uname)" == "Linux" ]] || return 1
	return 0
}

_bkc_marker() {
	printf '%s' "${AIDEVOPS_KEYCHAIN_MARKER_FILE:-${HOME}/.aidevops/.agent-workspace/tmp/keychain-locked.marker}"
	return 0
}

# Returns 0 if the default keychain is usable without interaction.
_bkc_probe() {
	local forced="${AIDEVOPS_KEYCHAIN_FORCE_STATE:-}"
	[[ "$forced" == "locked" ]] && return 1
	[[ "$forced" == "unlocked" ]] && return 0
	local rc=0
	python3 "${_BKC_DIR}/background-keychain.py" >/dev/null 2>&1 || rc=$?
	# An unavailable or failed probe cannot establish that access is safe.
	[[ "$rc" -ne 0 ]] && return 1
	return 0
}

# Attributes-only macOS keychain lookup for one service name (no -w/-g, so no prompt).
_bkc_security_find_service() {
	local service="$1"
	[[ "$(_bkc_uname)" == "Darwin" && -x /usr/bin/security ]] || return 0
	/usr/bin/security find-generic-password -s "$service" >/dev/null 2>&1
	return $?
}

# Returns 0 if the gh credential item exists (attributes only: no -w/-g, so no prompt).
# gh 2.108+ stores refreshable user tokens under gh:_refreshable:<host> (GH#43472).
_bkc_gh_item_present() {
	[[ -n "${AIDEVOPS_KEYCHAIN_FORCE_STATE:-}" ]] && return 0
	local service=""
	for service in "gh:${_BKC_GH_HOST}" "gh:_refreshable:${_BKC_GH_HOST}"; do
		_bkc_security_find_service "$service" && return 0
	done
	return 1
}

# Returns 0 when gh keeps its token in the OS credential store: no token in
# the environment, and a hosts.yml without an oauth_token key. Checks for the
# key only, never its value. No hosts.yml means gh is not logged in.
_bkc_gh_keyring_backed() {
	[[ -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}" ]] || return 1
	local hosts_file="${GH_CONFIG_DIR:-${XDG_CONFIG_HOME:-${HOME}/.config}/gh}/hosts.yml"
	[[ -f "$hosts_file" ]] || return 1
	grep -qE '^[[:space:]]*oauth_token:' "$hosts_file" 2>/dev/null && return 1
	return 0
}

# Returns 0 when hosts.yml lists github.com and no other host. gh picks a
# repository's host from git remotes it is logged in to, so a lone github.com
# login keeps implicit calls on github.com.
_bkc_gh_hosts_only_github() {
	local hosts_file="${GH_CONFIG_DIR:-${XDG_CONFIG_HOME:-${HOME}/.config}/gh}/hosts.yml"
	local line="" key="" seen=0
	[[ -r "$hosts_file" ]] || return 1
	while IFS= read -r line || [[ -n "$line" ]]; do
		[[ "$line" =~ ^[^[:space:]#] ]] || continue
		key="${line%%:*}"
		key="${key//\"/}"
		key="${key//\'/}"
		[[ "$key" == "$_BKC_GH_HOST" ]] || return 1
		seen=1
	done <"$hosts_file"
	[[ "$seen" -eq 1 ]] || return 1
	return 0
}

# Returns 0 when a gh call targets github.com: GH_HOST unset or github.com, and
# no --hostname or HOST/OWNER/REPO --repo naming another host. Anything else,
# including an unparseable host, keeps the per-call credential path.
_bkc_gh_call_targets_github() {
	local arg="" next="" value=""
	[[ "${GH_HOST:-$_BKC_GH_HOST}" == "$_BKC_GH_HOST" ]] || return 1
	for arg in "$@"; do
		value=""
		if [[ -n "$next" ]]; then
			value="$arg"
		else
			case "$arg" in
			--hostname | -R | --repo) next="$arg" && continue ;;
			--hostname=*) value="${arg#--hostname=}" && next="--hostname" ;;
			--repo=*) value="${arg#--repo=}" && next="--repo" ;;
			-R?*) value="${arg#-R}" && next="--repo" ;;
			*) continue ;;
			esac
		fi
		if [[ "$next" == "--hostname" ]]; then
			[[ "$value" == "$_BKC_GH_HOST" ]] || return 1
		else
			# HOST/OWNER/REPO (or a URL) names a host; OWNER/REPO does not.
			value="${value#https://}"
			value="${value#http://}"
			[[ "$value" == */*/* && "${value%%/*}" != "$_BKC_GH_HOST" ]] && return 1
		fi
		next=""
	done
	return 0
}

_bkc_session_bus_present() {
	[[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]] && return 0
	[[ -n "${XDG_RUNTIME_DIR:-}" && -S "${XDG_RUNTIME_DIR}/bus" ]] && return 0
	return 1
}

# Bounded user-bus query. It never auto-starts a service or asks for
# interactive authorization, so probing cannot itself open a prompt.
_bkc_busctl() {
	busctl --user --no-pager --timeout=5 --auto-start=no \
		--allow-interactive-authorization=no "$@" 2>/dev/null
	return $?
}

# Prints the pid that owns org.freedesktop.secrets on the session bus.
_bkc_secret_service_pid() {
	local reply="" pid=""
	reply=$(_bkc_busctl call org.freedesktop.DBus /org/freedesktop/DBus \
		org.freedesktop.DBus GetConnectionUnixProcessID s "$_BKC_SS_NAME") || return 1
	pid="${reply#u }"
	[[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
	printf '%s' "$pid"
	return 0
}

# Returns 0 when a keyring-backed gh call cannot prompt: no Secret Service on
# the session bus, or an unlocked collection. Returns 1 when the call would
# prompt or the state cannot be read: the collection is locked, or the service
# is activatable but stopped, so the next gh call would start it locked (the
# state after an OOM kill and restart).
_bkc_secret_service_probe() {
	command -v busctl >/dev/null 2>&1 || return 0
	_bkc_session_bus_present || return 0
	local reply="" path=""
	# An unreachable bus (stale address, stopped user manager) cannot carry an
	# unlock prompt either, so it passes like a missing bus. Only a query that
	# fails on a reachable bus fails closed.
	_bkc_busctl call org.freedesktop.DBus /org/freedesktop/DBus \
		org.freedesktop.DBus GetId >/dev/null || return 0
	reply=$(_bkc_busctl call org.freedesktop.DBus /org/freedesktop/DBus \
		org.freedesktop.DBus NameHasOwner s "$_BKC_SS_NAME") || return 1
	if [[ "$reply" != "b true" ]]; then
		reply=$(_bkc_busctl call org.freedesktop.DBus /org/freedesktop/DBus \
			org.freedesktop.DBus ListActivatableNames) || return 1
		[[ "$reply" == *"\"${_BKC_SS_NAME}\""* ]] && return 1
		return 0
	fi
	# gh's keyring library reads the login collection, else the default alias.
	# Reading the Locked property never prompts. Use Properties.GetAll, never
	# Properties.Get (GH#40814): as the first call on a new connection, a Get
	# can race gnome-keyring-daemon's client registration and abort the daemon
	# (GLib asserts on a NULL getter result), and systemd restarts it locked.
	# GetAll skips such a property instead, so a reply without Locked is "not
	# shown to be unlocked". Only a failed call (collection absent) moves on to
	# the default alias: gh uses login whenever it exists, so an existing login
	# collection without a Locked value is retried once on a new connection and
	# then fails closed, never judged by a different collection.
	local attempt=""
	for path in /org/freedesktop/secrets/collection/login /org/freedesktop/secrets/aliases/default; do
		for attempt in 1 2; do
			reply=$(_bkc_busctl call "$_BKC_SS_NAME" "$path" org.freedesktop.DBus.Properties \
				GetAll s org.freedesktop.Secret.Collection) || continue 2
			[[ "$reply" == *'"Locked" b false'* ]] && return 0
			[[ "$reply" == *'"Locked" b true'* ]] && return 1
		done
		return 1
	done
	return 1
}

_bkc_set_marker() {
	local marker="$1"
	mkdir -p "$(dirname "$marker")" 2>/dev/null || true
	: >"$marker" 2>/dev/null || true
	return 0
}

# background_keychain_ready [label] — 0 ready, 1 skip this cycle.
background_keychain_ready() {
	local label="${1:-background}"
	local uname_s probe="_bkc_probe" store="macOS login keychain"
	uname_s="$(_bkc_uname)"
	_bkc_is_linux && store="Linux Secret Service keyring"
	if [[ -z "${AIDEVOPS_KEYCHAIN_FORCE_STATE:-}" ]]; then
		case "$uname_s" in
		Darwin) ;;
		Linux)
			# Only keyring-backed gh token reads reach the Secret Service.
			_bkc_gh_keyring_backed || return 0
			probe="_bkc_secret_service_probe"
			;;
		*) return 0 ;;
		esac
	fi
	local marker backoff now mtime
	marker="$(_bkc_marker)"
	backoff="${AIDEVOPS_KEYCHAIN_BACKOFF_SECS:-600}"
	[[ "$backoff" =~ ^[0-9]+$ ]] || backoff=600
	if [[ -f "$marker" ]]; then
		now=$(date +%s)
		# shellcheck source=./portable-stat.sh
		source "${_BKC_DIR}/portable-stat.sh" 2>/dev/null || true
		mtime=$(_file_mtime_epoch "$marker" 2>/dev/null || printf '0')
		[[ "$mtime" =~ ^[0-9]+$ ]] || mtime=0
		if [[ $((now - mtime)) -lt "$backoff" ]]; then
			return 1
		fi
	fi
	if "$probe"; then
		rm -f "$marker" 2>/dev/null || true
		return 0
	fi
	_bkc_set_marker "$marker"
	printf '[WARN] %s: %s is locked or unavailable; skipping cycle without prompting (re-check in %ss)\n' "$label" "$store" "$backoff" >&2
	return 1
}

# background_keychain_gh_ready [label] — keychain guard for `gh auth token`.
background_keychain_gh_ready() {
	local label="${1:-background}"
	# Token supplied by env: gh does not touch the keychain.
	[[ -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}" ]] || return 0
	background_keychain_ready "$label" || return 1
	if [[ "$(_bkc_uname)" == "Darwin" ]] && ! _bkc_gh_item_present; then
		_bkc_set_marker "$(_bkc_marker)"
		printf '[WARN] %s: gh credential item missing from keychain; skipping cycle without prompting\n' "$label" >&2
		return 1
	fi
	return 0
}

# background_keyring_cycle_ready [label] — pulse-cycle/routine entry guard
# (GH#40782). Native `gh api`/`gh pr` calls read a keyring-backed token on
# every call, so on Linux the whole cycle waits for an unlocked collection.
# macOS keeps the per-site guard above: its probe fails closed, and a
# fail-closed cycle gate there would stop every cycle on a probe fault.
background_keyring_cycle_ready() {
	local label="${1:-background}"
	_bkc_is_linux || return 0
	background_keychain_gh_ready "$label" || return 1
	return 0
}

# background_gh_token_once — GH#40782: on a Linux host whose gh token is
# keyring-backed, read it from the Secret Service once and let this shell's
# own gh calls reuse it, instead of one keyring read per call (each read grows
# gnome-keyring < 51.0; see background_keyring_advisory).
#
# #aidevops:trust-boundary — the token is held only in an unexported variable
# of the calling shell and passed per call by the gh() function below. Shell
# variables and functions are not exported, so child processes (workers, LLM
# sessions, helper scripts) inherit neither and keep their own token path
# (worker-token-helper.sh, worker-sandbox-helper.sh). Never export either.
# A per-call GH_TOKEN/GITHUB_TOKEN, a different GH_CONFIG_DIR, `gh auth ...` and
# any call aimed at another host (GH_HOST, --hostname, HOST/OWNER/REPO) pass
# through unchanged; a hosts.yml with any non-github.com login skips the
# cache entirely. The principal is unchanged too: it is the token gh
# would read from the keyring itself, and the Pulse App route
# (github_auth_runtime.py app_environment) drops every GH_* variable before it
# injects its installation token. Call only after background_keychain_gh_ready
# passed. An existing gh function (a caller's wrapper or a test double) is
# left alone.
background_gh_token_once() {
	_bkc_is_linux || return 0
	_bkc_gh_keyring_backed || return 0
	_bkc_gh_hosts_only_github || return 0
	declare -F gh >/dev/null 2>&1 && return 0
	# xtrace would print the token; keep the per-call keyring path instead.
	[[ "$-" == *x* ]] && return 0
	local token=""
	token=$(command gh auth token --hostname github.com 2>/dev/null) || return 0
	[[ -n "$token" ]] || return 0
	_BKC_GH_TOKEN="$token"
	_BKC_GH_TOKEN_CONFIG_DIR="${GH_CONFIG_DIR:-}"
	export -n _BKC_GH_TOKEN _BKC_GH_TOKEN_CONFIG_DIR 2>/dev/null || true
	gh() {
		if [[ "${1:-}" == "auth" || -n "${GH_TOKEN:-}${GITHUB_TOKEN:-}" ||
			"${GH_CONFIG_DIR:-}" != "${_BKC_GH_TOKEN_CONFIG_DIR:-}" || "$-" == *x* ]]; then
			command gh "$@"
			return $?
		fi
		# The token is a github.com credential; never send it to another host.
		if ! _bkc_gh_call_targets_github "$@"; then
			command gh "$@"
			return $?
		fi
		GH_TOKEN="$_BKC_GH_TOKEN" command gh "$@"
		return $?
	}
	# Even under `set -a`, never let the function reach a child environment.
	export -nf gh 2>/dev/null || true
	return 0
}

# Prints the installed gnome-keyring-daemon version, e.g. "46.1".
_bkc_gnome_keyring_version() {
	local out=""
	command -v gnome-keyring-daemon >/dev/null 2>&1 || return 1
	out=$(gnome-keyring-daemon --version 2>/dev/null) || return 1
	out="${out%%$'\n'*}"
	out="${out##*: }"
	[[ "$out" =~ ^[0-9]+(\.[0-9]+)*$ ]] || return 1
	printf '%s' "$out"
	return 0
}

# background_keyring_advisory — GH#40782: gnome-keyring < 51.0 leaks a session
# on every GetSecret/Unlock (fixed upstream in 51.0, MR !107/!108). With a
# keyring-backed gh token aidevops reads it on every gh call, so the daemon
# grows until the OOM killer restarts it locked. Writes one advisory when the
# Secret Service owner is an affected gnome-keyring-daemon, removes it when the
# host is known to be unaffected, and leaves it alone when state is unknown.
background_keyring_advisory() {
	local dir="${HOME}/.aidevops/advisories"
	local file="${dir}/${_BKC_SS_ADVISORY_ID}.advisory"
	local pid="" comm="" version=""
	_bkc_is_linux || return 0
	if ! _bkc_gh_keyring_backed; then
		rm -f "$file" 2>/dev/null || true
		return 0
	fi
	command -v busctl >/dev/null 2>&1 || return 0
	_bkc_session_bus_present || return 0
	pid=$(_bkc_secret_service_pid) || return 0
	[[ -r "/proc/${pid}/comm" ]] || return 0
	comm=$(<"/proc/${pid}/comm")
	if [[ "$comm" != gnome-keyring* ]]; then
		rm -f "$file" 2>/dev/null || true
		return 0
	fi
	version=$(_bkc_gnome_keyring_version) || return 0
	if [[ "${version%%.*}" -ge 51 ]]; then
		rm -f "$file" 2>/dev/null || true
		return 0
	fi
	mkdir -p "$dir" 2>/dev/null || return 0
	printf '%s\n' "gnome-keyring ${version} leaks memory on every secret read (fixed upstream in 51.0), and aidevops reads the keyring-backed gh token often, so the daemon can grow to gigabytes and come back locked after an OOM restart. Upgrade gnome-keyring to 51.0 or later; see ~/.aidevops/agents/tools/credentials/auth-troubleshooting.md \"Linux: GNOME Keyring\"." >"$file" 2>/dev/null || true
	return 0
}

if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
	case "${1:-}" in
	check)
		background_keychain_gh_ready "${2:-cli}"
		exit $?
		;;
	advisory)
		background_keyring_advisory
		exit $?
		;;
	*)
		printf 'Usage: %s check [label] | advisory\n' "$0" >&2
		exit 2
		;;
	esac
fi
