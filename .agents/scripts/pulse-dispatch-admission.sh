#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Dispatch admission gates. Sourced by pulse-dispatch-core.sh after its
# constants and dependencies; the caller owns the per-attempt reservation.

[[ -n "${_PULSE_DISPATCH_ADMISSION_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_ADMISSION_LOADED=1

# Count live registered worktrees. Git marks entries whose directory vanished
# outside aidevops (for example a reboot wiping /tmp) as `prunable`; they hold
# no disk and must not consume dispatch capacity (GH#32913). Locked entries are
# never marked prunable, so they remain counted and the gate stays fail-closed.
_dispatch_registered_worktree_count() {
	local repo_path="$1"
	local worktree_list=""
	local line=""
	local total=0
	local prunable=0
	local count=""
	worktree_list=$(git -C "$repo_path" worktree list --porcelain 2>/dev/null) || return 1
	[[ -n "$worktree_list" ]] || return 1
	while IFS= read -r line; do
		case "$line" in
		"worktree "*) total=$((total + 1)) ;;
		prunable | "prunable "*) prunable=$((prunable + 1)) ;;
		esac
	done <<<"$worktree_list"
	[[ "$total" -ge 1 && "$prunable" -lt "$total" ]] || return 1
	count=$((total - prunable))
	[[ "$count" =~ $_PULSE_DISPATCH_UNSIGNED_INTEGER_PATTERN ]] || return 1
	printf '%s\n' "$count"
	return 0
}

_dispatch_launch_pressure_cleanup() {
	local helper="${AIDEVOPS_WORKTREE_CAPACITY_HELPER:-${BASH_SOURCE[0]%/*}/cleanup-worktrees-async-helper.sh}"
	[[ "${AIDEVOPS_DISPATCH_PRESSURE_CLEANUP_STARTED:-0}" != 1 ]] || return 0
	[[ -x "$helper" ]] || return 1
	if ! declare -F _preflight_launch_async_cleanup >/dev/null 2>&1; then
		# shellcheck source=pulse-dispatch-preflight-lib.sh
		source "${BASH_SOURCE[0]%/*}/pulse-dispatch-preflight-lib.sh" || return 1
	fi
	# This existing cadence setting is explicitly forwarded by the systemd
	# launcher as well as inherited by the nohup fallback; no inline GC.
	CLEANUP_WORKTREES_ASYNC_CADENCE_MIN=0 _preflight_launch_async_cleanup "$helper" \
		"${AIDEVOPS_LOG_DIR:-${HOME}/.aidevops/logs}/cleanup_worktrees.log" "worktrees" || return 1
	AIDEVOPS_DISPATCH_PRESSURE_CLEANUP_STARTED=1
	return 0
}

# Compatibility entrypoint: recovery belongs to the isolated async executor.
_dispatch_cleanup_worktree_capacity() {
	local repo_path="$1"
	local issue_number="$2"
	local repo_slug="$3"
	local before_count="$4"
	local max_count="$5"
	_dispatch_launch_pressure_cleanup || true
	echo "[dispatch_with_dedup] Async capacity cleanup requested for #${issue_number} in ${repo_slug} (${repo_path}): ${before_count}/${max_count}; dispatch remains fail-closed" >>"$LOGFILE"
	return 1
}

_dispatch_worktree_capacity_gate() {
	local repo_path="$1"
	local issue_number="$2"
	local repo_slug="$3"
	local max_count="$4"
	local count=""

	if ! count=$(_dispatch_registered_worktree_count "$repo_path"); then
		echo "[dispatch_with_dedup] Dispatch blocked for #${issue_number} in ${repo_slug}: unable to verify registered worktree count; capacity gate remains fail-closed" >>"$LOGFILE"
		return 1
	fi
	if [[ "$count" -ge "$(aidevops_worktree_cleanup_threshold "$max_count")" ]]; then
		_dispatch_launch_pressure_cleanup || true
	fi
	if [[ "$count" -lt "$max_count" ]]; then
		return 0
	fi
	echo "[dispatch_with_dedup] Live worktree count ${count} >= cap ${max_count} for #${issue_number} in ${repo_slug}; async capacity cleanup requested; dispatch remains fail-closed" >>"$LOGFILE"
	return 1
}

