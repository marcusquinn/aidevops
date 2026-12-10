#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# External Outcome Classifier & Automated-Hold Re-arm Evaluator (t19517)
# =============================================================================
# Single authority for classifying external-call outcomes into:
#   terminal  - positive evidence of a non-transient failure (HTTP 4xx != 429,
#               explicit contract/schema/permission/scope blocker)
#   retryable - transient transport/upstream fault (HTTP 5xx, timeout, DNS,
#               connection reset, unverifiable probe without private findings)
#   deferred  - rate-budget refusal, rc=75, HTTP 429, or active cooldown
#   unknown   - insufficient evidence (NEVER mapped to terminal)
#
# Also owns machine-readable clearing conditions (aidevops-hold-clearing/v1)
# and bounded re-arm evaluation for AUTOMATED holds only. Human-authority holds
# (hold-for-review, needs-maintainer-review, no-auto-dispatch, permission/input
# holds) are strictly excluded and never cleared by this helper.
#
# Usage (sourced):
#   source "${SCRIPT_DIR}/external-outcome-classifier.sh"
#   eoc_classify_external_call "$rc" "$err_text" "$http_status" "$cooldown_flag"
#
# Usage (CLI):
#   external-outcome-classifier.sh classify <rc> [text] [http_status] [cooldown]
#   external-outcome-classifier.sh build-clearing <hold_kind> <trigger> <value> [expires_at]
#   external-outcome-classifier.sh should-rearm <hold_kind> <condition_json> [current_value] [now_epoch]
#   external-outcome-classifier.sh is-human-hold <hold_kind>
#   external-outcome-classifier.sh is-automated-hold <hold_kind>
#
# Part of aidevops framework: https://aidevops.sh

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_EXTERNAL_OUTCOME_CLASSIFIER_LOADED:-}" ]] && return 0
_EXTERNAL_OUTCOME_CLASSIFIER_LOADED=1

_EOC_CLASS_TERMINAL="terminal"
_EOC_CLASS_RETRYABLE="retryable"
_EOC_CLASS_DEFERRED="deferred"
_EOC_CLASS_UNKNOWN="unknown"
_EOC_NONE="none"
_EOC_CLEARING_SCHEMA="aidevops-hold-clearing/v1"

_EOC_REASON_RATE_LIMIT="github_rate_limit_deferral"
_EOC_REASON_SOURCE_COOLDOWN="source_cooldown"
_EOC_REASON_TRANSIENT="transient_transport_or_upstream"
_EOC_REASON_TERMINAL="positive_terminal_evidence"
_EOC_REASON_UNKNOWN="unclassified_external_outcome"

_EOC_TRIGGER_RATE_RESET="rate_limit_reset"
_EOC_TRIGGER_TIME_EXPIRY="time_expiry"
_EOC_TRIGGER_BACKOFF="backoff_expiry"
_EOC_TRIGGER_RECHECK="recheck_next_sweep"
_EOC_TRIGGER_DEPLOY_CHANGE="deploy_version_or_capability_change"

EOC_DEFAULT_DEFERRED_RETENTION_SECONDS="${AIDEVOPS_VERIFICATION_DEFERRED_RETENTION_SECONDS:-86400}"

EOC_OUTCOME_CLASS=""
EOC_OUTCOME_REASON=""
EOC_OUTCOME_EVIDENCE=""
EOC_OUTCOME_CLEARING_TRIGGER=""

#######################################
# Return 0 if the hold/label requires human authority and MUST NEVER be
# automatically cleared or re-armed by the classifier.
# Args: $1 = hold kind or label name
#######################################
eoc_is_human_authority_hold() {
	local hold_kind="$1"
	case "$hold_kind" in
	hold-for-review | needs-maintainer-review | no-auto-dispatch | \
		permission_required | input_required | source_access_blocked | \
		human_decision | approval_signer_unverifiable | \
		permission_grant_unverified | needs_maintainer_permissions | \
		cost_budget_exceeded)
		return 0
		;;
	esac
	return 1
}

