#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# Regression tests for GH#42048 (Wave 10 systemic friction fixes):
#   1. Parent close-contract unchecked-criteria excludes closed declared child lines
#      while still failing closed on prose/undeclared unchecked checkboxes.
#   2. Blocked worker exit projects needs-dependency when an open native blockedBy
#      edge exists, without overriding higher-priority human/access holds.
#   3. Stale-blocked reconciler strips stale needs-dependency on held issues once
#      all native blockedBy edges close (while keeping status:blocked & hold label
#      and preserving active external_trigger_pending holds).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

PASS=0
FAIL=0

assert_eq() {
	local expected="$1" actual="$2" label="$3"
	if [[ "$expected" == "$actual" ]]; then
		PASS=$((PASS + 1))
		printf 'PASS: %s\n' "$label"
	else
		FAIL=$((FAIL + 1))
		printf 'FAIL: %s (expected=%s actual=%s)\n' "$label" "$expected" "$actual" >&2
	fi
	return 0
}

# --- 1. Parent close-contract unchecked-criteria vs closed declared children ---
# shellcheck source=../pulse-issue-reconcile-actions-parent.sh
source "${SCRIPTS_ROOT}/pulse-issue-reconcile-actions-parent.sh"

BODY_ONLY_DECLARED_CHILDREN='## Children
- [ ] #41805 — Batch 1
- [ ] t100 / #41806 — Batch 2
- [ ] Phase 3: GH#41807 — Batch 3'

BODY_WITH_PROSE_UNCHECKED='## Children
- [ ] #41805 — Batch 1
## Acceptance
- [ ] Verify release notes manually'

BODY_WITH_UNDECLARED_CHILD='## Children
- [ ] #41805 — Batch 1
- [ ] #99999 — Unlisted task'

DECLARED_LIST=$'41805\n41806\n41807'

rc=0
_parent_has_non_child_unchecked_criteria "$BODY_ONLY_DECLARED_CHILDREN" "$DECLARED_LIST" 1 || rc=$?
assert_eq "1" "$rc" "closed declared child checkboxes do not trigger unchecked-criteria"

rc=0
_parent_has_non_child_unchecked_criteria "$BODY_ONLY_DECLARED_CHILDREN" "$DECLARED_LIST" 0 || rc=$?
assert_eq "0" "$rc" "open declared child checkboxes still trigger unchecked-criteria when children_terminal=0"

rc=0
_parent_has_non_child_unchecked_criteria "$BODY_WITH_PROSE_UNCHECKED" "$DECLARED_LIST" 1 || rc=$?
assert_eq "0" "$rc" "prose unchecked acceptance criterion still triggers unchecked-criteria"

rc=0
_parent_has_non_child_unchecked_criteria "$BODY_WITH_UNDECLARED_CHILD" "$DECLARED_LIST" 1 || rc=$?
assert_eq "0" "$rc" "undeclared issue checkbox still triggers unchecked-criteria"

# Verify _parent_close_contract_incomplete end-to-end with body-only children
_parse_phases_section() { return 0; }
rc=0
_parent_close_contract_incomplete "$BODY_ONLY_DECLARED_CHILDREN" 3 "body" "$DECLARED_LIST" "" 1 || rc=$?
assert_eq "1" "$rc" "_parent_close_contract_incomplete returns complete (1) for closed declared child checkboxes"

rc=0
_parent_close_contract_incomplete "$BODY_WITH_PROSE_UNCHECKED" 1 "body" "41805" "" 1 || rc=$?
assert_eq "0" "$rc" "_parent_close_contract_incomplete fails closed (0) on prose unchecked criteria"
assert_eq "unchecked-criteria" "$_PARENT_CLOSE_CONTRACT_REASON" "incomplete reason is unchecked-criteria"

# Review hardening: compound issue ref and prose requirement on leading child line fail closed
BODY_WITH_SECOND_REF='- [ ] #41805 — closed and #99999 verified'
BODY_WITH_LEADING_PROSE='- [ ] #41805 must pass review'
rc=0
_parent_has_non_child_unchecked_criteria "$BODY_WITH_SECOND_REF" "$DECLARED_LIST" 1 || rc=$?
assert_eq "0" "$rc" "leading declared child line with second issue ref fails closed"
rc=0
_parent_has_non_child_unchecked_criteria "$BODY_WITH_LEADING_PROSE" "$DECLARED_LIST" 1 || rc=$?
assert_eq "0" "$rc" "leading declared child line with prose requirement fails closed"

