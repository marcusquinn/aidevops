#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
HOME="${ROOT}/home"
PULSE_DIR="${HOME}/.aidevops/.agent-workspace/supervisor"
LOGFILE="${HOME}/.aidevops/logs/pulse.log"
WRAPPER_LOGFILE="${HOME}/.aidevops/logs/pulse-wrapper.log"
LOCKDIR="${HOME}/.aidevops/logs/pulse-wrapper.lockdir"
REPOS_JSON="${HOME}/.config/aidevops/repos.json"
mkdir -p "$PULSE_DIR" "$(dirname "$LOGFILE")" "$(dirname "$REPOS_JSON")"
printf '{"initialized_repos":[]}\n' >"$REPOS_JSON"
PULSE_FORCE_LLM=0

# shellcheck source=/dev/null
source "${SCRIPT_DIR}/worker-lifecycle-common.sh"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/pulse-dispatch-engine.sh"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/pulse-instance-lock.sh"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/pulse-watchdog.sh"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/pulse-wrapper-cycle.sh"

fail() {
	local message="$1"
	printf 'FAIL %s\n' "$message"
	return 1
}

safe_emit_output=$(
	set -euo pipefail
	for i in $(seq 1 20000); do
		_emit_stdout_line_safely "$i"
	done | sed -n '1p'
)
[[ "$safe_emit_output" == "1" ]] || fail "SIGPIPE-safe emit returned ${safe_emit_output}"

PULSE_LLM_DAILY_INTERVAL=100
PULSE_LLM_FAILURE_RETRY_INTERVAL=60
now_epoch=$(date +%s)
printf '%s\n' "$((now_epoch - 1000))" >"${PULSE_DIR}/last_llm_success_epoch"
printf '%s\n' "$((now_epoch - 10))" >"${PULSE_DIR}/last_llm_attempt_epoch"
if _should_run_llm_supervisor || [[ -f "${PULSE_DIR}/llm_trigger_mode" ]]; then
	fail "recent failed LLM attempt did not apply retry cooldown"
fi

llm_lockdir="${LOCKDIR}.llm"
dead_pid=999987
while ps -p "$dead_pid" >/dev/null 2>&1; do
	dead_pid=$((dead_pid + 1))
done
mkdir -p "$llm_lockdir"
printf '%s\n' "$dead_pid" >"${llm_lockdir}/pid"
_pulse_maybe_run_llm_supervisor || fail "skip-cycle stale LLM lock cleanup returned non-zero"
[[ ! -d "$llm_lockdir" ]] || fail "skip-cycle stale LLM lock cleanup left a reclaimed lock behind"
grep -q "Stale LLM lockdir detected (owner PID ${dead_pid} is dead)" "$WRAPPER_LOGFILE" || fail "skip-cycle stale LLM lock cleanup did not log stale owner"

printf '%s\n' "$((now_epoch - 120))" >"${PULSE_DIR}/last_llm_attempt_epoch"
_should_run_llm_supervisor || fail "old failed LLM attempt did not permit retry"
[[ "$(cat "${PULSE_DIR}/llm_trigger_mode")" == "daily_sweep" ]] || fail "retry trigger was not daily_sweep"

rm -f "${PULSE_DIR}/last_llm_attempt_epoch" "${PULSE_DIR}/last_llm_success_epoch" "${PULSE_DIR}/last_llm_run_epoch"
_pulse_record_llm_attempt "daily_sweep"
_pulse_record_llm_failure "daily_sweep" "7"
[[ -f "${PULSE_DIR}/last_llm_attempt_epoch" ]] || fail "attempt timestamp missing"
[[ ! -f "${PULSE_DIR}/last_llm_success_epoch" && ! -f "${PULSE_DIR}/last_llm_run_epoch" ]] || fail "failure wrote success timestamp"
_pulse_record_llm_success "daily_sweep"
[[ -f "${PULSE_DIR}/last_llm_success_epoch" && -f "${PULSE_DIR}/last_llm_run_epoch" ]] || fail "success timestamps missing"

