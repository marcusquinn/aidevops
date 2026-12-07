#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="$SCRIPT_DIR/../pulse-current-state-helper.sh"
STATS_HELPER="$SCRIPT_DIR/../pulse-stats-helper.sh"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export HOME="$TMP_DIR/home"
mkdir -p "$HOME"

python3 - "$TMP_DIR" <<'PY'
import json, os, sys, time
root = sys.argv[1]
now = time.time()
iso = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(now))
old_iso = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(now - 5))
open(os.path.join(root, 'dispatch-stages.tsv'), 'w').write(
    f'{iso}\t#1\tmarcusquinn/aidevops\tworker_launch_total\t123\n'
    f'{iso}\t#1\tmarcusquinn/aidevops\tceremony_total\t456\n'
    f'{old_iso}\t#2\tmarcusquinn/aidevops\tdedup.nmr_gate\t0\tstart\tdead-attempt\tcycle-2\t99999999\n'
    f'{iso}\t#4\tmarcusquinn/aidevops\tdedup.footprint\t0\tstart\tlive-attempt\tcycle-4\t{os.getppid()}\n'
    f'{iso}\t#3\tmarcusquinn/aidevops\tdedup.label_checks\t0\tstart\tcomplete-attempt\tcycle-3\t99999999\n'
    f'{iso}\t#3\tmarcusquinn/aidevops\tdedup.label_checks\t25\tcomplete\tcomplete-attempt\tcycle-3\t99999999\n'
    f'{iso}\t#3\tmarcusquinn/aidevops\tdedup.label_checks\t99\tcomplete\tcomplete-attempt\tcycle-3\t99999999\n'
)
open(os.path.join(root, 'headless-runtime-metrics.jsonl'), 'w').write(
    json.dumps({'ts': now, 'role': 'worker', 'result': 'success', 'exit_code': 0, 'duration_ms': 1000, 'load_1min': 1.5, 'load_per_cpu': 0.2}) + '\n' +
    json.dumps({'ts': now, 'role': 'worker', 'result': 'post_pr_handoff', 'exit_code': 0}) + '\n' +
    json.dumps({'ts': now, 'role': 'worker', 'result': 'post_pr_handoff', 'exit_code': 1}) + '\n' +
    json.dumps({'ts': now, 'role': 'worker', 'result': 'watchdog_stall_killed', 'exit_code': 79, 'duration_ms': 2000}) + '\n' +
    json.dumps({'ts': now, 'role': 'worker', 'result': 'rate_limit_fast', 'exit_code': 80, 'failure_reason': 'rate_limit_fast'}) + '\n' +
    json.dumps({'ts': now, 'role': 'worker', 'result': 'worker_noop', 'exit_code': 2}) + '\n' +
    json.dumps({'ts': now, 'role': 'triage', 'result': 'success', 'exit_code': 0}) + '\n' +
    json.dumps({'ts': now, 'role': 'triage', 'result': 'blocked', 'exit_code': 83}) + '\n' +
    json.dumps({'ts': now, 'role': 'pulse', 'result': 'success', 'exit_code': 0, 'load_1min': 9.0}) + '\n' +
    json.dumps({'ts': now, 'result': 'success', 'exit_code': 0}) + '\n'
)
json.dump({
    'counters': {
        'dispatch_backoff_skipped': [now],
        'worker_canary_preflight_failed_count': [now],
        'pulse_cycle_skipped_graphql_low': [now],
        'pulse_graphql_budget_reserve_mode': [now],
        'pulse_graphql_budget_stage_deferred': [now, now],
        'pulse_graphql_budget_stage_deferred_dashboard_freshness_check': [now],
        'pulse_graphql_budget_stage_deferred_evaluate_routines': [now],
        'dispatch_load_blocked': [now],
        'pulse_graphql_low_force_rest_reads': [now],
        'dispatch_candidate_failed': [now, now, now, now],
        'dispatch_candidate_failed_reason_cost_budget_exceeded': [now, now],
        'dispatch_candidate_failed_reason_dedup_active_claim': [now],
        'dispatch_candidate_failed_reason_graphql_circuit_breaker': [now],
        # Modern benign and historical failure-named counters may coexist
        # during an upgrade. The shared observation timestamp must not double
        # count the same policy hold.
        'dispatch_candidate_blocked_policy_gate': [now],
        'dispatch_candidate_failed_reason_policy_gate': [now],
        'dispatch_candidate_blocked_dirty_worktree_evidence_unavailable': [now],
        'pulse_rest_core_progress_blocked': [now],
        'pulse_rest_core_progress_blocked_unknown': [now],
        'pulse_rest_core_unit_blocked': [now],
        'pulse_rest_core_unit_blocked_progress': [now],
        'pulse_rest_core_progress_blocked_emergency': [now - 3600],
    },
    'gauges': {
        'graphql_remaining': {'value': 1234, 'ts': now},
        'pulse_dispatch_guardrail_available_slots': {'value': 2, 'ts': now},
    },
}, open(os.path.join(root, 'pulse-stats.json'), 'w'))
json.dump({
    '_meta': {'total_calls': 42},
    'by_caller': {
        'gh_issue_list': {'graphql_calls': 7, 'rest_calls': 3, 'search_graphql_calls': 0, 'search_rest_calls': 0, 'other_calls': 0, 'total': 10},
        'gh_pr_view': {'graphql_calls': 2, 'rest_calls': 0, 'search_graphql_calls': 0, 'search_rest_calls': 0, 'other_calls': 0, 'total': 2},
        '_rest_pr_list': {'graphql_calls': 0, 'rest_calls': 5, 'search_graphql_calls': 0, 'search_rest_calls': 0, 'other_calls': 0, 'total': 5},
        'pulse-batch-prefetch-helper.sh': {'graphql_calls': 0, 'rest_calls': 0, 'search_graphql_calls': 11, 'search_rest_calls': 4, 'other_calls': 0, 'total': 15},
        'gh_api_graphql': {'graphql_calls': 10, 'rest_calls': 0, 'search_graphql_calls': 0, 'search_rest_calls': 0, 'other_calls': 0, 'total': 10},
    }
}, open(os.path.join(root, 'gh-api-calls-by-stage.json'), 'w'))
json.dump({
    'batch_cache_hits': 5,
    'prefetch_conditional_304': 3,
    'prefetch_conditional_refreshes': 2,
    'prefetch_conditional_misses': 1,
    'cycle_state': {
        'schema': 'aidevops.pulse-cycle-state/v1',
        'cycle_id': '20260101T000000Z-123',
        'phase': 'completed',
        'outcome': 'progressed',
        'heartbeat_at': iso,
        'progress': {
            'last_at': iso,
            'kinds': ['worker-dispatched'],
            'consecutive_no_progress_cycles': 0,
        },
        'blocker': {
            'kind': 'none',
            'fingerprint': None,
            'consecutive_same_cycles': 0,
        },
    },
}, open(os.path.join(root, 'pulse-health.json'), 'w'))
json.dump({
    'objectives': [
        {
            'repo': 'owner/repo', 'number': 41, 'objective_state': 'actionable',
            'evidence_timestamp': int(now) - 7200, 'assumption_expires_at': int(now) - 3600,
            'assumption_expired': True, 'next_action': 'dispatch_objective',
            'trigger_at': int(now) - 3600, 'responsible_component': 'pulse-dispatch',
        },
        {
            'repo': 'owner/repo', 'number': 42, 'objective_state': 'actionable',
            'evidence_timestamp': int(now), 'assumption_expires_at': int(now) + 3600,
            'assumption_expired': False, 'next_action': '', 'trigger_at': None,
            'responsible_component': '',
        },
    ]
}, open(os.path.join(root, 'objective-reconciliation.json'), 'w'))
open(os.path.join(root, 'pulse-wrapper.log'), 'w').write(
    '[pulse] useful activity\n'
    f'[lifecycle] worker_killed pid=123 reason=process_guard_node trigger_age=60s session=pulse ts={iso}\n'
    'ERROR Refusing reconciliation: HEAD is not exact origin/develop SHA private-sha\n'
    '[pulse-canonical-recovery] diagnostic-only canonical state: /private/path (state=uncommitted)\n'
    '[pulse-canonical-recovery] advisory filed locally: /private/path/canonical-recovery-repo.advisory\n'
    'PR opened #2\nPR merged #2\nissue closed #1\nInstance lock acquired\n'
)
blocker = {
    'schema': 'aidevops-worker-blocker/v1', 'ts': now - 10,
    'event': 'permission_awaiting_approval', 'status': 'blocked', 'reason': 'permission_required',
    'blocking': True, 'repo_slug': 'owner/repo', 'issue_number': 7,
    'session_key': 'issue-7', 'request_id': 'perm-current',
}
historical = dict(blocker, ts=now - 20, issue_number=8, session_key='issue-8', request_id='perm-old')
reconciled = dict(historical, ts=now - 5, event='issue_terminal_reconciled', status='resolved', blocking=False)
open(os.path.join(root, 'worker-progress-blockers.jsonl'), 'w').write(
    json.dumps(historical) + '\n' + json.dumps(reconciled) + '\n' + json.dumps(blocker) + '\n'
)
state_dir = os.path.join(root, 'review-thread-state')
os.makedirs(state_dir, exist_ok=True)
open(os.path.join(state_dir, 'owner-repo-12.state'), 'w').write(
    'fingerprint=THREAD1\n'
    'thread_count=1\n'
    'attempt_count=3\n'
    'analysis_complete=true\n'
    'maintainer_attention=true\n'
    'blocked_by=maintainer\n'
    'attention_reason=same_unresolved_thread_fingerprint\n'
    'blocker_reason=same_unresolved_thread_fingerprint\n'
    f'completed_at={int(now)}\n'
)
PY

