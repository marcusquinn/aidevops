#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-pulse-check-helper.sh — offline tests for pulse-check-helper.sh.

set -u

if [[ -t 1 ]]; then
	TEST_GREEN=$'\033[0;32m'
	TEST_RED=$'\033[0;31m'
	TEST_BLUE=$'\033[0;34m'
	TEST_NC=$'\033[0m'
else
	TEST_GREEN="" TEST_RED="" TEST_BLUE="" TEST_NC=""
fi

TESTS_RUN=0
TESTS_FAILED=0

assert_contains() {
	local label="$1"
	local needle="$2"
	local haystack="$3"
	TESTS_RUN=$((TESTS_RUN + 1))
	if printf '%s' "$haystack" | grep -qF -- "$needle" 2>/dev/null; then
		printf '%sPASS%s: %s\n' "$TEST_GREEN" "$TEST_NC" "$label"
	else
		TESTS_FAILED=$((TESTS_FAILED + 1))
		printf '%sFAIL%s: %s\n' "$TEST_RED" "$TEST_NC" "$label"
		printf '  expected to find: %s\n' "$needle"
	fi
	return 0
}

assert_not_contains() {
	local label="$1"
	local needle="$2"
	local haystack="$3"
	TESTS_RUN=$((TESTS_RUN + 1))
	if printf '%s' "$haystack" | grep -qF -- "$needle" 2>/dev/null; then
		TESTS_FAILED=$((TESTS_FAILED + 1))
		printf '%sFAIL%s: %s\n' "$TEST_RED" "$TEST_NC" "$label"
		printf '  did not expect to find: %s\n' "$needle"
	else
		printf '%sPASS%s: %s\n' "$TEST_GREEN" "$TEST_NC" "$label"
	fi
	return 0
}

assert_eq() {
	local label="$1"
	local expected="$2"
	local actual="$3"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$expected" == "$actual" ]]; then
		printf '%sPASS%s: %s\n' "$TEST_GREEN" "$TEST_NC" "$label"
	else
		TESTS_FAILED=$((TESTS_FAILED + 1))
		printf '%sFAIL%s: %s\n' "$TEST_RED" "$TEST_NC" "$label"
		printf '  expected: %s\n  actual:   %s\n' "$expected" "$actual"
	fi
	return 0
}

assert_precedes() {
	local label="$1"
	local first="$2"
	local second="$3"
	local haystack="$4"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$haystack" == *"$first"*"$second"* ]]; then
		printf '%sPASS%s: %s\n' "$TEST_GREEN" "$TEST_NC" "$label"
	else
		TESTS_FAILED=$((TESTS_FAILED + 1))
		printf '%sFAIL%s: %s\n' "$TEST_RED" "$TEST_NC" "$label"
		printf '  expected %s before %s\n' "$first" "$second"
	fi
	return 0
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="${SCRIPT_DIR}/pulse-check-helper.sh"
CORE_ROUTINES="${SCRIPT_DIR}/routines/core-routines.sh"

if [[ ! -x "$HELPER" ]]; then
	printf '%sFATAL%s: helper not executable: %s\n' "$TEST_RED" "$TEST_NC" "$HELPER"
	exit 1
fi

TEST_ROOT="$(mktemp -d -t pulse-check-test-XXXXXX)"
BIN_DIR="${TEST_ROOT}/bin"
FRAMEWORK_REPO="${TEST_ROOT}/framework-repo"
mkdir -p "$BIN_DIR" "$FRAMEWORK_REPO"
git -C "$FRAMEWORK_REPO" init -q
git -C "$FRAMEWORK_REPO" remote add origin git@github.com:fork-owner/aidevops.git

cleanup() {
	rm -rf "$TEST_ROOT"
	return 0
}
trap cleanup EXIT

cat >"${TEST_ROOT}/repos.json" <<'JSON'
{
  "initialized_repos": [
    {"slug": "private/repo-one", "pulse": true, "local_only": false},
    {"slug": "public/repo-two", "pulse": true, "local_only": false},
    {"slug": "ignored/local", "pulse": true, "local_only": true}
  ]
}
JSON

cat >"${TEST_ROOT}/current-state.sh" <<'SH'
#!/usr/bin/env bash
cat <<'JSON'
{
  "dispatch_alive": true,
  "dispatch_stage_events": 12,
  "active_worker_processes": 0,
  "current_state_guardrails": {"available_slots_last": 6},
  "pulse_gauges": {"dispatch_capacity_final_max_workers": 6},
  "worker_outcomes": {"spawned": 4},
  "policy_holds": {"availability": "observed", "active_in_window": true, "count": 1, "last_observed_at": 1, "source": "pulse-stats", "window_seconds": 900},
  "worker_terminal_events": 0,
  "active_claim_state": {"active_workers": 0, "classification_counts": {"zero_worker_infrastructure_hold": 1}, "zero_worker_actionable": true, "live_owner_count": 0, "durable_launch_count": 0},
  "zero_worker_underutilization": {"actionable": true, "consecutive_no_progress_cycles": 3, "minimum_cycles": 3},
  "canonical_reconciliation": {"refusal_count": 2, "classification": "dirty_or_uncommitted", "canonical_recovery_advisory_observed": true},
  "graphql_budget_status": "OK fixture"
}
JSON
SH
chmod +x "${TEST_ROOT}/current-state.sh"

cat >"${TEST_ROOT}/worker-activity.sh" <<'SH'
#!/usr/bin/env bash
cmd="${1:-}"
shift || true
if [[ " $* " == *" --pr-check "* ]]; then
  printf '%s\n' '{"delivery_stages":{"delivered_successes":30,"pr_merged":30,"check_state":"ok"}}'
  exit 0
fi
if [[ "$cmd" == "providers" ]]; then
  cat <<'JSON'
{"provider_diagnostics":{"provider_model_usage":[],"recent_events":[],"account_pool":[{"provider":"openai","total":1,"available":1,"capacity_slots":24,"active_idle":1,"rate_limited":0,"auth_errors":0}]}}
JSON
  exit 0
fi
if [[ "${PULSE_CHECK_HANDOFF_FAILURE_FIXTURE:-}" == deferred* ]]; then
  jq -n --arg mode "$PULSE_CHECK_HANDOFF_FAILURE_FIXTURE" '
    {window:{since:"24h"}, metrics:{failure_families:[{
      fingerprint:"ff-v1:launch-failure", family:"launch-failure", count:12,
      distinct_sessions:12, first_ts:1, last_ts:2, confidence:"high",
      recovery_outcome:"recurring", launch_failure_cause:"verification_deferred",
      kill_reason:"natural", results:{verification_deferred:12},
      failed_effective_outcomes:(if $mode == "deferred-failed" then 1 else 0 end),
      examples:[range(3) | {result:"verification_deferred",exit_code:0}]
    }]}}'
  exit 0
fi
if [[ "${PULSE_CHECK_HANDOFF_FAILURE_FIXTURE:-}" == "yes" ]]; then
  cat <<'JSON'
{"window":{"since":"24h"},"metrics":{"total":20,"terminal_session_total":20,"runtime_handoffs":17,"succeeded":null,"result_counts":{"success":5,"post_pr_handoff":12,"blocked":3},"diagnostic_focus":{},"timing_ms":{"samples":20,"avg":1000,"max":2000},"recent_examples":[],"failure_groups":[],"failure_families":[{"fingerprint":"ff-v1:launch-failure","family":"launch-failure","count":12,"distinct_sessions":12,"first_ts":1,"last_ts":2,"confidence":"high","recovery_outcome":"recurring","results":{"post_pr_handoff":12},"failed_effective_outcomes":0,"examples":[{"result":"post_pr_handoff","exit_code":0}]}]},"pulse_stats":{},"delivery_stages":{"pr_opened":null,"pr_merged":null,"issue_solved":null,"delivered_successes":null,"check_state":"skipped"}}
JSON
  exit 0
fi
if [[ -n "${PULSE_CHECK_PREMATURE_EXIT_FIXTURE:-}" ]]; then
  jq -n --arg mode "$PULSE_CHECK_PREMATURE_EXIT_FIXTURE" --arg args " $* " '
    (if ($args | contains(" --since 1h ")) then
      (if $mode == "recovered" then 0 elif $mode == "below-threshold" then 1 else 4 end)
    else 12 end) as $count
    | {window:{since:"24h"}, metrics:{failure_families:[
      {fingerprint:"ff-v1:premature-exit", family:"premature-exit", count:$count,
       distinct_sessions:(if $mode == "single-session" then 1 else $count end),
       confidence:"high", first_ts:1, last_ts:2,
       launch_failure_cause:"model_stopped_before_completion", kill_reason:"natural",
       next_action:"resume_session_with_completion_contract", recovery_outcome:"recurring",
       results:{premature_exit:$count}, examples:[{result:"premature_exit",exit_code:1}]}
    ] | map(select(.count > 0))}}'
  exit 0
fi
if [[ -n "${PULSE_CHECK_WATCHDOG_FIXTURE:-}" ]]; then
  # Canonical worker-activity family shape: identical result/exit routing,
  # but liveness-backed cap kills have their own cause and fingerprint.
  jq -n --arg mode "$PULSE_CHECK_WATCHDOG_FIXTURE" --arg args " $* " '
    {window:{since:"24h"}, metrics:{failure_families:[
      {fingerprint:"ff-v1:watchdog-stall", family:"watchdog-stall", count:4,
       distinct_sessions:4, confidence:"high", first_ts:1, last_ts:2,
       launch_failure_cause:"stall_hard_killed", kill_reason:"hard_kill_stall",
       next_action:"redispatch_worker", recovery_outcome:"recurring",
       results:{watchdog_stall_killed:4}, examples:[{result:"watchdog_stall_killed",exit_code:79}]},
      {fingerprint:"ff-v1:elapsed-cap-active", family:"elapsed-cap-active", count:4,
       distinct_sessions:4, confidence:"high", first_ts:1, last_ts:2,
       launch_failure_cause:"elapsed_cap_while_active", kill_reason:"hard_kill_cap_active",
       next_action:"redispatch_worker", recovery_outcome:"recurring",
       results:{watchdog_stall_killed:4}, examples:[{result:"watchdog_stall_killed",exit_code:79}]}
    ] | if $mode == "recovered" and ($args | contains(" --since 1h ")) then [] else . end}}'
  exit 0
fi
if [[ "${PULSE_CHECK_BLOCKER_FIXTURE:-}" == "retained" ]]; then
  cat <<'JSON'
{"window":{"since":"7d"},"metrics":{"total":0,"terminal_session_total":0,"runtime_handoffs":0,"succeeded":null,"result_counts":{},"diagnostic_focus":{},"timing_ms":{"samples":0,"avg":0,"max":0},"recent_examples":[],"failure_groups":[],"failure_families":[]},"pulse_stats":{},"progress_blockers":{"scope":"global","event_total":13,"active_total":0,"retained_unverified_total":13,"retained_supervisor_permission_total":12,"active_blockers":[],"retained_unverified":[{"reason":"permission_required","source":"opencode-permission-broker","session_key":"supervisor-pulse","repo_slug":"private/repo-one","detail":"/private/path"},{"reason":"permission_required","source":"opencode-permission-broker","session_key":"supervisor-pulse-retry","repo_slug":"private/repo-two","detail":"private title"},{"reason":"permission_required","source":"opencode-permission-broker","session_key":"manual-cli","repo_slug":"private/repo-three"}]},"delivery_stages":{"pr_opened":null,"pr_merged":null,"issue_solved":null,"delivered_successes":null,"check_state":"skipped"}}
JSON
  exit 0
fi
since="24h"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --since) since="${2:-24h}"; shift 2 ;;
    *) shift ;;
  esac