now_epoch=$(date +%s)
daily_epoch=$((now_epoch - 1000))
printf '%s\n' "$daily_epoch" >"${PULSE_DIR}/last_daily_sweep_success_epoch"
printf '%s 0 0\n' "$now_epoch" >"${PULSE_DIR}/backlog_snapshot.txt"
_pulse_record_llm_success "stall"
_should_run_llm_supervisor || fail "successful stall run postponed an overdue daily sweep"
[[ "$(<"${PULSE_DIR}/llm_trigger_mode")" == daily_sweep ]] || fail "overdue sweep did not select daily mode"
[[ "$(<"${PULSE_DIR}/last_daily_sweep_success_epoch")" == "$daily_epoch" ]] || fail "stall changed daily completion evidence"
_pulse_record_llm_success "first_run"
[[ "$(<"${PULSE_DIR}/last_daily_sweep_success_epoch")" == "$daily_epoch" ]] || fail "first-run changed daily completion evidence"
_pulse_record_llm_failure "daily_sweep" 7
[[ "$(<"${PULSE_DIR}/last_daily_sweep_success_epoch")" == "$daily_epoch" ]] || fail "failed daily sweep advanced completion evidence"
mv "${PULSE_DIR}/last_llm_success_epoch" "${PULSE_DIR}/saved-success"
mkdir "${PULSE_DIR}/last_llm_success_epoch"
if _pulse_record_llm_success "daily_sweep" 2>/dev/null; then
	fail "generic success write failure was ignored"
fi
[[ "$(<"${PULSE_DIR}/last_daily_sweep_success_epoch")" == "$daily_epoch" ]] || fail "partial state write advanced daily cadence"
rmdir "${PULSE_DIR}/last_llm_success_epoch"
mv "${PULSE_DIR}/saved-success" "${PULSE_DIR}/last_llm_success_epoch"
_pulse_record_llm_success "daily_sweep"
[[ "$(<"${PULSE_DIR}/last_daily_sweep_success_epoch")" -ge "$now_epoch" ]] || fail "successful daily sweep did not advance its own clock"
if _should_run_llm_supervisor; then
	fail "recent daily success triggered another sweep with unchanged fresh backlog"
fi

# GH#43626: exercise the detached handoff, real negative cache and stall
# decision together. Keep the synthetic runner deadline inside the test HOME.
(
	PULSE_LLM_STALL_THRESHOLD=1
	REPOS_JSON="${ROOT}/stall-repos.json"
	printf '%s\n' '{"initialized_repos":[{"slug":"org/project","pulse":true}]}' >"$REPOS_JSON"
	_PULSE_DISPATCH_ENGINE_SCRIPT_DIR="$ROOT"
	printf '%s\n' "[[ \$3 == 2 ]] || exit 1" "echo \"runner_capability_unmet reason=source_cooldown until=\$wake\"" >"${ROOT}/runner-source-cooldown-helper.sh"
	export wake=$((now_epoch + 120))
	ranked=$(jq -nc '[1,2] | map({number:.,repo_slug:"org/project",product_discovery_complete:true,
		createdAt:"2026-01-01T00:00:00Z",updatedAt:"2026-01-02T00:00:00Z"})')
	_dispatch_negative_cache_record "$(jq -c '.[0]' <<<"$ranked")" terminal_blocker_circuit
	_dispatch_publish_stall_candidates "$now_epoch" "$ranked"
	gh_issue_list() {
		if [[ "$*" == *--jq* ]]; then printf '2\n'; else printf '%s\n' "$ranked"; fi
		return 0
	}
	gh_pr_list() {
		if [[ "$*" == *--jq* ]]; then printf '1\n'; else printf '%s\n' "$fixture_prs"; fi
		return 0
	}
	fixture_prs='[{"labels":[{"name":"hold-for-review"}]}]'
	printf '1 2 1\n' >"${PULSE_DIR}/backlog_snapshot.txt"
	if _should_run_llm_supervisor; then fail "held and cooled candidates triggered stall"; fi
	grep -Fq "all candidates gated (earliest_wake=${wake})" "$LOGFILE" || fail "missing earliest wake"
	[[ "$(<"${PULSE_DIR}/backlog_snapshot.txt")" == "1 2 1" ]] || fail "suppression postponed retry"
	wake=$((now_epoch - 1))
	_should_run_llm_supervisor || fail "expired source cooldown suppressed stall"
	[[ "$(<"${PULSE_DIR}/llm_trigger_mode")" == stall ]] || fail "expired gate did not select stall"
	wake=$((now_epoch + 120))
	fixture_prs='[{"mergeable":"MERGEABLE","reviewDecision":"APPROVED"}]'
	if _pulse_stall_all_gated; then fail "merge-ready PR suppressed stall"; fi
	fixture_prs='[]'
	_pulse_stall_all_gated || fail "empty PR backlog did not permit suppression"
	ranked=$(jq -c '.[0].updatedAt="2026-01-03T00:00:00Z"' <<<"$ranked")
	if _pulse_stall_all_gated; then fail "revised candidate suppressed stall"; fi
	_dispatch_publish_stall_candidates "$now_epoch" "$ranked"
	if _pulse_stall_all_gated; then fail "runnable candidate suppressed stall"; fi
	_dispatch_exact_pr_rest_json() {
		printf '%s\n' '{"state":"open","updated_at":"2026-01-03T00:00:00Z","head":{"sha":"abc"},"labels":[{"name":"hold-for-review"}]}'
		return 0
	}
	fixture_prs='[{"number":3,"labels":[{"name":"hold-for-review"}]}]'
	_dispatch_negative_cache_record "$(jq -c '.[0]' <<<"$ranked")" dedup_pr_evidence 3
	_pulse_stall_all_gated || fail "current PR hold did not permit suppression"
	_dispatch_publish_stall_candidates "$((now_epoch - 901))" "$ranked"
	if _pulse_stall_all_gated; then fail "stale census suppressed stall"; fi
	rm -f "${PULSE_DIR}/stall-candidates.json"
)

