#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Resolve symlinks first: the PATH shim (~/.aidevops/bin/shellcheck) is a symlink,
# so BASH_SOURCE[0] points at the shim dir, which has no mkdir-exclusive.sh.
_sc_wrapper_self="$(realpath "${BASH_SOURCE[0]}" 2>/dev/null || readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || true)"
if [[ -z "$_sc_wrapper_self" ]]; then
	# macOS 12.0-12.2: no realpath / readlink -f; follow links with plain readlink
	_sc_wrapper_self="${BASH_SOURCE[0]}"
	while [[ -L "$_sc_wrapper_self" ]]; do
		_sc_link="$(readlink "$_sc_wrapper_self")" || break
		if [[ "$_sc_link" == /* ]]; then
			_sc_wrapper_self="$_sc_link"
		elif [[ "$_sc_wrapper_self" == */* ]]; then
			_sc_wrapper_self="${_sc_wrapper_self%/*}/$_sc_link"
		else
			_sc_wrapper_self="$_sc_link"
		fi
	done
	unset _sc_link
fi
_sc_wrapper_dir="${_sc_wrapper_self%/*}"
[[ "$_sc_wrapper_dir" == "$_sc_wrapper_self" ]] && _sc_wrapper_dir="."
# shellcheck source=mkdir-exclusive.sh
source "${_sc_wrapper_dir}/mkdir-exclusive.sh"
unset _sc_wrapper_self _sc_wrapper_dir

# Safe ShellCheck wrapper for language servers (shellcheck-wrapper.sh)
#
# The bash language server hardcodes --external-sources in every ShellCheck
# invocation (bash-language-server/out/shellcheck/index.js:82). Even though
# source-path=SCRIPTDIR has been removed from .shellcheckrc (and SC1091 is
# now globally disabled), this wrapper remains as defense-in-depth: it strips
# --external-sources to prevent any residual source-following expansion.
#
# Three defense layers in this wrapper:
#   1. Argument filtering: strips --external-sources / -x from args
#   2. RSS watchdog: background monitor kills shellcheck if RSS exceeds limit
#      (replaces ulimit -v which is broken on macOS ARM — setrlimit EINVAL)
#   3. Respawn rate limiter: exponential backoff prevents kill-respawn-grow
#      cycles where the language server immediately respawns killed processes
#
# Usage:
#   Set SHELLCHECK_PATH to this script's path, or place it earlier on PATH as
#   "shellcheck". The bash language server will use it instead of the real binary.
#
#   Environment variables:
#     SHELLCHECK_REAL_PATH    — Path to the real shellcheck binary (auto-detected)
#     SHELLCHECK_RSS_LIMIT_MB — RSS limit in MB before watchdog kills (default: 1024)
#     SHELLCHECK_WATCHDOG_SEC — Watchdog poll interval in seconds (default: 2)
#     SHELLCHECK_TIMEOUT_SEC  — Hard timeout in seconds (default: 120)
#     SHELLCHECK_BACKOFF_DIR  — Directory for rate-limit state (default: ~/.aidevops/.agent-workspace/tmp)
#
# GH#2915: https://github.com/marcusquinn/aidevops/issues/2915

set -uo pipefail

# --- Recursion guard ---
# When setup.sh replaces the real shellcheck binary with this wrapper AND the
# PATH shim also points to this wrapper, _find_real_shellcheck can mistake one
# copy for the "real" binary (different realpath, same content). Each copy then
# invokes the other, creating an infinite fork loop where every process hits the
# 120s watchdog timeout. The env var breaks the cycle: if we're already inside
# a wrapper, skip the search and run the real binary directly.
if [[ "${_SHELLCHECK_WRAPPER_ACTIVE:-}" == "1" && "${1:-}" != "--print-real-path" ]]; then
	echo "shellcheck-wrapper: ERROR: recursive invocation detected — cannot find real shellcheck" >&2
	exit 1
fi
export _SHELLCHECK_WRAPPER_ACTIVE=1

