#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Runner login resolution and active-issue assignment normalization passes.
# Sourced by pulse-issue-reconcile.sh (GH#21376).

[[ -n "${_PULSE_ISSUE_RECONCILE_ASSIGNMENTS_LOADED:-}" ]] && return 0
_PULSE_ISSUE_RECONCILE_ASSIGNMENTS_LOADED=1

#######################################
# Resolve the runner's GitHub login once per process, with a small file cache
# keyed by the auth fingerprint (TTL ~1h; override PULSE_RUNNER_LOGIN_TTL).
# Prints the login (empty on failure). Always returns 0.
#######################################
_PULSE_RUNNER_LOGIN_MEMO=""
_pulse_resolve_runner_login() {
	if [[ -n "$_PULSE_RUNNER_LOGIN_MEMO" ]]; then
		printf '%s\n' "$_PULSE_RUNNER_LOGIN_MEMO"
		return 0
	fi
	local ttl="${PULSE_RUNNER_LOGIN_TTL:-3600}"
	[[ "$ttl" =~ ^[0-9]+$ ]] || ttl=3600
	local cache_dir="${HOME}/.aidevops/cache"
	local fp_src="${GH_TOKEN:-}${GITHUB_TOKEN:-}${GH_HOST:-}${GH_CONFIG_DIR:-}"
	local hosts_file="${GH_CONFIG_DIR:-${HOME}/.config/gh}/hosts.yml"
	if [[ -f "$hosts_file" ]]; then
		fp_src="${fp_src}$(cksum <"$hosts_file" 2>/dev/null)"
	fi
	local fp
	fp=$(printf '%s' "$fp_src" | cksum | tr -d ' \t' | cut -c1-24)
	local cache_file="${cache_dir}/runner-login-${fp}"
	local login="" now mtime
	now=$(date +%s)
	if [[ -f "$cache_file" ]]; then
		mtime=$(_file_mtime_epoch "$cache_file" 2>/dev/null || echo 0)
		[[ "$mtime" =~ ^[0-9]+$ ]] || mtime=0
		if [[ $((now - mtime)) -lt "$ttl" ]]; then
			login=$(head -n 1 "$cache_file" 2>/dev/null || echo "")
		fi
	fi
	if [[ -z "$login" ]]; then
		login=$(gh api user --jq '.login' 2>/dev/null || echo "")
		if [[ -n "$login" ]]; then
			mkdir -p "$cache_dir" 2>/dev/null || true
			printf '%s\n' "$login" >"$cache_file" 2>/dev/null || true
		fi
	fi
	_PULSE_RUNNER_LOGIN_MEMO="$login"
	printf '%s\n' "$login"
	return 0
}

#######################################
# Per-run shared live open-issue listing for the normalization passes.
# Fetched lazily once per repo (union of fields every pass needs), cached
# under _NORMALIZE_LISTING_DIR for the duration of one
# normalize_active_issue_assignments run. A failed fetch is remembered so no
# other pass retries it this run.
#
# The listing is deliberately wider than PULSE_QUEUED_SCAN_LIMIT
# (PULSE_NORMALIZE_LISTING_LIMIT, default 5x) so client-side filtered passes
# are not starved by non-matching issues; each consumer applies
# PULSE_QUEUED_SCAN_LIMIT after its own filter (unfiltered passes slice first).
#
# Args: $1 slug
# Output: JSON array on stdout.
# Returns: 0 ok; 1 listing failed; 2 no run active (caller must fetch itself).
#######################################
_NORMALIZE_LISTING_DIR=""
_normalize_repo_listing() {
	local slug="$1"
	local dir="$_NORMALIZE_LISTING_DIR"
	[[ -n "$dir" && -d "$dir" ]] || return 2
	local key="${slug//\//-}"
	if [[ -f "${dir}/${key}.failed" ]]; then
		return 1
	fi
	if [[ ! -f "${dir}/${key}.json" ]]; then
		local json=""
		json=$(gh_issue_list --repo "$slug" --state open \
			--json number,assignees,labels,createdAt,updatedAt \
			--limit "${PULSE_NORMALIZE_LISTING_LIMIT:-$((PULSE_QUEUED_SCAN_LIMIT * 5))}" 2>"${dir}/${key}.err") || json=""
		if [[ -z "$json" || "$json" == "null" ]]; then
			local err_msg
			err_msg=$(cat "${dir}/${key}.err" 2>/dev/null || echo "unknown error")
			echo "[pulse-wrapper] normalize_active_issue_assignments: gh_issue_list FAILED for ${slug}: ${err_msg}" >>"$LOGFILE"
			: >"${dir}/${key}.failed"
			return 1
		fi
		printf '%s' "$json" >"${dir}/${key}.json"
	fi
	cat "${dir}/${key}.json"
	return 0
}

