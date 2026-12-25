#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-merge-required-checks-snapshot.sh — Exact-head snapshots, normalization and review-thread evidence.
# Sourced by pulse-merge-required-checks.sh; shares its constants and helpers.

[[ -n "${_PULSE_MERGE_REQUIRED_CHECKS_SNAPSHOT_LOADED:-}" ]] && return 0
_PULSE_MERGE_REQUIRED_CHECKS_SNAPSHOT_LOADED=1

_pmrc_iso_to_epoch() {
	local iso="$1"
	local epoch=""
	[[ -n "$iso" ]] || return 1
	epoch=$(date -u -d "$iso" +%s 2>/dev/null ||
		TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "$iso" +%s 2>/dev/null) || epoch=""
	[[ "$epoch" =~ ^[0-9]+$ ]] || return 1
	printf '%s\n' "$epoch"
	return 0
}

_pmrc_snapshot_log_failure() {
	local repo_slug="$1"
	local subject="$2"
	local stage="$3"
	aidevops_log_line "[pulse-merge] pre-merge snapshot: ${stage} failed for ${subject} in ${repo_slug} — failing closed (GH#28209)"
	return 0
}

_pmrc_snapshot_retry_timeout_seconds() {
	local timeout_seconds="${AIDEVOPS_PULSE_MERGE_SNAPSHOT_RETRY_TIMEOUT_SECONDS:-10}"
	local deadline=0 candidate="" now_epoch="" remaining_seconds=""
	[[ "$timeout_seconds" =~ ^[0-9]+$ && "$timeout_seconds" -ge 1 && "$timeout_seconds" -le 30 ]] || timeout_seconds=10
	for candidate in "${_PMP_MERGE_PASS_DEADLINE_EPOCH:-0}" "${AIDEVOPS_GH_DEADLINE_EPOCH:-0}"; do
		[[ "$candidate" =~ ^[0-9]+$ && "$candidate" -gt 0 ]] || continue
		[[ "$deadline" -eq 0 || "$candidate" -lt "$deadline" ]] && deadline="$candidate"
	done
	if [[ "$deadline" -gt 0 ]]; then
		now_epoch=$(date +%s) || return 1
		remaining_seconds=$((deadline - now_epoch - 1))
		[[ "$remaining_seconds" -ge 1 ]] || return 1
		[[ "$remaining_seconds" -lt "$timeout_seconds" ]] && timeout_seconds="$remaining_seconds"
	fi
	printf '%s' "$timeout_seconds"
	return 0
}

_pmrc_snapshot_checks_with_retry() {
	local repo_slug="$1"
	local head_sha="$2"
	local checks_json="" snapshot_rc=0 retry_timeout=""
	local retry_delay="${AIDEVOPS_PULSE_MERGE_SNAPSHOT_RETRY_DELAY_SECONDS:-1}"

	checks_json=$(_pmrc_snapshot_checks_json "$repo_slug" "$head_sha") || snapshot_rc=$?
	if [[ "$snapshot_rc" -eq 0 ]]; then
		printf '%s\n' "$checks_json"
		return 0
	fi
	[[ "$snapshot_rc" -eq 75 || "$snapshot_rc" -eq 124 ]] || return "$snapshot_rc"
	retry_timeout=$(_pmrc_snapshot_retry_timeout_seconds) || return "$snapshot_rc"
	[[ "$retry_delay" =~ ^[0-9]+$ && "$retry_delay" -le 5 ]] || retry_delay=1
	echo "[pulse-merge] pre-merge snapshot: transient check-set read rc=${snapshot_rc} for head ${head_sha:0:12} in ${repo_slug}; retrying once with ${retry_timeout}s timeout" >>"$LOGFILE"
	[[ "$retry_delay" -eq 0 ]] || sleep "$retry_delay"

	snapshot_rc=0
	checks_json=$(AIDEVOPS_GH_READ_TIMEOUT="$retry_timeout" \
		_pmrc_snapshot_checks_json "$repo_slug" "$head_sha") || snapshot_rc=$?
	[[ "$snapshot_rc" -eq 0 ]] || return "$snapshot_rc"
	printf '%s\n' "$checks_json"
	return 0
}

