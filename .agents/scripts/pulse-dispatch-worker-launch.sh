#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-dispatch-worker-launch.sh — Worker launch orchestration, process spawning, and module loading.
#
# Extracted from pulse-dispatch-core.sh (GH#18832) to bring that file
# below the 2000-line simplification gate.
#
# This module is sourced by pulse-dispatch-core.sh. It loads focused prompt and
# gate modules and depends on worker-lifecycle-common.sh being sourced first.
#
# Functions in this module (in source order):
#   - _dlw_assign_and_label
#   - _dlw_setup_worker_log
#   (tier/model selection: pulse-dispatch-worker-model.sh)
#   (worktree pre-creation/reuse, seed base, precreate failure reporting and
#    path helpers: pulse-dispatch-worker-launch-worktree.sh, GH#41514;
#    opt-in warm worktree pool: pulse-dispatch-worker-launch-pool.sh, GH#41530)
#   (node_modules restore: pulse-dispatch-worker-deps.sh)
#   - _dlw_renew_prelaunch_lease
#   - _dlw_prewarm_opencode_db
#   - _dlw_prepare_opencode_db
#   - _dlw_exec_detached
#   (systemd helpers: pulse-dispatch-worker-systemd.sh)
#   - _dlw_spawn_early_exit_monitor
#   - _dlw_spawn_lifecycle_observer (t3055/GH#21870)
#   - _dlw_nohup_launch
#   - _dispatch_launch_worker

[[ -n "${_PULSE_DISPATCH_WORKER_LAUNCH_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_WORKER_LAUNCH_LOADED=1
readonly _DLW_STANDARD_TIER="standard"
readonly _DLW_UNKNOWN_VALUE="unknown"
readonly _DLW_SYSTEMD_BACKEND="systemd"

_DLW_SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
# shellcheck source=lib/descriptor-safe-log.sh
source "${_DLW_SCRIPT_DIR}/lib/descriptor-safe-log.sh"
if [[ -r "${_DLW_SCRIPT_DIR}/lib/version.sh" ]]; then
	# shellcheck source=lib/version.sh
	source "${_DLW_SCRIPT_DIR}/lib/version.sh"
fi
if [[ -r "${_DLW_SCRIPT_DIR}/gh-signature-helper-detect.sh" ]]; then
	# shellcheck source=gh-signature-helper-detect.sh
	source "${_DLW_SCRIPT_DIR}/gh-signature-helper-detect.sh"
fi
if [[ -r "${_DLW_SCRIPT_DIR}/sensitive-temp-helper.sh" ]]; then
	# shellcheck source=sensitive-temp-helper.sh
	source "${_DLW_SCRIPT_DIR}/sensitive-temp-helper.sh"
fi
# shellcheck source=pulse-dispatch-worker-prompt.sh
# shellcheck disable=SC1091  # _DLW_SCRIPT_DIR is resolved at runtime.
source "${_DLW_SCRIPT_DIR}/pulse-dispatch-worker-prompt.sh"
# shellcheck source=pulse-dispatch-worker-gates.sh
# shellcheck disable=SC1091  # _DLW_SCRIPT_DIR is resolved at runtime.
source "${_DLW_SCRIPT_DIR}/pulse-dispatch-worker-gates.sh"
# shellcheck source=pulse-dispatch-worker-systemd.sh
# shellcheck disable=SC1091  # _DLW_SCRIPT_DIR is resolved at runtime.
source "${_DLW_SCRIPT_DIR}/pulse-dispatch-worker-systemd.sh"
# shellcheck source=./pulse-dispatch-worker-launch-bundle.sh
# shellcheck disable=SC1091  # _DLW_SCRIPT_DIR is resolved at runtime.
source "${_DLW_SCRIPT_DIR}/pulse-dispatch-worker-launch-bundle.sh"
# shellcheck source=./pulse-dispatch-worker-model.sh
# shellcheck disable=SC1091  # _DLW_SCRIPT_DIR is resolved at runtime.
source "${_DLW_SCRIPT_DIR}/pulse-dispatch-worker-model.sh"
# shellcheck source=./pulse-dispatch-worker-deps.sh
# shellcheck disable=SC1091  # _DLW_SCRIPT_DIR is resolved at runtime.
source "${_DLW_SCRIPT_DIR}/pulse-dispatch-worker-deps.sh"
# shellcheck source=./pulse-dispatch-worker-launch-worktree.sh
# shellcheck disable=SC1091  # _DLW_SCRIPT_DIR is resolved at runtime.
source "${_DLW_SCRIPT_DIR}/pulse-dispatch-worker-launch-worktree.sh"
# shellcheck source=./pulse-dispatch-worker-launch-pool.sh
# shellcheck disable=SC1091  # _DLW_SCRIPT_DIR is resolved at runtime.
source "${_DLW_SCRIPT_DIR}/pulse-dispatch-worker-launch-pool.sh"
unset _DLW_SCRIPT_DIR
: "${AIDEVOPS_UNKNOWN_VERSION:=unknown}"
if [[ -z "${_DLW_ZERO_ATTEMPT_EVIDENCE_PATTERN+x}" ]]; then
	_DLW_ZERO_ATTEMPT_EVIDENCE_PATTERN='CLAIM_RELEASED reason=worker_worktree_live_owner|CLAIM_RELEASED reason=worker_worktree_continuation_[a-z_]+|CLAIM_RELEASED reason=worker_worktree_owner_concurrent_mutation'
fi
if [[ -z "${_DLW_ZERO_OUTPUT_EVIDENCE_PATTERN+x}" ]]; then
	# shellcheck disable=SC2016  # The backticks are literal review text matched in comments.
	_DLW_ZERO_OUTPUT_EVIDENCE_PATTERN="${_DLW_ZERO_ATTEMPT_EVIDENCE_PATTERN}"'|CLAIM_RELEASED reason=worker_noop_zero_output|worker_noop_zero_output|zero[- ]output|classified as `no_work`'
fi

_dlw_display_version_or_unknown() {
	local raw_version="$1"
	if declare -F aidevops_display_version >/dev/null 2>&1; then
		aidevops_display_version "$raw_version"
	else
		if [[ -n "$raw_version" && "$raw_version" != "$AIDEVOPS_UNKNOWN_VERSION" ]]; then
			printf 'v%s' "$raw_version"
		else
			printf '%s' "$AIDEVOPS_UNKNOWN_VERSION"
		fi
	fi
	return 0
}

#######################################
# Post-clearance worker launch for dispatch_with_dedup.
# Extracted from dispatch_with_dedup (t1999, Phase 12) to reduce the
# parent function to a thin orchestrator.
#
# Executes all post-clearance steps after _dispatch_dedup_check_layers
# has confirmed the issue is safe to dispatch:
#   - Issue edit: replace assignees, add status:queued + origin:worker
#   - Worker log file setup (per-issue temp log, GH#14483)
#   - Model/tier resolution (ordered healthy fallback, t1997)
#   - Verified issue conversation lock; linked PRs stay open for CI (t1894/t1934)
#   - Git pull to latest remote commit (GH#17584)
#   - Worktree pre-creation for the worker (5-8 tool call savings)
#   - Worker command construction + nohup launch (GH#17549)
#   - Stagger delay (SQLite contention, GH#17549)
#   - Dispatch ledger registration (tier telemetry)
#   - Deterministic dispatch comment (GH#15317)
#   - Claim comment audit trail retention (GH#17503)
#
# Arguments:
#    $1 - issue_number
#    $2 - repo_slug (owner/repo)
#    $3 - dispatch_title
#    $4 - issue_title
#    $5 - self_login (dispatching runner login)
#    $6 - repo_path (local path to the repo)
#    $7 - prompt (worker prompt string)
#    $8 - session_key
#    $9 - model_override (empty = auto-select via ordered healthy fallback)
#   $10 - issue_meta_json (pre-fetched JSON: number,title,state,labels,assignees)
#
# Dynamic scoping: reads/writes _claim_comment_id from the calling
# dispatch_with_dedup frame (set by check_dispatch_dedup, GH#15317).
# Do NOT declare local _claim_comment_id here — it must remain in the
# caller's scope so the value survives the function return.
#
# Exit codes:
#   0 - worker launched successfully
#   non-zero - launch failed (logged to LOGFILE)
#######################################
#######################################
# Atomically swap issue assignment to the dispatching runner and apply
# status labels for a queued worker (GH#17777, t2033).
#
# Previous behavior only added self (--add-assignee), leaving the original
# assignee (typically the issue creator) co-assigned. This created ambiguity
# about ownership and confused dedup layer 6 (is_assigned) when status:queued
# made passive owner assignments appear active.
#
# t2033: use set_issue_status to atomically clear sibling status:* labels.
# Before t2033, this call site added status:queued without removing
# status:available — #18444/#18454/#18455 accumulated both labels and
# broke t2008 stale-recovery tick counting.
#
# Arguments: issue_number, repo_slug, self_login, issue_meta_json
#######################################
_dlw_assign_and_label() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	local issue_meta_json="$4"

	# Preserve origin:* labels as immutable creation provenance. Worker claim is
	# represented by status:queued + assignee; origin:worker is only for issues
	# created by workers, not issues currently being handled by workers.
	local -a _extra_flags=(--add-assignee "$self_login"
	)
	local _prev_login
	while IFS= read -r _prev_login; do
		[[ -n "$_prev_login" && "$_prev_login" != "$self_login" ]] && _extra_flags+=(--remove-assignee "$_prev_login")
	done < <(printf '%s' "$issue_meta_json" | jq -r '.assignees[].login' 2>/dev/null)

	if ! set_issue_status "$issue_number" "$repo_slug" "queued" "${_extra_flags[@]}"; then
		echo "[dispatch_with_dedup] Failed to assign queued ownership for #${issue_number} in ${repo_slug}; aborting before lock/worktree/spawn" >>"$LOGFILE"
		return 1
	fi
	return 0
}

#######################################
# Re-read live ownership immediately before queued assignment. The earlier
# claim-consensus guard cannot protect the worktree-precreation interval from
# an interactive takeover, so this fence must remain adjacent to assignment.
# Arguments: issue number, repo slug, dispatching runner login
#######################################
_dlw_final_assignment_guard() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	_DLW_FENCE_FAILURE_REASON=""
	_dlw_live_issue_open_guard "$issue_number" "$repo_slug" "$self_login" || return 1
	local claim_helper="${SCRIPT_DIR}/dispatch-claim-helper.sh"
	if [[ ! -x "$claim_helper" ]]; then
		echo "[dispatch_with_dedup] Final ownership fence unavailable for #${issue_number} in ${repo_slug}: ${claim_helper}" >>"$LOGFILE"
		return 1
	fi

	local guard_output=""
	local guard_rc=0
	# GH#41344: hard sub-deadline. The helper reads the whole comment thread, so
	# a hang here used to hold the dispatch slot until the 600 s per-candidate
	# watchdog killed it without a reason. The cost gate is skipped only when the
	# dedup pipeline's launch path already passed it for this claim; direct
	# _dispatch_launch_worker callers keep it (see cmd_guard_ownership).
	local skip_cost_budget=0
	[[ "${_DLW_DEDUP_COST_GATE_PASSED:-0}" == "1" ]] && skip_cost_budget=1
	guard_output=$(_dlw_run_bounded_stage "$issue_number" "$repo_slug" "final_fence_helper" \
		"${AIDEVOPS_DISPATCH_FENCE_TIMEOUT_SECONDS:-120}" \
		env DISPATCH_GUARD_SKIP_COST_BUDGET="$skip_cost_budget" \
		"$claim_helper" guard-ownership "$issue_number" "$repo_slug" "$self_login" 2>&1) || guard_rc=$?
	if [[ "$guard_rc" -eq 0 ]]; then
		return 0
	fi
	if [[ "$guard_rc" -eq "$_DLW_STAGE_TIMEOUT_RC" ]]; then
		_DLW_FENCE_FAILURE_REASON="final_ownership_fence_timeout"
	fi
	echo "[dispatch_with_dedup] Final ownership fence blocked #${issue_number} in ${repo_slug} before assignment (rc=${guard_rc}): ${guard_output}" >>"$LOGFILE"
	return 1
}

