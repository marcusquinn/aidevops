#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# pulse-dispatch-preflight-lib.sh -- Preflight stage helpers for _run_preflight_stages
# =============================================================================
# Sub-library extracted from pulse-dispatch-engine.sh (GH#21738) so the
# orchestrator stays under the 1500-line file-size threshold. Contains all
# `_preflight_*` helper functions that support `_run_preflight_stages`
# (which remains in the orchestrator because its 108-line body would
# re-register as a new function-complexity violation if moved).
#
# Each helper groups one phase of preflight work: asynchronous merge-first,
# cleanup/reap, capacity, early dispatch, label maintenance, trusted NMR
# reconciliation/refill, ownership reconcile, and prefetch+scope.
#
# Usage: source "${SCRIPT_DIR}/pulse-dispatch-preflight-lib.sh"
#
# Dependencies:
#   - shared-constants.sh (LOGFILE, status helpers)
#   - worker-lifecycle-common.sh (cleanup_orphans, count_active_workers, etc.)
#   - run_stage_with_timeout (defined in pulse-wrapper.sh)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_PULSE_DISPATCH_PREFLIGHT_LIB_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_PREFLIGHT_LIB_LOADED=1
_PREFLIGHT_CLEANUP_SYSTEMD_UNIT_SEQUENCE=0

# shellcheck source=./platform-detect.sh
AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 source "${BASH_SOURCE[0]%/*}/platform-detect.sh"

# --- Preflight helper functions (extracted) ---

# Local Directory Services can stop resolving the logged-in account (GH#37260).
# Bound both lookups: dscl itself may hang during the outage. No process scans.
_preflight_macos_user_lookup_ok() {
	[[ "$(uname -s)" == "Darwin" ]] || return 0
	if ! declare -F timeout_sec >/dev/null; then
		# Independently sourced routine callers also need the portable timeout.
		# shellcheck source=./shared-constants.sh
		source "${BASH_SOURCE[0]%/*}/shared-constants.sh" || return 1
	fi
	local name="" record_type="/Users"
	name=$(timeout_sec 3 id -un 2>/dev/null) || return 1
	[[ -n "$name" && ! "$name" =~ ^[0-9]+$ ]] || return 1
	timeout_sec 3 dscl . -read "${record_type}/$name" UniqueID >/dev/null 2>&1 || return 1
	return 0
}

# One WARN per rejected invocation; one persistent advisory also holds the last
# notification attempt. Reserve it under a kernel file lock before notifying so
# simultaneous routine/pulse ticks cannot duplicate notifications. Fail closed
# on unwritable state, but never turn a skipped cycle into a scheduler error.
_preflight_macos_user_lookup_gate() {
	_preflight_macos_user_lookup_ok && return 0
	local message="macOS cannot look up your user account; restart the Mac before entering your password at the lock screen"
	printf '[pulse-wrapper] WARN: %s; skipping cycle\n' "$message" >>"${LOGFILE:-/dev/stderr}" || true
	_preflight_macos_user_lookup_advisory "$message" || true
	return 1
}

# macOS ships Perl with flock; no extra lock files, stale PID recovery, or Bash
# 4-only descriptors. The kernel releases the lock even on process termination.
_preflight_macos_user_lookup_advisory() {
	local message="$1"
	local dir="${HOME}/.aidevops/advisories"
	local marker="$dir/macos-user-lookup.advisory"
	mkdir -p "$dir" 2>/dev/null || return 1
	timeout_sec 5 perl -MFcntl=:DEFAULT,:flock - "$marker" "$message" >/dev/null 2>&1 <<'PERL' || true
		my ($path, $message) = @ARGV;
		sysopen(my $fh, $path, O_RDWR | O_CREAT, 0600) or exit 0;
		flock($fh, LOCK_EX | LOCK_NB) or exit 0;
		my $last = <$fh> // 0;
		chomp $last;
		$last = 0 unless $last =~ /^\d+$/;
		exit 0 if time - $last < 3600;
		sub stamp {
			seek($fh, 0, 0) or exit 0;
			truncate($fh, 0) or exit 0;
			my $text = time . "\n$message\n";
			syswrite($fh, $text) == length($text) or exit 0;
		}
		stamp();
		my $pid = fork();
		exit 0 unless defined $pid;
		if ($pid == 0) {
			exec "osascript", "-e", "display notification \"$message\" with title \"AI DevOps\"";
			exit 0;
		}
		local $SIG{ALRM} = sub { kill "KILL", $pid; };
		alarm 3;
		my $waited = waitpid($pid, 0);
		alarm 0;
		waitpid($pid, 0) if $waited == -1;
		stamp();
PERL
	return 0
}

# -----------------------------------------------------------------------------
# Helpers for _run_preflight_stages (GH#18656)
# -----------------------------------------------------------------------------
# The helpers below group related preflight work so _run_preflight_stages
# stays under 100 lines and each group (merge-first, cleanup/reap, capacity,
# early dispatch, label maintenance, trusted NMR reconciliation/refill, daily
# scans, ownership reconcile, and prefetch/scope) can be read independently.

#######################################
# Return 0 when the host can attempt transient cleanup services outside the
# parent pulse cgroup. Submission failure uses the existing fallback (GH#41465).
#######################################
_preflight_cleanup_systemd_user_service_available() {
	[[ "${AIDEVOPS_SKIP_SYSTEMD_CLEANUP_SERVICE:-0}" == "1" ]] && return 1
	aidevops_systemd_host || return 1
	command -v systemd-run >/dev/null 2>&1 || return 1
	command -v systemctl >/dev/null 2>&1 || return 1
	return 0
}

#######################################
# Unit name for one cleanup launch. $$ stays the parent Pulse PID inside stage
# subshells and the sequence counter is lost when the subshell exits (GH#41701),
# so uniqueness comes from the real process id plus a per-launch nonce.
# Bash 3.2 lacks BASHPID; fall back to $$ there (systemd path is Linux-only).
# Args: $1=stable cleanup name, $2=in-process launch sequence
#######################################
_preflight_cleanup_systemd_unit_name() {
	local cleanup_name="$1"
	local sequence="$2"
	printf 'aidevops-cleanup-%s-%s-%s-%s\n' "$cleanup_name" "${BASHPID:-$$}" "$sequence" "${RANDOM}${RANDOM}"
	return 0
}

#######################################
# Return 0 when a cleanup unit for this stable name is already loaded and
# running (or starting). A second launch must be a no-op rather than a nohup
# child inside the Pulse cgroup (GH#41701). Query failure returns 1 so a down
# user manager still reaches submission and the existing fallback.
# Args: $1=stable cleanup name
#######################################
_preflight_cleanup_systemd_unit_active() {
	local cleanup_name="$1"
	local active_units=""
	active_units=$(systemctl --user list-units --type=service --state=active,activating,reloading \
		--no-legend --plain --no-pager "aidevops-cleanup-${cleanup_name}-*" 2>/dev/null) || return 1
	case "$active_units" in
	*"aidevops-cleanup-${cleanup_name}-"*.service*) return 0 ;;
	esac
	return 1
}

