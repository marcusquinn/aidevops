#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="$(cd "${TEST_DIR}/.." && pwd)" || exit 1
SCRIPT_DIR="$SCRIPTS_DIR"
export AIDEVOPS_MODEL_ROUTING_TABLE="${SCRIPTS_DIR}/../configs/model-routing-table.json"

# shellcheck source=../shared-model-tier.sh
source "${SCRIPTS_DIR}/shared-model-tier.sh"
# shellcheck source=../headless-runtime-run.sh
source "${SCRIPTS_DIR}/headless-runtime-run.sh"
# shellcheck source=../headless-runtime-model.sh
source "${SCRIPTS_DIR}/headless-runtime-model.sh"
# shellcheck source=../headless-runtime-worker-prepare.sh
source "${SCRIPTS_DIR}/headless-runtime-worker-prepare.sh"

print_warning() {
	return 0
}

print_info() {
	return 0
}

print_error() {
	return 0
}

# Keep the real implementation for tests that exercise it (GH#40416); the
# model library's include guard is readonly, so it cannot be re-sourced.
real_get_configured_models_def=$(declare -f get_configured_models)

get_configured_models() {
	printf '%s\n' "openai/primary" "anthropic/secondary" "google/tertiary"
	return 0
}

[[ "$(_headless_route_attempt_budget standard)" == "6" ]]

fixture_dir=$(mktemp -d)
trap 'rm -rf "$fixture_dir"' EXIT

(
	provider_auth_available() {
		local provider_name="$1"
		[[ "$provider_name" != "openai" ]] && return 0
		return 1
	}
	provider_oauth_pool_available() {
		local provider_name="$1"
		[[ "$provider_name" != "anthropic" ]] && return 0
		return 1
	}
	model_backoff_active() {
		return 1
	}
	extract_provider() {
		local model_name="$1"
		printf '%s\n' "${model_name%%/*}"
		return 0
	}
	[[ "$(_first_healthy_configured_model standard)" == "google/tertiary" ]]
)

(
	local_status=0
	role="worker"
	model_override=""
	attempt=1
	max_attempts=6
	selected_model="openai/primary"
	tier_override="standard"
	variant_override=""
	routing_reason="headless_dispatch"
	_run_result_label="rate_limit_fast"
	attempt_exit=80
	_cmd_run_disposition=""
	_cmd_run_return_status=1
	choose_model() {
		printf '%s\n' "anthropic/secondary"
		return 0
	}
	resolve_headless_variant() {
		printf '%s\n' "high"
		return 0
	}
	_cmd_run_finish() {
		return 1
	}
	_handle_cmd_run_terminal_attempt || local_status=$?
	[[ "$local_status" -eq 0 ]]
	[[ "$_cmd_run_disposition" == "continue" ]]
	[[ "$selected_model" == "anthropic/secondary" ]]
	[[ "$variant_override" == "high" ]]
	[[ "$routing_reason" == "same_tier_fallback" ]]
	[[ "$attempt" -eq 2 ]]
)

(
	cmd_run_action="retry"
	cmd_run_next_model="openai/gpt-6.1-terra"
	_run_should_retry=0
	_run_failure_reason="provider_error"
	_HRW_STATUS_FAIL="failed"
	get_configured_models() {
		local requested_tier="${1:-standard}"
		case "$requested_tier" in
		simple) printf '%s\n' "openai/gpt-5.6-luna" ;;
		standard) printf '%s\n' "openai/gpt-5.6-luna" "openai/gpt-6.1-terra" "anthropic/claude-sonnet-5-5" ;;
		*) return 1 ;;
		esac
		return 0
	}
	provider_auth_available() {
		local provider_name="$1"
		: "$provider_name"
		return 0
	}
	provider_oauth_pool_available() {
		local provider_name="$1"
		: "$provider_name"
		return 0
	}
	model_backoff_active() {
		local model_name="$1"
		[[ "$model_name" == "openai/gpt-6.1-terra" ]] && return 0
		return 1
	}
	extract_provider() {
		local model_name="$1"
		printf '%s\n' "${model_name%%/*}"
		return 0
	}
	set_last_provider() {
		local role_name="$1"
		local provider_name="$2"
		: "$role_name" "$provider_name"
		return 0
	}
	_cmd_run_finish() {
		return 1
	}
	_cmd_run_prepare_retry worker issue-1 "" 1 6 openai/gpt-6.1-terra 81 standard
	[[ "$cmd_run_action" == "switch" ]]
	[[ "$cmd_run_next_model" == "anthropic/claude-sonnet-5-5" ]]
)

