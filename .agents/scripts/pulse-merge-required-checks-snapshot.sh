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

# Logical-family merge for _pmrc_normalize_snapshot_checks_json (a jq def kept
# outside the function body). It reads that call's --arg bindings: the
# maintainer and review-gate aliases fold into one stable family each.
# shellcheck disable=SC2016  # jq program is intentionally single-quoted.
_PMRC_JQ_LOGICAL_FAMILIES='
	def pmrc_logical_families($in_progress):
		map(. + {
			family: (
				if (.name == $maintainer or .name == $maintainer_display or .name == $maintainer_workflow) then $maintainer
				elif (.name == $review_gate or .name == $review_gate_workflow) then $review_gate
				else .name end
			),
			family_key: (
				if (.name == $maintainer or .name == $maintainer_display or .name == $maintainer_workflow) then $maintainer
				elif (.name == $review_gate or .name == $review_gate_workflow) then $review_gate
				else (.source + "\u0000" + .name) end
			)
		})
		| sort_by(.family_key, .name, .source)
		| group_by(.family_key)
		| map(
			. as $members
			| .[0].family as $family
			| if ($family == $maintainer or $family == $review_gate) then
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
				| ($latest | del(.family_key)) + {members: [$members[] | {name, source, app_slug, status, conclusion, link, observed_at}]}
			end
		)
		| sort_by(.name);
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
		--arg skipped "$PMRC_CHECK_SKIPPED" --arg neutral "$PMRC_CHECK_NEUTRAL" --arg maintainer "$PMRC_MAINTAINER_GATE" \
		--arg maintainer_display "$PMRC_MAINTAINER_GATE_DISPLAY" --arg maintainer_workflow "$PMRC_MAINTAINER_GATE_WORKFLOW" \
		--arg review_gate "$PMRC_REVIEW_BOT_GATE" --arg review_gate_workflow "$PMRC_REVIEW_BOT_GATE_WORKFLOW" \
		"${_PMRC_JQ_LOGICAL_FAMILIES}"'
		if length != 2 or (.[0] | type) != $array_type or (.[1] | type) != $object_type
		then error("invalid check-runs or commit-status response")
		else . end |
		.[0] as $pages | .[1] as $statuses |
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
	local runs_pages="" statuses_json="" checks_json=""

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
	# Stream API documents over stdin instead of passing large check-run payloads
	# through --argjson, which can exceed the OS per-argument limit (GH#28164).
	checks_json=$(printf '%s\n%s\n' "$runs_pages" "$statuses_json" |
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

#######################################
# Resolve whether active rulesets applying to a PR base branch require every
# review thread to be resolved. GitHub exposes the effective rules for a branch,
# so this does not rely on user-defined ruleset names or duplicate ref matching.
#
# Args: $1=repo_slug, $2=base_branch
# Stdout: true or false
# Returns: 0=requirement resolved, 1=API/parse error
#######################################
_pmrc_review_thread_resolution_required() {
	local repo_slug="$1"
	local base_branch="$2"
	local encoded_branch="" rules_json="" required=""

	[[ -n "$repo_slug" && -n "$base_branch" ]] || return 1
	encoded_branch=$(jq -nr --arg branch "$base_branch" '$branch | @uri') || return 1
	[[ -n "$encoded_branch" ]] || return 1
	rules_json=$(AIDEVOPS_GH_QUOTA_COST=1 \
		AIDEVOPS_GH_ROUTE_DECISION="pulse-effective-rules-rest" \
		_pmrc_gh_read gh api "repos/${repo_slug}/rules/branches/${encoded_branch}" 2>/dev/null) || {
		aidevops_log_line "[pulse-merge] pre-merge snapshot: effective rules fetch failed for ${repo_slug} branch ${base_branch} — failing closed (GH#28130)"
		return 1
	}
	# shellcheck disable=SC2016 # jq program, not a shell interpolation context.
	required=$(aidevops_run_with_log_stderr jq -r --arg array_type "$PMRC_JSON_ARRAY" '
		if type != $array_type then error("effective rules response must be an array")
		else [
			.[]?
			| select(.type == "pull_request")
			| (.parameters?.required_review_thread_resolution? // false)
		] | any
		end
	' <<<"$rules_json") || {
		aidevops_log_line "[pulse-merge] pre-merge snapshot: effective rules parse failed for ${repo_slug} branch ${base_branch} — failing closed (GH#28130)"
		return 1
	}
	case "$required" in
	true | false) printf '%s\n' "$required" ;;
	*) return 1 ;;
	esac
	return 0
}

