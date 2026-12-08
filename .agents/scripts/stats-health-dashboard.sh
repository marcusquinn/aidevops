#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Stats Health Dashboard — Orchestrator
# =============================================================================
# Per-repo pinned health issue dashboards.
#
# Extracted from stats-functions.sh via the phased decomposition plan:
#   todo/plans/stats-functions-decomposition.md  (Phase 3)
#
# This module is sourced by stats-functions.sh. It MUST NOT be executed
# directly — it relies on the orchestrator having sourced:
#   shared-constants.sh
#   worker-lifecycle-common.sh
# and having defined all stats-* configuration constants in the bootstrap
# section of stats-functions.sh.
#
# Sub-libraries (sourced below):
#   - stats-health-dashboard-issue.sh  (issue lifecycle: find/create/resolve/dedup/pin)
#   - stats-health-dashboard-data.sh   (data gathering, body formatting, person stats)
#
# Dependencies on other stats modules:
#   - stats-shared.sh (calls _get_runner_role, _dashboard_identity_aliases)
#
# Globals read:
#   - LOGFILE, REPOS_JSON, PERSON_STATS_INTERVAL, PERSON_STATS_LAST_RUN,
#     PERSON_STATS_CACHE_DIR, SESSION_COUNT_WARN
# Globals written:
#   - none (stats modules write only to disk under ~/.aidevops/logs/)

# Include guard — prevent double-sourcing
[[ -n "${_STATS_HEALTH_DASHBOARD_LOADED:-}" ]] && return 0
_STATS_HEALTH_DASHBOARD_LOADED=1

# t2687: sentinel returned by _find_health_issue when a gh query fails
# (rate limit, network, API 5xx). Callers treat this as "abstain this
# cycle" — never fall through to _create_health_issue, which would
# create a duplicate while the dedup lookups are silently unable to
# see existing ones.
readonly _HEALTH_QUERY_FAILED_SENTINEL="__QUERY_FAILED__"
readonly _HEALTH_CROSS_REPO_MAX_REPOS=30
# An otherwise-idle Pulse still proves the supervisor is alive. Keep its
# dashboard marker within one stats cycle so the single-glance surface does
# not contradict a fresh local heartbeat for up to one hour.
readonly _HEALTH_IDLE_REFRESH_INTERVAL_DEFAULT=3600
readonly _HEALTH_ACTIVITY_STATE_ACTIVE="active"
readonly _HEALTH_ACTIVITY_STATE_IDLE="idle"
# The framework dashboard is the primary operator health surface. Refresh it
# before lower-priority managed repositories so a bounded stats run still
# publishes its freshness marker when a later repository is slow or rate-limited.
readonly _HEALTH_PRIORITY_REPO_DEFAULT="marcusquinn/aidevops"

# Defensive SCRIPT_DIR fallback
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi
_STATS_HEALTH_DASHBOARD_SCRIPT_DIR="$SCRIPT_DIR"

# --- Source sub-libraries ---

# shellcheck source=./stats-health-dashboard-issue.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/stats-health-dashboard-issue.sh"

# shellcheck source=./stats-health-dashboard-data.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/stats-health-dashboard-data.sh"

# shellcheck source=./privacy-guard-helper.sh
# shellcheck disable=SC1091  # sibling library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/privacy-guard-helper.sh"

# --- Orchestration functions ---

#######################################
# Resolve current GitHub login, validating gh output before use.
# Output: validated GitHub login, or a validated local fallback
#######################################
_resolve_current_gh_login_or_fallback() {
	local gh_login=""
	local fallback_login=""

	gh_login=$(_gh_with_timeout read gh api user --jq '.login // ""') || gh_login=""
	if [[ "$gh_login" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$ ]]; then
		printf '%s' "$gh_login"
		return 0
	fi

	fallback_login=$(whoami 2>/dev/null) || fallback_login=""
	# Local system usernames are not GitHub logins; accept common POSIX-safe
	# account characters while rejecting whitespace/control characters because
	# this value is reused in labels, cache keys, and gh CLI arguments.
	if [[ "$fallback_login" =~ ^[[:alnum:]_][[:alnum:]_.-]*$ ]]; then
		echo "[stats] GitHub login unavailable or invalid; using local fallback identity: ${fallback_login}" \
			>>"${LOGFILE:-/dev/null}"
		printf '%s' "$fallback_login"
		return 0
	fi

	echo "[stats] GitHub login unavailable or invalid; using anonymous fallback identity" \
		>>"${LOGFILE:-/dev/null}"
	printf '%s' "unknown-runner"
	return 0
}

#######################################
# Resolve the identity a health dashboard is published under.
#
# Prefers the GitHub login the scheduler already verified for this cycle.
# Re-resolving per repository can fall back to a local OS account name when a
# single `gh api user` call times out, which previously published dashboards,
# labels and roles under private local usernames (GH#32730).
#
# Arguments:
#   $1 - repo slug (diagnostics only)
# Output: runner identity
# Returns: 1 when no publishable identity exists
#######################################
_resolve_health_runner_user() {
	local repo_slug="$1"
	local runner_user="${_HEALTH_SCHEDULE_RUNNER:-}"
	[[ -n "$runner_user" ]] || runner_user=$(_resolve_current_gh_login_or_fallback)
	if [[ -z "$runner_user" || "$runner_user" == "unknown-runner" ]]; then
		echo "[stats] Health issue: skipping ${repo_slug} — no verified runner identity" >>"${LOGFILE:-/dev/null}"
		return 1
	fi
	printf '%s' "$runner_user"
	return 0
}

