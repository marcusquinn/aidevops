#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Pulse Cleanup Worktree Removal Library
# =============================================================================
# Stable entry point for pulse-cleanup.sh. Dependencies and configuration are
# provided by the pulse-wrapper orchestrator; sourcing this file only loads APIs.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_PULSE_CLEANUP_WORKTREE_REMOVAL_LOADED:-}" ]] && return 0
_PULSE_CLEANUP_WORKTREE_REMOVAL_LOADED=1

# Keep the cleanup-specific directory: callers may use SCRIPT_DIR themselves.
if [[ -z "${_PULSE_CLEANUP_SCRIPT_DIR:-}" ]]; then
	_pulse_cleanup_worktree_removal_path="${BASH_SOURCE[0]%/*}"
	[[ "$_pulse_cleanup_worktree_removal_path" == "${BASH_SOURCE[0]}" ]] && _pulse_cleanup_worktree_removal_path="."
	_PULSE_CLEANUP_SCRIPT_DIR="$(cd "$_pulse_cleanup_worktree_removal_path" && pwd)"
	unset _pulse_cleanup_worktree_removal_path
fi

# Explicitly clearing the public guard has historically reloaded every function
# and reset library state (including fixture overrides). Keep that contract;
# ordinary repeated sourcing still returns at the public guard above.
unset _PULSE_CLEANUP_WORKTREE_REMOVAL_LIFECYCLE_LOADED

# shellcheck source=./pulse-cleanup-worktree-removal-lifecycle.sh
# shellcheck disable=SC1091 # Sibling library resolved at runtime
source "${_PULSE_CLEANUP_SCRIPT_DIR}/pulse-cleanup-worktree-removal-lifecycle.sh"

