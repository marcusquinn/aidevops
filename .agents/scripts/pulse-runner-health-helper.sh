#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# pulse-runner-health-helper.sh — Per-runner zero-attempt circuit breaker (t2897).
#
# When N consecutive "zero-attempt" worker dispatches happen on this runner,
# the breaker pauses dispatch on this machine and synchronously runs
# `aidevops update`. If the update changes the deployment and leaves it aligned with
# the local repo, the next pause check auto-resumes the breaker before pulse
# skips dispatch. If the update fails, the runner has a real local problem
# (broken install, gh auth, MCP failures, network) — stay paused and post a
# single advisory.
#
# A "zero-attempt" outcome means a dispatched worker never produced real
# work — the six signals are listed in the help text and recorded by callers.
# Deterministic launch faults (worker_signing_unavailable, worker_runtime_missing)
# use lower per-signal thresholds; see _rh_failure_threshold_for_signal.
# Workers that produce a commit, open a PR, or burn >5K tokens are real
# attempts and reset the counter — even if the work failed, the failure is
# brief/tier/codebase, not version skew.
#
# A second, windowed rule (GH#38977) catches runner defects that workers only
# discover after reasoning: a burst of distinct-issue runner_capability_unmet
# blockers plus a failing self-probe trips the same breaker (see help text).
#
# The breaker is per-runner: peer runners are unaffected. Cross-runner
# coordination already takes over naturally (no DISPATCH_CLAIM from a
# paused runner = peers see the issue as unclaimed).
#
# Subcommands:
#   record-outcome <signal> <issue>    — record a worker outcome (zero or non-zero attempt).
#   is-paused                          — exit 0 if breaker tripped, exit 1 if closed/recovered.
#   pause [--reason "<text>"]          — manually trip the breaker.
#   resume [--reason "<text>"]         — manually clear the breaker.
#   status [--json]                    — print human or JSON state summary.
#   help                               — show usage.
#
# State file: ~/.aidevops/cache/runner-health.json (v1 schema in brief).
# Advisory:   ~/.aidevops/advisories/runner-health-degraded.advisory
# Stamp:      ~/.aidevops/cache/runner-health-advisory.stamp (dedup).
#
# Environment overrides:
#   RUNNER_HEALTH_FAILURE_THRESHOLD          (default 10)
#   RUNNER_HEALTH_WINDOW_HOURS               (default 6)
#   RUNNER_HEALTH_BREAKER_RESUME_AFTER_UPDATE (default true)
#   RUNNER_HEALTH_NO_UPDATE_PAUSE_HOURS      (default 24)
#   RUNNER_HEALTH_DISABLED                   (default 0; set 1 to make all subcommands no-op)
#   RUNNER_HEALTH_TEST_NOW                   (test-only; ISO-8601 string used as "now")

set -euo pipefail

# Resolve script directory for sourcing siblings.
RUNNER_HEALTH_HELPER_DIR="${RUNNER_HEALTH_HELPER_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"

# Source shared color/print constants when available; otherwise guard.
# shellcheck source=./shared-constants.sh
# shellcheck disable=SC1091
if [[ -r "${RUNNER_HEALTH_HELPER_DIR}/shared-constants.sh" ]]; then
	source "${RUNNER_HEALTH_HELPER_DIR}/shared-constants.sh" || true
fi
# Local fallbacks for color codes and counter helper if shared-constants didn't load.
[[ -z "${RED+x}" ]] && RED=''
[[ -z "${GREEN+x}" ]] && GREEN=''
[[ -z "${YELLOW+x}" ]] && YELLOW=''
[[ -z "${NC+x}" ]] && NC=''

# Tunables.
RUNNER_HEALTH_FAILURE_THRESHOLD="${RUNNER_HEALTH_FAILURE_THRESHOLD:-10}"
RUNNER_HEALTH_WINDOW_HOURS="${RUNNER_HEALTH_WINDOW_HOURS:-6}"
RUNNER_HEALTH_BREAKER_RESUME_AFTER_UPDATE="${RUNNER_HEALTH_BREAKER_RESUME_AFTER_UPDATE:-true}"
RUNNER_HEALTH_NO_UPDATE_PAUSE_HOURS="${RUNNER_HEALTH_NO_UPDATE_PAUSE_HOURS:-24}"
RUNNER_HEALTH_DISABLED="${RUNNER_HEALTH_DISABLED:-0}"
# GH#38977: distinct issues ending BLOCKED runner_capability_unmet within the
# window make this runner a suspect; a failing self-probe then trips the
# breaker. 0 disables the rule.
RUNNER_HEALTH_CAPABILITY_BURST_MAX="${AIDEVOPS_RUNNER_CAPABILITY_BURST_MAX:-3}"
RUNNER_HEALTH_CAPABILITY_BURST_WINDOW_SECS="${AIDEVOPS_RUNNER_CAPABILITY_BURST_WINDOW_SECS:-1800}"
RUNNER_HEALTH_PROBE_INTERVAL_SECS="${AIDEVOPS_RUNNER_HEALTH_PROBE_INTERVAL_SECS:-600}"
RUNNER_HEALTH_PROBE_TIMEOUT_SECS="${AIDEVOPS_RUNNER_HEALTH_PROBE_TIMEOUT_SECS:-20}"
# GH#42333: a no_worker_process trip self-probes at most once per probe
# interval and resumes only when REST core quota is at least this floor, since
# quota exhaustion at worker startup is a leading cause of early exits.
RUNNER_HEALTH_NO_WORKER_MIN_REST_REMAINING="${AIDEVOPS_RUNNER_HEALTH_NO_WORKER_MIN_REST_REMAINING:-100}"
RUNNER_HEALTH_PROBE_PASSED="passed"
RUNNER_HEALTH_BLOCKER_LOG="${AIDEVOPS_WORKER_BLOCKER_LOG_FILE:-${HOME}/.aidevops/logs/worker-progress-blockers.jsonl}"

# Paths.
RUNNER_HEALTH_CACHE_DIR="${RUNNER_HEALTH_CACHE_DIR:-${HOME}/.aidevops/cache}"
RUNNER_HEALTH_STATE_FILE="${RUNNER_HEALTH_CACHE_DIR}/runner-health.json"
RUNNER_HEALTH_ADVISORY_DIR="${RUNNER_HEALTH_ADVISORY_DIR:-${HOME}/.aidevops/advisories}"
RUNNER_HEALTH_ADVISORY_FILE="${RUNNER_HEALTH_ADVISORY_DIR}/runner-health-degraded.advisory"
RUNNER_HEALTH_ADVISORY_STAMP="${RUNNER_HEALTH_CACHE_DIR}/runner-health-advisory.stamp"
RUNNER_HEALTH_PULSE_LOG="${RUNNER_HEALTH_PULSE_LOG:-${HOME}/.aidevops/logs/pulse-wrapper.log}"
# Dispatch log ($LOGFILE in pulse-wrapper-config.sh) where launch recovery
# writes the no_worker_process evidence that diagnose cross-checks (GH#42333).
RUNNER_HEALTH_DISPATCH_LOG="${RUNNER_HEALTH_DISPATCH_LOG:-${HOME}/.aidevops/logs/pulse.log}"
RUNNER_HEALTH_DEPLOYED_VERSION_FILE="${RUNNER_HEALTH_DEPLOYED_VERSION_FILE:-${HOME}/.aidevops/agents/VERSION}"
RUNNER_HEALTH_DEPLOYED_SHA_FILE="${RUNNER_HEALTH_DEPLOYED_SHA_FILE:-${HOME}/.aidevops/.deployed-sha}"

# Cap on the rolling outcome ledger (per brief).
RUNNER_HEALTH_LEDGER_CAP=20

#######################################
# UTC ISO-8601 timestamp. Honours RUNNER_HEALTH_TEST_NOW for deterministic tests.
#######################################
_rh_now() {
	if [[ -n "${RUNNER_HEALTH_TEST_NOW:-}" ]]; then
		printf '%s\n' "$RUNNER_HEALTH_TEST_NOW"
	else
		date -u '+%Y-%m-%dT%H:%M:%SZ'
	fi
	return 0
}

#######################################
# Convert an ISO-8601 UTC timestamp to epoch seconds. Handles both BSD
# (macOS) and GNU date variants. Falls back to printing 0 on parse failure
# so callers can detect bad data with an explicit zero check.
# Args: $1 = ISO-8601 string
# Stdout: epoch seconds (or 0 on failure)
#######################################
_rh_iso_to_epoch() {
	local iso="${1:-}"
	[[ -z "$iso" ]] && {
		printf '0\n'
		return 0
	}
	local epoch=""
	# BSD date (macOS).
	epoch=$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$iso" '+%s' 2>/dev/null || true)
	# GNU date (Linux).
	[[ -z "$epoch" ]] && epoch=$(date -u -d "$iso" '+%s' 2>/dev/null || true)
	[[ -z "$epoch" ]] && epoch="0"
	printf '%s\n' "$epoch"
	return 0
}

#######################################
# Detect the local runner login. Used as a tag in state files so a shared
# state file (unlikely but possible across tooling) can be partitioned.
#######################################
_rh_self_login() {
	if command -v gh >/dev/null 2>&1; then
		local login
		login=$(gh api user --jq '.login' 2>/dev/null || true)
		if [[ -n "$login" ]]; then
			printf '%s\n' "$login"
			return 0
		fi
	fi
	printf '%s\n' "${USER:-unknown}"
	return 0
}

#######################################
# Ensure cache + advisory directories exist with safe perms.
#######################################
_rh_ensure_dirs() {
	mkdir -p "$RUNNER_HEALTH_CACHE_DIR" "$RUNNER_HEALTH_ADVISORY_DIR" 2>/dev/null || return 1
	return 0
}