#######################################
# Activity guard — returns 0 to proceed, 1 to skip, 2 on lookup failure.
# Active repositories refresh on the hourly stats cadence. Idle repositories
# publish their transition to idle immediately, then refresh every hour by
# default. This keeps the dashboard closely aligned with the local heartbeat
# while avoiding full activity scans and GitHub writes for unchanged idle repos.
#######################################
_check_health_issue_activity_guard() {
	local repo_slug="$1"
	local repo_path="$2"
	local runner_user="$3"
	local health_issue_file="$4"
	local runner_role="${5:-}" runner_prefix="${6:-}" role_label="${7:-}"
	local role_display="${8:-}" canonical_identity="${9:-$runner_user}" identity_aliases="${10:-$runner_user}"

	local guard_pr_count guard_assigned_count guard_auto_dispatch_count guard_worker_count
	local _guard_fields=()
	_HEALTH_ISSUE_ACTIVITY_STATE="$_HEALTH_ACTIVITY_STATE_ACTIVE"
	while IFS= read -r -d '' _gf; do
		_guard_fields+=("$_gf")
	done < <(_scan_active_workers "${repo_path:-}")
	guard_worker_count="${_guard_fields[1]:-0}"
	[[ "${guard_worker_count:-0}" -gt 0 ]] && return 0

	local guard_rc=0
	guard_pr_count=$(gh_pr_list --repo "$repo_slug" --state open \
		--json number --jq 'length' 2>/dev/null) || guard_rc=$?
	[[ $guard_rc -ne 0 ]] && return 0
	[[ "$guard_pr_count" =~ ^[0-9]+$ ]] || guard_pr_count="0"
	[[ "${guard_pr_count:-0}" -gt 0 ]] && return 0

	guard_rc=0
	guard_assigned_count=$(gh_issue_list --repo "$repo_slug" \
		--assignee "$runner_user" --state open \
		--json number --jq 'length' 2>/dev/null) || guard_rc=$?
	[[ $guard_rc -ne 0 ]] && return 0
	[[ "$guard_assigned_count" =~ ^[0-9]+$ ]] || guard_assigned_count="0"
	[[ "${guard_assigned_count:-0}" -gt 0 ]] && return 0

	guard_rc=0
	guard_auto_dispatch_count=$(gh_issue_list --repo "$repo_slug" \
		--label "auto-dispatch" --state open \
		--json number --jq 'length' 2>/dev/null) || guard_rc=$?
	[[ $guard_rc -ne 0 ]] && return 0
	[[ "$guard_auto_dispatch_count" =~ ^[0-9]+$ ]] || guard_auto_dispatch_count="0"
	[[ "${guard_auto_dispatch_count:-0}" -gt 0 ]] && return 0

	_HEALTH_ISSUE_ACTIVITY_STATE="$_HEALTH_ACTIVITY_STATE_IDLE"
	if [[ ! -f "$health_issue_file" ]]; then
		local existing_issue
		existing_issue=$(_find_health_issue "$repo_slug" "$runner_user" "$runner_role" "$runner_prefix" \
			"$role_label" "$role_display" "$health_issue_file" "$canonical_identity" "$identity_aliases")
		[[ "$existing_issue" != "$_HEALTH_QUERY_FAILED_SENTINEL" ]] || return 2
		if [[ -z "$existing_issue" ]]; then
			echo "[stats] Health issue: skipping creation for ${repo_slug} — no active PRs, assigned issues, auto-dispatch work, or workers" \
				>>"${LOGFILE:-/dev/null}"
			return 3
		fi
		_cache_health_issue_number "$existing_issue" "$health_issue_file"
	fi

	local refresh_state_file="${health_issue_file}.refresh-state"
	local previous_state="" previous_epoch="0"
	if [[ -f "$refresh_state_file" ]]; then
		IFS='|' read -r previous_state previous_epoch <"$refresh_state_file" 2>/dev/null || {
			previous_state=""
			previous_epoch="0"
		}
	fi
	[[ "$previous_epoch" =~ ^[0-9]+$ ]] || previous_epoch="0"

	# Missing/active state means this is the first observed idle cycle. Publish
	# the transition now so titles never advertise workers or queue activity for
	# the entire idle backoff window.
	[[ "$previous_state" != "$_HEALTH_ACTIVITY_STATE_IDLE" ]] && return 0

	local idle_interval="${HEALTH_IDLE_REFRESH_INTERVAL:-$_HEALTH_IDLE_REFRESH_INTERVAL_DEFAULT}"
	[[ "$idle_interval" =~ ^[0-9]+$ ]] || idle_interval="$_HEALTH_IDLE_REFRESH_INTERVAL_DEFAULT"
	local now_epoch
	now_epoch=$(date +%s)
	if [[ $((now_epoch - previous_epoch)) -ge $idle_interval ]]; then
		return 0
	fi

	local dashboard_issue="unknown"
	if [[ -f "$health_issue_file" ]]; then
		dashboard_issue=$(<"$health_issue_file") || dashboard_issue="unknown"
		[[ "$dashboard_issue" =~ ^[0-9]+$ ]] || dashboard_issue="unknown"
	fi
	echo "[stats] Health issue: deferring unchanged idle dashboard for ${repo_slug} (operator=${runner_user} issue=#${dashboard_issue} reason=idle-refresh-interval interval=${idle_interval}s)" \
		>>"${LOGFILE:-/dev/null}"
	return 1
}

_record_health_activity_guard_result() {
	local result="$1" stage_file="$2"
	if [[ "$result" -eq 2 ]]; then
		_record_health_repo_stage "$stage_file" "deferred-issue-resolution"
	elif [[ "$result" -eq 3 ]]; then
		# Confirmed absence of a dashboard (distinct from interval deferral).
		_record_health_repo_stage "$stage_file" "skipped-no-dashboard"
	else
		_record_health_repo_stage "$stage_file" "skipped-idle"
	fi
	return 0
}

#######################################
# Record the activity state only after a dashboard body update succeeds.
# Arguments:
#   $1 - health issue cache file
#   $2 - activity state (active|idle)
#######################################
_record_health_issue_refresh_state() {
	local health_issue_file="$1"
	local activity_state="$2"
	[[ "$activity_state" == "$_HEALTH_ACTIVITY_STATE_ACTIVE" \
		|| "$activity_state" == "$_HEALTH_ACTIVITY_STATE_IDLE" ]] \
		|| activity_state="$_HEALTH_ACTIVITY_STATE_ACTIVE"
	printf '%s|%s\n' "$activity_state" "$(date +%s)" >"${health_issue_file}.refresh-state"
	return 0
}

# Persist the last entered per-repository stage. A bounded child that is killed
# cannot print a useful stack trace, so this small checkpoint identifies where
# the next scheduler run should focus without claiming a successful refresh.
_record_health_repo_stage() {
	local stage_file="${1:-}" stage="${2:-unknown}"
	[[ -n "$stage_file" ]] || return 0
	printf '%s|%s\n' "$stage" "$(date +%s)" >"$stage_file"
	return 0
}

#######################################
# Persist only the trailing issue number for subsequent dashboard updates.
# Arguments:
#   $1 - resolver output or issue number
#   $2 - health issue cache file path
#######################################
_cache_health_issue_number() {
	local health_issue_number="$1"
	local health_issue_file="$2"
	local cache_issue_number

	cache_issue_number=$(printf '%s\n' "$health_issue_number" | awk '/^[0-9]+$/ { value=$0 } match($0, /\/[0-9]+$/) { value=substr($0, RSTART + 1, RLENGTH - 1) } END { if (value != "") print value }')
	printf '%s\n' "$cache_issue_number" >"$health_issue_file"
	return 0
}

#######################################
# Update the dashboard issue body, preserving failure propagation.
# Arguments:
#   $1 - health issue number
#   $2 - repo slug
#   $3 - rendered issue body
# Returns: 0 on success, wrapped command status when the body edit fails
#######################################
_update_health_issue_body_or_fail() {
	local health_issue_number="$1"
	local repo_slug="$2"
	local body="$3"
	local body_edit_stderr sanitized_body="" body_edit_ec=0

	# Health dashboards aggregate helper output from many local repositories.
	# Sanitize that output before the public write rather than letting one local
	# path prevent the entire dashboard—including its freshness marker—from
	# updating. The write wrapper independently scans the final body.
	sanitized_body=$(privacy_redact_public_text_from_inventory "$body") || {
		echo "[stats] Health issue: could not sanitize public body for #${health_issue_number}" \
			>>"${LOGFILE:-/dev/null}"
		return 1
	}

	# Use gh_issue_edit_safe (not bare `gh issue edit`) so the REST fallback
	# in shared-gh-wrappers-safe-edit.sh fires when GraphQL is rate-limited.
	# Bare `gh issue edit` always uses GraphQL and silently fails the body
	# update when the 5000/hr GraphQL budget is exhausted, leaving the
	# dashboard stale until the budget resets (up to 1h). GH#33.
	body_edit_stderr=$(_gh_with_timeout write gh_issue_edit_safe "$health_issue_number" --repo "$repo_slug" \
		--body "$sanitized_body" 2>&1 >/dev/null) || body_edit_ec=$?
	if [[ "$body_edit_ec" -ne 0 ]]; then
		echo "[stats] Health issue: failed to update body for #${health_issue_number}: ${body_edit_stderr}" \
			>>"${LOGFILE:-/dev/null}"
		return "$body_edit_ec"
	fi
	return 0
}