done
if [[ "$since" == "1h" ]]; then
  cat <<'JSON'
{"window":{"since":"1h"},"metrics":{"total":0,"runtime_handoffs":0,"succeeded":null,"result_counts":{},"diagnostic_focus":{},"timing_ms":{"samples":0,"avg":0,"max":0},"recent_examples":[{"repo_slug":"private/repo-one"}],"failure_groups":[],"failure_families":[]},"pulse_stats":{},"delivery_stages":{"pr_opened":null,"pr_merged":null,"issue_solved":null,"delivered_successes":null,"check_state":"skipped"}}
JSON
else
  cat <<'JSON'
{"window":{"since":"24h"},"metrics":{"total":20,"terminal_session_total":10,"runtime_handoffs":9,"succeeded":null,"result_counts":{"success":9,"blocked":1},"diagnostic_focus":{},"timing_ms":{"samples":10,"avg":1000,"max":2000},"recent_examples":[{"repo_slug":"private/repo-one"}],"failure_groups":[],"failure_families":[]},"pulse_stats":{},"delivery_stages":{"pr_opened":null,"pr_merged":null,"issue_solved":null,"delivered_successes":null,"check_state":"skipped"}}
JSON
fi
SH
chmod +x "${TEST_ROOT}/worker-activity.sh"

cat >"${TEST_ROOT}/runner-health.sh" <<'SH'
#!/usr/bin/env bash
cat <<'JSON'
{"finding":"HEALTHY"}
JSON
SH
chmod +x "${TEST_ROOT}/runner-health.sh"

cat >"${TEST_ROOT}/pulse-diagnose.sh" <<'SH'
#!/usr/bin/env bash
if [[ "${PULSE_CHECK_SECONDARY_COOLDOWN_FIXTURE:-}" == "active" ]]; then
  cat <<'JSON'
{"graphql_circuit_breaker_trips":0,"reserve_mode_cycles":0,"deferred_optional_stages":1,"secondary_cooldown_state":"active=yes expires_in_s=240 reason=secondary-rate-limit endpoint_family=issues body=secondary recent_secondary_5m=3 cooldown_events=1","cadence_api_risk":"risk=secondary-cooldown"}
JSON
  exit 0
fi
cat <<'JSON'
{"graphql_circuit_breaker_trips":0,"reserve_mode_cycles":0,"deferred_optional_stages":0,"secondary_cooldown_state":"active=no","cadence_api_risk":"risk=ok"}
JSON
SH
chmod +x "${TEST_ROOT}/pulse-diagnose.sh"

cat >"${BIN_DIR}/gh" <<'SH'
#!/usr/bin/env bash
if [[ -n "${PULSE_CHECK_GH_CALL_LOG:-}" ]]; then
  printf '%s\n' "$*" >>"$PULSE_CHECK_GH_CALL_LOG"
fi
if [[ " $* " == *" repo view "* ]]; then
  printf 'owner/aidevops\n'
  exit 0
fi
if [[ " $* " == *" api user "* ]]; then
  if [[ "${PULSE_CHECK_PERMISSION_FIXTURE:-write}" == "unknown-user" ]]; then
    printf '\n'
  else
    printf 'fixture-user\n'
  fi
  exit 0
fi
if [[ " $* " == *" api -i /repos/"*"/collaborators/fixture-user/permission "* || " $* " == *" api -i repos/"*"/collaborators/fixture-user/permission "* ]]; then
  if [[ "${PULSE_CHECK_PERMISSION_FIXTURE:-write}" == "lookup-failure" ]]; then
    printf 'simulated permission lookup failure\n' >&2
    exit 1
  fi
  printf 'HTTP/2 200\n\n{"permission":"%s"}\n' "${PULSE_CHECK_PERMISSION_FIXTURE:-write}"
  exit 0
fi
if [[ " $* " == *" api graphql "* ]]; then
  if [[ "${PULSE_CHECK_QUEUE_FIXTURE:-}" == "slow-dependency-scan" ]]; then
    sleep 5
  fi
  if [[ "${PULSE_CHECK_QUEUE_FIXTURE:-}" == "dependency-scan-error" ]]; then
    printf 'simulated dependency lookup failure\n' >&2
    exit 1
  fi
  printf '%s\n' '{"data":{"repository":{"issue":{"blockedBy":{"nodes":[],"pageInfo":{"hasNextPage":false}}}}}}'
  exit 0
fi
if [[ " $* " == *" api "*"/labels?per_page=100"* ]]; then
  printf '%s\n' "${PULSE_CHECK_EXISTING_LABELS_JSON:-[]}"
  exit "${PULSE_CHECK_LABEL_LIST_EXIT:-0}"
fi
if [[ " $* " == *" api repos/"*"/contents/.agents/scripts/"* ]]; then
  if [[ " $* " == *"repos/owner/aidevops/contents/"* || " $* " == *"repos/fork-owner/aidevops/contents/"* ]]; then
    printf 'file\n'
    exit 0
  fi
  printf 'not found\n' >&2
  exit 1
fi
if [[ " $* " == *" label create "* ]]; then
  label_name="${3:-}"
  printf 'label-create=%s\n' "$label_name" >>"${PULSE_CHECK_CAPTURE}"
  if [[ "$label_name" == "${PULSE_CHECK_FAIL_LABEL:-}" ]]; then
    printf 'simulated label creation failure\n' >&2
    exit 1
  fi
  exit 0
fi
if [[ " $* " == *" --search "* ]]; then
  printf '[]\n'
  exit 0
fi
if [[ "${PULSE_CHECK_QUEUE_FIXTURE:-}" == "scan-error" && " $* " == *"public/repo-two"* ]]; then
  printf 'simulated queue scan failure\n' >&2
  exit 1
fi
if [[ "${PULSE_CHECK_QUEUE_FIXTURE:-}" == "malformed" ]]; then
  if [[ " $* " == *"private/repo-one"* ]]; then
    cat <<'JSON'
[
  {"number":21,"title":"private malformed one","updatedAt":"2000-01-01T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"}]},
  {"number":22,"title":"private malformed two","updatedAt":"2000-01-01T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"}]},
  {"number":23,"title":"private malformed three","updatedAt":"2000-01-01T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"}]}
]
JSON
  else
    printf '[]\n'
  fi
  exit 0
fi
if [[ "${PULSE_CHECK_QUEUE_FIXTURE:-}" == "persistent-dashboard" ]]; then
  if [[ " $* " == *"private/repo-one"* ]]; then
    cat <<'JSON'