#######################################
# Submit one cleanup helper to a bounded transient user service. The child is
# started without shell evaluation and receives only non-secret operational
# settings needed by the cleanup helpers; credentials are resolved from HOME.
# Args: $1=helper path, $2=log path, $3=stable cleanup name, $4..=helper args
#######################################
_preflight_launch_systemd_cleanup() {
	local helper="$1"
	local log_file="$2"
	local cleanup_name="$3"
	shift 3
	local runtime_max="${AIDEVOPS_CLEANUP_SYSTEMD_RUNTIME_MAX_SEC:-3600}"
	[[ "$runtime_max" =~ ^[1-9][0-9]*$ ]] || runtime_max=3600

	local unit_name=""
	_PREFLIGHT_CLEANUP_SYSTEMD_UNIT_SEQUENCE=$((_PREFLIGHT_CLEANUP_SYSTEMD_UNIT_SEQUENCE + 1))
	unit_name=$(_preflight_cleanup_systemd_unit_name \
		"$cleanup_name" "$_PREFLIGHT_CLEANUP_SYSTEMD_UNIT_SEQUENCE")
	local env_bin=""
	env_bin=$(command -v env 2>/dev/null || true)
	[[ -n "$env_bin" && -n "${HOME:-}" ]] || return 1
	mkdir -p "$(dirname "$log_file")" 2>/dev/null || return 1

	local -a allowed_env_names=(
		XDG_CONFIG_HOME XDG_CACHE_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_RUNTIME_DIR
		AIDEVOPS_LOG_DIR AIDEVOPS_TEMP_DIR AIDEVOPS_WORKTREE_BASE_DIR
		AIDEVOPS_WORKTREE_PRESERVE_PATTERNS AIDEVOPS_MAX_WORKTREES
		AIDEVOPS_WORKTREE_CLEANUP_THRESHOLD
		AIDEVOPS_MIN_WORKTREE_FREE_KB AIDEVOPS_MIN_WORKTREE_FREE_PERCENT
		AIDEVOPS_MIN_WORKTREE_FREE_PERCENT_CEILING_KB
		AIDEVOPS_HEADLESS_METRICS_FILE AIDEVOPS_ORPHAN_TRASH_ROOT
		AIDEVOPS_SKIP_INFRA_FAILURE_ESCALATION
		AIDEVOPS_DIRTY_BACKUP_ROOT AIDEVOPS_DIRTY_BACKUP_RETENTION_DAYS
		AIDEVOPS_DIRTY_BACKUP_MAX_UNTRACKED_FILES AIDEVOPS_DIRTY_BACKUP_MAX_UNTRACKED_BYTES
		AIDEVOPS_REAL_GIT_BIN AIDEVOPS_SESSION_KEY AIDEVOPS_TASK_ID
		WORKER_SESSION_KEY WORKER_TASK_NUMBER
		CLEANUP_WORKTREES_ASYNC_CADENCE_MIN DIRTY_WORKTREE_BACKUP_RETENTION_DAYS
		CLEANUP_STASHES_ASYNC_CADENCE_MIN CLEANUP_REMOTE_BRANCHES_ASYNC_CADENCE_MIN
		AIDEVOPS_REMOTE_BRANCH_CLEANUP_MIN_GH_REMAINING
		AIDEVOPS_REMOTE_BRANCH_CLEANUP_SKIP_RATE_LIMIT
		AIDEVOPS_REMOTE_BRANCH_CLEANUP_SKIP_GH AIDEVOPS_REMOTE_BRANCH_CLEANUP_APPLY
		AIDEVOPS_REMOTE_BRANCH_CLEANUP_INCLUDE_CLOSED_PR
		DISPATCH_COOLDOWN_AFTER_LAUNCH_FAILURE_SECONDS ORPHAN_MAX_AGE ORPHAN_INACTIVITY_AGE
		ORPHAN_WORKTREE_GRACE_SECS ORPHAN_DETACHED_REVIEW_ARCHIVE_SECS
		ORPHAN_GENERATED_CLEAN_ARCHIVE_SECS ORPHAN_GENERATED_DIRTY_ARCHIVE_SECS
		ORPHAN_LOCAL_COMMIT_ARCHIVE_SECS PULSE_IDLE_CPU_THRESHOLD
		WORKTREE_UNATTRIBUTED_RETENTION_DAYS AIDEVOPS_WORKTREE_ARCHIVE_RETENTION_MODE
		AIDEVOPS_WORKTREE_ARCHIVE_RETENTION_DAYS AIDEVOPS_WORKTREE_ARCHIVE_MAX_TOTAL_SIZE
		AIDEVOPS_RUNTIME_BUNDLE_PRESSURE_MAX_COUNT AIDEVOPS_RUNTIME_BUNDLE_MAX_COUNT
		AIDEVOPS_RUNTIME_BUNDLE_MAX_BYTES AIDEVOPS_RUNTIME_BUNDLE_RETENTION_SECONDS
		AIDEVOPS_WORKER_BUS_RELAY WORKER_BUS_RELAY_MIN_INTERVAL WORKER_BUS_RELAY_STATE_DIR
		WORKER_BUS_RELAY_CALL_TIMEOUT AIDEVOPS_SESSION_BUS_DIR
	)
	local -a child_env=("HOME=${HOME}" "PATH=${PATH:-/usr/local/bin:/usr/bin:/bin}")
	local env_name="" env_value=""
	for env_name in "${allowed_env_names[@]}"; do
		env_value="${!env_name:-}"
		[[ -n "$env_value" ]] && child_env+=("${env_name}=${env_value}")
	done

	systemd-run --user --unit="$unit_name" --collect --quiet --no-block \
		--description="aidevops ${cleanup_name} async cleanup" \
		--property=Type=exec \
		--property="RuntimeMaxSec=${runtime_max}" \
		--property=TimeoutStopSec=30 \
		--property=KillMode=control-group \
		--property=SendSIGKILL=yes \
		--property=Nice=10 \
		--property=IOSchedulingClass=idle \
		--property="StandardOutput=append:${log_file}" \
		--property="StandardError=append:${log_file}" \
		"$env_bin" -i "${child_env[@]}" "$helper" "$@" </dev/null >/dev/null 2>>"$log_file"
	return $?
}

#######################################
# Launch cleanup outside the parent pulse cgroup where systemd is available,
# retaining the existing nohup behaviour on other platforms or submission
# failure. Helper-level locks and cadence gates remain authoritative.
# GH#32528: the fallback starts a new session (setsid, else perl POSIX::setsid).
# launchd tears down the job's process group when pulse-wrapper.sh exits, so a
# plain nohup child was killed mid-run and cleanup never reached most repos.
# Args: $1=helper path, $2=log path, $3=stable cleanup name, $4..=helper args
#######################################
_preflight_launch_async_cleanup() {
	local helper="$1"
	local log_file="$2"
	local cleanup_name="$3"
	shift 3

	if _preflight_cleanup_systemd_user_service_available; then
		if _preflight_cleanup_systemd_unit_active "$cleanup_name"; then
			echo "[pulse-wrapper] ${cleanup_name} cleanup already running in a transient user service; launch skipped" >>"${LOGFILE:-/dev/null}"
			return 0
		fi
		if _preflight_launch_systemd_cleanup "$helper" "$log_file" "$cleanup_name" "$@"; then
			echo "[pulse-wrapper] ${cleanup_name} cleanup started in an isolated transient user service" >>"${LOGFILE:-/dev/null}"
			return 0
		fi
		echo "[pulse-wrapper] ${cleanup_name} transient cleanup submission failed; using nohup fallback" >>"${LOGFILE:-/dev/null}"
	fi

	if command -v setsid >/dev/null 2>&1; then
		setsid nohup "$helper" "$@" </dev/null >>"$log_file" 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
	elif command -v perl >/dev/null 2>&1; then
		# Stock macOS lacks setsid(1); perl's POSIX::setsid is always present.
		perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV or exit 127' nohup "$helper" "$@" \
			</dev/null >>"$log_file" 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
	else
		nohup "$helper" "$@" </dev/null >>"$log_file" 2>&1 &
	fi
	local helper_pid=$!
	disown "$helper_pid" 2>/dev/null || true
	return 0
}

#######################################
# Give the existing standalone merge routine a non-blocking head start before
# cleanup, capacity calculation, and early dispatch. The routine owns its own
# cross-process lock and timeout, so concurrent launchd/pulse kicks collapse to
# one runner without making dispatch wait for CI, review, or GitHub latency.
#######################################
_preflight_start_merge_first() {
	if [[ "${AIDEVOPS_PULSE_ASYNC_MERGE_FIRST:-1}" != "1" ]]; then
		echo "[pulse-wrapper] merge-first kick disabled by AIDEVOPS_PULSE_ASYNC_MERGE_FIRST" >>"$LOGFILE"
		return 0
	fi

	local merge_routine="${PULSE_MERGE_ROUTINE_HELPER:-${SCRIPT_DIR}/pulse-merge-routine.sh}"
	if [[ ! -x "$merge_routine" ]]; then
		echo "[pulse-wrapper] merge-first kick skipped: routine unavailable at ${merge_routine}" >>"$LOGFILE"
		return 0
	fi

	local kick_log="${PULSE_MERGE_FIRST_KICK_LOG:-${HOME}/.aidevops/logs/pulse-merge-routine-kick.log}"
	mkdir -p "$(dirname "$kick_log")" 2>/dev/null || true
	nohup "$merge_routine" run </dev/null >>"$kick_log" 2>&1 &
	local kick_pid=$!
	disown "$kick_pid" 2>/dev/null || true
	echo "[pulse-wrapper] merge-first kick started asynchronously (pid=${kick_pid})" >>"$LOGFILE"
	if declare -F pulse_stats_increment >/dev/null 2>&1; then
		pulse_stats_increment "pulse_merge_first_kick_started" 2>/dev/null || true
	fi
	return 0
}

