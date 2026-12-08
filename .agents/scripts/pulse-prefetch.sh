#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-prefetch.sh — Pre-flight state gathering orchestrator.
#
# Orchestrator that sources focused prefetch sub-libraries. Most function
# implementations live in the sub-libraries; prefetch_state remains here to
# preserve the existing function-complexity identity key while staying under
# the 500-line orchestrator target.
#
# Split from the Phase 7 monolith and completed for GH#18400/t1987.

[[ -n "${_PULSE_PREFETCH_LOADED:-}" ]] && return 0
_PULSE_PREFETCH_LOADED=1

if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_pp_path="${BASH_SOURCE[0]%/*}"
	[[ "$_pp_path" == "${BASH_SOURCE[0]}" ]] && _pp_path="."
	SCRIPT_DIR="$(cd "$_pp_path" && pwd)"
	unset _pp_path
fi

# Source sub-libraries in dependency order.
# shellcheck source=./pulse-prefetch-infra.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/pulse-prefetch-infra.sh"

# shellcheck source=./pulse-prefetch-fetch.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/pulse-prefetch-fetch.sh"

# shellcheck source=./pulse-prefetch-repo.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/pulse-prefetch-repo.sh"

# shellcheck source=./pulse-prefetch-orchestration.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/pulse-prefetch-orchestration.sh"

# shellcheck source=./pulse-prefetch-secondary.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/pulse-prefetch-secondary.sh"