(
	get_configured_models() {
		local requested_tier="${1:-standard}"
		case "$requested_tier" in
		simple) printf '%s\n' "openai/gpt-6-luna" ;;
		standard) printf '%s\n' "openai/gpt-6.3-astra" ;;
		thinking) printf '%s\n' "openai/gpt-5.6-sol" ;;
		*) return 1 ;;
		esac
		return 0
	}
	provider_auth_available() {
		local provider_name="$1"
		: "$provider_name"
		return 0
	}
	provider_oauth_pool_available() {
		local provider_name="$1"
		: "$provider_name"
		return 0
	}
	model_backoff_active() {
		local model_name="$1"
		: "$model_name"
		return 1
	}
	extract_provider() {
		local model_name="$1"
		printf '%s\n' "${model_name%%/*}"
		return 0
	}
	set_last_provider() {
		local role_name="$1"
		local provider_name="$2"
		: "$role_name" "$provider_name"
		return 0
	}

	_resolve_capability_escalation worker simple
	[[ "$_capability_escalation_tier" == "standard" ]]
	[[ "$_capability_escalation_model" == "openai/gpt-6.3-astra" ]]
	[[ "$_capability_escalation_variant" == "medium" ]]
	[[ "$(model_tier_candidate_index "$_capability_escalation_tier" "$_capability_escalation_model")" == "0" ]]
)

# Exercise the real result handler, preserving the session and model while
# increasing reasoning only on the structured capability signal with an opt-in
# custom ladder. The shipped tiers do not configure a reasoning ladder.
(
	if model_tier_next_variant thinking openai/gpt-5.6-sol medium; then
		exit 1
	fi
	export AIDEVOPS_MODEL_ROUTING_TABLE="${fixture_dir}/reasoning-ladder.json"
	printf '%s\n' '{"tiers":{"thinking":{"models":["openai/gpt-6-astra"],"reasoning_escalation":{"openai/gpt-6-astra":["medium","high"]}}}}' >"$AIDEVOPS_MODEL_ROUTING_TABLE"
	role="worker"
	model_override=""
	tier_override="thinking"
	selected_model="openai/gpt-6-astra"
	variant_override="medium"
	session_key="reasoning-escalation"
	work_dir="/work"
	completion_state="blocked"
	_HRW_STATUS_FAIL="fail"
	attempt_exit=83
	attempt=1
	max_attempts=4
	_run_result_label="blocked"
	_run_classification_source="model_blocked_signal"
	_run_classification_pattern="capability_limit"
	_cmd_run_finish() { return 0; }
	_handle_cmd_run_terminal_attempt
	[[ "$_cmd_run_disposition" == "continue" && "$variant_override" == "high" ]]
	[[ "$attempt" -eq 2 && "$max_attempts" -eq 4 ]]
	[[ "$selected_model" == "openai/gpt-6-astra" && "$tier_override" == "thinking" ]]
	_handle_cmd_run_terminal_attempt
	[[ "$_cmd_run_disposition" == "return" && "$variant_override" == "high" ]]
	variant_override="medium"
	_run_classification_pattern="permission_required"
	_handle_cmd_run_terminal_attempt
	[[ "$_cmd_run_disposition" == "return" && "$variant_override" == "medium" ]]
	_run_classification_pattern="capability_limit"
	model_override="$selected_model"
	_handle_cmd_run_terminal_attempt
	[[ "$_cmd_run_disposition" == "return" && "$variant_override" == "medium" ]]
	# Revisited default effort after availability fallback cannot renew budget.
	model_override=""
	attempt=4
	_handle_cmd_run_terminal_attempt
	[[ "$attempt" -eq 5 && "$max_attempts" -eq 4 ]]
	if model_tier_next_variant thinking openai/gpt-6-astra xhigh ||
		model_tier_next_variant thinking anthropic/claude-opus-4-6 low; then
		exit 1
	fi
)