# --- Validation ---
# Validate that a value is a positive integer; coerce invalid/too-small values
# to a safe default and log a warning. Prevents tight loops or premature aborts
# when environment tunables contain typos (e.g., SHELLCHECK_WATCHDOG_SEC=abc).
_validate_int() {
	local name="$1" value="$2" default="$3" min="$4"
	if ! [[ "$value" =~ ^[0-9]+$ ]]; then
		echo "shellcheck-wrapper: WARN: invalid ${name}='${value}', using ${default}" >&2
		printf '%s' "$default"
		return 0
	fi
	local canonical=$((10#$value))
	if ((canonical < min)); then
		echo "shellcheck-wrapper: WARN: ${name}=${canonical} below minimum ${min}, using ${default}" >&2
		printf '%s' "$default"
		return 0
	fi
	printf '%s' "$canonical"
	return 0
}

# --- Configuration ---
RSS_LIMIT_MB="$(_validate_int SHELLCHECK_RSS_LIMIT_MB "${SHELLCHECK_RSS_LIMIT_MB:-1024}" 1024 128)"
readonly RSS_LIMIT_MB
WATCHDOG_INTERVAL="$(_validate_int SHELLCHECK_WATCHDOG_SEC "${SHELLCHECK_WATCHDOG_SEC:-2}" 2 1)"
readonly WATCHDOG_INTERVAL
HARD_TIMEOUT="$(_validate_int SHELLCHECK_TIMEOUT_SEC "${SHELLCHECK_TIMEOUT_SEC:-120}" 120 10)"
readonly HARD_TIMEOUT
readonly BACKOFF_DIR="${SHELLCHECK_BACKOFF_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
readonly BACKOFF_FILE="${BACKOFF_DIR}/shellcheck-backoff"
readonly MAX_BACKOFF=300 # 5 minutes max backoff

# --- Find the real ShellCheck binary ---
# Check if a candidate is a copy of this wrapper (not the real shellcheck).
# The real shellcheck is a compiled binary (ELF/Mach-O); this wrapper is a
# shell script. Checking the first bytes avoids the infinite recursion where
# two copies of the wrapper each treat the other as the "real" binary.
_is_wrapper_copy() {
	local candidate="$1"
	# Real shellcheck is a compiled binary — first bytes are ELF magic (\x7fELF)
	# or Mach-O magic. Shell scripts start with "#!" (shebang).
	# A 2-byte read is sufficient to distinguish.
	local header=""
	# -n is supported by macOS Bash 3.2; -N requires Bash 4+.
	IFS= read -r -n 2 header <"$candidate" 2>/dev/null || [[ -n "$header" ]] || return 1
	if [[ "$header" == "#!" ]]; then
		# Our wrapper or any other shell script named shellcheck — not the real binary
		return 0
	fi
	return 1 # not a script, likely the real binary
}

_find_real_shellcheck() {
	local real_path="${SHELLCHECK_REAL_PATH:-}"

	if [[ -n "$real_path" && -x "$real_path" ]]; then
		printf '%s' "$real_path"
		return 0
	fi

	# Fast path: check .real sibling of this script's location first.
	# When setup.sh replaces the binary, it moves it to shellcheck.real.
	# Resolve symlinks before computing self_dir so that when the wrapper is
	# invoked via a symlink (e.g. /opt/homebrew/bin/shellcheck → Cellar path),
	# self_dir reflects the symlink's directory (/opt/homebrew/bin/) where the
	# .real sibling lives — not the Cellar directory the symlink resolves to.
	local self_resolved
	self_resolved="$(realpath "${BASH_SOURCE[0]}" 2>/dev/null || readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")"
	# Also check the unresolved (symlink) directory — covers the case where
	# setup.sh placed the wrapper at the symlink path and .real is co-located.
	local self_dir self_link_dir
	self_dir="$(dirname "$self_resolved" 2>/dev/null || echo ".")"
	self_link_dir="$(dirname "${BASH_SOURCE[0]}" 2>/dev/null || echo ".")"
	local sibling="${self_dir}/shellcheck.real"
	# If the resolved and unresolved dirs differ, also check the symlink dir
	if [[ "$self_dir" != "$self_link_dir" && ! -x "$sibling" ]]; then
		sibling="${self_link_dir}/shellcheck.real"
	fi
	if [[ -x "$sibling" ]]; then
		printf '%s' "$sibling"
		return 0
	fi

	# Fast path: check common .real locations before PATH scanning
	local loc
	for loc in /opt/homebrew/bin/shellcheck.real /usr/local/bin/shellcheck.real /usr/bin/shellcheck.real; do
		if [[ -x "$loc" ]]; then
			printf '%s' "$loc"
			return 0
		fi
	done

	# Slow path: search PATH, skipping this wrapper script and any copies of it
	# Reuse self_resolved computed above (avoids redundant realpath call)
	local self="$self_resolved"

	local dir
	while IFS= read -r -d ':' dir || [[ -n "$dir" ]]; do
		local candidate="${dir}/shellcheck"
		if [[ -x "$candidate" ]]; then
			local resolved
			resolved="$(realpath "$candidate" 2>/dev/null || readlink -f "$candidate" 2>/dev/null || echo "$candidate")"
			if [[ "$resolved" != "$self" ]] && ! _is_wrapper_copy "$candidate"; then
				printf '%s' "$candidate"
				return 0
			fi
		fi
	done <<<"$PATH"

	# Last resort: common locations without .real suffix. GH#41235: Homebrew's
	# version-independent keg links survive upgrades that leave a legacy .real
	# symlink dangling and a wrapper copy occupying the bin directory entry.
	for loc in /opt/homebrew/bin/shellcheck /usr/local/bin/shellcheck /usr/bin/shellcheck \
		/opt/homebrew/opt/shellcheck/bin/shellcheck /usr/local/opt/shellcheck/bin/shellcheck; do
		if [[ -x "$loc" ]]; then
			local resolved
			resolved="$(realpath "$loc" 2>/dev/null || readlink -f "$loc" 2>/dev/null || echo "$loc")"
			if [[ "$resolved" != "$self" ]] && ! _is_wrapper_copy "$loc"; then
				printf '%s' "$loc"
				return 0
			fi
		fi
	done

	echo "shellcheck-wrapper: ERROR: cannot find real shellcheck binary" >&2
	return 1
}

# --- Filter arguments and extract target file ---
# Populates the global _FILTERED_ARGS array directly to avoid newline-based
# serialization, which is vulnerable to argument splitting when any argument
# contains a newline character (e.g., an attacker could embed a newline in a
# filename to inject a second argument and bypass --external-sources stripping).
_FILTERED_ARGS=()
_filter_args() {
	_FILTERED_ARGS=()
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--external-sources | -x)
			# Strip this flag — it causes unbounded source chain expansion
			;;
		*)
			_FILTERED_ARGS+=("$1")
			;;
		esac
		shift
	done
	return 0
}