_pmrc_snapshot_review_threads_clear() {
	local repo_slug="$1"
	local pr_number="$2"
	local base_branch="$3"
	local owner="${repo_slug%%/*}" name="${repo_slug##*/}" response="" counts="" has_next=""
	local total_count="" bot_count="" resolution_required="" reported_cost=""
	# Retain gemini-code-assist so unresolved historical bot threads stay typed.
	local bot_re="coderabbitai|gemini-code-assist|augment-code|augmentcode|copilot"
	# GH#40728: exact unresolved counts for the interactive-owned merge memo.
	_PMRC_LAST_REVIEW_THREAD_COUNTS=""

	# This fixed query has a documented/calibrated GraphQL cost of one point.
	# Request the operation-owned cost in the same response and fail closed if
	# GitHub ever changes that contract; exact-capture telemetry can therefore
	# attribute this otherwise irreducible GraphQL review-thread read without a
	# racy before/after pool delta (GH#27777).
	# shellcheck disable=SC2016
	response=$(AIDEVOPS_GH_GRAPHQL_COST_FROM_RESPONSE=1 AIDEVOPS_GH_ROUTE_DECISION="pulse-review-threads-exact-cost" \
		_pmrc_gh_read gh api graphql -F owner="$owner" -F name="$name" -F pr="$pr_number" -f query='
		query($owner: String!, $name: String!, $pr: Int!) {
			repository(owner: $owner, name: $name) {
				pullRequest(number: $pr) {
					reviewThreads(first: 100) {
						pageInfo { hasNextPage }
						nodes { isResolved comments(first: 1) { nodes { author { login } } } }
					}
				}
			}
			rateLimit { cost }
		}
	' 2>/dev/null) || return 1
	[[ -n "$response" ]] || return 1
	if ! printf '%s' "$response" | jq -e 'try (.data.repository.pullRequest != null) catch false' >/dev/null; then
		return 1
	fi
	reported_cost=$(printf '%s' "$response" | jq -r '.data.rateLimit.cost // empty') || return 1
	if [[ "$reported_cost" != "1" ]]; then
		aidevops_log_line "[pulse-merge] pre-merge snapshot: review-thread GraphQL cost contract changed for ${repo_slug} PR #${pr_number} — failing closed (GH#27777)"
		return 1
	fi
	has_next=$(printf '%s' "$response" | jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage // false') || return 1
	[[ "$has_next" == "false" ]] || return 1
	counts=$(printf '%s' "$response" | jq -r --arg bots "$bot_re" '
		[.data.repository.pullRequest.reviewThreads.nodes[]?
		| select((.isResolved // false) == false)] as $unresolved
		| [
			($unresolved | length),
			([$unresolved[]
				| select((.comments.nodes[0].author.login // "") | test($bots; "i"))
			] | length)
		] | @tsv
	') || return 1
	IFS=$'\t' read -r total_count bot_count <<<"$counts"
	[[ "$total_count" =~ ^[0-9]+$ && "$bot_count" =~ ^[0-9]+$ ]] || return 1
	_PMRC_LAST_REVIEW_THREAD_COUNTS="${repo_slug}#${pr_number}:${total_count}:${bot_count}"
	if [[ "$bot_count" -gt 0 ]]; then
		_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_REVIEW_BOT_THREADS"
		aidevops_log_line "[pulse-merge] pre-merge snapshot: PR #${pr_number} in ${repo_slug} has ${bot_count} unresolved review-bot thread(s) — merge blocked until resolved or classified (GH#27137)"
		return 1
	fi
	[[ "$total_count" -gt 0 ]] || return 0
	resolution_required=$(_pmrc_review_thread_resolution_required "$repo_slug" "$base_branch") || return 1
	if [[ "$resolution_required" == "$PMRC_BOOL_TRUE" ]]; then
		_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_REQUIRED_REVIEW_THREADS"
		aidevops_log_line "[pulse-merge] pre-merge snapshot: PR #${pr_number} in ${repo_slug} has ${total_count} unresolved review thread(s), and branch ${base_branch} requires thread resolution — merge blocked (GH#28130)"
		return 1
	fi
	return 0
}