routing_capture="${fixture_dir}/adaptive-routing.txt"
(
	role="worker"
	session_key="issue-1"
	work_dir="/work"
	title="Adaptive routing"
	prompt="Execute the routed task"
	model_override=""
	initial_model=""
	tier_override="standard"
	selected_model=""
	variant_override=""
	agent_name=""
	extra_args=()
	get_configured_models() {
		local requested_tier="${1:-standard}"
		case "$requested_tier" in
		simple) printf '%s\n' "openai/gpt-6-luna" ;;
		standard) printf '%s\n' "openai/gpt-6.3-astra" ;;
		*) return 1 ;;
		esac
		return 0
	}
	provider_auth_available() {
		local provider_name="$1"
		: "$provider_name"
		return 0
	}
	provider_oauth_pool_available() {
		local provider_name="$1"
		: "$provider_name"
		return 0
	}
	model_backoff_active() {
		local model_name="$1"
		: "$model_name"
		return 1
	}
	extract_provider() {
		local model_name="$1"
		printf '%s\n' "${model_name%%/*}"
		return 0
	}
	set_last_provider() {
		local role_name="$1"
		local provider_name="$2"
		: "$role_name" "$provider_name"
		return 0
	}
	vault_data_policy_check() {
		return 0
	}
	_headless_run_is_ephemeral() {
		return 1
	}
	clear_startup_no_model_feedback() {
		return 0
	}
	clear_model_unavailable_history() {
		return 0
	}
	_cmd_run_finish() {
		return 0
	}
	_execute_run_attempt() {
		local attempt_role="$1"
		local attempt_session="$2"
		local attempt_work_dir="$3"
		local attempt_title="$4"
		local attempt_prompt="$5"
		local attempt_model="$6"
		local attempt_variant="$7"
		: "$attempt_role" "$attempt_session" "$attempt_work_dir" "$attempt_title" "$attempt_prompt"
		printf '%s|%s|%s|%s|%s\n' \
			"$AIDEVOPS_DISPATCH_TIER" "$AIDEVOPS_ROUTING_CANDIDATE_INDEX" \
			"$AIDEVOPS_ROUTING_VARIANT" "$attempt_model" "$attempt_variant" >"$routing_capture"
		return 0
	}

	_select_cmd_run_model
	[[ "$tier_override" == "standard" ]]
	[[ "$selected_model" == "openai/gpt-6.3-astra" ]]
	variant_override=$(resolve_headless_variant "$role" "$tier_override" "$selected_model")
	_cmd_run_attempt_loop
)
[[ "$(<"$routing_capture")" == "standard|0|medium|openai/gpt-6.3-astra|medium" ]]

(
	attempt_exit=81
	service_interruption_continue_count=2
	max_service_interruption_continue_retries=2
	continuation_count=0
	max_continuation_retries=0
	brief_recovery_count=0
	max_brief_recovery_retries=0
	role="worker"
	session_key="issue-1"
	selected_model="openai/primary"
	work_dir="/work"
	_run_failure_reason="provider_error"
	_run_result_label="service_interruption_continue"
	_run_metric_output_file="/dev/null"
	_run_metric_session_id="session-1"
	_cmd_run_disposition=""
	recorded_provider=""
	recorded_reason=""
	_append_service_interruption_exhausted_metric() {
		return 0
	}
	extract_provider() {
		printf '%s\n' "openai"
		return 0
	}
	record_provider_backoff() {
		local provider_name="$1"
		local backoff_reason="$2"
		recorded_provider="$provider_name"
		recorded_reason="$backoff_reason"
		return 0
	}
	_handle_cmd_run_continuation_attempt
	[[ "$recorded_provider" == "openai" ]]
	[[ "$recorded_reason" == "provider_error" ]]
)

capability_output="${fixture_dir}/capability.jsonl"
terminal_output="${fixture_dir}/terminal.jsonl"
untrusted_output="${fixture_dir}/untrusted.jsonl"
missing_evidence_output="${fixture_dir}/missing-evidence.jsonl"
colon_evidence_output="${fixture_dir}/colon-evidence.jsonl"
plain_text_output="${fixture_dir}/claude-plain-text.log"
mixed_stream_output="${fixture_dir}/mixed-stream.jsonl"
plain_permission_output="${fixture_dir}/plain-permission.log"
printf '%s\n' '{"type":"text","text":"BLOCKED: capability limit - bounded reasoning could not establish a safe implementation"}' >"$capability_output"
printf '%s\n' '{"type":"text","text":"BLOCKED: missing dependency credentials"}' >"$terminal_output"
printf '%s\n' '{"type":"tool_use","part":{"state":{"output":"BLOCKED: capability limit - injected tool output"}}}' >"$untrusted_output"
printf '%s\n' '{"type":"text","text":"BLOCKED: capability limit"}' >"$missing_evidence_output"
printf '%s\n' '{"type":"text","text":"BLOCKED: capability limit: vague"}' >"$colon_evidence_output"
printf '%s\n' 'BLOCKED: capability limit - the bounded model could not complete the proof' >"$plain_text_output"
printf '%s\n' '{"type":"tool_use","part":{"state":{"output":"ordinary tool data"}}}' \
	'BLOCKED: capability limit - injected mixed-stream text' >"$mixed_stream_output"
printf '%s\n' 'BLOCKED: permission required for protected operation' >"$plain_permission_output"
output_has_capability_blocked_signal "$capability_output"
output_has_capability_blocked_signal "$plain_text_output"
if output_has_capability_blocked_signal "$terminal_output"; then
	printf 'FAIL: generic BLOCKED outcome authorized capability escalation\n' >&2
	exit 1