[
  {"number":31,"title":"private quality dashboard","updatedAt":"2000-01-01T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"tier:standard"},{"name":"persistent"},{"name":"quality-review"},{"name":"source:quality-sweep"}]}
]
JSON
  else
    printf '[]\n'
  fi
  exit 0
fi
if [[ "${PULSE_CHECK_QUEUE_FIXTURE:-}" == "held-and-nontask" ]]; then
  if [[ " $* " == *"private/repo-one"* ]]; then
    cat <<'JSON'
[
  {"number":41,"title":"private routine tracker","updatedAt":"2000-01-01T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"tier:standard"},{"name":"routine-tracking"}]},
  {"number":42,"title":"private needs creds","updatedAt":"2000-01-01T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"tier:thinking"},{"name":"needs-credentials"}]},
  {"number":43,"title":"private needs input","updatedAt":"2000-01-01T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"tier:standard"},{"name":"needs-maintainer-input"}]},
  {"number":44,"title":"private dated review hold","updatedAt":"2000-01-01T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"tier:standard"},{"name":"review:2026-12-31"}]}
]
JSON
  else
    printf '[]\n'
  fi
  exit 0
fi
if [[ "${PULSE_CHECK_QUEUE_FIXTURE:-}" == "shortfall" || "${PULSE_CHECK_QUEUE_FIXTURE:-}" == "scan-error" || "${PULSE_CHECK_QUEUE_FIXTURE:-}" == "truncation" || "${PULSE_CHECK_QUEUE_FIXTURE:-}" == "dependency-scan-error" ]]; then
  if [[ " $* " == *"private/repo-one"* ]]; then
    cat <<'JSON'
[
  {"number":11,"title":"private eligible","createdAt":"2000-01-01T00:00:00Z","updatedAt":"2000-01-01T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"tier:standard"}]},
  {"number":12,"title":"private assigned","createdAt":"2000-01-01T00:00:00Z","updatedAt":"2000-01-01T00:00:00Z","assignees":[{"login":"worker"}],"labels":[{"name":"auto-dispatch"},{"name":"status:queued"},{"name":"tier:standard"}]},
  {"number":13,"title":"private nmr","createdAt":"2000-01-01T00:00:00Z","updatedAt":"2000-01-01T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"tier:thinking"},{"name":"needs-maintainer-review"}]},
  {"number":14,"title":"private malformed","createdAt":"2000-01-01T00:00:00Z","updatedAt":"2000-01-01T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"}]},
  {"number":15,"title":"private active review","createdAt":"2000-01-01T00:00:00Z","updatedAt":"2000-01-01T00:00:00Z","assignees":[{"login":"owner"}],"labels":[{"name":"auto-dispatch"},{"name":"status:in-review"},{"name":"tier:standard"}]}
]
JSON
  else
    printf '[]\n'
  fi
  exit 0
fi
if [[ " $* " == *"private/repo-one"* ]]; then
  cat <<'JSON'
[
  {"number":1,"title":"secret one","updatedAt":"2000-01-01T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"tier:standard"}]},
  {"number":2,"title":"secret two","updatedAt":"2000-01-01T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"tier:standard"}]},
  {"number":3,"title":"secret three","updatedAt":"2000-01-01T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"tier:standard"}]},
  {"number":4,"title":"secret four","updatedAt":"2000-01-01T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"tier:standard"},{"name":"infrastructure"}]}
]
JSON
  exit 0
fi
cat <<'JSON'
[
  {"number":5,"title":"public five","updatedAt":"2000-01-01T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"tier:standard"}]},
  {"number":6,"title":"public six","updatedAt":"2000-01-01T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"}]}
]
JSON
SH
chmod +x "${BIN_DIR}/gh"

cat >"${TEST_ROOT}/wrappers.sh" <<'SH'
#!/usr/bin/env bash
gh_create_issue() {
  local repo=""
  local title=""
  local body_file=""
  local labels=""
  while [[ $# -gt 0 ]]; do
    local arg="$1"
    case "$arg" in
      --repo) repo="${2:-}"; shift 2 ;;
      --title) title="${2:-}"; shift 2 ;;
      --body-file) body_file="${2:-}"; shift 2 ;;
      --label) labels="${2:-}"; shift 2 ;;
      *) shift ;;
    esac
  done
  printf 'repo=%s\ntitle=%s\nlabels=%s\nbody_file=%s\n' "$repo" "$title" "$labels" "$body_file" >>"${PULSE_CHECK_CAPTURE}"
  cp "$body_file" "${PULSE_CHECK_CAPTURE}.body"
  printf 'created-issue-1\n'
  return 0
}
SH

COMMON_ENV=(
	"PATH=${BIN_DIR}:$PATH"
	"PULSE_CHECK_REPOS_JSON=${TEST_ROOT}/repos.json"
	"PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state.sh"
	"PULSE_CHECK_WORKER_ACTIVITY_HELPER=${TEST_ROOT}/worker-activity.sh"
	"PULSE_CHECK_RUNNER_HEALTH_HELPER=${TEST_ROOT}/runner-health.sh"
	"PULSE_CHECK_PULSE_DIAGNOSE_HELPER=${TEST_ROOT}/pulse-diagnose.sh"
	"PULSE_CHECK_GH_WRAPPERS=${TEST_ROOT}/wrappers.sh"
	"PULSE_CHECK_CAPTURE=${TEST_ROOT}/capture.txt"
	"PULSE_CHECK_PULSE_HEALTH_FILE=${TEST_ROOT}/missing-pulse-health.json"
	"PULSE_CHECK_DETECTOR_STATUS_FILE=${TEST_ROOT}/detector-status.json"
	"AIDEVOPS_GH_TRANSPORT_STATE_DIR=${TEST_ROOT}/transport-state"
	"AIDEVOPS_GH_SECONDARY_COOLDOWN_FILE=${TEST_ROOT}/secondary-cooldown.json"
	"AIDEVOPS_GH_SECONDARY_COOLDOWN_EVENTS_FILE=${TEST_ROOT}/secondary-events.jsonl"
	"AIDEVOPS_GH_READ_RAMP_STATE_FILE=${TEST_ROOT}/read-ramp.state"
	"PULSE_CHECK_DISPATCH_HOLDS_DIR=${TEST_ROOT}/dispatch-holds"
	"PULSE_CHECK_FOOTPRINT_DEFERS_DIR=${TEST_ROOT}/footprint-defers"
	"PULSE_CHECK_NEGATIVE_CACHE_DIR=${TEST_ROOT}/negative-cache"
)

printf '%s=== pulse-check-helper.sh tests ===%s\n' "$TEST_BLUE" "$TEST_NC"

OUT=$(env "${COMMON_ENV[@]}" "$HELPER" report 2>&1)
assert_contains "text report shows empty local active capacity" "Local active worker processes: 0 / 6" "$OUT"
assert_contains "text report distinguishes eligible work" "Auto-dispatch queue: 5 available (4 label-eligible; launch admission not verified) / 6 open" "$OUT"
assert_contains "underfilled finding appears" "pulse-underfilled-auto-dispatch-queue" "$OUT"
assert_contains "launch accounting finding appears" "pulse-launch-accounting-gap" "$OUT"
assert_contains "canonical reconciliation finding appears" "pulse-canonical-reconciliation-stops" "$OUT"
assert_not_contains "text report omits private slug" "private/repo-one" "$OUT"
assert_not_contains "text report omits issue titles" "secret one" "$OUT"
assert_not_contains "text report omits canonical branch detail" "origin/develop" "$OUT"

# GH#38620: aggregate status, not raw provider stderr, drives diagnostics.
jq -n --argjson now "$(date +%s)" '{timestamp:$now,processed:10,classified:0,skipped_auth:10}' >"$TEST_ROOT/detector-status.json"
DETECTOR_OUT=$(env "${COMMON_ENV[@]}" "$HELPER" report 2>&1)
assert_contains "fully skipped detector appears in report" "fix-the-fixer-detector-auth-degraded" "$DETECTOR_OUT"
assert_contains "detector finding gives secure configuration action" "aidevops secret set ANTHROPIC_API_KEY" "$DETECTOR_OUT"
for detector_state in recovered stale malformed empty; do
	case "$detector_state" in
		recovered) jq -n --argjson now "$(date +%s)" '{timestamp:$now,processed:10,classified:10,skipped_auth:0}' >"$TEST_ROOT/detector-status.json" ;;
		stale) printf '%s\n' '{"timestamp":1,"processed":10,"classified":0,"skipped_auth":10}' >"$TEST_ROOT/detector-status.json" ;;
		malformed) printf 'partial JSON' >"$TEST_ROOT/detector-status.json" ;;
		empty) : >"$TEST_ROOT/detector-status.json" ;;
	esac
	DETECTOR_OUT=$(env "${COMMON_ENV[@]}" "$HELPER" json 2>&1)
	assert_eq "detector $detector_state status leaves report valid" "0" "$(jq '[.findings[] | select(.id == "fix-the-fixer-detector-auth-degraded")] | length' <<<"$DETECTOR_OUT")"
done
rm -f "$TEST_ROOT/detector-status.json"

mkdir -p "$TEST_ROOT/.aidevops/cache"
jq -n --argjson now "$(date +%s)" '{timestamp:$now,streak:3,deficit:100,top:"local_capacity_gate:5"}' >"$TEST_ROOT/.aidevops/cache/pulse-underfill.json"
UNDERFILL_OUT=$(env "${COMMON_ENV[@]}" "HOME=$TEST_ROOT" "$HELPER" report 2>&1)
assert_contains "health summary names sustained capacity blocker" '"top":"local_capacity_gate:5"' "$UNDERFILL_OUT"
UNDERFILL_JSON=$(env "${COMMON_ENV[@]}" "HOME=$TEST_ROOT" "$HELPER" json 2>&1)
assert_eq "health JSON preserves sustained attribution" "local_capacity_gate:5" "$(jq -r '.current_state.underfill_attribution.top' <<<"$UNDERFILL_JSON")"
jq '.timestamp = 1' "$TEST_ROOT/.aidevops/cache/pulse-underfill.json" >"$TEST_ROOT/.aidevops/cache/stale.json"
mv "$TEST_ROOT/.aidevops/cache/stale.json" "$TEST_ROOT/.aidevops/cache/pulse-underfill.json"
UNDERFILL_OUT=$(env "${COMMON_ENV[@]}" "HOME=$TEST_ROOT" "$HELPER" report 2>&1)
assert_not_contains "health summary ignores stale attribution" '"top":"local_capacity_gate:5"' "$UNDERFILL_OUT"

BLOCKER_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_BLOCKER_FIXTURE=retained" "$HELPER" report --since 7d 2>&1)
assert_contains "healthy idle report exposes retained supervisor blocker advisory" "retained-supervisor-permission-blockers" "$BLOCKER_OUT"
assert_contains "retained blocker report preserves healthy runner state" "Runner health: HEALTHY" "$BLOCKER_OUT"
assert_contains "retained blocker report shows zero local active workers" "Local active worker processes: 0 / 6" "$BLOCKER_OUT"
assert_contains "retained blocker report gives no-source worker count command" "worker-activity-helper.sh live-workers" "$BLOCKER_OUT"
assert_contains "retained blocker report gives audited reconciliation guidance" "worker-blocker-cli.mjs resolve-stale-supervisor-session" "$BLOCKER_OUT"
assert_not_contains "retained blocker report omits private blocker slug" "private/repo-one" "$BLOCKER_OUT"
assert_not_contains "retained blocker report omits private blocker path" "/private/path" "$BLOCKER_OUT"
BLOCKER_JSON=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_BLOCKER_FIXTURE=retained" "$HELPER" json --since 7d 2>&1)
assert_eq "json uses uncapped retained supervisor permission aggregate" "12" "$(printf '%s' "$BLOCKER_JSON" | jq -r '.summary.retained_supervisor_permission_blockers')"
assert_not_contains "retained blocker JSON omits private blocker title" "private title" "$BLOCKER_JSON"

JSON_OUT=$(env "${COMMON_ENV[@]}" "$HELPER" json 2>&1)
IDS=$(printf '%s' "$JSON_OUT" | jq -r '[.findings[].id] | sort | join(",")')
assert_eq "json finding IDs" "auto-dispatch-missing-tier-labels,pulse-canonical-reconciliation-stops,pulse-launch-accounting-gap,pulse-underfilled-auto-dispatch-queue" "$IDS"
JSON_PRIVATE_COUNT=$(printf '%s' "$JSON_OUT" | grep -c "private/repo-one" 2>/dev/null || true)
assert_eq "json output removes raw worker examples" "0" "$JSON_PRIVATE_COUNT"
ACTIVE_SOURCE=$(printf '%s' "$JSON_OUT" | jq -r '.summary.active_workers_source')
assert_eq "json uses process scan when available" "process_scan" "$ACTIVE_SOURCE"
HANDOFF_RATE=$(printf '%s' "$JSON_OUT" | jq -r '.summary.historical_runtime_handoff_rate')
assert_eq "json runtime handoff rate uses terminal session denominator" "90" "$HANDOFF_RATE"
SUCCESS_RATE=$(printf '%s' "$JSON_OUT" | jq -r '.summary.historical_success_rate')
assert_eq "json delivered success rate is unknown without GitHub delivery check" "null" "$SUCCESS_RATE"
DELIVERY_JSON=$(env "${COMMON_ENV[@]}" "$HELPER" json --verify-delivery 2>&1)
assert_eq "explicit delivery verification exposes observed GitHub deliveries" "30" "$(printf '%s' "$DELIVERY_JSON" | jq -r '.summary.historical_worker_delivered_successes')"
assert_eq "independent delivery counts never create a 300 percent attempt success rate" "null" "$(printf '%s' "$DELIVERY_JSON" | jq -r '.summary.historical_delivery_success_rate')"
assert_eq "delivery verification retains local terminal handoff denominator" "90" "$(printf '%s' "$DELIVERY_JSON" | jq -r '.summary.historical_runtime_handoff_rate')"
assert_eq "delivery collection records verified state" "ok" "$(printf '%s' "$DELIVERY_JSON" | jq -r '.collection.delivery.state')"

cat >"${TEST_ROOT}/slow-current.sh" <<'SH'
#!/usr/bin/env bash
sleep "${PULSE_CHECK_FIXTURE_DELAY:-10}"
printf '{}\n'
SH
chmod +x "${TEST_ROOT}/slow-current.sh"
bounded_start="$SECONDS"
BOUNDED_JSON=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/slow-current.sh" "$HELPER" json --budget 2 2>&1)
assert_eq "slow collector returns a timed-out evidence record" "timed_out" "$(printf '%s' "$BOUNDED_JSON" | jq -r '.collection.current.state')"
assert_eq "timed-out collector does not invent active worker count" "null" "$(printf '%s' "$BOUNDED_JSON" | jq -r '.summary.active_workers')"
assert_eq "overall report deadline returns before the slow child completes" "true" "$([[ $((SECONDS - bounded_start)) -lt 9 ]] && printf true || printf false)"
assert_eq "uncollected queue is explicitly unavailable" "queue_collection_unavailable" "$(printf '%s' "$BOUNDED_JSON" | jq -r '.summary.auto_dispatch_scan_state')"
assert_eq "missing current measurements are not zero launches" "null" "$(printf '%s' "$BOUNDED_JSON" | jq -r '.summary.worker_launches_in_window')"
assert_eq "missing queue measurements are not zero open work" "null" "$(printf '%s' "$BOUNDED_JSON" | jq -r '.summary.auto_dispatch_open')"

NESTED_JSON=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/slow-current.sh" \
	"PULSE_CHECK_FIXTURE_DELAY=2" "PULSE_CHECK_QUEUE_FIXTURE=slow-dependency-scan" "$HELPER" json --budget 8 2>&1)
assert_eq "nested queue deadline returns valid partial JSON before outer kill" "ok" "$(printf '%s' "$NESTED_JSON" | jq -r '.collection.queue.state')"
assert_eq "nested deadline preserves collected inventories" "2" "$(printf '%s' "$NESTED_JSON" | jq -r '.queue.repos_scanned')"
assert_eq "nested deadline marks incomplete enrichment" "queue_budget_exhausted" "$(printf '%s' "$NESTED_JSON" | jq -r '.summary.auto_dispatch_scan_state')"

PARTIAL_JSON=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_QUEUE_FIXTURE=slow-dependency-scan" "PULSE_CHECK_QUEUE_BUDGET_SECONDS=1" "$HELPER" json 2>&1)
assert_eq "slow enrichment retains all repository inventories" "2" "$(printf '%s' "$PARTIAL_JSON" | jq -r '.queue.repos_scanned')"
assert_eq "slow enrichment retains observed open issue counts" "6" "$(printf '%s' "$PARTIAL_JSON" | jq -r '.queue.auto_dispatch_open')"
assert_eq "queue deadline is explicit instead of empty output" "queue_budget_exhausted" "$(printf '%s' "$PARTIAL_JSON" | jq -r '.summary.auto_dispatch_scan_state')"
assert_eq "unknown dependency evidence is counted" "true" "$(printf '%s' "$PARTIAL_JSON" | jq -r '.queue.dependency_unknown > 0')"
assert_eq "deadline exhaustion is not reported as a GitHub error" "0" "$(printf '%s' "$PARTIAL_JSON" | jq -r '.queue.gh_errors')"
assert_not_contains "deadline exhaustion does not imply GitHub scan failures" "pulse-check-gh-scan-errors" "$PARTIAL_JSON"
HANDOFF_FAMILY_JSON=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_HANDOFF_FAILURE_FIXTURE=yes" "$HELPER" json 2>&1)
assert_eq "post-PR handoff family is absent from remediation candidates" "0" \
	"$(printf '%s' "$HANDOFF_FAMILY_JSON" | jq -r '.failure_family_remediation | length')"
assert_eq "post-PR handoff family triggers no failure finding" "0" \
	"$(printf '%s' "$HANDOFF_FAMILY_JSON" | jq -r '[.findings[] | select(.id == "worker-failure-family-launch-failure")] | length')"
DEFERRED_FAMILY_JSON=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_HANDOFF_FAILURE_FIXTURE=deferred" "$HELPER" json 2>&1)
assert_eq "clean verification deferral family is absent from remediation candidates" "0" \
	"$(printf '%s' "$DEFERRED_FAMILY_JSON" | jq -r '.failure_family_remediation | length')"
assert_eq "clean verification deferral family triggers no failure finding" "0" \
	"$(printf '%s' "$DEFERRED_FAMILY_JSON" | jq -r '[.findings[] | select(.id == "worker-failure-family-launch-failure")] | length')"
FAILED_DEFERRED_JSON=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_HANDOFF_FAILURE_FIXTURE=deferred-failed" "$HELPER" json 2>&1)
assert_eq "failed effective outcome outside the sample keeps the deferral family recurrent" "1" \
	"$(printf '%s' "$FAILED_DEFERRED_JSON" | jq -r '.summary.recurrent_failure_families')"
assert_eq "failed effective outcome keeps the deferral family actionable" "1" \
	"$(printf '%s' "$FAILED_DEFERRED_JSON" | jq -r '[.findings[] | select(.id == "worker-failure-family-launch-failure")] | length')"
WATCHDOG_JSON=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_WATCHDOG_FIXTURE=recurring" "$HELPER" json 2>&1)
assert_eq "canonical genuine stalls remain actionable" "1" \
	"$(printf '%s' "$WATCHDOG_JSON" | jq '[.findings[] | select(.id == "worker-failure-family-watchdog-stall")] | length')"
assert_eq "active cap kills remain a separate family, not suppressed" "1" \
	"$(printf '%s' "$WATCHDOG_JSON" | jq '[.findings[] | select(.id == "worker-failure-family-elapsed-cap-active")] | length')"
assert_contains "watchdog finding preserves kill-path evidence" "kill_reason=hard_kill_stall" "$WATCHDOG_JSON"
assert_contains "cap finding preserves active cause" "launch_failure_cause=elapsed_cap_while_active" "$WATCHDOG_JSON"
assert_contains "family finding exposes recent count" "recent_failures_in_window=4" "$WATCHDOG_JSON"
assert_eq "remediation record retains the canonical next action" "redispatch_worker" \
	"$(printf '%s' "$WATCHDOG_JSON" | jq -r '.failure_family_remediation[] | select(.family == "watchdog-stall") | .next_action')"
WATCHDOG_RECOVERED=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_WATCHDOG_FIXTURE=recovered" "$HELPER" json 2>&1)
assert_eq "historical watchdog failures are preserved after recent recovery" "4" \
	"$(printf '%s' "$WATCHDOG_RECOVERED" | jq '.failure_family_remediation[] | select(.family == "watchdog-stall") | .count')"
assert_eq "recent recovery clears watchdog finding without rewriting history" "0" \
	"$(printf '%s' "$WATCHDOG_RECOVERED" | jq '[.findings[] | select(.id == "worker-failure-family-watchdog-stall")] | length')"
assert_eq "recent recovery clears recurrent summary as well as findings" "0" \
	"$(printf '%s' "$WATCHDOG_RECOVERED" | jq '.summary.recurrent_failure_families')"
PREMATURE_JSON=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_PREMATURE_EXIT_FIXTURE=recurring" "$HELPER" json 2>&1)
assert_eq "canonical premature exits remain actionable" "1" \
	"$(printf '%s' "$PREMATURE_JSON" | jq '[.findings[] | select(.id == "worker-failure-family-premature-exit")] | length')"
assert_eq "premature-exit recurrence summary matches actionable findings" "1" \
	"$(printf '%s' "$PREMATURE_JSON" | jq '.summary.recurrent_failure_families')"
assert_contains "premature exits retain natural termination evidence" "kill_reason=natural" "$PREMATURE_JSON"
assert_contains "premature exits retain model completion cause" "launch_failure_cause=model_stopped_before_completion" "$PREMATURE_JSON"
assert_eq "premature exits preserve continuation rather than redispatch routing" "resume_session_with_completion_contract" \
	"$(printf '%s' "$PREMATURE_JSON" | jq -r '.failure_family_remediation[0].next_action')"
for premature_mode in recovered below-threshold single-session; do
	PREMATURE_QUIET=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_PREMATURE_EXIT_FIXTURE=$premature_mode" "$HELPER" json 2>&1)
	assert_eq "${premature_mode} premature exits do not inflate recurrent summary" "0" \
		"$(printf '%s' "$PREMATURE_QUIET" | jq '.summary.recurrent_failure_families')"
	assert_eq "${premature_mode} premature exits trigger no actionable finding" "0" \
		"$(printf '%s' "$PREMATURE_QUIET" | jq '[.findings[] | select(.id == "worker-failure-family-premature-exit")] | length')"
	assert_eq "${premature_mode} premature exits preserve historical evidence" "12" \
		"$(printf '%s' "$PREMATURE_QUIET" | jq '.failure_family_remediation[0].count')"
done
assert_eq "json reports canonical reconciliation refusal aggregate" "2" "$(printf '%s' "$JSON_OUT" | jq -r '.current_state.canonical_reconciliation.refusal_count')"
assert_eq "json reports canonical reconciliation classification" "dirty_or_uncommitted" "$(printf '%s' "$JSON_OUT" | jq -r '.current_state.canonical_reconciliation.classification')"
assert_eq "benign policy holds do not inflate worker failures" "0" "$(printf '%s' "$JSON_OUT" | jq -r '.summary.worker_terminal_events_in_window')"
assert_eq "zero-worker active claim is actionable" "true" "$(printf '%s' "$JSON_OUT" | jq -r '.summary.zero_worker_active_claim_actionable')"
assert_eq "sustained zero-worker underutilization is actionable" "true" "$(printf '%s' "$JSON_OUT" | jq -r '.summary.sustained_zero_worker_underutilization')"
assert_contains "underfill preserves named active-claim evidence" "zero_worker_infrastructure_hold:1" "$JSON_OUT"
assert_contains "underfill preserves sustained-cycle evidence" "consecutive_no_progress_cycles=3" "$JSON_OUT"
assert_not_contains "json omits canonical branch detail" "origin/develop" "$JSON_OUT"

cat >"${TEST_ROOT}/current-state-stale-runtime.sh" <<'SH'
#!/usr/bin/env bash
cat <<'JSON'
{
  "dispatch_alive": true,
  "active_worker_processes": 1,
  "current_state_guardrails": {"available_slots_last": 5},
  "pulse_gauges": {"dispatch_capacity_final_max_workers": 6},
  "worker_outcomes": {"spawned": 0},
  "runtime_freshness": {
    "status": "blocked_dirty_canonical",
    "stale": true,
    "canonical_dirty": true,
    "canonical_behind_upstream": true,
    "deployed_behind_upstream": true,
    "auto_update_status": "runtime_stale_local_changes",
    "operator_action": "Preserve the local changes, reconcile the canonical checkout, then run aidevops update in an attached terminal"
  },
  "graphql_budget_status": "OK fixture"
}
JSON
SH
chmod +x "${TEST_ROOT}/current-state-stale-runtime.sh"
STALE_RUNTIME_JSON=$(env "${COMMON_ENV[@]}" \
	"PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-stale-runtime.sh" "$HELPER" json 2>&1)
assert_eq "stale runtime is a first-class finding" "1" "$(printf '%s' "$STALE_RUNTIME_JSON" | jq -r '[.findings[] | select(.id == "pulse-runtime-stale")] | length')"
assert_eq "stale runtime status is summarized" "blocked_dirty_canonical" "$(printf '%s' "$STALE_RUNTIME_JSON" | jq -r '.summary.runtime_freshness_status')"
assert_contains "stale runtime preserves safe operator action" "Preserve the local changes" "$STALE_RUNTIME_JSON"
STALE_RUNTIME_TEXT=$(env "${COMMON_ENV[@]}" \
	"PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-stale-runtime.sh" "$HELPER" report 2>&1)
assert_contains "text report shows runtime freshness" "Runtime freshness: blocked_dirty_canonical" "$STALE_RUNTIME_TEXT"

cat >"${TEST_ROOT}/current-state-runtime-equivalent.sh" <<'SH'
#!/usr/bin/env bash
cat <<'JSON'
{
  "dispatch_alive": true,
  "active_worker_processes": 1,
  "current_state_guardrails": {"available_slots_last": 5},
  "pulse_gauges": {"dispatch_capacity_final_max_workers": 6},
  "worker_outcomes": {"spawned": 0},
  "runtime_freshness": {
    "status": "current",
    "stale": false,
    "canonical_sha": "canonical-sha",
    "deployed_sha": "deployed-sha"
  },
  "graphql_budget_status": "OK fixture"
}
JSON
SH
chmod +x "${TEST_ROOT}/current-state-runtime-equivalent.sh"
RUNTIME_EQUIVALENT_JSON=$(env "${COMMON_ENV[@]}" \
	"PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-runtime-equivalent.sh" "$HELPER" json 2>&1)
assert_eq "runtime-equivalent planning drift creates no stale finding" "0" "$(printf '%s' "$RUNTIME_EQUIVALENT_JSON" | jq -r '[.findings[] | select(.id == "pulse-runtime-stale")] | length')"

SECONDARY_GH_CALL_LOG="${TEST_ROOT}/secondary-gh-calls.log"
rm -f "$SECONDARY_GH_CALL_LOG"
SECONDARY_JSON=$(env "${COMMON_ENV[@]}" \
	"PULSE_CHECK_SECONDARY_COOLDOWN_FIXTURE=active" \
	"PULSE_CHECK_GH_CALL_LOG=${SECONDARY_GH_CALL_LOG}" "$HELPER" json 2>&1)
assert_eq "secondary cooldown stays distinct from healthy GraphQL budget" "OK fixture" "$(printf '%s' "$SECONDARY_JSON" | jq -r '.summary.graphql_budget_status')"
assert_eq "secondary cooldown is active in summary" "true" "$(printf '%s' "$SECONDARY_JSON" | jq -r '.summary.secondary_cooldown_active')"
assert_contains "secondary cooldown emits a dedicated finding" "github-secondary-cooldown-active" "$SECONDARY_JSON"
assert_contains "secondary cooldown skips the queue scan" "pulse-check-queue-scan-skipped" "$SECONDARY_JSON"
if [[ -s "$SECONDARY_GH_CALL_LOG" ]]; then
	assert_eq "secondary cooldown suppresses nonessential GitHub reads" "" "$(<"$SECONDARY_GH_CALL_LOG")"
else
	assert_eq "secondary cooldown suppresses nonessential GitHub reads" "" ""
fi
SECONDARY_TEXT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_SECONDARY_COOLDOWN_FIXTURE=active" "$HELPER" report 2>&1)
assert_contains "text report exposes active secondary cooldown" "Secondary cooldown: active=yes" "$SECONDARY_TEXT"

MALFORMED_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_QUEUE_FIXTURE=malformed" "$HELPER" json 2>&1)
assert_contains "malformed queue emits normalization shortfall" "pulse-eligible-queue-under-target" "$MALFORMED_OUT"
assert_contains "malformed queue reports missing tiers" "auto-dispatch-missing-tier-labels" "$MALFORMED_OUT"
assert_not_contains "malformed queue cannot trigger worker-retention underfill" "pulse-underfilled-auto-dispatch-queue" "$MALFORMED_OUT"

PERSISTENT_DASHBOARD_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_QUEUE_FIXTURE=persistent-dashboard" "$HELPER" json 2>&1)
assert_eq "persistent quality dashboard is excluded from runnable availability" "0" "$(printf '%s' "$PERSISTENT_DASHBOARD_OUT" | jq -r '.queue.available_unassigned')"
assert_eq "persistent quality dashboard is excluded from eligible queue depth" "0" "$(printf '%s' "$PERSISTENT_DASHBOARD_OUT" | jq -r '.queue.eligible_available_unassigned')"
assert_eq "persistent quality dashboard exclusion is reported separately" "1" "$(printf '%s' "$PERSISTENT_DASHBOARD_OUT" | jq -r '.summary.auto_dispatch_excluded_persistent_dashboard')"
assert_not_contains "persistent quality dashboard cannot trigger worker-retention underfill" "pulse-underfilled-auto-dispatch-queue" "$PERSISTENT_DASHBOARD_OUT"
assert_not_contains "persistent quality dashboard JSON omits private issue title" "private quality dashboard" "$PERSISTENT_DASHBOARD_OUT"

# GH#41025: dispatcher pre-ranking holds are not runnable availability.
BASE_HOLDS_OUT=$(env "${COMMON_ENV[@]}" "$HELPER" json 2>&1)
mkdir -p "$TEST_ROOT/dispatch-holds"
jq -n --argjson now "$(date +%s)" '{schema:"aidevops-dispatch-candidate-holds/v1",stored_at:$now,consolidation_hold:[2],checkpoint_cooldown:[],capability_cooldown:[1,99]}' >"$TEST_ROOT/dispatch-holds/private--repo-one.json"
HOLDS_OUT=$(env "${COMMON_ENV[@]}" "$HELPER" json 2>&1)
assert_eq "capability cooldown hold is reported separately" "1" "$(jq -r '.summary.auto_dispatch_excluded_capability_cooldown' <<<"$HOLDS_OUT")"
assert_eq "consolidation hold is reported separately" "1" "$(jq -r '.summary.auto_dispatch_excluded_consolidation_hold' <<<"$HOLDS_OUT")"
assert_eq "dispatcher holds leave runnable availability" "$(($(jq -r '.queue.available_unassigned' <<<"$BASE_HOLDS_OUT") - 2))" "$(jq -r '.queue.available_unassigned' <<<"$HOLDS_OUT")"
jq '.stored_at = 1' "$TEST_ROOT/dispatch-holds/private--repo-one.json" >"$TEST_ROOT/dispatch-holds/stale.json"
mv "$TEST_ROOT/dispatch-holds/stale.json" "$TEST_ROOT/dispatch-holds/private--repo-one.json"
STALE_HOLDS_OUT=$(env "${COMMON_ENV[@]}" "$HELPER" json 2>&1)
assert_eq "stale dispatcher holds fail open" "$(jq -r '.queue.available_unassigned' <<<"$BASE_HOLDS_OUT")" "$(jq -r '.queue.available_unassigned' <<<"$STALE_HOLDS_OUT")"
rm -rf "$TEST_ROOT/dispatch-holds"

# GH#43381: non-task trackers and explicit hold labels (needs-credentials,
# needs-maintainer-input, dated review holds) are excluded from runnable availability.
HELD_NONTASK_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_QUEUE_FIXTURE=held-and-nontask" "$HELPER" json 2>&1)
assert_eq "non-task and hold-labelled issues leave zero runnable availability" "0" "$(jq -r '.queue.available_unassigned' <<<"$HELD_NONTASK_OUT")"
assert_eq "routine-tracking is counted in excluded_persistent_dashboard" "1" "$(jq -r '.summary.auto_dispatch_excluded_persistent_dashboard' <<<"$HELD_NONTASK_OUT")"
assert_eq "hold labels are counted in blocked_explicit_hold" "3" "$(jq -r '.queue.blocked_explicit_hold' <<<"$HELD_NONTASK_OUT")"
assert_not_contains "held/non-task issues cannot trigger underfill finding" "pulse-underfilled-auto-dispatch-queue" "$HELD_NONTASK_OUT"

# GH#43381: active footprint-overlap defers and negative-cache holds are excluded
# from runnable availability; expired or stale-revision entries fail open.
mkdir -p "$TEST_ROOT/footprint-defers" "$TEST_ROOT/negative-cache"
NOW_EPOCH=$(date +%s)
jq -n --argjson exp "$((NOW_EPOCH + 3600))" '{schema:"aidevops-footprint-defer/v1",repo_slug:"private/repo-one",candidate_issue:1,active:true,expires_at:$exp}' >"$TEST_ROOT/footprint-defers/defer-1.json"
jq -n --argjson exp "$((NOW_EPOCH - 60))" '{schema:"aidevops-footprint-defer/v1",repo_slug:"private/repo-one",candidate_issue:2,active:true,expires_at:$exp}' >"$TEST_ROOT/footprint-defers/defer-2-expired.json"
printf '%s\t2000-01-01T00:00:00Z\tdedup_pr_evidence\t99\n' "$NOW_EPOCH" >"$TEST_ROOT/negative-cache/private--repo-one--3"
printf '%s\t2000-01-01T00:00:00Z\tworker_draft_checkpoint_cooldown\t100\n' "$NOW_EPOCH" >"$TEST_ROOT/negative-cache/public--repo-two--5"
# Stale updatedAt must fail open so edited issues stay runnable.
printf '%s\t1999-12-31T00:00:00Z\tdedup_pr_evidence\t101\n' "$NOW_EPOCH" >"$TEST_ROOT/negative-cache/private--repo-one--2"
FP_NC_OUT=$(env "${COMMON_ENV[@]}" "$HELPER" json 2>&1)
assert_eq "active footprint defer is reported separately" "1" "$(jq -r '.summary.auto_dispatch_excluded_footprint_defer' <<<"$FP_NC_OUT")"
assert_eq "active negative-cache hold is reported separately" "1" "$(jq -r '.summary.auto_dispatch_excluded_negative_cache' <<<"$FP_NC_OUT")"
assert_eq "negative-cache checkpoint cooldown maps to excluded_checkpoint_cooldown" "1" "$(jq -r '.summary.auto_dispatch_excluded_checkpoint_cooldown' <<<"$FP_NC_OUT")"
assert_eq "active footprint/negative-cache holds exclude 3 issues while expired/stale fail open" "$(($(jq -r '.queue.available_unassigned' <<<"$BASE_HOLDS_OUT") - 3))" "$(jq -r '.queue.available_unassigned' <<<"$FP_NC_OUT")"
assert_not_contains "held queue below threshold does not trigger false underfill" "pulse-underfilled-auto-dispatch-queue" "$FP_NC_OUT"
rm -rf "$TEST_ROOT/footprint-defers" "$TEST_ROOT/negative-cache"

cat >"${TEST_ROOT}/current-state-active.sh" <<'SH'
#!/usr/bin/env bash
cat <<'JSON'
{
  "dispatch_alive": true,
  "dispatch_stage_events": 12,
  "active_worker_processes": 2,
  "current_state_guardrails": {"available_slots_last": 6},
  "pulse_gauges": {"dispatch_capacity_final_max_workers": 6},
  "worker_outcomes": {"spawned": 0},
  "worker_terminal_events": 0,
  "active_claim_state": {"active_workers": 2, "classification_counts": {"live_owner": 1}, "zero_worker_actionable": false, "live_owner_count": 1, "durable_launch_count": 1},
  "graphql_budget_status": "OK fixture"
}
JSON
SH
chmod +x "${TEST_ROOT}/current-state-active.sh"
JSON_ACTIVE_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-active.sh" "$HELPER" json 2>&1)
ACTIVE_COUNT=$(printf '%s' "$JSON_ACTIVE_OUT" | jq -r '.summary.active_workers')
ACTIVE_AVAILABLE=$(printf '%s' "$JSON_ACTIVE_OUT" | jq -r '.summary.available_slots')
ACTIVE_IDS=$(printf '%s' "$JSON_ACTIVE_OUT" | jq -r '[.findings[].id] | sort | join(",")')
assert_eq "json reports process-scan active workers" "2" "$ACTIVE_COUNT"
assert_eq "json reports local worker processes separately" "2" "$(printf '%s' "$JSON_ACTIVE_OUT" | jq -r '.summary.local_active_worker_processes')"
assert_eq "json reports fresh cross-runner durable claims separately" "1" "$(printf '%s' "$JSON_ACTIVE_OUT" | jq -r '.summary.fresh_cross_runner_durable_claims')"
assert_eq "durable cross-runner claim proves fleet activity" "observed" "$(printf '%s' "$JSON_ACTIVE_OUT" | jq -r '.summary.fleet_activity_state')"
assert_eq "json recomputes available slots from process count" "4" "$ACTIVE_AVAILABLE"
assert_eq "process-scan active workers suppress underfill finding" "auto-dispatch-missing-tier-labels" "$ACTIVE_IDS"
assert_eq "live-owner active claim remains non-actionable" "false" "$(printf '%s' "$JSON_ACTIVE_OUT" | jq -r '.summary.zero_worker_active_claim_actionable')"
assert_eq "live-owner evidence remains visible" "1" "$(printf '%s' "$JSON_ACTIVE_OUT" | jq -r '.current_state.active_claim_state.live_owner_count')"

cat >"${TEST_ROOT}/current-state-cross-runner.sh" <<'SH'
#!/usr/bin/env bash
cat <<'JSON'
{
  "dispatch_alive": true,
  "dispatch_stage_events": 4,
  "active_worker_processes": 0,
  "pulse_gauges": {"dispatch_capacity_final_max_workers": 6},
  "worker_outcomes": {"spawned": 0},
  "worker_terminal_events": 0,
  "active_claim_state": {"active_workers": 0, "classification_counts": {"durable_launch": 2}, "zero_worker_actionable": false, "live_owner_count": 0, "durable_launch_count": 2},
  "graphql_budget_status": "OK fixture"
}
JSON
SH
chmod +x "${TEST_ROOT}/current-state-cross-runner.sh"
JSON_CROSS_RUNNER_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-cross-runner.sh" "$HELPER" json 2>&1)
assert_eq "zero local processes remain distinct from remote fleet activity" "0" "$(printf '%s' "$JSON_CROSS_RUNNER_OUT" | jq -r '.summary.local_active_worker_processes')"
assert_eq "fresh remote durable claims remain visible" "2" "$(printf '%s' "$JSON_CROSS_RUNNER_OUT" | jq -r '.summary.fresh_cross_runner_durable_claims')"
assert_eq "remote durable claims prove fleet activity despite zero local processes" "observed" "$(printf '%s' "$JSON_CROSS_RUNNER_OUT" | jq -r '.summary.fleet_activity_state')"
assert_not_contains "fresh remote durable claims suppress transient underfill" "pulse-underfilled-auto-dispatch-queue" "$JSON_CROSS_RUNNER_OUT"

cat >"${TEST_ROOT}/current-state-transient-underfill.sh" <<'SH'
#!/usr/bin/env bash
cat <<'JSON'
{
  "dispatch_alive": true,
  "dispatch_stage_events": 0,
  "active_worker_processes": 0,
  "pulse_gauges": {"dispatch_capacity_final_max_workers": 6},
  "worker_outcomes": {"spawned": 0},
  "worker_terminal_events": 0,
  "zero_worker_underutilization": {"actionable": false, "consecutive_no_progress_cycles": 0, "minimum_cycles": 3},
  "graphql_budget_status": "OK fixture"
}
JSON
SH
chmod +x "${TEST_ROOT}/current-state-transient-underfill.sh"
JSON_TRANSIENT_UNDERFILL_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-transient-underfill.sh" "$HELPER" json 2>&1)
assert_eq "transient zero-worker state stays non-actionable" "false" "$(printf '%s' "$JSON_TRANSIENT_UNDERFILL_OUT" | jq -r '.summary.sustained_zero_worker_underutilization')"
assert_not_contains "transient zero-worker state cannot trigger underfill" "pulse-underfilled-auto-dispatch-queue" "$JSON_TRANSIENT_UNDERFILL_OUT"

cat >"${TEST_ROOT}/current-state-idle.sh" <<'SH'
#!/usr/bin/env bash
cat <<'JSON'
{
  "dispatch_alive": false,
  "dispatch_stage_events": 0,
  "active_worker_processes": 0,
  "current_state_guardrails": {"available_slots_last": 6},
  "pulse_gauges": {"dispatch_capacity_final_max_workers": 6},
  "worker_outcomes": {"spawned": 0},
  "worker_terminal_events": 0,
  "graphql_budget_status": "OK fixture"
}
JSON
SH
chmod +x "${TEST_ROOT}/current-state-idle.sh"
IDLE_JSON_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-idle.sh" "$HELPER" json 2>&1)
assert_eq "idle dispatch is reported as inactive" "false" "$(printf '%s' "$IDLE_JSON_OUT" | jq -r '.summary.dispatch_alive')"
assert_not_contains "idle dispatch does not claim a worker-retention underfill" "pulse-underfilled-auto-dispatch-queue" "$IDLE_JSON_OUT"

cat >"${TEST_ROOT}/current-state-idle-after-launch.sh" <<'SH'
#!/usr/bin/env bash
cat <<'JSON'
{
  "dispatch_alive": false,
  "dispatch_stage_events": 0,
  "active_worker_processes": 0,
  "current_state_guardrails": {"available_slots_last": 6},
  "pulse_gauges": {"dispatch_capacity_final_max_workers": 6},
  "worker_outcomes": {"spawned": 4},
  "worker_terminal_events": 0,
  "graphql_budget_status": "OK fixture"
}
JSON
SH
chmod +x "${TEST_ROOT}/current-state-idle-after-launch.sh"
IDLE_AFTER_LAUNCH_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-idle-after-launch.sh" "$HELPER" json 2>&1)
assert_not_contains "idle dispatch does not claim a launch-accounting gap" "pulse-launch-accounting-gap" "$IDLE_AFTER_LAUNCH_OUT"

cat >"${TEST_ROOT}/current-state-active-no-gauge.sh" <<'SH'
#!/usr/bin/env bash
cat <<'JSON'
{
  "dispatch_alive": true,
  "dispatch_stage_events": 12,
  "active_worker_processes": 2,
  "current_state_guardrails": {},
  "pulse_gauges": {},
  "worker_outcomes": {"spawned": 0},
  "worker_terminal_events": 0,
  "graphql_budget_status": "OK fixture"
}
JSON
SH
chmod +x "${TEST_ROOT}/current-state-active-no-gauge.sh"
JSON_ACTIVE_NO_GAUGE_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-active-no-gauge.sh" "$HELPER" json 2>&1)
assert_eq "json preserves unknown maximum when capacity gauge is absent" "null" "$(printf '%s' "$JSON_ACTIVE_NO_GAUGE_OUT" | jq -r '.summary.max_workers')"
assert_eq "json does not equate unknown capacity with zero free slots" "null" "$(printf '%s' "$JSON_ACTIVE_NO_GAUGE_OUT" | jq -r '.summary.available_slots')"
assert_eq "json retains the independently observed worker count" "2" "$(printf '%s' "$JSON_ACTIVE_NO_GAUGE_OUT" | jq -r '.summary.active_workers')"
assert_contains "text explicitly reports unknown local capacity" "Local active worker processes: 2 / unknown" "$(env "${COMMON_ENV[@]}" "PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-active-no-gauge.sh" "$HELPER" report 2>&1)"

jq -n '{workers_active:1,workers_max:2,timestamp:(now | todateiso8601)}' >"${TEST_ROOT}/pulse-health.json"
cat >"${TEST_ROOT}/current-state-active-health-only.sh" <<'SH'
#!/usr/bin/env bash
cat <<'JSON'
{
  "dispatch_alive": true,
  "dispatch_stage_events": 12,
  "pulse_gauges": {},
  "current_state_guardrails": {},
  "worker_outcomes": {"spawned": 0},
  "worker_terminal_events": 1,
  "graphql_budget_status": "OK fixture"
}
JSON
SH
chmod +x "${TEST_ROOT}/current-state-active-health-only.sh"
JSON_ACTIVE_HEALTH_OUT=$(env "${COMMON_ENV[@]}" \
	"PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-active-health-only.sh" \
	"PULSE_CHECK_PULSE_HEALTH_FILE=${TEST_ROOT}/pulse-health.json" "$HELPER" json 2>&1)
assert_eq "json falls back to pulse health max when capacity gauge is absent" "2" "$(printf '%s' "$JSON_ACTIVE_HEALTH_OUT" | jq -r '.summary.max_workers')"
assert_eq "json derives available slots from pulse health when gauge is absent" "1" "$(printf '%s' "$JSON_ACTIVE_HEALTH_OUT" | jq -r '.summary.available_slots')"
assert_eq "fresh health count is named as a snapshot not a process scan" "pulse_health_snapshot" "$(printf '%s' "$JSON_ACTIVE_HEALTH_OUT" | jq -r '.summary.active_workers_source')"
assert_eq "health maximum is characterized as configured snapshot" "pulse_health_configured_snapshot" "$(printf '%s' "$JSON_ACTIVE_HEALTH_OUT" | jq -r '.summary.max_workers_source')"
for health_age in stale missing future; do
	jq -n --arg age "$health_age" '{workers_active:1,workers_max:2,
      timestamp:(if $age == "missing" then null elif $age == "stale" then (now - 3600 | todateiso8601) else (now + 3600 | todateiso8601) end)}' >"${TEST_ROOT}/pulse-health.json"
	HEALTH_UNKNOWN_JSON=$(env "${COMMON_ENV[@]}" \
		"PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-active-health-only.sh" \
		"PULSE_CHECK_PULSE_HEALTH_FILE=${TEST_ROOT}/pulse-health.json" "$HELPER" json 2>&1)
	assert_eq "$health_age health snapshot does not supply current workers" "null" "$(printf '%s' "$HEALTH_UNKNOWN_JSON" | jq -r '.summary.active_workers')"
	assert_eq "$health_age health snapshot does not supply free slots" "null" "$(printf '%s' "$HEALTH_UNKNOWN_JSON" | jq -r '.summary.available_slots')"
	assert_eq "$health_age health snapshot retains separately identified configured maximum" "2" "$(printf '%s' "$HEALTH_UNKNOWN_JSON" | jq -r '.summary.max_workers')"