#######################################
# Start the isolated async cleanup helpers (GH#37218). Launching is cheap and
# never consumes the pulse cycle budget, so it runs before early dispatch and
# outside any budgeted stage: a long first wave must not defer
# preflight_cleanup_and_ledger and starve worktree cleanup. Each helper keeps
# its own single-runner lock and cadence gate. Missing helpers are skipped;
# their synchronous fallbacks stay in _preflight_cleanup_and_ledger.
#
# Sets _PULSE_ASYNC_CLEANUPS_STARTED=1 in the caller shell so the later
# cleanup stage does not launch the same helpers twice in one cycle.
#######################################
_preflight_start_async_cleanups() {
	local logs_dir="${HOME}/.aidevops/logs"
	_PULSE_ASYNC_CLEANUPS_STARTED=1
	# GH#20554/GH#29292: worktree cleanup (20+ worktrees × 2-5s gh API calls)
	# runs in a transient user service on systemd so the parent pulse
	# TimeoutStartSec cannot kill it. Cadence: CLEANUP_WORKTREES_ASYNC_CADENCE_MIN.
	# Progress and last-run timestamp: ~/.aidevops/logs/cleanup_worktrees.*
	local worktrees_helper="${SCRIPT_DIR}/cleanup-worktrees-async-helper.sh"
	if [[ -x "$worktrees_helper" ]]; then
		_preflight_launch_async_cleanup "$worktrees_helper" \
			"${logs_dir}/cleanup_worktrees.log" "worktrees" || true
	fi
	# GH#21997/GH#29292: stash auditing uses the same isolated launcher.
	# Progress: ~/.aidevops/logs/cleanup_stashes.*
	local stashes_helper="${SCRIPT_DIR}/cleanup-stashes-async-helper.sh"
	if [[ -x "$stashes_helper" ]]; then
		_preflight_launch_async_cleanup "$stashes_helper" \
			"${logs_dir}/cleanup_stashes.log" "stashes" || true
	fi
	# GH#22415/GH#29292: remote branch cleanup stays dry-run by default and
	# skips when GitHub API budget is below the configured floor.
	# Progress: ~/.aidevops/logs/cleanup_remote_branches.*
	local remote_branches_helper="${SCRIPT_DIR}/cleanup-remote-branches-async-helper.sh"
	if [[ -x "$remote_branches_helper" ]]; then
		_preflight_launch_async_cleanup "$remote_branches_helper" \
			"${logs_dir}/cleanup_remote_branches.log" "remote-branches" || true
	fi
	_preflight_start_worker_bus_relay || true
	return 0
}

#######################################
# t18911/GH#37327: start the session-bus steering relay (t18905) detached,
# outside the cycle budget. As a budgeted pipeline stage it was deferred on
# every cycle, so running workers never received maintainer-steering
# pointers. Pulse calls this at cycle start and on every busy-lock tick
# (_pulse_run_routines_while_busy). The helper owns its single-runner lock,
# per-worker interval, per-call timeouts, stop/rate-limit/circuit checks and
# the REST-core deferrable gate, so a run that finds another run, no live
# worker or no budget exits at once. AIDEVOPS_WORKER_BUS_RELAY=0 disables it.
#######################################
_preflight_start_worker_bus_relay() {
	[[ "${AIDEVOPS_WORKER_BUS_RELAY:-1}" != "0" ]] || return 0
	[[ -z "${STOP_FLAG:-}" || ! -f "$STOP_FLAG" ]] || return 0
	local relay_helper="${SCRIPT_DIR}/worker-bus-relay-helper.sh"
	[[ -x "$relay_helper" ]] || return 0
	_preflight_launch_async_cleanup "$relay_helper" \
		"${HOME}/.aidevops/logs/worker-bus-relay.log" "worker-bus-relay" relay || true
	return 0
}

#######################################
# Cleanup + zombie reap + ledger maintenance. Runs before worker counting
# so count_active_workers sees accurate slot availability.
#######################################
_preflight_cleanup_and_ledger() {
	run_stage_with_timeout "cleanup_orphans" "$PRE_RUN_STAGE_TIMEOUT" cleanup_orphans || true
	run_stage_with_timeout "cleanup_stale_opencode" "$PRE_RUN_STAGE_TIMEOUT" cleanup_stale_opencode || true
	run_stage_with_timeout "cleanup_stalled_workers" "$PRE_RUN_STAGE_TIMEOUT" cleanup_stalled_workers || true
	if declare -F cleanup_stale_session_locks >/dev/null 2>&1; then
		run_stage_with_timeout "cleanup_stale_session_locks" "$PRE_RUN_STAGE_TIMEOUT" cleanup_stale_session_locks || true
	fi
	if declare -F sweep_closed_auto_dispatch_issues >/dev/null 2>&1; then
		run_stage_with_timeout "sweep_closed_auto_dispatch_issues" "$PRE_RUN_STAGE_TIMEOUT" sweep_closed_auto_dispatch_issues || true
	fi
	# GH#38141: idle GitHub request-coordination state otherwise grows without
	# bound. The collector is stamp-limited to one completed sweep per day and
	# self-budgets below this timeout, so it amortises without blocking dispatch.
	if declare -F gh_request_state_gc >/dev/null 2>&1; then
		local _gh_request_state_gc_timeout="${GH_REQUEST_STATE_GC_TIMEOUT:-60}"
		[[ "$_gh_request_state_gc_timeout" =~ ^[0-9]+$ ]] || _gh_request_state_gc_timeout=60
		run_stage_with_timeout "gh_request_state_gc" "$_gh_request_state_gc_timeout" gh_request_state_gc || true
	fi
	# Fast API-free recovery runs synchronously before the long async cleanup.
	# This prevents a stale async lock from leaving the dispatch worktree cap
	# saturated by abandoned detached linter/regression fixtures.
	if declare -F cleanup_stale_temp_worktrees >/dev/null 2>&1; then
		local _temp_cleanup_timeout="${TEMP_WORKTREE_CLEANUP_TIMEOUT:-60}"
		[[ "$_temp_cleanup_timeout" =~ ^[0-9]+$ ]] || _temp_cleanup_timeout=60
		run_stage_with_timeout "cleanup_stale_temp_worktrees" "$_temp_cleanup_timeout" cleanup_stale_temp_worktrees || true
	fi
	# GH#37218: async worktree/stash/remote-branch helpers normally start from
	# _run_preflight_stages before early dispatch, outside the cycle budget.
	# Standalone callers (or a cycle that has not started them) launch here.
	if [[ "${_PULSE_ASYNC_CLEANUPS_STARTED:-0}" != "1" ]]; then
		_preflight_start_async_cleanups || true
	fi
	# Fallbacks for missing async helpers stay synchronous and budgeted.
	if [[ ! -x "${SCRIPT_DIR}/cleanup-worktrees-async-helper.sh" ]]; then
		# Old GH#18979 behaviour: synchronous with a short timeout.
		run_stage_with_timeout "cleanup_worktrees" 60 cleanup_worktrees 60 || true
	fi
	if [[ ! -x "${SCRIPT_DIR}/cleanup-stashes-async-helper.sh" ]]; then
		run_stage_with_timeout "cleanup_stashes" "$PRE_RUN_STAGE_TIMEOUT" cleanup_stashes || true
	fi

	# GH#25136: OpenCode DB archive/VACUUM is heavy SQLite maintenance, not
	# dispatch preflight work. setup_opencode_db_archive installs a dedicated
	# low-priority scheduler for opencode-db-archive-async-helper.sh so archive
	# and VACUUM cadence no longer tracks every pulse cycle.

	# t1751: Reap zombie workers whose PRs have been merged by the deterministic merge pass.
	# Runs before worker counting so count_active_workers sees accurate slot availability.
	run_stage_with_timeout "reap_zombie_workers" "$PRE_RUN_STAGE_TIMEOUT" reap_zombie_workers || true

	# GH#6696: Expire stale in-flight ledger entries and prune old completed/failed ones.
	# This runs before worker counting so count_active_workers sees accurate ledger state.
	local _ledger_helper="${SCRIPT_DIR}/dispatch-ledger-helper.sh"
	if [[ -x "$_ledger_helper" ]]; then
		local expired_count
		expired_count=$("$_ledger_helper" expire 2>/dev/null) || expired_count=0
		"$_ledger_helper" prune >/dev/null 2>&1 || true
		if [[ "${expired_count:-0}" -gt 0 ]]; then
			echo "[pulse-wrapper] Dispatch ledger: expired ${expired_count} stale in-flight entries (GH#6696)" >>"$LOGFILE"
		fi
	fi
	return 0
}

