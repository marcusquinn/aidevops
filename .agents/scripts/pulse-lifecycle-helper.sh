#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Pulse Lifecycle Helper (t2579) — canonical start/stop/restart management
# =============================================================================
# The pulse is a long-running bash process that sources framework scripts at
# startup. Deploying updated scripts to ~/.aidevops/agents/scripts/ does NOT
# affect a running pulse — it keeps using the old code in memory. This helper
# is the single source of truth for pulse lifecycle operations.
#
# Subcommands:
#   is-running              Exit 0 if any pulse PID alive, 1 otherwise.
#   status                  Print pulse PIDs + uptime (informational).
#   start                   Start pulse in background (no-op if already running).
#   stop                    Stop all pulse instances (SIGTERM, then SIGKILL).
#   restart                 Force stop + start.
#   restart-if-running      No-op if pulse not running, otherwise stop + start.
#                           Used by setup.sh and aidevops update.
#   reconcile-managed       Serialize with runtime activation, stop stale Pulse
#                           instances, and start only when its supervisor is enabled.
#                           A launchd-managed cycle from an earlier bundle is left
#                           to finish instead (GH#34452); launchd starts the
#                           activated bundle when it exits.
#
# Env:
#   AIDEVOPS_SKIP_PULSE_RESTART=1     Skip restart operations (for debug).
#   AIDEVOPS_PULSE_RESTART_WAIT=3     Seconds between stop and start (default 3).
#   AIDEVOPS_PULSE_SIGTERM_WAIT=2     Seconds before escalating to SIGKILL.
#   AIDEVOPS_PULSE_EXPECTED_MAX_INSTANCES=3
#                                     status: warn only when MAIN pulse PID
#                                     count exceeds this threshold (default 3 —
#                                     see t2774 lock-release window). Sidecars
#                                     (--merge-only / --self-check / --dry-run /
#                                     --canary, GH#21903) are excluded from the
#                                     count and reported separately. Set to 1
#                                     for legacy strict-singleton check.
#   AIDEVOPS_PULSE_MANAGED_ENABLED=true
#                                     reconcile-managed may start Pulse.
#   AIDEVOPS_ACTIVE_AGENTS_LINK=<path>
#                                     activation link to resolve under the
#                                     shared runtime transition lock.
#   AIDEVOPS_PULSE_RECONCILE_DRAIN=1  reconcile-managed lets an in-flight
#                                     earlier-bundle cycle finish; 0 restores
#                                     immediate replacement.
#   AIDEVOPS_PULSE_RECONCILE_DRAIN_MAX_AGE_S=3600
#                                     cycles at or above this age are replaced
#                                     immediately (treated as stuck) unless the
#                                     lock owner's heartbeat lease is fresh
#                                     (GH#37907) or the PID runs the LLM
#                                     supervisor under a fresh LLM lock
#                                     (GH#39682). The async post-dispatch
#                                     housekeeping run is not a cycle and is
#                                     not counted as an instance.
#   AIDEVOPS_PULSE_RECONCILE_DRAIN_HARD_CAP_S=<4x lock max age>
#                                     replace even a fresh-lease cycle at or
#                                     above this age (default 7200).
#   AIDEVOPS_PULSE_RECONCILE_DRAIN_REQUEST=1
#                                     ask a deferred lock owner to stop at its
#                                     next candidate (LOCKDIR/drain_requested);
#                                     0 lets it run to its natural end.
#   AIDEVOPS_PULSE_LOCK_DIR=<path>    instance lock directory (tests).
#   AIDEVOPS_PULSE_LOCK_MAX_AGE_S=1800
#                                     heartbeat and LLM-lock lease freshness
#                                     window, shared with pulse-wrapper-config.sh.
#   AIDEVOPS_PULSE_HOUSEKEEPING_LOCK_DIR=<path>
#                                     test override for the async housekeeping
#                                     lock that identifies that run.
#   AIDEVOPS_PULSE_MERGE_PROCESS_PATTERN=<regex>
#                                     test override for stale merge routines.
#
# Exit codes:
#   0  Success (includes no-op cases)
#   1  Pulse not running (is-running only)
#   2  Invalid subcommand or missing pulse-wrapper.sh
#   3  status: pulse-wrapper instance pile-up detected (GH#21433/GH#21903)
#      — count exceeds AIDEVOPS_PULSE_EXPECTED_MAX_INSTANCES (default 3)
#
# Part of aidevops framework: https://aidevops.sh

set -euo pipefail

# Paths
_PULSE_AGENTS_DIR="${AIDEVOPS_AGENTS_DIR:-${HOME}/.aidevops/agents}"
_PULSE_ACTIVE_AGENTS_LINK="${AIDEVOPS_ACTIVE_AGENTS_LINK:-${HOME}/.aidevops/agents}"
_PULSE_BOOTSTRAP_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd -P)"
_PULSE_RUNTIME_PIN_HELPER="${_PULSE_BOOTSTRAP_SCRIPT_DIR}/pulse-runtime-pin.sh"
if [[ -r "$_PULSE_RUNTIME_PIN_HELPER" ]]; then
	# shellcheck source=./pulse-runtime-pin.sh
	source "$_PULSE_RUNTIME_PIN_HELPER"
	if [[ "${BASH_SOURCE[0]:-}" == "${0:-}" ]]; then
		pulse_runtime_pin_reexec "${_PULSE_BOOTSTRAP_SCRIPT_DIR%/scripts}" "scripts/pulse-lifecycle-helper.sh" "$@" || {
			_PULSE_PIN_RC=$?
			exit "$_PULSE_PIN_RC"
		}
	fi
	_PULSE_PIN_RC=0
	if _PULSE_PINNED_ROOT=$(pulse_runtime_pin_resolve 2>/dev/null); then
		_PULSE_AGENTS_DIR="$_PULSE_PINNED_ROOT"
		_PULSE_ACTIVE_AGENTS_LINK="$_PULSE_PINNED_ROOT"
	else
		_PULSE_PIN_RC=$?
		case "$_PULSE_PIN_RC" in
		1 | 3) ;;
		*)
			printf '[pulse-lifecycle] FATAL: Pulse runtime pin is invalid\n' >&2
			return 2 2>/dev/null || exit 2
			;;
		esac
	fi
fi
# GH#41204: shared launchd domain resolver.
if [[ -z "${_AIDEVOPS_LAUNCHD_DOMAIN_LIB_LOADED:-}" && -r "${_PULSE_BOOTSTRAP_SCRIPT_DIR}/launchd-domain-lib.sh" ]]; then
	# shellcheck source=./launchd-domain-lib.sh
	source "${_PULSE_BOOTSTRAP_SCRIPT_DIR}/launchd-domain-lib.sh"
fi
unset _PULSE_BOOTSTRAP_SCRIPT_DIR _PULSE_RUNTIME_PIN_HELPER _PULSE_PINNED_ROOT _PULSE_PIN_RC
_PULSE_SCRIPT="${_PULSE_AGENTS_DIR}/scripts/pulse-wrapper.sh"
_PULSE_LOG="${HOME}/.aidevops/logs/pulse-wrapper.log"

# Process-match pattern for pgrep. Scope the production default to this user's
# deployed or immutable runtime paths so another local user's Pulse cannot
# satisfy lifecycle checks on a shared host. Tests may still provide an exact
# override to isolate mock processes.
_pulse_escape_ere() {
	local _value="$1"
	local _escaped=""
	local _character=""
	local _index=0
	while [[ "$_index" -lt "${#_value}" ]]; do
		_character="${_value:$_index:1}"
		case "$_character" in
		"\\" | "." | "[" | "]" | "^" | '$' | "*" | "+" | "?" | "{" | "}" | "|" | "(" | ")")
			_escaped="${_escaped}\\${_character}"
			;;
		*) _escaped="${_escaped}${_character}" ;;
		esac
		_index=$((_index + 1))
	done
	printf '%s' "$_escaped"
	return 0
}
# Setup supplies the stable link separately from its physical bundle root.
_PULSE_DEPLOYED_ROOT=$(_pulse_escape_ere "$_PULSE_ACTIVE_AGENTS_LINK")
_PULSE_ACTIVE_ROOT=$(_pulse_escape_ere "$_PULSE_AGENTS_DIR")
_PULSE_BUNDLES_ROOT=$(_pulse_escape_ere "${AIDEVOPS_RUNTIME_BUNDLES_DIR:-${HOME}/.aidevops/runtime-bundles}")
_PULSE_DEFAULT_PATTERN="(${_PULSE_DEPLOYED_ROOT}|${_PULSE_ACTIVE_ROOT}|${_PULSE_BUNDLES_ROOT}/[^/]+/agents)/scripts/pulse-wrapper\\.sh( |\$)"
_PULSE_DEFAULT_MERGE_PATTERN="(${_PULSE_DEPLOYED_ROOT}|${_PULSE_ACTIVE_ROOT}|${_PULSE_BUNDLES_ROOT}/[^/]+/agents)/scripts/pulse-merge-routine\\.sh( |\$)"
_PULSE_PATTERN="${AIDEVOPS_PULSE_PROCESS_PATTERN:-$_PULSE_DEFAULT_PATTERN}"
_PULSE_MERGE_PATTERN="${AIDEVOPS_PULSE_MERGE_PROCESS_PATTERN:-$_PULSE_DEFAULT_MERGE_PATTERN}"

