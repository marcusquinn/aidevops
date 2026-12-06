#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# gh-failure-miner-signature.sh -- failure signature extraction, notification resolution, check-run filtering
# =============================================================================
# Sourced by gh-failure-miner-helper.sh; functions moved verbatim.
# pipe-early-exit-check:disable — pre-existing `| head -1 || true` readers moved verbatim from the helper
#
# Usage: source "${SCRIPT_DIR}/gh-failure-miner-signature.sh"
#
# Part of aidevops framework: https://aidevops.sh

# Include guard
[[ -n "${_GH_FAILURE_MINER_SIGNATURE_LIB_LOADED:-}" ]] && return 0
_GH_FAILURE_MINER_SIGNATURE_LIB_LOADED=1

# Signature used when no failed-job log could be fetched (expired logs, rate limit).
GFM_SIG_NO_FAILED_LOG_OUTPUT="no_failed_log_output"

# Returns 0 when the signature says nothing about the failure itself (GH#41720):
# the same run can yield it on one pass and a real signature on another, so it
# must never open a new issue when an open miner issue covers the workflow.
is_non_identifying_signature() {
	local signature="$1"
	[[ "$signature" == "$GFM_SIG_NO_FAILED_LOG_OUTPUT" ]]
	return $?
}

iso_hours_ago() {
	local since_hours="$1"
	if [[ "$(uname -s)" == "Darwin" ]]; then
		date -u -v-"${since_hours}"H +%Y-%m-%dT%H:%M:%SZ
		return 0
	fi
	date -u -d "${since_hours} hours ago" +%Y-%m-%dT%H:%M:%SZ
	return 0
}

repo_in_allowlist() {
	local repo_slug="$1"
	local allowlist_csv="$2"
	if [[ -z "$allowlist_csv" ]]; then
		return 0
	fi
	local normalized
	normalized=",${allowlist_csv},"
	if [[ "$normalized" == *",${repo_slug},"* ]]; then
		return 0
	fi
	return 1
}

parse_run_id_from_details_url() {
	local details_url="$1"
	local run_id
	run_id=$(printf '%s' "$details_url" | sed -nE 's|.*/actions/runs/([0-9]+).*|\1|p')
	printf '%s' "$run_id"
	return 0
}

parse_commit_sha_from_subject_url() {
	local subject_url="$1"
	local commit_sha
	commit_sha=$(printf '%s' "$subject_url" | sed -nE 's|.*/commits/([0-9a-fA-F]{7,40}).*|\1|p')
	printf '%s' "$commit_sha"
	return 0
}

