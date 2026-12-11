#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-pulse-current-state-guardrails.sh — mission m-20260504-1e325d task 3.4.

set -uo pipefail

TEST_RED=$'\033[0;31m'
TEST_GREEN=$'\033[0;32m'
TEST_RESET=$'\033[0m'
TESTS_RUN=0
TESTS_FAILED=0

print_result() {
	local name="$1" rc="$2" extra="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$rc" -eq 0 ]]; then
		printf '%sPASS%s %s\n' "$TEST_GREEN" "$TEST_RESET" "$name"
	else
		printf '%sFAIL%s %s %s\n' "$TEST_RED" "$TEST_RESET" "$name" "$extra"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
export HOME="${TEST_ROOT}/home"
mkdir -p "${HOME}/.aidevops/logs" "${HOME}/.aidevops/state" "${HOME}/.aidevops/.agent-workspace/headless-runtime"
export LOGFILE="${HOME}/.aidevops/logs/pulse.log"
export STOP_FLAG="${HOME}/.aidevops/logs/stop"
export AIDEVOPS_HEADLESS_METRICS_FILE="${HOME}/.aidevops/logs/headless-runtime-metrics.jsonl"
export AIDEVOPS_OBJECTIVE_EVIDENCE_FILE="${HOME}/.aidevops/state/objective-evidence.jsonl"
: >"$LOGFILE"
: >"$AIDEVOPS_HEADLESS_METRICS_FILE"
: >"$AIDEVOPS_OBJECTIVE_EVIDENCE_FILE"

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)" || exit 1
# shellcheck source=../pulse-dispatch-engine.sh
source "${SCRIPT_DIR}/pulse-dispatch-engine.sh"
# shellcheck source=../pulse-capacity.sh
source "${SCRIPT_DIR}/pulse-capacity.sh"

STATS_COUNTER_FILE="${TEST_ROOT}/stats-counter.log"
STATS_GAUGE_FILE="${TEST_ROOT}/stats-gauge.log"
: >"$STATS_COUNTER_FILE"
: >"$STATS_GAUGE_FILE"

pulse_stats_increment() {
	local counter_name="$1"
	printf '%s\n' "$counter_name" >>"$STATS_COUNTER_FILE"
	return 0
}

pulse_stats_set_gauge() {
	local gauge_name="$1"
	local gauge_value="$2"
	printf '%s=%s\n' "$gauge_name" "$gauge_value" >>"$STATS_GAUGE_FILE"
	return 0
}

get_max_workers_target() {
	printf '24\n'
	return 0
}

reset_guardrail_env() {
	: >"$LOGFILE"
	: >"$AIDEVOPS_HEADLESS_METRICS_FILE"
	: >"$AIDEVOPS_OBJECTIVE_EVIDENCE_FILE"
	: >"$STATS_COUNTER_FILE"
	: >"$STATS_GAUGE_FILE"
	unset PULSE_DISPATCH_CURRENT_STATE_COUNTS \
		PULSE_DISPATCH_STAGGER_RECENT_FAILURES PULSE_DISPATCH_STAGGER_RECENT_RATE_LIMITS \
		PULSE_DISPATCH_CAPACITY_RECENT_FAILURES PULSE_DISPATCH_CAPACITY_RECENT_RATE_LIMITS \
		PULSE_DISPATCH_CAPACITY_RECENT_SERVICE_INTERRUPTS PULSE_DISPATCH_CAPACITY_RECENT_PROVIDER_5XX \
		PULSE_DISPATCH_CAPACITY_RECENT_PROGRESS_HEARTBEATS 2>/dev/null || true
	unset AIDEVOPS_SKIP_PULSE_CURRENT_STATE_GUARDRAILS 2>/dev/null || true
	export PULSE_DISPATCH_GUARDRAIL_RATE_LIMIT_THRESHOLD=4
	export PULSE_DISPATCH_GUARDRAIL_FAILURE_THRESHOLD=6
	export PULSE_DISPATCH_GUARDRAIL_OPEN_PR_THRESHOLD=12
	export PULSE_DISPATCH_GUARDRAIL_NO_DISPATCHABLE_THRESHOLD=2
	return 0
}

guardrail_slots() {
	local counts="$1"
	local available_slots="$2"
	local floor_active="${3:-0}"
	export PULSE_DISPATCH_CURRENT_STATE_COUNTS="$counts"
	_dispatch_apply_current_state_guardrails 24 4 "$available_slots" "$floor_active" | awk '{print $3}'
	return 0
}

test_provider_rate_limits_pause_without_success() {
	reset_guardrail_env
	local slots
	slots=$(guardrail_slots "0 4 4 0" 8)
	if [[ "$slots" == "0" ]] && grep -q 'provider_rate_limit_pressure' "$LOGFILE"; then
		print_result "guardrail: provider-wide rate limits pause launches when no success evidence exists" 0
	else
		print_result "guardrail: provider-wide rate limits pause launches when no success evidence exists" 1 "slots=${slots}"
	fi
	return 0
}

test_provider_rate_limits_keep_probe_slot_with_success() {
	reset_guardrail_env
	local slots
	slots=$(guardrail_slots "2 6 5 0" 8)
	if [[ "$slots" == "1" ]]; then
		print_result "guardrail: provider pressure keeps one safe probe slot when successes exist" 0
	else
		print_result "guardrail: provider pressure keeps one safe probe slot when successes exist" 1 "slots=${slots}"
	fi
	return 0
}

test_repeated_failures_pause_without_success() {
	reset_guardrail_env
	local slots
	slots=$(guardrail_slots "0 6 0 0" 8)
	if [[ "$slots" == "0" ]] && grep -q 'repeated_failure_pressure' "$LOGFILE"; then
		print_result "guardrail: repeated failures pause raw concurrency without success evidence" 0
	else
		print_result "guardrail: repeated failures pause raw concurrency without success evidence" 1 "slots=${slots}"
	fi
	return 0
}

test_mixed_runtime_roles_do_not_reduce_worker_capacity() {
	reset_guardrail_env
	unset PULSE_DISPATCH_STAGGER_RECENT_FAILURES PULSE_DISPATCH_STAGGER_RECENT_RATE_LIMITS \
		PULSE_DISPATCH_CAPACITY_RECENT_FAILURES PULSE_DISPATCH_CAPACITY_RECENT_RATE_LIMITS \
		PULSE_DISPATCH_CURRENT_STATE_COUNTS 2>/dev/null || true
	local now=""
	now=$(date +%s)
	{
		printf '{"ts":%s,"role":"worker","result":"success","exit_code":0}\n' "$now"
		printf '{"ts":%s,"role":"worker","result":"watchdog_stall_continue","exit_code":124,"duration_ms":14400000}\n' "$now"
		printf '{"ts":%s,"role":"worker","result":"provider_error","provider_error_type":"server_error","provider_status":"500","exit_code":2}\n' "$now"
		printf '{"ts":%s,"role":"worker","result":"rate_limit","failure_reason":"rate_limit","provider_error_type":"rate_limit","provider_status":"429","exit_code":1}\n' "$now"
		printf '{"ts":%s,"role":"triage","result":"provider_error","failure_reason":"local_error","exit_code":126}\n' "$now"
		printf '{"ts":%s,"role":"triage","result":"rate_limit","failure_reason":"rate_limit","provider_status":"429","exit_code":1}\n' "$now"
	} >"$AIDEVOPS_HEADLESS_METRICS_FILE"

	local guardrail_counts="" pacing_counts="" capacity_counts=""
	guardrail_counts=$(_dispatch_recent_current_state_counts)
	pacing_counts=$(_dispatch_recent_worker_pressure_counts)
	capacity_counts=$(_pulse_capacity_recent_health_counts)
	if [[ "$guardrail_counts" == "1 2 1 0" && "$pacing_counts" == "2 1" && "$capacity_counts" == "2 1 0 1 1" ]]; then
		print_result "guardrail: mixed roles and multi-hour continuation do not reduce worker capacity" 0
	else
		print_result "guardrail: mixed roles and multi-hour continuation do not reduce worker capacity" 1 \
			"guardrail=${guardrail_counts} pacing=${pacing_counts} capacity=${capacity_counts}"
	fi
	return 0
}

