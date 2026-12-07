#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-dispatch-worker-gates.sh -- Worker launch gates and post-launch bookkeeping helpers.
#
# Sourced by pulse-dispatch-worker-launch.sh. Depends on shared-constants.sh
# plus lifecycle, dispatch ledger, status, and dedup helpers supplied by pulse.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_PULSE_DISPATCH_WORKER_GATES_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_WORKER_GATES_LOADED=1

if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_dlw_gates_path="${BASH_SOURCE[0]%/*}"
	[[ "$_dlw_gates_path" == "${BASH_SOURCE[0]}" ]] && _dlw_gates_path="."
	SCRIPT_DIR="$(cd "$_dlw_gates_path" && pwd)"
	unset _dlw_gates_path
fi

# shellcheck source=shared-constants.sh
# shellcheck disable=SC1091  # This module's directory is resolved at runtime.
source "${BASH_SOURCE[0]%/*}/shared-constants.sh"
# Reuse the launcher's effort precedence without triggering model selection.
# shellcheck source=headless-runtime-model.sh
source "${BASH_SOURCE[0]%/*}/headless-runtime-model.sh"
# Names-only admission shared with the early candidate filter.
# shellcheck source=pulse-dispatch-lib-candidates.sh
source "${BASH_SOURCE[0]%/*}/pulse-dispatch-lib-candidates.sh"

#######################################
# Transition a durably registered live worker from queued to in-progress.
#
# Args: issue_number, repo_slug, self_login, worker_pid
# Returns: 0=transition confirmed by mutation command, 1=worker/status unavailable
#######################################
_dlw_mark_worker_in_progress() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	local worker_pid="$4"

	[[ "$worker_pid" =~ ^[0-9]+$ ]] || return 1
	if ! kill -0 "$worker_pid" 2>/dev/null; then
		echo "[dispatch_with_dedup] Worker registration for #${issue_number} has non-live PID ${worker_pid}; retaining status:queued for recovery" >>"$LOGFILE"
		return 1
	fi
	if ! declare -F transition_owned_issue_status >/dev/null 2>&1; then
		echo "[dispatch_with_dedup] Cannot transition #${issue_number} to status:in-progress: ownership-transition helper unavailable" >>"$LOGFILE"
		return 1
	fi
	if ! transition_owned_issue_status "$issue_number" "$repo_slug" "$self_login" \
		"queued" "in-progress" >/dev/null 2>&1; then
		echo "[dispatch_with_dedup] Failed to transition registered worker #${issue_number} to status:in-progress; retaining queued recovery signal" >>"$LOGFILE"
		return 1
	fi
	echo "[dispatch_with_dedup] Registered live worker PID ${worker_pid} for #${issue_number}; transitioned status:queued to status:in-progress" >>"$LOGFILE"
	return 0
}

#######################################
# Post-launch bookkeeping: dispatch-ledger registration, the deterministic
# "Dispatching worker" comment on the issue, stagger delay, and claim-comment
# retention logging.
#
# Stagger (GH#17549): reduces SQLite write contention on opencode.db
# (busy_timeout=0). Without it, batches of 8+ workers all hit the DB
# simultaneously, causing SQLITE_BUSY → silent mid-turn death. The stagger
# happens after the dispatch comment is posted. A fast worker can publish its
# terminal lease before this parent reaches the audit write, so the marker
# carries the exact dispatch identity for order-independent reconciliation.
#
# Dispatch comment (GH#15317): posted from the dispatcher, NOT from the
# worker LLM session. Previously, the worker was responsible for posting
# this comment — but workers could crash before posting, leaving no
# persistent signal. Without this signal, Layer 5 (has_dispatch_comment)
# had nothing to find, and the issue would be re-dispatched every pulse
# cycle. Evidence: webapp #2051 accumulated 29 DISPATCH_CLAIM comments
# over 6 hours because workers kept dying before posting.
#
# Claim comment retention (GH#17503): claim comments are NEVER deleted —
# they form the persistent audit trail and are respected as the primary
# dedup lock for 30 minutes. The deferred deletion that previously ran
# here (GH#17497) was the root cause of duplicate dispatches. Evidence:
# GH#17503 — 6 dispatches from marcusquinn + 1 from alex-solovyev,
# producing 2 duplicate PRs (#17512, #17513). This helper clears
# `_claim_comment_id` (dynamically-scoped from dispatch_with_dedup) once
# the retention message is logged so subsequent dispatches start fresh.
#
# Arguments: issue_number, repo_slug, self_login, worker_pid, session_key,
#            dispatch_tier, selected_model, worker_worktree_path
#######################################
_dlw_post_launch_hooks() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	local worker_pid="$4"
	local session_key="$5"
	local dispatch_tier="$6"
	local selected_model="$7"
	local worker_worktree_path="${8:-}"
	local attempt_id="${9:-}"

	# Record in dispatch ledger (with tier telemetry)
	local ledger_helper="${SCRIPT_DIR}/dispatch-ledger-helper.sh"
	local ledger_registered=0
	if [[ -x "$ledger_helper" ]]; then
		if "$ledger_helper" register --session-key "$session_key" \
			--issue "$issue_number" --repo "$repo_slug" \
			--pid "$worker_pid" --tier "$dispatch_tier" \
			--model "$selected_model" --lease-token "${_claim_lease_token:-}" \
			--attempt-id "$attempt_id" \
			--device-id "${_claim_lease_device:-}" --worktree "$worker_worktree_path" 2>/dev/null; then
			ledger_registered=1
		else
			echo "[dispatch_with_dedup] Failed to register worker PID ${worker_pid} for #${issue_number}; retaining status:queued for recovery" >>"$LOGFILE"
		fi
	else
		echo "[dispatch_with_dedup] Dispatch ledger helper unavailable for #${issue_number}; retaining status:queued for recovery" >>"$LOGFILE"
	fi
	if [[ "$ledger_registered" -eq 1 ]]; then
		_dlw_mark_worker_in_progress "$issue_number" "$repo_slug" "$self_login" "$worker_pid" || true
	fi

	local dispatch_comment_body
	local display_model="${selected_model:-auto-select (ordered fallback)}"
	local display_effort="resolved at launch"
	if [[ -n "$selected_model" ]]; then
		display_effort=$(resolve_headless_variant worker "$dispatch_tier" "$selected_model")
		display_effort="${display_effort:-runtime default}"
	fi
	local aidevops_version="$AIDEVOPS_UNKNOWN_VERSION" opencode_version="$AIDEVOPS_UNKNOWN_VERSION"
	if declare -F aidevops_find_version >/dev/null 2>&1; then
		aidevops_version=$(aidevops_find_version 2>/dev/null || printf '%s' "$AIDEVOPS_UNKNOWN_VERSION")
	fi
	if declare -F _detect_opencode_version >/dev/null 2>&1; then
		opencode_version=$(_detect_opencode_version 2>/dev/null || printf '%s' "")
		opencode_version="${opencode_version:-$AIDEVOPS_UNKNOWN_VERSION}"
	fi
	dispatch_comment_body="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