# --- Respawn rate limiter ---
# Tracks recent kills via a state file. If shellcheck was killed recently,
# delay before allowing the next invocation. Uses exponential backoff:
# 1st kill: 5s, 2nd: 10s, 3rd: 20s, ... up to MAX_BACKOFF (300s).
# Resets after MAX_BACKOFF seconds of no kills.
_check_rate_limit() {
	mkdir -p "$BACKOFF_DIR" || return 0

	if [[ ! -f "$BACKOFF_FILE" ]]; then
		return 0
	fi

	local kill_count last_kill_time
	# File format: "kill_count timestamp"
	read -r kill_count last_kill_time <"$BACKOFF_FILE" 2>/dev/null || return 0

	# Validate values are numeric
	[[ "$kill_count" =~ ^[0-9]+$ ]] || return 0
	[[ "$last_kill_time" =~ ^[0-9]+$ ]] || return 0

	local now
	now=$(date +%s)
	local elapsed=$((now - last_kill_time))

	# Reset if enough time has passed since last kill
	if [[ "$elapsed" -gt "$MAX_BACKOFF" ]]; then
		rm -f "$BACKOFF_FILE"
		return 0
	fi

	# Calculate required backoff: 5 * 2^(kill_count-1), capped at MAX_BACKOFF
	local backoff=5
	local i
	for ((i = 1; i < kill_count && backoff < MAX_BACKOFF; i++)); do
		backoff=$((backoff * 2))
	done
	if [[ "$backoff" -gt "$MAX_BACKOFF" ]]; then
		backoff="$MAX_BACKOFF"
	fi

	if [[ "$elapsed" -lt "$backoff" ]]; then
		local remaining=$((backoff - elapsed))
		# Return empty output (no diagnostics) instead of blocking
		# This prevents the language server from hanging while still
		# protecting against the kill-respawn-grow cycle
		echo '{"comments":[]}'
		return 1
	fi

	return 0
}

# Record that a kill happened (called by the watchdog).
# Uses mkdir as an atomic lock to prevent race conditions when multiple
# wrapper instances kill concurrently — without the lock, the read-modify-write
# on $BACKOFF_FILE could produce an incorrect kill_count and shorter backoff.
_record_kill() {
	mkdir -p "$BACKOFF_DIR" || return 0
	local lock_dir="${BACKOFF_DIR}/shellcheck.lock"

	# mkdir is atomic — if it fails, another process holds the lock
	if ! mkdir "$lock_dir" 2>/dev/null; then
		# Another process is updating; skip this increment (safe — the other
		# process will record its own kill, so the count stays approximately correct)
		return 0
	fi

	# Ensure lock is removed on function exit (including errors)
	# shellcheck disable=SC2064
	trap "rmdir '$lock_dir' 2>/dev/null || true" RETURN

	local kill_count=0
	if [[ -f "$BACKOFF_FILE" ]]; then
		read -r kill_count _ <"$BACKOFF_FILE" 2>/dev/null || kill_count=0
		[[ "$kill_count" =~ ^[0-9]+$ ]] || kill_count=0
	fi

	kill_count=$((kill_count + 1))
	printf '%s %s\n' "$kill_count" "$(date +%s)" >"$BACKOFF_FILE"
	return 0
}