# GH#43744: verify stall gate reason logging, narrow no-auto-dispatch exemption,
# fail-open checks, and unchanged daily-sweep/blocker-recovery triggers.
(
	PULSE_LLM_STALL_THRESHOLD=1
	REPOS_JSON="${ROOT}/stall-repos-43744.json"
	printf '%s\n' '{"initialized_repos":[{"slug":"org/project","pulse":true}]}' >"$REPOS_JSON"
	_PULSE_DISPATCH_ENGINE_SCRIPT_DIR="$ROOT"
	printf '%s\n' "[[ \$3 == 2 ]] || exit 1" "echo \"runner_capability_unmet reason=source_cooldown until=\$wake\"" >"${ROOT}/runner-source-cooldown-helper.sh"
	export wake=$((now_epoch + 120))
	saved_daily=$(<"${PULSE_DIR}/last_daily_sweep_success_epoch")
	saved_backlog=$(<"${PULSE_DIR}/backlog_snapshot.txt")
	ranked=$(jq -nc '[1,2] | map({number:.,repo_slug:"org/project",product_discovery_complete:true,
		createdAt:"2026-01-01T00:00:00Z",updatedAt:"2026-01-02T00:00:00Z",labels:[]})')
	future_iso=$(jq -nr --argjson t "$((now_epoch + 60))" '$t | todateiso8601')
	_dispatch_negative_cache_record "$(jq -c '.[0]' <<<"$ranked")" terminal_blocker_circuit

	fixture_issues="$ranked"
	fixture_prs='[{"number":10,"labels":[{"name":"hold-for-review"}]}]'
	fail_issue_api=0
	fail_pr_api=0
	replace_snapshot_during_pr=0

	# Enforce that live issue reads actually request labels (strip labels if omitted).
	gh_issue_list() {
		if [[ "$*" == *--jq* ]]; then
			printf '2\n'
			return 0
		fi
		[[ "$fail_issue_api" == 0 ]] || return 1
		if [[ "$*" == *labels* ]]; then
			printf '%s\n' "$fixture_issues"
		else
			jq -c 'map(del(.labels))' <<<"$fixture_issues"
		fi
		return 0
	}
	gh_pr_list() {
		if [[ "$*" == *--jq* ]]; then
			printf '1\n'
			return 0
		fi
		[[ "$fail_pr_api" == 0 ]] || return 1
		if [[ "$replace_snapshot_during_pr" == 1 ]]; then
			printf '%s\n' '{"captured_at":1,"candidates":[]}' >"${PULSE_DIR}/stall-candidates.json"
		fi
		printf '%s\n' "$fixture_prs"
		return 0
	}

	assert_stall_open() {
		local expected_reason="$1" label="$2" log_before=0 new_lines="" open_count=0
		rm -f "${PULSE_DIR}/llm_trigger_mode"
		printf '1 2 1\n' >"${PULSE_DIR}/backlog_snapshot.txt"
		log_before=$(wc -l <"$LOGFILE")
		_should_run_llm_supervisor || fail "${label}: did not trigger supervisor"
		[[ "$(<"${PULSE_DIR}/llm_trigger_mode")" == "stall" ]] || fail "${label}: trigger was not stall"
		new_lines=$(tail -n "+$((log_before + 1))" "$LOGFILE")
		open_count=$(grep -c "LLM supervisor: stall gate open reason=" <<<"$new_lines" || true)
		[[ "$open_count" == "1" ]] || fail "${label}: expected 1 gate-open log line, got ${open_count}"
		grep -Fq "LLM supervisor: stall gate open reason=${expected_reason}" <<<"$new_lines" ||
			fail "${label}: expected reason=${expected_reason}, got: ${new_lines}"
		return 0
	}

	assert_stall_suppressed() {
		local label="$1" log_before=0 new_lines=""
		rm -f "${PULSE_DIR}/llm_trigger_mode"
		printf '1 2 1\n' >"${PULSE_DIR}/backlog_snapshot.txt"
		log_before=$(wc -l <"$LOGFILE")
		if _should_run_llm_supervisor; then
			fail "${label}: unexpectedly triggered supervisor"
		fi
		[[ ! -f "${PULSE_DIR}/llm_trigger_mode" ]] || fail "${label}: wrote trigger mode while suppressed"
		[[ "$(<"${PULSE_DIR}/backlog_snapshot.txt")" == "1 2 1" ]] || fail "${label}: suppression advanced backlog snapshot"
		new_lines=$(tail -n "+$((log_before + 1))" "$LOGFILE")
		grep -Fq "LLM supervisor: stall trigger suppressed" <<<"$new_lines" || fail "${label}: missing suppression log"
		if grep -Fq "LLM supervisor: stall gate open reason=" <<<"$new_lines"; then
			fail "${label}: logged gate-open reason while suppressed"
		fi
		return 0
	}

	# GH#43782: an empty snapshot still needs positive coverage, live
	# arrivals/PR checks and the final replacement check.
	(
		local_repos='["org/project"]'
		fixture_issues=$(jq -c 'map(.labels = [{name:"status:blocked"}])' <<<"$ranked")
		if _dispatch_publish_stall_candidates "$now_epoch" '[]'; then fail "uncertified empty scan published"; fi
		assert_stall_open snapshot_missing "uncertified empty scan"
		_dispatch_publish_stall_candidates "$now_epoch" '[]' '["org/other"]'
		assert_stall_open snapshot_invalid "managed set changed after empty scan"
		_dispatch_publish_stall_candidates "$now_epoch" '[]' "$local_repos"
		assert_stall_suppressed "complete empty scan with held backlog"
		(fixture_prs='[{"number":10,"isDraft":false,"mergeable":"MERGEABLE"}]'; assert_stall_open pr_not_held "ready PR after empty scan")
		(fixture_issues=$(jq -c --arg ts "$future_iso" '.[0] |= (.updatedAt=$ts | .labels=[])' <<<"$fixture_issues"); assert_stall_open issue_changed "arrival after empty scan")
		replace_snapshot_during_pr=1
		assert_stall_open snapshot_replaced "empty snapshot replaced during live checks"
	)
	_dispatch_publish_stall_candidates "$now_epoch" "$ranked"

	# Unrelated out-of-census no-auto-dispatch edit stays suppressed.
	fixture_issues=$(jq -c --arg ts "$future_iso" \
		'. + [{number:99,updatedAt:$ts,labels:[{name:"no-auto-dispatch"}]}]' <<<"$ranked")
	assert_stall_suppressed "unrelated no-auto-dispatch edit"
	gate_stdout=$(_pulse_stall_all_gated)
	[[ -z "$gate_stdout" ]] || fail "suppressed gate wrote to stdout: ${gate_stdout}"

	# Inverse hold-removal (no-auto-dispatch removed) opens the gate.
	fixture_issues=$(jq -c --arg ts "$future_iso" \
		'. + [{number:99,updatedAt:$ts,labels:[]}]' <<<"$ranked")
	assert_stall_open "issue_changed" "hold removed on out-of-census issue"

	# Unknown eligibility (labels absent) on edited out-of-census issue fails open.
	fixture_issues=$(jq -c --arg ts "$future_iso" \
		'. + [{number:99,updatedAt:$ts}]' <<<"$ranked")
	assert_stall_open "issue_changed" "unknown eligibility on edited issue"

	# Non-exempt label on edited out-of-census issue still opens the gate.
	fixture_issues=$(jq -c --arg ts "$future_iso" \
		'. + [{number:99,updatedAt:$ts,labels:[{name:"hold-for-review"}]}]' <<<"$ranked")
	assert_stall_open "issue_changed" "non-exempt label edit"

	# Newly dispatchable issue opens the gate.
	fixture_issues=$(jq -c --arg ts "$future_iso" \
		'. + [{number:100,updatedAt:$ts,labels:[{name:"auto-dispatch"}]}]' <<<"$ranked")
	assert_stall_open "issue_changed" "new runnable issue"

	# Changed ranked candidate opens the gate even if no-auto-dispatch is added.
	fixture_issues=$(jq -c --arg ts "$future_iso" \
		'.[0].updatedAt=$ts | .[0].labels=[{name:"no-auto-dispatch"}]' <<<"$ranked")
	assert_stall_open "issue_changed" "changed ranked candidate with no-auto-dispatch"
	fixture_issues="$ranked"

	# Missing snapshot opens the gate with clean stdout.
	rm -f "${PULSE_DIR}/stall-candidates.json"
	gate_stdout=$(_pulse_stall_all_gated || true)
	[[ -z "$gate_stdout" ]] || fail "open gate wrote to stdout: ${gate_stdout}"
	assert_stall_open "snapshot_missing" "missing snapshot"

	# Partial/truncated snapshot opens the gate.
	printf '{"captured_at":%s,"candidates":[' "$now_epoch" >"${PULSE_DIR}/stall-candidates.json"
	assert_stall_open "snapshot_invalid" "partial snapshot"

	# A valid held census cannot justify suppression when the file contains
	# another document, even one that would be filtered out by the schema.
	_dispatch_publish_stall_candidates "$now_epoch" "$ranked"
	printf '\n{}\n' >>"${PULSE_DIR}/stall-candidates.json"
	assert_stall_open "snapshot_invalid" "extra snapshot document"

	# Stale/expired snapshot opens the gate.
	_dispatch_publish_stall_candidates "$((now_epoch - 901))" "$ranked"
	assert_stall_open "snapshot_stale" "stale snapshot"

	# Snapshot replaced during evaluation opens the gate.
	_dispatch_publish_stall_candidates "$now_epoch" "$ranked"
	replace_snapshot_during_pr=1
	assert_stall_open "snapshot_replaced" "replaced snapshot"
	replace_snapshot_during_pr=0
	_dispatch_publish_stall_candidates "$now_epoch" "$ranked"

	# Failed issue and PR API reads fail open.
	fail_issue_api=1
	assert_stall_open "read_failed" "failed issue API"
	fail_issue_api=0
	fail_pr_api=1
	assert_stall_open "read_failed" "failed PR API"
	fail_pr_api=0

	# Truncated PR read (200 limit reached) fails open.
	fixture_prs=$(jq -nc '[range(200) | {number:(.+1),labels:[{name:"hold-for-review"}]}]')
	assert_stall_open "read_failed" "truncated PR list"

	# Merge-ready PR opens the gate.
	fixture_prs='[{"number":10,"mergeable":"MERGEABLE","reviewDecision":"APPROVED"}]'
	assert_stall_open "pr_not_held" "merge-ready PR"
	fixture_prs='[{"number":10,"labels":[{"name":"hold-for-review"}]}]'

	# Expired cooldown opens the gate.
	wake=$((now_epoch - 1))
	assert_stall_open "candidate_not_held" "expired candidate cooldown"
	wake=$((now_epoch + 120))

	# Daily-sweep and blocker-recovery triggers remain unchanged while stall is suppressed.
	assert_stall_suppressed "held baseline before non-stall triggers"
	_pulse_blocker_recovery_due() {
		_pulse_write_trigger_mode "blocker_recovery"
		return 0
	}
	rm -f "${PULSE_DIR}/llm_trigger_mode"
	_should_run_llm_supervisor || fail "blocker recovery trigger blocked by held stall gate"
	[[ "$(<"${PULSE_DIR}/llm_trigger_mode")" == "blocker_recovery" ]] || fail "blocker recovery mode changed"
	_pulse_blocker_recovery_due() { return 1; }
	printf '%s\n' "$((now_epoch - 1000))" >"${PULSE_DIR}/last_daily_sweep_success_epoch"
	rm -f "${PULSE_DIR}/llm_trigger_mode"
	_should_run_llm_supervisor || fail "daily sweep trigger blocked by held stall gate"
	[[ "$(<"${PULSE_DIR}/llm_trigger_mode")" == "daily_sweep" ]] || fail "daily sweep mode changed"

	printf '%s\n' "$saved_daily" >"${PULSE_DIR}/last_daily_sweep_success_epoch"
	printf '%s\n' "$saved_backlog" >"${PULSE_DIR}/backlog_snapshot.txt"
	rm -f "${PULSE_DIR}/stall-candidates.json" "${PULSE_DIR}/llm_trigger_mode"
)