# Compatibility entrypoint; never wait for disk recovery inside admission.
_dispatch_cleanup_disk_pressure() {
	local issue_number="$1"
	local repo_slug="$2"
	local target_path="$3"
	local before_reason="$4"
	local before_kb="$5"
	local before_percent="$6"
	_dispatch_launch_pressure_cleanup || true
	echo "[dispatch_with_dedup] Async disk cleanup requested for #${issue_number} in ${repo_slug} (${target_path}): reason=${before_reason}, available=${before_kb}KB/${before_percent}%; dispatch remains fail-closed" >>"$LOGFILE"
	# GH#38026/GH#41417: name space held outside aidevops ownership (Time
	# Machine local snapshots, toolchain caches) once per pulse process;
	# read-only, never deletes backups or caches. One log line per advisory.
	# Only a free-space reason consumes the once-per-process probe, so an
	# earlier quota/unknown failure cannot suppress a later applicable hint.
	if [[ -z "${_DISPATCH_DISK_RECLAIM_HINT_EMITTED:-}" &&
		("$before_reason" == below-minimum-kb || "$before_reason" == below-minimum-percent) ]]; then
		_DISPATCH_DISK_RECLAIM_HINT_EMITTED=1
		local hint="" hint_line=""
		hint=$(aidevops_disk_capacity_reclaim_hint) || hint=""
		while IFS= read -r hint_line; do
			[[ -z "$hint_line" ]] || echo "[dispatch_with_dedup] ${hint_line}" >>"$LOGFILE"
		done <<<"$hint"
	fi
	return 1
}

# GH#18987/GH#28543/GH#37922/GH#41726: disk admission for one candidate.
# Quota hosts additionally require the soft limit not to be exceeded (pulse
# defaults to the "block" soft policy) and the quota headroom, minus every
# unexpired host-wide reservation, to cover the repo's worktree footprint.
# A passing quota-host candidate reserves its footprint atomically; the
# reservation is dynamically scoped to dispatch_with_dedup
# (_dispatch_disk_reservation_epoch/_kb) and released if it does not launch.
# Quota-less hosts keep the df-only decision and reserve nothing.
_dispatch_disk_admission() {
	local issue_number="$1"
	local repo_slug="$2"
	local capacity_path="$3"
	local repo_path="$4"
	local capacity_rc=0 reserved_kb=0
	local soft_policy="${AIDEVOPS_DISK_QUOTA_SOFT_POLICY:-block}"
	# An unreadable ledger reads as 0 here; the locked admit fails closed.
	reserved_kb=$(aidevops_disk_reservation_total_kb) || reserved_kb=0
	AIDEVOPS_DISK_QUOTA_SOFT_POLICY="$soft_policy" \
		aidevops_worktree_capacity_check "$capacity_path" "$repo_path" "$reserved_kb" || capacity_rc=$?
	if [[ "$capacity_rc" -eq 0 ]]; then
		AIDEVOPS_DISK_QUOTA_SOFT_POLICY="$soft_policy" \
			aidevops_disk_reservation_admit "${repo_slug}#${issue_number}" || capacity_rc=$?
		[[ "$capacity_rc" -ne 2 ]] || AIDEVOPS_DISK_CAPACITY_REASON="quota-reservation-unavailable"
	fi
	if [[ "$capacity_rc" -ne 0 ]]; then
		_dispatch_cleanup_disk_pressure "$issue_number" "$repo_slug" "$capacity_path" \
			"${AIDEVOPS_DISK_CAPACITY_REASON}" "${AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB}" \
			"${AIDEVOPS_DISK_CAPACITY_AVAILABLE_PERCENT}" || true
		echo "[dispatch_with_dedup] Dispatch blocked for #${issue_number} in ${repo_slug}: disk space critical (reason=${AIDEVOPS_DISK_CAPACITY_REASON}, available=${AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB}KB/${AIDEVOPS_DISK_CAPACITY_AVAILABLE_PERCENT}%, require at least ${AIDEVOPS_MIN_WORKTREE_FREE_KB:-5242880}KB and ${AIDEVOPS_MIN_WORKTREE_FREE_PERCENT:-5}% = ${AIDEVOPS_DISK_PERCENT_FLOOR_KB}KB after the large-volume ceiling; quota soft_exceeded=${AIDEVOPS_DISK_QUOTA_SOFT_EXCEEDED:-0} admission_headroom=${AIDEVOPS_DISK_QUOTA_ADMISSION_HEADROOM_KB:-0}KB footprint_floor=${AIDEVOPS_DISK_FOOTPRINT_FLOOR_KB:-0}KB reserved=${AIDEVOPS_DISK_RESERVED_KB:-0}KB)" >>"$LOGFILE"
		return 1
	fi
	if [[ -n "${AIDEVOPS_DISK_RESERVATION_EPOCH:-}" ]]; then
		_dispatch_disk_reservation_epoch="$AIDEVOPS_DISK_RESERVATION_EPOCH"
		_dispatch_disk_reservation_kb="$AIDEVOPS_DISK_RESERVATION_KB"
		echo "[dispatch_with_dedup] Disk reservation for #${issue_number} in ${repo_slug}: reserved=${AIDEVOPS_DISK_RESERVATION_KB}KB footprint=${AIDEVOPS_DISK_FOOTPRINT_KB}KB floor=${AIDEVOPS_DISK_FOOTPRINT_FLOOR_KB}KB admission_headroom=${AIDEVOPS_DISK_QUOTA_ADMISSION_HEADROOM_KB}KB already_reserved=${AIDEVOPS_DISK_RESERVED_KB}KB" >>"$LOGFILE"
	fi
	return 0
}

