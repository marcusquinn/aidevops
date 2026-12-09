#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# GH#41148: claim-pr adopts an origin:worker PR by setting origin:interactive.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../interactive-session-helper.sh
source "${SCRIPT_DIR}/interactive-session-helper.sh"

_isc_current_user() { printf 'me\n'; return 0; }
_isc_can_manage_issue_state() { return 0; }
_isc_info() { return 0; }
_isc_warn() { return 0; }
CALLS=""
set_origin_label() { CALLS="$*"; return 0; }
PR_JSON=""
gh() { printf '%s\n' "$PR_JSON"; return 0; }

fail=0
check() {
	local name="$1" expected="$2"
	if [[ "$CALLS" == *"$expected"* && ( -n "$expected" || -z "$CALLS" ) ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s (calls=%s)\n' "$name" "$CALLS"
		fail=1
	fi
	return 0
}

PR_JSON='{"state":"OPEN","isCrossRepository":false,"labels":[{"name":"origin:worker"}]}'
CALLS=""
_isc_cmd_claim_pr 5 o/r
check "worker PR adopted" "5 o/r interactive --pr"

PR_JSON='{"state":"OPEN","isCrossRepository":false,"labels":[{"name":"origin:interactive"}]}'
CALLS=""
_isc_cmd_claim_pr 5 o/r
check "already interactive is a no-op" ""

PR_JSON='{"state":"OPEN","isCrossRepository":true,"labels":[{"name":"origin:worker"}]}'
CALLS=""
_isc_cmd_claim_pr 5 o/r
check "fork PR untouched" ""

exit "$fail"