Dispatching worker (deterministic).
<!-- aidevops:dispatch lease_token=${_claim_lease_token:-legacy} device=${_claim_lease_device:-legacy} session=${session_key} attempt_id=${attempt_id:-unknown} claim_id=${_claim_comment_id:-0} -->
- **Worker PID**: ${worker_pid}
- **Model**: ${display_model}
- **Tier**: ${dispatch_tier}
- **Effort**: ${display_effort}
- **Runner**: ${self_login}
- **aidevops**: $(_dlw_display_version_or_unknown "$aidevops_version")
- **OpenCode**: $(_dlw_display_version_or_unknown "$opencode_version")
- **Issue**: #${issue_number}
<!-- ops:end -->"
	gh api "repos/${repo_slug}/issues/${issue_number}/comments" \
		--method POST --field body="$dispatch_comment_body" \
		>/dev/null 2>>"$LOGFILE" || {
		echo "[dispatch_with_dedup] Warning: failed to post deterministic dispatch comment for #${issue_number}" >>"$LOGFILE"
	}

	# _claim_comment_id is dynamically scoped from dispatch_with_dedup through
	# _dispatch_launch_worker into this helper — assignment without `local`
	# propagates up the stack, matching the pre-GH#18654 behavior.
	if [[ -n "$_claim_comment_id" ]]; then
		echo "[dispatch_with_dedup] Claim comment ${_claim_comment_id} retained for audit trail on #${issue_number} (GH#17503)" >>"$LOGFILE"
		_claim_comment_id=""
	fi

	local stagger_delay="${PULSE_DISPATCH_STAGGER_SECONDS:-8}"
	sleep "$stagger_delay"
	return 0
}

#######################################
# Hold dispatch when a reused worker branch repeatedly orphaned.
#
# The branch-specific check lives in dispatch-dedup-helper.sh so tests and
# ad-hoc diagnosis can exercise it directly. It runs after worktree
# pre-creation because only then do we know whether dispatch is reusing the same
# issue-linked branch or creating a fresh branch. A new branch therefore does
# not inherit an old branch's orphan count.
#
# Args: $1 = issue number, $2 = repo slug, $3 = worker worktree branch,
#       $4 = 1 when the branch was reused, 0 for a freshly-created branch,
#       $5 = TODO.md path for remote-child reconciliation (optional),
#       $6 = worker worktree path for orphan recovery probes (optional)
# Returns: exit 0 if dispatch should be held, exit 1 if safe to continue
#######################################
_dlw_check_worker_branch_orphan_loop() {
	local issue_number="$1"
	local repo_slug="$2"
	local worker_worktree_branch="$3"
	local worker_worktree_reused="${4:-0}"
	local todo_file="${5:-TODO.md}"
	local worker_worktree_path="${6:-}"

	[[ "$worker_worktree_reused" == "1" ]] || return 1
	[[ -n "$worker_worktree_branch" ]] || return 1

	local dedup_helper="${SCRIPT_DIR}/dispatch-dedup-helper.sh"
	[[ -x "$dedup_helper" ]] || return 1

	local orphan_loop_out=""
	if orphan_loop_out=$("$dedup_helper" check-orphan-loop "$issue_number" "$repo_slug" "$worker_worktree_branch" "$todo_file" "$worker_worktree_path" 2>/dev/null); then
		if [[ "$orphan_loop_out" == *"WORKER_BRANCH_ORPHAN_AUTO_RECOVERED"* ]]; then
			echo "[dispatch_with_dedup] Auto-recovered orphan branch for #${issue_number} in ${repo_slug}: ${orphan_loop_out}" >>"$LOGFILE"
			return 1
		fi
		echo "[dispatch_with_dedup] Dispatch held for #${issue_number} in ${repo_slug}: ${orphan_loop_out}" >>"$LOGFILE"
		return 0
	fi

	return 1
}

_dlw_min_worker_floor_active() {
	local active_workers="" min_worker_floor=""
	active_workers=$(count_active_workers 2>/dev/null || echo 0)
	[[ "$active_workers" =~ ^[0-9]+$ ]] || active_workers=0
	min_worker_floor="${AIDEVOPS_MIN_WORKER_CONCURRENCY:-}"
	if [[ -z "$min_worker_floor" ]] && declare -F config_get >/dev/null 2>&1; then
		min_worker_floor=$(config_get "orchestration.min_worker_concurrency" "6")
	fi
	[[ -n "$min_worker_floor" ]] || min_worker_floor=6
	if ! [[ "$min_worker_floor" =~ ^[0-9]+$ ]]; then
		min_worker_floor=6
	fi
	((min_worker_floor > 0 && active_workers < min_worker_floor)) && return 0
	return 1
}

_dlw_headless_state_dir() {
	printf '%s' "${AIDEVOPS_HEADLESS_RUNTIME_DIR:-${HOME}/.aidevops/.agent-workspace/headless-runtime}"
	return 0
}

_dlw_canary_last_failure_reason() {
	local state_dir="" reason_file="" reason=""
	state_dir=$(_dlw_headless_state_dir)
	reason_file="${state_dir}/canary-last-fail.reason"
	reason=$(cat "$reason_file" 2>/dev/null || printf '%s' "transient")
	printf '%s' "$reason"
	return 0
}

_dlw_canary_failure_is_soft() {
	local reason="$1"
	# GH#40765: model_unavailable is deliberately not soft. A bypass claimed
	# the issue and launched a worker whose own selection then found the
	# just-backed-off model with no same-tier fallback, so it released the
	# claim as worker_not_launched on every cycle. _dlw_canary_preflight now
	# retries the canary on the next same-tier candidate or skips before claim.
	case "$reason" in
		inconclusive | overload | provider_error | rate_limit | timeout | transient)
			return 0
			;;
	esac
	return 1
}

#######################################
# GH#40765: true when the canary that just ran failed because the probed model
# is not entitled (model_unavailable). The canary records a model-only backoff
# for that model, so the rejected candidate cannot be selected again until the
# backoff expires. Only a failure written after this attempt started counts,
# so a stale reason file never triggers the fallback path.
# Args: canary exit code, epoch seconds when the canary attempt started
# Returns: 0 when the canary failure is a fresh model_unavailable, 1 otherwise
#######################################
_dlw_canary_model_unavailable_since() {
	local canary_rc="$1"
	local started_at="$2"
	local fail_file="" fail_epoch=""
	[[ "$canary_rc" =~ ^[0-9]+$ && "$started_at" =~ ^[0-9]+$ ]] || return 1
	# 0 passed; 75/78 mean selection found no candidate, not a probe rejection.
	case "$canary_rc" in 0 | 75 | 78) return 1 ;; esac
	[[ "$(_dlw_canary_last_failure_reason)" == "model_unavailable" ]] || return 1
	fail_file="$(_dlw_headless_state_dir)/canary-last-fail"
	fail_epoch=$(cat "$fail_file" 2>/dev/null || printf '%s' "0")
	[[ "$fail_epoch" =~ ^[0-9]+$ ]] || return 1
	[[ "$fail_epoch" -ge "$started_at" ]] || return 1
	return 0
}