test_reconciled_outcomes_shape_all_worker_pressure_consumers() {
	reset_guardrail_env
	local now=""
	now=$(date +%s)
	{
		printf '{"ts":%s,"role":"worker","repo_slug":"owner/repo","issue_number":1,"attempt_id":"attempt-a","result":"permission_required","exit_code":84,"failure_reason":"permission_required"}\n' "$now"
		printf '{"ts":%s,"role":"worker","repo_slug":"owner/repo","issue_number":2,"attempt_id":"attempt-b","result":"post_pr_handoff","exit_code":0}\n' "$now"
		printf '{"ts":%s,"role":"worker","repo_slug":"owner/repo","issue_number":3,"attempt_id":"attempt-c","result":"provider_error","exit_code":2,"provider_error_type":"server_error","provider_status":"500"}\n' "$now"
		printf '{"ts":%s,"role":"worker","repo_slug":"owner/repo","issue_number":4,"attempt_id":"attempt-d","result":"rate_limit","exit_code":1,"failure_reason":"rate_limit","provider_error_type":"rate_limit","provider_status":"429"}\n' "$now"
		printf '{"ts":%s,"role":"worker","repo_slug":"owner/repo","issue_number":5,"attempt_id":"attempt-e","result":"local_error","exit_code":1}\n' "$now"
		printf '{"ts":%s,"role":"worker","issue_number":6,"attempt_id":"attempt-f","result":"permission_required","exit_code":84}\n' "$now"
		printf '{"ts":%s,"role":"worker","repo_slug":"owner/repo","attempt_id":"attempt-g","result":"permission_required","exit_code":84}\n' "$now"
		printf '{"ts":%s,"role":"worker","repo_slug":"owner/repo","issue_number":8,"attempt_id":"attempt-h","result":"permission_required","exit_code":84}\n' "$now"
		printf '{"ts":%s,"role":"worker","repo_slug":"owner/repo","issue_number":9,"attempt_id":"attempt-i","result":"permission_required","exit_code":84}\n' "$now"
		printf '{"ts":%s,"role":"worker","repo_slug":"owner/repo","issue_number":10,"attempt_id":"attempt-j","result":"permission_required","exit_code":84}\n' "$now"
		printf '{"ts":%s,"role":"worker","repo_slug":"owner/repo","issue_number":11,"attempt_id":"attempt-k","result":"permission_required","exit_code":84}\n' "$now"
	} >"$AIDEVOPS_HEADLESS_METRICS_FILE"
	{
		printf '{"record_type":"attempt_outcome","repo":"owner/repo","issue_number":1,"attempt_id":"attempt-a","effective_outcome":"success","evidence_timestamp":%s}\n' "$now"
		printf '{"record_type":"attempt_outcome","repo":"owner/repo","issue_number":2,"attempt_id":"attempt-b","effective_outcome":"success","evidence_timestamp":%s}\n' "$now"
		printf '{"record_type":"attempt_outcome","repo":"owner/repo","issue_number":3,"attempt_id":"attempt-c","effective_outcome":"success","evidence_timestamp":%s}\n' "$((now - 1))"
		printf '{"record_type":"attempt_outcome","repo":"owner/repo","issue_number":3,"attempt_id":"attempt-c","effective_outcome":"failed","evidence_timestamp":%s}\n' "$now"
		printf '{"record_type":"attempt_outcome","repo":"owner/repo","issue_number":4,"attempt_id":"attempt-d","effective_outcome":"success","evidence_timestamp":%s}\n' "$now"
		printf '{"record_type":"attempt_outcome","repo":"owner/other","issue_number":5,"attempt_id":"attempt-e","effective_outcome":"success","evidence_timestamp":%s}\n' "$now"
		printf '{"record_type":"attempt_outcome","repo":"owner/repo","issue_number":6,"attempt_id":"attempt-f","effective_outcome":"success","evidence_timestamp":%s}\n' "$now"
		printf '{"record_type":"attempt_outcome","repo":"owner/repo","issue_number":7,"attempt_id":"attempt-g","effective_outcome":"success","evidence_timestamp":%s}\n' "$now"
		printf '%s\n' '{"record_type":"attempt_outcome","repo":"owner/repo","issue_number":8,"attempt_id":"attempt-h","effective_outcome":"success"}'
		printf '%s\n' '{"record_type":"attempt_outcome","repo":"owner/repo","issue_number":9,"attempt_id":"attempt-i","effective_outcome":"success","evidence_timestamp":"invalid"}'
		printf '%s\n' '{"record_type":"attempt_outcome","repo":"owner/repo","issue_number":10,"attempt_id":"attempt-j","effective_outcome":"success","evidence_timestamp":"NaN"}'
		printf '%s\n' '{"record_type":"attempt_outcome","repo":"owner/repo","issue_number":11,"attempt_id":"attempt-k","effective_outcome":"success","evidence_timestamp":"Infinity"}'
	} >"$AIDEVOPS_OBJECTIVE_EVIDENCE_FILE"

	local guardrail_counts="" pacing_counts="" capacity_counts=""
	guardrail_counts=$(_dispatch_recent_current_state_counts)
	pacing_counts=$(_dispatch_recent_worker_pressure_counts)
	capacity_counts=$(_pulse_capacity_recent_health_counts)
	# t19351: capacity drops the six unreconciled permission_required blockers.
	if [[ "$guardrail_counts" == "3 8 1 0" && "$pacing_counts" == "8 1" && "$capacity_counts" == "2 1 0 1 0" ]]; then
		print_result "guardrail: reconciled outcomes shape capacity, guardrails, and launch pacing" 0
	else
		print_result "guardrail: reconciled outcomes shape capacity, guardrails, and launch pacing" 1 \
			"guardrail=${guardrail_counts} pacing=${pacing_counts} capacity=${capacity_counts}"
	fi
	return 0
}

# t19351 (GH#40226): the capacity cap counts only pressure failures. Clean
# exits failed by reconciliation, claim coordination, merged-PR reaps and
# worker blockers stay generic failures for guardrails and launch pacing.
test_capacity_counts_only_pressure_failures() {
	reset_guardrail_env
	local now=""
	now=$(date +%s)
	{
		printf '{"ts":%s,"role":"worker","repo_slug":"owner/repo","issue_number":21,"attempt_id":"attempt-21","result":"success","exit_code":0}\n' "$now"
		printf '{"ts":%s,"role":"worker","repo_slug":"owner/repo","issue_number":22,"attempt_id":"attempt-22","result":"post_pr_handoff","exit_code":0}\n' "$now"
		printf '{"ts":%s,"role":"worker","result":"failed","exit_code":1,"failure_reason":"worker_ownership_lost"}\n' "$now"
		printf '{"ts":%s,"role":"worker","result":"failed","exit_code":0,"failure_reason":"merged_pr_reap"}\n' "$now"
		printf '{"ts":%s,"role":"worker","result":"blocked","exit_code":83,"failure_reason":"blocked"}\n' "$now"
		printf '{"ts":%s,"role":"worker","result":"premature_exit","exit_code":77}\n' "$now"
		printf '{"ts":%s,"role":"worker","result":"local_error","exit_code":1,"failure_reason":"local_error"}\n' "$now"
		printf '{"ts":%s,"role":"worker","result":"watchdog_stall_killed","exit_code":79,"failure_reason":"watchdog_stall_killed"}\n' "$now"
		printf '{"ts":%s,"role":"worker","result":"provider_error","exit_code":2,"provider_error_type":"server_error","provider_status":"500"}\n' "$now"
		printf '{"ts":%s,"role":"worker","result":"rate_limit","exit_code":1,"failure_reason":"rate_limit","provider_status":"429"}\n' "$now"
	} >"$AIDEVOPS_HEADLESS_METRICS_FILE"
	{
		printf '{"record_type":"attempt_outcome","repo":"owner/repo","issue_number":21,"attempt_id":"attempt-21","effective_outcome":"failed","evidence_timestamp":%s}\n' "$now"
		printf '{"record_type":"attempt_outcome","repo":"owner/repo","issue_number":22,"attempt_id":"attempt-22","effective_outcome":"failed","evidence_timestamp":%s}\n' "$now"
	} >"$AIDEVOPS_OBJECTIVE_EVIDENCE_FILE"

	local guardrail_counts="" pacing_counts="" capacity_counts="" guardrail_failures=""
	guardrail_counts=$(_dispatch_recent_current_state_counts)
	pacing_counts=$(_dispatch_recent_worker_pressure_counts)
	capacity_counts=$(_pulse_capacity_recent_health_counts)
	read -r _ guardrail_failures _ <<<"$guardrail_counts"
	if [[ "$guardrail_failures" == "10" && "$pacing_counts" == "10 1" && "$capacity_counts" == "5 1 0 1 0" ]]; then
		print_result "capacity: task-outcome failures do not halve the target; guardrails and pacing keep them" 0
	else
		print_result "capacity: task-outcome failures do not halve the target; guardrails and pacing keep them" 1 \
			"guardrail=${guardrail_counts} pacing=${pacing_counts} capacity=${capacity_counts}"
	fi
	return 0
}

