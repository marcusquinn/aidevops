#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-dispatch-min-concurrency.sh — t3418 regression tests for the minimum
# pulse worker concurrency floor under runtime launch throttling.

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
mkdir -p "${HOME}/.aidevops/logs" "${HOME}/.aidevops/.agent-workspace/headless-runtime"
export LOGFILE="${HOME}/.aidevops/logs/pulse.log"
export STOP_FLAG="${HOME}/.aidevops/logs/stop"
: >"$LOGFILE"

TEST_BIN="${TEST_ROOT}/bin"
mkdir -p "$TEST_BIN"
cat >"${TEST_BIN}/gh" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "api" && "$2" == "-i" && "$3" == "user" ]]; then
	printf 'HTTP/2 200\r\nx-ratelimit-resource: core\r\nx-ratelimit-limit: 5000\r\nx-ratelimit-remaining: 4999\r\nx-ratelimit-reset: %s\r\n\r\n{}\n' "$(($(date +%s) + 3600))"
	exit 0
fi
printf '{}\n'
exit 0
EOF
chmod +x "${TEST_BIN}/gh"
export PATH="${TEST_BIN}:$PATH"

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../pulse-capacity.sh
source "${SCRIPT_DIR}/pulse-capacity.sh"
# shellcheck source=../pulse-dispatch-engine.sh
source "${SCRIPT_DIR}/pulse-dispatch-engine.sh"
# shellcheck source=../pulse-dispatch-worker-launch.sh
source "${SCRIPT_DIR}/pulse-dispatch-worker-launch.sh"
# shellcheck source=../pulse-capacity-alloc.sh
source "${SCRIPT_DIR}/pulse-capacity-alloc.sh"

# Deterministic RAM admission (GH#35537): never read the host's live memory.
# Cases needing exhausted RAM set TEST_RAM_SLOTS=0 explicitly.
_pulse_ram_admission() {
	printf '%s 131072 0 0\n' "${TEST_RAM_SLOTS:-64}"
	return 0
}

get_max_workers_target() {
	printf '%s\n' "${TEST_MAX_WORKERS:-1}"
	return 0
}

count_active_workers() {
	if [[ -n "${TEST_ACTIVE_WORKERS_SEQUENCE_FILE:-}" && -f "$TEST_ACTIVE_WORKERS_SEQUENCE_FILE" ]]; then
		local next remaining_file
		next=$(awk 'NR==1 {print; exit}' "$TEST_ACTIVE_WORKERS_SEQUENCE_FILE" 2>/dev/null)
		remaining_file="${TEST_ACTIVE_WORKERS_SEQUENCE_FILE}.next"
		awk 'NR>1 {print}' "$TEST_ACTIVE_WORKERS_SEQUENCE_FILE" >"$remaining_file" 2>/dev/null || : >"$remaining_file"
		mv "$remaining_file" "$TEST_ACTIVE_WORKERS_SEQUENCE_FILE"
		[[ -n "$next" ]] || next="${TEST_ACTIVE_WORKERS:-0}"
		printf '%s\n' "$next"
		return 0
	fi
	if [[ -n "${TEST_ACTIVE_WORKERS_SEQUENCE:-}" ]]; then
		local next="${TEST_ACTIVE_WORKERS_SEQUENCE%% *}"
		if [[ "$TEST_ACTIVE_WORKERS_SEQUENCE" == *" "* ]]; then
			TEST_ACTIVE_WORKERS_SEQUENCE="${TEST_ACTIVE_WORKERS_SEQUENCE#* }"
		else
			TEST_ACTIVE_WORKERS_SEQUENCE=""
		fi
		printf '%s\n' "$next"
		return 0
	fi
	printf '%s\n' "${TEST_ACTIVE_WORKERS:-0}"
	return 0
}

reset_capacity_pressure_env() {
	unset PULSE_DISPATCH_CAPACITY_PROVIDER PULSE_DISPATCH_CAPACITY_MODEL PULSE_MODEL || true
	unset PULSE_DISPATCH_STAGGER_LOAD_PER_CPU PULSE_DISPATCH_STAGGER_RECENT_FAILURES || true
	unset PULSE_DISPATCH_STAGGER_RECENT_RATE_LIMITS PULSE_DISPATCH_PROVIDER_BACKOFF_ACTIVE || true
	unset PULSE_DISPATCH_CAPACITY_RECENT_FAILURES PULSE_DISPATCH_CAPACITY_RECENT_RATE_LIMITS || true
	unset PULSE_DISPATCH_CAPACITY_RECENT_SERVICE_INTERRUPTS || true
	unset PULSE_DISPATCH_CAPACITY_RECENT_PROVIDER_5XX || true
	unset PULSE_DISPATCH_CAPACITY_RECENT_PROGRESS_HEARTBEATS || true
	unset PULSE_PROVIDER_ACCOUNT_SLOT_MULTIPLIER PULSE_DISPATCH_OAUTH_POOL_FILE || true
	unset -f config_get 2>/dev/null || true
	rm -f "${HOME}/.aidevops/oauth-pool.json"
	return 0
}

test_capacity_raises_soft_cap_to_floor() {
	reset_capacity_pressure_env
	TEST_MAX_WORKERS=1
	TEST_ACTIVE_WORKERS=2
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	unset _DISPATCH_MIN_WORKER_FLOOR_ACTIVE || true
	local result capacity_file
	capacity_file=$(mktemp)
	_dispatch_compute_capacity >"$capacity_file"
	result=$(<"$capacity_file")
	rm -f "$capacity_file"
	if [[ "$result" == "6 2 4" && "${_DISPATCH_MIN_WORKER_FLOOR_ACTIVE:-0}" == "1" ]]; then
		print_result "capacity: raises max_workers to floor while active below floor" 0
	else
		print_result "capacity: raises max_workers to floor while active below floor" 1 "result=${result} floor_active=${_DISPATCH_MIN_WORKER_FLOOR_ACTIVE:-unset}"
	fi
	return 0
}

test_capacity_reads_min_floor_from_config_default() {
	reset_capacity_pressure_env
	TEST_MAX_WORKERS=1
	TEST_ACTIVE_WORKERS=2
	unset AIDEVOPS_MIN_WORKER_CONCURRENCY || true
	config_get() {
		local dotpath="$1" default="${2:-}"
		if [[ "$dotpath" == "orchestration.min_worker_concurrency" ]]; then
			printf '7\n'
		else
			printf '%s\n' "$default"
		fi
		return 0
	}
	unset _DISPATCH_MIN_WORKER_FLOOR_ACTIVE || true
	local result capacity_file
	capacity_file=$(mktemp)
	_dispatch_compute_capacity >"$capacity_file"
	result=$(<"$capacity_file")
	rm -f "$capacity_file"
	if [[ "$result" == "7 2 5" && "${_DISPATCH_MIN_WORKER_FLOOR_ACTIVE:-0}" == "1" ]]; then
		print_result "capacity: reads minimum worker floor from config default" 0
	else
		print_result "capacity: reads minimum worker floor from config default" 1 "result=${result} floor_active=${_DISPATCH_MIN_WORKER_FLOOR_ACTIVE:-unset}"
	fi
	unset -f config_get 2>/dev/null || true
	return 0
}

test_capacity_respects_existing_higher_cap() {
	reset_capacity_pressure_env
	TEST_MAX_WORKERS=10
	TEST_ACTIVE_WORKERS=2
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	unset _DISPATCH_MIN_WORKER_FLOOR_ACTIVE || true
	local result capacity_file
	capacity_file=$(mktemp)
	_dispatch_compute_capacity >"$capacity_file"
	result=$(<"$capacity_file")
	rm -f "$capacity_file"
	if [[ "$result" == "10 2 8" && "${_DISPATCH_MIN_WORKER_FLOOR_ACTIVE:-0}" == "1" ]]; then
		print_result "capacity: existing max cap still wins above floor" 0
	else
		print_result "capacity: existing max cap still wins above floor" 1 "result=${result} floor_active=${_DISPATCH_MIN_WORKER_FLOOR_ACTIVE:-unset}"
	fi
	return 0
}

test_capacity_high_load_is_advisory_only() {
	reset_capacity_pressure_env
	TEST_MAX_WORKERS=12
	TEST_ACTIVE_WORKERS=1
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	PULSE_DISPATCH_STAGGER_LOAD_PER_CPU=99
	unset _DISPATCH_MIN_WORKER_FLOOR_ACTIVE || true
	local result capacity_file
	capacity_file=$(mktemp)
	_dispatch_compute_capacity >"$capacity_file"
	result=$(<"$capacity_file")
	rm -f "$capacity_file"
	if [[ "$result" == "12 1 11" && "${_DISPATCH_MIN_WORKER_FLOOR_ACTIVE:-0}" == "1" ]]; then
		print_result "capacity: high load remains advisory and preserves healthy floor" 0
	else
		print_result "capacity: high load remains advisory and preserves healthy floor" 1 "result=${result} floor_active=${_DISPATCH_MIN_WORKER_FLOOR_ACTIVE:-unset}"
	fi
	return 0
}

test_capacity_uses_configured_provider_account_multiplier() {
	reset_capacity_pressure_env
	TEST_MAX_WORKERS=10
	TEST_ACTIVE_WORKERS=1
	AIDEVOPS_MIN_WORKER_CONCURRENCY=0
	PULSE_MODEL="openai/gpt-5.5"
	cat >"${HOME}/.aidevops/oauth-pool.json" <<'JSON'
{"openai":[{"status":"idle"}]}
JSON
	config_get() {
		local dotpath="$1" default="${2:-}"
		if [[ "$dotpath" == "orchestration.provider_account_slot_multiplier" ]]; then
			printf '4\n'
		else
			printf '%s\n' "$default"
		fi
		return 0
	}
	local result capacity_file
	capacity_file=$(mktemp)
	_dispatch_compute_capacity >"$capacity_file"
	result=$(<"$capacity_file")
	rm -f "$capacity_file"
	if [[ "$result" == "4 1 3" ]]; then
		print_result "capacity: config multiplier caps provider account slots" 0
	else
		print_result "capacity: config multiplier caps provider account slots" 1 "result=${result}"
	fi
	return 0
}

