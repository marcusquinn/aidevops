#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-routines.sh — Recurring routine scheduler (repeat:/run:/agent: TODO entries).
#
# Extracted from pulse-wrapper.sh in Phase 1 of the phased decomposition
# (parent: GH#18356, plan: todo/plans/pulse-wrapper-decomposition.md §6).
#
# This module is sourced by pulse-wrapper.sh. It MUST NOT be executed
# directly — it relies on the orchestrator having sourced:
#   shared-constants.sh
#   worker-lifecycle-common.sh
# and having defined all PULSE_* / FAST_FAIL_* / etc. configuration
# constants in the bootstrap section.
#
# Functions in this module (in source order):
#   - _routine_last_run_epoch
#   - _routine_update_state
#   - _routine_launch_detached (systemd-run --scope escape from pulse cgroup)
#   - _routine_execute
#   - _routine_extract_section
#   - _routine_parse_line
#   - _routine_schedule_is_due
#   - evaluate_routines
#   - evaluate_routines_locked (routines.lockdir serialization, GH#35349)
#
# Keep behavioral changes in this module covered by the focused selector and
# lifecycle regression suites.

# Include guard — prevent double-sourcing. pulse-wrapper.sh sources every
# module unconditionally on start, and characterization tests re-source to
# verify idempotency.
[[ -n "${_PULSE_ROUTINES_LOADED:-}" ]] && return 0
if ! declare -F _file_mtime_epoch >/dev/null 2>&1; then
	# Detached runners source this module without the orchestrator's helpers.
	# shellcheck source=./portable-stat.sh
	source "${BASH_SOURCE[0]%/*}/portable-stat.sh" || return 1
fi
if ! declare -F _gh_secondary_cooldown_expires_at >/dev/null 2>&1; then
	# Detached runners also need the shared cooldown reset so deferred routines
	# honour GitHub's reset instead of the fixed fallback. Non-fatal: the
	# deferral path already falls back when the reset is unavailable.
	# shellcheck source=./shared-gh-secondary-cooldown.sh
	source "${BASH_SOURCE[0]%/*}/shared-gh-secondary-cooldown.sh" || true
fi
# Shared transient-scope launcher (GH#35760). Non-fatal: without it, routines
# keep the session-detach launcher.
# shellcheck source=./systemd-scope-launch.sh
source "${BASH_SOURCE[0]%/*}/systemd-scope-launch.sh" || true
# Shared headless signing preparation (GH#36491). Non-fatal: without it,
# script routines keep the inherited signing configuration.
# shellcheck source=./headless-signing-lib.sh
source "${BASH_SOURCE[0]%/*}/headless-signing-lib.sh" || true
# Shared host-health gate for independently invoked routine evaluation.
# shellcheck source=./pulse-dispatch-preflight-lib.sh
source "${BASH_SOURCE[0]%/*}/pulse-dispatch-preflight-lib.sh" || return 1
_PULSE_ROUTINES_LOADED=1
_ROUTINE_STATUS_SUCCESS="success"
_ROUTINE_STATUS_FAILURE="failure"
_ROUTINE_STATUS_DEFERRED="deferred"
_ROUTINE_STATUS_RUNNING="running"
_ROUTINE_TEMPFAIL_EXIT=75
# Canonical Pulse routine state path shared by pulse-wrapper-defaults.sh and
# pulse-routine-run-now.sh (GH#42883). Explicit caller overrides are preserved.
ROUTINE_STATE_FILE="${ROUTINE_STATE_FILE:-${HOME}/.aidevops/.agent-workspace/routine-state.json}"
_ROUTINE_LEGACY_STATE_MIGRATED=0

_routine_migrate_legacy_state_if_needed() {
	[[ "${_ROUTINE_LEGACY_STATE_MIGRATED:-0}" == "0" ]] || return 0
	_ROUTINE_LEGACY_STATE_MIGRATED=1
	local default_state="${HOME}/.aidevops/.agent-workspace/routine-state.json"
	local legacy_file="${HOME}/.aidevops/.agent-workspace/state/routine-state.json"
	[[ "${ROUTINE_STATE_FILE:-}" == "$default_state" ]] || return 0
	[[ -f "$legacy_file" && ! -L "$legacy_file" && ! -L "$ROUTINE_STATE_FILE" ]] || return 0
	command -v jq >/dev/null 2>&1 || return 0

	mkdir -p "$(dirname "$ROUTINE_STATE_FILE")" 2>/dev/null || return 0
	local write_lock="${ROUTINE_STATE_FILE}.write.lock"
	local lock_held=0 attempts=0 lock_mtime=0 lock_now=0
	while [[ "$attempts" -lt 50 ]]; do
		if mkdir "$write_lock" 2>/dev/null; then
			lock_held=1
			break
		fi
		lock_mtime=$(_file_mtime_epoch "$write_lock") || lock_mtime=0
		lock_now=$(date +%s)
		if [[ "$lock_mtime" =~ ^[0-9]+$ && "$lock_mtime" -gt 0 && $((lock_now - lock_mtime)) -gt 30 ]]; then
			rmdir "$write_lock" 2>/dev/null || true
		fi
		attempts=$((attempts + 1))
		sleep 0.1
	done
	if [[ "$lock_held" -eq 0 ]]; then
		_ROUTINE_LEGACY_STATE_MIGRATED=0
		return 0
	fi
	if [[ -f "$legacy_file" && ! -L "$legacy_file" ]]; then
		local canonical="{}" legacy="{}" tmp_file="" json_obj="object"
		if [[ -f "$ROUTINE_STATE_FILE" ]]; then
			canonical=$(cat "$ROUTINE_STATE_FILE" 2>/dev/null) || canonical="{}"
			jq -e --arg obj "$json_obj" 'type == $obj' <<<"$canonical" >/dev/null 2>&1 || canonical="{}"
		fi
		legacy=$(cat "$legacy_file" 2>/dev/null) || legacy="{}"
		if jq -e --arg obj "$json_obj" 'type == $obj' <<<"$legacy" >/dev/null 2>&1; then
			tmp_file=$(mktemp "$(dirname "$ROUTINE_STATE_FILE")/.routine-state.XXXXXX" 2>/dev/null) || tmp_file=""
			if [[ -n "$tmp_file" ]] && jq -n --arg obj "$json_obj" --argjson canon "$canonical" --argjson leg "$legacy" '
				reduce ($leg | keys_unsorted[]) as $k (
					$canon;
					if (($leg[$k] | type) != $obj) then .
					elif (has($k) | not) or ((.[$k] | type) != $obj) then .[$k] = $leg[$k]
					elif (($leg[$k].last_run // "") > (.[$k].last_run // "")) then
						.[$k] = (.[$k] + {last_run: $leg[$k].last_run} + (if ($leg[$k].last_attempt // "") > (.[$k].last_attempt // "") then {last_attempt: $leg[$k].last_attempt, last_status: ($leg[$k].last_status // .[$k].last_status)} else {} end))
					else . end
				)
			' >"$tmp_file" 2>/dev/null && mv "$tmp_file" "$ROUTINE_STATE_FILE"; then
				mv "$legacy_file" "${legacy_file}.migrated" 2>/dev/null || true
			else
				rm -f "$tmp_file" 2>/dev/null || true
			fi
		fi
	fi
	rmdir "$write_lock" 2>/dev/null || true
	return 0
}

_routine_now_epoch() {
	local configured="${AIDEVOPS_ROUTINE_NOW_EPOCH:-}"
	if [[ "$configured" =~ ^[0-9]+$ ]]; then
		printf '%s' "$configured"
		return 0
	fi
	date +%s
	return 0
}

_routine_epoch_to_iso() {
	local epoch="$1"
	date -u -d "@${epoch}" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null ||
		date -u -r "$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null
	return $?
}

_routine_deferred_until() {
	local routine_id="$1"
	local reset_epoch=""
	local now_epoch=0
	local jitter_max="${AIDEVOPS_ROUTINE_COOLDOWN_JITTER_MAX_SECONDS:-60}"
	local fallback_seconds="${AIDEVOPS_ROUTINE_FAILURE_RETRY_SECONDS:-900}"
	local checksum=""
	local jitter=0
	now_epoch=$(_routine_now_epoch)
	reset_epoch="$(_gh_secondary_cooldown_expires_at 2>/dev/null || true)"
	[[ "$fallback_seconds" =~ ^[0-9]+$ ]] || fallback_seconds=900
	if ! [[ "$reset_epoch" =~ ^[0-9]+$ && "$reset_epoch" -gt "$now_epoch" ]]; then
		reset_epoch=$((now_epoch + fallback_seconds))
	fi
	[[ "$jitter_max" =~ ^[0-9]+$ ]] || jitter_max=60
	if [[ "$jitter_max" -gt 0 ]]; then
		checksum=$(printf '%s' "${routine_id}:${reset_epoch}" | cksum)
		checksum="${checksum%% *}"
		[[ "$checksum" =~ ^[0-9]+$ ]] || checksum=0
		jitter=$((checksum % (jitter_max + 1)))
	fi
	printf '%s' $((reset_epoch + jitter))
	return 0
}

#######################################
# Read last-run epoch for a routine ID from state file
# Arguments: $1 - routine ID (e.g., r001)
# Output: epoch (0 if never run)
#######################################
_routine_last_run_epoch() {
	local routine_id="$1"
	local epoch="" platform_epoch=""
	if [[ -f "$ROUTINE_STATE_FILE" ]]; then
		epoch=$(jq -r --arg id "$routine_id" '.[$id].last_run // ""' "$ROUTINE_STATE_FILE" 2>/dev/null) || epoch=""
	fi
	# Platform wrappers log to per-routine tracking state, not Pulse's state.
	# Read both successful boundaries without introducing competing writers.
	local tracking_file="${HOME}/.aidevops/.agent-workspace/cron/${routine_id}/routine-state.json"
	if [[ -f "$tracking_file" ]]; then
		platform_epoch=$(jq -r '.last_success // (if .last_status == "success" then .last_run else "" end) // ""' "$tracking_file" 2>/dev/null) || platform_epoch=""
		[[ "$platform_epoch" > "$epoch" ]] && epoch="$platform_epoch"
	fi
	if [[ -z "$epoch" ]]; then
		printf '0'
		return 0
	fi
	# Convert ISO to epoch
	local epoch_num
	epoch_num=$(date -d "$epoch" +%s 2>/dev/null) || epoch_num=$(TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "$epoch" +%s 2>/dev/null) || epoch_num=0
	printf '%s' "$epoch_num"
	return 0
}

#######################################
# Detect a launchd job that cannot start, from `launchctl list <label>` output.
# Only "cannot start" signals count: missing program, missing script path in a
# -c/-lc command, or last exit 126/127 (raw 32256/32512). Ordinary non-zero
# exits and a missing LastExitStatus (never run) still count as owned.
# systemd timers and cron entries are not checked: their units/entries are
# generated by setup against the canonical helper, so a dead legacy label
# is a launchd-specific failure mode.
# Arguments: $1 - launchctl list output
# Output: reason on stdout (empty when the job can start)
#######################################
_routine_launchd_cannot_start() {
	local info="$1"
	local program="" expect_cmd=0 first_arg=1 cmd_path=""
	local status=""
	if [[ "$info" =~ \"LastExitStatus\"[[:space:]]*=[[:space:]]*([0-9]+) ]]; then
		status="${BASH_REMATCH[1]}"
		if [[ "$status" == "32256" || "$status" == "32512" || "$status" == "126" || "$status" == "127" ]]; then
			printf 'exit %s' $((status > 255 ? status / 256 : status))
			return 0
		fi
	fi
	if [[ "$info" =~ \"Program\"[[:space:]]*=[[:space:]]*\"([^\"]+)\" ]]; then
		program="${BASH_REMATCH[1]}"
		if [[ ! -e "$program" ]]; then
			printf 'program %s missing' "$program"
			return 0
		fi
	fi
	local rest="" arg=""
	if [[ "$info" =~ \"ProgramArguments\"[[:space:]]*=[[:space:]]*\(([^\)]*)\) ]]; then
		rest="${BASH_REMATCH[1]}"
	fi
	while [[ "$rest" =~ \"([^\"]*)\" ]]; do
		arg="${BASH_REMATCH[1]}"
		rest="${rest#*\""$arg"\"}"
		if [[ "$expect_cmd" -eq 1 ]]; then
			# Only the command's first word (after one optional `exec`) is a
			# script path; assignments, builtins and substitutions stay owned.
			cmd_path="${arg#"${arg%%[![:space:]]*}"}"
			if [[ "$cmd_path" == exec[[:space:]]* ]]; then
				cmd_path="${cmd_path#exec}"
				cmd_path="${cmd_path#"${cmd_path%%[![:space:]]*}"}"
			fi
			cmd_path="${cmd_path%%[[:space:]]*}"
			cmd_path="${cmd_path#[\"\']}"
			cmd_path="${cmd_path%[\"\']}"
			if [[ "$cmd_path" == /* && ! -e "$cmd_path" ]]; then
				printf 'script %s missing' "$cmd_path"
				return 0
			fi
			expect_cmd=0
		elif [[ "$first_arg" -eq 1 && "$arg" == /* && -z "$program" && ! -e "$arg" ]]; then
			printf 'program %s missing' "$arg"
			return 0
		elif [[ "$arg" == "-c" || "$arg" == "-lc" ]]; then
			expect_cmd=1
		fi
		first_arg=0
	done
	return 0
}

# Only the canonical core ID/target pair can inherit platform ownership. A
# custom routine reusing a core ID must not disappear from the evaluator.
_routine_platform_owned() {
	local routine_id="$1"
	local run_command="$2"
	local target="${run_command%% *}"
	local name="" label=""
	# Accept only top-level framework scripts/binaries, not nested custom paths.
	local relative_target="${target#"${HOME}/.aidevops/agents/"}"
	case "$relative_target" in
	scripts/* | bin/*)
		[[ "${relative_target#*/}" != */* ]] || return 1
		;;
	*) return 1 ;;
	esac
	case "${routine_id}:${target##*/}" in
	r902:aidevops-auto-update)
		name=auto-update
		label=com.aidevops.aidevops-auto-update
		;;
	r903:process-guard-helper.sh) name=process-guard ;;
	r904:worker-watchdog.sh) name=worker-watchdog ;;
	r905:memory-pressure-monitor.sh) name=memory-pressure-monitor ;;
	r906:aidevops-repo-sync)
		name=repo-sync
		label=com.aidevops.aidevops-repo-sync
		;;
	r907:contribution-watch-helper.sh) name=contribution-watch ;;
	r908:profile-readme-helper.sh) name=profile-readme-update ;;
	r909:screen-time-helper.sh) name=screen-time-snapshot ;;
	r910:aidevops-skills-sync) name=skills-sync ;;
	r911:oauth-pool-helper.sh) name="token-refresh" ;;
	r913:opencode-db-maintenance-helper.sh) name=opencode-db-maintenance ;;
	r914:repo-aidevops-health-helper.sh) name=repo-aidevops-health ;;
	r915:pulse-check-helper.sh) name=pulse-check ;;
	r919:mirror-sync-helper.sh) name=mirror-sync ;;
	r920:memory-audit-pulse.sh) name=memory-audit ;;
	r922:storage-cleanup-helper.sh) name=storage-hygiene ;;
	*) return 1 ;;
	esac
	label="${label:-sh.aidevops.${name}}"
	if command -v launchctl >/dev/null 2>&1; then
		local candidate="" launchd_info="" reason=""
		local candidates="$label"
		[[ "$label" == "sh.aidevops.${name}" ]] || candidates="${label} sh.aidevops.${name}"
		for candidate in $candidates; do
			launchd_info=$(launchctl list "$candidate" 2>/dev/null) || continue
			reason=$(_routine_launchd_cannot_start "$launchd_info")
			if [[ -z "$reason" ]]; then
				return 0
			fi
			# A dead job must not suppress the Pulse fallback (GH#34888).
			echo "[pulse-wrapper] routine ${routine_id}: platform job ${candidate} cannot start (${reason}); using Pulse fallback" >>"${LOGFILE:-/dev/null}"
		done
	fi
	if command -v systemctl >/dev/null 2>&1; then
		if systemctl --user is-enabled "aidevops-${name}.timer" >/dev/null 2>&1 ||
			systemctl --user is-active "aidevops-${name}.timer" >/dev/null 2>&1; then
			return 0
		fi
	fi
	if command -v crontab >/dev/null 2>&1 &&
		crontab -l 2>/dev/null | grep -v '^[[:space:]]*#' | grep -F 'aidevops' | grep -F "${target##*/}" >/dev/null; then
		return 0
	fi
	return 1
}