_pmrc_prioritize_snapshot_retry() {
	local repo_slug="$1"
	local pr_number="$2"
	local snapshot_rc="$3"
	local unavailable="unavailable"
	local queue_action="$unavailable"
	if declare -F _pulse_merge_queue_defer >/dev/null 2>&1; then
		queue_action=$(_pulse_merge_queue_defer "$repo_slug" "$pr_number" 2>>"$LOGFILE") || queue_action="$unavailable"
	elif declare -F _pulse_merge_queue_enqueue >/dev/null 2>&1; then
		queue_action=$(_pulse_merge_queue_enqueue "$repo_slug" "$pr_number" 2>>"$LOGFILE") || queue_action="$unavailable"
	fi
	echo "[pulse-merge] pre-merge snapshot: transient exact-head read exhausted for PR #${pr_number} in ${repo_slug} (rc=${snapshot_rc}); merge remains blocked and next-cycle priority is preserved (retry_hint=${queue_action})" >>"$LOGFILE"
	return 0
}

_pmrc_record_preflight_check_mismatch() {
	if declare -F gh_record_efficiency_evidence >/dev/null 2>&1; then
		gh_record_efficiency_evidence guardrails.required_check_merge_preflight_mismatches 1 2>/dev/null || true
		# This live action-boundary snapshot runs only after the earlier merge
		# readiness path was positive. A new blocker therefore proves that stale
		# positive evidence reached the final preflight, even though the merge is
		# correctly stopped here.
		gh_record_efficiency_evidence guardrails.stale_positive_decisions 1 2>/dev/null || true
	fi
	return 0
}

_PMRC_SOURCE_WORKFLOW_RUN="workflow_run"