#######################################
# Return 0 ONLY for automated holds eligible for machine-readable clearing
# conditions and bounded pulse re-arm.
# Args: $1 = hold kind
#######################################
eoc_is_automated_hold() {
	local hold_kind="$1"
	if eoc_is_human_authority_hold "$hold_kind"; then
		return 1
	fi
	case "$hold_kind" in
	runner_capability_unmet | verification_deferred | rate_limit_deferral | \
		github_rate_limit_deferral | source_cooldown | external_trigger_pending)
		return 0
		;;
	esac
	return 1
}

#######################################
# Return 0 if a worker result or reason denotes an external deferral that must
# never be counted as premature_exit, effective failure, or escalated.
# Args: $1 = result or reason string
#######################################
eoc_is_deferred_reason() {
	local reason="$1"
	case "$reason" in
	verification_deferred | rate_limit_deferral | github_rate_limit_deferral | \
		github-api-read-deferred | source_cooldown | deferred | \
		worker_claim_ready_deferred)
		return 0
		;;
	esac
	return 1
}

#######################################
# Check whether live primary or secondary GitHub cooldowns are active.
# Args: $1 = explicit override ("1" active, "0" inactive, "" auto-probe)
#######################################
_eoc_cooldown_active() {
	local override="$1"
	if [[ "$override" == "1" ]]; then
		return 0
	fi
	if [[ "$override" == "0" ]]; then
		return 1
	fi
	if declare -F _gh_primary_cooldown_active >/dev/null 2>&1 && _gh_primary_cooldown_active core; then
		return 0
	fi
	if declare -F _gh_secondary_cooldown_active >/dev/null 2>&1 && _gh_secondary_cooldown_active; then
		return 0
	fi
	return 1
}

#######################################
# Match rate-budget / deferral markers (checked before HTTP 403 terminal).
# Args: $1 = exit_code, $2 = lowercased text, $3 = http_status
#######################################
_eoc_matches_deferred() {
	local rc="$1" lower="$2" http_status="$3"
	if [[ "$rc" == "75" || "$http_status" == "429" ]]; then
		return 0
	fi
	case "$lower" in
	*error_kind=github-api-read-deferred* | *"api rate limit"* | *"rate limit exceeded"* | \
		*"secondary rate limit"* | *"http 429"* | *"too many requests"* | \
		*verification_deferred* | *github_rate_limit_deferral* | *source_cooldown*)
		return 0
		;;
	esac
	return 1
}

#######################################
# Match transient transport/upstream faults (never terminal, never capability).
# Args: $1 = lowercased text, $2 = http_status
#######################################
_eoc_matches_retryable() {
	local lower="$1" http_status="$2"
	case "$http_status" in
	500 | 502 | 503 | 504 | 520 | 522 | 524)
		return 0
		;;
	esac
	case "$lower" in
	*"http 500"* | *"http 502"* | *"http 503"* | *"http 504"* | \
		*etimedout* | *econnreset* | *econnrefused* | *eai_again* | \
		*"connection reset"* | *"connection timed out"* | *"timed out"* | \
		*"tls handshake timeout"* | *"temporary failure in name resolution"* | \
		*"could not resolve host"* | *"service unavailable"* | \
		*"bad gateway"* | *"gateway timeout"* | *"could not be verified"*)
		return 0
		;;
	esac
	return 1
}

#######################################
# Match POSITIVE terminal evidence only. Absence of a match never becomes
# terminal (it falls through to unknown).
# Args: $1 = lowercased text, $2 = http_status
#######################################
_eoc_matches_terminal() {
	local lower="$1" http_status="$2"
	case "$http_status" in
	400 | 401 | 403 | 404 | 405 | 409 | 410 | 422)
		return 0
		;;
	esac
	case "$lower" in
	*"http 400"* | *"http 401"* | *"http 403"* | *"http 404"* | \
		*"http 405"* | *"http 409"* | *"http 410"* | *"http 422"* | \
		*"not found"* | *"unprocessable entity"* | *contract_violation* | \
		*permission_required* | *source_access_blocked* | *target_code_blocker* | \
		*files_scope_excluded* | *missing_files_scope* | *invalid_schema* | \
		*"resource not accessible"* | *"bad credentials"*)
		return 0
		;;
	esac
	return 1
}