#######################################
# Listing for _normalize_reassign_self: the shared per-run listing, or (when no
# run is active, e.g. a direct call) a per-pass fetch. Prints JSON; returns 1
# on failure (logged).
#######################################
_normalize_reassign_fetch() {
	local slug="$1"
	local rc=0 json="" err_file="" err_msg=""
	json=$(_normalize_repo_listing "$slug") || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		printf '%s' "$json" | jq -c --argjson n "$PULSE_QUEUED_SCAN_LIMIT" '.[0:$n]' 2>/dev/null || return 1
		return 0
	fi
	[[ "$rc" -eq 2 ]] || return 1
	err_file=$(mktemp)
	# t2773: route through gh_issue_list wrapper (REST fallback on rate-limit exhaustion)
	json=$(gh_issue_list --repo "$slug" --state open --json number,assignees,labels --limit "$PULSE_QUEUED_SCAN_LIMIT" 2>"$err_file") || json=""
	if [[ -z "$json" || "$json" == "null" ]]; then
		err_msg=$(cat "$err_file" 2>/dev/null || echo "unknown error")
		echo "[pulse-wrapper] normalize_active_issue_assignments: gh_issue_list FAILED for ${slug}: ${err_msg}" >>"$LOGFILE"
		rm -f "$err_file"
		return 1
	fi
	rm -f "$err_file"
	printf '%s' "$json"
	return 0
}

#######################################
# Listing for _normalize_unassign_stampless_interactive: issues assigned to the
# runner with origin:interactive. Shared per-run listing filtered client-side,
# or a filtered per-pass fetch when no run is active. Prints JSON ("" on
# failure). Always returns 0.
#######################################
_normalize_stampless_fetch() {
	local slug="$1"
	local runner_user="$2"
	local rc=0 json=""
	json=$(_normalize_repo_listing "$slug") || rc=$?
	if [[ "$rc" -eq 2 ]]; then
		# t2773: gh_issue_list wrapper (REST fallback on rate-limit exhaustion).
		gh_issue_list --repo "$slug" --assignee "$runner_user" --label origin:interactive \
			--state open --json number,updatedAt,labels \
			--limit "$PULSE_QUEUED_SCAN_LIMIT" 2>/dev/null || true
	elif [[ "$rc" -eq 0 ]]; then
		printf '%s' "$json" | jq -c --arg u "$runner_user" --argjson n "$PULSE_QUEUED_SCAN_LIMIT" \
			'[.[] | select((.assignees // [] | map(.login) | index($u)) and (.labels // [] | map(.name) | index("origin:interactive")))] | .[0:$n]' 2>/dev/null || true
	fi
	return 0
}