#######################################
# Initialise an empty state file. Idempotent — won't overwrite existing.
#######################################
_rh_init_state() {
	[[ -f "$RUNNER_HEALTH_STATE_FILE" ]] && return 0
	_rh_ensure_dirs || return 1
	local self_login
	self_login=$(_rh_self_login)
	local now
	now=$(_rh_now)
	# Create atomically and never clobber a concurrently created state file:
	# write a private tmp, then hard-link it into place (fails if present).
	local init_tmp="${RUNNER_HEALTH_STATE_FILE}.init.$$"
	cat >"$init_tmp" <<EOF
{
  "version": 1,
  "self_login": "${self_login}",
  "consecutive_zero_attempts": 0,
  "window_started_at": "${now}",
  "last_outcomes": [],
  "circuit_breaker": {
    "state": "closed",
    "tripped_at": null,
    "last_update_attempt_at": null,
    "last_update_outcome": null,
    "reason": null
  }
}
EOF
	ln "$init_tmp" "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || true
	rm -f "$init_tmp"
	# Success is only valid once the state file exists. A failed link with no
	# concurrent winner leaves the file absent; report failure so callers do
	# not silently succeed without recording anything (GH#42520 review).
	[[ -f "$RUNNER_HEALTH_STATE_FILE" ]] || return 1
	return 0
}

#######################################
# Read a top-level field from the state file via jq. Returns empty string
# if the file doesn't exist or jq is missing or the field is null.
# Args: $1 = jq path expression (e.g. ".consecutive_zero_attempts")
#######################################
_rh_get_field() {
	local jq_path="$1"
	[[ -f "$RUNNER_HEALTH_STATE_FILE" ]] || return 0
	command -v jq >/dev/null 2>&1 || return 0
	jq -r "${jq_path} // empty" <"$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || true
	return 0
}

#######################################
# Read a small single-line file with whitespace removed. Missing files
# return an empty string so callers can choose fail-open/fail-closed.
# Args: $1 = file path
#######################################
_rh_read_token_file() {
	local token_file="$1"
	[[ -r "$token_file" ]] || return 0
	tr -d '[:space:]' <"$token_file" || true
	return 0
}

#######################################
# Return the agents directory that contains this helper.
#######################################
_rh_agents_dir() {
	local agents_dir
	agents_dir=$(cd "${RUNNER_HEALTH_HELPER_DIR}/.." 2>/dev/null && pwd) || agents_dir=""
	printf '%s\n' "$agents_dir"
	return 0
}

#######################################
# Determine whether a successful update left the deployed runner healthy.
# The deterministic recovery gate is deliberately conservative:
# - last_update_outcome must be `ran`;
# - deployed VERSION must match the helper's agents/VERSION;
# - when a deployment SHA stamp and git checkout are available, the stamp
#   must also match repo HEAD (the t2706 drift detector's source of truth).
# Args: $1 = last_update_outcome
#######################################
_rh_update_recovery_healthy() {
	local update_outcome="$1"
	[[ "$RUNNER_HEALTH_BREAKER_RESUME_AFTER_UPDATE" == "true" ]] || return 1
	[[ "$update_outcome" == "ran" ]] || return 1

	local agents_dir="" repo_root="" repo_version="" deployed_version=""
	agents_dir=$(_rh_agents_dir)
	[[ -n "$agents_dir" ]] || return 1
	repo_root="${agents_dir%/.agents}"
	repo_version=$(_rh_read_token_file "${agents_dir}/VERSION")
	if [[ -z "$repo_version" ]]; then
		repo_version=$(_rh_read_token_file "${repo_root}/VERSION")
	fi
	deployed_version=$(_rh_read_token_file "$RUNNER_HEALTH_DEPLOYED_VERSION_FILE")
	[[ -n "$repo_version" && -n "$deployed_version" ]] || return 1
	[[ "$repo_version" == "$deployed_version" ]] || return 1

	if [[ -r "$RUNNER_HEALTH_DEPLOYED_SHA_FILE" && -d "${repo_root}/.git" ]]; then
		local deployed_sha="" head_sha=""
		deployed_sha=$(_rh_read_token_file "$RUNNER_HEALTH_DEPLOYED_SHA_FILE")
		head_sha=$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || true)
		[[ -n "$deployed_sha" && -n "$head_sha" ]] || return 1
		[[ "$deployed_sha" == "$head_sha" ]] || return 1
	fi
	return 0
}

#######################################
# Clear a tripped breaker after a verified successful update/deploy.
# Args: $1 = reason string
#######################################
_rh_auto_resume() {
	local reason="$1"
	_rh_init_state || return 1
	local now
	now=$(_rh_now)
	# shellcheck disable=SC2016 # $reason, $now and $log_offset are jq variables supplied by --arg.
	_rh_state_apply \
		'.circuit_breaker.state = "closed"
		| .circuit_breaker.tripped_at = null
		| .circuit_breaker.reason = $reason
		| .consecutive_zero_attempts = 0
		| .window_started_at = $now
		| .dispatch_log_offset = ($log_offset | tonumber)' \
		--arg reason "$reason" \
		--arg now "$now" --arg log_offset "$(_rh_dispatch_log_size)" || return 1
	rm -f "$RUNNER_HEALTH_ADVISORY_FILE" "$RUNNER_HEALTH_ADVISORY_STAMP" 2>/dev/null || true
	return 0
}

#######################################
# Modification time as epoch seconds. Uses the shared portable-stat helper
# when available, otherwise falls back to BSD/GNU stat. Returns 0 on failure
# so callers can treat an unknown age conservatively.
# Args: $1 = path
#######################################
_rh_file_mtime_epoch() {
	local target="$1"
	local epoch=""
	if declare -F _file_mtime_epoch >/dev/null 2>&1; then
		epoch=$(_file_mtime_epoch "$target" 2>/dev/null || true)
	else
		case "$(uname)" in
		Darwin* | FreeBSD* | OpenBSD* | NetBSD*)
			epoch=$(stat -f '%m' "$target" 2>/dev/null || true)
			;;
		*)
			epoch=$(stat -c '%Y' "$target" 2>/dev/null || true)
			;;
		esac
	fi
	[[ "$epoch" =~ ^[0-9]+$ ]] || epoch=0
	printf '%s\n' "$epoch"
	return 0
}

#######################################
# Reclaim a stale per-runner lock directory under a serialised reaper lock.
#
# Two races are handled and neither removes a live holder:
#   1. Dead PID: the recorded holder has exited — reclaim under the reaper.
#   2. Ownerless: a process died between mkdir and the PID write, leaving no
#      pid file. Reclaim only after an age ceiling so a live holder that is
#      still publishing its PID is never removed.
# Serialising reapers plus a post-lock re-check means a waiter cannot delete a
# replacement lock that another contender created after an earlier reaper's
# removal: the replacement is fresh or carries its owner's live PID and fails
# the re-check (GH#42520 review; mirrors pulse-fast-fail _ff_reap_orphan_lock).
# Args: $1 = lock dir
# Returns: 0 if a stale lock was removed (caller retries mkdir), 1 otherwise
#######################################
_rh_reap_stale_lock() {
	local lock_dir="$1"
	local reap_dir="${lock_dir}.reap"
	local orphan_age="${RUNNER_HEALTH_LOCK_ORPHAN_AGE_SECONDS:-5}"
	local reap_stale="${RUNNER_HEALTH_LOCK_REAP_STALE_SECONDS:-30}"

	# One reaper at a time. Reapers hold this for milliseconds; recover one
	# left behind by a killed reaper after a conservative age ceiling.
	if ! mkdir "$reap_dir" 2>/dev/null; then
		local rmtime rnow rage=0
		rmtime=$(_rh_file_mtime_epoch "$reap_dir")
		rnow=$(date +%s)
		rage=$((rnow - rmtime))
		# An unreadable mtime (0) means the reap dir vanished mid-check; never
		# treat that as ancient, or a live replacement gate would be removed.
		if [[ "$rmtime" -gt 0 && -d "$reap_dir" && "$rage" -ge "$reap_stale" ]]; then
			rmdir "$reap_dir" 2>/dev/null || true
		fi
		return 1
	fi

	local removed=1
	if [[ -d "$lock_dir" ]]; then
		local holder="" mtime now age
		holder=$(cat "$lock_dir/pid" 2>/dev/null || true)
		mtime=$(_rh_file_mtime_epoch "$lock_dir")
		now=$(date +%s)
		age=$((now - mtime))
		if [[ -n "$holder" ]] && [[ "$holder" =~ ^[0-9]+$ ]] && kill -0 "$holder" 2>/dev/null; then
			: # Live holder — never reclaim.
		elif [[ -n "$holder" ]] && [[ "$holder" =~ ^[0-9]+$ ]]; then
			# Recorded holder is dead: reclaim immediately.
			rm -f "$lock_dir/pid" 2>/dev/null || true
			rmdir "$lock_dir" 2>/dev/null && removed=0
		elif [[ "$age" -ge "$orphan_age" ]]; then
			# Ownerless or unparseable PID, aged past the ceiling: reclaim.
			rm -f "$lock_dir/pid" 2>/dev/null || true
			rmdir "$lock_dir" 2>/dev/null && removed=0
		fi
	fi
	rmdir "$reap_dir" 2>/dev/null || true
	return "$removed"
}

#######################################
# Per-runner state lock: portable mkdir lock with serialised stale-lock
# recovery (no flock / exec FD locks). Reentrant within one process tree via a
# depth counter, so callers can hold it across a read-modify-write transaction
# while _rh_state_apply re-acquires it cheaply.
#######################################
_RH_LOCK_DEPTH=0
_RH_LOCK_OWNER_PID=""