test_open_pr_backlog_is_repo_scoped_with_debt_exemption() {
	reset_guardrail_env
	local repos_file="${TEST_ROOT}/repos-pr-backlog.json"
	cat >"$repos_file" <<'JSON'
{"initialized_repos":[
  {"slug":"owner/repo-a","path":"/tmp","pulse":true,"priority":"tooling"},
  {"slug":"owner/repo-b","path":"/tmp","pulse":true,"priority":"tooling"}
]}
JSON
	export REPOS_JSON="$repos_file"
	check_repo_pulse_schedule() {
		return 0
	}
	check_repo_pulse_interval() {
		return 0
	}
	update_repo_pulse_timestamp() {
		return 0
	}
	pulse_pr_list_get() {
		local repo_slug="" previous_arg=""
		local arg=""
		for arg in "$@"; do
			if [[ "$previous_arg" == "--repo" ]]; then
				repo_slug="$arg"
				break
			fi
			previous_arg="$arg"
		done
		case "$repo_slug" in
			owner/repo-a) jq -n '[range(0; 12) | {number: ., isDraft: false, labels: [{name: "origin:worker"}]}]' ;;
			owner/repo-b) jq -n '[range(0; 12) | {number: ., isDraft: true, labels: [{name: "origin:worker"}]}]' ;;
			*) printf '[]\n' ;;
		esac
		return 0
	}
	list_dispatchable_issue_candidates_json() {
		local repo_slug="$1"
		local limit="$2"
		printf '%s' "$limit" >/dev/null
		case "$repo_slug" in
			owner/repo-a) printf '%s\n' '[{"number":1,"labels":[{"name":"bug"}]},{"number":2,"labels":[{"name":"quality-debt"},{"name":"source:review-feedback"}]},{"number":3,"labels":[{"name":"source:ci-feedback"}]},{"number":4,"labels":[{"name":"source:conflict-feedback"}]},{"number":6,"labels":[{"name":"source:review-feedback"}]},{"number":7,"labels":[{"name":"source:review-feedback"},{"name":"source:review-repair"}]},{"number":8,"labels":[{"name":"source:review-repair"}]},{"number":9,"labels":[{"name":"source:review-repair"}]},{"number":10,"labels":[{"name":"source:review-repair"}]}]' ;;
			owner/repo-b) printf '%s\n' '[{"number":5,"labels":[{"name":"bug"}]}]' ;;
			*) printf '[]\n' ;;
		esac
		return 0
	}
	_dispatch_review_repair_issue_body() {
		local repo_slug="$1"
		local issue_number="$2"
		printf '%s' "$repo_slug" >/dev/null
		case "$issue_number" in
			7) printf '%s\n' '<!-- feedback-route:complete:review:PR107:SHAaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa:EVIDENCEaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa -->' ;;
			8) printf '%s\n' '<!-- feedback-route:complete:review:PR108:SHAbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb:EVIDENCEbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb -->' ;;
			10) printf '%s\n' '<!-- feedback-route:complete:review:PR110:SHAcccccccccccccccccccccccccccccccccccccccc:EVIDENCEcccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc -->' ;;
			*) printf '%s\n' 'externally supplied label without route evidence' ;;
		esac
		return 0
	}
	_dispatch_review_repair_pr_json() {
		local repo_slug="$1"
		local pr_number="$2"
		printf '%s' "$repo_slug" >/dev/null
		case "$pr_number" in
			107) printf '%s\n' '{"state":"CLOSED","headRefOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","labels":[{"name":"review-routed-to-issue"}],"closingIssuesReferences":[{"number":7,"repository":{"nameWithOwner":"owner/repo-a"}}]}' ;;
			108) printf '%s\n' '{"state":"OPEN","headRefOid":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","labels":[{"name":"review-routed-to-issue"}],"closingIssuesReferences":[{"number":8,"repository":{"nameWithOwner":"owner/repo-a"}}]}' ;;
			110) printf '%s\n' '{"state":"CLOSED","headRefOid":"cccccccccccccccccccccccccccccccccccccccc","labels":[{"name":"review-routed-to-issue"}],"closingIssuesReferences":[{"number":10,"repository":{"nameWithOwner":"owner/repo-a"}}]}' ;;
			*) return 1 ;;
		esac
		return 0
	}
	_dispatch_review_repair_live_evidence_fingerprint() {
		local repo_slug="$1"
		local pr_number="$2"
		printf '%s' "$repo_slug" >/dev/null
		case "$pr_number" in
			107) printf '%s\n' 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' ;;
			108) printf '%s\n' 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' ;;
			110) printf '%s\n' 'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd' ;;
			*) return 1 ;;
		esac
		return 0
	}

	local ranked="" repo_a_numbers="" repo_b_numbers=""
	ranked=$(build_ranked_dispatch_candidates_json 10)
	repo_a_numbers=$(jq -r '[.[] | select(.repo_slug == "owner/repo-a") | .number] | join(",")' <<<"$ranked")
	repo_b_numbers=$(jq -r '[.[] | select(.repo_slug == "owner/repo-b") | .number] | join(",")' <<<"$ranked")
	if [[ "$repo_a_numbers" == "2,3,4,7" && "$repo_b_numbers" == "5" ]]; then
		print_result "guardrail: repo backlog admits only trusted review-repair provenance" 0
	else
		print_result "guardrail: repo backlog admits only trusted review-repair provenance" 1 "repo_a=${repo_a_numbers} repo_b=${repo_b_numbers}"
	fi
	return 0
}