# A claim can win just before closure. Never publish queued ownership or spawn
# from a stale OPEN snapshot; remove only this runner's assignment on closure.
_dlw_live_issue_open_guard() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	local state=""
	state=$(gh api "repos/${repo_slug}/issues/${issue_number}" --jq '.state' 2>/dev/null) || return 1
	case "$state" in
	open) return 0 ;;
	closed)
		set_issue_status "$issue_number" "$repo_slug" "done" --remove-assignee "$self_login" || return 1
		unlock_issue_after_worker "$issue_number" "$repo_slug" || true
		print_info "Skipped closed issue #${issue_number} before worker launch"
		;;
	esac
	return 1
}

_dlw_lock_prelaunch_issue() {
	local issue_number="$1" repo_slug="$2" started_ns=""
	# Freeze instructions before ownership publication, only within the budget
	# plus the publication reserve (GH#35602): never lock what cannot spawn.
	_dlw_prelaunch_budget_available "$issue_number" "$repo_slug" publication || return $?
	started_ns=$(_ds_now_ns)
	if ! lock_issue_for_worker "$issue_number" "$repo_slug"; then
		_ds_record "$issue_number" "$repo_slug" "lock_issue" "$started_ns"
		# GH#34057: keep the low-cardinality stage reason unchanged and add the
		# allowlisted cause separately; the deny decision is unaffected.
		local lock_cause=""
		if declare -F conversation_lock_failure_summary >/dev/null 2>&1; then
			lock_cause=$(conversation_lock_failure_summary) || lock_cause=""
		fi
		[[ -n "$lock_cause" ]] || lock_cause="cause=unclassified detail=none mutation=unclassified"
		aidevops_log_line "[dispatch_worker_launch] WARN conversation lock failed issue=${issue_number} repo=${repo_slug} ${lock_cause}"
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "conversation_lock_failed" 2
		return $?
	fi
	_ds_record "$issue_number" "$repo_slug" "lock_issue" "$started_ns"
	return 0
}

_dlw_publish_queued_ownership() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	local issue_meta_json="$4"
	local guard_started_ns="" guard_stage="final_ownership_fence"
	guard_started_ns=$(_ds_now_ns)
	_DLW_FENCE_FAILURE_REASON=""
	if ! _dlw_final_assignment_guard "$issue_number" "$repo_slug" "$self_login"; then
		_ds_record "$issue_number" "$repo_slug" "$guard_stage" "$guard_started_ns"
		# GH#41344: a missed fence deadline gets its own reason; every other
		# fence refusal keeps the established low-cardinality stage reason.
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "${_DLW_FENCE_FAILURE_REASON:-$guard_stage}" 2
		return $?
	fi
	_ds_record "$issue_number" "$repo_slug" "$guard_stage" "$guard_started_ns"
	# GH#35602: publish only when the remaining budget still reaches spawn.
	_dlw_prelaunch_budget_available "$issue_number" "$repo_slug" publication || return $?

	local assignment_started_ns=""
	assignment_started_ns=$(_ds_now_ns)
	if ! _dlw_assign_and_label "$issue_number" "$repo_slug" "$self_login" "$issue_meta_json"; then
		_ds_record "$issue_number" "$repo_slug" "assign_and_label" "$assignment_started_ns"
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "assignment_failed" 2
		return $?
	fi
	_ds_record "$issue_number" "$repo_slug" "assign_and_label" "$assignment_started_ns"
	return 0
}

#######################################
# Create per-issue worker log files with a shared fallback symlink (GH#14483).
# The primary log is namespaced by repo_slug + issue_number; the fallback is
# a plain `pulse-{issue}.log` symlink in the same per-user pulse temp dir.
# Creates only the log and symlink; stale-temp sweeps run per cycle (GH#41202).
#
# Arguments: repo_slug, issue_number
# Stdout: absolute path to the primary worker log
#######################################
_dlw_setup_worker_log() {
	local repo_slug="$1"
	local issue_number="$2"
	local worker_log="" worker_log_fallback=""
	# GH#41202: no temp sweeps here. Parallel launch candidates each ran the
	# unbounded global sweeps and one hang stalled the whole dispatch round.
	# aidevops_pulse_tmp_cleanup_throttled runs once per pulse cycle instead.
	worker_log=$(aidevops_pulse_worker_log_path "$repo_slug" "$issue_number") || return 1
	worker_log_fallback=$(aidevops_pulse_worker_log_fallback_path "$issue_number") || return 1
	rm -f "$worker_log" "$worker_log_fallback"
	: >"$worker_log"
	ln -s "$worker_log" "$worker_log_fallback" 2>/dev/null || true
	printf '%s\n' "$worker_log"
	return 0
}

_dlw_append_lifecycle_log() {
	local worker_log="$1"
	local attempt_id="$2"
	local message="$3"
	local timestamp=""
	[[ "$attempt_id" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$ ]] || attempt_id="$_DLW_UNKNOWN_VALUE"
	timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf '%s' "$_DLW_UNKNOWN_VALUE")
	printf '[lifecycle] %s ts=%s attempt_id=%s\n' \
		"$message" "$timestamp" "$attempt_id" >>"$worker_log"
	return 0
}

#######################################
# Pre-warm OpenCode DB to trigger migration + skill-dedup BEFORE nohup
# launch (t2758). Per-worker DB isolation (GH#17549) means each worker
# hits cold-start fresh — every isolated DB must run the one-time SQLite
# migration + 12-skill-dedup on first opencode invocation. That takes
# 10-20s and creates a vulnerability window where signals can kill the
# worker before a session is created. Running opencode --version against
# the pre-created isolated dir completes migration outside the timed
# dispatch window. The pre-warmed dir is passed to headless-runtime-helper.sh
# via AIDEVOPS_WORKER_PREWARM_DIR so it is reused instead of a fresh mktemp.
# Warm-up failure is non-fatal: dispatch continues unmodified (headless-
# runtime-helper.sh falls back to its normal mktemp path).
#
# Sets module-level global:
#   _DLW_PREWARM_DIR — absolute path on success, empty on failure/skip
#
# Arguments: worker_log (path to append lifecycle messages)
#######################################
_dlw_prewarm_opencode_db() {
	local worker_log="$1"
	local attempt_id="${2:-$_DLW_UNKNOWN_VALUE}"
	_DLW_PREWARM_DIR=""

	command -v opencode >/dev/null 2>&1 || return 0

	# GH#43590: prefer sensitive-temp-helper.sh so the prewarm dir gets a
	# physical 0700 path (matching _cleanup_headless_runtime_temp_paths and
	# opencode_archive_policy.owned without /var or /tmp symlink drift).
	if declare -F aidevops_sensitive_temp_create_dir >/dev/null 2>&1; then
		_DLW_PREWARM_DIR=$(aidevops_sensitive_temp_create_dir "headless-prewarm" 2>/dev/null) || _DLW_PREWARM_DIR=""
	fi
	if [[ -z "$_DLW_PREWARM_DIR" ]]; then
		_DLW_PREWARM_DIR=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/aidevops-worker-auth.XXXXXX") || {
			_DLW_PREWARM_DIR=""
			return 0
		}
	fi
	(umask 077 && mkdir -p "${_DLW_PREWARM_DIR}/opencode")
	{
		_dlw_append_lifecycle_log "$worker_log" "$attempt_id" "opencode_warm_start pid=$$"
		if (umask 077 && XDG_DATA_HOME="$_DLW_PREWARM_DIR" timeout "${OPENCODE_PREWARM_TIMEOUT_SECONDS:-90}" opencode --version >/dev/null 2>&1); then
			_dlw_append_lifecycle_log "$worker_log" "$attempt_id" "opencode_warm_done pid=$$"
		else
			_dlw_append_lifecycle_log "$worker_log" "$attempt_id" "WARN opencode warm-up failed or timed out — fallback to cold-start pid=$$"
			rm -rf "$_DLW_PREWARM_DIR" 2>/dev/null || true
			_DLW_PREWARM_DIR=""
		fi
	} 2>&1
	return 0
}

