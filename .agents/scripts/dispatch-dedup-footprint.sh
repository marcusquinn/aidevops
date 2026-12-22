#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# dispatch-dedup-footprint.sh — File-footprint overlap throttle for dispatch (t2117/GH#19109)
#
# Prevents parallel dispatch of workers whose target file sets overlap.
# When two issues both modify the same file, whichever PR merges first
# invalidates the other (merge conflict or semantic conflict). The
# update-branch salvage path (t2116) rescues trivial cases, but genuine
# line-conflicting edits still cascade through CONFLICTING-close.
#
# This module is sourced by pulse-dispatch-core.sh. Depends on
# shared-constants.sh being sourced first by the orchestrator.
#
# Functions:
#   - _footprint_extract_paths    — parse file paths from issue body text
#   - _footprint_get_inflight     — collect file footprints for all in-flight issues
#   - _footprint_check_overlap    — check if a candidate's files overlap with in-flight
#
# Integration point: _dispatch_dedup_check_layers() in pulse-dispatch-core.sh
# calls _footprint_check_overlap() after the large-file gate and before the
# 7-layer dedup chain.
#
# Decay: natural — the check queries issues with active status labels
# (status:queued, status:in-progress, status:in-review, status:claimed). Once
# the blocking issue's PR merges and labels clear, the overlap disappears.
#
# Same-cycle reservations (GH#32977): each candidate runs in its own dispatch
# subshell and a launched worker only becomes visible once its status:queued
# edit lands, so two overlapping candidates in one refill batch could both
# pass the live check. The overlap check therefore also consults, and on
# success atomically writes, a per-repo reservation of the candidate's
# declared footprint under a short lock. Reservations are released when the
# launch fails, retired a short grace period after the issue shows durable
# lifecycle labels, and otherwise expire after a bounded TTL.

[[ -n "${_DISPATCH_DEDUP_FOOTPRINT_LOADED:-}" ]] && return 0
_DISPATCH_DEDUP_FOOTPRINT_LOADED=1

# Cache for in-flight footprints — built once per pulse cycle, not per candidate.
# Keyed by repo_slug. Format: associative array of file→issue_number mappings.
# Populated lazily on first call to _footprint_check_overlap for each repo.
_FOOTPRINT_CACHE_REPO=""
_FOOTPRINT_CACHE_DATA=""
_FOOTPRINT_CACHE_EPOCH=0
# GH#41177: "issue|pr1,pr2" rows for cached in-review issues whose reservation
# comes only from linked open PRs, so a candidate that declares it replaces
# every one of those PRs is not deferred behind them.
_FOOTPRINT_CACHE_PR_SCOPES=""
# GH#42895: "issue|pr1,pr2" rows for cached in-review issues whose linked open
# PRs are all parked on release-approval-required + hold-for-review past the
# r924 settle grace window, so newer Cloudron upstream findings are not deadlocked.
_FOOTPRINT_CACHE_RELEASE_HOLD_SCOPES=""
# GH#43147: newline list of cached in-review issues that hold a footprint, so
# the overlap check knows which blockers may await the candidate natively.
_FOOTPRINT_CACHE_REVIEW_ISSUES=""
_FOOTPRINT_REVIEW_LABEL=status:in-review
# GH#43147: per-cycle memo of in-review blockers' open native blockedBy sets,
# read with the same GraphQL query as _blocked_by_check_native_relationships
# (pulse-dep-graph.sh) once per blocker, never per candidate. Rows are
# "owner/repo#N|n1,n2" (open same-repo blockers) or "owner/repo#N|?" (lookup
# unavailable, fail-closed). The TTL matches the dependency-graph cycle cache.
_FOOTPRINT_NATIVE_BLOCKERS_MEMO=""
_FOOTPRINT_NATIVE_BLOCKERS_EPOCH=0
_FOOTPRINT_NATIVE_BLOCKERS_TTL="${AIDEVOPS_FOOTPRINT_NATIVE_BLOCKERS_TTL:-${DEP_GRAPH_CACHE_TTL_SECS:-300}}"
[[ "$_FOOTPRINT_NATIVE_BLOCKERS_TTL" =~ ^[0-9]+$ ]] || _FOOTPRINT_NATIVE_BLOCKERS_TTL=300
_FOOTPRINT_NATIVE_BLOCKERS_RESULT=""
_FOOTPRINT_RELEASE_HOLD_GRACE_SECONDS="${AIDEVOPS_FOOTPRINT_RELEASE_HOLD_GRACE_SECONDS:-3600}"
[[ "$_FOOTPRINT_RELEASE_HOLD_GRACE_SECONDS" =~ ^[0-9]+$ ]] || _FOOTPRINT_RELEASE_HOLD_GRACE_SECONDS=3600

# GH#42971: when every linked open PR of an in-review blocker carries
# hold-for-review and has remained untouched past this grace window (7 days),
# ignore low-conflict documentation basenames (README.md) so unrelated issues
# do not stall behind stale holds; source-file overlap still defers.
_FOOTPRINT_PARKED_HOLD_GRACE_SECONDS="${AIDEVOPS_FOOTPRINT_PARKED_HOLD_GRACE_SECONDS:-604800}"
[[ "$_FOOTPRINT_PARKED_HOLD_GRACE_SECONDS" =~ ^[0-9]+$ ]] || _FOOTPRINT_PARKED_HOLD_GRACE_SECONDS=604800
_FOOTPRINT_PARKED_HOLD_LOW_INFO_BASENAMES="${AIDEVOPS_FOOTPRINT_PARKED_HOLD_LOW_INFO_BASENAMES-README.md}"

# Cross-cycle defer state. The live overlap check remains authoritative; this
# state only suppresses unchanged reconsideration until a bounded wake event.
# Every suppression re-reads the candidate and blocker, so the TTL is only a
# staleness backstop. It must outlast the gap between reconsiderations: the
# first wave reaches a deferred candidate about every 3 h (median), and a
# 30 min TTL had expired before 95% of them (t18668).
_FOOTPRINT_DEFER_STATE_DIR="${AIDEVOPS_FOOTPRINT_DEFER_STATE_DIR:-${HOME}/.aidevops/cache/footprint-defers}"
_FOOTPRINT_DEFER_TTL_SECONDS="${AIDEVOPS_FOOTPRINT_DEFER_TTL_SECONDS:-21600}"
[[ "$_FOOTPRINT_DEFER_TTL_SECONDS" =~ ^[1-9][0-9]*$ ]] || _FOOTPRINT_DEFER_TTL_SECONDS=21600
_FOOTPRINT_DEFER_SCHEMA="aidevops-footprint-defer/v1"

# Same-cycle reservation store (GH#32977). The TTL only needs to cover the
# launch -> status:queued/in-progress window; durable labels replace it.
_FOOTPRINT_RESERVATION_DIR="${AIDEVOPS_FOOTPRINT_RESERVATION_DIR:-${HOME}/.aidevops/cache/footprint-reservations}"
_FOOTPRINT_RESERVATION_TTL_SECONDS="${AIDEVOPS_FOOTPRINT_RESERVATION_TTL_SECONDS:-900}"
[[ "$_FOOTPRINT_RESERVATION_TTL_SECONDS" =~ ^[1-9][0-9]*$ ]] || _FOOTPRINT_RESERVATION_TTL_SECONDS=900
_FOOTPRINT_RESERVATION_SCHEMA="aidevops-footprint-reservation/v1"
_FOOTPRINT_RESERVATION_LOCK_STALE_SECONDS=30
_FOOTPRINT_RESERVATION_LOCK_ATTEMPTS=50
# Must exceed the longest live-read -> lock window (gh fetch + lock wait).
_FOOTPRINT_RESERVATION_SUPERSEDE_GRACE_SECONDS=120

# Release/version files are low-information overlap: sharing only these does
# not block dispatch, but any shared implementation file still does.
# Basenames match case-insensitively. `changelog.txt`/`readme.txt` are the
# WordPress.org plugin conventions (GH#33522). Repos with append-only
# README tables can opt in to more basenames via repos.json
# `footprint_low_info_paths` (array of basenames).
_FOOTPRINT_LOW_INFO_BASENAMES="${AIDEVOPS_FOOTPRINT_LOW_INFO_BASENAMES:-VERSION VERSION.txt version.txt .version CHANGELOG CHANGELOG.md CHANGES.md HISTORY.md changelog.txt readme.txt}"

# Maximum age of the footprint cache in seconds. After this, rebuild.
# 30s: long enough to catch concurrent same-file dispatch races (the
# original use-case), short enough to limit blast radius when issues
# close mid-window. See invalidate_footprint_cache_for_issue() for
# immediate eviction on known-close events (t2927/GH#21103).
_FOOTPRINT_CACHE_TTL=30

# GH#38055: open-PR list for claimed-issue PR evidence, fetched at most once
# per in-flight cache rebuild. One rebuild can evaluate dozens of claimed
# issues; fetching per issue made the footprint stage take minutes. Only
# valid inside _footprint_refresh_inflight_cache, which activates and clears
# it, so standalone evidence checks always read the live PR list.
_FOOTPRINT_OPEN_PRS_MEMO_ACTIVE=0
_FOOTPRINT_OPEN_PRS_REPO=""
_FOOTPRINT_OPEN_PRS_JSON=""
# GH#40873: whether the memoised list is a complete, trusted open-PR set.
_FOOTPRINT_OPEN_PRS_MEMO_COMPLETE=0
# One page of open PRs; a full page may be truncated, so it is never complete.
_FOOTPRINT_OPEN_PRS_LIMIT=100
# GH#42755: operational consolidation children edit issues only; their inlined
# parent Files Scope is evidence, never a footprint claim.
_FOOTPRINT_CONSOLIDATION_LABEL="consolidation-task"

#######################################
# Compute a portable SHA-256 digest for text.
# Args: $1 = text
# Output: lowercase hex digest
# Exit: 0 on success, 1 when no digest implementation is available
#######################################
_footprint_hash_text() {
	local value="$1"
	local digest=""
	if command -v sha256sum >/dev/null 2>&1; then
		digest=$(printf '%s' "$value" | sha256sum | awk '{print $1}') || return 1
	elif command -v shasum >/dev/null 2>&1; then
		digest=$(printf '%s' "$value" | shasum -a 256 | awk '{print $1}') || return 1
	elif command -v openssl >/dev/null 2>&1; then
		digest=$(printf '%s' "$value" | openssl dgst -sha256 | awk '{print $NF}') || return 1
	else
		return 1
	fi
	[[ "$digest" =~ ^[a-fA-F0-9]{64}$ ]] || return 1
	printf '%s\n' "$digest" | tr '[:upper:]' '[:lower:]'
	return 0
}

#######################################
# Prepare the private defer-state directory.
# Exit: 0 when safe, 1 otherwise
#######################################
_footprint_defer_prepare_dir() {
	local state_dir="$_FOOTPRINT_DEFER_STATE_DIR"
	if [[ ! -e "$state_dir" && ! -L "$state_dir" ]]; then
		(umask 077 && mkdir -p "$state_dir") || return 1
	fi
	[[ -d "$state_dir" && ! -L "$state_dir" && -O "$state_dir" ]] || return 1
	chmod 0700 "$state_dir" 2>/dev/null || return 1
	return 0
}

#######################################
# Resolve the state path for a repository candidate without exposing the slug
# in the filename.
# Args: $1 = repo slug, $2 = candidate issue
# Output: absolute state path
#######################################
_footprint_defer_state_path() {
	local repo_slug="$1"
	local issue_number="$2"
	local repo_hash=""
	local normalized_repo=""
	normalized_repo=$(printf '%s' "$repo_slug" | tr '[:upper:]' '[:lower:]')
	repo_hash=$(_footprint_hash_text "$normalized_repo") || return 1
	[[ "$issue_number" =~ ^[0-9]+$ ]] || return 1
	printf '%s/%s-%s.json\n' "$_FOOTPRINT_DEFER_STATE_DIR" "$repo_hash" "$issue_number"
	return 0
}

#######################################
# Atomically write one validated defer-state object.
# Args: $1 = destination path, $2 = JSON object
#######################################
_footprint_defer_write_json() {
	local state_path="$1"
	local state_json="$2"
	local temp_path=""
	command -v jq >/dev/null 2>&1 || return 1
	printf '%s' "$state_json" | jq -e --arg schema "$_FOOTPRINT_DEFER_SCHEMA" '.schema == $schema' >/dev/null 2>&1 || return 1
	_footprint_defer_prepare_dir || return 1
	temp_path=$(mktemp "${_FOOTPRINT_DEFER_STATE_DIR}/.defer.XXXXXX" 2>/dev/null) || return 1
	if ! printf '%s\n' "$state_json" >"$temp_path"; then
		rm -f "$temp_path" 2>/dev/null || true
		return 1
	fi
	chmod 0600 "$temp_path" 2>/dev/null || {
		rm -f "$temp_path" 2>/dev/null || true
		return 1
	}
	if ! mv -f "$temp_path" "$state_path"; then
		rm -f "$temp_path" 2>/dev/null || true
		return 1
	fi
	return 0
}