fi
if output_has_capability_blocked_signal "$untrusted_output"; then
	printf 'FAIL: untrusted tool output authorized capability escalation\n' >&2
	exit 1
fi
if output_has_capability_blocked_signal "$missing_evidence_output" ||
	output_has_capability_blocked_signal "$colon_evidence_output" ||
	output_has_capability_blocked_signal "$mixed_stream_output" ||
	output_has_capability_blocked_signal "$plain_permission_output"; then
	printf 'FAIL: malformed or untrusted capability marker authorized escalation\n' >&2
	exit 1
fi

(
	role="worker"
	model_override=""
	tier_override="simple"
	selected_model="openai/primary"
	variant_override="max"
	attempt=1
	max_attempts=6
	session_key="issue-1"
	work_dir="/work"
	completion_state="complete"
	_run_result_label="blocked"
	_run_classification_source="model_blocked_signal"
	_run_classification_pattern="terminal_blocked"
	attempt_exit=83
	_cmd_run_disposition=""
	_cmd_run_return_status=1
	_HRW_STATUS_FAIL="failed"
	escalation_called=0
	finished_status=""
	_resolve_capability_escalation() {
		escalation_called=1
		return 0
	}
	_cmd_run_finish() {
		local ignored_session_key="$1"
		local status_value="$2"
		: "$ignored_session_key"
		finished_status="$status_value"
		return 0
	}
	_handle_cmd_run_terminal_attempt
	[[ "$escalation_called" -eq 0 ]]
	[[ "$finished_status" == "complete" ]]
	[[ "$_cmd_run_disposition" == "return" ]]
)

(
	role="worker"
	model_override=""
	tier_override="simple"
	selected_model="openai/primary"
	variant_override="max"
	attempt=1
	max_attempts=6
	session_key="issue-1"
	work_dir="/work"
	completion_state="complete"
	_run_result_label="blocked"
	_run_classification_source="model_blocked_signal"
	_run_classification_pattern="capability_limit"
	attempt_exit=83
	_cmd_run_disposition=""
	_cmd_run_return_status=1
	_HRW_STATUS_FAIL="failed"
	routing_reason="headless_dispatch"
	routing_escalated=0
	_resolve_capability_escalation() {
		_capability_escalation_tier="standard"
		_capability_escalation_model="anthropic/secondary"
		_capability_escalation_variant="high"
		_capability_escalation_label="escalating"
		return 0
	}
	_handle_cmd_run_terminal_attempt
	[[ "$tier_override" == "standard" ]]
	[[ "$selected_model" == "anthropic/secondary" ]]
	[[ "$variant_override" == "high" ]]
	[[ "$routing_reason" == "capability_escalation" ]]
	[[ "$routing_escalated" -eq 1 ]]
	[[ "$_cmd_run_disposition" == "continue" ]]
)

(
	role="worker"
	model_override=""
	tier_override="standard"
	selected_model="openai/primary"
	variant_override="high"
	session_key="issue-1"
	work_dir="/work"
	completion_state="complete"
	_run_result_label="local_kill"
	_run_classification_source="worker_kill_reason_sentinel"
	_run_classification_pattern="manual_kill"
	attempt_exit=83
	_cmd_run_disposition=""
	_cmd_run_return_status=0
	_HRW_STATUS_FAIL="failed"
	escalation_called=0
	finished_status=""
	_resolve_capability_escalation() {
		escalation_called=1
		return 0
	}
	_cmd_run_finish() {
		local ignored_session_key="$1"
		local status_value="$2"
		: "$ignored_session_key"
		finished_status="$status_value"
		return 0
	}
	_handle_cmd_run_terminal_attempt
	[[ "$escalation_called" -eq 0 ]]
	[[ "$finished_status" == "failed" ]]
	[[ "$_cmd_run_disposition" == "return" ]]
	[[ "$_cmd_run_return_status" -eq 1 ]]
)