#######################################
# p90 (seconds, rounded up) of recent successful prelaunch durations from the
# dispatch stage log. One launch = the sum of dedup.precreate_worktree,
# dedup.final_spawn_gates, dedup.final_ownership_fence, dedup.assign_and_label
# and dedup.worker_spawn sharing issue, cycle and dispatcher pid; a launch
# counts only once all five completed (it reached spawn). This is the direct
# sum, not worker_launch_total minus earlier stages, because the stages that
# precede begin_prelaunch are not separately attributable in that total.
# Reads only the log tail and keeps the newest 200 samples (the
# _dispatch_ceremony_reserve_seconds pattern). Prints nothing when no sample.
#######################################
_dlw_prelaunch_observed_p90_seconds() {
	local stages_log="${AIDEVOPS_DISPATCH_STAGES_LOG:-${HOME}/.aidevops/logs/dispatch-stages.tsv}" p90=""
	# The last entry is the spawn stage that completes a launch sample.
	local launch_stages="dedup.precreate_worktree dedup.final_spawn_gates dedup.final_ownership_fence dedup.assign_and_label dedup.worker_spawn"
	[[ -f "$stages_log" && ! -L "$stages_log" ]] || return 0
	p90=$(tail -n 40000 "$stages_log" 2>/dev/null | awk -F'\t' -v launch_stages="$launch_stages" '
		BEGIN {stage_count = split(launch_stages, order, " "); for (i = 1; i <= stage_count; i++) wanted[order[i]] = 1}
		{
			count = split($0, f, "\t")
			if (!(f[6] == "complete" || count == 5) || !(f[4] in wanted) || f[5] !~ /^[0-9]+$/) next
			key = f[2] SUBSEP f[8] SUBSEP f[9]
			val[key, f[4]] = f[5]
			if (f[4] != order[stage_count]) next
			total = 0; complete = 1
			for (i = 1; i <= stage_count; i++) {
				if (!((key, order[i]) in val)) complete = 0
				else total += val[key, order[i]]
				delete val[key, order[i]]
			}
			if (complete) samples[n++ % 200] = total
		}
		END { for (i in samples) print samples[i] }' | sort -n | awk '{a[NR] = $0} END {if (NR) {p = int((NR * 9 + 9) / 10); print int((a[p] + 999) / 1000)}}') || p90=""
	[[ "$p90" =~ ^[1-9][0-9]{0,5}$ ]] && printf '%s\n' "$p90"
	return 0
}

#######################################
# Initial prelaunch budget (seconds). An explicit
# AIDEVOPS_DISPATCH_PRELAUNCH_BUDGET_SECONDS keeps its exact historical
# meaning (valid 1-999, otherwise 300). Without it, max(300, ceil(p90 * 1.25))
# of observed prelaunch durations, capped by
# AIDEVOPS_DISPATCH_PRELAUNCH_BUDGET_MAX_SECONDS (default 600; the cap bounds
# growth only and never lowers the 300 s base) and by what remains of the
# per-candidate watchdog (PULSE_STAGE_DEADLINE_EPOCH, less a 15 s margin so
# the watchdog cannot kill a spawn in progress). No samples: 300.
#######################################
_dlw_prelaunch_budget_seconds() {
	local base=300 explicit="${AIDEVOPS_DISPATCH_PRELAUNCH_BUDGET_SECONDS:-}"
	local cap="${AIDEVOPS_DISPATCH_PRELAUNCH_BUDGET_MAX_SECONDS:-600}"
	local p90="" budget="$base" watchdog_left=0 now=""
	if [[ -n "$explicit" ]]; then
		[[ "$explicit" =~ ^[1-9][0-9]{0,2}$ ]] || explicit=$base
		printf '%s\n' "$explicit"
		return 0
	fi
	[[ "$cap" =~ ^[1-9][0-9]{0,2}$ ]] || cap=600
	p90=$(_dlw_prelaunch_observed_p90_seconds) || p90=""
	if [[ "$p90" =~ ^[1-9][0-9]*$ ]]; then
		budget=$(((p90 * 5 + 3) / 4))
		((budget <= cap)) || budget=$cap
		if [[ "${PULSE_STAGE_DEADLINE_EPOCH:-}" =~ ^[1-9][0-9]*$ ]]; then
			now=$(date +%s 2>/dev/null) || now=""
			if [[ "$now" =~ ^[1-9][0-9]*$ ]]; then
				watchdog_left=$((PULSE_STAGE_DEADLINE_EPOCH - now - 15))
				((budget <= watchdog_left)) || budget=$watchdog_left
			fi
		fi
		((budget >= base)) || budget=$base
	fi
	printf '%s\n' "$budget"
	return 0
}

_dlw_begin_prelaunch() {
	local issue_number="$1" repo_slug="$2" session_key="$3" worker_log="$4"
	local budget=""
	budget=$(_dlw_prelaunch_budget_seconds) || budget=300
	[[ "$budget" =~ ^[1-9][0-9]{0,2}$ ]] || budget=300
	# These locals belong to _dispatch_launch_worker and survive command
	# substitutions used by warm-up/spawn. Never slide the preparation deadline.
	prelaunch_deadline=$((SECONDS + budget))
	attempt_id=$(aidevops_generate_execution_id "attempt")
	attempt_started_at=$(_worker_attempt_start_marker)
	if ! _dlw_renew_prelaunch_lease "$issue_number" "$repo_slug" "$session_key" "$worker_log" "$attempt_id"; then
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "prelaunch_lease_failed" 2
		return $?
	fi
	return 0
}

# _dlw_prelaunch_budget_available (stage-boundary/publication-reserve check)
# lives in pulse-dispatch-worker-gates.sh beside _dlw_pre_runtime_failure.

#######################################
# Extract the allowlisted denial reason emitted by
# `dispatch-claim-helper.sh transition` (GH#34057). Only the exact marker line
# is trusted, and only a known reason is returned; anything else, including
# missing or tampered output, maps to "unclassified". Never echo the input.
# Arguments: captured helper stderr
#######################################
_dlw_lease_transition_reason() {
	local captured="$1"
	local line="" reason="unclassified"
	while IFS= read -r line; do
		if [[ "$line" =~ ^DISPATCH_LEASE_TRANSITION_DENIED\ reason=([a-z_]+)$ ]]; then
			reason="${BASH_REMATCH[1]}"
		fi
	done <<<"$captured"
	case "$reason" in
	invalid_phase | invalid_arguments | identity_unavailable | claims_unavailable | \
		lease_unmatched | claim_malformed | owner_mismatch | device_mismatch | \
		session_mismatch | phase_disallowed | mutation_failed) ;;
	*) reason="unclassified" ;;
	esac
	printf '%s\n' "$reason"
	return 0
}

#######################################
# Protect the complete bounded preparation interval before worktree/API work,
# then recheck before OpenCode warm-up. The worker renews after process start.
# Remaining preparation time decreases; retries cannot slide that deadline.
# Arguments: issue_number repo_slug session_key worker_log
#######################################
_dlw_renew_prelaunch_lease() {
	local issue_number="$1"
	local repo_slug="$2"
	local session_key="$3"
	local worker_log="$4"
	local attempt_id="${5:-$_DLW_UNKNOWN_VALUE}"
	local prewarm_timeout="${OPENCODE_PREWARM_TIMEOUT_SECONDS:-90}"
	local lease_ttl="${AIDEVOPS_DISPATCH_PREWARM_LEASE_TTL:-}"
	local claim_rc=0 claim_stderr="" claim_reason=""

	if [[ -z "${_claim_lease_token:-}" ]]; then
		return 0
	fi
	[[ "$prewarm_timeout" =~ ^[0-9]+$ ]] || prewarm_timeout=90
	[[ "$lease_ttl" =~ ^[0-9]+$ ]] || lease_ttl=$((prewarm_timeout + 60))
	if [[ "${prelaunch_deadline:-0}" -gt 0 ]]; then
		local remaining=$((prelaunch_deadline - SECONDS))
		if [[ "$remaining" -le 0 ]]; then
			_dlw_prelaunch_budget_available "$issue_number" "$repo_slug" || return 1
			return 1
		fi
		lease_ttl=$((lease_ttl + remaining))
		# Pin the wall-clock request once. SECONDS still bounds preparation,
		# but neither rounding nor a slow claim read should slide expiry.
		if [[ -z "${prelaunch_expiry:-}" ]]; then
			prelaunch_expiry=$(($(date +%s) + lease_ttl))
		fi
	fi

	_dlw_append_lifecycle_log "$worker_log" "$attempt_id" \
		"dispatcher_prelaunch_lease_renew_start session=${session_key} pid=$$"
	# GH#43957: record UTC boundary before posting a prelaunch lease so an
	# immediate pre-launch abort can delete any matching lease comment too.
	if [[ -z "${_dlw_prelaunch_lease_started_utc:-}" ]]; then
		_dlw_prelaunch_lease_started_utc=$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || true)
	fi
	# Capture helper stderr in memory only (stdout stays discarded) so the
	# allowlisted denial reason can be attributed; raw text is never logged.
	# GH#41344: the transition re-reads the claim thread, so it is bounded by the
	# remaining prelaunch budget; a hang surfaces as helper_rc=124 reason=helper_timeout.
	claim_stderr=$(_dlw_run_bounded_stage "$issue_number" "$repo_slug" "prelaunch_lease_helper" \
		"${AIDEVOPS_DISPATCH_LEASE_TIMEOUT_SECONDS:-90}" \
		env AIDEVOPS_DEVICE_ID="${_claim_lease_device:-${AIDEVOPS_DEVICE_ID:-}}" \
		AIDEVOPS_ATTEMPT_ID="$attempt_id" \
		AIDEVOPS_PRELAUNCH_EXPIRY_CAP="${prelaunch_expiry:-}" \
		"${SCRIPT_DIR}/dispatch-claim-helper.sh" transition prelaunch "$issue_number" \
		"$repo_slug" "$_claim_lease_token" "$session_key" "$lease_ttl" \
		2>&1 >/dev/null) || claim_rc=$?
	if [[ "$claim_rc" -ne 0 ]]; then
		claim_reason=$(_dlw_lease_transition_reason "$claim_stderr")
		[[ "$claim_rc" -ne "$_DLW_STAGE_TIMEOUT_RC" ]] || claim_reason="helper_timeout"
		claim_stderr=""
		_dlw_append_lifecycle_log "$worker_log" "$attempt_id" \
			"WARN dispatcher prelaunch lease renewal failed before OpenCode warm-up issue=${issue_number} repo=${repo_slug} session=${session_key} helper_rc=${claim_rc} reason=${claim_reason} pid=$$"
		aidevops_log_line "[dispatch_worker_launch] WARN prelaunch lease renewal failed issue=${issue_number} repo=${repo_slug} session=${session_key} helper_rc=${claim_rc} reason=${claim_reason}"
		return 1
	fi
	claim_stderr=""
	_dlw_append_lifecycle_log "$worker_log" "$attempt_id" \
		"dispatcher_prelaunch_lease_renew_done session=${session_key} pid=$$"
	return 0
}