#######################################
# Full capacity allocation + session count warning after the first wave.
# The first wave calculates local host capacity and uses existing allocations;
# the normal refill sees refreshed cross-repository priority allocations.
#######################################
_preflight_capacity() {
	# GH#21470: per-substage timing so slow callers are identifiable in
	# pulse-stage-timings.log. Each _log_substage_timing call writes one TSV
	# record with the same format as run_stage_with_timeout outer records.
	local _ss0=$SECONDS
	calculate_max_workers
	_log_substage_timing "substage:capacity/calculate_max_workers" "$_ss0" 0

	local _ss1=$SECONDS
	if _preflight_rest_core_allows_next "calculate_priority_allocations"; then
		calculate_priority_allocations
		_log_substage_timing "substage:capacity/calculate_priority_allocations" "$_ss1" 0
	else
		_log_substage_timing "substage:capacity/calculate_priority_allocations" "$_ss1" 0 skipped
	fi

	local _ss2=$SECONDS
	local _session_ct
	_session_ct=$(check_session_count)
	if [[ "${_session_ct:-0}" -gt "$SESSION_COUNT_WARN" ]]; then
		echo "[pulse-wrapper] Session warning: $_session_ct interactive sessions open (threshold: $SESSION_COUNT_WARN). Each consumes 100-440MB + language servers. Consider closing unused tabs." >>"$LOGFILE"
	fi
	_log_substage_timing "substage:capacity/check_session_count" "$_ss2" 0

	return 0
}

#######################################
# Return whether another deferrable preflight work unit may start.
#######################################
_preflight_rest_core_allows_next() {
	local context="$1"
	local budget_rc=0
	if declare -F pulse_rest_core_priority_allows_next >/dev/null 2>&1; then
		pulse_rest_core_priority_allows_next deferrable "$context" || budget_rc=$?
	elif declare -F pulse_rest_core_priority_allows >/dev/null 2>&1; then
		pulse_rest_core_priority_allows deferrable || budget_rc=$?
	else
		return 0
	fi
	[[ "$budget_rc" -eq 0 ]] && return 0
	echo "[pulse-wrapper] preflight: REST-core reserve reached at ${context}; remaining deferrable work deferred (GH#29742)" >>"$LOGFILE"
	return 1
}

#######################################
# Oldest attempted substage first; bootstrap from completion epochs on upgrade.
#######################################
_preflight_label_maintenance_order() {
	local state_file="${AIDEVOPS_LABEL_MAINTENANCE_STATE_FILE:-${PULSE_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/pulse}/label-maintenance-epochs}.attempts"
	local key="" epoch="" extra=""
	local consolidation=0 backfill=0 simplification=0
	[[ -f "$state_file" ]] || state_file="${state_file%.attempts}"
	if [[ -r "$state_file" && -f "$state_file" ]]; then
		while read -r key epoch extra; do
			[[ -z "$extra" && "$epoch" =~ ^[0-9]+$ ]] || continue
			case "$key" in
				consolidation) consolidation="$epoch" ;;
				backfill) backfill="$epoch" ;;
				simplification) simplification="$epoch" ;;
			esac
		done <"$state_file"
	fi
	printf '%s consolidation\n%s backfill\n%s simplification\n' "$consolidation" "$backfill" "$simplification" |
		sort -s -n -k1,1 | cut -d' ' -f2
	return 0
}

#######################################
# Persist only successful completions, without exposing a partially written file.
#######################################
_preflight_label_maintenance_completed() {
	local completed_key="$1"
	local state_file="${2:-${AIDEVOPS_LABEL_MAINTENANCE_STATE_FILE:-${PULSE_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/pulse}/label-maintenance-epochs}}"
	local key="" epoch="" extra="" tmp=""
	mkdir -p "${state_file%/*}" || return 1
	tmp=$(mktemp "${state_file}.XXXXXX") || return 1
	if [[ -r "$state_file" && -f "$state_file" ]]; then
		while read -r key epoch extra; do
			[[ "$key" != "$completed_key" && -z "$extra" && "$epoch" =~ ^[0-9]+$ ]] || continue
			case "$key" in consolidation|backfill|simplification) printf '%s %s\n' "$key" "$epoch" >>"$tmp" ;; esac
		done <"$state_file"
	fi
	printf '%s %s\n' "$completed_key" "$(date +%s)" >>"$tmp"
	mv -f "$tmp" "$state_file" || return 1
	return 0
}

# Count attempts at the first substage before it starts, so a timeout does not
# erase the evidence. Reset only after that substage actually completes.
_preflight_label_maintenance_first_attempt() {
	local key="$1"
	local state_file="${AIDEVOPS_LABEL_MAINTENANCE_STATE_FILE:-${PULSE_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/pulse}/label-maintenance-epochs}.first-attempt"
	local previous="" count=0 tmp
	if [[ -r "$state_file" ]]; then
		read -r previous count <"$state_file" || true
	fi
	[[ "$previous" == "$key" && "$count" =~ ^[0-9]+$ ]] || count=0
	count=$((count + 1))
	mkdir -p "${state_file%/*}" || return 1
	tmp=$(mktemp "${state_file}.XXXXXX") || return 1
	printf '%s %s\n' "$key" "$count" >"$tmp"
	mv -f "$tmp" "$state_file" || return 1
	if [[ "$count" -ge 3 ]]; then
		echo "[pulse-wrapper] Label maintenance: $key first for $count attempts without completion" >>"$LOGFILE"
	fi
	return 0
}