test_open_pr_backlog_counts_only_ready_worker_prs() {
	reset_guardrail_env
	local repos_file="${TEST_ROOT}/repos-pr-backlog-threshold.json"
	cat >"$repos_file" <<'JSON'
{"initialized_repos":[
  {"slug":"owner/mixed","path":"/tmp","pulse":true},
  {"slug":"owner/worker","path":"/tmp","pulse":true},
  {"slug":"owner/low-cap","path":"/tmp","pulse":true,"dispatch_open_pr_threshold":2},
  {"slug":"owner/disabled","path":"/tmp","pulse":true,"dispatch_open_pr_threshold":0}
]}
JSON
	export REPOS_JSON="$repos_file"
	pulse_pr_list_get() {
		local repo_slug="" previous_arg="" arg=""
		for arg in "$@"; do
			if [[ "$previous_arg" == "--repo" ]]; then
				repo_slug="$arg"
				break
			fi
			previous_arg="$arg"
		done
		case "$repo_slug" in
			# 13 PRs: interactive, worker drafts, held worker PRs, and only two
			# ready worker PRs (the GH#33727 field observation).
			owner/mixed | owner/low-cap) jq -n '
				[range(0; 6) | {number: ., isDraft: false, labels: [{name: "origin:interactive"}]}]
				+ [range(6; 9) | {number: ., isDraft: true, labels: [{name: "origin:worker"}]}]
				+ [{number: 9, isDraft: false, labels: [{name: "origin:worker"}, {name: "hold-for-review"}]}]
				+ [{number: 10, isDraft: false, labels: [{name: "origin:worker"}, {name: "needs-maintainer-review"}]}]
				+ [{number: 11, isDraft: false, labels: [{name: "origin:worker"}]}]
				+ [{number: 12, isDraft: false, labels: [{name: "origin:worker-takeover"}]}]' ;;
			owner/worker | owner/disabled) jq -n '[range(0; 12) | {number: ., isDraft: false, labels: [{name: "origin:worker"}]}]' ;;
			*) printf '[]\n' ;;
		esac
		return 0
	}
	local candidates='[{"number":1,"labels":[{"name":"bug"}]}]'
	local mixed="" worker="" low_cap="" disabled=""
	mixed=$(_dispatch_filter_repo_pr_backlog_candidates owner/mixed "$candidates" | jq 'length')
	worker=$(_dispatch_filter_repo_pr_backlog_candidates owner/worker "$candidates" | jq 'length')
	low_cap=$(_dispatch_filter_repo_pr_backlog_candidates owner/low-cap "$candidates" | jq 'length')
	disabled=$(_dispatch_filter_repo_pr_backlog_candidates owner/disabled "$candidates" | jq 'length')
	# GH#38508: an applied guardrail records the counted PRs for the merge pass.
	local marker_dir="${PULSE_PR_BACKLOG_GUARDRAIL_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/pulse-pr-backlog-guardrail}"
	local low_cap_marker="" mixed_marker="absent"
	[[ -f "${marker_dir}/owner--low-cap" ]] && { IFS=$'\t' read -r _ low_cap_marker <"${marker_dir}/owner--low-cap" || true; }
	[[ -f "${marker_dir}/owner--mixed" ]] && mixed_marker="present"
	if [[ "$low_cap_marker" != "|11|12|" || "$mixed_marker" != "absent" ]]; then
		print_result "guardrail: applied PR backlog guardrail records only counted worker PRs" 1 \
			"low_cap_marker=${low_cap_marker} mixed_marker=${mixed_marker}"
	else
		print_result "guardrail: applied PR backlog guardrail records only counted worker PRs" 0
	fi
	if [[ "$mixed" == "1" && "$worker" == "0" && "$low_cap" == "0" && "$disabled" == "1" ]] &&
		grep -q 'not applied: repo=owner/mixed open_prs_total=13 open_prs_counted=2 threshold=12' "$LOGFILE" &&
		grep -q 'repo=owner/worker open_prs_total=12 open_prs_counted=12 threshold=12 ordinary_candidates_suppressed=1' "$LOGFILE" &&
		grep -q 'repo=owner/low-cap open_prs_total=13 open_prs_counted=2 threshold=2 ordinary_candidates_suppressed=1' "$LOGFILE"; then
		print_result "guardrail: PR backlog counts only ready worker PRs and honours per-repo threshold" 0
	else
		print_result "guardrail: PR backlog counts only ready worker PRs and honours per-repo threshold" 1 \
			"mixed=${mixed} worker=${worker} low_cap=${low_cap} disabled=${disabled}"
	fi
	return 0
}

# GH#42632: worker PRs the merge guard holds for a base mismatch cannot be
# merged by pulse, so they leave open_prs_counted while the hold marker matches
# their live head and base, and are reported as base_mismatch_held_excluded.
test_open_pr_backlog_excludes_base_mismatch_held_prs() {
	reset_guardrail_env
	local repos_file="${TEST_ROOT}/repos-pr-backlog-base-held.json"
	cat >"$repos_file" <<'JSON'
{"initialized_repos":[
  {"slug":"owner/held","path":"/tmp","pulse":true},
  {"slug":"owner/held-low","path":"/tmp","pulse":true,"dispatch_open_pr_threshold":5}
]}
JSON
	export REPOS_JSON="$repos_file"
	local hold_dir="${TEST_ROOT}/pr-base-holds" t2449_dir="${TEST_ROOT}/t2449-blocks-base-held"
	rm -rf "$hold_dir" "$t2449_dir"
	mkdir -p "$hold_dir" "$t2449_dir"
	export PULSE_PR_BASE_HOLD_STATE_DIR="$hold_dir" PULSE_T2449_BLOCK_STATE_DIR="$t2449_dir"
	pulse_pr_list_get() {
		local fields="" previous_arg="" arg=""
		for arg in "$@"; do
			[[ "$previous_arg" == "--json" ]] && fields="$arg"
			previous_arg="$arg"
		done
		[[ ",${fields}," == *",baseRefName,"* ]] || {
			printf '[]\n'
			return 0
		}
		# 12 ready worker PRs: 0-6 on develop, 7-11 on the data branch.
		jq -n '[range(0; 12) | {number: ., isDraft: false, labels: [{name: "origin:worker"}],
			headRefOid: (tostring | ("0" * (40 - length)) + .),
			baseRefName: (if . < 7 then "develop" else "data" end)}]'
		return 0
	}
	local now="" pr="" head="" repo=""
	now=$(date +%s)
	for repo in held held-low; do
		for pr in 7 8 9 10 11; do
			head=$(printf '%040d' "$pr")
			printf '%s\tdata\t%s\n' "$head" "$now" >"${hold_dir}/owner--${repo}--pr-${pr}"
		done
		# Stale markers keep their PR counted: a new push (10) and a retarget (11).
		printf '%s\tdata\t%s\n' "$(printf '%040d' 99)" "$now" >"${hold_dir}/owner--${repo}--pr-10"
		printf '%s\told-base\t%s\n' "$(printf '%040d' 11)" "$now" >"${hold_dir}/owner--${repo}--pr-11"
		# Expired marker keeps its PR counted.
		printf '%s\tdata\t%s\n' "$(printf '%040d' 6)" "$((now - 9000))" >"${hold_dir}/owner--${repo}--pr-6"
		# A PR marked both ways is excluded once, as t2449.
		printf '%s\tci_failed\t%s\n' "$(printf '%040d' 9)" "$now" >"${t2449_dir}/owner--${repo}--pr-9"
	done
	local candidates='[{"number":1,"labels":[{"name":"bug"}]}]'
	local held="" held_low=""
	held=$(_dispatch_filter_repo_pr_backlog_candidates owner/held "$candidates" | jq 'length')
	held_low=$(_dispatch_filter_repo_pr_backlog_candidates owner/held-low "$candidates" | jq 'length')
	local marker_dir="${PULSE_PR_BACKLOG_GUARDRAIL_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/pulse-pr-backlog-guardrail}"
	local held_low_marker=""
	[[ -f "${marker_dir}/owner--held-low" ]] && { IFS=$'\t' read -r _ held_low_marker <"${marker_dir}/owner--held-low" || true; }
	unset PULSE_PR_BASE_HOLD_STATE_DIR PULSE_T2449_BLOCK_STATE_DIR
	if [[ "$held" == "1" && "$held_low" == "0" && "$held_low_marker" == "|1|2|3|4|5|6|10|11|" ]] &&
		grep -q 'not applied: repo=owner/held open_prs_total=12 open_prs_counted=9 threshold=12 reason=t2449_and_base_mismatch_held_prs_excluded t2449_blocked_excluded=1 base_mismatch_held_excluded=2' "$LOGFILE" &&
		grep -q 'guardrail: repo=owner/held-low open_prs_total=12 open_prs_counted=9 threshold=5 ordinary_candidates_suppressed=1 exempt_candidates=0 t2449_blocked_excluded=1 base_mismatch_held_excluded=2' "$LOGFILE"; then
		print_result "guardrail: base-mismatch-held worker PRs leave the PR backlog count" 0
	else
		print_result "guardrail: base-mismatch-held worker PRs leave the PR backlog count" 1 \
			"held=${held} held_low=${held_low} marker=${held_low_marker} log=$(tr '\n' ' ' <"$LOGFILE")"
	fi
	return 0
}

test_historical_pr_events_cannot_throttle() {
	reset_guardrail_env
	printf '%s\n' 'PR opened #1' 'PR merged #1' 'merged PR #2' 'opened PR #3' >>"$LOGFILE"
	pulse_pr_list_get() {
		printf '[]\n'
		return 0
	}
	local counts=""
	counts=$(_dispatch_recent_current_state_counts)
	if [[ "$counts" == "0 0 0 0" ]]; then
		print_result "guardrail: merged and historical PR log events cannot throttle dispatch" 0
	else
		print_result "guardrail: merged and historical PR log events cannot throttle dispatch" 1 "counts=${counts}"
	fi
	return 0
}

test_no_dispatchable_evidence_keeps_probe_slot() {
	reset_guardrail_env
	local slots
	slots=$(guardrail_slots "0 0 0 2" 8)
	if [[ "$slots" == "1" ]] && grep -q 'no_dispatchable_evidence' "$LOGFILE"; then
		print_result "guardrail: no-dispatchable evidence keeps one probe slot" 0
	else
		print_result "guardrail: no-dispatchable evidence keeps one probe slot" 1 "slots=${slots}"
	fi
	return 0
}