#######################################
# Classify an external call outcome into terminal | retryable | deferred | unknown.
# Sets EOC_OUTCOME_CLASS, EOC_OUTCOME_REASON, EOC_OUTCOME_EVIDENCE, and
# EOC_OUTCOME_CLEARING_TRIGGER, and prints a 4-column non-empty TSV line.
#
# Args:
#   $1 = exit code (integer string)
#   $2 = stderr or diagnostic text (optional)
#   $3 = HTTP status code (optional)
#   $4 = explicit cooldown flag ("1" | "0" | "" for auto-probe, optional)
#######################################
eoc_classify_external_call() {
	local rc="${1:-1}"
	local err_text="${2:-}"
	local http_status="${3:-}"
	local cooldown_flag="${4:-}"
	local lower=""

	lower=$(printf '%s' "$err_text" | tr '[:upper:]' '[:lower:]')

	if _eoc_matches_deferred "$rc" "$lower" "$http_status" || _eoc_cooldown_active "$cooldown_flag"; then
		EOC_OUTCOME_CLASS="$_EOC_CLASS_DEFERRED"
		if [[ "$lower" == *source_cooldown* ]]; then
			EOC_OUTCOME_REASON="$_EOC_REASON_SOURCE_COOLDOWN"
			EOC_OUTCOME_EVIDENCE="source_cooldown_signal"
			EOC_OUTCOME_CLEARING_TRIGGER="$_EOC_TRIGGER_TIME_EXPIRY"
		elif [[ "$rc" == "75" ]]; then
			EOC_OUTCOME_REASON="$_EOC_REASON_RATE_LIMIT"
			EOC_OUTCOME_EVIDENCE="exit_code_75"
			EOC_OUTCOME_CLEARING_TRIGGER="$_EOC_TRIGGER_RATE_RESET"
		elif [[ "$http_status" == "429" || "$lower" == *"http 429"* || "$lower" == *"too many requests"* ]]; then
			EOC_OUTCOME_REASON="$_EOC_REASON_RATE_LIMIT"
			EOC_OUTCOME_EVIDENCE="http_429"
			EOC_OUTCOME_CLEARING_TRIGGER="$_EOC_TRIGGER_RATE_RESET"
		elif [[ "$lower" == *"rate limit"* || "$lower" == *github-api-read-deferred* || "$lower" == *verification_deferred* ]]; then
			EOC_OUTCOME_REASON="$_EOC_REASON_RATE_LIMIT"
			EOC_OUTCOME_EVIDENCE="rate_limit_text"
			EOC_OUTCOME_CLEARING_TRIGGER="$_EOC_TRIGGER_RATE_RESET"
		else
			EOC_OUTCOME_REASON="$_EOC_REASON_RATE_LIMIT"
			EOC_OUTCOME_EVIDENCE="cooldown_active"
			EOC_OUTCOME_CLEARING_TRIGGER="$_EOC_TRIGGER_RATE_RESET"
		fi
		printf '%s\t%s\t%s\t%s\n' "$EOC_OUTCOME_CLASS" "$EOC_OUTCOME_REASON" "$EOC_OUTCOME_EVIDENCE" "$EOC_OUTCOME_CLEARING_TRIGGER"
		return 0
	fi

	if _eoc_matches_retryable "$lower" "$http_status"; then
		EOC_OUTCOME_CLASS="$_EOC_CLASS_RETRYABLE"
		EOC_OUTCOME_REASON="$_EOC_REASON_TRANSIENT"
		if [[ -n "$http_status" ]]; then
			EOC_OUTCOME_EVIDENCE="http_${http_status}"
		else
			EOC_OUTCOME_EVIDENCE="transport_transient"
		fi
		EOC_OUTCOME_CLEARING_TRIGGER="$_EOC_TRIGGER_BACKOFF"
		printf '%s\t%s\t%s\t%s\n' "$EOC_OUTCOME_CLASS" "$EOC_OUTCOME_REASON" "$EOC_OUTCOME_EVIDENCE" "$EOC_OUTCOME_CLEARING_TRIGGER"
		return 0
	fi

	if _eoc_matches_terminal "$lower" "$http_status"; then
		EOC_OUTCOME_CLASS="$_EOC_CLASS_TERMINAL"
		EOC_OUTCOME_REASON="$_EOC_REASON_TERMINAL"
		if [[ -n "$http_status" ]]; then
			EOC_OUTCOME_EVIDENCE="http_${http_status}"
		else
			EOC_OUTCOME_EVIDENCE="terminal_signal"
		fi
		EOC_OUTCOME_CLEARING_TRIGGER="$_EOC_NONE"
		printf '%s\t%s\t%s\t%s\n' "$EOC_OUTCOME_CLASS" "$EOC_OUTCOME_REASON" "$EOC_OUTCOME_EVIDENCE" "$EOC_OUTCOME_CLEARING_TRIGGER"
		return 0
	fi

	EOC_OUTCOME_CLASS="$_EOC_CLASS_UNKNOWN"
	EOC_OUTCOME_REASON="$_EOC_REASON_UNKNOWN"
	EOC_OUTCOME_EVIDENCE="rc_${rc}"
	EOC_OUTCOME_CLEARING_TRIGGER="$_EOC_TRIGGER_RECHECK"
	printf '%s\t%s\t%s\t%s\n' "$EOC_OUTCOME_CLASS" "$EOC_OUTCOME_REASON" "$EOC_OUTCOME_EVIDENCE" "$EOC_OUTCOME_CLEARING_TRIGGER"
	return 0
}

