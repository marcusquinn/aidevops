#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Dispatch cadence: supervisor state, blocker recovery and launch pacing.
# Sourced by pulse-dispatch-engine.sh; uses its defaults and caller-provided
# API and health adapters. No supervisor work runs merely by sourcing this library.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail
[[ -n "${_PULSE_DISPATCH_ENGINE_SUPERVISOR_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_ENGINE_SUPERVISOR_LOADED=1

# Stable, non-sensitive stall-gate open reason codes (GH#43744).
_PULSE_STALL_REASON_READ_FAILED="read_failed"
_PULSE_STALL_REASON_SNAPSHOT_INVALID="snapshot_invalid"
_PULSE_STALL_REASON_SNAPSHOT_MISSING="snapshot_missing"
_PULSE_STALL_REASON_SNAPSHOT_STALE="snapshot_stale"
_PULSE_STALL_REASON_SNAPSHOT_REPLACED="snapshot_replaced"
_PULSE_STALL_REASON_CANDIDATE_NOT_HELD="candidate_not_held"
_PULSE_STALL_REASON_ISSUE_CHANGED="issue_changed"
_PULSE_STALL_REASON_PR_NOT_HELD="pr_not_held"

# Emit one stable, non-sensitive reason per unsuppressed stall evaluation,
# directly to the supervisor log so stdout/captured helper output stays clean.
_pulse_stall_gate_open() {
	local reason="$1"
	printf '[pulse-wrapper] LLM supervisor: stall gate open reason=%s\n' "$reason" >>"${LOGFILE:-/dev/null}" || true
	return 1
}

# GH#43744: narrow out-of-census exemption for post-snapshot edits on open
# issues positively proven non-dispatchable by the existing unconditional
# no-auto-dispatch rule (dispatch-dedup-assignment.sh). Kept isolated so the
# filter can be reverted independently of stall-gate diagnostics (empty disables).
_pulse_stall_out_of_census_exempt_label() {
	printf '%s' "no-auto-dispatch"
	return 0
}

# Reuse dispatch's revision, TTL and PR fingerprint checks. Only durable
# holds qualify; transient capacity, ownership and unknown failures do not.
_pulse_stall_gate_deadline() {
	local row="$1" repo="$2" issue="$3" reason="" evidence=""
	if reason=$(_dispatch_negative_cache_reason "$row" "" snapshot_only); then
		case "$reason" in
		terminal_blocker_circuit | terminal_blocker_fleet_hold | terminal_blocker_session_cap_hold) ;;
		dedup_pr_evidence) _dispatch_pr_evidence_cache_is_held "$issue" "$repo" || return 1 ;;
		*) return 1 ;;
		esac
		printf 'held\n'
		return 0
	fi
	evidence=$(bash "${_PULSE_DISPATCH_ENGINE_SCRIPT_DIR}/runner-source-cooldown-helper.sh" check "$repo" "$issue") || return 1
	[[ "$evidence" =~ ^runner_capability_unmet\ reason=source_cooldown\ until=([1-9][0-9]{0,10})$ ]] || return 1
	printf '%s\n' "${BASH_REMATCH[1]}"
	return 0
}