_rh_lock_acquire() {
	local lock_dir="${RUNNER_HEALTH_STATE_FILE}.lock.d"
	local reap_dir="${lock_dir}.reap"
	if [[ "$_RH_LOCK_DEPTH" -gt 0 && "$_RH_LOCK_OWNER_PID" == "$$" ]]; then
		_RH_LOCK_DEPTH=$((_RH_LOCK_DEPTH + 1))
		return 0
	fi
	local max_tries="${RUNNER_HEALTH_LOCK_MAX_TRIES:-600}"
	local tries=0
	while true; do
		# Acquisition and PID publication share the reaper gate. Otherwise a
		# reaper can observe the old holder, then remove a replacement lock
		# after that holder releases it (including an ownerless stat race).
		if mkdir "$reap_dir" 2>/dev/null; then
			if mkdir "$lock_dir" 2>/dev/null; then
				printf '%s\n' "$$" >"$lock_dir/pid"
				rmdir "$reap_dir" 2>/dev/null || true
				_RH_LOCK_DEPTH=1
				_RH_LOCK_OWNER_PID="$$"
				return 0
			fi
			rmdir "$reap_dir" 2>/dev/null || true
		fi
		tries=$((tries + 1))
		if [[ "$tries" -ge "$max_tries" ]]; then
			return 1
		fi
		# Serialised stale-lock recovery (dead PID or ownerless dir). On a
		# successful reclaim, retry mkdir immediately; mkdir arbitrates the
		# winner and the loser re-checks a now-live replacement lock.
		if _rh_reap_stale_lock "$lock_dir"; then
			continue
		fi
		sleep 0.05 2>/dev/null || sleep 1
	done
}

_rh_lock_release() {
	local lock_dir="${RUNNER_HEALTH_STATE_FILE}.lock.d"
	[[ "$_RH_LOCK_OWNER_PID" == "$$" ]] || return 0
	if [[ "$_RH_LOCK_DEPTH" -gt 1 ]]; then
		_RH_LOCK_DEPTH=$((_RH_LOCK_DEPTH - 1))
		return 0
	fi
	_RH_LOCK_DEPTH=0
	_RH_LOCK_OWNER_PID=""
	rm -f "$lock_dir/pid" 2>/dev/null || true
	rmdir "$lock_dir" 2>/dev/null || true
	return 0
}

#######################################
# Atomic write: render JSON via jq pipeline, write to tmp, mv into place.
# Args: $1 = jq filter (operates on existing state)
#       remaining args = optional jq arguments (for example --arg name value)
#######################################
_rh_state_apply() {
	local jq_filter="$1"
	shift
	_rh_init_state || return 1
	_rh_lock_acquire || return 1
	local tmp rc=1
	tmp="${RUNNER_HEALTH_STATE_FILE}.tmp.$$"
	if jq ${@+"$@"} "$jq_filter" <"$RUNNER_HEALTH_STATE_FILE" >"$tmp" 2>/dev/null; then
		mv "$tmp" "$RUNNER_HEALTH_STATE_FILE"
		rc=0
	else
		rm -f "$tmp"
	fi
	_rh_lock_release
	return "$rc"
}

#######################################
# Recognised zero-attempt signals. Anything else is treated as a real
# attempt (resets counter).
#######################################
_rh_is_zero_attempt_signal() {
	local signal="$1"
	case "$signal" in
	no_worker_process | no_branch_created | low_token_usage | watchdog_killed_no_commit | worker_signing_unavailable | worker_runtime_missing | worker_prelaunch_guard | worker_runtime_cli_error)
		return 0
		;;
	*)
		return 1
		;;
	esac
}

#######################################
# Resolve the trip threshold for a zero-attempt signal. Deterministic signing
# preflight failure in an issue worker proves this runner cannot launch it, so one outcome
# must pause it immediately while healthy peers remain eligible. A missing
# runtime binary (exit 127, GH#38481) also affects every launch here; 3 rather
# than 1 tolerates one transient ENOENT during an in-flight package upgrade.
# Args: $1 = outcome signal
# Outputs: positive integer threshold
#######################################
_rh_failure_threshold_for_signal() {
	local signal="$1"
	case "$signal" in
	worker_signing_unavailable)
		printf '1\n'
		;;
	worker_runtime_missing | worker_prelaunch_guard | worker_runtime_cli_error)
		printf '3\n'
		;;
	*)
		printf '%s\n' "$RUNNER_HEALTH_FAILURE_THRESHOLD"
		;;
	esac
	return 0
}

#######################################
# Audit-only outcomes: recorded in the ledger without incrementing OR
# resetting the issue-worker failure streak, so they can never trip the
# breaker. Routine launches use a different checkout/signing context;
# a signing preflight failure on a continuation retry, after an earlier
# attempt in the same worker process already ran with activity, does not
# prove this runner cannot sign (GH#37597).
# Args: $1 = outcome signal, $2 = issue identifier
#######################################
_rh_is_audit_only_outcome() {
	local signal="$1"
	local issue="$2"
	case "$signal" in
	worker_signing_unavailable_after_activity)
		return 0
		;;
	worker_signing_unavailable)
		# Repository-qualified issue identifiers (owner/repo#N) contain #; only
		# issue workers prove the runner cannot launch. Routine, smoke, review and
		# other non-issue session keys can sign from another context: audit-only.
		[[ "$issue" != *'#'* ]] && return 0
		;;
	esac
	return 1
}

#######################################
# Determine if a window is expired vs the recorded window_started_at.
# Returns 0 (expired) if more than RUNNER_HEALTH_WINDOW_HOURS have passed.
#######################################
_rh_window_expired() {
	local started
	started=$(_rh_get_field '.window_started_at')
	[[ -z "$started" ]] && return 0
	local started_epoch now_epoch
	started_epoch=$(_rh_iso_to_epoch "$started")
	now_epoch=$(_rh_iso_to_epoch "$(_rh_now)")
	[[ "$started_epoch" -eq 0 ]] && return 0
	local age=$((now_epoch - started_epoch))
	local window_seconds=$((RUNNER_HEALTH_WINDOW_HOURS * 3600))
	[[ "$age" -gt "$window_seconds" ]] && return 0
	return 1
}

#######################################
# Byte size of the dispatch log. Stored as .dispatch_log_offset whenever the
# zero-attempt counter resets, so diagnose counts only recovery lines written
# during the current streak (GH#42333). Stdout: integer (0 when missing).
#######################################
_rh_dispatch_log_size() {
	local size=""
	if [[ -r "$RUNNER_HEALTH_DISPATCH_LOG" ]]; then
		size=$(wc -c <"$RUNNER_HEALTH_DISPATCH_LOG" 2>/dev/null || true)
		size="${size//[[:space:]]/}"
	fi
	[[ "$size" =~ ^[0-9]+$ ]] || size=0
	printf '%s\n' "$size"
	return 0
}

#######################################
# cmd_record_outcome — record a worker outcome. Caller passes the signal
# string and the issue identifier for the audit ledger.
#
# Increments `consecutive_zero_attempts` for zero-attempt signals; resets
# to 0 for any other signal (real-attempt outcomes). When the counter
# reaches RUNNER_HEALTH_FAILURE_THRESHOLD inside the rolling window, the
# breaker trips and `aidevops update` runs synchronously.
#######################################
cmd_record_outcome() {
	local signal="${1:-}"
	local issue="${2:-unknown}"
	if [[ -z "$signal" ]]; then
		echo "Usage: $0 record-outcome <signal> <issue-id>" >&2
		return 1
	fi
	[[ "$RUNNER_HEALTH_DISABLED" == "1" ]] && return 0
	_rh_init_state || return 1
	command -v jq >/dev/null 2>&1 || return 0

	local now
	now=$(_rh_now)
	local is_zero=0
	if _rh_is_zero_attempt_signal "$signal"; then is_zero=1; fi
	# Audit-only outcomes stay in the ledger without incrementing OR resetting
	# issue health (routine signing, post-activity continuation signing).
	local audit_only=0
	if _rh_is_audit_only_outcome "$signal" "$issue"; then
		audit_only=1
	fi

	# Serialize the whole read-modify-write transaction (window expiry,
	# counter update, ledger append, trip decision) per runner. The breaker
	# trip itself (slow `aidevops update`) runs after the lock is released.
	_rh_lock_acquire || return 1

	# Window expiry: if the rolling window has elapsed without tripping,
	# zero out the counter and re-anchor the window. Done BEFORE applying
	# the new outcome so a stale window doesn't carry an old counter.
	if [[ "$audit_only" -eq 0 ]] && _rh_window_expired; then
		# shellcheck disable=SC2016 # $now and $log_offset are jq variables supplied by --arg.
		_rh_state_apply '.consecutive_zero_attempts = 0 | .window_started_at = $now
			| .dispatch_log_offset = ($log_offset | tonumber)' \
			--arg now "$now" --arg log_offset "$(_rh_dispatch_log_size)" || true
	fi

	# Append outcome to ledger and update counter.
	local new_counter="" signal_threshold=""
	if [[ "$audit_only" -eq 1 ]]; then
		: # Audit-only: do not change the issue-worker failure streak.
	elif [[ "$is_zero" -eq 1 ]]; then
		# Counter increments and the window re-anchors on every zero-attempt
		# outcome, so expiry measures idleness of the streak (time since the
		# last zero-attempt outcome), not its age. Slow failures still trip.
		# shellcheck disable=SC2016 # $now is a jq variable supplied by --arg.
		_rh_state_apply '.consecutive_zero_attempts += 1 | .window_started_at = $now' --arg now "$now" || true
	else
		# shellcheck disable=SC2016 # $now and $log_offset are jq variables supplied by --arg.
		_rh_state_apply '.consecutive_zero_attempts = 0 | .window_started_at = $now
			| .dispatch_log_offset = ($log_offset | tonumber)' \
			--arg now "$now" --arg log_offset "$(_rh_dispatch_log_size)" || true
	fi

	# Append outcome with rolling cap. jq idiom: keep last N entries.
	local outcome_entry
	outcome_entry=$(jq -n \
		--arg issue "$issue" \
		--arg signal "$signal" \
		--arg ts "$now" \
		--argjson zero "$is_zero" \
		'{issue:$issue, signal:$signal, ts:$ts, zero_attempt:($zero==1)}')
	# shellcheck disable=SC2016 # $outcome_entry and $ledger_cap are jq variables supplied by --argjson.
	_rh_state_apply '.last_outcomes += [$outcome_entry] | .last_outcomes = (.last_outcomes | .[-$ledger_cap:])' \
		--argjson outcome_entry "$outcome_entry" \
		--argjson ledger_cap "$RUNNER_HEALTH_LEDGER_CAP" || true

	# Trip evaluation. Only zero-attempt outcomes can trip the breaker
	# (real-attempt outcomes already reset the counter above).
	new_counter=$(_rh_get_field '.consecutive_zero_attempts')
	[[ -z "$new_counter" ]] && new_counter=0
	signal_threshold=$(_rh_failure_threshold_for_signal "$signal")
	local current_state
	current_state=$(_rh_get_field '.circuit_breaker.state')
	[[ -z "$current_state" ]] && current_state="closed"

	local should_trip=0
	if [[ "$is_zero" -eq 1 && "$audit_only" -eq 0 ]] &&
		[[ "$current_state" == "closed" ]] &&
		[[ "$new_counter" -ge "$signal_threshold" ]]; then
		should_trip=1
	fi
	_rh_lock_release
	if [[ "$should_trip" -eq 1 ]]; then
		_rh_trip_breaker "$issue" "signal=${signal} consecutive_zero_attempts=${new_counter}"
	fi
	return 0
}