# GH#41726: release this candidate's disk reservation when it did not launch.
# Returns pass_rc (default 0) so callers can chain it on a failure path.
_dispatch_disk_reservation_release() {
	local issue_number="$1"
	local repo_slug="$2"
	local pass_rc="${3:-0}"
	[[ "$pass_rc" =~ ^[0-9]+$ ]] || pass_rc=1
	if [[ -n "${_dispatch_disk_reservation_epoch:-}" ]]; then
		aidevops_disk_reservation_release "$_dispatch_disk_reservation_epoch" \
			"${_dispatch_disk_reservation_kb:-0}" "${repo_slug}#${issue_number}" || true
		_dispatch_disk_reservation_epoch=""
		_dispatch_disk_reservation_kb=0
	fi
	return "$pass_rc"
}

_dispatch_dedup_capacity_gates() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_title="$3"
	local self_login="$4"
	local repo_path="$5"
	local issue_meta_json="$6"

	# t3043: per-sub-stage timing inside dedup_check. The outer
	# dispatch_with_dedup records "dedup_check" as one blob; these
	# sub-stage records let us identify which gate dominates the 235s avg.
	local _dss_t0="" _ds_stage_attempt_id=""

	# GH#22948/GH#22964/GH#29535: interactive/review holds remain independent
	# of assignee identity. A terminal worker draft checkpoint is the sole narrow
	# exception: route its existing exact PR before consuming the generic hold.
	_dss_t0=$(_ds_now_ns)
	_ds_stage_start "$issue_number" "$repo_slug" "interactive_hold" "$_dss_t0" _ds_stage_attempt_id
	if _dispatch_interactive_hold_gate "$issue_number" "$repo_slug" "$issue_title" \
		"$self_login" "$issue_meta_json"; then
		_ds_record "$issue_number" "$repo_slug" "dedup.interactive_hold" "$_dss_t0"
		return 3
	fi
	_ds_record "$issue_number" "$repo_slug" "dedup.interactive_hold" "$_dss_t0"

	# GH#18987/GH#28543: refuse dispatch when the worktree filesystem has less
	# than 5 GiB or 5% available (GH#38026: the 5% floor is capped at 50 GiB on
	# large volumes). The same fail-closed policy runs at the actual worktree
	# creation boundary, covering interactive and non-Pulse callers.
	_dss_t0=$(_ds_now_ns)
	_ds_stage_start "$issue_number" "$repo_slug" "disk_space" "$_dss_t0" _ds_stage_attempt_id
	# Probe the same base worker creation uses (repos.json worktree_base_dir
	# included), falling back to $HOME when it cannot be resolved.
	local _capacity_path="${AIDEVOPS_WORKTREE_BASE_DIR:-}"
	if [[ -z "$_capacity_path" ]]; then
		if ! declare -F aidevops_worktree_base_dir_configured >/dev/null 2>&1; then
			# shellcheck source=/dev/null
			source "${SCRIPT_DIR:-$(dirname "${BASH_SOURCE[0]}")}/worktree-paths.sh" 2>/dev/null || true
		fi
		if declare -F aidevops_worktree_base_dir_configured >/dev/null 2>&1; then
			_capacity_path=$(aidevops_worktree_base_dir_configured 2>/dev/null) || _capacity_path=""
		fi
	fi
	# A not-yet-created base: probe its nearest existing ancestor.
	while [[ -n "$_capacity_path" && "$_capacity_path" != "/" && ! -d "$_capacity_path" ]]; do
		_capacity_path=$(dirname "$_capacity_path")
	done
	[[ -n "$_capacity_path" ]] || _capacity_path="$HOME"
	if ! _dispatch_disk_admission "$issue_number" "$repo_slug" "$_capacity_path" "$repo_path"; then
		_ds_record "$issue_number" "$repo_slug" "dedup.disk_space" "$_dss_t0"
		return 1
	fi
	# GH#40266: a measured important-usage probe on success means purgeable
	# APFS capacity satisfied the percentage floor; name it once per process.
	if [[ -z "${_DISPATCH_DISK_PURGEABLE_LOGGED:-}" && "${AIDEVOPS_DISK_IMPORTANT_STATE:-}" == measured ]]; then
		_DISPATCH_DISK_PURGEABLE_LOGGED=1
		echo "[dispatch_with_dedup] Disk admission used macOS purgeable capacity: df available=${AIDEVOPS_DISK_FILESYSTEM_AVAILABLE_KB}KB < floor ${AIDEVOPS_DISK_PERCENT_FLOOR_KB}KB, important-usage available=${AIDEVOPS_DISK_IMPORTANT_AVAILABLE_KB}KB; macOS reclaims purgeable space on demand, aidevops never thins snapshots (AIDEVOPS_DISK_COUNT_PURGEABLE=0 disables)" >>"$LOGFILE"
	fi
	_ds_record "$issue_number" "$repo_slug" "dedup.disk_space" "$_dss_t0"

	# GH#18987: runaway backstop on registered worktrees (default 1000; the disk
	# gate above is the resource guard). Cleanup starts well below the cap.
	_dss_t0=$(_ds_now_ns)
	_ds_stage_start "$issue_number" "$repo_slug" "worktree_cap" "$_dss_t0" _ds_stage_attempt_id
	local _wt_max=""
	_wt_max=$(aidevops_worktree_count_cap)
	if ! _dispatch_worktree_capacity_gate "$repo_path" "$issue_number" "$repo_slug" "$_wt_max"; then
		echo "[dispatch_with_dedup] Dispatch blocked for #${issue_number} in ${repo_slug}: worktree capacity unavailable; recovery is asynchronous" >>"$LOGFILE"
		_ds_record "$issue_number" "$repo_slug" "dedup.worktree_cap" "$_dss_t0"
		return 1
	fi
	_ds_record "$issue_number" "$repo_slug" "dedup.worktree_cap" "$_dss_t0"
	return 0
}