test_capacity_env_multiplier_overrides_config() {
	reset_capacity_pressure_env
	TEST_MAX_WORKERS=10
	TEST_ACTIVE_WORKERS=1
	AIDEVOPS_MIN_WORKER_CONCURRENCY=0
	PULSE_MODEL="openai/gpt-5.5"
	PULSE_PROVIDER_ACCOUNT_SLOT_MULTIPLIER=3
	cat >"${HOME}/.aidevops/oauth-pool.json" <<'JSON'
{"openai":[{"status":"idle"}]}
JSON
	config_get() {
		local dotpath="$1" default="${2:-}"
		if [[ "$dotpath" == "orchestration.provider_account_slot_multiplier" ]]; then
			printf '4\n'
		else
			printf '%s\n' "$default"
		fi
		return 0
	}
	local result capacity_file
	capacity_file=$(mktemp)
	_dispatch_compute_capacity >"$capacity_file"
	result=$(<"$capacity_file")
	rm -f "$capacity_file"
	if [[ "$result" == "3 1 2" ]]; then
		print_result "capacity: env multiplier overrides config multiplier" 0
	else
		print_result "capacity: env multiplier overrides config multiplier" 1 "result=${result}"
	fi
	return 0
}

test_capacity_defaults_single_account_to_max_cap() {
	reset_capacity_pressure_env
	TEST_MAX_WORKERS=24
	TEST_ACTIVE_WORKERS=0
	AIDEVOPS_MIN_WORKER_CONCURRENCY=0
	local provider result capacity_file failures
	failures=0
	for provider in openai anthropic; do
		reset_capacity_pressure_env
		TEST_MAX_WORKERS=24
		TEST_ACTIVE_WORKERS=0
		AIDEVOPS_MIN_WORKER_CONCURRENCY=0
		PULSE_MODEL="${provider}/test-model"
		cat >"${HOME}/.aidevops/oauth-pool.json" <<JSON
{"${provider}":[{"status":"idle"}]}
JSON
		capacity_file=$(mktemp)
		_dispatch_compute_capacity >"$capacity_file"
		result=$(<"$capacity_file")
		rm -f "$capacity_file"
		if [[ "$result" != "24 0 24" ]]; then
			failures=$((failures + 1))
		fi
	done
	if [[ "$failures" -eq 0 ]]; then
		print_result "capacity: one healthy account defaults to max cap for OpenAI and Anthropic" 0
	else
		print_result "capacity: one healthy account defaults to max cap for OpenAI and Anthropic" 1 "failures=${failures} last_result=${result}"
	fi
	return 0
}

# GH#36707: an exhausted planning provider must not zero global capacity when
# the worker selector would launch a healthy fallback provider.
test_capacity_falls_back_from_exhausted_provider() {
	local selector="${TEST_ROOT}/select-stub.sh" cooldown result pinned capacity_file
	printf '#!/usr/bin/env bash\nprintf "openai/test-model\\n"\n' >"$selector"
	cooldown=$((($(date +%s) + 3600) * 1000))
	reset_capacity_pressure_env
	TEST_MAX_WORKERS=24
	TEST_ACTIVE_WORKERS=0
	AIDEVOPS_MIN_WORKER_CONCURRENCY=0
	PULSE_MODEL="anthropic/test-model"
	PULSE_CAPACITY_SELECT_HELPER="$selector"
	printf '{"anthropic":[{"status":"rate-limited","cooldownUntil":%s}],"openai":[{"status":"idle"}]}\n' "$cooldown" >"${HOME}/.aidevops/oauth-pool.json"
	capacity_file=$(mktemp)
	_dispatch_compute_capacity >"$capacity_file"
	result=$(<"$capacity_file")
	PULSE_DISPATCH_CAPACITY_PROVIDER="anthropic"
	_dispatch_compute_capacity >"$capacity_file"
	pinned=$(<"$capacity_file")
	rm -f "$capacity_file"
	unset PULSE_CAPACITY_SELECT_HELPER PULSE_DISPATCH_CAPACITY_PROVIDER
	if [[ "$result" == "24 0 24" && "$pinned" == "0 0 0" ]]; then
		print_result "capacity: exhausted provider falls back to selector provider; explicit pin holds" 0
	else
		print_result "capacity: exhausted provider falls back to selector provider; explicit pin holds" 1 "fallback=${result} pinned=${pinned}"
	fi
	return 0
}

test_capacity_recent_service_interruptions_reduce_slots() {
	reset_capacity_pressure_env
	TEST_MAX_WORKERS=12
	TEST_ACTIVE_WORKERS=1
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	PULSE_DISPATCH_CAPACITY_RECENT_SERVICE_INTERRUPTS=1
	unset _DISPATCH_MIN_WORKER_FLOOR_ACTIVE || true
	local result capacity_file
	capacity_file=$(mktemp)
	_dispatch_compute_capacity >"$capacity_file"
	result=$(<"$capacity_file")
	rm -f "$capacity_file"
	if [[ "$result" == "6 1 5" && "${_DISPATCH_MIN_WORKER_FLOOR_ACTIVE:-0}" == "0" ]]; then
		print_result "capacity: service interruption pressure halves launch target" 0
	else
		print_result "capacity: service interruption pressure halves launch target" 1 "result=${result} floor_active=${_DISPATCH_MIN_WORKER_FLOOR_ACTIVE:-unset}"
	fi
	return 0
}

test_capacity_recent_progress_gets_runway_under_pressure() {
	reset_capacity_pressure_env
	TEST_MAX_WORKERS=12
	TEST_ACTIVE_WORKERS=4
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	PULSE_DISPATCH_CAPACITY_RECENT_SERVICE_INTERRUPTS=1
	PULSE_DISPATCH_CAPACITY_RECENT_PROGRESS_HEARTBEATS=2
	unset _DISPATCH_MIN_WORKER_FLOOR_ACTIVE || true
	local result capacity_file
	capacity_file=$(mktemp)
	_dispatch_compute_capacity >"$capacity_file"
	result=$(<"$capacity_file")
	rm -f "$capacity_file"
	if [[ "$result" == "4 4 0" && "${_DISPATCH_MIN_WORKER_FLOOR_ACTIVE:-0}" == "0" ]]; then
		print_result "capacity: progressing active workers get runway under pressure" 0
	else
		print_result "capacity: progressing active workers get runway under pressure" 1 "result=${result} floor_active=${_DISPATCH_MIN_WORKER_FLOOR_ACTIVE:-unset}"
	fi
	return 0
}

test_capacity_clamps_provider_cap_below_active_to_zero_available() {
	(
		reset_capacity_pressure_env
		TEST_MAX_WORKERS=8
		TEST_ACTIVE_WORKERS=4
		AIDEVOPS_MIN_WORKER_CONCURRENCY=6
		pulse_apply_provider_load_capacity_cap() {
			printf '1 0\n'
			return 0
		}
		unset _DISPATCH_MIN_WORKER_FLOOR_ACTIVE || true
		local result capacity_file
		capacity_file=$(mktemp)
		_dispatch_compute_capacity >"$capacity_file"
		result=$(<"$capacity_file")
		rm -f "$capacity_file"
		if [[ "$result" == "1 4 0" && "${_DISPATCH_MIN_WORKER_FLOOR_ACTIVE:-0}" == "0" ]]; then
			return 0
		fi
		printf 'result=%s floor_active=%s\n' "$result" "${_DISPATCH_MIN_WORKER_FLOOR_ACTIVE:-unset}" >"${TEST_ROOT}/capacity-clamp-failure.txt"
		return 1
	)
	local rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "capacity: provider cap below active clamps available to zero" 0
	else
		print_result "capacity: provider cap below active clamps available to zero" 1 "$(<"${TEST_ROOT}/capacity-clamp-failure.txt")"
	fi
	return 0
}

test_throttle_does_not_force_serial_under_floor() {
	reset_capacity_pressure_env
	_DISPATCH_THROTTLE_FILE="${HOME}/.aidevops/logs/dispatch-throttle"
	: >"$_DISPATCH_THROTTLE_FILE"
	_DISPATCH_MIN_WORKER_FLOOR_ACTIVE=1
	unset DISPATCH_MAX_PARALLEL || true
	local result
	result=$(_dispatch_max_compute_parallel 6)
	rm -f "$_DISPATCH_THROTTLE_FILE"
	if [[ "$result" == "6" ]]; then
		print_result "parallel: throttle remains soft under minimum floor" 0
	else
		print_result "parallel: throttle remains soft under minimum floor" 1 "got=${result}"
	fi
	return 0
}

test_throttle_forces_serial_above_floor() {
	reset_capacity_pressure_env
	_DISPATCH_THROTTLE_FILE="${HOME}/.aidevops/logs/dispatch-throttle"
	: >"$_DISPATCH_THROTTLE_FILE"
	_DISPATCH_MIN_WORKER_FLOOR_ACTIVE=0
	unset DISPATCH_MAX_PARALLEL || true
	local result
	result=$(_dispatch_max_compute_parallel 6)
	rm -f "$_DISPATCH_THROTTLE_FILE"
	if [[ "$result" == "1" ]]; then
		print_result "parallel: throttle still forces serial outside floor" 0
	else
		print_result "parallel: throttle still forces serial outside floor" 1 "got=${result}"
	fi
	return 0
}

test_canary_preflight_marks_floor_without_cpu_bypass() {
	local fake_helper worker_log
	fake_helper="${TEST_ROOT}/fake-headless-runtime-helper.sh"
	worker_log="${TEST_ROOT}/worker.log"
	cat >"$fake_helper" <<'EOF'
#!/usr/bin/env bash
printf 'skip_overload=%s min_floor=%s\n' \
	"${AIDEVOPS_SKIP_CANARY_OVERLOAD_CHECK:-}" \
	"${AIDEVOPS_MIN_WORKER_FLOOR_BYPASS_ACTIVE:-}"
exit 0
EOF
	chmod +x "$fake_helper"
	HEADLESS_RUNTIME_HELPER="$fake_helper"
	unset AIDEVOPS_SKIP_CANARY_OVERLOAD_CHECK AIDEVOPS_MIN_WORKER_FLOOR_BYPASS_ACTIVE || true
	TEST_ACTIVE_WORKERS=5
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	: >"$worker_log"
	_dlw_canary_preflight 100 "o/r" "$worker_log" "standard" "" >/dev/null 2>&1 || true
	if grep -q 'skip_overload= min_floor=1' "$worker_log" 2>/dev/null; then
		print_result "canary: minimum floor no longer sets CPU/load bypass" 0
	else
		print_result "canary: minimum floor no longer sets CPU/load bypass" 1 "log=$(cat "$worker_log" 2>/dev/null)"
	fi
	unset AIDEVOPS_SKIP_CANARY_OVERLOAD_CHECK AIDEVOPS_MIN_WORKER_FLOOR_BYPASS_ACTIVE || true
	TEST_ACTIVE_WORKERS=6
	: >"$worker_log"
	_dlw_canary_preflight 101 "o/r" "$worker_log" "standard" "" >/dev/null 2>&1 || true
	if grep -q 'skip_overload= min_floor=' "$worker_log" 2>/dev/null; then
		print_result "canary: at floor runs without CPU/load bypass marker" 0
	else
		print_result "canary: at floor runs without CPU/load bypass marker" 1 "log=$(cat "$worker_log" 2>/dev/null)"
	fi
	return 0
}