#######################################
# Trip the breaker: write `tripped` state, post an advisory, and
# synchronously run `aidevops update`. Only a changed deployment can be
# considered for automatic recovery; a successful check may be a no-op.
# Args: $1 = triggering issue (audit only)
#       $2 = reason string
#######################################
_rh_trip_breaker() {
	local triggering_issue="$1"
	local reason="$2"
	local now
	now=$(_rh_now)

	# Mark tripped first so concurrent paths see the breaker open.
	# shellcheck disable=SC2016 # $now and $reason are jq variables supplied by --arg.
	_rh_state_apply \
		'.circuit_breaker.state = "tripped"
		| .circuit_breaker.tripped_at = $now
		| .circuit_breaker.reason = $reason' \
		--arg now "$now" \
		--arg reason "$reason" || true

	# Write/refresh the advisory (deduped) so the operator sees this on
	# the next session greeting.
	_rh_post_advisory "tripped" "$reason" "$triggering_issue"

	# Synchronous update. Run via the deployed helper to avoid spawning
	# a separate shell when the canonical install is missing.
	local update_helper="${HOME}/.aidevops/agents/scripts/auto-update-helper.sh"
	local update_outcome="error"
	if [[ -x "$update_helper" ]]; then
		local version_before="" sha_before="" version_after="" sha_after=""
		version_before=$(_rh_read_token_file "$RUNNER_HEALTH_DEPLOYED_VERSION_FILE")
		sha_before=$(_rh_read_token_file "$RUNNER_HEALTH_DEPLOYED_SHA_FILE")
		# Run check synchronously. Output to log only — never the user's
		# session — to avoid noise from a per-issue trigger.
		local update_log="${HOME}/.aidevops/logs/runner-health-update.log"
		mkdir -p "$(dirname "$update_log")" 2>/dev/null || true
		local update_rc=0
		"$update_helper" check >>"$update_log" 2>&1 || update_rc=$?
		version_after=$(_rh_read_token_file "$RUNNER_HEALTH_DEPLOYED_VERSION_FILE")
		sha_after=$(_rh_read_token_file "$RUNNER_HEALTH_DEPLOYED_SHA_FILE")
		if [[ "$update_rc" -eq 0 ]]; then
			update_outcome="no_change"
			if [[ -n "$version_after" && "$version_after" != "$version_before" ]] ||
				[[ -n "$sha_after" && "$sha_after" != "$sha_before" ]]; then
				update_outcome="ran"
			fi
		else
			update_outcome="failed"
		fi
	else
		update_outcome="helper_missing"
	fi

	# shellcheck disable=SC2016 # $now and $update_outcome are jq variables supplied by --arg.
	_rh_state_apply \
		'.circuit_breaker.last_update_attempt_at = $now
		| .circuit_breaker.last_update_outcome = $update_outcome' \
		--arg now "$(_rh_now)" \
		--arg update_outcome "$update_outcome" || true
	return 0
}

#######################################
# Write the advisory file with dedup. Re-emit only when:
#   (a) breaker first trips (no stamp file yet);
#   (b) update outcome differs from prior;
#   (c) more than 24h since last advisory.
# Args: $1 = state ("tripped" | "resumed")
#       $2 = reason
#       $3 = triggering issue (audit)
#######################################
_rh_post_advisory() {
	local state="$1"
	local reason="$2"
	local triggering="$3"
	_rh_ensure_dirs || return 1

	local now
	now=$(_rh_now)
	local now_epoch
	now_epoch=$(_rh_iso_to_epoch "$now")
	local should_emit=1

	if [[ -f "$RUNNER_HEALTH_ADVISORY_STAMP" ]]; then
		# Stamp file holds prior state + last_emit_ts on two lines.
		local prior_state prior_ts prior_epoch
		prior_state=$(sed -n 1p "$RUNNER_HEALTH_ADVISORY_STAMP" 2>/dev/null || echo "")
		prior_ts=$(sed -n 2p "$RUNNER_HEALTH_ADVISORY_STAMP" 2>/dev/null || echo "")
		prior_epoch=$(_rh_iso_to_epoch "$prior_ts")
		# If state unchanged AND less than 24h elapsed, skip.
		if [[ "$prior_state" == "$state" ]]; then
			if [[ "$prior_epoch" -gt 0 ]]; then
				local age=$((now_epoch - prior_epoch))
				if [[ "$age" -lt $((24 * 3600)) ]]; then
					should_emit=0
				fi
			fi
		fi
	fi

	if [[ "$should_emit" -eq 1 ]]; then
		cat >"$RUNNER_HEALTH_ADVISORY_FILE" <<EOF
Runner-health circuit breaker is currently ${state}.

Reason:           ${reason}
Triggering issue: ${triggering}
Updated:          ${now}

Diagnose: pulse-runner-health-helper.sh status
Resume:   pulse-runner-health-helper.sh resume --reason "<text>"
Background: reference/cross-runner-coordination.md §4.4
EOF
		printf '%s\n%s\n' "$state" "$now" >"$RUNNER_HEALTH_ADVISORY_STAMP"
	fi
	return 0
}