_dlw_prepare_opencode_db() {
	local issue_number="$1"
	local repo_slug="$2"
	local session_key="$3"
	local worker_log="$4"
	local attempt_id="${5:-$_DLW_UNKNOWN_VALUE}"

	_dlw_renew_prelaunch_lease "$issue_number" "$repo_slug" "$session_key" "$worker_log" "$attempt_id" || return 1
	_dlw_prewarm_opencode_db "$worker_log" "$attempt_id"
	return 0
}

#######################################
# Print the worker's settled PGID (GH#39194). `setsid cmd &` forks first and
# calls setsid() only after exec, so an immediate read returns the pulse PGID.
# Re-read up to 25 x 0.02s until PGID == PID; empty output = child exited.
# Pattern: sandbox-exec-helper.sh _sandbox_await_child_pgid (GH#38858).
# Arguments: $1 - worker PID
# Stdout: last PGID read (empty if the process is gone)
#######################################
_dlw_await_worker_pgid() {
	local aw_pid="$1"
	local aw_attempt=0 aw_pgid=""

	while ((aw_attempt < 25)); do
		aw_pgid=$(ps -o pgid= -p "$aw_pid" 2>/dev/null | tr -d ' ')
		[[ -n "$aw_pgid" && "$aw_pgid" != "$aw_pid" ]] || break
		sleep 0.02
		aw_attempt=$((aw_attempt + 1))
	done
	printf '%s' "$aw_pgid"
	return 0
}

# Execute a worker command via the selected systemd or detached backend,
# detaching it from the pulse's process group (t2757) and, on
# systemd, from the pulse oneshot cgroup (GH#23073). Without this, workers
# either die with the pulse cgroup or survive as ambiguous leftover children.
# Selection and failure contract: reference/pulse-runtime-contracts.md.
#
# macOS ships /usr/bin/setsid on recent versions (12+). Older macOS or
# systems without setsid fall back to nohup-only with a log warning.
#
# Arguments:
#   $1 - worker_log (path for stdout/stderr redirection)
#   $2 - issue_number (for log messages)
#   $3... - the worker command to execute
# Stdout: worker PID
_dlw_exec_detached() {
	local worker_log="$1"
	local issue_number="$2"
	shift 2
	local -a worker_command=(
		env
		AIDEVOPS_GH_PR_LIST_CACHE_DISABLE=1
		PULSE_PR_LIST_PROVIDER_CACHE_DISABLE=1
		"$@"
	)
	local observer_attempt_id=""
	local worker_command_part=""
	for worker_command_part in "${worker_command[@]}"; do
		case "$worker_command_part" in
		AIDEVOPS_ATTEMPT_ID=*) observer_attempt_id="${worker_command_part#*=}" ;;
		esac
	done
	# GH#26241: do not blanket-disable AIDEVOPS_GH_PR_VIEW_CACHE for workers.
	# Pulse now uses a stable TTL-scoped PR view cache, and mutation-sensitive
	# merge/update paths set AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 at the individual
	# read site. Keeping worker PR-view reads cacheable avoids a cold-cache burst
	# from every detached worker while preserving fresh reads where correctness
	# requires bypassing cache.

	# t2814 (Phase 3, fix #3): Close inherited file descriptors >2 before
	# exec to prevent FD leak from the pulse parent into the worker. The
	# pulse accumulates FDs over its lifetime (gh API curl handles, log
	# files, sqlite handles, temp files) and without explicit closure the
	# worker inherits all of them. Suspected (but unconfirmed) cause of
	# `EMFILE` early-exit cluster on long-running pulse instances. Cheap
	# insurance — `N>&-` is a no-op when FD N is not open.
	#
	# Bash 3.2 compatible: explicit numeric FDs (no `{fd}>&-` syntax which
	# requires bash 4+). Covers FDs 3-9 which is the practical range a
	# parent shell + sourced helpers would have inherited via redirections,
	# `exec` re-opens, or `coproc`. Higher FDs (10+) are rare in this
	# codebase and can be added if measurement justifies it.

	local worker_pid backend=""
	backend=$(_dlw_select_worker_backend) || return 1
	if [[ "$backend" == "$_DLW_SYSTEMD_BACKEND" ]]; then
		worker_pid=$(_dlw_launch_systemd_worker "$worker_log" "$issue_number" "${worker_command[@]}") || return 1
	fi

	if [[ -z "${worker_pid:-}" ]] && command -v setsid >/dev/null 2>&1; then
		setsid nohup "${worker_command[@]}" </dev/null >>"$worker_log" 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
		worker_pid="$!"
		# Log the settled PGID (GH#39194): an immediate read races setsid().
		local worker_pgid="" pulse_pgid=""
		worker_pgid=$(_dlw_await_worker_pgid "$worker_pid")
		pulse_pgid=$(ps -o pgid= -p "$$" 2>/dev/null | tr -d ' ')
		[[ -n "$pulse_pgid" ]] || pulse_pgid="$_DLW_UNKNOWN_VALUE"
		if [[ -z "$worker_pgid" ]]; then
			echo "[dispatch_worker_launch] Issue #${issue_number}: worker PID=$worker_pid exited before PGID could be read (pulse PGID=$pulse_pgid)" >>"$LOGFILE"
		elif [[ "$worker_pgid" == "$worker_pid" ]]; then
			echo "[dispatch_worker_launch] Issue #${issue_number}: worker PID=$worker_pid PGID=$worker_pgid (setsid detached from pulse PGID=$pulse_pgid; FDs 3-9 closed for t2814)" >>"$LOGFILE"
		else
			echo "[dispatch_worker_launch] WARN: Issue #${issue_number}: worker PID=$worker_pid still in PGID=$worker_pgid (pulse PGID=$pulse_pgid) after setsid; isolation unconfirmed (GH#21102)" >>"$LOGFILE"
		fi
	elif [[ -z "${worker_pid:-}" ]]; then
		echo "[dispatch_worker_launch] ERROR: setsid missing — worker isolation broken; worker shares pulse PGID and will be killed on next pulse restart. Run: aidevops update (GH#21102)" >>"$LOGFILE"
		nohup "${worker_command[@]}" </dev/null >>"$worker_log" 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
		worker_pid="$!"
	fi

	# t2814 (Phase 3, fix #2): Spawn-time exit monitoring. Fork a tiny
	# background watcher that polls the nohup'd PID for the first
	# DLW_EARLY_EXIT_WINDOW_SECONDS (default 20s) and, on early death,
	# appends a marker line to the worker log so the recovery path
	# (pulse-cleanup.sh:_post_launch_recovery_claim_released) can include
	# it in the CLAIM_RELEASED audit trail.
	#
	# The pulse subshell that called us exits long before the worker does
	# in the success case, so we cannot `wait` on the PID synchronously.
	# Instead, we fork-and-forget — the watcher itself uses setsid+nohup
	# so it survives pulse exit and self-terminates after the window
	# regardless of worker outcome.
	#
	# Cheap: 5-iteration polling loop with `sleep 4` (~20s wall, near-zero
	# CPU). Bounded: never runs longer than the window. Idempotent: just
	# appends a marker; no global state.
	_dlw_spawn_early_exit_monitor "$worker_pid" "$worker_log" "$issue_number"

	# t3055/GH#21870: Spawn the parent-side lifecycle observer that polls the
	# detached worker PID until it terminates and emits a
	# `[lifecycle] worker_exited pid=N wait_status=M` line to the pulse log.
	# This is independent of the worker's own emit path (which lives in
	# headless-runtime-helper.sh::_invoke_opencode and only fires on
	# graceful, post-`wait` exits). The observer is the safety net for
	# every other termination mode (early exec failure, SIGKILL/OOM,
	# setsid-detached vanishing, watchdog kill before child trap installs).
	_dlw_spawn_lifecycle_observer "$worker_pid" "$issue_number" "$LOGFILE" "$observer_attempt_id"

	printf '%s\n' "$worker_pid"
	return 0
}

# t2814 (Phase 3, fix #2): Background watcher that detects worker early-exit
# during the spawn window and writes a diagnostic marker to the worker log.
#
# Without this, the only signal that a worker died at startup is the
# absence of a process when `check_worker_launch` polls 15-20s later — at
# which point the exit code is reaped by init and lost. The marker bridges
# the diagnostic gap so the launch-recovery path can attribute the failure.
#
# Args:
#   $1 - worker_pid (PID returned by setsid/nohup launch)
#   $2 - worker_log (log file path; marker is appended here)
#   $3 - issue_number (for log message context)
# Side effects:
#   - Forks a detached `bash -c` subshell that runs for up to
#     ${DLW_EARLY_EXIT_WINDOW_SECONDS:-20} seconds.
#   - On early death, appends a `[t2814:early_exit]` line to worker_log.
# Returns: 0 always.
_dlw_spawn_early_exit_monitor() {
	local worker_pid="$1"
	local worker_log="$2"
	local issue_number="$3"
	local window="${DLW_EARLY_EXIT_WINDOW_SECONDS:-20}"
	local poll_interval="${DLW_EARLY_EXIT_POLL_SECONDS:-4}"

	# Defensive: skip if PID is not numeric (caller bug or test fixture)
	if [[ ! "$worker_pid" =~ ^[0-9]+$ ]]; then
		return 0
	fi

	# The monitor runs in its own detached process so it outlives the
	# pulse dispatch subshell. We pass argv via positional params to
	# avoid quoting hell with the inner bash -c body.
	local monitor_script
	# SC2016: variable expansion is intentional inside the inner `bash -c`
	# body, not in the outer shell. Single quotes are required so $1..$5
	# refer to the positional params passed to bash, not to this function.
	# The inner body wraps the params in `local` declarations inside a
	# helper function — this satisfies the pre-commit positional-parameter
	# linter (line 217 of pre-commit-hook.sh skips `local var=$N` lines)
	# and keeps the body resilient to argv-shift refactors.
	# shellcheck disable=SC2016
	monitor_script='
		_dlw_monitor_body() {
			local pid="$1" log="$2" issue="$3" window="$4" interval="$5"
			local elapsed=0 ts=""
			while [[ "$elapsed" -lt "$window" ]]; do
				if ! kill -0 "$pid" 2>/dev/null; then
					ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
					printf "[t2814:early_exit] worker PID %s for issue #%s exited within %ss spawn window at %s\n" "$pid" "$issue" "$elapsed" "$ts" >>"$log" 2>/dev/null || true
					return 0
				fi
				sleep "$interval"
				elapsed=$((elapsed + interval))
			done
			return 0
		}
		_dlw_monitor_body "$@"
	'

	if _dlw_systemd_user_service_available; then
		# GH#41772: auxiliary launcher skips the managed-worktree path and logs failures.
		_dlw_exec_systemd_auxiliary_service "aidevops-worker-monitor" "$issue_number" \
			bash -c "$monitor_script" _dlw_monitor \
			"$worker_pid" "$worker_log" "$issue_number" \
			"$window" "$poll_interval" && return 0
	fi

	if command -v setsid >/dev/null 2>&1; then
		setsid nohup bash -c "$monitor_script" _dlw_monitor \
			"$worker_pid" "$worker_log" "$issue_number" \
			"$window" "$poll_interval" \
			</dev/null >/dev/null 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
	else
		nohup bash -c "$monitor_script" _dlw_monitor \
			"$worker_pid" "$worker_log" "$issue_number" \
			"$window" "$poll_interval" \
			</dev/null >/dev/null 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
	fi
	# Disown so any pulse parent shell EXIT trap that targets backgrounded
	# jobs cannot reach the monitor. setsid already detaches the PGID.
	disown 2>/dev/null || true
	return 0
}