# Migration may reuse a positively identified daily completion, not a stall.
rm -f "${PULSE_DIR}/last_daily_sweep_success_epoch"
if _should_run_llm_supervisor; then
	fail "known legacy daily completion was ignored"
fi
_pulse_record_llm_success "stall"
_should_run_llm_supervisor || fail "legacy stall completion suppressed first independently tracked daily sweep"

# Preserve direct child failure through the watchdog and actual run_pulse()
# boundary, so _pulse_maybe_run_llm_supervisor never advances success state.
PULSE_COLD_START_TIMEOUT=60
PULSE_COLD_START_TIMEOUT_UNDERFILLED=60
HEADLESS_RUNTIME_HELPER=false
PIDFILE="${PULSE_DIR}/pulse.pid"
STATE_FILE="${PULSE_DIR}/state.md"
PULSE_MODEL=""
( exit 7 ) &
failed_child_pid=$!
if _run_pulse_watchdog "$failed_child_pid" "$(date +%s)" "$PULSE_COLD_START_TIMEOUT"; then
	fail "watchdog converted failed child exit to success"
fi

dead_pid=999987
while ps -p "$dead_pid" >/dev/null 2>&1; do
	dead_pid=$((dead_pid + 1))
done
if _run_pulse_watchdog "$dead_pid" "$(date +%s)" "$PULSE_COLD_START_TIMEOUT"; then
	fail "watchdog converted unreapable child to success"