#######################################
# GH#38977: print "<distinct_issues> <latest_ts>" for terminal blockers with
# reason runner_capability_unmet inside the burst window. A runner-local
# defect (2026-11-18: a hot-deployed gh shim made every worker gh read exit
# 126) ends each worker this way after it has reasoned, so the zero-attempt
# counter never sees it. Metadata only: detail and dossier fields are never
# projected. Malformed lines are skipped; a missing log reports no burst.
# Args: $1 = now (epoch seconds)
#######################################
_rh_capability_burst() {
	local now_epoch="$1"
	local repo="${2:-}" issue="${3:-}" mode="${4:-count}"
	if [[ ! -r "$RUNNER_HEALTH_BLOCKER_LOG" ]]; then
		printf '0\t0\n'
		return 0
	fi
	tail -n 500 "$RUNNER_HEALTH_BLOCKER_LOG" 2>/dev/null |
		jq -nRr --argjson now "$now_epoch" \
			--arg repo "$repo" --arg issue "$issue" --arg mode "$mode" \
			--argjson threshold "$RUNNER_HEALTH_CAPABILITY_BURST_MAX" \
			--argjson window "$RUNNER_HEALTH_CAPABILITY_BURST_WINDOW_SECS" '
			def issue_count: map("\(.repo_slug)#\(.issue_number | tostring)") | unique | length;
			def valid_fingerprint: type == "string" and . != "";
			[inputs | fromjson? | select(type == "object")
				| {event, reason, ts, repo_slug, issue_number, blocker_fingerprint}
				| select(.event == "terminal_blocker_captured"
					and .reason == "runner_capability_unmet"
					and (.ts | type) == "number" and .ts <= $now and .ts > ($now - $window)
					and (.repo_slug | type) == "string" and .repo_slug != ""
					and (.issue_number | tostring | test("^[1-9][0-9]*$")))]
			| if $mode == "members" then
				group_by(.blocker_fingerprint)
				| map(select((.[0].blocker_fingerprint | valid_fingerprint) and issue_count >= $threshold))
				| flatten | unique_by([.repo_slug, .issue_number])
				| .[] | [.repo_slug, .issue_number] | @tsv
			  else
			  (if $repo != "" then
				(map(select(.repo_slug == $repo and (.issue_number | tostring) == $issue)) | sort_by(.ts) | last | .blocker_fingerprint) as $fp
				| map(select(($fp | valid_fingerprint) and .blocker_fingerprint == $fp))
			  else . end)
			| [issue_count, (map(.ts) | max // 0)]
			| @tsv end' 2>/dev/null || printf '0\t0\n'
	return 0
}

# Preserve early holds before the breaker synchronously updates the framework.
# Only query-qualified members are stamped, with the pre-update deployment;
# unrelated issue holds cannot acquire membership from a later deployment.
_rh_preserve_capability_burst() {
	local now_epoch="$1" identity="" repo="" issue="" file="" tmp=""
	identity=$(_rh_read_token_file "$RUNNER_HEALTH_DEPLOYED_SHA_FILE")
	[[ "$identity" =~ ^[A-Za-z0-9._-]+$ ]] || return 0
	while IFS=$'\t' read -r repo issue; do
		[[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ && "$issue" =~ ^[1-9][0-9]*$ ]] || continue
		file="${HOME}/.aidevops/logs/dispatch-capability-cooldown/${repo%%/*}--${repo##*/}--${issue}.burst-${identity}"
		mkdir -p "${file%/*}" || continue
		tmp=$(mktemp "${file}.XXXXXX") || continue
		if ! { printf '%s\n' "$identity" >"$tmp" && mv -f "$tmp" "$file"; }; then
			rm -f "$tmp"
		fi
	done < <(_rh_capability_burst "$now_epoch" '' '' members)
	return 0
}

# True when the runner-health capability self-probe failed on this deployment.
# GH#41945: healthy-probe issue-specific blockers all share the constant
# v2:runner_capability_unmet fingerprint and must not trigger framework-deploy
# burst releases on every aidevops update.
_rh_capability_burst_probe_failed_for_deploy() {
	local identity="$1" failed_sha=""
	[[ "$identity" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
	failed_sha=$(_rh_get_field '.capability_burst.failed_deployed_sha')
	[[ -n "$failed_sha" && "$failed_sha" == "$identity" ]]
	return $?
}

# Read-only dispatch interface: retain one deployed identity source and one
# burst query. The target must itself be in a verified failed-probe burst for
# the current deployment.
cmd_capability_evidence() {
	local repo="$1" issue="$2" identity="" count=0 latest=0 burst=0
	identity=$(_rh_read_token_file "$RUNNER_HEALTH_DEPLOYED_SHA_FILE")
	if [[ "$RUNNER_HEALTH_CAPABILITY_BURST_MAX" =~ ^[1-9][0-9]*$ &&
		"$RUNNER_HEALTH_CAPABILITY_BURST_WINDOW_SECS" =~ ^[1-9][0-9]*$ &&
		-n "$identity" ]] && _rh_capability_burst_probe_failed_for_deploy "$identity"; then
		IFS=$'\t' read -r count latest <<<"$(_rh_capability_burst "$(date +%s)" "$repo" "$issue")"
		if [[ "$count" =~ ^[0-9]+$ ]] && ((count >= RUNNER_HEALTH_CAPABILITY_BURST_MAX)); then
			burst=1
		fi
	fi
	printf '%s\t%s\n' "${identity:-unknown}" "$burst"
	return 0
}

#######################################
# Match the GitHub/config subset of non-private worker dispatch passthrough
# (headless-runtime-lib.sh:build_sandbox_passthrough_csv). Enumerate exported
# names only: never put credential values in probe argv or diagnostics.
#######################################
_rh_github_probe_passthrough() {
	local name="" names=""
	while IFS= read -r name; do
		case "$name" in
		GH_* | GITHUB_* | XDG_*) names="${names:+${names},}${name}" ;;
		esac
	done < <(compgen -e)
	printf '%s' "$names"
	return 0
}

#######################################
# Prove this runner can still do what every worker does first: call gh
# through the aidevops shim. is-paused runs inside pulse, whose PATH is the
# worker launch PATH, so the probe sees the same shim generations a worker
# would. GET /rate_limit costs no quota. RUNNER_HEALTH_PROBE_CMD replaces the
# gh read in tests, including inside the dispatch sandbox. Also prove that a
# worker's sandboxed `$SHELL -c` resolves what this PATH does (GH#41904,
# check worker_shell_<name>), and that Seatbelt workers can read their own
# process start identity (GH#41061).
# Args: $1 = optional minimum REST core remaining (GH#42333); below it the
#       probe fails with check rest_quota_low.
# Stdout: failed check name. Returns 0 healthy, 1 failed.
#######################################
_rh_self_probe() {
	local min_remaining="${1:-}"
	local -a probe=(gh api rate_limit --jq '.resources.core.remaining')
	local check="gh_api" output=""
	if [[ -n "${RUNNER_HEALTH_PROBE_CMD:-}" ]]; then
		probe=("$RUNNER_HEALTH_PROBE_CMD")
		check="probe_cmd"
	fi
	if declare -F timeout_sec >/dev/null 2>&1; then
		output=$(timeout_sec "$RUNNER_HEALTH_PROBE_TIMEOUT_SECS" "${probe[@]}" 2>/dev/null) || output=""
	else
		output=$("${probe[@]}" 2>/dev/null) || output=""
	fi
	if [[ ! "$output" =~ ^[0-9]+$ ]]; then
		printf '%s\n' "$check"
		return 1
	fi
	if [[ "$min_remaining" =~ ^[0-9]+$ ]] && [[ "$output" -lt "$min_remaining" ]]; then
		printf 'rest_quota_low\n'
		return 1
	fi
	local sandbox_helper="${RUNNER_HEALTH_HELPER_DIR}/sandbox-exec-helper.sh"
	# GH#41904: 2026-12-07 a burst of 4 distinct issues ended BLOCKED "no Node.js
	# runtime" while this probe passed: gh worked, but the worker's `$SHELL -c`
	# had lost node and aidevops. Probe failures (rc 2) are not a verdict.
	local missing="" shell_status=0
	missing=$(bash "$sandbox_helper" worker-shell-which 2>/dev/null) || shell_status=$?
	if [[ "$shell_status" -eq 1 && "$missing" =~ ^[a-z][a-z0-9._-]{0,63}$ ]]; then
		printf 'worker_shell_%s\n' "$missing"
		return 1
	fi
	# Reuse dispatch's platform/nesting decision and profile, not a second
	# copy that could silently drift from the worker launch boundary.
	local sandbox_status=0
	bash "$sandbox_helper" dispatch-sandbox-needed 2>/dev/null || sandbox_status=$?
	case "$sandbox_status" in
	0) ;;          # Dispatch would apply Seatbelt: exercise that boundary below.
	1) return 0 ;; # No Seatbelt backend, or already nested.
	*)
		printf 'sandbox_dispatch\n'
		return 1
		;;
	esac
	# Preserve worker GitHub auth/config across the cleared-env boundary.
	local passthrough=""
	passthrough=$(_rh_github_probe_passthrough)
	output=$(bash "$sandbox_helper" run --timeout "$RUNNER_HEALTH_PROBE_TIMEOUT_SECS" \
		--passthrough "$passthrough" -- "${probe[@]}" 2>/dev/null) || output=""
	if [[ ! "$output" =~ ^[0-9]+$ ]]; then
		printf 'sandbox_%s\n' "$check"
		return 1
	fi
	output=$(bash "$sandbox_helper" run --timeout "$RUNNER_HEALTH_PROBE_TIMEOUT_SECS" -- \
		sh "${RUNNER_HEALTH_HELPER_DIR}/runner-health-probe-identity.sh" 2>/dev/null) || output=""
	if [[ ! "$output" =~ [0-9]{2}:[0-9]{2}:[0-9]{2} ]]; then
		printf 'sandbox_ps_identity\n'
		return 1
	fi
	return 0
}

#######################################
# Record a probe outcome. Args: $1 = probed burst ts, $2 = now epoch, $3 = result
#######################################
_rh_record_probe() {
	local event_ts="$1"
	local probed_at="$2"
	local probe_result="$3"
	local failed_sha=""
	if [[ "$probe_result" == failed:* ]]; then
		failed_sha=$(_rh_read_token_file "$RUNNER_HEALTH_DEPLOYED_SHA_FILE")
		[[ "$failed_sha" =~ ^[A-Za-z0-9._-]+$ ]] || failed_sha=""
	fi
	# shellcheck disable=SC2016 # $event_ts, $at, $result and $failed_sha are jq variables supplied by --arg.
	_rh_state_apply \
		'.capability_burst.last_probed_event_ts = ($event_ts | tonumber)
		| .capability_burst.last_probe_epoch = ($at | tonumber)
		| .capability_burst.last_probe_result = $result
		| (if $failed_sha != "" then .capability_burst.failed_deployed_sha = $failed_sha else . end)' \
		--arg event_ts "$event_ts" --arg at "$probed_at" --arg result "$probe_result" \
		--arg failed_sha "$failed_sha" || true
	return 0
}

#######################################
# True when the last probe is older than the probe interval.
# Args: $1 = now epoch
#######################################
_rh_probe_due() {
	local now_epoch="$1" last_probe=""
	last_probe=$(_rh_get_field '.capability_burst.last_probe_epoch')
	[[ "$last_probe" =~ ^[0-9]+$ ]] || return 0
	[[ $((now_epoch - last_probe)) -ge "$RUNNER_HEALTH_PROBE_INTERVAL_SECS" ]] && return 0
	return 1
}

#######################################
# Evaluate the capability-burst rule while the breaker is closed. Probes once
# per new burst evidence, at most once per interval. A passing probe is an
# audit entry only: the blockers were issue-specific. A failing probe trips
# the breaker through the normal advisory + `aidevops update` path.
# Returns 0 when it tripped the breaker, 1 otherwise.
#######################################
_rh_check_capability_burst() {
	[[ "$RUNNER_HEALTH_CAPABILITY_BURST_MAX" =~ ^[1-9][0-9]*$ ]] || return 1
	[[ "$RUNNER_HEALTH_CAPABILITY_BURST_WINDOW_SECS" =~ ^[1-9][0-9]*$ ]] || return 1
	[[ "$RUNNER_HEALTH_PROBE_INTERVAL_SECS" =~ ^[0-9]+$ ]] || return 1
	command -v jq >/dev/null 2>&1 || return 1
	local now_epoch="" count=0 latest=0 probed_ts="" failed_check="" reason=""
	now_epoch=$(_rh_iso_to_epoch "$(_rh_now)")
	IFS=$'\t' read -r count latest <<<"$(_rh_capability_burst "$now_epoch")"
	[[ "$count" =~ ^[0-9]+$ && "$latest" =~ ^[0-9]+$ ]] || return 1
	[[ "$count" -ge "$RUNNER_HEALTH_CAPABILITY_BURST_MAX" ]] || return 1
	probed_ts=$(_rh_get_field '.capability_burst.last_probed_event_ts')
	[[ "$probed_ts" =~ ^[0-9]+$ ]] || probed_ts=0
	[[ "$latest" -gt "$probed_ts" ]] || return 1
	_rh_probe_due "$now_epoch" || return 1
	if failed_check=$(_rh_self_probe); then
		_rh_record_probe "$latest" "$now_epoch" "$RUNNER_HEALTH_PROBE_PASSED"
		# shellcheck disable=SC2016 # $entry and $ledger_cap are jq variables supplied by --argjson.
		_rh_state_apply '.last_outcomes += [$entry] | .last_outcomes = (.last_outcomes | .[-$ledger_cap:])' \
			--argjson entry "$(jq -n --arg ts "$(_rh_now)" --arg n "$count" \
				'{issue:"runner", signal:"capability_burst_probe_passed", ts:$ts, zero_attempt:false, distinct_issues:($n|tonumber)}')" \
			--argjson ledger_cap "$RUNNER_HEALTH_LEDGER_CAP" || true
		return 1
	fi
	_rh_record_probe "$latest" "$now_epoch" "failed:${failed_check}"
	reason="capability_burst probe=${failed_check} distinct_issues=${count} window_secs=${RUNNER_HEALTH_CAPABILITY_BURST_WINDOW_SECS}"
	printf '[pulse-runner-health] %s\n' "$reason" 2>/dev/null >>"$RUNNER_HEALTH_PULSE_LOG" || true
	_rh_preserve_capability_burst "$now_epoch"
	_rh_trip_breaker "runner" "$reason"
	return 0
}