#######################################
# Build a compact machine-readable clearing-condition JSON object for an
# automated hold. Refuses human-authority or unknown hold kinds (returns 1).
#
# Args:
#   $1 = hold_kind (must satisfy eoc_is_automated_hold)
#   $2 = trigger (rate_limit_reset | time_expiry | deploy_version_change |
#                 deploy_version_or_capability_change | receipt_arrived)
#   $3 = value (baseline deploy version, fingerprint, or empty)
#   $4 = expires_at epoch seconds (optional, default 0)
#   $5 = recorded_at epoch seconds (optional, default now)
#######################################
eoc_build_clearing_condition() {
	local hold_kind="$1"
	local trigger="$2"
	local value="${3:-}"
	local expires_at="${4:-0}"
	local recorded_at="${5:-}"

	if ! eoc_is_automated_hold "$hold_kind"; then
		return 1
	fi
	if [[ -z "$trigger" ]]; then
		return 1
	fi
	if [[ ! "$expires_at" =~ ^[0-9]+$ ]]; then
		expires_at=0
	fi
	if [[ ! "$recorded_at" =~ ^[0-9]+$ ]]; then
		recorded_at=$(date +%s)
	fi

	jq -cn \
		--arg schema "$_EOC_CLEARING_SCHEMA" \
		--arg hold_kind "$hold_kind" \
		--arg trigger "$trigger" \
		--arg value "$value" \
		--argjson recorded_at "$recorded_at" \
		--argjson expires_at "$expires_at" \
		'{schema:$schema,hold_kind:$hold_kind,automated:true,trigger:$trigger,value:$value,recorded_at:$recorded_at,expires_at:$expires_at}'
	return 0
}