# --- RSS watchdog ---
# Runs as a background process, polling the child's RSS every WATCHDOG_INTERVAL
# seconds. Kills the child if RSS exceeds RSS_LIMIT_MB.
# Also enforces a hard timeout.
#
# This replaces ulimit -v which is broken on macOS ARM (Apple Silicon):
#   $ ulimit -v 2097152
#   zsh:ulimit:2: setrlimit failed: invalid argument
# macOS ARM kernels don't support RLIMIT_AS (virtual memory limit).
# The watchdog approach is more reliable: it checks actual RSS (physical memory)
# rather than virtual memory, and works on all platforms.
_start_watchdog() {
	local child_pid="$1"
	local rss_limit_kb=$((RSS_LIMIT_MB * 1024))
	local start_time
	start_time=$(date +%s)

	while kill -0 "$child_pid" 2>/dev/null; do
		sleep "$WATCHDOG_INTERVAL"

		# Check if child still exists
		if ! kill -0 "$child_pid" 2>/dev/null; then
			break
		fi

		# Get RSS in KB (macOS ps reports in KB by default)
		local rss_kb
		rss_kb=$(ps -o rss= -p "$child_pid" 2>/dev/null | tr -d ' ') || break
		[[ "$rss_kb" =~ ^[0-9]+$ ]] || continue

		# Check RSS limit
		if [[ "$rss_kb" -gt "$rss_limit_kb" ]]; then
			local rss_mb=$((rss_kb / 1024))
			echo "shellcheck-wrapper: WATCHDOG: killing PID ${child_pid} — RSS ${rss_mb} MB exceeds ${RSS_LIMIT_MB} MB limit" >&2
			kill -KILL "$child_pid" 2>/dev/null || true
			_record_kill
			break
		fi

		# Check hard timeout
		local now
		now=$(date +%s)
		local elapsed=$((now - start_time))
		if [[ "$elapsed" -gt "$HARD_TIMEOUT" ]]; then
			echo "shellcheck-wrapper: WATCHDOG: killing PID ${child_pid} — exceeded ${HARD_TIMEOUT}s timeout" >&2
			kill -KILL "$child_pid" 2>/dev/null || true
			_record_kill
			break
		fi
	done
}

# --- Main ---
# Entry point: find real shellcheck, filter args, check rate limit, run with watchdog
main() {
	# --print-real-path: print the real ShellCheck binary this wrapper would run
	# (used by tool-version-check.sh to classify ownership through the shim).
	if [[ "${1:-}" == "--print-real-path" ]]; then
		_find_real_shellcheck
		exit $?
	fi

	local real_shellcheck
	real_shellcheck="$(_find_real_shellcheck)" || exit 1

	# Filter args into _FILTERED_ARGS global array (avoids newline-injection
	# vulnerability from printf/read serialization round-trip)
	_filter_args "$@"
	local filtered_args=("${_FILTERED_ARGS[@]}")

	# Check respawn rate limit — if we were recently killed, return empty
	# results instead of running (prevents kill-respawn-grow cycle)
	if ! _check_rate_limit; then
		exit 0
	fi

	# Try ulimit -v as a first layer (works on Linux, no-op on macOS ARM)
	ulimit -v $((RSS_LIMIT_MB * 1024)) 2>/dev/null || true

	# Run shellcheck in background with RSS watchdog
	# Explicitly preserve stdin; non-interactive background jobs otherwise read
	# /dev/null, silently skipping scripts passed via '-' (including actionlint).
	"$real_shellcheck" "${filtered_args[@]}" <&0 &
	local sc_pid=$!

	# Start watchdog in background
	_start_watchdog "$sc_pid" &
	local wd_pid=$!

	# Wait for shellcheck to finish (or be killed by watchdog)
	wait "$sc_pid" 2>/dev/null
	local sc_exit=$?

	# Clean up watchdog
	kill "$wd_pid" 2>/dev/null || true
	wait "$wd_pid" 2>/dev/null || true

	exit "$sc_exit"
}

main "$@"