# Timing
_PULSE_RESTART_WAIT="${AIDEVOPS_PULSE_RESTART_WAIT:-3}"
_PULSE_SIGTERM_WAIT="${AIDEVOPS_PULSE_SIGTERM_WAIT:-2}"
# launchd may accept kickstart before scheduler load permits the process to run.
# Keep this proof window bounded while tolerating starts beyond the former 5s.
_PULSE_LAUNCHD_START_WAIT=15
# GH#34452: setup reconciliation lets a launchd-managed cycle from an earlier
# bundle finish rather than killing it. Healthy cycles on a loaded runner took
# up to ~2,450s (2026-10-10/11), so the default ceiling is about 1.5x that; an
# older cycle is treated as stuck and replaced immediately, as before.
_PULSE_RECONCILE_DRAIN="${AIDEVOPS_PULSE_RECONCILE_DRAIN:-1}"
_PULSE_RECONCILE_DRAIN_MAX_AGE="${AIDEVOPS_PULSE_RECONCILE_DRAIN_MAX_AGE_S:-3600}"
[[ "$_PULSE_RECONCILE_DRAIN_MAX_AGE" =~ ^[0-9]+$ ]] || _PULSE_RECONCILE_DRAIN_MAX_AGE=3600
_PULSE_RECONCILE_DRAIN_MAX_AGE=$((10#$_PULSE_RECONCILE_DRAIN_MAX_AGE))
# GH#37907: elastic dispatch (GH#37874) lets a healthy lock owner run past the
# age ceiling while it refreshes its owner-bound supervisor heartbeat. Such a
# cycle keeps draining while that lease is fresh (the pulse-watchdog.sh
# _pulse_dispatch_lease_active test, PULSE_LOCK_MAX_AGE_S) until a hard cap,
# default 4x the lock max age; it is also asked to stop at its next candidate.
_PULSE_LOCK_DIR="${AIDEVOPS_PULSE_LOCK_DIR:-${HOME}/.aidevops/logs/pulse-wrapper.lockdir}"
_PULSE_LOCK_MAX_AGE="${AIDEVOPS_PULSE_LOCK_MAX_AGE_S:-1800}"
[[ "$_PULSE_LOCK_MAX_AGE" =~ ^[0-9]+$ ]] || _PULSE_LOCK_MAX_AGE=1800
_PULSE_LOCK_MAX_AGE=$((10#$_PULSE_LOCK_MAX_AGE))
[[ "$_PULSE_LOCK_MAX_AGE" -ge 1 ]] || _PULSE_LOCK_MAX_AGE=1800
_PULSE_RECONCILE_DRAIN_HARD_CAP="${AIDEVOPS_PULSE_RECONCILE_DRAIN_HARD_CAP_S:-$((_PULSE_LOCK_MAX_AGE * 4))}"
[[ "$_PULSE_RECONCILE_DRAIN_HARD_CAP" =~ ^[0-9]+$ ]] || _PULSE_RECONCILE_DRAIN_HARD_CAP=$((_PULSE_LOCK_MAX_AGE * 4))
_PULSE_RECONCILE_DRAIN_HARD_CAP=$((10#$_PULSE_RECONCILE_DRAIN_HARD_CAP))
_PULSE_RECONCILE_DRAIN_REQUEST="${AIDEVOPS_PULSE_RECONCILE_DRAIN_REQUEST:-1}"

# Expected-max coexistence threshold (GH#21903).
#
# After the t2774 design change, pulse-wrapper.sh releases the instance lock
# BEFORE the LLM session (pulse-wrapper.sh::_pulse_run_deterministic_pipeline
# at line ~1337) so the next launchd cycle can run deterministic ops while
# the previous wrapper is still in its LLM phase. Multiple alive
# pulse-wrapper.sh processes are therefore EXPECTED in steady state — not
# a singleton-invariant violation. Typical counts:
#   1 — single cycle, no LLM-phase overlap
#   2 — cycle N's LLM phase + cycle N+1's deterministic phase (most common)
#   3 — cycle N + N+1 both in LLM phase + cycle N+2 just acquired the lock
#       (rare; happens when an LLM phase exceeds 2 launchd cycles ~360s)
#
# A pile-up beyond this threshold indicates a real problem: launchd
# respawn outpacing cycle completion, hung LLM phases failing to exit, or
# the t3002 lock race regressing. _status warns at counts > the threshold.
#
# Override: AIDEVOPS_PULSE_EXPECTED_MAX_INSTANCES=<integer>. Setting to 1
# restores the legacy strict-singleton check (warn on any coexistence) —
# only useful for environments where the t2774 lock-release window has
# been disabled (PULSE_LLM_DISABLED=1 etc.).
_PULSE_EXPECTED_MAX_INSTANCES="${AIDEVOPS_PULSE_EXPECTED_MAX_INSTANCES:-3}"
[[ "$_PULSE_EXPECTED_MAX_INSTANCES" =~ ^[0-9]+$ ]] || _PULSE_EXPECTED_MAX_INSTANCES=3
_PULSE_EXPECTED_MAX_INSTANCES=$((10#$_PULSE_EXPECTED_MAX_INSTANCES))
[[ "$_PULSE_EXPECTED_MAX_INSTANCES" -ge 1 ]] || _PULSE_EXPECTED_MAX_INSTANCES=1

# Sidecar pulse roles (GH#21903 follow-up). pulse-wrapper.sh runs in two distinct
# modes:
#   MAIN: full deterministic + LLM cycle (bare invocation, no role flag)
#   SIDECAR: short-lived deterministic-only roles dispatched by separate
#     launchd plists. They short-circuit BEFORE acquire_instance_lock and
#     never enter the LLM phase. Recognised flags:
#       --merge-only  PR auto-merge sidecar (GH#21247 plist, every 60s)
#       --self-check  pulse health probe / canary
#       --dry-run     preview cycle without side effects
#       --canary      pre-dispatch validator
#
# Sidecars MUST NOT count toward the main-pulse PILE-UP threshold above —
# a single 60s --merge-only sidecar would otherwise permanently consume one
# of the three threshold slots, leaving only two main pulses for the
# legitimate t2774 overlap window. _pulse_pids filters them out; status
# reports them informationally on a separate line.
_PULSE_SIDECAR_FLAGS_RE='(--merge-only|--self-check|--dry-run|--canary)'

# Async post-dispatch housekeeping lock (pulse-dispatch-engine.sh
# _pulse_post_dispatch_housekeeping_lockdir). The async run is a disowned
# subshell of a cycle with its own process group (GH#33256), so it outlives
# the cycle, is reparented to PID 1 and keeps the bare wrapper argv. The
# async-pid file it writes is the only marker that tells it apart from a main
# cycle; a synchronous run is the cycle itself and writes only pid.
_PULSE_HOUSEKEEPING_LOCK_DIR="${AIDEVOPS_PULSE_HOUSEKEEPING_LOCK_DIR:-${HOME}/.aidevops/logs/pulse-post-dispatch-housekeeping.lock}"

# ANSI colors (guarded — don't collide with shared-constants)
[[ -z "${_PL_GREEN+x}" ]] && _PL_GREEN='\033[0;32m'
[[ -z "${_PL_BLUE+x}" ]] && _PL_BLUE='\033[0;34m'
[[ -z "${_PL_YELLOW+x}" ]] && _PL_YELLOW='\033[1;33m'
[[ -z "${_PL_RED+x}" ]] && _PL_RED='\033[0;31m'
[[ -z "${_PL_NC+x}" ]] && _PL_NC='\033[0m'

_pl_info() {
	local _msg="$1"
	printf '%b[INFO]%b %s\n' "$_PL_BLUE" "$_PL_NC" "$_msg"
	return 0
}

_pl_ok() {
	local _msg="$1"
	printf '%b[OK]%b %s\n' "$_PL_GREEN" "$_PL_NC" "$_msg"
	return 0
}

_pl_warn() {
	local _msg="$1"
	printf '%b[WARN]%b %s\n' "$_PL_YELLOW" "$_PL_NC" "$_msg" >&2
	return 0
}

_pl_err() {
	local _msg="$1"
	printf '%b[ERROR]%b %s\n' "$_PL_RED" "$_PL_NC" "$_msg" >&2
	return 0
}

_pulse_refresh_active_runtime() {
	local active_root=""
	active_root=$(resolve_aidevops_runtime_bundle_root "$_PULSE_ACTIVE_AGENTS_LINK") || return 1
	[[ -x "$active_root/scripts/pulse-wrapper.sh" ]] || return 1
	_PULSE_AGENTS_DIR="$active_root"
	_PULSE_SCRIPT="${_PULSE_AGENTS_DIR}/scripts/pulse-wrapper.sh"
	return 0
}

_pulse_runtime_bundle_id() {
	local manifest_line=""
	if [[ -r "$_PULSE_AGENTS_DIR/.bundle-manifest" ]]; then
		while IFS= read -r manifest_line; do
			case "$manifest_line" in
			bundle_id=*)
				printf '%s\n' "${manifest_line#bundle_id=}"
				return 0
				;;
			esac
		done <"$_PULSE_AGENTS_DIR/.bundle-manifest"
	fi
	printf '%s\n' "unknown"
	return 0
}

_pulse_launchd_supervisor_disabled() {
	local os_name="${AIDEVOPS_PULSE_OS_NAME:-}"
	local pulse_label="${AIDEVOPS_PULSE_LAUNCHD_LABEL:-com.aidevops.aidevops-supervisor-pulse}"
	local disabled_state=""
	local disabled_line=""
	[[ -n "$os_name" ]] || os_name=$(uname -s 2>/dev/null || printf 'unknown')
	[[ "$os_name" == "Darwin" ]] || return 1
	command -v launchctl >/dev/null 2>&1 || return 1
	disabled_state=$(launchctl print-disabled "$(launchd_domain)" 2>/dev/null) || return 1
	while IFS= read -r disabled_line; do
		# launchctl uses boolean or named states depending on macOS version.
		# Match the complete label, not a watchdog/sidecar sharing its prefix.
		disabled_line="${disabled_line//[[:space:]]/}"
		case "$disabled_line" in
		"\"${pulse_label}\"=>true" | "\"${pulse_label}\"=>disabled" | "${pulse_label}=>true" | "${pulse_label}=>disabled") return 0 ;;
		esac
	done <<<"$disabled_state"
	return 1
}

_pulse_launchd_supervisor_present() {
	local os_name="${AIDEVOPS_PULSE_OS_NAME:-}"
	local pulse_label="${AIDEVOPS_PULSE_LAUNCHD_LABEL:-com.aidevops.aidevops-supervisor-pulse}"
	local pulse_plist="${HOME}/Library/LaunchAgents/${pulse_label}.plist"
	[[ -n "$os_name" ]] || os_name=$(uname -s 2>/dev/null || printf 'unknown')
	[[ "$os_name" == "Darwin" ]] || return 1
	command -v launchctl >/dev/null 2>&1 || return 1
	[[ -f "$pulse_plist" ]] && return 0
	if declare -F launchd_daemon_twin_installed >/dev/null 2>&1 && launchd_daemon_twin_installed "$pulse_label"; then
		return 0
	fi
	launchd_label_active "$pulse_label" || return 1
	return 0
}

_pulse_launchd_daemon_unregistered() {
	local pulse_label="$1"
	local os_name="${AIDEVOPS_PULSE_OS_NAME:-}"
	local pulse_plist="${HOME}/Library/LaunchAgents/${pulse_label}.plist"
	[[ -n "$os_name" ]] || os_name=$(uname -s 2>/dev/null || printf 'unknown')
	[[ "$os_name" == "Darwin" ]] || return 1
	declare -F launchd_daemon_twin_installed >/dev/null 2>&1 || return 1
	declare -F launchd_daemon_registered >/dev/null 2>&1 || return 1
	[[ ! -f "$pulse_plist" ]] || return 1
	! launchd_label_registered "$pulse_label" || return 1
	launchd_daemon_twin_installed "$pulse_label" && ! launchd_daemon_registered "$pulse_label"
	return $?
}

# Return 0 only when immediate sudo kickstart of a registered system daemon
# twin is both explicitly permitted and runnable without prompting (cached or
# passwordless sudo). Otherwise callers defer activation to the registered
# scheduler instead of failing setup or falling back unmanaged.
_pulse_launchd_daemon_can_kickstart() {
	declare -F launchd_daemon_sudo_permitted >/dev/null 2>&1 || return 1
	launchd_daemon_sudo_permitted || return 1
	sudo -n true >/dev/null 2>&1
	return $?
}

_pulse_reconcile_defers_to_system_daemon() {
	local pulse_label="$1"
	local os_name="${AIDEVOPS_PULSE_OS_NAME:-}"
	local launchd_target=""
	[[ -n "$os_name" ]] || os_name=$(uname -s 2>/dev/null || printf 'unknown')
	[[ "$os_name" == "Darwin" ]] || return 1
	declare -F launchd_daemon_registered >/dev/null 2>&1 || return 1
	launchd_target=$(_pulse_launchd_target "$pulse_label")
	[[ "$launchd_target" == system/* ]] || return 1
	launchd_daemon_registered "$pulse_label" || return 1
	if _pulse_launchd_daemon_can_kickstart; then
		return 1
	fi
	return 0
}

# Print the launchd target that owns the pulse label: the account-scoped system
# domain when a headless daemon twin is registered or installed, else GUI domain.
_pulse_launchd_target() {
	local pulse_label="$1"
	if declare -F launchd_daemon_registered >/dev/null 2>&1 && ! launchd_label_registered "$pulse_label"; then
		if launchd_daemon_registered "$pulse_label" || launchd_daemon_twin_installed "$pulse_label"; then
			launchd_daemon_target "$pulse_label"
			return 0
		fi
	fi
	printf '%s/%s\n' "$(launchd_domain)" "$pulse_label"
	return 0
}

# A deferred reconciliation relies on launchd starting the stable activation
# link again after the in-flight cycle exits (StartInterval/KeepAlive), so the
# job must be loaded, not merely installed as a plist.
_pulse_launchd_supervisor_loaded() {
	local os_name="${AIDEVOPS_PULSE_OS_NAME:-}"
	local pulse_label="${AIDEVOPS_PULSE_LAUNCHD_LABEL:-com.aidevops.aidevops-supervisor-pulse}"
	[[ -n "$os_name" ]] || os_name=$(uname -s 2>/dev/null || printf 'unknown')
	[[ "$os_name" == "Darwin" ]] || return 1
	command -v launchctl >/dev/null 2>&1 || return 1
	launchd_label_active "$pulse_label" || return 1
	return 0
}

# A loaded service alone cannot guarantee another cycle after draining. Require
# its active timer as well, and never treat a broken user bus as a scheduler.
_pulse_systemd_supervisor_loaded() {
	local os_name="${AIDEVOPS_PULSE_OS_NAME:-}"
	local load_state=""
	[[ -n "$os_name" ]] || os_name=$(uname -s 2>/dev/null || printf 'unknown')
	[[ "$os_name" == "Linux" ]] || return 1
	command -v systemctl >/dev/null 2>&1 || return 1
	load_state=$(systemctl --user show aidevops-supervisor-pulse.service --property=LoadState --value 2>/dev/null) || return 1
	[[ "$load_state" == "loaded" ]] || return 1
	systemctl --user is-active --quiet aidevops-supervisor-pulse.timer || return 1
	return 0
}

_pulse_wait_for_launchd_runtime() {
	local baseline_pids="$1"
	local waited_seconds=0
	local active_pid=""
	while true; do
		if active_pid=$(_pulse_find_active_runtime_pid_since "$baseline_pids"); then
			printf '%s\n' "$active_pid"
			return 0
		fi
		[[ "$waited_seconds" -lt "$_PULSE_LAUNCHD_START_WAIT" ]] || return 1
		sleep 1
		waited_seconds=$((waited_seconds + 1))
	done
}

_pulse_start_managed() {
	local pulse_label="${AIDEVOPS_PULSE_LAUNCHD_LABEL:-com.aidevops.aidevops-supervisor-pulse}"
	local launchd_target=""
	local baseline_pids=""
	local active_pid=""
	if _pulse_systemd_supervisor_loaded; then
		baseline_pids=$(_pulse_pids)
		# A oneshot stays activating for the entire cycle. Waiting for start
		# completion would hold the activation lock for minutes.
		systemctl --user start --no-block aidevops-supervisor-pulse.service || return 1
		if active_pid=$(_pulse_wait_for_launchd_runtime "$baseline_pids"); then
			_pl_ok "Pulse started by systemd from the activated bundle (PID ${active_pid})"
			return 0
		fi
		_pl_err "systemd accepted the Pulse start but no new activated-bundle process appeared"
		return 1
	fi
	if _pulse_launchd_daemon_unregistered "$pulse_label"; then
		_pl_err "System LaunchDaemon plist $(launchd_daemon_plist_path "$pulse_label") exists but $(launchd_daemon_target "$pulse_label") is not registered; re-run with AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=1 aidevops update to re-bootstrap it (refusing unmanaged fallback)"
		return 1
	fi
	launchd_target=$(_pulse_launchd_target "$pulse_label")
	if _pulse_launchd_supervisor_present; then
		if [[ "$launchd_target" == system/* ]] && ! _pulse_launchd_daemon_can_kickstart; then
			_pl_info "System LaunchDaemon ${launchd_target} is registered, but sudo kickstart is not authorized/cached; deferring Pulse activation to the next scheduler tick (refusing unmanaged fallback)"
			return 0
		fi
		_pl_info "Requesting Pulse restart from launchd supervisor ${pulse_label}"
		# KeepAlive may already have replaced the process stopped by reconciliation.
		# Snapshot again immediately before kickstart so only a process created by
		# this managed replacement can satisfy the activation proof below.
		baseline_pids=$(_pulse_pids)
		local kickstart_rc=0
		if [[ "$launchd_target" == system/* ]]; then
			# System-domain daemon twin: kickstart needs root (explicitly permitted and cached above).
			sudo -n launchctl kickstart -k "$launchd_target" >/dev/null 2>&1 || kickstart_rc=$?
		else
			launchctl kickstart -k "$launchd_target" >/dev/null 2>&1 || kickstart_rc=$?
		fi
		if [[ "$kickstart_rc" -ne 0 ]]; then
			_pl_err "launchd could not restart Pulse; refusing an unmanaged fallback"
			return 1
		fi
		if active_pid=$(_pulse_wait_for_launchd_runtime "$baseline_pids"); then
			_pl_ok "Pulse restarted by launchd from the activated bundle (PID ${active_pid})"
			return 0
		fi
		_pl_err "launchd accepted the Pulse restart but no new activated-bundle process appeared"
		return 1
	fi
	_start_activated_runtime
	return $?
}

# _pulse_pids_raw: print ALL matching pulse PIDs including subshells of the
# pulse cycle (one per line). Used by _stop_all which must SIGTERM every
# pulse process — not just the top-level one (GH#21549).
_pulse_pids_raw() {
	pgrep -f "$_PULSE_PATTERN" 2>/dev/null || true
	return 0
}

# _pulse_merge_pids_raw: print standalone merge-routine PIDs. These routines
# source the runtime once at startup just like pulse-wrapper.sh, so setup-time
# reconciliation must retire pre-activation instances as well.
_pulse_merge_pids_raw() {
	pgrep -f "$_PULSE_MERGE_PATTERN" 2>/dev/null || true
	return 0
}

_pulse_pid_list_contains() {
	local _pids="$1"
	local _wanted="$2"
	local _pid=""
	while IFS= read -r _pid; do
		[[ -n "$_pid" && "$_pid" == "$_wanted" ]] && return 0
	done <<<"$_pids"
	return 1
}

# True when an ancestor of PID (parent upwards, stopping before PID 1) is in the
# newline-separated list.
_pulse_pid_descends_from() {
	local _pid="$1"
	local _ancestors="$2"
	local _depth=0
	[[ "$_pid" =~ ^[0-9]+$ && -n "$_ancestors" ]] || return 1
	while [[ "$_depth" -lt 64 ]]; do
		_pid=$(ps -p "$_pid" -o ppid= 2>/dev/null | tr -d ' ')
		[[ "$_pid" =~ ^[0-9]+$ && "$_pid" -gt 1 ]] || return 1
		_pulse_pid_list_contains "$_ancestors" "$_pid" && return 0
		_depth=$((_depth + 1))
	done
	return 1
}

# Snapshot every runtime process whose sourced code must be replaced. The
# snapshot is deliberate: a launchd KeepAlive replacement created after this
# point belongs to the activated bundle and is not a failed-stop residual.
# Scope "standalone-merge" (GH#34452) selects only merge routines outside every
# Pulse wrapper process tree. launchd starts those from the stable link rather
# than a leased bundle, so they are retired even while a cycle drains; merge
# routines a draining cycle spawned run from its bundle and finish with it.
_pulse_reconciliation_pids_raw() {
	local _scope="${1:-all}"
	local _wrapper_pids=""
	local _merge_pids=""
	local _emitted=""
	local _pid=""
	_wrapper_pids=$(_pulse_pids_raw)
	_merge_pids=$(_pulse_merge_pids_raw)
	if [[ "$_scope" != "standalone-merge" ]]; then
		while IFS= read -r _pid; do
			[[ "$_pid" =~ ^[0-9]+$ ]] || continue
			if ! _pulse_pid_list_contains "$_emitted" "$_pid"; then
				printf '%s\n' "$_pid"
				_emitted="${_emitted}${_emitted:+$'\n'}${_pid}"
			fi
		done <<<"$_wrapper_pids"
	fi
	while IFS= read -r _pid; do
		[[ "$_pid" =~ ^[0-9]+$ ]] || continue
		if [[ "$_scope" == "standalone-merge" ]] && _pulse_pid_descends_from "$_pid" "$_wrapper_pids"; then
			continue
		fi
		if ! _pulse_pid_list_contains "$_emitted" "$_pid"; then
			printf '%s\n' "$_pid"
			_emitted="${_emitted}${_emitted:+$'\n'}${_pid}"
		fi
	done <<<"$_merge_pids"
	return 0
}

_pulse_process_start_token() {
	local _pid="$1"
	local _stat_content=""
	local _stat_after_comm=""
	local _start_token=""
	[[ "$_pid" =~ ^[0-9]+$ ]] || return 1
	if [[ -r "/proc/${_pid}/stat" ]]; then
		_stat_content=$(<"/proc/${_pid}/stat") || _stat_content=""
		[[ -n "$_stat_content" ]] || return 1
		_stat_after_comm="${_stat_content##*) }"
		_start_token=$(printf '%s\n' "$_stat_after_comm" | awk '{print $20}') || _start_token=""
	else
		_start_token=$(LC_ALL=C ps -p "$_pid" -o lstart= 2>/dev/null | tr -s ' ') || _start_token=""
		_start_token="${_start_token#"${_start_token%%[![:space:]]*}"}"
		_start_token="${_start_token%"${_start_token##*[![:space:]]}"}"
	fi
	[[ -n "$_start_token" ]] || return 1
	printf '%s\n' "$_start_token"
	return 0
}

# Elapsed seconds for a PID from `ps -o etime=` ([[dd-]hh:]mm:ss). macOS ps has
# no etimes keyword. Returns 1 when the process is gone or the value is unusable.
_pulse_process_age_seconds() {
	local _pid="$1"
	local _elapsed=""
	local _days=0
	local _hours=0
	local _minutes=0
	local _seconds=0
	local _colons=""
	[[ "$_pid" =~ ^[0-9]+$ ]] || return 1
	_elapsed=$(ps -p "$_pid" -o etime= 2>/dev/null | tr -d ' ') || return 1
	[[ -n "$_elapsed" ]] || return 1
	if [[ "$_elapsed" == *-* ]]; then
		_days="${_elapsed%%-*}"
		_elapsed="${_elapsed#*-}"
	fi
	_colons="${_elapsed//[!:]/}"
	case "${#_colons}" in
	2) IFS=':' read -r _hours _minutes _seconds <<<"$_elapsed" ;;
	1) IFS=':' read -r _minutes _seconds <<<"$_elapsed" ;;
	*) _seconds="$_elapsed" ;;
	esac
	[[ "$_days" =~ ^[0-9]+$ && "$_hours" =~ ^[0-9]+$ ]] || return 1
	[[ "$_minutes" =~ ^[0-9]+$ && "$_seconds" =~ ^[0-9]+$ ]] || return 1
	printf '%s\n' "$((10#$_days * 86400 + 10#$_hours * 3600 + 10#$_minutes * 60 + 10#$_seconds))"
	return 0
}

# Capture PID plus process start time before signalling. A numeric PID alone is
# not a stable identity: a fast exit followed by PID reuse could otherwise let
# reconciliation signal an unrelated process during the TERM/KILL windows.
_pulse_reconciliation_identities() {
	local _scope="${1:-all}"
	local _pids=""
	local _pid=""
	local _start_token=""
	_pids=$(_pulse_reconciliation_pids_raw "$_scope")
	while IFS= read -r _pid; do
		[[ "$_pid" =~ ^[0-9]+$ ]] || continue
		if ! _start_token=$(_pulse_process_start_token "$_pid"); then
			if kill -0 "$_pid" 2>/dev/null; then
				_pl_err "Unable to capture stable identity for Pulse PID ${_pid}; refusing to signal it"
				return 1
			fi
			continue
		fi
		printf '%s\t%s\n' "$_pid" "$_start_token"
	done <<<"$_pids"
	return 0
}

_pulse_identity_is_reconciliation_process() {
	local _pid="$1"
	local _expected_start="$2"
	local _current_start=""
	local _command=""
	[[ "$_pid" =~ ^[0-9]+$ && -n "$_expected_start" ]] || return 1
	kill -0 "$_pid" 2>/dev/null || return 1
	_current_start=$(_pulse_process_start_token "$_pid") || return 1
	[[ "$_current_start" == "$_expected_start" ]] || return 1
	_command=$(ps -p "$_pid" -o command= 2>/dev/null || true)
	[[ "$_command" =~ $_PULSE_PATTERN || "$_command" =~ $_PULSE_MERGE_PATTERN ]] || return 1
	return 0
}

# Return only snapshot identities that are still alive, retain their original
# process start time, and still identify as Pulse runtime processes.
_pulse_snapshot_survivors() {
	local _identities="$1"
	local _pid=""
	local _start_token=""
	while IFS=$'\t' read -r _pid _start_token; do
		[[ -n "$_pid" && -n "$_start_token" ]] || continue
		if _pulse_identity_is_reconciliation_process "$_pid" "$_start_token"; then
			printf '%s\t%s\n' "$_pid" "$_start_token"
		fi
	done <<<"$_identities"
	return 0
}

_pulse_signal_snapshot() {
	local _signal="$1"
	local _identities="$2"
	local _pid=""
	local _start_token=""
	while IFS=$'\t' read -r _pid _start_token; do
		[[ -n "$_pid" && -n "$_start_token" ]] || continue
		_pulse_identity_is_reconciliation_process "$_pid" "$_start_token" || continue
		kill "-${_signal}" "$_pid" 2>/dev/null || true
	done <<<"$_identities"
	return 0
}

_pulse_identity_pids() {
	local _identities="$1"
	local _pid=""
	local _start_token=""
	while IFS=$'\t' read -r _pid _start_token; do
		[[ -n "$_pid" && -n "$_start_token" ]] || continue
		printf '%s\n' "$_pid"
	done <<<"$_identities"
	return 0
}

_pulse_pid_invokes_script() {
	local _pid="$1"
	local _script_path="$2"
	local _command_line=""
	local _command_arg=""
	local _command_name=""
	local _arg_index=0
	local _options_done=false
	[[ "$_pid" =~ ^[0-9]+$ && -n "$_script_path" ]] || return 1

	if [[ -r "/proc/${_pid}/cmdline" ]]; then
		while IFS= read -r -d '' _command_arg; do
			if [[ "$_arg_index" -eq 0 ]]; then
				[[ "$_command_arg" == "$_script_path" ]] && return 0
				_command_name="${_command_arg##*/}"
				case "$_command_name" in
				bash | dash | ksh | sh | zsh) ;;
				*) return 1 ;;
				esac
				_arg_index=1
				continue
			fi
			if [[ "$_options_done" == "false" ]]; then
				case "$_command_arg" in
				--)
					_options_done=true
					continue
					;;
				-*c*) return 1 ;;
				-*) continue ;;
				esac
			fi
			[[ "$_command_arg" == "$_script_path" ]] && return 0
			return 1
		done <"/proc/${_pid}/cmdline"
		return 1
	fi

	_command_line=$(ps -p "$_pid" -o command= 2>/dev/null) || _command_line=""
	case "$_command_line" in
	"$_script_path" | "$_script_path "*) return 0 ;;
	esac
	for _command_name in bash dash ksh sh zsh; do
		case "$_command_line" in
		"${_command_name} ${_script_path}" | "${_command_name} ${_script_path} "* | */"${_command_name} ${_script_path}" | */"${_command_name} ${_script_path} "*)
			return 0
			;;
		esac
	done
	return 1
}