#######################################
# Self-heal a capability-burst trip: re-probe at most once per interval and
# resume when the runner can call gh again (a revert or update landed, or a
# transient GitHub outage ended), even if no deployment changed.
# Returns 0 when it resumed the breaker, 1 otherwise.
#######################################
_rh_capability_recovered() {
	local reason="" now_epoch=""
	reason=$(_rh_get_field '.circuit_breaker.reason')
	[[ "$reason" == capability_burst* ]] || return 1
	now_epoch=$(_rh_iso_to_epoch "$(_rh_now)")
	_rh_probe_due "$now_epoch" || return 1
	local probed_ts=""
	probed_ts=$(_rh_get_field '.capability_burst.last_probed_event_ts')
	[[ "$probed_ts" =~ ^[0-9]+$ ]] || probed_ts=0
	local failed_check=""
	if failed_check=$(_rh_self_probe); then
		_rh_record_probe "$probed_ts" "$now_epoch" "$RUNNER_HEALTH_PROBE_PASSED"
		_rh_auto_resume "auto resume after capability probe passed" || return 1
		return 0
	fi
	_rh_record_probe "$probed_ts" "$now_epoch" "failed:${failed_check}"
	return 1
}

#######################################
# Self-heal a no_worker_process trip (GH#42333). Without this, a trip whose
# update reports no_change stays paused until an operator runs `resume`, even
# after a transient cause (for example REST quota exhaustion) has cleared.
# Probes at most once per interval, counted from the later of the trip and the
# previous probe, so each trip first pauses for a full interval. Probe state
# lives under .no_worker_probe, separate from burst bookkeeping. A failing
# probe only records its result: the breaker stays tripped, unextended.
# Returns 0 when it resumed the breaker, 1 otherwise.
#######################################
_rh_no_worker_recovered() {
	local reason="" now_epoch="" tripped_epoch="" last_probe="" anchor=0
	reason=$(_rh_get_field '.circuit_breaker.reason')
	[[ "$reason" == signal=no_worker_process* ]] || return 1
	[[ "$RUNNER_HEALTH_PROBE_INTERVAL_SECS" =~ ^[0-9]+$ ]] || return 1
	command -v jq >/dev/null 2>&1 || return 1
	now_epoch=$(_rh_iso_to_epoch "$(_rh_now)")
	[[ "$now_epoch" =~ ^[1-9][0-9]*$ ]] || return 1
	tripped_epoch=$(_rh_iso_to_epoch "$(_rh_get_field '.circuit_breaker.tripped_at')")
	last_probe=$(_rh_get_field '.no_worker_probe.last_probe_epoch')
	[[ "$tripped_epoch" =~ ^[0-9]+$ ]] && anchor="$tripped_epoch"
	[[ "$last_probe" =~ ^[0-9]+$ && "$last_probe" -gt "$anchor" ]] && anchor="$last_probe"
	[[ $((now_epoch - anchor)) -ge "$RUNNER_HEALTH_PROBE_INTERVAL_SECS" ]] || return 1
	local min_remaining="$RUNNER_HEALTH_NO_WORKER_MIN_REST_REMAINING" failed_check="" probe_rc=0
	[[ "$min_remaining" =~ ^[0-9]+$ ]] || min_remaining=100
	failed_check=$(_rh_self_probe "$min_remaining") || probe_rc=1
	if [[ "$probe_rc" -eq 0 ]]; then
		failed_check=""
	elif [[ -z "$failed_check" ]]; then
		failed_check="unknown"
	fi
	# shellcheck disable=SC2016 # $at, $failed and $passed are jq variables supplied by --arg.
	_rh_state_apply \
		'.no_worker_probe.last_probe_epoch = ($at | tonumber)
		| .no_worker_probe.last_probe_result = (if $failed == "" then $passed else "failed:" + $failed end)' \
		--arg at "$now_epoch" --arg failed "$failed_check" --arg passed "$RUNNER_HEALTH_PROBE_PASSED" || true
	[[ "$probe_rc" -eq 0 ]] || return 1
	_rh_auto_resume "auto resume after no_worker_process probe passed" || return 1
	printf '[pulse-runner-health] auto resume after no_worker_process probe passed (was: %s)\n' \
		"$reason" 2>/dev/null >>"$RUNNER_HEALTH_PULSE_LOG" || true
	return 0
}

#######################################
# cmd_is_paused — exit 0 if breaker is tripped, exit 1 otherwise.
# Pulse calls this before the dispatch evaluation step; this is the safe
# auto-recovery point after a successful update/deploy.
#######################################
cmd_is_paused() {
	[[ "$RUNNER_HEALTH_DISABLED" == "1" ]] && return 1
	local state="" update_outcome=""
	if [[ -f "$RUNNER_HEALTH_STATE_FILE" ]]; then
		state=$(_rh_get_field '.circuit_breaker.state')
	fi
	if [[ "$state" == "tripped" ]]; then
		update_outcome=$(_rh_get_field '.circuit_breaker.last_update_outcome')
		if _rh_update_recovery_healthy "$update_outcome"; then
			_rh_auto_resume "auto resume after successful update/deploy" || return 0
			return 1
		fi
		_rh_capability_recovered && return 1
		_rh_no_worker_recovered && return 1
		return 0
	fi
	_rh_check_capability_burst && return 0
	return 1
}

#######################################
# cmd_pause — manually trip the breaker. For operator use; not called
# from the auto-trip path (that uses _rh_trip_breaker directly).
#######################################
cmd_pause() {
	local reason="manual pause"
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--reason)
			reason="${2:-manual pause}"
			shift 2
			;;
		*)
			shift
			;;
		esac
	done
	_rh_init_state || return 1
	local now
	now=$(_rh_now)
	# shellcheck disable=SC2016 # $now and $reason are jq variables supplied by --arg.
	_rh_state_apply \
		'.circuit_breaker.state = "tripped"
		| .circuit_breaker.tripped_at = $now
		| .circuit_breaker.reason = $reason' \
		--arg now "$now" \
		--arg reason "$reason" || return 1
	_rh_post_advisory "tripped" "$reason" "manual"
	printf '%bPaused%b: runner-health breaker tripped (%s)\n' \
		"$YELLOW" "$NC" "$reason" >&2
	return 0
}

#######################################
# cmd_resume — manually clear the breaker. Logs reason in the audit ledger.
#######################################
cmd_resume() {
	local reason="manual resume"
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--reason)
			reason="${2:-manual resume}"
			shift 2
			;;
		*)
			shift
			;;
		esac
	done
	_rh_init_state || return 1
	local now
	now=$(_rh_now)
	# shellcheck disable=SC2016 # $reason, $now and $log_offset are jq variables supplied by --arg.
	_rh_state_apply \
		'.circuit_breaker.state = "closed"
		| .circuit_breaker.tripped_at = null
		| .circuit_breaker.reason = $reason
		| .consecutive_zero_attempts = 0
		| .window_started_at = $now
		| .dispatch_log_offset = ($log_offset | tonumber)' \
		--arg reason "$reason" \
		--arg now "$now" --arg log_offset "$(_rh_dispatch_log_size)" || return 1
	# Clear the advisory file and stamp so the next trip can post fresh.
	rm -f "$RUNNER_HEALTH_ADVISORY_FILE" "$RUNNER_HEALTH_ADVISORY_STAMP" 2>/dev/null || true
	printf '%bResumed%b: runner-health breaker cleared (%s)\n' \
		"$GREEN" "$NC" "$reason" >&2
	return 0
}

#######################################
# cmd_status — print state. Default human-readable; --json emits raw JSON.
#######################################
cmd_status() {
	local emit_json=0
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--json)
			emit_json=1
			shift
			;;
		*)
			shift
			;;
		esac
	done

	if [[ ! -f "$RUNNER_HEALTH_STATE_FILE" ]]; then
		if [[ "$emit_json" -eq 1 ]]; then
			printf '{"state":"uninitialized"}\n'
		else
			printf 'state: uninitialized (no record-outcome calls yet)\n'
		fi
		return 0
	fi

	if [[ "$emit_json" -eq 1 ]]; then
		cat "$RUNNER_HEALTH_STATE_FILE"
		return 0
	fi

	# Human format.
	local state counter window_started tripped_at update_at update_outcome reason
	state=$(_rh_get_field '.circuit_breaker.state')
	counter=$(_rh_get_field '.consecutive_zero_attempts')
	window_started=$(_rh_get_field '.window_started_at')
	tripped_at=$(_rh_get_field '.circuit_breaker.tripped_at')
	update_at=$(_rh_get_field '.circuit_breaker.last_update_attempt_at')
	update_outcome=$(_rh_get_field '.circuit_breaker.last_update_outcome')
	reason=$(_rh_get_field '.circuit_breaker.reason')

	printf 'state:               %s\n' "${state:-unknown}"
	printf 'consecutive zero:    %s / %s threshold\n' "${counter:-0}" "$RUNNER_HEALTH_FAILURE_THRESHOLD"
	printf 'window started:      %s\n' "${window_started:-n/a}"
	if [[ "$state" == "tripped" ]]; then
		printf 'tripped at:          %s\n' "${tripped_at:-n/a}"
		printf 'last update run:     %s (%s)\n' "${update_at:-never}" "${update_outcome:-n/a}"
		printf 'reason:              %s\n' "${reason:-n/a}"
	fi
	return 0
}

