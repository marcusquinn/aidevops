#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Focused tests for GH#41326 (t19514): ownership-resolver.sh, cross-host lease
# detection, session-keyed (never login-keyed) liveness, transitions, read-both
# legacy compatibility, resolver_unavailable fallback, and refusal reason tokens.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
RESOLVER="${REPO_ROOT}/.agents/scripts/ownership-resolver.sh"
APPROVAL_SNAPSHOT="${REPO_ROOT}/.agents/scripts/approval-snapshot-v2.sh"

PASS_COUNT=0
FAIL_COUNT=0

TMP_ROOT="$(mktemp -d)"
cleanup() {
	rm -rf "$TMP_ROOT"
	return 0
}
trap cleanup EXIT

pass() {
	local msg="$1"
	PASS_COUNT=$((PASS_COUNT + 1))
	printf '  PASS: %s\n' "$msg"
	return 0
}

fail() {
	local msg="$1"
	FAIL_COUNT=$((FAIL_COUNT + 1))
	printf '  FAIL: %s\n' "$msg" >&2
	return 0
}

assert_eq() {
	local actual="$1" expected="$2" msg="$3"
	if [[ "$actual" == "$expected" ]]; then
		pass "$msg"
	else
		fail "${msg} (expected='${expected}', actual='${actual}')"
	fi
	return 0
}

assert_contains() {
	local haystack="$1" needle="$2" msg="$3"
	if [[ "$haystack" == *"$needle"* ]]; then
		pass "$msg"
	else
		fail "${msg} (missing '${needle}' in '${haystack}')"
	fi
	return 0
}

printf '=== GH#41326 Ownership Authority & Resolver Tests ===\n'

# shellcheck source=../ownership-resolver.sh
source "$RESOLVER"

NOW_EPOCH=1796870400 # 2026-12-10T02:40:00Z
FUTURE_ISO="2026-12-10T06:40:00Z"
PAST_ISO="2026-12-10T01:40:00Z"
ACQ_ISO="2026-12-10T02:00:00Z"