output="$TMP_DIR/out.txt"
export AIDEVOPS_OBS_DB_OVERRIDE="$TMP_DIR/runtime-events.db"
export AIDEVOPS_PULSE_RATE_LIMIT_CACHE="$TMP_DIR/rate-limit-cache.json"
export AIDEVOPS_PULSE_RATE_LIMIT_CACHE_TTL=300
export AIDEVOPS_GH_REQUEST_STATE_AUTH_SCOPE="pulse-current-state-test"
export AIDEVOPS_GH_API_POOL="default"
export AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR="$TMP_DIR/review-thread-state"
export AIDEVOPS_OBJECTIVE_STATE_FILE="$TMP_DIR/objective-reconciliation.json"
export AIDEVOPS_REST_ADMISSION_STATUS_OVERRIDE='{"state":"available","source":"local_response_headers","remaining":462,"limit":5000,"reserved":0,"floor":0,"blocked_until":0,"reset":1893456000,"observation_age_seconds":3,"scope_mode":"configured","bound_credentials":1,"ambiguity":null}'
# shellcheck source=../shared-gh-request-state.sh
source "${SCRIPT_DIR}/../shared-gh-request-state.sh"
rate_reset=$(($(date +%s) + 3600))
rate_fixture=$(jq -cn --argjson reset "$rate_reset" \
	'{resources:{graphql:{remaining:4980,limit:5000,reset:$reset}}}')