#######################################
# GH#40765: after a canary passed on a fallback because the dispatcher's first
# pick was rejected as model_unavailable, point the dispatch at the candidate
# the worker will actually use (the rejected model is backed off), so the
# dispatch comment and worker launch no longer name the unusable model.
# Honours the A/B routing table the original pick used. Best-effort.
# Args: dispatch model tier
#######################################
_dlw_refresh_selected_model_after_fallback() {
	local tier="$1"
	local fallback_model=""
	local select_rc=0
	if [[ -n "${_DLW_AB_ROUTING_TABLE:-}" ]]; then
		fallback_model=$(AIDEVOPS_MODEL_ROUTING_TABLE="$_DLW_AB_ROUTING_TABLE" \
			"$HEADLESS_RUNTIME_HELPER" select --role worker --tier "$tier" 2>/dev/null) || select_rc=$?
	else
		fallback_model=$("$HEADLESS_RUNTIME_HELPER" select --role worker --tier "$tier" 2>/dev/null) || select_rc=$?
	fi
	if [[ "$select_rc" -eq 75 || "$select_rc" -eq 78 ]]; then
		return 75
	fi
	[[ -n "$fallback_model" ]] && _DLW_SELECTED_MODEL="$fallback_model"
	return 0
}

_dlw_recent_worker_evidence() {
	local ttl="" ledger_file=""
	ttl="${CANARY_SOFT_FAILURE_RECENT_SUCCESS_TTL_SECONDS:-900}"
	[[ "$ttl" =~ ^[0-9]+$ ]] || ttl=900
	ledger_file="${AIDEVOPS_DISPATCH_LEDGER_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/dispatch-ledger.jsonl"
	[[ -f "$ledger_file" ]] || return 1
	python3 - "$ledger_file" "$ttl" <<'PY'
import json
import sys
from datetime import datetime, timezone

ledger_path = sys.argv[1]
ttl = int(sys.argv[2])
now = datetime.now(timezone.utc).timestamp()
allowed = {"in-flight", "completed"}

def parse_ts(value):
    if not value:
        return 0
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except Exception:
        return 0

try:
    with open(ledger_path, "r", encoding="utf-8") as handle:
        for raw in handle:
            try:
                entry = json.loads(raw)
            except Exception:
                continue
            if entry.get("status") not in allowed:
                continue
            stamp = parse_ts(entry.get("updated_at") or entry.get("dispatched_at"))
            if stamp and 0 <= now - stamp <= ttl:
                sys.exit(0)
except FileNotFoundError:
    pass
sys.exit(1)
PY
	return $?
}

_dlw_allow_soft_canary_failure() {
	local reason="$1"
	_dlw_canary_failure_is_soft "$reason" || return 1
	if _dlw_min_worker_floor_active; then
		return 0
	fi
	_dlw_recent_worker_evidence || return 1
	return 0
}

_dlw_claim_lock_after_canary() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	local _ds_t0
	# Re-read declarations immediately before the first persistent claim write.
	# repo_path is dynamically scoped by _dispatch_launch_worker, as are
	# the other launch gate inputs. Missing context must fail closed too.
	[[ -n "${repo_path:-}" ]] || return 1
	# shellcheck source=runner-capability-helper.sh
	source "${SCRIPT_DIR}/runner-capability-helper.sh"
	_ds_t0=$(_ds_now_ns)
	local capability_rc=0
	runner_capability_check_fresh "${repo_path:-}" "$issue_number" "$repo_slug" "$LOGFILE" || capability_rc=$?
	_ds_record "$issue_number" "$repo_slug" "preclaim_issue_read" "$_ds_t0"
	[[ "$capability_rc" -eq 0 ]] || return 1

	# t3549: acquire the cross-runner GitHub claim only after the canary proves
	# this runtime can start. Otherwise canary timeout storms publish persistent
	# DISPATCH_CLAIM audit noise even though no worker process will exist.
	_ds_t0=$(_ds_now_ns)
	if _dedup_layer7_claim_lock "$issue_number" "$repo_slug" "$self_login"; then
		_ds_record "$issue_number" "$repo_slug" "claim_lock" "$_ds_t0"
		return 1
	fi
	_ds_record "$issue_number" "$repo_slug" "claim_lock" "$_ds_t0"
	return 0
}

#######################################
# t19116: take this round's launch slot immediately before the first
# persistent claim write, then claim. With every slot held, defer with the
# GH#34428 rc: no claim, fast-fail, backoff or negative cache is recorded, and
# _release_dispatch_claim_on_abort is a no-op because no claim exists yet.
# A failed claim returns 2 and the parallel loop releases the slot.
# Args: issue number, repo slug, self login
# Returns: 0 claimed, 75 deferred (slot full), 2 claim failed
#######################################
_dlw_claim_slot_and_lock() {
	local issue_number="$1" repo_slug="$2" self_login="$3"
	if declare -F _dispatch_launch_slot_acquire >/dev/null 2>&1 &&
		! _dispatch_launch_slot_acquire "$issue_number" "$repo_slug"; then
		echo "[pulse-wrapper] Dispatch_max: deferring #${issue_number} (${repo_slug}) — every launch slot this round is held; no claim written, retry next round (t19116)" >>"$LOGFILE"
		if declare -F _dispatch_stats_increment >/dev/null 2>&1; then
			_dispatch_stats_increment "dispatch_candidate_deferred_launch_slot"
		fi
		return "${_DISPATCH_CYCLE_BUDGET_DEFER_RC:-75}"
	fi
	_DEDUP_LAYER7_BLOCK_REASON=""
	if ! _dlw_claim_lock_after_canary "$issue_number" "$repo_slug" "$self_login"; then
		# GH#41242: name a local interactive-ownership block, not a lock failure.
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "${_DEDUP_LAYER7_BLOCK_REASON:-claim_lock_failed}" 2 || return $?
	fi
	return 0
}

#######################################
# GH#40143: tier-unavailable markers. A canary exit 75/78 proves that no model
# in the tier is selectable on this runner; later same-tier candidates would
# spend the whole pre-dispatch gate ceremony (~30-40 s of GitHub reads) only
# to fail the same canary. Markers live beside the canary state, hold
# "<epoch>\t<tier_selection_unavailable line>", and expire after
# PULSE_TIER_UNAVAILABLE_TTL_SECONDS (default 120; 0 disables deferral).
#######################################
_dlw_tier_unavailable_dir() {
	printf '%s/tier-unavailable' "$(_dlw_headless_state_dir)"
	return 0
}

