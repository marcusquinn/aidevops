#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

[[ -n "${_FAST_FAIL_RELEASE_POLICY_LOADED:-}" ]] && return 0
_FAST_FAIL_RELEASE_POLICY_LOADED=1

# Provider/account-scoped failures are governed by provider_backoff and OAuth
# pool cooldowns, not per-issue fast-fail counters or tier escalation (GH#42911).
_fast_fail_reason_is_provider_outage() {
	local reason="${1:-}"
	case "$reason" in
	auth_error | quota_exceeded | access_denied | model_unavailable)
		return 0
		;;
	*)
		return 1
		;;
	esac
}

# GH#42947: the provider/account release classes, shared by bash and jq
# consumers (checkpoint stall accounting) so they cannot drift from the
# predicate above. Rate limits are provider-scoped too (see
# headless-runtime-failure-fastfail.sh _fast_fail_should_skip_worker_reason).
# shellcheck disable=SC2034 # consumed by sourcing scripts.
_FAST_FAIL_PROVIDER_RELEASE_CLASS_PATTERN='^(auth_error|quota_exceeded|access_denied|model_unavailable|rate_limit[a-z0-9_]*)$'

# Args: $1=failure class. Returns 0 for a provider/account outage or rate limit.
_fast_fail_reason_is_provider_release_class() {
	local reason="${1:-}"
	_fast_fail_reason_is_provider_outage "$reason" && return 0
	[[ "$reason" =~ ^rate_limit[a-z0-9_]*$ ]] && return 0
	return 1
}

# Classify whether installing newer aidevops code can plausibly repair a failure.
# Unknown and source-state failures fail closed so new reason strings cannot
# silently acquire release-reset eligibility.
_fast_fail_release_reset_policy() {
	local reason="$1"
	local crash_type="${2:-}"
	if [[ "$crash_type" == "no_work" ]]; then
		printf '%s\n' "source-state-required"
		return 0
	fi
	case "$reason" in
	worker_launch_failed | no_worker_process | cli_usage_output | local_error | runtime | runtime_* | canary_failed | prelaunch_contract_failure | provider_error)
		printf '%s\n' "release-sensitive"
		;;
	*)
		printf '%s\n' "source-state-required"
		;;
	esac
	return 0
}