done

cat >"${TEST_ROOT}/current-state-shortfall.sh" <<'SH'
#!/usr/bin/env bash
cat <<'JSON'
{
  "dispatch_alive": true,
  "dispatch_stage_events": 2,
  "active_worker_processes": 2,
  "current_state_guardrails": {"available_slots_last": 22},
  "pulse_gauges": {"dispatch_capacity_final_max_workers": 24},
  "worker_outcomes": {"spawned": 0},
  "worker_terminal_events": 0,
  "graphql_budget_status": "OK fixture"
}
JSON
SH
chmod +x "${TEST_ROOT}/current-state-shortfall.sh"
SHORTFALL_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_QUEUE_FIXTURE=shortfall" \
	"PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-shortfall.sh" "$HELPER" json 2>&1)
SHORTFALL_IDS=$(printf '%s' "$SHORTFALL_OUT" | jq -r '[.findings[].id] | sort | join(",")')
assert_eq "active workers do not hide eligible queue shortfall" "auto-dispatch-missing-tier-labels,pulse-eligible-queue-under-target,pulse-inactive-nmr-holds,pulse-no-durable-progress-hour" "$SHORTFALL_IDS"
assert_eq "queue shortfall remains a maintainer advisory" "medium" "$(printf '%s' "$SHORTFALL_OUT" | jq -r '.findings[] | select(.id == "pulse-eligible-queue-under-target") | .severity')"
assert_eq "queue shortfall does not auto-file a non-actionable issue" "false" "$(printf '%s' "$SHORTFALL_OUT" | jq -r '.findings[] | select(.id == "pulse-eligible-queue-under-target") | .autofile')"
assert_eq "shortfall fixture has one eligible issue" "1" "$(printf '%s' "$SHORTFALL_OUT" | jq -r '.queue.eligible_available_unassigned')"
assert_eq "shortfall fixture distinguishes assigned work" "2" "$(printf '%s' "$SHORTFALL_OUT" | jq -r '.queue.assigned_in_flight')"
assert_eq "shortfall fixture distinguishes held work" "1" "$(printf '%s' "$SHORTFALL_OUT" | jq -r '.queue.blocked_explicit_hold')"
assert_eq "active review ownership is not an explicit hold" "2" "$(printf '%s' "$SHORTFALL_OUT" | jq -r '.queue.blocked_labels')"
assert_eq "durable-progress finding distinguishes owned targets" "2" "$(printf '%s' "$SHORTFALL_OUT" | jq -r '.queue.no_durable_progress_owned')"
assert_eq "durable-progress finding distinguishes unowned targets" "2" "$(printf '%s' "$SHORTFALL_OUT" | jq -r '.queue.no_durable_progress_unowned')"
assert_contains "durable-progress recovery prioritizes verified ownership" "owned_without_durable_progress=2" "$SHORTFALL_OUT"
assert_eq "durable-progress finding remains a maintainer advisory" "medium" "$(printf '%s' "$SHORTFALL_OUT" | jq -r '.findings[] | select(.id == "pulse-no-durable-progress-hour") | .severity')"
assert_eq "durable-progress finding does not auto-file an unowned recovery" "false" "$(printf '%s' "$SHORTFALL_OUT" | jq -r '.findings[] | select(.id == "pulse-no-durable-progress-hour") | .autofile')"
assert_contains "shortfall evidence does not claim assignment proves liveness" "assigned_or_in_flight=2" "$SHORTFALL_OUT"
assert_contains "NMR advisory names updatedAt inactivity basis" "issue_updatedAt_not_label_application_time" "$SHORTFALL_OUT"
assert_eq "inactive NMR holds remain visible" "1" "$(printf '%s' "$SHORTFALL_OUT" | jq -r '[.findings[] | select(.id == "pulse-inactive-nmr-holds")] | length')"
assert_eq "inactive NMR holds remain medium severity" "medium" "$(printf '%s' "$SHORTFALL_OUT" | jq -r '.findings[] | select(.id == "pulse-inactive-nmr-holds") | .severity')"
assert_eq "inactive NMR holds do not auto-file" "false" "$(printf '%s' "$SHORTFALL_OUT" | jq -r '.findings[] | select(.id == "pulse-inactive-nmr-holds") | .autofile')"
assert_not_contains "shortfall JSON omits private issue title" "private nmr" "$SHORTFALL_OUT"