gh_request_state_rate_put "$rate_fixture"
cache_status=$("${SCRIPT_DIR}/../pulse-rate-limit-circuit-breaker.sh" status --cached)
if [[ "$cache_status" != OK:* ]]; then
	printf 'FAIL canonical rate-cache fixture is unreadable: %s\n' "$cache_status" >&2
	exit 1
fi
"$HELPER" --log-dir "$TMP_DIR" --repo-path "$PWD" --window 15m >"$output"

grep -q 'Dispatch alive: true' "$output"
grep -q 'Worker terminal events: 6 (1 success, 1 PR handoff, 4 failures or stalls)' "$output"
grep -q 'dispatch_backoff_skipped' "$output"
grep -q 'GraphQL budget:' "$output"
grep -q 'REST admission:' "$output"
grep -q 'Policy holds:' "$output"
grep -q 'Top pre-launch blockers:' "$output"
if ! grep -q 'Dispatch API blocked by GraphQL: false' "$output"; then
	printf 'FAIL expected unblocked GraphQL dispatch state:\n%s\n' "$(<"$output")" >&2
	exit 1
fi
grep -q 'API call pressure:' "$output"
grep -q 'Prefetch cache:' "$output"
grep -q 'Cycle state:' "$output"
grep -q 'Review-thread maintainer attention:' "$output"
grep -q 'same_unresolved_thread_fingerprint' "$output"
grep -q 'worker_launch_total' "$output"
grep -q 'watchdog_killed' "$output"
grep -q 'rate_limited' "$output"
grep -q 'canary_failed' "$output"
grep -q 'Objectives without next action: 1' "$output"
grep -q 'Oldest unverified assumption:' "$output"

json_output="$TMP_DIR/out.json"
"$HELPER" --log-dir "$TMP_DIR" --repo-path "$PWD" --window 15m --json >"$json_output"
jq -e '.worker_terminal_events == 6 and .non_worker_terminal_events == 4' "$json_output" >/dev/null
jq -e '.worker_successes == 1 and .worker_post_pr_handoffs == 1 and .worker_failures_or_stalls == 4' "$json_output" >/dev/null
jq -e '.worker_result_counts.post_pr_handoff == 2' "$json_output" >/dev/null
jq -e '.resource_context.load_1min_last == 9.0' "$json_output" >/dev/null
jq -e '.worker_outcomes.spawned == 1' "$json_output" >/dev/null
jq -e '.worker_outcomes.watchdog_killed == 1' "$json_output" >/dev/null
jq -e '.worker_outcomes.rate_limited == 1' "$json_output" >/dev/null
jq -e '.worker_outcomes.no_op == 1' "$json_output" >/dev/null
jq -e '.worker_outcomes.canary_failed == 1' "$json_output" >/dev/null
jq -e '.graphql_budget.skipped_low_count == 1' "$json_output" >/dev/null
jq -e '.graphql_budget.force_rest_reads_count == 1' "$json_output" >/dev/null
jq -e '.dispatch_api_blocked == false' "$json_output" >/dev/null
jq -e '.graphql_budget_status | startswith("OK:")' "$json_output" >/dev/null
jq -e '.rest_admission.availability == "observed" and .rest_admission.evidence_state == "read_incomplete"' "$json_output" >/dev/null
jq -e '.rest_admission.deferred_by == "local_admission" and .rest_admission.request_attempted == false' "$json_output" >/dev/null
jq -e '.rest_admission.deferral_count == 2 and .rest_admission.progress_block_count == 1 and .rest_admission.unit_block_count == 1' "$json_output" >/dev/null
jq -e '.rest_admission.blocked_modes == {"unknown":1} and .rest_admission.last_observed_at != null' "$json_output" >/dev/null
jq -e '.rest_admission.source == "pulse-stats" and .rest_admission.window_seconds == 900' "$json_output" >/dev/null
jq -e '.rest_admission.transport.state == "available" and .rest_admission.transport.remaining == 462 and .rest_admission.transport.source == "local_response_headers"' "$json_output" >/dev/null
jq -e '.rest_admission.remote_rejection_observed == false and .rest_admission.authentication_failure_inferred == false' "$json_output" >/dev/null
jq -e '.policy_holds.active_in_window == true and .policy_holds.count == 1' "$json_output" >/dev/null
jq -e '.policy_holds.source == "pulse-stats" and .policy_holds.window_seconds == 900 and .policy_holds.last_observed_at != null' "$json_output" >/dev/null