fi

_check_watchdog_conditions() {
	printf '%s\n' "STOP_FLAG:test watchdog stop" "0" "0" "false" "0"
	return 0
}
_kill_tree() {
	kill "$1" 2>/dev/null || true
	return 0
}
sleep 30 &
watched_child_pid=$!
if _run_pulse_watchdog "$watched_child_pid" "$(date +%s)" "$PULSE_COLD_START_TIMEOUT"; then
	fail "watchdog stop returned success"
fi
unset -f _check_watchdog_conditions _kill_tree

rm -f "${PULSE_DIR}/last_llm_success_epoch" "${PULSE_DIR}/last_llm_run_epoch" \
	"${PULSE_DIR}/last_daily_sweep_success_epoch"
PULSE_FORCE_LLM=1
_compute_initial_underfill() {
	printf '0\n0\n'
	return 0
}
_run_early_exit_recycle_loop() {
	return 0
}
_pulse_maybe_run_llm_supervisor || fail "failed supervisor run returned non-zero from cleanup wrapper"
[[ ! -f "${PULSE_DIR}/last_llm_success_epoch" && ! -f "${PULSE_DIR}/last_llm_run_epoch" ]] || \
	fail "failed run advanced generic success timestamps"
[[ ! -f "${PULSE_DIR}/last_daily_sweep_success_epoch" ]] || fail "failed run advanced daily success timestamp"
grep -q "LLM supervisor failed" "$LOGFILE" || fail "failed run was not recorded as a failure"
grep -q '^IDLE:' "$PIDFILE" || fail "failed run did not preserve IDLE sentinel"