# Log structured registry cleanup diagnostics (failures, quarantines, and
# summarized permanent source-absence holds).
_cleanup_log_diagnostics() {
	local result="$1"
	local diagnostics=""
	local held_summary=""
	# Real failures (unavailable, errno, operation, quarantined) stay verbatim.
	# Permanent source-absence holds are summarised as counts (GH#41703).
	# A held result is a source-absence status with no operation/errno/quarantine.
	# Completed reconciliations (source-absent-reconciled) keep full detail.
	local held_def='def held: .status == "source-absence-unconfirmed" and .operation == null and .errno == null and .quarantined != true;'
	diagnostics=$(jq -c "${held_def}"' [.results[] | select((.status == "unavailable" or .operation != null or .errno != null or .quarantined == true or ((.status // "") | startswith("source-absen"))) and (held | not))]' <<<"$result") || return 1
	held_summary=$(jq -r "${held_def}"' [.results[] | select(held)
		| ((.status // "no-status") + "/" + ((.reason // "no-reason") | tostring) | gsub("[^A-Za-z0-9._/-]"; "_"))]
		| group_by(.) | map("\(.[0])=\(length)") | join(",")' <<<"$result") || return 1
	if [[ "$diagnostics" != '[]' ]]; then
		printf '[pulse-wrapper] Cleanup diagnostics: %s\n' "$diagnostics" >>"$LOGFILE"
	fi
	if [[ -n "$held_summary" ]]; then
		printf '[pulse-wrapper] Cleanup diagnostics: held %s\n' "$held_summary" >>"$LOGFILE"
	fi
	return 0
}

# GH#41391: record every refusal decision of a registry pass so the async
# outcome line (refused=, skip_reasons=, outcome=no-progress) covers the passes
# that actually retire trees, not only the guard's worktree-* log events.
# A path-free process_observation cause is appended (for example
# proc-observation-unavailable/inspection-not-enabled), because the pass's own
# environment is the only reliable evidence of whether the opt-in was active.
# Counts are refusal decisions per pass; a tree refused by one pass and removed
# by a later one still counts, which only matters when nothing was removed.
# Args: $1 = pass result JSON, $2 = pass kind: admission (status "held")
# Appends "reason:count,..." (all reasons) to CLEANUP_WORKTREES_REFUSAL_REASONS.
_cleanup_note_refusals() {
	local result="$1"
	local kind="$2"
	local reasons=""
	[[ "$kind" == admission ]] || return 0
	# shellcheck disable=SC2016 # jq program text, not shell expansion.
	reasons=$(jq -r '[(.results // [])[]
		| select(.status == "held")
		| ((.reason // "unknown") | tostring) as $reason
		| ((.process_observation.cause? // "") | tostring) as $cause
		| (if $cause == "" then $reason else $reason + "/" + $cause end)
		| gsub("[^A-Za-z0-9._:/-]"; "_")]
		| group_by(.) | map("\(.[0]):\(length)") | join(",")' <<<"$result" 2>/dev/null) || return 0
	[[ -n "$reasons" ]] || return 0
	CLEANUP_WORKTREES_REFUSAL_REASONS="${CLEANUP_WORKTREES_REFUSAL_REASONS:+${CLEANUP_WORKTREES_REFUSAL_REASONS},}${reasons}"
	return 0
}

# systemd stops every process in a unit's cgroup when the unit's main process
# exits, and setsid does not leave the cgroup. The async worktree cleanup runs
# as a transient user service, so a reaper forked from it was killed mid-tree
# when the pass finished and the trash grew. On a systemd host, start the
# reaper as its own transient user unit; return 1 to use the setsid fallback.
# Args: $1 = python3 path, $2 = reaper script, $3 = worktree base,
#       $4 = trash grace period in seconds
_cleanup_launch_trash_reaper_unit() {
	local python="$1"
	local reaper="$2"
	local base="$3"
	local grace="$4"
	local unit="aidevops-reclaim-trash-reap-${BASHPID:-$$}-${RANDOM}${RANDOM}"
	[[ "${AIDEVOPS_SKIP_SYSTEMD_CLEANUP_SERVICE:-0}" != "1" ]] || return 1
	if ! declare -F aidevops_systemd_host >/dev/null 2>&1 && [[ -r "${_PULSE_CLEANUP_SCRIPT_DIR}/platform-detect.sh" ]]; then
		# shellcheck source=platform-detect.sh
		AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 source "${_PULSE_CLEANUP_SCRIPT_DIR}/platform-detect.sh"
	fi
	declare -F aidevops_systemd_host >/dev/null 2>&1 || return 1
	aidevops_systemd_host || return 1
	[[ -n "${LOGFILE:-}" && "$LOGFILE" == /* ]] || return 1
	command -v systemd-run >/dev/null 2>&1 || return 1
	systemd-run --user --quiet --collect --no-block --unit "$unit" \
		--description "aidevops reclaim-trash reaper" \
		--property "StandardOutput=append:${LOGFILE}" \
		--property "StandardError=append:${LOGFILE}" \
		--setenv "HOME=${HOME}" --setenv "PATH=${PATH:-/usr/bin:/bin}" \
		-- "$python" -E -s -B "$reaper" --base-dir "$base" --grace-seconds "$grace" \
		${_CLEANUP_TRASH_PROBE_ARGS[@]+"${_CLEANUP_TRASH_PROBE_ARGS[@]}"} \
		</dev/null >/dev/null 2>&1 || return 1
	printf '[pulse-wrapper] Worktree trash reaper launched unit=%s\n' "$unit" >>"$LOGFILE"
	return 0
}

# GH#41612 / GH#42504: registry retirement renames verified trees into
# <base>/.reclaim-trash in O(1). Delete them in a separate session, outside
# every cleanup lock, budget and stage watchdog, so unlinking ~400k entries per
# tree never limits how many trees a pass retires. The reaper holds a flock on
# the trash directory, so repeat launches collapse to one deleter and an
# interrupted reap resumes on the next launch.
# GH#42504: entries younger than the grace period (default 48 h, override with
# AIDEVOPS_WORKTREE_TRASH_GRACE_SECONDS) stay restorable by one rename. The value
# is passed as a flag because the systemd unit does not inherit the environment.
# Args: $1 = python3 path
_cleanup_trash_reaper_bases() {
	local candidate="" physical="" seen=$'\n'
	local -a raw_bases=()
	if declare -F aidevops_worktree_base_dirs >/dev/null 2>&1; then
		while IFS= read -r candidate; do
			[[ -n "$candidate" ]] && raw_bases+=("$candidate")
		done < <(aidevops_worktree_base_dirs)
	elif declare -F aidevops_worktree_base_dir_configured >/dev/null 2>&1; then
		candidate=$(aidevops_worktree_base_dir_configured) || candidate=""
		[[ -n "$candidate" ]] && raw_bases+=("$candidate")
	else
		candidate="${AIDEVOPS_WORKTREE_BASE_DIR:-${AIDEVOPS_WORKTREES_DIR:-${HOME:+${HOME}/Git/_worktrees}}}"
		[[ -n "$candidate" ]] && raw_bases+=("$candidate")
	fi
	for candidate in ${raw_bases[@]+"${raw_bases[@]}"}; do
		[[ -d "$candidate" ]] || continue
		physical=$(cd -P -- "$candidate" 2>/dev/null && pwd -P) || continue
		case "$seen" in
		*$'\n'"${physical}"$'\n'*) continue ;;
		esac
		seen="${seen}${physical}"$'\n'
		printf '%s\n' "$physical"
	done
	return 0
}

_cleanup_launch_trash_reaper_for_base() {
	local python="$1"
	local reaper="$2"
	local base="$3"
	local grace="$4"
	local trash="${base}/.reclaim-trash"
	local first="" reaper_pid=""
	[[ -n "$base" && -d "$trash" && ! -L "$trash" && -f "$reaper" ]] || return 0
	first=$(find "$trash" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) || return 0
	[[ -n "$first" ]] || return 0
	_cleanup_launch_trash_reaper_unit "$python" "$reaper" "$base" "$grace" && return 0
	if command -v setsid >/dev/null 2>&1; then
		setsid nohup "$python" -E -s -B "$reaper" --base-dir "$base" --grace-seconds "$grace" \
			${_CLEANUP_TRASH_PROBE_ARGS[@]+"${_CLEANUP_TRASH_PROBE_ARGS[@]}"} \
			</dev/null >>"$LOGFILE" 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
	elif command -v perl >/dev/null 2>&1; then
		# Stock macOS lacks setsid(1); perl's POSIX::setsid is always present.
		perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV or exit 127' \
			nohup "$python" -E -s -B "$reaper" --base-dir "$base" --grace-seconds "$grace" \
			${_CLEANUP_TRASH_PROBE_ARGS[@]+"${_CLEANUP_TRASH_PROBE_ARGS[@]}"} \
			</dev/null >>"$LOGFILE" 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
	else
		nohup "$python" -E -s -B "$reaper" --base-dir "$base" --grace-seconds "$grace" \
			${_CLEANUP_TRASH_PROBE_ARGS[@]+"${_CLEANUP_TRASH_PROBE_ARGS[@]}"} \
			</dev/null >>"$LOGFILE" 2>&1 &
	fi
	reaper_pid=$!
	disown "$reaper_pid" 2>/dev/null || true
	printf '[pulse-wrapper] Worktree trash reaper launched pid=%s\n' "$reaper_pid" >>"$LOGFILE"
	return 0
}

_cleanup_launch_trash_reaper() {
	local python="$1"
	local reaper="${_PULSE_CLEANUP_SCRIPT_DIR}/../worker-lifecycle/worktree-trash-reap.py"
	local base=""
	local grace="${AIDEVOPS_WORKTREE_TRASH_GRACE_SECONDS:-172800}"
	local pressure_grace="${AIDEVOPS_WORKTREE_TRASH_PRESSURE_GRACE_SECONDS:-10800}"
	local capacity_lib="${_PULSE_CLEANUP_SCRIPT_DIR}/disk-capacity-lib.sh"
	[[ -f "$reaper" ]] || return 0
	[[ "$grace" =~ ^[0-9]{1,9}$ ]] || grace=172800
	[[ "$pressure_grace" =~ ^[0-9]{1,9}$ ]] || pressure_grace=10800
	# GH#43165: shorter floor while dispatch admission is blocked (default 30 min).
	local critical_floor="${AIDEVOPS_WORKTREE_TRASH_CRITICAL_FLOOR_SECONDS:-1800}"
	[[ "$critical_floor" =~ ^[0-9]{1,9}$ ]] || critical_floor=1800
	# GH#42975: under capacity pressure the reaper reclaims grace-held entries
	# oldest first (down to the pressure floor) until headroom returns. Passed as
	# flags because the systemd unit does not inherit the environment.
	_CLEANUP_TRASH_PROBE_ARGS=()
	if [[ "${AIDEVOPS_RECLAIM_IDLE_MODE:-auto}" != normal && -f "$capacity_lib" ]]; then
		_CLEANUP_TRASH_PROBE_ARGS=(--pressure-probe-lib "$capacity_lib" --pressure-grace-seconds "$pressure_grace" \
			--pressure-critical-floor-seconds "$critical_floor")
	fi
	while IFS= read -r base; do
		[[ -n "$base" ]] || continue
		_cleanup_launch_trash_reaper_for_base "$python" "$reaper" "$base" "$grace"
	done < <(_cleanup_trash_reaper_bases)
	return 0
}

# The lifecycle registry pass: the single cleanup authority for enrolled
# generations (GH#41956, GH#42621). Only this pass may acknowledge completion
# of the scheduled run.
_cleanup_registry_worktrees() {
	local state_dir="$1"
	local python="$2"
	local budget="$3"
	local result="" retired="" failed="" archive_failed="" held="" reconciled="" quarantined=0
	local needs_attention=0 attention_reasons="" never_bound=0 examined=0 queued=0 deferred=0
	if ! result=$("$python" -E -s -B "${_PULSE_CLEANUP_SCRIPT_DIR}/../worker-lifecycle/worker-registry.py" \
		--state-dir "$state_dir" cleanup --repos-config "${AIDEVOPS_REPOS_JSON:-${HOME}/.config/aidevops/repos.json}" \
		--output-root "${AIDEVOPS_WORKTREE_ARCHIVE_ROOT:-${HOME}/.aidevops/recovery/archives}" \
		--budget-seconds "$budget" 2>>"$LOGFILE"); then
		printf '[pulse-wrapper] Lifecycle registry cleanup unavailable; no fallback pass\n' >>"$LOGFILE"
		return 0
	fi
	retired=$(jq -er '.retired | numbers' <<<"$result") || return 0
	failed=$(jq -er '.failed | numbers' <<<"$result") || return 0
	held=$(jq -er '.held | numbers' <<<"$result") || return 0
	reconciled=$(jq -er '.reconciled | numbers' <<<"$result") || return 0
	archive_failed=$(jq -er '.archive_failed | numbers' <<<"$result") || return 0
	quarantined=$(jq -er '(.quarantined // 0) | numbers' <<<"$result") || quarantined=0
	# GH#42309: never-bound generations the pass closed on their own facts.
	never_bound=$(jq -er '(.never_bound_authorized // 0) | numbers' <<<"$result") || never_bound=0
	# GH#42463: rows reviewed, retirements queued, and queued ones left for the next pass.
	examined=$(jq -er '(.examined // 0) | numbers' <<<"$result") || examined=0
	queued=$(jq -er '(.retirement_queued // 0) | numbers' <<<"$result") || queued=0
	deferred=$(jq -er '(.retirement_deferred // 0) | numbers' <<<"$result") || deferred=0
	# GH#42174: holds past their per-reason TTL are reported, never removed.
	needs_attention=$(jq -er '(.needs_attention // 0) | numbers' <<<"$result") || needs_attention=0
	# The pass emits reason counts at most once per day.
	attention_reasons=$(jq -r '(.needs_attention_daily // {}) | to_entries
		| map("\(.key | gsub("[^A-Za-z0-9._:/-]"; "_"))=\(.value)") | join(",")' <<<"$result") || attention_reasons=""
	CLEANUP_WORKTREES_REMOVED_COUNT=$((CLEANUP_WORKTREES_REMOVED_COUNT + retired))
	# Keep the historical archived counter for verified WIP preservation.
	CLEANUP_WORKTREES_ARCHIVED_COUNT=$((CLEANUP_WORKTREES_ARCHIVED_COUNT + retired))
	CLEANUP_WORKTREES_ARCHIVE_FAILED_COUNT=$((CLEANUP_WORKTREES_ARCHIVE_FAILED_COUNT + archive_failed))
	_cleanup_log_diagnostics "$result" || return 0
	# GH#41931: the admission pass is the one that retires registry generations,
	# so its named holds must reach refused=/skip_reasons= too.
	_cleanup_note_refusals "$result" admission
	CLEANUP_WORKTREES_SKIPPED=0
	printf '[pulse-wrapper] Lifecycle cleanup: retired=%s failed=%s held=%s archive_failed=%s reconciled=%s quarantined=%s needs_attention=%s never_bound=%s examined=%s queued=%s deferred=%s\n' \
		"$retired" "$failed" "$held" "$archive_failed" "$reconciled" "$quarantined" "$needs_attention" "$never_bound" \
		"$examined" "$queued" "$deferred" >>"$LOGFILE"
	if [[ -n "$attention_reasons" ]]; then
		printf '[pulse-wrapper] Cleanup needs-attention: %s\n' "$attention_reasons" >>"$LOGFILE"
	fi
	return 0
}

# Retain the public pass orchestrator here for source-location contract checks.
cleanup_worktrees() {
	local cleanup_budget="${1:-120}"
	local state_dir="" python=""
	local registry_budget=0
	CLEANUP_WORKTREES_SKIPPED=1
	CLEANUP_WORKTREES_REMOVED_COUNT=0
	CLEANUP_WORKTREES_ARCHIVED_COUNT=0
	CLEANUP_WORKTREES_ARCHIVE_FAILED_COUNT=0
	CLEANUP_WORKTREES_REFUSAL_REASONS=""
	[[ "${AIDEVOPS_LIFECYCLE_DISABLED:-0}" != 1 ]] || return 0
	command -v jq >/dev/null 2>&1 || return 0
	python=$(type -P python3) || return 0
	# shellcheck source=./worker-lifecycle-state.sh
	source "${_PULSE_CLEANUP_SCRIPT_DIR}/worker-lifecycle-state.sh" || return 0
	state_dir=$(worker_lifecycle_state_dir) || return 0
	[[ -n "$state_dir" && -d "$state_dir" ]] || return 0
	[[ "$cleanup_budget" =~ ^[0-9]+$ && "$cleanup_budget" -ge 1 ]] || return 0
	registry_budget="$cleanup_budget"
	if ((registry_budget > 900)); then
		registry_budget=900
	fi
	# Single cleanup authority (GH#41956, GH#42505, GH#42621): the lifecycle
	# registry receives the full cleanup budget, followed by the detached trash
	# reaper for entries past their grace period (GH#42504).
	_cleanup_registry_worktrees "$state_dir" "$python" "$registry_budget"
	_cleanup_launch_trash_reaper "$python"
	return 0
}