# Verify a candidate PID against the activated runtime. Immutable production
# bundles expose an authoritative PID lease. All roots also require exact
# script invocation so an observer that merely mentions the wrapper path cannot
# satisfy setup's activated-runtime proof.
_pulse_pid_uses_active_runtime() {
	local _pid="$1"
	local _active_root=""
	local _bundles_root="${AIDEVOPS_RUNTIME_BUNDLES_DIR:-${HOME}/.aidevops/runtime-bundles}"
	local _physical_bundles_root=""
	local _bundle_dir=""
	local _bundle_id=""
	local _lease_file=""
	local _lease_root=""
	local _active_link_script="${_PULSE_ACTIVE_AGENTS_LINK%/}/scripts/pulse-wrapper.sh"
	[[ "$_pid" =~ ^[0-9]+$ ]] || return 1
	if ! _pulse_pid_invokes_script "$_pid" "$_PULSE_SCRIPT" &&
		! _pulse_pid_invokes_script "$_pid" "$_active_link_script"; then
		return 1
	fi
	_active_root=$(cd "$_PULSE_AGENTS_DIR" 2>/dev/null && pwd -P) || return 1
	if [[ -d "$_bundles_root" ]]; then
		_physical_bundles_root=$(cd "$_bundles_root" 2>/dev/null && pwd -P) || return 1
		_bundle_dir="${_active_root%/agents}"
		if [[ "$_bundle_dir" != "$_active_root" && "${_bundle_dir%/*}" == "$_physical_bundles_root" ]]; then
			_bundle_id="${_bundle_dir##*/}"
			_lease_file="${_physical_bundles_root}/.leases/${_bundle_id}/${_pid}"
			[[ -r "$_lease_file" ]] || return 1
			IFS= read -r _lease_root <"$_lease_file" || return 1
			[[ "$_lease_root" == "$_active_root" ]] && return 0
			return 1
		fi
	fi
	return 0
}

