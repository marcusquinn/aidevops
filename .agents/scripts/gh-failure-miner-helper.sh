#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# gh-failure-miner-helper.sh - Mine GitHub ci_activity notifications for systemic failures

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)" || exit 1
# shellcheck source=shared-constants.sh
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/shared-constants.sh" || true
# shellcheck source=ci-infra-signature-lib.sh
source "${SCRIPT_DIR}/ci-infra-signature-lib.sh" || exit 1

readonly DEFAULT_SINCE_HOURS=24
readonly DEFAULT_LIMIT=100
readonly DEFAULT_MAX_RUN_LOGS=8
readonly DEFAULT_SYSTEMIC_THRESHOLD=3
readonly DEFAULT_MAX_ISSUES=5
readonly DEFAULT_REPOS_JSON="${HOME}/.config/aidevops/repos.json"
readonly DEFAULT_ROUTINE_NAME="gh-failure-miner"
readonly DEFAULT_ROUTINE_SCHEDULE="15 * * * *"
readonly DEFAULT_ROUTINE_TITLE="GH failed notifications: systemic triage"
readonly JQ_COUNT='length'
readonly INFRA_REASON_ALL_CHECKS_FAILED='all_checks_failed'

# jq definitions shared by render_issue_body_markdown and build_systemic_issue_body
# so both issue-body renderers show the same Evidence lines and CodeFactor guidance
# (GH#40495). Prepend to a jq program: jq -r "${JQ_ISSUE_BODY_SHARED_DEFS}"'...'.
# shellcheck disable=SC2016 # literal jq program: $example is a jq variable
readonly JQ_ISSUE_BODY_SHARED_DEFS='
		def affected_paths_line($example):
			if (($example.affected_paths // []) | length) > 0 then
				"\n  affected files: " + (($example.affected_paths // []) | .[0:8] | join(", ")) +
				(if (($example.affected_paths // []) | length) > 8 then ", ..." else "" end)
			else "" end;
		def annotations_line($example):
			if (($example.annotations // []) | length) > 0 then
				"\n  reported findings: " + (($example.annotations // []) | .[0:3] | map(
					((.path // "unreported") + (if (.start_line // null) != null then ":" + ((.start_line // 0) | tostring) else "" end) +
					(if ((.title // "") | length) > 0 then " — " + .title elif ((.message // "") | length) > 0 then " — " + .message else "" end))
				) | join("; ")) +
				(if (($example.annotations // []) | length) > 3 then "; ..." else "" end)
			else "" end;
		def failed_jobs_line($example):
			if (($example.failed_jobs // []) | length) > 0 then
				"\n  failed jobs: " + (($example.failed_jobs // []) | .[0:8] | map("`" + . + "`") | join(", "))
			else "" end;
		def codefactor_fix_guidance:
			"- CodeFactor is an external advisory/static-analysis check. GitHub Actions logs usually only show `failure:codefactor.io`; the file, line, and rule are GitHub check-run annotations (listed as `reported findings` in Evidence when the miner fetched them).\n" +
			"- Read all annotations for the exact failed check run. A native check-run link in Evidence (`https://github.com/<owner>/<repo>/runs/<check-run-id>`, with no `/actions/` segment) ends with its id, and `gh api --paginate \"repos/<owner>/<repo>/check-runs/<check-run-id>/annotations?per_page=100\" --jq \"map({path, start_line, title, message})\"` reads every annotation page.\n" +
			"- An `/actions/runs/<run-id>` link holds a workflow-run id, not a check-run id; get the commit it ran on with `gh api \"repos/<owner>/<repo>/actions/runs/<run-id>\" --jq .head_sha`. With that SHA, or when Evidence has no run link, find the check-run id from the commit that failed: `gh api \"repos/<owner>/<repo>/commits/<failing-sha>/check-runs?check_name=CodeFactor\" --jq \".check_runs[].id\"` (use the failing SHA, not a newer PR head).\n" +
			"- The CodeFactor details URL renders client-side, so fetching it usually returns no findings. Open it in a browser only when no check run exists (CodeFactor reporting through commit statuses) or the annotations are empty.\n" +
			"- If neither the annotations nor the details URL are accessible, use the `affected files` evidence from the failing PRs to identify the nearest local linter/static-analysis guard before editing.\n" +
			"- Reproduce the provider finding locally with the nearest repo linter/style/static-analysis command, fix the source issue rather than suppressing CodeFactor, and add a focused regression guard for the reported rule/file.\n" +
			"- A ShellCheck code (`SC####`) that local ShellCheck does not report can come from a newer ShellCheck release; fix the cited pattern at the cited line rather than guessing at nearby code.\n" +
			"\n## Worker Guidance\n" +
			"1. Read the CodeFactor check-run annotations first (`reported findings` in Evidence, or the annotations API above); do not infer the reported file/rule from the GitHub run alone.\n" +
			"2. If CodeFactor details are unavailable from both the annotations API and the details URL, inspect the affected files listed in Evidence and the closest existing lint/test guard for those file types. If no focused guard exists, add one under `.agents/scripts/tests/` or the target package tests.\n" +
			"3. Run the focused guard plus the nearest local linter before opening a PR.\n";
'

print_usage() {
	cat <<'EOF'
gh-failure-miner-helper.sh - Mine GitHub failed CI notifications for root causes

Usage:
  gh-failure-miner-helper.sh collect [options]
  gh-failure-miner-helper.sh report [options]
  gh-failure-miner-helper.sh issue-body [options]
  gh-failure-miner-helper.sh create-issues [options]
  gh-failure-miner-helper.sh prefetch [options]
  gh-failure-miner-helper.sh install-launchd-routine [options]

Commands:
  collect     Emit JSON array of failed CI events from notification threads
  report      Print markdown summary with systemic-pattern candidates
  issue-body  Print markdown issue body for top systemic candidate
  create-issues  Create/update systemic root-cause issues for candidate clusters
  prefetch    Print compact pulse-ready summary section
  install-launchd-routine  One-shot launchd installer for systemic failure miner routine

Options:
  --since-hours N     Look back N hours (default: 24)
  --limit N           Notification API page size (default: 100, max: 100)
  --repos CSV         Optional repo allowlist (owner/repo,comma-separated)
  --pulse-repos       Auto-load repo allowlist from repos.json pulse=true entries
  --repos-json PATH   Custom repos.json path (default: ~/.config/aidevops/repos.json)
  --pr-only           Exclude push notifications; analyze PR notifications only
  --no-log-signatures Skip `gh run view --log-failed` signature extraction
  --max-run-logs N    Max workflow runs to inspect for signatures (default: 8)
  --systemic-threshold N  Minimum events per cluster to treat as systemic (default: 3)
  --max-issues N      Max issues to create in one run (default: 5)
  --label NAME        Extra label for created issues (repeatable)
  --dry-run           Show candidate issues without creating them
  --help, -h          Show help

Examples:
  gh-failure-miner-helper.sh collect --since-hours 12 --pulse-repos
  gh-failure-miner-helper.sh report --since-hours 24
  gh-failure-miner-helper.sh issue-body --since-hours 48 --max-run-logs 12
  gh-failure-miner-helper.sh create-issues --since-hours 24 --pulse-repos --label auto-dispatch
  gh-failure-miner-helper.sh install-launchd-routine --dry-run
EOF
	return 0
}

die() {
	local message="$1"
	printf '[ERROR] %s\n' "$message" >&2
	return 1
}

require_option_value() {
	local option_name="$1"
	local arg_count="$2"
	if [[ "$arg_count" -lt 2 ]]; then
		die "${option_name} requires a value"
		return 1
	fi
	return 0
}

require_positive_integer() {
	local option_name="$1"
	local value="$2"
	if [[ ! "$value" =~ ^[0-9]+$ ]]; then
		die "${option_name} must be a positive integer"
		return 1
	fi
	return 0
}

require_tools() {
	if ! command -v gh >/dev/null 2>&1; then
		die "gh CLI is required"
		return 1
	fi
	if ! command -v jq >/dev/null 2>&1; then
		die "jq is required"
		return 1
	fi
	if ! gh auth status >/dev/null 2>&1; then
		die "gh CLI is not authenticated"
		return 1
	fi
	return 0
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
		printf '%s' "no_failed_log_output"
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

	if [[ "$use_pulse_repos" == "true" ]]; then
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
		if [[ "$pr_draft" == "true" ]]; then
			return 1
		fi
		printf '%s\n' "pr|#${pr_number}|https://github.com/${repo_slug}/pull/${pr_number}|${pr_number}||${head_sha}"
		return 0
	fi

	local commit_sha
	commit_sha=$(parse_commit_sha_from_subject_url "$subject_url")
	if [[ "$include_push_events" != "true" ]] || [[ -z "$commit_sha" ]]; then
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

	if [[ "$include_logs" == "true" ]] && [[ "$run_logs_checked" -lt "$max_run_logs" ]]; then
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
	local is_infra="false"
	local infra_reason=""
	if is_all_checks_failed "$checks_json" "$failed_count"; then
		is_infra="true"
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
		if [[ "$include_logs" == "true" ]] && [[ -n "$run_id" ]] && [[ "$run_logs_checked" -lt "$max_run_logs" ]] &&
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
			event_is_infra="true"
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
# group counts only when its newest completed run also failed, so recovered
# failures never cluster (GH#30197 rule, GH#39228).
#
# Settle window (GH#40695): a group whose newest run is a zero-job
# startup_failure is a likely transient GitHub Actions platform outage, so it is
# held back until that run is older than GH_FAILURE_MINER_STARTUP_SETTLE_SECS
# (default 1800) with no later success. Optional $3 overrides "now" (epoch).
select_current_workflow_failures_json() {
	local runs_json="$1"
	local default_branch="$2"
	local now_epoch="${3:-$(date +%s)}"
	local settle_secs="${GH_FAILURE_MINER_STARTUP_SETTLE_SECS:-1800}"
	printf '%s\n' "$runs_json" | jq -c --arg default_branch "$default_branch" --argjson now "$now_epoch" --argjson settle "$settle_secs" --argjson failing '["failure", "timed_out", "startup_failure"]' '
		[(.workflow_runs // [])[]
			| select(.status == "completed")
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
		| map(.[] | select(.conclusion as $c | $failing | index($c)))
	'
	return 0
}

# Fetch only the repo-level runs that select_current_workflow_failures_json can
# keep, filtered server-side by event (and by default branch for push), merged
# and de-duplicated. One unfiltered page of 100 runs covered only ~25 minutes on
# a busy repo (2,500 runs in 11 h), so an hourly miner never saw default-branch
# push failures such as a workflow file that GitHub rejects (GH#39466).
fetch_repo_level_runs_json() {
	local repo_slug="$1" since_iso="$2" default_branch="$3"
	local event="" query="" pages="" branch_uri=""

	branch_uri=$(printf '%s' "$default_branch" | jq -sRr '@uri')
	for event in push schedule workflow_dispatch issues pull_request_target; do
		query="created=%3E%3D${since_iso}&event=${event}&per_page=100"
		case "$event" in
		push) query="${query}&branch=${branch_uri}" ;;
		*) ;;
		esac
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

# Names of the jobs that failed in a workflow run, as a JSON array ([] when the
# lookup fails or the run never started a job).
fetch_run_failed_job_names_json() {
	local repo_slug="$1" run_id="$2"
	local names=""
	# NOSONAR - $repo_slug is a validated owner/repo slug; $run_id is numeric
	names=$(gh api --paginate "repos/${repo_slug}/actions/runs/${run_id}/jobs?per_page=100" \
		--jq '.jobs[]? | select((.conclusion // "") | test("^(failure|timed_out)$")) | .name' 2>/dev/null | jq -cs 'unique') || names=""
	printf '%s\n' "$names" | jq -ce 'if type == "array" then . else empty end' 2>/dev/null || printf '%s\n' '[]'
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

# GH#41490: true when every failed job is a scan job (scan, scan-daily) or the
# aggregating gate, with at least one scan job. Input: JSON array of job names.
failed_jobs_scan_only() {
	local failed_jobs_json="$1"
	printf '%s\n' "$failed_jobs_json" | jq -e '
		arrays | length > 0
		and all(.[]; test("^(scan|scan-daily|gate)$"))
		and any(.[]; test("^scan(-daily)?$"))' >/dev/null 2>&1
	return $?
}

# GH#41490: true when an open `scan`-labelled issue already references the run
# (id or URL) in its body or comments. Lookup failures return 1 (file as before).
# Args: repo slug, run id
run_tracked_on_open_scan_issue() {
	local repo_slug="$1" run_id="$2"
	local issues_json="" number="" body_hit="" comments=""
	# Run URL or bounded plain id (a shorter id never matches inside a longer one).
	local pattern="(^|[^0-9])${run_id}([^0-9]|$)"
	[[ "$run_id" =~ ^[0-9]+$ ]] || return 1
	# NOSONAR - $repo_slug is a validated owner/repo slug
	issues_json=$(gh api --paginate "repos/${repo_slug}/issues?labels=scan&state=open&per_page=100" \
		--jq '.[] | select(.pull_request == null) | {number, body: (.body // "")}' 2>/dev/null | jq -cs '.') || return 1
	printf '%s\n' "$issues_json" | jq -e 'arrays' >/dev/null 2>&1 || return 1
	body_hit=$(printf '%s\n' "$issues_json" | jq -r --arg re "$pattern" '[.[] | select(.body | test($re))] | .[0].number // empty' 2>/dev/null) || body_hit=""
	[[ -n "$body_hit" ]] && return 0
	while IFS= read -r number; do
		[[ "$number" =~ ^[0-9]+$ ]] || continue
		# NOSONAR - $number is numeric
		comments=$(gh api --paginate "repos/${repo_slug}/issues/${number}/comments?per_page=100" \
			--jq '.[].body // ""' 2>/dev/null) || continue
		grep -Eq "$pattern" <<<"$comments" && return 0
	done < <(printf '%s\n' "$issues_json" | jq -r '.[].number' 2>/dev/null)
	return 1
}

# GH#41490: when `gate` failed, true only when the workflow at the run's commit
# declares `gate` with `needs:` listing only scan jobs (it just aggregates them).
# Lookup or parse failures return 1 (file as before).
# Args: repo slug, workflow path, head sha
gate_job_only_aggregates_scans() {
	local repo_slug="$1" workflow_path="$2" head_sha="$3"
	local needs="" content=""
	[[ -n "$workflow_path" && "$head_sha" =~ ^[0-9a-f]{7,40}$ ]] || return 1
	# NOSONAR - $repo_slug is a validated slug; $workflow_path comes from the Actions API
	content=$(gh api -H "Accept: application/vnd.github.raw+json" \
		"repos/${repo_slug}/contents/${workflow_path}?ref=${head_sha}" 2>/dev/null) || return 1
	needs=$(awk '
		/^  gate:[[:space:]]*$/ { in_gate = 1; in_needs = 0; next }
		in_gate && /^  [A-Za-z0-9_-]+:/ { in_gate = 0; in_needs = 0 }
		in_gate && /^    needs:/ {
			in_needs = 1
			line = $0; sub(/^    needs:[[:space:]]*/, "", line); gsub(/[][,"\047]/, " ", line)
			n = split(line, parts, /[[:space:]]+/)
			for (i = 1; i <= n; i++) if (parts[i] != "") print parts[i]
			next
		}
		in_gate && in_needs && /^      -[[:space:]]/ { line = $0; sub(/^      -[[:space:]]*/, "", line); gsub(/["\047[:space:]]/, "", line); print line; next }
		in_gate && in_needs && /^    [A-Za-z]/ { in_needs = 0 }
	' <<<"$content")
	[[ -n "$needs" ]] || return 1
	grep -Evq '^(scan|scan-daily)$' <<<"$needs" && return 1
	return 0
}

# Emit workflow-run events for one repo. Prints the updated run_logs_checked count.
emit_workflow_run_events() {
	local repo_slug="$1" since_iso="$2" include_logs="$3"
	local run_logs_checked="$4" max_run_logs="$5" event_file="$6"

	local default_branch runs_json failed_json
	default_branch=$(gh api "repos/${repo_slug}" --jq '.default_branch' 2>/dev/null || printf '')
	if [[ -z "$default_branch" ]]; then
		printf '%s' "$run_logs_checked"
		return 0
	fi
	runs_json=$(fetch_repo_level_runs_json "$repo_slug" "$since_iso" "$default_branch")
	failed_json=$(select_current_workflow_failures_json "$runs_json" "$default_branch" 2>/dev/null || printf '[]')

	local count index=0
	local current_group="" group_superseded="false"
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
		local failed_jobs_json="[]"
		if [[ "$group_key" != "$current_group" ]]; then
			current_group="$group_key"
			group_superseded="false"
			failed_jobs_json=$(fetch_run_failed_job_names_json "$repo_slug" "$run_id")
			if workflow_failure_superseded_cross_event "$repo_slug" "$runs_json" "$run_json" "$default_branch" "$failed_jobs_json"; then
				group_superseded="true"
			fi
		fi
		[[ "$group_superseded" == "true" ]] && continue
		# GH#41490: scan-only failures already tracked on an open `scan` issue.
		# Older runs of a group have no job list yet: classify each run on its own jobs.
		local scan_jobs_json="$failed_jobs_json"
		[[ "$scan_jobs_json" == "[]" ]] && scan_jobs_json=$(fetch_run_failed_job_names_json "$repo_slug" "$run_id")
		if failed_jobs_scan_only "$scan_jobs_json" &&
			{ ! jq -e 'index("gate")' <<<"$scan_jobs_json" >/dev/null 2>&1 ||
				gate_job_only_aggregates_scans "$repo_slug" "$workflow_path" "$head_sha"; } &&
			run_tracked_on_open_scan_issue "$repo_slug" "$run_id"; then
			echo "emit_workflow_run_events: skip ${repo_slug} run ${run_id}: scan-only failure already tracked on an open scan issue (GH#41490)" >&2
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
		if [[ "$include_logs" == "true" ]] && [[ "$run_logs_checked" -lt "$max_run_logs" ]] &&
			signature_consumed_log_fetch "$signature"; then
			run_logs_checked=$((run_logs_checked + 1))
		fi

		signature=$(ci_classify_startup_failure_signature "$conclusion" "$signature")

		local is_infra="false" infra_reason=""
		if [[ "$signature" == infra:* ]]; then
			is_infra="true"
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

	local index=0
	while [[ "$index" -lt "$thread_count" ]]; do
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
	if [[ -n "$allowlist_csv" ]]; then
		local workflow_repo
		while IFS= read -r workflow_repo; do
			[[ -n "$workflow_repo" ]] || continue
			run_logs_checked=$(emit_workflow_run_events "$workflow_repo" "$since_iso" \
				"$include_logs" "$run_logs_checked" "$max_run_logs" "$event_file")
		done < <(printf '%s\n' "$allowlist_csv" | tr ',' '\n')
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

# GH#40269: a successful scan rejecting added smells is a PR defect, not proof
# of shared tooling failure. Keep these events visible without systemic dispatch.
# Match the executed exit-1 annotation narrowly; scan errors remain candidates.
classify_pr_specific_failures_json() {
	local events_json="$1"
	printf '%s\n' "$events_json" | jq 'map(. + {
		pr_specific: (
			.source_kind == "pr"
			and ((.check_name // "") | test("^Qlty Smell Regression$"; "i"))
			and ((.signature // "") | test("^(##\\[error\\]|::error::)Qlty smell regression detected \\(exit 1\\)\\.( Add the '\''ratchet-bump'\'' label to override if justified \\(maintainer only\\)\\.)?$"))
		)
	})'
	return 0
}

render_report_markdown() {
	local events_json="$1"
	local systemic_threshold="$2"
	classify_pr_specific_failures_json "$events_json" | jq -r '
		def systemic: .count >= $min_count and (.pr_specific | not);
		def key: (.check_name + " | " + .signature);
		"## GitHub Failed Notification Report",
		"",
		("- Total failed events: " + ((length) | tostring)),
		("- Unique repos: " + ((map(.repo) | unique | length) | tostring)),
		("- Unique sources: " + ((map(.repo + "|" + .source_kind + "|" + .source_ref) | unique | length) | tostring)),
		("- Push sources: " + ((map(select(.source_kind == "push")) | length) | tostring)),
		("- PR sources: " + ((map(select(.source_kind == "pr")) | length) | tostring)),
		"",
		"### Top Failure Clusters",
		(if length == 0 then
		  "- No failed CI events found in the selected notification window"
		 else
		  (sort_by(key)
		   | group_by(key)
		   | map({
			      check_name: .[0].check_name,
			      signature: .[0].signature,
			      pr_specific: all(.[]; .pr_specific),
			      count: length,
			      repos: (map(.repo) | unique),
			      sources: (map(.repo + "|" + .source_kind + "|" + .source_ref) | unique)
			    })
			   | sort_by(-.count)
			   | .[:12]
			   | map("- [" + (if systemic then "SYSTEMIC" else "local" end) + "] " + .check_name + " :: " + .signature + " (" + (.count|tostring) + " events, repos=" + ((.repos|length)|tostring) + ", sources=" + ((.sources|length)|tostring) + ")")
			   | .[])
		 end)
	' --argjson min_count "$systemic_threshold"
	return 0
}

render_issue_body_markdown() {
	local events_json="$1"
	local systemic_threshold="$2"
	classify_pr_specific_failures_json "$events_json" | jq -r "${JQ_ISSUE_BODY_SHARED_DEFS}"'
		def qlty_empty_sarif_signature($check_name; $signature):
			((($check_name // "") | test("Qlty[[:space:]]+Smell[[:space:]]+Threshold"; "i"))
				 and (($signature // "") | test("empty[[:space:]-]*SARIF"; "i")));
		def pulse_unbound_var_signature($check_name; $signature):
			((($check_name // "") | test("Pulse[[:space:]]+Unbound-Var[[:space:]]+Lint"; "i"))
				 or (($signature // "") | test("Pulse[[:space:]]+unbound-var[[:space:]]+violations[[:space:]]+found|multi-var[[:space:]]+local[[:space:]]+without[[:space:]]+init|pulse-unbound-var"; "i")));
		def systemic_fix_guidance($check_name; $signature):
			if ((($check_name // "") | test("CodeFactor"; "i")) or ($signature == "failure:codefactor.io")) then
				codefactor_fix_guidance
			elif qlty_empty_sarif_signature($check_name; $signature) then
				"- Qlty Smell Threshold empty-SARIF failures are shared tooling failures, not PR-specific smell regressions.\n" +
				"- Harden the absolute threshold workflow/helper so empty `qlty smells --all --sarif` output emits diagnostic warning context and does not block unrelated PRs.\n" +
				"- Keep valid SARIF output blocking when the count exceeds `QLTY_SMELL_THRESHOLD`, and keep the delta-based qlty regression gate as the PR-specific smell guard.\n" +
				"\n## Worker Guidance\n" +
				"1. Edit `.agents/scripts/qlty-smell-threshold-helper.sh` and `.github/workflows/code-quality.yml`; do not change application files to satisfy an empty-SARIF signature.\n" +
				"2. Add or update `.agents/scripts/tests/test-qlty-smell-threshold-helper.sh` to cover empty, valid-pass, and valid-fail SARIF paths.\n" +
				"3. Run `shellcheck .agents/scripts/qlty-smell-threshold-helper.sh .agents/scripts/tests/test-qlty-smell-threshold-helper.sh` plus the focused qlty threshold helper test before opening a PR.\n"
			elif pulse_unbound_var_signature($check_name; $signature) then
				"- Pulse Unbound-Var Lint is a PR-specific shell safety gate; repeated failures usually mean multiple PR branches introduced `local foo bar` declarations, not that the workflow itself is broken.\n" +
				"- Read the `<!-- pulse-unbound-var-check -->` PR comment or failed log report and fix the listed `pulse-*.sh` files by initialising every local variable at declaration time.\n" +
				"- Only edit `.github/workflows/pulse-unbound-var-check.yml` or `.agents/scripts/pulse-unbound-var-check.sh` when the reported file lines are false positives or the report cannot identify the offending lines.\n" +
				"\n## Worker Guidance\n" +
				"1. Open each Evidence PR comment containing `<!-- pulse-unbound-var-check -->`; use the reported file paths and line numbers as the authoritative target list.\n" +
				"2. Fix each listed declaration with explicit initialisers, e.g. `local now=0 elapsed=0` or `local _cached_prs=\"\" _cached_issues=\"\"`.\n" +
				"3. Run `.agents/scripts/pulse-unbound-var-check.sh --scan-files <changed pulse scripts>` plus `shellcheck` on the changed shell files before opening a PR.\n"
			else
				"- Patch the failing workflow/check once at the source (workflow file, shared action, or toolchain pin), then rerun failed checks on affected PRs.\n" +
				"- Add a regression guard to detect this signature early in future pulses.\n"
			end;
		def key: (.check_name + "|" + .signature);
		(map(select(.pr_specific | not)) | sort_by(key)
		 | group_by(key)
		 | map({
			 check_name: .[0].check_name,
			 signature: .[0].signature,
			 count: length,
			 repos: (map(.repo) | unique),
			 sources: (map(.repo + "|" + .source_kind + "|" + .source_ref) | unique),
				 examples: (.[0:5] | map({repo, source_kind, source_ref, source_url, run_url, details_url, conclusion, affected_paths, annotations, failed_jobs}))
		   })
		 | sort_by(-.count)
		 | .[0]) as $top
		| if ($top == null) then
			"No failed CI events found for the selected notification window."
		  else
			"## Summary\n" +
			"- Pattern: `" + $top.check_name + "`\n" +
			"- Error signature: `" + $top.signature + "`\n" +
			"- Events observed: " + ($top.count|tostring) + "\n" +
			"- Systemic threshold: " + ($min_count|tostring) + "\n" +
			"- Repos impacted: " + (($top.repos|length)|tostring) + "\n\n" +
			"## Why this looks systemic\n" +
			"- The same failing check/signature appears across multiple notifications in a short window.\n" +
			"- Notifications come from PR and/or push check failures, indicating a shared CI/tooling issue.\n\n" +
			"## Evidence\n" +
			($top.examples | map("- " + .repo + " [" + .source_kind + ":" + .source_ref + "] (" + .conclusion + ")" +
			  (if .source_url != null then " - " + .source_url else "" end) +
			  (if .run_url != null then " - " + .run_url else "" end) +
			  (if .details_url != null then " - " + .details_url else "" end) +
			  failed_jobs_line(.) +
			  affected_paths_line(.) +
			  annotations_line(.)
			) | join("\n")) + "\n\n" +
			"## Root Cause Hypothesis\n" +
			"- Workflow/config regression or shared dependency/integration break in `" + $top.check_name + "`.\n\n" +
			"## Proposed Systemic Fix\n" +
			systemic_fix_guidance($top.check_name; $top.signature)
		  end
	' --argjson min_count "$systemic_threshold"
	return 0
}

build_repo_clusters_json() {
	local events_json="$1"
	classify_pr_specific_failures_json "$events_json" | jq '[sort_by(.repo + "|" + .check_name + "|" + .signature) | group_by(.repo + "|" + .check_name + "|" + .signature)[] | {
		repo: .[0].repo,
		check_name: .[0].check_name,
		signature: .[0].signature,
		pr_specific: all(.[]; .pr_specific),
		count: length,
		newest_event_at: (map(.completed_at // empty) | max // null),
		scheduled: (any(.[]; .source_kind == "workflow" and ((.source_ref // "") | startswith("schedule:")))),
		is_infra: (any(.[]; .is_infra == true)),
		infra_reasons: (map(.infra_reason // empty) | unique),
		sources: (map(.source_kind + ":" + .source_ref) | unique),
		examples: (.[0:5] | map({source_kind, source_ref, source_url, run_url, details_url, conclusion, affected_paths, annotations, failed_jobs}))
	}] | sort_by(-.count)'
	return 0
}

# Build a consolidated infrastructure advisory cluster for a repo.
# Groups all infra-flagged events into a single advisory per repo per outage window.
build_infra_advisory_cluster() {
	local events_json="$1"
	local repo_slug="$2"
	local systemic_threshold="${3:-2}"
	printf '%s\n' "$events_json" | jq --arg repo "$repo_slug" \
		--arg strong_all_checks "$INFRA_REASON_ALL_CHECKS_FAILED" \
		--argjson min_count "$systemic_threshold" '
		[.[] | select(.repo == $repo and .is_infra == true)] as $infra_events |
		($infra_events | map(.source_kind + ":" + .source_ref) | unique) as $sources |
		($infra_events | map(.infra_reason // empty) | unique) as $reasons |
		($reasons | any(. == "billing_annotation" or . == $strong_all_checks)) as $has_strong_evidence |
		if ($infra_events | length) == 0 or
			($has_strong_evidence | not) and
			(($infra_events | length) < $min_count or ($sources | length) < 2)
		then null
		else {
			repo: $repo,
			check_name: "multiple-checks",
			check_names: ($infra_events | map(.check_name) | unique),
			signature: "infra:outage",
			count: ($infra_events | length),
			is_infra: true,
			infra_reasons: $reasons,
			sources: $sources,
			examples: ($infra_events[0:5] | map({source_kind, source_ref, source_url, run_url, details_url, conclusion}))
		}
		end
	'
	return 0
}

compute_pattern_id() {
	local input_value="$1"
	# SHA-256 for content fingerprinting (not cryptographic security).
	# Truncated to 12 hex chars for human-readable dedup IDs.
	if command -v shasum >/dev/null 2>&1; then
		printf '%s' "$input_value" | shasum -a 256 | awk '{print $1}' | cut -c1-12
		return 0
	fi
	printf '%s' "$input_value" | md5 | cut -c1-12
	return 0
}

build_issue_title() {
	local check_name="$1"
	local count="$2"
	local is_infra="${3:-false}"
	if [[ "$is_infra" == "true" ]]; then
		printf 'Infrastructure advisory: %s events observed' "$count"
	else
		printf 'Systemic CI failure: %s (%s events)' "$check_name" "$count"
	fi
	return 0
}

build_infra_issue_body() {
	local cluster_json="$1"
	local pattern_id="$2"
	local threshold="$3"

	printf '%s\n' "$cluster_json" | jq -r '
		def infrastructure_reason_lines($threshold; $all_checks_reason):
			(.infra_reasons // []) as $reasons |
			(if ($reasons | index($all_checks_reason)) != null then
				"- Every completed check failed in at least one source containing two or more checks.\n"
			 else "" end) +
			(if ($reasons | index("billing_annotation")) != null then
				"- A structured check annotation reported billing or spending exhaustion.\n"
			 else "" end) +
			(if ($reasons | any(. == "billing_log" or . == "runner_log")) then
				"- " + (.count | tostring) + " matching infrastructure log events across " +
				(((.sources // []) | length) | tostring) + " sources met the systemic threshold of " +
				($threshold | tostring) + ".\n"
			 else "" end);
		"## Summary\n" +
		"- Affected checks: " + ((.check_names // [(.check_name // "multiple-checks")]) | join(", ")) + "\n" +
		"- Events observed: " + (.count|tostring) + "\n" +
		"- Sources affected: " + (((.sources // []) | length)|tostring) + "\n\n" +
		"## Why this looks like infrastructure\n" +
		infrastructure_reason_lines($threshold; $all_checks_reason) + "\n" +
		"## Evidence\n" +
		((.examples // []) | map("- " + (.source_kind // "source") + ":" + (.source_ref // "unknown") + " (" + (.conclusion // "unknown") + ")" +
		  (if .source_url != null then " - " + .source_url else "" end) +
		  (if .run_url != null then " - " + .run_url else "" end) +
		  (if .details_url != null then " - " + .details_url else "" end)
		) | join("\n")) + "\n\n" +
		"## Recommended Action\n" +
		"- Verify billing status and runner availability.\n" +
		"- Re-run failed workflows after the infrastructure issue is resolved.\n" +
		"- Do NOT make code changes to fix this — the root cause is external.\n\n" +
		"Signal tag: `gh-failure-miner:" + $pattern_id + "`\n"
	' --arg pattern_id "$pattern_id" \
		--arg all_checks_reason "$INFRA_REASON_ALL_CHECKS_FAILED" \
		--argjson threshold "$threshold"
	return $?
}

build_systemic_issue_body() {
	local cluster_json="$1"
	local pattern_id="$2"
	local threshold="$3"

	printf '%s\n' "$cluster_json" | jq -r "${JQ_ISSUE_BODY_SHARED_DEFS}"'
		def workflow_files_scope($examples):
			([$examples[] | (.affected_paths // [])[] | select(startswith(".github/workflows/"))] | unique) as $paths
			| if ($paths | length) > 0 then
				"\n### Files Scope\n" + ($paths | map("- `" + . + "`") | join("\n")) + "\n\n"
			else "" end;
		def qlty_empty_sarif_signature($check_name; $signature):
			((($check_name // "") | test("Qlty[[:space:]]+Smell[[:space:]]+Threshold"; "i"))
				 and (($signature // "") | test("empty[[:space:]-]*SARIF"; "i")));
		def pulse_unbound_var_signature($check_name; $signature):
			((($check_name // "") | test("Pulse[[:space:]]+Unbound-Var[[:space:]]+Lint"; "i"))
				 or (($signature // "") | test("Pulse[[:space:]]+unbound-var[[:space:]]+violations[[:space:]]+found|multi-var[[:space:]]+local[[:space:]]+without[[:space:]]+init|pulse-unbound-var"; "i")));
		def systemic_fix_guidance($check_name; $signature):
			if ((($check_name // "") | test("CodeFactor"; "i")) or ($signature == "failure:codefactor.io")) then
				codefactor_fix_guidance
			elif qlty_empty_sarif_signature($check_name; $signature) then
				"- Qlty Smell Threshold empty-SARIF failures are shared tooling failures, not PR-specific smell regressions.\n" +
				"- Harden the absolute threshold workflow/helper so empty `qlty smells --all --sarif` output emits diagnostic warning context and does not block unrelated PRs.\n" +
				"- Keep valid SARIF output blocking when the count exceeds `QLTY_SMELL_THRESHOLD`, and keep the delta-based qlty regression gate as the PR-specific smell guard.\n" +
				"\n## Worker Guidance\n" +
				"1. Edit `.agents/scripts/qlty-smell-threshold-helper.sh` and `.github/workflows/code-quality.yml`; do not change application files to satisfy an empty-SARIF signature.\n" +
				"2. Add or update `.agents/scripts/tests/test-qlty-smell-threshold-helper.sh` to cover empty, valid-pass, and valid-fail SARIF paths.\n" +
				"3. Run `shellcheck .agents/scripts/qlty-smell-threshold-helper.sh .agents/scripts/tests/test-qlty-smell-threshold-helper.sh` plus the focused qlty threshold helper test before opening a PR.\n"
			elif pulse_unbound_var_signature($check_name; $signature) then
				"- Pulse Unbound-Var Lint is a PR-specific shell safety gate; repeated failures usually mean multiple PR branches introduced `local foo bar` declarations, not that the workflow itself is broken.\n" +
				"- Read the `<!-- pulse-unbound-var-check -->` PR comment or failed log report and fix the listed `pulse-*.sh` files by initialising every local variable at declaration time.\n" +
				"- Only edit `.github/workflows/pulse-unbound-var-check.yml` or `.agents/scripts/pulse-unbound-var-check.sh` when the reported file lines are false positives or the report cannot identify the offending lines.\n" +
				"\n## Worker Guidance\n" +
				"1. Open each Evidence PR comment containing `<!-- pulse-unbound-var-check -->`; use the reported file paths and line numbers as the authoritative target list.\n" +
				"2. Fix each listed declaration with explicit initialisers, e.g. `local now=0 elapsed=0` or `local _cached_prs=\"\" _cached_issues=\"\"`.\n" +
				"3. Run `.agents/scripts/pulse-unbound-var-check.sh --scan-files <changed pulse scripts>` plus `shellcheck` on the changed shell files before opening a PR.\n"
			else
				"- Fix the workflow/check at the source, then rerun failed checks on affected PRs.\n" +
				"- Add a regression guard for this signature in pulse routine outputs.\n" +
				"- For workflow-run evidence, start from the `failed jobs` and the workflow file under `affected files`; that file and the scripts its failed jobs call are the files scope.\n" +
				"- If a later run on the default branch already passes the same jobs, or the failure is confined to findings the repo already tracks, close this issue as already satisfied with that run or tracker linked.\n"
			end;
		((.scheduled // false) and (.count < $threshold)) as $scheduled_rule |
		"## Summary\n" +
		"- Pattern: `" + .check_name + "`\n" +
		"- Error signature: `" + .signature + "`\n" +
		"- Scope: this repo\n" +
		"- Events observed: " + (.count|tostring) + "\n" +
		(if $scheduled_rule then
			"- Systemic rule: newest scheduled run still failed (GH#39472; one scheduled event per window, threshold " + ($threshold|tostring) + " does not apply)\n\n"
		else
			"- Systemic threshold: " + ($threshold|tostring) + "\n\n"
		end) +
		"## Why this looks systemic\n" +
		(if $scheduled_rule then
			"- The newest scheduled run of this workflow failed and no later run on the default branch passed the same jobs.\n" +
			"- A scheduled run has no PR to repair it, so the failure persists until the workflow or its inputs are fixed.\n\n"
		else
			"- The same check/signature failed repeatedly within the notification window.\n" +
			"- This suggests a shared workflow/tooling defect rather than a PR-specific code problem.\n\n"
		end) +
		"## Evidence\n" +
		(.examples | map("- " + .source_kind + ":" + .source_ref + " (" + .conclusion + ")" +
		  (if .source_url != null then " - " + .source_url else "" end) +
		  (if .run_url != null then " - " + .run_url else "" end) +
		  (if .details_url != null then " - " + .details_url else "" end) +
		  failed_jobs_line(.) +
		  affected_paths_line(.) +
		  annotations_line(.)
		) | join("\n")) + "\n\n" +
		"## Root Cause Hypothesis\n" +
		"- Regression or external dependency/toolchain break in the shared check path.\n\n" +
		"## Proposed Systemic Fix\n" +
		systemic_fix_guidance(.check_name; .signature) + "\n" +
		"Signal tag: `gh-failure-miner:" + $pattern_id + "`\n" +
		workflow_files_scope(.examples // [])
	' --arg pattern_id "$pattern_id" --argjson threshold "$threshold"
	return $?
}

build_issue_body() {
	local cluster_json="$1"
	local pattern_id="$2"
	local threshold="$3"
	local is_infra="${4:-false}"

	if [[ "$is_infra" == "true" ]]; then
		build_infra_issue_body "$cluster_json" "$pattern_id" "$threshold"
		return $?
	fi

	build_systemic_issue_body "$cluster_json" "$pattern_id" "$threshold"
	return $?
}

ensure_repo_labels() {
	local clusters_json="$1"
	printf '%s\n' "$clusters_json" | jq -r '.[].repo' | sort -u | while IFS= read -r repo_entry; do
		# Skip empty or malformed slugs (must be owner/repo format)
		if [[ -z "$repo_entry" ]] || [[ "$repo_entry" != *"/"* ]]; then
			echo "ensure_repo_labels: skipping invalid repo slug: '${repo_entry}'" >&2
			continue
		fi
		gh label create "source:ci-failure-miner" --repo "$repo_entry" \
			--description "Auto-created by gh-failure-miner-helper.sh" --color "C2E0C6" --force || true
		gh label create "infrastructure" --repo "$repo_entry" \
			--description "Infrastructure/billing/runner issue — not a code defect" --color "E4E669" --force || true
	done
	return 0
}

issue_already_exists() {
	local repo_slug="$1"
	local signal_tag="$2"
	local existing_count
	existing_count=$(gh issue list --repo "$repo_slug" --state open --search "\"${signal_tag}\" in:body" --json number --limit 1 2>/dev/null | jq "$JQ_COUNT") || existing_count=0
	[[ "$existing_count" -gt 0 ]]
}

# GH#39595: a closed issue with the same signal tag whose closure is newer than
# every failed event in the cluster adds no new evidence; refiling it only costs
# a worker dispatch. Newer failures (or unknown event time) still file.
closed_issue_covers_signal() {
	local repo_slug="$1"
	local signal_tag="$2"
	local newest_event_at="${3:-}"
	[[ -n "$newest_event_at" ]] || return 1
	local newest_closed
	newest_closed=$(gh issue list --repo "$repo_slug" --state closed --search "\"${signal_tag}\" in:body" --json closedAt --limit 10 2>/dev/null | jq -r '[.[].closedAt // empty] | max // empty') || newest_closed=""
	[[ -n "$newest_closed" ]] || return 1
	# ISO-8601 UTC timestamps compare lexically.
	[[ "$newest_closed" > "$newest_event_at" ]]
	return $?
}

# GH#39595: two runners can both pass issue_already_exists() before the search
# index shows either issue. After creating, keep only the oldest open issue.
close_if_duplicate_signal() {
	local repo_slug="$1"
	local pattern="$2"
	local signal_tag="gh-failure-miner:${pattern}"
	local created_url="$3"
	local my_number="${created_url##*/}"
	[[ "$my_number" =~ ^[0-9]+$ ]] || return 0
	local oldest
	oldest=$(gh issue list --repo "$repo_slug" --state open --search "\"${signal_tag}\" in:body" --json number --limit 20 2>/dev/null | jq -r '[.[].number] | min // empty') || oldest=""
	if [[ "$oldest" =~ ^[0-9]+$ ]] && [[ "$oldest" -lt "$my_number" ]]; then
		gh issue close "$my_number" --repo "$repo_slug" --reason "not planned" \
			--comment "Duplicate of #${oldest} (same ${signal_tag}, filed concurrently by another runner)." >/dev/null 2>&1 || true
		echo "suppressed: duplicate_of_#${oldest} (closed #${my_number})"
	fi
	return 0
}

is_qlty_empty_sarif_signature() {
	local check_name="$1"
	local signature="$2"
	[[ "$check_name" =~ [Qq]lty[[:space:]]+Smell[[:space:]]+Threshold ]] && [[ "$signature" =~ [Ee]mpty[[:space:]-]*SARIF ]]
	return $?
}

is_obsolete_qlty_empty_sarif_cluster() {
	local check_name="$1"
	local signature="$2"
	local helper_path="${SCRIPT_DIR}/qlty-smell-threshold-helper.sh"
	if ! is_qlty_empty_sarif_signature "$check_name" "$signature"; then
		return 1
	fi
	if [[ ! -f "$helper_path" ]]; then
		return 1
	fi
	if grep -qF 'Failed to run qlty smells (empty SARIF output)' "$helper_path"; then
		return 1
	fi
	grep -qF 'skipping absolute smell threshold check' "$helper_path"
	return $?
}

create_or_preview_issue() {
	local cluster_json="$1"
	local pattern_id="$2"
	local systemic_threshold="$3"
	local dry_run="$4"
	local is_infra="${5:-false}"
	shift 5
	local extra_labels=("$@")

	local repo_slug check_name count
	repo_slug=$(printf '%s\n' "$cluster_json" | jq -r '.repo')
	check_name=$(printf '%s\n' "$cluster_json" | jq -r '.check_name // "multiple-checks"')
	count=$(printf '%s\n' "$cluster_json" | jq -r '.count')
	if ! printf '%s\n' "$cluster_json" | jq -e 'any((.examples // [])[]?; ([.source_ref, .source_url, .run_url, .details_url] | map(. // "") | any(. != "")))' >/dev/null; then
		echo "Skipping cluster for ${check_name} - no evidence examples"
		return 1
	fi

	local title
	title=$(build_issue_title "$check_name" "$count" "$is_infra")
	local body
	if ! body=$(build_issue_body "$cluster_json" "$pattern_id" "$systemic_threshold" "$is_infra"); then
		echo "Skipping cluster for ${check_name} - issue body generation failed"
		return 1
	fi
	if [[ -z "${body//[[:space:]]/}" ]]; then
		echo "Skipping cluster for ${check_name} - generated issue body was empty"
		return 1
	fi

	if [[ "$dry_run" == "true" ]]; then
		if [[ "$is_infra" == "true" ]]; then
			echo "DRY RUN: would create infrastructure advisory: ${title} (no auto-dispatch)"
		else
			echo "DRY RUN: would create issue: ${title}"
		fi
		return 0
	fi

	# Append signature footer
	local sig_helper="${SCRIPT_DIR}/gh-signature-helper.sh"
	if [[ -x "$sig_helper" ]]; then
		local sig_footer
		sig_footer=$("$sig_helper" footer --body "$body" 2>/dev/null || echo "")
		if [[ -n "$sig_footer" ]]; then
			body="${body}${sig_footer}"
		fi
	fi

	local create_cmd
	if [[ "$is_infra" == "true" ]]; then
		# Infrastructure issues: use "infrastructure" label instead of "bug".
		# Never add auto-dispatch — infrastructure outages self-resolve; code changes are wrong.
		create_cmd=(gh_create_issue --repo "$repo_slug" --title "$title" --body "$body" --label infrastructure --label "source:ci-failure-miner" --label "status:available" --label "origin:worker")
	else
		create_cmd=(gh_create_issue --repo "$repo_slug" --title "$title" --body "$body" --label bug --label "source:ci-failure-miner" --label "auto-dispatch" --label "status:available" --label "origin:worker" --label "tier:standard")
		local label seen_labels=",bug,source:ci-failure-miner,auto-dispatch,status:available,origin:worker,tier:standard,"
		local -a label_parts=()
		for label in ${extra_labels[@]+"${extra_labels[@]}"}; do
			[[ -n "$label" ]] || continue
			IFS=',' read -r -a label_parts <<<"$label"
			local label_part
			for label_part in "${label_parts[@]}"; do
				label_part=$(printf '%s\n' "$label_part" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
				[[ -n "$label_part" ]] || continue
				[[ "$seen_labels" == *",${label_part},"* ]] && continue
				create_cmd+=(--label "$label_part")
				seen_labels="${seen_labels}${label_part},"
			done
		done
	fi
	local created_url
	created_url=$("${create_cmd[@]}" 2>/dev/null | tail -n 1) || created_url=""
	echo "Created issue: ${title}"
	close_if_duplicate_signal "$repo_slug" "$pattern_id" "$created_url"
	return 0
}

should_skip_code_defect_cluster() {
	local repo_slug="$1"
	local check_name="$2"
	local signature="$3"
	local signal_tag="$4"
	local newest_event_at="${5:-}"
	if is_obsolete_qlty_empty_sarif_cluster "$check_name" "$signature"; then
		echo "Skipping cluster for ${check_name} - empty SARIF failure signature is already handled by qlty-smell-threshold-helper.sh"
		return 0
	fi
	if issue_already_exists "$repo_slug" "$signal_tag"; then
		echo "Skipping cluster for ${check_name} - existing open issue with ${signal_tag}"
		return 0
	fi
	if closed_issue_covers_signal "$repo_slug" "$signal_tag" "$newest_event_at"; then
		echo "Skipping cluster for ${check_name} - suppressed: closed_after_newest_event (${signal_tag})"
		return 0
	fi
	return 1
}

create_systemic_issues() {
	local events_json="$1"
	local systemic_threshold="$2"
	local max_issues="$3"
	local dry_run="$4"
	shift 4
	local extra_labels=("$@")

	local clusters_json
	clusters_json=$(build_repo_clusters_json "$events_json")

	# Ensure source/infrastructure labels exist on repos that will receive issues
	if [[ "$dry_run" != "true" ]]; then
		ensure_repo_labels "$clusters_json"
	fi

	# --- Infrastructure advisory pass ---
	# Consolidate all infra-flagged events into ONE advisory per repo per outage window.
	# Infrastructure issues self-resolve; code changes are wrong. Never add auto-dispatch.
	local infra_repos
	infra_repos=$(printf '%s\n' "$clusters_json" | jq -r '[.[] | select(.is_infra == true) | .repo] | unique | .[]')
	local created=0
	while IFS= read -r infra_repo && [[ "$created" -lt "$max_issues" ]]; do
		[[ -z "$infra_repo" ]] && continue
		local advisory_cluster
		advisory_cluster=$(build_infra_advisory_cluster "$events_json" "$infra_repo" "$systemic_threshold")
		if [[ -z "$advisory_cluster" ]] || [[ "$advisory_cluster" == "null" ]]; then
			continue
		fi
		local pattern_id
		pattern_id=$(compute_pattern_id "${infra_repo}|infra:outage")
		local signal_tag="gh-failure-miner:${pattern_id}"
		if issue_already_exists "$infra_repo" "$signal_tag"; then
			echo "Skipping infra advisory for ${infra_repo} - existing open issue with ${signal_tag}"
			continue
		fi
		if create_or_preview_issue "$advisory_cluster" "$pattern_id" "$systemic_threshold" "$dry_run" "true"; then
			created=$((created + 1))
		fi
	done <<<"$infra_repos"

	# --- Code-defect cluster pass ---
	# Only process non-infra clusters. Exclude known sentinel / expected-behaviour signatures:
	# - "infra:*": infrastructure candidates are handled only by the corroborated advisory pass.
	# - "job_not_started": job cancelled before any step ran (cancel-in-progress: true race).
	# - "signature_not_fetched": log fetch budget exhausted — internal sentinel, not a real
	#   error signature. Treating it as systemic creates false-positive issues (GH#18978).
	local candidate_file
	candidate_file=$(mktemp)
	# GH#39472: a daily schedule yields one event per 24h window, so a scheduled
	# workflow whose newest run failed is systemic at threshold 1.
	printf '%s\n' "$clusters_json" | jq --argjson min_count "$systemic_threshold" '[.[] | select(
		(.count >= $min_count or (.scheduled // false) == true)
		and (.is_infra // false) == false
		and (.pr_specific // false) == false
		and ((.signature // "") as $signature | ["billing_outage","job_not_started","signature_not_fetched"] | index($signature) | not)
	)]' >"$candidate_file"

	local candidate_count
	candidate_count=$(jq "$JQ_COUNT" "$candidate_file")
	if [[ "$candidate_count" -eq 0 ]]; then
		if [[ "$created" -eq 0 ]]; then
			echo "No systemic clusters met threshold (${systemic_threshold})."
		fi
		rm -f "$candidate_file"
		return 0
	fi

	local idx=0
	while [[ "$idx" -lt "$candidate_count" ]] && [[ "$created" -lt "$max_issues" ]]; do
		local cluster_json
		cluster_json=$(jq ".[${idx}]" "$candidate_file")

		local repo_slug check_name signature
		repo_slug=$(printf '%s\n' "$cluster_json" | jq -r '.repo')
		check_name=$(printf '%s\n' "$cluster_json" | jq -r '.check_name')
		signature=$(printf '%s\n' "$cluster_json" | jq -r '.signature')
		local newest_event_at
		newest_event_at=$(printf '%s\n' "$cluster_json" | jq -r '.newest_event_at // empty')

		local pattern_id
		pattern_id=$(compute_pattern_id "${repo_slug}|${check_name}|${signature}")
		local signal_tag="gh-failure-miner:${pattern_id}"

		if should_skip_code_defect_cluster "$repo_slug" "$check_name" "$signature" "$signal_tag" "$newest_event_at"; then
			idx=$((idx + 1))
			continue
		fi

		if create_or_preview_issue "$cluster_json" "$pattern_id" "$systemic_threshold" "$dry_run" "false" ${extra_labels[@]+"${extra_labels[@]}"}; then
			created=$((created + 1))
		fi
		idx=$((idx + 1))
	done

	echo "Processed ${created} systemic cluster(s) (max=${max_issues}, threshold=${systemic_threshold})."
	rm -f "$candidate_file"
	return 0
}

render_prefetch_summary() {
	local events_json="$1"
	local systemic_threshold="$2"
	classify_pr_specific_failures_json "$events_json" | jq -r '
		def key: (.check_name + "|" + .signature);
		(map(select(.pr_specific | not)) | sort_by(key)
		 | group_by(key)
		 | map({check_name: .[0].check_name, signature: .[0].signature, count: length, repos: (map(.repo) | unique)})
		 | sort_by(-.count)) as $clusters
		| ($clusters | map(select(.count >= $min_count))) as $systemic
		| [
			"## GH Failed Notifications",
			"- failed events: " + ((length) | tostring),
			"- systemic clusters (>= " + ($min_count|tostring) + "): " + (($systemic|length)|tostring),
			(if ($systemic|length) == 0 then
			  "- top cluster: none"
			 else
			  "- top cluster: " + $systemic[0].check_name + " :: " + $systemic[0].signature + " (" + ($systemic[0].count|tostring) + " events, repos=" + (($systemic[0].repos|length)|tostring) + ")"
			 end)
		  ] | .[]
	' --argjson min_count "$systemic_threshold"
	return 0
}

build_routine_prompt() {
	local since_hours="$1"
	local systemic_threshold="$2"
	local max_issues="$3"
	local labels_csv="$4"

	local labels_flags=""
	if [[ -n "$labels_csv" ]]; then
		local label
		IFS=',' read -r -a label_array <<<"$labels_csv"
		for label in "${label_array[@]}"; do
			if [[ -n "$label" ]]; then
				labels_flags+=" --label ${label}"
			fi
		done
	fi

	printf 'Run ~/.aidevops/agents/scripts/gh-failure-miner-helper.sh create-issues --since-hours %s --pulse-repos --systemic-threshold %s --max-issues %s%s and then run ~/.aidevops/agents/scripts/gh-failure-miner-helper.sh report --since-hours %s --pulse-repos.' \
		"$since_hours" "$systemic_threshold" "$max_issues" "$labels_flags" "$since_hours"
	return 0
}

parse_launchd_options() {
	ROUTINE_NAME="$DEFAULT_ROUTINE_NAME"
	ROUTINE_SCHEDULE="$DEFAULT_ROUTINE_SCHEDULE"
	# Resolve to canonical (main) worktree, not a linked worktree.
	# Worktree paths like ~/Git/repo.branch-name get cleaned up, so the plist
	# must point at the main worktree (~/Git/repo) to survive worktree removal.
	local raw_dir
	raw_dir=$(cd "${SCRIPT_DIR}/../.." && pwd)
	ROUTINE_DIR=$(git -C "$raw_dir" worktree list --porcelain 2>/dev/null |
		awk '/^worktree / {print substr($0, 10); exit}') || ROUTINE_DIR=""
	if [[ -z "$ROUTINE_DIR" || ! -d "$ROUTINE_DIR" ]]; then
		ROUTINE_DIR="$raw_dir"
	fi
	ROUTINE_TITLE="$DEFAULT_ROUTINE_TITLE"
	LAUNCHD_SINCE_HOURS="$DEFAULT_SINCE_HOURS"
	LAUNCHD_SYSTEMIC_THRESHOLD="$DEFAULT_SYSTEMIC_THRESHOLD"
	LAUNCHD_MAX_ISSUES="3"
	LAUNCHD_LABELS_CSV="auto-dispatch"
	LAUNCHD_DRY_RUN="false"

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--name)
			require_option_value "$1" "$#" || return 1
			ROUTINE_NAME="$2"
			shift 2
			;;
		--schedule)
			require_option_value "$1" "$#" || return 1
			ROUTINE_SCHEDULE="$2"
			shift 2
			;;
		--dir)
			require_option_value "$1" "$#" || return 1
			ROUTINE_DIR="$2"
			shift 2
			;;
		--title)
			require_option_value "$1" "$#" || return 1
			ROUTINE_TITLE="$2"
			shift 2
			;;
		--since-hours)
			require_option_value "$1" "$#" || return 1
			LAUNCHD_SINCE_HOURS="$2"
			shift 2
			;;
		--systemic-threshold)
			require_option_value "$1" "$#" || return 1
			LAUNCHD_SYSTEMIC_THRESHOLD="$2"
			shift 2
			;;
		--max-issues)
			require_option_value "$1" "$#" || return 1
			LAUNCHD_MAX_ISSUES="$2"
			shift 2
			;;
		--labels)
			require_option_value "$1" "$#" || return 1
			LAUNCHD_LABELS_CSV="$2"
			shift 2
			;;
		--dry-run)
			LAUNCHD_DRY_RUN="true"
			shift
			;;
		--help | -h)
			print_usage
			return 2
			;;
		*)
			die "Unknown option for install-launchd-routine: $1"
			return 1
			;;
		esac
	done

	require_positive_integer "--since-hours" "$LAUNCHD_SINCE_HOURS" || return 1
	require_positive_integer "--systemic-threshold" "$LAUNCHD_SYSTEMIC_THRESHOLD" || return 1
	require_positive_integer "--max-issues" "$LAUNCHD_MAX_ISSUES" || return 1
	return 0
}

cmd_install_launchd_routine() {
	parse_launchd_options "$@" || {
		local rc=$?
		if [[ "$rc" -eq 2 ]]; then return 0; fi
		return 1
	}

	local routine_helper="${SCRIPT_DIR}/routine-helper.sh"
	if [[ ! -x "$routine_helper" ]]; then
		die "routine-helper.sh is missing or not executable at ${routine_helper}"
		return 1
	fi

	local prompt
	prompt=$(build_routine_prompt "$LAUNCHD_SINCE_HOURS" "$LAUNCHD_SYSTEMIC_THRESHOLD" "$LAUNCHD_MAX_ISSUES" "$LAUNCHD_LABELS_CSV")

	local action="install-launchd"
	if [[ "$LAUNCHD_DRY_RUN" == "true" ]]; then
		action="plan"
	fi

	bash "$routine_helper" "$action" \
		--name "$ROUTINE_NAME" \
		--schedule "$ROUTINE_SCHEDULE" \
		--dir "$ROUTINE_DIR" \
		--title "$ROUTINE_TITLE" \
		--prompt "$prompt"
	return $?
}

parse_common_options() {
	SINCE_HOURS="$DEFAULT_SINCE_HOURS"
	LIMIT="$DEFAULT_LIMIT"
	REPO_ALLOWLIST=""
	USE_PULSE_REPOS="false"
	REPOS_JSON_PATH="$DEFAULT_REPOS_JSON"
	INCLUDE_PUSH_EVENTS="true"
	INCLUDE_LOG_SIGNATURES="true"
	MAX_RUN_LOGS="$DEFAULT_MAX_RUN_LOGS"
	SYSTEMIC_THRESHOLD="$DEFAULT_SYSTEMIC_THRESHOLD"
	MAX_ISSUES="$DEFAULT_MAX_ISSUES"
	DRY_RUN="false"
	EXTRA_LABELS=()

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--since-hours)
			require_option_value "$1" "$#" || return 1
			SINCE_HOURS="$2"
			shift 2
			;;
		--limit)
			require_option_value "$1" "$#" || return 1
			LIMIT="$2"
			shift 2
			;;
		--repos)
			require_option_value "$1" "$#" || return 1
			REPO_ALLOWLIST="$2"
			shift 2
			;;
		--pulse-repos)
			USE_PULSE_REPOS="true"
			shift
			;;
		--repos-json)
			require_option_value "$1" "$#" || return 1
			REPOS_JSON_PATH="$2"
			shift 2
			;;
		--pr-only)
			INCLUDE_PUSH_EVENTS="false"
			shift
			;;
		--no-log-signatures)
			INCLUDE_LOG_SIGNATURES="false"
			shift
			;;
		--max-run-logs)
			require_option_value "$1" "$#" || return 1
			MAX_RUN_LOGS="$2"
			shift 2
			;;
		--systemic-threshold)
			require_option_value "$1" "$#" || return 1
			SYSTEMIC_THRESHOLD="$2"
			shift 2
			;;
		--max-issues)
			require_option_value "$1" "$#" || return 1
			MAX_ISSUES="$2"
			shift 2
			;;
		--label)
			require_option_value "$1" "$#" || return 1
			EXTRA_LABELS+=("$2")
			shift 2
			;;
		--dry-run)
			DRY_RUN="true"
			shift
			;;
		--help | -h)
			print_usage
			return 2
			;;
		*)
			die "Unknown option: $1"
			return 1
			;;
		esac
	done

	finalize_common_options
	return $?
}

# Validate parsed options, resolve the repository allowlist and select the
# GitHub auth consumer.
finalize_common_options() {
	require_positive_integer "--since-hours" "$SINCE_HOURS" || return 1
	require_positive_integer "--limit" "$LIMIT" || return 1
	require_positive_integer "--max-run-logs" "$MAX_RUN_LOGS" || return 1
	require_positive_integer "--systemic-threshold" "$SYSTEMIC_THRESHOLD" || return 1
	require_positive_integer "--max-issues" "$MAX_ISSUES" || return 1

	if [[ "$LIMIT" -gt 100 ]]; then
		LIMIT=100
	fi

	REPO_ALLOWLIST=$(resolve_repo_allowlist "$REPO_ALLOWLIST" "$USE_PULSE_REPOS" "$REPOS_JSON_PATH")

	# GH#41145: --pulse-repos is the scheduled, Pulse-adjacent mode. Its reads
	# use the repository App resolver like Pulse; writes keep existing auth, and
	# interactive runs without --pulse-repos are unchanged.
	if [[ "$USE_PULSE_REPOS" == "true" && -z "${AIDEVOPS_GITHUB_AUTH_CONSUMER:-}" ]]; then
		export AIDEVOPS_GITHUB_AUTH_CONSUMER=pulse
	fi

	return 0
}

cmd_collect() {
	parse_common_options "$@" || {
		local rc=$?
		if [[ "$rc" -eq 2 ]]; then
			return 0
		fi
		return 1
	}
	require_tools || return 1

	extract_failed_events_json "$SINCE_HOURS" "$LIMIT" "$REPO_ALLOWLIST" "$INCLUDE_LOG_SIGNATURES" "$MAX_RUN_LOGS" "$INCLUDE_PUSH_EVENTS"
	return $?
}

cmd_report() {
	parse_common_options "$@" || {
		local rc=$?
		if [[ "$rc" -eq 2 ]]; then
			return 0
		fi
		return 1
	}
	require_tools || return 1

	local events_json
	events_json=$(extract_failed_events_json "$SINCE_HOURS" "$LIMIT" "$REPO_ALLOWLIST" "$INCLUDE_LOG_SIGNATURES" "$MAX_RUN_LOGS" "$INCLUDE_PUSH_EVENTS")
	render_report_markdown "$events_json" "$SYSTEMIC_THRESHOLD"
	return 0
}

cmd_issue_body() {
	parse_common_options "$@" || {
		local rc=$?
		if [[ "$rc" -eq 2 ]]; then
			return 0
		fi
		return 1
	}
	require_tools || return 1

	local events_json
	events_json=$(extract_failed_events_json "$SINCE_HOURS" "$LIMIT" "$REPO_ALLOWLIST" "$INCLUDE_LOG_SIGNATURES" "$MAX_RUN_LOGS" "$INCLUDE_PUSH_EVENTS")
	render_issue_body_markdown "$events_json" "$SYSTEMIC_THRESHOLD"
	return 0
}

cmd_create_issues() {
	parse_common_options "$@" || {
		local rc=$?
		if [[ "$rc" -eq 2 ]]; then
			return 0
		fi
		return 1
	}
	require_tools || return 1

	local events_json
	events_json=$(extract_failed_events_json "$SINCE_HOURS" "$LIMIT" "$REPO_ALLOWLIST" "$INCLUDE_LOG_SIGNATURES" "$MAX_RUN_LOGS" "$INCLUDE_PUSH_EVENTS")
	if [[ -n "${EXTRA_LABELS+x}" ]] && [[ "${#EXTRA_LABELS[@]}" -gt 0 ]]; then
		create_systemic_issues "$events_json" "$SYSTEMIC_THRESHOLD" "$MAX_ISSUES" "$DRY_RUN" "${EXTRA_LABELS[@]}"
		return 0
	fi
	create_systemic_issues "$events_json" "$SYSTEMIC_THRESHOLD" "$MAX_ISSUES" "$DRY_RUN"
	return 0
}

cmd_prefetch() {
	parse_common_options "$@" || {
		local rc=$?
		if [[ "$rc" -eq 2 ]]; then
			return 0
		fi
		return 1
	}
	require_tools || return 1

	local events_json
	events_json=$(extract_failed_events_json "$SINCE_HOURS" "$LIMIT" "$REPO_ALLOWLIST" "$INCLUDE_LOG_SIGNATURES" "$MAX_RUN_LOGS" "$INCLUDE_PUSH_EVENTS")
	render_prefetch_summary "$events_json" "$SYSTEMIC_THRESHOLD"
	return 0
}

main() {
	local command="${1:-help}"
	shift || true

	case "$command" in
	collect)
		cmd_collect "$@"
		return $?
		;;
	report)
		cmd_report "$@"
		return $?
		;;
	issue-body)
		cmd_issue_body "$@"
		return $?
		;;
	create-issues)
		cmd_create_issues "$@"
		return $?
		;;
	prefetch)
		cmd_prefetch "$@"
		return $?
		;;
	install-launchd-routine)
		cmd_install_launchd_routine "$@"
		return $?
		;;
	help | --help | -h)
		print_usage
		return 0
		;;
	*)
		die "Unknown command: $command"
		print_usage
		return 1
		;;
	esac
}

main "$@"