_normalize_reassign_self() {
	local runner_user="$1"
	local repos_json="$2"
	local dedup_helper="$3"

	local total_checked=0
	local total_assigned=0
	local total_skipped_claimed=0

	while IFS= read -r slug; do
		[[ -n "$slug" ]] || continue
		_normalize_mark_repo_started reassign_self "$slug"
		local _repo_start=$SECONDS _repo_gh_calls=0
		local _repo_timing="substage:normalize/reassign_self/repo:${slug//\//-}:direct_gh_calls="

		local issue_rows_json=""
		if ! issue_rows_json=$(_normalize_reassign_fetch "$slug"); then
			_normalize_log_timing "${_repo_timing}${_repo_gh_calls}" "$_repo_start" 1
			continue
		fi

		# Pass 1: status:queued or status:in-progress with no assignees (original)
		local issue_rows
		issue_rows=$(printf '%s' "$issue_rows_json" | jq -r '.[] | select(((.labels | map(.name) | index("status:queued")) or (.labels | map(.name) | index("status:in-progress"))) and ((.assignees | length) == 0)) | .number' 2>/dev/null) || issue_rows=""

		# Pass 2b (t3425): status:available + feedback-routed issues that were
		# requeued for worker dispatch but retained stale interactive ownership.
		local stale_feedback_rows=""
		stale_feedback_rows=$(_normalize_get_stale_feedback_interactive_rows "$issue_rows_json" "$slug")
		_normalize_clear_stale_feedback_rows "$slug" "$stale_feedback_rows"

		# Stale zero-output brief-rewrite recovery: after old infra failures are
		# auto-approved, requeue worker-origin issues for a fresh dispatch instead
		# of leaving them assigned with no active status label.
		local stale_brief_rows=""
		stale_brief_rows=$(_normalize_get_stale_brief_rewrite_rows "$issue_rows_json")
		_normalize_requeue_stale_brief_rewrite_rows "$slug" "$stale_brief_rows" "$_PIR_ADD_LABEL_FLAG" "$_PIR_REMOVE_LABEL_FLAG" "$_PIR_REMOVE_ASSIGNEE_FLAG"

		# Consolidated review/CI feedback specs are worker-ready. If creation or
		# label-copying missed lifecycle labels, make them dispatchable here.
		local feedback_backfill_rows=""
		feedback_backfill_rows=$(_normalize_get_feedback_backfill_rows "$issue_rows_json")
		_normalize_backfill_feedback_rows "$slug" "$feedback_backfill_rows"

		# Only active worker states receive assignment normalization. Available
		# feedback-routed worker issues may stay unassigned until the atomic dispatch
		# claim path transitions them back to status:queued/status:in-progress.
		local all_rows=""
		all_rows=$(printf '%s\n' "$issue_rows" | grep -E '^[0-9]+$' | sort -u -n) || all_rows=""
		if [[ -z "$all_rows" ]]; then
			_normalize_log_timing "${_repo_timing}${_repo_gh_calls}" "$_repo_start" 0
			continue
		fi

		while IFS= read -r issue_number; do
			[[ "$issue_number" =~ ^[0-9]+$ ]] || continue
			total_checked=$((total_checked + 1))

			# t1996: Guard against the multi-runner assignment race.
			if [[ -x "$dedup_helper" ]]; then
				local _is_assigned_output=""
				if _is_assigned_output=$("$dedup_helper" is-assigned "$issue_number" "$slug" "$runner_user" 2>/dev/null); then
					echo "[pulse-wrapper] Assignment normalization: skipping #${issue_number} in ${slug} — already claimed by another runner (${_is_assigned_output})" >>"$LOGFILE"
					total_skipped_claimed=$((total_skipped_claimed + 1))
					continue
				fi
			fi

			# Do not fabricate ownership for origin:interactive issues without an
			# interactive stamp: the stampless-release pass would unassign this
			# runner again, producing an assign/unassign loop.
			local _is_interactive=""
			_is_interactive=$(printf '%s' "$issue_rows_json" | jq -r --argjson n "$issue_number" --arg oi "$_PIR_ORIGIN_INTERACTIVE" '[.[] | select(.number == $n) | .labels[].name] | index($oi) != null' 2>/dev/null) || _is_interactive=""
			if [[ "$_is_interactive" == "true" && ! -f "${HOME}/.aidevops/.agent-workspace/interactive-claims/${slug//\//-}-${issue_number}.json" ]]; then
				total_skipped_claimed=$((total_skipped_claimed + 1))
				continue
			fi

			_repo_gh_calls=$((_repo_gh_calls + 1))
			if gh issue edit "$issue_number" --repo "$slug" --add-assignee "$runner_user" >/dev/null 2>&1; then
				total_assigned=$((total_assigned + 1))
			fi
		done <<<"$all_rows"
		_normalize_log_timing "${_repo_timing}${_repo_gh_calls}" "$_repo_start" 0
	done < <(_normalize_rotated_slugs reassign_self "$(jq -r '.initialized_repos[] | select(.maintenance != false and .pulse == true and (.local_only // false) == false and .slug != "") | .slug // ""' "$repos_json" || true)")

	if [[ "$total_checked" -gt 0 ]]; then
		echo "[pulse-wrapper] Assignment normalization: assigned ${total_assigned}/${total_checked} active unassigned issues to ${runner_user} (skipped_claimed=${total_skipped_claimed})" >>"$LOGFILE"
	fi

	return 0
}

