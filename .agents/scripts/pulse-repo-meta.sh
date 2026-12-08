#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-repo-meta.sh — Repo metadata accessors and dispatchable issue candidate lists.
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
#   - get_repo_path_by_slug
#   - get_repo_owner_by_slug
#   - get_repo_maintainer_by_slug
#   - get_repo_priority_by_slug
#   - get_repo_role_by_slug (t2145)
#   - repo_allows_pulse_write_actions (t3596)
#   - list_dispatchable_issue_candidates_json
#   - list_dispatchable_issue_candidates

# Include guard — prevent double-sourcing. pulse-wrapper.sh sources every
# module unconditionally on start, and characterization tests re-source to
# verify idempotency.
[[ -n "${_PULSE_REPO_META_LOADED:-}" ]] && return 0
_PULSE_REPO_META_LOADED=1

_PULSE_REPO_ROLE_MAINTAINER="maintainer"
_PULSE_REPO_ROLE_CONTRIBUTOR="contributor"
_PULSE_CANDIDATE_NORMALIZATION_SKIP="skip"

# shellcheck source=./infrastructure-advisory-lib.sh
# shellcheck disable=SC1091  # sibling library resolved by the orchestrator
source "${SCRIPT_DIR}/infrastructure-advisory-lib.sh"

# shellcheck source=./pulse-repo-dormancy.sh
source "${SCRIPT_DIR}/pulse-repo-dormancy.sh"

# shellcheck source=./pulse-repo-auth-status-lib.sh
source "${SCRIPT_DIR}/pulse-repo-auth-status-lib.sh"

#######################################
# Resolve managed repo path from slug
# Arguments:
#   $1 - repo slug (owner/repo)
# Returns: path via stdout (empty if not found)
#######################################
get_repo_path_by_slug() {
	local repo_slug="$1"
	if [[ -z "$repo_slug" ]] || [[ ! -f "$REPOS_JSON" ]]; then
		echo ""
		return 0
	fi

	local repo_path
	repo_path=$(jq -r --arg slug "$repo_slug" '.initialized_repos[] | select(.slug == $slug) | .path // ""' "$REPOS_JSON" 2>/dev/null | sed -n '1p')
	echo "$repo_path"
	return 0
}

