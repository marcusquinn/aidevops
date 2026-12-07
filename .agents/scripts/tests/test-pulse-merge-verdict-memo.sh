#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# GH#38774: negative-only scheduling hints and fail-open empty-repo batching.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT=$(mktemp -d "${AIDEVOPS_TEMP_DIR:-${TMPDIR:-/tmp}}/merge-verdict-test.XXXXXX")
trap 'rm -rf "$TEST_ROOT"' EXIT
export HOME="$TEST_ROOT/home" LOGFILE="$TEST_ROOT/pulse.log"
export AIDEVOPS_MERGE_VERDICT_DIR="$TEST_ROOT/memos"
mkdir -p "$HOME"
gh() { return 1; }
# shellcheck source=/dev/null
source "$SCRIPT_DIR/pulse-merge.sh"
# Production merge entry points also load the feedback modules (CI-repair lease
# liveness for GH#40794 ci_routed memos).
# shellcheck source=/dev/null
source "$SCRIPT_DIR/pulse-merge-feedback.sh"
_pulse_merge_queue_begin_object() { return 0; }
_pulse_merge_queue_finish() { return 0; }
_pulse_merge_queue_priority_keys() { return 0; }
_pmp_now_epoch_into() {
	local destination="$1"
	printf -v "$destination" '%s' "$CLOCK"
	return 0
}
CLOCK=10000
evaluations=0
_pmp_evaluate_pr_with_deadline() {
	local repo="$1" object="$2"
	evaluations=$((evaluations + 1))
	if jq -e '.isDraft' <<<"$object" >/dev/null; then
		_process_single_ready_pr "$repo" "$object"
		return $?
	fi
	return 0
}
expect_skip() {
	local object="$1" result=0
	_pmp_evaluate_pr_with_memo owner/repo "$object" test_ || result=$?
	[[ "$result" -eq 1 ]]
	return 0
}
draft='{"number":42,"state":"OPEN","headRefOid":"abc","updatedAt":"2026-11-17T00:00:00Z","mergeStateStatus":"CLEAN","mergeable":"MERGEABLE","reviewDecision":"APPROVED","isDraft":true,"labels":[{"name":"b"},{"name":"a"}],"statusCheckRollup":[{"name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]}'
test_memo_skips=0
_PMP_PASS_MEMO_SKIPS=0
expect_skip "$draft"
[[ "$evaluations" -eq 1 ]]
expect_skip "$draft"
[[ "$evaluations" -eq 1 && "$test_memo_skips" -eq 1 && "$_PMP_PASS_MEMO_SKIPS" -eq 1 ]]
if _pmp_negative_verdict_hit owner/repo "$(jq -c '._pulseDeferredRetry=true' <<<"$draft")"; then exit 1; fi
_pmp_negative_verdict_hit owner/repo "$(jq -c '.labels |= reverse' <<<"$draft")"
for mutation in '.headRefOid="def"' '.updatedAt="later"' '.mergeStateStatus="BLOCKED"' \
	'.mergeable="UNKNOWN"' '.reviewDecision="CHANGES_REQUESTED"' \
	'.labels += [{"name":"new"}]' '.statusCheckRollup[0].conclusion="FAILURE"' '.isDraft=false'; do
	if _pmp_negative_verdict_hit owner/repo "$(jq -c "$mutation" <<<"$draft")"; then
		printf 'FAIL: key mutation did not invalidate memo: %s\n' "$mutation"
		exit 1
	fi
done
if _pmp_negative_verdict_hit other/repo "$draft"; then exit 1; fi
CLOCK=11799
expect_skip "$draft"
[[ "$evaluations" -eq 1 ]]
CLOCK=11800
expect_skip "$draft"
[[ "$evaluations" -eq 2 ]]
AIDEVOPS_MERGE_VERDICT_TTL_S=0 expect_skip "$draft"
[[ "$evaluations" -eq 3 ]]

# A green, non-draft PR must reach evaluation, even if a memo writer was
# mistakenly called with a passing outcome or an inapplicable negative verdict.
green=$(jq -c '.isDraft=false' <<<"$draft")
for verdict in pass eligible merged checks_pending terminal_failure conflict_cooldown remediation draft mergeable_unknown review_unknown ci_routed hold_for_review; do
	_pmp_record_negative_verdict owner/repo "$green" "$verdict"
	before="$evaluations"
	_pmp_evaluate_pr_with_memo owner/repo "$green" test_
	[[ "$evaluations" -eq $((before + 1)) ]]
