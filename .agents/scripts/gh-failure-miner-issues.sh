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

# GitHub search query matching a signal tag inside issue bodies.
signal_tag_search_query() {
	local signal_tag="$1"
	printf '"%s" in:body' "$signal_tag"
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
				worker_guidance_heading +
				"1. Edit `.agents/scripts/qlty-smell-threshold-helper.sh` and `.github/workflows/code-quality.yml`; do not change application files to satisfy an empty-SARIF signature.\n" +
				"2. Add or update `.agents/scripts/tests/test-qlty-smell-threshold-helper.sh` to cover empty, valid-pass, and valid-fail SARIF paths.\n" +
				"3. Run `shellcheck .agents/scripts/qlty-smell-threshold-helper.sh .agents/scripts/tests/test-qlty-smell-threshold-helper.sh` plus the focused qlty threshold helper test before opening a PR.\n"
			elif pulse_unbound_var_signature($check_name; $signature) then
				"- Pulse Unbound-Var Lint is a PR-specific shell safety gate; repeated failures usually mean multiple PR branches introduced `local foo bar` declarations, not that the workflow itself is broken.\n" +
				"- Read the `<!-- pulse-unbound-var-check -->` PR comment or failed log report and fix the listed `pulse-*.sh` files by initialising every local variable at declaration time.\n" +
				"- Only edit `.github/workflows/pulse-unbound-var-check.yml` or `.agents/scripts/pulse-unbound-var-check.sh` when the reported file lines are false positives or the report cannot identify the offending lines.\n" +
				worker_guidance_heading +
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
			summary_heading +
			"- Pattern: `" + $top.check_name + "`\n" +
			"- Error signature: `" + $top.signature + "`\n" +
			events_observed_line($top.count) +
			"- Systemic threshold: " + ($min_count|tostring) + "\n" +
			"- Repos impacted: " + (($top.repos|length)|tostring) + blank_line +
			"## Why this looks systemic\n" +
			"- The same failing check/signature appears across multiple notifications in a short window.\n" +
			"- Notifications come from PR and/or push check failures, indicating a shared CI/tooling issue.\n\n" +
			evidence_heading +
			($top.examples | map("- " + .repo + " [" + .source_kind + ":" + .source_ref + "] (" + .conclusion + ")" +
			  (if .source_url != null then " - " + .source_url else "" end) +
			  (if .run_url != null then " - " + .run_url else "" end) +
			  (if .details_url != null then " - " + .details_url else "" end) +
			  failed_jobs_line(.) +
			  affected_paths_line(.) +
			  annotations_line(.)
			) | join("\n")) + blank_line +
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
		--arg multi_checks "$GFM_MULTI_CHECKS" \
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
			check_name: $multi_checks,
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
	if command -v sha256sum >/dev/null 2>&1; then
		printf '%s' "$input_value" | sha256sum | awk '{print substr($1, 1, 12)}'
		return 0
	fi
	if command -v shasum >/dev/null 2>&1; then
		printf '%s' "$input_value" | shasum -a 256 | awk '{print substr($1, 1, 12)}'
		return 0
	fi
	if command -v openssl >/dev/null 2>&1; then
		printf '%s' "$input_value" | openssl dgst -sha256 -r | awk '{print substr($1, 1, 12)}'
		return 0
	fi
	python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:12])' "$input_value"
	return 0
}