_pulse_find_active_runtime_pid_since() {
	local _baseline_pids="$1"
	local _current_pids=""
	local _pid=""
	_current_pids=$(_pulse_pids)
	while IFS= read -r _pid; do
		[[ "$_pid" =~ ^[0-9]+$ ]] || continue
		_pulse_pid_list_contains "$_baseline_pids" "$_pid" && continue
		if _pulse_pid_uses_active_runtime "$_pid"; then
			printf '%s\n' "$_pid"
			return 0
		fi
	done <<<"$_current_pids"
	return 1
}

# _pulse_emit_pid: print one PID while tolerating early-closing consumers.
#
# Watchdog/status callers may pipe PID lists into consumers that intentionally
# exit after the first match. Bash's printf reports EPIPE as noisy "Broken pipe"
# stderr output unless stderr is suppressed at the emit site. Callers ignore
# SIGPIPE for the emit loop and restore the prior trap only when the loop
# completes. After a closed consumer they leave SIGPIPE ignored: bash 3.2
# printf keeps the failed write in its stdio buffer and flushes it at exit, so
# the default disposition would kill the producer with status 141. Return 1 to
# tell the caller to stop emitting without treating the closed pipe as
# discovery failure.
_pulse_emit_pid() {
	local _pid="$1" _rc=0
	printf '%s\n' "$_pid" 2>/dev/null || _rc=$?
	[[ "$_rc" -eq 0 ]] || return 1
	return 0
}