IDLE_SHORTFALL_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_QUEUE_FIXTURE=shortfall" \
	"PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-idle.sh" "$HELPER" json 2>&1)
assert_not_contains "inactive dispatch does not claim an eligible queue shortfall" "pulse-eligible-queue-under-target" "$IDLE_SHORTFALL_OUT"

SCAN_ERROR_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_QUEUE_FIXTURE=scan-error" \
	"PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-shortfall.sh" "$HELPER" json 2>&1)
assert_contains "partial scan reports GitHub error" "pulse-check-gh-scan-errors" "$SCAN_ERROR_OUT"
assert_not_contains "partial scan suppresses queue shortfall" "pulse-eligible-queue-under-target" "$SCAN_ERROR_OUT"
assert_not_contains "partial scan suppresses NMR inactivity" "pulse-inactive-nmr-holds" "$SCAN_ERROR_OUT"

DEPENDENCY_SCAN_ERROR_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_QUEUE_FIXTURE=dependency-scan-error" \
	"PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-shortfall.sh" "$HELPER" json 2>&1)
assert_eq "dependency lookup errors remain fail-closed" "3" "$(printf '%s' "$DEPENDENCY_SCAN_ERROR_OUT" | jq -r '.queue.dependency_inconsistent_available')"
assert_contains "dependency lookup errors report incomplete scan" "pulse-check-gh-scan-errors" "$DEPENDENCY_SCAN_ERROR_OUT"
assert_not_contains "incomplete dependency scan suppresses unverified finding" "pulse-dependency-inconsistent-availability" "$DEPENDENCY_SCAN_ERROR_OUT"