#######################################
# Count released `no_worker_process` launch recoveries. The line is written by
# pulse-cleanup.sh::_record_released_launch_failure in the same call that
# records the zero-attempt outcome (_record_runner_health_zero_attempt), so
# it is one line per ledger event:
#
#   [pulse-wrapper] Launch recovery reset #<N> (<slug>) after no_worker_process crash_type=...
#
# GH#42333: recovery writes to the dispatch log ($LOGFILE = pulse.log), not
# pulse-wrapper.log. Reading only the wrapper log reported 0 observed events
# while the ledger held 12. Count the dispatch log, plus the wrapper log when
# it is a distinct file (older layouts and test fixtures). Launch-validation
# lines are deliberately not counted: recovery may skip recording (for example
# a worker appeared late or ownership could not be proven), so they would
# report a false wiring gap.
#
# These lines lack timestamps. Every counter reset stores the dispatch log
# size as .dispatch_log_offset, so only lines appended during the current
# streak are counted there; a log smaller than the offset was rotated and is
# counted whole. Without an offset (older state) the whole log is counted,
# which may overcount; for wiring-gap detection an overcount only strengthens
# the delta and the conclusion ("recorder is being skipped") remains correct.
# Stdout: integer count of matching events.
#######################################
_rh_count_log_no_worker_events() {
	local pattern='Launch recovery reset.*after no_worker_process'
	local total=0 count="" offset="" size=""
	local dispatch_log="$RUNNER_HEALTH_DISPATCH_LOG" wrapper_log="$RUNNER_HEALTH_PULSE_LOG"
	if [[ -n "$dispatch_log" && -r "$dispatch_log" ]]; then
		offset=$(_rh_get_field '.dispatch_log_offset')
		size=$(_rh_dispatch_log_size)
		[[ "$offset" =~ ^[0-9]+$ && "$offset" -le "$size" ]] || offset=0
		# Counter safety per t2763: avoid `grep -c | echo "0"` stack on no-match.
		count=$(tail -c "+$((offset + 1))" "$dispatch_log" 2>/dev/null | grep -c "$pattern" 2>/dev/null || true)
		[[ "$count" =~ ^[0-9]+$ ]] || count=0
		total=$((total + count))
	fi
	if [[ -n "$wrapper_log" && -r "$wrapper_log" && "$wrapper_log" != "$dispatch_log" ]]; then
		count=$(grep -c "$pattern" "$wrapper_log" 2>/dev/null || true)
		[[ "$count" =~ ^[0-9]+$ ]] || count=0
		total=$((total + count))
	fi
	printf '%s\n' "$total"
	return 0
}

#######################################
# Pure classification: maps observed state to a finding category. Inputs
# are pre-extracted strings/numbers so the function is unit-testable
# without any state file.
#
# Args:
#   $1 = recorded counter (integer)
#   $2 = expected counter from log (integer)
#   $3 = breaker state ("closed" | "tripped" | "")
#   $4 = tripped age in hours (integer or empty)
#   $5 = last_update_outcome ("ran" | "failed" | "helper_missing" | "")
#   $6 = update/deploy health ("healthy" | "")
# Stdout: HEALTHY | BUILDING | WIRING_GAP | TRIGGER_MISSED | RECOVERABLE_TRIPPED | STUCK_TRIPPED | PAUSED_NO_UPDATE | TRIPPED
#######################################
_rh_classify_diagnose() {
	local recorded="${1:-0}"
	local expected="${2:-0}"
	local state="${3:-closed}"
	local tripped_age_h="${4:-}"
	local update_outcome="${5:-}"
	local update_health="${6:-}"
	local threshold="${RUNNER_HEALTH_FAILURE_THRESHOLD:-10}"
	local pause_hours="${RUNNER_HEALTH_NO_UPDATE_PAUSE_HOURS:-24}"
	[[ "$pause_hours" =~ ^[0-9]+$ ]] || pause_hours=24

	# Guard: numeric coercion. Empty/non-numeric inputs treated as zero.
	[[ "$recorded" =~ ^[0-9]+$ ]] || recorded=0
	[[ "$expected" =~ ^[0-9]+$ ]] || expected=0

	if [[ "$state" == "tripped" ]]; then
		# Successful update/deploy with matching local artifacts is recoverable:
		# the next `is-paused` call will clear the breaker instead of blocking
		# dispatch indefinitely.
		if [[ "$update_outcome" == "ran" && "$update_health" == "healthy" ]]; then
			printf 'RECOVERABLE_TRIPPED\n'
			return 0
		fi
		# No update may mean an operator pause or an interrupted automatic trip;
		# the persisted state does not distinguish these cases.
		if [[ -z "$update_outcome" || "$update_outcome" == "never" ]]; then
			if [[ "$tripped_age_h" =~ ^[0-9]+$ ]] && [[ "$tripped_age_h" -gt "$pause_hours" ]]; then
				printf 'STUCK_TRIPPED\n'
			else
				printf 'PAUSED_NO_UPDATE\n'
			fi
			return 0
		fi
		if [[ "$tripped_age_h" =~ ^[0-9]+$ ]] && [[ "$tripped_age_h" -gt "$pause_hours" ]] &&
			[[ "$update_outcome" == "failed" || "$update_outcome" == "helper_missing" ]]; then
			printf 'STUCK_TRIPPED\n'
			return 0
		fi
		printf 'TRIPPED\n'
		return 0
	fi

	# state == closed (or unknown). Order of checks matters:
	#  1. WIRING_GAP wins over TRIGGER_MISSED when both apply (deeper bug).
	#  2. TRIGGER_MISSED only fires when expected ~ recorded (counter is fine).
	#  3. BUILDING when counter is between 0 and threshold and matches log.
	local delta=$((expected - recorded))
	if [[ "$delta" -gt 2 ]]; then
		printf 'WIRING_GAP\n'
		return 0
	fi
	if [[ "$recorded" -ge "$threshold" ]]; then
		printf 'TRIGGER_MISSED\n'
		return 0
	fi
	if [[ "$recorded" -gt 0 ]]; then
		printf 'BUILDING\n'
		return 0
	fi
	printf 'HEALTHY\n'
	return 0
}

#######################################
# One-line operator advice keyed off the finding category. Kept separate
# so cmd_diagnose stays under the function-complexity gate.
#######################################
_rh_diagnose_advice() {
	case "${1:-HEALTHY}" in
	HEALTHY) printf 'no action — runner is healthy\n' ;;
	BUILDING) printf 'monitor — counter is collecting evidence within the rolling window\n' ;;
	RECOVERABLE_TRIPPED) printf 'auto-resume ready — next pulse pause check will clear the breaker after verified successful update/deploy\n' ;;
	PAUSED_NO_UPDATE) printf 'dispatch paused (manual pause or interrupted update); review the reason and use pulse-runner-health-helper.sh resume --reason "<text>" when safe\n' ;;
	TRIPPED) printf 'dispatch blocked — inspect update and deployment health; use pulse-runner-health-helper.sh resume --reason "<text>" when safe\n' ;;
	WIRING_GAP)
		printf 'check that pulse-cleanup.sh::_record_runner_health_zero_attempt is being called from recover_failed_launch_state — the log shows events the counter never saw\n'
		;;
	TRIGGER_MISSED)
		printf 'breaker did NOT trip at threshold — inspect _rh_trip_breaker call site and is_zero_attempt_signal predicate\n'
		;;
	STUCK_TRIPPED)
		printf 'dispatch paused beyond the configured window; review the pause or update failure and use pulse-runner-health-helper.sh resume --reason "<text>" when safe\n'
		;;
	*) printf 'unknown finding\n' ;;
	esac
	return 0
}

#######################################
# Read state through the same accessor as status, preserving empty fields
# and arbitrary reason text without shell word-splitting.
# Args (out, by name): state recorded window_started tripped_at update_outcome reason
#######################################
_rh_diagnose_read_state() {
	local _state_var="$1" _recorded_var="$2" _window_var="$3"
	local _tripped_var="$4" _update_var="$5" _reason_var="$6"
	local _state="" _recorded="" _window="" _tripped="" _update="" _reason=""
	_state=$(_rh_get_field '.circuit_breaker.state')
	_recorded=$(_rh_get_field '.consecutive_zero_attempts')
	_window=$(_rh_get_field '.window_started_at')
	_tripped=$(_rh_get_field '.circuit_breaker.tripped_at')
	_update=$(_rh_get_field '.circuit_breaker.last_update_outcome')
	_reason=$(_rh_get_field '.circuit_breaker.reason')
	# Use printf -v + eval so we don't require declare -n (bash 3.2 safe).
	printf -v "$_state_var" '%s' "$_state"
	printf -v "$_recorded_var" '%s' "$_recorded"
	printf -v "$_window_var" '%s' "$_window"
	printf -v "$_tripped_var" '%s' "$_tripped"
	printf -v "$_update_var" '%s' "$_update"
	printf -v "$_reason_var" '%s' "$_reason"
	return 0
}