# Logical-family merge for _pmrc_normalize_snapshot_checks_json (a jq def kept
# outside the function body). It reads that call's --arg bindings: the
# maintainer and review-gate aliases fold into one stable family each.
# Active workflow_run entries bypass alias folding and keep run-id uniqueness
# so a gate status cannot hide an in-flight workflow run (GH#43722).
# shellcheck disable=SC2016  # jq program is intentionally single-quoted.
_PMRC_JQ_LOGICAL_FAMILIES='
	def pmrc_logical_families($in_progress):
		map(. + {
			family: (
				if .source == $workflow_run then .name
				elif (.name == $maintainer or .name == $maintainer_display or .name == $maintainer_workflow) then $maintainer
				elif (.name == $review_gate or .name == $review_gate_workflow) then $review_gate
				else .name end
			),
			family_key: (
				if .source == $workflow_run then (.source + "\u0000" + (.run_id // .name))
				elif (.name == $maintainer or .name == $maintainer_display or .name == $maintainer_workflow) then $maintainer
				elif (.name == $review_gate or .name == $review_gate_workflow) then $review_gate
				else (.source + "\u0000" + .name) end
			)
		})
		| sort_by(.family_key, .name, .source)
		| group_by(.family_key)
		| map(
			. as $members
			| .[0].family as $family
			| if .[0].source != $workflow_run and ($family == $maintainer or $family == $review_gate) then
				# The stable branch-protection context is authoritative when present.
				# The explicit review-gate commit status is its stable context; legacy
				# workflow aliases remain fallback evidence only. This prevents a stale
				# failed or cancelled caller from overriding a newer stable result.
				([$members[] | select(
					($family == $maintainer and .name == $maintainer)
					or ($family == $review_gate and .source == "commit_status" and .name == $review_gate)
				)] | sort_by(.observed_at)) as $stable
				| (if ($stable | length) > 0 then $stable else ($members | sort_by(.observed_at)) end) as $effective
				| {
					name: $family,
					family: $family,
					source: "logical_family",
					status: (if any($effective[]; .status != $completed) then $in_progress else $completed end),
					conclusion: (
						if any($effective[]; (.conclusion == $failure or .conclusion == "cancelled" or .conclusion == "timed_out" or .conclusion == "action_required" or .conclusion == "startup_failure")) then $failure
						elif ($family == $review_gate and all($effective[]; .conclusion == $success)) then $success
						elif ($family == $maintainer and all($effective[]; (.conclusion == $success or .conclusion == $neutral or .conclusion == $skipped))) then $success
						else "" end
					),
					app_slug: ([$effective[]?.app_slug | select(. != "")] | first // ""),
					observed_at: ([$effective[]?.observed_at | select(. != "")] | max // ""),
					members: [$members[] | {name, source, app_slug, status, conclusion, link, observed_at}]
				} else
				($members | sort_by(.observed_at) | last) as $latest
				| ($latest | del(.family_key, .run_id)) + {members: [$members[] | {name, source, app_slug, status, conclusion, link, observed_at}]}
			end
		)
		| sort_by(.name);
'

# Active head workflow-run projection for _pmrc_normalize_snapshot_checks_json
# (GH#43722). Emits queued/pending/waiting/requested/in_progress runs for
# $head_sha whose run ID is not already represented by an active check run, so
# pull_request_target and queued runs without head check runs still block merge
# without double-counting active check runs or defeating stale-pending ignores.
# shellcheck disable=SC2016  # jq program is intentionally single-quoted.
_PMRC_JQ_ACTIVE_WORKFLOW_RUNS='
	def pmrc_active_workflow_runs($wf_pages; $active_run_ids; $pending; $in_progress):
		[
			$wf_pages[]?.workflow_runs[]?
			| select(.head_sha == $head_sha)
			| ((.status // "") | ascii_downcase) as $wf_status
			| select(
				$wf_status == "queued"
				or $wf_status == $pending
				or $wf_status == "waiting"
				or $wf_status == "requested"
				or $wf_status == $in_progress
			)
			| if (.id | type) != $number_type then error("invalid workflow run id") else . end
			| (.id | tostring) as $run_id
			| select(($active_run_ids | index($run_id)) == null)
			| {
				source: $workflow_run,
				name: (if (.name | type) == $string_type and (.name | length) > 0 then .name else "workflow#\($run_id)" end),
				app_slug: "github-actions",
				status: $wf_status,
				conclusion: "",
				link: (.html_url // ""),
				observed_at: (.updated_at // .created_at // ""),
				run_id: $run_id
			}
		];
'

# GH#38234: GitHub can leave a finished check run reporting status=in_progress
# after an Actions incident. A conclusion is set only on completion, so a check
# run with both conclusion and completed_at is normalized to completed.
_pmrc_normalize_snapshot_checks_json() {
	local repo_slug="$1"
	local head_sha="$2"
	local checks_json=""

	checks_json=$(jq -s \
		--arg completed "$PMRC_CHECK_COMPLETED" --arg success "$PMRC_CHECK_SUCCESS" --arg failure "$PMRC_CHECK_FAILURE" \
		--arg array_type "$PMRC_JSON_ARRAY" --arg object_type "$PMRC_JSON_OBJECT" --arg number_type "$PMRC_JSON_NUMBER" \
		--arg string_type "$PMRC_JSON_STRING" --arg head_sha "$head_sha" --arg workflow_run "$_PMRC_SOURCE_WORKFLOW_RUN" \
		--arg skipped "$PMRC_CHECK_SKIPPED" --arg neutral "$PMRC_CHECK_NEUTRAL" --arg maintainer "$PMRC_MAINTAINER_GATE" \
		--arg maintainer_display "$PMRC_MAINTAINER_GATE_DISPLAY" --arg maintainer_workflow "$PMRC_MAINTAINER_GATE_WORKFLOW" \
		--arg review_gate "$PMRC_REVIEW_BOT_GATE" --arg review_gate_workflow "$PMRC_REVIEW_BOT_GATE_WORKFLOW" \
		"${_PMRC_JQ_LOGICAL_FAMILIES}${_PMRC_JQ_ACTIVE_WORKFLOW_RUNS}"'
		if (length != 2 and length != 3)
			or (.[0] | type) != $array_type
			or (.[1] | type) != $object_type
			or (length == 3 and ((.[2] | type) != $array_type
				or any(.[2][]; type != $object_type or (.workflow_runs | type) != $array_type)))
		then error("invalid check-runs, commit-status, or workflow-runs response")
		else . end |
		.[0] as $pages | .[1] as $statuses | (if length == 3 then .[2] else [] end) as $wf_pages |
		"pending" as $pending | "in_progress" as $in_progress | "error" as $error |
		[
			$pages[]?.check_runs[]? | ((.conclusion // "") | ascii_downcase) as $run_conclusion | {
				source: "check_run",
				name: (.name // ""),
				app_slug: (.app.slug // ""),
				status: (if $run_conclusion != "" and .completed_at != null then $completed else ((.status // "") | ascii_downcase) end),
				conclusion: $run_conclusion,
				link: (.details_url // .html_url // ""),
				observed_at: (.completed_at // .started_at // ""),
				# GH#41682: check-run ids only increase, so they give creation order.
				order_id: (.id | if type == $number_type then . else 0 end)
			}
		] + [
			$statuses.statuses[]? | ((.state // "") | ascii_downcase) as $state | {
				source: "commit_status",
				name: (.context // ""),
				app_slug: "",
				creator_login: (.creator.login // ""),
				creator_type: (.creator.type // ""),
				status: (if $state == $pending then $in_progress else $completed end),
				conclusion: (if $state == $success then $success elif ($state == $failure or $state == $error) then $failure else "" end),
				link: (.target_url // ""),
				observed_at: (.updated_at // .created_at // ""),
				description: (.description // ""),
				order_id: 0
			}
		]
		| map(select(.name != ""))
		# GH#41682: the newest-created run supersedes older runs of the same
		# check, as in branch protection. Completion time is only a tie-breaker:
		# a superseded run that waited for a runner can finish after its rerun.
		| sort_by(.source, .name, .order_id, .observed_at)
		| group_by([.source, .name])
		| map(
			# Preserve the latest executed result so skipped reruns cannot hide advisory companions.
			. as $runs
			| ([$runs[] | select(.conclusion != $skipped)] | last) as $executed
			| ($executed // last) | del(.order_id)
		)
		| (
			[
				.[]
				| select(.source == "check_run" and .status != $completed)
				| (.link // "")
				| try capture("/actions/runs/(?<id>[0-9]+)(/|$)").id catch empty
			] | unique
		) as $active_run_ids
		| . + pmrc_active_workflow_runs($wf_pages; $active_run_ids; $pending; $in_progress)
		| pmrc_logical_families($in_progress)
	' 2>/dev/null) || {
		_pmrc_snapshot_log_failure "$repo_slug" "${PMRC_SUBJECT_HEAD_PREFIX}${head_sha:0:12}" "check-set parse"
		return 1
	}
	printf '%s\n' "$checks_json"
	return 0
}

_pmrc_snapshot_checks_json() {
	local repo_slug="$1"
	local head_sha="$2"
	local runs_pages="" statuses_json="" workflow_runs_pages="" checks_json=""

	local read_rc=0
	runs_pages=$(_pmrc_gh_read gh api "repos/${repo_slug}/commits/${head_sha}/check-runs?per_page=100" \
		--paginate --slurp 2>/dev/null) || read_rc=$?
	if [[ "$read_rc" -ne 0 ]]; then
		_pmrc_snapshot_log_failure "$repo_slug" "${PMRC_SUBJECT_HEAD_PREFIX}${head_sha:0:12}" "check-runs fetch"
		return "$read_rc"
	fi
	statuses_json=$(_pmrc_gh_read gh api "repos/${repo_slug}/commits/${head_sha}/status" 2>/dev/null) || read_rc=$?
	if [[ "$read_rc" -ne 0 ]]; then
		_pmrc_snapshot_log_failure "$repo_slug" "${PMRC_SUBJECT_HEAD_PREFIX}${head_sha:0:12}" "commit-status fetch"
		return "$read_rc"
	fi
	workflow_runs_pages=$(AIDEVOPS_GH_ROUTE_DECISION="pulse-snapshot-workflow-runs-rest" \
		_pmrc_gh_read gh api "repos/${repo_slug}/actions/runs?head_sha=${head_sha}&per_page=100" \
		--paginate --slurp 2>/dev/null) || read_rc=$?
	if [[ "$read_rc" -ne 0 ]]; then
		_pmrc_snapshot_log_failure "$repo_slug" "${PMRC_SUBJECT_HEAD_PREFIX}${head_sha:0:12}" "workflow-runs fetch"
		return "$read_rc"
	fi
	# Stream API documents over stdin instead of passing large check-run payloads
	# through --argjson, which can exceed the OS per-argument limit (GH#28164).
	checks_json=$(printf '%s\n%s\n%s\n' "$runs_pages" "$statuses_json" "$workflow_runs_pages" |
		_pmrc_normalize_snapshot_checks_json "$repo_slug" "$head_sha") || return 1
	printf '%s\n' "$checks_json"
	return 0
}

_pmrc_snapshot_bot_activity_json() {
	local repo_slug="$1"
	local pr_number="$2"
	local reviews="" issue_comments="" inline_comments="" activity=""
	# Retain gemini-code-assist only for historical review evidence.
	local bot_re="coderabbitai|gemini-code-assist|augment-code|augmentcode|copilot"

	reviews=$(_pmrc_gh_read gh api "repos/${repo_slug}/pulls/${pr_number}/reviews?per_page=100" \
		--paginate --slurp 2>/dev/null) || {
		_pmrc_snapshot_log_failure "$repo_slug" "${PMRC_SUBJECT_PR_PREFIX}${pr_number}" "reviews fetch"
		return 1
	}
	issue_comments=$(_pmrc_gh_read gh api "repos/${repo_slug}/issues/${pr_number}/comments?per_page=100" \
		--paginate --slurp 2>/dev/null) || {
		_pmrc_snapshot_log_failure "$repo_slug" "${PMRC_SUBJECT_PR_PREFIX}${pr_number}" "issue-comments fetch"
		return 1
	}
	inline_comments=$(_pmrc_gh_read gh api "repos/${repo_slug}/pulls/${pr_number}/comments?per_page=100" \
		--paginate --slurp 2>/dev/null) || {
		_pmrc_snapshot_log_failure "$repo_slug" "${PMRC_SUBJECT_PR_PREFIX}${pr_number}" "inline-comments fetch"
		return 1
	}
	# Stream all three paginated API documents over stdin. Review histories can
	# exceed Linux MAX_ARG_STRLEN, so none of these payloads may enter jq argv.
	activity=$(printf '%s\n%s\n%s\n' "$reviews" "$issue_comments" "$inline_comments" | jq -s \
		--arg bots "$bot_re" --arg array_type "$PMRC_JSON_ARRAY" '
		if length != 3
			or any(.[]; type != $array_type)
			or any(.[][]; type != $array_type)
		then error("invalid paginated bot-activity response")
		else . end |
		[
			.[0][][]?, .[1][][]?, .[2][][]?
			| select((.user.login // "") | test($bots; "i"))
			| (.updated_at // .submitted_at // .created_at // "")
			| select(. != "")
		] as $events
		| {count: ($events | length), latest_at: ($events | max // "")}
	' 2>/dev/null) || {
		_pmrc_snapshot_log_failure "$repo_slug" "${PMRC_SUBJECT_PR_PREFIX}${pr_number}" "bot-activity parse"
		return 1
	}
	printf '%s\n' "$activity"
	return 0
}