# 1. Cross-host active lease: Host B sees Host A's live interactive session even
# when both run under the same GitHub login (keyed on session_id, never login).
host_lease=$(ownership_format_claim_host_lease "host-a" "sess-interactive-a" "$ACQ_ISO" "$FUTURE_ISO" "acquire")
claim_body=$(
	cat <<EOF
<!-- aidevops-interactive-claim/v1 -->
<!-- ops:start -->
> Interactive session claimed by @shared-login in \`repo-wt\` on ${host_lease}.
> Pulse dispatch blocked via \`status:claimed\` + self-assignment.
<!-- ops:end -->
<!-- aidevops:origin:interactive -->
<!-- aidevops:sig -->
---
test-sig
EOF
)
comments_live="${TMP_ROOT}/live.json"
jq -n --arg body "$claim_body" --arg ts "$ACQ_ISO" '[{body: $body, created_at: $ts}]' >"$comments_live"

res_remote=$(ownership_resolve_from_comments "$NOW_EPOCH" "host-b" "sess-worker-b" <"$comments_live")
IFS=$'\t' read -r st reason tr sess host lease clearing <<<"$res_remote"
assert_eq "$st" "owned" "Host B detects Host A live claim as owned"
assert_eq "$reason" "live_remote_owner" "Host B classifies cross-host live claim as live_remote_owner"
assert_eq "$tr" "acquire" "transition recorded as acquire"
assert_eq "$sess" "sess-interactive-a" "owner session preserved"
assert_eq "$host" "host-a" "owner host preserved"
assert_eq "$lease" "$FUTURE_ISO" "lease_until preserved"
assert_contains "$clearing" "lease_until=${FUTURE_ISO}" "clearing condition names lease expiry"

# 2. Same-session identity is recognized as owner (free for self), while a
# different session on the same host with the same login is STILL blocked.
res_self=$(ownership_resolve_from_comments "$NOW_EPOCH" "host-a" "sess-interactive-a" <"$comments_live")
IFS=$'\t' read -r st_s reason_s _ <<<"$res_self"
assert_eq "$st_s" "free" "owning session itself is admitted"
assert_eq "$reason_s" "same_session_owner" "same-session match reports same_session_owner"

res_other_same_host=$(ownership_resolve_from_comments "$NOW_EPOCH" "host-a" "sess-worker-other" <"$comments_live")
IFS=$'\t' read -r st_o reason_o _ <<<"$res_other_same_host"
assert_eq "$st_o" "owned" "different session on same host is blocked even under shared login"
assert_eq "$reason_o" "live_interactive_owner" "same-host conflict reports live_interactive_owner"

# 3. Cross-host expired lease transitions to expired with actionable clearing condition
expired_lease=$(ownership_format_claim_host_lease "host-a" "sess-interactive-a" "2026-12-09T21:40:00Z" "$PAST_ISO" "acquire")
expired_body=$(
	cat <<EOF
<!-- aidevops-interactive-claim/v1 -->
<!-- ops:start -->
> Interactive session claimed by @shared-login on ${expired_lease}.
> Pulse dispatch blocked via \`status:claimed\` + self-assignment.
<!-- ops:end -->
EOF
)
comments_exp="${TMP_ROOT}/expired.json"
jq -n --arg body "$expired_body" '[{body: $body, created_at: "2026-12-09T21:40:00Z"}]' >"$comments_exp"
res_exp=$(ownership_resolve_from_comments "$NOW_EPOCH" "host-b" "sess-worker-b" <"$comments_exp")
IFS=$'\t' read -r st_e reason_e _ _ _ _ clear_e <<<"$res_exp"
assert_eq "$st_e" "expired" "past lease_until resolves as expired"
assert_eq "$reason_e" "lease_expired" "expired lease reports lease_expired"
assert_contains "$clear_e" "release-if-dead" "expired lease names clearing command"

# 4. Transition chain: acquire -> handover -> adopt -> release (latest transition wins)
handover_body=$(ownership_format_transition_comment "handover" "worker" "sess-interactive-a" "host-a" "$ACQ_ISO" "none" "42")
adopt_body=$(ownership_format_transition_comment "adopt" "interactive" "sess-interactive-c" "host-c" "$ACQ_ISO" "$FUTURE_ISO" "42")
release_body=$(ownership_format_transition_comment "release" "interactive" "sess-interactive-c" "host-c" "$ACQ_ISO" "none" "42")

comments_handover="${TMP_ROOT}/handover.json"
jq -n --arg b1 "$claim_body" --arg b2 "$handover_body" '[{body: $b1, created_at: "2026-12-10T02:00:00Z"}, {body: $b2, created_at: "2026-12-10T02:10:00Z"}]' >"$comments_handover"
res_ho=$(ownership_resolve_from_comments "$NOW_EPOCH" "host-b" "sess-worker-b" <"$comments_handover")
IFS=$'\t' read -r st_ho reason_ho _ <<<"$res_ho"
assert_eq "$st_ho" "free" "handover clears interactive ownership"
assert_eq "$reason_ho" "handover" "handover transition token preserved"

comments_adopt="${TMP_ROOT}/adopt.json"
jq -n --arg b1 "$claim_body" --arg b2 "$handover_body" --arg b3 "$adopt_body" \
	'[{body: $b1, created_at: "2026-12-10T02:00:00Z"}, {body: $b2, created_at: "2026-12-10T02:10:00Z"}, {body: $b3, created_at: "2026-12-10T02:20:00Z"}]' >"$comments_adopt"
res_ad=$(ownership_resolve_from_comments "$NOW_EPOCH" "host-b" "sess-worker-b" <"$comments_adopt")
IFS=$'\t' read -r st_ad reason_ad tr_ad sess_ad _ <<<"$res_ad"
assert_eq "$st_ad" "owned" "adopt re-establishes cross-host interactive ownership"
assert_eq "$tr_ad" "adopt" "adopt transition recorded"
assert_eq "$sess_ad" "sess-interactive-c" "adopt records adopting session"

comments_rel="${TMP_ROOT}/release.json"
jq -n --arg b1 "$adopt_body" --arg b2 "$release_body" \
	'[{body: $b1, created_at: "2026-12-10T02:20:00Z"}, {body: $b2, created_at: "2026-12-10T02:30:00Z"}]' >"$comments_rel"
res_rel=$(ownership_resolve_from_comments "$NOW_EPOCH" "host-b" "sess-worker-b" <"$comments_rel")
IFS=$'\t' read -r st_rel reason_rel _ <<<"$res_rel"
assert_eq "$st_rel" "free" "release clears adopted ownership"
assert_eq "$reason_rel" "release" "release transition token preserved"

# 5. Read-both legacy compatibility: legacy claim comment without lease fields still resolves
legacy_body=$(
	cat <<'EOF'
<!-- aidevops-interactive-claim/v1 -->
<!-- ops:start -->
> Interactive session claimed by @shared-login on legacy-host.
> Pulse dispatch blocked via `status:claimed` + self-assignment.
<!-- ops:end -->
EOF
)
comments_leg="${TMP_ROOT}/legacy.json"
jq -n --arg body "$legacy_body" --arg ts "$ACQ_ISO" '[{body: $body, created_at: $ts}]' >"$comments_leg"
res_leg=$(ownership_resolve_from_comments "$NOW_EPOCH" "host-b" "sess-worker-b" <"$comments_leg")
IFS=$'\t' read -r st_l reason_l _ _ host_l _ <<<"$res_leg"
assert_eq "$st_l" "owned" "legacy claim comment within default window resolves as owned"
assert_eq "$host_l" "legacy-host" "legacy claim host extracted"

# 6. Resolver unavailability fallback (Decision 6): malformed JSON emits resolver_unavailable
# and ownership_pr_owned_by_session falls back cleanly to label guard without new hold.
bad_json="${TMP_ROOT}/bad.json"
printf '{not valid json' >"$bad_json"
bad_rc=0
res_bad=$(ownership_resolve_from_comments "$NOW_EPOCH" "host-b" "sess-worker-b" <"$bad_json") || bad_rc=$?
assert_eq "$bad_rc" "1" "malformed comment JSON returns exit 1"
assert_contains "$res_bad" "resolver_unavailable" "malformed JSON emits resolver_unavailable token"

if ownership_pr_owned_by_session "origin:interactive" "$bad_json" "$NOW_EPOCH" "sess-worker-b"; then
	pass "PR resolver falls back to origin:interactive label when comments fail"
else
	fail "PR resolver failed to preserve origin:interactive label fallback"
fi
assert_eq "$_OWNERSHIP_PR_REASON" "resolver_unavailable" "PR fallback surfaces resolver_unavailable reason"

# 7. Refusal reason token & clearing condition catalog covers all pre-edit failure modes
for spec in \
	"origin::::caller_origin_mismatch" \
	"headless::::caller_not_headless" \
	"pid::::owner_pid_mismatch" \
	"session::::owner_session_mismatch" \
	"task::::owner_task_mismatch" \
	"path::::owner_path_mismatch" \
	"liveness::::owner_process_dead" \
	"ancestry::::owner_ancestry_unverified" \
	"::owner_row_not_dispatched_worker::interactive_owner_active"; do
	IFS=':' read -r mf pr sr af expected_tok <<<"$spec"
	pair=$(ownership_conflict_reason_and_clearing "$mf" "$pr" "$sr" "$af")
	tok="${pair%%|*}"
	clr="${pair#*|}"
	assert_eq "$tok" "$expected_tok" "conflict catalog maps (${mf},${pr},${sr},${af}) -> ${expected_tok}"
	[[ -n "$clr" ]] && pass "clearing condition non-empty for ${expected_tok}" || fail "clearing condition empty for ${expected_tok}"
done

# 8. Extended aidevops-interactive-claim/v1 comment remains 100% compatible with
# approval-snapshot-v2.sh trust boundary regex (no trust boundary change required).
if [[ -r "$APPROVAL_SNAPSHOT" ]]; then
	snap_expr=$(sed -n 's/.*\(test("\^<!-- aidevops-interactive-claim\/v1.*")\)).*/\1/p' "$APPROVAL_SNAPSHOT" | awk 'NR==1 {print}')
	if [[ -n "$snap_expr" ]] && jq -en --arg body "$claim_body" "\$body | ${snap_expr}" >/dev/null 2>&1; then
		pass "extended claim comment stays compatible with approval-snapshot-v2.sh regex"
	else
		fail "extended claim comment broke approval-snapshot-v2.sh compatibility regex"
	fi
fi

printf '\n=== Summary: %d passed, %d failed ===\n' "$PASS_COUNT" "$FAIL_COUNT"
if [[ "$FAIL_COUNT" -gt 0 ]]; then
	exit 1
fi
exit 0