jq -e '.zero_worker_underutilization.github_read_complete == false and .zero_worker_underutilization.github_read_status == "incomplete"' "$json_output" >/dev/null
jq -e '.graphql_budget.reserve_mode_count == 1' "$json_output" >/dev/null
jq -e '.graphql_budget.deferred_stage_count == 2' "$json_output" >/dev/null
jq -e '.graphql_budget.deferred_stages.dashboard_freshness_check == 1' "$json_output" >/dev/null
jq -e '.graphql_budget.deferred_stages.evaluate_routines == 1' "$json_output" >/dev/null
jq -e '.pre_launch_blockers.cost_budget_exceeded == 2' "$json_output" >/dev/null
jq -e '.pre_launch_blockers.dedup_active_claim == 1' "$json_output" >/dev/null
jq -e '.pre_launch_blockers.dirty_worktree_evidence_unavailable == 1' "$json_output" >/dev/null
jq -e '.top_pre_launch_blockers[0].reason == "cost_budget_exceeded"' "$json_output" >/dev/null
jq -e '.dispatch_stage_timing_ms.worker_launch_total.avg_ms == 123' "$json_output" >/dev/null
jq -e '.dispatch_stage_events == 3' "$json_output" >/dev/null
jq -e '.dispatch_stage_counts["dedup.nmr_gate"] == null' "$json_output" >/dev/null
jq -e '.dispatch_stage_timing_ms["dedup.label_checks"].count == 1' "$json_output" >/dev/null
jq -e '.dispatch_stage_executions | length == 2' "$json_output" >/dev/null
jq -e '.dispatch_stage_executions[] | select(.issue == "#2") | .classification == "interrupted" and .age_seconds >= 5 and .next_diagnostic_action == "inspect_matching_cycle_terminal_evidence"' "$json_output" >/dev/null
jq -e '.dispatch_stage_executions[] | select(.issue == "#4") | .classification == "unknown" and .next_diagnostic_action == "verify_owner_process_or_cycle_lineage"' "$json_output" >/dev/null
jq -e '.api_call_pressure.graphql_read_calls == 9' "$json_output" >/dev/null
jq -e '.api_call_pressure.rest_read_calls == 8' "$json_output" >/dev/null
jq -e '.api_call_pressure.graphql_search_calls == 11' "$json_output" >/dev/null
jq -e '.api_call_pressure.rest_search_calls == 4' "$json_output" >/dev/null
jq -e '.api_call_pressure.graphql_other_calls == 10' "$json_output" >/dev/null
jq -e '.api_call_pressure.read_rest_ratio == 0.4706' "$json_output" >/dev/null
jq -e '.prefetch_cache.conditional_304 == 3' "$json_output" >/dev/null
jq -e '.prefetch_cache.conditional_refreshes == 2' "$json_output" >/dev/null
jq -e '.prefetch_cache.conditional_misses == 1' "$json_output" >/dev/null
jq -e '.cycle_state.availability == "available"' "$json_output" >/dev/null
jq -e '.cycle_state.outcome == "progressed"' "$json_output" >/dev/null
jq -e '.cycle_state.progress.kinds == ["worker-dispatched"]' "$json_output" >/dev/null
jq -e '.review_thread_attention[0].blocked_by == "maintainer"' "$json_output" >/dev/null
jq -e '.review_thread_attention[0].pr_number == 12' "$json_output" >/dev/null
jq -e '.review_thread_attention[0].reason == "same_unresolved_thread_fingerprint"' "$json_output" >/dev/null
jq -e '.review_thread_attention[0].attempt_count == 3' "$json_output" >/dev/null
jq -e '.objective_reconciliation.objectives_without_next_action == 1' "$json_output" >/dev/null
jq -e '.objective_reconciliation.expired_assumptions == 1' "$json_output" >/dev/null
jq -e '.objective_reconciliation.oldest_unverified_assumption.number == 41' "$json_output" >/dev/null
jq -e '.canonical_reconciliation.refusal_count == 1' "$json_output" >/dev/null
jq -e '.canonical_reconciliation.classification == "dirty_or_uncommitted"' "$json_output" >/dev/null
jq -e '.canonical_reconciliation.canonical_recovery_advisory_observed == true' "$json_output" >/dev/null
jq -e '.zero_worker_underutilization.actionable == false' "$json_output" >/dev/null
jq -e '.zero_worker_underutilization.available_slots == 2' "$json_output" >/dev/null
jq -e '.zero_worker_underutilization.classifications.assignment_ownership == 1' "$json_output" >/dev/null
jq -e '.permission_evidence.retained_records == 3' "$json_output" >/dev/null
jq -e '.permission_evidence.proven_current_blockers == 1' "$json_output" >/dev/null
jq -e '.permission_evidence.historical_or_reconciled == 1' "$json_output" >/dev/null
jq -e '.resource_recovery.direct_evidence_count == 2' "$json_output" >/dev/null
jq -e '.resource_recovery.reason_counts.process_guard_node == 1' "$json_output" >/dev/null
if grep -Eq '/private/path|develop SHA|private-sha' "$json_output"; then
	printf 'FAIL canonical reconciliation projection exposes raw diagnostic context\n' >&2
	exit 1