_pulse_restore_pipe_trap() {
	local _pipe_trap="$1"
	if [[ "$_pipe_trap" == *"trap -- '' SIGPIPE"* || "$_pipe_trap" == *"trap -- '' PIPE"* ]]; then
		trap '' PIPE
	else
		trap - PIPE
	fi
	return 0
}

# _pulse_pids: print only top-level MAIN pulse PIDs (one per line). Subshells
# of a running pulse cycle inherit the parent's argv so naive pgrep over-counts.
# This function filters to PIDs whose PARENT command is NOT itself
# pulse-wrapper.sh, eliminating the subshell false positives that trigger
# spurious "MULTIPLE pulse instances detected" warnings (GH#21549, GH#21581),
# AND filters out short-lived sidecar roles (--merge-only, --self-check,
# --dry-run, --canary, GH#21903) so they don't consume threshold slots
# reserved for legitimate t2774 main-pulse overlap.
#
# Three-layer filter:
#   Layer 1 (subshell guard, fast path): if PPID=1 (init/launchd), the process
#     is a canonical top-level instance — include unless filtered by Layer 3.
#     Subshells always have PPID = the pulse PID (> 1), so PPID=1 is a reliable
#     signal for production instances started by the system process manager
#     (launchd on macOS, systemd/init on Linux).
#   Layer 2 (subshell guard, fallback): for manually-started instances
#     (PPID != 1), skip PIDs whose parent command itself contains
#     pulse-wrapper.sh, unless it is a shell -c launcher (cron/bash -lc).
#     A launcher mentions the script but is not itself a running wrapper.
#   Layer 3 (sidecar guard, GH#21903): skip PIDs whose argv contains any
#     sidecar role flag. Sidecars are categorically different from main
#     pulse cycles and reported separately by _pulse_pids_sidecar.
#
# Empty output = no main pulse running.
# _stop_all uses _pulse_pids_raw (not this function) so it still SIGTERMs
# all pulse processes including subshells AND sidecars on `stop`.
_pulse_command_is_launcher() {
	local _command="$1"
	[[ "$_command" =~ ^[^[:space:]]*([[:space:]]+--?[[:alnum:]-]+)*[[:space:]]+-[[:alnum:]]*c[[:alnum:]]*([[:space:]]|$) ]] || return 1
	return 0
}

_pulse_parent_is_wrapper() {
	local _parent_cmd="$1"
	[[ "$_parent_cmd" =~ pulse-wrapper\.sh ]] || return 1
	# Shell -c/-lc/-cl or separate -l -c options can mention the child's path.
	# Actual Bash wrapper subshells retain the script argv, not a -c string.
	_pulse_command_is_launcher "$_parent_cmd" && return 1
	return 0
}

# True when PID is the async post-dispatch housekeeping run recorded in its
# lock. Its stages run up to PREFLIGHT_GROUP_TIMEOUT each, so a healthy run
# often lasts over an hour; counted as a cycle it reached the reconcile drain
# ceiling and made setup replace a young in-flight cycle. A process that
# started after the marker was written is a reused PID, not that run.
_pulse_pid_is_async_housekeeping() {
	local _pid="$1"
	local _pid_file="${_PULSE_HOUSEKEEPING_LOCK_DIR}/async-pid"
	local _lock_pid=""
	local _written=""
	local _age=""
	local _now=""
	[[ "$_pid" =~ ^[0-9]+$ && -f "$_pid_file" ]] || return 1
	IFS= read -r _lock_pid <"$_pid_file" 2>/dev/null || true
	[[ "$_lock_pid" =~ ^[0-9]+$ && "$_lock_pid" == "$_pid" ]] || return 1
	if ! declare -F _file_mtime_epoch >/dev/null 2>&1; then
		# shellcheck source=./portable-stat.sh
		source "${BASH_SOURCE[0]%/*}/portable-stat.sh" || return 1
	fi
	_written=$(_file_mtime_epoch "$_pid_file") || return 1
	_age=$(_pulse_process_age_seconds "$_pid") || return 1
	_now=$(date +%s 2>/dev/null) || return 1
	[[ "$_written" =~ ^[0-9]+$ && "$_now" =~ ^[0-9]+$ ]] || return 1
	# Whole-second ps/mtime granularity: allow 2s between fork and the write.
	[[ $((_now - _age)) -le $((_written + 2)) ]] || return 1
	return 0
}

# Print the live async housekeeping PID, if any.
_pulse_async_housekeeping_pid() {
	local _pid=""
	local _cmd=""
	[[ -f "${_PULSE_HOUSEKEEPING_LOCK_DIR}/async-pid" ]] || return 1
	IFS= read -r _pid <"${_PULSE_HOUSEKEEPING_LOCK_DIR}/async-pid" 2>/dev/null || true
	[[ "$_pid" =~ ^[0-9]+$ ]] || return 1
	_cmd=$(ps -p "$_pid" -o command= 2>/dev/null) || return 1
	[[ "$_cmd" =~ $_PULSE_PATTERN ]] || return 1
	_pulse_pid_is_async_housekeeping "$_pid" || return 1
	printf '%s\n' "$_pid"
	return 0
}

_pulse_pids() {
	local _pids="" _pid="" _ppid="" _ppid_cmd="" _cmd="" _pipe_trap="" _consumer_closed=0
	_pids=$(_pulse_pids_raw)
	[[ -z "$_pids" ]] && return 0
	_pipe_trap=$(trap -p PIPE || true)
	trap '' PIPE
	while read -r _pid; do
		_cmd=$(ps -p "$_pid" -o command= 2>/dev/null)
		# pgrep can also match the launcher itself; it is not a pulse cycle.
		_pulse_command_is_launcher "$_cmd" && continue
		_ppid=$(ps -p "$_pid" -o ppid= 2>/dev/null | tr -d ' ')
		[[ -z "$_ppid" || "$_ppid" == "0" ]] && continue
		# Async housekeeping guard: the one subshell that outlives its cycle
		# and is reparented to init/launchd (or a subreaper) is not a cycle.
		_pulse_pid_is_async_housekeeping "$_pid" && continue
		# Layer 1 (fast path): process started by init/launchd (PPID=1) is the
		# canonical top-level instance. Subshells of pulse always have PPID = the
		# pulse PID itself (> 1), never 1.
		if [[ "$_ppid" == "1" ]]; then
			# Layer 3 (sidecar guard): skip if argv contains a sidecar flag.
			[[ "$_cmd" =~ $_PULSE_SIDECAR_FLAGS_RE ]] && continue
			_pulse_emit_pid "$_pid" || { _consumer_closed=1; break; }
			continue
		fi
		# Layer 2 (fallback for manually-started instances): skip PIDs whose
		# parent command contains pulse-wrapper.sh (= direct subshell of pulse).
		_ppid_cmd=$(ps -p "$_ppid" -o command= 2>/dev/null)
		_pulse_parent_is_wrapper "$_ppid_cmd" && continue
		# Layer 3 (sidecar guard): also skip non-launchd-started sidecars
		# (manual --merge-only invocations during testing or debugging).
		[[ "$_cmd" =~ $_PULSE_SIDECAR_FLAGS_RE ]] && continue
		_pulse_emit_pid "$_pid" || { _consumer_closed=1; break; }
	done <<<"$_pids"
	[[ "$_consumer_closed" -eq 1 ]] || _pulse_restore_pipe_trap "$_pipe_trap"
	return 0
}

# _pulse_pids_sidecar: print only top-level SIDECAR pulse PIDs (one per line).
# Mirror of _pulse_pids but inverts Layer 3 — emit only PIDs whose argv
# matches _PULSE_SIDECAR_FLAGS_RE. Used by _status to display sidecars
# informationally without counting them toward the PILE-UP threshold.
# Subshell guards (Layers 1 and 2) still apply — sidecars run as top-level
# launchd-spawned processes (PPID=1), never as subshells of a main pulse.
_pulse_pids_sidecar() {
	local _pids="" _pid="" _ppid="" _ppid_cmd="" _cmd="" _pipe_trap="" _consumer_closed=0
	_pids=$(_pulse_pids_raw)
	[[ -z "$_pids" ]] && return 0
	_pipe_trap=$(trap -p PIPE || true)
	trap '' PIPE
	while read -r _pid; do
		_cmd=$(ps -p "$_pid" -o command= 2>/dev/null)
		_pulse_command_is_launcher "$_cmd" && continue
		_ppid=$(ps -p "$_pid" -o ppid= 2>/dev/null | tr -d ' ')
		[[ -z "$_ppid" || "$_ppid" == "0" ]] && continue
		if [[ "$_ppid" != "1" ]]; then
			_ppid_cmd=$(ps -p "$_ppid" -o command= 2>/dev/null)
			_pulse_parent_is_wrapper "$_ppid_cmd" && continue
		fi
		if [[ "$_cmd" =~ $_PULSE_SIDECAR_FLAGS_RE ]]; then
			_pulse_emit_pid "$_pid" || { _consumer_closed=1; break; }
		fi
	done <<<"$_pids"
	[[ "$_consumer_closed" -eq 1 ]] || _pulse_restore_pipe_trap "$_pipe_trap"
	return 0
}

# _is_running: exit 0 if any pulse PID alive, 1 otherwise.
_is_running() {
	local _pids
	_pids=$(_pulse_pids)
	[[ -n "$_pids" ]]
}