done
unknown=$(jq -c '.mergeable="UNKNOWN"' <<<"$green")
_pmp_record_negative_verdict owner/repo "$unknown" mergeable_unknown
_pmp_negative_verdict_hit owner/repo "$unknown"
unknown_review=$(jq -c '.reviewDecision="UNKNOWN"' <<<"$green")
_pmp_record_negative_verdict owner/repo "$unknown_review" review_unknown
_pmp_negative_verdict_hit owner/repo "$unknown_review"
for variant in 'null' 'del'; do
	if [[ "$variant" == null ]]; then
		null_mergeable=$(jq -c '.mergeable=null' <<<"$green")
		null_review=$(jq -c '.reviewDecision=null' <<<"$green")
	else
		null_mergeable=$(jq -c 'del(.mergeable)' <<<"$green")
		null_review=$(jq -c 'del(.reviewDecision)' <<<"$green")
	fi
	_pmp_record_negative_verdict owner/repo "$null_mergeable" mergeable_unknown
	_pmp_negative_verdict_hit owner/repo "$null_mergeable"
	_pmp_record_negative_verdict owner/repo "$null_review" review_unknown
	_pmp_negative_verdict_hit owner/repo "$null_review"
done
memo_file=$(_pmp_verdict_file owner/repo "$unknown_review")
printf 'invalid json' >"$memo_file"
if _pmp_negative_verdict_hit owner/repo "$unknown_review"; then exit 1; fi

# GH#40728: a GH#38291 interactive-ownership deferral with unresolved review
# threads is memoized; a head, label, thread or TTL change re-runs the gates.
THREADS_TOTAL=7 THREADS_BOT=7 thread_reads=0
_pmrc_snapshot_review_threads_clear() {
	local repo="$1" number="$2"
	thread_reads=$((thread_reads + 1))
	_PMRC_LAST_REVIEW_THREAD_COUNTS="${repo}#${number}:${THREADS_TOTAL}:${THREADS_BOT}"
	[[ "$THREADS_BOT" -gt 0 ]] || return 0
	_PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PMRC_BLOCKER_REVIEW_BOT_THREADS"
	return 1
}
interactive=$(jq -c '.number=43 | .baseRefName="main" | .labels=[{"name":"origin:interactive"}]' <<<"$green")
CLOCK=20000
pr_obj="$interactive"
_PMRC_LAST_REVIEW_THREAD_COUNTS=""
_pmp_record_interactive_owned_verdict owner/repo 43
if _pmp_negative_verdict_hit owner/repo "$interactive"; then exit 1; fi # no same-evaluation counts
_PMRC_LAST_REVIEW_THREAD_COUNTS="owner/repo#42:7:7"
_pmp_record_interactive_owned_verdict owner/repo 43
if _pmp_negative_verdict_hit owner/repo "$interactive"; then exit 1; fi # another PR's counts
_PMRC_LAST_REVIEW_THREAD_COUNTS="owner/repo#43:7:7"
_pmp_record_interactive_owned_verdict owner/repo 43
before="$evaluations" test_memo_skips=0
_pmp_evaluate_pr_with_memo owner/repo "$interactive" test_ || true
[[ "$evaluations" -eq "$before" && "$test_memo_skips" -eq 1 && "$thread_reads" -eq 1 ]]
for mutation in '.headRefOid="def"' '.labels += [{"name":"origin:worker-takeover"}]' \
	'.labels += [{"name":"hold-for-review"}]' '.labels=[]' '.updatedAt="later"'; do
	if _pmp_negative_verdict_hit owner/repo "$(jq -c "$mutation" <<<"$interactive")"; then
		printf 'FAIL: interactive memo survived mutation: %s\n' "$mutation"
		exit 1
	fi
