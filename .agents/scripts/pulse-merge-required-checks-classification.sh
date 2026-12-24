#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-merge-required-checks-classification.sh — Advisory failures, cancelled runs and stale pending checks.
# Sourced by pulse-merge-required-checks.sh; shares its constants and helpers.

[[ -n "${_PULSE_MERGE_REQUIRED_CHECKS_CLASSIFICATION_LOADED:-}" ]] && return 0
_PULSE_MERGE_REQUIRED_CHECKS_CLASSIFICATION_LOADED=1

_pmrc_is_explicit_advisory_failure() {
	local check_name="$1"
	local checks_json="$2"
	local companion=""
	case "$check_name" in
	"qlty check") companion="Qlty Regression Gate" ;;
	"Qlty Smell Threshold") companion="Qlty Smell Regression" ;;
	*) return 1 ;;
	esac
	jq -e --arg companion "$companion" --arg completed "$PMRC_CHECK_COMPLETED" \
		--arg success "$PMRC_CHECK_SUCCESS" '[.[]? | select(.name == $companion and .status == $completed and .conclusion == $success)] | length > 0' \
		<<<"$checks_json" >/dev/null 2>&1
	return $?
}

# Billing-only commit statuses cannot be repaired by changing code. Only verified
# credit-limited repositories qualify; native required checks still block merges.
# Exact context matching excludes Actions jobs such as Qlty Regression Gate.
PMRC_QUOTA_EXHAUSTED_DESCRIPTION_RE='out of ((analysis )?minutes|credits)'

