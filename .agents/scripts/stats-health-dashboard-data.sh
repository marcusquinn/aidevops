#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Stats Health Dashboard — Data Gathering & Body Formatting Sub-Library
# =============================================================================
# Functions for scanning active workers, gathering system resources,
# computing stats, formatting the health issue body markdown, and
# refreshing person-stats caches.
#
# Usage: source "${SCRIPT_DIR}/stats-health-dashboard-data.sh"
#
# Dependencies:
#   - shared-constants.sh (gh_issue_list, gh_issue_view, gh_issue_edit_safe, etc.)
#   - worker-lifecycle-common.sh (list_active_worker_processes, check_session_count)
#   - stats-shared.sh (_get_runner_role)
#
# Globals read:
#   - LOGFILE, REPOS_JSON, PERSON_STATS_INTERVAL, PERSON_STATS_LAST_RUN,
#     PERSON_STATS_CACHE_DIR, SESSION_COUNT_WARN
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_STATS_HEALTH_DASHBOARD_DATA_LOADED:-}" ]] && return 0
_STATS_HEALTH_DASHBOARD_DATA_LOADED=1

# Defensive SCRIPT_DIR fallback
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

# Distinct exit code emitted by contributor-activity-helper.sh when stdout
# contains valid but incomplete data due to rate limits or timeouts. Reuse a
# shared EX_PARTIAL value when the sourcing context already defines one.
readonly STATS_HEALTH_EX_PARTIAL="${EX_PARTIAL:-75}"

# Wall-clock guard for each dashboard person-stats helper invocation. The
# helper already bounds individual GitHub API calls; this keeps the health
# dashboard refresh from spending unbounded time across many contributors.
: "${STATS_HEALTH_PERSON_STATS_TIMEOUT:=60}"

# Wall-clock guard for dashboard Search API budget probes. These probes run
# before optional person-stats helper calls, so they must not become a separate
# unbounded blocking point when GitHub is slow.
: "${STATS_HEALTH_PERSON_STATS_RATE_LIMIT_TIMEOUT:=10}"

# The primary dashboard must publish its freshness marker within the enclosing
# stats-wrapper ceiling. Activity and session-time helpers can walk large local
# histories, so bound each best-effort section independently rather than let a
# single slow history scan consume the whole dashboard refresh budget.
: "${STATS_HEALTH_ACTIVITY_TIMEOUT:=60}"

# Keep this much of a per-repository bounded refresh for issue publication and
# its title update. Optional history sections share only the remainder.
: "${STATS_HEALTH_PUBLICATION_RESERVE_SECONDS:=10}"

# Shared display tokens for public dashboard rendering.
_DASHBOARD_NONE="none"
_DASHBOARD_UNKNOWN="unknown"

# --- Functions ---

#######################################
# Read remaining GitHub Search API budget with portable timeout protection.
#
# Output: remaining search requests, or 0 on timeout/failure
#######################################
_stats_health_person_stats_search_remaining() {
	local remaining="0"
	remaining=$(timeout_sec "$STATS_HEALTH_PERSON_STATS_RATE_LIMIT_TIMEOUT" gh api rate_limit --jq '.resources.search.remaining' 2>/dev/null) || remaining="0"
	remaining="${remaining//[^0-9]/}"
	printf '%s\n' "${remaining:-0}"
	return 0
}

