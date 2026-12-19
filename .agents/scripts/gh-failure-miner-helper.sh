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
if ! declare -F pulse_rest_core_priority_snapshot >/dev/null 2>&1 && [[ -f "${SCRIPT_DIR}/pulse-rate-limit-circuit-breaker.sh" ]]; then
	# shellcheck source=./pulse-rate-limit-circuit-breaker.sh
	source "${SCRIPT_DIR}/pulse-rate-limit-circuit-breaker.sh" || true
fi
if ! declare -F gh_budget_worker_reserve_allows >/dev/null 2>&1 && [[ -f "${SCRIPT_DIR}/shared-gh-budget-policy.sh" ]]; then
	# shellcheck source=./shared-gh-budget-policy.sh
	source "${SCRIPT_DIR}/shared-gh-budget-policy.sh" || true
fi
# GH#42273: keep CI failure mining strictly paced behind live merge/worker bursts.
export AIDEVOPS_GH_ADMISSION_CLASS="${AIDEVOPS_GH_ADMISSION_CLASS:-background}"
if ! declare -F _file_mtime_epoch >/dev/null 2>&1 && [[ -f "${SCRIPT_DIR}/portable-stat.sh" ]]; then
	# shellcheck source=./portable-stat.sh
	source "${SCRIPT_DIR}/portable-stat.sh" || true
fi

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
# Literals shared by the issue module (string-literal ratchet, t2834).
readonly GFM_MULTI_CHECKS='multiple-checks'
readonly GFM_SOURCE_LABEL='source:ci-failure-miner'

# jq definitions shared by render_issue_body_markdown and build_systemic_issue_body
# so both issue-body renderers show the same Evidence lines and CodeFactor guidance
# (GH#40495). Prepend to a jq program: jq -r "${JQ_ISSUE_BODY_SHARED_DEFS}"'...'.
# shellcheck disable=SC2016 # literal jq program: $example is a jq variable
readonly JQ_ISSUE_BODY_SHARED_DEFS='
		def blank_line: "\n\n";
		def summary_heading: "## Summary\n";
		def evidence_heading: "## Evidence\n";
		def worker_guidance_heading: "\n## Worker Guidance\n";
		def events_observed_line($count): "- Events observed: " + ($count|tostring) + "\n";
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

# shellcheck source=./gh-failure-miner-signature.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/gh-failure-miner-signature.sh"
# shellcheck source=./gh-failure-miner-events.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/gh-failure-miner-events.sh"
# shellcheck source=./gh-failure-miner-issues.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/gh-failure-miner-issues.sh"

# GH#42392: single-source regex helpers for scan-job classification and
# reusable-workflow caller prefix stripping (`<caller> / <job>`).
_gfm_caller_prefix_re() {
	printf '%s' '^.* / '
	return 0
}

_gfm_scan_job_re() {
	printf '%s' '^scan(-daily)?$'
	return 0
}

_gfm_gate_job_name() {
	printf '%s' 'gate'
	return 0
}

# GH#41490 / GH#42392: true when every failed job is a scan job (scan,
# scan-daily) or the aggregating gate, with at least one scan job. Strips any
# reusable-workflow caller prefix (`<caller> / `) before matching.
# Input: JSON array of job names.
failed_jobs_scan_only() {
	local failed_jobs_json="$1"
	local prefix_re="" scan_re="" gate_name=""
	prefix_re=$(_gfm_caller_prefix_re)
	scan_re=$(_gfm_scan_job_re)
	gate_name=$(_gfm_gate_job_name)
	printf '%s\n' "$failed_jobs_json" | jq -e \
		--arg prefix_re "$prefix_re" --arg scan_re "$scan_re" --arg gate_name "$gate_name" '
		arrays | length > 0
		and all(.[]; sub($prefix_re; "") | (test($scan_re) or . == $gate_name))
		and any(.[]; sub($prefix_re; "") | test($scan_re))' >/dev/null 2>&1
	return $?
}