test_prebootstrap_ignores_deprecated_load_threshold() {
	if (
		_dlw_blocked_by_hard_stop() { return 1; }
		_dlw_opencode_storage_preflight() { return 0; }
		_dlw_hold_repeated_recovery_failures() { return 1; }
		AIDEVOPS_DISPATCH_LOAD_PREFLIGHT=1
		AIDEVOPS_DISPATCH_MAX_LOAD_PER_CPU=0
		_dlw_prebootstrap_gates 104 "o/r" '{}' "$TEST_ROOT"
	); then
		print_result "prebootstrap: deprecated load threshold cannot block dispatch" 0
	else
		print_result "prebootstrap: deprecated load threshold cannot block dispatch" 1
	fi
	return 0
}

test_apply_dispatch_refills_until_active_floor_after_partial_launch() {
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	TEST_ACTIVE_WORKERS_SEQUENCE_FILE="${TEST_ROOT}/active-sequence.txt"
	TEST_DISPATCH_CALLS_FILE="${TEST_ROOT}/dispatch-calls.txt"
	TEST_DISPATCH_RETURNS_FILE="${TEST_ROOT}/dispatch-returns.txt"
	printf '%s\n%s\n' 4 6 >"$TEST_ACTIVE_WORKERS_SEQUENCE_FILE"
	printf '%s\n' 0 >"$TEST_DISPATCH_CALLS_FILE"
	printf '%s\n%s\n' 1 2 >"$TEST_DISPATCH_RETURNS_FILE"
	AIDEVOPS_SKIP_PULSE_CURRENT_STATE_GUARDRAILS=1
	STOP_FLAG="${HOME}/.aidevops/logs/stop"
	# shellcheck disable=SC2329  # Override sourced function for this regression.
	dispatch_max() {
		local calls next remaining_file
		calls=$(<"$TEST_DISPATCH_CALLS_FILE")
		[[ "$calls" =~ ^[0-9]+$ ]] || calls=0
		printf '%s\n' "$((calls + 1))" >"$TEST_DISPATCH_CALLS_FILE"
		next=$(awk 'NR==1 {print; exit}' "$TEST_DISPATCH_RETURNS_FILE" 2>/dev/null)
		remaining_file="${TEST_DISPATCH_RETURNS_FILE}.next"
		awk 'NR>1 {print}' "$TEST_DISPATCH_RETURNS_FILE" >"$remaining_file" 2>/dev/null || : >"$remaining_file"
		mv "$remaining_file" "$TEST_DISPATCH_RETURNS_FILE"
		[[ -n "$next" ]] || next=0
		printf '%s\n' "$next"
		return 0
	}
	# shellcheck disable=SC2329  # Override sourced function to keep the test fast.
	_adaptive_launch_settle_wait() {
		return 0
	}

	apply_dispatch_max

	local dispatch_calls
	dispatch_calls=$(<"$TEST_DISPATCH_CALLS_FILE")
	if [[ "$dispatch_calls" -eq 2 ]]; then
		print_result "apply: refills minimum active-worker floor after partial launch" 0
	else
		print_result "apply: refills minimum active-worker floor after partial launch" 1 "dispatch_calls=${dispatch_calls}"
	fi
	unset TEST_ACTIVE_WORKERS_SEQUENCE_FILE TEST_DISPATCH_CALLS_FILE TEST_DISPATCH_RETURNS_FILE AIDEVOPS_SKIP_PULSE_CURRENT_STATE_GUARDRAILS
	return 0
}

test_apply_dispatch_skips_refill_when_capacity_cap_disables_floor() {
	(
		AIDEVOPS_MIN_WORKER_CONCURRENCY=6
		TEST_MAX_WORKERS=8
		TEST_ACTIVE_WORKERS=4
		TEST_DISPATCH_CALLS_FILE="${TEST_ROOT}/cap-refill-dispatch-calls.txt"
		printf '%s\n' 0 >"$TEST_DISPATCH_CALLS_FILE"
		STOP_FLAG="${HOME}/.aidevops/logs/stop"
		: >"$LOGFILE"
		pulse_apply_provider_load_capacity_cap() {
			printf '1 0\n'
			return 0
		}
		# shellcheck disable=SC2329  # Override sourced function for this regression.
		dispatch_max() {
			local calls
			calls=$(<"$TEST_DISPATCH_CALLS_FILE")
			[[ "$calls" =~ ^[0-9]+$ ]] || calls=0
			printf '%s\n' "$((calls + 1))" >"$TEST_DISPATCH_CALLS_FILE"
			printf '0\n'
			return 0
		}
		# shellcheck disable=SC2329  # Override sourced function to keep the test fast.
		_adaptive_launch_settle_wait() {
			return 0
		}

		apply_dispatch_max

		local dispatch_calls
		dispatch_calls=$(<"$TEST_DISPATCH_CALLS_FILE")
		if [[ "$dispatch_calls" -eq 1 ]] && ! grep -q 'Minimum worker floor refill:' "$LOGFILE" 2>/dev/null; then
			return 0
		fi
		printf 'dispatch_calls=%s log=%s\n' "$dispatch_calls" "$(<"$LOGFILE")" >"${TEST_ROOT}/cap-refill-failure.txt"
		return 1
	)
	local rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "apply: capacity cap disables minimum floor refill" 0
	else
		print_result "apply: capacity cap disables minimum floor refill" 1 "$(<"${TEST_ROOT}/cap-refill-failure.txt")"
	fi
	unset TEST_DISPATCH_CALLS_FILE
	return 0
}

# GH#41743: an OPEN supervisor circuit breaker pauses every launch path,
# including the minimum worker floor refill and the event refill, with one
# log line per pulse process; an overdue cooldown auto-resets and resumes.
test_supervisor_breaker_open_blocks_floor_and_cooldown_resumes() {
	(
		export SUPERVISOR_DIR="${TEST_ROOT}/supervisor"
		export CB_SKIP_GITHUB=true
		mkdir -p "$SUPERVISOR_DIR"
		AIDEVOPS_MIN_WORKER_CONCURRENCY=6
		AIDEVOPS_SKIP_PULSE_CURRENT_STATE_GUARDRAILS=1
		TEST_MAX_WORKERS=8
		TEST_ACTIVE_WORKERS=0
		TEST_DISPATCH_CALLS_FILE="${TEST_ROOT}/supervisor-breaker-dispatch-calls.txt"
		printf '%s\n' 0 >"$TEST_DISPATCH_CALLS_FILE"
		STOP_FLAG="${HOME}/.aidevops/logs/stop"
		: >"$LOGFILE"
		# shellcheck disable=SC2329  # Override sourced function for this regression.
		dispatch_max() {
			local calls
			calls=$(<"$TEST_DISPATCH_CALLS_FILE")
			[[ "$calls" =~ ^[0-9]+$ ]] || calls=0
			printf '%s\n' "$((calls + 1))" >"$TEST_DISPATCH_CALLS_FILE"
			printf '0\n'
			return 0
		}
		# shellcheck disable=SC2329  # Override sourced function to keep the test fast.
		_adaptive_launch_settle_wait() {
			return 0
		}
		local failure="" calls="" blocked_lines=""
		bash "${SCRIPT_DIR}/circuit-breaker-helper.sh" trip disk-quota "home quota near hard limit" >/dev/null 2>&1 ||
			failure="trip failed"
		apply_dispatch_max
		calls=$(<"$TEST_DISPATCH_CALLS_FILE")
		[[ -n "$failure" || "$calls" -eq 0 ]] || failure="open breaker dispatched calls=${calls}"
		if [[ -z "$failure" ]] && pulse_dispatch_breakers_allow "event_refill"; then
			failure="event_refill admitted while open"
		fi
		[[ -n "$failure" || "$PULSE_DISPATCH_BREAKER_TRIPPED" == "supervisor" ]] ||
			failure="tripped=${PULSE_DISPATCH_BREAKER_TRIPPED}"
		blocked_lines=$(grep -c 'dispatch blocked: supervisor circuit breaker OPEN (task=disk-quota, reason=home_quota_near_hard_limit)' "$LOGFILE")
		[[ -n "$failure" || "$blocked_lines" -eq 1 ]] || failure="blocked_lines=${blocked_lines}"
		# Regression: an overdue cooldown auto-resets on the next admission.
		jq '.tripped_at = "2020-01-01T00:00:00Z"' "${SUPERVISOR_DIR}/circuit-breaker.state" >"${SUPERVISOR_DIR}/state.next" &&
			mv "${SUPERVISOR_DIR}/state.next" "${SUPERVISOR_DIR}/circuit-breaker.state"
		apply_dispatch_max
		calls=$(<"$TEST_DISPATCH_CALLS_FILE")
		[[ -n "$failure" || "$calls" -ge 1 ]] || failure="cooldown did not resume dispatch calls=${calls}"
		[[ -n "$failure" || "$(jq -r '.tripped' "${SUPERVISOR_DIR}/circuit-breaker.state")" == "false" ]] ||
			failure="cooldown did not reset the breaker"
		if [[ -n "$failure" ]]; then
			printf '%s log=%s\n' "$failure" "$(<"$LOGFILE")" >"${TEST_ROOT}/supervisor-breaker-failure.txt"
			return 1
		fi
		return 0
	)
	local rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "supervisor breaker: OPEN blocks floor refill and event refill; cooldown resumes" 0
	else
		print_result "supervisor breaker: OPEN blocks floor refill and event refill; cooldown resumes" 1 \
			"$(<"${TEST_ROOT}/supervisor-breaker-failure.txt")"
	fi
	return 0
}