done
THREADS_TOTAL=6 THREADS_BOT=6
if _pmp_negative_verdict_hit owner/repo "$interactive"; then exit 1; fi # thread resolved
THREADS_TOTAL=7 THREADS_BOT=0
if _pmp_negative_verdict_hit owner/repo "$interactive"; then exit 1; fi # threads clear
THREADS_TOTAL=7 THREADS_BOT=7
_pmp_negative_verdict_hit owner/repo "$interactive"
reads_before_expiry="$thread_reads"
CLOCK=21800
if _pmp_negative_verdict_hit owner/repo "$interactive"; then exit 1; fi # TTL expired
[[ "$thread_reads" -eq "$reads_before_expiry" ]] # expiry costs no thread read
CLOCK=20000

# GH#40794: a terminal-red PR routed to a live exact-head CI repair is
# memoized; a dead, reused or finished worker, head change or TTL expiry
# re-runs the gates, so relaunch and fallback routing stay on the normal path.
export AIDEVOPS_CI_REPAIR_STATE_DIR="$TEST_ROOT/ci-pr-repair"
red=$(jq -c '.number=44 | .headRefOid="redsha" | .mergeStateStatus="BLOCKED" | .statusCheckRollup[0].conclusion="FAILURE"' <<<"$green")
signature=$(printf 'ci\n' | shasum -a 256 | cut -d ' ' -f 1)
lease_dir="$AIDEVOPS_CI_REPAIR_STATE_DIR/$(_pmp_ci_repair_repo_hash owner/repo)-44-redsha"
write_lease() {
	local status="$1" pid="$2" pid_start="$3"
	mkdir -p "$lease_dir"
	jq -nc --arg status "$status" --argjson pid "$pid" --arg pid_start "$pid_start" \
		'{repo:"owner/repo",pr:44,head:"redsha",status:$status,pid:$pid,pid_start:$pid_start}' >"$lease_dir/state.json"
	return 0
}
live_start=$(_ci_repair_process_start "$$")
[[ -n "$live_start" ]]
pr_obj="$red"
_pmp_record_ci_routed_verdict owner/repo 44 redsha "$signature"
if _pmp_negative_verdict_hit owner/repo "$red"; then exit 1; fi # no lease
write_lease dispatched "$$" "$live_start"
_pmp_record_ci_routed_verdict owner/repo 44 redsha not-a-signature
if _pmp_negative_verdict_hit owner/repo "$red"; then exit 1; fi # malformed detail
_pmp_record_ci_routed_verdict owner/repo 44 othersha "$signature"
if _pmp_negative_verdict_hit owner/repo "$red"; then exit 1; fi # another head
_pmp_record_ci_routed_verdict owner/repo 44 redsha "$signature"
before="$evaluations" test_memo_skips=0
_pmp_evaluate_pr_with_memo owner/repo "$red" test_ || true
[[ "$evaluations" -eq "$before" && "$test_memo_skips" -eq 1 ]]
if _pmp_negative_verdict_hit owner/repo "$(jq -c '.headRefOid="newsha"' <<<"$red")"; then exit 1; fi
write_lease dispatched "$$" "reused pid"
if _pmp_negative_verdict_hit owner/repo "$red"; then exit 1; fi # pid identity changed
(exit 0) &
dead_pid=$!
wait "$dead_pid" || true
write_lease dispatched "$dead_pid" "$live_start"
if _pmp_negative_verdict_hit owner/repo "$red"; then exit 1; fi # worker died
write_lease preparing "$$" "$live_start"
if _pmp_negative_verdict_hit owner/repo "$red"; then exit 1; fi # not dispatched
rm -f "$lease_dir/state.json"
if _pmp_negative_verdict_hit owner/repo "$red"; then exit 1; fi # lease gone
write_lease dispatched "$$" "$live_start"
_pmp_negative_verdict_hit owner/repo "$red"
CLOCK=21800
before="$evaluations"
_pmp_evaluate_pr_with_memo owner/repo "$red" test_ || true
[[ "$evaluations" -eq $((before + 1)) ]] # TTL expired
CLOCK=20000
unset AIDEVOPS_CI_REPAIR_STATE_DIR

