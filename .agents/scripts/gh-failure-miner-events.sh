#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# gh-failure-miner-events.sh -- failed-event extraction from workflow runs and checks
# =============================================================================
# Sourced by gh-failure-miner-helper.sh; functions moved verbatim.
#
# Usage: source "${SCRIPT_DIR}/gh-failure-miner-events.sh"
#
# Part of aidevops framework: https://aidevops.sh

# Include guard
[[ -n "${_GH_FAILURE_MINER_EVENTS_LIB_LOADED:-}" ]] && return 0
_GH_FAILURE_MINER_EVENTS_LIB_LOADED=1

# True when a signature came from a real log fetch. job_not_started (0-step jobs)
# and billing annotation detection short-circuit before fetching logs (GH#18978).
signature_consumed_log_fetch() {
	local signature="$1"
	if [[ "$signature" == "job_not_started" ]] || [[ "$signature" == "infra:billing_annotation" ]]; then
		return 1
	fi
	return 0
}

# Aggregator failure (GH#40812): a gate job that `needs` every other job fails with
# only the generic "Process completed with exit code 1." signature whenever any
# upstream job fails. When another check run in the same workflow run also failed,
# the aggregator is a symptom of that upstream failure; clustering it would turn
# unrelated PR-specific failures into a cross-PR systemic signature. An aggregator
# failing alone (no other failed run in its workflow run) is still reported.
is_aggregator_symptom_failure() {
	local failed_runs_json="$1" run_id="$2" check_name="$3" signature="$4"
	[[ -n "$run_id" ]] || return 1
	local sig_lc
	sig_lc=$(printf '%s' "$signature" | tr '[:upper:]' '[:lower:]')
	[[ "$sig_lc" =~ process\ completed\ with\ exit\ code\ 1\.?$ ]] || return 1
	local others
	others=$(printf '%s\n' "$failed_runs_json" | jq --arg id "$run_id" --arg name "$check_name" '
		[.[] | select(.name != $name)
			| select((.details_url // "") | test("/runs/" + $id + "(/|$)"))] | length')
	[[ "${others:-0}" -gt 0 ]] || return 1
	return 0
}

process_failed_runs() {
	local failed_runs_json="$1"
	local repo_slug="$2" source_kind="$3" source_ref="$4" source_url="$5"
	local pr_number="$6" commit_sha="$7" notification_updated_at="$8"
	local include_logs="$9" run_logs_checked="${10}" max_run_logs="${11}"
	local event_file="${12}" checks_json="${13}"

	local failed_count
	failed_count=$(printf '%s\n' "$failed_runs_json" | jq "$JQ_COUNT")

	# Detect all-checks-failed correlation: if every completed check failed simultaneously,
	# flag as likely infrastructure outage rather than a code defect. (GH#18093)
	local is_infra=false
	local infra_reason=""
	if is_all_checks_failed "$checks_json" "$failed_count"; then
		is_infra=true
		infra_reason="$INFRA_REASON_ALL_CHECKS_FAILED"
	fi

	local failed_index=0
	local affected_paths_json="[]"
	while [[ "$failed_index" -lt "$failed_count" ]]; do
		local run_json
		run_json=$(printf '%s\n' "$failed_runs_json" | jq ".[${failed_index}]")

		local check_name conclusion details_url html_url completed_at run_id
		check_name=$(printf '%s\n' "$run_json" | jq -r '.name // "unknown-check"')
		conclusion=$(printf '%s\n' "$run_json" | jq -r '.conclusion // "unknown"')
		details_url=$(printf '%s\n' "$run_json" | jq -r '.details_url // empty')
		html_url=$(printf '%s\n' "$run_json" | jq -r '.html_url // empty')
		completed_at=$(printf '%s\n' "$run_json" | jq -r '.completed_at // empty')
		run_id=$(parse_run_id_from_details_url "$details_url")

		local signature
		signature=$(resolve_check_signature "$run_json" "$run_id" "$repo_slug" "$include_logs" "$run_logs_checked" "$max_run_logs")
		# Only charge the log-fetch budget when a real log fetch was attempted.
		# job_not_started (0-step cancelled jobs) and billing annotation detection (which makes
		# no gh run view call) both short-circuit before fetching any logs — counting them
		# exhausts the budget for genuine failures in other PRs. (GH#18978)
		if [[ "$include_logs" == true ]] && [[ -n "$run_id" ]] && [[ "$run_logs_checked" -lt "$max_run_logs" ]] &&
			signature_consumed_log_fetch "$signature"; then
			run_logs_checked=$((run_logs_checked + 1))
		fi

		if is_aggregator_symptom_failure "$failed_runs_json" "$run_id" "$check_name" "$signature"; then
			failed_index=$((failed_index + 1))
			continue
		fi

		# Keep infrastructure state event-local. A weak match in one failed check must
		# not promote every later check in the same batch.
		local event_is_infra="$is_infra"
		local event_infra_reason="$infra_reason"
		if [[ "$signature" == infra:* ]]; then
			event_is_infra=true
			event_infra_reason="${signature#infra:}"
		fi

		local run_affected_paths="[]"
		local run_annotations="[]"
		if [[ "$source_kind" == "pr" ]] && [[ -n "$pr_number" ]] &&
			{ [[ "$check_name" =~ [Cc]ode[Ff]actor ]] || [[ "$signature" == "failure:codefactor.io" ]]; }; then
			if [[ "$affected_paths_json" == "[]" ]]; then
				affected_paths_json=$(fetch_pr_changed_paths_json "$repo_slug" "$pr_number")
			fi
			run_affected_paths="$affected_paths_json"
			run_annotations=$(fetch_check_run_annotations_summary_json "$repo_slug" "$(printf '%s\n' "$run_json" | jq -r '.id // empty')")
			signature=$(codefactor_signature_from_annotations "$run_annotations")
		fi
		if [[ "$source_kind" == "pr" ]] && [[ -n "$pr_number" ]] &&
			{ [[ "$check_name" =~ [Cc]ode[Ff]actor ]] || [[ "$signature" == "failure:codefactor.io" ]]; }; then
			run_affected_paths="$affected_paths_json"
		fi

		emit_event_json "$repo_slug" "$source_kind" "$source_ref" "$source_url" \
			"$pr_number" "$commit_sha" "$check_name" "$conclusion" \
			"$run_id" "$html_url" "$details_url" "$completed_at" \
			"$signature" "$notification_updated_at" "$event_is_infra" "$event_infra_reason" \
			"$run_affected_paths" "$run_annotations" >>"$event_file"

		failed_index=$((failed_index + 1))
	done

	printf '%s' "$run_logs_checked"
	return 0
}

# Select failed post-merge / repo-level workflow runs that are still current.
# Input: Actions runs API payload ({workflow_runs:[...]}) and the default branch.
# Only events with no open PR to repair are kept (push on the default branch,
# schedule, workflow_dispatch, issues, pull_request_target). A workflow+event
# group counts only failures newer than its latest passing run, so recovered
# failures never cluster even after a later failure (GH#30197, GH#39228, GH#43789).
#
# Settle window (GH#40695): a group whose newest run is a zero-job
# startup_failure is a likely transient GitHub Actions platform outage, so it is
# held back until that run is older than GH_FAILURE_MINER_STARTUP_SETTLE_SECS
# (default 1800) with no later success. Optional $3 overrides "now" (epoch).
#
# Policy gates (GH#41977): maintainer/assignee gates fail by design when policy
# is not met, so their workflow runs are not tooling defects. The check-run path
# already excludes the same check names (GH#17831); without this filter every
# correct block on an external PR re-files a systemic CI issue. The pattern
# mirrors that check-run exclusion verbatim.
select_current_workflow_failures_json() {
	local runs_json="$1"
	local default_branch="$2"
	local now_epoch="${3:-$(date +%s)}"
	local settle_secs="${GH_FAILURE_MINER_STARTUP_SETTLE_SECS:-1800}"
	printf '%s\n' "$runs_json" | jq -c --arg default_branch "$default_branch" --argjson now "$now_epoch" --argjson settle "$settle_secs" --argjson failing '["failure", "timed_out", "startup_failure"]' '
		[(.workflow_runs // [])[]
			| select(.status == "completed")
			| select((.name // "" | ascii_downcase | test("maintainer.*review|maintainer.*gate|assignee.*gate") | not))
			| select(
				(.event == "push" and .head_branch == $default_branch)
				or (.event as $e | ["schedule", "workflow_dispatch", "issues", "pull_request_target"] | index($e))
			)
			| select(.conclusion as $c | ($failing + ["success"]) | index($c))
		]
		| group_by([(.workflow_id | tostring), .event])
		| map(sort_by(.created_at) | reverse)
		| map(select(.[0].conclusion as $c | $failing | index($c)))
		| map(select(
			(.[0].conclusion != $failing[2])
			or (($now - ((.[0].updated_at // .[0].created_at) | fromdateiso8601? // 0)) >= $settle)
		))
		| map((map(.conclusion == "success") | index(true)) as $ok | if $ok == null then . else .[:$ok] end)
		| map(.[] | select(.conclusion as $c | $failing | index($c)))
	'
	return 0
}

# Fetch only the repo-level runs that select_current_workflow_failures_json can
# keep, filtered by event (and by default branch for push), merged and
# de-duplicated. When all runs since since_iso fit in one unfiltered page
# (total_count <= 100), filter client-side in 1 REST call instead of 5.
# Busy repos with >100 runs since since_iso retain the 5 server-side event
# queries so default-branch push failures stay visible (GH#39466).
fetch_repo_level_runs_json() {
	local repo_slug="$1" since_iso="$2" default_branch="$3"
	local event="" query="" pages="" branch_uri="" first_page="" filtered=""
	local repo_events="push schedule workflow_dispatch issues pull_request_target"
	local push_event="${repo_events%% *}"

	# NOSONAR - $since_iso is output of date(1); $repo_slug is a validated owner/repo slug
	first_page=$(gh api "repos/${repo_slug}/actions/runs?created=%3E%3D${since_iso}&per_page=100" 2>/dev/null || printf '{}')
	filtered=$(printf '%s' "$first_page" | jq -ce --arg branch "$default_branch" --arg events "$repo_events" --arg push_ev "$push_event" '
		select((.total_count | type) == "number" and .total_count <= 100 and ((.workflow_runs? // []) | length) >= .total_count)
		| ($events | split(" ")) as $allowed
		| {
			workflow_runs: (
				[(.workflow_runs? // [])[]
					| select((.event // "") as $ev | ($allowed | index($ev)) != null)
					| select((.event // "") != $push_ev or (.head_branch // "") == $branch)
				] | unique_by(.id)
			)
		}
	' 2>/dev/null || true)
	if [[ -n "$filtered" ]]; then
		printf '%s\n' "$filtered"
		return 0
	fi

	branch_uri=$(printf '%s' "$default_branch" | jq -sRr '@uri')
	for event in $repo_events; do
		query="created=%3E%3D${since_iso}&event=${event}&per_page=100"
		if [[ "$event" == "$push_event" ]]; then
			query="${query}&branch=${branch_uri}"
		fi
		# NOSONAR - $since_iso is output of date(1); $repo_slug is a validated owner/repo slug
		pages+="$(gh api "repos/${repo_slug}/actions/runs?${query}" 2>/dev/null || printf '{}')"$'\n'
	done
	printf '%s' "$pages" | jq -cs '{workflow_runs: ([.[] | (.workflow_runs? // [])[]] | unique_by(.id))}' 2>/dev/null ||
		printf '%s\n' '{}'
	return 0
}

# GH#40902: a pull_request_target run carries no draft flag, so look up the
# open PRs for its head (owner:branch). Returns 0 only when an open draft PR is
# confirmed; lookup failures keep the run (existing behaviour).
# Args: repo slug, run JSON
workflow_run_from_open_draft_pr() {
	local repo_slug="$1" run_json="$2"
	local head_ref="" draft_count=""
	head_ref=$(printf '%s\n' "$run_json" | jq -r '
		if .event == "pull_request_target" and (.head_branch // "") != "" and (.head_repository.owner.login // "") != ""
		then "\(.head_repository.owner.login):\(.head_branch)" | @uri else empty end' 2>/dev/null) || head_ref=""
	[[ -n "$head_ref" ]] || return 1
	# NOSONAR - $repo_slug is a validated owner/repo slug; $head_ref is URI-encoded
	draft_count=$(gh api "repos/${repo_slug}/pulls?state=open&head=${head_ref}&per_page=10" \
		--jq '[.[] | select(.draft == true)] | length' 2>/dev/null) || draft_count=""
	[[ "$draft_count" =~ ^[1-9][0-9]*$ ]] && return 0
	return 1
}

# All jobs ({name, conclusion}) in a workflow run as a JSON array ([] on lookup
# failure or zero jobs). One paginated fetch feeds both failed-job extraction
# and GH#42392 gate `needs:` conclusion verification without extra REST calls.
fetch_run_jobs_summary_json() {
	local repo_slug="$1" run_id="$2"
	local jobs=""
	# NOSONAR - $repo_slug is a validated owner/repo slug; $run_id is numeric
	jobs=$(gh api --paginate "repos/${repo_slug}/actions/runs/${run_id}/jobs?per_page=100" \
		--jq '.jobs[]? | {name: (.name // ""), conclusion: (.conclusion // "")}' 2>/dev/null | jq -cs '.') || jobs=""
	printf '%s\n' "$jobs" | jq -ce 'if type == "array" then . else empty end' 2>/dev/null || printf '%s\n' '[]'
	return 0
}

# Extract failed/timed-out job names from a fetch_run_jobs_summary_json array.
_failed_job_names_from_summary_json() {
	local jobs_json="$1"
	printf '%s\n' "$jobs_json" | jq -ce '[arrays[]? | select((.conclusion // "") | test("^(failure|timed_out)$")) | .name] | unique' 2>/dev/null || printf '%s\n' '[]'
	return 0
}

# Names of the jobs that failed in a workflow run, as a JSON array ([] when the
# lookup fails or the run never started a job).
fetch_run_failed_job_names_json() {
	local repo_slug="$1" run_id="$2"
	local jobs_json=""
	jobs_json=$(fetch_run_jobs_summary_json "$repo_slug" "$run_id")
	_failed_job_names_from_summary_json "$jobs_json"
	return 0
}

# Newest successful run of the same workflow on the default branch from a
# different event, created after the failed run. Prints its id or nothing.
# Args: runs payload ({workflow_runs:[...]}), failed run JSON, default branch
later_cross_event_success_run_id() {
	local runs_json="$1" run_json="$2" default_branch="$3"
	printf '%s\n' "$runs_json" | jq -r --argjson run "$run_json" --arg default_branch "$default_branch" --arg ok success '
		[(.workflow_runs // [])[]
			| select(.status == "completed" and .conclusion == $ok)
			| select(.workflow_id == $run.workflow_id and .event != $run.event)
			| select((.head_branch // "") == $default_branch)
			| select((.created_at // "") > ($run.created_at // ""))]
		| sort_by(.created_at) | last | .id // empty' 2>/dev/null || true
	return 0
}

# GH#41163: select_current_workflow_failures_json groups by workflow+event, so a
# green push run never clears a failed schedule run of the same workflow. A
# failure is superseded when a later run of that workflow on the default branch
# (any event) ran every job that failed and each concluded success. Matching by
# job keeps a schedule-only job (skipped on push) from being cleared by an
# unrelated green run. Costs one jobs call, only when a later success exists.
# Args: repo slug, runs payload, newest failed run JSON, default branch,
#       JSON array of that run's failed job names
workflow_failure_superseded_cross_event() {
	local repo_slug="$1" runs_json="$2" run_json="$3" default_branch="$4"
	local failed_jobs_json="$5"
	local head_branch="" failed_count="" later_run_id="" later_ok=""

	head_branch=$(printf '%s\n' "$run_json" | jq -r '.head_branch // ""' 2>/dev/null) || head_branch=""
	[[ "$head_branch" == "$default_branch" ]] || return 1
	failed_count=$(printf '%s\n' "$failed_jobs_json" | jq 'length' 2>/dev/null) || failed_count=""
	[[ "$failed_count" =~ ^[1-9][0-9]*$ ]] || return 1
	later_run_id=$(later_cross_event_success_run_id "$runs_json" "$run_json" "$default_branch")
	[[ "$later_run_id" =~ ^[0-9]+$ ]] || return 1
	# NOSONAR - $repo_slug is a validated owner/repo slug; $later_run_id is numeric
	later_ok=$(gh api "repos/${repo_slug}/actions/runs/${later_run_id}/jobs?per_page=100" \
		--jq '[.jobs[]? | {name, conclusion}]' 2>/dev/null) || return 1
	printf '%s\n' "$later_ok" | jq -e --argjson failed "$failed_jobs_json" --arg ok success \
		'. as $jobs | type == "array" and all($failed[]; . as $name | any($jobs[]; .name == $name and .conclusion == $ok))' >/dev/null 2>&1 && return 0
	return 1
}

# Resolve a repository's default branch with a 24h file cache
# (GH_FAILURE_MINER_DEFAULT_BRANCH_TTL_SECONDS, default 86400; 0 disables).
_gfm_resolve_default_branch() {
	local repo_slug="$1"
	local ttl="${GH_FAILURE_MINER_DEFAULT_BRANCH_TTL_SECONDS:-86400}"
	[[ "$ttl" =~ ^[0-9]+$ ]] || ttl=86400
	local cache_dir="${AIDEVOPS_CACHE_DIR:-${HOME}/.aidevops/cache}/gh-failure-miner"
	local cache_file="" now=0 mtime=0 cached="" branch="" tmp_file=""
	if [[ "$ttl" -gt 0 && "$(type -t gh 2>/dev/null || true)" != "function" ]] && declare -F _file_mtime_epoch >/dev/null 2>&1; then
		cache_file="${cache_dir}/default-branch-${repo_slug//\//_}"
		if [[ -f "$cache_file" && ! -L "$cache_file" ]]; then
			now=$(date -u '+%s')
			mtime=$(_file_mtime_epoch "$cache_file" 2>/dev/null || printf '0')
			[[ "$mtime" =~ ^[0-9]+$ ]] || mtime=0
			if [[ "$mtime" -gt 0 && $((now - mtime)) -ge 0 && $((now - mtime)) -lt "$ttl" ]]; then
				IFS= read -r cached <"$cache_file" 2>/dev/null || cached=""
				if [[ -n "$cached" && "$cached" != *[[:space:]]* ]]; then
					printf '%s' "$cached"
					return 0
				fi
			fi
		fi
	fi
	# NOSONAR - $repo_slug is a validated owner/repo slug
	branch=$(gh api "repos/${repo_slug}" --jq '.default_branch' 2>/dev/null || printf '')
	if [[ -n "$branch" && "$branch" != *[[:space:]]* && -n "$cache_file" && "$ttl" -gt 0 ]]; then
		if mkdir -p "$cache_dir" 2>/dev/null; then
			chmod 700 "$cache_dir" 2>/dev/null || true
			tmp_file=$(mktemp "${cache_dir}/.default-branch.XXXXXX" 2>/dev/null || true)
			if [[ -n "$tmp_file" ]]; then
				chmod 600 "$tmp_file" 2>/dev/null || true
				if printf '%s\n' "$branch" >"$tmp_file" 2>/dev/null; then
					mv -f "$tmp_file" "$cache_file" 2>/dev/null || rm -f "$tmp_file" 2>/dev/null || true
				else
					rm -f "$tmp_file" 2>/dev/null || true
				fi
			fi
		fi
	fi
	printf '%s' "$branch"
	return 0
}

# Emit workflow-run events for one repo. Prints the updated run_logs_checked count.
emit_workflow_run_events() {
	local repo_slug="$1" since_iso="$2" include_logs="$3"
	local run_logs_checked="$4" max_run_logs="$5" event_file="$6"

	local default_branch runs_json failed_json
	default_branch=$(_gfm_resolve_default_branch "$repo_slug")
	if [[ -z "$default_branch" ]]; then
		printf '%s' "$run_logs_checked"
		return 0
	fi
	runs_json=$(fetch_repo_level_runs_json "$repo_slug" "$since_iso" "$default_branch")
	failed_json=$(select_current_workflow_failures_json "$runs_json" "$default_branch" 2>/dev/null || printf '[]')

	local count index=0
	local current_group="" group_superseded=false
	count=$(printf '%s\n' "$failed_json" | jq "$JQ_COUNT")
	while [[ "$index" -lt "$count" ]]; do
		local run_json
		run_json=$(printf '%s\n' "$failed_json" | jq -c ".[${index}]")
		index=$((index + 1))

		local run_id name event conclusion html_url completed_at head_sha workflow_path group_key
		run_id=$(printf '%s\n' "$run_json" | jq -r '.id // empty')
		name=$(printf '%s\n' "$run_json" | jq -r '.name // "unknown-workflow"')
		event=$(printf '%s\n' "$run_json" | jq -r '.event // "none"')
		conclusion=$(printf '%s\n' "$run_json" | jq -r '.conclusion // "none"')
		html_url=$(printf '%s\n' "$run_json" | jq -r '.html_url // empty')
		completed_at=$(printf '%s\n' "$run_json" | jq -r '.updated_at // empty')
		head_sha=$(printf '%s\n' "$run_json" | jq -r '.head_sha // empty')
		workflow_path=$(printf '%s\n' "$run_json" | jq -r '.path // empty | sub("@.*$"; "")')
		group_key=$(printf '%s\n' "$run_json" | jq -r '"\(.workflow_id // "")|\(.event // "")"')
		[[ -n "$run_id" ]] || continue

		# Runs arrive grouped by workflow+event, newest first. Only the newest
		# failed run of a group is resolved for job names and cross-event
		# supersession (GH#41163); older runs in the group share the verdict.
		local failed_jobs_json="[]" run_jobs_summary_json="[]"
		if [[ "$group_key" != "$current_group" ]]; then
			current_group="$group_key"
			group_superseded=false
			run_jobs_summary_json=$(fetch_run_jobs_summary_json "$repo_slug" "$run_id")
			failed_jobs_json=$(_failed_job_names_from_summary_json "$run_jobs_summary_json")
			if workflow_failure_superseded_cross_event "$repo_slug" "$runs_json" "$run_json" "$default_branch" "$failed_jobs_json"; then
				group_superseded=true
			fi
		fi
		[[ "$group_superseded" == true ]] && continue
		# GH#41490 / GH#42392: scan-only failures already tracked on an open `scan` issue.
		# Older runs of a group have no job list yet: classify each run on its own jobs.
		local scan_run_jobs_json="$run_jobs_summary_json"
		local scan_jobs_json="$failed_jobs_json"
		if [[ "$scan_run_jobs_json" == "[]" ]]; then
			scan_run_jobs_json=$(fetch_run_jobs_summary_json "$repo_slug" "$run_id")
			scan_jobs_json=$(_failed_job_names_from_summary_json "$scan_run_jobs_json")
		fi
		if failed_jobs_scan_only "$scan_jobs_json" &&
			{ ! failed_jobs_includes_gate "$scan_jobs_json" ||
				gate_job_only_aggregates_scans "$repo_slug" "$workflow_path" "$head_sha" "$scan_run_jobs_json"; } &&
			run_tracked_on_open_scan_issue "$repo_slug" "$run_id"; then
			echo "emit_workflow_run_events: skip ${repo_slug} run ${run_id}: scan-only failure already tracked on an open scan issue (GH#41490)" >&2
			continue
		fi
		# GH#43339: self-alerting scheduled monitors manage their own alert issue.
		if [[ "$event" == "schedule" ]] &&
			workflow_has_failure_miner_ignore "$repo_slug" "$workflow_path" "$head_sha"; then
			echo "emit_workflow_run_events: skip ${repo_slug} run ${run_id}: self-alerting workflow opt-out marker (GH#43339)" >&2
			continue
		fi
		local workflow_paths_json="[]"
		if [[ -n "$workflow_path" ]]; then
			workflow_paths_json=$(jq -cn --arg path "$workflow_path" '[$path]')
		fi
		# GH#40902: draft-PR failures must not form systemic clusters here either.
		workflow_run_from_open_draft_pr "$repo_slug" "$run_json" && continue

		local signature
		signature=$(resolve_check_signature '{}' "$run_id" "$repo_slug" "$include_logs" "$run_logs_checked" "$max_run_logs")
		if [[ "$include_logs" == true ]] && [[ "$run_logs_checked" -lt "$max_run_logs" ]] &&
			signature_consumed_log_fetch "$signature"; then
			run_logs_checked=$((run_logs_checked + 1))
		fi

		signature=$(ci_classify_startup_failure_signature "$conclusion" "$signature")

		local is_infra=false infra_reason=""
		if [[ "$signature" == infra:* ]]; then
			is_infra=true
			infra_reason="${signature#infra:}"
		fi

		emit_event_json "$repo_slug" "workflow" "${event}:${run_id}" "$html_url" \
			"" "$head_sha" "$name" "$conclusion" \
			"$run_id" "$html_url" "$html_url" "$completed_at" \
			"$signature" "" "$is_infra" "$infra_reason" \
			"$workflow_paths_json" "[]" "$failed_jobs_json" >>"$event_file"
	done

	printf '%s' "$run_logs_checked"
	return 0
}

_emit_allowlisted_workflow_runs() {
	local allowlist_csv="$1"
	local since_iso="$2"
	local include_logs="$3"
	local run_logs_checked="$4"
	local max_run_logs="$5"
	local event_file="$6"
	local workflow_repo=""
	while IFS= read -r workflow_repo; do
		[[ -n "$workflow_repo" ]] || continue
		if declare -F check_worker_reserve >/dev/null 2>&1 && ! check_worker_reserve "extract"; then
			break
		fi
		run_logs_checked=$(emit_workflow_run_events "$workflow_repo" "$since_iso" \
			"$include_logs" "$run_logs_checked" "$max_run_logs" "$event_file")
	done < <(printf '%s\n' "$allowlist_csv" | tr ',' '\n')
	printf '%s' "$run_logs_checked"
	return 0
}

extract_failed_events_json() {
	local since_hours="$1"
	local limit="$2"
	local allowlist_csv="$3"
	local include_logs="$4"
	local max_run_logs="$5"
	local include_push_events="$6"

	local since_iso
	since_iso=$(iso_hours_ago "$since_hours")

	local notifications_json
	notifications_json=$(fetch_notifications_json "$since_iso" "$limit" 2>/dev/null || printf '[]')

	local ci_threads_json
	ci_threads_json=$(printf '%s\n' "$notifications_json" | jq '[.[] | select((.subject.url // "") as $u | (($u | test("/pulls/")) or ($include_push and ($u | test("/commits/")))))]' --argjson include_push "$include_push_events")

	local thread_count
	thread_count=$(printf '%s\n' "$ci_threads_json" | jq "$JQ_COUNT")

	local event_file
	event_file=$(mktemp)
	local run_logs_checked=0
	local reserve_deferred=0

	local index=0
	while [[ "$index" -lt "$thread_count" ]]; do
		if declare -F check_worker_reserve >/dev/null 2>&1 && ! check_worker_reserve "extract"; then
			reserve_deferred=1
			break
		fi
		local thread_json
		thread_json=$(printf '%s\n' "$ci_threads_json" | jq ".[${index}]")

		local repo_slug
		repo_slug=$(printf '%s\n' "$thread_json" | jq -r '.repository.full_name // empty')
		if [[ -z "$repo_slug" ]] || ! repo_in_allowlist "$repo_slug" "$allowlist_csv"; then
			index=$((index + 1))
			continue
		fi

		local subject_url
		subject_url=$(printf '%s\n' "$thread_json" | jq -r '.subject.url // empty')
		if [[ -z "$subject_url" ]]; then
			index=$((index + 1))
			continue
		fi

		local source_info
		source_info=$(resolve_source_from_subject "$subject_url" "$repo_slug" "$include_push_events") || {
			index=$((index + 1))
			continue
		}

		local source_kind source_ref source_url pr_number commit_sha head_sha
		IFS='|' read -r source_kind source_ref source_url pr_number commit_sha head_sha <<<"$source_info"

		if [[ -z "$head_sha" ]]; then
			index=$((index + 1))
			continue
		fi

		local checks_json
		checks_json=$(gh api "repos/${repo_slug}/commits/${head_sha}/check-runs?per_page=100" 2>/dev/null || printf '{"check_runs":[]}')

		local failed_runs_json
		failed_runs_json=$(filter_failed_check_runs "$checks_json")

		local notification_updated_at
		notification_updated_at=$(printf '%s\n' "$thread_json" | jq -r '.updated_at // empty')

		run_logs_checked=$(process_failed_runs "$failed_runs_json" \
			"$repo_slug" "$source_kind" "$source_ref" "$source_url" \
			"$pr_number" "$commit_sha" "$notification_updated_at" \
			"$include_logs" "$run_logs_checked" "$max_run_logs" "$event_file" "$checks_json")

		index=$((index + 1))
	done

	# Post-merge and repo-level workflow runs have no open PR, so the notification
	# path above drops them. Mine them from the Actions runs API (GH#39228).
	if [[ "$reserve_deferred" -eq 0 && -n "$allowlist_csv" ]]; then
		run_logs_checked=$(_emit_allowlisted_workflow_runs "$allowlist_csv" "$since_iso" \
			"$include_logs" "$run_logs_checked" "$max_run_logs" "$event_file")
	fi

	if [[ ! -s "$event_file" ]]; then
		printf '%s\n' '[]'
		rm -f "$event_file"
		return 0
	fi

	local events_json
	events_json=$(jq -s '.' "$event_file")
	deduplicate_failed_events_json "$events_json"
	rm -f "$event_file"
	return 0
}

# GH#40269/GH#42004: a successful scan rejecting added smells is a PR defect, not
# proof of shared tooling failure. Keep these events visible without systemic
# dispatch. Match the executed exit-1 annotation narrowly; scan errors remain
# candidates. The signature alone identifies the rejection: the terminal
# annotation can surface under the qlty-diff job ("Qlty Smell Regression"), the
# aggregate required-check job ("Qlty Regression Gate"), or a workflow-run name,
# so matching a single check_name misses the aggregate job's view of the same
# run and lets repeated PR rejections cluster as a false systemic defect. Restrict
# suppression to PR-associated sources so a default-branch push still surfaces.
#
# GH#42003: the Qlty New-File Smell Gate rejects PR heads that add new source
# files shipping with smells. That is likewise a PR-specific code defect, not a
# shared tooling failure, so its executed rejection annotations are suppressed
# from systemic dispatch. Helper/scan errors (for example a helper exiting 2)
# never match these annotations and stay candidates.
classify_pr_specific_failures_json() {
	local events_json="$1"
	printf '%s\n' "$events_json" | jq 'map(. + {
		pr_specific: (
			(
				.source_kind == "pr"
				or (
					.source_kind == "workflow"
					and ((.source_ref // "") | startswith("pull_request:"))
				)
			)
			and ((.signature // "") | test("^(##\\[error\\]|::error::)(Qlty smell regression detected \\(exit 1\\)\\.( Add the '\''ratchet-bump'\'' label to override if justified \\(maintainer only\\)\\.)?$|New file\\(s\\) ship with qlty smells\\.|'\''new-file-smell-ok'\'' label is set but the PR description is missing)"))
		)
	})'
	return 0
}