fi
grep -Eq '^[12]$' < <(sqlite3 "$AIDEVOPS_OBS_DB_OVERRIDE" "SELECT COUNT(*) FROM runtime_events WHERE subject_id='pulse:current' AND event_type IN ('state.snapshot','state.delta');")
grep -q 'review_thread_attention_count' < <(sqlite3 "$AIDEVOPS_OBS_DB_OVERRIDE" "SELECT payload_json FROM runtime_events WHERE subject_id='pulse:current' ORDER BY id LIMIT 1;")
if grep -Eq 'marcusquinn/aidevops|owner-repo|state_file|wrapper_activity' < <(sqlite3 "$AIDEVOPS_OBS_DB_OVERRIDE" "SELECT payload_json FROM runtime_events WHERE subject_id='pulse:current';"); then
	printf 'FAIL runtime state contains private or prose projection fields\n' >&2
	exit 1
fi
python3 - "$TMP_DIR/pulse-stats.json" <<'PY'
import json, sys, time
path = sys.argv[1]
stats = json.load(open(path))
stats['counters'] = {'dispatch_candidate_failed_reason_policy_gate': [time.time()]}
json.dump(stats, open(path, 'w'))
PY
"$HELPER" --log-dir "$TMP_DIR" --repo-path "$PWD" --window 15m --json >"$json_output"
jq -e '.policy_holds.active_in_window == true and .policy_holds.count == 1 and .policy_holds.last_observed_at != null' "$json_output" >/dev/null

python3 - "$TMP_DIR/pulse-stats.json" <<'PY'
import json, sys, time
path = sys.argv[1]
stats = json.load(open(path))
stats['counters'] = {'dispatch_candidate_blocked_policy_gate': [time.time() - 3600]}
json.dump(stats, open(path, 'w'))
PY
"$HELPER" --log-dir "$TMP_DIR" --repo-path "$PWD" --window 15m --json >"$json_output"
jq -e '.policy_holds.active_in_window == false and .policy_holds.count == 0 and .policy_holds.last_observed_at == null' "$json_output" >/dev/null

python3 - "$TMP_DIR/pulse-stats.json" <<'PY'
import json, sys
path = sys.argv[1]
stats = json.load(open(path))
stats['counters'] = {}
json.dump(stats, open(path, 'w'))
PY
"$HELPER" --log-dir "$TMP_DIR" --repo-path "$PWD" --window 15m --json >"$json_output"
jq -e '.policy_holds.availability == "not_observed" and .policy_holds.active_in_window == false and .policy_holds.count == 0 and .policy_holds.last_observed_at == null' "$json_output" >/dev/null

printf '{"counters":{}} malformed-trailing-data\n' >"$TMP_DIR/pulse-stats.json"
"$HELPER" --log-dir "$TMP_DIR" --repo-path "$PWD" --window 15m --json >"$json_output"
jq -e '.pulse_stats.availability == "malformed" and .policy_holds.availability == "malformed"
  and .policy_holds.active_in_window == null and .policy_holds.count == null' "$json_output" >/dev/null

printf '{"counters":{},"gauges":{"bad":{"value":1,"ts":"not-a-time"}}}\n' >"$TMP_DIR/pulse-stats.json"
"$HELPER" --log-dir "$TMP_DIR" --repo-path "$PWD" --window 15m --json >"$json_output"
jq -e '.pulse_stats.availability == "malformed" and .pulse_stats.reason == "invalid-json-or-schema"' "$json_output" >/dev/null

printf '{"counters":{}} malformed-trailing-data\n' >"$TMP_DIR/pulse-stats.json"
PULSE_STATS_FILE="$TMP_DIR/pulse-stats.json" "$STATS_HELPER" increment dispatch_candidate_blocked_policy_gate
"$HELPER" --log-dir "$TMP_DIR" --repo-path "$PWD" --window 15m --json >"$json_output"
jq -e '.pulse_stats.availability == "available" and .policy_holds.availability == "observed"
  and .policy_holds.active_in_window == true and .policy_holds.count == 1
  and .policy_holds.last_observed_at != null' "$json_output" >/dev/null

rm -f "$TMP_DIR/pulse-stats.json"
"$HELPER" --log-dir "$TMP_DIR" --repo-path "$PWD" --window 15m --json >"$json_output"
jq -e '.pulse_stats.availability == "unavailable" and .pulse_stats.reason == "missing"
  and .policy_holds.availability == "unavailable" and .policy_holds.count == null' "$json_output" >/dev/null
python3 - "$HELPER" "${SCRIPT_DIR}/../pulse-current-state.py" <<'PY'
import pathlib
import sys
helper_source = pathlib.Path(sys.argv[1]).read_text()
implementation_source = pathlib.Path(sys.argv[2]).read_text()
assert 'pulse-current-state.py' in helper_source
assert 'from collections import Counter, defaultdict, deque' in implementation_source
assert 'readlines()[-limit:]' not in implementation_source
assert 'deque(handle, maxlen=limit)' in implementation_source
assert 'AIDEVOPS_ACTIVE_WORKER_PROCESSES' in helper_source
assert 'AIDEVOPS_ACTIVE_WORKER_PROCESSES' in implementation_source
assert 'def build_pre_launch_blockers' in implementation_source
assert 'def build_graphql_budget' in implementation_source
assert 'def build_current_state_guardrails' in implementation_source
assert 'def build_objective_reconciliation' in implementation_source
assert 'def build_cycle_state' in implementation_source
assert 'def build_zero_worker_underutilization' in implementation_source
assert 'def build_permission_evidence' in implementation_source
assert 'def build_resource_recovery_evidence' in implementation_source
assert "graphql_budget_status = (" not in implementation_source
assert 'import subprocess' not in implementation_source
assert 'subprocess.check_output' not in implementation_source
PY