# _stop_all: terminate every pulse PID. SIGTERM first, escalate to SIGKILL
# if any survive after _PULSE_SIGTERM_WAIT seconds. Idempotent.
# Uses _pulse_pids_raw (not _pulse_pids) so that subshells of the pulse cycle
# are included in both the display list and the survivor check (GH#21549).
_stop_all() {
	local _pids
	_pids=$(_pulse_pids_raw)
	if [[ -z "$_pids" ]]; then
		return 0
	fi

	_pl_info "Stopping pulse instance(s): $(echo "$_pids" | tr '\n' ' ')"
	# SIGTERM: allow graceful shutdown (release locks, write state).
	# pkill returns 0 if any matched, 1 if none — ignore both.
	pkill -TERM -f "$_PULSE_PATTERN" 2>/dev/null || true
	sleep "$_PULSE_SIGTERM_WAIT"

	# Escalate if any survived — check ALL processes including subshells.
	local _survivors
	_survivors=$(_pulse_pids_raw)
	if [[ -n "$_survivors" ]]; then
		_pl_warn "SIGTERM timeout, escalating to SIGKILL: $(echo "$_survivors" | tr '\n' ' ')"
		pkill -KILL -f "$_PULSE_PATTERN" 2>/dev/null || true
		sleep 1
	fi

	# Final check — use raw to catch any residual including subshells.
	local _residual
	_residual=$(_pulse_pids_raw)
	if [[ -n "$_residual" ]]; then
		_pl_err "Failed to stop pulse after SIGKILL — residual PIDs: $(echo "$_residual" | tr '\n' ' ')"
		return 1
	fi
	return 0
}

# Stop only the processes present at the beginning of setup reconciliation.
# Unlike _stop_all, the final check intentionally ignores later PIDs: launchd
# KeepAlive may immediately create the intended active-bundle replacement.
# Optional scope: see _pulse_reconciliation_pids_raw.
_stop_reconciliation_processes() {
	local _scope="${1:-all}"
	local _identities=""
	local _survivors=""
	local _residual=""
	local _display_pids=""
	if ! _identities=$(_pulse_reconciliation_identities "$_scope"); then
		return 1
	fi
	[[ -n "$_identities" ]] || return 0

	_display_pids=$(_pulse_identity_pids "$_identities" | tr '\n' ' ')
	if [[ "$_scope" == "standalone-merge" ]]; then
		_pl_info "Retiring pre-activation standalone merge routine(s): ${_display_pids}"
	else
		_pl_info "Stopping pre-reconciliation Pulse process(es): ${_display_pids}"
	fi
	_survivors=$(_pulse_snapshot_survivors "$_identities")
	_pulse_signal_snapshot TERM "$_survivors"
	sleep "$_PULSE_SIGTERM_WAIT"
	_survivors=$(_pulse_snapshot_survivors "$_identities")
	if [[ -n "$_survivors" ]]; then
		_display_pids=$(_pulse_identity_pids "$_survivors" | tr '\n' ' ')
		_pl_warn "SIGTERM timeout, escalating pre-reconciliation PIDs to SIGKILL: ${_display_pids}"
		_pulse_signal_snapshot KILL "$_survivors"
		sleep 1
	fi

	_residual=$(_pulse_snapshot_survivors "$_identities")
	if [[ -n "$_residual" ]]; then
		_display_pids=$(_pulse_identity_pids "$_residual" | tr '\n' ' ')
		_pl_err "Failed to retire pre-reconciliation Pulse processes after SIGKILL — residual PIDs: ${_display_pids}"
		return 1
	fi
	return 0
}

# GH#37907: print the heartbeat age when PID owns the instance lock and its
# supervisor heartbeat is fresh. This is the elastic dispatch lease test in
# pulse-watchdog.sh _pulse_dispatch_lease_active, bound to the evaluated PID.
# A missing, foreign, malformed, future-dated or stale lease returns 1.
_pulse_owner_lease_fresh_age() {
	local _pid="$1"
	local _owner=""
	local _heartbeat=""
	local _now=""
	[[ "$_pid" =~ ^[0-9]+$ ]] || return 1
	read -r _owner 2>/dev/null <"${_PULSE_LOCK_DIR}/pid" || return 1
	[[ "$_owner" == "$_pid" ]] || return 1
	read -r _heartbeat 2>/dev/null <"${_PULSE_LOCK_DIR}/supervisor_heartbeat_epoch" || return 1
	[[ "$_heartbeat" =~ ^[1-9][0-9]*$ ]] || return 1
	_now=$(date +%s 2>/dev/null) || return 1
	[[ "$_now" =~ ^[0-9]+$ ]] || return 1
	[[ "$_heartbeat" -le "$_now" && $((_now - _heartbeat)) -le "$_PULSE_LOCK_MAX_AGE" ]] || return 1
	printf '%s\n' "$((_now - _heartbeat))"
	return 0
}

# GH#39682: print the LLM-lock age when PID runs the LLM supervisor under a
# fresh LLM lock (LOCKDIR.llm). The supervising wrapper releases the instance
# lock before that phase (t2774), so it never holds an owner heartbeat lease,
# and its process age includes the whole deterministic phase before it. The
# pid file is written when the lock is taken (pulse-wrapper-cycle.sh
# _pulse_maybe_run_llm_supervisor), so its mtime dates the supervisor run. A
# process that started after that write is a reused PID. A missing, foreign,
# future-dated or stale lock returns 1.
_pulse_supervisor_lease_fresh_age() {
	local _pid="$1"
	local _pid_file="${_PULSE_LOCK_DIR}.llm/pid"
	local _owner=""
	local _written=""
	local _age=""
	local _now=""
	[[ "$_pid" =~ ^[0-9]+$ && -f "$_pid_file" ]] || return 1
	read -r _owner 2>/dev/null <"$_pid_file" || return 1
	[[ "$_owner" == "$_pid" ]] || return 1
	if ! declare -F _file_mtime_epoch >/dev/null 2>&1; then
		# shellcheck source=./portable-stat.sh
		source "${BASH_SOURCE[0]%/*}/portable-stat.sh" || return 1
	fi
	_written=$(_file_mtime_epoch "$_pid_file") || return 1
	_age=$(_pulse_process_age_seconds "$_pid") || return 1
	_now=$(date +%s 2>/dev/null) || return 1
	[[ "$_written" =~ ^[0-9]+$ && "$_age" =~ ^[0-9]+$ && "$_now" =~ ^[0-9]+$ ]] || return 1
	[[ "$_written" -le "$_now" && $((_now - _written)) -le "$_PULSE_LOCK_MAX_AGE" ]] || return 1
	# Whole-second ps/mtime granularity: allow 2s between fork and the write.
	[[ $((_now - _age)) -le $((_written + 2)) ]] || return 1
	printf '%s\n' "$((_now - _written))"
	return 0
}

# GH#37907: ask the deferred lock owner to stop at its next candidate boundary
# (pulse-dispatch-lib.sh _pulse_drain_requested_bundle). The marker lives in
# the owner's lock directory, so releasing the lock removes it, and it names
# the owner PID so a later lock holder never honours it. Best effort: a lock
# released meanwhile leaves the cycle to finish on its own.
# GH#39682: an optional third argument names another lock directory; the LLM
# lock gets the same marker so a drained supervisor skips its recycle dispatch
# (pulse-wrapper-cycle.sh _pulse_llm_drain_requested).
_pulse_request_cycle_drain() {
	local _pid="$1"
	local _bundle="$2"
	local _lockdir="${3:-$_PULSE_LOCK_DIR}"
	local _temporary=""
	[[ "$_pid" =~ ^[0-9]+$ && -d "$_lockdir" ]] || return 1
	_temporary=$(mktemp "${_lockdir}/drain_requested.XXXXXX" 2>/dev/null) || return 1
	if printf 'owner=%s\nbundle=%s\n' "$_pid" "$_bundle" >"$_temporary" 2>/dev/null &&
		mv -f "$_temporary" "${_lockdir}/drain_requested" 2>/dev/null; then
		return 0
	fi
	rm -f "$_temporary" 2>/dev/null || true
	return 1
}