# Print the last GH#40140 tier_selection_unavailable line read from stdin.
_dlw_tier_selection_reasons_line() {
	grep -Eo 'tier_selection_unavailable tier=[^ ]+ reasons=[^ ]+( hint=[^ ]+)?' | tail -n 1
	return 0
}

_dlw_tier_unavailable_record() {
	local tier="$1" reason_line="${2:-}" dir="" tmp=""
	case "$tier" in simple | standard | thinking) ;; *) return 0 ;; esac
	dir=$(_dlw_tier_unavailable_dir)
	mkdir -p "$dir" 2>/dev/null || return 0
	tmp=$(mktemp "${dir}/.${tier}.XXXXXX" 2>/dev/null) || return 0
	if printf '%s\t%s\n' "$(date +%s)" "$reason_line" >"$tmp" 2>/dev/null; then
		mv -f "$tmp" "${dir}/${tier}" 2>/dev/null || rm -f "$tmp"
	else
		rm -f "$tmp"
	fi
	return 0
}

_dlw_tier_unavailable_clear() {
	local tier="$1"
	case "$tier" in simple | standard | thinking) ;; *) return 0 ;; esac
	rm -f "$(_dlw_tier_unavailable_dir)/${tier}" 2>/dev/null || true
	return 0
}

# Print "<age>\t<reasons>" for a fresh marker. Returns 1 when absent or expired.
_dlw_tier_unavailable_fresh() {
	local tier="$1" file="" line="" stamp="" now="" ttl="${PULSE_TIER_UNAVAILABLE_TTL_SECONDS:-120}"
	[[ "$ttl" =~ ^[0-9]+$ ]] || ttl=120
	file="$(_dlw_tier_unavailable_dir)/${tier}"
	[[ -f "$file" ]] || return 1
	IFS= read -r line <"$file" || [[ -n "$line" ]] || return 1
	stamp="${line%%$'\t'*}"
	[[ "$stamp" =~ ^[0-9]+$ ]] || return 1
	now=$(date +%s)
	if [[ "$now" -lt "$stamp" || "$((now - stamp))" -ge "$ttl" ]]; then
		return 1
	fi
	printf '%s\t%s\n' "$((now - stamp))" "${line#*$'\t'}"
	return 0
}

# Probe one tier locally with select (no model call, no GitHub read) and update
# its tier-unavailable marker. Returns 0 when freshly unavailable, 1 otherwise.
_dlw_tier_unavailable_probe_one() {
	local tier="$1" probe_rc=0 probe_err="" reason_line=""
	if _dlw_tier_unavailable_fresh "$tier" >/dev/null; then
		return 0
	fi
	[[ -n "${HEADLESS_RUNTIME_HELPER:-}" && -x "$HEADLESS_RUNTIME_HELPER" ]] || return 1
	probe_err=$("$HEADLESS_RUNTIME_HELPER" select --role worker --tier "$tier" 2>&1 >/dev/null) || probe_rc=$?
	if [[ "$probe_rc" -eq 75 || "$probe_rc" -eq 78 ]]; then
		reason_line=$(printf '%s\n' "$probe_err" | _dlw_tier_selection_reasons_line) || reason_line=""
		_dlw_tier_unavailable_record "$tier" "$reason_line"
		return 0
	fi
	if [[ "$probe_rc" -eq 0 ]]; then
		_dlw_tier_unavailable_clear "$tier"
	fi
	return 1
}

# Tier policy only raises a tier before launch (simple -> standard body-shape
# guard, self-hosting -> thinking), so the canary may run any tier above the
# one that failed. Probe those locally with select (no model call) so the
# deferral below can prove every reachable tier is unselectable.
_dlw_tier_unavailable_probe_higher() {
	local failed_tier="$1" tier="" above=0
	for tier in simple standard thinking; do
		if [[ "$above" -eq 0 ]]; then
			[[ "$tier" == "$failed_tier" ]] && above=1
			continue
		fi
		_dlw_tier_unavailable_probe_one "$tier" || true
	done
	return 0
}

# GH#42012: pre-probe local tier availability once before a dispatch wave so
# exhausted pools (e.g. oauth_pool_exhausted) populate fresh markers before
# parallel subshells run full GitHub pre-dispatch gates. Probes thinking first
# (healthy path: 1 local select); probes standard/simple only if thinking is
# unselectable. Returns 0 to short-circuit the wave when all three tiers are
# unselectable and no candidate carries a model_override, 1 to proceed.
_dlw_tier_unavailable_preprobe_wave() {
	local candidates_file="${1:-}" ttl="${PULSE_TIER_UNAVAILABLE_TTL_SECONDS:-120}"
	[[ "$ttl" =~ ^[0-9]+$ ]] || ttl=120
	[[ "$ttl" -gt 0 ]] || return 1
	[[ -n "${HEADLESS_RUNTIME_HELPER:-}" && -x "$HEADLESS_RUNTIME_HELPER" ]] || return 1
	_dlw_tier_unavailable_probe_one "thinking" || return 1
	_dlw_tier_unavailable_probe_one "standard" || return 1
	_dlw_tier_unavailable_probe_one "simple" || return 1
	if [[ -n "$candidates_file" && -s "$candidates_file" ]] &&
		jq -e 'select((.model_override // "") != "")' "$candidates_file" >/dev/null 2>&1; then
		return 1
	fi
	local cached="" wave_reasons=""
	cached=$(_dlw_tier_unavailable_fresh "standard" 2>/dev/null || _dlw_tier_unavailable_fresh "thinking" 2>/dev/null || true)
	[[ -n "$cached" ]] && wave_reasons="${cached#*$'\t'}"
	if declare -F _dispatch_stats_increment >/dev/null 2>&1; then
		_dispatch_stats_increment "dispatch_wave_skipped_all_tiers_unavailable"
	fi
	echo "[pulse-wrapper] Dispatch_max: skipping wave — all worker tiers currently unselectable (simple, standard, thinking); zero candidate gates spent (GH#42012)${wave_reasons:+ [${wave_reasons}]}" >>"$LOGFILE"
	return 0
}