test_no_dispatchable_evidence_preserves_min_floor_slots() {
	reset_guardrail_env
	local slots
	slots=$(guardrail_slots "0 0 0 2" 8 1)
	if [[ "$slots" == "8" ]] && grep -q 'no_dispatchable_floor_bypass' "$LOGFILE"; then
		print_result "guardrail: no-dispatchable evidence preserves minimum floor slots" 0
	else
		print_result "guardrail: no-dispatchable evidence preserves minimum floor slots" 1 "slots=${slots}"
	fi
	return 0
}

test_clean_state_preserves_available_slots() {
	reset_guardrail_env
	local slots
	slots=$(guardrail_slots "3 1 0 0" 8)
	if [[ "$slots" == "8" ]] && grep -q '^pulse_dispatch_guardrail_available_slots=8$' "$STATS_GAUGE_FILE" && grep -q '^pulse_dispatch_guardrail_successes=3$' "$STATS_GAUGE_FILE"; then
		print_result "guardrail: clean current state preserves safe slots" 0
	else
		print_result "guardrail: clean current state preserves safe slots" 1 "slots=${slots}"
	fi
	return 0
}

test_disabled_guardrail_still_updates_available_slots_gauge() {
	reset_guardrail_env
	export AIDEVOPS_SKIP_PULSE_CURRENT_STATE_GUARDRAILS=1
	local slots
	slots=$(guardrail_slots "0 0 0 0" 5)
	if [[ "$slots" == "5" ]] && grep -q '^pulse_dispatch_guardrail_available_slots=5$' "$STATS_GAUGE_FILE"; then
		print_result "guardrail: disabled current-state path still refreshes slot gauge" 0
	else
		print_result "guardrail: disabled current-state path still refreshes slot gauge" 1 "slots=${slots}"
	fi
	return 0
}

test_interactive_hold_reason_is_classified() {
	reset_guardrail_env
	printf '%s\n' '[dispatch_with_dedup] DISPATCH_BLOCK_REASON reason=interactive_review_hold signal=interactive_review_hold issue=#4772 repo=exampleorg/examplerepo' >>"$LOGFILE"
	local reason
	reason=$(_dispatch_candidate_failure_reason 4772 exampleorg/examplerepo 3)
	if [[ "$reason" == "interactive_review_hold" ]]; then
		print_result "guardrail: interactive review hold classifies as benign block" 0
	else
		print_result "guardrail: interactive review hold classifies as benign block" 1 "reason=${reason}"
	fi
	return 0
}

test_pr_target_reason_is_classified_as_benign_block() {
	reset_guardrail_env
	printf '%s\n' '[dispatch_with_dedup] DISPATCH_BLOCK_REASON reason=pr_target_not_dispatchable signal=pr_target_not_dispatchable issue=#4849 repo=exampleorg/examplerepo' >>"$LOGFILE"
	local reason
	reason=$(_dispatch_candidate_failure_reason 4849 exampleorg/examplerepo 3)
	if [[ "$reason" == "pr_target_not_dispatchable" ]] && _dispatch_candidate_benign_block_reason "$reason"; then
		print_result "guardrail: PR target classifies as benign block" 0
	else
		print_result "guardrail: PR target classifies as benign block" 1 "reason=${reason}"
	fi
	return 0
}

test_candidate_reason_uses_current_attempt_only() {
	reset_guardrail_env
	printf '%s\n' '[dispatch_with_dedup] DISPATCH_BLOCK_REASON reason=policy_gate issue=#4772 repo=exampleorg/examplerepo' \
		'[pulse-wrapper] DISPATCH_CANDIDATE_ATTEMPT #4772 (exampleorg/examplerepo)' \
		'[pulse-wrapper] DISPATCH_CANDIDATE_ATTEMPT #47720 (exampleorg/examplerepo)' \
		'[dispatch_with_dedup] DISPATCH_BLOCK_REASON reason=policy_gate issue=#47720 repo=exampleorg/examplerepo' \
		'[pulse-wrapper] DISPATCH_CANDIDATE_ATTEMPT #4772 (exampleorg/examplerepo-extra)' \
		'[dispatch_with_dedup] DISPATCH_BLOCK_REASON reason=policy_gate issue=#4772 repo=exampleorg/examplerepo-extra' >>"$LOGFILE"
	_dispatch_record_nonzero_dispatch_result 4772 exampleorg/examplerepo 3
	if grep -q 'pre-launch failure stage=dispatch_with_dedup rc=3 reason=no_recent_log_evidence' "$LOGFILE" &&
		grep -q '^dispatch_candidate_failed_reason_no_recent_log_evidence$' "$STATS_COUNTER_FILE" &&
		! grep -q '^dispatch_candidate_failed_reason_unclassified_signal$' "$STATS_COUNTER_FILE"; then
		print_result "guardrail: stale blocker and accounting line cannot obscure absent current evidence" 0
	else
		print_result "guardrail: stale blocker and accounting line cannot obscure absent current evidence" 1
	fi
	return 0
}

test_candidate_reason_preserves_current_typed_blocker() {
	reset_guardrail_env
	printf '%s\n' '[pulse-wrapper] DISPATCH_CANDIDATE_ATTEMPT #4772 (exampleorg/examplerepo)' \
		'[pulse-wrapper] has active dispatch comment for #4772 (exampleorg/examplerepo)' \
		'[dispatch_with_dedup] DISPATCH_BLOCK_REASON reason=publication_pending issue=#4772 repo=exampleorg/examplerepo' >>"$LOGFILE"
	_dispatch_record_nonzero_dispatch_result 4772 exampleorg/examplerepo 3
	if grep -q 'blocked:publication_pending benign dispatch block' "$LOGFILE" &&
		! grep -q '^dispatch_candidate_failed_reason_unclassified_signal$' "$STATS_COUNTER_FILE"; then
		print_result "guardrail: current typed blocker remains candidate-scoped and benign" 0
	else
		print_result "guardrail: current typed blocker remains candidate-scoped and benign" 1
	fi
	return 0
}

test_typed_candidate_reasons_survive_accounting() {
	reset_guardrail_env
	local reason=""
	for reason in dedup_active_claim_unverified publication_pending rest_core_circuit_breaker dirty_worktree_evidence_unavailable; do
		local classified_reason=""
		classified_reason=$(_dispatch_candidate_failure_reason 4772 exampleorg/examplerepo 3 \
			"active claim evidence: DISPATCH_BLOCK_REASON reason=${reason} issue=#4772 repo=exampleorg/examplerepo")
		if [[ "$classified_reason" != "$reason" ]]; then
			print_result "guardrail: structured reason overrides generic claim text" 1 "expected=${reason} actual=${classified_reason}"
			return 0
		fi
		_dispatch_stats_increment_candidate_failed "$reason"
		if ! grep -q "^dispatch_candidate_failed_reason_${reason}$" "$STATS_COUNTER_FILE"; then
			print_result "guardrail: typed candidate reasons survive accounting" 1 "reason=${reason}"
			return 0
		fi
	done
	if _dispatch_candidate_benign_block_reason dedup_active_claim_unverified ||
		_dispatch_candidate_benign_block_reason dirty_worktree_evidence_unavailable ||
		! _dispatch_candidate_benign_block_reason publication_pending; then
		print_result "guardrail: typed candidate reasons survive accounting" 1 "incorrect admission class"
	else
		print_result "guardrail: typed candidate reasons survive accounting" 0
	fi
	return 0
}

test_deterministic_block_reasons_are_benign() {
	reset_guardrail_env
	local reason failures=0
	for reason in blocked_by_unresolved consolidated footprint_overlap issue_closed no_auto_dispatch parent_task; do
		if ! _dispatch_candidate_benign_block_reason "$reason"; then
			failures=$((failures + 1))
		fi
	done
	if [[ "$failures" -eq 0 ]]; then
		print_result "guardrail: deterministic blocker reasons are benign blocks" 0
	else
		print_result "guardrail: deterministic blocker reasons are benign blocks" 1 "failures=${failures}"
	fi
	return 0
}

