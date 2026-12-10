#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Sandbox Exec -- Child Process Lifecycle
# =============================================================================
# Child spawn, poll, group-kill cleanup and the secondary watchdog body.
# Split verbatim from sandbox-exec-helper.sh (GH#42444).
#
# Internal module: consumers must source sandbox-exec-helper.sh instead.
#
# Dependencies:
#   - shared-constants.sh, process-safety-lib.sh and the constants defined in
#     sandbox-exec-helper.sh (sourced by the orchestrator)
#   - snapshot helpers and the orchestrator's _sandbox_spawn_watchdog_bg
#
# Part of aidevops framework: https://aidevops.sh

# Include guard
declare -F _sandbox_spawn_watchdog >/dev/null && return 0

# Terminate the sandbox child's process group, or the direct child when no
# owned group exists. TERM, brief grace, then KILL survivors.
# Arguments: $1 - child PGID (may be empty), $2 - child PID (may be empty),
#   $3 - "true" when the child PID is a verified live descendant,
#   $4 - descendant identity snapshot file, $5 - this shell's PGID
_sandbox_kill_owned_child() {
	local kc_pgid="${1:-}"
	local kc_pid="${2:-}"
	local kc_owned="${3:-false}"
	local kc_snapshot_file="${4:-}"
	local kc_self_pgid="${5:-}"

	if [[ -n "$kc_pgid" && -n "$kc_self_pgid" && "$kc_pgid" == "$kc_self_pgid" ]]; then
		kc_pgid=""
	fi
	# #aidevops:trust-boundary (GH#40830): `kill -- -1` targets every process
	# we may signal; only a PGID > 1 whose leader is still ours, or that has an
	# identity-verified snapshot member, is a group this sandbox owns.
	if [[ -n "$kc_pgid" ]]; then
		if [[ ! "$kc_pgid" =~ ^[1-9][0-9]*$ || "$kc_pgid" == "1" ]]; then
			kc_pgid=""
		elif [[ "$kc_owned" != "true" ]] &&
			! _sandbox_group_has_verified_member "$kc_pgid" "$kc_snapshot_file"; then
			kc_pgid=""
		fi
	fi

	if [[ -n "$kc_pgid" ]]; then
		local kc_group_target="-${kc_pgid}"
		# SIGTERM first — allow graceful shutdown
		kill -- "$kc_group_target" 2>/dev/null || true
		# Brief grace period, then SIGKILL any survivors
		sleep 0.5
		kill -0 -- "$kc_group_target" 2>/dev/null &&
			kill -9 -- "$kc_group_target" 2>/dev/null || true
	elif [[ "$kc_owned" == "true" ]]; then
		# Fallback: setsid unavailable — kill direct child process only
		kill "$kc_pid" 2>/dev/null || true
		sleep 0.5
		kill -0 "$kc_pid" 2>/dev/null &&
			kill -9 "$kc_pid" 2>/dev/null || true
	fi
	return 0
}