#######################################
# GH#40143: defer a candidate before the dedup/eligibility gate ceremony when
# its tier and every tier policy could raise it to are unselectable here.
# A model_override pins a concrete model, so it defers only when that model is
# one of the excluded candidates named by the cached reasons line.
# Args: issue number, repo slug, issue meta JSON, repo path, issue title,
#       prompt, model override
# Returns: 0 defer (logged + counted), 1 proceed
#######################################
_dlw_tier_unavailable_defers_candidate() {
	local issue_number="$1" repo_slug="$2" issue_meta_json="$3" repo_path="$4"
	local issue_title="$5" prompt="$6" model_override="$7"
	# Healthy path is one stat: every reachable tier set includes thinking.
	_dlw_tier_unavailable_fresh thinking >/dev/null || return 1

	local labels_csv="" early_tier="" tier="" cached="" age="" reason_line="" reached=0
	[[ -n "$issue_meta_json" ]] || issue_meta_json='{}'
	labels_csv=$(jq -r '[.labels[]?.name] | join(",")' <<<"$issue_meta_json" 2>/dev/null) || labels_csv=""
	_dlw_resolve_dispatch_tier "$labels_csv" "$model_override" "$repo_path" "$issue_title" "$prompt"
	early_tier="$_DLW_DISPATCH_MODEL_TIER"
	case "$early_tier" in simple | standard | thinking) ;; *) return 1 ;; esac
	for tier in simple standard thinking; do
		[[ "$tier" == "$early_tier" ]] && reached=1
		[[ "$reached" -eq 1 ]] || continue
		cached=$(_dlw_tier_unavailable_fresh "$tier") || return 1
		if [[ "$tier" == "$early_tier" ]]; then
			age="${cached%%$'\t'*}"
			reason_line="${cached#*$'\t'}"
		fi
	done

	if [[ -n "$model_override" ]]; then
		local reasons_key=" reasons="
		[[ "$reason_line" == *"$reasons_key"* ]] || return 1
		local candidates="${reason_line#*"$reasons_key"}"
		candidates="${candidates%% *}"
		case ";${candidates};" in
		*";${model_override}=selectable;"*) return 1 ;;
		*";${model_override}="*) ;;
		*) return 1 ;;
		esac
	fi

	if declare -F _dispatch_stats_increment >/dev/null 2>&1; then
		_dispatch_stats_increment "dispatch_candidate_deferred_tier_unavailable"
	fi
	echo "[dispatch_with_dedup] Deferring #${issue_number} in ${repo_slug} — tier_unavailable_deferred tier=${early_tier} (canary proved no selectable model ${age}s ago); no gate, claim or worktree, retry next cycle (GH#40143)${reason_line:+ [${reason_line}]}" >>"$LOGFILE"
	return 0
}

#######################################
# GH#40765: run the worker canary, re-running it (bounded by
# PULSE_CANARY_MODEL_FALLBACK_ATTEMPTS, default 3) while it fails with a fresh
# model_unavailable. Each rejection backs that model off, so the re-run's
# selection moves to the next same-tier candidate, or exits 75/78 when none is
# left, instead of the dispatcher claiming an issue for a doomed worker.
# Reads the caller's _canary_cmd / _canary_env arrays (dynamic scope).
# Args: issue number, repo slug, worker log, dispatch model tier
# Sets: _DLW_CANARY_RC, _DLW_CANARY_LOG_OFFSET (worker_log size before the
#       last run), _DLW_CANARY_STARTED (epoch of the last run),
#       _DLW_CANARY_FALLBACKS (re-runs performed)
#######################################
_dlw_run_canary_with_model_fallback() {
	local issue_number="$1"
	local repo_slug="$2"
	local worker_log="$3"
	local dispatch_model_tier="$4"
	local fallback_max="${PULSE_CANARY_MODEL_FALLBACK_ATTEMPTS:-3}"
	[[ "$fallback_max" =~ ^[0-9]+$ ]] || fallback_max=3
	_DLW_CANARY_FALLBACKS=0
	while :; do
		_DLW_CANARY_LOG_OFFSET=0
		if [[ -f "$worker_log" ]]; then
			_DLW_CANARY_LOG_OFFSET=$(wc -c <"$worker_log" 2>/dev/null | tr -d '[:space:]') || _DLW_CANARY_LOG_OFFSET=0
			[[ "$_DLW_CANARY_LOG_OFFSET" =~ ^[0-9]+$ ]] || _DLW_CANARY_LOG_OFFSET=0
		fi
		_DLW_CANARY_STARTED=$(date +%s)
		_DLW_CANARY_RC=0
		env "${_canary_env[@]}" "${_canary_cmd[@]}" >>"$worker_log" 2>&1 || _DLW_CANARY_RC=$?
		_dlw_canary_model_unavailable_since "$_DLW_CANARY_RC" "$_DLW_CANARY_STARTED" || break
		[[ "$_DLW_CANARY_FALLBACKS" -lt "$fallback_max" ]] || break
		_DLW_CANARY_FALLBACKS=$((_DLW_CANARY_FALLBACKS + 1))
		echo "[dispatch_with_dedup] #${issue_number} in ${repo_slug}: canary model rejected as model_unavailable in tier ${dispatch_model_tier}; model backed off, retrying same-tier fallback ${_DLW_CANARY_FALLBACKS}/${fallback_max} (GH#40765)" >>"$LOGFILE"
	done
	return 0
}