#######################################
# Reap dead local claim stamps independently of GitHub issue discovery.
#
# The stamp directory is the authoritative recovery index: requiring a claim
# to appear in an origin:interactive + assignee query misses claims created on
# issues without that label or in repositories outside repos.json. The helper
# applies the canonical same-host PID/argv, worktree, lockdown, and lookup
# safety gates, with a bounded per-cycle scan.
#
# Returns: 0 always (best-effort; logs failures to $LOGFILE)
#######################################
_normalize_reap_dead_stamps() {
	local claim_helper="${AIDEVOPS_INTERACTIVE_SESSION_HELPER:-${_PIR_SCRIPT_DIR}/interactive-session-helper.sh}"
	[[ -x "$claim_helper" ]] || return 0

	if ! "$claim_helper" reap-dead-stamps >>"$LOGFILE" 2>&1; then
		echo "[pulse-wrapper] Dead stamp reaper failed; preserving claims for a later cycle" >>"$LOGFILE"
	fi
	return 0
}

#######################################
# GH#41190: a pulse-dispatched worker never writes an interactive-claims
# stamp, so "no stamp" alone does not prove that nobody owns an
# origin:interactive issue. Apply the stale pass's liveness evidence before
# the stampless release mutates it: a local worker process
# (has_worker_for_repo_issue) or a live trusted DISPATCH_CLAIM/DISPATCH_LEASE
# (_normalize_stale_has_live_lease). Unreadable lease evidence fails closed.
# Args: $1 issue number, $2 slug, $3 now epoch, $4 runner login
# Returns: 0 = owned or unverifiable (skip release), 1 = no live owner
#######################################
_normalize_stampless_has_live_owner() {
	local issue_num="$1"
	local slug="$2"
	local now_epoch="$3"
	local runner_user="$4"
	local comments="" lease_rc=0

	if declare -F has_worker_for_repo_issue >/dev/null 2>&1 &&
		has_worker_for_repo_issue "$issue_num" "$slug"; then
		echo "[pulse-wrapper] Stampless interactive auto-release: skip #${issue_num} in ${slug} — live headless worker" >>"$LOGFILE"
		return 0
	fi
	if ! declare -F _normalize_stale_issue_comments >/dev/null 2>&1 ||
		! declare -F _normalize_stale_has_live_lease >/dev/null 2>&1; then
		echo "[pulse-wrapper] Stampless interactive auto-release: skip #${issue_num} in ${slug} — lease helpers unavailable" >>"$LOGFILE"
		return 0
	fi
	if ! comments=$(_normalize_stale_issue_comments "$slug" "$issue_num"); then
		echo "[pulse-wrapper] Stampless interactive auto-release: skip #${issue_num} in ${slug} — cannot read dispatch lease evidence" >>"$LOGFILE"
		return 0
	fi
	_normalize_stale_has_live_lease "$comments" "$now_epoch" "$runner_user" || lease_rc=$?
	if [[ "$lease_rc" -eq 0 ]]; then
		echo "[pulse-wrapper] Stampless interactive auto-release: skip #${issue_num} in ${slug} — live dispatch lease" >>"$LOGFILE"
		return 0
	fi
	if [[ "$lease_rc" -ne 1 ]]; then
		echo "[pulse-wrapper] Stampless interactive auto-release: skip #${issue_num} in ${slug} — dispatch lease evidence unreadable" >>"$LOGFILE"
		return 0
	fi
	# GH#43338: an unexpired interactive-claim lease_until owns the issue even
	# when the local stamp file is absent on this host.
	if _normalize_stampless_has_live_interactive_lease "$comments" "$now_epoch" "$runner_user"; then
		echo "[pulse-wrapper] Stampless interactive auto-release: skip #${issue_num} in ${slug} — unexpired interactive claim lease" >>"$LOGFILE"
		return 0
	fi
	return 1
}