live_stage_dir="$TMP_DIR/live-stage"
mkdir -p "$live_stage_dir"
python3 - "$live_stage_dir" "$$" <<'PY'
import json, os, sys, time
root, owner_pid = sys.argv[1], sys.argv[2]
now = time.time()
iso = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(now))
open(os.path.join(root, 'dispatch-stages.tsv'), 'w').write(
    f'{iso}\t#9\towner/repo\tdedup.nmr_gate\t0\tstart\tslow-gate\tlive-cycle\t{owner_pid}\n'
)
json.dump({'cycle_state': {
    'schema': 'aidevops.pulse-cycle-state/v1', 'cycle_id': 'live-cycle',
    'phase': 'preflight', 'outcome': 'running', 'heartbeat_at': iso,
    'progress': {'last_at': None, 'kinds': [], 'consecutive_no_progress_cycles': 0},
    'blocker': {'kind': 'none', 'fingerprint': None, 'consecutive_same_cycles': 0},
}}, open(os.path.join(root, 'pulse-health.json'), 'w'))
PY
live_stage_json="$TMP_DIR/live-stage.json"
"$HELPER" --log-dir "$live_stage_dir" --repo-path "$PWD" --window 15m --json >"$live_stage_json"
jq -e '.dispatch_stage_events == 0 and .dispatch_stage_timing_ms == {}' "$live_stage_json" >/dev/null
jq -e '.dispatch_stage_executions[0].classification == "in_flight" and .dispatch_stage_executions[0].age_seconds >= 0 and .dispatch_stage_executions[0].next_diagnostic_action == "recheck_owner_and_matching_completion_within_60s"' "$live_stage_json" >/dev/null

missing_dir="$TMP_DIR/missing-cycle-state"
mkdir -p "$missing_dir"
missing_json="$TMP_DIR/missing-cycle-state.json"
"$HELPER" --log-dir "$missing_dir" --repo-path "$PWD" --window 15m --json >"$missing_json"
jq -e '.cycle_state.availability == "unavailable"' "$missing_json" >/dev/null
jq -e '.rest_admission.availability == "observed" and .rest_admission.evidence_state == "unknown"
  and .rest_admission.transport.state == "available"' "$missing_json" >/dev/null
jq -e '.zero_worker_underutilization.github_read_complete == null and .zero_worker_underutilization.github_read_status == "unknown"' "$missing_json" >/dev/null

jq '.cycle_state.heartbeat_at = ((now - 1800) | todateiso8601)' \
	"$TMP_DIR/pulse-health.json" >"$missing_dir/pulse-health.json"
"$HELPER" --log-dir "$missing_dir" --repo-path "$PWD" --window 15m --json >"$missing_json"
jq -e '.cycle_state.availability == "stale" and .cycle_state.heartbeat_age_seconds >= 1800
  and .cycle_state.freshness_window_seconds == 900
  and .zero_worker_underutilization.actionable == false' "$missing_json" >/dev/null
jq '.cycle_state.heartbeat_at = ((now + 3600) | todateiso8601)' \
	"$TMP_DIR/pulse-health.json" >"$missing_dir/pulse-health.json"
"$HELPER" --log-dir "$missing_dir" --repo-path "$PWD" --window 15m --json >"$missing_json"
jq -e '.cycle_state.availability == "unavailable" and .cycle_state.reason == "future-heartbeat"' "$missing_json" >/dev/null

upstream_mismatch_dir="$TMP_DIR/upstream-mismatch"
mkdir -p "$upstream_mismatch_dir"
printf 'ERROR Refusing reconciliation: HEAD is not exact origin/main SHA private-sha\n' >"$upstream_mismatch_dir/pulse-wrapper.log"
upstream_mismatch_json="$TMP_DIR/upstream-mismatch.json"
"$HELPER" --log-dir "$upstream_mismatch_dir" --repo-path "$PWD" --window 15m --json >"$upstream_mismatch_json"
jq -e '.canonical_reconciliation.refusal_count == 1' "$upstream_mismatch_json" >/dev/null
jq -e '.canonical_reconciliation.classification == "upstream_or_default_branch_mismatch"' "$upstream_mismatch_json" >/dev/null
jq -e '.canonical_reconciliation.canonical_recovery_advisory_observed == false' "$upstream_mismatch_json" >/dev/null

printf '{malformed\n' >"$missing_dir/pulse-health.json"
malformed_health_json="$TMP_DIR/malformed-health-state.json"
"$HELPER" --log-dir "$missing_dir" --repo-path "$PWD" --window 15m --json >"$malformed_health_json"
jq -e '.cycle_state.availability == "malformed" and .cycle_state.reason == "health-json"' \
	"$malformed_health_json" >/dev/null