#######################################
# Read one structurally valid defer record.
# Args: $1 = state path
# Output: compact JSON
#######################################
_footprint_defer_read_json() {
	local state_path="$1"
	[[ -f "$state_path" && ! -L "$state_path" && -O "$state_path" ]] || return 1
	jq -ce --arg schema "$_FOOTPRINT_DEFER_SCHEMA" '
		select(.schema == $schema)
		| select([.candidate_issue, .blocking_issue, .expires_at] | all(type == "number"))
		| select((.candidate_hash | type) == "string")
		| select((.blocker_hash | type) == "string")
	' "$state_path" 2>/dev/null
	return $?
}

#######################################
# Persist a wake/tombstone so diagnostics can explain why suppression ended.
# Args: $1 = state path, $2 = current JSON, $3 = wake reason
#######################################
_footprint_defer_wake() {
	local state_path="$1"
	local state_json="$2"
	local wake_reason="$3"
	local now_epoch=""
	local updated_json=""
	now_epoch=$(date +%s)
	updated_json=$(printf '%s' "$state_json" | jq -c \
		--arg reason "$wake_reason" --argjson now "$now_epoch" \
		'.active = false | .wake_reason = $reason | .wake_at = $now') || return 1
	_footprint_defer_write_json "$state_path" "$updated_json" || return 1
	if [[ -n "${LOGFILE:-}" ]]; then
		local candidate_issue=""
		local repo_slug=""
		local blocking_issue=""
		candidate_issue=$(printf '%s' "$updated_json" | jq -r '.candidate_issue')
		repo_slug=$(printf '%s' "$updated_json" | jq -r '.repo_slug')
		blocking_issue=$(printf '%s' "$updated_json" | jq -r '.blocking_issue')
		printf '[footprint-defer] event=wake issue=#%s repo=%s blocker=#%s wake_reason=%s ts=%s\n' \
			"$candidate_issue" "$repo_slug" "$blocking_issue" "$wake_reason" "$now_epoch" >>"$LOGFILE"
	fi
	return 0
}

#######################################
# Record a newly confirmed live overlap. This runs inside the overlap command
# substitution, so only filesystem/log side effects are used.
# Args: candidate issue, repo slug, candidate files, inflight data,
#       blocking issue, overlapping files
#######################################
_footprint_defer_record_overlap() {
	local issue_number="$1"
	local repo_slug="$2"
	local candidate_files="$3"
	local inflight_data="$4"
	local blocking_issue="$5"
	local overlapping_files="$6"
	local blocker_files=""
	local candidate_hash="" blocker_hash="" state_path="" existing_json=""
	local now_epoch="" expires_at=""
	local state_json=""
	command -v jq >/dev/null 2>&1 || return 0
	blocker_files=$(printf '%s\n' "$inflight_data" | awk -F '|' -v issue="$blocking_issue" '$2 == issue {print $1}' | sort -u)
	[[ -n "$blocker_files" ]] || return 0
	candidate_hash=$(_footprint_hash_text "$candidate_files") || return 0
	blocker_hash=$(_footprint_hash_text "$blocker_files") || return 0
	state_path=$(_footprint_defer_state_path "$repo_slug" "$issue_number") || return 0
	if existing_json=$(_footprint_defer_read_json "$state_path"); then
		if printf '%s' "$existing_json" | jq -e \
			--arg candidate "$candidate_hash" --arg blocker "$blocker_hash" --argjson blocking "$blocking_issue" \
			'.active == true and .candidate_hash == $candidate and .blocker_hash == $blocker and .blocking_issue == $blocking' >/dev/null 2>&1; then
			return 0
		fi
	fi
	now_epoch=$(date +%s)
	expires_at=$((now_epoch + _FOOTPRINT_DEFER_TTL_SECONDS))
	state_json=$(jq -cn \
		--arg schema "$_FOOTPRINT_DEFER_SCHEMA" \
		--arg repo "$repo_slug" \
		--arg candidate_hash "$candidate_hash" \
		--arg blocker_hash "$blocker_hash" \
		--arg overlapping_files "$overlapping_files" \
		--argjson candidate_issue "$issue_number" \
		--argjson blocking_issue "$blocking_issue" \
		--argjson created_at "$now_epoch" \
		--argjson expires_at "$expires_at" \
		'{schema:$schema,repo_slug:$repo,candidate_issue:$candidate_issue,blocking_issue:$blocking_issue,candidate_hash:$candidate_hash,blocker_hash:$blocker_hash,overlapping_files:$overlapping_files,created_at:$created_at,expires_at:$expires_at,suppressed_count:0,active:true,wake_reason:"none",wake_at:0}') || return 0
	_footprint_defer_write_json "$state_path" "$state_json" || return 0
	if [[ -n "${LOGFILE:-}" ]]; then
		printf '[footprint-defer] event=deferred issue=#%s repo=%s blocker=#%s expires_at=%s suppressed=0 wake_reason=none\n' \
			"$issue_number" "$repo_slug" "$blocking_issue" "$expires_at" >>"$LOGFILE"
	fi
	return 0
}

#######################################
# Print the candidate body used for the defer footprint comparison. Pulse
# candidate snapshots carry no body (number,title,url,assignees,labels,
# createdAt,updatedAt), so read the issue when the candidate JSON has none;
# treating the missing body as a changed footprint woke every defer (t18668).
# Args: $1 = candidate issue, $2 = repo slug, $3 = candidate JSON
# Output: body text (possibly empty)
# Exit: 0 resolved, 1 unreadable
#######################################
_footprint_defer_candidate_body() {
	local issue_number="$1"
	local repo_slug="$2"
	local candidate_json="$3"
	local issue_json=""
	if printf '%s' "$candidate_json" | jq -e '(.body | type) == "string"' >/dev/null 2>&1; then
		printf '%s' "$candidate_json" | jq -r '.body'
		return 0
	fi
	if declare -F gh_issue_view >/dev/null 2>&1; then
		issue_json=$(gh_issue_view "$issue_number" --repo "$repo_slug" --json body 2>/dev/null) || return 1
	else
		issue_json=$(gh issue view "$issue_number" --repo "$repo_slug" --json body 2>/dev/null) || return 1
	fi
	printf '%s' "$issue_json" | jq -er '(.body // "") | strings' 2>/dev/null || return 1
	return 0
}

#######################################
# Resolve the footprint paths one active issue reserves. Single per-issue rule
# shared by _footprint_refresh_inflight_cache and the durable defer wake rule
# (GH#40634): parent-task (and GH#42755 consolidation-task, which inlines its
# parent's Files Scope but edits issues only) reserves nothing; a claimed issue needs
# implementation evidence (GH#36817); an in-review, non-claimed issue with a
# linked open PR reserves that PR's files (GH#40406), and one that no open PR
# references at all, per a complete PR list, reserves nothing (GH#40873).
# Call in the current shell (never command substitution) so the GH#38055
# open-PR memo survives. Sets _FOOTPRINT_LIVE_PATHS_RELEASE to "review" when
# the GH#40873 rule released the reservation, "parked_hold_doc" when GH#42971
# stripped all remaining doc-only paths on a parked hold-for-review blocker,
# otherwise "". Sets _FOOTPRINT_LIVE_PATHS_SCOPE_PRS to the comma-joined linked
# PR numbers when the reservation is exactly those PRs' changed files (GH#41177),
# otherwise "".
# Args: $1 repo, $2 number, $3 is_parent, $4 is_claimed, $5 is_in_review,
#       $6 body (base64), $7 result var name (paths, empty when none)
#######################################
_FOOTPRINT_LIVE_PATHS_RELEASE=""
_FOOTPRINT_LIVE_PATHS_SCOPE_PRS=""
_FOOTPRINT_LIVE_PATHS_RELEASE_HOLD_PRS=""
_footprint_issue_live_paths() {
	local repo_slug="$1" num="$2" is_parent_task="$3" is_claimed="$4"
	local is_in_review="$5" body_b64="$6" result_var="$7"
	# Locals use an _flp_ prefix so they never shadow the caller's result_var.
	local _flp_body="" _flp_paths="" _flp_scoped="" _flp_prs="" _flp_parked_prs="" _flp_filtered=""
	printf -v "$result_var" '%s' ""
	_FOOTPRINT_LIVE_PATHS_RELEASE=""
	_FOOTPRINT_LIVE_PATHS_SCOPE_PRS=""
	_FOOTPRINT_LIVE_PATHS_RELEASE_HOLD_PRS=""
	[[ "$is_parent_task" == "true" ]] && return 0
	if [[ "$is_claimed" == "true" ]] &&
		! _footprint_claimed_coordinator_has_evidence "$repo_slug" "$num"; then
		_footprint_coordinator_log "event=footprint_stale_coordinator issue=#${num} repo=${repo_slug}"
		return 0
	fi
	[[ -n "$body_b64" ]] || return 0
	_flp_body=$(printf '%s' "$body_b64" | base64 -d 2>/dev/null) || _flp_body=""
	[[ -n "$_flp_body" ]] || return 0
	_flp_paths=$(_footprint_extract_paths "$_flp_body")
	# An in-review issue with a linked open PR reserves the files that PR
	# changes; one that no open PR references (a closed-unmerged PR, or a
	# merged For #N handoff left open) holds nothing; any uncertainty keeps
	# the declared brief paths.
	if [[ "$is_in_review" == true && "$is_claimed" != true ]]; then
		_footprint_load_open_prs "$repo_slug"
		if [[ -n "$_flp_paths" ]] && _footprint_open_prs_prove_unreferenced "$num"; then
			_FOOTPRINT_LIVE_PATHS_RELEASE="review"
			_footprint_coordinator_log "event=footprint_stale_in_review issue=#${num} repo=${repo_slug}"
			return 0
		fi
		_flp_scoped=$(_footprint_pr_scoped_paths "$num")
		if [[ -n "$_flp_scoped" ]]; then
			_flp_prs=$(printf '%s\n' "$_flp_scoped" | sed -n '1p')
			_flp_paths=$(printf '%s\n' "$_flp_scoped" | sed '1d')
			if [[ -n "$_flp_paths" ]]; then
				_FOOTPRINT_LIVE_PATHS_SCOPE_PRS="$_flp_prs"
				if _flp_parked_prs=$(_footprint_pr_all_parked_release_hold "$num"); then
					_FOOTPRINT_LIVE_PATHS_RELEASE_HOLD_PRS="$_flp_parked_prs"
				fi
				if _flp_filtered=$(_footprint_apply_parked_hold_doc_exemption "$repo_slug" "$num" "$_flp_paths"); then
					_flp_paths="$_flp_filtered"
				fi
				if [[ -z "$_flp_paths" ]]; then
					_FOOTPRINT_LIVE_PATHS_RELEASE="parked_hold_doc"
					_FOOTPRINT_LIVE_PATHS_SCOPE_PRS=""
					_FOOTPRINT_LIVE_PATHS_RELEASE_HOLD_PRS=""
					return 0
				fi
				_footprint_coordinator_log "event=footprint_pr_scoped issue=#${num} repo=${repo_slug} pr=#${_flp_prs//,/,#} files=$(printf '%s\n' "$_flp_paths" | grep -c .)"
			else
				_flp_paths=$(_footprint_extract_paths "$_flp_body")
			fi
		fi
	fi
	printf -v "$result_var" '%s' "$_flp_paths"
	return 0
}

#######################################
# GH#41177: print the PR numbers a candidate body declares it replaces, one
# per line. Only explicit numeric declarations count: `--replace-pr 123`
# (the full-loop flag the replacement worker uses) or "replaces PR #123"
# with up to three words between ("replaces the held worker PR #123").
# Placeholders such as `--replace-pr N` and bare issue references
# (`Resolves #N`) never match.
# Args: $1 = candidate body
#######################################
_footprint_candidate_replaced_prs() {
	local body="$1"
	[[ -n "$body" ]] || return 0
	printf '%s\n' "$body" |
		grep -oiE -- '--replace-pr[[:space:]=]+#?[0-9]+|replac(e|es|ing)[[:space:]]+([a-z-]+[[:space:]]+){0,3}(pr|pull request)[[:space:]]*#?[0-9]+' 2>/dev/null |
		grep -oE '[0-9]+$' | sort -u || true
	return 0
}

#######################################
# GH#41177: succeed only when every PR in a blocker's comma-joined scope is
# declared replaced by the candidate. A blocker with several linked PRs keeps
# its reservation until the candidate names all of them.
# Args: $1 = comma-joined scope PRs, $2 = replaced PR numbers (newline list)
# Exit: 0 all replaced, 1 otherwise (including empty input)
#######################################
_footprint_prs_all_replaced() {
	local scope_prs="$1" replaced="$2" pr=""
	[[ -n "$scope_prs" && -n "$replaced" ]] || return 1
	while IFS= read -r pr; do
		[[ "$pr" =~ ^[0-9]+$ ]] || return 1
		[[ $'\n'"${replaced}"$'\n' == *$'\n'"${pr}"$'\n'* ]] || return 1
	done <<<"$(printf '%s\n' "$scope_prs" | tr ',' '\n')"
	return 0
}