build_issue_title() {
	local check_name="$1"
	local count="$2"
	local is_infra="${3:-false}"
	if [[ "$is_infra" == true ]]; then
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

	printf '%s\n' "$cluster_json" | jq -r "${JQ_ISSUE_BODY_SHARED_DEFS}"'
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
		summary_heading +
		"- Affected checks: " + ((.check_names // [(.check_name // $multi_checks)]) | join(", ")) + "\n" +
		events_observed_line(.count) +
		"- Sources affected: " + (((.sources // []) | length)|tostring) + blank_line +
		"## Why this looks like infrastructure\n" +
		infrastructure_reason_lines($threshold; $all_checks_reason) + "\n" +
		evidence_heading +
		((.examples // []) | map("- " + (.source_kind // "source") + ":" + (.source_ref // "unknown") + " (" + (.conclusion // "unknown") + ")" +
		  (if .source_url != null then " - " + .source_url else "" end) +
		  (if .run_url != null then " - " + .run_url else "" end) +
		  (if .details_url != null then " - " + .details_url else "" end)
		) | join("\n")) + blank_line +
		"## Recommended Action\n" +
		"- Verify billing status and runner availability.\n" +
		"- Re-run failed workflows after the infrastructure issue is resolved.\n" +
		"- Do NOT make code changes to fix this — the root cause is external.\n\n" +
		"Signal tag: `gh-failure-miner:" + $pattern_id + "`\n"
	' --arg pattern_id "$pattern_id" \
		--arg multi_checks "$GFM_MULTI_CHECKS" \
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
				"\n### Files Scope\n" + ($paths | map("- `" + . + "`") | join("\n")) + blank_line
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
				worker_guidance_heading +
				"1. Edit `.agents/scripts/qlty-smell-threshold-helper.sh` and `.github/workflows/code-quality.yml`; do not change application files to satisfy an empty-SARIF signature.\n" +
				"2. Add or update `.agents/scripts/tests/test-qlty-smell-threshold-helper.sh` to cover empty, valid-pass, and valid-fail SARIF paths.\n" +
				"3. Run `shellcheck .agents/scripts/qlty-smell-threshold-helper.sh .agents/scripts/tests/test-qlty-smell-threshold-helper.sh` plus the focused qlty threshold helper test before opening a PR.\n"
			elif pulse_unbound_var_signature($check_name; $signature) then
				"- Pulse Unbound-Var Lint is a PR-specific shell safety gate; repeated failures usually mean multiple PR branches introduced `local foo bar` declarations, not that the workflow itself is broken.\n" +
				"- Read the `<!-- pulse-unbound-var-check -->` PR comment or failed log report and fix the listed `pulse-*.sh` files by initialising every local variable at declaration time.\n" +
				"- Only edit `.github/workflows/pulse-unbound-var-check.yml` or `.agents/scripts/pulse-unbound-var-check.sh` when the reported file lines are false positives or the report cannot identify the offending lines.\n" +
				worker_guidance_heading +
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
		summary_heading +
		"- Pattern: `" + .check_name + "`\n" +
		"- Error signature: `" + .signature + "`\n" +
		"- Scope: this repo\n" +
		events_observed_line(.count) +
		(if $scheduled_rule then
			"- Systemic rule: newest scheduled run still failed (GH#39472; one scheduled event per window, threshold " + ($threshold|tostring) + " does not apply)\n\n"
		else
			"- Systemic threshold: " + ($threshold|tostring) + blank_line
		end) +
		"## Why this looks systemic\n" +
		(if $scheduled_rule then
			"- The newest scheduled run of this workflow failed and no later run on the default branch passed the same jobs.\n" +
			"- A scheduled run has no PR to repair it, so the failure persists until the workflow or its inputs are fixed.\n\n"
		else
			"- The same check/signature failed repeatedly within the notification window.\n" +
			"- This suggests a shared workflow/tooling defect rather than a PR-specific code problem.\n\n"
		end) +
		evidence_heading +
		(.examples | map("- " + .source_kind + ":" + .source_ref + " (" + .conclusion + ")" +
		  (if .source_url != null then " - " + .source_url else "" end) +
		  (if .run_url != null then " - " + .run_url else "" end) +
		  (if .details_url != null then " - " + .details_url else "" end) +
		  failed_jobs_line(.) +
		  affected_paths_line(.) +
		  annotations_line(.)
		) | join("\n")) + blank_line +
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

	if [[ "$is_infra" == true ]]; then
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
		gh label create "$GFM_SOURCE_LABEL" --repo "$repo_entry" \
			--description "Auto-created by gh-failure-miner-helper.sh" --color "C2E0C6" --force || true
		gh label create "infrastructure" --repo "$repo_entry" \
			--description "Infrastructure/billing/runner issue — not a code defect" --color "E4E669" --force || true
	done
	return 0
}

# Returns 0 when an open issue carries the signal, 1 when none does, and 2 when
# the lookup itself failed (GH#41429: fail closed; a failed search must never
# read as "no open issue" or the miner files duplicates).
issue_already_exists() {
	local repo_slug="$1"
	local signal_tag="$2"
	local raw existing_count
	raw=$(gh issue list --repo "$repo_slug" --state open --search "$(signal_tag_search_query "$signal_tag")" --json number --limit 1 2>/dev/null) || return 2
	existing_count=$(printf '%s\n' "$raw" | jq "$JQ_COUNT" 2>/dev/null) || return 2
	[[ "$existing_count" =~ ^[0-9]+$ ]] || return 2
	[[ "$existing_count" -gt 0 ]] && return 0
	return 1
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
	newest_closed=$(gh issue list --repo "$repo_slug" --state closed --search "$(signal_tag_search_query "$signal_tag")" --json closedAt --limit 10 2>/dev/null | jq -r '[.[].closedAt // empty] | max // empty') || newest_closed=""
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
	local raw oldest
	if ! raw=$(gh issue list --repo "$repo_slug" --state open --search "$(signal_tag_search_query "$signal_tag")" --json number --limit 20 2>/dev/null) ||
		! oldest=$(printf '%s\n' "$raw" | jq -r '[.[].number] | min // empty' 2>/dev/null); then
		echo "duplicate_check_failed (${signal_tag}): leaving #${my_number} open; no automatic reconciliation, check for duplicates manually"
		return 0
	fi
	if [[ "$oldest" =~ ^[0-9]+$ ]] && [[ "$oldest" -lt "$my_number" ]]; then
		gh issue close "$my_number" --repo "$repo_slug" --reason "not planned" \
			--comment "Duplicate of #${oldest} (same ${signal_tag}, filed concurrently by another runner)." >/dev/null 2>&1 || true
		echo "suppressed: duplicate_of_#${oldest} (closed #${my_number})"
	fi
	return 0
}

# GH#41720: the same run can be re-filed under a different signature (and so a
# different signal tag). Returns 0 when an open miner issue already cites one of
# the cluster's workflow run IDs, or (for a non-identifying signature) already
# covers the same workflow; prints that issue number. 1 = none, 2 = lookup failed.
open_issue_covers_cluster() {
	local repo_slug="$1"
	local cluster_json="$2"
	local check_name="$3"
	local signature="$4"
	local run_ids raw match
	run_ids=$(printf '%s\n' "$cluster_json" | jq -c '[(.examples // [])[] | [.run_url, .details_url, .source_url, .source_ref] | .[] | strings | scan("actions/runs/([0-9]+)") | .[0]] | unique') || return 2
	raw=$(gh issue list --repo "$repo_slug" --state open --label "$GFM_SOURCE_LABEL" --json number,body --limit 100 2>/dev/null) || return 2
	match=$(printf '%s\n' "$raw" | jq -r --argjson runs "$run_ids" --arg check "$check_name" --argjson loose "$(is_non_identifying_signature "$signature" && echo true || echo false)" '
		[.[] | . as $i | ($i.body // "") as $b
		 | select(
			(any($runs[]; . as $r | $b | test("actions/runs/" + $r + "([^0-9]|$)")))
			or ($loose and ($b | contains("Pattern: `" + $check + "`")))
		 ) | $i.number] | min // empty') || return 2
	[[ -n "$match" ]] || return 1
	printf '%s\n' "$match"
	return 0
}

# GH#43339: a scheduled workflow whose failure is already tracked by an open,
# non-miner alert issue (authored by github-actions) must not also spawn a miner
# bug. Matches the workflow name (check_name), and the workflow file stem from
# the cluster's affected paths when supplied, in the alert's title or body.
# Matching is case-insensitive and treats runs of space/_/- as one `-`, so
# `Beta Host Watch` matches `beta-host-watch`.
# Args: repo slug, check name, [cluster JSON].
# Prints the tracker number. 0 = tracked, 1 = none, 2 = lookup failed.
open_alert_issue_tracks_workflow() {
	local repo_slug="$1"
	local check_name="$2"
	local cluster_json="${3:-}"
	local raw match stems="[]"
	[[ -n "$check_name" ]] || return 1
	if [[ -n "$cluster_json" ]]; then
		stems=$(printf '%s\n' "$cluster_json" | jq -c '[(.examples // [])[] | (.affected_paths // [])[] | strings
			| select(test("^\\.github/workflows/[^/]+\\.ya?ml$")) | sub("^\\.github/workflows/"; "") | sub("\\.ya?ml$"; "")] | unique') || stems="[]"
	fi
	raw=$(gh issue list --repo "$repo_slug" --state open --author "app/github-actions" --json number,title,body,labels --limit 100 2>/dev/null) || return 2
	match=$(printf '%s\n' "$raw" | jq -r --arg name "$check_name" --argjson stems "$stems" --arg src "$GFM_SOURCE_LABEL" '
		def norm: ascii_downcase | gsub("[ _-]+"; "-");
		# GH#43914: match whole identifiers, not substrings (stem `ci` must not hit `incident`).
		def esc: gsub("(?<c>[^a-z0-9-])"; "\\" + .c);
		def has_id($n): test("(^|[^a-z0-9])" + ($n | esc) + "($|[^a-z0-9])");
		([$name] + $stems | map(norm) | map(select(length > 0))) as $needles
		| [.[] | select(((.labels // []) | map(.name) | index($src)) | not)
		 | ((.title // "") | norm) as $t | ((.body // "") | norm) as $b
		 | select(any($needles[]; . as $n | ($t | has_id($n)) or ($b | has_id($n))))
		 | .number] | min // empty') || return 2
	[[ -n "$match" ]] || return 1
	printf '%s\n' "$match"
	return 0
}

# GH#43339: when an open miner issue is parked (`status:blocked` +
# `needs-ai-recovery`) and the cluster holds a failing run newer than the issue's
# latest activity, post one recurrence note per newest run ID so recovery can
# reassess. Deduplicated by a run-keyed marker; never fails the sweep.
# Args: repo slug, cluster JSON, signal tag, dry_run
notify_parked_miner_issue() {
	local repo_slug="$1"
	local cluster_json="$2"
	local signal_tag="$3"
	local dry_run="${4:-false}"
	local newest_run newest_at raw parked number
	local run_scan="actions/runs/([0-9]+)" run_pre="actions/runs/" run_end="([^0-9]|\$)"
	newest_run=$(printf '%s\n' "$cluster_json" | jq -r --arg re "$run_scan" '[(.examples // [])[] | [.run_url, .details_url, .source_url] | .[] | strings | scan($re) | .[0] | tonumber] | max // empty') || return 0
	[[ "$newest_run" =~ ^[0-9]+$ ]] || return 0
	newest_at=$(printf '%s\n' "$cluster_json" | jq -r '.newest_event_at // empty')
	[[ -n "$newest_at" ]] || return 0
	raw=$(gh issue list --repo "$repo_slug" --state open --label "$GFM_SOURCE_LABEL" --label "status:blocked" --label "needs-ai-recovery" --json number,body,createdAt --limit 100 2>/dev/null) || return 0
	local run_ids
	run_ids=$(printf '%s\n' "$cluster_json" | jq -c --arg re "$run_scan" '[(.examples // [])[] | [.run_url, .details_url, .source_url] | .[] | strings | scan($re) | .[0]] | unique') || return 0
	# Parked issues carrying this signal tag or citing one of this cluster's runs,
	# but not yet citing the newest run.
	parked=$(printf '%s\n' "$raw" | jq -r --arg tag "$signal_tag" --arg run "$newest_run" --argjson runs "$run_ids" --arg pre "$run_pre" --arg end "$run_end" '
		.[] | . as $i | ($i.body // "") as $b
		| select(($b | contains($tag)) or any($runs[]; . as $r | $b | test($pre + $r + $end)))
		| select(($b | test($pre + $run + $end)) | not)
		| "\($i.number)\t\($i.createdAt)"' 2>/dev/null) || return 0
	local created_at last_at marker body
	marker="<!-- gfm-recurrence:${newest_run} -->"
	while IFS=$'\t' read -r number created_at; do
		[[ "$number" =~ ^[0-9]+$ ]] || continue
		local comments
		comments=$(gh api --paginate "repos/${repo_slug}/issues/${number}/comments?per_page=100" --jq '.[] | [.created_at, .body] | @json' 2>/dev/null) || continue
		grep -qF -- "$marker" <<<"$comments" && continue
		last_at=$(printf '%s\n' "$comments" | jq -rs '[.[] | .[0]] | max // empty' 2>/dev/null) || last_at=""
		[[ -n "$last_at" ]] || last_at="$created_at"
		# ISO-8601 UTC timestamps compare lexically.
		[[ "$newest_at" > "$last_at" ]] || continue
		if [[ "$dry_run" == true ]]; then
			echo "DRY RUN: would post recurrence note on parked miner issue #${number} (run ${newest_run})"
			continue
		fi
		body="${marker}
New default-branch failing run for this signal after this issue was parked: https://github.com/${repo_slug}/actions/runs/${newest_run} (completed ${newest_at}). Recovery can reassess with this fresh evidence instead of waiting for the recheck timer."
		gh issue comment "$number" --repo "$repo_slug" --body "$body" >/dev/null 2>&1 || true
		echo "Posted recurrence note on parked miner issue #${number} (run ${newest_run})"
	done <<<"$parked"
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
	check_name=$(printf '%s\n' "$cluster_json" | jq -r '.check_name // $multi_checks' --arg multi_checks "$GFM_MULTI_CHECKS")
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

	if [[ "$dry_run" == true ]]; then
		if [[ "$is_infra" == true ]]; then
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
	if [[ "$is_infra" == true ]]; then
		# Infrastructure issues: use "infrastructure" label instead of "bug".
		# Never add auto-dispatch — infrastructure outages self-resolve; code changes are wrong.
		create_cmd=(gh_create_issue --repo "$repo_slug" --title "$title" --body "$body" --label infrastructure --label "$GFM_SOURCE_LABEL" --label "status:available" --label "origin:worker")
	else
		create_cmd=(gh_create_issue --repo "$repo_slug" --title "$title" --body "$body" --label bug --label "$GFM_SOURCE_LABEL" --label "auto-dispatch" --label "status:available" --label "origin:worker" --label "tier:standard")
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
	local cluster_json="${6:-}"
	local dry_run="${7:-false}"
	if is_obsolete_qlty_empty_sarif_cluster "$check_name" "$signature"; then
		echo "Skipping cluster for ${check_name} - empty SARIF failure signature is already handled by qlty-smell-threshold-helper.sh"
		return 0
	fi
	local exists_rc=0
	issue_already_exists "$repo_slug" "$signal_tag" || exists_rc=$?
	if [[ "$exists_rc" -eq 2 ]]; then
		echo "Skipping cluster for ${check_name} - lookup_failed (${signal_tag})"
		return 0
	elif [[ "$exists_rc" -eq 0 ]]; then
		echo "Skipping cluster for ${check_name} - existing open issue with ${signal_tag}"
		[[ -n "$cluster_json" ]] && notify_parked_miner_issue "$repo_slug" "$cluster_json" "$signal_tag" "$dry_run"
		return 0
	fi
	if [[ -n "$cluster_json" ]]; then
		local cover_rc=0 cover_issue
		cover_issue=$(open_issue_covers_cluster "$repo_slug" "$cluster_json" "$check_name" "$signature") || cover_rc=$?
		if [[ "$cover_rc" -eq 2 ]]; then
			echo "Skipping cluster for ${check_name} - lookup_failed (run_id coverage)"
			return 0
		elif [[ "$cover_rc" -eq 0 ]]; then
			echo "Skipping cluster for ${check_name} - suppressed: duplicate_of_#${cover_issue} (open miner issue covers same run/workflow)"
			notify_parked_miner_issue "$repo_slug" "$cluster_json" "$signal_tag" "$dry_run"
			return 0
		fi
		if [[ "$(printf '%s\n' "$cluster_json" | jq -r '.scheduled // false')" == "true" ]]; then
			local alert_rc=0 alert_issue
			alert_issue=$(open_alert_issue_tracks_workflow "$repo_slug" "$check_name" "$cluster_json") || alert_rc=$?
			if [[ "$alert_rc" -eq 0 ]]; then
				echo "Skipping cluster for ${check_name} - suppressed: self_alerting_tracker_#${alert_issue} (open github-actions alert issue tracks this scheduled workflow)"
				return 0
			fi
		fi
	fi
	if closed_issue_covers_signal "$repo_slug" "$signal_tag" "$newest_event_at"; then
		echo "Skipping cluster for ${check_name} - suppressed: closed_after_newest_event (${signal_tag})"
		return 0
	fi
	return 1
}

should_skip_infra_advisory() {
	local infra_repo="$1"
	local signal_tag="$2"
	local rc=0
	issue_already_exists "$infra_repo" "$signal_tag" || rc=$?
	if [[ "$rc" -eq 2 ]]; then
		echo "Skipping infra advisory for ${infra_repo} - lookup_failed (${signal_tag})"
		return 0
	elif [[ "$rc" -eq 0 ]]; then
		echo "Skipping infra advisory for ${infra_repo} - existing open issue with ${signal_tag}"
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
	if [[ "$dry_run" != true ]]; then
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
		if should_skip_infra_advisory "$infra_repo" "$signal_tag"; then
			continue
		fi
		if create_or_preview_issue "$advisory_cluster" "$pattern_id" "$systemic_threshold" "$dry_run" true; then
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

		if should_skip_code_defect_cluster "$repo_slug" "$check_name" "$signature" "$signal_tag" "$newest_event_at" "$cluster_json" "$dry_run"; then
			idx=$((idx + 1))
			continue
		fi

		if create_or_preview_issue "$cluster_json" "$pattern_id" "$systemic_threshold" "$dry_run" false ${extra_labels[@]+"${extra_labels[@]}"}; then
			created=$((created + 1))
		fi
		idx=$((idx + 1))
	done

	echo "Processed ${created} systemic cluster(s) (max=${max_issues}, threshold=${systemic_threshold})."
	rm -f "$candidate_file"
	return 0
}