#######################################
# Refresh the dashboard issue title from the rendered body counts.
# Arguments:
#   $1 - health issue number
#   $2 - repo slug
#   $3 - runner title prefix
#   $4 - rendered issue body
#   $5 - snapshot timestamp (ISO8601 UTC)
#######################################
_refresh_health_issue_title_from_body() {
	local health_issue_number="$1"
	local repo_slug="$2"
	local runner_prefix="$3"
	local body="$4"
	local snapshot_iso="$5"
	local counts_raw pr_count assigned_issue_count worker_count

	# Re-extract headline counts from the rendered body to build the title.
	# Avoids relying on function-local variables from _assemble_health_issue_body.
	counts_raw=$(_extract_body_counts "$body")
	IFS='|' read -r pr_count assigned_issue_count worker_count <<<"$counts_raw"

	_update_health_issue_title \
		"$health_issue_number" "$repo_slug" "$runner_prefix" \
		"$pr_count" "$assigned_issue_count" "$worker_count" "$snapshot_iso"
	return 0
}

_run_health_issue_maintenance() {
	local repo_slug="$1" runner_user="$2" runner_role="$3" role_label="$4"
	local role_display="$5" health_issue_number="$6" canonical_identity="$7"
	local identity_aliases="$8"
	_periodic_health_issue_dedup \
		"$repo_slug" "$runner_user" "$runner_role" \
		"$role_label" "$role_display" "$health_issue_number" \
		"$canonical_identity" "$identity_aliases"
	_normalize_health_issue_labels \
		"$health_issue_number" "$repo_slug" "$runner_user" \
		"$runner_role" "$canonical_identity"
	if [[ "$runner_role" == "supervisor" ]]; then
		_ensure_health_issue_pinned "$health_issue_number" "$repo_slug" "$runner_user"
		_archive_stale_operator_dashboards "$repo_slug" "$canonical_identity"
	fi
	return 0
}

#######################################
# Update pinned health issue for a single repo
#
# Creates or updates a pinned GitHub issue with live status:
#   - Open PRs and issues counts
#   - Active headless workers (from ps)
#   - System resources (CPU, RAM)
#   - Last pulse timestamp
#
# One issue per canonical dashboard operator per repo. Uses labels
# "supervisor" or "contributor" plus "operator:<canonical>" for dedup,
# with configured local/GitHub aliases folded into that canonical identity.
# Issue number cached in ~/.aidevops/logs/ to avoid repeated lookups.
#
# Maintainers get [Supervisor:user] issues; non-maintainers get
# [Contributor:user] issues. Role determined by _get_runner_role().
#
# Arguments:
#   $1 - repo slug (owner/repo)
#   $2 - repo path (local filesystem)
#   $3 - cross-repo activity markdown (pre-computed by update_health_issues)
#   $4 - cross-repo session time markdown (pre-computed by update_health_issues)
#   $5 - cross-repo person stats markdown (pre-computed by update_health_issues)
# Returns: 0 when refreshed/skipped, wrapped status when an existing update fails
#######################################
_update_health_issue_for_repo() {
	local repo_slug="$1"
	local repo_path="$2"
	local cross_repo_md="${3:-}"
	local cross_repo_session_time_md="${4:-}"
	local cross_repo_person_stats_md="${5:-}"
	local stage_file="${6:-}"

	[[ -z "$repo_slug" ]] && return 0

	_record_health_repo_stage "$stage_file" "identity-and-role"
	local runner_user
	runner_user=$(_resolve_health_runner_user "$repo_slug") || {
		_record_health_repo_stage "$stage_file" "skipped-unverified-identity"
		return 0
	}

	local runner_role
	runner_role=$(_get_runner_role "$runner_user" "$repo_slug")

	local identity_lines canonical_identity identity_aliases
	identity_lines=$(_dashboard_identity_aliases "$runner_user")
	canonical_identity=$(printf '%s\n' "$identity_lines" | sed -n '1p')
	identity_aliases=$(printf '%s\n' "$identity_lines" | sed '1d')
	[[ -n "$canonical_identity" ]] || canonical_identity="$runner_user"
	[[ -n "$identity_aliases" ]] || identity_aliases="$runner_user"

	local role_config runner_prefix role_label role_label_color role_label_desc role_display
	# Visible title uses runner_user; canonical identity stays in labels/cache/body.
	role_config=$(_resolve_runner_role_config "$runner_user" "$runner_role")
	IFS='|' read -r runner_prefix role_label role_label_color role_label_desc role_display \
		<<<"$role_config"

	local slug_safe="${repo_slug//\//-}" cache_dir="${HOME}/.aidevops/logs"
	local canonical_identity_cache_safe
	canonical_identity_cache_safe=$(_sanitize_runner_identity_for_cache "$canonical_identity")
	local health_issue_file="${cache_dir}/health-issue-${canonical_identity_cache_safe}-${slug_safe}"
	mkdir -p "$cache_dir"

	_record_health_repo_stage "$stage_file" "activity-guard"
	_HEALTH_ISSUE_ACTIVITY_STATE="$_HEALTH_ACTIVITY_STATE_ACTIVE"
	local guard_result=0
	_check_health_issue_activity_guard \
		"$repo_slug" "$repo_path" "$runner_user" "$health_issue_file" \
		"$runner_role" "$runner_prefix" "$role_label" "$role_display" "$canonical_identity" "$identity_aliases" || guard_result=$?
	if [[ "$guard_result" -ne 0 ]]; then
		_record_health_activity_guard_result "$guard_result" "$stage_file"
		return 0
	fi
	local activity_state="${_HEALTH_ISSUE_ACTIVITY_STATE:-$_HEALTH_ACTIVITY_STATE_ACTIVE}"

	_record_health_repo_stage "$stage_file" "issue-resolution"
	local health_issue_number
	health_issue_number=$(_resolve_health_issue_number \
		"$repo_slug" "$runner_user" "$runner_role" "$runner_prefix" \
		"$role_label" "$role_label_color" "$role_label_desc" \
		"$role_display" "$health_issue_file" \
		"$canonical_identity" "$identity_aliases")
	if [[ -z "$health_issue_number" || "$health_issue_number" == "$_HEALTH_QUERY_FAILED_SENTINEL" ]]; then
		_record_health_repo_stage "$stage_file" "deferred-issue-resolution"
		return 0
	fi

	_cache_health_issue_number "$health_issue_number" "$health_issue_file"

	local now_iso
	now_iso=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

	_record_health_repo_stage "$stage_file" "data-gather"
	local body
	body=$(_assemble_health_issue_body \
		"$repo_slug" "$repo_path" "$runner_user" "$slug_safe" \
		"$now_iso" "$role_display" "$runner_role" \
		"$cross_repo_md" "$cross_repo_session_time_md" "$cross_repo_person_stats_md" \
		"$canonical_identity" "$identity_aliases")

	_record_health_repo_stage "$stage_file" "body-publication"
	local body_update_ec=0
	_update_health_issue_body_or_fail "$health_issue_number" "$repo_slug" "$body" || body_update_ec=$?
	[[ "$body_update_ec" -ne 0 ]] && return "$body_update_ec"
	_refresh_health_issue_title_from_body \
		"$health_issue_number" "$repo_slug" "$runner_prefix" "$body" "$now_iso"
	_record_health_issue_refresh_state "$health_issue_file" "$activity_state"

	_record_health_repo_stage "$stage_file" "maintenance"
	# Publish the freshness marker before periodic maintenance. The latter can
	# consume multiple GitHub requests (dedup, label normalization, pinning),
	# and must not leave the primary operator dashboard stale when the bounded
	# stats-wrapper run reaches its deadline.
	#
	# t2687: periodic dedup scan (at most once per HEALTH_DEDUP_INTERVAL
	# seconds per repo+runner+role, default 1h). Closes duplicates that
	# slipped in during past GraphQL rate-limit windows when the cache
	# was valid so the label-scan inside _find_health_issue never ran.
	_run_health_issue_maintenance \
		"$repo_slug" "$runner_user" "$runner_role" "$role_label" \
		"$role_display" "$health_issue_number" "$canonical_identity" "$identity_aliases"

	_record_health_repo_stage "$stage_file" "complete"
	return 0
}