#######################################
# GH#41177: print the cached blocker issues whose PR-scoped reservation the
# candidate replaces outright, one per line. Reads _FOOTPRINT_CACHE_PR_SCOPES.
# Args: $1 = candidate body
#######################################
_footprint_replacement_exempt_blockers() {
	local body="$1" replaced="" row="" blocker="" scope_prs=""
	[[ -n "$_FOOTPRINT_CACHE_PR_SCOPES" ]] || return 0
	replaced=$(_footprint_candidate_replaced_prs "$body")
	[[ -n "$replaced" ]] || return 0
	while IFS= read -r row; do
		[[ "$row" == *'|'* ]] || continue
		blocker="${row%%|*}"
		scope_prs="${row#*|}"
		_footprint_prs_all_replaced "$scope_prs" "$replaced" && printf '%s|%s\n' "$blocker" "$scope_prs"
	done <<<"$(printf '%b' "$_FOOTPRINT_CACHE_PR_SCOPES")"
	return 0
}

#######################################
# GH#42895 / GH#43532: return 0 when a candidate body carries an own-line
# Cloudron package-monitor finding marker (upstream, secondary-upstream, or
# compatibility), so newer Cloudron maintenance findings are not deadlocked
# behind a parked release-approval-required PR.
# Args: $1 = candidate body
#######################################
_footprint_candidate_is_cloudron_upstream_finding() {
	local body="$1"
	[[ -n "$body" ]] || return 1
	printf '%s\n' "$body" | tr -d '\r' |
		grep -Eq '^<!-- aidevops:cloudron-package-monitor (upstream-(v[0-9]+\.[0-9]+\.[0-9]+|commit-[a-f0-9]{40})|secondary-upstream-[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*-[0-9]+\.[0-9]+\.[0-9]+|compatibility-[0-9]+) -->$'
	return $?
}

#######################################
# GH#42895 / GH#43532: print cached in-review blockers whose linked open PRs
# are all parked on release-approval-required + hold-for-review past the settle
# grace window, when the candidate is a Cloudron package-monitor finding.
# Args: $1 = candidate body
#######################################
_footprint_release_hold_exempt_blockers() {
	local body="$1"
	[[ -n "$_FOOTPRINT_CACHE_RELEASE_HOLD_SCOPES" ]] || return 0
	_footprint_candidate_is_cloudron_upstream_finding "$body" || return 0
	printf '%b' "$_FOOTPRINT_CACHE_RELEASE_HOLD_SCOPES"
	return 0
}