test_min_worker_floor_refill_uses_precomputed_counts() {
	(
		AIDEVOPS_MIN_WORKER_CONCURRENCY=6
		AIDEVOPS_SKIP_PULSE_CURRENT_STATE_GUARDRAILS=1
		STOP_FLAG="${HOME}/.aidevops/logs/stop"
		TEST_GET_MAX_CALLED_FILE="${TEST_ROOT}/precomputed-get-max-called.txt"
		TEST_COUNT_ACTIVE_CALLED_FILE="${TEST_ROOT}/precomputed-count-active-called.txt"
		get_max_workers_target() {
			printf 'called\n' >"$TEST_GET_MAX_CALLED_FILE"
			printf '1\n'
			return 0
		}
		count_active_workers() {
			printf 'called\n' >"$TEST_COUNT_ACTIVE_CALLED_FILE"
			printf '0\n'
			return 0
		}
		dispatch_max() {
			printf 'dispatch_max should not be called with active worker count at floor\n' >"${TEST_ROOT}/precomputed-dispatch-called.txt"
			return 1
		}

		_dispatch_min_worker_floor_refill 8 6

		if [[ ! -f "$TEST_GET_MAX_CALLED_FILE" && ! -f "$TEST_COUNT_ACTIVE_CALLED_FILE" && ! -f "${TEST_ROOT}/precomputed-dispatch-called.txt" ]]; then
			return 0
		fi
		printf 'get_max_called=%s count_active_called=%s dispatch_called=%s\n' \
			"$([[ -f "$TEST_GET_MAX_CALLED_FILE" ]] && printf yes || printf no)" \
			"$([[ -f "$TEST_COUNT_ACTIVE_CALLED_FILE" ]] && printf yes || printf no)" \
			"$([[ -f "${TEST_ROOT}/precomputed-dispatch-called.txt" ]] && printf yes || printf no)" >"${TEST_ROOT}/precomputed-refill-failure.txt"
		return 1
	)
	local rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "refill: precomputed counts skip worker count reads" 0
	else
		print_result "refill: precomputed counts skip worker count reads" 1 "$(<"${TEST_ROOT}/precomputed-refill-failure.txt")"
	fi
	unset TEST_GET_MAX_CALLED_FILE TEST_COUNT_ACTIVE_CALLED_FILE AIDEVOPS_SKIP_PULSE_CURRENT_STATE_GUARDRAILS
	return 0
}

test_min_worker_floor_refill_stops_after_triage_only_round() {
	(
		AIDEVOPS_MIN_WORKER_CONCURRENCY=6
		AIDEVOPS_SKIP_PULSE_CURRENT_STATE_GUARDRAILS=1
		STOP_FLAG="${HOME}/.aidevops/logs/stop"
		TEST_DISPATCH_CALLS_FILE="${TEST_ROOT}/triage-only-refill-dispatch-calls.txt"
		printf '%s\n' 0 >"$TEST_DISPATCH_CALLS_FILE"
		: >"$LOGFILE"
		pulse_apply_provider_load_capacity_cap() {
			printf '6 1\n'
			return 0
		}
		dispatch_max() {
			local calls
			calls=$(<"$TEST_DISPATCH_CALLS_FILE")
			[[ "$calls" =~ ^[0-9]+$ ]] || calls=0
			printf '%s\n' "$((calls + 1))" >"$TEST_DISPATCH_CALLS_FILE"
			echo "[pulse-wrapper] Dispatch_max complete: implementation_dispatched=0 triage_attempted=2" >>"$LOGFILE"
			printf '0\n'
			return 0
		}

		_dispatch_min_worker_floor_refill 6 2

		local dispatch_calls
		dispatch_calls=$(<"$TEST_DISPATCH_CALLS_FILE")
		if [[ "$dispatch_calls" -eq 1 ]] \
			&& grep -q 'Minimum worker floor refill stopped: dispatch_max returned 0' "$LOGFILE" 2>/dev/null; then
			return 0
		fi
		printf 'dispatch_calls=%s log=%s\n' "$dispatch_calls" "$(<"$LOGFILE")" \
			>"${TEST_ROOT}/triage-only-refill-failure.txt"
		return 1
	)
	local rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "refill: triage-only outcomes do not keep implementation refill alive" 0
	else
		print_result "refill: triage-only outcomes do not keep implementation refill alive" 1 \
			"$(<"${TEST_ROOT}/triage-only-refill-failure.txt")"
	fi
	unset TEST_DISPATCH_CALLS_FILE AIDEVOPS_SKIP_PULSE_CURRENT_STATE_GUARDRAILS
	return 0
}

# GH#39682: a supervisor drain written during a refill round stops the next
# round; without a drain the same stubs keep refilling.
test_min_worker_floor_refill_stops_on_supervisor_drain() {
	(
		AIDEVOPS_MIN_WORKER_CONCURRENCY=6
		AIDEVOPS_SKIP_PULSE_CURRENT_STATE_GUARDRAILS=1
		STOP_FLAG="${HOME}/.aidevops/logs/stop"
		drain_flag="${TEST_ROOT}/refill-llm-drain.flag"
		calls_file="${TEST_ROOT}/refill-llm-drain-calls.txt"
		: >"$LOGFILE"
		pulse_apply_provider_load_capacity_cap() { printf '6 1\n'; return 0; }
		count_active_workers() { printf '2\n'; return 0; }
		_adaptive_launch_settle_wait() { return 0; }
		_pulse_llm_drain_requested() {
			[[ -f "$drain_flag" ]] || return 1
			printf 'bundle-next\n'
			return 0
		}
		dispatch_max() {
			printf 'dispatch\n' >>"$calls_file"
			[[ -z "${TEST_SET_DRAIN:-}" ]] || : >"$drain_flag"
			printf '1\n'
			return 0
		}

		rm -f "$drain_flag"
		: >"$calls_file"
		TEST_SET_DRAIN=1 _dispatch_min_worker_floor_refill 6 2
		local drained_rounds no_drain_rounds
		drained_rounds=$(wc -l <"$calls_file" | tr -d ' ')
		rm -f "$drain_flag"
		: >"$calls_file"
		_dispatch_min_worker_floor_refill 6 2
		no_drain_rounds=$(wc -l <"$calls_file" | tr -d ' ')
		if [[ "$drained_rounds" -eq 1 && "$no_drain_rounds" -eq 6 ]] \
			&& grep -q 'Minimum worker floor refill stopped: supervisor drain requested for activated bundle bundle-next' "$LOGFILE"; then
			return 0
		fi
		printf 'drained_rounds=%s no_drain_rounds=%s\n' "$drained_rounds" "$no_drain_rounds" \
			>"${TEST_ROOT}/refill-llm-drain-failure.txt"
		return 1
	)
	local rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "refill: supervisor drain stops the next refill round" 0
	else
		print_result "refill: supervisor drain stops the next refill round" 1 \
			"$(<"${TEST_ROOT}/refill-llm-drain-failure.txt")"
	fi
	return 0
}

# GH#39510: refill rounds under the early first wave run as normal refills;
# the caller's first-wave scope is restored after the refill returns.
test_min_worker_floor_refill_runs_normal_refill_scope() {
	(
		AIDEVOPS_MIN_WORKER_CONCURRENCY=6
		AIDEVOPS_SKIP_PULSE_CURRENT_STATE_GUARDRAILS=1
		STOP_FLAG="${HOME}/.aidevops/logs/stop"
		TEST_WAVE_FILE="${TEST_ROOT}/refill-wave-scope.txt"
		: >"$TEST_WAVE_FILE"
		: >"$LOGFILE"
		pulse_apply_provider_load_capacity_cap() {
			printf '6 1\n'
			return 0
		}
		dispatch_max() {
			printf '%s\n' "${_PULSE_FIRST_DISPATCH_WAVE:-unset}" >>"$TEST_WAVE_FILE"
			printf '0\n'
			return 0
		}
		local _PULSE_FIRST_DISPATCH_WAVE=1
		_dispatch_min_worker_floor_refill 6 2
		if [[ "$(<"$TEST_WAVE_FILE")" == 0 && "$_PULSE_FIRST_DISPATCH_WAVE" == 1 ]]; then
			return 0
		fi
		printf 'refill_waves=%s caller_wave=%s\n' "$(tr '\n' ',' <"$TEST_WAVE_FILE")" \
			"$_PULSE_FIRST_DISPATCH_WAVE" >"${TEST_ROOT}/refill-wave-scope-failure.txt"
		return 1
	)
	local rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "refill: early first-wave refill rounds use normal refill scope (GH#39510)" 0
	else
		print_result "refill: early first-wave refill rounds use normal refill scope (GH#39510)" 1 \
			"$(<"${TEST_ROOT}/refill-wave-scope-failure.txt")"
	fi
	unset TEST_WAVE_FILE AIDEVOPS_SKIP_PULSE_CURRENT_STATE_GUARDRAILS
	return 0
}

test_apply_dispatch_refill_reuses_initial_worker_counts() {
	(
		AIDEVOPS_MIN_WORKER_CONCURRENCY=6
		AIDEVOPS_SKIP_PULSE_CURRENT_STATE_GUARDRAILS=1
		STOP_FLAG="${HOME}/.aidevops/logs/stop"
		TEST_COUNT_ACTIVE_CALLS_FILE="${TEST_ROOT}/apply-precomputed-count-active-calls.txt"
		TEST_GET_MAX_CALLS_FILE="${TEST_ROOT}/apply-precomputed-get-max-calls.txt"
		printf '%s\n' 0 >"$TEST_COUNT_ACTIVE_CALLS_FILE"
		printf '%s\n' 0 >"$TEST_GET_MAX_CALLS_FILE"
		count_active_workers() {
			local calls
			calls=$(<"$TEST_COUNT_ACTIVE_CALLS_FILE")
			[[ "$calls" =~ ^[0-9]+$ ]] || calls=0
			printf '%s\n' "$((calls + 1))" >"$TEST_COUNT_ACTIVE_CALLS_FILE"
			printf '6\n'
			return 0
		}
		get_max_workers_target() {
			local calls
			calls=$(<"$TEST_GET_MAX_CALLS_FILE")
			[[ "$calls" =~ ^[0-9]+$ ]] || calls=0
			printf '%s\n' "$((calls + 1))" >"$TEST_GET_MAX_CALLS_FILE"
			printf '8\n'
			return 0
		}
		dispatch_max() {
			printf '0\n'
			return 0
		}
		_adaptive_launch_settle_wait() {
			return 0
		}

		apply_dispatch_max

		local count_active_calls get_max_calls
		count_active_calls=$(<"$TEST_COUNT_ACTIVE_CALLS_FILE")
		get_max_calls=$(<"$TEST_GET_MAX_CALLS_FILE")
		if [[ "$count_active_calls" -eq 1 && "$get_max_calls" -eq 1 ]]; then
			return 0
		fi
		printf 'count_active_calls=%s get_max_calls=%s\n' "$count_active_calls" "$get_max_calls" >"${TEST_ROOT}/apply-precomputed-failure.txt"
		return 1
	)
	local rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "apply: refill reuses precomputed worker counts" 0
	else
		print_result "apply: refill reuses precomputed worker counts" 1 "$(<"${TEST_ROOT}/apply-precomputed-failure.txt")"
	fi
	unset TEST_COUNT_ACTIVE_CALLS_FILE TEST_GET_MAX_CALLS_FILE AIDEVOPS_SKIP_PULSE_CURRENT_STATE_GUARDRAILS
	return 0
}