normalize_signature_line() {
	local raw_line="$1"
	local stripped
	# GH#40178: hash the error payload, not gh presentation metadata. Different
	# runners render the same failure with UNKNOWN STEP or a resolved step name,
	# and every run has a new timestamp. Preserve tabs inside the actual payload.
	stripped=$(printf '%s' "$raw_line" | awk '
		{
			payload = $0
			n = split($0, fields, "\t")
			# A raw row can itself contain tabs and timestamps in its payload.
			# Strip its leading timestamp first, without reinterpreting field 3.
			raw = sub(/^20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9:.]+Z[[:space:]]+/, "", payload)
			if (!raw && n >= 3 && fields[3] ~ /^20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9:.]+Z([[:space:]]|$)/) {
				payload = fields[3]
				for (i = 4; i <= n; i++) {
					payload = payload "\t" fields[i]
				}
				sub(/^20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9:.]+Z[[:space:]]+/, "", payload)
			}
			print payload
		}
	' | sed -E $'s/(\x1b|\\^\\[)\\[[0-9;]*[A-Za-z]//g; s/[[:space:]]+/ /g; s/^ //; s/ $//')
	if [[ -z "$stripped" ]]; then
		printf '%s' "no_error_signature_detected"
		return 0
	fi
	printf '%s' "$stripped" | cut -c1-220
	return 0
}

filter_signature_noise_lines() {
	local logs="$1"
	printf '%s\n' "$logs" | awk '
		{
			raw = $0
			payload = $0
			n = split(raw, fields, "\t")
			if (n >= 4) {
				payload = fields[4]
				for (i = 5; i <= n; i++) {
					payload = payload "\t" fields[i]
				}
			} else if (n == 3) {
				# gh also combines the timestamp and payload in its third column.
				payload = fields[3]
			}
			source_probe = payload
			gsub(/^[[:space:]]+/, "", source_probe)
			# GitHub Actions renders the generated shell source in cyan before
			# printing command output. Never classify that source as evidence:
			# guards often contain error text for branches that did not execute.
			# Some gh versions return only three tab-separated fields, leaving the
			# timestamp before the colour marker (GH#29522).
			if (source_probe ~ /^(\033\[36;1m|\^\[\[36;1m)/ ||
				source_probe ~ /Z[[:space:]]+(\033\[36;1m|\^\[\[36;1m)/) {
				next
			}
			gsub(/\033\[[0-9;]*[A-Za-z]/, "", payload)
			gsub(/\^\[\[[0-9;]*[A-Za-z]/, "", payload)
			# gh may return raw log rows with the ISO timestamp still prefixed
			# instead of tab-separated job/step/time columns; remove it before
			# classifying shell comments as signature noise.
			sub(/^20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9:.]+Z[[:space:]]+/, "", payload)
			gsub(/^[[:space:]]+/, "", payload)
			# GitHub Actions sometimes echoes shell comments from multi-line run blocks
			# as UNKNOWN STEP log rows. Treat plain comments and xtrace-prefixed
			# comments as noise so they cannot become systemic failure signatures.
			# Require whitespace or end-of-line after the comment marker so the GitHub
			# structured `##[error]` annotation remains available as evidence.
			if (payload ~ /^([+][[:space:]]*)*#([[:space:]]+|$)/) {
				next
			}
			print raw
		}
	'
	return 0
}

select_failed_job_json() {
	local repo_slug="$1"
	local run_id="$2"
	local check_run_id="$3"
	local jobs_json
	local selected_job=""

	jobs_json=$(gh api "repos/${repo_slug}/actions/runs/${run_id}/jobs" 2>/dev/null || printf '{}')
	if [[ -z "$jobs_json" ]] || [[ "$jobs_json" == "{}" ]]; then
		printf '%s' ""
		return 0
	fi

	if [[ -n "$check_run_id" ]]; then
		selected_job=$(printf '%s\n' "$jobs_json" | jq -c --arg check_run_id "$check_run_id" '[.jobs[]? | select(((.check_run_url // "") | split("/") | last) == $check_run_id)] | first // empty')
	fi

	if [[ -z "$selected_job" ]]; then
		selected_job=$(printf '%s\n' "$jobs_json" | jq -c '[.jobs[]? | select((.conclusion // "") == "failure")] | first // empty')
	fi

	printf '%s' "$selected_job"
	return 0
}

job_annotations_indicate_billing_outage() {
	local repo_slug="$1"
	local check_run_id="$2"

	# Shared with pulse CI repair routing (ci-infra-signature-lib.sh, GH#32869).
	ci_check_run_indicates_billing_outage "$repo_slug" "$check_run_id"
	return $?
}

classify_failed_job_signature() {
	local repo_slug="$1"
	local failed_job_json="$2"
	local step_count
	local check_run_id

	if [[ -z "$failed_job_json" ]] || [[ "$failed_job_json" == "null" ]]; then
		printf '%s' ""
		return 0
	fi

	step_count=$(printf '%s\n' "$failed_job_json" | jq '(.steps // []) | length')
	if [[ "$step_count" -ne 0 ]]; then
		printf '%s' ""
		return 0
	fi

	check_run_id=$(printf '%s\n' "$failed_job_json" | jq -r '(.check_run_url // "") | split("/") | last // empty')
	if job_annotations_indicate_billing_outage "$repo_slug" "$check_run_id"; then
		printf '%s' "infra:billing_annotation"
		return 0
	fi

	printf '%s' "job_not_started"
	return 0
}

extract_failure_signature() {
	local repo_slug="$1"
	local run_id="$2"
	local check_run_id="$3"
	local failed_job_json
	local zero_step_signature
	local logs
	local filtered_logs
	local failed_job_id

	failed_job_json=$(select_failed_job_json "$repo_slug" "$run_id" "$check_run_id")
	zero_step_signature=$(classify_failed_job_signature "$repo_slug" "$failed_job_json")
	if [[ -n "$zero_step_signature" ]]; then
		printf '%s' "$zero_step_signature"
		return 0
	fi

	logs=$(gh run view "$run_id" --repo "$repo_slug" --log-failed 2>/dev/null || true)
	if [[ -z "$logs" ]]; then
		# Fallback: --log-failed returned empty (logs expired, rate-limited, or run still
		# in progress). Try the jobs API to get the first failed job's logs directly.
		# This avoids the "no_failed_log_output" signature which produces unhelpful clusters.
		failed_job_id=$(printf '%s\n' "$failed_job_json" | jq -r '.id // empty')
		if [[ -n "$failed_job_id" ]]; then
			logs=$(gh api "repos/${repo_slug}/actions/jobs/${failed_job_id}/logs" 2>/dev/null || true)
		fi
	fi
	if [[ -z "$logs" ]]; then
		printf '%s' "$GFM_SIG_NO_FAILED_LOG_OUTPUT"
		return 0
	fi
	filtered_logs=$(filter_signature_noise_lines "$logs")

	# Check for known infrastructure error patterns before extracting a generic signature.
	# Log text is weaker evidence than a structured annotation or all-checks-failed
	# correlation, so preserve its provenance for the advisory corroboration gate.
	local infra_line
	infra_line=$(printf '%s\n' "$filtered_logs" | grep -iE "$CI_BILLING_OUTAGE_PATTERN" | head -1 || true)
	if [[ -n "$infra_line" ]]; then
		printf '%s' "infra:billing_log"
		return 0
	fi
	infra_line=$(printf '%s\n' "$filtered_logs" | grep -iE "Runner.*unavailable|no matching runner|runner.*not found" | head -1 || true)
	if [[ -n "$infra_line" ]]; then
		printf '%s' "infra:runner_log"
		return 0
	fi

	local candidate
	# Prefer an emitted workflow annotation over generic error words in the log.
	# A malformed/unstructured gh row can retain runner-echoed shell source such as
	# `echo "::error::..."`; requiring the annotation marker to start a payload
	# keeps that source from masking the actual terminal error (GH#29468).
	candidate=$(printf '%s\n' "$filtered_logs" | awk '
		{
			payload = $0
			n = split($0, fields, "\t")
			if (n >= 4) {
				payload = fields[4]
			} else if (n == 3) {
				# GH#39884: parse the timestamped payload, not the job/step prefix.
				payload = fields[3]
			}
			sub(/^20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9:.]+Z[[:space:]]+/, "", payload)
			gsub(/^[[:space:]]+/, "", payload)
			if (payload ~ /^(::error::|##\[error\])/) {
				print
				exit
			}
		}
	')
	if [[ -z "$candidate" ]]; then
		candidate=$(printf '%s\n' "$filtered_logs" | awk 'BEGIN{IGNORECASE=1} /error|exception|traceback|failed|denied|timeout|cannot|invalid|forbidden|unauthorized/ {print; exit}')
	fi
	if [[ -z "$candidate" ]]; then
		candidate=$(printf '%s\n' "$filtered_logs" | awk 'NF {print; exit}')
	fi

	normalize_signature_line "$candidate"
	return 0
}

fetch_notifications_json() {
	local since_iso="$1"
	local limit="$2"
	# NOSONAR - $limit is validated as [0-9]+ before call; $since_iso is output of date(1) in ISO format
	gh api "notifications?all=true&participating=false&per_page=${limit}&since=${since_iso}"
	return 0
}

load_pulse_repo_allowlist() {
	local repos_json_path="$1"
	if [[ ! -f "$repos_json_path" ]]; then
		printf '%s' ""
		return 0
	fi
	jq -r '.initialized_repos[] | select(.maintenance != false and .pulse == true and (.local_only // false) == false and (.slug // "") != "") | .slug' "$repos_json_path" 2>/dev/null | paste -sd ',' -
	return 0
}

resolve_repo_allowlist() {
	local explicit_allowlist="$1"
	local use_pulse_repos="$2"
	local repos_json_path="$3"

	if [[ -n "$explicit_allowlist" ]]; then
		printf '%s' "$explicit_allowlist"
		return 0
	fi

	if [[ "$use_pulse_repos" == true ]]; then
		load_pulse_repo_allowlist "$repos_json_path"
		return 0
	fi

	printf '%s' ""
	return 0
}

resolve_source_from_subject() {
	local subject_url="$1"
	local repo_slug="$2"
	local include_push_events="$3"

	local pr_number
	pr_number=$(printf '%s' "$subject_url" | sed -nE 's|.*/pulls/([0-9]+)$|\1|p')

	if [[ -n "$pr_number" ]]; then
		local pr_json
		pr_json=$(gh api "repos/${repo_slug}/pulls/${pr_number}" 2>/dev/null || printf '{}')
		local head_sha pr_state pr_draft
		head_sha=$(printf '%s\n' "$pr_json" | jq -r '.head.sha // empty')
		pr_state=$(printf '%s\n' "$pr_json" | jq -r '.state // empty')
		pr_draft=$(printf '%s\n' "$pr_json" | jq -r '.draft // false')
		# A notification can remain unread after its PR was superseded, closed, or
		# merged. Mining that stale check cannot identify a currently actionable
		# systemic failure and can combine several abandoned iterations into a
		# false cluster (GH#30197).
		if [[ "$pr_state" != "open" ]] || [[ -z "$head_sha" ]]; then
			return 1
		fi
		# Draft PRs are unfinished by definition, and repositories may require a
		# gate that fails every draft. Their failures are PR state, not shared CI
		# breakage; real systemic failures still surface on ready PRs and
		# default-branch runs (GH#40902).
		if [[ "$pr_draft" == true ]]; then
			return 1
		fi
		printf '%s\n' "pr|#${pr_number}|https://github.com/${repo_slug}/pull/${pr_number}|${pr_number}||${head_sha}"
		return 0
	fi

	local commit_sha
	commit_sha=$(parse_commit_sha_from_subject_url "$subject_url")
	if [[ "$include_push_events" != true ]] || [[ -z "$commit_sha" ]]; then
		return 1
	fi
	printf '%s\n' "push|${commit_sha:0:12}|https://github.com/${repo_slug}/commit/${commit_sha}||${commit_sha}|${commit_sha}"
	return 0
}

resolve_check_signature() {
	local run_json="$1"
	local run_id="$2"
	local repo_slug="$3"
	local include_logs="$4"
	local run_logs_checked="$5"
	local max_run_logs="$6"

	# For non-GitHub-Actions check runs (e.g., Codacy, SonarCloud), the details_url
	# points to the external app, not a GH Actions run — so run_id is empty and logs
	# can't be extracted. Use the conclusion as the signature instead of "signature_not_fetched"
	# to produce meaningful cluster grouping (GH#4696).
	if [[ -z "$run_id" ]]; then
		local app_name conclusion
		app_name=$(printf '%s\n' "$run_json" | jq -r '.app.name // "external"')
		conclusion=$(printf '%s\n' "$run_json" | jq -r '.conclusion // "unknown"')
		printf '%s' "${conclusion}:${app_name}"
		return 0
	fi

	if [[ "$include_logs" == true ]] && [[ "$run_logs_checked" -lt "$max_run_logs" ]]; then
		local check_run_id
		check_run_id=$(printf '%s\n' "$run_json" | jq -r '.id // empty')
		extract_failure_signature "$repo_slug" "$run_id" "$check_run_id"
		return 0
	fi

	# "signature_not_fetched" is an internal sentinel meaning log fetch was skipped
	# (budget exhausted). Distinct from GitHub conclusion values to avoid confusion.
	printf '%s' "signature_not_fetched"
	return 0
}

is_all_checks_failed() {
	local checks_json="$1"
	local failed_count="$2"
	local total_count
	total_count=$(printf '%s\n' "$checks_json" | jq '[.check_runs[] | select((.conclusion // "") != "")] | length')
	# All-checks-failed: every completed check run failed (no mixed pass/fail).
	# Requires at least 2 checks to avoid false positives on single-check repos.
	if [[ "$total_count" -ge 2 ]] && [[ "$failed_count" -eq "$total_count" ]]; then
		return 0
	fi
	return 1
}

fetch_pr_changed_paths_json() {
	local repo_slug="$1" pr_number="$2"
	if [[ -z "$repo_slug" ]] || [[ -z "$pr_number" ]]; then
		printf '%s\n' '[]'
		return 0
	fi

	local files
	if ! files=$(gh api --paginate "repos/${repo_slug}/pulls/${pr_number}/files?per_page=100" --jq '.[].filename' 2>/dev/null); then
		printf '%s\n' '[]'
		return 0
	fi
	printf '%s\n' "$files" | jq -c -R -s '[splits("\n") | select(length > 0)] | unique' || printf '%s\n' '[]'
	return 0
}

fetch_check_run_annotations_summary_json() {
	local repo_slug="$1" check_run_id="$2"
	if [[ -z "$repo_slug" ]] || [[ -z "$check_run_id" ]]; then
		printf '%s\n' '[]'
		return 0
	fi

	local annotations
	if ! annotations=$(gh api --paginate "repos/${repo_slug}/check-runs/${check_run_id}/annotations?per_page=100" \
		--jq '.[] | {path: (.path // ""), start_line: (.start_line // null), annotation_level: (.annotation_level // ""), title: (.title // ""), message: ((.message // .raw_details // "") | gsub("[\r\n\t]+"; " ") | .[0:220])}' 2>/dev/null); then
		printf '%s\n' '[]'
		return 0
	fi

	printf '%s\n' "$annotations" | jq -s -c '[.[] | select(((.path // "") | length) > 0 or ((.message // "") | length) > 0)][0:5]' 2>/dev/null || printf '%s\n' '[]'
	return 0
}

codefactor_signature_from_annotations() {
	local annotations_json="$1"
	local finding_signature
	finding_signature=$(printf '%s\n' "$annotations_json" | jq -r '
		[
			.[]
			| {
				severity: ({failure: 3, warning: 2, notice: 1}[.annotation_level] // 0),
				finding: ((.message // .title // empty)
				| gsub("[\\r\\n\\t]+"; " ")
				| gsub("[[:space:]]+"; " ")
				| sub("^[[:space:]]+"; "")
				| sub("[[:space:]]+$"; ""))
			}
			| select(.finding | length > 0)
		]
		| sort_by([-.severity, .finding])
		| .[0].finding // empty
	' 2>/dev/null || printf '')
	if [[ -n "$finding_signature" ]]; then
		printf 'failure:codefactor.io:%s' "$finding_signature"
	else
		printf 'failure:codefactor.io'
	fi
	return 0
}

emit_event_json() {
	local repo_slug="$1" source_kind="$2" source_ref="$3" source_url="$4"
	local pr_number="$5" commit_sha="$6" check_name="$7" conclusion="$8"
	local run_id="$9" html_url="${10}" details_url="${11}" completed_at="${12}"
	local signature="${13}" notification_updated_at="${14}" is_infra="${15}"
	local infra_reason="${16:-}"
	local affected_paths_json="${17:-[]}"
	local annotations_json="${18:-[]}"
	local failed_jobs_json="${19:-[]}"

	local pr_url=""
	if [[ -n "$pr_number" ]]; then
		pr_url="https://github.com/${repo_slug}/pull/${pr_number}"
	fi

	jq -n \
		--arg repo "$repo_slug" \
		--arg source_kind "$source_kind" \
		--arg source_ref "$source_ref" \
		--arg source_url "$source_url" \
		--arg pr_number "$pr_number" \
		--arg pr_url "$pr_url" \
		--arg commit_sha "$commit_sha" \
		--arg check_name "$check_name" \
		--arg conclusion "$conclusion" \
		--arg run_id "$run_id" \
		--arg run_url "$html_url" \
		--arg details_url "$details_url" \
		--arg completed_at "$completed_at" \
		--arg signature "$signature" \
		--arg notification_updated_at "$notification_updated_at" \
		--argjson is_infra "$is_infra" \
		--arg infra_reason "$infra_reason" \
		--argjson affected_paths "$affected_paths_json" \
		--argjson annotations "$annotations_json" \
		--argjson failed_jobs "$failed_jobs_json" \
		'{
			repo: $repo,
			source_kind: $source_kind,
			source_ref: $source_ref,
			source_url: (if $source_url == "" then null else $source_url end),
			pr_number: (if $pr_number == "" then null else ($pr_number | tonumber) end),
			pr_url: (if $pr_url == "" then null else $pr_url end),
			commit_sha: (if $commit_sha == "" then null else $commit_sha end),
			check_name: $check_name,
			conclusion: $conclusion,
			run_id: (if $run_id == "" then null else ($run_id | tonumber) end),
			run_url: (if $run_url == "" then null else $run_url end),
			details_url: (if $details_url == "" then null else $details_url end),
			completed_at: (if $completed_at == "" then null else $completed_at end),
			signature: $signature,
			notification_updated_at: (if $notification_updated_at == "" then null else $notification_updated_at end),
			is_infra: $is_infra,
			infra_reason: (if $infra_reason == "" then null else $infra_reason end),
			affected_paths: $affected_paths,
			annotations: $annotations,
			failed_jobs: $failed_jobs
		}'
	return 0
}

deduplicate_failed_events_json() {
	local events_json="$1"
	printf '%s\n' "$events_json" | jq '
		unique_by([
			.repo,
			(if ((.details_url // "") | length) > 0 then
				"details", .details_url
			elif .run_id != null then
				"run", (.run_id | tostring), .check_name
			else
				"source", .source_kind, .source_ref, .check_name, .signature,
				(.completed_at // "")
			end)
		] | join("|"))
	'
	return 0
}

# Filter check runs for failures. Two-pass approach:
# 1. Hard failures (failure, cancelled, timed_out, startup_failure) — always collected
# 2. action_required — only from GitHub Actions runs. External apps (Codacy, SonarCloud)
#    use action_required to mean "issues found for developer review", which is informational
#    not a CI failure. Including these creates false systemic clusters (GH#4696).
#
# Policy gate checks are excluded (GH#17831): checks that enforce workflow policy
# (e.g. maintainer review, assignee requirements) fail by design when policy is not met.
# Treating these as systemic CI failures creates false noise — they are not tooling defects.
# The exclusion list uses substring matching so minor name variations are still caught.
filter_failed_check_runs() {
	local checks_json="$1"
	# Select failed/cancelled check runs, then deduplicate cancelled-only groups by name.
	# When cancel-in-progress: true fires on multiple rapid events (label changes, synchronize),
	# GitHub records N identical cancelled check runs for the same commit — one per workflow
	# trigger. Without deduplication they exhaust the log-fetch budget (max_run_logs) and cause
	# subsequent genuine failures to emit "signature_not_fetched" clusters. (GH#18978)
	#
	# Superseded cancellations (GH#40329): a cancel-in-progress cancellation is not a failure
	# when a later run of the same check name completed successfully. Drop cancelled entries
	# whose group has no hard failure and a successful run completed after them. Cancelled-only
	# groups with no newer run, and groups mixing cancelled with failure, are still reported.
	printf '%s\n' "$checks_json" | jq '
		"cancelled" as $cx | "success" as $ok
		| def superseded_cancel($all):
			. as $r
			| .conclusion == $cx
			and ([$all[] | select(.name == $r.name)] as $g
				| ([$g[] | select(.conclusion | IN($ok,$cx,"skipped","neutral","") | not)] | length == 0)
				and ([$g[] | select(.conclusion == $ok
					and (.completed_at // "") > ($r.completed_at // ""))] | length > 0));
		[(.check_runs // [])[] | .conclusion = (.conclusion // "" | ascii_downcase)] as $all
		| [$all[] | select(superseded_cancel($all) | not) | select(
			(
				((.conclusion // "" | ascii_downcase) as $c |
					["failure",$cx,"timed_out","startup_failure"] | index($c))
				or
				((.conclusion // "" | ascii_downcase) == "action_required"
					and (.app.slug // "" | ascii_downcase) == "github-actions")
			)
			and
			# Exclude policy gate checks — these fail by design when policy is not met,
			# not because of a tooling defect. (GH#17831)
			((.name // "") | ascii_downcase | test("maintainer.*review|maintainer.*gate|assignee.*gate") | not)
		)]
		# Deduplicate: for each check name where EVERY entry is cancelled (i.e. the job
		# never ran in any attempt), keep only the latest-completed entry. This collapses
		# N rapid-cancellation duplicates into one, preventing budget exhaustion.
		| group_by(.name)
		| map(
			if all(.conclusion == $cx) and length > 1 then
				[sort_by(.completed_at // "") | last]
			else
				.
			end
		)
		| add // []
	'
	return 0
}