#######################################
# Resolve repo owner login from slug
# Arguments:
#   $1 - repo slug (owner/repo)
# Returns: owner login via stdout (empty if invalid)
#######################################
get_repo_owner_by_slug() {
	local repo_slug="$1"
	if [[ -z "$repo_slug" ]] || [[ "$repo_slug" != */* ]]; then
		echo ""
		return 0
	fi

	echo "${repo_slug%%/*}"
	return 0
}

#######################################
# Resolve repo maintainer login from repos.json
# Arguments:
#   $1 - repo slug (owner/repo)
# Returns: maintainer login via stdout (empty if missing)
#######################################
get_repo_maintainer_by_slug() {
	local repo_slug="$1"
	if [[ -z "$repo_slug" ]] || [[ ! -f "$REPOS_JSON" ]]; then
		echo ""
		return 0
	fi

	local maintainer
	maintainer=$(jq -r --arg slug "$repo_slug" '.initialized_repos[] | select(.slug == $slug) | .maintainer // ""' "$REPOS_JSON" 2>/dev/null) || maintainer=""
	printf '%s\n' "$maintainer"
	return 0
}

#######################################
# Resolve repo priority class from repos.json
# Arguments:
#   $1 - repo slug (owner/repo)
# Returns: priority via stdout (product/tooling/profile, default tooling)
#######################################
get_repo_priority_by_slug() {
	local repo_slug="$1"
	if [[ -z "$repo_slug" ]] || [[ ! -f "$REPOS_JSON" ]]; then
		echo "tooling"
		return 0
	fi

	local repo_priority
	repo_priority=$(jq -r --arg slug "$repo_slug" '.initialized_repos[] | select(.slug == $slug) | .priority // "tooling"' "$REPOS_JSON" 2>/dev/null | sed -n '1p')
	if [[ -z "$repo_priority" ]]; then
		repo_priority="tooling"
	fi
	printf '%s\n' "$repo_priority"
	return 0
}

#######################################
# Resolve repo role from repos.json
#
# Returns "maintainer" or "contributor". Resolution order:
#   1. Explicit "role" field in repos.json entry
#   2. Configured maintainer or slug owner matches current gh user → maintainer
#   3. Default: contributor (safe default — gates scanners rather than
#      allowing them on repos we don't own)
#
# The role controls which pulse scanners run against the repo:
#   - maintainer: all scanners (review-followup, quality-debt,
#     file-size-debt, function-complexity-debt, complexity scans)
#   - contributor: session-miner and memory-miner only (data only the
#     contributor has). Scanners that operate on repo data the maintainer
#     already has are blocked to avoid NMR noise (t2145, GH#19341).
#
# Arguments:
#   $1 - repo slug (owner/repo)
# Returns: role via stdout ("maintainer" or "contributor")
#######################################
get_repo_role_by_slug() {
	local repo_slug="$1"
	if [[ -z "$repo_slug" ]]; then
		echo "$_PULSE_REPO_ROLE_CONTRIBUTOR"
		return 0
	fi

	# 1. Explicit role field in repos.json
	local configured_maintainer=""
	if [[ -f "$REPOS_JSON" ]]; then
		local explicit_role
		explicit_role=$(jq -r --arg slug "$repo_slug" \
			'.initialized_repos[] | select(.slug == $slug) | .role // ""' \
			"$REPOS_JSON" 2>/dev/null | sed -n '1p') || explicit_role=""
		if [[ "$explicit_role" == "$_PULSE_REPO_ROLE_MAINTAINER" || "$explicit_role" == "$_PULSE_REPO_ROLE_CONTRIBUTOR" ]]; then
			printf '%s\n' "$explicit_role"
			return 0
		fi
		configured_maintainer=$(jq -r --arg slug "$repo_slug" \
			'.initialized_repos[] | select(.slug == $slug) | .maintainer // ""' \
			"$REPOS_JSON" 2>/dev/null | sed -n '1p') || configured_maintainer=""
	fi

	# 2. Auto-detect from configured maintainer or slug owner vs current gh user.
	# Cache the gh user for the process lifetime to avoid repeated API calls.
	if [[ -z "${_CACHED_GH_USER:-}" ]]; then
		_CACHED_GH_USER=$(gh api user --jq '.login' 2>/dev/null) || _CACHED_GH_USER=""
	fi
	local slug_owner="${repo_slug%%/*}"
	if [[ -n "$_CACHED_GH_USER" && ( "$configured_maintainer" == "$_CACHED_GH_USER" || "$slug_owner" == "$_CACHED_GH_USER" ) ]]; then
		echo "$_PULSE_REPO_ROLE_MAINTAINER"
		return 0
	fi

	# 3. Default: contributor (safe — blocks scanners on repos we don't own)
	echo "$_PULSE_REPO_ROLE_CONTRIBUTOR"
	return 0
}

#######################################
# Return success only for repos where pulse may write to GitHub PR/issue state.
# Contributor/read-only repos stay noise-free: session and memory mining remain
# allowed, but merge/stuck/dirty sweeps must not post, label, close, or rebase.
# The live GitHub collaborator permission check is authoritative because public
# issue comments can otherwise succeed for users with no repo relationship.
# Arguments:
#   $1 - repo slug (owner/repo)
# Returns: 0 when current runner has admin/maintain/write, 1 otherwise
#######################################
repo_allows_pulse_write_actions() {
	local repo_slug="$1"
	local repo_role=""
	repo_role=$(get_repo_role_by_slug "$repo_slug") || return 1
	[[ "$repo_role" == "$_PULSE_REPO_ROLE_MAINTAINER" ]] || return 1

	# #aidevops:trust-boundary — never rely on repos.json role or successful
	# public comments as authority. Require the authenticated runner to be an
	# admin, maintainer, or write collaborator on the target repo.
	if ! declare -F _gh_current_user_allows_repo_write >/dev/null 2>&1; then
		return 1
	fi
	_gh_current_user_allows_repo_write "$repo_slug"
	return $?
}

#######################################
# Return dispatchable issue candidates as JSON for one repo.
#
# Design: this function is intentionally permissive — it returns all
# open issues that are not in a hard-blocked terminal state. It does NOT
# filter by assignee or active-claim status label. Both are included in
# the output JSON (.assignees and .labels arrays) for use by downstream
# dispatch logic.
#
# The combined "label AND assignee" dedup gate (t1996 canonical rule) is
# enforced downstream by dispatch_with_dedup() → check_dispatch_dedup()
# Layer 6 (dispatch-dedup-helper.sh is-assigned). Applying it here would
# require per-issue API calls on a batch response, which is expensive.
#
# The jq filter excludes only deterministic blockers:
#   - status:blocked (explicit hold)
#   - needs-* (waiting for maintainer action)
#   - supervisor/persistent/routine-tracking (non-work telemetry)
#   - infrastructure + source:ci-failure-miner (operational advisories)
#   - parent-task (decomposition tracker, never directly dispatchable; t2924)
#   - no-auto-dispatch (explicit dispatch opt-out; t2924)
#   - status:needs-info (waiting for contributor evidence)
#   - status:in-progress, status:in-review, status:claimed without auto-dispatch
#     (active claims that the dispatcher would otherwise block; t2924)
#   - status:done (completed work, never dispatchable)
# Everything else passes through for the downstream dedup layers to decide.
#
# t2924 rationale: filtering these at candidate-build time (instead of dispatch
# time) avoids re-evaluating the same blocked candidates on every pulse cycle
# (~10s interval). With 200+ candidates and parent-task issues frequently
# appearing in the top of the ranked list, this saves measurable GraphQL+CPU
# per cycle. The dispatch-time check (dispatch-dedup-helper.sh::is-assigned)
# remains as defense-in-depth for the race window between candidate build and
# dispatch.
#
# Auto-dispatch is an explicit worker handoff, so active status labels must not
# hide those issues from stale-assignment recovery. They stay in the candidate
# stream and Layer 6 decides whether the claim is live, stale, or safe to take.
#
# Arguments:
#   $1 - repo slug (owner/repo)
#   $2 - max issues to fetch (optional, default 100)
#   $3 - optional private file for the exact raw open-issue snapshot
#   $4 - optional private file receiving 1 when the snapshot fetch succeeded
#   $5 - dependency normalization mode (optional: normalize or skip; default normalize)
# Returns: JSON array of issue objects (number, title, url, createdAt, updatedAt, labels, assignees)
#######################################
_pulse_issue_snapshot_is_valid() {
	local issue_json="$1"
	[[ -n "$issue_json" && "$issue_json" != "null" ]] || return 1
	printf '%s' "$issue_json" | jq -e --arg array_type array --arg object_type object --arg string_type string '
		type == $array_type and all(.[];
			type == $object_type and
			((.number // .issueNumber // null) as $number |
				if ($number | type) == "number" then
					$number >= 1 and $number <= 9007199254740991 and ($number | floor) == $number
				else false end) and
			(.labels | type) == $array_type and all(.labels[];
				type == $string_type or (type == $object_type and (.name | type) == $string_type and (.name | length) > 0 and (.name | length) <= 100)) and
			(.assignees | type) == $array_type and all(.assignees[];
				type == $string_type or (type == $object_type and (.login | type) == $string_type and (.login | test("^[A-Za-z0-9][A-Za-z0-9-]{0,38}$"))))
		)
	' >/dev/null 2>&1 || return 1
	return 0
}

#######################################
# Return success only when a bounded native GraphQL retry is safe. Candidate
# enumeration normally uses REST-first routing, but a transient REST-core error
# must not make an otherwise healthy GraphQL pool look like an empty queue.
#######################################
_pulse_candidate_graphql_retry_available() {
	local remaining="" threshold="${_GH_REST_FALLBACK_THRESHOLD:-10}"
	[[ "$threshold" =~ ^[0-9]+$ ]] || threshold=10
	if declare -F _gh_with_timeout >/dev/null 2>&1; then
		remaining=$(_gh_with_timeout read gh api rate_limit --jq '.resources.graphql.remaining' 2>/dev/null) || return 1
	else
		remaining=$(gh api rate_limit --jq '.resources.graphql.remaining' 2>/dev/null) || return 1
	fi
	[[ "$remaining" =~ ^[0-9]+$ && "$remaining" -gt "$threshold" ]]
}

#######################################
# Read a recent complete canonical issue snapshot from batch-prefetch storage.
# This is a dispatch recovery input, not fresh lifecycle authority: callers must
# keep snapshot_succeeded=0 so lock reconciliation and completeness lending stay
# fail-closed. The dispatch-time dedup/readiness gates still verify each result.
#######################################
_pulse_candidate_cached_issue_snapshot_json() {
	local repo_slug="$1"
	local helper="${PULSE_BATCH_PREFETCH_HELPER:-${SCRIPT_DIR}/pulse-batch-prefetch-helper.sh}"
	local max_age="${PULSE_DISPATCH_CANDIDATE_CACHE_MAX_AGE_SECONDS:-300}"
	local now_epoch="${PULSE_DISPATCH_CANDIDATE_NOW_EPOCH:-}"
	local snapshot="" items=""
	[[ "$max_age" =~ ^[0-9]+$ && "$max_age" -gt 0 ]] || max_age=300
	[[ -x "$helper" ]] || return 1
	if [[ -z "$now_epoch" ]]; then
		now_epoch=$(date -u +%s 2>/dev/null) || return 1
	fi
	[[ "$now_epoch" =~ ^[0-9]+$ ]] || return 1
	snapshot=$("$helper" read-snapshot --kind issues --slug "$repo_slug" --max-age "$max_age" 2>/dev/null) || return 1
	items=$(printf '%s' "$snapshot" | jq -ce \
		--argjson now "$now_epoch" --argjson max_age "$max_age" '
		select(.complete == true) |
		(.fetched_at | fromdateiso8601) as $fetched |
		select($fetched <= $now and ($now - $fetched) <= $max_age) |
		.items
	' 2>/dev/null) || return 1
	_pulse_issue_snapshot_is_valid "$items" || return 1
	printf '%s\n' "$items"
	return 0
}

#######################################
# Fetch one dispatch issue snapshot with bounded transport and cache recovery.
# Args: repo slug, limit, stderr file, source marker file.
# Stdout: validated issue JSON. Source marker: live, graphql-retry, or cache.
#######################################
_pulse_fetch_candidate_issue_snapshot_json() {
	local repo_slug="$1" limit="$2" error_file="$3" source_file="$4"
	local issue_json="" gh_exit_code=0 initial_error=""
	: >"$source_file"
	issue_json=$(gh_issue_list --repo "$repo_slug" --state open \
		--json number,title,url,assignees,labels,createdAt,updatedAt \
		--limit "$limit" 2>"$error_file") || gh_exit_code=$?
	if [[ "$gh_exit_code" -eq 0 ]] && _pulse_issue_snapshot_is_valid "$issue_json"; then
		printf 'live\n' >"$source_file"
		printf '%s\n' "$issue_json"
		return 0
	fi
	initial_error=$(<"$error_file") || initial_error=""

	if [[ "$initial_error" != *"secondary-rate-limit active=true skip=read"* ]] &&
		_pulse_candidate_graphql_retry_available; then
		gh_exit_code=0
		if declare -F _gh_with_timeout >/dev/null 2>&1; then
			issue_json=$(_gh_with_timeout read gh issue list --repo "$repo_slug" --state open \
				--json number,title,url,assignees,labels,createdAt,updatedAt \
				--limit "$limit" 2>>"$error_file") || gh_exit_code=$?
		else
			issue_json=$(gh issue list --repo "$repo_slug" --state open \
				--json number,title,url,assignees,labels,createdAt,updatedAt \
				--limit "$limit" 2>>"$error_file") || gh_exit_code=$?
		fi
		if [[ "$gh_exit_code" -eq 0 ]] && _pulse_issue_snapshot_is_valid "$issue_json"; then
			printf 'graphql-retry\n' >"$source_file"
			printf '[pulse-wrapper] list_dispatchable_issue_candidates: recovered %s via bounded native GraphQL retry\n' \
				"$repo_slug" >>"$LOGFILE"
			printf '%s\n' "$issue_json"
			return 0
		fi
	fi

	if issue_json=$(_pulse_candidate_cached_issue_snapshot_json "$repo_slug"); then
		printf 'cache\n' >"$source_file"
		printf '[pulse-wrapper] list_dispatchable_issue_candidates: recovered %s from fresh complete batch cache\n' \
			"$repo_slug" >>"$LOGFILE"
		printf '%s\n' "$issue_json"
		return 0
	fi
	local error_message=""
	error_message=$(<"$error_file") || error_message="unknown error"
	if [[ "$error_message" == *"secondary-rate-limit active=true skip=read"* ]]; then
		printf '[pulse-wrapper] list_dispatchable_issue_candidates: gh_issue_list cooldown skip for %s; recovery sources unavailable: %s\n' \
			"$repo_slug" "$error_message" >>"$LOGFILE"
	else
		printf '[pulse-wrapper] list_dispatchable_issue_candidates: live transports and fresh cache unavailable for %s: %s\n' \
			"$repo_slug" "${error_message:-unknown error}" >>"$LOGFILE"
	fi
	printf 'unavailable\n' >"$source_file"
	printf '[]\n'
	return 1
}

#######################################
# Recognize blocked readiness in both GitHub and normalized label snapshots.
#######################################
_pulse_candidate_snapshot_has_blocked_work() {
	local issue_json="$1"
	if jq -e 'any(.[]; any(.labels[]?; (.name? // .) == "status:blocked"))' <<<"$issue_json" >/dev/null 2>&1; then
		return 0
	fi
	return 1
}

#######################################
# Refresh a snapshot after dependency normalization only when the current
# snapshot contains blocked work. The source marker file is updated by fetch.
#######################################
_pulse_normalize_candidate_issue_snapshot_json() {
	local repo_slug="$1" limit="$2" mode="$3" issue_json="$4"
	local error_file="$5" source_file="$6"
	if [[ "$mode" == "$_PULSE_CANDIDATE_NORMALIZATION_SKIP" ]] ||
		! _pulse_candidate_snapshot_has_blocked_work "$issue_json" ||
		! declare -F normalize_repo_dependency_readiness_if_due >/dev/null 2>&1; then
		printf '%s\n' "$issue_json"
		return 0
	fi
	DEP_NORMALIZE_LAST_STATUS="" DEP_GRAPH_REFRESH_CHANGED_COUNT=""
	normalize_repo_dependency_readiness_if_due "$repo_slug" >/dev/null 2>&1 || true
	# GH#38275: refetch only when normalization ran and changed labels. Unknown
	# or failed status keeps the conservative refetch.
	if [[ "${DEP_NORMALIZE_LAST_STATUS:-}" == "fresh" ]] ||
		[[ "${DEP_NORMALIZE_LAST_STATUS:-}" == "ran" && "${DEP_GRAPH_REFRESH_CHANGED_COUNT:-}" == "0" ]]; then
		printf '%s\n' "$issue_json"
		return 0
	fi
	_pulse_fetch_candidate_issue_snapshot_json "$repo_slug" "$limit" "$error_file" "$source_file"
	return $?
}

#######################################
# Persist optional campaign/source completeness evidence for one snapshot.
#######################################
_pulse_persist_candidate_snapshot_evidence() {
	local repo_slug="$1" issue_json="$2" snapshot_succeeded="$3" limit="$4"
	local raw_snapshot_file="$5" snapshot_status_file="$6" completeness_file="$7"
	local normalization_mode="${8:-normalize}"
	if [[ -n "$raw_snapshot_file" ]]; then
		(
			umask 077
			printf '%s\n' "$issue_json" >"$raw_snapshot_file"
		) || printf '[pulse-wrapper] list_dispatchable_issue_candidates: unable to persist campaign snapshot for %s\n' \
			"$repo_slug" >>"$LOGFILE"
	fi
	if [[ -n "$snapshot_status_file" ]]; then
		(umask 077; printf '%s\n' "$snapshot_succeeded" >"$snapshot_status_file") || true
	fi
	# A successful bounded read is not necessarily complete. Never lend a
	# reserved class's slots based on a failed, malformed or truncated snapshot.
	# Deferred blocked readiness cannot prove absence of newly eligible work.
	if [[ "$normalization_mode" == "$_PULSE_CANDIDATE_NORMALIZATION_SKIP" ]] && _pulse_candidate_snapshot_has_blocked_work "$issue_json"; then
		return 0
	fi
	if [[ -n "$completeness_file" && "$snapshot_succeeded" == 1 ]] &&
		jq -e --argjson limit "$limit" 'length < $limit' <<<"$issue_json" >/dev/null 2>&1; then
		printf '1\n' >"$completeness_file"
	fi
	return 0
}

#######################################
# GH#38720: a snapshot with blocked work that already yields candidates is read
# in skip mode. The inline graph rebuild plus relabel batch took ~58s on the
# largest backlog, timing out its census scan (zero candidates, idle slots),
# while 399 such refreshes changed 4 labels. The dependency reconciler's stale
# sweep and ready lane (GH#38680) release ready dependants of mixed repos, and
# skip semantics keep the read from proving absence.
# Args: repo slug, requested normalization mode, issue snapshot JSON.
# Returns: 0 when a normalizing read has blocked work beside at least one
# candidate (use skip mode), else 1.
#######################################
_pulse_candidate_runnable_beside_blocked() {
	local repo_slug="$1" mode="$2" issue_json="$3" candidates_json="" count=""
	[[ "$mode" != "$_PULSE_CANDIDATE_NORMALIZATION_SKIP" ]] || return 1
	_pulse_candidate_snapshot_has_blocked_work "$issue_json" || return 1
	candidates_json=$(_filter_dispatchable_issue_candidates_json "$issue_json") || return 1
	count=$(jq -r 'arrays | length' <<<"$candidates_json" 2>/dev/null) || return 1
	[[ "$count" =~ ^[1-9][0-9]*$ ]] || return 1
	printf '[pulse-wrapper] list_dispatchable_issue_candidates: inline dependency normalization skipped for %s; %s candidate(s) already runnable (GH#38720)\n' \
		"$repo_slug" "$count" >>"$LOGFILE"
	return 0
}

#######################################
# Decide whether a candidate source may be read at all. On a gate, writes the
# empty raw snapshot/failed status evidence and sets _PULSE_CANDIDATE_GATE_RC
# to the caller's return code: 0 for a dormant repo (expected skip), 1 for an
# invalid pulse_auth configuration (GH#34552: source unavailable, never an
# empty queue). The auth fault is logged once, attributed, to LOGFILE and stderr
# instead of burning gh calls that can only fail closed.
# Args: repo slug, optional raw snapshot file, optional snapshot status file
# Returns: 0 proceed, 1 gated
#######################################
_pulse_candidate_source_gate() {
	local repo_slug="$1" raw_snapshot_file="$2" snapshot_status_file="$3"
	local auth_fault_class="" auth_fault_line=""
	_PULSE_CANDIDATE_GATE_RC=0
	if ! pulse_repo_scan_allowed "$repo_slug"; then
		_PULSE_CANDIDATE_GATE_RC=0
	elif auth_fault_class=$(pulse_repo_auth_config_fault "$repo_slug"); then
		_PULSE_CANDIDATE_GATE_RC=1
		auth_fault_line="[pulse-wrapper] list_dispatchable_issue_candidates: repo auth config invalid for ${repo_slug} (class=${auth_fault_class}); candidates unavailable; remedy: $(pulse_repo_auth_fault_remedy "$repo_slug")"
		printf '%s\n' "$auth_fault_line" >>"${LOGFILE:-/dev/null}" 2>/dev/null || true
		printf '%s\n' "$auth_fault_line" >&2
	else
		return 0
	fi
	[[ -z "$raw_snapshot_file" ]] || printf '[]\n' >"$raw_snapshot_file"
	[[ -z "$snapshot_status_file" ]] || printf '0\n' >"$snapshot_status_file"
	return 1
}

list_dispatchable_issue_candidates_json() {
	local repo_slug="$1"
	local limit="${2:-100}"
	local raw_snapshot_file="${3:-}"
	local snapshot_status_file="${4:-}"
	local dependency_normalization_mode="${5:-normalize}"
	local completeness_file="${6:-}"
	local snapshot_succeeded=0 snapshot_available=0 snapshot_source="unavailable"
	[[ -z "$completeness_file" ]] || printf '0\n' >"$completeness_file"

	if [[ -z "$repo_slug" ]]; then
		printf '[]\n'
		return 0
	fi
	[[ "$limit" =~ ^[0-9]+$ ]] || limit=100

	if ! _pulse_candidate_source_gate "$repo_slug" "$raw_snapshot_file" "$snapshot_status_file"; then
		printf '[]\n'
		return "$_PULSE_CANDIDATE_GATE_RC"
	fi
	pulse_repo_dormancy_prepare "$repo_slug"

	local issue_json="" issue_dispatch_err="" snapshot_source_file=""
	issue_dispatch_err=$(mktemp) || {
		printf '[]\n'
		return 1
	}
	snapshot_source_file=$(mktemp) || {
		rm -f "$issue_dispatch_err"
		printf '[]\n'
		return 1
	}
	if issue_json=$(_pulse_fetch_candidate_issue_snapshot_json \
		"$repo_slug" "$limit" "$issue_dispatch_err" "$snapshot_source_file"); then
		snapshot_available=1
		snapshot_source=$(<"$snapshot_source_file")
		case "$snapshot_source" in
		live | graphql-retry) snapshot_succeeded=1 ;;
		*) snapshot_succeeded=0 ;;
		esac
	else
		issue_json="[]"
	fi

	# GH#30180: auto-dispatch is the worker-authorization boundary, not the
	# later spawn boundary. Reconcile from the complete raw open-issue snapshot
	# so queued and dependency-blocked issues are frozen too.
	if [[ "$snapshot_succeeded" -eq 1 ]] && declare -F reconcile_auto_dispatch_issue_locks >/dev/null 2>&1; then
		reconcile_auto_dispatch_issue_locks "$repo_slug" "$issue_json" || {
			printf '[pulse-wrapper] auto-dispatch lock reconciliation failed for %s; affected dispatches remain fail-closed\n' \
				"$repo_slug" >>"$LOGFILE"
		}
	fi

	# Dependency-blocked children are filtered before ranking, so they cannot
	# reach the dispatch-time readiness guard. Normalize once per bounded TTL
	# when blocked work hides every candidate (GH#38720: all-blocked roadmap).
	if [[ "$snapshot_available" -eq 1 ]] &&
		_pulse_candidate_runnable_beside_blocked "$repo_slug" "$dependency_normalization_mode" "$issue_json"; then
		dependency_normalization_mode="$_PULSE_CANDIDATE_NORMALIZATION_SKIP"
	fi
	if [[ "$snapshot_available" -eq 1 ]]; then
		local normalized_issue_json=""
		if normalized_issue_json=$(_pulse_normalize_candidate_issue_snapshot_json \
			"$repo_slug" "$limit" "$dependency_normalization_mode" "$issue_json" \
			"$issue_dispatch_err" "$snapshot_source_file"); then
			issue_json="$normalized_issue_json"
			snapshot_source=$(<"$snapshot_source_file")
			case "$snapshot_source" in
			live | graphql-retry) snapshot_succeeded=1 ;;
			*) snapshot_succeeded=0 ;;
			esac
		else
			issue_json='[]'
			snapshot_succeeded=0
			snapshot_available=0
		fi
	fi
	rm -f "$issue_dispatch_err" "$snapshot_source_file"

	local candidates_json=""
	candidates_json=$(_filter_dispatchable_issue_candidates_json "$issue_json") || {
		snapshot_succeeded=0
		snapshot_available=0
	}
	if [[ "$snapshot_source" == "cache" && "$candidates_json" == "[]" ]]; then
		# Cached candidates are revalidated later, but a cache cannot prove absence.
		snapshot_available=0
	fi

	_pulse_persist_candidate_snapshot_evidence "$repo_slug" "$issue_json" \
		"$snapshot_succeeded" "$limit" "$raw_snapshot_file" \
		"$snapshot_status_file" "$completeness_file" "$dependency_normalization_mode"

	pulse_repo_dormancy_observe_candidates "$repo_slug" "$issue_json" "$candidates_json" "$snapshot_succeeded" "$limit"

	printf '%s\n' "$candidates_json"
	[[ "$snapshot_available" -eq 1 ]]
	return $?
}

_filter_dispatchable_issue_candidates_json() {
	local issue_json="$1"
	local infrastructure_advisory_jq="" jq_program=""
	infrastructure_advisory_jq=$(infrastructure_advisory_jq_definition) || {
		printf '[]\n'
		return 1
	}
	# shellcheck disable=SC2016  # jq variables are literal program syntax
	jq_program="${infrastructure_advisory_jq}"$'\n''
		[
			.[] |
			(.labels | map(.name? // .)) as $labels |
			(.assignees | map(.login? // .)) as $assignees |
			# GH#23442: REST /repos/{owner}/{repo}/issues can include pull
			# requests. Keep dispatch candidate enumeration issue-only when
			# gh_issue_list falls back to REST or a wrapper returns mixed results.
			select((.pullRequest // .pull_request // null) == null) |
			select((((.url // "") | tostring | contains("/pull/"))) | not) |
			select(($labels | index("status:blocked")) == null) |
			# GH#42183: needs-secret:<NAME> is a runner-capability declaration
			# evaluated at claim time, not a workflow hold label.
			select(([$labels[] | select(startswith("needs-") and (startswith("needs-secret:") | not))] | length) == 0) |
			# The contributor role label identifies the standing dashboard, not
			# authorship. Exclude it even when lifecycle labels have drifted.
			select(any($labels[]; . == ("supervisor", "contributor", "persistent", "quality-review")) | not) |
			select(($labels | index("routine-tracking")) == null) |
			# GH#24152/GH#30928: only CI failure-miner infrastructure advisories are
			# operational alerts. A generic infrastructure label may describe valid
			# implementation work and must remain dispatchable.
			select(($labels | aidevops_infrastructure_advisory) | not) |
			# t2924: filter non-dispatchable management labels at candidate-build
			# time, not dispatch time. Reduces wasted GraphQL+CPU on every pulse cycle
			# re-evaluating issues the dispatcher would always block.
			# The dispatch-time check (dispatch-dedup-helper.sh) remains as
			# defense-in-depth for race conditions where labels are added between
			# candidate build and dispatch.
			select(($labels | index("parent-task")) == null) |
			select(($labels | index("no-auto-dispatch")) == null) |
			select(($labels | index("status:needs-info")) == null) |
			# hold-for-review is a maintainer hold the dispatch policy gate always
			# blocks (HOLD_FOR_REVIEW_BLOCKED). Evaluating it cost a 40-110s
			# ceremony per runner per cycle before that late rejection.
			select(($labels | index("hold-for-review")) == null) |
			(($labels | index($auto_dispatch_label)) != null) as $has_auto_dispatch |
			select((($labels | index("status:in-progress")) == null) or $has_auto_dispatch) |
			select((($labels | index("status:in-review")) == null) or $has_auto_dispatch) |
			select((($labels | index("status:claimed")) == null) or $has_auto_dispatch) |
			select(($labels | index("status:done")) == null) |
			({
				number,
				title,
				url,
				createdAt,
				updatedAt,
				labels: $labels,
				assignees: $assignees
			} +
			# GH#35038: keep a fetched body only for consolidated issues, so
			# the pre-ranking consolidated filter can recognize canonical
			# successor specs without carrying every body through ranking.
			(if (($labels | index("consolidated")) != null) and has("body")
				then {body: (.body // "")} else {} end))
		]
	'
	printf '%s' "$issue_json" | jq -c --arg auto_dispatch_label 'auto-dispatch' \
		"$jq_program" 2>/dev/null || { printf '[]\n'; return 1; }
	return 0
}

#######################################
# List inactive backlog issues that are eligible for dispatch evaluation
# in a single repo.
#
# Candidate rules:
# - open and not blocked
# - exclude any issue carrying a needs-* label (e.g. needs-maintainer-review)
# - exclude status:needs-info while contributor evidence is outstanding
# - include queued/in-progress/in-review states (status labels are not blockers)
# - include assigned issues (assignment state is resolved by dedup/claim checks)
# - exclude supervisor/contributor/persistent/quality-review dashboards
#
# Active PR/worker overlap is handled later by deterministic dedup guards.
# This helper only answers: "should the pulse look at this issue at all?"
#
# Arguments:
#   $1 - repo slug (owner/repo)
#   $2 - max issues to fetch (optional, default 100)
# Returns: pipe-delimited rows number|title|labels|updatedAt
#######################################
list_dispatchable_issue_candidates() {
	local repo_slug="$1"
	local limit="${2:-100}"

	if [[ -z "$repo_slug" ]]; then
		return 0
	fi
	[[ "$limit" =~ ^[0-9]+$ ]] || limit=100

	list_dispatchable_issue_candidates_json "$repo_slug" "$limit" | jq -r '.[] | "\(.number)|\(.title)|\(.labels | join(","))|\(.updatedAt // "")"' 2>/dev/null || true
	return 0
}