test_benign_block_ledger_is_cycle_local_and_cleaned() {
	reset_guardrail_env
	local first_ledger second_ledger lingering_reason=""
	local scratch_dir="${HOME}/.aidevops/logs/.pulse-dispatch-benign-blocks"
	local first_basename=""
	local scratch_mode=""
	local ledger_mode=""
	_dispatch_begin_benign_blocks_cycle >/dev/null
	first_ledger="$_DISPATCH_BENIGN_BLOCKS_FILE"
	first_basename="${first_ledger##*/}"
	scratch_mode=$(_file_perms "$scratch_dir") || scratch_mode=""
	ledger_mode=$(_file_perms "$first_ledger") || ledger_mode=""
	_dispatch_mark_benign_blocked_candidate 23541 marcusquinn/aidevops dedup_active_claim
	_dispatch_cleanup_benign_blocks_cycle
	_dispatch_begin_benign_blocks_cycle >/dev/null
	second_ledger="$_DISPATCH_BENIGN_BLOCKS_FILE"
	lingering_reason=$(_dispatch_benign_blocked_candidate_reason 23541 marcusquinn/aidevops 2>/dev/null || true)
	_dispatch_cleanup_benign_blocks_cycle
	if [[ "$first_ledger" != "$second_ledger" && ! -e "$first_ledger" && ! -e "$second_ledger" && -z "$lingering_reason" ]] &&
		[[ "$first_ledger" == "$scratch_dir"/benign-blocks.*.* ]] &&
		_dispatch_benign_blocks_owner_pid "$first_basename" >/dev/null &&
		[[ "$scratch_mode" == "700" && "$ledger_mode" == "600" ]]; then
		print_result "guardrail: benign block ledger is cycle-local and cleaned" 0
	else
		print_result "guardrail: benign block ledger is cycle-local and cleaned" 1 "first=${first_ledger} second=${second_ledger} lingering=${lingering_reason} scratch_mode=${scratch_mode} ledger_mode=${ledger_mode}"
	fi
	return 0
}

test_stale_benign_block_ledgers_are_reaped_safely() {
	reset_guardrail_env
	local scratch_dir="${HOME}/.aidevops/logs/.pulse-dispatch-benign-blocks"
	local logs_dir="${HOME}/.aidevops/logs"
	local dead_pid=999999999
	local live_pid="${BASHPID:-$$}"
	local saved_min_age="$_DISPATCH_BENIGN_BLOCKS_LEGACY_MIN_AGE_SECONDS"
	while kill -0 "$dead_pid" 2>/dev/null; do
		dead_pid=$((dead_pid - 1))
	done
	_dispatch_prepare_benign_blocks_scratch_dir || {
		print_result "guardrail: stale benign block cleanup is exact and owner-aware" 1 "scratch setup failed"
		return 0
	}

	local dead_file="${scratch_dir}/benign-blocks.${dead_pid}.ABC123"
	local live_file="${scratch_dir}/benign-blocks.${live_pid}.LIVE12"
	local invalid_file="${scratch_dir}/benign-blocks.${dead_pid}.ABC12_"
	local unrelated_file="${scratch_dir}/unrelated.${dead_pid}.ABC123"
	local symlink_target="${TEST_ROOT}/managed-symlink-target"
	local managed_symlink="${scratch_dir}/benign-blocks.${dead_pid}.SYM123"
	local legacy_mktemp="${logs_dir}/pulse-dispatch-benign-blocks.LEG123"
	local legacy_fallback="${logs_dir}/pulse-dispatch-benign-blocks.${dead_pid}.12345"
	local legacy_recent="${logs_dir}/pulse-dispatch-benign-blocks.NEW123"
	local legacy_near_match="${logs_dir}/pulse-dispatch-benign-blocks.TOOLONG"
	local legacy_symlink_target="${TEST_ROOT}/legacy-symlink-target"
	local legacy_symlink="${logs_dir}/pulse-dispatch-benign-blocks.SYM123"

	printf 'dead\n' >"$dead_file"
	printf 'live\n' >"$live_file"
	printf 'invalid\n' >"$invalid_file"
	printf 'unrelated\n' >"$unrelated_file"
	printf 'target\n' >"$symlink_target"
	ln -s "$symlink_target" "$managed_symlink"
	printf 'legacy mktemp\n' >"$legacy_mktemp"
	printf 'legacy fallback\n' >"$legacy_fallback"
	printf 'legacy recent\n' >"$legacy_recent"
	printf 'legacy near match\n' >"$legacy_near_match"
	printf 'legacy target\n' >"$legacy_symlink_target"
	ln -s "$legacy_symlink_target" "$legacy_symlink"
	touch -t 200001010000 "$legacy_mktemp" "$legacy_fallback" "$legacy_near_match"
	_DISPATCH_BENIGN_BLOCKS_LEGACY_MIN_AGE_SECONDS=3600
	_dispatch_cleanup_stale_benign_blocks
	_DISPATCH_BENIGN_BLOCKS_LEGACY_MIN_AGE_SECONDS="$saved_min_age"

	if [[ ! -e "$dead_file" && -f "$live_file" && -f "$invalid_file" && -f "$unrelated_file" ]] &&
		[[ -L "$managed_symlink" && -f "$symlink_target" ]] &&
		[[ ! -e "$legacy_mktemp" && ! -e "$legacy_fallback" && -f "$legacy_recent" && -f "$legacy_near_match" ]] &&
		[[ -L "$legacy_symlink" && -f "$legacy_symlink_target" ]]; then
		print_result "guardrail: stale benign block cleanup is exact and owner-aware" 0
	else
		print_result "guardrail: stale benign block cleanup is exact and owner-aware" 1 "dead=$([[ -e "$dead_file" ]] && printf yes || printf no) live=$([[ -f "$live_file" ]] && printf yes || printf no) legacy=$([[ -e "$legacy_mktemp" ]] && printf yes || printf no)"
	fi
	return 0
}

test_benign_block_ledger_crash_recovery() {
	reset_guardrail_env
	local lib_file="${SCRIPT_DIR}/pulse-dispatch-lib.sh"
	local graceful_marker="${TEST_ROOT}/graceful-ledger-path"
	local killed_marker="${TEST_ROOT}/killed-ledger-path"
	local kill_runner="${TEST_ROOT}/run-benign-ledger-sigkill"
	local graceful_status=0
	local killed_status=0
	local graceful_ledger=""
	local killed_ledger=""
	local killed_was_present=0

	LEDGER_MARKER="$graceful_marker" bash -c '
		source "$1"
		trap "_dispatch_cleanup_benign_blocks_cycle" EXIT
		_dispatch_begin_benign_blocks_cycle >/dev/null
		printf "%s\n" "$_DISPATCH_BENIGN_BLOCKS_FILE" >"$LEDGER_MARKER"
		exit 23
	' _ "$lib_file" >/dev/null 2>&1 || graceful_status=$?
	[[ -f "$graceful_marker" ]] && read -r graceful_ledger <"$graceful_marker"

	cat >"$kill_runner" <<'EOF_KILL_RUNNER'
#!/usr/bin/env bash
bash -c '
	source "$1"
	_dispatch_begin_benign_blocks_cycle >/dev/null
	printf "%s\n" "$_DISPATCH_BENIGN_BLOCKS_FILE" >"$LEDGER_MARKER"
	kill -KILL "${BASHPID:-$$}"
' _ "$1"
child_status=$?
exit "$child_status"
EOF_KILL_RUNNER
	chmod +x "$kill_runner"
	LEDGER_MARKER="$killed_marker" "$kill_runner" "$lib_file" >/dev/null 2>&1 || killed_status=$?
	[[ -f "$killed_marker" ]] && read -r killed_ledger <"$killed_marker"
	[[ -n "$killed_ledger" && -f "$killed_ledger" ]] && killed_was_present=1
	_dispatch_cleanup_stale_benign_blocks

	if [[ "$graceful_status" -eq 23 && -n "$graceful_ledger" && ! -e "$graceful_ledger" ]] &&
		[[ "$killed_status" -eq 137 && "$killed_was_present" -eq 1 && -n "$killed_ledger" && ! -e "$killed_ledger" ]]; then
		print_result "guardrail: EXIT cleanup and next-start SIGKILL recovery remove managed ledgers" 0
	else
		print_result "guardrail: EXIT cleanup and next-start SIGKILL recovery remove managed ledgers" 1 "graceful_status=${graceful_status} killed_status=${killed_status} killed_present=${killed_was_present}"
	fi
	return 0
}