_dlw_canary_preflight() {
	local issue_number="$1"
	local repo_slug="$2"
	local worker_log="$3"
	local dispatch_model_tier="$4"
	local selected_model="$5"
	_DLW_CANARY_SOFT_BYPASS_REASON=""

	local -a _canary_cmd=("$HEADLESS_RUNTIME_HELPER" canary --role worker --tier "$dispatch_model_tier")
	if [[ -n "$selected_model" ]]; then
		# GH#38717: the worker receives this pick as --initial-model, a
		# same-tier preference; probe it with the same semantics.
		_canary_cmd+=(--initial-model "$selected_model")
	fi
	local -a _canary_env=()
	if _dlw_min_worker_floor_active; then
		_canary_env+=(AIDEVOPS_MIN_WORKER_FLOOR_BYPASS_ACTIVE=1)
		echo "[dispatch_with_dedup] #${issue_number} in ${repo_slug}: minimum worker floor active — canary still checks runtime/model health only" >>"$LOGFILE"
	fi

	# _canary_cmd and _canary_env are read by the runner through dynamic scope.
	_dlw_run_canary_with_model_fallback "$issue_number" "$repo_slug" "$worker_log" "$dispatch_model_tier"
	local canary_rc="$_DLW_CANARY_RC" canary_log_offset="$_DLW_CANARY_LOG_OFFSET"
	local canary_started="$_DLW_CANARY_STARTED" fallback_attempts="$_DLW_CANARY_FALLBACKS"
	if [[ "$canary_rc" -ne 75 && "$canary_rc" -ne 78 ]]; then
		# GH#40143: only 75/78 prove the tier unselectable. Clearing on any
		# other outcome is the safe direction: candidates take the full path.
		_dlw_tier_unavailable_clear "$dispatch_model_tier"
	fi
	if [[ "$canary_rc" -eq 0 ]]; then
		if [[ "$fallback_attempts" -ne 0 ]] && ! _dlw_refresh_selected_model_after_fallback "$dispatch_model_tier"; then
			echo "[dispatch_with_dedup] Skipping #${issue_number} in ${repo_slug} — no selectable model in tier ${dispatch_model_tier} after same-tier fallback; no claim or dispatch comment, will retry next cycle (GH#40765)" >>"$LOGFILE"
			return 1
		fi
		return 0
	fi

	if [[ "$canary_rc" -eq 75 || "$canary_rc" -eq 78 ]]; then
		# GH#38717: no model in the dispatch tier is selectable (75 = every
		# candidate backed off, 78 = none configured). The worker would exit
		# worker_not_launched after a claim and worktree, and the shared canary
		# reason file is stale or absent, so this is never a soft failure, even
		# under the minimum worker floor.
		local selection_state="every candidate backed off or unavailable"
		[[ "$canary_rc" -eq 75 ]] || selection_state="no candidate configured"
		# GH#40140: carry this canary's per-candidate exclusion reasons (only
		# output appended by this run) so pulse.log names the cause.
		local selection_reasons=""
		selection_reasons=$(tail -c +"$((canary_log_offset + 1))" "$worker_log" 2>/dev/null |
			_dlw_tier_selection_reasons_line) || selection_reasons=""
		# GH#40143: let later candidates in this tier defer before their gates.
		_dlw_tier_unavailable_record "$dispatch_model_tier" "$selection_reasons"
		_dlw_tier_unavailable_probe_higher "$dispatch_model_tier"
		pulse_stats_increment "worker_canary_no_selectable_model_count" 2>/dev/null || true
		echo "[dispatch_with_dedup] Skipping #${issue_number} in ${repo_slug} — no selectable model in tier ${dispatch_model_tier} (${selection_state}); will retry next cycle (GH#38717)${selection_reasons:+ [${selection_reasons}]}" >>"$LOGFILE"
		return 1
	fi

	# GH#40765: fallback retries are exhausted and the last probe still hit a
	# rejected model. Never bypass: skip before the claim and dispatch comment;
	# the rejected models stay backed off and the next cycle re-selects.
	if _dlw_canary_model_unavailable_since "$canary_rc" "$canary_started"; then
		pulse_stats_increment "worker_canary_model_unavailable_count" 2>/dev/null || true
		echo "[dispatch_with_dedup] Skipping #${issue_number} in ${repo_slug} — canary model_unavailable after ${fallback_attempts} same-tier fallback attempt(s) in tier ${dispatch_model_tier}; rejected models are backed off, no claim or dispatch comment, will retry next cycle (GH#40765)" >>"$LOGFILE"
		return 1
	fi

	local canary_reason
	canary_reason=$(_dlw_canary_last_failure_reason)
	if _dlw_allow_soft_canary_failure "$canary_reason"; then
		# The detached worker repeats the canary. Carry the exact bounded
		# admission decision forward so that repeat does not turn this accepted
		# soft failure back into no_worker_process (GH#30723).
		_DLW_CANARY_SOFT_BYPASS_REASON="$canary_reason"
		if _dlw_min_worker_floor_active; then
			echo "[dispatch_with_dedup] #${issue_number} in ${repo_slug}: soft worker canary failure reason=${canary_reason} bypassed to preserve minimum worker floor (bounded t3449/t2878)" >>"$LOGFILE"
		else
			echo "[dispatch_with_dedup] #${issue_number} in ${repo_slug}: soft worker canary failure reason=${canary_reason} bypassed because recent worker evidence exists (bounded t3449)" >>"$LOGFILE"
		fi
		return 0
	fi

	pulse_stats_increment "worker_canary_preflight_failed_count" 2>/dev/null || true
	echo "[dispatch_with_dedup] Skipping #${issue_number} in ${repo_slug} — worker canary preflight failed before worktree pre-creation; will retry next cycle" >>"$LOGFILE"
	return 1
}

_dlw_opencode_storage_preflight() {
	local issue_number="$1"
	local repo_slug="$2"
	local state_dir="${HOME}/.local/share/opencode"
	local db_path="${state_dir}/opencode.db"
	local tmp_parent="${TMPDIR:-/tmp}"
	local probe_dir=""

	[[ "${AIDEVOPS_OPENCODE_STORAGE_PREFLIGHT:-1}" != "0" ]] || return 0
	[[ -d "$state_dir" ]] || return 0
	[[ -w "$state_dir" ]] || {
		echo "[dispatch_with_dedup] Skipping #${issue_number} in ${repo_slug} — OpenCode state dir is not writable: ${state_dir}" >>"$LOGFILE"
		return 1
	}
	if [[ -e "$db_path" && ! -w "$db_path" ]]; then
		echo "[dispatch_with_dedup] Skipping #${issue_number} in ${repo_slug} — OpenCode session DB is not writable" >>"$LOGFILE"
		return 1
	fi
	probe_dir=$(mktemp -d "${tmp_parent%/}/aidevops-opencode-snapshot-preflight.XXXXXX" 2>/dev/null) || {
		echo "[dispatch_with_dedup] Skipping #${issue_number} in ${repo_slug} — unable to create OpenCode snapshot temp dir under ${tmp_parent}" >>"$LOGFILE"
		return 1
	}
	if ! git -C "$probe_dir" init -q >/dev/null 2>&1; then
		rm -rf "$probe_dir" 2>/dev/null || true
		echo "[dispatch_with_dedup] Skipping #${issue_number} in ${repo_slug} — git cannot initialise temp snapshot probe" >>"$LOGFILE"
		return 1
	fi
	rm -rf "$probe_dir" 2>/dev/null || true
	return 0
}

_dlw_blocked_by_hard_stop() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_meta_json="$3"
	local repo_path="${4:-}"
	_DLW_HARD_STOP_REASON=""

	if [[ "$(type -t is_blocked_by_unresolved 2>/dev/null)" != "function" ]]; then
		_DLW_HARD_STOP_REASON="dependency-verifier-unavailable"
		echo "[dispatch_with_dedup] Hard-stop before worker bootstrap for #${issue_number} in ${repo_slug}: dependency verifier unavailable" >>"$LOGFILE"
		return 0
	fi

	local issue_body=""
	issue_body=$(printf '%s' "$issue_meta_json" | jq -r '.body // ""' 2>/dev/null) || issue_body=""
	local issue_labels=""
	issue_labels=$(printf '%s' "$issue_meta_json" | jq -c '.labels // []') || issue_labels='null'
	local issue_title=""
	issue_title=$(printf '%s' "$issue_meta_json" | jq -r '.title // ""') || issue_title=""
	if PULSE_DEP_GRAPH_REPO_PATH="$repo_path" is_blocked_by_unresolved "$issue_body" "$repo_slug" "$issue_number" "$issue_labels" "$issue_title"; then
		_DLW_HARD_STOP_REASON="dependency-unresolved"
		echo "[dispatch_with_dedup] Hard-stop before worker bootstrap for #${issue_number} in ${repo_slug}: unresolved blocked-by dependency (GH#23932)" >>"$LOGFILE"
		return 0
	fi

	_DLW_HARD_STOP_REASON="clear"
	return 1
}