#######################################
# Scan active headless worker processes for a repo.
#
# Uses the shared list_active_worker_processes (worker-lifecycle-common.sh)
# as the single source of truth for worker discovery, then filters by
# repo path and formats as markdown for the health issue body.
#
# Arguments:
#   $1 - repo path (used to filter workers by --dir)
# Output: NUL-delimited "workers_md\0worker_count\0"
#######################################
_scan_active_workers() {
	local repo_path="$1"

	local workers_md=""
	local worker_count=0

	# Get deduplicated, zombie-filtered worker list from shared function
	local worker_lines
	worker_lines=$(list_active_worker_processes || true)

	if [[ -n "$worker_lines" ]]; then
		local worker_table=""
		while IFS= read -r line; do
			[[ -z "$line" ]] && continue
			local w_pid w_etime w_cmd
			read -r w_pid w_etime w_cmd <<<"$line"

			# Extract dir if present — filter to this repo only
			local w_dir=""
			if [[ "$w_cmd" =~ --dir[[:space:]]+([^[:space:]]+) ]]; then
				w_dir="${BASH_REMATCH[1]}"
			fi

			# Only include workers for this repo (or all if dir not detectable)
			if [[ -n "$w_dir" && -n "$repo_path" && "$w_dir" != "$repo_path"* ]]; then
				continue
			fi

			# Extract title if present (--title "...")
			local w_title="headless"
			if [[ "$w_cmd" =~ --title[[:space:]]+\"([^\"]+)\" ]] || [[ "$w_cmd" =~ --title[[:space:]]+([^[:space:]]+) ]]; then
				w_title="${BASH_REMATCH[1]}"
			fi

			local w_title_short="${w_title:0:60}"
			[[ ${#w_title} -gt 60 ]] && w_title_short="${w_title_short}..."
			worker_table="${worker_table}| ${w_pid} | ${w_etime} | ${w_title_short} |
"
			worker_count=$((worker_count + 1))
		done <<<"$worker_lines"

		if [[ "$worker_count" -gt 0 ]]; then
			workers_md="| PID | Uptime | Title |
| --- | --- | --- |
${worker_table}"
		fi
	fi

	if [[ "$worker_count" -eq 0 ]]; then
		workers_md="_No active workers_"
	fi

	# NUL-delimited output preserves multiline workers_md markdown
	printf '%s\0%s\0' "$workers_md" "$worker_count"
	return 0
}

#######################################
# Collect system resource metrics (CPU, memory, processes).
#
# Output: "sys_load_ratio|sys_cpu_cores|sys_load_1m|sys_load_5m|sys_memory|sys_procs"
#######################################
_gather_system_resources() {
	local _mem_unknown="$_DASHBOARD_UNKNOWN"
	local sys_cpu_cores sys_load_1m sys_load_5m sys_memory sys_procs
	sys_cpu_cores=$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo "?")
	sys_procs=$(ps aux 2>/dev/null | wc -l | tr -d ' ')

	if [[ "$(uname)" == "Darwin" ]]; then
		local load_str
		load_str=$(sysctl -n vm.loadavg 2>/dev/null || echo "{ 0 0 0 }")
		sys_load_1m=$(echo "$load_str" | awk '{print $2}')
		sys_load_5m=$(echo "$load_str" | awk '{print $3}')

		local page_size vm_free vm_inactive
		page_size=$(sysctl -n hw.pagesize 2>/dev/null || echo "16384")
		vm_free=$(vm_stat 2>/dev/null | awk '/Pages free/ {gsub(/\./,"",$3); print $3}')
		vm_inactive=$(vm_stat 2>/dev/null | awk '/Pages inactive/ {gsub(/\./,"",$3); print $3}')
		[[ "$page_size" =~ ^[0-9]+$ ]] || page_size=16384
		[[ "$vm_free" =~ ^[0-9]+$ ]] || vm_free=0
		[[ "$vm_inactive" =~ ^[0-9]+$ ]] || vm_inactive=0
		if [[ -n "$vm_free" ]]; then
			local avail_mb=$(((${vm_free:-0} + ${vm_inactive:-0}) * page_size / 1048576))
			if [[ "$avail_mb" -lt 1024 ]]; then
				sys_memory="HIGH pressure (${avail_mb}MB free)"
			elif [[ "$avail_mb" -lt 4096 ]]; then
				sys_memory="medium (${avail_mb}MB free)"
			else
				sys_memory="low (${avail_mb}MB free)"
			fi
		else
			sys_memory="$_mem_unknown"
		fi
	elif [[ -f /proc/loadavg ]]; then
		read -r sys_load_1m sys_load_5m _ </proc/loadavg
		local mem_avail
		mem_avail=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo "")
		if [[ -n "$mem_avail" ]]; then
			if [[ "$mem_avail" -lt 1024 ]]; then
				sys_memory="HIGH pressure (${mem_avail}MB free)"
			elif [[ "$mem_avail" -lt 4096 ]]; then
				sys_memory="medium (${mem_avail}MB free)"
			else
				sys_memory="low (${mem_avail}MB free)"
			fi
		else
			sys_memory="$_mem_unknown"
		fi
	else
		sys_load_1m="?"
		sys_load_5m="?"
		sys_memory="$_mem_unknown"
	fi

	local sys_load_ratio="?"
	if [[ -n "${sys_load_1m:-}" && "${sys_cpu_cores:-0}" -gt 0 && "${sys_cpu_cores}" != "?" ]]; then
		if [[ "$sys_load_1m" =~ ^[0-9]+\.?[0-9]*$ ]] && [[ "$sys_cpu_cores" =~ ^[0-9]+$ ]]; then
			sys_load_ratio=$(awk "BEGIN {printf \"%d\", (${sys_load_1m} / ${sys_cpu_cores}) * 100}" || echo "?")
		fi
	fi

	printf '%s|%s|%s|%s|%s|%s' \
		"$sys_load_ratio" "$sys_cpu_cores" "$sys_load_1m" "$sys_load_5m" "$sys_memory" "$sys_procs"
	return 0
}

_dashboard_provider_auth_summary() {
	local auth_file="${OPENCODE_AUTH_FILE:-${HOME}/.local/share/opencode/auth.json}"
	local openai_status="missing"
	local anthropic_status="missing"

	[[ -n "${OPENAI_API_KEY:-}" ]] && openai_status="env"
	[[ -n "${ANTHROPIC_API_KEY:-}" ]] && anthropic_status="env"
	if [[ -f "$auth_file" && -x "$(command -v jq 2>/dev/null || true)" ]]; then
		if [[ "$openai_status" == "missing" ]] && jq -e '.openai | type == "object" and ((.access // .refresh // .token // .apiKey // "") != "")' "$auth_file" >/dev/null 2>&1; then
			openai_status="oauth"
		fi
		if [[ "$anthropic_status" == "missing" ]] && jq -e '.anthropic | type == "object" and ((.access // .refresh // .token // .apiKey // "") != "")' "$auth_file" >/dev/null 2>&1; then
			anthropic_status="oauth"
		fi
	fi

	printf 'OpenAI: %s; Anthropic: %s; auth file: %s' "$openai_status" "$anthropic_status" "$([[ -f "$auth_file" ]] && printf present || printf missing)"
	return 0
}

#######################################
# Return the newest line in a file containing every given substring.
# Arguments:
#   $1 - file path
#   $2 - required substring
#   $3 - optional second required substring (e.g. the repo slug)
# Output: matching line, or "none"
#######################################
_dashboard_latest_match() {
	local file_path="$1"
	local pattern="$2"
	local scope_pattern="${3:-}"
	local latest=""
	[[ -f "$file_path" ]] || { printf '%s' "$_DASHBOARD_NONE"; return 0; }
	while IFS= read -r _dash_line; do
		[[ "$_dash_line" == *"$pattern"* ]] || continue
		[[ -z "$scope_pattern" || "$_dash_line" == *"$scope_pattern"* ]] || continue
		latest="$_dash_line"
	done <"$file_path"
	[[ -n "$latest" ]] || latest="$_DASHBOARD_NONE"
	printf '%s' "$latest"
	return 0
}

#######################################
# Public-safe model access summary. Dashboards on public repositories must not
# disclose which provider credentials an operator holds or how they are stored;
# the detailed per-provider view stays in local logs and
# pulse-current-state-helper.sh (GH#32730).
# Arguments:
#   $1 - detailed auth summary from _dashboard_provider_auth_summary
#######################################
_dashboard_public_model_access() {
	local auth_summary="$1"
	if [[ "$auth_summary" == *": oauth"* || "$auth_summary" == *": env"* ]]; then
		printf '%s' "available"
		return 0
	fi
	# Reuse Pulse's timestamped local snapshot; never inspect pool credentials.
	local snapshot="${HOME}/.aidevops/cache/pulse-underfill-capacity.json"
	jq -er '
		(.timestamp | numbers) as $timestamp | (.pool_available | numbers) as $pool
		| select($timestamp <= now and now - $timestamp <= 900)
		| if $pool > 0 then "available"
		  elif $pool == 0 then "unavailable"
		  else "unknown" end
	' "$snapshot" 2>/dev/null || printf '%s' "$_DASHBOARD_UNKNOWN"
	return 0
}

#######################################
# Summarise the newest headless-runtime metrics record for public display:
# time, issue, outcome and duration only. Session, worker, run and attempt
# identifiers, PIDs, models and host load stay in local telemetry.
# Arguments:
#   $1 - JSONL record or "none"
#######################################
_dashboard_summarise_worker_spawn() {
	local record="$1"
	[[ -n "$record" && "$record" != "$_DASHBOARD_NONE" ]] || { printf '%s' "none recorded"; return 0; }
	local summary=""
	summary=$(printf '%s' "$record" | jq -r '
		[ (if (.ts | type) == "number" then (.ts | todate | sub(":[0-9]{2}Z$"; " UTC") | sub("T"; " ")) else empty end),
		  (if .issue_number then "#\(.issue_number)" else empty end),
		  (.result // (if .exit_code == 0 then "success" elif .exit_code then "exit \(.exit_code)" else empty end)),
		  (if (.duration_ms | type) == "number" then "\((.duration_ms / 60000) | floor)m" else empty end)
		] | map(select(. != null and . != "")) | join(" · ")
	' 2>/dev/null) || summary=""
	[[ -n "$summary" ]] || summary="recorded (details in local logs)"
	printf '%s' "$summary"
	return 0
}

#######################################
# Summarise a dispatch-stages.tsv row for public display: time, issue, stage,
# status. Drops PIDs, run identifiers and timings.
# Arguments:
#   $1 - TSV row or "none"
#######################################
_dashboard_summarise_dispatch_stage() {
	local row="$1"
	[[ -n "$row" && "$row" != "$_DASHBOARD_NONE" ]] || { printf '%s' "none recorded"; return 0; }
	local ts issue _slug stage _ms status _rest
	IFS=$'\t' read -r ts issue _slug stage _ms status _rest <<<"$row"
	if [[ "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2} && "$issue" =~ ^#?[0-9]+$ ]]; then
		ts="${ts:0:16}"
		printf '%s UTC · #%s · %s · %s' "${ts/T/ }" "${issue#\#}" "${stage:-$_DASHBOARD_UNKNOWN}" "${status:-$_DASHBOARD_UNKNOWN}"
		return 0
	fi
	printf '%s' "recorded (details in local logs)"
	return 0
}

#######################################
# Summarise a pulse launch-validation failure line: issue number only. The raw
# line can name another (possibly private) repository.
# Arguments:
#   $1 - log line or "none"
#######################################
_dashboard_summarise_launch_failure() {
	local line="$1"
	[[ -n "$line" && "$line" != "$_DASHBOARD_NONE" ]] || { printf '%s' "$_DASHBOARD_NONE"; return 0; }
	if [[ "$line" =~ issue\ \#([0-9]+) ]]; then
		printf 'launch validation failed for #%s' "${BASH_REMATCH[1]}"
		return 0
	fi
	printf '%s' "launch validation failed (details in local logs)"
	return 0
}

#######################################
# Coarse host pressure for public display (no core counts, free memory or
# process counts, which fingerprint the operator's machine).
# Arguments:
#   $1 - load ratio percent (integer or "?")
#   $2 - memory descriptor from _gather_system_resources
#######################################
_dashboard_host_pressure() {
	local load_ratio="$1"
	local sys_memory="$2"
	local cpu_level="$_DASHBOARD_UNKNOWN" mem_level="$_DASHBOARD_UNKNOWN"
	if [[ "$load_ratio" =~ ^[0-9]+$ ]]; then
		if [[ "$load_ratio" -ge 90 ]]; then
			cpu_level="high"
		elif [[ "$load_ratio" -ge 70 ]]; then
			cpu_level="elevated"
		else
			cpu_level="normal"
		fi
	fi
	case "$sys_memory" in
	HIGH*) mem_level="high" ;;
	medium*) mem_level="elevated" ;;
	low*) mem_level="normal" ;;
	esac
	printf 'CPU %s · memory %s' "$cpu_level" "$mem_level"
	return 0
}

_gather_worker_zero_diagnostics() {
	local worker_count="$1"
	local max_workers="$2"
	local assigned_issue_count="$3"
	local total_issue_count="$4"
	local sys_load_ratio="$5"
	local sys_memory="$6"
	local repo_slug="${7:-}"

	if [[ "$worker_count" != "0" ]]; then
		printf '%s' "_Workers are active; zero-worker diagnostics not needed._"
		return 0
	fi

	local metrics_file="${HOME}/.aidevops/logs/headless-runtime-metrics.jsonl"
	local dispatch_stages_file="${HOME}/.aidevops/logs/dispatch-stages.tsv"
	local pulse_log="${LOGFILE:-${HOME}/.aidevops/logs/pulse.log}"
	local last_worker_spawn last_spawn_failure last_stage model_access blocker_hint
	# Scope evidence to this dashboard's repository when known: the logs are
	# shared across every managed repository, including private ones.
	local metrics_scope="" slug_scope=""
	if [[ -n "$repo_slug" ]]; then
		metrics_scope="\"repo_slug\":\"${repo_slug}\""
		slug_scope="$repo_slug"
	fi
	last_worker_spawn=$(_dashboard_latest_match "$metrics_file" '"role":"worker"' "$metrics_scope")
	last_spawn_failure=$(_dashboard_latest_match "$pulse_log" 'Launch validation failed' "$slug_scope")
	last_stage=$(_dashboard_latest_match "$dispatch_stages_file" 'dispatch' "$slug_scope")
	model_access=$(_dashboard_public_model_access "$(_dashboard_provider_auth_summary)")

	blocker_hint="unknown — inspect pulse-current-state-helper.sh --window 15m"
	if [[ "$max_workers" =~ ^[0-9]+$ && "$max_workers" -eq 0 ]]; then
		blocker_hint="max-worker/resource gate: max_workers=0"
	elif [[ "$assigned_issue_count" == "0" && "$total_issue_count" == "0" ]]; then
		blocker_hint="no eligible work visible on dashboard repo"
	elif [[ "$last_spawn_failure" != "$_DASHBOARD_NONE" ]]; then
		blocker_hint="worker launch failure"
	elif [[ "$model_access" == "unavailable" ]]; then
		blocker_hint="auth/model unavailable"
	elif [[ "$sys_load_ratio" =~ ^[0-9]+$ && "$sys_load_ratio" -ge 90 ]]; then
		blocker_hint="resource gate: high CPU/load"
	elif [[ "$sys_memory" == HIGH* ]]; then
		blocker_hint="resource gate: memory pressure"
	fi

	cat <<DIAG
| Signal | Value |
| --- | --- |
| Diagnosis | ${blocker_hint} |
| Model access | ${model_access} |
| Last worker run | $(_dashboard_summarise_worker_spawn "$last_worker_spawn") |
| Last launch failure | $(_dashboard_summarise_launch_failure "$last_spawn_failure") |
| Last dispatch stage | $(_dashboard_summarise_dispatch_stage "$last_stage") |
| Operator detail | \`pulse-current-state-helper.sh --window 15m\` (local) |
DIAG
	return 0
}

#######################################
# Gather live stats for the health issue body.
#
# Collects PR counts, issue counts, active workers, system resources,
# worktree count, max workers, and session count for a single repo.
#
# Arguments:
#   $1 - repo slug
#   $2 - repo path
#   $3 - runner user
# Output: newline-delimited fields:
#   pr_count, prs_md, assigned_issue_count, total_issue_count,
#   workers_md, worker_count, sys_load_ratio, sys_cpu_cores,
#   sys_load_1m, sys_load_5m, sys_memory, sys_procs,
#   wt_count, max_workers, session_count, session_warning
#######################################
# Render an open-PR summary table from gh pr list JSON + REST check status array.
# Outputs a markdown table on stdout, or "_No open PRs_" when the input is empty.
# GH#21799: extracted from _gather_health_stats so the parent stays under the
# 100-line function-complexity gate after the REST migration.
_render_open_pr_table() {
	local pr_json="$1"
	local pr_checks_json="$2"
	local pr_count
	pr_count=$(echo "$pr_json" | jq 'length')
	if [[ "$pr_count" -le 0 ]]; then
		echo "_No open PRs_"
		return 0
	fi

	printf '| # | Title | Branch | Checks | Review | Updated |\n'
	printf '| --- | --- | --- | --- | --- | --- |\n'
	jq -n --argjson prs "$pr_json" --argjson checks "$pr_checks_json" -r '
		($checks | map({(.number | tostring): .status}) | add // {}) as $check_map |
		$prs[] |
		(.number | tostring) as $n |
		"| #\(.number) | \(.title[:60]) | `\(.headRefName)` | \($check_map[$n] // "unknown") | \(if .reviewDecision == null or .reviewDecision == "" then "NONE" else .reviewDecision end) | \(.updatedAt[:16]) |"
	'
	return 0
}

# Use the same read-only classification as Pulse. Scope by repository and
# exact listed head; only render PR numbers, never raw hold text.
_dashboard_runtime_pending_section() {
	local repo="$1" pr_json="$2" numbers="" pr="" head="" notice="" waiting=""
	local budget=20 rc=0 idx=0 count=0 has_more=0 timed_out=0 tmp_dir=""
	local -a prs=() heads=() pids=()
	numbers=$(jq -r '[.[] | select(any(.labels[]?; .name == "hold-for-review"))
		| select((.number | numbers) and (.headRefOid | strings | test("^[0-9a-f]{40}$")))]
		| .[] | [.number, .headRefOid] | @tsv' <<<"$pr_json") || return 0
	[[ -n "$numbers" ]] || return 0
	while IFS=$'\t' read -r pr head; do
		if ((count >= 3)); then
			has_more=1
			break
		fi
		prs+=("$pr")
		heads+=("$head")
		count=$((count + 1))
	done <<<"$numbers"
	tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/stats-runtime-pending.XXXXXX") || return 0
	for ((idx = 0; idx < count; idx++)); do
		pr="${prs[$idx]}"
		(
			local child_rc=0 child_out=""
			child_out=$(timeout_sec "$budget" "${BASH_SOURCE[0]%/*}/full-loop-helper.sh" runtime-pending-notice "$pr" "$repo" 2>/dev/null) || child_rc=$?
			printf '%s' "$child_out" >"${tmp_dir}/${idx}.out"
			printf '%s\n' "$child_rc" >"${tmp_dir}/${idx}.rc"
		) &
		pids+=("$!")
	done
	for ((idx = 0; idx < count; idx++)); do
		wait "${pids[$idx]}" 2>/dev/null || true
	done
	for ((idx = 0; idx < count; idx++)); do
		pr="${prs[$idx]}"
		head="${heads[$idx]}"
		rc=$(cat "${tmp_dir}/${idx}.rc" 2>/dev/null || echo "1")
		if [[ "$rc" == "124" ]]; then
			timed_out=1
			printf '\n_Held PR classification timed out in this refresh._\n'
			break
		fi
		[[ "$rc" == "0" ]] || continue
		notice=$(cat "${tmp_dir}/${idx}.out" 2>/dev/null || true)
		if jq -e --arg repo "$repo" --arg head "$head" --argjson pr "$pr" \
			'.repo == $repo and .head == $head and .pr == $pr and .level == "runtime-pending" and .verifier != "worker-eligible"' \
			<<<"$notice" >/dev/null 2>&1; then
			waiting="${waiting}${waiting:+, }#${pr}"
		fi
	done
	rm -rf "$tmp_dir"
	if ((has_more == 1 && timed_out == 0)); then
		printf '\n_Additional held PRs were not classified in this refresh._\n'
	fi
	[[ -z "$waiting" ]] || printf '\n**Waiting for interactive runtime verification:** %s\n' "$waiting"
	return 0
}

_gather_health_stats() {
	local repo_slug="$1"
	local repo_path="$2"
	local runner_user="$3"

	# Open PRs — limit 100 for accurate count + table display.
	# GH#21799: drop GraphQL statusCheckRollup; fetch headRefOid + resolve
	# PASS/FAIL/PENDING via REST check-suites (separate budget pool).
	local pr_json
	pr_json=$(gh pr list --repo "$repo_slug" --state open \
		--json number,title,headRefName,headRefOid,updatedAt,reviewDecision,labels \
		--limit 100 2>/dev/null) || pr_json="[]"
	local pr_count
	pr_count=$(echo "$pr_json" | jq 'length')

	# Enrich with REST check status (only when there are PRs to check).
	local pr_checks_json="[]"
	if [[ "$pr_count" -gt 0 ]]; then
		pr_checks_json=$(gh_pr_check_status_rest_batch "$repo_slug" "$pr_json" 2>/dev/null) || pr_checks_json="[]"
		[[ -n "$pr_checks_json" && "$pr_checks_json" != "null" ]] || pr_checks_json="[]"
	fi

	# Open issues — assigned to this runner (actionable) vs total.
	local assigned_issue_count
	assigned_issue_count=$(gh_issue_list --repo "$repo_slug" --state open \
		--assignee "$runner_user" --limit 500 \
		--json number --jq 'length' 2>/dev/null || echo "0")
	local total_issue_count
	total_issue_count=$(gh_issue_list --repo "$repo_slug" --state open \
		--limit 500 \
		--json number,labels --jq '[.[] | select(.labels | map(.name) | (index("supervisor") or index("contributor") or index("persistent") or index("quality-review")) | not)] | length' 2>/dev/null || echo "0")

	# Active headless workers — parse NUL-delimited output from _scan_active_workers.
	local workers_md="" worker_count=0
	{
		local _worker_fields=()
		while IFS= read -r -d '' _wf; do
			_worker_fields+=("$_wf")
		done < <(_scan_active_workers "$repo_path")
		workers_md="${_worker_fields[0]:-_No active workers_}"
		worker_count="${_worker_fields[1]:-0}"
	}

	# System resources
	local sys_raw sys_load_ratio sys_cpu_cores sys_load_1m sys_load_5m sys_memory sys_procs
	sys_raw=$(_gather_system_resources)
	IFS='|' read -r sys_load_ratio sys_cpu_cores sys_load_1m sys_load_5m sys_memory sys_procs <<<"$sys_raw"

	# Worktree count for this repo
	local wt_count=0
	if [[ -d "${repo_path}/.git" ]]; then
		wt_count=$(git -C "$repo_path" worktree list 2>/dev/null | wc -l | tr -d ' ')
	fi

	# Max workers — validate as integer.
	local max_workers="?"
	local max_workers_file="${HOME}/.aidevops/logs/pulse-max-workers"
	if [[ -f "$max_workers_file" ]]; then
		max_workers=$(cat "$max_workers_file" 2>/dev/null || echo "?")
		[[ "$max_workers" =~ ^[0-9]+$ ]] || max_workers="?"
	fi

	# Interactive session count (t1398)
	local session_count
	session_count=$(check_session_count)
	local session_warning=""
	if [[ "$session_count" -gt "$SESSION_COUNT_WARN" ]]; then
		session_warning=" **WARNING: exceeds threshold of ${SESSION_COUNT_WARN}**"
		echo "[stats] Session warning: $session_count interactive sessions open (threshold: $SESSION_COUNT_WARN)" >>"$LOGFILE"
	fi

	# PRs table — REST-derived check status by PR number (GH#21799).
	local prs_md
	prs_md=$(_render_open_pr_table "$pr_json" "$pr_checks_json"; _dashboard_runtime_pending_section "$repo_slug" "$pr_json")
	local worker_zero_diagnostics_md
	worker_zero_diagnostics_md=$(_gather_worker_zero_diagnostics \
		"$worker_count" "$max_workers" "$assigned_issue_count" "$total_issue_count" \
		"$sys_load_ratio" "$sys_memory" "$repo_slug")

	# Output all stats as NUL-delimited fields.
	printf '%s\0' \
		"$pr_count" \
		"$prs_md" \
		"$assigned_issue_count" \
		"$total_issue_count" \
		"$workers_md" \
		"$worker_count" \
		"$sys_load_ratio" \
		"$sys_cpu_cores" \
		"$sys_load_1m" \
		"$sys_load_5m" \
		"$sys_memory" \
		"$sys_procs" \
		"$wt_count" \
		"$max_workers" \
		"$session_count" \
		"$session_warning" \
		"$worker_zero_diagnostics_md"
	return 0
}

#######################################
# Format the Worker Success Rate section markdown.
#
# Arguments:
#   $1 - rate_24h   (display string: "X% (M/T)" or "—")
#   $2 - rate_7d    (display string: "X% (M/T)" or "—")
#   $3 - total_24h  (numeric total run count for 24h window)
#   $4 - total_7d   (numeric total run count for 7d window)
# Output: markdown block to stdout
#######################################
_format_worker_rate_section() {
	local rate_24h="$1"
	local rate_7d="$2"
	local total_24h="$3"
	local total_7d="$4"
	printf '| Window | Success Rate |\n| --- | --- |\n| 24h | %s |\n| 7d | %s |\n\n<!-- worker-success-rate: 24h_total=%s 7d_total=%s -->' \
		"$rate_24h" "$rate_7d" "$total_24h" "$total_7d"
	return 0
}

#######################################
# Count merged and closed-unmerged worker PRs across pulse repos via batched
# GraphQL search issueCount aliases. Uses GraphQL quota instead of serial
# per-repo REST Search calls (30 req/min limit) to avoid rate-limit storms.
#
# Arguments:
#   $1 - runner_login
#   $2 - window_start (ISO8601 UTC)
#   $3 - newline-delimited repo slugs
# Output: "<merged_count>\t<closed_unmerged_count>" to stdout
#######################################
_worker_success_rates_graphql_counts() {
	local runner_login="$1"
	local window_start="$2"
	local slugs="$3"
	RUNNER_LOGIN="$runner_login" WINDOW_START="$window_start" SLUGS="$slugs" \
		python3 - 2>/dev/null <<'PY'
import json
import os
import re
import subprocess
import sys

login = os.environ["RUNNER_LOGIN"].strip()
window_start = os.environ["WINDOW_START"].strip()
slug_re = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
login_re = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$")
if not login_re.match(login):
    sys.exit(1)

slugs = []
seen = set()
for raw in os.environ.get("SLUGS", "").splitlines():
    slug = raw.strip()
    if slug and slug_re.match(slug) and slug not in seen:
        seen.add(slug)
        slugs.append(slug)

if not slugs:
    print("0\t0")
    sys.exit(0)

merged_base = f'is:pr author:{login} label:"origin:worker" is:merged created:>{window_start}'
unmerged_base = f'is:pr author:{login} label:"origin:worker" is:closed is:unmerged created:>{window_start}'
max_query_len = 240

# Keep exact repo: qualifiers for small registries; collapse large fleets (>8
# repos) to unique user:<owner> qualifiers so total GitHub Search aliases stay
# well under the 30/min secondary search rate limit.
if len(slugs) <= 8:
    scope_terms = [f"repo:{slug}" for slug in slugs]
else:
    owners = sorted({slug.split("/", 1)[0] for slug in slugs})
    scope_terms = [f"user:{owner}" for owner in owners]

groups, current, current_len = [], [], len(unmerged_base)
for term in scope_terms:
    piece = f" {term}"
    if current and current_len + len(piece) > max_query_len:
        groups.append(current)
        current, current_len = [term], len(unmerged_base) + len(piece)
    else:
        current.append(term)
        current_len += len(piece)
if current:
    groups.append(current)

merged_total = 0
unmerged_total = 0
for start in range(0, len(groups), 4):
    batch = groups[start : start + 4]
    var_defs, fields, variables = [], [], {}
    for idx, group in enumerate(batch):
        scope_clause = " ".join(group)
        mk, uk = f"m{idx}", f"u{idx}"
        var_defs.extend((f"${mk}: String!", f"${uk}: String!"))
        fields.append(f"{mk}: search(query: ${mk}, type: ISSUE, first: 1) {{ issueCount }}")
        fields.append(f"{uk}: search(query: ${uk}, type: ISSUE, first: 1) {{ issueCount }}")
        variables[mk] = f"{merged_base} {scope_clause}"
        variables[uk] = f"{unmerged_base} {scope_clause}"
    payload = {
        "query": f"query({', '.join(var_defs)}) {{ {' '.join(fields)} }}",
        "variables": variables,
    }
    proc = subprocess.run(
        ["gh", "api", "graphql", "--input", "-"],
        input=json.dumps(payload), capture_output=True, text=True, check=False,
    )
    if proc.returncode != 0:
        sys.exit(1)
    try:
        response = json.loads(proc.stdout)
    except ValueError:
        sys.exit(1)
    data = response.get("data")
    if response.get("errors") or not isinstance(data, dict):
        sys.exit(1)
    for idx in range(len(batch)):
        m_val = data.get(f"m{idx}", {}).get("issueCount")
        u_val = data.get(f"u{idx}", {}).get("issueCount")
        if not isinstance(m_val, int) or not isinstance(u_val, int):
            sys.exit(1)
        merged_total += m_val
        unmerged_total += u_val

print(f"{merged_total}\t{unmerged_total}")
PY
	return $?
}

#######################################
# Compute worker success rates for a given time window.
#
# Arguments:
#   $1 - runner_login  (GitHub username of the runner)
#   $2 - window_hours  (look-back window in hours, e.g. 24 or 168)
# Output: "<merged_count>\t<total_count>\t<rate_display>" to stdout
#######################################
_compute_worker_success_rates() {
	local runner_login="$1"
	local window_hours="$2"
	local _iso_fmt="%Y-%m-%dT%H:%M:%SZ"
	local window_epoch window_start
	if [[ "$(uname)" == "Darwin" ]]; then
		window_epoch=$(date -u -v-"${window_hours}"H +"%s")
		window_start=$(date -u -v-"${window_hours}"H +"$_iso_fmt")
	else
		window_epoch=$(date -u -d "${window_hours} hours ago" +"%s")
		window_start=$(date -u -d "${window_hours} hours ago" +"$_iso_fmt")
	fi
	local merged_count=0 closed_unmerged_count=0 killed_count=0
	local repos_file="${HOME}/.config/aidevops/repos.json"
	if [[ -f "$repos_file" ]]; then
		local slugs="" pr_counts=""
		slugs=$(jq -r '.initialized_repos[] | select(.maintenance != false and .pulse == true and (.local_only != true)) | .slug' "$repos_file" 2>/dev/null) || slugs=""
		if [[ -n "$slugs" ]]; then
			pr_counts=$(_worker_success_rates_graphql_counts "$runner_login" "$window_start" "$slugs") || return 1
			IFS=$'\t' read -r merged_count closed_unmerged_count <<<"$pr_counts"
			merged_count="${merged_count:-0}"
			closed_unmerged_count="${closed_unmerged_count:-0}"
		fi
	fi
	local metrics_file="${HOME}/.aidevops/logs/headless-runtime-metrics.jsonl"
	if [[ -f "$metrics_file" ]]; then
		killed_count=$(METRICS_PATH="$metrics_file" EPOCH="$window_epoch" \
			python3 - 2>/dev/null <<'PY'
import json, os
metrics_path = os.environ["METRICS_PATH"]
epoch = int(os.environ["EPOCH"])
count = 0
with open(metrics_path) as f:
    for line in f:
        try:
            d = json.loads(line)
            if d.get("ts", 0) >= epoch and d.get("exit_code") == 124:
                count += 1
        except Exception:
            pass
print(count)
PY
		)
		killed_count="${killed_count:-0}"
	fi
	local total_count=$(( merged_count + closed_unmerged_count + killed_count ))
	local rate_display
	if [[ "$total_count" -lt 5 ]]; then
		rate_display="—"
	else
		local rate_int=$(( 100 * merged_count / total_count ))
		rate_display="${rate_int}% (${merged_count}/${total_count})"
	fi
	printf '%d\t%d\t%s\n' "$merged_count" "$total_count" "$rate_display"
	return 0
}

# Worker success rates are cross-repository data. Compute them once per stats
# cycle instead of repeating the same repository-wide GitHub queries while
# rendering every dashboard. The stats-wrapper scheduler runs hourly, so retain
# a sample for at most two scheduler intervals. A timed-out refresh leaves the
# last good cache in place only while its sample time remains trustworthy;
# otherwise rendering marks the rates unavailable rather than current.
WORKER_SUCCESS_RATES_CACHE_MAX_AGE_SECONDS="${WORKER_SUCCESS_RATES_CACHE_MAX_AGE_SECONDS:-7200}"
_worker_success_rates_cache_file() {
	local runner_user="$1" runner_safe
	if [[ -n "${WORKER_SUCCESS_RATES_CACHE_FILE:-}" ]]; then
		printf '%s\n' "$WORKER_SUCCESS_RATES_CACHE_FILE"
		return 0
	fi
	runner_safe=$(_sanitize_runner_identity_for_cache "$runner_user")
	printf '%s/.aidevops/logs/worker-success-rates-%s.json\n' "$HOME" "$runner_safe"
	return 0
}

_refresh_worker_success_rates_cache() {
	local runner_user="$1"
	local cache_file
	cache_file=$(_worker_success_rates_cache_file "$runner_user")
	local cache_dir="${cache_file%/*}" cache_tmp sr24h_raw sr7d_raw

	mkdir -p "$cache_dir" || return 1
	sr24h_raw=$(_compute_worker_success_rates "$runner_user" "24") || return $?
	sr7d_raw=$(_compute_worker_success_rates "$runner_user" "168") || return $?
	cache_tmp=$(mktemp "${cache_file}.XXXXXX") || return 1
	jq -n \
		--arg rate24 "$(printf '%s' "$sr24h_raw" | cut -f3)" \
		--arg total24 "$(printf '%s' "$sr24h_raw" | cut -f2)" \
		--arg rate7 "$(printf '%s' "$sr7d_raw" | cut -f3)" \
		--arg total7 "$(printf '%s' "$sr7d_raw" | cut -f2)" \
		--arg refreshed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
		'{rate24:$rate24,total24:$total24,rate7:$rate7,total7:$total7,refreshed_at:$refreshed_at}' \
		>"$cache_tmp" || {
		rm -f "$cache_tmp"
		return 1
	}
	mv "$cache_tmp" "$cache_file"
	return 0
}

_read_worker_success_rates_cache() {
	local runner_user="$1" cache_file refreshed_at refreshed_epoch now_epoch cache_age cache_max_age
	cache_file=$(_worker_success_rates_cache_file "$runner_user")
	cache_max_age="$WORKER_SUCCESS_RATES_CACHE_MAX_AGE_SECONDS"
	[[ "$cache_max_age" =~ ^[0-9]+$ ]] || cache_max_age=7200
	if [[ -f "$cache_file" ]] && jq -e '
		def is_string: type == "string";
		(.rate24 | is_string) and (.total24 | test("^[0-9]+$")) and
		(.rate7 | is_string) and (.total7 | test("^[0-9]+$")) and
		(.refreshed_at | is_string and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
	' "$cache_file" >/dev/null 2>&1; then
		refreshed_at=$(jq -r '.refreshed_at' "$cache_file")
		if [[ "$OSTYPE" == darwin* ]]; then
			refreshed_epoch=$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$refreshed_at" +%s 2>/dev/null)
		else
			refreshed_epoch=$(date -u -d "$refreshed_at" +%s 2>/dev/null)
		fi
		now_epoch=$(date -u +%s)
		if [[ "$refreshed_epoch" =~ ^[0-9]+$ ]] && [[ "$now_epoch" =~ ^[0-9]+$ ]]; then
			cache_age=$((now_epoch - refreshed_epoch))
			if [[ "$cache_age" -ge 0 && "$cache_age" -le "$cache_max_age" ]]; then
				jq -r '[.rate24,.total24,.rate7,.total7] | @tsv' "$cache_file"
				return 0
			fi
		fi
	fi
	printf '%s\t%s\t%s\t%s\n' '—' '0' '—' '0'
	return 0
}

#######################################
# Build the health issue body markdown.
#
# Arguments: 34 positional parameters (see inline locals below)
# Output: body markdown to stdout
#######################################
_build_health_issue_body() {
	local now_iso="$1"
	local role_display="$2"
	local runner_user="$3"
	local repo_slug="$4"
	local pr_count="$5"
	local assigned_issue_count="$6"
	local total_issue_count="$7"
	local worker_count="$8"
	local max_workers="$9"
	local wt_count="${10}"
	local session_count="${11}"
	local session_warning="${12}"
	local prs_md="${13}" workers_md="${14}"
	local person_stats_md="${15}" cross_repo_person_stats_md="${16}"
	local session_time_md="${17}" cross_repo_session_time_md="${18}"
	local activity_md="${19}" cross_repo_md="${20}"
	local sys_load_ratio="${21}" sys_cpu_cores="${22}" sys_load_1m="${23}" sys_load_5m="${24}"
	local sys_memory="${25}" sys_procs="${26}" runner_role="${27}"
	local worker_success_rate_24h="${28}" worker_success_rate_7d="${29}" worker_total_runs_24h="${30}" worker_total_runs_7d="${31}"
	local worker_zero_diagnostics_md="${32}"
	local canonical_identity="${33:-$runner_user}" identity_aliases="${34:-$runner_user}"
	# Identity aliases drive dedup only. They can include local OS account
	# names, so they never appear in the public body (GH#32730). Host detail
	# (cores, raw load, free memory, process count) is reduced to a coarse
	# pressure level for the same reason.
	: "$identity_aliases" "$sys_cpu_cores" "$sys_load_1m" "$sys_load_5m" "$sys_procs"
	local operator_display="\`${runner_user}\`"
	[[ "$canonical_identity" != "$runner_user" ]] && operator_display="${operator_display} (canonical operator: \`${canonical_identity}\`)"
	local host_pressure; host_pressure=$(_dashboard_host_pressure "$sys_load_ratio" "$sys_memory")
	local worker_section_md="$worker_zero_diagnostics_md" worker_section_title="Worker Dispatch Diagnostics"
	if [[ "$worker_count" =~ ^[1-9][0-9]*$ ]]; then
		worker_section_md="$workers_md"
		worker_section_title="Active Workers"
	fi
	local rate_section_md=""
	if [[ "$worker_success_rate_24h" != "—" || "$worker_success_rate_7d" != "—" ]]; then
		rate_section_md=$(_format_worker_rate_section "$worker_success_rate_24h" "$worker_success_rate_7d" "$worker_total_runs_24h" "$worker_total_runs_7d")
	fi
	local optional_sections aged_holds_md="" aged_checkpoints_md=""
	if [[ "$runner_role" == "supervisor" ]]; then
		aged_holds_md=$(_health_aged_hold_section "$repo_slug" 2>/dev/null) || aged_holds_md=""
		aged_checkpoints_md=$(_health_aged_checkpoint_section "$repo_slug" 2>/dev/null) || aged_checkpoints_md=""
	fi
	optional_sections=$(_build_health_optional_sections "$runner_user" \
		"$worker_section_title" "$worker_section_md" "$rate_section_md" \
		"$person_stats_md" "$cross_repo_person_stats_md" \
		"$session_time_md" "$cross_repo_session_time_md" \
		"$activity_md" "$cross_repo_md" "$aged_holds_md" "$aged_checkpoints_md")

	cat <<BODY
## Queue Health Dashboard

_Automated status for one aidevops ${runner_role} operating on this repository: queue, local workers and recent activity. This issue is a status surface, not a task._

**Last pulse**: \`${now_iso}\`
**${role_display}**: ${operator_display}
**Repo**: \`${repo_slug}\`

<!-- aidevops:dashboard-freshness -->
last_refresh: ${now_iso}

### Summary

| Metric | Count |
| --- | --- |
| Open PRs | ${pr_count} |
| Assigned Issues | ${assigned_issue_count} |
| Total Issues | ${total_issue_count} |
| Active Workers | ${worker_count} |
| Max Workers | ${max_workers} |
| Worktrees | ${wt_count} |
| Interactive Sessions | ${session_count}${session_warning} |
| Host pressure | ${host_pressure} |

### Open PRs (repository-wide)

${prs_md}
${optional_sections}

---
_Auto-updated by the ${runner_role} stats process. Sections without data this cycle are omitted. Do not edit manually._
BODY
	return 0
}

#######################################
# Render the optional dashboard sections in display order, omitting any whose
# content is empty or a placeholder.
# Arguments:
#   $1 - runner user (section titles)
#   $2/$3 - worker section title / markdown
#   $4 - worker success-rate markdown (empty when the sample is too small)
#   $5/$6 - GitHub activity (this project / all projects)
#   $7/$8 - AI session time (this project / all projects)
#   $9/$10 - commit activity (this project / all projects)
#   $11 - aged hold-for-review decisions (optional)
#   $12 - aged blocked checkpoints (optional)
#######################################
_build_health_optional_sections() {
	local runner_user="$1"
	local worker_title="$2" worker_md="$3" rate_md="$4"
	local person_md="$5" cross_person_md="$6"
	local session_md="$7" cross_session_md="$8"
	local activity_md="$9" cross_activity_md="${10}" aged_holds_md="${11:-}" aged_checkpoints_md="${12:-}"

	_dashboard_optional_section "$worker_title" "$worker_md"
	_dashboard_optional_section "Maintainer decisions waiting" "$aged_holds_md"
	_dashboard_optional_section "Blocked draft checkpoints waiting" "$aged_checkpoints_md"
	_dashboard_optional_section "Worker Success Rate" "$rate_md"
	_dashboard_optional_section "GitHub activity on this project (last 30 days)" "$person_md"
	_dashboard_optional_section "GitHub activity on all projects (last 30 days)" "$cross_person_md"
	_dashboard_optional_section "Work with AI sessions on this project (${runner_user})" "$session_md"
	_dashboard_optional_section "Work with AI sessions on all projects (${runner_user})" "$cross_session_md"
	_dashboard_optional_section "Commits to this project (last 30 days)" "$activity_md"
	_dashboard_optional_section "Commits to all projects (last 30 days)" "$cross_activity_md"
	return 0
}

#######################################
# Return success when a dashboard section carries data rather than a
# single-line italic placeholder such as "_Session data unavailable._".
# Arguments:
#   $1 - section markdown
#######################################
_dashboard_section_has_data() {
	local section_md="$1"
	local trimmed="${section_md#"${section_md%%[![:space:]]*}"}"
	trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
	[[ -n "$trimmed" ]] || return 1
	if [[ "$trimmed" != *$'\n'* && "$trimmed" == _*_ ]]; then
		return 1
	fi
	return 0
}

#######################################
# Render "### title" plus content, or nothing when the content is a
# placeholder. Output starts with a blank line so sections concatenate.
# Arguments:
#   $1 - section title
#   $2 - section markdown
#######################################
_dashboard_optional_section() {
	local title="$1"
	local section_md="$2"
	_dashboard_section_has_data "$section_md" || return 0
	printf '\n\n### %s\n\n%s' "$title" "$section_md"
	return 0
}

#######################################
# Update the health issue title if the stats have changed.
#
# Arguments:
#   $1 - health_issue_number
#   $2 - repo_slug
#   $3 - runner_prefix
#   $4 - pr_count
#   $5 - assigned_issue_count
#   $6 - worker_count
#   $7 - snapshot timestamp (ISO8601 UTC)
#######################################
_update_health_issue_title() {
	local health_issue_number="$1"
	local repo_slug="$2"
	local runner_prefix="$3"
	local pr_count="$4"
	local assigned_issue_count="$5"
	local worker_count="$6"
	local snapshot_iso="$7"

	local pr_label="open PRs"
	[[ "${pr_count:-0}" -eq 1 ]] && pr_label="open PR"
	local issue_label="issues assigned"
	[[ "${assigned_issue_count:-0}" -eq 1 ]] && issue_label="issue assigned"
	local worker_label="local workers"
	[[ "${worker_count:-0}" -eq 1 ]] && worker_label="local worker"

	local title_parts="${pr_count} ${pr_label}, ${assigned_issue_count} ${issue_label}, ${worker_count} ${worker_label}"
	local title_time="${snapshot_iso%:*}"
	title_time="${title_time/T/ }"
	if [[ ! "$title_time" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]][0-9]{2}:[0-9]{2}$ ]]; then
		title_time=$(date -u +"%Y-%m-%d %H:%M")
	fi
	local title_stats="${runner_prefix} ${title_parts}"
	local health_title="${title_stats} — changed ${title_time} UTC"

	local current_title=""
	local view_output
	view_output=$(gh_issue_view "$health_issue_number" --repo "$repo_slug" --json title --jq '.title' 2>&1)
	local view_exit_code=$?
	if [[ $view_exit_code -eq 0 ]]; then
		current_title="$view_output"
	else
		echo "[stats] Health issue: failed to view title for #${health_issue_number}: ${view_output}" >>"$LOGFILE"
	fi

	local current_stats="${current_title%% — changed *}"
	current_stats="${current_stats% at [0-9][0-9]:[0-9][0-9] UTC}"
	if [[ "$current_stats" != "$title_stats" ]]; then
		local title_edit_stderr
		title_edit_stderr=$(gh_issue_edit_safe "$health_issue_number" --repo "$repo_slug" --title "$health_title" 2>&1 >/dev/null)
		local title_edit_exit_code=$?
		if [[ $title_edit_exit_code -ne 0 ]]; then
			echo "[stats] Health issue: failed to update title for #${health_issue_number}: ${title_edit_stderr}" >>"$LOGFILE"
		fi
	fi

	return 0
}

#######################################
# Return a fair share of the remaining per-repository deadline for one optional
# section. A bounded repository child exports AIDEVOPS_GH_DEADLINE_EPOCH; direct
# callers without it retain the configured per-section ceiling.
#
# Arguments:
#   $1 - number of optional sections still to gather
# Output: timeout seconds (0 means publish unavailable evidence immediately)
#######################################
_stats_health_optional_section_timeout() {
	local sections_remaining="$1" configured_timeout now deadline reserve available timeout
	configured_timeout=$(_stats_seconds "$STATS_HEALTH_ACTIVITY_TIMEOUT" 60)
	[[ "$sections_remaining" =~ ^[1-9][0-9]*$ ]] || sections_remaining=1
	[[ "${AIDEVOPS_GH_DEADLINE_EPOCH:-}" =~ ^[0-9]{1,11}$ ]] || {
		printf '%s\n' "$configured_timeout"
		return 0
	}
	now=$(date +%s)
	deadline=$((10#$AIDEVOPS_GH_DEADLINE_EPOCH))
	reserve=$(_stats_seconds "$STATS_HEALTH_PUBLICATION_RESERVE_SECONDS" 10)
	available=$((deadline - now - reserve))
	if [[ "$available" -le 0 ]]; then
		printf '%s\n' 0
		return 0
	fi
	timeout=$((available / sections_remaining))
	[[ "$timeout" -le "$configured_timeout" ]] || timeout="$configured_timeout"
	printf '%s\n' "$timeout"
	return 0
}

#######################################
# Gather commit activity markdown for a single repo.
#
# Arguments:
#   $1 - repo path
#   $2 - slug_safe (slug with / replaced by -)
# Output: activity_md to stdout
#######################################
_gather_activity_stats_for_repo() {
	local repo_path="$1"
	local activity_helper="${HOME}/.aidevops/agents/scripts/contributor-activity-helper.sh" timeout
	timeout=$(_stats_health_optional_section_timeout 2)
	[[ "$timeout" -gt 0 ]] || {
		echo "_Activity data unavailable — publication time reserved._"
		return 0
	}
	if [[ -x "$activity_helper" ]]; then
		timeout_sec "$timeout" bash "$activity_helper" summary "$repo_path" --period month --format markdown || echo "_Activity data unavailable._"
	else
		echo "_Activity helper not installed._"
	fi
	return 0
}

#######################################
# Gather session-time markdown for a single repo.
#
# Arguments:
#   $1 - repo path
# Output: session_time_md to stdout
#######################################
_gather_session_time_for_repo() {
	local repo_path="$1"
	local activity_helper="${HOME}/.aidevops/agents/scripts/contributor-activity-helper.sh" timeout
	timeout=$(_stats_health_optional_section_timeout 1)
	[[ "$timeout" -gt 0 ]] || {
		echo "_Session data unavailable — publication time reserved._"
		return 0
	}
	if [[ -x "$activity_helper" ]]; then
		timeout_sec "$timeout" bash "$activity_helper" session-time "$repo_path" --period all --format markdown || echo "_Session data unavailable._"
	else
		echo "_Activity helper not installed._"
	fi
	return 0
}

#######################################
# Read person-stats from the hourly cache for a repo.
#
# Arguments:
#   $1 - slug_safe (slug with / replaced by -)
# Output: person_stats_md to stdout
#######################################
_read_person_stats_cache() {
	local slug_safe="$1"
	local ps_cache="${PERSON_STATS_CACHE_DIR}/person-stats-cache-${slug_safe}.md"
	if [[ -f "$ps_cache" ]]; then
		local contributor issues prs merged commented remainder
		local data_rows=0
		local all_zero=true
		while IFS='|' read -r remainder contributor issues prs merged commented remainder; do
			issues="${issues//[[:space:]]/}"
			prs="${prs//[[:space:]]/}"
			merged="${merged//[[:space:]]/}"
			commented="${commented//[[:space:]]/}"
			if [[ "$issues" =~ ^[0-9]+$ && "$prs" =~ ^[0-9]+$ && "$merged" =~ ^[0-9]+$ && "$commented" =~ ^[0-9]+$ ]]; then
				data_rows=$((data_rows + 1))
				if [[ $((issues + prs + merged + commented)) -ne 0 ]]; then
					all_zero=false
				fi
			fi
		done <"$ps_cache"
		if [[ "$data_rows" -gt 0 && "$all_zero" == "true" ]]; then
			echo "_GitHub activity unavailable — cached all-zero data predates collection-status diagnostics; refresh pending._"
		else
			cat "$ps_cache"
		fi
	else
		echo "_Person stats not yet cached._"
	fi
	return 0
}

#######################################
# Gather all stats and assemble the health issue body markdown.
#
# Arguments:
#   $1  - repo_slug
#   $2  - repo_path
#   $3  - runner_user
#   $4  - slug_safe
#   $5  - now_iso
#   $6  - role_display
#   $7  - runner_role
#   $8  - cross_repo_md
#   $9  - cross_repo_session_time_md
#   $10 - cross_repo_person_stats_md
#   $11 - canonical identity
#   $12 - identity aliases (newline-delimited)
# Output: body markdown to stdout
#######################################
_assemble_health_issue_body() {
	local repo_slug="$1"
	local repo_path="$2"
	local runner_user="$3"
	local slug_safe="$4"
	local now_iso="$5"
	local role_display="$6"
	local runner_role="$7"
	local cross_repo_md="$8"
	local cross_repo_session_time_md="$9"
	local cross_repo_person_stats_md="${10}"
	local canonical_identity="${11:-$runner_user}"
	local identity_aliases="${12:-$runner_user}"

	# Gather live stats via temp file (avoids subshell variable loss)
	local stats_tmp
	stats_tmp=$(mktemp)
	_gather_health_stats "$repo_slug" "$repo_path" "$runner_user" >"$stats_tmp"

	local pr_count prs_md assigned_issue_count total_issue_count
	local workers_md worker_count sys_load_ratio sys_cpu_cores
	local sys_load_1m sys_load_5m sys_memory sys_procs
	local wt_count max_workers session_count session_warning worker_zero_diagnostics_md
	local stats_field
	local -a stats_fields=()
	while IFS= read -r -d '' stats_field; do
		stats_fields+=("$stats_field")
	done <"$stats_tmp"

	pr_count="${stats_fields[0]:-0}"
	prs_md="${stats_fields[1]:-_No open PRs_}"
	assigned_issue_count="${stats_fields[2]:-0}"
	total_issue_count="${stats_fields[3]:-0}"
	workers_md="${stats_fields[4]:-_No active workers_}"
	worker_count="${stats_fields[5]:-0}"
	sys_load_ratio="${stats_fields[6]:-0}"
	sys_cpu_cores="${stats_fields[7]:-0}"
	sys_load_1m="${stats_fields[8]:-0.00}"
	sys_load_5m="${stats_fields[9]:-0.00}"
	sys_memory="${stats_fields[10]:-unknown}"
	sys_procs="${stats_fields[11]:-0}"
	wt_count="${stats_fields[12]:-0}"
	max_workers="${stats_fields[13]:-?}"
	session_count="${stats_fields[14]:-0}"
	session_warning="${stats_fields[15]:-}"
	worker_zero_diagnostics_md="${stats_fields[16]:-_Workers are active; zero-worker diagnostics not needed._}"
	rm -f "$stats_tmp"

	local activity_md session_time_md person_stats_md
	activity_md=$(_gather_activity_stats_for_repo "$repo_path" "$slug_safe")
	session_time_md=$(_gather_session_time_for_repo "$repo_path")
	person_stats_md=$(_read_person_stats_cache "$slug_safe")

	local worker_success_rate_24h worker_total_runs_24h
	local worker_success_rate_7d worker_total_runs_7d
	IFS=$'\t' read -r worker_success_rate_24h worker_total_runs_24h \
		worker_success_rate_7d worker_total_runs_7d < <(_read_worker_success_rates_cache "$runner_user")

	_build_health_issue_body \
		"$now_iso" "$role_display" "$runner_user" "$repo_slug" \
		"$pr_count" "$assigned_issue_count" "$total_issue_count" \
		"$worker_count" "$max_workers" "$wt_count" \
		"$session_count" "$session_warning" \
		"$prs_md" "$workers_md" \
		"$person_stats_md" "$cross_repo_person_stats_md" \
		"$session_time_md" "$cross_repo_session_time_md" \
		"$activity_md" "$cross_repo_md" \
		"$sys_load_ratio" "$sys_cpu_cores" "$sys_load_1m" "$sys_load_5m" \
		"$sys_memory" "$sys_procs" "$runner_role" \
		"$worker_success_rate_24h" "$worker_success_rate_7d" \
		"$worker_total_runs_24h" "$worker_total_runs_7d" \
		"$worker_zero_diagnostics_md" "$canonical_identity" "$identity_aliases"
	return 0
}

#######################################
# Extract headline counts from a rendered health issue body.
#
# Arguments:
#   $1 - body (multiline markdown string)
# Output: "pr_count|assigned_issue_count|worker_count"
#######################################
_extract_body_counts() {
	local body="$1"

	local pr_count=0
	local assigned_issue_count=0
	local worker_count=0

	local body_line
	while IFS= read -r body_line; do
		if [[ "$body_line" =~ ^\|\ Open\ PRs\ \|\ ([0-9]+)\ \|$ ]]; then
			pr_count="${BASH_REMATCH[1]}"
		elif [[ "$body_line" =~ ^\|\ Assigned\ Issues\ \|\ ([0-9]+)\ \|$ ]]; then
			assigned_issue_count="${BASH_REMATCH[1]}"
		elif [[ "$body_line" =~ ^\|\ Active\ Workers\ \|\ ([0-9]+)\ \|$ ]]; then
			worker_count="${BASH_REMATCH[1]}"
		fi
	done <<<"$body"

	printf '%s|%s|%s' "$pr_count" "$assigned_issue_count" "$worker_count"
	return 0
}

#######################################
# Order pulse repo entries by cache staleness (missing/oldest first) so large
# multi-repo hosts converge across bounded per-cycle batches without stalling.
#
# Arguments:
#   $1 - newline-delimited "slug|path" entries
#   $2 - cache directory
#   $3 - freshness interval in seconds
# Output: "slug|path|stale_flag" lines sorted stalest-first (stale_flag: 1|0)
#######################################
_person_stats_order_repos_by_staleness() {
	local repo_entries="$1"
	local cache_dir="$2"
	local interval="$3"
	[[ -n "$repo_entries" ]] || return 0
	python3 -c '
import os, sys, time
cache_dir, interval = sys.argv[1], int(sys.argv[2])
now = time.time()
rows = []
for raw in sys.stdin:
    line = raw.rstrip("\r\n")
    if "|" not in line:
        continue
    slug, path = line.split("|", 1)
    if not slug:
        continue
    safe = slug.replace("/", "-")
    md_path = os.path.join(cache_dir, f"person-stats-cache-{safe}.md")
    attempt_path = os.path.join(cache_dir, f".person-stats-attempt-{safe}")
    mtime = 0.0
    for candidate in (md_path, attempt_path):
        try:
            st = os.path.getmtime(candidate)
            if st > mtime:
                mtime = st
        except OSError:
            pass
    stale = 1 if (interval <= 0 or mtime == 0.0 or (now - mtime) >= interval) else 0
    rows.append((mtime, slug, path, stale))
rows.sort(key=lambda item: (item[0], item[1]))
for _, slug, path, stale in rows:
    print(f"{slug}|{path}|{stale}")
' "$cache_dir" "$interval" <<<"$repo_entries" 2>/dev/null ||
		while IFS='|' read -r _s _p; do
			[[ -n "$_s" ]] && printf '%s|%s|1\n' "$_s" "$_p"
		done <<<"$repo_entries"
	return 0
}

#######################################
# Refresh cross-repo person-stats markdown cache from cached per-repo JSON (on
# multi-repo hosts) or direct collection (on small hosts).
#
# Arguments:
#   $1 - activity_helper path
#   $2 - repos_json path
#   $3 - repo_count
#   $4 - max_per_run
#   $5 - min_search_budget
# Returns: 0 if cross-repo cache was written, 1 otherwise
#######################################
_refresh_person_stats_cross_repo() {
	local activity_helper="$1"
	local repos_json="$2"
	local repo_count="$3"
	local max_per_run="$4"
	local min_search_budget="$5"
	local partial_exit="$STATS_HEALTH_EX_PARTIAL"

	local search_remaining
	search_remaining=$(_stats_health_person_stats_search_remaining)
	local all_repo_paths
	all_repo_paths=$(jq -r '.initialized_repos[] | select(.maintenance != false and .pulse == true and (.local_only // false) == false) | .path' "$repos_json" 2>/dev/null || echo "")
	[[ -n "$all_repo_paths" && "$search_remaining" -ge "$min_search_budget" ]] || return 1

	local -a cross_args=()
	local rp
	while IFS= read -r rp; do
		[[ -n "$rp" ]] && cross_args+=("$rp")
	done <<<"$all_repo_paths"
	[[ ${#cross_args[@]} -gt 1 ]] || return 1

	local cross_cache_only=0
	[[ "$repo_count" -gt "$max_per_run" ]] && cross_cache_only=1
	local cross_md cross_rc=0
	cross_md=$(PERSON_STATS_JSON_CACHE_DIR="$PERSON_STATS_CACHE_DIR" PERSON_STATS_CACHE_ONLY="$cross_cache_only" timeout_sec "$STATS_HEALTH_PERSON_STATS_TIMEOUT" bash "$activity_helper" cross-repo-person-stats "${cross_args[@]}" --period month --format markdown 2>/dev/null) || cross_rc=$?
	if [[ -n "$cross_md" && ( "$cross_rc" -eq 0 || "$cross_rc" -eq "$partial_exit" ) ]]; then
		echo "$cross_md" >"${PERSON_STATS_CACHE_DIR}/person-stats-cache-cross-repo.md"
		return 0
	fi
	if [[ "$cross_rc" -ne 0 ]]; then
		echo "[stats] Cross-repo person stats cache refresh failed: helper exited ${cross_rc}" >>"$LOGFILE"
	fi
	return 1
}

#######################################
# Refresh person-stats cache (t1426)
#
# Runs at most once per PERSON_STATS_INTERVAL (default 1h) once all pulse repos
# converge. On multi-repo hosts (>max_per_run repos), refreshes a bounded batch
# of the stalest repos per cycle so GitHub Search quotas are never exhausted and
# cross-repo aggregation reuses cached per-repo JSON payloads.
#######################################
_refresh_person_stats_cache() {
	if [[ -f "$PERSON_STATS_LAST_RUN" ]]; then
		local last_run
		last_run=$(cat "$PERSON_STATS_LAST_RUN" 2>/dev/null || echo "0")
		last_run="${last_run//[^0-9]/}"
		last_run="${last_run:-0}"
		local now
		now=$(date +%s)
		if [[ $((now - last_run)) -lt "$PERSON_STATS_INTERVAL" ]]; then
			return 0
		fi
	fi

	local activity_helper="${HOME}/.aidevops/agents/scripts/contributor-activity-helper.sh"
	[[ -x "$activity_helper" ]] || return 0

	local repos_json="$REPOS_JSON"
	[[ -f "$repos_json" ]] || return 0

	mkdir -p "$PERSON_STATS_CACHE_DIR"

	local search_remaining
	search_remaining=$(_stats_health_person_stats_search_remaining)

	local repo_entries
	repo_entries=$(jq -r '.initialized_repos[] | select(.maintenance != false and .pulse == true and (.local_only // false) == false and .slug != "") | "\(.slug)|\(.path)"' "$repos_json" 2>/dev/null || echo "")

	local repo_count=0
	local search_api_cost_per_contributor=4
	local max_per_run="${STATS_HEALTH_PERSON_STATS_MAX_REPOS_PER_RUN:-6}"
	[[ "$max_per_run" =~ ^[1-9][0-9]*$ ]] || max_per_run=6
	local partial_exit="$STATS_HEALTH_EX_PARTIAL"
	local refreshed_any=false
	local processed=0
	local remaining_stale=false
	while IFS='|' read -r _slug _path; do
		[[ -z "$_slug" ]] && continue
		repo_count=$((repo_count + 1))
	done <<<"$repo_entries"
	[[ "$repo_count" -gt 0 ]] || return 0

	if [[ "$search_remaining" -lt "$search_api_cost_per_contributor" ]]; then
		echo "[stats] Person stats cache refresh skipped: Search API budget ${search_remaining} < minimum ${search_api_cost_per_contributor} queries" >>"$LOGFILE"
		return 0
	fi

	local ordered_entries
	ordered_entries=$(_person_stats_order_repos_by_staleness "$repo_entries" "$PERSON_STATS_CACHE_DIR" "$PERSON_STATS_INTERVAL")

	while IFS='|' read -r slug path is_stale; do
		[[ -z "$slug" ]] && continue
		if [[ "$repo_count" -gt "$max_per_run" && "$is_stale" != "1" ]]; then
			continue
		fi
		if [[ "$processed" -ge "$max_per_run" ]]; then
			remaining_stale=true
			break
		fi

		search_remaining=$(_stats_health_person_stats_search_remaining)
		if [[ "$search_remaining" -lt "$search_api_cost_per_contributor" ]]; then
			echo "[stats] Person stats cache refresh stopped mid-run: Search API budget exhausted (${search_remaining} remaining)" >>"$LOGFILE"
			remaining_stale=true
			break
		fi

		processed=$((processed + 1))
		local slug_safe="${slug//\//-}"
		local cache_file="${PERSON_STATS_CACHE_DIR}/person-stats-cache-${slug_safe}.md"
		local md md_rc
		md_rc=0
		md=$(PERSON_STATS_JSON_CACHE_DIR="$PERSON_STATS_CACHE_DIR" timeout_sec "$STATS_HEALTH_PERSON_STATS_TIMEOUT" bash "$activity_helper" person-stats "$path" --period month --format markdown 2>/dev/null) || md_rc=$?
		if [[ -n "$md" && ( "$md_rc" -eq 0 || "$md_rc" -eq "$partial_exit" ) ]]; then
			echo "$md" >"$cache_file"
			refreshed_any=true
		elif [[ "$md_rc" -ne 0 ]]; then
			echo "[stats] Person stats cache refresh failed for ${slug}: helper exited ${md_rc}" >>"$LOGFILE"
			touch "${PERSON_STATS_CACHE_DIR}/.person-stats-attempt-${slug_safe}" 2>/dev/null || true
		fi
	done <<<"$ordered_entries"

	if _refresh_person_stats_cross_repo "$activity_helper" "$repos_json" "$repo_count" "$max_per_run" "$search_api_cost_per_contributor"; then
		refreshed_any=true
	fi

	if [[ "$refreshed_any" == true ]]; then
		if [[ "$remaining_stale" == true ]]; then
			echo "[stats] Person stats cache refreshed batch (${processed}/${repo_count} repos; remaining repos queued for next cycle)" >>"$LOGFILE"
		else
			date +%s >"$PERSON_STATS_LAST_RUN"
			echo "[stats] Person stats cache refreshed" >>"$LOGFILE"
		fi
	else
		echo "[stats] Person stats cache refresh produced no successful outputs; last-run marker not updated" >>"$LOGFILE"
	fi
	return 0
}