# GH#34452: decide whether setup reconciliation leaves running Pulse processes
# alone. A main Pulse executes one immutable bundle (physical script directory
# plus runtime lease), so a cycle started before activation can finish safely;
# killing it on every setup run discarded up to ~26 minutes of cycle work and
# the dispatch it was about to make. Defer only when a loaded scheduler starts the
# stable activation link after the cycle exits and every earlier-bundle main
# PID is younger than the drain ceiling. The caller still retires standalone
# merge routines, which run from the stable link rather than a leased bundle.
# The async housekeeping run is not a cycle and never sets the ceiling for one
# (_pulse_pids excludes it); it only decides the case where no cycle runs.
# GH#37907: an elastic cycle legitimately outlives the ceiling, so a PID at or
# past it still drains while it owns the instance lock with a fresh heartbeat
# lease, up to the hard cap. A deferred lock owner is asked to stop at its next
# candidate boundary so the activated bundle starts within about one candidate.
# GH#39682: a supervising wrapper has released the instance lock, so the
# activated bundle already starts at the next tick; killing it only discarded
# the LLM session. A fresh LLM lock lease counts like a heartbeat lease, and
# its owner gets a drain marker so it skips the post-supervisor recycle fill.
# Returns 0 to leave the Pulse process trees running, 1 to continue with
# immediate replacement.
_pulse_reconcile_defers_to_cycle_boundary() {
	local _main_pids=""
	local _pid=""
	local _age=""
	local _lease_age=""
	local _lease_kind=""
	local _lock_owner=""
	local _drain_owner=""
	local _llm_owner=""
	local _supervisor_drain_owner=""
	local _draining=""
	local _current=""
	[[ "$_PULSE_RECONCILE_DRAIN" != "0" ]] || return 1
	if ! _pulse_launchd_supervisor_loaded && ! _pulse_systemd_supervisor_loaded; then
		return 1
	fi
	_main_pids=$(_pulse_pids)
	if [[ -z "$_main_pids" ]]; then
		# No cycle runs. A young housekeeping run finishes on its own bundle
		# and the scheduler starts the activated bundle at its next interval; one
		# at or above the ceiling is replaced with everything else, as before.
		_pid=$(_pulse_async_housekeeping_pid) || return 1
		_age=$(_pulse_process_age_seconds "$_pid") || return 1
		if [[ "$_age" -ge "$_PULSE_RECONCILE_DRAIN_MAX_AGE" ]]; then
			_pl_info "Async housekeeping PID ${_pid} has run ${_age}s (drain ceiling ${_PULSE_RECONCILE_DRAIN_MAX_AGE}s) with no cycle running; replacing it now"
			return 1
		fi
		_pl_info "Deferring Pulse start to the scheduler interval: no cycle is running; async housekeeping PID ${_pid} (${_age}s) finishes on its own bundle"
		return 0
	fi
	while IFS= read -r _pid; do
		[[ "$_pid" =~ ^[0-9]+$ ]] || continue
		if _pulse_pid_uses_active_runtime "$_pid"; then
			_current="${_current}${_current:+ }${_pid}"
			continue
		fi
		if ! _age=$(_pulse_process_age_seconds "$_pid"); then
			_pl_info "Pulse PID ${_pid} age is unavailable; using immediate replacement"
			return 1
		fi
		if [[ "$_age" -ge "$_PULSE_RECONCILE_DRAIN_MAX_AGE" ]]; then
			if _lease_age=$(_pulse_owner_lease_fresh_age "$_pid"); then
				_lease_kind="heartbeat"
			elif _lease_age=$(_pulse_supervisor_lease_fresh_age "$_pid"); then
				_lease_kind="llm_lock"
			else
				_pl_info "Pulse PID ${_pid} has run ${_age}s (drain ceiling ${_PULSE_RECONCILE_DRAIN_MAX_AGE}s) without a fresh owner heartbeat lease or LLM supervisor lease; replacing it now"
				return 1
			fi
			if [[ "$_age" -ge "$_PULSE_RECONCILE_DRAIN_HARD_CAP" ]]; then
				_pl_info "Pulse PID ${_pid} has run ${_age}s (drain hard cap ${_PULSE_RECONCILE_DRAIN_HARD_CAP}s, ${_lease_kind} ${_lease_age}s); replacing it now"
				return 1
			fi
			if [[ "$_lease_kind" == "heartbeat" ]]; then
				_pl_info "Pulse PID ${_pid} deferring: elastic owner lease fresh (age ${_age}s, heartbeat ${_lease_age}s)"
			else
				_pl_info "Pulse PID ${_pid} deferring: LLM supervisor lease fresh (age ${_age}s, llm_lock ${_lease_age}s)"
			fi
		fi
		if [[ -z "$_lock_owner" ]]; then
			read -r _lock_owner 2>/dev/null <"${_PULSE_LOCK_DIR}/pid" || _lock_owner="none"
		fi
		[[ "$_lock_owner" != "$_pid" ]] || _drain_owner="$_pid"
		if [[ -z "$_llm_owner" ]]; then
			read -r _llm_owner 2>/dev/null <"${_PULSE_LOCK_DIR}.llm/pid" || _llm_owner="none"
		fi
		[[ "$_llm_owner" != "$_pid" ]] || _supervisor_drain_owner="$_pid"
		_draining="${_draining}${_draining:+ }${_pid} (${_age}s)"
	done <<<"$_main_pids"
	if [[ -n "$_draining" ]]; then
		_pl_info "Deferring Pulse replacement to the cycle boundary: earlier-bundle cycle ${_draining} keeps running; scheduler starts bundle $(_pulse_runtime_bundle_id) when it exits"
		if [[ -n "$_drain_owner" && "$_PULSE_RECONCILE_DRAIN_REQUEST" != "0" ]]; then
			if _pulse_request_cycle_drain "$_drain_owner" "$(_pulse_runtime_bundle_id)"; then
				_pl_info "Requested cooperative drain: lock owner PID ${_drain_owner} stops at its next candidate boundary"
			else
				_pl_info "Cooperative drain request for PID ${_drain_owner} was not recorded; the cycle finishes at its natural end"
			fi
		fi
		if [[ -n "$_supervisor_drain_owner" && "$_PULSE_RECONCILE_DRAIN_REQUEST" != "0" ]] &&
			_pulse_request_cycle_drain "$_supervisor_drain_owner" "$(_pulse_runtime_bundle_id)" "${_PULSE_LOCK_DIR}.llm"; then
			_pl_info "Requested supervisor drain: LLM lock owner PID ${_supervisor_drain_owner} finishes its supervisor run without recycle dispatch"
		fi
	elif [[ -n "$_current" ]]; then
		_pl_info "Pulse already running from the activated bundle (PID ${_current})"
	else
		return 1
	fi
	return 0
}

# _pulse_launch_unmanaged: launch pulse in background via nohup.
_pulse_launch_unmanaged() {
	mkdir -p "${_PULSE_LOG%/*}"

	# t2994: cache priming moved into pulse-wrapper.sh::main() with a
	# staleness gate. The original t2992 hook here never fired under
	# launchd-managed pulse on macOS because launchd's KeepAlive
	# auto-respawns inside this helper's stop→sleep→start window, so
	# _start's _is_running early-return skipped priming entirely. The
	# in-pulse hook fires regardless of how pulse boots (manual restart,
	# launchd respawn, aidevops update, setup.sh ensure-running).

	# GH#20580: set AIDEVOPS_PULSE_SOURCE so pulse-wrapper.sh records this
	# invocation as "lifecycle-helper" in its invocation_sources counter.
	AIDEVOPS_PULSE_SOURCE=lifecycle-helper nohup "$_PULSE_SCRIPT" >>"$_PULSE_LOG" 2>&1 &
	disown 2>/dev/null || true

	# Give nohup a moment to fork and let pulse-wrapper emit its startup banner.
	sleep 1
	return 0
}

_pulse_require_script() {
	if [[ ! -x "$_PULSE_SCRIPT" ]]; then
		_pl_err "pulse-wrapper.sh not found or not executable: $_PULSE_SCRIPT"
		return 2
	fi
	return 0
}

# _start: launch pulse in background via nohup. No-op if already running.
_start() {
	if _is_running; then
		_pl_info "Pulse already running (PIDs: $(_pulse_pids | tr '\n' ' '))"
		return 0
	fi

	_pulse_require_script || return $?
	_pulse_launch_unmanaged

	if _is_running; then
		_pl_ok "Pulse started (PID: $(_pulse_pids | sed -n '1p'))"
		return 0
	fi
	_pl_err "Pulse failed to start — check $_PULSE_LOG"
	return 1
}

_start_activated_runtime() {
	local active_pid=""
	if active_pid=$(_pulse_find_active_runtime_pid_since ""); then
		_pl_info "Pulse already running from the activated bundle (PID ${active_pid})"
		return 0
	fi
	_pulse_require_script || return $?
	_pulse_launch_unmanaged
	# The unmanaged runtime may publish its lease after the first probe.
	if active_pid=$(_pulse_wait_for_launchd_runtime ""); then
		_pl_ok "Pulse is running from the activated bundle (PID ${active_pid})"
		return 0
	fi
	_pl_err "Pulse started but its activated runtime bundle could not be verified"
	return 1
}

# _restart: force stop + start. Honours AIDEVOPS_SKIP_PULSE_RESTART env opt-out.
_restart() {
	if [[ "${AIDEVOPS_SKIP_PULSE_RESTART:-0}" == "1" ]]; then
		_pl_info "AIDEVOPS_SKIP_PULSE_RESTART=1 — skipping pulse restart"
		return 0
	fi

	_stop_all || return $?
	sleep "$_PULSE_RESTART_WAIT"
	_start
}

# _restart_if_running: canonical entry point for update/deploy flows.
# No-op if pulse isn't running (user hasn't enabled it yet, or has it stopped).
# Otherwise full stop + start to pick up fresh code.
_restart_if_running() {
	if [[ "${AIDEVOPS_SKIP_PULSE_RESTART:-0}" == "1" ]]; then
		_pl_info "AIDEVOPS_SKIP_PULSE_RESTART=1 — skipping pulse restart-if-running"
		return 0
	fi

	if ! _is_running; then
		# Not running — nothing to restart. Silent success.
		return 0
	fi

	_pl_info "Restarting pulse to load updated scripts..."
	_stop_all || return $?
	sleep "$_PULSE_RESTART_WAIT"
	_start
}

# _reconcile_managed: setup-only lifecycle path. The shared transition lock
# prevents a concurrent activation/restart interleave from leaving an older
# Pulse revision running. Re-resolve after the restart delay in case a waiting
# activation won the lock immediately before this process.
_reconcile_managed() {
	local runtime_module="${_PULSE_AGENTS_DIR}/scripts/setup/modules/agent-runtime.sh"
	local pulse_label="${AIDEVOPS_PULSE_LAUNCHD_LABEL:-com.aidevops.aidevops-supervisor-pulse}"
	local reconcile_rc=0
	local bundle_id=""
	local supervisor_disabled=false
	local disabled_residual=""

	if [[ ! -r "$runtime_module" ]]; then
		_pl_err "Runtime transition support is missing from the activated bundle"
		return 2
	fi
	# shellcheck source=setup/modules/agent-runtime.sh
	source "$runtime_module"
	if ! aidevops_runtime_transition_lock_acquire; then
		_pl_err "Unable to acquire the runtime transition lock"
		return 1
	fi

	if [[ "${AIDEVOPS_PULSE_MANAGED_ENABLED:-false}" != "true" || -f "$HOME/.aidevops/logs/pulse-session.stop" ]]; then
		supervisor_disabled=true
	elif _pulse_launchd_supervisor_disabled; then
		supervisor_disabled=true
	fi

	if ! _pulse_refresh_active_runtime; then
		_pl_err "Unable to resolve the active runtime bundle"
		reconcile_rc=1
	elif [[ "$supervisor_disabled" == "true" ]]; then
		_stop_reconciliation_processes || reconcile_rc=$?
		disabled_residual=$(_pulse_reconciliation_pids_raw)
		if [[ "$reconcile_rc" -eq 0 && -n "$disabled_residual" ]]; then
			_pl_err "Pulse supervisor is disabled but runtime processes remain: $(printf '%s\n' "$disabled_residual" | tr '\n' ' ')"
			reconcile_rc=1
		fi
		[[ "$reconcile_rc" -eq 0 ]] && _pl_info "Pulse remains stopped because its supervisor is disabled"
	elif _pulse_reconcile_defers_to_cycle_boundary; then
		# The owning scheduler starts the activated bundle after the cycle exits.
		_stop_reconciliation_processes standalone-merge || reconcile_rc=$?
	elif _pulse_launchd_daemon_unregistered "$pulse_label"; then
		_pl_err "System LaunchDaemon plist $(launchd_daemon_plist_path "$pulse_label") exists but $(launchd_daemon_target "$pulse_label") is not registered; re-run with AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=1 aidevops update to re-bootstrap it (refusing unmanaged fallback)"
		reconcile_rc=1
	elif _pulse_reconcile_defers_to_system_daemon "$pulse_label"; then
		bundle_id=$(_pulse_runtime_bundle_id)
		_pl_info "Deferring Pulse activation to registered system LaunchDaemon $(_pulse_launchd_target "$pulse_label"): sudo kickstart requires explicit opt-in and cached credentials; next scheduler tick starts bundle ${bundle_id}"
		_stop_reconciliation_processes standalone-merge || reconcile_rc=$?
	else
		_stop_reconciliation_processes || reconcile_rc=$?
		if [[ "$reconcile_rc" -eq 0 ]]; then
			sleep "$_PULSE_RESTART_WAIT"
			if ! _pulse_refresh_active_runtime; then
				_pl_err "Unable to re-resolve the active runtime bundle before Pulse start"
				reconcile_rc=1
			else
				bundle_id=$(_pulse_runtime_bundle_id)
				_pl_info "Starting Pulse from activated runtime bundle ${bundle_id}"
				_pulse_start_managed || reconcile_rc=$?
			fi
		fi
	fi

	aidevops_runtime_transition_lock_release
	[[ "$reconcile_rc" -eq 0 ]] || return "$reconcile_rc"
	return 0
}