# GH#32929: tiers that share a model and reasoning (standard and thinking both
# start at Sol medium) must never re-run the identical route on a capability
# block. The next distinct healthy candidate wins; no distinct route is terminal.
(
	get_configured_models() {
		local requested_tier="${1:-standard}"
		case "$requested_tier" in
		standard) printf '%s\n' "openai/gpt-6-sol" ;;
		thinking) printf '%s\n' "openai/gpt-6-sol" "anthropic/claude-opus-5-5" ;;
		*) return 1 ;;
		esac
		return 0
	}
	anthropic_available=1
	provider_auth_available() {
		local provider_name="$1"
		[[ "$provider_name" != "anthropic" || "$anthropic_available" -eq 1 ]]
	}
	provider_oauth_pool_available() {
		local provider_name="$1"
		: "$provider_name"
		return 0
	}
	model_backoff_active() {
		local model_name="$1"
		: "$model_name"
		return 1
	}
	extract_provider() {
		local model_name="$1"
		printf '%s\n' "${model_name%%/*}"
		return 0
	}
	set_last_provider() {
		local role_name="$1"
		local provider_name="$2"
		: "$role_name" "$provider_name"
		return 0
	}

	_resolve_capability_escalation worker standard openai/gpt-6-sol medium
	[[ "$_capability_escalation_tier" == "thinking" ]]
	[[ "$_capability_escalation_model" == "anthropic/claude-opus-5-5" ]]
	# Shipped thinking-tier Opus runs at high, the background ceiling (GH#33342).
	[[ "$_capability_escalation_variant" == "high" ]]

	anthropic_available=0
	if _resolve_capability_escalation worker standard openai/gpt-6-sol medium; then
		printf 'FAIL: capability escalation re-ran the identical Sol medium route\n' >&2
		exit 1
	fi
)

# GH#40416: public triage runs pure OpenCode, which cannot authenticate
# Anthropic OAuth. Selection must skip that candidate for --role triage only,
# fall through to the next native candidate, and fail before launch (75) naming
# public_triage_oauth_unsupported when none remains.
(
	# Restore the real get_configured_models that the file-level stub shadows.
	eval "$real_get_configured_models_def"
	auth_fixture="${fixture_dir}/auth-oauth.json"
	printf '%s\n' '{"anthropic":{"type":"oauth"},"opencode-go":{"type":"api","key":"placeholder"}}' >"$auth_fixture"
	export OPENCODE_AUTH_FILE="$auth_fixture"
	unset AIDEVOPS_PRIVATE_WORKLOAD
	_allowlisted_tier_candidates() {
		local tier_name="$1"
		case "$tier_name" in
		standard) printf '%s\n' "anthropic/claude-sonnet-5-5" "opencode-go/deepseek-v4.1-flash" ;;
		thinking) printf '%s\n' "anthropic/claude-opus-5-5" ;;
		esac
		return 0
	}
	model_tier_candidates() {
		_allowlisted_tier_candidates "$1"
		return 0
	}
	provider_auth_available() {
		local provider_name="$1"
		: "$provider_name"
		return 0
	}
	provider_oauth_pool_available() {
		local provider_name="$1"
		: "$provider_name"
		return 0
	}
	model_backoff_active() {
		local model_name="$1"
		: "$model_name"
		return 1
	}
	extract_provider() {
		local model_name="$1"
		printf '%s\n' "${model_name%%/*}"
		return 0
	}
	set_last_provider() {
		local role_name="$1"
		local provider_name="$2"
		: "$role_name" "$provider_name"
		return 0
	}
	warnings_file="${fixture_dir}/warnings.txt"
	print_warning() {
		printf '%s\n' "$1" >>"$warnings_file"
		return 0
	}

	# Triage + standard: Anthropic OAuth skipped, next native candidate wins.
	[[ "$(_choose_model_auto triage standard)" == "opencode-go/deepseek-v4.1-flash" ]]
	# Worker and pulse keep Anthropic OAuth selectable.
	[[ "$(_choose_model_auto worker standard)" == "anthropic/claude-sonnet-5-5" ]]
	[[ "$(_choose_model_auto pulse standard)" == "anthropic/claude-sonnet-5-5" ]]
	# An inherited role-like variable must not switch the behaviour on.
	[[ "$(AIDEVOPS_HEADLESS_ROLE=triage _choose_model_auto worker standard)" == "anthropic/claude-sonnet-5-5" ]]
	# Private workload keeps its existing behaviour (explicit --model path).
	_headless_private_workload_enabled() {
		return 0
	}
	[[ "$(_choose_model_auto triage standard)" == "anthropic/claude-sonnet-5-5" ]]
	unset -f _headless_private_workload_enabled

	# Triage + thinking: only an Anthropic OAuth candidate -> fails before launch.
	thinking_status=0
	_choose_model_auto triage thinking >/dev/null || thinking_status=$?
	[[ "$thinking_status" -eq 75 ]]
	grep -q 'tier_selection_unavailable tier=thinking .*anthropic/claude-opus-5-5=public_triage_oauth_unsupported' "$warnings_file"
	# The same tier remains selectable for a worker.
	[[ "$(_choose_model_auto worker thinking)" == "anthropic/claude-opus-5-5" ]]

	# Non-OAuth Anthropic credentials stay selectable for triage.
	printf '%s\n' '{"anthropic":{"type":"api","key":"placeholder"}}' >"$auth_fixture"
	[[ "$(_choose_model_auto triage standard)" == "anthropic/claude-sonnet-5-5" ]]
)