test_wrapper_registers_benign_block_cleanup() {
	local wrapper_file="${SCRIPT_DIR}/pulse-wrapper.sh"
	local lock_module="${SCRIPT_DIR}/pulse-instance-lock.sh"
	# t18678: graceful cleanup belongs to the dedicated lifetime EXIT handler,
	# not the shared RETURN-trap cleanup stack. Match the call inside its body.
	if grep -Eq "^[[:space:]]*trap[[:space:]]+'_pulse_exit_cleanup'[[:space:]]+EXIT" "$wrapper_file" &&
		grep -Fq $'\t_dispatch_cleanup_stale_benign_blocks || true' "$wrapper_file" &&
		awk '
			/^_pulse_exit_cleanup\(\) \{/ { in_fn = 1; next }
			in_fn && /^}/ { exit }
			in_fn && /^[[:space:]]*_dispatch_cleanup_benign_blocks_cycle[[:space:]]*\|\|[[:space:]]*true[[:space:]]*$/ { cleanup = 1 }
			END { exit cleanup ? 0 : 1 }
		' "$lock_module"; then
		print_result "guardrail: pulse wrapper registers graceful and startup benign-ledger cleanup" 0
		return 0
	fi
	print_result "guardrail: pulse wrapper registers graceful and startup benign-ledger cleanup" 1 "missing EXIT handler, handler ledger cleanup, or startup cleanup"
	return 0
}

test_external_benign_block_ledger_is_preserved_and_refreshed() {
	reset_guardrail_env
	local external_ledger="${TEST_ROOT}/external-benign-blocks.tsv"
	local ledger_path=""
	printf '%s\t%s\t%s\n' 101 marcusquinn/aidevops caller_managed >"$external_ledger"
	export AIDEVOPS_PULSE_BENIGN_BLOCKS_FILE="$external_ledger"
	_dispatch_begin_benign_blocks_cycle >/dev/null
	ledger_path="$_DISPATCH_BENIGN_BLOCKS_FILE"
	_dispatch_mark_benign_blocked_candidate 23575 marcusquinn/aidevops dedup_active_claim
	_dispatch_cleanup_benign_blocks_cycle
	unset AIDEVOPS_PULSE_BENIGN_BLOCKS_FILE
	if [[ "$ledger_path" == "$external_ledger" ]] && [[ -f "$external_ledger" ]] && ! grep -q $'^101\tmarcusquinn/aidevops\tcaller_managed$' "$external_ledger" && grep -q $'^23575\tmarcusquinn/aidevops\tdedup_active_claim$' "$external_ledger"; then
		print_result "guardrail: external benign block ledger is preserved and refreshed" 0
	else
		print_result "guardrail: external benign block ledger is preserved and refreshed" 1 "ledger=${ledger_path}"
	fi
	return 0
}

test_apply_dispatch_max_preserves_benign_ledger_across_refill() {
	reset_guardrail_env
	export AIDEVOPS_MIN_WORKER_CONCURRENCY=2
	local dispatch_calls_file="${TEST_ROOT}/dispatch-calls"
	local refill_reason_file="${TEST_ROOT}/refill-seen-reason"
	local child_env_file="${TEST_ROOT}/refill-child-env-sees-ledger"
	printf '0\n' >"$dispatch_calls_file"
	: >"$refill_reason_file"
	: >"$child_env_file"
	local dispatch_calls=""
	local refill_seen_reason=""
	local child_env_seen=""
	local ledger_after=""

	dispatch_max() {
		local current_calls=""
		current_calls=$(<"$dispatch_calls_file")
		[[ "$current_calls" =~ ^[0-9]+$ ]] || current_calls=0
		current_calls=$((current_calls + 1))
		printf '%s\n' "$current_calls" >"$dispatch_calls_file"
		if [[ "$current_calls" -eq 1 ]]; then
			_dispatch_mark_benign_blocked_candidate 23541 marcusquinn/aidevops dedup_active_claim
			printf '1\n'
		else
			if bash -c '[[ -n "${_DISPATCH_BENIGN_BLOCKS_FILE:-}" && -f "${_DISPATCH_BENIGN_BLOCKS_FILE}" ]]'; then
				printf 'yes\n' >"$child_env_file"
			fi
			_dispatch_benign_blocked_candidate_reason 23541 marcusquinn/aidevops >"$refill_reason_file" 2>/dev/null || true
			printf '0\n'
		fi
		return 0
	}

	count_active_workers() {
		printf '0\n'
		return 0
	}

	_adaptive_launch_settle_wait() {
		return 0
	}

	apply_dispatch_max
	dispatch_calls=$(<"$dispatch_calls_file")
	refill_seen_reason=$(<"$refill_reason_file")
	child_env_seen=$(<"$child_env_file")
	ledger_after="${_DISPATCH_BENIGN_BLOCKS_FILE:-}"
	unset AIDEVOPS_MIN_WORKER_CONCURRENCY
	if [[ "$dispatch_calls" -ge 2 && "$refill_seen_reason" == "dedup_active_claim" && "$child_env_seen" == "yes" && -z "$ledger_after" ]]; then
		print_result "guardrail: apply_dispatch_max preserves benign block ledger across refill" 0
	else
		print_result "guardrail: apply_dispatch_max preserves benign block ledger across refill" 1 "calls=${dispatch_calls} reason=${refill_seen_reason} child_env=${child_env_seen} ledger_after=${ledger_after}"
	fi
	return 0
}

test_dispatch_max_exports_benign_ledger_for_direct_callers() {
	# GH#33051 extracted round setup; verify its runtime export rather than
	# requiring the ledger implementation to remain inline in dispatch_max.
	local dispatch_definition=""
	dispatch_definition=$(declare -f dispatch_max)
	if [[ "$dispatch_definition" == *"_dispatch_prepare_round \"\$active_workers\" \"\$candidates_json\" \"\$candidate_count\""* ]] && (
		unset _DISPATCH_BENIGN_BLOCKS_FILE AIDEVOPS_PULSE_BENIGN_BLOCKS_FILE _DISPATCH_FORCE_FLOOR
		local _dispatch_owns_benign_blocks_cycle=0 _effective_slots=1
		local _dispatch_path="max" _dispatch_max_parallel=1
		# Ledger inheritance is independent of live GitHub capacity probes.
		_dispatch_rest_core_requires_serial() {
			return 1
		}
		_dispatch_prepare_round 1 '[]' 0
		local ledger_file="${_DISPATCH_BENIGN_BLOCKS_FILE:-}" child_rc=0
		# A new shell must inherit the same usable ledger, not create its own.
		bash -c '[[ -n "${_DISPATCH_BENIGN_BLOCKS_FILE:-}" && -f "$_DISPATCH_BENIGN_BLOCKS_FILE" ]] && printf "child-visible\n" >>"$_DISPATCH_BENIGN_BLOCKS_FILE"' || child_rc=$?
		[[ "$_dispatch_owns_benign_blocks_cycle" == "1" && -f "$ledger_file" && "$(<"$ledger_file")" == "child-visible" ]] || child_rc=1
		_dispatch_cleanup_benign_blocks_cycle
		[[ "$child_rc" == "0" && ! -e "$ledger_file" && -z "${_DISPATCH_BENIGN_BLOCKS_FILE:-}" ]]
	); then
		print_result "guardrail: dispatch_max exports benign block ledger for direct callers" 0
		return 0
	fi

	print_result "guardrail: dispatch_max exports benign block ledger for direct callers" 1 "round setup wiring, child ledger inheritance, or cleanup failed"
	return 0
}