#######################################
# GH#43338: true when the latest interactive-claim or release comment by the
# runner is a claim whose lease_until is still in the future.
# Args: $1 comments JSON (slurped pages or flat), $2 now epoch, $3 runner login
# Returns: 0 = live lease, 1 = none/expired/released/unreadable
#######################################
_normalize_stampless_has_live_interactive_lease() {
	local comments="$1"
	local now_epoch="$2"
	local runner_user="$3"
	local live=""
	[[ "$now_epoch" =~ ^[0-9]+$ && -n "$runner_user" ]] || return 1
	live=$(printf '%s' "$comments" | jq -r --argjson now "$now_epoch" --arg self "$runner_user" '
		def is_release:
			test("(^|\n)(CLAIM_RELEASED reason=[^[:space:]]+|OWNERSHIP_TRANSITION transition=release([[:space:]]|$))");
		[if type == "array" then flatten[] else empty end | objects
			| select((.user.login // "") == $self)
			| select((.body // "") | test("(^|\n)<!-- aidevops-interactive-claim/v1 -->") or is_release)]
		| sort_by((.created_at // ""), (.id // 0)) | last // {} | (.body // "") as $b
		| if ($b | is_release) then false
		  else (($b | capture("lease_until=(?<v>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)").v? // "")
			| if . == "" then false else (fromdateiso8601 > $now) end)
		  end
	' 2>/dev/null) || return 1
	[[ "$live" == true ]]
}

#######################################
# GH#43213: never release a claim that is explicitly protected. no-takeover is
# an operator instruction; a stamp written after the listing was taken is a
# live claim. Args: $1 issue, $2 slug, $3 ",label,label," tokens, $4 stamp path
# Returns: 0 = protected (skip release), 1 = releasable
#######################################
_normalize_stampless_is_protected() {
	local issue_num="$1"
	local slug="$2"
	local label_tokens="$3"
	local stamp="$4"

	if [[ "$label_tokens" == *",no-takeover,"* ]]; then
		echo "[pulse-wrapper] Stampless interactive auto-release: skip #${issue_num} in ${slug} — no-takeover label" >>"$LOGFILE"
		return 0
	fi
	local manual_hold=""
	for manual_hold in no-auto-dispatch hold-for-review parent-task; do
		if [[ "$label_tokens" == *",${manual_hold},"* ]]; then
			echo "[pulse-wrapper] Stampless interactive auto-release: skip #${issue_num} in ${slug} — ${manual_hold} label (GH#43338)" >>"$LOGFILE"
			return 0
		fi
	done
	[[ -f "$stamp" ]] && return 0
	return 1
}

#######################################
# GH#41663/GH#35218: post the attributable stale-reset release, then reset a
# stampless issue to available. A failed audit post skips the reset; the next
# cycle retries it.
# Args: $1 issue_num, $2 slug, $3 runner_user, $4 age_threshold_seconds,
#       $5 status description for the log, $6 reset conditions for the log
# Returns: 0 when the issue was reset, 1 otherwise
#######################################
_normalize_stampless_audited_reset() {
	local issue_num="$1"
	local slug="$2"
	local runner_user="$3"
	local age_threshold_seconds="$4"
	local status_desc="$5"
	local conditions="$6"

	if ! _normalize_stale_post_release "$issue_num" "$slug" "$runner_user" "path=stampless"; then
		echo "[pulse-wrapper] Stampless interactive auto-release: skip #${issue_num} in ${slug} — release audit comment not posted" >>"$LOGFILE"
		return 1
	fi
	if set_issue_status "$issue_num" "$slug" "available" --remove-assignee "$runner_user" >/dev/null 2>&1; then
		echo "[pulse-wrapper] Stampless interactive auto-release: reset ${status_desc} #${issue_num} in ${slug} to available (>${age_threshold_seconds}s old, ${conditions})" >>"$LOGFILE"
		return 0
	fi
	return 1
}

#######################################
# (t2148) Auto-recover stampless origin:interactive claims.
#
# Closes the leak described on GH#19380: issues created during an
# interactive session carry `origin:interactive` + owner assignee (per
# claim-task-id.sh / t1970), but the session may never run
# `interactive-session-helper.sh claim`. No stamp is written, so
# `scan-stale` Phase 1 can't detect the claim, yet `_has_active_claim`
# in dispatch-dedup-helper.sh treats the label alone as an active
# claim — blocking pulse dispatch permanently until manual unassign.
#
# This pass finds issues with:
#   - origin:interactive label
#   - runner_user assigned
#   - no matching stamp file in $HOME/.aidevops/.agent-workspace/interactive-claims/
#   - updatedAt older than age_threshold_seconds
#   - no live headless worker or dispatch lease (GH#41190)
#
# Action: unassign runner_user. Leaves `origin:interactive` label intact
# (it's historical fact about creation, not a live claim signal once
# the assignee is cleared). Does NOT touch status labels — the combined
# dedup rule (t1996) no longer blocks on label alone, so the pulse can
# pick up the issue on the next cycle.
#
# Threshold rationale (1h default — t2942):
#   - matches status-based stale recovery (1h) because the absence of
#     a stamp file is itself the liveness signal: a genuine interactive
#     session that calls `interactive-session-helper.sh claim` creates
#     a stamp; sessions that only self-assigned via `claim-task-id.sh`
#     (per t1970) and never invoked the formal claim helper produce no
#     stamp, indicating the session was ad-hoc and almost certainly ended.
#   - shorter than scan-stale Phase 2 (14d) because this is a more
#     targeted signal (assignee + label + no stamp)
#   - history (t2148): the original default was 24h to "protect genuine
#     long-running interactive work". In practice every interactive
#     session starts stampless until/unless the formal claim helper runs,
#     and most never do — so 24h became a productivity tax that blocked
#     pulse dispatch for up to a full day per abandoned claim. The pulse
#     interval is ~10min, so 1h still gives 6 cycles of grace plus the
#     proactive session-start `scan-stale` Phase 1a is the primary
#     cleanup mechanism. Override via STAMPLESS_INTERACTIVE_AGE_THRESHOLD
#     env var (set to 86400 to restore the t2148 24h behaviour).
#
# Args:
#   $1 runner_user            — GH login of current runner
#   $2 repos_json             — path to repos.json
#   $3 now_epoch              — current Unix timestamp (date +%s)
#   $4 age_threshold_seconds  — minimum age before auto-unassign
# Returns: 0 always (best-effort; logs summary to $LOGFILE)
#######################################
_normalize_unassign_stampless_interactive() {
	local runner_user="$1"
	local repos_json="$2"
	local now_epoch="$3"
	local age_threshold_seconds="$4"

	local stamp_dir="${CLAIM_STAMP_DIR:-${HOME}/.aidevops/.agent-workspace/interactive-claims}"
	local total_released=0

	local cutoff=$((now_epoch - age_threshold_seconds))

	while IFS= read -r slug; do
		[[ -n "$slug" ]] || continue
		_normalize_mark_repo_started unassign_stampless_interactive "$slug"
		if ! declare -F repo_allows_pulse_write_actions >/dev/null 2>&1 \
			|| ! repo_allows_pulse_write_actions "$slug"; then
			continue
		fi

		# Live (non-cache) listing: shared per-run listing filtered to the
		# runner's origin:interactive issues (see _normalize_stampless_fetch).
		local json
		json=$(_normalize_stampless_fetch "$slug" "$runner_user")
		[[ -n "$json" && "$json" != "null" ]] || continue

		# GH#20048: filter out non-task issues (routine-tracking, supervisor, etc.)
		# before the age cutoff so they are never auto-unassigned.
		json=$(printf '%s' "$json" | _filter_non_task_issues) || json=""
		[[ -n "$json" && "$json" != "[]" ]] || continue

		# Filter: updatedAt older than cutoff
		local rows
		rows=$(printf '%s' "$json" | jq -r --arg cutoff "$cutoff" '
			[.[] | select(
				(.updatedAt | sub("\\.[0-9]+Z$"; "Z") | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) < ($cutoff | tonumber)
			) | .number] | .[]
		' 2>/dev/null) || rows=""
		[[ -n "$rows" ]] || continue

		# Flatten slug to stamp-file prefix: "owner/repo" → "owner-repo"
		local slug_flat="${slug//\//-}"

		local issue_num="" stamp=""
		while IFS= read -r issue_num; do
			[[ "$issue_num" =~ ^[0-9]+$ ]] || continue
			stamp="${stamp_dir}/${slug_flat}-${issue_num}.json"

			if [[ -f "$stamp" ]]; then
				# Stamped claims are handled once per pulse by the direct bounded
				# reaper. This pass remains strictly for stampless candidates.
				continue
			fi

			# GH#41190: dispatched workers own the issue without a stamp.
			if _normalize_stampless_has_live_owner "$issue_num" "$slug" "$now_epoch" "$runner_user"; then
				continue
			fi

			local labels_csv=""
			labels_csv=$(printf '%s' "$json" | jq -r --argjson n "$issue_num" '[.[] | select(.number == $n) | .labels[].name] | join(",")' 2>/dev/null) || labels_csv=""
			local label_tokens=",${labels_csv},"
			if _normalize_stampless_is_protected "$issue_num" "$slug" "$label_tokens" "$stamp"; then
				continue
			fi
			local active_status_re=",(${_PIR_STATUS_IN_PROGRESS}|${_PIR_STATUS_QUEUED}|${_PIR_STATUS_CLAIMED}),"
			if [[ "$label_tokens" == *",status:in-review,"* ]]; then
				local open_pr_count=0 open_pr_rc=0
				open_pr_count=$(gh_pr_list --repo "$slug" --state open --search "$issue_num" --json number --jq 'length' 2>/dev/null) || open_pr_rc=$?
				if [[ "$open_pr_rc" -ne 0 ]]; then
					echo "[pulse-wrapper] Stampless interactive auto-release: skip #${issue_num} in ${slug} — cannot verify open PR count" >>"$LOGFILE"
					continue
				fi
				[[ "$open_pr_count" =~ ^[0-9]+$ ]] || open_pr_count=0
				if [[ "$open_pr_count" -gt 0 ]]; then
					continue
				fi
				if _normalize_stampless_audited_reset "$issue_num" "$slug" "$runner_user" \
					"$age_threshold_seconds" "status:in-review" "no stamp, no open PR"; then
					total_released=$((total_released + 1))
				fi
			elif [[ "$label_tokens" =~ $active_status_re ]]; then
				# Reset lifecycle state too, otherwise the reassign pass re-claims it
				# (or an unassigned status:claimed is left behind).
				if _normalize_stampless_audited_reset "$issue_num" "$slug" "$runner_user" \
					"$age_threshold_seconds" "active status" "no stamp"; then
					total_released=$((total_released + 1))
				fi
			elif gh_issue_edit_safe "$issue_num" --repo "$slug" --remove-assignee "$runner_user" >/dev/null 2>&1; then
				echo "[pulse-wrapper] Stampless interactive auto-release: unassigned ${runner_user} from #${issue_num} in ${slug} (>${age_threshold_seconds}s old, no stamp)" >>"$LOGFILE"
				total_released=$((total_released + 1))
			fi
		done <<<"$rows"
	done < <(_normalize_rotated_slugs unassign_stampless_interactive "$(jq -r '.initialized_repos[] | select((.local_only // false) == false and .slug != "") | .slug // ""' "$repos_json" 2>/dev/null || true)")

	if [[ "$total_released" -gt 0 ]]; then
		echo "[pulse-wrapper] Stampless interactive cleanup: released ${total_released} issues for dispatch" >>"$LOGFILE"
	fi

	return 0
}