# t18505/GH#32729: costly scope gates run only after the read-only dedup
# layers confirm no other owner, PR or terminal-blocker circuit. Measured on
# a live runner, ~75% of candidates reaching these gates were rejected by the
# dedup layers anyway, so running them first spent ~7h/day of candidate
# evaluation (consolidation p50 16.5s) and could fire consolidation or
# simplification side effects for issues another runner owns.
_dispatch_dedup_scope_gates() {
	local issue_number="$1" repo_slug="$2" repo_path="$3" issue_meta_json="$4"
	local _dss_t0="" _ds_stage_attempt_id="" _dispatch_issue_body=""
	_dispatch_issue_body=$(printf '%s' "$issue_meta_json" | jq -r '.body // ""' 2>/dev/null) || _dispatch_issue_body=""

	# Pre-dispatch: issue consolidation check. If an issue has accumulated
	# multiple substantive comments that change scope (not dispatch/approval
	# machinery), dispatch a consolidation worker first to merge everything
	# into a clean issue body. This prevents implementing workers from spending
	# tokens reconstructing scope from comment archaeology.
	# t2996: pass meta_json through so the consolidation helper skips its
	# `gh issue view --json labels` call (label CSV derived from JSON instead).
	_dss_t0=$(_ds_now_ns)
	_ds_stage_start "$issue_number" "$repo_slug" "consolidation" "$_dss_t0" _ds_stage_attempt_id
	local _consolidation_defer="" _consolidation_signal=""
	if _issue_needs_consolidation "$issue_number" "$repo_slug" "$issue_meta_json"; then
		_CONSOLIDATION_DISPATCH_OUTCOME=""
		_dispatch_issue_consolidation "$issue_number" "$repo_slug" "$repo_path"
		# GH#33306: a pre-flight skip (resolved parent or in-flight resolving
		# PR) creates no child, so deferring here would hold the issue forever.
		if [[ "${_CONSOLIDATION_DISPATCH_OUTCOME:-}" == "preflight_skipped" ]]; then
			echo "[dispatch_with_dedup] Consolidation pre-flight skipped for #${issue_number} in ${repo_slug}; continuing dispatch gates (GH#33306)" >>"$LOGFILE"
		else
			_consolidation_defer="issue needs comment consolidation"
			_consolidation_signal="consolidation_needed"
		fi
	elif [[ "${_CONSOLIDATION_CHILD_PENDING:-0}" == 1 ]]; then
		# An in-flight consolidation child will supersede this parent. Without
		# this, only the cycle that created the child deferred; the next cycle
		# launched an implementation worker on the parent in parallel (#35605).
		_consolidation_defer="consolidation child in flight"
		_consolidation_signal="consolidation_child_in_flight"
	fi
	_ds_record "$issue_number" "$repo_slug" "dedup.consolidation" "$_dss_t0"
	if [[ -n "$_consolidation_defer" ]]; then
		echo "[dispatch_with_dedup] Dispatch deferred for #${issue_number} in ${repo_slug}: ${_consolidation_defer}" >>"$LOGFILE"
		# GH#38181: structured reason so the deferral counts as the benign
		# `consolidated` block instead of an unclassified candidate failure.
		echo "[dispatch_with_dedup] DISPATCH_BLOCK_REASON reason=consolidated signal=${_consolidation_signal} issue=#${issue_number} repo=${repo_slug}" >>"$LOGFILE"
		return 1
	fi

	# Pre-dispatch: large-file simplification gate. If the issue body
	# references files that exceed LARGE_FILE_LINE_THRESHOLD, create a
	# blocked-by simplification task instead of dispatching. Workers
	# shouldn't pay the complexity tax of navigating a 12,000-line file.
	# t2996: pass meta_json through so the gate skips its `gh issue view --json
	# labels` AND `--json title` calls (both derived from the bundled JSON).
	_dss_t0=$(_ds_now_ns)
	_ds_stage_start "$issue_number" "$repo_slug" "large_file" "$_dss_t0" _ds_stage_attempt_id
	if _issue_targets_large_files "$issue_number" "$repo_slug" "$_dispatch_issue_body" "$repo_path" "" "$issue_meta_json"; then
		echo "[dispatch_with_dedup] Dispatch deferred for #${issue_number} in ${repo_slug}: targets large file(s), simplification gate" >>"$LOGFILE"
		_ds_record "$issue_number" "$repo_slug" "dedup.large_file" "$_dss_t0"
		return 1
	fi
	_ds_record "$issue_number" "$repo_slug" "dedup.large_file" "$_dss_t0"

	# t2117/GH#19109: File-footprint overlap throttle. If another in-flight
	# worker is already modifying the same files, defer this dispatch to
	# prevent CONFLICTING cascades. The check is cheap (cached per repo per
	# cycle) and decays naturally when the blocking issue's status labels clear.
	_dss_t0=$(_ds_now_ns)
	_ds_stage_start "$issue_number" "$repo_slug" "footprint" "$_dss_t0" _ds_stage_attempt_id
	# GH#42755: a consolidation-task child inlines its parent's body verbatim,
	# including the parent's Files Scope, but only edits GitHub issues. Its
	# inlined paths are evidence, not write intent: skip the overlap check so
	# it neither waits on in-flight PRs nor writes a reservation (same label
	# key as GH#32979 and GH#35623; the in-flight side lives in the footprint
	# module's per-issue rule).
	local _footprint_signal=""
	if [[ -n "$issue_meta_json" ]] && printf '%s' "$issue_meta_json" |
		jq -e '[.labels[]? | if type == "object" then (.name // "") else . end] | index("consolidation-task") != null' >/dev/null 2>&1; then
		echo "[dispatch_with_dedup] (t2117) footprint skipped for #${issue_number} in ${repo_slug}: consolidation-task edits issues only (GH#42755)" >>"$LOGFILE"
	else
		# Retain the bounded repo cache in this shell; a command substitution
		# loses both the outer check's and the inner inflight reader's cache updates.
		_footprint_check_overlap "$issue_number" "$repo_slug" "$_dispatch_issue_body" _footprint_signal 2>/dev/null || true
	fi
	_ds_record "$issue_number" "$repo_slug" "dedup.footprint" "$_dss_t0"
	if [[ -n "$_footprint_signal" ]]; then
		echo "[dispatch_with_dedup] (t2117) Dispatch deferred for #${issue_number} in ${repo_slug}: ${_footprint_signal}" >>"$LOGFILE"
		return 1
	fi
	return 0
}