# Kill a child process group, verified detached descendants, and its watchdog.
# Standalone cleanup function — called explicitly on all exit paths and
# as an EXIT trap safety net. Takes explicit arguments instead of relying
# on closure variables (extracted from nested _pgkill_cleanup in GH#6429).
#
# Arguments:
#   $1 - watchdog_pid (may be empty)
#   $2 - child_pgid (may be empty)
#   $3 - child_pid (may be empty)
#   $4 - descendant identity snapshot file (may be empty)
#   $5 - child start identity captured at spawn (may be empty)
_sandbox_pgkill_cleanup() {
	local cleanup_watchdog_pid="$1"
	local cleanup_child_pgid="$2"
	local cleanup_child_pid="$3"
	local cleanup_snapshot_file="${4:-}"
	local cleanup_child_start="${5:-}"

	# Kill the secondary watchdog first to prevent it from firing
	# after we've already cleaned up the child.
	if [[ -n "$cleanup_watchdog_pid" ]]; then
		kill "$cleanup_watchdog_pid" 2>/dev/null || true
		local cleanup_wait_start cleanup_wait_elapsed
		cleanup_wait_start=$(date +%s)
		while kill -0 "$cleanup_watchdog_pid" 2>/dev/null; do
			cleanup_wait_elapsed=$(($(date +%s) - cleanup_wait_start))
			if [[ "$cleanup_wait_elapsed" -ge 5 ]]; then
				kill -9 "$cleanup_watchdog_pid" 2>/dev/null || true
				break
			fi
			sleep 1
		done
		wait "$cleanup_watchdog_pid" 2>/dev/null || true
	fi

	# #aidevops:trust-boundary (GH#40830): never signal non-descendants. Once
	# the child has been reaped its PID may belong to an unrelated process, so
	# the child PID is trusted only while it is a live descendant of this shell.
	local cleanup_child_owned=false
	if [[ -n "$cleanup_child_pid" ]] &&
		aidevops_pid_is_live_descendant "$cleanup_child_pid" "$$"; then
		cleanup_child_owned=true
	fi

	# Final descendant snapshot BEFORE any signal (GH#38861). Without setsid(1)
	# (macOS) there is no child PGID, so cleanup depends on snapshots that the
	# poll loop only refreshes every 0.5s. A cancellation inside that window
	# would kill the direct child first, orphan the tree to init/launchd, and
	# leave descendants the snapshot never saw. Read the table fresh: a shared
	# one may predate the newest descendants (GH#40332). Skip it for a reaped
	# child: a recycled PID's descendants are not ours (GH#40830).
	if [[ "$cleanup_child_owned" == "true" && -n "$cleanup_snapshot_file" && -f "$cleanup_snapshot_file" ]]; then
		_sandbox_snapshot_descendants "$cleanup_child_pid" "$cleanup_snapshot_file" fresh "$cleanup_child_start"
	fi
	# #aidevops:trust-boundary (GH#41029): every consumer below (group
	# ownership proof and per-PID signals) reads only rows that could be
	# descendants: well formed, PID/PGID > 1, not started before the child.
	# A rejected snapshot is dropped here even if its removal failed.
	_sandbox_snapshot_sanitize "$cleanup_snapshot_file" "$cleanup_child_start" ||
		cleanup_snapshot_file=""

	local cleanup_self_pgid=""
	cleanup_self_pgid="$(ps -o pgid= -p "$$" 2>/dev/null | tr -d '[:space:]')" || true
	_sandbox_kill_owned_child "$cleanup_child_pgid" "$cleanup_child_pid" \
		"$cleanup_child_owned" "$cleanup_snapshot_file" "$cleanup_self_pgid"

	# Descendants may have escaped the original PGID with setsid/setpgid. Only
	# signal entries whose PID, PGID, and start token still match the snapshot.
	if [[ -n "$cleanup_snapshot_file" && -f "$cleanup_snapshot_file" ]]; then
		local cleanup_pid=""
		local cleanup_pgid=""
		local cleanup_token=""
		local cleanup_index=0
		local -a cleanup_pids=()
		local -a cleanup_pgids=()
		local -a cleanup_tokens=()
		while IFS=$'\t' read -r cleanup_pid cleanup_pgid cleanup_token; do
			[[ -n "$cleanup_pid" ]] || continue
			cleanup_pids+=("$cleanup_pid")
			cleanup_pgids+=("$cleanup_pgid")
			cleanup_tokens+=("$cleanup_token")
			_sandbox_snapshot_identity_matches "$cleanup_pid" "$cleanup_pgid" "$cleanup_token" || continue
			# A group signal is safe only when its verified leader was descended
			# from the sandbox and our own PGID is known. Otherwise terminate the
			# verified PID individually to prevent a defensive self-kill.
			if [[ "$cleanup_pid" == "$cleanup_pgid" && -n "$cleanup_self_pgid" && "$cleanup_pgid" != "$cleanup_self_pgid" ]]; then
				kill -TERM -- "-${cleanup_pgid}" 2>/dev/null || true
			else
				kill -TERM "$cleanup_pid" 2>/dev/null || true
			fi
		done <"$cleanup_snapshot_file"
		# Consume the snapshot before the grace period. A concurrent/repeated
		# cleanup cannot act on stale identities while PIDs are being recycled.
		rm -f "$cleanup_snapshot_file" 2>/dev/null || true
		cleanup_snapshot_file=""
		sleep 0.5
		for ((cleanup_index = 0; cleanup_index < ${#cleanup_pids[@]}; cleanup_index++)); do
			cleanup_pid="${cleanup_pids[$cleanup_index]}"
			cleanup_pgid="${cleanup_pgids[$cleanup_index]}"
			cleanup_token="${cleanup_tokens[$cleanup_index]}"
			_sandbox_snapshot_identity_matches "$cleanup_pid" "$cleanup_pgid" "$cleanup_token" || continue
			if [[ "$cleanup_pid" == "$cleanup_pgid" && -n "$cleanup_self_pgid" && "$cleanup_pgid" != "$cleanup_self_pgid" ]]; then
				kill -KILL -- "-${cleanup_pgid}" 2>/dev/null || true
			else
				kill -KILL "$cleanup_pid" 2>/dev/null || true
			fi
		done
	fi
	return 0
}

# Set caller-scoped child_pgid to the sandbox child's PGID after its setsid().
# `setsid cmd &` forks first and calls setsid() only after exec'ing setsid,
# so an immediate read races the syscall and returns this wrapper's own PGID.
# Cleanup then (safely) refuses the group kill and the tree depends on
# descendant snapshots alone (GH#38858). setsid() makes the child its own
# group leader, so re-read briefly until PGID == PID or the child is gone; a
# persistent mismatch keeps the last read and the self-PGID guard applies.
# Arguments: $1 - child PID
_sandbox_await_child_pgid() {
	local ap_pid="$1"
	local ap_attempt=0

	child_pgid=""
	while ((ap_attempt < 25)); do
		if [[ -d /proc/self ]]; then
			_sandbox_read_proc_stat "$ap_pid" || {
				child_pgid=""
				return 0
			}
			child_pgid="$_SANDBOX_STAT_PGID"
		else
			child_pgid="$(ps -o pgid= -p "$ap_pid" 2>/dev/null)" || child_pgid=""
			child_pgid="${child_pgid//[[:space:]]/}"
			[[ -n "$child_pgid" ]] || return 0
		fi
		[[ "$child_pgid" == "$ap_pid" ]] && return 0
		sleep 0.02
		ap_attempt=$((ap_attempt + 1))
	done
	return 0
}

# Start a command in a new process group via setsid.
# Sets caller-scoped variables: child_pid, child_pgid, child_start_token
# (uses bash dynamic scoping — caller must declare these as local).
#
# Arguments: stdout_file stderr_file cmd [args...]
# Fallback: if setsid is unavailable, runs directly and leaves child_pgid
# empty so _sandbox_pgkill_cleanup falls back to killing child_pid.
_sandbox_spawn_child() {
	local sc_stdout_file="$1"
	local sc_stderr_file="$2"
	shift 2

	# setsid creates a new session (and process group) so the child and all
	# its descendants share a PGID distinct from the wrapper's PGID.
	# stdout/stderr are redirected here so the redirection applies to the
	# backgrounded child process, not to the polling loop.
	#
	# --stream-stdout mode (GH#15180 bug #4): when stream_stdout=true (set
	# by sandbox_run via dynamic scoping), stdout is NOT redirected to the
	# capture file. Instead it flows to the caller's stdout (e.g., through
	# a pipe to tee in headless-runtime-helper.sh) so external watchdogs
	# can monitor activity in real-time. Stderr is still captured. The
	# capture file remains empty; _sandbox_emit_redacted_output handles
	# this gracefully (returns early on empty/missing files).
	if command -v setsid &>/dev/null; then
		if [[ "${stream_stdout:-false}" == "true" ]]; then
			if [[ "${private_output:-false}" == "true" ]]; then
				setsid "$@" 2>&1 &
			else
				setsid "$@" 2>"$sc_stderr_file" &
			fi
		else
			setsid "$@" >"$sc_stdout_file" 2>"$sc_stderr_file" &
		fi
		child_pid=$!
		# Retrieve the process group ID of the child once setsid() has run.
		# If the child is already gone, clear pgid to fall back to killing
		# child_pid directly in _sandbox_pgkill_cleanup.
		_sandbox_await_child_pgid "$child_pid"
		if [[ -z "$child_pgid" ]] || [[ "$child_pgid" == "0" ]]; then
			child_pgid=""
		fi
	else
		if [[ "${stream_stdout:-false}" == "true" ]]; then
			if [[ "${private_output:-false}" == "true" ]]; then
				"$@" 2>&1 &
			else
				"$@" 2>"$sc_stderr_file" &
			fi
		else
			"$@" >"$sc_stdout_file" 2>"$sc_stderr_file" &
		fi
		child_pid=$!
		# setsid not available — child shares the script's process group.
		# Do NOT read the PGID here: ps would return the script's own PGID,
		# causing _sandbox_pgkill_cleanup to kill the wrapper itself.
		child_pgid=""
	fi

	# PID recycling safety: capture a stable identity token at spawn time.
	# On Linux, use /proc/<pid>/stat field 22 (starttime in clock ticks since
	# boot). On macOS/other, use 'ps -o lstart=' for absolute start timestamp.
	# If the lookup fails (child already exited), token is empty — the watchdog
	# will skip signal delivery (safe: child already gone).
	child_start_token="$(_sandbox_get_proc_starttime "$child_pid")"
	return 0
}

# Poll until a child process exits or the timeout deadline is reached.
# Returns 0 if the child exited on its own, 124 if the timeout was reached.
#
# Arguments:
#   $1 - timeout in seconds
#   $2 - child_pid to monitor
#   $3 - descendant identity snapshot file
#   $4 - child start identity (may be empty)
_sandbox_poll_child() {
	local poll_timeout="$1"
	local poll_child_pid="$2"
	local poll_snapshot_file="$3"
	local poll_child_start="${4:-}"
	local poll_start=$SECONDS poll_elapsed=0 poll_left=0 poll_step="0.5"
	local poll_state=""

	while kill -0 "$poll_child_pid" 2>/dev/null; do
		_sandbox_child_state "$poll_child_pid"
		poll_state="$_SANDBOX_CHILD_STATE"
		# The child can disappear between kill -0 and the state read (GH#33671).
		if [[ -z "$poll_state" || "$poll_state" == *Z* ]]; then
			return 0
		fi
		_sandbox_snapshot_descendants "$poll_child_pid" "$poll_snapshot_file" shared "$poll_child_start"
		poll_elapsed=$((SECONDS - poll_start))
		poll_left=$((poll_timeout - poll_elapsed))
		# SECONDS is integer-truncated: only expire once strictly past the
		# deadline (never early); timeout<=0 expires immediately.
		if ((poll_timeout <= 0 || poll_left < 0)); then
			return 124
		fi
		# 0.5s cadence for the first 10s, then 2s (clamped to the deadline).
		poll_step="0.5"
		if ((poll_elapsed >= 10)); then
			poll_step=2
			((poll_left >= 1 && poll_left < 2)) && poll_step="$poll_left"
		fi
		sleep "$poll_step"
	done
	return 0
}

# Runs cmd in a new process group (via setsid) and kills the entire group
# when the timeout expires or the function exits. This ensures that worker
# child processes (MCP servers, node workers, etc.) are also terminated —
# a plain `timeout` only kills its direct child (GH#5530).
#
# Arguments: t_secs stdout_file stderr_file cmd [args...]
# stdout/stderr are passed as file paths (not via shell redirection on the
# function call) so the redirection applies to the backgrounded child, not
# to the polling loop in this function.
#
# Process group lifecycle (GH#5530):
# The worker process spawns its own child processes. A plain `timeout` only
# kills its direct child — grandchildren survive indefinitely. Fix: run the
# command in a new process group via `setsid`, then kill the entire group
# (kill -- -PGID) on timeout or exit. Cleanup is called explicitly on all
# exit paths — the EXIT trap is a safety net for unexpected exits only.
#
# Secondary watchdog (GH#6413):
# The primary polling loop uses sleep 0.5 + counter decrement. If the parent
# process crashes, gets OOM-killed, or the sleep drifts, the child (in its
# own session via setsid) survives indefinitely. Fix: spawn a background
# watchdog process that independently tracks wall-clock time via date(1) and
# kills the child process group if the deadline is exceeded. The watchdog is
# killed on normal exit to avoid orphaned watchers.
_sandbox_exec_with_pgkill() {
	local t_secs="$1"
	local t_stdout_file="$2"
	local t_stderr_file="$3"
	shift 3
	local child_pid=""
	local child_pgid=""
	local child_start_token=""
	local t_exit_code=0
	local watchdog_pid=""
	local descendant_snapshot_file="${t_stderr_file}.descendants"
	: >"$descendant_snapshot_file"

	# EXIT trap uses a closure-style wrapper to pass current variable values
	# to the standalone cleanup function.
	trap '_sandbox_pgkill_cleanup "$watchdog_pid" "$child_pgid" "$child_pid" "$descendant_snapshot_file" "$child_start_token"' EXIT

	# Spawn the child in a new process group (sets child_pid, child_pgid,
	# child_start_token via dynamic scoping).
	_sandbox_spawn_child "$t_stdout_file" "$t_stderr_file" "$@"
	_sandbox_snapshot_descendants "$child_pid" "$descendant_snapshot_file" shared "$child_start_token"

	# Marker file for watchdog-initiated kills (GH#6414, CodeRabbit review).
	# Derived from t_stderr_file path to avoid collisions across concurrent
	# sandbox invocations (unlike a global /tmp/ path with PID suffix).
	local t_watchdog_marker="${t_stderr_file}.watchdog_timeout"

	# Secondary watchdog (GH#6413): independent wall-clock timeout enforcement.
	# 10% grace period avoids racing with the primary loop's normal timeout.
	# GH#6538: use _sandbox_spawn_watchdog_bg so the watchdog process appears
	# as "bash -c ... sandbox-watchdog" in ps, not as "sandbox-exec-helper.sh
	# run ... opencode run ... /full-loop ..." — preventing it from being
	# counted as a duplicate active worker by list_active_worker_processes().
	_sandbox_spawn_watchdog_bg "$t_secs" "$child_pid" "$child_pgid" "$child_start_token" "$t_watchdog_marker"
	watchdog_pid=$!

	# Poll until the child exits or the deadline is reached.
	if ! _sandbox_poll_child "$t_secs" "$child_pid" "$descendant_snapshot_file" "$child_start_token"; then
		log_sandbox "WARN" "Command timed out after ${t_secs}s — killing process group ${child_pgid}"
		_sandbox_pgkill_cleanup "$watchdog_pid" "$child_pgid" "$child_pid" "$descendant_snapshot_file" "$child_start_token"
		watchdog_pid=""
		# Reap the child after killing it
		wait "$child_pid" 2>/dev/null || true
		trap - EXIT
		return 124
	fi

	wait "$child_pid" 2>/dev/null
	t_exit_code=$?

	# Watchdog exit status override (GH#6414, CodeRabbit review): if the
	# secondary watchdog killed the child, it will have touched the marker
	# file. Override the exit code to 124 (standard timeout) so callers can
	# distinguish a watchdog-killed process from a normal non-zero exit.
	if [[ -f "$t_watchdog_marker" ]]; then
		log_sandbox "WARN" "Secondary watchdog marker detected for PID ${child_pid} — overriding exit code to 124"
		t_exit_code=124
		rm -f "$t_watchdog_marker" 2>/dev/null || true
	fi

	# Emit captured stderr to our stderr so callers (headless-runtime-helper)
	# can see errors from the child process. Always emit for headless workers
	# (opencode exits 0 even on silent failures). Truncate to 8KB.
	if [[ -s "$t_stderr_file" ]]; then
		local _stderr_size
		_stderr_size=$(wc -c <"$t_stderr_file" | tr -d ' ')
		log_sandbox "INFO" "Child exited $t_exit_code — captured stderr (${_stderr_size}B):"
		head -c 8192 "$t_stderr_file" >&2
		echo >&2
	fi

	# Explicitly clean up any remaining descendants in the process group.
	# The EXIT trap is cleared below, so cleanup must be called explicitly
	# here — the trap does not fire on a normal function return.
	_sandbox_pgkill_cleanup "$watchdog_pid" "$child_pgid" "$child_pid" "$descendant_snapshot_file" "$child_start_token"
	watchdog_pid=""
	trap - EXIT
	return "$t_exit_code"
}

# Get the start time of a process for PID recycling detection (GH#6414).
# On Linux, reads /proc/<pid>/stat field 22 (starttime in clock ticks since
# boot) — this is the most reliable identity token: monotonic, kernel-sourced,
# and avoids forking ps. On macOS/other, uses ps -o lstart= which returns the
# process start date/time string. Returns empty string if the process doesn't
# exist, is a zombie, or the start time can't be determined. Watchdogs stop
# monitoring when identity is unavailable rather than waiting out the timeout.
# Arguments: $1 - PID
_sandbox_get_proc_starttime() {
	local gps_pid="$1"
	local gps_starttime=""

	if [[ -d /proc/self ]]; then
		# Linux: field 22 of /proc/<pid>/stat is starttime (clock ticks since boot).
		# Fields are space-separated but field 2 (comm) can contain spaces and
		# parentheses, so we strip it first: remove everything from the first
		# '(' to the last ')' to get clean space-separated fields, then pick
		# field 20 (which is original field 22 after removing the 2-field comm).
		local gps_stat_content=""
		# A missing Linux stat file means a dead target, not another platform.
		# Builtin read also avoids forking for every identity lookup.
		{ IFS= read -r gps_stat_content <"/proc/${gps_pid}/stat"; } 2>/dev/null || return 0
		if [[ -n "$gps_stat_content" ]]; then
			# Remove comm field: everything from first '(' to last ')'
			local gps_after_comm=""
			gps_after_comm="${gps_stat_content##*) }"
			# Field 20 in the remaining string = original field 22 (starttime)
			local -a gps_fields=()
			read -r -a gps_fields <<<"$gps_after_comm"
			[[ "${gps_fields[0]:-}" == "Z" ]] && return 0
			gps_starttime="${gps_fields[19]:-}"
		fi
	else
		# macOS / other: use ps -o lstart= for process start time string.
		# Example output: "Wed Mar 25 14:30:00 2026". Keep the zone and locale
		# identical to _sandbox_snapshot_descendants_ps, which records tokens
		# that cleanup revalidates here.
		local gps_state=""
		gps_state="$(ps -o stat= -p "$gps_pid" 2>/dev/null | tr -d '[:space:]')" || true
		[[ -z "$gps_state" || "$gps_state" == *Z* ]] && return 0
		gps_starttime="$(TZ=UTC0 LC_ALL=C ps -o lstart= -p "$gps_pid" 2>/dev/null | tr -s ' ')" || true
		# Trim leading/trailing whitespace
		gps_starttime="${gps_starttime#"${gps_starttime%%[![:space:]]*}"}"
		gps_starttime="${gps_starttime%"${gps_starttime##*[![:space:]]}"}"
	fi

	printf '%s' "$gps_starttime"
	return 0
}

# Secondary watchdog for _sandbox_exec_with_pgkill (GH#6413).
# Runs as a background process. Sleeps for timeout + 10% grace, then verifies
# wall-clock elapsed time via date(1) and kills the child process group if
# the deadline has been exceeded. This is defense-in-depth: if the primary
# polling loop in _sandbox_exec_with_pgkill fails (parent crash, OOM, sleep
# drift), this watchdog independently enforces the timeout.
#
# Exit status override (GH#6414): before sending TERM/KILL, the watchdog
# touches the marker file passed as $5. The parent checks for this marker
# after 'wait "$child_pid"' returns and overrides the exit code to 124
# (standard timeout exit code) so callers can distinguish watchdog-killed
# from normal exit. The marker path is derived from t_stderr_file to avoid
# collisions across concurrent sandbox invocations.
#
# PID recycling safety (GH#6414): $4 (child_start_token) is the process
# start time captured at spawn via _sandbox_get_proc_starttime (Linux:
# /proc/<pid>/stat field 22, macOS: ps -o lstart=). Before sending any
# signal, the watchdog re-reads the start time and compares. If they differ,
# the PID has been recycled — the watchdog logs and exits without signalling.
#
# Process identity (GH#6538): the watchdog is spawned via
# _sandbox_spawn_watchdog_bg which uses "( exec bash -c '...' sandbox-watchdog )"
# so the resulting process appears as "bash -c ... sandbox-watchdog" in ps,
# NOT as "sandbox-exec-helper.sh run ... opencode run ... /full-loop ...".
# This prevents list_active_worker_processes() in pulse-wrapper.sh from
# counting the watchdog as a second active worker for the same issue.
#
# Arguments:
#   $1 - timeout_secs (original timeout)
#   $2 - child_pid (PID to monitor)
#   $3 - child_pgid (process group ID, may be empty)
#   $4 - child_start_token (process start time captured at spawn, may be empty)
#   $5 - marker_file (touched before kill to signal timeout to parent)
_sandbox_spawn_watchdog() {
	local wd_timeout="$1"
	local wd_pid="$2"
	local wd_pgid="$3"
	local wd_start_token="$4"
	local wd_marker="$5"
	local wd_start
	wd_start="$(date +%s)"

	# Grace period: 10% of timeout, minimum 5s, maximum 60s.
	# This avoids racing with the primary loop which fires at exactly t_secs.
	local wd_grace=$((wd_timeout / 10))
	if ((wd_grace < 5)); then
		wd_grace=5
	fi
	if ((wd_grace > 60)); then
		wd_grace=60
	fi
	local wd_deadline=$((wd_timeout + wd_grace))

	# Check identity before every sleep, including the first one (GH#33671).
	# An orphaned watchdog must stop for dead/zombie/recycled targets even
	# when kill -0 succeeds for a zombie or an already-reused PID.
	local wd_slept=0
	local wd_current_token=""
	while ((wd_slept < wd_deadline)); do
		if ! kill -0 "$wd_pid" 2>/dev/null; then
			return 0
		fi
		wd_current_token="$(_sandbox_get_proc_starttime "$wd_pid")"
		if [[ -z "$wd_current_token" || -z "$wd_start_token" || "$wd_current_token" != "$wd_start_token" ]]; then
			return 0
		fi
		# Match the primary poll interval so parent death cannot leave a
		# secondary watchdog sleeping for another 30 seconds.
		local wd_chunk=1
		if ((wd_slept + wd_chunk > wd_deadline)); then
			wd_chunk=$((wd_deadline - wd_slept))
		fi
		sleep "$wd_chunk" 2>/dev/null || return 0
		wd_slept=$((wd_slept + wd_chunk))

		# Check if child is still alive — if not, our job is done
		if ! kill -0 "$wd_pid" 2>/dev/null; then
			return 0
		fi
	done

	# Verify wall-clock elapsed time to guard against sleep drift
	local wd_now
	wd_now="$(date +%s)"
	local wd_elapsed=$((wd_now - wd_start))

	if ((wd_elapsed < wd_timeout)); then
		# Sleep returned early (spurious wakeup) — not actually timed out
		return 0
	fi

	# Child is still alive past the deadline — verify PID identity before killing.
	if kill -0 "$wd_pid" 2>/dev/null; then
		# PID recycling safety: re-read the process start time via the same
		# platform-aware helper used at spawn. If the PID has been recycled
		# (new process with the same PID), the start times will differ.
		if [[ -n "$wd_start_token" ]]; then
			wd_current_token="$(_sandbox_get_proc_starttime "$wd_pid")"
			if [[ -z "$wd_current_token" ]]; then
				# Lookup returned nothing — process already exited between kill -0 and now
				return 0
			fi
			if [[ "$wd_current_token" != "$wd_start_token" ]]; then
				log_sandbox "WARN" "Secondary watchdog: PID ${wd_pid} start time changed (token mismatch) — PID recycled, skipping kill"
				return 0
			fi
		fi

		log_sandbox "WARN" "Secondary watchdog: child PID ${wd_pid} still alive after ${wd_elapsed}s (timeout=${wd_timeout}s) — killing"

		# Touch marker file before sending signals so the parent can detect
		# that this watchdog (not a normal exit) caused the child's termination.
		# The parent checks for this file after 'wait "$child_pid"' and overrides
		# the exit code to 124.
		touch "$wd_marker" 2>/dev/null || true

		if [[ -n "$wd_pgid" ]]; then
			local wd_group_target="-${wd_pgid}"
			kill -- "$wd_group_target" 2>/dev/null || true
			sleep 1
			kill -0 -- "$wd_group_target" 2>/dev/null &&
				kill -9 -- "$wd_group_target" 2>/dev/null || true
		else
			kill "$wd_pid" 2>/dev/null || true
			sleep 1
			kill -0 "$wd_pid" 2>/dev/null &&
				kill -9 "$wd_pid" 2>/dev/null || true
		fi
	fi

	return 0
}