#######################################
# cmd_diagnose — cross-check recorded breaker state against observed
# pulse-wrapper.log evidence and surface wiring gaps before the operator
# notices the symptom. Read-only — never mutates the state file. (t3198)
#
# Output: human-readable table by default; structured JSON with --json.
#######################################
cmd_diagnose() {
	local emit_json=0
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--json)
			emit_json=1
			shift
			;;
		*) shift ;;
		esac
	done

	# Match the status accessor, including its empty-field handling.
	local state="" recorded="" window_started="" tripped_at=""
	local update_outcome="" reason=""
	_rh_diagnose_read_state state recorded window_started tripped_at \
		update_outcome reason
	[[ -n "$state" ]] || state="closed"
	[[ -n "$recorded" ]] || recorded=0

	# Compute tripped age (hours) when state=tripped.
	local tripped_age_h=""
	if [[ "$state" == "tripped" && -n "$tripped_at" ]]; then
		local tripped_epoch="" now_epoch=""
		tripped_epoch=$(_rh_iso_to_epoch "$tripped_at")
		now_epoch=$(_rh_iso_to_epoch "$(_rh_now)")
		if [[ "$tripped_epoch" -gt 0 && "$now_epoch" -gt "$tripped_epoch" ]]; then
			tripped_age_h=$(((now_epoch - tripped_epoch) / 3600))
		fi
	fi

	# Observe log evidence.
	local expected
	expected=$(_rh_count_log_no_worker_events)

	# Classify and produce advice.
	local update_health=""
	if _rh_update_recovery_healthy "$update_outcome"; then
		update_health="healthy"
	fi

	local finding="" advice=""
	finding=$(_rh_classify_diagnose "$recorded" "$expected" "$state" "$tripped_age_h" "$update_outcome" "$update_health")
	advice=$(_rh_diagnose_advice "$finding")

	if [[ "$emit_json" -eq 1 ]]; then
		_rh_emit_diagnose_json "$finding" "$state" "$recorded" "$expected" \
			"$window_started" "$tripped_at" "$tripped_age_h" "$update_outcome" \
			"$reason" "$advice"
	else
		_rh_emit_diagnose_human "$finding" "$state" "$recorded" "$expected" \
			"$window_started" "$tripped_at" "$tripped_age_h" "$update_outcome" \
			"$reason" "$advice"
	fi
	return 0
}

#######################################
# Human-readable diagnose output. All inputs pre-formatted by cmd_diagnose.
#######################################
_rh_emit_diagnose_human() {
	local finding="$1" state="$2" recorded="$3" expected="$4"
	local window_started="$5" tripped_at="$6" tripped_age_h="$7"
	local update_outcome="$8" reason="$9" advice="${10}"
	local threshold="${RUNNER_HEALTH_FAILURE_THRESHOLD:-10}"
	local delta=$((expected - recorded))

	printf 'finding:             %s\n' "$finding"
	printf 'state:               %s\n' "$state"
	printf 'recorded counter:    %s / %s threshold\n' "$recorded" "$threshold"
	printf 'observed in log:     %s no_worker_process events\n' "$expected"
	printf 'delta (obs-rec):     %s\n' "$delta"
	printf 'window started:      %s\n' "${window_started:-n/a}"
	if [[ "$state" == "tripped" ]]; then
		printf 'tripped at:          %s\n' "${tripped_at:-n/a}"
		printf 'tripped age (h):     %s\n' "${tripped_age_h:-n/a}"
		printf 'last update:         %s\n' "${update_outcome:-n/a}"
		printf 'reason:              %s\n' "${reason:-n/a}"
	fi
	printf 'advice: %s\n' "$advice"
	return 0
}

#######################################
# JSON diagnose output. Schema is documented in the helper header.
#######################################
_rh_emit_diagnose_json() {
	local finding="$1" state="$2" recorded="$3" expected="$4"
	local window_started="$5" tripped_at="$6" tripped_age_h="$7"
	local update_outcome="$8" reason="$9" advice="${10}"
	local threshold="${RUNNER_HEALTH_FAILURE_THRESHOLD:-10}"
	local delta=$((expected - recorded))

	# jq -n composes the object in a single pass so missing fields stay null.
	if command -v jq >/dev/null 2>&1; then
		jq -n \
			--arg finding "$finding" \
			--arg state "$state" \
			--argjson recorded "$recorded" \
			--argjson expected "$expected" \
			--argjson delta "$delta" \
			--argjson threshold "$threshold" \
			--arg window_started "${window_started:-}" \
			--arg tripped_at "${tripped_at:-}" \
			--arg tripped_age_h "${tripped_age_h:-}" \
			--arg update_outcome "${update_outcome:-}" \
			--arg reason "${reason:-}" \
			--arg advice "${advice:-}" \
			'{
				finding: $finding,
				state: $state,
				recorded_counter: $recorded,
				expected_counter: $expected,
				delta: $delta,
				threshold: $threshold,
				window_started_at: (if $window_started == "" then null else $window_started end),
				tripped_at: (if $tripped_at == "" then null else $tripped_at end),
				tripped_age_hours: (if $tripped_age_h == "" then null else ($tripped_age_h | tonumber) end),
				last_update_outcome: (if $update_outcome == "" then null else $update_outcome end),
				reason: (if $reason == "" then null else $reason end),
				advice: $advice
			}'
		return 0
	fi
	# jq is required for JSON output. Diagnose without jq still works in
	# the human path (the state-read helper degrades gracefully); ask the
	# caller to install jq for structured output.
	printf '{"error":"jq required for --json output"}\n' >&2
	return 1
}

#######################################
# Help text.
#######################################
cmd_help() {
	cat <<'EOF'
pulse-runner-health-helper.sh — Per-runner zero-attempt circuit breaker.

USAGE:
  pulse-runner-health-helper.sh record-outcome <signal> <issue-id>
  pulse-runner-health-helper.sh is-paused
  pulse-runner-health-helper.sh pause [--reason "<text>"]
  pulse-runner-health-helper.sh resume [--reason "<text>"]
  pulse-runner-health-helper.sh status [--json]
  pulse-runner-health-helper.sh diagnose [--json]
  pulse-runner-health-helper.sh help

DIAGNOSE FINDINGS (categories surfaced for operator action):
  HEALTHY          — counter at zero, no recent zero-attempt events.
  BUILDING         — counter > 0 and matches log evidence; no action needed.
  PAUSED_NO_UPDATE — dispatch paused without an update; review before resume.
  TRIPPED          — dispatch blocked, update recovery not yet verified.
  RECOVERABLE_TRIPPED
                   — breaker is tripped, update ran, and deployed artifacts
                     match the local repo; the next pause check auto-resumes.
  WIRING_GAP       — log shows zero-attempt events the counter never saw
                     (recorder being skipped — likely caller-side bug).
  TRIGGER_MISSED   — counter reached threshold but breaker stayed closed
                     (trip path or signal predicate broken).
  STUCK_TRIPPED    — breaker tripped longer than RUNNER_HEALTH_NO_UPDATE_PAUSE_HOURS
                     (default 24) ago and the last update outcome is empty,
                     never, failed, or helper_missing; manual resume required
                     after fixing the install.

ZERO-ATTEMPT SIGNALS (reset counter when not one of these):
  no_worker_process          — worker process never spawned.
  no_branch_created          — worker dispatched but no git branch in target repo.
  low_token_usage            — worker exited with <ZERO_ATTEMPT_TOKEN_FLOOR tokens.
  watchdog_killed_no_commit  — watchdog killed worker before any commit.
  worker_signing_unavailable — signing preflight failed (trips at 1).
  worker_runtime_missing     — runtime binary missing: exit 127, no activity (trips at 3).
  worker_prelaunch_guard     — deterministic exit-86 prelaunch guard, no activity (trips at 3).
  worker_runtime_cli_error   — runtime rejected CLI flags with zero activity (trips at 3).

ENVIRONMENT:
  RUNNER_HEALTH_FAILURE_THRESHOLD          (default 10)
  RUNNER_HEALTH_WINDOW_HOURS               (default 6)
  RUNNER_HEALTH_BREAKER_RESUME_AFTER_UPDATE (default true)
  RUNNER_HEALTH_NO_UPDATE_PAUSE_HOURS      (default 24)
  RUNNER_HEALTH_DISABLED                   (default 0; set 1 to no-op all subcommands)

CAPABILITY BURST (GH#38977, evaluated by is-paused):
  N distinct issues ending BLOCKED runner_capability_unmet within the window
  trigger a bounded self-probe (gh api rate_limit with pulse's PATH). A failing
  probe trips the breaker; while tripped for this reason, a passing re-probe
  resumes it. A passing probe is recorded as an audit entry only.
  AIDEVOPS_RUNNER_CAPABILITY_BURST_MAX         (default 3; 0 disables)
  AIDEVOPS_RUNNER_CAPABILITY_BURST_WINDOW_SECS (default 1800)
  AIDEVOPS_RUNNER_HEALTH_PROBE_INTERVAL_SECS   (default 600)
  AIDEVOPS_RUNNER_HEALTH_PROBE_TIMEOUT_SECS    (default 20)

NO-WORKER RECOVERY (GH#42333, evaluated by is-paused):
  While tripped with reason signal=no_worker_process, re-run the same self-probe
  at most once per probe interval, counted from the later of the trip and the
  last probe. It also requires REST core remaining at or above a floor. A pass
  resumes the breaker; a failure records .no_worker_probe and stays tripped.
  AIDEVOPS_RUNNER_HEALTH_NO_WORKER_MIN_REST_REMAINING (default 100)

DIAGNOSE LOGS:
  RUNNER_HEALTH_DISPATCH_LOG  (default ~/.aidevops/logs/pulse.log; launch
                              recovery lines since the last counter reset)
  RUNNER_HEALTH_PULSE_LOG     (default ~/.aidevops/logs/pulse-wrapper.log)

EXIT CODES:
  is-paused:  0 = breaker tripped (do NOT dispatch)
              1 = breaker closed/recovered (safe to dispatch)
EOF
	return 0
}

#######################################
# Dispatch.
#######################################
main() {
	local cmd="${1:-help}"
	shift || true
	case "$cmd" in
	capability-evidence) cmd_capability_evidence "$@" ;;
	record-outcome) cmd_record_outcome "$@" ;;
	is-paused) cmd_is_paused ;;
	pause) cmd_pause "$@" ;;
	resume) cmd_resume "$@" ;;
	status) cmd_status "$@" ;;
	diagnose) cmd_diagnose "$@" ;;
	help | -h | --help) cmd_help ;;
	*)
		printf 'Unknown subcommand: %s\n' "$cmd" >&2
		cmd_help
		return 1
		;;
	esac
	return $?
}

# Only run if invoked directly (sourcing exposes functions for tests).
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	main "$@"
fi