# Review hardening: _pir_cpt_children_terminal_flag checks children on body-only unchecked checkboxes
_pir_verify_parent_children_closed() { return 0; }
repair_flag=$(_pir_cpt_children_terminal_flag "owner/repo" "$DECLARED_LIST" "$BODY_ONLY_DECLARED_CHILDREN")
assert_eq "1" "$repair_flag" "repair terminality flag returns 1 for body-only closed child checkboxes without needs-decomposition"

# Review hardening: parent-status _resolve_close_contract requires verified CLOSED state per child (skips PRs)
PS_STUB_DIR=$(mktemp -d)
cat >"${PS_STUB_DIR}/issue-10.json" <<'EOF'
{"number":10,"title":"Parent with PR checkbox","state":"OPEN","labels":[{"name":"parent-task"}],"body":"## Children\n- [ ] #12 — Closed child\n- [ ] #13 — Open PR"}
EOF
cat >"${PS_STUB_DIR}/sub-issues-10.json" <<'EOF'
[]
EOF
cat >"${PS_STUB_DIR}/issue-12.json" <<'EOF'
{"number":12,"title":"Closed child","state":"CLOSED","stateReason":"COMPLETED","labels":[],"url":"https://github.com/owner/repo/issues/12"}
EOF
cat >"${PS_STUB_DIR}/pr-for-12.json" <<'EOF'
{}
EOF
cat >"${PS_STUB_DIR}/issue-13.json" <<'EOF'
{"number":13,"title":"Open PR","state":"OPEN","labels":[],"url":"https://github.com/owner/repo/pull/13"}
EOF
pr_status_json=$(PARENT_STATUS_GH_OFFLINE=1 PARENT_STATUS_STUB_DIR="$PS_STUB_DIR" bash "${SCRIPTS_ROOT}/parent-status-helper.sh" 10 --repo owner/repo --json)
rm -rf "$PS_STUB_DIR"
pr_next_action=$(printf '%s' "$pr_status_json" | jq -r '.next_action')
[[ "$pr_next_action" == *"unchecked-criteria"* ]] && rc=0 || rc=1
assert_eq "0" "$rc" "parent-status fails closed when declared PR ref is omitted from verified closed child issues"

# --- 2. Blocked exit companion switches to needs-dependency when native blocker is OPEN ---
# shellcheck source=../shared-gh-wrappers-status.sh
source "${SCRIPTS_ROOT}/shared-gh-wrappers-status.sh"
# shellcheck source=../headless-runtime-failure.sh
source "${SCRIPTS_ROOT}/headless-runtime-failure.sh"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
EDIT_LOG="${TMP_DIR}/edit.log"

gh() {
	if [[ "${1:-}" == "api" && "${2:-}" == "repos/owner/repo/issues/"* ]]; then
		printf '{"state":"open","pull_request":null,"assignees":[{"login":"worker-bot"}],"labels":[{"name":"status:in-progress"}]}\n'
		return 0
	fi
	if [[ "${1:-}" == "api" && "${2:-}" == "graphql" ]]; then
		printf '%s\n' "${MOCK_GRAPHQL_RESPONSE}"
		return 0
	fi
	return 1
}

ensure_blocked_companion_label() { return 0; }
gh_issue_edit_safe() {
	printf '%s\n' "$*" >"$EDIT_LOG"
	return 0
}

# 2a. Unknown blocker + open native blockedBy => needs-dependency
MOCK_GRAPHQL_RESPONSE='{"data":{"repository":{"issue":{"blockedBy":{"nodes":[{"state":"OPEN"}]}}}}}'
_terminal_blocker_reason() { printf 'unknown\n'; }
AIDEVOPS_TERMINAL_BLOCKER_MISSING_SECRETS=""
AIDEVOPS_TERMINAL_BLOCKER_FINGERPRINT="fp-unknown"
_hrff_project_blocked_exit 501 owner/repo worker-bot
edit_cmd=$(cat "$EDIT_LOG")
[[ "$edit_cmd" == *"--add-label needs-dependency"* && "$edit_cmd" != *"needs-ai-recovery"* ]] && rc=0 || rc=1
assert_eq "0" "$rc" "blocked exit with open native blockedBy projects needs-dependency instead of needs-ai-recovery"

# 2b. Unknown blocker + all native blockedBy closed => stays needs-ai-recovery
MOCK_GRAPHQL_RESPONSE='{"data":{"repository":{"issue":{"blockedBy":{"nodes":[{"state":"CLOSED"}]}}}}}'
_hrff_project_blocked_exit 502 owner/repo worker-bot
edit_cmd=$(cat "$EDIT_LOG")
[[ "$edit_cmd" == *"--add-label needs-ai-recovery"* ]] && rc=0 || rc=1
assert_eq "0" "$rc" "blocked exit with only closed native blockedBy retains needs-ai-recovery"