# GH#42018: non-draft hold-for-review skips are memoized with a bounded TTL;
# label/head/updatedAt changes, deferred retries, or TTL=0 re-run the gates.
held=$(jq -c '.number=45 | .headRefOid="holdsha" | .labels=[{"name":"hold-for-review"}]' <<<"$green")
CLOCK=30000
pr_obj=""
_pmp_record_hold_for_review_verdict owner/repo 45
if _pmp_negative_verdict_hit owner/repo "$held"; then exit 1; fi # empty pr_obj
pr_obj="$green"
_pmp_record_hold_for_review_verdict owner/repo 45
if _pmp_negative_verdict_hit owner/repo "$held"; then exit 1; fi # mismatched pr_obj number
pr_obj="$held"
_pmp_record_hold_for_review_verdict owner/repo bad
if _pmp_negative_verdict_hit owner/repo "$held"; then exit 1; fi # non-numeric PR
_pmp_record_hold_for_review_verdict owner/repo 45
before="$evaluations" test_memo_skips=0
_pmp_evaluate_pr_with_memo owner/repo "$held" test_ || true
[[ "$evaluations" -eq "$before" && "$test_memo_skips" -eq 1 ]]
if _pmp_negative_verdict_hit owner/repo "$(jq -c '._pulseDeferredRetry=true' <<<"$held")"; then exit 1; fi
for mutation in '.labels=[]' '.labels=[{"name":"bug"}]' '.updatedAt="later"' \
	'.headRefOid="newsha"' '.isDraft=true' '.reviewDecision="CHANGES_REQUESTED"' \
	'.statusCheckRollup[0].conclusion="FAILURE"'; do
	if _pmp_negative_verdict_hit owner/repo "$(jq -c "$mutation" <<<"$held")"; then
		printf 'FAIL: hold_for_review memo survived mutation: %s\n' "$mutation"
		exit 1
	fi
done
CLOCK=30899
_pmp_negative_verdict_hit owner/repo "$held"
CLOCK=30900
if _pmp_negative_verdict_hit owner/repo "$held"; then exit 1; fi # default 900s TTL expired
CLOCK=30119
AIDEVOPS_MERGE_VERDICT_HOLD_TTL_S=120 _pmp_negative_verdict_hit owner/repo "$held"
CLOCK=30120
if AIDEVOPS_MERGE_VERDICT_HOLD_TTL_S=120 _pmp_negative_verdict_hit owner/repo "$held"; then exit 1; fi
CLOCK=30599
AIDEVOPS_MERGE_VERDICT_TTL_S=600 AIDEVOPS_MERGE_VERDICT_HOLD_TTL_S=1200 _pmp_negative_verdict_hit owner/repo "$held"
CLOCK=30600
if AIDEVOPS_MERGE_VERDICT_TTL_S=600 AIDEVOPS_MERGE_VERDICT_HOLD_TTL_S=1200 _pmp_negative_verdict_hit owner/repo "$held"; then exit 1; fi
CLOCK=30000
if AIDEVOPS_MERGE_VERDICT_HOLD_TTL_S=0 _pmp_negative_verdict_hit owner/repo "$held"; then exit 1; fi
if AIDEVOPS_MERGE_VERDICT_HOLD_TTL_S=invalid _pmp_negative_verdict_hit owner/repo "$held"; then exit 1; fi

# GH#42018: _pm_gate_origin_authority records hold_for_review only when live
# hold remains in force (not DRY_RUN, not projection-released, not failed stop).
run_hold_gate_case() {
	local pr_num="$1" dry="$2" has_auto="$3" stop_ret="$4" proj_ret="$5" expect_hit="$6"
	(
		local pr_obj="" _PMP_HUMAN_GATED=0 rc=0
		pr_obj=$(jq -c --argjson n "$pr_num" '.number=$n' <<<"$held")
		DRY_RUN="$dry"
		_feedback_route_close_superseded_closed_issue_hold() { return 1; }
		_feedback_route_release_projection_hold() { return "$proj_ret"; }
		_pmrp_route_held_pr() { return 0; }
		_stop_external_native_auto_merge() { return "$stop_ret"; }
		gh_pr_view() {
			if [[ "$has_auto" == 1 ]]; then
				printf '%s' '{"isDraft":false,"labels":[{"name":"hold-for-review"}],"autoMergeRequest":{"enabledAt":"2026-11-17T00:00:00Z"},"headRefName":"feat/x","body":""}'
			else
				printf '%s' '{"isDraft":false,"labels":[{"name":"hold-for-review"}],"autoMergeRequest":null,"headRefName":"feat/x","body":""}'
			fi
			return 0
		}
		_pm_gate_origin_authority "$pr_num" owner/repo "" contributor 0 write || rc=$?
		[[ "$rc" -eq 1 && "$_PMP_HUMAN_GATED" -eq 1 ]]
		if [[ "$expect_hit" == 1 ]]; then
			_pmp_negative_verdict_hit owner/repo "$pr_obj"
		elif _pmp_negative_verdict_hit owner/repo "$pr_obj"; then
			exit 1
		fi
	)
	return $?
}
run_hold_gate_case 51 0 0 0 1 1 # unchanged hold records memo
run_hold_gate_case 52 1 0 0 1 0 # DRY_RUN does not record memo
run_hold_gate_case 53 0 1 3 1 0 # failed native auto-merge stop does not record memo
run_hold_gate_case 54 0 1 0 1 1 # cleanly stopped native auto-merge records memo
run_hold_gate_case 55 0 0 0 0 0 # projection hold just released does not record memo