#######################################
# Evaluate whether an automated hold should re-arm.
# Returns 0 when the hold MUST re-arm (prints reason), 1 when it stays held
# or is excluded (prints reason).
#
# Hard invariants:
#   - Human-authority holds ALWAYS return 1 (human_authority_hold_excluded).
#   - Non-automated holds ALWAYS return 1 (non_automated_hold_excluded).
#   - Legacy automated holds missing a clearing condition return 0
#     (legacy_missing_clearing_condition) so they re-evaluate on next sweep.
#
# Args:
#   $1 = hold_kind
#   $2 = condition_json (may be empty or "null" for legacy holds)
#   $3 = current_value (optional: current deploy/config fingerprint or "reset"/"verified")
#   $4 = now_epoch (optional: defaults to current epoch)
#######################################
eoc_should_rearm() {
	local hold_kind="$1"
	local condition_json="${2:-}"
	local current_value="${3:-}"
	local now_epoch="${4:-}"
	local trigger="" recorded_value="" expires_at="" parsed=""

	if eoc_is_human_authority_hold "$hold_kind"; then
		printf 'human_authority_hold_excluded\n'
		return 1
	fi
	if ! eoc_is_automated_hold "$hold_kind"; then
		printf 'non_automated_hold_excluded\n'
		return 1
	fi
	if [[ ! "$now_epoch" =~ ^[0-9]+$ ]]; then
		now_epoch=$(date +%s)
	fi

	if [[ -z "$condition_json" || "$condition_json" == "null" ]]; then
		printf 'legacy_missing_clearing_condition\n'
		return 0
	fi

	parsed=$(jq -r '[(.trigger // ""), (.value // ""), ((.expires_at // 0) | tostring)] | join("\t")' <<<"$condition_json" 2>/dev/null) || parsed=""
	if [[ -z "$parsed" ]]; then
		printf 'legacy_missing_clearing_condition\n'
		return 0
	fi
	IFS=$'\034' read -r trigger recorded_value expires_at <<<"${parsed//$'\t'/$'\034'}"
	if [[ -z "$trigger" ]]; then
		printf 'legacy_missing_clearing_condition\n'
		return 0
	fi
	if [[ ! "$expires_at" =~ ^[0-9]+$ ]]; then
		expires_at=0
	fi

	if ((expires_at > 0 && now_epoch >= expires_at)); then
		printf 'clearing_condition_expired\n'
		return 0
	fi

	case "$trigger" in
	deploy_version_change | "$_EOC_TRIGGER_DEPLOY_CHANGE")
		if [[ -n "$current_value" && -n "$recorded_value" && "$current_value" != "$recorded_value" ]]; then
			printf 'clearing_condition_value_changed\n'
			return 0
		fi
		;;
	"$_EOC_TRIGGER_RATE_RESET")
		if [[ "$current_value" == "reset" ]]; then
			printf 'rate_limit_reset_cleared\n'
			return 0
		fi
		if _eoc_cooldown_active ""; then
			printf 'rate_limit_cooldown_still_active\n'
			return 1
		fi
		if ((expires_at == 0)); then
			printf 'rate_limit_reset_cleared\n'
			return 0
		fi
		;;
	receipt_arrived)
		if [[ "$current_value" == "verified" || "$current_value" == "receipt_arrived" ]]; then
			printf 'receipt_arrived\n'
			return 0
		fi
		;;
	"$_EOC_TRIGGER_TIME_EXPIRY")
		if ((expires_at == 0)); then
			printf 'legacy_missing_expiry\n'
			return 0
		fi
		;;
	esac

	printf 'clearing_condition_still_held\n'
	return 1
}

_eoc_usage() {
	cat <<'EOF'
Usage: external-outcome-classifier.sh <command> [args...]
  classify <rc> [text] [http_status] [cooldown_flag]
  build-clearing <hold_kind> <trigger> <value> [expires_at] [recorded_at]
  should-rearm <hold_kind> <condition_json> [current_value] [now_epoch]
  is-human-hold <hold_kind>
  is-automated-hold <hold_kind>
EOF
	return 0
}

eoc_main() {
	local cmd="${1:-}"
	shift || true
	case "$cmd" in
	classify)
		eoc_classify_external_call "${1:-1}" "${2:-}" "${3:-}" "${4:-}"
		return 0
		;;
	build-clearing)
		if eoc_build_clearing_condition "${1:-}" "${2:-}" "${3:-}" "${4:-0}" "${5:-}"; then
			return 0
		fi
		return 1
		;;
	should-rearm)
		if eoc_should_rearm "${1:-}" "${2:-}" "${3:-}" "${4:-}"; then
			return 0
		fi
		return 1
		;;
	is-human-hold)
		if eoc_is_human_authority_hold "${1:-}"; then
			return 0
		fi
		return 1
		;;
	is-automated-hold)
		if eoc_is_automated_hold "${1:-}"; then
			return 0
		fi
		return 1
		;;
	"" | -h | --help | help)
		_eoc_usage
		return 0
		;;
	*)
		_eoc_usage >&2
		return 1
		;;
	esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	eoc_main "$@"
	exit $?
fi