#######################################
# GH#43147: load an issue's open same-repo native blockedBy numbers into
# _FOOTPRINT_NATIVE_BLOCKERS_RESULT (comma-joined, possibly empty). Uses the
# GraphQL read that is_blocked_by_unresolved already makes through
# _blocked_by_check_native_relationships, memoised per issue for one cycle.
# Call in the current shell (never via command substitution) so the memo
# persists across candidates.
# Args: $1 = repo slug, $2 = issue number
# Exit: 0 known (including empty), 1 lookup unavailable
#######################################
_footprint_native_open_blockers() {
	local repo_slug="$1" issue="$2"
	local key="" row="" memo_now="" response="" nums=""
	_FOOTPRINT_NATIVE_BLOCKERS_RESULT=""
	[[ "$repo_slug" == */* && "$issue" =~ ^[0-9]+$ ]] || return 1
	key="${repo_slug}#${issue}"
	memo_now=$(date +%s)
	if [[ $((memo_now - _FOOTPRINT_NATIVE_BLOCKERS_EPOCH)) -ge $_FOOTPRINT_NATIVE_BLOCKERS_TTL ]]; then
		_FOOTPRINT_NATIVE_BLOCKERS_MEMO=""
		_FOOTPRINT_NATIVE_BLOCKERS_EPOCH="$memo_now"
	fi
	while IFS= read -r row; do
		[[ "${row%%|*}" == "$key" ]] || continue
		_FOOTPRINT_NATIVE_BLOCKERS_RESULT="${row#*|}"
		[[ "$_FOOTPRINT_NATIVE_BLOCKERS_RESULT" == "?" ]] && {
			_FOOTPRINT_NATIVE_BLOCKERS_RESULT=""
			return 1
		}
		return 0
	done <<<"$_FOOTPRINT_NATIVE_BLOCKERS_MEMO"
	# shellcheck disable=SC2016 # GraphQL variables are expanded by GitHub, not shell.
	if response=$(AIDEVOPS_GH_GRAPHQL_COST_FROM_RESPONSE=1 \
		AIDEVOPS_GH_ROUTE_DECISION="pulse-blocked-by-exact-cost" \
		gh api graphql -f query='
query($owner:String!,$name:String!,$number:Int!) {
  repository(owner:$owner, name:$name) {
    issue(number:$number) {
      blockedBy(first: 50) {
        nodes { number state repository { nameWithOwner } }
      }
    }
  }
  rateLimit { cost }
}' -F owner="${repo_slug%%/*}" -F name="${repo_slug#*/}" -F number="$issue" 2>/dev/null) &&
		nums=$(printf '%s' "$response" | jq -er --arg repo "$repo_slug" '
			.data.repository.issue.blockedBy.nodes
			| if type == "array" then . else error("missing") end
			| [.[]? | select(((.state // "") | ascii_upcase) == "OPEN")
				| select(((.repository.nameWithOwner // $repo) | ascii_downcase) == ($repo | ascii_downcase))
				| (.number | tostring)] | join(",")' 2>/dev/null); then
		_FOOTPRINT_NATIVE_BLOCKERS_MEMO="${_FOOTPRINT_NATIVE_BLOCKERS_MEMO}${key}|${nums}"$'\n'
		_FOOTPRINT_NATIVE_BLOCKERS_RESULT="$nums"
		return 0
	fi
	_FOOTPRINT_NATIVE_BLOCKERS_MEMO="${_FOOTPRINT_NATIVE_BLOCKERS_MEMO}${key}|?"$'\n'
	_footprint_coordinator_log "event=footprint_native_blockers_unavailable issue=#${issue} repo=${repo_slug}"
	return 1
}

#######################################
# GH#43147: succeed when an in-review footprint blocker is itself natively
# blocked by the candidate. The blocker's PR cannot land before the candidate
# merges, so its reservation must not serialise the candidate (deadlock).
# An unavailable lookup keeps the reservation (fail-closed).
# Args: $1 = repo slug, $2 = blocker issue, $3 = candidate issue
# Exit: 0 blocker awaits candidate, 1 otherwise
#######################################
_footprint_blocker_awaits_candidate() {
	local repo_slug="$1" blocker="$2" candidate="$3"
	[[ "$blocker" =~ ^[0-9]+$ && "$candidate" =~ ^[0-9]+$ && "$blocker" != "$candidate" ]] || return 1
	_footprint_native_open_blockers "$repo_slug" "$blocker" || return 1
	[[ ",${_FOOTPRINT_NATIVE_BLOCKERS_RESULT}," == *",${candidate},"* ]] || return 1
	return 0
}

#######################################
# GH#43147: drop in-review blockers natively blocked by the candidate from the
# live in-flight rows. Such a blocker cannot land first, so its reservation
# must not defer the candidate. Runs before the reservation lock (it may read
# GitHub once per blocker per cycle); each pass drops at most one blocker and
# stops at the first overlap that does not await the candidate.
# Args: $1 = candidate issue, $2 = repo slug, $3 = candidate files,
#       $4 = repo low-info basenames, $5 = "path|issue" rows,
#       $6 = result variable name for the filtered rows
#######################################
_footprint_drop_awaiting_blockers() {
	local _fdab_issue="$1" _fdab_repo="$2" _fdab_files="$3" _fdab_low_info="$4"
	local _fdab_rows="$5" _fdab_result_var="$6"
	local _fdab_overlap="" _fdab_blocker="" _fdab_root="" _fdab_passes=0
	if [[ -n "$_FOOTPRINT_CACHE_REVIEW_ISSUES" ]]; then
		_fdab_root=$(_footprint_repo_root "$_fdab_repo")
		while [[ "$_fdab_passes" -lt 50 ]] &&
			_fdab_overlap=$(_footprint_find_overlap "$_fdab_files" "$_fdab_rows" "$_fdab_low_info" "$_fdab_issue" "$_fdab_root"); do
			_fdab_passes=$((_fdab_passes + 1))
			_fdab_blocker="${_fdab_overlap%%$'\t'*}"
			_footprint_cached_issue_in_review "$_fdab_blocker" || break
			_footprint_blocker_awaits_candidate "$_fdab_repo" "$_fdab_blocker" "$_fdab_issue" || break
			_fdab_rows=$(printf '%s\n' "$_fdab_rows" | grep -v "|${_fdab_blocker}$" | grep -v '^$' || true)
			_footprint_coordinator_log "event=footprint_awaits_candidate_exempt issue=#${_fdab_issue} blocker=#${_fdab_blocker} repo=${_fdab_repo}"
		done
	fi
	printf -v "$_fdab_result_var" '%s' "$_fdab_rows"
	return 0
}

#######################################
# GH#43147: succeed when a cached issue is an in-review footprint holder.
# Args: $1 = issue number
#######################################
_footprint_cached_issue_in_review() {
	local issue="$1"
	[[ -n "$issue" && -n "$_FOOTPRINT_CACHE_REVIEW_ISSUES" ]] || return 1
	[[ $'\n'"$(printf '%b' "$_FOOTPRINT_CACHE_REVIEW_ISSUES")"$'\n' == *$'\n'"${issue}"$'\n'* ]] || return 1
	return 0
}

#######################################
# Print the wake reason for a refreshed blocker, or nothing while it still
# holds the recorded footprint. Uses the same per-issue rule as
# _footprint_refresh_inflight_cache (_footprint_issue_live_paths): a blocker
# that no longer reserves a footprint (parent-task, or claimed without
# implementation evidence) wakes with blocker_coordinator_released; an
# in-review blocker that no open PR references wakes with
# blocker_review_released (GH#40873); an in-review blocker whose linked PRs
# the candidate declares it replaces wakes with blocker_replaced_by_candidate
# (GH#41177); an in-review blocker natively blocked by the candidate wakes
# with blocker_awaits_candidate (GH#43147); a changed footprint hash wakes
# with blocker_footprint_changed;
# an unchanged one stays suppressed (GH#40634).
# Args: $1 = blocker issue JSON, $2 = defer state JSON,
#       $3 = candidate body (optional)
#######################################
_footprint_defer_blocker_wake_reason() {
	local blocker_json="$1"
	local state_json="$2"
	local candidate_body="${3:-}"
	local blocker_paths="" blocker_hash="" flags="" repo_slug="" num=""
	local is_parent="" is_claimed="" is_in_review="" body_b64=""
	if ! printf '%s' "$blocker_json" | jq -e '
		[(.labels // [])[]? | if type == "object" then .name else . end] as $names
		| (((.state // "") | ascii_upcase) == "OPEN")
		and ($names | any(. == "status:queued" or . == "status:in-progress" or . == "status:in-review" or . == "status:claimed"))' >/dev/null 2>&1; then
		printf 'blocker_lifecycle_changed\n'
		return 0
	fi
	local status_prefix="status:"
	local review_label="${status_prefix}in-review"
	flags=$(printf '%s' "$blocker_json" | jq -r --arg review_label "$review_label" \
		--arg cons "$_FOOTPRINT_CONSOLIDATION_LABEL" '
		[(.labels // [])[]? | if type == "object" then .name else . end] as $names
		| [((($names | index("parent-task")) != null or ($names | index($cons)) != null) | tostring),
			((($names | index("status:claimed")) != null) | tostring),
			((($names | index($review_label)) != null) | tostring),
			((.body // "") | tostring | @base64)] | @tsv' 2>/dev/null) || flags=""
	IFS=$'\t' read -r is_parent is_claimed is_in_review body_b64 <<<"$flags"
	repo_slug=$(printf '%s' "$state_json" | jq -r '.repo_slug // ""')
	num=$(printf '%s' "$state_json" | jq -r '.blocking_issue // ""')
	_footprint_issue_live_paths "$repo_slug" "$num" "$is_parent" "$is_claimed" "$is_in_review" "$body_b64" blocker_paths
	if [[ -z "$blocker_paths" ]]; then
		if [[ "$_FOOTPRINT_LIVE_PATHS_RELEASE" == "review" ]]; then
			printf 'blocker_review_released\n'
		elif [[ "$_FOOTPRINT_LIVE_PATHS_RELEASE" == "parked_hold_doc" ]]; then
			printf 'blocker_parked_hold_doc_exempt\n'
		else
			printf 'blocker_coordinator_released\n'
		fi
		return 0
	fi
	if [[ -n "$_FOOTPRINT_LIVE_PATHS_SCOPE_PRS" && -n "$candidate_body" ]] &&
		_footprint_prs_all_replaced "$_FOOTPRINT_LIVE_PATHS_SCOPE_PRS" "$(_footprint_candidate_replaced_prs "$candidate_body")"; then
		printf 'blocker_replaced_by_candidate\n'
		return 0
	fi
	if [[ -n "$_FOOTPRINT_LIVE_PATHS_RELEASE_HOLD_PRS" && -n "$candidate_body" ]] &&
		_footprint_candidate_is_cloudron_upstream_finding "$candidate_body"; then
		printf 'blocker_release_hold_parked\n'
		return 0
	fi
	# GH#43147: an in-review blocker natively blocked by this candidate cannot
	# land first; keeping the defer would deadlock both issues.
	if [[ "$is_in_review" == true ]] &&
		_footprint_blocker_awaits_candidate "$repo_slug" "$num" "$(printf '%s' "$state_json" | jq -r '.candidate_issue // ""')"; then
		printf 'blocker_awaits_candidate\n'
		return 0
	fi
	blocker_hash=$(_footprint_hash_text "$(printf '%s\n' "$blocker_paths" | sort -u)") || blocker_hash=""
	if [[ -z "$blocker_hash" ]] || ! printf '%s' "$state_json" | jq -e --arg hash "$blocker_hash" '.blocker_hash == $hash' >/dev/null 2>&1; then
		printf 'blocker_footprint_changed\n'
	fi
	return 0
}

#######################################
# Return success when an unchanged durable overlap should suppress this cycle.
# Missing/corrupt/stale state, or an unreadable candidate, falls through to
# the authoritative live check.
# Args: $1 = candidate issue, $2 = repo slug, $3 = candidate JSON
# Exit: 0 suppress, 1 reconsider normally
#######################################
_footprint_defer_should_suppress() {
	local issue_number="$1"
	local repo_slug="$2"
	local candidate_json="$3"
	local state_path=""
	local state_json=""
	local candidate_body="" candidate_files="" candidate_hash=""
	local now_epoch="" expires_at=""
	local blocking_issue="" blocker_json="" wake_reason=""
	local updated_json="" suppressed_count=""
	state_path=$(_footprint_defer_state_path "$repo_slug" "$issue_number") || return 1
	if ! state_json=$(_footprint_defer_read_json "$state_path"); then
		[[ -e "$state_path" || -L "$state_path" ]] && rm -f "$state_path" 2>/dev/null || true
		return 1
	fi
	printf '%s' "$state_json" | jq -e '.active == true' >/dev/null 2>&1 || return 1
	if printf '%s' "$candidate_json" | jq -e '[(.labels // [])[]? | if type == "object" then .name else . end] | index("force-dispatch") != null' >/dev/null 2>&1; then
		_footprint_defer_wake "$state_path" "$state_json" "operator_reconsideration" || true
		return 1
	fi
	# GH#42755: the live gate exempts consolidation-task candidates, so a record
	# written before that exemption must not keep suppressing them until expiry.
	if printf '%s' "$candidate_json" | jq -e --arg cons "$_FOOTPRINT_CONSOLIDATION_LABEL" \
		'[(.labels // [])[]? | if type == "object" then .name else . end] | index($cons) != null' >/dev/null 2>&1; then
		_footprint_defer_wake "$state_path" "$state_json" "candidate_consolidation_task" || true
		return 1
	fi
	# Local expiry first, so an expired record costs no GitHub read.
	now_epoch=$(date +%s)
	expires_at=$(printf '%s' "$state_json" | jq -r '.expires_at')
	if [[ ! "$expires_at" =~ ^[0-9]+$ || "$now_epoch" -ge "$expires_at" ]]; then
		_footprint_defer_wake "$state_path" "$state_json" "cooldown_expired" || true
		return 1
	fi
	candidate_body=$(_footprint_defer_candidate_body "$issue_number" "$repo_slug" "$candidate_json") || return 1
	candidate_files=$(_footprint_extract_paths "$candidate_body")
	[[ -n "$candidate_files" ]] || {
		_footprint_defer_wake "$state_path" "$state_json" "candidate_footprint_changed" || true
		return 1
	}
	candidate_hash=$(_footprint_hash_text "$candidate_files") || return 1
	if ! printf '%s' "$state_json" | jq -e --arg hash "$candidate_hash" '.candidate_hash == $hash' >/dev/null 2>&1; then
		_footprint_defer_wake "$state_path" "$state_json" "candidate_footprint_changed" || true
		return 1
	fi
	blocking_issue=$(printf '%s' "$state_json" | jq -r '.blocking_issue')
	if declare -F gh_issue_view >/dev/null 2>&1; then
		blocker_json=$(gh_issue_view "$blocking_issue" --repo "$repo_slug" --json number,state,labels,body 2>/dev/null) || blocker_json=""
	else
		blocker_json=$(gh issue view "$blocking_issue" --repo "$repo_slug" --json number,state,labels,body 2>/dev/null) || blocker_json=""
	fi
	if [[ -n "$blocker_json" ]]; then
		# GH#43147: warm the per-cycle native blockedBy memo in this shell so
		# every candidate deferred behind the same in-review blocker shares one
		# read; the wake-reason command substitution below cannot persist it.
		if printf '%s' "$blocker_json" | jq -e --arg review_label "$_FOOTPRINT_REVIEW_LABEL" \
			'[(.labels // [])[]? | if type == "object" then .name else . end] | index($review_label) != null' >/dev/null 2>&1; then
			_footprint_native_open_blockers "$repo_slug" "$blocking_issue" || true
		fi
		wake_reason=$(_footprint_defer_blocker_wake_reason "$blocker_json" "$state_json" "$candidate_body")
		if [[ -n "$wake_reason" ]]; then
			_footprint_defer_wake "$state_path" "$state_json" "$wake_reason" || true
			return 1
		fi
	fi
	suppressed_count=$(printf '%s' "$state_json" | jq -r '.suppressed_count // 0')
	[[ "$suppressed_count" =~ ^[0-9]+$ ]] || suppressed_count=0
	suppressed_count=$((suppressed_count + 1))
	updated_json=$(printf '%s' "$state_json" | jq -c --argjson count "$suppressed_count" --argjson checked "$now_epoch" \
		'.suppressed_count = $count | .last_checked_at = $checked') || updated_json=""
	[[ -n "$updated_json" ]] && _footprint_defer_write_json "$state_path" "$updated_json" || true
	if [[ -n "${LOGFILE:-}" ]]; then
		printf '[footprint-defer] event=suppressed issue=#%s repo=%s blocker=#%s suppressed=%s expires_at=%s\n' \
			"$issue_number" "$repo_slug" "$blocking_issue" "$suppressed_count" "$expires_at" >>"$LOGFILE"
	fi
	return 0
}

#######################################
# Return the current/tombstoned defer record for diagnostics.
# Args: $1 = issue number, $2 = repo slug
# Output: compact JSON (or an inactive empty object)
#######################################
_footprint_defer_empty_status_json() {
	local wake_reason="$1"
	jq -cn --arg reason "$wake_reason" '{active:false,wake_reason:$reason}' 2>/dev/null || printf '{}\n'
	return 0
}

_footprint_defer_status_json() {
	local issue_number="$1"
	local repo_slug="$2"
	local state_path=""
	local state_json=""
	local now_epoch=""
	state_path=$(_footprint_defer_state_path "$repo_slug" "$issue_number") || {
		_footprint_defer_empty_status_json "unavailable"
		return 0
	}
	if ! state_json=$(_footprint_defer_read_json "$state_path"); then
		_footprint_defer_empty_status_json "none"
		return 0
	fi
	now_epoch=$(date +%s)
	printf '%s' "$state_json" | jq -c --argjson now "$now_epoch" '
		. + {
			age_seconds: ([$now - (.created_at // $now), 0] | max),
			cooldown_remaining_seconds: ([.expires_at - $now, 0] | max)
		}' 2>/dev/null || _footprint_defer_empty_status_json "parse_error"
	return 0
}

#######################################
# Same-cycle reservation store (GH#32977).
#######################################
_footprint_reservation_log() {
	local message="$1"
	[[ -n "${LOGFILE:-}" ]] || return 0
	printf '[footprint-reservation] %s ts=%s\n' "$message" "$(date +%s)" >>"$LOGFILE" 2>/dev/null || true
	return 0
}

#######################################
# Millisecond wall clock for lock telemetry (GH#33998). Uses Bash 5
# EPOCHREALTIME without forking; older shells fall back to whole seconds.
# Output: milliseconds since the epoch
#######################################
_footprint_now_ms() {
	local realtime="${EPOCHREALTIME:-}"
	local seconds="" fraction=""
	if [[ "$realtime" =~ ^([0-9]+)[.,]([0-9]{3}) ]]; then
		seconds="${BASH_REMATCH[1]}"
		fraction="${BASH_REMATCH[2]}"
		printf '%s\n' "$((seconds * 1000 + 10#$fraction))"
		return 0
	fi
	printf '%s\n' "$(($(date +%s) * 1000))"
	return 0
}

_footprint_reservation_prepare_dir() {
	local state_dir="$_FOOTPRINT_RESERVATION_DIR"
	if [[ ! -e "$state_dir" && ! -L "$state_dir" ]]; then
		(umask 077 && mkdir -p "$state_dir") || return 1
	fi
	[[ -d "$state_dir" && ! -L "$state_dir" && -O "$state_dir" ]] || return 1
	chmod 0700 "$state_dir" 2>/dev/null || return 1
	return 0
}

# Hash the repo slug so reservation filenames never expose private repo names.
_footprint_reservation_repo_key() {
	local repo_slug="$1"
	local normalized_repo=""
	[[ -n "$repo_slug" ]] || return 1
	normalized_repo=$(printf '%s' "$repo_slug" | tr '[:upper:]' '[:lower:]')
	_footprint_hash_text "$normalized_repo"
	return $?
}

#######################################
# Acquire the per-repo reservation lock (mkdir is atomic on local filesystems).
# A lock whose stamp is older than the stale bound, or that never received a
# stamp, is broken so a crashed dispatch subshell cannot wedge dispatch.
# Args: $1 = repo key
# Output: lock directory path
# Exit: 0 acquired, 1 busy
#######################################
_footprint_reservation_lock() {
	local repo_key="$1"
	local lock_dir="${_FOOTPRINT_RESERVATION_DIR}/${repo_key}.lock"
	local attempt=0 stamp="" now_epoch=""
	while [[ "$attempt" -lt "$_FOOTPRINT_RESERVATION_LOCK_ATTEMPTS" ]]; do
		if mkdir "$lock_dir" 2>/dev/null; then
			date +%s >"${lock_dir}/stamp" 2>/dev/null || true
			printf '%s\n' "$lock_dir"
			return 0
		fi
		attempt=$((attempt + 1))
		stamp=$(cat "${lock_dir}/stamp" 2>/dev/null) || stamp=""
		now_epoch=$(date +%s)
		if [[ "$stamp" =~ ^[0-9]+$ ]]; then
			if [[ $((now_epoch - stamp)) -gt "$_FOOTPRINT_RESERVATION_LOCK_STALE_SECONDS" ]]; then
				rm -rf "$lock_dir" 2>/dev/null || true
				continue
			fi
		elif [[ "$attempt" -ge $((_FOOTPRINT_RESERVATION_LOCK_ATTEMPTS / 2)) ]]; then
			rm -rf "$lock_dir" 2>/dev/null || true
			continue
		fi
		sleep 0.1
	done
	return 1
}

#######################################
# Print active reservations for a repo as "path|issue" lines. Expired or
# malformed records are pruned; records for issues that already carry durable
# lifecycle labels (supplied as superseded issues) are replaced by that live
# evidence and removed. Call with the repo lock held.
# Args: $1 = repo key, $2 = issue to exclude, $3 = newline-separated live issues
#######################################
_footprint_reservation_entries() {
	local repo_key="$1"
	local exclude_issue="$2"
	local superseded_issues="$3"
	local record_path="" record_out="" record_json="" record_issue="" record_paths="" now_epoch=""
	now_epoch=$(date +%s)
	for record_path in "${_FOOTPRINT_RESERVATION_DIR}/${repo_key}-"*.json; do
		[[ -f "$record_path" && ! -L "$record_path" && -O "$record_path" ]] || continue
		# GH#33998: one jq per record under the lock. Line 1 is the issue; the
		# remaining lines are the record's "path|issue" footprint entries.
		if ! record_out=$(jq -re --arg schema "$_FOOTPRINT_RESERVATION_SCHEMA" --argjson now "$now_epoch" '
			select(.schema == $schema and (.issue | type) == "number"
				and (.expires_at | type) == "number" and (.paths | type) == "array")
			| select(.expires_at > $now)
			| (.issue | tostring) as $issue
			| $issue, (.paths[] | select(type == "string" and length > 0) | . + "|" + $issue)' \
			"$record_path" 2>/dev/null); then
			rm -f "$record_path" 2>/dev/null || true
			continue
		fi
		record_issue="${record_out%%$'\n'*}"
		[[ "$record_issue" == "$exclude_issue" ]] && continue
		if [[ $'\n'"${superseded_issues}"$'\n' == *$'\n'"${record_issue}"$'\n'* ]]; then
			# This caller's live evidence already covers the issue.
			record_json=$(jq -c '.' "$record_path" 2>/dev/null) || continue
			_footprint_reservation_supersede "$record_path" "$record_json" "$record_issue" "$now_epoch"
			continue
		fi
		record_paths=""
		[[ "$record_out" == *$'\n'* ]] && record_paths="${record_out#*$'\n'}"
		[[ -z "$record_paths" ]] || printf '%s\n' "$record_paths"
	done
	return 0
}

#######################################
# Retire a reservation whose issue now shows durable lifecycle labels. The
# first sighting only stamps superseded_at: a concurrent caller whose live read
# predates those labels may still be about to take the lock and must see the
# reservation. Removal waits for a grace period longer than any read-to-lock
# window. Call with the repo lock held.
# Args: $1 = record path, $2 = record json, $3 = issue, $4 = now epoch
#######################################
_footprint_reservation_supersede() {
	local record_path="$1"
	local record_json="$2"
	local record_issue="$3"
	local now_epoch="$4"
	local superseded_at="" temp_path=""
	superseded_at=$(printf '%s' "$record_json" | jq -r '.superseded_at // 0' 2>/dev/null) || superseded_at=0
	[[ "$superseded_at" =~ ^[0-9]+$ ]] || superseded_at=0
	if [[ "$superseded_at" -eq 0 ]]; then
		temp_path=$(mktemp "${_FOOTPRINT_RESERVATION_DIR}/.reservation.XXXXXX" 2>/dev/null) || return 0
		if printf '%s' "$record_json" | jq -c --argjson now "$now_epoch" '.superseded_at = $now' >"$temp_path" 2>/dev/null &&
			chmod 0600 "$temp_path" && mv -f "$temp_path" "$record_path"; then
			_footprint_reservation_log "event=superseded issue=#${record_issue} reason=lifecycle_labels_visible"
		else
			rm -f "$temp_path" 2>/dev/null || true
		fi
		return 0
	fi
	if [[ $((now_epoch - superseded_at)) -gt "$_FOOTPRINT_RESERVATION_SUPERSEDE_GRACE_SECONDS" ]]; then
		rm -f "$record_path" 2>/dev/null || true
		_footprint_reservation_log "event=retired issue=#${record_issue} reason=superseded_grace_elapsed"
	fi
	return 0
}

# Atomically write this candidate's reservation. Call with the repo lock held.
# Args: repo slug, repo key, issue, candidate files, optional log telemetry
_footprint_reservation_write() {
	local repo_slug="$1"
	local repo_key="$2"
	local issue_number="$3"
	local candidate_files="$4"
	local telemetry="${5:-}"
	local now_epoch="" expires_at="" record_json="" record_path="" temp_path=""
	[[ "$issue_number" =~ ^[0-9]+$ ]] || return 1
	now_epoch=$(date +%s)
	expires_at=$((now_epoch + _FOOTPRINT_RESERVATION_TTL_SECONDS))
	record_json=$(printf '%s\n' "$candidate_files" | jq -Rsc \
		--arg schema "$_FOOTPRINT_RESERVATION_SCHEMA" --arg repo "$repo_slug" \
		--argjson issue "$issue_number" --argjson created_at "$now_epoch" --argjson expires_at "$expires_at" \
		'{schema:$schema,repo_slug:$repo,issue:$issue,paths:(split("\n") | map(select(length > 0))),created_at:$created_at,expires_at:$expires_at}') || return 1
	record_path="${_FOOTPRINT_RESERVATION_DIR}/${repo_key}-${issue_number}.json"
	temp_path=$(mktemp "${_FOOTPRINT_RESERVATION_DIR}/.reservation.XXXXXX" 2>/dev/null) || return 1
	if ! printf '%s\n' "$record_json" >"$temp_path" || ! chmod 0600 "$temp_path" || ! mv -f "$temp_path" "$record_path"; then
		rm -f "$temp_path" 2>/dev/null || true
		return 1
	fi
	_footprint_reservation_log "event=reserved issue=#${issue_number} repo=${repo_slug} expires_at=${expires_at}${telemetry:+ ${telemetry}}"
	return 0
}

#######################################
# Release a candidate's reservation after a failed or aborted launch. With a
# since-epoch, only a reservation created by this attempt (at or after it) is
# removed, so an earlier live launch keeps its reservation.
# Args: $1 = repo slug, $2 = issue number, $3 = since epoch (optional)
# Exit: always 0
#######################################
footprint_release_reservation() {
	local repo_slug="$1"
	local issue_number="$2"
	local since_epoch="${3:-0}"
	local repo_key="" record_path="" created_at=""
	[[ -n "$repo_slug" && "$issue_number" =~ ^[0-9]+$ ]] || return 0
	[[ "$since_epoch" =~ ^[0-9]+$ ]] || since_epoch=0
	repo_key=$(_footprint_reservation_repo_key "$repo_slug") || return 0
	record_path="${_FOOTPRINT_RESERVATION_DIR}/${repo_key}-${issue_number}.json"
	[[ -f "$record_path" && ! -L "$record_path" ]] || return 0
	created_at=$(jq -r '.created_at // 0' "$record_path" 2>/dev/null) || created_at=0
	[[ "$created_at" =~ ^[0-9]+$ ]] || created_at=0
	[[ "$created_at" -ge "$since_epoch" ]] || return 0
	rm -f "$record_path" 2>/dev/null || true
	_footprint_reservation_log "event=released issue=#${issue_number} repo=${repo_slug}"
	return 0
}

#######################################
# Read a repo's opt-in low-information basenames from repos.json.
# Args: $1 = repo slug (owner/repo)
# Output: space-separated basenames (empty when unset/unavailable)
#######################################
_footprint_repo_low_info_basenames() {
	local repo_slug="$1"
	local repos_json="${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}"
	[[ -n "$repo_slug" && -f "$repos_json" ]] || return 0
	jq -r --arg slug "$repo_slug" '
		first(.initialized_repos[]? | select(.slug == $slug))
		| (.footprint_low_info_paths // [])
		| if type == "array" then .[] else empty end
		| select(type == "string" and length > 0 and (test("[[:space:]]") | not))
	' "$repos_json" 2>/dev/null | tr '\n' ' ' || true
	return 0
}

#######################################
# Resolve a repo's local checkout path from repos.json (empty when unknown).
# Args: $1 = repo slug (owner/repo)
#######################################
_footprint_repo_root() {
	local repo_slug="$1"
	local repos_json="${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}"
	local root=""
	[[ -n "$repo_slug" && -f "$repos_json" ]] || return 0
	root=$(jq -r --arg slug "$repo_slug" 'first(.initialized_repos[]? | select(.slug == $slug) | .path // empty) // empty' "$repos_json" 2>/dev/null) || root=""
	if [[ -n "$root" && -d "$root" ]]; then
		printf '%s' "$root"
	fi
	return 0
}

#######################################
# Print the awk program used by _footprint_find_overlap (GH#41583).
#######################################
_footprint_overlap_awk_program() {
	cat <<'AWK_PROGRAM'
function norm(p) {
	sub(/^\.\//, "", p)
	sub(/^\.agents\//, "", p)
	return p
}
function is_dir(tok,    t, last) {
	if (tok ~ /\/$/) return 1
	if (tok in prefixes) {
		last = tok
		sub(/.*\//, "", last)
		if (index(last, ".") == 0) return 1
	}
	if (root != "" && tok !~ /\.\./ && tok ~ /^[A-Za-z0-9_.\/-]+$/) {
		t = root "/" tok
		if (system("test -d \"" t "\"") == 0) return 1
	}
	return 0
}
function note_prefixes(tok,    t) {
	t = tok
	sub(/\/$/, "", t)
	while (sub(/\/[^\/]*$/, "", t) && t != "") prefixes[t] = 1
}
BEGIN {
	n = split(tolower(low_names), names, /[[:space:]]+/)
	for (i = 1; i <= n; i++) if (names[i] != "") low[names[i]] = 1
}
{
	kind = substr($0, 1, 1)
	value = substr($0, 3)
	if (value == "") next
	if (kind == "I") {
		file = value
		issue = value
		pipe = 0
		for (i = length(value); i > 0; i--) if (substr(value, i, 1) == "|") { pipe = i; break }
		if (pipe > 0) {
			file = substr(value, 1, pipe - 1)
			issue = substr(value, pipe + 1)
		}
		ni++
		ifile[ni] = norm(file)
		iissue[ni] = issue
		note_prefixes(ifile[ni])
		next
	}
	nc++
	cval[nc] = value
	note_prefixes(norm(value))
}
END {
	for (i = 1; i <= ni; i++) {
		key = ifile[i]
		if (index(key, "*") > 0) continue
		if (is_dir(key)) {
			print "#DIR\t" iissue[i] "\t" key
			continue
		}
		if (!(key in owner)) owner[key] = iissue[i]
	}
	for (c = 1; c <= nc; c++) {
		value = cval[c]
		base = value
		sub(/.*\//, "", base)
		if (tolower(base) in low) continue
		# GH#35237: a shared glob pattern (declared for uniquely named new
		# files) is not a shared file; only concrete paths block.
		if (index(value, "*") > 0) continue
		key = norm(value)
		if (is_dir(key)) {
			print "#DIR\t\t" key
			continue
		}
		if (key in owner) {
			files = files value ", "
			blocking = owner[key]
		}
	}
	if (files == "" || blocking == "") exit 1
	printf "%s\t%s\n", blocking, substr(files, 1, length(files) - 2)
}
AWK_PROGRAM
	return 0
}

#######################################
# Find the blocking overlap between a candidate footprint and in-flight or
# reserved footprints. Shared low-information (release/version/changelog)
# files are ignored by case-insensitive basename; any shared implementation
# file blocks.
# Args: $1 = candidate files (newline list), $2 = "path|issue" lines,
#       $3 = optional extra low-information basenames (per-repo opt-in)
# Output: "<blocking_issue><TAB><overlapping files>"
# Exit: 0 overlap found, 1 none
#######################################
_footprint_find_overlap() {
	local candidate_files="$1"
	local inflight_data="$2"
	local extra_low_info="${3:-}"
	local issue_number="${4:-}"
	local repo_root="${5:-}"
	local result="" raw="" line=""
	[[ -n "$candidate_files" && -n "$inflight_data" ]] || return 1
	# GH#33998: this runs under the per-repo reservation lock, so it must be one
	# process rather than per-path sed/tr forks (O(candidates x in-flight)).
	# Semantics match the previous loops: low-information candidates are
	# skipped by case-insensitive basename, `./` then `.agents/` is stripped
	# once from each side, the first in-flight match per candidate wins, and the
	# last matching candidate names the blocking issue.
	# GH#41583: a directory token (trailing "/", an existing directory under
	# repo_root, or an extensionless strict prefix of another declared token)
	# is not a file claim, like a glob. Skips are emitted as "#DIR" lines.
	raw=$(
		{
			printf '%s\n' "$inflight_data" | awk '{ print "I\t" $0 }'
			printf '%s\n' "$candidate_files" | awk '{ print "C\t" $0 }'
		} | awk -v low_names="${_FOOTPRINT_LOW_INFO_BASENAMES} ${extra_low_info}" -v root="$repo_root" "$(_footprint_overlap_awk_program)"
	) || true
	while IFS= read -r line; do
		[[ -n "$line" ]] || continue
		if [[ "$line" == '#DIR'$'\t'* ]]; then
			local rest="${line#*$'\t'}" dir_issue="" dir_path=""
			dir_issue="${rest%%$'\t'*}"
			dir_path="${rest#*$'\t'}"
			[[ -n "$dir_issue" ]] || dir_issue="$issue_number"
			_footprint_coordinator_log "footprint-directory-ignored issue=#${dir_issue} path=${dir_path}"
		else
			result="$line"
		fi
	done <<<"$raw"
	[[ -n "$result" ]] || return 1
	printf '%s\n' "$result"
	return 0
}

#######################################
# Extract file paths from an issue body.
#
# Parses explicit edit declarations from the brief template's "Files to Modify" section:
#   - `EDIT: path/to/file.sh:45-60` — existing file edit
#   - `NEW: path/to/file.sh` — new file creation
#   - Plain paths after "File:" prefix
# Context-only list items and "Relevant files" references are intentionally
# ignored because they do not declare implementation ownership.
#
# Strips line-number qualifiers (`:NNN` or `:START-END`) since we only care
# about file-level overlap, not line-level.
#
# Args:
#   $1 = issue body text
# Output: one file path per line (sorted, unique, no line qualifiers)
# Exit: always 0
#######################################
_footprint_extract_paths() {
	local issue_body="$1"
	[[ -n "$issue_body" ]] || return 0

	# EDIT:/NEW:/File: prefixed paths (brief template format). Keep this
	# intent-aware: backticked paths on ordinary list items are often reference
	# context and must not create false dispatch-overlap deferrals (GH#27787).
	# File requires its explicit colon so prose such as "File refs verified"
	# cannot become a synthetic path claim (GH#28861).
	# EDIT/NEW without a colon declares only a backtick- or quote-wrapped path
	# ("- NEW `tests/x.mjs`"); before a bare word it is prose ("Inherited NEW
	# wildcard lines", "EDIT-to-NEW regressions."). Tokens with <, >, { or }, or
	# starting path/to/, are template placeholders ("`- NEW: todo/<area>/...`",
	# "`- EDIT: path/to/file`"), never repo paths: every brief quoting the same
	# instruction text would otherwise claim the same synthetic file.
	local prefixed
	# shellcheck disable=SC2016 # Backticks are literal regex characters, not shell expansion.
	prefixed=$(printf '%s' "$issue_body" |
		grep -oE '((EDIT|NEW|File):[[:space:]]+[`"]?|(EDIT|NEW)[[:space:]]+[`"])[^`"[:space:],]+' 2>/dev/null |
		sed -E 's/^((EDIT|NEW):?|File:)[[:space:]]*//' | sed 's/^[`"]//' | sed 's/[`"]*$//' |
		grep -vE '[<>{}]|^path/to/' | sort -u) || prefixed=""

	# GH#32977: a canonical `## Files Scope` / `### Files Scope` section is an
	# explicit ownership declaration (see pre-dispatch-validator-lib-brief-scope.sh),
	# so its bare list items count too. Paths elsewhere stay context-only.
	local scoped=""
	scoped=$(_footprint_extract_files_scope_paths "$issue_body")

	# Strip line-number qualifiers — we only care about file-level overlap
	# Handles: file.sh:45, file.sh:45-60, file.sh:1477
	printf '%s\n%s' "$prefixed" "$scoped" | sed 's/:[0-9]*\(-[0-9]*\)*$//' | sort -u | grep -v '^$' || true
	return 0
}

#######################################
# Print the first path token of each list item inside a canonical Files Scope
# section. Tokens must look like repo-relative file paths (contain "/" or ".").
# Args: $1 = issue body
# Output: one path per line (may include line qualifiers)
#######################################
_footprint_extract_files_scope_paths() {
	local issue_body="$1"
	# shellcheck disable=SC2016 # Backticks are literal awk regex characters.
	printf '%s\n' "$issue_body" | tr -d '\r' | awk '
		/^## Files Scope[[:space:]]*$/ { found = 1; level = 2; next }
		/^### Files Scope[[:space:]]*$/ { found = 1; level = 3; next }
		found && level == 2 && (/^# / || /^## /) { found = 0 }
		found && level == 3 && (/^# / || /^## / || /^### /) { found = 0 }
		found && /^[[:space:]]*[-*][[:space:]]+/ {
			line = $0
			sub(/^[[:space:]]*[-*][[:space:]]+/, "", line)
			sub(/^`?(EDIT|NEW):?[[:space:]]*/, "", line)
			quoted = (line ~ /^`/)
			gsub(/`/, "", line)
			split(line, parts, /[[:space:]]+/)
			token = parts[1]
			if (token ~ /^[A-Za-z0-9_.-]+(\/[A-Za-z0-9_.-]+)*\/?(:[0-9]+(-[0-9]+)?)?$/ && (quoted || token ~ /[.\/]/)) print token
		}
	'
	return 0
}

#######################################
# Fetch open issues carrying any active dispatch status label, merged and
# deduplicated by number. t3043: the per-label gh calls run concurrently via
# temp files and background jobs (max(5-15s) instead of their serial sum).
#
# Args: $1 = repo_slug (owner/repo)
# Output: JSON array of {number, body, labels}; "[]" on failure
# Exit: always 0
#######################################
_footprint_fetch_active_issues() {
	local repo_slug="$1"
	local labels=("status:queued" "status:in-progress" "status:in-review" "status:claimed")
	local tmpdir="" label="" idx=0 pids=() merged=""
	tmpdir=$(mktemp -d 2>/dev/null) || tmpdir="/tmp/fp-$$"
	mkdir -p "$tmpdir" 2>/dev/null || true

	for label in "${labels[@]}"; do
		(gh issue list --repo "$repo_slug" --label "$label" --state open \
			--json number,body,labels --limit 50 2>/dev/null || echo "[]") >"${tmpdir}/${idx}.json" &
		pids+=("$!")
		idx=$((idx + 1))
	done
	local pid=""
	for pid in "${pids[@]}"; do
		wait "$pid" 2>/dev/null || true
	done

	idx=0
	for label in "${labels[@]}"; do
		merged="${merged}$(cat "${tmpdir}/${idx}.json" 2>/dev/null || echo "[]")"$'\n'
		idx=$((idx + 1))
	done
	rm -rf "$tmpdir" 2>/dev/null || true

	printf '%s' "$merged" | jq -s 'map(select(type == "array")) | add // [] | unique_by(.number)' 2>/dev/null || printf '[]\n'
	return 0
}

#######################################
# Log a footprint-coordinator decision to LOGFILE, when set (best-effort).
# Args: $1 = message
#######################################
_footprint_coordinator_log() {
	local message="$1"
	[[ -n "${LOGFILE:-}" ]] || return 0
	printf '[footprint-coordinator] %s ts=%s\n' "$message" "$(date +%s)" >>"$LOGFILE" 2>/dev/null || true
	return 0
}

#######################################
# Load the open-PR list (number, branch, body, changed files) for a repo into
# _FOOTPRINT_OPEN_PRS_RESULT. GH#38055: during a cache rebuild the list is
# memoised so one read serves every consumer; a failed read is reused as "[]"
# for that rebuild only. GH#40873: _FOOTPRINT_OPEN_PRS_COMPLETE is 1 only when
# the read succeeded, parsed as an array, and is shorter than one page, so
# callers can tell "no open PRs" from a failed or truncated read. Called in
# the current shell (never via command substitution) so memo writes persist.
# Args: $1 = repo_slug
#######################################
_FOOTPRINT_OPEN_PRS_RESULT=""
_FOOTPRINT_OPEN_PRS_COMPLETE=0
# jq definitions shared by every "PR linked to issue" test. pr_links_issue:
# branch name with a gh<N> boundary, or a closing keyword referencing #<N> in
# the body. pr_references_issue (GH#40873) is deliberately broader: any #<N>
# or /issues/<N> mention (For/Ref included), used only to prove that no open
# PR could still own an issue's files.
# shellcheck disable=SC2016 # jq source, not shell expansion.
_FOOTPRINT_PR_LINK_JQ='def issue_end: "([^0-9]|$)";
def pr_links_issue($n):
	((.headRefName // "") | test("gh" + $n + issue_end)) or
	((.body // "") | test("(close[sd]?|fix(e[sd])?|resolve[sd]?)[ \t]*#" + $n + issue_end; "i"));
def pr_references_issue($n):
	pr_links_issue($n) or
	((.body // "") | test("(#|/issues/)" + $n + issue_end));
'
_footprint_load_open_prs() {
	local repo_slug="$1"
	local prs="" complete=0
	if [[ -n "$_FOOTPRINT_OPEN_PRS_REPO" && "$_FOOTPRINT_OPEN_PRS_REPO" == "$repo_slug" ]]; then
		prs="$_FOOTPRINT_OPEN_PRS_JSON"
		complete="${_FOOTPRINT_OPEN_PRS_MEMO_COMPLETE:-0}"
	else
		if prs=$(gh pr list --repo "$repo_slug" --state open \
			--json number,headRefName,body,files,labels,updatedAt --limit "$_FOOTPRINT_OPEN_PRS_LIMIT" 2>/dev/null); then
			printf '%s' "$prs" | jq -e --argjson cap "$_FOOTPRINT_OPEN_PRS_LIMIT" \
				'type == "array" and length < $cap' >/dev/null 2>&1 && complete=1
		else
			prs=""
		fi
		[[ -n "$prs" ]] || prs="[]"
		if [[ "${_FOOTPRINT_OPEN_PRS_MEMO_ACTIVE:-0}" == "1" ]]; then
			_FOOTPRINT_OPEN_PRS_REPO="$repo_slug"
			_FOOTPRINT_OPEN_PRS_JSON="$prs"
			_FOOTPRINT_OPEN_PRS_MEMO_COMPLETE="$complete"
		fi
	fi
	[[ -n "$prs" ]] || prs="[]"
	_FOOTPRINT_OPEN_PRS_RESULT="$prs"
	_FOOTPRINT_OPEN_PRS_COMPLETE="$complete"
	return 0
}

#######################################
# GH#40873: succeed only when the loaded open-PR list is complete and no open
# PR references the issue at all. Any read failure, truncation or reference
# (including a non-closing For/Ref) is not proof, so the caller keeps its
# reservation.
# Args: $1 = issue_number; reads _FOOTPRINT_OPEN_PRS_RESULT/_COMPLETE
# Exit: 0 = proven unreferenced, 1 = referenced or unknown
#######################################
_footprint_open_prs_prove_unreferenced() {
	local issue_number="$1"
	local refs=""
	[[ "${_FOOTPRINT_OPEN_PRS_COMPLETE:-0}" == "1" && "$issue_number" =~ ^[0-9]+$ ]] || return 1
	refs=$(printf '%s' "$_FOOTPRINT_OPEN_PRS_RESULT" | jq -r --arg n "$issue_number" "${_FOOTPRINT_PR_LINK_JQ}"'
		[.[] | select(pr_references_issue($n))] | length' 2>/dev/null) || return 1
	[[ "$refs" == "0" ]] || return 1
	return 0
}

#######################################
# For an in-review issue, print the files changed by its linked open PRs:
# first line "<pr numbers comma-joined>", then one path per line. Prints
# nothing (caller keeps brief paths) when no linked PR has a usable file
# list, or any linked PR's list may be truncated (100 files).
# Args: $1 = issue_number; reads _FOOTPRINT_OPEN_PRS_RESULT
#######################################
_footprint_pr_scoped_paths() {
	local issue_number="$1"
	printf '%s' "$_FOOTPRINT_OPEN_PRS_RESULT" | jq -r --arg n "$issue_number" "${_FOOTPRINT_PR_LINK_JQ}"'
		[.[] | select(pr_links_issue($n))] as $linked
		| if ($linked | length) == 0 or any($linked[]; ((.files // []) | length) == 0 or ((.files // []) | length) >= 100)
		  then empty
		  else ([$linked[] | .number | tostring] | join(",")),
			([$linked[] | (.files // [])[] | .path // empty] | unique[])
		  end' 2>/dev/null || true
	return 0
}

#######################################
# GH#42895 / GH#42971: print comma-joined PR numbers and exit 0 only when
# every open PR linked to $1 carries every required label in $3 (comma-joined)
# and has remained untouched for at least $2 seconds (fails closed on missing
# labels or unparseable updatedAt).
# Args: $1 = issue_number, $2 = grace_seconds, $3 = required_labels_csv
# Reads: _FOOTPRINT_OPEN_PRS_RESULT
#######################################
_footprint_pr_all_parked_with_labels() {
	local issue_number="$1" grace_seconds="$2" required_labels_csv="$3"
	local now_epoch="" cutoff="" parked_prs=""
	[[ "$issue_number" =~ ^[0-9]+$ && "$grace_seconds" =~ ^[0-9]+$ && -n "$required_labels_csv" ]] || return 1
	now_epoch="${AIDEVOPS_FOOTPRINT_TEST_NOW_EPOCH:-$(date +%s)}"
	[[ "$now_epoch" =~ ^[0-9]+$ ]] || return 1
	cutoff=$((now_epoch - grace_seconds))
	parked_prs=$(printf '%s' "$_FOOTPRINT_OPEN_PRS_RESULT" | jq -er \
		--arg n "$issue_number" \
		--argjson cutoff "$cutoff" \
		--arg req_csv "$required_labels_csv" \
		"${_FOOTPRINT_PR_LINK_JQ}"'
		def is_parked($required):
			([(.labels // [])[]? | if type == "object" then .name else . end] as $names
			 | ($required | length) > 0
			   and all($required[]; . as $req | ($names | index($req)) != null))
			and ((.updatedAt // "") as $u
			 | ($u | type) == "string" and ($u | length) > 0
			   and ((try ($u | fromdateiso8601) catch null) as $epoch
			        | $epoch != null and $epoch <= $cutoff));
		($req_csv | split(",") | map(select(length > 0))) as $required
		| [.[] | select(pr_links_issue($n))] as $linked
		| if ($linked | length) > 0 and all($linked[]; is_parked($required))
		  then [$linked[] | .number | tostring] | join(",")
		  else error("not parked hold") end' 2>/dev/null) || return 1
	[[ -n "$parked_prs" ]] || return 1
	printf '%s\n' "$parked_prs"
	return 0
}

#######################################
# GH#42895: print comma-joined PR numbers and exit 0 only when every open PR
# linked to $1 carries both release-approval-required and hold-for-review and
# has remained untouched past _FOOTPRINT_RELEASE_HOLD_GRACE_SECONDS.
# Args: $1 = issue_number; reads _FOOTPRINT_OPEN_PRS_RESULT
#######################################
_footprint_pr_all_parked_release_hold() {
	local issue_number="$1"
	_footprint_pr_all_parked_with_labels "$issue_number" "$_FOOTPRINT_RELEASE_HOLD_GRACE_SECONDS" "release-approval-required,hold-for-review"
	return $?
}

#######################################
# GH#42971: print comma-joined PR numbers and exit 0 only when every open PR
# linked to $1 carries hold-for-review and has remained untouched past
# _FOOTPRINT_PARKED_HOLD_GRACE_SECONDS.
# Args: $1 = issue_number; reads _FOOTPRINT_OPEN_PRS_RESULT
#######################################
_footprint_pr_all_parked_hold() {
	local issue_number="$1"
	_footprint_pr_all_parked_with_labels "$issue_number" "$_FOOTPRINT_PARKED_HOLD_GRACE_SECONDS" "hold-for-review"
	return $?
}

#######################################
# GH#42971: remove paths whose case-insensitive basename is in
# _FOOTPRINT_PARKED_HOLD_LOW_INFO_BASENAMES (default: README.md).
# Source files and all other paths are preserved unchanged.
# Args: $1 = newline-separated paths
#######################################
_footprint_filter_parked_hold_doc_paths() {
	local paths="$1"
	[[ -n "$paths" ]] || return 0
	if [[ -z "$_FOOTPRINT_PARKED_HOLD_LOW_INFO_BASENAMES" ]]; then
		printf '%s\n' "$paths" | grep -v '^$' || true
		return 0
	fi
	printf '%s\n' "$paths" | awk -v low_names="$_FOOTPRINT_PARKED_HOLD_LOW_INFO_BASENAMES" '
		BEGIN {
			n = split(tolower(low_names), names, /[[:space:]]+/)
			for (i = 1; i <= n; i++) if (names[i] != "") low[names[i]] = 1
		}
		length($0) == 0 { next }
		{
			base = $0
			sub(/.*\//, "", base)
			if (!(tolower(base) in low)) print $0
		}
	'
	return 0
}

#######################################
# GH#42971: when every linked open PR of $2 is parked on hold-for-review past
# the grace window, strip low-conflict doc basenames (README.md) from $3.
# Prints the remaining paths (possibly empty) and returns 0 when stripped,
# 1 when unchanged.
# Args: $1 = repo_slug, $2 = issue_number, $3 = paths
#######################################
_footprint_apply_parked_hold_doc_exemption() {
	local repo_slug="$1" num="$2" paths="$3"
	local parked_prs="" filtered="" remaining=0
	parked_prs=$(_footprint_pr_all_parked_hold "$num") || return 1
	filtered=$(_footprint_filter_parked_hold_doc_paths "$paths")
	[[ "$filtered" != "$paths" ]] || return 1
	[[ -z "$filtered" ]] || remaining=$(printf '%s\n' "$filtered" | grep -c .)
	_footprint_coordinator_log "event=footprint_parked_hold_doc_exempt issue=#${num} repo=${repo_slug} pr=#${parked_prs//,/,#} remaining_files=${remaining}"
	printf '%s' "$filtered"
	return 0
}

#######################################
# GH#33293/GH#36817: determine whether any claimed
# issue has evidence of active implementation. Without evidence, such an
# issue is a coordination container — like `parent-task` — and must not
# reserve its declared Files Scope indefinitely just because a maintainer
# left it claimed.
#
# Evidence (any one is sufficient to keep the footprint reserved):
#   1. A dispatch-ledger entry for this issue (session_key "issue-<N>")
#      that is still in-flight/launched — a worker or interactive session
#      is actually registered against it.
#   2. An open PR that either closes this issue (standard closing
#      keywords) or whose branch name encodes the issue number, matching
#      the aidevops worktree-branch convention (".../auto-...-gh<N>").
#   3. An interactive-claim stamp with an existing worktree_path directory
#      and a live, command-matching same-host owner. Cross-host, unknown-owner,
#      unreadable or malformed stamps retain the reservation (fail closed).
#
# Args: $1 = repo_slug, $2 = issue_number
# Exit: 0 = evidence found (keep reserving); 1 = no evidence (skip, like
#       parent-task) or invalid args (fail safe to "no evidence").
#######################################
_footprint_claimed_coordinator_has_evidence() {
	local repo_slug="$1"
	local issue_number="$2"
	[[ -n "$repo_slug" && "$issue_number" =~ ^[0-9]+$ ]] || return 1

	# Evidence 1 — dispatch ledger entry still in-flight for this issue.
	local ledger_file="${AIDEVOPS_DISPATCH_LEDGER_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/dispatch-ledger.jsonl"
	if [[ -f "$ledger_file" && ! -L "$ledger_file" ]]; then
		local ledger_hit=""
		ledger_hit=$(jq -r --arg key "issue-${issue_number}" \
			'select(.session_key == $key and (.status == "in-flight" or .status == "launched")) | .session_key' \
			"$ledger_file" 2>/dev/null | sed -n '1p') || ledger_hit=""
		[[ -n "$ledger_hit" ]] && return 0
	fi

	# Match interactive-session-helper.sh's stamp naming and JSON schema.
	local stamp_file="${HOME}/.aidevops/.agent-workspace/interactive-claims/${repo_slug//\//-}-${issue_number}.json"
	local stamp_worktree=""
	if [[ -e "$stamp_file" || -L "$stamp_file" ]]; then
		[[ -f "$stamp_file" && -r "$stamp_file" && ! -L "$stamp_file" ]] || return 0
		stamp_worktree=$(jq -ers --arg slug "$repo_slug" --argjson issue "$issue_number" '
			if length == 1 then .[0] else error("multiple stamps") end |
			select(type == "object" and .slug == $slug and .issue == $issue) |
			if .worktree_path == null then ""
			elif (.worktree_path | type) == "string" then .worktree_path
			else error("invalid worktree_path")
			end
		' "$stamp_file" 2>/dev/null) || return 0
		local stamp_owner=""
		local stamp_host=""
		local stamp_pid=""
		local owner_argv_hash=""
		local owner_start_token=""
		local local_host=""
		stamp_owner=$(jq -er '
			select((.hostname | type == "string" and length > 0) and
				((.pid | type) == "number" or (.pid | type) == "string") and
				(.pid | tostring | test("^[1-9][0-9]*$")) and
				(.owner_argv_hash == null or (.owner_argv_hash | type) == "string") and
				(.owner_start_token == null or (.owner_start_token | type) == "string")) |
			[.hostname, (.pid | tostring), (.owner_argv_hash // ""), (.owner_start_token // "")] | join("\u001f")
		' "$stamp_file" 2>/dev/null) || return 0
		IFS=$'\x1f' read -r stamp_host stamp_pid owner_argv_hash owner_start_token <<<"$stamp_owner"
		local_host=$(hostname 2>/dev/null) || return 0
		[[ -n "$local_host" && "$stamp_host" == "$local_host" ]] || return 0
		# PID reuse must not keep a dead interactive owner reserving files.
		# Missing liveness support is uncertainty, not proof of abandonment.
		# Empty worktree_path is valid before a live interactive session creates
		# its linked worktree, but a dead same-host owner must not hold scope.
		declare -F _is_process_alive_and_matches >/dev/null || return 0
		if [[ -z "$stamp_worktree" || -d "$stamp_worktree" ]] &&
			_is_process_alive_and_matches "$stamp_pid" "${WORKER_PROCESS_PATTERN:-}" "$owner_argv_hash" "$owner_start_token"; then
			return 0
		fi
	fi

	# Evidence 2 — an open PR linked to the issue (closing keyword in its
	# body) or a branch whose name encodes the issue number. GH#38055: reuse
	# the list fetched earlier in the same rebuild. A failed fetch is reused
	# as "no PR evidence" (the existing failure semantics) for that rebuild
	# only, so a failing API is not retried once per claimed issue.
	local prs="" pr_hit="0"
	_footprint_load_open_prs "$repo_slug"
	prs="$_FOOTPRINT_OPEN_PRS_RESULT"
	pr_hit=$(printf '%s' "$prs" | jq -r --arg n "$issue_number" "${_FOOTPRINT_PR_LINK_JQ}"'
		[.[] | select(pr_links_issue($n))] | length' 2>/dev/null) || pr_hit="0"
	[[ "$pr_hit" =~ ^[1-9][0-9]*$ ]] && return 0

	return 1
}

#######################################
# Get file footprints for all currently in-flight issues in a repo.
#
# "In-flight" = issue has an active status label (status:queued,
# status:in-progress, status:in-review, status:claimed). status:queued is set
# by the dispatcher when it assigns a worker that is about to launch
# (GH#32977), so it is owned work even before the worker registers.
# Parent-task issues are coordination containers, not worker
# implementation claims, so their broad planning footprints do not block
# worker-ready child dispatch. GH#33293/GH#36817: any claimed
# issue is skipped the same way unless it carries evidence of
# active implementation (see _footprint_claimed_coordinator_has_evidence).
#
# Returns a newline-separated list of "file|issue_number" pairs.
# Uses a TTL-based cache to avoid repeated API calls within a pulse cycle.
#
# Args:
#   $1 = repo_slug (owner/repo)
#   $2 = (optional) issue to exclude from results (the candidate itself)
# Output: "file_path|issue_number" pairs, one per line
# Exit: always 0
#######################################
_footprint_refresh_inflight_cache() {
	local repo_slug="$1"

	local now_epoch
	now_epoch=$(date +%s)

	# Check cache validity
	if [[ "$_FOOTPRINT_CACHE_REPO" == "$repo_slug" ]] &&
		[[ "$_FOOTPRINT_CACHE_EPOCH" -gt 0 ]] &&
		[[ $((now_epoch - _FOOTPRINT_CACHE_EPOCH)) -lt $_FOOTPRINT_CACHE_TTL ]]; then
		return 0
	fi

	# Cache miss — rebuild.
	local all_inflight
	all_inflight=$(_footprint_fetch_active_issues "$repo_slug")

	# GH#38089: one jq pass emits each issue's number, parent-task and
	# status:claimed flags, and base64 body as a TSV row. The previous
	# per-index loop parsed the whole array four times per issue (O(n^2)
	# bytes: ~394 MB for 82 enrichment briefs), which dominated
	# dedup.footprint under host load. Issues without a number contributed
	# nothing before and are filtered here; tab is IFS whitespace, so every
	# emitted field must be non-empty except the trailing body.
	local issue_rows=""
	local status_prefix="status:"
	local review_label="${status_prefix}in-review"
	# GH#42755: consolidation-task shares the parent-task "reserves nothing"
	# flag; its body inlines the parent's Files Scope but it edits issues only.
	issue_rows=$(printf '%s' "$all_inflight" | jq -r --arg review_label "$review_label" \
		--arg cons "$_FOOTPRINT_CONSOLIDATION_LABEL" '
		.[]? | select(.number != null)
		| [(.number | tostring),
			(any((.labels // [])[]?; .name == "parent-task" or .name == $cons) | tostring),
			(any((.labels // [])[]?; .name == "status:claimed") | tostring),
			(any((.labels // [])[]?; .name == $review_label) | tostring),
			((.body // "") | tostring | @base64)]
		| @tsv' 2>/dev/null) || issue_rows=""

	local cache_data="" scope_data="" release_hold_data="" review_data=""
	local num="" is_parent_task="" is_claimed="" is_in_review="" body_b64="" paths="" p=""
	_FOOTPRINT_OPEN_PRS_MEMO_ACTIVE=1
	_FOOTPRINT_OPEN_PRS_REPO=""
	_FOOTPRINT_OPEN_PRS_JSON=""
	_FOOTPRINT_OPEN_PRS_MEMO_COMPLETE=0
	while IFS=$'\t' read -r num is_parent_task is_claimed is_in_review body_b64; do
		[[ -n "$num" ]] || continue
		_footprint_issue_live_paths "$repo_slug" "$num" "$is_parent_task" "$is_claimed" "$is_in_review" "$body_b64" paths
		if [[ -n "$paths" ]]; then
			[[ -z "$_FOOTPRINT_LIVE_PATHS_SCOPE_PRS" ]] ||
				scope_data="${scope_data}${num}|${_FOOTPRINT_LIVE_PATHS_SCOPE_PRS}\n"
			[[ -z "$_FOOTPRINT_LIVE_PATHS_RELEASE_HOLD_PRS" ]] ||
				release_hold_data="${release_hold_data}${num}|${_FOOTPRINT_LIVE_PATHS_RELEASE_HOLD_PRS}\n"
			[[ "$is_in_review" != true ]] || review_data="${review_data}${num}\n"
			while IFS= read -r p; do
				[[ -n "$p" ]] || continue
				cache_data="${cache_data}${p}|${num}\n"
			done <<<"$paths"
		fi
	done <<<"$issue_rows"
	_FOOTPRINT_OPEN_PRS_MEMO_ACTIVE=0
	_FOOTPRINT_OPEN_PRS_REPO=""
	_FOOTPRINT_OPEN_PRS_JSON=""
	_FOOTPRINT_OPEN_PRS_MEMO_COMPLETE=0

	# Store in cache
	_FOOTPRINT_CACHE_REPO="$repo_slug"
	_FOOTPRINT_CACHE_DATA="$cache_data"
	_FOOTPRINT_CACHE_PR_SCOPES="$scope_data"
	_FOOTPRINT_CACHE_RELEASE_HOLD_SCOPES="$release_hold_data"
	_FOOTPRINT_CACHE_REVIEW_ISSUES="$review_data"
	_FOOTPRINT_CACHE_EPOCH="$now_epoch"
	return 0
}

# Optional output variable lets dispatch retain the repo cache in its shell.
# Legacy stdout callers remain supported, but command substitution cannot
# preserve cache writes, even when nested inside another helper.
_footprint_get_inflight() {
	# Locals use an _fgi_ prefix so they never shadow the caller's result_var.
	local _fgi_repo_slug="$1" _fgi_exclude_issue="${2:-}" _fgi_result_var="${3:-}"
	_footprint_refresh_inflight_cache "$_fgi_repo_slug"
	local _fgi_filtered_data=""
	if [[ -n "$_fgi_exclude_issue" ]]; then
		_fgi_filtered_data=$(printf '%b' "$_FOOTPRINT_CACHE_DATA" | grep -v "|${_fgi_exclude_issue}$" | grep -v '^$' || true)
	else
		_fgi_filtered_data=$(printf '%b' "$_FOOTPRINT_CACHE_DATA" | grep -v '^$' || true)
	fi
	if [[ -n "$_fgi_result_var" ]]; then
		printf -v "$_fgi_result_var" '%s' "$_fgi_filtered_data"
	else
		printf '%s\n' "$_fgi_filtered_data"
	fi
	return 0
}

# Keep the stdout interface for existing callers and offer an in-process result.
# Locals use an _feo_ prefix so they never shadow the caller's result_var.
_footprint_emit_overlap() {
	local _feo_signal="$1" _feo_result_var="${2:-}"
	if [[ -n "$_feo_result_var" ]]; then
		printf -v "$_feo_result_var" '%s' "$_feo_signal"
	else
		printf '%s\n' "$_feo_signal"
	fi
	return 0
}

#######################################
# Check if a candidate issue's file footprint overlaps with any in-flight issue.
#
# This is the main entry point called from _dispatch_dedup_check_layers.
#
# Args:
#   $1 = issue_number (candidate being considered for dispatch)
#   $2 = repo_slug (owner/repo)
#   $3 = issue_body (body text of the candidate issue)
# Output: on overlap, prints "FOOTPRINT_OVERLAP (issue=#<blocking> files=<list>)"
# Side effect: when no overlap is found, reserves the candidate's footprint
# for the rest of this refill window (GH#32977); callers release it with
# footprint_release_reservation when the launch does not happen.
# Exit:
#   0 = overlap found (do NOT dispatch — defer one cycle)
#   1 = no overlap (safe to dispatch)
#######################################
_footprint_check_overlap() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_body="$3"
	local overlap_result_var="${4:-}"
	[[ -z "$overlap_result_var" ]] || printf -v "$overlap_result_var" '%s' ''

	[[ -n "$issue_body" ]] || return 1

	# Extract candidate's file footprint
	local candidate_files
	candidate_files=$(_footprint_extract_paths "$issue_body")
	[[ -n "$candidate_files" ]] || return 1

	# Get in-flight footprints (excluding self). Network reads stay outside the
	# reservation lock; reservations are written before the launch labels, so
	# anything this read misses is visible as a reservation under the lock.
	local inflight_data="" repo_key="" lock_dir="" live_issues="" reserved_data=""
	local repo_low_info="" lock_wait_ms=0 lock_acquired_ms=0
	_footprint_get_inflight "$repo_slug" "$issue_number" inflight_data
	# GH#33998: everything independent of other candidates' reservations is
	# computed before the lock so the critical section stays short and parallel
	# non-overlapping candidates do not exhaust the bounded lock wait.
	repo_low_info=$(_footprint_repo_low_info_basenames "$repo_slug")
	live_issues=$(printf '%s\n' "$inflight_data" | awk -F '|' 'NF > 1 { print $NF }' | sort -u)
	# GH#41177: a candidate that declares it replaces every open PR an
	# in-review blocker is reserved by must not wait for those PRs to close,
	# because only the candidate's worker closes them. live_issues keeps the
	# blocker so its stale same-cycle reservation is still superseded.
	if [[ "$_FOOTPRINT_CACHE_REPO" == "$repo_slug" ]]; then
		local exempt_row="" exempt_issue=""
		while IFS= read -r exempt_row; do
			[[ -n "$exempt_row" ]] || continue
			exempt_issue="${exempt_row%%|*}"
			[[ "$exempt_issue" =~ ^[0-9]+$ && "$exempt_issue" != "$issue_number" ]] || continue
			inflight_data=$(printf '%s\n' "$inflight_data" | grep -v "|${exempt_issue}$" | grep -v '^$' || true)
			_footprint_coordinator_log "event=footprint_replacement_exempt issue=#${issue_number} blocker=#${exempt_issue} repo=${repo_slug} pr=#${exempt_row#*|}"
		done <<<"$(_footprint_replacement_exempt_blockers "$issue_body")"
		# GH#42895: a Cloudron upstream monitor finding must not deadlock behind
		# an older in-review issue whose linked PR(s) are parked on release-approval-required.
		while IFS= read -r exempt_row; do
			[[ -n "$exempt_row" ]] || continue
			exempt_issue="${exempt_row%%|*}"
			[[ "$exempt_issue" =~ ^[0-9]+$ && "$exempt_issue" != "$issue_number" ]] || continue
			inflight_data=$(printf '%s\n' "$inflight_data" | grep -v "|${exempt_issue}$" | grep -v '^$' || true)
			_footprint_coordinator_log "event=footprint_release_hold_exempt issue=#${issue_number} blocker=#${exempt_issue} repo=${repo_slug} pr=#${exempt_row#*|}"
		done <<<"$(_footprint_release_hold_exempt_blockers "$issue_body")"
		# GH#43147: in-review blockers natively blocked by this candidate.
		_footprint_drop_awaiting_blockers "$issue_number" "$repo_slug" "$candidate_files" \
			"$repo_low_info" "$inflight_data" inflight_data
	fi
	if repo_key=$(_footprint_reservation_repo_key "$repo_slug") && _footprint_reservation_prepare_dir; then
		lock_wait_ms=$(_footprint_now_ms)
		if ! lock_dir=$(_footprint_reservation_lock "$repo_key"); then
			lock_acquired_ms=$(_footprint_now_ms)
			_footprint_reservation_log "event=lock_busy issue=#${issue_number} repo=${repo_slug} waited_ms=$((lock_acquired_ms - lock_wait_ms))"
			_footprint_emit_overlap 'FOOTPRINT_OVERLAP (reservation_lock_busy; retry next cycle)' "$overlap_result_var"
			return 0
		fi
		lock_acquired_ms=$(_footprint_now_ms)
		lock_wait_ms=$((lock_acquired_ms - lock_wait_ms))
		reserved_data=$(_footprint_reservation_entries "$repo_key" "$issue_number" "$live_issues")
		if [[ -n "$reserved_data" ]]; then
			inflight_data=$(printf '%s\n%s\n' "$inflight_data" "$reserved_data" | grep -v '^$' || true)
		fi
	else
		_footprint_reservation_log "event=store_unavailable issue=#${issue_number} repo=${repo_slug} fallback=live_only"
	fi

	local overlap="" blocking_issue="" overlapping_files=""
	if overlap=$(_footprint_find_overlap "$candidate_files" "$inflight_data" "$repo_low_info" "$issue_number" "$(_footprint_repo_root "$repo_slug")"); then
		[[ -z "$lock_dir" ]] || rm -rf "$lock_dir" 2>/dev/null || true
		blocking_issue="${overlap%%$'\t'*}"
		overlapping_files="${overlap#*$'\t'}"
		_footprint_defer_record_overlap "$issue_number" "$repo_slug" "$candidate_files" \
			"$inflight_data" "$blocking_issue" "$overlapping_files"
		_footprint_emit_overlap "FOOTPRINT_OVERLAP (issue=#${blocking_issue} files=${overlapping_files})" "$overlap_result_var"
		return 0
	fi

	if [[ -n "$lock_dir" ]]; then
		local lock_hold_ms=0
		lock_hold_ms=$(($(_footprint_now_ms) - lock_acquired_ms))
		_footprint_reservation_write "$repo_slug" "$repo_key" "$issue_number" "$candidate_files" \
			"waited_ms=${lock_wait_ms} hold_ms=${lock_hold_ms}" ||
			_footprint_reservation_log "event=reserve_failed issue=#${issue_number} repo=${repo_slug}"
		rm -rf "$lock_dir" 2>/dev/null || true
	fi
	return 1
}

#######################################
# Evict all cache entries for a specific issue number.
#
# Called after an issue closes (PR merge, worktree cleanup, stale reset,
# claim release) so the next _footprint_check_overlap call does not
# produce a stale FOOTPRINT_OVERLAP defer against the already-closed
# issue. This provides immediate eviction on known-close events;
# _FOOTPRINT_CACHE_TTL bounds the maximum stale window for untracked
# closes. (t2927/GH#21103)
#
# Safe to call when the cache is empty or the issue is not in the cache —
# both are no-ops. Safe to call when dispatch-dedup-footprint.sh is not
# sourced — callers guard with `declare -F ... && ...`.
#
# Args:
#   $1 = issue_num (number of the issue to evict)
# Exit: always 0
#######################################
invalidate_footprint_cache_for_issue() {
	local issue_num="$1"
	[[ -n "$issue_num" ]] || return 0

	# Rebuild cache without entries for this issue.
	# Cache stores "file_path|issue_num\n" (literal \n separators).
	# printf '%b' expands \n to actual newlines for line-by-line filtering.
	local _new_cache_data=""
	local _cache_entry _cache_issue
	if [[ -n "$_FOOTPRINT_CACHE_DATA" ]]; then
		while IFS= read -r _cache_entry; do
			[[ -n "$_cache_entry" ]] || continue
			_cache_issue="${_cache_entry##*|}"
			[[ "$_cache_issue" == "$issue_num" ]] && continue
			_new_cache_data="${_new_cache_data}${_cache_entry}\n"
		done <<<"$(printf '%b' "$_FOOTPRINT_CACHE_DATA")"
		_FOOTPRINT_CACHE_DATA="$_new_cache_data"
	fi
	if [[ -n "$_FOOTPRINT_CACHE_PR_SCOPES" ]]; then
		_new_cache_data=""
		while IFS= read -r _cache_entry; do
			[[ -n "$_cache_entry" ]] || continue
			[[ "${_cache_entry%%|*}" == "$issue_num" ]] && continue
			_new_cache_data="${_new_cache_data}${_cache_entry}\n"
		done <<<"$(printf '%b' "$_FOOTPRINT_CACHE_PR_SCOPES")"
		_FOOTPRINT_CACHE_PR_SCOPES="$_new_cache_data"
	fi
	if [[ -n "$_FOOTPRINT_CACHE_RELEASE_HOLD_SCOPES" ]]; then
		_new_cache_data=""
		while IFS= read -r _cache_entry; do
			[[ -n "$_cache_entry" ]] || continue
			[[ "${_cache_entry%%|*}" == "$issue_num" ]] && continue
			_new_cache_data="${_new_cache_data}${_cache_entry}\n"
		done <<<"$(printf '%b' "$_FOOTPRINT_CACHE_RELEASE_HOLD_SCOPES")"
		_FOOTPRINT_CACHE_RELEASE_HOLD_SCOPES="$_new_cache_data"
	fi
	if [[ -n "$_FOOTPRINT_CACHE_REVIEW_ISSUES" ]]; then
		_new_cache_data=""
		while IFS= read -r _cache_entry; do
			[[ -n "$_cache_entry" && "$_cache_entry" != "$issue_num" ]] || continue
			_new_cache_data="${_new_cache_data}${_cache_entry}\n"
		done <<<"$(printf '%b' "$_FOOTPRINT_CACHE_REVIEW_ISSUES")"
		_FOOTPRINT_CACHE_REVIEW_ISSUES="$_new_cache_data"
	fi

	# Wake any durable record where this issue is either candidate or blocker.
	# The caller does not always know the repository, so conservatively scan the
	# private bounded state directory; issue-number collisions only cause a safe
	# extra live overlap check.
	local state_path=""
	local state_json=""
	local candidate_issue=""
	local blocking_issue=""
	if [[ -d "$_FOOTPRINT_DEFER_STATE_DIR" && ! -L "$_FOOTPRINT_DEFER_STATE_DIR" ]]; then
		for state_path in "$_FOOTPRINT_DEFER_STATE_DIR"/*.json; do
			[[ -f "$state_path" && ! -L "$state_path" ]] || continue
			state_json=$(_footprint_defer_read_json "$state_path") || continue
			printf '%s' "$state_json" | jq -e '.active == true' >/dev/null 2>&1 || continue
			candidate_issue=$(printf '%s' "$state_json" | jq -r '.candidate_issue')
			blocking_issue=$(printf '%s' "$state_json" | jq -r '.blocking_issue')
			if [[ "$candidate_issue" == "$issue_num" || "$blocking_issue" == "$issue_num" ]]; then
				_footprint_defer_wake "$state_path" "$state_json" "lifecycle_invalidation" || true
			fi
		done
	fi
	return 0
}