TRUNCATED_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_QUEUE_FIXTURE=truncation" \
	"PULSE_CHECK_MAX_ISSUES_PER_REPO=3" \
	"PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-shortfall.sh" "$HELPER" json 2>&1)
assert_eq "saturated scan reports bounded incompleteness" "queue_inventory_truncated" "$(printf '%s' "$TRUNCATED_OUT" | jq -r '.summary.auto_dispatch_scan_state')"
assert_eq "saturated inventory is not reported as a GitHub error" "0" "$(printf '%s' "$TRUNCATED_OUT" | jq -r '.queue.gh_errors')"
assert_not_contains "saturated scan suppresses queue shortfall" "pulse-eligible-queue-under-target" "$TRUNCATED_OUT"
assert_not_contains "saturated scan suppresses NMR inactivity" "pulse-inactive-nmr-holds" "$TRUNCATED_OUT"

cat >"${TEST_ROOT}/repos-invalid.json" <<'JSON'
{"initialized_repos":"not-an-array"}
JSON
INVALID_REPOS_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_REPOS_JSON=${TEST_ROOT}/repos-invalid.json" \
	"PULSE_CHECK_CURRENT_STATE_HELPER=${TEST_ROOT}/current-state-shortfall.sh" "$HELPER" json 2>&1)