test_ranked_candidates_prioritise_solvable_work() {
	reset_guardrail_env
	local repos_file="${TEST_ROOT}/repos.json"
	cat >"$repos_file" <<'JSON'
{
  "initialized_repos": [
    {"slug": "owner/repo", "path": "/tmp", "pulse": true, "priority": "tooling"}
  ]
}
JSON
	export REPOS_JSON="$repos_file"

	check_repo_pulse_schedule() {
		return 0
	}

	check_repo_pulse_interval() {
		return 0
	}

	update_repo_pulse_timestamp() {
		return 0
	}

	list_dispatchable_issue_candidates_json() {
		local repo_slug="$1"
		local limit="$2"
		printf '%s %s\n' "$repo_slug" "$limit" >/dev/null
		cat <<'JSON'
[
  {"number": 10, "title": "broad enhancement", "updatedAt": "2026-05-01T00:00:00Z", "labels": [{"name": "enhancement"}, {"name": "tier:thinking"}], "assignees": []},
  {"number": 11, "title": "small worker-ready fix", "updatedAt": "2026-05-02T00:00:00Z", "labels": [{"name": "enhancement"}, {"name": "tier:simple"}, {"name": "worker-ready"}, {"name": "auto-dispatch"}], "assignees": []},
  {"number": 12, "title": "plain bug", "updatedAt": "2026-05-03T00:00:00Z", "labels": [{"name": "bug"}], "assignees": []}
]
JSON
		return 0
	}

	local first_number=""
	first_number=$(build_ranked_dispatch_candidates_json 10 | jq -r '.[0].number' 2>/dev/null) || first_number=""
	if [[ "$first_number" == "11" ]]; then
		print_result "guardrail: ranked dispatch prefers solvable worker-ready issues over raw backlog" 0
	else
		print_result "guardrail: ranked dispatch prefers solvable worker-ready issues over raw backlog" 1 "first=${first_number}"
	fi
	return 0
}

test_ranked_candidates_prioritise_low_complexity_over_research() {
	reset_guardrail_env
	local repos_file="${TEST_ROOT}/repos-low-complexity.json"
	cat >"$repos_file" <<'JSON'
{
  "initialized_repos": [
    {"slug": "owner/repo", "path": "/tmp", "pulse": true, "priority": "tooling"}
  ]
}
JSON
	export REPOS_JSON="$repos_file"

	check_repo_pulse_schedule() {
		return 0
	}

	check_repo_pulse_interval() {
		return 0
	}

	update_repo_pulse_timestamp() {
		return 0
	}

	list_dispatchable_issue_candidates_json() {
		local repo_slug="$1"
		local limit="$2"
		printf '%s %s\n' "$repo_slug" "$limit" >/dev/null
		cat <<'JSON'
[
  {"number": 20, "title": "broad research backlog", "updatedAt": "2026-05-01T00:00:00Z", "labels": [{"name": "research"}, {"name": "tier:thinking"}], "assignees": []},
  {"number": 21, "title": "low complexity actionable fix", "updatedAt": "2026-05-02T00:00:00Z", "labels": [{"name": "enhancement"}, {"name": "low-complexity"}, {"name": "status:available"}], "assignees": []},
  {"number": 22, "title": "urgent research priority", "updatedAt": "2026-05-03T00:00:00Z", "labels": [{"name": "priority:high"}, {"name": "research"}, {"name": "tier:thinking"}], "assignees": []}
]
JSON
		return 0
	}

	# GH#32703 intentionally gives urgent labels strict precedence. Complexity
	# still orders ordinary backlog; assert both contracts in the same snapshot.
	local ordered_numbers=""
	ordered_numbers=$(build_ranked_dispatch_candidates_json 10 | jq -r '[.[].number] | join(",")' 2>/dev/null) || ordered_numbers=""
	if [[ "$ordered_numbers" == "22,21,20" ]]; then
		print_result "guardrail: ranked dispatch prefers low-complexity actionable work over non-urgent research backlog" 0
	else
		print_result "guardrail: ranked dispatch prefers low-complexity actionable work over non-urgent research backlog" 1 "order=${ordered_numbers}"
	fi
	return 0
}

test_open_pr_backlog_snapshot_expires_within_guardrail_max_age() {
	reset_guardrail_env
	local cache_dir="${TEST_ROOT}/pr-list-provider-cache"
	mkdir -p "$cache_dir"
	local saved_disable="${PULSE_PR_LIST_PROVIDER_CACHE_DISABLE:-}"
	export PULSE_PR_LIST_PROVIDER_CACHE_DISABLE=0
	export PULSE_PR_LIST_PROVIDER_CACHE_DIR="$cache_dir"
	export PULSE_PR_LIST_PROVIDER_CACHE_TTL=3600
	export AIDEVOPS_GH_PR_LIST_CACHE_DISABLE=1
	local live_file="${TEST_ROOT}/live-pr-count"
	printf '12\n' >"$live_file"
	# Underlying provider: emits <live_count> ready worker PRs.
	gh_pr_list() {
		local count=""
		count=$(<"$live_file")
		jq -n --argjson n "$count" '[range(0; $n) | {number: ., isDraft: false, labels: [{name: "origin:worker"}]}]'
		return 0
	}
	# Re-source the real provider (earlier tests replaced pulse_pr_list_get).
	unset _PULSE_PR_LIST_CACHE_LOADED
	# shellcheck source=/dev/null
	source "${SCRIPT_DIR}/pulse-pr-list-cache.sh"
	local candidates='[{"number":1,"labels":[{"name":"bug"}]}]'
	local first="" second="" third=""
	first=$(_dispatch_filter_repo_pr_backlog_candidates owner/stale "$candidates" | jq 'length')
	# Other runners merge PRs: live count drops below threshold.
	printf '3\n' >"$live_file"
	# Within the max age the snapshot is still reused (REST cost bounded).
	second=$(_dispatch_filter_repo_pr_backlog_candidates owner/stale "$candidates" | jq 'length')
	# Age every cache entry past the guardrail bound but well inside the 3600s TTL.
	local entry=""
	for entry in "$cache_dir"/pr-list-*.out; do
		[[ -f "$entry" ]] || continue
		perl -e 'my $t = time - 600; utime $t, $t, $ARGV[0]' "$entry"
	done
	third=$(_dispatch_filter_repo_pr_backlog_candidates owner/stale "$candidates" | jq 'length')
	unset AIDEVOPS_GH_PR_LIST_CACHE_DISABLE PULSE_PR_LIST_PROVIDER_CACHE_DIR PULSE_PR_LIST_PROVIDER_CACHE_TTL
	unset -f gh_pr_list pulse_pr_list_get
	if [[ -n "$saved_disable" ]]; then
		export PULSE_PR_LIST_PROVIDER_CACHE_DISABLE="$saved_disable"
	else
		unset PULSE_PR_LIST_PROVIDER_CACHE_DISABLE
	fi
	if [[ "$first" == "0" && "$second" == "0" && "$third" == "1" ]]; then
		print_result "guardrail: PR backlog snapshot expires within guardrail max age despite 3600s cycle TTL" 0
	else
		print_result "guardrail: PR backlog snapshot expires within guardrail max age despite 3600s cycle TTL" 1 \
			"first=${first} second=${second} third=${third}"
	fi
	return 0
}

test_provider_rate_limits_pause_without_success
test_provider_rate_limits_keep_probe_slot_with_success
test_repeated_failures_pause_without_success
test_mixed_runtime_roles_do_not_reduce_worker_capacity
test_reconciled_outcomes_shape_all_worker_pressure_consumers
test_capacity_counts_only_pressure_failures
test_open_pr_backlog_is_repo_scoped_with_debt_exemption
test_open_pr_backlog_counts_only_ready_worker_prs
test_open_pr_backlog_excludes_base_mismatch_held_prs
test_historical_pr_events_cannot_throttle
test_no_dispatchable_evidence_keeps_probe_slot
test_no_dispatchable_evidence_preserves_min_floor_slots
test_clean_state_preserves_available_slots
test_disabled_guardrail_still_updates_available_slots_gauge
test_interactive_hold_reason_is_classified
test_pr_target_reason_is_classified_as_benign_block
test_candidate_reason_uses_current_attempt_only
test_candidate_reason_preserves_current_typed_blocker
test_typed_candidate_reasons_survive_accounting
test_deterministic_block_reasons_are_benign
test_benign_block_ledger_is_cycle_local_and_cleaned
test_stale_benign_block_ledgers_are_reaped_safely
test_benign_block_ledger_crash_recovery
test_wrapper_registers_benign_block_cleanup
test_external_benign_block_ledger_is_preserved_and_refreshed
test_dispatch_max_exports_benign_ledger_for_direct_callers
test_apply_dispatch_max_preserves_benign_ledger_across_refill
test_ranked_candidates_prioritise_solvable_work
test_ranked_candidates_prioritise_low_complexity_over_research
test_open_pr_backlog_snapshot_expires_within_guardrail_max_age

printf '\n====================\n'
printf 'Tests run: %s\n' "$TESTS_RUN"
printf 'Tests failed: %s\n' "$TESTS_FAILED"
printf '====================\n'
if [[ "$TESTS_FAILED" -eq 0 ]]; then
	exit 0
fi
exit 1
