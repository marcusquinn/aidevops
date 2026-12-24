#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-merge-required-checks.sh — required-check terminal-state classifiers.

[[ -n "${_PULSE_MERGE_REQUIRED_CHECKS_LOADED:-}" ]] && return 0
_PULSE_MERGE_REQUIRED_CHECKS_LOADED=1
_PULSE_MERGE_REQUIRED_CHECKS_DIR="${BASH_SOURCE[0]%/*}"
# shellcheck source=lib/descriptor-safe-log.sh
source "${_PULSE_MERGE_REQUIRED_CHECKS_DIR}/lib/descriptor-safe-log.sh"
PMRC_CHECK_COMPLETED="completed"
PMRC_CHECK_SUCCESS="success"
PMRC_CHECK_NEUTRAL="neutral"
PMRC_CHECK_SKIPPED="skipped"
PMRC_CHECK_FAILURE="failure"
PMRC_BOOL_TRUE="true"
PMRC_JSON_ARRAY="array"
PMRC_JSON_NUMBER="number"
PMRC_JSON_OBJECT="object"
PMRC_JSON_STRING="string"
PMRC_RULESET_ACTIVE="active"
PMRC_RULESET_BRANCH="branch"
PMRC_RULESET_DISABLED="disabled"
PMRC_RULESET_EVALUATE="evaluate"
PMRC_RULESET_PUSH="push"
PMRC_RULESET_TAG="tag"
PMRC_MAINTAINER_GATE="maintainer-gate"
PMRC_MAINTAINER_GATE_DISPLAY="Maintainer Review & Assignee Gate"
PMRC_MAINTAINER_GATE_WORKFLOW="gate / Maintainer Review & Assignee Gate"
PMRC_REVIEW_BOT_GATE="review-bot-gate"
PMRC_REVIEW_BOT_GATE_WORKFLOW="gate / review-bot-gate"
PMRC_SUBJECT_HEAD_PREFIX="head "
PMRC_SUBJECT_PR_PREFIX="PR #"
PMRC_BLOCKER_REVIEW_BOT_THREADS="review-bot-threads"
PMRC_BLOCKER_REQUIRED_REVIEW_THREADS="required-review-threads"
PMRC_BLOCKER_MERGE_AUTHORITY="merge-authority"
PMRC_BLOCKER_REVIEW_GATE="review-gate"
PMRC_BLOCKER_CHECKS_ACTIVE="checks-active"
PMRC_BLOCKER_CHECKS_FAILED="checks-failed"
PMRC_BLOCKER_QUIET_PERIOD="quiet-period"
PMRC_BLOCKER_SNAPSHOT_UNAVAILABLE="snapshot-unavailable"
PMRC_BLOCKER_HEAD_CHANGED="head-changed"
PMRC_BLOCKER_PROSPECTIVE_TODO="prospective-todo"
: "${_PULSE_MERGE_PREFLIGHT_BLOCKING_CHECKS_JSON:=[]}"
: "${_PULSE_MERGE_PREFLIGHT_BLOCKING_NAMES:=}"
: "${_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND:=}"

# shellcheck source=./pulse-merge-required-checks-contexts.sh
# shellcheck disable=SC1091 # Sibling module resolved relative to this library.
source "${_PULSE_MERGE_REQUIRED_CHECKS_DIR}/pulse-merge-required-checks-contexts.sh"
# shellcheck source=./pulse-merge-required-checks-snapshot.sh
# shellcheck disable=SC1091 # Sibling module resolved relative to this library.
source "${_PULSE_MERGE_REQUIRED_CHECKS_DIR}/pulse-merge-required-checks-snapshot.sh"
# shellcheck source=./pulse-merge-required-checks-classification.sh
# shellcheck disable=SC1091 # Sibling module resolved relative to this library.
source "${_PULSE_MERGE_REQUIRED_CHECKS_DIR}/pulse-merge-required-checks-classification.sh"
# shellcheck source=./pulse-merge-required-checks-reviews.sh
# shellcheck disable=SC1091 # Sibling module resolved relative to this library.
source "${_PULSE_MERGE_REQUIRED_CHECKS_DIR}/pulse-merge-required-checks-reviews.sh"

_pmrc_ruleset_review_summary_valid() {
	local count=""
	[[ "$#" -eq 6 ]] || return 1
	for count in "$@"; do
		[[ "$count" =~ ^[0-9]+$ ]] || return 1
	done
	return 0
}