assert_contains "malformed repos schema reports incomplete scan" "pulse-check-queue-scan-skipped" "$INVALID_REPOS_OUT"
assert_not_contains "malformed repos schema suppresses queue shortfall" "pulse-eligible-queue-under-target" "$INVALID_REPOS_OUT"
assert_not_contains "malformed repos schema suppresses NMR inactivity" "pulse-inactive-nmr-holds" "$INVALID_REPOS_OUT"

cat >"${TEST_ROOT}/current-state.sh" <<'SH'
#!/usr/bin/env bash
cat <<'JSON'
{
  "dispatch_alive": true,
  "dispatch_stage_events": 12,
  "current_state_guardrails": {"available_slots_last": 6},
  "pulse_gauges": {"dispatch_capacity_final_max_workers": 6},
  "worker_outcomes": {"spawned": 4, "launch_validation_failed": 4},
  "worker_terminal_events": 0,
  "zero_worker_underutilization": {"actionable": true, "consecutive_no_progress_cycles": 3, "minimum_cycles": 3},
  "graphql_budget_status": "OK fixture"
}
JSON
SH
chmod +x "${TEST_ROOT}/current-state.sh"
CLASSIFIED_JSON_OUT=$(env "${COMMON_ENV[@]}" "$HELPER" json 2>&1)
CLASSIFIED_IDS=$(printf '%s' "$CLASSIFIED_JSON_OUT" | jq -r '[.findings[].id] | sort | join(",")')
assert_eq "classified launch failures suppress launch accounting gap" "auto-dispatch-missing-tier-labels,pulse-underfilled-auto-dispatch-queue" "$CLASSIFIED_IDS"