# GH#39682: deploy reconciliation drains a supervising earlier-bundle wrapper
# through its owned LLM lock; only the named owner skips the recycle fill.
recycle_ran=0
_run_early_exit_recycle_loop() {
	recycle_ran=1
	return 0
}
run_pulse() {
	printf 'owner=%s\nbundle=bundle-next\n' "$$" >"${LOCKDIR}.llm/drain_requested"
	return 0
}
_pulse_maybe_run_llm_supervisor || fail "drained supervisor run returned non-zero"
[[ "$recycle_ran" == 0 ]] || fail "drained supervisor ran the early-exit recycle fill"
grep -q "supervisor drain requested; activated bundle bundle-next" "$LOGFILE" || fail "supervisor drain skip was not logged"
[[ ! -d "${LOCKDIR}.llm" ]] || fail "drained supervisor left its LLM lock behind"
run_pulse() {
	printf 'owner=1\nbundle=bundle-next\n' >"${LOCKDIR}.llm/drain_requested"
	return 0
}
_pulse_maybe_run_llm_supervisor || fail "supervisor run with a foreign drain marker returned non-zero"
[[ "$recycle_ran" == 1 ]] || fail "foreign supervisor drain marker suppressed the recycle fill"

printf 'PASS pulse SIGPIPE and LLM state regressions\n'