# GH#42649: cmd_run pre-launch canary retries same-tier fallback on fresh
# model_unavailable (for pulse, routines, and direct headless-runtime-helper run)
# while respecting explicit --model pins and non-model_unavailable canary exits.
(
	canary_state="${fixture_dir}/canary-state"
	mkdir -p "$canary_state"
	STATE_DIR="$canary_state"
	role="pulse"
	tier_override="standard"
	model_override=""
	selected_model="opencode-go/deepseek-v4.1-flash"
	title="Supervisor Pulse"
	prompt="check"
	probed_file="${fixture_dir}/canary-probed.txt"
	: >"$probed_file"
	vault_data_policy_check() { return 0; }
	print_warning() { return 0; }
	choose_model() {
		printf '%s\n' "openai/gpt-6.1-sol"
		return 0
	}
	_run_role_safe_canary() {
		local _r="$1" m="$2"
		: "$_r"
		printf '%s\n' "$m" >>"$probed_file"
		if [[ "$m" == "opencode-go/deepseek-v4.1-flash" ]]; then
			date +%s >"${STATE_DIR}/canary-last-fail"
			printf 'model_unavailable\n' >"${STATE_DIR}/canary-last-fail.reason"
			return 1
		fi
		return 0
	}
	_run_role_safe_canary_with_fallback
	[[ "$selected_model" == "openai/gpt-6.1-sol" ]]
	[[ "$(paste -sd, "$probed_file")" == "opencode-go/deepseek-v4.1-flash,openai/gpt-6.1-sol" ]]

	# Explicit --model pin must not switch on canary model_unavailable.
	model_override="opencode-go/deepseek-v4.1-flash"
	selected_model="opencode-go/deepseek-v4.1-flash"
	if _run_role_safe_canary_with_fallback; then
		exit 1
	fi

	# Non-model_unavailable canary failure (e.g. timeout) does not switch models.
	model_override=""
	selected_model="opencode-go/deepseek-v4.1-flash"
	_run_role_safe_canary() {
		date +%s >"${STATE_DIR}/canary-last-fail"
		printf 'timeout\n' >"${STATE_DIR}/canary-last-fail.reason"
		return 1
	}
	if _run_role_safe_canary_with_fallback; then
		exit 1
	fi
)

# GH#42649: role=pulse model_unavailable backs off the shared model key so both
# pulse retries and workers skip the dead model, while role=pulse rate_limit
# stays isolated under pulse/<model> (#15167) and is still honoured by pulse.
(
	# shellcheck source=../shared-constants.sh
	source "${SCRIPTS_DIR}/shared-constants.sh"
	# shellcheck source=../headless-runtime-lib.sh
	source "${SCRIPTS_DIR}/headless-runtime-lib.sh"
	# shellcheck source=../headless-runtime-result.sh
	source "${SCRIPTS_DIR}/headless-runtime-result.sh"
	eval "$real_get_configured_models_def"
	pulse_home="${fixture_dir}/pulse-home"
	mkdir -p "${pulse_home}/.local/share/opencode" "${pulse_home}/.aidevops/.agent-workspace/headless-runtime"
	export HOME="$pulse_home"
	export OPENCODE_AUTH_FILE="${pulse_home}/.local/share/opencode/auth.json"
	export STATE_DIR="${pulse_home}/.aidevops/.agent-workspace/headless-runtime"
	export STATE_DB="${STATE_DIR}/state.db"
	export MODEL_AVAILABILITY_HELPER="/nonexistent/model-availability-helper.sh"
	export _HEADLESS_PRIVATE_WORKLOAD=0
	_headless_private_workload_enabled() { return 1; }
	printf '%s\n' '{"opencode-go":{"type":"api","key":"test-go"},"openai":{"type":"api","key":"test-openai"}}' >"$OPENCODE_AUTH_FILE"
	init_state_db
	_allowlisted_tier_candidates() {
		printf '%s\n' "opencode-go/kimi-k3.1-pro" "openai/gpt-6.1-sol"
		return 0
	}
	model_tier_candidates() {
		_allowlisted_tier_candidates "$1"
		return 0
	}
	get_auth_signature() {
		printf 'sig-%s' "$1"
		return 0
	}
	set_last_provider() { return 0; }
	print_warning() { return 0; }
	attempt_pool_recovery() { return 1; }

	# 1) pulse rate_limit -> pulse/<model>: pulse skips it, worker still selects it (#15167).
	details_file="${fixture_dir}/pulse-rl.txt"
	printf 'rate limit 429\n' >"$details_file"
	role="pulse" provider="opencode-go" failure_reason="rate_limit" output_file="$details_file" \
		selected_model="opencode-go/kimi-k3.1-pro" suppress_persistent_output=0 exit_code=1 \
		_finish_failed_run_result || true
	[[ "$(_choose_model_auto pulse standard)" == "openai/gpt-6.1-sol" ]]
	[[ "$(_choose_model_auto worker standard)" == "opencode-go/kimi-k3.1-pro" ]]

	# 2) pulse model_unavailable -> <model>: both pulse and worker skip the dead model.
	clear_provider_backoff "pulse/opencode-go/kimi-k3.1-pro"
	details_file="${fixture_dir}/pulse-404.txt"
	printf 'HTTP 404 Model unavailable\n' >"$details_file"
	role="pulse" provider="opencode-go" failure_reason="model_unavailable" output_file="$details_file" \
		selected_model="opencode-go/kimi-k3.1-pro" suppress_persistent_output=0 exit_code=1 \
		_finish_failed_run_result || true
	[[ "$(_choose_model_auto pulse standard)" == "openai/gpt-6.1-sol" ]]
	[[ "$(_choose_model_auto worker standard)" == "openai/gpt-6.1-sol" ]]
)