_pulse_stall_managed_repos() {
	local snapshot="$1" remaining="$2" repos=""
	repos=$(jq -ser 'select(length == 1) | .[0] | [.initialized_repos[] | select(.maintenance != false and .pulse == true and
		(.local_only // false) == false and .slug != "") | .slug] | unique | select(length > 0) | .[]' "$REPOS_JSON" 2>/dev/null) || {
		_pulse_stall_gate_open "$_PULSE_STALL_REASON_READ_FAILED"
		return 1
	}
	# A repo added since enumeration can contain old, newly eligible work.
	if [[ "$remaining" == 0 ]] && ! jq -e --arg repos "$repos" \
		'.empty_repos == ($repos | split("\n"))' <<<"$snapshot" >/dev/null 2>&1; then
		_pulse_stall_gate_open "$_PULSE_STALL_REASON_SNAPSHOT_INVALID"
		return 1
	fi
	printf '%s\n' "$repos"
	return 0
}

# Verify the complete managed set, not just repositories with candidates.
# A failed/truncated read or uncertain merge state must leave the stall enabled.
_pulse_stall_backlog_held() {
	local snapshot="$1" repos="" slug="" issues="" prs="" remaining=""
	local exempt_label="" issue_status="" count="" pr_status=""
	remaining=$(jq -er '.candidates | length' <<<"$snapshot" 2>/dev/null) || {
		_pulse_stall_gate_open "$_PULSE_STALL_REASON_SNAPSHOT_INVALID"
		return 1
	}
	repos=$(_pulse_stall_managed_repos "$snapshot" "$remaining") || return 1
	exempt_label=$(_pulse_stall_out_of_census_exempt_label)
	while IFS= read -r slug; do
		issues=$(gh_issue_list --repo "$slug" --state open --json number,updatedAt,labels --limit 500) || {
			_pulse_stall_gate_open "$_PULSE_STALL_REASON_READ_FAILED"
			return 1
		}
		issue_status=$(jq -er --arg repo "$slug" --argjson census "$snapshot" --arg exempt_label "$exempt_label" \
			--arg err "$_PULSE_STALL_REASON_READ_FAILED" --arg changed "$_PULSE_STALL_REASON_ISSUE_CHANGED" '
			if (any(arrays; length < 500 and all(.[];
					any(objects; true) and
					(.number | any(numbers; . == floor and . >= 1)) and
					(.updatedAt | any(strings; (try fromdateiso8601 catch null) | any(numbers; true))))) | not) then
				$err
			else
				(INDEX(.[]; .number | tostring)) as $open |
				($census.candidates | map(select(.repo_slug == $repo))) as $repo_candidates |
				(INDEX($repo_candidates[]; .number | tostring)) as $candidate_nums |
				if ($repo_candidates | all(.[]; ($open[.number | tostring] // null) as $live | $live != null and .updatedAt == $live.updatedAt)) and
					all(.[]; ((.updatedAt | fromdateiso8601) <= $census.captured_at) or
						(($exempt_label != "") and ($candidate_nums[.number | tostring] == null) and
							any(.labels | arrays | .[]; any(objects; .name == $exempt_label)))) then
					"ok:\($repo_candidates | length)"
				else
					$changed
				end
			end
		' <<<"$issues" 2>/dev/null) || {
			_pulse_stall_gate_open "$_PULSE_STALL_REASON_READ_FAILED"
			return 1
		}
		case "$issue_status" in
		ok:*)
			count="${issue_status#ok:}"
			if [[ ! "$count" =~ ^[0-9]+$ ]]; then
				_pulse_stall_gate_open "$_PULSE_STALL_REASON_READ_FAILED"
				return 1
			fi
			remaining=$((remaining - count))
			;;
		"$_PULSE_STALL_REASON_ISSUE_CHANGED")
			_pulse_stall_gate_open "$_PULSE_STALL_REASON_ISSUE_CHANGED"
			return 1
			;;
		*)
			_pulse_stall_gate_open "$_PULSE_STALL_REASON_READ_FAILED"
			return 1
			;;
		esac
		prs=$(gh_pr_list --repo "$slug" --state open --json number,isDraft,labels,mergeable,reviewDecision,statusCheckRollup --limit 200) || {
			_pulse_stall_gate_open "$_PULSE_STALL_REASON_READ_FAILED"
			return 1
		}
		pr_status=$(jq -er --arg err "$_PULSE_STALL_REASON_READ_FAILED" --arg pr_open "$_PULSE_STALL_REASON_PR_NOT_HELD" '
			if (any(arrays; length < 200 and all(.[]; any(objects; true))) | not) then
				$err
			elif all(.[];
				.isDraft == true or
				any(.labels | arrays | .[]; any(objects; .name == "hold-for-review" or .name == "needs-review-fixes")) or
				.reviewDecision == "CHANGES_REQUESTED" or .reviewDecision == "REVIEW_REQUIRED" or
				.mergeable == "CONFLICTING" or
				any(.statusCheckRollup | arrays | .[]; any(objects;
					.status == "QUEUED" or .status == "IN_PROGRESS" or .state == "PENDING" or
					.state == "FAILURE" or .conclusion == "FAILURE"))) then
				"ok"
			else
				$pr_open
			end
		' <<<"$prs" 2>/dev/null) || {
			_pulse_stall_gate_open "$_PULSE_STALL_REASON_READ_FAILED"
			return 1
		}
		case "$pr_status" in
		ok) ;;
		"$_PULSE_STALL_REASON_PR_NOT_HELD")
			_pulse_stall_gate_open "$_PULSE_STALL_REASON_PR_NOT_HELD"
			return 1
			;;
		*)
			_pulse_stall_gate_open "$_PULSE_STALL_REASON_READ_FAILED"
			return 1
			;;
		esac
	done <<<"$repos"
	if ((remaining != 0)); then
		_pulse_stall_gate_open "$_PULSE_STALL_REASON_SNAPSHOT_INVALID"
		return 1
	fi
	return 0
}