_pmrc_is_quota_exhausted_status_failure() {
	local check_name="$1"
	local checks_json="$2"
	local repo_slug="$3"

	#aidevops:trust-boundary — when creator metadata is present, require Qlty's
	# bot account so a human or unrelated writer cannot spoof an out-of-minutes
	# commit status to bypass a failing check (GH#42895).
	jq -e --arg name "$check_name" --arg re "$PMRC_QUOTA_EXHAUSTED_DESCRIPTION_RE" '
		($name | ascii_downcase) == "qlty check"
		and ([.[]? | select(.name == $name and .source == "commit_status"
			and ((.description // "") | test($re; "i"))
			and (((.creator_login // "") == "")
				or ((.creator_type // "") == "Bot"
					and (((.creator_login // "") | ascii_downcase) | test("^qltysh(\\[bot\\])?$")))))] | length > 0)
	' <<<"$checks_json" >/dev/null 2>&1 || return 1
	_pmrc_repo_has_qlty_credit_limit "$repo_slug"
	return $?
}

# Some providers publish a non-required commit status as a quota/usage notice
# and leave it pending forever (for example Qlty's "qlty usage" at 90%+ of
# analysis minutes). It reports no code result, so waiting for it can never
# finish and would wedge every PR on the repository. Only these exact contexts,
# when published as a single non-required commit status that is still pending,
# are ignored; required contexts, check runs and terminal failures keep their
# normal handling (see _pmrc_snapshot_checks_acceptable).
PMRC_INFORMATIONAL_PENDING_STATUS_CONTEXTS_JSON='["qlty usage"]'

# Emit one TSV row per normalized check: name, informational-pending flag,
# family, status, conclusion, required, members, link. The flag sits beside
# the name because IFS tab splitting collapses empty fields (a pending check
# has an empty conclusion).
_pmrc_snapshot_check_rows() {
	local checks_json="$1"
	local required_json="$2"

	jq -r --argjson required "$required_json" --arg failure "$PMRC_CHECK_FAILURE" \
		--arg completed "$PMRC_CHECK_COMPLETED" \
		--argjson informational "$PMRC_INFORMATIONAL_PENDING_STATUS_CONTEXTS_JSON" '.[] | . as $check | ($check.members // [$check]) as $members |
		((($required | index($check.name)) != null) or any($members[]; .name as $member_name | ($required | index($member_name)) != null)) as $is_required | [
		$check.name,
		(($is_required | not) and $check.status != $completed
			and ($informational | index($check.name)) != null
			and ($members | length) == 1 and $members[0].source == "commit_status"
			and $members[0].name == $check.name),
		($check.family // $check.name),
		$check.status,
		$check.conclusion,
		$is_required,
		($members | map("\(.name)@\(.source)") | join(",")),
		($check.link // ([$members[] | select(.conclusion == $failure and (.link // "") != "") | .link] | last) // "")
	] | @tsv' <<<"$checks_json" 2>/dev/null
	return $?
}

_pmrc_actions_incident_blocks_rerun() {
	local helper="${AIDEVOPS_GH_STATUS_HELPER:-${_PULSE_MERGE_REQUIRED_CHECKS_DIR:-${HOME:+$HOME/.aidevops/agents/scripts}}/gh-status-helper.sh}"
	local status_rc=0
	[[ "${AIDEVOPS_SKIP_GITHUB_ACTIONS_STATUS:-0}" != "1" ]] || return 1
	[[ -x "$helper" ]] || return 1
	"$helper" check-actions --json >/dev/null 2>&1 || status_rc=$?
	[[ "$status_rc" -eq 1 ]]
	return $?
}

#######################################
# Request a bounded rerun for a GitHub Actions job whose failed log proves an
# infrastructure failure. The merge remains blocked until a later snapshot
# observes a successful replacement run.
#
# Args: $1=repo_slug, $2=pr_number, $3=check_name, $4=check_url
# Returns: 0=rerun requested or within cooldown, 1=invalid/unavailable
#######################################
_pmrc_rerun_infrastructure_check() {
	local repo_slug="$1"
	local pr_number="$2"
	local check_name="$3"
	local check_url="$4"
	local run_id="" cooldown_seconds="${PULSE_MERGE_INFRA_RERUN_COOLDOWN_SECONDS:-900}"
	local state_root="${AIDEVOPS_TEMP_DIR:-${HOME:+$HOME/.aidevops/.agent-workspace/tmp}}"
	local state_dir="${PULSE_MERGE_INFRA_RERUN_STATE_DIR:-${state_root:+$state_root/pulse-infra-check-reruns}}"
	local state_file="" now_epoch="${PULSE_MERGE_NOW_EPOCH:-$(date +%s)}" last_attempt="0"

	[[ -n "$repo_slug" && "$pr_number" =~ ^[0-9]+$ ]] || return 1
	[[ "$check_url" == "https://github.com/${repo_slug}/actions/runs/"*"/job/"* ]] || return 1
	run_id="${check_url#*/actions/runs/}"
	run_id="${run_id%%/*}"
	[[ "$run_id" =~ ^[0-9]+$ ]] || return 1
	[[ "$cooldown_seconds" =~ ^[0-9]+$ ]] || cooldown_seconds=900
	[[ "$now_epoch" =~ ^[0-9]+$ ]] || return 1
	[[ -n "$state_dir" ]] || return 1

	if declare -F repo_allows_pulse_write_actions >/dev/null 2>&1 &&
		! repo_allows_pulse_write_actions "$repo_slug"; then
		aidevops_log_line "[pulse-merge] infrastructure rerun deferred for PR #${pr_number} check '${check_name}' in ${repo_slug} — repository writes are disabled"
		return 1
	fi

	if _pmrc_actions_incident_blocks_rerun; then
		aidevops_log_line "[pulse-merge] infrastructure rerun deferred for PR #${pr_number} check '${check_name}' in ${repo_slug} — GitHub Status reports an active Actions incident; retry amplification suppressed"
		return 0
	fi

	mkdir -p "$state_dir" 2>/dev/null || return 1
	state_file="${state_dir}/${repo_slug//\//-}-${run_id}.last-attempt"
	if [[ -f "$state_file" ]]; then
		IFS= read -r last_attempt <"$state_file" || last_attempt="0"
	fi
	[[ "$last_attempt" =~ ^[0-9]+$ ]] || last_attempt=0
	if [[ $((now_epoch - last_attempt)) -lt "$cooldown_seconds" ]]; then
		aidevops_log_line "[pulse-merge] infrastructure rerun cooldown active for PR #${pr_number} check '${check_name}' in ${repo_slug} (run=${run_id}, cooldown=${cooldown_seconds}s) — merge remains blocked"
		return 0
	fi

	printf '%s\n' "$now_epoch" >"$state_file" || return 1
	#aidevops:trust-boundary — the run ID comes from the current-head check-run
	# URL returned by GitHub, and the repository already passed pulse write policy.
	if gh run rerun "$run_id" --repo "$repo_slug" --failed >/dev/null 2>&1; then
		aidevops_log_line "[pulse-merge] requested infrastructure rerun for PR #${pr_number} check '${check_name}' in ${repo_slug} (run=${run_id}) — merge remains blocked pending fresh success (GH#27825)"
		return 0
	fi
	aidevops_log_line "[pulse-merge] infrastructure rerun request failed for PR #${pr_number} check '${check_name}' in ${repo_slug} (run=${run_id}); cooldown recorded — merge remains blocked (GH#27825)"
	return 0
}

# GH#42131 / GH#43692: prove from run data that a cancelled run was superseded
# by a later run of the same workflow on the same head SHA (concurrency
# cancellation).
# Args: $1=repo_slug $2=head_sha $3=run_json (the cancelled run)
#       $4=require_success (optional, default 0; 1 requires the newest same-head
#          run of the workflow to be completed with conclusion=success)
# Returns: 0=superseded (and newest run succeeded when $4=1), 1=confirmed not
# superseded (or newest run not successful when $4=1), 2=lookup failed/unknown
# (caller must defer / keep blocking)
# Ordering uses run_number (monotonic per workflow; unaffected by same-second
# created_at ties).
_pmrc_cancelled_run_superseded() {
	local repo_slug="$1" head_sha="$2" run_json="$3" require_success="${4:-0}"
	local workflow_id="" run_number="" newer="" jq_filter=""
	workflow_id=$(jq -er '.workflow_id | select(. != null)' <<<"$run_json" 2>/dev/null) || return 2
	run_number=$(jq -er --arg number "$PMRC_JSON_NUMBER" '.run_number | select(type == $number)' <<<"$run_json" 2>/dev/null) || return 2
	[[ "$workflow_id" =~ ^[0-9]+$ && "$run_number" =~ ^[0-9]+$ && "$head_sha" =~ ^[A-Za-z0-9_-]+$ ]] || return 2
	if [[ "$require_success" == "1" ]]; then
		jq_filter="([.workflow_runs[] | select(.run_number > ${run_number})] | sort_by(.run_number) | last) as \$latest | if \$latest == null then \"none\" elif (\$latest.status == \"completed\" and \$latest.conclusion == \"success\") then \"success\" else \"unsuccessful\" end"
		newer=$(_pmrc_gh_read gh api "repos/${repo_slug}/actions/workflows/${workflow_id}/runs?head_sha=${head_sha}&per_page=100" \
			--jq "$jq_filter" 2>/dev/null) || return 2
		case "$newer" in
		success) return 0 ;;
		none | unsuccessful) return 1 ;;
		*) return 2 ;;
		esac
	fi
	newer=$(_pmrc_gh_read gh api "repos/${repo_slug}/actions/workflows/${workflow_id}/runs?head_sha=${head_sha}&per_page=100" \
		--jq "[.workflow_runs[] | select(.run_number > ${run_number})] | length" 2>/dev/null) || return 2
	[[ "$newer" =~ ^[0-9]+$ ]] || return 2
	[[ "$newer" -ge 1 ]] && return 0
	return 1
}

# Fetch a GitHub Actions workflow run payload for the given repo and run ID.
# Args: $1=repo_slug $2=run_id
_pmrc_fetch_actions_run_json() {
	local repo_slug="$1" run_id="$2"
	_pmrc_gh_read gh api "repos/${repo_slug}/actions/runs/${run_id}" 2>/dev/null
	return $?
}

# Validate a cancelled run is safe to rerun and print its run_attempt.
# Args: $1=repo_slug $2=pr_number $3=head_sha $4=run_id
# Returns: 0=eligible (attempt on stdout), 1=otherwise
_pmrc_cancelled_rerun_eligible_attempt() {
	local repo_slug="$1" pr_number="$2" head_sha="$3" run_id="$4"
	local run_json="" attempt=""
	if declare -F repo_allows_pulse_write_actions >/dev/null 2>&1 &&
		! repo_allows_pulse_write_actions "$repo_slug"; then
		return 1
	fi
	_pmrc_actions_incident_blocks_rerun && return 1
	# A stale check URL must never rerun a different commit or an active run.
	run_json=$(_pmrc_fetch_actions_run_json "$repo_slug" "$run_id") || return 1
	attempt=$(jq -er --arg head "$head_sha" --arg number "$PMRC_JSON_NUMBER" \
		--arg cancelled cancelled --arg failure "$PMRC_CHECK_FAILURE" '
		select(.head_sha == $head and .status == "completed"
			and (.conclusion == $cancelled or .conclusion == $failure))
		| .run_attempt | select(type == $number and . >= 1)' <<<"$run_json") || return 1
	[[ "$attempt" =~ ^[1-9][0-9]*$ ]] || return 1
	# GH#42131: a rerun replays the original event payload (for example a draft
	# pull_request run), so never rerun a run a later same-head run superseded.
	local superseded_rc=0
	_pmrc_cancelled_run_superseded "$repo_slug" "$head_sha" "$run_json" || superseded_rc=$?
	if [[ "$superseded_rc" -eq 0 ]]; then
		aidevops_log_line "[pulse-merge] cancelled run=${run_id} for PR #${pr_number} head ${head_sha} was superseded by a newer same-workflow run; rerun suppressed (GH#42131)"
		return 1
	elif [[ "$superseded_rc" -ne 1 ]]; then
		aidevops_log_line "[pulse-merge] cancelled run=${run_id} for PR #${pr_number} head ${head_sha}: supersession lookup failed; rerun deferred without reservation (GH#42131)"
		return 1
	fi
	printf '%s\n' "$attempt"
	return 0
}

# Recover cancelled Actions runs without turning infrastructure evidence into
# code-repair feedback. One reservation per PR/head/run survives restarts and
# deduplicates multiple cancelled jobs in the same workflow (GH#33780).
_pmrc_rerun_cancelled_check() {
	local repo_slug="$1" pr_number="$2" head_sha="$3" check_url="$4"
	local state_root="${AIDEVOPS_TEMP_DIR:-${HOME:+$HOME/.aidevops/.agent-workspace/tmp}}"
	local state_dir="${PULSE_MERGE_CANCELLED_RERUN_STATE_DIR:-${state_root:+$state_root/pulse-cancelled-check-reruns}}"
	local run_id="" attempt="" previous_attempt="" reservation=""
	[[ "$repo_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ && "$pr_number" =~ ^[0-9]+$ ]] || return 1
	[[ "$head_sha" =~ ^[A-Za-z0-9_-]+$ && "${DRY_RUN:-0}" != 1 ]] || return 1
	[[ -n "$state_dir" ]] || return 1
	[[ "$check_url" == "https://github.com/${repo_slug}/actions/runs/"* ]] || return 1
	run_id="${check_url#*/actions/runs/}"
	run_id="${run_id%%[/?#]*}"
	[[ "$run_id" =~ ^[0-9]+$ ]] || return 1
	attempt=$(_pmrc_cancelled_rerun_eligible_attempt "$repo_slug" "$pr_number" "$head_sha" "$run_id") || return 1
	mkdir -p "$state_dir" || return 1
	reservation="${state_dir}/${repo_slug//\//-}-${pr_number}-${head_sha}-${run_id}"
	if mkdir "$reservation" 2>/dev/null; then
		# Reserve before the write: concurrent passes and crashes cannot amplify it.
		printf '%s\n' "$attempt" >"$reservation/attempt" || return 1
		#aidevops:trust-boundary — repository write policy and the API run SHA
		# are checked above; gh is the pulse wrapper, not a direct CLI bypass.
		if gh run rerun "$run_id" --repo "$repo_slug" >/dev/null 2>&1; then
			: >"$reservation/submitted" || return 1
			aidevops_log_line "[pulse-merge] requested cancelled workflow rerun for PR #${pr_number} head ${head_sha} run=${run_id}; merge remains blocked pending fresh success (GH#33780)"
			return 0
		fi
		if mkdir "$reservation/escalated" 2>/dev/null; then
			aidevops_log_line "[pulse-merge] cancelled workflow recovery escalated for PR #${pr_number} head ${head_sha} run=${run_id}: rerun request failed; no further automatic reruns (GH#33780)"
		fi
		return 1
	fi
	# A reservation with no submission receipt is ambiguous after interruption.
	# Escalate conservatively, never replay a possibly accepted request.
	if [[ ! -f "$reservation/submitted" || ! -f "$reservation/attempt" ]]; then
		if mkdir "$reservation/escalated" 2>/dev/null; then
			aidevops_log_line "[pulse-merge] cancelled workflow recovery escalated for PR #${pr_number} head ${head_sha} run=${run_id}: incomplete submission receipt; no further automatic reruns (GH#33780)"
		fi
		return 1
	fi
	IFS= read -r previous_attempt <"$reservation/attempt" || previous_attempt=0
	[[ "$previous_attempt" =~ ^[1-9][0-9]*$ ]] || previous_attempt=0
	if [[ "$attempt" -gt "$previous_attempt" ]] && mkdir "$reservation/escalated" 2>/dev/null; then
		aidevops_log_line "[pulse-merge] cancelled workflow recovery escalated for PR #${pr_number} head ${head_sha} run=${run_id}: attempt ${attempt} cancelled again; no further automatic reruns (GH#33780)"
	fi
	return 0
}

# Read one exact check-name list from the repo's repos.json entry.
# Args: $1=repo_slug $2=field (advisory|human_gate)
# Stdout: unique JSON string array; absent field or file is []. Returns 1 on
# malformed config so callers fail closed.
_pmrc_configured_check_contexts_json() {
	local repo_slug="$1"
	local field="$2"
	local repos_json="${AIDEVOPS_REPOS_JSON:-$HOME/.config/aidevops/repos.json}"
	local contexts="[]"

	if [[ ! -f "$repos_json" ]]; then
		printf '[]\n'
		return 0
	fi
	contexts=$(jq -c --arg slug "$repo_slug" --arg field "$field" --arg array_type "$PMRC_JSON_ARRAY" '
		((first(.initialized_repos[]? | select(((.slug // "") | ascii_downcase) == ($slug | ascii_downcase))) // {})
		| if $field == "human_gate" then (.human_gate_check_contexts // [])
			else (.review_gate.advisory_check_contexts // []) end) as $contexts
		| if ($contexts | type) == $array_type and all($contexts[]; type == "string" and length > 0)
			then ($contexts | unique)
			else error("invalid \($field) check contexts") end
	' "$repos_json" 2>/dev/null) || return 1
	printf '%s\n' "$contexts"
	return 0
}

_pmrc_configured_advisory_contexts_json() {
	local repo_slug="$1"
	_pmrc_configured_check_contexts_json "$repo_slug" advisory
	return $?
}

# GH#41491: exact non-required check names whose failure only means "awaiting
# a human label or approval" (for example an `<owner>-approved` label gate).
_pmrc_configured_human_gate_contexts_json() {
	local repo_slug="$1"
	_pmrc_configured_check_contexts_json "$repo_slug" human_gate
	return $?
}

_pmrc_is_configured_human_gate() {
	local check_name="$1"
	local human_gate_contexts_json="$2"
	jq -e --arg name "$check_name" 'index($name) != null' <<<"$human_gate_contexts_json" >/dev/null 2>&1
	return $?
}

# Load both configured check-name lists for one snapshot; malformed config
# fails the snapshot closed with one audited log line.
# Args: $1=repo_slug $2=pr_number $3=advisory output var $4=human-gate output var
_pmrc_snapshot_load_configured_contexts() {
	local repo_slug="$1" pr_number="$2" advisory_var="$3" human_gate_var="$4"
	local advisory_json="" human_gate_json="" stage=""
	if ! advisory_json=$(_pmrc_configured_advisory_contexts_json "$repo_slug"); then
		stage="configured advisory-context lookup"
	elif ! human_gate_json=$(_pmrc_configured_human_gate_contexts_json "$repo_slug"); then
		stage="configured human-gate-context lookup"
	fi
	if [[ -n "$stage" ]]; then
		_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_SNAPSHOT_UNAVAILABLE"
		_pmrc_snapshot_log_failure "$repo_slug" "${PMRC_SUBJECT_PR_PREFIX}${pr_number}" "$stage"
		return 1
	fi
	printf -v "$advisory_var" '%s' "$advisory_json"
	printf -v "$human_gate_var" '%s' "$human_gate_json"
	return 0
}

# Export terminal blocking checks as CI-repair evidence for the router, and
# export all blocking check names (including non-repairable cancelled checks)
# for operator diagnostics.
# Args: $1=newline-separated repairable blocking names $2=checks_json
#       $3=optional newline-separated diagnostic-only blocking names
_pmrc_export_blocking_checks() {
	local blocking_names="$1" checks_json="$2" diagnostic_names="${3:-}"
	if [[ -n "$blocking_names" || -n "$diagnostic_names" ]]; then
		_PULSE_MERGE_PREFLIGHT_BLOCKING_NAMES=$(printf '%s%s' "$blocking_names" "$diagnostic_names" | jq -Rsr '[split("\n")[] | select(length > 0)] | unique | join(",")' 2>/dev/null) || _PULSE_MERGE_PREFLIGHT_BLOCKING_NAMES=""
	fi
	[[ -n "$blocking_names" ]] || return 0
	_PULSE_MERGE_PREFLIGHT_BLOCKING_CHECKS_JSON=$(jq -c --arg names "$blocking_names" '
		($names | split("\n") | map(select(length > 0))) as $blocking_names
		| [.[]? | select(.name as $name | $blocking_names | index($name))
			| {name, bucket: "fail", state: (.conclusion | ascii_upcase), conclusion, link, source, description}]
	' <<<"$checks_json" 2>/dev/null) || _PULSE_MERGE_PREFLIGHT_BLOCKING_CHECKS_JSON="[]"
	return 0
}

_pmrc_review_evidence_permits_advisory() {
	local evidence_json="$1"
	local repo_slug="$2"
	local pr_number="$3"
	local head_sha="$4"

	jq -e --arg repo "$repo_slug" --arg pr "$pr_number" --arg head "$head_sha" '
		"trusted" as $trusted
		| .schema == "aidevops.review-gate-evidence/v1"
		and .repo == $repo and (.pr | tostring) == $pr and .head_sha == $head
		and .permitted == true and .state == "pass" and .merge_gate == "clear"
		and (
			.status == "PASS"
			or (.status == "PASS_ADVISORY" and .author.class == $trusted)
			or (.status == "SKIP" and .author.class == $trusted)
			or (.status == "PASS_RATE_LIMITED" and .author.class == $trusted)
			or (.status == "SKIP_TRUSTED_DEPENDABOT" and .author.class == "trusted-bot")
		)
	' <<<"$evidence_json" >/dev/null 2>&1
	return $?
}

_pmrc_is_configured_advisory_failure() {
	local check_name="$1"
	local configured_contexts_json="$2"
	local evidence_json="$3"
	local repo_slug="$4"
	local pr_number="$5"
	local head_sha="$6"

	jq -e --arg name "$check_name" 'index($name) != null' <<<"$configured_contexts_json" >/dev/null 2>&1 || return 1
	_pmrc_review_evidence_permits_advisory "$evidence_json" "$repo_slug" "$pr_number" "$head_sha"
	return $?
}

# t19173 / GH#39310: an external static-analysis app can fail a PR only for
# findings in files the PR never touched (CodeFactor reports every pre-existing
# workflow finding as new once a PR edits any workflow). A worker cannot repair
# those within scope, so the repair loop discarded finished PRs. Such a failure
# is advisory only with complete evidence: one latest external (non-Actions)
# run, every annotation fetched, none on a changed path. Actions runs are
# excluded because cross-file analysers (type checkers) report real regressions
# in untouched files. Any read, parse or completeness gap fails closed.
_pmrc_off_diff_annotation_evidence() {
	local repo_slug="$1" head_sha="$2" check_name="$3"
	local max="${PULSE_MERGE_OFF_DIFF_MAX_ANNOTATIONS:-500}" encoded="" run_json="" run_id="" pages=""
	[[ -n "$head_sha" && "$max" =~ ^[1-9][0-9]*$ ]] || return 1
	encoded=$(jq -rn --arg value "$check_name" '$value | @uri') || return 1
	run_json=$(_pmrc_gh_read gh api "repos/${repo_slug}/commits/${head_sha}/check-runs?check_name=${encoded}&filter=latest&per_page=100" 2>/dev/null) || return 1
	run_json=$(jq -ec --arg name "$check_name" --arg failure "$PMRC_CHECK_FAILURE" --argjson max "$max" \
		--arg number_type "$PMRC_JSON_NUMBER" '
		[.check_runs[]? | select(.name == $name)]
		| if length == 1 then .[0] else error("ambiguous check run") end
		| select((.id | type) == $number_type and .id > 0 and (.id | floor) == .id
			and ((.app.slug // "") | length) > 0 and .app.slug != "github-actions"
			and .conclusion == $failure
			and (.output.annotations_count | type) == $number_type
			and .output.annotations_count > 0 and .output.annotations_count <= $max)
		| {id, app: .app.slug, count: .output.annotations_count}
	' <<<"$run_json" 2>/dev/null) || return 1
	run_id=$(jq -er '.id' <<<"$run_json") || return 1
	pages=$(_pmrc_gh_read gh api "repos/${repo_slug}/check-runs/${run_id}/annotations?per_page=100" \
		--paginate --slurp 2>/dev/null) || return 1
	jq -ec --argjson run "$run_json" --arg string_type "$PMRC_JSON_STRING" --arg array_type "$PMRC_JSON_ARRAY" '
		(if type == $array_type and all(.[]; type == $array_type) then (add // []) else error("invalid annotation pages") end) as $annotations
		| if ($annotations | length) != $run.count then error("partial annotations")
		elif any($annotations[]; (.path | type) != $string_type or .path == "") then error("annotation without path")
		else {app: $run.app, count: $run.count, paths: ($annotations | map(.path) | unique)} end
	' <<<"$pages" 2>/dev/null
	return $?
}

_pmrc_pr_changed_paths_json() {
	local repo_slug="$1" pr_number="$2" pages=""
	pages=$(_pmrc_gh_read gh api "repos/${repo_slug}/pulls/${pr_number}/files?per_page=100" \
		--paginate --slurp 2>/dev/null) || return 1
	# GitHub lists at most 3000 files; a list at that cap may be truncated.
	jq -ec --arg string_type "$PMRC_JSON_STRING" --arg array_type "$PMRC_JSON_ARRAY" '
		(if type == $array_type and all(.[]; type == $array_type) then (add // []) else error("invalid file pages") end) as $files
		| if ($files | length) == 0 or ($files | length) >= 3000 then error("empty or capped file list")
		elif any($files[]; (.filename | type) != $string_type or .filename == "") then error("file without name")
		else [$files[] | .filename, (.previous_filename // empty)] | unique end
	' <<<"$pages" 2>/dev/null
	return $?
}

_pmrc_is_off_diff_external_failure() {
	local name="$1" members="$2" repo_slug="$3" pr_number="$4" head_sha="$5"
	local evidence="" changed="" summary=""
	[[ "$members" == "${name}@check_run" ]] || return 1
	evidence=$(_pmrc_off_diff_annotation_evidence "$repo_slug" "$head_sha" "$name") || return 1
	changed=$(_pmrc_pr_changed_paths_json "$repo_slug" "$pr_number") || return 1
	# Stream both documents over stdin: up to 3000 paths can exceed the OS
	# per-argument limit through --argjson (GH#28164).
	summary=$(printf '%s\n%s\n' "$evidence" "$changed" | jq -ser '
		if length != 2 then error("invalid off-diff evidence") else . end
		| .[0] as $evidence | .[1] as $changed
		| $evidence
		| select(any(.paths[]; . as $path | ($changed | index($path)) != null) | not)
		| "app=\(.app) annotations=\(.count) paths=\(.paths | length)"
	' 2>/dev/null) || return 1
	printf '%s\n' "$summary"
	return 0
}

#######################################
# Classify one terminal non-required failure. Logs the reason when advisory.
# Args: $1=name $2=members $3=link $4=checks_json $5=configured_contexts_json
#       $6=evidence_json $7=repo_slug $8=pr_number $9=head_sha
# Returns: 0=advisory (does not block merge), 1=blocking
#######################################
_pmrc_nonrequired_failure_is_advisory() {
	local name="$1"
	local members="$2"
	local link="$3"
	local checks_json="$4"
	local configured_contexts_json="$5"
	local evidence_json="$6"
	local repo_slug="$7"
	local pr_number="$8"
	local head_sha="$9"
	local subject="for PR #${pr_number} in ${repo_slug}" off_diff=""

	if declare -F _ci_check_url_has_infra_failure_log >/dev/null 2>&1 &&
		_ci_check_url_has_infra_failure_log "$repo_slug" "$link"; then
		echo "[pulse-merge] pre-merge snapshot: IGNORED non-required infrastructure failure '${name}' ${subject} after failed-log classification (GH#27600)" >>"$LOGFILE"
		return 0
	fi
	if _pmrc_is_explicit_advisory_failure "$name" "$checks_json"; then
		echo "[pulse-merge] pre-merge snapshot: IGNORED non-required baseline advisory failure '${name}' because its regression companion passed ${subject} (GH#27137)" >>"$LOGFILE"
		return 0
	fi
	if [[ "$members" == "${name}@commit_status" ]] &&
		_pmrc_is_quota_exhausted_status_failure "$name" "$checks_json" "$repo_slug"; then
		echo "[pulse-merge] pre-merge snapshot: IGNORED non-required provider status '${name}' that did not run because the provider quota is spent ${subject} (GH#33640)" >>"$LOGFILE"
		return 0
	fi
	if _pmrc_is_configured_advisory_failure "$name" "$configured_contexts_json" "$evidence_json" "$repo_slug" "$pr_number" "$head_sha"; then
		echo "[pulse-merge] pre-merge snapshot: IGNORED configured non-required review-provider failure '${name}' with typed current-head review evidence ${subject}" >>"$LOGFILE"
		return 0
	fi
	if off_diff=$(_pmrc_is_off_diff_external_failure "$name" "$members" "$repo_slug" "$pr_number" "$head_sha"); then
		echo "[pulse-merge] pre-merge snapshot: IGNORED non-required external check '${name}' whose annotation(s) all lie outside the PR diff (${off_diff}) ${subject} (t19173)" >>"$LOGFILE"
		return 0
	fi
	return 1
}

_pmrc_pending_is_ignored() {
	local name="$1" informational="$2" required="$3" repo_slug="$4" pr_number="$5"
	local checks_json="$6" required_json="$7" head_sha="$8" stale_age=""
	if [[ "$informational" == "$PMRC_BOOL_TRUE" ]]; then
		echo "[pulse-merge] pre-merge snapshot: IGNORED non-required informational pending status '${name}' for PR #${pr_number} in ${repo_slug} — it never reaches a terminal state" >>"$LOGFILE"
		return 0
	fi
	if [[ "$required" != "$PMRC_BOOL_TRUE" ]] &&
		stale_age=$(_pmrc_stale_pending_age "$repo_slug" "$head_sha" "$checks_json" "$required_json" "$name"); then
		echo "[pulse-merge] pre-merge snapshot: IGNORED stale non-required pending check '${name}' (age=${stale_age}s) for PR #${pr_number} in ${repo_slug}" >>"$LOGFILE"
		return 0
	fi
	return 1
}

# GH#39664: the forge-event recorder is ordering bookkeeping in a concurrency
# group where a newer request supersedes the older one. Reruns are cancelled
# the same way, so a non-required cancellation can never clear; it must not block.
# Supersession is proven from run data: a newer run of the same workflow must
# exist; a manual cancellation with no replacement keeps the rerun/block path.
# Args: $1=name $2=conclusion $3=required $4=repo_slug $5=pr_number $6=check_url
# Returns: 0=benign superseded cancellation (logged), 1=otherwise
_pmrc_is_superseded_forge_recorder() {
	local name="$1" conclusion="$2" required="$3" repo_slug="$4" pr_number="$5" check_url="${6:-}"
	local run_id="" fr_json="" workflow_id="" created_at="" newer="" url_prefix="https://github.com/${repo_slug}/actions/runs/"
	[[ "$conclusion" == cancelled && "$required" != "$PMRC_BOOL_TRUE" ]] || return 1
	[[ "$name" == "sync / Record ordered forge event" ]] || return 1
	[[ "$repo_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
	[[ "$check_url" == "${url_prefix}"* ]] || return 1
	run_id="${check_url#*/actions/runs/}"
	run_id="${run_id%%[/?#]*}"
	[[ "$run_id" =~ ^[0-9]+$ ]] || return 1
	fr_json=$(_pmrc_fetch_actions_run_json "$repo_slug" "$run_id") || return 1
	workflow_id=$(jq -er '.workflow_id | select(. != null)' <<<"$fr_json") || return 1
	created_at=$(jq -er '.created_at | select(. != null)' <<<"$fr_json") || return 1
	newer=$(_pmrc_gh_read gh api "repos/${repo_slug}/actions/workflows/${workflow_id}/runs?per_page=20" \
		--jq "[.workflow_runs[] | select(.created_at > \"${created_at}\")] | length" 2>/dev/null) || return 1
	[[ "$newer" =~ ^[1-9][0-9]*$ ]] || return 1
	echo "[pulse-merge] pre-merge snapshot: IGNORED non-required concurrency-superseded forge-event recorder '${name}' for PR #${pr_number} in ${repo_slug} (GH#39664)" >>"$LOGFILE"
	return 0
}

# GH#43692: a non-required cancelled check (for example an unexpanded matrix
# placeholder like `ci / check (${{ matrix.name }})`) from a concurrency-cancelled
# run is never replaced by a newer run's expanded check names. When a newer run
# of the same workflow on the same head completed successfully, do not block.
# Keep blocking when the lookup fails or the newest same-workflow run is not
# successful.
# Args: $1=name $2=conclusion $3=required $4=family $5=repo_slug $6=pr_number $7=head_sha $8=check_url
# Returns: 0=benign superseded cancellation (logged), 1=otherwise
_pmrc_is_superseded_cancelled_check() {
	local name="$1" conclusion="$2" required="$3" family="$4" repo_slug="$5" pr_number="$6" head_sha="$7" check_url="${8:-}"
	local run_id="" run_json="" url_prefix="https://github.com/${repo_slug}/actions/runs/"
	[[ "$conclusion" == cancelled && "$required" != "$PMRC_BOOL_TRUE" && "$family" != "$PMRC_MAINTAINER_GATE" ]] || return 1
	[[ "$repo_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ && "$head_sha" =~ ^[A-Za-z0-9_-]+$ ]] || return 1
	[[ "$check_url" == "${url_prefix}"* ]] || return 1
	run_id="${check_url#*/actions/runs/}"
	run_id="${run_id%%[/?#]*}"
	[[ "$run_id" =~ ^[0-9]+$ ]] || return 1
	run_json=$(_pmrc_fetch_actions_run_json "$repo_slug" "$run_id") || return 1
	jq -e --arg head "$head_sha" --arg cancelled cancelled '
		.head_sha == $head and .status == "completed" and .conclusion == $cancelled
	' <<<"$run_json" >/dev/null 2>&1 || return 1
	_pmrc_cancelled_run_superseded "$repo_slug" "$head_sha" "$run_json" 1 || return 1
	aidevops_log_line "[pulse-merge] pre-merge snapshot: IGNORED non-required superseded cancelled check '${name}' (run=${run_id}) for PR #${pr_number} in ${repo_slug} — newer same-workflow run succeeded on head ${head_sha} (GH#43692)"
	return 0
}