# t3055 / GH#21870: Parent-side lifecycle observer for detached workers.
#
# Bug background: `_dlw_exec_detached` launches the worker via
# `setsid nohup ... &`, captures the PID, and the calling pulse process
# returns long before the worker terminates. The worker's OWN exit-line
# emit lives in `headless-runtime-helper.sh::_invoke_opencode` after the
# `wait "$worker_pid"` call, but only fires when the worker's wrapper
# script reaches that point. Workers that die earlier — exec failure,
# SIGKILL/OOM, immediate setsid death, watchdog kill before the
# wrapper's trap is installed — vanish without a `worker_exited` line,
# breaking post-mortem (canonical: PID 88900 on 2026-04-29 ~18:37Z).
#
# Fix: spawn a tiny detached watcher (mirrors _dlw_spawn_early_exit_monitor)
# that polls the worker PID and, the moment `kill -0` returns false,
# appends a `[lifecycle] worker_exited pid=N wait_status=M` line to the
# pulse log. The observer is the SAFETY NET — if the worker also emits
# its own line (the happy path), pulse.log will carry both, but `gap` in
# the empirical baseline check stays near zero either way.
#
# Why polling and not `wait`: the observer is forked from a setsid'd
# pulse subshell that exits immediately; it has no parent-child
# reaping relationship with the worker (different PGID). `wait` would
# return -1/ECHILD instantly. `kill -0` only checks process existence.
#
# Why no precise wait_status: a non-parent process cannot reap exit
# codes via `waitpid`. We emit `wait_status=unknown` on observer-side
# detection. The worker's own emit (when reached) carries the real
# status. The signal — that the worker died — is the value here.
#
# GH#41772: on systemd the observer must outlive the oneshot pulse cycle, so
# it runs in its own unit via _dlw_exec_systemd_auxiliary_service, which never
# inherits the worker's managed-worktree reserve/bind-exec path.
#
# Bounded lifetime: the observer self-terminates after
# DLW_LIFECYCLE_OBSERVER_MAX_SECONDS (default 6h, matches
# HEADLESS_SANDBOX_TIMEOUT ceiling) so it cannot leak forever if the
# PID becomes irreapable.
#
# Args:
#   $1 - worker_pid (PID returned by setsid/nohup launch)
#   $2 - issue_number (for log message context)
#   $3 - logfile (absolute path; line is appended here — typically pulse.log)
#   $4 - canonical attempt_id (optional for compatibility)
# Returns: 0 always.
_dlw_spawn_lifecycle_observer() {
	local worker_pid="$1"
	local issue_number="$2"
	local logfile="$3"
	local attempt_id="${4:-$_DLW_UNKNOWN_VALUE}"
	local max_seconds="${DLW_LIFECYCLE_OBSERVER_MAX_SECONDS:-21600}"
	local poll_interval="${DLW_LIFECYCLE_OBSERVER_POLL_SECONDS:-5}"
	local refill_configured=0
	local refill_enabled=0
	local refill_helper=""
	local refill_trigger=""
	local refill_wrapper=""
	if [[ -n "${AIDEVOPS_PULSE_EVENT_REFILL_ENABLED+x}" ]]; then
		refill_configured=1
		refill_enabled="$AIDEVOPS_PULSE_EVENT_REFILL_ENABLED"
		refill_helper="${PULSE_EVENT_REFILL_HELPER:-${BASH_SOURCE[0]%/*}/pulse-event-refill.sh}"
		refill_trigger="${PULSE_EVENT_REFILL_TRIGGER_FILE:-${HOME}/.aidevops/cache/pulse-event-refill.trigger}"
		refill_wrapper="${PULSE_EVENT_REFILL_WRAPPER:-${BASH_SOURCE[0]%/*}/pulse-wrapper.sh}"
	fi

	# Defensive: skip malformed caller values or test fixtures.
	if [[ ! "$worker_pid" =~ ^[0-9]+$ || -z "$logfile" ]]; then
		return 0
	fi
	[[ "$attempt_id" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$ ]] || attempt_id="$_DLW_UNKNOWN_VALUE"

	# Inner body runs in a detached subshell and outlives the pulse cycle.
	# Positional args: pid, issue, log, max_seconds, interval, refill settings,
	# canonical attempt identity.
	local observer_script
	# SC2016: variable expansion is intentional inside the inner `bash -c`
	# body, not in the outer shell. Mirrors the pattern used in
	# _dlw_spawn_early_exit_monitor above.
	# shellcheck disable=SC2016
	observer_script='
		_dlw_observer_body() {
			local pid="$1"
			local issue="$2"
			local log="$3"
			local max_s="$4"
			local interval="$5"
			local refill_configured="$6"
			local refill_enabled="$7"
			local refill_helper="$8"
			local refill_trigger="$9"
			local refill_wrapper="${10}"
			local attempt_id="${11}"
			local elapsed=0 ts="" reason="observed"
			while [[ "$elapsed" -lt "$max_s" ]]; do
				if ! kill -0 "$pid" 2>/dev/null; then
					ts=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "?")
					printf "[INFO] [lifecycle] worker_exited pid=%s wait_status=unknown kill_reason=%s observer=parent issue=%s ts=%s attempt_id=%s\n" \
						"$pid" "$reason" "$issue" "$ts" "$attempt_id" >>"$log" 2>/dev/null || true
					if [[ "$refill_configured" == "1" && -x "$refill_helper" ]]; then
						AIDEVOPS_PULSE_EVENT_REFILL_ENABLED="$refill_enabled" \
							PULSE_EVENT_REFILL_TRIGGER_FILE="$refill_trigger" \
							PULSE_EVENT_REFILL_WRAPPER="$refill_wrapper" \
							"$refill_helper" signal "$issue" "$pid" >>"$log" 2>&1 || true
					fi
					return 0
				fi
				sleep "$interval"
				elapsed=$((elapsed + interval))
			done
			# Hit the max-lifetime ceiling without observing termination —
			# emit a diagnostic so the gap surfaces in audit, but do not
			# block. The watchdog and pulse-cleanup paths catch true zombies.
			ts=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "?")
			printf "[WARN] [lifecycle] worker_observer_timeout pid=%s elapsed=%ss issue=%s ts=%s attempt_id=%s\n" \
				"$pid" "$elapsed" "$issue" "$ts" "$attempt_id" >>"$log" 2>/dev/null || true
			return 0
		}
		_dlw_observer_body "$@"
	'

	if _dlw_systemd_user_service_available; then
		_dlw_exec_systemd_auxiliary_service "aidevops-worker-observer" "$issue_number" \
			bash -c "$observer_script" _dlw_observer \
			"$worker_pid" "$issue_number" "$logfile" \
			"$max_seconds" "$poll_interval" "$refill_configured" "$refill_enabled" \
			"$refill_helper" "$refill_trigger" "$refill_wrapper" "$attempt_id" && return 0
	fi

	if command -v setsid >/dev/null 2>&1; then
		setsid nohup bash -c "$observer_script" _dlw_observer \
			"$worker_pid" "$issue_number" "$logfile" \
			"$max_seconds" "$poll_interval" "$refill_configured" "$refill_enabled" \
			"$refill_helper" "$refill_trigger" "$refill_wrapper" "$attempt_id" \
			</dev/null >/dev/null 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
	else
		nohup bash -c "$observer_script" _dlw_observer \
			"$worker_pid" "$issue_number" "$logfile" \
			"$max_seconds" "$poll_interval" "$refill_configured" "$refill_enabled" \
			"$refill_helper" "$refill_trigger" "$refill_wrapper" "$attempt_id" \
			</dev/null >/dev/null 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
	fi
	disown 2>/dev/null || true
	return 0
}