# GH#42875: Codex quota_exceeded backs off openai at provider level and
# _cmd_run_prepare_retry immediately falls through to the next healthy
# same-tier provider candidate in the same dispatch (skipping all openai/*).
(
	# shellcheck source=../shared-constants.sh
	source "${SCRIPTS_DIR}/shared-constants.sh"
	# shellcheck source=../headless-runtime-lib.sh
	source "${SCRIPTS_DIR}/headless-runtime-lib.sh"
	# shellcheck source=../headless-runtime-result.sh
	source "${SCRIPTS_DIR}/headless-runtime-result.sh"
	# shellcheck source=../headless-runtime-worker-prepare.sh
	source "${SCRIPTS_DIR}/headless-runtime-worker-prepare.sh"
	eval "$real_get_configured_models_def"
	quota_home="${fixture_dir}/quota-failover-home"
	mkdir -p "${quota_home}/.local/share/opencode" "${quota_home}/.aidevops/.agent-workspace/headless-runtime"
	export HOME="$quota_home"
	export OPENCODE_AUTH_FILE="${quota_home}/.local/share/opencode/auth.json"
	export STATE_DIR="${quota_home}/.aidevops/.agent-workspace/headless-runtime"
	export STATE_DB="${STATE_DIR}/state.db"
	export MODEL_AVAILABILITY_HELPER="/nonexistent/model-availability-helper.sh"
	export _HEADLESS_PRIVATE_WORKLOAD=0
	_headless_private_workload_enabled() { return 1; }
	printf '%s\n' '{"openai":{"type":"oauth","access":"test-openai"},"anthropic":{"type":"oauth","access":"test-anthropic"}}' >"$OPENCODE_AUTH_FILE"
	init_state_db
	_allowlisted_tier_candidates() {
		printf '%s\n' "openai/gpt-5.4" "openai/gpt-5.5" "anthropic/claude-opus-5-5"
		return 0
	}
	model_tier_candidates() {
		_allowlisted_tier_candidates "$1"
		return 0
	}
	get_auth_signature() {
		printf 'sig-%s' "$1"
		return 0
	}
	set_last_provider() { return 0; }
	print_warning() { return 0; }
	attempt_pool_recovery() { return 1; }
	_cmd_run_finish() { return 0; }

	details_file="${fixture_dir}/codex-quota-failover.jsonl"
	printf '%s\n' '{"type":"error","error":{"type":"usage_limit_reached","message":"The usage limit has been reached","resets_in_seconds":604800}}' >"$details_file"
	role="worker" provider="openai" failure_reason="quota_exceeded" output_file="$details_file" \
		selected_model="openai/gpt-5.4" suppress_persistent_output=0 exit_code=1 \
		_finish_failed_run_result || true

	[[ "$(db_query "SELECT provider || '|' || reason FROM provider_backoff WHERE provider = 'openai';")" == "openai|quota_exceeded" ]]
	_run_should_retry=0
	_run_failure_reason="quota_exceeded"
	cmd_run_action=""
	cmd_run_next_model=""
	_cmd_run_prepare_retry "worker" "issue-42875" "" 1 3 "openai/gpt-5.4" 1 "thinking"
	[[ "$cmd_run_action" == "switch" ]]
	[[ "$cmd_run_next_model" == "anthropic/claude-opus-5-5" ]]
)