# GH#42392: true when the failed job names include `gate` (bare or prefixed by
# a reusable-workflow caller job such as `ci / gate`).
failed_jobs_includes_gate() {
	local failed_jobs_json="$1"
	local prefix_re="" gate_name=""
	prefix_re=$(_gfm_caller_prefix_re)
	gate_name=$(_gfm_gate_job_name)
	printf '%s\n' "$failed_jobs_json" | jq -e \
		--arg prefix_re "$prefix_re" --arg gate_name "$gate_name" '
		arrays | any(.[]; sub($prefix_re; "") == $gate_name)' >/dev/null 2>&1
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

# GH#41490 / GH#42392: extract `needs:` job ids from a top-level `gate:` job in
# a workflow YAML document. Prints one job id per line.
_gfm_extract_gate_needs() {
	local content="$1"
	awk '
		/^  gate:[[:space:]]*(#.*)?$/ { in_gate = 1; in_needs = 0; next }
		in_gate && /^  [A-Za-z0-9_-]+:/ { in_gate = 0; in_needs = 0 }
		in_gate && /^    needs:/ {
			in_needs = 1
			line = $0; sub(/^    needs:[[:space:]]*/, "", line); sub(/[[:space:]]*#.*$/, "", line); gsub(/[][,"\047]/, " ", line)
			n = split(line, parts, /[[:space:]]+/)
			for (i = 1; i <= n; i++) if (parts[i] != "") print parts[i]
			next
		}
		in_gate && in_needs && /^      -[[:space:]]/ { line = $0; sub(/^      -[[:space:]]*/, "", line); sub(/[[:space:]]*#.*$/, "", line); gsub(/["\047[:space:]]/, "", line); if (line != "") print line; next }
		in_gate && in_needs && /^    [A-Za-z]/ { in_needs = 0 }
	' <<<"$content"
	return 0
}

# GH#42392: extract reusable-workflow `uses:` target for a caller job.
# Prefers the job whose key or `name:` matches $caller_label; falls back to the
# sole `uses:` job when unambiguous. Prints the raw `uses:` value or nothing.
_gfm_extract_reusable_uses() {
	local content="$1" caller_label="${2:-}"
	awk -v target="$caller_label" '
		/^  [A-Za-z0-9_-]+:[[:space:]]*(#.*)?$/ {
			job = $0; sub(/^  /, "", job); sub(/:[[:space:]]*(#.*)?$/, "", job)
			name = ""
			next
		}
		job != "" && /^    name:[[:space:]]*/ {
			name = $0; sub(/^    name:[[:space:]]*/, "", name); sub(/[[:space:]]*#.*$/, "", name)
			gsub(/^["\047]|["\047]$/, "", name); gsub(/^[[:space:]]+|[[:space:]]+$/, "", name)
			next
		}
		job != "" && /^    uses:[[:space:]]*/ {
			val = $0; sub(/^    uses:[[:space:]]*/, "", val); sub(/[[:space:]]*#.*$/, "", val)
			gsub(/^["\047]|["\047]$/, "", val); gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)
			if (val != "") {
				count++
				all_uses[count] = val
				if (target != "" && (job == target || name == target)) {
					matched = val
				}
			}
			next
		}
		END {
			if (matched != "") print matched
			else if (count == 1) print all_uses[1]
		}
	' <<<"$content"
	return 0
}

# GH#42392: resolve a validated reusable workflow `uses:` reference to
# `repo<TAB>path<TAB>ref`. Supports local `./.github/workflows/...` and remote
# `owner/repo/.github/workflows/...@ref`. Fails closed (returns 1) on invalid
# syntax, traversal, or unexpected characters.
_gfm_parse_reusable_uses_target() {
	local current_repo="$1" current_ref="$2" uses_val="$3"
	local target_repo="" target_path="" target_ref=""
	if [[ "$uses_val" == ./* ]]; then
		target_repo="$current_repo"
		target_path="${uses_val#./}"
		target_ref="$current_ref"
	elif [[ "$uses_val" == *@* ]]; then
		local spec="${uses_val%@*}"
		target_ref="${uses_val##*@}"
		local owner="${spec%%/*}"
		local rest="${spec#*/}"
		[[ "$rest" != "$spec" ]] || return 1
		local repo_name="${rest%%/*}"
		target_path="${rest#*/}"
		[[ "$target_path" != "$rest" ]] || return 1
		target_repo="${owner}/${repo_name}"
	else
		return 1
	fi
	[[ "$target_repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
	[[ "$target_path" =~ ^\.github/workflows/[A-Za-z0-9._/-]+\.ya?ml$ ]] || return 1
	[[ "$target_path" != *".."* ]] || return 1
	[[ "$target_ref" =~ ^[A-Za-z0-9._/-]+$ ]] || return 1
	printf '%s\t%s\t%s\n' "$target_repo" "$target_path" "$target_ref"
	return 0
}

# GH#41490 / GH#42392: when `gate` failed, true only when the workflow (or its
# called reusable workflow) declares `gate` with `needs:` that include at least
# one scan job and every non-scan `needs:` dependency is proven `success` or
# `skipped` in the run's full job list. Without full job conclusions, every
# `needs:` entry must be a scan job. Lookup or parse failures return 1 (file as
# before).
# Args: repo slug, workflow path, head sha, [run jobs JSON ([{name,conclusion}...])]
gate_job_only_aggregates_scans() {
	local repo_slug="$1" workflow_path="$2" head_sha="$3" run_jobs_json="${4:-}"
	local needs="" content="" cur_repo="$repo_slug" cur_path="$workflow_path" cur_ref="$head_sha"
	local gate_full_name="" gate_prefix="" remaining_prefix="" caller_label=""
	local uses_val="" parsed="" depth=0 prefix_re="" scan_re="" gate_name=""
	[[ -n "$workflow_path" && "$head_sha" =~ ^[0-9a-f]{7,40}$ ]] || return 1
	prefix_re=$(_gfm_caller_prefix_re)
	scan_re=$(_gfm_scan_job_re)
	gate_name=$(_gfm_gate_job_name)

	if [[ -n "$run_jobs_json" ]]; then
		gate_full_name=$(printf '%s\n' "$run_jobs_json" | jq -r \
			--arg prefix_re "$prefix_re" --arg gate_name "$gate_name" '
			[arrays[]? | select(((.conclusion // "") | test("^(failure|timed_out)$")) and ((.name // "") | sub($prefix_re; "") == $gate_name)) | .name] | .[0] // empty' 2>/dev/null) || gate_full_name=""
		if [[ "$gate_full_name" == *" / "* ]]; then
			gate_prefix="${gate_full_name% / *} / "
			remaining_prefix="${gate_full_name% / *}"
		fi
	fi

	while [[ "$depth" -le 2 ]]; do
		# NOSONAR - $cur_repo/$cur_path/$cur_ref are validated slugs/workflow paths/refs
		content=$(gh api -H "Accept: application/vnd.github.raw+json" \
			"repos/${cur_repo}/contents/${cur_path}?ref=${cur_ref}" 2>/dev/null) || return 1
		needs=$(_gfm_extract_gate_needs "$content")
		[[ -n "$needs" ]] && break
		[[ "$depth" -lt 2 ]] || return 1
		caller_label=""
		if [[ -n "$remaining_prefix" ]]; then
			caller_label="${remaining_prefix%% / *}"
			if [[ "$remaining_prefix" == *" / "* ]]; then
				remaining_prefix="${remaining_prefix#* / }"
			else
				remaining_prefix=""
			fi
		fi
		uses_val=$(_gfm_extract_reusable_uses "$content" "$caller_label")
		[[ -n "$uses_val" ]] || return 1
		parsed=$(_gfm_parse_reusable_uses_target "$cur_repo" "$cur_ref" "$uses_val") || return 1
		IFS=$'\t' read -r cur_repo cur_path cur_ref <<<"$parsed"
		depth=$((depth + 1))
	done

	[[ -n "$needs" ]] || return 1
	grep -Eq '^(scan|scan-daily)$' <<<"$needs" || return 1
	# Fast path (GH#41490): gate lists only scan jobs in `needs:`.
	if ! grep -Evq '^(scan|scan-daily)$' <<<"$needs"; then
		return 0
	fi
	# GH#42392: shared reusable-workflow gates may list non-scan needs (e.g.
	# `checks` alongside `scan-daily`). Allow skip only when the run's full job
	# summary proves every non-scan need concluded `success` or `skipped` (never
	# cancelled/failed/timed_out/missing) and a needed scan job actually failed.
	[[ -n "$run_jobs_json" ]] || return 1
	local needs_json=""
	needs_json=$(printf '%s\n' "$needs" | jq -Rsc 'split("\n") | map(select(length > 0)) | unique') || return 1
	printf '%s\n' "$run_jobs_json" | jq -e --argjson needs "$needs_json" --arg prefix "$gate_prefix" --arg scan_re "$scan_re" '
		def matches($dep):
			if ($prefix | length) > 0 then .name == ($prefix + $dep)
			else .name == $dep end;
		arrays as $jobs
		| ($needs | map(select(test($scan_re)))) as $scan_needs
		| ($needs | map(select(test($scan_re) | not))) as $other_needs
		| ($scan_needs | length) > 0
		and any($scan_needs[]; . as $s | any($jobs[]; matches($s) and ((.conclusion // "") | test("^(failure|timed_out)$"))))
		and all($other_needs[]; . as $d |
			([$jobs[] | select(matches($d))] as $found |
			 ($found | length) > 0 and all($found[]; ((.conclusion // "") | test("^(success|skipped)$")))))' >/dev/null 2>&1
	return $?
}

# GH#43339: true when the workflow YAML at head_sha carries an explicit opt-out
# comment marking it as a self-alerting monitoring workflow (it opens/updates its
# own alert issue and exits non-zero by design). Lookup failures return 1 (mine as
# before). Args: repo slug, workflow path, head sha
workflow_has_failure_miner_ignore() {
	local repo_slug="$1" workflow_path="$2" head_sha="$3"
	local content=""
	[[ -n "$workflow_path" && "$head_sha" =~ ^[0-9a-f]{7,40}$ ]] || return 1
	[[ "$workflow_path" =~ ^\.github/workflows/[A-Za-z0-9._/-]+\.ya?ml$ && "$workflow_path" != *".."* ]] || return 1
	# NOSONAR - $repo_slug/$workflow_path/$head_sha are validated
	content=$(gh api -H "Accept: application/vnd.github.raw+json" \
		"repos/${repo_slug}/contents/${workflow_path}?ref=${head_sha}" 2>/dev/null) || return 1
	grep -Eq '^[[:space:]]*#[[:space:]]*aidevops:(failure-miner-ignore|self-alerting-workflow)([[:space:]]|$)' <<<"$content"
	return $?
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

check_worker_reserve() {
	local command_name="$1"
	[[ "${AIDEVOPS_IGNORE_WORKER_RESERVE:-0}" == "1" ]] && return 0
	if declare -F gh_budget_worker_reserve_allows >/dev/null 2>&1 && ! gh_budget_worker_reserve_allows; then
		printf '[gh-failure-miner] Deferring %s: REST-core worker reserve active\n' "$command_name" >&2
		return 1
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
	check_worker_reserve "collect" || return 0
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
	check_worker_reserve "report" || return 0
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
	check_worker_reserve "issue-body" || return 0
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
	check_worker_reserve "create-issues" || return 0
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

_gfm_sha256_prefix() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum | awk '{print substr($1, 1, 24)}'
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 | awk '{print substr($1, 1, 24)}'
	else
		cksum | awk '{printf "%s-%s\n", $1, $2}'
	fi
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
	check_worker_reserve "prefetch" || return 0

	local ttl="${GH_FAILURE_MINER_PREFETCH_TTL_SECONDS:-900}"
	[[ "$ttl" =~ ^[0-9]+$ ]] || ttl=900
	local cache_dir="${AIDEVOPS_CACHE_DIR:-${HOME}/.aidevops/cache}/gh-failure-miner"
	local cache_key="" cache_file="" now=0 mtime=0 tmp_file="" config_dir="" hosts_file="" hosts_digest=""
	if [[ "$ttl" -gt 0 && "$(type -t gh 2>/dev/null || true)" != "function" ]] && declare -F _file_mtime_epoch >/dev/null 2>&1; then
		config_dir="${GH_CONFIG_DIR:-${XDG_CONFIG_HOME:-${HOME}/.config}/gh}"
		hosts_file="${config_dir}/hosts.yml"
		if [[ ! -L "$hosts_file" ]]; then
			if [[ -f "$hosts_file" && -r "$hosts_file" ]]; then
				hosts_digest=$(_gfm_sha256_prefix <"$hosts_file" 2>/dev/null || true)
			fi
			cache_key=$(printf 'v1|since=%s|limit=%s|allowlist=%s|logs=%s|max_logs=%s|push=%s|threshold=%s|consumer=%s|tok=%s|gtok=%s|host=%s|cfg=%s|hosts=%s\n' \
				"$SINCE_HOURS" "$LIMIT" "$REPO_ALLOWLIST" "$INCLUDE_LOG_SIGNATURES" \
				"$MAX_RUN_LOGS" "$INCLUDE_PUSH_EVENTS" "$SYSTEMIC_THRESHOLD" \
				"${AIDEVOPS_GITHUB_AUTH_CONSUMER:-}" "${GH_TOKEN:-}" "${GITHUB_TOKEN:-}" \
				"${GH_HOST:-}" "$config_dir" "$hosts_digest" | _gfm_sha256_prefix) || cache_key=""
		fi
		if [[ -n "$cache_key" ]]; then
			cache_file="${cache_dir}/prefetch-${cache_key}.txt"
			if [[ -f "$cache_file" && ! -L "$cache_file" && -s "$cache_file" ]]; then
				now=$(date -u '+%s')
				mtime=$(_file_mtime_epoch "$cache_file" 2>/dev/null || printf '0')
				[[ "$mtime" =~ ^[0-9]+$ ]] || mtime=0
				if [[ "$mtime" -gt 0 && $((now - mtime)) -ge 0 && $((now - mtime)) -lt "$ttl" ]]; then
					cat "$cache_file"
					return 0
				fi
			fi
		fi
	fi

	require_tools || return 1

	local events_json summary=""
	events_json=$(extract_failed_events_json "$SINCE_HOURS" "$LIMIT" "$REPO_ALLOWLIST" "$INCLUDE_LOG_SIGNATURES" "$MAX_RUN_LOGS" "$INCLUDE_PUSH_EVENTS")
	summary=$(render_prefetch_summary "$events_json" "$SYSTEMIC_THRESHOLD")
	if [[ -n "$summary" && -n "$cache_file" && "$ttl" -gt 0 ]]; then
		if mkdir -p "$cache_dir" 2>/dev/null; then
			chmod 700 "$cache_dir" 2>/dev/null || true
			tmp_file=$(mktemp "${cache_dir}/.prefetch.XXXXXX" 2>/dev/null || true)
			if [[ -n "$tmp_file" ]]; then
				chmod 600 "$tmp_file" 2>/dev/null || true
				if printf '%s\n' "$summary" >"$tmp_file" 2>/dev/null; then
					mv -f "$tmp_file" "$cache_file" 2>/dev/null || rm -f "$tmp_file" 2>/dev/null || true
				else
					rm -f "$tmp_file" 2>/dev/null || true
				fi
			fi
		fi
	fi
	if [[ -n "$summary" ]]; then
		printf '%s\n' "$summary"
	fi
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