#######################################
# Build the worker command and launch it via `nohup` (GH#17549).
# launchd runs pulse-wrapper with StartInterval=120s. When the wrapper
# exits after its dispatch cycle, bash sends SIGHUP to background jobs.
# `nohup` makes the worker immune to SIGHUP so it survives the parent's
# exit. The EXIT trap only releases the instance lock (no child killing).
#
# Delegates pre-warm to _dlw_prewarm_opencode_db and process-group
# detachment to _dlw_exec_detached.
#
# Arguments:
#   $1  - issue_number
#   $2  - repo_slug (owner/repo)
#   $3  - dispatch_title
#   $4  - issue_title
#   $5  - session_key
#   $6  - worker_log (path from _dlw_setup_worker_log)
#   $7  - prompt
#   $8  - repo_path
#   $9  - dispatch_model_tier (simple|standard|thinking)
#   $10 - selected_model (may be empty for auto-select)
#   $11 - worker_worktree_path (may be empty)
#   $12 - worker_worktree_branch (may be empty)
#   $13 - attempt_id (optional)
#   $14 - attempt_started_at (optional)
#   $15 - worktree transfer mode (empty|continuation)
#   $16-$20 - expected owner PID, session, batch, task, and created_at
# Stdout: worker PID
#######################################
_dlw_build_worker_title() {
	local issue_number="$1"
	local issue_title="$2"
	local dispatch_title="$3"
	local title="${issue_title:-${dispatch_title}}"

	if [[ -z "$issue_number" ]]; then
		printf '%s' "$title"
		return 0
	fi

	case "$title" in
		"Issue #${issue_number}" | "Issue #${issue_number}: "* | "Issue #${issue_number} - "* | \
			"#${issue_number}" | "#${issue_number}: "* | "#${issue_number} - "* | \
			"GH#${issue_number}" | "GH#${issue_number}: "* | "GH#${issue_number} - "*)
			printf '%s' "$title"
			return 0
			;;
	esac

	if [[ -z "$title" ]]; then
		printf 'Issue #%s' "$issue_number"
		return 0
	fi

	printf 'Issue #%s: %s' "$issue_number" "$title"
	return 0
}

#######################################
# Populate caller-scoped worker lineage variables before launch.
# Arguments:
#   $1 - session key
#######################################
_dlw_prepare_worker_lineage() {
	local session_key_arg="$1"
	local lineage_epoch=""
	lineage_epoch=$(date +%s 2>/dev/null || printf '0')
	parent_worker_id="${AIDEVOPS_WORKER_ID:-}"
	root_worker_id="${AIDEVOPS_ROOT_WORKER_ID:-}"
	correlation_id="${AIDEVOPS_CORRELATION_ID:-}"
	worker_id="worker:${session_key_arg}:$$:${lineage_epoch}:${RANDOM:-0}"
	[[ -n "$root_worker_id" ]] || root_worker_id="${parent_worker_id:-$worker_id}"
	[[ -n "$correlation_id" ]] || correlation_id="correlation:${root_worker_id}"
	if declare -F _emit_supervisor_dispatch_event >/dev/null 2>&1; then
		dispatch_event_id=$(_emit_supervisor_dispatch_event \
			"$worker_id" "$parent_worker_id" "$root_worker_id" "$correlation_id") || dispatch_event_id=""
	fi
	root_event_id="${AIDEVOPS_ROOT_EVENT_ID:-$dispatch_event_id}"
	return 0
}

_dlw_validate_worktree_for_launch() {
	local issue_number="$1"
	local worker_worktree_path="$2"
	if [[ -n "$worker_worktree_path" && -d "$worker_worktree_path" ]]; then
		return 0
	fi
	printf '[pulse-dispatch] worker launch skipped: worktree unavailable for #%s path=%s\n' \
		"$issue_number" "${worker_worktree_path:-missing}" >>"$LOGFILE"
	return 1
}

_dlw_start_codegraph_init() {
	local issue_number="$1"
	local worker_worktree_path="$2"
	local helper="${SCRIPT_DIR}/codegraph-worktree-init-helper.sh"
	[[ -x "$helper" && -d "$worker_worktree_path" ]] || return 0
	if ! "$helper" launch "$worker_worktree_path" "$issue_number"; then
		printf '[dispatch_worker_launch] CodeGraph init submission failed open for #%s\n' \
			"$issue_number" >>"$LOGFILE"
	fi
	return 0
}

_dlw_append_node_tool_env() {
	local worker_worktree_path="$1"
	local node_tool_bin="${worker_worktree_path}/node_modules/.bin"
	local inherited_path="${PATH:-/usr/bin:/bin}"
	local worker_path=""
	local seen=""
	local candidate=""
	local IFS=':'

	# Keep worktree-local package entrypoints first, followed by stable user
	# tool installs needed by non-interactive workers. Never place symlinks inside
	# the worktree or grant broad file access to the canonical checkout.
	for candidate in \
		"$node_tool_bin" \
		"${HOME:+${HOME}/.bun/bin}" \
		"${HOME:+${HOME}/.local/bin}" \
		"${HOME:+${HOME}/.aidevops/bin}" \
		"${HOME:+${HOME}/.aidevops/agents/scripts}"; do
		[[ -d "$candidate" ]] || continue
		[[ "$candidate" != *:* && "$candidate" != *$'\n'* ]] || continue
		[[ "$candidate" != "$node_tool_bin" || ! -L "$candidate" ]] || continue
		case ":$seen:" in
		*":${candidate}:"*) continue ;;
		esac
		seen="${seen:+${seen}:}${candidate}"
		worker_path="${worker_path:+${worker_path}:}${candidate}"
	done
	for candidate in $inherited_path; do
		[[ -n "$candidate" && "$candidate" != *$'\n'* ]] || continue
		case ":$seen:" in
		*":${candidate}:"*) continue ;;
		esac
		seen="${seen:+${seen}:}${candidate}"
		worker_path="${worker_path:+${worker_path}:}${candidate}"
	done
	worker_cmd+=(PATH="${worker_path:-/usr/bin:/bin}")
	return 0
}

_dlw_append_trusted_release_env() {
	local trusted_priority="${_DLW_TRUSTED_ISSUE_PRIORITY:-}"
	local trusted_release_type="${_DLW_TRUSTED_RELEASE_TYPE:-}"
	local trusted_deploy_scope="${_DLW_TRUSTED_DEPLOY_SCOPE:-}"
	worker_cmd+=(AIDEVOPS_TRUSTED_ISSUE_PRIORITY="$trusted_priority")
	if [[ -n "$trusted_release_type" ]]; then
		worker_cmd+=(AIDEVOPS_RELEASE_INTENT_TRUSTED=1 AIDEVOPS_RELEASE_TYPE="$trusted_release_type" AIDEVOPS_RELEASE_DEPLOY_SCOPE="${trusted_deploy_scope:-incremental}")
	fi
	return 0
}

_dlw_append_worktree_transfer_env() {
	local transfer_mode="${_DLW_WORKTREE_TRANSFER_MODE:-}"
	local expected_owner_pid="${_DLW_WORKTREE_EXPECTED_OWNER_PID:-}"
	local expected_owner_session="${_DLW_WORKTREE_EXPECTED_OWNER_SESSION:-}"
	local expected_owner_batch="${_DLW_WORKTREE_EXPECTED_OWNER_BATCH:-}"
	local expected_owner_task="${_DLW_WORKTREE_EXPECTED_OWNER_TASK:-}"
	local expected_owner_created_at="${_DLW_WORKTREE_EXPECTED_OWNER_CREATED_AT:-}"
	local expected_owner_process_start="${_DLW_WORKTREE_EXPECTED_OWNER_PROCESS_START:-}"
	[[ "$transfer_mode" == "continuation" ]] || return 0

	worker_cmd+=(
		AIDEVOPS_WORKTREE_OWNER_TRANSFER_MODE="$transfer_mode"
		AIDEVOPS_WORKTREE_EXPECTED_OWNER_PID="$expected_owner_pid"
		AIDEVOPS_WORKTREE_EXPECTED_OWNER_SESSION="$expected_owner_session"
		AIDEVOPS_WORKTREE_EXPECTED_OWNER_BATCH="$expected_owner_batch"
		AIDEVOPS_WORKTREE_EXPECTED_OWNER_TASK="$expected_owner_task"
		AIDEVOPS_WORKTREE_EXPECTED_OWNER_CREATED_AT="$expected_owner_created_at"
		AIDEVOPS_WORKTREE_EXPECTED_OWNER_PROCESS_START="$expected_owner_process_start"
	)
	return 0
}

_dlw_append_canary_preflight_env() {
	local soft_bypass_reason="${_DLW_CANARY_SOFT_BYPASS_REASON:-}"
	[[ -n "$soft_bypass_reason" ]] || return 0
	worker_cmd+=(AIDEVOPS_WORKER_CANARY_SOFT_BYPASS_REASON="$soft_bypass_reason")
	return 0
}

_dlw_append_worker_policy_env() {
	# systemd services do not inherit the launching client's environment.
	# Preserve explicitly empty scope as well as populated scope values.
	if [[ -n "${PULSE_SCOPE_REPOS+x}" ]]; then
		worker_cmd+=(PULSE_SCOPE_REPOS="$PULSE_SCOPE_REPOS")
	fi
	# GH#43332: forward worker-briefed auto-merge policy env (or safe non-executing
	# credentials.sh value when unset) so systemd-run units match nohup workers.
	local worker_briefed_auto_merge="${AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE:-}"
	if [[ -z "$worker_briefed_auto_merge" ]] && declare -F _aidevops_credential_file_value >/dev/null 2>&1; then
		worker_briefed_auto_merge=$(_aidevops_credential_file_value "AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE" 2>/dev/null) || worker_briefed_auto_merge=""
	fi
	if [[ -n "$worker_briefed_auto_merge" ]]; then
		worker_cmd+=(AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE="$worker_briefed_auto_merge")
	fi
	_dlw_append_trusted_release_env
	_dlw_append_worktree_transfer_env
	_dlw_append_canary_preflight_env
	return 0
}

