#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# gh-failure-miner-issues.sh -- report/issue-body rendering and systemic issue creation
# =============================================================================
# Sourced by gh-failure-miner-helper.sh; functions moved verbatim.
#
# Usage: source "${SCRIPT_DIR}/gh-failure-miner-issues.sh"
#
# Part of aidevops framework: https://aidevops.sh

# Include guard
[[ -n "${_GH_FAILURE_MINER_ISSUES_LIB_LOADED:-}" ]] && return 0
_GH_FAILURE_MINER_ISSUES_LIB_LOADED=1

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
		"Signal tag: `gh-failure-miner:" + $pattern_id + "`\n"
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