test_early_exit_refill_reuses_precomputed_active_count() {
	(
		AIDEVOPS_MIN_WORKER_CONCURRENCY=6
		AIDEVOPS_SKIP_PULSE_CURRENT_STATE_GUARDRAILS=1
		PULSE_BACKFILL_MAX_ATTEMPTS=1
		PULSE_LAUNCH_GRACE_SECONDS=0
		STOP_FLAG="${HOME}/.aidevops/logs/stop"
		PRE_RUN_STAGE_TIMEOUT=1
		TEST_COUNT_ACTIVE_CALLS_FILE="${TEST_ROOT}/early-precomputed-count-active-calls.txt"
		printf '%s\n' 0 >"$TEST_COUNT_ACTIVE_CALLS_FILE"
		get_max_workers_target() {
			printf '6\n'
			return 0
		}
		count_active_workers() {
			local calls
			calls=$(<"$TEST_COUNT_ACTIVE_CALLS_FILE")
			[[ "$calls" =~ ^[0-9]+$ ]] || calls=0
			printf '%s\n' "$((calls + 1))" >"$TEST_COUNT_ACTIVE_CALLS_FILE"
			printf '1\n'
			return 0
		}
		count_runnable_candidates() {
			printf '8\n'
			return 0
		}
		count_queued_without_worker() {
			printf '0\n'
			return 0
		}
		dispatch_max() {
			printf '5\n'
			return 0
		}

		_run_early_exit_recycle_loop 1

		local count_active_calls
		count_active_calls=$(<"$TEST_COUNT_ACTIVE_CALLS_FILE")
		if [[ "$count_active_calls" -eq 1 ]]; then
			return 0
		fi
		printf 'count_active_calls=%s\n' "$count_active_calls" >"${TEST_ROOT}/early-precomputed-failure.txt"
		return 1
	)
	local rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "early recycle: refill reuses precomputed active count" 0
	else
		print_result "early recycle: refill reuses precomputed active count" 1 "$(<"${TEST_ROOT}/early-precomputed-failure.txt")"
	fi
	unset TEST_COUNT_ACTIVE_CALLS_FILE AIDEVOPS_SKIP_PULSE_CURRENT_STATE_GUARDRAILS PULSE_BACKFILL_MAX_ATTEMPTS PULSE_LAUNCH_GRACE_SECONDS PRE_RUN_STAGE_TIMEOUT
	return 0
}

# GH#39682: a supervisor drain on the owned LLM lock stops the recycle loop
# before its next fill or supervisor rerun.
test_early_exit_recycle_stops_on_supervisor_drain() {
	(
		AIDEVOPS_SKIP_PULSE_CURRENT_STATE_GUARDRAILS=1
		PULSE_BACKFILL_MAX_ATTEMPTS=2
		PULSE_LAUNCH_GRACE_SECONDS=0
		PRE_RUN_STAGE_TIMEOUT=1
		drain_flag="${TEST_ROOT}/recycle-llm-drain.flag"
		calls_file="${TEST_ROOT}/recycle-llm-drain-calls.txt"
		rm -f "$drain_flag"
		: >"$calls_file"
		get_max_workers_target() { printf '6\n'; return 0; }
		count_active_workers() { printf '1\n'; return 0; }
		count_runnable_candidates() { printf '8\n'; return 0; }
		count_queued_without_worker() { printf '0\n'; return 0; }
		_dispatch_min_worker_floor_refill() { return 0; }
		run_underfill_worker_recycler() { return 0; }
		prefetch_state() { return 0; }
		_pulse_llm_drain_requested() {
			[[ -f "$drain_flag" ]] || return 1
			printf 'bundle-next\n'
			return 0
		}
		dispatch_max() {
			printf 'dispatch\n' >>"$calls_file"
			: >"$drain_flag"
			printf '1\n'
			return 0
		}
		run_pulse() { printf 'run_pulse\n' >>"$calls_file"; return 0; }

		# Drain arrives during the first fill: no supervisor rerun, no 2nd fill.
		_run_early_exit_recycle_loop 1
		[[ "$(tr '\n' ' ' <"$calls_file")" == "dispatch " ]] || {
			printf 'mid-fill calls=%s\n' "$(tr '\n' ' ' <"$calls_file")" >"${TEST_ROOT}/recycle-llm-drain-failure.txt"
			return 1
		}
		# Drain already present: no fill at all.
		: >"$calls_file"
		_run_early_exit_recycle_loop 1
		[[ ! -s "$calls_file" ]] || {
			printf 'pre-fill calls=%s\n' "$(tr '\n' ' ' <"$calls_file")" >"${TEST_ROOT}/recycle-llm-drain-failure.txt"
			return 1
		}
		grep -q "Early-exit recycle stopped: supervisor drain requested; activated bundle bundle-next" "$LOGFILE" || {
			printf 'drain stop not logged\n' >"${TEST_ROOT}/recycle-llm-drain-failure.txt"
			return 1
		}
		# Drain arrives during prefetch: the supervisor is not relaunched.
		rm -f "$drain_flag"
		: >"$calls_file"
		dispatch_max() { printf 'dispatch\n' >>"$calls_file"; printf '1\n'; return 0; }
		prefetch_state() { : >"$drain_flag"; return 0; }
		_run_early_exit_recycle_loop 1
		[[ "$(tr '\n' ' ' <"$calls_file")" == "dispatch " ]] || {
			printf 'mid-prefetch calls=%s\n' "$(tr '\n' ' ' <"$calls_file")" >"${TEST_ROOT}/recycle-llm-drain-failure.txt"
			return 1
		}
		return 0
	)
	local rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "early recycle: supervisor drain stops fill and supervisor rerun" 0
	else
		print_result "early recycle: supervisor drain stops fill and supervisor rerun" 1 "$(<"${TEST_ROOT}/recycle-llm-drain-failure.txt")"
	fi
	return 0
}

test_active_pulse_refill_uses_min_floor_above_raw_max() {
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	TEST_MAX_WORKERS=1
	TEST_ACTIVE_WORKERS=2
	TEST_DISPATCH_CALLS_FILE="${TEST_ROOT}/active-refill-dispatch-calls.txt"
	printf '%s\n' 0 >"$TEST_DISPATCH_CALLS_FILE"
	STOP_FLAG="${HOME}/.aidevops/logs/stop"
	PULSE_ACTIVE_REFILL_INTERVAL=120
	PULSE_ACTIVE_REFILL_IDLE_MIN=60
	PULSE_ACTIVE_REFILL_STALL_MIN=120
	# shellcheck disable=SC2329  # Override sourced function for this regression.
	count_runnable_candidates() {
		printf '4\n'
		return 0
	}
	# shellcheck disable=SC2329  # Override sourced function for this regression.
	count_queued_without_worker() {
		printf '0\n'
		return 0
	}
	# shellcheck disable=SC2329  # Override sourced function for this regression.
	run_underfill_worker_recycler() {
		return 0
	}
	# shellcheck disable=SC2329  # Override sourced function for this regression.
	dispatch_max() {
		local calls
		calls=$(<"$TEST_DISPATCH_CALLS_FILE")
		[[ "$calls" =~ ^[0-9]+$ ]] || calls=0
		printf '%s\n' "$((calls + 1))" >"$TEST_DISPATCH_CALLS_FILE"
		printf '0\n'
		return 0
	}

	maybe_refill_underfilled_pool_during_active_pulse 0 180 180 true >/dev/null

	local dispatch_calls
	dispatch_calls=$(<"$TEST_DISPATCH_CALLS_FILE")
	if [[ "$dispatch_calls" -ge 1 ]]; then
		print_result "active refill: minimum floor overrides lower raw max target" 0
	else
		print_result "active refill: minimum floor overrides lower raw max target" 1 "dispatch_calls=${dispatch_calls}"
	fi
	unset TEST_DISPATCH_CALLS_FILE
	return 0
}

write_recent_ledger_evidence() {
	local status="$1"
	local ledger_dir timestamp
	ledger_dir="${HOME}/.aidevops/.agent-workspace/tmp"
	mkdir -p "$ledger_dir"
	timestamp=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
	printf '{"session_key":"test-canary","issue_number":"100","repo_slug":"o/r","pid":"1","dispatched_at":"%s","status":"%s","updated_at":"%s"}\n' \
		"$timestamp" "$status" "$timestamp" >"${ledger_dir}/dispatch-ledger.jsonl"
	return 0
}

test_soft_canary_failure_bypasses_with_recent_worker_evidence() {
	local fake_helper worker_log state_dir
	fake_helper="${TEST_ROOT}/fake-soft-canary.sh"
	worker_log="${TEST_ROOT}/worker-soft.log"
	state_dir="${HOME}/.aidevops/.agent-workspace/headless-runtime"
	cat >"$fake_helper" <<'EOF'
#!/usr/bin/env bash
state_dir="${AIDEVOPS_HEADLESS_RUNTIME_DIR:-${HOME}/.aidevops/.agent-workspace/headless-runtime}"
mkdir -p "$state_dir"
date +%s >"${state_dir}/canary-last-fail"
printf 'timeout\n' >"${state_dir}/canary-last-fail.reason"
exit 124
EOF
	chmod +x "$fake_helper"
	write_recent_ledger_evidence "in-flight"
	HEADLESS_RUNTIME_HELPER="$fake_helper"
	AIDEVOPS_HEADLESS_RUNTIME_DIR="$state_dir"
	TEST_ACTIVE_WORKERS=6
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	if _dlw_canary_preflight 102 "o/r" "$worker_log" "standard" ""; then
		print_result "canary: soft failure bypassed with recent worker evidence" 0
	else
		print_result "canary: soft failure bypassed with recent worker evidence" 1
	fi
	return 0
}