#######################################
# t2424/GH#20030: Run the generic pre-dispatch eligibility gate and
# translate its exit codes into a simple 0=proceed, 1=abort contract
# for dispatch_with_dedup. Keeps dispatch_with_dedup short.
#
# Gate exit codes (from _run_predispatch_eligibility_check):
#   0  — eligible; proceed
#   2  — CLOSED state; abort
#   3  — status:done/resolved label; abort
#   4  — linked PR merged in recent window; abort
#   5  — recent closing commit on default branch; abort
#   6  — parent-task or meta label; abort (GH#20219)
#   20 — gh API error; fail-open (proceed with warning)
#
# Args:
#   $1 - issue_number
#   $2 - repo_slug
#   $3 - issue_meta_json (pre-fetched; forwarded via ISSUE_META_JSON to avoid duplicate gh calls)
#
# Exit codes:
#   0 — dispatch should proceed
#   1 — dispatch aborted (gate found issue ineligible)
#######################################
_run_eligibility_gate_or_abort() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_meta_json="$3"

	local rc=0
	ISSUE_META_JSON="$issue_meta_json" \
		_run_predispatch_eligibility_check "$issue_number" "$repo_slug" || rc=$?

	if [[ "$rc" -ne 0 && "$rc" -ne 20 ]]; then
		echo "[dispatch_with_dedup] t2424: Pre-dispatch eligibility gate aborted #${issue_number} in ${repo_slug} (rc=${rc}) — not dispatching" >>"$LOGFILE"
		return 1
	fi
	if [[ "$rc" -eq 20 ]]; then
		echo "[dispatch_with_dedup] t2424: Eligibility gate API error for #${issue_number} (rc=20) — fail-open, proceeding" >>"$LOGFILE"
	fi
	return 0
}