#######################################
# Cross-repository needs-* label maintenance. Runs after the first dispatch so
# already-eligible work can boot while these idempotent sweeps expose additional
# candidates for the post-maintenance refill.
#######################################
_preflight_label_maintenance() {
	local timeout="${1:-${PRE_RUN_STAGE_TIMEOUT:-600}}"
	[[ "$timeout" =~ ^[1-9][0-9]*$ ]] || return 1
	# Reserve 30s for an in-flight API/git unit and watchdog scheduling. Each
	# substage gets a share of the remaining time; partials count as attempts
	# for ordering, but never as completed sweeps in label-maintenance-epochs.
	local stage_deadline=$(($(date +%s) + timeout - 30)) remaining=3 now
	local state_file="${AIDEVOPS_LABEL_MAINTENANCE_STATE_FILE:-${PULSE_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/pulse}/label-maintenance-epochs}"
	local _LABEL_MAINTENANCE_DEADLINE=0 _LABEL_MAINTENANCE_KEY=""
	local _LABEL_CURSOR_FILE="" _LABEL_CURSOR_SLUG="" _LABEL_CURSOR_PHASE=0 _LABEL_CURSOR_ISSUE=0
	mkdir -p "${state_file%/*}" || return 1
	local key context fn timing started rc first=1 first_key=""
	while IFS= read -r key; do
		case "$key" in
			consolidation) context="label_maintenance_consolidation_reevaluate"; fn="_reevaluate_consolidation_labels"; timing="reevaluate_consolidation_labels" ;;
			backfill) context="label_maintenance_consolidation_backfill"; fn="_backfill_stale_consolidation_labels"; timing="backfill_consolidation_labels" ;;
			simplification) context="label_maintenance_simplification_reevaluate"; fn="_reevaluate_simplification_labels"; timing="reevaluate_simplification_labels" ;;
			*) continue ;;
		esac
		now=$(date +%s)
		[[ "$now" -lt "$stage_deadline" ]] || return 0
		_LABEL_MAINTENANCE_DEADLINE=$((now + (stage_deadline - now) / remaining))
		remaining=$((remaining - 1))
		_LABEL_MAINTENANCE_KEY="$key"
		_LABEL_CURSOR_FILE="${state_file}.${key}.cursor"
		_LABEL_CURSOR_SLUG="" _LABEL_CURSOR_PHASE=0 _LABEL_CURSOR_ISSUE=0
		if [[ -r "$_LABEL_CURSOR_FILE" ]]; then
			read -r _LABEL_CURSOR_SLUG _LABEL_CURSOR_PHASE _LABEL_CURSOR_ISSUE <"$_LABEL_CURSOR_FILE" || true
			if [[ ! "$_LABEL_CURSOR_SLUG" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ || ! "$_LABEL_CURSOR_PHASE" =~ ^[0-9]+$ || ! "$_LABEL_CURSOR_ISSUE" =~ ^[0-9]+$ ]]; then
				_LABEL_CURSOR_SLUG="" _LABEL_CURSOR_PHASE=0 _LABEL_CURSOR_ISSUE=0
			fi
		fi
		_preflight_rest_core_allows_next "$context" || return 0
		if [[ "$first" -eq 1 ]]; then
			_preflight_label_maintenance_first_attempt "$key" || true
			first=0
			first_key="$key"
		fi
		started=$SECONDS
		_preflight_label_maintenance_completed "$key" "${state_file}.attempts" || return 1
		rc=0
		"$fn" || rc=$?
		_log_substage_timing "substage:label_maintenance/${timing}" "$started" "$rc"
		[[ "$rc" -eq 2 ]] && continue
		[[ "$rc" -eq 0 ]] || return "$rc"
		_preflight_label_maintenance_completed "$key" || echo "[pulse-wrapper] Could not persist label-maintenance completion: $key" >>"$LOGFILE"
		if [[ "$key" == "$first_key" ]]; then
			rm -f "${AIDEVOPS_LABEL_MAINTENANCE_STATE_FILE:-${PULSE_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/pulse}/label-maintenance-epochs}.first-attempt"
			first=2
		fi
	done < <(_preflight_label_maintenance_order)

	return 0
}

