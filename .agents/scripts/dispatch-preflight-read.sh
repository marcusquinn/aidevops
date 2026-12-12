#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Short, local-only admission recovery for idempotent dispatch evidence reads.
[[ -n "${_DISPATCH_PREFLIGHT_READ_LOADED:-}" ]] && return 0
_DISPATCH_PREFLIGHT_READ_LOADED=1
# shellcheck source=./dispatch-claim-runtime.sh
source "${BASH_SOURCE[0]%/*}/dispatch-claim-runtime.sh"

# Args: an idempotent read command followed by its arguments. Never wrap writes.
# Reuse the claim helper's retry clock/parser. An outer stage timeout still owns
# the wall-clock; this budget bounds cumulative waits, not network duration.
_dispatch_preflight_read() {
	local DISPATCH_CLAIM_READ_DEFER_BUDGET_SECONDS=15
	local DISPATCH_CLAIM_READ_DEFER_MAX_RETRIES=2
	local DISPATCH_CLAIM_READ_PRESERVE_ERROR=1
	# Do not inherit claim-specific primary-cooldown retries into preflight.
	local DISPATCH_CLAIM_READ_DEFER_DEADLINE_EPOCH=""
	_dch_gh_read_with_deferral dispatch_preflight "$@"
	return $?
}