_pmrc_ruleset_review_summary() {
	local pr_author="$1"
	local expected_head_sha="$2"
	local required_current_head_count="$3"
	local empty_string=""
	local summary=""

	summary=$(jq -er --arg author "$pr_author" --arg empty "$empty_string" \
		--arg expected_head "$expected_head_sha" --argjson required_current_head "$required_current_head_count" \
		--arg array_type "$PMRC_JSON_ARRAY" --arg object_type "$PMRC_JSON_OBJECT" \
		--arg number_type "$PMRC_JSON_NUMBER" --arg string_type "$PMRC_JSON_STRING" '
		def review_state:
			(.state // $empty) | if type == $string_type then . else error("invalid review state") end;
		def state_changing:
			. == "APPROVED" or . == "CHANGES_REQUESTED" or . == "DISMISSED";
		def known_state:
			state_changing or . == "COMMENTED" or . == "PENDING";
		($author | ascii_downcase) as $author_login |
		if type != $array_type or any(.[]; type != $array_type) or any(.[][]?; type != $object_type) then
			error("invalid paginated reviews response")
		elif any(.[][]?;
			((review_state | known_state) | not)
			or ((review_state | state_changing) and (
				(.user | type) != $object_type
				or (.user.login | type) != $string_type
				or (.user.login | length) == 0
				or (.submitted_at | type) != $string_type
				or (.submitted_at | length) == 0
				or ((try (.submitted_at | fromdateiso8601) catch null) == null)
				or (.id | type) != $number_type
				or .id <= 0
				or (.id | floor) != .id
				or ($required_current_head > 0 and (
					(.commit_id | type) != $string_type
					or (.commit_id | length) == 0
				))
			))
		) then
			error("malformed state-changing review")
		else
			(length) as $page_count |
			[.[][]?] as $all_reviews |
			[$all_reviews[] | review_state as $state | select($state | state_changing) | {
				login: ((.user.login // $empty) | ascii_downcase),
				state: $state,
				submitted_epoch: ((.submitted_at // $empty) | fromdateiso8601),
				id: (.id // 0),
				commit_id: (.commit_id // $empty)
			} | select(.login != $empty)] as $state_changing_reviews |
			($state_changing_reviews
				| group_by(.login)
				| map(max_by([.submitted_epoch, .id]))
				| map(select(.login != $author_login))
				| map(select(.state == "APPROVED"))) as $approved_reviews |
			[
				($approved_reviews | length),
				($approved_reviews | map(select(.commit_id == $expected_head)) | length),
				$page_count,
				($all_reviews | length),
				($state_changing_reviews | length),
				($state_changing_reviews | map(select(.commit_id == $expected_head)) | length)
			]
			| @tsv
		end
	' 2>/dev/null) || return 1
	printf '%s' "$summary"
	return 0
}

_pmrc_gh_read() {
	local rc=0
	if declare -F _gh_with_timeout >/dev/null 2>&1; then
		_gh_with_timeout read "$@" || rc=$?
	else
		"$@" || rc=$?
	fi
	return "$rc"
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

# GH#42895: Qlty enforces account-wide monthly analysis minutes on personal
# accounts (including public repos) as well as private and organisation repos.
# Retain strict repo metadata validation so unavailable/malformed reads fail closed.
_pmrc_repo_has_qlty_credit_limit() {
	local repo_slug="$1" metadata=""
	metadata=$(gh api "repos/${repo_slug}" 2>/dev/null) || return 1
	jq -e '(.private | type) == "boolean"
		and (.owner.type == "User" or .owner.type == "Organization")' <<<"$metadata" >/dev/null 2>&1
	return $?
}

# Ignore only aged individual check runs after proving every required context
# has a passing terminal result. Missing or malformed evidence fails closed.
# GH#39166: passing matches the snapshot loop and branch protection
# (success, neutral, skipped), so path-filtered required workflows on
# planning-only PRs do not leave a hung advisory run blocking forever.
_pmrc_stale_pending_age() {
	local repo_slug="$1" head_sha="$2" checks_json="$3" required_json="$4" name="$5"
	local limit="${PULSE_MERGE_STALE_NONREQUIRED_PENDING_SECONDS:-3600}"
	local now="${PULSE_MERGE_NOW_EPOCH:-$(date +%s)}" started="" epoch="" commit_json=""
	[[ "$limit" =~ ^[0-9]+$ && "$now" =~ ^[0-9]+$ ]] || return 1
	jq -e --argjson required "$required_json" --arg completed "$PMRC_CHECK_COMPLETED" \
		--arg success "$PMRC_CHECK_SUCCESS" --arg neutral "$PMRC_CHECK_NEUTRAL" --arg skipped "$PMRC_CHECK_SKIPPED" '
		. as $checks | all($required[]; . as $context |
			any($checks[]; (.name == $context or any(.members[]?; .name == $context))
				and .status == $completed
				and (.conclusion == $success or .conclusion == $neutral or .conclusion == $skipped)))
	' <<<"$checks_json" >/dev/null 2>&1 || return 1
	started=$(jq -er --arg name "$name" --arg maintainer "$PMRC_MAINTAINER_GATE" --arg review "$PMRC_REVIEW_BOT_GATE" '
		[.[] | select(.name == $name and .source == "check_run" and .family != $maintainer and .family != $review)
		| .observed_at // ""] | if length == 1 then .[0] else error("ambiguous check") end
	' <<<"$checks_json" 2>/dev/null) || return 1
	if [[ -z "$started" ]]; then
		[[ -n "$head_sha" ]] || return 1
		commit_json=$(_pmrc_gh_read gh api "repos/${repo_slug}/commits/${head_sha}" 2>/dev/null) || return 1
		started=$(jq -r '.commit.committer.date // ""' <<<"$commit_json") || return 1
	fi
	epoch=$(_pmrc_iso_to_epoch "$started") || return 1
	[[ "$epoch" =~ ^[0-9]+$ && "$now" -ge "$epoch" && $((now - epoch)) -gt "$limit" ]] || return 1
	printf '%s\n' "$((now - epoch))"
	return 0
}

_pmrc_snapshot_checks_acceptable() {
	local repo_slug="$1"
	local pr_number="$2"
	local checks_json="$3"
	local required_contexts="$4"
	local evidence_json="${5:-}"
	local head_sha="${6:-}"
	local required_json="" configured_contexts_json="" human_gate_contexts_json="" rows="" name="" informational="" family="" status="" conclusion="" required="" members="" link=""
	local blocking_names="" diagnostic_names=""
	local blockers=0 pending=0 advisory=0
	_PULSE_MERGE_PREFLIGHT_BLOCKING_CHECKS_JSON="[]"
	_PULSE_MERGE_PREFLIGHT_BLOCKING_NAMES=""

	required_json=$(printf '%s' "$required_contexts" | jq -Rsc '[split("\n")[] | select(length > 0)]') || return 1
	_pmrc_snapshot_load_configured_contexts "$repo_slug" "$pr_number" \
		configured_contexts_json human_gate_contexts_json || return 1
	rows=$(_pmrc_snapshot_check_rows "$checks_json" "$required_json") || return 1
	while IFS=$'\t' read -r name informational family status conclusion required members link; do
		[[ -n "$name" ]] || continue
		if [[ "$family" == "$PMRC_MAINTAINER_GATE" && "$conclusion" == "$PMRC_CHECK_FAILURE" ]]; then
			if declare -F _ci_check_url_has_infra_failure_log >/dev/null 2>&1 &&
				_ci_check_url_has_infra_failure_log "$repo_slug" "$link"; then
				_pmrc_rerun_infrastructure_check "$repo_slug" "$pr_number" "$name" "$link" || true
				echo "[pulse-merge] pre-merge snapshot: maintainer-gate family has a proven infrastructure failure for PR #${pr_number} in ${repo_slug} — code repair suppressed; merge blocked pending rerun" >>"$LOGFILE"
				blockers=$((blockers + 1))
				continue
			fi
			echo "[pulse-merge] pre-merge snapshot: maintainer-gate family is terminal-failure for PR #${pr_number} in ${repo_slug}; aliases=${members}, required=${required}, active_alias_present=$([[ "$status" != "$PMRC_CHECK_COMPLETED" ]] && printf true || printf false) — merge blocked" >>"$LOGFILE"
			blockers=$((blockers + 1))
			continue
		fi
		if [[ "$status" != "$PMRC_CHECK_COMPLETED" || -z "$conclusion" ]]; then
			_pmrc_pending_is_ignored "$name" "$informational" "$required" "$repo_slug" "$pr_number" "$checks_json" "$required_json" "$head_sha" && continue
			pending=$((pending + 1))
			continue
		fi
		case "$conclusion" in
		success | neutral | skipped) continue ;;
		esac
		if _pmrc_is_superseded_forge_recorder "$name" "$conclusion" "$required" "$repo_slug" "$pr_number" "$link"; then
			advisory=$((advisory + 1))
			continue
		fi
		if [[ "$conclusion" == cancelled ]]; then
			if _pmrc_is_superseded_cancelled_check "$name" "$conclusion" "$required" "$family" "$repo_slug" "$pr_number" "$head_sha" "$link"; then
				advisory=$((advisory + 1))
				continue
			fi
			_pmrc_rerun_cancelled_check "$repo_slug" "$pr_number" "$head_sha" "$link" || true
			aidevops_log_line "[pulse-merge] pre-merge snapshot: cancelled check '${name}' is terminal-cancelled for PR #${pr_number} in ${repo_slug} (required=${required}) — merge blocked (GH#43692)"
			diagnostic_names="${diagnostic_names}${name}"$'\n'
			blockers=$((blockers + 1))
			continue
		fi
		if [[ "$family" == "$PMRC_MAINTAINER_GATE" ]]; then
			echo "[pulse-merge] pre-merge snapshot: maintainer-gate family is terminal-${conclusion} for PR #${pr_number} in ${repo_slug}; aliases=${members}, required=${required} — merge blocked" >>"$LOGFILE"
			blockers=$((blockers + 1))
		elif [[ "$required" == "$PMRC_BOOL_TRUE" && "$members" == "${name}@commit_status" ]] &&
			_pmrc_is_quota_exhausted_status_failure "$name" "$checks_json" "$repo_slug"; then
			echo "[pulse-merge] pre-merge snapshot: required provider status '${name}' did not run because the provider quota is spent for PR #${pr_number} in ${repo_slug} — code repair suppressed; native required check remains blocking (GH#34089)" >>"$LOGFILE"
			blockers=$((blockers + 1))
		elif [[ "$required" == "$PMRC_BOOL_TRUE" ]] &&
			declare -F _ci_check_url_has_infra_failure_log >/dev/null 2>&1 &&
			_ci_check_url_has_infra_failure_log "$repo_slug" "$link"; then
			_pmrc_rerun_infrastructure_check "$repo_slug" "$pr_number" "$name" "$link" || true
			echo "[pulse-merge] pre-merge snapshot: required check '${name}' has a proven infrastructure failure for PR #${pr_number} in ${repo_slug} — code repair suppressed; merge blocked pending rerun" >>"$LOGFILE"
			blockers=$((blockers + 1))
		elif [[ "$required" == "$PMRC_BOOL_TRUE" ]]; then
			echo "[pulse-merge] pre-merge snapshot: required check '${name}' is terminal-${conclusion} for PR #${pr_number} in ${repo_slug} (GH#27137)" >>"$LOGFILE"
			blocking_names="${blocking_names}${name}"$'\n'
			blockers=$((blockers + 1))
		elif _pmrc_is_configured_human_gate "$name" "$human_gate_contexts_json"; then
			# GH#41491: a label/approval gate waits for a human, not code. Block
			# the merge but export no repair evidence, so no CI-repair session or
			# durable fallback can close an otherwise-green PR. Checked before the
			# advisory classifiers so the human gate can never be ignored.
			echo "[pulse-merge] pre-merge snapshot: configured human-gate check '${name}' is terminal-${conclusion} for PR #${pr_number} in ${repo_slug} — awaiting human approval; merge blocked, CI repair suppressed (GH#41491)" >>"$LOGFILE"
			blockers=$((blockers + 1))
		elif _pmrc_nonrequired_failure_is_advisory "$name" "$members" "$link" "$checks_json" \
			"$configured_contexts_json" "$evidence_json" "$repo_slug" "$pr_number" "$head_sha"; then
			advisory=$((advisory + 1))
		else
			echo "[pulse-merge] pre-merge snapshot: unclassified non-required check '${name}' is terminal-${conclusion} for PR #${pr_number} in ${repo_slug} — merge blocked (GH#27137)" >>"$LOGFILE"
			blocking_names="${blocking_names}${name}"$'\n'
			blockers=$((blockers + 1))
		fi
	done <<<"$rows"
	_pmrc_export_blocking_checks "$blocking_names" "$checks_json" "$diagnostic_names"
	if [[ "$pending" -gt 0 || "$blockers" -gt 0 ]]; then
		if [[ "$blockers" -gt 0 ]]; then
			_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_CHECKS_FAILED"
		else
			_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_CHECKS_ACTIVE"
		fi
		echo "[pulse-merge] pre-merge snapshot: PR #${pr_number} in ${repo_slug} not ready (active=${pending}, blocking_failures=${blockers}, advisory_failures=${advisory}) (GH#27137)" >>"$LOGFILE"
		return 1
	fi
	echo "[pulse-merge] pre-merge snapshot: terminal check set accepted for PR #${pr_number} in ${repo_slug} (advisory_failures=${advisory}) (GH#27137)" >>"$LOGFILE"
	return 0
}

_pmrc_snapshot_review_gate_fresh() {
	local repo_slug="$1"
	local pr_number="$2"
	local checks_json="$3"
	local activity_json="$4"
	local live_gate_evidence="${5:-}"
	local gate_at="" activity_at="" evidence_at="" gate_epoch="" activity_epoch="" evidence_epoch=""

	gate_at=$(jq -r --arg completed "$PMRC_CHECK_COMPLETED" --arg success "$PMRC_CHECK_SUCCESS" '[.[]? | select((.name == "review-bot-gate" or .name == "gate / review-bot-gate") and .status == $completed and .conclusion == $success) | .observed_at | select(. != "")] | max // ""' <<<"$checks_json") || return 1
	activity_at=$(jq -r '.latest_at // ""' <<<"$activity_json") || return 1
	if [[ -n "$activity_at" ]]; then
		activity_epoch=$(_pmrc_iso_to_epoch "$activity_at") || return 1
	fi
	if [[ -n "$live_gate_evidence" ]]; then
		evidence_at=$(jq -r '.observed_at // ""' <<<"$live_gate_evidence") || return 1
		if [[ -n "$evidence_at" ]]; then
			evidence_epoch=$(_pmrc_iso_to_epoch "$evidence_at") || return 1
		fi
	fi
	if [[ -z "$gate_at" ]]; then
		#aidevops:trust-boundary — the live helper ran for this exact PR/head, and
		# the caller immediately revalidates that head before reaching this check.
		# Its caller-observed timestamp must also cover the latest bot activity so
		# activity racing after the live helper remains fail-closed.
		if [[ "$evidence_epoch" =~ ^[0-9]+$ ]] &&
			{ [[ -z "$activity_epoch" ]] || [[ "$evidence_epoch" -ge "$activity_epoch" ]]; }; then
			echo "[pulse-merge] pre-merge snapshot: accepted live review-bot gate bound to the current head for PR #${pr_number} in ${repo_slug}; no status context is installed (GH#27483)" >>"$LOGFILE"
			return 0
		fi
		echo "[pulse-merge] pre-merge snapshot: no successful review-bot gate is bound to the current head for PR #${pr_number} in ${repo_slug} (GH#27137)" >>"$LOGFILE"
		return 1
	fi
	[[ -z "$activity_at" ]] && return 0
	gate_epoch=$(_pmrc_iso_to_epoch "$gate_at") || return 1
	if [[ "$activity_epoch" -gt "$gate_epoch" ]]; then
		#aidevops:trust-boundary — permitted live evidence is bound to the exact
		# current head. Accept it only when it was observed after the latest bot
		# activity; otherwise retain the stale-status fail-closed decision.
		if [[ "$evidence_epoch" =~ ^[0-9]+$ && "$evidence_epoch" -ge "$activity_epoch" ]]; then
			echo "[pulse-merge] pre-merge snapshot: accepted current-head live review evidence observed after the stale status context for PR #${pr_number} in ${repo_slug} (status_gate=${gate_at}, latest_review_activity=${activity_at}, live_evidence=${evidence_at})" >>"$LOGFILE"
			return 0
		fi
		echo "[pulse-merge] pre-merge snapshot: review-bot gate is stale for PR #${pr_number} in ${repo_slug} (gate=${gate_at}, latest_review_activity=${activity_at}) (GH#27137)" >>"$LOGFILE"
		return 1
	fi
	return 0
}

_pmrc_snapshot_quiet_period_passes() {
	local repo_slug="$1"
	local pr_number="$2"
	local checks_json="$3"
	local activity_json="$4"
	local quiet_seconds="${PULSE_MERGE_QUIET_PERIOD_SECONDS:-30}"
	local now_epoch="${PULSE_MERGE_NOW_EPOCH:-$(date +%s)}" latest_at="" latest_epoch="" age=""

	[[ "$quiet_seconds" =~ ^[0-9]+$ ]] || quiet_seconds=30
	latest_at=$(jq -nr --argjson checks "$checks_json" --argjson activity "$activity_json" '[
		($checks[]?.observed_at // ""), ($activity.latest_at // "")
	] | map(select(. != "")) | max // ""') || return 1
	[[ -n "$latest_at" ]] || return 0
	latest_epoch=$(_pmrc_iso_to_epoch "$latest_at") || return 1
	[[ "$now_epoch" =~ ^[0-9]+$ ]] || return 1
	age=$((now_epoch - latest_epoch))
	if [[ "$age" -lt "$quiet_seconds" ]]; then
		echo "[pulse-merge] pre-merge snapshot: PR #${pr_number} in ${repo_slug} has been quiet for ${age}s; ${quiet_seconds}s required (GH#27137)" >>"$LOGFILE"
		return 1
	fi
	return 0
}

_pulse_merge_preflight_snapshot_gate() {
	local repo_slug="$1"
	local pr_number="$2"
	local expected_head_sha="$3"
	local live_gate_evidence="${_PULSE_REVIEW_GATE_EVIDENCE:-}"
	local pr_json="" pr_coordinates="" current_head_sha="" base_branch="" required_contexts="" checks_json="" activity_json=""
	_PULSE_MERGE_PREFLIGHT_BLOCKING_CHECKS_JSON="[]"
	_PULSE_MERGE_PREFLIGHT_BLOCKING_NAMES=""
	_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND=""

	pr_json=$(_pmrc_gh_read gh api "repos/${repo_slug}/pulls/${pr_number}" 2>/dev/null) || {
		_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_SNAPSHOT_UNAVAILABLE"
		_pmrc_snapshot_log_failure "$repo_slug" "${PMRC_SUBJECT_PR_PREFIX}${pr_number}" "pull-request fetch"
		return 1
	}
	if [[ -z "$pr_json" ]]; then
		_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_SNAPSHOT_UNAVAILABLE"
		_pmrc_snapshot_log_failure "$repo_slug" "${PMRC_SUBJECT_PR_PREFIX}${pr_number}" "pull-request parse"
		return 1
	fi
	pr_coordinates=$(jq -r '[(.head.sha // ""), (.base.ref // "")] | join("\u001f")' <<<"$pr_json") || {
		_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_SNAPSHOT_UNAVAILABLE"
		_pmrc_snapshot_log_failure "$repo_slug" "${PMRC_SUBJECT_PR_PREFIX}${pr_number}" "pull-request parse"
		return 1
	}
	IFS=$'\x1f' read -r current_head_sha base_branch <<<"$pr_coordinates"
	if [[ -z "$current_head_sha" || "$current_head_sha" != "$expected_head_sha" ]]; then
		_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_HEAD_CHANGED"
		echo "[pulse-merge] pre-merge snapshot: head changed for PR #${pr_number} in ${repo_slug} (expected=${expected_head_sha:-unknown}, current=${current_head_sha:-unknown}) — prior gate state revoked (GH#27137)" >>"$LOGFILE"
		return 1
	fi
	required_contexts=$(_pmrc_pr_base_required_contexts "$repo_slug" "$pr_number" "$base_branch") || {
		_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_SNAPSHOT_UNAVAILABLE"
		_pmrc_snapshot_log_failure "$repo_slug" "${PMRC_SUBJECT_PR_PREFIX}${pr_number}" "required-context lookup"
		return 1
	}
	local snapshot_rc=0
	checks_json=$(_pmrc_snapshot_checks_with_retry "$repo_slug" "$current_head_sha") || snapshot_rc=$?
	if [[ "$snapshot_rc" -ne 0 ]]; then
		_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_SNAPSHOT_UNAVAILABLE"
		if [[ "$snapshot_rc" -eq 75 || "$snapshot_rc" -eq 124 ]]; then
			_pmrc_prioritize_snapshot_retry "$repo_slug" "$pr_number" "$snapshot_rc"
		fi
		return 1
	fi
	if declare -F _pmp_record_same_pass_check_evidence >/dev/null 2>&1; then
		_pmp_record_same_pass_check_evidence "$repo_slug" "$current_head_sha" "$checks_json" || true
	fi
	activity_json=$(_pmrc_snapshot_bot_activity_json "$repo_slug" "$pr_number") || {
		_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_SNAPSHOT_UNAVAILABLE"
		return 1
	}
	_pmrc_review_evidence_permits_advisory "$live_gate_evidence" "$repo_slug" "$pr_number" "$current_head_sha" || live_gate_evidence=""
	if ! _pmrc_snapshot_review_gate_fresh "$repo_slug" "$pr_number" "$checks_json" "$activity_json" "$live_gate_evidence"; then
		_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_REVIEW_GATE"
		return 1
	fi
	if ! _pmrc_snapshot_review_threads_clear "$repo_slug" "$pr_number" "$base_branch"; then
		[[ -n "$_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND" ]] ||
			_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_SNAPSHOT_UNAVAILABLE"
		return 1
	fi
	if ! _pmrc_snapshot_checks_acceptable \
		"$repo_slug" "$pr_number" "$checks_json" "$required_contexts" \
		"$live_gate_evidence" "$current_head_sha"; then
		[[ -n "$_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND" ]] ||
			_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_CHECKS_FAILED"
		_pmrc_record_preflight_check_mismatch
		return 1
	fi
	if ! _pmrc_snapshot_quiet_period_passes "$repo_slug" "$pr_number" "$checks_json" "$activity_json"; then
		_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_QUIET_PERIOD"
		return 1
	fi
	echo "[pulse-merge] pre-merge snapshot: current head ${current_head_sha:0:12}, fresh review gate, merge-policy-compatible review threads, terminal checks, and quiet period verified for PR #${pr_number} in ${repo_slug} (GH#27137)" >>"$LOGFILE"
	return 0
}

#######################################
# Normalize the exact required-check read used by the PR-level fallback.
# Args: $1=repo_slug, $2=pr_number
# Stdout: checks JSON
# Returns: 0=usable JSON or canonical no-required result, 2=API/parse error
#######################################
_pmrc_exact_required_checks_json() {
	local repo_slug="$1"
	local pr_number="$2"
	local checks_json="" checks_exit=0
	local checks_stderr="" checks_stderr_file=""

	checks_stderr_file=$(mktemp "${TMPDIR:-/tmp}/aidevops-pulse-required-checks.XXXXXX") || return 2
	checks_json=$(gh_pr_checks_exact_json "$repo_slug" "$pr_number" required \
		2>"$checks_stderr_file") || checks_exit=$?
	checks_stderr=$(<"$checks_stderr_file")
	rm -f "$checks_stderr_file"
	if [[ "$checks_exit" -eq 1 && -z "$checks_json" && "$checks_stderr" =~ ^no\ required\ checks\ reported\ on\ the\ \'[^\']+\'\ branch$ ]]; then
		printf '[]\n'
		return 0
	fi
	if [[ "$checks_exit" -ne 0 && -z "$checks_json" ]]; then
		return 2
	fi
	[[ -z "$checks_stderr" ]] || return 2
	if [[ -z "$checks_json" || "$checks_json" == "null" || "$checks_json" == "[]" ]]; then
		if [[ "$checks_exit" -ne 0 ]]; then
			return 2
		fi
		printf '[]\n'
		return 0
	fi
	printf '%s\n' "$checks_json"
	return 0
}

#######################################
# Fallback required-check verification for repositories where the classic branch
# protection endpoint and repository-rulesets endpoint expose no contexts, but
# GitHub still reports PR-level required checks (for example org-level rulesets).
#
# Args: $1=repo_slug, $2=pr_number
# Returns: 0=all reported required checks passing or none reported,
#          1=at least one reported required check is not passing,
#          2=API/parse error
#######################################
_check_required_pr_checks_passing_fallback() {
	local repo_slug="$1"
	local pr_number="$2"

	local checks_json=""
	checks_json=$(_pmrc_exact_required_checks_json "$repo_slug" "$pr_number") || return 2
	if [[ "$checks_json" == "[]" ]]; then
		printf '[]\n'
		return 0
	fi

	local nonpassing_count="" _pc_exit=0
	nonpassing_count=$(printf '%s' "$checks_json" |
		jq '[.[]? | select((.bucket // "") != "pass")] | length' 2>/dev/null)
	_pc_exit=$?
	if [[ $_pc_exit -ne 0 || -z "$nonpassing_count" ]]; then
		return 2
	fi

	if [[ "$nonpassing_count" -gt 0 ]]; then
		local stale_gate_pending_count="" _sg_exit=0
		stale_gate_pending_count=$(printf '%s' "$checks_json" | jq --arg stable "$PMRC_MAINTAINER_GATE" --arg legacy "$PMRC_MAINTAINER_GATE_DISPLAY" '
			"pass" as $pass | "PENDING" as $pending |
			[.[]?
			| (.name // "") as $name
			| select((.bucket // "") != $pass)
			| select(((.state // "") | ascii_upcase) == $pending)
			| select($name == $stable or $name == $legacy)
		] | length' 2>/dev/null)
		_sg_exit=$?
		if [[ $_sg_exit -ne 0 || -z "$stale_gate_pending_count" ]]; then
			return 2
		fi

		if [[ "$stale_gate_pending_count" -eq "$nonpassing_count" ]]; then
			local pr_sha="" rollup_json="" gate_pass_count="" _gp_exit=0
			if declare -F gh_pr_view >/dev/null 2>&1; then
				pr_sha=$(gh_pr_view "$pr_number" --repo "$repo_slug" \
					--json headRefOid --jq '.headRefOid // ""' 2>/dev/null) || pr_sha=""
			else
				pr_sha=$(_pmrc_gh_read gh pr view "$pr_number" --repo "$repo_slug" \
					--json headRefOid --jq '.headRefOid // ""' 2>/dev/null) || pr_sha=""
			fi
			if [[ -n "$pr_sha" ]]; then
				local status_json="" pending_gate_status_count="" _ps_exit=0
				status_json=$(_pmrc_gh_read gh api "repos/${repo_slug}/commits/${pr_sha}/status" 2>/dev/null) || status_json=""
				if [[ -n "$status_json" && "$status_json" != null ]]; then
					pending_gate_status_count=$(jq --arg stable "$PMRC_MAINTAINER_GATE" --arg legacy "$PMRC_MAINTAINER_GATE_DISPLAY" '
						[.statuses[]?
						| (.context // "") as $name
						| select(($name == $stable or $name == $legacy)
							and (((.state // "") | ascii_downcase) == "pending"))
						] | length' <<<"$status_json" 2>/dev/null)
					_ps_exit=$?
					if [[ $_ps_exit -ne 0 || -z "$pending_gate_status_count" ]]; then
						return 2
					fi
					if [[ "$pending_gate_status_count" -gt 0 ]]; then
						return 1
					fi
				fi
			fi
			if [[ -n "$pr_sha" ]] && declare -F gh_pr_check_runs_rest >/dev/null 2>&1; then
				rollup_json=$(gh_pr_check_runs_rest "$repo_slug" "$pr_sha" 2>/dev/null) || rollup_json=""
				if [[ -n "$rollup_json" && "$rollup_json" != null ]]; then
					gate_pass_count=$(jq '
						"gate / Maintainer Review & Assignee Gate" as $gate |
						"success" as $ok | "neutral" as $neutral |
						"skipped" as $skipped |
						[.[]?
						| select((.name // "") == $gate)
						| ((.conclusion // "") | ascii_downcase) as $conclusion
						| select($conclusion == $ok or $conclusion == $neutral
							or $conclusion == $skipped)
					] | length' <<<"$rollup_json" 2>/dev/null)
					_gp_exit=$?
					if [[ $_gp_exit -eq 0 && "$gate_pass_count" =~ ^[0-9]+$ &&
						"$gate_pass_count" -gt 0 ]]; then
						return 0
					fi
				fi
			fi
		fi
		return 1
	fi
	return 0
}

#######################################
# Resolve the maximum approval count and current-head approval count from active
# rulesets matching the repository default branch. This is separate from
# required status checks: GitHub stores ruleset approval requirements under
# pull_request rules, not as CI contexts, so an empty status context list is not
# enough to allow a merge.
#
# Args: $1=repo_slug, $2=default_branch, $3=optional pre-fetched rulesets JSON
# Stdout: tab-separated maximum required approvals and current-head approvals
# Returns: 0=requirement resolved, 1=ruleset API/parse error
#######################################
_ruleset_required_review_policy_for_default_branch() {
	local repo_slug="$1"
	local default_branch="$2"
	local rulesets_json="${3:-}"
	local rulesets_rc=0

	if [[ -z "$rulesets_json" ]]; then
		rulesets_json=$(_pmrc_gh_read gh api "repos/${repo_slug}/rulesets" 2>&1) || rulesets_rc=$?
		if [[ "$rulesets_rc" -ne 0 ]]; then
			_pmrc_emit_local_deferral "$rulesets_json"
			# GH#32951: private repos on plans without rulesets cannot carry a
			# ruleset approval policy, so the plan-unsupported 403 is a
			# definitive "none", matching the required-contexts path (GH#29484).
			if _pmrc_private_plan_feature_unavailable "$rulesets_json"; then
				aidevops_log_line "[pulse-merge] _ruleset_required_review_policy_for_default_branch: rulesets unavailable for ${repo_slug} on the private plan (HTTP 403) — no ruleset approval policy (GH#32951)"
				printf '0\t0'
				return 0
			fi
			aidevops_log_line "[pulse-merge] _ruleset_required_review_policy_for_default_branch: rulesets list failed for ${repo_slug} — caller will fail closed (GH#24577)"
			return 1
		fi
	fi
	if ! _pmrc_rulesets_list_schema_valid "$rulesets_json"; then
		aidevops_log_line "[pulse-merge] _ruleset_required_review_policy_for_default_branch: rulesets list parse failed for ${repo_slug} — caller will fail closed (GH#30638)"
		return 1
	fi
	[[ "$rulesets_json" != "[]" ]] || {
		printf '0\t0'
		return 0
	}

	local active_ids=""
	# shellcheck disable=SC2016  # jq variables are not shell expansions.
	active_ids=$(printf '%s' "$rulesets_json" | aidevops_run_with_log_stderr jq -r \
		--arg active "$PMRC_RULESET_ACTIVE" --arg branch "$PMRC_RULESET_BRANCH" \
		'.[] | select(.enforcement == $active and .target == $branch) | .id') || {
		aidevops_log_line "[pulse-merge] _ruleset_required_review_policy_for_default_branch: rulesets list parse failed for ${repo_slug} — caller will fail closed (GH#24577)"
		return 1
	}
	[[ -n "$active_ids" ]] || {
		printf '0\t0'
		return 0
	}

	local max_required=0
	local max_current_head_required=0
	local id="" detail="" include_patterns="" exclude_patterns="" pattern=""
	local matches_default=0 excluded_default=0 policy="" approval_count="" current_head_required=""
	while IFS= read -r id; do
		[[ -n "$id" ]] || continue
		detail=$(_pmrc_gh_read gh api "repos/${repo_slug}/rulesets/${id}" 2>/dev/null) || {
			aidevops_log_line "[pulse-merge] _ruleset_required_review_policy_for_default_branch: ruleset detail ${id} failed for ${repo_slug} — caller will fail closed (GH#24577)"
			return 1
		}
		if ! _pmrc_branch_ruleset_detail_schema_valid "$detail" "$id"; then
			aidevops_log_line "[pulse-merge] _ruleset_required_review_policy_for_default_branch: ruleset detail ${id} parse failed for ${repo_slug} — caller will fail closed (GH#30638)"
			return 1
		fi
		include_patterns=$(printf '%s' "$detail" | aidevops_run_with_log_stderr jq -r '.conditions.ref_name.include | .[]') || return 1
		exclude_patterns=$(printf '%s' "$detail" | aidevops_run_with_log_stderr jq -r '.conditions.ref_name.exclude // [] | .[]') || return 1

		matches_default=0
		while IFS= read -r pattern; do
			[[ -n "$pattern" ]] || continue
			_ruleset_ref_matches_default_branch "$pattern" "$default_branch" || continue
			matches_default=1
			break
		done <<<"$include_patterns"
		[[ "$matches_default" -eq 1 ]] || continue

		excluded_default=0
		while IFS= read -r pattern; do
			[[ -n "$pattern" ]] || continue
			_ruleset_ref_matches_default_branch "$pattern" "$default_branch" || continue
			excluded_default=1
			break
		done <<<"$exclude_patterns"
		[[ "$excluded_default" -eq 0 ]] || continue

		policy=$(_ruleset_pull_request_policy_from_detail "$detail") || {
			aidevops_log_line "[pulse-merge] _ruleset_required_review_policy_for_default_branch: pull-request policy parse failed for ruleset ${id} in ${repo_slug} — caller will fail closed (GH#30638)"
			return 1
		}
		IFS=$'\t' read -r approval_count current_head_required <<<"$policy"
		if [[ ! "$approval_count" =~ ^[0-9]+$ || ! "$current_head_required" =~ ^[0-9]+$ ]]; then
			aidevops_log_line "[pulse-merge] _ruleset_required_review_policy_for_default_branch: invalid policy aggregate for ruleset ${id} in ${repo_slug} — caller will fail closed (GH#30638)"
			return 1
		fi
		[[ "$approval_count" -gt "$max_required" ]] && max_required="$approval_count"
		[[ "$current_head_required" -gt "$max_current_head_required" ]] && max_current_head_required="$current_head_required"
	done <<<"$active_ids"

	printf '%s\t%s' "$max_required" "$max_current_head_required"
	return 0
}

#######################################
# Resolve only the maximum approval count for callers that do not evaluate
# review freshness themselves.
#
# Args: $1=repo_slug, $2=default_branch, $3=optional pre-fetched rulesets JSON
# Stdout: integer maximum required_approving_review_count (0 when none)
# Returns: 0=requirement resolved, 1=ruleset API/parse error
#######################################
_ruleset_required_review_count_for_default_branch() {
	local repo_slug="$1"
	local default_branch="$2"
	local rulesets_json="${3:-}"
	local policy="" required_count="" current_head_required=""
	policy=$(_ruleset_required_review_policy_for_default_branch "$repo_slug" "$default_branch" "$rulesets_json") || return 1
	IFS=$'\t' read -r required_count current_head_required <<<"$policy"
	[[ "$required_count" =~ ^[0-9]+$ && "$current_head_required" =~ ^[0-9]+$ ]] || return 1
	printf '%s' "$required_count"
	return 0
}

#######################################
# Verify active ruleset pull_request approval requirements for one PR.
#
# Args: $1=repo_slug, $2=pr_number, $3=pr_author, $4=expected_head_sha
# Returns: 0=passes/no ruleset approval requirement, 1=missing/unverifiable
#######################################
_check_ruleset_required_reviews_passing() {
	local repo_slug="$1"
	local pr_number="$2"
	local pr_author="$3"
	local expected_head_sha="${4:-}"

	local default_branch="" policy="" required_count="" required_current_head_count=""
	default_branch=$(_pmrc_gh_read gh api "repos/${repo_slug}" --jq '.default_branch' 2>/dev/null) || default_branch=""
	if [[ -z "$default_branch" ]]; then
		echo "[pulse-merge] _check_ruleset_required_reviews_passing: failed to resolve default branch for ${repo_slug} — failing closed (GH#24577)" >>"$LOGFILE"
		return 1
	fi
	policy=$(_ruleset_required_review_policy_for_default_branch "$repo_slug" "$default_branch") || return 1
	IFS=$'\t' read -r required_count required_current_head_count <<<"$policy"
	if [[ ! "$required_count" =~ ^[0-9]+$ || ! "$required_current_head_count" =~ ^[0-9]+$ ]]; then
		echo "[pulse-merge] _check_ruleset_required_reviews_passing: invalid ruleset approval policy for ${repo_slug} — failing closed (GH#30638)" >>"$LOGFILE"
		return 1
	fi
	[[ "$required_count" -eq 0 ]] && return 0
	if [[ -z "$pr_author" ]]; then
		echo "[pulse-merge] _check_ruleset_required_reviews_passing: PR #${pr_number} in ${repo_slug} has no verifiable author — failing closed (GH#30586)" >>"$LOGFILE"
		return 1
	fi
	if [[ "$required_current_head_count" -gt 0 && -z "$expected_head_sha" ]]; then
		echo "[pulse-merge] _check_ruleset_required_reviews_passing: PR #${pr_number} in ${repo_slug} requires current-head approval but has no expected head — failing closed (GH#30638)" >>"$LOGFILE"
		return 1
	fi

	local reviews_pages="" approval_counts="" approved_count="" current_head_approved_count=""
	local review_page_count="" review_total_count="" state_changing_count="" current_head_state_count="" review_payload_bytes=""
	reviews_pages=$(AIDEVOPS_GH_ROUTE_DECISION="pulse-ruleset-reviews-rest" \
		_pmrc_gh_read gh api "repos/${repo_slug}/pulls/${pr_number}/reviews?per_page=100" --paginate --slurp 2>&1) || {
		_pmrc_emit_local_deferral "$reviews_pages"
		reviews_pages=""
	}
	if [[ -z "$reviews_pages" || "$reviews_pages" == null ]]; then
		echo "[pulse-merge] _check_ruleset_required_reviews_passing: review fetch failed for PR #${pr_number} in ${repo_slug} with ruleset requiring ${required_count} approval(s) (transport=failed) — failing closed (GH#24577)" >>"$LOGFILE"
		return 1
	fi
	# #aidevops:trust-boundary — the parser returns counters only; raw review
	# bodies and identities never reach diagnostics.
	approval_counts=$(printf '%s' "$reviews_pages" |
		_pmrc_ruleset_review_summary "$pr_author" "$expected_head_sha" "$required_current_head_count") || approval_counts=""
	IFS=$'\t' read -r approved_count current_head_approved_count review_page_count review_total_count state_changing_count current_head_state_count <<<"$approval_counts"
	if ! _pmrc_ruleset_review_summary_valid "$approved_count" "$current_head_approved_count" "$review_page_count" \
		"$review_total_count" "$state_changing_count" "$current_head_state_count"; then
		echo "[pulse-merge] _check_ruleset_required_reviews_passing: review parse failed for PR #${pr_number} in ${repo_slug} — failing closed (GH#24577)" >>"$LOGFILE"
		return 1
	fi
	if [[ "$approved_count" -lt "$required_count" || "$current_head_approved_count" -lt "$required_current_head_count" ]]; then
		review_payload_bytes=$(printf '%s' "$reviews_pages" | LC_ALL=C wc -c | tr -d '[:space:]') || review_payload_bytes=0
		[[ "$review_payload_bytes" =~ ^[0-9]+$ ]] || review_payload_bytes=0
		echo "[pulse-merge] _check_ruleset_required_reviews_passing: PR #${pr_number} in ${repo_slug} has ${approved_count}/${required_count} ruleset-required approval(s), including ${current_head_approved_count}/${required_current_head_count} required on expected head ${expected_head_sha:0:12} — deferring merge; diagnostic transport=success pages=${review_page_count} reviews=${review_total_count} state_changing=${state_changing_count} expected_head_state_changing=${current_head_state_count} payload_bytes=${review_payload_bytes} (GH#31891)" >>"$LOGFILE"
		return 1
	fi
	echo "[pulse-merge] _check_ruleset_required_reviews_passing: PR #${pr_number} in ${repo_slug} satisfies ${approved_count}/${required_count} ruleset-required approval(s), including ${current_head_approved_count}/${required_current_head_count} required on expected head ${expected_head_sha:0:12} (GH#30638)" >>"$LOGFILE"
	return 0
}

#######################################
# Print sorted terminal-failed required contexts; unknown state returns nonzero.
# Uses the same exact-head REST rollup and terminal states as the predicate below.
_required_checks_terminal_failure_names() {
	local repo_slug="$1" pr_number="$2" pr_sha="${3:-}"
	local required_contexts="" rollup_json="" req_json=""
	required_contexts=$(_pmrc_pr_base_required_contexts "$repo_slug" "$pr_number") || return 1
	if [[ -z "$pr_sha" ]]; then
		pr_sha=$(AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 gh_pr_view "$pr_number" --repo "$repo_slug" \
			--json headRefOid --jq '.headRefOid // ""') || return 1
	fi
	[[ -n "$pr_sha" ]] || return 1
	rollup_json=$(gh_pr_check_runs_rest "$repo_slug" "$pr_sha" 2>/dev/null) || return 1
	req_json=$(printf '%s' "$required_contexts" | jq -Rsc '[split("\n")[] | select(length > 0)]') || return 1
	jq -nr --argjson req "$req_json" --argjson checks "$rollup_json" '
		if ($checks | type) != "array" then error("invalid rollup") else
		$req | map(. as $ctx |
			($checks | map(select((.name // "") == $ctx)) | last) as $c |
			select(($c.conclusion // "" | ascii_downcase) |
				test("^(failure|cancelled|timed_out)$"))) |
		unique | sort | .[] end' || return 1
	return 0
}

#######################################
# Resolve required contexts for the PR's own verified base branch (GH#42763).
# Mirrors full-loop readiness (_full_loop_pr_base_required_contexts): a PR into
# a non-default base is gated by that base's branch/ruleset requirements, never
# the default branch's. An unknown or malformed base fails closed; it must not
# fall back to the default-branch resolver.
#
# Args: $1=repo_slug, $2=pr_number, $3=verified base ref (optional; looked up
#       live with the PR-view cache disabled when omitted)
# Stdout: newline-delimited contexts; empty means none configured
# Returns: 0=resolved, 1=base unknown/invalid or resolver failure
#######################################
_pmrc_pr_base_required_contexts() {
	local repo_slug="$1"
	local pr_number="$2"
	local base_ref="${3:-}"

	if [[ -z "$base_ref" ]]; then
		base_ref=$(AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 gh_pr_view "$pr_number" --repo "$repo_slug" \
			--json baseRefName --jq '.baseRefName // ""' 2>/dev/null) || base_ref=""
	fi
	if [[ ! "$base_ref" =~ ^[A-Za-z0-9._/-]+$ ]]; then
		echo "[pulse-merge] _pmrc_pr_base_required_contexts: base branch unknown for PR #${pr_number} in ${repo_slug} — failing closed (GH#42763)" >>"$LOGFILE"
		return 1
	fi
	_required_contexts_for_default_branch "$repo_slug" "$base_ref"
	return $?
}

#######################################
# Return whether any branch-protection-required check on a PR is in a terminal
# failed state. Pending states are explicitly non-terminal: queued, pending,
# in_progress, waiting, skipped-by-dependency, expected, absent-from-rollup,
# and null conclusions must not trigger close/requeue/repair routing.
#
# Args: $1=repo_slug, $2=pr_number, $3=expected_head_sha (optional)
# Returns: 0=terminal failure found, 1=no terminal failures, 2=API/parse error
#######################################
_check_required_checks_has_terminal_failure() {
	local repo_slug="$1"
	local pr_number="$2"
	local expected_head_sha="${3:-}"

	local required_contexts=""
	required_contexts=$(_pmrc_pr_base_required_contexts "$repo_slug" "$pr_number") || return 2
	if [[ -z "$required_contexts" ]]; then
		echo "[pulse-merge] _check_required_checks_has_terminal_failure: no required contexts for PR #${pr_number} base in ${repo_slug} — allowing (t3567)" >>"$LOGFILE"
		return 1
	fi

	local pr_sha="$expected_head_sha"
	if [[ -z "$pr_sha" ]]; then
		pr_sha=$(AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 gh_pr_view "$pr_number" --repo "$repo_slug" \
			--json headRefOid --jq '.headRefOid // ""') || true
	fi
	if [[ -z "$pr_sha" ]]; then
		echo "[pulse-merge] _check_required_checks_has_terminal_failure: headRefOid fetch failed for PR #${pr_number} in ${repo_slug} — failing closed (t3567)" >>"$LOGFILE"
		return 2
	fi

	local rollup_json=""
	rollup_json=$(gh_pr_check_runs_rest "$repo_slug" "$pr_sha" 2>/dev/null) || rollup_json=""
	if [[ -z "$rollup_json" || "$rollup_json" == null ]]; then
		echo "[pulse-merge] _check_required_checks_has_terminal_failure: REST check-runs fetch failed for PR #${pr_number} in ${repo_slug} — failing closed (t3567)" >>"$LOGFILE"
		return 2
	fi

	local req_json
	req_json=$(printf '%s' "$required_contexts" |
		jq -Rsc '[split("\n")[] | select(length > 0)]' 2>/dev/null) || req_json="[]"

	local failing_count="" _fc_exit=0
	failing_count=$(jq -n \
		--argjson req "$req_json" \
		--argjson checks "$rollup_json" \
		'$req | map(
			. as $ctx |
			($checks | map(select((.name // "") == $ctx)) | last) as $c |
			if $c == null then false
			elif (($c.conclusion // "" | ascii_downcase)
				| . == "failure" or . == "cancelled" or . == "timed_out") then true
			else false
			end
		) | map(select(.)) | length' 2>/dev/null)
	_fc_exit=$?

	if [[ $_fc_exit -ne 0 || -z "$failing_count" ]]; then
		echo "[pulse-merge] _check_required_checks_has_terminal_failure: jq evaluation failed for PR #${pr_number} in ${repo_slug} — failing closed (t3567)" >>"$LOGFILE"
		return 2
	fi

	if [[ "$failing_count" -gt 0 ]]; then
		echo "[pulse-merge] _check_required_checks_has_terminal_failure: ${failing_count} terminal failed required context(s) for PR #${pr_number} in ${repo_slug} (t3567)" >>"$LOGFILE"
		return 0
	fi

	echo "[pulse-merge] _check_required_checks_has_terminal_failure: no terminal failed required contexts for PR #${pr_number} in ${repo_slug} (t3567)" >>"$LOGFILE"
	return 1
}

#######################################
# Return whether any branch-protection-required check on the current PR head is
# queued, pending, in progress, waiting, or absent from the current head rollup.
# This is the pre-update guard for branch refresh paths: mutating a PR branch
# while required checks are still active restarts CI and wastes runner time.
#
# Args: $1=repo_slug, $2=pr_number, $3=expected_head_sha (optional)
# Returns: 0=pending/in-progress required check found, 1=no active required
#          checks, 2=API/parse error
#######################################
_check_required_checks_have_pending_or_in_progress() {
	local repo_slug="$1"
	local pr_number="$2"
	local expected_head_sha="${3:-}"

	local required_contexts=""
	required_contexts=$(_pmrc_pr_base_required_contexts "$repo_slug" "$pr_number") || return 2
	if [[ -z "$required_contexts" ]]; then
		echo "[pulse-merge] _check_required_checks_have_pending_or_in_progress: no required contexts for PR #${pr_number} base in ${repo_slug} — no active required checks (GH#26406)" >>"$LOGFILE"
		return 1
	fi

	local pr_sha="$expected_head_sha"
	if [[ -z "$pr_sha" ]]; then
		pr_sha=$(AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 gh_pr_view "$pr_number" --repo "$repo_slug" \
			--json headRefOid --jq '.headRefOid // ""') || true
	fi
	if [[ -z "$pr_sha" ]]; then
		echo "[pulse-merge] _check_required_checks_have_pending_or_in_progress: headRefOid fetch failed for PR #${pr_number} in ${repo_slug} — failing open for branch-update caller (GH#26406)" >>"$LOGFILE"
		return 2
	fi

	local rollup_json=""
	rollup_json=$(gh_pr_check_runs_rest "$repo_slug" "$pr_sha" 2>/dev/null) || rollup_json=""
	if [[ -z "$rollup_json" || "$rollup_json" == null ]]; then
		echo "[pulse-merge] _check_required_checks_have_pending_or_in_progress: REST check-runs fetch failed for PR #${pr_number} in ${repo_slug} — failing open for branch-update caller (GH#26406)" >>"$LOGFILE"
		return 2
	fi

	local req_json
	req_json=$(printf '%s' "$required_contexts" |
		jq -Rsc '[split("\n")[] | select(length > 0)]' 2>/dev/null) || req_json="[]"

	local pending_count="" _pc_exit=0
	pending_count=$(jq -n \
		--argjson req "$req_json" \
		--argjson checks "$rollup_json" \
		'$req | map(
			. as $ctx |
			($checks | map(select((.name // "") == $ctx)) | last) as $c |
			if $c == null then true
			elif (($c.conclusion // "") | length) == 0 then true
			elif (($c.status // "" | ascii_downcase)
				| . == "queued" or . == "pending" or . == "in_progress" or . == "waiting" or . == "requested") then true
			else false
			end
		) | map(select(.)) | length' 2>/dev/null)
	_pc_exit=$?

	if [[ $_pc_exit -ne 0 || -z "$pending_count" ]]; then
		echo "[pulse-merge] _check_required_checks_have_pending_or_in_progress: jq evaluation failed for PR #${pr_number} in ${repo_slug} — failing open for branch-update caller (GH#26406)" >>"$LOGFILE"
		return 2
	fi

	if [[ "$pending_count" -gt 0 ]]; then
		echo "[pulse-merge] _check_required_checks_have_pending_or_in_progress: ${pending_count} active required check(s) on current head for PR #${pr_number} in ${repo_slug} (GH#26406)" >>"$LOGFILE"
		return 0
	fi

	echo "[pulse-merge] _check_required_checks_have_pending_or_in_progress: no active required checks on current head for PR #${pr_number} in ${repo_slug} (GH#26406)" >>"$LOGFILE"
	return 1
}