test_hard_canary_failure_blocks_despite_recent_worker_evidence() {
	local fake_helper worker_log state_dir
	fake_helper="${TEST_ROOT}/fake-hard-canary.sh"
	worker_log="${TEST_ROOT}/worker-hard.log"
	state_dir="${HOME}/.aidevops/.agent-workspace/headless-runtime"
	cat >"$fake_helper" <<'EOF'
#!/usr/bin/env bash
state_dir="${AIDEVOPS_HEADLESS_RUNTIME_DIR:-${HOME}/.aidevops/.agent-workspace/headless-runtime}"
mkdir -p "$state_dir"
date +%s >"${state_dir}/canary-last-fail"
printf 'auth_error\n' >"${state_dir}/canary-last-fail.reason"
exit 1
EOF
	chmod +x "$fake_helper"
	write_recent_ledger_evidence "completed"
	HEADLESS_RUNTIME_HELPER="$fake_helper"
	AIDEVOPS_HEADLESS_RUNTIME_DIR="$state_dir"
	TEST_ACTIVE_WORKERS=6
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	_DLW_CANARY_SOFT_BYPASS_REASON="stale"
	if _dlw_canary_preflight 103 "o/r" "$worker_log" "standard" ""; then
		print_result "canary: hard failure blocks despite recent worker evidence" 1 "unexpected success"
	elif [[ -n "${_DLW_CANARY_SOFT_BYPASS_REASON:-}" ]]; then
		print_result "canary: hard failure blocks despite recent worker evidence" 1 \
			"soft_bypass_reason=${_DLW_CANARY_SOFT_BYPASS_REASON}"
	else
		print_result "canary: hard failure blocks despite recent worker evidence" 0
	fi
	return 0
}

test_local_error_canary_failure_stays_hard_under_minimum_floor() {
	local fake_helper worker_log state_dir
	fake_helper="${TEST_ROOT}/fake-local-error-canary.sh"
	worker_log="${TEST_ROOT}/worker-local-error.log"
	state_dir="${HOME}/.aidevops/.agent-workspace/headless-runtime"
	cat >"$fake_helper" <<'EOF'
#!/usr/bin/env bash
state_dir="${AIDEVOPS_HEADLESS_RUNTIME_DIR:-${HOME}/.aidevops/.agent-workspace/headless-runtime}"
mkdir -p "$state_dir"
date +%s >"${state_dir}/canary-last-fail"
printf 'local_error\n' >"${state_dir}/canary-last-fail.reason"
exit 1
EOF
	chmod +x "$fake_helper"
	HEADLESS_RUNTIME_HELPER="$fake_helper"
	AIDEVOPS_HEADLESS_RUNTIME_DIR="$state_dir"
	TEST_ACTIVE_WORKERS=5
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	if _dlw_canary_preflight 105 "o/r" "$worker_log" "standard" ""; then
		print_result "canary: local runtime failure stays hard under minimum floor" 1 "unexpected success"
	else
		print_result "canary: local runtime failure stays hard under minimum floor" 0
	fi
	return 0
}

test_soft_canary_failure_bypasses_under_minimum_floor_without_recent_evidence() {
	local fake_helper worker_log state_dir
	fake_helper="${TEST_ROOT}/fake-floor-canary.sh"
	worker_log="${TEST_ROOT}/worker-floor.log"
	state_dir="${HOME}/.aidevops/.agent-workspace/headless-runtime"
	cat >"$fake_helper" <<'EOF'
#!/usr/bin/env bash
state_dir="${AIDEVOPS_HEADLESS_RUNTIME_DIR:-${HOME}/.aidevops/.agent-workspace/headless-runtime}"
mkdir -p "$state_dir"
date +%s >"${state_dir}/canary-last-fail"
printf 'inconclusive\n' >"${state_dir}/canary-last-fail.reason"
exit 1
EOF
	chmod +x "$fake_helper"
	HEADLESS_RUNTIME_HELPER="$fake_helper"
	AIDEVOPS_HEADLESS_RUNTIME_DIR="$state_dir"
	AIDEVOPS_DISPATCH_LEDGER_DIR="${TEST_ROOT}/empty-ledger"
	mkdir -p "$AIDEVOPS_DISPATCH_LEDGER_DIR"
	TEST_ACTIVE_WORKERS=5
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	if _dlw_canary_preflight 104 "o/r" "$worker_log" "standard" "" && \
		[[ "${_DLW_CANARY_SOFT_BYPASS_REASON:-}" == "inconclusive" ]]; then
		print_result "canary: inconclusive failure bypassed under minimum worker floor" 0
	else
		print_result "canary: inconclusive failure bypassed under minimum worker floor" 1 \
			"soft_bypass_reason=${_DLW_CANARY_SOFT_BYPASS_REASON:-unset}"
	fi
	return 0
}

test_no_selectable_model_canary_stays_hard_under_minimum_floor() {
	# GH#38717: exit 75 means no model in the dispatch tier is selectable; a
	# stale soft reason file must not turn it into a minimum-floor bypass.
	local fake_helper worker_log state_dir args_file
	fake_helper="${TEST_ROOT}/fake-no-model-canary.sh"
	worker_log="${TEST_ROOT}/worker-no-model.log"
	state_dir="${HOME}/.aidevops/.agent-workspace/headless-runtime"
	args_file="${TEST_ROOT}/no-model-canary.args"
	mkdir -p "$state_dir"
	printf 'inconclusive\n' >"${state_dir}/canary-last-fail.reason"
	cat >"$fake_helper" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >"${args_file}"
exit 75
EOF
	chmod +x "$fake_helper"
	HEADLESS_RUNTIME_HELPER="$fake_helper"
	AIDEVOPS_HEADLESS_RUNTIME_DIR="$state_dir"
	AIDEVOPS_DISPATCH_LEDGER_DIR="${TEST_ROOT}/empty-ledger"
	mkdir -p "$AIDEVOPS_DISPATCH_LEDGER_DIR"
	TEST_ACTIVE_WORKERS=5
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	_DLW_CANARY_SOFT_BYPASS_REASON="stale"
	local args=""
	if _dlw_canary_preflight 106 "o/r" "$worker_log" "thinking" "anthropic/pick"; then
		print_result "canary: no selectable model stays hard under minimum floor" 1 "unexpected success"
		return 0
	fi
	args=$(<"$args_file")
	if [[ -n "${_DLW_CANARY_SOFT_BYPASS_REASON:-}" ]]; then
		print_result "canary: no selectable model stays hard under minimum floor" 1 \
			"soft_bypass_reason=${_DLW_CANARY_SOFT_BYPASS_REASON}"
	elif [[ "$args" != *"--tier thinking"* || "$args" != *"--initial-model anthropic/pick"* || "$args" == *"--model "* ]]; then
		print_result "canary: no selectable model stays hard under minimum floor" 1 "args=${args}"
	else
		print_result "canary: no selectable model stays hard under minimum floor" 0
	fi
	return 0
}

test_tier_unavailable_marker_defers_reachable_same_tier_candidates() {
	# GH#40143: a canary 75 proof (plus a higher-tier select probe) defers later
	# candidates before their gate ceremony, only while every reachable tier
	# is proven unselectable and any pin is among the excluded candidates.
	local name="tier unavailable: canary proof defers same-tier candidates before gates"
	local fake_helper="${TEST_ROOT}/fake-tier-unavailable.sh" mode_file="${TEST_ROOT}/tier-mode"
	local worker_log="${TEST_ROOT}/worker-tier-unavailable.log" failures=""
	local state_dir="${HOME}/.aidevops/.agent-workspace/headless-runtime"
	local std_meta='{"labels":[{"name":"tier:standard"}]}' simple_meta='{"labels":[{"name":"tier:simple"}]}'
	if ! declare -F _resolve_worker_tier >/dev/null 2>&1; then
		# shellcheck source=../pulse-dispatch-locks.sh
		source "${SCRIPT_DIR}/pulse-dispatch-locks.sh"
	fi
	printf 'fail\n' >"$mode_file"
	cat >"$fake_helper" <<EOF
#!/usr/bin/env bash
[[ "\$(<"${mode_file}")" == fail ]] || exit 0
case "\$*" in
canary*) printf '[WARNING] tier_selection_unavailable tier=standard reasons=a/std=oauth_pool_exhausted;b/std=selectable hint=none\n' >&2; exit 75 ;;
"select --role worker --tier thinking") printf '[WARNING] tier_selection_unavailable tier=thinking reasons=a/think=oauth_pool_exhausted\n' >&2; exit 75 ;;
esac
exit 0
EOF
	chmod +x "$fake_helper"
	HEADLESS_RUNTIME_HELPER="$fake_helper"
	AIDEVOPS_HEADLESS_RUNTIME_DIR="$state_dir"
	AIDEVOPS_MIN_WORKER_CONCURRENCY=0
	TEST_ACTIVE_WORKERS=5
	rm -rf "${state_dir}/tier-unavailable"

	_dlw_canary_preflight 201 "o/r" "$worker_log" "standard" "" && failures+=" canary_passed"
	[[ -f "${state_dir}/tier-unavailable/standard" ]] || failures+=" no_standard_marker"
	[[ -f "${state_dir}/tier-unavailable/thinking" ]] || failures+=" no_thinking_probe_marker"
	_dlw_tier_unavailable_defers_candidate 202 "o/r" "$std_meta" "" "" "" "" || failures+=" standard_not_deferred"
	grep -q 'Deferring #202 in o/r — tier_unavailable_deferred tier=standard' "$LOGFILE" || failures+=" no_defer_log"
	_dlw_tier_unavailable_defers_candidate 203 "o/r" "$simple_meta" "" "" "" "" && failures+=" simple_deferred_without_proof"
	_dlw_tier_unavailable_defers_candidate 204 "o/r" "$std_meta" "" "" "" "a/std" || failures+=" excluded_pin_not_deferred"
	_dlw_tier_unavailable_defers_candidate 205 "o/r" "$std_meta" "" "" "" "b/std" && failures+=" selectable_pin_deferred"
	_dlw_tier_unavailable_defers_candidate 206 "o/r" "$std_meta" "" "" "" "z/pin" && failures+=" unknown_pin_deferred"
	PULSE_TIER_UNAVAILABLE_TTL_SECONDS=0 _dlw_tier_unavailable_defers_candidate 207 "o/r" "$std_meta" "" "" "" "" &&
		failures+=" expired_marker_deferred"
	printf 'pass\n' >"$mode_file"
	_dlw_canary_preflight 208 "o/r" "$worker_log" "standard" "" || failures+=" passing_canary_failed"
	[[ ! -f "${state_dir}/tier-unavailable/standard" ]] || failures+=" marker_not_cleared"
	_dlw_tier_unavailable_defers_candidate 209 "o/r" "$std_meta" "" "" "" "" && failures+=" deferred_after_clear"

	print_result "$name" "$([[ -z "$failures" ]] && printf 0 || printf 1)" "$failures"
	return 0
}