# _status: human-readable PID + age. Reports lock-holder PID and warns ONLY
# when the alive-PID count exceeds AIDEVOPS_PULSE_EXPECTED_MAX_INSTANCES
# (default 3 — see the constant block above for the t2774 design rationale).
#
# History note (GH#21433 → GH#21903):
#   GH#4513/GH#21433 originally framed coexistence of pulse-wrapper.sh PIDs as
#   a "singleton invariant violation". After t2774 (lock release before LLM
#   phase) and t3002 (post-write race fix) landed, brief coexistence of 2-3
#   PIDs is the EXPECTED steady state — not a violation. The warning was
#   firing on legitimate post-release overlap, training operators to ignore
#   it. GH#21903 reframes it as PILE-UP detection: warn only when the count
#   exceeds the threshold (genuine respawn-outpacing-cycle-completion pattern).
_status() {
	local _pids="" _sidecar_pids="" _housekeeping_pid=""
	_pids=$(_pulse_pids)
	_sidecar_pids=$(_pulse_pids_sidecar)
	_housekeeping_pid=$(_pulse_async_housekeeping_pid) || _housekeeping_pid=""
	if [[ -z "$_pids" && -z "$_sidecar_pids" && -z "$_housekeeping_pid" ]]; then
		printf 'Pulse: not running\n'
		return 0
	fi

	# Count MAIN PIDs only (sidecars are listed separately and don't count
	# toward the PILE-UP threshold, GH#21903).
	local _pid_count=0
	if [[ -n "$_pids" ]]; then
		_pid_count=$(printf '%s\n' "$_pids" | wc -l | tr -d ' ')
		[[ "$_pid_count" =~ ^[0-9]+$ ]] || _pid_count=0
	fi

	if [[ "$_pid_count" -eq 0 && -z "$_sidecar_pids" ]]; then
		printf 'Pulse: not running (async housekeeping only)\n'
	elif [[ "$_pid_count" -eq 0 ]]; then
		printf 'Pulse: not running (sidecar(s) only)\n'
	else
		printf 'Pulse: running (%s instance%s)\n' "$_pid_count" "$([[ $_pid_count -eq 1 ]] || printf 's')"
	fi

	# Read lock-holder PID for cross-reference (GH#21433 acceptance criterion).
	# AIDEVOPS_PULSE_LOCK_DIR overrides the default path — useful for tests
	# that must isolate from the real user lockdir (GH#21581).
	local _lockdir="$_PULSE_LOCK_DIR"
	local _lock_pid=""
	if [[ -f "${_lockdir}/pid" ]]; then
		_lock_pid=$(cat "${_lockdir}/pid" 2>/dev/null || echo "")
	fi
	if [[ -n "$_lock_pid" ]]; then
		printf '  Lock holder PID: %s\n' "$_lock_pid"
	elif [[ -n "$_pids" ]]; then
		# The instance lock is intentionally released BEFORE the LLM dispatch
		# session (pulse-wrapper.sh calls release_instance_lock before exec'ing
		# the LLM supervisor) so the next launchd respawn finds no lock and exits
		# immediately. An empty lockdir/pid while a pulse process is alive is
		# therefore expected during active LLM dispatch — it is NOT an error.
		printf '  Lock holder PID: (none — lock released for LLM dispatch; process alive)\n'
	else
		printf '  Lock holder PID: (LOCKDIR/pid missing or empty)\n'
	fi

	local _pid
	if [[ -n "$_pids" ]]; then
		while IFS= read -r _pid; do
			local _etime
			_etime=$(ps -p "$_pid" -o etime= 2>/dev/null | tr -d ' ')
			local _marker=""
			[[ "$_pid" == "$_lock_pid" ]] && _marker=" (lock holder)"
			printf '  PID %s%s (uptime %s)\n' "$_pid" "$_marker" "${_etime:-unknown}"
		done <<<"$_pids"
	fi

	# Sidecar listing (informational only — does NOT count toward PILE-UP).
	if [[ -n "$_sidecar_pids" ]]; then
		local _sidecar_count
		_sidecar_count=$(printf '%s\n' "$_sidecar_pids" | wc -l | tr -d ' ')
		[[ "$_sidecar_count" =~ ^[0-9]+$ ]] || _sidecar_count=0
		printf '  Sidecar%s: %s alive (excluded from PILE-UP threshold, GH#21903)\n' \
			"$([[ $_sidecar_count -eq 1 ]] || printf 's')" "$_sidecar_count"
		while IFS= read -r _pid; do
			local _setime="" _scmd="" _srole=""
			_setime=$(ps -p "$_pid" -o etime= 2>/dev/null | tr -d ' ')
			_scmd=$(ps -p "$_pid" -o command= 2>/dev/null)
			# Extract role flag from argv for the display label.
			_srole=$(printf '%s' "$_scmd" | grep -oE "$_PULSE_SIDECAR_FLAGS_RE" | sed -n '1p')
			printf '    PID %s [%s] (uptime %s)\n' "$_pid" "${_srole:-sidecar}" "${_setime:-unknown}"
		done <<<"$_sidecar_pids"
	fi

	# Async housekeeping (informational only — not a cycle, not counted).
	if [[ -n "$_housekeeping_pid" ]]; then
		local _hetime=""
		_hetime=$(ps -p "$_housekeeping_pid" -o etime= 2>/dev/null | tr -d ' ')
		printf '  Async housekeeping: PID %s (uptime %s; not a cycle, excluded from the instance count)\n' \
			"$_housekeeping_pid" "${_hetime:-unknown}"
	fi

	# PILE-UP check applies to MAIN count only — sidecars are categorically
	# different and counted separately above (GH#21903).
	if [[ "$_pid_count" -gt "$_PULSE_EXPECTED_MAX_INSTANCES" ]]; then
		_pl_warn "PILE-UP: $_pid_count main pulse-wrapper.sh processes alive (threshold $_PULSE_EXPECTED_MAX_INSTANCES, GH#21903)"
		_pl_warn "Up to $_PULSE_EXPECTED_MAX_INSTANCES is normal post-t2774 (lock released before LLM phase)."
		_pl_warn "Pile-up beyond that suggests launchd respawn outpacing cycle completion or hung LLM phases."
		_pl_warn "Sidecars (--merge-only / --self-check / --dry-run / --canary) are excluded from this count."
		_pl_warn "Recommendation: $(basename "$0") restart    # full stop+start to recover"
		# Exit non-zero so callers (scripts, monitoring) can detect the anomaly.
		return 3
	fi
	return 0
}

_usage() {
	cat <<'EOF'
Usage: pulse-lifecycle-helper.sh <command>

Commands:
  is-running            Exit 0 if pulse running, 1 if not.
  status                Print running PIDs and uptime.
  start                 Start pulse (no-op if already running).
  stop                  Stop all pulse instances.
  restart               Force stop + start.
  restart-if-running    Restart only if running; no-op otherwise.
  reconcile-managed     Reconcile with the active bundle and supervisor state.

Env:
  AIDEVOPS_SKIP_PULSE_RESTART=1            Skip restart operations.
  AIDEVOPS_PULSE_RESTART_WAIT=3            Seconds between stop and start.
  AIDEVOPS_PULSE_SIGTERM_WAIT=2            Seconds before escalating to SIGKILL.
  AIDEVOPS_PULSE_EXPECTED_MAX_INSTANCES=3  Status warn threshold (MAIN only;
                                           sidecars excluded — GH#21903).
  AIDEVOPS_AGENTS_DIR=<path>               Override ~/.aidevops/agents.
  AIDEVOPS_ACTIVE_AGENTS_LINK=<path>        Active runtime link for reconciliation.
  AIDEVOPS_PULSE_MANAGED_ENABLED=true       Allow reconcile-managed to start Pulse.
  AIDEVOPS_PULSE_RECONCILE_DRAIN=0          Replace an in-flight launchd cycle
                                            immediately (default 1 lets it finish).
  AIDEVOPS_PULSE_RECONCILE_DRAIN_MAX_AGE_S=3600
                                            Replace cycles at least this old now,
                                            unless the lock owner's heartbeat
                                            lease is fresh (GH#37907).
  AIDEVOPS_PULSE_RECONCILE_DRAIN_HARD_CAP_S=7200
                                            Replace even fresh-lease cycles at
                                            this age (default 4x lock max age).
  AIDEVOPS_PULSE_RECONCILE_DRAIN_REQUEST=0  Do not ask a deferred cycle to stop
                                            at its next candidate boundary.
  AIDEVOPS_PULSE_HOUSEKEEPING_LOCK_DIR=...  Override the async housekeeping lock (tests).
  AIDEVOPS_PULSE_MERGE_PROCESS_PATTERN=...  Override merge-routine match (tests).

Exit codes:
  0  Success
  1  Pulse not running (is-running only) / pulse failed to start
  2  Invalid subcommand or missing pulse-wrapper.sh
  3  status: main-pulse pile-up detected (count > threshold, GH#21433/GH#21903)
EOF
	return 0
}

main() {
	local _cmd="${1:-}"
	case "$_cmd" in
	is-running)
		_is_running && exit 0 || exit 1
		;;
	status)
		_status
		;;
	start)
		_start
		;;
	stop)
		_stop_all
		;;
	restart)
		_restart
		;;
	restart-if-running)
		_restart_if_running
		;;
	reconcile-managed)
		_reconcile_managed
		;;
	-h | --help | help | "")
		_usage
		exit 0
		;;
	*)
		_pl_err "Unknown command: $_cmd"
		_usage
		exit 2
		;;
	esac
}

# Only run main if executed directly (not sourced)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	main "$@"
fi