#######################################
# Filter repo entries to repos where public routines are authorized.
# Arguments:
#   $1 - newline-delimited slug|path entries
#   $2 - authenticated GitHub user
# Output: authorized slug|path entries
#######################################
_filter_routine_eligible_repo_entries() {
	local repo_entries="$1"
	local routine_runner_user="$2"
	local slug path

	while IFS='|' read -r slug path; do
		[[ -z "$slug" ]] && continue
		if ! aidevops_can_run_repo_routines "$slug" "$routine_runner_user"; then
			echo "[stats] Health dashboard skipped for ${slug}: ${routine_runner_user} is not maintainer-equivalent" >>"$LOGFILE"
			continue
		fi
		printf '%s|%s\n' "$slug" "$path"
	done <<<"$repo_entries"
	return 0
}

#######################################
# Put the primary framework dashboard first without dropping or duplicating
# configured repositories. Deployments may override the default for forks or
# an independently managed framework repository.
# Arguments:
#   $1 - newline-delimited slug|path entries
# Output: priority entry first (when present), then all other entries in order
#######################################
_prioritize_health_repo_entries() {
	local repo_entries="$1"
	local priority_repo="${STATS_HEALTH_PRIORITY_REPO:-${AIDEVOPS_HEALTH_PRIORITY_REPO:-$_HEALTH_PRIORITY_REPO_DEFAULT}}"
	local slug path

	[[ "$priority_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || {
		printf '%s\n' "$repo_entries"
		return 0
	}

	while IFS='|' read -r slug path; do
		[[ "$slug" == "$priority_repo" ]] && printf '%s|%s\n' "$slug" "$path"
	done <<<"$repo_entries"
	while IFS='|' read -r slug path; do
		[[ -n "$slug" && "$slug" != "$priority_repo" ]] && printf '%s|%s\n' "$slug" "$path"
	done <<<"$repo_entries"
	return 0
}

# Use the same canonical operator key as publication. Attempts are separate
# from successful refresh state: retrying a failed/missing dashboard must not
# make it look fresh, but must give the next stale repository a turn.
_health_schedule_cache_file() {
	local slug="$1" runner="$2" identity
	identity=$(_dashboard_identity_aliases "$runner")
	identity="${identity%%$'\n'*}"
	identity=$(_sanitize_runner_identity_for_cache "${identity:-$runner}")
	printf '%s/.aidevops/logs/health-issue-%s-%s\n' "$HOME" "$identity" "${slug//\//-}"
	return 0
}

_order_health_repo_entries() {
	local entries="$1" runner="$2" slug path cache state epoch attempted rank=0
	while IFS='|' read -r slug path; do
		[[ -n "$slug" ]] || continue
		cache=$(_health_schedule_cache_file "$slug" "$runner")
		state="" epoch=0 attempted=0
		if [[ -f "${cache}.refresh-state" ]]; then
			IFS='|' read -r state epoch <"${cache}.refresh-state" || true
		fi
		[[ "$epoch" =~ ^[0-9]{1,11}$ ]] || epoch=0
		epoch=$((10#$epoch))
		if [[ -f "${cache}.attempt" ]]; then
			read -r attempted <"${cache}.attempt" || true
		fi
		[[ "$attempted" =~ ^[0-9]{1,11}$ ]] || attempted=0
		attempted=$((10#$attempted))
		[[ "$attempted" -le "$epoch" ]] || epoch="$attempted"
		printf '%s\t%s\t%s|%s\n' "$epoch" "$rank" "$slug" "$path"
		rank=$((rank + 1))
	done <<<"$entries" | LC_ALL=C sort -n -k1,1 -k2,2 | cut -f3-
	return 0
}

# Print "<refresh_epoch> <attempt_epoch>" for a repo's schedule cache.
_health_repo_times() {
	local slug="$1" runner="$2" cache state epoch=0 attempted=0
	cache=$(_health_schedule_cache_file "$slug" "$runner")
	if [[ -f "${cache}.refresh-state" ]]; then
		IFS='|' read -r state epoch <"${cache}.refresh-state" || true
	fi
	[[ "$epoch" =~ ^[0-9]{1,11}$ ]] || epoch=0
	if [[ -f "${cache}.attempt" ]]; then
		read -r attempted <"${cache}.attempt" || true
	fi
	[[ "$attempted" =~ ^[0-9]{1,11}$ ]] || attempted=0
	printf '%s %s\n' "$((10#$epoch))" "$((10#$attempted))"
	return 0
}

# Recovery lane: succeed when the last successful refresh is older than
# STATS_HEALTH_RECOVERY_AGE_SECONDS (default 24h), regardless of attempt status.
# A repo attempted but never refreshed (epoch 0) qualifies at once.
# Prints the refresh epoch on success.
_health_repo_needs_recovery() {
	local slug="$1" runner="$2" epoch attempted age times cache stage=""
	[[ -n "$slug" ]] || return 1
	cache=$(_health_schedule_cache_file "$slug" "$runner")
	if [[ ! -f "$cache" && -f "${cache}.stage" ]]; then
		IFS='|' read -r stage _ <"${cache}.stage" || true
		[[ "$stage" != "skipped-no-dashboard" ]] || return 1
	fi
	age=$(_stats_seconds "${STATS_HEALTH_RECOVERY_AGE_SECONDS:-86400}" 86400)
	times=$(_health_repo_times "$slug" "$runner")
	read -r epoch attempted <<<"$times"
	if [[ "$epoch" -eq 0 && "$attempted" -gt 0 ]]; then
		# Attempted but never refreshed: eligible immediately, oldest candidate.
		printf '0\n'
		return 0
	fi
	[[ "$epoch" -gt 0 ]] || return 1
	[[ "$(($(date +%s) - epoch))" -ge "$age" ]] || return 1
	printf '%s\n' "$epoch"
	return 0
}

# Move at most one recovery candidate (oldest successful refresh) to just
# after the first (priority) entry; all other ordering is unchanged.
_apply_health_recovery_lane() {
	local entries="$1" runner="$2" first="" slug path epoch best_slug="" best_epoch=0
	first=$(printf '%s\n' "$entries" | awk 'NR == 1 { print }')
	while IFS='|' read -r slug path; do
		[[ -n "$slug" && "$slug|$path" != "$first" ]] || continue
		epoch=$(_health_repo_needs_recovery "$slug" "$runner") || continue
		if [[ -z "$best_slug" || "$epoch" -lt "$best_epoch" ]]; then
			best_slug="$slug" best_epoch="$epoch"
		fi
	done <<<"$entries"
	if [[ -z "$best_slug" ]]; then
		printf '%s\n' "$entries"
		return 0
	fi
	printf '%s\n' "$first"
	while IFS='|' read -r slug path; do
		[[ "$slug" == "$best_slug" ]] && printf '%s|%s\n' "$slug" "$path"
	done <<<"$entries"
	while IFS='|' read -r slug path; do
		[[ -n "$slug" && "$slug" != "$best_slug" && "$slug|$path" != "$first" ]] && printf '%s|%s\n' "$slug" "$path"
	done <<<"$entries"
	return 0
}

# Print the slug of the second ordered entry when it qualifies for recovery.
_health_recovery_slug() {
	local entries="$1" runner="$2" entry slug
	entry=$(printf '%s\n' "$entries" | awk 'NR == 2 { print }')
	slug="${entry%%|*}"
	if _health_repo_needs_recovery "$slug" "$runner" >/dev/null; then
		printf '%s\n' "$slug"
	fi
	return 0
}

# Publish recovery before optional aggregate caches. At 36h (or no successful
# refresh yet), give it the first full budget, not the framework's remainder.
# Attempts are already persisted before work, so interruption resumes rotation
# without falsely advancing the successful-refresh marker.
_health_publication_first_entries() {
	local entries="$1" runner="$2" first recovery="" epoch attempted times
	local slug path
	first="${entries%%$'\n'*}"
	if [[ -n "${_HEALTH_RECOVERY_SLUG:-}" ]]; then
		while IFS='|' read -r slug path; do
			[[ "$slug" == "$_HEALTH_RECOVERY_SLUG" ]] && recovery="$slug|$path"
		done <<<"$entries"
	fi
	if [[ -n "$recovery" ]]; then
		times=$(_health_repo_times "$_HEALTH_RECOVERY_SLUG" "$runner")
		read -r epoch attempted <<<"$times"
		if [[ "$epoch" -eq 0 || "$(($(date +%s) - epoch))" -ge 129600 ]]; then
			printf '%s\n%s\n' "$recovery" "$first"
			return 0
		fi
	fi
	printf '%s\n' "$first"
	[[ -z "$recovery" ]] || printf '%s\n' "$recovery"
	return 0
}

# Output the publication counts for the caller's final summary.
_refresh_health_first_dashboards() {
	local entries="$1" runner="$2" first_entries slug path result
	local priority_slug="${entries%%|*}" updated=0 deferred=0 failed=0
	first_entries=$(_health_publication_first_entries "$entries" "$runner")
	while IFS='|' read -r slug path; do
		result=0
		if [[ "$slug" == "$priority_slug" ]]; then
			_refresh_priority_health_issue "$entries" >/dev/null || result=$?
		else
			_refresh_health_repo_bounded "$slug" "$path" "" "" "" >/dev/null || result=$?
		fi
		case "$result" in
		0) updated=$((updated + 1)) ;;
		75 | 124) deferred=$((deferred + 1)) ;;
		*) failed=$((failed + 1)) ;;
		esac
	done <<<"$first_entries"
	printf '%s %s %s\n' "$updated" "$deferred" "$failed"
	return 0
}

_refresh_health_repo_bounded() {
	local slug="$1" cache repo_timeout result=0 stage="unknown" started
	cache=$(_health_schedule_cache_file "$slug" "$_HEALTH_SCHEDULE_RUNNER")
	started=$(date +%s)
	[[ "$(date +%s)" -lt "$((_HEALTH_WORK_DEADLINE - 2))" ]] || return 124
	mkdir -p "${cache%/*}" || return 1
	date +%s >"${cache}.attempt" || return 1
	repo_timeout=$(_stats_seconds "${STATS_HEALTH_REPO_TIMEOUT:-60}" 60)
	[[ "$repo_timeout" -gt 0 ]] || repo_timeout=60
	if [[ "$slug" == "${_HEALTH_RECOVERY_SLUG:-}" ]]; then
		local recovery_timeout
		recovery_timeout=$(_stats_seconds "${STATS_HEALTH_RECOVERY_REPO_TIMEOUT:-120}" 120)
		[[ "$recovery_timeout" -le "$repo_timeout" ]] || repo_timeout="$recovery_timeout"
	fi
	# GH#38122: the priority (framework) dashboard is the largest repository and
	# the primary health surface. The recovery lane only ever covers the second
	# entry, so a priority data-gather slower than the base cap (~95s measured
	# against 60s) never completed and the dashboard stayed stale for days.
	if [[ -n "${_HEALTH_PRIORITY_SLUG:-}" && "$slug" == "$_HEALTH_PRIORITY_SLUG" ]]; then
		local priority_timeout
		priority_timeout=$(_stats_seconds "${STATS_HEALTH_PRIORITY_REPO_TIMEOUT:-180}" 180)
		[[ "$priority_timeout" -le "$repo_timeout" ]] || repo_timeout="$priority_timeout"
	fi
	# GH#38631: a large repository whose data-gather fills the whole budget on
	# consecutive passes gets a size-aware budget (base x (stops + 1), capped)
	# so it finishes in a bounded number of recovery passes instead of
	# starving forever at a fixed cap. Reset on success.
	local timeouts=0 max_timeout escalated
	[[ -f "${cache}.timeouts" ]] && { read -r timeouts <"${cache}.timeouts" || true; }
	[[ "$timeouts" =~ ^[0-9]{1,3}$ ]] || timeouts=0
	timeouts=$((10#$timeouts))
	if [[ "$timeouts" -gt 0 ]]; then
		max_timeout=$(_stats_seconds "${STATS_HEALTH_MAX_REPO_TIMEOUT:-300}" 300)
		escalated=$((repo_timeout * (timeouts + 1)))
		[[ "$escalated" -le "$max_timeout" ]] || escalated="$max_timeout"
		[[ "$escalated" -le "$repo_timeout" ]] || repo_timeout="$escalated"
	fi
	_stats_run_bounded "$repo_timeout" \
		"$_HEALTH_WORK_DEADLINE" _update_health_issue_for_repo "$@" "${cache}.stage" || result=$?
	if [[ "$result" -eq 0 ]]; then
		rm -f "${cache}.timeouts"
	elif [[ "$result" -eq 124 && "$(($(date +%s) - started))" -ge "$((repo_timeout - 1))" && "$timeouts" -lt 100 ]]; then
		# Only genuine per-repository budget stops count, not aggregate-deadline stops.
		printf '%s\n' "$((timeouts + 1))" >"${cache}.timeouts" || true
	fi
	if [[ "$result" -ne 0 && -f "${cache}.stage" ]]; then
		IFS='|' read -r stage _ <"${cache}.stage" || stage="unknown"
		echo "[stats] Health issue update stopped for ${slug} (rc=${result} stage=${stage:-unknown} elapsed=$(($(date +%s) - started))s timeout=${repo_timeout}s)" >>"$LOGFILE"
	fi
	return "$result"
}

#######################################
# Refresh the first priority dashboard before optional aggregate work.
# Arguments:
#   $1 - priority-ordered newline-delimited slug|path entries
# Output: refreshed priority slug, or empty when no entry exists
#######################################
_refresh_priority_health_issue() {
	local repo_entries="$1"
	local priority_entry="" priority_slug="" priority_path="" update_ec=0 cache failures=0 skip=0

	priority_entry=$(printf '%s\n' "$repo_entries" | awk 'NR == 1 { print }')
	[[ -z "$priority_entry" ]] && return 0
	IFS='|' read -r priority_slug priority_path <<<"$priority_entry"
	cache=$(_health_schedule_cache_file "$priority_slug" "$_HEALTH_SCHEDULE_RUNNER")
	if [[ -f "${cache}.priority-backoff" ]]; then
		read -r failures skip <"${cache}.priority-backoff" || true
	fi
	[[ "$failures" =~ ^[0-9]{1,6}$ ]] || failures=0
	[[ "$skip" == 1 ]] || skip=0
	# Emit the attempted slug even on failure so the best-effort caller can skip
	# an immediate retry while continuing with the remaining repositories.
	printf '%s\n' "$priority_slug"
	if [[ "$failures" -ge 3 && "$skip" -eq 1 ]]; then
		printf '%s 0\n' "$failures" >"${cache}.priority-backoff"
		echo "[stats] Health dashboard priority refresh backed off for ${priority_slug}" >>"$LOGFILE"
		return 75
	fi
	local _HEALTH_PRIORITY_SLUG="$priority_slug"
	# GH#39772: cap the priority refresh so a slow framework dashboard cannot
	# consume the whole shared window and starve every other dashboard. Keep a
	# minimum non-priority reserve; skip the cap when the window is too small to
	# give the priority repo at least 60s after reserving it.
	local nonpriority_reserve priority_floor_seconds=60 now_epoch
	nonpriority_reserve=$(_stats_seconds "${STATS_HEALTH_NONPRIORITY_RESERVE_SECONDS:-90}" 90)
	now_epoch=$(date +%s)
	if [[ "${_HEALTH_WORK_DEADLINE:-}" =~ ^[0-9]+$ ]] &&
		[[ "$((_HEALTH_WORK_DEADLINE - nonpriority_reserve - now_epoch))" -ge "$priority_floor_seconds" ]]; then
		local _HEALTH_WORK_DEADLINE=$((_HEALTH_WORK_DEADLINE - nonpriority_reserve))
	fi
	_refresh_health_repo_bounded "$priority_slug" "$priority_path" "" "" "" || update_ec=$?
	if [[ "$update_ec" -ne 0 ]]; then
		mkdir -p "${cache%/*}" || return 1
		failures=$((failures + 1))
		[[ "$failures" -lt 3 ]] || skip=1
		printf '%s %s\n' "$failures" "$skip" >"${cache}.priority-backoff"
		echo "[stats] Health issue update failed for priority ${priority_slug}" >>"$LOGFILE"
		return "$update_ec"
	fi
	rm -f "${cache}.priority-backoff"
	return 0
}

#######################################
# Skip the optional cross-repository dashboard pass when the primary
# dashboard update has already consumed most of the wrapper's time budget.
# This preserves the next scheduler interval for the primary health surface
# instead of turning a slow, non-critical repository into a timeout.
# Arguments:
#   $1 - stats refresh start epoch
# Returns: 0 to continue optional work, 1 to skip it
#######################################
_health_dashboard_optional_work_has_budget() {
	local refresh_start_epoch="$1"
	local timeout_seconds="${STATS_TIMEOUT:-600}"
	local optional_reserve_seconds="${STATS_OPTIONAL_WORK_RESERVE_SECONDS:-120}"
	local now_epoch elapsed_seconds latest_start_epoch

	[[ "$refresh_start_epoch" =~ ^[0-9]+$ ]] || return 1
	[[ "$timeout_seconds" =~ ^[0-9]+$ ]] || timeout_seconds="600"
	[[ "$optional_reserve_seconds" =~ ^[0-9]+$ ]] || optional_reserve_seconds="120"
	if [[ -n "${_HEALTH_WORK_DEADLINE:-}" ]]; then
		[[ "$(date +%s)" -lt "$((_HEALTH_WORK_DEADLINE - 2))" ]]
		return $?
	fi
	latest_start_epoch=$((timeout_seconds - optional_reserve_seconds))
	[[ "$latest_start_epoch" -gt 0 ]] || return 1
	now_epoch=$(date +%s)
	elapsed_seconds=$((now_epoch - refresh_start_epoch))
	[[ "$elapsed_seconds" -lt "$latest_start_epoch" ]]
	return $?
}

#######################################
# Build optional cross-repository dashboard sections once per refresh cycle.
# Arguments:
#   $1 - priority-ordered newline-delimited slug|path entries
#   $2-$4 - output variable names for activity, session, and person stats
#######################################
_build_cross_repo_health_summaries() {
	local repo_entries="$1"
	local activity_var="$2" session_var="$3" person_stats_var="$4"
	local cross_repo_md="" cross_repo_session_time_md="" cross_repo_person_stats_md=""
	local activity_helper="${HOME}/.aidevops/agents/scripts/contributor-activity-helper.sh"
	if [[ -x "$activity_helper" ]]; then
		local all_repo_paths
		all_repo_paths=$(printf '%s\n' "$repo_entries" | awk -F'|' 'NF >= 2 && $2 != "" { print $2 }')
		if [[ -n "$all_repo_paths" ]]; then
			local -a cross_args=()
			while IFS= read -r rp; do
				[[ -n "$rp" ]] && cross_args+=("$rp")
			done <<<"$all_repo_paths"
			if [[ ${#cross_args[@]} -gt 1 && ${#cross_args[@]} -le $_HEALTH_CROSS_REPO_MAX_REPOS ]]; then
				cross_repo_md=$(timeout 120 bash "$activity_helper" cross-repo-summary "${cross_args[@]}" --period month --format markdown || echo "_Cross-repo data unavailable._")
				if [[ -n "${_HEALTH_PRIMED_CROSS_SESSION_MD:-}" ]]; then
					cross_repo_session_time_md="$_HEALTH_PRIMED_CROSS_SESSION_MD"
				else
					cross_repo_session_time_md=$(timeout 120 bash "$activity_helper" cross-repo-session-time "${cross_args[@]}" --period all --format markdown || echo "_Cross-repo session data unavailable._")
				fi
			elif [[ ${#cross_args[@]} -gt $_HEALTH_CROSS_REPO_MAX_REPOS ]]; then
				local cross_repo_skip_message="Cross-repo summary skipped: ${#cross_args[@]} repositories exceeds limit ${_HEALTH_CROSS_REPO_MAX_REPOS}."
				echo "[stats] ${cross_repo_skip_message}" >>"${LOGFILE:-/dev/null}"
				cross_repo_md="_${cross_repo_skip_message}_"
				if [[ -n "${_HEALTH_PRIMED_CROSS_SESSION_MD:-}" ]]; then
					cross_repo_session_time_md="$_HEALTH_PRIMED_CROSS_SESSION_MD"
				else
					cross_repo_session_time_md="_${cross_repo_skip_message}_"
				fi
			fi
		fi
	fi
	local cross_repo_cache="${PERSON_STATS_CACHE_DIR}/person-stats-cache-cross-repo.md"
	if [[ -f "$cross_repo_cache" ]]; then
		cross_repo_person_stats_md=$(_read_person_stats_cache "cross-repo")
	fi
	printf -v "$activity_var" '%s' "$cross_repo_md"
	printf -v "$session_var" '%s' "$cross_repo_session_time_md"
	printf -v "$person_stats_var" '%s' "$cross_repo_person_stats_md"
	return 0
}

# Serialize the existing out-variable interface across the bounded child.
_health_summaries_json() {
	local activity="" sessions="" people=""
	_build_cross_repo_health_summaries "$1" activity sessions people
	jq -cn --arg activity "$activity" --arg sessions "$sessions" --arg people "$people" \
		'{activity:$activity,sessions:$sessions,people:$people}'
	return $?
}

_health_routine_repo_entries() {
	local runner="$1" entries
	[[ -f "$REPOS_JSON" ]] || { echo "[stats] Health dashboard skipped: repository registry missing" >>"$LOGFILE"; return 0; }
	entries=$(jq -r '.initialized_repos[] | select(.maintenance != false and .pulse == true and (.local_only // false) == false and .slug != "") | "\(.slug)|\(.path)"' "$REPOS_JSON" 2>/dev/null) || { echo "[stats] Health dashboard skipped: repository registry could not be parsed" >>"$LOGFILE"; return 1; }
	[[ -n "$entries" ]] || { echo "[stats] Health dashboard skipped: no configured eligible repositories" >>"$LOGFILE"; return 0; }
	entries=$(_stats_run_bounded 60 "$_HEALTH_WORK_DEADLINE" _filter_routine_eligible_repo_entries "$entries" "$runner") || {
		echo "[stats] Health dashboard skipped: Health dashboard permission preflight deferred/failed" >>"$LOGFILE"
		return 1
	}
	entries=$(_order_health_repo_entries "$entries" "$runner")
	[[ -n "$entries" ]] || { echo "[stats] Health dashboard skipped: no repositories passed permission preflight" >>"$LOGFILE"; return 0; }
	entries=$(_prioritize_health_repo_entries "$entries")
	_apply_health_recovery_lane "$entries" "$runner"
	return 0
}

_refresh_health_aggregate_caches() {
	local runner_user="$1" aggregate_timeout="$2"
	_stats_run_bounded "$aggregate_timeout" "$_HEALTH_WORK_DEADLINE" \
		_refresh_worker_success_rates_cache "$runner_user" ||
		echo "[stats] Health dashboard worker success-rate cache deferred/failed" >>"$LOGFILE"
	_stats_run_bounded "$aggregate_timeout" "$_HEALTH_WORK_DEADLINE" _refresh_person_stats_cache ||
		echo "[stats] Health dashboard person cache deferred/failed" >>"$LOGFILE"
	return 0
}

_lock_session_time_to_cycle_cache() {
	# Never fall back to one broad DB scan per remaining repository after the
	# bounded aggregate attempt. Missing entries retry during the next cycle.
	export AIDEVOPS_SESSION_TIME_CACHE_ONLY=1
	return 0
}

# Pre-populate the cycle session-time batch cache for every eligible repository
# in one read-only pass from the hourly profile incremental state file. When
# the snapshot is fresh, this completes in a few seconds instead of letting
# priority/recovery repositories re-scan multi-gigabyte SQLite databases.
_prime_health_session_time_cache() {
	local repo_entries="$1"
	local cache_file="${AIDEVOPS_SESSION_TIME_BATCH_CACHE:-}"
	local state_file="${AIDEVOPS_SESSION_TIME_STATE_FILE:-${HOME}/.aidevops/.agent-workspace/observability/session-time-state.json}"
	local activity_helper="${HOME}/.aidevops/agents/scripts/contributor-activity-helper.sh"
	_HEALTH_PRIMED_CROSS_SESSION_MD=""
	[[ -n "$cache_file" && -f "$state_file" && ! -L "$state_file" && -x "$activity_helper" ]] || return 0
	local -a repo_paths=()
	local _slug="" repo_path=""
	while IFS='|' read -r _slug repo_path; do
		[[ -n "$repo_path" && ( -d "${repo_path}/.git" || -f "${repo_path}/.git" ) ]] && repo_paths+=("$repo_path")
	done <<<"$repo_entries"
	[[ "${#repo_paths[@]}" -gt 0 ]] || return 0
	local prime_timeout primed_md=""
	prime_timeout=$(_stats_seconds "${STATS_HEALTH_SESSION_PRIME_TIMEOUT:-20}" 20)
	if primed_md=$(_stats_run_bounded "$prime_timeout" "$_HEALTH_WORK_DEADLINE" \
		env AIDEVOPS_SESSION_TIME_STATE_FILE="$state_file" AIDEVOPS_SESSION_TIME_STATE_SNAPSHOT=1 \
		bash "$activity_helper" cross-repo-session-time "${repo_paths[@]}" --period all --format markdown); then
		if [[ -s "$cache_file" ]]; then
			_HEALTH_PRIMED_CROSS_SESSION_MD="$primed_md"
			_lock_session_time_to_cycle_cache
		fi
	fi
	return 0
}

#######################################
# Gate background health dashboard scans on the shared REST-core worker reserve.
# Sources the circuit breaker and budget policy inside a subshell so their
# `set -euo pipefail`, `SCRIPT_DIR`, and `LOGFILE` defaults never leak into
# callers (`stats-wrapper.sh` or test harnesses).
# Returns: 0 when scan may proceed, 1 when deferred at worker reserve
#######################################
_health_dashboard_worker_reserve_allows() {
	[[ "${AIDEVOPS_IGNORE_WORKER_RESERVE:-0}" == "1" ]] && return 0
	local helper_dir="${_STATS_HEALTH_DASHBOARD_SCRIPT_DIR:-${SCRIPT_DIR:-}}"
	(
		if ! declare -F pulse_rest_core_priority_snapshot >/dev/null 2>&1 && [[ -f "${helper_dir}/pulse-rate-limit-circuit-breaker.sh" ]]; then
			# shellcheck source=./pulse-rate-limit-circuit-breaker.sh
			# shellcheck disable=SC1091  # sibling helper resolved at runtime
			source "${helper_dir}/pulse-rate-limit-circuit-breaker.sh" || true
		fi
		if ! declare -F gh_budget_worker_reserve_allows >/dev/null 2>&1 && [[ -f "${helper_dir}/shared-gh-budget-policy.sh" ]]; then
			# shellcheck source=./shared-gh-budget-policy.sh
			# shellcheck disable=SC1091  # sibling helper resolved at runtime
			source "${helper_dir}/shared-gh-budget-policy.sh" || true
		fi
		if declare -F gh_budget_worker_reserve_allows >/dev/null 2>&1; then
			gh_budget_worker_reserve_allows || exit 1
		fi
		exit 0
	) || {
		echo "[stats] Health dashboard deferred: REST-core worker reserve active" >>"${LOGFILE:-/dev/null}"
		return 1
	}
	return 0
}

#######################################
# Update health issues for ALL pulse-enabled repos
#
# Iterates repos.json and calls _update_health_issue_for_repo for each
# non-local-only repo with a slug. Runs sequentially to avoid gh API
# rate limiting. Best-effort — failures in one repo don't block others.
#######################################
_update_health_issues_with_session_cache() {
	# t2044 Phase 0: dry-run sentinel. When STATS_DRY_RUN=1, return immediately
	# to exercise the call graph without making gh/git API calls. Temporary
	# scaffolding — removed after Phase 3 merges.
	if [[ "${STATS_DRY_RUN:-}" == "1" ]]; then
		echo "[stats] Health dashboard skipped: dry-run" >>"$LOGFILE"
		return 0
	fi
	# _health_routine_repo_entries applies `.maintenance != false` before work.
	local _HEALTH_WORK_DEADLINE _HEALTH_SCHEDULE_RUNNER="" _HEALTH_RECOVERY_SLUG="" _HEALTH_PRIMED_CROSS_SESSION_MD=""
	_HEALTH_WORK_DEADLINE=$(_stats_work_deadline)
	_HEALTH_WORK_DEADLINE=$((_HEALTH_WORK_DEADLINE - $(_stats_seconds "${STATS_OPTIONAL_WORK_RESERVE_SECONDS:-120}" 120)))
	command -v gh &>/dev/null || { echo "[stats] Health dashboard skipped: gh unavailable" >>"$LOGFILE"; return 0; }
	_health_dashboard_worker_reserve_allows || return 0
	_stats_run_bounded 15 "$_HEALTH_WORK_DEADLINE" gh auth status &>/dev/null || { echo "[stats] Health dashboard skipped: gh authentication check failed or timed out" >>"$LOGFILE"; return 0; }

	local routine_runner_user
	routine_runner_user=$(_stats_run_bounded 15 "$_HEALTH_WORK_DEADLINE" aidevops_repo_state_current_user) || routine_runner_user=""
	if [[ -z "$routine_runner_user" ]]; then
		echo "[stats] Health dashboard skipped: could not resolve authenticated GitHub user" >>"$LOGFILE"
		return 0
	fi

	local repo_entries
	repo_entries=$(_health_routine_repo_entries "$routine_runner_user") || return 0
	[[ -n "$repo_entries" ]] || return 0
	_HEALTH_SCHEDULE_RUNNER="$routine_runner_user"
	_HEALTH_RECOVERY_SLUG=$(_health_recovery_slug "$repo_entries" "$routine_runner_user")
	_prime_health_session_time_cache "$repo_entries"

	local refresh_start_epoch
	refresh_start_epoch=$(date +%s)
	local priority_slug="${repo_entries%%|*}" updated=0 deferred=0 failed=0 update_ec=0
	local slug path
	read -r updated deferred failed <<<"$(_refresh_health_first_dashboards "$repo_entries" "$routine_runner_user")"
	if ! _health_dashboard_optional_work_has_budget "$refresh_start_epoch"; then
		echo "[stats] Health dashboard optional cross-repo work skipped after priority refresh exhausted its time budget" >>"$LOGFILE"
		if [[ "$failed" -gt 0 ]]; then
			echo "[stats] Health issues: failed $failed repo(s)" >>"$LOGFILE"
			return 1
		fi
		[[ "$deferred" -gt 0 ]] && echo "[stats] Health issues: deferred $deferred repo(s)" >>"$LOGFILE"
		return 0
	fi

	# Refresh person-stats cache if stale (t1426: hourly, not every pulse)
	local aggregate_timeout
	aggregate_timeout=$(_stats_seconds "${STATS_HEALTH_AGGREGATE_TIMEOUT:-30}" 30)
	_refresh_health_aggregate_caches "$routine_runner_user" "$aggregate_timeout"

	local cross_repo_md=""
	local cross_repo_session_time_md=""
	local cross_repo_person_stats_md=""
	local summaries=""
	if summaries=$(_stats_run_bounded "$aggregate_timeout" "$_HEALTH_WORK_DEADLINE" _health_summaries_json "$repo_entries"); then
		cross_repo_md=$(jq -r '.activity' <<<"$summaries")
		cross_repo_session_time_md=$(jq -r '.sessions' <<<"$summaries")
		cross_repo_person_stats_md=$(jq -r '.people' <<<"$summaries")
	else
		echo "[stats] Health dashboard aggregate summaries deferred/failed" >>"$LOGFILE"
	fi
	_lock_session_time_to_cycle_cache

	while IFS='|' read -r slug path; do
		[[ -z "$slug" ]] && continue
		[[ "$slug" == "$priority_slug" || "$slug" == "${_HEALTH_RECOVERY_SLUG:-}" ]] && continue
		if ! _health_dashboard_optional_work_has_budget "$refresh_start_epoch"; then
			echo "[stats] Health dashboard repository pass deferred: reserved quality/cleanup budget" >>"$LOGFILE"
			break
		fi
		update_ec=0
		_refresh_health_repo_bounded "$slug" "$path" "$cross_repo_md" "$cross_repo_session_time_md" "$cross_repo_person_stats_md" || update_ec=$?
		if [[ "$update_ec" -eq 75 || "$update_ec" -eq 124 ]]; then
			echo "[stats] Health issue update deferred for ${slug} (rc=${update_ec})" >>"$LOGFILE"
			deferred=$((deferred + 1))
			continue
		fi
		if [[ "$update_ec" -ne 0 ]]; then
			echo "[stats] Health issue update failed for ${slug}" >>"$LOGFILE"
			failed=$((failed + 1))
			continue
		fi
		updated=$((updated + 1))
	done <<<"$repo_entries"

	if [[ "$updated" -gt 0 ]]; then
		echo "[stats] Health issues: updated $updated repo(s)" >>"$LOGFILE"
	fi
	[[ "$deferred" -gt 0 ]] && echo "[stats] Health issues: deferred $deferred repo(s)" >>"$LOGFILE"
	if [[ "$failed" -gt 0 ]]; then
		echo "[stats] Health issues: failed $failed repo(s)" >>"$LOGFILE"
		return 1
	fi
	return 0
}

update_health_issues() {
	local cache_dir="" result=0
	cache_dir=$(mktemp -d "${TMPDIR:-/tmp}/stats-session-time.XXXXXX") || {
		echo "[stats] Health dashboard session cache initialization failed" >>"$LOGFILE"
		return 1
	}
	chmod 700 "$cache_dir" || {
		rm -rf "$cache_dir"
		return 1
	}
	(
		export AIDEVOPS_SESSION_TIME_BATCH_CACHE="${cache_dir}/periods.json"
		export AIDEVOPS_SESSION_TIME_CACHE_ONLY=0
		_update_health_issues_with_session_cache
	) || result=$?
	rm -rf "$cache_dir"
	return "$result"
}