# GH#40765: write a fake headless helper for the model_unavailable canary
# tests. Canary call N (1-based) behaves per the comma-separated outcome list:
# "reject" records a fresh model_unavailable failure and exits 1, "none" exits
# 75 (no selectable model), "pass" exits 0, "stale" exits 1 without writing a
# fresh failure. `select` prints the fallback model. Calls are counted in
# ${fake_helper}.calls.
write_model_unavailable_fake_helper() {
	local fake_helper="$1" outcomes="$2" state_dir="$3"
	printf '0\n' >"${fake_helper}.calls"
	cat >"$fake_helper" <<EOF
#!/usr/bin/env bash
case "\$1" in
select)
	[[ ! -f "${fake_helper}.select_rc" ]] || exit "\$(<"${fake_helper}.select_rc")"
	printf 'openai/fallback-model'
	exit 0
	;;
canary) ;;
*) exit 0 ;;
esac
calls=\$(<"${fake_helper}.calls")
calls=\$((calls + 1))
printf '%s\n' "\$calls" >"${fake_helper}.calls"
IFS=',' read -r -a outcomes <<<"${outcomes}"
outcome="\${outcomes[\$((calls - 1))]:-\${outcomes[\${#outcomes[@]} - 1]}}"
case "\$outcome" in
reject)
	mkdir -p "${state_dir}"
	date +%s >"${state_dir}/canary-last-fail"
	printf 'model_unavailable\n' >"${state_dir}/canary-last-fail.reason"
	exit 1
	;;
stale) exit 1 ;;
none)
	printf '[WARNING] tier_selection_unavailable tier=standard reasons=openai/sol=model_backoff\n' >&2
	exit 75
	;;
esac
exit 0
EOF
	chmod +x "$fake_helper"
	return 0
}

test_model_unavailable_canary_without_fallback_skips_before_claim() {
	local name="canary: model_unavailable with no same-tier fallback skips before claim under floor"
	local fake_helper="${TEST_ROOT}/fake-mu-none.sh" worker_log="${TEST_ROOT}/worker-mu-none.log"
	local state_dir="${HOME}/.aidevops/.agent-workspace/headless-runtime" failures="" calls=""
	write_model_unavailable_fake_helper "$fake_helper" "reject,none" "$state_dir"
	write_recent_ledger_evidence "in-flight"
	HEADLESS_RUNTIME_HELPER="$fake_helper"
	AIDEVOPS_HEADLESS_RUNTIME_DIR="$state_dir"
	TEST_ACTIVE_WORKERS=2
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	rm -rf "${state_dir}/tier-unavailable"
	_DLW_CANARY_SOFT_BYPASS_REASON="stale"
	_dlw_canary_preflight 301 "o/r" "$worker_log" "standard" "openai/sol" && failures+=" preflight_passed"
	calls=$(<"${fake_helper}.calls")
	[[ "$calls" == "2" ]] || failures+=" calls=${calls}"
	[[ -z "${_DLW_CANARY_SOFT_BYPASS_REASON:-}" ]] || failures+=" soft_bypass=${_DLW_CANARY_SOFT_BYPASS_REASON}"
	[[ -f "${state_dir}/tier-unavailable/standard" ]] || failures+=" no_tier_marker"
	print_result "$name" "$([[ -z "$failures" ]] && printf 0 || printf 1)" "$failures"
	return 0
}

test_model_unavailable_canary_uses_same_tier_fallback() {
	local name="canary: model_unavailable falls back to a selectable same-tier model"
	local fake_helper="${TEST_ROOT}/fake-mu-fallback.sh" worker_log="${TEST_ROOT}/worker-mu-fallback.log"
	local state_dir="${HOME}/.aidevops/.agent-workspace/headless-runtime" failures="" calls=""
	write_model_unavailable_fake_helper "$fake_helper" "reject,pass" "$state_dir"
	HEADLESS_RUNTIME_HELPER="$fake_helper"
	AIDEVOPS_HEADLESS_RUNTIME_DIR="$state_dir"
	TEST_ACTIVE_WORKERS=2
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	_DLW_AB_ROUTING_TABLE=""
	_DLW_SELECTED_MODEL="openai/sol"
	_DLW_CANARY_SOFT_BYPASS_REASON=""
	_dlw_canary_preflight 302 "o/r" "$worker_log" "standard" "openai/sol" || failures+=" preflight_failed"
	calls=$(<"${fake_helper}.calls")
	[[ "$calls" == "2" ]] || failures+=" calls=${calls}"
	[[ "$_DLW_SELECTED_MODEL" == "openai/fallback-model" ]] || failures+=" selected=${_DLW_SELECTED_MODEL}"
	[[ -z "${_DLW_CANARY_SOFT_BYPASS_REASON:-}" ]] || failures+=" soft_bypass=${_DLW_CANARY_SOFT_BYPASS_REASON}"
	print_result "$name" "$([[ -z "$failures" ]] && printf 0 || printf 1)" "$failures"
	return 0
}

test_model_unavailable_fallback_skips_when_refresh_finds_no_candidate() {
	# The fallback canary passed, but another process backed the fallback off
	# before the refresh select ran: skip before the claim, keep the pick.
	local name="canary: fallback skipped before claim when refresh select reports no candidate"
	local fake_helper="${TEST_ROOT}/fake-mu-race.sh" worker_log="${TEST_ROOT}/worker-mu-race.log"
	local state_dir="${HOME}/.aidevops/.agent-workspace/headless-runtime" failures=""
	write_model_unavailable_fake_helper "$fake_helper" "reject,pass" "$state_dir"
	printf '75\n' >"${fake_helper}.select_rc"
	HEADLESS_RUNTIME_HELPER="$fake_helper"
	AIDEVOPS_HEADLESS_RUNTIME_DIR="$state_dir"
	TEST_ACTIVE_WORKERS=2
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	_DLW_AB_ROUTING_TABLE=""
	_DLW_SELECTED_MODEL="openai/sol"
	_dlw_canary_preflight 305 "o/r" "$worker_log" "standard" "openai/sol" && failures+=" preflight_passed"
	[[ "$_DLW_SELECTED_MODEL" == "openai/sol" ]] || failures+=" selected=${_DLW_SELECTED_MODEL}"
	grep -q 'Skipping #305 in o/r — no selectable model in tier standard after same-tier fallback' "$LOGFILE" || failures+=" no_skip_log"
	print_result "$name" "$([[ -z "$failures" ]] && printf 0 || printf 1)" "$failures"
	return 0
}

test_model_unavailable_canary_retries_are_bounded_and_never_bypass() {
	local name="canary: persistent model_unavailable is bounded and never soft-bypassed"
	local fake_helper="${TEST_ROOT}/fake-mu-persistent.sh" worker_log="${TEST_ROOT}/worker-mu-persistent.log"
	local state_dir="${HOME}/.aidevops/.agent-workspace/headless-runtime" failures="" calls=""
	write_model_unavailable_fake_helper "$fake_helper" "reject" "$state_dir"
	write_recent_ledger_evidence "in-flight"
	HEADLESS_RUNTIME_HELPER="$fake_helper"
	AIDEVOPS_HEADLESS_RUNTIME_DIR="$state_dir"
	TEST_ACTIVE_WORKERS=2
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	_DLW_CANARY_SOFT_BYPASS_REASON=""
	PULSE_CANARY_MODEL_FALLBACK_ATTEMPTS=2 _dlw_canary_preflight 303 "o/r" "$worker_log" "standard" "" && failures+=" preflight_passed"
	calls=$(<"${fake_helper}.calls")
	[[ "$calls" == "3" ]] || failures+=" calls=${calls}"
	[[ -z "${_DLW_CANARY_SOFT_BYPASS_REASON:-}" ]] || failures+=" soft_bypass=${_DLW_CANARY_SOFT_BYPASS_REASON}"
	grep -q 'Skipping #303 in o/r — canary model_unavailable' "$LOGFILE" || failures+=" no_skip_log"
	print_result "$name" "$([[ -z "$failures" ]] && printf 0 || printf 1)" "$failures"
	return 0
}

test_stale_model_unavailable_reason_is_not_retried_or_bypassed() {
	local name="canary: stale model_unavailable reason triggers neither fallback nor bypass"
	local fake_helper="${TEST_ROOT}/fake-mu-stale.sh" worker_log="${TEST_ROOT}/worker-mu-stale.log"
	local state_dir="${HOME}/.aidevops/.agent-workspace/headless-runtime" failures="" calls=""
	write_model_unavailable_fake_helper "$fake_helper" "stale" "$state_dir"
	mkdir -p "$state_dir"
	printf '%s\n' "$(($(date +%s) - 600))" >"${state_dir}/canary-last-fail"
	printf 'model_unavailable\n' >"${state_dir}/canary-last-fail.reason"
	write_recent_ledger_evidence "in-flight"
	HEADLESS_RUNTIME_HELPER="$fake_helper"
	AIDEVOPS_HEADLESS_RUNTIME_DIR="$state_dir"
	TEST_ACTIVE_WORKERS=2
	AIDEVOPS_MIN_WORKER_CONCURRENCY=6
	_DLW_CANARY_SOFT_BYPASS_REASON=""
	_dlw_canary_preflight 304 "o/r" "$worker_log" "standard" "" && failures+=" preflight_passed"
	calls=$(<"${fake_helper}.calls")
	[[ "$calls" == "1" ]] || failures+=" calls=${calls}"
	[[ -z "${_DLW_CANARY_SOFT_BYPASS_REASON:-}" ]] || failures+=" soft_bypass=${_DLW_CANARY_SOFT_BYPASS_REASON}"
	print_result "$name" "$([[ -z "$failures" ]] && printf 0 || printf 1)" "$failures"
	return 0
}

test_canary_negative_cache_ignores_model_unavailable() {
	# GH#40765: the shared fail-fast cache must not fail the canary of the
	# fallback model after a model-scoped rejection of another model.
	local name="canary: negative cache is not active for model_unavailable, still for timeout"
	local canary_lib="${SCRIPT_DIR}/headless-runtime-canary.sh" cache_dir="${TEST_ROOT}/neg-cache" failures=""
	mkdir -p "$cache_dir"
	date +%s >"${cache_dir}/fail"
	printf 'model_unavailable\n' >"${cache_dir}/fail.reason"
	# shellcheck disable=SC2016  # Single quotes: the subshell expands $1/$2.
	bash -c 'print_warning() { :; }; CANARY_NEGATIVE_TTL_SECONDS=600; CANARY_CONFIG_ERROR_TTL_SECONDS=600
		source "$1"; _canary_negative_cache_is_active "$2" "$3"' \
		bash "$canary_lib" "${cache_dir}/fail" "${cache_dir}/fail.reason" && failures+=" model_unavailable_active"
	printf 'timeout\n' >"${cache_dir}/fail.reason"
	# shellcheck disable=SC2016  # Single quotes: the subshell expands $1/$2.
	bash -c 'print_warning() { :; }; CANARY_NEGATIVE_TTL_SECONDS=600; CANARY_CONFIG_ERROR_TTL_SECONDS=600
		source "$1"; _canary_negative_cache_is_active "$2" "$3"' \
		bash "$canary_lib" "${cache_dir}/fail" "${cache_dir}/fail.reason" || failures+=" timeout_inactive"
	print_result "$name" "$([[ -z "$failures" ]] && printf 0 || printf 1)" "$failures"
	return 0
}