# Build newline-separated slug|path entries for pulse-enabled repos inside
# their schedule window. Prints entries on stdout; returns 1 when none qualify.
_prefetch_collect_repo_entries() {
	local repos_json="$1"

	# Extract pulse-enabled, non-local-only repos as slug|path|ph_start|ph_end|expires.
	# pulse_hours accepts object {"start":N,"end":N} and legacy array [N,N].
	# pulse_hours fields default to "" when absent; pulse_expires defaults to "".
	# Bash 3.2: no associative arrays — use pipe-delimited fields.
	local repo_entries_raw
	repo_entries_raw=$(jq -r '
		def pulse_hour_start:
			if (.pulse_hours | type) == "array" then .pulse_hours[0]
			else .pulse_hours.start
			end;
		def pulse_hour_end:
			if (.pulse_hours | type) == "array" then .pulse_hours[1]
			else .pulse_hours.end
			end;
		.initialized_repos[] |
		select(.maintenance != false and .pulse == true and (.local_only // false) == false and .slug != "") |
		[
			.slug,
			.path,
			(if .pulse_hours then (pulse_hour_start | tostring) else "" end),
			(if .pulse_hours then (pulse_hour_end | tostring) else "" end),
			(.pulse_expires // "")
		] | join("|")
	' "$repos_json")

	# Filter repos through schedule check; build slug|path pairs for downstream use
	local repo_entries=""
	while IFS='|' read -r slug path ph_start ph_end expires; do
		[[ -n "$slug" ]] || continue
		if check_repo_pulse_schedule "$slug" "$ph_start" "$ph_end" "$expires" "$repos_json"; then
			if [[ -z "$repo_entries" ]]; then
				repo_entries="${slug}|${path}"
			else
				repo_entries="${repo_entries}"$'\n'"${slug}|${path}"
			fi
		fi
	done <<<"$repo_entries_raw"

	if [[ -z "$repo_entries" ]]; then
		echo "[pulse-wrapper] No pulse-enabled repos in schedule window" >>"$LOGFILE"
		echo "No pulse-enabled repos in schedule window in repos.json" >"$STATE_FILE"
		return 1
	fi

	printf '%s\n' "$repo_entries"
	return 0
}

# Persist the schedule-filtered worker code scope before optional helpers.
# Cross-repo issue filing does not authorize code changes outside this scope.
_prefetch_publish_scope() {
	local repo_entries="$1"
	local scope_slugs
	scope_slugs=$(echo "$repo_entries" | cut -d'|' -f1 | grep . | paste -sd ',' -)
	export PULSE_SCOPE_REPOS="$scope_slugs"
	echo "$scope_slugs" >"$SCOPE_FILE"
	echo "[pulse-wrapper] PULSE_SCOPE_REPOS=${scope_slugs}" >>"$LOGFILE"
	return 0
}

prefetch_state() {
	local repos_json="$REPOS_JSON"

	if [[ ! -f "$repos_json" ]]; then
		echo "[pulse-wrapper] repos.json not found at $repos_json — skipping prefetch" >>"$LOGFILE"
		echo "ERROR: repos.json not found" >"$STATE_FILE"
		return 1
	fi

	echo "[pulse-wrapper] Pre-fetching state for all pulse-enabled repos..." >>"$LOGFILE"

	local repo_entries
	repo_entries=$(_prefetch_collect_repo_entries "$repos_json") || return 1

	# GH#27777: record only count + deterministic digest, never raw repo names.
	_prefetch_record_efficiency_population "$repo_entries"

	# GH#19963: Batch prefetch via org-level gh search (L3 cache layer).
	_prefetch_batch_refresh

	# GH#34527: use the cycle-clamped watchdog deadline, not independent caps
	# whose sum can exhaust every cycle before state/scope publication.
	local parallel_timeout=120 prefetch_rc=0
	parallel_timeout=$(_prefetch_remaining_seconds 120) || return 124

	# Temp dir for parallel fetches
	local tmpdir
	tmpdir=$(mktemp -d)

	# Fetch each repo in parallel under one hard timeout (t1482, GH#15060:
	# 120s, as large PR backlogs made 60s silently report "Open PRs (0)").
	# t19041: at most PULSE_PREFETCH_MAX_PARALLEL shards run at once, so
	# dormancy proofs and full sweeps no longer time each other out.
	PREFETCH_FANOUT_LAUNCHED=0
	_prefetch_fanout "$parallel_timeout" "$tmpdir" "$repo_entries" || prefetch_rc=$?

	# Assemble state file in repo order; skip shards killed before writing.
	_assemble_state_file "$tmpdir" "$PREFETCH_FANOUT_LAUNCHED"

	# Clean up
	rm -rf "$tmpdir"

	_prefetch_publish_scope "$repo_entries"
	if [[ "$prefetch_rc" -ne 0 ]]; then
		printf '\nWARNING: INCOMPLETE primary repo fetch — verify live state before decisions.\n' >>"$STATE_FILE"
		return "$prefetch_rc"
	fi

	# t1482: Sub-helpers that call external scripts (gh API, pr-salvage,
	# gh-failure-miner) get individual timeouts via run_cmd_with_timeout.
	# If a helper times out, the pulse proceeds without that section —
	# degraded but functional. Bound the whole optional tail too: even local
	# helpers can accumulate significant work across a large repo set.
	local secondary_timeout=0
	if [[ "${PULSE_STAGE_DEADLINE_EPOCH:-}" =~ ^[1-9][0-9]*$ ]]; then
		if secondary_timeout=$(_prefetch_remaining_seconds "${PRE_RUN_STAGE_TIMEOUT:-600}"); then
			run_cmd_with_timeout "$secondary_timeout" _append_prefetch_sub_helpers "$repo_entries" || {
				echo "[pulse-wrapper] Optional prefetch helpers did not complete within ${secondary_timeout}s — primary state and scope preserved (GH#34527)" >>"$LOGFILE"
			}
		else
			echo "[pulse-wrapper] Optional prefetch helpers deferred: stage publication reserve reached (GH#34527)" >>"$LOGFILE"
		fi
	else
		_append_prefetch_sub_helpers "$repo_entries"
	fi

	local repo_count
	repo_count=$(echo "$repo_entries" | wc -l | tr -d ' ')
	echo "[pulse-wrapper] Pre-fetched state for $repo_count repos → $STATE_FILE" >>"$LOGFILE"
	return 0
}
# shellcheck source=./pulse-prefetch-workers.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/pulse-prefetch-workers.sh"