#######################################
# Update routine state after execution
# Arguments:
#   $1 - routine ID
#   $2 - status (success|failure)
#   $3 - deferred-until epoch (optional)
#   $4 - outcome (delivered|noop|unknown; optional, success runs only)
#   $5 - outcome reason (optional)
# delivered resets consecutive_noops and the one-alert-per-streak flag; noop
# extends the streak; unknown records the outcome but leaves the streak alone.
#######################################
_routine_update_state() {
	local routine_id="$1"
	local status="$2"
	local deferred_until="${3:-0}"
	local outcome="${4:-}"
	local outcome_reason="${5:-}"
	local now_epoch=0
	local now_iso
	now_epoch=$(_routine_now_epoch)
	now_iso=$(_routine_epoch_to_iso "$now_epoch") || now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	[[ "$deferred_until" =~ ^[0-9]+$ ]] || deferred_until=0

	mkdir -p "$(dirname "$ROUTINE_STATE_FILE")" 2>/dev/null || true

	# Serialize the entire read-modify-rename, including reads by detached runners.
	local write_lock="${ROUTINE_STATE_FILE}.write.lock"
	local lock_held=0 attempts=0 lock_mtime=0 lock_now=0
	while [[ "$attempts" -lt 50 ]]; do
		if mkdir "$write_lock" 2>/dev/null; then
			lock_held=1
			break
		fi
		lock_mtime=$(_file_mtime_epoch "$write_lock") || lock_mtime=0
		lock_now=$(date +%s)
		if [[ "$lock_mtime" =~ ^[0-9]+$ ]] && [[ "$lock_mtime" -gt 0 ]] && [[ $((lock_now - lock_mtime)) -gt 30 ]]; then
			rmdir "$write_lock" 2>/dev/null || true
		fi
		attempts=$((attempts + 1))
		sleep 0.1
	done
	if [[ "$lock_held" -eq 0 ]]; then
		echo "[pulse-wrapper] _routine_update_state: lock timeout for ${routine_id}" >>"${LOGFILE:-/dev/null}"
	fi

	local existing="{}"
	if [[ -f "$ROUTINE_STATE_FILE" ]]; then
		existing=$(cat "$ROUTINE_STATE_FILE" 2>/dev/null) || existing="{}"
		echo "$existing" | jq empty 2>/dev/null || existing="{}"
	fi

	local tmp_file
	tmp_file=$(mktemp "$(dirname "$ROUTINE_STATE_FILE")/.routine-state.XXXXXX")
	if echo "$existing" | jq --arg id "$routine_id" --arg ts "$now_iso" --arg st "$status" \
		--arg success "$_ROUTINE_STATUS_SUCCESS" --arg deferred "$_ROUTINE_STATUS_DEFERRED" \
		--arg outcome "$outcome" --arg reason "$outcome_reason" \
		--argjson deferred_until "$deferred_until" '
		.[$id] = ((.[$id] // {}) + {"last_attempt": $ts, "last_status": $st})
		| if $st == $success and $outcome != "" then
			.[$id].last_outcome = $outcome
			| .[$id].last_outcome_reason = $reason
			| if $outcome == "delivered" then
				.[$id].consecutive_noops = 0 | del(.[$id].noop_alerted)
			  elif $outcome == "noop" then
				.[$id].consecutive_noops = ((.[$id].consecutive_noops // 0) + 1)
			  else . end
		  else . end
		| if $st == $success then .[$id].last_run = $ts else . end
		| if $st == "failure" then .[$id].consecutive_failures = ((.[$id].consecutive_failures // 0) + 1)
		  elif $st == $success then del(.[$id].consecutive_failures)
		  else . end
		| if $st == $deferred then
			.[$id].deferred_until = ([.[$id].deferred_until // 0, $deferred_until] | max)
		  else del(.[$id].deferred_until)
		  end
	' >"$tmp_file" 2>/dev/null; then
		mv "$tmp_file" "$ROUTINE_STATE_FILE"
	else
		rm -f "$tmp_file"
		echo "[pulse-wrapper] _routine_update_state: failed to write state for ${routine_id}" >>"$LOGFILE"
	fi
	if [[ "$lock_held" -eq 1 ]]; then
		rmdir "$write_lock" 2>/dev/null || true
	fi
	return 0
}

#######################################
# Block duplicate active executions and apply an explicit failure retry
# cooldown without moving the successful calendar boundary marker.
#
# Consecutive failures back off exponentially (retry, 2x, 4x ... capped).
# Running routines are detached before Pulse dispatch, so this gate prevents
# the next cycle from launching a second runner while the first is active.
#######################################
_routine_retry_blocked() {
	local routine_id="$1"
	local retry_seconds="${AIDEVOPS_ROUTINE_FAILURE_RETRY_SECONDS:-900}"
	local retry_max_seconds="${AIDEVOPS_ROUTINE_FAILURE_RETRY_MAX_SECONDS:-21600}"
	local running_seconds="${AIDEVOPS_ROUTINE_RUNNING_TIMEOUT_SECONDS:-21600}"
	local status=""
	local attempt_iso=""
	local attempt_epoch=0
	local now_epoch=0
	local deferred_until=0
	local failures=0
	[[ "$retry_seconds" =~ ^[0-9]+$ ]] || retry_seconds=900
	[[ "$retry_max_seconds" =~ ^[0-9]+$ ]] || retry_max_seconds=21600
	[[ "$running_seconds" =~ ^[0-9]+$ ]] || running_seconds=21600
	[[ -f "$ROUTINE_STATE_FILE" ]] || return 1
	status=$(jq -r --arg id "$routine_id" '.[$id].last_status // empty' "$ROUTINE_STATE_FILE" 2>/dev/null || true)
	attempt_iso=$(jq -r --arg id "$routine_id" '.[$id].last_attempt // empty' "$ROUTINE_STATE_FILE" 2>/dev/null || true)
	[[ -n "$attempt_iso" ]] || return 1
	attempt_epoch=$(date -d "$attempt_iso" +%s 2>/dev/null) || attempt_epoch=$(TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "$attempt_iso" +%s 2>/dev/null) || return 1
	now_epoch=$(_routine_now_epoch)
	# A live runner always holds its lock while state is running, so a running
	# state without a lock (signal kill, pre-lock upgrade) is a dead runner once
	# past the 60-second launch grace.
	if [[ "$status" == "running" ]] && {
		[[ -d "${ROUTINE_STATE_FILE}.${routine_id}.runner" ]] || [[ $((now_epoch - attempt_epoch)) -ge 60 ]]
	}; then
		# Claim only dead locks older than the launch grace. This also serializes
		# recovery against detached runners and another scheduler's recovery.
		local lock_dir="${ROUTINE_STATE_FILE}.${routine_id}.runner"
		if _routine_claim_runner_lock "$lock_dir"; then
			# A finishing runner may have removed its lock since our state read.
			if ! jq -e --arg id "$routine_id" --arg ts "$attempt_iso" \
				'.[$id].last_status == "running" and .[$id].last_attempt == $ts' "$ROUTINE_STATE_FILE" >/dev/null; then
				rm -f -- "$lock_dir/pid-${BASHPID:-$$}"
				rmdir -- "$lock_dir" 2>/dev/null || true
				return 0
			fi
			_routine_finalize_terminal "$routine_id" "$_ROUTINE_STATUS_FAILURE" "$attempt_epoch" "routine-${routine_id}"
			rm -f -- "$lock_dir/pid-${BASHPID:-$$}"
			rmdir -- "$lock_dir" 2>/dev/null || true
			status="$_ROUTINE_STATUS_FAILURE"
			attempt_epoch="$now_epoch"
		else
			return 0
		fi
	fi
	case "$status" in
	running) [[ $((now_epoch - attempt_epoch)) -lt "$running_seconds" ]] ;;
	failure)
		failures=$(jq -r --arg id "$routine_id" '.[$id].consecutive_failures // 1' "$ROUTINE_STATE_FILE" 2>/dev/null || true)
		[[ "$failures" =~ ^[0-9]+$ && "$failures" -ge 1 ]] || failures=1
		while [[ "$failures" -gt 1 && "$retry_seconds" -lt "$retry_max_seconds" ]]; do
			retry_seconds=$((retry_seconds * 2))
			failures=$((failures - 1))
		done
		[[ "$retry_seconds" -le "$retry_max_seconds" || "$retry_max_seconds" -eq 0 ]] || retry_seconds="$retry_max_seconds"
		[[ $((now_epoch - attempt_epoch)) -lt "$retry_seconds" ]]
		;;
	deferred)
		deferred_until=$(jq -r --arg id "$routine_id" '.[$id].deferred_until // 0' "$ROUTINE_STATE_FILE" 2>/dev/null || true)
		[[ "$deferred_until" =~ ^[0-9]+$ && "$now_epoch" -lt "$deferred_until" ]]
		;;
	*) return 1 ;;
	esac
	return $?
}

_routine_record_lifecycle() {
	local routine_id="$1"
	local status="$2"
	local duration="$3"
	local session_key="${4:-}"
	local -a args=(update "$routine_id" --status "$status" --duration "$duration")
	[[ -z "$session_key" ]] || args+=(--session-key "$session_key")
	if [[ -x "$ROUTINE_LOG_HELPER" ]]; then
		"$ROUTINE_LOG_HELPER" "${args[@]}" 2>/dev/null || true
	fi
	return 0
}

_routine_notify_buzz_handoff() {
	local routine_id="$1" status="$2" duration="$3"
	local watches_dir="${AIDEVOPS_BUZZ_HANDOFF_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/state/buzz-issue-watches}"
	[[ -f "${watches_dir}/watches.json" ]] || return 0
	local helper="${BASH_SOURCE[0]%/*}/team-interface-buzz-handoff.py"
	[[ -f "$helper" ]] || return 0
	local event="routine_failed" exit_code=1
	if [[ "$status" == "$_ROUTINE_STATUS_SUCCESS" ]]; then
		event="routine_completed"
		exit_code=0
	fi
	local receipt_path="${HOME}/.aidevops/logs/routines/${routine_id}.log"
	local -a args=(
		record-routine-milestone
		--routine "$routine_id"
		--event "$event"
		--status "$status"
		--exit-code "$exit_code"
		--duration "$duration"
		--receipt-path "$receipt_path"
	)
	[[ -z "${AIDEVOPS_ROUTINE_HANDOFF_RUN_ID:-}" ]] || args+=(--run-id "$AIDEVOPS_ROUTINE_HANDOFF_RUN_ID")
	[[ -z "${AIDEVOPS_ROUTINE_HANDOFF_REPO:-}" ]] || args+=(--repo "$AIDEVOPS_ROUTINE_HANDOFF_REPO")
	python3 "$helper" "${args[@]}" >/dev/null 2>&1 || true
	return 0
}

_routine_finalize_terminal() {
	local routine_id="$1"
	local status="$2"
	local started_epoch="$3"
	local session_key="${4:-}"
	local deferred_until="${5:-0}"
	local outcome="${6:-}"
	local outcome_reason="${7:-}"
	local noop_threshold="${8:-}"
	local alert_repo="${9:-}"
	local ended_epoch=0
	local duration=0
	ended_epoch=$(date +%s)
	duration=$((ended_epoch - started_epoch))
	[[ "$duration" -ge 0 ]] || duration=0
	_routine_update_state "$routine_id" "$status" "$deferred_until" "$outcome" "$outcome_reason"
	_routine_record_lifecycle "$routine_id" "$status" "$duration" "$session_key"
	if [[ "$status" == "$_ROUTINE_STATUS_SUCCESS" && "$outcome" == "noop" ]]; then
		_routine_noop_alert_check "$routine_id" "$noop_threshold" "$alert_repo"
	fi
	_routine_notify_buzz_handoff "$routine_id" "$status" "$duration"
	return 0
}

#######################################
# Prompt contract asking a routine worker to report its outcome on one line.
#######################################
_routine_outcome_contract() {
	printf '%s' "End your final message with exactly one line: 'ROUTINE_OUTCOME: delivered <ref>' (a PR, issue, file or other artifact you produced) or 'ROUTINE_OUTCOME: noop <short reason>' (nothing needed doing, or nothing was produced)."
	return 0
}

#######################################
# Parse the last ROUTINE_OUTCOME line from worker output.
# Output: "<outcome>|<reason>"; outcome is delivered|noop|unknown.
#######################################
_routine_parse_outcome() {
	local output_file="$1"
	local line="" outcome="unknown" why=""
	if [[ -f "$output_file" ]]; then
		line=$(grep -E '^[[:space:]]*ROUTINE_OUTCOME:[[:space:]]+(delivered|noop)([[:space:]]|$)' "$output_file" 2>/dev/null | tail -n 1 || true)
	fi
	if [[ "$line" =~ ROUTINE_OUTCOME:[[:space:]]+(delivered|noop)([[:space:]]+(.*))?$ ]]; then
		outcome="${BASH_REMATCH[1]}"
		why="${BASH_REMATCH[3]:-}"
		why="${why:0:200}"
	fi
	printf '%s|%s' "$outcome" "$why"
	return 0
}

#######################################
# Alert once per no-op streak. Marks noop_alerted in state so later no-ops of
# the same streak stay quiet; a delivered run clears the mark.
# Args: $1=routine_id $2=threshold (default 6) $3=repo slug (optional)
#######################################
_routine_noop_alert_check() {
	local routine_id="$1"
	local threshold="${2:-}"
	local alert_repo="${3:-}"
	[[ "$threshold" =~ ^[0-9]+$ && "$threshold" -ge 1 ]] || threshold="${AIDEVOPS_ROUTINE_NOOP_ALERT:-6}"
	[[ "$threshold" =~ ^[0-9]+$ && "$threshold" -ge 1 ]] || threshold=6
	[[ -f "$ROUTINE_STATE_FILE" ]] || return 0
	local noops=0 alerted="" last_reason=""
	noops=$(jq -r --arg id "$routine_id" '.[$id].consecutive_noops // 0' "$ROUTINE_STATE_FILE" 2>/dev/null || true)
	alerted=$(jq -r --arg id "$routine_id" '.[$id].noop_alerted // empty' "$ROUTINE_STATE_FILE" 2>/dev/null || true)
	last_reason=$(jq -r --arg id "$routine_id" '.[$id].last_outcome_reason // empty' "$ROUTINE_STATE_FILE" 2>/dev/null || true)
	[[ "$noops" =~ ^[0-9]+$ && "$noops" -ge "$threshold" && -z "$alerted" ]] || return 0

	# Mark first so a failed or missing issue write can never repeat the alert.
	local tmp_file
	tmp_file=$(mktemp "$(dirname "$ROUTINE_STATE_FILE")/.routine-state.XXXXXX") || return 0
	if jq --arg id "$routine_id" '.[$id].noop_alerted = true' "$ROUTINE_STATE_FILE" >"$tmp_file" 2>/dev/null; then
		mv "$tmp_file" "$ROUTINE_STATE_FILE"
	else
		rm -f "$tmp_file"
	fi
	echo "[pulse-wrapper] routine ${routine_id}: ${noops} consecutive no-op runs (threshold ${threshold}); last reason: ${last_reason:-none}" >>"${LOGFILE:-/dev/null}"
	if [[ -n "$alert_repo" ]] && declare -F gh_create_issue >/dev/null 2>&1; then
		local body_file=""
		body_file=$(mktemp "${TMPDIR:-/tmp}/routine-noop-alert.XXXXXX") || return 0
		# shellcheck disable=SC2016 # Backticks are literal Markdown.
		printf 'Routine `%s` has exited successfully %s times in a row without delivering anything (alert threshold %s).\n\nLast no-op reason: %s\n\nVerify: inspect the routine runner log and confirm the prompt and tools still work. A `ROUTINE_OUTCOME: delivered` run resets the streak. Tune the threshold with `noop_alert:N` on the routine line.\n\n### Files Scope\n\n- the routine definition and its prompt or script\n' \
			"$routine_id" "$noops" "$threshold" "${last_reason:-none}" >"$body_file"
		gh_create_issue --repo "$alert_repo" --title "routine ${routine_id}: ${noops} consecutive no-op runs" \
			--body-file "$body_file" >>"${LOGFILE:-/dev/null}" 2>&1 || true
		rm -f "$body_file"
	fi
	return 0
}

#######################################
# Launch a detached routine runner outside the pulse unit cgroup (GH#33993 class).
# setsid/nohup alone stay in aidevops-supervisor-pulse.service's cgroup, so
# KillMode=control-group SIGTERMs long routines when a short event-refill wake ends.
# The backend is chosen BEFORE launching and the runner is launched exactly once:
# a fast routine exits before cgroup membership can be confirmed, so treating
# that as a failed launch would rerun it. A launch that really failed is
# recovered by the dispatched-state and runner-lock retry path.
# Args: $1=routine_id $2=runner_log $3=kind (script|agent) $4..=runner argv
#######################################
_routine_launch_detached() {
	local routine_id="$1"
	local runner_log="$2"
	local kind="$3"
	shift 3
	local runner_pid="" scope_name="" launch_result=""
	local monitor_was_enabled=false

	if declare -F systemd_scope_available >/dev/null 2>&1 && systemd_scope_available; then
		scope_name="aidevops-routine-$(printf '%s' "$routine_id" | tr -c 'A-Za-z0-9_.-' '-')-$$-${RANDOM:-0}"
		launch_result=$(systemd_scope_launch "$scope_name" "aidevops routine ${routine_id}" "$runner_log" "$@")
		echo "[pulse-wrapper] routine ${routine_id}: detached ${kind} runner pid ${launch_result%% *} isolation=${launch_result#* } unit=${scope_name}.scope" >>"$LOGFILE"
		return 0
	fi

	if command -v setsid >/dev/null 2>&1; then
		setsid nohup "$@" </dev/null >>"$runner_log" 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
	elif command -v perl >/dev/null 2>&1; then
		perl -MPOSIX -e 'POSIX::setsid() >= 0 or exit 126; exec @ARGV or exit 127' nohup "$@" \
			</dev/null >>"$runner_log" 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
	else
		# Job control gives the child its own process group even without setsid.
		[[ "$-" != *m* ]] || monitor_was_enabled=true
		set -m
		nohup "$@" </dev/null >>"$runner_log" 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
		[[ "$monitor_was_enabled" == true ]] || set +m
	fi
	runner_pid=$!
	disown "$runner_pid" 2>/dev/null || true
	echo "[pulse-wrapper] routine ${routine_id}: detached ${kind} runner pid ${runner_pid} isolation=session" >>"$LOGFILE"
	return 0
}

_routine_dispatch_agent() {
	local routine_id="$1"
	local module_path="${BASH_SOURCE[0]}"
	local runner_log="${LOGFILE}.routine-${routine_id}.log"
	# Args after $1: description, agent, dir, optional noop_alert threshold.
	mkdir -p "$(dirname "$ROUTINE_STATE_FILE")" || return 1
	export LOGFILE ROUTINE_STATE_FILE ROUTINE_LOG_HELPER HEADLESS_RUNTIME_HELPER
	# shellcheck disable=SC2016 # Expand positional arguments in the child.
	_routine_launch_detached "$routine_id" "$runner_log" "agent" \
		bash -c 'source "$1" && shift && _routine_run_detached_agent "$@"' \
		_ "$module_path" "$@"
	return 0
}

#######################################
# Derive owner/repo from a directory's origin remote; empty when unknown.
#######################################
_routine_repo_slug() {
	local dir="$1"
	local url=""
	url=$(git -C "$dir" remote get-url origin 2>/dev/null || true)
	url="${url%.git}"
	if [[ "$url" =~ github\.com[:/]([^/]+/[^/]+)$ ]]; then
		printf '%s' "${BASH_REMATCH[1]}"
	fi
	return 0
}

# Persist the latest private stream; only failed runs expose a bounded tail.
_routine_save_output() {
	local routine_id="$1"
	local output_file="$2"
	local exit_code="$3"
	local output_dir="${HOME}/.aidevops/logs/routines" output_log=""
	local output_bytes=0 output_lines=0
	[[ "$routine_id" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
	output_log="${output_dir}/${routine_id}.log"
	if [[ -n "$output_file" ]] && (
		umask 077
		mkdir -p -- "$output_dir" && chmod -- 700 "$output_dir" &&
			chmod -- 600 "$output_file" && [[ ! -d "$output_log" ]] &&
			mv -f -- "$output_file" "$output_log"
	); then
		output_bytes=$(wc -c <"$output_log" | tr -d '[:space:]')
		output_lines=$(wc -l <"$output_log" | tr -d '[:space:]')
		if [[ "$exit_code" -ne 0 ]]; then
			tail -n 20 "$output_log" >>"$LOGFILE" 2>/dev/null || true
		fi
		echo "[pulse-wrapper] routine ${routine_id}: output saved path=${output_log} bytes=${output_bytes} lines=${output_lines}" >>"$LOGFILE"
	else
		echo "[pulse-wrapper] routine ${routine_id}: output_saved=false" >>"$LOGFILE"
	fi
	[[ -z "$output_file" ]] || rm -f -- "$output_file"
	return 0
}

_routine_run_detached_agent() {
	local routine_id="$1"
	local description="$2"
	local agent_name="$3"
	local dispatch_dir="$4"
	local noop_threshold="${5:-}"
	local session_key="routine-${routine_id}"
	local output_file="" alert_repo="" outcome="" outcome_reason="" parsed=""
	local started_epoch=0
	local lock_dir="${ROUTINE_STATE_FILE}.${routine_id}.runner"
	local pid_file="$lock_dir/pid-${BASHPID:-$$}"
	local exit_code=0
	local status="$_ROUTINE_STATUS_SUCCESS"
	# Validate again at the detached entrypoint before constructing output paths.
	[[ "$routine_id" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
	_routine_claim_runner_lock "$lock_dir" || return 0
	[[ -n "$agent_name" ]] || agent_name="Build+"
	started_epoch=$(date +%s)
	_routine_runner_arm_traps "$routine_id" "$started_epoch" "$session_key" "$pid_file" "$lock_dir"
	_routine_update_state "$routine_id" "$_ROUTINE_STATUS_RUNNING"
	_routine_record_lifecycle "$routine_id" "$_ROUTINE_STATUS_RUNNING" 0 "$session_key"
	if [[ ! -x "$HEADLESS_RUNTIME_HELPER" ]]; then
		echo "[pulse-wrapper] routine ${routine_id}: headless runtime helper unavailable" >>"$LOGFILE"
		_ROUTINE_RUNNER_FINALIZED=true
		_routine_finalize_terminal "$routine_id" "$_ROUTINE_STATUS_FAILURE" "$started_epoch" "$session_key"
		return 1
	fi
	echo "[pulse-wrapper] routine ${routine_id}: dispatching agent '${agent_name}' for '${description}'" >>"$LOGFILE"
	# Run in the background and wait so a TERM/INT/HUP trap fires immediately.
	output_file=$(mktemp "${ROUTINE_STATE_FILE}.${routine_id}.output.XXXXXX" 2>/dev/null) || output_file=""
	_ROUTINE_RUNNER_OUTPUT_FILE="$output_file"
	"$HEADLESS_RUNTIME_HELPER" run \
		--role worker \
		--session-key "$session_key" \
		--dir "$dispatch_dir" \
		--agent "$agent_name" \
		--title "Routine ${routine_id}: ${description}" \
		--prompt "Execute routine ${routine_id}: ${description}. $(_routine_outcome_contract)" >"${output_file:-/dev/null}" 2>&1 &
	_ROUTINE_RUNNER_CHILD_PID=$!
	wait "$_ROUTINE_RUNNER_CHILD_PID" || exit_code=$?
	_ROUTINE_RUNNER_CHILD_PID=""
	if [[ "$exit_code" -ne 0 ]]; then
		status="$_ROUTINE_STATUS_FAILURE"
		echo "[pulse-wrapper] routine ${routine_id}: agent exited with code ${exit_code}" >>"$LOGFILE"
	else
		parsed=$(_routine_parse_outcome "$output_file")
		outcome="${parsed%%|*}"
		outcome_reason="${parsed#*|}"
		echo "[pulse-wrapper] routine ${routine_id}: agent completed successfully (outcome=${outcome})" >>"$LOGFILE"
		alert_repo=$(_routine_repo_slug "$dispatch_dir")
	fi
	# Parse the outcome above before moving the private capture into place.
	_routine_save_output "$routine_id" "$output_file" "$exit_code"
	_ROUTINE_RUNNER_OUTPUT_FILE=""
	_ROUTINE_RUNNER_FINALIZED=true
	_routine_finalize_terminal "$routine_id" "$status" "$started_epoch" "$session_key" 0 "$outcome" "$outcome_reason" "$noop_threshold" "$alert_repo"
	rm -f -- "$pid_file"
	rmdir -- "$lock_dir" 2>/dev/null || true
	trap - EXIT TERM INT HUP
	return 0
}

#######################################
# Detached-runner trap support. Each runner is its own process, so module
# globals carry the state the EXIT trap needs after the function frame is gone.
# An unfinalized exit (signal, unexpected error) records a terminal failure
# with the real end time, then releases the PID marker and lock.
#######################################
_ROUTINE_RUNNER_ID=""
_ROUTINE_RUNNER_STARTED=0
_ROUTINE_RUNNER_SESSION=""
_ROUTINE_RUNNER_PID_FILE=""
_ROUTINE_RUNNER_LOCK_DIR=""
_ROUTINE_RUNNER_FINALIZED=false
_ROUTINE_RUNNER_CHILD_PID=""
_ROUTINE_RUNNER_OUTPUT_FILE=""

_routine_runner_arm_traps() {
	local routine_id="$1"
	local started_epoch="$2"
	local session_key="$3"
	local pid_file="$4"
	local lock_dir="$5"
	_ROUTINE_RUNNER_ID="$routine_id"
	_ROUTINE_RUNNER_STARTED="$started_epoch"
	_ROUTINE_RUNNER_SESSION="$session_key"
	_ROUTINE_RUNNER_PID_FILE="$pid_file"
	_ROUTINE_RUNNER_LOCK_DIR="$lock_dir"
	_ROUTINE_RUNNER_FINALIZED=false
	_ROUTINE_RUNNER_CHILD_PID=""
	_ROUTINE_RUNNER_OUTPUT_FILE=""
	trap '_routine_runner_on_exit' EXIT
	trap '_routine_runner_on_signal 143' TERM
	trap '_routine_runner_on_signal 130' INT
	trap '_routine_runner_on_signal 129' HUP
	return 0
}

_routine_runner_on_signal() {
	local code="$1"
	if [[ -n "$_ROUTINE_RUNNER_CHILD_PID" ]]; then
		kill "$_ROUTINE_RUNNER_CHILD_PID" 2>/dev/null || true
	fi
	exit "$code"
}

_routine_runner_on_exit() {
	# Interrupted streams are discarded, never copied into the shared hot log.
	[[ -z "$_ROUTINE_RUNNER_OUTPUT_FILE" ]] || rm -f -- "$_ROUTINE_RUNNER_OUTPUT_FILE"
	_ROUTINE_RUNNER_OUTPUT_FILE=""
	if [[ "$_ROUTINE_RUNNER_FINALIZED" != true && -n "$_ROUTINE_RUNNER_ID" ]]; then
		_ROUTINE_RUNNER_FINALIZED=true
		_routine_finalize_terminal "$_ROUTINE_RUNNER_ID" "$_ROUTINE_STATUS_FAILURE" "$_ROUTINE_RUNNER_STARTED" "$_ROUTINE_RUNNER_SESSION"
	fi
	rm -f -- "$_ROUTINE_RUNNER_PID_FILE"
	rmdir -- "$_ROUTINE_RUNNER_LOCK_DIR" 2>/dev/null || true
	return 0
}

#######################################
# Publish an already-populated lock atomically. POSIX rename refuses to
# replace a nonempty directory, closing the mkdir-to-owner-marker race.
#######################################
_routine_acquire_runner_lock() {
	local lock_dir="$1"
	local owner_pid="${BASHPID:-$$}"
	local candidate=""
	candidate=$(mktemp -d "${lock_dir}.XXXXXX") || return 1
	if printf '%s\n' "$owner_pid" >"$candidate/pid-$owner_pid"; then
		if command -v perl >/dev/null 2>&1; then
			if perl -e 'exit(rename($ARGV[0], $ARGV[1]) ? 0 : 1)' "$candidate" "$lock_dir"; then
				return 0
			fi
		elif mv -T -- "$candidate" "$lock_dir" 2>/dev/null; then
			# GNU mv provides the same no-directory-nesting rename semantics.
			return 0
		fi
	fi
	rm -f -- "$candidate/pid-$owner_pid"
	rmdir -- "$candidate" 2>/dev/null || true
	return 1
}

#######################################
# Claim a runner lock, reclaiming dead owners only after the launch grace.
#######################################
_routine_claim_runner_lock() {
	local lock_dir="$1"
	local owner_pid=""
	local owner_file=""
	local lock_epoch=0
	local now_epoch=0

	if [[ -e "$lock_dir" ]] || ! _routine_acquire_runner_lock "$lock_dir"; then
		for owner_file in "$lock_dir"/pid-*; do
			[[ -f "$owner_file" ]] || continue
			owner_pid="${owner_file##*/pid-}"
			if [[ ! "$owner_pid" =~ ^[1-9][0-9]*$ ]] || kill -0 "$owner_pid" 2>/dev/null; then
				return 1
			fi
		done
		lock_epoch=$(_file_mtime_epoch "$lock_dir") || lock_epoch=0
		now_epoch=$(date +%s)
		# Fail closed when age cannot be determined; allow the mkdir-to-PID gap.
		if [[ ! "$lock_epoch" =~ ^[0-9]+$ || "$lock_epoch" -eq 0 || $((now_epoch - lock_epoch)) -lt 60 ]]; then
			return 1
		fi
		# PID-specific names prevent a losing reclaimer from unlinking a new
		# owner's marker. rmdir refuses any populated replacement lock.
		[[ -z "$owner_pid" ]] || rm -f -- "$lock_dir/pid-$owner_pid"
		if ! _routine_acquire_runner_lock "$lock_dir"; then
			return 1
		fi
	fi
	return 0
}

# GH#36491: script routines that commit must sign with the dedicated headless
# key, like workers, not the passphrase-protected interactive global key. Export
# the key through process-scoped Git config so the child inherits it, and heal a
# stopped headless agent once. Never blocks the launch: routines that do not
# commit are unaffected, and committing helpers run their own fail-closed probe.
_routine_prepare_signing() {
	local routine_id="$1"
	local repo_path="$2"
	declare -F headless_signing_preflight >/dev/null 2>&1 || return 0
	headless_signing_export_key_env || true
	headless_signing_preflight "$repo_path" && return 0
	echo "[pulse-wrapper] routine ${routine_id}: headless commit signing unavailable; committing steps will fail closed (run 'aidevops signing headless-setup' in a terminal)" >>"$LOGFILE"
	return 0
}

# GH#36494: declare this runner as the lifecycle owner of worktrees that the
# routine's helpers create, replacing any inherited identity. The runner waits
# for the script, so its exit ends the owner and registry cleanup can archive
# and retire those trees. Without a declaration they stay enrolled-only (a
# coverage gap) or unenrolled, and no cleanup path can retire them.
# Excluded or unavailable lifecycle hosts clear the declaration instead, so
# helpers keep their plain creation path.
_routine_declare_lifecycle_owner() {
	local routine_id="$1"
	local started_epoch="$2"
	local runner_pid="${BASHPID:-$$}"
	unset AIDEVOPS_LIFECYCLE_RUNTIME_PID AIDEVOPS_LIFECYCLE_SESSION_ID
	if [[ "${AIDEVOPS_LIFECYCLE_DISABLED:-0}" == 1 || "${AIDEVOPS_PRIVATE_WORKLOAD:-0}" == 1 ]]; then
		return 0
	fi
	command -v python3 >/dev/null 2>&1 || return 0
	# shellcheck source=worker-lifecycle-state.sh
	source "${BASH_SOURCE[0]%/*}/worker-lifecycle-state.sh" 2>/dev/null || return 0
	[[ -n "$(worker_lifecycle_state_dir 2>/dev/null)" ]] || return 0
	export AIDEVOPS_LIFECYCLE_RUNTIME_PID="$runner_pid"
	export AIDEVOPS_LIFECYCLE_SESSION_ID="routine:${routine_id}:${started_epoch}:${runner_pid}"
	return 0
}

_routine_run_detached_script() {
	local routine_id="$1"
	local script_path="$2"
	local repo_path="$3"
	shift 3
	local started_epoch="$1"
	shift
	local lock_dir="${ROUTINE_STATE_FILE}.${routine_id}.runner"
	local status="$_ROUTINE_STATUS_SUCCESS"
	local exit_code=0
	local deferred_until=0
	local output_file=""
	local pid_file="$lock_dir/pid-${BASHPID:-$$}"
	[[ "$routine_id" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
	_routine_claim_runner_lock "$lock_dir" || return 0
	_routine_runner_arm_traps "$routine_id" "$started_epoch" "" "$pid_file" "$lock_dir"
	_routine_update_state "$routine_id" "$_ROUTINE_STATUS_RUNNING"
	_routine_record_lifecycle "$routine_id" "$_ROUTINE_STATUS_RUNNING" 0
	_routine_prepare_signing "$routine_id" "$repo_path"
	_routine_declare_lifecycle_owner "$routine_id" "$started_epoch"
	# Background + wait so a TERM/INT/HUP trap fires immediately.
	output_file=$(mktemp "${ROUTINE_STATE_FILE}.${routine_id}.output.XXXXXX" 2>/dev/null) || output_file=""
	_ROUTINE_RUNNER_OUTPUT_FILE="$output_file"
	if [[ "$#" -gt 0 ]]; then
		(cd "$repo_path" && "$script_path" "$@") >"${output_file:-/dev/null}" 2>&1 &
	else
		(cd "$repo_path" && "$script_path") >"${output_file:-/dev/null}" 2>&1 &
	fi
	_ROUTINE_RUNNER_CHILD_PID=$!
	wait "$_ROUTINE_RUNNER_CHILD_PID" || exit_code=$?
	_ROUTINE_RUNNER_CHILD_PID=""
	if [[ "$exit_code" -eq "$_ROUTINE_TEMPFAIL_EXIT" ]]; then
		status="$_ROUTINE_STATUS_DEFERRED"
		deferred_until=$(_routine_deferred_until "$routine_id")
		echo "[pulse-wrapper] routine ${routine_id}: deferred by GitHub API cooldown until epoch ${deferred_until}" >>"$LOGFILE"
	elif [[ "$exit_code" -ne 0 ]]; then
		status="$_ROUTINE_STATUS_FAILURE"
		echo "[pulse-wrapper] routine ${routine_id}: script exited with code ${exit_code}" >>"$LOGFILE"
	else
		echo "[pulse-wrapper] routine ${routine_id}: script completed successfully" >>"$LOGFILE"
	fi
	_routine_save_output "$routine_id" "$output_file" "$exit_code"
	_ROUTINE_RUNNER_OUTPUT_FILE=""
	_ROUTINE_RUNNER_FINALIZED=true
	_routine_finalize_terminal "$routine_id" "$status" "$started_epoch" "" "$deferred_until"
	rm -f -- "$pid_file"
	rmdir -- "$lock_dir" 2>/dev/null || true
	trap - EXIT TERM INT HUP
	return 0
}

_routine_dispatch_script() {
	local routine_id="$1"
	local script_path="$2"
	local repo_path="$3"
	shift 3
	local started_epoch="$1"
	shift
	local module_path="${BASH_SOURCE[0]}"
	local runner_log="${LOGFILE}.routine-${routine_id}.log"

	export LOGFILE ROUTINE_STATE_FILE ROUTINE_LOG_HELPER
	# shellcheck disable=SC2016 # The child shell must expand its own positional arguments.
	_routine_launch_detached "$routine_id" "$runner_log" "script" \
		bash -c 'source "$1" && shift && _routine_run_detached_script "$@"' \
		_ "$module_path" "$routine_id" "$script_path" "$repo_path" "$started_epoch" "$@"
	return 0
}

#######################################
# Execute a single routine. Script and agent routines detach wrappers that
# record their terminal result without delaying Pulse's first dispatch pass.
#######################################
_routine_execute() {
	local routine_id="$1"
	local description="$2"
	local run_script="$3"
	local agent_name="$4"
	local repo_path="$5"
	local schedule="${6:-}"
	local timezone="${7:-}"
	local noop_alert="${8:-}"
	local agents_dir="${HOME}/.aidevops/agents"
	local status="$_ROUTINE_STATUS_SUCCESS"
	local started_epoch=0
	local exit_code=0
	local deferred_until=0
	started_epoch=$(date +%s)

	if [[ -n "$run_script" ]]; then
		if [[ ! -d "$repo_path" ]]; then
			echo "[pulse-wrapper] routine ${routine_id}: repository directory not found or not a directory: ${repo_path}" >>"$LOGFILE"
			_routine_finalize_terminal "$routine_id" "$_ROUTINE_STATUS_FAILURE" "$started_epoch"
			return 1
		fi
		local run_parts=()
		IFS=' ' read -r -a run_parts <<<"$run_script"
		local script_path="${agents_dir}/${run_parts[0]}"
		# Missing host-private adapters identify non-owner hosts. Broken symlinks,
		# traversal paths and installed but non-executable adapters remain errors.
		if [[ "${run_parts[0]}" == custom/scripts/* && "${run_parts[0]}/" != */../* && ! -e "$script_path" && ! -L "$script_path" ]]; then
			echo "[pulse-wrapper] routine ${routine_id}: owner adapter not installed on this host; skipping" >>"$LOGFILE"
			# No execution occurred, so record host-local state only, not a lifecycle
			# success or failure. Preserve the last successful calendar boundary.
			_routine_update_state "$routine_id" "skipped_not_owner"
			return 0
		fi
		if [[ ! -x "$script_path" ]]; then
			echo "[pulse-wrapper] routine ${routine_id}: script not found or not executable: ${script_path}" >>"$LOGFILE"
			_routine_finalize_terminal "$routine_id" "$_ROUTINE_STATUS_FAILURE" "$started_epoch"
			return 1
		fi
		_routine_mark_dispatched "$routine_id"
		[[ -z "$schedule" ]] || _routine_log_slot "$routine_id" "$schedule" "$timezone" dispatch
		# Bash 3.2 with nounset treats expansion of an empty array as an unbound
		# variable. Keep the zero-argument path separate instead of expanding it.
		if [[ "${#run_parts[@]}" -gt 1 ]]; then
			local script_args=("${run_parts[@]:1}")
			echo "[pulse-wrapper] routine ${routine_id}: dispatching script ${script_path} ${script_args[*]}" >>"$LOGFILE"
			_routine_dispatch_script "$routine_id" "$script_path" "$repo_path" "$started_epoch" "${script_args[@]}"
		else
			echo "[pulse-wrapper] routine ${routine_id}: dispatching script ${script_path}" >>"$LOGFILE"
			_routine_dispatch_script "$routine_id" "$script_path" "$repo_path" "$started_epoch"
		fi
		return 0
	fi

	local custom_script="${agents_dir}/custom/scripts/${routine_id}.sh"
	if [[ -z "$agent_name" && -x "$custom_script" ]]; then
		if [[ ! -d "$repo_path" ]]; then
			echo "[pulse-wrapper] routine ${routine_id}: repository directory not found or not a directory: ${repo_path}" >>"$LOGFILE"
			_routine_finalize_terminal "$routine_id" "$_ROUTINE_STATUS_FAILURE" "$started_epoch"
			return 1
		fi
		echo "[pulse-wrapper] routine ${routine_id}: executing custom script ${custom_script}" >>"$LOGFILE"
		[[ -z "$schedule" ]] || _routine_log_slot "$routine_id" "$schedule" "$timezone" dispatch
		(cd "$repo_path" && "$custom_script") >>"$LOGFILE" 2>&1 || exit_code=$?
		[[ "$exit_code" -eq 0 ]] || status="$_ROUTINE_STATUS_FAILURE"
		_routine_finalize_terminal "$routine_id" "$status" "$started_epoch"
		return 0
	fi

	_routine_mark_dispatched "$routine_id"
	[[ -z "$schedule" ]] || _routine_log_slot "$routine_id" "$schedule" "$timezone" dispatch
	_routine_dispatch_agent "$routine_id" "$description" "${agent_name:-Build+}" "${repo_path:-$PULSE_DIR}" "$noop_alert"
	return $?
}

#######################################
# Record the running status before a detached runner starts (GH#35349). The runner
# rewrites the same state once it holds its lock; until then this marker makes
# _routine_retry_blocked hold every other evaluator off the slot, including one
# that starts before the runner has claimed its lock. A runner that never
# starts is reclaimed as a failure after the 60-second launch grace.
#######################################
_routine_mark_dispatched() {
	local routine_id="$1"
	_routine_update_state "$routine_id" "$_ROUTINE_STATUS_RUNNING"
	return 0
}

# Module-scope variables set by _routine_parse_line (prefixed to avoid collision).
# These are intentionally module-scope rather than nameref — avoids bash 4.3+ requirement
# for the re-exec guard fallback path, and matches the existing pattern in pulse-wrapper.sh.
_RPL_ID=""
_RPL_REPEAT=""
_RPL_RUN=""
_RPL_AGENT=""
_RPL_DESC=""
_RPL_TIMEZONE=""
_RPL_NOOP_ALERT=""

#######################################
# Normalize one Markdown line before registry parsing.
#
# Fenced content is opaque, HTML comments are removed, and indented code is
# excluded. Parser state is held in _RML_* globals so updates survive the call.
#
# Arguments: $1 - raw Markdown line
# Output: none; _RML_ACTIVE_LINE and _RML_TRIMMED_LINE contain active content
# Returns: 0 for active content, 1 when the line must be ignored
#######################################
_routine_normalize_markdown_line() {
	local line="$1"
	local comment_prefix="" leading_spaces="" fence_remainder=""
	local current_fence_length=0
	_RML_ACTIVE_LINE=""
	_RML_TRIMMED_LINE=""
	_RML_COMMENT_OPENED=0

	if [[ -n "$_RML_FENCE_CHAR" ]]; then
		leading_spaces="${line%%[! ]*}"
		_RML_TRIMMED_LINE="${line#"$leading_spaces"}"
		if [[ "${#leading_spaces}" -le 3 && "${_RML_TRIMMED_LINE:0:1}" == "$_RML_FENCE_CHAR" ]]; then
			while [[ "${_RML_TRIMMED_LINE:${current_fence_length}:1}" == "$_RML_FENCE_CHAR" ]]; do
				current_fence_length=$((current_fence_length + 1))
			done
			fence_remainder="${_RML_TRIMMED_LINE:${current_fence_length}}"
			if [[ "$current_fence_length" -ge "$_RML_FENCE_LENGTH" && "$fence_remainder" =~ ^[[:space:]]*$ ]]; then
				_RML_FENCE_CHAR=""
				_RML_FENCE_LENGTH=0
			fi
		fi
		return 1
	fi

	_RML_ACTIVE_LINE="$line"
	while true; do
		if [[ "$_RML_IN_COMMENT" -eq 1 ]]; then
			if [[ "$_RML_ACTIVE_LINE" == *"-->"* ]]; then
				_RML_ACTIVE_LINE="${_RML_ACTIVE_LINE#*-->}"
				_RML_IN_COMMENT=0
				continue
			fi
			_RML_ACTIVE_LINE="$comment_prefix"
			break
		fi
		if [[ "$_RML_ACTIVE_LINE" == *"<!--"* ]]; then
			comment_prefix="${comment_prefix}${_RML_ACTIVE_LINE%%<!--*}"
			_RML_ACTIVE_LINE="${_RML_ACTIVE_LINE#*<!--}"
			_RML_IN_COMMENT=1
			_RML_COMMENT_OPENED=1
			continue
		fi
		_RML_ACTIVE_LINE="${comment_prefix}${_RML_ACTIVE_LINE}"
		break
	done

	leading_spaces="${_RML_ACTIVE_LINE%%[! ]*}"
	_RML_TRIMMED_LINE="${_RML_ACTIVE_LINE#"$leading_spaces"}"
	[[ "${#leading_spaces}" -le 3 ]] || return 1
	if [[ "$_RML_TRIMMED_LINE" == '```'* || "$_RML_TRIMMED_LINE" == '~~~'* ]]; then
		_RML_FENCE_CHAR="${_RML_TRIMMED_LINE:0:1}"
		while [[ "${_RML_TRIMMED_LINE:${_RML_FENCE_LENGTH}:1}" == "$_RML_FENCE_CHAR" ]]; do
			_RML_FENCE_LENGTH=$((_RML_FENCE_LENGTH + 1))
		done
		return 1
	fi
	return 0
}

#######################################
# Validate and advance a dedicated routines-repository subsection heading.
#
# Arguments: $1 - current phase, $2 - active heading
# Output: next phase and section-open flag, separated by a colon
# Returns: 0 for the next expected heading, 1 otherwise
#######################################
_routine_dedicated_heading_transition() {
	local current_phase="$1"
	local heading="$2"
	case "${current_phase}:${heading}" in
	"0:## Core Routines (framework-managed)") printf '1:1' ;;
	"1:## User Routines") printf '2:1' ;;
	"2:## Tasks") printf '3:0' ;;
	*) return 1 ;;
	esac
	return 0
}

#######################################
# Extract active Markdown content from one supported routine registry shape.
#
# The complete file is validated before output so duplicate headings, unclosed
# structures, or malformed dedicated layouts cannot partially dispatch. General
# TODO files use `## Routines`; the generated routines repository uses its
# controlled `# Routines` document and ordered core/user/tasks subsections.
#
# Arguments: $1 - path to TODO.md
#            $2 - optional file that receives space-separated `cause@line`
#                 entries when the registry is rejected (the call normally
#                 runs in a subshell, so a global would be lost)
# Output: active, non-indented lines inside the routine registry
# Returns: 0 for one supported registry, 1 for duplicate/malformed input or
#          routine-shaped lines outside any registry, 2 when the file simply
#          has no registry and no routine-shaped lines (nothing to schedule)
#######################################
_routine_extract_section() {
	local todo_file="$1"
	local reason_file="${2:-}"
	[[ -f "$todo_file" ]] || return 1
	local normalized=0 lineno=0 reasons="" comment_line=0 fence_line=0 stray_line=0 had_fence=""
	local line="" section_content="" section_style="" heading_transition=""
	local dedicated_style="dedicated" project_style="project" routine_shape_re='^[-*][[:space:]]+\[[[:space:]xX]\][[:space:]]+r[^[:space:]]*[[:space:]].*repeat:'
	local in_section=0 section_count=0 structure_error=0 dedicated_phase=0 pre_registry_heading=0 pre_registry_line=0 stray_routine=0
	_RML_ACTIVE_LINE="" _RML_TRIMMED_LINE="" _RML_FENCE_CHAR="" _RML_FENCE_LENGTH=0 _RML_IN_COMMENT=0

	while IFS= read -r line || [[ -n "$line" ]]; do
		lineno=$((lineno + 1))
		had_fence="$_RML_FENCE_CHAR"
		_routine_normalize_markdown_line "$line" && normalized=1 || normalized=0
		[[ "$_RML_COMMENT_OPENED" -eq 1 && "$_RML_IN_COMMENT" -eq 1 ]] && comment_line="$lineno"
		[[ -z "$had_fence" && -n "$_RML_FENCE_CHAR" ]] && fence_line="$lineno"
		[[ "$normalized" -eq 1 ]] || continue

		if [[ "$_RML_TRIMMED_LINE" =~ ^(##|#)[[:space:]]+Routines[[:space:]]*$ ]]; then
			section_count=$((section_count + 1))
			if [[ -n "$section_style" ]]; then
				structure_error=1
				reasons="${reasons}duplicate_heading@${lineno} "
			elif [[ "${BASH_REMATCH[1]}" == "##" ]]; then
				section_style="$project_style"
				in_section=1
			else
				section_style="$dedicated_style"
				in_section=0
				if [[ "$pre_registry_heading" -ne 0 ]]; then
					structure_error=1
					reasons="${reasons}heading_before_registry@${pre_registry_line} "
				fi
			fi
			continue
		fi

		if [[ -z "$section_style" ]] &&
			[[ "$_RML_TRIMMED_LINE" =~ ^#[[:space:]]+ || "$_RML_TRIMMED_LINE" =~ ^##[[:space:]]+ ]]; then
			[[ "$pre_registry_heading" -eq 1 ]] || pre_registry_line="$lineno"
			pre_registry_heading=1
			continue
		fi
		if [[ -z "$section_style" && "$_RML_TRIMMED_LINE" =~ $routine_shape_re ]]; then
			[[ "$stray_routine" -eq 1 ]] || stray_line="$lineno"
			stray_routine=1
		fi

		if [[ "$section_style" == "$dedicated_style" ]] &&
			[[ "$_RML_TRIMMED_LINE" =~ ^#[[:space:]]+ || "$_RML_TRIMMED_LINE" =~ ^##[[:space:]]+ ]]; then
			if heading_transition=$(_routine_dedicated_heading_transition "$dedicated_phase" "$_RML_TRIMMED_LINE"); then
				dedicated_phase="${heading_transition%%:*}"
				in_section="${heading_transition#*:}"
			else
				structure_error=1
				in_section=0
				reasons="${reasons}unexpected_heading_order@${lineno} "
			fi
			continue
		fi

		# Level-one and level-two headings close a general-project registry.
		if [[ "$section_style" == "$project_style" ]] &&
			[[ "$_RML_TRIMMED_LINE" =~ ^#[[:space:]]+ || "$_RML_TRIMMED_LINE" =~ ^##[[:space:]]+ ]]; then
			in_section=0
			continue
		fi
		if [[ "$in_section" -eq 1 ]]; then
			section_content="${section_content}${_RML_ACTIVE_LINE}"$'\n'
		fi
	done <"$todo_file"

	if [[ "$section_style" == "$dedicated_style" && "$dedicated_phase" -ne 3 ]]; then
		structure_error=1
		reasons="${reasons}missing_headings@EOF "
	fi
	[[ "$_RML_IN_COMMENT" -eq 0 ]] || reasons="${reasons}unterminated_comment@${comment_line} "
	[[ -z "$_RML_FENCE_CHAR" ]] || reasons="${reasons}unclosed_fence@${fence_line} "
	[[ "$stray_routine" -eq 0 ]] || reasons="${reasons}routine_outside_registry@${stray_line} "
	# GH#34169: an absent registry is the normal state for repos without
	# routines (the default TODO template has none). Only misplaced
	# routine-shaped lines or ambiguous boundaries warrant a diagnostic.
	if [[ "$section_count" -eq 0 && "$stray_routine" -eq 0 && -z "$_RML_FENCE_CHAR" && "$_RML_IN_COMMENT" -eq 0 ]]; then
		return 2
	fi
	if [[ "$section_count" -ne 1 || "$structure_error" -ne 0 || -n "$_RML_FENCE_CHAR" || "$_RML_IN_COMMENT" -ne 0 ]]; then
		[[ -n "$reasons" ]] || reasons="no_registry_heading@EOF "
		[[ -z "$reason_file" ]] || printf '%s\n' "${reasons% }" >"$reason_file"
		return 1
	fi
	printf '%s' "$section_content"
	return 0
}

#######################################
# Registry rejection state (GH#41467). A rejected registry disables every
# scheduled routine in that repo, so it is recorded as operator-visible state
# (one file per repo, read by pulse-health.json and routines-health-helper.sh)
# and logged on onset, on cause change, and as a bounded reminder - not on
# every cycle.
#######################################

_routine_registry_rejection_dir() {
	printf '%s' "${ROUTINES_REGISTRY_REJECT_DIR:-${HOME}/.aidevops/logs/routines-registry-rejected}"
	return 0
}

_routine_registry_rejection_file() {
	local slug="$1"
	local safe="${slug//[^A-Za-z0-9._-]/_}"
	printf '%s/%s.state' "$(_routine_registry_rejection_dir)" "$safe"
	return 0
}

#######################################
# Turn `cause@line` tokens into one readable sentence fragment.
# Arguments: $1 - space-separated cause@line tokens
#######################################
_routine_registry_describe_reasons() {
	local tokens="$1"
	local token="" cause="" where="" text="" out=""
	for token in $tokens; do
		cause="${token%@*}"
		where="${token#*@}"
		case "$cause" in
		duplicate_heading) text="duplicate Routines heading" ;;
		heading_before_registry) text="heading before the Routines registry" ;;
		unexpected_heading_order) text="unexpected heading order" ;;
		missing_headings) text="registry ends before the expected headings (truncated?)" ;;
		unterminated_comment) text="unterminated HTML comment" ;;
		unclosed_fence) text="unclosed code fence" ;;
		routine_outside_registry) text="routine line outside the registry" ;;
		no_registry_heading) text="no Routines heading" ;;
		*) text="$cause" ;;
		esac
		if [[ "$where" == "EOF" ]]; then
			out="${out:+${out}; }${text} (at end of file)"
		else
			out="${out:+${out}; }${text} (line ${where})"
		fi
	done
	[[ -n "$out" ]] || out="malformed routines registry"
	printf '%s' "$out"
	return 0
}

_routine_registry_rejection_clear() {
	local slug="$1"
	local mode="${2:-}"
	local state_file
	state_file=$(_routine_registry_rejection_file "$slug")
	if [[ -f "$state_file" ]]; then
		rm -f "$state_file"
		[[ "$mode" != "quiet" ]] || return 0
		echo "[pulse-wrapper] evaluate_routines: ${slug} routines registry accepted again" >>"${LOGFILE:-/dev/null}"
	fi
	return 0
}

#######################################
# Arguments: $1 - repo slug, $2 - TODO.md path, $3 - reasons file (may be empty)
#######################################
_routine_registry_rejection_record() {
	local slug="$1"
	local todo_file="$2"
	local reason_file="$3"
	local tokens="" description="" state_file="" now="" first_seen="" last_logged="" prev_tokens=""
	local interval="${ROUTINES_REGISTRY_REJECT_REMINDER_SECONDS:-21600}"
	[[ "$interval" =~ ^[0-9]+$ ]] || interval=21600
	[[ -n "$reason_file" && -s "$reason_file" ]] && tokens=$(<"$reason_file")
	description=$(_routine_registry_describe_reasons "$tokens")
	state_file=$(_routine_registry_rejection_file "$slug")
	now=$(date +%s)
	first_seen="$now"
	last_logged=0
	if [[ -f "$state_file" ]]; then
		local key="" value=""
		while IFS='=' read -r key value; do
			case "$key" in
			first_seen) first_seen="$value" ;;
			last_logged) last_logged="$value" ;;
			tokens) prev_tokens="$value" ;;
			esac
		done <"$state_file"
	fi
	[[ "$first_seen" =~ ^[0-9]+$ ]] || first_seen="$now"
	[[ "$last_logged" =~ ^[0-9]+$ ]] || last_logged=0
	if [[ "$tokens" != "$prev_tokens" || $((now - last_logged)) -ge "$interval" ]]; then
		if [[ ! -f "$state_file" ]]; then
			echo "[pulse-wrapper] evaluate_routines: ${slug} routines registry rejected — all routines in this repo are skipped: ${description}" >>"${LOGFILE:-/dev/null}"
		else
			echo "[pulse-wrapper] evaluate_routines: ${slug} routines registry still rejected since $(date -u -d "@${first_seen}" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "$first_seen"): ${description}" >>"${LOGFILE:-/dev/null}"
		fi
		last_logged="$now"
	fi
	mkdir -p "$(_routine_registry_rejection_dir)" 2>/dev/null || return 0
	printf 'slug=%s\nfile=%s\nfirst_seen=%s\nlast_logged=%s\ntokens=%s\ndescription=%s\n' \
		"$slug" "$todo_file" "$first_seen" "$last_logged" "$tokens" "$description" >"${state_file}.tmp.$$" &&
		mv "${state_file}.tmp.$$" "$state_file"
	return 0
}

#######################################
# Validate one repo's registry and print its active section. Returns 1 (and
# prints nothing) when the repo has nothing schedulable: an absent registry is
# silent (GH#34169); a rejected one records state and logs per the policy above.
# Arguments: $1 - repo slug, $2 - TODO.md path
#######################################
_routine_registry_section() {
	local slug="$1"
	local todo_file="$2"
	local section="" rc=0 reasons_file=""
	local temp_root="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	if [[ -d "$temp_root" ]] || mkdir -p "$temp_root" 2>/dev/null; then
		reasons_file=$(mktemp "${temp_root}/routine-registry-reason.XXXXXX" 2>/dev/null) || reasons_file=""
	fi
	section=$(_routine_extract_section "$todo_file" "$reasons_file") || rc=$?
	if [[ "$rc" -eq 1 ]]; then
		_routine_registry_rejection_record "$slug" "$todo_file" "$reasons_file"
	elif [[ "$rc" -eq 2 ]]; then
		_routine_registry_rejection_clear "$slug" quiet
	else
		_routine_registry_rejection_clear "$slug"
	fi
	[[ -z "$reasons_file" ]] || rm -f "$reasons_file"
	[[ "$rc" -eq 0 ]] || return 1
	printf '%s' "$section"
	return 0
}

#######################################
# Return success when a routine run target would invoke the supervisor that is
# currently evaluating routines. This protects existing generated TODO files
# that still carry the pre-GH#28544 cron-form r901 entry.
#######################################
_routine_targets_supervisor() {
	local run_script="$1"
	local run_command="${run_script%% *}"
	if [[ "$run_command" == "scripts/pulse-wrapper.sh" ]]; then
		return 0
	fi
	return 1
}

#######################################
# Parse a single routine TODO line into its component fields.
#
# Extracts routine_id, repeat expression, run script, agent name, and
# optional timezone from a TODO.md routine line. Sets module-scope variables
# (_RPL_ID, _RPL_REPEAT, _RPL_RUN, _RPL_AGENT, _RPL_DESC, _RPL_TIMEZONE) on
# success.
#
# Arguments: $1 - a TODO.md line matching the routine pattern
# Returns: 0 if the line was successfully parsed, 1 if it should be skipped
#######################################
_routine_parse_line() {
	local line="$1"
	_RPL_ID=""
	_RPL_REPEAT=""
	_RPL_RUN=""
	_RPL_AGENT=""
	_RPL_DESC=""
	_RPL_TIMEZONE=""
	_RPL_NOOP_ALERT=""

	# Live routine definitions are top-level Markdown list items. Four-space
	# indentation is a code block and must not become scheduler input.
	local leading_spaces="${line%%[! ]*}"
	[[ "${#leading_spaces}" -le 3 ]] || return 1

	# Extract a stable r-prefixed routine ID immediately after [x]. IDs may be
	# numeric (r040) or descriptive (r-gh-audit-scan), but must be a complete
	# whitespace-delimited token so task prose cannot create a false match.
	local _re_routine_id='^[ ]*-[[:space:]]*\[x\][[:space:]]+(r([[:alnum:]][[:alnum:]_-]*|-[[:alnum:]][[:alnum:]_-]*))[[:space:]]'
	if [[ "$line" =~ $_re_routine_id ]]; then
		_RPL_ID="${BASH_REMATCH[1]}"
	else
		return 1
	fi

	# Extract repeat: field
	# Use a variable to hold the regex so bash does not misparse the
	# literal ')' inside the character class [^)] as the closing '))'
	# of the [[ ]] compound.  The alternation handles cron(min hr …)
	# which contains spaces inside the parentheses — a plain
	# [^[:space:]]+ regex truncates at the first space (bug t2160).
	local _re_repeat='repeat:(cron\([^)]*\)|[^[:space:]]+)'
	if [[ "$line" =~ $_re_repeat ]]; then
		_RPL_REPEAT="${BASH_REMATCH[1]}"
	else
		return 1
	fi

	# Persistent: lifecycle-managed externally (launchd/systemd/supervisor).
	# The pulse never schedules these — skip silently (bug t2175).
	if [[ "$_RPL_REPEAT" == "persistent" ]]; then
		return 1
	fi

	# Extract optional run: field — captures script path and any trailing
	# space-separated argument tokens. Field keywords (agent:, repeat:,
	# timezone:, started:, blocked-by:) always contain a colon, so we stop when
	# we encounter a token with a colon embedded.
	if [[ "$line" =~ run:([^[:space:]]+) ]]; then
		_RPL_RUN="${BASH_REMATCH[1]}"
		# Append optional argument tokens that follow the script path.
		# Stop when a token contains ':' (field keyword) or starts with '#'.
		local _run_rest="${line#*run:"${_RPL_RUN}"}"
		local _arg_token
		while [[ "$_run_rest" =~ ^[[:space:]]+([^[:space:]]+)(.*)$ ]]; do
			_arg_token="${BASH_REMATCH[1]}"
			[[ "$_arg_token" == *:* || "$_arg_token" == "#"* || "$_arg_token" == "~"* || "$_arg_token" == "@"* ]] && break
			_RPL_RUN="${_RPL_RUN} ${_arg_token}"
			_run_rest="${BASH_REMATCH[2]}"
		done
	fi

	# Extract optional agent: field
	if [[ "$line" =~ agent:([^[:space:]]+) ]]; then
		_RPL_AGENT="${BASH_REMATCH[1]}"
	fi

	# Per-routine timezone tokens are intentionally data-only. The scheduler
	# receives the value through one environment assignment, never interpolation.
	local _re_timezone='(^|[[:space:]])timezone:([^[:space:]]*)'
	local _re_timezone_token='^[A-Za-z0-9][A-Za-z0-9._+-]*(/[A-Za-z0-9][A-Za-z0-9._+-]*)*$'
	if [[ "$line" =~ $_re_timezone ]]; then
		_RPL_TIMEZONE="${BASH_REMATCH[2]}"
		if [[ -z "$_RPL_TIMEZONE" ]] || ! [[ "$_RPL_TIMEZONE" =~ $_re_timezone_token ]]; then
			printf 'ERROR: routine %s has malformed timezone field\n' "$_RPL_ID" >&2
			_RPL_TIMEZONE=""
			return 1
		fi
	fi

	# Optional per-routine no-op alert threshold (noop_alert:N, positive integer).
	if [[ "$line" =~ (^|[[:space:]])noop_alert:([0-9]+)([[:space:]]|$) ]]; then
		_RPL_NOOP_ALERT="${BASH_REMATCH[2]}"
	fi

	# Extract description (text between ID and first field tag).
	local description_tail="${line#*"${_RPL_ID}"}"
	_RPL_DESC=$(printf '%s' "$description_tail" | sed -E 's/^[[:space:]]*//' | sed -E 's/[[:space:]]*(repeat:|run:|agent:|timezone:|noop_alert:|#|~|@|started:|blocked-by:).*//')

	return 0
}

#######################################
# Check one routine schedule with an optional timezone override.
# Arguments: $1 - expression, $2 - last-run epoch, $3 - timezone or empty
# Returns: schedule helper status
#######################################
_routine_schedule_is_due() {
	local expression="$1"
	local last_run_epoch="$2"
	local timezone="$3"
	local routine_id="${4:-unknown}"
	local rc=0
	if [[ -n "$timezone" ]]; then
		AIDEVOPS_SCHEDULE_TIMEZONE="$timezone" "$ROUTINE_SCHEDULE_HELPER" is-due "$expression" "$last_run_epoch" || rc=$?
	else
		"$ROUTINE_SCHEDULE_HELPER" is-due "$expression" "$last_run_epoch" || rc=$?
	fi
	if [[ "$rc" -eq 2 ]]; then
		echo "[pulse-wrapper] routine ${routine_id}: schedule '${expression}' could not be evaluated (exit 2) — not dispatched" >>"$LOGFILE"
	fi
	return "$rc"
}

#######################################
# Return whether another scheduled routine (or deferrable publication) may start.
#######################################
_routine_rest_core_allows_next() {
	local context="$1"
	local priority="${2:-scheduled}"
	local budget_rc=0
	if declare -F pulse_rest_core_priority_allows_next >/dev/null 2>&1; then
		pulse_rest_core_priority_allows_next "$priority" "$context" || budget_rc=$?
	elif declare -F pulse_rest_core_priority_allows >/dev/null 2>&1; then
		pulse_rest_core_priority_allows "$priority" || budget_rc=$?
	else
		# Missing quota evidence must not authorize dispatch.
		return 1
	fi
	[[ "$budget_rc" -eq 0 ]] && return 0
	echo "[pulse-wrapper] evaluate_routines: REST-core reserve reached at ${context}; remaining routine work deferred (GH#29742)" >>"$LOGFILE"
	return 1
}

#######################################
# Emit one slot record per decision, not a false successful-run state update.
# Deferred slots remain due and are re-evaluated on the next scheduler tick.
#######################################
_routine_log_slot() {
	local routine_id="$1"
	local expression="$2"
	local timezone="$3"
	local outcome="$4"
	local slot="" now_epoch="" delay=0
	local threshold="${AIDEVOPS_ROUTINE_LATE_THRESHOLD_SECONDS:-300}"
	[[ "$threshold" =~ ^[0-9]+$ ]] || threshold=300
	# Strip leading zeros before range checks and decimal arithmetic. Bash uses
	# signed 64-bit integers; reject overflow before evaluating the input.
	threshold="${threshold#"${threshold%%[!0]*}"}"
	threshold="${threshold:-0}"
	# Compare equal-length digits lexically to avoid overflowing the range check.
	# shellcheck disable=SC2071
	if [[ ${#threshold} -gt 19 ]] ||
		[[ ${#threshold} -eq 19 && "$threshold" > 9223372036854775807 ]]; then
		threshold=300
	fi
	threshold=$((10#$threshold))
	slot=$(AIDEVOPS_SCHEDULE_TIMEZONE="${timezone:-${AIDEVOPS_SCHEDULE_TIMEZONE:-${TZ:-}}}" \
		"$ROUTINE_SCHEDULE_HELPER" latest-slot "$expression" 2>/dev/null) || slot=""
	now_epoch=$(date +%s)
	if [[ "$slot" =~ ^[0-9]+$ ]]; then
		delay=$((now_epoch - slot))
		if [[ "$outcome" == "dispatch" && "$delay" -gt "$threshold" ]]; then
			echo "[pulse-wrapper] routine_slot_late routine=${routine_id} slot_epoch=${slot} delay_seconds=${delay} outcome=${outcome}" >>"$LOGFILE"
		fi
	fi
	if [[ "$outcome" == "deferred" ]]; then
		echo "[pulse-wrapper] routine_slot_deferred routine=${routine_id} slot_epoch=${slot:-unknown} delay_seconds=${delay} reason=rest_core_budget" >>"$LOGFILE"
	fi
	return 0
}

#######################################
# Evaluate the framework-managed session miner through the same deterministic
# calendar, retry, lifecycle, and REST-budget path as repository routines.
#######################################
_evaluate_session_miner_routine() {
	local routine_id="r-session-miner"
	local schedule="${AIDEVOPS_SESSION_MINER_SCHEDULE:-daily(@04:40)}"
	local last_epoch=0
	if _routine_retry_blocked "$routine_id"; then
		return 0
	fi
	last_epoch=$(_routine_last_run_epoch "$routine_id")
	if ! _routine_schedule_is_due "$schedule" "$last_epoch" "" "$routine_id"; then
		return 0
	fi
	if ! _routine_rest_core_allows_next "routine_execute:${routine_id}"; then
		_routine_log_slot "$routine_id" "$schedule" "" deferred
		return 0
	fi
	echo "[pulse-wrapper] routine ${routine_id} is due (expr=${schedule}, last_run_epoch=${last_epoch})" >>"$LOGFILE"
	_routine_execute "$routine_id" "Incremental session insight mining" \
		"scripts/session-miner-pulse.sh --create-issues" "" "$PULSE_DIR" "$schedule" ""
	return $?
}

#######################################
# Evaluate the framework-managed issue/PR discussion archive (t18571). One
# pulse host is the single writer; the helper itself selects pulse-enabled
# registered repos and honours the per-repo `issue_archive: false` opt-out.
# AIDEVOPS_ISSUE_ARCHIVE_ENABLED=0 disables the routine on this host.
#######################################
_evaluate_issue_archive_routine() {
	local routine_id="r-issue-archive"
	local schedule="${AIDEVOPS_ISSUE_ARCHIVE_SCHEDULE:-daily(@05:20)}"
	local last_epoch=0
	if [[ "${AIDEVOPS_ISSUE_ARCHIVE_ENABLED:-1}" == "0" ]]; then
		return 0
	fi
	if _routine_retry_blocked "$routine_id"; then
		return 0
	fi
	last_epoch=$(_routine_last_run_epoch "$routine_id")
	if ! _routine_schedule_is_due "$schedule" "$last_epoch" "" "$routine_id"; then
		return 0
	fi
	if ! _routine_rest_core_allows_next "routine_execute:${routine_id}"; then
		_routine_log_slot "$routine_id" "$schedule" "" deferred
		return 0
	fi
	echo "[pulse-wrapper] routine ${routine_id} is due (expr=${schedule}, last_run_epoch=${last_epoch})" >>"$LOGFILE"
	_routine_execute "$routine_id" "Archive issue and PR discussions to orphan branch" \
		"scripts/issue-archive-helper.sh run" "" "$PULSE_DIR" "$schedule" ""
	return $?
}

#######################################
# Evaluate the opt-in Actions event policy maintenance routine.
#######################################
_evaluate_event_policy_routine() {
	local routine_id="r-event-policy"
	local schedule="${AIDEVOPS_EVENT_POLICY_SCHEDULE:-daily(@05:40)}"
	local last_epoch=0
	# Without a Pulse working directory there is nowhere to run the routine.
	[[ -n "${PULSE_DIR:-}" ]] || return 0
	if [[ "${AIDEVOPS_EVENT_POLICY_ENABLED:-1}" == "0" ]]; then
		return 0
	fi
	if _routine_retry_blocked "$routine_id"; then
		return 0
	fi
	last_epoch=$(_routine_last_run_epoch "$routine_id")
	if ! _routine_schedule_is_due "$schedule" "$last_epoch" "" "$routine_id"; then
		return 0
	fi
	if ! _routine_rest_core_allows_next "routine_execute:r-event-policy"; then
		_routine_log_slot "$routine_id" "$schedule" "" deferred
		return 0
	fi
	echo "[pulse-wrapper] event policy routine due (expr=${schedule}, last_run_epoch=${last_epoch})" >>"$LOGFILE"
	_routine_execute "$routine_id" "Check Actions event policies" \
		"scripts/actions-event-policy-routine.sh" "" "$PULSE_DIR" "$schedule" ""
	return $?
}

#######################################
# Evaluate routines across all pulse-enabled repos
#
# Reads TODO.md from each pulse-enabled repo, extracts enabled routines
# ([x] lines with repeat: fields), checks if due, and dispatches.
#######################################
evaluate_routines() {
	_preflight_macos_user_lookup_gate || return 0
	_routine_migrate_legacy_state_if_needed
	local publication_worker="${SCRIPT_DIR}/task-publication-worker-helper.sh"
	local run_publication=1
	# Busy-lock passes (GH#35349) run every scheduler tick; they evaluate
	# calendar slots only and leave the publication worker to full cycles.
	[[ "${1:-}" != "--skip-publication" ]] || run_publication=0
	if [[ "$run_publication" -eq 1 && -x "$publication_worker" ]]; then
		if _routine_rest_core_allows_next "routine_publication_worker" deferrable; then
			"$publication_worker" run >>"$LOGFILE" 2>&1 || echo "[pulse-wrapper] publication worker pass failed" >>"$LOGFILE"
		fi
	fi
	if [[ ! -x "$ROUTINE_SCHEDULE_HELPER" ]]; then
		echo "[pulse-wrapper] evaluate_routines: schedule helper not found at ${ROUTINE_SCHEDULE_HELPER} — skipping" >>"$LOGFILE"
		return 0
	fi

	local repos_json="$REPOS_JSON"
	if [[ ! -f "$repos_json" ]]; then
		echo "[pulse-wrapper] evaluate_routines: repos.json not found — skipping" >>"$LOGFILE"
		return 0
	fi
	_evaluate_session_miner_routine
	_evaluate_issue_archive_routine
	_evaluate_event_policy_routine

	local routines_dispatched=0
	local _routine_slug repo_path

	while IFS='|' read -r _routine_slug repo_path; do
		[[ -z "$repo_path" ]] && continue
		local todo_file="${repo_path}/TODO.md"
		[[ -f "$todo_file" ]] || continue

		# Validate and buffer the complete canonical Markdown section before any
		# routine dispatch. This prevents fenced examples, other TODO sections,
		# and malformed/duplicate boundaries from becoming scheduler input.
		local routine_section=""
		routine_section=$(_routine_registry_section "$_routine_slug" "$todo_file") || continue

		local line
		while IFS= read -r line; do
			if ! _routine_parse_line "$line"; then
				continue
			fi

			# The supervisor is launched by launchd/systemd and must never be
			# invoked synchronously from its own evaluator. Keep this runtime
			# guard for stale generated TODO files that predate GH#28544.
			if _routine_targets_supervisor "$_RPL_RUN"; then
				echo "[pulse-wrapper] routine ${_RPL_ID}: skipping self-recursive supervisor target ${_RPL_RUN%% *} (GH#28544)" >>"$LOGFILE"
				continue
			fi
			if _routine_platform_owned "$_RPL_ID" "$_RPL_RUN"; then
				echo "[pulse-wrapper] routine ${_RPL_ID}: skipping platform-owned routine" >>"$LOGFILE"
				continue
			fi

			# Active runs and recent failures have their own bounded retry policy;
			# only successful runs advance the calendar boundary marker.
			if _routine_retry_blocked "$_RPL_ID"; then
				continue
			fi

			# Check if due
			local last_epoch
			local timezone_context=""
			last_epoch=$(_routine_last_run_epoch "$_RPL_ID")
			timezone_context="${_RPL_TIMEZONE:-inherited}"

			if _routine_schedule_is_due "$_RPL_REPEAT" "$last_epoch" "$_RPL_TIMEZONE" "$_RPL_ID"; then
				if ! _routine_rest_core_allows_next "routine_execute:${_RPL_ID}"; then
					_routine_log_slot "$_RPL_ID" "$_RPL_REPEAT" "$_RPL_TIMEZONE" deferred
					continue
				fi
				echo "[pulse-wrapper] routine ${_RPL_ID} is due (expr=${_RPL_REPEAT}, timezone=${timezone_context}, last_run_epoch=${last_epoch})" >>"$LOGFILE"
				_routine_execute "$_RPL_ID" "$_RPL_DESC" "$_RPL_RUN" "$_RPL_AGENT" "$repo_path" "$_RPL_REPEAT" "$_RPL_TIMEZONE" "$_RPL_NOOP_ALERT"
				routines_dispatched=$((routines_dispatched + 1))
			fi
		done <<<"$routine_section"

		# Routine evaluation only reads TODO.md and runs local scripts/agents;
		# unlike code-automation dispatch it needs no GitHub remote, so
		# local_only repos (e.g. a private routines-only repo created via
		# init-routines-helper.sh --local) must still be evaluated here.
	done < <(jq -r '.initialized_repos[] | select(.maintenance != false and .pulse == true) | "\(.slug)|\(.path)"' "$repos_json" 2>/dev/null || true)

	if [[ "$routines_dispatched" -gt 0 ]]; then
		echo "[pulse-wrapper] evaluate_routines: dispatched ${routines_dispatched} routine(s)" >>"$LOGFILE"
	fi

	return 0
}

#######################################
# Linux Secret Service readiness for routine passes (GH#40782); macOS and
# hosts without a keyring-backed gh token always pass. A missing helper
# keeps the previous unguarded behaviour.
#######################################
_routines_keyring_ready() {
	local helper="${SCRIPT_DIR:-}/background-keychain-helper.sh"
	[[ -r "$helper" ]] || return 0
	# shellcheck source=./background-keychain-helper.sh
	source "$helper" || return 0
	background_keyring_cycle_ready "pulse-routines" 2>>"${LOGFILE:-/dev/null}" || return 1
	return 0
}

#######################################
# Run evaluate_routines under the dedicated routines.lockdir (GH#35349).
#
# Routines are evaluated by the full cycle (backstop) and by routines-only
# passes that run while another process holds the Pulse instance lock. This
# lock serializes those evaluators. It lives beside ROUTINE_STATE_FILE, so
# hosts that share routine state also share it. A live holder means another
# evaluator is already handling the due slots: skip rather than wait. Dead
# holders are reclaimed after the launch grace (_routine_claim_runner_lock).
#
# Arguments: passed through to evaluate_routines
#######################################
evaluate_routines_locked() {
	local lock_dir="${ROUTINE_EVALUATOR_LOCKDIR:-${ROUTINE_STATE_FILE%/*}/routines.lockdir}"
	local owner_file=""
	local rc=0
	# GH#40782: due routines call gh too. While a Linux Secret Service
	# collection is locked, skip the pass instead of opening unlock prompts
	# (one WARN, then the shared backoff marker suppresses re-checks).
	_routines_keyring_ready || return 0
	mkdir -p "${lock_dir%/*}" 2>/dev/null || true
	if ! _routine_claim_runner_lock "$lock_dir"; then
		echo "[pulse-wrapper] evaluate_routines: another evaluator holds ${lock_dir##*/}; skipping this pass (GH#35349)" >>"$LOGFILE"
		return 0
	fi
	owner_file="${lock_dir}/pid-${BASHPID:-$$}"
	evaluate_routines "$@" || rc=$?
	rm -f -- "$owner_file"
	rmdir -- "$lock_dir" 2>/dev/null || true
	return "$rc"
}