# GH#42018: Cloudron release-guard negative verdicts are memoized with a
# bounded TTL and set _PMP_HUMAN_GATED=1; mutations, retries, or TTL=0 bypass.
cloudron_pr=$(jq -c '.number=46 | .headRefOid="cloudronsha" | .labels=[{"name":"release-approval-required"}]' <<<"$green")
CLOCK=40000
_pmp_record_negative_verdict owner/app "$cloudron_pr" cloudron_release_held
before="$evaluations" test_memo_skips=0
_pmp_evaluate_pr_with_memo owner/app "$cloudron_pr" test_ || true
[[ "$evaluations" -eq "$before" && "$test_memo_skips" -eq 1 ]]
if _pmp_negative_verdict_hit owner/app "$(jq -c '._pulseDeferredRetry=true' <<<"$cloudron_pr")"; then exit 1; fi
for mutation in '.headRefOid="newsha"' '.updatedAt="later"' '.labels=[]' \
	'.labels += [{"name":"hold-for-review"}]' '.isDraft=true' \
	'.reviewDecision="CHANGES_REQUESTED"' '.statusCheckRollup[0].conclusion="FAILURE"'; do
	if _pmp_negative_verdict_hit owner/app "$(jq -c "$mutation" <<<"$cloudron_pr")"; then
		printf 'FAIL: cloudron_release_held memo survived mutation: %s\n' "$mutation"
		exit 1
	fi
done
CLOCK=40899
_pmp_negative_verdict_hit owner/app "$cloudron_pr"
CLOCK=40900
if _pmp_negative_verdict_hit owner/app "$cloudron_pr"; then exit 1; fi # default 900s TTL expired
CLOCK=40299
AIDEVOPS_MERGE_VERDICT_CLOUDRON_TTL_S=300 _pmp_negative_verdict_hit owner/app "$cloudron_pr"
CLOCK=40300
if AIDEVOPS_MERGE_VERDICT_CLOUDRON_TTL_S=300 _pmp_negative_verdict_hit owner/app "$cloudron_pr"; then exit 1; fi
CLOCK=40599
AIDEVOPS_MERGE_VERDICT_TTL_S=600 AIDEVOPS_MERGE_VERDICT_CLOUDRON_TTL_S=1200 _pmp_negative_verdict_hit owner/app "$cloudron_pr"
CLOCK=40600
if AIDEVOPS_MERGE_VERDICT_TTL_S=600 AIDEVOPS_MERGE_VERDICT_CLOUDRON_TTL_S=1200 _pmp_negative_verdict_hit owner/app "$cloudron_pr"; then exit 1; fi
CLOCK=40000
if AIDEVOPS_MERGE_VERDICT_CLOUDRON_TTL_S=0 _pmp_negative_verdict_hit owner/app "$cloudron_pr"; then exit 1; fi
if AIDEVOPS_MERGE_VERDICT_CLOUDRON_TTL_S=bad _pmp_negative_verdict_hit owner/app "$cloudron_pr"; then exit 1; fi