# Stable identity of the brief body that produced a scope hold. Other pulse
# paths (and other runners) can move status:blocked back to available, so the
# label alone cannot prove the brief owner was already told (GH#32531).
_dispatch_brief_hold_body_hash() {
	local issue_body="$1"
	local digest=""
	if command -v shasum >/dev/null 2>&1; then
		digest=$(printf '%s' "$issue_body" | shasum -a 256 2>/dev/null | cut -c1-24) || digest=""
	elif command -v sha256sum >/dev/null 2>&1; then
		digest=$(printf '%s' "$issue_body" | sha256sum 2>/dev/null | cut -c1-24) || digest=""
	fi
	[[ "$digest" =~ ^[a-f0-9]{24}$ ]] || return 1
	printf '%s\n' "$digest"
	return 0
}

# Returns 0 when a trusted comment already records the hold for this exact
# body, 1 when none exists, 2 when comments cannot be read. A forged marker can
# only suppress a duplicate comment; the blocked label is still applied.
_dispatch_brief_hold_recorded() {
	local issue_number="$1" repo_slug="$2" marker="$3"
	local comments_json="" state=""
	comments_json=$(gh api "repos/${repo_slug}/issues/${issue_number}/comments?per_page=100" \
		--paginate --slurp 2>/dev/null) || return 2
	# Non-array payloads produce no output and are treated as unreadable.
	state=$(printf '%s' "$comments_json" | jq -r --arg marker "$marker" '
		arrays
		| (if ([.[0]? | arrays] | length) > 0 then add else . end)
		| if any(.[]?; ((.author_association // "") | IN("OWNER", "MEMBER", "COLLABORATOR"))
			and ((.body // "") | contains($marker))) then "recorded" else "absent" end
	' 2>/dev/null) || return 2
	case "$state" in
	recorded) return 0 ;;
	absent) return 1 ;;
	esac
	return 2
}

# Fail before dedup posts a claim. Trusted unscoped briefs dispatch with
# worker-owned scope discovery (GH#33243); the hold below remains only when
# AIDEVOPS_BRIEF_SCOPE_WORKER_DISCOVERY=0. There the blocked label is the durable
# cycle gate and the body-hash marker keeps the brief-owner action to one comment
# per body even when the label is later cleared without a body change.
# GH#32979: every rc=1 logs exactly one DISPATCH_BLOCK_REASON naming the step
# (recorded as the _brief_scope_block breadcrumb), so blocked candidates are
# never metered as no_recent_log_evidence and untrusted unscoped briefs stay
# visible instead of retrying silently every cycle.
_dispatch_preclaim_brief_scope() {
	local issue_number="$1" repo_slug="$2" issue_meta_json="$3"
	local _brief_scope_block="" verdict_rc=0
	_dispatch_preclaim_brief_scope_verdict "$issue_number" "$repo_slug" "$issue_meta_json" || verdict_rc=$?
	[[ "$verdict_rc" -eq 0 ]] && return 0
	_brief_scope_log_block "$issue_number" "$repo_slug" "${_brief_scope_block:-unknown}"
	return 1
}

# Sets the caller's _brief_scope_block before each step that can return 1.
_dispatch_preclaim_brief_scope_verdict() {
	local issue_number="$1" repo_slug="$2" issue_meta_json="$3"
	local issue_body="" author="" comment_file="" scope_rc=0
	local body_hash="" hold_marker="" recorded_rc=0
	printf '%s' "$issue_meta_json" | jq -e '[.labels[]?.name] | index("auto-dispatch") != null' >/dev/null 2>&1 || return 0
	_brief_scope_block="status_blocked"
	if printf '%s' "$issue_meta_json" | jq -e '[.labels[]?.name] | index("status:blocked") != null' >/dev/null 2>&1; then
		return 1
	fi
	_brief_scope_block="body_unreadable"
	issue_body=$(printf '%s' "$issue_meta_json" | jq -r '.body // ""') || return 1
	local issue_labels_csv=""
	issue_labels_csv=$(printf '%s' "$issue_meta_json" | jq -r '[.labels[]?.name] | join(",")' 2>/dev/null) || issue_labels_csv=""
	"${SCRIPT_DIR}/pre-dispatch-validator-helper.sh" scope-check "$issue_number" "$issue_body" 1 "$issue_labels_csv" >/dev/null 2>&1 || scope_rc=$?
	[[ "$scope_rc" -eq 0 ]] && return 0
	_brief_scope_block="validator_error"
	[[ "$scope_rc" -eq 40 ]] || return 1

	# aidevops:trust-boundary — only the authenticated runner may hold a trusted
	# implementation brief; untrusted authors must stay on the normal review path.
	_brief_scope_block="untrusted_author"
	author=$(printf '%s' "$issue_meta_json" | jq -r '.author.login // ""') || return 1
	body_hash=$(_dispatch_brief_hold_body_hash "$issue_body") || body_hash=""
	if ! _brief_scope_author_trusted "$repo_slug" "$author"; then
		# GH#37052: skip re-verification of an unchanged untrusted body.
		if [[ -n "$body_hash" ]] && _brief_scope_untrusted_deferred "$repo_slug" "$issue_number" "$body_hash"; then
			return 1
		fi
		# GH#37052: a verified signed approval bound to the current body digest
		# authorises worker-owned scope discovery without rewriting the body.
		# #aidevops:trust-boundary
		if _brief_scope_worker_discovery_enabled && _brief_scope_signed_approval_valid "$repo_slug" "$issue_number"; then
			echo "[dispatch_with_dedup] Brief #${issue_number} in ${repo_slug} has no canonical Files Scope; signed maintainer approval verified; dispatching with worker-owned scope discovery (GH#33243, GH#37052)" >>"${LOGFILE:-/dev/null}"
			return 0
		fi
		[[ -z "$body_hash" ]] || _brief_scope_untrusted_record "$repo_slug" "$issue_number" "$body_hash"
		return 1
	fi
	# GH#32689: explicit Files to Modify declarations normalize to the exact
	# canonical scope; rewrite once and dispatch next cycle instead of holding.
	_brief_scope_block="self_heal_rewritten"
	if _dispatch_brief_scope_self_heal "$issue_number" "$repo_slug" "$issue_body"; then
		return 1
	fi
	# GH#33243: choosing files is routine AI analysis. Holding for an author
	# session that has already ended parked briefs indefinitely, so the worker
	# records the canonical scope as its first step instead.
	if _brief_scope_worker_discovery_enabled; then
		echo "[dispatch_with_dedup] Brief #${issue_number} in ${repo_slug} has no canonical Files Scope; dispatching with worker-owned scope discovery (GH#33243)" >>"${LOGFILE:-/dev/null}"
		return 0
	fi
	_brief_scope_block="hold_marker_unavailable"
	# GH#38360: a missing Files Scope is brief-owned and AI-resolvable.
	local -a brief_hold_companion=(--add-label "${BLOCKED_NEEDS_AI_RECOVERY:-needs-ai-recovery}")
	body_hash=$(_dispatch_brief_hold_body_hash "$issue_body") || return 1
	hold_marker="<!-- aidevops:brief-hold reason=missing_files_scope body=${body_hash} -->"
	_dispatch_brief_hold_recorded "$issue_number" "$repo_slug" "$hold_marker" || recorded_rc=$?
	# Unreadable history: skip dispatch without writing; the next cycle retries.
	_brief_scope_block="history_unreadable"
	[[ "$recorded_rc" -eq 2 ]] && return 1
	if [[ "$recorded_rc" -eq 0 ]]; then
		_brief_scope_block="hold_recorded"
		set_issue_status "$issue_number" "$repo_slug" blocked "${brief_hold_companion[@]}" >/dev/null || true
		echo "[dispatch_with_dedup] Brief hold for #${issue_number} in ${repo_slug} already recorded for this body; relabelled without a new comment" >>"${LOGFILE:-/dev/null}"
		return 1
	fi
	_brief_scope_block="hold_write_failed"
	comment_file=$(mktemp) || return 1
	aidevops_ops_marker brief-hold >"$comment_file" || return 1
	# shellcheck disable=SC2016 # literal Markdown backticks, not expansions
	printf '%s\nBrief hold: reason=missing_files_scope owner=brief-author.\nProjected state: status:blocked.\nNext action: Add a canonical ### Files Scope section with one `` - `repo/relative/path` `` line per permitted file (no prefix, nothing after the path) to the issue body, or explicit `` `EDIT: path` `` / `` `NEW: path` `` bullets under ### Files to Modify; verify with pre-dispatch-validator-helper.sh scope-check. The pulse releases this hold automatically once the edited body passes; no label change is needed. This body is not held again unless it changes.\n' "$hold_marker" >>"$comment_file"
	if ! set_issue_status "$issue_number" "$repo_slug" blocked "${brief_hold_companion[@]}" >/dev/null; then
		rm -f "$comment_file"
		return 1
	fi
	if ! gh_issue_comment "$issue_number" --repo "$repo_slug" --body-file "$comment_file" >/dev/null; then
		rm -f "$comment_file"
		return 1
	fi
	rm -f "$comment_file"
	_brief_scope_block="hold_posted"
	return 1
}