#######################################
# Launch a worker process detached from the pulse process group.
# Stdout: worker PID
#######################################
_dlw_nohup_launch() {
	local issue_number="$1"
	local repo_slug="$2"
	local dispatch_title="$3"
	local issue_title="$4"
	local session_key="$5"
	local worker_log="$6"
	local prompt="$7"
	local repo_path="$8"
	local dispatch_model_tier="$9"
	local selected_model="${10}"
	local worker_worktree_path="${11}" worker_worktree_branch="${12}" attempt_id="${13:-}" attempt_started_at="${14:-}"
	[[ -n "$attempt_id" ]] || attempt_id=$(aidevops_generate_execution_id "attempt")
	[[ "$attempt_started_at" =~ ^[0-9]+$ ]] || attempt_started_at=$(_worker_attempt_start_marker)
	local parent_worker_id="" root_worker_id="" correlation_id="" worker_id="" dispatch_event_id="" root_event_id=""
	_dlw_prepare_worker_lineage "$session_key"

	_dlw_validate_worktree_for_launch "$issue_number" "$worker_worktree_path" || return 1

	# Use issue title as session title for searchable history, but keep the
	# issue marker at the beginning so Tabby tabs and OpenCode session search
	# group worker sessions by issue number.
	# Workers no longer need to call session-rename — the title is set at dispatch.
	local worker_title
	worker_title=$(_dlw_build_worker_title "$issue_number" "$issue_title" "$dispatch_title")

	# Renew the lease before pre-warm; the child renews again before canary.
	_dlw_prepare_opencode_db "$issue_number" "$repo_slug" "$session_key" "$worker_log" "$attempt_id" || return 1
	local worker_prewarm_dir="$_DLW_PREWARM_DIR"

	# Launch worker — headless-runtime-helper.sh handles model selection
	# when no --model is specified. Its choose_model() uses the routing
	# table/local override, then checks backoff/auth and rotates providers.
	local -a worker_cmd=(
		env
		HEADLESS=1
		FULL_LOOP_HEADLESS=true
		AIDEVOPS_SESSION_ORIGIN=worker
		AIDEVOPS_HEADLESS=true
		AIDEVOPS_WORKER_ID="$worker_id"
		AIDEVOPS_PARENT_WORKER_ID="$parent_worker_id"
		AIDEVOPS_ROOT_WORKER_ID="$root_worker_id"
		AIDEVOPS_CORRELATION_ID="$correlation_id"
		AIDEVOPS_ATTEMPT_ID="$attempt_id"
		AIDEVOPS_ATTEMPT_STARTED_AT="$attempt_started_at"
		AIDEVOPS_ROOT_EVENT_ID="$root_event_id"
		AIDEVOPS_PARENT_EVENT_ID="$dispatch_event_id"
		AIDEVOPS_CAUSATION_ID="$dispatch_event_id"
		WORKER_ISSUE_NUMBER="$issue_number"
		WORKER_REPO_SLUG="$repo_slug"
		WORKER_GITHUB_LOGIN="$self_login"
		AIDEVOPS_DISPATCH_LEASE_TOKEN="${_claim_lease_token:-}"
		AIDEVOPS_DISPATCH_LEASE_DEVICE="${_claim_lease_device:-}"
		AIDEVOPS_DISPATCH_TIER="$dispatch_model_tier"
		AIDEVOPS_DISPATCH_MODEL="$selected_model"
		AIDEVOPS_PARTIAL_CONTINUATION_BRANCH="${_DLW_PARTIAL_CONTINUATION_BRANCH:-}"
	)
	_dlw_append_model_ab_env
	_dlw_append_node_tool_env "$worker_worktree_path"
	_dlw_append_worker_policy_env
	if _dlw_min_worker_floor_active; then
		worker_cmd+=(
			AIDEVOPS_MIN_WORKER_FLOOR_BYPASS_ACTIVE=1
		)
	fi
	if [[ -n "$worker_worktree_path" ]]; then
		worker_cmd+=(
			WORKER_WORKTREE_PATH="$worker_worktree_path"
			WORKER_WORKTREE_BRANCH="$worker_worktree_branch"
		)
	fi
	# t2758: Pass pre-warmed DB dir to headless-runtime-helper.sh so it
	# reuses the already-migrated isolated dir instead of creating a fresh one.
	if [[ -n "$worker_prewarm_dir" ]]; then
		worker_cmd+=(AIDEVOPS_WORKER_PREWARM_DIR="$worker_prewarm_dir")
	fi
	worker_cmd+=(
		"$HEADLESS_RUNTIME_HELPER" run
		--role worker
		--session-key "$session_key"
		--dir "$worker_worktree_path"
		--tier "$dispatch_model_tier"
		--title "$worker_title"
		--prompt "$prompt"
	)
	if [[ -n "$selected_model" ]]; then
		# Dispatcher-selected models are initial preferences, not user-pinned
		# overrides. Let headless-runtime-helper.sh retry/rotate on transient
		# no-activity/provider failures while preserving explicit --model pins.
		worker_cmd+=(--initial-model "$selected_model")
	fi
	local bundle_agent
	bundle_agent=$(_dlw_bundle_agent_name "$repo_path" "$issue_title" "$prompt") || bundle_agent=""
	if [[ -n "$bundle_agent" ]]; then
		worker_cmd+=(--agent "$bundle_agent")
	fi

	_dlw_spawn_worker_or_fail "$issue_number" "$repo_slug" "$worker_log" "$attempt_id" "${worker_cmd[@]}"
	return $?
}

#######################################
# GH#36390: spawn the worker and fail fast when it was never submitted.
# _dlw_nohup_launch used to return 0 even when _dlw_exec_detached failed, so
# the dispatcher posted "Worker PID: <empty>" and launch validation recorded
# the spawn failure as no_worker_process ~60s later (supervisor breaker trip
# GH#36389). The systemd backend writes "${worker_log}.systemd-launch" before
# submitting a unit; its absence or an explicit submission_failed state means
# no unit owns the launch, which is a definite spawn failure. A unit whose
# submission/readiness is unconfirmed may still own a live worker, so it keeps the
# legacy empty-PID handoff and launch validation still decides by process scan.
# Arguments: issue_number repo_slug worker_log attempt_id worker_cmd...
# Stdout: worker PID (empty only for the submitted-but-unconfirmed case)
#######################################
_dlw_spawn_worker_or_fail() {
	local issue_number="$1"
	local repo_slug="$2"
	local worker_log="$3"
	local attempt_id="$4"
	shift 4
	local systemd_state_file="${worker_log}.systemd-launch"
	local spawned_pid="" spawn_rc=0

	rm -f "$systemd_state_file" 2>/dev/null || true
	spawned_pid=$(_dlw_exec_detached "$worker_log" "$issue_number" "$@") || spawn_rc=$?
	if [[ "$spawn_rc" -eq 0 && "$spawned_pid" =~ ^[1-9][0-9]*$ ]]; then
		printf '%s\n' "$spawned_pid"
		return 0
	fi
	if [[ -f "$systemd_state_file" ]] && ! grep -q '^LaunchState=submission_failed$' "$systemd_state_file"; then
		echo "[dispatch_worker_launch] WARN: systemd unit submission/readiness unconfirmed for #${issue_number} (${repo_slug}) rc=${spawn_rc}; deferring to launch validation (GH#36390)" >>"$LOGFILE"
		return 0
	fi
	_dlw_append_lifecycle_log "$worker_log" "$attempt_id" \
		"worker_spawn_failed backend_rc=${spawn_rc} unit_submitted=no pid=$$"
	echo "[dispatch_worker_launch] ERROR: worker spawn failed for #${issue_number} (${repo_slug}) rc=${spawn_rc}; no worker submitted — see preceding dispatch_worker_launch lines for the backend cause (GH#36390)" >>"$LOGFILE"
	# Keep systemic spawn breakage visible to the supervisor breaker, which
	# previously saw it only through the delayed no_worker_process recovery.
	local cb_helper="${SCRIPT_DIR}/circuit-breaker-helper.sh"
	if [[ -x "$cb_helper" ]]; then
		"$cb_helper" record-failure "${repo_slug}#${issue_number}" "worker_spawn_failed" >/dev/null 2>&1 || true
	fi
	return 1
}

#######################################
# GH#36214: windowed zero-attempt backoff, evaluated once per dispatch attempt
# before the cross-runner claim. A held issue publishes no DISPATCH_CLAIM or
# prelaunch lease (each of which used to become fresh orphan evidence), and
# _dlw_hold_repeated_zero_output logs DISPATCH_BLOCK_REASON
# reason=zero_attempt_backoff for the benign rc 3 the caller returns.
# Sets the caller-scoped _dispatch_zero_output_metrics so prompt preparation
# reuses this snapshot instead of refetching the comment thread.
# Args: issue number, repo slug
# Returns: 0 = held, 1 = dispatch may proceed
#######################################
_dlw_preclaim_zero_attempt_backoff() {
	local issue_number="$1"
	local repo_slug="$2"
	local _ds_t0=""
	local hold_rc=1

	_ds_t0=$(_ds_now_ns)
	_dispatch_zero_output_metrics=$(_dlw_comment_bloat_metrics "$issue_number" "$repo_slug")
	if _dlw_hold_repeated_zero_output "$issue_number" "$repo_slug" "$_dispatch_zero_output_metrics"; then
		hold_rc=0
	fi
	_ds_record "$issue_number" "$repo_slug" "zero_attempt_backoff" "$_ds_t0"
	return "$hold_rc"
}