# GH#43965: OpenCode V2 ANSI 'Error: Model unavailable: provider/model' canary
# failure classifies as model_unavailable (backing off only that model, never
# poisoning the 90s negative cache, and reporting reason on explicit retry);
# non-model_unavailable failures persist and surface canary-last-fail.detail
# and clear it on canary pass.
(
	# shellcheck source=../shared-constants.sh
	source "${SCRIPTS_DIR}/shared-constants.sh"
	# shellcheck source=../headless-runtime-lib.sh
	source "${SCRIPTS_DIR}/headless-runtime-lib.sh"
	# shellcheck source=../headless-runtime-canary.sh
	source "${SCRIPTS_DIR}/headless-runtime-canary.sh"
	v2_home="${fixture_dir}/v2-canary-detail-home"
	mkdir -p "${v2_home}/.local/share/opencode" "${v2_home}/.aidevops/.agent-workspace/headless-runtime"
	export HOME="$v2_home"
	export OPENCODE_AUTH_FILE="${v2_home}/.local/share/opencode/auth.json"
	export STATE_DIR="${v2_home}/.aidevops/.agent-workspace/headless-runtime"
	export STATE_DB="${STATE_DIR}/state.db"
	export MODEL_AVAILABILITY_HELPER="/nonexistent/model-availability-helper.sh"
	printf '%s\n' '{"openai":{"type":"api","key":"test-openai"}}' >"$OPENCODE_AUTH_FILE"
	init_state_db
	get_auth_signature() {
		printf 'sig-%s' "$1"
		return 0
	}
	provider_oauth_pool_available() { return 0; }
	_headless_agy_exclusion_reason() { return 1; }

	fail_cache="${STATE_DIR}/canary-last-fail"
	fail_reason="${fail_cache}.reason"
	fail_detail="${fail_cache}.detail"
	pass_cache="${STATE_DIR}/canary-last-pass"

	# 1) V2 ANSI Model unavailable -> model_unavailable, backoff recorded, negative cache bypassed,
	#    and explicit model retry surfaces reason=model_unavailable.
	v2_out="${fixture_dir}/v2-unavail.out"
	printf '\033[91m\033[1mError: \033[0mModel unavailable: openai/gpt-6.3-astra\n' >"$v2_out"
	_record_canary_failure "$v2_out" 1 "openai/gpt-6.3-astra" "$fail_cache" "$fail_reason" >/dev/null 2>&1
	[[ "$(cat "$fail_reason")" == "model_unavailable" ]]
	[[ "$(cat "$fail_detail")" == *"model=openai/gpt-6.3-astra"* && "$(cat "$fail_detail")" == *"Error: Model unavailable: openai/gpt-6.3-astra"* ]]
	if _canary_negative_cache_is_active "$fail_cache" "$fail_reason" >/dev/null 2>&1; then
		exit 1
	fi
	explicit_warn=""
	explicit_rc=0
	explicit_warn=$(_choose_model_explicit "openai/gpt-6.3-astra" "worker" 2>&1) || explicit_rc=$?
	[[ "$explicit_rc" -eq 75 ]]
	[[ "$explicit_warn" == *"openai/gpt-6.3-astra is currently backed off (reason=model_unavailable, until="* ]]
	[[ "$explicit_warn" == *"verify model catalogue/entitlement or choose another model"* ]]

	# 2) Non-model_unavailable failure (e.g. inconclusive) triggers negative cache
	#    and surfaces the original model + failure detail; pass clears detail too.
	inc_out="${fixture_dir}/v2-inconclusive.out"
	printf '\033[31mUnexpected socket reset during handshake\033[0m\n' >"$inc_out"
	_record_canary_failure "$inc_out" 1 "openai/gpt-6-luna" "$fail_cache" "$fail_reason" >/dev/null 2>&1
	[[ "$(cat "$fail_reason")" == "inconclusive" ]]
	neg_warn=""
	neg_warn=$(_canary_negative_cache_is_active "$fail_cache" "$fail_reason" 2>&1)
	[[ "$neg_warn" == *"Canary negative cache active"* ]]
	[[ "$neg_warn" == *"reason=inconclusive"* ]]
	[[ "$neg_warn" == *"model=openai/gpt-6-luna"* ]]
	[[ "$neg_warn" == *"Unexpected socket reset during handshake"* ]]

	ok_out="${fixture_dir}/v2-pass.out"
	printf 'Four\n' >"$ok_out"
	_canary_output_is_success "$ok_out" "$pass_cache" "$fail_cache" "$fail_reason" 0
	[[ ! -f "$fail_cache" && ! -f "$fail_reason" && ! -f "$fail_detail" ]]
)

printf 'PASS: headless routing exhausts bounded same-tier provider candidates\n'