_pulse_stall_all_gated() {
	local file="${PULSE_DIR}/stall-candidates.json" raw_snapshot="" current_snapshot=""
	local snapshot="" rows="" row="" repo="" issue=""
	local deadline="" earliest=held now="" expires=""
	if [[ "${PULSE_DISPATCH_CANDIDATE_SNAPSHOT_ENABLED:-1}" == 0 ]]; then
		_pulse_stall_gate_open "snapshot_disabled"
		return 1
	fi
	if [[ "${_PULSE_SUPERVISOR_STATE_INCOMPLETE:-0}" != 0 ]]; then
		_pulse_stall_gate_open "state_incomplete"
		return 1
	fi
	if [[ ! -e "$file" && ! -L "$file" ]]; then
		_pulse_stall_gate_open "$_PULSE_STALL_REASON_SNAPSHOT_MISSING"
		return 1
	fi
	if [[ ! -f "$file" || -L "$file" ]]; then
		_pulse_stall_gate_open "$_PULSE_STALL_REASON_SNAPSHOT_INVALID"
		return 1
	fi
	if ! { raw_snapshot=$(<"$file"); } 2>/dev/null; then
		if [[ ! -e "$file" && ! -L "$file" ]]; then
			_pulse_stall_gate_open "$_PULSE_STALL_REASON_SNAPSHOT_MISSING"
		else
			_pulse_stall_gate_open "$_PULSE_STALL_REASON_READ_FAILED"
		fi
		return 1
	fi
	# Check the entire input before filtering: select() can silently discard
	# a second, invalid document and leave a seemingly valid held census.
	if ! snapshot=$(jq -sce 'select(length == 1) | .[0] | select(
		any(objects; true) and
		(.captured_at | any(numbers; true)) and
		((.candidates == [] and (.empty_repos | any(arrays; length > 0 and
			all(.[]; any(strings; test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")))))) or
		(.candidates | any(arrays; length > 0 and all(.[];
			any(objects; true) and
			(.number | any(numbers; . == floor and . >= 1)) and
			(.repo_slug | any(strings; test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"))) and
			(.updatedAt | any(strings; length > 0 and ((try fromdateiso8601 catch null) | any(numbers; true))))))))
	)' <<<"$raw_snapshot" 2>/dev/null); then
		_pulse_stall_gate_open "$_PULSE_STALL_REASON_SNAPSHOT_INVALID"
		return 1
	fi
	if ! jq -e '.captured_at <= now and .captured_at > now - 900' <<<"$snapshot" >/dev/null 2>&1; then
		_pulse_stall_gate_open "$_PULSE_STALL_REASON_SNAPSHOT_STALE"
		return 1
	fi
	expires=$(jq -er '.captured_at + 900 | floor' <<<"$snapshot" 2>/dev/null) || {
		_pulse_stall_gate_open "$_PULSE_STALL_REASON_SNAPSHOT_INVALID"
		return 1
	}
	rows=$(jq -cr '.candidates[] | [.repo_slug,.number,(.|tojson)] | join("\t")' <<<"$snapshot" 2>/dev/null) || {
		_pulse_stall_gate_open "$_PULSE_STALL_REASON_SNAPSHOT_INVALID"
		return 1
	}
	while [[ -n "$rows" ]] && IFS=$'\t' read -r repo issue row; do
		deadline=$(_pulse_stall_gate_deadline "$row" "$repo" "$issue") || {
			_pulse_stall_gate_open "$_PULSE_STALL_REASON_CANDIDATE_NOT_HELD"
			return 1
		}
		[[ "$deadline" != held ]] || continue
		if [[ "$earliest" == held ]] || ((deadline < earliest)); then
			earliest="$deadline"
		fi
	done <<<"$rows"
	if [[ "$earliest" != held ]]; then
		now=$(date +%s) || {
			_pulse_stall_gate_open "$_PULSE_STALL_REASON_READ_FAILED"
			return 1
		}
		if ! ((now < earliest)); then
			_pulse_stall_gate_open "$_PULSE_STALL_REASON_CANDIDATE_NOT_HELD"
			return 1
		fi
	fi
	_pulse_stall_backlog_held "$snapshot" || return 1
	now=$(date +%s) || {
		_pulse_stall_gate_open "$_PULSE_STALL_REASON_READ_FAILED"
		return 1
	}
	if ! ((now < expires)); then
		_pulse_stall_gate_open "$_PULSE_STALL_REASON_SNAPSHOT_STALE"
		return 1
	fi
	if [[ ! -f "$file" || -L "$file" ]]; then
		_pulse_stall_gate_open "$_PULSE_STALL_REASON_SNAPSHOT_REPLACED"
		return 1
	fi
	if ! { current_snapshot=$(<"$file"); } 2>/dev/null || [[ "$current_snapshot" != "$raw_snapshot" ]]; then
		_pulse_stall_gate_open "$_PULSE_STALL_REASON_SNAPSHOT_REPLACED"
		return 1
	fi
	if [[ "$earliest" != held ]] && ! ((now < earliest)); then
		_pulse_stall_gate_open "$_PULSE_STALL_REASON_CANDIDATE_NOT_HELD"
		return 1
	fi
	echo "[pulse-wrapper] LLM supervisor: stall trigger suppressed — all candidates gated (earliest_wake=${earliest})" >>"${LOGFILE:-/dev/null}"
	return 0
}

_pulse_read_epoch_file() {
	local file_path="$1"
	local epoch="0"
	if [[ -f "$file_path" ]]; then
		epoch=$(cat "$file_path" 2>/dev/null) || epoch="0"
	fi
	[[ "$epoch" =~ ^[0-9]+$ ]] || epoch="0"
	printf '%s\n' "$epoch"
	return 0
}

_pulse_write_trigger_mode() {
	local trigger_mode="$1"
	printf '%s\n' "$trigger_mode" >"${PULSE_DIR}/llm_trigger_mode" 2>/dev/null || return 1
	return 0
}

_pulse_llm_failure_cooldown_active() {
	local now_epoch="$1"
	local last_success_epoch="$2"
	local last_attempt_epoch="$3"
	local retry_interval="${PULSE_LLM_FAILURE_RETRY_INTERVAL:-1800}"
	[[ "$retry_interval" =~ ^[0-9]+$ ]] || retry_interval=1800

	if [[ "$last_attempt_epoch" -gt "$last_success_epoch" ]]; then
		local attempt_age=$((now_epoch - last_attempt_epoch))
		if [[ "$attempt_age" -lt "$retry_interval" ]]; then
			echo "[pulse-wrapper] LLM supervisor: previous attempt failed ${attempt_age}s ago; retry cooldown ${retry_interval}s" >>"$LOGFILE"
			return 0
		fi
	fi
	return 1
}

#######################################
# GH#38162: age in seconds of the latest LLM supervisor attempt or success
# (whichever is later). A runner that has never recorded either reports the
# full epoch age, so every starvation threshold treats it as starved.
# Output: age in seconds on stdout
#######################################
_pulse_supervisor_last_attempt_age() {
	local now_epoch="" last_success="" last_attempt="" latest=0
	now_epoch=$(date +%s)
	last_success=$(_pulse_read_epoch_file "${PULSE_DIR}/last_llm_success_epoch")
	last_attempt=$(_pulse_read_epoch_file "${PULSE_DIR}/last_llm_attempt_epoch")
	latest="$last_success"
	[[ "$last_attempt" -gt "$latest" ]] && latest="$last_attempt"
	printf '%s\n' "$((now_epoch - latest))"
	return 0
}

#######################################
# GH#38162: shared starvation test for supervisor-phase escapes. Only the
# GH#34000 degraded-prefetch escape uses it since GH#40536 retired the
# drain escape (the supervisor lane no longer runs on the drained cycle).
# Args: $1=threshold seconds (0 or non-numeric disables the escape)
# Returns: 0 when no supervisor attempt/success happened within the threshold
#######################################
_pulse_supervisor_starved_for() {
	local threshold="$1"
	local age=0
	[[ "$threshold" =~ ^[0-9]+$ && "$threshold" -gt 0 ]] || return 1
	age=$(_pulse_supervisor_last_attempt_age)
	[[ "$age" =~ ^-?[0-9]+$ ]] || return 1
	[[ "$age" -ge "$threshold" ]] || return 1
	return 0
}

#######################################
# GH#34000 follow-up: an incomplete prefetch defers the snapshot-driven LLM
# supervisor triggers because its prompt points at STATE_FILE. A runner whose
# prefetch degrades on every cycle would then never run the daily sweep or
# stall supervisor. Admit a full degraded-prefetch supervisor decision once the
# latest attempt/success is older than PULSE_LLM_DEGRADED_ESCAPE_SECONDS
# (default 6h; 0 disables). The normal _should_run_llm_supervisor gates and
# failure cooldown still apply, and the prompt marks the state file incomplete.
# Queue-driven blocker recovery runs on every degraded cycle (GH#38162) and
# on the supervisor lane's routines-ticker wake (GH#40536).
# Returns: 0 when a degraded-prefetch supervisor run is admitted, 1 otherwise
#######################################
_pulse_degraded_prefetch_supervisor_escape_due() {
	_pulse_supervisor_starved_for "${PULSE_LLM_DEGRADED_ESCAPE_SECONDS:-21600}" || return 1
	return 0
}

#######################################
# Cached API-pressure state for blocker-recovery cadence: the GraphQL circuit
# breaker or the secondary-rate-limit cooldown. Never probes the API itself.
# Returns: 0 when either is active, 1 otherwise
#######################################
_pulse_blocker_api_pressure_active() {
	[[ ! -f "${_CIRCUIT_BREAKER_STATE_FILE:-${HOME}/.aidevops/logs/pulse-graphql-circuit-breaker.state}" ]] || return 0
	if declare -F _gh_secondary_cooldown_active >/dev/null 2>&1 && _gh_secondary_cooldown_active; then
		return 0
	fi
	return 1
}

#######################################
# GH#36026: release positively re-armed queued holds independently of LLM
# scheduling. Use cached API-pressure state only; never probe to bypass a fuse.
#######################################
_pulse_rearm_blocker_holds() {
	local now_epoch="${1:-$(date +%s)}"
	local interval="${PULSE_BLOCKER_REARM_INTERVAL:-600}"
	local stamp="${PULSE_DIR}/last_blocker_rearm_check_epoch"
	local helper="${SCRIPT_DIR:-${BASH_SOURCE[0]%/*}}/terminal-blocker-recovery-helper.sh"
	local last_check=0 rc=0
	[[ "$interval" =~ ^[0-9]+$ && "$interval" -gt 0 ]] || return 0
	[[ -f "$helper" ]] || return 0
	! _pulse_blocker_api_pressure_active || return 0
	last_check=$(_pulse_read_epoch_file "$stamp")
	[[ $((now_epoch - last_check)) -ge "$interval" ]] || return 0
	printf '%s\n' "$now_epoch" >"$stamp" 2>/dev/null || return 1
	# The helper bounds identity and queue work with the existing recovery
	# budget and saves an independent cursor on partial passes.
	bash "$helper" rearm >>"$LOGFILE" 2>&1 || rc=$?
	[[ "$rc" -eq 0 ]] || printf '[pulse-wrapper] Blocker rearm pass incomplete (rc=%s)\n' "$rc" >>"$LOGFILE"
	return 0
}

#######################################
# GH#39008: a partial zero-count probe shows only that its bounded window had
# nothing; the rest of the queue is unread. Record an absolute deadline for
# the next probe after the shorter partial interval (default: the rearm
# cadence), unless cached API pressure says to wait. The full-interval stamp
# is untouched, and the deadline holds whatever interval is in force later.
# A failed or truncated write reads as 0: no early probe, the safe default.
# GH#39012: only the helper's queue-side markers (queue, identity or entry
# stage incomplete) mean queue work is unread. A finished queue pass with only
# discovery incomplete (seed, holds, unclassified; the seed rarely finishes in
# one call) keeps the full interval, so a persistent discovery failure cannot
# repeat the probe every partial interval. No readable stderr: no early probe.
# Args: now_epoch interval due_file err_file
#######################################
_pulse_blocker_partial_reprobe() {
	local now_epoch="$1"
	local interval="$2"
	local due_file="$3"
	local err_file="$4"
	local partial="${PULSE_LLM_RECOVERY_PARTIAL_PROBE_INTERVAL:-600}"
	[[ "$partial" =~ ^[0-9]+$ ]] || return 0
	# Decimal, so a leading zero (0600) is not read as octal.
	partial=$((10#$partial))
	[[ "$partial" -gt 0 && "$partial" -lt "$interval" ]] || return 0
	grep -Eq 'blocker-recovery: incomplete stage=(queue|identity|entry)( |$)' "$err_file" 2>/dev/null || return 0
	! _pulse_blocker_api_pressure_active || return 0
	printf '%s\n' "$((now_epoch + partial))" >"$due_file" 2>/dev/null || return 0
	echo "[pulse-wrapper] LLM supervisor: blocker recovery probe found 0 pending (partial scan); re-probe in ${partial}s (GH#39008)" >>"$LOGFILE"
	return 0
}

#######################################
# t18514/GH#32754: decide whether pending terminal-blocker recovery entries
# warrant an LLM supervisor run. Checks at most once per interval so the
# GitHub-verified count never runs on every pulse cycle.
# GH#38779: after a failed or killed attempt (latest attempt newer than the
# latest success) the interval drops to PULSE_LLM_FAILURE_RETRY_INTERVAL, and
# the failure cooldown is checked before the stamp. Otherwise one model backoff
# or restart-killed session deferred all recovery for the full 3h interval,
# and a check inside the cooldown spent that window without running.
# Args: now_epoch last_success_epoch last_attempt_epoch
# Returns: 0 when a recovery run should start (trigger mode written), 1 otherwise
#######################################
_pulse_blocker_recovery_due() {
	local now_epoch="$1"
	local last_success_epoch="$2"
	local last_attempt_epoch="$3"
	local interval="${PULSE_LLM_RECOVERY_INTERVAL:-10800}"
	local retry_interval="${PULSE_LLM_FAILURE_RETRY_INTERVAL:-1800}"
	local stamp="${PULSE_DIR}/last_blocker_recovery_check_epoch"
	local partial_due_file="${PULSE_DIR}/last_blocker_recovery_partial_due_epoch"
	# GH#39012: the last probe's stage markers, kept for diagnosis.
	local probe_err="${PULSE_DIR}/last_blocker_recovery_probe.err"
	local helper="${SCRIPT_DIR:-${BASH_SOURCE[0]%/*}}/terminal-blocker-recovery-helper.sh"
	local last_check=0 partial_due=0 pending=0 pending_rc=0 scan_note=""
	[[ "$interval" =~ ^[0-9]+$ && "$interval" -gt 0 ]] || return 1
	[[ "$retry_interval" =~ ^[0-9]+$ ]] || retry_interval=1800
	if [[ "$last_attempt_epoch" -gt "$last_success_epoch" && "$retry_interval" -lt "$interval" ]]; then
		interval="$retry_interval"
	fi
	[[ -f "$helper" ]] || return 1
	[[ -f "$stamp" ]] && read -r last_check <"$stamp"
	[[ "$last_check" =~ ^[0-9]+$ ]] || last_check=0
	# GH#39008: a partial zero-count probe's deadline also makes it due. It is
	# written as stamp + partial interval, so a deadline not after the stamp
	# (truncated write, or one left by a failed removal) is ignored.
	if [[ $((now_epoch - last_check)) -lt "$interval" ]]; then
		partial_due=$(_pulse_read_epoch_file "$partial_due_file")
		[[ "$partial_due" -gt "$last_check" && "$now_epoch" -ge "$partial_due" ]] || return 1
		# GH#39012: pressure can start after the deadline was saved. Keep the
		# deadline so the early probe runs once pressure clears.
		! _pulse_blocker_api_pressure_active || return 1
	fi
	if _pulse_llm_failure_cooldown_active "$now_epoch" "$last_success_epoch" "$last_attempt_epoch"; then
		return 1
	fi
	printf '%s\n' "$now_epoch" >"$stamp" 2>/dev/null || return 1
	rm -f "$partial_due_file" 2>/dev/null || true
	# GH#35945: exit 2 is an incomplete scan whose stdout is still the partial
	# count (helper contract). The bounded seed spans every pulse repo and
	# rarely finishes in one call, so discarding that count kept this trigger
	# from ever firing. Any other failure means nothing is known to be pending.
	pending=$(bash "$helper" pending --count 2>"$probe_err") || pending_rc=$?
	case "$pending_rc" in
	0) ;;
	2) scan_note=" (partial scan)" ;;
	*) pending=0 ;;
	esac
	if [[ "$pending_rc" -eq 2 && "$pending" == 0 ]]; then
		_pulse_blocker_partial_reprobe "$now_epoch" "$interval" "$partial_due_file" "$probe_err"
		return 1
	fi
	[[ "$pending" =~ ^[0-9]+$ && "$pending" -gt 0 ]] || return 1
	echo "[pulse-wrapper] LLM supervisor: ${pending} terminal-blocker recovery entr$([[ "$pending" -eq 1 ]] && printf 'y' || printf 'ies') pending${scan_note} (t18514)" >>"$LOGFILE"
	_pulse_write_trigger_mode "blocker_recovery" || return 1
	return 0
}

#######################################
# Latest successful LLM supervisor epoch, falling back to the legacy
# last_llm_run_epoch success timestamp written by older installs.
# Output: epoch on stdout (0 when unknown)
#######################################
_pulse_read_llm_success_epoch() {
	local epoch=0
	epoch=$(_pulse_read_epoch_file "${PULSE_DIR}/last_llm_success_epoch")
	if [[ "$epoch" -eq 0 ]]; then
		epoch=$(_pulse_read_epoch_file "${PULSE_DIR}/last_llm_run_epoch")
	fi
	printf '%s\n' "$epoch"
	return 0
}

#######################################
# GH#38162: supervisor decision for an incomplete prefetch. The blocker-
# recovery queue comes from the helper and live reads, not STATE_FILE, so it
# must not wait for a complete snapshot; the snapshot-driven daily-sweep and
# stall triggers are not admitted. Calls _pulse_blocker_recovery_due exactly
# once: it writes its interval stamp before counting, so a second call in the
# same decision would see a fresh stamp and drop the trigger.
# Args: now_epoch last_success_epoch last_attempt_epoch
# Returns: 0 when a queue-driven run should start (trigger mode written)
#######################################
_pulse_queue_triggers_only_decision() {
	local now_epoch="$1"
	local last_success_epoch="$2"
	local last_attempt_epoch="$3"
	if _pulse_blocker_recovery_due "$now_epoch" "$last_success_epoch" "$last_attempt_epoch"; then
		return 0
	fi
	echo "[pulse-wrapper] Skipping LLM supervisor: prefetch state incomplete and no queue-driven trigger due (GH#38162, last_attempt_age_s=$(_pulse_supervisor_last_attempt_age))" >>"$LOGFILE"
	return 1
}

_update_backlog_snapshot() {
	local epoch="${1:-$(date +%s)}"
	local issues="${2:-0}"
	local prs="${3:-0}"
	printf '%s %s %s\n' "$epoch" "$issues" "$prs" >"${PULSE_DIR}/backlog_snapshot.txt"
	return 0
}

#######################################
# t3015: Returns 0 (true) if the dispatch loop should take the floor path
# (forced-serial, "test the waters" semantics) rather than the max path
# (parallel saturation). Two triggers:
#   1. Adaptive throttle file present at $_DISPATCH_THROTTLE_FILE — runtime is
#      degraded (recent worker launch failures), so we want serial dispatch
#      to verify the runtime is healthy before saturating again.
#   2. _DISPATCH_FORCE_FLOOR=1 set by an explicit dispatch_floor() caller —
#      lets diagnostic / single-shot callers force the slow-and-careful path
#      without modifying the throttle file.
#
# Returns 1 (false) otherwise — the default max path dispatches in parallel.
#
# Caller contract: $_DISPATCH_THROTTLE_FILE must be set before this function
# is called. dispatch_max() sets it just before checking; dispatch_floor()
# inherits via export.
#######################################
_dispatch_should_use_floor_path() {
	[[ -n "${_DISPATCH_FORCE_FLOOR:-}" ]] && return 0
	[[ -f "${_DISPATCH_THROTTLE_FILE:-${HOME}/.aidevops/logs/dispatch-throttle}" ]] && return 0
	return 1
}

#######################################
# t3015: Public entry point for the forced-serial dispatch path.
#
# Thin wrapper around dispatch_max() that sets _DISPATCH_FORCE_FLOOR=1 so the
# orchestrator delegates to the serial (`floor`) loop regardless of whether the
# adaptive throttle file is present. Use this when an external caller wants
# the slow-and-careful "one at a time, verify it lands" behaviour — e.g. a
# diagnostic harness, a single-issue dispatch test, or a regression escape
# hatch for operators who want to bypass the parallel max loop without
# manually creating a throttle file.
#
# Pre-t3015 the only way to get serial behaviour was DISPATCH_MAX_PARALLEL=1,
# which is a runtime tuning knob, not a public API. dispatch_floor() is the
# named API for "force serial regardless of tuning".
#
# Arguments / return value: forwarded as-is to dispatch_max().
#######################################
dispatch_floor() {
	_DISPATCH_FORCE_FLOOR=1 dispatch_max "$@"
}

#######################################
# Compute and apply an adaptive launch-settle wait (t1887).
#
# Scales the wait from 0s (0 dispatches) to PULSE_LAUNCH_GRACE_SECONDS
# (PULSE_LAUNCH_SETTLE_BATCH_MAX or more dispatches) using linear
# interpolation. This avoids the static 35s wait when no workers were
# launched, saving ~35s per idle cycle.
#
# Formula: wait = ceil(dispatched / batch_max * grace_max)
# Examples (grace_max=35, batch_max=5):
#   0 dispatches → 0s
#   1 dispatch   → 7s
#   2 dispatches → 14s
#   3 dispatches → 21s
#   4 dispatches → 28s
#   5+ dispatches → 35s
#
# Arguments:
#   $1 - dispatched_count (integer, number of workers just launched)
#   $2 - context label for log (e.g. "dispatch_max", "recycle loop")
#######################################
_adaptive_launch_settle_wait() {
	local dispatched_count="${1:-0}"
	local context_label="${2:-dispatch}"

	[[ "$dispatched_count" =~ ^[0-9]+$ ]] || dispatched_count=0
	if [[ "$dispatched_count" -eq 0 ]]; then
		echo "[pulse-wrapper] Adaptive settle wait (${context_label}): 0 dispatches — skipping wait" >>"$LOGFILE"
		return 0
	fi

	local grace_max="$PULSE_LAUNCH_GRACE_SECONDS"
	local batch_max="$PULSE_LAUNCH_SETTLE_BATCH_MAX"
	[[ "$grace_max" =~ ^[0-9]+$ ]] || grace_max=35
	[[ "$batch_max" =~ ^[0-9]+$ ]] || batch_max=5
	[[ "$batch_max" -lt 1 ]] && batch_max=1

	# Clamp dispatched_count to batch_max ceiling
	local clamped="$dispatched_count"
	if [[ "$clamped" -gt "$batch_max" ]]; then
		clamped="$batch_max"
	fi

	# Linear interpolation: ceil(clamped / batch_max * grace_max)
	# Integer arithmetic: (clamped * grace_max + batch_max - 1) / batch_max
	local wait_seconds=$(((clamped * grace_max + batch_max - 1) / batch_max))
	[[ "$wait_seconds" -gt "$grace_max" ]] && wait_seconds="$grace_max"

	echo "[pulse-wrapper] Adaptive settle wait (${context_label}): ${dispatched_count} dispatch(es) → waiting ${wait_seconds}s (max ${grace_max}s at ${batch_max}+ dispatches)" >>"$LOGFILE"
	sleep "$wait_seconds"
	return 0
}