#######################################
# Thin orchestrator for worker launch. Delegates each distinct concern
# (assignment + labels, log files, model resolution, issue lock, repo pull,
# worktree pre-creation, nohup launch, post-launch bookkeeping) to dedicated
# `_dlw_*` helpers. GH#28572 keeps deterministic no-op gates under the
# cross-runner claim and publishes queued ownership only at the runtime boundary.
#
# Arguments:
#   $1  - issue_number
#   $2  - repo_slug
#   $3  - dispatch_title
#   $4  - issue_title
#   $5  - self_login
#   $6  - repo_path
#   $7  - prompt
#   $8  - session_key
#   $9  - model_override (may be empty)
#   $10 - issue_meta_json
#######################################
# GH#40389: normal workers read the body themselves; clean-room workers embed
# it in _dlw_prepare_prompt_for_launch. Filter both the prepared seed and a fresh
# body snapshot here, before headless-runtime-launch writes seed-prompt.md.
_dlw_filter_merged_feedback() {
	local issue_number="$1" repo_slug="$2" prompt="$3"
	local body_json="" numbers="" fields="" number="" states="" merged="" filtered=""
	body_json=$(gh api "repos/${repo_slug}/issues/${issue_number}" 2>/dev/null) || {
		printf '%s' "$prompt"
		return 0
	}
	body_json=$(printf '%s' "$body_json" | jq -c '.body // "" | select(type == "string")') || return 1
	numbers=$(jq -nr --arg prompt "$prompt" --argjson body "$body_json" '
		[$prompt, $body] | join("\n") | [scan("<!-- feedback-route:start:[^:<>\\r\\n]+:PR([0-9]+):")[0]] | unique | .[]') || return 1
	[[ -n "$numbers" ]] || { printf '%s' "$prompt"; return 0; }
	while IFS= read -r number; do
		fields+="p${number}:pullRequest(number:${number}){number merged} "
	done <<<"$numbers"
	# One state read for all distinct referenced PRs. On any API uncertainty keep
	# all feedback, including CLOSED-unmerged and missing PRs.
	states=$(gh api graphql -f query="query { repository(owner:\"${repo_slug%/*}\",name:\"${repo_slug#*/}\") { ${fields} } }" 2>/dev/null) || {
		printf '%s' "$prompt"
		return 0
	}
	merged=$(printf '%s' "$states" | jq -c '[.data.repository[]? | select(.merged == true) | .number | tostring]') || return 1
	[[ "$merged" != '[]' ]] || { printf '%s' "$prompt"; return 0; }
	filtered=$(jq -ncr --arg prompt "$prompt" --argjson body "$body_json" --argjson merged "$merged" '
		def clean: gsub("(?<block><!-- feedback-route:start:(?<route>[^:<>\\r\\n]+:PR[0-9]+:[^<>\\r\\n]+) -->(?:(?!<!-- feedback-route:(?:start|complete):)[\\s\\S])*<!-- feedback-route:complete:\\k<route> -->)";
			if (.route | capture(":PR(?<pr>[0-9]+):").pr) as $pr | $merged | index($pr) != null then "" else .block end);
		{prompt: ($prompt | clean), body: ($body | clean), merged: $merged}
	') || return 1
	printf '%s' "$filtered" | jq -jr '.prompt, "\n\n## Dispatch issue snapshot (merged feedback removed)\n", .body,
		"\n\nUse this issue-body snapshot for initial implementation instead of fetching the unfiltered body. Feedback routes for confirmed merged PRs ", (.merged | join(", ")),
		" are obsolete, not the remaining task. Work the remaining authorized scope. Required live blocker re-reads still apply; ignore routes for these merged PRs on those reads.\n"'
	return 0
}

# GH#43677: spend any deferred GH#40909 untried-launch stamp only when dispatch
# has passed every read-only, scope, author, claim, worktree, and ownership
# gate and is about to spawn the worker. Fails closed before spawn if stamp
# persistence fails; once committed, a subsequent spawn failure keeps it spent.
_dlw_commit_pending_untried_stamp() {
	local issue_number="$1"
	local repo_slug="$2"
	local pending_stamp="${_dispatch_pending_untried_stamp:-}"
	_dispatch_pending_untried_stamp=""
	[[ -n "$pending_stamp" ]] || return 0
	if ! declare -F terminal_blocker_untried_commit >/dev/null 2>&1; then
		local tbc_script="${SCRIPT_DIR:-${BASH_SOURCE[0]%/*}}/terminal-blocker-circuit.sh"
		if [[ -r "$tbc_script" ]]; then
			# shellcheck source=terminal-blocker-circuit.sh
			source "$tbc_script"
		fi
	fi
	if ! declare -F terminal_blocker_untried_commit >/dev/null 2>&1 ||
		! terminal_blocker_untried_commit "$pending_stamp"; then
		echo "[dispatch_worker_launch] ERROR: untried-launch stamp persistence failed for #${issue_number} (${repo_slug}); aborting before worker spawn (GH#43677)" >>"$LOGFILE"
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "untried_stamp_commit_failed" 2 || return $?
		return 1
	fi
	return 0
}

_dispatch_launch_worker() {
	local issue_number="$1"
	local repo_slug="$2"
	local dispatch_title="$3"
	local issue_title="$4"
	local self_login="$5"
	local repo_path="$6"
	local prompt="$7"
	local session_key="$8"
	local model_override="$9"
	local issue_meta_json="${10}"
	_DLW_LAST_PRE_RUNTIME_FAILURE=""

	# t3034: per-stage timing for launch sub-stages
	local _ds_t0

	# GH#36214: reuse dispatch_with_dedup's pre-claim backoff snapshot; direct
	# callers evaluate the backoff here, before the prelaunch lease.
	local zero_output_comment_metrics="${_dispatch_zero_output_metrics:-}"
	if [[ -z "$zero_output_comment_metrics" ]]; then
		local _dispatch_zero_output_metrics=""
		_dlw_preclaim_zero_attempt_backoff "$issue_number" "$repo_slug" && return 3
		zero_output_comment_metrics="$_dispatch_zero_output_metrics"
	fi

	_dlw_timed_log_and_prebootstrap "$issue_number" "$repo_slug" "$issue_meta_json" "$repo_path" || return $?
	local worker_log="$_DLW_WORKER_LOG"

	_ds_t0=$(_ds_now_ns)
	_dlw_resolve_tier_and_model "$issue_meta_json" "$model_override" "$repo_path" "$issue_title" "$prompt"
	_ds_record "$issue_number" "$repo_slug" "resolve_tier_model" "$_ds_t0"
	local dispatch_tier="$_DLW_DISPATCH_TIER" dispatch_model_tier="$_DLW_DISPATCH_MODEL_TIER" selected_model="$_DLW_SELECTED_MODEL"
	# A/B assigns initial preference only; fallback and tier escalation remain live.
	_dlw_assign_model_ab "$repo_slug" "$issue_number" "$model_override" "$issue_meta_json" || return 1
	selected_model="$_DLW_SELECTED_MODEL"

	_ds_t0=$(_ds_now_ns)
	if ! _dlw_canary_preflight "$issue_number" "$repo_slug" "$worker_log" \
		"$dispatch_model_tier" "$selected_model"; then
		_ds_record "$issue_number" "$repo_slug" "$DLW_STAGE_CANARY_PREFLIGHT" "$_ds_t0"
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "$DLW_STAGE_CANARY_PREFLIGHT" 2 || return $?
	fi
	_ds_record "$issue_number" "$repo_slug" "$DLW_STAGE_CANARY_PREFLIGHT" "$_ds_t0"
	selected_model="${_DLW_SELECTED_MODEL:-$selected_model}" # GH#40765: same-tier fallback after model_unavailable

	_dlw_claim_slot_and_lock "$issue_number" "$repo_slug" "$self_login" || return $?
	local worker_pid attempt_id="" attempt_started_at="" prelaunch_deadline=0 prelaunch_expiry=""
	_ds_t0=$(_ds_now_ns)
	_dlw_begin_prelaunch "$issue_number" "$repo_slug" "$session_key" "$worker_log" || return $?
	_ds_record "$issue_number" "$repo_slug" "begin_prelaunch" "$_ds_t0"

	# t2981: skip dispatch on pre-creation failure; never fall back to the canonical repo.
	_dlw_prelaunch_budget_available "$issue_number" "$repo_slug" || return $?
	_dlw_resolve_seed_base "$issue_number" "$repo_slug" "$issue_meta_json" "$repo_path" || return $?
	prompt+=$(_dlw_seed_prompt_note)
	_ds_t0=$(_ds_now_ns)
	_dlwp_resolve_class "$repo_slug" "$issue_meta_json" "$repo_path" # GH#41530 opt-in pool; always 0
	if ! _dlw_precreate_worktree "$issue_number" "$repo_path"; then
		_ds_record "$issue_number" "$repo_slug" "precreate_worktree" "$_ds_t0"
		_dlw_report_precreate_failure "$issue_number" "$repo_slug" || return $?
	fi
	_ds_record "$issue_number" "$repo_slug" "precreate_worktree" "$_ds_t0"
	local worker_worktree_path="$_DLW_WORKTREE_PATH" worker_worktree_branch="$_DLW_WORKTREE_BRANCH" worker_worktree_reused="${_DLW_WORKTREE_REUSED:-0}"
	_ds_t0=$(_ds_now_ns)
	_dlw_final_worker_spawn_gates "$issue_number" "$repo_slug" "$worker_worktree_branch" "$worker_worktree_reused" \
		"${repo_path}/TODO.md" "$worker_worktree_path" "$issue_meta_json" "$repo_path" || return $?
	_ds_record "$issue_number" "$repo_slug" "final_spawn_gates" "$_ds_t0"

	local launch_prompt=""
	launch_prompt=$(_dlw_prepare_prompt_for_launch "$issue_number" "$repo_slug" "$issue_title" "$prompt" "$zero_output_comment_metrics")
	launch_prompt=$(_dlw_filter_merged_feedback "$issue_number" "$repo_slug" "$launch_prompt") || return 1

	# Freeze the worker-readable instruction surface before queued ownership is
	# published. A lock failure must not create assignment/status notifications.
	_dlw_lock_prelaunch_issue "$issue_number" "$repo_slug" || return $?

	_dlw_prelaunch_budget_available "$issue_number" "$repo_slug" publication || return $?
	_dlw_publish_queued_ownership "$issue_number" "$repo_slug" "$self_login" "$issue_meta_json" || return $?
	_dlw_start_codegraph_init "$issue_number" "$worker_worktree_path"

	_dlw_live_issue_open_guard "$issue_number" "$repo_slug" "$self_login" || return 1
	_dlw_commit_pending_untried_stamp "$issue_number" "$repo_slug" || return $?
	_ds_t0=$(_ds_now_ns)
	if ! worker_pid=$(_dlw_nohup_launch "$issue_number" "$repo_slug" "$dispatch_title" "$issue_title" \
		"$session_key" "$worker_log" "$launch_prompt" "$repo_path" \
		"$dispatch_model_tier" "$selected_model" \
		"$worker_worktree_path" "$worker_worktree_branch" "$attempt_id" "$attempt_started_at"); then
		_ds_record "$issue_number" "$repo_slug" "worker_spawn" "$_ds_t0"
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "worker_launch_failed" 2 || return $?
		return 1
	fi
	_ds_record "$issue_number" "$repo_slug" "worker_spawn" "$_ds_t0"

	_ds_t0=$(_ds_now_ns)
	_dlw_post_launch_hooks "$issue_number" "$repo_slug" "$self_login" \
		"$worker_pid" "$session_key" "$dispatch_tier" "$selected_model" "$worker_worktree_path" "$attempt_id"
	_ds_record "$issue_number" "$repo_slug" "post_launch_hooks" "$_ds_t0"

	echo "[dispatch_with_dedup] Dispatched worker PID ${worker_pid} for #${issue_number} in ${repo_slug}" >>"$LOGFILE"
	return 0
}