_dlw_record_efficiency_guardrail() {
	local name="$1"
	case "$name" in
	guardrails.stale_positive_decisions | guardrails.dispatch_dependency_violations) ;;
	*) return 1 ;;
	esac
	if declare -F gh_record_efficiency_evidence >/dev/null 2>&1; then
		gh_record_efficiency_evidence "$name" 1 2>/dev/null || true
	fi
	return 0
}

_dlw_final_dependency_attestation() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_meta_json="$3"
	local repo_path="$4"
	if _dlw_blocked_by_hard_stop "$issue_number" "$repo_slug" "$issue_meta_json" "$repo_path"; then
		if [[ "${_DLW_HARD_STOP_REASON:-}" == "dependency-unresolved" ]]; then
			# The prebootstrap dependency decision was positive, but the live
			# action-boundary recheck now blocks. Record that stale positive while
			# still preventing the worker process from starting.
			_dlw_record_efficiency_guardrail guardrails.stale_positive_decisions
		fi
		return 1
	fi
	return 0
}

_dlw_require_dependency_attestation() {
	local attested="$1"
	local issue_number="$2"
	local repo_slug="$3"
	if [[ "$attested" == "1" ]]; then
		return 0
	fi
	_dlw_record_efficiency_guardrail guardrails.dispatch_dependency_violations
	echo "[dispatch_with_dedup] Worker spawn blocked for #${issue_number} in ${repo_slug}: final dependency attestation missing" >>"$LOGFILE"
	return 1
}

_dlw_hold_repeated_recovery_failures() {
	local issue_number="$1"
	local repo_slug="$2"
	local dedup_helper="${SCRIPT_DIR}/dispatch-dedup-helper.sh"
	local recovery_loop_out=""

	[[ -x "$dedup_helper" ]] || return 1
	if recovery_loop_out=$("$dedup_helper" check-recovery-loop "$issue_number" "$repo_slug" 2>/dev/null); then
		echo "[dispatch_with_dedup] Dispatch held for #${issue_number} in ${repo_slug}: ${recovery_loop_out}" >>"$LOGFILE"
		return 0
	fi
	return 1
}

_dlw_prebootstrap_gates() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_meta_json="$3"
	local repo_path="$4"

	if _dlw_blocked_by_hard_stop "$issue_number" "$repo_slug" "$issue_meta_json" "$repo_path"; then
		return 1
	fi
	if ! _dlw_opencode_storage_preflight "$issue_number" "$repo_slug"; then
		return 1
	fi
	if _dlw_hold_repeated_recovery_failures "$issue_number" "$repo_slug"; then
		return 1
	fi
	return 0
}

#######################################
# Prepare the worker log, then run the pre-bootstrap gates. Both steps run
# before resolve_tier_model and record entry and completion stage events, so a
# slow step stays attributable even when a per-candidate timeout kills it.
# Sets _DLW_WORKER_LOG for the launch orchestrator.
# Args: issue number, repo slug, issue metadata JSON, repo path
# Returns: 0 to continue, otherwise the pre-runtime failure return code
#######################################
_dlw_timed_log_and_prebootstrap() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_meta_json="$3"
	local repo_path="$4"
	local _ds_t0="" _ds_stage_attempt_id=""
	_DLW_WORKER_LOG=""

	_ds_t0=$(_ds_now_ns)
	_ds_stage_start "$issue_number" "$repo_slug" "setup_worker_log" "$_ds_t0" _ds_stage_attempt_id
	_DLW_WORKER_LOG=$(_dlw_setup_worker_log "$repo_slug" "$issue_number")
	_ds_record "$issue_number" "$repo_slug" "setup_worker_log" "$_ds_t0"

	_ds_t0=$(_ds_now_ns)
	_ds_stage_start "$issue_number" "$repo_slug" "prebootstrap_gates" "$_ds_t0" _ds_stage_attempt_id
	if ! _dlw_prebootstrap_gates "$issue_number" "$repo_slug" "$issue_meta_json" "$repo_path"; then
		_ds_record "$issue_number" "$repo_slug" "prebootstrap_gates" "$_ds_t0"
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "prebootstrap_gate" 2 || return $?
		return 0
	fi
	_ds_record "$issue_number" "$repo_slug" "prebootstrap_gates" "$_ds_t0"
	return 0
}

_dlw_issue_still_open_before_claim() {
	local issue_number="$1"
	local repo_slug="$2"
	local refreshed_state=""

	# GH#24437: the canonical metadata bundle is fetched before canary/model
	# preflight and may be stale by the time the dispatcher is about to publish a
	# persistent DISPATCH_CLAIM. Refresh just the issue state immediately before
	# cross-runner claim/label/worktree mutation so auto-resolved meta-issues do
	# not consume worker capacity after they close.
	refreshed_state=$(gh issue view "$issue_number" --repo "$repo_slug" \
		--json state --jq '.state // ""' | tr '[:lower:]' '[:upper:]') || refreshed_state=""
	if [[ -z "$refreshed_state" ]]; then
		echo "[dispatch_with_dedup] Warning: unable to refresh issue state for #${issue_number} in ${repo_slug} before claim; proceeding with prior dispatch gates" >>"$LOGFILE"
		return 0
	fi
	if [[ "$refreshed_state" != "OPEN" ]]; then
		echo "[dispatch_with_dedup] Dispatch blocked for #${issue_number} in ${repo_slug}: refreshed issue state before claim is ${refreshed_state} (GH#24437)" >>"$LOGFILE"
		return 1
	fi

	return 0
}

_dlw_preclaim_state_refresh_or_skip() {
	local issue_number="$1"
	local repo_slug="$2"
	local _ds_t0

	_ds_t0=$(_ds_now_ns)
	if ! _dlw_issue_still_open_before_claim "$issue_number" "$repo_slug"; then
		_ds_record "$issue_number" "$repo_slug" "preclaim_state_refresh" "$_ds_t0"
		return 1
	fi
	_ds_record "$issue_number" "$repo_slug" "preclaim_state_refresh" "$_ds_t0"

	return 0
}

#######################################
# Record why dispatch stopped before the canonical worker runtime started.
# Canonical runtime metrics must not include attempts that never crossed the
# runtime boundary, so this evidence remains in the issue-correlated dispatch
# stage stream and pulse log.
# Args: issue number, repo slug, low-cardinality reason, return code
#######################################
_dlw_pre_runtime_failure() {
	local issue_number="$1"
	local repo_slug="$2"
	local reason="$3"
	local return_code="${4:-2}"
	_DLW_LAST_PRE_RUNTIME_FAILURE="$reason"
	local failure_started_ns=""
	failure_started_ns=$(_ds_now_ns)
	_ds_record "$issue_number" "$repo_slug" "pre_runtime_failure:${reason}" "$failure_started_ns"
	echo "[dispatch_with_dedup] PRE_RUNTIME_FAILURE issue=${issue_number} repo=${repo_slug} reason=${reason}" >>"$LOGFILE"
	return "$return_code"
}