test_soft_canary_bypass_reason_propagates_to_worker_env() {
	local -a worker_cmd=(env)
	_DLW_CANARY_SOFT_BYPASS_REASON="inconclusive"
	_dlw_append_canary_preflight_env
	if [[ " ${worker_cmd[*]} " == *" AIDEVOPS_WORKER_CANARY_SOFT_BYPASS_REASON=inconclusive "* ]]; then
		print_result "canary: accepted soft reason propagates to detached worker" 0
	else
		print_result "canary: accepted soft reason propagates to detached worker" 1 \
			"worker_cmd=${worker_cmd[*]}"
	fi
	unset _DLW_CANARY_SOFT_BYPASS_REASON
	return 0
}

# GH#33137: per-class dispatch cap fixtures. Workers are stubbed through the
# shared discovery function so the cap counts exactly what the pulse sees.
CLASS_REPO_SLUG="example-owner/example-repo"
CLASS_REPO_PATH="${TEST_ROOT}/repos/example-repo"
CLASS_WORKER_ISSUES=""

setup_class_cap_fixture() {
	export PULSE_DIR="${TEST_ROOT}/pulse-class"
	export REPOS_JSON="${TEST_ROOT}/repos-class.json"
	rm -rf "$PULSE_DIR"
	mkdir -p "$PULSE_DIR" "$CLASS_REPO_PATH"
	jq -n --arg slug "$CLASS_REPO_SLUG" --arg path "$CLASS_REPO_PATH" \
		'{initialized_repos: [{slug: $slug, path: $path, dispatch_classes: {"award-enrichment": {max_share_pct: 50}}}]}' >"$REPOS_JSON"
	CLASS_WORKER_ISSUES=""
	_DISPATCH_CLASS_CAP_TARGET=8
	# Stub installed only for the class-cap tests (they run last).
	list_active_worker_processes() {
		local issue pid=700
		for issue in $CLASS_WORKER_ISSUES; do
			pid=$((pid + 1))
			printf '%s 00:10 headless-runtime-helper.sh run --session-key issue-%s --dir %s --title Issue #%s\n' \
				"$pid" "$issue" "$CLASS_REPO_PATH" "$issue"
		done
		return 0
	}
	return 0
}

# Simulate a launched class worker: live process plus its reservation marker.
launch_class_worker() {
	local issue="$1"
	local rc=0
	_dispatch_check_class_cap "$issue" "$CLASS_REPO_SLUG" "$CLASS_REPO_PATH" "auto-dispatch,dispatch-class:award-enrichment" >>"$LOGFILE" 2>&1 || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		CLASS_WORKER_ISSUES="${CLASS_WORKER_ISSUES} ${issue}"
	fi
	return "$rc"
}

test_class_cap_value_arithmetic() {
	local share_only floor_min explicit_min
	share_only=$(_dispatch_class_cap_value 8 50 0)
	floor_min=$(_dispatch_class_cap_value 1 50 0)
	explicit_min=$(_dispatch_class_cap_value 8 50 3)
	if [[ "$share_only" == "4" && "$floor_min" == "1" && "$explicit_min" == "3" ]]; then
		print_result "class cap: floor(target*pct/100), minimum 1, max_workers lowers cap" 0
	else
		print_result "class cap: floor(target*pct/100), minimum 1, max_workers lowers cap" 1 \
			"share_only=${share_only} floor_min=${floor_min} explicit_min=${explicit_min}"
	fi
	return 0
}

test_class_cap_limits_class_to_half_of_target() {
	setup_class_cap_fixture
	: >"$LOGFILE"
	local issue launched=0 deferred=0
	for issue in 101 102 103 104 105 106; do
		if launch_class_worker "$issue"; then
			launched=$((launched + 1))
		else
			deferred=$((deferred + 1))
		fi
	done
	local unlabelled_rc=0 other_rc=0
	_dispatch_check_class_cap 200 "$CLASS_REPO_SLUG" "$CLASS_REPO_PATH" "auto-dispatch,bug" >>"$LOGFILE" 2>&1 || unlabelled_rc=$?
	_dispatch_check_class_cap 201 "$CLASS_REPO_SLUG" "$CLASS_REPO_PATH" "dispatch-class:unconfigured" >>"$LOGFILE" 2>&1 || other_rc=$?
	if [[ "$launched" -eq 4 && "$deferred" -eq 2 && "$unlabelled_rc" -eq 0 && "$other_rc" -eq 0 ]] &&
		grep -q 'deferred — dispatch_class_cap: class=award-enrichment active=4 cap=4 target=8' "$LOGFILE" &&
		[[ ! -e "$(_dispatch_class_state_dir "$CLASS_REPO_SLUG")/200" ]]; then
		print_result "class cap: 50% of target=8 allows 4 class workers; other issues still dispatch" 0
	else
		print_result "class cap: 50% of target=8 allows 4 class workers; other issues still dispatch" 1 \
			"launched=${launched} deferred=${deferred} unlabelled_rc=${unlabelled_rc} other_rc=${other_rc} log=$(tail -3 "$LOGFILE")"
	fi
	return 0
}

test_class_cap_frees_slot_when_worker_exits() {
	setup_class_cap_fixture
	: >"$LOGFILE"
	local issue
	for issue in 101 102 103 104; do
		launch_class_worker "$issue" || true
	done
	# Worker 101 exits; its marker ages past the reservation grace window.
	CLASS_WORKER_ISSUES=" 102 103 104"
	printf 'award-enrichment 1\n' >"$(_dispatch_class_state_dir "$CLASS_REPO_SLUG")/101"
	local rc=0
	launch_class_worker 105 || rc=$?
	if [[ "$rc" -eq 0 && ! -e "$(_dispatch_class_state_dir "$CLASS_REPO_SLUG")/101" ]]; then
		print_result "class cap: exited worker frees its slot and stale marker is pruned" 0
	else
		print_result "class cap: exited worker frees its slot and stale marker is pruned" 1 "rc=${rc}"
	fi
	return 0
}

test_class_cap_releases_reservation_on_launch_failure() {
	setup_class_cap_fixture
	: >"$LOGFILE"
	local rc=0 marker
	_dispatch_check_class_cap 301 "$CLASS_REPO_SLUG" "$CLASS_REPO_PATH" "dispatch-class:award-enrichment" >>"$LOGFILE" 2>&1 || rc=$?
	marker="$(_dispatch_class_state_dir "$CLASS_REPO_SLUG")/301"
	local reserved_before="no"
	[[ -f "$marker" ]] && reserved_before="yes"
	_dispatch_class_release_reservation "$CLASS_REPO_SLUG" 301
	if [[ "$rc" -eq 0 && "$reserved_before" == "yes" && ! -e "$marker" ]]; then
		print_result "class cap: failed launch releases its reservation marker" 0
	else
		print_result "class cap: failed launch releases its reservation marker" 1 \
			"rc=${rc} reserved_before=${reserved_before}"
	fi
	return 0
}

for test_name in \
	test_capacity_raises_soft_cap_to_floor \
	test_capacity_reads_min_floor_from_config_default \
	test_capacity_respects_existing_higher_cap \
	test_capacity_high_load_is_advisory_only \
	test_capacity_uses_configured_provider_account_multiplier \
	test_capacity_env_multiplier_overrides_config \
	test_capacity_defaults_single_account_to_max_cap \
	test_capacity_falls_back_from_exhausted_provider \
	test_capacity_recent_service_interruptions_reduce_slots \
	test_capacity_recent_progress_gets_runway_under_pressure \
	test_capacity_clamps_provider_cap_below_active_to_zero_available \
	test_throttle_does_not_force_serial_under_floor \
	test_throttle_forces_serial_above_floor \
	test_canary_preflight_marks_floor_without_cpu_bypass \
	test_prebootstrap_ignores_deprecated_load_threshold \
	test_apply_dispatch_refills_until_active_floor_after_partial_launch \
	test_apply_dispatch_skips_refill_when_capacity_cap_disables_floor \
	test_supervisor_breaker_open_blocks_floor_and_cooldown_resumes \
	test_min_worker_floor_refill_uses_precomputed_counts \
	test_min_worker_floor_refill_stops_after_triage_only_round \
	test_min_worker_floor_refill_stops_on_supervisor_drain \
	test_min_worker_floor_refill_runs_normal_refill_scope \
	test_apply_dispatch_refill_reuses_initial_worker_counts \
	test_early_exit_refill_reuses_precomputed_active_count \
	test_early_exit_recycle_stops_on_supervisor_drain \
	test_active_pulse_refill_uses_min_floor_above_raw_max \
	test_soft_canary_failure_bypasses_with_recent_worker_evidence \
	test_hard_canary_failure_blocks_despite_recent_worker_evidence \
	test_local_error_canary_failure_stays_hard_under_minimum_floor \
	test_soft_canary_failure_bypasses_under_minimum_floor_without_recent_evidence \
	test_no_selectable_model_canary_stays_hard_under_minimum_floor \
	test_tier_unavailable_marker_defers_reachable_same_tier_candidates \
	test_model_unavailable_canary_without_fallback_skips_before_claim \
	test_model_unavailable_canary_uses_same_tier_fallback \
	test_model_unavailable_fallback_skips_when_refresh_finds_no_candidate \
	test_model_unavailable_canary_retries_are_bounded_and_never_bypass \
	test_stale_model_unavailable_reason_is_not_retried_or_bypassed \
	test_canary_negative_cache_ignores_model_unavailable \
	test_soft_canary_bypass_reason_propagates_to_worker_env \
	test_class_cap_value_arithmetic \
	test_class_cap_limits_class_to_half_of_target \
	test_class_cap_frees_slot_when_worker_exits \
	test_class_cap_releases_reservation_on_launch_failure; do
	if "$test_name"; then
		:
	else
		print_result "$test_name" 1 "unexpected non-zero return"
	fi
done

echo ""
echo "===================="
echo "Tests run: $TESTS_RUN"
echo "Tests failed: $TESTS_FAILED"
echo "===================="
if [[ "$TESTS_FAILED" -eq 0 ]]; then
	exit 0
else
	exit 1
fi