run_cloudron_stage_case() {
	local pr_num="$1" dry="$2" expect_hit="$3"
	(
		local repo_slug="owner/app" pr_obj="" timing_prefix="" _PMP_HUMAN_GATED=0 rc=0
		local pr_number="" pr_state="" pr_mergeable="" pr_review="" pr_author="" pr_title=""
		local pr_updated_at="" pr_head_ref_oid="" pr_head_ref_name="" pr_base_ref_name="" pr_labels="" pr_is_draft="false"
		pr_obj=$(jq -c --argjson n "$pr_num" '.number=$n' <<<"$cloudron_pr")
		DRY_RUN="$dry"
		_pmp_is_protected_release_pr() { return 1; }
		manual_release_hold_check() { return 0; }
		cloudron_release_merge_guard() { return 1; }
		_pmp_stage_parse_and_validate || rc=$?
		[[ "$rc" -eq 1 && "$_PMP_HUMAN_GATED" -eq 1 ]]
		if [[ "$expect_hit" == 1 ]]; then
			_pmp_negative_verdict_hit "$repo_slug" "$pr_obj"
		elif _pmp_negative_verdict_hit "$repo_slug" "$pr_obj"; then
			exit 1
		fi
	)
	return $?
}
run_cloudron_stage_case 61 0 1 # records memo and sets _PMP_HUMAN_GATED=1
run_cloudron_stage_case 62 1 0 # DRY_RUN sets _PMP_HUMAN_GATED=1 without recording memo

# Fail-open GraphQL prefilter: no real GitHub reads in this suite.
_pmp_apply_merge_api_deadline() { return 0; }
_gh_with_timeout() {
	printf 'call\n' >>"$TEST_ROOT/queries"
	case "$RESPONSE" in
	failure) return 1 ;;
	malformed) printf 'not-json' ;;
	errors) printf '%s' '{"errors":[{"message":"unavailable"}],"data":{"r0":{"pullRequests":{"totalCount":0}}}}' ;;
	partial) printf '%s' '{"data":{"r0":null,"r1":{"pullRequests":{"totalCount":0}}}}' ;;
	*) printf '%s' '{"data":{"r0":{"pullRequests":{"totalCount":0}},"r1":{"pullRequests":{"totalCount":2}}}}' ;;
	esac
	return 0
}
rows=$'owner/empty|unused\nowner/full|unused'
filtered_rows=""
RESPONSE=success
_PMP_PREFILTER_SKIPPED_REPOS=0
_pmp_filter_empty_merge_repos "$rows" filtered_rows
[[ "$filtered_rows" == $'owner/full|unused\n' && "$_PMP_PREFILTER_SKIPPED_REPOS" -eq 1 ]]
# Skipped repos advance the original walk's checkpoint, rather than making a
# saved empty-repo checkpoint look removed and restarting from the first repo.
cursor_cleared=0 enrichment_cleared=0
_pmp_clear_merge_pr_cursor() { cursor_cleared=1; return 0; }
_pmp_clear_merge_enrichment_state() { enrichment_cleared=1; return 0; }
_pmp_skip_prefiltered_repo owner/empty "$TEST_ROOT/checkpoint"
[[ "$(<"$TEST_ROOT/checkpoint")" == owner/empty ]]
[[ "$cursor_cleared" -eq 1 && "$enrichment_cleared" -eq 1 ]]
_pulse_merge_queue_priority_keys() { printf '|42|'; return 0; }
_pmp_filter_empty_merge_repos "$rows" filtered_rows
[[ "$filtered_rows" == "$rows"$'\n' ]]
_pulse_merge_queue_priority_keys() { return 0; }
for RESPONSE in failure malformed errors; do
	_PMP_PREFILTER_SKIPPED_REPOS=0
	_pmp_filter_empty_merge_repos "$rows" filtered_rows
	[[ "$filtered_rows" == "$rows"$'\n' && "$_PMP_PREFILTER_SKIPPED_REPOS" -eq 0 ]]
done
RESPONSE=partial
_pmp_filter_empty_merge_repos "$rows" filtered_rows
[[ "$filtered_rows" == $'owner/empty|unused\n' ]]
RESPONSE=success
: >"$TEST_ROOT/queries"
many_rows=""
for ((i=0; i<101; i++)); do many_rows="${many_rows}owner/repo${i}|unused"$'\n'; done
_pmp_empty_repo_prefilter "$many_rows" >/dev/null
[[ "$(wc -l <"$TEST_ROOT/queries")" -eq 3 ]]
printf 'PASS: verdict TTL, invalidation, negative-only safety, ci_routed, hold_for_review, cloudron_release_held, prefilter batching and fallback\n'