printf '{"cycle_state":{"schema":"wrong"}}\n' >"$missing_dir/pulse-health.json"
malformed_cycle_json="$TMP_DIR/malformed-cycle-state.json"
"$HELPER" --log-dir "$missing_dir" --repo-path "$PWD" --window 15m --json >"$malformed_cycle_json"
jq -e '.cycle_state.availability == "malformed" and .cycle_state.reason == "cycle-state-contract"' \
	"$malformed_cycle_json" >/dev/null

jq '.cycle_state.blocker = {
	kind: "review-gate",
	fingerprint: "cksum:123",
	consecutive_same_cycles: 1
}' "$TMP_DIR/pulse-health.json" >"$missing_dir/pulse-health.json"
inconsistent_cycle_json="$TMP_DIR/inconsistent-cycle-state.json"
"$HELPER" --log-dir "$missing_dir" --repo-path "$PWD" --window 15m --json >"$inconsistent_cycle_json"
jq -e '.cycle_state.availability == "malformed" and .cycle_state.reason == "cycle-state-contract"' \
	"$inconsistent_cycle_json" >/dev/null

zero_dir="$TMP_DIR/zero-worker"
mkdir -p "$zero_dir"
python3 - "$zero_dir" <<'PY'
import json, os, sys, time
root = sys.argv[1]
now = time.time()
iso = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(now))
json.dump({
    'counters': {
        'dispatch_candidate_failed_reason_missing_auto_dispatch_label': [now],
        'dispatch_candidate_failed_reason_blocked_by_dependency': [now],
        'dispatch_candidate_failed_reason_dedup_active_claim': [now],
        'dispatch_candidate_failed_reason_admission_validation': [now],
        'dispatch_candidate_failed_reason_candidate_enumeration_unavailable': [now],
    },
    'gauges': {'pulse_dispatch_guardrail_available_slots': {'value': 2, 'ts': now}},
}, open(os.path.join(root, 'pulse-stats.json'), 'w'))
json.dump({'cycle_state': {
    'schema': 'aidevops.pulse-cycle-state/v1', 'cycle_id': 'zero-1',
    'phase': 'completed', 'outcome': 'idle', 'heartbeat_at': iso,
    'progress': {'last_at': None, 'kinds': [], 'consecutive_no_progress_cycles': 5},
    'blocker': {'kind': 'none', 'fingerprint': None, 'consecutive_same_cycles': 0},
}}, open(os.path.join(root, 'pulse-health.json'), 'w'))
PY
zero_json="$TMP_DIR/zero-worker.json"
AIDEVOPS_ACTIVE_WORKER_PROCESSES_OVERRIDE=0 AIDEVOPS_ZERO_WORKER_MIN_CYCLES=3 \
	"$HELPER" --log-dir "$zero_dir" --repo-path "$PWD" --window 15m --json >"$zero_json"
jq -e '.zero_worker_underutilization.actionable == true' "$zero_json" >/dev/null
jq -e '.zero_worker_underutilization.github_read_complete == false' "$zero_json" >/dev/null
jq -e '.zero_worker_underutilization.classifications == {"admission_failure":1,"assignment_ownership":1,"dependency_state":1,"github_read_incomplete":1,"queue_labels":1}' "$zero_json" >/dev/null

instrument_log="$TMP_DIR/instrument.tsv"
(
	export AIDEVOPS_DISPATCH_STAGES_LOG="$instrument_log"
	# shellcheck source=../dispatch-stage-instrument.sh
	source "${SCRIPT_DIR}/../dispatch-stage-instrument.sh"
	same_start=$(_ds_now_ns)
	outer_attempt=""
	inner_attempt=""
	_ds_stage_start 10 owner/repo nested_gate "$same_start" outer_attempt
	_ds_stage_start 10 owner/repo nested_gate "$same_start" inner_attempt
	_ds_record 10 owner/repo nested_gate "$same_start" "$inner_attempt"
	_ds_record 10 owner/repo nested_gate "$same_start" "$inner_attempt"
	_ds_record 10 owner/repo nested_gate "$same_start" "$outer_attempt"
)
python3 - "$instrument_log" <<'PY'
import sys
rows = [line.rstrip('\n').split('\t') for line in open(sys.argv[1], encoding='utf-8')]
starts = [row for row in rows if row[5] == 'start']
completions = [row for row in rows if row[5] == 'complete']
assert len(starts) == 2 and len(completions) == 2
assert len({row[6] for row in starts}) == 2
assert {row[6] for row in starts} == {row[6] for row in completions}
PY