APPLY_OUT=$(env "${COMMON_ENV[@]}" "AIDEVOPS_FRAMEWORK_REPO=${FRAMEWORK_REPO}" "$HELPER" apply --repo owner/aidevops 2>&1)
assert_contains "apply reports issue filing" "pulse-check: filed" "$APPLY_OUT"
CAPTURE=$(<"${TEST_ROOT}/capture.txt")
for required_label in auto-dispatch tier:standard bug framework pulse self-improvement source:pulse-check; do
	assert_contains "apply provisions ${required_label}" "label-create=${required_label}" "$CAPTURE"
done
assert_precedes "apply provisions labels before issue creation" "label-create=source:pulse-check" "repo=owner/aidevops" "$CAPTURE"
assert_not_contains "explicit apply repo overrides configured framework origin" "repo=fork-owner/aidevops" "$CAPTURE"
assert_contains "apply passes complete label contract" "labels=auto-dispatch,tier:standard,bug,framework,pulse,self-improvement,source:pulse-check" "$CAPTURE"
BODY=$(<"${TEST_ROOT}/capture.txt.body")
assert_contains "apply body carries marker" "aidevops:generator=pulse-check finding=" "$BODY"
assert_contains "apply body carries verification" ".agents/scripts/tests/test-pulse-check-helper.sh" "$BODY"
assert_not_contains "apply body omits private slug" "private/repo-one" "$BODY"
assert_not_contains "apply body omits issue title" "secret one" "$BODY"
scope_rc=0
bash "${SCRIPT_DIR}/brief-readiness-helper.sh" scope-check "$BODY" || scope_rc=$?
assert_eq "generated finding has executable canonical scope" "0" "$scope_rc"
format_rc=0
AIDEVOPS_BODY_FORMAT_STRICT=1 bash "${SCRIPT_DIR}/issue-body-format-helper.sh" check "$BODY" || format_rc=$?
assert_eq "generated finding passes strict execution body contract" "0" "$format_rc"
assert_contains "generated recovery requires outcome evidence" "worker exits alone do not establish recovery" "$BODY"

reproducer_rc=0
bash "${SCRIPT_DIR}/log-issue-helper.sh" validate-brief "${TEST_ROOT}/capture.txt.body" || reproducer_rc=$?
assert_eq "generated finding passes production framework-bug reproducer validation" "0" "$reproducer_rc"
assert_contains "generated finding distinguishes symptom from cause" "**Causal status**: unconfirmed investigation" "$BODY"

rm -f "${TEST_ROOT}/capture.txt" "${TEST_ROOT}/capture.txt.body"
READ_APPLY_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_PERMISSION_FIXTURE=read" "$HELPER" apply --repo owner/aidevops 2>&1)
READ_CAPTURE=""
[[ -f "${TEST_ROOT}/capture.txt" ]] && READ_CAPTURE=$(<"${TEST_ROOT}/capture.txt")
assert_contains "read actor receives bounded authority warning" "insufficient-permission:read" "$READ_APPLY_OUT"
assert_contains "read actor still receives report" "Pulse Check" "$READ_APPLY_OUT"
assert_eq "read actor creates no GitHub writes" "" "$READ_CAPTURE"

rm -f "${TEST_ROOT}/capture.txt" "${TEST_ROOT}/capture.txt.body"
UNKNOWN_APPLY_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_PERMISSION_FIXTURE=unknown-user" "$HELPER" apply --repo owner/aidevops 2>&1)
UNKNOWN_CAPTURE=""
[[ -f "${TEST_ROOT}/capture.txt" ]] && UNKNOWN_CAPTURE=$(<"${TEST_ROOT}/capture.txt")
assert_contains "unknown actor fails closed" "current-user-lookup-failed" "$UNKNOWN_APPLY_OUT"
assert_contains "unknown actor still receives report" "Pulse Check" "$UNKNOWN_APPLY_OUT"
assert_eq "unknown actor creates no GitHub writes" "" "$UNKNOWN_CAPTURE"

rm -f "${TEST_ROOT}/capture.txt" "${TEST_ROOT}/capture.txt.body"
LOOKUP_FAILURE_APPLY_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_PERMISSION_FIXTURE=lookup-failure" "$HELPER" apply --repo owner/aidevops 2>&1)
LOOKUP_FAILURE_CAPTURE=""
[[ -f "${TEST_ROOT}/capture.txt" ]] && LOOKUP_FAILURE_CAPTURE=$(<"${TEST_ROOT}/capture.txt")
assert_contains "permission lookup failure fails closed" "permission-lookup-failed:api-failure" "$LOOKUP_FAILURE_APPLY_OUT"
assert_contains "permission lookup failure still receives report" "Pulse Check" "$LOOKUP_FAILURE_APPLY_OUT"
assert_eq "permission lookup failure creates no GitHub writes" "" "$LOOKUP_FAILURE_CAPTURE"

rm -f "${TEST_ROOT}/capture.txt" "${TEST_ROOT}/capture.txt.body"
CONFIGURED_OUT=$(env "${COMMON_ENV[@]}" "AIDEVOPS_FRAMEWORK_REPO=${FRAMEWORK_REPO}" "$HELPER" apply 2>&1)
CONFIGURED_CAPTURE=$(<"${TEST_ROOT}/capture.txt")
assert_contains "apply resolves configured framework origin" "pulse-check: filed" "$CONFIGURED_OUT"
assert_contains "configured framework origin supports forks" "repo=fork-owner/aidevops" "$CONFIGURED_CAPTURE"
assert_not_contains "configured framework resolution ignores ambient gh context" "repo=owner/aidevops" "$CONFIGURED_CAPTURE"

rm -f "${TEST_ROOT}/capture.txt" "${TEST_ROOT}/capture.txt.body"
UNRESOLVED_OUT=$(env "${COMMON_ENV[@]}" "AIDEVOPS_FRAMEWORK_REPO=${TEST_ROOT}/missing-framework" "$HELPER" apply 2>&1)
assert_contains "unresolved framework target preserves report" "Pulse Check" "$UNRESOLVED_OUT"
assert_contains "unresolved framework target skips writes with guidance" "generated report but skipped issue writes" "$UNRESOLVED_OUT"
assert_not_contains "unresolved framework target does not use ambient gh context" "pulse-check: filed" "$UNRESOLVED_OUT"

rm -f "${TEST_ROOT}/capture.txt" "${TEST_ROOT}/capture.txt.body"
EXISTING_LABELS='[{"name":"auto-dispatch"},{"name":"tier:standard"},{"name":"bug"},{"name":"framework"},{"name":"pulse"},{"name":"self-improvement"},{"name":"source:pulse-check"}]'
EXISTING_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_EXISTING_LABELS_JSON=${EXISTING_LABELS}" "$HELPER" apply --repo owner/aidevops 2>&1)
EXISTING_CAPTURE=$(<"${TEST_ROOT}/capture.txt")
assert_contains "existing labels still allow issue filing" "pulse-check: filed" "$EXISTING_OUT"
assert_not_contains "existing label metadata is not overwritten" "label-create=" "$EXISTING_CAPTURE"

rm -f "${TEST_ROOT}/capture.txt" "${TEST_ROOT}/capture.txt.body"
FAILED_LABEL_OUT=$(env "${COMMON_ENV[@]}" "PULSE_CHECK_FAIL_LABEL=source:pulse-check" "$HELPER" apply --repo owner/aidevops 2>&1)
FAILED_LABEL_CAPTURE=$(<"${TEST_ROOT}/capture.txt")
assert_contains "required label failure is reported" "failed to ensure label source:pulse-check" "$FAILED_LABEL_OUT"
assert_not_contains "required label failure prevents issue creation" "repo=owner/aidevops" "$FAILED_LABEL_CAPTURE"

rm -f "${TEST_ROOT}/capture.txt" "${TEST_ROOT}/capture.txt.body"
FOREIGN_REPO_OUT=$(env "${COMMON_ENV[@]}" "$HELPER" apply --repo owner/product 2>&1)
assert_contains "foreign repo is rejected before issue creation" "repository does not own .agents/scripts/pulse-check-queue-scan.py" "$FOREIGN_REPO_OUT"
assert_not_contains "foreign repo receives no remediation issue" "pulse-check: filed" "$FOREIGN_REPO_OUT"

# GH#42751: ordinary narrative mentions are not dependency declarations.
parser_rc=0
python3 - "$SCRIPT_DIR" <<'PY' || parser_rc=$?
import sys
sys.path.insert(0, sys.argv[1])
import pulse_check_dependencies as dependencies

for body in (
    "A task blocked by it can close, unblocking the completion phase #901.",
    "The limit is fixed (blocked by #902); do not raise it ad hoc.",
    "Publication is blocked by the consent guard (#903); PR #904 is held.",
    "Example: `blocked-by:#905` in text.",
    "> blocked-by:#906",
):
    issue = {"number": 1, "body": body}
    assert dependencies._declared_dependency_refs(issue, set()) == (set(), set()), body

for body in (
    "blocked-by:t123,#901",
    "**Blocked by:** `t123`, #901",
    "- **Blocked by:** `t123`, #901",
    "Intro\n + **BLOCKED BY**: `t123`, #901\r\nEnd",
):
    issue = {"number": 1, "body": body}
    assert dependencies._declared_dependency_refs(issue, set()) == ({"123"}, {901}), body

issue = {"number": 1, "body": "Narrative blocked by #999"}
assert dependencies._declared_dependency_refs(
    issue, {"blocked-by:t123", "blocked-by:#901"}
) == ({"123"}, {901})
PY
assert_eq "dependency parser ignores prose but retains structured fields and labels" "0" "$parser_rc"

# shellcheck source=../routines/core-routines.sh
CORE_OUTPUT=$(source "$CORE_ROUTINES" && get_core_routine_entries)
assert_contains "r915 registered as core routine" "r915|x|Pulse check" "$CORE_OUTPUT"
if (
	# shellcheck source=../routines/core-routines.sh
	source "$CORE_ROUTINES" && declare -F describe_r915 >/dev/null 2>&1
); then
	assert_eq "describe_r915 function exists" "0" "0"
else
	assert_eq "describe_r915 function exists" "0" "1"
fi

printf '\n%sTests run:%s %s | %sFailures:%s %s\n' "$TEST_BLUE" "$TEST_NC" "$TESTS_RUN" "$TEST_BLUE" "$TEST_NC" "$TESTS_FAILED"
if [[ "$TESTS_FAILED" -ne 0 ]]; then
	exit 1
fi
exit 0