#######################################
# Stage-boundary check against the fixed prelaunch deadline set by
# _dlw_begin_prelaunch (a local of _dispatch_launch_worker). Mode
# "publication" (GH#35602) also requires the reserve that queued ownership
# publication, the live open-issue guard and spawn need, so ownership is
# never published when the remaining budget cannot reach spawn. The reserve
# never slides the deadline. AIDEVOPS_DISPATCH_PUBLICATION_RESERVE_SECONDS:
# default 75 (assign_and_label max ~51 s + live guard/spawn ~25 s); 0 = off.
# Args: issue number, repo slug, optional mode ("publication")
#######################################
_dlw_prelaunch_budget_available() {
	local issue_number="$1" repo_slug="$2" mode="${3:-}"
	local reserve=0 remaining=0
	[[ "${prelaunch_deadline:-0}" -gt 0 ]] || return 0
	remaining=$((prelaunch_deadline - SECONDS))
	if [[ "$remaining" -le 0 ]]; then
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "prelaunch_budget_exhausted" 2
		return $?
	fi
	if [[ "$mode" == "publication" ]]; then
		reserve="${AIDEVOPS_DISPATCH_PUBLICATION_RESERVE_SECONDS:-75}"
		[[ "$reserve" =~ ^[0-9]{1,3}$ ]] || reserve=75
		if [[ "$remaining" -lt "$((10#$reserve))" ]]; then
			_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "prelaunch_reserve_insufficient" 2
			return $?
		fi
	fi
	return 0
}

# GH#41344: exit status that _dlw_run_bounded_stage returns on a missed deadline
# (GNU timeout convention, same as timeout_sec).
_DLW_STAGE_TIMEOUT_RC=124

#######################################
# Seconds a single prelaunch stage may run: the smaller of its cap and what is
# left of the fixed prelaunch deadline (set by _dlw_begin_prelaunch). A stage
# starting with no budget left still gets one second, so the explicit stage
# budget check, not an instant kill, reports the exhaustion.
# Args: cap seconds (invalid values fall back to 120)
# Stdout: bound in seconds
#######################################
_dlw_stage_bound_seconds() {
	local cap="${1:-120}" remaining=0
	[[ "$cap" =~ ^[1-9][0-9]{0,3}$ ]] || cap=120
	if [[ "${prelaunch_deadline:-0}" =~ ^[1-9][0-9]*$ ]]; then
		remaining=$((prelaunch_deadline - SECONDS))
		[[ "$remaining" -ge 1 ]] || remaining=1
		[[ "$remaining" -ge "$cap" ]] || cap="$remaining"
	fi
	printf '%s\n' "$cap"
	return 0
}

#######################################
# Run one external prelaunch command as an instrumented, deadline-bounded stage
# (GH#41344). A comment-bloated issue made the post-lock stages stall silently
# until the 600 s per-candidate watchdog killed the whole dispatch (rc=124, no
# PRE_RUNTIME_FAILURE, claim lease expiring without a reason). This wrapper:
#   - writes a stage "start" record, so a hung stage shows as start-without-
#     complete in dispatch-stages.tsv;
#   - bounds the command with timeout_sec at min(cap, remaining prelaunch budget);
#   - logs one `stage=... elapsed_s=...` pulse-log line when the stage is slow
#     (AIDEVOPS_DISPATCH_SLOW_STAGE_LOG_SECONDS, default 15) or misses its
#     deadline, so the stalled call is attributable from pulse.log alone.
# stdout/stderr of the command pass through untouched; the command's status is
# returned unchanged, _DLW_STAGE_TIMEOUT_RC on a missed deadline. Callers map
# that status to a named PRE_RUNTIME_FAILURE reason.
# Args: issue number, repo slug, stage name, cap seconds, command and arguments
#######################################
_dlw_run_bounded_stage() {
	local issue_number="$1" repo_slug="$2" stage="$3" cap="$4"
	shift 4
	local bound="" started_s="$SECONDS" started_ns="" rc=0 elapsed=0 slow_after=""
	bound=$(_dlw_stage_bound_seconds "$cap")
	if declare -F _ds_now_ns >/dev/null 2>&1 && declare -F _ds_stage_start >/dev/null 2>&1; then
		started_ns=$(_ds_now_ns)
		_ds_stage_start "$issue_number" "$repo_slug" "$stage" "$started_ns"
	fi
	if declare -F timeout_sec >/dev/null 2>&1; then
		timeout_sec "$bound" "$@" || rc=$?
	else
		"$@" || rc=$?
	fi
	if [[ -n "$started_ns" ]] && declare -F _ds_record >/dev/null 2>&1; then
		_ds_record "$issue_number" "$repo_slug" "$stage" "$started_ns"
	fi
	elapsed=$((SECONDS - started_s))
	slow_after="${AIDEVOPS_DISPATCH_SLOW_STAGE_LOG_SECONDS:-15}"
	[[ "$slow_after" =~ ^[0-9]+$ ]] || slow_after=15
	if [[ "$rc" -eq "$_DLW_STAGE_TIMEOUT_RC" ]]; then
		echo "[dispatch_with_dedup] stage=${stage} DEADLINE_EXCEEDED elapsed_s=${elapsed} bound_s=${bound} issue=${issue_number} repo=${repo_slug} (GH#41344)" >>"${LOGFILE:-/dev/null}"
	elif [[ "$elapsed" -ge "$slow_after" ]]; then
		echo "[dispatch_with_dedup] stage=${stage} slow elapsed_s=${elapsed} bound_s=${bound} rc=${rc} issue=${issue_number} repo=${repo_slug} (GH#41344)" >>"${LOGFILE:-/dev/null}"
	fi
	return "$rc"
}

_dlw_final_worker_spawn_gates() {
	local issue_number="$1"
	local repo_slug="$2"
	local worker_worktree_branch="$3"
	local worker_worktree_reused="$4"
	local todo_path="$5"
	local worker_worktree_path="$6"
	local issue_meta_json="$7"
	local repo_path="$8"
	local dependency_attested=0

	if _dlw_check_worker_branch_orphan_loop "$issue_number" "$repo_slug" "$worker_worktree_branch" \
		"$worker_worktree_reused" "$todo_path" "$worker_worktree_path"; then
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "worker_branch_orphan_hold" 2 || return $?
	fi
	if ! _dlw_final_dependency_attestation "$issue_number" "$repo_slug" "$issue_meta_json" "$repo_path"; then
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "final_dependency_recheck" 2 || return $?
	fi
	dependency_attested=1
	if ! _dlw_require_dependency_attestation "$dependency_attested" "$issue_number" "$repo_slug"; then
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "dependency_attestation_missing" 2 || return $?
	fi
	return 0
}

DLW_STAGE_CANARY_PREFLIGHT="canary_preflight"