# t18667: raw cycle seconds the post-label refill needs at admission. Its
# dispatch_max round enumerates only while the finalise reserve, the
# per-candidate floor and the measured full-scan enumeration estimate all
# remain (_dispatch_cycle_budget_admits_round, GH#33560). Admitting at the
# configured minimum alone let optional pre-refill work spend that budget: the
# refill was admitted and then skipped before enumeration (remaining=700s and
# 724s against floor=600s enumeration=300s). The configured minimum stays a
# lower bound. The dispatch reserve is ignored when that gate is off, its
# estimator is not loaded, or it could never fit one cycle.
# GH#36603: round admission also requires the pre-stage margin on top of the
# floor, so the reserve includes it (0 when the margin helper is not loaded).
# Stdout: seconds. Returns 1 when the configured minimum is invalid.
_preflight_post_label_refill_required_seconds() {
	local required="${PULSE_POST_LABEL_REFILL_MIN_REMAINING_SECONDS:-${PRE_RUN_STAGE_TIMEOUT:-600}}"
	local finalise="${AIDEVOPS_PULSE_CYCLE_FINALISE_RESERVE_S:-90}" floor="${DISPATCH_PER_CANDIDATE_TIMEOUT_FLOOR:-600}"
	local cycle="${PULSE_STALE_THRESHOLD:-}" lock="${PULSE_LOCK_MAX_AGE_S:-1800}" enumeration="" reserve=0 margin=0
	[[ "$required" =~ ^[1-9][0-9]*$ ]] || return 1
	if [[ "${AIDEVOPS_PULSE_DISPATCH_BUDGET_RESERVE:-1}" == "1" && "$finalise" =~ ^[0-9]{1,5}$ &&
		"$cycle" =~ ^[1-9][0-9]{0,8}$ && "$lock" =~ ^[1-9][0-9]{0,8}$ ]] &&
		declare -F _dispatch_enumeration_expected_seconds >/dev/null 2>&1; then
		[[ "$floor" =~ ^[1-9][0-9]*$ ]] || floor=600
		[[ "$lock" -lt "$cycle" ]] && cycle="$lock"
		enumeration=$(_PULSE_FIRST_DISPATCH_WAVE=0 _dispatch_enumeration_expected_seconds) || enumeration=""
		if declare -F _dispatch_prestage_margin_seconds >/dev/null 2>&1; then
			margin=$(_dispatch_prestage_margin_seconds) || margin=0
		fi
		[[ "$margin" =~ ^[0-9]{1,5}$ ]] || margin=0
		if [[ "${#floor}" -le 9 && "$enumeration" =~ ^[0-9]{1,5}$ ]]; then
			reserve=$((10#$finalise + 10#$floor + 10#$margin + 10#$enumeration))
			((reserve > required && reserve < cycle)) && required="$reserve"
		fi
	fi
	printf '%s\n' "$required"
	return 0
}

# Give optional pre-refill work only the time left before the refill's
# admission threshold. The watchdog polls every two seconds and needs time to
# terminate a stalled child, so reserve five seconds beyond the refill budget.
# t18667: while the refill still fits, protect its real admission budget with
# a 60 s margin. Clamped stages overran a 5 s margin by 6-24 s (70 s with REST
# degraded) and admission runs 2-5 s after the refill gate. Once the refill no
# longer fits it is skipped regardless, so keep the configured minimum rather
# than starving the optional work for a refill that cannot run.
# An unknown clock/budget fails open to the next stage, never to unbounded work.
_preflight_refill_reserved_timeout() {
	local stage_limit="$1"
	local configured="${PULSE_POST_LABEL_REFILL_MIN_REMAINING_SECONDS:-${PRE_RUN_STAGE_TIMEOUT:-600}}"
	local refill_reserve="" margin=5 remaining=""
	[[ "$stage_limit" =~ ^[1-9][0-9]*$ ]] || return 1
	refill_reserve=$(_preflight_post_label_refill_required_seconds) || return 1
	if [[ "$refill_reserve" -gt "$configured" ]]; then
		remaining=$(_pulse_cycle_remaining_seconds 0) || return 1
		if [[ "$remaining" =~ ^-?[0-9]+$ && "$remaining" -ge "$refill_reserve" ]]; then
			margin=60
		else
			refill_reserve="$configured"
		fi
	fi
	local available=""
	available=$(_pulse_cycle_remaining_seconds "$((refill_reserve + margin))") || return 1
	[[ "$available" -gt 0 ]] || return 1
	[[ "$available" -lt "$stage_limit" ]] && stage_limit="$available"
	printf '%s\n' "$stage_limit"
	return 0
}

# GH#37986: log-only mirror of the reserve _preflight_refill_reserved_timeout
# applies, so a deferral line says how far short the cycle fell. Keep the
# reserve and margin rules identical to that gate. This never admits a stage.
# Stdout: "remaining=<s>s, required=<s>s" ("?" for an unavailable value).
_preflight_refill_reserved_deficit() {
	local configured="${PULSE_POST_LABEL_REFILL_MIN_REMAINING_SECONDS:-${PRE_RUN_STAGE_TIMEOUT:-600}}"
	local refill_reserve="" margin=5 remaining="" required="?"
	remaining=$(_pulse_cycle_remaining_seconds 0) || remaining=""
	[[ "$remaining" =~ ^-?[0-9]+$ ]] || remaining=""
	refill_reserve=$(_preflight_post_label_refill_required_seconds) || refill_reserve=""
	if [[ "$refill_reserve" =~ ^[0-9]+$ ]]; then
		if [[ "$configured" =~ ^[0-9]+$ && "$refill_reserve" -gt "$configured" ]]; then
			if [[ -n "$remaining" && "$remaining" -ge "$refill_reserve" ]]; then
				margin=60
			else
				refill_reserve="$configured"
			fi
		fi
		# The gate needs at least one second beyond the reserve and its margin.
		required=$((refill_reserve + margin + 1))
	fi
	printf 'remaining=%ss, required=%ss\n' "${remaining:-?}" "$required"
	return 0
}

#######################################
# Normalize NMR only after live author-authority, provenance, breaker, and
# security classification in auto_approve_maintainer_issues. Running this after the first
# fill but before candidate snapshot invalidation lets newly trusted candidates
# enter the same-cycle refill without delaying already-eligible work.
#######################################
_preflight_trusted_nmr_reconcile() {
	local stage_timeout="${1:-$PRE_RUN_STAGE_TIMEOUT}"
	run_stage_with_timeout "auto_approve_maintainer_issues" "$stage_timeout" auto_approve_maintainer_issues || true
	return 0
}

#######################################
# Early dispatch pass + routine comment responses.
#
# Fills available worker slots BEFORE heavy housekeeping. Workers take
# 25-30s to cold-start (sandbox-exec + opencode), so dispatching here lets
# them boot in parallel with the remaining housekeeping stages
# (close_issues_with_merged_prs ~260s, prefetch_state ~130s, etc.).
# The main dispatch at the end of the cycle catches any slots freed by
# housekeeping. Without this, workers sit idle for ~7 minutes of cleanup.
#######################################
_preflight_early_dispatch() {
	# Internal, dynamically scoped only to this fill. Never export to workers
	# or use it to bypass dispatch admission, trust, claim or ledger checks.
	local _PULSE_FIRST_DISPATCH_WAVE=1
	# First waves use a separate durable partial key, retaining an interrupted
	# ranked remainder without contaminating the full-census snapshot.
	# GH#36122: label this path in apply_dispatch_max's breaker skip line.
	local _PULSE_DISPATCH_BREAKER_CONTEXT="early"
	if [[ -f "$STOP_FLAG" ]]; then
		echo "[pulse-wrapper] Stop flag present — skipping early dispatch_max" >>"$LOGFILE"
	else
		# GH#22399: dispatch_max ultimately calls dispatch_with_dedup(), whose
		# external-author gate applies needs-maintainer-review fail-closed before
		# worker launch. Keep that trust-boundary check in the dispatch path rather
		# than depending on the asynchronous issue-triage GitHub Actions workflow.
		echo "[pulse-wrapper] Early dispatch_max: dispatching workers before housekeeping" >>"$LOGFILE"
		# GH#28971: the first fill is a latency-sensitive fast path. Keep blocked
		# children filtered from its fetched snapshot, but defer dependency graph
		# normalization/refetch to housekeeping and normal sweeps. Pass the mode as an
		# internal argument so it cannot leak into launched worker environments.
		_preflight_run_dispatch_stage "early_dispatch" apply_dispatch_max "skip"
	fi

	# Routine comment responses: scan routine-tracking issues for unanswered
	# user comments and dispatch lightweight Haiku workers to respond.
	# Runs before heavy housekeeping so responses are fast.
	if _preflight_rest_core_allows_next "routine_comment_responses"; then
		dispatch_routine_comment_responses || true
	fi
	return 0
}

#######################################
# Return whether the post-label refill has enough measured wall-clock budget
# to start. The refill retains candidate-level timeouts; this admission gate
# prevents a second full dispatch pass from starting near the cycle ceiling.
# t18667: require the refill's real dispatch admission budget so a refill that
# admission would skip is not started (and does not invalidate the snapshot).
#######################################
_preflight_post_label_refill_wall_clock_allows() {
	local required_seconds="${PULSE_POST_LABEL_REFILL_MIN_REMAINING_SECONDS:-${PRE_RUN_STAGE_TIMEOUT:-600}}"
	local remaining_seconds=""
	if [[ "$required_seconds" =~ ^[1-9][0-9]*$ ]]; then
		required_seconds=$(_preflight_post_label_refill_required_seconds) || required_seconds=""
	fi
	remaining_seconds=$(_pulse_cycle_remaining_seconds 0) || remaining_seconds=""

	if [[ ! "$required_seconds" =~ ^[1-9][0-9]*$ || -z "$remaining_seconds" ]]; then
		echo "[pulse-wrapper] Post-label dispatch_max skipped: wall-clock budget unavailable (required=${required_seconds:-?})" >>"$LOGFILE"
		if declare -F pulse_stats_increment >/dev/null 2>&1; then
			pulse_stats_increment "pulse_post_label_refill_wall_clock_skipped" 2>/dev/null || true
		fi
		_PULSE_BUDGET_STAGE_DEFERRED=1
		return 1
	fi

	[[ "$remaining_seconds" -lt 0 ]] && remaining_seconds=0
	if [[ "$remaining_seconds" -lt "$required_seconds" ]]; then
		echo "[pulse-wrapper] Post-label dispatch_max skipped: insufficient wall-clock budget (remaining=${remaining_seconds}s, required=${required_seconds}s)" >>"$LOGFILE"
		if declare -F pulse_stats_increment >/dev/null 2>&1; then
			pulse_stats_increment "pulse_post_label_refill_wall_clock_skipped" 2>/dev/null || true
		fi
		_PULSE_BUDGET_STAGE_DEFERRED=1
		return 1
	fi
	return 0
}

#######################################
# t19324: run a preflight dispatch stage under the dispatch lock
# (pulse-instance-lock.sh); a busy lock skips it.
# Without the lock module (standalone sourcing) the stage runs directly.
# Arguments: $1 - stage label; $2... - command and arguments
#######################################
_preflight_run_dispatch_stage() {
	local stage="$1"
	shift
	if declare -F pulse_run_with_dispatch_lock >/dev/null 2>&1; then
		pulse_run_with_dispatch_lock "$stage" "$@"
		return $?
	fi
	"$@"
	return $?
}

#######################################
# Refill after label maintenance without repeating routine-comment responses.
# Invalidate the cycle-scoped candidate snapshot first so apply_dispatch_max
# sees labels changed by maintenance while preserving the existing claim,
# ledger, trust, and per-candidate timeout gates across multiple fill passes.
# t19324: the invalidation removes shared first-wave and handoff censuses, so
# it runs inside the dispatch lock together with the round.
#######################################
_preflight_post_label_refill() {
	# GH#36122: label this path in apply_dispatch_max's breaker skip line.
	local _PULSE_DISPATCH_BREAKER_CONTEXT="post_label"
	if [[ -f "$STOP_FLAG" ]]; then
		echo "[pulse-wrapper] Stop flag present — skipping post-label dispatch_max" >>"$LOGFILE"
	else
		_preflight_post_label_refill_wall_clock_allows || return 0
		_preflight_run_dispatch_stage "post_label_refill" _preflight_post_label_refill_round
	fi
	return 0
}

_preflight_post_label_refill_round() {
	if ! _dispatch_invalidate_candidate_snapshot "label_maintenance_complete"; then
		echo "[pulse-wrapper] Post-label dispatch_max skipped: unable to invalidate candidate snapshot" >>"$LOGFILE"
		return 0
	fi
	echo "[pulse-wrapper] Post-label dispatch_max: refilling after label maintenance" >>"$LOGFILE"
	# GH#33944: refill already-eligible work before a full blocked-backlog
	# normalization can consume the candidate admission budget. Existing
	# housekeeping and normal sweeps retain dependency normalization; live
	# per-candidate dependency/claim gates still apply to this fast refill.
	apply_dispatch_max "skip"
	return 0
}

# t2443: _preflight_daily_scans() was removed here. Its children (complexity_scan,
# coderabbit_review, post_merge_scanner, auto_decomposer_scanner, dedup_cleanup,
# fast_fail_prune_expired) are now promoted to top-level stages in
# _run_preflight_stages() with independent timeouts. See the call site below.

#######################################
# GH#37939: cooperative budget for the single-pass reconcile child. It must
# end before the stage watchdog, keeping the 20s allowance of the former
# 380/360 pair: min(configured RECONCILE_TIME_BUDGET_SECS, stage - 20), floor
# 1s. A configured 0 (unbounded) or longer budget is clamped; a shorter one
# is kept. A non-numeric value uses the child's own 360s default.
# Arguments: $1 - stage watchdog budget in seconds
# Output: cooperative budget in seconds
#######################################
_preflight_reconcile_cooperative_budget() {
	local stage_budget="$1"
	local configured="${RECONCILE_TIME_BUDGET_SECS:-360}" cap=1
	[[ "$configured" =~ ^[0-9]+$ ]] || configured=360
	[[ "$stage_budget" =~ ^[0-9]+$ ]] && cap=$((stage_budget - 20))
	[[ "$cap" -ge 1 ]] || cap=1
	if [[ "$configured" -eq 0 || "$configured" -gt "$cap" ]]; then
		configured="$cap"
	fi
	printf '%s\n' "$configured"
	return 0
}

#######################################
# Run reconcile_issues_single_pass under its stage watchdog with the clamped
# cooperative budget. The function-local shadow reaches only this stage's
# child (dynamic scope), never later stages or direct callers.
# Arguments: $1 - stage watchdog budget in seconds
#######################################
_preflight_run_reconcile_single_pass() {
	local stage_budget="$1" cooperative_budget
	cooperative_budget=$(_preflight_reconcile_cooperative_budget "$stage_budget")
	local RECONCILE_TIME_BUDGET_SECS="$cooperative_budget"
	run_stage_with_timeout "reconcile_issues_single_pass" "$stage_budget" reconcile_issues_single_pass
	return $?
}

#######################################
# Ownership normalization + issue reconciliation stages.
# Ensures active labels reflect ownership (prevents multi-worker overlap),
# closes issues whose linked PRs already merged, and reconciles status:done
# stuck states. Trusted NMR reconciliation runs before the refill instead.
#######################################
_preflight_ownership_reconcile() {
	local outer_budget="${1:-${PRE_RUN_STAGE_TIMEOUT:-600}}"
	[[ "$outer_budget" =~ ^[1-9][0-9]*$ ]] || outer_budget=600
	# The wrapper may clamp the requested timeout to the remaining cycle time.
	# Its exported deadline, not the original argument, bounds both children.
	local deadline="${PULSE_STAGE_DEADLINE_EPOCH:-}" now="" deadline_remaining=""
	if [[ "$deadline" =~ ^[1-9][0-9]*$ ]] && now=$(date +%s 2>/dev/null) && [[ "$now" =~ ^[0-9]+$ ]]; then
		deadline_remaining=$((deadline - now))
		if [[ "$deadline_remaining" -le 0 ]]; then
			echo "[pulse-wrapper] Ownership reconciliation deferred: parent deadline exhausted" >>"$LOGFILE"
			return 124
		fi
		[[ "$outer_budget" -le "$deadline_remaining" ]] || outer_budget="$deadline_remaining"
	fi
	# Synchronous recovery shares this cycle's clock. When catch-up is pending,
	# leave it half the available ownership allocation instead of consuming all
	# remaining time. Standalone calls and unclamped async runs keep their budget.
	if [[ -n "$deadline_remaining" && "${AIDEVOPS_PULSE_STAGE_CYCLE_CLAMP:-1}" == "1" && "$outer_budget" -ge 30 ]] &&
		declare -F _pulse_blocker_refresh_starved >/dev/null 2>&1 && _pulse_blocker_refresh_starved; then
		outer_budget=$((outer_budget / 2))
		echo "[pulse-wrapper] Ownership reconciliation reserving time for blocker recovery: budget=${outer_budget}s" >>"$LOGFILE"
	fi
	local ownership_start=$SECONDS reserve=8 reconcile_budget remaining
	# Leave room for the outer wrapper's two-second watchdog cadence and cleanup.
	[[ "$outer_budget" -gt 16 ]] || reserve=2
	# GH#21470: per-substage timing for the unwrapped prefetch_contribution_watch
	# call. The three run_stage_with_timeout calls below are already individually
	# timed by that wrapper; prefetch_contribution_watch was the blind spot.
	local _ss0=$SECONDS
	# Contribution watch: lightweight scan of external issues/PRs (t1419).
	prefetch_contribution_watch
	_log_substage_timing "substage:ownership_reconcile/prefetch_contribution_watch" "$_ss0" 0

	# GH#36908: live intake has its own timeout, before the cache/cursor pass
	# starts its internal cooperative budget. A stale snapshot cannot hide intake.
	local intake_budget=$((outer_budget - (SECONDS - ownership_start) - reserve))
	if [[ "$intake_budget" -gt 0 ]]; then
		[[ "$intake_budget" -le 60 ]] || intake_budget=60
		run_stage_with_timeout "reconcile_new_external_issues" "$intake_budget" reconcile_new_external_issues || true
	fi

	# t2776: single-pass reconcile — iterates the issue list ONCE per repo and
	# applies all five reconcile checks in sub-stage order (close-merged-PR,
	# stale-done, open-with-merged-PR, parent-task, labelless backfill).
	# Replaces the five sequential stage calls that each had their own per-repo
	# fetch loop; now 5N → N iterations per cycle.
	# Run the shorter, higher-value pass first. Its cooperative budget (at most
	# 360s) is clamped 20s inside this stage budget so it yields at its cursor
	# before the watchdog (GH#37939); normalization receives the time left.
	# GH#35684: normalization is the only recovery for stranded dispatch claims,
	# so when the budget allows both stages, keep a floor for it.
	local normalize_floor="${AIDEVOPS_PULSE_NORMALIZE_FLOOR_S:-60}"
	[[ "$normalize_floor" =~ ^[0-9]+$ ]] || normalize_floor=60
	remaining=$((outer_budget - (SECONDS - ownership_start) - reserve))
	if [[ "$remaining" -gt 0 ]]; then
		reconcile_budget=$remaining
		if [[ "$remaining" -gt $((normalize_floor * 2)) ]]; then
			reconcile_budget=$((remaining - normalize_floor))
		fi
		[[ "$reconcile_budget" -le 380 ]] || reconcile_budget=380
		_preflight_run_reconcile_single_pass "$reconcile_budget" || true
	fi

	# Ensure active labels reflect ownership to prevent multi-worker overlap.
	remaining=$((outer_budget - (SECONDS - ownership_start) - reserve))
	if [[ "$remaining" -gt 0 ]]; then
		run_stage_with_timeout "normalize_active_issue_assignments" "$remaining" normalize_active_issue_assignments || return $?
	else
		echo "[pulse-wrapper] Assignment normalization deferred: ownership budget exhausted" >>"$LOGFILE"
		# Keep unfinished ownership work eligible for the next resumable pass.
		return 124
	fi

	return 0
}

#######################################
# GH#34000: finalisation reserve for the preflight prefetch stage. Prefetch
# must leave the deterministic pipeline (orphan reaping, hourly watchdogs,
# merge/dispatch admission) a bounded share of the cycle instead of spending
# the last minutes and ending the cycle. AIDEVOPS_PULSE_PIPELINE_RESERVE_S=0
# restores the legacy shared finalisation reserve.
# Stdout: finalisation reserve plus deterministic-pipeline reserve (seconds).
#######################################
_preflight_prefetch_reserved_finalise_seconds() {
	local finalise_seconds="${AIDEVOPS_PULSE_CYCLE_FINALISE_RESERVE_S:-90}"
	local pipeline_seconds="${AIDEVOPS_PULSE_PIPELINE_RESERVE_S:-180}"
	[[ "$finalise_seconds" =~ ^[0-9]+$ ]] || finalise_seconds=90
	[[ "$pipeline_seconds" =~ ^[0-9]+$ ]] || pipeline_seconds=180
	printf '%s\n' "$((finalise_seconds + pipeline_seconds))"
	return 0
}

#######################################
# GH#37854: starvation bound for the prefetch snapshot. Early dispatch runs
# first and can consume nearly the whole cycle, leaving prefetch clamped to a
# window it cannot finish (or deferred outright), so STATE_FILE froze for days.
# When the snapshot is missing or older than the bound, the caller promotes
# prefetch ahead of early dispatch so it receives the full stage budget.
# AIDEVOPS_PULSE_PREFETCH_STARVATION_S=0 disables promotion (legacy order).
# Returns: 0 when the snapshot is starved, 1 otherwise (or undeterminable).
#######################################
_preflight_prefetch_starved() {
	local bound="${AIDEVOPS_PULSE_PREFETCH_STARVATION_S:-7200}"
	[[ "$bound" =~ ^[0-9]+$ ]] || bound=7200
	[[ "$bound" -gt 0 ]] || return 1
	local state_file="${STATE_FILE:-}"
	[[ -n "$state_file" ]] || return 1
	[[ -s "$state_file" ]] || return 0
	declare -F _file_mtime_epoch >/dev/null 2>&1 || return 1
	local mtime=""
	mtime=$(_file_mtime_epoch "$state_file" 2>/dev/null) || return 1
	[[ "$mtime" =~ ^[0-9]+$ ]] || return 1
	local now
	now=$(date +%s)
	[[ $((now - mtime)) -gt "$bound" ]] && return 0
	return 1
}

#######################################
# GH#37986: starvation bound for label maintenance. The stage runs after early
# dispatch and only when the cycle still holds the post-label refill reserve,
# so a busy runner deferred it on every cycle (66 hours measured). It is the
# only path that removes needs-simplification and needs-consolidation holds:
# held issues are filtered out before dispatch can re-measure them. When any
# substage has not started within the bound, the caller runs one bounded slice
# before early dispatch. The stage runs its stalest substage first, so every
# slice that passes the REST gate moves the stalest attempt forward.
#   AIDEVOPS_PULSE_LABEL_MAINTENANCE_STARVATION_S   bound in seconds (default
#     7200; 0 disables promotion and keeps the legacy order).
#   AIDEVOPS_PULSE_LABEL_MAINTENANCE_STARVED_SLICE_S   promoted slice timeout
#     (default 180, minimum 60; read by the caller).
# Reads the attempt epochs _preflight_label_maintenance_order reads, with the
# same fallback to the completion epochs.
# Arguments: $1 - bound multiplier (default 1). The caller passes 2 on a cycle
#   that already promoted prefetch. A substage with no recorded attempt has no
#   measurable age: at multiplier 1 it is starved, and above 1 the multiplied
#   bound applies to the oldest recorded attempt. With no attempt recorded at
#   all, a multiplier above 1 waits for a cycle that did not promote prefetch.
# Stdout (when starved): seconds since the stalest substage last started, or
#   "never" when a substage has no recorded attempt.
# Returns: 0 when starved, 1 otherwise (or when the clock cannot be read).
#######################################
_preflight_label_maintenance_starved() {
	local factor="${1:-1}"
	local bound="${AIDEVOPS_PULSE_LABEL_MAINTENANCE_STARVATION_S:-7200}"
	[[ "$bound" =~ ^[0-9]{1,9}$ ]] || bound=7200
	[[ "$((10#$bound))" -gt 0 ]] || return 1
	[[ "$factor" =~ ^[1-9]$ ]] || factor=1
	bound=$((10#$bound * factor))
	local state_file="${AIDEVOPS_LABEL_MAINTENANCE_STATE_FILE:-${PULSE_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/pulse}/label-maintenance-epochs}.attempts"
	local key=""
	local epoch=""
	local extra=""
	local now="" stalest=0 missing=0 consolidation=0 backfill=0 simplification=0
	[[ -f "$state_file" ]] || state_file="${state_file%.attempts}"
	if [[ -r "$state_file" && -f "$state_file" ]]; then
		while read -r key epoch extra; do
			[[ -z "$extra" && "$epoch" =~ ^[0-9]{1,12}$ ]] || continue
			case "$key" in
				consolidation) consolidation="$((10#$epoch))" ;;
				backfill) backfill="$((10#$epoch))" ;;
				simplification) simplification="$((10#$epoch))" ;;
			esac
		done <"$state_file"
	fi
	now=$(date +%s 2>/dev/null) || return 1
	[[ "$now" =~ ^[0-9]+$ ]] || return 1
	# stalest: the oldest recorded attempt; missing: a substage has none.
	for epoch in "$consolidation" "$backfill" "$simplification"; do
		if [[ "$epoch" -eq 0 ]]; then
			missing=1
		elif [[ "$stalest" -eq 0 || "$epoch" -lt "$stalest" ]]; then
			stalest="$epoch"
		fi
	done
	if [[ "$missing" -eq 1 && "$factor" -eq 1 ]]; then
		printf 'never\n'
		return 0
	fi
	[[ "$stalest" -gt 0 && $((now - stalest)) -gt "$bound" ]] || return 1
	if [[ "$missing" -eq 1 ]]; then
		printf 'never\n'
	else
		printf '%s\n' "$((now - stalest))"
	fi
	return 0
}

#######################################
# Prefetch GitHub state + restore persisted PULSE_SCOPE_REPOS.
#
# Returns:
#   0   - prefetch succeeded (or succeeded with warnings)
#   124 - prefetch timed out or was deferred by the cycle budget; the caller
#         continues the deterministic pipeline on cached state (GH#34000)
#   1   - prefetch failed; caller should abort this cycle to avoid stale
#         dispatch decisions
#######################################
_preflight_prefetch_and_scope() {
	# GH#18979 (t2097): clear any stale flag from a previous cycle before
	# prefetch runs. Only the current cycle's prefetch should set the flag —
	# leftover files from a previous cycle would cause false aborts.
	rm -f "$PULSE_RATE_LIMIT_FLAG" 2>/dev/null || true

	local prefetch_rc=0
	run_stage_with_timeout "prefetch_state" "$PRE_RUN_STAGE_TIMEOUT" prefetch_state || prefetch_rc=$?
	if [[ "$prefetch_rc" -eq 124 ]]; then
		echo "[pulse-wrapper] prefetch_state timed out or was deferred by the cycle budget — continuing with cached state (GH#34000)" >>"$LOGFILE"
		return 124
	fi
	if [[ "$prefetch_rc" -ne 0 ]]; then
		echo "[pulse-wrapper] prefetch_state did not complete successfully — aborting this cycle to avoid stale dispatch decisions" >>"$LOGFILE"
		_PULSE_HEALTH_PREFETCH_ERRORS=$((_PULSE_HEALTH_PREFETCH_ERRORS + 1))
		echo "IDLE:$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$PIDFILE"
		return 1
	fi

	# GH#18979 (t2097): if any prefetch site detected GraphQL rate-limit
	# exhaustion, abort the cycle cleanly. Empty prefetch data is
	# indistinguishable from a genuinely quiet backlog; proceeding would run
	# the deterministic pipeline on stale state while the instance lock is
	# held for the full cycle duration. Existing return-1 path releases the
	# lock and increments the health counter.
	if [[ -f "$PULSE_RATE_LIMIT_FLAG" ]]; then
		local _rl_affected_sites
		_rl_affected_sites=$(wc -l <"$PULSE_RATE_LIMIT_FLAG" 2>/dev/null | tr -d ' ')
		[[ "$_rl_affected_sites" =~ ^[0-9]+$ ]] || _rl_affected_sites="?"
		echo "[pulse-wrapper] Prefetch aborted: GraphQL RATE_LIMIT_EXHAUSTED (${_rl_affected_sites} site(s) affected) — skipping cycle to avoid stale dispatch decisions" >>"$LOGFILE"
		_PULSE_HEALTH_PREFETCH_ERRORS=$((_PULSE_HEALTH_PREFETCH_ERRORS + 1))
		echo "IDLE:$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$PIDFILE"
		return 1
	fi

	if [[ -f "$SCOPE_FILE" ]]; then
		local persisted_scope
		persisted_scope=$(cat "$SCOPE_FILE" 2>/dev/null || echo "")
		if [[ -n "$persisted_scope" ]]; then
			export PULSE_SCOPE_REPOS="$persisted_scope"
			echo "[pulse-wrapper] Restored PULSE_SCOPE_REPOS from ${SCOPE_FILE}" >>"$LOGFILE"
		fi
	fi
	return 0
}