# 2c. Source-access blocker + open native blockedBy => preserves needs-source-access
MOCK_GRAPHQL_RESPONSE='{"data":{"repository":{"issue":{"blockedBy":{"nodes":[{"state":"OPEN"}]}}}}}'
_terminal_blocker_reason() { printf 'source_access_blocked\n'; }
_hrff_project_blocked_exit 503 owner/repo worker-bot
edit_cmd=$(cat "$EDIT_LOG")
[[ "$edit_cmd" == *"--add-label needs-source-access"* && "$edit_cmd" != *"needs-dependency"* ]] && rc=0 || rc=1
assert_eq "0" "$rc" "blocked exit with higher-priority source_access_blocked preserves needs-source-access"

# --- 3. Stale needs-dependency stripped on held issues once native blockers close ---
# shellcheck source=../dependency-event-reconciler.sh
source "${SCRIPTS_ROOT}/dependency-event-reconciler.sh"

DER_EDIT_LOG="${TMP_DIR}/der-edit.log"
: >"$DER_EDIT_LOG"

gh() {
	if [[ "${1:-}" == "issue" && "${2:-}" == "view" ]]; then
		printf '%s\n' "${MOCK_LIVE_LABELS}"
		return 0
	fi
	if [[ "${1:-}" == "issue" && "${2:-}" == "edit" ]]; then
		printf '%s\n' "$*" >>"$DER_EDIT_LOG"
		return "${MOCK_EDIT_RC:-0}"
	fi
	return 1
}

_der_native_blockers_closed() {
	_DER_NATIVE_BLOCKERS_PRESENT="$MOCK_NATIVE_PRESENT"
	return "$MOCK_NATIVE_RC"
}

_der_circuit_etp_hold_active() {
	return "$MOCK_ETP_RC"
}

HELD_CANDIDATE='{"number":601,"labels":{"nodes":[{"name":"status:blocked"},{"name":"hold-for-review"},{"name":"needs-dependency"}]}}'

# 3a. Held issue with all native blockers closed & no ETP => removes ONLY needs-dependency
MOCK_NATIVE_PRESENT=true
MOCK_NATIVE_RC=0
MOCK_ETP_RC=1
MOCK_LIVE_LABELS="status:blocked,hold-for-review,needs-dependency"
: >"$DER_EDIT_LOG"
_der_strip_stale_needs_dependency_on_hold "owner/repo" 601 "$HELD_CANDIDATE"
der_cmd=$(cat "$DER_EDIT_LOG")
[[ "$der_cmd" == *"--remove-label needs-dependency"* && "$der_cmd" != *"status:blocked"* && "$der_cmd" != *"hold-for-review"* ]] && rc=0 || rc=1
assert_eq "0" "$rc" "stale needs-dependency removed on held issue while preserving status:blocked and hold-for-review"

# 3b. Active ETP hold => keeps needs-dependency untouched
MOCK_ETP_RC=0
: >"$DER_EDIT_LOG"
_der_strip_stale_needs_dependency_on_hold "owner/repo" 601 "$HELD_CANDIDATE"
[[ ! -s "$DER_EDIT_LOG" ]] && rc=0 || rc=1
assert_eq "0" "$rc" "active external_trigger_pending hold keeps needs-dependency intact"

# 3c. Open native blocker => keeps needs-dependency untouched
MOCK_ETP_RC=1
MOCK_NATIVE_RC="$DER_NOT_READY"
: >"$DER_EDIT_LOG"
_der_strip_stale_needs_dependency_on_hold "owner/repo" 601 "$HELD_CANDIDATE"
[[ ! -s "$DER_EDIT_LOG" ]] && rc=0 || rc=1
assert_eq "0" "$rc" "open native blocker keeps needs-dependency intact"

# 3d. Review hardening: _der_stale_try_candidate preserves nonzero status on cleanup edit failure
MOCK_NATIVE_PRESENT=true
MOCK_NATIVE_RC=0
MOCK_ETP_RC=1
MOCK_LIVE_LABELS="status:blocked,hold-for-review,needs-dependency"
MOCK_EDIT_RC=1
rc=0
(
	_der_try_unblock() {
		_DER_RESULT=held
		return 0
	}
	_der_stale_try_candidate "owner/repo" 601 "$HELD_CANDIDATE" true
) || rc=$?
MOCK_EDIT_RC=0
assert_eq "1" "$rc" "_der_stale_try_candidate propagates cleanup failure status instead of hiding it"

printf '\nWave 10 tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