runtime_repo="$TMP_DIR/runtime-freshness-repo"
git init -q -b main "$runtime_repo"
git -C "$runtime_repo" config user.email test@example.invalid
git -C "$runtime_repo" config user.name "Pulse freshness test"
printf 'runtime baseline\n' >"$runtime_repo/runtime-input.sh"
git -C "$runtime_repo" add runtime-input.sh
git -C "$runtime_repo" commit -q -m "runtime baseline"
deployed_sha=$(git -C "$runtime_repo" rev-parse HEAD)
printf 'planning metadata\n' >"$runtime_repo/TODO.md"
git -C "$runtime_repo" add TODO.md
git -C "$runtime_repo" commit -q -m "planning only"
mkdir -p "$TMP_DIR/runtime-agents"
printf 'git_sha=%s\n' "$deployed_sha" >"$TMP_DIR/runtime-agents/.bundle-manifest"
equivalent_json="$TMP_DIR/runtime-equivalent.json"
AIDEVOPS_RUNTIME_AGENTS_PATH="$TMP_DIR/runtime-agents" \
	AIDEVOPS_ACTIVE_RUNTIME_MANIFEST_FILE="$TMP_DIR/no-active-manifest" \
	AIDEVOPS_DEPLOYED_SHA_FILE="$TMP_DIR/no-deployed-stamp" \
	AIDEVOPS_RUNTIME_UPSTREAM_REF=HEAD \
	"$HELPER" --log-dir "$TMP_DIR" --repo-path "$runtime_repo" --window 15m --json >"$equivalent_json"
jq -e --arg deployed "$deployed_sha" '.runtime_freshness.status == "current" and .runtime_freshness.stale == false and .runtime_freshness.deployed_sha == $deployed' "$equivalent_json" >/dev/null

mkdir -p "$runtime_repo/.agents/configs"
printf 'prospecting dependency change\n' >"$runtime_repo/.agents/configs/prospecting-requirements.txt"
git -C "$runtime_repo" add .agents/configs/prospecting-requirements.txt
git -C "$runtime_repo" commit -q -m "prospecting dependencies only"
non_runtime_json="$TMP_DIR/runtime-non-runtime-drift.json"
for baseline_sha in "$deployed_sha" "$(git -C "$runtime_repo" rev-parse HEAD^)"; do
	# Cover both combined TODO/config drift and a config-only commit.
	printf 'git_sha=%s\n' "$baseline_sha" >"$TMP_DIR/runtime-agents/.bundle-manifest"
	AIDEVOPS_RUNTIME_AGENTS_PATH="$TMP_DIR/runtime-agents" \
		AIDEVOPS_ACTIVE_RUNTIME_MANIFEST_FILE="$TMP_DIR/no-active-manifest" \
		AIDEVOPS_DEPLOYED_SHA_FILE="$TMP_DIR/no-deployed-stamp" \
		AIDEVOPS_RUNTIME_UPSTREAM_REF=HEAD \
		"$HELPER" --log-dir "$TMP_DIR" --repo-path "$runtime_repo" --window 15m --json >"$non_runtime_json"
	jq -e '.runtime_freshness.status == "current" and .runtime_freshness.stale == false' "$non_runtime_json" >/dev/null
done
printf 'git_sha=%s\n' "$deployed_sha" >"$TMP_DIR/runtime-agents/.bundle-manifest"

printf 'runtime change\n' >>"$runtime_repo/runtime-input.sh"
git -C "$runtime_repo" add runtime-input.sh
git -C "$runtime_repo" commit -q -m "runtime change"
stale_runtime_json="$TMP_DIR/runtime-stale.json"
AIDEVOPS_RUNTIME_AGENTS_PATH="$TMP_DIR/runtime-agents" \
	AIDEVOPS_ACTIVE_RUNTIME_MANIFEST_FILE="$TMP_DIR/no-active-manifest" \
	AIDEVOPS_DEPLOYED_SHA_FILE="$TMP_DIR/no-deployed-stamp" \
	AIDEVOPS_RUNTIME_UPSTREAM_REF=HEAD \
	"$HELPER" --log-dir "$TMP_DIR" --repo-path "$runtime_repo" --window 15m --json >"$stale_runtime_json"
jq -e '.runtime_freshness.status == "deployed_behind_canonical" and .runtime_freshness.stale == true' "$stale_runtime_json" >/dev/null

mkdir -p "$runtime_repo/.agents/scripts" "$runtime_repo/.agents/prompts"
for runtime_path in .agents/scripts/pulse.sh .agents/prompts/worker.md .agents/configs/pulse.conf .agents/AGENTS.md setup.sh; do
	# Start each check from a current deployment to prove this path alone is stale.
	printf 'git_sha=%s\n' "$(git -C "$runtime_repo" rev-parse HEAD)" >"$TMP_DIR/runtime-agents/.bundle-manifest"
	printf 'runtime change\n' >"$runtime_repo/$runtime_path"
	git -C "$runtime_repo" add "$runtime_path"
	git -C "$runtime_repo" commit -q -m "change $runtime_path"
	AIDEVOPS_RUNTIME_AGENTS_PATH="$TMP_DIR/runtime-agents" \
		AIDEVOPS_ACTIVE_RUNTIME_MANIFEST_FILE="$TMP_DIR/no-active-manifest" \
		AIDEVOPS_DEPLOYED_SHA_FILE="$TMP_DIR/no-deployed-stamp" \
		AIDEVOPS_RUNTIME_UPSTREAM_REF=HEAD \
		"$HELPER" --log-dir "$TMP_DIR" --repo-path "$runtime_repo" --window 15m --json >"$stale_runtime_json"
	jq -e '.runtime_freshness.status == "deployed_behind_canonical" and .runtime_freshness.stale == true' "$stale_runtime_json" >/dev/null
done

printf 'PASS pulse-current-state-helper\n'
